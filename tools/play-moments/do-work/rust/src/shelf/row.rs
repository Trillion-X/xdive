//! What the shelf needs to know about a row, read once. `check` judges the row, the shelf only notes what it says.

use serde_json::{Map, Value};

use super::limits::Limits;
use crate::check::{check, every_step};
use crate::data::Data;
use crate::needs::{self, Does};

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Quiet {
    Later,
    Skip,
    Words,
    Play,
}

#[derive(Clone, Copy)]
pub(super) enum Per {
    Hour,
    Day,
    Ever,
}

#[derive(Clone)]
pub(super) struct Trigger {
    pub on: String,
    pub wanted: Option<Value>,
    /// The `many` of its `if`, when the row gathers.
    pub many: Option<Value>,
    pub nth: u64,
}

/// Every step a row could run, also those of the moments it plays, as deep as moments may sit in each other.
/// `inside` says the step is another moment's.
pub(super) fn every_step_deep(data: &Data, row: &Value, deep: usize, see: &mut dyn FnMut(&Map<String, Value>, bool)) {
    let Some(fields) = row.as_object() else { return };
    every_step(fields, &mut |step| see(step, deep > 1));
    every_moment_deep(data, row, deep, &mut |row| {
        if let Some(fields) = row.as_object() {
            every_step(fields, &mut |step| see(step, true));
        }
    });
}

/// What a step of this row plays. A blank may say it.
pub(super) fn played_by<'a>(row: &'a Value, step: &'a Map<String, Value>) -> Option<&'a str> {
    let play = step.get("play")?.as_str()?;
    let blank = play.strip_prefix('{').and_then(|name| name.strip_suffix('}'));
    Some(blank.and_then(|name| row["blanks"][name]["start"].as_str()).unwrap_or(play))
}

/// Every moment that plays in this one, as deep as they may sit in each other.
pub(super) fn every_moment_deep(data: &Data, row: &Value, deep: usize, see: &mut dyn FnMut(&Value)) {
    let Some(fields) = row.as_object() else { return };
    let mut played = Vec::new();
    every_step(fields, &mut |step| played.extend(played_by(row, step).and_then(|play| play.strip_prefix("moment:")).map(str::to_string)));
    if deep < data.most("nest") as usize {
        for name in played {
            if let Some(row) = data.row("moments", &name) {
                see(row);
                every_moment_deep(data, row, deep + 1, see);
            }
        }
    }
}

#[derive(Clone)]
pub(super) struct Row {
    pub id: String,
    /// Who made it. Empty for the person's own.
    pub by: String,
    pub value: Value,
    pub words: String,
    pub when: Vec<Trigger>,
    pub loud: f64,
    pub quiet: Quiet,
    pub gather: i64,
    pub rest: i64,
    pub times: i64,
    pub per: Per,
    pub line: Option<u8>,
    pub lasts: Option<i64>,
    /// Everything it could do, at its worst.
    pub does: Does,
    pub covers_screen: bool,
    /// Words this row may tell, and how late in its run.
    pub tells: Vec<String>,
    pub tells_late: i64,
}

/// A thing wider than `short_of_screen` counts as the whole screen. No row when `check` says it can't be saved.
pub(super) fn read(data: &Data, limits: &Limits, short_of_screen: f64, given: &Value) -> (Option<Row>, Vec<Value>) {
    let checked = check(data, given);
    let problems: Vec<Value> = checked.problems.iter().map(|problem| problem.to_value()).collect();
    if !checked.is_whole() {
        return (None, problems);
    }
    let value = checked.row;
    let how = &value["how"];
    let lasts = checked.lasts.map(|ms| ms as i64);
    let when = value["when"].as_array().into_iter().flatten().filter_map(|trigger| {
        let on = trigger["on"].as_str()?.to_lowercase();
        let mut wanted = trigger.get("if").cloned();
        let many = wanted.as_mut().filter(|_| how["gather"].as_i64() > Some(0)).and_then(|wanted| wanted.as_object_mut()?.remove("many"));
        Some(Trigger { on, wanted, many, nth: trigger["nth"].as_u64().unwrap_or(1) })
    });
    let mut tells = Vec::new();
    let mut tells_late = 0;
    // Told at some point of the run, when nobody can say exactly when.
    let mut any_time = false;
    every_step_deep(data, &value, 1, &mut |step, inside| {
        if let Some(word) = step.get("tell").and_then(Value::as_str) {
            tells.push(word.to_lowercase());
            any_time |= inside;
            let at = step.get("at").and_then(Value::as_i64).unwrap_or(0);
            let goes_on = if step.contains_key("every") { step.get("for").and_then(Value::as_i64).unwrap_or(limits.line_most_ms) } else { 0 };
            tells_late = tells_late.max(at.saturating_add(goes_on));
        }
    });
    // What is told from inside a `while` or a `pick` may come at any point of the run.
    any_time |= value.get("while").is_some() || value["do"].as_array().is_some_and(|steps| steps.iter().any(|step| step.get("pick").is_some()));
    if !tells.is_empty() && any_time {
        tells_late = tells_late.max(lasts.unwrap_or(limits.line_most_ms));
    }
    let does = needs::does(data, &value);
    let row = Row {
        id: value["id"].as_str().unwrap_or("moment").into(),
        by: value["from"]["by"].as_str().filter(|by| !by.eq_ignore_ascii_case("you")).unwrap_or_default().into(),
        words: value["words"].as_str().unwrap_or_default().into(),
        when: when.collect(),
        loud: how["loud"].as_f64().unwrap_or(limits.loud),
        quiet: match how["quiet"].as_str().unwrap_or(&limits.quiet) {
            "play" => Quiet::Play,
            "skip" => Quiet::Skip,
            "words" => Quiet::Words,
            _ => Quiet::Later,
        },
        gather: how["gather"].as_i64().unwrap_or(0),
        rest: how["rest"].as_i64().unwrap_or(limits.rest_ms),
        times: how["most"]["times"].as_i64().unwrap_or(limits.most_times),
        per: match how["most"]["per"].as_str().unwrap_or(&limits.most_per) {
            "ever" => Per::Ever,
            "day" => Per::Day,
            _ => Per::Hour,
        },
        line: how["line"].as_u64().map(|size| size.clamp(1, 9) as u8),
        lasts,
        covers_screen: does.draws && does.size > short_of_screen,
        does,
        tells,
        tells_late,
        value,
    };
    (Some(row), problems)
}
