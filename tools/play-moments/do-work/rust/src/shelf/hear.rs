//! An event comes in: clean it, find the rows that take it, and start them.

use serde_json::{json, Map, Value};

use super::row::{Per, Quiet, Row};
use super::{why, After, Moment, Shelf};
use crate::data::Data;
use crate::fit::Facts;
use crate::people::Reader;
use crate::{fill, fit};

/// What the rows of one call come to.
#[derive(Clone, Copy, PartialEq, PartialOrd)]
pub(super) enum Mode {
    Play,
    Words,
    Hold,
    /// Only the typing stands in the way.
    Typing,
    Skip,
}

impl Shelf {
    /// `own`: the person's own tap, key or phrase on this computer. The host says it, never the event, so nothing from
    /// outside can claim it.
    pub fn hear(&mut self, data: &Data, event: &Value, own: bool, now: f64, state: &Value) -> Vec<Value> {
        let Some((moment, target)) = self.read_event(event, own) else { return Vec::new() };
        // A test press leaves no trace: it does not even move what is waiting.
        let mut answers = Vec::new();
        if moment.test {
            if !state.is_null() {
                self.busy = self.read_state(state);
            }
        } else {
            self.tick(now, state);
            self.release(data, &mut answers);
            if self.heard_before(&moment) {
                return answers;
            }
        }
        match target {
            // A press on one row plays that row, switched on or not.
            Some(id) => {
                if let Some(&at) = self.by_id.get(&id) {
                    self.start(data, at, moment, &mut answers);
                }
            }
            None => self.match_rows(data, moment, &mut answers),
        }
        answers
    }

    /// The event, with words from outside cleaned by what `events.json` says about each fact, and the row it names.
    fn read_event(&self, event: &Value, own: bool) -> Option<(Moment, Option<String>)> {
        let event = event.as_object()?;
        let on = event.get("on")?.as_str()?.trim().to_lowercase();
        if on.is_empty() || on.chars().count() > 40 {
            return None;
        }
        let id = id_of(event);
        let test = is_test(event);
        // Only a press may name a row: an event from outside must not pick which of your rows play.
        let target = (own || test).then(|| event.get("row").and_then(Value::as_str).map(str::to_string)).flatten();
        let known = self.events.get(&on).map(|row| &row["facts"]);
        let mut facts = Map::new();
        for (name, value) in event {
            if matches!(name.as_str(), "on" | "id" | "test") || (name == "row" && target.is_some()) || name.len() > 40 || facts.len() >= 32 {
                continue;
            }
            let spec = known.and_then(|facts| facts.get(name));
            if let Some(value) = self.clean_fact(spec, value) {
                facts.insert(name.clone(), value);
            }
        }
        let moment = Moment { on, id, test, own, facts, times: 1, ..Moment::default() };
        Some((moment, target))
    }

    /// An unknown fact counts as from outside. An unknown number stays unknown: it is never read as 0.
    fn clean_fact(&self, spec: Option<&Value>, value: &Value) -> Option<Value> {
        let outside = spec.is_none_or(|spec| spec["outside"] == json!(true));
        match spec.and_then(|spec| spec["kind"].as_str()) {
            Some("number") => match value {
                Value::Number(_) => Some(value.clone()),
                Value::String(text) => text.trim().parse::<f64>().ok().filter(|number| number.is_finite()).map(|number| json!(number)),
                _ => None,
            },
            Some("yes-no") => value.is_boolean().then(|| value.clone()),
            _ => {
                let most = spec.and_then(|spec| spec["most"].as_u64()).map_or(self.limits.outside_letters, |most| most as usize);
                let one = |value: &Value| match value {
                    Value::String(text) if outside => {
                        let kept = fill::clean(text, most, &self.limits.blocked_words);
                        (!kept.is_empty()).then(|| Value::String(kept))
                    }
                    // Not from a stranger, so left as it is, but never longer than a row's words may be.
                    Value::String(text) => Some(Value::String(text.chars().take(self.limits.text_letters).collect())),
                    Value::Number(_) | Value::Bool(_) => Some(value.clone()),
                    _ => None,
                };
                match value {
                    Value::Array(list) => {
                        let kept: Vec<Value> = list.iter().take(self.limits.gathered_names).filter_map(one).collect();
                        (!kept.is_empty()).then_some(Value::Array(kept))
                    }
                    value => one(value),
                }
            }
        }
    }

