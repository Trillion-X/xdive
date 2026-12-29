//! Native arm64 Rust Screen-Layer & Space-Layer hot-path engines for `xdive-service`:
//! - Unified git diff parser (`parse_unified_diff`)
//! - Canonical Level-2 A2UI v0.9 DecisionCard message builder (`build_decision_a2ui_messages`)
//! - DATA-driven Speech Focus & Clutter Budget keyword extractor (`extract_speech_focus`)
//! - Canonical Lead Mode normalizer (`normalize_lead_mode`)
//! - Layer CRUD state machine (`apply_layers_op`: create, toggle, activate, update, delete)
//! - Board Links & Threaded Item Comments data types
//! - Atomic idempotent `auto-approve-rules.json` file operations
//! - Pure JSON C-ABI export (`xdive_service_screen_layer_op_json` / `xdive_service_free_string`)
//!   so Python glue delegates to this single Rust authority with zero dual logic (L101).

use crate::state::{default_decision_choices, now_unix_ms, now_iso_utc, sha256_hex, DEFAULT_ACTIVE_LAYER};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::ffi::{CStr, CString};
use std::fs;
use std::os::raw::c_char;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

pub const XDIVE_A2UI_CATALOG_ID: &str = "urn:xdive:screen-layer:v0.9";
pub const DEFAULT_SPACE_ID: &str = "xdive-screen-layer";

static NEXT_SL_SEQ: AtomicU64 = AtomicU64::new(1);

const SPEECH_STOP_WORDS: &[&str] = &[
    "the", "and", "for", "that", "this", "with", "from", "have", "what", "about", "just", "show",
    "look", "here", "there", "please", "now",
];

// ------------------------------------------------------------------ Board Links & Comments

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BoardLink {
    pub id: String,
    pub from_id: String,
    pub to_id: String,
    pub label: String,
    pub made_by: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BoardComment {
    pub id: String,
    pub item_id: String,
    pub text: String,
    pub made_by: String,
    pub parent_comment_id: Option<String>,
    pub created_at: String,
}

// ------------------------------------------------------------------ Clutter Budget Policy

pub fn default_clutter_budget() -> Value {
    json!({
        "max_visible_items": 4,
        "active_speech_focus_window_ms": 15000,
        "auto_collapse_unrelated": true,
        "min_keyword_length": 3,
    })
}

pub fn load_clutter_budget_from_roots(roots: &[std::path::PathBuf]) -> Value {
    let rels = [
        "tools/share-cursors-between-people-and-computers/read-data/space-layer-policy.json",
        "Contents/Resources/brain/tools/share-cursors-between-people-and-computers/read-data/space-layer-policy.json",
    ];
    for root in roots {
        for rel in rels {
            let p = root.join(rel);
            if p.is_file() {
                if let Ok(raw) = fs::read_to_string(&p) {
                    if let Ok(parsed) = serde_json::from_str::<Value>(&raw) {
                        if let Some(budget) = parsed.get("clutter_budget") {
                            if budget.is_object() {
                                return budget.clone();
                            }
                        }
                    }
                }
            }
        }
    }
    default_clutter_budget()
}

// ------------------------------------------------------------------ Unified Diff Parser

fn parse_hunk_header(line: &str) -> Option<(i64, i64)> {
    // Matches: ^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)$
    let rest = line.strip_prefix("@@ -")?;
    let space_idx = rest.find(' ')?;
    let old_part = &rest[..space_idx];
    let after_space = &rest[space_idx + 1..];
    let plus_rest = after_space.strip_prefix('+')?;
    let end_idx = plus_rest.find(" @@")?;
    let new_part = &plus_rest[..end_idx];

    let old_start = parse_range_start(old_part)?;
    let new_start = parse_range_start(new_part)?;
    Some((old_start, new_start))
}

fn parse_range_start(part: &str) -> Option<i64> {
    let (start_str, count_opt) = match part.split_once(',') {
        Some((s, c)) => (s, Some(c)),
        None => (part, None),
    };
    if start_str.is_empty() || !start_str.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if let Some(c) = count_opt {
        if c.is_empty() || !c.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
    }
    start_str.parse::<i64>().ok()
}

struct DiffFileAcc {
    filename: String,
    before_lines: Vec<String>,
    after_lines: Vec<String>,
    hunks: Vec<Value>,
    line_map: Vec<Value>,
}

impl DiffFileAcc {
    fn new(filename: String) -> Self {
        Self {
            filename,
            before_lines: Vec::new(),
            after_lines: Vec::new(),
            hunks: Vec::new(),
            line_map: Vec::new(),
        }
    }

    fn into_value(self) -> Value {
        let before = self.before_lines.join("\n");
        let after = self.after_lines.join("\n");
        json!({
            "filename": self.filename,
            "before_lines": self.before_lines,
            "after_lines": self.after_lines,
            "hunks": self.hunks,
            "line_map": self.line_map,
            "before": before,
            "after": after,
        })
    }
}

/// Parse a unified git diff into per-file before/after text blocks and line numbers.
pub fn parse_unified_diff(diff_text: &str) -> Vec<Value> {
    let mut files: Vec<DiffFileAcc> = Vec::new();
    let mut current: Option<DiffFileAcc> = None;
    let mut old_line: i64 = 0;
    let mut new_line: i64 = 0;

    for raw_line in diff_text.lines() {
        // Strip trailing \r if CRLF input
        let raw_line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        if raw_line.starts_with("diff --git ") {
            if let Some(prev) = current.take() {
                files.push(prev);
            }
            let parts: Vec<&str> = raw_line.split_whitespace().collect();
            let last = parts.last().copied().unwrap_or("diff.txt");
            let fname = if parts.len() >= 4 && last.starts_with("b/") {
                &last[2..]
            } else {
                last
            };
            current = Some(DiffFileAcc::new(fname.to_string()));
            continue;
        }
        if let Some(rest) = raw_line.strip_prefix("+++ ") {
            let trimmed = rest.trim();
            let fname = trimmed.strip_prefix("b/").unwrap_or(trimmed);
            match current.as_mut() {
                Some(acc) => acc.filename = fname.to_string(),
                None => current = Some(DiffFileAcc::new(fname.to_string())),
            }
            continue;
        }
        if raw_line.starts_with("--- ") || raw_line.starts_with("index ") {
            continue;
        }
        if let Some((os, ns)) = parse_hunk_header(raw_line) {
            if current.is_none() {
                current = Some(DiffFileAcc::new("diff.txt".to_string()));
            }
            old_line = os;
            new_line = ns;
            if let Some(acc) = current.as_mut() {
                acc.hunks.push(json!({
                    "old_start": old_line,
                    "new_start": new_line,
                    "header": raw_line,
                }));
            }
            continue;
        }
        let Some(acc) = current.as_mut() else {
            continue;
        };
        if let Some(code) = raw_line.strip_prefix('+') {
            acc.after_lines.push(code.to_string());
            acc.line_map.push(json!({
                "kind": "add",
                "new_line": new_line,
                "old_line": Value::Null,
                "text": code,
            }));
            new_line += 1;
        } else if let Some(code) = raw_line.strip_prefix('-') {
            acc.before_lines.push(code.to_string());
            acc.line_map.push(json!({
                "kind": "del",
                "new_line": Value::Null,
                "old_line": old_line,
                "text": code,
            }));
            old_line += 1;
        } else {
            let code = raw_line.strip_prefix(' ').unwrap_or(raw_line);
            acc.before_lines.push(code.to_string());
            acc.after_lines.push(code.to_string());
            acc.line_map.push(json!({
                "kind": "ctx",
                "new_line": new_line,
                "old_line": old_line,
                "text": code,
            }));
            old_line += 1;
            new_line += 1;
        }
    }

    if let Some(last) = current {
        files.push(last);
    }

    files.into_iter().map(DiffFileAcc::into_value).collect()
}

// ------------------------------------------------------------------ A2UI v0.9 DecisionCard Builder

fn non_empty_str<'a>(val: Option<&'a Value>) -> Option<&'a str> {
    val.and_then(|v| v.as_str()).filter(|s| !s.is_empty())
}

