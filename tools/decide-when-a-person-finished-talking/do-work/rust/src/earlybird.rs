//! Predictive streaming STT adapter for Earlybird-29M (`earlybird_stream.py` full parity).
//!
//! Buffers audio into 80 ms steps (1280 samples @ 16 kHz), runs a pluggable
//! `EarlybirdModelRunner` (ONNX / safetensors / Candle) or `FallbackTranscriber`
//! (Pattern 81), and enforces DATA-driven confidence & stability gating before early commits.

use crate::config::{deep_merge_json, EarlybirdConfig, TurnDetectorsConfig};
use crate::dsp::{find_cached_hf_snapshot, pcm16_to_f32, resample_linear};
use crate::errors::{Result, TurnDetectorError, TurnDetectorErrorCode};
use crate::smart_turn::ensure_ort_initialized;
use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::TensorRef;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::Instant;

/// Verified metadata parsed from a local `earlybird.safetensors` binary header (no network/Python).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SafetensorsHeaderInfo {
    pub path: String,
    pub header_bytes: u64,
    pub tensor_count: usize,
}

/// Inspect and validate a local `.safetensors` file's header (8-byte LE header length + UTF-8 JSON).
/// Note: Earlybird-29M ships upstream as PyTorch `earlybird.safetensors`; native Rust CPU execution
/// uses an exported ONNX graph via `EarlybirdOnnxRunner` (`ort`) or a Candle/sidecar `EarlybirdModelRunner`.
pub fn inspect_safetensors_header(path: impl AsRef<Path>) -> Result<SafetensorsHeaderInfo> {
    let p = path.as_ref();
    let mut f = File::open(p).map_err(|e| {
        TurnDetectorError::new(
            TurnDetectorErrorCode::EarlybirdModelMissing,
            "safetensors_open_failed",
            format!("failed opening safetensors {}: {e}", p.display()),
        )
    })?;
    let mut len_buf = [0u8; 8];
    f.read_exact(&mut len_buf).map_err(|e| {
        TurnDetectorError::new(
            TurnDetectorErrorCode::EarlybirdModelMissing,
            "safetensors_header_truncated",
            format!("truncated safetensors header in {}: {e}", p.display()),
        )
    })?;
    let header_len = u64::from_le_bytes(len_buf);
    if header_len == 0 || header_len > 64 * 1024 * 1024 {
        return Err(TurnDetectorError::new(
            TurnDetectorErrorCode::EarlybirdModelMissing,
            "safetensors_header_invalid",
            format!("invalid safetensors header length {header_len} in {}", p.display()),
        ));
    }
    let mut header_raw = vec![0u8; header_len as usize];
    f.read_exact(&mut header_raw).map_err(|e| {
        TurnDetectorError::new(
            TurnDetectorErrorCode::EarlybirdModelMissing,
            "safetensors_header_read_failed",
            format!("failed reading safetensors JSON header: {e}"),
        )
    })?;
    let val: Value = serde_json::from_slice(&header_raw).map_err(|e| {
        TurnDetectorError::new(
            TurnDetectorErrorCode::EarlybirdModelMissing,
            "safetensors_header_json_invalid",
            format!("invalid safetensors header JSON: {e}"),
        )
    })?;
    let obj = val.as_object().ok_or_else(|| {
        TurnDetectorError::new(
            TurnDetectorErrorCode::EarlybirdModelMissing,
            "safetensors_header_not_object",
            "safetensors header must be a JSON object",
        )
    })?;
    let tensor_count = obj.keys().filter(|k| k.as_str() != "__metadata__").count();
    Ok(SafetensorsHeaderInfo {
        path: p.display().to_string(),
        header_bytes: header_len,
        tensor_count,
    })
}

/// Concrete ONNX Runtime streaming runner for an exported Earlybird ONNX model (`earlybird.onnx`).
pub struct EarlybirdOnnxRunner {
    session: Session,
    input_name: String,
    rate: u32,
    total_samples: usize,
}

