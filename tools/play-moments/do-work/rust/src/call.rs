//! Text in, text out. The same door for xDive's service and, as plain C, for every page.

use std::any::Any;
use std::cell::RefCell;
use std::ffi::{c_char, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::Arc;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::check;
use crate::data::{Data, Table};
use crate::friends::Friends;
use crate::keeper::{Asker, Held, Keeper, Now, Out, Writing, Wrong};
#[cfg(feature = "stage")]
use crate::run::{Open, Stage, Start};
use crate::say;
use crate::shelf::Shelf;

/// An answer, or why not, in plain words.
pub type Answer = Result<Value, String>;

#[derive(Default)]
pub struct Core {
    data: Arc<Data>,
    /// Numbers of what was opened. None is ever used twice.
    last: u32,
    shelves: BTreeMap<u32, Shelf>,
    keepers: BTreeMap<u32, House>,
    /// Friends of a page, with a shelf of their own.
    friends: BTreeMap<u32, (Friends, Shelf)>,
    #[cfg(feature = "stage")]
    stages: BTreeMap<u32, Stage>,
}

/// A keeper that a page or a program in another language opened, with the rows an AI is writing for it.
struct House {
    keeper: Keeper<Held>,
    /// By `making`: the letter, and the id of the row it changes.
    writing: BTreeMap<String, (Writing, Option<String>)>,
}

/// What a call wants, read before the rest of it.
#[derive(Deserialize)]
struct Asked<'a> {
    #[serde(rename = "do", borrow)]
    what: Cow<'a, str>,
}

#[derive(Deserialize)]
struct Tables {
    data: BTreeMap<String, Table>,
}

impl Core {
    pub fn new() -> Core {
        Core::default()
    }

    /// One call, as in the table of `HOW-THE-PARTS-TALK.md`.
    pub fn call(&mut self, text: &str) -> String {
        // The tables are read as tables: as a `Value` their rows would lose their order.
        let tables = serde_json::from_str::<Asked>(text).ok().filter(|asked| asked.what == "data").and_then(|_| serde_json::from_str::<Tables>(text).ok());
        let answer = match tables {
            Some(tables) => self.learn(|data| data.add_tables(tables.data)),
            None => serde_json::from_str::<Value>(text).map_err(|why| format!("That is not JSON: {why}.")).and_then(|asked| self.ask(&asked)),
        };
        let answer = match answer {
            Ok(Value::Object(mut answer)) => {
                answer.insert("ok".into(), json!(true));
                Value::Object(answer)
            }
            Ok(_) => json!({"ok": true}),
            Err(words) => json!({"ok": false, "words": words}),
        };
        answer.to_string()
    }

    fn learn(&mut self, more: impl FnOnce(&mut Data)) -> Answer {
        more(Arc::make_mut(&mut self.data));
        #[cfg(feature = "stage")]
        for stage in self.stages.values_mut() {
            stage.learn(self.data.clone());
        }
        Ok(Value::Null)
    }

