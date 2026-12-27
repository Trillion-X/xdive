//! Whatever comes in, the core answers. Broken rows, random rows, random events, and a very long evening.
#![cfg(feature = "stage")]

use std::path::PathBuf;

use play_moments::call::Core;
use serde_json::{json, Map, Value};

fn read(path: &str) -> Value {
    let tool = std::env::var("MOMENTS_TOOL").map_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."), PathBuf::from);
    serde_json::from_str(&std::fs::read_to_string(tool.join(path)).unwrap()).unwrap()
}

fn core() -> (Core, Value) {
    let mut data = json!({});
    for name in ["actions", "effects", "events", "facts", "forces", "lights", "limits", "looks", "materials", "motions", "places", "settings", "styles", "pieces/pictures", "pieces/sounds", "pieces/songs", "pieces/lives"] {
        data[name.rsplit('/').next().unwrap()] = read(&format!("read-data/{name}.json"))["rows"].clone();
    }
    data["moments"] = read("test/rows/sixteen.json")["rows"].clone();
    let mut core = Core::new();
    core.ask(&json!({"do": "data", "data": data})).unwrap();
    (core, data)
}

struct Dice(u64);

impl Dice {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    fn below(&mut self, most: usize) -> usize {
        (self.next() % most.max(1) as u64) as usize
    }

    fn one<'a, T>(&mut self, of: &'a [T]) -> &'a T {
        &of[self.below(of.len())]
    }
}

struct Maker {
    dice: Dice,
    words: Vec<String>,
    plays: Vec<String>,
}

const FIELDS: [&str; 44] = ["id", "name", "words", "icon", "colour", "when", "who", "people", "where", "do", "while", "count", "ends", "blanks", "how", "still", "from", "on", "if", "nth", "play", "text",
    "change", "stop", "set", "pick", "tell", "at", "for", "every", "as", "move", "leave", "with", "many", "size", "place", "force", "speed", "material", "loud", "look", "depth", "chance"];

impl Maker {
    fn new(seed: u64, data: &Value) -> Maker {
        let mut words: Vec<String> = ["", "{", "}", "{}", "{{name}}", "{name}", "{amount}", "{names}", "{hits}", "it", "other", "stay", "together", "a", "b", "+1", "-1", "+", "-", "1e999", "NaN", "🌮", "\u{0}", "\u{202e}x", "“", ":", "picture:", "moment:",
            "my-edge", "pointer", "anywhere", "top-left", "[1,2]", "#ff0000", "again", "restart"].map(str::to_string).to_vec();
        words.push("long ".repeat(200));
        for table in ["forces", "materials", "styles", "motions", "looks", "places", "events", "settings", "lights"] {
            words.extend(data[table].as_object().unwrap().keys().cloned());
        }
        let mut plays = vec!["{name}".to_string(), "picture:🌮".into(), "tap:light".into(), "video:x".into(), "face:{name}".into(), "nonsense".into(), "picture:nobody".into()];
        for (kind, table) in [("picture", "pictures"), ("sound", "sounds"), ("song", "songs"), ("effect", "effects"), ("moment", "moments")] {
            plays.extend(data[table].as_object().unwrap().keys().map(|name| format!("{kind}:{name}")));
        }
        Maker { dice: Dice(seed | 1), words, plays }
    }

    fn word(&mut self) -> Value {
        json!(self.dice.one(&self.words).clone())
    }

    fn number(&mut self) -> Value {
        self.dice.one(&[json!(0), json!(1), json!(-1), json!(0.5), json!(3), json!(400), json!(4001), json!(1e300), json!(-1e300), json!(250), json!(5000), json!(u64::MAX), json!(i64::MIN), json!(1e-300)]).clone()
    }

    /// Anything at all.
    fn rubbish(&mut self, deep: usize) -> Value {
        match self.dice.below(if deep == 0 { 6 } else { 9 }) {
            0 => Value::Null,
            1 => json!(self.dice.below(2) == 0),
            2 | 3 => self.number(),
            4 | 5 => self.word(),
            6 => (0..self.dice.below(5)).map(|_| self.rubbish(deep - 1)).collect(),
            _ => (0..self.dice.below(5)).map(|_| (self.dice.one(&FIELDS).to_string(), self.rubbish(deep - 1))).collect::<Map<_, _>>().into(),
        }
    }

    /// Mostly right, sometimes anything.
    fn maybe(&mut self, value: Value) -> Value {
        if self.dice.below(12) == 0 { self.rubbish(2) } else { value }
    }

