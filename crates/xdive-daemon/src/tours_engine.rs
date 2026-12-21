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
    let tutor_mode = is_tutor_tour(tour);

    if !matches!(action, "start" | "restart" | "advance" | "back" | "jump") {
        return Err(format!(
            "action must be start, restart, advance, back or jump, not {action}."
        ));
    }
    if tutor_mode && action == "jump" {
        return Err(
            "tutor mode enforces one_step_at_a_time=true: cannot jump across steps.".to_string(),
        );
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
    if tutor_mode {
        Ok(json!({
            "cursor": next_cursor.to_json(),
            "step": step_val,
            "finished": finished,
            "tutor_guard": {
                "input_mode": "guide",
                "click_allowed": false,
                "steal_cursor": false,
                "one_step_at_a_time": true,
                "max_visible_highlights": 1,
            },
        }))
    } else {
        Ok(json!({
            "cursor": next_cursor.to_json(),
            "step": step_val,
            "finished": finished,
        }))
    }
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

fn ci_eq_nonempty(a: &str, b: &str) -> bool {
    let at = a.trim();
    let bt = b.trim();
    !at.is_empty() && !bt.is_empty() && at.eq_ignore_ascii_case(bt)
}

fn target_matches_args(args: &Map<String, Value>, target: &Map<String, Value>) -> bool {
    if let Some(want_ax) = args.get("ax_id").and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()) {
        let got_ax = target
            .get("ax_id")
            .or_else(|| target.get("id"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if got_ax.trim() != want_ax.trim() {
            return false;
        }
    }
    if let Some(want_label) = args
        .get("target_label")
        .or_else(|| args.get("label"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
    {
        let got_label = target
            .get("target_label")
            .or_else(|| target.get("label"))
            .or_else(|| target.get("title"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if !ci_eq_nonempty(want_label, got_label) {
            return false;
        }
    }
    if let Some(want_role) = args
        .get("target_role")
        .or_else(|| args.get("role"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
    {
        let got_role = target
            .get("target_role")
            .or_else(|| target.get("role"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        if !ci_eq_nonempty(want_role, got_role) {
            return false;
        }
    }
    true
}

fn ax_change_matches_args(args: &Map<String, Value>, change: &Map<String, Value>) -> bool {
    if !target_matches_args(args, change) {
        return false;
    }
    if let Some(want_attr) = args
        .get("attribute")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
    {
        let got_attr = change.get("attribute").and_then(|v| v.as_str()).unwrap_or("");
        if !ci_eq_nonempty(want_attr, got_attr) {
            return false;
        }
    }
    if let Some(want_val) = args.get("expected_value").filter(|v| !v.is_null()) {
        let got_val = change
            .get("value")
            .or_else(|| change.get("new_value"))
            .or_else(|| change.get("expected_value"));
        if got_val != Some(want_val) {
            return false;
        }
    }
    true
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
            let has_specific_target = ["target_label", "target_role", "ax_id", "label", "role"]
                .iter()
                .any(|k| {
                    args.get(*k)
                        .and_then(|v| v.as_str())
                        .map(|s| !s.trim().is_empty())
                        .unwrap_or(false)
                });
            if !has_specific_target {
                return signals.get("target_interacted").and_then(|v| v.as_bool()) == Some(true);
            }
            if signals.get("target_interacted").and_then(|v| v.as_bool()) == Some(false) {
                return false;
            }
            if let Some(clicked) = signals
                .get("clicked_target")
                .or_else(|| signals.get("interacted_target"))
                .and_then(|v| v.as_object())
            {
                return target_matches_args(args, clicked);
            }
            // Fallback: top-level target fields on signals when target_interacted or kind == click
            let is_interaction = signals.get("target_interacted").and_then(|v| v.as_bool())
                == Some(true)
                || signals
                    .get("kind")
                    .and_then(|v| v.as_str())
                    .map(|k| matches!(k, "click" | "user_click" | "target_interacted" | "ax_action"))
                    .unwrap_or(false);
            is_interaction && target_matches_args(args, signals)
        }
        "ax-state-changed" => {
            if let Some(changes) = signals.get("ax_changes").and_then(|v| v.as_array()) {
                return changes
                    .iter()
                    .filter_map(|v| v.as_object())
                    .any(|chg| ax_change_matches_args(args, chg));
            }
            let flagged = signals.get("ax_state_changed").and_then(|v| v.as_bool()) == Some(true)
                || signals.get("kind").and_then(|v| v.as_str()) == Some("ax_state_changed");
            if !flagged {
                return false;
            }
            if let Some(chg) = signals.get("ax_change").and_then(|v| v.as_object()) {
                return ax_change_matches_args(args, chg);
            }
            ax_change_matches_args(args, signals)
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
    // Tutor / guide-only steps NEVER execute clicks or steal the cursor.
    let is_guide_only = step.get("click_allowed").and_then(|v| v.as_bool()) == Some(false)
        || step.get("input_mode").and_then(|v| v.as_str()) == Some("guide");
    if is_guide_only {
        if let Some(target) = step.get("target_control").filter(|v| v.is_object()) {
            return json!({
                "action": "circle_control",
                "input_mode": "guide",
                "click_allowed": false,
                "steal_cursor": false,
                "one_step_at_a_time": true,
                "highlight_style": target.get("highlight").and_then(|v| v.as_str()).unwrap_or("circle"),
                "target_control": target,
                "why": step.get("why").or_else(|| step.get("body")).cloned().unwrap_or(Value::Null),
            });
        }
        return json!({
            "action": "none",
            "input_mode": "guide",
            "click_allowed": false,
        });
    }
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

// ------------------------------------------------------------------ Live Private Software Tutor Runtime

const TUTOR_FORBIDDEN_INPUT_VERBS: &[&str] = &[
    "click", "double", "drag", "type", "el_press", "el_type", "el_focus", "press", "hold",
    "scroll", "open",
];

const TUTOR_ALLOWED_OVERLAY_VERBS: &[&str] = &[
    "circle", "highlight", "callout", "label", "clear", "say", "mark", "spotlight",
];

pub fn is_tutor_tour(tour: &Value) -> bool {
    let Some(obj) = tour.as_object() else {
        return false;
    };
    obj.get("mode").and_then(|v| v.as_str()) == Some("tutor")
        || obj.get("category").and_then(|v| v.as_str()) == Some("tutor")
        || (obj.get("input_mode").and_then(|v| v.as_str()) == Some("guide")
            && obj.get("click_allowed").and_then(|v| v.as_bool()) == Some(false))
}

/// Zero-click tutor guard: blocks any cursor/input-stealing verb in tutor mode.
pub fn tutor_enforce_no_click(tour: &Value, proposed_verb: &str) -> Value {
    let verb = proposed_verb.trim().to_ascii_lowercase();
    if !is_tutor_tour(tour) {
        return json!({
            "tutor_mode": false,
            "allowed": true,
            "verb": verb,
        });
    }
    if TUTOR_ALLOWED_OVERLAY_VERBS.contains(&verb.as_str()) {
        return json!({
            "tutor_mode": true,
            "allowed": true,
            "input_mode": "guide",
            "click_allowed": false,
            "steal_cursor": false,
            "verb": verb,
        });
    }
    let reason = if TUTOR_FORBIDDEN_INPUT_VERBS.contains(&verb.as_str()) {
        format!(
            "tutor mode forbids \"{verb}\" (input_mode=\"guide\", click_allowed=false — never steals cursor)"
        )
    } else {
        format!(
            "tutor mode only permits guide overlay verbs ({}), refused \"{verb}\"",
            TUTOR_ALLOWED_OVERLAY_VERBS.join(", ")
        )
    };
    json!({
        "tutor_mode": true,
        "allowed": false,
        "click_blocked": true,
        "input_mode": "guide",
        "click_allowed": false,
        "steal_cursor": false,
        "verb": verb,
        "reason": reason,
    })
}

fn build_tutor_visible_overlay(step: &Value) -> Value {
    let target = step.get("target_control").cloned().unwrap_or(Value::Null);
    let why = step
        .get("why")
        .or_else(|| step.get("body"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    json!({
        "step_id": step.get("id").cloned().unwrap_or(Value::Null),
        "title": step.get("title").cloned().unwrap_or(Value::Null),
        "why": why,
        "highlight_style": target.get("highlight").and_then(|v| v.as_str()).unwrap_or("circle"),
        "target_control": target,
    })
}

fn build_wrong_click_undo_hint(step: &Value, clicked_label: &str) -> String {
    let target_label = step
        .get("target_control")
        .and_then(|t| t.get("label"))
        .and_then(|v| v.as_str())
        .unwrap_or("the circled control");
    let shortcut = step
        .get("undo_shortcut")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("Cmd+Z");
    let clicked = clicked_label.trim();
    let hint = if !clicked.is_empty() {
        format!("Undo ({shortcut}) — you clicked \"{clicked}\". Try \"{target_label}\" instead.")
    } else if let Some(custom) = step
        .get("undo_hint")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
    {
        custom.to_string()
    } else {
        format!("Undo ({shortcut}) and try \"{target_label}\" instead.")
    };
    hint.replace(['\n', '\r'], " ").trim().chars().take(160).collect()
}

/// Evaluate a live user event against a Tutor Mode walkthrough:
/// - Enforces `input_mode: "guide"`, `click_allowed: false`, `one_step_at_a_time: true`
/// - Blocks any AI click/input attempt
/// - Circles strictly ONE control with its 1-sentence `why` note
/// - Advances by strictly 1 step ONLY when the user performs the target click or AX state change
/// - Emits an instant 1-line `"undo and try here"` guidance hint if the user clicks the wrong element
pub fn tutor_evaluate_event(
    tour: &Value,
    cursor_in: Option<&Value>,
    event: &Value,
) -> Result<Value, String> {
    let tour_obj = validate_tour(tour)?;
    let steps = tour_obj["steps"].as_array().unwrap();
    let entry_step = tour_obj["entry_step"].as_str().unwrap();

    let cursor = match cursor_in {
        Some(c) => read_cursor(c)?,
        None => Cursor {
            current_step_id: entry_step.to_string(),
            history: Vec::new(),
            status: "active".to_string(),
        },
    };
    let step = current_step(steps, &cursor);
    if step.is_null() {
        return Err(format!("unknown tutor step {}", cursor.current_step_id));
    }

    let empty_map = Map::new();
    let ev_obj = event.as_object().unwrap_or(&empty_map);
    let ev_kind = ev_obj
        .get("kind")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    let actor = ev_obj
        .get("actor")
        .and_then(|v| v.as_str())
        .unwrap_or("human")
        .trim()
        .to_ascii_lowercase();
    let verb = ev_obj
        .get("verb")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();

    // Hard block any AI attempt to click or steal the cursor
    if ev_kind == "ai_click_attempt"
        || (actor != "human"
            && actor != "person"
            && !actor.is_empty()
            && (TUTOR_FORBIDDEN_INPUT_VERBS.contains(&verb.as_str())
                || matches!(ev_kind.as_str(), "click" | "type" | "press" | "drag")))
    {
        return Ok(json!({
            "advanced": false,
            "finished": cursor.status == "complete",
            "click_blocked": true,
            "wrong_click": false,
            "undo_hint": Value::Null,
            "error": "tutor mode forbids AI clicks (input_mode=\"guide\", click_allowed=false)",
            "input_mode": "guide",
            "click_allowed": false,
            "steal_cursor": false,
            "one_step_at_a_time": true,
            "visible_step_count": 1,
            "visible_control": build_tutor_visible_overlay(&step),
            "cursor": cursor.to_json(),
            "step": step,
        }));
    }

    if cursor.status == "complete" {
        return Ok(json!({
            "advanced": false,
            "finished": true,
            "click_blocked": false,
            "wrong_click": false,
            "undo_hint": Value::Null,
            "input_mode": "guide",
            "click_allowed": false,
            "steal_cursor": false,
            "one_step_at_a_time": true,
            "visible_step_count": 0,
            "visible_control": Value::Null,
            "cursor": cursor.to_json(),
            "step": step,
        }));
    }

    // Build effective condition: step's advance_condition, or default target-interacted from target_control
    let default_cond = if let Some(tc) = step.get("target_control").and_then(|v| v.as_object()) {
        let mut args = Map::new();
        if let Some(l) = tc.get("label").and_then(|v| v.as_str()) {
            args.insert("target_label".to_string(), Value::String(l.to_string()));
        }
        if let Some(r) = tc.get("role").and_then(|v| v.as_str()) {
            args.insert("target_role".to_string(), Value::String(r.to_string()));
        }
        if let Some(ax) = tc.get("ax_id").and_then(|v| v.as_str()) {
            args.insert("ax_id".to_string(), Value::String(ax.to_string()));
        }
        json!({ "op": "target-interacted", "args": Value::Object(args) })
    } else {
        json!({ "op": "target-interacted", "args": {} })
    };
    let cond = step.get("advance_condition").unwrap_or(&default_cond);

    // Evaluate whether the user performed the target click or AX state change
    let matched = eval_condition(cond, ev_obj);
    if matched {
        let next = step_tour(tour, "advance", Some(&cursor.to_json()), None, None)?;
        let next_step = next["step"].clone();
        let finished = next["finished"].as_bool().unwrap_or(false);
        return Ok(json!({
            "advanced": true,
            "finished": finished,
            "click_blocked": false,
            "wrong_click": false,
            "undo_hint": Value::Null,
            "input_mode": "guide",
            "click_allowed": false,
            "steal_cursor": false,
            "one_step_at_a_time": true,
            "visible_step_count": if finished { 0 } else { 1 },
            "visible_control": if finished { Value::Null } else { build_tutor_visible_overlay(&next_step) },
            "cursor": next["cursor"],
            "step": next_step,
        }));
    }

    // Check if the user clicked a DIFFERENT element -> instant 1-line "undo and try here" hint
    let is_click_event = matches!(ev_kind.as_str(), "click" | "user_click" | "wrong_click")
        || ev_obj.get("clicked_target").and_then(|v| v.as_object()).is_some();
    if is_click_event {
        let clicked_label = ev_obj
            .get("clicked_target")
            .and_then(|v| v.as_object())
            .and_then(|m| {
                m.get("label")
                    .or_else(|| m.get("target_label"))
                    .or_else(|| m.get("title"))
                    .and_then(|v| v.as_str())
            })
            .or_else(|| {
                ev_obj
                    .get("target_label")
                    .or_else(|| ev_obj.get("label"))
                    .and_then(|v| v.as_str())
            })
            .unwrap_or("");
        let hint = build_wrong_click_undo_hint(&step, clicked_label);
        let shortcut = step
            .get("undo_shortcut")
            .and_then(|v| v.as_str())
            .unwrap_or("Cmd+Z");
        return Ok(json!({
            "advanced": false,
            "finished": false,
            "click_blocked": false,
            "wrong_click": true,
            "undo_hint": hint,
            "undo_shortcut": shortcut,
            "retry_target": step.get("target_control").cloned().unwrap_or(Value::Null),
            "input_mode": "guide",
            "click_allowed": false,
            "steal_cursor": false,
            "one_step_at_a_time": true,
            "visible_step_count": 1,
            "visible_control": build_tutor_visible_overlay(&step),
            "cursor": cursor.to_json(),
            "step": step,
        }));
    }

    // Non-matching passive/other AX event: keep waiting on the single current control
    Ok(json!({
        "advanced": false,
        "finished": false,
        "click_blocked": false,
        "wrong_click": false,
        "undo_hint": Value::Null,
        "input_mode": "guide",
        "click_allowed": false,
        "steal_cursor": false,
        "one_step_at_a_time": true,
        "visible_step_count": 1,
        "visible_control": build_tutor_visible_overlay(&step),
        "cursor": cursor.to_json(),
        "step": step,
    }))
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
        "tours_tutor_event" => {
            let tour = req.get("tour").unwrap_or(&Value::Null);
            let cursor = req.get("cursor").filter(|v| !v.is_null());
            let event = req.get("event").unwrap_or(&Value::Null);
            match tutor_evaluate_event(tour, cursor, event) {
                Ok(res) => Some(json!({ "ok": true, "result": res })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "tours_tutor_guard" => {
            let tour = req.get("tour").unwrap_or(&Value::Null);
            let verb = req
                .get("verb")
                .or_else(|| req.get("action"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            Some(json!({
                "ok": true,
                "result": tutor_enforce_no_click(tour, verb),
            }))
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

    #[test]
    fn tutor_mode_enforces_zero_click_single_step_advance_and_wrong_click_undo_hint() {
        let tutor_tour = json!({
            "kind": "walkthrough-definition",
            "id": "tutor:export-pdf",
            "mode": "tutor",
            "input_mode": "guide",
            "click_allowed": false,
            "steal_cursor": false,
            "one_step_at_a_time": true,
            "entry_step": "s1",
            "steps": [
                {
                    "id": "s1",
                    "title": "Open File menu",
                    "why": "This reveals the Export options for your document.",
                    "input_mode": "guide",
                    "click_allowed": false,
                    "target_control": {
                        "label": "File",
                        "role": "AXMenuBarItem",
                        "ax_id": "menu_file",
                        "highlight": "circle"
                    },
                    "undo_shortcut": "Cmd+Z",
                    "advance_condition": {
                        "op": "target-interacted",
                        "args": { "target_label": "File", "target_role": "AXMenuBarItem" }
                    }
                },
                {
                    "id": "s2",
                    "title": "Enable High Resolution",
                    "why": "This keeps charts razor-sharp in the saved PDF.",
                    "input_mode": "guide",
                    "click_allowed": false,
                    "target_control": {
                        "label": "High Resolution",
                        "role": "AXCheckBox",
                        "ax_id": "chk_hi_res",
                        "highlight": "circle"
                    },
                    "undo_shortcut": "Cmd+Z",
                    "advance_condition": {
                        "op": "ax-state-changed",
                        "args": { "ax_id": "chk_hi_res", "attribute": "AXValue", "expected_value": true }
                    }
                }
            ]
        });

        // 1. Zero-click enforcement: clicks/types/presses are strictly blocked; circle overlay allowed
        let click_guard = tutor_enforce_no_click(&tutor_tour, "click");
        assert_eq!(click_guard["allowed"], false);
        assert_eq!(click_guard["click_allowed"], false);
        assert_eq!(click_guard["input_mode"], "guide");
        assert_eq!(click_guard["click_blocked"], true);

        let circle_guard = tutor_enforce_no_click(&tutor_tour, "circle");
        assert_eq!(circle_guard["allowed"], true);
        assert_eq!(circle_guard["click_allowed"], false);

        let demo_plan = tours_demo_plan(&tutor_tour["steps"][0]);
        assert_eq!(demo_plan["action"], "circle_control");
        assert_eq!(demo_plan["click_allowed"], false);
        assert_eq!(demo_plan["input_mode"], "guide");

        // AI click attempt during evaluation is blocked without advancing
        let ai_attempt = tutor_evaluate_event(
            &tutor_tour,
            None,
            &json!({ "kind": "ai_click_attempt", "actor": "ai", "verb": "click" }),
        )
        .unwrap();
        assert_eq!(ai_attempt["advanced"], false);
        assert_eq!(ai_attempt["click_blocked"], true);
        assert_eq!(ai_attempt["click_allowed"], false);
        assert_eq!(ai_attempt["step"]["id"], "s1");

        // 2. One-step-at-a-time: jump across steps is refused
        let started = step_tour(&tutor_tour, "start", None, None, None).unwrap();
        assert_eq!(started["tutor_guard"]["click_allowed"], false);
        assert_eq!(started["tutor_guard"]["one_step_at_a_time"], true);
        assert!(step_tour(&tutor_tour, "jump", Some(&started["cursor"]), None, Some("s2")).is_err());

        // 3. Wrong click stays on s1 and emits instant 1-line "undo and try here" hint
        let wrong = tutor_evaluate_event(
            &tutor_tour,
            Some(&started["cursor"]),
            &json!({
                "kind": "click",
                "actor": "human",
                "clicked_target": { "label": "Edit", "role": "AXMenuBarItem" }
            }),
        )
        .unwrap();
        assert_eq!(wrong["advanced"], false);
        assert_eq!(wrong["wrong_click"], true);
        assert_eq!(wrong["step"]["id"], "s1");
        assert_eq!(wrong["visible_step_count"], 1);
        let hint = wrong["undo_hint"].as_str().unwrap();
        assert!(hint.contains("Undo (Cmd+Z)"));
        assert!(hint.contains("Edit"));
        assert!(hint.contains("File"));
        assert!(!hint.contains('\n'));
        assert_eq!(wrong["retry_target"]["label"], "File");

        // 4. Correct user target click advances by strictly ONE step (s1 -> s2)
        let adv1 = tutor_evaluate_event(
            &tutor_tour,
            Some(&started["cursor"]),
            &json!({
                "kind": "click",
                "actor": "human",
                "clicked_target": { "label": "File", "role": "AXMenuBarItem" }
            }),
        )
        .unwrap();
        assert_eq!(adv1["advanced"], true);
        assert_eq!(adv1["wrong_click"], false);
        assert_eq!(adv1["finished"], false);
        assert_eq!(adv1["step"]["id"], "s2");
        assert_eq!(adv1["visible_step_count"], 1);
        assert_eq!(adv1["visible_control"]["target_control"]["label"], "High Resolution");
        assert_eq!(adv1["click_allowed"], false);

        // 5. Step 2 advances ONLY on matching AX state change (wrong value does not advance)
        let not_yet = tutor_evaluate_event(
            &tutor_tour,
            Some(&adv1["cursor"]),
            &json!({
                "kind": "ax_state_changed",
                "ax_id": "chk_hi_res",
                "attribute": "AXValue",
                "value": false
            }),
        )
        .unwrap();
        assert_eq!(not_yet["advanced"], false);
        assert_eq!(not_yet["step"]["id"], "s2");

        let done = tutor_evaluate_event(
            &tutor_tour,
            Some(&adv1["cursor"]),
            &json!({
                "kind": "ax_state_changed",
                "ax_id": "chk_hi_res",
                "attribute": "AXValue",
                "value": true
            }),
        )
        .unwrap();
        assert_eq!(done["advanced"], true);
        assert_eq!(done["finished"], true);
        assert_eq!(done["click_allowed"], false);
    }
}
