//! Guided tours. A tour is a row: what to light, what to press, and what must be true before the next step. The service keeps
//! the rows, checks them and says which step comes now. The app finds, lights and presses, and tells what is true.
//!
//! There is one op, `tour`. What is asked is a field of it, one at a time:
//! - Nothing: the list. `save` and `remove` change it, and each change is told in `tours:changed`, with the whole new list.
//! - `start` with the `facts`, then `facts` with the `step` they are about (and `go_on` when the person clicked that), and
//!   `stop`. Only the app asks these, never an AI. The answer is the step to show now, or that the tour is over.
//!
//! An AI has this op as its tool `xdive_tour`. It reads words, not rows, and changes only its own tours.
//!
//! What counts `since` a step (`tour-words.json`) is counted by the app, from 0 whenever it gets another step. The service
//! can't work it out from totals: when the last message went to three AIs and the next one does too, nothing differs. So facts
//! say which step they are about, and what was counted for another step counts for nothing.

use crate::lists::{who, whose};
use crate::state::{ServiceError, ServiceState};
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::{MutexGuard, OnceLock};

pub const CHANGED: &str = "tours:changed";
const FILE: &str = "tours.json";
const STEPS: usize = 12;
const TITLE: usize = 120;
const BODY: usize = 240;
const WHOLE: usize = 32_000;

const ONLY_THE_PERSON_STARTS: &str = "Only the person can start a tour. Tell them that it is in their list of tours.";

/// What can be asked, and what goes along with it.
const ASKS: [(&str, &[&str]); 5] = [("save", &[]), ("remove", &[]), ("start", &["facts"]), ("facts", &["step", "go_on"]), ("stop", &[])];

/// The tour that runs. It keeps the steps it began with, so nobody changes them while the person is in the middle.
pub(crate) struct Running {
    id: String,
    steps: Vec<Value>,
    at: usize,
}

/// What a tour may point at, press and wait for. The app reads the same file.
pub(crate) fn words(of: &str) -> &'static [Value] {
    static WORDS: OnceLock<Value> = OnceLock::new();
    let file = include_str!("../../../app/Sources/XdiveClient/Resources/Tokens/tour-words.json");
    WORDS.get_or_init(|| serde_json::from_str(file).expect("valid tour-words.json"))[of].as_array().map_or(&[], Vec::as_slice)
}

/// The tours that come with xdive.
fn built_in() -> &'static [Value] {
    static TOURS: OnceLock<Value> = OnceLock::new();
    TOURS.get_or_init(|| serde_json::from_str(include_str!("../read-data/tours.json")).expect("valid tours.json"))["tours"].as_array().map_or(&[], Vec::as_slice)
}

fn text<'a>(row: &'a Value, field: &str) -> &'a str {
    row[field].as_str().unwrap_or("")
}

fn fact(id: &str) -> Option<&'static Value> {
    words("facts").iter().find(|fact| fact["id"] == id)
}

// What a tour may say

/// This part of a tour, when it has no field that nobody knows. Such a field is refused and never dropped: else an AI hears
/// "saved", and what it wanted to light is gone.
fn fields<'a>(part: &'a Value, known: &[&str], here: &str) -> Result<&'a Map<String, Value>, String> {
    let takes = if known.is_empty() { "nothing".to_string() } else { format!("only {}", known.join(", ")) };
    let part = part.as_object().ok_or_else(|| format!("Write {here} as an object: it takes {takes}."))?;
    match part.keys().find(|field| !known.contains(&field.as_str())) {
        Some(other) => Err(format!("Take `{other}` out of {here}: it takes {takes}.")),
        None => Ok(part),
    }
}

/// One line of plain words. A line break in what the cursor types would send the message, and that is the person's to do.
fn line<'a>(said: &'a Value, here: &str, most: usize) -> Result<&'a str, String> {
    let fits = |said: &&str| !said.trim().is_empty() && said.chars().count() <= most && !said.chars().any(char::is_control);
    said.as_str().filter(fits).ok_or_else(|| format!("Write {here} in one line of 1 to {most} characters."))
}

