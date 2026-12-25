//! Who says a line out loud: the voice picked in Settings, or another one when that one can't.
//!
//! The pick is `tts_engine_id` in voice-config.json, with `tts_voice`, `tts_tone` and `speech_rate` beside it. All of it is read for
//! every line, so a new pick counts from the next line on. Who can speak stands in `tts-engines.json`; the person's own servers stand
//! in custom-voice-engines.json under `tts_engines`.
//!
//! When the picked one can't say a line, the one that `fallback_engine_id` names says it, and first why, once. The voice that macOS has
//! built in only ever speaks when the person picked it. When nobody can speak, the person sees why.

use crate::computer_rpc::ComputerRpcHub;
use crate::endpoint_cfg::{ask_all, is_there, own_server_address, request, your_server_elsewhere, NoAnswer};
use crate::voice::own_voice_echo::TtsEchoTracker;
use serde_json::{json, Map, Value};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

const SAY: &str = "/usr/bin/say";
const PLAY: &str = "/usr/bin/afplay";

/// Somebody who can say a line.
#[derive(Clone, Debug)]
struct Engine {
    id: String,
    name: String,
    /// None: macOS says it itself.
    server: Option<String>,
    /// Whose server it is when it isn't on this Mac. It gets every line to read.
    company: Option<String>,
    model: Option<String>,
    voice: Option<String>,
    tone: Option<String>,
}

/// Why a line wasn't said.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Trouble {
    NotThere,
    WantsKey,
    NoSound,
    /// It took too long, and some of it may have been heard, so nobody says it again.
    MaybeHeard,
    Stopped,
}

impl Trouble {
    fn words(self, engine: &Engine) -> String {
        let name = &engine.name;
        match self {
            Self::NotThere if engine.company.is_some() => format!("I can't reach {name}"),
            Self::NotThere => format!("{name} isn't running on this Mac"),
            Self::WantsKey => format!("{name} wants a key"),
            Self::MaybeHeard => format!("{name} took too long"),
            Self::NoSound | Self::Stopped => format!("{name} gave no sound"),
        }
    }
}

/// One line, the way everybody gets it.
struct Line<'a> {
    text: &'a str,
    /// Whose voice, when it isn't the picked one: every AI can have its own.
    voice: Option<&'a str>,
    volume: f64,
    speed: Option<f64>,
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

/// Who speaks when nobody is picked.
fn usual(all: &Value) -> Option<String> {
    let policy = &all["default_selection_policy"];
    text(policy, "desktop_macos_arm64").or(text(policy, "fallback_engine_id"))
}

/// How fast the person wants it: 1 is the voice's own speed.
pub fn speed(settings: &Value) -> f64 {
    settings["speech_rate"].as_f64().or(settings["tts_rate"].as_f64()).unwrap_or(1.0)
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
    all
}

/// The row of a person's own server, with what most servers of that kind take for what it doesn't say.
fn own_row(row: &Map<String, Value>, all: &Value) -> Option<Value> {
    let mut whole = all["own_server"].as_object().cloned()?;
    whole.extend(row.iter().filter(|(_, value)| !value.is_null()).map(|(key, value)| (key.clone(), value.clone())));
    whole.insert("is_own".to_string(), json!(true));
    Some(Value::Object(whole))
}

/// The voice of these that is meant by `name`: `af_heart` is `record:voice:kokoro-af_heart`.
fn named(name: &str, offered: &[Value]) -> Option<String> {
    let name = name.trim().to_ascii_lowercase();
    let ids = || offered.iter().filter_map(|row| row["id"].as_str());
    let ends_so = |id: &&str| id.to_ascii_lowercase().strip_suffix(&name).is_some_and(|before| before.ends_with(['-', ':']));
    let found = ids().find(|id| id.eq_ignore_ascii_case(&name)).or_else(|| ids().find(ends_so));
    found.filter(|_| !name.is_empty()).map(String::from)
}

