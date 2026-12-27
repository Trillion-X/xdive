//! The shelf: which rows play, now or later, with which event, or why not. One for each computer.
//!
//! `now` is a count of milliseconds that only goes forward. Nothing here looks at a clock.
//! Every number comes from `limits.json`, every fact from `events.json`, every yes from `actions.json`.

mod friend;
mod hear;
mod keep;
mod limits;
mod row;
mod wait;

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};

use serde_json::{json, Value};

use crate::data::{Data, Table};
use crate::fit::{Facts, Grown};
pub use friend::{Asks, Press};
use limits::Limits;
use row::Row;

/// Why something does not play, or not yet. In one place, so they can be changed together.
mod why {
    pub const RESTING: &str = "it played a moment ago";
    pub const MOST: &str = "it has played as often as it may for now";
    pub const TOO_MUCH: &str = "too much is happening at once";
    pub const BUSY: &str = "you are busy, it waits";
    pub const SKIPPED: &str = "you are busy, so it was skipped";
    pub const TYPING: &str = "it waits until you stop typing";
    pub const GATHERING: &str = "it waits a moment to gather more";
    pub const TOO_FEW: &str = "too few came together";
    pub const IN_LINE: &str = "it waits its turn";
    pub const LINE_FULL: &str = "the line is full";
    pub const BUMPED: &str = "something bigger took its place in the line";
    pub const LOOP: &str = "these keep starting each other, so they stopped";
    pub const NO_YES: &str = "there is no yes for this";
    pub const UNREADABLE: &str = "it can't be read";
    pub const A_LOT: &str = "they sent a lot, it waits";
    pub const JOINED: &str = "several presses become one";
    pub const SCREEN: &str = "the whole screen was taken a moment ago";
    pub const SMALLER: &str = "made to fit what you said yes to";
    pub const NEW_SENDER: &str = "a new sender plays quieter at first";
    pub const CLEANED: &str = "links and blocked words were taken out";
    pub const KEPT_UNREADABLE: &str = "what was kept could not be read, so it starts empty. Do not save over it";
    pub const WHILE_BUSY: &str = "While you were busy: ";
}

/// What happened, on its way to a row. Several become one when they are gathered.
#[derive(Clone, Default)]
struct Moment {
    on: String,
    id: Option<String>,
    test: bool,
    /// The person's own tap, key or phrase on this computer.
    own: bool,
    facts: Facts,
    /// The rows that started each other to get here.
    chain: Vec<String>,
    times: u32,
    /// Everybody named, once each, in the order they came.
    names: Vec<String>,
    /// Facts the gathered events did not agree on.
    differ: Vec<String>,
    /// How many have to come at once. It can only be counted when the gathering is over.
    many: Option<Value>,
}

/// What a waiting thing waits for.
#[derive(Clone, Copy, PartialEq)]
enum After {
    /// More of the same, until this time.
    Gather(i64),
    /// Until this time.
    Time(i64),
    /// Its turn. A bigger number goes first.
    Line(u8),
    /// The call or show to end.
    Quiet,
    /// The typing to end.
    Typing,
}

#[derive(Clone)]
struct Held {
    row: String,
    /// A friend's key, their row and what they have a yes for. A friend's row is not on the shelf.
    from: Option<String>,
    theirs: Option<Value>,
    allowed: Vec<String>,
    after: After,
    moment: Moment,
    seq: u64,
}

/// What is remembered about one row, also after a restart.
#[derive(Clone, Default)]
struct Memory {
    on: Option<bool>,
    by: String,
    last: Option<i64>,
    /// When it played, for `most` per hour or day.
    plays: VecDeque<i64>,
    ever: u64,
    /// For `nth`, one for each trigger: how often it happened, and the last running total.
    seen: Vec<u64>,
    totals: Vec<Option<f64>>,
}

/// What the line is busy with, and until when it believes that.
struct Playing {
    row: String,
    until: i64,
}

/// What the computer is doing, from `state`.
#[derive(Clone, Default)]
struct Busy {
    quiet: bool,
    typing: bool,
    wait: bool,
    /// The `surprises` setting of a mode: what happens to moments nobody tapped.
    surprises: Option<String>,
}

impl Busy {
    fn holds_back(&self) -> bool {
        self.quiet || self.wait || self.surprises.is_some()
    }
}