/// Says in one sentence what is wrong with a tour and what to do about it. Every tour goes through here: the ones that come with
/// xdive, the ones somebody saves, and the ones in the file, which an older xdive or a person may have written.
fn check(tour: &Value) -> Result<(), String> {
    fields(tour, &["kind", "id", "title", "by", "whose", "revision", "entry_step", "triggers", "steps"], "the tour")?;
    line(&tour["id"], "the id of the tour", TITLE)?;
    line(&tour["title"], "the title of the tour", TITLE)?;
    let steps = tour["steps"].as_array().map_or(&[][..], Vec::as_slice);
    if !(1..=STEPS).contains(&steps.len()) {
        return Err(format!("Give the tour 1 to {STEPS} steps: now it has {}.", steps.len()));
    }
    let mut ids = HashSet::new();
    for (n, step) in steps.iter().enumerate() {
        let here = format!("step {}", n + 1);
        check_step(step, &here)?;
        if !ids.insert(line(&step["id"], &format!("the id of {here}"), TITLE)?) {
            return Err(format!("Give {here} an id of its own: an earlier step has the same one."));
        }
    }
    if !ids.contains(text(tour, "entry_step")) {
        return Err("Write in `entry_step` the id of the step that the tour begins with.".to_string());
    }
    let long = tour.to_string().chars().count();
    if long > WHOLE {
        return Err(format!("Make the tour shorter: it has {long} characters, and {WHOLE} is the most."));
    }
    Ok(())
}

fn check_step(step: &Value, here: &str) -> Result<(), String> {
    let row = fields(step, &["id", "title", "body", "target_ref", "act", "keys", "advance_condition"], here)?;
    line(&step["title"], &format!("the title of {here}"), TITLE)?;
    if row.contains_key("body") {
        line(&step["body"], &format!("the body of {here}"), BODY)?;
    }
    let thing = row.get("target_ref").map(|target| thing_at(target, here)).transpose()?.flatten();
    match row.get("keys") {
        Some(keys) if !words("keys").contains(keys) => {
            let known: Vec<&str> = words("keys").iter().filter_map(Value::as_str).collect();
            return Err(format!("Write in the `keys` of {here} which shortcut to show: {}.", known.join(", ")));
        }
        None if !row.contains_key("target_ref") => return Err(format!("Say in {here} what to light, with `target_ref`, or which shortcut to show, with `keys`.")),
        _ => {}
    }
    let condition = row.get("advance_condition").ok_or_else(|| format!("Say in {here} what must be true before the next step, with `advance_condition`."))?;
    check_condition(condition, &format!("the advance_condition of {here}"))?;
    if let Some(act) = row.get("act") {
        check_act(act, thing, here)?;
        if waits_for_a_click(condition) {
            return Err(format!("Say in the advance_condition of {here} which fact shows that its `act` worked: a click on Go on doesn't."));
        }
    }
    Ok(())
}

/// The thing on the list that a step points at. None: it points at somebody's cursor.
fn thing_at(target: &Value, here: &str) -> Result<Option<&'static Value>, String> {
    let there = format!("the target_ref of {here}");
    match text(target, "from") {
        "cursor" => {
            fields(target, &["from", "query"], &there)?;
            line(&target["query"], &format!("whose cursor it is in {there}"), TITLE).map(|_| None)
        }
        "words" => {
            fields(target, &["from", "in", "query"], &there)?;
            let thing = words("things").iter().find(|thing| thing["in"] == target["in"] && thing["query"] == target["query"]);
            thing.map(Some).ok_or_else(|| format!("Point in {here} at a thing that xdive_tour lists when you send nothing: {target} isn't one."))
        }
        _ => Err(format!("Write in {there} where to look: `from` is words or cursor.")),
    }
}