/// The first of the wanted voices that is among these, else the usual one of these.
fn best(wanted: &[Option<&str>], offered: &[Value]) -> Option<String> {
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

impl Engine {
    /// With the voice and the tone of `settings`, or its usual ones. None for a row that names no way to speak.
    fn of(row: &Value, settings: &Value) -> Option<Self> {
        let server = text(row, "default_base_url").and_then(|url| own_server_address(&url, true).ok());
        if server.is_none() && row["protocol"] != "native_macos_say" {
            return None;
        }
        let id = text(row, "id")?;
        // Only who has more than one tone knows the word.
        let has_tones = row["tones"].as_array().is_some_and(|tones| tones.len() > 1);
        Some(Self {
            name: text(row, "label").unwrap_or_else(|| id.clone()),
            company: server.as_deref().and_then(your_server_elsewhere),
            model: text(row, "model"),
            voice: text(settings, "tts_voice").or(text(row, "default_voice")),
            tone: text(settings, "tts_tone").or(text(row, "default_tone")).filter(|_| has_tones),
            server,
            id,
        })
    }

    fn is_there(&self) -> bool {
        self.server.as_deref().map_or_else(|| PathBuf::from(SAY).exists(), is_there)
    }

    /// The voices it has now, each `{id, label, default}`. Empty when it doesn't say.
    fn voices(&self) -> Vec<Value> {
        let Some(server) = &self.server else { return Vec::new() };
        let most = Duration::from_millis(if self.company.is_none() { 350 } else { 1000 });
        for path in ["/audio/voices", "/voices"] {
            let said: Value = match request(&format!("{server}{path}"), "GET", None, &[], most) {
                Ok((200..=299, said)) => serde_json::from_slice(&said).unwrap_or_default(),
                Ok(_) => continue,
                Err(_) => break,
            };
            let row = |voice: &Value| {
                let id = voice.as_str().map(String::from).or(text(voice, "id"))?;
                let label = text(voice, "name").or(text(voice, "label")).unwrap_or_else(|| id.clone());
                Some(json!({ "id": id, "label": label, "default": voice["default"] == true }))
            };
            let voices: Vec<Value> = said["voices"].as_array().into_iter().flatten().filter_map(row).collect();
            if !voices.is_empty() {
                return voices;
            }
        }
        Vec::new()
    }

    /// Asks its server for the line. When it doesn't know the voice, once more with one that it has.
    fn ask(&self, server: &str, path: &str, line: &Line, most: Duration) -> Result<Vec<u8>, NoLine> {
        let mut voice = line.voice.map(String::from).or(self.voice.clone());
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
            if path == "/audio/say" { what["volume"] = json!(line.volume) } else { what["response_format"] = json!("wav") }
            let answer = request(&format!("{server}{path}"), "POST", Some(("application/json", what.to_string().as_bytes())), &[], most);
            let why = match answer {
                Ok((200..=299, body)) => return Ok(body),
                Ok((status, said)) => {
                    let is_about_voice = matches!(status, 400 | 422) || (status == 404 && path == "/audio/speech");
                    if let (true, true, Some(refused)) = (is_first, is_about_voice, &voice) {
                        let offered = self.voices();
                        voice = best(&[Some(refused), self.voice.as_deref()], &offered).or(self.voice.clone()).filter(|other| other != refused);
                        continue;
                    }
                    let said = String::from_utf8_lossy(&said).split_whitespace().collect::<Vec<_>>().join(" ");
                    NoLine { status, trouble: if matches!(status, 401 | 403) { Trouble::WantsKey } else { Trouble::NoSound }, why: said.chars().take(200).collect() }
                }
                Err(NoAnswer::NotThere(why)) => NoLine { status: 0, trouble: Trouble::NotThere, why },
                Err(NoAnswer::TooSlow) => NoLine { status: 0, trouble: Trouble::MaybeHeard, why: format!("nothing within {} s", most.as_secs()) },
                Err(NoAnswer::Broke(why)) => NoLine { status: 0, trouble: Trouble::NoSound, why },
            };
            return Err(why);
        }
        Err(NoLine { status: 0, trouble: Trouble::NoSound, why: "it knows none of its own voices".to_string() })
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
    /// What the person heard or read last about a voice that can't speak.
    told: Mutex<Option<String>>,
}

fn locked<T>(it: &Mutex<T>) -> MutexGuard<'_, T> {
    it.lock().unwrap_or_else(|e| e.into_inner())
}

