//! Native arm64 Rust Hub Server Subsystems for `xdive-daemon`.
//!
//! Single authority (L101) replacing duplicated pure-Python logic in:
//! - `src/xdive/server/__init__.py` (owner-token HMAC proof & nonce guard, anonymous MCP row hygiene,
//!   `actors_live` / `actor_leave` / `targeted_actors`, drop-send payload & delivery formatting,
//!   proactive suggestion card & decision prep, profile lifecycle state helpers, tours card/demo builders)
//! - `src/xdive/server/tours.py` (tours JSON loading, merging, lookup, voice-phrase matching)
//! - `src/xdive/server/harnesses_and_byo.py` (atomic `0600` BYO models store persistence)
//! - `src/xdive/server/seats.py` (seat-names loading & legacy migration)
//! - `src/xdive/migrate.py` (idempotent folder & home directory migration)

use crate::profiles::{slugify, summarize_profile};
use crate::state::{constant_time_eq, default_decision_choices, now_iso_utc};
use crate::ws::owner_proof as ws_owner_proof;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

// ------------------------------------------------------------------ Owner Token Auth

pub const OWNER_APP_ROLE: &str = "xdive owner app\n";
pub const OWNER_BRAIN_ROLE: &str = "xdive owner brain\n";

pub fn valid_nonce(nonce: &str) -> bool {
    let len = nonce.len();
    (32..=128).contains(&len) && nonce.is_ascii() && nonce.bytes().all(|b| b.is_ascii_alphanumeric())
}

pub fn verify_owner_proof(
    token: Option<&str>,
    nonce: Option<&str>,
    presented: Option<&str>,
    used_nonces: &HashSet<String>,
) -> Option<String> {
    let token = token?;
    let nonce = nonce?;
    let presented = presented?;
    if !valid_nonce(nonce) || used_nonces.contains(nonce) {
        return None;
    }
    let expected = ws_owner_proof(token, OWNER_APP_ROLE, nonce);
    if !constant_time_eq(presented.as_bytes(), expected.as_bytes()) {
        return None;
    }
    Some(ws_owner_proof(token, OWNER_BRAIN_ROLE, nonce))
}

// ------------------------------------------------------------------ Actor Hygiene & Leave/Targeting

pub fn is_anonymous_mcp_transport_row(row: &Value) -> bool {
    let bytes = row
        .get("name")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .as_bytes();
    bytes.len() >= 12
        && bytes[..4].eq_ignore_ascii_case(b"mcp_")
        && bytes[4..].iter().all(|b| b.is_ascii_hexdigit())
}

pub fn ensure_on_call(rows: &[Value]) -> Vec<Value> {
    let mut filtered = Vec::with_capacity(rows.len());
    for row in rows {
        if is_anonymous_mcp_transport_row(row) {
            continue;
        }
        let mut cloned = row.clone();
        if let Some(obj) = cloned.as_object_mut() {
            let has_bool = obj.get("on_call").map(|v| v.is_boolean()).unwrap_or(false);
            if !has_bool {
                let is_on_call = obj.get("source").and_then(|v| v.as_str()) == Some("socket")
                    || obj.get("transport").and_then(|v| v.as_str()) == Some("socket")
                    || obj
                        .get("id")
                        .and_then(|v| v.as_str())
                        .map(|s| s.starts_with("present:"))
                        .unwrap_or(false);
                obj.insert("on_call".to_string(), Value::Bool(is_on_call));
            }
        }
        filtered.push(cloned);
    }
    filtered
}

pub fn actors_live_summary(rows: &[Value]) -> Value {
    let actors = ensure_on_call(rows);
    let on_call_count = actors
        .iter()
        .filter(|a| a.get("on_call").and_then(|v| v.as_bool()) == Some(true))
        .count();
    let mut prov_set: HashSet<String> = HashSet::new();
    for a in &actors {
        if let Some(p) = a.get("provider").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            prov_set.insert(p.to_string());
        }
    }
    let mut providers: Vec<String> = prov_set.into_iter().collect();
    providers.sort();
    json!({
        "ok": true,
        "actors": actors,
        "count": actors.len(),
        "on_call_count": on_call_count,
        "providers": providers,
    })
}

pub fn actor_leave_ids(
    target: &str,
    resolved_client_id: Option<&str>,
    listener_keys: &[String],
) -> Result<(Vec<String>, Vec<String>), String> {
    let clean = target.trim();
    if clean.is_empty() {
        return Err("actor_leave requires actor_id".to_string());
    }
    let mut client_ids: HashSet<String> = HashSet::new();
    let add_with_base = |set: &mut HashSet<String>, cid: &str| {
        if !cid.is_empty() {
            set.insert(cid.to_string());
            let base = cid.split('#').next().unwrap_or(cid);
            if !base.is_empty() {
                set.insert(base.to_string());
            }
        }
    };
    if let Some(rcid) = resolved_client_id.filter(|s| !s.is_empty()) {
        add_with_base(&mut client_ids, rcid);
    }
    if let Some(cid) = clean.strip_prefix("present:") {
        add_with_base(&mut client_ids, cid);
    }
    if listener_keys.iter().any(|k| k == clean) {
        add_with_base(&mut client_ids, clean);
    }

    let mut matching_listeners = Vec::new();
    for lid in listener_keys {
        let base = lid.split('#').next().unwrap_or(lid.as_str());
        if client_ids.contains(lid) || client_ids.contains(base) {
            matching_listeners.push(lid.clone());
        }
    }
    let mut cids: Vec<String> = client_ids.into_iter().collect();
    cids.sort();
    Ok((cids, matching_listeners))
}

pub fn normalize_targeted_actor_ids(raw: Option<&Value>) -> Result<Vec<String>, String> {
    let Some(val) = raw else {
        return Ok(Vec::new());
    };
    if val.is_null() {
        return Ok(Vec::new());
    }
    let Some(arr) = val.as_array() else {
        return Err("targeted_actor_ids must be a list of actor ids".to_string());
    };
    let mut seen: HashSet<String> = HashSet::new();
    let mut out = Vec::new();
    for item in arr {
        if let Some(s) = item.as_str().map(str::trim).filter(|s| !s.is_empty()) {
            if seen.insert(s.to_string()) {
                out.push(s.to_string());
            }
        }
    }
    Ok(out)
}

pub fn targeted_actors_payload(targeted: &[String]) -> Value {
    json!({
        "ok": true,
        "targeted_actor_ids": targeted,
        "mode": if targeted.is_empty() { "all" } else { "subset" },
        "count": targeted.len(),
    })
}

// ------------------------------------------------------------------ Kicked Actors Rejoin-Block

pub const KICKED_REFUSAL_ERROR: &str =
    "This participant was kicked from the call. Re-invite to rejoin.";
pub const KICKED_ACTORS_FILENAME: &str = "kicked-actors.json";

/// Expand a raw actor/client/thread identifier into canonical lowercase match keys.
/// Strips optional `present:` prefix and adds the base id before `#` when present.
pub fn normalize_kick_key(raw: &str) -> Vec<String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let mut keys: Vec<String> = Vec::new();
    let mut push_unique = |val: &str| {
        if !val.is_empty() && !keys.iter().any(|k| k == val) {
            keys.push(val.to_string());
        }
    };
    push_unique(&trimmed);
    if let Some(stripped) = trimmed.strip_prefix("present:") {
        push_unique(stripped);
        if let Some(base) = stripped.split('#').next() {
            push_unique(base);
        }
    }
    if let Some(base) = trimmed.split('#').next() {
        push_unique(base);
        if let Some(base_stripped) = base.strip_prefix("present:") {
            push_unique(base_stripped);
        }
    }
    keys
}

/// Extract canonical kick/unkick match keys from a request map and optional socket client id.
pub fn kicked_req_keys(req: &Map<String, Value>, client: Option<&str>) -> Vec<String> {
    let mut set: HashSet<String> = HashSet::new();
    let mut add_raw = |raw: &str| {
        for k in normalize_kick_key(raw) {
            set.insert(k);
        }
    };
    if let Some(c) = client {
        add_raw(c);
    }
    for field in ["actor_id", "id", "client", "name", "thread_id", "session_id"] {
        if let Some(s) = req.get(field).and_then(|v| v.as_str()) {
            add_raw(s);
        }
    }
    if let Some(w) = req.get("where").and_then(|v| v.as_object()) {
        for field in ["thread_id", "session_id", "client", "id"] {
            if let Some(s) = w.get(field).and_then(|v| v.as_str()) {
                add_raw(s);
            }
        }
    }
    let mut out: Vec<String> = set.into_iter().collect();
    out.sort();
    out
}

/// Return true if a persisted kicked entry matches any key in `candidate_keys`.
pub fn kicked_entry_matches_keys(entry: &Value, candidate_keys: &HashSet<String>) -> bool {
    if candidate_keys.is_empty() {
        return false;
    }
    if let Some(aid) = entry.get("actor_id").and_then(|v| v.as_str()) {
        for k in normalize_kick_key(aid) {
            if candidate_keys.contains(&k) {
                return true;
            }
        }
    }
    if let Some(arr) = entry.get("keys").and_then(|v| v.as_array()) {
        for item in arr {
            if let Some(s) = item.as_str() {
                for k in normalize_kick_key(s) {
                    if candidate_keys.contains(&k) {
                        return true;
                    }
                }
            }
        }
    }
    false
}