/// Build canonical Level-2 A2UI v0.9 messages for a DecisionCard surface.
pub fn build_decision_a2ui_messages(decision: &Value) -> Vec<Value> {
    let decision_id = non_empty_str(decision.get("decision_id"))
        .or_else(|| non_empty_str(decision.get("id")))
        .map(String::from)
        .unwrap_or_else(|| {
            let seq = NEXT_SL_SEQ.fetch_add(1, Ordering::Relaxed);
            format!("dec:{:010x}", (now_unix_ms() as u64).wrapping_add(seq))
        });
    let surface_id = format!("surface:{decision_id}");

    let title = non_empty_str(decision.get("title")).unwrap_or("Decision Required");
    let summary = non_empty_str(decision.get("summary"))
        .or_else(|| non_empty_str(decision.get("text")))
        .unwrap_or("");
    let made_by = non_empty_str(decision.get("made_by")).unwrap_or("actor:system");
    let status = non_empty_str(decision.get("status")).unwrap_or("pending");
    let source_refs = decision
        .get("source_refs")
        .filter(|v| v.is_array())
        .cloned()
        .unwrap_or_else(|| Value::Array(Vec::new()));
    let choices = decision
        .get("choices")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
        .map(|a| Value::Array(a.clone()))
        .unwrap_or_else(|| {
            serde_json::to_value(default_decision_choices()).unwrap_or_else(|_| Value::Array(Vec::new()))
        });

    let mut comp = Map::new();
    comp.insert("id".to_string(), Value::String("root".to_string()));
    comp.insert("component".to_string(), Value::String("DecisionCard".to_string()));
    comp.insert("decisionId".to_string(), Value::String(decision_id));
    comp.insert("title".to_string(), Value::String(title.to_string()));
    comp.insert("summary".to_string(), Value::String(summary.to_string()));
    comp.insert("madeBy".to_string(), Value::String(made_by.to_string()));
    comp.insert("status".to_string(), Value::String(status.to_string()));
    comp.insert("sourceRefs".to_string(), source_refs);
    comp.insert("choices".to_string(), choices);

    if let Some(wid) = non_empty_str(decision.get("worker_id")) {
        comp.insert("workerId".to_string(), Value::String(wid.to_string()));
    }
    if let Some(rp) = non_empty_str(decision.get("rule_pattern")) {
        comp.insert("rulePattern".to_string(), Value::String(rp.to_string()));
    }
    if let Some(cid) = non_empty_str(decision.get("chosen_id")) {
        comp.insert("chosenId".to_string(), Value::String(cid.to_string()));
    }
    if let Some(conf) = decision.get("confidence").and_then(|v| v.as_f64()) {
        if let Some(n) = serde_json::Number::from_f64(conf) {
            comp.insert("confidence".to_string(), Value::Number(n));
        }
    }

    vec![
        json!({
            "version": "v0.9",
            "createSurface": {
                "surfaceId": surface_id,
                "catalogId": XDIVE_A2UI_CATALOG_ID,
            },
        }),
        json!({
            "version": "v0.9",
            "updateComponents": {
                "surfaceId": surface_id,
                "components": [Value::Object(comp)],
            },
        }),
    ]
}

