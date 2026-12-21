//! Semantic end-of-turn detection (`smart_turn.py` + `end_of_turn.py` full parity).
//!
//! Features:
//! - Concrete `OrtSmartTurnRunner` using `ort` (`load-dynamic`) to run `smart-turn-v3.2-cpu.onnx`
//!   natively on CPU when `libonnxruntime.dylib` + local HF-cached ONNX weights are present
//! - Pattern 81 `OnnxTurnRunner` and `TurnScorer` traits for custom/CoreML/test runners
//! - Exact Whisper log-mel extraction via `dsp::log_mel`
//! - Exact deterministic prosodic/energy/ZCR fallback matching `smart_turn.py`
//! - `Turn` facade supporting arbitrary `Box<dyn TurnScorer>`, `from_config`, and strict entry checks

use crate::config::{deep_merge_json, SmartTurnConfig, TurnDetectorsConfig};
use crate::dsp::{
    find_cached_hf_file, log_mel, mel_filters, pcm16_to_f32, resample_linear, sigmoid, N_BINS,
};
use crate::errors::{Result, TurnDetectorError, TurnDetectorErrorCode};
use ort::session::builder::GraphOptimizationLevel;
use ort::session::Session;
use ort::value::TensorRef;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

static ORT_INIT_RESULT: OnceLock<std::result::Result<PathBuf, String>> = OnceLock::new();

/// Discover `libonnxruntime.dylib` / `.so` locally without downloading anything.
pub fn discover_ort_dylib() -> Option<PathBuf> {
    if let Ok(env_p) = std::env::var("ORT_DYLIB_PATH") {
        let p = PathBuf::from(env_p.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        if let Some(macos_dir) = exe.parent() {
            if let Some(contents) = macos_dir.parent() {
                candidates.push(contents.join("Frameworks").join("libonnxruntime.dylib"));
            }
            candidates.push(macos_dir.join("libonnxruntime.dylib"));
        }
    }
    candidates.push(PathBuf::from("/opt/homebrew/lib/libonnxruntime.dylib"));
    candidates.push(PathBuf::from("/usr/local/lib/libonnxruntime.dylib"));
    if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
        candidates.push(home.join(".xdive").join("lib").join("libonnxruntime.dylib"));
    }
    for c in candidates {
        if c.is_file() {
            return Some(c);
        }
    }
    None
}

/// Initialize ONNX Runtime once per process via `load-dynamic`.
pub fn ensure_ort_initialized() -> Result<&'static Path> {
    let res = ORT_INIT_RESULT.get_or_init(|| {
        let Some(dylib) = discover_ort_dylib() else {
            return Err("libonnxruntime.dylib not found on disk (set ORT_DYLIB_PATH)".to_string());
        };
        let dylib_str = dylib.to_string_lossy().into_owned();
        ort::init_from(&dylib_str)
            .with_name("turn-detector")
            .commit()
            .map_err(|e| format!("ort::init_from({dylib_str}) failed: {e}"))?;
        Ok(dylib)
    });
    match res {
        Ok(p) => Ok(p.as_path()),
        Err(msg) => Err(TurnDetectorError::new(
            TurnDetectorErrorCode::TurnModelMissing,
            "ort_runtime_unavailable",
            msg.clone(),
        )),
    }
}

/// Pattern 81: Pluggable ONNX / CoreML / neural runner hook for Smart Turn v3.2.
pub trait OnnxTurnRunner: Send + Sync {
    fn backend_id(&self) -> &str {
        "onnx"
    }

    /// Infer end-of-turn completion probability `[0.0, 1.0]` from Whisper log-mel `[80 x frames]`.
    fn infer_log_mel(&self, log_mel_80_by_t: &[f32], mels: usize, frames: usize) -> Result<f64>;
}

/// Concrete ONNX Runtime runner backed by `ort` (`load-dynamic`) for `smart-turn-v3.2-cpu.onnx`.
pub struct OrtSmartTurnRunner {
    session: Mutex<Session>,
    input_name: String,
    model_path: PathBuf,
}