    pub fn ask(&mut self, asked: &Value) -> Answer {
        let what = asked["do"].as_str().unwrap_or_default();
        if what == "data" {
            return self.learn(|data| data.add(&asked["data"]));
        }
        if self.data.is_empty() {
            return Err("The core has no rows yet. Call “data” first.".into());
        }
        match what {
            "check" => Ok(check::check(&self.data, &asked["row"]).to_value()),
            "read" => Ok(say::read(&self.data, &asked["row"], asked["lang"].as_str().unwrap_or("en"))),
            "put" => say::put(&self.data, &asked["row"], asked["at"].as_str().unwrap_or_default(), &asked["value"]).map(|checked| checked.to_value()),
            "add" => say::add(&self.data, &asked["row"], asked["after"].as_str().unwrap_or_default(), &asked["step"]).map(|checked| checked.to_value()),
            "drop" => say::drop(&self.data, &asked["row"], asked["at"].as_str().unwrap_or_default()).map(|checked| checked.to_value()),
            "shelf_open" => {
                let (shelf, problems) = Shelf::open(&self.data, &asked["kept"]);
                self.last += 1;
                self.shelves.insert(self.last, shelf);
                Ok(json!({"shelf": self.last, "problems": problems}))
            }
            "shelf_close" => {
                self.shelves.remove(&number(&asked["shelf"]));
                Ok(Value::Null)
            }
            _ if what.starts_with("shelf_") => {
                let shelf = self.shelves.get_mut(&number(&asked["shelf"])).ok_or("There is no such shelf. Open one first.")?;
                let answer = shelf.ask(&self.data, what, asked);
                if answer["ok"] == false { Err(answer["words"].as_str().unwrap_or_default().into()) } else { Ok(answer) }
            }
            "keeper_open" => {
                let (keeper, troubles) = Keeper::open((*self.data).clone(), Held::read(&asked["kept"]), now(asked));
                self.last += 1;
                let pieces = keeper.pieces();
                self.keepers.insert(self.last, House { keeper, writing: BTreeMap::new() });
                Ok(json!({"keeper": self.last, "troubles": troubles, "pieces": pieces}))
            }
            "keeper_close" => {
                self.keepers.remove(&number(&asked["keeper"]));
                Ok(Value::Null)
            }
            _ if what.starts_with("keeper_") => {
                let house = self.keepers.get_mut(&number(&asked["keeper"])).ok_or("There is no such keeper. Open one first.")?;
                in_house(house, what, asked)
            }
            "friends_open" => {
                self.last += 1;
                self.friends.insert(self.last, (Friends::open(&asked["kept"]), Shelf::open(&self.data, &Value::Null).0));
                Ok(json!({"friends": self.last}))
            }
            _ if what.starts_with("friends_") => {
                let (friends, shelf) = self.friends.get_mut(&number(&asked["friends"])).ok_or("There are no such friends. Open them first.")?;
                friends.ask_it(&self.data, shelf, what, asked)
            }
            #[cfg(feature = "stage")]
            "open" => {
                self.last += 1;
                let open = Open {
                    wide: points(&asked["wide"]),
                    tall: points(&asked["tall"]),
                    seed: seed(asked).unwrap_or(1),
                    calm: asked["calm"] == true,
                    me: asked["me"].as_str().unwrap_or_default().to_string(),
                };
                let mut stage = Stage::open(self.data.clone(), open);
                let runs = stage.bring_back(&asked["kept"]);
                let answer = json!({"stage": self.last, "runs": runs, "out": stage.out(), "next": stage.next()});
                self.stages.insert(self.last, stage);
                Ok(answer)
            }
            #[cfg(feature = "stage")]
            "close" => {
                self.stages.remove(&number(&asked["stage"]));
                Ok(Value::Null)
            }
            #[cfg(feature = "stage")]
            _ if asked.get("stage").is_some() => {
                let stage = self.stages.get_mut(&number(&asked["stage"])).ok_or("There is no such stage. Open one first.")?;
                on_stage(stage, what, asked)
            }
            _ => Err(format!("Nobody knows how to do “{what}”.")),
        }
    }

    /// Where moving things are: eight numbers each.
    #[cfg(feature = "stage")]
    pub fn frame(&self, stage: u32) -> &[f32] {
        self.stages.get(&stage).map_or(&[], Stage::frame)
    }
}

