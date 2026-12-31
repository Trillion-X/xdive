//! `mark`: shows the person something on their own screen. An AI names what it sees there, and its cursor circles it, points an
//! arrow at it or writes beside it. Nothing is ever pressed. What can be drawn, and how each is told, are rows of
//! `read-data/mark-kinds.json`.

use super::line::{error, on, On};
use super::things::Asking;
use super::{client, shown_as, signs, text, who, yes, ComputerRpcHub, NEXT_CMD_SEQ};
use crate::element_store::AxSnapshotTable;
use crate::look_up::{said, thing_at, For};
use crate::state::{ServiceError, ServiceState};
use crate::target_resolver::{load_target_resolver_policy, ResolvedTarget};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;
use std::time::Duration;

/// How long the app may take to say what it draws.
const MAY_TAKE: Duration = Duration::from_secs(10);
const LONGEST_PATH: usize = 20_000;
/// A place means the thing that stands there, unless that thing fills more than one part in this many of the screen.
const SMALL: i64 = 30;

static NEXT_MARK_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Deserialize)]
struct Rows {
    seconds: u64,
    at_once: usize,
    longest_text: usize,
    spot: i32,
    with_text: String,
    fields: BTreeMap<String, String>,
    kinds: Vec<Kind>,
    refusals: BTreeMap<String, String>,
}

#[derive(Deserialize)]
struct Kind {
    id: String,
    also: Vec<String>,
    did: String,
    without_at: Option<String>,
    needs: Vec<String>,
    #[serde(default)]
    several: Several,
    alone: Option<String>,
    #[serde(default)]
    words_first: bool,
    #[serde(default)]
    counts: bool,
    #[serde(default)]
    keeps: bool,
    then: Option<String>,
}

/// What more than one thing in `at` means.
#[derive(Clone, Copy, Default, PartialEq, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Several {
    #[default]
    Each,
    Together,
    Next,
}

fn rows() -> &'static Rows {
    static ROWS: OnceLock<Rows> = OnceLock::new();
    ROWS.get_or_init(|| serde_json::from_str(include_str!("../../read-data/mark-kinds.json")).expect("mark-kinds.json parses"))
}

fn kind(word: &str) -> Option<&'static Kind> {
    let word = word.trim().to_lowercase();
    rows().kinds.iter().find(|kind| kind.id == word || kind.also.contains(&word))
}

/// What a mark goes on.
pub(super) enum Where {
    Thing(On),
    Screen,
}

impl Where {
    fn drawing(&self) -> Option<&str> {
        let Self::Thing(On::Name(name)) = self else { return None };
        let (kind, id) = name.split_once(':')?;
        // "Drawing: On" is a word on the screen.
        (kind.trim().eq_ignore_ascii_case("drawing") && !id.starts_with(' ')).then_some(name)
    }
}

/// One mark as an AI asks for it.
struct Asked {
    kind: &'static Kind,
    at: Vec<Where>,
    to: Vec<Where>,
    /// Only a part of the last thing it names, or of the screen: left, top, width, height.
    part: Option<[f64; 4]>,
    near: Option<String>,
    text: Option<String>,
    path: Option<String>,
    /// How wide and high the field is that the path was drawn in. Without it, the drawing's size or 100 by 100.
    view: Option<[f64; 2]>,
    keep: bool,
    color: Option<String>,
    width: Option<f64>,
    layer: Option<String>,
    /// There is no such kind.
    unknown: Option<String>,
}

impl Asked {
    /// The marks of a call: the one it describes, or those in `marks`, for which it gives what they leave out.
    fn all(req: &Map<String, Value>) -> Result<Vec<Self>, String> {
        let Some(marks) = req.get("marks").and_then(Value::as_array).filter(|marks| !marks.is_empty()) else {
            return Ok(vec![Self::read(req)?]);
        };
        let whole = |mark: &Value| {
            let own = mark.as_object().cloned().unwrap_or_else(|| Map::from_iter([("at".to_string(), mark.clone())]));
            req.iter().filter(|(key, _)| *key != "marks").map(|(key, value)| (key.clone(), value.clone())).chain(own).collect::<Map<_, _>>()
        };
        marks.iter().map(|mark| Self::read(&whole(mark))).collect()
    }

