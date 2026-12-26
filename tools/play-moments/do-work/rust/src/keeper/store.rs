//! What a person has of their own: rows, switches, filled-in blanks, kept numbers and what stays over a restart. What ships
//! is never copied in here, so an update can't take anything away. Where it is written is the app's: a database, a file.

use std::collections::BTreeMap;

use serde_json::{json, Map, Value};

/// How many earlier versions of one moment are kept, to step back.
pub const STEPS_BACK: usize = 50;

pub type Kept<T> = Result<T, String>;

/// What a person has about one moment. A ready-made one only has a switch, blanks or a group here.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Mine {
    /// Their own row. None: the ready-made one with this id.
    pub row: Option<Value>,
    pub on: Option<bool>,
    pub blanks: Map<String, Value>,
    /// The name of the group they put it in. None: where it came.
    pub group: Option<String>,
    /// When they put a heart on it. 0: they took it off. None: as it came.
    pub loved: Option<i64>,
    /// The lasting key of the AI that made it. Empty: the person.
    pub maker: String,
    pub forgotten: bool,
}

impl Mine {
    pub fn to_value(&self) -> Value {
        json!({ "row": self.row, "on": self.on, "blanks": self.blanks, "group": self.group, "loved": self.loved, "maker": self.maker, "forgotten": self.forgotten })
    }

    pub fn read(held: &Value) -> Option<Mine> {
        held.is_object().then(|| Mine {
            row: held.get("row").filter(|row| row.is_object()).cloned(),
            on: held["on"].as_bool(),
            blanks: held["blanks"].as_object().cloned().unwrap_or_default(),
            group: held["group"].as_str().map(str::to_string),
            loved: held["loved"].as_i64(),
            maker: held["maker"].as_str().unwrap_or_default().to_string(),
            forgotten: held["forgotten"] == true,
        })
    }
}

/// Where it is written. Every change is one call, so the app can write it as one.
pub trait Store: Send {
    fn mine(&self) -> BTreeMap<String, Mine>;
    /// Writes what the person has now. How it was before can be brought back with `step_back`.
    fn keep_mine(&mut self, id: &str, before: Option<&Mine>, now: &Mine) -> Kept<()>;
    /// How it was before the last change. The outer None: there was no change. The inner one: it wasn't there yet.
    fn step_back(&mut self, id: &str) -> Kept<Option<Option<Mine>>>;
    /// The kept numbers of a row, as a run takes them: one number, or one for each person.
    fn boxes(&self, row: &str) -> Map<String, Value>;
    /// `who` is empty when one number is for all.
    fn keep_box(&mut self, row: &str, name: &str, who: &str, number: f64) -> Kept<()>;
    fn staying(&self) -> Vec<(String, Value)>;
    /// None: it is over.
    fn stays(&mut self, run_key: &str, held: Option<&Value>) -> Kept<()>;
    fn kept(&self, name: &str) -> Value;
    fn keep(&mut self, name: &str, held: &Value) -> Kept<()>;
    /// Why nothing is kept, in words for the person.
    fn problem(&self) -> Option<String> {
        None
    }
}

const SHAPE: u64 = 1;

/// All of it as one value, for an app that writes one file. `take_changed` says when.
#[derive(Default)]
pub struct Held {
    mine: BTreeMap<String, Mine>,
    before: BTreeMap<String, Vec<Option<Mine>>>,
    boxes: BTreeMap<String, Map<String, Value>>,
    staying: BTreeMap<String, Value>,
    kept: Map<String, Value>,
    changed: bool,
    problem: Option<String>,
}

