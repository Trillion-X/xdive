//! Everything that does not play at once: gathering, the line, and what a call or a show held back.

use serde_json::{json, Value};

use super::hear::{answer, event_of, play, Mode};
use super::{why, After, Held, Moment, Playing, Shelf};
use crate::data::Data;
use crate::{fill, fit};

impl Shelf {
    pub fn due(&mut self, data: &Data, now: f64, state: &Value) -> Vec<Value> {
        self.tick(now, state);
        let mut answers = Vec::new();
        self.release(data, &mut answers);
        answers
    }

    /// A moment from the line is over. Only the one that is playing frees the line.
    pub fn done(&mut self, data: &Data, id: &str, now: f64, state: &Value) -> Vec<Value> {
        let now = if now.is_finite() { now } else { self.now.max(0) as f64 };
        self.tick(now, state);
        let mut answers = Vec::new();
        if self.playing.as_ref().is_some_and(|playing| playing.row == id) {
            self.playing = None;
        }
        self.release(data, &mut answers);
        answers
    }

    /// When to ask again, or nothing to wait for.
    pub fn next(&self) -> Option<i64> {
        let line_waits = self.held.iter().any(|held| matches!(held.after, After::Line(_)));
        let line = line_waits.then(|| self.playing.as_ref().map_or(self.now, |playing| playing.until));
        let each = self.held.iter().filter_map(|held| match held.after {
            After::Gather(at) | After::Time(at) => Some(at),
            After::Line(_) => None,
            // While busy the host calls when `state` changes. This is the look that does not depend on it.
            After::Quiet => Some(self.free_since.map_or(self.now, |free| free) + self.limits.after_busy_ms),
            After::Typing => Some(if self.busy.typing { self.now + self.limits.typing_ms } else { self.now }),
        });
        each.chain(line).min().map(|at| at.max(self.now))
    }

    /// Sets something aside. More of the same row joins what is already waiting for the same thing.
    pub(super) fn hold(&mut self, row: &str, after: After, moment: Moment) {
        let same = |held: &Held| {
            held.from.is_none() && held.row == row && held.moment.test == moment.test && std::mem::discriminant(&held.after) == std::mem::discriminant(&after)
        };
        // What waits for its turn stays apart: only `gather` makes many into one.
        if !matches!(after, After::Line(_)) {
            if let Some(at) = self.held.iter().position(same) {
                let mut waiting = self.held[at].moment.clone();
                self.join(&mut waiting, moment);
                self.held[at].moment = waiting;
                return;
            }
        }
        let mut first = Moment { names: Vec::new(), times: 0, facts: Default::default(), ..moment.clone() };
        self.join(&mut first, moment);
        let seq = self.next_seq();
        self.held.push(Held { row: row.to_string(), from: None, theirs: None, allowed: Vec::new(), after, moment: first, seq });
    }