impl EarlybirdOnnxRunner {
    pub fn from_onnx_path(path: impl AsRef<Path>, rate: u32, threads: u32) -> Result<Self> {
        let p = path.as_ref();
        if !p.is_file() {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::EarlybirdModelMissing,
                "earlybird_onnx_missing",
                format!("Earlybird ONNX file not found: {}", p.display()),
            ));
        }
        ensure_ort_initialized()?;
        let session = Session::builder()
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::EarlybirdModelMissing,
                    "ort_builder_failed",
                    format!("ORT builder failed: {e}"),
                )
            })?
            .with_optimization_level(GraphOptimizationLevel::Level3)
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::EarlybirdModelMissing,
                    "ort_opt_failed",
                    format!("ORT opt level failed: {e}"),
                )
            })?
            .with_intra_threads((threads as usize).max(1))
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::EarlybirdModelMissing,
                    "ort_threads_failed",
                    format!("ORT threads failed: {e}"),
                )
            })?
            .commit_from_file(p)
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::EarlybirdModelMissing,
                    "earlybird_onnx_load_failed",
                    format!("failed to load Earlybird ONNX {}: {e}", p.display()),
                )
            })?;
        let input_name = session
            .inputs
            .first()
            .map(|i| i.name.clone())
            .unwrap_or_else(|| "audio".to_string());
        Ok(Self {
            session,
            input_name,
            rate: rate.max(1),
            total_samples: 0,
        })
    }
}

impl EarlybirdModelRunner for EarlybirdOnnxRunner {
    fn backend_id(&self) -> &str {
        "earlybird"
    }

