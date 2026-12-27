//! Reads a row that anybody may have written: fills in what was left out, brings numbers back inside their limits,
//! and says in plain words what it can't use and where. Whatever comes in, it answers.

use std::collections::BTreeSet;

use serde_json::{json, Value};

use crate::data::{choices, range, Data, Row};
use crate::fill::{fill_text, in_words};
use crate::needs;
use crate::times;

/// What a step does, exactly one of these.
pub const ACTS: [&str; 8] = ["play", "text", "change", "stop", "count", "set", "pick", "tell"];
const HOW_A_STEP_DOES_IT: [&str; 10] = ["at", "for", "every", "as", "seat", "where", "move", "leave", "into", "with"];
const FIELDS: [&str; 19] = ["id", "name", "words", "icon", "colour", "group", "when", "who", "people", "where", "do", "while", "count", "ends", "goodbye", "blanks", "how", "still", "from"];
/// So many words can be named in one sentence.
const FEW: usize = 12;
/// Names an `if` or a `stop` may always use.
const ALWAYS_THINGS: [&str; 4] = ["it", "other", "window", "edge"];
const ALWAYS_FACTS: [&str; 9] = ["name", "names", "others", "many", "from", "thing", "with", "it", "other"];
/// What is known of everything that happens, also before a moment plays.
const ANY_EVENT_FACTS: [&str; 4] = ["name", "hour", "day", "date"];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Weight {
    /// The row can't be saved like this.
    Stops,
    /// The step does not play.
    Skips,
    /// It plays, and this was put right or left alone.
    Note,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Problem {
    pub at: String,
    pub words: String,
    pub weight: Weight,
}

impl Problem {
    pub fn to_value(&self) -> Value {
        match self.weight {
            Weight::Stops => json!({"at": self.at, "words": self.words, "stops": true}),
            _ => json!({"at": self.at, "words": self.words}),
        }
    }
}

pub struct Checked {
    pub row: Value,
    pub problems: Vec<Problem>,
    pub needs: Vec<String>,
    /// Milliseconds when nobody does anything. None when something stays.
    pub lasts: Option<f64>,
    /// Events it listens for that nothing sends yet, and pieces that nobody gives yet, as `kind:name`.
    pub waits: Vec<String>,
    /// Events it listens for that come only when somebody tells them.
    pub told: Vec<String>,
}

impl Checked {
    /// May this row be saved and played?
    pub fn is_whole(&self) -> bool {
        self.problems.iter().all(|problem| problem.weight != Weight::Stops)
    }

    pub fn to_value(&self) -> Value {
        json!({
            "row": self.row,
            "problems": self.problems.iter().map(Problem::to_value).collect::<Vec<_>>(),
            "needs": self.needs,
            "lasts": self.lasts,
            "waits": self.waits,
            "told": self.told,
        })
    }
}

pub fn check(data: &Data, row: &Value) -> Checked {
    let mut checker = Checker::new(data);
    let row = checker.row(row).unwrap_or(Value::Null);
    let does = needs::does(data, &row);
    let events = |is: fn(&Value) -> bool| -> Vec<String> { listens_for(&row).into_iter().filter(|on| data.row("events", on).is_some_and(is)).map(str::to_string).collect() };
    let (mut waits, told) = (events(|event| !event["waits"].is_null()), events(|event| event["told"] == true));
    waits.extend(checker.not_given);
    Checked { needs: needs::needs(data, &does), lasts: does.lasts, waits, told, row, problems: checker.problems }
}

fn listens_for(row: &Value) -> BTreeSet<&str> {
    let listens = row["while"].as_array().into_iter().flatten().flat_map(|listens| listens["when"].as_array().into_iter().flatten());
    let all = row["when"].as_array().into_iter().flatten().chain(row["ends"].as_array().into_iter().flatten()).chain(listens);
    all.filter_map(|trigger| trigger["on"].as_str()).collect()
}

pub struct Checker<'a> {
    data: &'a Data,
    pub problems: Vec<Problem>,
    /// Names of things in the row. None: anything goes, as in a step whose names are filled in already.
    things: Option<BTreeSet<String>>,
    /// Names that may stand in curly brackets here. None: nobody can say.
    names: Option<BTreeSet<String>>,
    pub boxes: BTreeSet<String>,
    /// Bytes this check wrote into the row by itself. They don't count as the person's.
    filled_in: usize,
    /// The row gathers, so it learns how many came at once.
    gathers: bool,
    /// Pieces it plays that nobody gives here yet.
    not_given: BTreeSet<String>,
}

