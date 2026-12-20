//! Native arm64 Rust modality-agnostic multi-agent dispatch-or-spawn & actor surface filter engine.
//!
//! Single authority mirroring `tools/keep-and-wake-ai-sessions-on-this-computer/harness/dispatch-or-spawn.mjs`
//! and `line-routing.mjs`, reading DATA from `dispatch-or-spawn.json` and `line-routing.json` with
//! zero Node subprocess spawns and zero extra Cargo dependencies.

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::UNIX_EPOCH;

const DEFAULT_DISPATCH_JSON: &str = r#"{
  "require_keyword": false,
  "auto_spawn_when_busy": true,
  "steer_when_busy_if_supported": false,
  "max_parallel_spawns": null,
  "default_spawn_slot_prefix": "worker",
  "ready_states": ["ready", "idle"],
  "busy_states": ["busy", "working", "running"],
  "modalities": {
    "voice": { "label": "Spoken voice", "carries_text": true, "can_auto_spawn": true },
    "silent_speech": { "label": "Silent speech / subvocal", "carries_text": true, "can_auto_spawn": true },
    "gesture": { "label": "Hand or custom gesture", "carries_text": false, "can_auto_spawn": true },
    "eye_gaze": { "label": "Eye movement or gaze dwell", "carries_text": false, "can_auto_spawn": true },
    "button": { "label": "Physical or screen button", "carries_text": false, "can_auto_spawn": true },
    "typed": { "label": "Typed text", "carries_text": true, "can_auto_spawn": true },
    "webhook": { "label": "External event", "carries_text": true, "can_auto_spawn": true },
    "schedule": { "label": "Scheduled trigger", "carries_text": true, "can_auto_spawn": true }
  }
}"#;

const DEFAULT_LINE_ROUTING_JSON: &str = r#"{
  "person_by": "person",
  "answer_by": "ai",
  "max_hops": 3
}"#;

static JSON_FILE_CACHE: OnceLock<Mutex<HashMap<PathBuf, (u128, Value)>>> = OnceLock::new();

fn load_cached_json(path: &Path) -> Option<Value> {
    let meta = fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let mtime_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let cache = JSON_FILE_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock() {
        if let Some((cached_mtime, val)) = guard.get(path) {
            if *cached_mtime == mtime_ns {
                return Some(val.clone());
            }
        }
    }
    let raw = fs::read_to_string(path).ok()?;
    let parsed: Value = serde_json::from_str(&raw).ok()?;
    if let Ok(mut guard) = cache.lock() {
        guard.insert(path.to_path_buf(), (mtime_ns, parsed.clone()));
    }
    Some(parsed)
}

fn load_dispatch_and_routing_data(config_dir: Option<&Path>) -> (Value, Value) {
    let default_dispatch: Value =
        serde_json::from_str(DEFAULT_DISPATCH_JSON).expect("valid embedded dispatch JSON");
    let default_routing: Value =
        serde_json::from_str(DEFAULT_LINE_ROUTING_JSON).expect("valid embedded routing JSON");

    let Some(dir) = config_dir else {
        return (default_dispatch, default_routing);
    };
    let dispatch = load_cached_json(&dir.join("dispatch-or-spawn.json")).unwrap_or(default_dispatch);
    let routing = load_cached_json(&dir.join("line-routing.json")).unwrap_or(default_routing);
    (dispatch, routing)
}

fn val_to_js_string(v: Option<&Value>) -> String {
    match v {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(s)) => s.clone(),
        Some(Value::Bool(b)) => b.to_string(),
        Some(Value::Number(n)) => n.to_string(),
        Some(other) => other.to_string(),
    }
}

/// Tokenize Unicode letters, numbers, `_`, and `-` lowercased — mirrors `/[\p{L}\p{N}_-]+/gu`.
pub fn words_in(text: &str) -> HashSet<String> {
    let mut out = HashSet::new();
    let lower = text.to_lowercase();
    let mut start: Option<usize> = None;
    for (idx, ch) in lower.char_indices() {
        let is_word = ch.is_alphabetic() || ch.is_numeric() || ch == '_' || ch == '-';
        if is_word {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            out.insert(lower[s..idx].to_string());
        }
    }
    if let Some(s) = start {
        out.insert(lower[s..].to_string());
    }
    out
}

pub fn is_answer_row(row: &Value, answer_by: &str) -> bool {
    row.get("by").and_then(|v| v.as_str()) == Some(answer_by)
}

pub fn ai_names_to_wake(by: &str, text: &str, ai_names: &[String], answer_by: &str) -> Vec<String> {
    if by == answer_by {
        return Vec::new();
    }
    let said = words_in(text);
    ai_names
        .iter()
        .filter(|name| said.contains(&name.to_lowercase()))
        .cloned()
        .collect()
}

