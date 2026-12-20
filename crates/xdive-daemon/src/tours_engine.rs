//! Native arm64 Rust Guided-Tours state machine & Proactive Next-Step approval/put gate.
//!
//! Single authority mirroring `tools/guided-tours/do-work/tours.mjs` + `tour.mjs` and the pure
//! human-approval & put-request functions of `tools/proactive-next-step/do-work/proactive-next-step.mjs`
//! with zero Node subprocess spawns and zero extra Cargo dependencies.

use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashSet};

// ------------------------------------------------------------------ JS encodeURIComponent

fn encode_uri_component(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for b in input.as_bytes() {
        let keep = b.is_ascii_alphanumeric()
            || matches!(b, b'-' | b'_' | b'.' | b'!' | b'~' | b'*' | b'\'' | b'(' | b')');
        if keep {
            out.push(*b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

// ------------------------------------------------------------------ Tour Validation & Cursor

fn validate_tour(value: &Value) -> Result<&Map<String, Value>, String> {
    let err_msg = "tour must be the tour record: an object with entry_step (text) and steps (a list of objects with an id).";
    let Some(obj) = value.as_object() else {
        return Err(err_msg.to_string());
    };
    let Some(entry_step) = obj.get("entry_step").and_then(|v| v.as_str()) else {
        return Err(err_msg.to_string());
    };
    let Some(steps) = obj.get("steps").and_then(|v| v.as_array()) else {
        return Err(err_msg.to_string());
    };
    if !steps.iter().all(|s| {
        s.as_object()
            .and_then(|m| m.get("id"))
            .and_then(|id| id.as_str())
            .is_some()
    }) {
        return Err(err_msg.to_string());
    }
    let has_entry = steps
        .iter()
        .any(|s| s.get("id").and_then(|v| v.as_str()) == Some(entry_step));
    if !has_entry {
        return Err(format!("tour has no step {entry_step}, which is its entry_step."));
    }
    Ok(obj)
}

#[derive(Debug, Clone)]
struct Cursor {
    current_step_id: String,
    history: Vec<String>,
    status: String,
}

impl Cursor {
    fn to_json(&self) -> Value {
        json!({
            "current_step_id": self.current_step_id,
            "history": self.history,
            "status": self.status,
        })
    }
}

fn read_cursor(value: &Value) -> Result<Cursor, String> {
    let err_msg = "cursor must be the one this tool returned: { current_step_id, history, status }.";
    let Some(obj) = value.as_object() else {
        return Err(err_msg.to_string());
    };
    let Some(current_step_id) = obj.get("current_step_id").and_then(|v| v.as_str()) else {
        return Err(err_msg.to_string());
    };
    let Some(status) = obj.get("status").and_then(|v| v.as_str()) else {
        return Err(err_msg.to_string());
    };
    if status != "active" && status != "complete" {
        return Err(err_msg.to_string());
    }
    let Some(hist_arr) = obj.get("history").and_then(|v| v.as_array()) else {
        return Err(err_msg.to_string());
    };
    let mut history = Vec::with_capacity(hist_arr.len());
    for item in hist_arr {
        let Some(s) = item.as_str() else {
            return Err(err_msg.to_string());
        };
        history.push(s.to_string());
    }
    Ok(Cursor {
        current_step_id: current_step_id.to_string(),
        history,
        status: status.to_string(),
    })
}

fn index_of_step(steps: &[Value], id: &str) -> Option<usize> {
    steps
        .iter()
        .position(|s| s.get("id").and_then(|v| v.as_str()) == Some(id))
}

fn current_step(steps: &[Value], cursor: &Cursor) -> Value {
    steps
        .iter()
        .find(|s| s.get("id").and_then(|v| v.as_str()) == Some(cursor.current_step_id.as_str()))
        .cloned()
        .unwrap_or(Value::Null)
}

fn resolve_branch(step: &Value, answer: Option<&Value>, ordered_next: Option<String>) -> Option<String> {
    let Some(map) = step.get("branch_map").and_then(|v| v.as_object()) else {
        return ordered_next;
    };
    if let Some(ans_val) = answer.filter(|v| !v.is_null()) {
        let key = match ans_val {
            Value::String(s) => s.clone(),
            Value::Bool(b) => b.to_string(),
            Value::Number(n) => n.to_string(),
            other => other.to_string(),
        };
        if let Some(by_answer) = map.get("by_answer").and_then(|v| v.as_object()) {
            if let Some(target) = by_answer.get(&key) {
                return target.as_str().map(String::from);
            }
        }
    }
    if let Some(def) = map.get("default_next") {
        return def.as_str().map(String::from);
    }
    ordered_next
}

/// Native Rust port of `guided-tours` `step` verb (`start`, `restart`, `advance`, `back`, `jump`).
pub fn step_tour(
    tour: &Value,
    action: &str,
    cursor_in: Option<&Value>,
    answer: Option<&Value>,
    step_id: Option<&str>,
) -> Result<Value, String> {
    let tour_obj = validate_tour(tour)?;
    let steps = tour_obj["steps"].as_array().unwrap();
    let entry_step = tour_obj["entry_step"].as_str().unwrap();

    if !matches!(action, "start" | "restart" | "advance" | "back" | "jump") {
        return Err(format!(
            "action must be start, restart, advance, back or jump, not {action}."
        ));
    }

    let needs_cursor = !matches!(action, "start" | "restart");
    let next_cursor = if !needs_cursor {
        Cursor {
            current_step_id: entry_step.to_string(),
            history: Vec::new(),
            status: "active".to_string(),
        }
    } else {
        let raw_cursor = cursor_in.ok_or_else(|| {
            format!("{action} needs the cursor from the last answer.")
        })?;
        let cursor = read_cursor(raw_cursor)?;
        match action {
            "advance" => {
                if cursor.status == "complete" {
                    cursor
                } else {
                    match index_of_step(steps, &cursor.current_step_id) {
                        None => Cursor {
                            status: "complete".to_string(),
                            ..cursor
                        },
                        Some(idx) => {
                            let step = &steps[idx];
                            let ordered_next = steps
                                .get(idx + 1)
                                .and_then(|s| s.get("id"))
                                .and_then(|v| v.as_str())
                                .map(String::from);
                            match resolve_branch(step, answer, ordered_next) {
                                Some(next_id) if index_of_step(steps, &next_id).is_some() => {
                                    let mut hist = cursor.history.clone();
                                    hist.push(cursor.current_step_id.clone());
                                    Cursor {
                                        current_step_id: next_id,
                                        history: hist,
                                        status: "active".to_string(),
                                    }
                                }
                                _ => Cursor {
                                    status: "complete".to_string(),
                                    ..cursor
                                },
                            }
                        }
                    }
                }
            }
            "back" => {
                if cursor.history.is_empty() {
                    cursor
                } else {
                    let mut hist = cursor.history.clone();
                    let prev = hist.pop().unwrap();
                    Cursor {
                        current_step_id: prev,
                        history: hist,
                        status: "active".to_string(),
                    }
                }
            }
            "jump" => {
                let target = step_id
                    .ok_or_else(|| "jump needs step_id, the step to go to.".to_string())?;
                if index_of_step(steps, target).is_none() {
                    cursor
                } else {
                    let mut hist = cursor.history.clone();
                    hist.push(cursor.current_step_id.clone());
                    Cursor {
                        current_step_id: target.to_string(),
                        history: hist,
                        status: "active".to_string(),
                    }
                }
            }
            _ => unreachable!(),
        }
    };

    let finished = next_cursor.status == "complete";
    let step_val = current_step(steps, &next_cursor);
    Ok(json!({
        "cursor": next_cursor.to_json(),
        "step": step_val,
        "finished": finished,
    }))
}

// ------------------------------------------------------------------ Advance Conditions

fn finite_or(val: Option<&Value>, fallback: f64) -> f64 {
    val.and_then(|v| v.as_f64())
        .filter(|n| n.is_finite())
        .unwrap_or(fallback)
}

fn readback_value_satisfied(value: Option<&Value>, args: &Map<String, Value>) -> bool {
    let Some(val) = value else {
        return false;
    };
    if val.is_null() {
        return false;
    }
    if let Some(req_vals) = args
        .get("required_values_present")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
    {
        let Some(arr) = val.as_array() else {
            return false;
        };
        return req_vals.iter().all(|req| arr.contains(req));
    }
    if args.get("required_nonempty").and_then(|v| v.as_bool()) == Some(true) {
        return match val {
            Value::Array(a) => !a.is_empty(),
            Value::String(s) => !s.trim().is_empty(),
            _ => true,
        };
    }
    let accepted = args
        .get("required_answer_values")
        .and_then(|v| v.as_array())
        .or_else(|| args.get("accepted_states").and_then(|v| v.as_array()));
    if let Some(acc) = accepted.filter(|a| !a.is_empty()) {
        return acc.contains(val);
    }
    if let Some(req_states) = args
        .get("required_states")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
    {
        let state = if let Some(obj) = val.as_object() {
            obj.get("visible_state")
                .filter(|v| !v.is_null())
                .or_else(|| obj.get("owner_state"))
                .unwrap_or(&Value::Null)
        } else {
            val
        };
        return req_states.contains(state);
    }
    true
}

fn readback_satisfied(args: &Map<String, Value>, signals: &Map<String, Value>) -> bool {
    let Some(readbacks) = signals.get("owner_readbacks").and_then(|v| v.as_object()) else {
        return false;
    };
    let refs: Vec<&str> = ["readback_ref", "answer_fact_ref", "objective_answer_ref"]
        .iter()
        .filter_map(|k| args.get(*k).and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
        .collect();
    !refs.is_empty()
        && refs
            .iter()
            .all(|r| readback_value_satisfied(readbacks.get(*r), args))
}

fn eval_condition(condition: &Value, signals: &Map<String, Value>) -> bool {
    let Some(cond_obj) = condition.as_object() else {
        return false;
    };
    let Some(op) = cond_obj.get("op").and_then(|v| v.as_str()) else {
        return false;
    };
    let empty = Map::new();
    let args = cond_obj
        .get("args")
        .and_then(|v| v.as_object())
        .unwrap_or(&empty);

    match op {
        "tap-next" => signals.get("next_tapped").and_then(|v| v.as_bool()) == Some(true),
        "target-interacted" => {
            signals.get("target_interacted").and_then(|v| v.as_bool()) == Some(true)
        }
        "answer-given" => signals
            .get("answer")
            .and_then(|v| v.as_str())
            .map(|s| !s.is_empty())
            .unwrap_or(false),
        "media-watched" => {
            finite_or(signals.get("media_ratio"), 0.0) >= finite_or(args.get("min_ratio"), 1.0)
        }
        "timeout" => finite_or(signals.get("elapsed_ms"), 0.0) >= finite_or(args.get("ms"), 0.0),
        "surface-completed" => {
            let Some(want) = args.get("completion_ref").and_then(|v| v.as_str()) else {
                return false;
            };
            signals
                .get("surface_completion_refs")
                .and_then(|v| v.as_array())
                .map(|arr| arr.iter().any(|x| x.as_str() == Some(want)))
                .unwrap_or(false)
        }
        "all-of" => {
            let children: Vec<&Value> = args
                .get("of")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter(|c| c.get("op").and_then(|v| v.as_str()).is_some())
                        .collect()
                })
                .unwrap_or_default();
            !children.is_empty() && children.iter().all(|c| eval_condition(c, signals))
        }
        "any-of" => {
            let children: Vec<&Value> = args
                .get("of")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter(|c| c.get("op").and_then(|v| v.as_str()).is_some())
                        .collect()
                })
                .unwrap_or_default();
            children.iter().any(|c| eval_condition(c, signals))
        }
        "owner-readback" => readback_satisfied(args, signals),
        _ => false,
    }
}

/// Native Rust port of `guided-tours` `may-advance` verb.
pub fn may_advance(condition: &Value, signals: &Value) -> Result<bool, String> {
    if condition
        .as_object()
        .and_then(|m| m.get("op"))
        .and_then(|v| v.as_str())
        .is_none()
    {
        return Err("condition must be an object with an op.".to_string());
    }
    let empty = Map::new();
    let sig_map = signals.as_object().unwrap_or(&empty);
    Ok(eval_condition(condition, sig_map))
}

// ------------------------------------------------------------------ Triggers & Fold

fn object_of(val: &Value) -> Option<Map<String, Value>> {
    match val {
        Value::Object(m) => Some(m.clone()),
        Value::String(s) => serde_json::from_str::<Value>(s)
            .ok()
            .and_then(|v| v.as_object().cloned()),
        _ => None,
    }
}

fn is_tour_row(row: &Map<String, Value>) -> bool {
    row.get("kind").and_then(|v| v.as_str()) == Some("walkthrough-definition")
        && row.get("id").and_then(|v| v.as_str()).is_some()
        && row.get("entry_step").and_then(|v| v.as_str()).is_some()
        && row
            .get("steps")
            .and_then(|v| v.as_array())
            .map(|steps| {
                steps
                    .iter()
                    .all(|s| s.get("id").and_then(|v| v.as_str()).is_some())
            })
            .unwrap_or(false)
}

fn fold_tours(records: &[Value]) -> BTreeMap<String, Map<String, Value>> {
    let mut tours: BTreeMap<String, Map<String, Value>> = BTreeMap::new();
    for rec in records {
        let candidate = rec
            .get("value_json")
            .filter(|v| !v.is_null())
            .or_else(|| rec.get("payload").filter(|v| !v.is_null()))
            .unwrap_or(rec);
        let Some(mut row) = object_of(candidate) else {
            continue;
        };
        let Some(id) = row.get("id").and_then(|v| v.as_str()).map(String::from) else {
            continue;
        };
        if row.get("status").and_then(|v| v.as_str()) == Some("deleted") {
            tours.remove(&id);
        } else if is_tour_row(&row) {
            if !row.get("triggers").map(|v| v.is_array()).unwrap_or(false) {
                row.insert("triggers".to_string(), Value::Array(Vec::new()));
            }
            tours.insert(id, row);
        }
    }
    tours
}

fn event_matches_trigger(trigger: &Value, event: &Map<String, Value>) -> bool {
    let Some(on_event) = trigger.get("on_event").and_then(|v| v.as_object()) else {
        return false;
    };
    if on_event.get("event_kind") != event.get("event_kind") {
        return false;
    }
    if let Some(m) = on_event.get("match").and_then(|v| v.as_object()) {
        for (k, expected) in m {
            if event.get(k) != Some(expected) {
                return false;
            }
        }
    }
    true
}

fn suppression_key_for_event(trigger: &Value, event: &Map<String, Value>) -> Option<String> {
    let once_key = trigger.get("once_key").and_then(|v| v.as_str())?;
    let fields: Vec<&str> = trigger
        .get("once_key_fields")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|x| x.as_str().filter(|s| !s.trim().is_empty()))
                .collect()
        })
        .unwrap_or_default();
    if fields.is_empty() {
        return Some(once_key.to_string());
    }
    let mut parts = Vec::with_capacity(fields.len());
    for field in fields {
        let encoded = match event.get(field) {
            None | Some(Value::Null) => "__missing__".to_string(),
            Some(Value::String(s)) => encode_uri_component(s),
            Some(other) => {
                let s = serde_json::to_string(other).unwrap_or_default();
                encode_uri_component(&s)
            }
        };
        parts.push(format!("{}={encoded}", encode_uri_component(field)));
    }
    Some(format!("{once_key}::{}", parts.join("::")))
}