    fn step(&mut self, chunk: &[f32], _is_final: bool) -> Result<EarlybirdRawStep> {
        self.total_samples += chunk.len();
        let time_s = (self.total_samples as f64) / (self.rate as f64);
        if chunk.is_empty() {
            return Ok(EarlybirdRawStep {
                time_s,
                ..Default::default()
            });
        }
        let tensor = TensorRef::<f32>::from_array_view(([1usize, chunk.len()], chunk)).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::RunnerInferenceFailed,
                "earlybird_tensor_failed",
                format!("Earlybird tensor view error: {e}"),
            )
        })?;
        let outputs = self
            .session
            .run(ort::inputs! { self.input_name.as_str() => tensor })
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::RunnerInferenceFailed,
                    "earlybird_onnx_run_failed",
                    format!("Earlybird ONNX inference failed: {e}"),
                )
            })?;
        let mut text = String::new();
        if let Some((_, first_val)) = outputs.iter().next() {
            if let Ok((_, strings)) = first_val.try_extract_strings() {
                if let Some(s) = strings.first() {
                    text = s.to_string();
                }
            }
        }
        let words = text
            .split_whitespace()
            .map(|w| ScoredWord {
                word: w.to_string(),
                confidence: 1.0,
            })
            .collect();
        Ok(EarlybirdRawStep {
            time_s,
            text,
            words,
            guess: Vec::new(),
        })
    }

    fn reset(&mut self) {
        self.total_samples = 0;
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScoredWord {
    pub word: String,
    pub confidence: f64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct EarlybirdRawStep {
    pub time_s: f64,
    pub text: String,
    pub words: Vec<ScoredWord>,
    pub guess: Vec<ScoredWord>,
}

/// Pattern 81: Pluggable streaming Earlybird model runner (ONNX / Candle / custom).
pub trait EarlybirdModelRunner: Send {
    fn backend_id(&self) -> &str {
        "earlybird"
    }
    fn step(&mut self, chunk: &[f32], is_final: bool) -> Result<EarlybirdRawStep>;
    fn reset(&mut self);
}

/// Pattern 81: Pluggable fallback transcriber over cumulative audio.
pub trait FallbackTranscriber: Send {
    fn transcribe(&mut self, all_samples: &[f32], rate: u32) -> Result<EarlybirdRawStep>;
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EarlybirdUpdate {
    pub time_s: f64,
    pub text: String,
    pub words: Vec<ScoredWord>,
    pub guess: Vec<ScoredWord>,
    pub min_confidence: f64,
    pub committed: bool,
    pub committed_text: Option<String>,
    pub latency_ms: f64,
    pub backend: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct EarlybirdStats {
    pub chunks_fed: u64,
    pub steps_decoded: u64,
    pub early_commits: u64,
    pub first_commit_audio_ms: Option<f64>,
    pub total_step_ms: f64,
    pub last_step_ms: f64,
}

impl EarlybirdStats {
    pub fn avg_step_ms(&self) -> f64 {
        if self.steps_decoded == 0 {
            0.0
        } else {
            self.total_step_ms / (self.steps_decoded as f64)
        }
    }
}

pub struct EarlybirdOptions {
    pub entry_override: Option<Value>,
    pub model_dir: Option<PathBuf>,
    pub config_path: Option<PathBuf>,
    pub allow_fallback: bool,
    pub runner: Option<Box<dyn EarlybirdModelRunner>>,
    pub fallback_transcriber: Option<Box<dyn FallbackTranscriber>>,
    pub on_update: Option<Box<dyn FnMut(&EarlybirdUpdate) + Send>>,
    pub on_commit: Option<Box<dyn FnMut(&EarlybirdUpdate) + Send>>,
}

impl Default for EarlybirdOptions {
    fn default() -> Self {
        Self {
            entry_override: None,
            model_dir: None,
            config_path: None,
            allow_fallback: true,
            runner: None,
            fallback_transcriber: None,
            on_update: None,
            on_commit: None,
        }
    }
}

pub struct EarlybirdStream {
    pub config: EarlybirdConfig,
    pub backend: String,
    pub fallback_reason: Option<String>,
    pub model_dir: Option<PathBuf>,
    pub safetensors_info: Option<SafetensorsHeaderInfo>,
    runner: Option<Box<dyn EarlybirdModelRunner>>,
    fallback_transcriber: Option<Box<dyn FallbackTranscriber>>,
    on_update: Option<Box<dyn FnMut(&EarlybirdUpdate) + Send>>,
    on_commit: Option<Box<dyn FnMut(&EarlybirdUpdate) + Send>>,
    buf: Vec<f32>,
    all_samples: Vec<f32>,
    n_samples: usize,
    last_text: String,
    stable_steps: usize,
    last_committed_text: Option<String>,
    pub latest_update: Option<EarlybirdUpdate>,
    pub committed_transcript: Option<String>,
    pub stats: EarlybirdStats,
}

impl EarlybirdStream {
    pub fn new(opts: EarlybirdOptions) -> Result<Self> {
        let root_cfg = TurnDetectorsConfig::load_default_or_path(opts.config_path.as_deref())?;
        let mut config: EarlybirdConfig = if let Some(ov) = opts.entry_override {
            let base = serde_json::to_value(&root_cfg.earlybird).unwrap_or(Value::Null);
            let merged = deep_merge_json(&base, &ov);
            serde_json::from_value(merged).map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::ConfigParseError,
                    "earlybird_override_invalid",
                    format!("invalid earlybird entry override: {e}"),
                )
            })?
        } else {
            root_cfg.earlybird
        };
        if config.stable_steps_to_commit == 0 {
            config.stable_steps_to_commit = 1;
        }
        config.validate()?;

        let mut backend = "fallback".to_string();
        let mut fallback_reason = None;
        let mut resolved_dir = None;
        let mut safetensors_info = None;
        let mut active_runner = None;

        if let Some(runner) = opts.runner {
            backend = runner.backend_id().to_string();
            active_runner = Some(runner);
            resolved_dir = opts.model_dir;
        } else if opts.fallback_transcriber.is_some() && opts.model_dir.is_none() {
            backend = "fallback".to_string();
            fallback_reason = Some("custom fallback_transcriber supplied".to_string());
        } else {
            let dir_check = if let Some(d) = opts.model_dir {
                if d.is_dir() {
                    Ok(d)
                } else {
                    Err(TurnDetectorError::new(
                        TurnDetectorErrorCode::EarlybirdModelMissing,
                        "earlybird_model_missing",
                        format!("Earlybird model directory not found: {}", d.display()),
                    ))
                }
            } else {
                find_cached_hf_snapshot(
                    &config.model,
                    if config.revision.is_empty() {
                        None
                    } else {
                        Some(config.revision.as_str())
                    },
                    &config.required_files,
                )
            };
            match dir_check {
                Ok(d) => {
                    resolved_dir = Some(d.clone());
                    let st_path = d.join(&config.file);
                    if st_path.is_file() && config.file.ends_with(".safetensors") {
                        safetensors_info = inspect_safetensors_header(&st_path).ok();
                    }
                    let onnx_candidate = d.join("earlybird.onnx");
                    if onnx_candidate.is_file() {
                        match EarlybirdOnnxRunner::from_onnx_path(
                            &onnx_candidate,
                            config.rate,
                            config.threads,
                        ) {
                            Ok(r) => {
                                backend = r.backend_id().to_string();
                                active_runner = Some(Box::new(r));
                            }
                            Err(err) => {
                                if !opts.allow_fallback {
                                    return Err(err);
                                }
                                fallback_reason = Some(err.message);
                            }
                        }
                    } else {
                        if !opts.allow_fallback {
                            return Err(TurnDetectorError::new(
                                TurnDetectorErrorCode::EarlybirdModelMissing,
                                "earlybird_onnx_export_missing",
                                format!(
                                    "Earlybird snapshot found at {} (safetensors validated={}), but no earlybird.onnx or custom EarlybirdModelRunner is attached",
                                    d.display(),
                                    safetensors_info.is_some()
                                ),
                            ));
                        }
                        fallback_reason = Some(format!(
                            "Earlybird snapshot at {} has no earlybird.onnx export; running in fallback mode",
                            d.display()
                        ));
                    }
                }
                Err(err) => {
                    if !opts.allow_fallback {
                        return Err(err);
                    }
                    fallback_reason = Some(err.message);
                }
            }
        }

        Ok(Self {
            config,
            backend,
            fallback_reason,
            model_dir: resolved_dir,
            safetensors_info,
            runner: active_runner,
            fallback_transcriber: opts.fallback_transcriber,
            on_update: opts.on_update,
            on_commit: opts.on_commit,
            buf: Vec::new(),
            all_samples: Vec::new(),
            n_samples: 0,
            last_text: String::new(),
            stable_steps: 0,
            last_committed_text: None,
            latest_update: None,
            committed_transcript: None,
            stats: EarlybirdStats::default(),
        })
    }

    pub fn reset(&mut self) {
        self.buf.clear();
        self.all_samples.clear();
        self.n_samples = 0;
        self.last_text.clear();
        self.stable_steps = 0;
        self.last_committed_text = None;
        self.latest_update = None;
        self.committed_transcript = None;
        self.stats = EarlybirdStats::default();
        if let Some(runner) = self.runner.as_mut() {
            runner.reset();
        }
    }

    fn evaluate_commit(
        &mut self,
        time_s: f64,
        text: String,
        words: Vec<ScoredWord>,
        guess: Vec<ScoredWord>,
        latency_ms: f64,
        is_final: bool,
    ) -> EarlybirdUpdate {
        let cleaned = text.trim().to_string();
        let min_conf = words
            .iter()
            .map(|w| w.confidence)
            .fold(f64::INFINITY, f64::min);
        let min_conf = if min_conf.is_finite() { min_conf } else { 0.0 };

        if !cleaned.is_empty() && cleaned == self.last_text {
            self.stable_steps += 1;
        } else if !cleaned.is_empty() {
            self.last_text = cleaned.clone();
            self.stable_steps = 1;
        } else {
            self.last_text.clear();
            self.stable_steps = 0;
        }

        let stable_ok = is_final || self.stable_steps >= self.config.stable_steps_to_commit;
        let committed = !cleaned.is_empty()
            && words.len() >= self.config.min_words_to_commit
            && min_conf >= self.config.commit_confidence_threshold
            && stable_ok;
        let committed_text = if committed {
            Some(cleaned.clone())
        } else {
            None
        };

        let update = EarlybirdUpdate {
            time_s: (time_s * 1000.0).round() / 1000.0,
            text: cleaned,
            words,
            guess,
            min_confidence: min_conf,
            committed,
            committed_text: committed_text.clone(),
            latency_ms,
            backend: self.backend.clone(),
        };

        self.latest_update = Some(update.clone());
        self.stats.steps_decoded += 1;
        self.stats.total_step_ms += latency_ms;
        self.stats.last_step_ms = latency_ms;

        if let Some(ct) = committed_text {
            self.committed_transcript = Some(ct.clone());
            if self.last_committed_text.as_deref() != Some(ct.as_str()) {
                self.last_committed_text = Some(ct);
                self.stats.early_commits += 1;
                if self.stats.first_commit_audio_ms.is_none() {
                    self.stats.first_commit_audio_ms = Some((time_s * 1000.0 * 100.0).round() / 100.0);
                }
                if let Some(cb) = self.on_commit.as_mut() {
                    cb(&update);
                }
            }
        }
        if let Some(cb) = self.on_update.as_mut() {
            cb(&update);
        }
        update
    }

    fn run_step(&mut self, chunk: &[f32], is_final: bool) -> Result<EarlybirdUpdate> {
        let t0 = Instant::now();
        self.n_samples += chunk.len();
        let raw = if let Some(runner) = self.runner.as_mut() {
            runner.step(chunk, is_final)?
        } else {
            if !chunk.is_empty() {
                self.all_samples.extend_from_slice(chunk);
            }
            let time_s = (self.n_samples as f64) / (self.config.rate as f64);
            if let Some(fb) = self.fallback_transcriber.as_mut() {
                let mut r = fb.transcribe(&self.all_samples, self.config.rate)?;
                if r.time_s == 0.0 {
                    r.time_s = time_s;
                }
                if r.text.trim().is_empty() && !r.words.is_empty() {
                    r.text = r
                        .words
                        .iter()
                        .map(|w| w.word.as_str())
                        .collect::<Vec<_>>()
                        .join(" ");
                }
                r
            } else {
                EarlybirdRawStep {
                    time_s,
                    text: String::new(),
                    words: Vec::new(),
                    guess: Vec::new(),
                }
            }
        };
        let latency_ms = t0.elapsed().as_secs_f64() * 1000.0;
        Ok(self.evaluate_commit(
            raw.time_s,
            raw.text,
            raw.words,
            raw.guess,
            latency_ms,
            is_final,
        ))
    }

    /// Feed mono float32 audio at `self.config.rate`; returns one `EarlybirdUpdate` per 80 ms step.
    pub fn feed(&mut self, samples: &[f32]) -> Result<Vec<EarlybirdUpdate>> {
        if samples.iter().any(|s| !s.is_finite()) {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::InvalidAudioData,
                "non_finite_samples",
                "EarlybirdStream::feed received NaN or Inf sample",
            ));
        }
        self.stats.chunks_fed += 1;
        if samples.is_empty() {
            return Ok(Vec::new());
        }
        self.buf.extend_from_slice(samples);
        let step = self.config.chunk_samples;
        let mut out = Vec::new();
        while self.buf.len() >= step {
            let chunk: Vec<f32> = self.buf.drain(..step).collect();
            out.push(self.run_step(&chunk, false)?);
        }
        Ok(out)
    }

    /// Feed mono PCM16 bytes (linearly resampled if `rate` differs from `self.config.rate`).
    pub fn feed_pcm16(&mut self, pcm: &[u8], rate: Option<u32>) -> Result<Vec<EarlybirdUpdate>> {
        let src_rate = rate.unwrap_or(self.config.rate);
        let mut samples = pcm16_to_f32(pcm);
        if src_rate != self.config.rate {
            samples = resample_linear(&samples, src_rate, self.config.rate)?;
        }
        self.feed(&samples)
    }

    /// Flush any trailing audio shorter than one 80 ms chunk and emit the final update.
    pub fn finish(&mut self) -> Result<EarlybirdUpdate> {
        let rem = std::mem::take(&mut self.buf);
        self.run_step(&rem, true)
    }
}