// ------------------------------------------------------------------ Speech Focus Extractor

/// Extract speech-focus keywords with DATA-configured minimum length & stop-word filter.
pub fn extract_speech_focus(
    utterance: &str,
    actor: &str,
    keywords: Option<&[String]>,
    min_keyword_length: usize,
    now_ms: Option<i64>,
) -> Value {
    let raw = utterance.trim();
    let deduped: Vec<String> = if let Some(explicit) = keywords {
        explicit
            .iter()
            .map(|k| k.trim().to_ascii_lowercase())
            .filter(|k| !k.is_empty())
            .collect()
    } else {
        let lower = raw.to_ascii_lowercase();
        let bytes = lower.as_bytes();
        let mut out = Vec::new();
        let mut seen: HashSet<String> = HashSet::new();
        let mut i = 0;
        while i < bytes.len() {
            if is_word_byte(bytes[i]) {
                let start = i;
                while i < bytes.len() && is_word_byte(bytes[i]) {
                    i += 1;
                }
                let tok = &lower[start..i];
                if tok.len() >= min_keyword_length
                    && !SPEECH_STOP_WORDS.contains(&tok)
                    && seen.insert(tok.to_string())
                {
                    out.push(tok.to_string());
                }
            } else {
                i += 1;
            }
        }
        out
    };

    let clean_actor = if actor.trim().is_empty() {
        "actor:person"
    } else {
        actor.trim()
    };
    let ts_ms = now_ms.unwrap_or_else(now_unix_ms);
    json!({
        "utterance": raw,
        "keywords": deduped,
        "actor": clean_actor,
        "updated_at_ms": ts_ms,
    })
}

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'-'
}

// ------------------------------------------------------------------ Lead Mode Normalizer

fn truthy_bool(v: &Value) -> bool {
    match v {
        Value::Bool(b) => *b,
        Value::Null => false,
        Value::Number(n) => n.as_f64().map(|f| f != 0.0).unwrap_or(false),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
    }
}

fn value_as_nonempty_trimmed(v: Option<&Value>) -> Option<String> {
    let val = v?;
    if val.is_null() {
        return None;
    }
    let s = match val {
        Value::String(s) => s.trim().to_string(),
        Value::Bool(false) => return None,
        other => other.to_string().trim().to_string(),
    };
    if s.is_empty() {
        None
    } else {
        Some(s)
    }
}