    fn read(req: &Map<String, Value>) -> Result<Self, String> {
        let (mut at, mut to) = (things(req.get("at"))?, things(req.get("to"))?);
        let part = req.get("box").filter(|part| !part.is_null()).map(part).transpose()?;
        let path = text(req, "draw").map(String::from);
        let view = req.get("view").filter(|view| !view.is_null() && path.is_some()).map(view).transpose()?;
        let words = text(req, "text").map(|words| words.split_whitespace().collect::<Vec<_>>().join(" "));
        let longest = rows().longest_text;
        let words = words.map(|words| if words.chars().count() > longest { format!("{}…", words.chars().take(longest - 1).collect::<String>().trim_end()) } else { words });
        let named = text(req, "kind");
        let fits = match () {
            _ if path.is_some() => "draw",
            _ if !to.is_empty() => "arrow",
            _ if !at.is_empty() => "circle",
            _ if part.is_some() => "box",
            _ if words.is_some() => "label",
            _ => "circle",
        };
        let kind = named.and_then(self::kind).or_else(|| self::kind(fits)).expect("every kind that is chosen here is a row");
        let kind = kind.alone.as_deref().filter(|_| at.len() == 1 && to.is_empty()).and_then(self::kind).unwrap_or(kind);
        if kind.several != Several::Next {
            at.append(&mut to); // a box from one thing to another goes round both
        } else if to.is_empty() && at.len() < 2 {
            to.append(&mut at); // an arrow and one thing: it points there
        }
        let end = if kind.several == Several::Next { &mut to } else { &mut at };
        if part.is_some() && end.is_empty() {
            end.push(Where::Screen);
        }
        let color = text(req, "color").map(String::from);
        if color.as_ref().is_some_and(|s| s.len() != 7 || !s.starts_with('#') || !s[1..].bytes().all(|c| c.is_ascii_hexdigit())) {
            return Err("Give color as six hex digits after #.".into());
        }
        let width = req.get("width").and_then(Value::as_f64);
        if width.is_some_and(|n| !(0.5..=128.0).contains(&n)) {
            return Err("Give a width from 0.5 to 128 points.".into());
        }
        let asked = Self {
            color, width, layer: text(req, "layer").map(String::from),
            kind,
            at,
            to,
            part,
            near: text(req, "near").map(String::from),
            text: words,
            path,
            view,
            keep: kind.keeps || yes(req, "keep"),
            unknown: named.filter(|word| self::kind(word).is_none()).map(String::from),
        };
        match kind.needs.iter().find(|field| !asked.has(field)) {
            Some(field) => Err(format!("Give {}.", rows().fields[field])),
            None if asked.path.as_ref().is_some_and(|path| path.len() > LONGEST_PATH || !path.starts_with(['M', 'm'])) => Err(rows().refusals["unreadable"].clone()),
            None if asked.view.is_none() && asked.needs_look() && asked.path.as_deref().is_some_and(leaves_its_square) => Err(GIVE_VIEW.to_string()),
            None => Ok(asked),
        }
    }

    /// One look for everything it names. A note beside nothing needs none, and the board knows where their drawing lies.
    fn needs_look(&self) -> bool {
        self.at.iter().chain(&self.to).any(|at| at.drawing().is_none()) || (self.at.is_empty() && self.to.is_empty() && self.path.is_some())
    }

    fn has(&self, field: &str) -> bool {
        match field {
            "at" => !self.at.is_empty(),
            "to" => !self.to.is_empty() || self.at.len() > 1,
            "text" => self.text.is_some(),
            _ => self.path.is_some(),
        }
    }

    /// What is drawn as one: from these things, to that one.
    fn each(&self) -> Vec<(&[Where], Option<&Where>)> {
        match self.kind.several {
            Several::Together => vec![(&self.at, None)],
            Several::Next if self.to.is_empty() => self.at.windows(2).map(|two| (&two[..1], Some(&two[1]))).collect(),
            Several::Next if self.at.is_empty() => self.to.iter().map(|to| (&[][..], Some(to))).collect(),
            Several::Next => self.at.chunks(1).flat_map(|at| self.to.iter().map(move |to| (at, Some(to)))).collect(),
            Several::Each if self.at.is_empty() => vec![(&[], None)],
            Several::Each => self.at.chunks(1).map(|at| (at, None)).collect(),
        }
    }

    fn want(&self) -> For {
        For::Mark { words_first: self.kind.words_first }
    }
}

/// `"Send"`, `"#7"`, `"640 400"`, `[640, 400]`, or a list of such.
pub(super) fn things(value: Option<&Value>) -> Result<Vec<Where>, String> {
    Ok(match value {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::String(words)) if words.trim().is_empty() => Vec::new(),
        Some(Value::String(words)) if words.trim().eq_ignore_ascii_case("screen") => vec![Where::Screen],
        Some(Value::String(words)) => vec![Where::Thing(on(words))],
        Some(Value::Number(n)) => vec![Where::Thing(on(&n.to_string()))],
        Some(Value::Array(all)) => match all.iter().map(Value::as_f64).collect::<Option<Vec<f64>>>().as_deref() {
            Some([x, y]) => vec![Where::Thing(On::Place(*x, *y))],
            _ => all.iter().map(|one| things(Some(one))).collect::<Result<Vec<_>, _>>()?.into_iter().flatten().collect(),
        },
        Some(_) => return Err(format!("Give {}.", rows().fields["at"])),
    })
}

/// `[50, 0, 50, 100]` is the right half: percent. With a number above 100 they are pixels, and none above 1 means parts of 1.
pub(super) fn part(value: &Value) -> Result<[f64; 4], String> {
    let numbers: Option<Vec<f64>> = value.as_array().and_then(|all| all.iter().map(Value::as_f64).collect());
    let part: Option<[f64; 4]> = numbers.and_then(|all| all.try_into().ok()).filter(|part: &[f64; 4]| part[2] > 0.0 && part[3] > 0.0);
    let part = part.ok_or("Give box as left, top, width and height in percent, like [50, 0, 50, 100] for the right half.")?;
    Ok(if part.iter().all(|n| *n <= 1.0) { part.map(|n| n * 100.0) } else { part })
}