fn cause_of_line(trigger: &Value) -> (Option<Value>, Option<i64>) {
    if let Some(cause) = trigger
        .get("input")
        .and_then(|i| i.get("cause"))
        .and_then(|c| c.as_object())
    {
        let cause_id = cause.get("cause_id").cloned();
        let hop = cause.get("hop").and_then(|h| {
            if let Some(i) = h.as_i64() {
                Some(i)
            } else if let Some(f) = h.as_f64() {
                if f.is_finite() && f.fract() == 0.0 {
                    Some(f as i64)
                } else {
                    None
                }
            } else {
                None
            }
        });
        return (cause_id, hop);
    }
    (trigger.get("handoff_id").cloned(), Some(0))
}

fn build_cause_value(cause_id: &Option<Value>, hop: i64) -> Value {
    let mut m = Map::new();
    if let Some(cid) = cause_id {
        if !cid.is_null() {
            m.insert("cause_id".to_string(), cid.clone());
        }
    }
    m.insert("hop".to_string(), json!(hop));
    Value::Object(m)
}

fn parse_max_parallel(raw: Option<&Value>) -> Option<usize> {
    match raw {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => {
            let trimmed = s.trim().to_lowercase();
            if trimmed.is_empty()
                || matches!(
                    trimmed.as_str(),
                    "null" | "none" | "unbounded" | "infinite" | "0"
                )
            {
                return None;
            }
            if let Ok(parsed) = trimmed.parse::<i64>() {
                if parsed > 0 {
                    return Some(parsed as usize);
                }
            }
            None
        }
        Some(Value::Number(n)) => {
            let f = n.as_f64()?;
            if f.is_finite() && f > 0.0 {
                Some(f.floor() as usize)
            } else {
                None
            }
        }
        _ => None,
    }
}

fn resolve_max_parallel_spawns(
    options: &Value,
    dispatch_data: &Value,
    env_max_parallel: Option<&str>,
) -> Option<usize> {
    if let Some(opt_cfg) = options.get("config").and_then(|v| v.as_object()) {
        if opt_cfg.contains_key("max_parallel_spawns") {
            return parse_max_parallel(opt_cfg.get("max_parallel_spawns"));
        }
    }
    if let Some(raw_env) = env_max_parallel {
        let trimmed = raw_env.trim();
        if !trimmed.is_empty() {
            return parse_max_parallel(Some(&Value::String(trimmed.to_string())));
        }
    } else if let Ok(raw_env) = std::env::var("XDIVE_MAX_PARALLEL_SPAWNS") {
        let trimmed = raw_env.trim();
        if !trimmed.is_empty() {
            return parse_max_parallel(Some(&Value::String(trimmed.to_string())));
        }
    }
    parse_max_parallel(dispatch_data.get("max_parallel_spawns"))
}

fn next_spawn_actor(
    existing_sessions: &[Value],
    reserved_names: &mut HashSet<String>,
    prefix: &str,
) -> String {
    let mut taken: HashSet<String> = existing_sessions
        .iter()
        .map(|s| val_to_js_string(s.get("actor")).to_lowercase())
        .collect();
    for n in reserved_names.iter() {
        taken.insert(n.to_lowercase());
    }
    let mut i = 1usize;
    loop {
        let candidate = format!("{prefix}-{i}");
        if !taken.contains(&candidate.to_lowercase()) {
            reserved_names.insert(candidate.clone());
            return candidate;
        }
        i += 1;
    }
}

fn str_set_from_value(v: Option<&Value>, fallback: Option<&Value>) -> HashSet<String> {
    let arr = v
        .and_then(|x| x.as_array())
        .or_else(|| fallback.and_then(|x| x.as_array()));
    arr.map(|items| {
        items
            .iter()
            .filter_map(|x| x.as_str().map(String::from))
            .collect()
    })
    .unwrap_or_default()
}

struct IntentItem {
    text: String,
    space: Option<String>,
    work_key: Option<String>,
    target_actors: Option<Vec<String>>,
    force_spawn: bool,
    prefer_steer: bool,
    by: String,
    modality: String,
    can_auto_spawn: bool,
    made_by: String,
    cause: Value,
    intent_json: Value,
}

