//! A person's moments on one computer: what they have of their own, what is on, filled-in blanks, kept numbers, what plays
//! now, and the verbs that find, read, make, change, play, stop and forget one. The same in xDive's service and on xstage's
//! server. Which rows play, and when, is decided by the shelf. What is drawn, by the player.
//!
//! No clock, no files and no AI in here. The app gives the time (`Now`), writes what `Store` is told and asks the AI.
//!
//! What the app is told: `moment:play`, `moment:hear`, `moment:fill`, `moment:words`, `moment:end`, `moment:stop`,
//! `moments:changed`. What it says and asks: `Keeper::op`.

mod clock;
mod find;
mod friends;
mod make;
mod store;
#[cfg(test)]
mod tests;
mod verbs;

use std::collections::{BTreeMap, BTreeSet, HashSet, VecDeque};

use serde_json::{json, Map, Value};

use crate::{check, data::{Data, Table, ME}, fill, fit, friends::Friends, shelf::Shelf};
pub use make::{Writing, NO_AI};
pub use store::{whole, Held, Kept, Mine, Store, STEPS_BACK};
pub use verbs::{Asker, Wrong};

/// Under this name the store keeps their own pictures, sounds and videos.
const PIECES: &str = "pieces";
/// What the shelf remembers is written at most this often.
const SAVE_MS: i64 = 2_000;

/// The time where the person is.
#[derive(Clone, Copy, Debug)]
pub struct Now {
    /// Milliseconds since 1970.
    pub ms: i64,
    /// How many minutes the clock on their wall is ahead of UTC.
    pub ahead: i64,
}

impl Now {
    /// When this day ends there.
    fn midnight(&self) -> i64 {
        let ahead = self.ahead * 60_000;
        ((self.ms + ahead).div_euclid(24 * clock::AN_HOUR) + 1) * 24 * clock::AN_HOUR - ahead
    }
}

/// Messages for the app, in their order.
pub type Out = Vec<Value>;

pub struct Keeper<S: Store> {
    /// Where it is written.
    pub store: S,
    data: Data,
    shelf: Shelf,
    /// The ready-made ones, by id.
    ready_made: Table,
    unavailable: HashSet<String>,
    /// Those of this app's own packs (`home`). They are on until the person says otherwise.
    home: BTreeSet<String>,
    mine: BTreeMap<String, Mine>,
    running: BTreeMap<String, Running>,
    /// What the computer is doing, as the app said last.
    state: Value,
    app_is_here: bool,
    clock: clock::Clock,
    now: Now,
    next: Option<i64>,
    save_at: Option<i64>,
    /// What is on or runs changed: what is waited for has to be worked out again.
    stale: bool,
    count: u64,
    /// What an AI wrote from the person's own words, until they keep it: which one wrote it.
    made: Vec<(String, String)>,
    /// Who is in the room, what they sent, and what they may.
    friends: Friends,
    friends_kept: Value,
    /// Whoever was there when the person came into the room didn't come just now.
    in_a_room: bool,
}

/// A moment that plays now. With `how.keep` it is there again after a restart.
struct Running {
    row: Value,
    event: Value,
    blanks: Map<String, Value>,
    /// How it stood, as the core of the app said last. Only the core reads it.
    kept: Value,
    /// How long the yes to it lasts, when it is somebody else's. The stage ends it then.
    most_ms: Value,
    stays: bool,
    line: bool,
    test: bool,
}

impl Running {
    fn held(&self) -> Value {
        json!({ "row": self.row, "event": self.event, "blanks": self.blanks, "kept": self.kept, "most_ms": self.most_ms })
    }

    fn id(&self) -> &str {
        self.row["id"].as_str().unwrap_or_default()
    }

    /// The triggers it listens to while it runs: of its `ends`, and of every `while`.
    fn listens(&self) -> impl Iterator<Item = &Value> {
        let listens = self.row["while"].as_array().into_iter().flatten();
        self.row["ends"].as_array().into_iter().flatten().chain(listens.flat_map(|listen| listen["when"].as_array().into_iter().flatten()))
    }
}

fn with_blanks(mut row: Value, blanks: &Map<String, Value>) -> Value {
    for (name, value) in blanks {
        row["blanks"][name.as_str()]["start"] = value.clone();
    }
    row
}

