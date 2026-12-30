//! Who writes down what a person says: the one picked in Settings, or the next one on this Mac when that one can't.
//!
//! The pick is `stt_engine_id` in voice-config.json. It is read for every sentence, so a new pick counts from the next one on. The
//! engines on this Mac stand in `voice-engines.json`; without a pick the first of them that is here hears. The person's own servers
//! stand in custom-voice-engines.json under `stt_engines`. One of those hears only when it is picked, and once it was slow only finished sentences until it is quick again.
//!
//! When nobody can hear, the person reads why.

use crate::endpoint_cfg::{ask_all, is_there, nobody_there, own_server_address, request, your_server_elsewhere, NoAnswer};
use crate::voice::speaks_with::text;
use crate::voice::stt_registry::{PersonalLexicon, SttAdapter, SttHypothesis, SttRegistry};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The longest a server may take for a sentence, and for the ones after it took too long.
const MOST: Duration = Duration::from_secs(20);
const MOST_AFTER_THAT: Duration = Duration::from_secs(3);
/// As long as the quiet that ends a thought. Whoever needs no longer for a sentence, or a twentieth of a long one, has written it down sooner when
/// they are asked in the middle of that quiet than when they are asked after it.
const QUICK: Duration = Duration::from_secs(2);
/// What a server gets for a sentence in any case, before somebody on this Mac begins to write it down as well.
const MOMENT: Duration = Duration::from_millis(500);

/// Somebody who can write down what is said.
#[derive(Clone)]
pub struct Engine {
    id: String,
    name: String,
    languages: Vec<String>,
    /// Whose server it is when it isn't on this Mac. It gets everything the person says.
    company: Option<String>,
    automatic: bool,
    ears: Ears,
}

#[derive(Clone)]
enum Ears {
    OnThisMac(Arc<dyn SttAdapter>),
    Server(Server),
}

/// A server of the person's own, asked the way OpenAI's transcription is.
#[derive(Clone)]
struct Server {
    address: String,
    model: Option<String>,
}

/// Why somebody can't write down what is said.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Trouble {
    NotHere,
    NotThere,
    WantsKey,
    TooSlow,
    NoWords,
}

impl Trouble {
    fn words(self, engine: &Engine) -> String {
        let name = &engine.name;
        match self {
            Self::NotHere => format!("{name} isn't on this Mac yet"),
            Self::NotThere if engine.company.is_some() => format!("I can't reach {name}"),
            Self::NotThere => format!("{name} isn't running on this Mac"),
            Self::WantsKey => format!("{name} wants a key"),
            Self::TooSlow => format!("{name} took too long"),
            Self::NoWords => format!("{name} gave no words"),
        }
    }
}

/// 16 kHz mono as a sound file.
fn wav(pcm_16k: &[i16]) -> Vec<u8> {
    let bytes = pcm_16k.len() as u32 * 2;
    let mut file = Vec::with_capacity(44 + bytes as usize);
    file.extend_from_slice(b"RIFF");
    file.extend_from_slice(&(36 + bytes).to_le_bytes());
    file.extend_from_slice(b"WAVEfmt \x10\0\0\0\x01\0\x01\0");
    file.extend_from_slice(&16_000u32.to_le_bytes());
    file.extend_from_slice(&32_000u32.to_le_bytes());
    file.extend_from_slice(b"\x02\0\x10\0data");
    file.extend_from_slice(&bytes.to_le_bytes());
    file.extend(pcm_16k.iter().flat_map(|sample| sample.to_le_bytes()));
    file
}

impl Server {
    fn write_down(&self, pcm_16k: &[i16], most: Duration) -> Result<String, Trouble> {
        let edge = format!("xdive-{:x}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos());
        let mut form = Vec::new();
        for (name, value) in [("model", self.model.as_deref()), ("response_format", Some("json"))] {
            if let Some(value) = value {
                form.extend(format!("--{edge}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n").into_bytes());
            }
        }
        form.extend(format!("--{edge}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n").into_bytes());
        form.extend(wav(pcm_16k));
        form.extend(format!("\r\n--{edge}--\r\n").into_bytes());
        let kind = format!("multipart/form-data; boundary={edge}");
        let (trouble, why) = match request(&format!("{}/audio/transcriptions", self.address), "POST", Some((&kind, &form)), &[], most) {
            Ok((200..=299, said)) => match serde_json::from_slice::<Value>(&said).ok().and_then(|said| said["text"].as_str().map(|text| text.trim().to_string())) {
                Some(text) => return Ok(text),
                None => (Trouble::NoWords, "an answer without a text".to_string()),
            },
            Ok((status, _)) => (if matches!(status, 401 | 403) { Trouble::WantsKey } else { Trouble::NoWords }, format!("HTTP {status}")),
            Err(NoAnswer::NotThere(why)) => (Trouble::NotThere, why),
            Err(NoAnswer::TooSlow) => (Trouble::TooSlow, format!("nothing within {} s", most.as_secs())),
            Err(NoAnswer::Broke(why)) => (Trouble::NoWords, why),
        };
        eprintln!("[voice] a server wrote nothing down: {trouble:?}, {why}");
        Err(trouble)
    }
}

impl Engine {
    /// A person's own row, with what most servers of that kind take for what it doesn't say.
    fn own(row: &Value, usual: &Value) -> Option<Self> {
        let address = own_server_address(&text(row, "base_url")?).ok()?;
        let id = text(row, "id")?;
        Some(Self {
            name: text(row, "label").unwrap_or_else(|| id.clone()),
            languages: serde_json::from_value(row["languages"].clone()).unwrap_or_default(),
            company: your_server_elsewhere(&address),
            automatic: false,
            ears: Ears::Server(Server { model: text(row, "model").or(text(usual, "model")), address }),
            id,
        })
    }

    fn is_own(&self) -> bool {
        matches!(self.ears, Ears::Server(_))
    }

    pub(super) fn id(&self) -> &str {
        &self.id
    }

    pub(super) fn place(&self) -> &str {
        match &self.ears {
            Ears::OnThisMac(_) => "this Mac",
            Ears::Server(server) => &server.address,
        }
    }

    pub(super) fn model(&self) -> Option<&str> {
        match &self.ears {
            Ears::OnThisMac(_) => None,
            Ears::Server(server) => server.model.as_deref(),
        }
    }

