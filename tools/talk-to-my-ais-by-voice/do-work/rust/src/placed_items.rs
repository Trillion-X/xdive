//! Native Rust canonical `placed_items` algebra (`put_item`, `clear_items`, `list_items`,
//! `filter_by_actors`, `export_board`, `restore_board`, `prune_ephemeral`) + C ABI `placed_items_op_json`.
//!
//! 100% DATA-driven parity with `tools/drive-the-screen/read-data/put-item.mjs` & `put-item.json`:
//! - Zero hardcoded item kinds or actor-type branches: every actor (person, AI, script) is recorded
//!   identically in `made_by`.
//! - Open space prefixes, persistence modes, limits, error words, and ephemeral pruning lists come
//!   from open JSON DATA (`PutItemConfig`).

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::HashSet;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

static ID_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PutItemLimits {
    #[serde(default = "default_160")]
    pub item_id_max_chars: usize,
    #[serde(default = "default_240")]
    pub space_max_chars: usize,
    #[serde(default = "default_80")]
    pub kind_max_chars: usize,
    #[serde(default = "default_80")]
    pub layer_max_chars: usize,
    #[serde(default = "default_160")]
    pub made_by_max_chars: usize,
}

fn default_80() -> usize {
    80
}
fn default_160() -> usize {
    160
}
fn default_240() -> usize {
    240
}

