//! Native Pure-Rust Voice Hot Path (`crates/xdive-daemon/src/voice/`).
//!
//! Replaces the 1.17 GB Python `:8767` `/v1/session` voice brain with in-process Rust:
//! - `audio_capture`: 13-byte `MediaFrame` codec, `AudioRingBuffer`, `liblive_audio_dsp.dylib` DSP, `ort` Silero VAD, barge-in
//! - `ring_buffer`: Zero-copy power-of-two `AudioRingBuffer` (262,144 × i16, 512 KB)
//! - `stt_registry`: The engines on this Mac that can hear (`voice-engines.json`, fail-closed SPDX gate), and the person's own words
//! - `smart_turn`: Smart Turn v3.2 semantic EOT ONNX scorer (`silence_floor_ms: 600` + prosodic fallback)
//! - `clause_fsm`: Dual-clock `ClauseBoundaryFsm` + Pattern 65 speculative taint & rollback ledger
//! - `kaldi_fbank`: Pure-Rust FFT + 80-bin Kaldi Fbank (WeSpeaker) + 128-bin NeMo log-mel (Parakeet)
//! - `speaker_gate`: WeSpeaker ONNX + `libspeaker_attribution.dylib` voiceprint gate (sticky epoch cache)
//! - `parakeet_stt`: Parakeet TDT 0.6B v3 ONNX (`ort`, INT8-first, zero per-step clones)
//! - `turn_pipeline`: `potion32m_pure_turn.onnx` (`memmap2` safetensors) + `libturn_router.dylib` + dual-clock profile
//! - `fast_reply`: Brings what was said to the AIs it is for, and has xdive's own answer said
//! - `thinks_with`: Where the voice's own answers come from: the model on this Mac or the one that is picked
//! - `hears_with`: Who writes down what a person says: the one that is picked, or the next one on this Mac when that one can't
//! - `speaks_with`: Who says a line out loud: the voice that is picked, or another one when that one can't
//! - `session_ws`: Full 46-event `Protocol.swift` `/v1/session` WebSocket server

pub mod audio_capture;
pub mod clause_fsm;
pub mod fast_reply;
pub mod hears_with;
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
pub mod speaks_with;
pub mod stt_registry;
pub mod thinks_with;
pub mod turn_pipeline;

use crate::endpoint_cfg::{own_server_address, your_server_elsewhere};
use crate::state::DaemonState;
use crate::voice::audio_capture::SileroVadModel;
use crate::voice::fast_reply::{default_coordinator_config_path, merge_coordinator_config_at, read_coordinator_config_at};
use crate::voice::own_voice_echo::TtsEchoTracker;
use crate::voice::parakeet_stt::SttResult;
use crate::voice::smart_turn::SmartTurnOnnxScorer;
use crate::voice::speaker_gate::{SpeakerGateDecision, SpeakerGateEngine};
use crate::voice::stt_registry::{EarlybirdSidecarAdapter, SttHypothesis, SttRegistry};
use crate::voice::turn_pipeline::{
    load_ai_interruption_modes, load_turn_release_profile, resolve_ai_interruption_mode,
    AiInterruptionModePolicy, PotionTurnClassifier, TurnReleaseProfile,
};
use serde::{Deserialize, Serialize};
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
        // A name or an instruction in the mark is never a line the person said.
        let words = |text: &str| text.lines().flat_map(|line| {
            let line = line.trim_start();
            let line = line.strip_prefix("[+").and_then(|s| s.split_once("s] ")).map_or(line, |(_, words)| words);
            let line = line.strip_prefix("[voice").filter(|s| s.starts_with([']', ' ', ',']))
                .and_then(|s| s.split_once(']')).map_or(line, |(_, words)| words);
            line.split_whitespace()
        }).collect::<Vec<_>>().join(" ");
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
        if base.iter().any(|row| row["id"] == id || row["is_own"] != true && row["transport_adapter_id"] == id) {
            continue;
        }
        let mut row = extra.clone();
        row["is_own"] = json!(true);
        base.push(row);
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
                .unwrap_or_else(|_| json!({ "engines": [] }))
        });
    let overlay = read_custom_voice_engines_overlay(custom_path);
    if let (Some(arr), Some(extras)) = (
        base.get_mut("engines").and_then(|v| v.as_array_mut()),
        overlay.get("voice_engines").and_then(|v| v.as_array()),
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
pub(crate) const UNKNOWN_CALLER: &str = "An app on this Mac";

/// Who gets the person's voice from this live engine, by the name they know. None: it stays on this Mac.
fn who_gets_the_voice(engine: &Value) -> Option<String> {
    if engine["requires_explicit_user_pick"] == true {
        let name = engine["display_name"].as_str().or(engine["id"].as_str()).unwrap_or_default();
        return Some(thinks_with::company(engine["provider"].as_str().unwrap_or_default()).unwrap_or_else(|| name.split(" (").next().unwrap_or(name).to_string()));
    }
    LIVE_ADDRESSES.iter().filter_map(|key| engine[*key].as_str()).find_map(your_server_elsewhere)
}

/// Which setting names the one of these that is picked.
fn pick_of(list: &str) -> &'static str {
    match list {
        "voice_engines" => "voice_engine_id",
        "tts_engines" => "tts_engine_id",
        "makers" => "thinks_with",
        _ => "stt_engine_id",
    }
}

fn part_of_list(list: &str) -> &'static str {
    match list {
        "voice_engines" => "live",
        "tts_engines" => "speaks",
        "makers" => "thinks",
        _ => "hears",
    }
}

fn part_keys(part: &str) -> &'static [&'static str] {
    match part {
        "thinks" => &["thinks_with", "thinks_with_name"],
        "hears" => &["stt_engine_id"],
        "speaks" => &["tts_engine_id", "tts_voice", "tts_tone"],
        "live" => &["voice_engine_id"],
        _ => &[],
    }
}

fn part_label(part: &str) -> &str {
    match part {
        "thinks" => "who answers you",
        "hears" => "who hears you",
        "speaks" => "who speaks",
        "live" => "who hears you live",
        _ => part,
    }
}

const PICK_KEYS: [&str; 7] = [
    "voice_engine_id",
    "stt_engine_id",
    "tts_engine_id",
    "tts_voice",
    "tts_tone",
    "thinks_with",
    "thinks_with_name",
];

fn snapshot_picks(cfg: &Value) -> Map<String, Value> {
    PICK_KEYS
        .iter()
        .map(|&key| (key.to_string(), cfg.get(key).cloned().unwrap_or(Value::Null)))
        .collect()
}

fn same_address(array_key: &str, a: &Value, b: &Value) -> bool {
    match array_key {
        "tts_engines" => a.get("default_base_url") == b.get("default_base_url"),
        "voice_engines" => LIVE_ADDRESSES.iter().all(|k| a.get(*k) == b.get(*k)),
        _ => a.get("base_url") == b.get("base_url"),
    }
}

fn join_words(items: &[String]) -> String {
    match items {
        [] => String::new(),
        [one] => one.clone(),
        [first @ .., last] => format!("{} and {last}", first.join(", ")),
    }
}

fn describe_change(by: &str, parts: &[String], places: &Map<String, Value>) -> String {
    let place = |part: &str| places.get(part).and_then(Value::as_str).unwrap_or("on this Mac");
    if let [part] = parts {
        return format!("{by} picked {}: {}.", part_label(part), place(part));
    }
    let first = parts.first().map(|p| place(p)).unwrap_or("on this Mac");
    if parts.iter().all(|p| place(p) == first) {
        let roles: Vec<String> = parts.iter().map(|p| part_label(p).to_string()).collect();
        return format!("{by} picked {}: {first}.", join_words(&roles));
    }
    let items: Vec<String> = parts.iter().map(|p| format!("{} ({})", part_label(p), place(p))).collect();
    format!("{by} picked {}.", join_words(&items))
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
struct RemovedServer {
    list: String,
    row: Value,
}

/// Kept in one place until the person answers it: what was picked before the first unanswered change, and who changed it.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
struct PendingChange {
    by: String,
    before: Map<String, Value>,
    #[serde(default)]
    removed_servers: Vec<RemovedServer>,
    parts: Vec<String>,
}

fn picked_id<'a>(config: &'a Value, list: &str) -> Option<&'a str> {
    let pick = config[pick_of(list)].as_str()?;
    if list == "makers" { pick.split(':').next() } else { Some(pick) }
}