    /// What it lacks to hear now.
    fn missing(&self) -> Option<Trouble> {
        match &self.ears {
            Ears::OnThisMac(ears) => (!ears.is_installed()).then_some(Trouble::NotHere),
            Ears::Server(server) => {
                // Looking up a name can take long, and nobody waits for that.
                let answers = ask_all(vec![server.address.clone()], Duration::from_secs(1), |address| is_there(address));
                (answers[0].1 != Some(true)).then_some(Trouble::NotThere)
            }
        }
    }

    fn write_down(&self, pcm_16k: &[i16], span_start: u64, is_finished: bool, most: Duration) -> Result<Option<SttHypothesis>, Trouble> {
        match &self.ears {
            Ears::OnThisMac(ears) if !ears.is_installed() => Err(Trouble::NotHere),
            Ears::OnThisMac(ears) => ears.feed_chunk(pcm_16k, span_start, !is_finished, is_finished).map_err(|why| {
                eprintln!("[voice] {} wrote nothing down: {why}", self.id);
                Trouble::NoWords
            }),
            Ears::Server(server) => {
                let began = Instant::now();
                let text = server.write_down(pcm_16k, most)?;
                Ok(Some(SttHypothesis::of(&self.id, "server", text, span_start, pcm_16k.len(), true, began)))
            }
        }
    }
}

/// Everybody who can be picked: first the engines on this Mac in the order in which they are asked, then the person's own servers,
/// which never stand in for one of those.
pub fn everybody(registry: &SttRegistry, own: &Value) -> Vec<Engine> {
    let here = registry.engines().into_iter();
    let mut all: Vec<Engine> = here.map(|it| Engine { id: it.id, name: it.name, languages: it.languages, company: None, automatic: true, ears: Ears::OnThisMac(it.ears) }).collect();
    // A server already running on loopback can take a job from the shelf. A
    // misidentified or stopped server must leave the native fallback in place.
    let usual = registry.own_server();
    for row in own["stt_engines"].as_array().into_iter().flatten().filter(|row| row["enabled"] != false) {
        all.extend(Engine::own(row, &usual).filter(|one| all.iter().all(|other| other.id != one.id)));
    }
    if registry.uses_shelf() {
        for row in super::shelf::servers("hear") {
            if let Some(mut engine) = Engine::own(&row, &usual) {
                if all.iter().all(|other| other.id != engine.id) && super::shelf::serves(&row) {
                    engine.automatic = true;
                    all.push(engine);
                }
            }
        }
        all.sort_by_key(|engine| super::shelf::rank("hear", engine.id()));
    }
    all
}

/// How the last try went with whom. Who seems to be there doesn't always hear.
#[derive(Default)]
pub struct Now {
    went_wrong: Mutex<HashMap<String, Trouble>>,
    servers: Mutex<HashMap<String, Known>>,
}

/// What a server's answers have shown about it.
#[derive(Clone, Default)]
struct Known {
    is_slow: bool,
    writes_punctuation: bool,
    /// How long it took the last time, and at its quickest lately.
    took: Duration,
    quickest: Duration,
    /// Since when it has had the questions it hasn't answered yet.
    open: Vec<Instant>,
}

impl Known {
    /// It is late when it takes longer than this: twice the time it needs at its quickest.
    fn usual(&self) -> Duration {
        MOMENT.max(self.quickest * 2)
    }

    fn is_late(&self) -> bool {
        self.open.iter().any(|since| since.elapsed() > self.usual())
    }

    /// How long somebody who talks waits for it before this Mac writes the sentence down as well. When it is late, or was the last time: not at all.
    fn gets(&self) -> Duration {
        if self.is_late() || self.took > self.usual() { Duration::ZERO } else { self.usual() }
    }
}

/// A question to a server. It is over when this goes, however that comes.
struct Asked {
    now: Arc<Now>,
    id: String,
    since: Instant,
}

impl Drop for Asked {
    fn drop(&mut self) {
        self.now.servers().entry(std::mem::take(&mut self.id)).or_default().open.retain(|since| *since != self.since);
    }
}

impl Now {
    fn went_wrong(&self) -> MutexGuard<'_, HashMap<String, Trouble>> {
        self.went_wrong.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Whether somebody is there is looked up each time, so only the rest is kept.
    fn notes(&self, id: &str, trouble: Trouble) {
        if !matches!(trouble, Trouble::NotHere | Trouble::NotThere) {
            self.went_wrong().insert(id.to_string(), trouble);
        }
    }

    fn servers(&self) -> MutexGuard<'_, HashMap<String, Known>> {
        self.servers.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn of(&self, id: &str) -> Known {
        self.servers().get(id).cloned().unwrap_or_default()
    }

    /// One full stop is enough to know that somebody writes them.
    fn learns(&self, id: &str, took: Duration, sound: Duration, wrote: &str) -> bool {
        let mut servers = self.servers();
        let known = servers.entry(id.to_string()).or_default();
        known.is_slow = took > QUICK.max(sound / 20);
        // A server that is slower for good is no longer measured by its best day.
        known.quickest = if known.quickest.is_zero() { took } else { took.min(known.quickest + known.quickest / 20) };
        known.took = took;
        known.writes_punctuation |= wrote.ends_with(['.', '?', '!', '。', '？', '！']);
        known.writes_punctuation
    }

    /// Has a sentence written down by `engine`, and remembers how that went.
    fn asks(&self, engine: &Engine, pcm_16k: &[i16], span_start: u64, is_finished: bool, most: Duration) -> Result<Option<SttHypothesis>, Trouble> {
        let began = Instant::now();
        let mut heard = engine.write_down(pcm_16k, span_start, is_finished, most);
        match &mut heard {
            Ok(None) => {}
            Ok(Some(heard)) => {
                self.went_wrong().remove(&engine.id);
                if engine.is_own() { heard.writes_punctuation = self.learns(&engine.id, began.elapsed(), Duration::from_millis(pcm_16k.len() as u64 / 16), &heard.text); }
            }
            Err(trouble) => {
                if engine.is_own() {
                    let mut servers = self.servers();
                    let known = servers.entry(engine.id.clone()).or_default();
                    (known.is_slow, known.took) = (true, MOST);
                }
                // The finished sentence shows what is wrong with a server. Until then it is asked for nothing else.
                if is_finished || !engine.is_own() { self.notes(&engine.id, *trouble); }
            }
        }
        heard
    }