fn select_trigger(
    triggers: &[Value],
    event: &Map<String, Value>,
    consumed: &HashSet<String>,
) -> Option<Value> {
    for trig in triggers {
        if !event_matches_trigger(trig, event) {
            continue;
        }
        let key = suppression_key_for_event(trig, event);
        if let Some(ref k) = key {
            if consumed.contains(k) {
                continue;
            }
        }
        let orig_key = trig.get("once_key").and_then(|v| v.as_str());
        if key.as_deref() == orig_key {
            return Some(trig.clone());
        }
        let mut out = trig.as_object().cloned().unwrap_or_default();
        if let Some(k) = key {
            out.insert("once_key".to_string(), Value::String(k));
        } else {
            out.remove("once_key");
        }
        return Some(Value::Object(out));
    }
    None
}

/// Native Rust port of `guided-tours` `find` verb.
pub fn find_tour(
    records: &Value,
    event: &Value,
    consumed_keys: &HashSet<String>,
) -> Result<Value, String> {
    let Some(event_obj) = event.as_object() else {
        return Err("event must be an object with an event_kind.".to_string());
    };
    if event_obj.get("event_kind").and_then(|v| v.as_str()).is_none() {
        return Err("event must be an object with an event_kind.".to_string());
    }
    let Some(arr) = records.as_array() else {
        return Err("tours must be the list of tour records, in the order they were written.".to_string());
    };
    let folded = fold_tours(arr);
    for (id, tour) in &folded {
        let triggers = tour
            .get("triggers")
            .and_then(|v| v.as_array())
            .map(|a| a.as_slice())
            .unwrap_or(&[]);
        if let Some(trig) = select_trigger(triggers, event_obj, consumed_keys) {
            let supp = trig.get("once_key").cloned().unwrap_or(Value::Null);
            return Ok(json!({
                "tour_id": id,
                "trigger": trig,
                "suppression_key": supp,
            }));
        }
    }
    Ok(json!({
        "tour_id": Value::Null,
        "trigger": Value::Null,
        "suppression_key": Value::Null,
    }))
}

