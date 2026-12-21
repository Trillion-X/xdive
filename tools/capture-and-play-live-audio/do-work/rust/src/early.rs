//! Early transcription state machine, Earlybird-29M predictive stream adapter, and held-line join.
//!
//! Full Rust port of `early.py` + `turn_tools.py` + `early_transcript.py` + `line_join.py`.

use crate::error::LiveAudioError;
use crate::stt::{voice_stays_local, SttProvider};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Instant;

pub const SILENCE_DBFS: f64 = -45.0;
pub const WINDOW_MS: usize = 30;
pub const VALID_EARLY_MODES: &[&str] = &["auto", "on", "off"];

/// RMS level of 16-bit signed little-endian mono PCM in dBFS (`[-120.0, 0.0]`).
pub fn rms_dbfs(pcm: &[u8]) -> f64 {
    let n = pcm.len() / 2;
    if n == 0 {
        return -120.0;
    }
    let mut sum_sq = 0.0f64;
    for chunk in pcm.chunks_exact(2) {
        let s = i16::from_le_bytes([chunk[0], chunk[1]]) as f64 / 32768.0;
        sum_sq += s * s;
    }
    let rms = (sum_sq / (n as f64)).sqrt();
    if rms <= 1e-6 {
        -120.0
    } else {
        (20.0 * rms.log10()).clamp(-120.0, 0.0)
    }
}

/// Normalize `stt_early` mode (`"auto"`, `"on"`, `"off"`).
pub fn check_mode(value: Option<&str>) -> Result<String, LiveAudioError> {
    let mode = value.unwrap_or("auto").trim().to_lowercase();
    let eff = if mode.is_empty() {
        "auto".to_string()
    } else {
        mode
    };
    if !VALID_EARLY_MODES.contains(&eff.as_str()) {
        return Err(LiveAudioError::InvalidEarlyMode { mode: eff });
    }
    Ok(eff)
}

/// Whether `stt_early` is enabled given the configured mode and STT spec.
pub fn early_enabled(stt_early_mode: Option<&str>, stt_spec: &str, local_vendors: &[String]) -> Result<bool, LiveAudioError> {
    let mode = check_mode(stt_early_mode)?;
    match mode.as_str() {
        "off" => Ok(false),
        "on" => Ok(true),
        _ => Ok(voice_stays_local(stt_spec, local_vendors)),
    }
}

/// Whether predictive Earlybird streaming is enabled by flag or env value.
pub fn earlybird_enabled(config_flag: bool, env_value: Option<&str>) -> bool {
    if config_flag {
        return true;
    }
    let v = env_value.unwrap_or("").trim().to_lowercase();
    matches!(v.as_str(), "1" | "true" | "on" | "auto")
}

/// Held-line joiner (`line_join.py`): holds an unfinished line until `now + window_s`.
#[derive(Debug, Clone)]
pub struct LineJoin {
    pub window_s: f64,
    pub text: String,
    pub pcm: Vec<u8>,
    pub due: Option<f64>,
}

impl LineJoin {
    pub fn new(window_s: f64) -> Self {
        Self {
            window_s,
            text: String::new(),
            pcm: Vec::new(),
            due: None,
        }
    }

    pub fn hold(&mut self, text: impl Into<String>, pcm: Vec<u8>, now: f64) {
        self.text = text.into();
        self.pcm = pcm;
        self.due = Some(now + self.window_s);
    }

    pub fn wait_s(&self, now: f64) -> Option<f64> {
        self.due.map(|d| (d - now).max(0.0))
    }

    pub fn take(&mut self) -> (String, Vec<u8>) {
        self.due = None;
        (std::mem::take(&mut self.text), std::mem::take(&mut self.pcm))
    }

