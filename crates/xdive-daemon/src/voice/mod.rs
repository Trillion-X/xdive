//! Native Pure-Rust Voice Hot Path (`crates/xdive-daemon/src/voice/`).
//!
//! Replaces the 1.17 GB Python `:8767` `/v1/session` voice brain with in-process Rust:
//! - `audio_capture`: 13-byte `MediaFrame` codec, `AudioRingBuffer`, `liblive_audio_dsp.dylib` DSP, `ort` Silero VAD, barge-in
//! - `ring_buffer`: Zero-copy power-of-two `AudioRingBuffer` (262,144 × i16, 512 KB, 5 cursors)
//! - `stt_registry`: Engine-agnostic Open-DATA `SttRegistry` (`voice-engines.json`, fail-closed SPDX gate)
//! - `smart_turn`: Smart Turn v3.2 semantic EOT ONNX scorer (`silence_floor_ms: 600` + prosodic fallback)
//! - `clause_fsm`: Dual-clock `ClauseBoundaryFsm` + Pattern 65 speculative taint & rollback ledger
//! - `kaldi_fbank`: Pure-Rust FFT + 80-bin Kaldi Fbank (WeSpeaker) + 128-bin NeMo log-mel (Parakeet)
//! - `speaker_gate`: WeSpeaker ONNX + `libspeaker_attribution.dylib` voiceprint gate (sticky epoch cache)
//! - `parakeet_stt`: Parakeet TDT 0.6B v3 ONNX (`ort`, INT8-first, zero per-step clones)
//! - `turn_pipeline`: `potion32m_pure_turn.onnx` (`memmap2` safetensors) + `libturn_router.dylib` + dual-clock profile
//! - `fast_reply`: Splash `:8181` static-prefix SSE -> Kokoro `:8179` TTS + parallel actor wake
//! - `session_ws`: Full 46-event `Protocol.swift` `/v1/session` WebSocket server

pub mod audio_capture;
pub mod clause_fsm;
pub mod fast_reply;
pub mod kaldi_fbank;
pub mod own_voice_echo;
pub mod parakeet_stt;
pub mod ring_buffer;
pub mod session_ws;
pub mod smart_turn;
pub mod speaker_gate;
pub mod stt_registry;
pub mod turn_pipeline;

use crate::state::DaemonState;
use crate::voice::audio_capture::SileroVadModel;
use crate::voice::fast_reply::FastReplyClient;
use crate::voice::own_voice_echo::TtsEchoTracker;
use crate::voice::parakeet_stt::{ParakeetSttEngine, SttResult};
use crate::voice::smart_turn::SmartTurnOnnxScorer;
use crate::voice::speaker_gate::{SpeakerGateDecision, SpeakerGateEngine};
use crate::voice::stt_registry::{EarlybirdSidecarAdapter, FluidAudioCoreMlAdapter, SttRegistry};
use crate::voice::turn_pipeline::{
    load_turn_release_profile, PotionTurnClassifier, TurnReleaseProfile,
};
use serde_json::{json, Value};
use std::collections::{HashSet, VecDeque};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

static ORT_INIT_RESULT: OnceLock<Result<PathBuf, String>> = OnceLock::new();

/// Initialize ONNX Runtime once per process via `load-dynamic` from `Contents/Frameworks/libonnxruntime.dylib`
/// or local macOS system/Python paths.
pub fn ensure_ort_initialized() -> Result<&'static Path, String> {
    let res = ORT_INIT_RESULT.get_or_init(|| {
        let Some(dylib) = discover_ort_dylib() else {
            return Err("libonnxruntime.dylib not found on disk".to_string());
        };
        let dylib_str = dylib.to_string_lossy().into_owned();
        let builder = ort::init_from(&dylib_str);
        builder
            .with_name("xdive-daemon")
            .commit()
            .map_err(|e| format!("ort::init_from({dylib_str}) failed: {e}"))?;
        Ok(dylib)
    });
    match res {
        Ok(p) => Ok(p.as_path()),
        Err(e) => Err(e.clone()),
    }
}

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
    // Check anaconda/venv site-packages onnxruntime/capi/libonnxruntime*.dylib
    for base in [
        PathBuf::from("/opt/homebrew/anaconda3/lib"),
        PathBuf::from("/opt/homebrew/lib"),
    ] {
        if let Ok(rd) = fs::read_dir(&base) {
            for entry in rd.flatten() {
                let capi = entry
                    .path()
                    .join("site-packages")
                    .join("onnxruntime")
                    .join("capi");
                if let Ok(capi_rd) = fs::read_dir(&capi) {
                    let mut libs: Vec<PathBuf> = capi_rd
                        .flatten()
                        .map(|e| e.path())
                        .filter(|p| {
                            p.is_file()
                                && p.file_name()
                                    .and_then(|n| n.to_str())
                                    .map(|n| n.starts_with("libonnxruntime") && n.ends_with(".dylib"))
                                    .unwrap_or(false)
                        })
                        .collect();
                    libs.sort();
                    if let Some(found) = libs.pop() {
                        candidates.push(found);
                    }
                }
            }
        }
    }
    candidates.into_iter().find(|p| p.is_file())
}

