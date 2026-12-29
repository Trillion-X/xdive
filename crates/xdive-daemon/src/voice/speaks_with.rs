//! Who says a line out loud: the voice picked in Settings, or another one when that one can't.
//!
//! The pick is `tts_engine_id` in voice-config.json, with `tts_voice`, `tts_tone` and `speech_rate` beside it. All of it is read for
//! every line, so a new pick counts from the next line on. Who can speak stands in `tts-engines.json`; the person's own servers stand
//! in custom-voice-engines.json under `tts_engines`.
//!
//! When the picked one can't say a line, the one that `fallback_engine_id` names says it, and first why, once. When nobody can speak, the person sees why.

use super::delivery_receipt::AudioDeliveryDetail;
use crate::computer_rpc::ComputerRpcHub;
use crate::endpoint_cfg::{ask_all, is_there, nobody_there, own_server_address, request, your_server_elsewhere, NoAnswer};
use crate::voice::own_voice_echo::TtsEchoTracker;
use crate::voice::traits;
use serde_json::{json, Map, Value};
use std::cell::RefCell;
use std::collections::{HashSet, VecDeque};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

const PLAY: &str = "/usr/bin/afplay";
/// How long a line waits for a server that starts again.
const BACK_WITHIN: Duration = Duration::from_secs(25);
/// So many sounds wait for their line. What nobody says after all makes room for the next.
const MADE_AT_MOST: usize = 8;

/// Somebody who can say a line.
#[derive(Clone, Debug)]
struct Engine {
    id: String,
    name: String,
    server: String,
    /// Whose server it is when it isn't on this Mac. It gets every line to read.
    company: Option<String>,
    model: Option<String>,
    voice: Option<String>,
    tone: Option<String>,
    /// A server of the person's own. It only gets what every server of its kind takes.
    is_own: bool,
}

/// Why a line wasn't said.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Trouble {
    NotThere,
    WantsKey,
    NoSound,
    /// The answer broke off after submission. Some audio may already have played.
    MaybeHeard,
    TimedOut,
    RouteChanged,
    Unwanted,
    Stopped,
}

impl Trouble {
    fn words(self, engine: &Engine) -> String {
        let name = &engine.name;
        match self {
            Self::NotThere if engine.company.is_some() => format!("I can't reach {name}"),
            Self::NotThere => format!("{name} isn't running on this Mac"),
            Self::WantsKey => format!("{name} wants a key"),
            Self::TimedOut => format!("{name} took too long"),
            Self::MaybeHeard => format!("I couldn't confirm playback from {name}"),
            Self::Unwanted => SUPERSEDED.into(),
            Self::RouteChanged => "The selected output changed before playback".into(),
            Self::NoSound | Self::Stopped => format!("{name} gave no sound"),
        }
    }
}

#[derive(Clone, Copy)]
pub(crate) struct OutputTarget<'a> {
    pub uid: &'a str,
    pub user_pinned: bool,
    pub private_output: bool,
    pub allow_default_fallback: bool,
}

/// One line, the way everybody gets it.
struct Line<'a> {
    text: &'a str,
    route_valid: &'a dyn Fn() -> bool,
    is_wanted: &'a dyn Fn() -> bool,
    target_uid: Option<&'a str>,
    user_pinned: bool,
    private_output: bool,
    system_player_only: bool,
    local_stops: u64,
    /// Whose voice, when it isn't the picked one: every AI can have its own. After a server didn't take it, the one it took.
    voice: RefCell<Option<String>>,
    volume: f64,
    speed: Option<f64>,
    /// Whether macOS turns other programs down right now, because the microphone is open through its echo filter. Our voices come from one.
    while_listening: bool,
    /// Only makes the sound.
    silently: bool,
    /// How often everybody had been stopped when it was asked for.
    stops: u64,
}

impl Line<'_> {
    fn takes(&self) -> Duration {
        Duration::from_millis(TtsEchoTracker::estimate_duration_ms(self.text, self.speed))
    }
}

pub(super) fn text(of: &Value, key: &str) -> Option<String> {
    of[key].as_str().map(str::trim).filter(|s| !s.is_empty()).map(String::from)
}

fn rows(all: &Value) -> impl Iterator<Item = &Value> {
    all["engines"].as_array().into_iter().flatten().filter(|row| row["enabled"] != false)
}

fn row_of<'a>(all: &'a Value, id: &str) -> Option<&'a Value> {
    rows(all).find(|row| row["id"] == id)
}

pub(crate) fn fallback_engine(all: &Value) -> &Value {
    let id = if all["default_selection_policy"].is_object() {
        super::shelf::legacy_fallback(all)
    } else {
        super::VoiceRuntime::bundled_speech_id()
    };
    id.and_then(|id| row_of(all, id)).unwrap_or(&Value::Null)
}

pub(super) fn default_engine(all: &Value) -> &Value {
    if let Some(id) = super::shelf::legacy_default(all) {
        return row_of(all, id).unwrap_or_else(|| fallback_engine(all));
    }
    if all["keep_bundled_voice"] == true {
        return fallback_engine(all);
    }
    super::shelf::picks("speak").filter_map(|id| row_of(all, &id)).find(|row| {
        super::shelf::servers("speak").any(|model| &model == *row)
            && super::shelf::serves(row)
    }).unwrap_or_else(|| fallback_engine(all))
}

fn usual(all: &Value, settings: &Value) -> Option<String> {
    let named_voice = text(settings, "tts_voice").is_some() || text(settings, "tts_tone").is_some();
    let row = if named_voice && !all["default_selection_policy"].is_object() {
        fallback_engine(all)
    } else {
        default_engine(all)
    };
    text(row, "id")
}

fn with_shelf(mut all: Value) -> Value {
    if all["default_selection_policy"].is_object() || all["discover_shelf_servers"] == false { return all; }
    if let Some(engines) = all["engines"].as_array_mut() {
        for row in super::shelf::servers("speak") {
            if !engines.iter().any(|engine| engine["id"] == row["id"]) {
                engines.push(row);
            }
        }
    }
    all
}

pub(super) struct Target {
    pub id: String,
    pub server: String,
    pub model: Option<String>,
    pub voice: Option<String>,
    pub tone: Option<String>,
}

/// Active speaking engine and whether the configured pick resolved directly.
pub(super) fn target_of(all: &Value, settings: &Value) -> (Option<Target>, bool) {
    let find = |id: Option<String>| Engine::of(row_of(all, &id?)?, settings);
    let pick = text(settings, "tts_engine_id");
    let picked = find(pick.clone().or_else(|| usual(all, settings)));
    let resolved_pick = pick.is_none() || picked.is_some();
    let other = Engine::of(fallback_engine(all), &Value::Null);
    let active = picked.or(other).map(|e| Target {
        id: e.id,
        server: e.server,
        model: e.model,
        voice: e.voice,
        tone: e.tone,
    });
    (active, resolved_pick)
}

/// How fast the person wants it: 1 is the voice's own speed.
pub fn speed(settings: &Value) -> f64 {
    settings["speech_rate"].as_f64().or(settings["tts_rate"].as_f64()).unwrap_or(1.0)
}

/// Per-actor speaking speed override (`speech_rate_by_actor[actor]`), falling back to global `speed(settings)`.
pub fn speed_for_actor(settings: &Value, actor: Option<&str>) -> f64 {
    if let Some(aid) = actor.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(r) = settings
            .get("speech_rate_by_actor")
            .and_then(|m| m.get(aid))
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite() && *v > 0.0)
        {
            return r;
        }
    }
    speed(settings)
}

/// Puts the person's own servers beside the engines xdive knows. They never stand in for one of those.
pub fn with_own(mut all: Value, own: &Value) -> Value {
    let rows: Vec<Value> = own["tts_engines"].as_array().into_iter().flatten().filter_map(|row| own_row(row.as_object()?, &all)).collect();
    if let Some(engines) = all["engines"].as_array_mut() {
        for row in rows {
            if engines.iter().all(|engine| engine["id"] != row["id"]) {
                engines.push(row);
            }
        }
    }
    with_shelf(all)
}

/// The row of a person's own server, with what most servers of that kind take for what it doesn't say.
fn own_row(row: &Map<String, Value>, all: &Value) -> Option<Value> {
    let mut whole = all["own_server"].as_object().cloned()?;
    whole.extend(row.iter().filter(|(_, value)| !value.is_null()).map(|(key, value)| (key.clone(), value.clone())));
    whole.insert("is_own".to_string(), json!(true));
    Some(Value::Object(whole))
}

/// Whether an offered voice is the one that was asked for, by its whole id or by the end of it: `af_heart` is `record:voice:kokoro-af_heart`.
fn is_voice(offered: &str, asked: &str) -> bool {
    let (offered, asked) = (offered.to_ascii_lowercase(), asked.trim().to_ascii_lowercase());
    !asked.is_empty() && offered.strip_suffix(&asked).is_some_and(|before| before.is_empty() || before.ends_with(['-', ':']))
}

/// The voice of these that is meant by `name`.
pub(crate) fn named(name: &str, offered: &[Value]) -> Option<String> {
    let ids = || offered.iter().filter_map(|row| row["id"].as_str());
    let found = ids().find(|id| !id.is_empty() && id.eq_ignore_ascii_case(name.trim())).or_else(|| ids().find(|id| is_voice(id, name)));
    found.map(String::from)
}

/// The first of the wanted voices that is among these, else the usual one of these.
pub(crate) fn best(wanted: &[Option<&str>], offered: &[Value]) -> Option<String> {
    let usual = || text(offered.iter().find(|row| row["default"] == true).or(offered.first())?, "id");
    wanted.iter().flatten().find_map(|name| named(name, offered)).or_else(usual)
}

/// What kind of sound file it is, by its first bytes.
fn kind_of(sound: &[u8]) -> Option<&'static str> {
    match sound {
        [b'R', b'I', b'F', b'F', ..] => Some("wav"),
        [b'f', b'L', b'a', b'C', ..] => Some("flac"),
        [b'I', b'D', b'3', ..] | [0xff, 0xe0..=0xff, ..] => Some("mp3"),
        _ => None,
    }
}

fn speech_address(url: &str) -> Result<String, String> {
    let address = own_server_address(url)?;
    if !address.starts_with("http://") && !(address.starts_with("https://") && your_server_elsewhere(&address).is_some()) {
        return Err("Choose a speech server on this Mac.".into());
    }
    Ok(address)
}

/// A local address used to be picked directly. Keep it as one server, even when an earlier save stopped halfway.
pub(super) fn bring_earlier_pick(config: &std::path::Path, built_in: Value) -> Result<(), String> {
    let _servers = super::CUSTOM_ENGINES_WRITE.lock().unwrap_or_else(|e| e.into_inner());
    let _config = super::fast_reply::CONFIG_WRITE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let current = super::settings_for_write(config)?;
    let Some(url) = current.get("tts_url").and_then(Value::as_str) else { return Ok(()) };
    let Ok(address) = speech_address(url) else { return Ok(()) };
    if your_server_elsewhere(&address).is_some() { return Ok(()); }
    let path = super::custom_voice_engines_path_for(config);
    let mut own = Value::Object(super::settings_for_write(&path)?);
    let all = with_own(built_in, &own);
    let matches = |row: &&Value| row["default_base_url"] == address;
    let named = current.get("tts_engine_id").and_then(Value::as_str).and_then(|id| row_of(&all, id));
    let known = named.filter(matches).or_else(|| rows(&all).find(matches));
    let id = if let Some(row) = known {
        super::thinks_with::keep_originals(&[config])?;
        row["id"].clone()
    } else {
        let Some(engines) = all["engines"].as_array() else { return Ok(()) };
        let id = (1..).map(|n| format!("own-speech-{n}")).find(|id| engines.iter().all(|row| row["id"] != *id)).unwrap();
        let servers = own.as_object_mut().unwrap().entry("tts_engines").or_insert_with(|| json!([]));
        let Some(servers) = servers.as_array_mut() else { return Ok(()) };
        servers.push(json!({ "id": id, "label": address, "default_base_url": address }));
        super::thinks_with::keep_originals(&[config, &path])?;
        super::save_overlay(&path, &own)?;
        json!(id)
    };
    let patch = Map::from_iter([("tts_url".to_string(), Value::Null), ("tts_engine_id".to_string(), id)]);
    super::fast_reply::save_coordinator_config(config, current, &patch)?;
    Ok(())
}

impl Engine {
    /// With the voice and the tone of `settings`, or its usual ones. None for a row that names no way to speak.
    fn of(row: &Value, settings: &Value) -> Option<Self> {
        if row["id"] == super::RETIRED_TTS || row["protocol"] == "native_macos_say" {
            return None;
        }
        let server = speech_address(&text(row, "default_base_url")?).ok()?;
        let id = text(row, "id")?;
        // Only who has more than one tone knows the word.
        let has_tones = row["tones"].as_array().is_some_and(|tones| tones.len() > 1);
        Some(Self {
            name: text(row, "label").unwrap_or_else(|| id.clone()),
            company: your_server_elsewhere(&server),
            model: text(row, "model"),
            voice: text(settings, "tts_voice").or(text(row, "default_voice")),
            tone: text(settings, "tts_tone").or(text(row, "default_tone")).filter(|_| has_tones),
            is_own: row["is_own"] == true,
            server,
            id,
        })
    }

    fn is_there(&self) -> bool {
        is_there(&self.server)
    }

