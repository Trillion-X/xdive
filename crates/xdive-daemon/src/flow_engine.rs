//! Generic, Open-DATA Screen-Layer Flow Engine (`flow_engine.rs`).
//!
//! Replaces ALL 201 hardcoded vertical `/api/flows/*` Python handlers from `screen_layer_bridge.py`
//! with ONE ~350-LOC DATA-driven primitive.
//!
//! **Zero hardcoded vertical niches or closed enums:**
//! - Reads open `FlowDescriptor` records from:
//!   1. `tools/screens/read-data/screen-flows/registry.json`
//!   2. `tools/screens/read-data/screen-flows/<flow_id>.json`
//!   3. `<data_dir>/screen-flows/registry.json` & `<data_dir>/screen-flows/<flow_id>.json`
//! - Adding a new JSON row in `registry.json` or dropping `<flow_id>.json` immediately works
//!   with ZERO Rust code edits or recompilation.
//! - Calling an unseen `/api/flows/<anything>` synthesizes an open generic A2UI v0.9 flow surface
//!   without ever refusing an unknown flow name.

use crate::state::{now_epoch_ms, now_iso_utc, DaemonState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static NEXT_FLOW_SEQ: AtomicU64 = AtomicU64::new(1);

fn next_flow_item_id(flow_id: &str) -> String {
    let seq = NEXT_FLOW_SEQ.fetch_add(1, Ordering::Relaxed);
    format!(
        "flow:{flow_id}:{:08x}",
        (now_epoch_ms() as u64).wrapping_add(seq) & 0xffff_ffff
    )
}

fn default_item_kind() -> String {
    "a2ui.card".to_string()
}

fn default_layer() -> String {
    "/workspace/default".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FlowDescriptor {
    pub flow_id: String,
    #[serde(default = "default_item_kind")]
    pub item_kind: String,
    #[serde(default = "default_layer")]
    pub default_layer: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub allowed_ops: Vec<String>,
    #[serde(default)]
    pub a2ui_template: Value,
    #[serde(default)]
    pub side_effect_action: Option<String>,
}

#[derive(Debug, Default)]
pub struct FlowEngineStore {
    /// Active per-flow state keyed by `flow_id` (P4 flat index).
    pub flow_states: BTreeMap<String, Value>,
    /// Secondary O(1) index mapping `flow_id` -> ordered list of board `item_id`s.
    pub items_by_flow: HashMap<String, Vec<String>>,
}

impl FlowEngineStore {
    pub fn snapshot(&self) -> Value {
        json!({
            "flow_states": self.flow_states,
            "items_by_flow": self.items_by_flow,
        })
    }
}

fn flow_data_dirs(state: &DaemonState) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    // 1. User/runtime override directory first (allows hot-dropping new JSON flows at runtime!)
    let runtime_dir = state.data_dir_resolved().join("screen-flows");
    dirs.push(runtime_dir);
    if let Ok(env_dir) = std::env::var("XDIVE_SCREEN_FLOWS_DIR") {
        let trimmed = env_dir.trim();
        if !trimmed.is_empty() {
            dirs.insert(0, PathBuf::from(trimmed));
        }
    }
    // 2. Repo / bundled `tools/screens/read-data/screen-flows`
    for root in state.discovery_roots_list() {
        for rel in [
            "tools/screens/read-data/screen-flows",
            "Contents/Resources/brain/tools/screens/read-data/screen-flows",
        ] {
            let p = root.join(rel);
            if p.is_dir() && !dirs.contains(&p) {
                dirs.push(p);
            }
        }
    }
    dirs
}

fn load_registry_file(path: &Path, out: &mut BTreeMap<String, FlowDescriptor>) {
    let Ok(raw) = fs::read_to_string(path) else {
        return;
    };
    let Ok(parsed) = serde_json::from_str::<Value>(&raw) else {
        return;
    };
    if let Some(map) = parsed.get("flows").and_then(|v| v.as_object()) {
        for (k, v) in map {
            let mut val = v.clone();
            if let Some(o) = val.as_object_mut() {
                o.entry("flow_id".to_string())
                    .or_insert_with(|| Value::String(k.clone()));
            }
            if let Ok(desc) = serde_json::from_value::<FlowDescriptor>(val) {
                out.entry(desc.flow_id.clone()).or_insert(desc);
            }
        }
    } else if let Some(arr) = parsed.get("flows").and_then(|v| v.as_array()) {
        for v in arr {
            if let Ok(desc) = serde_json::from_value::<FlowDescriptor>(v.clone()) {
                out.entry(desc.flow_id.clone()).or_insert(desc);
            }
        }
    }
}

/// Load all currently registered open-DATA flow descriptors (re-read live so newly added JSON works instantly).
pub fn load_all_descriptors(state: &DaemonState) -> BTreeMap<String, FlowDescriptor> {
    let mut out = BTreeMap::new();
    for dir in flow_data_dirs(state) {
        if !dir.is_dir() {
            continue;
        }
        let reg = dir.join("registry.json");
        if reg.is_file() {
            load_registry_file(&reg, &mut out);
        }
        if let Ok(entries) = fs::read_dir(&dir) {
            for entry in entries.flatten() {
                let p = entry.path();
                if p.extension().and_then(|e| e.to_str()) == Some("json")
                    && p.file_name().and_then(|n| n.to_str()) != Some("registry.json")
                {
                    if let Ok(raw) = fs::read_to_string(&p) {
                        if let Ok(desc) = serde_json::from_str::<FlowDescriptor>(&raw) {
                            out.entry(desc.flow_id.clone()).or_insert(desc);
                        }
                    }
                }
            }
        }
    }
    out
}

pub fn lookup_descriptor(state: &DaemonState, flow_id: &str) -> Option<FlowDescriptor> {
    for dir in flow_data_dirs(state) {
        if !dir.is_dir() {
            continue;
        }
        let single = dir.join(format!("{flow_id}.json"));
        if single.is_file() {
            if let Ok(raw) = fs::read_to_string(&single) {
                if let Ok(mut val) = serde_json::from_str::<Value>(&raw) {
                    if let Some(o) = val.as_object_mut() {
                        o.entry("flow_id".to_string())
                            .or_insert_with(|| Value::String(flow_id.to_string()));
                    }
                    if let Ok(desc) = serde_json::from_value::<FlowDescriptor>(val) {
                        return Some(desc);
                    }
                }
            }
        }
        let reg = dir.join("registry.json");
        if reg.is_file() {
            let mut map = BTreeMap::new();
            load_registry_file(&reg, &mut map);
            if let Some(desc) = map.remove(flow_id) {
                return Some(desc);
            }
        }
    }
    None
}

fn lookup_nested<'a>(ctx: &'a Value, path: &str) -> Option<&'a Value> {
    let mut cur = ctx;
    for seg in path.split('.') {
        cur = cur.get(seg)?;
    }
    Some(cur)
}