/// How it went.
#[derive(Debug, Default)]
pub struct Spoken {
    pub ok: bool,
    pub ms: f64,
    pub bytes: usize,
    /// Why nobody said it, in plain words.
    pub why: Option<String>,
    /// It took too long, so they may have heard it.
    pub is_unsure: bool,
    /// What the person has to be shown now, because nobody can say it to them.
    news: Option<(String, Arc<Now>)>,
}

impl Spoken {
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
    is_muted: bool,
    echo: Arc<TtsEchoTracker>,
    now: Arc<Now>,
    say: PathBuf,
    play: PathBuf,
    /// How long a server on this Mac may take for a line, besides saying it.
    patience: Duration,
}

impl Speaker {
    pub fn of(all: &Value, settings: &Value, echo: Arc<TtsEchoTracker>, now: Arc<Now>) -> Self {
        let find = |id: Option<String>, settings: &Value| Engine::of(row_of(all, &id?)?, settings);
        let id = text(settings, "tts_engine_id");
        let is_picked = id.is_some();
        let picked = find(id.or(usual(all)), settings);
        let gone = (is_picked && picked.is_none()).then(|| "The voice you picked isn't there any more".to_string());
        let other = find(text(&all["default_selection_policy"], "fallback_engine_id"), &Value::Null);
        let other = other.filter(|other| picked.as_ref().is_none_or(|picked| picked.id != other.id));
        Self {
            engines: picked.into_iter().chain(other).collect(),
            gone,
            speed: Some(speed(settings)).filter(|speed| *speed > 0.25 && *speed <= 2.5 && *speed != 1.0),
            is_muted: std::env::var("XDIVE_VOICE_MUTE_LOCAL_TTS").as_deref() == Ok("1"),
            echo,
            now,
            say: PathBuf::from(SAY),
            play: PathBuf::from(PLAY),
            patience: Duration::from_secs(30),
        }
    }