/// Every answer brings `out`, the messages for the app, `next`, how many milliseconds there is nothing to do, and
/// `changed`, when there is something new to write (`keeper_keep` gives it).
fn in_house(house: &mut House, what: &str, asked: &Value) -> Answer {
    let House { keeper, writing } = house;
    let now = now(asked);
    let mut out = Out::new();
    let ai = asked["ai"].as_object().map(|ai| {
        let word = |name: &str| ai.get(name).and_then(Value::as_str).unwrap_or_default().to_string();
        Asker { key: word("key"), name: word("name") }
    });
    let refused = |why: Wrong| json!({"ok": false, "words": why.words(), "kind": why.kind()});
    let text = |name: &str| asked[name].as_str().unwrap_or_default();
    let mut answer = match what {
        "keeper_ask" => json!({"answer": keeper.op(text("op"), &asked["ask"], ai.as_ref(), now, &mut out).unwrap_or_else(refused)}),
        "keeper_hear" => {
            let event = asked["event"].as_object().filter(|event| event.get("on").is_some_and(Value::is_string)).ok_or("Say what happened: {\"on\": \"sale\"}.")?;
            json!({"answers": keeper.hear(event.clone(), asked["own"] == true, now, &mut out)})
        }
        "keeper_due" => {
            keeper.due(now, &mut out);
            json!({})
        }
        "keeper_left" => {
            keeper.app_left(now, &mut out);
            json!({})
        }
        "keeper_keep" => {
            keeper.save()?;
            let kept = keeper.store.to_value();
            keeper.store.take_changed();
            json!({"kept": kept})
        }
        // The AI is asked by the app. `ask` is what to ask it, and `keeper_wrote` takes what it says.
        "keeper_write" => match keeper.letter(text("op"), &asked["ask"], text("format"), ai.as_ref()) {
            Err(why) => json!({"answer": refused(why)}),
            Ok((letter, closest)) => {
                let one = Writing::new(letter);
                let answer = json!({"ask": one.ask(), "closest": closest});
                // One that is changed keeps its id, also when it isn't kept yet.
                let id = [&asked["ask"]["id"], &asked["ask"]["row"]["id"]].into_iter().find_map(Value::as_str).filter(|_| text("op") == "moments_change").map(str::to_string);
                writing.insert(text("making").to_string(), (one, id));
                answer
            }
        },
        "keeper_wrote" => {
            let making = text("making");
            let (one, id) = writing.get_mut(making).ok_or("Nobody writes that one.")?;
            let said = asked["answer"].as_str().map(|answer| (answer, asked["by"].as_str().unwrap_or("An AI")));
            match one.answered(keeper.data(), said) {
                None => json!({"ask": one.ask()}),
                Some(done) => {
                    let id = id.take();
                    writing.remove(making);
                    json!({"made": done.map_or_else(|words| json!({"ok": false, "making": making, "words": words}), |(row, by)| keeper.wrote(making, row, &by, id.as_deref()))})
                }
            }
        }
        _ => return Err(format!("Nobody knows how to do “{what}”.")),
    };
    keeper.settle();
    answer["out"] = Value::Array(out);
    answer["next"] = json!(keeper.sleeps(now));
    answer["changed"] = json!(keeper.store.take_changed());
    Ok(answer)
}

fn now(asked: &Value) -> Now {
    Now { ms: asked["now"].as_f64().filter(|ms| ms.is_finite()).unwrap_or(0.0) as i64, ahead: asked["ahead"].as_f64().unwrap_or(0.0) as i64 }
}

#[cfg(feature = "stage")]
fn on_stage(stage: &mut Stage, what: &str, asked: &Value) -> Answer {
    let fields = |name: &str| asked[name].as_object().cloned().unwrap_or_default();
    let run = asked["run"].as_u64().map(|run| run as u32);
    let mut answer = json!({});
    match what {
        "start" => {
            let start = Start {
                event: fields("event"),
                blanks: fields("blanks"),
                people: words(&asked["people"]),
                facts: fields("facts"),
                boxes: fields("boxes"),
                test: asked["test"] == true,
                own: asked["own"] == true,
                by: asked["by"].as_str().map(str::to_string),
                seed: seed(asked),
                most_ms: asked["most_ms"].as_f64(),
                inside: fields("inside"),
                ..Start::default()
            };
            let run = stage.start(&asked["row"], start)?;
            answer["run"] = json!(run);
            answer["lasts"] = json!(stage.lasts(run));
        }
        "hear" => stage.hear(fields("event")),
        "would" => answer["would"] = json!(stage.would(fields("event"))),
        "fill" => stage.fill(run.ok_or("Which moment? “run” is missing.")?, fields("blanks")),
        "stop" => stage.stop(run),
        "end" => stage.switch_off(run.ok_or("Which moment? “run” is missing.")?),
        "front_window" => stage.place_is("front-window", asked["box"].clone()),
        "pointer" => {
            if let [x, y] = floats(&asked["at"])[..] {
                stage.pointer(asked["who"].as_str(), [x, y], asked["down"] == true, &words(&asked["keys"]));
            }
        }
        "ground" => {
            let boxes: Vec<[f32; 4]> = asked["boxes"].as_array().into_iter().flatten().filter_map(|one| floats(one).try_into().ok()).collect();
            stage.ground(&boxes);
        }
        "size" => stage.size(points(&asked["wide"]), points(&asked["tall"])),
        "calm" => stage.calm(asked["calm"] != false),
        "back" => answer["runs"] = json!(stage.bring_back(&asked["kept"])),
        "keep" => answer["kept"] = json!(stage.keep()),
        "step" => stage.step(asked["ms"].as_f64().unwrap_or(0.0)),
        _ => return Err(format!("Nobody knows how to do “{what}” on a stage.")),
    }
    let out = stage.out();
    if !out.is_empty() || what == "step" {
        answer["out"] = Value::Array(out);
    }
    answer["next"] = json!(stage.next());
    Ok(answer)
}