/// xdive's cursor presses from inside xdive, past all that stops an AI's clicks. So it does only what the list allows, and a
/// control nobody thought of is the person's to press.
fn check_act(act: &Value, thing: Option<&Value>, here: &str) -> Result<(), String> {
    let Some(may) = thing.and_then(|thing| thing["cursor_may"].as_str()) else {
        return Err(format!("Take `act` out of {here}: only the person does that."));
    };
    if act["do"] != may {
        return Err(format!("Write in the `act` of {here} {}: that is all your cursor may do there.", json!({ "do": may })));
    }
    let there = format!("the act of {here}");
    if may == "type" {
        fields(act, &["do", "text"], &there)?;
        return line(&act["text"], &format!("the text in {there}"), BODY).map(|_| ());
    }
    fields(act, &["do"], &there).map(|_| ())
}

fn check_condition(condition: &Value, here: &str) -> Result<(), String> {
    fields(condition, &["op", "args"], here)?;
    let none = json!({});
    let args = condition.get("args").unwrap_or(&none);
    match text(condition, "op") {
        "tap-next" => fields(args, &[], here).map(|_| ()),
        "all-of" | "any-of" => {
            fields(args, &["of"], here)?;
            let all = args["of"].as_array().filter(|all| !all.is_empty()).ok_or_else(|| format!("List in {here} at least one condition, with `of`."))?;
            all.iter().try_for_each(|one| check_condition(one, here))
        }
        "owner-readback" => check_fact(args, here),
        _ => Err(format!("Write as the `op` in {here} one of these: tap-next, owner-readback, any-of, all-of.")),
    }
}

/// How a fact is asked for follows from what it is. Another way would never be true, and the tour would stand still.
fn check_fact(args: &Value, here: &str) -> Result<(), String> {
    let asks = fields(args, &["readback_ref", "at_least", "required_answer_values", "required_values_present"], here)?;
    let id = text(args, "readback_ref");
    let fact = fact(id).ok_or_else(|| {
        let known: Vec<&str> = words("facts").iter().map(|fact| text(fact, "id")).collect();
        format!("Write in {here} as `readback_ref` one of these facts: {}.", known.join(", "))
    })?;
    let all = |field: &str, fits: fn(&Value) -> bool| args[field].as_array().is_some_and(|all| !all.is_empty() && all.iter().all(fits));
    let (fits, how) = match text(fact, "is") {
        "number" => (args["at_least"].as_f64().is_some_and(|least| least >= 1.0), "a number, so ask with `at_least`, from 1 up"),
        "yes or no" => (all("required_answer_values", Value::is_boolean), "true or false, so ask with `required_answer_values`, like [true]"),
        _ => (all("required_values_present", is_a_screen), "a list of screens, so ask with `required_values_present`, for screens that things on the list are in"),
    };
    // With nothing but its name, it only has to be there: true, more than 0, or not empty.
    if asks.len() == 1 || (asks.len() == 2 && fits) { Ok(()) } else { Err(format!("Ask for `{id}` another way in {here}: it is {how}.")) }
}

fn is_a_screen(name: &Value) -> bool {
    name.as_str().is_some_and(|name| name.starts_with("screen:")) && words("things").iter().any(|thing| thing["in"] == *name)
}

fn waits_for_a_click(condition: &Value) -> bool {
    condition["op"] == "tap-next" || condition["args"]["of"].as_array().into_iter().flatten().any(waits_for_a_click)
}

// The rows that are kept

fn file(state: &ServiceState) -> PathBuf {
    state.data_dir_resolved().join(FILE)
}

/// The tours somebody saved. A file that can't be read is an error, never an empty list: the next write would erase it.
fn read(state: &ServiceState) -> Result<Vec<Value>, String> {
    let path = file(state);
    let wrong = |why: String| format!("Look at {} first, which can't be read: {why}.", path.display());
    let raw = match std::fs::read(&path) {
        Err(why) if why.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        raw => raw.map_err(|why| wrong(why.to_string()))?,
    };
    let mut kept: Value = serde_json::from_slice(&raw).map_err(|why| wrong(why.to_string()))?;
    match kept.get_mut("tours").map(Value::take) {
        Some(Value::Array(rows)) => Ok(rows),
        _ => Err(wrong("it has no list called tours".to_string())),
    }
}

