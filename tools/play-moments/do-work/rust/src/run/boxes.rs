//! Boxes for numbers, and what a name in curly brackets stands for.

use std::collections::BTreeMap;
use std::sync::Arc;

use serde_json::{json, Value};

use super::hear::Event;
use super::{About, Stage, What};
use crate::check::{as_number, names_in};
use crate::data::Row;
use crate::fill;
use crate::people::Reader;

/// What a box holds.
#[derive(Clone, Debug, PartialEq)]
pub(super) enum Held {
    Number(f64),
    Words(String),
}

impl Held {
    /// "=Juno" is words, everything else a number.
    fn read(value: &Value, letters: usize) -> Option<Held> {
        match value.as_str().and_then(|words| words.strip_prefix('=')) {
            Some(words) => Some(Held::Words(words.trim().chars().take(letters).collect())),
            None => number(value).map(Held::Number),
        }
    }

    /// Never below 0, never over the most.
    fn inside(self, most: f64) -> Held {
        match self {
            Held::Number(number) => Held::Number(number.clamp(0.0, most)),
            words => words,
        }
    }

    pub fn to_value(&self) -> Value {
        match self {
            Held::Number(number) => as_number(*number),
            Held::Words(words) => json!(words),
        }
    }
}

/// One box: one for all, or one for each person.
#[derive(Clone, Debug)]
pub(super) struct Count {
    pub each: bool,
    pub keep: bool,
    pub most: f64,
    /// What it holds for all. With `each`: what everybody starts with.
    pub all: Held,
    pub people: BTreeMap<String, Held>,
}

impl Count {
    fn of(&self, who: Option<&str>) -> &Held {
        who.filter(|_| self.each).and_then(|who| self.people.get(who)).unwrap_or(&self.all)
    }

    pub fn to_value(&self) -> Value {
        if self.each {
            self.people.iter().map(|(who, held)| (who.clone(), held.to_value())).collect::<Row>().into()
        } else {
            self.all.to_value()
        }
    }
}

/// What a name is asked for.
#[derive(Clone, Copy, PartialEq)]
pub(super) enum For {
    /// A name in curly brackets.
    Name,
    /// An `if` of a trigger: only what this event brings counts, not what started the moment.
    Trigger,
    /// An `if` of an option.
    Option,
}

impl Stage {
    /// Opens the boxes of a run. `kept` are numbers from yesterday.
    pub(super) fn open_boxes(&mut self, id: u32, kept: &Row) {
        let row = self.runs[&id].row.clone();
        let about = self.about_start(id, self.runs[&id].event.clone());
        for (name, spec) in row["count"].as_object().into_iter().flatten() {
            let most = spec["most"].as_f64().unwrap_or_else(|| self.data.most("box"));
            let start = fill::fill(&spec["start"], &|name| self.known(id, &about, name, For::Name));
            let mut count = Count { each: spec["each"] == true, keep: spec["keep"] == true, most, all: Held::read(&start, self.most("words")).unwrap_or(Held::Number(0.0)).inside(most), people: BTreeMap::new() };
            if let Some(run) = self.runs.get_mut(&id) {
                if run.together && count.each {
                    run.people.iter().for_each(|who| {
                        count.people.entry(who.clone()).or_insert_with(|| count.all.clone());
                    });
                }
                run.boxes.insert(name.clone(), count);
            }
        }
        self.boxes_are(id, kept);
    }

    /// Puts numbers back as they were, without a word to anybody who listens.
    pub(super) fn boxes_are(&mut self, id: u32, boxes: &Row) {
        let Some(run) = self.runs.get_mut(&id) else { return };
        for (name, value) in boxes {
            let Some(count) = run.boxes.get_mut(name) else { continue };
            match value {
                Value::Object(people) if count.each => {
                    let most = count.most;
                    count.people.extend(people.iter().filter_map(|(who, held)| Some((who.clone(), was(held)?.inside(most)))));
                }
                value if !count.each => count.all = was(value).unwrap_or_else(|| count.all.clone()).inside(count.most),
                _ => {}
            }
        }
        self.refresh(id, &boxes.keys().cloned().collect::<Vec<_>>());
    }

