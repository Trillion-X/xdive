//! Native Safety, Accessibility, Styles, Tools, Spotlight, Search, Window Anchors & Sessions.
//!
//! Replaces 24 routes from `screen_layer_bridge.py`:
//! - `POST /api/styles`, `POST /api/tools`, `GET /api/item-kinds`, `GET /api/search`, `POST /api/spotlight`
//! - `POST /api/window-anchors`, `POST /api/window-anchors/move`
//! - `POST /api/safety/action-preview`, `POST /api/safety/action-preview/{id}/resolve`, `POST /api/safety/refusal`
//! - `GET/POST /api/safety/kill-switch`, `GET/POST /api/safety/spend`, `GET/POST /api/safety/touched-files`
//! - `POST /api/safety/approval-card`, `GET/POST /api/safety/privacy-mask`, `POST /api/safety/check-mask`
//! - `GET/POST /api/accessibility/{single-focus, low-vision, deaf-captions, read-aloud, what-was-i-doing}`
//! - `GET /api/accessibility/describe/{id}`
//! - `GET/POST /api/sessions`

use crate::on_your_screen::Kept;
use crate::state::{now_epoch_ms, now_iso_utc, DaemonState};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::sync::atomic::{AtomicU64, Ordering};

static NEXT_SA_SEQ: AtomicU64 = AtomicU64::new(1);

fn next_id(prefix: &str) -> String {
    let seq = NEXT_SA_SEQ.fetch_add(1, Ordering::Relaxed);
    format!(
        "{prefix}:{:08x}",
        (now_epoch_ms() as u64).wrapping_add(seq) & 0xffff_ffff
    )
}

#[derive(Debug)]
pub struct SafetyA11yStore {
    pub styles: Kept<Vec<Value>>,
    pub tools: Kept<Vec<Value>>,
    pub spotlight: Value,
    pub window_anchors: BTreeMap<String, Value>,
    pub action_previews: BTreeMap<String, Value>,
    pub kill_switch: Value,
    pub spend_ledger: Value,
    pub touched_files: Vec<Value>,
    pub privacy_mask: Value,
    pub single_focus: Value,
    pub low_vision: Value,
    pub deaf_captions: Value,
    pub read_aloud: Value,
    pub layer_memory: Value,
    pub sessions: Kept<Vec<Value>>,
}

impl Default for SafetyA11yStore {
    fn default() -> Self {
        Self {
            styles: Kept::default(),
            tools: Kept::default(),
            spotlight: json!({ "item_id": Value::Null, "dim_opacity": 0.22 }),
            window_anchors: BTreeMap::new(),
            action_previews: BTreeMap::new(),
            kill_switch: json!({
                "engaged": false,
                "engaged_by": Value::Null,
                "engaged_at": Value::Null,
                "reason": "",
                "item_id": Value::Null,
            }),
            spend_ledger: json!({
                "entries": [],
                "by_actor": {},
                "by_layer": {},
                "total_usd": 0.0,
                "budget_usd": Value::Null,
                "counter_item_id": Value::Null,
            }),
            touched_files: Vec::new(),
            privacy_mask: json!({ "enabled": false, "blur_px": 18, "regions": [] }),
            single_focus: json!({
                "enabled": false,
                "layer_path": Value::Null,
                "focused_item_id": Value::Null,
                "queue": [],
                "index": 0,
            }),
            low_vision: json!({
                "zoom": 1.0,
                "high_contrast": false,
                "speak_descriptions": true,
                "last_description": Value::Null,
            }),
            deaf_captions: json!({
                "enabled": false,
                "layer_path": "/workspace/default",
                "last_item_id": Value::Null,
                "count": 0,
            }),
            read_aloud: json!({
                "item_id": Value::Null,
                "words": [],
                "word_index": 0,
                "rate_wpm": 160,
                "playing": false,
                "dyslexia_font": false,
            }),
            layer_memory: json!({
                "last_layer_path": "/workspace/default",
                "history": [],
            }),
            sessions: Kept::default(),
        }
    }
}

fn persist_json_file(state: &DaemonState, filename: &str, value: &Value) {
    let dir = state.data_dir_resolved();
    if fs::create_dir_all(&dir).is_err() {
        return;
    }
    let path = dir.join(filename);
    let tmp = dir.join(format!("{filename}.{}.tmp", NEXT_SA_SEQ.fetch_add(1, Ordering::Relaxed)));
    if let Ok(raw) = serde_json::to_string_pretty(value) {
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
        return Err((400, json!({ "ok": false, "error": "body must be a JSON object" })));
    };
    Ok(obj)
}