    /// The voices it has now, each `{id, label, default}`, with `sex` and `language` where they are known. Empty when it doesn't say.
    fn voices(&self) -> Vec<Value> {
        let server = &self.server;
        let most = Duration::from_secs(1);
        for path in ["/audio/voices", "/voices"] {
            let said: Value = match request(&format!("{server}{path}"), "GET", None, &[], most) {
                Ok((200..=299, said)) => serde_json::from_slice(&said).unwrap_or_default(),
                Ok(_) => continue,
                Err(_) => break,
            };
            let row = |voice: &Value| {
                let id = voice.as_str().map(String::from).or(text(voice, "id"))?;
                let label = text(voice, "name").or(text(voice, "label")).unwrap_or_else(|| id.clone());
                let mut row = json!({ "id": id, "label": label, "default": voice["default"] == true });
                for (trait_of_it, said) in [("sex", traits::sex(voice).map(String::from)), ("language", traits::language(voice))] {
                    if let Some(said) = said {
                        row[trait_of_it] = json!(said);
                    }
                }
                Some(row)
            };
            let voices: Vec<Value> = said["voices"].as_array().into_iter().flatten().filter_map(row).collect();
            if !voices.is_empty() {
                return voices;
            }
        }
        Vec::new()
    }

    /// Asks its server for the line. When it doesn't know the voice, once more with one that it has.
    fn ask(&self, server: &str, path: &str, line: &Line, most: Duration) -> Result<(u16, Vec<u8>), NoLine> {
        let mut voice = line.voice.borrow().clone().or(self.voice.clone());
        for is_first in [true, false] {
            let mut what = json!({ "input": line.text });
            for (key, value) in [("model", &self.model), ("voice", &voice), ("tone", &self.tone)] {
                if let Some(value) = value {
                    what[key] = json!(value);
                }
            }
            if let Some(speed) = line.speed {
                what["speed"] = json!(speed);
            }
            if path == "/audio/say" {
                what["volume"] = json!(line.volume);
                if line.while_listening && !self.is_own {
                    what["while_listening"] = json!(true);
                }
                if let Some(uid) = line.target_uid {
                    what["target_uid"] = json!(uid);
                    what["user_pinned"] = json!(line.user_pinned);
                    if line.private_output { what["private_output"] = json!(true); }
                }
            } else if path == "/audio/speech" {
                what["response_format"] = json!("wav");
            }
            // A voice lookup or a reconnect may also have waited behind a new pin.
            if path == "/audio/say" && !(line.is_wanted)() {
                return Err(NoLine { status: 0, trouble: Trouble::Unwanted, why: SUPERSEDED.into() });
            }
            if path == "/audio/say" && !(line.route_valid)() {
                return Err(NoLine { status: 0, trouble: Trouble::RouteChanged, why: "Output changed".into() });
            }
            let answer = request(&format!("{server}{path}"), "POST", Some(("application/json", what.to_string().as_bytes())), &[], most);
            let why = match answer {
                Ok(answer @ (200..=299, _)) => return Ok(answer),
                // A playback failure can include real frame counts. Never replay it as a voice failure.
                Ok((status, body)) if path == "/audio/say" && serde_json::from_slice::<Value>(&body).is_ok_and(|v|
                    matches!(v["error_code"].as_str(), Some("target_unavailable" | "sticky_pin_conflict"))
                        || v["partial"] == true || v["rendered_frames"].is_number()
                        || v["stopped"] == true || v["stopped_early"] == true || !v["interrupted_by"].is_null()) =>
                    return Ok((status, body)),
                Ok((status, said)) => {
                    let is_about_voice = matches!(status, 400 | 422) || (status == 404 && path == "/audio/speech");
                    if let (true, true, Some(refused)) = (is_first, is_about_voice, &voice) {
                        let mut offered = self.voices();
                        offered.retain(|other| other["id"] != refused.as_str());
                        voice = best(&[Some(refused), self.voice.as_deref()], &offered).or(self.voice.clone()).filter(|other| other != refused);
                        line.voice.replace(voice.clone());
                        continue;
                    }
                    let said = String::from_utf8_lossy(&said).split_whitespace().collect::<Vec<_>>().join(" ");
                    let trouble = match status {
                        401 | 403 => Trouble::WantsKey,
                        // A generic server error leaves playback progress unknown.
                        500..=599 if path == "/audio/say" && status != 501 => Trouble::MaybeHeard,
                        _ => Trouble::NoSound,
                    };
                    NoLine { status, trouble, why: said.chars().take(200).collect() }
                }
                Err(NoAnswer::NotThere(why)) => NoLine { status: 0, trouble: Trouble::NotThere, why },
                Err(NoAnswer::TooSlow) => NoLine { status: 0, trouble: Trouble::TimedOut, why: format!("nothing within {} s", most.as_secs()) },
                Err(NoAnswer::Broke(why)) => NoLine {
                    status: 0,
                    trouble: if path == "/audio/say" { Trouble::MaybeHeard } else { Trouble::NoSound },
                    why,
                },
            };
            return Err(why);
        }
        Err(NoLine { status: 0, trouble: Trouble::NoSound, why: "it knows none of its own voices".to_string() })
    }

    /// What makes this sound another one than all the others. Its usual voice is the same one whether somebody names it or not.
    fn sound_of(&self, line: &Line) -> String {
        format!("{self:?} {:?} {:?} {}", line.voice.borrow().as_deref().or(self.voice.as_deref()), line.speed, line.text)
    }
}

/// Why a server didn't take a line: what it answered, and what that means.
struct NoLine {
    status: u16,
    trouble: Trouble,
    why: String,
}

/// What goes on out loud now. Everybody who speaks shares it.
#[derive(Debug, Default)]
pub struct Now {
    /// Held while this Mac plays a line itself: one after the other.
    playing: Mutex<()>,
    /// When the last line is over of a server that answers before it is.
    over: Mutex<Option<Instant>>,
    /// Counts up with every stop. What was asked for before one isn't said any more.
    stops: AtomicU64,
    local_stops: AtomicU64,
    /// What the person heard or read last about a voice that can't speak.
    told: Mutex<Option<String>>,
    /// The servers on this Mac that have answered since they were last found away.
    were_there: Mutex<HashSet<String>>,
    #[cfg(test)]
    pub(super) mock_servers: std::sync::OnceLock<Vec<String>>,
    /// What they turned out not to know since then.
    unknown: Mutex<HashSet<(String, &'static str)>>,
    /// The sounds of lines that come next, where this Mac plays them. Whoever makes one holds it until it is there.
    made: Mutex<VecDeque<(String, Sound)>>,
    legacy_devices: Mutex<std::collections::HashMap<String, Instant>>,
}

type Sound = Arc<Mutex<Option<Vec<u8>>>>;

fn locked<T>(it: &Mutex<T>) -> MutexGuard<'_, T> {
    it.lock().unwrap_or_else(|e| e.into_inner())
}

/// How it went.
#[derive(Debug, Default)]
pub struct Spoken {
    pub audio: AudioDeliveryDetail,
    pub ok: bool,
    pub ms: f64,
    pub bytes: usize,
    /// The voice that said it, or that was meant to.
    pub voice: Option<String>,
    /// Why nobody said it, in plain words.
    pub why: Option<String>,
    /// Playback may have begun before the answer broke off or timed out.
    pub is_unsure: bool,
    /// A surface dispatch and its visual transcript have the same audience.
    pub(crate) desk_audience: crate::output_router::DeskAudience,
    /// What the person has to be shown now, because nobody can say it to them.
    news: Option<(String, Arc<Now>)>,
}

pub(crate) const SUPERSEDED: &str = "Superseded by a newer turn from the person.";

impl Spoken {
    pub(crate) fn unwanted() -> Self {
        Self {
            why: Some("They said something new before it was its turn".into()),
            ..Self::from_audio(AudioDeliveryDetail {
                error_code: Some("stale_turn".into()),
                error: Some(SUPERSEDED.into()),
                audible: Some(false),
                ..Default::default()
            })
        }
    }

    pub(crate) fn was_withheld(&self) -> bool {
        self.audio.error_code.as_deref() == Some("stale_turn")
    }

    pub(crate) fn has_news(&self) -> bool {
        self.news.is_some()
    }

    pub(crate) fn from_audio(audio: AudioDeliveryDetail) -> Self {
        Self {
            ok: audio.ok, bytes: audio.bytes, ms: audio.latency_ms,
            why: audio.error.clone().or_else(|| audio.error_code.clone()),
            is_unsure: audio.status_code == Some(504), audio, ..Self::default()
        }
    }

    /// Shows the person on their screen that nobody can speak, once. Without an app nobody saw it, so it doesn't count.
    pub fn shown(self, app: &ComputerRpcHub) -> Self {
        if let Some((news, now)) = &self.news {
            if app.has_active_session() {
                app.tell_app("error", json!({ "code": "voice", "message": news }));
            } else {
                *locked(&now.told) = None;
            }
        }
        self
    }
}

/// Everybody who can say a line now: the picked one, and who speaks when that one can't.
pub struct Speaker {
    engines: Vec<Engine>,
    /// Why the first of them isn't the picked one.
    gone: Option<String>,
    speed: Option<f64>,
    language: Option<String>,
    is_muted: bool,
    echo: Arc<TtsEchoTracker>,
    now: Arc<Now>,
    play: PathBuf,
    /// How long a server on this Mac may take for a line, besides saying it.
    patience: Duration,
}

impl Speaker {
    pub fn of(all: &Value, settings: &Value, echo: Arc<TtsEchoTracker>, now: Arc<Now>) -> Self {
        let find = |id: Option<String>, settings: &Value| Engine::of(row_of(all, &id?)?, settings);
        let id = text(settings, "tts_engine_id");
        let is_picked = id.is_some();
        let picked = find(id.or_else(|| usual(all, settings)), settings);
        let gone = (is_picked && picked.is_none()).then(|| "The voice you picked isn't there any more".to_string());
        let other = Engine::of(fallback_engine(all), &Value::Null);
        let other = other.filter(|other| picked.as_ref().is_none_or(|picked| picked.id != other.id));
        Self {
            engines: picked.into_iter().chain(other).collect(),
            gone,
            speed: Some(speed(settings)).filter(|speed| *speed > 0.25 && *speed <= 3.0 && (*speed - 1.0).abs() > 1e-6),
            language: text(settings, "tts_language").or(traits::language_of_the_person().map(String::from)),
            is_muted: std::env::var("XDIVE_VOICE_MUTE_LOCAL_TTS").as_deref() == Ok("1"),
            echo,
            now,
            play: PathBuf::from(PLAY),
            patience: Duration::from_secs(30),
        }
    }

    /// Exercise the playback protocol only against explicit test doubles. Never
    /// launch the system player or send a playback request to a fallback engine.
    #[cfg(test)]
    pub(super) fn with_mock_playback(mut self) -> Self {
        if let Some(servers) = self.now.mock_servers.get() {
            self.engines.retain(|engine| servers.contains(&engine.server));
            self.play = PathBuf::from("/nowhere/play");
            self.is_muted = false;
        }
        self
    }

    /// Override speaking speed for this line (e.g. per-actor `speech_rate_by_actor`).
    pub fn with_speed(mut self, rate: f64) -> Self {
        self.speed = Some(rate).filter(|s| s.is_finite() && *s > 0.25 && *s <= 3.0 && (*s - 1.0).abs() > 1e-6);
        self
    }

    /// Names are learned on this Mac, without playback, from an engine that is on it.
    fn on_this_mac(&self) -> Option<&Engine> {
        self.engines.iter().find(|engine| engine.company.is_none())
    }

    pub(super) fn engine_on_this_mac(&self) -> Option<&str> {
        self.on_this_mac().map(|engine| engine.id.as_str())
    }

    pub(super) fn says_into_memory(&self, text: &str, voice: Option<&str>) -> Option<Vec<u8>> {
        let engine = self.on_this_mac()?;
        let line = Line { text, voice: RefCell::new(voice.map(String::from)), volume: 1.0, speed: None, while_listening: false, silently: true, stops: 0, route_valid: &|| true, is_wanted: &|| true, target_uid: None, user_pinned: false, private_output: false, system_player_only: false, local_stops: 0 };
        engine.ask(&engine.server, "/audio/speech", &line, Duration::from_secs(20)).ok().map(|(_, bytes)| bytes)
    }

    pub fn local_audio_devices(&self) -> Option<Value> {
        self.devices_of(self.engines.first()?)
    }

    /// Whether this voice can list the outputs of this Mac at all. One that can may still not answer for a moment.
    pub(crate) fn can_list_outputs(&self) -> bool {
        self.engines.first().is_some_and(|engine| engine.company.is_none()
            && !locked(&self.now.legacy_devices).contains_key(&format!("{}/audio/devices", engine.server)))
    }

    /// Each local engine must independently confirm that it knows an output UID.
    fn devices_of(&self, engine: &Engine) -> Option<Value> {
        if engine.company.is_some() { return None; }
        let url = format!("{}/audio/devices", engine.server);
        {
            let mut legacy = locked(&self.now.legacy_devices);
            legacy.retain(|_, at| at.elapsed() < Duration::from_secs(60));
            if legacy.contains_key(&url) { return None; }
        }
        let (status, body) = request(&url, "GET", None, &[], Duration::from_millis(500)).ok()?;
        if status == 404 { locked(&self.now.legacy_devices).insert(url, Instant::now()); }
        if !(200..300).contains(&status) { return None; }
        let inventory: Value = serde_json::from_slice(&body).ok()?;
        (inventory.get("devices").is_some() || inventory.is_array()).then_some(inventory)
    }

