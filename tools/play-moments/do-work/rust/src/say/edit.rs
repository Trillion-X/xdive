//! One tapped thing changed, and the row checked again.

use serde_json::{json, Map, Value};

use crate::check::{self, Checked, Weight, ACTS};
use crate::data::Data;

use super::words::Words;

/// The row with the thing at `at` changed. `null` takes it out. `at` is names and places with dots between them,
/// `do.1.with.many`, and `+` is the place after the last one.
pub fn put(data: &Data, row: &Value, at: &str, value: &Value) -> Result<Checked, String> {
    let before = start(data, row)?;
    let mut row = before.clone();
    let parts = split(data, at);
    if at.is_empty() || parts.len() > 16 {
        return Err(nowhere(at));
    }
    let value = unslot(data, &parts, value);
    // An icon and a still are the first picture of the row until somebody picks another, so the check finds them anew.
    let first = before.as_object().map(check::first_picture);
    for name in ["icon", "still"] {
        if parts != [name] && first.as_ref() == before.get(name) {
            take_out(&mut row, &[name]);
        }
    }
    match (parts.as_slice(), &value) {
        // A tap is what counts when nothing is written, so putting it back writes nothing.
        (["when", "0"] | ["when", "0", "on"], Value::String(on)) if on == "tap" && row.get("when").is_none() => {}
        // The word of an event, put on the whole trigger. What another event brought does not fit a new one.
        ([.., "when" | "ends", _], Value::String(on)) | ([.., "when" | "ends", _, "on"], Value::String(on)) => {
            let trigger = if parts.last() == Some(&"on") { &parts[..parts.len() - 1] } else { &parts[..] };
            let list = trigger[..trigger.len() - 1].join(".");
            let new = place(&mut row, trigger, at)?;
            if new["on"] != json!(on) {
                if !new.is_object() {
                    *new = json!({});
                }
                if let Some(fields) = new.as_object_mut() {
                    fields.remove("if");
                    fields.insert("on".into(), json!(on));
                }
            }
            within(data, &mut row, &list)?;
        }
        // What is drawn in the moment's own colour stays in it.
        (["colour"], Value::String(new)) => {
            for part in ["do", "while"] {
                if let (Some(old), Some(drawn)) = (before["colour"].as_str(), row.get_mut(part)) {
                    recolour(drawn, old, new);
                }
            }
            row["colour"] = value.clone();
        }
        (_, Value::Null) => {
            take_out(&mut row, &parts);
            prune(&mut row, &parts);
        }
        _ => {
            *place(&mut row, &parts, at)? = value.clone();
            within(data, &mut row, &parts[..parts.len() - 1].join("."))?;
        }
    }
    name_the_new_picture(data, &before, &mut row, &parts, &value);
    finish(data, &before, row, at)
}

/// "Gold coins rain" is "Tacos rain" once there are tacos in place of the coins, and no coin is left anywhere.
fn name_the_new_picture(data: &Data, before: &Value, row: &mut Value, parts: &[&str], value: &Value) {
    let picture = |value: &Value| value.as_str().and_then(|word| word.strip_prefix("picture:")).map(str::to_string);
    let old = parts.iter().try_fold(before, |at, part| step_in(at, part)).and_then(picture);
    let (Some(old), Some(new), Some("play" | "start"), Some(words)) = (old, picture(value), parts.last().copied(), Words::of(data, "en")) else { return };
    let gone = json!(format!("picture:{old}"));
    if ["do", "while", "goodbye", "blanks"].iter().any(|part| holds(&row[*part], &gone)) {
        return;
    }
    for name in ["name", "words"] {
        if let Some(text) = row[name].as_str().map(|text| words.renamed(text, &old, &new)) {
            row[name] = json!(text);
        }
    }
}

fn holds(value: &Value, what: &Value) -> bool {
    match value {
        Value::Array(list) => list.iter().any(|one| holds(one, what)),
        Value::Object(fields) => fields.values().any(|one| holds(one, what)),
        value => value == what,
    }
}

/// Would `null` there change the row and leave a moment behind? Worked out from the row alone, which is quick.
pub(super) fn may_go(data: &Data, row: &Value, at: &str) -> bool {
    let parts = split(data, at);
    let mut after = row.clone();
    take_out(&mut after, &parts);
    prune(&mut after, &parts);
    // What the check writes back by itself is not taken out.
    let written_back = matches!((at, row[at].as_str()), ("who", Some("me")) | ("where", Some("screen"))) || is_usual(data, row, &parts);
    after != *row && !written_back && at != "words" && after["do"].as_array().is_some_and(|steps| !steps.is_empty())
}