impl<S: Store> Keeper<S> {
    /// `data` holds everything that ships: the rows of `read-data`, and the app's own packs, events and pieces.
    /// The words that come along are troubles for the app's log.
    pub fn open(mut data: Data, store: S, now: Now) -> (Keeper<S>, Vec<String>) {
        data.add(&store.kept(PIECES));
        let ready_made = data.table("moments").cloned().unwrap_or_default();
        let at_home = data.table("packs").into_iter().flatten().filter(|(_, pack)| pack["home"] == true);
        let home = at_home.flat_map(|(_, pack)| pack["moments"].as_array().into_iter().flatten()).filter_map(|id| id.as_str().map(str::to_string)).collect();
        let mine = store.mine();
        let (shelf, problems) = Shelf::open(&data, &store.kept("shelf"));
        let clock = clock::Clock::new(store.kept("looked").as_i64().unwrap_or(now.ms).min(now.ms));
        let staying = store.staying();
        let friends = Friends::open(&store.kept(friends::KEPT));
        let friends_kept = friends.keep();
        let mut keeper = Keeper { friends, friends_kept, store, data, shelf, ready_made, unavailable: HashSet::new(), home, mine, running: BTreeMap::new(), state: Value::Null, app_is_here: false, clock, now, next: None, save_at: None, stale: true, count: 0, made: Vec::new(), in_a_room: false };
        for (run_key, held) in staying {
            let blanks = held["blanks"].as_object().cloned().unwrap_or_default();
            keeper.running.insert(run_key, Running { row: held["row"].clone(), event: held["event"].clone(), blanks, kept: held["kept"].clone(), most_ms: held["most_ms"].clone(), stays: true, line: false, test: false });
        }
        let ids: Vec<String> = keeper.switched().cloned().collect();
        ids.iter().for_each(|id| keeper.shelve(id));
        (keeper, problems.iter().filter_map(|problem| problem["words"].as_str().map(str::to_string)).collect())
    }

    pub fn data(&self) -> &Data {
        &self.data
    }

    /// Their own pictures, sounds and videos, as the tables that everybody who draws or plays has to know too.
    pub fn pieces(&self) -> Value {
        self.store.kept(PIECES)
    }

    /// Hide a row while its device or program is absent, without losing the person's choice.
    pub fn available(&mut self, id: &str, available: bool) {
        let changed = if available { self.unavailable.remove(id) } else { self.unavailable.insert(id.into()) };
        if changed { self.shelve(id); }
    }

    pub fn explicitly_on(&self, id: &str) -> bool {
        self.mine.get(id).is_some_and(|mine| !mine.forgotten && mine.on == Some(true))
    }

    /// A row by its id: the person's own first. None when it was forgotten.
    pub fn row(&self, id: &str) -> Option<&Value> {
        let mine = self.mine.get(id);
        if self.unavailable.contains(id) || mine.is_some_and(|mine| mine.forgotten) {
            return None;
        }
        mine.and_then(|mine| mine.row.as_ref()).or_else(|| self.ready_made.get(id))
    }

    /// A row as the person has it: with their own words in its blanks.
    fn as_theirs(&self, id: &str) -> Option<Value> {
        self.row(id).map(|row| with_blanks(row.clone(), &self.blanks_of(id)))
    }

    fn blanks_of(&self, id: &str) -> Map<String, Value> {
        self.mine.get(id).map(|mine| mine.blanks.clone()).unwrap_or_default()
    }

    /// Their own is on until they say otherwise, and so is what came with this app. The rest is on when they said so.
    fn is_on(&self, id: &str) -> bool {
        let at_first = |mine: &Mine| if mine.row.is_some() { mine.maker.is_empty() } else { self.home.contains(id) };
        self.mine.get(id).map_or_else(|| self.home.contains(id), |mine| !mine.forgotten && mine.on.unwrap_or_else(|| at_first(mine)))
    }

    /// Every id that may be on.
    fn switched(&self) -> impl Iterator<Item = &String> {
        self.mine.keys().chain(self.home.iter().filter(|id| !self.mine.contains_key(*id)))
    }

    /// Puts a row on the shelf when it is on, and takes it off when it isn't. The shelf only holds what can play by itself.
    fn shelve(&mut self, id: &str) {
        if let Some(row) = self.row(id).cloned() {
            self.data.add(&json!({ "moments": { id: row } }));
        }
        match self.row(id).filter(|_| self.is_on(id)).map(|row| self.as_it_waits(row, &self.blanks_of(id))) {
            Some(row) => _ = self.shelf.put(&self.data, &row, Some(true)),
            None => self.shelf.drop_row(id),
        }
        self.stale = true;
        self.save_soon();
    }