impl<'a> Checker<'a> {
    pub fn new(data: &'a Data) -> Checker<'a> {
        Checker { data, problems: Vec::new(), things: None, names: None, boxes: BTreeSet::new(), filled_in: 0, gathers: false, not_given: BTreeSet::new() }
    }

    /// Does the step that was just looked at play?
    pub fn plays(&self) -> bool {
        self.problems.iter().all(|problem| problem.weight == Weight::Note)
    }

    fn say(&mut self, weight: Weight, at: &str, words: String) {
        self.problems.push(Problem { at: at.to_string(), words, weight });
    }

    fn row(&mut self, given: &Value) -> Option<Value> {
        let Some(given) = given.as_object() else {
            self.say(Weight::Stops, "", format!("A moment is a row with fields, not {}.", kind_of(given)));
            return None;
        };
        let most = self.data.most("row-bytes");
        let bytes = serde_json::to_string(given).map_or(usize::MAX, |text| text.len()) as f64;
        // Far too big is not worth a look. Just too big is said at the end, when what the check filled in is known.
        if bytes > most * 4.0 || levels(given.values(), 1) > self.data.most("row-levels") as usize {
            self.say(Weight::Stops, "", format!("This row is too big. It may have {} characters and {} brackets in each other.", in_words(&json!(most)), self.data.most("row-levels")));
            return None;
        }

        self.boxes = given.get("count").and_then(Value::as_object).into_iter().flatten().map(|(name, _)| name.clone()).collect();
        self.things = Some(self.things_of(given));
        let own_names = self.names_from_row(given);
        let mut out = Row::new();

        let words = self.words(given.get("words"), "words", "words").filter(|words| !words.trim().is_empty());
        if words.is_none() {
            self.say(Weight::Stops, "words", "A moment needs one sentence that says what happens.".into());
        }
        let words = words.unwrap_or_default();
        let name = self.words(given.get("name"), "name", "name").filter(|name| !name.trim().is_empty());
        let name_start = first_words(&words, self.data.most("name") as usize);
        let id = given.get("id").filter(|id| !id.is_null()).and_then(|id| self.id(id));
        let id_start = as_id(name.as_deref().unwrap_or(&name_start), self.data.most("id") as usize);
        self.settle(&mut out, "id", id.map(Value::String), json!(id_start));
        self.settle(&mut out, "name", name.map(Value::String), json!(name_start));
        out.insert("words".into(), json!(words));
        self.names = own_names.clone();
        self.curly("words", &words);

        let first_picture = first_picture(given);
        let icon = given.get("icon").filter(|v| !v.is_null()).and_then(|icon| self.picture("icon", icon));
        self.settle(&mut out, "icon", icon, first_picture.clone());
        if let Some(colour) = given.get("colour").and_then(|colour| self.fit("colour", &json!({"kind": "colour"}), colour, false)) {
            out.insert("colour".into(), colour);
        }
        if let Some(group) = self.words(given.get("group"), "group", "group").map(|group| group.trim().to_string()).filter(|group| !group.is_empty()) {
            out.insert("group".into(), json!(group));
        }

        self.gathers = given.get("how").is_some_and(|how| how["gather"].as_f64() > Some(0.0));
        let when = self.triggers(given.get("when"), "when", "when");
        if !when.is_empty() {
            out.insert("when".into(), Value::Array(when));
        }
        let who = given.get("who").filter(|v| !v.is_null()).and_then(|who| match who.as_str() {
            Some(who) => {
                self.near("who", who, "who");
                Some(json!(who))
            }
            None => {
                self.wrong("who", "a word", who);
                None
            }
        });
        let together = who == Some(json!("together"));
        self.settle(&mut out, "who", who, self.data.start("who").clone());
        if let Some(people) = given.get("people").filter(|v| !v.is_null()) {
            let people = self.people(people);
            if !together {
                self.say(Weight::Note, "people", "Only a moment for “together” counts people.".into());
            }
            out.insert("people".into(), people);
        } else if together {
            self.settle(&mut out, "people", None, self.data.start("people").clone());
        }
        let place = given.get("where").filter(|v| !v.is_null()).and_then(|place| self.fit("where", self.data.limit("where"), place, false));
        self.settle(&mut out, "where", place, self.data.start("where").clone());

        let steps = self.steps(given.get("do"), "do");
        if steps.is_empty() {
            self.say(Weight::Stops, "do", "A moment needs at least one step.".into());
        }
        out.insert("do".into(), Value::Array(steps));

        let mut listens = Vec::new();
        for (at, one) in self.list(given.get("while"), "while", "while") {
            let Some(one) = one.as_object() else {
                self.wrong(&at, "a row with “when” and “do”", &one);
                continue;
            };
            let when = self.triggers(one.get("when"), &format!("{at}, when"), "when");
            self.names = self.names_with(&own_names, &when);
            let steps = self.steps(one.get("do"), &format!("{at}, do"));
            self.names = own_names.clone();
            if when.is_empty() || steps.is_empty() {
                self.say(Weight::Note, &at, "This does nothing. It needs a “when” and a “do”.".into());
            }
            let mut kept = Row::new();
            kept.insert("when".into(), Value::Array(when));
            kept.insert("do".into(), Value::Array(steps));
            self.others(&at, one, &["when", "do"], &mut kept);
            listens.push(Value::Object(kept));
        }
        if !listens.is_empty() {
            out.insert("while".into(), Value::Array(listens));
        }

        let boxes = self.boxes_of(given.get("count"));
        if !boxes.is_empty() {
            out.insert("count".into(), Value::Object(boxes));
        }
        let ends = self.triggers(given.get("ends"), "ends", "ends");
        if !ends.is_empty() {
            out.insert("ends".into(), Value::Array(ends));
        }
        let goodbye: Vec<Value> = {
            let steps = self.list(given.get("goodbye"), "goodbye", "goodbye");
            steps.into_iter().filter_map(|(at, step)| self.step(&at, &step, true)).map(Value::Object).collect()
        };
        if !goodbye.is_empty() {
            out.insert("goodbye".into(), Value::Array(goodbye));
        }
        let blanks = self.blanks(given.get("blanks"));
        if !blanks.is_empty() {
            out.insert("blanks".into(), Value::Object(blanks));
        }
        let how = self.how(given.get("how"));
        out.insert("how".into(), how);
        let still = given.get("still").filter(|v| !v.is_null()).and_then(|still| self.picture("still", still));
        self.settle(&mut out, "still", still, first_picture);
        if let Some(from) = self.from(given.get("from")) {
            out.insert("from".into(), from);
        }
        self.others("", given, &FIELDS, &mut out);

        self.circles(&out);
        let bytes = serde_json::to_string(&out).map_or(0, |text| text.len()).saturating_sub(self.filled_in);
        if bytes as f64 > most {
            self.say(Weight::Stops, "", format!("This row is too big: {bytes} characters. It may have {}.", in_words(&json!(most))));
        }
        Some(Value::Object(out))
    }

    /// Writes a field, and remembers its bytes when it says no more than what counts anyway.
    fn settle(&mut self, out: &mut Row, name: &str, value: Option<Value>, start: Value) {
        let value = value.unwrap_or_else(|| start.clone());
        if value.is_null() {
            return;
        }
        if value == start {
            self.filled_in += name.len() + 4 + serde_json::to_string(&value).map_or(0, |text| text.len());
        }
        out.insert(name.into(), value);
    }

    // ---- steps

    fn steps(&mut self, list: Option<&Value>, at: &str) -> Vec<Value> {
        let list = self.list(list, at, "do");
        list.into_iter().filter_map(|(at, step)| self.step(&at, &step, true)).map(Value::Object).collect()
    }

    /// One step, put right. `deep`: the lists inside a `pick` too.
    pub fn step(&mut self, at: &str, step: &Value, deep: bool) -> Option<Row> {
        let Some(step) = step.as_object() else {
            self.say(Weight::Skips, at, format!("A step is a row with fields, not {}.", kind_of(step)));
            return None;
        };
        let acts: Vec<&str> = ACTS.into_iter().filter(|act| step.get(*act).is_some_and(|v| !v.is_null())).collect();
        match acts.as_slice() {
            [_] => {}
            [] => self.say(Weight::Skips, at, format!("This step does nothing. It needs one of {}.", listed(&ACTS))),
            several => self.say(Weight::Skips, at, format!("A step does exactly one thing. This one has {}.", listed(several))),
        }
        let mut out = Row::new();
        for (name, value) in step.iter().filter(|(_, value)| !value.is_null()) {
            let here = join(at, name);
            let kept = match name.as_str() {
                "play" => self.play(&here, value),
                "text" => {
                    let spoken = step.get("with").is_some_and(|with| with.get("voice").is_some_and(|v| !v.is_null()));
                    self.words(Some(value), &here, if spoken { "say" } else { "text" }).map(|words| {
                        self.curly(&here, &words);
                        json!(words)
                    })
                }
                "change" | "stop" => self.thing(&here, value),
                "into" => {
                    if !step.contains_key("change") {
                        self.say(Weight::Note, &here, "Only a “change” can turn something into something else.".into());
                    }
                    self.play(&here, value)
                }
                "count" => self.count(&here, value),
                "set" => self.set(&here, value),
                "pick" => self.pick(&here, value, deep),
                "tell" => self.words(Some(value), &here, "on").map(Value::String),
                "for" if value == "stay" => Some(value.clone()),
                "at" | "for" | "every" => self.fit(&here, self.data.limit(name), value, false),
                "as" => self.words(Some(value), &here, "as").map(|name| {
                    self.curly(&here, &name);
                    json!(name)
                }),
                "seat" => match value.as_u64() {
                    Some(1..) => Some(value.clone()),
                    _ => {
                        self.wrong(&here, "a place in the game, such as 1", value);
                        self.skip()
                    }
                },
                "where" => self.fit(&here, self.data.limit("where"), value, false),
                "move" | "leave" => self.fit(&here, &json!({"kind": "motion"}), value, false),
                "with" => self.with(&here, value, step),
                _ => {
                    self.field(&here, name, ACTS.into_iter().chain(HOW_A_STEP_DOES_IT));
                    Some(value.clone())
                }
            };
            if let Some(kept) = kept {
                out.insert(name.clone(), kept);
            }
        }
        Some(out)
    }

    fn play(&mut self, at: &str, value: &Value) -> Option<Value> {
        let Some(text) = value.as_str() else {
            self.wrong(at, "a kind and a name, such as “sound:pop”", value);
            return self.skip();
        };
        if self.curly(at, text) {
            return Some(value.clone());
        }
        match text.split_once(':') {
            Some((kind, name)) if self.data.is_one_of("play", kind) => self.known(at, kind, name.trim()),
            Some((kind, _)) => self.unknown(at, "kind of thing", kind, &self.data.list("play"), Weight::Skips),
            None => {
                let kinds = self.data.list("play");
                let kind = kinds.iter().find(|kind| self.data.table_of(kind).is_some_and(|table| table.contains_key(text)));
                let hint = kind.map_or_else(|| "such as “sound:pop”".to_string(), |kind| format!("here “{kind}:{text}”"));
                self.say(Weight::Skips, at, format!("“{}” needs its kind in front, {hint}.", short(text)));
            }
        }
        Some(value.clone())
    }

    /// Is there such a picture, force or material? A kind without a table has names only the app knows.
    fn known(&mut self, at: &str, kind: &str, name: &str) {
        if let Some(table) = self.data.table_of(kind) {
            // `cursor:Juno` is the cursor of somebody.
            let somebodys = kind == "place" && name.split_once(':').is_some_and(|(place, who)| !who.is_empty() && table.get(place).is_some_and(|place| place["at"] == "pointer"));
            if !table.contains_key(name) && !somebodys && !(kind == "picture" && is_emoji(name)) {
                let words: Vec<&str> = table.keys().map(String::as_str).collect();
                self.unknown(at, kind, name, &words, Weight::Skips);
            }
            if table.get(name).is_some_and(|row| !row["waits"].is_null()) {
                self.not_given.insert(format!("{kind}:{name}"));
            }
        } else if !self.data.limit(&format!("play.{kind}")).is_null() {
            let words = self.data.list(&format!("play.{kind}"));
            if !words.contains(&name) {
                self.unknown(at, kind, name, &words, Weight::Skips);
            }
        } else if name.is_empty() {
            self.say(Weight::Skips, at, format!("Which {kind}? Its name is missing."));
        }
    }

    fn thing(&mut self, at: &str, value: &Value) -> Option<Value> {
        let Some(name) = value.as_str() else {
            self.wrong(at, "the name of a thing", value);
            return self.skip();
        };
        if !self.curly(at, name) {
            self.is_a_thing(at, name, Weight::Skips);
        }
        Some(value.clone())
    }

    fn is_a_thing(&mut self, at: &str, name: &str, weight: Weight) {
        let Some(things) = &self.things else { return };
        let played = name.split_once(':').is_some_and(|(kind, _)| self.data.is_one_of("play", kind) || self.data.is_one_of("app-things", kind));
        if !things.contains(name) && !played {
            let words: Vec<String> = things.iter().cloned().collect();
            let words: Vec<&str> = words.iter().map(String::as_str).collect();
            self.unknown(at, "thing in this moment", name, &words, weight);
        }
    }

    fn count(&mut self, at: &str, value: &Value) -> Option<Value> {
        let Some(boxes) = value.as_object() else {
            self.wrong(at, "boxes and numbers, such as {\"coins\": \"+5\"}", value);
            return self.skip();
        };
        let mut out = Row::new();
        for (name, by) in boxes.iter().filter(|(_, by)| !by.is_null()) {
            let here = join(at, name);
            if !self.boxes.contains(name) {
                let words: Vec<String> = self.boxes.iter().cloned().collect();
                self.unknown(&here, "box of this moment", name, &words.iter().map(String::as_str).collect::<Vec<_>>(), Weight::Skips);
            }
            let good = match by {
                Value::Number(_) => true,
                // "=Juno" puts words into the box.
                Value::String(text) => self.curly(&here, text) || text.starts_with('=') || text.trim().parse::<f64>().is_ok_and(f64::is_finite),
                _ => false,
            };
            if good {
                out.insert(name.clone(), by.clone());
            } else {
                self.wrong(&here, "a number, “+5”, “-1” or “=words”", by);
            }
        }
        Some(Value::Object(out))
    }

    fn set(&mut self, at: &str, value: &Value) -> Option<Value> {
        let Some(settings) = value.as_object() else {
            self.wrong(at, "settings and values, such as {\"loud\": 0.2}", value);
            return self.skip();
        };
        let mut out = Row::new();
        for (name, value) in settings {
            let here = join(at, name);
            let kept = match self.data.row("settings", name) {
                // One value for all, or one for each name.
                Some(rule) if rule["each"] == true && is_for_each(rule, value) => {
                    let each = value.as_object().into_iter().flatten();
                    // Nobody was picked yet: "hide everybody but …" would hide everybody.
                    if each.clone().any(|(who, _)| who.trim().is_empty()) {
                        self.say(Weight::Skips, &here, "Who is it for? The name is missing.".into());
                        continue;
                    }
                    Some(Value::Object(each.filter_map(|(who, value)| Some((who.clone(), self.setting(&join(&here, who), rule, value)?))).collect()))
                }
                Some(rule) => self.setting(&here, rule, value),
                None if value.is_null() => None,
                None => {
                    let words: Vec<&str> = self.data.table("settings").into_iter().flatten().map(|(name, _)| name.as_str()).collect();
                    self.unknown(&here, "setting", name, &words, Weight::Skips);
                    Some(value.clone())
                }
            };
            if let Some(kept) = kept {
                out.insert(name.clone(), kept);
            }
        }
        Some(Value::Object(out))
    }

    /// One value of a setting. A setting may also be a list of words, a spot on the screen, or a motion for what happens.
    fn setting(&mut self, at: &str, rule: &Value, value: &Value) -> Option<Value> {
        match (rule["kind"].as_str(), value) {
            // No place is a place too: it goes where it likes.
            (Some("place"), Value::Null) => Some(Value::Null),
            (_, Value::Null) => None,
            (Some("place"), Value::Array(_)) => self.spot(at, rule, value),
            (Some("motions"), Value::Object(moves)) => {
                let moves = moves.iter().filter(|(_, motion)| !motion.is_null());
                Some(Value::Object(moves.filter_map(|(on, motion)| {
                    let here = join(at, on);
                    self.event(&here, on);
                    Some((on.clone(), self.fit(&here, &json!({"kind": "motion"}), motion, false)?))
                }).collect()))
            }
            (Some("motions"), value) if !value.as_str().is_some_and(|text| self.curly(at, text)) => {
                self.wrong(at, "what happens and a motion, such as {\"finished\": \"jump\"}", value);
                None
            }
            (_, Value::Array(words)) if rule["many"] == true => {
                Some(words.iter().enumerate().filter_map(|(nth, word)| self.fit(&format!("{at} {}", nth + 1), rule, word, false)).collect())
            }
            _ => self.fit(at, rule, value, false),
        }
    }

    /// A new event is a new word, so only what looks like a slip is said.
    fn event(&mut self, at: &str, on: &str) {
        let Some(events) = self.data.table("events").filter(|events| !events.contains_key(on)) else { return };
        let words: Vec<&str> = events.keys().map(String::as_str).collect();
        if let Some(near) = slip(on, &words) {
            self.say(Weight::Note, at, format!("Nothing here says “{on}”. Did you mean “{near}”?"));
        }
    }

    fn pick(&mut self, at: &str, value: &Value, deep: bool) -> Option<Value> {
        let mut out = Vec::new();
        for (at, option) in self.list(Some(value), at, "pick") {
            let Some(option) = option.as_object() else {
                self.wrong(&at, "an option with a “do”", &option);
                continue;
            };
            let mut kept = Row::new();
            if let Some(name) = self.words(option.get("name"), &join(&at, "name"), "name") {
                self.curly(&join(&at, "name"), &name);
                kept.insert("name".into(), json!(name));
            }
            if let Some(chance) = option.get("chance").filter(|v| !v.is_null()).and_then(|chance| self.fit(&join(&at, "chance"), self.data.limit("chance"), chance, false)) {
                kept.insert("chance".into(), chance);
            }
            if let Some(facts) = option.get("if").filter(|v| !v.is_null()) {
                kept.insert("if".into(), if deep { self.facts(&join(&at, "if"), facts, None, false) } else { facts.clone() });
            }
            let steps = if deep { Value::Array(self.steps(option.get("do"), &join(&at, "do"))) } else { option.get("do").cloned().unwrap_or(json!([])) };
            kept.insert("do".into(), steps);
            self.others(&at, option, &["name", "chance", "if", "do"], &mut kept);
            out.push(Value::Object(kept));
        }
        if out.is_empty() {
            self.say(Weight::Skips, at, "There is nothing to pick from.".into());
        }
        Some(Value::Array(out))
    }

    fn with(&mut self, at: &str, value: &Value, step: &Row) -> Option<Value> {
        let Some(with) = value.as_object() else {
            self.wrong(at, "settings, such as {\"size\": 0.1}", value);
            return None;
        };
        // An effect has numbers of its own beside the shared ones.
        let own = step.get("play").and_then(Value::as_str).and_then(|play| play.split_once(':'));
        let own = own.and_then(|(kind, name)| self.data.row_of(kind, name)).map(|row| &row["settings"]);
        let mut out = Row::new();
        for (name, value) in with.iter().filter(|(_, value)| !value.is_null()) {
            let here = join(at, name);
            let shared = self.data.limit(&format!("with.{name}"));
            let rule = own.map(|own| &own[name.as_str()]).filter(|rule| !rule.is_null()).unwrap_or(shared);
            let kept = if rule.is_null() {
                let mut words: Vec<&str> = self.data.table("limits").into_iter().flatten().filter_map(|(id, _)| id.strip_prefix("with.")).collect();
                words.extend(own.and_then(Value::as_object).into_iter().flatten().map(|(name, _)| name.as_str()));
                self.field(&here, name, words.into_iter());
                Some(value.clone())
            } else {
                self.fit(&here, rule, value, step.contains_key("change"))
            };
            if let Some(kept) = kept {
                out.insert(name.clone(), kept);
            }
        }
        Some(Value::Object(out))
    }

    // ---- one value

    /// Fits a value to its rule: a number between two ends, a word of a list, or a word of a table.
    /// `adds`: "+0.05" is a number too.
    fn fit(&mut self, at: &str, rule: &Value, value: &Value, adds: bool) -> Option<Value> {
        if let Value::String(text) = value {
            if self.curly(at, text) {
                return Some(value.clone());
            }
        }
        let kind = rule["kind"].as_str().unwrap_or(if rule["choices"].is_array() { "choice" } else { "number" });
        match kind {
            "number" => self.number(at, rule, value, adds),
            "yes-no" => value.as_bool().map(Value::Bool).or_else(|| {
                self.wrong(at, "true or false", value);
                None
            }),
            "colour" => {
                let good = value.as_str().is_some_and(|c| c.len() == 7 && c.starts_with('#') && c[1..].chars().all(|c| c.is_ascii_hexdigit()));
                if !good {
                    self.wrong(at, "a color, such as “#D9A441”", value);
                }
                good.then(|| value.clone())
            }
            "spot" => self.spot(at, rule, value),
            "part" => self.part(at, rule, value),
            "pair" => match value.as_array().map(Vec::as_slice) {
                Some([right, down]) => {
                    let (least, most) = range(rule);
                    let end = json!({"kind": "number", "least": least, "most": most});
                    let right = self.fit(&format!("{at} right"), &end, right, false)?;
                    Some(json!([right, self.fit(&format!("{at} down"), &end, down, false)?]))
                }
                _ => {
                    self.wrong(at, "[right, down], such as [0.05, 0]", value);
                    None
                }
            },
            "choice" => {
                let words = choices(rule);
                match value.as_str() {
                    Some(word) if words.contains(&word) => {}
                    Some(word) => self.unknown(at, "choice here", word, &words, Weight::Skips),
                    None => {
                        self.wrong(at, &format!("one of {}", listed(&words)), value);
                        return None;
                    }
                }
                Some(value.clone())
            }
            table => {
                let Some(word) = value.as_str() else {
                    self.wrong(at, &format!("the name of {}", a(table)), value);
                    return None;
                };
                self.known(at, table, word);
                Some(value.clone())
            }
        }
    }

    fn number(&mut self, at: &str, rule: &Value, value: &Value, adds: bool) -> Option<Value> {
        let text = value.as_str().map(str::trim);
        let Some(number) = value.as_f64().or_else(|| text?.parse().ok()).filter(|number: &f64| number.is_finite()) else {
            self.wrong(at, "a number", value);
            return None;
        };
        if adds && text.is_some_and(|text| text.starts_with(['+', '-'])) {
            return Some(value.clone());
        }
        let (least, most) = range(rule);
        let mut fitted = number.clamp(least, most.max(least));
        if fitted != number {
            let than = if number > most { "more" } else { "less" };
            self.say(Weight::Note, at, format!("{} is {than} than {}, so it is {}.", in_words(&json!(number)), in_words(&json!(fitted)), in_words(&json!(fitted))));
        }
        if rule["whole"] == true {
            fitted = fitted.round();
        }
        Some(as_number(fitted))
    }

    /// `[from, to]`: a part of a file. `to` null is its end.
    fn part(&mut self, at: &str, rule: &Value, value: &Value) -> Option<Value> {
        if let Some([from, to]) = value.as_array().map(Vec::as_slice) {
            let from = self.number(&format!("{at} from"), rule, from, false)?;
            if to.is_null() {
                return Some(json!([from, null]));
            }
            let to = self.number(&format!("{at} to"), rule, to, false)?;
            if to.as_f64() > from.as_f64() {
                return Some(json!([from, to]));
            }
        }
        self.wrong(at, "[from, to] in milliseconds, with to after from or null, such as [8000, 21000]", value);
        None
    }

    /// A place inside a place: a word, a thing, or `[across, down]`.
    fn spot(&mut self, at: &str, rule: &Value, value: &Value) -> Option<Value> {
        match value {
            Value::String(word) => {
                if !choices(rule).contains(&word.as_str()) {
                    self.is_a_thing(at, word, Weight::Skips);
                }
                Some(value.clone())
            }
            Value::Array(ends) if ends.len() == 2 => {
                let share = json!({"kind": "number", "least": 0, "most": 1});
                let across = self.fit(&format!("{at} across"), &share, &ends[0], false)?;
                let down = self.fit(&format!("{at} down"), &share, &ends[1], false)?;
                Some(json!([across, down]))
            }
            _ => {
                self.wrong(at, "a word, a thing, or [across, down] from 0 to 1", value);
                None
            }
        }
    }

    fn words(&mut self, value: Option<&Value>, at: &str, limit: &str) -> Option<String> {
        let value = value.filter(|value| !value.is_null())?;
        let words = match value {
            Value::String(words) => words.clone(),
            Value::Number(_) => in_words(value),
            _ => {
                self.wrong(at, "words", value);
                return None;
            }
        };
        let most = self.data.most(limit) as usize;
        let long = words.chars().count();
        if long <= most {
            return Some(words);
        }
        self.say(Weight::Note, at, format!("{long} letters are more than {most}, so the end is cut off."));
        Some(words.chars().take(most).collect())
    }

    fn id(&mut self, id: &Value) -> Option<String> {
        let Some(id) = id.as_str() else {
            self.wrong("id", "a word", id);
            return None;
        };
        let good = as_id(id, self.data.most("id") as usize);
        if good != id {
            self.say(Weight::Note, "id", format!("An id has only a to z, 0 to 9 and hyphens, so “{}” is “{good}”.", short(id)));
        }
        Some(good)
    }

    fn picture(&mut self, at: &str, value: &Value) -> Option<Value> {
        let Some(text) = value.as_str() else {
            self.wrong(at, "a picture, such as “picture:gold-coin”", value);
            return None;
        };
        if !self.curly(at, text) {
            match text.split_once(':') {
                Some(("symbol", name)) if !name.is_empty() => {}
                Some(("picture", name)) => {
                    let before = self.problems.len();
                    self.known(at, "picture", name);
                    // A picture that is missing on the button keeps no step from playing.
                    self.problems[before..].iter_mut().for_each(|problem| problem.weight = Weight::Note);
                }
                _ => self.say(Weight::Note, at, format!("“{}” is not a picture. Write “picture:” or “symbol:” and a name.", short(text))),
            }
        }
        Some(value.clone())
    }

    // ---- triggers

    /// `at` is "when" for what starts the moment. Everything else is heard while it plays.
    fn triggers(&mut self, list: Option<&Value>, at: &str, limit: &str) -> Vec<Value> {
        let starts = at == "when";
        let mut out = Vec::new();
        for (at, trigger) in self.list(list, at, limit) {
            let Some(trigger) = trigger.as_object() else {
                self.wrong(&at, "a row with “on”, such as {\"on\": \"sale\"}", &trigger);
                continue;
            };
            let Some(on) = self.words(trigger.get("on"), &join(&at, "on"), "on").filter(|on| !on.is_empty()) else {
                self.say(Weight::Note, &at, "This never happens. It needs an “on”, such as “sale”.".into());
                continue;
            };
            self.event(&join(&at, "on"), &on);
            let event = self.data.row("events", &on).unwrap_or(&Value::Null);
            if starts && event["inside"] == true && event["starts"] != true {
                let instead = event["instead"].as_str().map_or_else(String::new, |instead| format!(" {instead}"));
                self.say(Weight::Note, &join(&at, "on"), format!("“{on}” only happens to a moment that plays already, so it never starts one. Put it in “while” or “ends”.{instead}"));
            }
            let mut kept = Row::new();
            kept.insert("on".into(), json!(on));
            if let Some(facts) = trigger.get("if").filter(|v| !v.is_null()) {
                kept.insert("if".into(), self.facts(&join(&at, "if"), facts, Some(&on), starts));
            }
            for (name, such) in event["asks"].as_object().into_iter().flatten().filter(|_| starts) {
                if kept.get("if").and_then(|facts| facts.get(name)).is_none() {
                    self.say(Weight::Note, &at, format!("“{on}” never comes by itself without its {name}, such as {{\"{name}\": {such}}} in “if”."));
                }
            }
            // What it asks for when it says nothing about it, such as how long nobody has to be there.
            for (name, usual) in event["usual"].as_object().into_iter().flatten() {
                let facts = kept.entry("if").or_insert_with(|| {
                    self.filled_in += 8;
                    json!({})
                });
                if let Some(facts) = facts.as_object_mut() {
                    let said = facts.remove(name);
                    self.settle(facts, name, said, usual.clone());
                }
            }
            if let Some(nth) = trigger.get("nth").filter(|v| !v.is_null()).and_then(|nth| self.fit(&join(&at, "nth"), self.data.limit("nth"), nth, false)) {
                kept.insert("nth".into(), nth);
            }
            self.others(&at, trigger, &["on", "if", "nth"], &mut kept);
            out.push(Value::Object(kept));
        }
        out
    }

    /// The facts of an `if`. `on`: the event they are about, when there is only one. `starts`: nothing plays yet, so there
    /// are no boxes and nothing the app counts.
    fn facts(&mut self, at: &str, facts: &Value, on: Option<&str>, starts: bool) -> Value {
        let Some(facts) = facts.as_object() else {
            self.wrong(at, "facts, such as {\"amount\": [100, null]}", facts);
            return facts.clone();
        };
        if facts.len() as f64 > self.data.most("if") {
            self.say(Weight::Note, at, format!("Only {} facts fit in one if.", self.data.most("if")));
        }
        let brings = on.and_then(|on| self.data.row("events", on)).and_then(|event| event["facts"].as_object());
        let mut out = Row::new();
        for (name, want) in facts.iter().take(self.data.most("if") as usize) {
            let here = join(at, name);
            let while_it_plays = self.boxes.contains(name) || ALWAYS_FACTS.contains(&name.as_str()) || self.data.row("facts", name).is_some();
            let at_the_start = ANY_EVENT_FACTS.contains(&name.as_str()) || (name == "many" && self.gathers);
            let known = match (on, brings) {
                (Some(_), None) => true,
                (Some(_), Some(brings)) => brings.contains_key(name) || if starts { at_the_start } else { while_it_plays },
                (None, _) => self.names.as_ref().is_none_or(|names| names.contains(name)),
            };
            if !known && starts && name == "many" {
                self.say(Weight::Note, &here, "How many come at once is only counted when they are gathered: write “gather”: 2000 in “how”.".into());
            } else if !known && starts && while_it_plays {
                self.say(Weight::Note, &here, format!("“{}” is only known while the moment plays, so this never starts it.", short(name)));
            } else if !known {
                let mut words: Vec<String> = brings.into_iter().flatten().map(|(name, _)| name.clone()).chain(self.boxes.iter().cloned()).collect();
                words.extend(self.names.iter().flatten().cloned());
                let hint = did_you_mean(name, &words.iter().map(String::as_str).collect::<Vec<_>>());
                self.say(Weight::Note, &here, format!("Nobody says “{}” here, so this never fits.{hint}", short(name)));
            }
            if matches!(name.as_str(), "thing" | "with") {
                let several = want.as_array().cloned().unwrap_or_else(|| vec![want.clone()]);
                for thing in several.iter().filter_map(Value::as_str) {
                    if !self.curly(&here, thing) {
                        self.is_a_thing(&here, thing, Weight::Note);
                    }
                }
            }
            if let [Value::Number(from), Value::Number(to)] = want.as_array().map(Vec::as_slice).unwrap_or_default() {
                // The night goes from 22 to 6.
                if from.as_f64() > to.as_f64() && name != "hour" {
                    self.say(Weight::Note, &here, format!("From {from} to {to} is empty. The smaller number comes first."));
                }
            }
            if want.is_object() {
                self.wrong(&here, "one value, two numbers or a list of words", want);
            }
            let rule = brings.and_then(|brings| brings.get(name)).or_else(|| self.data.row("facts", name).filter(|_| !self.boxes.contains(name)));
            out.insert(name.clone(), self.as_kept(&here, rule.and_then(|rule| rule["kind"].as_str()).unwrap_or_default(), want));
        }
        Value::Object(out)
    }

    /// A time, a day or a date is kept in one way, however somebody wrote it.
    fn as_kept(&mut self, at: &str, kind: &str, want: &Value) -> Value {
        let Some((_, such)) = times::KINDS.iter().find(|(known, _)| *known == kind) else { return want.clone() };
        let (kept, unread) = times::kept(kind, want);
        for words in unread {
            self.say(Weight::Note, at, format!("“{}” is no {kind}, so this never fits. Write it like “{such}”.", short(&words)));
        }
        kept
    }

    // ---- the rest of a row

    fn people(&mut self, value: &Value) -> Value {
        let (least, most) = self.data.range("people");
        let ends: Vec<f64> = value.as_array().into_iter().flatten().filter_map(Value::as_f64).collect();
        let [from, to] = ends.as_slice() else {
            self.wrong("people", "the fewest and the most, such as [2, 4]", value);
            return self.data.start("people").clone();
        };
        let fewest = from.clamp(least, most).round();
        let fitted = json!([as_number(fewest), as_number(to.clamp(least, most).round().max(fewest))]);
        if fitted != *value {
            self.say(Weight::Note, "people", format!("People go from {least} to {most}, the fewest first, so it is {fitted}."));
        }
        fitted
    }

    fn boxes_of(&mut self, value: Option<&Value>) -> Row {
        let mut out = Row::new();
        for (name, given) in self.named(value, "count", "count") {
            let at = format!("count, {name}");
            let Some(given) = given.as_object() else {
                self.wrong(&at, "a box, such as {\"start\": 0}", &given);
                out.insert(name, json!({"start": 0}));
                continue;
            };
            let top = json!({"kind": "number", "least": 0, "most": self.data.most("box")});
            let mut kept = Row::new();
            let words = given.get("start").filter(|start| start.as_str().is_some_and(|start| start.starts_with('=')));
            if let Some(words) = words {
                kept.insert("start".into(), words.clone());
            }
            let number = if words.is_some() { "" } else { "start" };
            for (field, rule) in [(number, &top), ("most", &top), ("each", &json!({"kind": "yes-no"})), ("keep", &json!({"kind": "yes-no"}))] {
                if let Some(value) = given.get(field).filter(|v| !v.is_null()).and_then(|value| self.fit(&join(&at, field), rule, value, false)) {
                    kept.insert(field.into(), value);
                }
            }
            self.others(&at, given, &["start", "most", "each", "keep"], &mut kept);
            out.insert(name, Value::Object(kept));
        }
        out
    }

    fn blanks(&mut self, value: Option<&Value>) -> Row {
        let mut out = Row::new();
        for (name, given) in self.named(value, "blanks", "blanks") {
            let at = format!("blanks, {name}");
            let Some(given) = given.as_object() else {
                self.wrong(&at, "a blank with “label” and “kind”", &given);
                continue;
            };
            let kinds = self.data.list("blank");
            let kind = given.get("kind").and_then(Value::as_str).unwrap_or("words");
            if !kinds.contains(&kind) {
                self.unknown(&join(&at, "kind"), "kind of blank", kind, &kinds, Weight::Note);
            }
            let mut kept = Row::new();
            let label = self.words(given.get("label"), &join(&at, "label"), "words").unwrap_or_else(|| name.clone());
            kept.insert("label".into(), json!(label));
            kept.insert("kind".into(), json!(kind));
            let words: Vec<Value> = self.list(given.get("choices"), &join(&at, "choices"), "choices").into_iter().map(|(_, word)| word).filter(Value::is_string).collect();
            if kind == "choice" && words.is_empty() {
                self.say(Weight::Note, &at, "A choice needs “choices”, a list of words.".into());
            }
            if !words.is_empty() {
                kept.insert("choices".into(), Value::Array(words.clone()));
            }
            if let Some(start) = given.get("start").filter(|v| !v.is_null()) {
                let before = self.problems.len();
                let start = match kind {
                    "number" | "colour" => self.fit(&join(&at, "start"), &json!({"kind": kind, "least": -1e9, "most": 1e9}), start, false),
                    "choice" => self.fit(&join(&at, "start"), &json!({"kind": "choice", "value": words}), start, false),
                    "time" | "date" => Some(self.as_kept(&join(&at, "start"), kind, start)),
                    kind if self.data.is_one_of("play", kind) => self.play(&join(&at, "start"), start),
                    _ => self.words(Some(start), &join(&at, "start"), "text").map(Value::String),
                };
                self.problems[before..].iter_mut().for_each(|problem| problem.weight = Weight::Note);
                if let Some(start) = start {
                    kept.insert("start".into(), start);
                }
            }
            self.others(&at, given, &["label", "kind", "choices", "start"], &mut kept);
            out.insert(name, Value::Object(kept));
        }
        out
    }

    fn how(&mut self, value: Option<&Value>) -> Value {
        let empty = Row::new();
        let given = match value.filter(|v| !v.is_null()) {
            None => &empty,
            Some(Value::Object(how)) => how,
            Some(other) => {
                self.wrong("how", "settings, such as {\"loud\": 0.5}", other);
                &empty
            }
        };
        let names: Vec<&str> = self.data.table("limits").into_iter().flatten().filter_map(|(id, _)| id.strip_prefix("how.")).collect();
        let mut out = Row::new();
        for name in &names {
            let (at, limit) = (join("how", name), format!("how.{name}"));
            let rule = self.data.limit(&limit);
            let value = given.get(*name).filter(|v| !v.is_null()).and_then(|value| if rule["kind"] == "often" { self.often(&at, rule, value) } else { self.fit(&at, rule, value, false) });
            self.settle(&mut out, name, value, rule["start"].clone());
        }
        self.others("how", given, &names, &mut out);
        Value::Object(out)
    }

    fn often(&mut self, at: &str, rule: &Value, value: &Value) -> Option<Value> {
        let Some(given) = value.as_object() else {
            self.wrong(at, "{\"times\": 3, \"per\": \"day\"}", value);
            return None;
        };
        let start = &rule["start"];
        let ends = &rule["value"]["times"];
        let times = given.get("times").and_then(|times| self.fit(&join(at, "times"), &json!({"kind": "number", "whole": true, "value": ends}), times, false));
        let per = given.get("per").and_then(|per| self.fit(&join(at, "per"), &json!({"kind": "choice", "value": rule["value"]["per"]}), per, false));
        let mut out = Row::new();
        out.insert("times".into(), times.unwrap_or_else(|| start["times"].clone()));
        out.insert("per".into(), per.unwrap_or_else(|| start["per"].clone()));
        self.others(at, given, &["times", "per"], &mut out);
        Some(Value::Object(out))
    }

    fn from(&mut self, value: Option<&Value>) -> Option<Value> {
        let value = value.filter(|v| !v.is_null())?;
        let Some(given) = value.as_object() else {
            self.wrong("from", "who made it, such as {\"by\": \"Juno\"}", value);
            return None;
        };
        let mut out = Row::new();
        for name in ["by", "licence"] {
            if let Some(words) = self.words(given.get(name), &join("from", name), "words") {
                out.insert(name.into(), json!(words));
            }
        }
        let based_on: Vec<Value> = self.list(given.get("based_on"), "from, based_on", "based-on").into_iter().map(|(_, name)| name).filter(Value::is_string).collect();
        if !based_on.is_empty() {
            out.insert("based_on".into(), Value::Array(based_on));
        }
        self.others("from", given, &["by", "licence", "based_on"], &mut out);
        Some(Value::Object(out))
    }

    /// Moments that play in each other: no circles, and not too deep.
    fn circles(&mut self, row: &Row) {
        let id = row.get("id").and_then(Value::as_str).unwrap_or_default().to_string();
        let deepest = self.data.most("nest") as usize;
        let (mut seen, mut open) = (BTreeSet::new(), vec![(moments_in(row), vec![id])]);
        while let Some((inside, path)) = open.pop() {
            for name in inside {
                if path.contains(&name) {
                    self.say(Weight::Note, "do", format!("“{name}” would play itself again and again ({}). It stops after {deepest}.", path.join(" → ")));
                } else if path.len() >= deepest {
                    self.say(Weight::Note, "do", format!("“{name}” sits too deep ({}). Moments play {deepest} deep.", path.join(" → ")));
                } else if seen.insert((name.clone(), path.len())) {
                    if let Some(next) = self.data.row("moments", &name).and_then(Value::as_object) {
                        let mut path = path.clone();
                        path.push(name);
                        open.push((moments_in(next), path));
                    }
                }
            }
        }
    }

    // ---- lists, fields and names

    fn list(&mut self, value: Option<&Value>, at: &str, limit: &str) -> Vec<(String, Value)> {
        let Some(value) = value.filter(|v| !v.is_null()) else { return Vec::new() };
        let Some(list) = value.as_array() else {
            self.wrong(at, "a list in square brackets", value);
            return Vec::new();
        };
        let most = self.data.most(limit) as usize;
        if list.len() > most {
            self.say(Weight::Note, at, format!("{} are more than {most}. Only the first {most} count.", list.len()));
        }
        list.iter().take(most).enumerate().map(|(at_, one)| (format!("{at} {}", at_ + 1), one.clone())).collect()
    }

    fn named(&mut self, value: Option<&Value>, at: &str, limit: &str) -> Vec<(String, Value)> {
        let Some(value) = value.filter(|v| !v.is_null()) else { return Vec::new() };
        let Some(rows) = value.as_object() else {
            self.wrong(at, "names and rows in curly brackets", value);
            return Vec::new();
        };
        let most = self.data.most(limit) as usize;
        if rows.len() > most {
            self.say(Weight::Note, at, format!("{} are more than {most}. Only the first {most} count.", rows.len()));
        }
        rows.iter().take(most).map(|(name, row)| (name.clone(), row.clone())).collect()
    }

    /// Fields nobody knows are kept and named.
    fn others(&mut self, at: &str, given: &Row, known: &[&str], out: &mut Row) {
        for (name, value) in given.iter().filter(|(name, _)| !known.contains(&name.as_str())) {
            self.field(&join(at, name), name, known.iter().copied());
            out.insert(name.clone(), value.clone());
        }
    }

    fn field<'w>(&mut self, at: &str, name: &str, known: impl Iterator<Item = &'w str>) {
        let hint = did_you_mean(name, &known.collect::<Vec<_>>());
        self.say(Weight::Note, at, format!("Nobody knows the field “{}”, so it does nothing.{hint}", short(name)));
    }

