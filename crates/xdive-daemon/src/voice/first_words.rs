//! The first few words out of an AI's mouth. Whoever answers in turns needs seconds or minutes for it, and quiet feels as if nobody had heard.
//! So the small language model that is built into the computer says something short in that AI's own voice, like anybody does who has to look
//! first. It knows nothing and claims nothing: that is what its page says (`first-words.md`, with several ways to say it, split by a slash).
//! A computer without such a model stays quiet.

use crate::state::{now_epoch_ms, DaemonState};
use serde_json::{json, Map, Value};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const PAGE: &str = include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/first-words.md");
/// After that the answer itself is nearer than they are.
const TOO_LATE: Duration = Duration::from_secs(5);
/// Its first sentence after a longer rest takes a voice seconds.
const VOICE_RESTS_AFTER: Duration = Duration::from_secs(60);

/// Takes a page and what somebody said, and gives back a few words. When nothing was said yet it only gets ready.
pub(super) type Model = dyn Fn(&str, &str) -> Option<String> + Send + Sync;

/// Who thinks, about which words, whose turn it is, and what comes out.
type Thought = (String, String, usize, mpsc::Receiver<Option<String>>);

pub struct FirstWords {
    model: Mutex<Arc<Model>>,
    thought: Mutex<Option<Thought>>,
    /// What was said last, whoever it was. Nobody hears the same thing twice in a row.
    last: Arc<Mutex<String>>,
    /// Goes up whenever somebody begins to talk or wants it quiet. What was thought of before is too late then.
    turn: AtomicUsize,
    /// Whose voice was woken last, and when.
    woken: Mutex<Option<(String, Instant)>>,
}

impl Default for FirstWords {
    fn default() -> Self {
        let model: Arc<Model> = if cfg!(test) { Arc::new(|_, _| None) } else { Arc::new(crate::voice::stt_registry::the_macs_own_model) };
        Self { model: Mutex::new(model), thought: Mutex::default(), last: Arc::default(), turn: AtomicUsize::new(0), woken: Mutex::default() }
    }
}

fn open<T>(lock: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    lock.lock().unwrap_or_else(|held| held.into_inner())
}

impl FirstWords {
    #[cfg(test)]
    pub(crate) fn come_from(&self, model: impl Fn(&str, &str) -> Option<String> + Send + Sync + 'static) {
        *open(&self.model) = Arc::new(model);
    }

    pub(super) fn model(&self) -> Arc<Model> {
        Arc::clone(&open(&self.model))
    }

    /// Did xDive say this for somebody, before they answered?
    pub(super) fn were(&self, words: &str) -> bool {
        !words.is_empty() && *open(&self.last) == words
    }

    pub fn too_late(&self) -> usize {
        self.turn.fetch_add(1, Ordering::AcqRel) + 1
    }

    /// `who` begins to think about these words.
    fn begins(&self, who: &str, said: &str) -> Thought {
        let (tells, words) = mpsc::channel();
        let (model, last, turn) = (self.model(), Arc::clone(&self.last), self.turn.load(Ordering::Acquire));
        let (name, about) = (who.to_string(), said.to_string());
        let _ = thread::Builder::new().name("xdive-first-words".into()).spawn(move || {
            crate::live_pictures::somebody_waits();
            let mut tries = [turn, turn + 1].into_iter().filter_map(|turn| fit_to_say(&model(&page(&name, turn), &format!("\"{about}\" ->"))?, &about));
            tells.send(tries.find(|words| !sounds_the_same(words, &open(&last))))
        });
        (who.into(), said.into(), turn, words)
    }

    fn think(&self, who: &str, said: &str) {
        let mut thought = open(&self.thought);
        if !thought.as_ref().is_some_and(|(thinks, about, ..)| thinks == who && about == said) {
            *thought = Some(self.begins(who, said));
        }
    }