/// Load open DATA `item-kinds.json` merged with `screen-layer-kinds.json`.
pub fn load_item_kinds_catalog(state: &DaemonState) -> Value {
    let mut base: Option<Value> = None;
    let mut extra_kinds: Vec<Value> = Vec::new();
    for root in state.discovery_roots_list() {
        if base.is_none() {
            for rel in [
                "tools/keep-a-space-board/read-data/item-kinds.json",
                "Contents/Resources/brain/tools/keep-a-space-board/read-data/item-kinds.json",
            ] {
                let p = root.join(rel);
                if p.is_file() {
                    if let Ok(raw) = fs::read_to_string(&p) {
                        if let Ok(parsed) = serde_json::from_str::<Value>(&raw) {
                            base = Some(parsed);
                            break;
                        }
                    }
                }
            }
        }
        if extra_kinds.is_empty() {
            for rel in [
                "tools/screens/read-data/screen-layer-kinds.json",
                "Contents/Resources/brain/tools/screens/read-data/screen-layer-kinds.json",
            ] {
                let p = root.join(rel);
                if p.is_file() {
                    if let Ok(raw) = fs::read_to_string(&p) {
                        if let Ok(parsed) = serde_json::from_str::<Value>(&raw) {
                            if let Some(arr) = parsed.get("kinds").and_then(|v| v.as_array()) {
                                extra_kinds = arr.clone();
                                break;
                            }
                        }
                    }
                }
            }
        }
    }

    let mut catalog = base.unwrap_or_else(|| json!({ "schema_version": 1, "kinds": [] }));
    if let Some(arr) = catalog.get_mut("kinds").and_then(|v| v.as_array_mut()) {
        let mut seen: HashSet<String> = arr
            .iter()
            .filter_map(|k| k.get("kind").and_then(|v| v.as_str()).map(String::from))
            .collect();
        for entry in extra_kinds {
            if let Some(k) = entry.get("kind").and_then(|v| v.as_str()) {
                if !k.is_empty() && seen.insert(k.to_string()) {
                    arr.push(entry);
                }
            }
        }
    }
    catalog
}

