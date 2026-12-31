//! Unified Acoustic / Sound Gesture Manager for `xdive-service`.
//!
//! Zero separate silo, zero closed enums:
//! - Loads canonical open-DATA built-in templates from `tools/capture-and-play-live-audio/read-data/sound-gestures.json`
//!   (relative/bundle-resolved lookup + compile-time `include_str!` fallback — zero hardcoded copies,
//!   zero HOME path leaks).
//! - Loads & persists custom 3-take user-recorded templates from `~/.xdive/sound-gestures.json`.
//! - Drives the sub-1ms pure-Rust `liblive_audio_dsp.dylib` C-ABI stateful detector & 3-take
//!   template builder (with a pure-Rust fallback if the dylib is not yet built in a test env).
//! - Resolves matched sound templates against existing `ProfileTriggers` (`~/.xdive/profile-triggers.json`)
//!   first, falling back to canonical `sound-gestures.json` default bindings.
//! - Dispatches matched open-DATA sound-gesture operations cleanly against `ServiceState` with zero
//!   closed enums and zero silent drops.

use crate::state::ServiceState;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub const DEFAULT_REQUIRED_TAKES: usize = 3;
pub const SOUND_GESTURE_SAMPLE_RATE: u32 = 16_000;

/// Relative path to the single canonical built-in sound-gesture template catalog.
pub const CANONICAL_SOUND_GESTURES_REL_PATH: &str =
    "tools/capture-and-play-live-audio/read-data/sound-gestures.json";

/// Compile-time fallback of the canonical `sound-gestures.json` DATA file
/// (used when the on-disk file is absent, e.g. isolated test dirs or stripped bundles).
pub const EMBEDDED_SOUND_GESTURES_JSON: &str =
    include_str!("../../../tools/capture-and-play-live-audio/read-data/sound-gestures.json");

/// Relative path to the single canonical open-DATA gesture template pool catalog.
pub const CANONICAL_GESTURE_POOL_REL_PATH: &str =
    "tools/share-cursors-between-people-and-computers/read-data/gesture-template-pool.json";

/// Compile-time fallback of the canonical `gesture-template-pool.json` DATA file.
pub const EMBEDDED_GESTURE_POOL_JSON: &str =
    include_str!("../../../tools/share-cursors-between-people-and-computers/read-data/gesture-template-pool.json");

/// Open-DATA sound gesture template (unified for built-ins and 3-take custom recordings).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SoundGestureTemplate {
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default = "default_kind")]
    pub kind: String,
    #[serde(default)]
    pub action: String,
    #[serde(default)]
    pub description: String,
    #[serde(default = "default_modality")]
    pub modality: String,
    #[serde(default = "default_pulse_count")]
    pub pulse_count: u8,
    #[serde(default)]
    pub min_gap_ms: u32,
    #[serde(default)]
    pub max_gap_ms: u32,
    #[serde(default = "default_min_centroid")]
    pub min_centroid_hz: f32,
    #[serde(default = "default_max_centroid")]
    pub max_centroid_hz: f32,
    #[serde(default = "default_min_crest")]
    pub min_crest: f32,
    #[serde(default)]
    pub min_duration_ms: u32,
    #[serde(default)]
    pub min_tonality: f32,
    #[serde(default)]
    pub max_tonality: f32,
    #[serde(default)]
    pub min_pitch_delta_hz: f32,
    #[serde(default)]
    pub min_zcr: f32,
    #[serde(default)]
    pub mel_embedding: [f32; 12],
    #[serde(default)]
    pub has_mel_embedding: bool,
    #[serde(default = "default_min_mel_cosine")]
    pub min_mel_cosine: f32,
    #[serde(default = "default_cooldown_ms")]
    pub cooldown_ms: u32,
    #[serde(default)]
    pub self_consistency: Option<f32>,
    #[serde(default)]
    pub take_count: Option<usize>,
}

fn default_kind() -> String {
    "builtin".to_string()
}
fn default_modality() -> String {
    "sound".to_string()
}
fn default_pulse_count() -> u8 {
    1
}
fn default_min_centroid() -> f32 {
    150.0
}
fn default_max_centroid() -> f32 {
    7500.0
}
fn default_min_crest() -> f32 {
    3.0
}
fn default_min_mel_cosine() -> f32 {
    0.80
}
fn default_cooldown_ms() -> u32 {
    500
}

/// Open-DATA match specification inside `~/.xdive/triggers.json`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TriggerMatch {
    pub value: String,
    #[serde(default = "default_match_mode")]
    pub mode: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub locale: Option<String>,
}

fn default_match_mode() -> String {
    "exact".to_string()
}

/// One open-DATA operation call executed when a user trigger fires.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TriggerOpCall {
    pub op: String,
    #[serde(default)]
    pub args: Value,
}

/// Canonical open-DATA user trigger row stored in `~/.xdive/triggers.json` (empty by default).
/// Zero closed modality enums, zero hardcoded English phrase lists.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct UserTrigger {
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    pub modality: String,
    #[serde(rename = "match")]
    pub matcher: TriggerMatch,
    #[serde(default)]
    pub operations: Vec<TriggerOpCall>,
    #[serde(default)]
    pub require_speaker_match: bool,
    #[serde(default = "default_true")]
    pub custom: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TriggersFile {
    #[serde(default = "default_triggers_schema_version")]
    pub schema_version: u32,
    #[serde(default)]
    pub triggers: Vec<UserTrigger>,
}

fn default_triggers_schema_version() -> u32 {
    1
}

/// Canonical user triggers path (`<xdive_dir>/triggers.json`).
pub fn triggers_path(xdive_dir: &Path) -> PathBuf {
    xdive_dir.join("triggers.json")
}

/// Mirror of legacy `ProfileTriggers` binding row (`~/.xdive/profile-triggers.json`), kept for
/// lossless deserialization and one-time migration into `~/.xdive/triggers.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProfileTriggerBinding {
    pub id: String,
    #[serde(default)]
    pub label: String,
    pub modality: String,
    pub match_key: String,
    pub operation: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub custom: bool,
}

impl From<ProfileTriggerBinding> for UserTrigger {
    fn from(b: ProfileTriggerBinding) -> Self {
        let is_voice = b.modality.trim().eq_ignore_ascii_case("voice_phrase");
        let mode = match b.modality.trim().to_ascii_lowercase().as_str() {
            "sound" => "template_id",
            "hand_gesture" | "eye_gesture" | "hotkey" => "event_key",
            _ => "exact",
        };
        let ops = if b.operation.trim().is_empty() {
            Vec::new()
        } else {
            vec![TriggerOpCall {
                op: b.operation.trim().to_string(),
                args: json!({}),
            }]
        };
        Self {
            id: b.id,
            label: b.label,
            enabled: b.enabled,
            modality: b.modality,
            matcher: TriggerMatch {
                value: b.match_key,
                mode: mode.to_string(),
                locale: None,
            },
            operations: ops,
            require_speaker_match: is_voice,
            custom: b.custom,
        }
    }
}

impl From<&UserTrigger> for ProfileTriggerBinding {
    fn from(t: &UserTrigger) -> Self {
        Self {
            id: t.id.clone(),
            label: t.label.clone(),
            modality: t.modality.clone(),
            match_key: t.matcher.value.clone(),
            operation: t.operations.first().map(|o| o.op.clone()).unwrap_or_default(),
            enabled: t.enabled,
            custom: t.custom,
        }
    }
}

fn default_true() -> bool {
    true
}

/// Emitted event when an acoustic gesture matches on a live PCM16 audio frame.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SoundGestureEvent {
    pub modality: String,
    pub match_key: String,
    pub template_id: String,
    pub label: String,
    pub kind: String,
    pub operation: String,
    pub confidence: f32,
    pub latency_us: u32,
    pub pulses: u8,
    pub centroid_hz: f32,
    pub crest: f32,
    pub mel_cosine: f32,
    pub timestamp_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
struct CustomTemplatesFile {
    #[serde(default = "default_custom_schema")]
    schema: String,
    #[serde(default)]
    templates: Vec<SoundGestureTemplate>,
}

fn default_custom_schema() -> String {
    "trillion.sound-gestures.v1".to_string()
}

// ------------------------------------------------------------------ Dynamic FFI to liblive_audio_dsp.dylib

extern "C" {
    fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlclose(handle: *mut c_void) -> c_int;
}

const RTLD_NOW: c_int = 0x2;

type FnDetectorNew = unsafe extern "C" fn(*const c_char) -> *mut c_void;
type FnDetectorFree = unsafe extern "C" fn(*mut c_void);
type FnDetectorPushFrameJson =
    unsafe extern "C" fn(*mut c_void, *const i16, usize, u32, u64, bool) -> *mut c_char;
type FnBuildTemplateJson = unsafe extern "C" fn(
    *const c_char,
    *const c_char,
    *const *const i16,
    *const usize,
    usize,
    u32,
) -> *mut c_char;
type FnClassifySoundGestureJson =
    unsafe extern "C" fn(*const i16, usize, u32, bool, *const c_char) -> *mut c_char;
type FnFreeString = unsafe extern "C" fn(*mut c_char);

struct LiveAudioDspLib {
    handle: *mut c_void,
    path: PathBuf,
    detector_new: FnDetectorNew,
    detector_free: FnDetectorFree,
    detector_push_frame_json: FnDetectorPushFrameJson,
    build_template_json: FnBuildTemplateJson,
    classify_sound_gesture_json: Option<FnClassifySoundGestureJson>,
    free_string: FnFreeString,
}

// Safety: dlopen handle & function pointers are thread-safe to share behind our Mutex.
unsafe impl Send for LiveAudioDspLib {}
unsafe impl Sync for LiveAudioDspLib {}

impl Drop for LiveAudioDspLib {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                dlclose(self.handle);
            }
        }
    }
}

impl LiveAudioDspLib {
    fn load() -> Option<Self> {
        for cand in candidate_dylib_paths() {
            if !cand.exists() {
                continue;
            }
            let Ok(cpath) = CString::new(cand.to_string_lossy().as_bytes()) else {
                continue;
            };
            unsafe {
                let handle = dlopen(cpath.as_ptr(), RTLD_NOW);
                if handle.is_null() {
                    continue;
                }
                let sym = |name: &str| -> Option<*mut c_void> {
                    let cn = CString::new(name).ok()?;
                    let p = dlsym(handle, cn.as_ptr());
                    if p.is_null() {
                        None
                    } else {
                        Some(p)
                    }
                };
                let (Some(dn), Some(df), Some(dp), Some(bt), Some(fs_fn)) = (
                    sym("live_audio_dsp_detector_new"),
                    sym("live_audio_dsp_detector_free"),
                    sym("live_audio_dsp_detector_push_frame_json"),
                    sym("live_audio_dsp_build_sound_template_json"),
                    sym("live_audio_dsp_free_string"),
                ) else {
                    dlclose(handle);
                    continue;
                };
                let classify_sym = sym("live_audio_dsp_classify_sound_gesture_json").map(|p| {
                    std::mem::transmute::<*mut c_void, FnClassifySoundGestureJson>(p)
                });
                return Some(Self {
                    handle,
                    path: cand,
                    detector_new: std::mem::transmute::<*mut c_void, FnDetectorNew>(dn),
                    detector_free: std::mem::transmute::<*mut c_void, FnDetectorFree>(df),
                    detector_push_frame_json: std::mem::transmute::<
                        *mut c_void,
                        FnDetectorPushFrameJson,
                    >(dp),
                    build_template_json: std::mem::transmute::<*mut c_void, FnBuildTemplateJson>(bt),
                    classify_sound_gesture_json: classify_sym,
                    free_string: std::mem::transmute::<*mut c_void, FnFreeString>(fs_fn),
                });
            }
        }
        None
    }

    fn take_cstring(&self, ptr: *mut c_char) -> Option<String> {
        if ptr.is_null() {
            return None;
        }
        unsafe {
            let s = CStr::from_ptr(ptr).to_string_lossy().into_owned();
            (self.free_string)(ptr);
            Some(s)
        }
    }
}

struct NativeDetectorPtr(*mut c_void);
unsafe impl Send for NativeDetectorPtr {}

struct RecordingSession {
    recording_id: String,
    id: String,
    label: String,
    operation: String,
    sample_rate: u32,
    required_takes: usize,
    capture_live: bool,
    takes: Vec<Vec<i16>>,
    live_buf: Vec<i16>,
    live_active: bool,
    live_quiet_frames: u32,
}

struct Inner {
    default_gestures_path: PathBuf,
    custom_templates_path: PathBuf,
    profile_triggers_path: PathBuf,
    packs_dir: PathBuf,
    user_pool_path: PathBuf,
    templates: Vec<SoundGestureTemplate>,
    default_actions: HashMap<String, String>,
    dylib: Option<LiveAudioDspLib>,
    detector: Option<NativeDetectorPtr>,
    recording: Option<RecordingSession>,
    next_rec_seq: u64,
}