    /// Makes the sound of a line that comes next, so nobody waits for it when it is its turn. As long as it isn't `sure` that it will be said,
    /// nobody is asked who takes money for it.
    pub fn makes_ready(&self, words: &str, whose: &dyn Fn(&str, Option<&str>) -> Option<String>, sure: bool) {
        let words = words.trim();
        let Some(engine) = self.engines.first().filter(|engine| !words.is_empty() && !self.is_muted && (sure || engine.company.is_none())) else { return };
        let voice = RefCell::new(whose(&engine.id, engine.voice.as_deref()));
        let line = Line { text: words, voice, volume: 1.0, speed: self.speed, while_listening: false, silently: true, stops: 0,
            route_valid: &|| true, is_wanted: &|| true, target_uid: None, user_pinned: false, private_output: false,
            system_player_only: false, local_stops: 0 };
        if engine.company.is_none() && self.knows(engine, "/audio/say") {
            // Who says its lines itself makes them ready itself, if it knows how.
            if self.knows(engine, "/audio/ready") { let _ = self.ask_for(engine, "/audio/ready", &line, Duration::from_secs(2)); }
            return;
        }
        let sound = Sound::default();
        let mut its = locked(&sound);
        {
            let (mut made, this) = (locked(&self.now.made), engine.sound_of(&line));
            if made.iter().any(|(other, _)| *other == this) { return; }
            made.push_back((this, Arc::clone(&sound)));
            if made.len() > MADE_AT_MOST { made.pop_front(); }
        }
        *its = engine.ask(&engine.server, "/audio/speech", &line, Duration::from_secs(20))
            .ok().map(|(_, bytes)| bytes);
    }

    /// The sound of this line, if somebody made it ready. Whoever comes while it is being made waits for it.
    fn made(&self, engine: &Engine, line: &Line) -> Option<Vec<u8>> {
        let this = engine.sound_of(line);
        let sound = {
            let mut made = locked(&self.now.made);
            let at = made.iter().position(|(other, _)| *other == this)?;
            made.remove(at)?.1
        };
        let its = locked(&sound).take();
        its
    }

    fn knows(&self, engine: &Engine, path: &'static str) -> bool {
        !locked(&self.now.unknown).contains(&(engine.server.clone(), path))
    }

    /// Asks for something not every server knows, and keeps it when this one doesn't.
    fn ask_for(&self, engine: &Engine, path: &'static str, line: &Line, most: Duration) -> Option<Result<(u16, Vec<u8>), NoLine>> {
        match engine.ask(&engine.server, path, line, most) {
            Err(NoLine { status: 404 | 405 | 501, .. }) if line.target_uid.is_none() => {
                locked(&self.now.unknown).insert((engine.server.clone(), path));
                None
            }
            answer => Some(answer),
        }
    }

    #[cfg(test)]
    pub fn say(&self, words: &str, voice: Option<&str>, volume: f64, silently: bool) -> Spoken {
        self.say_as(words, &|_, usual| voice.map(str::trim).filter(|voice| !voice.is_empty()).or(usual).map(String::from), &|_, _| (), volume, silently, &|| true)
    }

    /// Says it, and comes back when it is over. `whose`: the voice for an engine, by its id and its usual voice, because each has
    /// voices of its own. `heard` is told which engine said it out loud with which voice, before the next one speaks. No words: with one
    /// that nobody knows the name of. `silently`: only makes the sound. `is_wanted` is asked when it is its turn.
    pub fn say_as(&self, words: &str, whose: &dyn Fn(&str, Option<&str>) -> Option<String>, heard: &dyn Fn(&str, &str), volume: f64, silently: bool, is_wanted: &dyn Fn() -> bool) -> Spoken {
        self.say_as_on(words, whose, heard, volume, silently, None, self.stop_count(), &|_| true, is_wanted)
    }

    pub(crate) fn stop_count(&self) -> u64 {
        self.now.stops.load(Ordering::Acquire)
    }

    /// One stop counter covers discovery, waiting for a turn and safe recovery.
    pub(crate) fn say_as_on(&self, words: &str, whose: &dyn Fn(&str, Option<&str>) -> Option<String>,
        heard: &dyn Fn(&str, &str), volume: f64, silently: bool, target: Option<OutputTarget<'_>>,
        stops: u64, route_valid: &dyn Fn(bool) -> bool, is_wanted: &dyn Fn() -> bool) -> Spoken {
        let (began, words) = (Instant::now(), words.trim());
        if target.is_some_and(|target| target.uid.trim().is_empty()) {
            return Spoken::from_audio(AudioDeliveryDetail::failed("The selected output has no device UID"));
        }
        let user_pinned = target.is_some_and(|t| t.user_pinned);
        let silently = silently || self.is_muted;
        let went = |mut audio: AudioDeliveryDetail| {
            audio.latency_ms = began.elapsed().as_secs_f64() * 1000.0;
            if audio.backend != "afplay" {
                audio.target_uid = audio.target_uid.or_else(|| target.map(|t| t.uid.to_owned()));
            }
            audio.user_pinned = user_pinned;
            Spoken::from_audio(audio)
        };
        let stopped = || went(AudioDeliveryDetail {
            ok: true, stopped_early: true, interrupted_by: Some("user_stop".into()), audible: Some(false),
            confirmed_zero_frames: true, ..Default::default()
        });
        if words.is_empty() {
            return went(AudioDeliveryDetail::failed("No words to speak"));
        }
        // One voice at a time, and nobody talks over a person. Whoever is stopped while they wait says nothing.
        let turn = (!silently).then(|| self.echo.playback_turn());
        let waited = turn.as_ref().is_some_and(|(_, waited)| *waited);
        let route_changed = || went(AudioDeliveryDetail {
            error_code: Some("route_changed".into()),
            ..AudioDeliveryDetail::failed("The selected output changed before playback")
        });
        if self.stop_count() != stops { return stopped(); }
        let local_stops = self.now.local_stops.load(Ordering::Acquire);
        if !is_wanted() { return Spoken::unwanted(); }
        if !silently && !route_valid(waited) {
            return if self.stop_count() != stops { stopped() } else { route_changed() };
        }
        // The one that stands in may be gone too. Then nobody heard why, and what they knew before counts.
        let before = locked(&self.now.told).clone();
        let (mut why, mut is_unsure, mut meant) = (self.gone.clone(), false, None);
        for (index, engine) in self.engines.iter().enumerate() {
            let mut target_uid = target.map(|t| t.uid);
            let mut system_player_only = false;
            if let Some(target) = target.filter(|_| index > 0) {
                let devices = self.devices_of(engine);
                if let Some(inventory) = devices.as_ref() {
                    if inventory["target_uid"].as_str().is_some_and(|uid| uid != target.uid) { continue; }
                }
                let knows_target = devices.as_ref().is_some_and(|inventory| {
                    inventory["devices"].as_array().or_else(|| inventory.as_array())
                        .is_some_and(|rows| rows.iter().any(|row| {
                            row["device_uid"].as_str().or_else(|| row["uid"].as_str()) == Some(target.uid)
                        }))
                });
                if !knows_target {
                    if !target.allow_default_fallback { continue; }
                    target_uid = None;
                    system_player_only = true;
                }
            }
            let validate = || route_valid(system_player_only);
            let voice = whose(&engine.id, engine.voice.as_deref());
            let first = why.as_ref().map(|why| format!("{why}, so you hear another voice.")).filter(|news| !silently && self.is_news(news));
            let text = first.map_or_else(|| words.to_string(), |news| format!("{news} {words}"));
            let line = Line { text: &text, voice: RefCell::new(voice), volume, speed: self.speed, while_listening: self.echo.macos_turns_us_down(), silently, stops, route_valid: &validate, is_wanted, target_uid, user_pinned, private_output: target.is_some_and(|t| t.private_output), system_player_only, local_stops };
            let said = self.ask_until_back(engine, &line);
            let voice = line.voice.take();
            match said {
                Ok(audio) => {
                    if audio.safe_synthesis_failure() {
                        let trouble = if matches!(audio.status_code, Some(401 | 403)) { Trouble::WantsKey } else { Trouble::NoSound };
                        why.get_or_insert_with(|| trouble.words(engine));
                        meant = meant.or(voice);
                        continue;
                    }
                    if !silently && (audio.legacy_server || audio.backend == "afplay"
                        || (audio.rendered_frames > 0 && audio.audible == Some(true))) {
                        heard(&engine.id, voice.as_deref().unwrap_or_default());
                    }
                    if why.is_none() && !silently {
                        *locked(&self.now.told) = None;
                    }
                    return Spoken { voice, ..went(audio) };
                }
                Err(Trouble::Stopped) => return stopped(),
                Err(Trouble::Unwanted) => return Spoken::unwanted(),
                Err(Trouble::RouteChanged) => return route_changed(),
                Err(trouble) => {
                    why = why.or_else(|| Some(trouble.words(engine)));
                    meant = meant.or(voice);
                    is_unsure = matches!(trouble, Trouble::MaybeHeard | Trouble::TimedOut);
                    if is_unsure {
                        break;
                    }
                }
            }
        }
        let why = why.unwrap_or_else(|| "Nobody can speak on this Mac".to_string());
        let so = if is_unsure { "you may not have heard everything" } else { "I can't say it out loud" };
        let news = format!("{why}, so {so}. You can change that in Settings > Voice.");
        let is_news = !silently && self.is_news(&news) && before.as_deref() != Some(news.as_str());
        Spoken { news: is_news.then(|| (news, Arc::clone(&self.now))), voice: meant, is_unsure, ..went(AudioDeliveryDetail::failed(&why)) }
    }

    /// Whether the person doesn't know it yet. From now on they do.
    fn is_news(&self, words: &str) -> bool {
        locked(&self.now.told).replace(words.to_string()).as_deref() != Some(words)
    }

    fn is_stopped(&self, line: &Line) -> bool {
        self.stop_count() != line.stops
    }

