//! One AI that talks and works at the same time. Its chat works as it always has. What is said to it out loud is answered at once by a
//! quick model in the program that chat runs in, out of the chat's own record, and only what takes longer than a breath goes on to the
//! chat. Both speak with one name, one voice and one cursor, and out of one mouth: words and news come to one door, one after the other.
//! It has the tools every AI has (`within.rs`). How it talks and which quick model each program has stands in `read-data/live-half.json`.

use std::collections::{HashMap, VecDeque};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, SendError, Sender};
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{json, Map, Value};

use crate::acp::Acp;
use crate::mcp_stdio::MAY_I;
use crate::state::ServiceState;
use crate::within::Within;

const EMBEDDED_LIVE_HALF_JSON: &str = include_str!("../read-data/live-half.json");

fn merge_json(base: &mut Value, overlay: Value) {
    match (base, overlay) {
        (Value::Object(dst), Value::Object(src)) => {
            for (k, v) in src {
                merge_json(dst.entry(k).or_insert(Value::Null), v);
            }
        }
        (dst, src) => *dst = src,
    }
}

fn read_json_file(path: &Path) -> Option<Value> {
    let raw = std::fs::read_to_string(path).ok()?;
    serde_json::from_str(&raw).ok()
}

/// Loads live-half wording, timings, and program definitions at runtime from:
/// 1. Baseline wording/timings (`read-data/live-half.json`),
/// 2. Unified `wake.json` routes & spawns (`routes[*].live_half`, `spawns[*].live_half`, top-level `live_half`),
/// 3. External `<data_dir>/live-half.json` override (if present),
/// 4. `XDIVE_LIVE_HALF_CONFIG` env override file (if set).
pub(crate) fn load_config(data_dir: Option<&Path>) -> Value {
    let mut cfg: Value = serde_json::from_str(EMBEDDED_LIVE_HALF_JSON).unwrap_or_else(|_| json!({}));
    if !cfg["programs"].is_object() {
        cfg["programs"] = json!({});
    }
    let wake_rules = crate::wake::load_default_rules_in(data_dir);
    if wake_rules["live_half"].is_object() {
        merge_json(&mut cfg, wake_rules["live_half"].clone());
    }
    if let Some(programs) = cfg["programs"].as_object_mut() {
        for section in ["routes", "spawn_routes", "spawns"] {
            for entry in wake_rules[section].as_array().into_iter().flatten() {
                let Some(row) = entry.get("live_half").filter(|v| v.is_object()) else { continue };
                let mut keys: Vec<&str> = Vec::new();
                if let Some(h) = entry["harness_id"].as_str().filter(|s| !s.trim().is_empty()) { keys.push(h); }
                if let Some(id) = entry["id"].as_str().filter(|s| !s.trim().is_empty()) { keys.push(id); }
                for alias in entry["aliases"].as_array().into_iter().flatten().filter_map(Value::as_str) {
                    if !alias.trim().is_empty() { keys.push(alias); }
                }
                for key in keys {
                    programs.entry(key.to_string()).or_insert_with(|| row.clone());
                }
            }
        }
    }
    if let Some(dir) = data_dir {
        if let Some(overlay) = read_json_file(&dir.join("live-half.json")) {
            merge_json(&mut cfg, overlay);
        }
    }
    if let Ok(path) = std::env::var("XDIVE_LIVE_HALF_CONFIG") {
        let trimmed = path.trim();
        if !trimmed.is_empty() {
            if let Some(overlay) = read_json_file(Path::new(trimmed)) {
                merge_json(&mut cfg, overlay);
            }
        }
    }
    cfg
}

pub(crate) fn resolve_program_row(data_dir: Option<&Path>, program: &str) -> Option<Value> {
    let cfg = load_config(data_dir);
    let programs = cfg["programs"].as_object()?;
    let target = program.trim();
    programs
        .get(target)
        .or_else(|| {
            programs
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case(target))
                .map(|(_, v)| v)
        })
        .filter(|row| row["run"].is_array())
        .cloned()
}

/// Something was said or done in this turn, so it is alive: a slow tool or a long sentence gets this long.
const GOES_ON: Duration = Duration::from_secs(30);
/// So long its answer waits for them to finish. After that it wasn't for this AI, or it was nothing.
pub(crate) const THEY_GO_ON: Duration = Duration::from_secs(8);
/// So long it may take to stop when it is told to.
const STOPS: Duration = Duration::from_secs(1);
/// What stands on the screen, in letters. For more than that it looks itself.
const SEEN: usize = 3_000;
/// Of what a tool gave back, its chat gets so many letters: enough to see whether it worked.
const CAME_BACK: usize = 300;
/// So long the screen is taken for what it was at the last look.
const LATELY: Duration = Duration::from_secs(5);

pub(crate) fn says(key: &str) -> String {
    load_config(None)[key].as_str().unwrap_or_default().to_string()
}

fn to_the_chat(key: &str) -> String {
    load_config(None)["to_the_chat"][key].as_str().unwrap_or_default().to_string()
}

/// Puts words into a line. The longest come last, so nothing that stands in them is taken for a place to fill.
fn with(line: &str, words: &[(&str, &str)]) -> String {
    words.iter().fold(line.to_string(), |line, (name, value)| line.replace(&format!("{{{name}}}"), value))
}

fn number(key: &str) -> usize {
    load_config(None)[key].as_u64().unwrap_or_default() as usize
}

fn patience() -> Duration {
    Duration::from_millis(number("patience_ms") as u64)
}

/// So long after it turned out that something doesn't work here, it isn't tried again.
fn a_while() -> Duration {
    Duration::from_secs(number("tries_again_after_seconds") as u64)
}

pub(crate) fn held<T>(lock: &Mutex<T>) -> MutexGuard<'_, T> {
    lock.lock().unwrap_or_else(|held| held.into_inner())
}

/// How words get to its chat: asking for an answer out loud, or when that has been given already.
struct ItsLine {
    asks: String,
    answered: String,
}

/// Something that was said to it, the line its chat would get, the number of their turn, and how often they had wanted quiet before.
struct Heard {
    words: String,
    line: ItsLine,
    turn_number: u64,
    stops: u64,
    /// They spoke on before this was answered or done. What had been done for it by then.
    owed: Option<String>,
}

impl Heard {
    /// They have wanted quiet since.
    fn is_off(&self, state: &ServiceState) -> bool {
        state.live_halves().stops() != self.stops
    }

    /// Both, one after the other, at the time of the second.
    fn and(self, next: Self) -> Self {
        let line = ItsLine { asks: self.line.asks + "\n" + &next.line.asks, answered: self.line.answered + "\n" + &next.line.answered };
        let owed = self.owed.zip(next.owed).map(|(one, other)| one + &other);
        Self { words: self.words + "\n" + &next.words, line, owed, ..next }
    }
}

/// Its chat has finished something, or it went wrong and this is why. `since` is the turn they were at when it came.
struct News {
    answer: String,
    went_wrong: Option<String>,
    rules: Value,
    since: u64,
    stops: u64,
    voice_requested: bool,
}

/// Ends the pause they are in as early as one after a question.
pub(crate) type Wish = Box<dyn FnOnce() + Send>;

/// What comes to its door.
enum Comes {
    /// They have stopped for a moment, and this is what they have said so far.
    SoFar(String, Wish),
    Words(Heard),
    News(News),
    /// They want quiet.
    Stop,
    /// A line of the quick model's program, what a tool gives back to it, or its end. The number says which start of it that was.
    Line(u64, Value),
    Reply(u64, Value),
    Over(u64),
}

/// What was handed on to a chat whose turn with it isn't over yet, and the line it got. Its quick half `answers` for it out loud, unless the chat
/// got the words themselves.
struct Errand {
    key: String,
    what: String,
    line: String,
    since_ms: i64,
    answers: bool,
}

/// How one that is awake is reached, and what it sees.
#[derive(Clone)]
struct Door {
    to: Sender<Comes>,
    eyes: Arc<Eyes>,
}

impl Door {
    fn send(&self, comes: Comes) -> Result<(), SendError<Comes>> {
        self.to.send(comes)
    }
}

/// What stands on the screen. It is looked up while they still talk, so no answer waits for it.
struct Eyes {
    looks: Box<dyn Fn() -> Option<String> + Send + Sync>,
    saw: Mutex<Option<(Instant, String)>>,
    /// One look after the other.
    one: Mutex<()>,
}

impl Eyes {
    fn new(looks: impl Fn() -> Option<String> + Send + Sync + 'static) -> Arc<Self> {
        Arc::new(Self { looks: Box::new(looks), saw: Mutex::default(), one: Mutex::default() })
    }

    fn saw(&self, lately: Duration) -> Option<String> {
        held(&self.saw).as_ref().filter(|(at, _)| at.elapsed() < lately).map(|(_, things)| things.clone())
    }

    /// Looks, unless it has done so lately. Whoever comes while somebody looks waits for that.
    fn look(&self, lately: Duration) {
        let _one = held(&self.one);
        if self.saw(lately).is_some() { return; }
        let (at, things) = (Instant::now(), (self.looks)().unwrap_or_default());
        *held(&self.saw) = Some((at, things));
    }

    /// What it has seen lately, or sees now.
    fn sees(&self) -> String {
        self.saw(LATELY).unwrap_or_else(|| {
            self.look(LATELY);
            self.saw(Duration::MAX).unwrap_or_default()
        })
    }
}

#[derive(Default)]
pub struct LiveHalves {
    /// Those that are awake, by the lasting key of their chat.
    doors: Mutex<HashMap<String, Door>>,
    /// Held for one chat while its quick half is looked for, and when it turned out that it has none.
    has_none: Mutex<HashMap<String, Arc<Mutex<Option<Instant>>>>>,
    /// What was said on a call and never got to the chat. It goes along with the next words the chat gets.
    untold: Mutex<HashMap<String, Vec<String>>>,
    errands: Mutex<Vec<Errand>>,
    /// How often they have wanted quiet. What was to be said before that is not said anymore.
    stops: AtomicU64,
}

impl LiveHalves {
    pub(crate) fn stop(&self) {
        self.stops.fetch_add(1, Ordering::AcqRel);
        for door in held(&self.doors).values() { let _ = door.send(Comes::Stop); }
    }

    fn stops(&self) -> u64 {
        self.stops.load(Ordering::Acquire)
    }

    /// The turn this chat began then is over, however it ended. Only what stands in the message it gets next is still open.
    pub(crate) fn turn_is_over(&self, key: &str, began_ms: i64, next: &str) {
        held(&self.errands).retain(|errand| errand.key != key || errand.since_ms > began_ms || next.contains(&errand.line));
    }

    pub(crate) fn is_through_with(&self, key: &str, line: &str) {
        held(&self.errands).retain(|errand| errand.key != key || errand.line != line.trim());
    }
}

/// An earlier run that was ended in the middle may have left its papers here.
pub(crate) fn clears_papers(state: &ServiceState) {
    for file in std::fs::read_dir(papers_of(state)).into_iter().flatten().flatten() { is_gone(&file.path()); }
}

fn is_gone(paper: &Path) {
    let _ = std::fs::remove_file(paper).or_else(|_| std::fs::remove_dir_all(paper));
}

fn papers_of(state: &ServiceState) -> PathBuf {
    state.data_dir_resolved().join("live-half")
}

impl ServiceState {
    /// The quick half of this AI takes what was said, if it has one. Its chat then gets only what is handed on.
    pub(crate) fn quick_half_takes(&self, who: &str, words: &str, asks: &str, answered: impl FnOnce() -> String) -> bool {
        let Some(door) = self.wakes_quick_half(who) else { return false };
        let line = ItsLine { asks: asks.to_string(), answered: answered() };
        let words = format!("{}{}", words.trim(), crate::wake::how_to_see_it(words));
        door.send(Comes::Words(Heard { words, line, turn_number: self.current_turn_number(), stops: self.live_halves().stops(), owed: None })).is_ok()
    }

    /// Whoever writes something while they talk with it goes on with the same talk.
    pub(crate) fn quick_half_reads(&self, who: &str, words: &str, line: &str) -> bool {
        let is_awake = held(&self.live_halves().doors).contains_key(&self.line_key(who, &mut None));
        is_awake && self.quick_half_takes(who, &with(&says("typed"), &[("words", words.trim())]), line, || line.to_string())
    }

    /// Its quick half thinks already about what they have said so far, while it's still waited for whether they go on.
    pub(crate) fn quick_half_thinks_ahead(&self, who: &str, words: &str, wish: Wish) {
        let door = held(&self.live_halves().doors).get(&self.line_key(who, &mut None)).cloned();
        if let Some(door) = door { let _ = door.send(Comes::SoFar(words.to_string(), wish)); }
    }

    /// They talk, or have just stopped: whoever answers at once looks at the screen meanwhile, unless it has done so `lately`.
    pub(crate) fn quick_halves_look(&self, lately: Duration) {
        for who in self.chosen_at(Instant::now()) {
            let key = self.line_key(&who, &mut None);
            let Some(door) = held(&self.live_halves().doors).get(&key).cloned() else { continue };
            let _ = thread::Builder::new().name("xdive-quick-half-looks".to_string()).spawn(move || door.eyes.look(lately));
        }
    }

    /// What its chat has finished is said by the same mouth, after whatever is being said there. When it went wrong, it says so in its own words.
    pub(crate) fn quick_half_tells(&self, who: &str, answer: &str, went_wrong: Option<&str>, rules: &Value, voice_requested: bool) -> bool {
        let key = self.line_key(who, &mut None);
        let door = held(&self.live_halves().doors).get(&key).cloned();
        let news = || News { answer: answer.to_string(), went_wrong: went_wrong.map(String::from), rules: rules.clone(), since: self.current_turn_number(), stops: self.live_halves().stops(), voice_requested };
        door.is_some_and(|door| door.send(Comes::News(news())).is_ok())
    }

    /// Both have one mouth: while the chat is at something its quick half handed on, the chat doesn't speak itself. This is what it hears then.
    pub(crate) fn is_answered_for(&self, who: &str) -> Option<Value> {
        if crate::within::is_one(who) || held(&self.live_halves().errands).is_empty() { return None; }
        let key = self.line_key(who, &mut None);
        let is_at_it = held(&self.live_halves().errands).iter().any(|errand| errand.key == key && errand.answers);
        is_at_it.then(|| json!({ "ok": true, "spoken": false, "answered": true, "words": to_the_chat("one_mouth") }))
    }

    /// What was said on a call and its chat hasn't heard of goes in front of the next words it gets.
    pub(crate) fn add_untold(&self, key: &str, line: &mut String) {
        if let Some(untold) = held(&self.live_halves().untold).remove(key) {
            line.insert_str(0, &with(&to_the_chat("before"), &[("lines", &untold.join("\n"))]));
        }
    }

    /// Somebody turned to this AI: its quick half wakes up meanwhile, so nobody waits for a program to start.
    pub(crate) fn turned_to(&self, who: &str) {
        let Some(state) = self.surfaces_party().owner() else { return };
        let who = who.to_string();
        let _ = thread::Builder::new().name("xdive-quick-half-wakes".to_string()).spawn(move || state.wakes_quick_half(&who));
    }

    /// Its door, and it's awake from now on. Nothing comes back when it has none.
    fn wakes_quick_half(&self, who: &str) -> Option<Door> {
        self.wakes_with(who, |key| {
            let (_, _, place, _) = self.resolve_actor_where(who);
            // A program hands the names of its chat down to those it starts, so what a connection brings along can be another's.
            let names: Vec<String> = self.chats().own_names(who).unwrap_or_else(|| place.values().filter_map(Value::as_str).map(String::from).collect());
            let program = self.record_of_chat(&names, 1, None)?["program"].as_str()?.to_string();
            let row = resolve_program_row(Some(&self.data_dir_resolved()), &program)?;
            let state = self.surfaces_party().owner()?;
            let its_state = Arc::downgrade(&state);
            let reads = move |since: Option<&str>| its_state.upgrade()?.record_of_chat(&names, number(if since.is_some() { "new_letters" } else { "letters" }), since);
            Half::wakes(&state, who, key.to_string(), row, Box::new(reads))
        })
    }

    fn wakes_with(&self, who: &str, wakes: impl FnOnce(&str) -> Option<Door>) -> Option<Door> {
        let (key, halves) = (self.line_key(who, &mut None), self.live_halves());
        let door = || held(&halves.doors).get(&key).cloned();
        if let Some(door) = door() { return Some(door); }
        // It takes a while. Whoever calls the same one meanwhile waits for it here, and nobody else does.
        let its_own = Arc::clone(held(&halves.has_none).entry(key.clone()).or_default());
        let mut has_none = held(&its_own);
        if let Some(door) = door() { return Some(door); }
        // Each of them is a program of its own. When somebody talks to everybody, the others answer as chats do.
        if has_none.is_some_and(|at| at.elapsed() < a_while()) || held(&halves.doors).len() >= number("awake_at_most") { return None; }
        let woken = wakes(&key);
        *has_none = woken.is_none().then(Instant::now);
        held(&halves.doors).insert(key.clone(), woken.clone()?);
        woken
    }
}

/// Reads what one AI's own program has kept of its chat (`record_of_chat`), or only what is new in it since a mark.
type Reads = Box<dyn Fn(Option<&str>) -> Option<Value> + Send>;

/// Its chat. The key lasts. The connection can be another one after a while.
struct Chat {
    key: String,
    id: Mutex<String>,
}

impl Chat {
    fn looks_up(&self, state: &ServiceState) -> String {
        let listed = state.list_actors(None);
        let now = listed["actors"].as_array().and_then(|rows| crate::chats::who_is(rows, &self.key)?["id"].as_str());
        let mut id = held(&self.id);
        if let Some(now) = now { *id = now.to_string(); }
        id.clone()
    }
}

type Job = Box<dyn FnOnce(&Arc<ServiceState>) + Send>;

/// Says one thing after the other, while the model goes on. Third is what they haven't heard to its end, and last the breath it draws for what
/// comes next.
struct Mouth(Sender<Job>, Arc<Chat>, Arc<Mutex<Vec<Unheard>>>, Sender<Job>);

/// What it says, and whether that stands on their screen already.
type Sentence = (String, bool);

struct Unheard {
    sentence: Sentence,
    /// How often they had wanted quiet before.
    stops: u64,
    is_being_said: bool,
}

/// So many of its sentences are made before it is sure that they will be said.
const MADE_AHEAD: usize = 2;