fn write(state: &ServiceState, rows: &[Value]) -> Result<(), ServiceError> {
    let kept = serde_json::to_string_pretty(&json!({ "tours": rows })).map_err(|why| ServiceError::Internal(why.to_string()))?;
    crate::harness_attach::atomic_write_text(&file(state), &kept, 0o600).map_err(|why| ServiceError::Internal(format!("Nothing was changed, because the file couldn't be written: {why}.")))
}

/// The list: the tours that come with xdive, then the others. A row that can't be shown is left out, and `problem` says why.
fn list(state: &ServiceState) -> (Vec<Value>, Option<String>) {
    let (rows, mut problem) = read(state).map_or_else(|why| (Vec::new(), Some(why)), |rows| (rows, None));
    let mut tours = built_in().to_vec();
    for mut row in rows {
        if let Err(why) = check(&row) {
            problem.get_or_insert(format!("The tour “{}” is left out. {why}", text(&row, "title")));
            continue;
        }
        // Its writer can have another name by now.
        if let Some(writer) = state.identities().get_identity(text(&row, "whose")) {
            row["by"] = json!(writer.call_name);
        }
        tours.push(row);
    }
    (tours, problem)
}

/// Two keys of one chat, which can have turned out to be the same one since.
fn same(state: &ServiceState, one: &str, other: &str) -> bool {
    let now = |key: &str| state.identities().resolve_alias(key).unwrap_or_else(|| key.to_string());
    one == other || now(one) == now(other)
}

/// Where a tour is among the kept ones, when this caller may change it: the person any of them, an AI its own.
fn may_change(state: &ServiceState, rows: &[Value], id: &Value, client: Option<&str>) -> Result<usize, ServiceError> {
    if let Some(tour) = built_in().iter().find(|tour| tour["id"] == *id) {
        return Err(ServiceError::Forbidden(format!("Leave “{}” as it is: it comes with xdive.", text(tour, "title"))));
    }
    let at = rows.iter().position(|tour| tour["id"] == *id).ok_or_else(|| {
        ServiceError::NotFound(format!("Take an id from the list of tours, or none for a new tour: there is no {id}."))
    })?;
    let tour = &rows[at];
    if client.is_some() && !same(state, &whose(state, client), text(tour, "whose")) {
        return Err(ServiceError::Forbidden(format!("Leave “{}” as it is: only {} and the person can change it.", text(tour, "title"), text(tour, "by"))));
    }
    Ok(at)
}

/// Adds a tour, or changes the one whose id came along. The writer says the title and the steps, and the service the rest: who
/// it is comes from the connection.
fn save(state: &ServiceState, said: &Value, client: Option<&str>) -> Result<Value, ServiceError> {
    let refuse = ServiceError::BadRequest;
    let sent = fields(said, &["id", "title", "steps"], "the tour").map_err(refuse)?;
    let title = line(&said["title"], "the title of the tour", TITLE).map_err(refuse)?.trim();
    let mut rows = read(state).map_err(ServiceError::Internal)?;
    let at = sent.get("id").map(|id| may_change(state, &rows, id, client)).transpose()?;
    let was = at.map(|at| rows[at].clone()).unwrap_or_default();
    let others = || built_in().iter().chain(&rows).filter(|tour| tour["id"] != was["id"]);
    // Two with one title can't be told apart in the person's list, and an AI that asks twice gets one tour, not two.
    if let Some(there) = others().find(|tour| id_for(text(tour, "title")) == id_for(title)) {
        let own = client.is_some() && same(state, &whose(state, client), text(there, "whose"));
        let (title, id) = (text(there, "title"), text(there, "id"));
        return Err(refuse(if own {
            format!("Send the id {id} along to change your tour “{title}”, or give this one another title.")
        } else {
            format!("Give your tour another title: there is one called “{title}” already.")
        }));
    }
    let mut id = if at.is_some() { text(&was, "id").to_string() } else { id_for(title) };
    // A tour keeps its id when its title changes, so a title that is free can have an id that isn't.
    while others().any(|tour| tour["id"] == id.as_str()) {
        id.push_str("-2");
    }
    let mut steps = said["steps"].clone();
    for (n, step) in steps.as_array_mut().into_iter().flatten().enumerate() {
        if let Some(step) = step.as_object_mut() {
            step.entry("id").or_insert_with(|| json!(format!("step-{}", n + 1)));
        }
    }
    let writer = |field: &str, now: String| if at.is_some() { was[field].clone() } else { json!(now) };
    let row = json!({
        "kind": "walkthrough-definition",
        "id": id,
        "title": title,
        "by": writer("by", who(state, client, &Value::Null)),
        "whose": writer("whose", whose(state, client)),
        "revision": was["revision"].as_u64().unwrap_or(0) + 1,
        "entry_step": steps[0]["id"],
        "triggers": [],
        "steps": steps,
    });
    check(&row).map_err(refuse)?;
    match at {
        Some(at) => rows[at] = row.clone(),
        None => rows.push(row.clone()),
    }
    write(state, &rows).map(|()| row)
}