/// Return true if any entry in `entries` blocks any identifier in `candidate_keys`.
pub fn is_kicked_by_keys(entries: &[Value], candidate_keys: &[String]) -> bool {
    if entries.is_empty() || candidate_keys.is_empty() {
        return false;
    }
    let mut expanded: HashSet<String> = HashSet::new();
    for raw in candidate_keys {
        for k in normalize_kick_key(raw) {
            expanded.insert(k);
        }
    }
    if expanded.is_empty() {
        return false;
    }
    entries.iter().any(|e| kicked_entry_matches_keys(e, &expanded))
}

/// Load kicked-actor entries from disk (tolerates missing or malformed files).
pub fn kicked_actors_load_file(path: &Path) -> Vec<Value> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let Ok(parsed) = serde_json::from_str::<Value>(&raw) else {
        return Vec::new();
    };
    let arr_opt = if let Some(arr) = parsed.as_array() {
        Some(arr)
    } else {
        parsed.get("kicked").and_then(|v| v.as_array())
    };
    let Some(arr) = arr_opt else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in arr {
        if let Some(s) = item.as_str() {
            let keys = normalize_kick_key(s);
            if !keys.is_empty() {
                out.push(json!({
                    "actor_id": s.trim(),
                    "keys": keys,
                }));
            }
        } else if let Some(obj) = item.as_object() {
            let mut key_set: HashSet<String> = HashSet::new();
            if let Some(aid) = obj.get("actor_id").and_then(|v| v.as_str()) {
                for k in normalize_kick_key(aid) {
                    key_set.insert(k);
                }
            }
            if let Some(keys) = obj.get("keys").and_then(|v| v.as_array()) {
                for kv in keys {
                    if let Some(s) = kv.as_str() {
                        for k in normalize_kick_key(s) {
                            key_set.insert(k);
                        }
                    }
                }
            }
            if !key_set.is_empty() {
                let mut sorted_keys: Vec<String> = key_set.into_iter().collect();
                sorted_keys.sort();
                let actor_id = obj
                    .get("actor_id")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&sorted_keys[0])
                    .to_string();
                let mut entry = json!({
                    "actor_id": actor_id,
                    "keys": sorted_keys,
                });
                if let Some(ts) = obj.get("kicked_at").cloned() {
                    entry["kicked_at"] = ts;
                }
                out.push(entry);
            }
        }
    }
    out
}

/// Atomically persist kicked-actor entries to `path` with mode `0600` on Unix.
pub fn kicked_actors_save_file(path: &Path, entries: &[Value]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir failed: {e}"))?;
        }
    }
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(KICKED_ACTORS_FILENAME);
    let tmp_path = path.with_file_name(format!("{file_name}.{}.tmp", std::process::id()));
    let payload = json!({
        "schema_version": 1,
        "kicked": entries,
    });
    let text = serde_json::to_string_pretty(&payload).map_err(|e| format!("serialize failed: {e}"))?;
    if let Err(e) = fs::write(&tmp_path, text) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("write tmp failed: {e}"));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600));
    }
    if let Err(e) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("atomic rename failed: {e}"));
    }
    Ok(())
}

// ------------------------------------------------------------------ Drop-Send Normalization & Delivery

pub fn drop_send_prepare(
    req: &Map<String, Value>,
    client: Option<&str>,
    kind: Option<&str>,
) -> Value {
    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("");
    let mut op_req = req.clone();
    if let Some(k) = kind {
        if !op_req.contains_key("kind") && (op == "roster_upsert" || op == "drop_send" || client.is_none()) {
            op_req.insert("kind".to_string(), Value::String(k.to_string()));
        }
    }
    if op != "drop_send" {
        return json!({
            "ok": true,
            "is_drop_send": false,
            "op_req": op_req,
            "sender": "",
            "target": "",
            "is_local_owner": false,
        });
    }

    let missing_to = op_req
        .get("to_actor_id")
        .map(|v| v.is_null() || v.as_str().map(|s| s.is_empty()).unwrap_or(false))
        .unwrap_or(true);
    if missing_to {
        if let Some(t) = op_req.get("target_actor_id").cloned() {
            if !t.is_null() && !t.as_str().map(|s| s.is_empty()).unwrap_or(false) {
                op_req.insert("to_actor_id".to_string(), t);
            }
        }
    }

    if op_req.get("payload").map(|v| v.is_null()).unwrap_or(true) {
        let mut built = Map::new();
        if let Some(t) = op_req.get("text").filter(|v| !v.is_null()) {
            let s = match t.as_str() {
                Some(ss) => ss.to_string(),
                None => t.to_string(),
            };
            built.insert("text".to_string(), Value::String(s));
        }
        if let Some(strokes) = op_req.get("strokes").and_then(|v| v.as_array()) {
            built.insert("strokes".to_string(), Value::Array(strokes.clone()));
            built.insert("stroke_count".to_string(), json!(strokes.len()));
        }
        if !built.is_empty() {
            op_req.insert("payload".to_string(), Value::Object(built));
        }
    }

    let missing_pk = op_req
        .get("payload_kind")
        .map(|v| v.is_null() || v.as_str().map(|s| s.is_empty()).unwrap_or(false))
        .unwrap_or(true);
    let missing_k = op_req
        .get("kind")
        .map(|v| v.is_null() || v.as_str().map(|s| s.is_empty()).unwrap_or(false))
        .unwrap_or(true);
    if missing_pk && missing_k {
        let payload_obj = op_req.get("payload").and_then(|v| v.as_object());
        let has_strokes = payload_obj
            .and_then(|p| p.get("strokes"))
            .and_then(|v| v.as_array())
            .map(|a| !a.is_empty())
            .unwrap_or(false);
        let has_text = payload_obj
            .and_then(|p| p.get("text"))
            .and_then(|v| v.as_str())
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);
        let pk = if has_strokes && has_text {
            "annotated_note"
        } else if has_strokes {
            "drawing"
        } else {
            "note"
        };
        op_req.insert("payload_kind".to_string(), Value::String(pk.to_string()));
    }

    let sender = op_req
        .get("from_actor_id")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .or(client)
        .unwrap_or("")
        .trim()
        .to_string();
    let target = op_req
        .get("to_actor_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    let is_local_owner = client.is_none() && (sender.is_empty() || sender == "actor:local");

    json!({
        "ok": true,
        "is_drop_send": true,
        "op_req": op_req,
        "sender": sender,
        "target": target,
        "is_local_owner": is_local_owner,
    })
}

pub fn drop_send_delivery(payload: Option<&Value>, drop_id: Option<&str>, payload_kind: Option<&str>) -> Value {
    let mut note_text = String::new();
    let mut strokes: Vec<Value> = Vec::new();
    if let Some(p) = payload {
        if let Some(obj) = p.as_object() {
            if let Some(t) = obj.get("text").and_then(|v| v.as_str()) {
                note_text = t.trim().to_string();
            }
            if let Some(arr) = obj.get("strokes").and_then(|v| v.as_array()) {
                strokes = arr.clone();
            }
        } else if let Some(s) = p.as_str() {
            note_text = s.trim().to_string();
        }
    }
    let delivery_text = if !note_text.is_empty() && !strokes.is_empty() {
        format!("[Surface drop + {} sketch stroke(s)] {note_text}", strokes.len())
    } else if !strokes.is_empty() {
        format!("[Surface sketch drop: {} stroke(s)]", strokes.len())
    } else if !note_text.is_empty() {
        format!("[Surface drop] {note_text}")
    } else {
        let pk = payload_kind.filter(|s| !s.is_empty()).unwrap_or("item");
        format!("[Surface drop: {pk}]")
    };
    let modality = if strokes.is_empty() { "text" } else { "gesture" };
    let drop_gesture = if strokes.is_empty() {
        Value::Null
    } else {
        json!({
            "kind": "surface_drop_sketch",
            "drop_id": drop_id,
            "stroke_count": strokes.len(),
            "strokes": strokes,
        })
    };
    json!({
        "ok": true,
        "delivery_text": delivery_text,
        "modality": modality,
        "drop_gesture": drop_gesture,
    })
}

// ------------------------------------------------------------------ Proactive Suggestion Card & Decision Prep

