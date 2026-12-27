//! How the ears write each name. They have never seen most of our names, so Kero becomes "Cairo", again and again in the same few ways.
//! So a voice of xDive says every new name into memory, the ears write down what they hear, and from then on that counts as the name too.
//! Nothing is played, and nobody has to record anything.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use serde_json::json;

use crate::state::DaemonState;

/// A name sounds different at the beginning and at the end, and from another mouth.
const SAYS: [(&str, &str); 2] = [("", ", how far are you?"), ("What do you think, ", "?")];
const VOICES: [&str; 3] = ["record:voice:kokoro-af_heart", "record:voice:kokoro-am_michael", "record:voice:kokoro-bf_emma"];

/// By the ears that wrote it, and by name.
type Heard = BTreeMap<String, BTreeMap<String, Vec<String>>>;

#[derive(Default)]
pub struct Names {
    heard: Mutex<Option<Heard>>,
    listens: AtomicBool,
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

impl DaemonState {
    /// Every name that is new to these ears gets said to them once, while nobody talks.
    pub fn learns_names(self: &Arc<Self>) {
        if cfg!(test) || self.names.listens.swap(true, Ordering::AcqRel) { return; }
        let state = Arc::clone(self);
        let learns = move || {
            let ears = state.voice_runtime().which_ears();
            let listed = state.list_actors(None);
            for name in listed["actors"].as_array().into_iter().flatten().filter_map(|row| row["name"].as_str()) {
                if state.names.heard().as_ref().and_then(|all| all.get(&ears)).is_some_and(|names| names.contains_key(name)) { continue; }
                let mut ways: Vec<String> = Vec::new();
                for (voice, (before, after)) in VOICES.iter().flat_map(|voice| SAYS.iter().map(move |says| (voice, says))) {
                    while state.tts_echo().is_playing_or_grace() || state.tts_echo().somebody_talks() { std::thread::sleep(Duration::from_millis(500)); }
                    let said = state.voice_runtime().fast_reply().says_into_memory(&format!("{before}{name}{after}"), voice);
                    let line = said.and_then(|wav| super::speaker_gate::read_wav_pcm16(&wav).ok()).and_then(|(rate, pcm)| state.voice_runtime().transcribe_16k(&state.resample_pcm16(&pcm, rate, 16_000)).ok());
                    // Half of it would count as all of it. The next time it begins again with this name.
                    let Some(line) = line else {
                        eprintln!("[voice] name={name} not learned: the voice or the ears did not answer");
                        state.names.listens.store(false, Ordering::Release);
                        return;
                    };
                    ways.extend(between(&line.text, before, after).filter(|way| !ways.contains(way)));
                }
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
}