/// Native Rust port of `guided-tours` `start-event` verb.
pub fn start_event_for_tour(records: &Value, tour_id: &str) -> Result<Value, String> {
    let Some(arr) = records.as_array() else {
        return Err("tours must be the list of tour records, in the order they were written.".to_string());
    };
    let folded = fold_tours(arr);
    let Some(tour) = folded.get(tour_id) else {
        return Err(format!("no tour {tour_id} among the tours given."));
    };
    let triggers = tour
        .get("triggers")
        .and_then(|v| v.as_array())
        .map(|a| a.as_slice())
        .unwrap_or(&[]);
    let mut ranked: Vec<(usize, usize, &Value)> = Vec::new();
    for (idx, trig) in triggers.iter().enumerate() {
        let empty = Map::new();
        let m = trig
            .get("on_event")
            .and_then(|v| v.get("match"))
            .and_then(|v| v.as_object())
            .unwrap_or(&empty);
        if let Some(wid) = m.get("walkthrough_id").and_then(|v| v.as_str()) {
            if wid != tour_id {
                continue;
            }
        }
        let r1 = if trig.get("once_key").is_none() || trig.get("once_key") == Some(&Value::Null) {
            0
        } else {
            2
        };
        let r2 = if m.get("walkthrough_id").and_then(|v| v.as_str()) == Some(tour_id) {
            0
        } else {
            1
        };
        ranked.push((r1 + r2, idx, trig));
    }
    ranked.sort_by_key(|(rank, idx, _)| (*rank, *idx));
    let event = if let Some((_, _, sel)) = ranked.first() {
        let mut out = Map::new();
        if let Some(ek) = sel.get("on_event").and_then(|v| v.get("event_kind")) {
            out.insert("event_kind".to_string(), ek.clone());
        }
        if let Some(m) = sel
            .get("on_event")
            .and_then(|v| v.get("match"))
            .and_then(|v| v.as_object())
        {
            for (k, v) in m {
                out.insert(k.clone(), v.clone());
            }
        }
        out.insert("walkthrough_id".to_string(), json!(tour_id));
        Value::Object(out)
    } else {
        Value::Null
    };
    Ok(json!({ "event": event }))
}