    /// Changes boxes. Whoever listens hears it, and words that show a number change with it.
    pub(super) fn count(&mut self, id: u32, about: &About, changes: &Row) {
        let letters = self.most("words");
        let Some(run) = self.runs.get_mut(&id) else { return };
        // By who it is about: the box, what it holds now, by how much that is more, and whether it is kept.
        let mut changed: BTreeMap<Option<String>, Vec<(String, Value, Option<f64>, bool)>> = BTreeMap::new();
        for (name, by) in changes {
            let Some(count) = run.boxes.get_mut(name) else { continue };
            let Some(new) = Held::read(by, letters) else { continue };
            let adds = by.as_str().is_some_and(|by| by.trim().starts_with(['+', '-']));
            let whos: Vec<Option<String>> = match (&about.who, count.each) {
                (_, false) => vec![None],
                (Some(who), true) => vec![Some(who.clone())],
                (None, true) => run.people.iter().cloned().map(Some).collect(),
            };
            for who in whos {
                let before = count.of(who.as_deref()).clone();
                let after = match (&new, &before) {
                    (Held::Number(by), Held::Number(before)) if adds => Held::Number(before + by),
                    // "+1" on words: they count as 0.
                    _ => new.clone(),
                }.inside(count.most);
                let news = (after != before).then(|| after.to_value());
                let more = match (&after, &before) {
                    (Held::Number(after), Held::Number(before)) => Some(after - before),
                    _ => None,
                };
                match &who {
                    Some(who) => {
                        count.people.insert(who.clone(), after);
                    }
                    None => count.all = after,
                }
                if let Some(news) = news {
                    changed.entry(who).or_default().push((name.clone(), news, more, count.keep));
                }
            }
        }
        let (row, test) = (run.id.clone(), run.test);
        let mut names: Vec<String> = Vec::new();
        for (who, boxes) in changed {
            for keep in [false, true] {
                let some = || boxes.iter().filter(|(.., kept)| *kept == keep);
                let news: Row = some().map(|(name, news, ..)| (name.clone(), news.clone())).collect();
                let more: Row = some().filter_map(|(name, _, more, _)| Some((name.clone(), as_number((*more)?)))).collect();
                if !news.is_empty() {
                    self.out.push(json!({"c": "count", "run": self.told(id), "row": row, "boxes": news, "more": more, "who": who, "keep": keep, "test": test}));
                }
            }
            // One number for all was still changed by somebody.
            let who = who.or_else(|| about.who.clone());
            // Nobody's name rather than a wrong one: the one who started the moment did not do this.
            let mut facts = Row::new();
            facts.insert("name".into(), json!(who));
            let boxes: Vec<String> = boxes.into_iter().map(|(name, ..)| name).collect();
            names.extend(boxes.iter().cloned());
            if about.round < self.most("rounds") as u32 {
                self.queue.push_back(Event { on: "count".into(), facts, who, boxes, scope: Some(vec![id]), round: about.round + 1, cause: about.cause, ..Event::default() });
            }
        }
        if !names.is_empty() {
            self.refresh(id, &names);
        }
    }