/// Takes a tour away, and says which one it was.
fn remove(state: &ServiceState, id: &Value, client: Option<&str>) -> Result<Value, ServiceError> {
    let mut rows = read(state).map_err(ServiceError::Internal)?;
    let at = may_change(state, &rows, id, client)?;
    let gone = rows.remove(at);
    write(state, &rows).map(|()| gone)
}

/// The id of a new tour: the start of its title in small letters, with "-" for all that is no letter or number.
fn id_for(title: &str) -> String {
    let small = title.to_lowercase();
    let parts: Vec<&str> = small.split(|c: char| !c.is_alphanumeric()).filter(|part| !part.is_empty()).collect();
    let name = if parts.is_empty() { small.clone() } else { parts.join("-") };
    format!("tour:{}", name.chars().take(60).collect::<String>())
}

impl ServiceState {
    /// A chat that had only a seat told its name: the tours it wrote stay its own.
    pub(crate) fn tours_follow(&self, seat: &str, key: &str) {
        let _alone = held(self);
        let mut rows = read(self).unwrap_or_default();
        let own: Vec<&mut Value> = rows.iter_mut().filter(|row| row["whose"] == seat).collect();
        if own.is_empty() {
            return;
        }
        own.into_iter().for_each(|row| row["whose"] = json!(key));
        if let Err(why) = write(self, &rows) {
            eprintln!("xdive-service: the tours didn't follow {seat}: {}", why.message());
        }
    }
}

// The tour that runs

/// What the app says is true now. It says everything each time: what is left out isn't known, so a step that waits for it waits.
fn facts_in(said: Option<&Value>) -> Result<Map<String, Value>, String> {
    let known: Vec<&str> = words("facts").iter().map(|fact| text(fact, "id")).collect();
    let none = json!({});
    let facts = fields(said.unwrap_or(&none), &known, "the facts")?;
    for (id, value) in facts {
        let is = fact(id).map_or("", |fact| text(fact, "is"));
        let fits = match is {
            "number" => value.is_number(),
            "yes or no" => value.is_boolean(),
            _ => value.is_array(),
        };
        if !fits {
            return Err(format!("Send the fact `{id}` as what it is ({is}): {value} isn't that."));
        }
    }
    Ok(facts.clone())
}

/// Is it true? `false`, 0, nothing in the list and what nobody told never count, unless `false` is just what is asked for.
fn met(condition: &Value, facts: &Map<String, Value>) -> bool {
    let args = &condition["args"];
    let all = args["of"].as_array().map_or(&[][..], Vec::as_slice);
    match text(condition, "op") {
        "any-of" => all.iter().any(|one| met(one, facts)),
        "all-of" => !all.is_empty() && all.iter().all(|one| met(one, facts)),
        "owner-readback" => {
            let Some(fact) = facts.get(text(args, "readback_ref")) else { return false };
            if let Some(least) = args["at_least"].as_f64() {
                return fact.as_f64().is_some_and(|number| number >= least);
            }
            if let Some(answers) = args["required_answer_values"].as_array() {
                return answers.contains(fact);
            }
            let there = fact.as_array().map_or(&[][..], Vec::as_slice);
            if let Some(wanted) = args["required_values_present"].as_array() {
                return !wanted.is_empty() && wanted.iter().all(|one| there.contains(one));
            }
            fact.as_bool() == Some(true) || fact.as_f64().is_some_and(|number| number > 0.0) || !there.is_empty()
        }
        // `tap-next`: no fact says that. The person clicks, and that ends the step.
        _ => false,
    }
}