    fn step(&mut self, deep: usize) -> Value {
        let name = json!(self.dice.one(&["a", "b", "{name}", "{name}-x"]));
        let mut step = Map::new();
        let act = match self.dice.below(12) {
            0..=4 => ("play", json!(self.dice.one(&self.plays).clone())),
            5 => ("text", self.dice.one(&[json!("hi {name}, {hits} of {n}"), json!("{names}"), json!("x")]).clone()),
            6 | 7 => ("change", self.dice.one(&[json!("a"), json!("b"), json!("it"), json!("other"), json!("cursor"), json!("view")]).clone()),
            8 => ("stop", self.dice.one(&[json!("a"), json!("it"), json!("other"), json!("{name}"), json!("icon")]).clone()),
            9 => ("count", self.dice.one(&[json!({"hits": "+1"}), json!({"n": "-1"}), json!({"n": "{amount}", "hits": 0}), json!({"nobody": 1})]).clone()),
            10 => ("set", self.dice.one(&[json!({"light": "dusk"}), json!({"beat": 200}), json!({"loud": 0.2, "beat": 40})]).clone()),
            _ if deep > 0 => ("pick", (0..1 + self.dice.below(3)).map(|_| json!({"chance": self.dice.below(5), "name": "{name}", "if": if self.dice.below(2) == 0 { json!({}) } else { json!({"n": [1, null]}) }, "do": self.steps(deep - 1, 3)})).collect()),
            _ => ("tell", json!("something")),
        };
        step.insert(act.0.into(), self.maybe(act.1));
        for (name, value) in [("at", self.number()), ("every", self.number()), ("as", name), ("where", self.word()), ("move", self.word()), ("leave", self.word())] {
            if self.dice.below(4) == 0 {
                step.insert(name.into(), value);
            }
        }
        if self.dice.below(2) == 0 {
            step.insert("for".into(), self.dice.one(&[json!("stay"), json!(50), json!(700), json!(4000)]).clone());
        }
        if self.dice.below(2) == 0 {
            let mut with = Map::new();
            for (name, value) in [("many", json!(self.dice.below(60))), ("size", json!(0.05)), ("place", self.word()), ("depth", self.number()), ("force", self.word()), ("speed", self.number()), ("material", self.word()), ("look", self.word()), ("loud", self.number())] {
                if self.dice.below(3) == 0 {
                    with.insert(name.into(), value);
                }
            }
            // Words that are right most of the time, or nothing would ever move.
            if self.dice.below(2) == 0 {
                with.insert("force".into(), json!(self.dice.one(&["fall", "pile", "bounce", "follow", "steer", "train", "grid", "float", "burst", "walk", "tip", "path", "orbit"])));
            }
            step.insert("with".into(), Value::Object(with));
        }
        Value::Object(step)
    }

    fn steps(&mut self, deep: usize, most: usize) -> Value {
        (0..1 + self.dice.below(most)).map(|_| self.step(deep)).collect()
    }

    fn triggers(&mut self) -> Value {
        (0..1 + self.dice.below(3)).map(|_| {
            let on = *self.dice.one(&["tap", "touch", "lands", "leaves", "finished", "count", "sale", "shake", "time"]);
            let facts = self.dice.one(&[json!({}), json!({"thing": "a"}), json!({"thing": "a", "with": ["b", "edge"]}), json!({"hits": [2, null]}), json!({"past": "my-edge"}), json!({"name": "{name}"}), json!({"amount": ["{n}", null]})]).clone();
            json!({"on": on, "if": self.maybe(facts), "nth": 1 + self.dice.below(3)})
        }).collect()
    }

    fn row(&mut self, at: usize) -> Value {
        let mut row = json!({"id": format!("r{}", at % 40), "words": "{name} has {hits} of {n}.", "do": self.steps(2, 6), "count": {"hits": {"each": self.dice.below(2) == 0, "start": 1}, "n": {"start": "{amount}", "keep": true, "most": 50}}});
        if self.dice.below(2) == 0 {
            row["while"] = (0..1 + self.dice.below(3)).map(|_| json!({"when": self.triggers(), "do": self.steps(1, 4)})).collect();
        }
        if self.dice.below(3) == 0 {
            row["ends"] = self.triggers();
        }
        if self.dice.below(3) == 0 {
            row["who"] = json!("together");
        }
        row["how"] = json!({"again": self.dice.one(&["join", "again", "restart", "ignore"])});
        if self.dice.below(5) == 0 {
            let field = *self.dice.one(&FIELDS);
            row[field] = self.rubbish(3);
        }
        row
    }
}

fn bad(numbers: &[f32]) -> bool {
    numbers.iter().any(|number| !number.is_finite())
}