    fn unknown(&mut self, at: &str, kind: &str, word: &str, known: &[&str], weight: Weight) {
        let hint = match did_you_mean(word, known) {
            // A short list says it best.
            hint if hint.is_empty() && (1..=FEW).contains(&known.len()) => format!(" It can be {}.", listed(known)),
            hint => hint,
        };
        self.say(weight, at, format!("“{}” is not {}.{hint}", short(word), a(kind)));
    }

    /// For words anybody may invent: only what looks like a slip is said.
    fn near(&mut self, at: &str, word: &str, limit: &str) {
        let words = self.data.list(limit);
        if !words.contains(&word) {
            if let Some(near) = slip(word, &words) {
                self.say(Weight::Note, at, format!("“{word}” is taken as the name of a group. Did you mean “{near}”?"));
            }
        }
    }

    fn wrong(&mut self, at: &str, wanted: &str, value: &Value) {
        self.say(Weight::Note, at, format!("This should be {wanted}, not {}.", kind_of(value)));
    }

    /// What was just said keeps the step from playing.
    fn skip(&mut self) -> Option<Value> {
        self.problems.last_mut()?.weight = Weight::Skips;
        None
    }

    /// Says which names in curly brackets nobody knows here. True when there are any names at all.
    fn curly(&mut self, at: &str, text: &str) -> bool {
        let names = names_in(text);
        if let Some(known) = self.names.clone() {
            for name in names.iter().filter(|name| !known.contains(**name)) {
                let hint = did_you_mean(name, &known.iter().map(String::as_str).collect::<Vec<_>>());
                self.say(Weight::Note, at, format!("Nobody knows “{{{}}}” here, so it becomes nothing.{hint}", short(name)));
            }
        }
        !names.is_empty()
    }