/// Compute canonical Lead Mode state (`enabled`, `leader_actor_id`, `active_focus_target`).
pub fn normalize_lead_mode(
    req: &Map<String, Value>,
    current: Option<&Map<String, Value>>,
    now_s: f64,
) -> Result<Value, String> {
    let enabled = req
        .get("enabled")
        .map(truthy_bool)
        .unwrap_or_else(|| {
            current
                .and_then(|c| c.get("enabled"))
                .map(truthy_bool)
                .unwrap_or(false)
        });

    let leader_actor_id = if let Some(v) = req.get("leader_actor_id").filter(|v| !v.is_null()) {
        value_as_nonempty_trimmed(Some(v))
    } else {
        value_as_nonempty_trimmed(req.get("actor_id"))
            .or_else(|| current.and_then(|c| value_as_nonempty_trimmed(c.get("leader_actor_id"))))
    };

    if !enabled {
        return Ok(json!({
            "enabled": false,
            "leader_actor_id": leader_actor_id,
            "active_focus_target": Value::Null,
        }));
    }

    let Some(leader) = leader_actor_id else {
        return Err("lead_mode with enabled=true requires leader_actor_id".to_string());
    };

    let cursor = req.get("cursor").and_then(|v| v.as_object());
    let x_raw = cursor
        .and_then(|c| c.get("x"))
        .or_else(|| req.get("x"))
        .and_then(|v| v.as_f64());
    let y_raw = cursor
        .and_then(|c| c.get("y"))
        .or_else(|| req.get("y"))
        .and_then(|v| v.as_f64());

    let mut focus = current
        .and_then(|c| c.get("active_focus_target"))
        .filter(|v| v.is_object())
        .cloned();

    if let (Some(x), Some(y)) = (x_raw, y_raw) {
        let space_id = value_as_nonempty_trimmed(req.get("space_id"))
            .or_else(|| cursor.and_then(|c| value_as_nonempty_trimmed(c.get("space_id"))))
            .unwrap_or_else(|| DEFAULT_SPACE_ID.to_string());
        let updated_at = req
            .get("now")
            .and_then(|v| v.as_f64())
            .filter(|n| *n != 0.0)
            .unwrap_or(now_s);
        focus = Some(json!({
            "actor_id": leader,
            "x": x,
            "y": y,
            "space_id": space_id,
            "updated_at": updated_at,
        }));
    } else if let Some(ref f) = focus {
        if f.get("actor_id").and_then(|v| v.as_str()) != Some(leader.as_str()) {
            focus = None;
        }
    }

    Ok(json!({
        "enabled": true,
        "leader_actor_id": leader,
        "active_focus_target": focus.unwrap_or(Value::Null),
    }))
}

// ------------------------------------------------------------------ Layers State Machine

pub fn default_layers_vec() -> Vec<Value> {
    vec![json!({
        "path": DEFAULT_ACTIVE_LAYER,
        "name": "Default",
        "visible": true,
        "locked": false,
        "opacity": 1.0,
        "made_by": "actor:system",
    })]
}

pub fn ensure_layer_in<'a>(
    layers: &'a mut Vec<Value>,
    raw_path: &str,
    made_by: &str,
    name: Option<&str>,
) -> &'a mut Value {
    let trimmed = raw_path.trim();
    let norm = if trimmed.is_empty() {
        DEFAULT_ACTIVE_LAYER.to_string()
    } else {
        // Kept as given: an item finds its layer by this exact text.
        trimmed.to_string()
    };

    if let Some(pos) = layers
        .iter()
        .position(|r| r.get("path").and_then(|v| v.as_str()) == Some(norm.as_str()))
    {
        return &mut layers[pos];
    }

    let derived_name = name
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .unwrap_or_else(|| {
            let tail = norm.rsplit('/').next().unwrap_or("Layer");
            if tail.is_empty() {
                "Layer".to_string()
            } else {
                let mut chars = tail.chars();
                match chars.next() {
                    Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
                    None => "Layer".to_string(),
                }
            }
        });

    let hidden = norm.starts_with("/workspace/pen/") && !layers.is_empty() && layers.iter().all(|l| l["visible"] == false);
    layers.push(json!({
        "path": norm,
        "name": derived_name,
        "visible": !hidden,
        "locked": false,
        "opacity": 1.0,
        "made_by": if made_by.trim().is_empty() { "actor:local" } else { made_by.trim() },
    }));
    let idx = layers.len() - 1;
    &mut layers[idx]
}

fn slugify_layer_name(name: &str) -> String {
    let mut slug = String::new();
    for ch in name.to_ascii_lowercase().chars() {
        if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
            slug.push(ch);
        } else {
            slug.push('-');
        }
    }
    let trimmed = slug.trim_matches('-');
    if trimmed.is_empty() {
        "layer".to_string()
    } else {
        trimmed.to_string()
    }
}