#[test]
fn ten_thousand_rows_that_nobody_would_write() {
    let (mut core, data) = core();
    let mut maker = Maker::new(41, &data);
    let mut stage = 0;
    let mut started = 0;
    for at in 0..10_000 {
        let row = if at % 4 == 0 { maker.rubbish(6) } else { maker.row(at) };
        let checked = core.ask(&json!({"do": "check", "row": row})).unwrap();
        // What the check gives back, it finds in order: the second look says nothing new and changes nothing.
        if !checked["row"].is_null() {
            let again = core.ask(&json!({"do": "check", "row": checked["row"]})).unwrap();
            assert_eq!(again["row"], checked["row"], "{row}");
        }
        if at % 100 == 0 {
            core.ask(&json!({"do": "close", "stage": stage})).ok();
            stage = core.ask(&json!({"do": "open", "wide": 1440, "tall": 900, "seed": at, "me": "Me", "calm": at % 1000 == 0})).unwrap()["stage"].as_u64().unwrap() as u32;
        }
        let began = core.ask(&json!({"do": "start", "stage": stage, "row": row, "event": {"name": "Juno", "amount": 3}, "people": ["Me", "Sam", "Ada"], "blanks": maker.rubbish(1)}));
        started += usize::from(began.is_ok());
        for _ in 0..4 {
            let mut event = maker.rubbish(1);
            if !event.is_object() {
                event = json!({"amount": 5});
            }
            event["on"] = json!(maker.dice.one(&["tap", "sale", "shake", "time", "finished", "close", "nothing"]));
            if maker.dice.below(2) == 0 {
                event["piece"] = json!(maker.dice.below(300));
            }
            core.ask(&json!({"do": "hear", "stage": stage, "event": event})).unwrap();
            core.ask(&json!({"do": "pointer", "stage": stage, "who": maker.dice.one(&["Me", "Sam", "Eve"]), "at": [maker.number(), 300], "down": maker.dice.below(2) == 0, "keys": ["ArrowLeft"]})).unwrap();
            let ms = *maker.dice.one(&[0.0, 1.0, 16.0, 33.0, 400.0, 5000.0, -5.0]);
            let answer = core.ask(&json!({"do": "step", "stage": stage, "ms": ms})).unwrap();
            assert!(!bad(core.frame(stage)), "{row}");
            assert!(answer["out"].as_array().unwrap().len() < 20_000);
        }
        if at % 37 == 0 {
            let kept = core.ask(&json!({"do": "keep", "stage": stage})).unwrap()["kept"].clone();
            let back = core.ask(&json!({"do": "open", "wide": 800, "tall": 600, "kept": kept})).unwrap()["stage"].clone();
            core.ask(&json!({"do": "step", "stage": back, "ms": 100})).unwrap();
            core.ask(&json!({"do": "close", "stage": back})).unwrap();
        }
        if at % 50 == 49 {
            let run = if at % 100 == 49 { Value::Null } else { began.map_or(json!(9), |began| began["run"].clone()) };
            core.ask(&json!({"do": "stop", "stage": stage, "run": run})).unwrap();
            if at % 100 == 49 {
                assert_eq!(core.ask(&json!({"do": "step", "stage": stage, "ms": 1000})).unwrap()["next"], Value::Null, "after a stop nothing is left");
            }
        }
    }
    assert!(started > 4000, "only {started} of them could play");
}

#[test]
fn texts_that_are_not_even_json() {
    let (mut core, _) = core();
    for text in ["", "{", "[]", "null", "{\"do\":7}", "{\"do\":\"step\",\"stage\":99}", "{\"do\":\"nobody\"}", &"[".repeat(100_000), "{\"do\":\"check\"}", "{\"do\":\"check\",\"row\":[1,2]}", "{\"do\":\"open\",\"wide\":-5}"] {
        let answer: Value = serde_json::from_str(&core.call(text)).unwrap();
        assert!(answer["ok"].is_boolean(), "{answer}");
    }
}

#[test]
fn a_circle_of_moments_is_named() {
    let (mut core, _) = core();
    let moment = |id: &str, plays: &str| json!({"id": id, "words": "One.", "do": [{"play": format!("moment:{plays}")}]});
    core.ask(&json!({"do": "data", "data": {"moments": {"one": moment("one", "two"), "two": moment("two", "one"), "self": moment("self", "self")}}})).unwrap();
    for row in [moment("one", "two"), moment("self", "self")] {
        let checked = core.ask(&json!({"do": "check", "row": row})).unwrap();
        assert!(checked["problems"][0]["words"].as_str().unwrap().contains("again and again"), "{checked}");
    }
}