pub fn proactive_build_card(req: &Map<String, Value>, obs: &Map<String, Value>, suggestion: &Map<String, Value>) -> Value {
    let sid = suggestion
        .get("suggestion_id")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let mut source_refs: Vec<Value> = req
        .get("source_refs")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
        .or_else(|| suggestion.get("source_refs").and_then(|v| v.as_array()).filter(|a| !a.is_empty()))
        .cloned()
        .unwrap_or_default();
    if source_refs.is_empty() {
        if let Some(app) = obs.get("app").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            let wt = obs.get("window_title").and_then(|v| v.as_str()).unwrap_or("");
            let label = if wt.is_empty() {
                app.to_string()
            } else {
                format!("{app}: {wt}")
            };
            source_refs.push(json!({ "label": label, "kind": "observation" }));
        }
    }
    let choices: Value = req
        .get("choices")
        .filter(|v| v.as_array().map(|a| !a.is_empty()).unwrap_or(false))
        .or_else(|| suggestion.get("choices").filter(|v| v.as_array().map(|a| !a.is_empty()).unwrap_or(false)))
        .cloned()
        .unwrap_or_else(|| serde_json::to_value(default_decision_choices()).unwrap_or(json!([])));
    let summary_text = suggestion
        .get("summary")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .or_else(|| suggestion.get("action_summary").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
        .or_else(|| suggestion.get("action_text").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
        .unwrap_or("");
    let title = suggestion
        .get("title")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("Suggested Next Step");
    let worker_id = req
        .get("worker_id")
        .filter(|v| !v.is_null())
        .or_else(|| suggestion.get("worker_id"))
        .cloned()
        .unwrap_or(Value::Null);
    let rule_pattern = req
        .get("rule_pattern")
        .filter(|v| !v.is_null())
        .or_else(|| suggestion.get("rule_pattern").filter(|v| !v.is_null()))
        .or_else(|| suggestion.get("title"))
        .cloned()
        .unwrap_or(Value::Null);
    let confidence = suggestion.get("confidence").cloned().unwrap_or(Value::Null);
    let status = suggestion
        .get("status")
        .and_then(|v| v.as_str())
        .unwrap_or("pending_approval");
    let metadata = json!({
        "suggestion_id": sid,
        "decision_id": sid,
        "status": status,
        "source_refs": source_refs,
        "choices": choices,
        "worker_id": worker_id,
        "rule_pattern": rule_pattern,
        "confidence": confidence,
    });
    let card_req = json!({
        "space": "screen",
        "item_kind": "card",
        "item_id": format!("proactive:{sid}"),
        "title": title,
        "text": format!("{summary_text}\n(Approval required — never runs on its own)"),
        "persistence": "persistent",
        "made_by": "proactive-next-step",
        "metadata": metadata,
    });
    let bridge_extra = json!({
        "decision_id": sid,
        "source_refs": metadata["source_refs"],
        "choices": metadata["choices"],
        "worker_id": metadata["worker_id"],
        "rule_pattern": metadata["rule_pattern"],
        "metadata": metadata,
    });
    json!({
        "ok": true,
        "card_req": card_req,
        "bridge_extra": bridge_extra,
    })
}

pub fn proactive_decide_validate(req: &Map<String, Value>, has_pending: bool) -> Result<Value, String> {
    let sid = req
        .get("suggestion_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    let decision = req
        .get("decision")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if sid.is_empty() || !has_pending {
        let shown = if sid.is_empty() { "(missing)" } else { sid };
        return Err(format!("unknown pending suggestion: {shown}"));
    }
    if !matches!(decision.as_str(), "approve" | "dismiss" | "always_auto_run" | "jump_to_worker") {
        return Err("decision must be 'approve', 'dismiss', 'always_auto_run', or 'jump_to_worker'".to_string());
    }
    let actor = req
        .get("actor")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("person");
    let modality = req
        .get("modality")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("proactive_approved");
    let canonical_verdict = if decision == "approve" || decision == "always_auto_run" {
        "approved"
    } else {
        "dismissed"
    };
    Ok(json!({
        "ok": true,
        "sid": sid,
        "decision": decision,
        "actor": actor,
        "modality": modality,
        "canonical_verdict": canonical_verdict,
    }))
}

// ------------------------------------------------------------------ Tours Catalog, Lookup & Card Builders

pub fn tours_load_file(path: &Path) -> Result<Vec<Value>, String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("failed to read tours file: {e}"))?;
    let data: Value = serde_json::from_str(&raw).map_err(|e| format!("invalid tours JSON: {e}"))?;
    let tours = if let Some(obj) = data.as_object() {
        obj.get("tours")
    } else {
        Some(&data)
    };
    match tours.and_then(|v| v.as_array()) {
        Some(arr) => Ok(arr.clone()),
        None => Err("tours.json must contain a list of walkthrough-definition records".to_string()),
    }
}

pub fn tours_merge(static_tours: &[Value], dynamic_tours: &Map<String, Value>) -> Vec<Value> {
    let mut order: Vec<String> = Vec::new();
    let mut by_id: HashMap<String, Value> = HashMap::new();
    for t in static_tours {
        if let Some(tid) = t.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            if !by_id.contains_key(tid) {
                order.push(tid.to_string());
            }
            by_id.insert(tid.to_string(), t.clone());
        }
    }
    for (tid, t) in dynamic_tours {
        if !by_id.contains_key(tid) {
            order.push(tid.clone());
        }
        by_id.insert(tid.clone(), t.clone());
    }
    order.into_iter().filter_map(|k| by_id.remove(&k)).collect()
}

pub fn tours_get(tours: &[Value], tour_id: Option<&str>) -> Result<Value, String> {
    if tours.is_empty() {
        return Err("no tours defined".to_string());
    }
    match tour_id.filter(|s| !s.is_empty()) {
        None => Ok(tours[0].clone()),
        Some(tid) => tours
            .iter()
            .find(|t| t.get("id").and_then(|v| v.as_str()) == Some(tid))
            .cloned()
            .ok_or_else(|| format!("unknown tour: {tid}")),
    }
}

pub fn tours_match_voice_phrase(tours: &[Value], text: &str) -> Option<String> {
    let norm: String = text
        .trim()
        .to_ascii_lowercase()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if norm.is_empty() {
        return None;
    }
    for tour in tours {
        if let Some(phrases) = tour.get("voice_phrases").and_then(|v| v.as_array()) {
            for p in phrases {
                if let Some(ps) = p.as_str() {
                    if norm.contains(&ps.to_ascii_lowercase()) {
                        return tour.get("id").and_then(|v| v.as_str()).map(String::from);
                    }
                }
            }
        }
    }
    None
}

pub fn tours_list_summary(tours: &[Value]) -> Vec<Value> {
    tours
        .iter()
        .map(|t| {
            let steps = t
                .get("steps")
                .and_then(|v| v.as_array())
                .map(|a| a.len())
                .unwrap_or(0);
            json!({
                "id": t.get("id").cloned().unwrap_or(Value::Null),
                "title": t.get("title").cloned().unwrap_or(Value::Null),
                "summary": t.get("summary").cloned().unwrap_or(Value::Null),
                "category": t.get("category").and_then(|v| v.as_str()).unwrap_or("onboarding"),
                "returnable": t.get("returnable").and_then(|v| v.as_bool()).unwrap_or(true),
                "steps": steps,
            })
        })
        .collect()
}

pub fn tours_render_card_req(
    tour: &Value,
    step: Option<&Value>,
    cursor: &Value,
    demo_note: Option<&str>,
) -> Value {
    let is_complete = cursor.get("status").and_then(|v| v.as_str()) == Some("complete");
    let Some(step_obj) = step.and_then(|v| v.as_object()) else {
        return json!({ "ok": true, "clear": true, "card_req": Value::Null });
    };
    if is_complete {
        return json!({ "ok": true, "clear": true, "card_req": Value::Null });
    }
    let mut lines: Vec<String> = Vec::new();
    if let Some(body) = step_obj.get("body").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        lines.push(body.to_string());
    }
    if let Some(hint) = step_obj.get("hint").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        lines.push(hint.to_string());
    }
    if let Some(note) = demo_note.filter(|s| !s.is_empty()) {
        lines.push(format!("Live demo: {note}"));
    }
    let title = step_obj
        .get("title")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .or_else(|| tour.get("title").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
        .unwrap_or("xdive Guide");
    json!({
        "ok": true,
        "clear": false,
        "card_req": {
            "space": "screen",
            "item_kind": "card",
            "item_id": "tour:active",
            "title": title,
            "text": lines.join("\n"),
            "persistence": "ephemeral",
            "made_by": "xdive-guide",
            "metadata": {
                "tour_id": tour.get("id").cloned().unwrap_or(Value::Null),
                "step_id": step_obj.get("id").cloned().unwrap_or(Value::Null),
            },
        }
    })
}

pub fn tours_demo_note(demo_out: Option<&Value>) -> Option<String> {
    let obj = demo_out.and_then(|v| v.as_object())?;
    let kind = obj.get("kind").and_then(|v| v.as_str())?;
    if kind == "dry_run_parallel_trigger" {
        let actors: Vec<String> = obj
            .get("actions")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|a| {
                        a.get("actor")
                            .and_then(|v| v.as_str())
                            .map(String::from)
                            .unwrap_or_else(|| "None".to_string())
                    })
                    .collect()
            })
            .unwrap_or_default();
        Some(format!("Planned parallel actors: {}", actors.join(", ")))
    } else if kind == "proactive_demo_card" {
        Some("Suggestion card pinned (waiting for your approval)".to_string())
    } else {
        None
    }
}

// ------------------------------------------------------------------ Profile Lifecycle Helpers

