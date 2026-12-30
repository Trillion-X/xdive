//! From plain words to a row, with an AI the person already has. No key of ours, and nothing leaves their own accounts.

use super::{Asker, Moments};
use crate::state::{now_unix_ms, ServiceError, ServiceState};
use play_moments::keeper::Writing;
use serde_json::{json, Value};
use std::time::Duration;

const FORMAT: &str = include_str!("../../../../tools/play-moments/THE-FORMAT.md");
const PATIENCE: Duration = Duration::from_secs(90);

/// Is it said in words what the row should be? An AI that sends what to do is taken at that, whatever it says beside it.
pub fn is_in_words(op: &str, ask: &Value, by_an_ai: bool) -> bool {
    let has = |names: &[&str]| names.iter().any(|name| !ask[*name].is_null());
    match op {
        "moments_make" => !ask["row"].is_object(),
        "moments_change" => ask["words"].is_string() && !(by_an_ai && has(&["row", "put", "add", "drop", "blanks", "on", "undo"])),
        _ => false,
    }
}

/// It takes an AI some seconds: the row comes as `moment:made`, or right here with `wait`. An AI that asks gets all it needs
/// to write the row itself.
pub fn write(state: &ServiceState, op: &str, ask: &Value, ai: Option<&Asker>) -> Result<Value, ServiceError> {
    let moments = state.moments();
    let (letter, closest) = moments.lock().keeper.letter(op, ask, FORMAT, ai).map_err(super::refused)?;
    if ai.is_some() {
        return Ok(json!({ "ok": true, "closest": closest, "letter": letter }));
    }
    let making = format!("making-{:x}", now_unix_ms());
    let answer = json!({ "ok": true, "making": making, "closest": closest });
    // One that is changed stays the one it is.
    let id = [&ask["id"], &ask["row"]["id"]].into_iter().find_map(Value::as_str).map(str::to_string);
    let make = move |state: &ServiceState| ask_for_a_row(state.moments(), Writing::new(letter), &making, id.as_deref());
    let Some(service) = moments.service.get().filter(|_| ask["wait"] != true).cloned() else {
        let mut made = make(state);
        made["closest"] = json!(closest);
        return Ok(made);
    };
    let started = std::thread::Builder::new().name("xdive-moment-maker".into()).spawn(move || {
        let Some(state) = service.upgrade() else { return };
        let mut made = make(&state);
        made["type"] = json!("moment:made");
        state.broadcast_ws(&made);
    });
    started.map_err(|why| ServiceError::Internal(why.to_string()))?;
    Ok(answer)
}

/// The programs that answer once: what to run, and the AI's name.
pub(super) fn that_answer_once(catalog: &[Value]) -> Vec<(Vec<String>, String)> {
    let words = |argv: &Vec<Value>| argv.iter().filter_map(|word| Some(word.as_str()?.to_string())).collect();
    catalog.iter().filter_map(|row| Some((words(row["answer_cmd"].as_array()?), row["name"].as_str().unwrap_or("An AI").to_string()))).collect()
}

fn ask_for_a_row(moments: &Moments, mut writing: Writing, making: &str, id: Option<&str>) -> Value {
    let mut their_ai = their_ai();
    loop {
        // Nothing is locked while the AI thinks.
        let said = their_ai(writing.ask());
        let keeper = &mut moments.lock().keeper;
        match writing.answered(keeper.data(), said.as_ref().map(|(answer, by)| (answer.as_str(), by.as_str()))) {
            None => {}
            Some(Ok((row, by))) => return keeper.wrote(making, row, &by, id),
            Some(Err(words)) => return json!({ "ok": false, "making": making, "words": words }),
        }
    }
}

/// The person's own AI programs first: the ones with an `answer_cmd` in `agent-harnesses.json`, which answer once, with no
/// tools and without keeping the chat. Gives the answer, and who gave it.
fn their_ai() -> impl FnMut(&str) -> Option<(String, String)> {
    let (rules, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
    let path = crate::wake::search_path(None, &rules);
    let mut programs = that_answer_once(&catalog);
    move |letter| {
        // One that can't answer isn't asked again.
        while ServiceState::may_look_at_this_computer() && !programs.is_empty() {
            let answer = crate::wake::run_subprocess_once(&programs[0].0, Some(letter), PATIENCE, Some(&path), None);
            if answer.exit_code == Some(0) && !answer.stdout.trim().is_empty() {
                return Some((answer.stdout, programs[0].1.clone()));
            }
            programs.remove(0);
        }
        None
    }
}