/// “For 5 minutes” is what its event asks for when the row says nothing about it, so it would only come back.
fn is_usual(data: &Data, row: &Value, parts: &[&str]) -> bool {
    let Some(asks) = parts.iter().rposition(|part| *part == "if") else { return false };
    let trigger = parts[..asks].iter().try_fold(row, |at, part| step_in(at, part));
    let Some((trigger, fact)) = trigger.zip(parts.get(asks + 1)) else { return false };
    let usual = trigger["on"].as_str().and_then(|on| data.row("events", on)).and_then(|event| event["usual"].get(fact));
    usual.is_some_and(|usual| *usual == trigger["if"][fact])
}

/// Puts a step, or anything else of a list, after the thing at `after`. `after` that names a list adds at its end.
pub fn add(data: &Data, row: &Value, after: &str, step: &Value) -> Result<Checked, String> {
    let before = start(data, row)?;
    let mut row = before.clone();
    let after = if after.is_empty() { "do" } else { after };
    let mut parts: Vec<&str> = after.split('.').collect();
    if parts.len() > 16 {
        return Err(nowhere(after));
    }
    let behind = parts.last().and_then(|last| last.parse::<usize>().ok());
    if behind.is_some() || parts.last() == Some(&"+") {
        parts.pop();
    }
    let list = place(&mut row, &parts, after)?;
    if list.is_null() {
        *list = json!([]);
    }
    let Some(list) = list.as_array_mut() else { return Err(nowhere(after)) };
    let at = behind.map_or(list.len(), |behind| (behind + 1).min(list.len()));
    list.insert(at, step.clone());
    within(data, &mut row, &parts.join("."))?;
    finish(data, &before, row, after)
}

/// Takes out what is at `at`.
pub fn drop(data: &Data, row: &Value, at: &str) -> Result<Checked, String> {
    put(data, row, at, &Value::Null)
}

const NO_SUCH_FIELD: &str = "Nobody knows the field";

/// The names and places of a path. A setting may have a dot in its own name: `do.0.set.cursor.size`.
fn split<'a>(data: &Data, at: &'a str) -> Vec<&'a str> {
    let mut parts: Vec<&str> = at.split('.').collect();
    let Some(set) = parts.iter().position(|part| *part == "set") else { return parts };
    let long = |parts: &[&str]| parts.iter().map(|part| part.len() + 1).sum::<usize>();
    let from = long(&parts[..=set]);
    for end in (set + 2..=parts.len()).rev() {
        let name = &at[from..from + long(&parts[set + 1..end]) - 1];
        if let Some(rule) = data.row("settings", name) {
            parts.splice(set + 1..end, [name]);
            // What comes after it is one name, which may have dots of its own.
            let who = from + name.len() + 1;
            if rule["each"] == true && rule["kind"] != "motions" && who < at.len() {
                parts.splice(set + 2.., [&at[who..]]);
            }
            break;
        }
    }
    parts
}

fn start(data: &Data, row: &Value) -> Result<Value, String> {
    let checked = check::check(data, row);
    if checked.row.is_object() {
        Ok(checked.row)
    } else {
        Err(checked.problems.first().map_or_else(|| "That is not a moment.".into(), |problem| problem.words.clone()))
    }
}

/// `before`: the row as it was. A path that makes up a field of its own is a path to nothing.
fn finish(data: &Data, before: &Value, row: Value, at: &str) -> Result<Checked, String> {
    let checked = check::check(data, &row);
    let made_up = |checked: &Checked| checked.problems.iter().filter(|problem| problem.words.starts_with(NO_SUCH_FIELD)).count();
    if made_up(&checked) > 0 && made_up(&checked) > made_up(&check::check(data, before)) {
        return Err(nowhere(at));
    }
    match checked.problems.iter().find(|problem| problem.weight == Weight::Stops) {
        Some(problem) => Err(problem.words.clone()),
        None => Ok(checked),
    }
}

/// The check would quietly leave off what is one too many. Here somebody is asking, so say it.
fn within(data: &Data, row: &mut Value, list: &str) -> Result<(), String> {
    let parts: Vec<&str> = list.split('.').collect();
    let Some(name) = parts.last() else { return Ok(()) };
    let limit = match *name {
        "do" if parts.contains(&"pick") || parts.first() == Some(&"do") || parts.first() == Some(&"while") => "do",
        "when" | "ends" | "while" | "pick" => *name,
        _ => return Ok(()),
    };
    let long = parts.iter().try_fold(&*row, |at, part| step_in(at, part)).and_then(Value::as_array).map_or(0, Vec::len);
    let most = data.most(limit);
    if long as f64 > most {
        return Err(format!("There is room for {most} of these, not more."));
    }
    Ok(())
}