    /// Says it, and comes back when it is over. `voice`: whose, when it isn't the picked one. `silently`: only makes the sound.
    pub fn say(&self, words: &str, voice: Option<&str>, volume: f64, silently: bool) -> Spoken {
        let (began, words) = (Instant::now(), words.trim());
        let stops = self.now.stops.load(Ordering::Acquire);
        let (silently, voice) = (silently || self.is_muted, voice.map(str::trim).filter(|voice| !voice.is_empty()));
        let went = |ok: bool, bytes: usize| Spoken { ok, bytes, ms: began.elapsed().as_secs_f64() * 1000.0, ..Spoken::default() };
        if words.is_empty() {
            return went(false, 0);
        }
        // The one that stands in may be gone too. Then nobody heard why, and what they knew before counts.
        let before = locked(&self.now.told).clone();
        let (mut why, mut is_unsure) = (self.gone.clone(), false);
        for engine in &self.engines {
            let first = why.as_ref().map(|why| format!("{why}, so you hear another voice.")).filter(|news| !silently && self.is_news(news));
            let text = first.map_or_else(|| words.to_string(), |news| format!("{news} {words}"));
            let line = Line { text: &text, voice, volume, speed: self.speed, silently, stops };
            match self.ask(engine, &line) {
                Ok(bytes) => {
                    if why.is_none() && !silently {
                        *locked(&self.now.told) = None;
                    }
                    return went(true, bytes);
                }
                Err(Trouble::Stopped) => return went(true, 0),
                Err(trouble) => {
                    why = why.or_else(|| Some(trouble.words(engine)));
                    is_unsure = trouble == Trouble::MaybeHeard;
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
        Spoken { news: is_news.then(|| (news, Arc::clone(&self.now))), why: Some(why), is_unsure, ..went(false, 0) }
    }

    /// Whether the person doesn't know it yet. From now on they do.
    fn is_news(&self, words: &str) -> bool {
        locked(&self.now.told).replace(words.to_string()).as_deref() != Some(words)
    }

    fn is_stopped(&self, line: &Line) -> bool {
        self.now.stops.load(Ordering::Acquire) != line.stops
    }

    fn ask(&self, engine: &Engine, line: &Line) -> Result<usize, Trouble> {
        if self.is_stopped(line) {
            return Err(Trouble::Stopped);
        }
        let Some(server) = &engine.server else { return self.ask_macos(engine, line) };
        let went_wrong = |it: NoLine| {
            eprintln!("[voice] {} didn't say a line: {:?}, HTTP {} {}", engine.id, it.trouble, it.status, it.why);
            if self.is_stopped(line) { Trouble::Stopped } else { it.trouble }
        };
        // A server on this Mac may say it itself, as ours do, and answers when it is over. The others only make the sound.
        if engine.company.is_none() && !line.silently {
            let _speaking = self.speaking(engine, line);
            let most = self.patience + 2 * line.takes();
            match engine.ask(server, "/audio/say", line, most) {
                Err(NoLine { status: 404 | 405 | 501, .. }) => {}
                answer => {
                    let said = answer.map_err(went_wrong)?;
                    // One that answers before it is over says how long it takes.
                    let left = serde_json::from_slice::<Value>(&said).ok().and_then(|said| said["duration_ms"].as_f64());
                    self.hear_out(Duration::from_millis(left.unwrap_or(0.0) as u64).min(most), line)?;
                    return Ok(said.len());
                }
            }
        }
        let sound = engine.ask(server, "/audio/speech", line, Duration::from_secs(20)).map_err(|it| match went_wrong(it) {
            Trouble::MaybeHeard => Trouble::NoSound,
            trouble => trouble,
        })?;
        let kind = kind_of(&sound).ok_or(Trouble::NoSound)?;
        if line.silently {
            return Ok(sound.len());
        }
        static LINES: AtomicU64 = AtomicU64::new(0);
        let file = std::env::temp_dir().join(format!("xdive-line-{}-{}.{kind}", std::process::id(), LINES.fetch_add(1, Ordering::Relaxed)));
        let mut play = Command::new(&self.play);
        play.arg("-v").arg(format!("{:.2}", line.volume)).arg(&file);
        let heard = std::fs::write(&file, &sound).map_err(|_| Trouble::NoSound).and_then(|()| self.run(play, engine, line));
        let _ = std::fs::remove_file(&file);
        if heard? { Ok(sound.len()) } else { Err(Trouble::NoSound) }
    }

    /// The voice of macOS itself. It has none of another engine's voices, so it takes its own then.
    fn ask_macos(&self, engine: &Engine, line: &Line) -> Result<usize, Trouble> {
        if !self.say.exists() {
            return Err(Trouble::NotThere);
        }
        if line.silently {
            return Ok(0);
        }
        let voice = line.voice.or(engine.voice.as_deref()).filter(|voice| *voice != "default" && !voice.contains(':') && !voice.starts_with('-'));
        for voice in voice.map(Some).into_iter().chain([None]) {
            let mut say = Command::new(&self.say);
            if let Some(voice) = voice {
                say.arg("-v").arg(voice);
            }
            if let Some(speed) = line.speed {
                say.arg("-r").arg(format!("{:.0}", (175.0 * speed).clamp(90.0, 420.0)));
            }
            // It has no switch for how loud: this is its own word for what follows.
            let loud = if line.volume < 1.0 { format!("[[volm {:.2}]] ", line.volume) } else { String::new() };
            say.arg("--").arg(format!("{loud}{}", line.text));
            if self.run(say, engine, line)? {
                return Ok(0);
            }
        }
        Err(Trouble::NoSound)
    }

    /// Runs what makes the sound until it is over, one line after the other. False: it refused.
    fn run(&self, mut program: Command, engine: &Engine, line: &Line) -> Result<bool, Trouble> {
        let _one = locked(&self.now.playing);
        if self.is_stopped(line) {
            return Err(Trouble::Stopped);
        }
        let _speaking = self.speaking(engine, line);
        let mut child = program.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().map_err(|_| Trouble::NoSound)?;
        loop {
            match child.try_wait() {
                Ok(Some(ended)) => return Ok(ended.success()),
                Ok(None) if self.is_stopped(line) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err(Trouble::Stopped);
                }
                Ok(None) => std::thread::sleep(Duration::from_millis(10)),
                Err(_) => return Err(Trouble::NoSound),
            }
        }
    }

    /// Waits until a line is over that goes on after the server's answer. Its server says them one after the other.
    fn hear_out(&self, left: Duration, line: &Line) -> Result<(), Trouble> {
        let until = {
            let mut over = locked(&self.now.over);
            let begins = over.unwrap_or_else(Instant::now).max(Instant::now());
            *over.insert(begins + left)
        };
        while Instant::now() < until && !left.is_zero() {
            if self.is_stopped(line) {
                return Err(Trouble::Stopped);
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        if self.is_stopped(line) { Err(Trouble::Stopped) } else { Ok(()) }
    }

    /// Until the end of this xdive knows that the voice it hears is its own.
    fn speaking(&self, engine: &Engine, line: &Line) -> Speaking<'_> {
        let voice = line.voice.or(engine.voice.as_deref()).unwrap_or_default();
        self.echo.mark_tts_started_in_voice(voice, line.text, line.takes().as_millis() as u64);
        Speaking(&self.echo)
    }

    /// Nothing is said any more, and what waits isn't said either.
    pub fn stop(&self) {
        self.now.stops.fetch_add(1, Ordering::AcqRel);
        *locked(&self.now.over) = None;
        self.echo.mark_tts_stopped();
        self.tell_servers("/audio/stop", json!({ "fade_out_ms": 55 }));
    }

    /// How loud the line is that somebody says now.
    pub fn set_volume(&self, volume: f64) {
        self.tell_servers("/audio/volume", json!({ "volume": volume }));
    }

    fn tell_servers(&self, path: &str, what: Value) {
        for server in self.engines.iter().filter(|engine| engine.company.is_none()).filter_map(|engine| engine.server.as_ref()) {
            let _ = request(&format!("{server}{path}"), "POST", Some(("application/json", what.to_string().as_bytes())), &[], Duration::from_millis(250));
        }
    }

    /// The voices that can be picked for an AI, each `{id, label, default}`.
    pub fn voices(&self) -> Vec<Value> {
        self.engines.first().map(Engine::voices).unwrap_or_default()
    }

    /// The voice of every line that names none.
    pub fn voice(&self) -> Option<&str> {
        self.engines.first()?.voice.as_deref()
    }

    /// Who gets every line to read. None: they stay on this Mac.
    pub fn company(&self) -> Option<&str> {
        self.engines.first()?.company.as_deref()
    }
}

struct Speaking<'a>(&'a TtsEchoTracker);

impl Drop for Speaking<'_> {
    fn drop(&mut self) {
        self.0.mark_tts_stopped();
    }
}

/// Everybody who can be picked, and what is picked now. All are asked at once.
pub fn offered(all: &Value, settings: &Value) -> (Vec<Value>, Map<String, Value>) {
    let engines: Vec<(Value, Engine)> = rows(all).filter_map(|row| Some((row.clone(), Engine::of(row, &Value::Null)?))).collect();
    let offers: Vec<Value> = ask_all(engines, Duration::from_secs(2), |(_, engine)| engine.is_there().then(|| engine.voices()))
        .into_iter()
        .map(|((row, engine), voices)| {
            let voices = voices.flatten();
            let missing = voices.is_none().then_some(if engine.company.is_none() { "Its server is not running" } else { "Can't be reached" });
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
    let id = text(settings, "tts_engine_id").or(usual(all));
    let now = offers.iter().find(|offer| offer["id"].as_str() == id.as_deref()).cloned().unwrap_or_default();
    let picked = [
        ("tts_engine_id", id),
        ("tts_voice", text(settings, "tts_voice").or(text(&now, "default_voice"))),
        ("tts_tone", text(settings, "tts_tone").or(text(&now, "default_tone"))),
    ];
    (offers, picked.into_iter().map(|(key, value)| (key.to_string(), json!(value))).collect())
}

/// Makes a pick ready to be saved, or says why it can't be picked. It has to be there, and to have that voice and that tone.
pub fn check(pick: &mut Map<String, Value>, all: &Value, settings: &Value, by_person: bool) -> Result<(), String> {
    let asked = |key: &str| pick.get(key).and_then(Value::as_str).map(String::from);
    let (id, voice, tone) = (asked("tts_engine_id"), asked("tts_voice"), asked("tts_tone"));
    if pick.contains_key("tts_engine_id") {
        // What was picked for another engine doesn't fit this one.
        for key in ["tts_voice", "tts_tone"] {
            pick.entry(key).or_insert(Value::Null);
        }
    }
    if id.is_none() && voice.is_none() && tone.is_none() {
        return Ok(());
    }
    let is_new = id.is_some();
    let id = id.or(text(settings, "tts_engine_id")).or(usual(all)).unwrap_or_default();
    let nobody = || format!("Nobody who speaks is called {id}. There is {}.", rows(all).filter_map(|row| row["id"].as_str()).collect::<Vec<_>>().join(", "));
    let row = row_of(all, &id).ok_or_else(nobody)?;
    let engine = Engine::of(row, &Value::Null).ok_or_else(nobody)?;
    let leaves = engine.company.is_some();
    if is_new && !by_person && (leaves || row["requires_explicit_user_pick"] == true) {
        let why = if leaves { ", because what xdive says then leaves this Mac" } else { "" };
        return Err(format!("Only the person can pick this one{why}. Ask them to pick it in Settings."));
    }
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
    Ok(())
}

/// A server of the person's own that speaks, ready to be saved. It is tried first, and nothing is heard of that.
pub fn own_server(row: &Map<String, Value>, all: &Value, by_person: bool) -> Result<Map<String, Value>, String> {
    let row = Value::Object(row.clone());
    let id = text(&row, "id").unwrap_or_default();
    if id.is_empty() || rows(all).any(|other| other["id"] == id && other["is_own"] != true) {
        return Err(format!("'{id}' can't be the id of your own server."));
    }
    let address = own_server_address(&text(&row, "base_url").or(text(&row, "default_base_url")).unwrap_or_default(), by_person)?;
    let mut kept: Map<String, Value> =
        ["id", "label", "model", "default_voice"].iter().filter_map(|key| Some((key.to_string(), Value::String(text(&row, key)?)))).collect();
    kept.insert("default_base_url".to_string(), Value::String(address.clone()));
    let whole = own_row(&kept, all).unwrap_or_default();
    let mut engine = Engine::of(&whole, &Value::Null).ok_or("xdive doesn't know how to ask a server of your own")?;
    if let Some(voice) = best(&[engine.voice.as_deref()], &engine.voices()) {
        kept.insert("default_voice".to_string(), Value::String(voice.clone()));
        engine.voice = Some(voice);
    }
    let line = Line { text: "Hello.", voice: None, volume: 1.0, speed: None, silently: true, stops: 0 };
    let answer = engine.ask(&address, "/audio/speech", &line, Duration::from_secs(20)).map_err(|it| it.trouble);
    match answer.and_then(|sound| kind_of(&sound).ok_or(Trouble::NoSound)) {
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

    /// Engines that only a test knows. The first is the usual one, the last speaks when the picked one can't. "" is macOS itself.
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
        speaker.say = PathBuf::from("/nowhere/say");
        speaker.play = PathBuf::from("/nowhere/play");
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
            let (broken, _) = server_at(HERE, move |_| (status, b"no".to_vec()));
            say(&all(&[("one", &broken), ("two", &two)]), json!({}), "G.");
            assert_eq!(lines(&to_two).pop(), Some(format!("{why}, so you hear another voice. G.")));
        }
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
    fn the_voice_of_macos_speaks_only_when_it_is_picked() {
        let (say, asked) = program("macos", "[ \"$1\" != -v ] || [ \"$2\" = Ann ]");
        let engines = all(&[("one", &nobody()), ("macos", ""), ("two", &nobody())]);
        let speaks = |settings: Value, voice: Option<&str>, silently: bool| {
            let speaker = Speaker { say: say.clone(), ..speaker(&engines, settings, &Arc::default()) };
            speaker.say("Hello.", voice, 0.5, silently).ok
        };
        assert!(!speaks(json!({}), None, false) && !speaks(picked("two"), None, false) && !speaks(picked("gone"), None, false));
        assert!(speaks(picked("macos"), None, true));
        assert_eq!(asked(), "", "nobody picked it, or nobody was to hear it");

        assert!(speaks(json!({ "tts_engine_id": "macos", "tts_voice": "Ann", "speech_rate": 1.2 }), None, false));
        assert!(speaks(picked("macos"), Some("record:voice:one"), false), "another engine's voice is none of its own");
        assert!(speaks(picked("macos"), Some("Ben"), false), "one that it doesn't have isn't either");
        let volume = "[[volm 0.50]] Hello.";
        assert_eq!(asked(), format!("-v Ann -r 210 -- {volume}\n-- {volume}\n-v Ben -- {volume}\n-- {volume}\n"));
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
    fn a_voice_that_a_server_does_not_know_becomes_one_it_has() {
        let has = || json!({ "voices": [{ "id": "record:voice:clive", "name": "Clive", "default": true }, { "id": "record:voice:kokoro-af_heart" }, "plain"] });
        let (one, to_one) = server_at(HERE, move |it| match it.json()["voice"].as_str() {
            _ if it.what == "GET /v1/audio/voices" => (200, has().to_string().into_bytes()),
            Some("record:voice:clive" | "record:voice:kokoro-af_heart") => (200, b"{}".to_vec()),
            _ => (400, b"{\"error\":\"no such voice\"}".to_vec()),
        });
        let engines = all(&[("one", &one)]);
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
        assert_eq!((said.ok, said.why, said.news.is_none(), lines(&to_two).len()), (true, None, true, 0), "nobody else says it either");
        assert_eq!(at("/audio/stop", &to_one), [json!({ "fade_out_ms": 55 })]);
        speaker(&engines, json!({}), &now).set_volume(0.25);
        assert_eq!(at("/audio/volume", &to_one), [json!({ "volume": 0.25 })]);

        // What this Mac says itself comes one after the other. Of two, the second never begins.
        let (say, asked) = program("stopped", "exec sleep 60");
        let engines = all(&[("macos", "")]);
        let speaker = || Speaker { say: say.clone(), ..speaker(&engines, json!({}), &now) };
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

        let pick = |id: &str, by_person: bool| check(&mut picked(id).as_object().unwrap().clone(), &engines, &json!({}), by_person);
        assert!(pick("far", false).unwrap_err().starts_with("Only the person can pick this one"));
        assert_eq!((pick("far", true), pick("off", true)), (Ok(()), Err("I can't reach Off.".to_string())));
        let mine = json!({ "id": "mine", "base_url": far });
        assert!(own_server(mine.as_object().unwrap(), &engines, false).is_err(), "an AI can't send the words there");
        assert!(own_server(mine.as_object().unwrap(), &engines, true).is_ok());
        let offers = offered(&engines, &picked("off")).0;
        let missing = |id: &str| offers.iter().find(|it| it["id"] == id).map(|it| (it["reachable"].clone(), it["missing"].clone())).unwrap();
        assert_eq!((missing("far"), missing("off")), ((json!(true), json!(null)), (json!(false), json!("Can't be reached"))));
        assert_eq!(missing("one"), (json!(false), json!("Its server is not running")));
    }

    #[test]
    fn only_what_is_there_can_be_picked() {
        let (one, _) = server_at(HERE, |_| (200, json!({ "voices": [{ "id": "record:voice:one-ann", "name": "Ann" }, { "id": "record:voice:one-ben", "name": "Ben", "default": true }] }).to_string().into_bytes()));
        let (two, _) = voice();
        let engines = all(&[("one", &one), ("two", &two), ("off", &nobody())]);
        let pick = |what: Value, before: Value| {
            let mut what = what.as_object().unwrap().clone();
            check(&mut what, &engines, &before, false).map(|()| Value::Object(what))
        };
        let nothing = || json!({});
        assert_eq!(pick(picked("one"), nothing()), Ok(json!({ "tts_engine_id": "one", "tts_voice": null, "tts_tone": null })), "another engine has other voices");
        let whole = json!({ "tts_engine_id": "one", "tts_voice": "Cleo", "tts_tone": "normal" });
        assert_eq!(pick(whole, nothing()), Err("ONE has no voice called Cleo.".to_string()));
        assert_eq!(pick(json!({ "tts_voice": "one-ann" }), nothing()), Ok(json!({ "tts_voice": "record:voice:one-ann" })), "of who speaks now");
        assert_eq!(pick(json!({ "tts_voice": "whoever" }), picked("two")), Ok(json!({ "tts_voice": "whoever" })), "TWO doesn't say what it has");
        assert_eq!(pick(json!({ "tts_tone": "happy" }), nothing()), Err("ONE has no tone called happy.".to_string()));
        assert_eq!(pick(picked("off"), nothing()), Err("OFF isn't running on this Mac.".to_string()));
        assert_eq!(pick(picked("three"), nothing()), Err("Nobody who speaks is called three. There is one, two, off.".to_string()));
        assert_eq!(pick(json!({ "tts_engine_id": null }), picked("one")), Ok(json!({ "tts_engine_id": null, "tts_voice": null, "tts_tone": null })));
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
        let add = |row: Value| own_server(row.as_object().unwrap(), &engines, false).map(Value::Object);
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
        assert!(add(json!({ "id": "mine", "base_url": "somewhere" })).unwrap_err().starts_with("base_url is where"));

        // Kept, it speaks like the others, and it never takes the place of one of them.
        let own = json!({ "tts_engines": [kept.unwrap(), { "id": "one", "default_base_url": mine }] });
        let engines = with_own(engines, &own);
        assert_eq!(rows(&engines).map(|row| row["id"].as_str().unwrap()).collect::<Vec<_>>(), ["one", "mine"]);
        assert_ne!(row_of(&engines, "one").unwrap()["default_base_url"], json!(mine));
        assert!(speaker(&engines, picked("mine"), &Arc::default()).say("Hello.", None, 1.0, true).ok);
        assert_eq!(offered(&engines, &picked("mine")).0[1]["is_own"], true);
        let changed = json!({ "id": "mine", "base_url": mine, "default_voice": "ben" });
        assert_eq!(own_server(changed.as_object().unwrap(), &engines, true).unwrap()["default_voice"], "ben", "the person changes their own");
    }

    #[test]
    fn nobody_hears_the_voice_of_macos_who_did_not_pick_it() {
        let all: Value = serde_json::from_str(crate::voice::EMBEDDED_FALLBACK_TTS_ENGINES_JSON).unwrap();
        let speaker = speaker(&all, json!({}), &Arc::default());
        assert!(!speaker.engines.is_empty() && speaker.engines.iter().all(|engine| engine.server.is_some() && engine.company.is_none()), "{:?}", speaker.engines);
        for row in rows(&all) {
            let engine = Engine::of(row, &json!({})).unwrap_or_else(|| panic!("{} can't speak", row["id"]));
            let by_an_ai = check(&mut picked(&engine.id).as_object().unwrap().clone(), &all, &json!({}), false);
            assert_eq!(by_an_ai.is_err_and(|why| why.starts_with("Only the person can pick this one.")), engine.server.is_none(), "{}", engine.id);
        }
        let mine = with_own(all, &json!({ "tts_engines": [{ "id": "mine", "default_base_url": "http://127.0.0.1:9/v1" }] }));
        assert_eq!(Engine::of(row_of(&mine, "mine").unwrap(), &json!({})).unwrap().model.as_deref(), Some("tts-1"));
    }
}