impl Default for PutItemLimits {
    fn default() -> Self {
        Self {
            item_id_max_chars: 160,
            space_max_chars: 240,
            kind_max_chars: 80,
            layer_max_chars: 80,
            made_by_max_chars: 160,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PutItemWords {
    #[serde(default = "default_bad_space")]
    pub bad_space: String,
    #[serde(default = "default_bad_kind")]
    pub bad_kind: String,
    #[serde(default = "default_bad_persistence")]
    pub bad_persistence: String,
    #[serde(default = "default_bad_made_by")]
    pub bad_made_by: String,
}

fn default_bad_space() -> String {
    "space must be a non-empty addressed space (for example screen, window:<app>, canvas:<id>, frame:<id>, or page:<id>).".to_string()
}
fn default_bad_kind() -> String {
    "item_kind must be a non-empty kind name.".to_string()
}
fn default_bad_persistence() -> String {
    "persistence must be one of {modes}.".to_string()
}
fn default_bad_made_by() -> String {
    "made_by must identify the actor placing the item.".to_string()
}

impl Default for PutItemWords {
    fn default() -> Self {
        Self {
            bad_space: default_bad_space(),
            bad_kind: default_bad_kind(),
            bad_persistence: default_bad_persistence(),
            bad_made_by: default_bad_made_by(),
        }
    }
}

/// Open DATA configuration matching `tools/drive-the-screen/read-data/put-item.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PutItemConfig {
    #[serde(default = "default_persistence_modes")]
    pub persistence_modes: Vec<String>,
    #[serde(default = "default_persistence")]
    pub default_persistence: String,
    #[serde(default = "default_layer")]
    pub default_layer: String,
    #[serde(default = "default_space_prefixes")]
    pub space_prefixes: Vec<String>,
    #[serde(default)]
    pub limits: PutItemLimits,
    #[serde(default)]
    pub words: PutItemWords,
    #[serde(default = "default_ephemeral_persistences")]
    pub ephemeral_persistences: Vec<String>,
    #[serde(default = "default_ephemeral_id_prefixes")]
    pub ephemeral_id_prefixes: Vec<String>,
    #[serde(default = "default_ephemeral_ids")]
    pub ephemeral_ids: Vec<String>,
}

fn default_persistence_modes() -> Vec<String> {
    vec![
        "persistent".to_string(),
        "ephemeral".to_string(),
        "until_cleared".to_string(),
    ]
}
fn default_persistence() -> String {
    "persistent".to_string()
}
fn default_layer() -> String {
    "overlay".to_string()
}
fn default_space_prefixes() -> Vec<String> {
    vec![
        "screen".to_string(),
        "window".to_string(),
        "element".to_string(),
        "canvas".to_string(),
        "frame".to_string(),
        "page".to_string(),
        "space".to_string(),
    ]
}
fn default_ephemeral_persistences() -> Vec<String> {
    vec!["ephemeral".to_string(), "session".to_string()]
}
fn default_ephemeral_id_prefixes() -> Vec<String> {
    vec!["tour:".to_string()]
}
fn default_ephemeral_ids() -> Vec<String> {
    vec!["proactive:tour-demo-suggestion".to_string()]
}

impl Default for PutItemConfig {
    fn default() -> Self {
        Self {
            persistence_modes: default_persistence_modes(),
            default_persistence: default_persistence(),
            default_layer: default_layer(),
            space_prefixes: default_space_prefixes(),
            limits: PutItemLimits::default(),
            words: PutItemWords::default(),
            ephemeral_persistences: default_ephemeral_persistences(),
            ephemeral_id_prefixes: default_ephemeral_id_prefixes(),
            ephemeral_ids: default_ephemeral_ids(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct PutRefusal {
    pub code: &'static str,
    pub message: String,
}

impl PutRefusal {
    fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

/// Filter specification for `clear_items` / `list_items` / `filter_by_actors`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ItemFilter {
    #[serde(default)]
    pub item_id: Option<String>,
    #[serde(default)]
    pub space: Option<String>,
    #[serde(default)]
    pub made_by: Option<String>,
    #[serde(default)]
    pub actor_ids: Option<Vec<String>>,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub layer: Option<String>,
    #[serde(default)]
    pub persistence: Option<String>,
    #[serde(default)]
    pub include_unassigned: bool,
}

fn trim_bounded_str(raw: Option<&str>, max_chars: usize) -> String {
    match raw {
        Some(s) => s.trim().chars().take(max_chars).collect(),
        None => String::new(),
    }
}

fn trim_bounded_val(val: Option<&Value>, max_chars: usize) -> String {
    match val.and_then(|v| v.as_str()) {
        Some(s) => s.trim().chars().take(max_chars).collect(),
        None => String::new(),
    }
}

fn field_str<'a>(item: &'a Value, key: &str) -> Option<&'a str> {
    item.as_object()
        .and_then(|m| m.get(key))
        .and_then(|v| v.as_str())
}

fn non_empty_opt(opt: &Option<String>) -> Option<&str> {
    opt.as_deref().filter(|s| !s.is_empty())
}

/// Pure-std UTC ISO-8601 timestamp (`YYYY-MM-DDTHH:MM:SS.mmmZ`, Howard Hinnant civil-from-days).
pub fn now_iso_utc() -> String {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let total_secs = dur.as_secs() as i64;
    let millis = dur.subsec_millis();
    let days = total_secs.div_euclid(86_400);
    let secs_of_day = total_secs.rem_euclid(86_400);
    let hour = secs_of_day / 3600;
    let minute = (secs_of_day % 3600) / 60;
    let second = secs_of_day % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

fn fresh_uuid_like() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let seq = ID_COUNTER.fetch_add(1, Ordering::Relaxed) as u128;
    let pid = std::process::id() as u128;
    let a = (nanos ^ (seq << 64) ^ (pid << 32)).wrapping_mul(0x9e37_79b9_7f4a_7c15_u128);
    let b = a.rotate_left(41) ^ seq.wrapping_mul(0xbf58_476d_1ce4_e5b9_u128);
    format!(
        "{:08x}-{:04x}-4{:03x}-{:04x}-{:012x}",
        (a >> 96) as u32,
        (a >> 80) as u16,
        ((a >> 68) as u16) & 0x0fff,
        (((b >> 48) as u16) & 0x3fff) | 0x8000,
        (b as u64) & 0x0000_ffff_ffff_ffff
    )
}

/// Validates and normalizes an addressed space string (`screen`, `window:Dia`, `canvas:main`, etc.).
pub fn normalize_space_address(raw_space: Option<&str>, cfg: &PutItemConfig) -> Result<String, PutRefusal> {
    let space = trim_bounded_str(raw_space, cfg.limits.space_max_chars);
    if space.is_empty() {
        return Err(PutRefusal::new("bad_space", cfg.words.bad_space.clone()));
    }
    match space.find(':') {
        None => {
            if !cfg.space_prefixes.iter().any(|p| p == &space) {
                return Err(PutRefusal::new("bad_space", cfg.words.bad_space.clone()));
            }
            Ok(space)
        }
        Some(colon) => {
            let prefix = &space[..colon];
            let target = space[colon + 1..].trim();
            if !cfg.space_prefixes.iter().any(|p| p == prefix) || target.is_empty() {
                return Err(PutRefusal::new("bad_space", cfg.words.bad_space.clone()));
            }
            Ok(format!("{prefix}:{target}"))
        }
    }
}

fn value_to_js_string(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Null => "null".to_string(),
        Value::Bool(b) => b.to_string(),
        Value::Number(n) => n.to_string(),
        other => other.to_string(),
    }
}

/// Builds one canonical placed-item record validated against open DATA `PutItemConfig`.
pub fn build_placed_item(
    input: &Value,
    cfg: &PutItemConfig,
    now_iso: Option<&str>,
) -> Result<Value, PutRefusal> {
    let obj = input.as_object();
    let get = |k: &str| obj.and_then(|m| m.get(k));

    let space = normalize_space_address(get("space").and_then(|v| v.as_str()), cfg)?;

    let raw_kind = get("item_kind").or_else(|| get("kind"));
    let kind = trim_bounded_val(raw_kind, cfg.limits.kind_max_chars);
    if kind.is_empty() {
        return Err(PutRefusal::new("bad_kind", cfg.words.bad_kind.clone()));
    }

    let raw_pers = match get("persistence") {
        Some(Value::Null) | None => cfg.default_persistence.as_str(),
        Some(Value::String(s)) => s.as_str(),
        Some(_) => "",
    };
    let mut persistence = trim_bounded_str(Some(raw_pers), 40);
    if persistence.is_empty() {
        persistence = cfg.default_persistence.clone();
    }
    if !cfg.persistence_modes.iter().any(|m| m == &persistence) {
        let modes = cfg.persistence_modes.join(", ");
        return Err(PutRefusal::new(
            "bad_persistence",
            cfg.words.bad_persistence.replace("{modes}", &modes),
        ));
    }

    let made_by = trim_bounded_val(get("made_by"), cfg.limits.made_by_max_chars);
    if made_by.is_empty() {
        return Err(PutRefusal::new("bad_made_by", cfg.words.bad_made_by.clone()));
    }

    let raw_layer = match get("layer") {
        Some(Value::Null) | None => cfg.default_layer.as_str(),
        Some(Value::String(s)) => s.as_str(),
        Some(_) => "",
    };
    let mut layer = trim_bounded_str(Some(raw_layer), cfg.limits.layer_max_chars);
    if layer.is_empty() {
        layer = cfg.default_layer.clone();
    }

    let mut item_id = trim_bounded_val(get("item_id"), cfg.limits.item_id_max_chars);
    if item_id.is_empty() {
        item_id = format!("placed:{kind}:{}", fresh_uuid_like());
    }

    let payload = if let Some(p) = get("payload") {
        p.clone()
    } else if let Some(t) = get("text") {
        serde_json::json!({ "text": value_to_js_string(t) })
    } else {
        Value::Object(Map::new())
    };

    let at = match get("at") {
        Some(Value::Object(m)) => Value::Object(m.clone()),
        _ => Value::Null,
    };

    let placed_at = now_iso
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(now_iso_utc);

    Ok(serde_json::json!({
        "item_id": item_id,
        "space": space,
        "kind": kind,
        "layer": layer,
        "persistence": persistence,
        "made_by": made_by,
        "at": at,
        "payload": payload,
        "placed_at": placed_at,
    }))
}

/// Pure store transition: upserts one placed item by `item_id` (replacing any prior item with same id).
pub fn put_item(
    items: &[Value],
    req: &Value,
    cfg: &PutItemConfig,
    now_iso: Option<&str>,
) -> Result<(Value, Vec<Value>), PutRefusal> {
    let placed = build_placed_item(req, cfg, now_iso)?;
    let placed_id = field_str(&placed, "item_id").unwrap_or("");
    let mut next: Vec<Value> = Vec::with_capacity(items.len() + 1);
    for row in items {
        if field_str(row, "item_id") != Some(placed_id) {
            next.push(row.clone());
        }
    }
    next.push(placed.clone());
    Ok((placed, next))
}

/// Clears placed items matching all supplied non-empty filter fields (or clears all if empty filter).
pub fn clear_items(items: &[Value], filt: &ItemFilter) -> (usize, Vec<Value>) {
    let actors: Option<HashSet<&str>> = filt
        .actor_ids
        .as_ref()
        .filter(|v| !v.is_empty())
        .map(|v| v.iter().map(String::as_str).collect());

    let has_filter = non_empty_opt(&filt.item_id).is_some()
        || non_empty_opt(&filt.space).is_some()
        || non_empty_opt(&filt.made_by).is_some()
        || non_empty_opt(&filt.layer).is_some()
        || non_empty_opt(&filt.persistence).is_some()
        || non_empty_opt(&filt.kind).is_some()
        || actors.is_some();

    if !has_filter {
        return (items.len(), Vec::new());
    }

    let kept: Vec<Value> = items
        .iter()
        .filter(|row| {
            let matches = non_empty_opt(&filt.item_id)
                .map_or(true, |v| field_str(row, "item_id") == Some(v))
                && non_empty_opt(&filt.space)
                    .map_or(true, |v| field_str(row, "space") == Some(v))
                && non_empty_opt(&filt.made_by)
                    .map_or(true, |v| field_str(row, "made_by") == Some(v))
                && non_empty_opt(&filt.layer)
                    .map_or(true, |v| field_str(row, "layer") == Some(v))
                && non_empty_opt(&filt.persistence)
                    .map_or(true, |v| field_str(row, "persistence") == Some(v))
                && non_empty_opt(&filt.kind)
                    .map_or(true, |v| field_str(row, "kind") == Some(v))
                && actors.as_ref().map_or(true, |set| {
                    field_str(row, "made_by").map_or(false, |m| set.contains(m))
                });
            !matches
        })
        .cloned()
        .collect();

    let removed = items.len().saturating_sub(kept.len());
    (removed, kept)
}

/// Lists placed items matching optional `space`, `made_by`, `actor_ids`, `kind`, `layer`, `persistence`, `item_id`.
pub fn list_items(items: &[Value], filt: &ItemFilter) -> Vec<Value> {
    let actors: Option<HashSet<&str>> = filt
        .actor_ids
        .as_ref()
        .filter(|v| !v.is_empty())
        .map(|v| v.iter().map(String::as_str).collect());

    items
        .iter()
        .filter(|row| {
            non_empty_opt(&filt.item_id).map_or(true, |v| field_str(row, "item_id") == Some(v))
                && non_empty_opt(&filt.space).map_or(true, |v| field_str(row, "space") == Some(v))
                && non_empty_opt(&filt.made_by)
                    .map_or(true, |v| field_str(row, "made_by") == Some(v))
                && actors.as_ref().map_or(true, |set| {
                    field_str(row, "made_by").map_or(false, |m| set.contains(m))
                })
                && non_empty_opt(&filt.kind).map_or(true, |v| field_str(row, "kind") == Some(v))
                && non_empty_opt(&filt.layer).map_or(true, |v| field_str(row, "layer") == Some(v))
                && non_empty_opt(&filt.persistence)
                    .map_or(true, |v| field_str(row, "persistence") == Some(v))
        })
        .cloned()
        .collect()
}

/// Filters placed items/surfaces by an open set of `actor_ids` (matching `made_by` or `actor_id`).
pub fn filter_by_actors(
    items: &[Value],
    actor_ids: &[String],
    include_unassigned: bool,
) -> Vec<Value> {
    if actor_ids.is_empty() {
        return items.to_vec();
    }
    let allowed: HashSet<&str> = actor_ids
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    if allowed.is_empty() {
        return items.to_vec();
    }
    items
        .iter()
        .filter(|row| {
            let actor = field_str(row, "made_by")
                .or_else(|| field_str(row, "actor_id"))
                .map(str::trim)
                .filter(|s| !s.is_empty());
            match actor {
                Some(a) => allowed.contains(a),
                None => include_unassigned,
            }
        })
        .cloned()
        .collect()
}

/// Returns true when an item is ephemeral/session or matches open DATA ephemeral/tour pruning rules.
pub fn is_ephemeral_or_tour(item: &Value, cfg: &PutItemConfig) -> bool {
    let Some(obj) = item.as_object() else {
        return false;
    };
    let persistence = obj
        .get("persistence")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_lowercase();
    if !persistence.is_empty()
        && cfg
            .ephemeral_persistences
            .iter()
            .any(|p| p.eq_ignore_ascii_case(&persistence))
    {
        return true;
    }
    let item_id = obj.get("item_id").and_then(|v| v.as_str()).unwrap_or("");
    if cfg
        .ephemeral_id_prefixes
        .iter()
        .any(|prefix| !prefix.is_empty() && item_id.starts_with(prefix))
    {
        return true;
    }
    cfg.ephemeral_ids.iter().any(|id| id == item_id)
}

/// Drops ephemeral/session/tour items according to open DATA `PutItemConfig`.
pub fn prune_ephemeral(items: &[Value], cfg: &PutItemConfig) -> Vec<Value> {
    items
        .iter()
        .filter(|it| !is_ephemeral_or_tour(it, cfg))
        .cloned()
        .collect()
}

/// Persists placed items into a durable `record:screen-board` payload.
pub fn export_board(
    items: &[Value],
    meta: &Value,
    cfg: &PutItemConfig,
    now_iso: Option<&str>,
) -> Result<Value, PutRefusal> {
    let obj = meta.as_object();
    let get = |k: &str| obj.and_then(|m| m.get(k));

    let made_by = trim_bounded_val(get("made_by"), cfg.limits.made_by_max_chars);
    if made_by.is_empty() {
        return Err(PutRefusal::new("bad_made_by", cfg.words.bad_made_by.clone()));
    }
    let space = match get("space").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        Some(s) => normalize_space_address(Some(s), cfg)?,
        None => "screen".to_string(),
    };
    let mut title = trim_bounded_val(get("title"), 160);
    if title.is_empty() {
        title = "Saved screen board".to_string();
    }
    let mut board_id = trim_bounded_val(get("board_id"), cfg.limits.item_id_max_chars);
    if board_id.is_empty() {
        board_id = format!("record:screen-board:{}", fresh_uuid_like());
    }
    let filt: ItemFilter = get("filter")
        .and_then(|v| serde_json::from_value(v.clone()).ok())
        .unwrap_or_default();
    let filtered = list_items(items, &filt);
    let persisted: Vec<Value> = filtered
        .into_iter()
        .map(|mut row| {
            if let Some(m) = row.as_object_mut() {
                m.insert(
                    "persistence".to_string(),
                    Value::String("persistent".to_string()),
                );
            }
            row
        })
        .collect();
    let saved_at = now_iso
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(now_iso_utc);

    Ok(serde_json::json!({
        "id": board_id,
        "type": "record:screen-board",
        "title": title,
        "space": space,
        "made_by": made_by,
        "saved_at": saved_at,
        "items": persisted,
    }))
}

/// Restores a kept `record:screen-board` back into validated canonical placed items.
pub fn restore_board(
    board: &Value,
    cfg: &PutItemConfig,
    override_space: Option<&str>,
    now_iso: Option<&str>,
) -> Result<Vec<Value>, PutRefusal> {
    let Some(obj) = board.as_object() else {
        return Err(PutRefusal::new(
            "bad_board",
            "board must be a record:screen-board with an items array.",
        ));
    };
    let is_valid_type = obj.get("type").and_then(|v| v.as_str()) == Some("record:screen-board");
    let Some(rows) = obj.get("items").and_then(|v| v.as_array()) else {
        return Err(PutRefusal::new(
            "bad_board",
            "board must be a record:screen-board with an items array.",
        ));
    };
    if !is_valid_type {
        return Err(PutRefusal::new(
            "bad_board",
            "board must be a record:screen-board with an items array.",
        ));
    }

    let board_space = obj.get("space").cloned();
    let board_made_by = obj.get("made_by").cloned();
    let mut restored = Vec::with_capacity(rows.len());

    for row in rows {
        let row_obj = row.as_object();
        let mut req = Map::new();
        if let Some(v) = row_obj.and_then(|m| m.get("item_id")) {
            req.insert("item_id".to_string(), v.clone());
        }
        if let Some(sp) = override_space {
            req.insert("space".to_string(), Value::String(sp.to_string()));
        } else if let Some(v) = row_obj
            .and_then(|m| m.get("space"))
            .filter(|v| !v.is_null())
            .cloned()
            .or_else(|| board_space.clone())
        {
            req.insert("space".to_string(), v);
        }
        if let Some(v) = row_obj
            .and_then(|m| m.get("kind").or_else(|| m.get("item_kind")))
        {
            req.insert("item_kind".to_string(), v.clone());
        }
        if let Some(v) = row_obj.and_then(|m| m.get("layer")) {
            req.insert("layer".to_string(), v.clone());
        }
        let pers = row_obj
            .and_then(|m| m.get("persistence"))
            .filter(|v| !v.is_null())
            .cloned()
            .unwrap_or_else(|| Value::String("persistent".to_string()));
        req.insert("persistence".to_string(), pers);
        if let Some(v) = row_obj
            .and_then(|m| m.get("made_by"))
            .filter(|v| !v.is_null())
            .cloned()
            .or_else(|| board_made_by.clone())
        {
            req.insert("made_by".to_string(), v);
        }
        if let Some(v) = row_obj.and_then(|m| m.get("at")) {
            req.insert("at".to_string(), v.clone());
        }
        if let Some(v) = row_obj.and_then(|m| m.get("payload")) {
            req.insert("payload".to_string(), v.clone());
        }
        restored.push(build_placed_item(&Value::Object(req), cfg, now_iso)?);
    }

    Ok(restored)
}

// ------------------------------------------------------------------ JSON FFI Op Dispatcher

#[derive(Debug, Deserialize)]
struct PlacedItemsOpRequest {
    op: String,
    #[serde(default)]
    items: Vec<Value>,
    #[serde(default)]
    arg: Value,
    #[serde(default)]
    config: Option<PutItemConfig>,
    #[serde(default)]
    now_iso: Option<String>,
}

/// JSON dispatcher backing C ABI `placed_items_op_json`.
pub fn handle_placed_items_op_json(raw: &str) -> Value {
    let t0 = Instant::now();
    let req: PlacedItemsOpRequest = match serde_json::from_str(raw) {
        Ok(r) => r,
        Err(e) => {
            return serde_json::json!({
                "ok": false,
                "code": "invalid_json",
                "error": format!("invalid placed_items request: {e}"),
            })
        }
    };
    let cfg = req.config.unwrap_or_default();
    let now = req.now_iso.as_deref();

    let mut out = match req.op.as_str() {
        "put" | "put_item" => match put_item(&req.items, &req.arg, &cfg, now) {
            Ok((placed, next)) => serde_json::json!({
                "ok": true,
                "placed": placed,
                "items": next,
            }),
            Err(r) => serde_json::json!({
                "ok": false,
                "code": r.code,
                "error": r.message,
            }),
        },
        "clear" | "clear_items" => {
            let filt: ItemFilter = serde_json::from_value(req.arg).unwrap_or_default();
            let (removed, next) = clear_items(&req.items, &filt);
            serde_json::json!({
                "ok": true,
                "removed": removed,
                "items": next,
            })
        }
        "list" | "list_items" => {
            let filt: ItemFilter = serde_json::from_value(req.arg).unwrap_or_default();
            let matched = list_items(&req.items, &filt);
            serde_json::json!({
                "ok": true,
                "items": matched,
            })
        }
        "filter_by_actors" => {
            let filt: ItemFilter = serde_json::from_value(req.arg).unwrap_or_default();
            let actors = filt.actor_ids.unwrap_or_default();
            let matched = filter_by_actors(&req.items, &actors, filt.include_unassigned);
            let kept_ids: Vec<String> = matched
                .iter()
                .filter_map(|it| field_str(it, "item_id").map(str::to_string))
                .collect();
            serde_json::json!({
                "ok": true,
                "items": matched,
                "kept_ids": kept_ids,
            })
        }
        "export_board" => match export_board(&req.items, &req.arg, &cfg, now) {
            Ok(board) => serde_json::json!({
                "ok": true,
                "board": board,
            }),
            Err(r) => serde_json::json!({
                "ok": false,
                "code": r.code,
                "error": r.message,
            }),
        },
        "restore_board" => {
            let override_space = req
                .arg
                .as_object()
                .and_then(|m| m.get("override_space"))
                .and_then(|v| v.as_str());
            match restore_board(&req.arg, &cfg, override_space, now) {
                Ok(items) => serde_json::json!({
                    "ok": true,
                    "items": items,
                }),
                Err(r) => serde_json::json!({
                    "ok": false,
                    "code": r.code,
                    "error": r.message,
                }),
            }
        }
        "is_ephemeral_or_tour" => serde_json::json!({
            "ok": true,
            "ephemeral": is_ephemeral_or_tour(&req.arg, &cfg),
        }),
        "prune_ephemeral" => {
            let kept = prune_ephemeral(&req.items, &cfg);
            let removed = req.items.len().saturating_sub(kept.len());
            serde_json::json!({
                "ok": true,
                "removed": removed,
                "items": kept,
            })
        }
        other => serde_json::json!({
            "ok": false,
            "code": "unknown_op",
            "error": format!("unknown op: {other}"),
        }),
    };

    if let Some(obj) = out.as_object_mut() {
        obj.insert(
            "elapsed_us".to_string(),
            Value::from(t0.elapsed().as_micros() as u64),
        );
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn put_upsert_list_filter_clear_and_refusal() {
        let cfg = PutItemConfig::default();
        let (p1, items) = put_item(
            &[],
            &serde_json::json!({
                "space": "screen",
                "item_kind": "text",
                "item_id": "note-1",
                "text": "Hello Rust",
                "persistence": "persistent",
                "made_by": "ai:neon",
                "at": { "x": 10, "y": 20 }
            }),
            &cfg,
            Some("2026-12-20T00:00:00.000Z"),
        )
        .expect("put1");
        assert_eq!(p1["item_id"], "note-1");
        assert_eq!(p1["payload"]["text"], "Hello Rust");
        assert_eq!(items.len(), 1);

        // Upsert replaces same item_id
        let (_, items) = put_item(
            &items,
            &serde_json::json!({
                "space": "window:Dia",
                "item_kind": "card",
                "item_id": "note-1",
                "text": "Updated",
                "made_by": "ai:neon"
            }),
            &cfg,
            None,
        )
        .expect("upsert");
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["space"], "window:Dia");
        assert_eq!(items[0]["payload"]["text"], "Updated");

        // Second actor
        let (_, items) = put_item(
            &items,
            &serde_json::json!({
                "space": "screen",
                "item_kind": "badge",
                "item_id": "w1",
                "made_by": "ai:worker-1"
            }),
            &cfg,
            None,
        )
        .expect("put2");
        assert_eq!(items.len(), 2);

        // filter_by_actors
        let only_w1 = filter_by_actors(&items, &["ai:worker-1".to_string()], false);
        assert_eq!(only_w1.len(), 1);
        assert_eq!(only_w1[0]["item_id"], "w1");

        // Invalid persistence fails closed
        let err = put_item(
            &items,
            &serde_json::json!({
                "space": "screen",
                "item_kind": "text",
                "persistence": "magic_never",
                "made_by": "ai:neon"
            }),
            &cfg,
            None,
        )
        .unwrap_err();
        assert_eq!(err.code, "bad_persistence");

        // Clear one
        let (removed, remaining) = clear_items(
            &items,
            &ItemFilter {
                item_id: Some("note-1".to_string()),
                ..Default::default()
            },
        );
        assert_eq!(removed, 1);
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0]["item_id"], "w1");
    }