    /// A server that is late with an answer gets only finished sentences on top. Nobody asks for those again.
    fn begins_to_ask(self: &Arc<Self>, id: &str, is_finished: bool) -> Option<Asked> {
        let mut servers = self.servers();
        let known = servers.entry(id.to_string()).or_default();
        if !is_finished && known.is_late() { return None; }
        let since = Instant::now();
        known.open.push(since);
        Some(Asked { now: Arc::clone(self), id: id.to_string(), since })
    }
}

/// Who hears now.
#[derive(Debug, PartialEq)]
pub struct Hears {
    pub id: Option<String>,
    /// Why it isn't the picked one, or why it is nobody.
    pub why: Option<String>,
}

/// Everybody who may write down a sentence now: the picked one, and then those on this Mac.
pub struct Listener {
    engines: Vec<Engine>,
    is_picked: bool,
    /// Why the first of them isn't the picked one.
    gone: Option<String>,
    now: Arc<Now>,
    words: Arc<PersonalLexicon>,
}

impl Listener {
    pub fn of(all: Vec<Engine>, settings: &Value, now: Arc<Now>, words: Arc<PersonalLexicon>) -> Self {
        let pick = text(settings, "stt_engine_id");
        let (picked, others): (Vec<Engine>, Vec<Engine>) = all.into_iter().partition(|engine| Some(&engine.id) == pick.as_ref());
        Self {
            is_picked: pick.is_some(),
            gone: (pick.is_some() && picked.is_empty()).then(|| "The one you picked isn't there any more".to_string()),
            engines: picked.into_iter().chain(others.into_iter().filter(|engine| engine.automatic)).collect(),
            now,
            words,
        }
    }

    /// Only local recognizers can compare a sound with the names in the room.
    pub(super) fn local_ears(&self) -> Option<&Arc<dyn SttAdapter>> {
        self.engines.iter().find_map(|engine| match &engine.ears {
            Ears::OnThisMac(ears) if ears.is_installed() && !self.now.went_wrong().contains_key(&engine.id) => Some(ears),
            _ => None,
        })
    }

    /// A server is asked about what isn't over yet as long as it is on this Mac and quick. A company's gets no more than it has to.
    fn hears_early(&self, engine: &Engine) -> bool {
        !engine.is_own() || engine.company.is_none() && !self.now.of(&engine.id).is_slow
    }

    pub fn hears_only_what_is_over(&self) -> bool {
        self.engines.first().is_some_and(|engine| !self.hears_early(engine) && self.stands_in_early(engine).is_none())
    }

    /// Who on this Mac may write a sentence down while the server the person picked is still at it: the first one that knows every language that
    /// server was picked for. Where its row names none, nobody can tell, and its words are waited for.
    fn stands_in_for(&self, engine: &Engine) -> Option<&Engine> {
        if !engine.is_own() || engine.languages.is_empty() { return None; }
        let is_well = |here: &&Engine| here.missing().is_none() && !self.now.went_wrong().contains_key(&here.id);
        self.engines.iter().filter(|here| !here.is_own() && engine.languages.iter().all(|one| here.languages.contains(one))).find(is_well)
    }

    /// The words of a pause are often the last ones. Whoever picked a company's server wants those from it, so there nobody stands in early.
    fn stands_in_early(&self, engine: &Engine) -> Option<&Engine> {
        self.stands_in_for(engine).filter(|_| engine.company.is_none())
    }

    /// A server that mostly answers at once can be busy for seconds, and nobody who talks waits for that. After its moment `here` writes the
    /// sentence down as well. The server's answer counts as soon as it comes, and the one from here as soon as it has words.
    fn whoever_is_first(&self, engine: &Engine, here: &Engine, pcm_16k: &[i16], span_start: u64, is_finished: bool, most: Duration) -> Result<Option<SttHypothesis>, Trouble> {
        let (tells, told) = std::sync::mpsc::channel();
        let ask = |whom: &Engine, asked: Option<Asked>| {
            let (now, whom, sound, tells) = (Arc::clone(&self.now), whom.clone(), pcm_16k.to_vec(), tells.clone());
            std::thread::spawn(move || {
                crate::live_pictures::somebody_waits();
                let heard = now.asks(&whom, &sound, span_start, is_finished, most);
                drop(asked);
                // Where somebody stands in, a finished sentence may never get to show what is wrong with it.
                if let Err(trouble) = heard { now.notes(&whom.id, trouble); }
                let _ = tells.send((whom.is_own(), heard));
            });
        };
        let (mut server, mut nothing_here, mut patience) = (Err(Trouble::TooSlow), None, Duration::MAX);
        let gets = self.now.of(&engine.id).gets();
        if let Some(asked) = self.now.begins_to_ask(&engine.id, is_finished) {
            ask(engine, Some(asked));
            match told.recv_timeout(gets) {
                Ok((_, Ok(heard))) => return Ok(heard),
                Ok((_, trouble)) => server = trouble,
                Err(_) => {}
            }
        }
        ask(here, None);
        drop(tells);
        loop {
            match told.recv_timeout(patience) {
                Ok((true, Ok(heard))) => return Ok(heard),
                Ok((true, trouble)) => server = trouble,
                Ok((false, Ok(Some(heard)))) if !is_finished || !heard.text.trim().is_empty() => return Ok(Some(heard)),
                // Quiet words are easily missed, so at the end of a sentence the server gets a little longer.
                Ok((false, Ok(Some(heard)))) => (nothing_here, patience) = (Some(heard), MOST_AFTER_THAT),
                Ok((false, _)) => {}
                Err(_) => return nothing_here.map_or(server, |heard| Ok(Some(heard))),
            }
        }
    }

    /// Nobody was picked and nobody is here: on a new Mac their files are still on their way.
    pub fn waits_for_files(&self) -> bool {
        !self.is_picked && self.engines.iter().all(|engine| engine.missing() == Some(Trouble::NotHere))
    }

    /// The first reason counts. That somebody whom nobody picked isn't here yet is none.
    fn note(&self, why: &mut Option<String>, trouble: Trouble, engine: &Engine) {
        if why.is_none() && (self.is_picked || trouble != Trouble::NotHere) {
            *why = Some(trouble.words(engine));
        }
    }

    fn nobody(why: Option<String>) -> String {
        let why = why.unwrap_or_else(|| "Nothing on this Mac can hear yet".to_string());
        format!("{why}, so I can't write down what you say. You can change that in Settings > Voice.")
    }

    /// Who really writes down what is said.
    pub fn hears(&self) -> Hears {
        self.hears_with(Engine::missing)
    }

    pub(super) fn hears_without_asking(&self, known: &[Value]) -> Hears {
        self.hears_with(|engine| match &engine.ears {
            Ears::OnThisMac(ears) => (!ears.is_installed()).then_some(Trouble::NotHere),
            Ears::Server(server) => known
                .iter()
                .find(|r| r["id"] == engine.id && r["default_base_url"].as_str() == Some(server.address.as_str()))
                .is_some_and(|r| r["missing"].is_string())
                .then_some(Trouble::NotThere),
        })
    }

