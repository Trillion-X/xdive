//! Native Drafts, RFC 6902 Screen Patches, Append-Only Version Trees, and Actor Undo/Redo.
//!
//! Replaces 10 routes from `screen_layer_bridge.py`:
//! - `POST /api/screens/patch`
//! - `POST /api/screens/revert`
//! - `POST /api/drafts/{id}/partial`
//! - `POST /api/drafts/{id}/commit`
//! - `POST /api/drafts/{id}/interrupt`
//! - `POST /api/drafts/{id}/revise`
//! - `GET  /api/drafts/{id}`
//! - `POST /api/undo-by-actor`
//! - `POST /api/redo-by-actor`
//! - `POST /api/jobs/{id}/finish`

use crate::state::{now_unix_ms, now_iso_utc, ServiceState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};

static NEXT_VER_SEQ: AtomicU64 = AtomicU64::new(1);

fn next_ver_id(prefix: &str) -> String {
    let seq = NEXT_VER_SEQ.fetch_add(1, Ordering::Relaxed);
    format!(
        "{prefix}:{:08x}",
        (now_unix_ms() as u64).wrapping_add(seq) & 0xffff_ffff
    )
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecipeVersionNode {
    pub version_id: String,
    pub parent_id: Option<String>,
    pub actor: String,
    pub note: String,
    pub ops: Vec<Value>,
    pub snapshot: Value,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecipeVersionTree {
    pub item_id: String,
    #[serde(rename = "headId")]
    pub head_id: String,
    pub versions: Vec<RecipeVersionNode>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DraftLine {
    pub segment_id: String,
    pub text: String,
    pub actor: String,
    pub committed: bool,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpokenDraftState {
    pub draft_id: String,
    pub actor: String,
    pub layer_path: String,
    /// "streaming" | "committed" | "interrupted"
    pub status: String,
    pub lines: Vec<DraftLine>,
    pub item_id: Option<String>,
    pub position: Option<(f64, f64)>,
    pub updated_at: String,
}

#[derive(Debug, Default)]
pub struct DraftsPatchesStore {
    pub(crate) intentions: BTreeMap<String, crate::activity_field::ActiveIntention>,
    pub recipe_trees: BTreeMap<String, RecipeVersionTree>,
    pub drafts: BTreeMap<String, SpokenDraftState>,
    pub finished_jobs: BTreeMap<String, Value>,
}

// ------------------------------------------------------------------ RFC 6901 / RFC 6902 Engine

fn decode_pointer_segment(seg: &str) -> String {
    seg.replace("~1", "/").replace("~0", "~")
}

fn split_pointer(ptr: &str) -> Result<Vec<String>, String> {
    if ptr.is_empty() {
        return Ok(Vec::new());
    }
    if !ptr.starts_with('/') {
        return Err(format!("JSON pointer must start with '/': {ptr}"));
    }
    Ok(ptr[1..].split('/').map(decode_pointer_segment).collect())
}

fn pointer_get<'a>(doc: &'a Value, path: &[String]) -> Option<&'a Value> {
    let mut cur = doc;
    for seg in path {
        match cur {
            Value::Object(map) => cur = map.get(seg)?,
            Value::Array(arr) => {
                let idx = seg.parse::<usize>().ok()?;
                cur = arr.get(idx)?;
            }
            _ => return None,
        }
    }
    Some(cur)
}

fn pointer_add(doc: &mut Value, path: &[String], val: Value) -> Result<(), String> {
    if path.is_empty() {
        *doc = val;
        return Ok(());
    }
    let (parent_path, last) = (&path[..path.len() - 1], &path[path.len() - 1]);
    let mut cur = doc;
    for seg in parent_path {
        match cur {
            Value::Object(map) => {
                cur = map
                    .entry(seg.clone())
                    .or_insert_with(|| Value::Object(Map::new()));
            }
            Value::Array(arr) => {
                let idx = seg
                    .parse::<usize>()
                    .map_err(|_| format!("invalid array index: {seg}"))?;
                cur = arr
                    .get_mut(idx)
                    .ok_or_else(|| format!("array index out of bounds: {idx}"))?;
            }
            _ => return Err(format!("cannot traverse non-container at '{seg}'")),
        }
    }
    match cur {
        Value::Object(map) => {
            map.insert(last.clone(), val);
            Ok(())
        }
        Value::Array(arr) => {
            if last == "-" {
                arr.push(val);
                Ok(())
            } else {
                let idx = last
                    .parse::<usize>()
                    .map_err(|_| format!("invalid array index: {last}"))?;
                if idx > arr.len() {
                    return Err(format!("array insert index out of bounds: {idx}"));
                }
                arr.insert(idx, val);
                Ok(())
            }
        }
        _ => Err(format!("cannot add to non-container at '{last}'")),
    }
}

fn pointer_remove(doc: &mut Value, path: &[String]) -> Result<Value, String> {
    if path.is_empty() {
        return Err("cannot remove document root".to_string());
    }
    let (parent_path, last) = (&path[..path.len() - 1], &path[path.len() - 1]);
    let mut cur = doc;
    for seg in parent_path {
        match cur {
            Value::Object(map) => {
                cur = map
                    .get_mut(seg)
                    .ok_or_else(|| format!("missing path segment: {seg}"))?;
            }
            Value::Array(arr) => {
                let idx = seg
                    .parse::<usize>()
                    .map_err(|_| format!("invalid array index: {seg}"))?;
                cur = arr
                    .get_mut(idx)
                    .ok_or_else(|| format!("array index out of bounds: {idx}"))?;
            }
            _ => return Err(format!("cannot traverse non-container at '{seg}'")),
        }
    }
    match cur {
        Value::Object(map) => map
            .remove(last)
            .ok_or_else(|| format!("missing key to remove: {last}")),
        Value::Array(arr) => {
            let idx = last
                .parse::<usize>()
                .map_err(|_| format!("invalid array index: {last}"))?;
            if idx >= arr.len() {
                return Err(format!("array index out of bounds: {idx}"));
            }
            Ok(arr.remove(idx))
        }
        _ => Err(format!("cannot remove from non-container at '{last}'")),
    }
}

fn pointer_replace(doc: &mut Value, path: &[String], val: Value) -> Result<(), String> {
    if path.is_empty() {
        *doc = val;
        return Ok(());
    }
    let (parent_path, last) = (&path[..path.len() - 1], &path[path.len() - 1]);
    let mut cur = doc;
    for seg in parent_path {
        match cur {
            Value::Object(map) => {
                cur = map
                    .get_mut(seg)
                    .ok_or_else(|| format!("missing path segment: {seg}"))?;
            }
            Value::Array(arr) => {
                let idx = seg
                    .parse::<usize>()
                    .map_err(|_| format!("invalid array index: {seg}"))?;
                cur = arr
                    .get_mut(idx)
                    .ok_or_else(|| format!("array index out of bounds: {idx}"))?;
            }
            _ => return Err(format!("cannot traverse non-container at '{seg}'")),
        }
    }
    match cur {
        Value::Object(map) => {
            if !map.contains_key(last) {
                return Err(format!("missing key to replace: {last}"));
            }
            map.insert(last.clone(), val);
            Ok(())
        }
        Value::Array(arr) => {
            let idx = last
                .parse::<usize>()
                .map_err(|_| format!("invalid array index: {last}"))?;
            if idx >= arr.len() {
                return Err(format!("array index out of bounds: {idx}"));
            }
            arr[idx] = val;
            Ok(())
        }
        _ => Err(format!("cannot replace in non-container at '{last}'")),
    }
}

/// Apply an RFC 6902 patch array atomically to a cloned JSON document.
pub fn apply_rfc6902_patch(doc: &Value, ops: &[Value]) -> Result<Value, String> {
    let mut working = doc.clone();
    for (idx, raw_op) in ops.iter().enumerate() {
        let Some(obj) = raw_op.as_object() else {
            return Err(format!("patch op[{idx}] must be an object"));
        };
        let op = obj
            .get("op")
            .and_then(|v| v.as_str())
            .ok_or_else(|| format!("patch op[{idx}] missing 'op'"))?;
        let path_str = obj
            .get("path")
            .and_then(|v| v.as_str())
            .ok_or_else(|| format!("patch op[{idx}] missing 'path'"))?;
        let path = split_pointer(path_str)?;
        match op {
            "add" => {
                let val = obj
                    .get("value")
                    .cloned()
                    .ok_or_else(|| format!("patch op[{idx}] 'add' missing 'value'"))?;
                pointer_add(&mut working, &path, val)?;
            }
            "remove" => {
                pointer_remove(&mut working, &path)?;
            }
            "replace" => {
                let val = obj
                    .get("value")
                    .cloned()
                    .ok_or_else(|| format!("patch op[{idx}] 'replace' missing 'value'"))?;
                pointer_replace(&mut working, &path, val)?;
            }
            "move" => {
                let from_str = obj
                    .get("from")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| format!("patch op[{idx}] 'move' missing 'from'"))?;
                let from_path = split_pointer(from_str)?;
                let val = pointer_remove(&mut working, &from_path)?;
                pointer_add(&mut working, &path, val)?;
            }
            "copy" => {
                let from_str = obj
                    .get("from")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| format!("patch op[{idx}] 'copy' missing 'from'"))?;
                let from_path = split_pointer(from_str)?;
                let val = pointer_get(&working, &from_path)
                    .cloned()
                    .ok_or_else(|| format!("patch op[{idx}] 'copy' source missing: {from_str}"))?;
                pointer_add(&mut working, &path, val)?;
            }
            "test" => {
                let expected = obj
                    .get("value")
                    .ok_or_else(|| format!("patch op[{idx}] 'test' missing 'value'"))?;
                let actual = pointer_get(&working, &path)
                    .ok_or_else(|| format!("patch op[{idx}] 'test' path missing: {path_str}"))?;
                if actual != expected {
                    return Err(format!("patch op[{idx}] 'test' failed at {path_str}"));
                }
            }
            other => return Err(format!("unsupported RFC 6902 op: {other}")),
        }
    }
    Ok(working)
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

// ------------------------------------------------------------------ HTTP Handlers

pub fn handle_screens_patch(state: &ServiceState, body: &[u8]) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let item_id = obj
        .get("item_id")
        .or_else(|| obj.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("");
    if item_id.is_empty() {
        return (400, json!({ "ok": false, "error": "item_id is required" }));
    }
    let ops = obj
        .get("ops")
        .or_else(|| obj.get("patch"))
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    if ops.is_empty() {
        return (400, json!({ "ok": false, "error": "ops array must be non-empty" }));
    }
    let actor = obj
        .get("actor")
        .or_else(|| obj.get("made_by"))
        .and_then(|v| v.as_str())
        .unwrap_or("actor:local")
        .to_string();
    let note = obj
        .get("note")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let parent_req = obj
        .get("parent_version_id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);

    let existing_item = state.get_placed_item(item_id);
    let (tree_snap, new_version, patched_doc) = {
        let mut store = state
            .screen_drafts_store()
            .write()
            .unwrap_or_else(|e| e.into_inner());
        let tree = store
            .recipe_trees
            .entry(item_id.to_string())
            .or_insert_with(|| {
                let base_doc = existing_item
                    .as_ref()
                    .and_then(|it| it.get("recipe").or_else(|| it.get("data")).cloned())
                    .or_else(|| obj.get("base").cloned())
                    .unwrap_or_else(|| json!({}));
                let root_id = next_ver_id("ver");
                RecipeVersionTree {
                    item_id: item_id.to_string(),
                    head_id: root_id.clone(),
                    versions: vec![RecipeVersionNode {
                        version_id: root_id,
                        parent_id: None,
                        actor: actor.clone(),
                        note: "initial".to_string(),
                        ops: Vec::new(),
                        snapshot: base_doc,
                        created_at: now_iso_utc(),
                    }],
                }
            });

        if let Some(ref want_parent) = parent_req {
            if want_parent != &tree.head_id {
                return (
                    409,
                    json!({
                        "ok": false,
                        "error": format!("fast-forward conflict: head is '{}', got parent '{}'", tree.head_id, want_parent),
                        "headId": tree.head_id,
                    }),
                );
            }
        }

        let head_doc = tree
            .versions
            .iter()
            .find(|v| v.version_id == tree.head_id)
            .map(|v| v.snapshot.clone())
            .unwrap_or_else(|| json!({}));

        let next_doc = match apply_rfc6902_patch(&head_doc, &ops) {
            Ok(d) => d,
            Err(e) => return (400, json!({ "ok": false, "error": e })),
        };
        let ver_id = next_ver_id("ver");
        let node = RecipeVersionNode {
            version_id: ver_id.clone(),
            parent_id: Some(tree.head_id.clone()),
            actor: actor.clone(),
            note,
            ops,
            snapshot: next_doc.clone(),
            created_at: now_iso_utc(),
        };
        tree.head_id = ver_id;
        tree.versions.push(node.clone());
        (tree.clone(), node, next_doc)
    };

    // Update or create the placed board item so `/api/state` reflects patched state immediately
    let updated_item = if let Some(it) = state.mutate_board_item(item_id, |m| {
        m.insert("recipe".to_string(), patched_doc.clone());
        m.insert("data".to_string(), patched_doc.clone());
        m.insert(
            "version_tree".to_string(),
            serde_json::to_value(&tree_snap).unwrap_or(Value::Null),
        );
        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
    }) {
        it
    } else {
        state.upsert_board_item(json!({
            "id": item_id,
            "item_id": item_id,
            "kind": "a2ui.card",
            "title": item_id,
            "layer_path": state.active_layer_path(),
            "made_by": actor,
            "recipe": patched_doc,
            "data": patched_doc,
            "version_tree": tree_snap,
            "created_at": now_iso_utc(),
            "updated_at": now_iso_utc(),
        }))
    };

    state.broadcast_ws(&json!({
        "type": "screen:patched",
        "item_id": item_id,
        "version": new_version,
        "tree": tree_snap,
        "item": updated_item,
    }));
    state.broadcast_ws(&json!({ "type": "item:put", "item": updated_item }));

    (
        200,
        json!({
            "ok": true,
            "item_id": item_id,
            "headId": tree_snap.head_id,
            "version": new_version,
            "tree": tree_snap,
            "snapshot": patched_doc,
            "item": updated_item,
        }),
    )
}

pub fn handle_screens_revert(state: &ServiceState, body: &[u8]) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let item_id = obj
        .get("item_id")
        .or_else(|| obj.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("");
    let target_ver = obj
        .get("target_version_id")
        .or_else(|| obj.get("version_id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("");
    if item_id.is_empty() || target_ver.is_empty() {
        return (
            400,
            json!({ "ok": false, "error": "item_id and target_version_id are required" }),
        );
    }
    let actor = obj
        .get("actor")
        .or_else(|| obj.get("made_by"))
        .and_then(|v| v.as_str())
        .unwrap_or("actor:local")
        .to_string();
    let note = obj
        .get("note")
        .and_then(|v| v.as_str())
        .map(String::from)
        .unwrap_or_else(|| format!("revert to {target_ver}"));

    let (tree_snap, revert_node, restored_doc) = {
        let mut store = state
            .screen_drafts_store()
            .write()
            .unwrap_or_else(|e| e.into_inner());
        let Some(tree) = store.recipe_trees.get_mut(item_id) else {
            return (
                404,
                json!({ "ok": false, "error": format!("no version tree for item: {item_id}") }),
            );
        };
        let Some(target_snapshot) = tree
            .versions
            .iter()
            .find(|v| v.version_id == target_ver)
            .map(|v| v.snapshot.clone())
        else {
            return (
                404,
                json!({ "ok": false, "error": format!("unknown target_version_id: {target_ver}") }),
            );
        };
        let ver_id = next_ver_id("ver");
        let node = RecipeVersionNode {
            version_id: ver_id.clone(),
            parent_id: Some(tree.head_id.clone()),
            actor: actor.clone(),
            note,
            ops: vec![json!({ "op": "replace", "path": "", "value": target_snapshot })],
            snapshot: target_snapshot.clone(),
            created_at: now_iso_utc(),
        };
        tree.head_id = ver_id;
        tree.versions.push(node.clone());
        (tree.clone(), node, target_snapshot)
    };

    let updated_item = state.mutate_board_item(item_id, |m| {
        m.insert("recipe".to_string(), restored_doc.clone());
        m.insert("data".to_string(), restored_doc.clone());
        m.insert(
            "version_tree".to_string(),
            serde_json::to_value(&tree_snap).unwrap_or(Value::Null),
        );
        m.insert("updated_at".to_string(), Value::String(now_iso_utc()));
    });

    state.broadcast_ws(&json!({
        "type": "screen:reverted",
        "item_id": item_id,
        "version": revert_node,
        "tree": tree_snap,
        "item": updated_item,
    }));
    if let Some(ref it) = updated_item {
        state.broadcast_ws(&json!({ "type": "item:put", "item": it }));
    }

    (
        200,
        json!({
            "ok": true,
            "item_id": item_id,
            "headId": tree_snap.head_id,
            "version": revert_node,
            "tree": tree_snap,
            "snapshot": restored_doc,
            "item": updated_item,
        }),
    )
}

pub fn dispatch_drafts_route(
    state: &ServiceState,
    method: &str,
    subpath: &str,
    body: &[u8],
) -> Option<(u16, Value)> {
    // GET /api/drafts/{draft_id}
    if method == "GET" && !subpath.contains('/') {
        let store = state
            .screen_drafts_store()
            .read()
            .unwrap_or_else(|e| e.into_inner());
        let Some(draft) = store.drafts.get(subpath) else {
            return Some((
                404,
                json!({ "ok": false, "error": format!("unknown draft: {subpath}") }),
            ));
        };
        return Some((200, json!({ "ok": true, "draft": draft })));
    }

    if method != "POST" {
        return None;
    }

    let (draft_id, action) = subpath.rsplit_once('/')?;
    if draft_id.is_empty() {
        return None;
    }
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return Some(e),
    };
    let actor = obj
        .get("actor")
        .or_else(|| obj.get("made_by"))
        .and_then(|v| v.as_str())
        .unwrap_or("actor:person")
        .to_string();
    let layer_path = obj
        .get("layer_path")
        .and_then(|v| v.as_str())
        .unwrap_or("/workspace/draft")
        .to_string();

    match action {
        "partial" => {
            let text = obj
                .get("transcript")
                .or_else(|| obj.get("text"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let seg_id = obj
                .get("segment_id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .map(String::from)
                .unwrap_or_else(|| "seg:0".to_string());
            let position = obj.get("position").and_then(|v| v.as_array()).and_then(|a| {
                if a.len() >= 2 {
                    Some((a[0].as_f64()?, a[1].as_f64()?))
                } else {
                    None
                }
            });
            state.ensure_layer_exists(&layer_path, &actor, Some("Draft"));
            let draft_snap = {
                let mut store = state
                    .screen_drafts_store()
                    .write()
                    .unwrap_or_else(|e| e.into_inner());
                let entry = store
                    .drafts
                    .entry(draft_id.to_string())
                    .or_insert_with(|| SpokenDraftState {
                        draft_id: draft_id.to_string(),
                        actor: actor.clone(),
                        layer_path: layer_path.clone(),
                        status: "streaming".to_string(),
                        lines: Vec::new(),
                        item_id: None,
                        position,
                        updated_at: now_iso_utc(),
                    });
                entry.status = "streaming".to_string();
                entry.updated_at = now_iso_utc();
                if let Some(existing) = entry.lines.iter_mut().find(|l| l.segment_id == seg_id) {
                    existing.text = text.clone();
                    existing.updated_at = now_iso_utc();
                } else {
                    entry.lines.push(DraftLine {
                        segment_id: seg_id.clone(),
                        text: text.clone(),
                        actor: actor.clone(),
                        committed: false,
                        updated_at: now_iso_utc(),
                    });
                }
                entry.clone()
            };
            let ev = json!({
                "type": "draft:partial",
                "draft_id": draft_id,
                "segment_id": seg_id,
                "text": text,
                "draft": draft_snap,
            });
            state.broadcast_ws(&ev);
            Some((200, json!({ "ok": true, "event": ev, "draft": draft_snap })))
        }
        "commit" => {
            let final_text = obj
                .get("transcript")
                .or_else(|| obj.get("text"))
                .and_then(|v| v.as_str())
                .map(String::from);
            let (draft_snap, combined_text, lp, act) = {
                let mut store = state
                    .screen_drafts_store()
                    .write()
                    .unwrap_or_else(|e| e.into_inner());
                let entry = store
                    .drafts
                    .entry(draft_id.to_string())
                    .or_insert_with(|| SpokenDraftState {
                        draft_id: draft_id.to_string(),
                        actor: actor.clone(),
                        layer_path: layer_path.clone(),
                        status: "streaming".to_string(),
                        lines: Vec::new(),
                        item_id: None,
                        position: None,
                        updated_at: now_iso_utc(),
                    });
                if let Some(t) = final_text {
                    if !t.trim().is_empty() {
                        entry.lines.push(DraftLine {
                            segment_id: next_ver_id("seg"),
                            text: t,
                            actor: actor.clone(),
                            committed: true,
                            updated_at: now_iso_utc(),
                        });
                    }
                }
                for line in &mut entry.lines {
                    line.committed = true;
                }
                entry.status = "committed".to_string();
                entry.updated_at = now_iso_utc();
                let item_id = entry
                    .item_id
                    .clone()
                    .unwrap_or_else(|| format!("draft:{draft_id}"));
                entry.item_id = Some(item_id);
                let combined: String = entry
                    .lines
                    .iter()
                    .map(|l| l.text.as_str())
                    .collect::<Vec<_>>()
                    .join("\n");
                (
                    entry.clone(),
                    combined,
                    entry.layer_path.clone(),
                    entry.actor.clone(),
                )
            };
            let item_id = draft_snap
                .item_id
                .clone()
                .unwrap_or_else(|| format!("draft:{draft_id}"));
            let item = state.upsert_board_item(json!({
                "id": item_id,
                "item_id": item_id,
                "kind": "draft",
                "title": obj.get("title").and_then(|v| v.as_str()).unwrap_or("Draft"),
                "text": combined_text,
                "layer_path": lp,
                "made_by": act,
                "data": { "text": combined_text, "draft_id": draft_id, "lines": draft_snap.lines },
                "created_at": now_iso_utc(),
                "updated_at": now_iso_utc(),
            }));
            state.broadcast_ws(&json!({ "type": "draft:committed", "draft_id": draft_id, "draft": draft_snap, "item": item }));
            state.broadcast_ws(&json!({ "type": "item:put", "item": item }));
            Some((200, json!({ "ok": true, "draft": draft_snap, "item": item })))
        }
        "interrupt" => {
            let draft_snap = {
                let mut store = state
                    .screen_drafts_store()
                    .write()
                    .unwrap_or_else(|e| e.into_inner());
                let entry = store
                    .drafts
                    .entry(draft_id.to_string())
                    .or_insert_with(|| SpokenDraftState {
                        draft_id: draft_id.to_string(),
                        actor: actor.clone(),
                        layer_path: layer_path.clone(),
                        status: "interrupted".to_string(),
                        lines: Vec::new(),
                        item_id: None,
                        position: None,
                        updated_at: now_iso_utc(),
                    });
                entry.status = "interrupted".to_string();
                entry.updated_at = now_iso_utc();
                entry.clone()
            };
            state.broadcast_ws(&json!({ "type": "draft:interrupted", "draft_id": draft_id, "draft": draft_snap }));
            Some((200, json!({ "ok": true, "draft": draft_snap })))
        }
        "revise" => {
            let new_text = obj
                .get("text")
                .or_else(|| obj.get("replacement"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let seg_id = obj.get("segment_id").and_then(|v| v.as_str());
            let line_idx = obj.get("line_index").and_then(|v| v.as_u64()).map(|n| n as usize);
            let draft_snap = {
                let mut store = state
                    .screen_drafts_store()
                    .write()
                    .unwrap_or_else(|e| e.into_inner());
                let entry = store
                    .drafts
                    .entry(draft_id.to_string())
                    .or_insert_with(|| SpokenDraftState {
                        draft_id: draft_id.to_string(),
                        actor: actor.clone(),
                        layer_path: layer_path.clone(),
                        status: "streaming".to_string(),
                        lines: Vec::new(),
                        item_id: None,
                        position: None,
                        updated_at: now_iso_utc(),
                    });
                let mut updated = false;
                if let Some(sid) = seg_id {
                    if let Some(l) = entry.lines.iter_mut().find(|l| l.segment_id == sid) {
                        l.text = new_text.clone();
                        l.updated_at = now_iso_utc();
                        updated = true;
                    }
                } else if let Some(idx) = line_idx {
                    if let Some(l) = entry.lines.get_mut(idx) {
                        l.text = new_text.clone();
                        l.updated_at = now_iso_utc();
                        updated = true;
                    }
                } else if let Some(last) = entry.lines.last_mut() {
                    last.text = new_text.clone();
                    last.updated_at = now_iso_utc();
                    updated = true;
                }
                if !updated {
                    entry.lines.push(DraftLine {
                        segment_id: seg_id.map(String::from).unwrap_or_else(|| next_ver_id("seg")),
                        text: new_text.clone(),
                        actor: actor.clone(),
                        committed: false,
                        updated_at: now_iso_utc(),
                    });
                }
                entry.updated_at = now_iso_utc();
                entry.clone()
            };
            state.broadcast_ws(&json!({ "type": "draft:revised", "draft_id": draft_id, "draft": draft_snap }));
            Some((200, json!({ "ok": true, "draft": draft_snap })))
        }
        _ => None,
    }
}

pub fn handle_undo_by_actor(state: &ServiceState, body: &[u8]) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let actor_id = obj
        .get("actor_id")
        .or_else(|| obj.get("actor"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("");
    if actor_id.is_empty() {
        return (400, json!({ "ok": false, "error": "actor_id is required" }));
    }
    let count = obj.get("count").and_then(|v| v.as_u64()).unwrap_or(1).max(1) as usize;

    let popped = {
        let mut store = state
            .screen_items_store()
            .write()
            .unwrap_or_else(|e| e.into_inner());
        let mut entries = Vec::new();
        for _ in 0..count {
            let next = store
                .undo_stacks
                .get_mut(actor_id)
                .and_then(|s| s.pop());
            match next {
                Some(ev) => {
                    if ev.kind == "mark_add" {
                        store
                            .marks
                            .retain(|m| m.get("id").and_then(|v| v.as_str()) != Some(ev.target_id.as_str()));
                    }
                    store
                        .redo_stacks
                        .entry(actor_id.to_string())
                        .or_default()
                        .push(ev.clone());
                    entries.push(ev);
                }
                None => break,
            }
        }
        entries
    };

    let mut undone_marks = Vec::new();
    let mut undone_items = Vec::new();
    let mut removed_item_ids = Vec::new();
    let mut restored_item_ids = Vec::new();

    for ev in &popped {
        match ev.kind.as_str() {
            "mark_add" => {
                undone_marks.push(json!({ "id": ev.target_id, "op": "remove" }));
            }
            "item_put" => {
                if let Some(ref prev) = ev.previous {
                    let restored = state.upsert_board_item(prev.clone());
                    restored_item_ids.push(ev.target_id.clone());
                    undone_items.push(json!({ "id": ev.target_id, "op": "restore", "item": restored }));
                    state.broadcast_ws(&json!({ "type": "item:put", "item": restored }));
                } else {
                    state.remove_board_item(&ev.target_id);
                    removed_item_ids.push(ev.target_id.clone());
                    undone_items.push(json!({ "id": ev.target_id, "op": "remove" }));
                    state.broadcast_ws(&json!({ "type": "item:remove", "id": ev.target_id }));
                }
            }
            "item_remove" => {
                if let Some(ref prev) = ev.previous {
                    let restored = state.upsert_board_item(prev.clone());
                    restored_item_ids.push(ev.target_id.clone());
                    undone_items.push(json!({ "id": ev.target_id, "op": "restore", "item": restored }));
                    state.broadcast_ws(&json!({ "type": "item:put", "item": restored }));
                }
            }
            _ => {}
        }
    }

    let result = json!({
        "ok": true,
        "actor_id": actor_id,
        "count": count,
        "undone_marks": undone_marks,
        "undone_items": undone_items,
        "removed_item_ids": removed_item_ids,
        "restored_item_ids": restored_item_ids,
    });
    state.broadcast_ws(&json!({ "type": "actor:undo", "result": result }));
    (200, result)
}

pub fn handle_redo_by_actor(state: &ServiceState, body: &[u8]) -> (u16, Value) {
    let obj = match parse_body_obj(body) {
        Ok(o) => o,
        Err(e) => return e,
    };
    let actor_id = obj
        .get("actor_id")
        .or_else(|| obj.get("actor"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("");
    if actor_id.is_empty() {
        return (400, json!({ "ok": false, "error": "actor_id is required" }));
    }
    let count = obj.get("count").and_then(|v| v.as_u64()).unwrap_or(1).max(1) as usize;

    let popped = {
        let mut store = state
            .screen_items_store()
            .write()
            .unwrap_or_else(|e| e.into_inner());
        let mut entries = Vec::new();
        for _ in 0..count {
            let next = store
                .redo_stacks
                .get_mut(actor_id)
                .and_then(|s| s.pop());
            match next {
                Some(ev) => {
                    if ev.kind == "mark_add" {
                        if let Some(ref cur) = ev.current {
                            store.marks.push(cur.clone());
                        }
                    }
                    store
                        .undo_stacks
                        .entry(actor_id.to_string())
                        .or_default()
                        .push(ev.clone());
                    entries.push(ev);
                }
                None => break,
            }
        }
        entries
    };

    let mut redone_marks = Vec::new();
    let mut redone_items = Vec::new();
    let mut restored_item_ids = Vec::new();
    let mut removed_item_ids = Vec::new();

    for ev in &popped {
        match ev.kind.as_str() {
            "mark_add" => {
                redone_marks.push(json!({ "id": ev.target_id, "op": "add" }));
                if let Some(ref cur) = ev.current {
                    state.broadcast_ws(&json!({ "type": "mark:operation", "operation": cur, "mark": cur }));
                }
            }
            "item_put" => {
                if let Some(ref cur) = ev.current {
                    let restored = state.upsert_board_item(cur.clone());
                    restored_item_ids.push(ev.target_id.clone());
                    redone_items.push(json!({ "id": ev.target_id, "op": "put", "item": restored }));
                    state.broadcast_ws(&json!({ "type": "item:put", "item": restored }));
                }
            }
            "item_remove" => {
                state.remove_board_item(&ev.target_id);
                removed_item_ids.push(ev.target_id.clone());
                redone_items.push(json!({ "id": ev.target_id, "op": "remove" }));
                state.broadcast_ws(&json!({ "type": "item:remove", "id": ev.target_id }));
            }
            _ => {}
        }
    }

    let result = json!({
        "ok": true,
        "actor_id": actor_id,
        "count": count,
        "redone_marks": redone_marks,
        "redone_items": redone_items,
        "restored_item_ids": restored_item_ids,
        "removed_item_ids": removed_item_ids,
    });
    state.broadcast_ws(&json!({ "type": "actor:redo", "result": result }));
    (200, result)
}

pub fn handle_job_finish(state: &ServiceState, job_id: &str, body: &[u8]) -> (u16, Value) {
    let jid = job_id.trim();
    if jid.is_empty() {
        return (400, json!({ "ok": false, "error": "job_id is required" }));
    }
    let obj = parse_body_obj(body).unwrap_or_default();
    let made_by = obj
        .get("made_by")
        .or_else(|| obj.get("actor"))
        .and_then(|v| v.as_str())
        .unwrap_or("actor:local");
    let record = json!({
        "job_id": jid,
        "status": "finished",
        "made_by": made_by,
        "finished_at": now_iso_utc(),
    });
    {
        let mut store = state
            .screen_drafts_store()
            .write()
            .unwrap_or_else(|e| e.into_inner());
        store.finished_jobs.insert(jid.to_string(), record.clone());
    }
    // Remove ephemeral items tied to this job_id
    let matching_ids: Vec<String> = state
        .snapshot_placed_items()
        .into_iter()
        .filter(|it| {
            it.get("job_id").and_then(|v| v.as_str()) == Some(jid)
                || it.get("id").and_then(|v| v.as_str()) == Some(jid)
        })
        .filter_map(|it| {
            it.get("id")
                .or_else(|| it.get("item_id"))
                .and_then(|v| v.as_str())
                .map(String::from)
        })
        .collect();
    for iid in &matching_ids {
        state.remove_board_item(iid);
        state.broadcast_ws(&json!({ "type": "item:remove", "id": iid }));
    }
    state.broadcast_ws(&json!({
        "type": "job:finished",
        "job_id": jid,
        "removed_item_ids": matching_ids,
    }));
    (
        200,
        json!({
            "ok": true,
            "job": record,
            "removed_item_ids": matching_ids,
        }),
    )
}