    /// Every name a row can count on: its blanks and boxes, what the app keeps, and what its events bring.
    fn names_from_row(&self, row: &Row) -> Option<BTreeSet<String>> {
        let mut names: BTreeSet<String> = ALWAYS_FACTS.iter().map(|name| name.to_string()).collect();
        for field in ["blanks", "count"] {
            names.extend(row.get(field).and_then(Value::as_object).into_iter().flatten().map(|(name, _)| name.clone()));
        }
        names.extend(self.data.table("facts").into_iter().flatten().map(|(name, _)| name.clone()));
        let when = row.get("when").and_then(Value::as_array).cloned().unwrap_or_default();
        self.names_with(&Some(names), &when)
    }

    fn names_with(&self, names: &Option<BTreeSet<String>>, triggers: &[Value]) -> Option<BTreeSet<String>> {
        let mut names = names.clone()?;
        for on in triggers.iter().filter_map(|trigger| trigger["on"].as_str()) {
            // A word that is new here may bring any fact.
            let event = self.data.row("events", on)?;
            names.extend(event["facts"].as_object().into_iter().flatten().map(|(name, _)| name.clone()));
        }
        Some(names)
    }

    fn things_of(&self, row: &Row) -> BTreeSet<String> {
        let mut things: BTreeSet<String> = ALWAYS_THINGS.iter().map(|name| name.to_string()).collect();
        things.extend(self.data.list("app-things").iter().map(|name| name.to_string()));
        every_step(row, &mut |step| {
            things.insert(thing_of(step));
        });
        things
    }
}