// ------------------------------------------------------------------ Hub Tour Helpers

/// Classify a spoken utterance against tour launch/control commands (`Hub._wake_or_spawn`).
pub fn tours_voice_control(spoken: &str, has_active_tour: bool, tours: &[Value]) -> Value {
    if let Some(tid) = crate::hub_ops::tours_match_voice_phrase(tours, spoken) {
        return json!({ "action": "start", "tour_id": tid });
    }
    if has_active_tour {
        let lowered: String = spoken
            .to_lowercase()
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        if matches!(
            lowered.as_str(),
            "next step" | "next" | "skip step" | "continue guide"
        ) {
            return json!({ "action": "advance" });
        }
        if matches!(
            lowered.as_str(),
            "stop guide" | "exit guide" | "close guide" | "stop tour"
        ) {
            return json!({ "action": "stop" });
        }
        return json!({ "action": "signal", "ref": "xdive:heard" });
    }
    json!({ "action": "none" })
}

/// Build the execution plan for `Hub._run_tour_demo(step)`.
pub fn tours_demo_plan(step: &Value) -> Value {
    let Some(demo) = step.get("demonstrate").and_then(|v| v.as_object()) else {
        return json!({ "action": "none" });
    };
    let kind = demo.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    match kind {
        "put_demo_note" => {
            let item_id = demo
                .get("item_id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("tour:demo");
            let text = demo
                .get("text")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("xdive demo note");
            json!({
                "action": "put_demo_note",
                "kind": kind,
                "put_req": {
                    "space": "screen",
                    "item_kind": "text",
                    "item_id": item_id,
                    "text": text,
                    "persistence": "ephemeral",
                    "made_by": "xdive-guide",
                },
            })
        }
        "dry_run_parallel_trigger" => {
            let intents = demo
                .get("intents")
                .filter(|v| v.is_array() && !v.as_array().unwrap().is_empty())
                .cloned()
                .unwrap_or_else(|| json!(["Task A", "Task B"]));
            json!({
                "action": "dry_run_parallel_trigger",
                "kind": kind,
                "trigger_req": {
                    "modality": "voice",
                    "intents": intents,
                    "dry_run": true,
                },
                "default_by": "xdive-guide",
            })
        }
        "proactive_demo_card" => {
            let sid = "tour-demo-suggestion";
            let summary = demo
                .get("suggestion_text")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("Approve or dismiss this demo card.");
            let suggestion = json!({
                "suggestion_id": sid,
                "title": "Demo Proactive Suggestion",
                "summary": summary,
                "action_text": "Demo approved action",
                "status": "pending_approval",
                "confidence": 0.99,
            });
            json!({
                "action": "proactive_demo_card",
                "kind": kind,
                "suggestion_id": sid,
                "suggestion": suggestion,
                "put_req": {
                    "space": "screen",
                    "item_kind": "card",
                    "item_id": format!("proactive:{sid}"),
                    "title": "Demo Proactive Suggestion",
                    "text": summary,
                    "persistence": "ephemeral",
                    "made_by": "proactive-next-step",
                },
            })
        }
        _ => json!({ "action": "none" }),
    }
}

// ------------------------------------------------------------------ Proactive Next-Step Pure Gates

/// Native Rust port of `approveSuggestion(suggestion, decision, config)` from `proactive-next-step.mjs`.
pub fn proactive_decide_suggestion(
    suggestion: &Value,
    verdict: &str,
    approved_by: &str,
    modality: Option<&str>,
    approval_modality_default: Option<&str>,
) -> Value {
    let sid = suggestion
        .get("suggestion_id")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty());
    let Some(sid) = sid else {
        return json!({ "execute": false, "refused": "missing-suggestion", "trigger": Value::Null });
    };
    if verdict != "approved" {
        let v_str = if verdict.is_empty() { "none" } else { verdict };
        return json!({
            "execute": false,
            "refused": format!("not-approved:{v_str}"),
            "trigger": Value::Null,
        });
    }
    let actor = approved_by.trim();
    if actor.is_empty() {
        return json!({ "execute": false, "refused": "missing-approved-by", "trigger": Value::Null });
    }
    let eff_modality = modality
        .filter(|s| !s.is_empty())
        .or(approval_modality_default)
        .unwrap_or("button");
    json!({
        "execute": true,
        "refused": Value::Null,
        "trigger": {
            "op": "trigger",
            "by": "person",
            "made_by": actor,
            "modality": eff_modality,
            "text": suggestion.get("proposed_text").cloned().unwrap_or(Value::Null),
            "payload": {
                "suggestion_id": sid,
                "approved_by": actor,
                "source_app": suggestion.get("app").cloned().unwrap_or(Value::Null),
            },
        },
    })
}

