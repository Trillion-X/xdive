//! Native arm64 Rust Hub Lifecycle, Stateful Store Reducers, Control Protocol,
//! Space-Layer Request Normalizers, and Board Persistence for `xdive-daemon`.
//!
//! Backs the live standalone Rust `DaemonState` over Unix control socket & loopback HTTP (`state.rs`, `socket.rs`, `http.rs`).
//!
//! Zero extra Cargo dependencies (`std` + `serde_json` only).

use crate::hub_ops;
use crate::profiles;
use crate::state::constant_time_eq;
use crate::wake;
use serde_json::{json, Map, Value};
use std::fs;
use std::path::Path;

// ------------------------------------------------------------------ Profile State Reducer

pub fn profile_slug(profile: &Map<String, Value>) -> String {
    let actor_id = profile
        .get("actor_id")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    if let Some((_, rest)) = actor_id.split_once(':') {
        return rest.trim().to_lowercase();
    }
    let display = profile
        .get("display_name")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("person");
    profiles::slugify(display, 48)
}

fn resolve_or_create_profile(
    profiles_map: &mut Map<String, Value>,
    active_profile_id: &mut Option<String>,
    req: &Map<String, Value>,
    create_if_missing: bool,
    read_data_dir: Option<&str>,
) -> Result<(Value, bool), String> {
    let actor_id = req
        .get("actor_id")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or_else(|| active_profile_id.clone());

    if let Some(ref aid) = actor_id {
        if let Some(existing) = profiles_map.get(aid) {
            return Ok((existing.clone(), false));
        }
    }

    let has_display = req
        .get("display_name")
        .and_then(|v| v.as_str())
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false);

    if create_if_missing || has_display {
        let display_name = req
            .get("display_name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .or(actor_id.as_deref())
            .unwrap_or("Primary Actor")
            .trim()
            .to_string();
        let mut create_req = Map::new();
        create_req.insert("display_name".to_string(), Value::String(display_name));
        create_req.insert(
            "actor_kind".to_string(),
            Value::String(
                req.get("actor_kind")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("human")
                    .to_string(),
            ),
        );
        if let Some(aid) = actor_id {
            create_req.insert("actor_id".to_string(), Value::String(aid));
        }
        for opt_k in ["talk_shortcut", "preferred_tts_engine", "tts_tone"] {
            if let Some(v) = req.get(opt_k).filter(|v| !v.is_null()) {
                create_req.insert(opt_k.to_string(), v.clone());
            }
        }
        let profile = profiles::create_profile_canonical(&create_req, read_data_dir)?;
        let pid = profile
            .get("actor_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        profiles_map.insert(pid.clone(), profile.clone());
        let activate = req
            .get("activate")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        if activate || active_profile_id.is_none() {
            *active_profile_id = Some(pid);
        }
        return Ok((profile, true));
    }

    Err(format!(
        "unknown actor profile: {}",
        actor_id.as_deref().unwrap_or("(no active profile)")
    ))
}

pub fn profile_state_op(
    action: &str,
    mut profiles_map: Map<String, Value>,
    mut active_profile_id: Option<String>,
    req: &Map<String, Value>,
    fallback_kind: Option<&str>,
    read_data_dir: Option<&str>,
) -> Result<Value, String> {
    let mut changed = false;
    let response = match action {
        "select" => {
            let target_id = req
                .get("actor_id")
                .or_else(|| req.get("id"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or("");
            if target_id.is_empty() || !profiles_map.contains_key(target_id) {
                return Err(format!(
                    "unknown actor profile: {}",
                    if target_id.is_empty() { "(empty)" } else { target_id }
                ));
            }
            active_profile_id = Some(target_id.to_string());
            changed = true;
            let profile = profiles_map[target_id].clone();
            let name = profile.get("display_name").cloned().unwrap_or(Value::Null);
            json!({
                "ok": true,
                "id": target_id,
                "name": name,
                "active_profile_id": target_id,
                "profile": profile,
            })
        }
        "create" => {
            let display_name = req
                .get("name")
                .or_else(|| req.get("display_name"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let actor_kind = req
                .get("actor_kind")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("human");
            let explicit_id = req
                .get("actor_id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty());
            let existing: std::collections::HashSet<String> = profiles_map.keys().cloned().collect();
            let alloc =
                hub_ops::profile_allocate_id(display_name, actor_kind, explicit_id, &existing)?;

            let mut create_req = Map::new();
            create_req.insert(
                "display_name".to_string(),
                alloc["display_name"].clone(),
            );
            create_req.insert(
                "actor_kind".to_string(),
                alloc["actor_kind"].clone(),
            );
            create_req.insert(
                "actor_id".to_string(),
                alloc["actor_id"].clone(),
            );
            for opt_k in ["talk_shortcut", "preferred_tts_engine", "tts_tone"] {
                if let Some(v) = req.get(opt_k).filter(|v| !v.is_null()) {
                    create_req.insert(opt_k.to_string(), v.clone());
                }
            }
            let profile = profiles::create_profile_canonical(&create_req, read_data_dir)?;
            let pid = profile
                .get("actor_id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            profiles_map.insert(pid.clone(), profile.clone());
            let activate = req.get("activate").and_then(|v| v.as_bool()) != Some(false);
            if activate || active_profile_id.is_none() {
                active_profile_id = Some(pid.clone());
            }
            changed = true;
            let name = profile.get("display_name").cloned().unwrap_or(Value::Null);
            json!({
                "ok": true,
                "id": pid,
                "name": name,
                "active_profile_id": active_profile_id,
                "profile": profile,
            })
        }
        "rename" => {
            let target_id = req
                .get("actor_id")
                .or_else(|| req.get("id"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .or_else(|| active_profile_id.clone())
                .unwrap_or_default();
            if target_id.is_empty() || !profiles_map.contains_key(&target_id) {
                return Err(format!(
                    "unknown actor profile: {}",
                    if target_id.is_empty() { "(empty)" } else { &target_id }
                ));
            }
            let new_name = req
                .get("name")
                .or_else(|| req.get("display_name"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let Some(existing_map) = profiles_map.get(&target_id).and_then(|v| v.as_object()) else {
                return Err(format!("unknown actor profile: {target_id}"));
            };
            let updated = hub_ops::profile_rename_record(existing_map, new_name)?;
            let display_name = updated
                .get("display_name")
                .cloned()
                .unwrap_or(Value::Null);
            profiles_map.insert(target_id.clone(), updated.clone());
            changed = true;
            json!({
                "ok": true,
                "id": target_id,
                "name": display_name,
                "active_profile_id": active_profile_id,
                "profile": updated,
            })
        }
        "get" => {
            if req.get("list").and_then(|v| v.as_bool()) == Some(true) {
                let list: Vec<Value> = profiles_map.values().cloned().collect();
                json!({
                    "ok": true,
                    "active_profile_id": active_profile_id,
                    "profiles": list,
                })
            } else {
                let create = req.get("create").and_then(|v| v.as_bool()).unwrap_or(false);
                let (profile, created) = resolve_or_create_profile(
                    &mut profiles_map,
                    &mut active_profile_id,
                    req,
                    create,
                    read_data_dir,
                )?;
                if created {
                    changed = true;
                }
                if req.get("activate").and_then(|v| v.as_bool()) == Some(true) {
                    if let Some(pid) = profile.get("actor_id").and_then(|v| v.as_str()) {
                        active_profile_id = Some(pid.to_string());
                        changed = true;
                    }
                }
                json!({
                    "ok": true,
                    "profile": profile,
                    "active_profile_id": active_profile_id,
                })
            }
        }
        "set_calibration" => {
            let kind = req
                .get("calibration_kind")
                .or_else(|| req.get("kind"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .or(fallback_kind)
                .unwrap_or("")
                .trim();
            let Some(data) = req.get("data").filter(|v| v.is_object()) else {
                return Err("profile_set_calibration requires a data object".to_string());
            };
            let has_display = req
                .get("display_name")
                .and_then(|v| v.as_str())
                .map(|s| !s.trim().is_empty())
                .unwrap_or(false);
            let (profile, _) = resolve_or_create_profile(
                &mut profiles_map,
                &mut active_profile_id,
                req,
                has_display,
                read_data_dir,
            )?;
            let Some(prof_map) = profile.as_object() else {
                return Err("profile must be an object".to_string());
            };
            let updated =
                profiles::update_calibration_canonical(prof_map, kind, data, read_data_dir)?;
            let pid = updated
                .get("actor_id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            profiles_map.insert(pid.clone(), updated.clone());
            if active_profile_id.is_none() {
                active_profile_id = Some(pid);
            }
            changed = true;
            let setups = updated
                .as_object()
                .map(|m| profiles::list_returnable_setups_canonical(m, read_data_dir))
                .transpose()?
                .unwrap_or(Value::Null);
            json!({
                "ok": true,
                "profile": updated,
                "setups": setups,
            })
        }
        "set_gesture" => {
            let gesture_id = req
                .get("gesture_id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            let Some(action_spec) = req.get("action_spec").filter(|v| v.is_object()) else {
                return Err("profile_set_gesture requires an action_spec object".to_string());
            };
            let has_display = req
                .get("display_name")
                .and_then(|v| v.as_str())
                .map(|s| !s.trim().is_empty())
                .unwrap_or(false);
            let (profile, _) = resolve_or_create_profile(
                &mut profiles_map,
                &mut active_profile_id,
                req,
                has_display,
                read_data_dir,
            )?;
            let Some(prof_map) = profile.as_object() else {
                return Err("profile must be an object".to_string());
            };
            let updated = profiles::set_custom_gesture_canonical(
                prof_map,
                gesture_id,
                action_spec,
                read_data_dir,
            )?;
            let pid = updated
                .get("actor_id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            profiles_map.insert(pid, updated.clone());
            changed = true;
            json!({
                "ok": true,
                "profile": updated,
            })
        }
        "returnable_setups" => {
            let has_display = req
                .get("display_name")
                .and_then(|v| v.as_str())
                .map(|s| !s.trim().is_empty())
                .unwrap_or(false);
            let (profile, created) = resolve_or_create_profile(
                &mut profiles_map,
                &mut active_profile_id,
                req,
                has_display,
                read_data_dir,
            )?;
            if created {
                changed = true;
            }
            let mut resp = Map::new();
            resp.insert("ok".to_string(), Value::Bool(true));
            if let Some(prof_map) = profile.as_object() {
                if let Value::Object(setups_map) =
                    profiles::list_returnable_setups_canonical(prof_map, read_data_dir)?
                {
                    for (k, v) in setups_map {
                        resp.insert(k, v);
                    }
                }
            }
            Value::Object(resp)
        }
        other => return Err(format!("unknown profile state action: {other}")),
    };

    Ok(json!({
        "ok": true,
        "profiles": Value::Object(profiles_map),
        "active_profile_id": active_profile_id,
        "changed": changed,
        "response": response,
    }))
}

// ------------------------------------------------------------------ BYO Models State Reducer

pub fn byo_state_op(
    action: &str,
    store: &Value,
    _req: &Map<String, Value>,
    _read_data_dir: Option<&str>,
) -> Result<Value, String> {
    let models = store
        .get("models")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    match action {
        "list" => Ok(json!({
            "ok": true,
            "store": store,
            "changed": false,
            "response": { "ok": true, "models": models, "providers": [] },
        })),
        other => Err(format!("byo action '{other}' retired — external harnesses manage their own models/providers")),
    }
}

// ------------------------------------------------------------------ Hub Control & WS Validation

pub fn control_preprocess(raw_line: &str, expected_token: Option<&str>) -> Result<Value, String> {
    let parsed: Value =
        serde_json::from_str(raw_line).map_err(|e| format!("invalid json: {e}"))?;
    let mut obj = match parsed {
        Value::Object(m) => m,
        _ => {
            if expected_token.is_some() {
                return Err("unauthorized".to_string());
            }
            return Err("control request must be a JSON object".to_string());
        }
    };
    if let Some(tok) = expected_token {
        let presented = obj.remove("token");
        let Some(p_str) = presented.as_ref().and_then(|v| v.as_str()) else {
            return Err("unauthorized".to_string());
        };
        if !constant_time_eq(p_str.as_bytes(), tok.as_bytes()) {
            return Err("unauthorized".to_string());
        }
    }
    let client = obj.remove("client").unwrap_or(Value::Null);
    let kind = obj.remove("kind").unwrap_or(Value::Null);
    let raw_where = obj.remove("where");
    let cleaned_where = wake::clean_where(raw_where.as_ref());
    let op = obj
        .get("op")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();

    Ok(json!({
        "ok": true,
        "op": op,
        "client": client,
        "kind": kind,
        "where": cleaned_where,
        "req": Value::Object(obj),
    }))
}

pub fn ws_validate_session_create(raw: &str) -> Result<Value, String> {
    let parsed: Value =
        serde_json::from_str(raw).map_err(|_| "invalid session.create".to_string())?;
    let Some(obj) = parsed.as_object() else {
        return Err("invalid session.create".to_string());
    };
    if obj.get("type").and_then(|v| v.as_str()) != Some("session.create") {
        return Err("expected session.create".to_string());
    }
    let Some(data) = obj.get("data").filter(|v| v.is_object()) else {
        return Err("session.create data must be object".to_string());
    };
    Ok(json!({ "ok": true, "data": data }))
}

pub fn listen_validate(
    client: Option<&Value>,
    has_sessions: bool,
    timeout_val: Option<&Value>,
    not_running_msg: &str,
) -> Result<f64, String> {
    let Some(c) = client.and_then(|v| v.as_str()) else {
        return Err("listen needs a client".to_string());
    };
    let _ = c;
    if !has_sessions {
        return Err(not_running_msg.to_string());
    }
    match timeout_val {
        None => Ok(60.0),
        Some(Value::Number(n)) => n
            .as_f64()
            .ok_or_else(|| "invalid timeout_s".to_string()),
        Some(_) => Err("invalid timeout_s".to_string()),
    }
}

pub fn put_prepare(
    req: &Map<String, Value>,
    agent_name: Option<&str>,
    agent_kind: Option<&str>,
    client: Option<&str>,
) -> Value {
    let mut put_req = Map::new();
    for (k, v) in req {
        if k != "op" {
            put_req.insert(k.clone(), v.clone());
        }
    }
    let has_made_by = put_req
        .get("made_by")
        .and_then(|v| v.as_str())
        .map(|s| !s.is_empty())
        .unwrap_or(false);
    if !has_made_by {
        let made_by = agent_name
            .filter(|s| !s.is_empty())
            .or_else(|| agent_kind.filter(|s| !s.is_empty()))
            .or_else(|| client.filter(|s| !s.is_empty()))
            .unwrap_or("person");
        put_req.insert("made_by".to_string(), Value::String(made_by.to_string()));
    }
    Value::Object(put_req)
}

pub fn worker_chat_id(
    req: &Map<String, Value>,
    client: Option<&str>,
    op_name: &str,
) -> Result<String, String> {
    let chat = req
        .get("chat")
        .or_else(|| req.get("session_id"))
        .and_then(|v| v.as_str())
        .or(client)
        .unwrap_or("")
        .trim();
    if chat.is_empty() {
        return Err(format!("{op_name} requires chat or client"));
    }
    Ok(chat.to_string())
}

pub fn voice_gate_validate(req: &Map<String, Value>) -> Result<bool, String> {
    req.get("enabled")
        .and_then(|v| v.as_bool())
        .ok_or_else(|| "voice_gate_set requires a boolean 'enabled' field".to_string())
}

pub fn status_payload(
    sessions: usize,
    actors: usize,
    voice_gate_enabled: bool,
    bridge_url: &str,
    bridge_ws_url: &str,
) -> Value {
    json!({
        "ok": true,
        "sessions": sessions,
        "actors": actors,
        "voice_gate_enabled": voice_gate_enabled,
        "screen_layer_url": bridge_url,
        "screen_layer_ws_url": bridge_ws_url,
    })
}

pub fn busy_session_patch(
    sessions: &[Value],
    session_id: &str,
    actor_name: &str,
    supports_steer: bool,
    harness: Option<&str>,
    append_if_missing: bool,
) -> Vec<Value> {
    let mut out = sessions.to_vec();
    let mut found = false;
    for row in &mut out {
        if row.get("session_id").and_then(|v| v.as_str()) == Some(session_id) {
            found = true;
            if let Some(obj) = row.as_object_mut() {
                obj.insert("state".to_string(), Value::String("busy".to_string()));
                if supports_steer {
                    obj.insert("supports_steer".to_string(), Value::Bool(true));
                }
            }
        }
    }
    if !found && append_if_missing {
        out.push(json!({
            "session_id": session_id,
            "actor": actor_name,
            "state": "busy",
            "space": "screen",
            "supports_steer": supports_steer,
            "harness": harness,
        }));
    }
    out
}

// ------------------------------------------------------------------ Space-Layers Request Normalizers

const GRANT_FIELDS: &[&str] = &[
    "space_id",
    "actor_id",
    "role",
    "actor_kind",
    "state",
    "invited",
    "held_access",
    "revoked_at",
    "expires_at",
    "granted_by",
    "updated_at",
];

pub fn space_layer_grant_prepare(req: &Map<String, Value>) -> Value {
    let configure = if req.get("join_rows").map(|v| !v.is_null()).unwrap_or(false)
        || req.get("space_owner").map(|v| !v.is_null()).unwrap_or(false)
        || req.get("title").map(|v| !v.is_null()).unwrap_or(false)
    {
        json!({
            "space_id": req.get("space_id").cloned().unwrap_or(Value::Null),
            "owner": req.get("space_owner").cloned().unwrap_or(Value::Null),
            "join_rows": req.get("join_rows").cloned().unwrap_or(Value::Null),
            "title": req.get("title").cloned().unwrap_or(Value::Null),
        })
    } else {
        Value::Null
    };

    let mut grant_payload = Map::new();
    for &k in GRANT_FIELDS {
        if let Some(v) = req.get(k) {
            grant_payload.insert(k.to_string(), v.clone());
        }
    }
    json!({
        "configure": configure,
        "grant_payload": Value::Object(grant_payload),
        "now": req.get("now").cloned().unwrap_or(Value::Null),
    })
}

pub fn space_layer_publish_prepare(req: &Map<String, Value>) -> Value {
    let item = if let Some(it) = req.get("item").filter(|v| v.is_object()) {
        it.clone()
    } else {
        let mut m = Map::new();
        for (k, v) in req {
            if !matches!(k.as_str(), "op" | "requester_actor_id" | "now") {
                m.insert(k.clone(), v.clone());
            }
        }
        Value::Object(m)
    };
    json!({
        "item": item,
        "requester_actor_id": req.get("requester_actor_id").cloned().unwrap_or(Value::Null),
        "now": req.get("now").cloned().unwrap_or(Value::Null),
    })
}

pub fn space_layer_sync_mode(req: &Map<String, Value>) -> Result<String, String> {
    let mode = match req.get("mode").and_then(|v| v.as_str()) {
        Some(m) => m.to_string(),
        None => {
            if req.contains_key("snapshot") || req.contains_key("source") {
                "merge".to_string()
            } else {
                "export".to_string()
            }
        }
    };
    match mode.as_str() {
        "export" | "merge" => Ok(mode),
        other => Err(format!("unknown space_layer_sync mode: '{other}'")),
    }
}

pub fn gesture_bindings_prepare(req: &Map<String, Value>) -> Result<Value, String> {
    let profile_id = req.get("profile_id").cloned().unwrap_or(Value::Null);
    let has_profile = profile_id
        .as_str()
        .map(|s| !s.is_empty())
        .unwrap_or(false);
    let overrides = req.get("overrides").cloned().unwrap_or(Value::Null);
    if !overrides.is_null() && !has_profile {
        return Err("profile_id is required when registering gesture overrides".to_string());
    }
    Ok(json!({
        "profile_id": profile_id,
        "overrides": overrides,
        "gesture": req.get("gesture").cloned().unwrap_or(Value::Null),
    }))
}

// ------------------------------------------------------------------ Board File Atomic Persistence

pub fn save_board_file_atomic(path: &Path, board: &Value) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("create board dir failed: {e}"))?;
        }
    }
    let tmp_name = format!(
        "{}.tmp",
        path.file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("screen-board.json")
    );
    let tmp_path = path.with_file_name(tmp_name);
    let encoded =
        serde_json::to_string_pretty(board).map_err(|e| format!("serialize board failed: {e}"))?;
    fs::write(&tmp_path, encoded).map_err(|e| format!("write board tmp failed: {e}"))?;
    fs::rename(&tmp_path, path).map_err(|e| format!("rename board failed: {e}"))?;
    Ok(())
}

pub fn load_board_file_raw(path: &Path) -> Result<Option<Value>, String> {
    if !path.exists() {
        return Ok(None);
    }
    let raw = fs::read_to_string(path).map_err(|e| format!("read board failed: {e}"))?;
    let parsed: Value =
        serde_json::from_str(&raw).map_err(|e| format!("parse board json failed: {e}"))?;
    Ok(Some(parsed))
}

// ------------------------------------------------------------------ Unified FFI Dispatcher

pub fn dispatch_lifecycle_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "hub_profile_slug" => {
            let empty = Map::new();
            let profile = req.get("profile").and_then(|v| v.as_object()).unwrap_or(&empty);
            Some(json!({ "ok": true, "slug": profile_slug(profile) }))
        }
        "hub_profile_state_op" => {
            let action = req.get("action").and_then(|v| v.as_str()).unwrap_or("");
            let profiles_map = req
                .get("profiles")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let active_id = req
                .get("active_profile_id")
                .and_then(|v| v.as_str())
                .map(String::from);
            let empty = Map::new();
            let inner = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            let fallback_kind = req.get("fallback_kind").and_then(|v| v.as_str());
            let rd = req.get("read_data_dir").and_then(|v| v.as_str());
            match profile_state_op(action, profiles_map, active_id, inner, fallback_kind, rd) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_byo_state_op" => {
            let action = req.get("action").and_then(|v| v.as_str()).unwrap_or("");
            let default_store = json!({ "schema_version": 1, "models": [] });
            let store = req.get("store").unwrap_or(&default_store);
            let empty = Map::new();
            let inner = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            let rd = req.get("read_data_dir").and_then(|v| v.as_str());
            match byo_state_op(action, store, inner, rd) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_control_preprocess" => {
            let raw_line = req.get("raw_line").and_then(|v| v.as_str()).unwrap_or("");
            let expected = req.get("token").and_then(|v| v.as_str());
            match control_preprocess(raw_line, expected) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_ws_validate_session_create" => {
            let raw = req.get("raw").and_then(|v| v.as_str()).unwrap_or("");
            match ws_validate_session_create(raw) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_listen_validate" => {
            let client = req.get("client");
            let has_sessions = req
                .get("has_sessions")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let timeout_val = req.get("timeout_s");
            let not_running = req
                .get("not_running")
                .and_then(|v| v.as_str())
                .unwrap_or("xdive is not open");
            match listen_validate(client, has_sessions, timeout_val, not_running) {
                Ok(ts) => Some(json!({ "ok": true, "timeout_s": ts })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_put_prepare" => {
            let empty = Map::new();
            let inner = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            let agent_name = req.get("agent_name").and_then(|v| v.as_str());
            let agent_kind = req.get("agent_kind").and_then(|v| v.as_str());
            let client = req.get("client").and_then(|v| v.as_str());
            Some(json!({
                "ok": true,
                "put_req": put_prepare(inner, agent_name, agent_kind, client),
            }))
        }
        "hub_worker_chat_id" => {
            let empty = Map::new();
            let inner = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            let client = req.get("client").and_then(|v| v.as_str());
            let op_name = req
                .get("op_name")
                .and_then(|v| v.as_str())
                .unwrap_or("worker_busy");
            match worker_chat_id(inner, client, op_name) {
                Ok(chat) => Some(json!({ "ok": true, "chat": chat })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_voice_gate_validate" => {
            let empty = Map::new();
            let inner = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            match voice_gate_validate(inner) {
                Ok(enabled) => Some(json!({ "ok": true, "enabled": enabled })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_status_payload" => {
            let sessions = req.get("sessions").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
            let actors = req.get("actors").and_then(|v| v.as_u64()).unwrap_or(0) as usize;
            let voice_gate_enabled = req
                .get("voice_gate_enabled")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let bridge_url = req.get("bridge_url").and_then(|v| v.as_str()).unwrap_or("");
            let bridge_ws_url = req
                .get("bridge_ws_url")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            Some(json!({
                "ok": true,
                "value": status_payload(sessions, actors, voice_gate_enabled, bridge_url, bridge_ws_url),
            }))
        }
        "hub_busy_session_patch" => {
            let sessions = req
                .get("sessions")
                .and_then(|v| v.as_array())
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            let session_id = req.get("session_id").and_then(|v| v.as_str()).unwrap_or("");
            let actor_name = req.get("actor_name").and_then(|v| v.as_str()).unwrap_or("worker");
            let supports_steer = req
                .get("supports_steer")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let harness = req.get("harness").and_then(|v| v.as_str());
            let append = req
                .get("append_if_missing")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            Some(json!({
                "ok": true,
                "sessions": busy_session_patch(sessions, session_id, actor_name, supports_steer, harness, append),
            }))
        }
        "space_layer_grant_prepare" => {
            let empty = Map::new();
            let inner = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            Some(json!({ "ok": true, "prepared": space_layer_grant_prepare(inner) }))
        }
        "space_layer_publish_prepare" => {
            let empty = Map::new();
            let inner = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            Some(json!({ "ok": true, "prepared": space_layer_publish_prepare(inner) }))
        }
        "space_layer_sync_mode" => {
            let empty = Map::new();
            let inner = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            match space_layer_sync_mode(inner) {
                Ok(mode) => Some(json!({ "ok": true, "mode": mode })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "gesture_bindings_prepare" => {
            let empty = Map::new();
            let inner = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            match gesture_bindings_prepare(inner) {
                Ok(prepared) => Some(json!({ "ok": true, "prepared": prepared })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "placed_items_save_board_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            let board = req.get("board").unwrap_or(&Value::Null);
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            match save_board_file_atomic(Path::new(path), board) {
                Ok(()) => Some(json!({ "ok": true })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "placed_items_load_board_raw" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            match load_board_file_raw(Path::new(path)) {
                Ok(Some(record)) => Some(json!({ "ok": true, "exists": true, "record": record })),
                Ok(None) => Some(json!({ "ok": true, "exists": false, "record": Value::Null })),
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
    fn profile_state_reducer_matches_hub_contract() {
        // Profile create -> rename -> select
        let created = profile_state_op(
            "create",
            Map::new(),
            None,
            json!({"name": "Brian", "actor_kind": "human"}).as_object().unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(created["changed"], true);
        let pid = created["response"]["id"].as_str().unwrap().to_string();
        let profiles_map = created["profiles"].as_object().unwrap().clone();

        let renamed = profile_state_op(
            "rename",
            profiles_map,
            Some(pid.clone()),
            json!({"id": pid, "name": "Brian A"}).as_object().unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(renamed["response"]["name"], "Brian A");
    }

    #[test]
    fn control_preprocess_and_space_layers_and_board_io_match_contract() {
        let pre = control_preprocess(
            r#"{"op":"status","token":"secret123","client":"mcp_1","kind":"codex","where":{"CODEX_THREAD_ID":"th-1","BAD":"no spaces!"}}"#,
            Some("secret123"),
        )
        .unwrap();
        assert_eq!(pre["op"], "status");
        assert_eq!(pre["client"], "mcp_1");
        assert_eq!(pre["where"]["CODEX_THREAD_ID"], "th-1");
        assert!(pre["where"].get("BAD").is_none());

        assert!(control_preprocess(r#"{"op":"status","token":"wrong"}"#, Some("secret123")).is_err());

        assert_eq!(
            space_layer_sync_mode(json!({"snapshot": {}}).as_object().unwrap()).unwrap(),
            "merge"
        );
        assert_eq!(
            space_layer_sync_mode(json!({"space_id": "s1"}).as_object().unwrap()).unwrap(),
            "export"
        );
        assert!(space_layer_sync_mode(json!({"mode": "bad"}).as_object().unwrap()).is_err());

        assert!(gesture_bindings_prepare(json!({"overrides": {"pinch": "click"}}).as_object().unwrap()).is_err());

        let tmp = std::env::temp_dir().join(format!(
            "xdive-board-io-test-{}.json",
            crate::state::now_epoch_ms()
        ));
        save_board_file_atomic(&tmp, &json!({"version": 1, "items": []})).unwrap();
        let loaded = load_board_file_raw(&tmp).unwrap().unwrap();
        assert_eq!(loaded["version"], 1);
        let _ = fs::remove_file(&tmp);
    }
}
