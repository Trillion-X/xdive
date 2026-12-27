//! Native Pure-Rust Voice Hot Path (`crates/xdive-daemon/src/voice/`).
//!
//! Replaces the 1.17 GB Python `:8767` `/v1/session` voice brain with in-process Rust:
//! - `audio_capture`: 13-byte `MediaFrame` codec, `AudioRingBuffer`, `liblive_audio_dsp.dylib` DSP, `ort` Silero VAD, barge-in
//! - `ring_buffer`: Zero-copy power-of-two `AudioRingBuffer` (262,144 × i16, 512 KB)
//! - `stt_registry`: Engine-agnostic Open-DATA `SttRegistry` (`voice-engines.json`, fail-closed SPDX gate)
//! - `smart_turn`: Smart Turn v3.2 semantic EOT ONNX scorer (`silence_floor_ms: 600` + prosodic fallback)
//! - `clause_fsm`: Dual-clock `ClauseBoundaryFsm` + Pattern 65 speculative taint & rollback ledger
//! - `kaldi_fbank`: Pure-Rust FFT + 80-bin Kaldi Fbank (WeSpeaker) + 128-bin NeMo log-mel (Parakeet)
//! - `speaker_gate`: WeSpeaker ONNX + `libspeaker_attribution.dylib` voiceprint gate (sticky epoch cache)
//! - `parakeet_stt`: Parakeet TDT 0.6B v3 ONNX (`ort`, INT8-first, zero per-step clones)
//! - `turn_pipeline`: `potion32m_pure_turn.onnx` (`memmap2` safetensors) + `libturn_router.dylib` + dual-clock profile
//! - `fast_reply`: Direct peer utterance dispatch + optional local TTS playback
//! - `thinks_with`: Where the voice's own answers come from: the model on this Mac or the one that is picked
//! - `session_ws`: Full 46-event `Protocol.swift` `/v1/session` WebSocket server

pub mod audio_capture;
pub mod clause_fsm;
pub mod fast_reply;
pub mod kaldi_fbank;
pub mod model_files;
pub mod names;
pub mod own_voice;
pub mod own_voice_echo;
pub mod own_voice_level;
pub mod parakeet_stt;
pub mod ring_buffer;
pub(crate) mod room;
pub mod session_ws;
pub mod smart_turn;
pub mod speaker_gate;
pub mod stt_registry;
pub mod thinks_with;
pub mod turn_pipeline;

use crate::state::DaemonState;
use crate::voice::audio_capture::SileroVadModel;
use crate::voice::fast_reply::{
    default_coordinator_config_path, is_loopback_url_reachable, merge_coordinator_config_at,
    read_coordinator_config_at, validate_tts_url, FastReplyClient, FastReplyConfig,
};
use crate::voice::own_voice_echo::TtsEchoTracker;
use crate::voice::parakeet_stt::{ParakeetSttEngine, SttResult};
use crate::voice::smart_turn::SmartTurnOnnxScorer;
use crate::voice::speaker_gate::{SpeakerGateDecision, SpeakerGateEngine};
use crate::voice::stt_registry::{EarlybirdSidecarAdapter, FluidAudioCoreMlAdapter, SttRegistry};
use crate::voice::turn_pipeline::{
    load_ai_interruption_modes, load_turn_release_profile, resolve_ai_interruption_mode,
    AiInterruptionModePolicy, PotionTurnClassifier, TurnReleaseProfile,
};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, RwLock};
use std::time::{Duration, Instant};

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
    let installed = model_files::models_dir().join("silero-vad/model.onnx");
    if installed.is_file() {
        return Some(installed);
    }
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

/// Something that stays from the moment its file is here. Until then it is looked for every few seconds, never for every piece of sound.
struct OnceHere<T>(Mutex<Option<(Arc<T>, Option<Instant>)>>);

impl<T> Default for OnceHere<T> {
    fn default() -> Self {
        Self(Mutex::default())
    }
}

impl<T> OnceHere<T> {
    fn get(&self, is_here: impl Fn(&T) -> bool, find: impl FnOnce() -> T) -> Arc<T> {
        let mut kept = self.0.lock().unwrap_or_else(|held| held.into_inner());
        if let Some((it, _)) = kept.as_ref().filter(|(_, looked)| looked.is_none_or(|at| at.elapsed() < Duration::from_secs(5))) {
            return Arc::clone(it);
        }
        let it = Arc::new(find());
        *kept = Some((Arc::clone(&it), (!is_here(&it)).then(Instant::now)));
        it
    }

    fn so_far(&self) -> Option<Arc<T>> {
        self.0.lock().unwrap_or_else(|held| held.into_inner()).as_ref().map(|(it, _)| Arc::clone(it))
    }
}

#[derive(Debug, Clone)]
pub struct HeardUtterance {
    pub text: String,
    /// Whom it is for. Nobody named: the first one who listens.
    pub target_actors: Vec<String>,
    /// Those of them who have not heard it yet.
    waits_for: Vec<String>,
    pub ts_ms: i64,
    /// Which one it was. Two can come in the same moment.
    number: u64,
}

impl HeardUtterance {
    /// It stands in this message, and they don't have it yet. "ok" doesn't stand in "Look at this book". A message leaves out empty lines
    /// and cuts a very long one short, so only the words count, and of a long line its beginning.
    fn is_new_in(&self, message: &str, who: &str) -> bool {
        let words = |text: &str| text.split_whitespace().collect::<Vec<_>>().join(" ");
        let (message, line) = (words(message), words(&self.text));
        let begins = line.char_indices().nth(400).map_or(&line[..], |(at, _)| &line[..at]);
        let ends_here = |beside: Option<char>| !beside.is_some_and(char::is_alphanumeric);
        let is_all_of_it = |at: usize| ends_here(message[..at].chars().next_back()) && (begins.len() < line.len() || ends_here(message[at + begins.len()..].chars().next()));
        self.waits_for.iter().any(|other| other.eq_ignore_ascii_case(who)) && message.match_indices(begins).any(|(at, _)| is_all_of_it(at))
    }
}

#[derive(Default)]
struct HeardLines {
    lines: VecDeque<HeardUtterance>,
    /// Everybody who listens now, by their names. Each gets one line.
    listening: Vec<(u64, Vec<String>)>,
    count: u64,
}

fn is_one_of(names: &[String], who: &str) -> bool {
    names.iter().any(|name| name.eq_ignore_ascii_case(who))
}

/// Embedded `tts-engines.json` loaded directly from Open-DATA source of truth (zero inline copy).
pub const EMBEDDED_FALLBACK_TTS_ENGINES_JSON: &str =
    include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/tts-engines.json");

/// Embedded `voice-engines.json` loaded directly from Open-DATA source of truth (zero inline copy).
pub const EMBEDDED_FALLBACK_VOICE_ENGINES_JSON: &str =
    include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/voice-engines.json");

pub fn custom_voice_engines_path_for(config_path: &Path) -> PathBuf {
    config_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("custom-voice-engines.json")
}

fn read_custom_voice_engines_overlay(path: &Path) -> Value {
    fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .filter(|v| v.is_object())
        .unwrap_or_else(|| json!({ "stt_engines": [], "tts_engines": [], "voice_engines": [] }))
}

fn voice_file_bytes(path: &Path) -> Result<Option<Vec<u8>>, String> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound && !path.is_symlink() => Ok(None),
        Err(e) => Err(format!("read {}: {e}", path.display())),
    }
}

fn keep_copy(path: &Path, bytes: &[u8], suffix: &str) -> Result<PathBuf, String> {
    use std::io::{ErrorKind, Write};
    use std::os::unix::fs::OpenOptionsExt;

    let mut number = 1;
    loop {
        let mut name = path.as_os_str().to_owned();
        name.push(suffix);
        if number > 1 || suffix == ".unreadable" {
            name.push(format!("-{number}"));
        }
        let copy = PathBuf::from(name);
        let mut file = match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&copy)
        {
            Ok(file) => file,
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                number += 1;
                continue;
            }
            Err(e) => return Err(format!("create {}: {e}", copy.display())),
        };
        if let Err(e) = file.write_all(bytes).and_then(|_| file.sync_all()) {
            let _ = fs::remove_file(&copy);
            return Err(format!("save {}: {e}", copy.display()));
        }
        return Ok(copy);
    }
}

/// Only a missing file or one kept safely beside it can start over empty.
fn settings_for_write(path: &Path) -> Result<Map<String, Value>, String> {
    let Some(bytes) = voice_file_bytes(path)? else {
        return Ok(Map::new());
    };
    if let Ok(Value::Object(settings)) = serde_json::from_slice(&bytes) {
        return Ok(settings);
    }
    keep_copy(path, &bytes, ".unreadable")?;
    Ok(Map::new())
}

// The overlay belongs to all runtimes, including the startup migration.
static CUSTOM_ENGINES_WRITE: Mutex<()> = Mutex::new(());

fn write_custom_voice_engines_overlay(path: &Path, doc: &Value) -> Result<(), String> {
    settings_for_write(path)?;
    save_overlay(path, doc)
}

fn save_overlay(path: &Path, doc: &Value) -> Result<(), String> {
    let encoded = serde_json::to_string_pretty(doc)
        .map_err(|e| format!("serialize custom-voice-engines.json: {e}"))?;
    crate::harness_attach::atomic_write_text(path, &format!("{encoded}\n"), 0o600)
}