/// What a step's thing is called when others speak of it.
pub fn thing_of(step: &Row) -> String {
    let named = |field: &str| step.get(field).and_then(Value::as_str).filter(|name| !name.is_empty());
    named("as").or(named("play")).unwrap_or("words").to_string()
}

/// Every step of a row, in all its lists.
pub fn every_step<'r>(row: &'r Row, see: &mut dyn FnMut(&'r Row)) {
    fn steps<'r>(list: Option<&'r Value>, see: &mut dyn FnMut(&'r Row)) {
        for step in list.and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_object) {
            see(step);
            for option in step.get("pick").and_then(Value::as_array).into_iter().flatten() {
                steps(option.get("do"), see);
            }
        }
    }
    steps(row.get("do"), see);
    for listens in row.get("while").and_then(Value::as_array).into_iter().flatten() {
        steps(listens.get("do"), see);
    }
    steps(row.get("goodbye"), see);
}

/// The ids of the moments a row plays itself, also as the start of a blank.
pub fn moments_in(row: &Row) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    every_step(row, &mut |step| names.extend(step.get("play").and_then(moment_named)));
    names.extend(row.get("blanks").and_then(Value::as_object).into_iter().flatten().filter_map(|(_, blank)| moment_named(&blank["start"])));
    names
}