const GIVE_VIEW: &str = "Give view as the width and height draw was drawn in, like [1180, 764].";

/// Numbers far beyond 100: it was drawn in a bigger field, and would go across the whole screen.
fn leaves_its_square(path: &str) -> bool {
    path.split(|c: char| !(c.is_ascii_digit() || c == '.')).filter_map(|n| n.parse::<f64>().ok()).any(|n| n > 200.0)
}

/// `[1180, 764]`: a path was drawn in a field this wide and high.
fn view(value: &Value) -> Result<[f64; 2], String> {
    let numbers: Option<Vec<f64>> = value.as_array().and_then(|all| all.iter().map(Value::as_f64).collect());
    let view: Option<[f64; 2]> = numbers.and_then(|all| all.try_into().ok()).filter(|view: &[f64; 2]| view.iter().all(|n| *n > 0.0));
    view.ok_or_else(|| GIVE_VIEW.to_string())
}

/// That part of a place. Pixels are pixels of the picture, whatever they are a part of.
pub(super) fn part_of([x, y, w, h]: [f64; 4], part: [f64; 4]) -> [f64; 4] {
    let [left, top, wide, high] = part.map(|n| n / 100.0);
    if part.iter().any(|n| *n > 100.0) { part } else { [x + left * w, y + top * h, wide * w, high * h] }
}

/// Where a mark goes, as the app gets it, and what the answer calls it.
struct Spot {
    wire: Value,
    said: String,
    app: Option<String>,
    /// A stroke goes by the whole picture, even when the mark is on a part of it.
    view: Option<[f64; 2]>,
}

/// A mark that is ready to be drawn. `did`: what the AI is told then.
struct Mark {
    id: String,
    wire: Value,
    did: String,
    on: Vec<String>,
    keep: bool,
}

/// One call: who draws, and what is on the screen now.
struct Drawing<'a> {
    hub: &'a ComputerRpcHub,
    by: Asking<'a>,
    client: &'a str,
    signs: String,
    changes: Vec<String>,
    list: Option<AxSnapshotTable>,
    /// The number of the last step.
    step: u32,
}

impl ComputerRpcHub {
    /// `mark`: `{at, kind?, to?, text?, near?, box?, draw?, keep?, marks?, clear?}`. The answer says in words what was marked, or
    /// why nothing was.
    pub fn op_mark(&self, state: &ServiceState, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        // A room uses the connected pen even when a worker is named.
        let actor = who(req);
        let maker = shown_as(state, if req.contains_key("surface_id") { client(req) } else { &actor });
        let mut reply = self.mark_reply(state, req, &maker)?;
        if self.lock().took_off.remove(&maker) {
            let note = "They took off what you drew before.";
            match &mut reply {
                Value::String(text) => { text.push('\n'); text.push_str(note); }
                Value::Object(fields) => {
                    let words = fields.get("words").and_then(Value::as_str).map(str::to_owned)
                        .unwrap_or_else(|| serde_json::to_string(fields).unwrap_or_default());
                    fields.insert("words".into(), json!(format!("{words}\n{note}")));
                }
                _ => reply = json!(format!("{reply}\n{note}")),
            }
        }
        Ok(reply)
    }

    pub(crate) fn took_off(&self, makers: &[Value]) {
        let mut inner = self.lock();
        inner.took_off.extend(makers.iter().filter_map(Value::as_str).map(str::to_owned));
    }