impl OrtSmartTurnRunner {
    pub fn from_model_path(path: impl AsRef<Path>, intra_threads: u32) -> Result<Self> {
        let p = path.as_ref();
        if !p.is_file() {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::TurnModelMissing,
                "turn_model_missing",
                format!("smart-turn ONNX file not found: {}", p.display()),
            ));
        }
        ensure_ort_initialized()?;
        let threads = (intra_threads as usize).max(1);
        let builder = Session::builder()
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::TurnModelMissing,
                    "ort_session_builder_failed",
                    format!("failed to create ORT session builder: {e}"),
                )
            })?
            .with_optimization_level(GraphOptimizationLevel::Level3)
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::TurnModelMissing,
                    "ort_opt_level_failed",
                    format!("failed setting ORT optimization level: {e}"),
                )
            })?
            .with_intra_threads(threads)
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::TurnModelMissing,
                    "ort_threads_failed",
                    format!("failed setting ORT intra threads: {e}"),
                )
            })?
            .with_inter_threads(1)
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::TurnModelMissing,
                    "ort_threads_failed",
                    format!("failed setting ORT inter threads: {e}"),
                )
            })?;

        let session = builder.commit_from_file(p).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::TurnModelMissing,
                "ort_load_model_failed",
                format!("failed to load Smart Turn ONNX {}: {e}", p.display()),
            )
        })?;
        let input_name = session
            .inputs
            .first()
            .map(|inp| inp.name.clone())
            .unwrap_or_else(|| "input_features".to_string());
        Ok(Self {
            session: Mutex::new(session),
            input_name,
            model_path: p.to_path_buf(),
        })
    }

    pub fn model_path(&self) -> &Path {
        &self.model_path
    }

    pub fn input_name(&self) -> &str {
        &self.input_name
    }
}

impl OnnxTurnRunner for OrtSmartTurnRunner {
    fn backend_id(&self) -> &str {
        "onnx"
    }

    fn infer_log_mel(&self, log_mel_80_by_t: &[f32], mels: usize, frames: usize) -> Result<f64> {
        let tensor = TensorRef::<f32>::from_array_view(([1usize, mels, frames], log_mel_80_by_t))
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::RunnerInferenceFailed,
                    "ort_tensor_view_failed",
                    format!("failed creating log-mel tensor view: {e}"),
                )
            })?;
        let mut sess = self.session.lock().unwrap_or_else(|e| e.into_inner());
        let outputs = sess
            .run(ort::inputs! { self.input_name.as_str() => tensor })
            .map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::RunnerInferenceFailed,
                    "ort_run_failed",
                    format!("Smart Turn ONNX inference failed: {e}"),
                )
            })?;
        let (_, probs) = outputs[0].try_extract_tensor::<f32>().map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::RunnerInferenceFailed,
                "ort_extract_failed",
                format!("failed extracting Smart Turn output tensor: {e}"),
            )
        })?;
        let raw = probs.first().copied().unwrap_or(0.0) as f64;
        if !raw.is_finite() {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::RunnerInferenceFailed,
                "non_finite_onnx_output",
                "Smart Turn ONNX returned NaN/Inf probability",
            ));
        }
        Ok(raw.clamp(0.0, 1.0))
    }
}