/// Dispatch all safety, a11y, styles, tools, item-kinds, search, spotlight, window-anchors, and sessions routes.
pub fn dispatch_safety_a11y_route(
    state: &DaemonState,
    method: &str,
    path: &str,
    query: &HashMap<String, String>,
    body: &[u8],
) -> Option<(u16, Value)> {
    match (method, path) {
        ("POST", "/api/styles") | ("POST", "/v1/styles") => {
            let mut obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            obj.entry("id".to_string()).or_insert_with(|| Value::String(next_id("style")));
            obj.entry("created_at".to_string()).or_insert_with(|| Value::String(now_iso_utc()));
            let style = Value::Object(obj);
            let count = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                store.styles.put(style.clone());
                store.styles.len()
            };
            state.broadcast_ws(&json!({ "type": "mark:style", "style": style }));
            Some((200, json!({ "ok": true, "style": style, "count": count })))
        }
        ("POST", "/api/tools") | ("POST", "/v1/tools") => {
            let mut obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            obj.entry("id".to_string()).or_insert_with(|| Value::String(next_id("tool")));
            obj.entry("created_at".to_string()).or_insert_with(|| Value::String(now_iso_utc()));
            let tool = Value::Object(obj);
            let count = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                store.tools.put(tool.clone());
                store.tools.len()
            };
            state.broadcast_ws(&json!({ "type": "mark:tool", "tool": tool }));
            Some((200, json!({ "ok": true, "tool": tool, "count": count })))
        }
        ("GET", "/api/item-kinds") | ("GET", "/v1/item-kinds") => {
            let catalog = load_item_kinds_catalog(state);
            let count = catalog.get("kinds").and_then(|v| v.as_array()).map(|a| a.len()).unwrap_or(0);
            Some((200, json!({ "ok": true, "count": count, "catalog": catalog, "kinds": catalog["kinds"] })))
        }
        ("GET", "/api/search") | ("GET", "/v1/search") => {
            let q = query
                .get("q")
                .or_else(|| query.get("query"))
                .map(|s| s.trim().to_ascii_lowercase())
                .unwrap_or_default();
            let mode = query.get("mode").cloned().unwrap_or_else(|| "all".to_string());
            let layer_filter = query.get("layer_path").filter(|s| !s.is_empty()).cloned();

            let item_hits: Vec<Value> = state
                .snapshot_placed_items()
                .into_iter()
                .filter(|it| {
                    if let Some(ref lp) = layer_filter {
                        if it.get("layer_path").and_then(|v| v.as_str()) != Some(lp.as_str()) {
                            return false;
                        }
                    }
                    if q.is_empty() {
                        return true;
                    }
                    it.to_string().to_ascii_lowercase().contains(&q)
                })
                .collect();
            let mark_hits: Vec<Value> = state
                .screen_items_store()
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .marks
                .iter()
                .filter(|m| {
                    if let Some(ref lp) = layer_filter {
                        if m.get("layer_path").and_then(|v| v.as_str()) != Some(lp.as_str()) {
                            return false;
                        }
                    }
                    if q.is_empty() {
                        return true;
                    }
                    m.to_string().to_ascii_lowercase().contains(&q)
                })
                .cloned()
                .collect();
            let total = item_hits.len() + mark_hits.len();
            Some((
                200,
                json!({
                    "ok": true,
                    "query": q,
                    "mode": mode,
                    "layer_path": layer_filter,
                    "items": item_hits,
                    "marks": mark_hits,
                    "total": total,
                }),
            ))
        }
        ("POST", "/api/spotlight") | ("POST", "/v1/spotlight") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let item_id = obj
                .get("item_id")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from);
            let dim_opacity = obj
                .get("dim_opacity")
                .and_then(|v| v.as_f64())
                .unwrap_or(0.22)
                .clamp(0.05, 0.85);
            let spot = json!({ "item_id": item_id, "dim_opacity": dim_opacity });
            {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                store.spotlight = spot.clone();
            }
            state.broadcast_ws(&json!({ "type": "spotlight:updated", "spotlight": spot }));
            Some((200, json!({ "ok": true, "spotlight": spot })))
        }
        ("POST", "/api/window-anchors") | ("POST", "/v1/window-anchors") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let window_id = obj
                .get("window_id")
                .or_else(|| obj.get("id"))
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| next_id("win"));
            let anchor = json!({
                "window_id": window_id,
                "app_name": obj.get("app_name").cloned().unwrap_or(Value::Null),
                "x": obj.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0),
                "y": obj.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0),
                "width": obj.get("width").and_then(|v| v.as_f64()).unwrap_or(1200.0),
                "height": obj.get("height").and_then(|v| v.as_f64()).unwrap_or(800.0),
                "item_ids": obj.get("item_ids").cloned().unwrap_or_else(|| json!([])),
                "updated_at": now_iso_utc(),
            });
            {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                store.window_anchors.insert(window_id.clone(), anchor.clone());
            }
            state.broadcast_ws(&json!({ "type": "window:anchored", "anchor": anchor }));
            Some((200, json!({ "ok": true, "anchor": anchor })))
        }
        ("POST", "/api/window-anchors/move") | ("POST", "/v1/window-anchors/move") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let window_id = obj
                .get("window_id")
                .or_else(|| obj.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            let new_x = obj.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let new_y = obj.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let (dx, dy, anchor) = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                let prev = store.window_anchors.get(&window_id).cloned();
                let old_x = prev.as_ref().and_then(|p| p.get("x")).and_then(|v| v.as_f64()).unwrap_or(new_x);
                let old_y = prev.as_ref().and_then(|p| p.get("y")).and_then(|v| v.as_f64()).unwrap_or(new_y);
                let dx = obj.get("dx").and_then(|v| v.as_f64()).unwrap_or(new_x - old_x);
                let dy = obj.get("dy").and_then(|v| v.as_f64()).unwrap_or(new_y - old_y);
                let mut updated = prev.unwrap_or_else(|| json!({ "window_id": window_id }));
                if let Some(m) = updated.as_object_mut() {
                    m.insert("x".to_string(), json!(new_x));
                    m.insert("y".to_string(), json!(new_y));
                    if let Some(w) = obj.get("width") {
                        m.insert("width".to_string(), w.clone());
                    }
                    if let Some(h) = obj.get("height") {
                        m.insert("height".to_string(), h.clone());
                    }
                    m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                }
                if !window_id.is_empty() {
                    store.window_anchors.insert(window_id.clone(), updated.clone());
                }
                (dx, dy, updated)
            };
            // Reposition pinned items
            let mut moved_items = Vec::new();
            for item in state.snapshot_placed_items() {
                let pinned_win = item
                    .get("window_pin")
                    .and_then(|p| p.get("window_id"))
                    .and_then(|v| v.as_str());
                if pinned_win == Some(window_id.as_str()) {
                    if let Some(iid) = item.get("id").or_else(|| item.get("item_id")).and_then(|v| v.as_str()) {
                        if let Some(moved) = state.mutate_board_item(iid, |m| {
                            let cx = m.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
                            let cy = m.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
                            m.insert("x".to_string(), json!(cx + dx));
                            m.insert("y".to_string(), json!(cy + dy));
                        }) {
                            state.broadcast_ws(&json!({ "type": "item:put", "item": moved }));
                            moved_items.push(moved);
                        }
                    }
                }
            }
            state.broadcast_ws(&json!({
                "type": "window:moved",
                "window_id": window_id,
                "anchor": anchor,
                "dx": dx,
                "dy": dy,
                "moved_count": moved_items.len(),
            }));
            Some((
                200,
                json!({
                    "ok": true,
                    "window_id": window_id,
                    "anchor": anchor,
                    "dx": dx,
                    "dy": dy,
                    "moved_items": moved_items,
                }),
            ))
        }
        // ---------------------- Safety Routes (wired to libaction_gate.dylib)
        ("POST", "/api/safety/action-preview") | ("POST", "/v1/safety/action-preview") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let action_val = obj.get("action").cloned().unwrap_or_else(|| Value::Object(obj.clone()));
            let policy_eval = state.evaluate_auto_approve(&action_val).ok();
            let item_id = obj
                .get("item_id")
                .or_else(|| obj.get("id"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .map(String::from)
                .unwrap_or_else(|| next_id("preview"));
            let preview = json!({
                "id": item_id,
                "item_id": item_id,
                "kind": "safety.action-preview",
                "title": obj.get("title").and_then(|v| v.as_str()).unwrap_or("Action Preview"),
                "summary": obj.get("summary").and_then(|v| v.as_str()).unwrap_or(""),
                "tool": obj.get("tool").cloned().unwrap_or(Value::Null),
                "action": action_val,
                "policy": policy_eval,
                "status": "pending",
                "made_by": obj.get("made_by").or_else(|| obj.get("actor")).and_then(|v| v.as_str()).unwrap_or("actor:system"),
                "layer_path": obj.get("layer_path").and_then(|v| v.as_str()).unwrap_or("/workspace/default"),
                "created_at": now_iso_utc(),
            });
            {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                store.action_previews.insert(item_id.clone(), preview.clone());
            }
            let stored = state.upsert_board_item(preview.clone());
            state.broadcast_ws(&json!({ "type": "safety:action_preview", "preview": stored }));
            state.broadcast_ws(&json!({ "type": "item:put", "item": stored }));
            Some((200, json!({ "ok": true, "item_id": item_id, "preview": stored, "policy": policy_eval })))
        }
        ("POST", p)
            if (p.starts_with("/api/safety/action-preview/") || p.starts_with("/v1/safety/action-preview/"))
                && p.ends_with("/resolve") =>
        {
            let item_id = p
                .strip_prefix("/api/safety/action-preview/")
                .or_else(|| p.strip_prefix("/v1/safety/action-preview/"))
                .and_then(|s| s.strip_suffix("/resolve"))
                .unwrap_or("");
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let resolution = obj
                .get("resolution")
                .or_else(|| obj.get("decision"))
                .or_else(|| obj.get("choice_id"))
                .and_then(|v| v.as_str())
                .unwrap_or("approved");
            let actor = obj.get("actor").and_then(|v| v.as_str()).unwrap_or("actor:local");
            let updated = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                let entry = store
                    .action_previews
                    .entry(item_id.to_string())
                    .or_insert_with(|| json!({ "id": item_id, "item_id": item_id }));
                if let Some(m) = entry.as_object_mut() {
                    m.insert("status".to_string(), Value::String(resolution.to_string()));
                    m.insert("resolved_by".to_string(), Value::String(actor.to_string()));
                    m.insert("resolved_at".to_string(), Value::String(now_iso_utc()));
                }
                entry.clone()
            };
            let _ = state.mutate_board_item(item_id, |m| {
                m.insert("status".to_string(), Value::String(resolution.to_string()));
                m.insert("resolved_by".to_string(), Value::String(actor.to_string()));
            });
            state.broadcast_ws(&json!({
                "type": "safety:action_preview_resolved",
                "item_id": item_id,
                "resolution": resolution,
                "preview": updated,
            }));
            Some((200, json!({ "ok": true, "item_id": item_id, "resolution": resolution, "preview": updated })))
        }
        ("POST", "/api/safety/refusal") | ("POST", "/v1/safety/refusal") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let id = next_id("refusal");
            let card = json!({
                "id": id,
                "item_id": id,
                "kind": "safety.refusal",
                "title": obj.get("title").and_then(|v| v.as_str()).unwrap_or("Action Refused"),
                "reason": obj.get("reason").and_then(|v| v.as_str()).unwrap_or("Blocked by safety policy"),
                "action": obj.get("action").cloned().unwrap_or(Value::Null),
                "made_by": obj.get("made_by").or_else(|| obj.get("actor")).and_then(|v| v.as_str()).unwrap_or("actor:system"),
                "layer_path": obj.get("layer_path").and_then(|v| v.as_str()).unwrap_or("/workspace/default"),
                "created_at": now_iso_utc(),
            });
            let stored = state.upsert_board_item(card);
            state.broadcast_ws(&json!({ "type": "safety:refusal", "item": stored }));
            state.broadcast_ws(&json!({ "type": "item:put", "item": stored }));
            Some((200, json!({ "ok": true, "item": stored })))
        }
        ("GET", "/api/safety/kill-switch") | ("GET", "/v1/safety/kill-switch") => {
            let ks = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).kill_switch.clone();
            Some((200, json!({ "ok": true, "kill_switch": ks })))
        }
        ("POST", "/api/safety/kill-switch") | ("POST", "/v1/safety/kill-switch") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let ks = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                let cur = store.kill_switch.get("engaged").and_then(|v| v.as_bool()).unwrap_or(false);
                let engaged = obj.get("engaged").and_then(|v| v.as_bool()).unwrap_or(!cur);
                let next = json!({
                    "engaged": engaged,
                    "engaged_by": if engaged {
                        obj.get("actor").or_else(|| obj.get("engaged_by")).cloned().unwrap_or_else(|| json!("actor:person"))
                    } else {
                        Value::Null
                    },
                    "engaged_at": if engaged { Value::String(now_iso_utc()) } else { Value::Null },
                    "reason": obj.get("reason").and_then(|v| v.as_str()).unwrap_or(""),
                    "item_id": obj.get("item_id").cloned().unwrap_or(Value::Null),
                });
                store.kill_switch = next.clone();
                next
            };
            persist_json_file(state, "safety-state.json", &json!({ "kill_switch": ks }));
            state.broadcast_ws(&json!({ "type": "safety:kill-switch", "kill_switch": ks }));
            Some((200, json!({ "ok": true, "kill_switch": ks })))
        }
        ("GET", "/api/safety/spend") | ("GET", "/v1/safety/spend") => {
            let spend = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).spend_ledger.clone();
            Some((200, json!({ "ok": true, "spend": spend })))
        }
        ("POST", "/api/safety/spend") | ("POST", "/v1/safety/spend") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let spend = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                if let Some(budget) = obj.get("budget_usd").and_then(|v| v.as_f64()) {
                    store.spend_ledger["budget_usd"] = json!(budget);
                }
                if let Some(amt) = obj.get("amount_usd").and_then(|v| v.as_f64()) {
                    let actor = obj.get("actor").and_then(|v| v.as_str()).unwrap_or("actor:local").to_string();
                    let layer = obj.get("layer_path").and_then(|v| v.as_str()).unwrap_or("/workspace/default").to_string();
                    let entry = json!({
                        "id": next_id("spend"),
                        "amount_usd": amt,
                        "actor": actor,
                        "layer_path": layer,
                        "label": obj.get("label").and_then(|v| v.as_str()).unwrap_or(""),
                        "at": now_iso_utc(),
                    });
                    if let Some(arr) = store.spend_ledger.get_mut("entries").and_then(|v| v.as_array_mut()) {
                        arr.push(entry);
                    }
                    let prev_total = store.spend_ledger.get("total_usd").and_then(|v| v.as_f64()).unwrap_or(0.0);
                    store.spend_ledger["total_usd"] = json!(((prev_total + amt) * 1_000_000.0).round() / 1_000_000.0);
                    if let Some(by_actor) = store.spend_ledger.get_mut("by_actor").and_then(|v| v.as_object_mut()) {
                        let cur = by_actor.get(&actor).and_then(|v| v.as_f64()).unwrap_or(0.0);
                        by_actor.insert(actor, json!(((cur + amt) * 1_000_000.0).round() / 1_000_000.0));
                    }
                    if let Some(by_layer) = store.spend_ledger.get_mut("by_layer").and_then(|v| v.as_object_mut()) {
                        let cur = by_layer.get(&layer).and_then(|v| v.as_f64()).unwrap_or(0.0);
                        by_layer.insert(layer, json!(((cur + amt) * 1_000_000.0).round() / 1_000_000.0));
                    }
                }
                store.spend_ledger.clone()
            };
            persist_json_file(state, "spend-ledger.json", &spend);
            state.broadcast_ws(&json!({ "type": "safety:spend", "spend": spend }));
            Some((200, json!({ "ok": true, "spend": spend })))
        }
        ("GET", "/api/safety/touched-files") | ("GET", "/v1/safety/touched-files") => {
            let files = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).touched_files.clone();
            Some((200, json!({ "ok": true, "files": files, "count": files.len() })))
        }
        ("POST", "/api/safety/touched-files") | ("POST", "/v1/safety/touched-files") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let entry = json!({
                "path": obj.get("path").and_then(|v| v.as_str()).unwrap_or(""),
                "op": obj.get("op").and_then(|v| v.as_str()).unwrap_or("edit"),
                "actor": obj.get("actor").and_then(|v| v.as_str()).unwrap_or("actor:local"),
                "summary": obj.get("summary").and_then(|v| v.as_str()).unwrap_or(""),
                "at": now_iso_utc(),
            });
            let files = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                store.touched_files.push(entry.clone());
                store.touched_files.clone()
            };
            state.broadcast_ws(&json!({ "type": "safety:touched_files", "entry": entry, "files": files }));
            Some((200, json!({ "ok": true, "entry": entry, "files": files })))
        }
        ("POST", "/api/safety/approval-card") | ("POST", "/v1/safety/approval-card") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            match state.put_decision(&obj) {
                Ok(v) => Some((200, v)),
                Err(e) => Some((e.http_status(), json!({ "ok": false, "error": e.message() }))),
            }
        }
        ("GET", "/api/safety/privacy-mask") | ("GET", "/v1/safety/privacy-mask") => {
            let mask = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).privacy_mask.clone();
            Some((200, json!({ "ok": true, "privacy_mask": mask })))
        }
        ("POST", "/api/safety/privacy-mask") | ("POST", "/v1/safety/privacy-mask") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let mask = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                if let Some(m) = store.privacy_mask.as_object_mut() {
                    for (k, v) in &obj {
                        m.insert(k.clone(), v.clone());
                    }
                }
                store.privacy_mask.clone()
            };
            state.broadcast_ws(&json!({ "type": "safety:privacy_mask", "privacy_mask": mask }));
            Some((200, json!({ "ok": true, "privacy_mask": mask })))
        }
        ("POST", "/api/safety/check-mask") | ("POST", "/v1/safety/check-mask") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let x = obj.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let y = obj.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let w = obj.get("width").and_then(|v| v.as_f64()).unwrap_or(1.0);
            let h = obj.get("height").and_then(|v| v.as_f64()).unwrap_or(1.0);
            let mask = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).privacy_mask.clone();
            let enabled = mask.get("enabled").and_then(|v| v.as_bool()).unwrap_or(false);
            let mut masked = false;
            let mut matched_regions = Vec::new();
            if enabled {
                if let Some(regions) = mask.get("regions").and_then(|v| v.as_array()) {
                    for r in regions {
                        let rx = r.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        let ry = r.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        let rw = r.get("width").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        let rh = r.get("height").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        let overlaps = x < rx + rw && x + w > rx && y < ry + rh && y + h > ry;
                        if overlaps {
                            masked = true;
                            matched_regions.push(r.clone());
                        }
                    }
                }
            }
            Some((200, json!({ "ok": true, "masked": masked, "matched_regions": matched_regions })))
        }
        // ---------------------- Accessibility Routes
        ("GET", "/api/accessibility/single-focus") | ("GET", "/v1/accessibility/single-focus") => {
            let v = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).single_focus.clone();
            Some((200, json!({ "ok": true, "single_focus": v })))
        }
        ("POST", "/api/accessibility/single-focus") | ("POST", "/v1/accessibility/single-focus") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let v = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                if let Some(m) = store.single_focus.as_object_mut() {
                    for (k, val) in &obj {
                        m.insert(k.clone(), val.clone());
                    }
                }
                let snap = store.single_focus.clone();
                persist_a11y(state, &store);
                snap
            };
            state.broadcast_ws(&json!({ "type": "accessibility:single-focus", "single_focus": v }));
            Some((200, json!({ "ok": true, "single_focus": v })))
        }
        ("GET", "/api/accessibility/low-vision") | ("GET", "/v1/accessibility/low-vision") => {
            let v = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).low_vision.clone();
            Some((200, json!({ "ok": true, "low_vision": v })))
        }
        ("POST", "/api/accessibility/low-vision") | ("POST", "/v1/accessibility/low-vision") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let v = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                if let Some(m) = store.low_vision.as_object_mut() {
                    for (k, val) in &obj {
                        m.insert(k.clone(), val.clone());
                    }
                }
                let snap = store.low_vision.clone();
                persist_a11y(state, &store);
                snap
            };
            state.broadcast_ws(&json!({ "type": "accessibility:low-vision", "low_vision": v }));
            Some((200, json!({ "ok": true, "low_vision": v })))
        }
        ("GET", p) if p.starts_with("/api/accessibility/describe/") || p.starts_with("/v1/accessibility/describe/") => {
            let item_id = p
                .strip_prefix("/api/accessibility/describe/")
                .or_else(|| p.strip_prefix("/v1/accessibility/describe/"))
                .unwrap_or("");
            let Some(item) = state.get_placed_item(item_id) else {
                return Some((404, json!({ "ok": false, "error": format!("unknown item: {item_id}") })));
            };
            let kind = item.get("kind").and_then(|v| v.as_str()).unwrap_or("item");
            let title = item.get("title").and_then(|v| v.as_str()).unwrap_or(item_id);
            let made_by = item.get("made_by").and_then(|v| v.as_str()).unwrap_or("someone");
            let text = item
                .get("text")
                .or_else(|| item.get("summary"))
                .or_else(|| item.get("data").and_then(|d| d.get("text")))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let description = if text.is_empty() {
                format!("{kind} titled \"{title}\", placed by {made_by}.")
            } else {
                format!("{kind} titled \"{title}\", placed by {made_by}: {text}")
            };
            {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                store.low_vision["last_description"] = Value::String(description.clone());
            }
            Some((200, json!({ "ok": true, "item_id": item_id, "description": description, "item": item })))
        }
        ("GET", "/api/accessibility/deaf-captions") | ("GET", "/v1/accessibility/deaf-captions") => {
            let v = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).deaf_captions.clone();
            Some((200, json!({ "ok": true, "deaf_captions": v })))
        }
        ("POST", "/api/accessibility/deaf-captions") | ("POST", "/v1/accessibility/deaf-captions") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let v = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                if let Some(m) = store.deaf_captions.as_object_mut() {
                    for (k, val) in &obj {
                        m.insert(k.clone(), val.clone());
                    }
                }
                let snap = store.deaf_captions.clone();
                persist_a11y(state, &store);
                snap
            };
            state.broadcast_ws(&json!({ "type": "accessibility:deaf-captions", "deaf_captions": v }));
            Some((200, json!({ "ok": true, "deaf_captions": v })))
        }
        ("GET", "/api/accessibility/read-aloud") | ("GET", "/v1/accessibility/read-aloud") => {
            let v = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).read_aloud.clone();
            Some((200, json!({ "ok": true, "read_aloud": v })))
        }
        ("POST", "/api/accessibility/read-aloud") | ("POST", "/v1/accessibility/read-aloud") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let v = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                if let Some(m) = store.read_aloud.as_object_mut() {
                    for (k, val) in &obj {
                        m.insert(k.clone(), val.clone());
                    }
                }
                let snap = store.read_aloud.clone();
                persist_a11y(state, &store);
                snap
            };
            state.broadcast_ws(&json!({ "type": "accessibility:read-aloud", "read_aloud": v }));
            Some((200, json!({ "ok": true, "read_aloud": v })))
        }
        ("GET", "/api/accessibility/what-was-i-doing") | ("GET", "/v1/accessibility/what-was-i-doing") => {
            let v = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).layer_memory.clone();
            Some((200, json!({ "ok": true, "memory": v })))
        }
        ("POST", "/api/accessibility/what-was-i-doing") | ("POST", "/v1/accessibility/what-was-i-doing") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let v = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                let lp = obj
                    .get("layer_path")
                    .and_then(|v| v.as_str())
                    .map(String::from)
                    .unwrap_or_else(|| state.active_layer_path());
                store.layer_memory["last_layer_path"] = Value::String(lp.clone());
                let entry = json!({
                    "layer_path": lp,
                    "summary": obj.get("summary").and_then(|v| v.as_str()).unwrap_or(""),
                    "at": now_iso_utc(),
                });
                if let Some(hist) = store.layer_memory.get_mut("history").and_then(|v| v.as_array_mut()) {
                    hist.push(entry);
                    if hist.len() > 50 {
                        hist.remove(0);
                    }
                }
                store.layer_memory.clone()
            };
            persist_json_file(state, "layer-memory.json", &v);
            Some((200, json!({ "ok": true, "memory": v })))
        }
        ("GET", "/api/sessions") | ("GET", "/v1/sessions") => {
            let sessions = state.screen_safety_store().read().unwrap_or_else(|e| e.into_inner()).sessions.clone();
            Some((200, json!({ "ok": true, "sessions": sessions, "count": sessions.len() })))
        }
        ("POST", "/api/sessions") | ("POST", "/v1/sessions") => {
            let obj = match parse_body_obj(body) {
                Ok(o) => o,
                Err(e) => return Some(e),
            };
            let mut session = obj
                .get("session")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or(obj);
            session.entry("id".to_string()).or_insert_with(|| Value::String(next_id("sess")));
            session.entry("saved_at".to_string()).or_insert_with(|| Value::String(now_iso_utc()));
            let session_val = Value::Object(session);
            let sessions = {
                let mut store = state.screen_safety_store().write().unwrap_or_else(|e| e.into_inner());
                store.sessions.put(session_val.clone());
                store.sessions.clone()
            };
            state.broadcast_ws(&json!({ "type": "session:saved", "session": session_val }));
            Some((200, json!({ "ok": true, "session": session_val, "sessions": sessions })))
        }
        _ => None,
    }
}