fn decide_one_intent(
    item: &IntentItem,
    sessions: &[Value],
    config: &Map<String, Value>,
    dispatch_data: &Value,
    answer_by: &str,
    reserved_session_ids: &mut HashSet<String>,
    reserved_spawn_names: &mut HashSet<String>,
) -> Vec<Value> {
    let ready_states = str_set_from_value(
        config.get("ready_states"),
        dispatch_data.get("ready_states"),
    );
    let busy_states = str_set_from_value(
        config.get("busy_states"),
        dispatch_data.get("busy_states"),
    );
    let auto_spawn_when_busy = config
        .get("auto_spawn_when_busy")
        .and_then(|v| v.as_bool())
        .or_else(|| dispatch_data.get("auto_spawn_when_busy").and_then(|v| v.as_bool()))
        .unwrap_or(true);
    let steer_when_busy_if_supported = config
        .get("steer_when_busy_if_supported")
        .and_then(|v| v.as_bool())
        .or_else(|| {
            dispatch_data
                .get("steer_when_busy_if_supported")
                .and_then(|v| v.as_bool())
        })
        .unwrap_or(false);
    let prefix = config
        .get("default_spawn_slot_prefix")
        .and_then(|v| v.as_str())
        .or_else(|| {
            dispatch_data
                .get("default_spawn_slot_prefix")
                .and_then(|v| v.as_str())
        })
        .unwrap_or("worker");

    let explicit_names: Vec<String> = match &item.target_actors {
        Some(names) if !names.is_empty() => names
            .iter()
            .map(|n| n.trim().to_string())
            .filter(|n| !n.is_empty())
            .collect(),
        _ => {
            let session_actors: Vec<String> = sessions
                .iter()
                .filter_map(|s| s.get("actor").and_then(|a| a.as_str()).map(String::from))
                .filter(|s| !s.is_empty())
                .collect();
            ai_names_to_wake(&item.by, &item.text, &session_actors, answer_by)
        }
    };

    // 1. Optional explicit actor names
    if !explicit_names.is_empty() {
        let mut results = Vec::with_capacity(explicit_names.len());
        for actor_name in explicit_names {
            let lower = actor_name.to_lowercase();
            let matching: Vec<&Value> = sessions
                .iter()
                .filter(|s| val_to_js_string(s.get("actor")).to_lowercase() == lower)
                .collect();

            let ready = matching.iter().copied().find(|s| {
                let st = s.get("state").and_then(|v| v.as_str()).unwrap_or("");
                let sid = val_to_js_string(s.get("session_id"));
                ready_states.contains(st) && !reserved_session_ids.contains(&sid)
            });

            if let (Some(r), false) = (ready, item.force_spawn) {
                let sid = val_to_js_string(r.get("session_id"));
                reserved_session_ids.insert(sid);
                results.push(json!({
                    "decision": "wake",
                    "session_id": r.get("session_id").cloned().unwrap_or(Value::Null),
                    "actor": r.get("actor").cloned().unwrap_or(Value::Null),
                    "reason": "named-session-ready",
                    "modality": item.modality,
                    "made_by": item.made_by,
                    "cause": item.cause,
                    "intent": item.intent_json,
                }));
                continue;
            }

            let steerable = if !item.force_spawn {
                matching.iter().copied().find(|s| {
                    let st = s.get("state").and_then(|v| v.as_str()).unwrap_or("");
                    busy_states.contains(st)
                        && s.get("supports_steer").and_then(|v| v.as_bool()) == Some(true)
                })
            } else {
                None
            };

            if let Some(st) = steerable {
                if steer_when_busy_if_supported || item.prefer_steer || !auto_spawn_when_busy {
                    results.push(json!({
                        "decision": "steer",
                        "session_id": st.get("session_id").cloned().unwrap_or(Value::Null),
                        "actor": st.get("actor").cloned().unwrap_or(Value::Null),
                        "reason": "named-actor-busy-steer",
                        "modality": item.modality,
                        "made_by": item.made_by,
                        "cause": item.cause,
                        "intent": item.intent_json,
                    }));
                    continue;
                }
            }

            if auto_spawn_when_busy || item.force_spawn || matching.is_empty() {
                let (actor, reason) = if matching.is_empty() {
                    (actor_name, "named-actor-not-open-auto-spawn")
                } else {
                    (
                        next_spawn_actor(sessions, reserved_spawn_names, &actor_name),
                        "named-actor-busy-auto-spawn",
                    )
                };
                results.push(json!({
                    "decision": "spawn",
                    "session_id": Value::Null,
                    "actor": actor,
                    "reason": reason,
                    "modality": item.modality,
                    "made_by": item.made_by,
                    "cause": item.cause,
                    "intent": item.intent_json,
                }));
                continue;
            }

            let first = matching[0];
            results.push(json!({
                "decision": "queue",
                "session_id": first.get("session_id").cloned().unwrap_or(Value::Null),
                "actor": first.get("actor").cloned().unwrap_or(Value::Null),
                "reason": "named-actor-busy-queued",
                "modality": item.modality,
                "made_by": item.made_by,
                "cause": item.cause,
                "intent": item.intent_json,
            }));
        }
        return results;
    }

    // 2. Zero-keyword effortless flow: match by optional space/work_key first, else any ready open session
    let scoped: Vec<&Value> = sessions
        .iter()
        .filter(|s| {
            let space_ok = match &item.space {
                None => true,
                Some(want) => match s.get("space").and_then(|v| v.as_str()).filter(|x| !x.is_empty()) {
                    None => true,
                    Some(have) => have == want,
                },
            };
            let work_ok = match &item.work_key {
                None => true,
                Some(want) => match s.get("work_key").and_then(|v| v.as_str()).filter(|x| !x.is_empty()) {
                    None => true,
                    Some(have) => have == want,
                },
            };
            space_ok && work_ok
        })
        .collect();

    let ready = scoped.iter().copied().find(|s| {
        let st = s.get("state").and_then(|v| v.as_str()).unwrap_or("");
        let sid = val_to_js_string(s.get("session_id"));
        ready_states.contains(st) && !reserved_session_ids.contains(&sid)
    });

    if let (Some(r), false) = (ready, item.force_spawn) {
        let sid = val_to_js_string(r.get("session_id"));
        reserved_session_ids.insert(sid);
        return vec![json!({
            "decision": "wake",
            "session_id": r.get("session_id").cloned().unwrap_or(Value::Null),
            "actor": r.get("actor").cloned().unwrap_or(Value::Null),
            "reason": "idle-session-ready",
            "modality": item.modality,
            "made_by": item.made_by,
            "cause": item.cause,
            "intent": item.intent_json,
        })];
    }

    let steerable_scoped = if !item.force_spawn {
        scoped.iter().copied().find(|s| {
            let st = s.get("state").and_then(|v| v.as_str()).unwrap_or("");
            busy_states.contains(st)
                && s.get("supports_steer").and_then(|v| v.as_bool()) == Some(true)
        })
    } else {
        None
    };

    if let Some(st) = steerable_scoped {
        if steer_when_busy_if_supported || item.prefer_steer || !auto_spawn_when_busy {
            return vec![json!({
                "decision": "steer",
                "session_id": st.get("session_id").cloned().unwrap_or(Value::Null),
                "actor": st.get("actor").cloned().unwrap_or(Value::Null),
                "reason": "busy-session-steer",
                "modality": item.modality,
                "made_by": item.made_by,
                "cause": item.cause,
                "intent": item.intent_json,
            })];
        }
    }

    if item.can_auto_spawn && (auto_spawn_when_busy || item.force_spawn || scoped.is_empty()) {
        let any_busy = scoped.iter().any(|s| {
            let st = s.get("state").and_then(|v| v.as_str()).unwrap_or("");
            let sid = val_to_js_string(s.get("session_id"));
            busy_states.contains(st) || reserved_session_ids.contains(&sid)
        });
        let actor = next_spawn_actor(sessions, reserved_spawn_names, prefix);
        let reason = if item.force_spawn {
            "parallel-trigger-auto-spawn"
        } else if any_busy {
            "all-matching-busy-auto-spawn"
        } else {
            "no-open-session-auto-spawn"
        };
        return vec![json!({
            "decision": "spawn",
            "session_id": Value::Null,
            "actor": actor,
            "reason": reason,
            "modality": item.modality,
            "made_by": item.made_by,
            "cause": item.cause,
            "intent": item.intent_json,
        })];
    }

    vec![json!({
        "decision": "refuse",
        "session_id": Value::Null,
        "actor": Value::Null,
        "reason": "no-ready-session-and-auto-spawn-disabled",
        "modality": item.modality,
        "made_by": item.made_by,
        "cause": item.cause,
        "intent": item.intent_json,
    })]
}