/// Pattern 81: Pluggable generic turn-scorer trait for `Turn` and `EarlyTranscriber`.
pub trait TurnScorer: Send + Sync {
    fn detector_id(&self) -> &str;
    fn rate(&self) -> u32;
    fn samples(&self) -> usize;
    fn above(&self) -> f64;
    fn ask_after_ms(&self) -> &[u32];
    fn score_samples(&mut self, samples: &[f32]) -> Result<SmartTurnResult>;
    fn finished_pcm16(&mut self, pcm: &[u8], rate: u32) -> Result<bool>;
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SmartTurnResult {
    pub probability: f64,
    pub finished: bool,
    /// Open string backend ID (`"onnx"`, `"coreml"`, `"prosodic_fallback"`, etc.).
    pub backend: String,
    pub latency_ms: f64,
    pub model: String,
    pub threshold: f64,
    #[serde(default)]
    pub features: BTreeMap<String, f64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SmartTurnStats {
    pub calls: u64,
    pub onnx_calls: u64,
    pub fallback_calls: u64,
    pub finished_count: u64,
    pub total_latency_ms: f64,
    pub last_latency_ms: f64,
}

impl SmartTurnStats {
    pub fn avg_latency_ms(&self) -> f64 {
        if self.calls == 0 {
            0.0
        } else {
            self.total_latency_ms / (self.calls as f64)
        }
    }
}

pub struct SmartTurnOptions {
    pub entry_override: Option<Value>,
    pub ask_floor_ms: Option<u32>,
    pub allow_fallback: bool,
    pub model_path: Option<PathBuf>,
    pub config_path: Option<PathBuf>,
    pub runner: Option<Arc<dyn OnnxTurnRunner>>,
}

impl Default for SmartTurnOptions {
    fn default() -> Self {
        Self {
            entry_override: None,
            ask_floor_ms: None,
            allow_fallback: true,
            model_path: None,
            config_path: None,
            runner: None,
        }
    }
}

pub struct SmartTurnScorer {
    pub config: SmartTurnConfig,
    pub samples: usize,
    pub ask_after_ms: Vec<u32>,
    pub filters: Vec<[f64; N_BINS]>,
    pub stats: SmartTurnStats,
    pub backend: String,
    pub fallback_reason: Option<String>,
    pub model_path: Option<PathBuf>,
    runner: Option<Arc<dyn OnnxTurnRunner>>,
}

impl SmartTurnScorer {
    pub fn new(opts: SmartTurnOptions) -> Result<Self> {
        let root_cfg = TurnDetectorsConfig::load_default_or_path(opts.config_path.as_deref())?;
        let config: SmartTurnConfig = if let Some(ov) = opts.entry_override {
            let base_val = serde_json::to_value(&root_cfg.smart_turn).unwrap_or(Value::Null);
            let merged = deep_merge_json(&base_val, &ov);
            serde_json::from_value(merged).map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::ConfigParseError,
                    "smart_turn_override_invalid",
                    format!("invalid smart_turn entry override: {e}"),
                )
            })?
        } else {
            root_cfg.smart_turn
        };
        config.validate()?;

        let samples = (config.seconds * (config.rate as f64)) as usize;
        let floor = opts.ask_floor_ms.unwrap_or(config.ask_floor_ms);
        let mut ask_after_ms: Vec<u32> = config
            .ask_after_quiet_ms
            .iter()
            .copied()
            .filter(|&q| q >= floor)
            .collect();
        ask_after_ms.sort_unstable();
        let filters = mel_filters(config.rate);

        let mut backend = "prosodic_fallback".to_string();
        let mut fallback_reason = None;
        let mut resolved_model_path = None;
        let mut active_runner = None;