    fn mark_reply(&self, state: &ServiceState, req: &Map<String, Value>, maker: &str) -> Result<Value, ServiceError> {
        let no = ServiceError::BadRequest;
        if req.contains_key("surface_id") {
            self.check_layer_access(state, req, &self.apps_in_use(), "Draw on the shared screen")?;
            let connection = client(req);
            if connection.is_empty() { return Err(no("A shared mark needs a connected pen.".into())); }
            return state.surfaces_party().mark_on_surface(self, req, maker, connection);
        }
        self.is_open()?;
        let clear = cleared(req.get("clear"));
        if let Some(edit) = req.get("edit").filter(|v| !v.is_null()) {
            if clear.is_some() { return Err(no("Clear and edit are separate actions.".into())); }
            return self.layer_edit(state, req, edit);
        }
        if let Some(ids) = &clear {
            if ["at", "to", "box", "text", "draw", "marks"].iter().all(|field| req.get(*field).is_none_or(Value::is_null)) {
                self.check_layer_access(state, req, &self.apps_in_use(), "Remove drawings from the screen")?;
                return self.clear_marks(state, req, ids, None).map(Value::String);
            }
        }
        let who = who(req);
        let asked = Asked::all(req).map_err(no)?;
        let policy = load_target_resolver_policy();
        // One look for everything it names. A note that goes beside nothing needs none.
        // Pure screen/box/coordinate freehand `draw` marks and named drawings never need a full macOS AX crawl (`things_with`).
        let needs_ax = asked.iter().any(|mark| {
            mark.at.iter().chain(&mark.to).any(|where_| where_.drawing().is_none() && match where_ {
                Where::Screen => false,
                Where::Thing(On::Place(..)) if mark.path.is_some() => false,
                Where::Thing(..) => true,
            })
        });
        let is_there = |list: &AxSnapshotTable| {
            asked.iter().all(|mark| {
                mark.at.iter().chain(&mark.to).all(|on| on.drawing().is_some() || match on {
                    Where::Thing(On::Place(..)) | Where::Screen => true,
                    Where::Thing(on) => self.wanted(&who, on).map_or(true, |wanted| wanted.is_in(list, mark.near.as_deref(), mark.want(), &policy)),
                })
            })
        };
        if asked.iter().any(Asked::needs_look) {
            self.may_look(None)?;
        }
        let list = if needs_ax { self.things_with(Some("*"), &policy, is_there) } else { None };
        let mut drawing = Drawing { hub: self, client: client(req), by: Asking { state, who: &who, policy: &policy }, signs: signs(state, req), changes: Vec::new(), list, step: 0 };
        let each: Vec<(&Asked, _)> = asked.iter().flat_map(|mark| mark.each().into_iter().map(move |on| (mark, on))).collect();
        // The pointing budget must never cut through a drawing.
        let at_once = rows().at_once;
        let limit = if each.iter().any(|(mark, _)| mark.keep || mark.path.is_some()) { each.len() } else { at_once };
        let remainder_count = each.len().saturating_sub(limit);
        let ready: Vec<Result<Mark, String>> = each.into_iter().take(limit).map(|(mark, (at, to))| drawing.ready(mark, at, to)).collect();

        if clear.is_some() || asked.iter().any(|mark| mark.keep || mark.layer.is_some()) {
            let question = if clear.is_some() { "Replace drawings on the screen" } else { "Draw on the screen layer" };
            drawing.changes.extend(self.apps_in_use());
            // A drawing they gave the AI already has a place. Nothing else on the screen is read.
            let on_picture = clear.is_none() && asked.iter().all(|mark| mark.layer.is_none() && !mark.at.is_empty() && !mark.needs_look());
            if on_picture {
                self.check_mark_rules(state, req, &drawing.changes, question)?;
            } else {
                self.check_layer_access(state, req, &drawing.changes, question)?;
            }
        }
        if let Some(ids) = clear { self.clear_marks(state, req, &ids, None)?; }
        let marks: Vec<&Value> = ready.iter().flatten().map(|mark| &mark.wire).collect();
        let id = format!("c_{:012}", NEXT_CMD_SEQ.fetch_add(1, Ordering::Relaxed));
        let answer = if marks.is_empty() { Value::Null } else { self.ask_app(client(req), "mark.show", &id, json!({ "cmd_id": id, "by": maker, "marks": marks }), MAY_TAKE) };
        let mut lines: Vec<(String, usize)> = Vec::new(); // and how often that was drawn
        let mut drawn: Vec<&Mark> = Vec::new();
        let mut item_receipts: Vec<String> = Vec::new();
        for mark in &ready {
            let before = drawn.len();
            let line = match mark {
                Err(why) => why.clone(),
                Ok(mark) => match refused(mark, &answer) {
                    Some(why) => {
                        item_receipts.push(format!("{}: refused ({why})", mark.id));
                        why
                    }
                    None => {
                        drawn.push(mark);
                        let outcome = outcome_of(mark, &answer);
                        let state_word = outcome.and_then(|o| o["state"].as_str()).unwrap_or("accepted");
                        let display_part = outcome.and_then(|o| o["display"].as_u64()).map(|d| format!(" display:{d}")).unwrap_or_default();
                        let life_part = if mark.keep { "keep".to_string() } else { format!("{}s", rows().seconds) };
                        item_receipts.push(format!("{}: {state_word}{display_part} ({life_part})", mark.id));
                        format!("{}.", mark.did)
                    }
                },
            };
            let once = usize::from(drawn.len() > before);
            match lines.iter_mut().find(|(told, _)| *told == line) {
                Some((_, times)) => *times += once,
                None => lines.push((line, once)),
            }
        }
        let mut told: Vec<String> = lines.into_iter().map(|(line, times)| if times > 1 { format!("{}, {times} times.", line.trim_end_matches('.')) } else { line }).collect();
        if remainder_count > 0 {
            let skipped: Vec<String> = ((at_once + 1)..=(at_once + remainder_count)).map(|n| format!("#{n}")).collect();
            told.push(format!(
                "Only the first {at_once} were asked for: more at once would hide the screen. Remainder not drawn ({remainder_count}): {}.",
                skipped.join(", ")
            ));
        }
        if drawn.is_empty() {
            return Err(no(told.join("\n")));
        }
        told.push(stay(&drawn));
        if !item_receipts.is_empty() {
            told.push(format!("Marks: {}.", item_receipts.join("; ")));
        }
        // Said once, however many there are.
        told.extend(rows().kinds.iter().filter(|kind| drawn.iter().any(|mark| mark.wire["kind"] == kind.id.as_str())).filter_map(|kind| kind.then.clone()));
        if let Some(word) = asked.iter().find_map(|mark| mark.unknown.as_ref()) {
            let kinds: Vec<&str> = rows().kinds.iter().map(|kind| kind.id.as_str()).collect();
            told.push(format!("There is no \"{word}\", so it is another kind. kind takes {}.", kinds.join(", ")));
        }
        Ok(Value::String(told.join("\n")))
    }