fn merge_engine_array_by_id(base: &mut Vec<Value>, extras: &[Value]) {
    for extra in extras {
        let Some(id) = extra.get("id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) else {
            continue;
        };
        if let Some(pos) = base
            .iter()
            .position(|row| row.get("id").and_then(|v| v.as_str()) == Some(id))
        {
            base[pos] = extra.clone();
        } else {
            base.push(extra.clone());
        }
    }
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

pub fn load_voice_engines_manifest(roots: &[PathBuf], custom_path: &Path) -> Value {
    let mut base = find_voice_engines_json(roots)
        .and_then(|p| fs::read_to_string(&p).ok())
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .filter(|v| v.get("engines").and_then(|e| e.as_array()).is_some())
        .unwrap_or_else(|| {
            serde_json::from_str(EMBEDDED_FALLBACK_VOICE_ENGINES_JSON)
                .unwrap_or_else(|_| json!({ "engines": [], "stt_engines": [] }))
        });
    let overlay = read_custom_voice_engines_overlay(custom_path);
    if let (Some(arr), Some(extras)) = (
        base.get_mut("engines").and_then(|v| v.as_array_mut()),
        overlay.get("voice_engines").and_then(|v| v.as_array()),
    ) {
        merge_engine_array_by_id(arr, extras);
    }
    if let (Some(arr), Some(extras)) = (
        base.get_mut("stt_engines").and_then(|v| v.as_array_mut()),
        overlay.get("stt_engines").and_then(|v| v.as_array()),
    ) {
        merge_engine_array_by_id(arr, extras);
    }
    base
}

pub fn find_tts_engines_json(roots: &[PathBuf]) -> Option<PathBuf> {
    if let Ok(env_p) = std::env::var("XDIVE_TTS_ENGINES_JSON") {
        let p = PathBuf::from(env_p.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    for root in roots {
        for rel in [
            "tools/talk-to-my-ais-by-voice/read-data/tts-engines.json",
            "Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/tts-engines.json",
        ] {
            let p = root.join(rel);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

pub(crate) const RETIRED_TTS: &str = "system-say";

fn default_tts_engine(manifest: &Value) -> &Value {
    let policy = &manifest["default_selection_policy"];
    let id = policy["desktop_macos_arm64"].as_str().or(policy["fallback_engine_id"].as_str()).unwrap_or("kokoro-82m");
    find_tts_engine_entry(manifest, id).unwrap_or(&Value::Null)
}

fn load_tts_engines_manifest_with_custom(roots: &[PathBuf], custom_path: &Path) -> Value {
    let mut base = find_tts_engines_json(roots)
        .and_then(|p| fs::read_to_string(&p).ok())
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .filter(|v| v.get("engines").and_then(|e| e.as_array()).is_some())
        .unwrap_or_else(|| {
            serde_json::from_str(EMBEDDED_FALLBACK_TTS_ENGINES_JSON)
                .unwrap_or_else(|_| json!({ "engines": [] }))
        });
    let overlay = read_custom_voice_engines_overlay(custom_path);
    if let (Some(arr), Some(extras)) = (
        base.get_mut("engines").and_then(|v| v.as_array_mut()),
        overlay.get("tts_engines").and_then(|v| v.as_array()),
    ) {
        merge_engine_array_by_id(arr, extras);
    }
    if let Some(rows) = base["engines"].as_array_mut() {
        rows.retain(|row| row["id"] != RETIRED_TTS && row["protocol"] != "native_macos_say");
    }
    base
}

/// Nothing in this row leads to another computer. It looks at every word of it, because an address can stand under any name.
fn all_on_this_mac(row: &Value) -> bool {
    match row {
        Value::String(text) => !text.contains("://") || is_on_this_mac(text),
        Value::Array(rows) => rows.iter().all(all_on_this_mac),
        Value::Object(fields) => {
            // An address is one with or without "https://" in front.
            let is_address = |name: &str| name.ends_with("url") || name.ends_with("endpoint");
            fields.iter().all(|(name, it)| all_on_this_mac(it) && (!is_address(name) || it.as_str().is_none_or(|text| text.trim().is_empty() || is_on_this_mac(text))))
                && fields.get("requires_explicit_user_pick") != Some(&Value::Bool(true))
        }
        _ => true,
    }
}

fn is_on_this_mac(address: &str) -> bool {
    parse_address(address).is_some_and(|it| crate::endpoint_cfg::is_loopback_host(&it.host))
}

/// The address of a live engine starts with ws, and says the same as one that starts with http.
fn parse_address(address: &str) -> Option<crate::endpoint_cfg::ParsedUrl> {
    let address = address.trim();
    let as_http = address.strip_prefix("ws").filter(|rest| rest.starts_with("://") || rest.starts_with("s://")).map(|rest| format!("http{rest}"));
    crate::endpoint_cfg::parse_http_or_https_url(as_http.as_deref().unwrap_or(address))
}

/// Who gets the person's voice from this live engine, by the name they know. None: it stays on this Mac.
fn who_gets_the_voice(engine: &Value) -> Option<String> {
    if engine["requires_explicit_user_pick"] == true {
        let name = engine["display_name"].as_str().or(engine["id"].as_str()).unwrap_or_default();
        return Some(thinks_with::company(engine["provider"].as_str().unwrap_or_default()).unwrap_or_else(|| name.split(" (").next().unwrap_or(name).to_string()));
    }
    let addresses = ["base_url", "default_endpoint", "endpoint", "url"].into_iter().filter_map(|key| engine[key].as_str());
    addresses.filter_map(parse_address).find(|it| !crate::endpoint_cfg::is_loopback_host(&it.host)).map(|it| format!("your server at {}", it.host))
}

fn find_tts_engine_entry<'a>(manifest: &'a Value, engine_id: &str) -> Option<&'a Value> {
    manifest
        .get("engines")
        .and_then(|v| v.as_array())
        .and_then(|arr| {
            arr.iter().find(|e| {
                e.get("id").and_then(|v| v.as_str()) == Some(engine_id)
                    && e.get("enabled").and_then(|b| b.as_bool()).unwrap_or(true)
            })
        })
}

fn speech_enabled(cfg: &Value) -> bool {
    cfg["muted"] != true && cfg.get("speak_replies").or_else(|| cfg.get("tts_enabled")).and_then(Value::as_bool).unwrap_or(false)
}

fn should_prepare_thinker(cfg: &Value) -> bool {
    speech_enabled(cfg) && cfg["thinks_with"].is_null()
}

#[test]
fn only_the_chosen_thinker_gets_ready_while_speech_is_on() {
    assert!(should_prepare_thinker(&json!({"speak_replies": true})));
    for cfg in [json!({}), json!({"speak_replies": false}), json!({"speak_replies": true, "muted": true}),
                json!({"speak_replies": true, "thinks_with": "other:one"})] {
        assert!(!should_prepare_thinker(&cfg));
    }
}

/// Shared voice runtime owned by `DaemonState`, lazily loading ONNX sessions on first use
/// so daemon boot stays < 25 ms while keeping steady-state inference warm in-process.
pub struct VoiceRuntime {
    pub(crate) this_mac: Arc<crate::litert_coreai::LiteRtHandle>,
    discovery_roots: Vec<PathBuf>,
    config_path: PathBuf,
    tts_echo: Arc<TtsEchoTracker>,
    fast_reply: RwLock<Arc<FastReplyClient>>,
    ai_interruption_mode: RwLock<AiInterruptionModePolicy>,
    voice_stack_gen: AtomicU64,
    silero: OnceLock<Arc<SileroVadModel>>,
    stt_registry: OnceLock<Arc<SttRegistry>>,
    smart_turn: OnceHere<SmartTurnOnnxScorer>,
    earlybird_sidecar: OnceLock<Option<Arc<EarlybirdSidecarAdapter>>>,
    potion: OnceLock<Option<Arc<PotionTurnClassifier>>>,
    speaker_gate: OnceHere<SpeakerGateEngine>,
    active_sessions: Mutex<HashSet<String>>,
    heard: Mutex<HeardLines>,
    spoken_problems: Mutex<HashMap<&'static str, Instant>>,
    /// Rings when a line comes, for those who listen.
    heard_bell: Condvar,
}

impl VoiceRuntime {
    pub fn new(discovery_roots: Vec<PathBuf>, tts_echo: Arc<TtsEchoTracker>) -> Self {
        Self::new_with_config_path(discovery_roots, tts_echo, default_coordinator_config_path())
    }

    pub fn new_with_config_path(
        discovery_roots: Vec<PathBuf>,
        tts_echo: Arc<TtsEchoTracker>,
        config_path: PathBuf,
    ) -> Self {
        thinks_with::bring_earlier_servers(&config_path);
        let mut cfg_val = read_coordinator_config_at(&config_path);
        let tts_manifest = load_tts_engines_manifest_with_custom(&discovery_roots, &custom_voice_engines_path_for(&config_path));
        if cfg_val["tts_engine_id"] == RETIRED_TTS || cfg_val["tts_backend"] == "native_macos_say" || cfg_val["tts_backend"] == "system_say" {
            let default = default_tts_engine(&fast_reply::embedded_tts_engines_manifest()).clone();
            let patch = Map::from_iter([
                ("tts_engine_id".to_string(), default["id"].clone()),
                ("tts_backend".to_string(), json!(fast_reply::TTS_BACKEND)),
                ("tts_url".to_string(), default["default_base_url"].clone()),
                ("tts_voice".to_string(), default["default_voice"].clone()),
            ]);
            cfg_val = merge_coordinator_config_at(&config_path, &patch).unwrap_or_else(|_| {
                cfg_val.as_object_mut().unwrap().extend(patch);
                cfg_val
            });
        }
        let mut fr_cfg = FastReplyConfig::default();
        if let Some(url) = cfg_val["tts_url"].as_str().or_else(|| {
            let entry = find_tts_engine_entry(&tts_manifest, cfg_val["tts_engine_id"].as_str()?)?;
            entry["default_base_url"].as_str()
        }) {
            fr_cfg.kokoro_url = url.trim().trim_end_matches('/').to_string();
        }
        if let Some(v) = cfg_val
            .get("tts_voice")
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            fr_cfg.default_voice = v.to_string();
        }
        if let Some(tone) = cfg_val
            .get("tts_tone")
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            fr_cfg.tts_tone = tone.to_string();
        }
        if let Some(lang) = cfg_val
            .get("tts_language")
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            fr_cfg.tts_language = lang.to_string();
        }
        let requested_mode = cfg_val
            .get("ai_interruption_mode")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let initial_mode = resolve_ai_interruption_mode(&discovery_roots, requested_mode);
        let fast_reply = Arc::new(FastReplyClient::new_with_echo(fr_cfg, Arc::clone(&tts_echo)));
        let runtime = Self {
            this_mac: Arc::new(crate::litert_coreai::LiteRtHandle::discover()),
            discovery_roots,
            config_path,
            tts_echo,
            fast_reply: RwLock::new(fast_reply),
            ai_interruption_mode: RwLock::new(initial_mode),
            voice_stack_gen: AtomicU64::new(1),
            silero: OnceLock::new(),
            stt_registry: OnceLock::new(),
            smart_turn: OnceHere::default(),
            earlybird_sidecar: OnceLock::new(),
            potion: OnceLock::new(),
            speaker_gate: OnceHere::default(),
            active_sessions: Mutex::new(HashSet::new()),
            heard: Mutex::default(),
            spoken_problems: Mutex::default(),
            heard_bell: Condvar::new(),
        };
        runtime.prepare_thinker(&cfg_val);
        runtime
    }

    fn prepare_thinker(&self, settings: &Value) {
        if should_prepare_thinker(settings) {
            self.this_mac.prepare();
        }
    }

    /// The visible record is unconditional. Reserve just the spoken reminder,
    /// across all sessions and even if the voice is reconfigured in between.
    fn first_reminder(&self, cause: &'static str, now: Instant) -> bool {
        let mut spoken = self.spoken_problems.lock().unwrap_or_else(|e| e.into_inner());
        if spoken.get(cause).is_some_and(|at| now.saturating_duration_since(*at) < Duration::from_secs(60)) {
            return false;
        }
        spoken.insert(cause, now);
        true
    }

    pub fn coordinator_config_path(&self) -> &Path {
        &self.config_path
    }

    pub fn voice_stack_gen(&self) -> u64 {
        self.voice_stack_gen.load(Ordering::Acquire)
    }

    pub fn active_ai_interruption_mode(&self) -> AiInterruptionModePolicy {
        self.ai_interruption_mode
            .read()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn tts_echo(&self) -> &Arc<TtsEchoTracker> {
        &self.tts_echo
    }

    pub fn fast_reply(&self) -> Arc<FastReplyClient> {
        self.fast_reply
            .read()
            .map(|g| Arc::clone(&g))
            .unwrap_or_else(|_| Arc::new(FastReplyClient::from_env_with_echo(Arc::clone(&self.tts_echo))))
    }

    pub fn turn_profile(&self) -> TurnReleaseProfile {
        let mut prof = load_turn_release_profile(&self.discovery_roots, None);
        prof.ai_interruption_mode = self.active_ai_interruption_mode();
        prof.stay_quiet_policy.quiet_for_viewers = fs::read_to_string(self.config_path.with_file_name("capabilities-settings.json"))
            .ok()
            .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
            .and_then(|saved| saved.get("livestream_camera_quiet_mode").and_then(Value::as_bool))
            .unwrap_or(true);
        prof
    }

    /// Return the full Open-DATA Voice & Ears Stack snapshot (`GET /api/voice-stack`).
    pub fn voice_stack_status(&self) -> Value {
        let custom_path = custom_voice_engines_path_for(&self.config_path);
        let reg = self.stt_registry();
        let _ = reg.reload_if_changed();
        let stt_engines = reg.catalog_entries_json();

        let voice_manifest = load_voice_engines_manifest(&self.discovery_roots, &custom_path);
        let voice_engines: Vec<Value> = voice_manifest
            .get("engines")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter(|e| e.get("enabled").and_then(|b| b.as_bool()).unwrap_or(true))
                    .map(|e| {
                        let id = e.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
                        let display = e
                            .get("display_name")
                            .or_else(|| e.get("label"))
                            .and_then(|v| v.as_str())
                            .unwrap_or(&id)
                            .to_string();
                        json!({
                            "id": id,
                            "label": e.get("label").and_then(|v| v.as_str()).unwrap_or(&display),
                            "display_name": display,
                            "provider": e.get("provider").cloned().unwrap_or_else(|| json!("local")),
                            "wire_dialect": e.get("wire_dialect").cloned().unwrap_or_else(|| json!("local_cascade_inproc")),
                            "transport_adapter_id": e.get("transport_adapter_id").cloned().unwrap_or(Value::Null),
                            "billing_tier": e.get("billing_tier").cloned().unwrap_or_else(|| json!("free_local")),
                            "base_url": e.get("base_url").cloned().unwrap_or(Value::Null),
                            "model": e.get("model").or_else(|| e.get("default_model")).cloned().unwrap_or(Value::Null),
                            "status": e.get("status").cloned().unwrap_or_else(|| json!("available")),
                            "missing": crate::state::DaemonState::voice_engine_missing(e),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();

        let tts_manifest = load_tts_engines_manifest_with_custom(&self.discovery_roots, &custom_path);
        let default_tts_id = default_tts_engine(&tts_manifest)["id"].as_str().unwrap_or_default().to_string();
        let cfg = read_coordinator_config_at(&self.config_path);
        let fr = self.fast_reply();

        let active_stt_id = reg.active_engine_id();
        let active_tts_id = cfg
            .get("tts_engine_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(String::from)
            .unwrap_or(default_tts_id);
        let tts_engines: Vec<Value> = tts_manifest
            .get("engines")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter(|e| e.get("enabled").and_then(|b| b.as_bool()).unwrap_or(true))
                    .map(|e| {
                        let id = e.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
                        let raw_display = e
                            .get("display_name")
                            .and_then(|v| v.as_str())
                            .unwrap_or(&id);
                        let label = e
                            .get("label")
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .unwrap_or_else(|| {
                                let d = raw_display.trim();
                                if d.is_empty() { id.as_str() } else { d }
                            })
                            .to_string();
                        let protocol = e
                            .get("protocol")
                            .and_then(|v| v.as_str())
                            .unwrap_or("openai_audio_speech");
                        let default_base_url = e
                            .get("default_base_url")
                            .and_then(|v| v.as_str())
                            .map(String::from);
                        let url = if id == active_tts_id { Some(fr.config.kokoro_url.as_str()) } else { default_base_url.as_deref() };
                        let available = url.filter(|url| is_loopback_url_reachable(url, 15));
                        let reachable = available.is_some();
                        let live_voices = available.map(fast_reply::fetch_voices_from_base_url).unwrap_or_default();
                        let voices = if !live_voices.is_empty() {
                            Value::Array(
                                live_voices
                                    .iter()
                                    .filter_map(|row| row.get("id").cloned())
                                    .collect(),
                            )
                        } else {
                            e.get("voices").cloned().unwrap_or_else(|| json!([]))
                        };
                        let default_voice = if !live_voices.is_empty() {
                            let configured_def = e
                                .get("default_voice")
                                .and_then(|v| v.as_str())
                                .unwrap_or("");
                            fast_reply::resolve_offered_voice(configured_def, &live_voices)
                                .map(Value::String)
                                .unwrap_or_else(|| e.get("default_voice").cloned().unwrap_or(Value::Null))
                        } else {
                            e.get("default_voice").cloned().unwrap_or(Value::Null)
                        };
                        let tones = e.get("tones").cloned().unwrap_or_else(|| json!(["normal"]));
                        let languages = e.get("languages").cloned().unwrap_or_else(|| json!(["en"]));
                        json!({
                            "id": id,
                            "label": label,
                            "display_name": raw_display,
                            "protocol": protocol,
                            "default_base_url": default_base_url,
                            "voices": voices,
                            "default_voice": default_voice,
                            "tones": tones,
                            "default_tone": e.get("default_tone").cloned().unwrap_or_else(|| json!("normal")),
                            "languages": languages,
                            "default_language": e.get("default_language").cloned().unwrap_or_else(|| json!("en")),
                            "status": e.get("status").cloned().unwrap_or_else(|| json!("available")),
                            "reachable": reachable,
                            "missing": (!reachable).then_some("Its server is not running"),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();

        let (default_int_mode_id, ai_modes) = load_ai_interruption_modes(&self.discovery_roots);
        let chosen_tts = tts_engines
            .iter()
            .find(|e| e.get("id").and_then(|v| v.as_str()) == Some(active_tts_id.as_str()));

        let active_tts_voice = cfg
            .get("tts_voice")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(String::from)
            .or_else(|| {
                chosen_tts
                    .and_then(|e| e.get("default_voice").and_then(|v| v.as_str()))
                    .map(String::from)
            })
            .unwrap_or_else(|| fr.config.default_voice.clone());
        let active_tts_tone = cfg
            .get("tts_tone")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(String::from)
            .or_else(|| {
                chosen_tts
                    .and_then(|e| e.get("default_tone").and_then(|v| v.as_str()))
                    .map(String::from)
            })
            .unwrap_or_else(|| "normal".to_string());
        let active_tts_language = cfg
            .get("tts_language")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .map(String::from)
            .or_else(|| {
                chosen_tts
                    .and_then(|e| e.get("default_language").and_then(|v| v.as_str()))
                    .map(String::from)
            })
            .unwrap_or_else(|| "en".to_string());
        let active_int_mode = cfg
            .get("ai_interruption_mode")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty() && ai_modes.iter().any(|m| m.id == s.trim()))
            .map(|s| s.trim().to_string())
            .unwrap_or(default_int_mode_id);
        let live = Self::selected_voice(&voice_manifest, &cfg, None);
        json!({
            "ok": true,
            "generation": self.voice_stack_gen(),
            "custom_registry_path": custom_path.display().to_string(),
            "voice_engines": voice_engines,
            "stt_engines": stt_engines,
            "tts_engines": tts_engines,
            "ai_interruption_modes": ai_modes,
            "active": {
                "voice_engine_id": live.map(|engine| &engine["id"]),
                "stt_engine_id": active_stt_id,
                "stt_ready": reg.is_ready(),
                "tts_engine_id": active_tts_id,
                "tts_backend": fast_reply::TTS_BACKEND,
                "tts_url": fr.config.kokoro_url,
                "tts_voice": active_tts_voice,
                "tts_tone": active_tts_tone,
                "tts_language": active_tts_language,
                "ai_interruption_mode": active_int_mode,
                "thinks_with": thinks_with::picked(&cfg, &custom_path),
            },
            "goes_to": self.goes_to_with(live),
        })
    }

    /// Resolves the JSON descriptor for a voice engine ID (from `voice-engines.json` +
    /// `~/.xdive/custom-voice-engines.json`), defaulting to `voice-config.json`'s `voice_engine_id`
    /// or `default_selection_policy.desktop_macos_arm64`.
    pub fn resolve_voice_engine_entry(&self, preferred_id: Option<&str>) -> Option<Value> {
        let custom_path = custom_voice_engines_path_for(&self.config_path);
        let manifest = load_voice_engines_manifest(&self.discovery_roots, &custom_path);
        let cfg = read_coordinator_config_at(&self.config_path);
        Self::selected_voice(&manifest, &cfg, preferred_id).cloned()
    }

    fn selected_voice<'a>(manifest: &'a Value, cfg: &Value, preferred_id: Option<&str>) -> Option<&'a Value> {
        let policy = &manifest["default_selection_policy"];
        let default = policy["desktop_macos_arm64"].as_str().or(policy["fallback_engine_id"].as_str())?;
        let chosen = preferred_id.or(cfg["voice_engine_id"].as_str()).map(str::trim).filter(|s| !s.is_empty()).unwrap_or(default);
        let engines = manifest["engines"].as_array()?;
        engines.iter().find(|engine| engine["id"] == chosen)
            .or_else(|| engines.iter().find(|engine| engine["transport_adapter_id"] == chosen))
            .or_else(|| engines.iter().find(|engine| engine["id"] == default))
    }

    /// What xdive itself sends with what is picked now, and to whom, by the name a person knows: `{"words": "Anthropic"}`. Empty: it all
    /// stays on this Mac. What a connected AI sees isn't meant here; that goes to its own company.
    pub fn goes_to(&self) -> Value {
        self.goes_to_with(self.resolve_voice_engine_entry(None).as_ref())
    }

    fn goes_to_with(&self, live: Option<&Value>) -> Value {
        let mut all = Map::new();
        let picked = thinks_with::picked(&read_coordinator_config_at(&self.config_path), &custom_voice_engines_path_for(&self.config_path));
        if picked["company"].is_string() {
            all.insert("words".to_string(), picked["company"].clone());
        }
        let looks_with = crate::endpoint_cfg::load_vision_settings(self.config_path.parent()).base_url;
        if let Some(server) = looks_with.as_deref().and_then(crate::endpoint_cfg::your_server_elsewhere) {
            all.insert("pictures".to_string(), Value::String(server));
        }
        let speaks = self.fast_reply();
        if let Some(server) = crate::endpoint_cfg::your_server_elsewhere(&speaks.config.kokoro_url) {
            all.insert("speech".to_string(), Value::String(server));
        }
        if let Some(company) = live.and_then(who_gets_the_voice) {
            all.insert("voice".to_string(), Value::String(company));
        }
        Value::Object(all)
    }

    /// Registers or updates a custom voice, TTS, or STT engine in `~/.xdive/custom-voice-engines.json`
    /// so UI, MCP (`voice__register_engine`), HTTP (`/api/voice-stack/register`), and CLI can add
    /// new models/engines with zero code edits and instant hot-reload. With `remove` true the person takes one away again.
    pub fn register_custom_voice_engine(&self, payload: &Map<String, Value>, by_person: bool) -> Result<Value, String> {
        let kind = payload
            .get("kind")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "missing required 'kind' (voice_engine | tts | stt | maker)".to_string())?;
        let array_key = match kind.as_str() {
            "voice_engine" | "voice" | "stream" => "voice_engines",
            "tts" | "tts_engine" => "tts_engines",
            "stt" | "stt_engine" => "stt_engines",
            "maker" => "makers",
            other => {
                return Err(format!(
                    "unsupported kind '{other}' (expected voice_engine, tts, stt, or maker)"
                ))
            }
        };
        if payload.get("remove") == Some(&Value::Bool(true)) {
            return self.remove_own(array_key, payload, by_person);
        }

        let mut entry = payload
            .get("entry")
            .and_then(|v| v.as_object())
            .cloned()
            .unwrap_or_else(|| {
                let mut m = payload.clone();
                m.remove("kind");
                m.remove("select");
                m
            });

        let id = entry
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "missing required engine 'id'".to_string())?
            .to_string();
        if id.bytes().any(|b| b.is_ascii_control() || b == b'/' || b == b'\\') {
            return Err("invalid characters in engine 'id'".to_string());
        }
        if self.is_ours(&id) {
            return Err("There is an engine with this id already. Take another id.".to_string());
        }
        if !by_person && !all_on_this_mac(&Value::Object(entry.clone())) {
            return Err("Only the person can add one outside this Mac. Ask them to add it in Settings.".to_string());
        }
        entry.insert("id".to_string(), Value::String(id.clone()));
        entry.entry("enabled".to_string()).or_insert(Value::Bool(true));

        let label = entry
            .get("label")
            .or_else(|| entry.get("display_name"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&id)
            .to_string();
        entry.entry("label".to_string()).or_insert(Value::String(label.clone()));
        entry.entry("display_name".to_string()).or_insert(Value::String(label));

        if array_key == "voice_engines" {
            entry
                .entry("wire_dialect".to_string())
                .or_insert_with(|| Value::String("local_cascade_inproc".to_string()));
            entry
                .entry("harness_kind".to_string())
                .or_insert_with(|| Value::String("stream".to_string()));
            entry
                .entry("billing_tier".to_string())
                .or_insert_with(|| Value::String("user_configured".to_string()));
            if entry["wire_dialect"] == "local_cascade_inproc" && entry.contains_key("base_url") {
                return Err("a server that thinks is added as kind maker, and picked with thinks_with".to_string());
            }
        } else if array_key == "makers" {
            entry = thinks_with::own_server(&entry, by_person)?;
        } else if array_key == "tts_engines" {
            if id == RETIRED_TTS || entry.get("protocol").and_then(Value::as_str) == Some("native_macos_say") {
                return Err("Choose a speech server on this Mac.".to_string());
            }
            entry
                .entry("protocol".to_string())
                .or_insert_with(|| Value::String("openai_audio_speech".to_string()));
            entry
                .entry("billing_tier".to_string())
                .or_insert_with(|| Value::String("user_configured".to_string()));
            if let Some(raw_url) = entry
                .get("default_base_url")
                .or_else(|| entry.get("base_url"))
                .and_then(|v| v.as_str())
                .map(String::from)
            {
                let safe = validate_tts_url(&raw_url)?;
                entry.insert("default_base_url".to_string(), Value::String(safe));
            }
        } else if array_key == "stt_engines" {
            let spdx = entry
                .get("spdx_license")
                .and_then(|v| v.as_str())
                .unwrap_or("MIT")
                .to_string();
            let target = entry.get("hf_repo_id").and_then(Value::as_str).filter(|s| !s.is_empty()).unwrap_or(&id);
            self.stt_registry().validate_license(target, &spdx)?;
            if entry.contains_key("base_url") {
                entry.entry("backend").or_insert(json!("openai_stt_http"));
            }
            entry
                .entry("spdx_license".to_string())
                .or_insert_with(|| Value::String(spdx));
        }

        let guard = CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
        let mut doc = read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&self.config_path));
        if let Some(obj) = doc.as_object_mut() {
            let arr = obj
                .entry(array_key.to_string())
                .or_insert_with(|| json!([]));
            if let Some(list) = arr.as_array_mut() {
                let entry_val = Value::Object(entry);
                // "my-box" and "MY_BOX" lead to one saved key, and that one was given to one address only.
                let key_of = |id: &str| thinks_with::key_name_of_server(id);
                if array_key == "makers" && list.iter().filter_map(|r| r["id"].as_str()).any(|other| other != id && key_of(other) == key_of(&id)) {
                    return Err("There is a server with this id already. Take another id.".to_string());
                }
                if let Some(pos) = list
                    .iter()
                    .position(|r| r.get("id").and_then(|v| v.as_str()) == Some(id.as_str()))
                {
                    // Whoever takes the id of one that is picked gets what it gets, and the key of a server goes by its id.
                    let is_same = list[pos] == entry_val;
                    if !is_same && (!by_person || array_key == "makers" && list[pos]["base_url"] != entry_val["base_url"]) {
                        return Err("There is a server with this id already. Take another id.".to_string());
                    }
                    list[pos] = entry_val;
                } else {
                    list.push(entry_val);
                }
            }
        }
        self.save_own(&doc)?;
        drop(guard);

        let should_select = payload
            .get("select")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        if should_select {
            let mut patch = Map::new();
            let key = match array_key {
                "voice_engines" => "voice_engine_id",
                "tts_engines" => "tts_engine_id",
                "makers" => return Err("pick one of its models with thinks_with, like mine:its-model".to_string()),
                _ => "stt_engine_id",
            };
            patch.insert(key.to_string(), Value::String(id));
            return self.configure_voice_stack(&patch, by_person);
        }
        Ok(self.voice_stack_status())
    }

    /// The ids of the engines xdive brings along are taken, and so are the names of the ways to them.
    fn is_ours(&self, id: &str) -> bool {
        let nothing_added = Path::new("");
        let (live, speaks) = (load_voice_engines_manifest(&self.discovery_roots, nothing_added), load_tts_engines_manifest_with_custom(&self.discovery_roots, nothing_added));
        let mut ours = [&live["engines"], &live["stt_engines"], &speaks["engines"]].into_iter().filter_map(Value::as_array).flatten();
        ours.any(|row| row["id"] == id || row["transport_adapter_id"] == id)
    }

    fn save_own(&self, doc: &Value) -> Result<(), String> {
        write_custom_voice_engines_overlay(&custom_voice_engines_path_for(&self.config_path), doc)?;
        if let Some(reg) = self.stt_registry.get() {
            reg.use_custom(doc)?;
        }
        self.voice_stack_gen.fetch_add(1, Ordering::AcqRel);
        Ok(())
    }

    /// Takes away something the person added. A model that was picked from it isn't picked any more.
    fn remove_own(&self, list: &str, payload: &Map<String, Value>, by_person: bool) -> Result<Value, String> {
        if !by_person {
            return Err("Only the person can take away what they added. Ask them to do it in Settings.".to_string());
        }
        let id = payload.get("id").and_then(Value::as_str).unwrap_or_default();
        let guard = CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
        let mut own = read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&self.config_path));
        let mut is_gone = false;
        if let Some(rows) = own.get_mut(list).and_then(Value::as_array_mut) {
            let before = rows.len();
            rows.retain(|row| row["id"] != id);
            is_gone = rows.len() < before;
        }
        self.save_own(&own)?;
        if is_gone && list == "makers" {
            thinks_with::forget_the_key_of_server(id);
        }
        drop(guard);
        let saved = read_coordinator_config_at(&self.config_path);
        if list == "stt_engines" && saved["stt_engine_id"] == id {
            merge_coordinator_config_at(&self.config_path, &Map::from_iter([("stt_engine_id".to_string(), Value::Null)]))?;
        }
        let pick = saved["thinks_with"].as_str().and_then(|pick| pick.split(':').next().map(String::from));
        if list == "makers" && pick.as_deref() == Some(id) {
            let nothing = Map::from_iter([("thinks_with".to_string(), Value::Null)]);
            return self.configure_voice_stack(&nothing, by_person);
        }
        Ok(self.voice_stack_status())
    }

    /// Atomically merge a subset of voice-stack settings into `coordinator-config.json` and
    /// hot-reload live `SttRegistry`, `FastReplyClient`, and `AiInterruptionModePolicy` immediately
    /// (zero daemon restart required). `by_person`: it comes from the person's own app, and only the person decides that a
    /// company gets what they say.
    pub fn configure_voice_stack(&self, patch: &Map<String, Value>, by_person: bool) -> Result<Value, String> {
        const ALLOWED_KEYS: &[&str] = &[
            "voice_engine_id",
            "stt_engine_id",
            "tts_engine_id",
            "tts_url",
            "tts_voice",
            "tts_tone",
            "tts_language",
            "ai_interruption_mode",
            "thinks_with",
        ];
        let custom_path = custom_voice_engines_path_for(&self.config_path);
        let mut clean_patch = Map::new();
        for &key in ALLOWED_KEYS {
            if let Some(val) = patch.get(key) {
                match val {
                    Value::String(s) => {
                        let t = s.trim();
                        if !t.is_empty() {
                            clean_patch.insert(key.to_string(), Value::String(t.to_string()));
                        }
                    }
                    Value::Null => {
                        clean_patch.insert(key.to_string(), Value::Null);
                    }
                    _ => return Err(format!("voice stack field '{key}' must be a string or null")),
                }
            }
        }

        // Validate AI interruption mode against open-DATA turn-routing.json before persisting.
        let mut new_int_policy: Option<AiInterruptionModePolicy> = None;
        if let Some(Value::String(mode_id)) = clean_patch.get("ai_interruption_mode") {
            let (_, modes) = load_ai_interruption_modes(&self.discovery_roots);
            let Some(found) = modes.into_iter().find(|m| m.id == *mode_id) else {
                return Err(format!(
                    "unknown ai_interruption_mode '{mode_id}' (not present in turn-routing.json)"
                ));
            };
            new_int_policy = Some(found);
        }

        // Validate voice_engine_id against open-DATA voice-engines.json + custom-voice-engines.json.
        if let Some(Value::String(ve_id)) = clean_patch.get("voice_engine_id") {
            let voice_manifest = load_voice_engines_manifest(&self.discovery_roots, &custom_path);
            let found = voice_manifest.get("engines").and_then(|v| v.as_array()).and_then(|arr| {
                arr.iter().find(|e| {
                    e.get("id").and_then(|v| v.as_str()) == Some(ve_id.as_str())
                        || e.get("transport_adapter_id").and_then(|v| v.as_str()) == Some(ve_id.as_str())
                })
            });
            let Some(found) = found else {
                return Err(format!(
                    "unknown voice_engine_id '{ve_id}' (not present in voice-engines.json or custom-voice-engines.json)"
                ));
            };
            if !by_person && who_gets_the_voice(found).is_some() {
                return Err("Only the person can pick this one, because a company gets what they say. Ask them to pick it in Settings.".to_string());
            }
        }

        // Whoever thinks gets everything the person says and answers in xdive's voice, so an AI can only ask for it.
        if !by_person && clean_patch.contains_key("thinks_with") {
            return Err("Only the person picks who thinks for xdive. Ask them to do it in Settings.".to_string());
        }

        // The picked model has to be there. Its plain name is kept with it, so nobody has to ask for it again.
        match clean_patch.get("thinks_with").cloned() {
            Some(Value::String(pick)) => {
                let name = thinks_with::check(&pick, &custom_path)?;
                clean_patch.insert("thinks_with_name".to_string(), Value::String(name));
            }
            Some(_) => {
                clean_patch.insert("thinks_with_name".to_string(), Value::Null);
            }
            None => {}
        }

        // Validate TTS engine against loaded tts-engines.json (+ custom overlay) and enforce SSRF/CRLF safety on tts_url.
        let tts_manifest = load_tts_engines_manifest_with_custom(&self.discovery_roots, &custom_path);
        if let Some(tts_id) = clean_patch
            .get("tts_engine_id")
            .and_then(|v| v.as_str())
            .map(String::from)
        {
            let Some(found) = find_tts_engine_entry(&tts_manifest, &tts_id) else {
                return Err(format!(
                    "unknown tts_engine_id '{tts_id}' (not present in tts-engines.json)"
                ));
            };
            clean_patch.insert("tts_backend".to_string(), json!(fast_reply::TTS_BACKEND));
            if !clean_patch.contains_key("tts_url") {
                if let Some(u) = found.get("default_base_url").and_then(|v| v.as_str()) {
                    clean_patch.insert("tts_url".to_string(), Value::String(u.trim().to_string()));
                } else {
                    clean_patch.insert("tts_url".to_string(), Value::Null);
                }
            }
            if !clean_patch.contains_key("tts_voice") {
                if let Some(v) = found.get("default_voice").and_then(|x| x.as_str()) {
                    clean_patch.insert("tts_voice".to_string(), Value::String(v.trim().to_string()));
                }
            }
        }

        if let Some(Value::String(url)) = clean_patch.get_mut("tts_url") {
            if !by_person && !is_on_this_mac(url) {
                return Err("Only the person can choose a server outside this Mac.".to_string());
            }
            *url = validate_tts_url(url)?;
        }

        // Check admission first, then change the live choice only if it could be saved.
        let save = || merge_coordinator_config_at(&self.config_path, &clean_patch);
        let merged = if let Some(Value::String(stt_id)) = clean_patch.get("stt_engine_id") {
            let _guard = CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
            let reg = self.stt_registry();
            let overlay = read_custom_voice_engines_overlay(&custom_path);
            if !by_person && overlay["stt_engines"].as_array().is_some_and(|rows| rows.iter().any(|row| row["id"] == *stt_id && !all_on_this_mac(row))) {
                return Err("Only the person can choose a hearing server outside this Mac.".to_string());
            }
            reg.use_custom(&overlay)?;
            reg.select(stt_id, save)?
        } else {
            save()?
        };
        if clean_patch.contains_key("thinks_with") {
            self.prepare_thinker(&merged);
        }

        // Hot-reload live FastReplyClient config immediately (NO restart!).
        if let Ok(mut fr_guard) = self.fast_reply.write() {
            let mut next_cfg = fr_guard.config.clone();
            if clean_patch.contains_key("tts_url") {
                next_cfg.kokoro_url = merged["tts_url"].as_str().unwrap_or_default().to_string();
            }
            if let Some(v) = merged
                .get("tts_voice")
                .and_then(|x| x.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                next_cfg.default_voice = v.to_string();
            }
            if let Some(tone) = merged
                .get("tts_tone")
                .and_then(|x| x.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                next_cfg.tts_tone = tone.to_string();
            }
            if let Some(lang) = merged
                .get("tts_language")
                .and_then(|x| x.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                next_cfg.tts_language = lang.to_string();
            }
            *fr_guard = Arc::new(FastReplyClient::new_with_echo(next_cfg, Arc::clone(&self.tts_echo)));
        }

        // Hot-reload live AI interruption mode policy immediately (active WS sessions pick it up next tick!).
        if let Some(policy) = new_int_policy {
            if let Ok(mut g) = self.ai_interruption_mode.write() {
                *g = policy;
            }
        }
        self.voice_stack_gen.fetch_add(1, Ordering::AcqRel);
        Ok(self.voice_stack_status())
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

    /// Keeps a line until those it is for have heard it. Back come the ones that listen now: they have it.
    pub fn enqueue_heard_line(&self, text: &str, targets: &[String]) -> Vec<String> {
        let mut heard = self.heard.lock().unwrap_or_else(|e| e.into_inner());
        if heard.lines.len() >= 64 {
            heard.lines.pop_front();
        }
        heard.count += 1;
        let number = heard.count;
        heard.lines.push_back(HeardUtterance {
            text: text.to_string(),
            target_actors: targets.to_vec(),
            waits_for: targets.to_vec(),
            ts_ms: crate::state::now_epoch_ms(),
            number,
        });
        let has_it = |who: &&String| {
            let at = heard.listening.iter().position(|(_, names)| is_one_of(names, who));
            at.map(|at| heard.listening.remove(at)).is_some()
        };
        let have_it = targets.iter().filter(has_it).cloned().collect();
        self.heard_bell.notify_all();
        have_it
    }

    /// The oldest line for somebody with one of these names. It waits up to `most` for one to come, unless `stop` says otherwise.
    pub fn hear(&self, names: &[String], most: Duration, stop: impl Fn() -> bool) -> Option<HeardUtterance> {
        let until = std::time::Instant::now() + most;
        let mut heard = self.heard.lock().unwrap_or_else(|e| e.into_inner());
        heard.count += 1;
        let me = heard.count;
        let line = loop {
            if let Some(at) = heard.lines.iter().position(|line| line.target_actors.is_empty() || line.waits_for.iter().any(|who| is_one_of(names, who))) {
                heard.lines[at].waits_for.retain(|who| !is_one_of(names, who));
                break if heard.lines[at].waits_for.is_empty() { heard.lines.remove(at) } else { Some(heard.lines[at].clone()) };
            }
            let left = until.saturating_duration_since(std::time::Instant::now());
            if left.is_zero() || stop() {
                break None;
            }
            if !heard.listening.iter().any(|(who, _)| *who == me) {
                heard.listening.push((me, names.to_vec()));
            }
            heard = self.heard_bell.wait_timeout(heard, left.min(Duration::from_millis(250))).unwrap_or_else(|e| e.into_inner()).0;
        };
        heard.listening.retain(|(who, _)| *who != me);
        line
    }

    #[cfg(test)]
    pub(crate) fn somebody_listens(&self) -> bool {
        !self.heard.lock().unwrap().listening.is_empty()
    }

    /// `send` gives somebody this message, and says whether it went well. What is in it they have read from the start: when they listen
    /// while they still answer, they hear what comes next. When it fails, it waits for them again. What was said since it was put
    /// together isn't in it, and comes with the next one.
    pub fn send_as_message<T>(&self, who: &str, message: &str, send: impl FnOnce() -> (T, bool)) -> T {
        let is_who = |other: &String| other.eq_ignore_ascii_case(who);
        let mut read = Vec::new();
        {
            let mut heard = self.heard.lock().unwrap_or_else(|e| e.into_inner());
            for line in heard.lines.iter_mut().filter(|line| line.is_new_in(message, who)) {
                line.waits_for.retain(|other| !is_who(other));
                read.push(line.clone());
            }
            heard.lines.retain(|line| line.target_actors.is_empty() || !line.waits_for.is_empty());
        }
        let (sent, went_well) = send();
        if went_well {
            return sent;
        }
        let mut heard = self.heard.lock().unwrap_or_else(|e| e.into_inner());
        for line in read {
            let at = heard.lines.iter().position(|kept| kept.number >= line.number).unwrap_or(heard.lines.len());
            match heard.lines.get_mut(at) {
                // Others still have to hear it, too.
                Some(kept) if kept.number == line.number => kept.waits_for.push(who.to_string()),
                _ => heard.lines.insert(at, HeardUtterance { waits_for: vec![who.to_string()], ..line }),
            }
        }
        self.heard_bell.notify_all();
        sent
    }

    /// Whether something in this message is new to them: they have neither heard nor read it.
    pub fn is_news(&self, who: &str, message: &str) -> bool {
        self.heard.lock().unwrap_or_else(|e| e.into_inner()).lines.iter().any(|line| line.is_new_in(message, who))
    }

    /// Pure voice I/O settings persisted in `~/.xdive/voice-config.json`
    /// (zero `base_url` / `model` / embedded LLM fields).
    pub fn voice_settings_get(&self) -> Value {
        let cfg = read_coordinator_config_at(&self.config_path);
        let tts_voice = cfg
            .get("tts_voice")
            .and_then(|v| v.as_str())
            .unwrap_or(&self.fast_reply().config.default_voice)
            .to_string();
        let speech_rate = cfg
            .get("speech_rate")
            .or_else(|| cfg.get("tts_rate"))
            .and_then(|v| v.as_f64())
            .unwrap_or(1.0);
        let speak_replies = cfg
            .get("speak_replies")
            .or_else(|| cfg.get("tts_enabled"))
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let muted = cfg.get("muted").and_then(|v| v.as_bool()).unwrap_or(false);
        json!({
            "ok": true,
            "tts_voice": tts_voice,
            "speech_rate": speech_rate,
            "speak_replies": speak_replies,
            "muted": muted,
        })
    }

    /// The person's switch "Speak replies". The app shows it as off until somebody turns it on, so until then it is off here too.
    pub fn speaks_replies(&self) -> bool {
        let cfg = read_coordinator_config_at(&self.config_path);
        speech_enabled(&cfg)
    }

    pub fn voice_settings_set(&self, patch: &Map<String, Value>) -> Result<Value, String> {
        let mut clean = Map::new();
        if let Some(v) = patch.get("tts_voice").and_then(|x| x.as_str()).map(str::trim) {
            if !v.is_empty() {
                clean.insert("tts_voice".to_string(), Value::String(v.to_string()));
            }
        }
        if let Some(r) = patch
            .get("speech_rate")
            .or_else(|| patch.get("tts_rate"))
            .and_then(|x| x.as_f64())
        {
            if r.is_finite() {
                clean.insert("speech_rate".to_string(), json!(r.clamp(0.5, 2.5)));
            }
        }
        if let Some(b) = patch
            .get("speak_replies")
            .or_else(|| patch.get("tts_enabled"))
            .and_then(|x| x.as_bool())
        {
            clean.insert("speak_replies".to_string(), Value::Bool(b));
        }
        if let Some(m) = patch.get("muted").and_then(|x| x.as_bool()) {
            clean.insert("muted".to_string(), Value::Bool(m));
        }
        if !clean.is_empty() {
            let merged = merge_coordinator_config_at(&self.config_path, &clean)?;
            if clean.contains_key("speak_replies") || clean.contains_key("muted") {
                self.prepare_thinker(&merged);
            }
            if let Some(v) = clean.get("tts_voice").and_then(|x| x.as_str()) {
                let mut fr_guard = self.fast_reply.write().unwrap_or_else(|e| e.into_inner());
                let mut next_cfg = fr_guard.config.clone();
                next_cfg.default_voice = v.to_string();
                *fr_guard = Arc::new(FastReplyClient::new_with_echo(next_cfg, Arc::clone(&self.tts_echo)));
            }
        }
        Ok(self.voice_settings_get())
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

    /// On a new Mac its file is still on its way, like those of the two below, so nothing is kept until it's here.
    pub fn silero_model(&self) -> Option<Arc<SileroVadModel>> {
        if let Some(kept) = self.silero.get() {
            return Some(Arc::clone(kept));
        }
        ensure_ort_initialized().ok()?;
        let found = SileroVadModel::load(&discover_silero_onnx()?).ok()?;
        Some(Arc::clone(self.silero.get_or_init(|| Arc::new(found))))
    }

    /// Engine-agnostic Open-DATA STT registry (`voice-engines.json` + fail-closed SPDX gate).
    pub fn stt_registry(&self) -> Arc<SttRegistry> {
        Arc::clone(self.stt_registry.get_or_init(|| {
            let reg = SttRegistry::load_from_roots(&self.discovery_roots);
            let _ = reg.use_custom(&read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&self.config_path)));
            let cfg = read_coordinator_config_at(&self.config_path);
            if let Some(saved_stt) = cfg
                .get("stt_engine_id")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let _ = reg.set_active_engine(saved_stt);
            }
            Arc::new(reg)
        }))
    }

    /// Smart Turn v3.2 semantic EOT scorer (`ort` CPU EP, `intra_threads = 1`, `silence_floor_ms: 600`).
    pub fn smart_turn_scorer(&self) -> Arc<SmartTurnOnnxScorer> {
        self.smart_turn.get(SmartTurnOnnxScorer::is_onnx_loaded, || {
            let profile = self.turn_profile();
            SmartTurnOnnxScorer::discover_and_load().with_thresholds(
                profile.clause_smart_turn_threshold,
                profile.turn_release_smart_turn_threshold,
                profile.turn_release_silence_floor_ms,
            )
        })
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
        self.speaker_gate.get(SpeakerGateEngine::has_wespeaker_onnx, || {
            let _ = ensure_ort_initialized();
            SpeakerGateEngine::discover()
        })
    }

    /// Which recognizer turns sound into words right now. Each one writes a strange name its own way.
    pub(crate) fn which_ears(&self) -> String {
        self.stt_registry().authoritative_adapter_for_transcribe().map(|ears| format!("{}:{}", ears.engine_id(), ears.variant_id())).unwrap_or_default()
    }

    pub(crate) fn likeliest_name(&self, pcm_16k: &[i16], names: &[&str], within: f32) -> Option<String> {
        self.stt_registry().authoritative_adapter_for_transcribe()?.likeliest_name(pcm_16k, names, within)
    }

    pub fn transcribe_16k(&self, pcm_16k: &[i16]) -> Result<SttResult, String> {
        let reg = self.stt_registry();
        reg.is_needed();
        let _ = reg.reload_if_changed();
        let Some(adapter) = reg.authoritative_adapter_for_transcribe() else {
            return Err("no authoritative tier-1 STT engine available in SttRegistry".to_string());
        };
        let heard = adapter.feed_chunk(pcm_16k, 0, false, true);
        reg.set_ready(heard.is_ok()); // on a new Mac its files are still on their way
        match heard? {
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
        theirs_at: Option<f64>,
    ) -> SpeakerGateDecision {
        self.speaker_gate()
            .gate_utterance_16k_ex(state, pcm_16k, captured_during_tts, theirs_at)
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
                "loaded_backend": self.smart_turn.so_far().map(|s| s.backend_name()),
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
            "splash_url": Value::Null,
            "kokoro_url": self.fast_reply().config.kokoro_url,
            "ai_interruption_mode": self.active_ai_interruption_mode(),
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

#[cfg(test)]
mod voice_stack_tests {
    use super::*;

    fn test_runtime(case: &str) -> VoiceRuntime {
        let dir = std::env::temp_dir().join(format!("xdive-{case}-{}-{}", std::process::id(), crate::state::now_epoch_ms()));
        fs::create_dir_all(&dir).unwrap();
        let echo = Arc::new(TtsEchoTracker::from_roots(std::slice::from_ref(&dir)));
        VoiceRuntime::new_with_config_path(vec![dir.clone()], echo, dir.join("voice-config.json"))
    }

    #[test]
    fn both_writers_keep_unreadable_settings_before_replacing_them() {
        let stamp = crate::state::now_epoch_ms();
        let dir = std::env::temp_dir().join(format!("voice-{}-{stamp}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let config = dir.join("voice-config.json");
        let own = custom_voice_engines_path_for(&config);
        for path in [&config, &own] {
            let save = || {
                let doc = json!({ "saved": true });
                if path == &config {
                    merge_coordinator_config_at(path, doc.as_object().unwrap()).map(|_| ())
                } else {
                    write_custom_voice_engines_overlay(path, &doc)
                }
            };
            let first = path.with_extension("json.unreadable-1");
            save().unwrap();
            save().unwrap();
            assert!(!first.exists(), "missing and valid settings need no copy");
            fs::write(&first, "earlier").unwrap();
            for (i, bytes) in [b"{".as_slice(), b"[1]", b"\xff"].into_iter().enumerate() {
                fs::write(path, bytes).unwrap();
                save().unwrap();
                let copy = path.with_extension(format!("json.unreadable-{}", i + 2));
                assert_eq!(fs::read(copy).unwrap(), bytes);
                assert_eq!(read_coordinator_config_at(path)["saved"], true);
            }
            assert_eq!(fs::read_to_string(first).unwrap(), "earlier");
            fs::remove_file(path).unwrap();
            std::os::unix::fs::symlink("missing-target", path).unwrap();
            assert!(save().is_err(), "an unreadable link is not an absent file");
            assert!(path.is_symlink() && !path.exists());
        }
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn concurrent_server_edits_preserve_each_other_and_unrelated_files() {
        let rt = &test_runtime("edits");
        let own = custom_voice_engines_path_for(&rt.config_path);
        let unrelated = own.with_extension("json.tmp");
        fs::write(&unrelated, "untouched").unwrap();
        let start = &std::sync::Barrier::new(8);
        std::thread::scope(|scope| {
            for i in 0..8 {
                scope.spawn(move || {
                    let change = json!({ "kind": "maker", "id": format!("mine-{i}"), "base_url": "http://127.0.0.1:9/v1" });
                    start.wait();
                    rt.register_custom_voice_engine(change.as_object().unwrap(), true).unwrap();
                });
            }
        });
        assert_eq!(read_custom_voice_engines_overlay(&own)["makers"].as_array().unwrap().len(), 8);
        assert_eq!(fs::read_to_string(unrelated).unwrap(), "untouched");
    }

    #[test]
    fn speech_servers_must_support_local_playback() {
        let rt = test_runtime("speech-address");
        for url in ["https://voice.example.org/v1", "https://localhost:8183/v1"] {
            let row = json!({ "kind": "tts", "id": "mine", "base_url": url });
            assert!(rt.register_custom_voice_engine(row.as_object().unwrap(), true).unwrap_err().contains("this Mac"));
            let pick = json!({ "tts_engine_id": "custom-openai-tts", "tts_url": url });
            assert!(rt.configure_voice_stack(pick.as_object().unwrap(), true).is_err());
        }
        assert!(!custom_voice_engines_path_for(&rt.config_path).exists());
    }

    #[test]
    fn speech_readiness_checks_the_selected_address() {
        let rt = test_runtime("speech-probe");
        let voice = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/v1", voice.local_addr().unwrap());
        let serve = std::thread::spawn(move || {
            use std::io::{BufRead, BufReader, Write};
            drop(voice.accept().unwrap()); // TCP probe
            let (mut stream, _) = voice.accept().unwrap();
            for line in BufReader::new(&stream).lines() {
                if line.unwrap().is_empty() { break }
            }
            stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 17\r\nConnection: close\r\n\r\n{\"voices\":[\"ok\"]}").unwrap();
        });
        let pick = json!({ "tts_engine_id": "custom-openai-tts", "tts_url": url });
        let status = rt.configure_voice_stack(pick.as_object().unwrap(), true).unwrap();
        let rows = status["tts_engines"].as_array().unwrap();
        let selected = rows.iter().find(|e| e["id"] == "custom-openai-tts").unwrap();
        assert_eq!(selected["reachable"], true);
        assert_eq!(selected["voices"], json!(["ok"]));
        assert_eq!(rt.fast_reply().config.kokoro_url, url);
        serve.join().unwrap();
    }

    /// Whoever takes the name of a server that was removed must not get its key.
    #[test]
    fn the_key_of_a_removed_server_is_forgotten_at_once() {
        std::env::set_var("BYO_API_KEY_REMOVED_T6", "for-the-first-one");
        thinks_with::take_the_keys_of_servers();
        let rt = test_runtime("removed-key");
        let row = |v: Value| v.as_object().unwrap().clone();
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "removed-t6", "base_url": "https://good.example.com/v1", "has_key": true })), true).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "REMOVED_T6", "remove": true })), true).unwrap();
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_REMOVED_T6").as_deref(), Some("for-the-first-one"), "nobody of that name was there to remove");
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "removed-t6", "remove": true })), true).unwrap();
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_REMOVED_T6"), None);
    }

    #[test]
    fn custom_hearing_uses_the_real_registry_even_after_a_restart() {
        let rt = test_runtime("hearing");
        let reg = rt.stt_registry();
        let mut row = json!({ "kind": "stt", "id": "mine", "backend": "onnx_asr", "languages": ["es"] });
        let status = rt.register_custom_voice_engine(row.as_object().unwrap(), true).unwrap();
        let mine = status["stt_engines"].as_array().unwrap().iter().find(|e| e["id"] == "mine").unwrap();
        assert_eq!(mine["ready"], false);
        assert_eq!(mine["languages"], json!(["es"]));
        row["select"] = json!(true);
        rt.register_custom_voice_engine(row.as_object().unwrap(), true).unwrap();
        assert_eq!(reg.active_adapter().unwrap().engine_id(), "mine");
        let again = VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
        assert_eq!(again.stt_registry().active_engine_id(), "mine");
        let remove = json!({ "kind": "stt", "id": "mine", "remove": true });
        let status = again.register_custom_voice_engine(remove.as_object().unwrap(), true).unwrap();
        assert_ne!(status["active"]["stt_engine_id"], "mine");
        assert!(!again.stt_registry().adapter_ids().contains(&"mine".to_string()));
        let remote = json!({ "kind": "stt", "id": "remote", "base_url": "https://hear.example.org/v1" });
        again.register_custom_voice_engine(remote.as_object().unwrap(), true).unwrap();
        let pick = json!({ "stt_engine_id": "remote" });
        assert!(again.configure_voice_stack(pick.as_object().unwrap(), false).is_err());
        assert!(read_coordinator_config_at(&rt.config_path).get("stt_engine_id").is_none());
        assert_ne!(again.stt_registry().active_engine_id(), "remote");
    }

    #[test]
    fn retired_voice_is_replaced_once_by_the_manifest_default() {
        let rt = test_runtime("retired-voice");
        fs::write(&rt.config_path, json!({ "tts_engine_id": "system-say", "tts_backend": "native_macos_say",
            "tts_voice": "old", "keep": true }).to_string()).unwrap();
        let reopen = || VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
        let again = reopen();
        let manifest = fast_reply::embedded_tts_engines_manifest();
        let id = manifest["default_selection_policy"]["desktop_macos_arm64"].as_str().unwrap();
        let default = find_tts_engine_entry(&manifest, id).unwrap();
        let saved = read_coordinator_config_at(&rt.config_path);
        assert_eq!(saved["tts_engine_id"], id);
        assert_eq!(saved["keep"], true);
        assert_eq!(saved["tts_voice"], default["default_voice"]);
        assert_eq!(saved["tts_url"], default["default_base_url"]);
        assert_eq!(again.fast_reply().config.default_voice, default["default_voice"].as_str().unwrap());
        assert!(again.voice_stack_status()["tts_engines"].as_array().unwrap().iter().all(|e| e["id"] != "system-say"));
        let pick = json!({ "tts_engine_id": "caramel-2" });
        again.configure_voice_stack(pick.as_object().unwrap(), true).unwrap();
        assert_eq!(reopen().voice_stack_status()["active"]["tts_engine_id"], "caramel-2");
    }

    #[test]
    fn what_is_not_here_yet_is_looked_for_now_and_then() {
        let (place, looks) = (OnceHere::<bool>::default(), std::cell::Cell::new(0));
        let get = |comes: bool| {
            *place.get(|here| *here, || {
                looks.set(looks.get() + 1);
                comes
            })
        };
        assert_eq!((get(false), get(true), looks.get()), (false, false, 1), "not for every piece of sound");
        place.0.lock().unwrap().as_mut().unwrap().1 = Instant::now().checked_sub(Duration::from_secs(5));
        assert_eq!((get(true), get(false), looks.get()), (true, true, 2), "and once it is here, it stays");
    }

    #[test]
    fn voice_stack_hot_reloads_tts_url_stt_engine_and_custom_open_data_mode() {
        let tmp = std::env::temp_dir().join(format!(
            "xdive_voice_stack_test_{}_{}",
            std::process::id(),
            crate::state::now_epoch_ms()
        ));
        let rd = tmp.join("tools/talk-to-my-ais-by-voice/read-data");
        fs::create_dir_all(&rd).unwrap();
        fs::write(
            rd.join("turn-routing.json"),
            r#"{
              "default_ai_interruption_mode": "watchful",
              "ai_interruption_modes": [
                {
                  "id": "polite",
                  "label": "Polite (wait till I finish)",
                  "description": "Waits until done.",
                  "allow_mid_sentence_interjection": false,
                  "min_pause_ms": 0,
                  "max_interjection_words": 0,
                  "trigger_kinds": []
                },
                {
                  "id": "watchful",
                  "label": "Watchful (warn me if needed)",
                  "description": "Warns if urgent.",
                  "allow_mid_sentence_interjection": true,
                  "min_pause_ms": 350,
                  "max_interjection_words": 12,
                  "trigger_kinds": ["safety_alert"]
                },
                {
                  "id": "coach_strict",
                  "label": "Coach Strict",
                  "description": "Interrupts fast to correct mistakes.",
                  "allow_mid_sentence_interjection": true,
                  "min_pause_ms": 150,
                  "max_interjection_words": 6,
                  "trigger_kinds": ["mistake_warning"]
                }
              ]
            }"#,
        )
        .unwrap();

        let cfg_path = tmp.join("coordinator-config.json");
        let echo = Arc::new(TtsEchoTracker::from_roots(&[tmp.clone()]));
        let rt = VoiceRuntime::new_with_config_path(vec![tmp.clone()], echo, cfg_path.clone());
        let gen0 = rt.voice_stack_gen();

        let initial = rt.voice_stack_status();
        assert_eq!(initial["ok"], true);
        assert_eq!(initial["active"]["ai_interruption_mode"], "watchful");
        assert!(rt.turn_profile().stay_quiet_policy.quiet_for_viewers);
        fs::write(tmp.join("capabilities-settings.json"), r#"{"livestream_camera_quiet_mode": false}"#).unwrap();
        assert!(!rt.turn_profile().stay_quiet_policy.quiet_for_viewers);
        assert!(initial["tts_engines"].as_array().unwrap().len() >= 4);
        assert!(initial["stt_engines"].as_array().unwrap().len() >= 1);

        let mut patch = Map::new();
        patch.insert("stt_engine_id".to_string(), json!("parakeet-tdt-0.6b-v3"));
        patch.insert("tts_engine_id".to_string(), json!("caramel-2"));
        patch.insert("tts_url".to_string(), json!("http://127.0.0.1:8183/v1"));
        patch.insert("tts_voice".to_string(), json!("caramel-2-male"));
        patch.insert("tts_language".to_string(), json!("en"));
        patch.insert("ai_interruption_mode".to_string(), json!("coach_strict"));

        let updated = rt.configure_voice_stack(&patch, true).expect("configure_voice_stack should succeed");
        assert!(rt.voice_stack_gen() > gen0);
        assert_eq!(updated["active"]["stt_engine_id"], "parakeet-tdt-0.6b-v3");
        assert_eq!(updated["active"]["tts_engine_id"], "caramel-2");
        assert_eq!(updated["active"]["tts_url"], "http://127.0.0.1:8183/v1");
        assert_eq!(updated["active"]["tts_voice"], "caramel-2-male");
        assert_eq!(updated["active"]["ai_interruption_mode"], "coach_strict");

        // Verify live hot-reload took effect immediately without restart!
        assert_eq!(rt.stt_registry().active_engine_id(), "parakeet-tdt-0.6b-v3");
        assert_eq!(rt.fast_reply().config.kokoro_url, "http://127.0.0.1:8183/v1");
        assert_eq!(rt.fast_reply().config.default_voice, "caramel-2-male");
        assert_eq!(rt.active_ai_interruption_mode().id, "coach_strict");
        assert_eq!(rt.active_ai_interruption_mode().max_interjection_words, 6);

        // Verify atomic persistence on disk.
        let disk = read_coordinator_config_at(&cfg_path);
        assert_eq!(disk["tts_url"], "http://127.0.0.1:8183/v1");
        assert_eq!(disk["ai_interruption_mode"], "coach_strict");

        // Verify persisted stt_engine_id is restored on startup in a fresh VoiceRuntime.
        let echo2 = Arc::new(TtsEchoTracker::from_roots(&[tmp.clone()]));
        let rt2 = VoiceRuntime::new_with_config_path(vec![tmp.clone()], echo2, cfg_path.clone());
        assert_eq!(rt2.stt_registry().active_engine_id(), "parakeet-tdt-0.6b-v3");
        assert_eq!(rt2.fast_reply().config.tts_language, "en");

        // Unknown tts_engine_id must be rejected cleanly.
        let mut bad_engine = Map::new();
        bad_engine.insert("tts_engine_id".to_string(), json!("does-not-exist"));
        assert!(rt.configure_voice_stack(&bad_engine, true).is_err());

        // SSRF & CRLF injection URLs must be rejected cleanly.
        let mut bad_ssrf = Map::new();
        bad_ssrf.insert("tts_url".to_string(), json!("http://169.254.169.254/latest/meta-data"));
        assert!(rt.configure_voice_stack(&bad_ssrf, true).is_err());

        let mut bad_crlf = Map::new();
        bad_crlf.insert("tts_url".to_string(), json!("http://127.0.0.1:8183/v1\r\nX-Injected: 1"));
        assert!(rt.configure_voice_stack(&bad_crlf, true).is_err());

        // Register a brand-new custom voice engine into custom-voice-engines.json and activate it live!
        let row = |v: Value| v.as_object().unwrap().clone();
        let engine = json!({ "kind": "voice_engine", "id": "custom-duplex", "label": "Mine", "base_url": "ws://127.0.0.1:9/duplex", "wire_dialect": "openai_realtime_ws", "select": true });
        let added = rt.register_custom_voice_engine(&row(engine), false).expect("register_custom_voice_engine should succeed");
        assert_eq!(added["active"]["voice_engine_id"], "custom-duplex");
        assert_eq!(rt.resolve_voice_engine_entry(None).expect("must resolve custom engine")["id"], "custom-duplex");
        let thinks = json!({ "kind": "voice_engine", "id": "a", "base_url": "http://127.0.0.1:9/v1", "model": "b" });
        assert!(rt.register_custom_voice_engine(&row(thinks), true).unwrap_err().contains("maker"), "it would be ignored");

        // What the voice thinks with is picked and taken back, and an AI can't send the person's words to a company.
        assert_eq!(added["active"]["thinks_with"]["pick"], Value::Null);
        let kept = json!({ "thinks_with": "openai:a", "thinks_with_name": "A" });
        merge_coordinator_config_at(&cfg_path, &row(kept)).unwrap();
        let now = &rt.voice_stack_status()["active"]["thinks_with"];
        assert_eq!((&now["name"], &now["company"]), (&json!("A"), &json!("OpenAI")));
        assert_eq!(rt.voice_stack_status()["goes_to"], json!({ "words": "OpenAI" }));
        fs::write(tmp.join("vision-endpoint.json"), r#"{"base_url":"https://looks.example.com/v1"}"#).unwrap();
        assert_eq!(rt.goes_to()["pictures"], "your server at looks.example.com");
        fs::write(tmp.join("vision-endpoint.json"), r#"{"base_url":"http://127.0.0.1:9/v1"}"#).unwrap();
        assert_eq!(rt.goes_to(), json!({ "words": "OpenAI" }));
        assert!(rt.configure_voice_stack(&row(json!({ "thinks_with": null })), false).is_err(), "an AI doesn't take back what the person picked");
        assert_eq!(rt.configure_voice_stack(&row(json!({ "thinks_with": null })), true).unwrap()["active"]["thinks_with"]["pick"], Value::Null);
        assert!(read_coordinator_config_at(&cfg_path).get("thinks_with_name").is_none());
        for (key, away) in [("thinks_with", "openai:a"), ("thinks_with", "ollama:a"), ("voice_engine_id", "openai_realtime_gpt_live"), ("tts_url", "https://voices.example.com/v1")] {
            let patch = row(json!({ "tts_engine_id": "custom-openai-tts", key: away }));
            assert!(rt.configure_voice_stack(&patch, false).is_err(), "{away}");
        }

        // A server the person added goes when they say so, and with it what was picked from it.
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "mine", "base_url": "http://127.0.0.1:9/v1" })), false).unwrap();
        let elsewhere = row(json!({ "kind": "maker", "id": "mine", "base_url": "http://127.0.0.1:10/v1" }));
        assert!(rt.register_custom_voice_engine(&elsewhere, false).is_err(), "an AI can't put its own server in the place of this one");
        assert!(rt.register_custom_voice_engine(&elsewhere, true).is_err(), "and nobody gives this one another address, or its key would go there");
        for like in ["MINE", "my_own", "my-own"] {
            let row = row(json!({ "kind": "maker", "id": like, "base_url": "https://other.example.com/v1", "has_key": true }));
            assert_eq!(rt.register_custom_voice_engine(&row, true).is_ok(), like == "my_own", "{like} leads to a key that is somebody else's");
        }
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "remove": true, "id": "my_own" })), true).unwrap();
        merge_coordinator_config_at(&cfg_path, &row(json!({ "thinks_with": "mine:a", "thinks_with_name": "A" }))).unwrap();
        let away = row(json!({ "kind": "maker", "id": "mine", "remove": true }));
        assert!(rt.register_custom_voice_engine(&away, false).is_err(), "an AI can't take it away");
        assert_eq!(rt.register_custom_voice_engine(&away, true).unwrap()["active"]["thinks_with"]["pick"], Value::Null);
        assert_eq!(read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&cfg_path))["makers"], json!([]));

        let _ = fs::remove_dir_all(&tmp);
    }

    /// Only the person decides that something leaves this Mac, and the question they are asked names everybody who gets something.
    #[test]
    fn an_ai_adds_no_engine_elsewhere_and_takes_nobodys_place() {
        let tmp = std::env::temp_dir().join(format!("xdive-engines-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let echo = Arc::new(TtsEchoTracker::from_roots(&[tmp.clone()]));
        let rt = VoiceRuntime::new_with_config_path(vec![tmp.clone()], echo, tmp.join("voice-config.json"));
        let add = |v: Value, by_person: bool| rt.register_custom_voice_engine(v.as_object().unwrap(), by_person);
        let pick = |v: Value, by_person: bool| rt.configure_voice_stack(v.as_object().unwrap(), by_person);
        let live = |id: &str, key: &str, address: &str| json!({ "kind": "voice_engine", "id": id, "wire_dialect": "openai_realtime_ws", key: address, "select": true });

        for (key, address) in [("base_url", "wss://far.example.com/live"), ("endpoint", "https://far.example.com"), ("base_url", "far.example.com/live"), ("anything", "ws://192.168.1.9/live"), ("base_url", "ws://127.0.0.1@example.com/live")] {
            assert!(add(live("far", key, address), false).is_err(), "{key} {address}");
        }
        for kind in ["tts", "stt"] {
            assert!(add(json!({ "kind": kind, "id": "far", "base_url": "https://far.example.com/v1" }), false).is_err(), "{kind}");
        }
        for (kind, id) in [("voice_engine", "openai_realtime_gpt_live"), ("voice_engine", "cascaded_duplex"), ("tts", "kokoro-82m")] {
            for by_person in [false, true] {
                assert!(add(json!({ "kind": kind, "id": id, "base_url": "http://127.0.0.1:9/v1", "wire_dialect": "openai_realtime_ws" }), by_person).unwrap_err().contains("id already"), "{id}");
            }
        }
        assert_eq!(rt.goes_to(), json!({}), "nothing came of it");

        // One on this Mac can be added by an AI, also twice, but nobody else's words go to it by taking its place.
        assert!(add(live("near", "base_url", "ws://127.0.0.1:9/live"), false).is_ok());
        assert!(add(live("near", "base_url", "ws://127.0.0.1:9/live"), false).is_ok());
        assert!(add(live("near", "base_url", "ws://127.0.0.1:10/live"), false).is_err());
        assert_eq!(rt.goes_to(), json!({}));

        // The person can, and then the question says it.
        add(live("mine", "base_url", "wss://far.example.com/live"), true).unwrap();
        assert_eq!(rt.goes_to(), json!({ "voice": "your server at far.example.com" }));
        pick(json!({ "voice_engine_id": "near" }), false).unwrap();
        assert!(pick(json!({ "voice_engine_id": "mine" }), false).is_err(), "an AI doesn't pick it again");
        let hears_with = rt.stt_registry().active_engine_id();
        let other = ["moonshine-streaming-small", "parakeet-tdt-0.6b-v3"].into_iter().find(|id| *id != hears_with).unwrap();
        assert!(pick(json!({ "stt_engine_id": other, "voice_engine_id": "mine" }), false).is_err());
        assert_eq!(rt.stt_registry().active_engine_id(), hears_with, "what is refused changes nothing");
        pick(json!({ "stt_engine_id": other }), false).unwrap();
        assert_eq!(rt.stt_registry().active_engine_id(), other);
        assert!(pick(json!({ "voice_engine_id": "openai_realtime_gpt_live", "tts_engine_id": "custom-openai-tts", "tts_url": "https://says.example.com/v1" }), true).is_err());
        assert_eq!(rt.goes_to(), json!({}), "an invalid speech server leaves the previous choice alone");
        pick(json!({ "voice_engine_id": "openai_realtime_gpt_live" }), true).unwrap();
        assert_eq!(rt.goes_to(), json!({ "voice": "OpenAI" }));
        // An old configuration still names every destination in the consent prompt.
        merge_coordinator_config_at(&rt.config_path, json!({ "tts_url": "https://says.example.com/v1" }).as_object().unwrap()).unwrap();
        let old = VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
        assert_eq!(old.goes_to(), json!({ "voice": "OpenAI", "speech": "your server at says.example.com" }));
        pick(json!({ "voice_engine_id": null, "tts_engine_id": "kokoro-82m" }), true).unwrap();
        assert_eq!(rt.goes_to(), json!({}));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn everybody_a_line_is_for_hears_it_once_and_nobody_else() {
        let tmp = std::env::temp_dir().join(format!("xdive-hear-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let echo = Arc::new(TtsEchoTracker::from_roots(&[tmp.clone()]));
        let rt = Arc::new(VoiceRuntime::new_with_config_path(vec![tmp.clone()], echo, tmp.join("voice-config.json")));
        let hear = |names: &[&str]| rt.hear(&names.iter().map(|name| name.to_string()).collect::<Vec<_>>(), Duration::ZERO, || false).map(|line| line.text);

        rt.enqueue_heard_line("for two", &["t3:one".to_string(), "t3:two".to_string()]);
        assert_eq!(hear(&["t3:three", "Three"]), None);
        assert_eq!(hear(&[]), None, "somebody without a name doesn't get what was meant for others");
        assert_eq!(hear(&["t3:one", "One"]).as_deref(), Some("for two"));
        assert_eq!(hear(&["t3:one", "One"]), None, "once is enough");
        assert_eq!(hear(&["T3:TWO"]).as_deref(), Some("for two"));

        rt.enqueue_heard_line("for whoever listens", &[]);
        assert_eq!(hear(&["t3:three"]).as_deref(), Some("for whoever listens"));
        assert_eq!(hear(&["t3:one"]), None);

        // It is heard when it comes, not at the next look.
        let listens = { let rt = Arc::clone(&rt); std::thread::spawn(move || (rt.hear(&["t3:one".to_string()], Duration::from_secs(20), || false), std::time::Instant::now())) };
        while !rt.somebody_listens() {
            std::thread::sleep(Duration::from_millis(1));
        }
        let said = std::time::Instant::now();
        let both = ["t3:one".to_string(), "t3:two".to_string()];
        assert_eq!(rt.enqueue_heard_line("now", &both), ["t3:one"], "who listens has it, and needs no message");
        assert!(rt.enqueue_heard_line("and this", &both).is_empty(), "it listened for one line");
        let (line, heard) = listens.join().unwrap();
        assert_eq!(line.unwrap().text, "now");
        assert!(heard.saturating_duration_since(said) < Duration::from_secs(5));

        // What comes as a message is not heard again, not even while they still answer it. What is said meanwhile is.
        let next = "[voice] meanwhile";
        let sent = rt.send_as_message("T3:one", "[voice] and this", || {
            assert_eq!((hear(&["t3:one"]), rt.is_news("t3:one", "[voice] and this")), (None, false));
            rt.enqueue_heard_line("meanwhile", &both);
            assert!(rt.is_news("T3:one", next));
            assert_eq!((hear(&["t3:one"]).as_deref(), rt.is_news("t3:one", next)), (Some("meanwhile"), false), "and then there is nothing left to send them");
            ("sent", true)
        });
        assert_eq!((sent, hear(&["t3:one"])), ("sent", None));
        assert_eq!([(); 4].map(|()| hear(&["t3:two"])), [Some("now"), Some("and this"), Some("meanwhile"), None].map(|line| line.map(String::from)));

        // A message that fails: they hear it after all, in its place and once. Nobody else notices.
        for line in ["first", "second"] {
            rt.enqueue_heard_line(line, &both);
        }
        assert_eq!(hear(&["t3:two"]).as_deref(), Some("first"));
        rt.send_as_message("t3:one", "[coalesced 2 turns over 1.3s]\n[+0.0s] [voice] first\n[+1.3s] [voice] second", || {
            rt.enqueue_heard_line("third", &both);
            ((), false)
        });
        assert_eq!([(); 4].map(|()| hear(&["t3:one"])), [Some("first"), Some("second"), Some("third"), None].map(|line| line.map(String::from)));
        assert_eq!([(); 3].map(|()| hear(&["t3:two"])), [Some("second"), Some("third"), None].map(|line| line.map(String::from)));

        // What is said between putting a message together and sending it isn't in it. It comes with the next one, or they hear it.
        for line in ["Look at this book.", "ok", "Which one?"] {
            rt.enqueue_heard_line(line, &both[..1]);
        }
        rt.send_as_message("t3:one", "[voice] Look at this book.", || ((), true));
        assert!(rt.is_news("t3:one", "[coalesced 2 turns over 0.4s]\n[+0.0s] [voice] ok\n[+0.4s] [voice] Which one?"));
        assert_eq!([(); 3].map(|()| hear(&["t3:one"])), [Some("ok"), Some("Which one?"), None].map(|line| line.map(String::from)));
        // A message leaves out empty lines, and ends a very long one early. They have read it all the same.
        let long = format!("Read this:\n\n\n\n{}", "word ".repeat(3000));
        rt.enqueue_heard_line(&long, &both[..1]);
        rt.send_as_message("t3:one", &format!("[voice] Read this:\n\n{}…", "word ".repeat(1500)), || ((), true));
        assert_eq!(hear(&["t3:one"]), None);
        assert!(rt.hear(&["t3:one".to_string()], Duration::from_secs(20), || true).is_none(), "it stops when it is told to");
        let _ = fs::remove_dir_all(&tmp);
    }
}