/// Where the row of a live engine says who hears the person.
const LIVE_ADDRESSES: [&str; 4] = ["base_url", "default_endpoint", "endpoint", "url"];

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
    /// What is said out loud now.
    speaking: Arc<speaks_with::Now>,
    /// Who couldn't hear at the last try.
    hearing: Arc<hears_with::Now>,
    ai_interruption_mode: RwLock<AiInterruptionModePolicy>,
    voice_stack_gen: AtomicU64,
    silero: OnceLock<Arc<SileroVadModel>>,
    stt_registry: OnceLock<Arc<SttRegistry>>,
    smart_turn: OnceHere<SmartTurnOnnxScorer>,
    earlybird_sidecar: OnceLock<Option<Arc<EarlybirdSidecarAdapter>>>,
    potion: OnceLock<Option<Arc<PotionTurnClassifier>>>,
    speaker_gate: OnceHere<SpeakerGateEngine>,
    #[cfg(test)]
    pub(super) gate_for_test: Mutex<Option<SpeakerGateDecision>>,
    active_sessions: Mutex<HashSet<String>>,
    heard: Mutex<HeardLines>,
    spoken_problems: Mutex<HashMap<&'static str, Instant>>,
    pending_change: Mutex<Option<PendingChange>>,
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
        if cfg_val["tts_engine_id"] == RETIRED_TTS || cfg_val["tts_backend"] == "native_macos_say" || cfg_val["tts_backend"] == "system_say" {
            let manifest: Value = serde_json::from_str(EMBEDDED_FALLBACK_TTS_ENGINES_JSON).unwrap_or_default();
            let default = speaks_with::default_engine(&manifest);
            let patch = Map::from_iter([
                ("tts_engine_id".to_string(), default["id"].clone()),
                ("tts_backend".to_string(), Value::Null),
                ("tts_url".to_string(), Value::Null),
                ("tts_voice".to_string(), default["default_voice"].clone()),
            ]);
            cfg_val = merge_coordinator_config_at(&config_path, &patch).unwrap_or_else(|_| {
                cfg_val.as_object_mut().unwrap().extend(patch);
                cfg_val
            });
        }
        let requested_mode = cfg_val
            .get("ai_interruption_mode")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let initial_mode = resolve_ai_interruption_mode(&discovery_roots, requested_mode);
        let pending = fs::read_to_string(config_path.with_file_name("voice-stack-change.json"))
            .ok()
            .and_then(|raw| serde_json::from_str::<PendingChange>(&raw).ok())
            .filter(|p| !p.parts.is_empty());
        let runtime = Self {
            this_mac: Arc::new(crate::litert_coreai::LiteRtHandle::discover()),
            discovery_roots,
            config_path,
            tts_echo,
            speaking: Arc::default(),
            hearing: Arc::default(),
            ai_interruption_mode: RwLock::new(initial_mode),
            voice_stack_gen: AtomicU64::new(1),
            silero: OnceLock::new(),
            stt_registry: OnceLock::new(),
            smart_turn: OnceHere::default(),
            earlybird_sidecar: OnceLock::new(),
            potion: OnceLock::new(),
            speaker_gate: OnceHere::default(),
            #[cfg(test)]
            gate_for_test: Mutex::default(),
            active_sessions: Mutex::new(HashSet::new()),
            heard: Mutex::default(),
            spoken_problems: Mutex::default(),
            pending_change: Mutex::new(pending),
            heard_bell: Condvar::new(),
        };
        if cfg_val["tts_url"].is_string() {
            if let Err(why) = speaks_with::bring_earlier_pick(&runtime.config_path, runtime.built_in_speaking_engines()) {
                eprintln!("[voice] could not keep the earlier speech server: {why}");
            }
        }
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

    fn built_in_speaking_engines(&self) -> Value {
        let given = find_tts_engines_json(&self.discovery_roots).and_then(|path| fs::read_to_string(path).ok());
        let given = given.and_then(|raw| serde_json::from_str::<Value>(&raw).ok()).filter(|all| all["engines"].is_array());
        given.unwrap_or_else(|| serde_json::from_str(EMBEDDED_FALLBACK_TTS_ENGINES_JSON).unwrap_or_default())
    }

    /// Everybody who can speak: the engines xdive knows, and the person's own servers.
    fn speaking_engines(&self) -> Value {
        speaks_with::with_own(self.built_in_speaking_engines(), &read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&self.config_path)))
    }

    /// Who says a line now. It is read from the settings each time, so a new pick counts from the next line on.
    pub fn speaker(&self) -> speaks_with::Speaker {
        let settings = read_coordinator_config_at(&self.config_path);
        speaks_with::Speaker::of(&self.speaking_engines(), &settings, Arc::clone(&self.tts_echo), Arc::clone(&self.speaking))
    }

    /// Everybody who can hear: the engines on this Mac, and the person's own servers.
    fn hearing_engines(&self) -> Vec<hears_with::Engine> {
        let registry = self.stt_registry();
        let _ = registry.reload_if_changed();
        hears_with::everybody(&registry, &read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&self.config_path)))
    }

    /// Who writes down what is said now. It is read from the settings each time, so a new pick counts from the next sentence on.
    pub fn listener(&self) -> hears_with::Listener {
        let settings = read_coordinator_config_at(&self.config_path);
        hears_with::Listener::of(self.hearing_engines(), &settings, Arc::clone(&self.hearing), Arc::clone(self.stt_registry().lexicon()))
    }

    /// Ends the line that is said now. A test never stops the real voice of the Mac it runs on.
    fn stop_speaking(&self) {
        #[cfg(not(test))]
        self.speaker().stop();
        #[cfg(test)]
        self.tts_echo.mark_tts_stopped();
    }

    /// Nobody goes on: neither an answer that is still on its way nor the line that is said now.
    pub fn be_quiet(&self) {
        fast_reply::cancel_active_voice_turns();
        self.stop_speaking();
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
        let mut stt_engines = hears_with::offered(self.hearing_engines());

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
                            "company": who_gets_the_voice(e),
                            "provider": e.get("provider").cloned().unwrap_or_else(|| json!("local")),
                            "wire_dialect": e.get("wire_dialect").cloned().unwrap_or_else(|| json!("local_cascade_inproc")),
                            "transport_adapter_id": e.get("transport_adapter_id").cloned().unwrap_or(Value::Null),
                            "billing_tier": e.get("billing_tier").cloned().unwrap_or_else(|| json!("free_local")),
                            "base_url": e.get("base_url").cloned().unwrap_or(Value::Null),
                            "is_own": e["is_own"] == true,
                            "default_base_url": LIVE_ADDRESSES.iter().find_map(|key| e[*key].as_str()),
                            "model": e.get("model").or_else(|| e.get("default_model")).cloned().unwrap_or(Value::Null),
                            "status": e.get("status").cloned().unwrap_or_else(|| json!("available")),
                            "missing": crate::state::DaemonState::voice_engine_missing(e),
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();

        let (default_int_mode_id, ai_modes) = load_ai_interruption_modes(&self.discovery_roots);
        let cfg = read_coordinator_config_at(&self.config_path);
        let (mut tts_engines, mut active) = speaks_with::offered(&self.speaking_engines(), &cfg);
        for (engines, whose) in [(&mut stt_engines, "hears"), (&mut tts_engines, "speaks")] {
            for engine in engines {
                engine["download"] = model_files::download(whose, engine["id"].as_str().unwrap_or_default());
            }
        }
        let hears = self.listener().hears();
        let active_int_mode = cfg
            .get("ai_interruption_mode")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty() && ai_modes.iter().any(|m| m.id == s.trim()))
            .map(|s| s.trim().to_string())
            .unwrap_or(default_int_mode_id);
        let live = Self::selected_voice(&voice_manifest, &cfg, None);
        active.extend([
            ("voice_engine_id".to_string(), json!(live.map(|engine| &engine["id"]))),
            ("stt_engine_id".to_string(), json!(speaks_with::text(&cfg, "stt_engine_id").or(hears.id.clone()))),
            ("hears".to_string(), json!(hears.id)),
            ("hears_why".to_string(), json!(hears.why)),
            ("ai_interruption_mode".to_string(), json!(active_int_mode)),
            ("thinks_with".to_string(), thinks_with::picked(&cfg, &custom_path)),
        ]);
        json!({
            "ok": true,
            "generation": self.voice_stack_gen(),
            "custom_registry_path": custom_path.display().to_string(),
            "voice_engines": voice_engines,
            "stt_engines": stt_engines,
            "tts_engines": tts_engines,
            "ai_interruption_modes": ai_modes,
            "active": active,
            "goes_to": self.goes_to_with(live),
            "changed_by_other": self.changed_by_other_json(&cfg, &custom_path, live),
        })
    }

    fn pending_change_path(&self) -> PathBuf {
        self.config_path.with_file_name("voice-stack-change.json")
    }

    fn save_pending_change(&self, pending: Option<&PendingChange>) {
        let path = self.pending_change_path();
        match pending {
            Some(p) => {
                if let Ok(encoded) = serde_json::to_string_pretty(p) {
                    let _ = crate::harness_attach::atomic_write_text(&path, &format!("{encoded}\n"), 0o600);
                }
            }
            None => {
                let _ = fs::remove_file(path);
            }
        }
    }

    fn effective_picks(&self, cfg: &Value) -> [Option<String>; 4] {
        let thinks = cfg["thinks_with"].as_str().map(String::from);
        let hears = speaks_with::text(cfg, "stt_engine_id").or_else(|| self.listener().hears().id);
        let speaks = speaks_with::text(cfg, "tts_engine_id")
            .or_else(|| speaks_with::default_engine(&self.speaking_engines())["id"].as_str().map(String::from));
        let custom_path = custom_voice_engines_path_for(&self.config_path);
        let manifest = load_voice_engines_manifest(&self.discovery_roots, &custom_path);
        let live = Self::selected_voice(&manifest, cfg, None).and_then(|e| e["id"].as_str().map(String::from));
        [thinks, hears, speaks, live]
    }

    fn place_of(&self, part: &str, cfg: &Value, custom_path: &Path, live: Option<&Value>) -> String {
        let who = match part {
            "thinks" => thinks_with::picked(cfg, custom_path)["company"].as_str().map(String::from),
            "hears" => self.listener().company().map(String::from),
            "speaks" => self.speaker().company().map(String::from),
            "live" => live.and_then(who_gets_the_voice),
            _ => None,
        };
        who.unwrap_or_else(|| "on this Mac".to_string())
    }

    fn changed_by_other_json(&self, cfg: &Value, custom_path: &Path, live: Option<&Value>) -> Value {
        let guard = self.pending_change.lock().unwrap_or_else(|e| e.into_inner());
        let Some(pending) = guard.as_ref() else {
            return Value::Null;
        };
        let mut places = Map::new();
        for part in &pending.parts {
            places.insert(part.clone(), Value::String(self.place_of(part, cfg, custom_path, live)));
        }
        let text = describe_change(&pending.by, &pending.parts, &places);
        json!({
            "by": pending.by,
            "parts": pending.parts,
            "places": places,
            "text": text,
            "before": pending.before,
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
        if let Some(server) = looks_with.as_deref().and_then(your_server_elsewhere) {
            all.insert("pictures".to_string(), Value::String(server));
        }
        if let Some(server) = self.speaker().company() {
            all.insert("speech".to_string(), Value::String(server.to_string()));
        }
        // Two can get it: whoever talks live, and whoever writes it down.
        let talks = live.and_then(who_gets_the_voice);
        let writes = self.listener().company().filter(|server| talks.as_deref() != Some(server)).map(String::from);
        let both: Vec<String> = talks.into_iter().chain(writes).collect();
        if !both.is_empty() {
            all.insert("voice".to_string(), Value::String(both.join(" and ")));
        }
        Value::Object(all)
    }

    /// Registers or updates a custom voice, TTS, STT, or maker server in `~/.xdive/custom-voice-engines.json`
    /// so UI, MCP (`voice__register_engine`), HTTP (`/api/voice-stack/register`), and CLI can add or remove
    /// models/engines with zero code edits and instant hot-reload. `by` is `None` for the person's own app,
    /// else the AI's name or `"An app on this Mac"`.
    pub fn register_custom_voice_engine(&self, payload: &Map<String, Value>, by: Option<&str>) -> Result<Value, String> {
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
            return self.remove_own(array_key, payload, by);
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
            for url in LIVE_ADDRESSES.iter().filter_map(|key| entry.get(*key)?.as_str()) {
                own_server_address(url)?;
            }
        } else if array_key == "makers" {
            entry = thinks_with::own_server(&entry)?;
        } else if array_key == "tts_engines" {
            if id == RETIRED_TTS || entry.get("protocol").and_then(Value::as_str) == Some("native_macos_say") {
                return Err("Choose a speech server on this Mac.".to_string());
            }
            entry = speaks_with::own_server(&entry, &self.speaking_engines())?;
        } else if array_key == "stt_engines" {
            entry = hears_with::own_server(&entry, &self.stt_registry())?;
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
                if array_key == "voice_engines" {
                    let alias = entry_val["transport_adapter_id"].as_str();
                    let clashes = list.iter().any(|r| {
                        r["id"] != id
                            && (r["transport_adapter_id"] == id
                                || alias.is_some_and(|a| r["id"] == a || r["transport_adapter_id"] == a))
                    });
                    if clashes {
                        return Err("There is a server with this id already. Take another id.".to_string());
                    }
                }
                if let Some(pos) = list
                    .iter()
                    .position(|r| r.get("id").and_then(|v| v.as_str()) == Some(id.as_str()))
                {
                    if !same_address(array_key, &list[pos], &entry_val) {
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

        if payload.get("select") == Some(&Value::Bool(true)) {
            if array_key == "makers" {
                return Err("pick one of its models with thinks_with, like mine:its-model".to_string());
            }
            return self.configure_voice_stack(&Map::from_iter([(pick_of(array_key).to_string(), Value::String(id))]), by);
        }
        Ok(self.voice_stack_status())
    }

    /// The ids of the engines xdive brings along are taken, and so are the names of the ways to them.
    fn is_ours(&self, id: &str) -> bool {
        let nothing_added = Path::new("");
        let (live, speaks) = (load_voice_engines_manifest(&self.discovery_roots, nothing_added), self.built_in_speaking_engines());
        let mut ours = [&live["engines"], &live["stt_engines"], &speaks["engines"]].into_iter().filter_map(Value::as_array).flatten();
        ours.any(|row| row["id"] == id || row["transport_adapter_id"] == id)
    }

    fn save_own(&self, doc: &Value) -> Result<(), String> {
        write_custom_voice_engines_overlay(&custom_voice_engines_path_for(&self.config_path), doc)?;
        self.voice_stack_gen.fetch_add(1, Ordering::AcqRel);
        Ok(())
    }

    /// Takes away an added server. When it was picked, nothing is picked any more.
    fn remove_own(&self, list: &str, payload: &Map<String, Value>, by: Option<&str>) -> Result<Value, String> {
        let id = payload.get("id").and_then(Value::as_str).unwrap_or_default();
        let guard = CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
        let mut own = read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&self.config_path));
        let mut removed_row: Option<Value> = None;
        if let Some(rows) = own.get_mut(list).and_then(Value::as_array_mut) {
            if let Some(pos) = rows.iter().position(|row| row["id"] == id) {
                removed_row = Some(rows.remove(pos));
            }
        }
        let key = pick_of(list);
        let is_picked = picked_id(&read_coordinator_config_at(&self.config_path), list) == Some(id);
        let removed = removed_row.as_ref().map(|row| RemovedServer { list: list.to_string(), row: row.clone() });
        // Stop the old speaker while its address is still known. A failed settings write must leave the server in place.
        if removed_row.is_some() && is_picked {
            self.save_voice_stack(&Map::from_iter([(key.to_string(), Value::Null)]), by, removed.clone())?;
        } else if let (Some(removed), Some(_)) = (removed, by) {
            let mut pending = self.pending_change.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(p) = pending.as_mut() {
                if picked_id(&Value::Object(p.before.clone()), list) == Some(id)
                    && !p.removed_servers.iter().any(|r| r.list == removed.list && r.row["id"] == id)
                {
                    p.removed_servers.push(removed);
                    self.save_pending_change(Some(p));
                }
            }
        }
        if removed_row.is_some() {
            self.save_own(&own)?;
            if list == "makers" {
                thinks_with::forget_the_key_of_server(id);
            }
        }
        drop(guard);
        Ok(self.voice_stack_status())
    }

    /// Atomically merge a subset of voice-stack settings into `voice-config.json` and hot-reload the live
    /// `AiInterruptionModePolicy` immediately (zero daemon restart required). `by` is `None` for the person's own app,
    /// else the AI's name or `"An app on this Mac"`.
    pub fn configure_voice_stack(&self, patch: &Map<String, Value>, by: Option<&str>) -> Result<Value, String> {
        // A pick must still mean the same server when it is saved.
        let guard = CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
        self.save_voice_stack(patch, by, None)?;
        drop(guard);
        Ok(self.voice_stack_status())
    }

    /// Answers an unanswered change made by an AI or another app. Only the person's own app may call this.
    pub fn answer_external_change(&self, take_back: bool) -> Result<Value, String> {
        let guard = CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
        let pending = self.pending_change.lock().unwrap_or_else(|e| e.into_inner()).take();
        if take_back {
            if let Some(pending) = pending {
                if !pending.removed_servers.is_empty() {
                    let own_path = custom_voice_engines_path_for(&self.config_path);
                    let mut doc = read_custom_voice_engines_overlay(&own_path);
                    let mut restored_any = false;
                    if let Some(obj) = doc.as_object_mut() {
                        for removed in &pending.removed_servers {
                            if !pending.parts.iter().any(|p| p == part_of_list(&removed.list)) {
                                continue;
                            }
                            let list = obj.entry(removed.list.clone()).or_insert_with(|| json!([]));
                            if let Some(arr) = list.as_array_mut() {
                                let id = removed.row["id"].as_str().unwrap_or_default();
                                if !id.is_empty() && arr.iter().all(|r| r["id"] != id) {
                                    arr.push(removed.row.clone());
                                    restored_any = true;
                                }
                            }
                        }
                    }
                    if restored_any {
                        self.save_own(&doc)?;
                    }
                }
                let mut restore = Map::new();
                for part in &pending.parts {
                    for &key in part_keys(part) {
                        restore.insert(key.to_string(), pending.before.get(key).cloned().unwrap_or(Value::Null));
                    }
                }
                if !restore.is_empty() {
                    if restore.contains_key("tts_engine_id") {
                        self.stop_speaking();
                    }
                    let merged = merge_coordinator_config_at(&self.config_path, &restore)?;
                    if restore.contains_key("thinks_with") {
                        self.prepare_thinker(&merged);
                    }
                    self.voice_stack_gen.fetch_add(1, Ordering::AcqRel);
                }
            }
        }
        self.save_pending_change(None);
        drop(guard);
        Ok(self.voice_stack_status())
    }

    fn save_voice_stack(&self, patch: &Map<String, Value>, by: Option<&str>, removed: Option<RemovedServer>) -> Result<(), String> {
        if patch.get("tts_url").is_some_and(|url| !url.is_null()) {
            return Err("Choose a speech server on this Mac.".to_string());
        }
        const ALLOWED_KEYS: &[&str] = &[
            "voice_engine_id",
            "stt_engine_id",
            "tts_engine_id",
            "tts_voice",
            "tts_tone",
            "ai_interruption_mode",
            "thinks_with",
        ];
        let custom_path = custom_voice_engines_path_for(&self.config_path);
        let before_cfg = read_coordinator_config_at(&self.config_path);
        let before_eff = self.effective_picks(&before_cfg);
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

        speaks_with::check(&mut clean_patch, &self.speaking_engines(), &before_cfg)?;

        if let Some(Value::String(id)) = clean_patch.get("stt_engine_id") {
            hears_with::check(id, &self.hearing_engines(), &self.hearing)?;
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
                arr.iter().find(|e| e["id"] == ve_id.as_str())
                    .or_else(|| arr.iter().find(|e| e["transport_adapter_id"] == ve_id.as_str()))
            });
            if found.is_none() {
                return Err(format!(
                    "unknown voice_engine_id '{ve_id}' (not present in voice-engines.json or custom-voice-engines.json)"
                ));
            }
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

        if clean_patch.contains_key("tts_engine_id") {
            // Afterwards nobody knows any more whom to tell to stop.
            self.stop_speaking();
        }
        let merged = merge_coordinator_config_at(&self.config_path, &clean_patch)?;
        if clean_patch.contains_key("thinks_with") {
            self.prepare_thinker(&merged);
        }

        let after_eff = self.effective_picks(&merged);
        let changed_parts: Vec<&'static str> = ["thinks", "hears", "speaks", "live"]
            .into_iter()
            .enumerate()
            .filter_map(|(i, part)| (before_eff[i] != after_eff[i]).then_some(part))
            .collect();
        if !changed_parts.is_empty() {
            let mut pending = self.pending_change.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(who) = by {
                match pending.as_mut() {
                    Some(existing) => {
                        existing.by = who.to_string();
                        for part in &changed_parts {
                            if !existing.parts.iter().any(|p| p == part) {
                                existing.parts.push((*part).to_string());
                            }
                        }
                        if let Some(r) = removed {
                            let id = r.row["id"].as_str().unwrap_or_default();
                            if !existing.removed_servers.iter().any(|e| e.list == r.list && e.row["id"] == id) {
                                existing.removed_servers.push(r);
                            }
                        }
                    }
                    None => {
                        *pending = Some(PendingChange {
                            by: who.to_string(),
                            before: snapshot_picks(&before_cfg),
                            removed_servers: removed.into_iter().collect(),
                            parts: changed_parts.iter().map(|s| (*s).to_string()).collect(),
                        });
                    }
                }
                self.save_pending_change(pending.as_ref());
            } else if let Some(existing) = pending.as_mut() {
                existing.parts.retain(|p| !changed_parts.contains(&p.as_str()));
                existing.removed_servers.retain(|r| existing.parts.iter().any(|p| p == part_of_list(&r.list)));
                if existing.parts.is_empty() {
                    *pending = None;
                }
                self.save_pending_change(pending.as_ref());
            }
        }

        // Hot-reload live AI interruption mode policy immediately (active WS sessions pick it up next tick!).
        if let Some(policy) = new_int_policy {
            if let Ok(mut g) = self.ai_interruption_mode.write() {
                *g = policy;
            }
        }
        self.voice_stack_gen.fetch_add(1, Ordering::AcqRel);
        Ok(())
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
        let speak_replies = cfg
            .get("speak_replies")
            .or_else(|| cfg.get("tts_enabled"))
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let muted = cfg.get("muted").and_then(|v| v.as_bool()).unwrap_or(false);
        json!({
            "ok": true,
            "tts_voice": self.speaker().voice(),
            "speech_rate": speaks_with::speed(&cfg),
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
        }
        Ok(self.voice_settings_get())
    }

    /// Whether this Mac hears when somebody talks, and then writes down what they say.
    pub fn is_native_ready(&self) -> bool {
        discover_ort_dylib().is_some() && discover_silero_onnx().is_some() && self.listener().hears().id.is_some()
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

    /// The engines on this Mac that can hear (`voice-engines.json` + fail-closed SPDX gate), and the person's own words.
    pub fn stt_registry(&self) -> Arc<SttRegistry> {
        Arc::clone(self.stt_registry.get_or_init(|| Arc::new(SttRegistry::load_from_roots(&self.discovery_roots))))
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

    /// Writes down a finished sentence. When nobody can, the error says why in plain words.
    pub fn transcribe_16k(&self, pcm_16k: &[i16]) -> Result<SttResult, String> {
        self.write_down(&self.listener(), pcm_16k)
    }

    /// The same, by somebody who was looked up before.
    pub fn write_down(&self, listener: &hears_with::Listener, pcm_16k: &[i16]) -> Result<SttResult, String> {
        let reg = self.stt_registry();
        reg.is_needed();
        let heard = listener.write_down(pcm_16k, 0, true);
        reg.set_ready(heard.is_ok()); // on a new Mac its files are still on their way
        let heard = heard?;
        let text = heard.as_ref().map(|heard| heard.text.clone()).unwrap_or_default();
        Ok(SttResult {
            token_count: text.split_whitespace().count(),
            text,
            latency_ms: heard.as_ref().map_or(0.0, |heard| heard.latency_ms),
            audio_duration_ms: ((pcm_16k.len() as u64) * 1000) / 16_000,
            engine: heard.map(|heard| format!("{}:{}", heard.engine_id, heard.variant_id)).unwrap_or_default(),
        })
    }

    /// What was said so far, while the person still talks. Only an engine on this Mac is asked for that.
    pub fn transcribe_so_far(&self, pcm_16k: &[i16], span_start: u64) -> Option<SttHypothesis> {
        self.listener().write_down(pcm_16k, span_start, false).ok()?.filter(|heard| !heard.text.trim().is_empty())
    }

    pub(super) fn checks_voice(&self, state: &DaemonState) -> bool {
        if state.get_voice_gate()["voice_gate_enabled"] == false { return false; }
        #[cfg(test)]
        if self.gate_for_test.lock().unwrap().is_some() { return true; }
        self.speaker_gate().knows_a_voice()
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
        #[cfg(test)]
        if let Some(result) = self.gate_for_test.lock().unwrap().clone() { return result; }
        self.speaker_gate()
            .gate_utterance_16k_ex(state, pcm_16k, captured_during_tts, theirs_at)
    }

    pub fn readiness_summary(&self) -> Value {
        let ort_path = discover_ort_dylib();
        let silero_path = discover_silero_onnx();
        let smart_turn_path = SmartTurnOnnxScorer::discover_model_path();
        let wespeaker_path = discover_wespeaker_path();
        let profile = self.turn_profile();
        let hears = self.listener().hears();
        let native_ready = ort_path.is_some() && silero_path.is_some() && hears.id.is_some();
        json!({
            "native_voice_ready": native_ready,
            "ort_dylib_found": ort_path.is_some(),
            "ort_dylib_path": ort_path.map(|p| p.display().to_string()),
            "silero_vad_ready": silero_path.is_some(),
            "silero_vad_path": silero_path.map(|p| p.display().to_string()),
            "hears": hears.id,
            "hears_why": hears.why,
            "stt_registry": self.stt_registry().readiness_json(),
            // Smart Turn v3.2 semantic EOT readiness
            "smart_turn": {
                "model_found": smart_turn_path.is_some(),
                "model_path": smart_turn_path.map(|p| p.display().to_string()),
                "loaded_backend": self.smart_turn.so_far().map(|s| s.backend_name()),
                "silence_floor_ms": profile.turn_release_silence_floor_ms,
                "clause_threshold": profile.clause_smart_turn_threshold,
                "turn_release_threshold": profile.turn_release_smart_turn_threshold,
            },
            "wespeaker_onnx_ready": wespeaker_path.is_some(),
            "wespeaker_onnx_path": wespeaker_path.map(|p| p.display().to_string()),
            "potion_loaded": self.potion.get().and_then(|o| o.as_ref()).is_some(),
            "active_sessions": self.active_session_count(),
            "turn_profile": profile,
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
    use crate::endpoint_cfg::stand_in::{elsewhere, nobody, server_at};
    use crate::voice::hears_with::stand_in::Hearer;

    /// One service, two turns. Both endpoints are loopback fixtures. No speaker or microphone is opened.
    #[test]
    fn a_change_in_settings_reaches_all_three_parts_of_the_next_turn() {
        let tmp = std::env::temp_dir().join(format!("xdive-next-turn-{}", std::process::id()));
        let rd = tmp.join("tools/talk-to-my-ais-by-voice/read-data");
        fs::create_dir_all(&rd).unwrap();
        let make = || server_at("127.0.0.1", |q| {
            let reply = if q.what.ends_with("/models") {
                json!({"data": [{"id": "first"}, {"id": "second"}]})
            } else if q.what.ends_with("/chat/completions") {
                json!({"choices": [{"message": {"role": "assistant", "content": q.json()["model"]}}]})
            } else {
                json!({"voices": [{"id": "record:voice:x-ann", "default": true}]})
            };
            (200, reply.to_string().into_bytes())
        });
        let ((one, first), (two, second)) = (make(), make());
        let entry = |id: &str, url: &str| json!({
            "id": id, "label": id, "protocol": "openai_audio_speech", "default_base_url": url,
            "default_voice": "record:voice:x-ann"
        });
        let voices = json!({
            "default_selection_policy": {"desktop_macos_arm64": "one", "fallback_engine_id": "one"},
            "engines": [entry("one", &one), entry("two", &two)]
        });
        fs::write(rd.join("tts-engines.json"), voices.to_string()).unwrap();
        let makers = json!({"makers": [{"id": "studio", "label": "Studio", "base_url": one}]});
        fs::write(tmp.join("custom-voice-engines.json"), makers.to_string()).unwrap();
        let config = tmp.join("voice-config.json");
        let echo = Arc::new(TtsEchoTracker::from_roots(std::slice::from_ref(&tmp)));
        let rt = VoiceRuntime::new_with_config_path(vec![tmp.clone()], echo, config.clone());
        let local = crate::litert_coreai::LiteRtHandle::unavailable();
        for (name, ears, voice) in [("first", "parakeet-ultra", "one"), ("second", "parakeet-tdt-0.6b-v3", "two")] {
            rt.stt_registry().stand_in(ears, Hearer::new(name, true));
            let patch = json!({"stt_engine_id": ears, "thinks_with": format!("studio:{name}"), "tts_engine_id": voice});
            let status = rt.configure_voice_stack(patch.as_object().unwrap(), None).unwrap();
            assert_eq!(status["active"]["hears"], ears);
            let heard = rt.transcribe_16k(&[0; 16_000]).unwrap().text;
            assert_eq!(heard, format!("{name} heard it all"));
            let (answer, model) = thinks_with::answer(&config, &local, "Be brief.", &heard, || {}).unwrap();
            assert_eq!(model, name);
            assert_eq!(answer, name);
            assert!(rt.speaker().say(&answer, None, 1.0, false).ok);
        }
        for (asked, name) in [(first, "first"), (second, "second")] {
            let calls = asked.lock().unwrap();
            let spoken: Vec<_> = calls.iter().filter(|q| q.what.ends_with("/audio/say")).map(|q| q.json()["input"].clone()).collect();
            assert_eq!(spoken, [json!(name)]);
        }
        fs::remove_dir_all(tmp).unwrap();
    }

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
                    rt.register_custom_voice_engine(change.as_object().unwrap(), None).unwrap();
                });
            }
        });
        assert_eq!(read_custom_voice_engines_overlay(&own)["makers"].as_array().unwrap().len(), 8);
        assert_eq!(fs::read_to_string(unrelated).unwrap(), "untouched");
    }

    #[test]
    fn speech_servers_check_address_format() {
        let rt = test_runtime("speech-address");
        for url in ["https://localhost:8183/v1", "ws://127.0.0.1:8183/v1"] {
            let row = json!({ "kind": "tts", "id": "mine", "base_url": url });
            assert!(rt.register_custom_voice_engine(row.as_object().unwrap(), Some("Emma")).unwrap_err().contains("this Mac"));
            let pick = json!({ "tts_engine_id": "custom-openai-tts", "tts_url": url });
            assert!(rt.configure_voice_stack(pick.as_object().unwrap(), None).is_err());
        }
        for url in ["http://169.254.169.254/latest/meta-data", "http://127.0.0.1:8183/v1\r\nX-Injected: 1"] {
            let patch = json!({ "tts_url": url });
            assert!(rt.configure_voice_stack(patch.as_object().unwrap(), None).is_err());
        }
        assert!(!custom_voice_engines_path_for(&rt.config_path).exists());
    }

    #[test]
    fn an_earlier_local_speech_address_survives_a_restart_without_adding_it_twice() {
        let rt = test_runtime("speech-migration");
        let (url, asked) = server_at("127.0.0.1", |_| (200, b"RIFF".to_vec()));
        let reopen = || VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
        let old = json!({ "tts_url": url, "tts_engine_id": "custom-openai-tts", "tts_voice": "my-voice" });
        fs::write(&rt.config_path, old.to_string()).unwrap();
        for _ in 0..2 {
            let again = reopen();
            assert_eq!(again.speaker().voice(), Some("my-voice"));
            assert!(again.speaker().say("test", None, 1.0, true).ok);
            let cfg = read_coordinator_config_at(&rt.config_path);
            let own = read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&rt.config_path));
            assert!(cfg.get("tts_url").is_none());
            assert_eq!(own["tts_engines"].as_array().unwrap().len(), 1);
            assert_eq!(cfg["tts_engine_id"], own["tts_engines"][0]["id"]);
        }
        assert_eq!(asked.lock().unwrap().len(), 2);
        assert_eq!(read_coordinator_config_at(&rt.config_path.with_extension("json.before")), old);
        fs::write(&rt.config_path, r#"{"tts_url":"https://says.example.org/v1"}"#).unwrap();
        assert_eq!(reopen().speaker().company(), None);
    }

    #[test]
    fn speech_readiness_checks_the_selected_address() {
        let rt = test_runtime("speech-probe");
        let (url, asked) = server_at("127.0.0.1", |request| match request.what.as_str() {
            "POST /v1/audio/speech" => (200, b"RIFF".to_vec()),
            _ => (200, br#"{"voices":["ok"]}"#.to_vec()),
        });
        let pick = json!({ "kind": "tts", "id": "mine", "base_url": url, "select": true });
        let status = rt.register_custom_voice_engine(pick.as_object().unwrap(), None).unwrap();
        let rows = status["tts_engines"].as_array().unwrap();
        let selected = rows.iter().find(|e| e["id"] == "mine").unwrap();
        assert_eq!(selected["reachable"], true);
        assert_eq!(selected["voices"], json!(["ok"]));
        assert_eq!(selected["default_base_url"], url);
        assert!(rt.speaker().say("test", None, 1.0, true).ok);
        assert!(asked.lock().unwrap().iter().any(|q| q.json()["input"] == "test"));
    }

    /// Whoever takes the name of a server that was removed must not get its key.
    #[test]
    fn the_key_of_a_removed_server_is_forgotten_at_once() {
        std::env::set_var("BYO_API_KEY_REMOVED_T6", "for-the-first-one");
        thinks_with::take_the_keys_of_servers();
        let rt = test_runtime("removed-key");
        let row = |v: Value| v.as_object().unwrap().clone();
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "removed-t6", "base_url": "https://good.example.com/v1", "has_key": true })), None).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "REMOVED_T6", "remove": true })), None).unwrap();
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_REMOVED_T6").as_deref(), Some("for-the-first-one"), "nobody of that name was there to remove");
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "removed-t6", "remove": true })), None).unwrap();
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_REMOVED_T6"), None);
    }

    #[test]
    fn reload_if_changed_preserves_active_stt_engine_id() {
        let rt = test_runtime("reload-hearing");
        let folder = rt.discovery_roots[0].join("tools/talk-to-my-ais-by-voice/read-data");
        fs::create_dir_all(&folder).unwrap();
        let path = folder.join("voice-engines.json");
        let mut manifest: Value = serde_json::from_str(EMBEDDED_FALLBACK_VOICE_ENGINES_JSON).unwrap();
        fs::write(&path, manifest.to_string()).unwrap();
        let reg = rt.stt_registry();
        let (first, second) = ("parakeet-ultra", "parakeet-tdt-0.6b-v3");
        reg.stand_in(second, Hearer::new("second", true));
        let pick = json!({ "stt_engine_id": second });
        rt.configure_voice_stack(pick.as_object().unwrap(), None).unwrap();
        for removed in [false, true] {
            std::thread::sleep(std::time::Duration::from_millis(20));
            manifest["about"] = json!("changed");
            if removed {
                manifest["stt_engines"].as_array_mut().unwrap().retain(|e| e["id"] != second);
            }
            fs::write(&path, manifest.to_string()).unwrap();
            assert!(reg.reload_if_changed().unwrap());
            reg.stand_in(first, Hearer::new("first", true));
            if !removed {
                reg.stand_in(second, Hearer::new("second", true));
            }
            assert_eq!(rt.listener().hears().id.as_deref(), Some(if removed { first } else { second }));
            assert_eq!(read_coordinator_config_at(&rt.config_path)["stt_engine_id"], second);
        }
    }

    #[test]
    fn an_ai_can_add_a_maker_named_in_the_saved_pick() {
        let rt = test_runtime("missing-maker");
        let saved = json!({"thinks_with":"studio:model:tag"});
        merge_coordinator_config_at(&rt.config_path, saved.as_object().unwrap()).unwrap();
        let maker = json!({"kind":"maker", "id":"studio", "base_url":"http://127.0.0.1:9/v1"});
        rt.register_custom_voice_engine(maker.as_object().unwrap(), Some("Emma")).unwrap();
        assert_eq!(read_coordinator_config_at(&rt.config_path)["thinks_with"], saved["thinks_with"]);
        rt.register_custom_voice_engine(maker.as_object().unwrap(), None).unwrap();
    }

    #[test]
    fn an_ai_can_add_pick_and_remove_servers_in_every_list() {
        let rt = test_runtime("server-picks");
        let (address, _) = server_at("127.0.0.1", |asked| (200, if asked.what.ends_with("/speech") { b"RIFF".to_vec() } else { br#"{"text":"hi"}"#.to_vec() }));
        for (kind, key) in [("voice_engine", "voice_engine_id"), ("stt", "stt_engine_id"), ("tts", "tts_engine_id")] {
            let id = format!("local-{kind}");
            let mut add = json!({ "kind": kind, "id": id, "base_url": address, "wire_dialect": "openai_realtime_ws" });
            let pick = json!({ key: id });
            rt.register_custom_voice_engine(add.as_object().unwrap(), Some("Emma")).unwrap();
            add["select"] = json!(true);
            rt.register_custom_voice_engine(add.as_object().unwrap(), Some("Emma")).unwrap();
            let again = VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
            assert_eq!(read_coordinator_config_at(&rt.config_path)[key], id);
            again.configure_voice_stack(pick.as_object().unwrap(), Some("Emma")).unwrap();
            let remove = json!({ "kind": kind, "id": id, "remove": true });
            let status = again.register_custom_voice_engine(remove.as_object().unwrap(), Some("Emma")).unwrap();
            assert_ne!(status["active"][key], id);
        }
    }

    #[test]
    fn custom_hearing_uses_the_real_registry_even_after_a_restart() {
        let rt = test_runtime("hearing");
        let (url, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"hola"}"#.to_vec()));
        let mut row = json!({ "kind": "stt", "id": "mine", "base_url": url, "languages": ["es"] });
        let status = rt.register_custom_voice_engine(row.as_object().unwrap(), None).unwrap();
        let mine = status["stt_engines"].as_array().unwrap().iter().find(|e| e["id"] == "mine").unwrap();
        assert_eq!(mine["ready"], true);
        assert_eq!(mine["languages"], json!(["es"]));
        row["select"] = json!(true);
        rt.register_custom_voice_engine(row.as_object().unwrap(), None).unwrap();
        assert_eq!(rt.listener().hears().id.as_deref(), Some("mine"));
        let again = VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
        assert_eq!(again.listener().hears().id.as_deref(), Some("mine"));
        assert_eq!(again.transcribe_16k(&[0; 16_000]).unwrap().text, "hola");
        let remove = json!({ "kind": "stt", "id": "mine", "remove": true });
        let status = again.register_custom_voice_engine(remove.as_object().unwrap(), None).unwrap();
        assert_ne!(status["active"]["stt_engine_id"], "mine");
        assert!(status["stt_engines"].as_array().unwrap().iter().all(|row| row["id"] != "mine"));
        let remote = json!({ "kind": "stt", "id": "remote", "base_url": "https://hear.example.org/v1" });
        assert!(again.register_custom_voice_engine(remote.as_object().unwrap(), Some("Emma")).is_err());
        let pick = json!({ "stt_engine_id": "remote" });
        assert!(again.configure_voice_stack(pick.as_object().unwrap(), Some("Emma")).is_err());
        assert!(read_coordinator_config_at(&rt.config_path).get("stt_engine_id").is_none());
        assert_ne!(again.listener().hears().id.as_deref(), Some("remote"));
    }

    #[test]
    fn retired_voice_is_replaced_once_by_the_manifest_default() {
        let rt = test_runtime("retired-voice");
        fs::write(&rt.config_path, json!({ "tts_engine_id": "system-say", "tts_backend": "native_macos_say",
            "tts_voice": "old", "keep": true }).to_string()).unwrap();
        let reopen = || VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
        let again = reopen();
        let manifest: Value = serde_json::from_str(EMBEDDED_FALLBACK_TTS_ENGINES_JSON).unwrap();
        let id = manifest["default_selection_policy"]["desktop_macos_arm64"].as_str().unwrap();
        let default = speaks_with::default_engine(&manifest);
        let saved = read_coordinator_config_at(&rt.config_path);
        assert_eq!(saved["tts_engine_id"], id);
        assert_eq!(saved["keep"], true);
        assert_eq!(saved["tts_voice"], default["default_voice"]);
        assert!(saved.get("tts_url").is_none() && saved.get("tts_backend").is_none());
        assert_eq!(again.speaker().voice(), default["default_voice"].as_str());
        assert!(again.voice_stack_status()["tts_engines"].as_array().unwrap().iter().all(|e| e["id"] != "system-say"));
        let (url, _) = server_at("127.0.0.1", |_| (200, b"RIFF".to_vec()));
        let row = json!({ "kind": "tts", "id": "replacement", "base_url": url });
        again.register_custom_voice_engine(row.as_object().unwrap(), None).unwrap();
        let pick = json!({ "tts_engine_id": "replacement" });
        again.configure_voice_stack(pick.as_object().unwrap(), None).unwrap();
        assert_eq!(reopen().voice_stack_status()["active"]["tts_engine_id"], "replacement");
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
    fn voice_stack_hot_reloads_who_speaks_stt_engine_and_custom_open_data_mode() {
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

        let has = json!({ "voices": [{ "id": "record:voice:x-ann" }, { "id": "record:voice:x-ben", "default": true }] }).to_string();
        let (voices, _) = server_at("127.0.0.1", move |_| (200, has.clone().into_bytes()));
        let speaks = |id: &str, url: &str| json!({ "id": id, "protocol": "openai_audio_speech", "default_base_url": url, "tones": ["normal", "happy"], "default_tone": "normal" });
        let engines = json!({
            "default_selection_policy": { "desktop_macos_arm64": "usual", "fallback_engine_id": "usual" },
            "own_server": { "protocol": "openai_audio_speech" },
            "engines": [speaks("usual", &voices), speaks("other", &voices), speaks("off", &nobody())],
        });
        fs::write(rd.join("tts-engines.json"), engines.to_string()).unwrap();

        let cfg_path = tmp.join("coordinator-config.json");
        let echo = Arc::new(TtsEchoTracker::from_roots(&[tmp.clone()]));
        let rt = VoiceRuntime::new_with_config_path(vec![tmp.clone()], echo, cfg_path.clone());
        let (ultra, v3) = (Hearer::new("ultra", true), Hearer::new("v3", true));
        rt.stt_registry().stand_in("parakeet-ultra", ultra.clone());
        rt.stt_registry().stand_in("parakeet-tdt-0.6b-v3", v3.clone());
        let heard = || rt.transcribe_16k(&[0; 16_000]).map(|heard| heard.text);
        let gen0 = rt.voice_stack_gen();

        let initial = rt.voice_stack_status();
        assert_eq!(initial["ok"], true);
        assert_eq!(initial["active"]["ai_interruption_mode"], "watchful");
        assert!(rt.turn_profile().stay_quiet_policy.quiet_for_viewers);
        fs::write(tmp.join("capabilities-settings.json"), r#"{"livestream_camera_quiet_mode": false}"#).unwrap();
        assert!(!rt.turn_profile().stay_quiet_policy.quiet_for_viewers);
        assert_eq!(initial["tts_engines"].as_array().unwrap().len(), 3);
        assert_eq!(initial["active"]["tts_engine_id"], "usual");
        assert_eq!(initial["stt_engines"].as_array().unwrap().len(), 2);
        assert!(initial["stt_engines"][0].get("download").is_some() && initial["tts_engines"][0].get("download").is_some());
        assert_eq!((&initial["active"]["stt_engine_id"], &initial["active"]["hears"]), (&json!("parakeet-ultra"), &json!("parakeet-ultra")));
        assert_eq!(heard().unwrap(), "ultra heard it all");

        let mut patch = Map::new();
        patch.insert("stt_engine_id".to_string(), json!("parakeet-tdt-0.6b-v3"));
        patch.insert("tts_engine_id".to_string(), json!("other"));
        patch.insert("tts_voice".to_string(), json!("x-ann"));
        patch.insert("tts_tone".to_string(), json!("happy"));
        patch.insert("ai_interruption_mode".to_string(), json!("coach_strict"));

        let updated = rt.configure_voice_stack(&patch, None).expect("configure_voice_stack should succeed");
        assert!(rt.voice_stack_gen() > gen0);
        assert_eq!(updated["active"]["stt_engine_id"], "parakeet-tdt-0.6b-v3");
        assert_eq!(updated["active"]["tts_engine_id"], "other");
        assert_eq!(updated["active"]["tts_voice"], "record:voice:x-ann");
        assert_eq!(updated["active"]["tts_tone"], "happy");
        assert_eq!(updated["active"]["ai_interruption_mode"], "coach_strict");

        // Verify live hot-reload took effect immediately without restart!
        assert_eq!(heard().unwrap(), "v3 heard it all");
        assert_eq!(rt.transcribe_so_far(&[0; 16_000], 0).unwrap().text, "v3 heard a part");
        assert_eq!(rt.speaker().voice(), Some("record:voice:x-ann"));
        assert_eq!(rt.active_ai_interruption_mode().id, "coach_strict");
        assert_eq!(rt.active_ai_interruption_mode().max_interjection_words, 6);

        // Verify atomic persistence on disk.
        let disk = read_coordinator_config_at(&cfg_path);
        assert_eq!(disk["tts_engine_id"], "other");
        assert_eq!(disk["ai_interruption_mode"], "coach_strict");

        // Verify what was picked is restored on startup in a fresh VoiceRuntime.
        let echo2 = Arc::new(TtsEchoTracker::from_roots(&[tmp.clone()]));
        let rt2 = VoiceRuntime::new_with_config_path(vec![tmp.clone()], echo2, cfg_path.clone());
        assert_eq!(rt2.voice_stack_status()["active"]["stt_engine_id"], "parakeet-tdt-0.6b-v3");
        assert_eq!(rt2.speaker().voice(), Some("record:voice:x-ann"));

        // The picked one is away: the other one hears, and Settings and a new session say so.
        *v3.is_here.lock().unwrap() = false;
        let now = &rt.voice_stack_status()["active"];
        assert_eq!((&now["stt_engine_id"], &now["hears"]), (&json!("parakeet-tdt-0.6b-v3"), &json!("parakeet-ultra")));
        assert_eq!(now["hears_why"], "Basic hearing isn't on this Mac yet, so Quick hearing writes down what you say.");
        assert_eq!((heard().unwrap().as_str(), &rt.readiness_summary()["hears"]), ("ultra heard it all", &json!("parakeet-ultra")));
        *ultra.is_here.lock().unwrap() = false;
        assert_eq!(rt.readiness_summary()["hears"], Value::Null);
        assert_eq!(heard().unwrap_err(), rt.voice_stack_status()["active"]["hears_why"].as_str().unwrap());
        *v3.is_here.lock().unwrap() = true;

        // What can't speak or hear like that can't be picked, and nothing changes.
        let row = |v: Value| v.as_object().unwrap().clone();
        for (patch, why) in [
            (json!({ "tts_engine_id": "does-not-exist" }), "Nobody who speaks is called does-not-exist."),
            (json!({ "tts_engine_id": "off" }), "off isn't running on this Mac."),
            (json!({ "stt_engine_id": "parakeet-ultra" }), "Quick hearing isn't on this Mac yet."),
            (json!({ "tts_voice": "x-cleo" }), "other has no voice called x-cleo."),
            (json!({ "tts_tone": "angry" }), "other has no tone called angry."),
        ] {
            let refused = rt.configure_voice_stack(&row(patch), None).unwrap_err();
            assert!(refused.starts_with(why), "{refused}");
        }
        assert_eq!(rt.speaker().voice(), Some("record:voice:x-ann"));
        assert_eq!(rt.voice_settings_get()["tts_voice"], "record:voice:x-ann");

        // Another engine has other voices.
        let usual = &rt.configure_voice_stack(&row(json!({ "tts_engine_id": "usual" })), None).unwrap()["active"];
        assert_eq!((&usual["tts_voice"], &usual["tts_tone"]), (&json!("record:voice:x-ben"), &json!("normal")));
        assert!(read_coordinator_config_at(&cfg_path).get("tts_voice").is_none());

        // A server of one's own is tried, and speaks from then on. Both the person and an AI can add, pick and remove it.
        // An identical retry keeps the same record. A different server cannot take its place.
        let check_retry = |original: &Map<String, Value>, another: String| {
            let saved = || read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&cfg_path));
            let before = saved();
            rt.register_custom_voice_engine(original, Some("Emma")).unwrap();
            assert_eq!(saved(), before);
            let mut changed = original.clone();
            changed.insert("base_url".into(), Value::String(another));
            assert!(rt.register_custom_voice_engine(&changed, Some("Emma")).unwrap_err().contains("id already"));
            assert!(rt.register_custom_voice_engine(&changed, None).unwrap_err().contains("id already"));
            assert_eq!(saved(), before);
        };
        let sound = |it: &crate::endpoint_cfg::stand_in::Question| if it.what.ends_with("/audio/speech") { (200, b"RIFF".to_vec()) } else { (404, Vec::new()) };
        let (mine, _) = server_at("127.0.0.1", sound);
        let added = row(json!({ "kind": "tts", "id": "mine", "base_url": mine, "select": true }));
        assert_eq!(rt.register_custom_voice_engine(&added, Some("Emma")).unwrap()["active"]["tts_engine_id"], "mine");
        check_retry(&added, server_at("127.0.0.1", sound).0);
        assert!(rt.register_custom_voice_engine(&added, None).is_ok());
        assert!(rt.register_custom_voice_engine(&row(json!({ "kind": "tts", "id": "usual", "base_url": mine })), None).is_err());
        let away = row(json!({ "kind": "tts", "id": "mine", "remove": true }));
        assert_eq!(rt.register_custom_voice_engine(&away, Some("Emma")).unwrap()["active"]["tts_engine_id"], "usual");

        // So does one that hears.
        let words = |_: &crate::endpoint_cfg::stand_in::Question| (200, br#"{ "text": "my server heard it" }"#.to_vec());
        let hears = row(json!({ "kind": "stt", "id": "ears", "base_url": server_at("127.0.0.1", words).0, "select": true }));
        assert_eq!(rt.register_custom_voice_engine(&hears, Some("Emma")).unwrap()["active"]["hears"], "ears");
        check_retry(&hears, server_at("127.0.0.1", words).0);
        assert_eq!(heard().unwrap(), "my server heard it");
        assert!(rt.transcribe_so_far(&[0; 16_000], 0).is_none());
        let away = row(json!({ "kind": "stt", "id": "ears", "remove": true }));
        assert_eq!(rt.register_custom_voice_engine(&away, Some("Emma")).unwrap()["active"]["hears"], "parakeet-tdt-0.6b-v3");

        // What is said can leave this Mac when picked by the person or an AI, and goes_to says where it goes.
        if let Some(host) = elsewhere() {
            let far = row(json!({ "kind": "tts", "id": "far", "base_url": server_at(&host, sound).0, "select": true }));
            let status = rt.register_custom_voice_engine(&far, Some("Emma")).unwrap();
            assert_eq!(status["goes_to"], json!({ "speech": format!("your server at {host}") }));
            assert!(status["changed_by_other"]["text"].as_str().is_some_and(|t| t.contains(&format!("your server at {host}"))));
            let away = row(json!({ "kind": "tts", "id": "far", "remove": true }));
            assert_eq!(rt.register_custom_voice_engine(&away, Some("Emma")).unwrap()["goes_to"], json!({}));
            let far = row(json!({ "kind": "stt", "id": "far", "base_url": server_at(&host, words).0, "select": true }));
            let status = rt.register_custom_voice_engine(&far, Some("Emma")).unwrap();
            assert_eq!(status["goes_to"], json!({ "voice": format!("your server at {host}") }));
            assert!(status["changed_by_other"]["text"].as_str().is_some_and(|t| t.contains(&format!("your server at {host}"))));
            let away = row(json!({ "kind": "stt", "id": "far", "remove": true }));
            assert_eq!(rt.register_custom_voice_engine(&away, Some("Emma")).unwrap()["goes_to"], json!({}));
        }

        // So does what the person says live. Taking an existing voice_engine id with another address is refused for everybody.
        let far = row(json!({ "kind": "voice_engine", "id": "far", "base_url": "wss://192.0.2.1:9/duplex", "wire_dialect": "openai_realtime_ws" }));
        assert!(rt.register_custom_voice_engine(&far, Some("Emma")).is_ok());
        let moved_far = row(json!({ "kind": "voice_engine", "id": "far", "base_url": "wss://192.0.2.2:9/duplex", "wire_dialect": "openai_realtime_ws" }));
        for by in [Some("Emma"), None] {
            assert_eq!(rt.register_custom_voice_engine(&moved_far, by).unwrap_err(), "There is a server with this id already. Take another id.");
        }
        assert!(rt.configure_voice_stack(&row(json!({ "voice_engine_id": "far" })), Some("Emma")).is_ok());
        let away = row(json!({ "kind": "voice_engine", "id": "far", "remove": true }));
        assert_ne!(rt.register_custom_voice_engine(&away, Some("Emma")).unwrap()["active"]["voice_engine_id"], "far");

        // Register a brand-new custom voice engine into custom-voice-engines.json and activate it live!
        let engine = json!({ "kind": "voice_engine", "id": "custom-duplex", "label": "Mine", "base_url": "ws://127.0.0.1:9/duplex", "wire_dialect": "openai_realtime_ws", "select": true });
        let added = rt.register_custom_voice_engine(&row(engine), Some("Emma")).expect("register_custom_voice_engine should succeed");
        assert_eq!(added["active"]["voice_engine_id"], "custom-duplex");
        assert_eq!(rt.resolve_voice_engine_entry(None).expect("must resolve custom engine")["id"], "custom-duplex");
        let thinks = json!({ "kind": "voice_engine", "id": "a", "base_url": "http://127.0.0.1:9/v1", "model": "b" });
        assert!(rt.register_custom_voice_engine(&row(thinks), None).unwrap_err().contains("maker"), "it would be ignored");

        // What the voice thinks with is picked and taken back by the person or an AI.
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
        assert_eq!(rt.configure_voice_stack(&row(json!({ "thinks_with": null })), Some("Emma")).unwrap()["active"]["thinks_with"]["pick"], Value::Null);
        assert!(read_coordinator_config_at(&cfg_path).get("thinks_with_name").is_none());
        assert!(rt.configure_voice_stack(&row(json!({ "voice_engine_id": "openai_realtime_gpt_live" })), Some("Emma")).is_ok());

        // A server goes when removed, and with it what was picked from it. Nobody gives an existing id another address.
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "mine", "base_url": "http://127.0.0.1:9/v1" })), Some("Emma")).unwrap();
        let elsewhere = row(json!({ "kind": "maker", "id": "mine", "base_url": "http://127.0.0.1:10/v1" }));
        assert!(rt.register_custom_voice_engine(&elsewhere, Some("Emma")).is_err(), "nobody puts another server in the place of this one");
        assert!(rt.register_custom_voice_engine(&elsewhere, None).is_err(), "and nobody gives this one another address, or its key would go there");
        for like in ["MINE", "my_own", "my-own"] {
            let row = row(json!({ "kind": "maker", "id": like, "base_url": "https://other.example.com/v1", "has_key": true }));
            assert_eq!(rt.register_custom_voice_engine(&row, Some("Emma")).is_ok(), like == "my_own", "{like} leads to a key that is somebody else's");
        }
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "remove": true, "id": "my_own" })), Some("Emma")).unwrap();
        merge_coordinator_config_at(&cfg_path, &row(json!({ "thinks_with": "mine:a", "thinks_with_name": "A" }))).unwrap();
        let away = row(json!({ "kind": "maker", "id": "mine", "remove": true }));
        assert_eq!(rt.register_custom_voice_engine(&away, Some("Emma")).unwrap()["active"]["thinks_with"]["pick"], Value::Null);
        assert_eq!(read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&cfg_path))["makers"], json!([]));

        let _ = fs::remove_dir_all(&tmp);
    }

    /// An AI adds and picks servers anywhere, while built-in ids and existing ids with another address stay refused for everybody.
    #[test]
    fn an_ai_adds_and_picks_anywhere_and_takes_nobodys_place() {
        let tmp = std::env::temp_dir().join(format!("xdive-engines-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let echo = Arc::new(TtsEchoTracker::from_roots(&[tmp.clone()]));
        let rt = VoiceRuntime::new_with_config_path(vec![tmp.clone()], echo, tmp.join("voice-config.json"));
        let add = |v: Value, by: Option<&str>| rt.register_custom_voice_engine(v.as_object().unwrap(), by);
        let pick = |v: Value, by: Option<&str>| rt.configure_voice_stack(v.as_object().unwrap(), by);
        let live = |id: &str, key: &str, address: &str| json!({ "kind": "voice_engine", "id": id, "wire_dialect": "openai_realtime_ws", key: address, "select": true });

        for (key, address) in [("base_url", "far.example.com/live"), ("base_url", "ws://127.0.0.1@example.com/live")] {
            assert!(add(live("bad", key, address), Some("Emma")).is_err(), "{key} {address}");
        }
        for (kind, id) in [("voice_engine", "openai_realtime_gpt_live"), ("voice_engine", "cascaded_duplex"), ("tts", "kokoro-82m")] {
            for by in [Some("Emma"), None] {
                assert!(add(json!({ "kind": kind, "id": id, "base_url": "http://127.0.0.1:9/v1", "wire_dialect": "openai_realtime_ws" }), by).unwrap_err().contains("id already"), "{id}");
            }
        }
        assert_eq!(rt.goes_to(), json!({}), "nothing came of it");

        // An AI can add and pick one on this Mac, also twice, and nobody can take its id with another address.
        let mut near = live("near", "base_url", "ws://127.0.0.1:9/live");
        near["select"] = json!(false);
        assert!(add(near.clone(), Some("Emma")).is_ok());
        assert!(add(near.clone(), Some("Emma")).is_ok());
        assert!(pick(json!({ "voice_engine_id": "near" }), Some("Emma")).is_ok());
        for by in [Some("Emma"), None] {
            assert_eq!(add(live("near", "base_url", "ws://127.0.0.1:10/live"), by).unwrap_err(), "There is a server with this id already. Take another id.");
        }
        assert_eq!(rt.goes_to(), json!({}));

        // An AI can add and pick a remote live engine too, and goes_to + changed_by_other say where it goes.
        let status = add(live("mine", "base_url", "wss://far.example.com/live"), Some("Emma")).unwrap();
        let company = |id: &str| status["voice_engines"].as_array().unwrap().iter().find(|e| e["id"] == id).unwrap()["company"].clone();
        assert_eq!(company("mine"), "your server at far.example.com");
        assert_eq!(company("openai_realtime_gpt_live"), "OpenAI");
        assert_eq!(company("near"), Value::Null);
        let mine = status["voice_engines"].as_array().unwrap().iter().find(|e| e["id"] == "mine").unwrap();
        assert_eq!(mine["is_own"], true);
        assert_eq!(mine["default_base_url"], "wss://far.example.com/live");
        assert_eq!(rt.goes_to(), json!({ "voice": "your server at far.example.com" }));
        assert_eq!(status["changed_by_other"]["text"], "Emma picked who hears you live: your server at far.example.com.");
        pick(json!({ "voice_engine_id": "near" }), Some("Emma")).unwrap();
        pick(json!({ "voice_engine_id": "mine" }), Some("Emma")).unwrap();
        let (hears_with, other) = ("parakeet-ultra", "parakeet-tdt-0.6b-v3");
        for id in [hears_with, other] { rt.stt_registry().stand_in(id, Hearer::new("hi", true)); }
        let hears = || rt.voice_stack_status()["active"]["hears"].clone();
        assert_eq!(hears(), hears_with);
        pick(json!({ "stt_engine_id": other }), Some("Emma")).unwrap();
        assert_eq!(hears(), other);
        assert!(pick(json!({ "voice_engine_id": "openai_realtime_gpt_live", "tts_engine_id": "custom-openai-tts", "tts_url": "https://says.example.com/v1" }), None).is_err());
        assert_eq!(rt.goes_to(), json!({ "voice": "your server at far.example.com" }), "an invalid speech server leaves the previous choice alone");
        pick(json!({ "voice_engine_id": "openai_realtime_gpt_live" }), Some("Emma")).unwrap();
        assert_eq!(rt.goes_to(), json!({ "voice": "OpenAI" }));

        // Whoever talks live and whoever writes it down both get what they say.
        if let Some(host) = elsewhere() {
            let (address, _) = server_at(&host, |asked| (200, if asked.what.ends_with("/speech") { b"RIFF".to_vec() } else { br#"{"text":""}"#.to_vec() }));
            for (kind, key) in [("tts", "tts_engine_id"), ("stt", "stt_engine_id")] {
                add(json!({ "kind": kind, "id": format!("far-{kind}"), "base_url": address }), Some("Emma")).unwrap();
                pick(json!({ key: format!("far-{kind}") }), Some("Emma")).unwrap();
            }
            let server = format!("your server at {host}");
            assert_eq!(rt.goes_to(), json!({ "voice": format!("OpenAI and {server}"), "speech": server }));
        }
        pick(json!({ "voice_engine_id": null, "stt_engine_id": null, "tts_engine_id": null }), None).unwrap();
        assert_eq!(rt.goes_to(), json!({}));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn an_unanswered_change_keeps_the_first_before_and_survives_restart_without_leaking_keys() {
        std::env::set_var("BYO_API_KEY_SECRET_BOX", "super-secret-key-9911");
        thinks_with::take_the_keys_of_servers();
        let rt = test_runtime("notice-undo");
        let (local_chat, _) = server_at("127.0.0.1", |_| (200, br#"{"data":[{"id":"m1"}]}"#.to_vec()));
        let (local_stt, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"ok"}"#.to_vec()));
        rt.stt_registry().stand_in("parakeet-ultra", Hearer::new("ultra", true));
        rt.stt_registry().stand_in("parakeet-tdt-0.6b-v3", Hearer::new("v3", true));
        let row = |v: Value| v.as_object().unwrap().clone();

        // Person sets up an initial custom STT server and picks it.
        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "mine-stt", "base_url": local_stt, "select": true })), None).unwrap();
        assert_eq!(rt.voice_stack_status()["changed_by_other"], Value::Null);

        // Emma switches hearing to a local model -> noticed as "on this Mac", and before keeps "mine-stt".
        let s1 = rt.configure_voice_stack(&row(json!({ "stt_engine_id": "parakeet-tdt-0.6b-v3" })), Some("Emma")).unwrap();
        assert_eq!(s1["changed_by_other"]["text"], "Emma picked who hears you: on this Mac.");
        assert_eq!(s1["changed_by_other"]["before"]["stt_engine_id"], "mine-stt");

        // Emma also removes "mine-stt" and adds a maker with a saved key and picks it:
        // before MUST stay from before the FIRST unanswered change, and the key MUST NOT appear anywhere.
        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "mine-stt", "remove": true })), Some("Emma")).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "secret-box", "base_url": local_chat, "has_key": true })), Some("Emma")).unwrap();
        let s2 = rt.configure_voice_stack(&row(json!({ "thinks_with": "secret-box:m1" })), Some("Emma")).unwrap();
        assert_eq!(s2["changed_by_other"]["before"]["stt_engine_id"], "mine-stt");
        assert_eq!(s2["changed_by_other"]["before"]["thinks_with"], Value::Null);
        assert_eq!(s2["changed_by_other"]["text"], "Emma picked who hears you and who answers you: on this Mac.");
        assert!(!s2.to_string().contains("super-secret-key-9911"));

        // A freshly opened runtime (app opened later / daemon restarted) sees the exact same notice.
        let reopened = VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
        let later = reopened.voice_stack_status();
        assert_eq!(later["changed_by_other"], s2["changed_by_other"]);
        assert!(!later.to_string().contains("super-secret-key-9911"));

        // Taking it back restores both "mine-stt" (even though Emma removed it!) and thinks_with = null.
        let back = reopened.answer_external_change(true).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        assert_eq!(back["active"]["stt_engine_id"], "mine-stt");
        assert_eq!(back["active"]["thinks_with"]["pick"], Value::Null);

        // Closing the notice (take_back: false) keeps the AI's change and clears the notice.
        let s3 = reopened.configure_voice_stack(&row(json!({ "thinks_with": "secret-box:m1" })), Some("Emma")).unwrap();
        assert_eq!(s3["changed_by_other"]["text"], "Emma picked who answers you: on this Mac.");
        let kept = reopened.answer_external_change(false).unwrap();
        assert_eq!(kept["changed_by_other"], Value::Null);
        assert_eq!(kept["active"]["thinks_with"]["pick"], "secret-box:m1");
    }

    #[test]
    fn speaker_marks_neither_lose_a_line_nor_consume_a_name_as_words() {
        let tmp = std::env::temp_dir().join(format!("xdive-mark-{}", std::process::id()));
        let echo = Arc::new(TtsEchoTracker::from_roots(&[tmp.clone()]));
        let rt = VoiceRuntime::new_with_config_path(vec![tmp.clone()], echo, tmp.join("voice-config.json"));
        for line in ["[voice · Pilot] first", "[voice] second", "Pilot"] {
            rt.enqueue_heard_line(line, &["chat".into()]);
        }
        let joined = "[coalesced 2 turns over 1s]\n[+0.0s] [voice] first\n[+1.0s] [voice · probably Pilot · 15:18:18] second";
        assert!(rt.is_news("chat", joined));
        rt.send_as_message("chat", joined, || ((), true));
        assert!(!rt.is_news("chat", joined));
        let hear = || rt.hear(&["chat".into()], Duration::ZERO, || false).map(|line| line.text);
        assert_eq!(hear().as_deref(), Some("Pilot"));
        assert_eq!(hear(), None);
        let _ = fs::remove_dir_all(tmp);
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