fn value_as_placeholder_str(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        Value::Bool(b) => b.to_string(),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

/// Recursively substitute `{{field}}` placeholders in an A2UI JSON template from `ctx`.
pub fn render_template(tmpl: &Value, ctx: &Value) -> Value {
    match tmpl {
        Value::String(s) => {
            let mut out = s.clone();
            let mut search_from = 0usize;
            while let Some(rel_start) = out[search_from..].find("{{") {
                let start = search_from + rel_start;
                let Some(rel_end) = out[start + 2..].find("}}") else {
                    break;
                };
                let end = start + 2 + rel_end;
                let key = out[start + 2..end].trim();
                let replacement = lookup_nested(ctx, key)
                    .map(value_as_placeholder_str)
                    .unwrap_or_default();
                out.replace_range(start..end + 2, &replacement);
                search_from = start + replacement.len();
            }
            Value::String(out)
        }
        Value::Array(arr) => Value::Array(arr.iter().map(|v| render_template(v, ctx)).collect()),
        Value::Object(map) => {
            let mut next = Map::new();
            for (k, v) in map {
                next.insert(k.clone(), render_template(v, ctx));
            }
            Value::Object(next)
        }
        other => other.clone(),
    }
}

fn collect_flow_items(state: &DaemonState, flow_id: &str) -> Vec<Value> {
    let ids = state
        .flow_engine_store()
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .items_by_flow
        .get(flow_id)
        .cloned()
        .unwrap_or_default();
    let mut out = Vec::with_capacity(ids.len());
    for id in ids {
        if let Some(it) = state.get_placed_item(&id) {
            out.push(it);
        }
    }
    out
}

fn register_flow_item_id(state: &DaemonState, flow_id: &str, item_id: &str) {
    let mut store = state
        .flow_engine_store()
        .write()
        .unwrap_or_else(|e| e.into_inner());
    let list = store.items_by_flow.entry(flow_id.to_string()).or_default();
    if !list.iter().any(|x| x == item_id) {
        list.push(item_id.to_string());
    }
}

fn update_flow_state_record(
    state: &DaemonState,
    flow_id: &str,
    action: &str,
    payload: &Value,
) -> Value {
    let mut store = state
        .flow_engine_store()
        .write()
        .unwrap_or_else(|e| e.into_inner());
    let entry = store
        .flow_states
        .entry(flow_id.to_string())
        .or_insert_with(|| {
            json!({
                "flow_id": flow_id,
                "created_at": now_iso_utc(),
                "updated_at": now_iso_utc(),
                "history": [],
                "data": {},
            })
        });
    if let Some(m) = entry.as_object_mut() {
        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
        m.insert("last_action".to_string(), Value::String(action.to_string()));
        if let Some(data_map) = m.get_mut("data").and_then(|v| v.as_object_mut()) {
            if let Some(obj) = payload.as_object() {
                for (k, v) in obj {
                    data_map.insert(k.clone(), v.clone());
                }
            }
        }
        if let Some(hist) = m.get_mut("history").and_then(|v| v.as_array_mut()) {
            hist.push(json!({
                "action": action,
                "at": now_iso_utc(),
                "payload": payload,
            }));
            if hist.len() > 100 {
                hist.remove(0);
            }
        }
    }
    entry.clone()
}

/// List all registered open-DATA flows and active runtime flows (`GET /api/flows`).
pub fn list_flows_http(state: &DaemonState) -> (u16, Value) {
    let descriptors = load_all_descriptors(state);
    let active_ids: Vec<String> = state
        .flow_engine_store()
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .flow_states
        .keys()
        .cloned()
        .collect();
    (
        200,
        json!({
            "ok": true,
            "registered_count": descriptors.len(),
            "flows": descriptors.values().collect::<Vec<_>>(),
            "active_flows": active_ids,
        }),
    )
}

/// Generic open-DATA HTTP dispatcher for `/api/flows/{flow_id}` and `/api/flows/{flow_id}/{subpath}`.
pub fn dispatch_flow_http(
    state: &DaemonState,
    method: &str,
    flow_id: &str,
    subpath: Option<&str>,
    body: &Value,
) -> (u16, Value) {
    let fid = flow_id.trim();
    if fid.is_empty() {
        return (400, json!({ "ok": false, "error": "flow_id is required" }));
    }

    let descriptor = lookup_descriptor(state, fid);
    let descriptor_matched = descriptor.is_some();
    let effective = descriptor.clone().unwrap_or_else(|| FlowDescriptor {
        flow_id: fid.to_string(),
        item_kind: body
            .get("kind")
            .and_then(|v| v.as_str())
            .unwrap_or("a2ui.card")
            .to_string(),
        default_layer: body
            .get("layer_path")
            .and_then(|v| v.as_str())
            .unwrap_or("/workspace/default")
            .to_string(),
        title: body.get("title").and_then(|v| v.as_str()).map(String::from),
        allowed_ops: vec![
            "create".to_string(),
            "patch".to_string(),
            "reorder".to_string(),
            "apply".to_string(),
            "move".to_string(),
            "pick".to_string(),
        ],
        a2ui_template: json!({
            "version": "v0.9",
            "surfaceId": format!("flow:{fid}:{{{{item_id}}}}"),
            "kind": "{{item_kind}}",
            "title": "{{title}}",
        }),
        side_effect_action: None,
    });

    // GET /api/flows/{flow_id}[/{subpath}]
    if method == "GET" {
        let items = collect_flow_items(state, fid);
        let flow_state = state
            .flow_engine_store()
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .flow_states
            .get(fid)
            .cloned()
            .unwrap_or_else(|| json!({ "flow_id": fid, "data": {}, "history": [] }));
        return (
            200,
            json!({
                "ok": true,
                "flow_id": fid,
                "descriptor_matched": descriptor_matched,
                "descriptor": descriptor,
                "state": flow_state,
                "items": items,
                "count": items.len(),
            }),
        );
    }

    // DELETE /api/flows/{flow_id}
    if method == "DELETE" && subpath.is_none() {
        let ids = {
            let mut store = state
                .flow_engine_store()
                .write()
                .unwrap_or_else(|e| e.into_inner());
            store.flow_states.remove(fid);
            store.items_by_flow.remove(fid).unwrap_or_default()
        };
        for iid in &ids {
            state.remove_board_item(iid);
            state.broadcast_ws(&json!({ "type": "item:remove", "id": iid }));
        }
        state.broadcast_ws(&json!({ "type": "flow:cleared", "flow_id": fid, "removed": ids.len() }));
        return (200, json!({ "ok": true, "flow_id": fid, "removed": ids.len() }));
    }

    // Subpath operations: POST/PATCH /api/flows/{flow_id}/{subpath}
    if let Some(sub) = subpath.filter(|s| !s.trim().is_empty()) {
        return dispatch_flow_subpath(state, fid, sub, body, &effective, descriptor_matched);
    }

    // POST / PATCH /api/flows/{flow_id} — create/upsert primary flow item (+ optional batch items)
    let made_by = body
        .get("made_by")
        .or_else(|| body.get("actor"))
        .and_then(|v| v.as_str())
        .unwrap_or("actor:local")
        .to_string();
    let layer_path = body
        .get("layer_path")
        .and_then(|v| v.as_str())
        .unwrap_or(&effective.default_layer)
        .to_string();
    state.ensure_layer_exists(&layer_path, &made_by, None);

    let item_id = body
        .get("item_id")
        .or_else(|| body.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| next_flow_item_id(fid));
    let title = body
        .get("title")
        .and_then(|v| v.as_str())
        .map(String::from)
        .or_else(|| effective.title.clone())
        .unwrap_or_else(|| fid.to_string());

    let mut ctx = body.as_object().cloned().unwrap_or_default();
    ctx.insert("flow_id".to_string(), Value::String(fid.to_string()));
    ctx.insert("item_id".to_string(), Value::String(item_id.clone()));
    ctx.insert("item_kind".to_string(), Value::String(effective.item_kind.clone()));
    ctx.insert("title".to_string(), Value::String(title.clone()));
    let ctx_val = Value::Object(ctx);

    let a2ui = if effective.a2ui_template.is_null() {
        json!({ "version": "v0.9", "surfaceId": format!("flow:{fid}:{item_id}"), "title": title })
    } else {
        render_template(&effective.a2ui_template, &ctx_val)
    };

    let primary_item = json!({
        "id": item_id,
        "item_id": item_id,
        "kind": effective.item_kind,
        "title": title,
        "layer_path": layer_path,
        "made_by": made_by,
        "x": body.get("x").and_then(|v| v.as_f64()).unwrap_or(120.0),
        "y": body.get("y").and_then(|v| v.as_f64()).unwrap_or(120.0),
        "width": body.get("width").and_then(|v| v.as_f64()).unwrap_or(420.0),
        "height": body.get("height").and_then(|v| v.as_f64()).unwrap_or(280.0),
        "meta": {
            "flow_id": fid,
            "descriptor_matched": descriptor_matched,
        },
        "a2ui": a2ui,
        "data": body,
        "created_at": now_iso_utc(),
        "updated_at": now_iso_utc(),
    });
    let stored_primary = state.upsert_board_item(primary_item);
    register_flow_item_id(state, fid, &item_id);

    // Optional child items array (`items`, `clips`, `cards`, `variants`, `options`, `tasks`)
    let mut created_children = Vec::new();
    for arr_key in ["items", "clips", "cards", "variants", "options", "tasks"] {
        if let Some(arr) = body.get(arr_key).and_then(|v| v.as_array()) {
            for (idx, child) in arr.iter().enumerate() {
                if let Some(cobj) = child.as_object() {
                    let cid = cobj
                        .get("id")
                        .or_else(|| cobj.get("item_id"))
                        .and_then(|v| v.as_str())
                        .map(String::from)
                        .unwrap_or_else(|| format!("{item_id}:{idx}"));
                    let mut citem = cobj.clone();
                    citem.insert("id".to_string(), Value::String(cid.clone()));
                    citem.insert("item_id".to_string(), Value::String(cid.clone()));
                    citem
                        .entry("kind".to_string())
                        .or_insert_with(|| Value::String(effective.item_kind.clone()));
                    citem.insert("layer_path".to_string(), Value::String(layer_path.clone()));
                    citem
                        .entry("made_by".to_string())
                        .or_insert_with(|| Value::String(made_by.clone()));
                    citem.insert("order_index".to_string(), json!(idx));
                    citem.insert(
                        "meta".to_string(),
                        json!({ "flow_id": fid, "parent_item_id": item_id }),
                    );
                    let stored_c = state.upsert_board_item(Value::Object(citem));
                    register_flow_item_id(state, fid, &cid);
                    created_children.push(stored_c);
                }
            }
            break;
        }
    }

    let flow_state = update_flow_state_record(state, fid, "create", body);
    let flow_items = collect_flow_items(state, fid);

    state.broadcast_ws(&json!({ "type": "item:put", "item": stored_primary }));
    for c in &created_children {
        state.broadcast_ws(&json!({ "type": "item:put", "item": c }));
    }
    state.broadcast_ws(&json!({
        "type": "flow:updated",
        "flow_id": fid,
        "item": stored_primary,
        "items": flow_items,
    }));

    (
        200,
        json!({
            "ok": true,
            "flow_id": fid,
            "descriptor_matched": descriptor_matched,
            "item": stored_primary,
            "items": flow_items,
            "state": flow_state,
        }),
    )
}

fn dispatch_flow_subpath(
    state: &DaemonState,
    flow_id: &str,
    subpath: &str,
    body: &Value,
    effective: &FlowDescriptor,
    descriptor_matched: bool,
) -> (u16, Value) {
    let segments: Vec<&str> = subpath.split('/').filter(|s| !s.is_empty()).collect();
    if segments.is_empty() {
        return (400, json!({ "ok": false, "error": "empty flow subpath" }));
    }

    // 1-segment verb actions (`reorder`, `move`, `pick`, `voice-pick`, `reschedule`, `clear`, etc.)
    if segments.len() == 1 {
        let verb = segments[0];
        match verb {
            "reorder" => {
                let order: Vec<String> = body
                    .get("order")
                    .or_else(|| body.get("item_ids"))
                    .or_else(|| body.get("clip_ids"))
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                    .unwrap_or_default();
                let from_idx = body.get("from_idx").or_else(|| body.get("from_index")).and_then(|v| v.as_u64()).map(|n| n as usize);
                let to_idx = body.get("to_idx").or_else(|| body.get("to_index")).and_then(|v| v.as_u64()).map(|n| n as usize);

                let new_order = {
                    let mut store = state
                        .flow_engine_store()
                        .write()
                        .unwrap_or_else(|e| e.into_inner());
                    let list = store.items_by_flow.entry(flow_id.to_string()).or_default();
                    if !order.is_empty() {
                        *list = order.clone();
                    } else if let (Some(f), Some(t)) = (from_idx, to_idx) {
                        if f < list.len() && t < list.len() {
                            let moved = list.remove(f);
                            list.insert(t, moved);
                        }
                    }
                    list.clone()
                };
                for (idx, iid) in new_order.iter().enumerate() {
                    let _ = state.mutate_board_item(iid, |m| {
                        m.insert("order_index".to_string(), json!(idx));
                        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                    });
                }
                let flow_state = update_flow_state_record(state, flow_id, "reorder", body);
                let items = collect_flow_items(state, flow_id);
                state.broadcast_ws(&json!({
                    "type": "flow:reordered",
                    "flow_id": flow_id,
                    "order": new_order,
                    "items": items,
                }));
                return (
                    200,
                    json!({
                        "ok": true,
                        "flow_id": flow_id,
                        "action": "reorder",
                        "order": new_order,
                        "items": items,
                        "state": flow_state,
                    }),
                );
            }
            "pick" | "voice-pick" | "select" => {
                let chosen_id = body
                    .get("item_id")
                    .or_else(|| body.get("id"))
                    .or_else(|| body.get("option_id"))
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let chosen_idx = body.get("index").and_then(|v| v.as_u64()).map(|n| n as usize);
                let ids = state
                    .flow_engine_store()
                    .read()
                    .unwrap_or_else(|e| e.into_inner())
                    .items_by_flow
                    .get(flow_id)
                    .cloned()
                    .unwrap_or_default();
                let mut selected_item = Value::Null;
                for (idx, iid) in ids.iter().enumerate() {
                    let is_match = chosen_id.as_deref() == Some(iid.as_str())
                        || chosen_idx == Some(idx);
                    if let Some(updated) = state.mutate_board_item(iid, |m| {
                        m.insert("selected".to_string(), Value::Bool(is_match));
                        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                    }) {
                        if is_match {
                            selected_item = updated;
                        }
                    }
                }
                let flow_state = update_flow_state_record(state, flow_id, verb, body);
                state.broadcast_ws(&json!({
                    "type": "flow:picked",
                    "flow_id": flow_id,
                    "selected": selected_item,
                }));
                return (
                    200,
                    json!({
                        "ok": true,
                        "flow_id": flow_id,
                        "action": verb,
                        "selected": selected_item,
                        "state": flow_state,
                    }),
                );
            }
            "move" | "reschedule" => {
                let target_id = body
                    .get("item_id")
                    .or_else(|| body.get("id"))
                    .or_else(|| body.get("task_id"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let updated = if !target_id.is_empty() {
                    state.mutate_board_item(target_id, |m| {
                        if let Some(obj) = body.as_object() {
                            for (k, v) in obj {
                                if k != "id" && k != "item_id" {
                                    m.insert(k.clone(), v.clone());
                                }
                            }
                        }
                        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                    })
                } else {
                    None
                };
                if let Some(ref it) = updated {
                    state.broadcast_ws(&json!({ "type": "item:put", "item": it }));
                }
                let flow_state = update_flow_state_record(state, flow_id, verb, body);
                return (
                    200,
                    json!({
                        "ok": true,
                        "flow_id": flow_id,
                        "action": verb,
                        "item": updated,
                        "state": flow_state,
                    }),
                );
            }
            "clear" | "reset" => {
                let ids = {
                    let mut store = state
                        .flow_engine_store()
                        .write()
                        .unwrap_or_else(|e| e.into_inner());
                    store.flow_states.remove(flow_id);
                    store.items_by_flow.remove(flow_id).unwrap_or_default()
                };
                for iid in &ids {
                    state.remove_board_item(iid);
                    state.broadcast_ws(&json!({ "type": "item:remove", "id": iid }));
                }
                return (200, json!({ "ok": true, "flow_id": flow_id, "action": verb, "removed": ids.len() }));
            }
            other => {
                // Could be a target item PATCH/POST (`/api/flows/thumbnail-variants/{item_id}`) OR a named sub-flow verb (`circle`, `reconcile`, etc.)
                if let Some(updated) = state.mutate_board_item(other, |m| {
                    if let Some(obj) = body.as_object() {
                        for (k, v) in obj {
                            if k != "id" && k != "item_id" {
                                m.insert(k.clone(), v.clone());
                            }
                        }
                    }
                    m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
                }) {
                    let flow_state = update_flow_state_record(state, flow_id, "patch", body);
                    state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
                    return (
                        200,
                        json!({
                            "ok": true,
                            "flow_id": flow_id,
                            "item_id": other,
                            "item": updated,
                            "state": flow_state,
                        }),
                    );
                }
                // Otherwise record as an open sub-action on the flow (and materialize an item if payload carries title/items)
                let item_id = next_flow_item_id(&format!("{flow_id}-{other}"));
                let item = state.upsert_board_item(json!({
                    "id": item_id,
                    "item_id": item_id,
                    "kind": effective.item_kind,
                    "title": body.get("title").and_then(|v| v.as_str()).unwrap_or(other),
                    "layer_path": body.get("layer_path").and_then(|v| v.as_str()).unwrap_or(&effective.default_layer),
                    "made_by": body.get("made_by").or_else(|| body.get("actor")).and_then(|v| v.as_str()).unwrap_or("actor:local"),
                    "meta": { "flow_id": flow_id, "sub_action": other, "descriptor_matched": descriptor_matched },
                    "data": body,
                    "created_at": now_iso_utc(),
                    "updated_at": now_iso_utc(),
                }));
                register_flow_item_id(state, flow_id, &item_id);
                let flow_state = update_flow_state_record(state, flow_id, other, body);
                state.broadcast_ws(&json!({ "type": "item:put", "item": item }));
                state.broadcast_ws(&json!({ "type": "flow:action", "flow_id": flow_id, "action": other, "item": item }));
                return (
                    200,
                    json!({
                        "ok": true,
                        "flow_id": flow_id,
                        "action": other,
                        "item": item,
                        "state": flow_state,
                    }),
                );
            }
        }
    }

    // Multi-segment subpath: `{target_id}/{action}` (e.g. `cut-review/{fix_id}/apply`, `leads/{id}/message`)
    let action = *segments.last().unwrap_or(&"apply");
    let target_id = segments[..segments.len() - 1].join("/");
    let updated = if let Some(it) = state.mutate_board_item(&target_id, |m| {
        if let Some(obj) = body.as_object() {
            for (k, v) in obj {
                if k != "id" && k != "item_id" {
                    m.insert(k.clone(), v.clone());
                }
            }
        }
        m.insert("last_action".to_string(), Value::String(action.to_string()));
        if action == "apply" {
            m.insert("applied".to_string(), Value::Bool(true));
            m.insert("status".to_string(), Value::String("applied".to_string()));
        }
        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
    }) {
        it
    } else {
        let mut new_item = json!({
            "id": target_id,
            "item_id": target_id,
            "kind": effective.item_kind,
            "title": body.get("title").and_then(|v| v.as_str()).unwrap_or(&target_id),
            "layer_path": body.get("layer_path").and_then(|v| v.as_str()).unwrap_or(&effective.default_layer),
            "made_by": body.get("made_by").or_else(|| body.get("actor")).and_then(|v| v.as_str()).unwrap_or("actor:local"),
            "meta": { "flow_id": flow_id, "action": action },
            "last_action": action,
            "applied": action == "apply",
            "status": if action == "apply" { "applied" } else { action },
            "data": body,
            "created_at": now_iso_utc(),
            "updated_at": now_iso_utc(),
        });
        if let (Some(m), Some(obj)) = (new_item.as_object_mut(), body.as_object()) {
            for (k, v) in obj {
                m.entry(k.clone()).or_insert_with(|| v.clone());
            }
        }
        let stored = state.upsert_board_item(new_item);
        register_flow_item_id(state, flow_id, &target_id);
        stored
    };

    let flow_state = update_flow_state_record(
        state,
        flow_id,
        &format!("{target_id}/{action}"),
        body,
    );
    state.broadcast_ws(&json!({ "type": "item:put", "item": updated }));
    state.broadcast_ws(&json!({
        "type": "flow:action",
        "flow_id": flow_id,
        "target_id": target_id,
        "action": action,
        "item": updated,
    }));

    (
        200,
        json!({
            "ok": true,
            "flow_id": flow_id,
            "target_id": target_id,
            "action": action,
            "applied": action == "apply",
            "item": updated,
            "state": flow_state,
        }),
    )
}