/// Native Rust port of `decideDispatch(trigger, sessions, options)`.
pub fn decide_dispatch(
    trigger: &Value,
    sessions: &[Value],
    options: &Value,
    config_dir: Option<&Path>,
    env_max_parallel: Option<&str>,
) -> Value {
    let (dispatch_data, routing_data) = load_dispatch_and_routing_data(config_dir);
    let person_by = routing_data
        .get("person_by")
        .and_then(|v| v.as_str())
        .unwrap_or("person");
    let answer_by = routing_data
        .get("answer_by")
        .and_then(|v| v.as_str())
        .unwrap_or("ai");
    let default_max_hops = routing_data
        .get("max_hops")
        .and_then(|v| v.as_i64())
        .unwrap_or(3);

    // Merge config: dispatchData + options.config + merged modalities
    let mut config = dispatch_data.as_object().cloned().unwrap_or_default();
    if let Some(opt_cfg) = options.get("config").and_then(|v| v.as_object()) {
        for (k, v) in opt_cfg {
            config.insert(k.clone(), v.clone());
        }
    }
    let mut modalities = dispatch_data
        .get("modalities")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    if let Some(opt_mods) = options.get("modalities").and_then(|v| v.as_object()) {
        for (k, v) in opt_mods {
            modalities.insert(k.clone(), v.clone());
        }
    }
    config.insert("modalities".to_string(), Value::Object(modalities.clone()));

    if is_answer_row(trigger, answer_by) {
        return json!({ "ok": false, "refused": "answer-row-never-wakes", "actions": [] });
    }

    let (cause_id, hop_opt) = cause_of_line(trigger);
    let max_hops = options
        .get("maxHops")
        .and_then(|v| v.as_i64())
        .unwrap_or(default_max_hops);
    let allowed_hop = match hop_opt {
        Some(h) if h >= 0 && h < max_hops => h,
        _ => {
            return json!({
                "ok": false,
                "refused": "the cause chain reached max_hops",
                "stopped_at": max_hops,
                "actions": [],
            });
        }
    };
    let cause_val = build_cause_value(&cause_id, allowed_hop);

    let raw_mod = val_to_js_string(trigger.get("modality"));
    let mod_key = raw_mod.trim();
    let Some(mod_row) = (!mod_key.is_empty()).then(|| modalities.get(mod_key)).flatten() else {
        return json!({
            "ok": false,
            "refused": format!("undeclared-modality:{raw_mod}"),
            "actions": [],
        });
    };
    let can_auto_spawn = mod_row
        .get("can_auto_spawn")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    let trigger_by = trigger
        .get("by")
        .and_then(|v| v.as_str())
        .unwrap_or(person_by);
    let made_by = trigger
        .get("made_by")
        .filter(|v| !v.is_null())
        .map(|v| val_to_js_string(Some(v)))
        .or_else(|| trigger.get("by").filter(|v| !v.is_null()).map(|v| val_to_js_string(Some(v))))
        .unwrap_or_else(|| person_by.to_string());

    let raw_intents: Vec<Value> = match trigger.get("intents").and_then(|v| v.as_array()) {
        Some(arr) if !arr.is_empty() => arr.clone(),
        _ => vec![json!({
            "text": trigger.get("text").cloned().unwrap_or(Value::String(String::new())),
            "space": trigger.get("space").cloned().unwrap_or(Value::Null),
            "work_key": trigger.get("work_key").cloned().unwrap_or(Value::Null),
            "target_actors": trigger.get("target_actors").cloned().unwrap_or(Value::Null),
            "force_spawn": trigger.get("force_spawn").and_then(|v| v.as_bool()).unwrap_or(false),
            "payload": trigger.get("payload").cloned().unwrap_or(Value::Null),
        })],
    };

    if let Some(max_parallel) = resolve_max_parallel_spawns(options, &dispatch_data, env_max_parallel)
    {
        if raw_intents.len() > max_parallel {
            return json!({
                "ok": false,
                "refused": format!("too-many-parallel-intents:{}>{max_parallel}", raw_intents.len()),
                "actions": [],
            });
        }
    }

    let trig_space = trigger
        .get("space")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(String::from);
    let trig_work_key = trigger
        .get("work_key")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(String::from);
    let trig_target_actors: Option<Vec<String>> = trigger
        .get("target_actors")
        .and_then(|v| v.as_array())
        .map(|arr| arr.iter().map(|x| val_to_js_string(Some(x))).collect());
    let trig_force_spawn = trigger
        .get("force_spawn")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let trig_prefer_steer = trigger
        .get("prefer_steer")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let trig_payload = trigger.get("payload").cloned().unwrap_or(Value::Null);

    let mut reserved_session_ids = HashSet::new();
    let mut reserved_spawn_names = HashSet::new();
    let mut actions = Vec::new();

    for intent in &raw_intents {
        let (text, space, work_key, target_actors, force_spawn, prefer_steer, payload) =
            if let Some(s) = intent.as_str() {
                (
                    s.to_string(),
                    trig_space.clone(),
                    trig_work_key.clone(),
                    None,
                    trig_force_spawn,
                    trig_prefer_steer,
                    Value::Null,
                )
            } else {
                let text = intent
                    .get("text")
                    .filter(|v| !v.is_null())
                    .map(|v| val_to_js_string(Some(v)))
                    .unwrap_or_default();
                let space = intent
                    .get("space")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .or_else(|| trig_space.clone());
                let work_key = intent
                    .get("work_key")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .or_else(|| trig_work_key.clone());
                let target_actors = intent
                    .get("target_actors")
                    .and_then(|v| v.as_array())
                    .map(|arr| arr.iter().map(|x| val_to_js_string(Some(x))).collect())
                    .or_else(|| trig_target_actors.clone());
                let force_spawn = intent
                    .get("force_spawn")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(trig_force_spawn);
                let prefer_steer = intent
                    .get("prefer_steer")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(trig_prefer_steer);
                let payload = intent
                    .get("payload")
                    .filter(|v| !v.is_null())
                    .cloned()
                    .unwrap_or_else(|| trig_payload.clone());
                (
                    text,
                    space,
                    work_key,
                    target_actors,
                    force_spawn,
                    prefer_steer,
                    payload,
                )
            };

        let intent_json = json!({
            "text": text,
            "space": space,
            "work_key": work_key,
            "target_actors": target_actors,
            "force_spawn": force_spawn,
            "prefer_steer": prefer_steer,
            "payload": payload,
        });

        let item = IntentItem {
            text,
            space,
            work_key,
            target_actors,
            force_spawn,
            prefer_steer,
            by: trigger_by.to_string(),
            modality: mod_key.to_string(),
            can_auto_spawn,
            made_by: made_by.clone(),
            cause: cause_val.clone(),
            intent_json,
        };

        actions.extend(decide_one_intent(
            &item,
            sessions,
            &config,
            &dispatch_data,
            answer_by,
            &mut reserved_session_ids,
            &mut reserved_spawn_names,
        ));
    }

    json!({
        "ok": true,
        "refused": Value::Null,
        "modality": mod_key,
        "actions": actions,
    })
}