pub fn profile_default_seed_spec(me_rec: Option<&Value>) -> Value {
    if let Some(obj) = me_rec.and_then(|v| v.as_object()) {
        let name = obj.get("name").and_then(|v| v.as_str()).map(str::trim).unwrap_or("");
        if !name.is_empty() {
            let slug = obj
                .get("person")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| slugify(name, 48));
            let samples_count = obj
                .get("samples")
                .and_then(|v| v.as_array())
                .map(|a| a.len())
                .unwrap_or(0);
            return json!({
                "ok": true,
                "display_name": name,
                "actor_id": format!("human:{slug}"),
                "samples_count": samples_count,
            });
        }
    }
    json!({
        "ok": true,
        "display_name": "Primary Profile",
        "actor_id": "human:primary-profile",
        "samples_count": 0,
    })
}

pub fn profile_allocate_id(
    display_name: &str,
    actor_kind: &str,
    requested_actor_id: Option<&str>,
    existing_ids: &HashSet<String>,
) -> Result<Value, String> {
    let clean_name = display_name.trim();
    if clean_name.is_empty() {
        return Err("profile_create requires a non-empty name".to_string());
    }
    let clean_kind = {
        let k = actor_kind.trim();
        if k.is_empty() { "human" } else { k }
    };
    let base_id = requested_actor_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| format!("{clean_kind}:{}", slugify(clean_name, 48)));
    let mut candidate = base_id.clone();
    let mut suffix: usize = 2;
    while existing_ids.contains(&candidate) {
        candidate = format!("{base_id}-{suffix}");
        suffix += 1;
    }
    Ok(json!({
        "ok": true,
        "display_name": clean_name,
        "actor_kind": clean_kind,
        "actor_id": candidate,
    }))
}

pub fn profile_rename_record(profile: &Map<String, Value>, new_name: &str) -> Result<Value, String> {
    let clean_name = new_name.trim();
    if clean_name.is_empty() {
        return Err("profile_rename requires a non-empty name".to_string());
    }
    let mut updated = profile.clone();
    updated.insert("display_name".to_string(), Value::String(clean_name.to_string()));
    updated.insert("updated_at".to_string(), Value::String(now_iso_utc()));
    Ok(Value::Object(updated))
}

pub fn profiles_list_summary(
    profiles: &[Value],
    active_profile_id: Option<&str>,
    voice_gate_enabled: bool,
    voice_prints: &Map<String, Value>,
    face_prints: &Map<String, Value>,
) -> Value {
    let mut summaries = Vec::with_capacity(profiles.len());
    let mut active_samples: u64 = 0;
    for p in profiles {
        if let Some(pobj) = p.as_object() {
            let s = summarize_profile(
                pobj,
                Some(voice_prints),
                Some(face_prints),
                active_profile_id,
                voice_gate_enabled,
            );
            if s.get("active").and_then(|v| v.as_bool()) == Some(true) {
                active_samples = s.get("voice_samples_count").and_then(|v| v.as_u64()).unwrap_or(0);
            }
            summaries.push(s);
        }
    }
    json!({
        "ok": true,
        "active_profile_id": active_profile_id.unwrap_or(""),
        "voice_gate_enabled": voice_gate_enabled,
        "voice_samples_count": active_samples,
        "samples_count": active_samples,
        "profiles": summaries,
    })
}

// ------------------------------------------------------------------ BYO Models Atomic Persistence

pub fn byo_models_load_file(path: &Path) -> Result<Value, String> {
    if !path.exists() {
        return Ok(json!({ "schema_version": 1, "models": [] }));
    }
    let raw = fs::read_to_string(path).map_err(|e| format!("failed to read byo models: {e}"))?;
    let parsed: Value = serde_json::from_str(&raw).map_err(|e| format!("invalid byo models JSON: {e}"))?;
    if let Some(arr) = parsed.as_array() {
        let models: Vec<Value> = arr.iter().filter(|m| m.is_object()).cloned().collect();
        return Ok(json!({ "schema_version": 1, "models": models }));
    }
    if let Some(obj) = parsed.as_object() {
        if let Some(arr) = obj.get("models").and_then(|v| v.as_array()) {
            let ver = obj.get("schema_version").and_then(|v| v.as_i64()).unwrap_or(1);
            let models: Vec<Value> = arr.iter().filter(|m| m.is_object()).cloned().collect();
            return Ok(json!({ "schema_version": ver, "models": models }));
        }
    }
    Ok(json!({ "schema_version": 1, "models": [] }))
}

pub fn byo_models_save_file(path: &Path, store: &Value) -> Result<(), String> {
    let ver = store
        .get("schema_version")
        .and_then(|v| v.as_i64())
        .unwrap_or(1);
    let models: Vec<Value> = store
        .get("models")
        .and_then(|v| v.as_array())
        .map(|arr| arr.iter().filter(|m| m.is_object()).cloned().collect())
        .unwrap_or_default();
    let payload = json!({ "schema_version": ver, "models": models });
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir failed: {e}"))?;
        }
    }
    let mut tmp_name = path.as_os_str().to_os_string();
    tmp_name.push(".tmp");
    let tmp_path = PathBuf::from(tmp_name);
    let text = serde_json::to_string_pretty(&payload).map_err(|e| format!("serialize failed: {e}"))?;
    fs::write(&tmp_path, text).map_err(|e| format!("write tmp failed: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600));
    }
    fs::rename(&tmp_path, path).map_err(|e| format!("atomic rename failed: {e}"))?;
    Ok(())
}

// ------------------------------------------------------------------ Home Directory & Folder Migration

fn copy_dir_recursive(src: &Path, dst: &Path) -> std::io::Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let ft = entry.file_type()?;
        let dst_path = dst.join(entry.file_name());
        if ft.is_symlink() {
            #[cfg(unix)]
            {
                let target = fs::read_link(entry.path())?;
                std::os::unix::fs::symlink(target, &dst_path)?;
            }
            #[cfg(not(unix))]
            {
                let _ = fs::copy(entry.path(), &dst_path)?;
            }
        } else if ft.is_dir() {
            copy_dir_recursive(&entry.path(), &dst_path)?;
        } else {
            fs::copy(entry.path(), &dst_path)?;
        }
    }
    Ok(())
}

pub fn migrate_folder(old: &Path, new: &Path, mode: Option<u32>, platform: &str) -> Result<bool, String> {
    if new.exists() || !old.exists() {
        return Ok(false);
    }
    if let Some(parent) = new.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir parent failed: {e}"))?;
        }
    }
    if fs::rename(old, new).is_err() {
        if old.is_dir() {
            copy_dir_recursive(old, new).map_err(|e| format!("copytree failed: {e}"))?;
        } else {
            fs::copy(old, new).map_err(|e| format!("copy failed: {e}"))?;
        }
    }
    #[cfg(unix)]
    if platform != "win32" {
        if let Some(m) = mode {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(new, fs::Permissions::from_mode(m));
        }
    }
    #[cfg(not(unix))]
    let _ = (mode, platform);
    Ok(true)
}

pub fn migrate_home_dirs(home: &Path, platform: &str) -> Result<Value, String> {
    let data_dir = home.join(".xdive");
    if !data_dir.exists() {
        fs::create_dir_all(&data_dir).map_err(|e| format!("mkdir .xdive failed: {e}"))?;
        #[cfg(unix)]
        if platform != "win32" {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&data_dir, fs::Permissions::from_mode(0o700));
        }
    }
    let mut moved = Map::new();
    moved.insert("data".to_string(), Value::Bool(false));
    if platform == "darwin" {
        moved.insert("support".to_string(), Value::Bool(false));
        moved.insert("logs".to_string(), Value::Bool(false));
    }
    Ok(Value::Object(moved))
}

// ------------------------------------------------------------------ Seats Names Loader

pub fn seats_load_names(path: &Path, default_path: &Path, legacy_path: &Path) -> Result<Vec<Value>, String> {
    if path == default_path && !path.exists() && legacy_path.is_file() {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                let _ = fs::create_dir_all(parent);
            }
        }
        let _ = fs::copy(legacy_path, path);
    }
    if !path.is_file() {
        return Ok(Vec::new());
    }
    let raw = fs::read_to_string(path).map_err(|e| format!("read seat names failed: {e}"))?;
    let parsed: Value = serde_json::from_str(&raw).map_err(|e| format!("invalid seat names JSON: {e}"))?;
    let mut out = Vec::new();
    if let Some(arr) = parsed.get("names").and_then(|v| v.as_array()) {
        for item in arr {
            if let Some(obj) = item.as_object() {
                let name = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .unwrap_or("");
                if !name.is_empty() {
                    out.push(json!({
                        "name": name,
                        "sex": obj.get("sex").cloned().unwrap_or(Value::Null),
                    }));
                }
            }
        }
    }
    Ok(out)
}

// ------------------------------------------------------------------ Dispatcher

// ------------------------------------------------------------------ Hub Control Request Normalizers