    fn local_interruption(&self, line: &Line) -> Option<&'static str> {
        if self.is_stopped(line) { Some("user_stop") }
        else if self.now.local_stops.load(Ordering::Acquire) != line.local_stops { Some("device_handoff") }
        else { None }
    }

    /// A server on this Mac that has answered before starts again now and then, for a new version of itself, and takes a while to load.
    /// What is said then is heard a little later, and not never.
    fn ask_until_back(&self, engine: &Engine, line: &Line) -> Result<AudioDeliveryDetail, Trouble> {
        let until = Instant::now() + BACK_WITHIN;
        loop {
            let said = self.ask(engine, line);
            if engine.company.is_some() || line.silently { return said; }
            let server = &engine.server;
            if !matches!(said, Err(Trouble::NotThere)) {
                locked(&self.now.were_there).insert(server.clone());
                return said;
            }
            // It may come back as another one, which knows more.
            locked(&self.now.unknown).retain(|(other, _)| other != server);
            if !locked(&self.now.were_there).contains(server) {
                return said;
            }
            while !engine.is_there() {
                if self.is_stopped(line) {
                    return Err(Trouble::Stopped);
                }
                if !(line.is_wanted)() {
                    return Err(Trouble::Unwanted);
                }
                if self.local_interruption(line).is_some() {
                    return Err(Trouble::RouteChanged);
                }
                if Instant::now() >= until {
                    locked(&self.now.were_there).remove(server);
                    return said;
                }
                std::thread::sleep(Duration::from_millis(250));
            }
        }
    }

    fn ask(&self, engine: &Engine, line: &Line) -> Result<AudioDeliveryDetail, Trouble> {
        if self.is_stopped(line) { return Err(Trouble::Stopped); }
        if !line.silently && self.local_interruption(line).is_some() {
            return Err(Trouble::RouteChanged);
        }
        let server = &engine.server;
        let went_wrong = |it: NoLine| {
            eprintln!("[voice] {} didn't say a line: {:?}, HTTP {} {}", engine.id, it.trouble, it.status, it.why);
            if self.is_stopped(line) { Trouble::Stopped } else { it.trouble }
        };
        // A server on this Mac may say it itself, as ours do, and answers when it is over. The others only make the sound.
        if engine.company.is_none() && !line.silently && !line.system_player_only && self.knows(engine, "/audio/say") {
            let _speaking = self.speaking(engine, line);
            let most = self.patience + 2 * line.takes();
            if let Some(answer) = self.ask_for(engine, "/audio/say", line, most) {
                let (status, bytes) = answer.map_err(went_wrong)?;
                let body: Value = serde_json::from_slice(&bytes).unwrap_or_default();
                if let Some(voice) = text(&body, "voice") { line.voice.replace(Some(voice)); }
                let mut audio = AudioDeliveryDetail::from_response(&body, line.target_uid, line.user_pinned);
                audio.bytes = bytes.len();
                audio.status_code = Some(status);
                if !(200..300).contains(&status) {
                    audio.ok = false;
                    audio.error.get_or_insert_with(|| format!("HTTP {status}"));
                }
                let left = body["duration_ms"].as_f64().filter(|_| audio.ok && !audio.stopped_early);
                let interrupted = self.hear_out(Duration::from_millis(left.unwrap_or(0.0) as u64).min(most), line)
                    .or_else(|| audio.stopped_early.then(|| self.local_interruption(line)).flatten());
                if let Some(reason) = interrupted {
                    audio.stopped_early = true;
                    audio.interrupted_by = Some(reason.into());
                    audio.audible = Some(false);
                }
                audio.legacy_server = status == 200 && audio.ok && !audio.stopped_early && audio.interrupted_by.is_none()
                    && !audio.partial && (body.is_object() || bytes == b"ok" || bytes.is_empty())
                    && body["rendered_frames"].is_null() && body["expected_frames"].is_null()
                    && body["audible"].is_null() && body["output_route"].is_null()
                    && !matches!(audio.backend.as_str(), "mute" | "stream" | "coreaudio");
                return Ok(audio);
            }
        }
        // afplay cannot bind a UID. Never let a targeted line escape to the default speaker.
        if line.target_uid.is_some() && !line.silently {
            return Err(Trouble::NoSound);
        }
        let sound = self.made(engine, line).map_or_else(
            || engine.ask(server, "/audio/speech", line, Duration::from_secs(20)).map(|(_, bytes)| bytes),
            Ok,
        ).map_err(|it| match went_wrong(it) {
            Trouble::MaybeHeard | Trouble::TimedOut => Trouble::NoSound,
            trouble => trouble,
        })?;
        let kind = kind_of(&sound).ok_or(Trouble::NoSound)?;
        if line.silently {
            return Ok(AudioDeliveryDetail { ok: true, bytes: sound.len(), backend: if self.is_muted { "mute" } else { "synthesis" }.into(), ..Default::default() });
        }
        static LINES: AtomicU64 = AtomicU64::new(0);
        let file = std::env::temp_dir().join(format!("xdive-line-{}-{}.{kind}", std::process::id(), LINES.fetch_add(1, Ordering::Relaxed)));
        let mut play = Command::new(&self.play);
        play.arg("-v").arg(format!("{:.2}", line.volume)).arg(&file);
        let heard = std::fs::write(&file, &sound).map_err(|_| Trouble::NoSound).and_then(|()| self.run(play, engine, line));
        let _ = std::fs::remove_file(&file);
        heard.map(|reason| AudioDeliveryDetail {
            // A requested stop succeeded, but is never evidence that the line was heard.
            ok: reason.is_none() || reason == Some("user_stop"), bytes: sound.len(), backend: "afplay".into(),
            audible: reason.map(|_| false), stopped_early: reason.is_some(), interrupted_by: reason.map(str::to_owned),
            ..Default::default()
        })
    }

    /// A child that started and then failed may already have produced sound.
    fn run(&self, mut program: Command, engine: &Engine, line: &Line) -> Result<Option<&'static str>, Trouble> {
        let _one = locked(&self.now.playing);
        if self.is_stopped(line) {
            return Err(Trouble::Stopped);
        }
        if !(line.is_wanted)() { return Err(Trouble::Unwanted); }
        if !(line.route_valid)() || self.local_interruption(line) == Some("device_handoff") {
            return Err(Trouble::RouteChanged);
        }
        if self.is_stopped(line) { return Err(Trouble::Stopped); }
        let _speaking = self.speaking(engine, line);
        let mut child = program.env_clear().stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().map_err(|_| Trouble::NoSound)?;
        loop {
            match child.try_wait() {
                Ok(Some(ended)) => return if ended.success() { Ok(None) } else { Err(Trouble::MaybeHeard) },
                Ok(None) => {
                    if let Some(reason) = self.local_interruption(line) {
                        let _ = child.kill();
                        let _ = child.wait();
                        return Ok(Some(reason));
                    }
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(_) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(Trouble::MaybeHeard);
                }
            }
        }
    }

    /// Waits until a line is over that goes on after the server's answer. Its server says them one after the other.
    fn hear_out(&self, left: Duration, line: &Line) -> Option<&'static str> {
        let until = {
            let mut over = locked(&self.now.over);
            let begins = over.unwrap_or_else(Instant::now).max(Instant::now());
            *over.insert(begins + left)
        };
        while Instant::now() < until && !left.is_zero() {
            if let Some(reason) = self.local_interruption(line) { return Some(reason); }
            std::thread::sleep(Duration::from_millis(10));
        }
        self.local_interruption(line)
    }

    /// Until the end of this xdive knows that the voice it hears is its own.
    fn speaking(&self, engine: &Engine, line: &Line) -> Speaking<'_> {
        let voice = line.voice.borrow().clone().or(engine.voice.clone()).unwrap_or_default();
        self.echo.mark_tts_started_in_voice(&voice, line.text, line.takes().as_millis() as u64);
        Speaking(&self.echo)
    }

    /// Nothing is said any more, and what waits isn't said either.
    pub fn stop(&self) {
        self.cancel_pending();
        self.stop_servers();
    }

    pub(super) fn cancel_pending(&self) {
        self.now.stops.fetch_add(1, Ordering::AcqRel);
        *locked(&self.now.over) = None;
        self.echo.mark_tts_stopped();
    }

    pub(super) fn interrupt_local_playback(&self) {
        self.now.local_stops.fetch_add(1, Ordering::AcqRel);
        *locked(&self.now.over) = None;
        #[cfg(not(test))]
        self.stop_servers();
    }

    pub(super) fn stop_servers(&self) {
        self.tell_servers("/audio/stop", json!({ "fade_out_ms": 55 }));
    }

    /// How loud the line is that somebody says now.
    pub fn set_volume(&self, volume: f64) {
        self.tell_servers("/audio/volume", json!({ "volume": volume }));
    }

    fn tell_servers(&self, path: &str, what: Value) {
        for server in self.engines.iter().filter(|engine| engine.company.is_none()).map(|engine| &engine.server) {
            let _ = request(&format!("{server}{path}"), "POST", Some(("application/json", what.to_string().as_bytes())), &[], Duration::from_millis(250));
        }
    }

    /// The one that speaks first.
    pub(crate) fn engine(&self) -> Option<&str> {
        Some(self.engines.first()?.id.as_str())
    }

    /// The voices that can be picked for an AI, as `Engine::voices` says them.
    pub fn voices(&self) -> Vec<Value> {
        self.engines.first().map(Engine::voices).unwrap_or_default()
    }

    pub(crate) fn voices_of(&self, engine: &str) -> Vec<Value> {
        self.engines.iter().find(|one| one.id == engine).map(Engine::voices).unwrap_or_default()
    }

    /// The language the person speaks: the picked one, else the first one of their computer.
    pub(crate) fn language(&self) -> Option<&str> {
        self.language.as_deref()
    }

    /// The voice of every line that names none.
    pub fn voice(&self) -> Option<&str> {
        self.engines.first()?.voice.as_deref()
    }

    /// Who gets every line to read. None: they stay on this Mac.
    pub fn company(&self) -> Option<&str> {
        self.engines.first()?.company.as_deref()
    }

    pub fn name(&self) -> Option<&str> {
        Some(self.engines.first()?.name.as_str())
    }
}

struct Speaking<'a>(&'a TtsEchoTracker);

impl Drop for Speaking<'_> {
    fn drop(&mut self) {
        self.0.mark_tts_stopped();
    }
}

pub(super) fn active_of(all: &Value, offers: &[Value], settings: &Value) -> Map<String, Value> {
    let id = text(settings, "tts_engine_id").or(usual(all, settings));
    let now = offers.iter().find(|offer| offer["id"].as_str() == id.as_deref()).cloned().unwrap_or_default();
    // One that was picked with another engine isn't what is heard now.
    let has: Vec<Value> = now["voice_names"].as_object().into_iter().flatten().map(|(id, _)| json!({ "id": id })).collect();
    let voice = text(settings, "tts_voice").and_then(|voice| if has.is_empty() { Some(voice) } else { named(&voice, &has) });
    let picked = [
        ("tts_engine_id", id),
        ("tts_voice", voice.or(text(&now, "default_voice"))),
        ("tts_tone", text(settings, "tts_tone").or(text(&now, "default_tone"))),
    ];
    picked.into_iter().map(|(key, value)| (key.to_string(), json!(value))).collect()
}

/// Everybody who can be picked, and what is picked now. All are asked at once.
pub fn offered(all: &Value, settings: &Value) -> (Vec<Value>, Map<String, Value>) {
    let engines: Vec<(Value, Engine)> = rows(all).filter_map(|row| Some((row.clone(), Engine::of(row, &Value::Null)?))).collect();
    let offers: Vec<Value> = ask_all(engines, Duration::from_secs(2), |(_, engine)| engine.is_there().then(|| engine.voices()))
        .into_iter()
        .map(|((row, engine), voices)| {
            let voices = voices.flatten();
            let missing = voices.is_none().then(|| nobody_there(engine.company.as_deref()));
            let offered = voices.unwrap_or_default();
            let ids = offered.iter().map(|voice| voice["id"].clone()).collect::<Vec<_>>();
            json!({
                "id": engine.id,
                "label": engine.name,
                "default_base_url": engine.server,
                "company": engine.company,
                "voices": if ids.is_empty() { row["voices"].clone() } else { json!(ids) },
                "voice_names": offered.iter().filter_map(|voice| Some((voice["id"].as_str()?.to_string(), voice["label"].clone()))).collect::<Map<_, _>>(),
                "default_voice": best(&[engine.voice.as_deref()], &offered).or(engine.voice),
                "tones": row["tones"],
                "default_tone": row["default_tone"],
                "reachable": missing.is_none(),
                "missing": missing,
                "is_own": row["is_own"] == true,
            })
        })
        .collect();
    let active = active_of(all, &offers, settings);
    (offers, active)
}

/// Rebuilds the list from the latest servers without asking any server again.
pub(super) fn offered_from_known(all: &Value, previous: &[Value]) -> Vec<Value> {
    rows(all)
        .filter_map(|row| Some((row, Engine::of(row, &Value::Null)?)))
        .map(|(row, engine)| {
            let prev = previous
                .iter()
                .find(|r| r["id"] == engine.id && r["default_base_url"].as_str() == Some(engine.server.as_str()));
            let missing = prev.map(|r| r["missing"].clone()).unwrap_or(Value::Null);
            let voices = prev.map(|r| r["voices"].clone()).unwrap_or_else(|| row["voices"].clone());
            let voice_names = prev.map(|r| r["voice_names"].clone()).unwrap_or_else(|| json!({}));
            let default_voice = prev
                .and_then(|r| {
                    let ids: Vec<Value> = r["voices"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|v| v.as_str().map(|id| json!({ "id": id })))
                        .collect();
                    if ids.is_empty() {
                        None
                    } else {
                        engine
                            .voice
                            .as_deref()
                            .and_then(|v| named(v, &ids))
                            .or_else(|| text(r, "default_voice"))
                    }
                })
                .or(engine.voice);
            json!({
                "id": engine.id,
                "label": engine.name,
                "default_base_url": engine.server,
                "company": engine.company,
                "voices": voices,
                "voice_names": voice_names,
                "default_voice": default_voice,
                "tones": row["tones"],
                "default_tone": row["default_tone"],
                "reachable": missing.is_null(),
                "missing": missing,
                "is_own": row["is_own"] == true,
            })
        })
        .collect()
}

/// Makes a pick ready to be saved, or says why it can't be picked. It has to be there, and to have that voice and that tone.
pub fn check(pick: &mut Map<String, Value>, all: &Value, settings: &Value) -> Result<(), String> {
    let asked = |key: &str| pick.get(key).and_then(Value::as_str).map(String::from);
    let (id, voice, tone) = (asked("tts_engine_id"), asked("tts_voice"), asked("tts_tone"));
    let current_id = text(settings, "tts_engine_id").or_else(|| usual(all, settings));
    if pick.contains_key("tts_engine_id") && id.clone().or_else(|| usual(all, &Value::Null)) != current_id {
        // What was picked for another engine doesn't fit this one.
        for key in ["tts_voice", "tts_tone"] {
            pick.entry(key).or_insert(Value::Null);
        }
    }
    if id.is_none() && voice.is_none() && tone.is_none() {
        return Ok(());
    }
    let is_new = id.is_some();
    let id = id.or(text(settings, "tts_engine_id")).or(usual(all, settings)).unwrap_or_default();
    let nobody = || format!("Nobody who speaks is called {id}. There is {}.", rows(all).filter_map(|row| row["id"].as_str()).collect::<Vec<_>>().join(", "));
    let row = row_of(all, &id).ok_or_else(nobody)?;
    let engine = Engine::of(row, &Value::Null).ok_or_else(nobody)?;
    if is_new && !engine.is_there() {
        return Err(format!("{}.", Trouble::NotThere.words(&engine)));
    }
    if let Some(voice) = voice {
        let offered = engine.voices();
        if !offered.is_empty() {
            let id = named(&voice, &offered).ok_or_else(|| format!("{} has no voice called {voice}.", engine.name))?;
            pick.insert("tts_voice".to_string(), Value::String(id));
        }
    }
    if let Some(tone) = tone.filter(|tone| row["tones"].as_array().is_none_or(|tones| !tones.contains(&json!(tone)))) {
        return Err(format!("{} has no tone called {tone}.", engine.name));
    }
    // A new voice or tone chosen from the automatic engine belongs to that
    // engine, even when the shelf later recommends a different one.
    if !pick.contains_key("tts_engine_id") && text(settings, "tts_engine_id").is_none()
        && !all["default_selection_policy"].is_object() && fallback_engine(all)["id"] != id
    {
        pick.insert("tts_engine_id".into(), json!(id));
    }
    Ok(())
}