fn step_in<'v>(at: &'v Value, part: &str) -> Option<&'v Value> {
    match at {
        Value::Array(list) => list.get(part.parse::<usize>().ok()?),
        at => at.get(part),
    }
}

/// The place a path names, made if it is not there yet.
fn place<'v>(row: &'v mut Value, parts: &[&str], whole: &str) -> Result<&'v mut Value, String> {
    let mut at = row;
    for part in parts {
        let number = if *part == "+" { at.as_array().map(Vec::len).or(Some(0)) } else { part.parse::<usize>().ok() };
        if at.is_null() {
            *at = if number.is_some() { json!([]) } else { json!({}) };
        }
        at = match at {
            Value::Array(list) => {
                let number = number.filter(|number| *number <= list.len()).ok_or_else(|| nowhere(whole))?;
                if number == list.len() {
                    list.push(Value::Null);
                }
                &mut list[number]
            }
            Value::Object(fields) => fields.entry((*part).to_string()).or_insert(Value::Null),
            _ => return Err(nowhere(whole)),
        };
    }
    Ok(at)
}

fn find<'v>(row: &'v mut Value, parts: &[&str]) -> Option<&'v mut Value> {
    parts.iter().try_fold(row, |at, part| match at {
        Value::Array(list) => list.get_mut(part.parse::<usize>().ok()?),
        at => at.get_mut(*part),
    })
}

fn take_out(row: &mut Value, parts: &[&str]) {
    let Some((last, before)) = parts.split_last() else { return };
    match find(row, before) {
        Some(Value::Array(list)) => {
            if let Some(number) = last.parse::<usize>().ok().filter(|number| *number < list.len()) {
                list.remove(number);
            }
        }
        Some(Value::Object(fields)) => {
            fields.remove(*last);
        }
        _ => {}
    }
}

/// Everything in there that is drawn in the one colour is drawn in the other.
fn recolour(drawn: &mut Value, old: &str, new: &str) {
    match drawn {
        Value::Array(list) => list.iter_mut().for_each(|one| recolour(one, old, new)),
        Value::Object(fields) => fields.iter_mut().for_each(|(name, one)| match one {
            Value::String(colour) if name == "colour" && colour.eq_ignore_ascii_case(old) => *colour = new.into(),
            one => recolour(one, old, new),
        }),
        _ => {}
    }
}

/// What is left empty goes too: a `with` with nothing in it, and a step that no longer does anything.
fn prune(row: &mut Value, parts: &[&str]) {
    // A box of the row with nothing written in it is still a box.
    let kept = if parts.first() == Some(&"count") { 2 } else { 0 };
    for end in (kept + 1..parts.len()).rev() {
        let at = &parts[..end];
        let is_step = at.len() >= 2 && at[at.len() - 2] == "do" && at[at.len() - 1].parse::<usize>().is_ok();
        let gone = match find(row, at) {
            Some(Value::Object(fields)) => fields.is_empty() || (is_step && !does_something(fields)),
            // The list of steps stays, so the check can say that one is needed.
            Some(Value::Array(list)) => list.is_empty() && at.last() != Some(&"do"),
            _ => false,
        };
        if gone {
            take_out(row, at);
        }
    }
}

fn does_something(step: &Map<String, Value>) -> bool {
    ACTS.iter().any(|act| step.contains_key(*act))
}

/// "Thank you, ‹their name›" is written with its curly brackets again, however the person typed around it.
fn unslot(data: &Data, parts: &[&str], value: &Value) -> Value {
    let Value::String(text) = value else { return value.clone() };
    if !text.contains('‹') || !matches!(parts.last(), Some(&"text") | Some(&"name")) {
        return value.clone();
    }
    let mut out = text.clone();
    for lang in data.table("sentences").into_iter().flatten().map(|(_, lang)| lang) {
        let slot = lang["slot"].as_str().unwrap_or("‹{x}›");
        for (name, words) in lang["names"].as_object().into_iter().flatten() {
            if let Some(words) = words.as_str() {
                out = out.replace(&slot.replace("{x}", words), &format!("{{{name}}}"));
            }
        }
    }
    // A box or a blank of this row is called by its own name.
    Value::String(out.replace('‹', "{").replace('›', "}"))
}

fn nowhere(at: &str) -> String {
    format!("There is nothing to change at “{at}”.")
}