fn number(value: &Value) -> u32 {
    value.as_u64().map_or(0, |number| number as u32)
}

#[cfg(feature = "stage")]
fn seed(asked: &Value) -> Option<u64> {
    asked["seed"].as_u64().or_else(|| asked["seed"].as_f64().map(f64::to_bits))
}

#[cfg(feature = "stage")]
fn points(value: &Value) -> f32 {
    value.as_f64().map_or(f32::NAN, |points| points as f32)
}

#[cfg(feature = "stage")]
fn floats(value: &Value) -> Vec<f32> {
    value.as_array().into_iter().flatten().filter_map(Value::as_f64).map(|number| number as f32).collect()
}

#[cfg(feature = "stage")]
fn words(value: &Value) -> Vec<String> {
    value.as_array().into_iter().flatten().filter_map(Value::as_str).map(str::to_string).collect()
}

// ---- the plain C door

thread_local! {
    static CORE: RefCell<Core> = RefCell::new(Core::new());
    /// The last answer. It lives until the next call.
    static ANSWER: RefCell<CString> = RefCell::new(CString::default());
}

const BROKEN: &str = r#"{"ok":false,"words":"Something broke inside. Nothing was changed on the screen."}"#;

/// Room for a text of so many bytes.
#[no_mangle]
pub extern "C" fn moments_alloc(bytes: usize) -> *mut u8 {
    Box::into_raw(vec![0u8; bytes].into_boxed_slice()).cast()
}

/// Gives the room back.
///
/// # Safety
/// `at` and `bytes` are those of one `moments_alloc`, given back once.
#[no_mangle]
pub unsafe extern "C" fn moments_free(at: *mut u8, bytes: usize) {
    if !at.is_null() {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(at, bytes)));
    }
}

/// One call. The answer is text that ends with a zero, and lives until the next call.
///
/// # Safety
/// `at` points to `bytes` bytes that can be read.
#[no_mangle]
pub unsafe extern "C" fn moments_call(at: *const u8, bytes: usize) -> *const c_char {
    let text = if at.is_null() { &[] } else { std::slice::from_raw_parts(at, bytes) };
    let answer = safely(|| CORE.with(|core| core.try_borrow_mut().map(|mut core| core.call(&String::from_utf8_lossy(text))).ok())).flatten();
    ANSWER.with(|kept| {
        let answer = CString::new(answer.unwrap_or_else(|| BROKEN.into())).unwrap_or_default();
        kept.replace(answer);
        kept.borrow().as_ptr()
    })
}

/// Where the frame of a stage lies: `moments_frame_count` times eight numbers. Good until the next call.
#[cfg(feature = "stage")]
#[no_mangle]
pub extern "C" fn moments_frame(stage: u32) -> *const f32 {
    safely(|| CORE.with(|core| core.try_borrow().map_or(std::ptr::null(), |core| core.frame(stage).as_ptr()))).unwrap_or(std::ptr::null())
}

/// How many things the frame of a stage holds.
#[cfg(feature = "stage")]
#[no_mangle]
pub extern "C" fn moments_frame_count(stage: u32) -> usize {
    safely(|| CORE.with(|core| core.try_borrow().map_or(0, |core| core.frame(stage).len() / 8))).unwrap_or(0)
}

/// A panic stays in here. In WebAssembly it can't be caught: there `moments.mjs` starts a new core.
fn safely<T>(what: impl FnOnce() -> T) -> Option<T> {
    catch_unwind(AssertUnwindSafe(what)).map_err(|_: Box<dyn Any + Send>| ()).ok()
}
