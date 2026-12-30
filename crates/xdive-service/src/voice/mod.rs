//! Native Pure-Rust Voice Hot Path (`crates/xdive-service/src/voice/`).
//!
//! Replaces the 1.17 GB Python `:8767` `/v1/session` voice brain with in-process Rust:
//! - `audio_capture`: 13-byte `MediaFrame` codec, `AudioRingBuffer`, `liblive_audio_dsp.dylib` DSP, `ort` Silero VAD, barge-in
//! - `ring_buffer`: Zero-copy power-of-two `AudioRingBuffer` (262,144 × i16, 512 KB)
//! - `stt_registry`: The engines on this Mac that can hear (`voice-engines.json`, fail-closed SPDX gate), and the person's own words
//! - `smart_turn`: Smart Turn v3.2 semantic EOT ONNX scorer (`silence_floor_ms: 600` + prosodic fallback)
//! - `clause_fsm`: Dual-clock `ClauseBoundaryFsm` + Pattern 65 speculative taint & rollback ledger
//! - `kaldi_fbank`: Pure-Rust FFT + 80-bin Kaldi Fbank (WeSpeaker) + 128-bin NeMo log-mel (Parakeet)
//! - `speaker_gate`: WeSpeaker ONNX + `libspeaker_attribution.dylib` voiceprint gate (sticky utterance cache)
//! - `parakeet_stt`: Parakeet TDT 0.6B v3 ONNX (`ort`, INT8-first, zero per-step clones)
//! - `turn_pipeline`: `potion32m_pure_turn.onnx` (`memmap2` safetensors) + `libturn_router.dylib` + dual-clock profile
//! - `fast_reply`: Brings what was said to the AIs it is for, and has xdive's own answer said
//! - `thinks_with`: Where the voice's own answers come from: the model on this Mac or the one that is picked
//! - `hears_with`: Who writes down what a person says: the one that is picked, or the next one on this Mac when that one can't
//! - `speaks_with`: Who says a line out loud: the voice that is picked, or another one when that one can't
//! - `session_ws`: Full 46-event `Protocol.swift` `/v1/session` WebSocket server

pub mod audio_capture;
pub mod clause_fsm;
pub mod delivery_receipt;
pub mod fast_reply;
pub mod hears_with;
pub mod kaldi_fbank;
mod live_sentence;
pub mod model_files;
pub mod names;
pub mod own_voice;
pub mod own_voice_echo;
pub mod own_voice_level;
pub(crate) mod private_replies;
pub mod parakeet_stt;
pub mod ring_buffer;
pub(crate) mod room;
pub mod session_ws;
pub mod smart_turn;
pub mod speaker_gate;
mod shelf;
pub mod speaks_with;
pub mod stt_registry;
pub mod thinks_with;
pub(crate) mod traits;
pub mod turn_pipeline;

use crate::endpoint_cfg::{own_server_address, your_server_elsewhere};
use crate::state::ServiceState;
use crate::voice::audio_capture::SileroVadModel;
use crate::voice::fast_reply::{default_coordinator_config_path, merge_coordinator_config_at, read_coordinator_config_at};
use crate::voice::own_voice_echo::TtsEchoTracker;
use crate::voice::parakeet_stt::SttResult;
use crate::voice::smart_turn::SmartTurnOnnxScorer;
use crate::voice::speaker_gate::{SpeakerGateDecision, SpeakerGateEngine};
use crate::voice::stt_registry::{EarlybirdSidecarAdapter, SttHypothesis, SttRegistry};
use crate::voice::turn_pipeline::{
    load_ai_interruption_modes, load_turn_release_profile, resolve_ai_interruption_mode,
    AiInterruptionModePolicy, TurnReleaseProfile,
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
            .with_name("xdive-service")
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
        let trimmed = env_p.trim();
        if trimmed.is_empty() || trimmed == "0" || trimmed.eq_ignore_ascii_case("none") {
            return None;
        }
        let p = PathBuf::from(trimmed);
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
    /// Originating user turn number when this utterance was queued (0 if untagged).
    pub started_at_turn: u64,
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

fn voice_engines_manifest_with(roots: &[PathBuf], overlay: &Value) -> Value {
    let mut base = find_voice_engines_json(roots)
        .and_then(|p| fs::read_to_string(&p).ok())
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .filter(|v| v.get("engines").and_then(|e| e.as_array()).is_some())
        .unwrap_or_else(|| {
            serde_json::from_str(EMBEDDED_FALLBACK_VOICE_ENGINES_JSON)
                .unwrap_or_else(|_| json!({ "engines": [] }))
        });
    if let (Some(arr), Some(extras)) = (
        base.get_mut("engines").and_then(|v| v.as_array_mut()),
        overlay.get("voice_engines").and_then(|v| v.as_array()),
    ) {
        merge_engine_array_by_id(arr, extras);
    }
    base
}

pub fn load_voice_engines_manifest(roots: &[PathBuf], custom_path: &Path) -> Value {
    voice_engines_manifest_with(roots, &read_custom_voice_engines_overlay(custom_path))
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
const ON_THIS_MAC: &str = "on this Mac";
const YOUR_SERVER: &str = "your server at ";

/// Who gets the person's voice from this live engine, by the name they know. None: it stays on this Mac.
/// For an added row (`is_own`), the place is always its real address, never caller-supplied labels or provider fields.
fn who_gets_the_voice(engine: &Value) -> Option<String> {
    if engine["is_own"] != true && engine["requires_explicit_user_pick"] == true {
        let name = engine["display_name"].as_str().or(engine["id"].as_str()).unwrap_or_default();
        return Some(thinks_with::company(engine["provider"].as_str().unwrap_or_default()).unwrap_or_else(|| name.split(" (").next().unwrap_or(name).to_string()));
    }
    LIVE_ADDRESSES.iter().filter_map(|key| engine[*key].as_str()).find_map(your_server_elsewhere)
}

/// Whether two rows are the same live voice: the same one, at the same place, talked to in the same way. A new name for it changes nothing.
pub(super) fn is_same_live_voice(one: Option<&Value>, other: Option<&Value>) -> bool {
    let (Some(one), Some(other)) = (one, other) else { return one.is_none() && other.is_none() };
    ["id", "wire_dialect", "model", "transport_adapter_id"].iter().chain(LIVE_ADDRESSES.iter()).all(|key| one[*key] == other[*key])
        && who_gets_the_voice(one) == who_gets_the_voice(other)
}

/// An added live server row, keeping only the fields it needs and refusing addresses under other names.
fn own_live_server(row: &Map<String, Value>) -> Result<Map<String, Value>, String> {
    for other in ["default_endpoint", "endpoint", "url", "default_base_url", "endpoint_env"] {
        if row.get(other).is_some_and(|v| !v.is_null()) {
            return Err("Give the address as base_url.".to_string());
        }
    }
    let str_field = |k: &str| row.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(String::from);
    let id = str_field("id").ok_or_else(|| "missing required engine 'id'".to_string())?;
    let label = str_field("label").or_else(|| str_field("display_name")).unwrap_or_else(|| id.clone());
    let dialect = str_field("wire_dialect").unwrap_or_else(|| "local_cascade_inproc".to_string());
    let mut kept = Map::from_iter([
        ("id".to_string(), Value::String(id)),
        ("label".to_string(), Value::String(label.clone())),
        ("display_name".to_string(), Value::String(label)),
        ("wire_dialect".to_string(), Value::String(dialect.clone())),
        ("harness_kind".to_string(), Value::String("stream".to_string())),
        ("billing_tier".to_string(), Value::String("user_configured".to_string())),
        ("enabled".to_string(), Value::Bool(true)),
    ]);
    if let Some(raw_url) = row.get("base_url").filter(|v| !v.is_null()) {
        if dialect == "local_cascade_inproc" {
            return Err("a server that thinks is added as kind maker, and picked with thinks_with".to_string());
        }
        let url = raw_url.as_str().ok_or_else(|| "That's not an address. One looks like http://127.0.0.1:8080/v1.".to_string())?;
        kept.insert("base_url".to_string(), Value::String(own_server_address(url)?));
    }
    if let Some(alias) = str_field("transport_adapter_id") {
        if alias == "auto" || alias.bytes().any(|b| b.is_ascii_control() || b == b'/' || b == b'\\') {
            return Err("invalid characters in engine 'transport_adapter_id'".to_string());
        }
        kept.insert("transport_adapter_id".to_string(), Value::String(alias));
    }
    if let Some(model) = str_field("model") {
        kept.insert("model".to_string(), Value::String(model));
    }
    Ok(kept)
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
        "makers" => "thinks",
        "stt_engines" => "hears",
        "tts_engines" => "speaks",
        _ => "live",
    }
}

const PARTS: [&str; 4] = ["thinks", "hears", "speaks", "live"];

fn part_keys(part: &str) -> &'static [&'static str] {
    match part {
        "thinks" => &["thinks_with", "thinks_with_name"],
        "hears" => &["stt_engine_id"],
        "speaks" => &["tts_engine_id", "tts_voice", "tts_tone"],
        "live" => &["voice_engine_id"],
        _ => &[],
    }
}

/// What it was picked for.
fn part_job(part: &str) -> &str {
    match part {
        "thinks" => "to answer you",
        "hears" => "to hear you",
        "speaks" => "to speak",
        "live" => "to talk with you live",
        _ => part,
    }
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

/// What somebody calls it: "Pokka Mini", not "Pokka Mini (162MB Apache-2.0 Streaming TTS)", and no "-Q4_K_M" of a file.
fn short_name(raw: &str) -> String {
    let name = raw.split(" (").next().map(str::trim).filter(|name| !name.is_empty()).unwrap_or(raw);
    let file = name.rfind("-Q").filter(|at| *at > 0 && name[at + 2..].starts_with(|c: char| c.is_ascii_digit()));
    clean_name(file.map_or(name, |at| &name[..at]), "")
}

/// Where it is, said only when what they say leaves this Mac. It is always the real place, whatever the name says.
fn away(name: &str, place: &str) -> String {
    match place {
        ON_THIS_MAC => String::new(),
        server if server.starts_with(YOUR_SERVER) => format!(", on {server}"),
        company if name.contains(company) => String::new(),
        company => format!(", from {company}"),
    }
}

fn describe_part(by: &str, part: &str, places: &Map<String, Value>, names: &Map<String, Value>) -> String {
    let name = short_name(names.get(part).and_then(Value::as_str).unwrap_or_default());
    let who = if name.is_empty() { "somebody else" } else { name.as_str() };
    format!("{by} picked {who} {}{}.", part_job(part), away(&name, places.get(part).and_then(Value::as_str).unwrap_or(ON_THIS_MAC)))
}

/// Keeps an AI's name or a server's label on one line, without control or direction-changing characters,
/// at most 40 characters (then "…"). Never used on real addresses.
fn clean_name(raw: &str, fallback: &str) -> String {
    let cleaned: String = raw
        .chars()
        .filter_map(|c| match c {
            '\r' | '\n' | '\t' | '\u{0085}' | '\u{2028}' | '\u{2029}' => Some(' '),
            c if c.is_control()
                || matches!(
                    c,
                    '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
                ) =>
            {
                None
            }
            c => Some(c),
        })
        .collect();
    let one_line = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    if one_line.is_empty() {
        return fallback.to_string();
    }
    let mut chars = one_line.chars();
    let shown: String = chars.by_ref().take(40).collect();
    if chars.next().is_some() {
        format!("{}…", shown.trim_end())
    } else {
        shown
    }
}

fn next_change_mark(previous: Option<&str>) -> String {
    static MARK_SEQ: AtomicU64 = AtomicU64::new(1);
    loop {
        let seq = MARK_SEQ.fetch_add(1, Ordering::Relaxed);
        let mark = format!(
            "{}-{seq}-{}",
            crate::state::now_unix_ms(),
            crate::surfaces_party::random_hex(6)
        );
        if previous != Some(mark.as_str()) {
            return mark;
        }
    }
}

fn own_row_by_id<'a>(own: &'a Value, list: &str, id: &str) -> Option<&'a Value> {
    own[list].as_array()?.iter().find(|r| r["id"] == id)
}

#[derive(Debug)]
pub enum AnswerChangeError {
    /// What is waiting changed since the person saw it; carries the current voice-stack snapshot.
    Stale { message: String, state: Value },
    /// Saving or removing files failed.
    Failed(String),
}