impl Drop for Inner {
    fn drop(&mut self) {
        if let (Some(lib), Some(det)) = (&self.dylib, self.detector.take()) {
            if !det.0.is_null() {
                unsafe {
                    (lib.detector_free)(det.0);
                }
            }
        }
    }
}

/// Thread-safe unified acoustic / sound gesture manager owned by `ServiceState`.
pub struct SoundGestureManager {
    inner: Mutex<Inner>,
    /// What the next piece of sound is, in a test on a computer without the library that knows a clap.
    #[cfg(test)]
    pub(crate) made_up: Mutex<Option<SoundGestureEvent>>,
}

impl SoundGestureManager {
    pub fn in_dir(xdive_dir: &Path) -> Self {
        let default_gestures = resolve_default_gestures_path();
        let custom_path = xdive_dir.join("sound-gestures.json");
        let tpath = triggers_path(xdive_dir);
        migrate_profile_triggers_if_needed(&tpath);
        Self::with_paths(default_gestures, custom_path, tpath)
    }

    pub fn with_paths(
        default_gestures_path: PathBuf,
        custom_templates_path: PathBuf,
        profile_triggers_path: PathBuf,
    ) -> Self {
        let dylib = LiveAudioDspLib::load();
        let xdive_dir = custom_templates_path
            .parent()
            .map(Path::to_path_buf)
            .unwrap_or_else(|| PathBuf::from("."));
        let mut inner = Inner {
            default_gestures_path,
            custom_templates_path,
            profile_triggers_path,
            packs_dir: xdive_dir.join("gesture-packs"),
            user_pool_path: xdive_dir.join("gesture-pool.json"),
            templates: Vec::new(),
            default_actions: HashMap::new(),
            dylib,
            detector: None,
            recording: None,
            next_rec_seq: 1,
        };
        reload_locked(&mut inner);
        Self {
            inner: Mutex::new(inner),
            #[cfg(test)]
            made_up: Mutex::default(),
        }
    }

    pub fn using_native_dsp_dylib(&self) -> bool {
        self.inner
            .lock()
            .map(|g| g.dylib.is_some())
            .unwrap_or(false)
    }

    pub fn reload(&self) {
        if let Ok(mut g) = self.inner.lock() {
            reload_locked(&mut g);
        }
    }

    /// Unified socket / HTTP op dispatcher for Wave 3 integration (`socket.rs`).
    pub fn handle_op(&self, op: &str, req: &Map<String, Value>) -> Result<Value, String> {
        match op {
            "sound_gesture_list" => Ok(self.sound_gesture_list()),
            "sound_gesture_record_start" => self.sound_gesture_record_start(req),
            "sound_gesture_record_sample" => self.sound_gesture_record_sample(req),
            "sound_gesture_record_save" => self.sound_gesture_record_save(req),
            "sound_gesture_delete" => self.sound_gesture_delete(req),
            "sound_gesture_practice_match" => self.sound_gesture_practice_match(req),
            "gesture_pool_list" => Ok(self.gesture_pool_list()),
            "gesture_pool_install_pack" => self.gesture_pool_install_pack(req),
            other => Err(format!("unknown sound gesture op: {other}")),
        }
    }

    /// `op: "gesture_pool_list"` — returns the merged open-DATA gesture template pool across all
    /// modalities (canonical built-in packs + drop-in `~/.xdive/gesture-packs/*.json` +
    /// `~/.xdive/gesture-pool.json` + user-recorded custom sounds in `~/.xdive/sound-gestures.json`).
    pub fn gesture_pool_list(&self) -> Value {
        let g = self.inner.lock().expect("sound_gestures lock");
        let (packs, templates) = load_merged_gesture_pool(&g);
        let active_triggers = read_profile_triggers(&g.profile_triggers_path);
        json!({
            "ok": true,
            "schema": "trillion.gesture-pool.v1",
            "packs": packs,
            "templates": templates,
            "pack_count": packs.len(),
            "template_count": templates.len(),
            "active_bindings_count": active_triggers.iter().filter(|b| b.enabled).count(),
            "packs_dir": g.packs_dir.to_string_lossy().to_string(),
        })
    }

    /// `op: "gesture_pool_install_pack"` — validates and atomically installs an open-DATA gesture
    /// template pack into `~/.xdive/gesture-packs/<pack_id>.json`, then hot-reloads any inline
    /// acoustic specs into `liblive_audio_dsp` immediately with zero restart.
    pub fn gesture_pool_install_pack(&self, req: &Map<String, Value>) -> Result<Value, String> {
        let raw_pack_id = req
            .get("pack_id")
            .or_else(|| req.get("id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "gesture_pool_install_pack requires `pack_id`".to_string())?;
        let pack_id = slugify_id(raw_pack_id);
        if pack_id.is_empty() {
            return Err("invalid pack_id".to_string());
        }
        let title = req
            .get("title")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&pack_id)
            .to_string();
        let summary = req
            .get("summary")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        let origin = req
            .get("origin")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("community")
            .to_string();
        let raw_templates = req
            .get("templates")
            .and_then(|v| v.as_array())
            .filter(|arr| !arr.is_empty())
            .ok_or_else(|| "gesture_pool_install_pack requires non-empty `templates` array".to_string())?;

        let mut normalized_templates: Vec<Value> = Vec::with_capacity(raw_templates.len());
        for entry in raw_templates {
            let Some(obj) = entry.as_object() else {
                return Err("each template in pack must be a JSON object".to_string());
            };
            let tid = obj
                .get("id")
                .and_then(|v| v.as_str())
                .map(slugify_id)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "each template requires a non-empty `id`".to_string())?;
            let modality = obj
                .get("modality")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| format!("template `{tid}` requires a non-empty `modality`"))?;

            let mut cleaned = obj.clone();
            cleaned.insert("id".to_string(), Value::String(tid.clone()));
            cleaned.insert("modality".to_string(), Value::String(modality.to_string()));
            cleaned
                .entry("title".to_string())
                .or_insert_with(|| Value::String(tid.replace('_', " ")));
            cleaned
                .entry("pack_id".to_string())
                .or_insert_with(|| Value::String(pack_id.clone()));
            cleaned
                .entry("origin".to_string())
                .or_insert_with(|| Value::String(origin.clone()));
            cleaned
                .entry("recommended_reps".to_string())
                .or_insert_with(|| json!(2));
            // Safety law: impulsive built-in snaps can never be escalated to approve risky actions.
            if matches!(tid.as_str(), "single_snap" | "double_snap" | "triple_snap" | "tongue_click") {
                cleaned.insert("can_approve".to_string(), Value::Bool(false));
            }
            normalized_templates.push(Value::Object(cleaned));
        }

        let pack_doc = json!({
            "schema": "trillion.gesture-pool.v1",
            "packs": [
                {
                    "id": pack_id,
                    "title": title,
                    "summary": summary,
                    "origin": origin,
                }
            ],
            "templates": normalized_templates,
        });

        let mut g = self.inner.lock().expect("sound_gestures lock");
        fs::create_dir_all(&g.packs_dir)
            .map_err(|e| format!("create gesture-packs dir failed: {e}"))?;
        let dest = g.packs_dir.join(format!("{pack_id}.json"));
        let tmp = dest.with_extension("json.tmp");
        let encoded = serde_json::to_string_pretty(&pack_doc)
            .map_err(|e| format!("encode pack json failed: {e}"))?;
        fs::write(&tmp, encoded).map_err(|e| format!("write pack tmp failed: {e}"))?;
        fs::rename(&tmp, &dest).map_err(|e| format!("rename pack json failed: {e}"))?;

        reload_locked(&mut g);