pub fn hub_socket_path(
    home: &Path,
    port: i64,
    is_win32: bool,
    current_uid: Option<u32>,
) -> Result<String, String> {
    let dir = home.join(".xdive");
    if is_win32 {
        fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        return Ok(dir.join(format!("control-{port}.json")).to_string_lossy().to_string());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
        if !dir.exists() {
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(&dir)
                .map_err(|e| e.to_string())?;
        }
        let mut meta = fs::metadata(&dir).map_err(|e| e.to_string())?;
        let mode = meta.mode();
        let owner_ok = current_uid.map(|u| meta.uid() == u).unwrap_or(true);
        if owner_ok && (mode & 0o077 != 0) && (mode & 0o022 == 0) {
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))
                .map_err(|e| e.to_string())?;
            meta = fs::metadata(&dir).map_err(|e| e.to_string())?;
        }
        let mode_after = meta.mode();
        let owner_after = current_uid.map(|u| meta.uid() == u).unwrap_or(true);
        if !owner_after || (mode_after & 0o077 != 0) {
            return Err("~/.xdive must be private (0700)".to_string());
        }
    }
    #[cfg(not(unix))]
    {
        let _ = current_uid;
        fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    }
    Ok(dir.join(format!("control-{port}.sock")).to_string_lossy().to_string())
}

pub fn parse_act_draw_lines(lines: &[Value], draw_verbs: &HashSet<String>) -> (bool, Vec<String>) {
    if lines.is_empty() {
        return (false, Vec::new());
    }
    let mut all_draw = true;
    let mut draw_lines = Vec::new();
    for item in lines {
        let Some(s) = item.as_str() else {
            all_draw = false;
            continue;
        };
        let trimmed = s.trim();
        if trimmed.is_empty() {
            continue;
        }
        let verb = trimmed
            .split_whitespace()
            .next()
            .unwrap_or("")
            .to_lowercase();
        let is_draw = draw_verbs.contains(&verb) || verb == "clear" || verb == "undo";
        if is_draw {
            draw_lines.push(s.to_string());
        } else {
            all_draw = false;
        }
    }
    (all_draw && !draw_lines.is_empty(), draw_lines)
}

pub fn normalize_actor_steer_req(req: &Map<String, Value>, default_from: &str) -> Result<Value, String> {
    let text = match req.get("text") {
        None | Some(Value::Null) => String::new(),
        Some(Value::String(s)) => s.clone(),
        Some(other) => other.to_string(),
    };
    let modality = req
        .get("modality")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "text".to_string());
    let from_actor = req
        .get("from_actor")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            let d = default_from.trim();
            if d.is_empty() { None } else { Some(d) }
        })
        .unwrap_or("person")
        .to_string();
    let gesture = req.get("gesture").filter(|v| v.is_object()).cloned();
    let invoke_bridge = req.get("invoke_bridge") != Some(&Value::Bool(false));

    let raw_multi = req.get("targeted_actor_ids").or_else(|| req.get("actor_ids"));
    if let Some(arr) = raw_multi.and_then(|v| v.as_array()) {
        return Ok(json!({
            "multi": true,
            "actor_ids": arr,
            "text": text,
            "modality": modality,
            "from_actor": from_actor,
            "gesture": gesture,
            "invoke_bridge": invoke_bridge,
        }));
    }

    let actor_id = req
        .get("actor_id")
        .or_else(|| req.get("actor_name"))
        .or_else(|| req.get("target"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| "actor_steer requires actor_id".to_string())?;
    Ok(json!({
        "multi": false,
        "actor_id": actor_id,
        "text": text,
        "modality": modality,
        "from_actor": from_actor,
        "gesture": gesture,
        "invoke_bridge": invoke_bridge,
    }))
}