/// Native Rust port of `filterActorSurfaces(surfaces, filter)`.
pub fn filter_actor_surfaces(surfaces: &[Value], filter: &Value) -> Vec<Value> {
    let actor_ids: Option<HashSet<String>> = filter
        .get("actor_ids")
        .and_then(|v| v.as_array())
        .filter(|arr| !arr.is_empty())
        .map(|arr| {
            arr.iter()
                .map(|x| val_to_js_string(Some(x)).to_lowercase())
                .collect()
        });
    let spaces: Option<HashSet<String>> = filter
        .get("spaces")
        .and_then(|v| v.as_array())
        .filter(|arr| !arr.is_empty())
        .map(|arr| arr.iter().map(|x| val_to_js_string(Some(x))).collect());
    let only_active = filter
        .get("only_active")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let include_unassigned = filter
        .get("include_unassigned")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);

    surfaces
        .iter()
        .filter(|surface| {
            let actor = surface
                .get("actor_id")
                .filter(|v| !v.is_null())
                .or_else(|| surface.get("made_by").filter(|v| !v.is_null()))
                .map(|v| val_to_js_string(Some(v)))
                .filter(|s| !s.is_empty());

            if actor.is_none() && !include_unassigned {
                return false;
            }
            if let Some(ref ids) = actor_ids {
                if let Some(ref a) = actor {
                    if !ids.contains(&a.to_lowercase()) {
                        return false;
                    }
                } else if !include_unassigned {
                    return false;
                }
            }
            if let Some(ref want_spaces) = spaces {
                let s = surface
                    .get("space")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                if s.is_empty() || !want_spaces.contains(s) {
                    return false;
                }
            }
            if only_active && surface.get("active").and_then(|v| v.as_bool()) != Some(true) {
                return false;
            }
            true
        })
        .cloned()
        .collect()
}