    /// Whether it came before, which its id says. A test is always new.
    pub fn knows(&self, event: &Map<String, Value>) -> bool {
        !is_test(event) && id_of(event).is_some_and(|id| self.heard_set.contains(&mark(&id)))
    }

    /// The same id counts once. Only a short mark of each is kept, and only the newest.
    fn heard_before(&mut self, moment: &Moment) -> bool {
        let Some(id) = &moment.id else { return false };
        let mark = mark(id);
        if !self.heard_set.insert(mark) {
            return true;
        }
        self.heard.push_back(mark);
        while self.heard.len() > self.limits.heard_ids {
            if let Some(oldest) = self.heard.pop_front() {
                self.heard_set.remove(&oldest);
            }
        }
        false
    }

    fn match_rows(&mut self, data: &Data, moment: Moment, answers: &mut Vec<Value>) {
        let Some(listening) = self.listening.get(&moment.on).cloned() else { return };
        // What the event says itself comes first.
        let mut known = self.also.clone();
        known.extend(moment.facts.clone());
        let before = if moment.test { None } else { self.grown.before(self.events.get(&moment.on), &moment.on, &known) };
        for at in listening {
            if !self.is_on(&self.rows[at]) {
                continue;
            }
            let Some(moment) = self.taken(at, &moment, &known, before.as_ref()) else { continue };
            let moment = self.led_here(moment);
            let row = &self.rows[at];
            let gather = row.gather.min(self.limits.gather_most_ms);
            if gather > 0 && !moment.own && !moment.test {
                // More of the same joins what is already waiting, whatever it waits for.
                let after = After::Gather(self.now + gather);
                let id = row.id.clone();
                self.hold(&id, after, moment);
                answers.push(answer("later", &id, why::GATHERING));
            } else {
                self.start(data, at, moment, answers);
            }
        }
    }

    /// The event as this row takes it, when any `when` of the row does. Counts for `nth` as it goes, except for a test.
    /// `known`: all that is true now. `before`: what was true the last time, for an event that grows.
    fn taken(&mut self, at: usize, moment: &Moment, known: &Facts, before: Option<&Facts>) -> Option<Moment> {
        let row = &self.rows[at];
        let memory = self.memory.entry(row.id.clone()).or_default();
        memory.seen.resize(row.when.len(), 0);
        memory.totals.resize(row.when.len(), None);
        let mut taken: Option<Moment> = None;
        for (which, trigger) in row.when.iter().enumerate() {
            let fits = |facts: &Facts| fit::fits(trigger.wanted.as_ref(), facts);
            if trigger.on != moment.on || !fits(known) || before.is_some_and(fits) {
                continue;
            }
            let mut moment = moment.clone();
            moment.many = trigger.many.clone();
            if trigger.nth > 1 && !moment.test {
                if let Some(total) = moment.facts.get("total").and_then(Value::as_f64) {
                    // Every multiple, also one that a jump went past. The row hears which one.
                    let before = memory.totals[which].replace(total).filter(|last| *last <= total).unwrap_or(total - 1.0);
                    let Some(multiple) = fit::multiple_reached(before, total, trigger.nth) else { continue };
                    moment.facts.insert("total".into(), json!(multiple));
                } else {
                    memory.seen[which] += 1;
                    if memory.seen[which] % trigger.nth != 0 {
                        continue;
                    }
                }
            }
            match &mut taken {
                None => taken = Some(moment),
                // One way in that asks for no number is enough.
                Some(first) if moment.many.is_none() => first.many = None,
                Some(_) => {}
            }
        }
        taken
    }