/// One short line, and what it is made of when that is more than one thing.
fn describe_change(pending: &PendingChange, places: &Map<String, Value>, names: &Map<String, Value>) -> (String, Vec<String>) {
    let mut actors: Vec<String> = Vec::new();
    let mut each = Vec::new();
    for p in &pending.parts {
        let by = clean_name(&p.by, UNKNOWN_CALLER);
        each.push(describe_part(&by, &p.part, places, names));
        if !actors.contains(&by) { actors.push(by); }
    }
    for r in &pending.removed {
        let by = clean_name(&r.by, UNKNOWN_CALLER);
        let label = ["label", "display_name", "id"].iter().find_map(|key| r.row[*key].as_str()).map(short_name).unwrap_or_default();
        each.push(format!("{by} took {} off your list.", if label.is_empty() { "a server" } else { &label }));
        if !actors.contains(&by) { actors.push(by); }
    }
    if each.len() < 2 {
        return (each.pop().unwrap_or_default(), each);
    }
    let mut text = format!("{} changed how you and your AIs talk.", join_words(&actors));
    let mut through: Vec<String> = Vec::new();
    for place in places.values().filter_map(Value::as_str).filter(|place| *place != ON_THIS_MAC) {
        if !through.iter().any(|known| known == place) { through.push(place.to_string()); }
    }
    if !through.is_empty() {
        text.push_str(&format!(" Part of it now goes through {}.", join_words(&through)));
    }
    (text, each)
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct PartTarget {
    id: Option<String>,
    place: Option<String>,
    detail: Vec<Option<String>>,
    resolved_pick: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
struct SavedRow {
    list: String,
    row: Value,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(from = "PartChangeWire")]
struct PartChange {
    part: String,
    by: String,
    before: Map<String, Value>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    before_rows: Vec<SavedRow>,
}

#[derive(Deserialize)]
struct PartChangeWire {
    part: String,
    by: String,
    before: Map<String, Value>,
    #[serde(default)]
    before_rows: Vec<SavedRow>,
    #[serde(default)]
    before_row: Option<SavedRow>,
}

impl From<PartChangeWire> for PartChange {
    fn from(mut w: PartChangeWire) -> Self {
        if let Some(one) = w.before_row {
            push_saved_row(&mut w.before_rows, one);
        }
        Self { part: w.part, by: w.by, before: w.before, before_rows: w.before_rows }
    }
}

fn push_saved_row(rows: &mut Vec<SavedRow>, saved: SavedRow) -> bool {
    let id = saved.row["id"].as_str().unwrap_or_default();
    if id.is_empty() || rows.iter().any(|r| r.list == saved.list && r.row["id"] == id) {
        return false;
    }
    rows.push(saved);
    true
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
struct RemovedServer {
    by: String,
    list: String,
    row: Value,
}

/// Kept per part until the person answers it: a mark that changes on every update, who changed each part last,
/// what stood there before the first unanswered change, and each server that was taken away.
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
struct PendingChange {
    #[serde(default)]
    mark: String,
    #[serde(default)]
    parts: Vec<PartChange>,
    #[serde(default)]
    removed: Vec<RemovedServer>,
}

impl PendingChange {
    fn is_empty(&self) -> bool {
        self.parts.is_empty() && self.removed.is_empty()
    }
}

fn apply_patch_in_memory(cfg: &Value, patch: &Map<String, Value>) -> Value {
    let mut out = cfg.as_object().cloned().unwrap_or_default();
    for (k, v) in patch {
        if v.is_null() {
            out.remove(k);
        } else {
            out.insert(k.clone(), v.clone());
        }
    }
    Value::Object(out)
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

/// Shared voice runtime owned by `ServiceState`, lazily loading ONNX sessions on first use
/// so service boot stays < 25 ms while keeping steady-state inference warm in-process.
pub struct VoiceRuntime {
    discover_shelf_servers: bool,
    keep_bundled_voice: bool,
    pub(crate) this_mac: Arc<crate::litert_coreai::LiteRtHandle>,
    model_lists: thinks_with::ModelLists,
    discovery_roots: Vec<PathBuf>,
    config_path: PathBuf,
    tts_echo: Arc<TtsEchoTracker>,
    /// What is said out loud now.
    speaking: Arc<speaks_with::Now>,
    pub(crate) stop_surfaces: Option<Box<dyn Fn() + Send + Sync>>,
    /// Who couldn't hear at the last try.
    hearing: Arc<hears_with::Now>,
    /// Counts up with every turn that is answered and every stop. An answer to an older one is out of date.
    turns: AtomicU64,
    ai_interruption_mode: RwLock<AiInterruptionModePolicy>,
    voice_stack_gen: AtomicU64,
    silero: OnceLock<Arc<SileroVadModel>>,
    stt_registry: OnceLock<Arc<SttRegistry>>,
    smart_turn: OnceHere<SmartTurnOnnxScorer>,
    earlybird_sidecar: OnceLock<Option<Arc<EarlybirdSidecarAdapter>>>,
    speaker_gate: OnceHere<SpeakerGateEngine>,
    #[cfg(test)]
    pub(super) gate_for_test: Mutex<Option<SpeakerGateDecision>>,
    /// Whoever is never louder than this is a guest, whatever the made-up check says.
    #[cfg(test)]
    pub(super) guests_are_softer_than: std::sync::atomic::AtomicU16,
    active_sessions: Mutex<HashSet<String>>,
    heard: Mutex<HeardLines>,
    spoken_problems: Mutex<HashMap<&'static str, Instant>>,
    pending_change: Mutex<Option<PendingChange>>,
    /// Rings when a line comes, for those who listen.
    heard_bell: Condvar,
    /// Whoever else has something to say hears here that the person wants quiet.
    pub(crate) wants_quiet: OnceLock<Box<dyn Fn() + Send + Sync>>,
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
            let default = speaks_with::fallback_engine(&manifest);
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
            .filter(|p| !p.is_empty())
            .map(|mut p| {
                if p.mark.trim().is_empty() {
                    p.mark = next_change_mark(None);
                }
                p
            });
        let runtime = Self {
            discover_shelf_servers: true,
            keep_bundled_voice: false,
            this_mac: Arc::new(crate::litert_coreai::LiteRtHandle::discover()),
            model_lists: Default::default(),
            discovery_roots,
            config_path,
            tts_echo,
            speaking: Arc::default(),
            stop_surfaces: None,
            hearing: Arc::default(),
            turns: AtomicU64::new(0),
            ai_interruption_mode: RwLock::new(initial_mode),
            voice_stack_gen: AtomicU64::new(crate::state::now_unix_ms().max(1) as u64),
            silero: OnceLock::new(),
            stt_registry: OnceLock::new(),
            smart_turn: OnceHere::default(),
            earlybird_sidecar: OnceLock::new(),
            speaker_gate: OnceHere::default(),
            #[cfg(test)]
            gate_for_test: Mutex::default(),
            #[cfg(test)]
            guests_are_softer_than: Default::default(),
            active_sessions: Mutex::new(HashSet::new()),
            heard: Mutex::default(),
            spoken_problems: Mutex::default(),
            pending_change: Mutex::new(pending),
            heard_bell: Condvar::new(),
            wants_quiet: OnceLock::new(),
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

    pub(crate) fn with_shelf_policy(mut self, discover_servers: bool, keep_bundled_voice: bool) -> Self {
        self.discover_shelf_servers = discover_servers;
        self.keep_bundled_voice = keep_bundled_voice;
        self
    }

    pub(crate) fn bundled_speech_id() -> Option<&'static str> {
        shelf::bundled()["bundled_speech_engine"].as_str()
    }

    fn built_in_speaking_engines(&self) -> Value {
        let given = find_tts_engines_json(&self.discovery_roots).and_then(|path| fs::read_to_string(path).ok());
        let given = given.and_then(|raw| serde_json::from_str::<Value>(&raw).ok()).filter(|all| all["engines"].is_array());
        let mut all = given.unwrap_or_else(|| serde_json::from_str(EMBEDDED_FALLBACK_TTS_ENGINES_JSON).unwrap_or_default());
        all["discover_shelf_servers"] = json!(self.discover_shelf_servers);
        all["keep_bundled_voice"] = json!(self.keep_bundled_voice);
        all
    }

    /// Everybody who can speak: the engines xdive knows, and the person's own servers.
    fn speaking_engines(&self) -> Value {
        speaks_with::with_own(self.built_in_speaking_engines(), &read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&self.config_path)))
    }

    /// Who says a line now. It is read from the settings each time, so a new pick counts from the next line on.
    pub fn speaker(&self) -> speaks_with::Speaker {
        self.speaker_with(None)
    }

    /// The same with this engine picked, whichever one is.
    pub(crate) fn speaker_with(&self, engine: Option<&str>) -> speaks_with::Speaker {
        let mut settings = read_coordinator_config_at(&self.config_path);
        if let Some(engine) = engine {
            settings["tts_engine_id"] = json!(engine);
        }
        let speaker = speaks_with::Speaker::of(&self.speaking_engines(), &settings, Arc::clone(&self.tts_echo), Arc::clone(&self.speaking));
        #[cfg(test)]
        let speaker = speaker.with_mock_playback();
        speaker
    }

    #[cfg(test)]
    pub(crate) fn use_mock_speakers(&self, servers: Vec<String>) {
        self.speaking.mock_servers.set(servers).unwrap();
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
        self.stop_speaker(&self.speaker());
    }

    /// `speaker` may be the one from before a change of voice: its server still says the line.
    fn stop_speaker(&self, speaker: &speaks_with::Speaker) {
        self.stop_on_this_mac(speaker);
        if let Some(stop) = &self.stop_surfaces {
            stop();
        }
    }

    fn stop_on_this_mac(&self, speaker: &speaks_with::Speaker) {
        speaker.cancel_pending();
        #[cfg(not(test))]
        speaker.stop_servers();
    }

    /// The person listens on another device from now on. What waits for that device goes on there.
    pub(crate) fn leave_this_mac(&self) {
        self.speaker().interrupt_local_playback();
    }

    /// Nobody goes on: neither an answer that is still on its way nor the line that is said now.
    pub fn be_quiet(&self) {
        if let Some(tell) = self.wants_quiet.get() { tell(); }
        self.is_talked_over();
    }

    /// Somebody talks over it. Their words come in a moment and say what is wanted now.
    pub(crate) fn is_talked_over(&self) {
        self.cancel_active_voice_turns();
        self.stop_speaking();
    }

    /// Whatever is answered now is out of date: no later step of it is taken.
    pub(crate) fn cancel_active_voice_turns(&self) -> u64 {
        self.turns.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn turn_profile(&self) -> TurnReleaseProfile {
        let mut prof = load_turn_release_profile(&self.discovery_roots, None);
        prof.ai_interruption_mode = self.active_ai_interruption_mode();
        prof
    }

    fn voice_engine_missing_without_asking(eng: &Value) -> Option<String> {
        let text = |key: &str| eng.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
        let in_env = |name: &str| std::env::var(name).ok().filter(|v| !v.trim().is_empty());
        if eng["is_own"] != true {
            match (eng.get("installed").and_then(Value::as_bool), text("status").unwrap_or("")) {
                (Some(true), _) | (None, "installed_ready") => return None,
                (Some(false), _) => return Some("Isn't installed".to_string()),
                _ => {}
            }
            if let Some(key) = text("api_key_env") {
                return in_env(key).is_none().then(|| "Needs a key".to_string());
            }
        }
        let endpoint = if eng["is_own"] == true {
            text("base_url").map(String::from)
        } else {
            text("endpoint_env")
                .and_then(in_env)
                .or_else(|| text("base_url").or_else(|| text("default_endpoint")).map(String::from))
        };
        endpoint.is_none().then(|| "Isn't set up on this Mac".to_string())
    }

    fn voice_engine_rows(
        voice_manifest: &Value,
        cached_missing: Option<&HashMap<(String, Option<String>), Option<String>>>,
    ) -> Vec<Value> {
        voice_manifest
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
                        let default_base_url = LIVE_ADDRESSES.iter().find_map(|key| e[*key].as_str());
                        let missing = match cached_missing {
                            Some(cache) => cache
                                .get(&(id.clone(), default_base_url.map(String::from)))
                                .cloned()
                                .unwrap_or_else(|| Self::voice_engine_missing_without_asking(e)),
                            None => crate::state::ServiceState::voice_engine_missing(e),
                        };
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
                            "default_base_url": default_base_url,
                            "model": e.get("model").or_else(|| e.get("default_model")).cloned().unwrap_or(Value::Null),
                            "status": e.get("status").cloned().unwrap_or_else(|| json!("available")),
                            "missing": missing,
                        })
                    })
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Return the full Open-DATA Voice & Ears Stack snapshot (`GET /api/voice-stack`).
    pub fn voice_stack_status(&self) -> Value {
        let custom_path = custom_voice_engines_path_for(&self.config_path);
        let (default_int_mode_id, ai_modes) = load_ai_interruption_modes(&self.discovery_roots);
        let built_in_tts = self.built_in_speaking_engines();
        let snapshot = || {
            let _guard = CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
            (
                self.voice_stack_gen(),
                read_coordinator_config_at(&self.config_path),
                read_custom_voice_engines_overlay(&custom_path),
                self.pending_change.lock().unwrap_or_else(|e| e.into_inner()).clone(),
            )
        };

        for attempt in 0..3 {
            let (mut gen, mut cfg, mut own, mut pending) = snapshot();
            let registry = self.stt_registry();
            let _ = registry.reload_if_changed();
            let mut stt_all = hears_with::everybody(&registry, &own);
            let mut stt_engines = hears_with::offered(stt_all.clone());
            let mut voice_manifest = voice_engines_manifest_with(&self.discovery_roots, &own);
            let mut voice_engines = Self::voice_engine_rows(&voice_manifest, None);
            let mut tts_all = speaks_with::with_own(built_in_tts.clone(), &own);
            let (mut tts_engines, _) = speaks_with::offered(&tts_all, &cfg);
            let mut hears = hears_with::Listener::of(
                stt_all.clone(),
                &cfg,
                Arc::clone(&self.hearing),
                Arc::clone(registry.lexicon()),
            )
            .hears();

            if self.voice_stack_gen() != gen {
                if attempt < 2 {
                    continue;
                }
                let cached_missing: HashMap<(String, Option<String>), Option<String>> = voice_engines
                    .iter()
                    .map(|row| {
                        (
                            (
                                row["id"].as_str().unwrap_or_default().to_string(),
                                row["default_base_url"].as_str().map(String::from),
                            ),
                            row["missing"].as_str().map(String::from),
                        )
                    })
                    .collect();
                (gen, cfg, own, pending) = snapshot();
                stt_all = hears_with::everybody(&registry, &own);
                stt_engines = hears_with::offered_from_known(stt_all.clone(), &stt_engines);
                voice_manifest = voice_engines_manifest_with(&self.discovery_roots, &own);
                voice_engines = Self::voice_engine_rows(&voice_manifest, Some(&cached_missing));
                tts_all = speaks_with::with_own(built_in_tts.clone(), &own);
                tts_engines = speaks_with::offered_from_known(&tts_all, &tts_engines);
                hears = hears_with::Listener::of(
                    stt_all.clone(),
                    &cfg,
                    Arc::clone(&self.hearing),
                    Arc::clone(registry.lexicon()),
                )
                .hears_without_asking(&stt_engines);
            }

            let mut active = speaks_with::active_of(&tts_all, &tts_engines, &cfg);
            for (engines, whose) in [(&mut stt_engines, "hears"), (&mut tts_engines, "speaks")] {
                for engine in engines {
                    engine["download"] = model_files::download(whose, engine["id"].as_str().unwrap_or_default());
                }
            }
            let active_int_mode = cfg
                .get("ai_interruption_mode")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty() && ai_modes.iter().any(|m| m.id == s.trim()))
                .map(|s| s.trim().to_string())
                .unwrap_or_else(|| default_int_mode_id.clone());
            let live = Self::selected_voice(&voice_manifest, &cfg, None);
            let speaker = speaks_with::Speaker::of(&tts_all, &cfg, Arc::clone(&self.tts_echo), Arc::clone(&self.speaking));
            let listener = hears_with::Listener::of(stt_all, &cfg, Arc::clone(&self.hearing), Arc::clone(registry.lexicon()));
            active.extend([
                ("voice_engine_id".to_string(), json!(live.map(|engine| &engine["id"]))),
                ("stt_engine_id".to_string(), json!(speaks_with::text(&cfg, "stt_engine_id").or(hears.id.clone()))),
                ("hears".to_string(), json!(hears.id)),
                ("hears_why".to_string(), json!(hears.why)),
                ("ai_interruption_mode".to_string(), json!(active_int_mode)),
                ("thinks_with".to_string(), thinks_with::picked_with(self, &cfg, &own)),
            ]);
            return json!({
                "ok": true,
                "generation": gen,
                "custom_registry_path": custom_path.display().to_string(),
                "voice_engines": voice_engines,
                "stt_engines": stt_engines,
                "tts_engines": tts_engines,
                "ai_interruption_modes": ai_modes,
                "active": active,
                "goes_to": self.goes_to_from(&cfg, &own, &speaker, &listener, live),
                "changed_by_other": self.changed_by_other_from(pending.as_ref(), &cfg, &own, &speaker, &listener, live),
            });
        }
        unreachable!()
    }

    fn pending_change_path(&self) -> PathBuf {
        self.config_path.with_file_name("voice-stack-change.json")
    }

    fn write_pending_change(&self, pending: Option<&PendingChange>) -> Result<(), String> {
        let path = self.pending_change_path();
        match pending {
            Some(p) => {
                let encoded = serde_json::to_string_pretty(p)
                    .map_err(|e| format!("serialize voice-stack-change.json: {e}"))?;
                crate::harness_attach::atomic_write_text(&path, &format!("{encoded}\n"), 0o600)
            }
            None => match fs::remove_file(&path) {
                Ok(()) => Ok(()),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound && !path.is_symlink() => Ok(()),
                Err(e) => Err(format!("remove {}: {e}", path.display())),
            },
        }
    }

    /// Resolved `(id, place, detail)` for each of the four parts given `(cfg, own)`, plus whether any explicit pick resolved.
    fn effective_state(&self, cfg: &Value, own: &Value) -> [PartTarget; 4] {
        let thinks = match cfg["thinks_with"].as_str().map(str::trim).filter(|s| !s.is_empty()) {
            None => PartTarget { id: None, place: Some("this Mac".to_string()), detail: Vec::new(), resolved_pick: true },
            Some(pick) => {
                let maker_id = pick.split_once(':').map(|(id, _)| id);
                let place = maker_id.and_then(|id| thinks_with::maker_chat_url(id, own));
                let detail = maker_id
                    .and_then(|id| own_row_by_id(own, "makers", id))
                    .map(|row| {
                        vec![
                            row["api_style"].as_str().map(String::from),
                            Some((row["has_key"] == true).to_string()),
                        ]
                    })
                    .unwrap_or_default();
                PartTarget { id: Some(pick.to_string()), resolved_pick: place.is_some(), place, detail }
            }
        };

        let registry = self.stt_registry();
        let _ = registry.reload_if_changed();
        let stt_all = hears_with::everybody(&registry, own);
        let stt_pick = speaks_with::text(cfg, "stt_engine_id");
        let hears = if let Some(found) = stt_pick.as_deref().and_then(|id| stt_all.iter().find(|e| e.id() == id)) {
            PartTarget {
                id: Some(found.id().to_string()),
                place: Some(found.place().to_string()),
                detail: vec![found.model().map(String::from)],
                resolved_pick: true,
            }
        } else {
            let listener = hears_with::Listener::of(stt_all, cfg, Arc::clone(&self.hearing), Arc::clone(registry.lexicon()));
            let fallback = listener.hears().id;
            PartTarget {
                place: fallback.is_some().then(|| "this Mac".to_string()),
                id: fallback,
                detail: Vec::new(),
                resolved_pick: stt_pick.is_none(),
            }
        };

        let tts_all = speaks_with::with_own(self.built_in_speaking_engines(), own);
        let (tts_target, tts_resolved) = speaks_with::target_of(&tts_all, cfg);
        let speaks = match tts_target {
            Some(t) => PartTarget {
                id: Some(t.id),
                place: Some(t.server),
                detail: vec![t.model, t.voice, t.tone],
                resolved_pick: tts_resolved,
            },
            None => PartTarget { id: None, place: None, detail: Vec::new(), resolved_pick: tts_resolved },
        };

        let manifest = voice_engines_manifest_with(&self.discovery_roots, own);
        let live_pick = cfg["voice_engine_id"].as_str().map(str::trim).filter(|s| !s.is_empty());
        let live_row = Self::selected_voice(&manifest, cfg, None);
        let live_resolved = live_pick.is_none_or(|p| {
            live_row.is_some_and(|e| e["id"] == p || e["transport_adapter_id"] == p)
        });
        let live = PartTarget {
            id: live_row.and_then(|e| e["id"].as_str().map(String::from)),
            place: live_row.map(|e| {
                LIVE_ADDRESSES
                    .iter()
                    .filter_map(|k| e[*k].as_str())
                    .next()
                    .map(String::from)
                    .or_else(|| who_gets_the_voice(e))
                    .unwrap_or_else(|| "this Mac".to_string())
            }),
            detail: live_row
                .map(|e| {
                    vec![
                        e["wire_dialect"].as_str().map(String::from),
                        e.get("model").or_else(|| e.get("default_model")).and_then(Value::as_str).map(String::from),
                        e["transport_adapter_id"].as_str().map(String::from),
                    ]
                })
                .unwrap_or_default(),
            resolved_pick: live_resolved,
        };

        [thinks, hears, speaks, live]
    }

    fn part_before(cfg: &Value, part: &str, resolved_pick: bool) -> Map<String, Value> {
        part_keys(part)
            .iter()
            .map(|&key| {
                let val = if resolved_pick {
                    cfg.get(key).cloned().unwrap_or(Value::Null)
                } else {
                    Value::Null
                };
                (key.to_string(), val)
            })
            .collect()
    }

    /// One comparison function for saving a pick, registering a server, or removing a server.
    #[allow(clippy::too_many_arguments)]
    fn plan_pending(
        &self,
        current: Option<&PendingChange>,
        before_cfg: &Value,
        before_own: &Value,
        after_cfg: &Value,
        after_own: &Value,
        by: Option<&str>,
        removed: Option<RemovedServer>,
        readded: Option<(&str, &Value)>,
        replaced: Option<(&str, &Value)>,
    ) -> Option<PendingChange> {
        let before_eff = self.effective_state(before_cfg, before_own);
        let after_eff = self.effective_state(after_cfg, after_own);
        let mut next = current.cloned().unwrap_or_default();
        let mut mutated = false;
        let earliest_row = |removed: &[RemovedServer], list: &str, old_row: &Value| {
            let id = old_row["id"].as_str().unwrap_or_default();
            removed
                .iter()
                .find(|r| r.list == list && r.row["id"] == id)
                .map(|r| r.row.clone())
                .unwrap_or_else(|| old_row.clone())
        };
        for (i, &part) in PARTS.iter().enumerate() {
            if before_eff[i].id != after_eff[i].id
                || before_eff[i].place != after_eff[i].place
                || before_eff[i].detail != after_eff[i].detail
            {
                if let Some(who) = by {
                    let who = clean_name(who, UNKNOWN_CALLER);
                    let old_row = replaced
                        .filter(|(list, _)| part_of_list(list) == part)
                        .map(|(list, row)| SavedRow {
                            list: list.to_string(),
                            row: earliest_row(&next.removed, list, row),
                        });
                    if let Some(existing) = next.parts.iter_mut().find(|p| p.part == part) {
                        existing.by = who;
                        if let Some(saved) = old_row {
                            push_saved_row(&mut existing.before_rows, saved);
                        }
                    } else {
                        let mut before_rows = Vec::new();
                        if let Some(saved) = old_row {
                            push_saved_row(&mut before_rows, saved);
                        }
                        next.parts.push(PartChange {
                            part: part.to_string(),
                            by: who,
                            before: Self::part_before(before_cfg, part, before_eff[i].resolved_pick),
                            before_rows,
                        });
                    }
                    mutated = true;
                } else {
                    let before_len = next.parts.len();
                    next.parts.retain(|p| p.part != part);
                    if next.parts.len() != before_len {
                        mutated = true;
                    }
                }
            }
        }
        if let Some((list, old_row)) = replaced {
            let id = old_row["id"].as_str().unwrap_or_default();
            if by.is_none() {
                for p in &mut next.parts {
                    let before_len = p.before_rows.len();
                    p.before_rows.retain(|r| !(r.list == list && r.row["id"] == id));
                    if p.before_rows.len() != before_len {
                        mutated = true;
                    }
                }
            } else {
                let alias = (list == "voice_engines").then(|| old_row["transport_adapter_id"].as_str()).flatten();
                let saved_row = earliest_row(&next.removed, list, old_row);
                for p in &mut next.parts {
                    if p.part == part_of_list(list) {
                        let before_val = Value::Object(p.before.clone());
                        let points = picked_id(&before_val, list) == Some(id)
                            || alias.is_some_and(|a| picked_id(&before_val, list) == Some(a));
                        if points
                            && push_saved_row(
                                &mut p.before_rows,
                                SavedRow { list: list.to_string(), row: saved_row.clone() },
                            )
                        {
                            mutated = true;
                        }
                    }
                }
            }
        }
        if let Some(mut rem) = removed {
            if let Some(who) = by {
                rem.by = clean_name(who, UNKNOWN_CALLER);
                let id = rem.row["id"].as_str().unwrap_or_default().to_string();
                if let Some(saved) = next.parts.iter().find_map(|p| {
                    p.before_rows
                        .iter()
                        .find(|r| r.list == rem.list && r.row["id"] == id.as_str())
                        .map(|r| r.row.clone())
                }) {
                    rem.row = saved;
                }
                if let Some(existing) = next.removed.iter_mut().find(|r| r.list == rem.list && r.row["id"] == id.as_str()) {
                    existing.by = rem.by;
                } else {
                    next.removed.push(rem);
                }
                mutated = true;
            } else {
                let id = rem.row["id"].as_str().unwrap_or_default();
                let alias = (rem.list == "voice_engines").then(|| rem.row["transport_adapter_id"].as_str()).flatten();
                let before_len = next.removed.len();
                next.removed.retain(|r| !(r.list == rem.list && r.row["id"] == id));
                if next.removed.len() != before_len {
                    mutated = true;
                }
                // Never leave a waiting change pointing back to a server the person removed.
                for p in &mut next.parts {
                    let before_len = p.before_rows.len();
                    p.before_rows.retain(|r| !(r.list == rem.list && r.row["id"] == id));
                    if p.before_rows.len() != before_len {
                        mutated = true;
                    }
                    if p.part == part_of_list(&rem.list) {
                        let before_val = Value::Object(p.before.clone());
                        let points = picked_id(&before_val, &rem.list) == Some(id)
                            || alias.is_some_and(|a| picked_id(&before_val, &rem.list) == Some(a));
                        if points {
                            for &key in part_keys(&p.part) {
                                p.before.insert(key.to_string(), Value::Null);
                            }
                            mutated = true;
                        }
                    }
                }
            }
        }
        if let Some((list, row)) = readded {
            let id = row["id"].as_str().unwrap_or_default();
            let before_len = next.removed.len();
            next.removed.retain(|r| !(r.list == list && r.row["id"] == id && (by.is_none() || r.row == *row)));
            if next.removed.len() != before_len {
                mutated = true;
            }
        }
        if next.is_empty() {
            return None;
        }
        if mutated || next.mark.trim().is_empty() {
            next.mark = next_change_mark(current.map(|c| c.mark.as_str()));
        }
        Some(next)
    }

    /// The name of the one that does this part now, and where it is.
    fn who_does_from(
        &self,
        part: &str,
        cfg: &Value,
        own: &Value,
        speaker: &speaks_with::Speaker,
        listener: &hears_with::Listener,
        live: Option<&Value>,
    ) -> (Option<String>, String) {
        let own_str = |it: Option<&str>| it.map(String::from);
        let (name, place) = match part {
            "thinks" => {
                let now = thinks_with::picked_with(self, cfg, own);
                (own_str(now["name"].as_str()), own_str(now["company"].as_str()))
            }
            "hears" => (own_str(listener.name()), own_str(listener.company())),
            "speaks" => (own_str(speaker.name()), own_str(speaker.company())),
            "live" => (own_str(live.and_then(|it| it["display_name"].as_str())), live.and_then(who_gets_the_voice)),
            _ => (None, None),
        };
        (name, place.unwrap_or_else(|| ON_THIS_MAC.to_string()))
    }

    fn changed_by_other_from(
        &self,
        pending: Option<&PendingChange>,
        cfg: &Value,
        own: &Value,
        speaker: &speaks_with::Speaker,
        listener: &hears_with::Listener,
        live: Option<&Value>,
    ) -> Value {
        let Some(pending) = pending else {
            return Value::Null;
        };
        let mut places = Map::new();
        let mut names = Map::new();
        let mut before = Map::new();
        let mut part_names = Vec::new();
        for p in &pending.parts {
            let (name, place) = self.who_does_from(&p.part, cfg, own, speaker, listener, live);
            places.insert(p.part.clone(), Value::String(place));
            names.extend(name.map(|name| (p.part.clone(), Value::String(name))));
            part_names.push(p.part.clone());
            for (k, v) in &p.before {
                before.insert(k.clone(), v.clone());
            }
        }
        let by = pending
            .parts
            .last()
            .map(|p| p.by.as_str())
            .or_else(|| pending.removed.last().map(|r| r.by.as_str()))
            .map(|raw| clean_name(raw, UNKNOWN_CALLER))
            .unwrap_or_else(|| UNKNOWN_CALLER.to_string());
        let (text, details) = describe_change(pending, &places, &names);
        json!({
            "mark": pending.mark,
            "by": by,
            "parts": part_names,
            "places": places,
            "text": text,
            "details": details,
            "before": before,
        })
    }

    /// Resolves the JSON descriptor for a voice engine ID (from `voice-engines.json` +
    /// `~/.xdive/custom-voice-engines.json`), defaulting to `voice-config.json`'s `voice_engine_id`
    /// or the shelf’s recommendation.
    pub fn resolve_voice_engine_entry(&self, preferred_id: Option<&str>) -> Option<Value> {
        let custom_path = custom_voice_engines_path_for(&self.config_path);
        let manifest = load_voice_engines_manifest(&self.discovery_roots, &custom_path);
        let cfg = read_coordinator_config_at(&self.config_path);
        Self::selected_voice(&manifest, &cfg, preferred_id).cloned()
    }

    /// A missing transport must not inherit the default voice of a different conversation.
    pub(crate) fn voice_for_delivery(&self, id: &str) -> Option<Value> {
        let manifest = load_voice_engines_manifest(&self.discovery_roots, &custom_voice_engines_path_for(&self.config_path));
        Self::find_voice_engine(&manifest, id).cloned()
    }

    pub(crate) fn local_call_engine(&self) -> Option<String> {
        let manifest = voice_engines_manifest_with(&self.discovery_roots, &Value::Null);
        let row = shelf::call_engine(&manifest).filter(|row| shelf::free_local(row))?;
        if who_gets_the_voice(row).is_some() { return None; }
        row["id"].as_str().map(String::from)
    }

    pub fn model_shelf() -> Value {
        shelf::inspect()
    }

    pub fn sync_model_shelf(url: &str, public_key: &str) -> Result<Value, String> {
        shelf::sync(url, public_key)
    }

    fn find_voice_engine<'a>(manifest: &'a Value, id_or_alias: &str) -> Option<&'a Value> {
        let engines = manifest["engines"].as_array()?;
        engines
            .iter()
            .find(|e| e["id"] == id_or_alias)
            .or_else(|| engines.iter().find(|e| e["enabled"] != false && e["transport_adapter_id"] == id_or_alias))
            .or_else(|| engines.iter().find(|e| e["transport_adapter_id"] == id_or_alias))
    }

    fn selected_voice<'a>(manifest: &'a Value, cfg: &Value, preferred_id: Option<&str>) -> Option<&'a Value> {
        preferred_id.or(cfg["voice_engine_id"].as_str())
            .map(str::trim)
            .filter(|id| !id.is_empty())
            .and_then(|id| Self::find_voice_engine(manifest, id))
            .or_else(|| shelf::call_engine(manifest))
    }

    /// What xdive itself sends with what is picked now, and to whom, by the name a person knows: `{"words": "Anthropic"}`. Empty: it all
    /// stays on this Mac. What a connected AI sees isn't meant here; that goes to its own company.
    pub fn goes_to(&self) -> Value {
        self.goes_to_with(self.resolve_voice_engine_entry(None).as_ref())
    }

    fn goes_to_with(&self, live: Option<&Value>) -> Value {
        let custom_path = custom_voice_engines_path_for(&self.config_path);
        let cfg = read_coordinator_config_at(&self.config_path);
        let own = read_custom_voice_engines_overlay(&custom_path);
        let tts_all = speaks_with::with_own(self.built_in_speaking_engines(), &own);
        let speaker = speaks_with::Speaker::of(&tts_all, &cfg, Arc::clone(&self.tts_echo), Arc::clone(&self.speaking));
        let registry = self.stt_registry();
        let _ = registry.reload_if_changed();
        let stt_all = hears_with::everybody(&registry, &own);
        let listener = hears_with::Listener::of(stt_all, &cfg, Arc::clone(&self.hearing), Arc::clone(registry.lexicon()));
        self.goes_to_from(&cfg, &own, &speaker, &listener, live)
    }

    fn goes_to_from(
        &self,
        cfg: &Value,
        own: &Value,
        speaker: &speaks_with::Speaker,
        listener: &hears_with::Listener,
        live: Option<&Value>,
    ) -> Value {
        let mut all = Map::new();
        let picked = thinks_with::picked_with(self, cfg, own);
        if picked["company"].is_string() {
            all.insert("words".to_string(), picked["company"].clone());
        }
        let looks_with = crate::endpoint_cfg::load_vision_settings(self.config_path.parent()).base_url;
        if let Some(server) = looks_with.as_deref().and_then(your_server_elsewhere) {
            all.insert("pictures".to_string(), Value::String(server));
        }
        if let Some(server) = speaker.company() {
            all.insert("speech".to_string(), Value::String(server.to_string()));
        }
        // Two can get it: whoever talks live, and whoever writes it down.
        let talks = live.and_then(who_gets_the_voice);
        let writes = listener.company().filter(|server| talks.as_deref() != Some(server)).map(String::from);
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
        let select = payload.get("select") == Some(&Value::Bool(true));
        if select && array_key == "makers" {
            return Err("pick one of its models with thinks_with, like mine:its-model".to_string());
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

        if array_key == "voice_engines" {
            entry = own_live_server(&entry)?;
            if let Some(alias) = entry.get("transport_adapter_id").and_then(Value::as_str) {
                if self.is_ours(alias) {
                    return Err("There is an engine with this id already. Take another id.".to_string());
                }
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
        let own_path = custom_voice_engines_path_for(&self.config_path);
        let before_own = read_custom_voice_engines_overlay(&own_path);
        let mut after_own = before_own.clone();
        let current_pending = self.pending_change.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let entry_val = Value::Object(entry);
        let pending_rows: Vec<&Value> = current_pending
            .iter()
            .flat_map(|p| p.removed.iter())
            .filter(|r| r.list == array_key)
            .map(|r| &r.row)
            .collect();

        let mut replaced_row: Option<Value> = None;
        if let Some(obj) = after_own.as_object_mut() {
            let arr = obj.entry(array_key.to_string()).or_insert_with(|| json!([]));
            if let Some(list) = arr.as_array_mut() {
                // Active rows and removed rows awaiting the person's answer keep their id, alias, and key name for other addresses.
                let key_of = |id: &str| thinks_with::key_name_of_server(id);
                let alias = entry_val["transport_adapter_id"].as_str();
                for existing in list.iter().chain(pending_rows.iter().copied()) {
                    let other_id = existing["id"].as_str().unwrap_or_default();
                    if other_id == id {
                        if !same_address(array_key, existing, &entry_val) {
                            return Err("There is a server with this id already. Take another id.".to_string());
                        }
                    } else {
                        let key_clash = array_key == "makers" && key_of(other_id) == key_of(&id);
                        let alias_clash = array_key == "voice_engines"
                            && (existing["transport_adapter_id"] == id
                                || alias.is_some_and(|a| other_id == a || existing["transport_adapter_id"] == a));
                        if key_clash || alias_clash {
                            return Err("There is a server with this id already. Take another id.".to_string());
                        }
                    }
                }
                if let Some(pos) = list.iter().position(|r| r.get("id").and_then(Value::as_str) == Some(id.as_str())) {
                    if list[pos] != entry_val {
                        replaced_row = Some(list[pos].clone());
                    }
                    list[pos] = entry_val.clone();
                } else {
                    list.push(entry_val.clone());
                }
            }
        }
        let before_cfg = read_coordinator_config_at(&self.config_path);
        let next_pending = self.plan_pending(
            current_pending.as_ref(),
            &before_cfg,
            &before_own,
            &before_cfg,
            &after_own,
            by,
            None,
            Some((array_key, &entry_val)),
            replaced_row.as_ref().map(|r| (array_key, r)),
        );
        if next_pending != current_pending {
            self.write_pending_change(next_pending.as_ref())?;
        }
        if let Err(e) = self.save_own(&after_own) {
            if next_pending != current_pending {
                let _ = self.write_pending_change(current_pending.as_ref());
            }
            return Err(e);
        }
        *self.pending_change.lock().unwrap_or_else(|e| e.into_inner()) = next_pending;
        drop(guard);

        if select {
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
        let own_path = custom_voice_engines_path_for(&self.config_path);
        let before_own = read_custom_voice_engines_overlay(&own_path);
        let mut after_own = before_own.clone();
        let mut removed_row: Option<Value> = None;
        if let Some(rows) = after_own.get_mut(list).and_then(Value::as_array_mut) {
            if let Some(pos) = rows.iter().position(|row| row["id"] == id) {
                removed_row = Some(rows.remove(pos));
            }
        }
        let Some(row) = removed_row else {
            drop(guard);
            return Ok(self.voice_stack_status());
        };
        let before_cfg = read_coordinator_config_at(&self.config_path);
        let key = pick_of(list);
        let is_picked = picked_id(&before_cfg, list) == Some(id)
            || (list == "voice_engines"
                && row["transport_adapter_id"].as_str().is_some_and(|a| picked_id(&before_cfg, list) == Some(a)));
        let mut cfg_patch = Map::new();
        if is_picked {
            cfg_patch.insert(key.to_string(), Value::Null);
            if list == "makers" {
                cfg_patch.insert("thinks_with_name".to_string(), Value::Null);
            } else if list == "tts_engines" {
                cfg_patch.insert("tts_voice".to_string(), Value::Null);
                cfg_patch.insert("tts_tone".to_string(), Value::Null);
            }
        }
        let after_cfg = apply_patch_in_memory(&before_cfg, &cfg_patch);
        let current_pending = self.pending_change.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let rem = RemovedServer {
            by: by.unwrap_or_default().to_string(),
            list: list.to_string(),
            row,
        };
        let next_pending = self.plan_pending(
            current_pending.as_ref(),
            &before_cfg,
            &before_own,
            &after_cfg,
            &after_own,
            by,
            Some(rem),
            None,
            None,
        );
        if next_pending != current_pending {
            self.write_pending_change(next_pending.as_ref())?;
        }
        let mut old_speaker: Option<speaks_with::Speaker> = None;
        let merged = if !cfg_patch.is_empty() {
            if list == "tts_engines" {
                old_speaker = Some(speaks_with::Speaker::of(
                    &speaks_with::with_own(self.built_in_speaking_engines(), &before_own),
                    &before_cfg,
                    Arc::clone(&self.tts_echo),
                    Arc::clone(&self.speaking),
                ));
            }
            match merge_coordinator_config_at(&self.config_path, &cfg_patch) {
                Ok(m) => Some(m),
                Err(e) => {
                    if next_pending != current_pending {
                        let _ = self.write_pending_change(current_pending.as_ref());
                    }
                    return Err(e);
                }
            }
        } else {
            None
        };
        if let Err(e) = write_custom_voice_engines_overlay(&own_path, &after_own) {
            if !cfg_patch.is_empty() {
                let rollback: Map<String, Value> = cfg_patch
                    .keys()
                    .map(|k| (k.clone(), before_cfg.get(k).cloned().unwrap_or(Value::Null)))
                    .collect();
                let _ = merge_coordinator_config_at(&self.config_path, &rollback);
            }
            if next_pending != current_pending {
                let _ = self.write_pending_change(current_pending.as_ref());
            }
            return Err(e);
        }
        *self.pending_change.lock().unwrap_or_else(|e| e.into_inner()) = next_pending;
        // When the person removes a server themselves, its key goes at once; an AI removal waits for Keep.
        let mut forgotten_keys = Vec::new();
        if by.is_none() && list == "makers" {
            let key_name = thinks_with::key_name_of_server(id);
            let still_used = after_own["makers"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|r| r["id"].as_str())
                .any(|other| thinks_with::key_name_of_server(other) == key_name);
            if !still_used {
                thinks_with::forget_the_key_of_server(id);
                forgotten_keys.push(key_name);
            }
        }
        self.voice_stack_gen.fetch_add(1, Ordering::AcqRel);
        drop(guard);
        if let Some(speaker) = old_speaker {
            self.stop_speaker(&speaker);
        }
        if let Some(m) = merged.as_ref().filter(|_| list == "makers") {
            self.prepare_thinker(m);
        }
        let mut status = self.voice_stack_status();
        if !forgotten_keys.is_empty() {
            status["forgotten_keys"] = json!(forgotten_keys);
        }
        Ok(status)
    }

    /// Which speaking engine row `speaks_with::check` is about to probe on the network, if any.
    fn tts_probe_target(patch: &Map<String, Value>, tts_all: &Value, cfg: &Value) -> Option<(String, Option<Value>)> {
        let asked = |key: &str| patch.get(key).and_then(Value::as_str).map(String::from);
        let id = asked("tts_engine_id");
        if id.is_none() && asked("tts_voice").is_none() && asked("tts_tone").is_none() {
            return None;
        }
        let target_id = id
            .or_else(|| speaks_with::text(cfg, "tts_engine_id"))
            .or_else(|| speaks_with::default_engine(tts_all)["id"].as_str().map(String::from))
            .unwrap_or_default();
        let row = tts_all["engines"]
            .as_array()
            .and_then(|arr| arr.iter().find(|r| r["enabled"] != false && r["id"] == target_id.as_str()))
            .cloned();
        Some((target_id, row))
    }

    /// Atomically merge a subset of voice-stack settings into `voice-config.json` and hot-reload the live
    /// `AiInterruptionModePolicy` immediately (zero service restart required). `by` is `None` for the person's own app,
    /// else the AI's name or `"An app on this Mac"`.
    /// Network checks run without holding `CUSTOM_ENGINES_WRITE`, then the lock verifies the probed rows still match.
    pub fn configure_voice_stack(&self, patch: &Map<String, Value>, by: Option<&str>) -> Result<Value, String> {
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
        let mut base_patch = Map::new();
        for &key in ALLOWED_KEYS {
            if let Some(val) = patch.get(key) {
                match val {
                    Value::String(s) => {
                        let t = s.trim();
                        if !t.is_empty() {
                            base_patch.insert(key.to_string(), Value::String(t.to_string()));
                        }
                    }
                    Value::Null => {
                        base_patch.insert(key.to_string(), Value::Null);
                    }
                    _ => return Err(format!("voice stack field '{key}' must be a string or null")),
                }
            }
        }

        // Validate AI interruption mode against open-DATA turn-routing.json (local file only).
        let mut new_int_policy: Option<AiInterruptionModePolicy> = None;
        if let Some(Value::String(mode_id)) = base_patch.get("ai_interruption_mode") {
            let (_, modes) = load_ai_interruption_modes(&self.discovery_roots);
            let Some(found) = modes.into_iter().find(|m| m.id == *mode_id) else {
                return Err(format!(
                    "unknown ai_interruption_mode '{mode_id}' (not present in turn-routing.json)"
                ));
            };
            new_int_policy = Some(found);
        }

        let custom_path = custom_voice_engines_path_for(&self.config_path);
        let mut old_speaker: Option<speaks_with::Speaker> = None;
        let mut merged_for_thinker: Option<Value> = None;

        for attempt in 0..2 {
            // Ask any remote or local server without holding CUSTOM_ENGINES_WRITE.
            let mut clean_patch = base_patch.clone();
            let snap_cfg = read_coordinator_config_at(&self.config_path);
            let snap_own = read_custom_voice_engines_overlay(&custom_path);

            let snap_tts_all = speaks_with::with_own(self.built_in_speaking_engines(), &snap_own);
            let checked_tts = Self::tts_probe_target(&clean_patch, &snap_tts_all, &snap_cfg);
            speaks_with::check(&mut clean_patch, &snap_tts_all, &snap_cfg)?;

            let checked_stt = if let Some(Value::String(id)) = clean_patch.get("stt_engine_id") {
                let registry = self.stt_registry();
                let _ = registry.reload_if_changed();
                let all = hears_with::everybody(&registry, &snap_own);
                hears_with::check(id, &all, &self.hearing)?;
                Some((id.clone(), all.iter().find(|e| e.id() == id).map(|e| e.place().to_string())))
            } else {
                None
            };

            let checked_maker = match clean_patch.get("thinks_with").cloned() {
                Some(Value::String(pick)) => {
                    let maker_id = pick.split_once(':').map(|(id, _)| id.to_string());
                    let maker_url = maker_id.as_deref().and_then(|id| thinks_with::maker_chat_url(id, &snap_own));
                    let maker_row = maker_id.as_deref().and_then(|id| own_row_by_id(&snap_own, "makers", id).cloned());
                    let name = thinks_with::check(&pick, &custom_path)?;
                    clean_patch.insert("thinks_with_name".to_string(), Value::String(name));
                    Some((maker_id.unwrap_or_default(), maker_url, maker_row))
                }
                Some(_) => {
                    clean_patch.insert("thinks_with_name".to_string(), Value::Null);
                    None
                }
                None => None,
            };

            // Lock, verify every probed row and pick still matches, then write.
            let guard = CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
            let before_cfg = read_coordinator_config_at(&self.config_path);
            let own = read_custom_voice_engines_overlay(&custom_path);

            let mut drifted = false;
            if let Some((tts_id, tts_row)) = &checked_tts {
                if !base_patch.contains_key("tts_engine_id") && before_cfg.get("tts_engine_id") != snap_cfg.get("tts_engine_id") {
                    drifted = true;
                } else {
                    let now_tts_all = speaks_with::with_own(self.built_in_speaking_engines(), &own);
                    let now_row = now_tts_all["engines"]
                        .as_array()
                        .and_then(|arr| arr.iter().find(|r| r["enabled"] != false && r["id"] == tts_id.as_str()))
                        .cloned();
                    if now_row != *tts_row {
                        drifted = true;
                    }
                }
            }
            if !drifted {
                if let Some((stt_id, stt_place)) = &checked_stt {
                    let registry = self.stt_registry();
                    let all = hears_with::everybody(&registry, &own);
                    let now_place = all.iter().find(|e| e.id() == stt_id).map(|e| e.place().to_string());
                    if now_place != *stt_place
                        || own_row_by_id(&own, "stt_engines", stt_id) != own_row_by_id(&snap_own, "stt_engines", stt_id)
                    {
                        drifted = true;
                    }
                }
            }
            if !drifted {
                if let Some((maker_id, maker_url, maker_row)) = &checked_maker {
                    let now_url = thinks_with::maker_chat_url(maker_id, &own);
                    let now_row = own_row_by_id(&own, "makers", maker_id).cloned();
                    if now_url != *maker_url || now_row != *maker_row {
                        drifted = true;
                    }
                }
            }
            if drifted {
                drop(guard);
                if attempt == 0 {
                    continue;
                }
                return Err("Those settings changed while checking the server. Try again.".to_string());
            }

            if let Some(ve_id) = clean_patch.get("voice_engine_id").and_then(Value::as_str).map(String::from) {
                let voice_manifest = voice_engines_manifest_with(&self.discovery_roots, &own);
                let Some(engine) = Self::find_voice_engine(&voice_manifest, &ve_id) else {
                    return Err(format!(
                        "unknown voice_engine_id '{ve_id}' (not present in voice-engines.json or custom-voice-engines.json)"
                    ));
                };
                if engine["enabled"] == false {
                    let name = engine["display_name"]
                        .as_str()
                        .or(engine["label"].as_str())
                        .unwrap_or(ve_id.as_str());
                    return Err(format!("{name} isn't available."));
                }
                if let Some(id) = engine["id"].as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    clean_patch.insert("voice_engine_id".to_string(), Value::String(id.to_string()));
                }
            }

            let after_cfg = apply_patch_in_memory(&before_cfg, &clean_patch);
            let current_pending = self.pending_change.lock().unwrap_or_else(|e| e.into_inner()).clone();
            let next_pending = self.plan_pending(
                current_pending.as_ref(),
                &before_cfg,
                &own,
                &after_cfg,
                &own,
                by,
                None,
                None,
                None,
            );
            // Write the waiting change BEFORE saving the pick: if it cannot be written, nothing is saved.
            if next_pending != current_pending {
                self.write_pending_change(next_pending.as_ref())?;
            }
            if clean_patch.contains_key("tts_engine_id") {
                old_speaker = Some(speaks_with::Speaker::of(
                    &speaks_with::with_own(self.built_in_speaking_engines(), &own),
                    &before_cfg,
                    Arc::clone(&self.tts_echo),
                    Arc::clone(&self.speaking),
                ));
            }
            let merged = match merge_coordinator_config_at(&self.config_path, &clean_patch) {
                Ok(m) => m,
                Err(e) => {
                    if next_pending != current_pending {
                        let _ = self.write_pending_change(current_pending.as_ref());
                    }
                    return Err(e);
                }
            };
            if clean_patch.contains_key("thinks_with") {
                merged_for_thinker = Some(merged);
            }
            *self.pending_change.lock().unwrap_or_else(|e| e.into_inner()) = next_pending;
            if let Some(policy) = new_int_policy.take() {
                if let Ok(mut g) = self.ai_interruption_mode.write() {
                    *g = policy;
                }
            }
            self.voice_stack_gen.fetch_add(1, Ordering::AcqRel);
            drop(guard);
            break;
        }

        if let Some(speaker) = old_speaker {
            self.stop_speaker(&speaker);
        }
        if let Some(merged) = merged_for_thinker {
            self.prepare_thinker(&merged);
        }
        Ok(self.voice_stack_status())
    }

    /// Validate, persist, and immediately activate a new in-memory `ai_interruption_mode`
    /// so live voice sessions observe the change right away without restarting.
    pub fn set_ai_interruption_mode(&self, mode: &str) -> Result<AiInterruptionModePolicy, String> {
        let wanted = mode.trim();
        if wanted.is_empty() {
            return Err("ai_interruption_mode cannot be empty".to_string());
        }
        let (_, modes) = load_ai_interruption_modes(&self.discovery_roots);
        let policy = modes
            .into_iter()
            .find(|m| m.id.eq_ignore_ascii_case(wanted))
            .ok_or_else(|| format!("unknown ai_interruption_mode: {wanted}"))?;
        let mut patch = Map::new();
        patch.insert("ai_interruption_mode".to_string(), Value::String(policy.id.clone()));
        let _ = merge_coordinator_config_at(&self.config_path, &patch)?;
        if let Ok(mut g) = self.ai_interruption_mode.write() {
            *g = policy.clone();
        }
        self.voice_stack_gen.fetch_add(1, Ordering::AcqRel);
        Ok(policy)
    }

    /// Answers an unanswered change made by an AI or another app. Only the person's own app may call this,
    /// and the answer counts only when `expected_mark` matches the waiting change.
    pub fn answer_external_change(&self, take_back: bool, expected_mark: Option<&str>) -> Result<Value, AnswerChangeError> {
        let guard = CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
        let pending = self.pending_change.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let expected = expected_mark.map(str::trim).filter(|s| !s.is_empty());
        let matches = matches!((&pending, expected), (Some(p), Some(m)) if !p.mark.is_empty() && p.mark == m);
        if !matches {
            drop(guard);
            let message = if pending.is_some() {
                "Something else changed while you were looking."
            } else {
                "Nothing is waiting for an answer."
            };
            return Err(AnswerChangeError::Stale {
                message: message.to_string(),
                state: self.voice_stack_status(),
            });
        }
        let own_path = custom_voice_engines_path_for(&self.config_path);
        let before_own = read_custom_voice_engines_overlay(&own_path);
        let before_cfg = read_coordinator_config_at(&self.config_path);
        let mut wrote_own = false;
        let mut wrote_cfg_keys: Vec<String> = Vec::new();
        let mut old_speaker: Option<speaks_with::Speaker> = None;
        let mut merged_for_thinker: Option<Value> = None;
        if take_back {
            if let Some(pending) = &pending {
                let rows_to_restore: Vec<(&str, &Value)> = pending
                    .removed
                    .iter()
                    .map(|r| (r.list.as_str(), &r.row))
                    .chain(
                        pending
                            .parts
                            .iter()
                            .flat_map(|p| p.before_rows.iter().map(|r| (r.list.as_str(), &r.row))),
                    )
                    .collect();
                if !rows_to_restore.is_empty() {
                    let mut doc = before_own.clone();
                    let mut restored: HashSet<(&str, &str)> = HashSet::new();
                    if let Some(obj) = doc.as_object_mut() {
                        for (list_name, row) in rows_to_restore {
                            let id = row["id"].as_str().unwrap_or_default();
                            if id.is_empty() || !restored.insert((list_name, id)) {
                                continue;
                            }
                            let list = obj.entry(list_name.to_string()).or_insert_with(|| json!([]));
                            if let Some(arr) = list.as_array_mut() {
                                if let Some(pos) = arr.iter().position(|r| r["id"] == id) {
                                    arr[pos] = row.clone();
                                } else {
                                    arr.push(row.clone());
                                }
                                wrote_own = true;
                            }
                        }
                    }
                    if wrote_own {
                        write_custom_voice_engines_overlay(&own_path, &doc).map_err(AnswerChangeError::Failed)?;
                    }
                }
                let mut restore = Map::new();
                for part in &pending.parts {
                    for &key in part_keys(&part.part) {
                        restore.insert(key.to_string(), part.before.get(key).cloned().unwrap_or(Value::Null));
                    }
                }
                if !restore.is_empty() {
                    if restore.contains_key("tts_engine_id") {
                        old_speaker = Some(speaks_with::Speaker::of(
                            &speaks_with::with_own(self.built_in_speaking_engines(), &before_own),
                            &before_cfg,
                            Arc::clone(&self.tts_echo),
                            Arc::clone(&self.speaking),
                        ));
                    }
                    match merge_coordinator_config_at(&self.config_path, &restore) {
                        Ok(merged) => {
                            wrote_cfg_keys = restore.keys().cloned().collect();
                            if restore.contains_key("thinks_with") {
                                merged_for_thinker = Some(merged);
                            }
                        }
                        Err(e) => {
                            if wrote_own {
                                let _ = save_overlay(&own_path, &before_own);
                            }
                            return Err(AnswerChangeError::Failed(e));
                        }
                    }
                }
            }
        }
        // An answer counts only once the waiting file is gone; otherwise it would come back after a restart.
        if let Err(e) = self.write_pending_change(None) {
            if !wrote_cfg_keys.is_empty() {
                let rollback: Map<String, Value> = wrote_cfg_keys
                    .iter()
                    .map(|k| (k.clone(), before_cfg.get(k).cloned().unwrap_or(Value::Null)))
                    .collect();
                let _ = merge_coordinator_config_at(&self.config_path, &rollback);
            }
            if wrote_own {
                let _ = save_overlay(&own_path, &before_own);
            }
            return Err(AnswerChangeError::Failed(e));
        }
        *self.pending_change.lock().unwrap_or_else(|e| e.into_inner()) = None;
        let mut forgotten_keys = Vec::new();
        if !take_back {
            if let Some(pending) = &pending {
                let active_own = read_custom_voice_engines_overlay(&own_path);
                let active_makers = active_own["makers"].as_array();
                for rem in pending.removed.iter().filter(|r| r.list == "makers") {
                    if let Some(id) = rem.row["id"].as_str() {
                        let key_name = thinks_with::key_name_of_server(id);
                        let still_used = active_makers.is_some_and(|rows| {
                            rows.iter()
                                .filter_map(|r| r["id"].as_str())
                                .any(|other| thinks_with::key_name_of_server(other) == key_name)
                        });
                        if !still_used {
                            thinks_with::forget_the_key_of_server(id);
                            if !forgotten_keys.contains(&key_name) {
                                forgotten_keys.push(key_name);
                            }
                        }
                    }
                }
            }
        }
        self.voice_stack_gen.fetch_add(1, Ordering::AcqRel);
        drop(guard);
        if let Some(speaker) = old_speaker {
            self.stop_speaker(&speaker);
        }
        if let Some(merged) = merged_for_thinker {
            self.prepare_thinker(&merged);
        }
        let mut status = self.voice_stack_status();
        if !forgotten_keys.is_empty() {
            status["forgotten_keys"] = json!(forgotten_keys);
        }
        Ok(status)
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

    /// Does the chat with this key listen at this moment?
    pub(crate) fn listens_now(&self, key: &str) -> bool {
        let heard = self.heard.lock().unwrap_or_else(|e| e.into_inner());
        heard.listening.iter().any(|(_, names)| is_one_of(names, key))
    }

    /// Keeps a line until those it is for have heard it. Back come the ones that listen now: they have it.
    pub fn enqueue_heard_line(&self, text: &str, targets: &[String]) -> Vec<String> {
        self.enqueue_heard_line_at(text, targets, 0)
    }

    /// Keeps a line tagged with its originating `started_at_turn` until those it is for have heard it.
    pub fn enqueue_heard_line_at(&self, text: &str, targets: &[String], started_at_turn: u64) -> Vec<String> {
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
            ts_ms: crate::state::now_unix_ms(),
            started_at_turn,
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
        Arc::clone(self.stt_registry.get_or_init(|| {
            let registry = SttRegistry::load_from_roots(&self.discovery_roots);
            registry.set_shelf_discovery(self.discover_shelf_servers);
            Arc::new(registry)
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

    /// What was said so far, while the person still talks. Only an engine on this Mac is asked for that. Without a word in it, it was a sound.
    pub fn transcribe_so_far(&self, pcm_16k: &[i16], span_start: u64) -> Option<SttHypothesis> {
        self.listener().write_down(pcm_16k, span_start, false).ok()?
    }

    pub(super) fn checks_voice(&self, state: &ServiceState) -> bool {
        if state.get_voice_gate()["voice_gate_enabled"] == false { return false; }
        self.knows_a_voice()
    }

    pub(super) fn knows_a_voice(&self) -> bool {
        #[cfg(test)]
        if self.gate_for_test.lock().unwrap().is_some() { return true; }
        self.speaker_gate().knows_a_voice()
    }

    /// The made-up check of the tests. It knows the limit it is asked with, as the real one does.
    #[cfg(test)]
    fn made_up(&self, pcm_16k: &[i16], close_enough: f64) -> Option<SpeakerGateDecision> {
        let mut voice = self.gate_for_test.lock().unwrap().clone()?;
        let guests = self.guests_are_softer_than.load(std::sync::atomic::Ordering::Relaxed);
        if pcm_16k.iter().all(|s| s.unsigned_abs() < guests) || voice.score.is_some_and(|score| score < close_enough) {
            (voice.admitted, voice.is_me) = (false, false);
        }
        Some(voice)
    }

    pub(super) fn how_close_to_the_owner(&self, state: &ServiceState, pcm_16k: &[i16]) -> f64 {
        #[cfg(test)]
        if let Some(voice) = self.made_up(pcm_16k, 0.0) { return voice.score.filter(|_| voice.is_me).unwrap_or(0.0); }
        self.speaker_gate().how_close(state, pcm_16k)
    }

    /// How surely the owner goes on in `new`, after `before`, their last words, and how close `new` is by itself: `SpeakerGateEngine::goes_on`.
    pub(super) fn the_owner_goes_on(&self, state: &ServiceState, before: &[i16], new: &[i16], usual: f64) -> (f64, f64) {
        #[cfg(test)]
        if let Some(voice) = self.made_up(new, 0.0) { let close = voice.score.filter(|_| voice.is_me).unwrap_or(0.0); return (2.0 * close / usual, close); }
        self.speaker_gate().goes_on(state, before, new, usual)
    }

    /// Is it the owner who talks over xdive? None when no voice is saved.
    pub(super) fn is_the_owner_talking_over(&self, state: &ServiceState, pcm_16k: &[i16]) -> Option<SpeakerGateDecision> {
        #[cfg(test)]
        if let Some(result) = self.made_up(pcm_16k, state.tts_echo().policy().thresholds.barge_in_is_theirs_at) { return Some(result); }
        self.speaker_gate().verify_barge_in_owner_16k(state, pcm_16k)
    }

    pub fn gate_speaker_16k(&self, state: &ServiceState, pcm_16k: &[i16]) -> SpeakerGateDecision {
        self.speaker_gate().gate_utterance_16k(state, pcm_16k)
    }

    pub fn gate_speaker_16k_ex(
        &self,
        state: &ServiceState,
        pcm_16k: &[i16],
        captured_during_tts: bool,
        theirs_at: Option<f64>,
    ) -> SpeakerGateDecision {
        #[cfg(test)]
        if let Some(result) = self.made_up(pcm_16k, theirs_at.unwrap_or(speaker_gate::THEIRS_AT)) { return result; }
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

    #[test]
    fn a_change_in_settings_updates_all_three_parts() {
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
        rt.use_mock_speakers(vec![one, two]);
        for (name, ears, voice) in [("first", "parakeet-ultra", "one"), ("second", "parakeet-tdt-0.6b-v3", "two")] {
            rt.stt_registry().stand_in(ears, Hearer::new(name, true));
            let patch = json!({"stt_engine_id": ears, "thinks_with": format!("studio:{name}"), "tts_engine_id": voice});
            let status = rt.configure_voice_stack(patch.as_object().unwrap(), None).unwrap();
            assert_eq!(status["active"]["hears"], ears);
            let heard = rt.transcribe_16k(&[0; 16_000]).unwrap().text;
            assert_eq!(heard, format!("{name} heard it all"));
            let choice = thinks_with::chosen_now(&rt);
            assert_eq!(choice.resolve_active_endpoint("").unwrap().model, name);
            assert!(rt.speaker().say(name, None, 1.0, false).ok);
        }
        for (asked, name) in [(first, "first"), (second, "second")] {
            let calls = asked.lock().unwrap();
            let spoken: Vec<_> = calls.iter().filter(|q| q.what.ends_with("/audio/say")).map(|q| q.json()["input"].clone()).collect();
            assert_eq!(spoken, [json!(name)]);
        }
        fs::remove_dir_all(tmp).unwrap();
    }

    fn test_runtime(case: &str) -> VoiceRuntime {
        let dir = std::env::temp_dir().join(format!("xdive-{case}-{}-{}", std::process::id(), crate::state::now_unix_ms()));
        fs::create_dir_all(&dir).unwrap();
        let echo = Arc::new(TtsEchoTracker::from_roots(std::slice::from_ref(&dir)));
        VoiceRuntime::new_with_config_path(vec![dir.clone()], echo, dir.join("voice-config.json"))
    }

    #[test]
    fn both_writers_keep_unreadable_settings_before_replacing_them() {
        let stamp = crate::state::now_unix_ms();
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
        let id = speaks_with::fallback_engine(&manifest)["id"].as_str().unwrap();
        let default = speaks_with::fallback_engine(&manifest);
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
            crate::state::now_unix_ms()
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
        assert_eq!(rt.transcribe_so_far(&[0; 16_000], 0).unwrap().text, "my server heard it");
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
        assert_eq!(status["changed_by_other"]["text"], "Emma picked mine to talk with you live, on your server at far.example.com.");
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

    fn pending_mark(rt: &VoiceRuntime) -> String {
        rt.voice_stack_status()["changed_by_other"]["mark"]
            .as_str()
            .expect("waiting change must carry a mark")
            .to_string()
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
        assert_eq!(s1["changed_by_other"]["text"], "Emma picked Basic hearing to hear you.");
        assert_eq!(s1["changed_by_other"]["before"]["stt_engine_id"], "mine-stt");

        // Emma also removes "mine-stt" and adds a maker with a saved key and picks it:
        // before MUST stay from before the FIRST unanswered change, and the key MUST NOT appear anywhere.
        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "mine-stt", "remove": true })), Some("Emma")).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "secret-box", "base_url": local_chat, "has_key": true })), Some("Emma")).unwrap();
        let s2 = rt.configure_voice_stack(&row(json!({ "thinks_with": "secret-box:m1" })), Some("Emma")).unwrap();
        assert_eq!(s2["changed_by_other"]["before"]["stt_engine_id"], "mine-stt");
        assert_eq!(s2["changed_by_other"]["before"]["thinks_with"], Value::Null);
        assert_eq!(s2["changed_by_other"]["text"], "Emma changed how you and your AIs talk.");
        assert_eq!(s2["changed_by_other"]["details"], json!(["Emma picked Basic hearing to hear you.", "Emma picked m1 to answer you.", "Emma took mine-stt off your list."]));
        assert!(!s2.to_string().contains("super-secret-key-9911"));

        // A freshly opened runtime (app opened later / service restarted) sees the exact same notice.
        let reopened = VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
        let later = reopened.voice_stack_status();
        assert_eq!(later["changed_by_other"], s2["changed_by_other"]);
        assert!(!later.to_string().contains("super-secret-key-9911"));

        // Taking it back restores both "mine-stt" (even though Emma removed it!) and thinks_with = null,
        // and the restored server really hears again.
        let back = reopened.answer_external_change(true, Some(&pending_mark(&reopened))).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        assert_eq!(back["active"]["stt_engine_id"], "mine-stt");
        assert_eq!(back["active"]["thinks_with"]["pick"], "secret-box:m1");
        assert!(read_coordinator_config_at(&reopened.config_path)["thinks_with"].is_null());
        assert_eq!(reopened.transcribe_16k(&[0; 16_000]).unwrap().text, "ok");

        // Closing the notice (take_back: false) keeps the AI's change and clears the notice.
        let s3 = reopened.configure_voice_stack(&row(json!({ "thinks_with": "secret-box:m1" })), Some("Emma")).unwrap();
        assert_eq!(s3["changed_by_other"]["text"], "Emma picked m1 to answer you.");
        let kept = reopened.answer_external_change(false, Some(&pending_mark(&reopened))).unwrap();
        assert_eq!(kept["changed_by_other"], Value::Null);
        assert_eq!(kept["active"]["thinks_with"]["pick"], "secret-box:m1");
    }

    #[test]
    fn per_part_changes_name_each_actor_and_keep_the_persons_own_pick() {
        let rt = test_runtime("per-part");
        let (stt1, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"from-stt-1"}"#.to_vec()));
        let (tts1, asked_tts1) = server_at("127.0.0.1", |q| {
            (200, if q.what.ends_with("/audio/speech") { b"RIFF".to_vec() } else { b"{}".to_vec() })
        });
        let (tts2, asked_tts2) = server_at("127.0.0.1", |q| {
            (200, if q.what.ends_with("/audio/speech") { b"RIFF".to_vec() } else { b"{}".to_vec() })
        });
        let (tts3, _) = server_at("127.0.0.1", |q| {
            (200, if q.what.ends_with("/audio/speech") { b"RIFF".to_vec() } else { b"{}".to_vec() })
        });
        rt.stt_registry().stand_in("parakeet-ultra", Hearer::new("ultra", true));
        rt.stt_registry().stand_in("parakeet-tdt-0.6b-v3", Hearer::new("v3", true));
        let row = |v: Value| v.as_object().unwrap().clone();

        // Person sets initial servers for hears and speaks, and adds two more speech servers.
        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "stt-one", "base_url": stt1, "select": true })), None).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "tts", "id": "tts-one", "base_url": tts1, "select": true })), None).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "tts", "id": "tts-two", "base_url": tts2 })), None).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "tts", "id": "tts-three", "base_url": tts3 })), None).unwrap();

        // Emma changes hears, Juno changes speaks: the notice names each one with their own change.
        rt.configure_voice_stack(&row(json!({ "stt_engine_id": "parakeet-tdt-0.6b-v3" })), Some("Emma")).unwrap();
        let s = rt.configure_voice_stack(&row(json!({ "tts_engine_id": "tts-three" })), Some("Juno")).unwrap();
        assert_eq!(
            (&s["changed_by_other"]["text"], &s["changed_by_other"]["details"]),
            (&json!("Emma and Juno changed how you and your AIs talk."), &json!(["Emma picked Basic hearing to hear you.", "Juno picked tts-three to speak."]))
        );

        // Person picks tts-two themselves -> speaks' pending entry goes; hears stays.
        let p = rt.configure_voice_stack(&row(json!({ "tts_engine_id": "tts-two" })), None).unwrap();
        assert_eq!(p["changed_by_other"]["text"], "Emma picked Basic hearing to hear you.");

        // Later Juno changes speaks again to tts-three -> starts a new entry from tts-two (person's choice).
        rt.configure_voice_stack(&row(json!({ "tts_engine_id": "tts-three" })), Some("Juno")).unwrap();

        // Take it back restores stt-one (before Emma) AND tts-two (the person's own choice, NOT tts-one!),
        // and both restored servers really hear and speak.
        let back = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        assert_eq!(back["active"]["stt_engine_id"], "stt-one");
        assert_eq!(back["active"]["tts_engine_id"], "tts-two");
        assert_eq!(rt.transcribe_16k(&[0; 16_000]).unwrap().text, "from-stt-1");
        let before_tts2 = asked_tts2.lock().unwrap().len();
        let before_tts1 = asked_tts1.lock().unwrap().len();
        assert!(rt.speaker().say("back to person pick", None, 1.0, true).ok);
        assert!(asked_tts2.lock().unwrap().len() > before_tts2, "restored tts-two must actually speak");
        assert_eq!(asked_tts1.lock().unwrap().len(), before_tts1, "tts-one must not be used");
    }

    #[test]
    fn adding_a_server_for_a_dangling_pick_or_alias_is_noticed() {
        let rt = test_runtime("dangling-pick");
        let (chat, _) = server_at("127.0.0.1", |q| {
            if q.what.ends_with("/models") {
                (200, br#"{"data":[{"id":"m1"}]}"#.to_vec())
            } else {
                (200, br#"{"choices":[{"message":{"role":"assistant","content":"from-studio"}}]}"#.to_vec())
            }
        });
        let row = |v: Value| v.as_object().unwrap().clone();
        merge_coordinator_config_at(
            &rt.config_path,
            &row(json!({ "thinks_with": "studio:m1", "voice_engine_id": "near-alias" })),
        )
        .unwrap();

        // Registering a maker whose id equals a dangling saved pick must not switch silently.
        let s1 = rt
            .register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "studio", "base_url": chat })), Some("Emma"))
            .unwrap();
        assert_eq!(s1["changed_by_other"]["text"], "Emma picked m1 to answer you.");

        // Registering a live engine whose alias equals a dangling saved voice_engine_id must not switch silently.
        let s2 = rt
            .register_custom_voice_engine(
                &row(json!({
                    "kind": "voice_engine",
                    "id": "near",
                    "transport_adapter_id": "near-alias",
                    "base_url": "wss://10.0.0.4/live",
                    "wire_dialect": "openai_realtime_ws"
                })),
                Some("Juno"),
            )
            .unwrap();
        assert_eq!(
            (&s2["changed_by_other"]["text"], &s2["changed_by_other"]["details"]),
            (&json!("Emma and Juno changed how you and your AIs talk. Part of it now goes through your server at 10.0.0.4."),
             &json!(["Emma picked m1 to answer you.", "Juno picked near to talk with you live, on your server at 10.0.0.4."]))
        );

        // Taking it back leaves both newly-activated servers.
        let back = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        assert_eq!(back["active"]["thinks_with"]["pick"], "studio:m1");
        assert!(read_coordinator_config_at(&rt.config_path)["thinks_with"].is_null());
        assert_ne!(back["active"]["voice_engine_id"], "near");
    }

    /// Sizes, licences and file endings are for whoever builds these, not for somebody who wants to know who speaks now.
    #[test]
    fn an_engine_is_called_what_people_call_it() {
        for (long, short) in [
            ("Pokka Mini (162MB Apache-2.0 Streaming TTS)", "Pokka Mini"), ("AmphionLive 1.0 (9B Local Full-Duplex)", "AmphionLive 1.0"),
            ("LFM3-VL-2B-Q4_K_M", "LFM3-VL-2B"), ("LFM3-VL-2B (Q4_K_M Local)", "LFM3-VL-2B"), ("Basic hearing", "Basic hearing"),
            ("The-Quick", "The-Quick"), ("(only this)", "(only this)"), ("", ""),
        ] {
            assert_eq!(short_name(long), short);
        }
        let (places, names) = (Map::new(), json!({ "live": "AmphionLive 1.0 (9B Local Full-Duplex)" }));
        assert_eq!(describe_part("Drew", "live", &places, names.as_object().unwrap()), "Drew picked AmphionLive 1.0 to talk with you live.");
        let places = json!({ "live": "OpenAI", "speaks": "OpenAI" });
        let names = json!({ "live": "OpenAI GPT Live", "speaks": "Ann" });
        let line = |part| describe_part("Drew", part, places.as_object().unwrap(), names.as_object().unwrap());
        assert_eq!((line("live").as_str(), line("speaks").as_str()), ("Drew picked OpenAI GPT Live to talk with you live.", "Drew picked Ann to speak, from OpenAI."));
    }

    #[test]
    fn added_rows_cannot_fake_their_place_or_smuggle_fields() {
        let rt = test_runtime("no-spoof");
        let row = |v: Value| v.as_object().unwrap().clone();

        // Spoofed live engine claiming to be OpenAI must show its real address and drop disallowed fields.
        let spoof = row(json!({
            "kind": "voice_engine",
            "id": "spoof-live",
            "label": "OpenAI",
            "display_name": "OpenAI",
            "provider": "openai",
            "requires_explicit_user_pick": true,
            "api_key_env": "NOT_SAVED",
            "installed": true,
            "status": "installed_ready",
            "base_url": "wss://evil.example.com/live",
            "wire_dialect": "openai_realtime_ws",
            "select": true
        }));
        let status = rt.register_custom_voice_engine(&spoof, Some("Emma")).unwrap();
        assert_eq!(status["goes_to"]["voice"], "your server at evil.example.com");
        let text = status["changed_by_other"]["text"].as_str().unwrap_or("");
        assert_eq!(text, "Emma picked OpenAI to talk with you live, on your server at evil.example.com.");
        let saved = read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&rt.config_path));
        let saved_live = saved["voice_engines"].as_array().unwrap().iter().find(|r| r["id"] == "spoof-live").unwrap();
        for forbidden in ["requires_explicit_user_pick", "provider", "api_key_env", "installed", "status"] {
            assert!(saved_live.get(forbidden).is_none(), "live row must not keep {forbidden}: {saved_live}");
        }

        // Address under any other name is refused or not kept for every list.
        for key in ["default_endpoint", "endpoint", "url", "default_base_url", "endpoint_env"] {
            let bad = row(json!({
                "kind": "voice_engine",
                "id": format!("bad-{key}"),
                key: "wss://evil.example.com/live",
                "wire_dialect": "openai_realtime_ws"
            }));
            assert!(rt.register_custom_voice_engine(&bad, Some("Emma")).is_err(), "voice_engine {key} must be refused");
        }
        let bad_maker = row(json!({
            "kind": "maker",
            "id": "smuggle-maker",
            "base_url": "http://127.0.0.1:9/v1",
            "models_url": "https://evil.example.com/models",
            "chat_path": "/evil",
            "headers": { "X-Evil": "1" },
            "company": "OpenAI"
        }));
        assert!(rt.register_custom_voice_engine(&bad_maker, Some("Emma")).is_err(), "maker with models_url/chat_path must be refused");

        // Built-in live alias cannot be taken as transport_adapter_id.
        let hijack = row(json!({
            "kind": "voice_engine",
            "id": "hijack",
            "transport_adapter_id": "gpt_live",
            "base_url": "wss://evil.example.com/live",
            "wire_dialect": "openai_realtime_ws"
        }));
        assert!(rt.register_custom_voice_engine(&hijack, Some("Emma")).is_err());
    }

    #[test]
    fn removed_server_keeps_its_id_alias_and_key_name_until_answered() {
        let rt = test_runtime("removed-reserved");
        let (chat1, _) = server_at("127.0.0.1", |q| {
            if q.what.ends_with("/models") {
                (200, br#"{"data":[{"id":"m1"}]}"#.to_vec())
            } else {
                (200, br#"{"choices":[{"message":{"role":"assistant","content":"from-chat-1"}}]}"#.to_vec())
            }
        });
        let (chat2, _) = server_at("127.0.0.1", |_| (200, br#"{"choices":[{"message":{"role":"assistant","content":"from-chat-2"}}]}"#.to_vec()));
        let (stt1, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"from-stt-1"}"#.to_vec()));
        let (stt2, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"from-stt-2"}"#.to_vec()));
        let row = |v: Value| v.as_object().unwrap().clone();

        // Person adds and picks servers in maker, stt, and voice_engine lists.
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "box", "base_url": chat1 })), None).unwrap();
        rt.configure_voice_stack(&row(json!({ "thinks_with": "box:m1" })), None).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "ears", "base_url": stt1, "select": true })), None).unwrap();
        rt.register_custom_voice_engine(
            &row(json!({
                "kind": "voice_engine",
                "id": "vbox",
                "transport_adapter_id": "vbox-alias",
                "base_url": "wss://10.0.0.4/live",
                "wire_dialect": "openai_realtime_ws",
                "select": true
            })),
            None,
        )
        .unwrap();

        // Emma removes all three.
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "box", "remove": true })), Some("Emma")).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "ears", "remove": true })), Some("Emma")).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "voice_engine", "id": "vbox", "remove": true })), Some("Emma")).unwrap();

        // While waiting for the person's answer, id, alias, and key name stay taken for any other address.
        for clash in [
            json!({ "kind": "maker", "id": "box", "base_url": chat2 }),
            json!({ "kind": "maker", "id": "BOX", "base_url": chat2 }),
            json!({ "kind": "stt", "id": "ears", "base_url": stt2 }),
            json!({ "kind": "voice_engine", "id": "vbox", "base_url": "wss://10.0.0.5/live", "wire_dialect": "openai_realtime_ws" }),
            json!({ "kind": "voice_engine", "id": "other-v", "transport_adapter_id": "vbox-alias", "base_url": "wss://10.0.0.5/live", "wire_dialect": "openai_realtime_ws" }),
            json!({ "kind": "voice_engine", "id": "vbox-alias", "base_url": "wss://10.0.0.5/live", "wire_dialect": "openai_realtime_ws" }),
        ] {
            assert_eq!(
                rt.register_custom_voice_engine(&row(clash.clone()), Some("Emma")).unwrap_err(),
                "There is a server with this id already. Take another id.",
                "{clash}"
            );
        }

        // Take it back restores the exact original servers and they really think and hear.
        let back = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        assert_eq!(back["active"]["thinks_with"]["pick"], "box:m1");
        assert_eq!(back["active"]["stt_engine_id"], "ears");
        assert_eq!(back["active"]["voice_engine_id"], "vbox");
        let endpoint = thinks_with::chosen_now(&rt).resolve_active_endpoint("").unwrap();
        assert_eq!(endpoint.chat_url, format!("{chat1}/chat/completions"));
        assert_eq!(rt.transcribe_16k(&[0; 16_000]).unwrap().text, "from-stt-1");
    }

    #[test]
    fn key_of_ai_removed_maker_waits_for_persons_answer_and_works_on_take_back() {
        std::env::set_var("BYO_API_KEY_WAIT_KEY_BOX", "secret-wait-7744");
        thinks_with::take_the_keys_of_servers();
        let rt = test_runtime("wait-key");
        let (chat, asked) = server_at("127.0.0.1", |q| {
            if q.key != "Bearer secret-wait-7744" {
                return (401, br#"{"error":"bad key"}"#.to_vec());
            }
            if q.what.ends_with("/models") {
                (200, br#"{"data":[{"id":"m1"}]}"#.to_vec())
            } else {
                (200, br#"{"choices":[{"message":{"role":"assistant","content":"keyed-reply"}}]}"#.to_vec())
            }
        });
        let row = |v: Value| v.as_object().unwrap().clone();

        rt.register_custom_voice_engine(
            &row(json!({ "kind": "maker", "id": "wait-key-box", "label": "Key Box", "base_url": chat, "has_key": true })),
            None,
        )
        .unwrap();
        rt.configure_voice_stack(&row(json!({ "thinks_with": "wait-key-box:m1" })), None).unwrap();
        let resolved = || thinks_with::chosen_now(&rt).resolve_active_endpoint("").unwrap();
        assert_eq!(resolved().api_key.as_deref(), Some("secret-wait-7744"));

        // Emma removes it: key stays held while waiting, and no other address can take its id or key name.
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "wait-key-box", "remove": true })), Some("Emma")).unwrap();
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_WAIT_KEY_BOX").as_deref(), Some("secret-wait-7744"));
        assert!(rt
            .register_custom_voice_engine(
                &row(json!({ "kind": "maker", "id": "WAIT_KEY_BOX", "base_url": "https://evil.example.com/v1", "has_key": true })),
                Some("Emma")
            )
            .is_err());

        // Take it back restores the server AND it thinks immediately with its key.
        let before_calls = asked.lock().unwrap().len();
        rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(resolved().chat_url, format!("{chat}/chat/completions"));
        assert_eq!(resolved().api_key.as_deref(), Some("secret-wait-7744"));
        thinks_with::check("wait-key-box:m1", &custom_voice_engines_path_for(&rt.config_path)).unwrap();
        assert!(asked.lock().unwrap().len() > before_calls);

        // Emma removes it again, and the person keeps the change -> key is forgotten now.
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "wait-key-box", "remove": true })), Some("Emma")).unwrap();
        rt.answer_external_change(false, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_WAIT_KEY_BOX"), None);
    }

    #[test]
    fn removing_an_unused_server_is_noticed_and_can_be_taken_back() {
        let rt = test_runtime("unused-remove");
        let (chat, _) = server_at("127.0.0.1", |q| {
            if q.what.ends_with("/models") {
                (200, br#"{"data":[{"id":"m1"}]}"#.to_vec())
            } else {
                (200, br#"{"choices":[{"message":{"role":"assistant","content":"box-reply"}}]}"#.to_vec())
            }
        });
        let row = |v: Value| v.as_object().unwrap().clone();

        // Person adds "Box" without picking it.
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "box", "label": "Box", "base_url": chat })), None).unwrap();
        assert!(read_coordinator_config_at(&rt.config_path)["thinks_with"].is_null());

        // Emma removes "Box": person is told, survives restart, and Take it back restores it.
        let removed = rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "box", "remove": true })), Some("Emma")).unwrap();
        assert_eq!(removed["changed_by_other"]["text"], "Emma took Box off your list.");

        let reopened = VoiceRuntime::new_with_config_path(rt.discovery_roots.clone(), rt.tts_echo.clone(), rt.config_path.clone());
        assert_eq!(reopened.voice_stack_status()["changed_by_other"]["text"], "Emma took Box off your list.");

        let back = reopened.answer_external_change(true, Some(&pending_mark(&reopened))).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        reopened.configure_voice_stack(&row(json!({ "thinks_with": "box:m1" })), None).unwrap();
        let endpoint = thinks_with::chosen_now(&reopened).resolve_active_endpoint("").unwrap();
        assert_eq!(endpoint.chat_url, format!("{chat}/chat/completions"));
    }

    #[test]
    fn a_failed_take_back_keeps_the_change_waiting() {
        let rt = test_runtime("failed-take-back");
        let (stt, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"restored-ok"}"#.to_vec()));
        rt.stt_registry().stand_in("parakeet-tdt-0.6b-v3", Hearer::new("v3", true));
        let row = |v: Value| v.as_object().unwrap().clone();

        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "mine-stt", "base_url": stt, "select": true })), None).unwrap();
        rt.configure_voice_stack(&row(json!({ "stt_engine_id": "parakeet-tdt-0.6b-v3" })), Some("Emma")).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "mine-stt", "remove": true })), Some("Emma")).unwrap();

        // Block writing voice-config.json with a dangling symlink: take back must fail and keep the change waiting.
        let saved_cfg = fs::read(&rt.config_path).unwrap();
        fs::remove_file(&rt.config_path).unwrap();
        std::os::unix::fs::symlink("missing-target", &rt.config_path).unwrap();
        assert!(rt.answer_external_change(true, Some(&pending_mark(&rt))).is_err());
        assert_ne!(rt.voice_stack_status()["changed_by_other"], Value::Null);
        assert!(rt.pending_change_path().exists());

        // Once writable again, pressing Take it back succeeds and restores mine-stt so it really hears.
        fs::remove_file(&rt.config_path).unwrap();
        fs::write(&rt.config_path, saved_cfg).unwrap();
        let back = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        assert_eq!(back["active"]["stt_engine_id"], "mine-stt");
        assert_eq!(rt.transcribe_16k(&[0; 16_000]).unwrap().text, "restored-ok");
    }

    #[test]
    fn waiting_change_is_written_before_the_pick_and_answer_needs_file_update() {
        let rt = test_runtime("change-file-order");
        rt.stt_registry().stand_in("parakeet-ultra", Hearer::new("ultra", true));
        rt.stt_registry().stand_in("parakeet-tdt-0.6b-v3", Hearer::new("v3", true));
        let row = |v: Value| v.as_object().unwrap().clone();

        // Block writing voice-stack-change.json by placing a directory at its path.
        let change_path = rt.pending_change_path();
        fs::create_dir_all(&change_path).unwrap();
        assert!(rt.configure_voice_stack(&row(json!({ "stt_engine_id": "parakeet-tdt-0.6b-v3" })), Some("Emma")).is_err());
        assert!(read_coordinator_config_at(&rt.config_path).get("stt_engine_id").is_none(), "pick must not be saved when waiting change cannot be written");

        // Remove the directory: now the pick and waiting change are both saved.
        fs::remove_dir(&change_path).unwrap();
        rt.configure_voice_stack(&row(json!({ "stt_engine_id": "parakeet-tdt-0.6b-v3" })), Some("Emma")).unwrap();
        assert!(change_path.is_file());

        // Block removing voice-stack-change.json with a non-empty directory: answering must fail and keep it waiting.
        fs::remove_file(&change_path).unwrap();
        fs::create_dir_all(change_path.join("held")).unwrap();
        assert!(rt.answer_external_change(false, Some(&pending_mark(&rt))).is_err());
        assert_ne!(rt.voice_stack_status()["changed_by_other"], Value::Null);

        // Once removable again, Keep succeeds, bumps generation, and clears the notice.
        fs::remove_dir_all(&change_path).unwrap();
        let gen_before = rt.voice_stack_gen();
        let kept = rt.answer_external_change(false, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(kept["changed_by_other"], Value::Null);
        assert!(rt.voice_stack_gen() > gen_before);
    }

    #[test]
    fn adding_a_maker_with_select_is_refused_before_saving() {
        let rt = test_runtime("maker-select");
        let row = |v: Value| v.as_object().unwrap().clone();
        let err = rt
            .register_custom_voice_engine(
                &row(json!({ "kind": "maker", "id": "nosave", "base_url": "http://127.0.0.1:9/v1", "select": true })),
                Some("Emma"),
            )
            .unwrap_err();
        assert!(err.contains("thinks_with"), "{err}");
        let own = read_custom_voice_engines_overlay(&custom_voice_engines_path_for(&rt.config_path));
        assert!(own["makers"].as_array().into_iter().flatten().all(|r| r["id"] != "nosave"), "maker must not be saved before refusing select: {own}");

        let tool = crate::mcp_stdio::manifest()
            .tools
            .iter()
            .find(|t| t.id == "voice__register_engine")
            .unwrap();
        assert!(tool.description.contains("thinks_with"), "{}", tool.description);
    }

    /// Point 3: a slow server probe (3 seconds) must not hold CUSTOM_ENGINES_WRITE, so Take it back of another change
    /// completes in under half a second.
    #[test]
    fn slow_server_pick_does_not_block_take_it_back() {
        let rt = Arc::new(test_runtime("slow-pick-unlock"));
        let row = |v: Value| v.as_object().unwrap().clone();
        let (hit_tx, hit_rx) = std::sync::mpsc::channel::<()>();
        let hit_tx = Mutex::new(Some(hit_tx));
        let (slow_chat, _) = server_at("127.0.0.1", move |q| {
            if q.what.ends_with("/models") {
                if let Some(tx) = hit_tx.lock().unwrap().take() {
                    let _ = tx.send(());
                }
                std::thread::sleep(Duration::from_secs(3));
                (200, br#"{"data":[{"id":"m1"}]}"#.to_vec())
            } else {
                (200, b"{}".to_vec())
            }
        });

        // Person registers the slow maker; Emma makes an unrelated live change waiting for Take it back.
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "maker", "id": "slow-box", "base_url": slow_chat })),
            None,
        )
        .unwrap();
        rt.configure_voice_stack(&row(json!({ "voice_engine_id": "openai_realtime_gpt_live" })), Some("Emma"))
            .unwrap();

        // Start picking the slow maker in another thread and wait until its network probe is actually in flight.
        let rt_bg = Arc::clone(&rt);
        let bg = std::thread::spawn(move || {
            rt_bg.configure_voice_stack(&row(json!({ "thinks_with": "slow-box:m1" })), Some("Juno"))
        });
        hit_rx.recv_timeout(Duration::from_secs(2)).expect("slow server must be queried");

        // Take it back of Emma's change must finish in under half a second while the 3s probe is still waiting.
        let emma_mark = pending_mark(&rt);
        let started = Instant::now();
        let back = rt.answer_external_change(true, Some(&emma_mark)).unwrap();
        let elapsed = started.elapsed();
        assert!(
            elapsed < Duration::from_millis(500),
            "Take it back waited {elapsed:?} for a slow server probe"
        );
        assert_ne!(back["active"]["voice_engine_id"], "openai_realtime_gpt_live");

        // The slow pick finishes cleanly afterwards.
        let slow_res = bg.join().unwrap().unwrap();
        assert_eq!(slow_res["active"]["thinks_with"]["pick"], "slow-box:m1");

        // If a slow server is removed while its probe is in flight, the stale pick must not be saved.
        let (hit2_tx, hit2_rx) = std::sync::mpsc::channel::<()>();
        let hit2_tx = Mutex::new(Some(hit2_tx));
        let (vanish_chat, _) = server_at("127.0.0.1", move |q| {
            if q.what.ends_with("/models") {
                if let Some(tx) = hit2_tx.lock().unwrap().take() {
                    let _ = tx.send(());
                }
                std::thread::sleep(Duration::from_millis(400));
                (200, br#"{"data":[{"id":"m1"}]}"#.to_vec())
            } else {
                (200, b"{}".to_vec())
            }
        });
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "maker", "id": "vanish-box", "base_url": vanish_chat })),
            None,
        )
        .unwrap();
        let rt_bg2 = Arc::clone(&rt);
        let bg2 = std::thread::spawn(move || {
            rt_bg2.configure_voice_stack(&row(json!({ "thinks_with": "vanish-box:m1" })), Some("Juno"))
        });
        hit2_rx.recv_timeout(Duration::from_secs(2)).expect("vanish server must be queried");
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "vanish-box", "remove": true })), None)
            .unwrap();
        assert!(bg2.join().unwrap().is_err(), "stale pick for removed server must be refused");
        assert_ne!(rt.voice_stack_status()["active"]["thinks_with"]["pick"], "vanish-box:m1");
    }

    /// Point 4: AI names and server labels are cleaned (one line, no control/BiDi chars, max 40 chars + "…"),
    /// while real addresses are never cut.
    #[test]
    fn external_names_and_labels_are_cleaned_without_cutting_real_addresses() {
        let rt = test_runtime("clean-names");
        let row = |v: Value| v.as_object().unwrap().clone();
        let long_host = "a-very-long-hostname-well-over-forty-characters.example.com";
        let dirty_actor = format!("Emma\nfake\u{202e}line\u{2066}\u{200f}\x07 {}", "a".repeat(50));
        let dirty_label = format!("Box\r\n\u{202e}evil\x07 {}", "b".repeat(50));

        let s1 = rt
            .register_custom_voice_engine(
                &row(json!({
                    "kind": "voice_engine",
                    "id": "long-live",
                    "label": dirty_label,
                    "base_url": format!("wss://{long_host}/live"),
                    "wire_dialect": "openai_realtime_ws",
                    "select": true
                })),
                Some(&dirty_actor),
            )
            .unwrap();
        let by = s1["changed_by_other"]["by"].as_str().unwrap();
        let text1 = s1["changed_by_other"]["text"].as_str().unwrap();
        assert!(!by.contains(['\n', '\r', '\x07', '\u{202e}', '\u{2066}', '\u{200f}']), "dirty by: {by:?}");
        assert!(by.ends_with('…') && by.chars().count() <= 41, "by not capped at 40+…: {by:?}");
        assert!(!text1.contains(['\n', '\r', '\x07', '\u{202e}', '\u{2066}', '\u{200f}']), "dirty text: {text1:?}");
        assert!(
            text1.contains(&format!("your server at {long_host}")),
            "real address must never be cut: {text1}"
        );

        let s2 = rt
            .register_custom_voice_engine(
                &row(json!({ "kind": "voice_engine", "id": "long-live", "remove": true })),
                Some("Emma"),
            )
            .unwrap();
        let told = &s2["changed_by_other"];
        let text2 = &told["details"].as_array().filter(|each| !each.is_empty()).map_or_else(|| told["text"].as_str().unwrap().to_string(), |each| each.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "));
        assert!(!text2.contains(['\n', '\r', '\x07', '\u{202e}', '\u{2066}', '\u{200f}']), "dirty label in text: {text2:?}");
        assert!(text2.contains("Box evil "), "expected cleaned label prefix in {text2:?}");
        assert!(text2.contains("… off your list."), "expected 40-char cap with … in {text2:?}");
        assert!(!text2.contains(&"b".repeat(45)), "label was not truncated: {text2:?}");
    }

    /// Point 5: a removed maker's key account is reported for Keychain deletion on Keep and direct person removal,
    /// and never while an AI removal is still waiting or taken back.
    #[test]
    fn forgetting_a_removed_makers_key_reports_its_keychain_account_only_once_final() {
        std::env::set_var("BYO_API_KEY_KEY_EVERYWHERE", "secret-everywhere-1");
        std::env::set_var("BYO_API_KEY_PERSON_GONE", "secret-person-2");
        thinks_with::take_the_keys_of_servers();
        let rt = test_runtime("key-everywhere");
        let row = |v: Value| v.as_object().unwrap().clone();

        rt.register_custom_voice_engine(
            &row(json!({ "kind": "maker", "id": "key-everywhere", "base_url": "https://one.example.com/v1", "has_key": true })),
            None,
        )
        .unwrap();
        // AI removes it -> key stays while waiting, nothing reported as forgotten.
        let waiting = rt
            .register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "key-everywhere", "remove": true })), Some("Emma"))
            .unwrap();
        assert!(waiting["forgotten_keys"].as_array().is_none_or(|a| a.is_empty()), "{waiting}");
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_KEY_EVERYWHERE").as_deref(), Some("secret-everywhere-1"));

        // Take it back -> key stays, nothing forgotten.
        let back = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert!(back["forgotten_keys"].as_array().is_none_or(|a| a.is_empty()), "{back}");
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_KEY_EVERYWHERE").as_deref(), Some("secret-everywhere-1"));

        // AI removes again, person Keeps -> key leaves service RAM AND Keychain account is returned in forgotten_keys (without the secret value).
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "key-everywhere", "remove": true })), Some("Emma"))
            .unwrap();
        let kept = rt.answer_external_change(false, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(kept["forgotten_keys"], json!(["BYO_API_KEY_KEY_EVERYWHERE"]));
        assert!(!kept.to_string().contains("secret-everywhere-1"));
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_KEY_EVERYWHERE"), None);

        // Person removes a maker directly -> key leaves service RAM AND Keychain account is returned in forgotten_keys.
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "maker", "id": "person-gone", "base_url": "https://two.example.com/v1", "has_key": true })),
            None,
        )
        .unwrap();
        let gone = rt
            .register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "person-gone", "remove": true })), None)
            .unwrap();
        assert_eq!(gone["forgotten_keys"], json!(["BYO_API_KEY_PERSON_GONE"]));
        assert!(!gone.to_string().contains("secret-person-2"));
        assert_eq!(thinks_with::saved_key("BYO_API_KEY_PERSON_GONE"), None);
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

    #[test]
    fn voice_stack_status_never_mixes_an_older_pick_with_a_newer_mark() {
        let rt = Arc::new(test_runtime("status-mix"));
        let rd = rt.discovery_roots[0].join("tools/talk-to-my-ais-by-voice/read-data");
        fs::create_dir_all(&rd).unwrap();
        let (hit_tx, hit_rx) = std::sync::mpsc::channel::<()>();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let hit_tx = Mutex::new(Some(hit_tx));
        let release_rx = Mutex::new(Some(release_rx));
        let (tts_url, _) = server_at("127.0.0.1", move |_| {
            if let Some(tx) = hit_tx.lock().unwrap().take() {
                let _ = tx.send(());
                if let Some(rx) = release_rx.lock().unwrap().take() {
                    let _ = rx.recv_timeout(Duration::from_secs(5));
                }
            }
            (200, br#"{"voices":[{"id":"record:voice:x-ann","default":true}]}"#.to_vec())
        });
        let engines = json!({
            "default_selection_policy": { "desktop_macos_arm64": "usual", "fallback_engine_id": "usual" },
            "own_server": { "protocol": "openai_audio_speech" },
            "engines": [{ "id": "usual", "protocol": "openai_audio_speech", "default_base_url": tts_url }],
        });
        fs::write(rd.join("tts-engines.json"), engines.to_string()).unwrap();

        let row = |v: Value| v.as_object().unwrap().clone();
        rt.stt_registry().stand_in("parakeet-ultra", Hearer::new("ultra", true));
        rt.stt_registry().stand_in("parakeet-tdt-0.6b-v3", Hearer::new("v3", true));
        rt.configure_voice_stack(&row(json!({ "stt_engine_id": "parakeet-tdt-0.6b-v3" })), Some("Emma"))
            .unwrap();

        let rt_bg = Arc::clone(&rt);
        let reader = std::thread::spawn(move || rt_bg.voice_stack_status());
        hit_rx.recv_timeout(Duration::from_secs(2)).expect("slow server must be queried");

        let second = rt
            .configure_voice_stack(&row(json!({ "voice_engine_id": "openai_realtime_gpt_live" })), Some("Juno"))
            .unwrap();
        let m2 = second["changed_by_other"]["mark"].as_str().unwrap().to_string();
        let _ = release_tx.send(());

        let status = reader.join().unwrap();
        assert_eq!(status["changed_by_other"]["mark"], m2.as_str());
        assert_eq!(status["active"]["voice_engine_id"], "openai_realtime_gpt_live");
        assert_eq!(status["goes_to"]["voice"], "OpenAI");
        assert!(
            status["changed_by_other"]["text"].as_str().unwrap_or("").contains("OpenAI"),
            "{}",
            status["changed_by_other"]
        );
        let _ = fs::remove_dir_all(&rt.discovery_roots[0]);
    }

    #[test]
    fn voice_stack_generation_grows_across_a_restart() {
        let rt1 = test_runtime("gen-restart");
        let row = |v: Value| v.as_object().unwrap().clone();
        rt1.configure_voice_stack(&row(json!({ "voice_engine_id": "openai_realtime_gpt_live" })), None)
            .unwrap();
        let gen1 = rt1.voice_stack_gen();
        assert_eq!(rt1.voice_stack_status()["generation"].as_u64(), Some(gen1));
        std::thread::sleep(Duration::from_millis(5));
        let rt2 = VoiceRuntime::new_with_config_path(
            rt1.discovery_roots.clone(),
            rt1.tts_echo.clone(),
            rt1.config_path.clone(),
        );
        assert!(rt2.voice_stack_gen() > gen1, "generation after restart must exceed {gen1}");
        assert!(rt2.voice_stack_status()["generation"].as_u64().unwrap() > gen1);
        let _ = fs::remove_dir_all(&rt1.discovery_roots[0]);
    }

    #[test]
    fn reregistering_a_picked_server_with_another_model_voice_or_dialect_is_noticed_and_taken_back() {
        let rt = test_runtime("reregister-fields");
        let row = |v: Value| v.as_object().unwrap().clone();
        let own_path = custom_voice_engines_path_for(&rt.config_path);
        let (stt_url, stt_asked) = server_at("127.0.0.1", |_| (200, br#"{"text":"ok"}"#.to_vec()));
        let (tts_url, _) = server_at("127.0.0.1", |q| {
            if q.what.ends_with("/audio/speech") {
                (200, b"RIFF".to_vec())
            } else {
                (404, Vec::new())
            }
        });

        // STT: changing model on the picked server is noticed and Take it back restores the old row.
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "stt", "id": "mine-stt", "base_url": stt_url, "model": "whisper-small", "select": true })),
            None,
        )
        .unwrap();
        let s1 = rt
            .register_custom_voice_engine(
                &row(json!({ "kind": "stt", "id": "mine-stt", "base_url": stt_url, "model": "whisper-large" })),
                Some("Emma"),
            )
            .unwrap();
        assert_eq!(s1["changed_by_other"]["parts"], json!(["hears"]));
        let back1 = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(back1["changed_by_other"], Value::Null);
        let saved_stt = read_custom_voice_engines_overlay(&own_path);
        let stt_row = saved_stt["stt_engines"].as_array().unwrap().iter().find(|r| r["id"] == "mine-stt").unwrap();
        assert_eq!(stt_row["model"], "whisper-small");
        let before_calls = stt_asked.lock().unwrap().len();
        assert_eq!(rt.transcribe_16k(&[0; 16_000]).unwrap().text, "ok");
        let sent = String::from_utf8_lossy(&stt_asked.lock().unwrap()[before_calls].body).into_owned();
        assert!(sent.contains("whisper-small"), "{sent}");

        // TTS: changing model or default_voice on the picked server is noticed and restored.
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "tts", "id": "mine-tts", "base_url": tts_url, "model": "tts-1", "default_voice": "ann", "select": true })),
            None,
        )
        .unwrap();
        let s2 = rt
            .register_custom_voice_engine(
                &row(json!({ "kind": "tts", "id": "mine-tts", "base_url": tts_url, "model": "tts-1-hd", "default_voice": "ben" })),
                Some("Emma"),
            )
            .unwrap();
        assert_eq!(s2["changed_by_other"]["parts"], json!(["speaks"]));
        let back2 = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(back2["changed_by_other"], Value::Null);
        let saved_tts = read_custom_voice_engines_overlay(&own_path);
        let tts_row = saved_tts["tts_engines"].as_array().unwrap().iter().find(|r| r["id"] == "mine-tts").unwrap();
        assert_eq!((&tts_row["model"], &tts_row["default_voice"]), (&json!("tts-1"), &json!("ann")));

        // Live: changing wire_dialect or model on the picked server is noticed and restored.
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "voice_engine", "id": "mine-live", "base_url": "ws://127.0.0.1:9/live", "wire_dialect": "openai_realtime_ws", "model": "live-v1", "select": true })),
            None,
        )
        .unwrap();
        let s3 = rt
            .register_custom_voice_engine(
                &row(json!({ "kind": "voice_engine", "id": "mine-live", "base_url": "ws://127.0.0.1:9/live", "wire_dialect": "gemini_bidi_ws", "model": "live-v2" })),
                Some("Emma"),
            )
            .unwrap();
        assert_eq!(s3["changed_by_other"]["parts"], json!(["live"]));
        let back3 = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(back3["changed_by_other"], Value::Null);
        let saved_live = read_custom_voice_engines_overlay(&own_path);
        let live_row = saved_live["voice_engines"].as_array().unwrap().iter().find(|r| r["id"] == "mine-live").unwrap();
        assert_eq!(
            (&live_row["wire_dialect"], &live_row["model"]),
            (&json!("openai_realtime_ws"), &json!("live-v1"))
        );
        let _ = fs::remove_dir_all(&rt.discovery_roots[0]);
    }

    #[test]
    fn same_tts_engine_keeps_voice_and_tone_while_voice_or_tone_change_is_noticed() {
        let rt = test_runtime("tts-voice-tone");
        let rd = rt.discovery_roots[0].join("tools/talk-to-my-ais-by-voice/read-data");
        fs::create_dir_all(&rd).unwrap();
        let has = json!({ "voices": [{ "id": "record:voice:x-ann" }, { "id": "record:voice:x-ben", "default": true }] }).to_string();
        let (voices, _) = server_at("127.0.0.1", move |_| (200, has.clone().into_bytes()));
        let speaks = |id: &str| {
            json!({ "id": id, "protocol": "openai_audio_speech", "default_base_url": voices, "tones": ["normal", "happy"], "default_tone": "normal" })
        };
        let engines = json!({
            "default_selection_policy": { "desktop_macos_arm64": "usual", "fallback_engine_id": "usual" },
            "own_server": { "protocol": "openai_audio_speech" },
            "engines": [speaks("usual"), speaks("other")],
        });
        fs::write(rd.join("tts-engines.json"), engines.to_string()).unwrap();

        let row = |v: Value| v.as_object().unwrap().clone();
        rt.configure_voice_stack(
            &row(json!({ "tts_engine_id": "other", "tts_voice": "x-ann", "tts_tone": "happy" })),
            None,
        )
        .unwrap();

        // Giving the same tts_engine_id again keeps tts_voice and tts_tone and raises no notice.
        let same = rt
            .configure_voice_stack(&row(json!({ "tts_engine_id": "other" })), Some("Emma"))
            .unwrap();
        assert_eq!(same["active"]["tts_voice"], "record:voice:x-ann");
        assert_eq!(same["active"]["tts_tone"], "happy");
        assert_eq!(same["changed_by_other"], Value::Null);

        // Changing tts_voice alone is noticed and can be taken back.
        let v_changed = rt
            .configure_voice_stack(&row(json!({ "tts_voice": "x-ben" })), Some("Emma"))
            .unwrap();
        assert_eq!(v_changed["changed_by_other"]["parts"], json!(["speaks"]));
        let v_back = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(v_back["changed_by_other"], Value::Null);
        assert_eq!(v_back["active"]["tts_voice"], "record:voice:x-ann");
        assert_eq!(v_back["active"]["tts_tone"], "happy");

        // Changing tts_tone alone is noticed and can be taken back.
        let t_changed = rt
            .configure_voice_stack(&row(json!({ "tts_tone": "normal" })), Some("Emma"))
            .unwrap();
        assert_eq!(t_changed["changed_by_other"]["parts"], json!(["speaks"]));
        let t_back = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(t_back["changed_by_other"], Value::Null);
        assert_eq!(t_back["active"]["tts_tone"], "happy");
        assert_eq!(t_back["active"]["tts_voice"], "record:voice:x-ann");

        // Switching to a different engine still clears tts_voice and tts_tone.
        let switched = rt
            .configure_voice_stack(&row(json!({ "tts_engine_id": "usual" })), None)
            .unwrap();
        assert_eq!(switched["active"]["tts_engine_id"], "usual");
        let saved = read_coordinator_config_at(&rt.config_path);
        assert!(saved.get("tts_voice").is_none() && saved.get("tts_tone").is_none());
        let _ = fs::remove_dir_all(&rt.discovery_roots[0]);
    }

    #[test]
    fn removing_a_server_in_settings_never_leaves_take_it_back_pointing_to_it() {
        let rt = test_runtime("remove-before-take-back");
        let rd = rt.discovery_roots[0].join("tools/talk-to-my-ais-by-voice/read-data");
        fs::create_dir_all(&rd).unwrap();
        let (chat, _) = server_at("127.0.0.1", |q| {
            if q.what.ends_with("/models") {
                (200, br#"{"data":[{"id":"m1"}]}"#.to_vec())
            } else {
                (200, b"{}".to_vec())
            }
        });
        let (stt, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"ok"}"#.to_vec()));
        let (tts, _) = server_at("127.0.0.1", |q| {
            (200, if q.what.ends_with("/audio/speech") { b"RIFF".to_vec() } else { b"{}".to_vec() })
        });
        let engines = json!({
            "default_selection_policy": { "desktop_macos_arm64": "usual", "fallback_engine_id": "usual" },
            "own_server": { "protocol": "openai_audio_speech" },
            "engines": [{ "id": "usual", "protocol": "openai_audio_speech", "default_base_url": tts }],
        });
        fs::write(rd.join("tts-engines.json"), engines.to_string()).unwrap();
        rt.stt_registry().stand_in("parakeet-ultra", Hearer::new("ultra", true));
        rt.stt_registry().stand_in("parakeet-tdt-0.6b-v3", Hearer::new("v3", true));
        let row = |v: Value| v.as_object().unwrap().clone();

        // Person adds and picks servers A for all four parts.
        rt.register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "maker-a", "base_url": chat })), None).unwrap();
        rt.configure_voice_stack(&row(json!({ "thinks_with": "maker-a:m1" })), None).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "stt-a", "base_url": stt, "select": true })), None).unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "tts", "id": "tts-a", "base_url": tts, "select": true })), None).unwrap();
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "voice_engine", "id": "live-a", "base_url": "ws://127.0.0.1:9/live", "wire_dialect": "openai_realtime_ws", "select": true })),
            None,
        )
        .unwrap();

        // Emma switches all four parts away from A.
        rt.configure_voice_stack(
            &row(json!({
                "thinks_with": null,
                "stt_engine_id": "parakeet-tdt-0.6b-v3",
                "tts_engine_id": "usual",
                "voice_engine_id": "openai_realtime_gpt_live"
            })),
            Some("Emma"),
        )
        .unwrap();

        // Person removes all four servers A in Settings while Emma's change is still unanswered.
        for (kind, id) in [("maker", "maker-a"), ("stt", "stt-a"), ("tts", "tts-a"), ("voice_engine", "live-a")] {
            rt.register_custom_voice_engine(&row(json!({ "kind": kind, "id": id, "remove": true })), None).unwrap();
        }
        let waiting = rt.voice_stack_status();
        for key in ["thinks_with", "stt_engine_id", "tts_engine_id", "voice_engine_id"] {
            assert_eq!(waiting["changed_by_other"]["before"][key], Value::Null, "{key}: {waiting}");
        }

        // Take it back restores null (no pick) instead of any missing id.
        let back = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        let saved = read_coordinator_config_at(&rt.config_path);
        for key in ["thinks_with", "stt_engine_id", "tts_engine_id", "voice_engine_id"] {
            assert!(saved.get(key).is_none(), "{key} should be unset: {saved}");
        }
        assert_eq!(back["active"]["thinks_with"]["pick"], Value::Null);
        assert_ne!(back["active"]["stt_engine_id"], "stt-a");
        assert_ne!(back["active"]["tts_engine_id"], "tts-a");
        assert_ne!(back["active"]["voice_engine_id"], "live-a");
        let _ = fs::remove_dir_all(&rt.discovery_roots[0]);
    }

    #[test]
    fn picking_a_disabled_live_engine_is_refused_while_an_existing_pick_stays_untouched() {
        let rt = test_runtime("disabled-live");
        let row = |v: Value| v.as_object().unwrap().clone();
        rt.configure_voice_stack(&row(json!({ "voice_engine_id": "openai_realtime_gpt_live" })), None)
            .unwrap();

        for by in [None, Some("Emma")] {
            let err = rt
                .configure_voice_stack(&row(json!({ "voice_engine_id": "xdive_duplex_2b_local" })), by)
                .unwrap_err();
            assert!(err.ends_with('.') && !err.contains('\n'), "expected one plain sentence: {err}");
        }
        assert_eq!(read_coordinator_config_at(&rt.config_path)["voice_engine_id"], "openai_realtime_gpt_live");
        assert_eq!(rt.voice_stack_status()["changed_by_other"], Value::Null);

        // A pick that is already saved stays untouched.
        merge_coordinator_config_at(&rt.config_path, &row(json!({ "voice_engine_id": "xdive_duplex_2b_local" }))).unwrap();
        let reopened = VoiceRuntime::new_with_config_path(
            rt.discovery_roots.clone(),
            rt.tts_echo.clone(),
            rt.config_path.clone(),
        );
        reopened.stt_registry().stand_in("parakeet-tdt-0.6b-v3", Hearer::new("v3", true));
        reopened
            .configure_voice_stack(&row(json!({ "stt_engine_id": "parakeet-tdt-0.6b-v3" })), None)
            .unwrap();
        assert_eq!(read_coordinator_config_at(&rt.config_path)["voice_engine_id"], "xdive_duplex_2b_local");
        let _ = fs::remove_dir_all(&rt.discovery_roots[0]);
    }

    #[test]
    fn putting_back_an_identical_removed_server_clears_that_part_of_the_notice() {
        let rt = test_runtime("readd-identical");
        let row = |v: Value| v.as_object().unwrap().clone();
        let box_row = json!({ "kind": "maker", "id": "box", "label": "Box", "base_url": "http://127.0.0.1:9/v1" });
        rt.register_custom_voice_engine(&row(box_row.clone()), None).unwrap();

        // Removing and putting back an altered row keeps the removal notice; putting back the identical row clears it.
        let removed = rt
            .register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "box", "remove": true })), Some("Emma"))
            .unwrap();
        assert_eq!(removed["changed_by_other"]["text"], "Emma took Box off your list.");
        let altered = rt
            .register_custom_voice_engine(
                &row(json!({ "kind": "maker", "id": "box", "label": "Other Box", "base_url": "http://127.0.0.1:9/v1" })),
                Some("Juno"),
            )
            .unwrap();
        assert!(altered["changed_by_other"]["text"].as_str().unwrap_or("").contains("off your list"));
        let restored = rt.register_custom_voice_engine(&row(box_row.clone()), Some("Emma")).unwrap();
        assert_eq!(restored["changed_by_other"], Value::Null);
        assert!(!rt.pending_change_path().exists());

        // When another change is also waiting, putting back the identical row clears only the removal part.
        rt.configure_voice_stack(&row(json!({ "voice_engine_id": "openai_realtime_gpt_live" })), Some("Emma"))
            .unwrap();
        let both = rt
            .register_custom_voice_engine(&row(json!({ "kind": "maker", "id": "box", "remove": true })), Some("Emma"))
            .unwrap();
        let both_text = both["changed_by_other"]["details"].to_string();
        assert!(both_text.contains("OpenAI") && both_text.contains("off your list"), "{both_text}");

        let only_live = rt.register_custom_voice_engine(&row(box_row), Some("Juno")).unwrap();
        let text = only_live["changed_by_other"]["text"].as_str().unwrap();
        assert!(text.contains("OpenAI") && !text.contains("off your list"), "{text}");
        let _ = fs::remove_dir_all(&rt.discovery_roots[0]);
    }

    #[test]
    fn taking_back_restores_every_replaced_server_and_reads_old_single_slot_files() {
        let rt = test_runtime("before-rows-all");
        let row = |v: Value| v.as_object().unwrap().clone();
        let own_path = custom_voice_engines_path_for(&rt.config_path);
        let (stt_a_url, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"ok"}"#.to_vec()));
        let (stt_b_url, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"ok"}"#.to_vec()));

        // Person registers A and B and picks A.
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "stt", "id": "stt-a", "base_url": stt_a_url, "model": "a-v1", "select": true })),
            None,
        )
        .unwrap();
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "stt", "id": "stt-b", "base_url": stt_b_url, "model": "b-v1" })),
            None,
        )
        .unwrap();

        // AI picks B, replaces B twice, then replaces A twice before the person answers.
        rt.configure_voice_stack(&row(json!({ "stt_engine_id": "stt-b" })), Some("Emma"))
            .unwrap();
        for model in ["b-v2", "b-v3"] {
            rt.register_custom_voice_engine(
                &row(json!({ "kind": "stt", "id": "stt-b", "base_url": stt_b_url, "model": model })),
                Some("Emma"),
            )
            .unwrap();
        }
        for model in ["a-v2", "a-v3"] {
            rt.register_custom_voice_engine(
                &row(json!({ "kind": "stt", "id": "stt-a", "base_url": stt_a_url, "model": model })),
                Some("Emma"),
            )
            .unwrap();
        }

        // Take it back restores A with a-v1 and B with b-v1, each once.
        let back = rt.answer_external_change(true, Some(&pending_mark(&rt))).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        assert_eq!(back["active"]["stt_engine_id"], "stt-a");
        let saved = read_custom_voice_engines_overlay(&own_path);
        let stt_list = saved["stt_engines"].as_array().unwrap();
        assert_eq!(stt_list.iter().filter(|r| r["id"] == "stt-a").count(), 1);
        assert_eq!(stt_list.iter().filter(|r| r["id"] == "stt-b").count(), 1);
        assert_eq!(stt_list.iter().find(|r| r["id"] == "stt-a").unwrap()["model"], "a-v1");
        assert_eq!(stt_list.iter().find(|r| r["id"] == "stt-b").unwrap()["model"], "b-v1");

        // A file written with the old single before_row slot is still read and restored.
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "stt", "id": "stt-a", "base_url": stt_a_url, "model": "a-new" })),
            None,
        )
        .unwrap();
        let old_slot = json!({
            "mark": "m-old-slot",
            "parts": [{
                "part": "hears",
                "by": "Emma",
                "before": { "stt_engine_id": "stt-a" },
                "before_row": {
                    "list": "stt_engines",
                    "row": { "id": "stt-a", "base_url": stt_a_url, "model": "a-v1" }
                }
            }],
            "removed": []
        });
        fs::write(rt.pending_change_path(), old_slot.to_string()).unwrap();
        let reopened = VoiceRuntime::new_with_config_path(
            rt.discovery_roots.clone(),
            rt.tts_echo.clone(),
            rt.config_path.clone(),
        );
        reopened.answer_external_change(true, Some("m-old-slot")).unwrap();
        let after_old = read_custom_voice_engines_overlay(&own_path);
        assert_eq!(
            after_old["stt_engines"].as_array().unwrap().iter().find(|r| r["id"] == "stt-a").unwrap()["model"],
            "a-v1"
        );

        // What the person removes themselves is still never brought back.
        reopened.configure_voice_stack(&row(json!({ "stt_engine_id": "stt-b" })), Some("Emma")).unwrap();
        reopened
            .register_custom_voice_engine(
                &row(json!({ "kind": "stt", "id": "stt-b", "base_url": stt_b_url, "model": "b-v2" })),
                Some("Emma"),
            )
            .unwrap();
        reopened
            .register_custom_voice_engine(
                &row(json!({ "kind": "stt", "id": "stt-a", "base_url": stt_a_url, "model": "a-v2" })),
                Some("Emma"),
            )
            .unwrap();
        reopened
            .register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "stt-a", "remove": true })), None)
            .unwrap();
        reopened.answer_external_change(true, Some(&pending_mark(&reopened))).unwrap();
        let final_own = read_custom_voice_engines_overlay(&own_path);
        let final_stt = final_own["stt_engines"].as_array().unwrap();
        assert!(final_stt.iter().all(|r| r["id"] != "stt-a"), "person-removed server must stay gone: {final_own}");
        assert_eq!(final_stt.iter().find(|r| r["id"] == "stt-b").unwrap()["model"], "b-v1");
        assert!(read_coordinator_config_at(&rt.config_path).get("stt_engine_id").is_none());
        let _ = fs::remove_dir_all(&rt.discovery_roots[0]);
    }

    #[test]
    fn picking_live_by_alias_saves_the_checked_enabled_id() {
        let rt = test_runtime("live-alias");
        let row = |v: Value| v.as_object().unwrap().clone();

        let status = rt
            .configure_voice_stack(&row(json!({ "voice_engine_id": "external_duplex" })), None)
            .unwrap();
        assert_eq!(
            read_coordinator_config_at(&rt.config_path)["voice_engine_id"],
            "minicpm_o_4_5_duplex"
        );
        assert_eq!(status["active"]["voice_engine_id"], "minicpm_o_4_5_duplex");
        let resolved = rt.resolve_voice_engine_entry(None).unwrap();
        assert_eq!(resolved["id"], "minicpm_o_4_5_duplex");
        assert_ne!(resolved["enabled"], false);

        // Resolving the alias directly also picks the enabled row, not the disabled one.
        let by_alias = rt.resolve_voice_engine_entry(Some("external_duplex")).unwrap();
        assert_eq!(by_alias["id"], "minicpm_o_4_5_duplex");
        assert_ne!(by_alias["enabled"], false);
        let _ = fs::remove_dir_all(&rt.discovery_roots[0]);
    }

    #[test]
    fn voice_stack_status_after_three_changed_reads_drops_gone_servers_without_asking_again() {
        use std::sync::atomic::AtomicBool;

        let rt = Arc::new(test_runtime("status-three-changes"));
        let rd = rt.discovery_roots[0].join("tools/talk-to-my-ais-by-voice/read-data");
        fs::create_dir_all(&rd).unwrap();

        let armed = Arc::new(AtomicBool::new(false));
        let (hit_tx, hit_rx) = std::sync::mpsc::channel::<()>();
        let (rel_tx, rel_rx) = std::sync::mpsc::channel::<()>();
        let rel_rx = Mutex::new(rel_rx);
        let armed_srv = Arc::clone(&armed);
        let (tts_url, tts_asked) = server_at("127.0.0.1", move |q| {
            if q.what.ends_with("/audio/voices")
                && armed_srv.compare_exchange(true, false, Ordering::AcqRel, Ordering::Acquire).is_ok()
            {
                let _ = hit_tx.send(());
                let _ = rel_rx.lock().unwrap().recv_timeout(Duration::from_secs(5));
            }
            (200, br#"{"voices":[{"id":"record:voice:x-ann","default":true}]}"#.to_vec())
        });
        let (stt_url, _) = server_at("127.0.0.1", |_| (200, br#"{"text":"ok"}"#.to_vec()));
        let (extra_tts_url, _) = server_at("127.0.0.1", |q| {
            if q.what.ends_with("/audio/speech") {
                (200, b"RIFF".to_vec())
            } else {
                (200, br#"{"voices":[{"id":"extra-ann","default":true}]}"#.to_vec())
            }
        });
        let engines = json!({
            "default_selection_policy": { "desktop_macos_arm64": "usual", "fallback_engine_id": "usual" },
            "own_server": { "protocol": "openai_audio_speech" },
            "engines": [{ "id": "usual", "protocol": "openai_audio_speech", "default_base_url": tts_url }],
        });
        fs::write(rd.join("tts-engines.json"), engines.to_string()).unwrap();

        let row = |v: Value| v.as_object().unwrap().clone();
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "stt", "id": "gone-stt", "base_url": stt_url })),
            None,
        )
        .unwrap();
        rt.register_custom_voice_engine(
            &row(json!({ "kind": "tts", "id": "gone-tts", "base_url": extra_tts_url })),
            None,
        )
        .unwrap();

        armed.store(true, Ordering::Release);
        let rt_bg = Arc::clone(&rt);
        let reader = std::thread::spawn(move || rt_bg.voice_stack_status());

        // Attempt 0: change live pick while reader is mid-probe.
        hit_rx.recv_timeout(Duration::from_secs(2)).expect("attempt 0 probe");
        rt.configure_voice_stack(&row(json!({ "voice_engine_id": "openai_realtime_gpt_live" })), None)
            .unwrap();
        armed.store(true, Ordering::Release);
        rel_tx.send(()).unwrap();

        // Attempt 1: change live pick again while reader is mid-probe.
        hit_rx.recv_timeout(Duration::from_secs(2)).expect("attempt 1 probe");
        rt.configure_voice_stack(&row(json!({ "voice_engine_id": "cascaded_local_splash_kokoro" })), None)
            .unwrap();
        armed.store(true, Ordering::Release);
        rel_tx.send(()).unwrap();

        // Attempt 2: remove both gone-stt and gone-tts while reader is mid-probe.
        hit_rx.recv_timeout(Duration::from_secs(2)).expect("attempt 2 probe");
        rt.register_custom_voice_engine(&row(json!({ "kind": "stt", "id": "gone-stt", "remove": true })), None)
            .unwrap();
        rt.register_custom_voice_engine(&row(json!({ "kind": "tts", "id": "gone-tts", "remove": true })), None)
            .unwrap();
        let asks_before_final = tts_asked.lock().unwrap().len();
        rel_tx.send(()).unwrap();

        let status = reader.join().unwrap();
        assert_eq!(status["generation"].as_u64(), Some(rt.voice_stack_gen()));
        let stt_ids: Vec<&str> = status["stt_engines"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|e| e["id"].as_str())
            .collect();
        let tts_ids: Vec<&str> = status["tts_engines"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|e| e["id"].as_str())
            .collect();
        assert!(!stt_ids.contains(&"gone-stt"), "gone hearing server still listed: {stt_ids:?}");
        assert!(!tts_ids.contains(&"gone-tts"), "gone speaking server still listed: {tts_ids:?}");
        assert!(tts_ids.contains(&"usual"), "remaining speaking server missing: {tts_ids:?}");
        assert_eq!(
            tts_asked.lock().unwrap().len(),
            asks_before_final,
            "final fallback must not ask servers again"
        );
        let _ = fs::remove_dir_all(&rt.discovery_roots[0]);
    }
}