    fn hears_with(&self, missing_of: impl Fn(&Engine) -> Option<Trouble>) -> Hears {
        let mut why = self.gone.clone();
        for engine in &self.engines {
            match missing_of(engine).or_else(|| self.now.went_wrong().get(&engine.id).copied()) {
                Some(trouble) => self.note(&mut why, trouble, engine),
                None => {
                    let instead = |why| format!("{why}, so {} writes down what you say.", engine.name);
                    return Hears { id: Some(engine.id.clone()), why: why.filter(|_| self.is_picked).map(instead) };
                }
            }
        }
        Hears { id: None, why: Some(Self::nobody(why)) }
    }

    /// Writes it down, in the person's own spelling. None: it isn't finished, and that is too early for whoever hears. An error says in
    /// plain words why nobody could.
    pub fn write_down(&self, pcm_16k: &[i16], span_start: u64, is_finished: bool) -> Result<Option<SttHypothesis>, String> {
        let mut why = self.gone.clone();
        for engine in &self.engines {
            let here = if is_finished { self.stands_in_for(engine) } else { self.stands_in_early(engine) };
            if !is_finished && here.is_none() && !self.hears_early(engine) { return Ok(None); }
            let was_slow = self.now.went_wrong().get(&engine.id) == Some(&Trouble::TooSlow);
            let most = if was_slow || !is_finished { MOST_AFTER_THAT } else { MOST };
            let heard = match here {
                Some(here) => self.whoever_is_first(engine, here, pcm_16k, span_start, is_finished, most),
                None => self.now.asks(engine, pcm_16k, span_start, is_finished, most),
            };
            match heard {
                Ok(None) => return Ok(None),
                Ok(Some(mut heard)) => {
                    heard.text = self.words.apply(&heard.text);
                    return Ok(Some(heard));
                }
                Err(_) if !is_finished && engine.is_own() => return Ok(None),
                Err(trouble) => self.note(&mut why, trouble, engine),
            }
        }
        Err(Self::nobody(why))
    }

    /// Who gets everything the person says. None: it stays on this Mac.
    pub fn company(&self) -> Option<&str> {
        self.engines.first()?.company.as_deref()
    }

    pub fn name(&self) -> Option<&str> {
        Some(self.engines.first()?.name.as_str())
    }
}

/// Everybody who can be picked, for Settings. All are asked at once.
pub fn offered(all: Vec<Engine>) -> Vec<Value> {
    let asked = ask_all(all, Duration::from_secs(2), Engine::missing);
    let row = |(engine, missing): (Engine, Option<Option<Trouble>>)| {
        let missing = missing.unwrap_or(Some(Trouble::NotThere)).map(|trouble| match trouble {
            Trouble::NotHere => "Isn't on this Mac yet",
            _ => nobody_there(engine.company.as_deref()),
        });
        let mut row = json!({
            "id": engine.id,
            "label": engine.name,
            "languages": engine.languages,
            "company": engine.company,
            "missing": missing,
            "installed": missing.is_none(),
            "ready": missing.is_none(),
            "is_own": engine.is_own(),
        });
        if let Ears::Server(server) = engine.ears {
            row["default_base_url"] = json!(server.address);
        }
        row
    };
    asked.into_iter().map(row).collect()
}

/// Rebuilds the list from the latest servers without asking any server again.
pub(super) fn offered_from_known(all: Vec<Engine>, previous: &[Value]) -> Vec<Value> {
    all.into_iter()
        .map(|engine| {
            let is_own = engine.is_own();
            let missing = match &engine.ears {
                Ears::OnThisMac(ears) => (!ears.is_installed()).then(|| "Isn't on this Mac yet".to_string()),
                Ears::Server(server) => previous
                    .iter()
                    .find(|r| r["id"] == engine.id && r["default_base_url"].as_str() == Some(server.address.as_str()))
                    .and_then(|r| r["missing"].as_str().map(String::from)),
            };
            let mut row = json!({
                "id": engine.id,
                "label": engine.name,
                "languages": engine.languages,
                "company": engine.company,
                "missing": missing,
                "installed": missing.is_none(),
                "ready": missing.is_none(),
                "is_own": is_own,
            });
            if let Ears::Server(server) = engine.ears {
                row["default_base_url"] = json!(server.address);
            }
            row
        })
        .collect()
}

/// Says why this one can't be picked. It has to be able to hear now, and it is tried anew.
pub fn check(id: &str, all: &[Engine], now: &Now) -> Result<(), String> {
    let names = || all.iter().map(|engine| engine.id.as_str()).collect::<Vec<_>>().join(", ");
    let engine = all.iter().find(|engine| engine.id == id).ok_or_else(|| format!("Nobody who hears is called {id}. There is {}.", names()))?;
    if let Some(trouble) = engine.missing() {
        return Err(format!("{}.", trouble.words(engine)));
    }
    now.went_wrong().remove(id);
    Ok(())
}

/// A server of one's own that hears, ready to be saved. It is tried first, with a second of silence.
pub fn own_server(row: &Map<String, Value>, registry: &SttRegistry) -> Result<Map<String, Value>, String> {
    for other in ["default_endpoint", "endpoint", "url", "default_base_url"] {
        if row.get(other).is_some_and(|v| !v.is_null()) {
            return Err("Give the address as base_url.".to_string());
        }
    }
    let row = Value::Object(row.clone());
    let id = text(&row, "id").unwrap_or_default();
    if id.is_empty() || registry.engines().iter().any(|other| other.id == id) {
        return Err(format!("'{id}' can't be the id of your own server."));
    }
    let address = own_server_address(&text(&row, "base_url").unwrap_or_default())?;
    let mut kept: Map<String, Value> = ["id", "label", "model"].iter().filter_map(|key| Some((key.to_string(), Value::String(text(&row, key)?)))).collect();
    if let Ok(languages) = serde_json::from_value::<Vec<String>>(row["languages"].clone()) {
        kept.insert("languages".into(), json!(languages));
    }
    kept.insert("base_url".to_string(), Value::String(address.clone()));
    let server = Server { model: text(&row, "model").or(text(&registry.own_server(), "model")), address };
    match server.write_down(&[0; 16_000], MOST) {
        Ok(_) => Ok(kept),
        Err(Trouble::NotThere) if your_server_elsewhere(&server.address).is_some() => Err("I can't reach that address. Is the server on?".to_string()),
        Err(Trouble::NotThere) => Err("Nothing answers at that address. Start the server first.".to_string()),
        Err(Trouble::WantsKey) => Err("That server wants a key. xdive can only hear through one that needs none.".to_string()),
        Err(_) => Err("That server answers, but not with words. xdive asks it at /audio/transcriptions, the way OpenAI's transcription is asked.".to_string()),
    }
}

/// Somebody who hears in tests, so that no test needs a model.
#[cfg(test)]
pub(crate) mod stand_in {
    use super::*;
    use crate::voice::stt_registry::{StreamingCapability, SttMode};