    pub fn join(&mut self, text: &str, pcm: &[u8]) -> (String, Vec<u8>) {
        if self.due.is_none() {
            return (text.to_string(), pcm.to_vec());
        }
        let (held_text, mut held_pcm) = self.take();
        let combined = format!("{held_text} {text}").trim().to_string();
        held_pcm.extend_from_slice(pcm);
        (combined, held_pcm)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct EarlyStats {
    pub started: u64,
    pub used: u64,
    pub discarded: u64,
    pub wait_ms: f64,
    pub turn_triggers: u64,
    pub early_commits: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct EarlybirdUpdate {
    pub text: String,
    pub committed: bool,
    pub committed_text: Option<String>,
    pub confidence: f64,
    pub chunk_ms: u32,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct EarlybirdStats {
    pub chunks_fed: u64,
    pub updates_emitted: u64,
    pub commits: u64,
}

/// Predictive 80ms chunk streaming wrapper backed by any `SttProvider`.
pub struct EarlybirdStream {
    chunk_ms: u32,
    commit_repeats: usize,
    buf: Vec<u8>,
    last_text: String,
    stable_count: usize,
    provider: Arc<dyn SttProvider>,
    pub stats: EarlybirdStats,
}

impl EarlybirdStream {
    pub fn new(provider: Arc<dyn SttProvider>, chunk_ms: u32, commit_repeats: usize) -> Self {
        Self {
            chunk_ms: chunk_ms.max(20),
            commit_repeats: commit_repeats.max(1),
            buf: Vec::new(),
            last_text: String::new(),
            stable_count: 0,
            provider,
            stats: EarlybirdStats::default(),
        }
    }

    pub fn feed_pcm16(&mut self, chunk: &[u8], rate: u32) -> Vec<EarlybirdUpdate> {
        if chunk.is_empty() || rate == 0 {
            return Vec::new();
        }
        self.buf.extend_from_slice(chunk);
        self.stats.chunks_fed += 1;
        let min_bytes = ((rate as usize) * (self.chunk_ms as usize) / 1000) * 2;
        if self.buf.len() < min_bytes {
            return Vec::new();
        }
        let Ok(tr) = self.provider.transcribe(&self.buf, rate) else {
            return Vec::new();
        };
        let txt = tr.text.trim().to_string();
        if !txt.is_empty() && txt == self.last_text {
            self.stable_count += 1;
        } else {
            self.last_text = txt.clone();
            self.stable_count = usize::from(!txt.is_empty());
        }
        let committed = !txt.is_empty() && self.stable_count >= self.commit_repeats;
        if committed {
            self.stats.commits += 1;
        }
        self.stats.updates_emitted += 1;
        vec![EarlybirdUpdate {
            text: txt.clone(),
            committed,
            committed_text: if committed { Some(txt) } else { None },
            confidence: if committed { 0.95 } else { 0.5 },
            chunk_ms: self.chunk_ms,
        }]
    }

    pub fn finish(&mut self, rate: u32) -> EarlybirdUpdate {
        let text = if !self.buf.is_empty() {
            self.provider
                .transcribe(&self.buf, rate)
                .map(|t| t.text.trim().to_string())
                .unwrap_or_else(|_| self.last_text.clone())
        } else {
            self.last_text.clone()
        };
        let committed = !text.is_empty();
        if committed {
            self.stats.commits += 1;
        }
        EarlybirdUpdate {
            text: text.clone(),
            committed,
            committed_text: if committed { Some(text) } else { None },
            confidence: if committed { 1.0 } else { 0.0 },
            chunk_ms: self.chunk_ms,
        }
    }

    pub fn reset(&mut self) {
        self.buf.clear();
        self.last_text.clear();
        self.stable_count = 0;
    }
}

pub trait TurnEndDetector: Send + Sync {
    fn ask_after_ms(&self) -> &[u32];
    fn finished_pcm16(&self, pcm: &[u8], rate: u32) -> bool;
}

/// DATA schema for `decide-when-a-person-finished-talking/read-data/turn-detectors.json` (`turn_tools.py` parity).
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct SmartTurnConfig {
    pub enabled: bool,
    pub model_id: String,
    pub model_filename: String,
    pub sample_rate: u32,
    pub max_audio_seconds: f64,
    pub threshold: f64,
    pub ask_after_ms: Vec<u32>,
    pub providers: Vec<String>,
}

impl Default for SmartTurnConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            model_id: "pipecat-ai/smart-turn-v3".to_string(),
            model_filename: "smart-turn-v3.2-cpu.onnx".to_string(),
            sample_rate: 16_000,
            max_audio_seconds: 8.0,
            threshold: 0.5,
            ask_after_ms: vec![120, 240, 420],
            providers: vec!["CPUExecutionProvider".to_string()],
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct EarlybirdConfig {
    pub enabled: bool,
    pub model_id: String,
    pub chunk_ms: u32,
    pub sample_rate: u32,
    pub commit_repeats: usize,
}

impl Default for EarlybirdConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            model_id: "earlybird-29m".to_string(),
            chunk_ms: 80,
            sample_rate: 16_000,
            commit_repeats: 2,
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(default)]
pub struct TurnDetectorsConfig {
    pub smart_turn: SmartTurnConfig,
    pub earlybird: EarlybirdConfig,
}

impl TurnDetectorsConfig {
    pub fn validate(&self) -> Result<(), LiveAudioError> {
        if self.smart_turn.sample_rate == 0 || self.smart_turn.sample_rate > 192_000 {
            return Err(LiveAudioError::ConfigValidation {
                field: "smart_turn.sample_rate".to_string(),
                reason: "must be in 1..=192000".to_string(),
            });
        }
        if !self.smart_turn.threshold.is_finite()
            || !(0.0..=1.0).contains(&self.smart_turn.threshold)
        {
            return Err(LiveAudioError::ConfigValidation {
                field: "smart_turn.threshold".to_string(),
                reason: "must be finite in [0.0, 1.0]".to_string(),
            });
        }
        if self.earlybird.chunk_ms == 0 || self.earlybird.chunk_ms > 5_000 {
            return Err(LiveAudioError::ConfigValidation {
                field: "earlybird.chunk_ms".to_string(),
                reason: "must be in 1..=5000".to_string(),
            });
        }
        Ok(())
    }
}

/// Load `turn-detectors.json` from an explicit path or sibling `decide-when-a-person-finished-talking` tool directory.
pub fn load_turn_detectors_config(path: Option<&Path>) -> Result<TurnDetectorsConfig, LiveAudioError> {
    if let Some(p) = path {
        let raw = std::fs::read_to_string(p).map_err(|e| LiveAudioError::Io {
            message: format!("failed to read turn detectors config {}: {e}", p.display()),
        })?;
        let cfg: TurnDetectorsConfig =
            serde_json::from_str(&raw).map_err(|e| LiveAudioError::InvalidJson {
                message: e.to_string(),
            })?;
        cfg.validate()?;
        return Ok(cfg);
    }
    let cfg = TurnDetectorsConfig::default();
    cfg.validate()?;
    Ok(cfg)
}

#[derive(Default)]
struct EarlyWorkerResult {
    gen_id: u64,
    text: Option<String>,
}

/// Pure-Rust non-blocking `EarlyTranscriber` state machine (parity with `early.py` + `early_transcript.py`).
///
/// `feed()` NEVER blocks the 30 ms live audio frame path: when a pause or turn-end triggers,
/// `stt.transcribe()` is dispatched onto a background thread tagged with a monotonic generation token.
/// If the speaker resumes before `take()`, the generation advances and any in-flight worker result
/// is discarded cleanly. `take()` collects the pending worker if still valid.
pub struct EarlyTranscriber {
    stt: Arc<dyn SttProvider>,
    pub rate: u32,
    pub after_min_db: f64,
    pub pause_ms: u32,
    pub margin_db: f64,
    pub min_db: f64,
    pub after_margin_db: f64,
    pub noise_db: f64,
    pub require_turn_finished: bool,
    pub stats: EarlyStats,
    turn_detector: Option<Arc<dyn TurnEndDetector>>,
    heard: bool,
    silent_samples: usize,
    snap_len: Option<usize>,
    valid: bool,
    run_gen: u64,
    pending_text: Option<String>,
    worker_result: Arc<Mutex<Option<EarlyWorkerResult>>>,
    worker_handle: Option<JoinHandle<()>>,
    rest: Vec<u8>,
    asked_quiet_ms: HashSet<u32>,
    turn_finished_for_pause: bool,
}

impl EarlyTranscriber {
    pub fn new(stt: Arc<dyn SttProvider>, rate: u32) -> Self {
        Self {
            stt,
            rate: rate.max(1),
            after_min_db: SILENCE_DBFS + 3.0,
            pause_ms: 250,
            margin_db: 12.0,
            min_db: -45.0,
            after_margin_db: 6.0,
            noise_db: -60.0,
            require_turn_finished: false,
            stats: EarlyStats::default(),
            turn_detector: None,
            heard: false,
            silent_samples: 0,
            snap_len: None,
            valid: false,
            run_gen: 0,
            pending_text: None,
            worker_result: Arc::new(Mutex::new(None)),
            worker_handle: None,
            rest: Vec::new(),
            asked_quiet_ms: HashSet::new(),
            turn_finished_for_pause: false,
        }
    }

    pub fn with_pause_ms(mut self, pause_ms: u32) -> Self {
        self.pause_ms = pause_ms;
        self
    }

    pub fn with_turn_detector(mut self, det: Arc<dyn TurnEndDetector>, require: bool) -> Self {
        self.turn_detector = Some(det);
        self.require_turn_finished = require;
        self
    }

    fn window_bytes(&self) -> usize {
        (((self.rate as usize) * WINDOW_MS / 1000) * 2).max(2)
    }

    fn classify_level(&mut self, window: &[u8]) -> &'static str {
        let db = rms_dbfs(window);
        if db > self.min_db.max(self.noise_db + self.margin_db) {
            return "voice";
        }
        let sound = db > self.after_min_db.max(self.noise_db + self.after_margin_db);
        if !self.heard || !sound {
            self.noise_db = 0.95 * self.noise_db + 0.05 * db;
        }
        if sound {
            "sound"
        } else {
            "quiet"
        }
    }

    /// Non-blocking poll for any completed background transcription matching the active generation.
    pub fn poll_ready(&mut self) -> Option<String> {
        if !self.valid {
            return None;
        }
        if let Some(ref txt) = self.pending_text {
            return Some(txt.clone());
        }
        let guard = self.worker_result.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(ref res) = *guard {
            if res.gen_id == self.run_gen {
                if let Some(ref txt) = res.text {
                    self.pending_text = Some(txt.clone());
                    return Some(txt.clone());
                }
            }
        }
        None
    }

    /// Returns true if an early transcription task has been dispatched for the current pause.
    pub fn is_pending(&self) -> bool {
        self.valid
    }

    /// Feed a new PCM16 chunk along with the full recording so far (`audio`).
    /// NEVER blocks on STT network/model inference: dispatches `stt.transcribe()` on a background
    /// worker thread and returns `Some(text)` only if a result is already ready.
    pub fn feed(&mut self, chunk: &[u8], audio: &[u8]) -> Option<String> {
        let mut data = Vec::with_capacity(self.rest.len() + chunk.len());
        data.extend_from_slice(&self.rest);
        data.extend_from_slice(chunk);

        let step = self.window_bytes();
        let whole = data.len() - (data.len() % step);
        self.rest = data[whole..].to_vec();

        for win in data[..whole].chunks_exact(step) {
            let level = self.classify_level(win);
            if level == "quiet" || (level == "sound" && !self.heard) {
                self.silent_samples += step / 2;
                continue;
            }
            if level == "voice" {
                self.heard = true;
            }
            self.silent_samples = 0;
            self.asked_quiet_ms.clear();
            self.turn_finished_for_pause = false;
            if self.snap_len.is_some() && self.valid {
                self.valid = false;
                self.run_gen = self.run_gen.wrapping_add(1);
                self.pending_text = None;
                self.stats.discarded += 1;
            }
        }

        if !self.heard {
            return None;
        }
        if self.valid {
            return self.poll_ready();
        }

        let quiet_ms = (self.silent_samples as f64) * 1000.0 / (self.rate as f64);
        let mut triggered = false;

        if let Some(ref det) = self.turn_detector {
            if !self.turn_finished_for_pause {
                for &pt in det.ask_after_ms() {
                    if quiet_ms >= (pt as f64) && !self.asked_quiet_ms.contains(&pt) {
                        self.asked_quiet_ms.insert(pt);
                        if det.finished_pcm16(audio, self.rate) {
                            self.turn_finished_for_pause = true;
                            self.stats.turn_triggers += 1;
                            triggered = true;
                            break;
                        }
                    }
                }
            }
        }

        if !triggered
            && !self.require_turn_finished
            && (self.silent_samples as u64) * 1000 >= (self.pause_ms as u64) * (self.rate as u64)
        {
            triggered = true;
        }

        if triggered {
            self.snap_len = Some(audio.len());
            self.valid = true;
            self.run_gen = self.run_gen.wrapping_add(1);
            let gen_id = self.run_gen;
            self.pending_text = None;
            self.stats.started += 1;

            let stt = Arc::clone(&self.stt);
            let audio_owned = audio.to_vec();
            let rate = self.rate;
            let result_slot = Arc::clone(&self.worker_result);

            // Detach any finished previous worker handle without blocking feed().
            if let Some(old) = self.worker_handle.take() {
                if old.is_finished() {
                    let _ = old.join();
                }
            }

            let handle = thread::Builder::new()
                .name("early-transcriber".to_string())
                .spawn(move || {
                    let text = stt
                        .transcribe(&audio_owned, rate)
                        .ok()
                        .map(|tr| tr.text.trim().to_string())
                        .filter(|s| !s.is_empty());
                    let mut guard = result_slot.lock().unwrap_or_else(|e| e.into_inner());
                    *guard = Some(EarlyWorkerResult { gen_id, text });
                });
            if let Ok(h) = handle {
                self.worker_handle = Some(h);
            }
        }
        self.poll_ready()
    }

    pub fn take(&mut self) -> Option<String> {
        let t0 = Instant::now();
        let valid = self.valid;
        let expected_gen = self.run_gen;
        let mut text = self.pending_text.take();
        let handle = self.worker_handle.take();

        self.valid = false;
        self.snap_len = None;
        self.asked_quiet_ms.clear();
        self.turn_finished_for_pause = false;

        if !valid {
            return None;
        }

        if text.is_none() {
            if let Some(h) = handle {
                let _ = h.join();
            }
            let guard = self.worker_result.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(ref res) = *guard {
                if res.gen_id == expected_gen {
                    text = res.text.clone();
                }
            }
        }

        let cleaned = text?.trim().to_string();
        if cleaned.is_empty() {
            return None;
        }
        self.stats.used += 1;
        self.stats.wait_ms = t0.elapsed().as_secs_f64() * 1000.0;
        Some(cleaned)
    }

    pub fn cancel(&mut self) {
        self.valid = false;
        self.run_gen = self.run_gen.wrapping_add(1);
        self.snap_len = None;
        self.pending_text = None;
        self.asked_quiet_ms.clear();
        self.turn_finished_for_pause = false;
    }
}