    /// Many become one: names are listed, facts marked `adds` are summed, readings keep the newest, and words that do
    /// not agree are left out, or made again from a sum when `events.json` says how (`of` and `as`).
    pub(super) fn join(&self, into: &mut Moment, more: Moment) {
        let spec = self.events.get(&into.on).map(|row| &row["facts"]);
        let first = into.times == 0;
        into.times += more.times.max(1);
        // One that may play however few they are lets the others play too.
        into.many = into.many.take().filter(|_| more.many.is_some());
        if more.chain.len() > into.chain.len() {
            into.chain = more.chain;
        }
        let new_names = more.names.into_iter().chain(more.facts.get("name").into_iter().flat_map(|name| match name {
            Value::Array(several) => several.iter().map(fill::in_words).collect(),
            one => vec![fill::in_words(one)],
        }));
        for name in new_names {
            if !name.is_empty() && into.names.len() < self.limits.gathered_names && !into.names.contains(&name) {
                into.names.push(name);
            }
        }
        if !first {
            let gone: Vec<String> = into.facts.keys().filter(|name| !more.facts.contains_key(*name)).cloned().collect();
            for name in gone {
                let fact = &into.facts[&name];
                if !fact.is_number() && name != "name" && name != "names" {
                    into.facts.remove(&name);
                    into.differ.push(name);
                }
            }
        }
        for (name, value) in more.facts {
            if name == "name" || name == "names" || into.differ.contains(&name) {
                continue;
            }
            let adds = spec.is_some_and(|facts| facts[&name]["adds"] == json!(true));
            match into.facts.get(&name) {
                None if first || value.is_number() => _ = into.facts.insert(name, value),
                None => into.differ.push(name),
                Some(sum) if adds => {
                    let total = sum.as_f64().unwrap_or(0.0) + value.as_f64().unwrap_or(0.0);
                    into.facts.insert(name, json!(total));
                }
                Some(_) if value.is_number() => _ = into.facts.insert(name, value),
                Some(before) if *before != value => {
                    into.facts.remove(&name);
                    into.differ.push(name);
                }
                Some(_) => {}
            }
        }
        match into.names.as_slice() {
            [] => {}
            [one] => _ = into.facts.insert("name".into(), json!(one)),
            several => {
                into.facts.insert("name".into(), json!(several));
                into.facts.insert("names".into(), json!(several));
            }
        }
        if into.times < 2 {
            return;
        }
        into.facts.insert("many".into(), json!(into.times));
        // Words the app wrote about one event, such as what one person paid, are not true of a sum. They go, or are
        // made again from the sum when `events.json` says how (`of` and `as`).
        let facts = spec.and_then(Value::as_object);
        let summed = facts.into_iter().flatten().any(|(name, rule)| rule["adds"] == json!(true) && into.facts.contains_key(name));
        for (name, rule) in facts.into_iter().flatten().filter(|_| summed) {
            let written = rule["kind"] == "words" && rule["outside"] != json!(true);
            if !written || !(into.facts.contains_key(name) || into.differ.contains(name)) {
                continue;
            }
            into.facts.remove(name);
            if let (Some(of), Some(shape)) = (rule["of"].as_str(), rule["as"].as_str()) {
                if let Some(sum) = into.facts.get(of) {
                    into.facts.insert(name.clone(), json!(shape.replace("{}", &fill::in_words(sum))));
                }
            }
        }
    }

    /// Everything whose time has come.
    pub(super) fn release(&mut self, data: &Data, answers: &mut Vec<Value>) {
        if self.playing.as_ref().is_some_and(|playing| self.now >= playing.until) {
            self.playing = None;
        }
        let ready = |held: &Held| match held.after {
            After::Gather(at) | After::Time(at) => (at <= self.now).then_some(at),
            After::Typing => (!self.busy.typing).then_some(self.now),
            After::Line(_) | After::Quiet => None,
        };
        let mut due: Vec<(i64, u64)> = self.held.iter().filter_map(|held| Some((ready(held)?, held.seq))).collect();
        due.sort_unstable();
        for (_, seq) in due {
            if let Some(held) = self.take(seq) {
                self.let_go(data, held, answers);
            }
        }
        if self.free_since.is_some_and(|free| self.now - free >= self.limits.after_busy_ms) {
            self.after_quiet(data, answers);
        }
        self.next_in_line(data, answers);
    }

    fn take(&mut self, seq: u64) -> Option<Held> {
        let at = self.held.iter().position(|held| held.seq == seq)?;
        Some(self.held.remove(at))
    }

    fn let_go(&mut self, data: &Data, held: Held, answers: &mut Vec<Value>) {
        if held.from.is_some() {
            answers.push(self.let_a_friend_go(data, held));
        } else if let Some(&at) = self.by_id.get(&held.row) {
            let mut moment = held.moment;
            if moment.many.take().is_none_or(|many| fit::fits_one(&many, &json!(moment.times))) {
                self.start(data, at, moment, answers);
            } else {
                answers.push(answer("no", &held.row, why::TOO_FEW));
            }
        }
    }