        Ok(json!({
            "ok": true,
            "pack_id": pack_id,
            "title": title,
            "template_count": normalized_templates.len(),
            "saved_path": dest.to_string_lossy().to_string(),
        }))
    }

    /// `op: "sound_gesture_practice_match"` — safely evaluates a recorded PCM16 burst against
    /// loaded acoustic templates during interactive walkthrough practice WITHOUT firing any real
    /// operation or approving any pending confirmation.
    pub fn sound_gesture_practice_match(&self, req: &Map<String, Value>) -> Result<Value, String> {
        let samples = extract_pcm16_from_req(req)?;
        if samples.len() < 160 {
            return Err("practice sample too short (need at least 10 ms of PCM16 audio)".to_string());
        }
        let sample_rate = req
            .get("sample_rate")
            .and_then(|v| v.as_u64())
            .map(|r| r as u32)
            .filter(|&r| (8_000..=96_000).contains(&r))
            .unwrap_or(SOUND_GESTURE_SAMPLE_RATE);
        let target_id = req
            .get("target_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        let g = self.inner.lock().expect("sound_gestures lock");
        let try_classify = |candidates: &[SoundGestureTemplate]| -> Option<Value> {
            if candidates.is_empty() {
                return None;
            }
            if let Some(ref lib) = g.dylib {
                if let Some(classify_fn) = lib.classify_sound_gesture_json {
                    if let Ok(json_str) = serde_json::to_string(candidates) {
                        if let Ok(c_json) = CString::new(json_str) {
                            let ptr = unsafe {
                                classify_fn(
                                    samples.as_ptr(),
                                    samples.len(),
                                    sample_rate,
                                    false,
                                    c_json.as_ptr(),
                                )
                            };
                            if let Some(raw) = lib.take_cstring(ptr) {
                                if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                                    if v.get("matched").and_then(|m| m.as_bool()) == Some(true) {
                                        return Some(v);
                                    }
                                }
                            }
                        }
                    }
                }
            }
            None
        };

        // First test the exact requested target template (including opt-in pool templates
        // whose `acoustic_spec` lives in `gesture-template-pool.json`), then fall back to all
        // active templates so we can report what was actually heard.
        let matched_val = if let Some(ref tid) = target_id {
            let mut targeted: Vec<SoundGestureTemplate> = g
                .templates
                .iter()
                .filter(|t| t.id.eq_ignore_ascii_case(tid))
                .cloned()
                .collect();
            if targeted.is_empty() {
                let (_, pool_templates) = load_merged_gesture_pool(&g);
                for item in pool_templates {
                    if item.get("id").and_then(|v| v.as_str()).map(|s| s.eq_ignore_ascii_case(tid)).unwrap_or(false) {
                        if let Some(spec) = item.get("acoustic_spec").and_then(|v| v.as_object()) {
                            let mut merged = spec.clone();
                            merged.insert("id".to_string(), Value::String(tid.clone()));
                            if let Some(title) = item.get("title").and_then(|v| v.as_str()) {
                                merged.entry("label".to_string()).or_insert_with(|| Value::String(title.to_string()));
                            }
                            if let Ok(t) = serde_json::from_value::<SoundGestureTemplate>(Value::Object(merged)) {
                                targeted.push(t);
                            }
                        }
                    }
                }
            }
            try_classify(&targeted).or_else(|| try_classify(&g.templates))
        } else {
            try_classify(&g.templates)
        };

        let (rms, crest) = quick_rms_crest(&samples);
        if let Some(v) = matched_val {
            let matched_id = v
                .get("template_id")
                .and_then(|x| x.as_str())
                .unwrap_or("")
                .to_string();
            let matched_target = target_id
                .as_ref()
                .map(|t| t.eq_ignore_ascii_case(&matched_id))
                .unwrap_or(true);
            return Ok(json!({
                "ok": true,
                "matched": true,
                "matched_target": matched_target,
                "template_id": matched_id,
                "label": v.get("label").and_then(|x| x.as_str()).unwrap_or(&matched_id),
                "confidence": v.get("confidence").and_then(|x| x.as_f64()).unwrap_or(0.0),
                "latency_us": v.get("latency_us").and_then(|x| x.as_u64()).unwrap_or(0),
                "pulses": v.get("pulses").and_then(|x| x.as_u64()).unwrap_or(0),
                "centroid_hz": v.get("centroid_hz").and_then(|x| x.as_f64()).unwrap_or(0.0),
                "rms": (rms * 10000.0).round() / 10000.0,
                "crest": (crest * 100.0).round() / 100.0,
            }));
        }

        Ok(json!({
            "ok": true,
            "matched": false,
            "matched_target": false,
            "template_id": Value::Null,
            "label": Value::Null,
            "confidence": 0.0,
            "rms": (rms * 10000.0).round() / 10000.0,
            "crest": (crest * 100.0).round() / 100.0,
        }))
    }

    /// `op: "sound_gesture_list"` — returns all built-in + custom templates & active recording state.
    pub fn sound_gesture_list(&self) -> Value {
        let g = self.inner.lock().expect("sound_gestures lock");
        let builtin_count = g.templates.iter().filter(|t| t.kind == "builtin").count();
        let custom_count = g.templates.len().saturating_sub(builtin_count);
        let active_recording = g.recording.as_ref().map(|r| {
            json!({
                "recording_id": r.recording_id,
                "id": r.id,
                "label": r.label,
                "operation": r.operation,
                "takes_recorded": r.takes.len(),
                "required_takes": r.required_takes,
                "capture_live": r.capture_live,
                "ready_to_save": r.takes.len() >= r.required_takes,
            })
        });
        json!({
            "ok": true,
            "templates": g.templates,
            "builtin_count": builtin_count,
            "custom_count": custom_count,
            "dylib_loaded": g.dylib.is_some(),
            "dylib_path": g.dylib.as_ref().map(|l| l.path.to_string_lossy().to_string()),
            "custom_path": g.custom_templates_path.to_string_lossy().to_string(),
            "active_recording": active_recording,
        })
    }

    /// `op: "sound_gesture_record_start"` — begins a 3-take custom sound gesture recording session.
    pub fn sound_gesture_record_start(&self, req: &Map<String, Value>) -> Result<Value, String> {
        let mut g = self.inner.lock().expect("sound_gestures lock");
        let raw_label = req
            .get("label")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        let raw_id = req
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        let id = if !raw_id.is_empty() {
            slugify_id(&raw_id)
        } else if !raw_label.is_empty() {
            slugify_id(&raw_label)
        } else {
            format!("custom_sound_{}", g.next_rec_seq)
        };
        if id.is_empty() {
            return Err("invalid sound gesture id".to_string());
        }
        let label = if raw_label.is_empty() {
            id.replace('_', " ")
        } else {
            raw_label
        };
        let operation = req
            .get("operation")
            .or_else(|| req.get("action"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        let required_takes = req
            .get("required_takes")
            .and_then(|v| v.as_u64())
            .map(|n| (n as usize).clamp(1, 5))
            .unwrap_or(DEFAULT_REQUIRED_TAKES);
        let sample_rate = req
            .get("sample_rate")
            .and_then(|v| v.as_u64())
            .map(|r| r as u32)
            .filter(|&r| r >= 8_000 && r <= 96_000)
            .unwrap_or(SOUND_GESTURE_SAMPLE_RATE);
        let capture_live = req
            .get("capture_live")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let rec_id = format!("rec_{}_{}", id, g.next_rec_seq);
        g.next_rec_seq += 1;

        g.recording = Some(RecordingSession {
            recording_id: rec_id.clone(),
            id: id.clone(),
            label: label.clone(),
            operation: operation.clone(),
            sample_rate,
            required_takes,
            capture_live,
            takes: Vec::with_capacity(required_takes),
            live_buf: Vec::new(),
            live_active: false,
            live_quiet_frames: 0,
        });

        Ok(json!({
            "ok": true,
            "recording_id": rec_id,
            "id": id,
            "label": label,
            "operation": operation,
            "sample_rate": sample_rate,
            "takes_recorded": 0,
            "required_takes": required_takes,
            "capture_live": capture_live,
            "ready_to_save": false,
        }))
    }

    /// `op: "sound_gesture_record_sample"` — appends one recorded PCM16 take (base64 `pcm16_b64`
    /// or `pcm16` i16 array) to the active recording session.
    pub fn sound_gesture_record_sample(&self, req: &Map<String, Value>) -> Result<Value, String> {
        let mut g = self.inner.lock().expect("sound_gestures lock");
        let rec = g
            .recording
            .as_mut()
            .ok_or_else(|| "no active sound gesture recording session".to_string())?;

        if let Some(sr) = req.get("sample_rate").and_then(|v| v.as_u64()) {
            if (8_000..=96_000).contains(&sr) {
                rec.sample_rate = sr as u32;
            }
        }

        let samples = extract_pcm16_from_req(req)?;
        if samples.len() < 160 {
            return Err("recorded sample too short (need at least 10 ms of PCM16 audio)".to_string());
        }

        let (rms, crest) = quick_rms_crest(&samples);
        if rms < 0.005 {
            return Err("recorded sample is silent — make the sound closer to your mic".to_string());
        }

        rec.takes.push(samples);
        let takes_recorded = rec.takes.len();
        let ready = takes_recorded >= rec.required_takes;
        Ok(json!({
            "ok": true,
            "recording_id": rec.recording_id,
            "id": rec.id,
            "label": rec.label,
            "takes_recorded": takes_recorded,
            "required_takes": rec.required_takes,
            "ready_to_save": ready,
            "preview_rms": (rms * 10000.0).round() / 10000.0,
            "preview_crest": (crest * 100.0).round() / 100.0,
        }))
    }

    /// `op: "sound_gesture_record_save"` — builds the custom acoustic template from the recorded
    /// takes via `liblive_audio_dsp.dylib`, saves atomically to `~/.xdive/sound-gestures.json`,
    /// and hot-reloads the live detector.
    pub fn sound_gesture_record_save(&self, req: &Map<String, Value>) -> Result<Value, String> {
        let mut g = self.inner.lock().expect("sound_gestures lock");
        let rec = g
            .recording
            .take()
            .ok_or_else(|| "no active sound gesture recording session".to_string())?;

        if rec.takes.is_empty() {
            return Err("no takes recorded yet".to_string());
        }

        let id = req
            .get("id")
            .and_then(|v| v.as_str())
            .map(slugify_id)
            .filter(|s| !s.is_empty())
            .unwrap_or(rec.id);
        let label = req
            .get("label")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or(rec.label);
        let operation = req
            .get("operation")
            .or_else(|| req.get("action"))
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or(rec.operation);

        let (mut template, self_consistency) =
            build_template_from_takes(&g.dylib, &id, &label, &rec.takes, rec.sample_rate)?;
        template.action = operation.clone();
        template.self_consistency = Some(self_consistency);
        template.take_count = Some(rec.takes.len());

        // Persist atomically to `~/.xdive/sound-gestures.json`
        let mut file_data = read_custom_templates_file(&g.custom_templates_path);
        file_data.templates.retain(|t| t.id != template.id);
        file_data.templates.push(template.clone());
        write_custom_templates_file(&g.custom_templates_path, &file_data)?;

        reload_locked(&mut g);

        Ok(json!({
            "ok": true,
            "template": template,
            "self_consistency": self_consistency,
            "take_count": rec.takes.len(),
            "saved_path": g.custom_templates_path.to_string_lossy().to_string(),
            "trigger_binding_hint": {
                "modality": "sound",
                "match_key": id,
                "label": label,
                "operation": operation,
            }
        }))
    }

    /// `op: "sound_gesture_delete"` — deletes a custom user-recorded sound template by `id`.
    pub fn sound_gesture_delete(&self, req: &Map<String, Value>) -> Result<Value, String> {
        let id = req
            .get("id")
            .and_then(|v| v.as_str())
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "sound_gesture_delete requires `id`".to_string())?;

        let mut g = self.inner.lock().expect("sound_gestures lock");
        if g.default_actions.contains_key(id) {
            let mut file_data = read_custom_templates_file(&g.custom_templates_path);
            let before = file_data.templates.len();
            file_data.templates.retain(|t| t.id != id);
            if file_data.templates.len() == before {
                return Err(format!(
                    "cannot delete built-in sound gesture `{id}`; disable its trigger binding instead"
                ));
            }
            write_custom_templates_file(&g.custom_templates_path, &file_data)?;
            reload_locked(&mut g);
            return Ok(json!({ "ok": true, "deleted": id, "restored_builtin": true }));
        }

        let mut file_data = read_custom_templates_file(&g.custom_templates_path);
        let before = file_data.templates.len();
        file_data.templates.retain(|t| t.id != id);
        if file_data.templates.len() == before {
            return Err(format!("custom sound gesture `{id}` not found"));
        }
        write_custom_templates_file(&g.custom_templates_path, &file_data)?;
        reload_locked(&mut g);
        Ok(json!({ "ok": true, "deleted": id }))
    }

    /// Hot-path live frame processor called from `voice/session_ws.rs` on incoming PCM16 audio.
    ///
    /// - If a live recording session (`capture_live: true`) is armed, segments incoming bursts
    ///   into takes automatically.
    /// - Otherwise runs sub-1ms classification via `liblive_audio_dsp.dylib` and resolves the
    ///   matched template ID against active `ProfileTriggers` / `default-gestures.json` bindings!
    pub fn process_pcm16_frame(
        &self,
        pcm16: &[i16],
        sample_rate: u32,
        timestamp_ms: u64,
        speech_active: bool,
        profile_triggers: Option<&[ProfileTriggerBinding]>,
    ) -> Option<SoundGestureEvent> {
        if pcm16.is_empty() || sample_rate == 0 {
            return None;
        }
        #[cfg(test)]
        if let Some(made_up) = self.made_up.lock().unwrap().take() { return Some(made_up); }
        let mut g = self.inner.lock().ok()?;

        // 1. Live recording auto-capture mode (when armed by UI)
        if let Some(ref mut rec) = g.recording {
            if rec.capture_live && rec.takes.len() < rec.required_takes {
                let (rms, _) = quick_rms_crest(pcm16);
                if rms >= 0.02 {
                    rec.live_active = true;
                    rec.live_quiet_frames = 0;
                    rec.live_buf.extend_from_slice(pcm16);
                } else if rec.live_active {
                    rec.live_buf.extend_from_slice(pcm16);
                    rec.live_quiet_frames += 1;
                    // 12 quiet frames (~240 ms) closes one recorded take
                    if rec.live_quiet_frames >= 12 || rec.live_buf.len() >= (sample_rate as usize * 3)
                    {
                        let finished = std::mem::take(&mut rec.live_buf);
                        rec.live_active = false;
                        rec.live_quiet_frames = 0;
                        if finished.len() >= 320 {
                            rec.takes.push(finished);
                        }
                    }
                }
                return None;
            }
        }

        // 2. Native sub-1ms C-ABI detector frame push
        let match_json = if let (Some(lib), Some(det)) = (&g.dylib, &g.detector) {
            if det.0.is_null() {
                None
            } else {
                // The detector reads 20 ms at a time, whatever length the microphone sends.
                let frame = (sample_rate / 50).max(1) as usize;
                pcm16.chunks(frame).enumerate().find_map(|(i, part)| {
                    let ptr = unsafe {
                        (lib.detector_push_frame_json)(
                            det.0,
                            part.as_ptr(),
                            part.len(),
                            sample_rate,
                            timestamp_ms + i as u64 * 20,
                            speech_active,
                        )
                    };
                    lib.take_cstring(ptr).filter(|m| m.contains("\"matched\":true"))
                })
            }
        } else {
            None
        }?;

        let parsed: Value = serde_json::from_str(&match_json).ok()?;
        if !parsed
            .get("matched")
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
        {
            return None;
        }
        let template_id = parsed.get("template_id")?.as_str()?.to_string();
        let label = parsed
            .get("label")
            .and_then(|v| v.as_str())
            .unwrap_or(&template_id)
            .to_string();
        let kind = parsed
            .get("kind")
            .and_then(|v| v.as_str())
            .unwrap_or("builtin")
            .to_string();

        // 3. Resolve operation through existing ProfileTriggers -> template.action -> default-gestures.json
        let operation = resolve_operation_locked(&g, &template_id, profile_triggers)?;

        Some(SoundGestureEvent {
            modality: "sound".to_string(),
            match_key: template_id.clone(),
            template_id,
            label,
            kind,
            operation,
            confidence: parsed
                .get("confidence")
                .and_then(|v| v.as_f64())
                .unwrap_or(0.0) as f32,
            latency_us: parsed
                .get("latency_us")
                .and_then(|v| v.as_u64())
                .unwrap_or(0) as u32,
            pulses: parsed.get("pulses").and_then(|v| v.as_u64()).unwrap_or(0) as u8,
            centroid_hz: parsed
                .get("centroid_hz")
                .and_then(|v| v.as_f64())
                .unwrap_or(0.0) as f32,
            crest: parsed.get("crest").and_then(|v| v.as_f64()).unwrap_or(0.0) as f32,
            mel_cosine: parsed
                .get("mel_cosine")
                .and_then(|v| v.as_f64())
                .unwrap_or(1.0) as f32,
            timestamp_ms,
        })
    }

    /// Open-DATA user triggers matching `(modality, key)` from `~/.xdive/triggers.json`.
    /// Empty by default; exact mode never hijacks substrings inside longer natural sentences.
    pub fn bound_operations(&self, modality: &str, key: &str) -> Vec<TriggerOpCall> {
        let plain = crate::voice::turn_pipeline::normalize_command_phrase;
        let norm_key = plain(key);
        let raw_key = key.trim();
        if norm_key.is_empty() && raw_key.is_empty() {
            return Vec::new();
        }
        let Ok(path) = self.inner.lock().map(|g| g.profile_triggers_path.clone()) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for trigger in read_user_triggers(&path) {
            if !trigger.enabled || !trigger.modality.trim().eq_ignore_ascii_case(modality) {
                continue;
            }
            let mode = trigger.matcher.mode.trim().to_ascii_lowercase();
            let want_raw = trigger.matcher.value.trim();
            let want_norm = plain(want_raw);
            let matched = match mode.as_str() {
                "prefix" => !want_norm.is_empty() && norm_key.starts_with(&want_norm),
                "template_id" | "event_key" => {
                    !want_raw.is_empty()
                        && (want_raw.eq_ignore_ascii_case(raw_key)
                            || (!want_norm.is_empty() && want_norm == norm_key))
                }
                _ => !want_norm.is_empty() && want_norm == norm_key,
            };
            if matched {
                for op in trigger.operations {
                    if !op.op.trim().is_empty() {
                        out.push(op);
                    }
                }
            }
        }
        out
    }

    /// What someone set to happen for this whole phrase, gesture or word. A longer sentence that
    /// only contains the phrase does not count.
    pub fn bound_operation(&self, modality: &str, key: &str) -> Option<String> {
        self.bound_operations(modality, key)
            .into_iter()
            .next()
            .map(|call| call.op.trim().to_string())
            .filter(|op| !op.is_empty())
    }

    /// Spoken phrases the person explicitly bound to `unmute_mic` / `resume_mic` in `~/.xdive/triggers.json`.
    /// Empty (`[]`) on a fresh install — zero baked-in English wake phrases!
    pub fn resume_phrases(&self) -> Vec<String> {
        let Ok(path) = self.inner.lock().map(|g| g.profile_triggers_path.clone()) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for trigger in read_user_triggers(&path) {
            if !trigger.enabled || !trigger.modality.trim().eq_ignore_ascii_case("voice_phrase") {
                continue;
            }
            let unmutes = trigger.operations.iter().any(|call| {
                matches!(
                    call.op.trim().to_ascii_lowercase().as_str(),
                    "unmute_mic" | "resume_mic" | "mic.unmute" | "mic.resume"
                )
            });
            let phrase = trigger.matcher.value.trim();
            if unmutes && !phrase.is_empty() && !out.iter().any(|p: &String| p.eq_ignore_ascii_case(phrase)) {
                out.push(phrase.to_string());
            }
        }
        out
    }

    /// Resolve a matched sound template ID against active `ProfileTriggers` + `default-gestures.json`.
    pub fn resolve_operation(
        &self,
        template_id: &str,
        profile_triggers: Option<&[ProfileTriggerBinding]>,
    ) -> Option<String> {
        let g = self.inner.lock().ok()?;
        resolve_operation_locked(&g, template_id, profile_triggers)
    }
}

