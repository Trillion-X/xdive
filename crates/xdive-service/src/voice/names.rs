//! How the ears write each name. They have never seen most of our names, so Kero becomes "Cairo", again and again in the same few ways.
//! So a voice of xDive says every new name into memory, the ears write down what they hear, and from then on that counts as the name too.
//! Nothing is played, and nobody has to record anything.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::state::ServiceState;

/// A name sounds different at the beginning and at the end, and from another mouth.
const SAYS: [(&str, &str); 2] = [("", ", how far are you?"), ("What do you think, ", "?")];

/// Three mouths that are as different as a list of voices tells: the usual one, one of the other sex, and one more. Where nobody
/// knows the voices, only the usual one.
fn mouths(offered: &[Value]) -> Vec<Option<&str>> {
    let Some(usual) = offered.iter().find(|voice| voice["default"] == true).or(offered.first()) else { return vec![None] };
    let mut mouths = vec![usual];
    mouths.extend(offered.iter().find(|voice| voice["sex"].is_string() && voice["sex"] != usual["sex"]));
    let more: Vec<&Value> = offered.iter().filter(|voice| !mouths.contains(voice)).take(3 - mouths.len()).collect();
    mouths.extend(more);
    mouths.iter().map(|voice| voice["id"].as_str()).collect()
}

/// How the ears write a name when these mouths say it. `hears` is what they write for a line. A mouth that fails says nothing more,
/// neither this name nor the next one, and what it said of this one doesn't count. None when all failed: then the name isn't learned.
fn ways_of<'a>(name: &str, mouths: &mut Vec<Option<&'a str>>, mut hears: impl FnMut(&str, Option<&'a str>) -> Option<String>) -> Option<Vec<String>> {
    let mut ways: Vec<String> = Vec::new();
    mouths.retain(|voice| {
        let lines: Option<Vec<String>> = SAYS.iter().map(|(before, after)| hears(&format!("{before}{name}{after}"), *voice)).collect();
        for (line, (before, after)) in lines.iter().flatten().zip(SAYS) {
            ways.extend(between(line, before, after).filter(|way| !ways.contains(way)));
        }
        lines.is_some()
    });
    (!mouths.is_empty()).then_some(ways)
}

/// How far a name may be behind what the ears wrote, as a natural logarithm. Measured on December 27, 2026 with 30 names and twelve voices: said alone,
/// 322 of 360 reach the right one instead of 276. Of 360 ordinary words 57 call somebody instead of 55. "True" said for itself is 7 behind and more.
const AS_LIKELY: f32 = 6.0;

/// How long anybody waits to learn whether "yes" was a name. It takes a tenth of a second, but seconds on a busy Mac or while these ears wake.
const AT_MOST: Duration = Duration::from_millis(400);

/// By the ears that wrote it, and by name.
type Heard = BTreeMap<String, BTreeMap<String, Vec<String>>>;

#[derive(Default)]
pub struct Names {
    heard: Mutex<Option<Heard>>,
    listens: AtomicBool,
    /// Since when somebody finds out whether the last short word was a name.
    asks: Asks,
}

type Asks = Arc<Mutex<Option<Instant>>>;

/// As long as this is there, somebody finds out about a name.
struct Asking(Asks);