    /// The app owns the current picture and the editor's undo stack. Never read the store
    /// directly: it includes other displays, invisible layers and erased words.
    pub(super) fn layer_edit(&self, state: &ServiceState, req: &Map<String, Value>, edit: &Value) -> Result<Value, ServiceError> {
        let question = if edit["action"] == "read" { "Read the visible drawings" } else { "Change the visible drawings" };
        self.check_layer_access(state, req, &self.apps_in_use(), question)?;
        let id = format!("c_{:012}", NEXT_CMD_SEQ.fetch_add(1, Ordering::Relaxed));
        let data = json!({"cmd_id": id, "by": shown_as(state, &who(req)), "marks": [], "edit": edit});
        let answer = self.ask_app(client(req), "mark.show", &id, data, MAY_TAKE);
        if answer["ok"] != true || answer["observed"]["drawing"].is_null() {
            return Err(ServiceError::BadRequest("That drawing is unavailable or hidden. Check the visible layer and its permissions.".into()));
        }
        Ok(answer["observed"]["drawing"].clone())
    }

    fn check_layer_access(&self, state: &ServiceState, req: &Map<String, Value>, apps: &[String], question: &str) -> Result<(), ServiceError> {
        self.may_look(None)?;
        self.lock().may_look_at(None)?;
        self.check_mark_rules(state, req, apps, question)
    }

    fn check_mark_rules(&self, state: &ServiceState, req: &Map<String, Value>, apps: &[String], question: &str) -> Result<(), ServiceError> {
        if let Some((decision, rule)) = crate::owner_rules::check(state, &signs(state, req), apps, "mark", "") {
            if decision == "off" { return Err(ServiceError::Forbidden(rule)); }
            if decision == "ask" {
                let me = state.whoami(client(req));
                let who = (client(req), me["name"].as_str().or(me["kind"].as_str()));
                if self.ask_the_person(who, "", question, "standard", Duration::from_secs(60), None) != Some(true) {
                    return Err(ServiceError::Forbidden(rule));
                }
            }
        }
        Ok(())
    }

    /// The room has already mapped its points onto the owner's displays. The app still checks
    /// every destination before returning the acknowledgement that allows delivery.
    pub(crate) fn show_room_mark(&self, client: &str, by: &str, key: &str, kind: &str, mapped: &Value) -> Result<(), ServiceError> {
        let id = format!("c_{:012}", NEXT_CMD_SEQ.fetch_add(1, Ordering::Relaxed));
        if kind == "erase" {
            let data = json!({"cmd_id":id, "by":by, "ids":[key]});
            let result = self.ask_app(client, "mark.clear", &id, data, MAY_TAKE);
            return if result["ok"] == true && result["observed"]["cleared"].as_u64().unwrap_or(0) > 0 {
                Ok(())
            } else {
                Err(ServiceError::BadRequest("No such drawing on your layer.".into()))
            };
        }
        let n = |field: &str| mapped[field].as_f64().ok_or_else(|| ServiceError::BadRequest(format!("Missing {field} on the shared surface.")));
        let spot = |x:f64, y:f64, w:f64, h:f64| json!({"global":true,"x":x,"y":y,"w":w,"h":h});
        let mut mark = json!({"id":key, "kind":kind, "says":kind});
        for field in ["color", "width"] {
            if let Some(value) = mapped.get(field) { mark[field] = value.clone(); }
        }
        let at = if matches!(kind, "arrow" | "line") {
            mark["to"] = spot(n("screen_x2")?, n("screen_y2")?, 1.0, 1.0);
            spot(n("screen_x1")?, n("screen_y1")?, 1.0, 1.0)
        } else {
            let (x,y) = (n("screen_x")?, n("screen_y")?);
            match kind {
                "circle" => {
                    let r = n("radius_pt")?;
                    spot(x-r, y-r, 2.0*r, 2.0*r)
                }
                "box" => spot(x,y,n("width_pt")?,n("height_pt")?),
                _ => {
                    mark["text"] = mapped["text"].clone();
                    spot(x,y,1.0,1.0)
                }
            }
        };
        mark["at"] = json!([at]);
        let data = json!({"cmd_id":id,"by":by,"marks":[mark]});
        let result = self.ask_app(client, "mark.show", &id, data, MAY_TAKE);
        let shown = &result["observed"]["marks"][0];
        if result["ok"] != true || shown["ok"] != true || shown["id"] != key {
            return Err(ServiceError::BadRequest(shown["why"].as_str().unwrap_or("The shared mark was refused.").into()));
        }
        Ok(())
    }