// ------------------------------------------------------------------ Internals & Open-DATA I/O

fn resolve_operation_locked(
    g: &Inner,
    template_id: &str,
    profile_triggers: Option<&[ProfileTriggerBinding]>,
) -> Option<String> {
    let loaded_triggers;
    let triggers: &[ProfileTriggerBinding] = match profile_triggers {
        Some(slice) => slice,
        None => {
            loaded_triggers = read_profile_triggers(&g.profile_triggers_path);
            &loaded_triggers
        }
    };

    // 1. User ProfileTriggers binding wins (and explicit enabled=false suppresses built-in!)
    if let Some(binding) = triggers.iter().find(|b| {
        b.modality.eq_ignore_ascii_case("sound")
            && b.match_key.eq_ignore_ascii_case(template_id)
    }) {
        if !binding.enabled || binding.operation.trim().is_empty() {
            return None;
        }
        return Some(binding.operation.trim().to_string());
    }

    // 2. Custom template's own bound action
    if let Some(t) = g.templates.iter().find(|t| t.id == template_id) {
        if !t.action.trim().is_empty() {
            return Some(t.action.trim().to_string());
        }
    }

    // 3. Built-in default-gestures.json binding
    g.default_actions
        .get(template_id)
        .filter(|s| !s.trim().is_empty())
        .cloned()
}

fn reload_locked(g: &mut Inner) {
    let mut templates = load_builtin_templates_from_json(&g.default_gestures_path);
    g.default_actions.clear();
    for t in &templates {
        if !t.action.is_empty() {
            g.default_actions.insert(t.id.clone(), t.action.clone());
        }
    }

    let custom_file = read_custom_templates_file(&g.custom_templates_path);
    for mut ct in custom_file.templates {
        if ct.kind.is_empty() {
            ct.kind = "recorded".to_string();
        }
        if ct.modality.is_empty() {
            ct.modality = "sound".to_string();
        }
        templates.retain(|t| t.id != ct.id);
        templates.push(ct);
    }
    // Also merge any inline `acoustic_spec` templates shipped in drop-in packs (`~/.xdive/gesture-packs/*.json`).
    for pack_tpl in load_pack_acoustic_templates(&g.packs_dir, &g.user_pool_path) {
        if !pack_tpl.action.is_empty() {
            g.default_actions
                .entry(pack_tpl.id.clone())
                .or_insert_with(|| pack_tpl.action.clone());
        }
        templates.retain(|t| t.id != pack_tpl.id);
        templates.push(pack_tpl);
    }
    g.templates = templates;

    // Rebuild stateful native detector with all merged built-in + custom templates
    if let Some(ref lib) = g.dylib {
        if let Some(old) = g.detector.take() {
            if !old.0.is_null() {
                unsafe {
                    (lib.detector_free)(old.0);
                }
            }
        }
        if let Ok(json_str) = serde_json::to_string(&g.templates) {
            if let Ok(c_json) = CString::new(json_str) {
                let ptr = unsafe { (lib.detector_new)(c_json.as_ptr()) };
                if !ptr.is_null() {
                    g.detector = Some(NativeDetectorPtr(ptr));
                }
            }
        }
    }
}

fn build_template_from_takes(
    dylib: &Option<LiveAudioDspLib>,
    id: &str,
    label: &str,
    takes: &[Vec<i16>],
    sample_rate: u32,
) -> Result<(SoundGestureTemplate, f32), String> {
    if let Some(ref lib) = dylib {
        let c_id = CString::new(id).map_err(|_| "invalid id".to_string())?;
        let c_label = CString::new(label).map_err(|_| "invalid label".to_string())?;
        let ptrs: Vec<*const i16> = takes.iter().map(|t| t.as_ptr()).collect();
        let lens: Vec<usize> = takes.iter().map(|t| t.len()).collect();
        let raw_ptr = unsafe {
            (lib.build_template_json)(
                c_id.as_ptr(),
                c_label.as_ptr(),
                ptrs.as_ptr(),
                lens.as_ptr(),
                takes.len(),
                sample_rate,
            )
        };
        let raw = lib
            .take_cstring(raw_ptr)
            .ok_or_else(|| "live_audio_dsp_build_sound_template_json returned null".to_string())?;
        let v: Value =
            serde_json::from_str(&raw).map_err(|e| format!("invalid template json: {e}"))?;
        if !v.get("ok").and_then(|x| x.as_bool()).unwrap_or(false) {
            let err = v
                .get("error")
                .and_then(|x| x.as_str())
                .unwrap_or("template_build_failed");
            return Err(err.to_string());
        }
        let consistency = v
            .get("self_consistency")
            .and_then(|x| x.as_f64())
            .unwrap_or(0.0) as f32;
        let tpl: SoundGestureTemplate = serde_json::from_value(v["template"].clone())
            .map_err(|e| format!("decode built template: {e}"))?;
        return Ok((tpl, consistency));
    }

    // Fallback when dylib is absent (still produces valid open-DATA template)
    let mut crest_min = f32::MAX;
    for take in takes {
        let (_, cr) = quick_rms_crest(take);
        crest_min = crest_min.min(cr);
    }
    let tpl = SoundGestureTemplate {
        id: id.to_string(),
        label: label.to_string(),
        kind: "recorded".to_string(),
        action: String::new(),
        description: "User-recorded 3-take sound gesture".to_string(),
        modality: "sound".to_string(),
        pulse_count: 1,
        min_gap_ms: 0,
        max_gap_ms: 0,
        min_centroid_hz: 250.0,
        max_centroid_hz: 6500.0,
        min_crest: (crest_min * 0.72).clamp(2.35, 6.0),
        min_duration_ms: 0,
        min_tonality: 0.0,
        max_tonality: 0.0,
        min_pitch_delta_hz: 0.0,
        min_zcr: 0.0,
        mel_embedding: [0.0; 12],
        has_mel_embedding: false,
        min_mel_cosine: 0.80,
        cooldown_ms: 600,
        self_consistency: Some(0.85),
        take_count: Some(takes.len()),
    };
    Ok((tpl, 0.85))
}

fn parse_canonical_templates_str(raw: &str) -> Vec<SoundGestureTemplate> {
    let Ok(root) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    parse_canonical_templates_value(&root)
}

fn parse_canonical_templates_value(root: &Value) -> Vec<SoundGestureTemplate> {
    let Some(arr) = root.get("templates").and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(arr.len());
    for val in arr {
        let mut row = val.clone();
        if let Some(m) = row.as_object_mut() {
            m.entry("kind")
                .or_insert_with(|| Value::String("builtin".to_string()));
            m.entry("modality")
                .or_insert_with(|| Value::String("sound".to_string()));
        }
        if let Ok(t) = serde_json::from_value::<SoundGestureTemplate>(row) {
            if !t.id.trim().is_empty() {
                out.push(t);
            }
        }
    }
    out
}

/// Loads built-in acoustic gesture templates from the canonical synced DATA file
/// (`tools/capture-and-play-live-audio/read-data/sound-gestures.json`), also supporting
/// `default-gestures.json` action-overlay references, with compile-time `include_str!` fallback.
pub fn load_builtin_templates_from_json(path: &Path) -> Vec<SoundGestureTemplate> {
    if let Ok(raw) = fs::read_to_string(path) {
        if let Ok(root) = serde_json::from_str::<Value>(&raw) {
            // 1. Canonical `sound-gestures.json` schema (`{ "templates": [...] }`)
            let direct = parse_canonical_templates_value(&root);
            if !direct.is_empty() {
                return direct;
            }
            // 2. Reference/override map schema (`default-gestures.json` `sound_gestures` section)
            if let Some(obj) = root.get("sound_gestures").and_then(|v| v.as_object()) {
                let mut base = parse_canonical_templates_str(EMBEDDED_SOUND_GESTURES_JSON);
                for (key, val) in obj {
                    if let Some(existing) = base.iter_mut().find(|t| t.id == *key) {
                        if let Some(act) = val.get("action").and_then(|v| v.as_str()) {
                            if !act.trim().is_empty() {
                                existing.action = act.trim().to_string();
                            }
                        }
                    } else {
                        let mut row = val.clone();
                        if let Some(m) = row.as_object_mut() {
                            m.entry("id").or_insert_with(|| Value::String(key.clone()));
                            m.entry("kind")
                                .or_insert_with(|| Value::String("builtin".to_string()));
                            m.entry("modality")
                                .or_insert_with(|| Value::String("sound".to_string()));
                        }
                        if let Ok(t) = serde_json::from_value::<SoundGestureTemplate>(row) {
                            base.push(t);
                        }
                    }
                }
                if !base.is_empty() {
                    return base;
                }
            }
        }
    }
    parse_canonical_templates_str(EMBEDDED_SOUND_GESTURES_JSON)
}

fn normalize_op_args(params: &Value) -> Value {
    match params {
        Value::Object(_) => params.clone(),
        Value::Null => json!({}),
        other => json!({ "value": other }),
    }
}

fn resolve_pending_decision(
    state: &ServiceState,
    explicit_id: Option<&str>,
    candidate_choices: &[&str],
    params: &Value,
) -> Option<String> {
    let target_id = if let Some(id) = explicit_id {
        Some(id.to_string())
    } else {
        let listed = state.list_decisions(Some("pending"));
        listed
            .get("decisions")
            .and_then(|v| v.as_array())
            .and_then(|arr| {
                arr.iter()
                    .max_by(|a, b| {
                        let ca = a.get("created_at").and_then(|v| v.as_str()).unwrap_or("");
                        let cb = b.get("created_at").and_then(|v| v.as_str()).unwrap_or("");
                        ca.cmp(cb)
                    })
                    .and_then(|d| d.get("decision_id").and_then(|v| v.as_str()))
                    .map(String::from)
            })
    }?;

    for choice in candidate_choices {
        if state
            .decision_respond(
                &target_id,
                choice,
                Some("sound"),
                Some("user"),
                Some(params.clone()),
            )
            .is_ok()
        {
            return Some(target_id);
        }
    }
    None
}