pub struct Shelf {
    limits: Limits,
    events: Table,
    actions: Table,
    /// The yes that covers the whole screen (the action with the biggest size), and the widest any other yes allows.
    screen_yes: String,
    short_of_screen: f64,
    rows: Vec<Row>,
    by_id: HashMap<String, usize>,
    /// Which rows listen for which word, in the order they were put.
    listening: HashMap<String, Vec<usize>>,
    /// Which rows tell which word.
    telling: HashMap<String, Vec<usize>>,
    memory: BTreeMap<String, Memory>,
    heard: VecDeque<u64>,
    heard_set: HashSet<u64>,
    held: Vec<Held>,
    playing: Option<Playing>,
    friends: BTreeMap<String, friend::Friend>,
    friend_sounds: VecDeque<i64>,
    screen_until: i64,
    /// When rows started by themselves, to keep a flood of rows from all starting at once.
    starts: VecDeque<i64>,
    /// For loops: when a row last played, and which rows led there. Real and test apart.
    chains: HashMap<(String, bool), (i64, Vec<String>)>,
    busy: Busy,
    free_since: Option<i64>,
    now: i64,
    seq: u64,
    /// What is true of everything that happens now, such as the hour. The keeper knows it.
    pub also: Facts,
    grown: Grown,
}

impl Shelf {
    /// `data` is the rows of `read-data`, `kept` what `keep` gave last time. The problems say if `kept` was unreadable.
    pub fn open(data: &Data, kept: &Value) -> (Shelf, Vec<Value>) {
        let table = |name: &str| data.table(name).cloned().unwrap_or_default();
        let actions = table("actions");
        let size = |action: &Value| action["size"].as_f64().unwrap_or(0.0);
        let biggest = actions.iter().max_by(|one, other| size(one.1).total_cmp(&size(other.1)));
        let screen_yes = biggest.map(|(id, _)| id.clone()).unwrap_or_default();
        let short_of_screen = actions.iter().filter(|(id, _)| **id != screen_yes).map(|(_, action)| size(action)).fold(0.0, f64::max);
        let mut shelf = Shelf {
            limits: Limits::read(data),
            events: table("events"),
            screen_yes,
            short_of_screen,
            actions,
            rows: Vec::new(),
            by_id: HashMap::new(),
            listening: HashMap::new(),
            telling: HashMap::new(),
            memory: BTreeMap::new(),
            heard: VecDeque::new(),
            heard_set: HashSet::new(),
            held: Vec::new(),
            playing: None,
            friends: BTreeMap::new(),
            friend_sounds: VecDeque::new(),
            screen_until: i64::MIN,
            starts: VecDeque::new(),
            chains: HashMap::new(),
            busy: Busy::default(),
            free_since: None,
            now: i64::MIN,
            seq: 0,
            also: Facts::new(),
            grown: Grown::default(),
        };
        let problems = if shelf.take_back(kept) { Vec::new() } else { vec![json!({"at": "kept", "words": why::KEPT_UNREADABLE})] };
        (shelf, problems)
    }

    /// Puts a row on the shelf, or a newer version of it. `on` is the person's switch.
    pub fn put(&mut self, data: &Data, row: &Value, on: Option<bool>) -> Vec<Value> {
        let (read, problems) = row::read(data, &self.limits, self.short_of_screen, row);
        let Some(read) = read else { return problems };
        let memory = self.memory.entry(read.id.clone()).or_default();
        // A switch is the person's yes to one maker's row. Another maker's row under the same id starts fresh.
        if on.is_some() || memory.by != read.by {
            memory.on = on;
        }
        memory.by = read.by.clone();
        match self.by_id.get(&read.id) {
            Some(&at) => self.rows[at] = read,
            None => {
                self.by_id.insert(read.id.clone(), self.rows.len());
                self.rows.push(read);
            }
        }
        self.index();
        problems
    }

    /// Takes a row off. How often it played is remembered, its switch is not.
    pub fn drop_row(&mut self, id: &str) {
        let Some(at) = self.by_id.remove(id) else { return };
        self.rows.remove(at);
        self.by_id = self.rows.iter().enumerate().map(|(at, row)| (row.id.clone(), at)).collect();
        self.index();
        if let Some(memory) = self.memory.get_mut(id) {
            memory.on = None;
        }
        self.held.retain(|held| held.from.is_some() || held.row != id);
        // The line goes on at the next `due`.
        if let Some(playing) = &mut self.playing {
            if playing.row == id {
                playing.until = self.now;
            }
        }
    }

    /// A yes was taken back: nothing of that friend still waits.
    pub fn drop_friend(&mut self, from: &str) {
        self.held.retain(|held| held.from.as_deref() != Some(from));
    }