/// `moment:wheel` means the wheel.
pub fn moment_named(value: &Value) -> Option<String> {
    value.as_str()?.strip_prefix("moment:").map(str::to_string)
}

pub fn first_picture(row: &Row) -> Value {
    let mut first = Value::Null;
    every_step(row, &mut |step| {
        let play = step.get("play").and_then(Value::as_str).unwrap_or_default();
        let blank = names_in(play).first().map(|name| &row.get("blanks").unwrap_or(&Value::Null)[*name]["start"]);
        let picture = blank.and_then(Value::as_str).unwrap_or(play);
        if first.is_null() && picture.starts_with("picture:") && names_in(picture).is_empty() {
            first = json!(picture);
        }
    });
    first
}

/// The first blank that this part of a moment names and that nothing stands in: its `do` can't show what it is about before
/// that is known, and its `when` can't come.
pub fn empty_blank<'a>(row: &'a Value, part: &str) -> Option<&'a str> {
    let story = row[part].to_string();
    let empty = |blank: &Value| blank["start"].as_str().map_or(blank["start"].is_null(), str::is_empty);
    let blanks = row["blanks"].as_object().into_iter().flatten().filter(|(_, blank)| empty(blank));
    blanks.filter_map(|(name, _)| Some((story.find(&format!("{{{name}}}"))?, name.as_str()))).min().map(|(_, name)| name)
}