    /// Which rows told their way to this event: the longest way of those that played just now and tell this word.
    fn led_here(&self, mut moment: Moment) -> Moment {
        // The person's own press starts fresh, whatever ran just before.
        if moment.own {
            return moment;
        }
        let tellers = self.telling.get(&moment.on).into_iter().flatten();
        let ways = tellers.filter_map(|&teller| {
            let teller = &self.rows[teller];
            let (played, way) = self.chains.get(&(teller.id.clone(), moment.test))?;
            (self.now - played <= teller.tells_late + self.limits.loop_slack_ms).then_some(way)
        });
        moment.chain = ways.max_by_key(|way| way.len()).cloned().unwrap_or_default();
        moment
    }

    /// One row, one moment: may it, and when.
    pub(super) fn start(&mut self, data: &Data, at: usize, moment: Moment, answers: &mut Vec<Value>) {
        let row = &self.rows[at];
        let id = row.id.clone();
        let rounds = moment.chain.iter().filter(|before| **before == id).count();
        if rounds >= self.limits.loop_rounds || moment.chain.len() >= self.limits.loop_chain {
            answers.push(answer("no", &id, why::LOOP));
            return;
        }
        let pressed = moment.own || moment.test;
        let mut mode = Mode::Play;
        if !pressed {
            if let Some(wait) = self.resting(row) {
                if row.gather > 0 {
                    self.hold(&id, After::Gather(self.now + wait), moment);
                    answers.push(answer("later", &id, why::RESTING));
                } else {
                    answers.push(answer("no", &id, why::RESTING));
                }
                return;
            }
            if self.played_out(at) {
                answers.push(answer("no", &id, why::MOST));
                return;
            }
            mode = self.mode(&self.rows[at]);
        }
        match mode {
            Mode::Skip => answers.push(answer("no", &id, why::SKIPPED)),
            Mode::Hold => {
                self.hold(&id, After::Quiet, moment);
                answers.push(answer("later", &id, why::BUSY));
            }
            Mode::Typing => {
                self.hold(&id, After::Typing, moment);
                answers.push(answer("later", &id, why::TYPING));
            }
            Mode::Play | Mode::Words => {
                if !pressed && self.too_much() {
                    answers.push(answer("no", &id, why::TOO_MUCH));
                    return;
                }
                if mode == Mode::Words {
                    self.count(&id, &moment);
                    answers.push(self.say(data, &self.rows[at], &moment));
                } else if self.rows[at].line.is_some() && !moment.test {
                    self.line_up(at, moment, answers);
                } else {
                    self.count(&id, &moment);
                    self.played(&id, &moment);
                    answers.push(play(&id, &moment, false));
                }
            }
        }
    }

    /// What this row does with what the computer is doing right now.
    pub(super) fn mode(&self, row: &Row) -> Mode {
        let busy = &self.busy;
        // Nothing moves over a password box or a sleeping screen, whatever the row says.
        if busy.wait {
            return Mode::Hold;
        }
        let as_the_row_says = match (busy.quiet, row.quiet) {
            (false, _) | (true, Quiet::Play) => Mode::Play,
            (true, Quiet::Words) => Mode::Words,
            (true, Quiet::Later) => Mode::Hold,
            (true, Quiet::Skip) => Mode::Skip,
        };
        let as_the_mode_says = match busy.surprises.as_deref() {
            None => Mode::Play,
            Some("words") => Mode::Words,
            Some("skip") => Mode::Skip,
            Some(_) => Mode::Hold,
        };
        let mode = if as_the_mode_says > as_the_row_says { as_the_mode_says } else { as_the_row_says };
        if busy.typing && row.covers_screen && mode == Mode::Play { Mode::Typing } else { mode }
    }

    /// How long the row still has to rest.
    fn resting(&self, row: &Row) -> Option<i64> {
        let last = self.memory.get(&row.id)?.last?;
        let left = row.rest - (self.now - last);
        (left > 0).then_some(left)
    }