fn persist_a11y(state: &DaemonState, store: &SafetyA11yStore) {
    let doc = json!({
        "single_focus": store.single_focus,
        "low_vision": store.low_vision,
        "deaf_captions": store.deaf_captions,
        "read_aloud": store.read_aloud,
    });
    persist_json_file(state, "accessibility-state.json", &doc);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen_items_ops::{handle_global_burst, handle_post_marks};
    use crate::state::DaemonConfig;
    use std::path::PathBuf;

    fn test_state() -> (DaemonState, PathBuf) {
        let tmp = std::env::temp_dir().join(format!(
            "xdive-safety-a11y-unit-{}-{}",
            std::process::id(),
            NEXT_SA_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.auto_approve_rules_path = tmp.join("auto-approve-rules.json");
        (DaemonState::new(cfg), tmp)
    }

    fn drain_types(rx: &std::sync::mpsc::Receiver<String>) -> Vec<String> {
        let mut out = Vec::new();
        while let Ok(raw) = rx.try_recv() {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                if let Some(t) = v.get("type").and_then(|s| s.as_str()) {
                    out.push(t.to_string());
                }
            }
        }
        out
    }

    #[test]
    fn ws_broadcast_event_names_match_screen_layer_host_contract() {
        let (state, tmp) = test_state();
        let (sub_id, rx) = state.subscribe_ws();
        let empty_q = HashMap::new();

        // 1. Mark addition -> "mark:operation"
        let (code, _) = handle_post_marks(
            &state,
            br#"{"shape":"circle","center":[100,100],"radius":30,"made_by":"agent:test"}"#,
        );
        assert_eq!(code, 200);
        assert!(drain_types(&rx).contains(&"mark:operation".to_string()));

        // 2. Burst -> "burst:emit"
        let (code, _) = handle_global_burst(&state, r#"{"emoji":"🔥","x":200,"y":200,"count":12}"#.as_bytes());
        assert_eq!(code, 200);
        assert!(drain_types(&rx).contains(&"burst:emit".to_string()));

        // 3. Style & Tool -> "mark:style" & "mark:tool"
        let (code, _) = dispatch_safety_a11y_route(&state, "POST", "/api/styles", &empty_q, br#"{"name":"cyan"}"#).unwrap();
        assert_eq!(code, 200);
        assert!(drain_types(&rx).contains(&"mark:style".to_string()));

        let (code, _) = dispatch_safety_a11y_route(&state, "POST", "/api/tools", &empty_q, br#"{"name":"glow-pen"}"#).unwrap();
        assert_eq!(code, 200);
        assert!(drain_types(&rx).contains(&"mark:tool".to_string()));

        // 4. Safety kill switch -> "safety:kill-switch"
        let (code, _) = dispatch_safety_a11y_route(
            &state,
            "POST",
            "/api/safety/kill-switch",
            &empty_q,
            br#"{"engaged":true,"reason":"test"}"#,
        )
        .unwrap();
        assert_eq!(code, 200);
        assert!(drain_types(&rx).contains(&"safety:kill-switch".to_string()));

        // 5. Accessibility events -> "accessibility:*"
        let (code, _) = dispatch_safety_a11y_route(
            &state,
            "POST",
            "/api/accessibility/single-focus",
            &empty_q,
            br#"{"enabled":true}"#,
        )
        .unwrap();
        assert_eq!(code, 200);
        assert!(drain_types(&rx).contains(&"accessibility:single-focus".to_string()));

        let (code, _) = dispatch_safety_a11y_route(
            &state,
            "POST",
            "/api/accessibility/low-vision",
            &empty_q,
            br#"{"zoom":1.5,"high_contrast":true}"#,
        )
        .unwrap();
        assert_eq!(code, 200);
        assert!(drain_types(&rx).contains(&"accessibility:low-vision".to_string()));

        let (code, _) = dispatch_safety_a11y_route(
            &state,
            "POST",
            "/api/accessibility/deaf-captions",
            &empty_q,
            br#"{"enabled":true}"#,
        )
        .unwrap();
        assert_eq!(code, 200);
        assert!(drain_types(&rx).contains(&"accessibility:deaf-captions".to_string()));

        let (code, _) = dispatch_safety_a11y_route(
            &state,
            "POST",
            "/api/accessibility/read-aloud",
            &empty_q,
            br#"{"playing":true}"#,
        )
        .unwrap();
        assert_eq!(code, 200);
        assert!(drain_types(&rx).contains(&"accessibility:read-aloud".to_string()));

        state.unsubscribe_ws(sub_id);
        let _ = fs::remove_dir_all(&tmp);
    }
}