    /// What a name stands for: from the event, a blank, a box, or a fact the app keeps, in that order.
    pub(super) fn known(&self, id: u32, about: &About, name: &str, wanted: For) -> Option<Value> {
        let run = self.runs.get(&id)?;
        let event = |name: &str| {
            let own = about.facts.get(name);
            own.or_else(|| run.event.get(name).filter(|_| wanted != For::Trigger)).filter(|value| !value.is_null())
        };
        if about.facts.get(name).is_some_and(Value::is_null) {
            return None;
        }
        match name {
            "name" if about.who.is_some() => return about.who.as_ref().map(|who| json!(who)),
            "names" if run.together => return Some(json!(run.people)),
            "others" if event("others").is_none() => {
                let me = about.who.as_deref().or_else(|| event("name").and_then(Value::as_str));
                return Some(run.people.iter().filter(|who| Some(who.as_str()) != me).map(|who| json!(who)).collect());
            }
            "names" if event("names").is_none() => return event("name").cloned(),
            "name" if event("name").is_none() => return event("names").filter(|names| names.is_array()).cloned(),
            "thing" | "with" => {
                let side = usize::from(name == "with");
                if let Some(thing) = about.things[side].and_then(|piece| self.things.get(&piece)) {
                    // A thing also answers to what it plays.
                    return Some(if wanted == For::Name { json!(thing.name) } else { json!([thing.name, thing.plays]) });
                }
            }
            _ => {}
        }
        if name == "from" && event(name).is_none() {
            return run.from.clone().map(Value::String).or_else(|| run.event.get("name").cloned());
        }
        if let Some(value) = event(name) {
            return Some(value.clone());
        }
        if let Some(value) = run.blanks.get(name).filter(|value| !value.is_null()) {
            return Some(value.clone());
        }
        if let Some(blank) = run.row["blanks"].get(name) {
            // A blank may begin with what the event brings: "{name}".
            let start = blank.get("start")?;
            return Some(fill::fill(start, &|name| event(name).or_else(|| run.facts.get(name)).cloned())).filter(|start| !start.is_null());
        }
        if let Some(count) = run.boxes.get(name) {
            let everybody = count.each && about.who.is_none() && !count.people.is_empty();
            return Some(match (everybody, wanted) {
                (false, _) => count.of(about.who.as_deref()).to_value(),
                (true, For::Name) => {
                    let others = count.people.keys().filter(|who| !run.people.contains(who));
                    run.people.iter().chain(others).filter_map(|who| Some((who.clone(), count.people.get(who)?.to_value()))).collect::<Row>().into()
                }
                (true, _) => count.people.values().map(Held::to_value).collect(),
            });
        }
        run.facts.get(name).cloned()
    }

    /// The sentence of a moment, when it is new or reads differently now.
    pub(super) fn say_sentence(&mut self, id: u32) {
        let Some(run) = self.runs.get(&id).filter(|run| run.parent.is_none()) else { return };
        let about = self.about_start(id, run.event.clone());
        let words = self.read(id, &about, run.row["words"].as_str().unwrap_or_default(), false);
        let words = self.cleaned(id, &words, "text");
        let Some(run) = self.runs.get_mut(&id).filter(|run| run.sentence != words) else { return };
        run.sentence.clone_from(&words);
        let row = run.id.clone();
        self.out.push(json!({"c": "words", "run": id, "row": row, "words": words}));
    }

    /// Words of a run with their names filled in, for people. `lines`: on a board, where everybody has a line.
    pub(super) fn read(&self, id: u32, about: &About, text: &str, lines: bool) -> String {
        let Some(run) = self.runs.get(&id) else { return String::new() };
        let my_name = run.facts.get("my_name").and_then(Value::as_str).filter(|name| !name.is_empty());
        Reader { data: &self.data, row: &run.row, my_name, lines }.read(text, &|name| self.known(id, about, name, For::Name))
    }

    /// Words as they are shown: short enough, and cleaned when somebody else sent the row.
    pub(super) fn cleaned(&self, id: u32, words: &str, limit: &str) -> String {
        let most = self.most(limit);
        if self.runs.get(&id).is_some_and(|run| run.outside) {
            let blocked = self.blocked();
            let lines: Vec<String> = words.split('\n').map(|line| fill::clean(line, most, &blocked)).filter(|line| !line.is_empty()).collect();
            return shortened(&lines.join("\n"), most);
        }
        shortened(words, most)
    }

    fn blocked(&self) -> Vec<String> {
        self.data.list("blocked-words").iter().map(|word| word.to_string()).collect()
    }

    /// Words from outside are cleaned by what `events.json` says about each fact. A fact nobody knows is from outside.
    pub(super) fn clean_facts(&self, on: Option<&str>, facts: Row) -> Row {
        let spec = on.and_then(|on| self.data.row("events", on)).map(|event| &event["facts"]);
        let (most, blocked) = (self.most("outside-letters"), self.blocked());
        let one = |value: &Value| match value {
            Value::String(words) => json!(fill::clean(words, most, &blocked)),
            value => value.clone(),
        };
        facts.into_iter().map(|(name, value)| {
            let ours = spec.is_some_and(|spec| !spec[&name].is_null() && spec[&name]["outside"] != true);
            let value = match value {
                value if ours => value,
                Value::Array(list) => list.iter().take(self.most("gathered-names")).map(one).collect(),
                value => one(&value),
            };
            (name, value)
        }).collect()
    }