impl Held {
    /// From what `to_value` gave. Something else is never written over: it says so, and nothing is kept.
    pub fn read(held: &Value) -> Held {
        if held.is_null() {
            return Held::default();
        }
        if held["shape"].as_u64() != Some(SHAPE) || !held["mine"].is_object() {
            let problem = if held["shape"].as_u64() > Some(SHAPE) {
                "Your moments were saved by a newer version. Update the app to see them. Until then, nothing new is kept."
            } else {
                "Your moments could not be read. They were left as they are, and nothing new is kept."
            };
            return Held { problem: Some(problem.into()), ..Held::default() };
        }
        let table = |name: &str| held[name].as_object().cloned().unwrap_or_default();
        let versions = |list: &Value| list.as_array().into_iter().flatten().map(Mine::read).collect();
        Held {
            mine: table("mine").iter().filter_map(|(id, mine)| Some((id.clone(), Mine::read(mine)?))).collect(),
            before: table("before").iter().map(|(id, list)| (id.clone(), versions(list))).collect(),
            boxes: table("boxes").into_iter().filter_map(|(row, boxes)| Some((row, boxes.as_object()?.clone()))).collect(),
            staying: table("staying").into_iter().collect(),
            kept: table("kept"),
            changed: false,
            problem: None,
        }
    }

    pub fn to_value(&self) -> Value {
        let mine: Map<String, Value> = self.mine.iter().map(|(id, mine)| (id.clone(), mine.to_value())).collect();
        let before: Map<String, Value> = self.before.iter().map(|(id, list)| (id.clone(), list.iter().map(|one| one.as_ref().map_or(Value::Null, Mine::to_value)).collect())).collect();
        json!({ "shape": SHAPE, "mine": mine, "before": before, "boxes": self.boxes, "staying": self.staying, "kept": self.kept })
    }

    /// Whether there is something to write since the last time this was asked. Never when what was there couldn't be read.
    pub fn take_changed(&mut self) -> bool {
        std::mem::take(&mut self.changed) && self.problem.is_none()
    }

    fn wrote(&mut self) -> Kept<()> {
        self.changed = true;
        Ok(())
    }
}

impl Store for Held {
    fn mine(&self) -> BTreeMap<String, Mine> {
        self.mine.clone()
    }

    fn keep_mine(&mut self, id: &str, before: Option<&Mine>, now: &Mine) -> Kept<()> {
        let versions = self.before.entry(id.to_string()).or_default();
        versions.push(before.cloned());
        versions.drain(..versions.len().saturating_sub(STEPS_BACK));
        self.mine.insert(id.to_string(), now.clone());
        self.wrote()
    }

    fn step_back(&mut self, id: &str) -> Kept<Option<Option<Mine>>> {
        let Some(last) = self.before.get_mut(id).and_then(Vec::pop) else { return Ok(None) };
        match &last {
            Some(mine) => _ = self.mine.insert(id.to_string(), mine.clone()),
            None => _ = self.mine.remove(id),
        }
        self.wrote()?;
        Ok(Some(last))
    }

    fn boxes(&self, row: &str) -> Map<String, Value> {
        self.boxes.get(row).cloned().unwrap_or_default()
    }

    fn keep_box(&mut self, row: &str, name: &str, who: &str, number: f64) -> Kept<()> {
        let boxes = self.boxes.entry(row.to_string()).or_default();
        if who.is_empty() {
            boxes.insert(name.to_string(), whole(number));
        } else {
            let people = boxes.entry(name.to_string()).or_insert_with(|| json!({}));
            if !people.is_object() {
                *people = json!({});
            }
            people[who] = whole(number);
        }
        self.wrote()
    }

    fn staying(&self) -> Vec<(String, Value)> {
        self.staying.iter().map(|(run_key, held)| (run_key.clone(), held.clone())).collect()
    }

    fn stays(&mut self, run_key: &str, held: Option<&Value>) -> Kept<()> {
        match held {
            Some(held) => _ = self.staying.insert(run_key.to_string(), held.clone()),
            None => _ = self.staying.remove(run_key),
        }
        self.wrote()
    }

    fn kept(&self, name: &str) -> Value {
        self.kept.get(name).cloned().unwrap_or_default()
    }

    fn keep(&mut self, name: &str, held: &Value) -> Kept<()> {
        self.kept.insert(name.to_string(), held.clone());
        self.wrote()
    }

    fn problem(&self) -> Option<String> {
        self.problem.clone()
    }
}

/// 3 and not 3.0.
pub fn whole(number: f64) -> Value {
    if number.fract() == 0.0 && number.abs() < 1e15 { json!(number as i64) } else { json!(number) }
}