/// Dispatch an open-DATA sound-gesture operation against `ServiceState` (ZERO closed enums).
///
/// Handles standard service/safety/voice operations (`approve_pending`, `reject_pending`,
/// `stop_speaking`, `toggle_live`, `freedom_pause`, `trigger_chrome_op:<op>`, `party_set_mode:<mode>`,
/// canonical `decision.*` / `control.emergency_stop` / `audio.mute_all` / `talk.toggle` /
/// `popover.focus` actions) and forwards any custom open-DATA operation as a `trigger.operation`
/// WS event so no sound-gesture binding is ever silently dropped.
pub fn dispatch_sound_gesture_operation(
    state: &ServiceState,
    op: &str,
    params: &serde_json::Value,
) -> bool {
    dispatch_trigger_operation(state, op, params, None)
}

// An owner gesture is internal. A shortcut fired over the socket keeps its caller's permissions.
pub(crate) fn dispatch_trigger_operation(
    state: &ServiceState,
    op: &str,
    params: &serde_json::Value,
    client: Option<&str>,
) -> bool {
    let trimmed = op.trim();
    if trimmed.is_empty() {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();

    // 1. Prefixed chrome / host trigger ops (`trigger_chrome_op:<op>`)
    if lower.starts_with("trigger_chrome_op:") {
        let chrome_op = trimmed["trigger_chrome_op:".len()..].trim();
        if chrome_op.is_empty() {
            return false;
        }
        let args = normalize_op_args(params);
        state.broadcast_ws(&json!({
            "type": "trigger.operation",
            "operation": chrome_op,
            "op": chrome_op,
            "source": "sound_gesture",
            "args": args,
        }));
        state.broadcast_ws(&json!({
            "type": "sound_gesture:operation",
            "operation": trimmed,
            "chrome_op": chrome_op,
            "dispatched": true,
            "params": params,
        }));
        return true;
    }

    // 2. Prefixed party posture ops (`party_set_mode:<mode>`)
    if lower.starts_with("party_set_mode:") {
        let mode = trimmed["party_set_mode:".len()..].trim();
        if mode.is_empty() {
            return false;
        }
        let mut req = Map::new();
        req.insert("mode".to_string(), Value::String(mode.to_string()));
        req.insert("actor_id".to_string(), Value::String(crate::surfaces_party::OWNER.into()));
        let res = crate::socket::dispatch_op(state, "party_set_mode", &req, client, None);
        let ok = matches!(&res, Ok(v) if v.get("ok").and_then(Value::as_bool) != Some(false));
        let err_msg = match &res {
            Err(e) => Some(format!("{e:?}")),
            Ok(v) if !ok => v.get("error").and_then(Value::as_str).map(String::from),
            _ => None,
        };
        if ok {
            let args = normalize_op_args(params);
            state.broadcast_ws(&json!({
                "type": "trigger.operation",
                "operation": trimmed,
                "op": trimmed,
                "source": "sound_gesture",
                "args": args,
            }));
        }
        state.broadcast_ws(&json!({
            "type": "sound_gesture:operation",
            "operation": trimmed,
            "dispatched": ok,
            "error": err_msg,
            "params": params,
        }));
        return ok;
    }

    match lower.as_str() {
        // 3. Approve / confirm pending confirmations & Coordinator decisions
        "approve_pending" | "decision.approve" | "decision.confirm" | "confirm_pending" | "approve_active_suggestion" => {
            // A key press or a mouse click sounds like a snap. The shipped sounds never say yes for a person.
            if params.get("modality").and_then(|v| v.as_str()) == Some("sound")
                && params.get("kind").and_then(|v| v.as_str()) == Some("builtin")
            {
                state.broadcast_ws(&json!({
                    "type": "sound_gesture:operation",
                    "operation": trimmed,
                    "dispatched": false,
                    "reason": "a key press sounds the same, so this sound cannot approve",
                }));
                return false;
            }
            let target_id = params
                .get("decision_id")
                .or_else(|| params.get("confirm_id"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let mut resolved_confirm = false;
            if let Some(cid) = target_id {
                resolved_confirm |= state.computer_rpc().resolve_confirm_reply(cid, true);
            }
            resolved_confirm |= state.computer_rpc().resolve_confirm_reply("*", true);
            let resolved_decision =
                resolve_pending_decision(state, target_id, &["approve", "confirm"], params);
            state.broadcast_ws(&json!({
                "type": "sound_gesture:operation",
                "operation": trimmed,
                "verdict": "approve",
                "resolved_confirm": resolved_confirm,
                "resolved_decision_id": resolved_decision,
                "dispatched": true,
                "params": params,
            }));
            true
        }

        // 4. Reject / dismiss pending confirmations & Coordinator decisions
        "reject_pending" | "decision.reject" | "decision.dismiss" | "dismiss_pending" | "dismiss_active_suggestion" => {
            let target_id = params
                .get("decision_id")
                .or_else(|| params.get("confirm_id"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let mut resolved_confirm = false;
            if let Some(cid) = target_id {
                resolved_confirm |= state.computer_rpc().resolve_confirm_reply(cid, false);
            }
            resolved_confirm |= state.computer_rpc().resolve_confirm_reply("*", false);
            let resolved_decision =
                resolve_pending_decision(state, target_id, &["dismiss", "reject"], params);
            state.broadcast_ws(&json!({
                "type": "sound_gesture:operation",
                "operation": trimmed,
                "verdict": "reject",
                "resolved_confirm": resolved_confirm,
                "resolved_decision_id": resolved_decision,
                "dispatched": true,
                "params": params,
            }));
            true
        }

        // 5. Stop speaking / mute audio / emergency stop
        "stop_speaking"
        | "audio.mute_all"
        | "control.emergency_stop"
        | "emergency_stop"
        | "barge_in" => {
            state.voice_runtime().be_quiet();
            let is_emergency = matches!(
                lower.as_str(),
                "control.emergency_stop" | "emergency_stop"
            ) || params
                .get("halt_motion")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if is_emergency {
                state.revoke_user_turn();
                let _ = state.computer_rpc().resolve_confirm_reply("*", false);
                let _ = state.computer_rpc().op_cancel(&Map::new());
                state.broadcast_ws(&json!({
                    "type": "trigger.operation",
                    "operation": trimmed,
                    "op": trimmed,
                    "source": "sound_gesture",
                    "args": normalize_op_args(params),
                }));
            }
            state.broadcast_ws(&json!({
                "type": "sound_gesture:operation",
                "operation": trimmed,
                "stopped_speaking": true,
                "emergency_stop": is_emergency,
                "dispatched": true,
                "params": params,
            }));
            true
        }

        // 6. Toggle live listening / talk
        "toggle_live" | "talk.toggle" | "live.toggle" | "mic.toggle" => {
            let args = normalize_op_args(params);
            state.broadcast_ws(&json!({
                "type": "trigger.operation",
                "operation": "toggle_live",
                "op": "toggle_live",
                "source": "sound_gesture",
                "source_op": trimmed,
                "args": args,
            }));
            state.broadcast_ws(&json!({
                "type": "sound_gesture:operation",
                "operation": trimmed,
                "mapped_operation": "toggle_live",
                "dispatched": true,
                "params": params,
            }));
            true
        }

        // 7. Freedom pause / kill switch
        "freedom_pause" | "kill_switch" | "safety.kill_switch" | "safety.freedom_pause" => {
            let reason = params
                .get("reason")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("sound_gesture");
            let explicit_engaged = params.get("engaged").and_then(|v| v.as_bool());
            let ks = {
                let mut store = state
                    .screen_safety_store()
                    .write()
                    .unwrap_or_else(|e| e.into_inner());
                let cur = store
                    .kill_switch
                    .get("engaged")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let next_engaged = explicit_engaged.unwrap_or(!cur);
                let next = json!({
                    "engaged": next_engaged,
                    "engaged_by": if next_engaged {
                        json!("actor:sound_gesture")
                    } else {
                        Value::Null
                    },
                    "engaged_at": if next_engaged {
                        Value::String(crate::state::now_iso_utc())
                    } else {
                        Value::Null
                    },
                    "reason": reason,
                    "item_id": Value::Null,
                });
                store.kill_switch = next.clone();
                next
            };
            let engaged = ks
                .get("engaged")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            if engaged {
                state.revoke_user_turn();
                state.voice_runtime().be_quiet();
                let _ = state.computer_rpc().op_cancel(&Map::new());
            }
            #[cfg(not(test))]
            {
                let dir = state.data_dir_resolved();
                if fs::create_dir_all(&dir).is_ok() {
                    if let Ok(raw) = serde_json::to_string_pretty(&json!({ "kill_switch": ks })) {
                        let _ = fs::write(dir.join("safety-state.json"), raw);
                    }
                }
            }
            state.broadcast_ws(&json!({
                "type": "safety:kill-switch",
                "kill_switch": ks,
            }));
            state.broadcast_ws(&json!({
                "type": "sound_gesture:operation",
                "operation": trimmed,
                "engaged": engaged,
                "dispatched": true,
                "params": params,
            }));
            true
        }

        // 8. Popover focus
        "popover.focus" | "focus_popover" => {
            let args = normalize_op_args(params);
            state.broadcast_ws(&json!({
                "type": "trigger.operation",
                "operation": "popover.focus",
                "op": "popover.focus",
                "source": "sound_gesture",
                "args": args,
            }));
            state.broadcast_ws(&json!({
                "type": "sound_gesture:operation",
                "operation": trimmed,
                "dispatched": true,
                "params": params,
            }));
            true
        }

        // 8b. Call / mic / voice / chrome / moments ops from Pillar 2 & Pillar 3
        "call_end" | "call_leave" | "call_mic" | "call_voice_control" | "call_chrome" => {
            let mut req = params.as_object().cloned().unwrap_or_default();
            if let Some(args_obj) = params.get("args").and_then(Value::as_object) {
                for (k, v) in args_obj {
                    req.insert(k.clone(), v.clone());
                }
            }
            let res = crate::socket::dispatch_op(state, &lower, &req, client, None);
            let ok = matches!(&res, Ok(v) if v.get("ok").and_then(Value::as_bool) != Some(false));
            let err_msg = match &res {
                Err(e) => Some(format!("{e:?}")),
                Ok(v) if !ok => v.get("error").and_then(Value::as_str).map(String::from),
                _ => None,
            };
            state.broadcast_ws(&json!({
                "type": "sound_gesture:operation",
                "operation": trimmed,
                "dispatched": ok,
                "error": err_msg,
                "params": params,
            }));
            ok
        }
        "unmute_mic" | "resume_mic" | "mic.unmute" | "mic.resume" => {
            state.set_mic_paused(false);
            let resume_phrases = state.sound_gestures().resume_phrases();
            state.broadcast_ws(&json!({
                "type": "mic.state",
                "state": "open",
                "how": "user_trigger",
                "resume_phrases": resume_phrases,
            }));
            state.broadcast_ws(&json!({
                "type": "trigger.operation",
                "operation": "unmute_mic",
                "op": "unmute_mic",
                "source": "user_trigger",
                "args": normalize_op_args(params),
            }));
            true
        }
        "moments_stop" => {
            state.broadcast_ws(&json!({
                "type": "moment:stop",
                "source": "user_trigger",
            }));
            state.broadcast_ws(&json!({
                "type": "trigger.operation",
                "operation": "moments_stop",
                "op": "moments_stop",
                "source": "user_trigger",
                "args": normalize_op_args(params),
            }));
            true
        }

        // 9. Open-DATA passthrough: any custom or host-defined operation (e.g. `undock`,
        //    `dock`, `show_everyone`, `custom.macro_name`) is forwarded as `trigger.operation`
        //    so zero sound-gesture bindings are ever silently dropped.
        _ => {
            let args = normalize_op_args(params);
            state.broadcast_ws(&json!({
                "type": "trigger.operation",
                "operation": trimmed,
                "op": trimmed,
                "source": "sound_gesture",
                "args": args,
            }));
            state.broadcast_ws(&json!({
                "type": "sound_gesture:operation",
                "operation": trimmed,
                "dispatched_via": "open_trigger_operation",
                "dispatched": true,
                "params": params,
            }));
            true
        }
    }
}

fn read_custom_templates_file(path: &Path) -> CustomTemplatesFile {
    fs::read_to_string(path)
        .ok()
        .and_then(|s| serde_json::from_str::<CustomTemplatesFile>(&s).ok())
        .unwrap_or_else(|| CustomTemplatesFile {
            schema: default_custom_schema(),
            templates: Vec::new(),
        })
}

fn load_pack_acoustic_templates(packs_dir: &Path, user_pool_path: &Path) -> Vec<SoundGestureTemplate> {
    let mut out = Vec::new();
    let mut paths: Vec<PathBuf> = Vec::new();
    if let Ok(entries) = fs::read_dir(packs_dir) {
        let mut pack_files: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("json"))
            .collect();
        pack_files.sort();
        paths.extend(pack_files);
    }
    if user_pool_path.is_file() {
        paths.push(user_pool_path.to_path_buf());
    }
    for path in paths {
        let Ok(raw) = fs::read_to_string(&path) else {
            continue;
        };
        let Ok(root) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        let Some(arr) = root.get("templates").and_then(|v| v.as_array()) else {
            continue;
        };
        for item in arr {
            let Some(spec) = item.get("acoustic_spec").and_then(|v| v.as_object()) else {
                continue;
            };
            let mut merged = spec.clone();
            if let Some(id) = item.get("id").and_then(|v| v.as_str()) {
                merged
                    .entry("id".to_string())
                    .or_insert_with(|| Value::String(id.to_string()));
            }
            if let Some(title) = item.get("title").and_then(|v| v.as_str()) {
                merged
                    .entry("label".to_string())
                    .or_insert_with(|| Value::String(title.to_string()));
            }
            if let Some(action) = item.get("default_action").and_then(|v| v.as_str()) {
                merged
                    .entry("action".to_string())
                    .or_insert_with(|| Value::String(action.to_string()));
            }
            merged
                .entry("kind".to_string())
                .or_insert_with(|| Value::String("pack".to_string()));
            merged
                .entry("modality".to_string())
                .or_insert_with(|| Value::String("sound".to_string()));
            if let Ok(t) = serde_json::from_value::<SoundGestureTemplate>(Value::Object(merged)) {
                if !t.id.trim().is_empty() {
                    out.retain(|e: &SoundGestureTemplate| e.id != t.id);
                    out.push(t);
                }
            }
        }
    }
    out
}

fn resolve_canonical_pool_path() -> Option<PathBuf> {
    let rel = CANONICAL_GESTURE_POOL_REL_PATH;
    if let Ok(root) = std::env::var("XDIVE_ROOT") {
        let p = PathBuf::from(root).join(rel);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        for anc in cwd.ancestors().take(6) {
            let p = anc.join(rel);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

fn load_merged_gesture_pool(g: &Inner) -> (Vec<Value>, Vec<Value>) {
    let mut packs: Vec<Value> = Vec::new();
    let mut templates: Vec<Value> = Vec::new();

    let mut merge_doc = |root: &Value| {
        if let Some(arr) = root.get("packs").and_then(|v| v.as_array()) {
            for p in arr {
                let Some(id) = p.get("id").and_then(|v| v.as_str()) else {
                    continue;
                };
                packs.retain(|existing| existing.get("id").and_then(|v| v.as_str()) != Some(id));
                packs.push(p.clone());
            }
        }
        if let Some(arr) = root.get("templates").and_then(|v| v.as_array()) {
            for t in arr {
                let Some(id) = t.get("id").and_then(|v| v.as_str()) else {
                    continue;
                };
                templates.retain(|existing| existing.get("id").and_then(|v| v.as_str()) != Some(id));
                templates.push(t.clone());
            }
        }
    };

    // 1. Canonical pool (disk if available, else compile-time embedded)
    let canonical_raw = resolve_canonical_pool_path()
        .and_then(|p| fs::read_to_string(p).ok())
        .unwrap_or_else(|| EMBEDDED_GESTURE_POOL_JSON.to_string());
    if let Ok(root) = serde_json::from_str::<Value>(&canonical_raw) {
        merge_doc(&root);
    }

    // 2. Drop-in packs from `~/.xdive/gesture-packs/*.json`
    if let Ok(entries) = fs::read_dir(&g.packs_dir) {
        let mut files: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("json"))
            .collect();
        files.sort();
        for file in files {
            if let Ok(raw) = fs::read_to_string(&file) {
                if let Ok(root) = serde_json::from_str::<Value>(&raw) {
                    merge_doc(&root);
                }
            }
        }
    }

    // 3. Optional user overlay `~/.xdive/gesture-pool.json`
    if let Ok(raw) = fs::read_to_string(&g.user_pool_path) {
        if let Ok(root) = serde_json::from_str::<Value>(&raw) {
            merge_doc(&root);
        }
    }

    // 4. User-recorded 3-take sounds from `~/.xdive/sound-gestures.json`
    let custom_sounds = read_custom_templates_file(&g.custom_templates_path);
    if !custom_sounds.templates.is_empty() {
        let has_own_pack = packs
            .iter()
            .any(|p| p.get("id").and_then(|v| v.as_str()) == Some("your-recordings"));
        if !has_own_pack {
            packs.push(json!({
                "id": "your-recordings",
                "title": "Your recorded sounds",
                "summary": "Custom sounds you taught xdive in 3 takes.",
                "origin": "custom",
            }));
        }
        for ct in custom_sounds.templates {
            let entry = json!({
                "id": ct.id,
                "title": if ct.label.is_empty() { ct.id.replace('_', " ") } else { ct.label.clone() },
                "cue": "Your recorded 3-take sound",
                "use_for": if ct.description.is_empty() { "A custom sound you taught xdive yourself." } else { ct.description.as_str() },
                "modality": "sound",
                "detector_ref": format!("sound:{}", ct.id),
                "default_action": ct.action,
                "can_approve": true,
                "recommended_reps": 2,
                "stage_scene": "ripple_pond",
                "symbol": "waveform.badge.mic",
                "pack_id": "your-recordings",
                "origin": "custom",
                "tags": ["custom", "recorded"],
            });
            templates.retain(|existing| existing.get("id").and_then(|v| v.as_str()) != Some(ct.id.as_str()));
            templates.push(entry);
        }
    }

    (packs, templates)
}

fn write_custom_templates_file(path: &Path, data: &CustomTemplatesFile) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir failed: {e}"))?;
    }
    let encoded = serde_json::to_string_pretty(data)
        .map_err(|e| format!("encode sound-gestures.json: {e}"))?;
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, encoded).map_err(|e| format!("write tmp sound-gestures.json: {e}"))?;
    fs::rename(&tmp, path).map_err(|e| format!("rename sound-gestures.json: {e}"))
}

fn fnv1a64(s: &str) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in s.as_bytes() {
        h ^= *b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

/// FNV-1a 64-bit fingerprints of the 6 retired unmodified legacy `starter-*` rows
/// (`id|label|modality|match_key|operation|enabled`). Zero English phrases stored in code; any
/// user edit to any field (including renaming `label`) changes the fingerprint and preserves the row.
const UNTOUCHED_LEGACY_STARTER_HASHES: &[u64] = &[
    0xef7f890e4bf4af02,
    0xe961195d5ae69960,
    0x3349524ceabc8e99,
    0xb77319d493aa6b34,
    0xc3c527d1b9f7c730,
    0x9ccc836032bc8412,
];

fn is_untouched_legacy_starter(t: &UserTrigger) -> bool {
    if t.custom || !t.id.starts_with("starter-") {
        return false;
    }
    if t.operations.len() > 1 {
        return false;
    }
    let has_non_empty_args = t
        .operations
        .first()
        .and_then(|o| o.args.as_object())
        .is_some_and(|m| !m.is_empty());
    if has_non_empty_args {
        return false;
    }
    let op = t
        .operations
        .first()
        .map(|o| o.op.trim().to_ascii_lowercase())
        .unwrap_or_default();
    let fp_str = format!(
        "{}|{}|{}|{}|{}|{}",
        t.id.trim().to_ascii_lowercase(),
        t.label.trim().to_ascii_lowercase(),
        t.modality.trim().to_ascii_lowercase(),
        t.matcher.value.trim().to_ascii_lowercase(),
        op,
        t.enabled,
    );
    UNTOUCHED_LEGACY_STARTER_HASHES.contains(&fnv1a64(&fp_str))
}

/// One-time lossless migration from legacy `~/.xdive/profile-triggers.json` into `~/.xdive/triggers.json`.
/// - Aborts cleanly (leaving legacy file untouched and NOT creating an empty `triggers.json`) if the
///   legacy file cannot be read or parsed.
/// - Drops ONLY unmodified legacy `"starter-*"` rows matching the original starter fingerprints.
/// - Preserves ALL user-created triggers AND user-edited `"starter-*"` rows (promoting edited starters
///   to `custom = true`).
pub fn migrate_profile_triggers_if_needed(target_triggers_path: &Path) {
    if target_triggers_path.exists() {
        return;
    }
    let Some(dir) = target_triggers_path.parent() else {
        return;
    };
    let legacy_path = dir.join("profile-triggers.json");
    if !legacy_path.is_file() {
        return;
    }
    let Ok(parsed_rows) = parse_user_triggers_strict(&legacy_path) else {
        // Malformed or unreadable legacy file: abort migration cleanly rather than overwriting with empty!
        return;
    };
    let migrated: Vec<UserTrigger> = parsed_rows
        .into_iter()
        .filter(|t| !is_untouched_legacy_starter(t))
        .map(|mut t| {
            if t.id.starts_with("starter-") {
                t.custom = true;
            }
            t
        })
        .collect();
    let payload = TriggersFile {
        schema_version: 1,
        triggers: migrated,
    };
    if let Ok(encoded) = serde_json::to_string_pretty(&payload) {
        let tmp = target_triggers_path.with_extension("json.tmp");
        if fs::write(&tmp, encoded).is_ok() && fs::rename(&tmp, target_triggers_path).is_ok() {
            let _ = fs::rename(&legacy_path, dir.join("profile-triggers.json.migrated"));
        } else {
            let _ = fs::remove_file(&tmp);
        }
    }
}

/// Read user-configured triggers from `~/.xdive/triggers.json`.
/// Pillar 3 (L244): EMPTY (`[]`) on fresh install — zero baked-in English starter phrases!
pub fn read_user_triggers(path: &Path) -> Vec<UserTrigger> {
    if !path.exists() {
        migrate_profile_triggers_if_needed(path);
    }
    parse_user_triggers_strict(path).unwrap_or_default()
}

fn parse_user_triggers_strict(path: &Path) -> Result<Vec<UserTrigger>, String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let v: Value = serde_json::from_str(&raw).map_err(|e| format!("parse {}: {e}", path.display()))?;
    if let Ok(file) = serde_json::from_value::<TriggersFile>(v.clone()) {
        if v.get("triggers").is_some() {
            return Ok(file.triggers);
        }
    }
    if v.is_array() {
        if let Ok(arr) = serde_json::from_value::<Vec<UserTrigger>>(v.clone()) {
            return Ok(arr);
        }
        if let Ok(arr) = serde_json::from_value::<Vec<ProfileTriggerBinding>>(v.clone()) {
            return Ok(arr.into_iter().map(UserTrigger::from).collect());
        }
        return Err(format!("unrecognized trigger array schema in {}", path.display()));
    }
    if let Some(arr_val) = v
        .get("triggers")
        .or_else(|| v.get("bindings"))
        .or_else(|| v.get("trigger_bindings"))
    {
        if let Ok(arr) = serde_json::from_value::<Vec<UserTrigger>>(arr_val.clone()) {
            return Ok(arr);
        }
        if let Ok(arr) = serde_json::from_value::<Vec<ProfileTriggerBinding>>(arr_val.clone()) {
            return Ok(arr.into_iter().map(UserTrigger::from).collect());
        }
    }
    Err(format!("unrecognized triggers document in {}", path.display()))
}

fn read_profile_triggers(path: &Path) -> Vec<ProfileTriggerBinding> {
    read_user_triggers(path)
        .iter()
        .map(ProfileTriggerBinding::from)
        .collect()
}


fn resolve_default_gestures_path() -> PathBuf {
    let rel = CANONICAL_SOUND_GESTURES_REL_PATH;
    if let Ok(root) = std::env::var("XDIVE_ROOT") {
        let p = PathBuf::from(root).join(rel);
        if p.is_file() {
            return p;
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            if let Some(contents_dir) = exe_dir.parent() {
                let resources = contents_dir.join("Resources");
                for cand in [
                    resources.join("brain").join(rel),
                    resources.join(rel),
                    resources.join("sound-gestures.json"),
                ] {
                    if cand.is_file() {
                        return cand;
                    }
                }
            }
        }
        for anc in exe.ancestors() {
            let p = anc.join(rel);
            if p.is_file() {
                return p;
            }
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        for anc in cwd.ancestors().take(6) {
            let p = anc.join(rel);
            if p.is_file() {
                return p;
            }
        }
    }
    PathBuf::from(rel)
}

fn candidate_dylib_paths() -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Ok(p) = std::env::var("XDIVE_LIVE_AUDIO_DSP_DYLIB") {
        if !p.trim().is_empty() {
            out.push(PathBuf::from(p));
        }
    }
    let rel = "tools/capture-and-play-live-audio/do-work/rust/target/release/liblive_audio_dsp.dylib";
    if let Ok(root) = std::env::var("XDIVE_ROOT") {
        out.push(PathBuf::from(root).join(rel));
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            out.push(dir.join("liblive_audio_dsp.dylib"));
            out.push(dir.join("../Frameworks/liblive_audio_dsp.dylib"));
        }
        for anc in exe.ancestors() {
            out.push(anc.join(rel));
        }
    }
    out.push(PathBuf::from(rel));
    if let Ok(cwd) = std::env::current_dir() {
        for anc in cwd.ancestors().take(5) {
            out.push(anc.join(rel));
        }
    }
    out
}

fn slugify_id(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_us = false;
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            prev_us = false;
        } else if !prev_us && !out.is_empty() {
            out.push('_');
            prev_us = true;
        }
    }
    while out.ends_with('_') {
        out.pop();
    }
    out
}