pub fn normalize_decision_respond_req(req: &Map<String, Value>, fallback_actor: &str) -> Value {
    let decision_id = req
        .get("decision_id")
        .or_else(|| req.get("suggestion_id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let choice_id = req
        .get("choice_id")
        .or_else(|| req.get("decision"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let modality = req
        .get("modality")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("click")
        .to_string();
    let actor = req
        .get("actor")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            let f = fallback_actor.trim();
            if f.is_empty() { None } else { Some(f) }
        })
        .unwrap_or("actor:local")
        .to_string();
    let metadata = req.get("metadata").filter(|v| v.is_object()).cloned();
    json!({
        "decision_id": decision_id,
        "choice_id": choice_id,
        "modality": modality,
        "actor": actor,
        "metadata": metadata,
    })
}

pub fn normalize_profile_voice_enroll_req(
    req: &Map<String, Value>,
    profile_display_name: &str,
    brain_rate: i64,
) -> Result<Value, String> {
    let name = req
        .get("name")
        .or_else(|| req.get("display_name"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            let p = profile_display_name.trim();
            if p.is_empty() { None } else { Some(p) }
        })
        .ok_or_else(|| "profile_voice_enroll requires a person name or active profile".to_string())?;

    let encoded = req
        .get("wav_b64")
        .or_else(|| req.get("audio_b64"))
        .or_else(|| req.get("pcm_b64"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| {
            "profile_voice_enroll requires base64 audio (wav_b64, audio_b64, or pcm_b64)".to_string()
        })?;

    let sample_rate = req
        .get("sample_rate")
        .and_then(|v| v.as_i64())
        .filter(|&r| r != 0)
        .unwrap_or(brain_rate);
    let consent = req.get("consent").filter(|v| !v.is_null()).map(|v| {
        if let Some(s) = v.as_str() {
            s.to_string()
        } else {
            v.to_string()
        }
    });
    let is_me = req.get("me").and_then(|v| v.as_bool()).unwrap_or(true);
    let bands = req
        .get("harmonic_bands")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
        .cloned()
        .unwrap_or_else(|| vec![json!(0.0); 7]);

    Ok(json!({
        "name": name,
        "encoded": encoded,
        "sample_rate": sample_rate,
        "consent": consent,
        "me": is_me,
        "harmonic_bands": bands,
    }))
}

pub fn dispatch_hub_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "hub_owner_proof" => {
            let token = req.get("token").and_then(|v| v.as_str()).unwrap_or("");
            let role = req.get("role").and_then(|v| v.as_str()).unwrap_or("");
            let nonce = req.get("nonce").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "proof": ws_owner_proof(token, role, nonce) }))
        }
        "hub_valid_nonce" => {
            let nonce = req.get("nonce").and_then(|v| v.as_str());
            let valid = nonce.map(valid_nonce).unwrap_or(false);
            Some(json!({ "ok": true, "valid": valid }))
        }
        "hub_verify_owner_proof" => {
            let token = req.get("token").and_then(|v| v.as_str());
            let nonce = req.get("nonce").and_then(|v| v.as_str());
            let presented = req.get("presented").and_then(|v| v.as_str());
            let used: HashSet<String> = req
                .get("used_nonces")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let proof = verify_owner_proof(token, nonce, presented, &used);
            Some(json!({ "ok": true, "proof": proof }))
        }
        "hub_is_anon_mcp_row" => {
            let row = req.get("row").unwrap_or(&Value::Null);
            Some(json!({ "ok": true, "anonymous": is_anonymous_mcp_transport_row(row) }))
        }
        "hub_ensure_on_call" => {
            let rows = req.get("rows").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            Some(json!({ "ok": true, "rows": ensure_on_call(&rows) }))
        }
        "hub_actors_live_summary" => {
            let rows = req.get("rows").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            Some(actors_live_summary(&rows))
        }
        "hub_actor_leave_ids" => {
            let target = req.get("target").and_then(|v| v.as_str()).unwrap_or("");
            let resolved = req.get("resolved_client_id").and_then(|v| v.as_str());
            let listeners: Vec<String> = req
                .get("listener_keys")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            match actor_leave_ids(target, resolved, &listeners) {
                Ok((cids, lids)) => Some(json!({
                    "ok": true,
                    "client_ids": cids,
                    "matching_listener_ids": lids,
                })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_targeted_actors_payload" => {
            let raw = req.get("targeted_actor_ids");
            match normalize_targeted_actor_ids(raw) {
                Ok(ids) => Some(targeted_actors_payload(&ids)),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_normalize_kick_key" => {
            let raw = req.get("key").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "keys": normalize_kick_key(raw) }))
        }
        "hub_kicked_load_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            Some(json!({ "ok": true, "kicked": kicked_actors_load_file(Path::new(path)) }))
        }
        "hub_kicked_save_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            let entries = req.get("kicked").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            match kicked_actors_save_file(Path::new(path), &entries) {
                Ok(()) => Some(json!({ "ok": true })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_drop_send_prepare" => {
            let inner = req.get("req").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            let client = req.get("client").and_then(|v| v.as_str());
            let kind = req.get("kind").and_then(|v| v.as_str());
            Some(drop_send_prepare(&inner, client, kind))
        }
        "hub_drop_send_delivery" => {
            let payload = req.get("payload");
            let drop_id = req.get("drop_id").and_then(|v| v.as_str());
            let payload_kind = req.get("payload_kind").and_then(|v| v.as_str());
            Some(drop_send_delivery(payload, drop_id, payload_kind))
        }
        "hub_proactive_build_card" => {
            let inner = req.get("req").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            let obs = req.get("observation").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            let sug = req.get("suggestion").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            Some(proactive_build_card(&inner, &obs, &sug))
        }
        "hub_proactive_decide_validate" => {
            let inner = req.get("req").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            let has_pending = req.get("has_pending").and_then(|v| v.as_bool()).unwrap_or(false);
            match proactive_decide_validate(&inner, has_pending) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "tours_load_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            match tours_load_file(Path::new(path)) {
                Ok(tours) => Some(json!({ "ok": true, "tours": tours })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "tours_merge" => {
            let st = req.get("static_tours").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            let dy = req.get("dynamic_tours").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            Some(json!({ "ok": true, "tours": tours_merge(&st, &dy) }))
        }
        "tours_get" => {
            let tours = req.get("tours").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            let tid = req.get("tour_id").and_then(|v| v.as_str());
            match tours_get(&tours, tid) {
                Ok(t) => Some(json!({ "ok": true, "tour": t })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "tours_match_voice_phrase" => {
            let tours = req.get("tours").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "tour_id": tours_match_voice_phrase(&tours, text) }))
        }
        "tours_list_summary" => {
            let tours = req.get("tours").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            Some(json!({ "ok": true, "tours": tours_list_summary(&tours) }))
        }
        "tours_render_card_req" => {
            let tour = req.get("tour").unwrap_or(&Value::Null);
            let step = req.get("step").filter(|v| !v.is_null());
            let cursor = req.get("cursor").unwrap_or(&Value::Null);
            let demo_note = req.get("demo_note").and_then(|v| v.as_str());
            Some(tours_render_card_req(tour, step, cursor, demo_note))
        }
        "tours_demo_note" => {
            let demo_out = req.get("demo_out").filter(|v| !v.is_null());
            Some(json!({ "ok": true, "note": tours_demo_note(demo_out) }))
        }
        "hub_profile_default_seed_spec" => {
            let me = req.get("me_rec").filter(|v| !v.is_null());
            Some(profile_default_seed_spec(me))
        }
        "hub_profile_allocate_id" => {
            let name = req.get("display_name").and_then(|v| v.as_str()).unwrap_or("");
            let kind = req.get("actor_kind").and_then(|v| v.as_str()).unwrap_or("human");
            let req_id = req.get("actor_id").and_then(|v| v.as_str());
            let existing: HashSet<String> = req
                .get("existing_ids")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            match profile_allocate_id(name, kind, req_id, &existing) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_profile_rename_record" => {
            let profile = req.get("profile").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            let new_name = req.get("new_name").and_then(|v| v.as_str()).unwrap_or("");
            match profile_rename_record(&profile, new_name) {
                Ok(p) => Some(json!({ "ok": true, "profile": p })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_profiles_list_summary" => {
            let profiles = req.get("profiles").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            let active = req.get("active_profile_id").and_then(|v| v.as_str());
            let gate = req.get("voice_gate_enabled").and_then(|v| v.as_bool()).unwrap_or(true);
            let vp = req.get("voice_prints").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            let fp = req.get("face_prints").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            Some(profiles_list_summary(&profiles, active, gate, &vp, &fp))
        }
        "byo_models_load_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            match byo_models_load_file(Path::new(path)) {
                Ok(store) => Some(json!({ "ok": true, "store": store })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "byo_models_save_file" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return Some(json!({ "ok": false, "error": "path is required" }));
            }
            let store = req.get("store").unwrap_or(&Value::Null);
            match byo_models_save_file(Path::new(path), store) {
                Ok(()) => Some(json!({ "ok": true })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "migrate_folder" => {
            let old = req.get("old").and_then(|v| v.as_str()).unwrap_or("");
            let new = req.get("new").and_then(|v| v.as_str()).unwrap_or("");
            let mode = req.get("mode").and_then(|v| v.as_u64()).map(|m| m as u32);
            let platform = req.get("platform").and_then(|v| v.as_str()).unwrap_or("darwin");
            match migrate_folder(Path::new(old), Path::new(new), mode, platform) {
                Ok(moved) => Some(json!({ "ok": true, "moved": moved })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "migrate_home_dirs" => {
            let home = req.get("home").and_then(|v| v.as_str()).unwrap_or("");
            let platform = req.get("platform").and_then(|v| v.as_str()).unwrap_or("darwin");
            match migrate_home_dirs(Path::new(home), platform) {
                Ok(moved) => Some(json!({ "ok": true, "moved": moved })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "seats_load_names" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            let default_path = req.get("default_path").and_then(|v| v.as_str()).unwrap_or("");
            let legacy_path = req.get("legacy_path").and_then(|v| v.as_str()).unwrap_or("");
            match seats_load_names(Path::new(path), Path::new(default_path), Path::new(legacy_path)) {
                Ok(names) => Some(json!({ "ok": true, "names": names })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_socket_path" => {
            let home = req.get("home").and_then(|v| v.as_str()).unwrap_or("");
            let port = req.get("port").and_then(|v| v.as_i64()).unwrap_or(8765);
            let is_win32 = req.get("is_win32").and_then(|v| v.as_bool()).unwrap_or(false);
            let uid = req.get("uid").and_then(|v| v.as_u64()).map(|u| u as u32);
            match hub_socket_path(Path::new(home), port, is_win32, uid) {
                Ok(p) => Some(json!({ "ok": true, "path": p })),
                Err(e) => Some(json!({ "ok": false, "error": e, "permission_error": true })),
            }
        }
        "hub_parse_act_draw_lines" => {
            let lines = req
                .get("lines")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            let verbs: HashSet<String> = req
                .get("draw_verbs")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(|s| s.to_lowercase()))
                        .collect()
                })
                .unwrap_or_default();
            let (all_draw, draw_lines) = parse_act_draw_lines(lines, &verbs);
            Some(json!({ "ok": true, "all_draw": all_draw, "draw_lines": draw_lines }))
        }
        "hub_normalize_actor_steer" => {
            let empty = Map::new();
            let raw = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            let default_from = req
                .get("default_from")
                .and_then(|v| v.as_str())
                .unwrap_or("person");
            match normalize_actor_steer_req(raw, default_from) {
                Ok(spec) => Some(json!({ "ok": true, "spec": spec })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_normalize_decision_respond" => {
            let empty = Map::new();
            let raw = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            let fallback = req
                .get("fallback_actor")
                .and_then(|v| v.as_str())
                .unwrap_or("actor:local");
            Some(json!({ "ok": true, "spec": normalize_decision_respond_req(raw, fallback) }))
        }
        "hub_normalize_profile_voice_enroll" => {
            let empty = Map::new();
            let raw = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            let prof_name = req
                .get("profile_display_name")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let brain_rate = req.get("brain_rate").and_then(|v| v.as_i64()).unwrap_or(16000);
            match normalize_profile_voice_enroll_req(raw, prof_name, brain_rate) {
                Ok(spec) => Some(json!({ "ok": true, "spec": spec })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_bridge_hook_keys" => {
            let catalog = req
                .get("catalog")
                .and_then(|v| v.as_array())
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            Some(json!({ "ok": true, "keys": bridge_hook_keys(catalog) }))
        }
        "hub_normalize_harness_actor_req" => {
            let empty = Map::new();
            let raw = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            let resolved = req.get("resolved_actor").and_then(|v| v.as_object());
            let require_open_in = req
                .get("require_open_in")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            match normalize_harness_actor_req(raw, resolved, require_open_in) {
                Ok(spec) => Some(json!({ "ok": true, "spec": spec })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_prepare_trigger_action_heard" => {
            let empty = Map::new();
            let act = req.get("act").and_then(|v| v.as_object()).unwrap_or(&empty);
            let trigger = req.get("trigger").and_then(|v| v.as_object()).unwrap_or(&empty);
            let now_iso = req.get("now_iso").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "spec": prepare_trigger_action_heard(act, trigger, now_iso) }))
        }
        "hub_normalize_proactive_observation" => {
            let empty = Map::new();
            let raw = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            Some(json!({ "ok": true, "result": normalize_proactive_observation(raw) }))
        }
        "hub_extract_proactive_action" => {
            let empty = Map::new();
            let verdict = req.get("verdict").and_then(|v| v.as_object()).unwrap_or(&empty);
            let suggestion = req.get("suggestion").and_then(|v| v.as_object()).unwrap_or(&empty);
            let modality = req.get("modality").and_then(|v| v.as_str()).unwrap_or("click");
            Some(json!({ "ok": true, "result": extract_proactive_action(verdict, suggestion, modality) }))
        }
        "hub_normalize_stay_present" => {
            let empty = Map::new();
            let raw = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            Some(json!({ "ok": true, "spec": normalize_stay_present_req(raw) }))
        }
        "hub_extract_byo_entry" => {
            let empty = Map::new();
            let raw = req.get("req").and_then(|v| v.as_object()).unwrap_or(&empty);
            match extract_byo_entry(raw) {
                Ok(entry) => Some(json!({ "ok": true, "entry": entry })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "hub_resolve_invite_port" => {
            let raw_port = req.get("port");
            let env_port = req.get("env_port").and_then(|v| v.as_str()).unwrap_or("8765");
            Some(json!({ "ok": true, "port": resolve_invite_port(raw_port, env_port) }))
        }
        "hub_lead_mode_cursor_req" => {
            let item = req.get("item");
            let lead = req.get("lead_mode_state");
            Some(json!({ "ok": true, "req": lead_mode_cursor_update_req(item, lead) }))
        }
        "hub_prepare_non_socket_dispatch" => {
            let empty = Map::new();
            let actor = req.get("actor").and_then(|v| v.as_object()).unwrap_or(&empty);
            let envelope = req.get("envelope").and_then(|v| v.as_object()).unwrap_or(&empty);
            let route = req.get("route").and_then(|v| v.as_object());
            let chat_key = req.get("chat_key").and_then(|v| v.as_str()).unwrap_or("worker");
            let now_iso = req.get("now_iso").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({
                "ok": true,
                "spec": prepare_non_socket_dispatch(actor, envelope, route, chat_key, now_iso),
            }))
        }
        _ => None,
    }
}

// ------------------------------------------------------------------ Wave 6 Hub Request Normalizers

pub fn bridge_hook_keys(catalog: &[Value]) -> Vec<String> {
    let mut keys: Vec<String> = Vec::new();
    let mut push_norm = |s: &str| {
        let norm = s.trim().to_lowercase();
        if !norm.is_empty() && !keys.contains(&norm) {
            keys.push(norm);
        }
    };
    for row in catalog {
        if let Some(id) = row.get("id").and_then(|v| v.as_str()) {
            push_norm(id);
        }
        if let Some(prov) = row.get("provider").and_then(|v| v.as_str()) {
            push_norm(prov);
        }
        if let Some(aliases) = row.get("aliases").and_then(|v| v.as_array()) {
            for a in aliases {
                if let Some(s) = a.as_str() {
                    push_norm(s);
                }
            }
        }
    }
    if !keys.iter().any(|k| k == "*") {
        keys.push("*".to_string());
    }
    keys
}

pub fn normalize_harness_actor_req(
    req: &Map<String, Value>,
    resolved_actor: Option<&Map<String, Value>>,
    require_open_in: bool,
) -> Result<Value, String> {
    let harness_id = req
        .get("harness_id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    if require_open_in && harness_id.is_empty() {
        return Err("actor_open_in requires harness_id".to_string());
    }
    let actor_id = req
        .get("actor_id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("")
        .to_string();

    let actor_dict: Option<Value> = if !actor_id.is_empty() {
        if let Some(r) = resolved_actor {
            Some(Value::Object(r.clone()))
        } else if require_open_in {
            let name = req
                .get("actor_name")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(&actor_id);
            Some(json!({
                "id": actor_id,
                "name": name,
                "provider": req.get("provider").cloned().unwrap_or(Value::Null),
                "session_id": req.get("session_id").cloned().unwrap_or(Value::Null),
                "cwd": req.get("cwd").cloned().unwrap_or(Value::Null),
            }))
        } else {
            Some(json!({
                "id": actor_id,
                "provider": req.get("provider").cloned().unwrap_or(Value::Null),
                "harness_id": req.get("harness_id").cloned().unwrap_or(Value::Null),
            }))
        }
    } else if let Some(a) = req.get("actor").and_then(|v| v.as_object()) {
        Some(Value::Object(a.clone()))
    } else if require_open_in {
        return Err("actor_open_in requires actor_id".to_string());
    } else {
        None
    };

    let apps_dirs = req
        .get("apps_dirs")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect::<Vec<_>>()
        });
    let path_env = req.get("path_env").and_then(|v| v.as_str()).map(String::from);
    let home = req
        .get("home")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);
    let dry_run = req.get("dry_run").and_then(|v| v.as_bool()).unwrap_or(false);

    Ok(json!({
        "harness_id": harness_id,
        "actor": actor_dict.unwrap_or(Value::Null),
        "apps_dirs": apps_dirs,
        "path_env": path_env,
        "home": home,
        "dry_run": dry_run,
    }))
}

pub fn prepare_trigger_action_heard(
    act: &Map<String, Value>,
    trigger: &Map<String, Value>,
    now_iso: &str,
) -> Value {
    let intent = act.get("intent").and_then(|v| v.as_object());
    let mut text = intent
        .and_then(|i| i.get("text"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            trigger
                .get("text")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
        })
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if text.is_empty() {
        if let Some(payload) = intent.and_then(|i| i.get("payload")).filter(|v| !v.is_null()) {
            text = serde_json::to_string(payload).unwrap_or_default();
        }
    }
    if text.is_empty() {
        let mod_str = act
            .get("modality")
            .map(|v| match v {
                Value::String(s) => s.clone(),
                Value::Null => "None".to_string(),
                other => other.to_string(),
            })
            .unwrap_or_else(|| "None".to_string());
        text = format!("Triggered via {mod_str}");
    }
    let actor = act
        .get("actor")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("worker");
    let title: String = text.chars().take(60).collect();
    json!({
        "text": text,
        "title": title,
        "heard": {
            "text": text,
            "heard_at": now_iso,
            "addressed": Value::Null,
            "to": actor,
            "modality": act.get("modality").cloned().unwrap_or(Value::Null),
        },
    })
}

pub fn normalize_proactive_observation(req: &Map<String, Value>) -> Value {
    let obs = if let Some(o) = req.get("observation").and_then(|v| v.as_object()) {
        Value::Object(o.clone())
    } else {
        json!({
            "app": req.get("app").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or("unknown"),
            "window_title": req.get("window_title").and_then(|v| v.as_str()).unwrap_or(""),
            "visible_text": req.get("visible_text").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).or_else(|| req.get("text").and_then(|v| v.as_str())).unwrap_or(""),
            "recent_actions": req.get("recent_actions").cloned().filter(|v| v.is_array()).unwrap_or_else(|| json!([])),
        })
    };
    let options = req
        .get("options")
        .filter(|v| v.is_object())
        .cloned()
        .unwrap_or_else(|| json!({}));
    json!({ "observation": obs, "options": options })
}

pub fn extract_proactive_action(
    verdict: &Map<String, Value>,
    suggestion: &Map<String, Value>,
    modality: &str,
) -> Value {
    let trig = verdict.get("trigger").and_then(|v| v.as_object());
    let text = trig
        .and_then(|t| t.get("text"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            suggestion
                .get("proposed_text")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
        })
        .or_else(|| {
            suggestion
                .get("action_text")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
        })
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let eff_mod = trig
        .and_then(|t| t.get("modality"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(modality);
    json!({
        "action_text": text,
        "modality": eff_mod,
    })
}

pub fn normalize_stay_present_req(req: &Map<String, Value>) -> Value {
    let ago_s = req
        .get("ago_s")
        .and_then(|v| if v.is_boolean() { None } else { v.as_f64() })
        .filter(|&a| a >= 0.0 && a <= 30.0 * 86400.0);
    let provider = req
        .get("provider")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);
    let ephemeral = req.get("ephemeral").and_then(|v| v.as_bool());
    let working_on: Option<String> = req
        .get("working_on")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.chars().take(160).collect());
    json!({
        "ago_s": ago_s,
        "provider": provider,
        "ephemeral": ephemeral,
        "working_on": working_on,
    })
}

pub fn extract_byo_entry(req: &Map<String, Value>) -> Result<Value, String> {
    if let Some(e) = req.get("entry") {
        if e.is_object() {
            return Ok(e.clone());
        }
        return Err("byo_models_save requires an entry object".to_string());
    }
    let mut entry = Map::new();
    for (k, v) in req {
        if !matches!(k.as_str(), "op" | "token" | "client" | "kind") {
            entry.insert(k.clone(), v.clone());
        }
    }
    Ok(Value::Object(entry))
}

pub fn resolve_invite_port(raw_port: Option<&Value>, env_port: &str) -> u16 {
    if let Some(p) = raw_port.and_then(|v| if v.is_boolean() { None } else { v.as_u64() }) {
        if (1..=65535).contains(&p) {
            return p as u16;
        }
    }
    env_port.trim().parse::<u16>().unwrap_or(8765)
}

pub fn lead_mode_cursor_update_req(
    item_row: Option<&Value>,
    lead_state: Option<&Value>,
) -> Value {
    let Some(item) = item_row.and_then(|v| v.as_object()) else {
        return Value::Null;
    };
    let Some(lead) = lead_state.and_then(|v| v.as_object()) else {
        return Value::Null;
    };
    if item.get("kind").and_then(|v| v.as_str()) != Some("cursor") {
        return Value::Null;
    }
    if lead.get("enabled").and_then(|v| v.as_bool()) != Some(true) {
        return Value::Null;
    }
    let actor_id = item.get("actor_id").and_then(|v| v.as_str());
    let leader_id = lead.get("leader_actor_id").and_then(|v| v.as_str());
    if actor_id.is_none() || actor_id != leader_id {
        return Value::Null;
    }
    let Some(payload) = item.get("payload").and_then(|v| v.as_object()) else {
        return Value::Null;
    };
    let (Some(x), Some(y)) = (
        payload.get("x").filter(|v| !v.is_null()),
        payload.get("y").filter(|v| !v.is_null()),
    ) else {
        return Value::Null;
    };
    json!({
        "enabled": true,
        "leader_actor_id": actor_id,
        "space_id": item.get("space_id").cloned().unwrap_or(Value::Null),
        "x": x,
        "y": y,
        "now": item.get("updated_at").cloned().unwrap_or(Value::Null),
    })
}

pub fn prepare_non_socket_dispatch(
    actor: &Map<String, Value>,
    envelope: &Map<String, Value>,
    route: Option<&Map<String, Value>>,
    chat_key: &str,
    now_iso: &str,
) -> Value {
    let name = actor
        .get("name")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(chat_key)
        .to_string();
    let text = envelope
        .get("text")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    let modality = envelope
        .get("modality")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("text")
        .to_string();
    let from_actor = envelope
        .get("from_actor")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("person")
        .to_string();
    let heard_at = envelope
        .get("sent_at")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(now_iso)
        .to_string();
    let harness = route
        .and_then(|r| r.get("harness_id"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .or_else(|| actor.get("harness_id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
        .or_else(|| actor.get("provider").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
        .map(String::from);
    let title: String = if text.is_empty() {
        "Parallel task".to_string()
    } else {
        text.chars().take(60).collect()
    };
    json!({
        "name": name,
        "text": text,
        "title": title,
        "harness": harness,
        "modality": modality,
        "from_actor": from_actor,
        "heard": {
            "text": text,
            "heard_at": heard_at,
            "addressed": name,
            "to": name,
            "modality": modality,
            "from_actor": from_actor,
        },
    })
}

// ------------------------------------------------------------------ Unit Tests

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn owner_proof_and_nonce_guard_reject_replays_and_strangers() {
        let token = "t".repeat(64);
        let nonce = "a".repeat(48);
        assert!(valid_nonce(&nonce));
        assert!(!valid_nonce("short"));
        assert!(!valid_nonce(&format!("{}!", "a".repeat(40))));

        let app_proof = ws_owner_proof(&token, OWNER_APP_ROLE, &nonce);
        let expected_brain = ws_owner_proof(&token, OWNER_BRAIN_ROLE, &nonce);

        let mut used = HashSet::new();
        let brain_ans = verify_owner_proof(Some(&token), Some(&nonce), Some(&app_proof), &used);
        assert_eq!(brain_ans.as_deref(), Some(expected_brain.as_str()));

        // Replay rejected once nonce is recorded
        used.insert(nonce.clone());
        assert!(verify_owner_proof(Some(&token), Some(&nonce), Some(&app_proof), &used).is_none());

        // Brain proof replayed as app proof rejected
        let used_empty = HashSet::new();
        assert!(verify_owner_proof(Some(&token), Some(&nonce), Some(&expected_brain), &used_empty).is_none());
    }

    #[test]
    fn actor_hygiene_and_leave_ids_match_python_contract() {
        let rows = vec![
            json!({"id": "present:mcp_abcdef12", "name": "mcp_abcdef12", "source": "socket"}),
            json!({"id": "present:mcp_ABCDEF12", "name": "MCP_ABCDEF12", "source": "socket"}),
            json!({"id": "present:codex-1", "name": "Codex", "provider": "codex"}),
            json!({"id": "cli:claude", "name": "⚡ Claude — Neon", "provider": "claude", "source": "cli"}),
        ];
        let summary = actors_live_summary(&rows);
        assert_eq!(summary["count"], 2);
        assert_eq!(summary["on_call_count"], 1);
        assert_eq!(summary["providers"], json!(["claude", "codex"]));
        assert_eq!(summary["actors"][0]["on_call"], true);
        assert_eq!(summary["actors"][1]["on_call"], false);

        let (cids, lids) = actor_leave_ids(
            "present:c1#named",
            Some("c1#named"),
            &["c1".into(), "c1#named".into(), "other".into()],
        )
        .unwrap();
        assert!(cids.contains(&"c1".to_string()));
        assert_eq!(lids, vec!["c1".to_string(), "c1#named".to_string()]);
    }

    #[test]
    fn drop_send_and_proactive_and_tours_match_python_contract() {
        let prep = drop_send_prepare(
            json!({
                "op": "drop_send",
                "target_actor_id": "actor:codex",
                "text": "check line 10",
                "strokes": [[{"x": 1, "y": 2}]]
            })
            .as_object()
            .unwrap(),
            None,
            None,
        );
        assert_eq!(prep["is_local_owner"], true);
        assert_eq!(prep["op_req"]["to_actor_id"], "actor:codex");
        assert_eq!(prep["op_req"]["payload_kind"], "annotated_note");
        assert_eq!(prep["op_req"]["payload"]["stroke_count"], 1);

        let deliv = drop_send_delivery(Some(&prep["op_req"]["payload"]), Some("drop-1"), Some("annotated_note"));
        assert_eq!(deliv["modality"], "gesture");
        assert_eq!(deliv["delivery_text"], "[Surface drop + 1 sketch stroke(s)] check line 10");
        assert_eq!(deliv["drop_gesture"]["drop_id"], "drop-1");

        let card = proactive_build_card(
            json!({}).as_object().unwrap(),
            json!({"app": "Dia", "window_title": "PR #42"}).as_object().unwrap(),
            json!({"suggestion_id": "s1", "title": "Fix test", "summary": "Re-run pytest"}).as_object().unwrap(),
        );
        assert_eq!(card["card_req"]["item_id"], "proactive:s1");
        assert_eq!(card["card_req"]["metadata"]["source_refs"][0]["label"], "Dia: PR #42");

        let tours = vec![json!({
            "id": "welcome",
            "title": "Welcome",
            "voice_phrases": ["show me around", "start tour"],
            "steps": [{"id": "s1", "title": "Step 1", "body": "Hello"}]
        })];
        assert_eq!(
            tours_match_voice_phrase(&tours, "Hey please   SHOW ME AROUND "),
            Some("welcome".to_string())
        );
        let card_req = tours_render_card_req(
            &tours[0],
            Some(&tours[0]["steps"][0]),
            &json!({"status": "active"}),
            Some("Planned parallel actors: a, b"),
        );
        assert_eq!(card_req["clear"], false);
        assert_eq!(card_req["card_req"]["text"], "Hello\nLive demo: Planned parallel actors: a, b");
    }

    #[test]
    fn byo_models_and_migrate_folder_atomic_roundtrip() {
        let base = std::env::temp_dir().join(format!(
            "xdive-hub-ops-test-{}",
            crate::state::now_epoch_ms()
        ));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        let byo_path = base.join("byo-models.json");
        let empty = byo_models_load_file(&byo_path).unwrap();
        assert_eq!(empty, json!({"schema_version": 1, "models": []}));

        byo_models_save_file(
            &byo_path,
            &json!({"schema_version": 1, "models": [{"id": "m1", "provider": "openai"}]}),
        )
        .unwrap();
        let loaded = byo_models_load_file(&byo_path).unwrap();
        assert_eq!(loaded["models"][0]["id"], "m1");

        let old_dir = base.join(".legacy");
        let new_dir = base.join(".xdive");
        fs::create_dir_all(&old_dir).unwrap();
        fs::write(old_dir.join("keep.json"), r#"{"ok":1}"#).unwrap();
        assert_eq!(migrate_folder(&old_dir, &new_dir, Some(0o700), "darwin").unwrap(), true);
        assert!(!old_dir.exists());
        assert!(new_dir.join("keep.json").is_file());
        // Second migration is a no-op
        fs::create_dir_all(&old_dir).unwrap();
        assert_eq!(migrate_folder(&old_dir, &new_dir, Some(0o700), "darwin").unwrap(), false);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn kick_blocklist_keys_match_and_persist_atomically() {
        let keys = normalize_kick_key("present:Codex-1#Worker");
        assert!(keys.contains(&"present:codex-1#worker".to_string()));
        assert!(keys.contains(&"codex-1#worker".to_string()));
        assert!(keys.contains(&"codex-1".to_string()));
        assert!(keys.contains(&"present:codex-1".to_string()));

        let req = json!({
            "actor_id": "present:bot-42",
            "name": "RogueBot",
            "where": { "thread_id": "thr-999" }
        });
        let rkeys = kicked_req_keys(req.as_object().unwrap(), Some("sock-42"));
        assert!(rkeys.contains(&"bot-42".to_string()));
        assert!(rkeys.contains(&"roguebot".to_string()));
        assert!(rkeys.contains(&"thr-999".to_string()));
        assert!(rkeys.contains(&"sock-42".to_string()));

        let entries = vec![json!({
            "actor_id": "bot-42",
            "keys": rkeys,
            "kicked_at": "2026-12-21T00:00:00Z"
        })];
        assert!(is_kicked_by_keys(&entries, &["THR-999".to_string()]));
        assert!(is_kicked_by_keys(&entries, &["roguebot".to_string()]));
        assert!(is_kicked_by_keys(&entries, &["present:bot-42#alt".to_string()]));
        assert!(!is_kicked_by_keys(&entries, &["innocent-bot".to_string()]));

        let base = std::env::temp_dir().join(format!(
            "xdive-kick-persist-{}",
            crate::state::now_epoch_ms()
        ));
        let _ = fs::remove_dir_all(&base);
        let path = base.join(KICKED_ACTORS_FILENAME);
        kicked_actors_save_file(&path, &entries).unwrap();
        let loaded = kicked_actors_load_file(&path);
        assert_eq!(loaded.len(), 1);
        assert_eq!(loaded[0]["actor_id"], "bot-42");
        assert!(is_kicked_by_keys(&loaded, &["sock-42".to_string()]));
        let _ = fs::remove_dir_all(&base);
    }
}