    #[test]
    fn board_export_restore_and_ephemeral_prune() {
        let cfg = PutItemConfig::default();
        let (_, items) = put_item(
            &[],
            &serde_json::json!({
                "space": "screen",
                "item_kind": "text",
                "item_id": "tour:active",
                "persistence": "persistent",
                "made_by": "xdive-guide"
            }),
            &cfg,
            None,
        )
        .unwrap();
        let (_, items) = put_item(
            &items,
            &serde_json::json!({
                "space": "screen",
                "item_kind": "text",
                "item_id": "user:keep",
                "text": "Keep me",
                "persistence": "persistent",
                "made_by": "person"
            }),
            &cfg,
            None,
        )
        .unwrap();

        let kept = prune_ephemeral(&items, &cfg);
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0]["item_id"], "user:keep");

        let board = export_board(
            &kept,
            &serde_json::json!({"board_id": "xdive-screen-board", "made_by": "xdive"}),
            &cfg,
            None,
        )
        .unwrap();
        assert_eq!(board["type"], "record:screen-board");

        let restored = restore_board(&board, &cfg, None, None).unwrap();
        assert_eq!(restored.len(), 1);
        assert_eq!(restored[0]["item_id"], "user:keep");
        assert_eq!(restored[0]["payload"]["text"], "Keep me");
    }
}