    /// What it has thought of in the pause, else what it thinks of now. None when that is too late.
    fn words(&self, who: &str, said: &str) -> Option<String> {
        let thought = open(&self.thought).take_if(|(thinks, about, ..)| thinks == who && about == said);
        let (.., turn, words) = thought.unwrap_or_else(|| self.begins(who, said));
        let words = words.recv_timeout(TOO_LATE).ok()?;
        words.filter(|_| self.turn.load(Ordering::Acquire) == turn)
    }
}

/// Each time it shows another way to say every example, and so another one comes out.
fn page(who: &str, turn: usize) -> String {
    let shown = |line: &str| match line.split_once("] ") {
        Some((said, ways)) => format!("{said}] {}", ways.split(" / ").cycle().nth(turn % ways.split(" / ").count()).unwrap_or(ways)),
        None => line.replace("{name}", who),
    };
    PAGE.lines().map(shown).collect::<Vec<_>>().join("\n")
}

/// "Hm, let me look." and "Hmm, let me look!"
fn sounds_the_same(one: &str, other: &str) -> bool {
    let sound = |text: &str| {
        let mut letters: Vec<char> = text.to_lowercase().chars().filter(|c| c.is_alphanumeric()).collect();
        letters.dedup();
        letters
    };
    sound(one) == sound(other)
}

/// Without what it noticed first, in brackets. Only a few words, never a number that nobody has said, and never what its page tells it.
fn fit_to_say(words: &str, said: &str) -> Option<String> {
    let words = words.trim();
    let words = words.strip_prefix(['[', '(']).and_then(|noticed| noticed.split_once([']', ')'])).map_or(words, |(_, words)| words.trim());
    let numbers = |text: &str| text.split(|c: char| !c.is_ascii_digit()).filter(|n| !n.is_empty()).map(String::from).collect::<Vec<_>>();
    let known = numbers(said);
    let told = PAGE.split("\n\n").next().unwrap_or(PAGE);
    let fits = (words.len() < 12 || !told.contains(words.trim_end_matches(['.', '!'])))
        && words.contains(char::is_alphabetic) && !words.starts_with('-') && !words.contains(['\n', '[', '"']) && words.split_whitespace().count() <= 9;
    (fits && numbers(words).iter().all(|n| known.contains(n))).then(|| words.to_string())
}

impl DaemonState {
    /// Before a word is heard, get the likeliest voice ready.
    fn who_answers_aloud(&self, said: Option<&str>) -> Option<String> {
        let chosen = self.targeted_actor_ids_snapshot();
        let who = if said.is_none() && !chosen.is_empty() {
            self.newest_first(chosen)
        } else {
            let listed = self.list_actors(None);
            let rows = listed["actors"].as_array().map_or(&[][..], Vec::as_slice);
            let route = said.and_then(|words| self.spoken_route(rows, words, None));
            let takers = self.takers(rows, &chosen, said.unwrap_or_default(), route.as_ref(), false);
            if takers.unclear { return None; }
            takers.who
        };
        who.into_iter().next().filter(|id| id != crate::hub_ops::NOBODY && self.voice_runtime().speaks_replies())
    }

    /// Somebody could talk to an AI from now on. Its voice says something that nobody hears, and then it is awake.
    pub fn wakes_its_voice(self: &Arc<Self>) {
        let Some(who) = self.who_answers_aloud(None) else { return };
        let mut woken = open(&self.first_words().woken);
        if woken.as_ref().is_some_and(|(whose, at)| *whose == who && at.elapsed() < VOICE_RESTS_AFTER) {
            return;
        }
        *woken = Some((who.clone(), Instant::now()));
        let state = Arc::clone(self);
        let _ = thread::Builder::new().name("xdive-voice-wakes".into()).spawn(move || {
            let says = Map::from_iter([("text".to_string(), json!("Hm.")), ("synthesize_only".to_string(), json!(true))]);
            let _ = crate::socket::dispatch_op(&state, "say", &says, Some(&who), None);
        });
    }

