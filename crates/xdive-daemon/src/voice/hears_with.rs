//! Who writes down what a person says: the one picked in Settings, or the next one on this Mac when that one can't.
//!
//! The pick is `stt_engine_id` in voice-config.json. It is read for every sentence, so a new pick counts from the next one on. The
//! engines on this Mac stand in `voice-engines.json`; without a pick the first of them that is here hears. The person's own servers
//! stand in custom-voice-engines.json under `stt_engines`. One of those hears only when it is picked, and only finished sentences.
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

/// Somebody who can write down what is said.
#[derive(Clone)]
pub struct Engine {
    id: String,
    name: String,
    languages: Vec<String>,
    /// Whose server it is when it isn't on this Mac. It gets everything the person says.
    company: Option<String>,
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
            Ears::Server(_) if !is_finished => Ok(None),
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
    let mut all: Vec<Engine> = here.map(|it| Engine { id: it.id, name: it.name, languages: it.languages, company: None, ears: Ears::OnThisMac(it.ears) }).collect();
    let usual = registry.own_server();
    for row in own["stt_engines"].as_array().into_iter().flatten().filter(|row| row["enabled"] != false) {
        all.extend(Engine::own(row, &usual).filter(|one| all.iter().all(|other| other.id != one.id)));
    }
    all
}

/// What went wrong with whom at the last try. Who seems to be there doesn't always hear.
#[derive(Default)]
pub struct Now {
    went_wrong: Mutex<HashMap<String, Trouble>>,
}

impl Now {
    fn went_wrong(&self) -> MutexGuard<'_, HashMap<String, Trouble>> {
        self.went_wrong.lock().unwrap_or_else(|e| e.into_inner())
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
            engines: picked.into_iter().chain(others.into_iter().filter(|engine| !engine.is_own())).collect(),
            now,
            words,
        }
    }

    /// Only local recognizers can compare a sound with the names in the room.
    pub(super) fn local_ears(&self) -> Option<&dyn SttAdapter> {
        self.engines.iter().find_map(|engine| match &engine.ears {
            Ears::OnThisMac(ears) if ears.is_installed() && !self.now.went_wrong().contains_key(&engine.id) => Some(ears.as_ref()),
            _ => None,
        })
    }

    /// A server writes down only what is over.
    pub fn hears_only_what_is_over(&self) -> bool {
        self.engines.first().is_some_and(Engine::is_own)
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
            let was_slow = self.now.went_wrong().get(&engine.id) == Some(&Trouble::TooSlow);
            match engine.write_down(pcm_16k, span_start, is_finished, if was_slow { MOST_AFTER_THAT } else { MOST }) {
                Ok(None) => return Ok(None),
                Ok(Some(mut heard)) => {
                    self.now.went_wrong().remove(&engine.id);
                    heard.text = self.words.apply(&heard.text);
                    return Ok(Some(heard));
                }
                Err(trouble) => {
                    // Whether it is there is looked up each time, so only the rest is kept.
                    if !matches!(trouble, Trouble::NotHere | Trouble::NotThere) {
                        self.now.went_wrong().insert(engine.id.clone(), trouble);
                    }
                    self.note(&mut why, trouble, engine);
                }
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
    }

    impl Hearer {
        /// It writes down its own name and whether the sentence was finished.
        pub fn new(name: &'static str, is_here: bool) -> Arc<Self> {
            Arc::new(Self { name, is_here: Mutex::new(is_here), is_broken: Mutex::new(false) })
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
            let text = format!("{} heard {}", self.name, if is_final { "it all" } else { "a part" });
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
    use crate::endpoint_cfg::stand_in::{elsewhere, nobody, server_at, Question};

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
        for (pick, backend, variant) in [("", "fluidaudio_coreml", "coreml_ane_fluidaudio"), ("parakeet-tdt-0.6b-v3", "onnx_asr", "onnx_int8")] {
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
    fn an_own_server_hears_a_finished_sentence_and_nothing_before() {
        let (url, asked) = server_at(HERE, |_| (200, br#"{ "text": " hello there\n" }"#.to_vec()));
        let mac = Mac::with(true, true, mine(&url));
        assert!(mac.listener("mine").write_down(SAID, 0, false).unwrap().is_none());
        assert!(asked.lock().unwrap().is_empty());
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