    /// The row with the names in its triggers filled in, so `{alarm}` is a time the shelf can wait for.
    fn as_it_waits(&self, row: &Value, blanks: &Map<String, Value>) -> Value {
        let mut row = row.clone();
        let look = |name: &str, row: &Value| blanks.get(name).cloned().or_else(|| row["blanks"][name].get("start").cloned());
        let given = row.clone();
        let fill_in = |triggers: &mut Value| {
            for trigger in triggers.as_array_mut().into_iter().flatten() {
                if let Some(wanted) = trigger.get("if") {
                    trigger["if"] = fill::fill(wanted, &|name| look(name, &given));
                }
                if clock::brings(trigger) {
                    clock::settle(trigger);
                }
            }
        };
        fill_in(&mut row["when"]);
        fill_in(&mut row["ends"]);
        for listen in row["while"].as_array_mut().into_iter().flatten() {
            fill_in(&mut listen["when"]);
        }
        // What the row doesn't have is not made up.
        if let Some(fields) = row.as_object_mut() {
            fields.retain(|_, value| !value.is_null());
        }
        row
    }

    /// The rows that are on, as the shelf has them.
    fn waiting(&self) -> impl Iterator<Item = Value> + '_ {
        let on = self.switched().filter(move |id| self.is_on(id));
        on.filter_map(move |id| Some(self.as_it_waits(self.row(id)?, &self.blanks_of(id))))
    }

    /// Every word that a row which is on, or runs, waits for.
    fn awaited(&self) -> HashSet<String> {
        let word = |trigger: &Value| trigger["on"].as_str().map(str::to_lowercase);
        let on = self.switched().filter(|id| self.is_on(id)).filter_map(|id| self.row(id));
        let on = on.flat_map(|row| row["when"].as_array().into_iter().flatten()).filter_map(word);
        on.chain(self.running.values().flat_map(|run| run.listens().filter_map(word)).filter(|word| !self.player_hears(word))).collect()
    }

    /// Something the player hears by itself while anything plays, such as a shaken pointer.
    fn player_hears(&self, word: &str) -> bool {
        self.data.row("events", word).is_some_and(|event| event["player"] == true)
    }

    /// What an event says, and what is true of everything that happens now.
    fn known(event: &Map<String, Value>, now: Now) -> Map<String, Value> {
        let mut known = clock::facts(now);
        known.extend(event.clone());
        known
    }

    /// Does somebody wait for exactly this? One that takes any words doesn't count, whoever says them and at whatever hour, or
    /// no question would be answered.
    pub fn is_awaited(&self, event: &Map<String, Value>, now: Now) -> bool {
        let names_it = |trigger: &Value| trigger["if"].as_object().is_some_and(|wanted| wanted.keys().any(|fact| fact != "name" && event.contains_key(fact)));
        let known = Self::known(event, now);
        let fits = |trigger: &Value| trigger["on"] == event["on"] && names_it(trigger) && fit::fits(trigger.get("if"), &known);
        self.waiting().any(|row| row["when"].as_array().into_iter().flatten().any(fits))
            || self.running.values().any(|run| run.listens().any(fits))
    }

    /// After a change: the times somebody waits for. Gives every word somebody waits for now, when that may have changed.
    pub fn settle(&mut self) -> Option<HashSet<String>> {
        if !std::mem::take(&mut self.stale) {
            return None;
        }
        let rows: Vec<Value> = self.waiting().collect();
        let when = rows.iter().flat_map(|row| row["when"].as_array().into_iter().flatten());
        let times = when.chain(self.running.values().flat_map(Running::listens)).filter(|trigger| clock::brings(trigger));
        self.clock.set(times);
        Some(self.awaited())
    }

    fn save_soon(&mut self) {
        let at = self.now.ms + SAVE_MS;
        self.save_at.get_or_insert(at);
    }

    /// Writes what is not written yet. The app calls it before it ends.
    pub fn save(&mut self) -> Kept<()> {
        self.save_at = None;
        self.store.keep("shelf", &self.shelf.keep())?;
        self.store.keep("looked", &json!(self.clock.looked))
    }

    /// A file that can't be written is no reason to stop playing.
    fn said(&self, kept: Kept<()>, out: &mut Out) {
        if let Err(why) = kept {
            out.push(json!({ "type": "moments:trouble", "words": why }));
        }
    }

    /// An app that is gone draws nothing any more. What stays waits for it to come back.
    pub fn app_left(&mut self, now: Now, out: &mut Out) {
        self.now = now;
        if std::mem::take(&mut self.app_is_here) {
            let over: Vec<String> = self.running.iter().filter(|(_, run)| !run.stays).map(|(run_key, _)| run_key.clone()).collect();
            over.iter().for_each(|run_key| self.ended(run_key, out));
            // It held the connections, so nobody is in the room any more.
            self.friends.people(&self.data, &mut self.shelf, &Value::Null, false, now.ms, &self.state);
            self.in_a_room = false;
        }
    }

    /// The app can draw now. It gets what stays.
    fn app_came(&mut self, out: &mut Out) -> Vec<Value> {
        self.app_is_here = true;
        let over: Vec<String> = self.running.iter().filter(|(_, run)| !run.stays).map(|(run_key, _)| run_key.clone()).collect();
        over.iter().for_each(|run_key| self.friend_is_over(run_key, false, out));
        self.running.retain(|_, run| run.stays);
        self.running.iter().map(|(run_key, run)| self.to_play(run_key, run)).collect()
    }

    fn to_play(&self, run_key: &str, run: &Running) -> Value {
        let inside = self.inside(&run.row, &run.blanks);
        json!({ "type": "moment:play", "run_key": run_key, "row": run.row, "event": run.event, "blanks": run.blanks, "boxes": self.store.boxes(run.id()), "inside": inside, "kept": run.kept, "test": run.test, "most_ms": run.most_ms })
    }

    /// The moments that play inside this one and aren't as they came, with the person's own blanks. The app knows only what came.
    fn inside(&self, row: &Value, blanks: &Map<String, Value>) -> Map<String, Value> {
        let names_of = |row: &Value| row.as_object().map(check::moments_in).unwrap_or_default();
        let mut names: Vec<String> = names_of(row).into_iter().chain(blanks.values().filter_map(check::moment_named)).collect();
        let (mut seen, mut own) = (HashSet::new(), Map::new());
        while let Some(id) = names.pop() {
            let Some(row) = self.as_theirs(&id).filter(|_| seen.insert(id.clone())) else { continue };
            names.extend(names_of(&row));
            if self.mine.get(&id).is_some_and(|mine| mine.row.is_some() || !mine.blanks.is_empty()) {
                own.insert(id, row);
            }
        }
        own
    }

    /// Something happened. `own`: the person did it here, with their own hand, key or voice.
    pub fn hear(&mut self, mut event: Map<String, Value>, own: bool, now: Now, out: &mut Out) -> Vec<Value> {
        self.now = now;
        // Only the host can say that it was the person here. Whoever else calls themselves that is somebody else. Whose
        // birthday it is says the person's own row.
        let theirs = event.get("on").is_some_and(|on| on == clock::BIRTHDAY);
        match event.get("name").and_then(Value::as_str) {
            None if own => _ = event.insert("name".into(), json!(ME)),
            Some(ME) if !own && !theirs => _ = event.insert("name".into(), json!(fill::capital(ME))),
            _ => {}
        }
        // The same one again is nothing new for what plays either, also after a restart.
        if !self.shelf.knows(&event) {
            self.running_ones_hear(&event, out);
        }
        self.shelf.also = clock::facts(now);
        let answers = self.shelf.hear(&self.data, &Value::Object(event), own, now.ms as f64, &self.state);
        self.take_answers(answers, out)
    }

    /// What plays now hears it too. With an app there, it does the listening; without one, only kept numbers go on.
    fn running_ones_hear(&mut self, event: &Map<String, Value>, out: &mut Out) {
        // A press on a row is for that row alone.
        if event.contains_key("row") {
            return;
        }
        let listening = self.running.iter().filter(|(_, run)| run.listens().any(|trigger| trigger["on"] == event["on"]));
        let run_keys: Vec<String> = listening.map(|(run_key, _)| run_key.clone()).collect();
        if run_keys.is_empty() {
            return;
        }
        // It may have begun hours ago, so what is true now goes along.
        let event = Self::known(event, self.now);
        if self.app_is_here {
            if !event["on"].as_str().is_some_and(|word| self.player_hears(word)) {
                out.push(json!({ "type": "moment:hear", "event": event, "run_keys": run_keys }));
            }
            return;
        }
        for run_key in run_keys {
            self.goes_on_unseen(&run_key, &event, out);
        }
    }

    fn goes_on_unseen(&mut self, run_key: &str, event: &Map<String, Value>, out: &mut Out) {
        let mut heard = event.clone();
        // A changed number can be what something else in the row waits for. A few rounds are enough for any row.
        for _ in 0..4 {
            let Some(run) = self.running.get(run_key) else { return };
            let row = self.as_it_waits(&run.row, &run.blanks);
            let fits = |triggers: &Value| triggers.as_array().into_iter().flatten().any(|trigger| trigger["on"] == heard["on"] && fit::fits(trigger.get("if"), &heard));
            if fits(&row["ends"]) {
                return self.ended(run_key, out);
            }
            let steps: Vec<Value> = row["while"].as_array().into_iter().flatten().filter(|listen| fits(&listen["when"])).flat_map(|listen| listen["do"].as_array().cloned().unwrap_or_default()).collect();
            let blanks = run.blanks.clone();
            let changed = self.count_unseen(&row, &steps, event, &blanks, out);
            if changed.is_empty() {
                return;
            }
            heard = changed;
            heard.insert("on".into(), json!("count"));
        }
    }

    /// Kept numbers count when nobody sees it. Gives every kept number that changed.
    fn count_unseen(&mut self, row: &Value, steps: &[Value], event: &Map<String, Value>, blanks: &Map<String, Value>, out: &mut Out) -> Map<String, Value> {
        let id = row["id"].as_str().unwrap_or_default();
        let mut boxes = self.store.boxes(id);
        let mut changed = Map::new();
        for (name, by) in steps.iter().filter_map(|step| step["count"].as_object()).flatten() {
            let spec = &row["count"][name.as_str()];
            if spec["keep"] != true {
                continue;
            }
            let look = |wanted: &str| event.get(wanted).or_else(|| blanks.get(wanted)).cloned().or_else(|| row["blanks"][wanted].get("start").cloned());
            let number = |value: &Value| value.as_f64().or_else(|| value.as_str()?.trim().parse().ok()).filter(|number: &f64| number.is_finite());
            let by = fill::fill(by, &look);
            let Some(by_number) = number(&by) else { continue };
            let who = if spec["each"] == true { event.get("name").and_then(Value::as_str).unwrap_or_default() } else { "" };
            if spec["each"] == true && who.is_empty() {
                continue;
            }
            let start = number(&fill::fill(&spec["start"], &look)).unwrap_or(0.0);
            let held = if who.is_empty() { boxes.get(name) } else { boxes.get(name).and_then(|people| people.get(who)) };
            let before = held.and_then(Value::as_f64).unwrap_or(start);
            let adds = by.as_str().is_some_and(|by| by.trim().starts_with(['+', '-']));
            let after = (if adds { before + by_number } else { by_number }).clamp(0.0, spec["most"].as_f64().unwrap_or_else(|| self.data.most("box")));
            if after != before {
                let kept = self.store.keep_box(id, name, who, after);
                self.said(kept, out);
                boxes = self.store.boxes(id);
                changed.insert(name.clone(), whole(after));
            }
        }
        changed
    }

    /// What the shelf decided. Gives back what is only for the one who pressed: "it waits its turn".
    fn take_answers(&mut self, answers: Vec<Value>, out: &mut Out) -> Vec<Value> {
        let mut said = Vec::new();
        let mut todo = VecDeque::from(answers);
        while let Some(mut answer) = todo.pop_front() {
            self.save_soon();
            if Friends::is_about(&answer) {
                let todo = self.friends.released(&self.data, &mut self.shelf, answer, self.now.ms, &self.state);
                self.carry(todo, out);
                continue;
            }
            let told = self.friends.told_together(&answer);
            self.carry(told, out);
            // Only an AI's or a friend's answer brings the row along: made to fit, or as they sent it.
            let theirs = [&answer["moment"], &answer["row"]].into_iter().find(|row| row.is_object()).cloned();
            let id = theirs.as_ref().map_or(&answer["row"], |row| &row["id"]).as_str().unwrap_or_default().to_string();
            match answer["answer"].as_str() {
                Some("play" | "smaller") => {
                    if let Some(row) = theirs.or_else(|| self.row(&id).cloned()) {
                        let run_key = self.begin(row, &answer, out);
                        let was_seen = self.running.contains_key(&run_key);
                        if !was_seen && answer["line"] == true {
                            // Nobody will say that it is over.
                            todo.extend(self.shelf.done(&self.data, &id, self.now.ms as f64, &self.state));
                        }
                        answer["run_key"] = json!(run_key);
                        answer["row"] = json!(id);
                    }
                }
                Some("words") if self.app_is_here => out.push(json!({ "type": "moment:words", "row": answer["row"], "words": answer["words"], "waited": answer["waited"] })),
                _ => {}
            }
            said.push(answer);
        }
        said
    }

    fn begin(&mut self, row: Value, answer: &Value, out: &mut Out) -> String {
        let id = row["id"].as_str().unwrap_or_default().to_string();
        let event = answer["event"].clone();
        let mut blanks = self.blanks_of(&id);
        blanks.extend(answer["blanks"].as_object().cloned().unwrap_or_default());
        let test = event["test"] == true;
        let checked = check::check(&self.data, &row);
        // Set off again while it runs: the same run, and the player does what the row says (`how.again`).
        let same = self.running.iter().find(|(_, run)| run.id() == id && run.test == test && row["how"]["again"] != "again").map(|(run_key, _)| run_key.clone());
        self.count += 1;
        let run_key = same.unwrap_or_else(|| format!("{id}.{:x}.{:x}", self.now.ms, self.count));
        let stays = checked.row["how"]["keep"] == true && !test;
        let kept = self.running.get(&run_key).map(|run| run.kept.clone()).unwrap_or_default();
        let run = Running { row: checked.row, event, blanks, kept, most_ms: answer["most_ms"].clone(), stays, line: answer["line"] == true, test };
        if self.app_is_here {
            out.push(self.to_play(&run_key, &run));
        } else if !test {
            let steps = run.row["do"].as_array().cloned().unwrap_or_default();
            let (row, blanks) = (run.row.clone(), run.blanks.clone());
            self.count_unseen(&row, &steps, run.event.as_object().unwrap_or(&Map::new()), &blanks, out);
        }
        if run.stays {
            let kept = self.store.stays(&run_key, Some(&run.held()));
            self.said(kept, out);
        }
        if self.app_is_here || run.stays {
            self.running.insert(run_key.clone(), run);
            self.stale = true;
        }
        run_key
    }

    /// A run is over: the app said so, or nobody is there to say it.
    fn ended(&mut self, run_key: &str, out: &mut Out) {
        let Some(run) = self.running.remove(run_key) else { return };
        self.friend_is_over(run_key, false, out);
        if run.stays {
            let kept = self.store.stays(run_key, None);
            self.said(kept, out);
        }
        if run.line {
            let answers = self.shelf.done(&self.data, run.id(), self.now.ms as f64, &self.state);
            self.take_answers(answers, out);
        }
        self.stale = true;
    }

    /// Everything whose time has come.
    pub fn due(&mut self, now: Now, out: &mut Out) {
        self.now = now;
        for (event, late) in self.clock.due(now) {
            if late {
                // The computer was asleep. A morning that is long over doesn't start anything, but it ends the night.
                self.running_ones_hear(&event, out);
            } else {
                self.hear(event, false, now, out);
            }
        }
        if self.next.is_some_and(|at| at <= now.ms) {
            let answers = self.shelf.due(&self.data, now.ms as f64, &self.state);
            self.take_answers(answers, out);
        }
        let todo = self.friends.due(&self.data, &mut self.shelf, now.ms, &self.state);
        self.carry(todo, out);
        self.next = self.shelf.next();
        if self.save_at.is_some_and(|at| at <= now.ms) {
            let kept = self.save();
            self.said(kept, out);
        }
    }

    /// How long there is nothing to do, in milliseconds.
    pub fn sleeps(&mut self, now: Now) -> i64 {
        self.next = self.shelf.next();
        let at = [self.next, self.save_at, self.clock.next(now), self.friends.next(&self.data)].into_iter().flatten().min();
        at.map_or(clock::AN_HOUR, |at| at - now.ms).clamp(1, clock::AN_HOUR)
    }
}