    /// Somebody begins to talk. The one AI they talk to gets ready meanwhile.
    pub fn gets_first_words_ready(self: &Arc<Self>) {
        self.wakes_its_voice();
        let (state, turn) = (Arc::clone(self), self.first_words().too_late());
        let _ = thread::Builder::new().name("xdive-first-words-ready".into()).spawn(move || {
            if let Some(who) = state.who_answers_aloud(None) {
                let model = state.first_words().model();
                model(&page(&state.called(&who).unwrap_or_default(), turn), "");
            }
        });
    }

    /// What somebody has said sounds finished. The one AI they talk to thinks of its first words, before it is sure that they are done.
    pub fn thinks_of_first_words(&self, said: &str) {
        if let Some(who) = self.who_answers_aloud(Some(said.trim())) {
            self.first_words().think(&self.called(&who).unwrap_or_default(), said.trim());
        }
    }

    /// The one who got it says them, unless somebody speaks already, or they talk on.
    pub fn says_first_words(self: &Arc<Self>, told: &Value, said: &str) {
        let Some(one) = told["dispatched"].as_array().and_then(|all| all.first()) else { return };
        if matches!(one["mode"].as_str(), Some("local_cascade_inproc" | "setup_required" | "inbox_only" | "skipped_kicked")) || !self.voice_runtime().speaks_replies() {
            return;
        }
        let (state, who, said, since) = (Arc::clone(self), one["actor_id"].as_str().unwrap_or_default().to_string(), said.to_string(), now_epoch_ms());
        let _ = thread::Builder::new().name("xdive-first-words-said".into()).spawn(move || {
            let (words, mouth) = (state.first_words().words(&state.called(&who).unwrap_or_default(), &said), state.tts_echo());
            let is_quiet = || !mouth.somebody_spoke_since(since) && !mouth.is_playing_or_grace() && !mouth.somebody_talks() && state.voice_runtime().speaks_replies();
            if let Some(words) = words.filter(|_| is_quiet()) {
                open(&state.first_words().last).clone_from(&words);
                let _ = crate::socket::dispatch_op(&state, "say", &Map::from_iter([("text".to_string(), json!(words))]), Some(&who), None);
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_few_words_that_claim_no_number_are_said() {
        let said = "Is it done by 5?";
        for (comes, says) in [
            ("[question] Hm, let me look.", Some("Hm, let me look.")),
            ("(question) Let me see.", Some("Let me see.")),
            (" By 5, okay. ", Some("By 5, okay.")),
            ("It takes 40 minutes.", None),
            ("[nothing] -", None),
            ("- Okay.", None),
            ("", None),
            ("Okay.\n\"Is it on?\" -> [question] Let me look.", None),
            ("Well, that is a very long story, and it begins a long time ago.", None),
            ("You know nothing yet.", None),
        ] {
            assert_eq!(fit_to_say(comes, said).as_deref(), says, "{comes}");
        }
    }

    #[test]
    fn everybody_says_what_they_thought_of_themselves() {
        let first = FirstWords::default();
        first.come_from(|page, _| Some(format!("I'm {}.", page.trim_start_matches("You are ").split(',').next()?)));
        first.think("Emma", "Is it done?");
        first.think("Max", "Is it done?");
        assert_eq!(first.words("Emma", "Is it done?").as_deref(), Some("I'm Emma."));
        assert_eq!(first.words("Max", "Is it done?").as_deref(), Some("I'm Max."));
        first.think("Emma", "Is it done?");
        first.too_late();
        assert_eq!(first.words("Emma", "Is it done?"), None);
    }

    #[test]
    fn every_way_to_say_an_example_on_the_page_could_be_said() {
        let [first, second] = [0, 1].map(|turn| page("Emma", turn));
        assert!(first.starts_with("You are Emma,") && first != second && !first.contains(" / "));
        for turn in 0..5 {
            for (said, words) in page("Emma", turn).lines().filter_map(|line| line.split_once("\" -> ")) {
                assert!(words == "[nothing] -" || fit_to_say(words, said).is_some(), "{said} -> {words}");
            }
        }
    }
}