    fn played_out(&mut self, at: usize) -> bool {
        let row = &self.rows[at];
        let times = row.times;
        let Some(memory) = self.memory.get_mut(&row.id) else { return times < 1 };
        let span = match row.per {
            Per::Ever => return memory.ever >= times as u64,
            Per::Hour => 3_600_000,
            Per::Day => 86_400_000,
        };
        while memory.plays.front().is_some_and(|&then| self.now - then >= span) {
            memory.plays.pop_front();
        }
        memory.plays.len() as i64 >= times
    }

    /// Many rows may listen for one word. Only so many start by themselves in a short while.
    fn too_much(&mut self) -> bool {
        while self.starts.front().is_some_and(|&then| self.now - then >= self.limits.starts_ms) {
            self.starts.pop_front();
        }
        self.starts.len() >= self.limits.starts
    }

    /// Writes down that a row is going to play. A test is not written down, and a press only starts the row's rest.
    pub(super) fn count(&mut self, id: &str, moment: &Moment) {
        if moment.test {
            return;
        }
        let memory = self.memory.entry(id.to_string()).or_default();
        memory.last = Some(self.now);
        if moment.own {
            return;
        }
        memory.ever += 1;
        memory.plays.push_back(self.now);
        // A row never needs to remember more plays than it is allowed.
        let keep = self.by_id.get(id).map_or(self.limits.most_times, |&at| self.rows[at].times).max(0) as usize;
        while memory.plays.len() > keep {
            memory.plays.pop_front();
        }
        self.starts.push_back(self.now);
    }

    /// Notes when a row began to play, so what it tells can be followed.
    pub(super) fn played(&mut self, id: &str, moment: &Moment) {
        if self.by_id.get(id).is_some_and(|&at| !self.rows[at].tells.is_empty()) {
            let mut way = moment.chain.clone();
            way.push(id.to_string());
            self.chains.insert((id.to_string(), moment.test), (self.now, way));
        }
    }

    /// Only the sentence.
    pub(super) fn say(&self, data: &Data, row: &Row, moment: &Moment) -> Value {
        let look = |name: &str| moment.facts.get(name).cloned().or_else(|| row.value["blanks"][name].get("start").cloned());
        let words = Reader { data, row: &row.value, my_name: None, lines: false }.read(&row.words, &look);
        let mut said = answer("words", &row.id, &words);
        said["event"] = event_of(moment);
        said
    }
}

pub(super) fn answer(kind: &str, row: &str, words: &str) -> Value {
    json!({"answer": kind, "row": row, "words": words})
}

pub(super) fn play(row: &str, moment: &Moment, from_the_line: bool) -> Value {
    let mut answer = json!({"answer": "play", "row": row, "event": event_of(moment)});
    if from_the_line {
        // The host says `shelf_done` when this one is over, so the next may go.
        answer["line"] = json!(true);
    }
    answer
}

pub(super) fn event_of(moment: &Moment) -> Value {
    let mut event = Map::new();
    event.insert("on".into(), json!(moment.on));
    if let Some(id) = &moment.id {
        event.insert("id".into(), json!(id));
    }
    if moment.test {
        event.insert("test".into(), json!(true));
    }
    event.extend(moment.facts.clone());
    Value::Object(event)
}

fn id_of(event: &Map<String, Value>) -> Option<String> {
    match event.get("id") {
        Some(Value::String(id)) if !id.is_empty() => Some(id.clone()),
        Some(Value::Number(id)) => Some(id.to_string()),
        _ => None,
    }
}

fn is_test(event: &Map<String, Value>) -> bool {
    event.get("test").and_then(Value::as_bool) == Some(true)
}

/// A short, always-the-same mark of an id (FNV-1a).
fn mark(id: &str) -> u64 {
    id.bytes().fold(0xcbf2_9ce4_8422_2325, |mark, byte| (mark ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3))
}