pub fn discover_silero_onnx() -> Option<PathBuf> {
    if let Ok(env_p) = std::env::var("XDIVE_SILERO_VAD_ONNX") {
        let p = PathBuf::from(env_p.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    let snaps = home
        .join(".cache")
        .join("huggingface")
        .join("hub")
        .join("models--onnx-community--silero-vad")
        .join("snapshots");
    let rd = fs::read_dir(snaps).ok()?;
    let mut found: Vec<PathBuf> = rd
        .flatten()
        .map(|e| e.path().join("onnx").join("model.onnx"))
        .filter(|p| p.is_file())
        .collect();
    found.sort();
    found.pop()
}

#[derive(Debug, Clone)]
pub struct HeardUtterance {
    pub text: String,
    pub target_actors: Vec<String>,
    pub ts_ms: i64,
}

/// Shared voice runtime owned by `DaemonState`, lazily loading ONNX sessions on first use
/// so daemon boot stays < 25 ms while keeping steady-state inference warm in-process.
pub struct VoiceRuntime {
    discovery_roots: Vec<PathBuf>,
    tts_echo: Arc<TtsEchoTracker>,
    fast_reply: FastReplyClient,
    silero: OnceLock<Option<Arc<SileroVadModel>>>,
    stt_registry: OnceLock<Arc<SttRegistry>>,
    smart_turn: OnceLock<Arc<SmartTurnOnnxScorer>>,
    earlybird_sidecar: OnceLock<Option<Arc<EarlybirdSidecarAdapter>>>,
    potion: OnceLock<Option<Arc<PotionTurnClassifier>>>,
    speaker_gate: OnceLock<Arc<SpeakerGateEngine>>,
    active_sessions: Mutex<HashSet<String>>,
    heard_queue: Mutex<VecDeque<HeardUtterance>>,
}

impl VoiceRuntime {
    pub fn new(discovery_roots: Vec<PathBuf>, tts_echo: Arc<TtsEchoTracker>) -> Self {
        let fast_reply = FastReplyClient::from_env_with_echo(Arc::clone(&tts_echo));
        Self {
            discovery_roots,
            tts_echo,
            fast_reply,
            silero: OnceLock::new(),
            stt_registry: OnceLock::new(),
            smart_turn: OnceLock::new(),
            earlybird_sidecar: OnceLock::new(),
            potion: OnceLock::new(),
            speaker_gate: OnceLock::new(),
            active_sessions: Mutex::new(HashSet::new()),
            heard_queue: Mutex::new(VecDeque::with_capacity(64)),
        }
    }

    pub fn tts_echo(&self) -> &Arc<TtsEchoTracker> {
        &self.tts_echo
    }

    pub fn fast_reply(&self) -> &FastReplyClient {
        &self.fast_reply
    }

    pub fn turn_profile(&self) -> TurnReleaseProfile {
        load_turn_release_profile(&self.discovery_roots, None)
    }

    pub fn register_session(&self, session_id: &str) {
        if let Ok(mut g) = self.active_sessions.lock() {
            g.insert(session_id.to_string());
        }
    }

    pub fn unregister_session(&self, session_id: &str) {
        if let Ok(mut g) = self.active_sessions.lock() {
            g.remove(session_id);
        }
    }

    pub fn active_session_count(&self) -> usize {
        self.active_sessions.lock().map(|g| g.len()).unwrap_or(0)
    }

    pub fn enqueue_heard_line(&self, text: &str, targets: &[String]) {
        if let Ok(mut q) = self.heard_queue.lock() {
            if q.len() >= 64 {
                q.pop_front();
            }
            q.push_back(HeardUtterance {
                text: text.to_string(),
                target_actors: targets.to_vec(),
                ts_ms: crate::state::now_epoch_ms(),
            });
        }
    }

    pub fn pop_heard_line(&self, actor_id: Option<&str>) -> Option<HeardUtterance> {
        let mut q = self.heard_queue.lock().ok()?;
        if let Some(target) = actor_id {
            if let Some(pos) = q.iter().position(|u| {
                u.target_actors.is_empty() || u.target_actors.iter().any(|t| t == target)
            }) {
                return q.remove(pos);
            }
            return None;
        }
        q.pop_front()
    }

    /// True when the local Mac has `libonnxruntime.dylib` + an installed local STT artifact
    /// (`parakeet-ultra` CoreML ANE or `parakeet-tdt-0.6b-v3` INT8/FP32 ONNX) + Silero VAD on disk
    /// so `/v1/session` defaults to NATIVE RUST without spawning Python `:8767`.
    pub fn is_native_ready(&self) -> bool {
        discover_ort_dylib().is_some()
            && (ParakeetSttEngine::discover_dir().is_some()
                || FluidAudioCoreMlAdapter::discover_parakeet_ultra_dir().is_some())
            && discover_silero_onnx().is_some()
    }

    pub fn silero_model(&self) -> Option<Arc<SileroVadModel>> {
        self.silero
            .get_or_init(|| {
                ensure_ort_initialized().ok()?;
                let path = discover_silero_onnx()?;
                SileroVadModel::load(&path).ok().map(Arc::new)
            })
            .clone()
    }

    /// Engine-agnostic Open-DATA STT registry (`voice-engines.json` + fail-closed SPDX gate).
    pub fn stt_registry(&self) -> Arc<SttRegistry> {
        Arc::clone(
            self.stt_registry
                .get_or_init(|| Arc::new(SttRegistry::load_from_roots(&self.discovery_roots))),
        )
    }

    /// Smart Turn v3.2 semantic EOT scorer (`ort` CPU EP, `intra_threads = 1`, `silence_floor_ms: 600`).
    pub fn smart_turn_scorer(&self) -> Arc<SmartTurnOnnxScorer> {
        Arc::clone(self.smart_turn.get_or_init(|| {
            let profile = self.turn_profile();
            let scorer = SmartTurnOnnxScorer::discover_and_load().with_thresholds(
                profile.clause_smart_turn_threshold,
                profile.turn_release_smart_turn_threshold,
                profile.turn_release_silence_floor_ms,
            );
            Arc::new(scorer)
        }))
    }

    /// Optional Earlybird-29M predictive word-stream sidecar (NEVER sole authoritative truth!).
    pub fn earlybird_sidecar(&self) -> Option<Arc<EarlybirdSidecarAdapter>> {
        self.earlybird_sidecar
            .get_or_init(|| self.stt_registry().earlybird_sidecar())
            .clone()
    }

    /// Backwards-compatible accessor resolving an installed `ParakeetSttEngine` via `SttRegistry`
    /// (prefers 636 MB INT8 ONNX over 2.37 GB FP32; no hardcoded `parakeet: OnceLock` field!).
    pub fn parakeet_stt(&self) -> Option<Arc<ParakeetSttEngine>> {
        let reg = self.stt_registry();
        if let Some(eng) = reg.parakeet_onnx_engine() {
            return Some(eng);
        }
        ensure_ort_initialized().ok()?;
        let dir = ParakeetSttEngine::discover_dir()?;
        ParakeetSttEngine::load(&dir).ok().map(Arc::new)
    }

    pub fn potion_classifier(&self) -> Option<Arc<PotionTurnClassifier>> {
        self.potion
            .get_or_init(|| {
                ensure_ort_initialized().ok()?;
                PotionTurnClassifier::discover_and_load(&self.discovery_roots).map(Arc::new)
            })
            .clone()
    }

    pub fn speaker_gate(&self) -> Arc<SpeakerGateEngine> {
        Arc::clone(self.speaker_gate.get_or_init(|| {
            let _ = ensure_ort_initialized();
            Arc::new(SpeakerGateEngine::discover())
        }))
    }

    pub fn transcribe_16k(&self, pcm_16k: &[i16]) -> Result<SttResult, String> {
        let reg = self.stt_registry();
        let _ = reg.reload_if_changed();
        let Some(adapter) = reg.authoritative_adapter_for_transcribe() else {
            return Err("no authoritative tier-1 STT engine available in SttRegistry".to_string());
        };
        match adapter.feed_chunk(pcm_16k, 0, false, true)? {
            Some(hyp) => Ok(SttResult {
                token_count: hyp.text.split_whitespace().count(),
                text: hyp.text,
                latency_ms: hyp.latency_ms,
                audio_duration_ms: ((pcm_16k.len() as u64) * 1000) / 16_000,
                engine: format!("{}:{}", hyp.engine_id, hyp.variant_id),
            }),
            None => Ok(SttResult {
                text: String::new(),
                latency_ms: 0.0,
                audio_duration_ms: ((pcm_16k.len() as u64) * 1000) / 16_000,
                engine: format!("{}:{}", adapter.engine_id(), adapter.variant_id()),
                token_count: 0,
            }),
        }
    }

    pub fn gate_speaker_16k(&self, state: &DaemonState, pcm_16k: &[i16]) -> SpeakerGateDecision {
        self.speaker_gate().gate_utterance_16k(state, pcm_16k)
    }

    pub fn gate_speaker_16k_ex(
        &self,
        state: &DaemonState,
        pcm_16k: &[i16],
        captured_during_tts: bool,
    ) -> SpeakerGateDecision {
        self.speaker_gate()
            .gate_utterance_16k_ex(state, pcm_16k, captured_during_tts)
    }

    pub fn readiness_summary(&self) -> Value {
        let ort_path = discover_ort_dylib();
        let silero_path = discover_silero_onnx();
        let parakeet_onnx_dir = ParakeetSttEngine::discover_dir();
        let parakeet_ultra_dir = FluidAudioCoreMlAdapter::discover_parakeet_ultra_dir();
        let smart_turn_path = SmartTurnOnnxScorer::discover_model_path();
        let wespeaker_path = discover_wespeaker_path();
        let profile = self.turn_profile();
        let reg = self.stt_registry();
        let _ = reg.reload_if_changed();
        let reg_json = reg.readiness_json();
        let active_adapter = reg.active_adapter();
        let stt_ready = parakeet_onnx_dir.is_some() || parakeet_ultra_dir.is_some();
        let native_ready = ort_path.is_some() && silero_path.is_some() && stt_ready;
        json!({
            "native_voice_ready": native_ready,
            "ort_dylib_found": ort_path.is_some(),
            "ort_dylib_path": ort_path.map(|p| p.display().to_string()),
            "silero_vad_ready": silero_path.is_some(),
            "silero_vad_path": silero_path.map(|p| p.display().to_string()),
            // Engine-agnostic STT readiness fields (DATA-driven from voice-engines.json)
            "active_stt_engine": reg.active_engine_id(),
            "stt_backend": active_adapter.as_ref().map(|a| a.backend()),
            "stt_compute_unit": active_adapter.as_ref().map(|a| a.compute_unit()),
            "stt_streaming_mode": active_adapter.as_ref().map(|a| a.mode()),
            "stt_authoritative": active_adapter.as_ref().map(|a| a.authoritative_for_commit()).unwrap_or(false),
            "stt_ready": stt_ready,
            "stt_registry": reg_json,
            // Smart Turn v3.2 semantic EOT readiness
            "smart_turn": {
                "model_found": smart_turn_path.is_some(),
                "model_path": smart_turn_path.map(|p| p.display().to_string()),
                "loaded_backend": self.smart_turn.get().map(|s| s.backend_name()),
                "silence_floor_ms": profile.turn_release_silence_floor_ms,
                "clause_threshold": profile.clause_smart_turn_threshold,
                "turn_release_threshold": profile.turn_release_smart_turn_threshold,
            },
            // Backwards-compatible fields kept for existing callers (e.g. session_ws.rs:888)
            "parakeet_stt_ready": stt_ready,
            "parakeet_stt_dir": parakeet_onnx_dir.map(|p| p.display().to_string()),
            "parakeet_ultra_ane_ready": parakeet_ultra_dir.is_some(),
            "parakeet_ultra_ane_dir": parakeet_ultra_dir.map(|p| p.display().to_string()),
            "wespeaker_onnx_ready": wespeaker_path.is_some(),
            "wespeaker_onnx_path": wespeaker_path.map(|p| p.display().to_string()),
            "potion_loaded": self.potion.get().and_then(|o| o.as_ref()).is_some(),
            "active_sessions": self.active_session_count(),
            "turn_profile": profile,
            "splash_url": self.fast_reply.config.splash_url,
            "kokoro_url": self.fast_reply.config.kokoro_url,
            "echo_suppression": self.tts_echo.diagnostics_json(),
        })
    }
}

pub fn discover_wespeaker_path() -> Option<PathBuf> {
    if let Ok(env_p) = std::env::var("XDIVE_WESPEAKER_ONNX") {
        let p = PathBuf::from(env_p.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    let candidates = [
        home.join(".xdive").join("models").join("wespeaker_resnet34.onnx"),
        home.join(".xdive").join("models").join("wespeaker-voxceleb-resnet34-LM.onnx"),
        home.join("Library")
            .join("Application Support")
            .join("xdive")
            .join("models")
            .join("wespeaker-resnet34-onnx")
            .join("voxceleb_resnet34_LM.onnx"),
    ];
    candidates.into_iter().find(|c| c.is_file())
}