    /// Takes away marks of this AI, all of them when no id is given. With a `place`, only those whose middle lies in it: a page that
    /// comes takes away what the AI drew there, and leaves what it shows somebody elsewhere.
    pub(crate) fn clear_marks(
        &self, state: &ServiceState, req: &Map<String, Value>, ids: &[String], place: Option<[&Value; 4]>,
    ) -> Result<String, ServiceError> {
        self.is_open()?;
        let id = format!("c_{:012}", NEXT_CMD_SEQ.fetch_add(1, Ordering::Relaxed));
        let clear_all = yes(req, "all")
            || req
                .get("clear")
                .and_then(Value::as_str)
                .is_some_and(|s| matches!(s.trim().to_ascii_lowercase().as_str(), "all" | "*"));
        let by = if clear_all { String::new() } else { shown_as(state, &who(req)) };
        let mut data = json!({ "cmd_id": id, "by": by, "ids": ids });
        if let Some(place) = place {
            data["in"] = json!(place);
        }
        let answer = self.ask_app(client(req), "mark.clear", &id, data, MAY_TAKE);
        if answer["ok"] != true {
            return Err(ServiceError::BadRequest(format!("Nothing was cleared: {}.", error(answer["error"].as_str().unwrap_or("no_answer")))));
        }
        Ok(match answer["observed"]["cleared"].as_u64().unwrap_or(0) {
            0 => "You had no such mark on the screen.".to_string(),
            1 => "1 mark is gone.".to_string(),
            n => format!("{n} marks are gone."),
        })
    }
}