/// Whether they have told it something since then. While they speak, and a moment after, their words are waited for.
fn they_said_more(state: &ServiceState, who: &str, since: u64) -> bool {
    if let Some(just_now) = Instant::now().checked_sub(Duration::from_secs(2)) { state.hears_them_out(just_now, since); }
    state.has_newer_words(who, since)
}

impl Mouth {
    fn of(state: &Arc<ServiceState>, chat: Arc<Chat>) -> Self {
        let works = |name: &str| {
            let ((does, comes), state) = (mpsc::channel::<Job>(), Arc::downgrade(state));
            let _ = thread::Builder::new().name(format!("xdive-{name}-{}", chat.key)).spawn(move || {
                for job in comes {
                    let Some(state) = state.upgrade() else { return };
                    job(&state);
                }
            });
            does
        };
        let (mouth, breath) = (works("mouth"), works("breath"));
        Self(mouth, chat, Arc::default(), breath)
    }

    fn does(&self, job: impl FnOnce(&Arc<ServiceState>, &Chat) + Send + 'static) {
        let chat = Arc::clone(&self.1);
        let _ = self.0.send(Box::new(move |state| job(state, &chat)));
    }

    /// Makes the sound of what it says next, while it still says something else or waits until that counts. Once it does, `turn` is their number and
    /// how often they had wanted quiet: what nobody will hear anymore isn't made.
    fn draws_breath(&self, words: &str, turn: Option<(u64, u64)>) {
        let (words, chat) = (words.to_string(), Arc::clone(&self.1));
        let _ = self.3.send(Box::new(move |state| {
            let who = held(&chat.id).clone();
            if turn.is_some_and(|(turn_number, stops)| state.live_halves().stops() != stops || state.has_newer_words(&who, turn_number)) { return; }
            state.makes_line_ready(&words, &who, turn.is_some());
        }));
    }

    /// What they were cut off from. What they hear right now isn't, and what they wanted quiet from they don't want anymore.
    fn takes_unheard(&self, state: &ServiceState) -> Vec<Unheard> {
        let (stops, is_playing) = (state.live_halves().stops(), state.tts_echo().is_playing_or_grace());
        let mut all = held(&self.2);
        let (now, cut): (Vec<_>, Vec<_>) = all.drain(..).partition(|it| it.is_being_said && is_playing);
        *all = now;
        cut.into_iter().filter(|it| it.stops == stops).collect()
    }

    fn says(&self, (words, mut is_shown): Sentence, turn_number: u64, stops: u64) {
        let unheard = Arc::clone(&self.2);
        let is_next = {
            let mut unheard = held(&unheard);
            unheard.push(Unheard { sentence: (words.clone(), is_shown), stops, is_being_said: false });
            unheard.len() == 1
        };
        if !is_next { self.draws_breath(&words, Some((turn_number, stops))); }
        self.does(move |state, chat| {
            // After a cough they hear that sentence once more.
            for _ in 0..2 {
                if state.live_halves().stops() != stops { return; }
                let mut ask = Map::from_iter([("text".to_string(), json!(words)), ("turn_number".to_string(), json!(turn_number)), ("again".to_string(), json!(is_shown)), ("quick_half".to_string(), json!(true))]);
                if !state.voice_runtime().speaks_replies() { ask.insert("aloud".to_string(), json!("")); }
                let who = held(&chat.id).clone();
                let notes = |is_shown, is_being_said| for it in held(&unheard).iter_mut().filter(|it| it.sentence.0 == words) { (it.sentence.1, it.is_being_said) = (is_shown, is_being_said) };
                // Its words are there before its voice, and stay when they talk over it.
                notes(is_shown || !state.has_newer_words(&who, turn_number), true);
                let said = crate::socket::dispatch_speech_reply(state, &ask, &who, true).unwrap_or_default();
                // A dispatch or a kept part already belongs to the output router. Only repeat
                // this line when the local playback was interrupted and their words still count.
                let is_cut = said["cut_before_playback"] == true || said["stale_turn"] == true;
                if !is_cut { return held(&unheard).retain(|it| it.sentence.0 != words); }
                is_shown |= said["stale_turn"] != true;
                notes(is_shown, false);
                if they_said_more(state, &who, turn_number) { return; }
            }
        });
    }

    /// Their question comes first, then the news, as long as somebody is at the `door` who can answer it. Without `words` for it the chat's own are said.
    fn tells(&self, mut news: News, words: Option<String>, door: Option<Sender<Comes>>) {
        self.does(move |state, chat| {
            let (is_wanted, who) = (state.live_halves().stops() == news.stops, held(&chat.id).clone());
            if let Some(door) = door.filter(|_| is_wanted && they_said_more(state, &who, news.since)) {
                news.since = state.current_turn_number();
                news = match door.send(Comes::News(news)) { Err(SendError(Comes::News(news))) => news, _ => return };
            }
            state.says_answer(&chat.looks_up(state), words.as_ref().unwrap_or(&news.answer), news.since, &news.rules, is_wanted, news.voice_requested);
        });
    }

    /// All of that turn has been said, and its chat has nothing to do with it.
    fn is_through(&self, turn_number: u64) {
        self.does(move |state, chat| {
            state.complete_actor_turn_number(&chat.key, turn_number);
            state.release_actor_user_turn_grant(&chat.key, turn_number);
            state.clear_spoken_turn(&chat.key, turn_number);
        });
    }
}

/// What its program reads when it starts. Only this person can read it, and it is gone with this.
struct Papers(Vec<PathBuf>);

impl Drop for Papers {
    fn drop(&mut self) {
        for paper in &self.0 { is_gone(paper); }
    }
}

/// Takes the lines for a program. One that reads nothing anymore holds up only this, never whoever talks with it.
pub(crate) fn writes_to(mut input: ChildStdin) -> std::io::Result<Sender<String>> {
    let (to, lines) = mpsc::channel::<String>();
    thread::Builder::new().name("xdive-quick-half-writes".to_string()).spawn(move || for line in lines {
        if writeln!(input, "{line}").and_then(|()| input.flush()).is_err() { return; }
    })?;
    Ok(to)
}

/// Whom the lines for a program go to: itself, or whoever puts them into what it speaks.
enum To {
    Itself(Sender<String>),
    Acp(Arc<Acp>),
}

/// The program of the quick model, open for as long as somebody talks with this AI.
struct Program {
    child: Child,
    to: To,
    /// A folder it has for itself as long as it runs.
    _alone: Option<Papers>,
}

impl Program {
    fn write(&mut self, line: &Value) -> bool {
        match &mut self.to {
            To::Itself(to) => to.send(line.to_string()).is_ok(),
            To::Acp(acp) => acp.takes(line),
        }
    }
}

impl Drop for Program {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// One answer, while it comes.
#[derive(Default)]
struct Turn {
    /// What it answers, and once it is sure that they have finished, all that was heard.
    asked: String,
    counts: Option<Heard>,
    wish: Option<Wish>,
    /// What it wants to say and do before that.
    unsaid: Vec<Sentence>,
    /// How much of that has its sound.
    made: usize,
    /// What it was saying when they cut it off, and what of it they hear now.
    unheard: Vec<Sentence>,
    rest: String,
    waiting: Vec<Value>,
    said: String,
    left: String,
    /// What it has written so far of the tool it's about to use.
    tool: String,
    did: Vec<Did>,
    /// What its own hands are at. That counts once something was changed, or went wrong.
    hands: Vec<Did>,
    /// It is at something, and they haven't heard yet what came of it.
    begun: bool,
    /// The tools that haven't given anything back yet.
    open: Vec<Value>,
    /// The turn in which it handed something on to its chat.
    handed: Option<u64>,
    /// It was broken off, so nothing more of it is said or done. Either they went on or wanted quiet, or it took too long.
    is_shut: bool,
    went_on: bool,
    /// It came to its proper end.
    is_whole: bool,
    /// When the model gave its first sign of an answer, and when its first sentence was there.
    sign: Option<Duration>,
    first: Option<Duration>,
}

/// Something it did, and what came back from it, if anything has yet.
struct Did {
    id: Value,
    tool: String,
    what: String,
    only_looks: bool,
    came: Option<Came>,
}

/// `heard` is how much it had said by then.
struct Came {
    words: String,
    is_wrong: bool,
    heard: usize,
}

impl Turn {
    /// They want something done, so nobody waits for more. What it hands on is often told in several sentences.
    fn wants(&mut self, tool: &Value) {
        let Some(tool) = tool.as_str() else { return };
        self.begun = true;
        if let Some(wish) = self.wish.take().filter(|_| !tool.ends_with("xdive_steer")) { wish(); }
    }

    /// Whole sentences leave at once, and a long first one from where somebody would draw breath. Where a script puts no space behind a full
    /// stop, the stop is enough.
    fn hears(&mut self, text: &str) -> Vec<String> {
        self.left.push_str(text);
        let mut whole = Vec::new();
        while let Some(end) = end_of_sentence(&self.left).or_else(|| first_breath(&self.left).filter(|_| self.said.is_empty())) {
            let rest = self.left.split_off(end);
            whole.extend(self.leaves());
            self.left = rest;
        }
        whole
    }

    fn leaves(&mut self) -> Option<String> {
        let sentence = std::mem::take(&mut self.left);
        let said = self.says(&sentence);
        self.begun &= said.is_none();
        said
    }

    /// What it says while it does something comes with the tool, and is heard while it still writes the rest of that.
    fn says_along(&mut self, part: &str) -> Option<String> {
        self.tool.push_str(part);
        let (_, rest) = self.tool.split_once("\"aloud\"")?;
        let words: String = serde_json::Deserializer::from_str(rest.trim_start().strip_prefix(':')?).into_iter().next()?.ok()?;
        self.tool.clear();
        // When it does something a second time, because the first went wrong, they have heard that already.
        if !words.trim().is_empty() && bare(&self.said).contains(&bare(&words)) { return None; }
        self.says(&words)
    }

    fn says(&mut self, sentence: &str) -> Option<String> {
        let sentence = sentence.trim();
        if sentence.is_empty() || self.is_shut { return None; }
        if !self.said.is_empty() { self.said.push(' '); }
        self.said.push_str(sentence);
        Some(sentence.to_string())
    }

    /// Where it writes only `…`, they hear the rest of what they were cut off from, and nobody waits for more words of theirs.
    fn will_say(&mut self, whole: impl IntoIterator<Item = String>) {
        for words in whole {
            let is_rest = words.chars().all(|sign| matches!(sign, '.' | '…')) && !self.unheard.is_empty();
            if !is_rest {
                // Some write the rest out all the same.
                if self.rest.is_empty() || !self.rest.contains(&bare(&words)) { self.unsaid.push((words, false)); }
                continue;
            }
            if let Some(wish) = self.wish.take() { wish(); }
            for rest in std::mem::take(&mut self.unheard) {
                self.said += &format!(" {}", rest.0);
                self.rest += &bare(&rest.0);
                self.unsaid.push(rest);
            }
        }
    }

    fn has_said(&self) -> bool {
        !crate::said::is_a_dash(&self.said)
    }

    fn is_nothing(&self) -> bool {
        self.said.is_empty() && self.did.is_empty()
    }

    fn comes_back(&mut self, id: &Value, result: &Value) {
        let heard = self.said.len();
        let words = result["content"].as_str().or(result["content"][0]["text"].as_str()).unwrap_or_default();
        let is_wrong = [&result["isError"], &result["is_error"]].into_iter().any(|is| *is == true) || serde_json::from_str::<Value>(words).is_ok_and(|said| said["ok"] == false);
        if let Some(at) = self.hands.iter().position(|it| it.id == *id) {
            let it = self.hands.remove(at);
            if is_wrong || !it.only_looks { self.did.push(it); }
        }
        let Some(it) = self.did.iter_mut().rev().find(|it| it.id == *id) else { return };
        it.came = Some(Came { words: words.chars().take(CAME_BACK).collect(), is_wrong, heard });
    }

    /// What it did, for whoever goes on with it: in the words that came back, so nobody takes for done what didn't work.
    fn did(&self) -> String {
        let came = |it: &Did| it.came.as_ref().map_or_else(|| to_the_chat("open"), |came| if came.words.is_empty() { String::new() } else { with(&to_the_chat("came"), &[("words", &came.words)]) });
        self.did.iter().map(|it| with(&to_the_chat("did"), &[("came", &came(it)), ("what", &it.what)])).collect()
    }

    /// It is through, and they still wait: for any word at all, or to hear that something went wrong which it hasn't made up for since.
    fn leaves_them_waiting(&self) -> bool {
        let went_wrong = |it: &Did| it.came.as_ref().is_some_and(|came| came.is_wrong && crate::said::is_a_dash(&self.said[came.heard..]));
        let worked = |it: &Did, tool: &str| it.tool == tool && it.came.as_ref().is_some_and(|came| !came.is_wrong);
        self.said.is_empty() || self.did.iter().enumerate().any(|(at, it)| went_wrong(it) && !self.did[at..].iter().any(|next| worked(next, &it.tool)))
    }
}

/// Whether two recordings of words say the same, whatever their signs and capital letters.
fn is_the_same(one: &str, other: &str) -> bool {
    bare(one) == bare(other)
}

fn bare(words: &str) -> String {
    words.chars().filter(|letter| letter.is_alphanumeric()).flat_map(char::to_lowercase).collect()
}

fn end_of_sentence(text: &str) -> Option<usize> {
    let mut letters = text.char_indices().peekable();
    while let Some((at, letter)) = letters.next() {
        let after = at + letter.len_utf8();
        match letter {
            '。' | '！' | '？' => return Some(after),
            '.' | '!' | '?' | '…' | '।' | '؟' => {
                let mut end = after;
                while let Some((at, closing)) = letters.next_if(|(_, next)| matches!(next, '"' | '”' | '’' | '\'' | ')' | '»')) { end = at + closing.len_utf8(); }
                // "She climbs the stairs... and lights the lamp." is one. Three dots by themselves are never part of what follows.
                let before = text[..after].trim_end_matches(['.', '…']);
                let goes_on = (letter == '…' || text[..after].ends_with("...")) && !before.trim().is_empty() && text[end..].trim_start().starts_with(char::is_lowercase);
                if letters.peek().is_some_and(|(_, next)| next.is_whitespace()) && !goes_on { return Some(end); }
            }
            _ => {}
        }
    }
    None
}

/// Behind the first comma that has four words before it.
fn first_breath(text: &str) -> Option<usize> {
    text.char_indices().find_map(|(at, letter)| {
        let end = at + letter.len_utf8();
        let is_one = matches!(letter, ',' | ';' | ':') && text[end..].starts_with(char::is_whitespace) && text[..at].split_whitespace().count() >= 4;
        is_one.then_some(end)
    })
}

struct Half {
    state: Weak<ServiceState>,
    chat: Arc<Chat>,
    me: String,
    person: String,
    row: Value,
    reads: Reads,
    tools: Arc<Within>,
    eyes: Arc<Eyes>,
    comes: Receiver<Comes>,
    door: Sender<Comes>,
    /// What came while it was answering.
    later: VecDeque<Comes>,
    program: Option<Program>,
    /// How often its program was started.
    run: u64,
    /// It didn't start, or gave no sign of life. Until then the chat gets the words at once.
    rests_until: Option<Instant>,
    mark: Option<String>,
    /// It has thought about something they hadn't finished, and nobody has heard it.
    is_unheard: bool,
    /// What they wanted and spoke on before it was answered or done.
    owed: Option<Heard>,
    /// Where it opens files and changes words in them without a question, as its chat may.
    unasked: Option<PathBuf>,
    mouth: Mouth,
}

impl Half {
    fn wakes(state: &Arc<ServiceState>, who: &str, key: String, row: Value, reads: Reads) -> Option<Door> {
        let (door, comes) = mpsc::channel();
        let tools = Arc::new(Within::talks_for(state, &key));
        let its_tools = Arc::clone(&tools);
        let eyes = Eyes::new(move || {
            let (things, is_seen) = its_tools.does("xdive_elements", &Map::from_iter([("timeout_ms".to_string(), json!(300))]));
            is_seen.then(|| things.chars().take(SEEN).collect())
        });
        let chat = Arc::new(Chat { key, id: Mutex::new(who.to_string()) });
        let half = Self {
            state: Arc::downgrade(state),
            mouth: Mouth::of(state, Arc::clone(&chat)),
            chat,
            me: state.who(who).map(|who| who.call_name).filter(|name| !name.is_empty()).unwrap_or_else(|| who.to_string()),
            person: state.owner_name().unwrap_or_else(|| "the person".to_string()),
            row,
            reads,
            tools,
            eyes: Arc::clone(&eyes),
            comes,
            door: door.clone(),
            later: VecDeque::new(),
            program: None,
            run: 0,
            rests_until: None,
            mark: None,
            is_unheard: false,
            owed: None,
            unasked: None,
        };
        thread::Builder::new().name("xdive-quick-half".to_string()).spawn(move || half.stays()).ok()?;
        Some(Door { to: door, eyes })
    }