impl Asking {
    /// Once whoever asks now has the answer. Nobody gets in line behind one that takes too long.
    fn begins(asks: &Asks) -> Option<Self> {
        loop {
            let mut since = asks.lock().unwrap_or_else(|held| held.into_inner());
            match *since {
                None => { *since = Some(Instant::now()); return Some(Self(Arc::clone(asks))) }
                Some(since) if since.elapsed() >= AT_MOST => return None,
                Some(_) => {}
            }
            drop(since);
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

impl Drop for Asking {
    fn drop(&mut self) {
        *self.0.lock().unwrap_or_else(|held| held.into_inner()) = None;
    }
}

fn file() -> PathBuf {
    PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".xdive").join("names-as-heard.json")
}

/// A name the ears never made out is in here with nothing beside it until xDive starts again, so it isn't tried after every sentence.
fn read(file: &[u8]) -> Heard {
    let mut heard: Heard = serde_json::from_slice(file).unwrap_or_default();
    heard.values_mut().for_each(|names| names.retain(|_, ways| !ways.is_empty()));
    heard
}

fn words(text: &str) -> Vec<String> {
    text.split(|c: char| !c.is_alphanumeric() && c != '\'').filter(|word| !word.is_empty()).map(str::to_lowercase).collect()
}

/// What the ears wrote where the name was said.
fn between(line: &str, before: &str, after: &str) -> Option<String> {
    let (line, before, after) = (words(line), words(before), words(after));
    let name = line.strip_prefix(before.as_slice())?.strip_suffix(after.as_slice())?;
    (1..=3).contains(&name.len()).then(|| name.join(" "))
}

impl Names {
    fn heard(&self) -> MutexGuard<'_, Option<Heard>> {
        let mut heard = self.heard.lock().unwrap_or_else(|held| held.into_inner());
        if heard.is_none() {
            let file = if cfg!(test) { None } else { std::fs::read(file()).ok() };
            *heard = Some(read(&file.unwrap_or_default()));
        }
        heard
    }

    /// The ways in which the ears have written this name, whichever ears it were.
    pub fn as_heard(&self, name: &str) -> Vec<String> {
        self.heard().iter().flat_map(BTreeMap::values).filter_map(|names| names.get(name)).flatten().cloned().collect()
    }

    pub fn keep(&self, ears: &str, name: &str, as_heard: Vec<String>) {
        let mut heard = self.heard();
        let Some(all) = heard.as_mut() else { return };
        all.entry(ears.into()).or_default().insert(name.into(), as_heard);
        if !cfg!(test) {
            let _ = std::fs::write(file(), json!(all).to_string());
        }
    }
}

impl ServiceState {
    /// A name said alone, or after "Hey", gets no help from the words around it, and the ears write "True?" for "Drew?". So where one or two words call
    /// nobody, they are asked how likely the names are that are here. If one is about as likely as what they wrote, it was that.
    pub(super) fn or_a_name(&self, heard: &str, pcm_16k: &[i16]) -> String {
        let heard = heard.trim();
        if !(1..=2).contains(&heard.split_whitespace().count())
            || !self.sound_gestures().bound_operations("voice_phrase", heard).is_empty()
        {
            return heard.into();
        }
        let listed = self.list_actors(None);
        let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
        if self.spoken_route(rows, heard, None).is_none_or(|route| route["kind"] == "addressed" || route["kind"] == "broadcast") { return heard.into(); }
        let names: Vec<&str> = rows.iter().filter_map(|row| row["name"].as_str()).collect();
        let sign = heard.chars().last().filter(char::is_ascii_punctuation).map(String::from).unwrap_or_default();
        let Some(ears) = self.voice_runtime().listener().local_ears().cloned() else { return heard.into() };
        let until = Instant::now() + AT_MOST;
        let Some(asking) = Asking::begins(&self.names.asks) else { return heard.into() };
        let (answers, answer) = mpsc::channel();
        let (names, pcm): (Vec<String>, _) = (names.into_iter().map(String::from).collect(), pcm_16k.to_vec());
        let finds_out = move || {
            let name = ears.likeliest_name(&pcm, &names.iter().map(String::as_str).collect::<Vec<_>>(), AS_LIKELY);
            drop(asking);
            let _ = answers.send(name);
        };
        let _ = std::thread::Builder::new().name("xdive-is-it-a-name".into()).spawn(finds_out);
        answer.recv_timeout(until.saturating_duration_since(Instant::now())).ok().flatten().map_or_else(|| heard.into(), |name| name + &sign)
    }