impl Drawing<'_> {
    fn ready(&mut self, mark: &Asked, at: &[Where], to: Option<&Where>) -> Result<Mark, String> {
        let kind = mark.kind;
        // A step says its own number when text is one, else it is the next.
        let own = mark.text.as_ref().and_then(|text| text.parse::<u32>().ok()).filter(|_| kind.counts);
        if kind.counts {
            self.step = own.unwrap_or(self.step + 1);
        }
        let step = self.step;
        let still = |why: String| if kind.counts { format!("{why} For its number, give text \"{step}\".") } else { why };
        let mut spots: Vec<Spot> = at.iter().map(|on| self.spot(mark, on, to.is_none())).collect::<Result<_, _>>().map_err(still)?;
        let from = spots.len();
        if let Some(to) = to {
            spots.push(self.spot(mark, to, true)?);
        }
        let mut apps: Vec<String> = spots.iter().filter_map(|spot| spot.app.clone()).collect();
        if apps.is_empty() {
            apps = self.hub.apps_in_use();
        }
        if let Some((_, rule)) = crate::owner_rules::check(self.by.state, &self.signs, &apps, "mark", "").filter(|(decision, _)| decision == "off") {
            return Err(format!("Nothing was drawn there, because the person has a rule: {rule}."));
        }

        if mark.keep || mark.layer.is_some() { self.changes.extend(apps); }
        let text = mark.text.as_ref().filter(|_| own.is_none());
        let mut did = if from == 0 { kind.without_at.as_ref().unwrap_or(&kind.did) } else { &kind.did }.clone();
        if text.is_some() && !did.contains("{text}") {
            did += &rows().with_text;
        }
        let names = |spots: &[Spot]| match spots {
            [one] => one.said.clone(),
            all => format!("{} things: {}", all.len(), all.iter().map(|spot| spot.said.as_str()).collect::<Vec<_>>().join("; ")),
        };
        let did = filled(&did, |field| match field {
            "at" => names(&spots[..from]),
            "to" => names(&spots[from..]),
            "n" => step.to_string(),
            _ => format!("\"{}\"", text.map_or("", String::as_str)),
        });
        // Saved strokes outlive a service restart.
        static FIRST: OnceLock<u64> = OnceLock::new();
        let first = FIRST.get_or_init(|| crate::state::now_unix_ms() as u64 * 1_000_000);
        let id = format!("m{}", first + NEXT_MARK_SEQ.fetch_add(1, Ordering::Relaxed));
        let mut wire = json!({ "id": id, "kind": kind.id, "at": spots[..from].iter().map(|spot| &spot.wire).collect::<Vec<_>>(), "says": did });
        let view = mark.view.or_else(|| spots.first()?.view);
        for (key, value) in [
            ("to", spots[from..].first().map(|spot| spot.wire.clone())),
            ("text", text.map(|text| json!(text))),
            ("number", kind.counts.then(|| json!(step))),
            ("draw", mark.path.as_ref().map(|path| json!(path))),
            ("view", view.map(|view| json!(view))),
            ("color", mark.color.as_ref().map(|v| json!(v))),
            ("width", mark.width.map(|v| json!(v))),
            ("layer", mark.layer.as_ref().map(|v| json!(v))),
            ("seconds", (!mark.keep).then(|| json!(rows().seconds))),
        ] {
            if let Some(value) = value {
                wire[key] = value;
            }
        }
        Ok(Mark { id, wire, did, on: spots.into_iter().map(|spot| spot.said).collect(), keep: mark.keep })
    }

    /// `is_last`: the part that was asked for is a part of this one.
    fn spot(&self, mark: &Asked, on: &Where, is_last: bool) -> Result<Spot, String> {
        let part = mark.part.filter(|_| is_last);
        if let Some(id) = on.drawing() {
            if !crate::shown::drawing_name(id) {
                return Err("Give the drawing's name as it was sent, like drawing:ab12cd34.".into());
            }
            let drawing = crate::shown::drawing(self.by.state, Some(id), self.client).map_err(|why| why.message().to_string())?;
            let place = crate::shown::drawing_place(&drawing);
            let [Some(x), Some(y), Some(w), Some(h)] = ["x", "y", "width", "height"].map(|key| place[key].as_f64()) else {
                return Err("Their drawing has no place on the screen.".into());
            };
            let view = [w, h].map(|n| n.round().max(1.0));
            // Count from the corner of the picture, then put that part where the drawing lies now.
            let [x, y, w, h] = if let Some(part) = part {
                let [left, top, wide, high] = part_of([0.0, 0.0, view[0], view[1]], part);
                // A box that reaches over the edge ends there.
                let [right, bottom] = [(left + wide).min(view[0]), (top + high).min(view[1])];
                let [left, top] = [left.max(0.0), top.max(0.0)];
                let [wide, high] = [right - left, bottom - top];
                if wide <= 0.0 || high <= 0.0 {
                    return Err("Give a box inside their drawing.".into());
                }
                let (across, down) = (w / view[0], h / view[1]);
                [x + left * across, y + top * down, wide * across, high * down]
            } else {
                [x, y, w, h]
            };
            let mut wire = json!({ "x": x, "y": y, "w": w, "h": h, "drawing": id });
            if let Some(pose) = drawing["data"].get("picture_pose").filter(|pose| pose.is_object()) {
                wire["drawing_pose"] = pose.clone();
            }
            let said = if part.is_some() { "that part of their drawing" } else { "their drawing" };
            return Ok(Spot { wire, said: said.into(), app: None, view: mark.path.as_ref().map(|_| view) });
        }
        let policy = self.by.policy;
        let (width, height) = self.list.as_ref().map(|list| (list.width, list.height)).filter(|(w, h)| *w > 0 && *h > 0).unwrap_or_else(|| self.hub.latest_frame_dims());
        let around = |x: i32, y: i32| [x - rows().spot / 2, y - rows().spot / 2, rows().spot, rows().spot];
        let found: Option<ResolvedTarget> = match on {
            Where::Screen => None,
            Where::Thing(On::Place(x, y)) => self.list.as_ref().and_then(|list| {
                let el = thing_at((*x, *y), list, policy).filter(|el| i64::from(el.w) * i64::from(el.h) * SMALL <= i64::from(width) * i64::from(height))?;
                Some(ResolvedTarget::of("", list, el, "place", 1.0))
            }),
            Where::Thing(on) => {
                let wanted = self.hub.wanted(self.by.who, on)?;
                Some(self.hub.find_in(self.by, &wanted, mark.near.as_deref(), mark.want(), self.list.as_ref()).map_err(|no| no.said)?)
            }
        };
        let thing = found.as_ref().and_then(|found| found.thing.as_ref());
        let (mut rect, mut called) = match (&found, on) {
            (Some(found), _) => match thing {
                Some(el) if found.is_part => ([el.x, el.y, el.w, el.h], format!("\"{}\" in {}", found.target_query, said(el, policy))),
                Some(el) => ([el.x, el.y, el.w, el.h], said(el, policy)),
                None if found.w > 8 && found.h > 8 => ([found.x - found.w / 2, found.y - found.h / 2, found.w, found.h], format!("what looks like \"{}\"", found.target_query)),
                None => (around(found.x, found.y), format!("what looks like \"{}\"", found.target_query)),
            },
            (None, Where::Thing(On::Place(x, y))) => (around(*x as i32, *y as i32), format!("the place at {x:.0} {y:.0}")),
            _ => ([0, 0, width as i32, height as i32], "the screen".to_string()),
        };
        if thing.is_some_and(|el| el.is_secure(&policy.redact_secure_roles)) {
            return Err(filled(&rows().refusals["password"], |_| called.clone()));
        }
        if let Some(part) = part {
            rect = part_of(rect.map(f64::from), part).map(|n| n.round() as i32);
            called = format!("that part of {called}");
        }
        let [x, y, w, h] = rect;
        // `of`: the picture this was measured in. The app's newest may have another size, and there may be none here yet.
        let mut wire = json!({ "x": x, "y": y, "w": w, "h": h, "of": [width, height] });
        if let Some((table, n)) = found.as_ref().and_then(ResolvedTarget::handle) {
            (wire["table"], wire["n"]) = (json!(table), json!(n));
        }
        if let Some(found) = found.as_ref().filter(|found| found.is_part) {
            wire["words"] = json!(found.target_query);
        }
        Ok(Spot { wire, said: called, app: thing.and_then(|el| el.app.clone()), view: None })
    }
}

fn outcome_of<'a>(mark: &Mark, answer: &'a Value) -> Option<&'a Value> {
    answer["observed"]["marks"].as_array().into_iter().flatten().find(|one| one["id"] == mark.id)
}