    fn stays(mut self) {
        let sleeps = Duration::from_secs(60 * number("sleeps_after_minutes") as u64);
        if let Some(state) = self.state.upgrade() { self.starts(&state); }
        loop {
            // What they spoke on before comes last, once nothing newer waits.
            let next = self.later.pop_front().or_else(|| self.comes.try_recv().ok()).or_else(|| self.owed.take().map(Comes::Words));
            let comes = next.map_or_else(|| self.comes.recv_timeout(sleeps), Ok);
            let Some(state) = self.state.upgrade() else { return };
            match comes {
                Ok(theirs @ (Comes::Words(_) | Comes::SoFar(..))) if self.program.is_none() && !self.is_resting() => {
                    match theirs { Comes::Words(owed) if owed.owed.is_some() => self.owed = Some(owed), theirs => self.later.push_front(theirs) }
                    self.starts(&state);
                }
                Ok(Comes::Words(Heard { owed: Some(did), words, line, stops, .. })) => {
                    let so_far = with(&says(if did.is_empty() { "nothing_happened" } else { "happened" }), &[("did", &did)]);
                    let asked = with(&self.named(&says("owed")), &[("did", &so_far), ("what", &words)]);
                    let heard = Heard { owed: Some(did), words, line, stops, turn_number: state.current_turn_number() };
                    self.answers(&state, Turn { asked, counts: Some(heard), ..Turn::default() });
                }
                Ok(Comes::Words(mut heard)) => {
                    // What they said meanwhile belongs to it, and gets one answer. What they wanted no answer to anymore doesn't.
                    self.later.extend(self.comes.try_iter());
                    for comes in std::mem::take(&mut self.later) {
                        match comes {
                            Comes::Words(next) if next.stops == heard.stops => {
                                if next.turn_number != heard.turn_number { self.mouth.is_through(heard.turn_number); }
                                heard = heard.and(next);
                            }
                            other => self.later.push_back(other),
                        }
                    }
                    self.answers(&state, Turn { asked: heard.words.clone(), counts: Some(heard), ..Turn::default() });
                }
                Ok(Comes::SoFar(asked, wish)) => {
                    // Only the newest is of any use, and none when they have finished meanwhile.
                    self.later.extend(self.comes.try_iter());
                    if !self.later.iter().any(|comes| matches!(comes, Comes::Words(_) | Comes::SoFar(..) | Comes::Stop)) { self.answers(&state, Turn { asked, wish: Some(wish), ..Turn::default() }); }
                }
                Ok(Comes::News(news)) => {
                    let words = self.in_its_words(&state, &news);
                    self.mouth.tells(news, words, Some(self.door.clone()));
                }
                Ok(Comes::Over(run)) if run == self.run => self.program = None,
                Ok(_) => {}
                Err(RecvTimeoutError::Timeout | RecvTimeoutError::Disconnected) => break,
            }
        }
        let Some(state) = self.state.upgrade() else { return };
        held(&state.live_halves().doors).remove(&self.chat.key);
        // Whatever comes in the last moment goes the way it goes without this half.
        while let Ok(comes) = self.comes.recv_timeout(Duration::from_millis(200)) {
            match comes {
                Comes::Words(heard) => self.ends(&state, Turn { counts: Some(heard), ..Turn::default() }),
                Comes::News(news) => self.mouth.tells(news, None, None),
                _ => {}
            }
        }
    }

    fn named(&self, line: &str) -> String {
        with(line, &[("me", &self.me), ("person", &self.person)])
    }

    /// Opens its program with all that stands in the record and lets it read that, so the next question finds it done.
    fn starts(&mut self, state: &Arc<ServiceState>) {
        let start = Instant::now();
        (self.run, self.is_unheard) = (self.run + 1, false);
        match self.opens(state) {
            Ok(program) => self.program = Some(program),
            Err(why) => eprintln!("xdive-service: the quick half of {} did not start: {why}", self.me),
        }
        let is_there = self.reads(&mut Turn::default(), None, &says("begins"), GOES_ON);
        eprintln!("[quick half] starts_ms={} is_there={is_there}", start.elapsed().as_millis());
        if is_there { self.rests_until = None } else { self.rests() }
    }

    fn is_resting(&self) -> bool {
        self.rests_until.is_some_and(|until| Instant::now() < until)
    }

    /// Its chat gets what they have said, as it does without this half.
    fn passes_on(&mut self, state: &Arc<ServiceState>) {
        for comes in std::mem::take(&mut self.later) {
            match comes {
                Comes::Words(heard) => self.ends(state, Turn { counts: Some(heard), ..Turn::default() }),
                other => self.later.push_back(other),
            }
        }
    }

    fn rests(&mut self) {
        self.program = None;
        self.rests_until = Some(Instant::now() + a_while());
    }

    fn opens(&mut self, state: &Arc<ServiceState>) -> Result<Program, String> {
        let record = (self.reads)(None).ok_or("its record cannot be read")?;
        self.mark = record["mark"].as_str().map(String::from);
        let cfg = load_config(Some(&state.data_dir_resolved()));
        let lines: Vec<&str> = cfg["page"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
        // What was said on this call and its chat hasn't heard of yet doesn't stand in the record.
        let call = held(&state.live_halves().untold).get(&self.chat.key).map_or(String::new(), |untold| with(&to_the_chat("before"), &[("lines", &untold.join("\n"))]));
        // It works where its chat works, with the hands its program has, and with no more rights.
        let (hands, place) = (&self.row["hands"], record["keeps"]["folder"].as_str().map(PathBuf::from).filter(|folder| folder.is_dir()));
        let unasked = record["keeps"]["rights"].as_str().and_then(|rights| hands["unasked"][rights].as_str());
        self.unasked = place.as_ref().zip(unasked).map(|(folder, unasked)| PathBuf::from(with(unasked, &[("folder", &folder.to_string_lossy())])));
        let changes = match (hands["page"].as_str(), &place) { (Some(page), Some(folder)) => with(page, &[("folder", &folder.to_string_lossy())]), _ => says("no_hands") };
        let page = self.named(&with(&lines.join("\n"), &[("changes", &changes)])) + &self.its_tools(&state.data_dir_resolved()) + &with(&says("record"), &[("record", &(self.in_words(&record) + "\n" + &call))]);
        let (folder, name) = (papers_of(state), &crate::state::sha256_hex(self.chat.key.as_bytes())[..12]);
        let is_acp = self.row["talks"] == "acp";
        let kinds: &[&str] = if is_acp { &["alone"] } else { &["page", "sign_in"] };
        let papers = Papers(kinds.iter().map(|kind| folder.join(format!("{name}-{}-{}", self.run, kind.replace('_', "-")))).collect());
        // One that brings its own tools along works in an empty folder of its own, not where its chat works: tool servers can be named there, too.
        let works_in = if is_acp { lays_out(&papers.0[0], &self.row["alone"])? } else {
            for (paper, words) in papers.0.iter().zip([&page, &signs_in_with(&self.row["sign_in"], place.as_ref().unwrap_or(&folder))]) { crate::harness_attach::atomic_write_text(paper, words, 0o600)?; }
            place.unwrap_or(folder)
        };
        // It has the model its chat has: one AI, once quick and once thorough.
        let model = record["keeps"]["model"].as_str().or(self.row["model"].as_str()).unwrap_or_default();
        let filled = kinds.iter().copied().zip(papers.0.iter().map(|paper| paper.to_string_lossy().into_owned())).chain([("model", model.to_string())]).map(|(name, is)| (name.to_string(), is)).collect();
        let run: Vec<String> = self.row["run"].as_array().into_iter().flatten().filter_map(Value::as_str).map(String::from).collect();
        if is_acp && !run.iter().any(|arg| arg == "{alone}") { return Err("without a folder of its own it would bring along the tool servers of the person".into()); }
        let argv = crate::wake::interpolate_argv(&run, &filled, true);
        let (name, args) = argv.split_first().ok_or("no program is named")?;
        let mut command = Command::new(name);
        command.args(args).current_dir(&works_in).env("PATH", crate::wake::search_path(None, &crate::wake::load_default_rules())).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
        for name in self.row["not_in_its_surroundings"].as_array().into_iter().flatten().filter_map(Value::as_str) { command.env_remove(name); }
        let mut child = command.spawn().map_err(|why| format!("{name}: {why}"))?;
        let (to, from) = (child.stdin.take().ok_or("no input")?, child.stdout.take().ok_or("no output")?);
        let (door, run) = (self.door.clone(), self.run);
        let gives = { let door = door.clone(); move |line| door.send(Comes::Line(run, line)).is_ok() };
        type Hears = Box<dyn Fn(Value) -> bool + Send>;
        let (to, hears, mut papers, alone): (To, Hears, _, _) = if is_acp {
            let acp = Acp::opens(to, &self.row, page, works_in, gives).map_err(|why| why.to_string())?;
            let its = Arc::downgrade(&acp);
            (To::Acp(acp), Box::new(move |line| its.upgrade().is_some_and(|acp| acp.hears(&line))), None, Some(papers))
        } else {
            (To::Itself(writes_to(to).map_err(|why| why.to_string())?), Box::new(gives), Some(papers), None)
        };
        let mut program = Program { child, to, _alone: alone };
        thread::Builder::new().name("xdive-quick-half-reads".to_string()).spawn(move || {
            for line in BufReader::new(from).lines().map_while(Result::ok) {
                // It talks, so it has read them.
                drop(papers.take());
                if let Ok(line) = serde_json::from_str(&line) { if !hears(line) { break; } }
            }
            let _ = door.send(Comes::Over(run));
        }).map_err(|why| why.to_string())?;
        program.write(&json!({ "type": "control_request", "request_id": "begin", "request": { "subtype": "initialize", "hooks": null, "sdkMcpServers": ["xdive"] } }));
        Ok(program)
    }

    /// What each of its tools is, for a model that would have to look that up first.
    fn its_tools(&self, data_dir: &Path) -> String {
        let Some(form) = self.row["its_tools"].as_str() else { return String::new() };
        let tools = with_words(json!({ "result": { "tools": crate::mcp_stdio::tool_definitions() } }), &self.named(&says("aloud")));
        let tools: Vec<String> = tools["result"]["tools"].as_array().into_iter().flatten().map(Value::to_string).collect();
        with(form, &[("tools", &tools.join("\n"))])
    }

    /// Asks the model and reads its answer. Did it come to its proper end? One question in hundreds gets stuck on its way, and asked once more it
    /// goes through at once. One that gives no sign of life then either isn't asked again for a while.
    fn reads(&mut self, turn: &mut Turn, state: Option<&Arc<ServiceState>>, words: &str, patience: Duration) -> bool {
        let message = json!({ "type": "user", "message": { "role": "user", "content": [{ "type": "text", "text": words }] } });
        let is_stuck = state.map(|_| Duration::from_millis(self.row["stuck_after_ms"].as_u64().unwrap_or(number("stuck_after_ms") as u64)));
        for most in is_stuck.into_iter().chain([patience]) {
            turn.is_shut = false;
            if self.program.as_mut().is_some_and(|program| program.write(&message)) { self.reads_on(turn, state, most); }
            if turn.is_whole || turn.went_on || turn.sign.is_some() || self.program.is_none() { break; }
        }
        if !turn.is_whole && !turn.went_on && turn.sign.is_none() { self.rests(); }
        turn.is_whole
    }

    /// The lines of its record as it reads them: when, who and what.
    fn in_words(&self, record: &Value) -> String {
        let cfg = load_config(None);
        let line = |line: &Value| {
            let form = cfg["lines"][line["whose"].as_str()?].as_str()?;
            Some(with(&self.named(form), &[("at", &crate::moments::clock_at(line["ms"].as_i64()?)), ("text", line["text"].as_str()?)]))
        };
        let lines: Vec<String> = record["lines"].as_array().into_iter().flatten().filter_map(line).collect();
        if record["cut"] == true { says("cut") + &lines.join("\n") } else { lines.join("\n") }
    }

    /// What is so at this second. xDive knows all of it without asking an AI.
    fn right_now(&mut self, state: &ServiceState) -> String {
        let mut now = String::new();
        if let Some(new) = (self.reads)(self.mark.as_deref()) {
            let words = self.in_words(&new);
            if !words.is_empty() { now = with(&says("since_then"), &[("record", &words)]); }
            self.mark = new["mark"].as_str().map(String::from);
        }
        let things = self.eyes.sees();
        let screen = if things.is_empty() { String::new() } else { with(&says("screen"), &[("things", &things)]) };
        let since = |errand: &Errand| ((crate::state::now_unix_ms() - errand.since_ms) / 1_000).to_string();
        let begun: Vec<String> = held(&state.live_halves().errands).iter().filter(|errand| errand.key == self.chat.key)
            .map(|errand| with(&says("since"), &[("what", &errand.what), ("s", &since(errand))])).collect();
        let busy = if begun.is_empty() { says("idle") } else { with(&says("busy"), &[("what", &begun.join("; "))]) };
        let notes = state.app_notes_block();
        now + &with(&self.named(&says("right_now")), &[("time", &crate::moments::clock_at(crate::state::now_unix_ms())), ("busy", &busy), ("notes", notes.trim_start()), ("screen", &screen)])
    }

    /// What its chat has brought, or why that went wrong, in the words in which they talk with each other.
    fn in_its_words(&mut self, state: &Arc<ServiceState>, news: &News) -> Option<String> {
        if self.program.is_none() { return None; }
        let (kind, what) = news.went_wrong.as_ref().map_or(("news", &news.answer), |why| ("went_wrong", why));
        let (mut turn, ask) = (Turn::default(), self.right_now(state) + &with(&self.named(&says(kind)), &[("what", what)]));
        (self.reads(&mut turn, None, &ask, patience()) && turn.has_said()).then_some(turn.said)
    }

    /// Answers what they have said, or thinks ahead about what they have said so far: then it doesn't count yet.
    fn answers(&mut self, state: &Arc<ServiceState>, mut turn: Turn) {
        let (start, is_ahead, was_open) = (Instant::now(), turn.counts.is_none(), self.program.is_some());
        let mut looked = Duration::ZERO;
        self.mouth.does(|state, chat| { chat.looks_up(state); });
        if was_open && !turn.counts.as_ref().is_some_and(|heard| heard.is_off(state)) {
            let went_on = if std::mem::take(&mut self.is_unheard) { says("went_on") } else { String::new() };
            // Before it comes to what is owed, nobody has cut it off: it may still be speaking.
            let is_owed = turn.counts.as_ref().is_some_and(|heard| heard.owed.is_some());
            let unheard = if is_owed { Vec::new() } else { self.mouth.takes_unheard(state) };
            turn.unheard = unheard.iter().map(|it| it.sentence.clone()).collect();
            let cut = if unheard.is_empty() { String::new() } else { with(&self.named(&says("unheard")), &[("what", &turn.unheard.iter().map(|it| it.0.as_str()).collect::<Vec<_>>().join(" "))]) };
            let ask = self.right_now(state) + &cut + &went_on + &turn.asked;
            looked = start.elapsed();
            self.reads(&mut turn, Some(state), &ask, patience());
            // They hadn't finished, so it comes with all they say.
            if turn.counts.is_none() { held(&self.mouth.2).splice(0..0, unheard); }
        }
        let ms = |time: Option<Duration>| time.map_or("-".to_string(), |time| time.as_millis().to_string());
        eprintln!("[quick half] looked_ms={} sign_ms={} first_ms={} all_ms={} ahead={is_ahead} did={} cut_off={} thrown_away={}", looked.as_millis(), ms(turn.sign), ms(turn.first), start.elapsed().as_millis(), turn.did.len(), turn.is_shut, turn.counts.is_none());
        self.ends(state, turn);
        // It gave no sign of life, or ended. A new one starts now, before somebody needs it.
        if was_open && self.program.is_none() { self.starts(state); }
    }

    /// What becomes of their words once their turn is over, answered or not.
    fn ends(&mut self, state: &Arc<ServiceState>, mut turn: Turn) {
        // They went on, or it wasn't for this AI.
        let Some(heard) = turn.counts.take() else { return self.is_unheard = self.program.is_some() };
        let is_over = turn.went_on || heard.is_off(state);
        if is_over && turn.is_nothing() && heard.owed.is_none() && self.later.iter().any(|comes| matches!(comes, Comes::Words(next) if next.stops == heard.stops)) {
            // They went on before it had an answer: it gives one to all of it.
            return self.later.push_front(Comes::Words(heard));
        }
        let is_owed = turn.went_on && !heard.is_off(state) && (turn.begun || turn.is_nothing());
        let did = turn.did();
        if !is_over && turn.handed.is_none() && (!turn.is_whole || turn.leaves_them_waiting()) {
            // It had no answer, or only the beginning of one. Nobody is left with that: the chat gets the words, as it does without this half. When
            // it has handed something on, the chat has them already.
            let answers = !turn.is_nothing();
            let line = if answers { heard.line.answered.clone() + &with(&to_the_chat("broke_off"), &[("did", &did), ("said", &turn.said)]) } else { heard.owed.as_ref().map_or(String::new(), |did| with(&to_the_chat("owed"), &[("did", did)])) + &heard.line.asks };
            turn.handed = self.hands_on(state, line, &heard.words, &heard.words, turn.has_said()).ok();
        } else if is_over && !is_owed || turn.has_said() || !did.is_empty() {
            held(&state.live_halves().untold).entry(self.chat.key.clone()).or_default().push(format!("{}: {}\nYou: {}{did}", self.person, heard.words, turn.said));
        }
        // What was handed on ends with the turn of the chat, and what was owed has no turn of its own.
        if heard.owed.is_none() && turn.handed != Some(heard.turn_number) { self.mouth.is_through(heard.turn_number); }
        if is_owed {
            let heard = Heard { owed: Some(heard.owed.unwrap_or_default() + &did), ..heard };
            self.owed = Some(match self.owed.take_if(|before| before.stops == heard.stops) { Some(before) => before.and(heard), None => heard });
        }
    }

    /// Reads what the model writes until it is through. Sentences leave as they come and tools are used at once, but neither before it is sure
    /// that they have finished. Without a `state` nobody hears it, and it only talks.
    fn reads_on(&mut self, turn: &mut Turn, state: Option<&Arc<ServiceState>>, patience_now: Duration) {
        let start = Instant::now();
        let (mut until, mut is_through) = (start + patience_now, false);
        // Whoever talks to it while it starts waits a little, unless it has just failed. Then the chat gets the words, and it goes on starting.
        let waits_until = |half: &Self| Instant::now() + if half.is_resting() { Duration::ZERO } else { 2 * patience() };
        let mut somebody_waits = (state.is_none() && self.later.iter().any(|comes| matches!(comes, Comes::Words(_)))).then(|| waits_until(self));
        loop {
            let at_most = somebody_waits.map_or(until, |most| most.min(until));
            match self.comes.recv_timeout(at_most.saturating_duration_since(Instant::now())) {
                Ok(Comes::Line(run, line)) if run == self.run => {
                    let mut whole = Vec::new();
                    match line["type"].as_str() {
                        // What its own hands gave back.
                        // Nobody is asked for what its own hands do where they may. Its program says what they are at, and then what came of it.
                        Some("assistant") => for it in line["message"]["content"].as_array().into_iter().flatten().filter(|it| it["type"] == "tool_use") {
                            let tool = it["name"].as_str().unwrap_or_default();
                            if tool.starts_with("mcp__") || turn.did.iter().any(|did| did.id == it["id"]) { continue; }
                            let only_looks = self.row["hands"]["look"].as_array().is_some_and(|looks| looks.iter().any(|look| look == tool));
                            turn.hands.push(Did { id: it["id"].clone(), tool: tool.to_string(), what: format!("{tool} {}", it["input"]), only_looks, came: None });
                        },
                        Some("user") => for back in line["message"]["content"].as_array().into_iter().flatten() { turn.comes_back(&back["tool_use_id"], back); },
                        Some("control_request") if state.is_some() && turn.counts.is_none() && !turn.is_shut && line["request"]["message"]["method"] == "tools/call" => {
                            turn.wants(&line["request"]["message"]["params"]["name"]);
                            turn.waiting.push(line);
                        }
                        Some("control_request") => self.is_asked(turn, state, &line),
                        Some("stream_event") => {
                            if turn.sign.is_none() {
                                turn.sign = Some(start.elapsed());
                                // It is at it, and its chat would need longer. So it may think.
                                if !turn.is_shut { until = until.max(start + patience_now + 2 * patience()); }
                            }
                            match line["event"]["type"].as_str() {
                                // It says which tool it will use before it writes what for.
                                Some("content_block_start") => turn.wants(&line["event"]["content_block"]["name"]),
                                Some("content_block_delta") => {
                                    let delta = &line["event"]["delta"];
                                    whole = turn.hears(delta["text"].as_str().unwrap_or_default());
                                    whole.extend(delta["partial_json"].as_str().and_then(|part| turn.says_along(part)));
                                }
                                Some("content_block_stop") => { turn.tool.clear(); whole.extend(turn.leaves()); }
                                _ => {}
                            }
                        }
                        Some("result") => {
                            turn.is_whole = !turn.is_shut && line["is_error"] != true;
                            if state.is_none() || turn.counts.is_some() || turn.is_shut { return; }
                            // It is through before they are, and its answer waits for them.
                            (is_through, until) = (true, Instant::now() + THEY_GO_ON);
                        }
                        _ => {}
                    }
                    if !whole.is_empty() { turn.first.get_or_insert(start.elapsed()); turn.will_say(whole); if state.is_some() { self.lets_out(turn); } }
                    if !turn.is_nothing() && !is_through && !turn.is_shut { until = Instant::now() + GOES_ON; }
                }
                Ok(Comes::Over(run)) if run == self.run => { self.program = None; return; }
                Ok(Comes::Reply(run, reply)) if run == self.run => {
                    let id = &reply["response"]["request_id"];
                    turn.open.retain(|open| open != id);
                    turn.comes_back(id, &reply["response"]["response"]["mcp_response"]["result"]);
                    if let Some(program) = &mut self.program { program.write(&reply); }
                    if !turn.is_shut { until = Instant::now() + GOES_ON; }
                }
                Ok(Comes::Line(..) | Comes::Reply(..) | Comes::Over(_)) => {}
                // That was all they wanted to say, so now it counts.
                Ok(Comes::Words(heard)) if state.is_some_and(|state| !heard.is_off(state)) && turn.counts.is_none() && !turn.is_shut && is_the_same(&turn.asked, &heard.words) => {
                    turn.counts = Some(heard);
                    self.lets_out(turn);
                    for line in std::mem::take(&mut turn.waiting) { self.is_asked(turn, state, &line); }
                    if is_through { return; }
                }
                Ok(Comes::SoFar(..)) if turn.counts.is_some() => {}
                // They went on talking, or want quiet: what it was about to say is not the answer anymore.
                Ok(newer @ (Comes::Words(_) | Comes::SoFar(..) | Comes::Stop)) => {
                    if state.is_none() && matches!(newer, Comes::Words(_)) { somebody_waits.get_or_insert_with(|| waits_until(self)); }
                    if !matches!(newer, Comes::Stop) { self.later.push_back(newer); }
                    if is_through { return; }
                    if state.is_some() && !turn.is_shut {
                        turn.went_on = true;
                        until = self.breaks_off(turn);
                    }
                }
                Ok(news) => self.later.push_back(news),
                Err(RecvTimeoutError::Timeout) if is_through => return,
                Err(RecvTimeoutError::Timeout) if somebody_waits.is_some_and(|most| most < until) => {
                    somebody_waits = None;
                    if let Some(state) = self.state.upgrade() { self.passes_on(&state); }
                }
                // It doesn't start, or doesn't even stop when it is told to.
                Err(RecvTimeoutError::Timeout) if turn.is_shut || state.is_none() => { self.program = None; return; }
                // A tool is at work, or waits for the person's yes.
                Err(RecvTimeoutError::Timeout) if !turn.open.is_empty() => until = Instant::now() + GOES_ON,
                Err(RecvTimeoutError::Timeout) => until = self.breaks_off(turn),
                Err(RecvTimeoutError::Disconnected) => return,
            }
        }
    }

    /// Nobody waits for the rest of it. What it was about to do was not done, and it hears that. So long it has to stop.
    fn breaks_off(&mut self, turn: &mut Turn) -> Instant {
        turn.is_shut = true;
        for line in std::mem::take(&mut turn.waiting) { self.gives_back(&line, &says("not_done"), true); }
        if let Some(program) = &mut self.program { program.write(&json!({ "type": "control_request", "request_id": "enough", "request": { "subtype": "interrupt" } })); }
        Instant::now() + STOPS
    }

    /// What a tool gives back when this half answers for it. Whoever asks whether a tool may be used wants a yes or a no.
    fn gives_back(&mut self, line: &Value, words: &str, is_error: bool) {
        let message = &line["request"]["message"];
        let is_no = is_error && message["params"]["name"] == "act" && message["params"]["arguments"].get("tool_name").is_some();
        let words = if is_no { json!({ "behavior": "deny", "message": words }).to_string() } else { words.to_string() };
        let answer = json!({ "jsonrpc": "2.0", "id": message["id"], "result": { "isError": is_error && !is_no, "content": [{ "type": "text", "text": words }] } });
        if let Some(program) = &mut self.program { program.write(&json!({ "type": "control_response", "response": { "subtype": "success", "request_id": line["request_id"], "response": { "mcp_response": answer } } })); }
    }

    /// Says what it has to say, once it counts. Until then it only draws breath for it.
    fn lets_out(&self, turn: &mut Turn) {
        if let Some(heard) = &turn.counts { return turn.unsaid.drain(..).for_each(|sentence| self.mouth.says(sentence, heard.turn_number, heard.stops)); }
        for (words, _) in turn.unsaid.iter().take(MADE_AHEAD).skip(turn.made) { self.mouth.draws_breath(words, None); }
        turn.made = turn.unsaid.len();
    }

    /// The model asks for its tools, or uses one, as over any MCP connection. The answer goes back over the same pipe.
    fn is_asked(&mut self, turn: &mut Turn, state: Option<&Arc<ServiceState>>, line: &Value) {
        let (id, mut message) = (line["request_id"].clone(), line["request"]["message"].clone());
        // The words that came along were heard already. They are nothing the tool knows, and nothing to ask the person about.
        for asks in ["/params/arguments", "/params/arguments/input"] {
            if let Some(asks) = message.pointer_mut(asks).and_then(Value::as_object_mut) { asks.remove("aloud"); }
        }
        if message["method"] == "tools/call" {
            let Some(state) = state else { return self.gives_back(line, &says("only_talks"), true) };
            if turn.is_shut { return self.gives_back(line, &says("not_done"), true); }
            // What it has begun to say comes before what it does.
            let begun = turn.leaves();
            turn.will_say(begun);
            self.lets_out(turn);
            let (tool, asks) = (message["params"]["name"].as_str().unwrap_or_default(), &message["params"]["arguments"]);
            // Its program asks first whether it may. The person decides that, but nobody needs a yes to write to themselves.
            let is_question = tool == "act" && asks.get("action").is_none() && asks.get("tool_name").is_some();
            let (wants, asks) = if is_question { (asks["tool_name"].as_str().unwrap_or_default(), &asks["input"]) } else { (tool, asks) };
            let errand = its_errand(state, &self.chat.key, &self.me, wants, asks);
            let may = self.may(wants, asks).filter(|_| is_question);
            let is = if is_question { message["params"]["arguments"]["tool_use_id"].clone() } else { id.clone() };
            if !is_question || may == Some("change") {
                turn.hands.retain(|it| it.id != is);
                turn.did.push(Did { id: is, tool: wants.to_string(), what: format!("{wants} {asks}"), only_looks: false, came: None });
            }
            turn.begun = is_question || errand.is_none();
            match errand {
                errand if is_question && (may.is_some() || errand.is_some()) => return self.gives_back(line, &json!({ "behavior": "allow", "updatedInput": asks }).to_string(), false),
                Some(what) => {
                    let (answered, asked) = turn.counts.as_ref().map(|heard| (heard.line.answered.clone(), heard.words.clone())).unwrap_or_default();
                    let form = to_the_chat(if turn.has_said() { "answered" } else { "unanswered" });
                    let done = self.hands_on(state, answered + &with(&form, &[("what", &what), ("said", &turn.said)]), &what, &asked, true);
                    turn.handed = done.as_ref().ok().copied().or(turn.handed);
                    turn.comes_back(&id, &done.as_ref().err().map_or(Value::Null, |why| json!({ "isError": true, "content": why })));
                    let begun = says("begun");
                    return self.gives_back(line, done.as_ref().err().map_or(begun.as_str(), String::as_str), done.is_err());
                }
                None => turn.open.push(id.clone()),
            }
        }
        let reply = move |response: Value| json!({ "type": "control_response", "response": { "subtype": "success", "request_id": id, "response": response } });
        if line["request"]["subtype"] != "mcp_message" {
            if let Some(program) = &mut self.program { program.write(&reply(json!({}))); }
            return;
        }
        // Some tools wait for the person, who can say something meanwhile.
        let (tools, door, run, along) = (Arc::clone(&self.tools), self.door.clone(), self.run, self.named(&says("aloud")));
        let _ = thread::Builder::new().name("xdive-quick-half-does".to_string()).spawn(move || {
            let answer = tools.answers(&message).map_or_else(|| json!({ "jsonrpc": "2.0", "id": message["id"], "result": {} }), |answer| with_words(answer, &along));
            let _ = door.send(Comes::Reply(run, reply(json!({ "mcp_response": answer }))));
        });
    }

    /// What it does with this file without a question, as its chat may: `change` it, or only `look` at it.
    fn may(&self, tool: &str, asks: &Value) -> Option<&'static str> {
        let is_there = |place: &PathBuf| Some(PathBuf::from(asks["file_path"].as_str()?).canonicalize().ok()?.starts_with(place.canonicalize().ok()?));
        let how = ["change", "look"].into_iter().find(|how| self.row["hands"][*how].as_array().is_some_and(|tools| tools.iter().any(|it| it == tool)))?;
        self.unasked.as_ref().and_then(is_there).filter(|is| *is).map(|_| how)
    }