fn quick_rms_crest(samples: &[i16]) -> (f32, f32) {
    if samples.is_empty() {
        return (0.0, 0.0);
    }
    let mut sum_sq = 0.0f64;
    let mut peak = 0.0f64;
    for &s in samples {
        let f = s as f64 / 32768.0;
        sum_sq += f * f;
        peak = peak.max(f.abs());
    }
    let rms = (sum_sq / samples.len() as f64).sqrt() as f32;
    let crest = if rms > 1e-6 { peak as f32 / rms } else { 0.0 };
    (rms, crest)
}

fn extract_pcm16_from_req(req: &Map<String, Value>) -> Result<Vec<i16>, String> {
    if let Some(b64) = req.get("pcm16_b64").and_then(|v| v.as_str()) {
        let bytes = decode_base64(b64)?;
        if bytes.len() < 2 || bytes.len() % 2 != 0 {
            return Err("pcm16_b64 must decode to an even number of bytes".to_string());
        }
        let mut samples = Vec::with_capacity(bytes.len() / 2);
        for chunk in bytes.chunks_exact(2) {
            samples.push(i16::from_le_bytes([chunk[0], chunk[1]]));
        }
        return Ok(samples);
    }
    if let Some(arr) = req
        .get("pcm16")
        .or_else(|| req.get("samples_i16"))
        .and_then(|v| v.as_array())
    {
        let mut samples = Vec::with_capacity(arr.len());
        for v in arr {
            let n = v
                .as_i64()
                .ok_or_else(|| "pcm16 array must contain integers".to_string())?;
            samples.push(n.clamp(i16::MIN as i64, i16::MAX as i64) as i16);
        }
        return Ok(samples);
    }
    Err("sound_gesture_record_sample requires `pcm16_b64` or `pcm16` array".to_string())
}

