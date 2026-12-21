//! Native Screen-Layer Item & Mark Operations for `xdive-daemon`.
//!
//! Replaces all 21 `/api/items/*` & `/api/marks*` HTTP routes from Python `screen_layer_bridge.py`:
//! - `GET/POST/DELETE /api/items`, `PATCH/DELETE /api/items/{id}`
//! - `POST /api/marks`, `POST /api/marks/handwriting-to-text`
//! - `POST /api/items/{select-by-actor, act-selected, auto-arrange, voice-move}`
//! - `GET /api/items/{id}/why`
//! - `GET/POST /api/items/{id}/{reasons, seen, reactions}`
//! - `POST /api/items/{id}/{move, transform, lock, pin-window, pin-media, character-action, to-task, burst, video-notes}`
//! - `POST /api/burst`
//!
//! Delegates mark parsing, normalization, and attention-region projection to `libmarks_engine.dylib`.

use crate::state::{now_epoch_ms, now_iso_utc, DaemonState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::sync::atomic::{AtomicU64, Ordering};

static NEXT_OP_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActorHistoryEntry {
    pub actor_id: String,
    /// "mark_add" | "item_put" | "item_remove"
    pub kind: String,
    pub target_id: String,
    pub previous: Option<Value>,
    pub current: Option<Value>,
    pub at: String,
}

#[derive(Debug, Default)]
pub struct ItemsMarksStore {
    pub marks: Vec<Value>,
    pub selected_by_actor: BTreeMap<String, Vec<String>>,
    pub reasons_by_item: BTreeMap<String, Vec<Value>>,
    pub seen_by_item: BTreeMap<String, Vec<Value>>,
    pub reactions_by_item: BTreeMap<String, Vec<Value>>,
    pub video_notes_by_item: BTreeMap<String, Vec<Value>>,
    pub undo_stacks: BTreeMap<String, Vec<ActorHistoryEntry>>,
    pub redo_stacks: BTreeMap<String, Vec<ActorHistoryEntry>>,
}

impl ItemsMarksStore {
    pub fn record_actor_mutation(
        &mut self,
        actor_id: &str,
        kind: &str,
        target_id: &str,
        previous: Option<Value>,
        current: Option<Value>,
    ) {
        let actor = actor_id.trim();
        if actor.is_empty() {
            return;
        }
        let entry = ActorHistoryEntry {
            actor_id: actor.to_string(),
            kind: kind.to_string(),
            target_id: target_id.to_string(),
            previous,
            current,
            at: now_iso_utc(),
        };
        let stack = self.undo_stacks.entry(actor.to_string()).or_default();
        stack.push(entry);
        if stack.len() > 200 {
            stack.remove(0);
        }
        self.redo_stacks.remove(actor);
    }

    pub fn snapshot_fields(&self) -> (Vec<Value>, BTreeMap<String, Vec<Value>>, BTreeMap<String, Vec<Value>>, BTreeMap<String, Vec<Value>>) {
        (
            self.marks.clone(),
            self.reasons_by_item.clone(),
            self.seen_by_item.clone(),
            self.reactions_by_item.clone(),
        )
    }
}

fn next_id(prefix: &str) -> String {
    let seq = NEXT_OP_SEQ.fetch_add(1, Ordering::Relaxed);
    format!(
        "{prefix}:{:08x}",
        (now_epoch_ms() as u64).wrapping_add(seq) & 0xffff_ffff
    )
}

fn persist_marks_atomic(state: &DaemonState, marks: &[Value]) {
    let dir = state.data_dir_resolved().join("addressed-marks");
    if fs::create_dir_all(&dir).is_err() {
        return;
    }
    let path = dir.join("marks.json");
    let tmp = dir.join(format!("marks.{}.tmp", NEXT_OP_SEQ.fetch_add(1, Ordering::Relaxed)));
    if let Ok(raw) = serde_json::to_string_pretty(&json!({
        "schema_version": 1,
        "updated_at": now_iso_utc(),
        "operations": marks,
    })) {
        if fs::write(&tmp, raw).is_ok() {
            let _ = fs::rename(&tmp, &path);
        }
    }
}

fn parse_body_obj(body: &[u8]) -> Result<Map<String, Value>, (u16, Value)> {
    if body.is_empty() {
        return Ok(Map::new());
    }
    let Ok(val) = serde_json::from_slice::<Value>(body) else {
        return Err((400, json!({ "ok": false, "error": "invalid JSON body" })));
    };
    let Some(obj) = val.as_object().cloned() else {
        return Err((400, json!({ "ok": false, "error": "request body must be a JSON object" })));
    };
    Ok(obj)
}

fn actor_from(obj: &Map<String, Value>) -> String {
    obj.get("made_by")
        .or_else(|| obj.get("actor"))
        .or_else(|| obj.get("actor_id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("actor:local")
        .to_string()
}

/// Handle `POST /api/marks` — normalizes & parses via `libmarks_engine.dylib`.
pub fn handle_post_marks(state: &DaemonState, body: &[u8]) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let made_by = actor_from(&obj);
    let layer_path = obj
        .get("layer_path")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| state.active_layer_path());

    state.ensure_layer_exists(&layer_path, &made_by, None);

    // Delegate normalization to native libmarks_engine.dylib when available
    let mut op_payload = if let Some(raw_line) = obj.get("raw_line").or_else(|| obj.get("line")).and_then(|v| v.as_str()) {
        let req = json!({
            "verb": obj.get("verb").or_else(|| obj.get("shape")).and_then(|v| v.as_str()).unwrap_or(""),
            "args": obj.get("args").cloned().unwrap_or_else(|| json!({})),
            "raw_line": raw_line,
            "made_by": made_by,
            "layer_path": layer_path,
        });
        state
            .marks_normalize_op(&req)
            .ok()
            .and_then(|v| v.get("payload").cloned())
            .unwrap_or_else(|| Value::Object(obj.clone()))
    } else if state.marks_engine_loaded() {
        let verb = obj
            .get("verb")
            .or_else(|| obj.get("shape"))
            .or_else(|| obj.get("kind"))
            .and_then(|v| v.as_str())
            .unwrap_or("stroke");
        let req = json!({
            "verb": verb,
            "args": Value::Object(obj.clone()),
            "raw_line": Value::Null,
            "made_by": made_by,
            "layer_path": layer_path,
        });
        state
            .marks_normalize_op(&req)
            .ok()
            .and_then(|v| v.get("payload").cloned())
            .unwrap_or_else(|| Value::Object(obj.clone()))
    } else {
        Value::Object(obj.clone())
    };

    let mark_id = obj
        .get("id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| next_id("mark"));

    // Optional attention region via libmarks_engine.dylib
    let attention_region = {
        let kind = op_payload
            .get("shape")
            .or_else(|| op_payload.get("kind"))
            .and_then(|v| v.as_str())
            .unwrap_or("circle");
        state
            .marks_attention_region(&json!({
                "kind": kind,
                "mark": op_payload,
            }))
            .ok()
    };

    if let Some(m) = op_payload.as_object_mut() {
        m.insert("id".to_string(), Value::String(mark_id.clone()));
        m.entry("made_by".to_string())
            .or_insert_with(|| Value::String(made_by.clone()));
        m.entry("layer_path".to_string())
            .or_insert_with(|| Value::String(layer_path.clone()));
        m.entry("created_at".to_string())
            .or_insert_with(|| Value::String(now_iso_utc()));
        if let Some(ref reg) = attention_region {
            if reg.get("ok") == Some(&Value::Bool(true)) {
                m.insert("attention_region".to_string(), reg.clone());
            }
        }
        // Preserve caller-supplied extra fields (points, color, fade, etc.)
        for (k, v) in &obj {
            m.entry(k.clone()).or_insert_with(|| v.clone());
        }
    }

    let marks_snapshot = {
        let mut store = state
            .screen_items_store()
            .write()
            .unwrap_or_else(|e| e.into_inner());
        store.marks.push(op_payload.clone());
        store.record_actor_mutation(
            &made_by,
            "mark_add",
            &mark_id,
            None,
            Some(op_payload.clone()),
        );
        store.marks.clone()
    };
    persist_marks_atomic(state, &marks_snapshot);

    state.broadcast_ws(&json!({
        "type": "mark:operation",
        "operation": op_payload,
        "mark": op_payload,
    }));
    (
        200,
        json!({
            "ok": true,
            "id": mark_id,
            "operation": op_payload,
            "mark": op_payload,
            "marks_engine": state.marks_engine_loaded(),
            "count": marks_snapshot.len(),
        }),
    )
}

/// Handle `POST /api/marks/handwriting-to-text`.
pub fn handle_handwriting_to_text(state: &DaemonState, body: &[u8]) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let made_by = actor_from(&obj);
    let layer_path = obj
        .get("layer_path")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| state.active_layer_path());

    let text = obj
        .get("text")
        .or_else(|| obj.get("recognized_text"))
        .or_else(|| obj.get("hint"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| {
            let strokes = obj
                .get("strokes")
                .or_else(|| obj.get("points"))
                .and_then(|v| v.as_array())
                .map(|a| a.len())
                .unwrap_or(0);
            format!("Handwritten note ({strokes} strokes)")
        });

    let region = state
        .marks_attention_region(&json!({
            "kind": "stroke",
            "mark": Value::Object(obj.clone()),
        }))
        .ok();
    let x = region
        .as_ref()
        .and_then(|r| r.get("bbox"))
        .and_then(|b| b.get("x"))
        .and_then(|v| v.as_f64())
        .or_else(|| obj.get("x").and_then(|v| v.as_f64()))
        .unwrap_or(120.0);
    let y = region
        .as_ref()
        .and_then(|r| r.get("bbox"))
        .and_then(|b| b.get("y"))
        .and_then(|v| v.as_f64())
        .or_else(|| obj.get("y").and_then(|v| v.as_f64()))
        .unwrap_or(120.0);

    let item_id = next_id("note");
    let item = json!({
        "id": item_id,
        "item_id": item_id,
        "kind": "note",
        "title": "Handwriting",
        "text": text,
        "x": x,
        "y": y,
        "width": 320.0,
        "height": 140.0,
        "layer_path": layer_path,
        "made_by": made_by,
        "created_at": now_iso_utc(),
        "data": { "text": text, "source": "handwriting" },
    });
    let stored = state.upsert_board_item(item);
    state.broadcast_ws(&json!({ "type": "item:put", "item": stored }));
    (
        200,
        json!({
            "ok": true,
            "text": text,
            "item": stored,
            "attention_region": region,
        }),
    )
}

/// Handle `GET/POST/DELETE /api/items`.
pub fn handle_items_collection(
    state: &DaemonState,
    method: &str,
    query: &HashMap<String, String>,
    body: &[u8],
) -> (u16, Value) {
    match method {
        "GET" => {
            let mut items = state.snapshot_placed_items();
            if let Some(lp) = query.get("layer_path").filter(|s| !s.is_empty()) {
                items.retain(|it| it.get("layer_path").and_then(|v| v.as_str()) == Some(lp.as_str()));
            }
            if let Some(kind) = query.get("kind").filter(|s| !s.is_empty()) {
                items.retain(|it| it.get("kind").and_then(|v| v.as_str()) == Some(kind.as_str()));
            }
            if let Some(mb) = query.get("made_by").filter(|s| !s.is_empty()) {
                items.retain(|it| it.get("made_by").and_then(|v| v.as_str()) == Some(mb.as_str()));
            }
            (200, json!({ "ok": true, "items": items, "count": items.len() }))
        }
        "POST" => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return e,
            };
            let action = obj
                .get("action")
                .and_then(|v| v.as_str())
                .unwrap_or("put")
                .to_ascii_lowercase();
            match action.as_str() {
                "move" => {
                    let id = obj.get("id").or_else(|| obj.get("item_id")).and_then(|v| v.as_str()).unwrap_or("");
                    handle_item_move_fields(state, id, &obj)
                }
                "resize" => {
                    let id = obj.get("id").or_else(|| obj.get("item_id")).and_then(|v| v.as_str()).unwrap_or("");
                    let w = obj.get("width").and_then(|v| v.as_f64());
                    let h = obj.get("height").and_then(|v| v.as_f64());
                    let Some(updated) = state.mutate_board_item(id, |m| {
                        if let Some(wv) = w {
                            m.insert("width".to_string(), json!(wv.max(24.0)));
                        }
                        if let Some(hv) = h {
                            m.insert("height".to_string(), json!(hv.max(24.0)));
                        }
                        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                    }) else {
                        return (404, json!({ "ok": false, "error": format!("unknown item: {id}") }));
                    };
                    state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
                    (200, json!({ "ok": true, "item": updated }))
                }
                "remove" | "delete" => {
                    let id = obj.get("id").or_else(|| obj.get("item_id")).and_then(|v| v.as_str()).unwrap_or("");
                    handle_item_delete(state, id, &actor_from(&obj))
                }
                _ => {
                    let mut raw_item = obj
                        .get("item")
                        .and_then(|v| v.as_object())
                        .cloned()
                        .unwrap_or_else(|| obj.clone());
                    raw_item.remove("action");
                    let made_by = actor_from(&raw_item);
                    let id = raw_item
                        .get("id")
                        .or_else(|| raw_item.get("item_id"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(String::from)
                        .unwrap_or_else(|| next_id("item"));
                    let layer_path = raw_item
                        .get("layer_path")
                        .or_else(|| raw_item.get("layer"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(String::from)
                        .unwrap_or_else(|| state.active_layer_path());
                    state.ensure_layer_exists(&layer_path, &made_by, None);
                    raw_item.insert("id".to_string(), Value::String(id.clone()));
                    raw_item.insert("item_id".to_string(), Value::String(id.clone()));
                    raw_item.entry("kind".to_string()).or_insert_with(|| Value::String("card".to_string()));
                    raw_item.insert("layer_path".to_string(), Value::String(layer_path));
                    raw_item.entry("made_by".to_string()).or_insert_with(|| Value::String(made_by.clone()));
                    raw_item.entry("created_at".to_string()).or_insert_with(|| Value::String(now_iso_utc()));
                    raw_item.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                    let prev = state.get_placed_item(&id);
                    let stored = state.upsert_board_item(Value::Object(raw_item));
                    {
                        let mut store = state.screen_items_store().write().unwrap_or_else(|e| e.into_inner());
                        store.record_actor_mutation(&made_by, "item_put", &id, prev, Some(stored.clone()));
                    }
                    state.broadcast_ws(&json!({ "type": "item:put", "item": stored }));
                    (200, json!({ "ok": true, "id": id, "item": stored }))
                }
            }
        }
        "DELETE" => {
            let obj = parse_body_obj(body).unwrap_or_default();
            if let Some(id) = obj
                .get("id")
                .or_else(|| obj.get("item_id"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
            {
                return handle_item_delete(state, id, &actor_from(&obj));
            }
            let res = state.clear_placed_items(&obj);
            state.broadcast_ws(&json!({ "type": "items:cleared", "result": res }));
            (200, json!({ "ok": true, "removed": res["removed"], "count": res["count"] }))
        }
        _ => (405, json!({ "ok": false, "error": format!("method {method} not allowed") })),
    }
}

fn handle_item_delete(state: &DaemonState, item_id: &str, actor: &str) -> (u16, Value) {
    let iid = item_id.trim();
    if iid.is_empty() {
        return (400, json!({ "ok": false, "error": "item id is required" }));
    }
    let Some(removed) = state.remove_board_item(iid) else {
        return (404, json!({ "ok": false, "error": format!("unknown item: {iid}") }));
    };
    {
        let mut store = state.screen_items_store().write().unwrap_or_else(|e| e.into_inner());
        store.record_actor_mutation(actor, "item_remove", iid, Some(removed.clone()), None);
    }
    state.broadcast_ws(&json!({ "type": "item:remove", "id": iid }));
    (200, json!({ "ok": true, "removed": true, "id": iid, "item": removed }))
}

fn handle_item_move_fields(state: &DaemonState, item_id: &str, obj: &Map<String, Value>) -> (u16, Value) {
    let x = obj.get("x").and_then(|v| v.as_f64());
    let y = obj.get("y").and_then(|v| v.as_f64());
    let dx = obj.get("dx").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let dy = obj.get("dy").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let layer_path = obj.get("layer_path").and_then(|v| v.as_str()).map(String::from);

    let Some(updated) = state.mutate_board_item(item_id, |m| {
        let cur_x = m.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let cur_y = m.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
        m.insert("x".to_string(), json!(x.unwrap_or(cur_x + dx)));
        m.insert("y".to_string(), json!(y.unwrap_or(cur_y + dy)));
        if let Some(ref lp) = layer_path {
            m.insert("layer_path".to_string(), Value::String(lp.clone()));
        }
        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
    }) else {
        return (404, json!({ "ok": false, "error": format!("unknown item: {item_id}") }));
    };
    state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
    (200, json!({ "ok": true, "item": updated }))
}

/// Dispatch all `/api/items/*` and `/api/burst` routes.
pub fn dispatch_items_route(
    state: &DaemonState,
    method: &str,
    subpath: &str,
    query: &HashMap<String, String>,
    body: &[u8],
) -> Option<(u16, Value)> {
    // Static collection subpaths first
    match (method, subpath) {
        ("POST", "select-by-actor") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let actor = actor_from(&obj);
            let target_actor = obj
                .get("target_actor")
                .or_else(|| obj.get("made_by"))
                .and_then(|v| v.as_str())
                .unwrap_or(&actor)
                .to_string();
            let matching_ids: Vec<String> = state
                .snapshot_placed_items()
                .into_iter()
                .filter(|it| it.get("made_by").and_then(|v| v.as_str()) == Some(target_actor.as_str()))
                .filter_map(|it| {
                    it.get("id")
                        .or_else(|| it.get("item_id"))
                        .and_then(|v| v.as_str())
                        .map(String::from)
                })
                .collect();
            {
                let mut store = state.screen_items_store().write().unwrap_or_else(|e| e.into_inner());
                store.selected_by_actor.insert(actor.clone(), matching_ids.clone());
            }
            state.broadcast_ws(&json!({
                "type": "items:selected",
                "actor": actor,
                "target_actor": target_actor,
                "item_ids": matching_ids,
            }));
            return Some((
                200,
                json!({
                    "ok": true,
                    "actor": actor,
                    "target_actor": target_actor,
                    "item_ids": matching_ids,
                    "count": matching_ids.len(),
                }),
            ));
        }
        ("POST", "act-selected") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let actor = actor_from(&obj);
            let action = obj
                .get("action")
                .and_then(|v| v.as_str())
                .unwrap_or("highlight")
                .to_ascii_lowercase();
            let ids: Vec<String> = obj
                .get("item_ids")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_else(|| {
                    let store = state.screen_items_store().read().unwrap_or_else(|e| e.into_inner());
                    store.selected_by_actor.get(&actor).cloned().unwrap_or_default()
                });
            let mut affected = Vec::new();
            for iid in &ids {
                match action.as_str() {
                    "delete" | "remove" => {
                        if state.remove_board_item(iid).is_some() {
                            affected.push(iid.clone());
                            state.broadcast_ws(&json!({ "type": "item:remove", "id": iid }));
                        }
                    }
                    "lock" | "unlock" => {
                        let locked = action == "lock";
                        if let Some(it) = state.mutate_board_item(iid, |m| {
                            m.insert("locked".to_string(), Value::Bool(locked));
                            m.insert("locked_by".to_string(), Value::String(actor.clone()));
                        }) {
                            affected.push(iid.clone());
                            state.broadcast_ws(&json!({ "type": "item:put", "item": it }));
                        }
                    }
                    "move" => {
                        let dx = obj.get("dx").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        let dy = obj.get("dy").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        if let Some(it) = state.mutate_board_item(iid, |m| {
                            let cx = m.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
                            let cy = m.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
                            m.insert("x".to_string(), json!(cx + dx));
                            m.insert("y".to_string(), json!(cy + dy));
                        }) {
                            affected.push(iid.clone());
                            state.broadcast_ws(&json!({ "type": "item:put", "item": it }));
                        }
                    }
                    _ => {
                        if let Some(it) = state.mutate_board_item(iid, |m| {
                            m.insert("last_bulk_action".to_string(), Value::String(action.clone()));
                        }) {
                            affected.push(iid.clone());
                            state.broadcast_ws(&json!({ "type": "item:put", "item": it }));
                        }
                    }
                }
            }
            return Some((
                200,
                json!({
                    "ok": true,
                    "action": action,
                    "actor": actor,
                    "affected_ids": affected,
                    "count": affected.len(),
                }),
            ));
        }
        ("POST", "auto-arrange") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let layout = obj.get("layout").and_then(|v| v.as_str()).unwrap_or("grid");
            let layer_path = obj.get("layer_path").and_then(|v| v.as_str());
            let cols = obj.get("columns").and_then(|v| v.as_u64()).unwrap_or(3).max(1) as usize;
            let gap = obj.get("gap").and_then(|v| v.as_f64()).unwrap_or(24.0);
            let origin_x = obj.get("origin_x").and_then(|v| v.as_f64()).unwrap_or(60.0);
            let origin_y = obj.get("origin_y").and_then(|v| v.as_f64()).unwrap_or(80.0);

            let items = state.snapshot_placed_items();
            let target_ids: Vec<String> = items
                .iter()
                .filter(|it| {
                    layer_path.map_or(true, |lp| {
                        it.get("layer_path").and_then(|v| v.as_str()) == Some(lp)
                    })
                })
                .filter_map(|it| {
                    it.get("id")
                        .or_else(|| it.get("item_id"))
                        .and_then(|v| v.as_str())
                        .map(String::from)
                })
                .collect();

            let mut arranged = Vec::new();
            for (idx, iid) in target_ids.iter().enumerate() {
                let (nx, ny) = match layout {
                    "row" => (origin_x + (idx as f64) * (340.0 + gap), origin_y),
                    "column" | "stack" => (origin_x, origin_y + (idx as f64) * (220.0 + gap)),
                    "cascade" => (origin_x + (idx as f64) * 36.0, origin_y + (idx as f64) * 36.0),
                    _ => {
                        let c = idx % cols;
                        let r = idx / cols;
                        (
                            origin_x + (c as f64) * (340.0 + gap),
                            origin_y + (r as f64) * (240.0 + gap),
                        )
                    }
                };
                if let Some(updated) = state.mutate_board_item(iid, |m| {
                    m.insert("x".to_string(), json!(nx));
                    m.insert("y".to_string(), json!(ny));
                    m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                }) {
                    arranged.push(updated);
                }
            }
            state.broadcast_ws(&json!({
                "type": "items:arranged",
                "layout": layout,
                "items": arranged,
            }));
            return Some((
                200,
                json!({ "ok": true, "layout": layout, "count": arranged.len(), "items": arranged }),
            ));
        }
        ("POST", "voice-move") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let cmd = obj
                .get("command")
                .or_else(|| obj.get("utterance"))
                .or_else(|| obj.get("text"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            let step = obj.get("step_px").and_then(|v| v.as_f64()).unwrap_or(120.0);
            let mut dx = obj.get("dx").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let mut dy = obj.get("dy").and_then(|v| v.as_f64()).unwrap_or(0.0);
            if cmd.contains("left") {
                dx -= step;
            }
            if cmd.contains("right") {
                dx += step;
            }
            if cmd.contains("up") || cmd.contains("top") {
                dy -= step;
            }
            if cmd.contains("down") || cmd.contains("bottom") {
                dy += step;
            }
            let item_id = obj
                .get("item_id")
                .or_else(|| obj.get("id"))
                .and_then(|v| v.as_str())
                .map(String::from)
                .or_else(|| {
                    state.snapshot_placed_items().last().and_then(|it| {
                        it.get("id")
                            .or_else(|| it.get("item_id"))
                            .and_then(|v| v.as_str())
                            .map(String::from)
                    })
                });
            let Some(iid) = item_id else {
                return Some((404, json!({ "ok": false, "error": "no target item to move" })));
            };
            let Some(updated) = state.mutate_board_item(&iid, |m| {
                let cx = m.get("x").and_then(|v| v.as_f64()).unwrap_or(100.0);
                let cy = m.get("y").and_then(|v| v.as_f64()).unwrap_or(100.0);
                if cmd.contains("center") {
                    m.insert("x".to_string(), json!(420.0));
                    m.insert("y".to_string(), json!(260.0));
                } else {
                    m.insert("x".to_string(), json!((cx + dx).max(0.0)));
                    m.insert("y".to_string(), json!((cy + dy).max(0.0)));
                }
                if cmd.contains("bigger") || cmd.contains("larger") {
                    let w = m.get("width").and_then(|v| v.as_f64()).unwrap_or(320.0);
                    let h = m.get("height").and_then(|v| v.as_f64()).unwrap_or(200.0);
                    m.insert("width".to_string(), json!((w * 1.25).round()));
                    m.insert("height".to_string(), json!((h * 1.25).round()));
                } else if cmd.contains("smaller") || cmd.contains("shrink") {
                    let w = m.get("width").and_then(|v| v.as_f64()).unwrap_or(320.0);
                    let h = m.get("height").and_then(|v| v.as_f64()).unwrap_or(200.0);
                    m.insert("width".to_string(), json!((w * 0.8).max(80.0).round()));
                    m.insert("height".to_string(), json!((h * 0.8).max(60.0).round()));
                }
                m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
            }) else {
                return Some((404, json!({ "ok": false, "error": format!("unknown item: {iid}") })));
            };
            state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
            return Some((200, json!({ "ok": true, "command": cmd, "dx": dx, "dy": dy, "item": updated })));
        }
        _ => {}
    }

    // Per-item subpaths: `{item_id}/{action}` or `{item_id}`
    if let Some((item_id, action)) = subpath.rsplit_once('/') {
        if !item_id.is_empty() && !action.is_empty() {
            match (method, action) {
                ("GET", "why") => {
                    let question = query.get("question").cloned().unwrap_or_default();
                    let Some(item) = state.get_placed_item(item_id) else {
                        return Some((404, json!({ "ok": false, "error": format!("unknown item: {item_id}") })));
                    };
                    let reasons = state
                        .screen_items_store()
                        .read()
                        .unwrap_or_else(|e| e.into_inner())
                        .reasons_by_item
                        .get(item_id)
                        .cloned()
                        .unwrap_or_default();
                    let comments = state.list_comments_for_item(item_id);
                    let made_by = item.get("made_by").and_then(|v| v.as_str()).unwrap_or("actor:unknown");
                    let title = item.get("title").and_then(|v| v.as_str()).unwrap_or(item_id);
                    let answer = if let Some(first) = reasons.last().and_then(|r| r.get("reason").and_then(|v| v.as_str())) {
                        format!("{title} was placed by {made_by}: {first}")
                    } else {
                        format!("{title} was placed by {made_by}.")
                    };
                    return Some((
                        200,
                        json!({
                            "ok": true,
                            "item_id": item_id,
                            "question": question,
                            "made_by": made_by,
                            "answer": answer,
                            "reasons": reasons,
                            "comments": comments,
                            "item": item,
                        }),
                    ));
                }
                ("GET", "reasons") => {
                    let reasons = state
                        .screen_items_store()
                        .read()
                        .unwrap_or_else(|e| e.into_inner())
                        .reasons_by_item
                        .get(item_id)
                        .cloned()
                        .unwrap_or_default();
                    return Some((200, json!({ "ok": true, "item_id": item_id, "reasons": reasons })));
                }
                ("POST", "reasons") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let reason_text = obj
                        .get("reason")
                        .or_else(|| obj.get("text"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .unwrap_or("");
                    if reason_text.is_empty() {
                        return Some((400, json!({ "ok": false, "error": "reason text is required" })));
                    }
                    let row = json!({
                        "id": next_id("reason"),
                        "item_id": item_id,
                        "reason": reason_text,
                        "made_by": actor_from(&obj),
                        "created_at": now_iso_utc(),
                    });
                    let all = {
                        let mut store = state.screen_items_store().write().unwrap_or_else(|e| e.into_inner());
                        let entry = store.reasons_by_item.entry(item_id.to_string()).or_default();
                        entry.push(row.clone());
                        entry.clone()
                    };
                    state.broadcast_ws(&json!({ "type": "item:reason", "item_id": item_id, "reason": row }));
                    return Some((200, json!({ "ok": true, "item_id": item_id, "reason": row, "reasons": all })));
                }
                ("GET", "seen") => {
                    let seen = state
                        .screen_items_store()
                        .read()
                        .unwrap_or_else(|e| e.into_inner())
                        .seen_by_item
                        .get(item_id)
                        .cloned()
                        .unwrap_or_default();
                    return Some((200, json!({ "ok": true, "item_id": item_id, "seen": seen })));
                }
                ("POST", "seen") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let actor = actor_from(&obj);
                    let row = json!({
                        "actor": actor,
                        "seen_at": now_iso_utc(),
                    });
                    let all = {
                        let mut store = state.screen_items_store().write().unwrap_or_else(|e| e.into_inner());
                        let entry = store.seen_by_item.entry(item_id.to_string()).or_default();
                        entry.retain(|r| r.get("actor").and_then(|v| v.as_str()) != Some(actor.as_str()));
                        entry.push(row.clone());
                        entry.clone()
                    };
                    state.broadcast_ws(&json!({ "type": "item:seen", "item_id": item_id, "seen": all }));
                    return Some((200, json!({ "ok": true, "item_id": item_id, "seen": all })));
                }
                ("POST", "move") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    return Some(handle_item_move_fields(state, item_id, &obj));
                }
                ("POST", "transform") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let Some(updated) = state.mutate_board_item(item_id, |m| {
                        for k in ["rotation", "rotate", "scale", "crop", "opacity", "z_index", "width", "height", "x", "y"] {
                            if let Some(v) = obj.get(k) {
                                let target_k = if k == "rotate" { "rotation" } else { k };
                                m.insert(target_k.to_string(), v.clone());
                            }
                        }
                        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                    }) else {
                        return Some((404, json!({ "ok": false, "error": format!("unknown item: {item_id}") })));
                    };
                    state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
                    return Some((200, json!({ "ok": true, "item": updated })));
                }
                ("POST", "lock") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let locked = obj.get("locked").and_then(|v| v.as_bool()).unwrap_or(true);
                    let actor = actor_from(&obj);
                    let Some(updated) = state.mutate_board_item(item_id, |m| {
                        m.insert("locked".to_string(), Value::Bool(locked));
                        m.insert("locked_by".to_string(), if locked { Value::String(actor.clone()) } else { Value::Null });
                        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                    }) else {
                        return Some((404, json!({ "ok": false, "error": format!("unknown item: {item_id}") })));
                    };
                    state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
                    return Some((200, json!({ "ok": true, "locked": locked, "item": updated })));
                }
                ("POST", "pin-window") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let pin = json!({
                        "window_id": obj.get("window_id").cloned().unwrap_or(Value::Null),
                        "app_name": obj.get("app_name").cloned().unwrap_or(Value::Null),
                        "rel_x": obj.get("rel_x").cloned().unwrap_or(json!(0.0)),
                        "rel_y": obj.get("rel_y").cloned().unwrap_or(json!(0.0)),
                        "pinned_at": now_iso_utc(),
                    });
                    let Some(updated) = state.mutate_board_item(item_id, |m| {
                        m.insert("window_pin".to_string(), pin.clone());
                        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                    }) else {
                        return Some((404, json!({ "ok": false, "error": format!("unknown item: {item_id}") })));
                    };
                    state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
                    return Some((200, json!({ "ok": true, "window_pin": pin, "item": updated })));
                }
                ("POST", "pin-media") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let pin = json!({
                        "media_id": obj.get("media_id").cloned().unwrap_or(Value::Null),
                        "time_ms": obj.get("time_ms").or_else(|| obj.get("timestamp_ms")).cloned().unwrap_or(json!(0)),
                        "duration_ms": obj.get("duration_ms").cloned().unwrap_or(json!(3000)),
                        "pinned_at": now_iso_utc(),
                    });
                    let Some(updated) = state.mutate_board_item(item_id, |m| {
                        m.insert("media_pin".to_string(), pin.clone());
                        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                    }) else {
                        return Some((404, json!({ "ok": false, "error": format!("unknown item: {item_id}") })));
                    };
                    state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
                    return Some((200, json!({ "ok": true, "media_pin": pin, "item": updated })));
                }
                ("GET", "reactions") => {
                    let reactions = state
                        .screen_items_store()
                        .read()
                        .unwrap_or_else(|e| e.into_inner())
                        .reactions_by_item
                        .get(item_id)
                        .cloned()
                        .unwrap_or_default();
                    return Some((200, json!({ "ok": true, "item_id": item_id, "reactions": reactions })));
                }
                ("POST", "reactions") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let emoji = obj
                        .get("emoji")
                        .or_else(|| obj.get("reaction"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("thumbs_up");
                    let actor = actor_from(&obj);
                    let delta = obj.get("delta").and_then(|v| v.as_i64()).unwrap_or(1);
                    let row = json!({
                        "emoji": emoji,
                        "actor": actor,
                        "delta": delta,
                        "at": now_iso_utc(),
                    });
                    let all = {
                        let mut store = state.screen_items_store().write().unwrap_or_else(|e| e.into_inner());
                        let entry = store.reactions_by_item.entry(item_id.to_string()).or_default();
                        if delta < 0 {
                            entry.retain(|r| {
                                !(r.get("emoji").and_then(|v| v.as_str()) == Some(emoji)
                                    && r.get("actor").and_then(|v| v.as_str()) == Some(actor.as_str()))
                            });
                        } else {
                            entry.push(row.clone());
                        }
                        entry.clone()
                    };
                    state.broadcast_ws(&json!({
                        "type": "item:reactions",
                        "item_id": item_id,
                        "reactions": all,
                    }));
                    return Some((200, json!({ "ok": true, "item_id": item_id, "reaction": row, "reactions": all })));
                }
                ("POST", "character-action") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let act = obj.get("action").and_then(|v| v.as_str()).unwrap_or("wave");
                    let ev = json!({
                        "type": "character:action",
                        "item_id": item_id,
                        "action": act,
                        "actor": actor_from(&obj),
                        "at": now_iso_utc(),
                    });
                    let _ = state.mutate_board_item(item_id, |m| {
                        m.insert("last_character_action".to_string(), Value::String(act.to_string()));
                    });
                    state.broadcast_ws(&ev);
                    return Some((200, json!({ "ok": true, "event": ev })));
                }
                ("POST", "to-task") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let Some(item) = state.get_placed_item(item_id) else {
                        return Some((404, json!({ "ok": false, "error": format!("unknown item: {item_id}") })));
                    };
                    let title = obj
                        .get("title")
                        .and_then(|v| v.as_str())
                        .or_else(|| item.get("title").and_then(|v| v.as_str()))
                        .unwrap_or(item_id)
                        .to_string();
                    let task_id = next_id("task");
                    let task_item = json!({
                        "id": task_id,
                        "item_id": task_id,
                        "kind": "task",
                        "title": title,
                        "source_item_id": item_id,
                        "status": "open",
                        "made_by": actor_from(&obj),
                        "layer_path": item.get("layer_path").cloned().unwrap_or_else(|| Value::String(state.active_layer_path())),
                        "created_at": now_iso_utc(),
                    });
                    let stored = state.upsert_board_item(task_item);
                    state.broadcast_ws(&json!({ "type": "item:put", "item": stored }));
                    return Some((200, json!({ "ok": true, "task": stored, "source_item_id": item_id })));
                }
                ("POST", "burst") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    return Some(emit_burst(state, Some(item_id), &obj));
                }
                ("POST", "video-notes") => {
                    let obj = match parse_body_obj(body) {
                        Ok(o) => o,
                        Err(e) => return Some(e),
                    };
                    let text = obj.get("text").or_else(|| obj.get("note")).and_then(|v| v.as_str()).unwrap_or("").trim();
                    if text.is_empty() {
                        return Some((400, json!({ "ok": false, "error": "video note text is required" })));
                    }
                    let note = json!({
                        "id": next_id("vnote"),
                        "item_id": item_id,
                        "time_ms": obj.get("time_ms").or_else(|| obj.get("timestamp_ms")).cloned().unwrap_or(json!(0)),
                        "text": text,
                        "made_by": actor_from(&obj),
                        "created_at": now_iso_utc(),
                    });
                    let all = {
                        let mut store = state.screen_items_store().write().unwrap_or_else(|e| e.into_inner());
                        let entry = store.video_notes_by_item.entry(item_id.to_string()).or_default();
                        entry.push(note.clone());
                        entry.clone()
                    };
                    state.broadcast_ws(&json!({ "type": "item:video_note", "item_id": item_id, "note": note }));
                    return Some((200, json!({ "ok": true, "item_id": item_id, "note": note, "notes": all })));
                }
                _ => {}
            }
        }
    }

    // Fallback: `PATCH /api/items/{item_id}` or `DELETE /api/items/{item_id}` (supports IDs with `/`)
    match method {
        "PATCH" => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let Some(updated) = state.mutate_board_item(subpath, |m| {
                for (k, v) in &obj {
                    if k != "id" && k != "item_id" {
                        m.insert(k.clone(), v.clone());
                    }
                }
                m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
            }) else {
                return Some((404, json!({ "ok": false, "error": format!("unknown item: {subpath}") })));
            };
            state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
            Some((200, json!({ "ok": true, "item": updated })))
        }
        "DELETE" => {
            let obj = parse_body_obj(body).unwrap_or_default();
            Some(handle_item_delete(state, subpath, &actor_from(&obj)))
        }
        "GET" => {
            let Some(item) = state.get_placed_item(subpath) else {
                return Some((404, json!({ "ok": false, "error": format!("unknown item: {subpath}") })));
            };
            Some((200, json!({ "ok": true, "item": item })))
        }
        _ => None,
    }
}

pub fn handle_global_burst(state: &DaemonState, body: &[u8]) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let item_id = obj.get("item_id").and_then(|v| v.as_str());
    emit_burst(state, item_id, &obj)
}

fn emit_burst(state: &DaemonState, item_id: Option<&str>, obj: &Map<String, Value>) -> (u16, Value) {
    let burst = json!({
        "id": next_id("burst"),
        "item_id": item_id,
        "kind": obj.get("kind").or_else(|| obj.get("style")).and_then(|v| v.as_str()).unwrap_or("confetti"),
        "emoji": obj.get("emoji").cloned().unwrap_or(Value::Null),
        "x": obj.get("x").cloned().unwrap_or(Value::Null),
        "y": obj.get("y").cloned().unwrap_or(Value::Null),
        "count": obj.get("count").and_then(|v| v.as_u64()).unwrap_or(18),
        "actor": actor_from(obj),
        "at": now_iso_utc(),
    });
    state.broadcast_ws(&json!({ "type": "burst:emit", "burst": burst }));
    (200, json!({ "ok": true, "burst": burst }))
}
