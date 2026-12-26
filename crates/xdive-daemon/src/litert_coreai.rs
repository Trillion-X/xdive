//! Pure-Rust dynamic C-ABI bindings & thread-pinned runtime for LiteRT-LM
//! (`liblitert-lm.dylib` + `libLiteRtDispatch_AppleCoreAI.dylib`, Apple Neural Engine CoreAI).
//!
//! Mirrors `SkyfallLiteRT/LitertLib.swift` and `SkyfallLiteRT/Engine.swift` with zero
//! Swift/Xcode/Python dependencies and zero hardcoded user paths. All handles are kept
//! pinned to a single dedicated worker thread behind [`LiteRtHandle`].
//!
//! Discovery order (env overrides win, `XDIVE_LITERT_DISABLE=1` turns it off):
//! - Library: `XDIVE_LITERT_LIB` → `<exe>/../Frameworks/liblitert-lm.dylib` →
//!   `$HOME/.xdive/runtime/lib/liblitert-lm.dylib`
//! - Dispatch dir: `XDIVE_LITERT_DISPATCH_DIR` → parent of resolved library (if it holds
//!   `libLiteRtDispatch_AppleCoreAI.dylib`) → `<exe>/../Frameworks` →
//!   `$HOME/.xdive/runtime/lib`
//! - Model: `XDIVE_LITERT_MODEL` →
//!   `$HOME/.xdive/models/gemma-4-E2B-skyfall-coreai/gemma-4-E2B-skyfall_coreai_4k.litertlm`
//! - Persistent CoreAI cache: `<model_parent>/litert-cache/`

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::{c_char, c_int, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

pub const LITERT_LIB_FILENAME: &str = "liblitert-lm.dylib";
pub const LITERT_DISPATCH_FILENAME: &str = "libLiteRtDispatch_AppleCoreAI.dylib";
pub const DEFAULT_MAX_NUM_TOKENS: i32 = 4096;
pub const DEFAULT_STREAM_TIMEOUT: Duration = Duration::from_secs(30);
pub const DEFAULT_ACTION_ROUTE_PREFIX: &str =
    "You route macOS user requests to one action: click, type, press, scroll, open, answer.\n";

/// Resolves `(local_model_dir, local_model_file)` from canonical `multimodal-endpoints.json`
/// (`providers.local_coreai_npu`) — zero hardcoded model names in Rust.
fn configured_coreai_model_hints() -> Vec<(String, String)> {
    let mut hints = Vec::new();
    let doc: Value = serde_json::from_str(crate::check_verifier::DEFAULT_MULTIMODAL_ENDPOINTS_JSON)
        .unwrap_or(Value::Null);
    if let Some(providers) = doc.get("providers").and_then(|v| v.as_object()) {
        for (_id, entry) in providers {
            if entry.get("kind").and_then(|v| v.as_str()) == Some("litert_coreai_npu") {
                if let (Some(dir), Some(file)) = (
                    entry.get("local_model_dir").and_then(|v| v.as_str()),
                    entry.get("local_model_file").and_then(|v| v.as_str()),
                ) {
                    hints.push((dir.to_string(), file.to_string()));
                }
            }
        }
    }
    hints
}

fn discover_any_litertlm_in_models_dir(models_dir: &Path) -> Option<PathBuf> {
    let rd = fs::read_dir(models_dir).ok()?;
    let mut found: Vec<PathBuf> = Vec::new();
    for entry in rd.flatten() {
        let p = entry.path();
        if p.is_file() && p.extension().and_then(|e| e.to_str()) == Some("litertlm") {
            found.push(p);
        } else if p.is_dir() {
            if let Ok(sub) = fs::read_dir(&p) {
                for sub_e in sub.flatten() {
                    let sp = sub_e.path();
                    if sp.is_file() && sp.extension().and_then(|e| e.to_str()) == Some("litertlm") {
                        found.push(sp);
                    }
                }
            }
        }
    }
    found.sort();
    found.into_iter().next()
}

const STATUS_OK: i32 = 0;
const INPUT_DATA_TYPE_TEXT: i32 = 0;
const SAMPLER_TYPE_UNSPECIFIED: i32 = 0;
const MAX_CACHED_BASE_SESSIONS: usize = 4;

// ---------------------------------------------------------------------------
// POSIX dynamic linker bindings (zero external crates)
// ---------------------------------------------------------------------------

#[cfg(unix)]
const RTLD_NOW: c_int = 0x2;

#[cfg(unix)]
extern "C" {
    fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlclose(handle: *mut c_void) -> c_int;
    fn dlerror() -> *const c_char;
}

#[cfg(unix)]
unsafe fn last_dlerror() -> String {
    let err = dlerror();
    if err.is_null() {
        "unknown dlopen error".to_string()
    } else {
        CStr::from_ptr(err).to_string_lossy().into_owned()
    }
}

// ---------------------------------------------------------------------------
// Discovery paths & status snapshot
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiteRtPaths {
    pub lib_path: PathBuf,
    pub dispatch_dir: PathBuf,
    pub model_path: PathBuf,
    pub cache_dir: PathBuf,
}

impl LiteRtPaths {
    /// Discover LiteRT-LM runtime library, CoreAI dispatch directory, and `.litertlm` model.
    /// Returns `None` when disabled via `XDIVE_LITERT_DISABLE=1` or when any required artifact
    /// is missing on disk.
    pub fn discover() -> Option<Self> {
        if std::env::var("XDIVE_LITERT_DISABLE").as_deref() == Ok("1") {
            return None;
        }
        let home = std::env::var_os("HOME").map(PathBuf::from);
        let exe_frameworks = std::env::current_exe()
            .ok()
            .and_then(|e| e.parent().and_then(|m| m.parent()).map(|c| c.join("Frameworks")));

        let env_lib = env_nonempty_path("XDIVE_LITERT_LIB");
        let env_dispatch = env_nonempty_path("XDIVE_LITERT_DISPATCH_DIR");
        let env_model = env_nonempty_path("XDIVE_LITERT_MODEL");

        let mut lib_candidates = Vec::new();
        if let Some(p) = env_lib {
            lib_candidates.push(p);
        }
        if let Some(ref fw) = exe_frameworks {
            lib_candidates.push(fw.join(LITERT_LIB_FILENAME));
        }
        if let Some(ref h) = home {
            lib_candidates.push(
                h.join(".xdive")
                    .join("runtime")
                    .join("lib")
                    .join(LITERT_LIB_FILENAME),
            );
        }
        let lib_path = lib_candidates.into_iter().find(|p| p.is_file())?;

        let mut dispatch_candidates = Vec::new();
        if let Some(p) = env_dispatch {
            dispatch_candidates.push(p);
        }
        if let Some(parent) = lib_path.parent() {
            dispatch_candidates.push(parent.to_path_buf());
        }
        if let Some(ref fw) = exe_frameworks {
            dispatch_candidates.push(fw.clone());
        }
        if let Some(ref h) = home {
            dispatch_candidates.push(h.join(".xdive").join("runtime").join("lib"));
        }
        let dispatch_dir = dispatch_candidates
            .into_iter()
            .find(|d| d.join(LITERT_DISPATCH_FILENAME).is_file())?;

        let mut model_candidates = Vec::new();
        if let Some(p) = env_model {
            model_candidates.push(p);
        }
        if let Some(ref h) = home {
            let models_dir = h.join(".xdive").join("models");
            for (dir_name, file_name) in configured_coreai_model_hints() {
                model_candidates.push(models_dir.join(dir_name).join(file_name));
            }
            if let Some(scanned) = discover_any_litertlm_in_models_dir(&models_dir) {
                model_candidates.push(scanned);
            }
        }
        let model_path = model_candidates.into_iter().find(|p| p.is_file())?;

        let cache_dir = model_path
            .parent()
            .unwrap_or_else(|| Path::new("."))
            .join("litert-cache");

        Some(Self {
            lib_path,
            dispatch_dir,
            model_path,
            cache_dir,
        })
    }

    pub fn new(lib_path: PathBuf, dispatch_dir: PathBuf, model_path: PathBuf) -> Self {
        let cache_dir = model_path
            .parent()
            .unwrap_or_else(|| Path::new("."))
            .join("litert-cache");
        Self {
            lib_path,
            dispatch_dir,
            model_path,
            cache_dir,
        }
    }
}

fn env_nonempty_path(key: &str) -> Option<PathBuf> {
    std::env::var(key)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct LiteRtStatus {
    pub available: bool,
    pub loaded: bool,
    pub model: Option<String>,
    pub latency_ms: Option<f64>,
    pub init_ms: Option<f64>,
    pub last_error: Option<String>,
}

// ---------------------------------------------------------------------------
// Parsing & message formatting helpers (pure functions, unit-testable)
// ---------------------------------------------------------------------------

/// Parse the first `[y, x]` integer pair (0..=1000 scale, y-first) emitted by Gemma-4 CoreAI
/// grounding models and return normalized `(x_norm, y_norm)` in `0.0..=1.0`.
pub fn parse_yx_norm1000_to_xy(raw: &str) -> Option<(f64, f64)> {
    let bytes = raw.as_bytes();
    let skip_ws = |mut i: usize| {
        while i < bytes.len() && matches!(bytes[i], b' ' | b'\t' | b'\n' | b'\r') {
            i += 1;
        }
        i
    };
    let read_num = |mut i: usize| -> Option<(i64, usize)> {
        let start = i;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        if i == start {
            return None;
        }
        let s = std::str::from_utf8(&bytes[start..i]).ok()?;
        let val = s.parse::<i64>().ok()?;
        Some((val, i))
    };

    let mut idx = 0;
    while idx < bytes.len() {
        if bytes[idx] == b'[' {
            let y_start = skip_ws(idx + 1);
            if let Some((y, after_y)) = read_num(y_start) {
                let comma = skip_ws(after_y);
                if comma < bytes.len() && bytes[comma] == b',' {
                    let x_start = skip_ws(comma + 1);
                    if let Some((x, _after_x)) = read_num(x_start) {
                        if (0..=1000).contains(&y) && (0..=1000).contains(&x) {
                            let x_norm = (x as f64) / 1000.0;
                            let y_norm = (y as f64) / 1000.0;
                            return Some((x_norm, y_norm));
                        }
                    }
                }
            }
        }
        idx += 1;
    }
    None
}

/// Convert normalized `(x_norm, y_norm)` in `0.0..=1.0` to integer pixel coordinates within
/// `(frame_w, frame_h)`.
pub fn norm_xy_to_pixels(x_norm: f64, y_norm: f64, frame_w: u32, frame_h: u32) -> (i32, i32) {
    let w = frame_w.max(1);
    let h = frame_h.max(1);
    let px = (x_norm.clamp(0.0, 1.0) * (w as f64)).round() as i32;
    let py = (y_norm.clamp(0.0, 1.0) * (h as f64)).round() as i32;
    (
        px.clamp(0, w.saturating_sub(1) as i32),
        py.clamp(0, h.saturating_sub(1) as i32),
    )
}

/// Extract text from a LiteRT-LM stream chunk payload (supports either plain text or
/// JSON `{"content": "..." | [{"type":"text","text":"..."}]}`).
pub fn text_from_stream_chunk(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.starts_with('{') {
        if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            if let Some(content) = val.get("content") {
                if let Some(s) = content.as_str() {
                    return s.to_string();
                }
                if let Some(parts) = content.as_array() {
                    let mut out = String::new();
                    for part in parts {
                        if part.get("type").and_then(|v| v.as_str()) == Some("text") {
                            if let Some(t) = part.get("text").and_then(|v| v.as_str()) {
                                out.push_str(t);
                            }
                        }
                    }
                    return out;
                }
            }
        }
    }
    raw.to_string()
}

/// Build the sorted-key JSON message expected by `litert_lm_conversation_send_message_stream`
/// for image grounding (matching `SkyfallCore/Model.swift::groundMessage`).
pub fn build_ground_message_json(image_path: &Path, target: &str) -> String {
    let msg = json!({
        "content": [
            { "path": image_path.to_string_lossy(), "type": "image" },
            { "text": format!("Point to the {target}."), "type": "text" }
        ],
        "role": "user"
    });
    serde_json::to_string(&msg).unwrap_or_default()
}

/// Build the sorted-key JSON message for text-only conversation generation.
pub fn build_text_message_json(prompt: &str) -> String {
    let msg = json!({
        "content": [
            { "text": prompt, "type": "text" }
        ],
        "role": "user"
    });
    serde_json::to_string(&msg).unwrap_or_default()
}

/// Numerically stable softmax argmax over candidate log-likelihoods.
pub fn softmax_best(scores: &[f64]) -> Option<(usize, f64)> {
    if scores.is_empty() {
        return None;
    }
    let mut best_i = 0usize;
    let mut max_s = f64::NEG_INFINITY;
    for (i, &s) in scores.iter().enumerate() {
        if s.is_finite() && s > max_s {
            max_s = s;
            best_i = i;
        }
    }
    if !max_s.is_finite() {
        return None;
    }
    let mut sum = 0.0f64;
    for &s in scores {
        if s.is_finite() {
            sum += (s - max_s).exp();
        }
    }
    if sum <= 0.0 || !sum.is_finite() {
        return Some((best_i, 1.0));
    }
    Some((best_i, 1.0 / sum))
}

// ---------------------------------------------------------------------------
// Raw C-ABI symbol table
// ---------------------------------------------------------------------------

type FnGetLastErrorMessage = unsafe extern "C" fn() -> *const c_char;
type FnInputDataCreate =
    unsafe extern "C" fn(i32, *mut c_void, usize, *mut *mut c_void) -> i32;
type FnDelete = unsafe extern "C" fn(*mut c_void) -> i32;
type FnEngineSettingsCreate = unsafe extern "C" fn(
    *const c_char,
    *const c_char,
    *const c_char,
    *const c_char,
    *mut *mut c_void,
) -> i32;
type FnSetI32 = unsafe extern "C" fn(*mut c_void, i32) -> i32;
type FnSetStr = unsafe extern "C" fn(*mut c_void, *const c_char) -> i32;
type FnSetBool = unsafe extern "C" fn(*mut c_void, bool) -> i32;
type FnSetF32 = unsafe extern "C" fn(*mut c_void, f32) -> i32;
type FnSetPtr = unsafe extern "C" fn(*mut c_void, *mut c_void) -> i32;
type FnCreateOut = unsafe extern "C" fn(*mut *mut c_void) -> i32;
type FnCreateFromOne = unsafe extern "C" fn(*mut c_void, *mut *mut c_void) -> i32;
type FnCreateFromTwo = unsafe extern "C" fn(*mut c_void, *mut c_void, *mut *mut c_void) -> i32;
type FnSamplerCreate = unsafe extern "C" fn(i32, *mut *mut c_void) -> i32;
type FnSessionPrefill = unsafe extern "C" fn(*mut c_void, *mut *mut c_void, usize) -> i32;
type FnSessionScore = unsafe extern "C" fn(
    *mut c_void,
    *const *const c_char,
    usize,
    bool,
    *mut *mut c_void,
) -> i32;
type FnRespNum = unsafe extern "C" fn(*mut c_void, *mut usize) -> i32;
type FnRespHas = unsafe extern "C" fn(*mut c_void, usize, *mut bool) -> i32;
type FnRespGet = unsafe extern "C" fn(*mut c_void, usize, *mut f32) -> i32;
type StreamCallback = unsafe extern "C" fn(*mut c_void, *mut c_void);
type FnConvSendStream = unsafe extern "C" fn(
    *mut c_void,
    *const c_char,
    *const c_char,
    *mut c_void,
    StreamCallback,
    *mut c_void,
) -> i32;
type FnChunkGetStr = unsafe extern "C" fn(*mut c_void, *mut *const c_char) -> i32;
type FnChunkGetBool = unsafe extern "C" fn(*mut c_void, *mut bool) -> i32;
type FnChunkGetI32 = unsafe extern "C" fn(*mut c_void, *mut i32) -> i32;

struct LitertLib {
    handle: *mut c_void,
    get_last_error_message: FnGetLastErrorMessage,
    input_data_create: FnInputDataCreate,
    input_data_delete: FnDelete,
    engine_settings_create: FnEngineSettingsCreate,
    engine_settings_delete: FnDelete,
    engine_settings_set_max_num_tokens: FnSetI32,
    engine_settings_set_litert_dispatch_lib_dir: FnSetStr,
    engine_settings_set_cache_dir: FnSetStr,
    engine_create: FnCreateFromOne,
    engine_delete: FnDelete,
    engine_create_session: FnCreateFromTwo,
    sampler_params_create: FnSamplerCreate,
    sampler_params_delete: FnDelete,
    sampler_params_set_top_k: FnSetI32,
    sampler_params_set_temperature: FnSetF32,
    session_config_create: FnCreateOut,
    session_config_delete: FnDelete,
    session_config_set_apply_prompt_template: FnSetBool,
    session_config_set_sampler_params: FnSetPtr,
    session_config_set_max_output_tokens: FnSetI32,
    session_delete: FnDelete,
    session_clone: FnCreateFromOne,
    session_run_prefill: FnSessionPrefill,
    session_run_text_scoring: FnSessionScore,
    responses_delete: FnDelete,
    responses_get_num_candidates: FnRespNum,
    responses_has_score_at: FnRespHas,
    responses_get_score_at: FnRespGet,
    thinking_config_create: FnCreateOut,
    thinking_config_delete: FnDelete,
    thinking_config_set_enable_thinking: FnSetBool,
    thinking_config_set_thinking_token_budget: FnSetI32,
    conversation_config_create: FnCreateOut,
    conversation_config_delete: FnDelete,
    conversation_config_set_session_config: FnSetPtr,
    conversation_config_set_thinking_config: FnSetPtr,
    conversation_create: FnCreateFromTwo,
    conversation_delete: FnDelete,
    conversation_send_message_stream: FnConvSendStream,
    conversation_optional_args_create: FnCreateOut,
    conversation_optional_args_delete: FnDelete,
    conversation_optional_args_set_max_output_tokens: FnSetI32,
    stream_chunk_get_text: FnChunkGetStr,
    stream_chunk_is_final: FnChunkGetBool,
    stream_chunk_get_error: FnChunkGetStr,
    stream_chunk_get_status_code: FnChunkGetI32,
}

// Safety: `LitertLib` holds immutable function pointers into a loaded dylib.
// All handle calls are serialized on the dedicated worker thread except read-only
// stream chunk accessors invoked on LiteRT's callback thread.
unsafe impl Send for LitertLib {}
unsafe impl Sync for LitertLib {}

impl LitertLib {
    #[cfg(unix)]
    unsafe fn load_sym<T: Copy>(handle: *mut c_void, name: &str, lib_path: &Path) -> Result<T, String> {
        let cname = CString::new(name).map_err(|e| format!("invalid symbol {name}: {e}"))?;
        let ptr = dlsym(handle, cname.as_ptr());
        if ptr.is_null() {
            return Err(format!(
                "{} does not export {name}: {}",
                lib_path.display(),
                last_dlerror()
            ));
        }
        Ok(std::mem::transmute_copy(&ptr))
    }

    #[cfg(unix)]
    fn open(path: &Path) -> Result<Self, String> {
        let cpath = CString::new(path.to_string_lossy().as_bytes())
            .map_err(|e| format!("invalid library path {}: {e}", path.display()))?;
        // Clear any stale dlerror before dlopen.
        unsafe {
            let _ = dlerror();
            let handle = dlopen(cpath.as_ptr(), RTLD_NOW);
            if handle.is_null() {
                return Err(format!(
                    "dlopen failed for {}: {}",
                    path.display(),
                    last_dlerror()
                ));
            }
            let result = (|| -> Result<Self, String> {
                Ok(Self {
                    handle,
                    get_last_error_message: Self::load_sym(handle, "litert_lm_get_last_error_message", path)?,
                    input_data_create: Self::load_sym(handle, "litert_lm_input_data_create", path)?,
                    input_data_delete: Self::load_sym(handle, "litert_lm_input_data_delete", path)?,
                    engine_settings_create: Self::load_sym(handle, "litert_lm_engine_settings_create", path)?,
                    engine_settings_delete: Self::load_sym(handle, "litert_lm_engine_settings_delete", path)?,
                    engine_settings_set_max_num_tokens: Self::load_sym(handle, "litert_lm_engine_settings_set_max_num_tokens", path)?,
                    engine_settings_set_litert_dispatch_lib_dir: Self::load_sym(handle, "litert_lm_engine_settings_set_litert_dispatch_lib_dir", path)?,
                    engine_settings_set_cache_dir: Self::load_sym(handle, "litert_lm_engine_settings_set_cache_dir", path)?,
                    engine_create: Self::load_sym(handle, "litert_lm_engine_create", path)?,
                    engine_delete: Self::load_sym(handle, "litert_lm_engine_delete", path)?,
                    engine_create_session: Self::load_sym(handle, "litert_lm_engine_create_session", path)?,
                    sampler_params_create: Self::load_sym(handle, "litert_lm_sampler_params_create", path)?,
                    sampler_params_delete: Self::load_sym(handle, "litert_lm_sampler_params_delete", path)?,
                    sampler_params_set_top_k: Self::load_sym(handle, "litert_lm_sampler_params_set_top_k", path)?,
                    sampler_params_set_temperature: Self::load_sym(handle, "litert_lm_sampler_params_set_temperature", path)?,
                    session_config_create: Self::load_sym(handle, "litert_lm_session_config_create", path)?,
                    session_config_delete: Self::load_sym(handle, "litert_lm_session_config_delete", path)?,
                    session_config_set_apply_prompt_template: Self::load_sym(handle, "litert_lm_session_config_set_apply_prompt_template", path)?,
                    session_config_set_sampler_params: Self::load_sym(handle, "litert_lm_session_config_set_sampler_params", path)?,
                    session_config_set_max_output_tokens: Self::load_sym(handle, "litert_lm_session_config_set_max_output_tokens", path)?,
                    session_delete: Self::load_sym(handle, "litert_lm_session_delete", path)?,
                    session_clone: Self::load_sym(handle, "litert_lm_session_clone", path)?,
                    session_run_prefill: Self::load_sym(handle, "litert_lm_session_run_prefill", path)?,
                    session_run_text_scoring: Self::load_sym(handle, "litert_lm_session_run_text_scoring", path)?,
                    responses_delete: Self::load_sym(handle, "litert_lm_responses_delete", path)?,
                    responses_get_num_candidates: Self::load_sym(handle, "litert_lm_responses_get_num_candidates", path)?,
                    responses_has_score_at: Self::load_sym(handle, "litert_lm_responses_has_score_at", path)?,
                    responses_get_score_at: Self::load_sym(handle, "litert_lm_responses_get_score_at", path)?,
                    thinking_config_create: Self::load_sym(handle, "litert_lm_thinking_config_create", path)?,
                    thinking_config_delete: Self::load_sym(handle, "litert_lm_thinking_config_delete", path)?,
                    thinking_config_set_enable_thinking: Self::load_sym(handle, "litert_lm_thinking_config_set_enable_thinking", path)?,
                    thinking_config_set_thinking_token_budget: Self::load_sym(handle, "litert_lm_thinking_config_set_thinking_token_budget", path)?,
                    conversation_config_create: Self::load_sym(handle, "litert_lm_conversation_config_create", path)?,
                    conversation_config_delete: Self::load_sym(handle, "litert_lm_conversation_config_delete", path)?,
                    conversation_config_set_session_config: Self::load_sym(handle, "litert_lm_conversation_config_set_session_config", path)?,
                    conversation_config_set_thinking_config: Self::load_sym(handle, "litert_lm_conversation_config_set_thinking_config", path)?,
                    conversation_create: Self::load_sym(handle, "litert_lm_conversation_create", path)?,
                    conversation_delete: Self::load_sym(handle, "litert_lm_conversation_delete", path)?,
                    conversation_send_message_stream: Self::load_sym(handle, "litert_lm_conversation_send_message_stream", path)?,
                    conversation_optional_args_create: Self::load_sym(handle, "litert_lm_conversation_optional_args_create", path)?,
                    conversation_optional_args_delete: Self::load_sym(handle, "litert_lm_conversation_optional_args_delete", path)?,
                    conversation_optional_args_set_max_output_tokens: Self::load_sym(handle, "litert_lm_conversation_optional_args_set_max_output_tokens", path)?,
                    stream_chunk_get_text: Self::load_sym(handle, "litert_lm_stream_chunk_get_text", path)?,
                    stream_chunk_is_final: Self::load_sym(handle, "litert_lm_stream_chunk_is_final", path)?,
                    stream_chunk_get_error: Self::load_sym(handle, "litert_lm_stream_chunk_get_error", path)?,
                    stream_chunk_get_status_code: Self::load_sym(handle, "litert_lm_stream_chunk_get_status_code", path)?,
                })
            })();
            if result.is_err() {
                dlclose(handle);
            }
            result
        }
    }

    #[cfg(not(unix))]
    fn open(path: &Path) -> Result<Self, String> {
        Err(format!("LiteRT-LM dynamic loading is only supported on Unix (requested {})", path.display()))
    }

    fn check(&self, status: i32, func_name: &str) -> Result<(), String> {
        if status == STATUS_OK {
            return Ok(());
        }
        let mut msg = format!("{func_name} returned status {status}");
        unsafe {
            let ptr = (self.get_last_error_message)();
            if !ptr.is_null() {
                let detail = CStr::from_ptr(ptr).to_string_lossy();
                if !detail.is_empty() {
                    msg.push_str(": ");
                    msg.push_str(&detail);
                }
            }
        }
        Err(msg)
    }
}

impl Drop for LitertLib {
    fn drop(&mut self) {
        #[cfg(unix)]
        unsafe {
            if !self.handle.is_null() {
                dlclose(self.handle);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Safe RAII wrappers (confined to the dedicated inference worker thread)
// ---------------------------------------------------------------------------

struct InputData {
    ptr: *mut c_void,
    lib: Arc<LitertLib>,
}

impl InputData {
    fn text(text: &str, lib: Arc<LitertLib>) -> Result<Self, String> {
        let bytes = text.as_bytes();
        let mut ptr: *mut c_void = std::ptr::null_mut();
        let status = unsafe {
            (lib.input_data_create)(
                INPUT_DATA_TYPE_TEXT,
                bytes.as_ptr() as *mut c_void,
                bytes.len(),
                &mut ptr,
            )
        };
        lib.check(status, "litert_lm_input_data_create")?;
        if ptr.is_null() {
            return Err("litert_lm_input_data_create returned null".to_string());
        }
        Ok(Self { ptr, lib })
    }
}

impl Drop for InputData {
    fn drop(&mut self) {
        unsafe {
            let _ = (self.lib.input_data_delete)(self.ptr);
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct LiteRtSessionConfig {
    pub apply_prompt_template: Option<bool>,
    pub max_output_tokens: Option<i32>,
    pub top_k: Option<i32>,
    pub temperature: Option<f32>,
}

/// A loaded LiteRT-LM engine (`npu` decode, `gpu` vision, `cpu` audio, 4096 max tokens).
pub struct LiteRtEngine {
    lib: Arc<LitertLib>,
    settings: *mut c_void,
    engine: *mut c_void,
    model_path: PathBuf,
}

impl LiteRtEngine {
    pub fn open(paths: &LiteRtPaths) -> Result<Self, String> {
        let lib = Arc::new(LitertLib::open(&paths.lib_path)?);
        fs::create_dir_all(&paths.cache_dir).map_err(|e| {
            format!(
                "failed to create LiteRT cache dir {}: {e}",
                paths.cache_dir.display()
            )
        })?;

        let c_model = CString::new(paths.model_path.to_string_lossy().as_bytes())
            .map_err(|e| format!("invalid model path: {e}"))?;
        let c_dispatch = CString::new(paths.dispatch_dir.to_string_lossy().as_bytes())
            .map_err(|e| format!("invalid dispatch dir: {e}"))?;
        let c_cache = CString::new(paths.cache_dir.to_string_lossy().as_bytes())
            .map_err(|e| format!("invalid cache dir: {e}"))?;
        let c_npu = CString::new("npu").unwrap();
        let c_gpu = CString::new("gpu").unwrap();
        let c_cpu = CString::new("cpu").unwrap();

        let mut settings: *mut c_void = std::ptr::null_mut();
        let rc = unsafe {
            (lib.engine_settings_create)(
                c_model.as_ptr(),
                c_npu.as_ptr(),
                c_gpu.as_ptr(),
                c_cpu.as_ptr(),
                &mut settings,
            )
        };
        lib.check(rc, "litert_lm_engine_settings_create")?;
        if settings.is_null() {
            return Err("litert_lm_engine_settings_create returned null".to_string());
        }

        let setup = (|| -> Result<*mut c_void, String> {
            let rc = unsafe {
                (lib.engine_settings_set_litert_dispatch_lib_dir)(settings, c_dispatch.as_ptr())
            };
            lib.check(rc, "litert_lm_engine_settings_set_litert_dispatch_lib_dir")?;

            let rc = unsafe { (lib.engine_settings_set_cache_dir)(settings, c_cache.as_ptr()) };
            lib.check(rc, "litert_lm_engine_settings_set_cache_dir")?;

            let rc = unsafe {
                (lib.engine_settings_set_max_num_tokens)(settings, DEFAULT_MAX_NUM_TOKENS)
            };
            lib.check(rc, "litert_lm_engine_settings_set_max_num_tokens")?;

            let mut engine: *mut c_void = std::ptr::null_mut();
            let rc = unsafe { (lib.engine_create)(settings, &mut engine) };
            lib.check(rc, "litert_lm_engine_create")?;
            if engine.is_null() {
                return Err("litert_lm_engine_create returned null".to_string());
            }
            Ok(engine)
        })();

        match setup {
            Ok(engine) => Ok(Self {
                lib,
                settings,
                engine,
                model_path: paths.model_path.clone(),
            }),
            Err(err) => {
                unsafe {
                    let _ = (lib.engine_settings_delete)(settings);
                }
                Err(err)
            }
        }
    }

    pub fn model_path(&self) -> &Path {
        &self.model_path
    }

    pub fn create_session(&self, cfg: &LiteRtSessionConfig) -> Result<LiteRtSession, String> {
        let mut sampler: *mut c_void = std::ptr::null_mut();
        if cfg.top_k.is_some() || cfg.temperature.is_some() {
            let rc = unsafe { (self.lib.sampler_params_create)(SAMPLER_TYPE_UNSPECIFIED, &mut sampler) };
            self.lib.check(rc, "litert_lm_sampler_params_create")?;
        }
        let mut session_cfg: *mut c_void = std::ptr::null_mut();

        let res = (|| -> Result<*mut c_void, String> {
            if !sampler.is_null() {
                if let Some(top_k) = cfg.top_k {
                    let rc = unsafe { (self.lib.sampler_params_set_top_k)(sampler, top_k) };
                    self.lib.check(rc, "litert_lm_sampler_params_set_top_k")?;
                }
                if let Some(temp) = cfg.temperature {
                    let rc = unsafe { (self.lib.sampler_params_set_temperature)(sampler, temp) };
                    self.lib.check(rc, "litert_lm_sampler_params_set_temperature")?;
                }
            }

            let rc = unsafe { (self.lib.session_config_create)(&mut session_cfg) };
            self.lib.check(rc, "litert_lm_session_config_create")?;

            if let Some(apply) = cfg.apply_prompt_template {
                let rc = unsafe {
                    (self.lib.session_config_set_apply_prompt_template)(session_cfg, apply)
                };
                self.lib
                    .check(rc, "litert_lm_session_config_set_apply_prompt_template")?;
            }
            if !sampler.is_null() {
                let rc = unsafe {
                    (self.lib.session_config_set_sampler_params)(session_cfg, sampler)
                };
                self.lib
                    .check(rc, "litert_lm_session_config_set_sampler_params")?;
            }
            if let Some(max_tok) = cfg.max_output_tokens {
                let rc = unsafe {
                    (self.lib.session_config_set_max_output_tokens)(session_cfg, max_tok)
                };
                self.lib
                    .check(rc, "litert_lm_session_config_set_max_output_tokens")?;
            }

            let mut session: *mut c_void = std::ptr::null_mut();
            let rc =
                unsafe { (self.lib.engine_create_session)(self.engine, session_cfg, &mut session) };
            self.lib.check(rc, "litert_lm_engine_create_session")?;
            if session.is_null() {
                return Err("litert_lm_engine_create_session returned null".to_string());
            }
            Ok(session)
        })();

        unsafe {
            if !session_cfg.is_null() {
                let _ = (self.lib.session_config_delete)(session_cfg);
            }
            if !sampler.is_null() {
                let _ = (self.lib.sampler_params_delete)(sampler);
            }
        }

        res.map(|ptr| LiteRtSession {
            ptr,
            lib: Arc::clone(&self.lib),
        })
    }

    pub fn create_conversation(&self, max_output_tokens: i32) -> Result<LiteRtConversation, String> {
        let mut thinking: *mut c_void = std::ptr::null_mut();
        let mut sampler: *mut c_void = std::ptr::null_mut();
        let mut session_cfg: *mut c_void = std::ptr::null_mut();
        let mut conv_cfg: *mut c_void = std::ptr::null_mut();

        let res = (|| -> Result<*mut c_void, String> {
            let rc = unsafe { (self.lib.thinking_config_create)(&mut thinking) };
            self.lib.check(rc, "litert_lm_thinking_config_create")?;
            let rc = unsafe { (self.lib.thinking_config_set_enable_thinking)(thinking, false) };
            self.lib
                .check(rc, "litert_lm_thinking_config_set_enable_thinking")?;
            let rc = unsafe { (self.lib.thinking_config_set_thinking_token_budget)(thinking, 0) };
            self.lib
                .check(rc, "litert_lm_thinking_config_set_thinking_token_budget")?;

            let rc =
                unsafe { (self.lib.sampler_params_create)(SAMPLER_TYPE_UNSPECIFIED, &mut sampler) };
            self.lib.check(rc, "litert_lm_sampler_params_create")?;
            let rc = unsafe { (self.lib.sampler_params_set_top_k)(sampler, 1) };
            self.lib.check(rc, "litert_lm_sampler_params_set_top_k")?;
            let rc = unsafe { (self.lib.sampler_params_set_temperature)(sampler, 0.0) };
            self.lib
                .check(rc, "litert_lm_sampler_params_set_temperature")?;

            let rc = unsafe { (self.lib.session_config_create)(&mut session_cfg) };
            self.lib.check(rc, "litert_lm_session_config_create")?;
            let rc =
                unsafe { (self.lib.session_config_set_sampler_params)(session_cfg, sampler) };
            self.lib
                .check(rc, "litert_lm_session_config_set_sampler_params")?;
            let rc = unsafe {
                (self.lib.session_config_set_max_output_tokens)(session_cfg, max_output_tokens)
            };
            self.lib
                .check(rc, "litert_lm_session_config_set_max_output_tokens")?;

            let rc = unsafe { (self.lib.conversation_config_create)(&mut conv_cfg) };
            self.lib.check(rc, "litert_lm_conversation_config_create")?;
            let rc = unsafe {
                (self.lib.conversation_config_set_session_config)(conv_cfg, session_cfg)
            };
            self.lib
                .check(rc, "litert_lm_conversation_config_set_session_config")?;
            let rc = unsafe {
                (self.lib.conversation_config_set_thinking_config)(conv_cfg, thinking)
            };
            self.lib
                .check(rc, "litert_lm_conversation_config_set_thinking_config")?;

            let mut conv: *mut c_void = std::ptr::null_mut();
            let rc = unsafe { (self.lib.conversation_create)(self.engine, conv_cfg, &mut conv) };
            self.lib.check(rc, "litert_lm_conversation_create")?;
            if conv.is_null() {
                return Err("litert_lm_conversation_create returned null".to_string());
            }
            Ok(conv)
        })();

        unsafe {
            if !conv_cfg.is_null() {
                let _ = (self.lib.conversation_config_delete)(conv_cfg);
            }
            if !session_cfg.is_null() {
                let _ = (self.lib.session_config_delete)(session_cfg);
            }
            if !sampler.is_null() {
                let _ = (self.lib.sampler_params_delete)(sampler);
            }
            if !thinking.is_null() {
                let _ = (self.lib.thinking_config_delete)(thinking);
            }
        }

        res.map(|ptr| LiteRtConversation {
            ptr,
            lib: Arc::clone(&self.lib),
            contexts: Vec::new(),
        })
    }
}

impl Drop for LiteRtEngine {
    fn drop(&mut self) {
        unsafe {
            if !self.engine.is_null() {
                let _ = (self.lib.engine_delete)(self.engine);
            }
            if !self.settings.is_null() {
                let _ = (self.lib.engine_settings_delete)(self.settings);
            }
        }
    }
}

/// A KV-cache-backed LiteRT-LM session for fast `prefill` / `clone` / `score` on Apple NPU.
pub struct LiteRtSession {
    ptr: *mut c_void,
    lib: Arc<LitertLib>,
}

impl LiteRtSession {
    pub fn prefill(&self, text: &str) -> Result<(), String> {
        let input = InputData::text(text, Arc::clone(&self.lib))?;
        let mut inputs = [input.ptr];
        let rc = unsafe { (self.lib.session_run_prefill)(self.ptr, inputs.as_mut_ptr(), 1) };
        self.lib.check(rc, "litert_lm_session_run_prefill")
    }

    pub fn clone_session(&self) -> Result<Self, String> {
        let mut cloned: *mut c_void = std::ptr::null_mut();
        let rc = unsafe { (self.lib.session_clone)(self.ptr, &mut cloned) };
        self.lib.check(rc, "litert_lm_session_clone")?;
        if cloned.is_null() {
            return Err("litert_lm_session_clone returned null".to_string());
        }
        Ok(Self {
            ptr: cloned,
            lib: Arc::clone(&self.lib),
        })
    }

    pub fn score(&self, targets: &[&str]) -> Result<Vec<f64>, String> {
        if targets.is_empty() {
            return Ok(Vec::new());
        }
        let c_targets: Vec<CString> = targets
            .iter()
            .map(|t| CString::new(*t).map_err(|e| format!("invalid scoring target: {e}")))
            .collect::<Result<_, _>>()?;
        let ptrs: Vec<*const c_char> = c_targets.iter().map(|s| s.as_ptr()).collect();

        let mut responses: *mut c_void = std::ptr::null_mut();
        let rc = unsafe {
            (self.lib.session_run_text_scoring)(
                self.ptr,
                ptrs.as_ptr(),
                ptrs.len(),
                false,
                &mut responses,
            )
        };
        self.lib.check(rc, "litert_lm_session_run_text_scoring")?;
        if responses.is_null() {
            return Err("litert_lm_session_run_text_scoring returned null".to_string());
        }

        struct RespGuard<'a> {
            ptr: *mut c_void,
            lib: &'a LitertLib,
        }
        impl Drop for RespGuard<'_> {
            fn drop(&mut self) {
                unsafe {
                    let _ = (self.lib.responses_delete)(self.ptr);
                }
            }
        }
        let _guard = RespGuard {
            ptr: responses,
            lib: &self.lib,
        };

        let mut count: usize = 0;
        let rc = unsafe { (self.lib.responses_get_num_candidates)(responses, &mut count) };
        self.lib.check(rc, "litert_lm_responses_get_num_candidates")?;

        let mut out = Vec::with_capacity(count);
        for idx in 0..count {
            let mut has_score = false;
            let rc = unsafe { (self.lib.responses_has_score_at)(responses, idx, &mut has_score) };
            self.lib.check(rc, "litert_lm_responses_has_score_at")?;
            if has_score {
                let mut val: f32 = 0.0;
                let rc = unsafe { (self.lib.responses_get_score_at)(responses, idx, &mut val) };
                self.lib.check(rc, "litert_lm_responses_get_score_at")?;
                out.push(val as f64);
            } else {
                out.push(f64::NEG_INFINITY);
            }
        }
        Ok(out)
    }
}

impl Drop for LiteRtSession {
    fn drop(&mut self) {
        unsafe {
            if !self.ptr.is_null() {
                let _ = (self.lib.session_delete)(self.ptr);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Async stream synchronization for LiteRtConversation
// ---------------------------------------------------------------------------

#[derive(Default)]
struct StreamState {
    text: String,
    done: bool,
    error: Option<String>,
}

struct StreamContext {
    lib: Arc<LitertLib>,
    state: Mutex<StreamState>,
    condvar: Condvar,
}

unsafe extern "C" fn on_stream_chunk(user_data: *mut c_void, chunk: *mut c_void) {
    if user_data.is_null() || chunk.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let ctx = &*(user_data as *const StreamContext);
        let mut err_ptr: *const c_char = std::ptr::null();
        if (ctx.lib.stream_chunk_get_error)(chunk, &mut err_ptr) == STATUS_OK && !err_ptr.is_null() {
            let mut code: i32 = 0;
            let _ = (ctx.lib.stream_chunk_get_status_code)(chunk, &mut code);
            let msg = CStr::from_ptr(err_ptr).to_string_lossy().into_owned();
            if !msg.is_empty() {
                if let Ok(mut st) = ctx.state.lock() {
                    st.error = Some(format!("stream chunk error (status {code}): {msg}"));
                    st.done = true;
                    ctx.condvar.notify_all();
                }
                return;
            }
        }

        let mut text_ptr: *const c_char = std::ptr::null();
        let piece = if (ctx.lib.stream_chunk_get_text)(chunk, &mut text_ptr) == STATUS_OK
            && !text_ptr.is_null()
        {
            let raw = CStr::from_ptr(text_ptr).to_string_lossy();
            text_from_stream_chunk(&raw)
        } else {
            String::new()
        };

        let mut is_final = false;
        let _ = (ctx.lib.stream_chunk_is_final)(chunk, &mut is_final);

        if let Ok(mut st) = ctx.state.lock() {
            if !piece.is_empty() {
                st.text.push_str(&piece);
            }
            if is_final {
                st.done = true;
                ctx.condvar.notify_all();
            }
        }
    }));
}

/// Multi-turn LiteRT-LM conversation (GPU vision + NPU decode, greedy, thinking off).
pub struct LiteRtConversation {
    ptr: *mut c_void,
    lib: Arc<LitertLib>,
    /// Retained until after `conversation_delete` in `Drop`, protecting against late
    /// callbacks from LiteRT's internal worker thread (including after timeouts).
    contexts: Vec<Arc<StreamContext>>,
}

impl LiteRtConversation {
    pub fn send_stream(
        &mut self,
        message_json: &str,
        context_json: &str,
        max_output_tokens: Option<i32>,
        timeout: Duration,
    ) -> Result<String, String> {
        let mut opt_args: *mut c_void = std::ptr::null_mut();
        let rc = unsafe { (self.lib.conversation_optional_args_create)(&mut opt_args) };
        self.lib
            .check(rc, "litert_lm_conversation_optional_args_create")?;

        struct OptGuard<'a> {
            ptr: *mut c_void,
            lib: &'a LitertLib,
        }
        impl Drop for OptGuard<'_> {
            fn drop(&mut self) {
                unsafe {
                    let _ = (self.lib.conversation_optional_args_delete)(self.ptr);
                }
            }
        }
        let _opt_guard = OptGuard {
            ptr: opt_args,
            lib: &self.lib,
        };

        if let Some(max_tok) = max_output_tokens {
            let rc = unsafe {
                (self.lib.conversation_optional_args_set_max_output_tokens)(opt_args, max_tok)
            };
            self.lib
                .check(rc, "litert_lm_conversation_optional_args_set_max_output_tokens")?;
        }

        let c_msg = CString::new(message_json).map_err(|e| format!("invalid message JSON: {e}"))?;
        let c_ctx = CString::new(context_json).map_err(|e| format!("invalid context JSON: {e}"))?;

        let ctx = Arc::new(StreamContext {
            lib: Arc::clone(&self.lib),
            state: Mutex::new(StreamState::default()),
            condvar: Condvar::new(),
        });
        let user_data = Arc::as_ptr(&ctx) as *mut c_void;
        self.contexts.push(Arc::clone(&ctx));

        let rc = unsafe {
            (self.lib.conversation_send_message_stream)(
                self.ptr,
                c_msg.as_ptr(),
                c_ctx.as_ptr(),
                opt_args,
                on_stream_chunk,
                user_data,
            )
        };
        self.lib
            .check(rc, "litert_lm_conversation_send_message_stream")?;

        let deadline = Instant::now() + timeout;
        let mut st = ctx.state.lock().unwrap_or_else(|e| e.into_inner());
        while !st.done {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(format!(
                    "LiteRT-LM stream timed out after {} ms",
                    timeout.as_millis()
                ));
            }
            let (guard, wait_res) = ctx
                .condvar
                .wait_timeout(st, remaining)
                .unwrap_or_else(|e| e.into_inner());
            st = guard;
            if wait_res.timed_out() && !st.done {
                return Err(format!(
                    "LiteRT-LM stream timed out after {} ms",
                    timeout.as_millis()
                ));
            }
        }
        if let Some(ref err) = st.error {
            return Err(err.clone());
        }
        Ok(st.text.clone())
    }

    /// Ground a UI target inside `image_path`.
    /// Returns `(x_norm, y_norm, raw_text)` where coordinates are normalized `0.0..=1.0`,
    /// parsed from the model's `[y, x]` `0..=1000` response.
    pub fn ground_image(
        &mut self,
        image_path: &Path,
        target: &str,
        max_output_tokens: i32,
        timeout: Duration,
    ) -> Result<(f64, f64, String), String> {
        let msg = build_ground_message_json(image_path, target);
        let raw = self.send_stream(&msg, "{}", Some(max_output_tokens), timeout)?;
        let (x_norm, y_norm) = parse_yx_norm1000_to_xy(&raw)
            .ok_or_else(|| format!("could not parse [y, x] grounding point from: {raw:?}"))?;
        Ok((x_norm, y_norm, raw))
    }

    /// Run text generation on the conversation and wait for stream completion.
    pub fn generate_text(
        &mut self,
        prompt: &str,
        max_output_tokens: i32,
        timeout: Duration,
    ) -> Result<String, String> {
        let msg = build_text_message_json(prompt);
        self.send_stream(&msg, "{}", Some(max_output_tokens), timeout)
    }
}

impl Drop for LiteRtConversation {
    fn drop(&mut self) {
        // Delete conversation first so LiteRT stops invoking stream callbacks before
        // `self.contexts` drops.
        unsafe {
            if !self.ptr.is_null() {
                let _ = (self.lib.conversation_delete)(self.ptr);
            }
        }
        self.contexts.clear();
    }
}

// ---------------------------------------------------------------------------
// Thread-pinned worker handle (Send + Sync for DaemonState)
// ---------------------------------------------------------------------------

enum WorkerCmd {
    Warm {
        reply: mpsc::Sender<Result<f64, String>>,
    },
    Score {
        prefix: String,
        query: String,
        targets: Vec<String>,
        reply: mpsc::Sender<Result<(Vec<f64>, f64), String>>,
    },
    GroundImage {
        image_path: PathBuf,
        target: String,
        max_output_tokens: i32,
        timeout: Duration,
        reply: mpsc::Sender<Result<(f64, f64, String, f64), String>>,
    },
    GenerateText {
        prompt: String,
        max_output_tokens: i32,
        timeout: Duration,
        reply: mpsc::Sender<Result<(String, f64), String>>,
    },
    Shutdown,
}

struct WorkerState {
    // Declared before `engine` so cached sessions always drop before the engine.
    base_sessions: HashMap<String, LiteRtSession>,
    base_session_order: Vec<String>,
    engine: LiteRtEngine,
}

impl WorkerState {
    fn load(paths: &LiteRtPaths) -> Result<(Self, f64), String> {
        let t0 = Instant::now();
        let engine = LiteRtEngine::open(paths)?;
        let init_ms = t0.elapsed().as_secs_f64() * 1000.0;
        Ok((
            Self {
                base_sessions: HashMap::new(),
                base_session_order: Vec::new(),
                engine,
            },
            init_ms,
        ))
    }

    fn get_or_prefill_base(&mut self, prefix: &str) -> Result<&LiteRtSession, String> {
        if !self.base_sessions.contains_key(prefix) {
            while self.base_session_order.len() >= MAX_CACHED_BASE_SESSIONS {
                if let Some(oldest) = self.base_session_order.first().cloned() {
                    self.base_session_order.remove(0);
                    self.base_sessions.remove(&oldest);
                }
            }
            let sess = self.engine.create_session(&LiteRtSessionConfig {
                apply_prompt_template: Some(false),
                max_output_tokens: None,
                top_k: None,
                temperature: None,
            })?;
            sess.prefill(prefix)?;
            self.base_session_order.push(prefix.to_string());
            self.base_sessions.insert(prefix.to_string(), sess);
        }
        Ok(self.base_sessions.get(prefix).unwrap())
    }

    fn clone_and_score(
        &mut self,
        prefix: &str,
        query: &str,
        targets: &[String],
    ) -> Result<(Vec<f64>, f64), String> {
        let base = self.get_or_prefill_base(prefix)?;
        let t0 = Instant::now();
        let cloned = base.clone_session()?;
        cloned.prefill(query)?;
        let refs: Vec<&str> = targets.iter().map(|s| s.as_str()).collect();
        let scores = cloned.score(&refs)?;
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        Ok((scores, ms))
    }
}

struct HandleInner {
    tx: Option<mpsc::Sender<WorkerCmd>>,
    thread: Option<JoinHandle<()>>,
}

#[cfg(unix)]
fn check_loadable(path: &Path) -> Result<(), String> {
    let file = CString::new(path.as_os_str().as_encoded_bytes()).map_err(|e| e.to_string())?;
    unsafe {
        let handle = dlopen(file.as_ptr(), RTLD_NOW);
        if handle.is_null() { return Err(format!("dlopen failed: {}", last_dlerror())); }
        dlclose(handle);
    }
    Ok(())
}

#[cfg(not(unix))]
fn check_loadable(_: &Path) -> Result<(), String> {
    Err("only supported on Unix".to_string())
}

/// Shareable, thread-safe handle to the optional Apple Neural Engine CoreAI LiteRT-LM worker.
/// Lazily spawns its dedicated inference thread on first call so daemon startup pays zero cost
/// when CoreAI is unused or unavailable.
pub struct LiteRtHandle {
    fixed: Option<LiteRtPaths>,
    rediscover: bool,
    ready: OnceLock<LiteRtPaths>,
    last_probe: Mutex<Option<Instant>>,
    preparing: AtomicBool,
    inner: Mutex<HandleInner>,
    status: Arc<Mutex<LiteRtStatus>>,
}

impl LiteRtHandle {
    /// Discover CoreAI dylib + model on disk without loading them into memory yet.
    pub fn discover() -> Self {
        let mut handle = Self::unavailable();
        handle.rediscover = true;
        handle
    }

    /// Construct a handle explicitly disabled / unavailable (useful for unit tests).
    pub fn unavailable() -> Self {
        Self::from_paths(None)
    }

    pub fn from_paths(paths: Option<LiteRtPaths>) -> Self {
        let initial_status = LiteRtStatus {
            available: false,
            loaded: false,
            model: paths.as_ref().map(|p| p.model_path.display().to_string()),
            latency_ms: None,
            init_ms: None,
            last_error: None,
        };
        Self {
            fixed: paths,
            rediscover: false,
            ready: OnceLock::new(),
            last_probe: Mutex::new(None),
            preparing: AtomicBool::new(false),
            inner: Mutex::new(HandleInner {
                tx: None,
                thread: None,
            }),
            status: Arc::new(Mutex::new(initial_status)),
        }
    }

    /// Cache a success for this worker's lifetime. A miss only postpones the next
    /// discovery, so a model downloaded after launch works on the next turn.
    pub fn is_available(&self) -> bool {
        self.probe_at(Instant::now(), || {
            if !self.rediscover && self.fixed.is_none() { return Ok(None); }
            // Both binaries weak-link the framework. The loader alone can accept
            // them on an older Mac, even though calling into them would fail.
            #[cfg(target_os = "macos")]
            {
                let data: Value = serde_json::from_str(crate::check_verifier::DEFAULT_MULTIMODAL_ENDPOINTS_JSON).map_err(|e| e.to_string())?;
                let framework = data["providers"]["local_coreai_npu"]["required_framework"].as_str().ok_or("missing framework path")?;
                check_loadable(Path::new(framework)).map_err(|_| "only supported on a Mac with the required framework".to_string())?;
            }
            let paths = if self.rediscover { LiteRtPaths::discover() } else { self.fixed.clone() };
            let Some(paths) = paths else { return Ok(None) };
            check_loadable(&paths.dispatch_dir.join(LITERT_DISPATCH_FILENAME))?;
            LitertLib::open(&paths.lib_path).map(std::mem::forget)?;
            Ok(Some(paths))
        })
    }

    fn probe_at(&self, now: Instant, probe: impl FnOnce() -> Result<Option<LiteRtPaths>, String>) -> bool {
        if self.ready.get().is_some() { return true; }
        let mut last = self.last_probe.lock().unwrap_or_else(|e| e.into_inner());
        if self.ready.get().is_some() { return true; }
        if last.is_some_and(|at| now.saturating_duration_since(at) < Duration::from_secs(5)) {
            return false;
        }
        *last = Some(now);
        let result = probe();
        let mut status = self.status.lock().unwrap_or_else(|e| e.into_inner());
        match result {
            Ok(Some(paths)) => {
                status.model = Some(paths.model_path.display().to_string());
                status.available = true;
                status.last_error = None;
                let _ = self.ready.set(paths);
                true
            }
            other => {
                status.available = false;
                status.last_error = other.err();
                false
            }
        }
    }

    pub fn paths(&self) -> Option<&LiteRtPaths> {
        self.ready.get().or(self.fixed.as_ref())
    }

    pub fn status(&self) -> LiteRtStatus {
        self.status.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn status_json(&self) -> Value {
        let s = self.status();
        json!({
            "available": s.available,
            "loaded": s.loaded,
            "model": s.model,
            "latency_ms": s.latency_ms,
        })
    }

    fn ensure_worker(&self) -> Result<mpsc::Sender<WorkerCmd>, String> {
        if !self.is_available() {
            return Err(self.status().last_error.unwrap_or_else(|| "Model or runtime unavailable".to_string()));
        }
        let paths = self.ready.get().expect("successful probe").clone();
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(ref tx) = inner.tx {
            return Ok(tx.clone());
        }
        let (tx, rx) = mpsc::channel::<WorkerCmd>();
        let status_arc = Arc::clone(&self.status);
        let handle = thread::Builder::new()
            .name("xdive-litert-coreai".to_string())
            .spawn(move || {
                fn ensure_loaded<'a>(
                    worker: &'a mut Option<WorkerState>,
                    paths: &LiteRtPaths,
                    st: &Arc<Mutex<LiteRtStatus>>,
                ) -> Result<&'a mut WorkerState, String> {
                    if worker.is_none() {
                        match WorkerState::load(paths) {
                            Ok((w, init_ms)) => {
                                if let Ok(mut s) = st.lock() {
                                    s.loaded = true;
                                    s.init_ms = Some(init_ms);
                                    s.last_error = None;
                                }
                                *worker = Some(w);
                            }
                            Err(err) => {
                                if let Ok(mut s) = st.lock() {
                                    s.loaded = false;
                                    s.last_error = Some(err.clone());
                                }
                                return Err(err);
                            }
                        }
                    }
                    Ok(worker.as_mut().unwrap())
                }

                let mut worker: Option<WorkerState> = None;

                while let Ok(cmd) = rx.recv() {
                    match cmd {
                        WorkerCmd::Warm { reply } => {
                            let res = ensure_loaded(&mut worker, &paths, &status_arc).map(|_| {
                                status_arc
                                    .lock()
                                    .ok()
                                    .and_then(|s| s.init_ms)
                                    .unwrap_or(0.0)
                            });
                            let _ = reply.send(res);
                        }
                        WorkerCmd::Score {
                            prefix,
                            query,
                            targets,
                            reply,
                        } => {
                            let res = ensure_loaded(&mut worker, &paths, &status_arc)
                                .and_then(|w| w.clone_and_score(&prefix, &query, &targets));
                            if let Ok((_, ms)) = res {
                                if let Ok(mut s) = status_arc.lock() {
                                    s.latency_ms = Some(ms);
                                }
                            } else if let Err(ref e) = res {
                                if let Ok(mut s) = status_arc.lock() {
                                    s.last_error = Some(e.clone());
                                }
                            }
                            let _ = reply.send(res);
                        }
                        WorkerCmd::GroundImage {
                            image_path,
                            target,
                            max_output_tokens,
                            timeout,
                            reply,
                        } => {
                            let res = ensure_loaded(&mut worker, &paths, &status_arc).and_then(|w| {
                                let t0 = Instant::now();
                                let mut conv = w.engine.create_conversation(max_output_tokens)?;
                                let (x, y, raw) = conv.ground_image(
                                    &image_path,
                                    &target,
                                    max_output_tokens,
                                    timeout,
                                )?;
                                let ms = t0.elapsed().as_secs_f64() * 1000.0;
                                Ok((x, y, raw, ms))
                            });
                            if let Ok((_, _, _, ms)) = res {
                                if let Ok(mut s) = status_arc.lock() {
                                    s.latency_ms = Some(ms);
                                }
                            } else if let Err(ref e) = res {
                                if let Ok(mut s) = status_arc.lock() {
                                    s.last_error = Some(e.clone());
                                }
                            }
                            let _ = reply.send(res);
                        }
                        WorkerCmd::GenerateText {
                            prompt,
                            max_output_tokens,
                            timeout,
                            reply,
                        } => {
                            let res = ensure_loaded(&mut worker, &paths, &status_arc).and_then(|w| {
                                let t0 = Instant::now();
                                let mut conv = w.engine.create_conversation(max_output_tokens)?;
                                let text =
                                    conv.generate_text(&prompt, max_output_tokens, timeout)?;
                                let ms = t0.elapsed().as_secs_f64() * 1000.0;
                                Ok((text, ms))
                            });
                            if let Ok((_, ms)) = res {
                                if let Ok(mut s) = status_arc.lock() {
                                    s.latency_ms = Some(ms);
                                }
                            } else if let Err(ref e) = res {
                                if let Ok(mut s) = status_arc.lock() {
                                    s.last_error = Some(e.clone());
                                }
                            }
                            let _ = reply.send(res);
                        }
                        WorkerCmd::Shutdown => break,
                    }
                }
                drop(worker);
                if let Ok(mut s) = status_arc.lock() {
                    s.loaded = false;
                }
            })
            .map_err(|e| format!("failed to spawn xdive-litert-coreai thread: {e}"))?;
        inner.tx = Some(tx.clone());
        inner.thread = Some(handle);
        Ok(tx)
    }

    /// Even discovery happens off the startup/settings thread. The same worker
    /// serializes the load with a question that comes in while it is starting.
    pub(crate) fn prepare(self: &Arc<Self>) {
        if self.status().loaded || self.preparing.swap(true, Ordering::AcqRel) { return; }
        let model = Arc::clone(self);
        let started = thread::Builder::new().name("xdive-prepare-voice".into()).spawn(move || {
            if model.is_available() && model.warm().is_err() {
                eprintln!("[voice] background model load failed");
            }
            model.preparing.store(false, Ordering::Release);
        });
        if started.is_err() { self.preparing.store(false, Ordering::Release); }
    }

    /// Explicitly load the engine on the worker thread and return warm-boot duration in ms.
    pub fn warm(&self) -> Result<f64, String> {
        let tx = self.ensure_worker()?;
        let (reply, rx) = mpsc::channel();
        tx.send(WorkerCmd::Warm { reply })
            .map_err(|_| "LiteRT worker thread stopped".to_string())?;
        rx.recv()
            .map_err(|_| "LiteRT worker dropped reply".to_string())?
    }

    /// Fast Apple NPU KV-cache `clone + prefill + score` against a cached base prefix.
    /// Returns `(log_likelihood_scores, latency_ms)`.
    pub fn score_with_prefix(
        &self,
        prefix: &str,
        query: &str,
        targets: &[String],
    ) -> Result<(Vec<f64>, f64), String> {
        let tx = self.ensure_worker()?;
        let (reply, rx) = mpsc::channel();
        tx.send(WorkerCmd::Score {
            prefix: prefix.to_string(),
            query: query.to_string(),
            targets: targets.to_vec(),
            reply,
        })
        .map_err(|_| "LiteRT worker thread stopped".to_string())?;
        rx.recv()
            .map_err(|_| "LiteRT worker dropped reply".to_string())?
    }

    /// Pick the best AX candidate `(element_index, probability)` using NPU text scoring.
    pub fn choose_ax_candidate(
        &self,
        query: &str,
        choices: &[(usize, String)],
    ) -> Result<Option<(usize, f64)>, String> {
        if !self.is_available() || choices.is_empty() {
            return Ok(None);
        }
        let prefix = "Pick the element number matching the user target.\n";
        let list = choices
            .iter()
            .enumerate()
            .map(|(slot, (_, desc))| format!("{slot}. {desc}"))
            .collect::<Vec<_>>()
            .join("\n");
        let q = format!("Target: {query}\nCandidates:\n{list}\nBest: ");
        let targets: Vec<String> = (0..choices.len()).map(|i| i.to_string()).collect();
        let (scores, _ms) = self.score_with_prefix(prefix, &q, &targets)?;
        let Some((slot, prob)) = softmax_best(&scores) else {
            return Ok(None);
        };
        Ok(choices.get(slot).map(|(idx, _)| (*idx, prob)))
    }

    /// Ground a visual target inside `image_path`.
    /// Returns `(x_norm, y_norm, raw_text)` with normalized coordinates in `0.0..=1.0`.
    pub fn ground_image(
        &self,
        image_path: &Path,
        target: &str,
    ) -> Result<(f64, f64, String), String> {
        self.ground_image_with_opts(image_path, target, 40, DEFAULT_STREAM_TIMEOUT)
    }

    pub fn ground_image_with_opts(
        &self,
        image_path: &Path,
        target: &str,
        max_output_tokens: i32,
        timeout: Duration,
    ) -> Result<(f64, f64, String), String> {
        let tx = self.ensure_worker()?;
        let (reply, rx) = mpsc::channel();
        tx.send(WorkerCmd::GroundImage {
            image_path: image_path.to_path_buf(),
            target: target.to_string(),
            max_output_tokens,
            timeout,
            reply,
        })
        .map_err(|_| "LiteRT worker thread stopped".to_string())?;
        let (x, y, raw, _ms) = rx
            .recv()
            .map_err(|_| "LiteRT worker dropped reply".to_string())??;
        Ok((x, y, raw))
    }

    /// Generate text via a fresh CoreAI conversation and wait for stream completion.
    pub fn generate_text(&self, prompt: &str, max_output_tokens: i32) -> Result<String, String> {
        self.generate_with_progress(prompt, max_output_tokens, || {})
    }

    pub(crate) fn generate_with_progress(&self, prompt: &str, max_output_tokens: i32, waiting: impl FnOnce()) -> Result<String, String> {
        let tx = self.ensure_worker()?;
        let (reply, rx) = mpsc::channel();
        tx.send(WorkerCmd::GenerateText {
            prompt: prompt.to_string(),
            max_output_tokens,
            timeout: DEFAULT_STREAM_TIMEOUT,
            reply,
        })
        .map_err(|_| "LiteRT worker thread stopped".to_string())?;
        wait_for_text(rx, Duration::from_millis(700), || {
            if !self.status().loaded { waiting(); }
        })
    }
}

fn wait_for_text(rx: mpsc::Receiver<Result<(String, f64), String>>, after: Duration, waiting: impl FnOnce()) -> Result<String, String> {
    let result = match rx.recv_timeout(after) {
        Err(mpsc::RecvTimeoutError::Timeout) => {
            waiting();
            rx.recv_timeout(Duration::from_secs(100))
        }
        other => other,
    };
    result.map_err(|why| format!("Voice worker: {why}"))?.map(|(text, _)| text)
}

#[test]
fn a_slow_start_gets_one_update_then_the_original_answer() {
    let (tx, rx) = mpsc::channel();
    let answer = wait_for_text(rx, Duration::ZERO, || tx.send(Ok(("Ready".into(), 1.0))).unwrap());
    assert_eq!(answer.as_deref(), Ok("Ready"));
    let (tx, rx) = mpsc::channel();
    tx.send(Ok(("Already awake".into(), 1.0))).unwrap();
    assert!(wait_for_text(rx, Duration::ZERO, || panic!("already answered")).is_ok());
}

impl Drop for LiteRtHandle {
    fn drop(&mut self) {
        let (tx, handle) = {
            let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            (inner.tx.take(), inner.thread.take())
        };
        if let Some(tx) = tx {
            let _ = tx.send(WorkerCmd::Shutdown);
        }
        if let Some(handle) = handle {
            let _ = handle.join();
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_yx_norm1000_converts_to_normalized_xy() {
        assert_eq!(parse_yx_norm1000_to_xy("[250, 750]"), Some((0.75, 0.25)));
        assert_eq!(
            parse_yx_norm1000_to_xy("Point: [ 512 , 128 ]."),
            Some((0.128, 0.512))
        );
        assert_eq!(parse_yx_norm1000_to_xy("[0, 1000]"), Some((1.0, 0.0)));
        assert_eq!(parse_yx_norm1000_to_xy("[1001, 500]"), None);
        assert_eq!(parse_yx_norm1000_to_xy("no brackets here"), None);
        assert_eq!(parse_yx_norm1000_to_xy("[abc, def]"), None);
    }

    #[test]
    fn norm_xy_to_pixels_clamps_within_frame() {
        assert_eq!(norm_xy_to_pixels(0.5, 0.25, 1000, 800), (500, 200));
        assert_eq!(norm_xy_to_pixels(1.0, 1.0, 1000, 800), (999, 799));
        assert_eq!(norm_xy_to_pixels(-0.1, 1.5, 1000, 800), (0, 799));
    }

    #[test]
    fn text_from_stream_chunk_handles_json_and_plain() {
        assert_eq!(text_from_stream_chunk("[120, 340]"), "[120, 340]");
        assert_eq!(
            text_from_stream_chunk(r#"{"content":"[120, 340]","role":"model"}"#),
            "[120, 340]"
        );
        assert_eq!(
            text_from_stream_chunk(
                r#"{"content":[{"type":"text","text":"[12"},{"type":"text","text":"0, 340]"}]}"#
            ),
            "[120, 340]"
        );
    }

    #[test]
    fn softmax_best_returns_winner_and_probability() {
        let (idx, p) = softmax_best(&[-2.0, -0.1, -5.0]).unwrap();
        assert_eq!(idx, 1);
        assert!(p > 0.85 && p < 1.0);
        assert!(softmax_best(&[]).is_none());
    }

    #[test]
    fn a_failed_probe_can_recover_without_restarting_or_polling() {
        let handle = LiteRtHandle::unavailable();
        let at = Instant::now();
        assert!(!handle.probe_at(at, || Ok(None)));
        assert!(!handle.probe_at(at + Duration::from_secs(2), || panic!("too soon")));
        assert!(!handle.probe_at(at + Duration::from_secs(5), || Err("load failed".into())));
        assert!(handle.probe_at(at + Duration::from_secs(10), || Ok(Some(LiteRtPaths::new("a".into(), "b".into(), "c".into())))));
        assert_eq!(handle.paths().unwrap().model_path, PathBuf::from("c"));
        assert!(handle.is_available() && handle.status().last_error.is_none());
    }

    #[test]
    fn missing_dylib_fails_gracefully() {
        let fake = LiteRtPaths::new(
            PathBuf::from("/nonexistent/liblitert-lm.dylib"),
            PathBuf::from("/nonexistent"),
            PathBuf::from("/nonexistent/model.litertlm"),
        );
        let handle = LiteRtHandle::from_paths(Some(fake));
        let err = handle.warm().unwrap_err();
        assert!(err.contains("dlopen failed") || err.contains("only supported"));
        let st = handle.status();
        assert!(!st.loaded);
        assert!(st.last_error.is_some());
        // The files being there isn't enough: a signed app may not load every library.
        assert!(!handle.is_available());
        assert_eq!(handle.status_json()["available"], json!(false));

        let off = LiteRtHandle::unavailable();
        assert!(!off.is_available());
        let sj = off.status_json();
        assert_eq!(sj["available"], json!(false));
        assert_eq!(sj["loaded"], json!(false));
        assert!(off.warm().is_err());
        assert_eq!(off.choose_ax_candidate("Save", &[(0, "Save".into())]).unwrap(), None);
    }

    #[test]
    fn ground_message_json_has_expected_schema() {
        let raw = build_ground_message_json(Path::new("/tmp/shot.png"), "Try again button");
        let val: Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(val["role"], "user");
        assert_eq!(val["content"][0]["type"], "image");
        assert_eq!(val["content"][0]["path"], "/tmp/shot.png");
        assert_eq!(val["content"][1]["type"], "text");
        assert_eq!(val["content"][1]["text"], "Point to the Try again button.");
    }

    #[test]
    fn source_has_no_hardcoded_user_home_paths() {
        let src = include_str!("litert_coreai.rs");
        // Build needle dynamically so this test doesn't match itself.
        let needle = format!("{}{}", "/Us", "ers/");
        assert!(!src.contains(&needle), "found hardcoded home path in litert_coreai.rs");
    }

    /// Live hardware test against real `liblitert-lm.dylib` + `gemma-4-E2B-skyfall_coreai_4k.litertlm`.
    /// Run explicitly with:
    /// `cargo test --package xdive-daemon --lib litert_coreai::tests::live_coreai_npu_bench -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn live_coreai_npu_bench() {
        let paths = LiteRtPaths::discover()
            .expect("LiteRT CoreAI dylib/model not found (check ~/.xdive/runtime/lib and ~/.xdive/models)");
        let handle = LiteRtHandle::from_paths(Some(paths));
        let init_ms = handle.warm().expect("warm load failed");
        println!("RUST_ENGINE_INIT_MS={init_ms:.1}");

        let targets = vec![
            "click".to_string(),
            "type".to_string(),
            "press".to_string(),
            "scroll".to_string(),
            "open".to_string(),
            "answer".to_string(),
        ];
        let queries = [
            "Request: click the Settings button\nAction: ",
            "Request: type hello world\nAction: ",
            "Request: scroll down the page\nAction: ",
            "Request: open Safari\nAction: ",
        ];
        let mut latencies = Vec::new();
        for (i, q) in queries.iter().enumerate() {
            let (scores, ms) = handle
                .score_with_prefix(DEFAULT_ACTION_ROUTE_PREFIX, q, &targets)
                .expect("NPU clone+score failed");
            let (best_i, prob) = softmax_best(&scores).expect("empty scores");
            println!(
                "RUST_NPU_CLONE_SCORE_{}_MS={ms:.1} BEST={} PROB={prob:.3} RAW={:.3}",
                i + 1,
                targets[best_i],
                scores[best_i]
            );
            latencies.push(ms);
        }
        let steady_avg: f64 = latencies.iter().skip(1).sum::<f64>() / (latencies.len() - 1) as f64;
        println!("RUST_NPU_STEADY_AVG_MS={steady_avg:.1}");

        // Optional GPU vision grounding test when XDIVE_LITERT_TEST_IMAGE is set.
        if let Ok(img) = std::env::var("XDIVE_LITERT_TEST_IMAGE") {
            let target = std::env::var("XDIVE_LITERT_TEST_TARGET")
                .unwrap_or_else(|_| "Try again button".to_string());
            let t0 = Instant::now();
            let (x_norm, y_norm, raw) = handle
                .ground_image(Path::new(&img), &target)
                .expect("GPU vision grounding failed");
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            println!("RUST_VISION_GROUND_MS={ms:.1} X={x_norm:.3} Y={y_norm:.3} RAW={raw:?}");
            assert!((0.0..=1.0).contains(&x_norm));
            assert!((0.0..=1.0).contains(&y_norm));
        }

        let sj = handle.status_json();
        println!("RUST_STATUS_JSON={sj}");
        assert_eq!(sj["available"], json!(true));
        assert_eq!(sj["loaded"], json!(true));
    }
}