/// These facts for a step that begins now: nothing was counted since.
fn as_it_begins(mut facts: Map<String, Value>) -> Map<String, Value> {
    facts.retain(|id, _| fact(id).is_some_and(|fact| fact["since"] != "step"));
    facts
}

/// Goes past the steps that are done. One that is true before it is shown is done too. None: the tour is over. `clicked`: the
/// person wants to go on, and that ends a step whatever it waits for.
fn go_on(mut tour: Running, mut facts: Map<String, Value>, mut clicked: bool) -> Option<Running> {
    while clicked || met(&tour.steps.get(tour.at)?["advance_condition"], &facts) {
        tour.at += 1;
        clicked = false;
        facts = as_it_begins(facts);
    }
    Some(tour)
}

/// What the app does now.
fn shown(tour: Option<&Running>) -> Value {
    match tour {
        Some(tour) => json!({ "ok": true, "over": false, "tour": tour.id, "step": tour.steps[tour.at], "last": tour.at + 1 == tour.steps.len() }),
        None => json!({ "ok": true, "over": true }),
    }
}

// The op

fn held(state: &ServiceState) -> MutexGuard<'_, Option<Running>> {
    state.tours.lock().unwrap_or_else(|e| e.into_inner())
}

/// The list as an AI reads it, with all it needs to write a tour. What it can send is written the way it is sent.
fn in_words(state: &ServiceState, client: Option<&str>) -> String {
    let (tours, problem) = list(state);
    let me = whose(state, client);
    let mut lines = vec!["The person's tours:".to_string()];
    lines.extend(tours.iter().map(|tour| {
        let by = match tour["by"].as_str() {
            None => "comes with xdive".to_string(),
            Some(_) if same(state, &me, text(tour, "whose")) => format!("yours, its id is {}", text(tour, "id")),
            Some(by) => format!("by {by}"),
        };
        format!("“{}”, {by}", text(tour, "title"))
    }));
    lines.extend(problem);
    lines.push("\nA step points at one of these, with target_ref. Leave act out where the person should do it themself:".to_string());
    lines.extend(words("things").iter().map(|thing| {
        let mut target = json!({ "from": "words", "in": thing["in"] });
        if let Some(query) = thing.get("query") {
            target["query"] = query.clone();
        }
        let act = match thing["cursor_may"].as_str() {
            Some("type") => r#" Your cursor can write there: act {"do":"type","text":"…"}."#,
            Some(_) => r#" Your cursor can press it: act {"do":"press"}."#,
            None => "",
        };
        format!("{target} {}{act}", text(thing, "says"))
    }));
    lines.push(r#"{"from":"cursor","query":"anyone"} An AI that is at work. Instead of anyone: friend, or the name of an AI."#.to_string());
    let keys: Vec<&str> = words("keys").iter().filter_map(Value::as_str).collect();
    lines.push(format!("Or it shows a shortcut of the person, with keys: {}.", keys.join(", ")));
    lines.push("\nA step ends when its advance_condition is true. If it is true already, the step is left out:".to_string());
    lines.push(r#"{"op":"tap-next"} The person clicks Go on. Not for a step with an act."#.to_string());
    let screen = words("things").iter().map(|thing| &thing["in"]).find(|name| is_a_screen(name));
    lines.extend(words("facts").iter().map(|fact| {
        let mut args = json!({ "readback_ref": fact["id"] });
        match text(fact, "is") {
            "number" => args["at_least"] = json!(1),
            "yes or no" => args["required_answer_values"] = json!([true]),
            _ => args["required_values_present"] = json!([screen]),
        }
        let since = if fact["since"] == "step" { " Counted from when the step begins." } else { "" };
        format!("{} {}{since}", json!({ "op": "owner-readback", "args": args }), text(fact, "says"))
    }));
    lines.push(r#"{"op":"any-of","args":{"of":[…]}} One of several conditions. all-of: all of them."#.to_string());
    lines.push(format!("\nOne step, as an example: {}", built_in()[0]["steps"][0]));
    lines.join("\n")
}

pub(crate) fn op(state: &ServiceState, req: &Map<String, Value>, client: Option<&str>) -> Result<Value, ServiceError> {
    let refuse = ServiceError::BadRequest;
    let ai = !crate::grants::resolve_user_session(state, client).may(crate::grants::Grant::RunTours);
    if client.is_some() && state.is_kicked_request(client, req) {
        return Err(ServiceError::Forbidden(crate::hub_ops::KICKED_REFUSAL_ERROR.to_string()));
    }
    if ai && ["start", "facts", "step", "go_on", "stop"].iter().any(|ask| req.contains_key(*ask)) {
        return Err(ServiceError::Forbidden(ONLY_THE_PERSON_STARTS.to_string()));
    }
    let (ask, along) = ASKS.into_iter().find(|(ask, _)| req.contains_key(*ask)).unwrap_or_default();
    if let Some(other) = req.keys().map(String::as_str).find(|field| *field != "op" && *field != ask && !along.contains(field)) {
        let takes = if ai { "xdive_tour takes save or remove, one at a time" } else { "`tour` takes save, remove, start with facts, facts with step and go_on, or stop, one at a time" };
        return Err(refuse(format!("Take `{other}` out: {takes}, or nothing for the list.")));
    }
    let mut running = held(state);
    let changed = match ask {
        "start" => {
            let facts = facts_in(req.get("facts")).map_err(refuse)?;
            let tour = list(state).0.into_iter().find(|tour| tour["id"] == req[ask]);
            let mut tour = tour.ok_or_else(|| ServiceError::NotFound(format!("Take an id from the list of tours: there is no {}.", req[ask])))?;
            let first = tour["entry_step"].take();
            let Value::Array(steps) = tour["steps"].take() else { return Err(ServiceError::Internal("The tour has no steps.".to_string())) };
            let at = steps.iter().position(|step| step["id"] == first).unwrap_or(0);
            *running = go_on(Running { id: text(&tour, "id").to_string(), steps, at }, as_it_begins(facts), false);
            return Ok(shown(running.as_ref()));
        }
        "facts" => {
            let mut facts = facts_in(req.get(ask)).map_err(refuse)?;
            let Some(about) = req.get("step").and_then(Value::as_str) else {
                return Err(refuse("Say with `step` which step the facts are about.".to_string()));
            };
            if let Some(tour) = running.take() {
                // Said for a step that is over by now: a second click on Go on, or a count that ended the last step.
                let in_time = tour.steps[tour.at]["id"] == about;
                if !in_time {
                    facts = as_it_begins(facts);
                }
                *running = go_on(tour, facts, in_time && req.get("go_on") == Some(&json!(true)));
            }
            return Ok(shown(running.as_ref()));
        }
        "stop" => {
            *running = None;
            return Ok(shown(None));
        }
        "save" => Some(save(state, &req[ask], client)?),
        "remove" => Some(remove(state, &req[ask], client)?),
        _ => None,
    };
    if changed.is_none() && ai {
        return Ok(Value::String(in_words(state, client)));
    }
    let (tours, problem) = list(state);
    if let Some(tour) = &changed {
        // Still held, so that the messages come in the order of the changes.
        state.broadcast_ws(&json!({ "type": CHANGED, "tours": tours, "problem": problem }));
        if ai {
            let (title, id) = (text(tour, "title"), text(tour, "id"));
            return Ok(Value::String(match (ask, tour["revision"].as_u64()) {
                ("remove", _) => format!("“{title}” is gone from the person's list."),
                (_, Some(1)) => format!("“{title}” is there. Only the person can start it, so tell them where: a right click on xdive's icon, then Tours. To change it or take it away, use its id: {id}."),
                _ => format!("“{title}” is changed. The person starts it with a right click on xdive's icon, then Tours."),
            }));
        }
    }
    Ok(json!({ "ok": true, "tours": tours, "problem": problem }))
}

#[cfg(test)]
mod tests;