fn decode_base64(input: &str) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity((input.len() * 3) / 4);
    let mut buf: u32 = 0;
    let mut bits: u8 = 0;
    for b in input.bytes() {
        if b.is_ascii_whitespace() || b == b'=' {
            continue;
        }
        let val: u32 = match b {
            b'A'..=b'Z' => (b - b'A') as u32,
            b'a'..=b'z' => (b - b'a' + 26) as u32,
            b'0'..=b'9' => (b - b'0' + 52) as u32,
            b'+' | b'-' => 62,
            b'/' | b'_' => 63,
            _ => return Err("invalid base64 character in pcm16_b64".to_string()),
        };
        buf = (buf << 6) | val;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buf >> bits) & 0xFF) as u8);
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f64::consts::PI;

    fn make_impulse_clip(onsets_ms: &[usize], freqs_hz: &[f64], decay_ms: f64) -> Vec<i16> {
        let sr = 16_000usize;
        let total = (sr * 500) / 1000;
        let mut buf = vec![0.0f64; total];
        let decay_s = decay_ms / 1000.0;
        for &onset_ms in onsets_ms {
            let start = (sr * onset_ms) / 1000;
            let dur = ((decay_s * 5.0) * sr as f64) as usize;
            for i in 0..dur {
                let idx = start + i;
                if idx >= total {
                    break;
                }
                let t = i as f64 / sr as f64;
                let env = (-t / decay_s).exp();
                let sig: f64 = freqs_hz
                    .iter()
                    .enumerate()
                    .map(|(k, &f)| (2.0 * PI * f * t + k as f64 * 0.7).sin())
                    .sum::<f64>()
                    / freqs_hz.len() as f64;
                buf[idx] += env * sig * 0.85;
            }
        }
        buf.into_iter()
            .map(|v| (v.clamp(-1.0, 1.0) * 32767.0).round() as i16)
            .collect()
    }

    #[test]
    fn sound_gesture_manager_full_lifecycle_record_match_override_and_delete() {
        let tmp = std::env::temp_dir().join(format!(
            "xdive-sound-gestures-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();

        let mgr = SoundGestureManager::with_paths(
            resolve_default_gestures_path(),
            tmp.join("sound-gestures.json"),
            tmp.join("profile-triggers.json"),
        );

        let listed = mgr.sound_gesture_list();
        assert_eq!(listed["ok"], json!(true));
        assert!(listed["builtin_count"].as_u64().unwrap_or(0) >= 6);

        // Start 3-take recording
        let start_req = json!({
            "id": "custom_click",
            "label": "Custom click",
            "operation": "decision.confirm",
            "required_takes": 3,
            "sample_rate": 16000
        })
        .as_object()
        .unwrap()
        .clone();
        let started = mgr.handle_op("sound_gesture_record_start", &start_req).unwrap();
        assert_eq!(started["takes_recorded"], json!(0));

        // Submit 3 takes
        for gap in [180usize, 195, 175] {
            let clip = make_impulse_clip(&[40, 40 + gap], &[3300.0, 4900.0], 2.0);
            let sample_req = json!({ "pcm16": clip, "sample_rate": 16000 })
                .as_object()
                .unwrap()
                .clone();
            let res = mgr.handle_op("sound_gesture_record_sample", &sample_req).unwrap();
            assert_eq!(res["ok"], json!(true));
        }

        // Save template
        let save_req = json!({ "id": "custom_click", "operation": "decision.confirm" })
            .as_object()
            .unwrap()
            .clone();
        let saved = mgr.handle_op("sound_gesture_record_save", &save_req).unwrap();
        assert_eq!(saved["ok"], json!(true));
        assert!(tmp.join("sound-gestures.json").exists());

        // ProfileTriggers override takes priority over default action
        let triggers = vec![ProfileTriggerBinding {
            id: "t1".to_string(),
            label: "My click".to_string(),
            modality: "sound".to_string(),
            match_key: "custom_click".to_string(),
            operation: "undock".to_string(),
            enabled: true,
            custom: true,
        }];
        assert_eq!(
            mgr.resolve_operation("custom_click", Some(&triggers)).as_deref(),
            Some("undock")
        );
        assert_eq!(
            mgr.resolve_operation("single_snap", Some(&triggers)),
            None,
            "a snap does nothing until the person gives it something to do"
        );

        // If native dylib loaded, verify live 4th-take match returns SoundGestureEvent with overridden op
        if mgr.using_native_dsp_dylib() {
            let take4 = make_impulse_clip(&[40, 225], &[3320.0, 4880.0], 2.0);
            let mut matched: Option<SoundGestureEvent> = None;
            let mut ts = 0u64;
            for chunk in take4.chunks(320) {
                if let Some(ev) = mgr.process_pcm16_frame(chunk, 16_000, ts, false, Some(&triggers)) {
                    matched = Some(ev);
                    break;
                }
                ts += 20;
            }
            let silence = [0i16; 320];
            for _ in 0..20 {
                if matched.is_some() {
                    break;
                }
                if let Some(ev) = mgr.process_pcm16_frame(&silence, 16_000, ts, false, Some(&triggers)) {
                    matched = Some(ev);
                    break;
                }
                ts += 20;
            }
            let ev = matched.expect("expected 4th take to match custom_click via native dylib");
            assert_eq!(ev.template_id, "custom_click");
            assert_eq!(ev.operation, "undock");
            assert_eq!(ev.modality, "sound");
        }

        // Delete custom template
        let del_req = json!({ "id": "custom_click" }).as_object().unwrap().clone();
        let deleted = mgr.handle_op("sound_gesture_delete", &del_req).unwrap();
        assert_eq!(deleted["ok"], json!(true));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn canonical_sound_gestures_json_loads_six_builtins_on_disk_and_embedded_fallback() {
        let expected_ids = [
            "single_snap",
            "double_snap",
            "triple_clap",
            "desk_knock",
            "whistle_up",
            "whistle_down",
            "shhh",
        ];

        // 1. Resolve canonical on-disk `sound-gestures.json`
        let resolved = resolve_default_gestures_path();
        assert!(
            resolved.ends_with(CANONICAL_SOUND_GESTURES_REL_PATH),
            "expected canonical relative path suffix, got {}",
            resolved.display()
        );
        let from_disk = load_builtin_templates_from_json(&resolved);
        assert_eq!(from_disk.len(), 7);
        let disk_ids: Vec<&str> = from_disk.iter().map(|t| t.id.as_str()).collect();
        assert_eq!(disk_ids, expected_ids);
        // Verify canonical field from sound-gestures.json (shhh lasts at least half a second, longer than any "s" in speech)
        let shhh = from_disk.iter().find(|t| t.id == "shhh").unwrap();
        assert_eq!(shhh.min_duration_ms, 500);
        assert_eq!(shhh.action, "audio.mute_all");

        // 2. Fallback to compile-time `include_str!` when path is absent
        let missing = std::env::temp_dir().join("nonexistent-sound-gestures-catalog-test.json");
        let from_embedded = load_builtin_templates_from_json(&missing);
        assert_eq!(from_embedded.len(), 7);
        let emb_ids: Vec<&str> = from_embedded.iter().map(|t| t.id.as_str()).collect();
        assert_eq!(emb_ids, expected_ids);
        assert_eq!(
            from_embedded.iter().find(|t| t.id == "shhh").unwrap().min_duration_ms,
            500
        );
    }

    #[test]
    fn a_trigger_runs_the_operation_bound_to_its_phrase_or_gesture() {
        let tmp = std::env::temp_dir().join(format!("xdive-bound-op-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let file = tmp.join("triggers.json");
        let mgr = SoundGestureManager::with_paths(resolve_default_gestures_path(), tmp.join("s.json"), file.clone());
        // Pillar 3 (L244): Empty by default on fresh install — zero baked starter phrases!
        assert_eq!(mgr.bound_operation("voice_phrase", "Quiet mode."), None);
        assert_eq!(mgr.bound_operation("voice_phrase", "turn on quiet mode for me"), None);
        assert_eq!(mgr.bound_operation("hand_gesture", "open_palm"), None);
        fs::write(&file, json!([
            { "id": "a", "modality": "voice_phrase", "match_key": "Show everyone", "operation": "show_everyone", "enabled": false },
            { "id": "b", "modality": "hand_gesture", "match_key": "wrist flick", "operation": "decision.dismiss" },
            { "id": "c", "modality": "voice_phrase", "match_key": "poo-poo gaga", "operation": "call_end" },
        ]).to_string()).unwrap();
        assert_eq!(mgr.bound_operation("voice_phrase", "show everyone"), None, "switched off");
        assert_eq!(mgr.bound_operation("hand_gesture", "wrist_flick").as_deref(), Some("decision.dismiss"));
        assert_eq!(mgr.bound_operation("voice_phrase", "Poo-Poo Gaga!").as_deref(), Some("call_end"));
        assert_eq!(mgr.bound_operation("voice_phrase", "why did you say poo-poo gaga"), None, "exact match never hijacks longer sentences");
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn owner_shortcuts_manage_calls_and_rooms_without_lending_permission() {
        use crate::grants::Grant;
        use crate::socket::dispatch_op;
        let dir = std::env::temp_dir().join(format!("xdive-owner-shortcuts-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(triggers_path(&dir), json!([{
            "id": "end", "modality": "voice_phrase", "match": { "value": "End call", "mode": "exact" },
            "operations": [{ "op": "call_end", "args": {} }]
        }]).to_string()).unwrap();
        let state = ServiceState::new(crate::state::ServiceConfig {
            auto_approve_rules_path: dir.join("rules.json"),
            enable_native_engines: false,
            ..Default::default()
        });
        let (_, events) = state.subscribe_ws();
        let fire = |req: Value, client| {
            dispatch_op(&state, "trigger_fire", req.as_object().unwrap(), client, None).unwrap()["fired"] == true
        };
        let leave = json!({ "modality": "foot_pedal", "action": "call_leave", "args": { "actor_id": "peer" } });
        let open = json!({ "modality": "sound", "action": "party_set_mode:open" });
        let end = json!({ "modality": "voice_phrase", "key": "End call." });
        state.grants.set("helper", [Grant::ManageShortcuts].into());
        for action in [&leave, &open, &end] {
            assert!(!fire(action.clone(), Some("helper")), "{action}");
        }
        assert!(!state.is_mic_paused());
        assert!(fire(leave, None));
        assert!(events.try_iter().any(|raw| {
            let event: Value = serde_json::from_str(&raw).unwrap();
            event["type"] == "call:peer_left" && event["actor_id"] == "peer"
        }));
        assert!(dispatch_sound_gesture_operation(&state, "party_set_mode:open", &json!({})));
        let room = json!({ "actor_id": crate::surfaces_party::OWNER });
        let status = dispatch_op(&state, "party_status", room.as_object().unwrap(), None, None).unwrap();
        assert_eq!(status["configured_posture"], "open");
        assert!(fire(end, None));
        assert!(state.is_mic_paused());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn dispatch_sound_gesture_operation_handles_standard_and_custom_open_data_ops() {
        let tmp = std::env::temp_dir().join(format!(
            "xdive-sound-gesture-dispatch-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();

        let mut cfg = crate::state::ServiceConfig::default();
        cfg.socket_path = tmp.join("control.sock");
        cfg.auto_approve_rules_path = tmp.join("auto-approve-rules.json");
        cfg.enable_native_engines = false;
        let state = std::sync::Arc::new(ServiceState::new(cfg));
        let (ws_id, ws_rx) = state.subscribe_ws();

        let drain_ws = || -> Vec<Value> {
            let mut out = Vec::new();
            while let Ok(raw) = ws_rx.try_recv() {
                if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                    out.push(v);
                }
            }
            out
        };

        // Empty / malformed ops return false
        assert!(!dispatch_sound_gesture_operation(&state, "", &json!({})));
        assert!(!dispatch_sound_gesture_operation(&state, "   ", &json!({})));
        assert!(!dispatch_sound_gesture_operation(
            &state,
            "trigger_chrome_op:",
            &json!({})
        ));

        // 1. approve_pending resolves a pending ServiceState decision
        let dec1 = json!({
            "decision_id": "dec:sound-approve-1",
            "title": "Run build",
            "summary": "Approve sound gesture test"
        })
        .as_object()
        .unwrap()
        .clone();
        state.put_decision(&dec1).unwrap();
        let _ = drain_ws();
        // A key press sounds like a snap, so the shipped sounds never approve anything.
        for op in ["approve_pending", "decision.approve", "decision.confirm"] {
            assert!(!dispatch_sound_gesture_operation(&state, op, &json!({ "modality": "sound", "kind": "builtin" })));
        }
        assert_eq!(state.list_decisions(Some("pending"))["decisions"].as_array().unwrap().len(), 1);
        let _ = drain_ws();
        assert!(dispatch_sound_gesture_operation(
            &state,
            "approve_pending",
            &json!({ "verdict": "approve" })
        ));
        let pending_after_approve = state.list_decisions(Some("pending"));
        assert_eq!(
            pending_after_approve["decisions"].as_array().unwrap().len(),
            0
        );
        let evs = drain_ws();
        assert!(evs.iter().any(|e| e["type"] == "decision:resolved"));
        assert!(evs.iter().any(|e| {
            e["type"] == "sound_gesture:operation"
                && e["operation"] == "approve_pending"
                && e["resolved_decision_id"] == "dec:sound-approve-1"
        }));

        // 2. reject_pending dismisses a pending ServiceState decision
        let dec2 = json!({
            "decision_id": "dec:sound-reject-2",
            "title": "Delete cache",
            "summary": "Reject sound gesture test"
        })
        .as_object()
        .unwrap()
        .clone();
        state.put_decision(&dec2).unwrap();
        let _ = drain_ws();
        assert!(dispatch_sound_gesture_operation(
            &state,
            "reject_pending",
            &json!({})
        ));
        let pending_after_reject = state.list_decisions(Some("pending"));
        assert_eq!(
            pending_after_reject["decisions"].as_array().unwrap().len(),
            0
        );
        let evs = drain_ws();
        assert!(evs.iter().any(|e| e["type"] == "decision:resolved"));
        assert!(evs.iter().any(|e| {
            e["type"] == "sound_gesture:operation"
                && e["operation"] == "reject_pending"
                && e["resolved_decision_id"] == "dec:sound-reject-2"
        }));

        // 3. stop_speaking cancels voice turns & emits sound_gesture:operation
        assert!(dispatch_sound_gesture_operation(
            &state,
            "stop_speaking",
            &json!({})
        ));
        let evs = drain_ws();
        assert!(evs.iter().any(|e| {
            e["type"] == "sound_gesture:operation"
                && e["operation"] == "stop_speaking"
                && e["stopped_speaking"] == json!(true)
        }));

        // 4. toggle_live emits trigger.operation("toggle_live")
        assert!(dispatch_sound_gesture_operation(
            &state,
            "toggle_live",
            &json!({ "source": "desk_knock" })
        ));
        let evs = drain_ws();
        assert!(evs.iter().any(|e| {
            e["type"] == "trigger.operation" && e["operation"] == "toggle_live"
        }));

        // 5. freedom_pause engages & toggles safety kill switch + broadcasts safety:kill-switch
        assert!(dispatch_sound_gesture_operation(
            &state,
            "freedom_pause",
            &json!({ "engaged": true, "reason": "triple_clap" })
        ));
        {
            let store = state.screen_safety_store().read().unwrap();
            assert_eq!(store.kill_switch["engaged"], json!(true));
            assert_eq!(store.kill_switch["reason"], json!("triple_clap"));
        }
        let evs = drain_ws();
        assert!(evs.iter().any(|e| {
            e["type"] == "safety:kill-switch" && e["kill_switch"]["engaged"] == json!(true)
        }));
        assert!(dispatch_sound_gesture_operation(
            &state,
            "freedom_pause",
            &json!({})
        ));
        {
            let store = state.screen_safety_store().read().unwrap();
            assert_eq!(store.kill_switch["engaged"], json!(false));
        }
        let _ = drain_ws();

        // 6. trigger_chrome_op:<op> strips prefix and broadcasts open chrome trigger.operation
        assert!(dispatch_sound_gesture_operation(
            &state,
            "trigger_chrome_op:undock",
            &json!({ "anchor": "floating" })
        ));
        let evs = drain_ws();
        assert!(evs.iter().any(|e| {
            e["type"] == "trigger.operation"
                && e["operation"] == "undock"
                && e["args"]["anchor"] == "floating"
        }));

        // 7. Arbitrary custom open-DATA operation string (ZERO closed enums)
        assert!(dispatch_sound_gesture_operation(
            &state,
            "custom.macro.focus_ci_panel",
            &json!({ "workspace": "xdive", "priority": 1 })
        ));
        let evs = drain_ws();
        assert!(evs.iter().any(|e| {
            e["type"] == "trigger.operation"
                && e["operation"] == "custom.macro.focus_ci_panel"
                && e["args"]["workspace"] == "xdive"
        }));
        assert!(evs.iter().any(|e| {
            e["type"] == "sound_gesture:operation"
                && e["operation"] == "custom.macro.focus_ci_panel"
                && e["dispatched_via"] == "open_trigger_operation"
        }));

        state.unsubscribe_ws(ws_id);
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn gesture_pool_list_install_pack_and_practice_match_work_zero_code() {
        let tmp = std::env::temp_dir().join(format!(
            "xdive-gesture-pool-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();

        let mgr = SoundGestureManager::with_paths(
            resolve_default_gestures_path(),
            tmp.join("sound-gestures.json"),
            tmp.join("profile-triggers.json"),
        );

        // 1. Canonical pool loads multiple whistles, snaps, hands, eyes, and head templates
        let pool = mgr.handle_op("gesture_pool_list", &Map::new()).unwrap();
        assert_eq!(pool["ok"], json!(true));
        let templates = pool["templates"].as_array().unwrap();
        assert!(templates.len() >= 20, "expected >= 20 pool templates, got {}", templates.len());
        assert!(templates.iter().any(|t| t["id"] == "whistle_up"));
        assert!(templates.iter().any(|t| t["id"] == "whistle_down"));
        assert!(templates.iter().any(|t| t["id"] == "double_snap"));
        assert!(templates.iter().any(|t| t["id"] == "pinch"));
        assert!(templates.iter().any(|t| t["id"] == "head_nod_yes"));

        // 2. Install an unseen drop-in pack with BOTH an inline acoustic_spec AND an unseen modality ("watch")
        let install_req = json!({
            "pack_id": "cafe-rituals",
            "title": "Cafe rituals",
            "summary": "Quiet signals for working in a cafe",
            "templates": [
                {
                    "id": "soft_bell_chirp",
                    "title": "Soft chirp",
                    "cue": "Short gentle upward whistle",
                    "use_for": "Open the message box quietly from a coffee shop.",
                    "modality": "sound",
                    "default_action": "coordinator.focus",
                    "acoustic_spec": {
                        "pulse_count": 0,
                        "min_centroid_hz": 1200.0,
                        "max_centroid_hz": 4400.0,
                        "min_crest": 1.1,
                        "min_duration_ms": 220,
                        "min_tonality": 8.0,
                        "min_pitch_delta_hz": 120.0,
                        "cooldown_ms": 500
                    }
                },
                {
                    "id": "watch_double_pinch",
                    "title": "Watch double tap",
                    "cue": "Tap thumb and index twice on your watch hand",
                    "use_for": "Approve a pending card while walking.",
                    "modality": "watch",
                    "default_action": "approve_pending"
                }
            ]
        })
        .as_object()
        .unwrap()
        .clone();
        let installed = mgr.handle_op("gesture_pool_install_pack", &install_req).unwrap();
        assert_eq!(installed["ok"], json!(true));
        assert_eq!(installed["pack_id"], json!("cafe_rituals"));
        assert_eq!(installed["template_count"], json!(2));
        assert!(tmp.join("gesture-packs/cafe_rituals.json").is_file());

        // 3. Hot-reloaded pool immediately exposes both the unseen sound template and unseen "watch" modality
        let after = mgr.handle_op("gesture_pool_list", &Map::new()).unwrap();
        let after_templates = after["templates"].as_array().unwrap();
        assert!(after_templates.iter().any(|t| t["id"] == "soft_bell_chirp" && t["pack_id"] == "cafe_rituals"));
        assert!(after_templates.iter().any(|t| t["id"] == "watch_double_pinch" && t["modality"] == "watch"));

        // 4. Practice match detects rising vs falling whistle safely (when native DSP dylib is loaded)
        let make_chirp = |f0: f64, f1: f64, ms: usize| -> Vec<i16> {
            let sr = 16_000usize;
            let n = (sr * ms) / 1000;
            let mut phase = 0.0f64;
            (0..n)
                .map(|i| {
                    let frac = i as f64 / n.max(1) as f64;
                    let freq = f0 + (f1 - f0) * frac;
                    phase += 2.0 * PI * freq / sr as f64;
                    (phase.sin() * 0.72 * 32767.0).round() as i16
                })
                .collect()
        };
        if mgr.using_native_dsp_dylib() {
            let down_clip = make_chirp(2400.0, 1500.0, 420);
            let req = json!({ "pcm16": down_clip, "sample_rate": 16000, "target_id": "whistle_down" })
                .as_object()
                .unwrap()
                .clone();
            let res = mgr.handle_op("sound_gesture_practice_match", &req).unwrap();
            assert_eq!(res["ok"], json!(true));
            assert_eq!(res["matched"], json!(true), "whistle_down should match falling chirp: {res:?}");
            assert_eq!(res["matched_target"], json!(true));
            assert_eq!(res["template_id"], json!("whistle_down"));

            // Rising chirp must match soft_bell_chirp (installed dynamically from pack!)
            let up_clip = make_chirp(1500.0, 2400.0, 420);
            let req_pack = json!({ "pcm16": up_clip, "sample_rate": 16000, "target_id": "soft_bell_chirp" })
                .as_object()
                .unwrap()
                .clone();
            let res_pack = mgr.handle_op("sound_gesture_practice_match", &req_pack).unwrap();
            assert_eq!(res_pack["matched"], json!(true), "pack template should match rising chirp: {res_pack:?}");
            assert_eq!(res_pack["template_id"], json!("soft_bell_chirp"));
        }

        let _ = fs::remove_dir_all(&tmp);
    }
}