/// Apply one layer mutation (`create`, `toggle`, `activate`, `update`, `delete`/`remove`).
/// Returns `(updated_layer_for_publish_opt, response_json)`.
pub fn apply_layers_op(
    layers: &mut Vec<Value>,
    active_layer_path: &mut String,
    body: &Map<String, Value>,
    default_action: &str,
) -> (Option<Value>, Value) {
    let action = body
        .get("action")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(default_action)
        .to_ascii_lowercase();

    let mut published: Option<Value> = None;

    match action.as_str() {
        "hide_all" | "view_all" => {
            let visible = action == "view_all";
            for layer in layers.iter_mut() {
                layer["visible"] = json!(visible);
                if visible && layer["opacity"].as_f64() == Some(0.0) {
                    layer["opacity"] = json!(1);
                }
            }
        }
        "toggle" => {
            let path = body
                .get("path")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(active_layer_path.as_str())
                .to_string();
            for row in layers.iter_mut() {
                if row.get("path").and_then(|v| v.as_str()) == Some(path.as_str()) {
                    let cur = row.get("visible").and_then(|v| v.as_bool()).unwrap_or(true);
                    if let Some(obj) = row.as_object_mut() {
                        obj.insert("visible".to_string(), Value::Bool(!cur));
                    }
                    published = Some(row.clone());
                }
            }
        }
        "activate" => {
            let path = body
                .get("path")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(active_layer_path.as_str())
                .to_string();
            let made_by = body
                .get("made_by")
                .and_then(|v| v.as_str())
                .unwrap_or("actor:local");
            let row = ensure_layer_in(layers, &path, made_by, None);
            if let Some(p) = row.get("path").and_then(|v| v.as_str()) {
                *active_layer_path = p.to_string();
            }
        }
        "delete" | "remove" => {
            let path = body
                .get("path")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            layers.retain(|r| r.get("path").and_then(|v| v.as_str()) != Some(path.as_str()));
            if layers.is_empty() {
                ensure_layer_in(layers, DEFAULT_ACTIVE_LAYER, "actor:local", None);
            }
            if active_layer_path == &path {
                *active_layer_path = layers[0]
                    .get("path")
                    .and_then(|v| v.as_str())
                    .unwrap_or(DEFAULT_ACTIVE_LAYER)
                    .to_string();
            }
        }
        "update" => {
            let path = body
                .get("path")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(active_layer_path.as_str())
                .to_string();
            let made_by = body
                .get("made_by")
                .and_then(|v| v.as_str())
                .unwrap_or("actor:local");
            let row = ensure_layer_in(layers, &path, made_by, None);
            if let Some(obj) = row.as_object_mut() {
                for key in ["name", "visible", "locked", "opacity"] {
                    if let Some(v) = body.get(key) {
                        obj.insert(key.to_string(), v.clone());
                    }
                }
            }
            published = Some(row.clone());
        }
        _ => {
            let raw_layer = body
                .get("layer")
                .and_then(|v| v.as_object())
                .unwrap_or(body);
            let mut path = raw_layer
                .get("path")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or("")
                .to_string();
            let raw_name = raw_layer.get("name").and_then(|v| v.as_str());
            if path.is_empty() {
                let slug = slugify_layer_name(raw_name.unwrap_or("Layer"));
                path = format!("/workspace/{slug}");
            }
            let made_by = raw_layer
                .get("made_by")
                .and_then(|v| v.as_str())
                .unwrap_or("actor:local");
            let row = ensure_layer_in(layers, &path, made_by, raw_name);
            if let Some(obj) = row.as_object_mut() {
                for key in ["visible", "locked", "opacity"] {
                    if let Some(v) = raw_layer.get(key) {
                        obj.insert(key.to_string(), v.clone());
                    }
                }
            }
            let row_path = row
                .get("path")
                .and_then(|v| v.as_str())
                .unwrap_or(DEFAULT_ACTIVE_LAYER)
                .to_string();
            let row_clone = row.clone();
            if body.get("activate").map(truthy_bool).unwrap_or(true) {
                *active_layer_path = row_path;
            }
            published = Some(row_clone);
        }
    }

    let resp = json!({
        "ok": true,
        "layers": layers,
        "activeLayerPath": active_layer_path,
        "active_layer": active_layer_path,
    });
    (published, resp)
}

// ------------------------------------------------------------------ Atomic Auto-Approve File Ops

pub fn read_auto_approve_rules_file(path: &Path) -> Vec<Value> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let Ok(parsed) = serde_json::from_str::<Value>(&raw) else {
        return Vec::new();
    };
    if let Some(arr) = parsed.as_array() {
        return arr.iter().filter(|v| v.is_object()).cloned().collect();
    }
    if let Some(arr) = parsed.get("rules").and_then(|v| v.as_array()) {
        return arr.iter().filter(|v| v.is_object()).cloned().collect();
    }
    Vec::new()
}

pub fn record_auto_approve_rule_file(
    path: &Path,
    decision: &Value,
    choice: &Value,
    actor: &str,
    modality: &str,
) -> Result<Value, String> {
    let mut rules = read_auto_approve_rules_file(path);

    let pattern = non_empty_str(decision.get("rule_pattern"))
        .or_else(|| {
            choice
                .get("metadata")
                .and_then(|m| non_empty_str(m.get("rule_pattern")))
        })
        .or_else(|| non_empty_str(decision.get("title")))
        .or_else(|| non_empty_str(decision.get("decision_id")))
        .unwrap_or("")
        .trim()
        .to_string();

    let tool = non_empty_str(decision.get("tool"))
        .or_else(|| non_empty_str(decision.get("made_by")))
        .unwrap_or("proactive-next-step")
        .trim()
        .to_string();

    let action_kind = non_empty_str(decision.get("action_kind"))
        .or_else(|| non_empty_str(choice.get("kind")))
        .unwrap_or("approve")
        .trim()
        .to_string();

    let digest = sha256_hex(format!("{tool}|{action_kind}|{pattern}").as_bytes());
    let rule_id = format!("rule:{}", &digest[..12]);

    let title = non_empty_str(decision.get("title")).unwrap_or(pattern.as_str());
    let source_decision_id = non_empty_str(decision.get("decision_id")).unwrap_or("");

    let row = json!({
        "rule_id": rule_id,
        "pattern": pattern,
        "tool": tool,
        "action_kind": action_kind,
        "title": title,
        "source_decision_id": source_decision_id,
        "approved_by": actor,
        "modality": modality,
        "enabled": true,
        "created_at": now_iso_utc(),
    });

    rules.retain(|r| r.get("rule_id").and_then(|v| v.as_str()) != Some(rule_id.as_str()));
    rules.push(row.clone());

    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("create rules dir failed: {e}"))?;
    }
    let seq = NEXT_SL_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(
        "{}.{seq}.tmp",
        path.file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("auto-approve-rules.json")
    );
    let tmp_path = path.with_file_name(tmp_name);
    let mut payload = serde_json::to_string_pretty(&json!({
        "version": 1,
        "rules": rules,
    }))
    .map_err(|e| format!("serialize auto-approve rules failed: {e}"))?;
    payload.push('\n');
    fs::write(&tmp_path, payload).map_err(|e| format!("write rules tmp failed: {e}"))?;
    fs::rename(&tmp_path, path).map_err(|e| format!("rename rules file failed: {e}"))?;

    Ok(row)
}