/// The names in curly brackets.
pub fn names_in(text: &str) -> Vec<&str> {
    let (mut names, mut rest) = (Vec::new(), text);
    while let Some((_, after)) = rest.split_once('{') {
        let Some((name, after)) = after.split_once('}') else { break };
        names.push(name.trim());
        rest = after;
    }
    names
}

/// A picture that is an emoji needs no row. It has something no keyboard writes and no letters, but for two that are emoji.
pub fn is_emoji(name: &str) -> bool {
    let letter = |c: char| c.is_alphabetic() && c < '\u{1F000}' && !matches!(c, 'ℹ' | 'Ⓜ');
    !name.is_ascii() && name.chars().count() <= 24 && !name.chars().any(letter)
}

pub fn as_number(number: f64) -> Value {
    if number.fract() == 0.0 && number.abs() < 1e15 { json!(number as i64) } else { json!(number) }
}

pub fn as_id(words: &str, most: usize) -> String {
    let plain: String = words.chars().map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { ' ' }).collect();
    let id: String = plain.split_whitespace().collect::<Vec<_>>().join("-").chars().take(most).collect();
    let id = id.trim_end_matches('-');
    if id.is_empty() { "moment".into() } else { id.into() }
}

fn first_words(words: &str, most: usize) -> String {
    let mut out = String::new();
    for word in fill_text(words, &|_, _| None).split_whitespace().take(4) {
        if out.chars().count() + word.chars().count() < most {
            out = format!("{out} {word}");
        }
    }
    let out = out.trim_matches(|c: char| !c.is_alphanumeric());
    if out.is_empty() { "Moment".into() } else { out.into() }
}

