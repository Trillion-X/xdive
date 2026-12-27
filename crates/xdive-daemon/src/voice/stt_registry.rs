//! Engine-agnostic Local STT Registry & `SttAdapter` trait driven 100% by Open-DATA
//! `talk-to-my-ais-by-voice/read-data/voice-engines.json` (v2 & v3 compatible).
//!
//! Enforces fail-closed SPDX `stt_license_policy` at load time (blocking `Fritter-ASR/Fritter`,
//! `Infatoshi/phonon`, NC, GPL, AGPL, LGPL, SSPL, BSL, FSL, and non-Tier-1 licenses).
//!
//! Automatically discovers already-installed on-disk artifacts on Apple Silicon:
//! - `~/Library/Application Support/FluidAudio/Models/parakeet-ultra/` (603 MB CoreML ANE, CC-BY-4.0)
//! - `~/Library/Application Support/xdive/models/parakeet-tdt-0.6b-v3-int8/` (636 MB INT8 ONNX, CC-BY-4.0)
//! - `~/.cache/huggingface/hub/models--istupakov--parakeet-tdt-0.6b-v3-onnx/` (2.37 GB FP32 fallback)
//! - `cohere-transcribe-2.0[-nano]` (Apache-2.0, CoreML / GGUF / MLX)
//! - `moonshine-streaming-{tiny,small,medium}` (MIT, native ergodic streaming)
//! - `earlybird-29m` (MIT, 16 MB — **predictive sidecar ONLY, never sole authoritative truth!**)

use crate::voice::parakeet_stt::ParakeetSttEngine;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Default static CoreML encoder duration buckets (ms) avoiding dynamic-shape recompilation.
pub const DEFAULT_STATIC_SHAPE_BUCKETS_MS: [u32; 4] = [2000, 4000, 8000, 12000];

/// Execution mode reported by an `SttAdapter` purely from `voice-engines.json` DATA.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "mode", rename_all = "snake_case")]
pub enum SttMode {
    /// Engine consumes fixed chunks natively with internal cache (Moonshine v2, Nemotron, Parakeet-EOU).
    NativeChunkStreaming {
        chunk_ms: u32,
        emits_eou_token: bool,
    },
    /// Engine predicts mid-word + confidence (Earlybird-29M sidecar — NEVER authoritative alone!).
    PredictiveWordStream {
        chunk_ms: u32,
        lead_ms: u32,
        guess_words: u8,
    },
    /// Engine decodes windowed segments on pause ticks (Parakeet Ultra CoreML, Parakeet INT8 ONNX, Cohere).
    EarlyPauseWindowed {
        min_audio_ms: u32,
        max_window_ms: u32,
        bucket_ms: Vec<u32>,
    },
}

/// Output hypothesis emitted by any `SttAdapter`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SttHypothesis {
    pub engine_id: String,
    pub variant_id: String,
    pub span_start_sample: u64,
    pub span_end_sample: u64,
    pub text: String,
    #[serde(default)]
    pub words: Vec<(String, f32)>,
    #[serde(default)]
    pub predicted_next: Vec<(String, f32)>,
    pub eou_prob: Option<f32>,
    #[serde(default)]
    pub writes_punctuation: bool,
    pub is_stable: bool,
    pub authoritative_for_commit: bool,
    pub latency_ms: f64,
}

/// Engine-agnostic streaming / early-pause local STT adapter trait.
pub trait SttAdapter: Send + Sync {
    fn engine_id(&self) -> &str;
    fn variant_id(&self) -> &str;
    fn backend(&self) -> &str;
    fn compute_unit(&self) -> &str;
    fn authoritative_for_commit(&self) -> bool;
    fn mode(&self) -> SttMode;
    fn feed_chunk(
        &self,
        pcm_16k: &[i16],
        span_start: u64,
        is_pause_tick: bool,
        is_final: bool,
    ) -> Result<Option<SttHypothesis>, String>;
    /// Which of these names is the likeliest in this sound, if it is at most `within` behind what was written (natural logarithm of the likelihood).
    fn likeliest_name(&self, _pcm_16k: &[i16], _names: &[&str], _within: f32) -> Option<String> {
        None
    }
    fn reset_utterance(&self);
    fn is_installed(&self) -> bool {
        false
    }
    /// Gives back the memory it can load again.
    fn rest(&self) {}
}

/// Fail-closed SPDX commercial-clean license gate parsed from `voice-engines.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SttLicensePolicy {
    #[serde(default = "default_allowed_spdx")]
    pub allowed_spdx: Vec<String>,
    #[serde(default = "default_blocked_tokens")]
    pub blocked_spdx_tokens: Vec<String>,
    #[serde(default = "default_blocked_repos")]
    pub blocked_repo_patterns: Vec<String>,
    #[serde(default = "default_enforcement")]
    pub enforcement: String,
}

fn default_allowed_spdx() -> Vec<String> {
    ["Apache-2.0", "MIT", "BSD-2-Clause", "BSD-3-Clause", "CC-BY-4.0"]
        .into_iter()
        .map(String::from)
        .collect()
}