    /// The person fills in blanks while it runs. Everything that uses them changes.
    pub fn fill(&mut self, id: u32, blanks: Row) {
        let Some(run) = self.runs.get_mut(&id) else { return };
        let mut names = Vec::new();
        for (name, value) in blanks {
            if run.blanks.get(&name) != Some(&value) {
                run.blanks.insert(name.clone(), value);
                names.push(name);
            }
        }
        if !names.is_empty() {
            self.refresh(id, &names);
            self.drain();
            self.settle();
        }
    }

    /// It fires again with other blanks: they are for the new things. What is there already keeps what it came with.
    pub(super) fn pin_blanks(&mut self, id: u32, blanks: Row) {
        let Some(run) = self.runs.get_mut(&id) else { return };
        let mut before = Row::new();
        for (name, value) in blanks {
            let old = run.blanks.get(&name).or_else(|| run.row["blanks"][&name].get("start")).cloned().unwrap_or(Value::Null);
            if old != value {
                before.insert(name.clone(), old);
                run.blanks.insert(name, value);
            }
        }
        if before.is_empty() {
            return;
        }
        let pinned = |about: &Arc<About>| {
            let mut about = (**about).clone();
            for (name, value) in &before {
                about.facts.entry(name.clone()).or_insert_with(|| value.clone());
            }
            Arc::new(about)
        };
        for thing in self.things.values_mut().filter(|thing| thing.run == id) {
            thing.about = pinned(&thing.about);
        }
        for what in self.later.values_mut() {
            if let What::Step { run, about, .. } | What::Chosen { run, about, .. } = what {
                if *run == id {
                    *about = pinned(about);
                }
            }
        }
        self.say_sentence(id);
    }

    /// Everything of a run that names one of these is filled in anew.
    pub(super) fn refresh(&mut self, id: u32, names: &[String]) {
        self.say_sentence(id);
        let uses = |step: &Row| step.values().any(|value| mentions(value, names));
        let mut seen = Vec::new();
        let pieces: Vec<u32> = self.things.values().filter(|thing| thing.run == id && uses(&thing.step)).map(|thing| thing.piece).collect();
        for piece in pieces {
            let Some(thing) = self.things.get(&piece) else { continue };
            let (group, step, about, before) = (thing.group, thing.step.clone(), thing.about.clone(), thing.filled.clone());
            let Some(now) = self.filled(id, &step, &about) else { continue };
            let mut with = Row::new();
            for (name, value) in now.get("with").and_then(Value::as_object).into_iter().flatten() {
                if before.get("with").is_none_or(|before| before[name.as_str()] != *value) && (name != "many" || !seen.contains(&group)) {
                    with.insert(name.clone(), value.clone());
                }
            }
            seen.push(group);
            self.rename(piece, &now);
            if let Some(thing) = self.things.get_mut(&piece) {
                thing.filled = Arc::new(now);
            }
            if !with.is_empty() {
                self.change_with(piece, &with, &about, None, None);
            }
        }
    }
}

/// Does a value name one of these in curly brackets?
fn mentions(value: &Value, names: &[String]) -> bool {
    match value {
        Value::String(text) => names_in(text).iter().any(|name| names.iter().any(|one| one == name)),
        Value::Array(list) => list.iter().any(|one| mentions(one, names)),
        Value::Object(fields) => fields.values().any(|one| mentions(one, names)),
        _ => false,
    }
}

fn shortened(words: &str, most: usize) -> String {
    if words.chars().count() <= most {
        return words.into();
    }
    format!("{}…", words.chars().take(most.saturating_sub(1)).collect::<String>().trim_end())
}

/// What a box held yesterday: a number, or words as they were.
fn was(kept: &Value) -> Option<Held> {
    kept.as_f64().map(Held::Number).or_else(|| kept.as_str().map(|words| Held::Words(words.into())))
}

/// 5, "5", "+5" and "-1" are numbers.
pub(super) fn number(value: &Value) -> Option<f64> {
    value.as_f64().or_else(|| value.as_str()?.trim().parse().ok()).filter(|number| number.is_finite())
}