/// A server of one's own that speaks, ready to be saved. It is tried first, and nothing is heard of that.
pub fn own_server(row: &Map<String, Value>, all: &Value) -> Result<Map<String, Value>, String> {
    for other in ["default_endpoint", "endpoint", "url"] {
        if row.get(other).is_some_and(|v| !v.is_null()) {
            return Err("Give the address as base_url.".to_string());
        }
    }
    let row = Value::Object(row.clone());
    let id = text(&row, "id").unwrap_or_default();
    if id.is_empty() || rows(all).any(|other| other["id"] == id && other["is_own"] != true) {
        return Err(format!("'{id}' can't be the id of your own server."));
    }
    if let (Some(a), Some(b)) = (text(&row, "base_url"), text(&row, "default_base_url")) {
        if own_server_address(&a).ok() != own_server_address(&b).ok() {
            return Err("Give the address as base_url.".to_string());
        }
    }
    let address = speech_address(&text(&row, "base_url").or(text(&row, "default_base_url")).unwrap_or_default())?;
    let mut kept: Map<String, Value> =
        ["id", "label", "model", "default_voice"].iter().filter_map(|key| Some((key.to_string(), Value::String(text(&row, key)?)))).collect();
    kept.insert("default_base_url".to_string(), Value::String(address.clone()));
    let whole = own_row(&kept, all).unwrap_or_default();
    let mut engine = Engine::of(&whole, &Value::Null).ok_or("xdive doesn't know how to ask a server of your own")?;
    if let Some(voice) = best(&[engine.voice.as_deref()], &engine.voices()) {
        kept.insert("default_voice".to_string(), Value::String(voice.clone()));
        engine.voice = Some(voice);
    }
    let line = Line { text: "Hello.", voice: RefCell::default(), volume: 1.0, speed: None, while_listening: false, silently: true, stops: 0, route_valid: &|| true, is_wanted: &|| true, target_uid: None, user_pinned: false, private_output: false, system_player_only: false, local_stops: 0 };
    let answer = engine.ask(&address, "/audio/speech", &line, Duration::from_secs(20)).map_err(|it| it.trouble);
    match answer.and_then(|(_, sound)| kind_of(&sound).ok_or(Trouble::NoSound)) {
        Ok(_) => Ok(kept),
        Err(Trouble::NotThere) if engine.company.is_some() => Err("I can't reach that address. Is the server on?".to_string()),
        Err(Trouble::NotThere) => Err("Nothing answers at that address. Start the server first.".to_string()),
        Err(Trouble::WantsKey) => Err("That server wants a key. xdive can only speak through one that needs none.".to_string()),
        Err(_) => Err("That server answers, but it gave no sound. xdive asks it at /audio/speech, the way OpenAI's speech is asked.".to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::endpoint_cfg::stand_in::{elsewhere, nobody, server_at, Asked, Question};
    use std::os::unix::fs::PermissionsExt;
    use std::sync::atomic::AtomicBool;

    const HERE: &str = "127.0.0.1";
    const SOUND: &[u8] = b"RIFF and what follows";

    /// Engines that only a test knows. The first is the usual one, the last speaks when the picked one can't.
    fn all(engines: &[(&str, &str)]) -> Value {
        let row = |(id, url): &(&str, &str)| {
            let protocol = if url.is_empty() { "native_macos_say" } else { "openai_audio_speech" };
            json!({ "id": id, "label": id.to_uppercase(), "protocol": protocol, "default_base_url": url, "default_voice": format!("{id}-voice"), "tones": ["normal"], "default_tone": "normal" })
        };
        json!({
            "default_selection_policy": { "desktop_macos_arm64": engines[0].0, "fallback_engine_id": engines[engines.len() - 1].0 },
            "own_server": { "protocol": "openai_audio_speech", "model": "some-model", "default_voice": "some-voice", "tones": ["normal"] },
            "engines": engines.iter().map(row).collect::<Vec<_>>(),
        })
    }

    /// Who speaks with these settings. It never makes a sound, not on a Mac either: nothing is where the programs should be.
    fn speaker(all: &Value, settings: Value, now: &Arc<Now>) -> Speaker {
        let mut speaker = Speaker::of(all, &settings, Arc::new(TtsEchoTracker::from_roots(&[])), Arc::clone(now));
        speaker.play = PathBuf::from("/nowhere/play");
        // All servers here are fixtures. Test the fake player even on muted hosts.
        speaker.is_muted = false;
        speaker
    }

    fn picked(id: &str) -> Value {
        json!({ "tts_engine_id": id })
    }

    /// A voice server that says every line itself.
    fn voice() -> (String, Asked) {
        server_at(HERE, |_| (200, b"{}".to_vec()))
    }

    /// Everything it was asked at this path.
    fn at(path: &str, asked: &Asked) -> Vec<Value> {
        asked.lock().unwrap().iter().filter(|it| it.what.ends_with(path)).map(Question::json).collect()
    }

    /// The lines it said.
    fn lines(asked: &Asked) -> Vec<String> {
        at("/audio/say", asked).iter().map(|it| it["input"].as_str().unwrap().to_string()).collect()
    }

    /// A program that stands in for one that makes sound. It writes down what it was asked, and then does `then`.
    fn program(called: &str, then: &str) -> (PathBuf, impl Fn() -> String) {
        let folder = std::env::temp_dir().join(format!("xdive-speaks-with-{called}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        std::fs::create_dir_all(&folder).unwrap();
        let (program, notes) = (folder.join("program"), folder.join("notes"));
        std::fs::write(&program, format!("#!/bin/sh\n[ \"$1\" = ready ] && exit\nexec 3>>'{}'\necho \"$@\" >&3\n{then}\n", notes.display())).unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        // Linux doesn't start what somebody still has open to write, and another test that starts a program right now has.
        until(|| Command::new(&program).arg("ready").status().is_ok());
        (program, move || std::fs::read_to_string(&notes).unwrap_or_default())
    }

    fn until(what: impl Fn() -> bool) {
        let began = Instant::now();
        while !what() {
            assert!(began.elapsed() < Duration::from_secs(20), "it never came");
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    #[test]
    fn the_next_line_comes_from_the_voice_that_is_picked_now() {
        let ((one, to_one), (two, to_two)) = (voice(), voice());
        let (mut all, now) = (all(&[("one", &one), ("two", &two)]), Arc::default());
        let said = speaker(&all, json!({}), &now).say(" Hello there. ", None, 0.5, false);
        assert_eq!((said.ok, said.why, said.news.is_none()), (true, None, true));
        assert_eq!(at("/v1/audio/say", &to_one), [json!({ "input": "Hello there.", "voice": "one-voice", "volume": 0.5 })], "what nobody picked isn't sent");

        let settings = json!({ "tts_engine_id": "two", "tts_voice": "two-ann", "tts_tone": "happy", "speech_rate": 1.5 });
        speaker(&all, settings.clone(), &now).say("Hello.", None, 1.0, false);
        all["engines"][1]["tones"] = json!(["normal", "happy"]);
        all["engines"][1]["model"] = json!("big");
        speaker(&all, settings, &now).say("Hello.", Some("two-ben"), 1.0, false);
        let plain = json!({ "input": "Hello.", "voice": "two-ann", "volume": 1.0, "speed": 1.5 });
        let with_tone = json!({ "input": "Hello.", "voice": "two-ben", "volume": 1.0, "speed": 1.5, "tone": "happy", "model": "big" });
        assert_eq!(at("/audio/say", &to_two), [plain, with_tone], "a tone is only for who has some, and an AI can have a voice of its own");
        assert_eq!(lines(&to_one).len(), 1);
        assert!(!speaker(&all, json!({}), &now).say("  ", None, 1.0, false).ok, "there is nothing to say");
    }

    /// While the microphone is open through its echo filter, macOS turns down whatever other programs play, and our voices come from one.
    #[test]
    fn a_voice_is_told_when_macos_turns_it_down() {
        let (one, to_one) = voice();
        // As many people's own servers do, this one refuses what it doesn't know.
        let (mine, to_mine) = server_at(HERE, |it| if it.json()["while_listening"].is_null() { (200, b"{}".to_vec()) } else { (422, b"{}".to_vec()) });
        let own = json!({ "tts_engines": [{ "id": "mine", "default_base_url": mine }] });
        let (all, now) = (with_own(all(&[("one", &one)]), &own), Arc::default());
        let says = |settings: Value, heard_through: Option<&str>| {
            let speaker = speaker(&all, settings, &now);
            if let Some(filter) = heard_through {
                speaker.echo.a_person_talks(false);
                speaker.echo.set_vqe_backend(filter);
            }
            assert!(speaker.say("Hello.", None, 1.0, false).ok);
        };
        says(json!({}), None);
        says(json!({}), Some("software-ducking-only"));
        says(json!({}), Some("voice-processing-io"));
        let told: Vec<_> = at("/audio/say", &to_one).iter().map(|it| it["while_listening"].clone()).collect();
        assert_eq!(told, [Value::Null, Value::Null, json!(true)]);
        says(picked("mine"), Some("voice-processing-io"));
        assert_eq!((lines(&to_mine).len(), lines(&to_one).len()), (1, 3), "it says the line at once, and nobody stands in for it");
    }

    #[test]
    fn when_the_picked_voice_is_away_another_one_says_why_once() {
        let ((one, to_one), (two, to_two)) = (voice(), voice());
        let (off, on) = (all(&[("one", &nobody()), ("two", &two)]), all(&[("one", &one), ("two", &two)]));
        let now = Arc::default();
        let say = |all: &Value, settings: Value, words: &str| {
            let said = speaker(all, settings, &now).say(words, None, 1.0, false);
            assert_eq!((said.ok, said.why, said.news.is_none()), (true, None, true), "{words}");
        };
        say(&off, json!({ "tts_voice": "one-ann" }), "A.");
        say(&off, picked("one"), "B.");
        say(&on, picked("one"), "C.");
        say(&off, picked("one"), "D.");
        say(&on, picked("three"), "E.");
        say(&on, picked("three"), "F.");
        let away = "ONE isn't running on this Mac, so you hear another voice.";
        let gone = "The voice you picked isn't there any more, so you hear another voice.";
        assert_eq!(lines(&to_two), [format!("{away} A."), "B.".to_string(), format!("{away} D."), format!("{gone} E."), "F.".to_string()]);
        assert_eq!(lines(&to_one), ["C."]);
        assert!(at("/audio/say", &to_two).iter().all(|it| it["voice"] == "two-voice"), "it has a voice of its own");

        // One that answers, but not with a voice, is as good as away.
        for (status, why) in [(500, "ONE gave no sound"), (401, "ONE wants a key")] {
            let (broken, _) = server_at(HERE, move |_| {
                (status, br#"{"error":"no sound","audible":false,"rendered_frames":0}"#.to_vec())
            });
            say(&all(&[("one", &broken), ("two", &two)]), json!({}), "G.");
            assert_eq!(lines(&to_two).pop(), Some(format!("{why}, so you hear another voice. G.")));
        }
    }

    #[test]
    fn the_person_is_spoken_to_in_the_language_of_their_computer_unless_they_picked_one() {
        let language = |settings: Value| speaker(&json!({}), settings, &Arc::default()).language().map(String::from);
        assert_eq!(language(json!({ "tts_language": "ja" })).as_deref(), Some("ja"));
        assert_eq!(language(json!({})).as_deref(), traits::language_of_the_person());
    }

    #[test]
    fn when_nobody_can_speak_the_person_reads_why_once() {
        let hub = ComputerRpcHub::new();
        let (app, shown) = std::sync::mpsc::channel();
        hub.attach_session("app", app);
        let read = || shown.try_iter().map(|it: String| serde_json::from_str::<Value>(&it).unwrap()).map(|it| json!([it["type"], it["data"]["code"], it["data"]["message"]])).collect::<Vec<_>>();
        let news = |why: &str| json!(["error", "voice", format!("{why}, so I can't say it out loud. You can change that in Settings > Voice.")]);

        let (off, now) = (all(&[("one", &nobody()), ("two", &nobody())]), Arc::default());
        speaker(&off, json!({}), &now).say("Hello.", None, 1.0, false).shown(&ComputerRpcHub::new());
        // Nobody saw that: no app was there.
        for _ in 0..3 {
            let said = speaker(&off, json!({}), &now).say("Hello.", None, 1.0, false).shown(&hub);
            assert_eq!((said.ok, said.why.as_deref()), (false, Some("ONE isn't running on this Mac")), "why the picked one can't is what counts");
        }
        assert_eq!(read(), [news("ONE isn't running on this Mac")]);
        let (alone, why) = (all(&[("two", &nobody())]), "TWO isn't running on this Mac");
        speaker(&alone, json!({}), &now).say("Hello.", None, 1.0, false).shown(&hub);
        speaker(&json!({}), json!({}), &now).say("Hello.", None, 1.0, false).shown(&hub);
        assert_eq!(read(), [news(why), news("Nobody can speak on this Mac")]);

        // Nobody waits for a sound that is only made.
        let said = speaker(&alone, json!({}), &Arc::default()).say("Hello.", None, 1.0, true).shown(&hub);
        assert_eq!((said.ok, said.why.as_deref(), read().len()), (false, Some(why), 0));

        // Of a server that never comes back nobody knows what was heard. Nobody says it again, and the person reads that too.
        let (hangs, _) = server_at(HERE, |_| {
            std::thread::sleep(Duration::from_secs(60));
            (200, Vec::new())
        });
        let ((two, to_two), now) = (voice(), Arc::default());
        let engines = all(&[("one", &hangs), ("two", &two)]);
        let say = || Speaker { patience: Duration::ZERO, ..speaker(&engines, json!({}), &now) }.say("Hello.", None, 1.0, false);
        for said in std::thread::scope(|all| [(); 2].map(|()| all.spawn(say)).map(|line| line.join().unwrap())) {
            let said = said.shown(&hub);
            assert_eq!((said.ok, said.is_unsure, said.why.as_deref()), (false, true, Some("ONE took too long")));
        }
        assert_eq!(read(), [json!(["error", "voice", "ONE took too long, so you may not have heard everything. You can change that in Settings > Voice."])]);
        assert!(lines(&to_two).is_empty());
    }

    #[test]
    fn validate_tts_url_blocks_ssrf_and_crlf_injection() {
        for url in [
            "http://127.0.0.1:8183/v1\r\nX-Injected: 1",
            "http://127.0.0.1:8183/v1\0evil",
            "http://127.0.0.1@169.254.169.254/v1",
            "https://localhost:8183/v1",
            "ws://127.0.0.1:8183/v1",
        ] {
            assert!(speech_address(url).is_err(), "{url}");
            assert!(Engine::of(&json!({"id":"bad", "default_base_url":url}), &Value::Null).is_none());
        }

        // Valid loopback and remote HTTP/HTTPS URLs accepted
        for (raw, expected) in [
            ("http://127.0.0.1:8183/v1/", "http://127.0.0.1:8183/v1"),
            ("http://[::1]:8183/v1", "http://[::1]:8183/v1"),
            ("http://localhost:8183/v1", "http://localhost:8183/v1"),
            ("https://api.example.com/v1", "https://api.example.com/v1"),
            ("http://10.0.0.4:8183/v1", "http://10.0.0.4:8183/v1"),
        ] {
            assert_eq!(speech_address(raw).unwrap(), expected, "{raw}");
        }
    }

    #[test]
    fn the_retired_voice_is_never_offered_or_used() {
        let engines = all(&[("macos", "")]);
        assert!(offered(&engines, &picked("macos")).0.is_empty());
        for settings in [json!({}), picked("macos"), picked("gone")] {
            assert!(!speaker(&engines, settings, &Arc::default()).say("Hello.", None, 0.5, false).ok);
        }
    }

    #[test]
    fn a_server_that_only_makes_the_sound_is_played_here() {
        let (play, played) = program("plays", "head -c 4 \"$3\" >&3\necho >&3");
        let (one, to_one) = server_at(HERE, |it| if it.what.ends_with("/audio/speech") { (200, SOUND.to_vec()) } else { (404, b"no such page".to_vec()) });
        let (engines, now) = (all(&[("one", &one)]), Arc::default());
        let speaker = Speaker { play, ..speaker(&engines, json!({ "speech_rate": 0.8 }), &now) };
        let said = speaker.say("Hello.", None, 0.5, false);
        assert_eq!((said.ok, said.bytes, said.why), (true, SOUND.len(), None));
        assert_eq!(at("/audio/speech", &to_one), [json!({ "input": "Hello.", "voice": "one-voice", "speed": 0.8, "response_format": "wav" })]);
        let notes = played();
        let (asked, heard) = notes.trim_end().split_once('\n').unwrap();
        let file = asked.strip_prefix("-v 0.50 ").unwrap();
        assert!(file.ends_with(".wav") && heard == "RIFF" && !PathBuf::from(file).exists(), "{notes}");

        assert_eq!(speaker.say("Hello.", None, 0.5, true).bytes, SOUND.len());
        assert_eq!((lines(&to_one).len(), played()), (1, notes), "nobody hears a sound that is only made");

        // What comes back isn't always a sound. Then somebody else says it.
        let (text, _) = server_at(HERE, |it| if it.what.ends_with("/audio/speech") { (200, b"{\"ok\":true}".to_vec()) } else { (405, Vec::new()) });
        let (two, to_two) = voice();
        assert!(self::speaker(&all(&[("one", &text), ("two", &two)]), json!({}), &now).say("Hello.", None, 1.0, false).ok);
        assert_eq!(lines(&to_two), ["ONE gave no sound, so you hear another voice. Hello."]);
        let kinds: [(&[u8], Option<&str>); 6] = [(b"fLaC..", Some("flac")), (b"ID3..", Some("mp3")), (b"\xff\xfb..", Some("mp3")), (b"\xff\x10..", None), (b"<html>", None), (b"", None)];
        for (sound, kind) in kinds {
            assert_eq!(kind_of(sound), kind, "{sound:?}");
        }
    }

    #[test]
    fn what_was_made_ready_begins_at_once_where_this_mac_plays_it() {
        let (play, played) = program("ready", "head -c 4 \"$3\" >&3\necho >&3");
        let only_makes = |it: &Question| if it.what.ends_with("/audio/speech") { std::thread::sleep(Duration::from_millis(300)); (200, SOUND.to_vec()) } else { (404, Vec::new()) };
        let (one, asked) = server_at(HERE, only_makes);
        let (engines, now) = (all(&[("one", &one)]), Arc::default());
        let speaker = Speaker { play, ..speaker(&engines, json!({}), &now) };
        let paths = || asked.lock().unwrap().iter().map(|it| it.what.rsplit('/').next().unwrap().to_string()).collect::<Vec<_>>();
        speaker.makes_ready("First.", &|_, _| None, false);
        assert_eq!(paths(), ["ready"], "nobody knows yet that it only makes sounds");
        assert!(speaker.say("First.", None, 1.0, false).ok);
        assert_eq!(paths(), ["ready", "say", "speech"]);
        // Whoever says it while its sound is still being made waits for that one, and nobody makes it twice.
        std::thread::scope(|all| {
            all.spawn(|| speaker.makes_ready(" Second. ", &|_, _| None, false));
            until(|| paths().len() == 4);
            speaker.makes_ready("Second.", &|_, _| Some("one-voice".to_string()), true);
            assert!(speaker.say("Second.", None, 0.5, false).ok);
        });
        assert_eq!((paths().len(), paths()[3].as_str(), played().lines().count()), (4, "speech", 4), "{}", played());
        // Each sound is for one saying, and another voice is another sound.
        assert!(speaker.say("Second.", None, 1.0, false).ok);
        speaker.makes_ready("Third.", &|_, _| Some("one-ben".to_string()), false);
        assert!(speaker.say("Third.", None, 1.0, false).ok);
        assert_eq!(at("/audio/speech", &asked).iter().filter(|it| it["input"] == "Third.").map(|it| it["voice"].clone()).collect::<Vec<_>>(), ["one-ben", "one-voice"]);
        for n in 0..20 { speaker.makes_ready(&format!("Line {n}."), &|_, _| None, false); }
        assert_eq!(locked(&now.made).len(), MADE_AT_MOST);
    }

    #[test]
    fn whoever_says_its_lines_itself_makes_them_ready_itself() {
        let (one, to_one) = voice();
        let (engines, now) = (all(&[("one", &one)]), Arc::default());
        let its = speaker(&engines, json!({ "speech_rate": 1.5 }), &now);
        its.makes_ready("Low Tide.", &|_, _| Some("one-ben".to_string()), false);
        its.say("Low Tide.", Some("one-ben"), 1.0, false);
        assert_eq!(at("/v1/audio/ready", &to_one), [json!({ "input": "Low Tide.", "voice": "one-ben", "speed": 1.5 })]);
        assert_eq!(to_one.lock().unwrap().len(), 2);
        // An older one doesn't know that. It is asked once, and says its lines as before.
        let (older, to_older) = server_at(HERE, |it| if it.what.ends_with("/audio/say") { (200, b"{}".to_vec()) } else { (404, Vec::new()) });
        let engines = all(&[("older", &older)]);
        for n in 0..3 {
            speaker(&engines, json!({}), &now).makes_ready(&format!("Line {n}."), &|_, _| None, true);
            assert!(speaker(&engines, json!({}), &now).say(&format!("Line {n}."), None, 1.0, false).ok);
        }
        assert_eq!((at("/audio/ready", &to_older).len(), lines(&to_older).len(), at("/audio/speech", &to_older).len()), (1, 3, 0));
        // Who takes money for a line is only asked for one that is surely said.
        let Some(host) = elsewhere() else { return };
        let (far, asked) = server_at(&host, |_| (200, SOUND.to_vec()));
        let engines = with_own(all(&[("one", &nobody())]), &json!({ "tts_engines": [{ "id": "far", "default_base_url": far }] }));
        for sure in [false, true] {
            speaker(&engines, picked("far"), &now).makes_ready("Low Tide.", &|_, _| None, sure);
            assert_eq!(at("/audio/speech", &asked).len(), usize::from(sure));
        }
    }

    #[test]
    fn a_line_superseded_while_waiting_never_starts_playback() {
        let (url, asked) = voice();
        let now = Arc::default();
        let mouth = speaker(&all(&[("one", &url)]), json!({}), &now);
        let turn = mouth.echo.takes_its_turn();
        let wanted = std::sync::atomic::AtomicBool::new(true);
        std::thread::scope(|scope| {
            let queued = scope.spawn(|| mouth.say_as("Old answer.", &|_, _| None,
                &|_, _| panic!("no voice was heard"), 1.0, false, &|| wanted.load(Ordering::Acquire)));
            until(|| mouth.echo.queued_lines() == 1);
            wanted.store(false, Ordering::Release);
            drop(turn);
            let spoken = queued.join().unwrap();
            assert!(spoken.was_withheld() && !spoken.ok && spoken.news.is_none());
        });
        assert!(lines(&asked).is_empty());
    }

    #[test]
    fn restarting_server_wait_ends_at_once_when_unwanted_or_handed_off() {
        let url = nobody();
        let engines = all(&[("one", &url)]);
        for handoff in [false, true] {
            let now = Arc::<Now>::default();
            locked(&now.were_there).insert(url.clone());
            let mouth = speaker(&engines, json!({}), &now);
            let wanted = AtomicBool::new(true);
            let began = Instant::now();
            let spoken = std::thread::scope(|scope| {
                let job = scope.spawn(|| mouth.say_as("Waiting for server.", &|_, _| None,
                    &|_, _| (), 1.0, false, &|| wanted.load(Ordering::Acquire)));
                std::thread::sleep(Duration::from_millis(120));
                if handoff { mouth.interrupt_local_playback(); } else { wanted.store(false, Ordering::Release); }
                job.join().unwrap()
            });
            assert!(began.elapsed() < Duration::from_secs(3), "waited too long: {:?}", began.elapsed());
            if handoff {
                assert_eq!(spoken.audio.error_code.as_deref(), Some("route_changed"));
            } else {
                assert!(spoken.was_withheld());
            }
        }
    }

    #[test]
    fn a_targeted_line_uses_the_prepared_voice_at_the_requested_speed() {
        let prepared = Arc::new(Mutex::new(Value::Null));
        let ready = Arc::clone(&prepared);
        let (url, asks) = server_at(HERE, move |ask| {
            let line = ask.json();
            if ask.what.ends_with("/audio/ready") {
                *locked(&ready) = line;
                return (200, b"{}".to_vec());
            }
            let prior = locked(&ready);
            assert_eq!([&prior["input"], &prior["voice"], &prior["speed"]],
                [&line["input"], &line["voice"], &line["speed"]]);
            assert_eq!(line["target_uid"], "speaker");
            (200, br#"{"audible":true,"rendered_frames":100,"expected_frames":100,"backend":"coreaudio"}"#.to_vec())
        });
        let now = Arc::default();
        let mouth = speaker(&all(&[("one", &url)]), json!({}), &now).with_speed(1.5);
        let whose = |_: &str, _: Option<&str>| Some("one-ben".to_owned());
        mouth.makes_ready("Ready.", &whose, true);
        let target = OutputTarget { uid: "speaker", user_pinned: false, private_output: false,
            allow_default_fallback: false };
        let spoken = mouth.say_as_on("Ready.", &whose, &|_, _| (), 1.0, false, Some(target),
            mouth.stop_count(), &|_| true, &|| true);
        assert!(spoken.ok && spoken.audio.rendered_frames == 100);
        assert_eq!(at("/audio/ready", &asks).len(), 1);
        assert_eq!(at("/audio/say", &asks).len(), 1);
    }

    #[test]
    fn the_system_player_uses_the_stand_ins_prepared_sound() {
        let (bad, _) = server_at(HERE, |_| (500, br#"{"error":"failed","rendered_frames":0,"audible":false}"#.to_vec()));
        let (good, asks) = server_at(HERE, |ask| if ask.what.ends_with("/audio/speech") {
            (200, SOUND.to_vec())
        } else { (404, Vec::new()) });
        let now = Arc::default();
        let fallback = speaker(&all(&[("two", &good)]), json!({}), &now).with_speed(1.5);
        locked(&now.unknown).insert((good.clone(), "/audio/say"));
        fallback.makes_ready("ONE gave no sound, so you hear another voice. Hello.", &|_, _| None, true);
        let before = at("/audio/speech", &asks).len();
        let (play, played) = program("ready-stand-in", "head -c 4 \"$3\" >&3");
        let mouth = Speaker { play, ..speaker(&all(&[("one", &bad), ("two", &good)]), json!({}), &now).with_speed(1.5) };
        assert!(mouth.say("Hello.", None, 1.0, false).ok);
        assert!(played().contains("RIFF"));
        assert_eq!(at("/audio/speech", &asks).len(), before, "the same stand-in and speed reused its prepared audio");
    }

    #[test]
    fn zero_frame_json_failure_uses_fallback_and_reports_when_no_voice_is_left() {
        let (bad, _) = server_at(HERE, |_| (500, br#"{"error":"synthesis failed","rendered_frames":0,"audible":false}"#.to_vec()));
        let (good, asked) = voice();
        let now = Arc::default();
        let said = speaker(&all(&[("one", &bad), ("two", &good)]), json!({}), &now).say("Hello.", None, 1., false);
        assert!(said.ok);
        assert_eq!(lines(&asked), ["ONE gave no sound, so you hear another voice. Hello."]);
        let failed = speaker(&all(&[("one", &bad)]), json!({}), &now).say("Hello.", None, 1., false);
        assert!(!failed.ok && failed.news.is_some());
    }

    #[test]
    fn targeted_voice_fallback_uses_the_same_uid_only_after_a_confirmed_failure() {
        for (frames, pinned) in [(Some(0), false), (Some(0), true), (None, true), (Some(4), true)] {
            let (selected, _) = server_at(HERE, move |_| {
                (500, json!({"error":"failed","rendered_frames":frames}).to_string().into_bytes())
            });
            let (fallback, calls) = server_at(HERE, |ask| match ask.what.as_str() {
                "GET /v1/audio/devices" => (200, br#"{"devices":[{"device_uid":"speaker"}]}"#.to_vec()),
                "POST /v1/audio/say" => (200, b"{}".to_vec()),
                _ => (404, Vec::new()),
            });
            let mouth = speaker(&all(&[("one", &selected), ("two", &fallback)]), json!({}), &Arc::default());
            let want_fallback = frames == Some(0);
            let target = OutputTarget { uid: "speaker", user_pinned: pinned, private_output: pinned, allow_default_fallback: false };
            let said = mouth.say_as_on("Hello.", &|_, _| None, &|_, _| (), 1.0, false, Some(target), mouth.stop_count(), &|_| true, &|| true);
            assert_eq!(said.ok, want_fallback);
            let played = at("/audio/say", &calls);
            assert_eq!(played.len(), usize::from(want_fallback));
            if let Some(request) = played.first() {
                assert_eq!(request["target_uid"], "speaker");
                assert_eq!(request["user_pinned"], pinned);
                assert_eq!(request["private_output"] == true, pinned);
                assert!(request["input"].as_str().unwrap().contains("so you hear another voice"));
            }
        }
    }

    #[test]
    fn untargeted_fallback_uses_the_system_player_and_counts_a_clean_exit() {
        let (selected, _) = server_at(HERE, |_| (401, Vec::new()));
        let (fallback, calls) = server_at(HERE, |ask| match ask.what.as_str() {
            "POST /v1/audio/speech" => (200, SOUND.to_vec()),
            _ => (404, Vec::new()),
        });
        let engines = all(&[("one", &selected), ("two", &fallback)]);
        let (play, _) = program("default-fallback", "exit 0");
        let mouth = Speaker { play, ..speaker(&engines, json!({}), &Arc::default()) };
        let target = OutputTarget { uid: "speaker", user_pinned: false, private_output: false, allow_default_fallback: true };
        let refreshed = std::cell::Cell::new(false);
        let valid = |refresh| { if refresh { refreshed.set(true); } true };
        let said = mouth.say_as_on("Hello.", &|_, _| None, &|_, _| (), 1.0, false, Some(target), mouth.stop_count(), &valid, &|| true);
        assert!(said.ok && refreshed.get());
        let policy = crate::output_router::OutputRoutingPolicy::default();
        let (audible, confidence, _) = super::super::delivery_receipt::evaluate_audibility(&said.audio, &policy.audibility_gate);
        assert!(audible);
        assert_eq!(confidence, super::super::delivery_receipt::AudibilityConfidence::Low);
        assert!(at("/audio/say", &calls).is_empty());
        assert_eq!(at("/audio/speech", &calls).len(), 1);
    }

    #[test]
    fn a_system_player_that_exits_with_error_never_replays_the_line() {
        let (selected, _) = server_at(HERE, |ask| if ask.what.ends_with("/audio/speech") {
            (200, SOUND.to_vec())
        } else {
            (404, Vec::new())
        });
        let (fallback, calls) = voice();
        let (play, _) = program("failed-player", "exit 1");
        let mouth = Speaker { play, ..speaker(&all(&[("one", &selected), ("two", &fallback)]), json!({}), &Arc::default()) };
        let said = mouth.say("Hello.", None, 1.0, false);
        assert!(!said.ok && said.is_unsure);
        assert!(lines(&calls).is_empty());
    }

    #[test]
    fn inventory_404_is_cached_per_server_not_per_sentence() {
        let (first, requests) = server_at(HERE, |_| (404, vec![]));
        let (second, others) = server_at(HERE, |_| (200, br#"{"devices":[]}"#.to_vec()));
        let now = Arc::default();
        for _ in 0..2 {
            assert!(speaker(&all(&[("one", &first)]), json!({}), &now).local_audio_devices().is_none());
        }
        assert!(speaker(&all(&[("two", &second)]), json!({}), &now).local_audio_devices().is_some());
        assert_eq!(requests.lock().unwrap().len(), 1);
        assert_eq!(others.lock().unwrap().len(), 1);
    }

    #[test]
    fn delivery_receipt_keeps_wave_one_errors_and_never_replays_an_uncertain_line() {
        for status in [409, 503, 504] {
            let (one, asked) = server_at(HERE, move |_| (status, json!({
                "backend":"coreaudio", "audible":false, "audible_reason":"partial_render",
                "rendered_frames":37, "expected_frames":100, "rendered_ratio":0.37,
                "error":"device lost", "error_code":"target_unavailable", "interrupted_by":"error",
                "route_changed_mid_utterance":true, "stopped":true,
                "output_route":{"device_id":42,"device_uid":"ear","is_virtual":false,"transport":"blue",
                    "route_kind":"bluetooth","sample_rate_hz":48000,"output_latency_ms":12.5}
            }).to_string().into_bytes()));
            let (two, fallback) = voice();
            let mouth = speaker(&all(&[("one", &one), ("two", &two)]), json!({}), &Arc::default());
            let said = mouth.say_as_on("Hello.", &|_, _| None, &|_, _| (), 1.0, false, Some(OutputTarget { uid: "ear", user_pinned: true, private_output: false, allow_default_fallback: false }), mouth.stop_count(), &|_| true, &|| true);
            let a = said.audio;
            assert!(!said.ok && a.stopped_early && a.route_changed_mid_utterance);
            assert_eq!(a.status_code, Some(status));
            assert_eq!(a.error_code.as_deref(), Some("target_unavailable"));
            assert_eq!(a.error.as_deref(), Some("device lost"));
            assert_eq!(a.interrupted_by.as_deref(), Some("error"));
            assert_eq!((a.rendered_frames, a.expected_frames), (37, 100));
            let route = a.output_route.unwrap();
            assert_eq!((route.device_id, route.sample_rate_hz, route.output_latency_ms), (Some(42), Some(48000.), Some(12.5)));
            let requests = at("/audio/say", &asked);
            assert_eq!(requests.len(), 1);
            assert_eq!(requests[0]["user_pinned"], true);
            assert_eq!(requests[0]["target_uid"], "ear");
            assert!(lines(&fallback).is_empty());
        }
    }

    #[test]
    fn speak_kokoro_resolves_short_voice_id_on_http_400() {
        let (url, asked) = server_at(HERE, |request| {
            let body = request.json();
            if request.what == "GET /v1/audio/voices" {
                (200, br#"{"voices":[{"id":"record:voice:clive","default":true},{"id":"record:voice:kokoro-af_heart"}]}"#.to_vec())
            } else if body["voice"] == "record:voice:kokoro-af_heart" && body["volume"] == 0.5 {
                (200, b"{}".to_vec())
            } else {
                (400, b"{}".to_vec())
            }
        });
        let said = speaker(&all(&[("kokoro", &url)]), json!({}), &Arc::default()).say("Hello.", Some("af_heart"), 0.5, false);
        assert!(said.ok && said.bytes > 0);
        let tried = at("/audio/say", &asked);
        assert_eq!(tried.len(), 2);
        assert_eq!(tried[0]["voice"], "af_heart");
        assert_eq!(tried[1]["voice"], "record:voice:kokoro-af_heart");
    }

    #[test]
    fn a_voice_that_a_server_does_not_know_becomes_one_it_has() {
        let has = || json!({ "voices": [{ "id": "record:voice:clive", "name": "Clive", "default": true }, { "id": "record:voice:kokoro-af_heart" }, "plain"] });
        let (one, to_one) = server_at(HERE, move |it| match it.json()["voice"].as_str() {
            _ if it.what == "GET /v1/audio/voices" => (200, has().to_string().into_bytes()),
            Some("record:voice:clive" | "record:voice:kokoro-af_heart") => (200, b"{}".to_vec()),
            _ => (400, b"{\"error\":\"no such voice\"}".to_vec()),
        });
        let engines = all(&[("one", &one)]);
        let (whose, heard) = (|_: &str, _: Option<&str>| Some("gone".to_string()), RefCell::new(Vec::new()));
        let said = speaker(&engines, json!({}), &Arc::default()).say_as("Hello.", &whose, &|_, voice| heard.borrow_mut().push(voice.to_string()), 1.0, false, &|| true);
        assert_eq!((said.voice.as_deref(), heard.into_inner()), (Some("record:voice:clive"), vec!["record:voice:clive".to_string()]), "the one that was heard");
        for (asked, got) in [("af_heart", "record:voice:kokoro-af_heart"), ("KOKORO-af_heart", "record:voice:kokoro-af_heart"), ("heart", "record:voice:clive"), ("somebody", "record:voice:clive")] {
            assert!(speaker(&engines, json!({ "tts_voice": asked }), &Arc::default()).say("Hello.", None, 1.0, false).ok, "{asked}");
            assert_eq!(at("/audio/say", &to_one).pop().unwrap()["voice"], got, "{asked}");
        }
        let voices = speaker(&engines, json!({}), &Arc::default()).voices();
        assert_eq!(voices[0], json!({ "id": "record:voice:clive", "label": "Clive", "default": true }));
        assert_eq!(voices[2], json!({ "id": "plain", "label": "plain", "default": false }));

        // One without a list gets its usual voice, and when it doesn't know that one either, none.
        for (known, voice, tried) in [(json!("two-voice"), Some("somebody"), json!(["somebody", "two-voice"])), (Value::Null, None, json!(["two-voice", null]))] {
            let (two, to_two) = server_at(HERE, move |it| (if it.json()["voice"] == known { 200 } else { 400 }, b"{}".to_vec()));
            assert!(speaker(&all(&[("two", &two)]), json!({}), &Arc::default()).say("Hello.", voice, 1.0, false).ok);
            assert_eq!(json!(at("/audio/say", &to_two).iter().map(|it| it["voice"].clone()).collect::<Vec<_>>()), tried);
        }
    }

    #[test]
    fn whoever_is_stopped_says_nothing_more() {
        let is_over = Arc::new(AtomicBool::new(false));
        let (one, to_one) = server_at(HERE, move |it| {
            is_over.fetch_or(it.what.ends_with("/audio/stop"), Ordering::AcqRel);
            while it.what.ends_with("/audio/say") && !is_over.load(Ordering::Acquire) {
                std::thread::sleep(Duration::from_millis(1));
            }
            (500, b"stopped".to_vec())
        });
        let (two, to_two) = voice();
        let (engines, now) = (all(&[("one", &one), ("two", &two)]), Arc::default());
        let said = std::thread::scope(|all| {
            let line = all.spawn(|| speaker(&engines, json!({}), &now).say("A long story.", None, 1.0, false));
            until(|| !lines(&to_one).is_empty());
            speaker(&engines, json!({}), &now).stop();
            line.join().unwrap()
        });
        assert!(said.audio.stopped_early && said.audio.audible == Some(false));
        assert_eq!((said.ok, said.why, said.news.is_none(), lines(&to_two).len()), (true, None, true, 0), "nobody else says it either");
        assert_eq!(at("/audio/stop", &to_one), [json!({ "fade_out_ms": 55 })]);
        speaker(&engines, json!({}), &now).set_volume(0.25);
        assert_eq!(at("/audio/volume", &to_one), [json!({ "volume": 0.25 })]);

        // What this Mac says itself comes one after the other. Of two, the second never begins.
        let (play, asked) = program("stopped", "exec sleep 60");
        let (url, _) = server_at(HERE, |it| if it.what.ends_with("/audio/speech") { (200, SOUND.to_vec()) } else { (404, Vec::new()) });
        let engines = all(&[("one", &url)]);
        let speaker = || Speaker { play: play.clone(), ..speaker(&engines, json!({}), &now) };
        let (began, waiting) = (Instant::now(), AtomicU64::new(0));
        std::thread::scope(|all| {
            let both = [(); 2].map(|()| {
                all.spawn(|| {
                    waiting.fetch_add(1, Ordering::AcqRel);
                    speaker().say("A long story.", None, 1.0, false).ok
                })
            });
            until(|| !asked().is_empty() && waiting.load(Ordering::Acquire) == 2);
            std::thread::sleep(Duration::from_millis(50));
            speaker().stop();
            assert_eq!(both.map(|line| line.join().unwrap()), [true, true]);
        });
        assert!(began.elapsed() < Duration::from_secs(30));
        assert_eq!(asked().lines().count(), 1);
        assert_eq!(now.stops.load(Ordering::Acquire), 2);
    }

    /// Hears one line to its end. Somebody who only looks whether it is there says nothing.
    fn one_line(listener: &std::net::TcpListener) -> std::net::TcpStream {
        use std::io::Read;
        loop {
            let (mut stream, _) = listener.accept().unwrap();
            let (mut asked, mut piece) = (Vec::new(), [0u8; 4096]);
            while !asked.ends_with(b"}") {
                match stream.read(&mut piece).unwrap() {
                    0 => break,
                    read => asked.extend_from_slice(&piece[..read]),
                }
            }
            if !asked.is_empty() {
                return stream;
            }
        }
    }

    fn is_over(mut line: std::net::TcpStream) {
        use std::io::Write;
        line.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}").unwrap();
    }

    #[test]
    fn a_line_waits_for_a_voice_that_is_starting_again() {
        let voice = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (at, now) = (voice.local_addr().unwrap(), Arc::default());
        let engines = all(&[("one", &format!("http://{at}/v1"))]);
        // It answers once and is gone.
        let first = std::thread::spawn(move || is_over(one_line(&voice)));
        assert!(speaker(&engines, json!({}), &now).say("One.", None, 1.0, false).ok);
        first.join().unwrap();
        // Half a second later it is there again, at the same address.
        let back = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(500));
            is_over(one_line(&std::net::TcpListener::bind(at).unwrap()));
        });
        let said = speaker(&engines, json!({}), &now).say("Two.", None, 1.0, false);
        assert_eq!((said.ok, said.why), (true, None), "heard a little later");
        back.join().unwrap();

        // Whoever is stopped doesn't wait for it to come back.
        let began = Instant::now();
        std::thread::scope(|all| {
            let line = all.spawn(|| speaker(&engines, json!({}), &now).say("Three.", None, 1.0, false));
            std::thread::sleep(Duration::from_millis(300));
            speaker(&engines, json!({}), &now).stop();
            let said = line.join().unwrap();
            assert_eq!((said.ok, said.why), (true, None));
        });
        assert!(began.elapsed() < Duration::from_secs(10));
    }

    /// Two had something to say. When the first was done, the second counted as quiet, and talking over it didn't stop it.
    #[test]
    fn whoever_speaks_second_waits_and_can_be_stopped_too() {
        let voice = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let engines = all(&[("one", &format!("http://{}/v1", voice.local_addr().unwrap()))]);
        let (echo, now) = (Arc::new(TtsEchoTracker::from_roots(&[])), Arc::<Now>::default());
        let (asked, lines) = std::sync::mpsc::channel();
        std::thread::spawn(move || while asked.send(one_line(&voice)).is_ok() {});
        let both = ["One.", "3,776."].map(|words| {
            let mouth = Speaker { echo: Arc::clone(&echo), ..speaker(&engines, json!({}), &now) };
            std::thread::spawn(move || mouth.say(words, None, 1.0, false).ok)
        });
        let first = lines.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(lines.recv_timeout(Duration::from_millis(200)).is_err(), "two spoke at once");
        is_over(first);
        let second = lines.recv_timeout(Duration::from_secs(5)).unwrap();
        std::thread::sleep(Duration::from_millis(1_500));
        assert!(echo.is_playing_or_grace(), "a number takes longer to say than to write");
        is_over(second);
        assert!(both.into_iter().all(|one| one.join().unwrap()));
        std::thread::sleep(Duration::from_millis(300));
        assert!(!echo.is_playing_or_grace(), "both are done");

        // Nobody talks over a person, and whoever waits for them can be stopped.
        let mouth = Speaker { echo: Arc::clone(&echo), ..speaker(&engines, json!({}), &now) };
        echo.a_person_talks(true);
        std::thread::scope(|all| {
            let line = all.spawn(|| mouth.say("Three.", None, 1.0, false));
            std::thread::sleep(Duration::from_millis(100));
            now.stops.fetch_add(1, Ordering::AcqRel);
            echo.a_person_talks(false);
            let said = line.join().unwrap();
            assert_eq!((said.ok, said.bytes), (true, 0));
        });
        assert!(lines.recv_timeout(Duration::from_millis(100)).is_err(), "it was stopped before it began");
    }

    #[test]
    fn a_line_is_over_when_it_was_heard() {
        let lasts = |ms: f64| server_at(HERE, move |_| (200, json!({ "duration_ms": ms, "queue_position": 0 }).to_string().into_bytes())).0;
        let (short, now) = (all(&[("one", &lasts(150.5))]), Arc::default());
        let began = Instant::now();
        std::thread::scope(|all| {
            for _ in 0..2 {
                all.spawn(|| assert!(speaker(&short, json!({}), &now).say("Hello.", None, 1.0, false).ok));
            }
        });
        assert!(began.elapsed() >= Duration::from_millis(300), "its server says them one after the other");

        let (long, began) = (all(&[("one", &lasts(9e9))]), Instant::now());
        std::thread::scope(|all| {
            let line = all.spawn(|| {
                let speaker = speaker(&long, json!({}), &now);
                let said = speaker.say("Hello.", None, 1.0, false);
                (said.ok, speaker.echo.has_recent_spoken())
            });
            until(|| locked(&now.over).is_some_and(|over| over > Instant::now()));
            speaker(&long, json!({}), &now).stop();
            assert_eq!(line.join().unwrap(), (true, true), "xdive knows its own voice when it hears it");
        });
        assert!(began.elapsed() < Duration::from_secs(20), "stopped is over");
    }

    #[test]
    fn a_server_elsewhere_gets_the_words_only_when_the_person_picked_it() {
        let Some(host) = elsewhere() else { return };
        let (far, asked) = server_at(&host, |it| if it.what.ends_with("/audio/speech") { (200, SOUND.to_vec()) } else { (200, b"{}".to_vec()) });
        let own = json!({ "tts_engines": [{ "id": "far", "default_base_url": far }, { "id": "off", "label": "Off", "default_base_url": "http://192.0.2.1:9/v1" }] });
        let (engines, now) = (with_own(all(&[("one", &nobody())]), &own), Arc::default());
        let (play, played) = program("far", "true");
        let speaker = Speaker { play, ..speaker(&engines, picked("far"), &now) };
        assert_eq!(speaker.company(), Some(format!("your server at {host}").as_str()));
        assert!(speaker.say("Hello.", None, 1.0, false).ok);
        speaker.stop();
        speaker.set_volume(0.5);
        assert_eq!(asked.lock().unwrap().iter().map(|it| it.what.as_str()).collect::<Vec<_>>(), ["POST /v1/audio/speech"], "this Mac plays it, so the rest is no business of theirs");
        assert_eq!(played().lines().count(), 1);

        let pick = |id: &str| check(&mut picked(id).as_object().unwrap().clone(), &engines, &json!({}));
        assert_eq!((pick("far"), pick("off")), (Ok(()), Err("I can't reach Off.".to_string())));
        let mine = json!({ "id": "mine", "base_url": far });
        assert!(own_server(mine.as_object().unwrap(), &engines).is_ok());
        let offers = offered(&engines, &picked("off")).0;
        let missing = |id: &str| offers.iter().find(|it| it["id"] == id).map(|it| (it["reachable"].clone(), it["missing"].clone())).unwrap();
        assert_eq!((missing("far"), missing("off")), ((json!(true), json!(null)), (json!(false), json!("Can't be reached"))));
        assert_eq!(missing("one"), (json!(false), json!("Isn't running")));
    }

    #[test]
    fn only_what_is_there_can_be_picked() {
        let (one, _) = server_at(HERE, |_| (200, json!({ "voices": [{ "id": "record:voice:one-ann", "name": "Ann" }, { "id": "record:voice:one-ben", "name": "Ben", "default": true }] }).to_string().into_bytes()));
        let (two, _) = voice();
        let engines = all(&[("one", &one), ("two", &two), ("off", &nobody())]);
        let pick = |what: Value, before: Value| {
            let mut what = what.as_object().unwrap().clone();
            check(&mut what, &engines, &before).map(|()| Value::Object(what))
        };
        let nothing = || json!({});
        assert_eq!(pick(picked("two"), nothing()), Ok(json!({ "tts_engine_id": "two", "tts_voice": null, "tts_tone": null })), "another engine has other voices");
        assert_eq!(pick(picked("one"), nothing()), Ok(json!({ "tts_engine_id": "one" })), "the same engine keeps voice and tone");
        let whole = json!({ "tts_engine_id": "one", "tts_voice": "Cleo", "tts_tone": "normal" });
        assert_eq!(pick(whole, nothing()), Err("ONE has no voice called Cleo.".to_string()));
        assert_eq!(pick(json!({ "tts_voice": "one-ann" }), nothing()), Ok(json!({ "tts_voice": "record:voice:one-ann" })), "of who speaks now");
        assert_eq!(pick(json!({ "tts_voice": "whoever" }), picked("two")), Ok(json!({ "tts_voice": "whoever" })), "TWO doesn't say what it has");
        assert_eq!(pick(json!({ "tts_tone": "happy" }), nothing()), Err("ONE has no tone called happy.".to_string()));
        assert_eq!(pick(picked("off"), nothing()), Err("OFF isn't running on this Mac.".to_string()));
        assert_eq!(pick(picked("three"), nothing()), Err("Nobody who speaks is called three. There is one, two, off.".to_string()));
        assert_eq!(pick(json!({ "tts_engine_id": null }), picked("two")), Ok(json!({ "tts_engine_id": null, "tts_voice": null, "tts_tone": null })));
        assert_eq!(pick(json!({ "tts_engine_id": null }), picked("one")), Ok(json!({ "tts_engine_id": null })));
        assert_eq!(pick(json!({ "stt_engine_id": "any" }), picked("three")), Ok(json!({ "stt_engine_id": "any" })), "somebody else's business");

        let (offers, active) = offered(&engines, &nothing());
        assert_eq!(Value::Object(active), json!({ "tts_engine_id": "one", "tts_voice": "record:voice:one-ben", "tts_tone": "normal" }), "the voice it has, not the one the data names");
        let one = json!({
            "id": "one", "label": "ONE", "default_base_url": one, "company": null, "voices": ["record:voice:one-ann", "record:voice:one-ben"],
            "voice_names": { "record:voice:one-ann": "Ann", "record:voice:one-ben": "Ben" }, "default_voice": "record:voice:one-ben",
            "tones": ["normal"], "default_tone": "normal", "reachable": true, "missing": null, "is_own": false,
        });
        assert_eq!((&offers[0], offers.len()), (&one, 3));
        assert_eq!(offered(&engines, &json!({ "tts_engine_id": "two", "tts_voice": "whoever" })).1["tts_voice"], "whoever");
    }

    #[test]
    fn a_server_of_ones_own_is_tried_before_it_is_kept() {
        let (mine, asked) = server_at(HERE, |it| match it.what.as_str() {
            "POST /v1/audio/speech" => (200, SOUND.to_vec()),
            "GET /v1/voices" => (200, json!({ "voices": ["ann", "ben"] }).to_string().into_bytes()),
            _ => (404, Vec::new()),
        });
        let engines = all(&[("one", &nobody())]);
        let add = |row: Value| own_server(row.as_object().unwrap(), &engines).map(Value::Object);
        let kept = add(json!({ "id": "mine", "label": "Mine", "base_url": format!("{mine}/"), "enabled": true, "protocol": "native_macos_say" }));
        assert_eq!(kept, Ok(json!({ "id": "mine", "label": "Mine", "default_base_url": mine, "default_voice": "ann" })), "with a voice it has");
        assert_eq!(at("/audio/speech", &asked), [json!({ "input": "Hello.", "voice": "ann", "model": "some-model", "response_format": "wav" })]);
        assert!(lines(&asked).is_empty(), "nothing is heard of it");

        let (locked, _) = server_at(HERE, |_| (401, b"Give me a key".to_vec()));
        let (mute, _) = server_at(HERE, |_| (200, b"Hello".to_vec()));
        for (id, url, why) in [
            ("one", &mine, "'one' can't be the id of your own server."),
            ("off", &nobody(), "Nothing answers at that address. Start the server first."),
            ("locked", &locked, "That server wants a key. xdive can only speak through one that needs none."),
            ("mute", &mute, "That server answers, but it gave no sound. xdive asks it at /audio/speech, the way OpenAI's speech is asked."),
        ] {
            assert_eq!(add(json!({ "id": id, "base_url": url })), Err(why.to_string()));
        }
        assert!(add(json!({ "id": "mine", "base_url": "somewhere" })).unwrap_err().starts_with("That's not an address"));

        // Kept, it speaks like the others, and it never takes the place of one of them.
        let own = json!({ "tts_engines": [kept.unwrap(), { "id": "one", "default_base_url": mine }] });
        let engines = with_own(engines, &own);
        assert_eq!(rows(&engines).map(|row| row["id"].as_str().unwrap()).collect::<Vec<_>>(), ["one", "mine"]);
        assert_ne!(row_of(&engines, "one").unwrap()["default_base_url"], json!(mine));
        assert!(speaker(&engines, picked("mine"), &Arc::default()).say("Hello.", None, 1.0, true).ok);
        assert_eq!(offered(&engines, &picked("mine")).0[1]["is_own"], true);
        let changed = json!({ "id": "mine", "base_url": mine, "default_voice": "ben" });
        assert_eq!(own_server(changed.as_object().unwrap(), &engines).unwrap()["default_voice"], "ben", "changing own server");
    }

    #[test]
    fn nobody_hears_the_voice_of_macos_who_did_not_pick_it() {
        let all: Value = serde_json::from_str(crate::voice::EMBEDDED_FALLBACK_TTS_ENGINES_JSON).unwrap();
        let speaker = speaker(&all, json!({}), &Arc::default());
        assert!(!speaker.engines.is_empty() && speaker.engines.iter().all(|engine| !engine.server.is_empty() && engine.company.is_none()), "{:?}", speaker.engines);
        for row in rows(&all) {
            let engine = Engine::of(row, &json!({})).unwrap_or_else(|| panic!("{} can't speak", row["id"]));
            let picked_engine = check(&mut picked(&engine.id).as_object().unwrap().clone(), &all, &json!({}));
            assert!(!picked_engine.is_err_and(|why| why.starts_with("Only the person")), "{}", engine.id);
        }
        let mine = with_own(all, &json!({ "tts_engines": [{ "id": "mine", "default_base_url": "http://127.0.0.1:9/v1" }] }));
        assert_eq!(Engine::of(row_of(&mine, "mine").unwrap(), &json!({})).unwrap().model.as_deref(), Some("tts-1"));
    }
}