    /// Gives its chat a line, with all it hasn't heard of yet. When it can't be reached, the person is told what they `asked` and why. Back
    /// comes the turn it belongs to.
    fn hands_on(&self, state: &Arc<ServiceState>, mut line: String, what: &str, asked: &str, answers: bool) -> Result<u64, String> {
        let (key, who, halves) = (&self.chat.key, self.chat.looks_up(state), state.live_halves());
        state.room().add_notice(key, &mut line);
        let untold = held(&halves.untold).get(key).cloned();
        state.add_untold(key, &mut line);
        held(&halves.errands).push(Errand { key: key.clone(), what: what.to_string(), line: line.trim().to_string(), since_ms: crate::state::now_unix_ms(), answers });
        let turn_number = state.current_turn_number();
        let who = std::slice::from_ref(&who);
        // Whoever listens has it now, and answers out loud itself.
        let told = if state.enqueue_heard_line(&line, who).is_empty() {
            let (rules, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
            state.dispatch_with_rules(who, &line, "voice", rules, catalog)
        } else {
            halves.is_through_with(key, &line);
            return Ok(turn_number);
        };
        let Some(missed) = told.iter().find(|told| crate::said::is_missed(told)) else { return Ok(turn_number) };
        halves.is_through_with(key, &line);
        if let Some(untold) = untold { held(&halves.untold).entry(key.clone()).or_default().splice(0..0, untold); }
        Err(state.tell_it_was_missed(missed, asked))
    }
}

/// What it writes to itself is for its chat. So is what it writes to somebody who isn't here, because the chat has other ways to reach them, and
/// what somebody has to write for a while before it's there.
fn its_errand(state: &ServiceState, key: &str, me: &str, tool: &str, asks: &Value) -> Option<String> {
    if !tool.ends_with("xdive_steer") {
        let cfg = load_config(Some(&state.data_dir_resolved()));
        let (name, longer) = cfg["takes_longer"].as_object()?.iter().find(|(name, _)| tool.ends_with(name.as_str()))?;
        let is_one = longer.as_object()?.iter().any(|(field, of)| of.as_array().is_some_and(|of| of.contains(&asks[field])));
        return is_one.then(|| format!("{name} {asks}"));
    }
    let to: Vec<&str> = asks["targeted_actor_ids"].as_array()?.iter().filter_map(Value::as_str).collect();
    let what = asks["text"].as_str().unwrap_or_default();
    if to.is_empty() { return None; }
    if to.iter().all(|name| name.eq_ignore_ascii_case(me) || state.line_key(name, &mut None) == key) { return Some(what.to_string()); }
    let listed = state.list_actors(None);
    let is_here = |name: &&str| listed["actors"].as_array().is_some_and(|rows| crate::chats::who_is(rows, name).is_some());
    (!to.iter().any(is_here)).then(|| with(&to_the_chat("to_somebody"), &[("who", &to.join(", ")), ("what", what)]))
}

/// If these are its tools: each one takes the words that are heard while it is done. What it writes is spoken anyway, so it has none for speaking.
fn with_words(mut answer: Value, along: &str) -> Value {
    let Some(tools) = answer["result"]["tools"].as_array_mut() else { return answer };
    tools.retain(|tool| tool["name"] != "xdive_say");
    for asks in tools.iter_mut().map(|tool| &mut tool["inputSchema"]) {
        asks["properties"]["aloud"] = json!({ "type": "string", "description": along });
        if !asks["required"].is_array() { asks["required"] = json!([]); }
        if let Some(needs) = asks["required"].as_array_mut() { needs.insert(0, json!("aloud")); }
    }
    answer
}

/// Its own folder, which only this person can read, with the settings its row puts there. Back comes the empty one in it where it works.
fn lays_out(alone: &Path, files: &Value) -> Result<PathBuf, String> {
    let here = alone.join("here");
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(&here).map_err(|why| why.to_string())?;
    for (name, what) in files.as_object().into_iter().flatten() { crate::harness_attach::atomic_write_text(&alone.join(name), &what.to_string(), 0o600)?; }
    Ok(here)
}

/// From the person's settings only what the program signs in with comes along, and what keeps watch over its hands: from every file that holds in
/// this folder, as the program itself puts them together.
fn signs_in_with(row: &Value, folder: &Path) -> String {
    let (home, folder, root) = (std::env::var("HOME").unwrap_or_default(), folder.to_string_lossy(), begins_at(folder));
    let named = |path: &Value| with(path.as_str().unwrap_or_default(), &[("home", &home), ("folder", &folder), ("root", &root.to_string_lossy())]);
    let mut ours = json!({});
    for (nth, file) in row["files"].as_array().into_iter().flatten().enumerate() {
        let theirs: Value = std::fs::read(named(&file[0])).ok().and_then(|bytes| serde_json::from_slice(&bytes).ok()).unwrap_or_default();
        let rules_at = named(&file[1]);
        let signs_in = row["keys"].as_array().into_iter().flatten().filter_map(|key| Some((key.as_str()?, key.as_str()?))).filter(|_| nth == 0);
        for (key, goes_to) in signs_in.chain(row["watch"].as_object().into_iter().flatten().filter_map(|(key, goes_to)| Some((key.as_str(), goes_to.as_str()?)))) {
            // A dot goes into an object.
            let Some(mut value) = theirs.pointer(&format!("/{}", key.replace('.', "/"))).cloned() else { continue };
            // One slash means the place of the file a rule stands in, and this one will stand somewhere else.
            for rule in value.as_array_mut().into_iter().flatten() {
                let Some((tool, path)) = rule.as_str().and_then(|rule| rule.split_once("(/")).filter(|(_, path)| !path.starts_with('/')) else { continue };
                *rule = json!(format!("{tool}(/{rules_at}/{path}"));
            }
            let at = goes_to.split('.').fold(&mut ours, |at, part| &mut at[part]);
            match (at.as_array_mut(), value) {
                (Some(all), Value::Array(more)) => all.extend(more),
                (_, value) => *at = value,
            }
        }
    }
    ours.to_string()
}

/// Where the repository of this folder begins, the first of its working trees: there the program keeps the settings nobody shares.
fn begins_at(folder: &Path) -> PathBuf {
    let Some(begins) = folder.ancestors().find(|at| at.join(".git").exists()) else { return folder.to_path_buf() };
    let points_to = std::fs::read_to_string(begins.join(".git")).unwrap_or_default();
    points_to.strip_prefix("gitdir: ").and_then(|to| to.split_once("/.git/worktrees/")).map_or_else(|| begins.to_path_buf(), |(first, _)| PathBuf::from(first))
}

#[cfg(test)]
pub(crate) fn row_of(program: &str) -> Value {
    resolve_program_row(None, program).unwrap_or(Value::Null)
}

/// Stands at the door of this AI, so a test hears what its quick half would think ahead about.
#[cfg(test)]
pub(crate) fn listens_at(state: &ServiceState, who: &str) -> impl Fn(Duration) -> Option<String> {
    let (to, comes) = mpsc::channel();
    held(&state.live_halves().doors).insert(state.line_key(who, &mut None), Door { to, eyes: Eyes::new(|| None) });
    move |within| match comes.recv_timeout(within) { Ok(Comes::SoFar(words, _)) => Some(words), _ => None }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::sync::atomic::AtomicBool;
    use crate::state::{ServiceConfig, ServiceState};
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn a_sentence_leaves_as_soon_as_it_is_whole() {
        let mut turn = Turn::default();
        assert_eq!(turn.hears("Low Tide. Its one deep "), ["Low Tide."]);
        assert_eq!(turn.hears("drum, "), [""; 0]);
        assert_eq!(turn.hears("the best one, costs 1.5 dollars"), [""; 0]);
        assert_eq!(turn.hears(".\" And"), ["Its one deep drum, the best one, costs 1.5 dollars.\""]);
        assert_eq!(turn.leaves().as_deref(), Some("And"));
        assert_eq!(turn.said, "Low Tide. Its one deep drum, the best one, costs 1.5 dollars.\" And");
        assert_eq!(turn.hears("\u{597d}\u{7684}\u{3002}\u{5f00}\u{59cb}"), ["\u{597d}\u{7684}\u{3002}"]);
        // Nobody waits for the end of a long first sentence.
        let mut turn = Turn::default();
        assert_eq!(turn.hears("Yes, the 1,000 letters are ready, and"), ["Yes, the 1,000 letters are ready,"]);
        assert_eq!(turn.hears(" Ben, who prints them, has them. "), ["and Ben, who prints them, has them."]);
        assert_eq!(turn.hears("Edda climbs the stairs... and lights the lamp. … and"), ["Edda climbs the stairs... and lights the lamp.", "…"]);
    }

    pub(crate) struct Test {
        dir: PathBuf,
        state: Arc<ServiceState>,
        door: Door,
        events: Receiver<String>,
        who: String,
        key: String,
    }

    impl Drop for Test {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    impl Test {
        pub(crate) fn dir(&self) -> &Path {
            &self.dir
        }

        /// What lies in the folder for papers.
        pub(crate) fn papers(&self) -> Vec<PathBuf> {
            std::fs::read_dir(papers_of(&self.state)).into_iter().flatten().flatten().map(|file| file.path()).collect()
        }

        /// What the service does first when it starts.
        pub(crate) fn starts_again(&self) {
            clears_papers(&self.state);
        }

        /// Its chat has finished something.
        pub(crate) fn chat_brings(&self, answer: &str) {
            self.door.send(Comes::News(self.news(answer, None))).unwrap();
        }

        /// They speak, and everything older than that isn't said anymore.
        pub(crate) fn speaks_over(&self) {
            self.state.open_user_turn(std::slice::from_ref(&self.who), false, false);
        }

        /// The person is there, with an app that shows them questions.
        pub(crate) fn has_a_person(&self) -> Person {
            let socket = self.dir.join("control.sock");
            let server = crate::socket::SocketServer::bind(socket.clone()).unwrap();
            let (service, stop) = (Arc::clone(&self.state), Arc::new(AtomicBool::new(false)));
            let done = Arc::clone(&stop);
            thread::spawn(move || server.run(service, done));
            let (tell, asked) = mpsc::channel();
            self.state.computer_rpc().attach_session_owned("person", true, tell);
            Person { state: Arc::clone(&self.state), asked, stop, socket }
        }

        pub(crate) fn heard(&self) -> String {
            std::fs::read_to_string(self.dir.join("heard.log")).unwrap_or_default()
        }

        /// What its chat got, once these words are there.
        pub(crate) fn chat_got(&self, words: &str) -> String {
            let got = || std::fs::read_to_string(self.dir.join("chat.log")).unwrap_or_default();
            comes_true(|| got().contains(words));
            got()
        }

        pub(crate) fn told(&self, words: &str) {
            let line = ItsLine { asks: format!("[voice] {words}"), answered: words.into() };
            self.door.send(Comes::Words(Heard { words: words.into(), line, turn_number: self.state.current_turn_number(), stops: self.state.live_halves().stops(), owed: None })).unwrap();
        }

        /// They stop for a moment. Gives whether what they said so far was taken for a wish.
        pub(crate) fn so_far(&self, words: &str) -> Arc<AtomicBool> {
            let is_a_wish = Arc::new(AtomicBool::new(false));
            let wish = Arc::clone(&is_a_wish);
            self.door.send(Comes::SoFar(words.into(), Box::new(move || wish.store(true, Ordering::Release)))).unwrap();
            is_a_wish
        }

        fn news(&self, answer: &str, went_wrong: Option<&str>) -> News {
            News { answer: answer.into(), went_wrong: went_wrong.map(String::from), rules: json!({}), since: self.state.current_turn_number(), stops: self.state.live_halves().stops(), voice_requested: true }
        }

        /// Everything that came before these words, if they came at all.
        pub(crate) fn before(&self, words: &str) -> Option<String> {
            let mut all = String::new();
            while let Ok(event) = self.events.recv_timeout(Duration::from_secs(6)) {
                if event.contains(words) { return Some(all); }
                all += &event;
            }
            None
        }

        pub(crate) fn shown(&self, words: &str) -> bool {
            self.before(words).is_some()
        }

        /// What is shown in this time.
        pub(crate) fn meanwhile(&self, ms: u64) -> String {
            thread::sleep(Duration::from_millis(ms));
            self.events.try_iter().collect()
        }

        fn has_grant(&self) -> bool {
            self.state.has_user_turn_grant(Some(&self.who), None, false, true)
        }
    }

    pub(crate) struct Person {
        state: Arc<ServiceState>,
        asked: Receiver<String>,
        stop: Arc<AtomicBool>,
        socket: PathBuf,
    }

    impl Person {
        pub(crate) fn is_asked(&self) -> Value {
            loop {
                let said: Value = serde_json::from_str(&self.asked.recv_timeout(Duration::from_secs(8)).expect("nobody asked them")).unwrap();
                if said["type"] == "confirm.request" { return said["data"].clone(); }
            }
        }

        pub(crate) fn says(&self, question: &Value, yes: bool) {
            self.state.computer_rpc().resolve_confirm_reply(question["confirm_id"].as_str().unwrap(), yes);
        }
    }

    impl Drop for Person {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::Release);
            let _ = std::os::unix::net::UnixStream::connect(&self.socket);
        }
    }