// ------------------------------------------------------------------ C-ABI Export for Single-Authority Python Glue

pub fn dispatch_screen_layer_op(req: &Value) -> Value {
    let op = req
        .get("op")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    match op {
        "parse_unified_diff" => {
            let diff_text = req.get("diff_text").and_then(|v| v.as_str()).unwrap_or("");
            json!({
                "ok": true,
                "files": parse_unified_diff(diff_text),
            })
        }
        "build_decision_a2ui" => {
            let decision = req.get("decision").unwrap_or(&Value::Null);
            json!({
                "ok": true,
                "messages": build_decision_a2ui_messages(decision),
            })
        }
        "speech_focus" => {
            let utterance = req.get("utterance").and_then(|v| v.as_str()).unwrap_or("");
            let actor = req
                .get("actor")
                .and_then(|v| v.as_str())
                .unwrap_or("actor:person");
            let keywords: Option<Vec<String>> = req
                .get("keywords")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(String::from))
                        .collect()
                });
            let min_len = req
                .get("min_keyword_length")
                .and_then(|v| v.as_u64())
                .unwrap_or(3) as usize;
            let now_ms = req.get("now_ms").and_then(|v| v.as_i64());
            let focus = extract_speech_focus(
                utterance,
                actor,
                keywords.as_deref(),
                min_len,
                now_ms,
            );
            json!({
                "ok": true,
                "speech_focus": focus,
            })
        }
        "normalize_lead_mode" => {
            let Some(inner_req) = req.get("req").and_then(|v| v.as_object()) else {
                return json!({ "ok": false, "error": "req object is required" });
            };
            let current = req.get("current").and_then(|v| v.as_object());
            let now_s = req
                .get("now")
                .and_then(|v| v.as_f64())
                .unwrap_or_else(|| (now_unix_ms() as f64) / 1000.0);
            match normalize_lead_mode(inner_req, current, now_s) {
                Ok(state) => json!({ "ok": true, "state": state }),
                Err(e) => json!({ "ok": false, "error": e }),
            }
        }
        "layers_op" => {
            let mut layers = req
                .get("layers")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_else(default_layers_vec);
            let mut active = req
                .get("active_layer_path")
                .and_then(|v| v.as_str())
                .unwrap_or(DEFAULT_ACTIVE_LAYER)
                .to_string();
            let body = req
                .get("body")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let default_action = req
                .get("default_action")
                .and_then(|v| v.as_str())
                .unwrap_or("create");
            let (published, mut resp) = apply_layers_op(&mut layers, &mut active, &body, default_action);
            if let Some(obj) = resp.as_object_mut() {
                obj.insert("published_layer".to_string(), published.unwrap_or(Value::Null));
            }
            resp
        }
        "auto_approve_list" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return json!({ "ok": false, "error": "path is required" });
            }
            json!({
                "ok": true,
                "rules": read_auto_approve_rules_file(Path::new(path)),
            })
        }
        "auto_approve_record" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            if path.is_empty() {
                return json!({ "ok": false, "error": "path is required" });
            }
            let decision = req.get("decision").unwrap_or(&Value::Null);
            let choice = req.get("choice").unwrap_or(&Value::Null);
            let actor = req.get("actor").and_then(|v| v.as_str()).unwrap_or("actor:local");
            let modality = req.get("modality").and_then(|v| v.as_str()).unwrap_or("click");
            match record_auto_approve_rule_file(Path::new(path), decision, choice, actor, modality) {
                Ok(rule) => json!({ "ok": true, "rule": rule }),
                Err(e) => json!({ "ok": false, "error": e }),
            }
        }
        other => {
            if let Some(res) = crate::harness_attach::dispatch_harness_op(other, req) {
                return res;
            }
            if let Some(res) = crate::profiles::dispatch_profile_op(other, req) {
                return res;
            }
            if let Some(res) = crate::app_status::dispatch_app_status_op(other, req) {
                return res;
            }
            if let Some(res) = crate::wake::dispatch_wake_op(other, req) {
                return res;
            }
            if let Some(res) = crate::actors::dispatch_actors_op(other, req) {
                return res;
            }
            if let Some(res) = crate::platform::dispatch_platform_op(other, req) {
                return res;
            }
            if let Some(res) = crate::doctor::dispatch_doctor_op(other, req) {
                return res;
            }
            if let Some(res) = crate::hub_ops::dispatch_hub_op(other, req) {
                return res;
            }
            if let Some(res) = crate::flow_dispatch::dispatch_flow_op(other, req) {
                return res;
            }
            if let Some(res) = crate::cli_ops::dispatch_cli_op(other, req) {
                return res;
            }
            if let Some(res) = crate::hub_lifecycle::dispatch_lifecycle_op(other, req) {
                return res;
            }
            if let Some(res) = crate::hub_control::dispatch_hub_control_op(other, req) {
                return res;
            }
            if let Some(res) = crate::mcp_ops::dispatch_mcp_op(other, req) {
                return res;
            }
            json!({ "ok": false, "error": format!("unknown service op: {other}") })
        }
    }
}