    /// What a call or a show held back comes as one thing: one row plays once, several are told in one sentence.
    fn after_quiet(&mut self, data: &Data, answers: &mut Vec<Value>) {
        let waited: Vec<u64> = self.held.iter().filter(|held| held.after == After::Quiet).map(|held| held.seq).collect();
        let mut waited: Vec<Held> = waited.into_iter().filter_map(|seq| self.take(seq)).collect();
        if waited.len() < 2 {
            if let Some(held) = waited.pop() {
                let times = held.moment.times;
                let from = answers.len();
                self.let_go(data, held, answers);
                if let Some(first) = answers.get_mut(from) {
                    first["waited"] = json!(times);
                }
            }
            return;
        }
        let mut told = Vec::new();
        let mut list = Vec::new();
        for held in &waited {
            let row = match &held.theirs {
                Some(theirs) => Some(theirs.clone()),
                None => self.by_id.get(&held.row).map(|&at| self.rows[at].value.clone()),
            };
            let Some(row) = row else { continue };
            let name = row["name"].as_str().unwrap_or(&held.row).to_string();
            list.push(if held.moment.times > 1 { format!("{name} ({})", held.moment.times) } else { name.clone() });
            let mut one = json!({"row": held.row, "name": name, "times": held.moment.times, "event": event_of(&held.moment)});
            if let Some(from) = &held.from {
                one["from"] = json!(from);
                one["moment"] = row;
            }
            told.push(one);
        }
        if !told.is_empty() {
            let words = format!("{}{}.", why::WHILE_BUSY, fill::in_words(&json!(list)));
            answers.push(json!({"answer": "words", "row": null, "words": words, "waited": told}));
        }
    }

    /// A lined row plays now, waits, or is told the line is full.
    pub(super) fn line_up(&mut self, at: usize, moment: Moment, answers: &mut Vec<Value>) {
        let id = self.rows[at].id.clone();
        let size = self.rows[at].line.unwrap_or(1);
        let waiting = self.held.iter().filter(|held| matches!(held.after, After::Line(_))).count();
        if self.playing.is_none() && waiting == 0 {
            self.count(&id, &moment);
            self.take_the_floor(at, &moment);
            answers.push(play(&id, &moment, true));
            return;
        }
        if waiting >= self.limits.line_waits {
            // The smallest and newest makes room, but only for something bigger.
            let smallest = self.held.iter().filter_map(|held| match held.after {
                After::Line(size) => Some((size, std::cmp::Reverse(held.seq))),
                _ => None,
            });
            match smallest.min() {
                Some((least, std::cmp::Reverse(seq))) if least < size => {
                    if let Some(out) = self.take(seq) {
                        answers.push(answer("no", &out.row, why::BUMPED));
                    }
                }
                _ => {
                    answers.push(answer("no", &id, why::LINE_FULL));
                    return;
                }
            }
        }
        self.count(&id, &moment);
        self.hold(&id, After::Line(size), moment);
        answers.push(answer("later", &id, why::IN_LINE));
    }

    /// The line is taken until `shelf_done`, or until it is clear that nobody will say it.
    fn take_the_floor(&mut self, at: usize, moment: &Moment) {
        let row = &self.rows[at];
        let lasts = row.lasts.map_or(self.limits.line_unsure_ms, |lasts| lasts + self.limits.line_grace_ms);
        let id = row.id.clone();
        self.playing = Some(Playing { row: id.clone(), until: self.now + lasts.min(self.limits.line_most_ms) });
        self.played(&id, moment);
    }

    /// Bigger first, then who came first.
    fn next_in_line(&mut self, data: &Data, answers: &mut Vec<Value>) {
        while self.playing.is_none() {
            let first = self.held.iter().filter_map(|held| match held.after {
                After::Line(size) => Some((size, std::cmp::Reverse(held.seq))),
                _ => None,
            });
            let Some((_, std::cmp::Reverse(seq))) = first.max() else { return };
            let Some(held) = self.take(seq) else { return };
            let Some(&at) = self.by_id.get(&held.row) else { continue };
            let pressed = held.moment.own;
            match if pressed { Mode::Play } else { self.mode(&self.rows[at]) } {
                Mode::Play => {
                    self.take_the_floor(at, &held.moment);
                    answers.push(play(&held.row, &held.moment, true));
                }
                // A call began while it waited: it goes the way the row says.
                Mode::Words => answers.push(self.say(data, &self.rows[at], &held.moment)),
                Mode::Skip => answers.push(answer("no", &held.row, why::SKIPPED)),
                Mode::Hold => self.hold(&held.row, After::Quiet, held.moment),
                Mode::Typing => self.hold(&held.row, After::Typing, held.moment),
            }
        }
    }
}