/// Filter `placed_items` through an optional `actor_filter`, mirroring `Hub.visible_placed_items`.
pub fn visible_placed_items(placed_items: &[Value], actor_filter: Option<&Value>) -> Vec<Value> {
    let Some(filt) = actor_filter.filter(|f| f.is_object()) else {
        return placed_items.to_vec();
    };
    let surfaces: Vec<Value> = placed_items
        .iter()
        .map(|it| {
            let mut m = it.as_object().cloned().unwrap_or_default();
            let made_by = m.get("made_by").cloned().unwrap_or(Value::Null);
            m.insert("actor_id".to_string(), made_by);
            Value::Object(m)
        })
        .collect();
    let kept = filter_actor_surfaces(&surfaces, filt);
    let kept_ids: HashSet<String> = kept
        .iter()
        .filter_map(|s| s.get("item_id").and_then(|v| v.as_str()).map(String::from))
        .collect();
    placed_items
        .iter()
        .filter(|it| {
            it.get("item_id")
                .and_then(|v| v.as_str())
                .map(|id| kept_ids.contains(id))
                .unwrap_or(false)
        })
        .cloned()
        .collect()
}

/// Build normalized `(trigger, options)` for `Hub.handle_trigger`.
pub fn build_trigger_request(req: &Value, default_by: &str) -> (Value, Value) {
    let by = req
        .get("by")
        .filter(|v| !v.is_null() && v.as_str().map(|s| !s.is_empty()).unwrap_or(true))
        .cloned()
        .unwrap_or_else(|| json!("person"));
    let made_by = req
        .get("made_by")
        .filter(|v| !v.is_null() && v.as_str().map(|s| !s.is_empty()).unwrap_or(true))
        .cloned()
        .unwrap_or_else(|| json!(default_by));
    let modality = req
        .get("modality")
        .filter(|v| !v.is_null() && v.as_str().map(|s| !s.is_empty()).unwrap_or(true))
        .cloned()
        .unwrap_or_else(|| json!("voice"));
    let text = req
        .get("text")
        .filter(|v| !v.is_null())
        .cloned()
        .unwrap_or_else(|| json!(""));
    let trigger = json!({
        "by": by,
        "made_by": made_by,
        "modality": modality,
        "text": text,
        "space": req.get("space").cloned().unwrap_or(Value::Null),
        "work_key": req.get("work_key").cloned().unwrap_or(Value::Null),
        "target_actors": req.get("target_actors").cloned().unwrap_or(Value::Null),
        "force_spawn": req.get("force_spawn").and_then(|v| v.as_bool()).unwrap_or(false),
        "prefer_steer": req.get("prefer_steer").and_then(|v| v.as_bool()).unwrap_or(false),
        "intents": req.get("intents").cloned().unwrap_or(Value::Null),
        "payload": req.get("payload").cloned().unwrap_or(Value::Null),
    });
    let mut opts = Map::new();
    if let Some(mods) = req.get("modalities").filter(|v| v.is_object()) {
        opts.insert("modalities".to_string(), mods.clone());
    }
    if let Some(cfg) = req.get("config").filter(|v| v.is_object()) {
        opts.insert("config".to_string(), cfg.clone());
    }
    (trigger, Value::Object(opts))
}