    /// Every name that is new to these ears gets said to them once, while nobody talks.
    pub fn learns_names(self: &Arc<Self>) {
        if cfg!(test) || self.names.listens.swap(true, Ordering::AcqRel) { return; }
        let state = Arc::clone(self);
        let learns = move || {
            let listener = state.voice_runtime().listener();
            let Some(local) = listener.local_ears() else {
                state.names.listens.store(false, Ordering::Release);
                return;
            };
            let ears = format!("{}:{}", local.engine_id(), local.variant_id());
            let speaker = state.voice_runtime().speaker();
            let offered = speaker.engine_on_this_mac().map(|engine| state.offered_by(&speaker, engine)).unwrap_or_default();
            let mut mouths = mouths(&offered);
            let listed = state.list_actors(None);
            for name in listed["actors"].as_array().into_iter().flatten().filter_map(|row| row["name"].as_str()) {
                if state.names.heard().as_ref().and_then(|all| all.get(&ears)).is_some_and(|names| names.contains_key(name)) { continue; }
                let ways = ways_of(name, &mut mouths, |line, voice| {
                    while state.tts_echo().is_playing_or_grace() || state.tts_echo().somebody_talks() { std::thread::sleep(Duration::from_millis(500)); }
                    let (rate, pcm) = super::speaker_gate::read_wav_pcm16(&speaker.says_into_memory(line, voice)?).ok()?;
                    Some(local.feed_chunk(&state.resample_pcm16(&pcm, rate, 16_000), 0, false, true).ok()??.text)
                });
                let Some(ways) = ways else {
                    eprintln!("[voice] name={name} not learned: no voice or no ears answered");
                    break;
                };
                eprintln!("[voice] name={name} as_heard={ways:?}");
                state.names.keep(&ears, name, ways);
            }
            state.names.listens.store(false, Ordering::Release);
        };
        if std::thread::Builder::new().name("xdive-learns-names".into()).spawn(learns).is_err() {
            self.names.listens.store(false, Ordering::Release);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_is_said_by_three_mouths_of_the_engine_itself() {
        let voice = |id: &str, sex: &str, is_usual: bool| json!({ "id": id, "sex": sex, "default": is_usual });
        assert_eq!(mouths(&[voice("a", "female", false), voice("b", "female", true), voice("c", "male", false), voice("d", "male", false)]), [Some("b"), Some("c"), Some("a")]);
        assert_eq!(mouths(&[json!({ "id": "one" }), json!({ "id": "two" })]), [Some("one"), Some("two")]);
        assert_eq!(mouths(&[]), [None]);
    }
    use crate::voice::stt_registry::{StreamingCapability, SttAdapter, SttHypothesis, SttMode};

    #[test]
    fn a_name_is_learned_from_the_other_mouths_when_one_fails() {
        let mut mouths = vec![Some("fails later"), Some("off"), Some("b")];
        let mut said = Vec::new();
        let mut learn = |name: &str, mouths: &mut Vec<Option<&'static str>>, works: &[&str]| {
            ways_of(name, mouths, |line, voice| {
                said.push(voice.unwrap());
                let is_half = voice == Some("fails later") && line.starts_with(name);
                (is_half || works.contains(&voice.unwrap())).then(|| line.replace(name, if is_half { "Hero" } else { "Cairo" }))
            })
        };
        assert_eq!(learn("Kero", &mut mouths, &["b"]), Some(vec!["cairo".to_string()]), "half of what one says doesn't count");
        assert_eq!(mouths, [Some("b")]);
        assert_eq!((learn("Drew", &mut mouths, &[]), mouths.len()), (None, 0), "nobody is left, so it isn't learned");
        assert_eq!(said, ["fails later", "fails later", "off", "b", "b", "b"]);
    }

    #[test]
    fn what_stands_where_the_name_was_said_is_how_the_ears_write_it() {
        let (first, last) = (SAYS[0], SAYS[1]);
        assert_eq!(between("Cairo, how far are you?", first.0, first.1).as_deref(), Some("cairo"));
        assert_eq!(between("What do you think, Bind it?", last.0, last.1).as_deref(), Some("bind it"));
        assert_eq!(between("How far are you?", first.0, first.1), None);
        assert_eq!(between("Something else entirely.", last.0, last.1), None);
    }

    #[test]
    fn a_name_nobody_made_out_is_tried_again_after_the_next_start_only() {
        let names = Names::default();
        names.keep("ultra", "Xyrr", Vec::new());
        assert!(names.heard().as_ref().is_some_and(|all| all["ultra"].contains_key("Xyrr")));
        assert!(names.as_heard("Xyrr").is_empty());
        let next = read(br#"{"ultra":{"Kero":["cairo"],"Xyrr":[]}}"#);
        assert_eq!(next["ultra"].keys().collect::<Vec<_>>(), ["Kero"]);
        assert!(read(b"").is_empty() && read(b"broken").is_empty());
    }

    #[test]
    fn whichever_ears_wrote_it_counts() {
        let names = Names::default();
        names.keep("ultra", "Kero", vec!["cairo".into()]);
        names.keep("v3", "Kero", vec!["hiro".into()]);
        assert_eq!(names.as_heard("Kero"), ["cairo", "hiro"]);
        assert!(names.as_heard("Emma").is_empty());
    }

    /// Ears that would find "Drew" in every sound, and remember how often they were asked. They may need a while for it.
    struct FindsDrew(Arc<std::sync::atomic::AtomicUsize>, Duration);

    impl SttAdapter for FindsDrew {
        fn engine_id(&self) -> &str { "finds-drew" }
        fn variant_id(&self) -> &str { "test" }
        fn backend(&self) -> &str { "test" }
        fn compute_unit(&self) -> &str { "cpu" }
        fn authoritative_for_commit(&self) -> bool { true }
        fn mode(&self) -> SttMode { StreamingCapability::default().to_stt_mode() }
        fn feed_chunk(&self, _: &[i16], _: u64, _: bool, _: bool) -> Result<Option<SttHypothesis>, String> { Ok(None) }
        fn likeliest_name(&self, _: &[i16], names: &[&str], within: f32) -> Option<String> {
            assert_eq!(within, AS_LIKELY);
            self.0.fetch_add(1, Ordering::Relaxed);
            std::thread::sleep(self.1);
            names.iter().find(|name| **name == "Drew").map(|name| name.to_string())
        }
        fn reset_utterance(&self) {}
        fn is_installed(&self) -> bool { true }
    }

    #[test]
    fn one_or_two_words_that_call_nobody_are_asked_for_a_name() {
        let dir = std::env::temp_dir().join(format!("xdive-names-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = ServiceState::new(crate::state::ServiceConfig {
            enable_native_engines: false, turn_router_dylib: Some(crate::state::tests_router()), http_port: 0, auto_approve_rules_path: dir.join("rules.json"), ..Default::default()
        });
        let asked = Arc::<std::sync::atomic::AtomicUsize>::default();
        state.voice_runtime().stt_registry().stand_in("parakeet-ultra", Arc::new(FindsDrew(Arc::clone(&asked), Duration::ZERO)));
        let hears = |words: &str| state.or_a_name(words, &[0; 1600]);
        state.register_present("bot-emma", json!({ "name": "Emma" }).as_object().unwrap()).unwrap();
        assert_eq!(hears(" True? "), "True?", "nobody here is called Drew");
        state.register_present("bot-drew", json!({ "name": "Drew" }).as_object().unwrap()).unwrap();
        assert_eq!(["True?", "True.", "True", "Hey, true!"].map(hears), ["Drew?", "Drew.", "Drew", "Drew!"]);
        // User-configured instant triggers in `~/.xdive/triggers.json` must never be rewritten to a name.
        let tpath = crate::sound_gestures::triggers_path(&state.data_dir_resolved());
        std::fs::write(
            &tpath,
            serde_json::to_string_pretty(&json!({
                "schema_version": 1,
                "triggers": [
                    { "id": "t1", "label": "Stop", "enabled": true, "modality": "voice_phrase", "match": { "value": "stop", "mode": "exact" }, "operations": [{ "op": "call_voice_control", "args": { "action": "stop_speaking" } }] },
                    { "id": "t2", "label": "Mute", "enabled": true, "modality": "voice_phrase", "match": { "value": "mute", "mode": "exact" }, "operations": [{ "op": "call_mic", "args": { "state": "mute" } }] }
                ]
            }))
            .unwrap(),
        )
        .unwrap();
        state.room().set_group_call_names(vec!["Everybody".into()]);
        let before = asked.load(Ordering::Relaxed);
        for words in ["Stop.", "Mute"] {
            assert_eq!(hears(words), words, "a configured trigger must never call somebody");
        }
        for words in ["Emma?", "Hey Emma.", "Drew!", "Everybody!", "That is true.", ""] {
            assert_eq!(hears(words), words, "it calls somebody already, or it is a whole sentence");
        }
        assert_eq!(asked.load(Ordering::Relaxed), before, "and then the ears aren't asked a second time");

        // Two that ask at the same time both get to know.
        state.voice_runtime().stt_registry().stand_in("parakeet-ultra", Arc::new(FindsDrew(Arc::clone(&asked), AT_MOST / 4)));
        std::thread::scope(|scope| {
            let both = [scope.spawn(|| hears("True?")), scope.spawn(|| hears("True?"))];
            assert_eq!(both.map(|one| one.join().unwrap()), ["Drew?", "Drew?"]);
        });
        let before = asked.load(Ordering::Relaxed);
        // A "yes" never waits for ears that are busy or asleep, and nobody gets in line behind it.
        state.voice_runtime().stt_registry().stand_in("parakeet-ultra", Arc::new(FindsDrew(Arc::clone(&asked), AT_MOST * 3)));
        let began = std::time::Instant::now();
        assert_eq!(["True?", "True."].map(hears), ["True?", "True."]);
        assert!(began.elapsed() < AT_MOST * 2, "{:?}", began.elapsed());
        assert_eq!(asked.load(Ordering::Relaxed), before + 1);
        let _ = std::fs::remove_dir_all(dir);
    }
}