        if let Some(runner) = opts.runner {
            if let Some(mp) = &opts.model_path {
                if !mp.is_file() {
                    if !opts.allow_fallback {
                        return Err(TurnDetectorError::new(
                            TurnDetectorErrorCode::TurnModelMissing,
                            "turn_model_missing",
                            format!("smart-turn model file not found: {}", mp.display()),
                        ));
                    }
                    fallback_reason =
                        Some(format!("smart-turn model file not found: {}", mp.display()));
                } else {
                    resolved_model_path = Some(mp.clone());
                    backend = runner.backend_id().to_string();
                    active_runner = Some(runner);
                }
            } else {
                backend = runner.backend_id().to_string();
                active_runner = Some(runner);
            }
        } else {
            // Check local HF cache / explicit path strictly without downloading, then bind concrete OrtSmartTurnRunner!
            let cache_check = if let Some(mp) = &opts.model_path {
                if mp.is_file() {
                    Ok(mp.clone())
                } else {
                    Err(TurnDetectorError::new(
                        TurnDetectorErrorCode::TurnModelMissing,
                        "turn_model_missing",
                        format!("smart-turn model file not found: {}", mp.display()),
                    ))
                }
            } else {
                find_cached_hf_file(
                    &config.model,
                    &config.file,
                    if config.revision.is_empty() {
                        None
                    } else {
                        Some(config.revision.as_str())
                    },
                )
            };

            match cache_check {
                Ok(p) => {
                    resolved_model_path = Some(p.clone());
                    match OrtSmartTurnRunner::from_model_path(&p, config.onnx_threads) {
                        Ok(ort_runner) => {
                            backend = ort_runner.backend_id().to_string();
                            active_runner = Some(Arc::new(ort_runner));
                        }
                        Err(err) => {
                            if !opts.allow_fallback {
                                return Err(err);
                            }
                            fallback_reason = Some(err.message);
                        }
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
            samples,
            ask_after_ms,
            filters,
            stats: SmartTurnStats::default(),
            backend,
            fallback_reason,
            model_path: resolved_model_path,
            runner: active_runner,
        })
    }

    pub fn from_defaults_fallback() -> Result<Self> {
        Self::new(SmartTurnOptions {
            allow_fallback: true,
            ..Default::default()
        })
    }

    fn score_with_runner(&self, runner: &dyn OnnxTurnRunner, x: &[f32]) -> Result<(f64, BTreeMap<String, f64>)> {
        let start = x.len().saturating_sub(self.samples);
        let clipped = &x[start..];
        let mut padded = vec![0.0_f32; self.samples];
        let pad_len = self.samples.saturating_sub(clipped.len());
        padded[pad_len..].copy_from_slice(clipped);

        let spec = log_mel(&padded, &self.filters)?;
        let raw_prob = runner.infer_log_mel(&spec.data, spec.mels, spec.frames)?;
        if !raw_prob.is_finite() {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::RunnerInferenceFailed,
                "non_finite_runner_output",
                "OnnxTurnRunner returned NaN or Inf probability",
            ));
        }
        let prob = raw_prob.clamp(0.0, 1.0);
        let mut features = BTreeMap::new();
        features.insert("window_samples".into(), self.samples as f64);
        features.insert("input_samples".into(), clipped.len() as f64);
        features.insert("mel_frames".into(), spec.frames as f64);
        Ok((prob, features))
    }

    /// Exact deterministic prosodic/energy/ZCR fallback matching `smart_turn.py:_score_prosodic_fallback`.
    fn score_prosodic_fallback(&self, x: &[f32]) -> Result<(f64, BTreeMap<String, f64>)> {
        if x.iter().any(|s| !s.is_finite()) {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::InvalidAudioData,
                "non_finite_samples",
                "audio samples contain NaN or infinity",
            ));
        }
        let fb = &self.config.fallback;
        let frame_ms = fb.frame_ms;
        let frame_len = ((self.config.rate as usize) * (frame_ms as usize) / 1000).max(1);
        let speech_floor = fb.speech_rms_floor;
        let quiet_ceiling = fb.quiet_rms_ceiling;
        let min_speech_ms = fb.min_speech_ms;
        let target_quiet_ms = fb.target_quiet_ms.max(1.0);
        let terminal_window_ms = fb.terminal_window_ms;
        let w = &fb.weights;

        let start = x.len().saturating_sub(self.samples);
        let clipped = &x[start..];
        let n_frames = clipped.len() / frame_len;
        if n_frames == 0 {
            let mut f = BTreeMap::new();
            f.insert("speech_ms".into(), 0.0);
            f.insert("trailing_quiet_ms".into(), 0.0);
            f.insert("energy_fall".into(), 0.0);
            f.insert("zcr_drop".into(), 0.0);
            return Ok((sigmoid(-4.0), f));
        }

        let mut rms = Vec::with_capacity(n_frames);
        let mut zcr = Vec::with_capacity(n_frames);
        let mut voiced_idx = Vec::new();

        for fi in 0..n_frames {
            let frame = &clipped[fi * frame_len..(fi + 1) * frame_len];
            let mut sq = 0.0_f64;
            let mut crossings = 0usize;
            for (i, &s) in frame.iter().enumerate() {
                let sf = s as f64;
                sq += sf * sf;
                if i > 0 && s.is_sign_negative() != frame[i - 1].is_sign_negative() {
                    crossings += 1;
                }
            }
            let r = (sq / (frame_len as f64) + 1e-12).sqrt();
            let z = if frame_len > 1 {
                (crossings as f64) / ((frame_len - 1) as f64)
            } else {
                0.0
            };
            if r >= speech_floor {
                voiced_idx.push(fi);
            }
            rms.push(r);
            zcr.push(z);
        }

        let speech_ms = (voiced_idx.len() as f64) * (frame_ms as f64);
        let mut trailing_quiet_frames = 0usize;
        for &val in rms.iter().rev() {
            if val <= quiet_ceiling {
                trailing_quiet_frames += 1;
            } else {
                break;
            }
        }
        let trailing_quiet_ms = (trailing_quiet_frames as f64) * (frame_ms as f64);

        if speech_ms < min_speech_ms || voiced_idx.is_empty() {
            let mut f = BTreeMap::new();
            f.insert("speech_ms".into(), speech_ms);
            f.insert("trailing_quiet_ms".into(), trailing_quiet_ms);
            f.insert("energy_fall".into(), 0.0);
            f.insert("zcr_drop".into(), 0.0);
            return Ok((sigmoid(-3.0), f));
        }

        let first_v = voiced_idx[0];
        let last_v = *voiced_idx.last().unwrap();
        let active_rms = &rms[first_v..=last_v];
        let active_zcr = &zcr[first_v..=last_v];
        let term_frames = ((terminal_window_ms / (frame_ms as f64)).round() as usize)
            .min(active_rms.len() / 2)
            .max(1);

        let (energy_fall, zcr_drop) = if active_rms.len() > term_frames {
            let split = active_rms.len() - term_frames;
            let body_rms = active_rms[..split].iter().sum::<f64>() / (split as f64);
            let term_rms = active_rms[split..].iter().sum::<f64>() / (term_frames as f64);
            let ef = ((body_rms - term_rms) / body_rms.max(1e-6)).clamp(-1.0, 1.0);

            let body_zcr = active_zcr[..split].iter().sum::<f64>() / (split as f64);
            let term_zcr = active_zcr[split..].iter().sum::<f64>() / (term_frames as f64);
            let zd = ((body_zcr - term_zcr) / body_zcr.max(1e-3)).clamp(-1.0, 1.0);
            (ef, zd)
        } else {
            (0.0, 0.0)
        };

        let quiet_ratio = (trailing_quiet_ms / target_quiet_ms).min(1.5);
        let duration_bonus = (speech_ms / 1000.0).min(1.0);

        let logit = w.bias
            + w.trailing_quiet * quiet_ratio
            + w.energy_fall * energy_fall
            + w.zcr_drop * zcr_drop
            + w.duration_bonus * duration_bonus;
        let prob = sigmoid(logit);

        let mut features = BTreeMap::new();
        features.insert("speech_ms".into(), speech_ms);
        features.insert("trailing_quiet_ms".into(), trailing_quiet_ms);
        features.insert("energy_fall".into(), energy_fall);
        features.insert("zcr_drop".into(), zcr_drop);
        features.insert("quiet_ratio".into(), quiet_ratio);
        Ok((prob, features))
    }

    pub fn score_samples(&mut self, x: &[f32]) -> Result<SmartTurnResult> {
        let t0 = Instant::now();
        let (prob, features, backend_name) = if let Some(runner) = &self.runner {
            let (p, f) = self.score_with_runner(runner.as_ref(), x)?;
            (p, f, runner.backend_id().to_string())
        } else {
            let (p, f) = self.score_prosodic_fallback(x)?;
            (p, f, "prosodic_fallback".to_string())
        };
        let latency_ms = t0.elapsed().as_secs_f64() * 1000.0;
        let finished = prob > self.config.finished_above;

        self.stats.calls += 1;
        if backend_name == "prosodic_fallback" {
            self.stats.fallback_calls += 1;
        } else {
            self.stats.onnx_calls += 1;
        }
        if finished {
            self.stats.finished_count += 1;
        }
        self.stats.total_latency_ms += latency_ms;
        self.stats.last_latency_ms = latency_ms;

        Ok(SmartTurnResult {
            probability: prob,
            finished,
            backend: backend_name,
            latency_ms,
            model: self.config.model.clone(),
            threshold: self.config.finished_above,
            features,
        })
    }

    pub fn chance_samples(&mut self, x: &[f32]) -> Result<f64> {
        Ok(self.score_samples(x)?.probability)
    }

    pub fn finished_samples(&mut self, x: &[f32]) -> Result<bool> {
        Ok(self.score_samples(x)?.finished)
    }

    pub fn score_pcm16(&mut self, pcm: &[u8], rate: Option<u32>) -> Result<SmartTurnResult> {
        let src_rate = rate.unwrap_or(self.config.rate);
        let mut samples = pcm16_to_f32(pcm);
        if src_rate != self.config.rate {
            samples = resample_linear(&samples, src_rate, self.config.rate)?;
        }
        self.score_samples(&samples)
    }

    pub fn finished_pcm16(&mut self, pcm: &[u8], rate: Option<u32>) -> Result<bool> {
        Ok(self.score_pcm16(pcm, rate)?.finished)
    }
}