/// Compute `open_session_rows` from listener descriptors + active spawns (deduplicated).
pub fn build_open_session_rows(listeners: &[Value], active_spawns: &[Value]) -> Vec<Value> {
    let mut rows = Vec::new();
    let mut seen_ids = HashSet::new();
    for l in listeners {
        let eligible = l.get("eligible").and_then(|v| v.as_bool()).unwrap_or(true);
        if !eligible {
            continue;
        }
        let client = l
            .get("client")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        if client.is_empty() {
            continue;
        }
        let actor = l
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .or_else(|| l.get("kind").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
            .unwrap_or(&client);
        let busy = l.get("busy").and_then(|v| v.as_bool()).unwrap_or(false);
        let supports_steer = l
            .get("supports_steer")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let mut row = Map::new();
        row.insert("session_id".to_string(), json!(client));
        row.insert("actor".to_string(), json!(actor));
        row.insert("state".to_string(), json!(if busy { "busy" } else { "ready" }));
        row.insert("space".to_string(), json!("screen"));
        row.insert("supports_steer".to_string(), json!(supports_steer));
        if let Some(h) = l.get("harness").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            row.insert("harness".to_string(), json!(h));
        }
        rows.push(Value::Object(row));
        seen_ids.insert(client);
    }
    for sp in active_spawns {
        let sid = sp
            .get("spawn_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        if sid.is_empty() || seen_ids.contains(&sid) {
            continue;
        }
        let actor = sp
            .get("actor")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(&sid);
        let mut row = Map::new();
        row.insert("session_id".to_string(), json!(sid));
        row.insert("actor".to_string(), json!(actor));
        row.insert("state".to_string(), json!("busy"));
        row.insert("space".to_string(), json!("screen"));
        row.insert("supports_steer".to_string(), json!(false));
        if let Some(h) = sp.get("harness").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            row.insert("harness".to_string(), json!(h));
        }
        rows.push(Value::Object(row));
        seen_ids.insert(sid);
    }
    rows
}

/// Normalize `set_actor_filter` payload (`actor_ids: null` clears filter).
pub fn normalize_actor_filter(req: &Value) -> Option<Value> {
    let raw = req.get("actor_ids")?;
    if raw.is_null() {
        return None;
    }
    let arr = raw.as_array().cloned().unwrap_or_default();
    let include_unassigned = req
        .get("include_unassigned")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    Some(json!({
        "actor_ids": arr,
        "include_unassigned": include_unassigned,
    }))
}