/// Why the app did not draw it. None when it did.
fn refused(mark: &Mark, answer: &Value) -> Option<String> {
    if answer["ok"] != true && answer["observed"]["marks"].is_null() {
        return Some(format!("Nothing was drawn: {}.", error(answer["error"].as_str().unwrap_or("no_answer"))));
    }
    let its = outcome_of(mark, answer);
    let why = its.filter(|its| its["ok"] != true).map(|its| (its["why"].as_str().unwrap_or(""), its["spot"].as_u64().unwrap_or(0) as usize));
    why.map(|(why, spot)| match rows().refusals.get(why) {
        Some(sentence) => filled(sentence, |_| mark.on.get(spot).cloned().unwrap_or_else(|| "It".to_string())),
        None => format!("Nothing was drawn: {}.", error(why)),
    })
}

/// How long they stay.
fn stay(drawn: &[&Mark]) -> String {
    let kept: Vec<String> = drawn.iter().filter(|mark| mark.keep).map(|mark| format!("\"{}\"", mark.id)).collect();
    let seconds = rows().seconds;
    match (kept.as_slice(), drawn.len()) {
        ([], 1) => format!("It goes away in {seconds} seconds."),
        ([], _) => format!("They go away in {seconds} seconds."),
        ([id], 1) => format!("It stays until you clear it: clear {id}."),
        (kept, all) if kept.len() == all => "They stay until you clear them: clear true.".to_string(),
        (kept, _) => format!("{} stay until you clear them. The others go away in {seconds} seconds.", kept.join(", ")),
    }
}

/// Which marks are to go: none asked for, all (an empty list), or these.
fn cleared(value: Option<&Value>) -> Option<Vec<String>> {
    match value? {
        Value::Bool(true) => Some(Vec::new()),
        Value::String(ids) => {
            let ids: Vec<String> = ids.split([',', ' ']).map(|id| id.trim_start_matches('@').to_string()).filter(|id| !id.is_empty()).collect();
            (!ids.is_empty()).then(|| if ids.iter().any(|id| ["true", "all", "*"].contains(&id.as_str())) { Vec::new() } else { ids })
        }
        Value::Array(ids) => {
            let ids: Vec<String> = ids.iter().filter_map(Value::as_str).map(String::from).collect();
            (!ids.is_empty()).then_some(ids)
        }
        _ => None,
    }
}

/// The sentence with its {fields} filled in.
fn filled(sentence: &str, field: impl Fn(&str) -> String) -> String {
    sentence.split(['{', '}']).enumerate().map(|(i, part)| if i % 2 == 0 { part.to_string() } else { field(part) }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_row_can_be_told_and_no_word_means_two_kinds() {
        let mut words = std::collections::BTreeSet::new();
        for kind in &rows().kinds {
            assert!(std::iter::once(&kind.id).chain(&kind.also).all(|word| words.insert(word.clone())), "{} has a word of another kind", kind.id);
            assert!(kind.needs.iter().all(|field| rows().fields.contains_key(field)), "{} needs what nobody can give", kind.id);
            assert!(kind.needs.iter().any(|field| field == "at") || kind.without_at.is_some(), "{} says nothing without at", kind.id);
            for sentence in std::iter::once(&kind.did).chain(&kind.without_at) {
                filled(sentence, |field| {
                    assert!(["at", "to", "text", "n"].contains(&field), "{}: {field}", kind.id);
                    String::new()
                });
            }
        }
        for fits in ["draw", "arrow", "circle", "box", "label"] {
            assert!(kind(fits).is_some(), "{fits}");
        }
    }

    #[test]
    fn a_path_says_what_field_it_was_drawn_in() {
        let read = |mark: Value| Asked::read(mark.as_object().unwrap()).map(|asked| asked.view);
        assert_eq!(read(json!({ "draw": "M 0 0 L 1180 764", "view": [1180, 764] })), Ok(Some([1180.0, 764.0])));
        assert_eq!(read(json!({ "draw": "M 0 0 L 100 50 L -30 133.33" })), Ok(None));
        assert_eq!(read(json!({ "draw": "M 0 339 Q 90 303 596 332" })), Err(GIVE_VIEW.to_string()), "it would go across the whole screen");
        for wrong in [json!([1180]), json!([1180, 0]), json!("wide")] {
            assert!(read(json!({ "draw": "M 0 0 L 9 9", "view": wrong })).is_err());
        }
    }

    #[test]
    fn a_part_is_read_in_every_scale() {
        let read = |value: Value| part(&value).ok();
        assert_eq!(read(json!([50, 0, 50, 100])), Some([50.0, 0.0, 50.0, 100.0]));
        assert_eq!(read(json!([0.5, 0, 0.5, 1])), Some([50.0, 0.0, 50.0, 100.0]));
        assert_eq!(read(json!([200, 100, 300, 40])), Some([200.0, 100.0, 300.0, 40.0]));
        assert_eq!((read(json!([1, 2, 3])), read(json!([1, 2, 0, 4])), read(json!("half"))), (None, None, None));
    }
}