fn default_blocked_tokens() -> Vec<String> {
    [
        "NC",
        "NONCOMMERCIAL",
        "GPL",
        "AGPL",
        "LGPL",
        "SSPL",
        "BSL",
        "FSL",
        "ALL-RIGHTS-RESERVED",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

fn default_blocked_repos() -> Vec<String> {
    [
        "Fritter-ASR/Fritter",
        "Infatoshi/phonon",
        "kareem-g/swooplet",
        "screenpipe/screenpipe",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

fn default_enforcement() -> String {
    "fail_closed_tier1_only".to_string()
}

impl Default for SttLicensePolicy {
    fn default() -> Self {
        Self {
            allowed_spdx: default_allowed_spdx(),
            blocked_spdx_tokens: default_blocked_tokens(),
            blocked_repo_patterns: default_blocked_repos(),
            enforcement: default_enforcement(),
        }
    }
}

impl SttLicensePolicy {
    pub fn from_json(val: Option<&Value>) -> Self {
        let mut policy = Self::default();
        let Some(obj) = val.and_then(|v| v.as_object()) else {
            return policy;
        };
        let read_str_list = |key: &str| -> Option<Vec<String>> {
            obj.get(key).and_then(|v| v.as_array()).map(|arr| {
                arr.iter()
                    .filter_map(|x| x.as_str().map(|s| s.trim().to_string()))
                    .filter(|s| !s.is_empty())
                    .collect()
            })
        };
        // Support both v2 `tier1_commercial_clean_spdx` and v3 `allowed_spdx`.
        if let Some(list) = read_str_list("allowed_spdx")
            .or_else(|| read_str_list("tier1_commercial_clean_spdx"))
        {
            if !list.is_empty() {
                policy.allowed_spdx = list;
            }
        }
        if let Some(list) = read_str_list("blocked_spdx_tokens") {
            let mut merged = list;
            // Always retain FSL and NONCOMMERCIAL guards even when loading a v2 file.
            for mandatory in ["FSL", "NONCOMMERCIAL", "NC", "GPL", "LGPL", "AGPL"] {
                if !merged.iter().any(|t| t.eq_ignore_ascii_case(mandatory)) {
                    merged.push(mandatory.to_string());
                }
            }
            policy.blocked_spdx_tokens = merged;
        }
        if let Some(list) = read_str_list("blocked_repo_patterns") {
            let mut merged = list;
            for mandatory in ["Fritter-ASR/Fritter", "Infatoshi/phonon"] {
                if !merged.iter().any(|r| r.eq_ignore_ascii_case(mandatory)) {
                    merged.push(mandatory.to_string());
                }
            }
            policy.blocked_repo_patterns = merged;
        }
        if let Some(enf) = obj.get("enforcement").and_then(|v| v.as_str()) {
            if !enf.trim().is_empty() {
                policy.enforcement = enf.trim().to_string();
            }
        }
        policy
    }

    /// Fail-closed validation of `(repo_or_id, spdx_license)`.
    pub fn validate(&self, repo_or_id: &str, spdx_license: &str) -> Result<(), String> {
        let repo_lc = repo_or_id.trim().to_lowercase();
        for pat in &self.blocked_repo_patterns {
            let pat_lc = pat.trim().to_lowercase();
            if !pat_lc.is_empty() && repo_lc.contains(&pat_lc) {
                return Err(format!(
                    "stt_license_policy blocked repo pattern '{pat}' for '{repo_or_id}'"
                ));
            }
        }

        let spdx = spdx_license.trim();
        if spdx.is_empty() {
            return Err(format!(
                "stt_license_policy fail-closed: missing SPDX license for '{repo_or_id}'"
            ));
        }

        let spdx_upper = spdx.to_uppercase();
        // Check exact phrase token for ALL-RIGHTS-RESERVED first.
        for blocked in &self.blocked_spdx_tokens {
            let b_up = blocked.trim().to_uppercase();
            if b_up.contains('-') {
                if spdx_upper.contains(&b_up) {
                    return Err(format!(
                        "stt_license_policy blocked SPDX token '{blocked}' in '{spdx}' for '{repo_or_id}'"
                    ));
                }
            } else {
                let matched = spdx_upper
                    .split(|c: char| !c.is_ascii_alphanumeric())
                    .any(|tok| tok == b_up);
                if matched {
                    return Err(format!(
                        "stt_license_policy blocked SPDX token '{blocked}' in '{spdx}' for '{repo_or_id}'"
                    ));
                }
            }
        }

        if self.enforcement.eq_ignore_ascii_case("fail_closed_tier1_only") {
            let allowed = self
                .allowed_spdx
                .iter()
                .any(|a| a.trim().eq_ignore_ascii_case(spdx));
            if !allowed {
                return Err(format!(
                    "stt_license_policy fail-closed: SPDX '{spdx}' is not in Tier-1 allowlist for '{repo_or_id}'"
                ));
            }
        }
        Ok(())
    }
}

/// Streaming capability metadata declared per engine in `voice-engines.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StreamingCapability {
    #[serde(default = "default_stream_mode")]
    pub mode: String,
    #[serde(default = "default_chunk_ms")]
    pub chunk_ms: u32,
    #[serde(default = "default_min_audio_ms")]
    pub min_audio_ms: u32,
    #[serde(default = "default_max_window_ms")]
    pub max_window_ms: u32,
    #[serde(default = "default_buckets")]
    pub static_shape_buckets_ms: Vec<u32>,
    #[serde(default)]
    pub emits_native_eou: bool,
    /// Whether it writes a full stop where a sentence ends. Said only where it's known.
    #[serde(default)]
    pub writes_punctuation: bool,
    #[serde(default)]
    pub eou_token_id: Option<i32>,
    #[serde(default = "default_lead_ms")]
    pub lead_ms: u32,
    #[serde(default = "default_guess_words")]
    pub guess_words: u8,
    #[serde(default = "default_true")]
    pub authoritative_for_commit: bool,
    #[serde(default = "default_compute_unit")]
    pub preferred_compute_unit: String,
}

fn default_stream_mode() -> String {
    "early_pause_windowed".to_string()
}
fn default_chunk_ms() -> u32 {
    160
}
fn default_min_audio_ms() -> u32 {
    320
}
fn default_max_window_ms() -> u32 {
    12_000
}
fn default_buckets() -> Vec<u32> {
    DEFAULT_STATIC_SHAPE_BUCKETS_MS.to_vec()
}
fn default_lead_ms() -> u32 {
    90
}
fn default_guess_words() -> u8 {
    2
}
fn default_true() -> bool {
    true
}
fn default_compute_unit() -> String {
    "cpu".to_string()
}

impl Default for StreamingCapability {
    fn default() -> Self {
        Self {
            mode: default_stream_mode(),
            chunk_ms: default_chunk_ms(),
            min_audio_ms: default_min_audio_ms(),
            max_window_ms: default_max_window_ms(),
            static_shape_buckets_ms: default_buckets(),
            emits_native_eou: false,
            writes_punctuation: false,
            eou_token_id: None,
            lead_ms: default_lead_ms(),
            guess_words: default_guess_words(),
            authoritative_for_commit: true,
            preferred_compute_unit: default_compute_unit(),
        }
    }
}

impl StreamingCapability {
    pub fn to_stt_mode(&self) -> SttMode {
        match self.mode.as_str() {
            "native_chunk_streaming" => SttMode::NativeChunkStreaming {
                chunk_ms: self.chunk_ms,
                emits_eou_token: self.emits_native_eou,
            },
            "predictive_word_stream" => SttMode::PredictiveWordStream {
                chunk_ms: self.chunk_ms,
                lead_ms: self.lead_ms,
                guess_words: self.guess_words,
            },
            _ => SttMode::EarlyPauseWindowed {
                min_audio_ms: self.min_audio_ms,
                max_window_ms: self.max_window_ms,
                bucket_ms: if self.static_shape_buckets_ms.is_empty() {
                    DEFAULT_STATIC_SHAPE_BUCKETS_MS.to_vec()
                } else {
                    self.static_shape_buckets_ms.clone()
                },
            },
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RuntimeVariantDescriptor {
    pub variant_id: String,
    pub backend: String,
    #[serde(default)]
    pub repo_id: String,
    #[serde(default)]
    pub spdx_license: String,
    #[serde(default)]
    pub quantization: String,
    #[serde(default)]
    pub local_cache_hints: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SttEngineDescriptor {
    pub id: String,
    #[serde(default)]
    pub languages: Vec<String>,
    #[serde(default)]
    pub display_name: String,
    #[serde(default)]
    pub hf_repo_id: String,
    #[serde(default)]
    pub spdx_license: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub backend: Option<String>,
    #[serde(default)]
    pub runtime_variants: Vec<RuntimeVariantDescriptor>,
    #[serde(default)]
    pub streaming_capability: StreamingCapability,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveredModel {
    pub engine_id: String,
    pub variant_id: String,
    pub backend: String,
    pub quantization: String,
    pub path: PathBuf,
    pub authoritative_for_commit: bool,
}

/// Direct transcript result returned by [`FluidAudioCoreMlAdapter::transcribe_pcm16`].
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SttTranscript {
    pub text: String,
    pub backend: String,
    pub latency_ms: f64,
    pub audio_duration_ms: u64,
}

#[cfg(target_os = "macos")]
mod ane_bridge {
    use std::ffi::{c_char, c_int, c_void, CStr, CString};
    use std::os::unix::ffi::OsStrExt;
    use std::path::{Path, PathBuf};

    use libc::{RTLD_LOCAL, RTLD_NOW};
    const TRANSCRIBE_BUF_CAP: usize = 65_536;
    const DYLIB_NAME: &str = "libxdive_parakeet_ane.dylib";
    const DEV_BUILD_REL: &str =
        "tools/talk-to-my-ais-by-voice/do-work/coreml-ane/.build/release/libxdive_parakeet_ane.dylib";

    extern "C" {
        fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
        fn dlerror() -> *const c_char;
    }

    type AneInitFn = unsafe extern "C" fn(*const c_char) -> *mut c_void;
    type AneTranscribeF32Fn =
        unsafe extern "C" fn(*mut c_void, *const f32, usize, *mut c_char, usize) -> c_int;
    type AneNameFn = unsafe extern "C" fn(*mut c_void, *const f32, usize, *const c_char, f32, *mut c_char, usize) -> c_int;
    type AneFreeFn = unsafe extern "C" fn(*mut c_void);

    unsafe fn last_dlerror() -> String {
        let err = dlerror();
        if err.is_null() {
            "unknown dlopen error".to_string()
        } else {
            CStr::from_ptr(err).to_string_lossy().into_owned()
        }
    }

    /// Strict search order for `libxdive_parakeet_ane.dylib`:
    /// 1. `XDIVE_PARAKEET_ANE_DYLIB` env var (if set and non-empty)
    /// 2. Beside running executable / `../Frameworks/libxdive_parakeet_ane.dylib`
    /// 3. Relative dev build path resolved dynamically from `current_exe()` / `current_dir()`
    pub(super) fn candidate_dylib_paths() -> Vec<PathBuf> {
        let mut out = Vec::new();
        let mut push_unique = |p: PathBuf| {
            if !out.contains(&p) {
                out.push(p);
            }
        };

        if let Ok(env_path) = std::env::var("XDIVE_PARAKEET_ANE_DYLIB") {
            let trimmed = env_path.trim();
            if !trimmed.is_empty() {
                push_unique(PathBuf::from(trimmed));
            }
        }

        if let Ok(exe) = std::env::current_exe() {
            if let Some(exe_dir) = exe.parent() {
                push_unique(exe_dir.join(DYLIB_NAME));
                push_unique(exe_dir.join("..").join("Frameworks").join(DYLIB_NAME));
            }
        }

        if let Ok(exe) = std::env::current_exe() {
            for anc in exe.ancestors().take(7) {
                push_unique(anc.join(DEV_BUILD_REL));
            }
        }

        if let Ok(cwd) = std::env::current_dir() {
            for anc in cwd.ancestors().take(5) {
                push_unique(anc.join(DEV_BUILD_REL));
            }
        }

        out
    }

    pub(super) fn discover_dylib_path() -> Option<PathBuf> {
        candidate_dylib_paths().into_iter().find(|p| p.is_file())
    }

    pub(super) struct AneBridgeState {
        // Retained for the process lifetime: macOS Swift dylibs register runtime
        // metadata that is unsafe to dlclose across hot-reloads.
        _lib_handle: *mut c_void,
        model_handle: *mut c_void,
        transcribe_f32: AneTranscribeF32Fn,
        likeliest_name: AneNameFn,
        free_fn: AneFreeFn,
        #[allow(dead_code)]
        pub dylib_path: PathBuf,
        #[allow(dead_code)]
        pub model_dir: PathBuf,
    }

    // Safety: Access is serialized through a `Mutex`; `model_handle` is owned
    // exclusively by this value and freed exactly once in `Drop`.
    unsafe impl Send for AneBridgeState {}
    unsafe impl Sync for AneBridgeState {}

    impl Drop for AneBridgeState {
        fn drop(&mut self) {
            if !self.model_handle.is_null() {
                unsafe {
                    (self.free_fn)(self.model_handle);
                }
                self.model_handle = std::ptr::null_mut();
            }
        }
    }

    impl AneBridgeState {
        pub(super) fn load(model_dir: &Path) -> Result<Self, String> {
            let dylib_path = discover_dylib_path().ok_or_else(|| {
                "libxdive_parakeet_ane.dylib not found in env, app Frameworks, or dev build output"
                    .to_string()
            })?;
            Self::load_from_paths(&dylib_path, model_dir)
        }

        pub(super) fn load_from_paths(dylib_path: &Path, model_dir: &Path) -> Result<Self, String> {
            let c_dylib = CString::new(dylib_path.as_os_str().as_bytes())
                .map_err(|_| format!("invalid dylib path (interior NUL): {}", dylib_path.display()))?;
            let c_model_dir = CString::new(model_dir.as_os_str().as_bytes())
                .map_err(|_| format!("invalid model_dir (interior NUL): {}", model_dir.display()))?;

            // Clear any stale dlerror before dlopen/dlsym.
            unsafe {
                let _ = dlerror();
            }

            let lib_handle = unsafe { dlopen(c_dylib.as_ptr(), RTLD_NOW | RTLD_LOCAL) };
            if lib_handle.is_null() {
                let err = unsafe { last_dlerror() };
                return Err(format!(
                    "dlopen failed for {}: {err}",
                    dylib_path.display()
                ));
            }

            let s_init = unsafe { dlsym(lib_handle, c"xdive_parakeet_ane_init".as_ptr()) };
            let s_transcribe =
                unsafe { dlsym(lib_handle, c"xdive_parakeet_ane_transcribe_f32".as_ptr()) };
            let s_name = unsafe { dlsym(lib_handle, c"xdive_parakeet_ane_likeliest_name".as_ptr()) };
            let s_free = unsafe { dlsym(lib_handle, c"xdive_parakeet_ane_free".as_ptr()) };
            if s_init.is_null() || s_transcribe.is_null() || s_name.is_null() || s_free.is_null() {
                let err = unsafe { last_dlerror() };
                return Err(format!(
                    "missing required xdive_parakeet_ane_* symbols in {}: {err}",
                    dylib_path.display()
                ));
            }

            let init_fn: AneInitFn = unsafe { std::mem::transmute(s_init) };
            let transcribe_f32: AneTranscribeF32Fn = unsafe { std::mem::transmute(s_transcribe) };
            let likeliest_name: AneNameFn = unsafe { std::mem::transmute(s_name) };
            let free_fn: AneFreeFn = unsafe { std::mem::transmute(s_free) };

            let model_handle = unsafe { init_fn(c_model_dir.as_ptr()) };
            if model_handle.is_null() {
                return Err(format!(
                    "xdive_parakeet_ane_init returned NULL for {}",
                    model_dir.display()
                ));
            }

            Ok(Self {
                _lib_handle: lib_handle,
                model_handle,
                transcribe_f32,
                likeliest_name,
                free_fn,
                dylib_path: dylib_path.to_path_buf(),
                model_dir: model_dir.to_path_buf(),
            })
        }

        pub(super) fn transcribe_pcm16(&self, pcm16: &[i16]) -> Result<String, String> {
            if pcm16.is_empty() {
                return Ok(String::new());
            }
            let samples: Vec<f32> = pcm16.iter().map(|&s| s as f32 / 32768.0).collect();
            let mut buf = vec![0_u8; TRANSCRIBE_BUF_CAP];
            let rc = unsafe {
                (self.transcribe_f32)(
                    self.model_handle,
                    samples.as_ptr(),
                    samples.len(),
                    buf.as_mut_ptr() as *mut c_char,
                    buf.len(),
                )
            };
            if rc < 0 {
                return Err(format!(
                    "xdive_parakeet_ane_transcribe_f32 failed with code {rc}"
                ));
            }
            let written = (rc as usize).min(buf.len().saturating_sub(1));
            Ok(String::from_utf8_lossy(&buf[..written]).trim().to_string())
        }

        pub(super) fn likeliest_name(&self, pcm16: &[i16], names: &[&str], within: f32) -> Option<String> {
            let samples: Vec<f32> = pcm16.iter().map(|&s| s as f32 / 32768.0).collect();
            let names = CString::new(names.join("\n")).ok()?;
            let mut buf = vec![0_u8; TRANSCRIBE_BUF_CAP];
            let written = unsafe {
                (self.likeliest_name)(self.model_handle, samples.as_ptr(), samples.len(), names.as_ptr(), within, buf.as_mut_ptr() as *mut c_char, buf.len())
            };
            let name = buf.get(..usize::try_from(written).ok()?)?;
            (!name.is_empty()).then(|| String::from_utf8_lossy(name).into_owned())
        }
    }
}

#[cfg(target_os = "macos")]
enum AneBridgeSlot {
    Uninitialized,
    Ready(ane_bridge::AneBridgeState),
    Unavailable(String),
}

#[cfg(not(target_os = "macos"))]
enum AneBridgeSlot {
    Uninitialized,
    Unavailable(String),
}

/// CoreML ANE adapter for `moondream/parakeet-ultra` (`*.mlmodelc`).
///
/// Discovers compiled CoreML bundles on disk (`Encoder.mlmodelc`, `Decoder.mlmodelc`,
/// `JointDecisionv3.mlmodelc`, `Preprocessor.mlmodelc`) and dynamically loads
/// `libxdive_parakeet_ane.dylib` via POSIX `dlopen`/`dlsym` on macOS.
/// Only falls back to the attached authoritative ONNX adapter if the dylib or
/// `.mlmodelc` directory is unavailable or fails to initialize.
pub struct FluidAudioCoreMlAdapter {
    pub engine_id: String,
    pub variant_id: String,
    pub model_dir: Option<PathBuf>,
    pub streaming: StreamingCapability,
    fallback: Option<Arc<dyn SttAdapter>>,
    ane_state: Mutex<AneBridgeSlot>,
}

impl FluidAudioCoreMlAdapter {
    pub fn new(
        engine_id: String,
        variant_id: String,
        model_dir: Option<PathBuf>,
        streaming: StreamingCapability,
        fallback: Option<Arc<dyn SttAdapter>>,
    ) -> Self {
        Self {
            engine_id,
            variant_id,
            model_dir,
            streaming,
            fallback,
            ane_state: Mutex::new(AneBridgeSlot::Uninitialized),
        }
    }

    pub fn discover_parakeet_ultra_dir() -> Option<PathBuf> {
        if let Ok(env_dir) = std::env::var("XDIVE_PARAKEET_ULTRA_COREML_DIR") {
            let p = PathBuf::from(env_dir.trim());
            if is_valid_fluidaudio_coreml_dir(&p) {
                return Some(p);
            }
        }
        let home = home_dir();
        let dir = home
            .join("Library")
            .join("Application Support")
            .join("FluidAudio")
            .join("Models")
            .join("parakeet-ultra");
        if is_valid_fluidaudio_coreml_dir(&dir) {
            Some(dir)
        } else {
            None
        }
    }

    pub fn discover_ane_dylib_path() -> Option<PathBuf> {
        #[cfg(target_os = "macos")]
        {
            ane_bridge::discover_dylib_path()
        }
        #[cfg(not(target_os = "macos"))]
        {
            None
        }
    }

    /// Run CoreML ANE transcription via the lazily initialized `libxdive_parakeet_ane.dylib`.
    /// Returns:
    /// - `Ok(Some(transcript))` when ANE executed successfully.
    /// - `Ok(None)` when the dylib or `.mlmodelc` dir is unavailable or failed to init
    ///   (signaling caller to fall back to ONNX if attached).
    /// - `Err(msg)` when the ANE engine was initialized and inference returned an error.
    fn try_transcribe_ane(&self, pcm16: &[i16]) -> Result<Option<SttTranscript>, String> {
        let audio_duration_ms = (pcm16.len() as u64).saturating_mul(1000) / 16_000;
        let mut slot = self
            .ane_state
            .lock()
            .map_err(|_| "fluidaudio_coreml ANE mutex poisoned".to_string())?;

        #[cfg(target_os = "macos")]
        {
            if matches!(*slot, AneBridgeSlot::Uninitialized) {
                let model_dir = self
                    .model_dir
                    .clone()
                    .or_else(Self::discover_parakeet_ultra_dir);
                match model_dir {
                    Some(ref dir) if is_valid_fluidaudio_coreml_dir(dir) => {
                        match ane_bridge::AneBridgeState::load(dir) {
                            Ok(state) => {
                                *slot = AneBridgeSlot::Ready(state);
                            }
                            Err(why) => {
                                *slot = AneBridgeSlot::Unavailable(why);
                            }
                        }
                    }
                    Some(ref dir) => {
                        *slot = AneBridgeSlot::Unavailable(format!(
                            "invalid CoreML ANE model dir: {}",
                            dir.display()
                        ));
                    }
                    None => {
                        *slot = AneBridgeSlot::Unavailable(
                            "parakeet-ultra CoreML ANE model dir not found".to_string(),
                        );
                    }
                }
            }

            match &*slot {
                AneBridgeSlot::Ready(state) => {
                    let t0 = Instant::now();
                    let text = state.transcribe_pcm16(pcm16)?;
                    Ok(Some(SttTranscript {
                        text,
                        backend: "fluidaudio_coreml_ane".to_string(),
                        latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
                        audio_duration_ms,
                    }))
                }
                AneBridgeSlot::Unavailable(_) | AneBridgeSlot::Uninitialized => Ok(None),
            }
        }

        #[cfg(not(target_os = "macos"))]
        {
            if matches!(*slot, AneBridgeSlot::Uninitialized) {
                *slot = AneBridgeSlot::Unavailable(
                    "fluidaudio_coreml ANE bridge is only supported on macOS".to_string(),
                );
            }
            let _ = audio_duration_ms;
            Ok(None)
        }
    }

    fn ane_unavailable_reason(&self) -> String {
        if let Ok(slot) = self.ane_state.lock() {
            if let AneBridgeSlot::Unavailable(ref why) = *slot {
                return why.clone();
            }
        }
        "fluidaudio_coreml ANE bridge unavailable".to_string()
    }

    /// Transcribe 16 kHz mono PCM16 audio on Apple Neural Engine via
    /// `libxdive_parakeet_ane.dylib`, falling back to the attached ONNX adapter
    /// only when the dylib or `.mlmodelc` directory is unavailable or fails to init.
    pub fn transcribe_pcm16(&self, pcm16: &[i16]) -> Result<SttTranscript, String> {
        let audio_duration_ms = (pcm16.len() as u64).saturating_mul(1000) / 16_000;
        if let Some(tr) = self.try_transcribe_ane(pcm16)? {
            return Ok(tr);
        }
        if let Some(ref fb) = self.fallback {
            let t0 = Instant::now();
            let text = fb
                .feed_chunk(pcm16, 0, false, true)?
                .map(|h| h.text)
                .unwrap_or_default();
            return Ok(SttTranscript {
                text,
                backend: fb.backend().to_string(),
                latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
                audio_duration_ms,
            });
        }
        Err(format!(
            "{} and no fallback ONNX adapter attached",
            self.ane_unavailable_reason()
        ))
    }
}

pub fn is_valid_fluidaudio_coreml_dir(dir: &Path) -> bool {
    dir.join("Encoder.mlmodelc").is_dir()
        && dir.join("Decoder.mlmodelc").is_dir()
        && dir.join("JointDecisionv3.mlmodelc").is_dir()
        && dir.join("Preprocessor.mlmodelc").is_dir()
}

impl SttAdapter for FluidAudioCoreMlAdapter {
    fn engine_id(&self) -> &str {
        &self.engine_id
    }
    fn variant_id(&self) -> &str {
        &self.variant_id
    }
    fn backend(&self) -> &str {
        "fluidaudio_coreml"
    }
    fn compute_unit(&self) -> &str {
        "cpu_and_neural_engine"
    }
    fn authoritative_for_commit(&self) -> bool {
        self.streaming.authoritative_for_commit
    }
    fn mode(&self) -> SttMode {
        self.streaming.to_stt_mode()
    }
    fn feed_chunk(
        &self,
        pcm_16k: &[i16],
        span_start: u64,
        is_pause_tick: bool,
        is_final: bool,
    ) -> Result<Option<SttHypothesis>, String> {
        if !is_pause_tick && !is_final {
            return Ok(None);
        }
        let audio_ms = (pcm_16k.len() as u32).saturating_mul(1000) / 16_000;
        if !is_final && audio_ms < self.streaming.min_audio_ms {
            return Ok(None);
        }
        if let Some(tr) = self.try_transcribe_ane(pcm_16k)? {
            return Ok(Some(SttHypothesis {
                engine_id: self.engine_id.clone(),
                variant_id: self.variant_id.clone(),
                span_start_sample: span_start,
                span_end_sample: span_start + pcm_16k.len() as u64,
                text: tr.text,
                words: Vec::new(),
                predicted_next: Vec::new(),
                eou_prob: None,
                writes_punctuation: self.streaming.writes_punctuation,
                is_stable: is_final || audio_ms >= self.streaming.min_audio_ms,
                authoritative_for_commit: self.streaming.authoritative_for_commit,
                latency_ms: tr.latency_ms,
            }));
        }
        if let Some(ref fb) = self.fallback {
            return fb.feed_chunk(pcm_16k, span_start, is_pause_tick, is_final);
        }
        Err(format!(
            "{} and no fallback ONNX adapter attached",
            self.ane_unavailable_reason()
        ))
    }
    #[cfg(target_os = "macos")]
    fn likeliest_name(&self, pcm_16k: &[i16], names: &[&str], within: f32) -> Option<String> {
        match &*self.ane_state.lock().ok()? {
            AneBridgeSlot::Ready(ears) => ears.likeliest_name(pcm_16k, names, within),
            _ => None,
        }
    }
    fn reset_utterance(&self) {
        if let Some(ref fb) = self.fallback {
            fb.reset_utterance();
        }
    }
    fn is_installed(&self) -> bool {
        self.model_dir
            .as_deref()
            .map(is_valid_fluidaudio_coreml_dir)
            .unwrap_or(false)
    }
    fn rest(&self) {
        if let Ok(mut slot) = self.ane_state.lock() {
            *slot = AneBridgeSlot::Uninitialized;
        }
        if let Some(ref fb) = self.fallback {
            fb.rest();
        }
    }
}

/// ONNX Runtime TDT adapter preferring `parakeet-tdt-0.6b-v3-int8` (636 MB) over FP32 (2.37 GB).
pub struct OnnxTdtAdapter {
    pub engine_id: String,
    pub variant_id: String,
    pub model_dir: Option<PathBuf>,
    pub streaming: StreamingCapability,
    engine: RwLock<Option<Arc<ParakeetSttEngine>>>,
}

impl OnnxTdtAdapter {
    pub fn new(
        engine_id: String,
        variant_id: String,
        model_dir: Option<PathBuf>,
        streaming: StreamingCapability,
        engine: Option<Arc<ParakeetSttEngine>>,
    ) -> Self {
        Self {
            engine_id,
            variant_id,
            model_dir,
            streaming,
            engine: RwLock::new(engine),
        }
    }

    pub fn attach_engine(&self, engine: Arc<ParakeetSttEngine>) {
        if let Ok(mut g) = self.engine.write() {
            *g = Some(engine);
        }
    }

    pub fn loaded_engine(&self) -> Option<Arc<ParakeetSttEngine>> {
        self.engine.read().ok().and_then(|g| g.clone())
    }

    fn ensure_loaded(&self) -> Option<Arc<ParakeetSttEngine>> {
        if let Some(existing) = self.loaded_engine() {
            return Some(existing);
        }
        // The folder that was there at the start can be another program's, with nothing in it that loads.
        let found = self.engine_id.contains("parakeet").then(ParakeetSttEngine::discover_dir).flatten();
        let _ = crate::voice::ensure_ort_initialized();
        let loaded = self.model_dir.iter().chain(&found).find_map(|dir| ParakeetSttEngine::load(dir).ok()).map(Arc::new)?;
        self.attach_engine(Arc::clone(&loaded));
        Some(loaded)
    }
}

impl SttAdapter for OnnxTdtAdapter {
    fn engine_id(&self) -> &str {
        &self.engine_id
    }
    fn variant_id(&self) -> &str {
        &self.variant_id
    }
    fn backend(&self) -> &str {
        "onnx_asr"
    }
    fn compute_unit(&self) -> &str {
        &self.streaming.preferred_compute_unit
    }
    fn is_installed(&self) -> bool {
        self.loaded_engine().is_some()
            || self.model_dir.as_ref().map(|p| p.exists()).unwrap_or(false)
    }
    fn authoritative_for_commit(&self) -> bool {
        self.streaming.authoritative_for_commit
    }
    fn mode(&self) -> SttMode {
        self.streaming.to_stt_mode()
    }
    fn feed_chunk(
        &self,
        pcm_16k: &[i16],
        span_start: u64,
        is_pause_tick: bool,
        is_final: bool,
    ) -> Result<Option<SttHypothesis>, String> {
        if !is_pause_tick && !is_final {
            return Ok(None);
        }
        let audio_ms = (pcm_16k.len() as u32).saturating_mul(1000) / 16_000;
        if !is_final && audio_ms < self.streaming.min_audio_ms {
            return Ok(None);
        }
        let t0 = Instant::now();
        let Some(engine) = self.ensure_loaded() else {
            return Err(format!(
                "onnx_asr model unavailable for engine '{}' variant '{}'",
                self.engine_id, self.variant_id
            ));
        };
        let res = engine.transcribe_16k(pcm_16k)?;
        Ok(Some(SttHypothesis {
            engine_id: self.engine_id.clone(),
            variant_id: self.variant_id.clone(),
            span_start_sample: span_start,
            span_end_sample: span_start + pcm_16k.len() as u64,
            text: res.text,
            words: Vec::new(),
            predicted_next: Vec::new(),
            eou_prob: None,
            writes_punctuation: self.streaming.writes_punctuation,
            is_stable: is_final || audio_ms >= self.streaming.min_audio_ms,
            authoritative_for_commit: self.streaming.authoritative_for_commit,
            latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
        }))
    }
    fn reset_utterance(&self) {}
    fn rest(&self) {
        if let Ok(mut engine) = self.engine.write() {
            *engine = None;
        }
    }
}

/// Descriptor-backed adapter for windowed seq2seq engines (`cohere-transcribe-2.0[-nano]`).
pub struct CohereWindowAdapter {
    pub engine_id: String,
    pub variant_id: String,
    pub backend: String,
    pub model_path: Option<PathBuf>,
    pub streaming: StreamingCapability,
}

impl SttAdapter for CohereWindowAdapter {
    fn engine_id(&self) -> &str {
        &self.engine_id
    }
    fn variant_id(&self) -> &str {
        &self.variant_id
    }
    fn backend(&self) -> &str {
        &self.backend
    }
    fn compute_unit(&self) -> &str {
        &self.streaming.preferred_compute_unit
    }
    fn is_installed(&self) -> bool {
        self.model_path.as_ref().map(|p| p.exists()).unwrap_or(false)
    }
    fn authoritative_for_commit(&self) -> bool {
        self.streaming.authoritative_for_commit
    }
    fn mode(&self) -> SttMode {
        self.streaming.to_stt_mode()
    }
    fn feed_chunk(
        &self,
        _pcm_16k: &[i16],
        _span_start: u64,
        is_pause_tick: bool,
        is_final: bool,
    ) -> Result<Option<SttHypothesis>, String> {
        if !is_pause_tick && !is_final {
            return Ok(None);
        }
        Err(format!(
            "engine '{}' ({}) is registered cleanly but weights/runtime are not installed on disk",
            self.engine_id, self.backend
        ))
    }
    fn reset_utterance(&self) {}
}

/// Descriptor-backed adapter for native ergodic streaming engines (`moonshine-streaming-*`, MIT).
pub struct MoonshineStreamingAdapter {
    pub engine_id: String,
    pub variant_id: String,
    pub backend: String,
    pub model_path: Option<PathBuf>,
    pub streaming: StreamingCapability,
}

impl SttAdapter for MoonshineStreamingAdapter {
    fn engine_id(&self) -> &str {
        &self.engine_id
    }
    fn variant_id(&self) -> &str {
        &self.variant_id
    }
    fn backend(&self) -> &str {
        &self.backend
    }
    fn compute_unit(&self) -> &str {
        &self.streaming.preferred_compute_unit
    }
    fn is_installed(&self) -> bool {
        self.model_path.as_ref().map(|p| p.exists()).unwrap_or(false)
    }
    fn authoritative_for_commit(&self) -> bool {
        self.streaming.authoritative_for_commit
    }
    fn mode(&self) -> SttMode {
        SttMode::NativeChunkStreaming {
            chunk_ms: self.streaming.chunk_ms,
            emits_eou_token: self.streaming.emits_native_eou,
        }
    }
    fn feed_chunk(
        &self,
        _pcm_16k: &[i16],
        _span_start: u64,
        _is_pause_tick: bool,
        _is_final: bool,
    ) -> Result<Option<SttHypothesis>, String> {
        Err(format!(
            "streaming engine '{}' ({}) is registered cleanly but weights/runtime are not installed on disk",
            self.engine_id, self.backend
        ))
    }
    fn reset_utterance(&self) {}
}

/// Predictive word-stream sidecar adapter (`earlybird-29m`, MIT, 16 MB).
///
/// **INVARIANT:** `authoritative_for_commit()` ALWAYS returns `false`.
/// Earlybird has 32% WER at 10 dB chatter and 1.3–6 rewrites/word — it is strictly a
/// speculative trigger / pre-warm sidecar, NEVER sole authoritative transcript truth.
pub struct EarlybirdSidecarAdapter {
    pub engine_id: String,
    pub model_path: Option<PathBuf>,
    pub chunk_ms: u32,
    pub lead_ms: u32,
    pub guess_words: u8,
}

impl EarlybirdSidecarAdapter {
    pub fn discover() -> Self {
        let home = home_dir();
        let snaps = home
            .join(".cache")
            .join("huggingface")
            .join("hub")
            .join("models--sahilmahendrakar--Earlybird-29M")
            .join("snapshots");
        let model_path = fs::read_dir(snaps).ok().and_then(|rd| {
            let mut dirs: Vec<PathBuf> = rd
                .flatten()
                .map(|e| e.path().join("earlybird.safetensors"))
                .filter(|p| p.is_file())
                .collect();
            dirs.sort();
            dirs.pop()
        });
        Self {
            engine_id: "earlybird-29m".to_string(),
            model_path,
            chunk_ms: 80,
            lead_ms: 90,
            guess_words: 2,
        }
    }

    pub fn weights_present(&self) -> bool {
        self.model_path.as_ref().map(|p| p.is_file()).unwrap_or(false)
    }
}

impl SttAdapter for EarlybirdSidecarAdapter {
    fn engine_id(&self) -> &str {
        &self.engine_id
    }
    fn variant_id(&self) -> &str {
        "safetensors_4bit_sidecar"
    }
    fn backend(&self) -> &str {
        "earlybird_predictive"
    }
    fn compute_unit(&self) -> &str {
        "cpu"
    }
    fn authoritative_for_commit(&self) -> bool {
        // Hard invariant: Earlybird-29M is NEVER sole authoritative truth.
        false
    }
    fn mode(&self) -> SttMode {
        SttMode::PredictiveWordStream {
            chunk_ms: self.chunk_ms,
            lead_ms: self.lead_ms,
            guess_words: self.guess_words,
        }
    }
    fn feed_chunk(
        &self,
        _pcm_16k: &[i16],
        _span_start: u64,
        _is_pause_tick: bool,
        _is_final: bool,
    ) -> Result<Option<SttHypothesis>, String> {
        if !self.weights_present() {
            return Ok(None);
        }
        Err("earlybird-29m custom 4-bit safetensors requires one-time FP16/ONNX export for pure-Rust execution".to_string())
    }
    fn reset_utterance(&self) {}
}

struct RegistryState {
    schema_version: u32,
    license_policy: SttLicensePolicy,
    role_defaults: HashMap<String, Vec<String>>,
    fallback_engine_id: String,
    active_role: String,
    active_engine_id: String,
    descriptors: Vec<SttEngineDescriptor>,
    custom: Vec<Value>,
    blocked_entries: Vec<(String, String)>,
    adapters: HashMap<String, Arc<dyn SttAdapter>>,
    discovered_models: Vec<DiscoveredModel>,
    earlybird_sidecar: Option<Arc<EarlybirdSidecarAdapter>>,
    source_path: Option<PathBuf>,
    source_mtime: Option<SystemTime>,
    /// None: it stays, because this computer has plenty of memory.
    rest_after: Option<Duration>,
}

/// Engine-agnostic Open-DATA registry of local STT engines with fail-closed SPDX policy
/// and mtime-based hot-reload, plus hot-reloaded personal vocabulary lexicon.
pub struct SttRegistry {
    inner: RwLock<RegistryState>,
    lexicon: Arc<PersonalLexicon>,
    /// When somebody needed it last. None while it rests.
    needed: Mutex<Option<Instant>>,
    /// It has turned sound into words, or tried to, since it rested last. A Mac that has never prepared the model needs half a minute first.
    ready: AtomicBool,
}

/// Hot-reloaded personal vocabulary lexicon (`~/.xdive/personal-lexicon.json`).
///
/// Supports either:
/// - JSON array of strings: `["Ethös", "Trillion X", "xDive", "Federer"]`
/// - JSON object: `{ "terms": [...], "replacements": { "wrong": "right" } }`
///
/// Checks file `(exists, mtime, len)` on each access for near-zero hot-path overhead
/// and survives missing or malformed files gracefully without panicking.
pub struct PersonalLexicon {
    path: RwLock<PathBuf>,
    cache: RwLock<LexiconCache>,
}

#[derive(Debug, Clone, Default)]
struct LexiconRule {
    needle_folded: Vec<char>,
    replacement: String,
    has_explicit_casing: bool,
}

#[derive(Debug, Clone, Default)]
struct LexiconCache {
    initialized: bool,
    last_stat: Option<(SystemTime, u64)>,
    terms: Vec<String>,
    replacements: BTreeMap<String, String>,
    rules: Vec<LexiconRule>,
    last_error: Option<String>,
    updated_at_mtime_ms: Option<u64>,
}

impl PersonalLexicon {
    pub fn default_path() -> PathBuf {
        if let Ok(env_p) = std::env::var("XDIVE_PERSONAL_LEXICON_JSON") {
            let trimmed = env_p.trim();
            if !trimmed.is_empty() {
                return PathBuf::from(trimmed);
            }
        }
        home_dir().join(".xdive").join("personal-lexicon.json")
    }

    pub fn new(path: PathBuf) -> Self {
        Self {
            path: RwLock::new(path),
            cache: RwLock::new(LexiconCache::default()),
        }
    }

    pub fn set_path(&self, path: PathBuf) {
        if let Ok(mut p) = self.path.write() {
            *p = path;
        }
        if let Ok(mut c) = self.cache.write() {
            *c = LexiconCache::default();
        }
        let _ = self.reload_if_changed();
    }

    pub fn path(&self) -> PathBuf {
        self.path
            .read()
            .map(|p| p.clone())
            .unwrap_or_else(|_| Self::default_path())
    }

    /// Hot-reload `personal-lexicon.json` iff its `(mtime, len)` changed on disk.
    /// Returns `Ok(true)` when a fresh valid file was loaded, `Ok(false)` when unchanged/missing/invalid.
    pub fn reload_if_changed(&self) -> Result<bool, String> {
        let path = self.path();
        let meta_stat = fs::metadata(&path).ok().and_then(|m| {
            let mtime = m.modified().ok()?;
            Some((mtime, m.len()))
        });
        {
            let Ok(c) = self.cache.read() else {
                return Err("personal_lexicon cache lock poisoned".to_string());
            };
            if c.initialized && c.last_stat == meta_stat {
                return Ok(false);
            }
        }

        let mut c = self
            .cache
            .write()
            .map_err(|_| "personal_lexicon cache lock poisoned".to_string())?;
        if c.initialized && c.last_stat == meta_stat {
            return Ok(false);
        }
        c.initialized = true;
        c.last_stat = meta_stat;

        let Some((mtime, _len)) = meta_stat else {
            // File missing — clear stale rules cleanly without erroring.
            c.terms.clear();
            c.replacements.clear();
            c.rules.clear();
            c.last_error = None;
            c.updated_at_mtime_ms = None;
            return Ok(false);
        };

        let raw = match fs::read_to_string(&path) {
            Ok(s) => s,
            Err(e) => {
                c.last_error = Some(format!("read {}: {e}", path.display()));
                return Ok(false);
            }
        };
        let val: Value = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(e) => {
                // Survive malformed JSON gracefully: retain previous valid rules.
                c.last_error = Some(format!("parse {}: {e}", path.display()));
                return Ok(false);
            }
        };
        let Some((terms, replacements)) = parse_lexicon_value(&val) else {
            c.last_error = Some(format!(
                "invalid lexicon schema in {} (expected array of strings or {{terms, replacements}})",
                path.display()
            ));
            return Ok(false);
        };

        c.rules = compile_lexicon_rules(&terms, &replacements);
        c.terms = terms;
        c.replacements = replacements;
        c.last_error = None;
        c.updated_at_mtime_ms = mtime
            .duration_since(UNIX_EPOCH)
            .ok()
            .map(|d| d.as_millis() as u64);
        Ok(true)
    }

    /// Apply case-preserving word-boundary lexicon replacements to an STT transcript.
    pub fn apply(&self, text: &str) -> String {
        if text.is_empty() {
            return String::new();
        }
        let _ = self.reload_if_changed();
        let Ok(c) = self.cache.read() else {
            return text.to_string();
        };
        if c.rules.is_empty() {
            return text.to_string();
        }
        apply_lexicon_rules(text, &c.rules)
    }

    pub fn vocabulary_hints(&self) -> Vec<String> {
        let _ = self.reload_if_changed();
        let Ok(c) = self.cache.read() else {
            return Vec::new();
        };
        build_vocabulary_hints(&c.terms, &c.replacements)
    }

    pub fn get_json(&self) -> Value {
        let _ = self.reload_if_changed();
        let path = self.path();
        let Ok(c) = self.cache.read() else {
            return json!({ "ok": false, "error": "personal_lexicon lock poisoned" });
        };
        let hints = build_vocabulary_hints(&c.terms, &c.replacements);
        let mut out = json!({
            "ok": true,
            "path": path.display().to_string(),
            "loaded": path.is_file() && c.last_error.is_none(),
            "terms": c.terms,
            "replacements": c.replacements,
            "vocabulary_hints": hints,
            "rule_count": c.rules.len(),
            "updated_at_mtime_ms": c.updated_at_mtime_ms,
        });
        if let Some(ref err) = c.last_error {
            out["last_error"] = Value::String(err.clone());
        }
        out
    }

    /// Update & atomically persist `personal-lexicon.json`.
    /// Accepts array of strings (merged unless `?replace` / `"replace": true` in object form)
    /// or `{ "terms": [...], "replacements": { "wrong": "right" }, "replace": bool }`.
    pub fn update_from_json(&self, patch: &Value) -> Result<Value, String> {
        let _ = self.reload_if_changed();
        let replace_all = patch
            .as_object()
            .and_then(|o| o.get("replace"))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let (mut terms, mut replacements) = if replace_all {
            (Vec::new(), BTreeMap::new())
        } else {
            let c = self
                .cache
                .read()
                .map_err(|_| "personal_lexicon cache lock poisoned".to_string())?;
            (c.terms.clone(), c.replacements.clone())
        };

        let Some((patch_terms, patch_repls)) = parse_lexicon_value(patch) else {
            return Err(
                "lexicon payload must be a JSON array of strings or an object with 'terms' / 'replacements'"
                    .to_string(),
            );
        };

        for t in patch_terms {
            if !terms.iter().any(|existing| existing.eq_ignore_ascii_case(&t)) {
                terms.push(t);
            }
        }
        for (wrong, right) in patch_repls {
            replacements.insert(wrong, right);
        }

        let path = self.path();
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("create lexicon dir {}: {e}", parent.display()))?;
            }
        }
        let doc = json!({
            "terms": terms,
            "replacements": replacements,
        });
        let serialized = serde_json::to_string_pretty(&doc)
            .map_err(|e| format!("serialize lexicon JSON: {e}"))?;
        let tmp_path = path.with_extension("json.tmp");
        fs::write(&tmp_path, &serialized)
            .map_err(|e| format!("write lexicon tmp {}: {e}", tmp_path.display()))?;
        fs::rename(&tmp_path, &path)
            .map_err(|e| format!("rename lexicon {}: {e}", path.display()))?;

        // Force cache refresh on next read (even within same filesystem mtime tick).
        if let Ok(mut c) = self.cache.write() {
            c.initialized = false;
            c.last_stat = None;
        }
        Ok(self.get_json())
    }
}

struct LexiconDecoratedAdapter {
    inner: Arc<dyn SttAdapter>,
    lexicon: Arc<PersonalLexicon>,
}

impl SttAdapter for LexiconDecoratedAdapter {
    fn engine_id(&self) -> &str {
        self.inner.engine_id()
    }
    fn variant_id(&self) -> &str {
        self.inner.variant_id()
    }
    fn backend(&self) -> &str {
        self.inner.backend()
    }
    fn compute_unit(&self) -> &str {
        self.inner.compute_unit()
    }
    fn authoritative_for_commit(&self) -> bool {
        self.inner.authoritative_for_commit()
    }
    fn mode(&self) -> SttMode {
        self.inner.mode()
    }
    fn feed_chunk(
        &self,
        pcm_16k: &[i16],
        span_start: u64,
        is_pause_tick: bool,
        is_final: bool,
    ) -> Result<Option<SttHypothesis>, String> {
        let Some(mut hyp) = self
            .inner
            .feed_chunk(pcm_16k, span_start, is_pause_tick, is_final)?
        else {
            return Ok(None);
        };
        if !hyp.text.is_empty() {
            hyp.text = self.lexicon.apply(&hyp.text);
        }
        Ok(Some(hyp))
    }
    fn likeliest_name(&self, pcm_16k: &[i16], names: &[&str], within: f32) -> Option<String> {
        self.inner.likeliest_name(pcm_16k, names, within)
    }
    fn reset_utterance(&self) {
        self.inner.reset_utterance();
    }
    fn is_installed(&self) -> bool {
        self.inner.is_installed()
    }
}

fn parse_lexicon_value(val: &Value) -> Option<(Vec<String>, BTreeMap<String, String>)> {
    let mut terms = Vec::new();
    let mut replacements = BTreeMap::new();
    match val {
        Value::Array(arr) => {
            for item in arr {
                let s = item.as_str()?.trim();
                if !s.is_empty() && !terms.iter().any(|x: &String| x == s) {
                    terms.push(s.to_string());
                }
            }
            Some((terms, replacements))
        }
        Value::Object(obj) => {
            if let Some(arr_v) = obj.get("terms") {
                let arr = arr_v.as_array()?;
                for item in arr {
                    let s = item.as_str()?.trim();
                    if !s.is_empty() && !terms.iter().any(|x: &String| x == s) {
                        terms.push(s.to_string());
                    }
                }
            }
            if let Some(map_v) = obj.get("replacements") {
                let map = map_v.as_object()?;
                for (k, v) in map {
                    let wrong = k.trim();
                    let right = v.as_str()?.trim();
                    if !wrong.is_empty() && !right.is_empty() {
                        replacements.insert(wrong.to_string(), right.to_string());
                    }
                }
            }
            Some((terms, replacements))
        }
        _ => None,
    }
}

fn fold_char_lower(ch: char) -> char {
    match ch {
        'À' | 'Á' | 'Â' | 'Ã' | 'Ä' | 'Å' | 'à' | 'á' | 'â' | 'ã' | 'ä' | 'å' => 'a',
        'Ç' | 'ç' => 'c',
        'È' | 'É' | 'Ê' | 'Ë' | 'è' | 'é' | 'ê' | 'ë' => 'e',
        'Ì' | 'Í' | 'Î' | 'Ï' | 'ì' | 'í' | 'î' | 'ï' => 'i',
        'Ñ' | 'ñ' => 'n',
        'Ò' | 'Ó' | 'Ô' | 'Õ' | 'Ö' | 'Ø' | 'ò' | 'ó' | 'ô' | 'õ' | 'ö' | 'ø' => 'o',
        'Ù' | 'Ú' | 'Û' | 'Ü' | 'ù' | 'ú' | 'û' | 'ü' => 'u',
        'Ý' | 'Ÿ' | 'ý' | 'ÿ' => 'y',
        other => other.to_lowercase().next().unwrap_or(other),
    }
}

fn fold_chars(s: &str) -> Vec<char> {
    s.chars().map(fold_char_lower).collect()
}

fn compile_lexicon_rules(
    terms: &[String],
    replacements: &BTreeMap<String, String>,
) -> Vec<LexiconRule> {
    let mut by_key: HashMap<Vec<char>, LexiconRule> = HashMap::new();
    for term in terms {
        let key = fold_chars(term);
        if key.is_empty() {
            continue;
        }
        let has_explicit_casing = term.chars().any(|c| c.is_uppercase() || !c.is_ascii());
        by_key.insert(
            key.clone(),
            LexiconRule {
                needle_folded: key,
                replacement: term.clone(),
                has_explicit_casing,
            },
        );
    }
    for (wrong, right) in replacements {
        let key = fold_chars(wrong);
        if key.is_empty() {
            continue;
        }
        let has_explicit_casing = right.chars().any(|c| c.is_uppercase() || !c.is_ascii());
        by_key.insert(
            key.clone(),
            LexiconRule {
                needle_folded: key,
                replacement: right.clone(),
                has_explicit_casing,
            },
        );
    }
    let mut rules: Vec<LexiconRule> = by_key.into_values().collect();
    rules.sort_by(|a, b| b.needle_folded.len().cmp(&a.needle_folded.len()));
    rules
}

fn apply_lexicon_rules(text: &str, rules: &[LexiconRule]) -> String {
    let chars: Vec<char> = text.chars().collect();
    let folded: Vec<char> = chars.iter().copied().map(fold_char_lower).collect();
    let n = chars.len();
    let mut out = String::with_capacity(text.len());
    let mut i = 0;

    while i < n {
        let prev_is_word = i > 0 && chars[i - 1].is_alphanumeric();
        let mut matched: Option<(usize, &LexiconRule)> = None;
        if !prev_is_word {
            for rule in rules {
                let len = rule.needle_folded.len();
                if len == 0 || i + len > n {
                    continue;
                }
                let next_is_word = i + len < n && chars[i + len].is_alphanumeric();
                if next_is_word {
                    continue;
                }
                if folded[i..i + len] == rule.needle_folded[..] {
                    matched = Some((len, rule));
                    break;
                }
            }
        }
        if let Some((len, rule)) = matched {
            if rule.has_explicit_casing {
                out.push_str(&rule.replacement);
            } else {
                out.push_str(&preserve_case(&chars[i..i + len], &rule.replacement));
            }
            i += len;
        } else {
            out.push(chars[i]);
            i += 1;
        }
    }
    out
}

fn preserve_case(matched: &[char], target: &str) -> String {
    let alpha: Vec<char> = matched.iter().copied().filter(|c| c.is_alphabetic()).collect();
    if alpha.is_empty() {
        return target.to_string();
    }
    if alpha.iter().all(|c| c.is_uppercase()) {
        return target.to_uppercase();
    }
    if alpha[0].is_uppercase() && alpha[1..].iter().all(|c| c.is_lowercase()) {
        let mut t_chars = target.chars();
        return match t_chars.next() {
            Some(first) => first.to_uppercase().collect::<String>() + t_chars.as_str(),
            None => String::new(),
        };
    }
    target.to_string()
}

fn build_vocabulary_hints(terms: &[String], replacements: &BTreeMap<String, String>) -> Vec<String> {
    let mut hints = Vec::new();
    for t in terms {
        if !hints.iter().any(|h: &String| h == t) {
            hints.push(t.clone());
        }
    }
    for right in replacements.values() {
        if !hints.iter().any(|h: &String| h == right) {
            hints.push(right.clone());
        }
    }
    hints
}

impl SttRegistry {
    pub fn load_from_roots(roots: &[PathBuf]) -> Self {
        if let Some(path) = find_voice_engines_json(roots) {
            if let Ok(reg) = Self::load_from_path(&path) {
                return reg;
            }
        }
        Self::load_from_json_str(Self::embedded_default_json())
            .expect("embedded voice-engines.json defaults must always be valid")
    }

    pub fn load_from_path(path: &Path) -> Result<Self, String> {
        let raw = fs::read_to_string(path)
            .map_err(|e| format!("read voice-engines.json {}: {e}", path.display()))?;
        let mtime = fs::metadata(path).and_then(|m| m.modified()).ok();
        let reg = Self::load_from_json_str(&raw)?;
        if let Ok(mut g) = reg.inner.write() {
            g.source_path = Some(path.to_path_buf());
            g.source_mtime = mtime;
        }
        Ok(reg)
    }

    pub fn load_from_json_str(json_str: &str) -> Result<Self, String> {
        let val: Value =
            serde_json::from_str(json_str).map_err(|e| format!("parse voice-engines.json: {e}"))?;
        let state = build_registry_state(&val, None, None)?;
        Ok(Self {
            inner: RwLock::new(state),
            lexicon: Arc::new(PersonalLexicon::new(PersonalLexicon::default_path())),
            needed: Mutex::new(None),
            ready: AtomicBool::new(false),
        })
    }

    /// Whether it is kept ready all the time.
    pub fn stays_ready(&self) -> bool {
        self.inner.read().is_ok_and(|all| all.rest_after.is_none())
    }

    pub fn is_ready(&self) -> bool {
        self.ready.load(Ordering::Acquire)
    }

    pub(super) fn set_ready(&self, ready: bool) {
        self.ready.store(ready, Ordering::Release);
    }

    /// Whoever turns sound into words now, or soon will, says so. What does it takes more than a gigabyte of memory. Where that is a lot, it
    /// gives it back when nobody has needed it for a while (`rest_after_s`, `stays_from_gb`). True when it rested until now.
    pub fn is_needed(self: &Arc<Self>) -> bool {
        let mut needed = self.needed.lock().unwrap_or_else(|held| held.into_inner());
        let rested = needed.replace(Instant::now()).is_none();
        if rested {
            let me = Arc::clone(self);
            let _ = std::thread::Builder::new().name("xdive-stt-rest".into()).spawn(move || me.rest_when_nobody_needs_it());
        }
        rested
    }

    fn rest_when_nobody_needs_it(&self) {
        loop {
            let mut needed = self.needed.lock().unwrap_or_else(|held| held.into_inner());
            let Ok(all) = self.inner.read() else { return };
            let Some(after) = all.rest_after else { return };
            let left = after.saturating_sub(needed.map_or(after, |at| at.elapsed()));
            if left.is_zero() {
                all.adapters.values().for_each(|adapter| adapter.rest());
                self.set_ready(false);
                *needed = None;
                return;
            }
            drop((needed, all));
            std::thread::sleep(left);
        }
    }

    pub fn lexicon(&self) -> &Arc<PersonalLexicon> {
        &self.lexicon
    }

    pub fn set_lexicon_path(&self, path: PathBuf) {
        self.lexicon.set_path(path);
    }

    pub fn apply_lexicon(&self, text: &str) -> String {
        self.lexicon.apply(text)
    }

    pub fn lexicon_hints(&self) -> Vec<String> {
        self.lexicon.vocabulary_hints()
    }

    pub fn lexicon_get(&self) -> Value {
        self.lexicon.get_json()
    }

    pub fn lexicon_update(&self, patch: &Value) -> Result<Value, String> {
        self.lexicon.update_from_json(patch)
    }

    /// Hot-reload `voice-engines.json` if its mtime changed on disk (zero Rust edits / zero restart).
    pub fn reload_if_changed(&self) -> Result<bool, String> {
        self.reload(None)
    }

    /// Changes from Settings and changes to the bundled registry go through the same admission checks.
    pub(super) fn use_custom(&self, overlay: &Value) -> Result<bool, String> {
        self.reload(Some(overlay["stt_engines"].as_array().map_or(&[], Vec::as_slice)))
    }

    fn reload(&self, custom: Option<&[Value]>) -> Result<bool, String> {
        let mut g = self.inner.write().map_err(|_| "stt_registry lock poisoned")?;
        let path = g.source_path.as_deref();
        let mtime = path.and_then(|p| fs::metadata(p).and_then(|m| m.modified()).ok());
        let custom = custom.unwrap_or(&g.custom);
        if mtime == g.source_mtime && custom == g.custom {
            return Ok(false);
        }
        let raw = match path {
            Some(path) => fs::read_to_string(path).map_err(|e| format!("reload voice-engines.json {}: {e}", path.display()))?,
            None => Self::embedded_default_json().to_string(),
        };
        let mut val: Value = serde_json::from_str(&raw).map_err(|e| format!("reparse voice-engines.json: {e}"))?;
        if let Some(rows) = val["stt_engines"].as_array_mut() {
            super::merge_engine_array_by_id(rows, custom);
        }
        let mut new_state = build_registry_state(&val, g.source_path.clone(), mtime)?;
        new_state.custom = custom.to_vec();
        let prev_active = g.active_engine_id.clone();
        if !prev_active.is_empty()
            && new_state.descriptors.iter().any(|d| {
                d.id == prev_active && d.enabled && d.streaming_capability.authoritative_for_commit
            })
        {
            new_state.active_engine_id = prev_active;
        }
        self.set_ready(false);
        *g = new_state;
        Ok(true)
    }

    pub fn schema_version(&self) -> u32 {
        self.inner.read().map(|g| g.schema_version).unwrap_or(0)
    }

    pub fn active_engine_id(&self) -> String {
        self.inner
            .read()
            .map(|g| g.active_engine_id.clone())
            .unwrap_or_default()
    }

    pub fn active_adapter(&self) -> Option<Arc<dyn SttAdapter>> {
        let g = self.inner.read().ok()?;
        g.adapters.get(&g.active_engine_id).cloned()
    }

    /// A stand-in recognizer for tests that need words without a model.
    #[cfg(test)]
    pub(crate) fn use_adapter(&self, adapter: Arc<dyn SttAdapter>) {
        let mut g = self.inner.write().unwrap();
        g.active_engine_id = adapter.engine_id().to_string();
        g.adapters.insert(adapter.engine_id().to_string(), adapter);
        self.set_ready(true);
    }

    /// Returns the active adapter when authoritative, else the highest-priority installed
    /// authoritative fallback adapter (never returns Earlybird or another non-authoritative sidecar),
    /// wrapped with hot-reloaded `PersonalLexicon` transcript correction.
    pub fn authoritative_adapter_for_transcribe(&self) -> Option<Arc<dyn SttAdapter>> {
        let g = self.inner.read().ok()?;
        let base = if let Some(a) = g.adapters.get(&g.active_engine_id) {
            if a.authoritative_for_commit() {
                Some(Arc::clone(a))
            } else {
                None
            }
        } else {
            None
        }
        .or_else(|| {
            g.adapters
                .get(&g.fallback_engine_id)
                .filter(|fb| fb.authoritative_for_commit())
                .cloned()
        })
        .or_else(|| {
            g.descriptors
                .iter()
                .filter(|d| d.enabled && d.streaming_capability.authoritative_for_commit)
                .find_map(|d| g.adapters.get(&d.id).cloned())
        })?;
        Some(Arc::new(LexiconDecoratedAdapter {
            inner: base,
            lexicon: Arc::clone(&self.lexicon),
        }))
    }

    pub fn earlybird_sidecar(&self) -> Option<Arc<EarlybirdSidecarAdapter>> {
        self.inner.read().ok().and_then(|g| g.earlybird_sidecar.clone())
    }

    /// Resolve a cached `ParakeetSttEngine` from any registered `onnx_asr` adapter if present.
    pub fn parakeet_onnx_engine(&self) -> Option<Arc<ParakeetSttEngine>> {
        let model_dir = {
            let g = self.inner.read().ok()?;
            g.discovered_models
                .iter()
                .find(|m| m.backend == "onnx_asr" && m.engine_id.contains("parakeet") && m.quantization.eq_ignore_ascii_case("int8"))
                .or_else(|| g.discovered_models.iter().find(|m| m.backend == "onnx_asr" && m.engine_id.contains("parakeet")))
                .map(|m| m.path.clone())
        }
        .or_else(ParakeetSttEngine::discover_dir)?;
        let _ = crate::voice::ensure_ort_initialized();
        ParakeetSttEngine::load(&model_dir).ok().map(Arc::new)
    }

    pub fn role_defaults(&self) -> HashMap<String, Vec<String>> {
        self.inner
            .read()
            .map(|g| g.role_defaults.clone())
            .unwrap_or_default()
    }

    pub fn discovered_models(&self) -> Vec<DiscoveredModel> {
        self.inner
            .read()
            .map(|g| g.discovered_models.clone())
            .unwrap_or_default()
    }

    pub fn blocked_entries(&self) -> Vec<(String, String)> {
        self.inner
            .read()
            .map(|g| g.blocked_entries.clone())
            .unwrap_or_default()
    }

    pub fn validate_license(&self, repo_or_id: &str, spdx: &str) -> Result<(), String> {
        let g = self
            .inner
            .read()
            .map_err(|_| "stt_registry lock poisoned".to_string())?;
        g.license_policy.validate(repo_or_id, spdx)
    }

    /// Switch the active engine at runtime (fail-closed SPDX validated; rejects sidecars for commit roles).
    pub fn set_active_engine(&self, engine_id: &str) -> Result<(), String> {
        self.select(engine_id, || Ok(()))
    }

    pub(super) fn select<T>(&self, engine_id: &str, save: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
        let mut g = self
            .inner
            .write()
            .map_err(|_| "stt_registry lock poisoned".to_string())?;
        let Some(desc) = g.descriptors.iter().find(|d| d.id == engine_id && d.enabled) else {
            return Err(format!("STT engine '{engine_id}' not admitted in registry (missing or blocked by license policy)"));
        };
        g.license_policy
            .validate(if desc.hf_repo_id.is_empty() { &desc.id } else { &desc.hf_repo_id }, &desc.spdx_license)?;
        if !desc.streaming_capability.authoritative_for_commit {
            return Err(format!(
                "engine '{engine_id}' is non-authoritative (sidecar only) and cannot be sole primary STT"
            ));
        }
        let saved = save()?;
        if g.active_engine_id != engine_id {
            self.set_ready(false);
            g.active_engine_id = engine_id.to_string();
        }
        Ok(saved)
    }

    pub fn adapter_ids(&self) -> Vec<String> {
        self.inner
            .read()
            .map(|g| g.descriptors.iter().map(|d| d.id.clone()).collect())
            .unwrap_or_default()
    }

    /// Return dynamic UI/API catalog entries for all SPDX-admitted STT engines loaded from `voice-engines.json`.
    pub fn catalog_entries_json(&self) -> Vec<Value> {
        let Ok(g) = self.inner.read() else {
            return Vec::new();
        };
        g.descriptors
            .iter()
            .filter(|d| d.enabled)
            .map(|d| {
                let adapter = g.adapters.get(&d.id);
                let discovered = g
                    .discovered_models
                    .iter()
                    .find(|m| m.engine_id == d.id);
                let installed = discovered.is_some()
                    || adapter.map(|a| a.is_installed()).unwrap_or(false);
                let ready = installed && d.streaming_capability.authoritative_for_commit;
                let backend = adapter
                    .map(|a| a.backend().to_string())
                    .or_else(|| d.backend.clone())
                    .unwrap_or_else(|| "onnx_asr".to_string());
                let label = if d.display_name.trim().is_empty() {
                    d.id.clone()
                } else {
                    d.display_name.clone()
                };
                json!({
                    "id": d.id,
                    "label": label,
                    "display_name": label,
                    "backend": backend,
                    "installed": installed,
                    "ready": ready,
                    "status": if ready { "installed_ready" } else if installed { "installed" } else { if d.status.is_empty() { "available_downloadable" } else { d.status.as_str() } },
                    "authoritative_for_commit": d.streaming_capability.authoritative_for_commit,
                    "spdx_license": d.spdx_license,
                    "languages": d.languages,
                    "custom": g.custom.iter().any(|row| row["id"] == d.id),
                })
            })
            .collect()
    }

    pub fn readiness_json(&self) -> Value {
        let Ok(g) = self.inner.read() else {
            return json!({ "error": "stt_registry lock poisoned" });
        };
        let active = g.adapters.get(&g.active_engine_id);
        let parakeet_ultra_dir = FluidAudioCoreMlAdapter::discover_parakeet_ultra_dir();
        let parakeet_onnx_dir = ParakeetSttEngine::discover_dir();
        let sidecar = g.earlybird_sidecar.as_ref();
        json!({
            "schema_version": g.schema_version,
            "active_role": g.active_role,
            "role_defaults": g.role_defaults,
            "active_engine_id": g.active_engine_id,
            "fallback_engine_id": g.fallback_engine_id,
            "backend": active.map(|a| a.backend()),
            "compute_unit": active.map(|a| a.compute_unit()),
            "streaming_mode": active.map(|a| a.mode()),
            "authoritative_for_commit": active.map(|a| a.authoritative_for_commit()).unwrap_or(false),
            "license_enforcement": g.license_policy.enforcement,
            "admitted_engines": g.descriptors.iter().map(|d| d.id.clone()).collect::<Vec<_>>(),
            "blocked_engines": g.blocked_entries.iter().map(|(id, why)| json!({"id": id, "reason": why})).collect::<Vec<_>>(),
            "parakeet_ultra_ane_ready": parakeet_ultra_dir.is_some(),
            "parakeet_ultra_ane_dir": parakeet_ultra_dir.map(|p| p.display().to_string()),
            "parakeet_onnx_ready": parakeet_onnx_dir.is_some(),
            "parakeet_onnx_dir": parakeet_onnx_dir.map(|p| p.display().to_string()),
            "discovered_models": g.discovered_models.iter().map(|m| json!({
                "engine_id": m.engine_id,
                "variant_id": m.variant_id,
                "backend": m.backend,
                "quantization": m.quantization,
                "path": m.path.display().to_string(),
                "authoritative_for_commit": m.authoritative_for_commit,
            })).collect::<Vec<_>>(),
            "earlybird_sidecar": {
                "installed": sidecar.map(|s| s.weights_present()).unwrap_or(false),
                "authoritative_for_commit": false,
                "path": sidecar.and_then(|s| s.model_path.as_ref().map(|p| p.display().to_string())),
            },
            "source_path": g.source_path.as_ref().map(|p| p.display().to_string()),
            "personal_lexicon": self.lexicon.get_json(),
        })
    }

    /// Canonical `voice-engines.json` compiled directly from the repo SSOT (zero duplicate inline JSON in Rust).
    pub fn embedded_default_json() -> &'static str {
        include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/voice-engines.json")
    }
}

fn build_registry_state(
    val: &Value,
    source_path: Option<PathBuf>,
    source_mtime: Option<SystemTime>,
) -> Result<RegistryState, String> {
    let schema_version = val
        .get("schema_version")
        .and_then(|v| v.as_u64())
        .unwrap_or(2) as u32;
    let license_policy = SttLicensePolicy::from_json(val.get("stt_license_policy"));

    let mut role_defaults: HashMap<String, Vec<String>> = HashMap::new();
    let mut fallback_engine_id = "parakeet-tdt-0.6b-v3".to_string();
    let mut active_role = "live_verbatim".to_string();

    if let Some(sel) = val.get("stt_selection_policy") {
        if let Some(fb) = sel.get("fallback_stt_engine_id").and_then(|v| v.as_str()) {
            if !fb.trim().is_empty() {
                fallback_engine_id = fb.trim().to_string();
            }
        }
        if let Some(role) = sel.get("active_role").and_then(|v| v.as_str()) {
            if !role.trim().is_empty() {
                active_role = role.trim().to_string();
            }
        }
        if let Some(roles_obj) = sel.get("role_defaults").and_then(|v| v.as_object()) {
            for (k, v) in roles_obj {
                if let Some(arr) = v.as_array() {
                    let ids: Vec<String> = arr
                        .iter()
                        .filter_map(|x| x.as_str().map(|s| s.trim().to_string()))
                        .filter(|s| !s.is_empty())
                        .collect();
                    role_defaults.insert(k.clone(), ids);
                }
            }
        }
    }

    let mut descriptors = Vec::new();
    let mut blocked_entries = Vec::new();
    let mut discovered_models = Vec::new();

    if let Some(engines) = val.get("stt_engines").and_then(|v| v.as_array()) {
        for raw in engines {
            let Ok(mut desc) = serde_json::from_value::<SttEngineDescriptor>(raw.clone()) else {
                continue;
            };
            let check_target = if desc.hf_repo_id.is_empty() {
                desc.id.clone()
            } else {
                desc.hf_repo_id.clone()
            };
            if let Err(why) = license_policy.validate(&check_target, &desc.spdx_license) {
                blocked_entries.push((desc.id.clone(), why));
                continue;
            }
            // Also validate each runtime variant fail-closed; drop non-compliant variants.
            let mut valid_variants = Vec::new();
            for var in desc.runtime_variants.drain(..) {
                let v_repo = if var.repo_id.is_empty() {
                    &check_target
                } else {
                    &var.repo_id
                };
                let v_spdx = if var.spdx_license.is_empty() {
                    &desc.spdx_license
                } else {
                    &var.spdx_license
                };
                if let Err(why) = license_policy.validate(v_repo, v_spdx) {
                    blocked_entries.push((format!("{}:{}", desc.id, var.variant_id), why));
                    continue;
                }
                for hint in &var.local_cache_hints {
                    let expanded = expand_tilde(hint);
                    if expanded.exists() {
                        discovered_models.push(DiscoveredModel {
                            engine_id: desc.id.clone(),
                            variant_id: var.variant_id.clone(),
                            backend: var.backend.clone(),
                            quantization: var.quantization.clone(),
                            path: expanded,
                            authoritative_for_commit: desc
                                .streaming_capability
                                .authoritative_for_commit,
                        });
                        break;
                    }
                }
                valid_variants.push(var);
            }
            desc.runtime_variants = valid_variants;
            // Infer streaming compute unit purely from backend/capabilities declared in JSON (zero hardcoded model IDs).
            if raw.get("streaming_capability").is_none() {
                let has_coreml = desc
                    .runtime_variants
                    .iter()
                    .any(|v| v.backend == "fluidaudio_coreml" || v.backend == "coreml");
                if has_coreml {
                    desc.streaming_capability.preferred_compute_unit =
                        "cpu_and_neural_engine".to_string();
                }
            }
            descriptors.push(desc);
        }
    }

    // Build adapters purely by JSON `backend` / `streaming_capability.mode` (zero hardcoded model-name checks).
    // Build ONNX authoritative fallback first so CoreML ANE adapters can delegate cleanly if C-ABI is unlinked.
    let mut adapters: HashMap<String, Arc<dyn SttAdapter>> = HashMap::new();
    let mut shared_onnx_fallback: Option<Arc<dyn SttAdapter>> = None;

    for desc in &descriptors {
        let Some(var) = pick_preferred_variant(&desc.runtime_variants, &discovered_models, &desc.id)
        else {
            continue;
        };
        if var.backend == "onnx_asr" && desc.streaming_capability.mode != "native_chunk_streaming" {
            let discovered = discovered_models
                .iter()
                .find(|m| m.engine_id == desc.id && m.variant_id == var.variant_id)
                .map(|m| m.path.clone())
                .or_else(ParakeetSttEngine::discover_dir);
            let ad = Arc::new(OnnxTdtAdapter::new(
                desc.id.clone(),
                var.variant_id.clone(),
                discovered,
                desc.streaming_capability.clone(),
                None,
            ));
            if shared_onnx_fallback.is_none() && desc.streaming_capability.authoritative_for_commit
            {
                shared_onnx_fallback = Some(ad.clone());
            }
            adapters.insert(desc.id.clone(), ad);
        }
    }

    for desc in &descriptors {
        if adapters.contains_key(&desc.id) {
            continue;
        }
        let chosen = pick_preferred_variant(&desc.runtime_variants, &discovered_models, &desc.id);
        let (variant_id, backend) = match chosen {
            Some(v) => (v.variant_id.clone(), v.backend.clone()),
            None => (
                "default".to_string(),
                desc.backend
                    .clone()
                    .unwrap_or_else(|| "onnx_asr".to_string()),
            ),
        };
        let disc_path = discovered_models
            .iter()
            .find(|m| m.engine_id == desc.id && m.variant_id == variant_id)
            .map(|m| m.path.clone());

        let adapter: Arc<dyn SttAdapter> = if backend == "fluidaudio_coreml" {
            let dir = disc_path
                .filter(|p| is_valid_fluidaudio_coreml_dir(p))
                .or_else(FluidAudioCoreMlAdapter::discover_parakeet_ultra_dir);
            Arc::new(FluidAudioCoreMlAdapter::new(
                desc.id.clone(),
                variant_id,
                dir,
                desc.streaming_capability.clone(),
                shared_onnx_fallback.clone(),
            ))
        } else if desc.streaming_capability.mode == "native_chunk_streaming" {
            Arc::new(MoonshineStreamingAdapter {
                engine_id: desc.id.clone(),
                variant_id,
                backend,
                model_path: disc_path,
                streaming: desc.streaming_capability.clone(),
            })
        } else if backend == "onnx_asr" {
            Arc::new(OnnxTdtAdapter::new(
                desc.id.clone(),
                variant_id,
                disc_path,
                desc.streaming_capability.clone(),
                None,
            ))
        } else {
            Arc::new(CohereWindowAdapter {
                engine_id: desc.id.clone(),
                variant_id,
                backend,
                model_path: disc_path,
                streaming: desc.streaming_capability.clone(),
            })
        };
        adapters.insert(desc.id.clone(), adapter);
    }

    // Predictive sidecar (Earlybird-29M, MIT) — strictly non-authoritative!
    let earlybird_sidecar = {
        let mut sidecar = EarlybirdSidecarAdapter::discover();
        if let Some(arr) = val.get("predictive_sidecars").and_then(|v| v.as_array()) {
            for s in arr {
                let id = s.get("id").and_then(|v| v.as_str()).unwrap_or("");
                let repo = s.get("hf_repo_id").and_then(|v| v.as_str()).unwrap_or(id);
                let spdx = s.get("spdx_license").and_then(|v| v.as_str()).unwrap_or("");
                if let Err(why) = license_policy.validate(repo, spdx) {
                    blocked_entries.push((id.to_string(), why));
                    continue;
                }
                if id == "earlybird-29m" {
                    if let Some(cm) = s.get("chunk_ms").and_then(|v| v.as_u64()) {
                        sidecar.chunk_ms = cm as u32;
                    }
                    if let Some(lm) = s.get("lead_ms").and_then(|v| v.as_u64()) {
                        sidecar.lead_ms = lm as u32;
                    }
                    if let Some(gw) = s.get("guess_words").and_then(|v| v.as_u64()) {
                        sidecar.guess_words = gw as u8;
                    }
                }
            }
        }
        Some(Arc::new(sidecar))
    };

    // Pick active engine from explicit `active_engine_id` or `role_defaults[active_role]`.
    let explicit_active = val
        .get("stt_selection_policy")
        .and_then(|s| s.get("active_engine_id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let active_engine_id = explicit_active
        .filter(|id| {
            descriptors
                .iter()
                .any(|d| d.id == *id && d.enabled && d.streaming_capability.authoritative_for_commit)
        })
        .map(String::from)
        .or_else(|| {
            role_defaults.get(&active_role).and_then(|prefs| {
                prefs.iter().find_map(|id| {
                    let exists = descriptors.iter().any(|d| {
                        d.id == *id && d.enabled && d.streaming_capability.authoritative_for_commit
                    });
                    if exists { Some(id.clone()) } else { None }
                })
            })
        })
        .or_else(|| {
            descriptors
                .iter()
                .find(|d| d.id == fallback_engine_id && d.enabled)
                .map(|d| d.id.clone())
        })
        .or_else(|| {
            descriptors
                .iter()
                .find(|d| d.enabled && d.streaming_capability.authoritative_for_commit)
                .map(|d| d.id.clone())
        })
        .unwrap_or_else(|| fallback_engine_id.clone());

    Ok(RegistryState {
        schema_version,
        license_policy,
        role_defaults,
        fallback_engine_id,
        active_role,
        active_engine_id,
        descriptors,
        custom: Vec::new(),
        blocked_entries,
        adapters,
        discovered_models,
        earlybird_sidecar,
        source_path,
        source_mtime,
        rest_after: (memory_gb() < val["stt_selection_policy"]["stays_from_gb"].as_f64().unwrap_or(f64::MAX))
            .then(|| Duration::from_secs_f64(val["stt_selection_policy"]["rest_after_s"].as_f64().unwrap_or(600.0))),
    })
}

/// How much memory this computer has.
fn memory_gb() -> f64 {
    let [pages, size] = [libc::_SC_PHYS_PAGES, libc::_SC_PAGESIZE].map(|what| unsafe { libc::sysconf(what) }.max(0) as f64);
    pages * size / f64::from(1 << 30)
}

fn pick_preferred_variant<'a>(
    variants: &'a [RuntimeVariantDescriptor],
    discovered: &[DiscoveredModel],
    engine_id: &str,
) -> Option<&'a RuntimeVariantDescriptor> {
    if variants.is_empty() {
        return None;
    }
    // Prefer an on-disk discovered INT8 variant first, then any discovered variant, then INT8/ANE declared.
    if let Some(v) = variants.iter().find(|v| {
        v.quantization.eq_ignore_ascii_case("int8")
            && discovered
                .iter()
                .any(|m| m.engine_id == engine_id && m.variant_id == v.variant_id)
    }) {
        return Some(v);
    }
    if let Some(v) = variants.iter().find(|v| {
        discovered
            .iter()
            .any(|m| m.engine_id == engine_id && m.variant_id == v.variant_id)
    }) {
        return Some(v);
    }
    if let Some(v) = variants
        .iter()
        .find(|v| v.quantization.to_lowercase().contains("int8"))
    {
        return Some(v);
    }
    variants.first()
}

pub fn find_voice_engines_json(roots: &[PathBuf]) -> Option<PathBuf> {
    if let Ok(env_p) = std::env::var("XDIVE_VOICE_ENGINES_JSON") {
        let p = PathBuf::from(env_p.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    for root in roots {
        for rel in [
            "tools/talk-to-my-ais-by-voice/read-data/voice-engines.json",
            "Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/voice-engines.json",
        ] {
            let p = root.join(rel);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

fn expand_tilde(path: &str) -> PathBuf {
    if let Some(rest) = path.strip_prefix("~/") {
        home_dir().join(rest)
    } else if path == "~" {
        home_dir()
    } else {
        PathBuf::from(path)
    }
}

fn home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Counts how often it was sent to rest.
    struct Rests(Arc<std::sync::atomic::AtomicUsize>);

    impl SttAdapter for Rests {
        fn engine_id(&self) -> &str { "rests" }
        fn variant_id(&self) -> &str { "test" }
        fn backend(&self) -> &str { "test" }
        fn compute_unit(&self) -> &str { "cpu" }
        fn authoritative_for_commit(&self) -> bool { true }
        fn mode(&self) -> SttMode { StreamingCapability::default().to_stt_mode() }
        fn feed_chunk(&self, _: &[i16], _: u64, _: bool, _: bool) -> Result<Option<SttHypothesis>, String> { Ok(None) }
        fn reset_utterance(&self) {}
        fn rest(&self) { self.0.fetch_add(1, std::sync::atomic::Ordering::Relaxed); }
    }

    #[test]
    fn what_hears_gives_its_memory_back_when_nobody_has_spoken_for_a_while() {
        let mut rows: Value = serde_json::from_str(SttRegistry::embedded_default_json()).unwrap();
        assert_eq!(rows["stt_selection_policy"]["rest_after_s"], 600);
        rows["stt_selection_policy"]["rest_after_s"] = json!(2);
        rows["stt_selection_policy"]["stays_from_gb"] = json!(0.5);
        assert!(SttRegistry::load_from_json_str(&rows.to_string()).unwrap().stays_ready(), "with plenty of memory it is ready all the time");
        rows["stt_selection_policy"]["stays_from_gb"] = json!(1e9);
        let ears = Arc::new(SttRegistry::load_from_json_str(&rows.to_string()).unwrap());
        let rests = Arc::<std::sync::atomic::AtomicUsize>::default();
        let count = || rests.load(std::sync::atomic::Ordering::Relaxed);
        ears.use_adapter(Arc::new(Rests(Arc::clone(&rests))));
        assert!(ears.is_needed(), "it has to load first");
        for _ in 0..15 {
            std::thread::sleep(Duration::from_millis(200));
            assert!(!ears.is_needed(), "it stays while somebody speaks");
        }
        assert_eq!(count(), 0);
        let quiet = Instant::now();
        while count() == 0 && quiet.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!((count(), quiet.elapsed() >= Duration::from_millis(1_800)), (1, true));
        assert!(ears.is_needed(), "and it comes back");
    }

    #[test]
    fn loads_voice_engines_json_and_blocks_nc_gpl_fsl_and_fritter_fail_closed() {
        let hostile_json = r#"{
          "schema_version": 3,
          "stt_license_policy": {
            "enforcement": "fail_closed_tier1_only",
            "allowed_spdx": ["Apache-2.0", "MIT", "BSD-2-Clause", "BSD-3-Clause", "CC-BY-4.0"],
            "blocked_spdx_tokens": ["NC", "GPL", "AGPL", "LGPL", "SSPL", "BSL", "FSL", "ALL-RIGHTS-RESERVED"],
            "blocked_repo_patterns": ["Fritter-ASR/Fritter", "Infatoshi/phonon"]
          },
          "stt_selection_policy": {
            "role_defaults": {
              "live_verbatim": ["bad-fritter", "bad-phonon", "parakeet-tdt-0.6b-v3"]
            },
            "fallback_stt_engine_id": "parakeet-tdt-0.6b-v3"
          },
          "stt_engines": [
            { "id": "bad-fritter", "hf_repo_id": "Fritter-ASR/Fritter", "spdx_license": "MIT", "enabled": true },
            { "id": "bad-phonon", "hf_repo_id": "Infatoshi/phonon", "spdx_license": "Apache-2.0", "enabled": true },
            { "id": "bad-nc", "hf_repo_id": "org/nc-model", "spdx_license": "CC-BY-NC-4.0", "enabled": true },
            { "id": "bad-gpl", "hf_repo_id": "org/gpl-model", "spdx_license": "GPL-3.0", "enabled": true },
            { "id": "bad-lgpl", "hf_repo_id": "org/lgpl-model", "spdx_license": "LGPL-3.0", "enabled": true },
            { "id": "bad-fsl", "hf_repo_id": "org/fsl-model", "spdx_license": "FSL-1.1-MIT", "enabled": true },
            { "id": "bad-polyform", "hf_repo_id": "org/pf-model", "spdx_license": "PolyForm-Noncommercial-1.0.0", "enabled": true },
            { "id": "bad-nvidia", "hf_repo_id": "nvidia/parakeet-realtime-eou-120m", "spdx_license": "NVIDIA-Open-Model-License", "enabled": true },
            {
              "id": "parakeet-tdt-0.6b-v3",
              "hf_repo_id": "nvidia/parakeet-tdt-0.6b-v3",
              "spdx_license": "CC-BY-4.0",
              "enabled": true,
              "streaming_capability": {
                "mode": "early_pause_windowed",
                "chunk_ms": 160,
                "min_audio_ms": 320,
                "max_window_ms": 12000,
                "static_shape_buckets_ms": [2000, 4000, 8000, 12000],
                "authoritative_for_commit": true,
                "preferred_compute_unit": "cpu"
              },
              "runtime_variants": [
                {
                  "variant_id": "onnx_int8",
                  "backend": "onnx_asr",
                  "repo_id": "istupakov/parakeet-tdt-0.6b-v3-onnx",
                  "spdx_license": "CC-BY-4.0",
                  "quantization": "int8",
                  "local_cache_hints": ["~/Library/Application Support/xdive/models/parakeet-tdt-0.6b-v3-int8"]
                }
              ]
            }
          ]
        }"#;

        let reg = SttRegistry::load_from_json_str(hostile_json).unwrap();
        let admitted = reg.adapter_ids();
        assert_eq!(admitted, vec!["parakeet-tdt-0.6b-v3".to_string()]);
        assert_eq!(reg.active_engine_id(), "parakeet-tdt-0.6b-v3");

        let blocked_ids: Vec<String> = reg.blocked_entries().into_iter().map(|(id, _)| id).collect();
        for expected in [
            "bad-fritter",
            "bad-phonon",
            "bad-nc",
            "bad-gpl",
            "bad-lgpl",
            "bad-fsl",
            "bad-polyform",
            "bad-nvidia",
        ] {
            assert!(
                blocked_ids.iter().any(|id| id == expected),
                "expected '{expected}' to be blocked fail-closed, got {blocked_ids:?}"
            );
        }

        // Direct validator checks
        assert!(reg.validate_license("Fritter-ASR/Fritter", "CC-BY-4.0").is_err());
        assert!(reg.validate_license("Infatoshi/phonon", "MIT").is_err());
        assert!(reg.validate_license("safe/repo", "CC-BY-NC-4.0").is_err());
        assert!(reg.validate_license("safe/repo", "GPL-3.0-only").is_err());
        assert!(reg.validate_license("safe/repo", "FSL-1.1-MIT").is_err());
        assert!(reg.validate_license("safe/repo", "CC-BY-4.0").is_ok());
        assert!(reg.validate_license("safe/repo", "Apache-2.0").is_ok());
        assert!(reg.validate_license("safe/repo", "MIT").is_ok());

        // Earlybird-29M sidecar invariant: NEVER sole authoritative truth.
        let sidecar = reg.earlybird_sidecar().unwrap();
        assert!(!sidecar.authoritative_for_commit());
        assert!(matches!(sidecar.mode(), SttMode::PredictiveWordStream { .. }));
    }

    #[test]
    fn swapping_active_engine_changes_mode_with_zero_code_change() {
        let reg = SttRegistry::load_from_json_str(SttRegistry::embedded_default_json()).unwrap();
        // Default active engine is parakeet-ultra (ANE EarlyPauseWindowed).
        assert_eq!(reg.active_engine_id(), "parakeet-ultra");
        let a1 = reg.active_adapter().unwrap();
        assert_eq!(a1.backend(), "fluidaudio_coreml");
        assert_eq!(a1.compute_unit(), "cpu_and_neural_engine");
        assert!(matches!(a1.mode(), SttMode::EarlyPauseWindowed { .. }));

        // Flip active engine to moonshine-streaming-small -> NativeChunkStreaming!
        reg.set_active_engine("moonshine-streaming-small").unwrap();
        assert_eq!(reg.active_engine_id(), "moonshine-streaming-small");
        let a2 = reg.active_adapter().unwrap();
        assert!(matches!(
            a2.mode(),
            SttMode::NativeChunkStreaming { chunk_ms: 100, .. }
        ));

        // Flip to parakeet-tdt-0.6b-v3 -> ONNX INT8 EarlyPauseWindowed!
        reg.set_active_engine("parakeet-tdt-0.6b-v3").unwrap();
        let a3 = reg.active_adapter().unwrap();
        assert_eq!(a3.backend(), "onnx_asr");
        assert_eq!(a3.variant_id(), "onnx_int8");

        // Non-authoritative engine (moonshine-streaming-tiny) refused as primary STT.
        assert!(reg.set_active_engine("moonshine-streaming-tiny").is_err());

        // Hot-reload from JSON file on disk swaps engine without any code change.
        let tmp_path = std::env::temp_dir().join(format!(
            "xdive_voice_engines_test_{}.json",
            std::process::id()
        ));
        let mut parsed: Value = serde_json::from_str(SttRegistry::embedded_default_json()).unwrap();
        parsed["stt_selection_policy"]["active_engine_id"] = json!("parakeet-tdt-0.6b-v3");
        fs::write(&tmp_path, serde_json::to_string(&parsed).unwrap()).unwrap();
        let file_reg = SttRegistry::load_from_path(&tmp_path).unwrap();
        assert_eq!(file_reg.active_engine_id(), "parakeet-tdt-0.6b-v3");
        let _ = fs::remove_file(&tmp_path);
    }

    #[test]
    fn reload_if_changed_preserves_active_stt_engine_id() {
        let tmp_path = std::env::temp_dir().join(format!(
            "xdive_voice_engines_reload_test_{}.json",
            std::process::id()
        ));
        let mut parsed: Value = serde_json::from_str(SttRegistry::embedded_default_json()).unwrap();
        parsed["stt_selection_policy"]["active_engine_id"] = json!("parakeet-ultra");
        fs::write(&tmp_path, serde_json::to_string(&parsed).unwrap()).unwrap();

        let reg = SttRegistry::load_from_path(&tmp_path).unwrap();
        assert_eq!(reg.active_engine_id(), "parakeet-ultra");
        reg.set_active_engine("parakeet-tdt-0.6b-v3").unwrap();
        assert_eq!(reg.active_engine_id(), "parakeet-tdt-0.6b-v3");

        // Bump manifest mtime/content while keeping manifest default at parakeet-ultra.
        std::thread::sleep(std::time::Duration::from_millis(20));
        parsed["about"] = json!("reloaded");
        fs::write(&tmp_path, serde_json::to_string(&parsed).unwrap()).unwrap();
        let reloaded = reg.reload_if_changed().unwrap();
        assert!(reloaded);
        assert_eq!(reg.active_engine_id(), "parakeet-tdt-0.6b-v3");

        // If the active engine is removed from the manifest, fall back to the new default.
        std::thread::sleep(std::time::Duration::from_millis(20));
        if let Some(arr) = parsed["stt_engines"].as_array_mut() {
            arr.retain(|e| e.get("id").and_then(|v| v.as_str()) != Some("parakeet-tdt-0.6b-v3"));
        }
        fs::write(&tmp_path, serde_json::to_string(&parsed).unwrap()).unwrap();
        let reloaded2 = reg.reload_if_changed().unwrap();
        assert!(reloaded2);
        assert_eq!(reg.active_engine_id(), "parakeet-ultra");

        let _ = fs::remove_file(&tmp_path);
    }

    #[test]
    fn fluidaudio_coreml_ane_bridge_transcribes_or_falls_back_cleanly() {
        struct StubFallback;
        impl SttAdapter for StubFallback {
            fn engine_id(&self) -> &str {
                "stub-onnx"
            }
            fn variant_id(&self) -> &str {
                "int8"
            }
            fn backend(&self) -> &str {
                "onnx_asr"
            }
            fn compute_unit(&self) -> &str {
                "cpu"
            }
            fn authoritative_for_commit(&self) -> bool {
                true
            }
            fn mode(&self) -> SttMode {
                StreamingCapability::default().to_stt_mode()
            }
            fn feed_chunk(
                &self,
                pcm_16k: &[i16],
                span_start: u64,
                _is_pause_tick: bool,
                _is_final: bool,
            ) -> Result<Option<SttHypothesis>, String> {
                Ok(Some(SttHypothesis {
                    engine_id: "stub-onnx".to_string(),
                    variant_id: "int8".to_string(),
                    span_start_sample: span_start,
                    span_end_sample: span_start + pcm_16k.len() as u64,
                    text: "fallback-ok".to_string(),
                    words: Vec::new(),
                    predicted_next: Vec::new(),
                    eou_prob: None,
                    writes_punctuation: false,
                    is_stable: true,
                    authoritative_for_commit: true,
                    latency_ms: 0.1,
                }))
            }
            fn reset_utterance(&self) {}
        }

        // 1. Missing model dir MUST fall back cleanly to the attached ONNX adapter.
        let missing_dir = std::env::temp_dir().join(format!(
            "xdive_nonexistent_coreml_{}",
            std::process::id()
        ));
        let fb_adapter = FluidAudioCoreMlAdapter::new(
            "parakeet-ultra".to_string(),
            "coreml_ane_fluidaudio".to_string(),
            Some(missing_dir),
            StreamingCapability::default(),
            Some(Arc::new(StubFallback)),
        );
        let silence_1s = vec![0_i16; 16_000];
        let fb_tr = fb_adapter.transcribe_pcm16(&silence_1s).unwrap();
        assert_eq!(fb_tr.backend, "onnx_asr");
        assert_eq!(fb_tr.text, "fallback-ok");
        assert_eq!(fb_tr.audio_duration_ms, 1000);

        // 2. When no fallback is attached and model dir is missing, fail cleanly (no panic).
        let no_fb = FluidAudioCoreMlAdapter::new(
            "parakeet-ultra".to_string(),
            "coreml_ane_fluidaudio".to_string(),
            Some(std::env::temp_dir().join("xdive_definitely_missing_ane_dir")),
            StreamingCapability::default(),
            None,
        );
        assert!(no_fb.transcribe_pcm16(&silence_1s).is_err());

        // 3. Real dylib + parakeet-ultra CoreML ANE test (skips cleanly in CI if absent).
        let Some(dylib_path) = FluidAudioCoreMlAdapter::discover_ane_dylib_path() else {
            return;
        };
        let Some(model_dir) = FluidAudioCoreMlAdapter::discover_parakeet_ultra_dir() else {
            return;
        };
        assert!(dylib_path.is_file());
        let ane_adapter = FluidAudioCoreMlAdapter::new(
            "parakeet-ultra".to_string(),
            "coreml_ane_fluidaudio".to_string(),
            Some(model_dir),
            StreamingCapability::default(),
            Some(Arc::new(StubFallback)),
        );
        let tr = ane_adapter.transcribe_pcm16(&silence_1s).unwrap();
        assert_eq!(
            tr.backend, "fluidaudio_coreml_ane",
            "expected native ANE dylib backend when {} is present, got {}",
            dylib_path.display(),
            tr.backend
        );
        assert_eq!(tr.audio_duration_ms, 1000);
        // Second call hits the cached AneBridgeState handle cleanly.
        let tr2 = ane_adapter.transcribe_pcm16(&silence_1s).unwrap();
        assert_eq!(tr2.backend, "fluidaudio_coreml_ane");
    }

    #[test]
    fn personal_lexicon_hot_reload_word_boundary_and_malformed_file_safety() {
        let dir = std::env::temp_dir().join(format!(
            "xdive_lexicon_test_{}_{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let lex_path = dir.join("personal-lexicon.json");

        // 1. Missing file survives gracefully (passthrough)
        let lex = PersonalLexicon::new(lex_path.clone());
        assert_eq!(lex.apply("ethos and xdive"), "ethos and xdive");
        assert!(lex.vocabulary_hints().is_empty());

        // 2. JSON array format loads canonical spellings & folds diacritics
        fs::write(&lex_path, r#"["Ethös", "Trillion X", "xDive", "Federer"]"#).unwrap();
        assert_eq!(
            lex.apply("building ethos with trillion x inside xdive like federer"),
            "building Ethös with Trillion X inside xDive like Federer"
        );
        // Word-boundary safety: substrings must NOT be corrupted
        assert_eq!(lex.apply("ethosian xdiveapp"), "ethosian xdiveapp");
        assert_eq!(lex.vocabulary_hints().len(), 4);

        // 3. Hot-reload object format `{ terms, replacements }` with mtime bump
        std::thread::sleep(std::time::Duration::from_millis(20));
        fs::write(
            &lex_path,
            r#"{
                "terms": ["Ethös", "Trillion X", "xDive", "Federer"],
                "replacements": {
                    "ex dive": "xDive",
                    "fedderer": "Federer",
                    "colour": "color"
                }
            }"#,
        )
        .unwrap();
        assert_eq!(
            lex.apply("Launch ex dive with fedderer — Colour and COLOUR match"),
            "Launch xDive with Federer — Color and COLOR match"
        );
        assert!(lex.get_json()["loaded"].as_bool() == Some(true));

        // 4. Malformed JSON does NOT panic or erase last valid lexicon rules
        std::thread::sleep(std::time::Duration::from_millis(20));
        fs::write(&lex_path, "{broken json").unwrap();
        assert_eq!(lex.apply("ex dive with fedderer"), "xDive with Federer");
        assert!(lex.get_json().get("last_error").is_some());

        // 5. Decorator integrates with SttRegistry::apply_lexicon & update_from_json
        let reg = SttRegistry::load_from_json_str(SttRegistry::embedded_default_json()).unwrap();
        reg.set_lexicon_path(dir.join("updated-lexicon.json"));
        let updated = reg
            .lexicon_update(&json!({
                "terms": ["Ethös", "xDive"],
                "replacements": { "ex dive": "xDive" }
            }))
            .unwrap();
        assert_eq!(updated["loaded"], json!(true));
        assert_eq!(reg.apply_lexicon("Ship ethos on ex dive"), "Ship Ethös on xDive");

        // Decorator directly wraps authoritative_adapter_for_transcribe()
        struct StubRawStt;
        impl SttAdapter for StubRawStt {
            fn engine_id(&self) -> &str { "stub-raw" }
            fn variant_id(&self) -> &str { "v1" }
            fn backend(&self) -> &str { "stub" }
            fn compute_unit(&self) -> &str { "cpu" }
            fn authoritative_for_commit(&self) -> bool { true }
            fn mode(&self) -> SttMode { StreamingCapability::default().to_stt_mode() }
            fn feed_chunk(
                &self,
                _pcm: &[i16],
                span_start: u64,
                _p: bool,
                _f: bool,
            ) -> Result<Option<SttHypothesis>, String> {
                Ok(Some(SttHypothesis {
                    engine_id: "stub-raw".to_string(),
                    variant_id: "v1".to_string(),
                    span_start_sample: span_start,
                    span_end_sample: span_start + 160,
                    text: "hello ethos and ex dive".to_string(),
                    words: Vec::new(),
                    predicted_next: Vec::new(),
                    eou_prob: None,
                    writes_punctuation: false,
                    is_stable: true,
                    authoritative_for_commit: true,
                    latency_ms: 0.1,
                }))
            }
            fn reset_utterance(&self) {}
        }
        let decorated = LexiconDecoratedAdapter {
            inner: Arc::new(StubRawStt),
            lexicon: Arc::clone(reg.lexicon()),
        };
        let hyp = decorated.feed_chunk(&[0; 160], 0, false, true).unwrap().unwrap();
        assert_eq!(hyp.text, "hello Ethös and xDive");

        let _ = fs::remove_dir_all(&dir);
    }
}