fn levels<'v>(values: impl Iterator<Item = &'v Value>, level: usize) -> usize {
    values.map(|value| match value {
        // Deeper than any limit: no need to know how deep.
        _ if level > 200 => level,
        Value::Array(list) => levels(list.iter(), level + 1),
        Value::Object(row) => levels(row.values(), level + 1),
        _ => level,
    }).max().unwrap_or(level)
}

fn join(at: &str, field: &str) -> String {
    let field = short(field);
    if at.is_empty() { field } else if at.ends_with("with") || at == "how" { format!("{at}.{field}") } else { format!("{at}, {field}") }
}

fn short(words: &str) -> String {
    if words.chars().count() <= 40 { words.into() } else { format!("{}…", words.chars().take(39).collect::<String>()) }
}

fn kind_of(value: &Value) -> String {
    match value {
        Value::Null => "nothing".into(),
        Value::Array(_) => "a list".into(),
        Value::Object(_) => "a row in curly brackets".into(),
        Value::Bool(yes) => yes.to_string(),
        Value::Number(_) => in_words(value),
        Value::String(words) => format!("“{}”", short(words)),
    }
}

/// `{"Juno": …}` is one value for each. A motion for what happens looks alike, but there every value is a word.
pub(crate) fn is_for_each(rule: &Value, value: &Value) -> bool {
    value.as_object().is_some_and(|each| rule["kind"] != "motions" || (!each.is_empty() && each.values().all(Value::is_object)))
}

fn a(word: &str) -> String {
    format!("{} {word}", if word.starts_with(['a', 'e', 'i', 'o', 'u']) { "an" } else { "a" })
}

fn listed(words: &[&str]) -> String {
    words.iter().map(|word| format!("“{word}”")).collect::<Vec<_>>().join(", ")
}

fn did_you_mean(word: &str, known: &[&str]) -> String {
    let near = slip(word, known).or_else(|| known.iter().find(|known| word.len() > 2 && known.split(['-', ':']).any(|part| part == word)).copied());
    near.map(|near| format!(" Did you mean “{near}”?")).unwrap_or_default()
}

/// The known word a slip of the pen away, if there is one.
fn slip<'w>(word: &str, known: &[&'w str]) -> Option<&'w str> {
    let word: Vec<char> = word.to_lowercase().chars().take(40).collect();
    let far = (word.len() / 3).clamp(1, 3);
    known.iter().map(|known| (steps_between(&word, &known.chars().collect::<Vec<_>>()), *known)).filter(|(steps, _)| *steps <= far && word.len() > 1).min_by_key(|(steps, _)| *steps).map(|(_, known)| known)
}

/// How many letters to change, add, drop or swap.
fn steps_between(one: &[char], other: &[char]) -> usize {
    if one.len().abs_diff(other.len()) > 3 {
        return usize::MAX;
    }
    let mut rows = vec![(0..=other.len()).collect::<Vec<usize>>()];
    for i in 1..=one.len() {
        let mut row = vec![i];
        for j in 1..=other.len() {
            let same = usize::from(one[i - 1] != other[j - 1]);
            let mut best = (rows[i - 1][j] + 1).min(row[j - 1] + 1).min(rows[i - 1][j - 1] + same);
            if i > 1 && j > 1 && one[i - 1] == other[j - 2] && one[i - 2] == other[j - 1] {
                best = best.min(rows[i - 2][j - 2] + 1);
            }
            row.push(best);
        }
        rows.push(row);
    }
    rows[one.len()][other.len()]
}