    pub struct Hearer {
        name: &'static str,
        pub is_here: Mutex<bool>,
        pub is_broken: Mutex<bool>,
        /// How long it takes, and that it hears no words.
        pub takes: Mutex<Duration>,
        pub is_deaf: Mutex<bool>,
    }

    impl Hearer {
        /// It writes down its own name and whether the sentence was finished.
        pub fn new(name: &'static str, is_here: bool) -> Arc<Self> {
            Arc::new(Self { name, is_here: Mutex::new(is_here), is_broken: Mutex::default(), takes: Mutex::default(), is_deaf: Mutex::default() })
        }
    }

    impl SttAdapter for Hearer {
        fn engine_id(&self) -> &str {
            self.name
        }
        fn variant_id(&self) -> &str {
            "test"
        }
        fn backend(&self) -> &str {
            "test"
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
        fn feed_chunk(&self, pcm_16k: &[i16], span_start: u64, is_pause_tick: bool, is_final: bool) -> Result<Option<SttHypothesis>, String> {
            assert_ne!(is_pause_tick, is_final);
            if *self.is_broken.lock().unwrap() {
                return Err("it broke".to_string());
            }
            let takes = *self.takes.lock().unwrap();
            std::thread::sleep(takes);
            let text = if *self.is_deaf.lock().unwrap() { String::new() } else { format!("{} heard {}", self.name, if is_final { "it all" } else { "a part" }) };
            Ok(Some(SttHypothesis::of(self.name, "test", text, span_start, pcm_16k.len(), true, Instant::now())))
        }
        fn reset_utterance(&self) {}
        fn is_installed(&self) -> bool {
            *self.is_here.lock().unwrap()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::stand_in::Hearer;
    use super::*;
    use crate::endpoint_cfg::stand_in::{elsewhere, nobody, server_at, Asked, Question};

    const HERE: &str = "127.0.0.1";
    const SAID: &[i16] = &[7; 16_000];

    /// This Mac in a test: two engines, the person's own servers and what they picked.
    struct Mac {
        registry: SttRegistry,
        first: Arc<Hearer>,
        own: Value,
        now: Arc<Now>,
    }

    impl Mac {
        fn with(first: bool, second: bool, own: Value) -> Self {
            let row = |id: &str, name: &str| json!({ "id": id, "display_name": name, "languages": ["en"], "spdx_license": "MIT", "runtime_variants": [{ "variant_id": "a", "backend": "onnx_asr" }] });
            let data = json!({
                "stt_selection_policy": { "role_defaults": { "live_verbatim": ["first", "second"] } },
                "own_stt_server": { "model": "some-model" },
                "stt_engines": [row("second", "Second"), row("first", "First")],
            });
            let registry = SttRegistry::load_from_json_str(&data.to_string()).unwrap();
            registry.set_lexicon_path(std::env::temp_dir().join("xdive-no-such-words.json"));
            let (first, second) = (Hearer::new("first", first), Hearer::new("second", second));
            registry.stand_in("first", first.clone());
            registry.stand_in("second", second);
            Self { registry, first, own: json!({ "stt_engines": own }), now: Arc::default() }
        }

        fn all(&self) -> Vec<Engine> {
            everybody(&self.registry, &self.own)
        }

        fn listener(&self, pick: &str) -> Listener {
            Listener::of(self.all(), &json!({ "stt_engine_id": pick }), Arc::clone(&self.now), Arc::clone(self.registry.lexicon()))
        }

        fn writes(&self, pick: &str) -> Result<String, String> {
            self.listener(pick).write_down(SAID, 0, true).map(|heard| heard.unwrap().text)
        }

        fn hears(&self, pick: &str) -> (Option<String>, String) {
            let hears = self.listener(pick).hears();
            (hears.id, hears.why.unwrap_or_default())
        }
    }

    fn mine(url: &str) -> Value {
        json!([{ "id": "mine", "label": "Mine", "base_url": url }])
    }

    fn by(id: &str, why: &str) -> (Option<String>, String) {
        (Some(id.to_string()), why.to_string())
    }

    #[test]
    fn fluidaudio_coreml_ane_bridge_transcribes_or_falls_back_cleanly() {
        use crate::voice::stt_registry::{FluidAudioCoreMlAdapter, StreamingCapability};

        let mac = Mac::with(false, true, json!([]));
        let missing = FluidAudioCoreMlAdapter::new("first".into(), "coreml_ane_fluidaudio".into(), vec![], StreamingCapability::default());
        mac.registry.stand_in("first", Arc::new(missing));
        let heard = mac.listener("first").write_down(SAID, 0, true).unwrap().unwrap();
        assert_eq!(heard.text, "second heard it all");
        assert_eq!(heard.span_end_sample, 16_000);
        mac.registry.stand_in("second", Hearer::new("second", false));
        assert!(mac.writes("first").is_err());

        let real = SttRegistry::load_from_json_str(crate::voice::EMBEDDED_FALLBACK_VOICE_ENGINES_JSON).unwrap();
        let ultra = real.engines().into_iter().find(|engine| engine.id == "parakeet-ultra").unwrap();
        if ultra.ears.is_installed() {
            assert_eq!(ultra.ears.feed_chunk(&[0; 16_000], 0, false, true).unwrap().unwrap().span_end_sample, 16_000);
        }
    }

    #[test]
    fn swapping_active_engine_changes_mode_with_zero_code_change() {
        use crate::voice::stt_registry::SttMode;
        let mut data: Value = serde_json::from_str(crate::voice::EMBEDDED_FALLBACK_VOICE_ENGINES_JSON).unwrap();
        let mut preview = data["stt_engines"][0].clone();
        preview["id"] = json!("preview");
        preview["streaming_capability"]["authoritative_for_commit"] = json!(false);
        data["stt_engines"].as_array_mut().unwrap().push(preview);
        let registry = SttRegistry::load_from_json_str(&data.to_string()).unwrap();
        let all = everybody(&registry, &Value::Null);
        assert!(check("preview", &all, &Now::default()).is_err());
        let default_pick = if cfg!(target_os = "macos") {
            ("fluidaudio_coreml", "coreml_ane_fluidaudio")
        } else {
            ("onnx_asr", "onnx_int8")
        };
        for (pick, backend, variant) in [("", default_pick.0, default_pick.1), ("parakeet-tdt-0.6b-v3", "onnx_asr", "onnx_int8")] {
            let listener = Listener::of(all.clone(), &json!({ "stt_engine_id": pick }), Arc::default(), Arc::clone(registry.lexicon()));
            let Ears::OnThisMac(ears) = &listener.engines[0].ears else { panic!("expected local recognition") };
            assert_eq!((ears.backend(), ears.variant_id()), (backend, variant));
            assert!(matches!(ears.mode(), SttMode::EarlyPauseWindowed { .. }));
        }
    }

    #[test]
    fn a_pick_counts_from_the_next_sentence_on() {
        let mac = Mac::with(true, true, json!([]));
        assert_eq!((mac.writes("").unwrap().as_str(), mac.hears("")), ("first heard it all", by("first", "")));
        assert_eq!((mac.writes("second").unwrap().as_str(), mac.hears("second")), ("second heard it all", by("second", "")));
        let so_far = mac.listener("second").write_down(SAID, 5, false).unwrap().unwrap();
        assert_eq!((so_far.text.as_str(), so_far.span_start_sample), ("second heard a part", 5));
    }

    #[test]
    fn when_the_picked_one_can_not_hear_the_next_one_does_and_it_says_why() {
        let mac = Mac::with(true, true, mine(&nobody()));
        *mac.first.is_here.lock().unwrap() = false;
        assert_eq!(mac.writes("first").unwrap(), "second heard it all");
        assert_eq!(mac.hears("first"), by("second", "First isn't on this Mac yet, so Second writes down what you say."));
        assert_eq!(mac.hears(""), by("second", ""), "nobody picked the first one");
        // It counts as soon as it is here.
        *mac.first.is_here.lock().unwrap() = true;
        assert_eq!(mac.hears("first"), by("first", ""));

        // It is here and still gives no words. That is known after the first try, and forgotten when it hears again.
        *mac.first.is_broken.lock().unwrap() = true;
        assert_eq!(mac.writes("first").unwrap(), "second heard it all");
        assert_eq!(mac.hears("first"), by("second", "First gave no words, so Second writes down what you say."));
        *mac.first.is_broken.lock().unwrap() = false;
        assert_eq!(mac.writes("first").unwrap(), "first heard it all");
        assert_eq!(mac.hears("first"), by("first", ""));

        assert_eq!(mac.writes("mine").unwrap(), "first heard it all");
        assert_eq!(mac.hears("mine"), by("first", "Mine isn't running on this Mac, so First writes down what you say."));
        assert_eq!(mac.hears("gone"), by("first", "The one you picked isn't there any more, so First writes down what you say."));
    }

    #[test]
    fn when_nobody_can_hear_the_person_reads_why() {
        let mac = Mac::with(false, false, mine(&nobody()));
        let end = ", so I can't write down what you say. You can change that in Settings > Voice.";
        for (pick, why) in [("", "Nothing on this Mac can hear yet"), ("second", "Second isn't on this Mac yet"), ("mine", "Mine isn't running on this Mac")] {
            let why = format!("{why}{end}");
            assert_eq!(mac.hears(pick), (None, why.clone()));
            assert_eq!(mac.writes(pick), Err(why));
        }
    }

    #[test]
    fn an_own_server_hears_a_finished_sentence() {
        let (url, asked) = server_at(HERE, |_| (200, br#"{ "text": " hello there\n" }"#.to_vec()));
        let mac = Mac::with(true, true, mine(&url));
        assert_eq!(mac.hears("mine"), by("mine", ""));
        assert_eq!(mac.writes("mine").unwrap(), "hello there");
        // Nobody else sends it anything.
        assert_eq!(mac.writes("").unwrap(), "first heard it all");

        let asked = asked.lock().unwrap();
        assert_eq!(asked.iter().map(|it| it.what.as_str()).collect::<Vec<_>>(), ["POST /v1/audio/transcriptions"]);
        let body = &asked[0].body;
        let fields = String::from_utf8_lossy(body);
        assert!(fields.contains("name=\"model\"\r\n\r\nsome-model\r\n") && fields.contains("name=\"response_format\"\r\n\r\njson\r\n"), "{}", &fields[..300]);
        let sound = &body[body.windows(4).position(|part| part == b"RIFF").unwrap()..];
        let number = |at: usize| u32::from_le_bytes(sound[at..at + 4].try_into().unwrap());
        assert_eq!((&sound[8..16], &sound[36..40]), (&b"WAVEfmt "[..], &b"data"[..]));
        assert_eq!((number(4), number(24), number(28), number(40)), (32_036, 16_000, 32_000, 32_000));
        assert_eq!((&sound[44..48], &sound[44 + 32_000..44 + 32_004]), (&[7, 0, 7, 0][..], &b"\r\n--"[..]));
    }

    /// How long the server of this test takes for each question, and what it writes: `None` breaks.
    fn asked_early(says: impl Fn(usize) -> (Duration, Option<&'static str>) + Send + Sync + 'static, host: &str) -> (Mac, Asked) {
        let count = std::sync::atomic::AtomicUsize::new(0);
        let (url, asked) = server_at(host, move |_| {
            let (takes, text) = says(count.fetch_add(1, std::sync::atomic::Ordering::SeqCst));
            std::thread::sleep(takes);
            text.map_or((500, Vec::new()), |text| (200, json!({ "text": text }).to_string().into_bytes()))
        });
        (Mac::with(true, true, mine(&url)), asked)
    }

    #[test]
    fn a_quick_server_on_this_mac_hears_what_is_not_over_yet() {
        let early = |mac: &Mac| mac.listener("mine").write_down(SAID, 0, false).unwrap().map(|heard| (heard.text, heard.writes_punctuation));
        // Once it was slow, it is left alone in the middle of a thought.
        let (mac, asked) = asked_early(|n| (if n == 1 { QUICK + Duration::from_millis(200) } else { Duration::ZERO }, Some(["Low tide", "The slow one.", "Low tide"][n.min(2)])), HERE);
        assert_eq!((mac.listener("mine").hears_only_what_is_over(), early(&mac)), (false, Some(("Low tide".to_string(), false))));
        assert_eq!((early(&mac), early(&mac)), (Some(("The slow one.".to_string(), true)), None));
        assert_eq!((asked.lock().unwrap().len(), mac.listener("mine").hears_only_what_is_over()), (2, true));
        // It has written a full stop before, so one that is missing now says something.
        mac.writes("mine").unwrap();
        assert_eq!((early(&mac), mac.listener("mine").hears_only_what_is_over()), (Some(("Low tide".to_string(), true)), false));
        // One early look that goes wrong is no reason to pick somebody else.
        let (mac, _) = asked_early(|n| (Duration::ZERO, (n != 1).then_some("Low tide")), HERE);
        mac.writes("mine").unwrap();
        assert_eq!((early(&mac), early(&mac), mac.hears("mine")), (None, None, by("mine", "")));
        assert_eq!((mac.writes("mine").unwrap().as_str(), early(&mac)), ("Low tide", Some(("Low tide".to_string(), false))));
        // Whoever isn't on this Mac gets no more than it has to.
        let Some(host) = elsewhere() else { return };
        let (mac, asked) = asked_early(|_| (Duration::ZERO, Some("Low tide")), &host);
        mac.writes("mine").unwrap();
        assert_eq!((early(&mac), asked.lock().unwrap().len()), (None, 1));
    }

    /// Everybody who talks waits for the words, so this goes by the clock.
    fn how_long<T>(it: impl FnOnce() -> T) -> (T, Duration) {
        let began = Instant::now();
        (it(), began.elapsed())
    }

    /// The same, and this Mac knows every language it was picked for.
    fn stood_in_for(says: impl Fn(usize) -> (Duration, Option<&'static str>) + Send + Sync + 'static) -> (Mac, Asked) {
        let (mut mac, asked) = asked_early(says, HERE);
        mac.own["stt_engines"][0]["languages"] = json!(["en"]);
        (mac, asked)
    }

    impl Mac {
        fn looks(&self, is_finished: bool) -> (String, Duration) {
            how_long(|| self.listener("mine").write_down(SAID, 0, is_finished).unwrap().unwrap().text)
        }
    }

    #[test]
    fn nobody_who_talks_waits_for_a_server_that_is_busy() {
        // Quick at first, then busy for longer than anybody waits, then quick again.
        let busy = MOMENT * 5;
        let (mac, asked) = stood_in_for(move |n| (if n == 1 { busy } else { Duration::ZERO }, Some("Low tide")));
        assert_eq!(mac.looks(false).0, "Low tide");
        // It gets its moment. Then this Mac writes the words down.
        let (words, took) = mac.looks(false);
        assert_eq!(words, "first heard a part");
        assert!(took >= MOMENT && took < MOMENT * 2, "{took:?}");
        // As long as it is late it gets no other moment, and only finished sentences on top.
        for (is_finished, words, count) in [(false, "first heard a part", 2), (true, "first heard it all", 3)] {
            let (heard, took) = mac.looks(is_finished);
            assert!(heard == words || is_finished && heard == "Low tide", "{heard}");
            assert!(took < MOMENT, "{took:?}");
            std::thread::sleep(MOMENT / 5);
            assert_eq!(asked.lock().unwrap().len(), count);
        }
        assert_eq!((mac.hears("mine"), mac.listener("mine").hears_only_what_is_over()), (by("mine", ""), false));
        // It is heard again as soon as it is quick.
        std::thread::sleep(busy);
        mac.looks(true);
        std::thread::sleep(MOMENT);
        assert_eq!((mac.looks(true).0.as_str(), asked.lock().unwrap().len()), ("Low tide", 5));
    }

    #[test]
    fn quiet_words_nobody_here_made_out_are_waited_for() {
        // Quick once, a little late twice, and then it says nothing at all.
        let (mac, _) = stood_in_for(|n| ([Duration::ZERO, MOMENT * 2, MOMENT * 2, MOST_AFTER_THAT * 3][n.min(3)], Some("Low tide")));
        *mac.first.is_deaf.lock().unwrap() = true;
        assert_eq!([mac.looks(true).0, mac.looks(true).0], ["Low tide", "Low tide"]);
        // In the middle of a thought nothing is lost by it, so there nobody waits.
        let (words, took) = mac.looks(false);
        assert!(words.is_empty() && took < MOMENT, "{words} {took:?}");
        std::thread::sleep(MOMENT * 3);
        let (words, took) = mac.looks(true);
        assert!(words.is_empty() && took >= MOST_AFTER_THAT && took < MOST_AFTER_THAT + MOMENT * 2, "{words} {took:?}");
    }

    #[test]
    fn whoever_has_the_words_first_is_heard() {
        // While the one here is still loading, the server that was a little late has them.
        let (mac, _) = stood_in_for(|_| (MOMENT * 2, Some("Low tide")));
        *mac.first.takes.lock().unwrap() = MOMENT * 8;
        let (words, took) = mac.looks(true);
        assert_eq!(words, "Low tide");
        assert!(took < MOMENT * 5, "{took:?}");
    }

    #[test]
    fn a_failure_says_nothing_about_how_long_a_server_takes() {
        let busy = MOMENT * 5;
        let (mac, _) = stood_in_for(move |n| (if n == 0 { Duration::ZERO } else { busy }, (n > 0).then_some("Low tide")));
        assert_eq!(mac.looks(false).0, "first heard a part");
        // Here finished sentences may never show what is wrong with it, so Settings say it now.
        assert_eq!(mac.hears("mine"), by("first", "Mine gave no words, so First writes down what you say."));
        let (words, took) = mac.looks(true);
        assert_eq!(words, "first heard it all");
        assert!(took < MOMENT, "{took:?}");
        std::thread::sleep(busy + MOMENT);
        assert_eq!(mac.hears("mine"), by("mine", ""));
        // A question is over when whoever asked it is gone, also when that broke off in the middle.
        assert!(mac.now.of("mine").open.is_empty());
        let asked = mac.now.begins_to_ask("mine", false);
        assert_eq!((asked.is_some(), mac.now.of("mine").open.len()), (true, 1));
        drop(asked);
        assert!(mac.now.of("mine").open.is_empty());
    }

    #[test]
    fn somebody_here_stands_in_only_for_languages_they_know() {
        for (languages, words) in [(json!(["en"]), "first heard it all"), (json!(["en", "vi"]), "Xin chào"), (json!(null), "Xin chào")] {
            let (mut mac, _) = asked_early(|_| (MOMENT * 2, Some("Xin chào")), HERE);
            mac.own["stt_engines"][0]["languages"] = languages.clone();
            assert_eq!(mac.writes("mine").unwrap(), words, "{languages}");
        }
        // A company's server is asked when a sentence is over, and nobody writes it down before that in its place.
        let Some(host) = elsewhere() else { return };
        let (mut mac, asked) = asked_early(|_| (Duration::ZERO, Some("Low tide")), &host);
        mac.own["stt_engines"][0]["languages"] = json!(["en"]);
        assert!(mac.listener("mine").hears_only_what_is_over() && mac.listener("mine").write_down(SAID, 0, false).unwrap().is_none());
        assert_eq!((mac.writes("mine").unwrap().as_str(), asked.lock().unwrap().len()), ("Low tide", 1));
    }

    #[test]
    fn a_server_that_always_takes_its_time_still_counts() {
        let (mac, _) = stood_in_for(|_| (MOMENT + Duration::from_millis(300), Some("Low tide")));
        // Nothing is known about it yet, so somebody here has the first sentence.
        assert_eq!(mac.writes("mine").unwrap(), "first heard it all");
        std::thread::sleep(MOMENT);
        assert_eq!(mac.writes("mine").unwrap(), "Low tide");
        // Also when a sentence is over before it has answered what it was asked in the middle of it.
        std::thread::scope(|both| {
            both.spawn(|| mac.looks(false));
            std::thread::sleep(MOMENT / 5);
            assert_eq!(mac.looks(true).0, "Low tide");
        });
    }

    #[test]
    fn a_server_that_gives_no_words_leaves_the_sentence_to_somebody_here() {
        for (status, answer, why) in [(401, "", "Mine wants a key"), (500, "", "Mine gave no words"), (200, "<html>", "Mine gave no words"), (200, "{}", "Mine gave no words")] {
            let mac = Mac::with(true, true, mine(&server_at(HERE, move |_| (status, answer.as_bytes().to_vec())).0));
            assert_eq!(mac.writes("mine").unwrap(), "first heard it all");
            assert_eq!(mac.hears("mine"), by("first", &format!("{why}, so First writes down what you say.")));
            // Whoever picks it again wants it tried again.
            assert!(check("mine", &mac.all(), &mac.now).is_ok());
            assert_eq!(mac.hears("mine"), by("mine", ""));
        }
    }

    #[test]
    fn a_server_that_was_too_slow_once_holds_nobody_up_again() {
        let slow = server_at(HERE, |_| {
            std::thread::sleep(MOST_AFTER_THAT + Duration::from_secs(1));
            (200, br#"{ "text": "slow" }"#.to_vec())
        });
        let mac = Mac::with(true, true, mine(&slow.0));
        assert_eq!(mac.writes("mine").unwrap(), "slow");
        mac.now.went_wrong().insert("mine".to_string(), Trouble::TooSlow);
        let began = Instant::now();
        assert_eq!(mac.writes("mine").unwrap(), "first heard it all");
        assert!(began.elapsed() < MOST_AFTER_THAT + Duration::from_secs(1));
        assert_eq!(mac.hears("mine"), by("first", "Mine took too long, so First writes down what you say."));
    }

    #[test]
    fn settings_see_who_can_hear_and_what_the_others_lack() {
        let (url, _) = server_at(HERE, |_| (200, Vec::new()));
        let own = json!([
            { "id": "mine", "label": "Mine", "base_url": url },
            { "id": "off", "base_url": nobody() },
            { "id": "first", "label": "Not me", "base_url": url },
            { "id": "away", "base_url": url, "enabled": false },
        ]);
        let mac = Mac::with(true, false, own);
        let rows = offered(mac.all());
        assert_eq!(rows[2]["default_base_url"], url);
        assert_eq!(rows[0], json!({ "id": "first", "label": "First", "languages": ["en"], "company": null, "missing": null, "installed": true, "ready": true, "is_own": false }));
        let short: Vec<_> = rows.iter().map(|row| (row["id"].as_str().unwrap(), row["missing"].as_str(), row["ready"] == true, row["is_own"] == true)).collect();
        assert_eq!(short, [("first", None, true, false), ("second", Some("Isn't on this Mac yet"), false, false), ("mine", None, true, true), ("off", Some("Isn't running"), false, true)]);

        for (id, why) in [("second", "Second isn't on this Mac yet."), ("off", "off isn't running on this Mac."), ("nope", "Nobody who hears is called nope. There is first, second, mine, off.")] {
            assert_eq!(check(id, &mac.all(), &mac.now).unwrap_err(), why);
        }
        assert!(check("mine", &mac.all(), &mac.now).is_ok());
    }

    #[test]
    fn a_server_elsewhere_can_be_picked_and_names_where_voice_goes() {
        let Some(host) = elsewhere() else { return };
        let url = server_at(&host, |_| (200, br#"{ "text": "far" }"#.to_vec())).0;
        let mac = Mac::with(true, true, mine(&url));
        assert!(check("mine", &mac.all(), &mac.now).is_ok());
        assert!(own_server(json!({ "id": "other", "base_url": url }).as_object().unwrap(), &mac.registry).is_ok());
        let whose = format!("your server at {host}");
        assert_eq!((mac.listener("mine").company(), mac.listener("").company()), (Some(whose.as_str()), None));
        assert_eq!(offered(mac.all())[2]["company"], whose);
    }

    #[test]
    fn a_server_that_does_not_hear_can_not_be_added() {
        let registry = Mac::with(false, false, json!([])).registry;
        let add = |id: &str, url: &str| own_server(json!({ "id": id, "label": "Mine", "base_url": url, "spdx_license": "x" }).as_object().unwrap(), &registry);
        let (good, asked) = server_at(HERE, |it: &Question| if it.what.ends_with("/audio/transcriptions") { (200, br#"{ "text": "" }"#.to_vec()) } else { (404, Vec::new()) });
        assert_eq!(Value::Object(add("mine", &good).unwrap()), json!({ "id": "mine", "label": "Mine", "base_url": good }));
        assert!(asked.lock().unwrap()[0].body.len() > 32_000, "it is tried with a second of silence");
        for (status, answer, why) in [
            (401, "{}", "That server wants a key."),
            (404, "", "That server answers, but not with words."),
            (200, "fine", "That server answers, but not with words."),
            (200, r#"{ "error": "x" }"#, "That server answers, but not with words."),
        ] {
            let refused = add("mine", &server_at(HERE, move |_| (status, answer.as_bytes().to_vec())).0).unwrap_err();
            assert!(refused.starts_with(why), "{refused}");
        }
        assert_eq!(add("mine", &nobody()).unwrap_err(), "Nothing answers at that address. Start the server first.");
        assert_eq!(add("first", &good).unwrap_err(), "'first' can't be the id of your own server.");
        assert!(add("mine", "").is_err());
    }
}