    fn index(&mut self) {
        self.listening.clear();
        self.telling.clear();
        for (at, row) in self.rows.iter().enumerate() {
            for trigger in &row.when {
                let rows = self.listening.entry(trigger.on.clone()).or_default();
                if rows.last() != Some(&at) {
                    rows.push(at);
                }
            }
            for word in &row.tells {
                self.telling.entry(word.clone()).or_default().push(at);
            }
        }
    }

    /// A row somebody else made is off until the person switches it on.
    fn is_on(&self, row: &Row) -> bool {
        self.memory.get(&row.id).and_then(|memory| memory.on).unwrap_or(row.by.is_empty())
    }

    /// Moves the count of milliseconds on. If a host's count starts again after a restart, every kept time moves with
    /// it, so no wait gets shorter or longer than it was.
    fn tick(&mut self, now: f64, state: &Value) {
        let now = if now.is_finite() { now as i64 } else { self.now.max(0) };
        if self.now != i64::MIN && now < self.now {
            self.shift(now - self.now);
        }
        self.now = now;
        if !state.is_null() {
            self.busy = self.read_state(state);
        }
        if self.busy.holds_back() {
            self.free_since = None;
        } else if self.free_since.is_none() {
            self.free_since = Some(now);
        }
    }

    fn shift(&mut self, by: i64) {
        let moved = |at: &mut i64| *at = at.saturating_add(by);
        for memory in self.memory.values_mut() {
            memory.last.iter_mut().for_each(moved);
            memory.plays.iter_mut().for_each(moved);
        }
        for held in &mut self.held {
            if let After::Gather(at) | After::Time(at) = &mut held.after {
                moved(at);
            }
        }
        for friend in self.friends.values_mut() {
            friend.shift(by);
        }
        self.friend_sounds.iter_mut().for_each(moved);
        self.starts.iter_mut().for_each(moved);
        self.chains.values_mut().for_each(|(at, _)| moved(at));
        self.playing.iter_mut().for_each(|playing| moved(&mut playing.until));
        self.free_since.iter_mut().for_each(moved);
        if self.screen_until != i64::MIN {
            moved(&mut self.screen_until);
        }
    }

    /// A word nobody knows counts as busy.
    fn read_state(&self, state: &Value) -> Busy {
        let mut busy = Busy::default();
        let words = state.get("busy").and_then(Value::as_array);
        for word in words.into_iter().flatten() {
            let word = word.as_str().unwrap_or_default().to_string();
            if self.limits.busy_typing.contains(&word) {
                busy.typing = true;
            } else if self.limits.busy_waits.contains(&word) {
                busy.wait = true;
            } else {
                busy.quiet = true;
            }
        }
        let surprises = state.get("surprises").and_then(Value::as_str);
        busy.surprises = surprises.filter(|word| *word != "play").map(str::to_string);
        busy
    }

    fn next_seq(&mut self) -> u64 {
        self.seq += 1;
        self.seq
    }

    /// Text in, text out, for every `shelf_…` call but `shelf_open`. `ask` is the whole call.
    pub fn ask(&mut self, data: &Data, what: &str, ask: &Value) -> Value {
        let now = ask.get("now").and_then(Value::as_f64).unwrap_or(f64::NAN);
        let state = ask.get("state").unwrap_or(&Value::Null);
        let text = |name: &str| ask.get(name).and_then(Value::as_str).unwrap_or_default();
        match what {
            "shelf_put" => json!({"problems": self.put(data, &ask["row"], ask.get("on").and_then(Value::as_bool))}),
            "shelf_drop" => {
                self.drop_row(text("id"));
                self.drop_friend(text("from"));
                json!({})
            }
            "shelf_hear" => {
                let answers = self.hear(data, &ask["event"], ask.get("own").and_then(Value::as_bool) == Some(true), now, state);
                json!({"answers": answers, "next": self.next()})
            }
            "shelf_due" => json!({"answers": self.due(data, now, state), "next": self.next()}),
            "shelf_done" => json!({"answers": self.done(data, text("id"), now, state), "next": self.next()}),
            "shelf_may" => {
                let allowed: Vec<String> = ask["allowed"].as_array().into_iter().flatten().filter_map(|word| word.as_str().map(str::to_string)).collect();
                let mut answer = self.may(data, &ask["row"], text("from"), &allowed, Press::No, now, state);
                if let Some(answer) = answer.as_object_mut() {
                    answer.insert("next".into(), json!(self.next()));
                }
                answer
            }
            "shelf_keep" => json!({"kept": self.keep()}),
            _ => json!({"ok": false, "words": format!("the shelf does not know {what}")}),
        }
    }
}

#[cfg(test)]
mod tests;