/// Native Rust port of `buildSuggestionPutRequest(suggestion, madeBy, config)`.
pub fn proactive_build_put_request(
    suggestion: &Value,
    made_by: &str,
    space: Option<&str>,
    item_kind: Option<&str>,
    persistence: Option<&str>,
) -> Result<Value, String> {
    let sid = suggestion
        .get("suggestion_id")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "suggestion with suggestion_id is required".to_string())?;
    let eff_made_by = if made_by.is_empty() {
        "ai:proactive"
    } else {
        made_by
    };
    Ok(json!({
        "op": "put",
        "space": space.unwrap_or("screen"),
        "item_kind": item_kind.unwrap_or("suggestion"),
        "item_id": sid,
        "persistence": persistence.unwrap_or("until_cleared"),
        "made_by": eff_made_by,
        "payload": {
            "title": suggestion.get("title").cloned().unwrap_or(Value::Null),
            "text": suggestion.get("action_summary").cloned().unwrap_or(Value::Null),
            "suggestion_id": sid,
            "confidence": suggestion.get("confidence").cloned().unwrap_or(Value::Null),
            "requires_approval": true,
            "actions": ["approve", "dismiss"],
        },
    }))
}

pub fn dispatch_tours_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "tours_step" => {
            let tour = req.get("tour").unwrap_or(&Value::Null);
            let action = req.get("action").and_then(|v| v.as_str()).unwrap_or("");
            let cursor = req.get("cursor").filter(|v| !v.is_null());
            let answer = req.get("answer").filter(|v| !v.is_null());
            let step_id = req.get("step_id").and_then(|v| v.as_str());
            match step_tour(tour, action, cursor, answer, step_id) {
                Ok(res) => Some(json!({ "ok": true, "result": res })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "tours_may_advance" => {
            let condition = req.get("condition").unwrap_or(&Value::Null);
            let signals = req.get("signals").unwrap_or(&Value::Null);
            match may_advance(condition, signals) {
                Ok(flag) => Some(json!({ "ok": true, "may_advance": flag })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "tours_find" => {
            let tours = req.get("tours").unwrap_or(&Value::Null);
            let event = req.get("event").unwrap_or(&Value::Null);
            let consumed: HashSet<String> = req
                .get("consumed_keys")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            match find_tour(tours, event, &consumed) {
                Ok(res) => Some(json!({ "ok": true, "result": res })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "tours_start_event" => {
            let tours = req.get("tours").unwrap_or(&Value::Null);
            let Some(tid) = req.get("tour_id").and_then(|v| v.as_str()) else {
                return Some(json!({ "ok": false, "error": "tour_id must be the id of the tour to start." }));
            };
            match start_event_for_tour(tours, tid) {
                Ok(res) => Some(json!({ "ok": true, "result": res })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "tours_voice_control" => {
            let spoken = req.get("spoken").and_then(|v| v.as_str()).unwrap_or("");
            let has_active = req
                .get("has_active_tour")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let tours = req
                .get("tours")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            Some(json!({
                "ok": true,
                "control": tours_voice_control(spoken, has_active, tours),
            }))
        }
        "tours_demo_plan" => {
            let step = req.get("step").unwrap_or(&Value::Null);
            Some(json!({ "ok": true, "plan": tours_demo_plan(step) }))
        }
        "proactive_decide_suggestion" => {
            let suggestion = req.get("suggestion").unwrap_or(&Value::Null);
            let verdict = req.get("verdict").and_then(|v| v.as_str()).unwrap_or("");
            let actor = req
                .get("approved_by")
                .or_else(|| req.get("actor"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let modality = req.get("modality").and_then(|v| v.as_str());
            let default_mod = req.get("approval_modality").and_then(|v| v.as_str());
            let res = proactive_decide_suggestion(suggestion, verdict, actor, modality, default_mod);
            Some(json!({ "ok": true, "result": res }))
        }
        "proactive_build_put_request" => {
            let suggestion = req.get("suggestion").unwrap_or(&Value::Null);
            let made_by = req
                .get("made_by")
                .and_then(|v| v.as_str())
                .unwrap_or("ai:proactive");
            let space = req.get("space").and_then(|v| v.as_str());
            let item_kind = req.get("item_kind").and_then(|v| v.as_str());
            let persistence = req.get("persistence").and_then(|v| v.as_str());
            match proactive_build_put_request(suggestion, made_by, space, item_kind, persistence) {
                Ok(res) => Some(json!({ "ok": true, "result": res })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tour_step_lifecycle_advance_back_jump_and_complete() {
        let tour = json!({
            "id": "demo",
            "entry_step": "s1",
            "steps": [
                {"id": "s1", "title": "One"},
                {"id": "s2", "title": "Two", "branch_map": {"by_answer": {"skip": "s3"}, "default_next": "s3"}},
                {"id": "s3", "title": "Three"},
            ],
        });
        let started = step_tour(&tour, "start", None, None, None).unwrap();
        assert_eq!(started["finished"], false);
        assert_eq!(started["step"]["id"], "s1");

        let adv1 = step_tour(&tour, "advance", Some(&started["cursor"]), None, None).unwrap();
        assert_eq!(adv1["step"]["id"], "s2");
        assert_eq!(adv1["cursor"]["history"], json!(["s1"]));

        let jumped = step_tour(&tour, "jump", Some(&adv1["cursor"]), None, Some("s3")).unwrap();
        assert_eq!(jumped["step"]["id"], "s3");

        let backed = step_tour(&tour, "back", Some(&jumped["cursor"]), None, None).unwrap();
        assert_eq!(backed["step"]["id"], "s2");

        let to_end = step_tour(&tour, "advance", Some(&jumped["cursor"]), None, None).unwrap();
        assert_eq!(to_end["finished"], true);
        assert_eq!(to_end["cursor"]["status"], "complete");
    }

    #[test]
    fn may_advance_evaluates_all_ops_and_combinators() {
        assert!(may_advance(
            &json!({"op": "surface-completed", "args": {"completion_ref": "xdive:put"}}),
            &json!({"surface_completion_refs": ["xdive:put"]})
        )
        .unwrap());
        assert!(!may_advance(
            &json!({"op": "surface-completed", "args": {"completion_ref": "xdive:put"}}),
            &json!({"surface_completion_refs": ["xdive:heard"]})
        )
        .unwrap());
        assert!(may_advance(
            &json!({
                "op": "all-of",
                "args": {
                    "of": [
                        {"op": "tap-next"},
                        {"op": "media-watched", "args": {"min_ratio": 0.9}}
                    ]
                }
            }),
            &json!({"next_tapped": true, "media_ratio": 0.95})
        )
        .unwrap());
    }

    #[test]
    fn proactive_approval_gate_enforces_approved_verdict_and_actor() {
        let sug = json!({
            "suggestion_id": "sug:1",
            "title": "Run tests",
            "action_summary": "Run cargo test",
            "proposed_text": "run cargo test",
            "confidence": 0.9,
            "app": "Terminal",
        });
        let dismissed = proactive_decide_suggestion(&sug, "dismissed", "person", None, None);
        assert_eq!(dismissed["execute"], false);
        assert_eq!(dismissed["refused"], "not-approved:dismissed");

        let approved = proactive_decide_suggestion(&sug, "approved", "brian", None, None);
        assert_eq!(approved["execute"], true);
        assert_eq!(approved["trigger"]["made_by"], "brian");
        assert_eq!(approved["trigger"]["modality"], "button");
        assert_eq!(approved["trigger"]["text"], "run cargo test");

        let put_req = proactive_build_put_request(&sug, "ai:proactive", None, None, None).unwrap();
        assert_eq!(put_req["item_id"], "sug:1");
        assert_eq!(put_req["payload"]["requires_approval"], true);
    }
}