impl TurnScorer for SmartTurnScorer {
    fn detector_id(&self) -> &str {
        &self.config.model
    }
    fn rate(&self) -> u32 {
        self.config.rate
    }
    fn samples(&self) -> usize {
        self.samples
    }
    fn above(&self) -> f64 {
        self.config.finished_above
    }
    fn ask_after_ms(&self) -> &[u32] {
        &self.ask_after_ms
    }
    fn score_samples(&mut self, samples: &[f32]) -> Result<SmartTurnResult> {
        SmartTurnScorer::score_samples(self, samples)
    }
    fn finished_pcm16(&mut self, pcm: &[u8], rate: u32) -> Result<bool> {
        SmartTurnScorer::finished_pcm16(self, pcm, Some(rate))
    }
}

/// Facade matching `end_of_turn.py:Turn` — supports both `SmartTurnScorer` AND any pluggable `Box<dyn TurnScorer>`.
pub struct Turn {
    detector: Box<dyn TurnScorer>,
}

impl Turn {
    pub fn with_detector(detector: Box<dyn TurnScorer>) -> Self {
        Self { detector }
    }

    pub fn from_config(
        config_path: Option<&Path>,
        ask_floor_ms: Option<u32>,
        allow_fallback: bool,
        model_path: Option<PathBuf>,
        runner: Option<Arc<dyn OnnxTurnRunner>>,
    ) -> Result<Self> {
        let scorer = SmartTurnScorer::new(SmartTurnOptions {
            entry_override: None,
            ask_floor_ms,
            allow_fallback,
            model_path,
            config_path: config_path.map(PathBuf::from),
            runner,
        })?;
        Ok(Self {
            detector: Box::new(scorer),
        })
    }