    pub(crate) fn comes_true(is_so: impl Fn() -> bool) -> bool {
        (0..300).any(|_| is_so() || { thread::sleep(Duration::from_millis(50)); false })
    }

    /// A quick model's program, as small as it can be: it answers each line with what `case` says for it. Nothing can wake its chat.
    fn half(tag: &str, cases: &str) -> Test {
        half_of(tag, cases, None)
    }

    /// The same with a chat that is a small program too: it keeps what it gets, and does this.
    fn half_of(tag: &str, cases: &str, chat: Option<&str>) -> Test {
        half_with(tag, cases, chat, "acceptEdits")
    }

    /// And its chat may do this without a question.
    fn half_with(tag: &str, cases: &str, chat: Option<&str>, rights: &'static str) -> Test {
        half_in(tag, chat, rights, |dir| {
            let script = format!(r#"
cp "$1" {dir}/page; cp "$2" {dir}/sign-in; ls -l "$1" "$2" > {dir}/papers.log
says() {{ printf '{{"type":"stream_event","event":{{"type":"content_block_delta","delta":{{"type":"text_delta","text":"%s"}}}}}}\n{{"type":"stream_event","event":{{"type":"content_block_stop"}}}}\n' "$1"; }}
uses() {{ printf '{{"type":"control_request","request_id":"t","request":{{"subtype":"mcp_message","server_name":"xdive","message":{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"%s","arguments":%s}}}}}}}}\n' "$1" "$2"; read -r got; printf '%s\n' "$got" >> {dir}/heard.log; }}
hand() {{ printf '{{"type":"assistant","message":{{"content":[{{"type":"tool_use","id":"own","name":"%s","input":{{"file_path":"song.txt"}}}}]}}}}\n{{"type":"user","message":{{"content":[{{"type":"tool_result","tool_use_id":"own","is_error":%s,"content":"%s"}}]}}}}\n' "$1" "$2" "$3"; }}
over() {{ is_open=; printf '{{"type":"result"}}\n'; }}
while read -r line; do printf '%s\n' "$line" >> {dir}/heard.log; case "$line" in *'"interrupt"'*) [ "$is_open" ] && over;; *'"type":"user"'*) is_open=1; case "$line" in {cases} *) says Hey.; over;; esac;; esac; done"#, dir = dir.display());
            json!({ "run": ["sh", "-c", script, "sh", "{page}", "{sign_in}"], "hands": row_of("claude-code")["hands"] })
        })
    }

    /// The same with the row of its program, which gets to know the folder of the test.
    pub(crate) fn half_in(tag: &str, chat: Option<&str>, rights: &'static str, row: impl Fn(&Path) -> Value) -> Test {
        let dir = std::env::temp_dir().join(format!("xdive-live-half-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let state = Arc::new(ServiceState::new(ServiceConfig { socket_path: dir.join("control.sock"), http_port: 0, enable_native_engines: false, auto_approve_rules_path: dir.join("rules.json"), ..Default::default() }));
        state.surfaces_party().attach_owner(Arc::downgrade(&state));
        let (mut who, mut key) = ("bot".to_string(), "key".to_string());
        if let Some(does) = chat {
            let program = dir.join("chat.sh");
            std::fs::write(&program, format!("#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{}/chat.log'\n{does}\n", dir.display())).unwrap();
            std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
            state.add_custom_adapter(&json!({ "id": "its-chat", "name": "Bot", "harness_kind": "turn", "command": format!("'{}'", program.display()) })).unwrap();
            who = state.spawn_peer(json!({ "adapter_id": "its-chat", "harness_kind": "turn", "name": "Bot" }).as_object().unwrap()).unwrap()["peer"]["id"].as_str().unwrap().to_string();
            key = state.line_key(&who, &mut None);
        }
        let (_, events) = state.subscribe_ws();
        let lines = [json!({ "ms": 1_798_452_000_000_i64, "whose": "ai", "text": "The drum hits at second 11." }), json!({ "ms": 1_798_452_004_000_i64, "whose": "did", "text": "Write song.txt" })];
        let place = dir.join("work");
        std::fs::create_dir_all(&place).unwrap();
        let record = move |since: Option<&str>| Some(json!({ "program": "claude-code", "mark": "1", "lines": if since.is_some() { &lines[..0] } else { &lines[..] }, "keeps": { "folder": place, "rights": rights } }));
        let door = Half::wakes(&state, &who, key.clone(), row(&dir), Box::new(record)).unwrap();
        held(&state.live_halves().doors).insert(key.clone(), door.clone());
        Test { dir, state, door, events, who, key }
    }

    /// Writes to itself that something is to be done.
    const ERRAND: &str = r#"uses xdive_steer '{"targeted_actor_ids":["Bot"],"text":"change the first line"}'"#;

    #[test]
    fn it_answers_at_once_and_what_the_chat_brings_comes_after_it() {
        let test = half("answers", "*'is done'*'The new text is saved'*) says 'It is in.'; over;; *'Which one'*) says 'Low Tide.'; over;;");
        let before = crate::state::now_unix_ms();
        test.told("Which one do you like?");
        test.door.send(Comes::News(test.news("The new text is saved.", None))).unwrap();
        assert!(test.shown("Low Tide."));
        assert!(!test.state.chats().spoke_since(&test.state.line_key(&test.who, &mut None), before), "what its chat brings after that is still news");
        // The person has said something else meanwhile. What the chat worked on is theirs all the same.
        test.state.open_user_turn(&["another".to_string()], false, false);
        assert!(!test.before("It is in.").expect("in the words in which they talk with each other").contains("The new text is saved."));
        assert!(test.heard().contains("In the background you're doing nothing"), "{}", test.heard());
        let page = std::fs::read_to_string(test.dir.join("page")).unwrap();
        assert!(page.contains("bot: The drum hits at second 11.\n") && page.contains("bot did: Write song.txt"), "its record is in its hands: {page}");
    }

    #[test]
    fn a_tool_that_goes_wrong_says_why_and_one_that_is_not_there_does_too() {
        let test = half("tools", r#"*'Do it'*) says 'I do it.'; uses fly '{"to":"Mars"}'; says 'That did not work.'; over;;"#);
        test.told("Do it");
        assert!(test.shown("I do it.") && test.shown("That did not work."), "nothing was done, so it goes on talking");
        assert!(test.heard().contains("There is no tool called fly."), "{}", test.heard());
    }

    /// The same tool as `uses`, written in pieces first, as a model writes it.
    fn writes(tool: &str, asks: &str) -> String {
        let letters: Vec<char> = asks.chars().collect();
        let part = |part: &[char]| json!({ "type": "stream_event", "event": { "type": "content_block_delta", "delta": { "type": "input_json_delta", "partial_json": part.iter().collect::<String>() } } });
        let begins = json!({ "type": "stream_event", "event": { "type": "content_block_start", "content_block": { "type": "tool_use", "name": format!("mcp__xdive__{tool}") } } });
        format!("printf '%s\\n' '{begins}'; ") + &letters.chunks(7).map(|piece| format!("printf '%s\\n' '{}'; ", part(piece))).collect::<String>() + &format!("sleep 0.4; uses {tool} '{asks}'")
    }

    #[test]
    fn what_it_says_while_it_does_something_comes_with_the_tool() {
        let test = half_of("along", &format!("*'Drums off'*) {}; {}; {}; says -; over;;", writes("fly", r#"{"aloud":"The \"drums\" are off.","to":"Mars"}"#),
            writes("xdive_steer", r#"{"aloud":"I look for the song.","targeted_actor_ids":["Bot"],"text":"find the song"}"#), writes("swim", r#"{"aloud":"","to":"Ida"}"#)), Some("echo -"));
        test.told("Drums off, and find me the song");
        assert!(test.shown(r#"The \"drums\" are off."#));
        assert!(!test.heard().contains("There is no tool called fly."), "it's heard before the tool is there: {}", test.heard());
        assert!(test.shown("I look for the song."));
        assert!(comes_true(|| test.heard().contains("There is no tool called swim.")));
        let got = test.chat_got("find the song");
        assert!(got.contains(r#"The "drums" are off. I look for the song."#) && !got.contains("aloud"), "{got}");
    }

    #[test]
    fn when_it_tries_another_way_they_do_not_hear_the_same_again() {
        let test = half("another-way", &format!("*'Show me'*) {}; {}; says 'I cannot find it.'; over;;", writes("fly", r#"{"aloud":"Up there.","to":"Mars"}"#), writes("swim", r#"{"aloud":"Up there!"}"#)));
        test.told("Show me");
        assert_eq!(test.before("I cannot find it.").expect("it says how it went").matches("Up there").count(), 1);
    }

    #[test]
    fn its_tools_ask_for_the_words_first_and_no_tool_knows_them_itself() {
        let tools = with_words(json!({ "result": { "tools": crate::mcp_stdio::tool_definitions() } }), "What Ada hears.");
        let tools = tools["result"]["tools"].as_array().unwrap();
        assert!(!tools.is_empty() && tools.iter().all(|tool| tool["name"] != "xdive_say" && tool["inputSchema"]["required"][0] == "aloud" && tool["inputSchema"]["properties"]["aloud"]["description"] == "What Ada hears."));
        assert!(crate::mcp_stdio::tool_definitions().iter().all(|tool| tool["inputSchema"]["properties"]["aloud"].is_null()));
    }

    #[test]
    fn what_they_say_in_quick_succession_gets_one_answer() {
        let test = half("together", "*'And the second'*) says 'To both.'; over;; *'The first'*) sleep 0.6; says 'To the first.'; over;;");
        test.told("The first");
        thread::sleep(Duration::from_millis(250));
        test.told("And the second");
        assert!(!test.before("To both.").expect("an answer to all of it").contains("To the first."));
        assert!(test.heard().lines().any(|line| line.contains("The first\\nAnd the second")), "{}", test.heard());
    }

    #[test]
    fn it_thinks_ahead_and_says_nothing_before_they_have_finished() {
        let test = half("ahead", "*'Which one'*) says 'Low Tide.'; over;;");
        let is_a_wish = test.so_far("Which one do you like");
        assert!(!test.meanwhile(700).contains("Low Tide."), "they may go on");
        assert!(!is_a_wish.load(Ordering::Acquire));
        test.told("Which one do you like?");
        assert!(test.shown("Low Tide."));
        assert_eq!(test.heard().matches("Which one do you like").count(), 1, "it is asked once: {}", test.heard());
    }

    #[test]
    fn what_it_wanted_to_do_is_not_done_when_they_go_on() {
        let test = half("goes-on", r#"*'no, leave it'*) says 'I leave it.'; over;; *'Call Ida'*) says 'I call Ida.'; uses fly '{"to":"Ida"}'; says 'Done.'; over;;"#);
        test.so_far("Call Ida");
        thread::sleep(Duration::from_millis(700));
        test.told("Call Ida, no, leave it");
        let before = test.before("I leave it.").expect("an answer to all of it");
        assert!(!before.contains("I call Ida.") && !before.contains("Done."));
        let heard = test.heard();
        assert!(!heard.contains("There is no tool called fly.") && heard.contains(&says("not_done")) && heard.contains(says("went_on").trim_end()), "{heard}");
    }

    #[test]
    fn what_it_can_do_at_once_is_a_wish_and_what_it_hands_on_may_get_longer() {
        let slowly = writes("fly", "{}").replace("sleep 0.4", "sleep 3");
        let errand = writes("xdive_steer", r#"{"aloud":"I change it.","targeted_actor_ids":["Bot"],"text":"change it"}"#);
        let test = half_of("wish", &format!("*'Stop the song'*) {slowly}; over;; *'Next one'*) uses fly '{{}}'; over;; *'Change'*) {errand}; over;;"), Some("echo -"));
        let start = Instant::now();
        let is_a_wish = test.so_far("Stop the song");
        assert!(comes_true(|| is_a_wish.load(Ordering::Acquire)) && start.elapsed() < Duration::from_secs(3), "its name is enough: {:?}", start.elapsed());
        assert!(!test.heard().contains("There is no tool called fly."), "it isn't done before it counts");
        test.told("Stop the song.");
        assert!(comes_true(|| test.heard().contains("There is no tool called fly.")));
        // One that tells its tools only when they are whole.
        let is_a_wish = test.so_far("Next one");
        assert!(comes_true(|| is_a_wish.load(Ordering::Acquire)));
        let is_a_wish = test.so_far("Change the first line");
        thread::sleep(Duration::from_millis(1_200));
        assert!(!is_a_wish.load(Ordering::Acquire));
    }

    #[test]
    fn what_they_spoke_over_is_answered_and_done_all_the_same() {
        let slowly = writes("fly", r#"{"aloud":"I call her.","to":"Ida"}"#).replace("sleep 0.4", "sleep 1.2");
        let looks = writes("swim", r#"{"aloud":"I look."}"#);
        let test = half("owed", &format!("*'Still open'*'Call Ida'*) uses fly '{{\"to\":\"Ida\"}}'; says 'Ida is called.'; over;; *'Still open'*'Which one'*) says 'Low Tide.'; over;; \
            *'What time'*) says 'It is ten.'; over;; *'Which one'*) {looks}; sleep 1.2; over;; *'Call Ida'*) {slowly}; over;;"));
        // They speak on while it still writes what the tool is to do.
        test.told("Call Ida");
        assert!(test.shown("I call her."));
        test.told("What time is it?");
        assert!(!test.before("It is ten.").expect("their last words come first").contains("Ida is called."));
        assert!(test.shown("Ida is called."), "{}", test.heard());
        assert_eq!(test.heard().matches("There is no tool called fly.").count(), 1, "{}", test.heard());
        // They speak on when it has looked for something, and nobody has heard what it found.
        test.told("Which one do you like?");
        assert!(comes_true(|| test.heard().contains("There is no tool called swim.")));
        test.told("What time will it be?");
        assert!(!test.before("It is ten.").expect("their last words come first").contains("Low Tide."));
        assert!(test.shown("Low Tide."), "{}", test.heard());
        assert!(!test.meanwhile(700).contains("Low Tide.") && test.heard().matches("Still open").count() == 2, "once: {}", test.heard());
        assert!(test.heard().contains("(you did: swim {}, and this came back: There is no tool called swim.") && test.heard().matches(&says("nothing_happened")).count() == 1, "it hears what it has done for it already: {}", test.heard());
    }

    #[test]
    fn what_is_owed_stays_apart_from_new_words_and_is_gone_when_they_want_quiet() {
        let slowly = writes("fly", r#"{"aloud":"I call.","to":"Ida"}"#).replace("sleep 0.4", "sleep 0.8");
        let test = half("apart", &format!("*'Still open'*) sleep 0.8; says 'She is called.'; over;; *'Call'*) {slowly}; over;; *'What time'*) sleep 0.8; says 'It is ten.'; over;; *'on'*) says 'Yes.'; over;;"));
        let is_asked = |times: usize| comes_true(|| test.heard().matches("Still open").count() == times);
        test.told("Call Ida");
        assert!(test.shown("I call."));
        test.told("Music on");
        assert!(is_asked(1), "{}", test.heard());
        // They speak on once more. It is still from before, and no part of what they say now.
        test.told("Lights on");
        assert!(is_asked(2), "{}", test.heard());
        assert!(test.shown("She is called."));
        assert!(!test.heard().contains("Call Ida\\nMusic on") && !test.heard().contains("Call Ida\\nLights on"), "{}", test.heard());
        // While something is still open, they want quiet.
        test.told("Call Ben");
        assert!(test.shown("I call."));
        test.told("What time is it?");
        assert!(comes_true(|| test.heard().contains("What time")));
        test.state.live_halves().stop();
        thread::sleep(Duration::from_millis(1_500));
        test.told("Come on");
        assert!(!test.before("Yes.").expect("an answer to that").contains("called"));
        assert!(!test.meanwhile(700).contains("called") && is_asked(2), "{}", test.heard());
    }

    #[test]
    fn an_errand_they_speak_over_is_handed_on_once() {
        let silent = ERRAND.replace(r#""text""#, r#""aloud":"","text""#);
        let test = half_of("once", &format!("*'Change it'*) {silent}; sleep 1.2; over;; *'What time'*) says 'It is ten.'; over;;"), Some("echo -"));
        test.told("Change it");
        assert!(test.chat_got("change the first line").contains("change the first line"));
        test.told("What time is it?");
        assert!(test.shown("It is ten."));
        thread::sleep(Duration::from_millis(700));
        assert!(!test.heard().contains("Still open") && test.chat_got("change the first line").matches("change the first line").count() == 1, "{}", test.heard());
    }

    #[test]
    fn what_they_have_not_heard_comes_with_their_next_words() {
        let test = half("unheard", "*'And then'*) says 'Three.'; over;; *'Go on'*) says 'Two onions.'; over;; *'Read it'*) sleep 0.6; says 'One onion.'; says 'Two onions.'; over;;");
        test.told("Read it");
        assert!(comes_true(|| test.heard().contains("Read it")));
        // They speak on, and everything older than that isn't said anymore.
        test.state.open_user_turn(std::slice::from_ref(&test.who), false, false);
        assert!(!test.meanwhile(1_200).contains("onion"));
        // It thinks ahead about what they have said so far, and they go on.
        test.so_far("Go");
        assert!(comes_true(|| test.heard().contains("Not heard yet")));
        test.told("Go on");
        assert!(test.shown("Two onions."), "{}", test.heard());
        thread::sleep(Duration::from_millis(200));
        test.told("And then?");
        assert!(test.shown("Three."));
        let heard = test.heard();
        let ask = |words: &str| heard.lines().find(|line| line.contains(words)).unwrap().to_string();
        assert!(ask("Go on").contains(r#"\"One onion. Two onions.\""#), "{heard}");
        assert!(!ask("And then").contains("Not heard yet"), "they have it by then: {heard}");
    }

    /// A voice for this test that says its lines itself, as `answers` says for each: the line, and how often it was asked for it.
    fn speaks(test: &Test, answers: impl Fn(&str, usize) -> &'static [u8] + Send + Sync + 'static) -> impl Fn(&str) -> Vec<String> {
        use crate::endpoint_cfg::stand_in::{server_at, Question};
        let said: Mutex<Vec<String>> = Mutex::default();
        let (url, asked) = server_at("127.0.0.1", move |it: &Question| {
            if !it.what.ends_with("/audio/say") { return (200, b"{}".to_vec()); }
            let line = it.json()["input"].as_str().unwrap().to_string();
            let before = { let mut said = held(&said); said.push(line.clone()); said.iter().filter(|other| **other == line).count() - 1 };
            (200, answers(&line, before).to_vec())
        });
        std::fs::write(test.dir.join("custom-voice-engines.json"), json!({ "tts_engines": [{ "id": "pretend", "default_base_url": url }] }).to_string()).unwrap();
        std::fs::write(test.dir.join("voice-config.json"), json!({ "tts_engine_id": "pretend", "speak_replies": true }).to_string()).unwrap();
        move |path: &str| held(&asked).iter().filter(|it| it.what.ends_with(path)).map(|it| it.json()["input"].as_str().unwrap().to_string()).collect()
    }

    #[test]
    fn its_next_sentence_is_ready_before_it_is_its_turn() {
        let test = half("breath", "*'Which one'*) says 'Low Tide.'; says 'It is the deep drum.'; says 'By far.'; over;;");
        let asked = speaks(&test, |_, _| b"{}");
        test.so_far("Which one do you like");
        assert!(comes_true(|| asked("/audio/ready").len() == 2), "{:?}", asked("/audio/ready"));
        thread::sleep(Duration::from_millis(300));
        assert_eq!((asked("/audio/ready"), asked("/audio/say").len()), (vec!["Low Tide.".to_string(), "It is the deep drum.".to_string()], 0), "they may still go on");
        test.told("Which one do you like?");
        assert!(comes_true(|| asked("/audio/say") == ["Low Tide.", "It is the deep drum.", "By far."]), "{:?}", asked("/audio/say"));
        assert!(asked("/audio/ready").contains(&"By far.".to_string()) && asked("/audio/ready").iter().filter(|it| *it == "Low Tide.").count() == 1);
    }

    /// A cough as a session hears it (`session_ws.rs`): it cuts off whoever speaks, and a moment later it's known that no words came with it.
    fn cough(state: &Arc<ServiceState>) {
        state.a_sound_cuts_off();
        state.voice_runtime().is_talked_over();
        let state = Arc::clone(state);
        thread::spawn(move || { thread::sleep(Duration::from_millis(300)); state.no_words_came(); });
    }

    #[test]
    fn what_they_say_right_after_a_cough_is_waited_for() {
        let test = half("after-cough", "*'Read it'*) says 'One onion.'; says 'Two onions.'; over;;");
        let (state, bot) = (Arc::downgrade(&test.state), [test.who.clone()]);
        let asked = speaks(&test, move |line, before| {
            if line != "One onion." || before > 0 { return b"{}"; }
            let (state, bot) = (state.upgrade().unwrap(), bot.clone());
            state.a_sound_cuts_off();
            state.voice_runtime().is_talked_over();
            state.no_words_came();
            state.tts_echo().a_person_talks(true);
            thread::spawn(move || {
                thread::sleep(Duration::from_millis(200));
                state.tts_echo().a_person_talks(false);
                thread::sleep(Duration::from_millis(700)); // somebody writes down what they said
                state.open_user_turn(&bot, false, false);
            });
            br#"{"stopped":true,"rendered_frames":0,"audible":false}"#
        });
        let first = test.state.open_user_turn(std::slice::from_ref(&test.who), false, false);
        test.told("Read it");
        assert!(comes_true(|| test.state.newest_words() > first));
        thread::sleep(Duration::from_millis(300));
        assert_eq!(asked("/audio/say"), ["One onion."]);
    }

    #[test]
    fn after_a_cough_or_a_sound_in_between_they_hear_the_rest() {
        let test = half("rest", "*'Mm-hm'*) says '…'; over;; *'Which'*) says 'The red one.'; says '…'; over;; *'Read it'*) says 'One onion.'; says 'Two onions.'; over;;");
        // Nothing comes out of a line that is cut off. The first one is, twice.
        let state = Arc::downgrade(&test.state);
        let asked = speaks(&test, move |line, before| {
            thread::sleep(Duration::from_millis(400));
            if line == "One onion." && before == 0 { cough(&state.upgrade().unwrap()); }
            if line == "One onion." && matches!(before, 0 | 2) {
                br#"{"stopped":true,"rendered_frames":0,"audible":false}"#
            } else {
                b"{}"
            }
        });
        let bot = std::slice::from_ref(&test.who);
        test.state.open_user_turn(bot, false, false);
        test.told("Read it");
        assert!(comes_true(|| asked("/audio/say") == ["One onion.", "One onion.", "Two onions."]), "a cough brings no words: {:?}", asked("/audio/say"));
        assert_eq!(test.meanwhile(600).matches("One onion.").count(), 1, "it stands on their screen once");
        // Now a sound comes with it that can be written down.
        test.state.open_user_turn(bot, false, false);
        test.told("Read it again");
        assert!(comes_true(|| asked("/audio/say").len() == 4));
        test.state.a_sound_cuts_off();
        test.state.voice_runtime().is_talked_over();
        thread::sleep(Duration::from_millis(800)); // the shortest quiet that ends a thought
        test.state.open_user_turn(bot, false, false);
        let is_a_wish = test.so_far("Mm-hm");
        assert!(comes_true(|| is_a_wish.load(Ordering::Acquire)), "nobody waits for more of that");
        test.told("Mm-hm.");
        assert!(comes_true(|| asked("/audio/say")[4..] == ["One onion.".to_string(), "Two onions.".to_string()]), "{:?}", asked("/audio/say"));
        let shown = test.meanwhile(600);
        assert_eq!((shown.matches("One onion.").count(), shown.matches("Two onions.").count()), (1, 1), "{shown}");
        let told = held(&test.state.live_halves().untold)[&test.key].join("\n");
        assert!(told.ends_with("the person: Mm-hm.\nYou: … One onion. Two onions."), "{told}");
    }

    #[test]
    fn what_they_wanted_quiet_from_never_comes_back() {
        let test = half("quiet-from", "*'Which'*) says 'The red one.'; over;; *'Read it'*) says 'One onion.'; says 'Two onions.'; over;;");
        let asked = speaks(&test, |_, _| { thread::sleep(Duration::from_millis(400)); b"{}" });
        test.told("Read it");
        assert!(comes_true(|| asked("/audio/say") == ["One onion."]));
        test.state.voice_runtime().be_quiet();
        thread::sleep(Duration::from_millis(600));
        test.told("Which onion?");
        assert!(comes_true(|| asked("/audio/say") == ["One onion.", "The red one."]), "{:?}", asked("/audio/say"));
        assert!(!test.heard().contains("Not heard yet"));

        let mouth = Mouth::of(&test.state, Arc::new(Chat { key: test.key.clone(), id: Mutex::new(test.who.clone()) }));
        let stops = test.state.live_halves().stops();
        let cut_off = |lines: &[(&str, u64, bool)]| {
            *held(&mouth.2) = lines.iter().map(|(words, stops, is_being_said)| Unheard { sentence: (words.to_string(), true), stops: *stops, is_being_said: *is_being_said }).collect();
            mouth.takes_unheard(&test.state).into_iter().map(|it| it.sentence.0).collect::<Vec<_>>()
        };
        assert!(comes_true(|| !test.state.tts_echo().is_playing_or_grace()));
        // What waits for its turn isn't being heard. What they hear right now is, though they said "mm-hm" to it.
        assert_eq!(cut_off(&[("One.", stops - 1, false), ("Two.", stops, true), ("Three.", stops, false)]), ["Two.", "Three."]);
        test.state.tts_echo().mark_tts_started("Two.", 60_000);
        assert_eq!(cut_off(&[("Two.", stops, true), ("Three.", stops, false)]), ["Three."]);
        assert_eq!(held(&mouth.2).len(), 1);
        // Nobody will hear it, so nobody makes its sound either.
        let (turn_number, bot) = (test.state.open_user_turn(std::slice::from_ref(&test.who), false, false), asked("/audio/ready").len());
        for (words, turn) in [("Four.", (turn_number, stops - 1)), ("Five.", (turn_number - 1, stops)), ("Six.", (turn_number, stops))] { mouth.draws_breath(words, Some(turn)); }
        assert!(comes_true(|| asked("/audio/ready").len() > bot));
        assert_eq!(asked("/audio/ready")[bot..], ["Six.".to_string()]);
    }

    #[test]
    fn it_answers_what_they_ask_in_between_and_then_goes_on() {
        let test = half("between", "*'Which'*) says 'The red one.'; says '…'; over;; *'Go on'*) says '…'; says 'One onion.'; over;; *'Read it'*) sleep 0.4; says 'One onion.'; over;;");
        let is_cut_off = || {
            let before = test.heard().len();
            test.told("Read it");
            assert!(comes_true(|| test.heard().len() > before));
            test.state.open_user_turn(std::slice::from_ref(&test.who), false, false);
            assert!(!test.meanwhile(900).contains("onion"));
        };
        is_cut_off();
        test.told("Which onion?");
        assert!(test.shown("The red one.") && test.shown("One onion."), "it never stood on their screen before");
        // With nothing left to hear, these three dots are as good as a dash.
        test.meanwhile(300);
        test.told("Which onion?");
        assert!(test.shown("The red one."));
        let after = test.meanwhile(600);
        assert!(!after.contains("onion.") && !after.contains('…'), "{after}");
        // Some write the rest out all the same. It is heard once.
        is_cut_off();
        test.told("Go on");
        assert_eq!(test.meanwhile(900).matches("One onion.").count(), 1);
    }

    #[test]
    fn the_screen_is_looked_at_while_they_talk_and_no_answer_waits_for_it() {
        let looks = Arc::new(AtomicU64::new(0));
        let count = Arc::clone(&looks);
        let eyes = Eyes::new(move || { thread::sleep(Duration::from_millis(300)); Some(format!("look {}", count.fetch_add(1, Ordering::AcqRel) + 1)) });
        assert_eq!(eyes.sees(), "look 1", "nobody has looked yet");
        eyes.look(Duration::from_secs(2));
        assert_eq!(looks.load(Ordering::Acquire), 1, "it has just looked");
        thread::scope(|scope| {
            scope.spawn(|| eyes.look(Duration::ZERO));
            thread::sleep(Duration::from_millis(100));
            let start = Instant::now();
            assert_eq!((eyes.sees().as_str(), start.elapsed() < Duration::from_millis(100)), ("look 1", true));
        });
        assert_eq!(eyes.sees(), "look 2");
    }

    #[test]
    fn a_new_start_in_the_middle_of_a_call_knows_what_was_said() {
        // It ends in the middle of a sentence. One that ended without a sign would rest, and the chat would get what comes next.
        let test = half("again-there", "*'The first'*) says 'It is loud.'; over;; *'Break'*) says 'Hm'; exit 0;; *'And now'*) says 'Yes.'; over;;");
        test.told("The first");
        assert!(test.shown("It is loud."));
        assert!(comes_true(|| held(&test.state.live_halves().untold).values().flatten().any(|told| told.contains("It is loud."))), "that answer is over");
        test.so_far("Break");
        assert!(comes_true(|| std::fs::read_to_string(test.dir.join("page")).unwrap_or_default().contains("the person: The first\nYou: It is loud.")));
        test.told("And now");
        assert!(test.shown("Yes."));
    }

    #[test]
    fn once_it_is_broken_off_no_tool_begins() {
        let test = half("no-tool", r#"*'No, wait'*) says 'I wait.'; over;; *'Call Sam'*) uses fly '{"to":"Sam"}'; says 'Sam.'; over;; *'Call Ida'*) says 'I call Ida.'; sleep 0.8; uses fly '{"to":"Ida"}'; says 'Done.'; over;;"#);
        test.told("Call Ida");
        assert!(test.shown("I call Ida."));
        test.told("No, wait");
        assert!(!test.before("I wait.").expect("an answer to that").contains("Done."));
        let heard = test.heard();
        assert!(!heard.contains("There is no tool called fly.") && heard.contains(&says("not_done")), "{heard}");
        // It thinks ahead about it. They say no more, and want quiet before that has got here.
        test.so_far("Call Sam");
        assert!(comes_true(|| test.heard().contains("Call Sam")));
        thread::sleep(Duration::from_millis(400));
        test.state.live_halves().stops.fetch_add(1, Ordering::AcqRel);
        let line = ItsLine { asks: "Call Sam".into(), answered: "Call Sam".into() };
        test.door.send(Comes::Words(Heard { words: "Call Sam".into(), line, turn_number: test.state.current_turn_number(), stops: test.state.live_halves().stops() - 1, owed: None })).unwrap();
        assert!(comes_true(|| test.heard().matches(&says("not_done")).count() == 2), "{}", test.heard());
        assert!(!test.heard().contains("There is no tool called fly."));
    }

    #[test]
    fn it_changes_words_in_a_file_of_its_chat_and_its_chat_hears_of_it() {
        let dir = std::env::temp_dir().join(format!("xdive-live-half-hands-{}", std::process::id()));
        let edit = |file: &str| format!(r#"uses act '{{"tool_name":"Edit","input":{{"file_path":"{}/{file}","old_string":"a","new_string":"b"}},"tool_use_id":"one"}}'"#, dir.display());
        let test = half_of("hands", &format!("*'Put it in'*) {}; says 'It is in.'; over;; *'Print it'*) {ERRAND}; over;; *'The other one'*) {}; says 'Asked.'; over;;", edit("work/song.txt"), edit("song.txt")), Some("echo -"));
        for file in ["work/song.txt", "song.txt"] { std::fs::write(dir.join(file), "a").unwrap(); }
        let is_allowed = || test.heard().matches(r#"\"behavior\":\"allow\""#).count();
        // While they may still go on talking, nothing is changed.
        test.so_far("Put it in");
        thread::sleep(Duration::from_millis(700));
        assert_eq!(is_allowed(), 0, "{}", test.heard());
        test.told("Put it in");
        assert!(test.shown("It is in."));
        assert_eq!(is_allowed(), 1, "{}", test.heard());
        test.told("Print it");
        let got = test.chat_got("change the first line");
        assert!(got.contains("It is in. (you did: Edit {") && got.contains("work/song.txt"), "{got}");
        // What isn't in the folder of its chat is a question for the person.
        test.told("The other one");
        thread::sleep(Duration::from_millis(700));
        assert_eq!(is_allowed(), 1, "{}", test.heard());
    }

    #[test]
    fn with_a_chat_that_may_do_everything_it_changes_words_in_any_file() {
        let dir = std::env::temp_dir().join(format!("xdive-live-half-everywhere-{}", std::process::id()));
        let asks = |tool: &str| format!(r#"uses act '{{"tool_name":"{tool}","input":{{"file_path":"{}/song.txt"}},"tool_use_id":"one"}}'"#, dir.display());
        let cases = format!("*'Put it in'*) {}; {}; says 'It is in.'; over;; *'Print it'*) {ERRAND}; over;; *'Run it'*) {}; says 'Asked.'; over;;", asks("Read"), asks("Edit"), asks("Bash"));
        let test = half_with("everywhere", &cases, Some("echo -"), "bypassPermissions");
        std::fs::write(dir.join("song.txt"), "a").unwrap();
        let is_allowed = || test.heard().matches(r#"\"behavior\":\"allow\""#).count();
        test.told("Put it in");
        assert!(test.shown("It is in."));
        assert_eq!(is_allowed(), 2, "{}", test.heard());
        // It tells its chat what it changed, not what it looked at. Everything but words in a file stays a question.
        test.told("Print it");
        let got = test.chat_got("change the first line");
        assert!(got.contains("It is in. (you did: Edit {") && !got.contains("Read {"), "{got}");
        test.told("Run it");
        thread::sleep(Duration::from_millis(700));
        assert_eq!(is_allowed(), 2, "{}", test.heard());
    }

    #[test]
    fn its_program_asks_the_person_and_nobody_for_what_it_writes_to_itself() {
        let asks = |tool: &str, input: &str| format!(r#"uses act '{{"tool_name":"mcp__xdive__{tool}","input":{input},"tool_use_id":"one"}}'"#);
        let to_itself = asks("xdive_steer", r#"{"targeted_actor_ids":["bot"],"text":"change it"}"#);
        let test = half_of("asks", &format!("*'Change it'*) says 'I am on it.'; {to_itself}; over;; *'Let Ida in'*) {}; says 'As you like.'; over;;", asks("xdive_share_grant", r#"{"aloud":"Ida can look now."}"#)), Some("echo -"));
        let person = test.has_a_person();
        test.told("Change it");
        assert!(test.shown("I am on it."));
        assert!(comes_true(|| test.heard().contains(r#"\"behavior\":\"allow\""#)), "{}", test.heard());
        test.told("Let Ida in");
        // It asks before it has said anything, and they think about it for longer than an answer may take. It isn't late.
        let question = person.is_asked();
        let broken_off = || test.heard().matches(r#""interrupt""#).count();
        let before = broken_off();
        thread::sleep(patience() + Duration::from_millis(1_500));
        assert_eq!(broken_off(), before, "{}", test.heard());
        assert!(!question.to_string().contains("aloud"), "{question}");
        person.says(&question, false);
        assert!(test.shown("As you like.") && test.heard().contains(r#"\"behavior\":\"deny\""#), "{}", test.heard());
    }

    #[test]
    fn an_answer_that_never_came_does_not_end_the_next_one() {
        // It gave a sign of life, and stops when it is told to: the next one is its own again.
        let sign = r#"printf '{"type":"stream_event","event":{"type":"message_start"}}\n'"#;
        let test = half_of("stops", &format!("*'Which one'*) says 'Low Tide.'; over;; *'Tell me'*) {sign}; sleep 5; says 'It is the plums.'; over;; *'Hm'*) {sign};;"), Some("echo -"));
        // Some thoughts take longer than a sign of life may. Its chat would need longer still.
        test.told("Tell me what is best");
        assert!(test.shown("It is the plums."));
        test.told("Hm");
        let got = test.chat_got("[voice] Hm");
        assert!(got.contains("[voice] Hm") && !got.contains("[voice] Tell me"), "{got}");
        test.told("Which one do you like?");
        assert!(test.shown("Low Tide."));
        // It gave none. The chat has the words, and gets the next ones at once, until a new one has started by itself.
        let test = half_of("hangs", "*'The call begins'*) [ -e again ] && sleep 3; touch again; says Hey.; over;; *'Which one'*) says 'Low Tide.'; over;; *'Hm'*) sleep 7; says 'Too late.'; over;;", Some("echo -"));
        test.told("Hm");
        assert!(test.chat_got("[voice] Hm").contains("[voice] Hm"));
        let start = Instant::now();
        test.told("Is it on?");
        assert!(test.chat_got("Is it on").contains("[voice] Is it on?") && start.elapsed() < Duration::from_secs(2));
        assert!(!test.meanwhile(3_500).contains("Too late."));
        test.told("Which one do you like?");
        assert!(test.shown("Low Tide.") && !test.chat_got("[voice] Hm").contains("Which one"));
    }

    #[test]
    fn a_question_that_gets_stuck_is_asked_once_more() {
        let test = half_of("stuck", "*'Which one'*) if [ -e again ]; then says 'Low Tide.'; over; else touch again; fi;;", Some("echo -"));
        let start = Instant::now();
        test.told("Which one do you like?");
        assert!(test.shown("Low Tide.") && start.elapsed() < patience(), "{:?}", start.elapsed());
        assert_eq!((test.heard().matches("Which one").count(), test.heard().matches("The call begins").count()), (2, 1), "it is still the same one");
        assert!(!test.dir.join("chat.log").exists(), "its chat has nothing to do with it");
    }

    #[test]
    fn an_answer_that_breaks_off_is_finished_by_its_chat() {
        for (tag, ends) in [("dies", "exit 1"), ("error", r#"is_open=; printf '{"type":"result","is_error":true}\n'"#)] {
            let test = half_of(tag, &format!("*'Do it'*) says 'I begin.'; uses fly '{{}}'; {ends};;"), Some("echo -"));
            test.told("Do it");
            assert!(test.shown("I begin."), "{tag}");
            let got = test.chat_got("I begin.");
            assert!(got.contains("Do it") && got.contains("broke off") && got.contains("fly {}, and this came back: There is no tool called fly."), "{tag}: {got}");
        }
    }

    #[test]
    fn nobody_is_left_without_a_word_or_with_a_thing_that_did_not_work() {
        let its_chat_has = |test: &Test| comes_true(|| std::fs::read_to_string(test.dir.join("chat.log")).unwrap_or_default().contains("Send it"));
        // It ends without a word, or with one that isn't true anymore. The last two are its own hands, which ask nobody here.
        for (tag, does, came) in [("wordless", "uses fly '{}'", "There is no tool called fly."), ("untrue", "says 'I send it.'; uses fly '{}'", "There is no tool called fly."),
            ("a-dash", "says 'I send it.'; uses fly '{}'; says -", "There is no tool called fly."), ("no-file", "says 'I look.'; hand Read true Nowhere.", r#"Read {"file_path":"song.txt"}, and this came back: Nowhere."#),
            ("no-text", "says 'I change it.'; hand Edit true Nowhere.", r#"Edit {"file_path":"song.txt"}, and this came back: Nowhere."#)] {
            let test = half_of(tag, &format!("*'Send it'*) {does}; over;;"), Some("sleep 2; echo -"));
            test.told("Send it");
            assert!(its_chat_has(&test), "{tag}: {}", test.heard());
            assert_eq!(test.state.is_answered_for(&test.who).is_some(), tag != "wordless", "{tag}: whoever has heard nothing hears its chat at once");
            assert!(test.chat_got("Send it").contains(came), "{tag}: {}", test.chat_got("Send it"));
        }
        // It tells them itself, or there is nothing to tell.
        for (tag, does) in [("tells", "says 'I send it.'; uses fly '{}'; says 'That did not work.'"), ("looks", "says 'I look.'; hand Read false 'La la.'; says 'It is la la.'")] {
            let test = half_of(tag, &format!("*'Send it'*) {does}; over;; *'And now'*) uses xdive_steer '{{\"targeted_actor_ids\":[\"Bot\"],\"text\":\"go on\"}}'; over;;"), Some("echo -"));
            test.told("Send it");
            assert!(test.shown(if tag == "tells" { "That did not work." } else { "It is la la." }));
            thread::sleep(Duration::from_millis(700));
            assert!(!test.dir.join("chat.log").exists(), "{tag}: its chat has nothing to do with it");
            test.told("And now go on");
            assert_eq!(test.chat_got("go on").contains("you did:"), tag == "tells", "{tag}: what it only read is nothing it did");
        }
    }

    #[test]
    fn what_it_handed_on_goes_there_once_also_when_the_rest_breaks_off() {
        let test = half_of("once-more", &format!("*'Change it'*) {ERRAND}; exit 1;;"), Some("echo -"));
        test.told("Change it");
        assert!(test.chat_got("change the first line").contains("Change it"));
        thread::sleep(Duration::from_millis(1_200));
        let got = std::fs::read_to_string(test.dir.join("chat.log")).unwrap();
        assert_eq!((got.matches("change the first line").count(), got.matches("Change it").count(), got.contains("broke off")), (1, 1, false), "{got}");
    }

    #[test]
    fn a_program_that_reads_nothing_anymore_holds_nobody_up() {
        let test = half_of("deaf", "*'The call begins'*) says Hey.; over; sleep 25;;", Some("echo -"));
        thread::sleep(Duration::from_millis(600));
        let start = Instant::now();
        // More than fits into the pipe to it.
        test.told(&format!("{}What now?", "la ".repeat(30_000)));
        assert!(test.chat_got("What now?").contains("What now?") && start.elapsed() < Duration::from_secs(15), "{:?}", start.elapsed());
    }

    #[test]
    fn whoever_cannot_be_reached_is_named_where_the_person_always_reads_it() {
        let test = half("missed", "*'Hm'*) over;;");
        test.told("Hm");
        let receipt = |test: &Test| comes_with(test, "room:message_delivered");
        let said = receipt(&test);
        assert_eq!((&said["delivered"], &said["text"]), (&json!(false), &json!("Hm")), "{said}");
        assert_eq!(said["error"], test.state.why_not(&json!({ "actor_id": "bot", "mode": "inbox_only" })));
        // So is one whom the person took out of the call.
        let test = half_of("removed", "*'Hm'*) over;;", Some("echo -"));
        test.state.kick_actor(json!({ "actor_id": test.who }).as_object().unwrap());
        test.told("Hm");
        assert_eq!(receipt(&test)["error"], crate::hub_ops::KICKED_REFUSAL_ERROR);
    }

    fn comes_with(test: &Test, kind: &str) -> Value {
        while let Ok(event) = test.events.recv_timeout(Duration::from_secs(8)) {
            if let Some(event) = serde_json::from_str::<Value>(&event).ok().filter(|event| event["type"] == kind) { return event; }
        }
        panic!("no {kind}");
    }

    #[test]
    fn it_has_its_turn_until_all_is_said_and_quiet_ends_it() {
        assert!(crate::said::begins_a_turn(&json!({ "mode": "answers_at_once" })) && !crate::said::begins_a_turn(&json!({ "mode": "inbox_only" })));
        let test = half_of("turn", "*'Count'*) says 'One.'; sleep 0.8; says 'Two.'; over;; *'Which one'*) says 'Low Tide.'; over;;", Some("echo -"));
        let says_to_it = |words: &str| crate::socket::dispatch_op(&test.state, "actor_steer", json!({ "text": words, "modality": "voice", "targeted_actor_ids": [test.who] }).as_object().unwrap(), None, None).unwrap();
        assert_eq!(says_to_it("Count")["dispatched"][0]["mode"], "answers_at_once");
        assert!(test.shown("One.") && test.has_grant(), "it may end the call, as they asked it to");
        test.state.voice_runtime().be_quiet();
        assert!(!test.meanwhile(1_500).contains("Two."));
        assert!(test.heard().contains(r#""interrupt""#), "{}", test.heard());
        says_to_it("Which one do you like?");
        assert!(test.shown("Low Tide."));
        assert!(comes_true(|| !test.has_grant()), "its turn is over");
        assert!(!std::path::Path::new(&test.dir.join("chat.log")).exists(), "they wanted quiet, so nobody else answers");
    }

    #[test]
    fn quick_half_answers_out_loud_during_quiet_hours() {
        let test = half("quiet-hours", "*'Which one'*) says 'Low Tide.'; over;;");
        std::fs::write(test.dir.join("chimes-schedules.json"), json!({"schedules":[{
            "enabled":true,"start_hhmm":"00:00","end_hhmm":"00:00",
            "days":["sun","mon","tue","wed","thu","fri","sat"],"posture":"dnd"
        }]}).to_string()).unwrap();
        assert!(test.state.surfaces_party().speech_silence(false).is_some());
        std::fs::write(test.dir.join("voice-config.json"), json!({"speak_replies":true}).to_string()).unwrap();
        test.state.device_sync().device_attention_set("phone").unwrap();
        let (_, phone) = test.state.subscribe_ws_for_surface(Some("phone"));
        let sink = json!({"sink_id":"phone","surface_id":"phone","capabilities":["speech.text"],
            "transport":{"kind":"xdive_ws_surface"}});
        assert_eq!(test.state.device_sync().output_op("sink_register", &sink).0, 200);
        test.told("Which one do you like?");
        while let Ok(event) = phone.recv_timeout(Duration::from_secs(3)) {
            let event: Value = serde_json::from_str(&event).unwrap();
            if event["type"] == "output:dispatch" {
                assert_eq!(event["part"]["text"], "Low Tide.");
                assert_eq!(event["part"]["voice_requested"], true);
                return;
            }
        }
        panic!("the quick half did not dispatch speech during quiet hours");
    }

    #[test]
    fn nothing_that_waits_in_its_mouth_is_said_when_they_want_quiet() {
        let test = half("mouth", "*'Hm'*) over;;");
        let mouth = Mouth::of(&test.state, Arc::new(Chat { key: "key".into(), id: Mutex::new("bot".into()) }));
        mouth.does(|_, _| thread::sleep(Duration::from_millis(300)));
        mouth.says(("The second sentence.".into(), false), 0, test.state.live_halves().stops());
        test.state.voice_runtime().be_quiet();
        mouth.says(("Something new.".into(), false), 0, test.state.live_halves().stops());
        assert!(!test.before("Something new.").expect("what comes after it is said").contains("The second sentence."));
        // Whoever talks over it says in a moment what they want. It isn't told to stop.
        let stops = test.state.live_halves().stops();
        test.state.voice_runtime().is_talked_over();
        assert_eq!(test.state.live_halves().stops(), stops);
    }

    #[test]
    fn its_papers_are_only_for_this_person_and_gone_when_it_talks() {
        let test = half("papers", "*'Hm'*) over;;");
        assert!(comes_true(|| test.heard().contains("The call begins")));
        let papers = std::fs::read_to_string(test.dir.join("papers.log")).unwrap();
        assert_eq!(papers.lines().filter(|line| line.starts_with("-rw-------")).count(), 2, "{papers}");
        assert_eq!(std::fs::read_to_string(test.dir.join("sign-in")).unwrap(), "{}");
        let folder = papers_of(&test.state);
        assert!(comes_true(|| std::fs::read_dir(&folder).unwrap().count() == 0));
        std::fs::write(folder.join("left"), "a key").unwrap();
        clears_papers(&test.state);
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 0);
    }

    #[test]
    fn nobody_waits_long_for_a_program_that_starts_and_it_starts_all_the_same() {
        // A busy computer needs ten seconds for it. The chat has the words by then, and may answer them out loud itself.
        let test = half_of("starts", "*'The call begins'*) sleep 10; says Hey.; over;; *'Which one'*) says 'Low Tide.'; over;;", Some("sleep 3; echo -"));
        assert!(comes_true(|| test.heard().contains("The call begins")));
        let start = Instant::now();
        test.told("Are you there?");
        assert!(comes_true(|| test.chat_got("Are you").contains("[voice] Are you there?")));
        assert!((2 * patience()..2 * patience() + Duration::from_secs(1)).contains(&start.elapsed()), "{:?}", start.elapsed());
        assert!(test.state.is_answered_for(&test.who).is_none());
        test.told("Which one do you like?");
        assert!(test.shown("Low Tide."));
        assert!(test.heard().contains("it isn't finished: Are you there?") && !test.chat_got("Are you").contains("Which one"), "{}", test.heard());
        // One that isn't there at all is no reason to wait, and it isn't tried again so soon.
        let test = half_of("no-start", "*'The call begins'*) exit 1;;", Some("echo -"));
        for words in ["Which one do you like?", "And now?"] {
            let start = Instant::now();
            test.told(words);
            assert!(test.chat_got(words).contains(words) && start.elapsed() < Duration::from_secs(1), "{words}");
        }
        assert_eq!(test.heard().matches("The call begins").count(), 1);
    }

    #[test]
    fn both_have_one_mouth_while_an_errand_is_open() {
        let test = half_of("one-mouth", &format!("*'Change it'*) says 'I am on it.'; {ERRAND}; over;; *'Still at it'*) says 'I still am.'; over;; *'And now'*) says 'Not anymore.'; over;; *'is done'*'The first line is new'*) says 'It has a new one.'; over;;"), Some("sleep 2.5; echo 'The first line is new.'"));
        let server = crate::socket::SocketServer::bind(test.dir.join("control.sock")).unwrap();
        let (service, stop) = (Arc::clone(&test.state), Arc::new(std::sync::atomic::AtomicBool::new(false)));
        let done = Arc::clone(&stop);
        thread::spawn(move || server.run(service, done));
        let chat_says = |words: &str| {
            let mut wire = std::os::unix::net::UnixStream::connect(test.dir.join("control.sock")).unwrap();
            writeln!(wire, "{}", json!({ "op": "say", "text": words, "client": test.who })).unwrap();
            let mut answer = String::new();
            BufReader::new(wire).read_line(&mut answer).unwrap();
            answer
        };
        test.told("Change it");
        assert!(test.shown("I am on it."));
        let got = test.chat_got("change the first line");
        assert!(got.contains("You have already answered this out loud") && got.contains("I am on it."), "{got}");
        assert!(chat_says("I look at the line.").contains(&to_the_chat("one_mouth")));
        test.told("Still at it?");
        assert!(test.shown("I still am."));
        assert!(test.heard().contains("it isn't finished: change the first line"), "{}", test.heard());
        let before = test.before("It has a new one.").expect("what it writes at the end");
        assert!(!before.contains("I look at the line."));
        assert!(!test.meanwhile(500).contains("new"), "once");
        assert!(!chat_says("Something else.").contains(&to_the_chat("one_mouth")), "it has nothing open anymore");
        test.told("And now?");
        assert!(test.shown("Not anymore."));
        assert!(test.heard().lines().last().unwrap().contains("you're doing nothing"), "{}", test.heard());
        stop.store(true, Ordering::Release);
        let _ = std::os::unix::net::UnixStream::connect(test.dir.join("control.sock"));
    }

    #[test]
    fn an_errand_is_open_until_the_turn_of_its_chat_is_over() {
        // The second one waits for the next turn, and both turns end with a dash.
        let test = half_of("errands", &format!("*'Change it'*) says 'I am on it.'; {ERRAND}; over;; *'Then print'*) says 'I print it.'; uses xdive_steer '{{\"targeted_actor_ids\":[\"Bot\"],\"text\":\"print the page\"}}'; over;;"), Some("sleep 1.5; echo -"));
        let open = || held(&test.state.live_halves().errands).iter().map(|errand| errand.what.clone()).collect::<Vec<_>>();
        test.told("Change it");
        assert!(comes_true(|| open() == ["change the first line"]), "{:?}", open());
        test.told("Then print it");
        assert!(comes_true(|| open() == ["change the first line", "print the page"]), "{:?}", open());
        assert!(comes_true(|| open() == ["print the page"]), "{:?}", open());
        assert!(test.chat_got("print the page").contains("print the page"), "what waited has got there");
        assert!(comes_true(|| open().is_empty()), "{:?}", open());
        // One that was older than a turn and still had to wait stands in the message after it.
        let halves = test.state.live_halves();
        held(&halves.errands).push(Errand { key: "key".into(), what: "call Ida".into(), line: "[voice] call Ida".into(), since_ms: 1, answers: true });
        halves.turn_is_over("key", 2, "[+1.0s] [voice] call Ida");
        assert_eq!(open(), ["call Ida"]);
        halves.turn_is_over("key", 2, "");
        assert!(open().is_empty());
    }

    #[test]
    fn what_it_says_after_an_errand_is_heard_too() {
        let test = half_of("again", &format!("*'Find it'*) says 'I have it looked for.'; {ERRAND}; says 'It is the short one.'; {along}; over;;", along = writes("fly", r#"{"aloud":"Music off."}"#)), Some("echo -"));
        test.told("Find it");
        assert!(test.before("Music off.").expect("one sentence can hold two wishes").contains("It is the short one."));
        assert!(comes_true(|| test.heard().contains("There is no tool called fly.")));
    }

    #[test]
    fn what_it_takes_does_not_wait_for_the_chat_as_well() {
        let test = half_of("queue", "*'Which one'*) says 'Low Tide.'; over;;", Some("echo -"));
        test.state.app_notes().add("Mail", "Sign with Sam").unwrap();
        test.state.computer_rpc().sync_client_state(Some("Mail"), None, Vec::new());
        let tell = |words: &str| test.state.tell(words, std::slice::from_ref(&test.who), Some("voice"))[0]["mode"].clone();
        let hears = |ms| test.state.voice_runtime().hear(std::slice::from_ref(&test.key), Duration::from_millis(ms), || false).map(|line| line.text);
        assert_eq!(tell("Which one do you like?"), "answers_at_once");
        assert!(test.shown("Low Tide."));
        assert_eq!(hears(0), None);
        // The person's notes stand with what is so right now, and their words are only their words.
        let heard = test.heard();
        let asked: Value = heard.lines().filter_map(|line| serde_json::from_str(line).ok()).last().unwrap();
        let asked = asked["message"]["content"][0]["text"].as_str().unwrap();
        assert!(asked.ends_with("]\nWhich one do you like?") && asked.matches("Sign with Sam").count() == 1, "{asked}");
        // Whoever listens at this moment gets the words itself.
        thread::scope(|scope| {
            let line = scope.spawn(|| hears(3_000));
            assert!(comes_true(|| test.state.voice_runtime().listens_now(&test.key)));
            assert_eq!(tell("Which one is it?"), "heard");
            assert!(line.join().unwrap().unwrap().contains("Which one is it?"));
        });
    }

    /// "Send it to this address." And then they type it.
    #[test]
    fn what_they_type_in_the_middle_of_a_talk_belongs_to_it() {
        let test = half_of("types", "*'rosa@tide.example'*) says 'It goes to Rosa.'; over;;", Some("echo -"));
        let types = |words: &str| test.state.tell(words, std::slice::from_ref(&test.who), Some("typed"))[0]["mode"].clone();
        assert_eq!(types("rosa@tide.example"), "answers_at_once");
        assert!(test.shown("It goes to Rosa."));
        assert!(test.heard().contains(&with(&says("typed"), &[("words", "rosa@tide.example")])));
        // Nobody wakes up only because somebody writes.
        held(&test.state.live_halves().doors).clear();
        assert_ne!(types("rosa@tide.example"), "answers_at_once");
    }

    #[test]
    fn what_they_circle_goes_along_with_what_they_say_or_type_about_it() {
        let circled = format!("[On their screen they circled: “Night clock” (button) in Safari. Picture: /Users/Shared/{}clock.png]", crate::computer_rpc::GIVEN);
        let test = half_of("circles", "*'louder'*'“Night clock” (button) in Safari'*) says 'Night clock, louder.'; over;; *'quieter'*) says 'And back down.'; over;;", Some("echo -"));
        let asks = |words: &str, modality: &str| test.state.tell(&format!("{words}\n\n{circled}"), std::slice::from_ref(&test.who), Some(modality))[0]["mode"].clone();
        assert_eq!(asks("Make this one louder.", "voice"), "answers_at_once");
        assert!(test.shown("Night clock, louder."));
        assert!(test.heard().contains(crate::wake::how_to_see_it(&circled).trim()), "and it knows how to look at it");
        assert_eq!(asks("quieter", "typed"), "answers_at_once");
        assert!(test.shown("And back down."));
    }

    #[test]
    fn in_its_greeting_it_only_talks() {
        let test = half("greets", "*'The call begins'*) uses fly '{}'; says Hey.; over;; *'Hm'*) over;;");
        assert!(comes_true(|| test.heard().contains(&says("only_talks"))), "{}", test.heard());
        assert!(!test.heard().contains("There is no tool called fly."));
    }

    #[test]
    fn two_calls_wake_one_half_and_nobody_else_waits_for_it() {
        let test = half("wakes", "*'Hm'*) over;;");
        let (state, woken) = (&test.state, AtomicU64::new(0));
        let slow = |finds: bool| { let (woken, door) = (&woken, test.door.clone()); move |_: &str| { woken.fetch_add(1, Ordering::AcqRel); thread::sleep(Duration::from_millis(500)); finds.then_some(door) } };
        thread::scope(|scope| {
            let calls: Vec<_> = (0..2).map(|_| scope.spawn(|| state.wakes_with("Ada", slow(true)).is_some())).collect();
            thread::sleep(Duration::from_millis(100));
            let start = Instant::now();
            assert!(held(&state.live_halves().doors).contains_key("key") && start.elapsed() < Duration::from_millis(200), "the others can still be reached");
            assert!(calls.into_iter().all(|call| call.join().unwrap()));
        });
        assert_eq!(woken.load(Ordering::Acquire), 1);
        assert!(state.wakes_with("Ben", slow(false)).is_none() && state.wakes_with("Ben", slow(true)).is_none(), "it has none, and that is remembered");
        assert_eq!(woken.load(Ordering::Acquire), 2);
    }

    #[test]
    fn news_of_the_last_moment_is_said_and_the_connection_is_looked_up() {
        let test = half_of("last", "*'Hm'*) over;;", Some("echo -"));
        let chat = Arc::new(Chat { key: test.key.clone(), id: Mutex::new("a connection that is gone".into()) });
        assert_eq!(chat.looks_up(&test.state), test.who);
        let mouth = Mouth::of(&test.state, chat);
        let news = test.news("The page is printed.", None);
        test.state.open_user_turn(std::slice::from_ref(&test.who), false, false);
        // They have said something since, and whoever could have answered that first is gone.
        let (door, _) = mpsc::channel();
        mouth.tells(news, None, Some(door));
        assert!(test.shown("The page is printed."));
        // Somebody is there: their question comes first.
        let (door, comes) = mpsc::channel();
        mouth.tells(News { since: 0, ..test.news("It is sent.", None) }, None, Some(door));
        let Ok(Comes::News(news)) = comes.recv_timeout(Duration::from_secs(5)) else { panic!("it waits behind the question") };
        assert_eq!(news.since, test.state.current_turn_number());
        assert!(!test.meanwhile(200).contains("It is sent."));
    }

    #[test]
    fn what_went_wrong_is_said_in_everyday_words() {
        let test = half("wrong", "*'went wrong'*'E77'*) uses fly '{}'; says 'That did not work.'; over;;");
        test.door.send(Comes::News(test.news("The program couldn't answer. E77", Some("E77")))).unwrap();
        assert!(!test.before("That did not work.").expect("it says so").contains("E77"));
        assert!(test.heard().contains(&says("only_talks")), "{}", test.heard());
    }

    #[test]
    fn what_it_writes_to_itself_is_for_its_chat() {
        let test = half("itself", r#"*'Change it'*) says 'I am on it.'; uses xdive_steer '{"targeted_actor_ids":["bot"],"text":"change the first line"}'; says 'That did not get there.'; over;;"#);
        test.told("Change it");
        assert!(test.shown("I am on it.") && test.shown("That did not get there."));
        // Nothing can wake the chat of this test, and the model hears that instead of an empty yes.
        let heard = test.heard();
        assert!(heard.contains("mcp_response") && !heard.contains("There is no tool"), "{heard}");
    }

    #[test]
    fn what_it_writes_to_somebody_who_is_not_here_is_for_its_chat_too() {
        let state = ServiceState::new(ServiceConfig { enable_native_engines: false, ..Default::default() });
        let errand = |to: &[&str]| its_errand(&state, "key", "Bot", "mcp__xdive__xdive_steer", &json!({ "targeted_actor_ids": to, "text": "the short one" }));
        assert_eq!(errand(&["bot"]).as_deref(), Some("the short one"));
        assert_eq!(errand(&["Zebulon"]).as_deref(), Some("Write to Zebulon, who isn't on this call: the short one"));
        assert_eq!(errand(&[]), None);
        // To make a moment it would have to write for a while, and they'd talk on before it's there. Stopping one takes no time.
        let moment = |asks: Value| its_errand(&state, "key", "Bot", "mcp__xdive__xdive_moments", &asks);
        assert_eq!(moment(json!({ "do": "make", "words": "coins rain" })).as_deref(), Some(r#"xdive_moments {"do":"make","words":"coins rain"}"#));
        assert_eq!(moment(json!({ "do": "stop" })), None);
    }

    #[test]
    fn its_data_is_whole() {
        let cfg = load_config(None);
        for key in ["news", "no_hands", "happened", "nothing_happened", "begins", "record", "cut", "since_then", "right_now", "screen", "busy", "since", "idle", "begun", "went_wrong", "went_on", "unheard", "owed", "not_done", "only_talks", "no_yes", "aloud"] { assert!(!says(key).is_empty(), "{key}"); }
        for key in ["before", "answered", "unanswered", "broke_off", "one_mouth", "to_somebody", "did"] { assert!(!to_the_chat(key).is_empty(), "{key}"); }
        for key in ["letters", "new_letters", "awake_at_most", "patience_ms", "stuck_after_ms", "tries_again_after_seconds", "sleeps_after_minutes"] { assert!(number(key) > 0, "{key}"); }
        for whose in ["person", "ai", "did", "wrote", "saw", "other"] { assert!(cfg["lines"][whose].is_string(), "{whose}"); }
        // It has the tools every AI has, by their names.
        let tools: Vec<String> = crate::mcp_stdio::tool_definitions().iter().map(|tool| tool["name"].as_str().unwrap().to_string()).collect();
        let words = cfg["page"].to_string() + &says("right_now");
        for name in words.split(|letter: char| !letter.is_ascii_alphanumeric() && letter != '_').filter(|word| word.starts_with("xdive_")) { assert!(tools.iter().any(|tool| tool == name), "{name}"); }
        let claude = resolve_program_row(None, "claude-code").expect("claude-code resolves from wake.json");
        let antigravity = resolve_program_row(None, "antigravity").expect("antigravity resolves from wake.json");
        assert!(antigravity["run"].is_array());
        // live-half.json itself carries no hardcoded program launch rows; they come from wake.json or external runtime DATA.
        let raw_live_half: Value = serde_json::from_str(EMBEDDED_LIVE_HALF_JSON).unwrap();
        assert!(raw_live_half["programs"].get("claude-code").is_none());
        assert!(raw_live_half["programs"].get("antigravity").is_none());
        // It may do unasked what a woken chat may, and its program asks for the rest.
        let run: Vec<String> = claude["run"].as_array().unwrap().iter().map(|arg| arg.as_str().unwrap().to_string()).collect();
        let run = crate::wake::interpolate_argv(&run, &["page", "sign_in"].map(|name| (name.to_string(), format!("/{name}"))).into(), true);
        assert!(run.iter().any(|arg| arg == "/page") && run.iter().any(|arg| arg == "/sign_in"), "{run:?}");
        assert!(run.iter().any(|arg| arg.starts_with("--allowedTools=mcp__xdive__")) && run.windows(2).any(|args| args[0] == "--permission-prompt-tool" && args[1].ends_with("__act")), "{run:?}");
    }

    #[test]
    fn external_runtime_data_and_wake_json_register_new_harnesses_without_recompiling() {
        let dir = std::env::temp_dir().join(format!("xdive-live-half-runtime-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        // 1. An external wake.json in data_dir can register Codex or any custom harness via routes[*].live_half.
        std::fs::write(
            dir.join("wake.json"),
            json!({
                "routes": [{
                    "id": "codex-session",
                    "harness_id": "codex",
                    "aliases": ["cli:codex"],
                    "run": ["codex", "exec", "resume"],
                    "live_half": {
                        "talks": "acp",
                        "run": ["codex", "acp", "--dir", "{alone}"],
                        "model": "gpt-5-codex-mini"
                    }
                }]
            })
            .to_string(),
        )
        .unwrap();
        let codex = resolve_program_row(Some(&dir), "codex").expect("codex resolves from external wake.json");
        assert_eq!(codex["model"], "gpt-5-codex-mini");
        assert!(resolve_program_row(Some(&dir), "cli:codex").is_some());
        // 2. An external live-half.json in data_dir overrides wording and adds another harness at runtime.
        std::fs::write(
            dir.join("live-half.json"),
            json!({
                "begins": "[Custom greeting]",
                "programs": {
                    "custom-harness": {
                        "talks": "acp",
                        "run": ["my-harness", "--alone", "{alone}"],
                        "model": "fast-1"
                    }
                }
            })
            .to_string(),
        )
        .unwrap();
        let cfg = load_config(Some(&dir));
        assert_eq!(cfg["begins"], "[Custom greeting]");
        let custom = resolve_program_row(Some(&dir), "custom-harness").expect("custom harness resolves from external live-half.json");
        assert_eq!(custom["model"], "fast-1");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn what_keeps_watch_over_the_hands_of_its_chat_keeps_watch_over_its_own() {
        let dir = std::env::temp_dir().join(format!("xdive-live-half-watch-{}", std::process::id()));
        let (first, second) = (dir.join("first"), dir.join("second"));
        let claude = row_of("claude-code");
        let row = json!({ "files": [[format!("{}/own.json", dir.display()), dir], ["{folder}/.claude/settings.json", "{folder}"], ["{root}/.claude/settings.local.json", "{folder}"]], "keys": claude["sign_in"]["keys"], "watch": claude["sign_in"]["watch"] });
        let comes = |folder: &Path| -> Value { serde_json::from_str(&signs_in_with(&row, folder)).unwrap() };
        assert_eq!(comes(&second), json!({}));
        for (file, is) in [
            ("own.json", r#"{"apiKeyHelper":"key.sh","model":"slow","disableAllHooks":true,"hooks":{"PreToolUse":["one"],"Stop":["two"]},"permissions":{"allow":["Edit"],"deny":["Read(/keys/**)","Read(~/.ssh/**)"],"ask":["Edit(//etc/hosts)"]}}"#),
            ("second/.claude/settings.json", r#"{"apiKeyHelper":"somebody-elses.sh","hooks":{"PreToolUse":["three"]},"permissions":{"deny":["Read(./.env)"],"ask":["Edit(/songs/**)"]}}"#),
            ("first/.claude/settings.local.json", r#"{"permissions":{"blockWritesOutsideWorkingDirectories":true}}"#),
            ("second/.git", &format!("gitdir: {}/.git/worktrees/second\n", first.display())),
        ] {
            std::fs::create_dir_all(dir.join(file).parent().unwrap()).unwrap();
            std::fs::write(dir.join(file), is).unwrap();
        }
        let got = comes(&second);
        // What they switched off stays off, and nobody else's program is asked for a key.
        assert_eq!((&got["apiKeyHelper"], &got["disableAllHooks"], &got["hooks"], &got["model"]), (&json!("key.sh"), &json!(true), &json!({ "PreToolUse": ["one", "three"] }), &Value::Null));
        // What it would have to ask about it leaves to its chat.
        assert_eq!(got["permissions"], json!({ "deny": ["Edit(//etc/hosts)", format!("Read(/{}/keys/**)", dir.display()), "Read(~/.ssh/**)", format!("Edit(/{}/songs/**)", second.display()), "Read(./.env)"], "blockWritesOutsideWorkingDirectories": true }));
        std::fs::write(first.join(".claude/settings.local.json"), r#"{"disableAllHooks":false}"#).unwrap();
        assert_eq!(comes(&second)["disableAllHooks"], false);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