fn into_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul byte in response"}"#).unwrap())
        .into_raw()
}

#[no_mangle]
pub unsafe extern "C" fn xdive_service_screen_layer_op_json(req_ptr: *const c_char) -> *mut c_char {
    if req_ptr.is_null() {
        return into_c_string(r#"{"ok":false,"error":"null json pointer"}"#.to_string());
    }
    let raw = match CStr::from_ptr(req_ptr).to_str() {
        Ok(s) => s,
        Err(e) => return into_c_string(json!({"ok": false, "error": format!("invalid utf-8: {e}")}).to_string()),
    };
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => return into_c_string(json!({"ok": false, "error": format!("invalid json: {e}")}).to_string()),
    };
    let resp = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        dispatch_screen_layer_op(&req)
    })) {
        Ok(v) => v,
        Err(_) => json!({"ok": false, "error": "internal panic in xdive_service_action_json"}),
    };
    into_c_string(serde_json::to_string(&resp).unwrap_or_default())
}

#[no_mangle]
pub unsafe extern "C" fn xdive_service_action_json(req_ptr: *const c_char) -> *mut c_char {
    xdive_service_screen_layer_op_json(req_ptr)
}

#[no_mangle]
pub unsafe extern "C" fn xdive_service_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

// ------------------------------------------------------------------ Unit Tests

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unified_diff_parser_matches_python_contract() {
        let diff = "\
diff --git a/src/app.py b/src/app.py
index 1111111..2222222 100644
--- a/src/app.py
+++ b/src/app.py
@@ -10,3 +10,4 @@ def main():
 line1
-old_line
+new_line_1
+new_line_2
 line3
";
        let files = parse_unified_diff(diff);
        assert_eq!(files.len(), 1);
        let f = &files[0];
        assert_eq!(f["filename"], "src/app.py");
        assert_eq!(f["before"], "line1\nold_line\nline3");
        assert_eq!(f["after"], "line1\nnew_line_1\nnew_line_2\nline3");
        assert_eq!(f["hunks"].as_array().unwrap().len(), 1);
        assert_eq!(f["hunks"][0]["old_start"], 10);
        assert_eq!(f["hunks"][0]["new_start"], 10);
        let lmap = f["line_map"].as_array().unwrap();
        assert_eq!(lmap.len(), 5);
        assert_eq!(lmap[0]["kind"], "ctx");
        assert_eq!(lmap[1]["kind"], "del");
        assert_eq!(lmap[1]["old_line"], 11);
        assert!(lmap[1]["new_line"].is_null());
        assert_eq!(lmap[2]["kind"], "add");
        assert_eq!(lmap[2]["new_line"], 11);
        assert!(lmap[2]["old_line"].is_null());
        assert_eq!(lmap[3]["new_line"], 12);
        assert_eq!(lmap[4]["kind"], "ctx");
        assert_eq!(lmap[4]["old_line"], 12);
        assert_eq!(lmap[4]["new_line"], 13);
    }

    #[test]
    fn decision_a2ui_messages_include_catalog_and_optional_fields() {
        let msgs = build_decision_a2ui_messages(&json!({
            "decision_id": "dec:42",
            "title": "Run deploy?",
            "summary": "Deploy v2",
            "made_by": "actor:ci",
            "worker_id": "worker-1",
            "rule_pattern": "deploy v2",
            "confidence": 0.91,
            "source_refs": [{"label": "PR #9"}],
        }));
        assert_eq!(msgs.len(), 2);
        assert_eq!(msgs[0]["version"], "v0.9");
        assert_eq!(msgs[0]["createSurface"]["surfaceId"], "surface:dec:42");
        assert_eq!(msgs[0]["createSurface"]["catalogId"], XDIVE_A2UI_CATALOG_ID);
        let root = &msgs[1]["updateComponents"]["components"][0];
        assert_eq!(root["component"], "DecisionCard");
        assert_eq!(root["workerId"], "worker-1");
        assert_eq!(root["rulePattern"], "deploy v2");
        assert_eq!(root["confidence"], 0.91);
        assert_eq!(root["choices"].as_array().unwrap().len(), 4);
    }

    #[test]
    fn speech_focus_filters_stop_words_and_dedups_in_order() {
        let focus = extract_speech_focus(
            "Please show the deploy pipeline and deploy status now!",
            "actor:brian",
            None,
            3,
            Some(1700000000000),
        );
        assert_eq!(focus["actor"], "actor:brian");
        assert_eq!(focus["updated_at_ms"], 1700000000000i64);
        assert_eq!(focus["keywords"], json!(["deploy", "pipeline", "status"]));
    }

    #[test]
    fn lead_mode_normalizes_enable_disable_and_cursor_focus() {
        let err = normalize_lead_mode(
            json!({"enabled": true}).as_object().unwrap(),
            None,
            100.0,
        )
        .unwrap_err();
        assert!(err.contains("requires leader_actor_id"));

        let on = normalize_lead_mode(
            json!({"enabled": true, "leader_actor_id": "alice", "x": 120, "y": 240}).as_object().unwrap(),
            None,
            100.0,
        )
        .unwrap();
        assert_eq!(on["enabled"], true);
        assert_eq!(on["leader_actor_id"], "alice");
        assert_eq!(on["active_focus_target"]["x"], 120.0);
        assert_eq!(on["active_focus_target"]["space_id"], DEFAULT_SPACE_ID);

        // Switching leader clears stale focus from previous leader
        let switched = normalize_lead_mode(
            json!({"enabled": true, "leader_actor_id": "bob"}).as_object().unwrap(),
            on.as_object(),
            105.0,
        )
        .unwrap();
        assert_eq!(switched["leader_actor_id"], "bob");
        assert!(switched["active_focus_target"].is_null());

        let off = normalize_lead_mode(
            json!({"enabled": false}).as_object().unwrap(),
            switched.as_object(),
            110.0,
        )
        .unwrap();
        assert_eq!(off["enabled"], false);
        assert_eq!(off["leader_actor_id"], "bob");
        assert!(off["active_focus_target"].is_null());
    }

    #[test]
    fn hiding_every_layer_preserves_its_owner_and_the_active_pen() {
        let mut layers = default_layers_vec();
        let mut active = DEFAULT_ACTIVE_LAYER.to_string();
        ensure_layer_in(&mut layers, "/workspace/pen/a", "pen", None);
        for (action, visible) in [("hide_all", false), ("view_all", true)] {
            apply_layers_op(&mut layers, &mut active, &Map::new(), action);
            assert!(layers.iter().all(|layer| layer["visible"] == visible));
            assert_eq!(layers.last().unwrap()["made_by"], "pen");
            assert_eq!(active, DEFAULT_ACTIVE_LAYER);
        }
    }

    #[test]
    fn layers_state_machine_handles_create_toggle_update_activate_and_delete() {
        let mut layers = default_layers_vec();
        let mut active = DEFAULT_ACTIVE_LAYER.to_string();

        // Create by name -> slugified path
        let (pub1, res1) = apply_layers_op(
            &mut layers,
            &mut active,
            json!({"name": "Review Notes"}).as_object().unwrap(),
            "create",
        );
        assert!(pub1.is_some());
        assert_eq!(active, "/workspace/review-notes");
        assert_eq!(res1["layers"].as_array().unwrap().len(), 2);

        // Toggle visibility
        apply_layers_op(
            &mut layers,
            &mut active,
            json!({"action": "toggle", "path": "/workspace/review-notes"}).as_object().unwrap(),
            "create",
        );
        let review = layers.iter().find(|l| l["path"] == "/workspace/review-notes").unwrap();
        assert_eq!(review["visible"], false);

        // Delete active -> falls back to remaining layer
        apply_layers_op(
            &mut layers,
            &mut active,
            json!({"action": "delete", "path": "/workspace/review-notes"}).as_object().unwrap(),
            "delete",
        );
        assert_eq!(layers.len(), 1);
        assert_eq!(active, DEFAULT_ACTIVE_LAYER);
    }

    #[test]
    fn c_abi_roundtrip_works_cleanly() {
        let req = CString::new(r#"{"op":"speech_focus","utterance":"Check the rust build","now_ms":42}"#).unwrap();
        unsafe {
            let ptr = xdive_service_screen_layer_op_json(req.as_ptr());
            assert!(!ptr.is_null());
            let raw = CStr::from_ptr(ptr).to_str().unwrap().to_string();
            xdive_service_free_string(ptr);
            let parsed: Value = serde_json::from_str(&raw).unwrap();
            assert_eq!(parsed["ok"], true);
            assert_eq!(parsed["speech_focus"]["keywords"], json!(["check", "rust", "build"]));
        }
    }
}