    pub fn from_entry_json(
        entry: &Value,
        ask_floor_ms: u32,
        allow_fallback: bool,
        runner: Option<Arc<dyn OnnxTurnRunner>>,
    ) -> Result<Self> {
        let obj = entry.as_object().ok_or_else(|| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::IncompleteTurnEntry,
                "incomplete_turn_entry",
                "turn entry must be a JSON object",
            )
        })?;
        for req in [
            "model",
            "file",
            "revision",
            "rate",
            "seconds",
            "finished_above",
            "ask_after_quiet_ms",
        ] {
            if !obj.contains_key(req) {
                return Err(TurnDetectorError::new(
                    TurnDetectorErrorCode::IncompleteTurnEntry,
                    "incomplete_turn_entry",
                    format!("the turn entry of the answer row is incomplete (missing '{req}')"),
                ));
            }
        }
        let scorer = SmartTurnScorer::new(SmartTurnOptions {
            entry_override: Some(entry.clone()),
            ask_floor_ms: Some(ask_floor_ms),
            allow_fallback,
            model_path: None,
            config_path: None,
            runner,
        })?;
        Ok(Self {
            detector: Box::new(scorer),
        })
    }

    pub fn detector_id(&self) -> &str {
        self.detector.detector_id()
    }

    pub fn rate(&self) -> u32 {
        self.detector.rate()
    }

    pub fn samples(&self) -> usize {
        self.detector.samples()
    }

    pub fn above(&self) -> f64 {
        self.detector.above()
    }

    pub fn ask_after_ms(&self) -> &[u32] {
        self.detector.ask_after_ms()
    }

    pub fn score_samples(&mut self, x: &[f32]) -> Result<SmartTurnResult> {
        self.detector.score_samples(x)
    }

    pub fn chance_samples(&mut self, x: &[f32]) -> Result<f64> {
        Ok(self.detector.score_samples(x)?.probability)
    }

    pub fn finished_samples(&mut self, x: &[f32]) -> Result<bool> {
        Ok(self.detector.score_samples(x)?.finished)
    }

    pub fn finished_pcm16(&mut self, pcm: &[u8], rate: u32) -> Result<bool> {
        self.detector.finished_pcm16(pcm, rate)
    }
}