pub fn dispatch_flow_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "flow_decide_dispatch" => {
            let trigger = req.get("trigger").unwrap_or(&Value::Null);
            let sessions = req
                .get("sessions")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            let options = req.get("options").unwrap_or(&Value::Null);
            let config_dir = req
                .get("config_dir")
                .and_then(|v| v.as_str())
                .map(PathBuf::from);
            let env_max_parallel = req.get("env_max_parallel").and_then(|v| v.as_str());
            let plan = decide_dispatch(
                trigger,
                sessions,
                options,
                config_dir.as_deref(),
                env_max_parallel,
            );
            Some(json!({ "ok": true, "plan": plan }))
        }
        "flow_filter_actor_surfaces" => {
            let surfaces = req
                .get("surfaces")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            let filter = req.get("filter").unwrap_or(&Value::Null);
            let filtered = filter_actor_surfaces(surfaces, filter);
            Some(json!({ "ok": true, "surfaces": filtered }))
        }
        "hub_visible_placed_items" => {
            let items = req
                .get("items")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            let actor_filter = req.get("actor_filter").filter(|v| !v.is_null());
            let visible = visible_placed_items(items, actor_filter);
            Some(json!({ "ok": true, "items": visible }))
        }
        "hub_build_trigger_request" => {
            let raw_req = req.get("req").unwrap_or(&Value::Null);
            let default_by = req
                .get("default_by")
                .and_then(|v| v.as_str())
                .unwrap_or("person");
            let (trigger, options) = build_trigger_request(raw_req, default_by);
            Some(json!({ "ok": true, "trigger": trigger, "options": options }))
        }
        "hub_open_session_rows" => {
            let listeners = req
                .get("listeners")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            let active_spawns = req
                .get("active_spawns")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            let rows = build_open_session_rows(listeners, active_spawns);
            Some(json!({ "ok": true, "rows": rows }))
        }
        "hub_bridge_dispatch_mode" => {
            let busy_now = req.get("busy_now").and_then(|v| v.as_bool()).unwrap_or(false);
            let has_wake_cmd = req.get("has_wake_cmd").and_then(|v| v.as_bool()).unwrap_or(false);
            let has_steer_cmd = req.get("has_steer_cmd").and_then(|v| v.as_bool()).unwrap_or(false);
            let has_spawn_cmd = req.get("has_spawn_cmd").and_then(|v| v.as_bool()).unwrap_or(false);
            let mode = if busy_now {
                if has_steer_cmd { "steer" } else { "dispatch_or_spawn" }
            } else if !has_wake_cmd {
                if has_spawn_cmd { "spawn" } else { "inbox_only" }
            } else {
                "wake"
            };
            Some(json!({ "ok": true, "mode": mode }))
        }
        "hub_normalize_actor_filter" => {
            let filter = normalize_actor_filter(req);
            Some(json!({ "ok": true, "filter": filter }))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unbounded_50_parallel_intents_and_cap_overrides() {
        let fifty: Vec<Value> = (1..=50).map(|i| json!(format!("Parallel job #{i}"))).collect();
        let sessions = vec![json!({
            "session_id": "t3-main",
            "actor": "Neon",
            "state": "busy",
            "space": "screen",
        })];
        let plan = decide_dispatch(
            &json!({"by": "person", "modality": "voice", "intents": fifty}),
            &sessions,
            &json!({}),
            None,
            Some(""),
        );
        assert_eq!(plan["ok"], true);
        assert!(plan["refused"].is_null());
        let actions = plan["actions"].as_array().unwrap();
        assert_eq!(actions.len(), 50);
        assert_eq!(actions[0]["actor"], "worker-1");
        assert_eq!(actions[49]["actor"], "worker-50");
        assert_eq!(actions[0]["reason"], "all-matching-busy-auto-spawn");

        // Explicit cap via options
        let capped = decide_dispatch(
            &json!({"by": "person", "modality": "voice", "intents": fifty}),
            &[],
            &json!({"config": {"max_parallel_spawns": 12}}),
            None,
            Some(""),
        );
        assert_eq!(capped["ok"], false);
        assert_eq!(capped["refused"], "too-many-parallel-intents:50>12");

        // Env cap vs explicit null override
        let env_capped = decide_dispatch(
            &json!({"by": "person", "modality": "voice", "intents": fifty}),
            &[],
            &json!({}),
            None,
            Some("5"),
        );
        assert_eq!(env_capped["ok"], false);
        assert_eq!(env_capped["refused"], "too-many-parallel-intents:50>5");

        let unbounded_override = decide_dispatch(
            &json!({"by": "person", "modality": "voice", "intents": fifty}),
            &[],
            &json!({"config": {"max_parallel_spawns": null}}),
            None,
            Some("5"),
        );
        assert_eq!(unbounded_override["ok"], true);
        assert_eq!(unbounded_override["actions"].as_array().unwrap().len(), 50);
    }

    #[test]
    fn answer_row_refused_and_explicit_actor_wake_steer_spawn() {
        let refused = decide_dispatch(
            &json!({"by": "ai", "modality": "voice", "text": "Neon do this"}),
            &[],
            &json!({}),
            None,
            Some(""),
        );
        assert_eq!(refused["ok"], false);
        assert_eq!(refused["refused"], "answer-row-never-wakes");

        let sessions = vec![
            json!({"session_id": "s1", "actor": "Neon", "state": "busy", "supports_steer": true}),
            json!({"session_id": "s2", "actor": "Spark", "state": "ready"}),
        ];
        let steered = decide_dispatch(
            &json!({"by": "person", "modality": "voice", "text": "Neon adjust plan", "prefer_steer": true}),
            &sessions,
            &json!({}),
            None,
            Some(""),
        );
        assert_eq!(steered["ok"], true);
        assert_eq!(steered["actions"][0]["decision"], "steer");
        assert_eq!(steered["actions"][0]["session_id"], "s1");

        let woken = decide_dispatch(
            &json!({"by": "person", "modality": "voice", "text": "Spark build it"}),
            &sessions,
            &json!({}),
            None,
            Some(""),
        );
        assert_eq!(woken["ok"], true);
        assert_eq!(woken["actions"][0]["decision"], "wake");
        assert_eq!(woken["actions"][0]["session_id"], "s2");
    }

    #[test]
    fn filter_actor_surfaces_and_visible_placed_items_parity() {
        let surfaces = vec![
            json!({"id": "w1", "actor_id": "neon", "space": "window:Dia", "active": true}),
            json!({"id": "w2", "actor_id": "worker-1", "space": "window:Premiere", "active": true}),
            json!({"id": "w3", "space": "window:Dia", "active": false}),
        ];
        let out = filter_actor_surfaces(
            &surfaces,
            &json!({"actor_ids": ["WORKER-1"], "include_unassigned": false}),
        );
        assert_eq!(out.len(), 1);
        assert_eq!(out[0]["id"], "w2");

        let items = vec![
            json!({"item_id": "n1", "made_by": "ai:neon"}),
            json!({"item_id": "w1", "made_by": "ai:worker-1"}),
        ];
        let vis = visible_placed_items(
            &items,
            Some(&json!({"actor_ids": ["ai:worker-1"], "include_unassigned": false})),
        );
        assert_eq!(vis.len(), 1);
        assert_eq!(vis[0]["item_id"], "w1");
    }
}
