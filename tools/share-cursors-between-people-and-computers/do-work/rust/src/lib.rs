//! Native arm64 engine for `tools/share-cursors-between-people-and-computers`:
//! - Zero-copy BLAKE3 content identity (`1f:<blake3-hex>`)
//! - Fail-closed ACL & join-row admission (`member_now`)
//! - Multi-actor / multi-space / multi-layer / kind / hidden / expiry lens filtering (`filter_layers`)
//! - Conflict-safe Last-Writer-Wins (LWW) snapshot verification & merge
//! - Multi-cursor state algebra (CRC32 palette hash, liveness window, held-AI lock, nearest cursor)
//!
//! Every role, state, join rule, live threshold, and palette color is read from DATA
//! (`read-data/space-layer-policy.json`).

pub mod collaboration;
pub mod dexter_lane;
pub mod gesture_tracker;
pub mod multimodal_fsm;
pub mod perception_error;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, HashSet};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::slice;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LayerDefaults {
    #[serde(default = "default_true")]
    pub visible: bool,
    #[serde(default = "default_opacity")]
    pub opacity: f64,
    #[serde(default = "default_blend_mode")]
    pub blend_mode: String,
    #[serde(default)]
    pub locked: bool,
    #[serde(default)]
    pub selected: bool,
    #[serde(default)]
    pub look_ref: Option<String>,
}

impl Default for LayerDefaults {
    fn default() -> Self {
        Self {
            visible: true,
            opacity: 1.0,
            blend_mode: "normal".to_string(),
            locked: false,
            selected: false,
            look_ref: None,
        }
    }
}

fn default_opacity() -> f64 {
    1.0
}

fn default_blend_mode() -> String {
    "normal".to_string()
}

fn default_opacity_range() -> [f64; 2] {
    [0.0, 1.0]
}

fn default_priority_actor_kinds() -> Vec<String> {
    vec!["person".to_string()]
}

fn default_yield_actor_kinds() -> Vec<String> {
    vec!["ai".to_string()]
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpaceLayerPolicy {
    pub snapshot_kind: String,
    pub identity_prefix: String,
    pub read_only_roles: Vec<String>,
    pub write_roles: Vec<String>,
    #[serde(default)]
    pub role_aliases: BTreeMap<String, String>,
    pub valid_states: Vec<String>,
    pub known_join_keys: Vec<String>,
    pub cursor_live_s: f64,
    #[serde(default)]
    pub infinite_palette: bool,
    #[serde(default = "default_priority_actor_kinds")]
    pub priority_actor_kinds: Vec<String>,
    #[serde(default = "default_yield_actor_kinds")]
    pub yield_actor_kinds: Vec<String>,
    pub cursor_palette: Vec<String>,
    #[serde(default)]
    pub layer_defaults: LayerDefaults,
    #[serde(default)]
    pub blend_modes: Vec<String>,
    #[serde(default)]
    pub select_modes: Vec<String>,
    #[serde(default = "default_opacity_range")]
    pub opacity_range: [f64; 2],
}

/// Canonical `1f:<blake3-hex>` identity.
pub fn compute_identity(data: &[u8], prefix: &str) -> String {
    let hex = blake3::hash(data).to_hex();
    format!("{prefix}{hex}")
}

/// Convert HSL (hue in degrees 0..360, sat 0..1, light 0..1) into `#RRGGBB`.
fn hsl_to_hex(hue_deg: f64, sat: f64, light: f64) -> String {
    let h = ((hue_deg % 360.0) + 360.0) % 360.0;
    let c = (1.0 - (2.0 * light - 1.0).abs()) * sat;
    let x = c * (1.0 - (((h / 60.0) % 2.0) - 1.0).abs());
    let m = light - c / 2.0;
    let (r1, g1, b1) = if h < 60.0 {
        (c, x, 0.0)
    } else if h < 120.0 {
        (x, c, 0.0)
    } else if h < 180.0 {
        (0.0, c, x)
    } else if h < 240.0 {
        (0.0, x, c)
    } else if h < 300.0 {
        (x, 0.0, c)
    } else {
        (c, 0.0, x)
    };
    let r = ((r1 + m).clamp(0.0, 1.0) * 255.0).round() as u8;
    let g = ((g1 + m).clamp(0.0, 1.0) * 255.0).round() as u8;
    let b = ((b1 + m).clamp(0.0, 1.0) * 255.0).round() as u8;
    format!("#{r:02X}{g:02X}{b:02X}")
}

/// Deterministic infinite cursor colour using BLAKE3 hash + golden-angle HSL spacing.
/// Supports arbitrary unbounded cursor counts without saturating a small fixed palette.
pub fn infinite_cursor_colour(key: &str, ordinal: usize) -> String {
    let digest = blake3::hash(key.as_bytes());
    let b = digest.as_bytes();
    let seed = u64::from_le_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]);
    // Golden-angle hue stepping + hash jitter yields visually distinct, deterministic colours
    const GOLDEN_ANGLE: f64 = 137.507_764_050_037_85;
    let hue = ((ordinal as f64) * GOLDEN_ANGLE + ((seed % 36000) as f64) / 100.0) % 360.0;
    let sat = 0.62 + (((seed >> 16) % 26) as f64) / 100.0; // 0.62..0.87
    let light = 0.42 + (((seed >> 24) % 18) as f64) / 100.0; // 0.42..0.59
    hsl_to_hex(hue, sat, light)
}

/// Deterministic CRC32 cursor colour lookup from DATA palette.
pub fn cursor_colour(key: &str, palette: &[String]) -> String {
    if palette.is_empty() {
        return infinite_cursor_colour(key, 0);
    }
    let crc = crc32fast::hash(key.as_bytes()) as usize;
    palette[crc % palette.len()].clone()
}

// ---------------------------------------------------------------------------
// 1. Fail-closed ACL (`member_now`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub struct MemberNowRequest {
    pub policy: SpaceLayerPolicy,
    pub space_id: String,
    pub actor_id: String,
    pub role: String,
    pub state: String,
    #[serde(default = "default_true")]
    pub invited: bool,
    #[serde(default)]
    pub held_access: Vec<String>,
    #[serde(default)]
    pub revoked_at: Option<f64>,
    #[serde(default)]
    pub expires_at: Option<f64>,
    pub now: f64,
    #[serde(default)]
    pub space_owner: Option<String>,
    #[serde(default)]
    pub space_join_rows: Option<Vec<Map<String, Value>>>,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize)]
pub struct MemberNowResponse {
    pub ok: bool,
    pub is_member: bool,
    pub state: String,
    pub reason: Option<String>,
    pub can_read: bool,
    pub can_write: bool,
}

fn normalize_role(role: &str, aliases: &BTreeMap<String, String>) -> String {
    let low = role.trim().to_ascii_lowercase();
    if let Some(mapped) = aliases.get(&low) {
        return mapped.clone();
    }
    low
}

fn evaluate_join_rows(
    join_rows: &[Map<String, Value>],
    known_keys: &[String],
    invited: bool,
    held_access: &[String],
) -> (bool, Option<String>) {
    if join_rows.is_empty() {
        return if invited {
            (true, Some("invited".to_string()))
        } else {
            (false, None)
        };
    }
    let held_set: HashSet<&str> = held_access.iter().map(|s| s.as_str()).collect();
    for row in join_rows {
        let active: Vec<(&String, &Value)> = row
            .iter()
            .filter(|(_, v)| !v.is_null() && **v != Value::Bool(false))
            .collect();
        if active.len() != 1 {
            continue;
        }
        let (key, val) = active[0];
        if !known_keys.iter().any(|k| k == key) {
            continue;
        }
        if key == "free" && *val == Value::Bool(true) {
            return (true, Some("free".to_string()));
        }
        if key == "invited" && *val == Value::Bool(true) && invited {
            return (true, Some("invited".to_string()));
        }
        if key == "access" {
            if let Some(s) = val.as_str() {
                if !s.trim().is_empty() && held_set.contains(s) {
                    return (true, Some(format!("access:{s}")));
                }
            }
        }
    }
    (false, None)
}

pub fn eval_member_now(req: &MemberNowRequest) -> MemberNowResponse {
    let state = req.state.trim().to_ascii_lowercase();
    let role = normalize_role(&req.role, &req.policy.role_aliases);
    let is_write_role = req.policy.write_roles.iter().any(|r| r == &role);
    let is_valid_role = is_write_role || req.policy.read_only_roles.iter().any(|r| r == &role);

    let refuse = |st: &str, msg: String| MemberNowResponse {
        ok: true,
        is_member: false,
        state: st.to_string(),
        reason: Some(msg),
        can_read: false,
        can_write: false,
    };

    if state == "left" {
        return refuse("left", format!("{} left space {}", req.actor_id, req.space_id));
    }
    if state == "removed" || state == "revoked" {
        return refuse(
            &state,
            format!("{} was removed from space {}", req.actor_id, req.space_id),
        );
    }
    if state != "member" {
        return refuse(
            "none",
            format!("{} is not an active member of space {}", req.actor_id, req.space_id),
        );
    }
    if let Some(rev) = req.revoked_at {
        if rev <= req.now {
            return refuse(
                "revoked",
                format!("{} grant was revoked for space {}", req.actor_id, req.space_id),
            );
        }
    }
    if let Some(exp) = req.expires_at {
        if exp <= req.now {
            return refuse(
                "lapsed",
                format!("{} grant expired for space {}", req.actor_id, req.space_id),
            );
        }
    }
    if !is_valid_role {
        return refuse("none", format!("unknown role {:?} refused (fail-closed)", role));
    }

    let is_owner = role == "owner"
        || req
            .space_owner
            .as_deref()
            .map(|o| o == req.actor_id)
            .unwrap_or(false);
    if !is_owner {
        if let Some(ref join_rows) = req.space_join_rows {
            let (admitted, _) = evaluate_join_rows(
                join_rows,
                &req.policy.known_join_keys,
                req.invited,
                &req.held_access,
            );
            if !admitted {
                return refuse(
                    "lapsed",
                    format!(
                        "{} no longer satisfies join rules for space {}",
                        req.actor_id, req.space_id
                    ),
                );
            }
        }
    }

    MemberNowResponse {
        ok: true,
        is_member: true,
        state: "member".to_string(),
        reason: None,
        can_read: is_valid_role,
        can_write: is_write_role,
    }
}

// ---------------------------------------------------------------------------
// 2. Multi-actor Lens Filter (`filter_layers`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub struct FilterLayersRequest {
    pub items: Vec<Map<String, Value>>,
    #[serde(default)]
    pub actor_ids: Option<Vec<String>>,
    #[serde(default)]
    pub space_ids: Option<Vec<String>>,
    #[serde(default)]
    pub layer_ids: Option<Vec<String>>,
    #[serde(default)]
    pub kinds: Option<Vec<String>>,
    #[serde(default)]
    pub include_hidden: bool,
    #[serde(default)]
    pub include_expired: bool,
    #[serde(default)]
    pub include_deleted: bool,
    #[serde(default)]
    pub created_after: Option<f64>,
    #[serde(default)]
    pub created_before: Option<f64>,
    pub now: f64,
}

#[derive(Debug, Clone, Serialize)]
pub struct FilterLayersResponse {
    pub ok: bool,
    pub kept_indices: Vec<usize>,
    pub count: usize,
    pub time_filtered: bool,
}

pub fn eval_filter_layers(req: &FilterLayersRequest) -> FilterLayersResponse {
    let actor_set: Option<HashSet<&str>> = req
        .actor_ids
        .as_ref()
        .map(|v| v.iter().map(|s| s.as_str()).collect());
    let space_set: Option<HashSet<&str>> = req
        .space_ids
        .as_ref()
        .map(|v| v.iter().map(|s| s.as_str()).collect());
    let layer_set: Option<HashSet<&str>> = req
        .layer_ids
        .as_ref()
        .map(|v| v.iter().map(|s| s.as_str()).collect());
    let kind_set: Option<HashSet<&str>> = req
        .kinds
        .as_ref()
        .map(|v| v.iter().map(|s| s.as_str()).collect());

    let mut kept_indices = Vec::with_capacity(req.items.len());

    for (idx, item) in req.items.iter().enumerate() {
        if !req.include_deleted && item.get("deleted").and_then(|v| v.as_bool()).unwrap_or(false) {
            continue;
        }
        if !req.include_hidden && item.get("hidden").and_then(|v| v.as_bool()).unwrap_or(false) {
            continue;
        }
        if !req.include_expired {
            if let Some(exp) = item.get("expires_at").and_then(|v| v.as_f64()) {
                if exp <= req.now {
                    continue;
                }
            }
        }
        if req.created_after.is_some() || req.created_before.is_some() {
            let item_ts = item
                .get("created_at")
                .and_then(|v| v.as_f64())
                .or_else(|| item.get("updated_at").and_then(|v| v.as_f64()));
            if let Some(ca) = req.created_after {
                match item_ts {
                    Some(ts) if ts >= ca => {}
                    _ => continue,
                }
            }
            if let Some(cb) = req.created_before {
                match item_ts {
                    Some(ts) if ts <= cb => {}
                    _ => continue,
                }
            }
        }
        if let Some(ref ss) = space_set {
            let sid = item.get("space_id").and_then(|v| v.as_str()).unwrap_or("");
            if !ss.contains(sid) {
                continue;
            }
        }
        if let Some(ref ls) = layer_set {
            let lid = item.get("layer_id").and_then(|v| v.as_str()).unwrap_or("");
            if !ls.contains(lid) {
                continue;
            }
        }
        if let Some(ref ks) = kind_set {
            let k = item.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            if !ks.contains(k) {
                continue;
            }
        }
        if let Some(ref aset) = actor_set {
            let aid = item.get("actor_id").and_then(|v| v.as_str()).unwrap_or("");
            let mb = item.get("made_by").and_then(|v| v.as_str()).unwrap_or("");
            if !aset.contains(aid) && !aset.contains(mb) {
                continue;
            }
        }
        kept_indices.push(idx);
    }

    let count = kept_indices.len();
    FilterLayersResponse {
        ok: true,
        kept_indices,
        count,
        time_filtered: true,
    }
}

// ---------------------------------------------------------------------------
// 3. BLAKE3 Verified LWW Snapshot Merge
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub struct LwwMergeRequest {
    pub policy: SpaceLayerPolicy,
    pub claimed_identity: String,
    pub payload: String,
    #[serde(default)]
    pub existing: Vec<Map<String, Value>>,
    #[serde(default)]
    pub writable_actors: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct LwwMergeResponse {
    pub ok: bool,
    pub space_id: String,
    pub identity: String,
    pub applied: usize,
    pub skipped_older: usize,
    pub rejected_unauthorized: usize,
    pub winning_items: Vec<Map<String, Value>>,
}

fn item_key(item: &Map<String, Value>) -> Option<(String, String, String)> {
    Some((
        item.get("space_id")?.as_str()?.to_string(),
        item.get("layer_id")?.as_str()?.to_string(),
        item.get("item_id")?.as_str()?.to_string(),
    ))
}

fn lww_tuple(item: &Map<String, Value>) -> (f64, i64, String, String) {
    let ts = item.get("updated_at").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let ver = item.get("version").and_then(|v| v.as_i64()).unwrap_or(1);
    let comp = item
        .get("computer")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let mb = item
        .get("made_by")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    (ts, ver, comp, mb)
}

fn lww_gt(a: &(f64, i64, String, String), b: &(f64, i64, String, String)) -> bool {
    match a.0.total_cmp(&b.0) {
        std::cmp::Ordering::Greater => true,
        std::cmp::Ordering::Less => false,
        std::cmp::Ordering::Equal => (a.1, &a.2, &a.3) > (b.1, &b.2, &b.3),
    }
}

pub fn merge_verified_snapshot(req: &LwwMergeRequest) -> Result<LwwMergeResponse, String> {
    let computed = compute_identity(req.payload.as_bytes(), &req.policy.identity_prefix);
    if computed != req.claimed_identity {
        return Err(format!(
            "BLAKE3 identity mismatch: claimed {} != computed {}",
            req.claimed_identity, computed
        ));
    }
    let doc: Value =
        serde_json::from_str(&req.payload).map_err(|e| format!("invalid snapshot json: {e}"))?;
    let kind = doc.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    if kind != req.policy.snapshot_kind {
        return Err(format!(
            "unexpected snapshot kind {kind:?} (expected {:?})",
            req.policy.snapshot_kind
        ));
    }
    let space_id = doc
        .get("space_id")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "snapshot missing space_id".to_string())?
        .to_string();

    let writable: HashSet<&str> = req.writable_actors.iter().map(|s| s.as_str()).collect();
    let mut state: BTreeMap<(String, String, String), Map<String, Value>> = BTreeMap::new();
    for item in &req.existing {
        if let Some(k) = item_key(item) {
            state.insert(k, item.clone());
        }
    }

    let mut applied = 0usize;
    let mut skipped_older = 0usize;
    let mut rejected_unauthorized = 0usize;
    let mut winning_items = Vec::new();

    if let Some(items) = doc.get("items").and_then(|v| v.as_array()) {
        for raw_item in items {
            let Some(obj) = raw_item.as_object() else {
                continue;
            };
            let aid = obj.get("actor_id").and_then(|v| v.as_str()).unwrap_or("");
            if !writable.contains(aid) {
                rejected_unauthorized += 1;
                continue;
            }
            let Some(k) = item_key(obj) else {
                continue;
            };
            let inc_ord = lww_tuple(obj);
            let wins = match state.get(&k) {
                None => true,
                Some(prev) => lww_gt(&inc_ord, &lww_tuple(prev)),
            };
            if wins {
                state.insert(k, obj.clone());
                winning_items.push(obj.clone());
                applied += 1;
            } else {
                skipped_older += 1;
            }
        }
    }

    Ok(LwwMergeResponse {
        ok: true,
        space_id,
        identity: computed,
        applied,
        skipped_older,
        rejected_unauthorized,
        winning_items,
    })
}

// ---------------------------------------------------------------------------
// 4. Multi-Cursor State Algebra
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub struct CursorRowInput {
    pub id: String,
    pub actor: String,
    pub actor_kind: String,
    pub computer: String,
    #[serde(default)]
    pub x: Option<f64>,
    #[serde(default)]
    pub y: Option<f64>,
    #[serde(default)]
    pub held_by: Option<String>,
    pub updated_at: f64,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CursorAlgebraRequest {
    pub policy: SpaceLayerPolicy,
    pub now: f64,
    pub local_computer: String,
    #[serde(default)]
    pub colour_key: Option<String>,
    #[serde(default)]
    pub rows: Vec<CursorRowInput>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CursorAlgebraResponse {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub colour: Option<String>,
    pub live_ids: Vec<String>,
    pub stale_ids: Vec<String>,
    pub live_count: usize,
    pub stale_count: usize,
    pub person_holds_ai: bool,
    pub newest_local_person_id: Option<String>,
    pub actor_counts: BTreeMap<String, usize>,
    pub computer_counts: BTreeMap<String, usize>,
    pub held_by_map: BTreeMap<String, String>,
    pub newest_local_by_kind: BTreeMap<String, String>,
    pub resolved_colours: BTreeMap<String, String>,
}

pub fn eval_cursor_algebra(req: &CursorAlgebraRequest) -> CursorAlgebraResponse {
    let colour = req
        .colour_key
        .as_deref()
        .map(|k| cursor_colour(k, &req.policy.cursor_palette));

    let priority_kinds: HashSet<&str> = req
        .policy
        .priority_actor_kinds
        .iter()
        .map(|s| s.as_str())
        .collect();
    let yield_kinds: HashSet<&str> = req
        .policy
        .yield_actor_kinds
        .iter()
        .map(|s| s.as_str())
        .collect();

    let mut live_ids = Vec::new();
    let mut stale_ids = Vec::new();
    let mut person_holds_ai = false;
    let mut best_priority: Option<(f64, String)> = None;
    let mut best_by_kind: BTreeMap<String, (f64, String)> = BTreeMap::new();
    let mut actor_counts: BTreeMap<String, usize> = BTreeMap::new();
    let mut computer_counts: BTreeMap<String, usize> = BTreeMap::new();
    let mut held_by_map: BTreeMap<String, String> = BTreeMap::new();
    let mut resolved_colours: BTreeMap<String, String> = BTreeMap::new();
    let mut used_colours: HashSet<String> = HashSet::new();

    for row in &req.rows {
        let age_s = ((req.now - row.updated_at) * 1000.0).round() / 1000.0;
        let is_live = age_s <= req.policy.cursor_live_s;
        if is_live {
            let ordinal = live_ids.len();
            live_ids.push(row.id.clone());
            *actor_counts.entry(row.actor.clone()).or_insert(0) += 1;
            *computer_counts.entry(row.computer.clone()).or_insert(0) += 1;

            // Deterministic collision-free colour assignment for infinite concurrent cursors:
            // Try DATA palette first, then seamlessly extend via golden-angle infinite HSL when exhausted.
            let mut chosen = cursor_colour(&row.id, &req.policy.cursor_palette);
            if req.policy.infinite_palette && (chosen.is_empty() || used_colours.contains(&chosen)) {
                let mut step = ordinal;
                loop {
                    let cand = infinite_cursor_colour(&row.id, step);
                    if !used_colours.contains(&cand) || step > ordinal + 16 {
                        chosen = cand;
                        break;
                    }
                    step += 1;
                }
            }
            used_colours.insert(chosen.clone());
            resolved_colours.insert(row.id.clone(), chosen);

            if let Some(holder) = row.held_by.as_deref().filter(|s| !s.is_empty()) {
                held_by_map.insert(row.id.clone(), holder.to_string());
                if yield_kinds.contains(row.actor_kind.as_str()) {
                    person_holds_ai = true;
                }
            }

            if row.x.is_some() && row.computer == req.local_computer {
                let replace_kind = match best_by_kind.get(&row.actor_kind) {
                    None => true,
                    Some((prev_ts, _)) => row.updated_at > *prev_ts,
                };
                if replace_kind {
                    best_by_kind.insert(row.actor_kind.clone(), (row.updated_at, row.id.clone()));
                }
                if priority_kinds.contains(row.actor_kind.as_str()) {
                    let replace = match &best_priority {
                        None => true,
                        Some((prev_ts, _)) => row.updated_at > *prev_ts,
                    };
                    if replace {
                        best_priority = Some((row.updated_at, row.id.clone()));
                    }
                }
            }
        } else {
            stale_ids.push(row.id.clone());
        }
    }

    let newest_local_by_kind = best_by_kind
        .into_iter()
        .map(|(k, (_, id))| (k, id))
        .collect();
    let live_count = live_ids.len();
    let stale_count = stale_ids.len();

    CursorAlgebraResponse {
        ok: true,
        colour,
        live_ids,
        stale_ids,
        live_count,
        stale_count,
        person_holds_ai,
        newest_local_person_id: best_priority.map(|(_, id)| id),
        actor_counts,
        computer_counts,
        held_by_map,
        newest_local_by_kind,
        resolved_colours,
    }
}

// ---------------------------------------------------------------------------
// 5. Open LayerNode Algebra (`eval_layer_algebra`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LayerNode {
    pub id: String,
    #[serde(default)]
    pub space_id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub parent_id: Option<String>,
    #[serde(default = "default_true")]
    pub visible: bool,
    #[serde(default = "default_opacity")]
    pub opacity: f64,
    #[serde(default = "default_blend_mode")]
    pub blend_mode: String,
    #[serde(default)]
    pub locked: bool,
    #[serde(default)]
    pub selected: bool,
    #[serde(default)]
    pub order: i64,
    #[serde(default)]
    pub look_ref: Option<String>,
    #[serde(default)]
    pub actor_id: Option<String>,
    #[serde(default)]
    pub made_by: Option<String>,
    #[serde(default)]
    pub is_group: bool,
    #[serde(default)]
    pub solo: bool,
    #[serde(default)]
    pub merged_from_layers: Vec<String>,
    #[serde(default)]
    pub archived: bool,
    #[serde(default)]
    pub metadata: Map<String, Value>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct LayerAlgebraRequest {
    pub op: String,
    #[serde(default)]
    pub layers: Vec<LayerNode>,
    #[serde(default)]
    pub items: Vec<Map<String, Value>>,
    #[serde(default)]
    pub space_id: Option<String>,
    #[serde(default)]
    pub layer_id: Option<String>,
    #[serde(default)]
    pub layer_ids: Vec<String>,
    #[serde(default)]
    pub source_layer_ids: Vec<String>,
    #[serde(default)]
    pub target_layer_id: Option<String>,
    #[serde(default)]
    pub ordered_layer_ids: Vec<String>,
    #[serde(default)]
    pub opacity: Option<f64>,
    #[serde(default)]
    pub mode: Option<String>,
    #[serde(default = "default_true")]
    pub preserve_provenance: bool,
    #[serde(default)]
    pub group_title: Option<String>,
    #[serde(default)]
    pub group_id: Option<String>,
    #[serde(default)]
    pub new_title: Option<String>,
    #[serde(default)]
    pub new_layer_id: Option<String>,
    #[serde(default)]
    pub look_ref: Option<String>,
    #[serde(default)]
    pub now: Option<f64>,
}

#[derive(Debug, Clone, Serialize)]
pub struct LayerAlgebraResponse {
    pub ok: bool,
    pub op: String,
    pub layers: Vec<LayerNode>,
    pub items: Vec<Map<String, Value>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub affected_layer_id: Option<String>,
    #[serde(default)]
    pub selected_layer_ids: Vec<String>,
    #[serde(default)]
    pub merged_from_layers: Vec<String>,
    #[serde(default)]
    pub changed_count: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub undo_record: Option<Value>,
}

fn collect_selected_ids(layers: &[LayerNode]) -> Vec<String> {
    let mut rows: Vec<(i64, &str)> = layers
        .iter()
        .filter(|l| l.selected && !l.archived)
        .map(|l| (l.order, l.id.as_str()))
        .collect();
    rows.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(b.1)));
    rows.into_iter().map(|(_, id)| id.to_string()).collect()
}

fn next_unique_id(base: &str, existing: &HashSet<String>) -> String {
    let first = format!("{base}:copy");
    if !existing.contains(&first) {
        return first;
    }
    let mut n = 2usize;
    loop {
        let cand = format!("{base}:copy-{n}");
        if !existing.contains(&cand) {
            return cand;
        }
        n += 1;
    }
}

fn slugify_group_id(title: &str, existing: &HashSet<String>) -> String {
    let slug: String = title
        .trim()
        .to_ascii_lowercase()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect::<String>()
        .split('-')
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("-");
    let base = if slug.is_empty() {
        "group:layer".to_string()
    } else {
        format!("group:{slug}")
    };
    if !existing.contains(&base) {
        return base;
    }
    let mut n = 2usize;
    loop {
        let cand = format!("{base}-{n}");
        if !existing.contains(&cand) {
            return cand;
        }
        n += 1;
    }
}

fn merge_layers_internal(
    mut layers: Vec<LayerNode>,
    mut items: Vec<Map<String, Value>>,
    source_layer_ids: &[String],
    target_layer_id: &str,
    preserve_provenance: bool,
    now: Option<f64>,
    op_name: &str,
) -> Result<LayerAlgebraResponse, String> {
    let target_id = target_layer_id.trim();
    if target_id.is_empty() {
        return Err("target_layer_id must be a non-empty string".to_string());
    }
    let target_idx = layers
        .iter()
        .position(|l| l.id == target_id)
        .ok_or_else(|| format!("target layer not found: {target_id}"))?;
    if layers[target_idx].archived {
        return Err(format!("target layer is archived: {target_id}"));
    }

    let mut effective_sources: Vec<String> = Vec::new();
    let mut seen_src: HashSet<String> = HashSet::new();
    for raw_sid in source_layer_ids {
        let sid = raw_sid.trim();
        if sid.is_empty() {
            continue;
        }
        if !layers.iter().any(|l| l.id == sid) {
            return Err(format!("source layer not found: {sid}"));
        }
        if sid == target_id {
            continue;
        }
        if seen_src.insert(sid.to_string()) {
            effective_sources.push(sid.to_string());
        }
    }

    if effective_sources.is_empty() {
        let selected_layer_ids = collect_selected_ids(&layers);
        return Ok(LayerAlgebraResponse {
            ok: true,
            op: op_name.to_string(),
            layers,
            items,
            affected_layer_id: Some(target_id.to_string()),
            selected_layer_ids,
            merged_from_layers: vec![],
            changed_count: 0,
            undo_record: None,
        });
    }

    let src_set: HashSet<&str> = effective_sources.iter().map(|s| s.as_str()).collect();
    let prior_layers: Vec<LayerNode> = layers
        .iter()
        .filter(|l| l.id == target_id || src_set.contains(l.id.as_str()))
        .cloned()
        .collect();
    let mut prior_item_layers: Vec<Value> = Vec::new();

    let mut moved_items = 0usize;
    for item in &mut items {
        if item.get("deleted").and_then(|v| v.as_bool()).unwrap_or(false) {
            continue;
        }
        let lid = item
            .get("layer_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        if !src_set.contains(lid.as_str()) {
            continue;
        }
        prior_item_layers.push(serde_json::json!({
            "item_id": item.get("item_id").cloned().unwrap_or(Value::Null),
            "space_id": item.get("space_id").cloned().unwrap_or(Value::Null),
            "layer_id": lid,
            "original_layer_id": item.get("original_layer_id").cloned().unwrap_or(Value::Null),
            "merged_from_layers": item.get("merged_from_layers").cloned().unwrap_or(Value::Null),
            "version": item.get("version").cloned().unwrap_or(Value::Null),
            "updated_at": item.get("updated_at").cloned().unwrap_or(Value::Null),
        }));

        // Preserve `made_by`, `actor_id`, and `actor_kind` untouched.
        if preserve_provenance {
            if !item.contains_key("original_layer_id")
                || item.get("original_layer_id").and_then(|v| v.as_str()).unwrap_or("").is_empty()
            {
                item.insert("original_layer_id".to_string(), Value::String(lid.clone()));
            }
            let mut chain: Vec<String> = item
                .get("merged_from_layers")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(|s| s.to_string()))
                        .collect()
                })
                .unwrap_or_default();
            if !chain.iter().any(|x| x == &lid) {
                chain.push(lid.clone());
            }
            item.insert(
                "merged_from_layers".to_string(),
                Value::Array(chain.into_iter().map(Value::String).collect()),
            );
        }
        item.insert("layer_id".to_string(), Value::String(target_id.to_string()));
        if let Some(ver) = item.get("version").and_then(|v| v.as_i64()) {
            item.insert("version".to_string(), Value::from(ver + 1));
        }
        if let Some(ts) = now {
            item.insert("updated_at".to_string(), Value::from(ts));
        }
        moved_items += 1;
    }

    let mut archived_count = 0usize;
    for layer in &mut layers {
        if layer.id == target_id {
            layer.archived = false;
            for sid in &effective_sources {
                if !layer.merged_from_layers.iter().any(|x| x == sid) {
                    layer.merged_from_layers.push(sid.clone());
                }
            }
        } else if src_set.contains(layer.id.as_str()) {
            layer.archived = true;
            layer.visible = false;
            layer.selected = false;
            layer.solo = false;
            archived_count += 1;
        }
    }

    let undo_record = serde_json::json!({
        "op": op_name,
        "target_layer_id": target_id,
        "source_layer_ids": effective_sources,
        "prior_layers": prior_layers,
        "prior_item_layers": prior_item_layers,
    });
    let selected_layer_ids = collect_selected_ids(&layers);
    Ok(LayerAlgebraResponse {
        ok: true,
        op: op_name.to_string(),
        layers,
        items,
        affected_layer_id: Some(target_id.to_string()),
        selected_layer_ids,
        merged_from_layers: effective_sources,
        changed_count: moved_items + archived_count,
        undo_record: Some(undo_record),
    })
}

pub fn eval_layer_algebra(req: &LayerAlgebraRequest) -> Result<LayerAlgebraResponse, String> {
    let op = req.op.trim().to_ascii_lowercase();
    let mut layers = req.layers.clone();
    let mut items = req.items.clone();

    match op.as_str() {
        "set_opacity" => {
            let lid = req
                .layer_id
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "layer_id is required for set_opacity".to_string())?;
            let raw_op = req
                .opacity
                .ok_or_else(|| "opacity is required for set_opacity".to_string())?;
            if !raw_op.is_finite() {
                return Err("opacity must be finite".to_string());
            }
            let clamped = raw_op.clamp(0.0, 1.0);
            let target = layers
                .iter_mut()
                .find(|l| l.id == lid)
                .ok_or_else(|| format!("layer not found: {lid}"))?;
            target.opacity = clamped;
            let selected_layer_ids = collect_selected_ids(&layers);
            Ok(LayerAlgebraResponse {
                ok: true,
                op,
                layers,
                items,
                affected_layer_id: Some(lid.to_string()),
                selected_layer_ids,
                merged_from_layers: vec![],
                changed_count: 1,
                undo_record: None,
            })
        }

        "select_layers" => {
            let mode = req
                .mode
                .as_deref()
                .unwrap_or("replace")
                .trim()
                .to_ascii_lowercase();
            if !matches!(mode.as_str(), "replace" | "add" | "toggle" | "all" | "none") {
                return Err(format!(
                    "unknown select mode {mode:?}; expected replace|add|toggle|all|none"
                ));
            }
            let target_set: HashSet<&str> = req.layer_ids.iter().map(|s| s.as_str()).collect();
            let scope_space = req.space_id.as_deref().filter(|s| !s.trim().is_empty());
            let mut changed = 0usize;
            for layer in &mut layers {
                if let Some(sid) = scope_space {
                    if layer.space_id != sid {
                        continue;
                    }
                }
                let prev = layer.selected;
                let next = if layer.archived {
                    false
                } else {
                    match mode.as_str() {
                        "replace" => target_set.contains(layer.id.as_str()),
                        "add" => prev || target_set.contains(layer.id.as_str()),
                        "toggle" => {
                            if target_set.contains(layer.id.as_str()) {
                                !prev
                            } else {
                                prev
                            }
                        }
                        "all" => true,
                        "none" => false,
                        _ => unreachable!(),
                    }
                };
                if next != prev {
                    layer.selected = next;
                    changed += 1;
                }
            }
            let selected_layer_ids = collect_selected_ids(&layers);
            Ok(LayerAlgebraResponse {
                ok: true,
                op,
                layers,
                items,
                affected_layer_id: selected_layer_ids.first().cloned(),
                selected_layer_ids,
                merged_from_layers: vec![],
                changed_count: changed,
                undo_record: None,
            })
        }

        "merge_layers" => {
            let target_id = req
                .target_layer_id
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "target_layer_id is required for merge_layers".to_string())?;
            if req.source_layer_ids.is_empty() {
                return Err("source_layer_ids must be non-empty for merge_layers".to_string());
            }
            merge_layers_internal(
                layers,
                items,
                &req.source_layer_ids,
                target_id,
                req.preserve_provenance,
                req.now,
                "merge_layers",
            )
        }

        "flatten_layers" => {
            let space_id = req
                .space_id
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "space_id is required for flatten_layers".to_string())?;
            let target_id = req
                .target_layer_id
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "target_layer_id is required for flatten_layers".to_string())?;

            if !layers.iter().any(|l| l.id == target_id) {
                layers.push(LayerNode {
                    id: target_id.to_string(),
                    space_id: space_id.to_string(),
                    title: req
                        .new_title
                        .clone()
                        .unwrap_or_else(|| "Flattened".to_string()),
                    parent_id: None,
                    visible: true,
                    opacity: 1.0,
                    blend_mode: "normal".to_string(),
                    locked: false,
                    selected: false,
                    order: 0,
                    look_ref: None,
                    actor_id: None,
                    made_by: None,
                    is_group: false,
                    solo: false,
                    merged_from_layers: vec![],
                    archived: false,
                    metadata: Map::new(),
                });
            }
            if let Some(t) = layers.iter_mut().find(|l| l.id == target_id) {
                t.parent_id = None;
                t.archived = false;
            }
            let mut source_rows: Vec<(i64, String)> = layers
                .iter()
                .filter(|l| l.space_id == space_id && !l.archived && !l.is_group && l.id != target_id)
                .map(|l| (l.order, l.id.clone()))
                .collect();
            source_rows.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
            let source_ids: Vec<String> = source_rows.into_iter().map(|(_, id)| id).collect();
            merge_layers_internal(
                layers,
                items,
                &source_ids,
                target_id,
                req.preserve_provenance,
                req.now,
                "flatten_layers",
            )
        }

        "group_layers" => {
            if req.layer_ids.is_empty() {
                return Err("layer_ids must be non-empty for group_layers".to_string());
            }
            let existing_ids: HashSet<String> = layers.iter().map(|l| l.id.clone()).collect();
            for lid in &req.layer_ids {
                let found = layers
                    .iter()
                    .find(|l| &l.id == lid)
                    .ok_or_else(|| format!("layer not found: {lid}"))?;
                if found.archived {
                    return Err(format!("cannot group archived layer: {lid}"));
                }
            }
            let title = req
                .group_title
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or("Group")
                .to_string();
            let group_id = match req.group_id.as_deref().map(|s| s.trim()).filter(|s| !s.is_empty()) {
                Some(gid) => gid.to_string(),
                None => slugify_group_id(&title, &existing_ids),
            };
            if req.layer_ids.iter().any(|id| id == &group_id) {
                return Err(format!("group {group_id} cannot contain itself"));
            }
            let member_set: HashSet<&str> = req.layer_ids.iter().map(|s| s.as_str()).collect();
            let space_id = req
                .space_id
                .clone()
                .filter(|s| !s.trim().is_empty())
                .or_else(|| {
                    layers
                        .iter()
                        .find(|l| member_set.contains(l.id.as_str()))
                        .map(|l| l.space_id.clone())
                })
                .unwrap_or_default();
            let min_order = layers
                .iter()
                .filter(|l| member_set.contains(l.id.as_str()))
                .map(|l| l.order)
                .min()
                .unwrap_or(0);

            if !existing_ids.contains(&group_id) {
                layers.push(LayerNode {
                    id: group_id.clone(),
                    space_id,
                    title,
                    parent_id: None,
                    visible: true,
                    opacity: 1.0,
                    blend_mode: "normal".to_string(),
                    locked: false,
                    selected: false,
                    order: min_order,
                    look_ref: None,
                    actor_id: None,
                    made_by: None,
                    is_group: true,
                    solo: false,
                    merged_from_layers: vec![],
                    archived: false,
                    metadata: Map::new(),
                });
            }
            let mut changed = 1usize;
            for layer in &mut layers {
                if member_set.contains(layer.id.as_str()) {
                    layer.parent_id = Some(group_id.clone());
                    changed += 1;
                }
            }
            let selected_layer_ids = collect_selected_ids(&layers);
            Ok(LayerAlgebraResponse {
                ok: true,
                op,
                layers,
                items,
                affected_layer_id: Some(group_id),
                selected_layer_ids,
                merged_from_layers: vec![],
                changed_count: changed,
                undo_record: None,
            })
        }

        "duplicate_layer" => {
            let lid = req
                .layer_id
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "layer_id is required for duplicate_layer".to_string())?;
            let orig = layers
                .iter()
                .find(|l| l.id == lid)
                .ok_or_else(|| format!("layer not found: {lid}"))?
                .clone();
            let existing_layer_ids: HashSet<String> = layers.iter().map(|l| l.id.clone()).collect();
            let new_id = match req
                .new_layer_id
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
            {
                Some(explicit) => {
                    if existing_layer_ids.contains(explicit) {
                        return Err(format!("layer already exists: {explicit}"));
                    }
                    explicit.to_string()
                }
                None => next_unique_id(&orig.id, &existing_layer_ids),
            };
            let new_title = req
                .new_title
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string())
                .unwrap_or_else(|| {
                    if orig.title.is_empty() {
                        format!("{} Copy", orig.id)
                    } else {
                        format!("{} Copy", orig.title)
                    }
                });

            for l in &mut layers {
                if l.space_id == orig.space_id && l.order > orig.order {
                    l.order += 1;
                }
            }
            let mut copy_node = orig.clone();
            copy_node.id = new_id.clone();
            copy_node.title = new_title;
            copy_node.order = orig.order + 1;
            copy_node.archived = false;
            copy_node.selected = false;
            copy_node.solo = false;
            layers.push(copy_node);

            let mut existing_item_ids: HashSet<String> = items
                .iter()
                .filter_map(|it| it.get("item_id").and_then(|v| v.as_str()).map(|s| s.to_string()))
                .collect();
            let mut new_items: Vec<Map<String, Value>> = Vec::new();
            for it in &items {
                if it.get("deleted").and_then(|v| v.as_bool()).unwrap_or(false) {
                    continue;
                }
                if it.get("layer_id").and_then(|v| v.as_str()) != Some(lid) {
                    continue;
                }
                let orig_item_id = it
                    .get("item_id")
                    .and_then(|v| v.as_str())
                    .unwrap_or("item");
                let dup_item_id = next_unique_id(orig_item_id, &existing_item_ids);
                existing_item_ids.insert(dup_item_id.clone());
                let mut cloned = it.clone();
                cloned.insert("item_id".to_string(), Value::String(dup_item_id));
                cloned.insert("layer_id".to_string(), Value::String(new_id.clone()));
                cloned.insert(
                    "duplicated_from_layer_id".to_string(),
                    Value::String(lid.to_string()),
                );
                cloned.insert(
                    "duplicated_from_item_id".to_string(),
                    Value::String(orig_item_id.to_string()),
                );
                if let Some(ts) = req.now {
                    cloned.insert("updated_at".to_string(), Value::from(ts));
                }
                new_items.push(cloned);
            }
            let dup_count = new_items.len();
            items.extend(new_items);
            layers.sort_by(|a, b| a.order.cmp(&b.order).then_with(|| a.id.cmp(&b.id)));
            let selected_layer_ids = collect_selected_ids(&layers);
            Ok(LayerAlgebraResponse {
                ok: true,
                op,
                layers,
                items,
                affected_layer_id: Some(new_id),
                selected_layer_ids,
                merged_from_layers: vec![],
                changed_count: 1 + dup_count,
                undo_record: None,
            })
        }

        "reorder_layers" => {
            if req.ordered_layer_ids.is_empty() {
                return Err("ordered_layer_ids must be non-empty for reorder_layers".to_string());
            }
            let mut seen: HashSet<&str> = HashSet::new();
            for lid in &req.ordered_layer_ids {
                if !seen.insert(lid.as_str()) {
                    return Err(format!("duplicate layer_id in ordered_layer_ids: {lid}"));
                }
                if !layers.iter().any(|l| &l.id == lid) {
                    return Err(format!("layer not found: {lid}"));
                }
            }
            let mut rank: BTreeMap<String, i64> = BTreeMap::new();
            for (idx, lid) in req.ordered_layer_ids.iter().enumerate() {
                rank.insert(lid.clone(), idx as i64);
            }
            let mut rest: Vec<(i64, String)> = layers
                .iter()
                .filter(|l| !rank.contains_key(&l.id))
                .map(|l| (l.order, l.id.clone()))
                .collect();
            rest.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
            let mut next_ord = req.ordered_layer_ids.len() as i64;
            for (_, lid) in rest {
                rank.insert(lid, next_ord);
                next_ord += 1;
            }
            let mut changed = 0usize;
            for l in &mut layers {
                if let Some(&new_ord) = rank.get(&l.id) {
                    if l.order != new_ord {
                        l.order = new_ord;
                        changed += 1;
                    }
                }
            }
            layers.sort_by(|a, b| a.order.cmp(&b.order).then_with(|| a.id.cmp(&b.id)));
            let selected_layer_ids = collect_selected_ids(&layers);
            Ok(LayerAlgebraResponse {
                ok: true,
                op,
                layers,
                items,
                affected_layer_id: req.ordered_layer_ids.first().cloned(),
                selected_layer_ids,
                merged_from_layers: vec![],
                changed_count: changed,
                undo_record: None,
            })
        }

        "view_all" => {
            let scope_space = req.space_id.as_deref().filter(|s| !s.trim().is_empty());
            let mut active_layer_ids: HashSet<String> = HashSet::new();
            let mut changed = 0usize;
            for l in &mut layers {
                if let Some(sid) = scope_space {
                    if l.space_id != sid {
                        continue;
                    }
                }
                if l.archived {
                    continue;
                }
                active_layer_ids.insert(l.id.clone());
                if !l.visible || l.solo {
                    l.visible = true;
                    l.solo = false;
                    changed += 1;
                }
                // Deliberately NEVER modifies `l.opacity` so custom opacities stay intact.
            }
            for item in &mut items {
                if item.get("deleted").and_then(|v| v.as_bool()).unwrap_or(false) {
                    continue;
                }
                if let Some(sid) = scope_space {
                    if item.get("space_id").and_then(|v| v.as_str()) != Some(sid) {
                        continue;
                    }
                }
                let lid = item.get("layer_id").and_then(|v| v.as_str()).unwrap_or("");
                if !active_layer_ids.is_empty() && !active_layer_ids.contains(lid) {
                    continue;
                }
                if item.get("hidden").and_then(|v| v.as_bool()).unwrap_or(false) {
                    item.insert("hidden".to_string(), Value::Bool(false));
                    changed += 1;
                }
            }
            let selected_layer_ids = collect_selected_ids(&layers);
            Ok(LayerAlgebraResponse {
                ok: true,
                op,
                layers,
                items,
                affected_layer_id: None,
                selected_layer_ids,
                merged_from_layers: vec![],
                changed_count: changed,
                undo_record: None,
            })
        }

        "set_layer_look" => {
            let lid = req
                .layer_id
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "layer_id is required for set_layer_look".to_string())?;
            let normalized = req
                .look_ref
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .map(|s| s.to_string());
            let target = layers
                .iter_mut()
                .find(|l| l.id == lid)
                .ok_or_else(|| format!("layer not found: {lid}"))?;
            target.look_ref = normalized;
            let selected_layer_ids = collect_selected_ids(&layers);
            Ok(LayerAlgebraResponse {
                ok: true,
                op,
                layers,
                items,
                affected_layer_id: Some(lid.to_string()),
                selected_layer_ids,
                merged_from_layers: vec![],
                changed_count: 1,
                undo_record: None,
            })
        }

        other => Err(format!("unknown layer algebra op: {other:?}")),
    }
}

// ---------------------------------------------------------------------------
// C FFI Exports (ALL wrapped in catch_unwind, ZERO production .unwrap())
// ---------------------------------------------------------------------------

fn into_c_string(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => c"{\"error\":\"nul byte in response\"}".to_owned().into_raw(),
    }
}

fn ffi_guard<F: FnOnce() -> *mut c_char>(f: F) -> *mut c_char {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(ptr) => ptr,
        Err(_) => into_c_string(
            serde_json::json!({
                "ok": false,
                "error": "internal panic caught at space_layer FFI boundary",
            })
            .to_string(),
        ),
    }
}

fn json_err(msg: &str) -> *mut c_char {
    into_c_string(serde_json::json!({ "error": msg }).to_string())
}

unsafe fn read_c_str(ptr: *const c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("null json pointer".to_string());
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|e| format!("invalid utf-8: {e}"))
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_identity_raw(
    data_ptr: *const u8,
    data_len: usize,
    prefix_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let prefix = if prefix_ptr.is_null() {
            "1f:".to_string()
        } else {
            match read_c_str(prefix_ptr) {
                Ok(s) => s,
                Err(e) => return json_err(&e),
            }
        };
        let bytes = if data_ptr.is_null() || data_len == 0 {
            &[][..]
        } else {
            slice::from_raw_parts(data_ptr, data_len)
        };
        into_c_string(compute_identity(bytes, &prefix))
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_member_now_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: MemberNowRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(serde_json::to_string(&eval_member_now(&req)).unwrap_or_default())
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_filter_layers_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: FilterLayersRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(serde_json::to_string(&eval_filter_layers(&req)).unwrap_or_default())
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_merge_lww_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: LwwMergeRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match merge_verified_snapshot(&req) {
            Ok(resp) => into_c_string(serde_json::to_string(&resp).unwrap_or_default()),
            Err(e) => json_err(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_cursor_algebra_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: CursorAlgebraRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(serde_json::to_string(&eval_cursor_algebra(&req)).unwrap_or_default())
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_algebra_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: LayerAlgebraRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match eval_layer_algebra(&req) {
            Ok(resp) => into_c_string(serde_json::to_string(&resp).unwrap_or_default()),
            Err(e) => json_err(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_sync_classify_peer_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let v: Value = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let addr = v.get("address").and_then(|x| x.as_str()).unwrap_or("");
        let res = collaboration::classify_peer_address(addr);
        into_c_string(serde_json::to_string(&res).unwrap_or_default())
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_gaze_speech_fuse_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        #[derive(Deserialize)]
        struct Req {
            #[serde(default)]
            policy: multimodal_fsm::GazeSpeechFusionPolicy,
            samples: Vec<multimodal_fsm::GazeSample>,
            utterance: String,
            utterance_t_ms: f64,
            targets: Vec<multimodal_fsm::FusionTarget>,
            #[serde(default = "default_disp")]
            display_id: String,
            #[serde(default)]
            made_by: Option<Value>,
        }
        fn default_disp() -> String {
            "display:primary".into()
        }
        let req: Req = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let mut resolver = match multimodal_fsm::GazeSpeechFusionResolver::try_new(req.policy) {
            Ok(r) => r,
            Err(e) => return json_err(&e.to_string()),
        };
        for s in req.samples {
            if let Err(e) = resolver.push_gaze_sample(s) {
                return json_err(&e.to_string());
            }
        }
        match resolver.resolve_deictic_target(
            &req.utterance,
            req.utterance_t_ms,
            &req.targets,
            &req.display_id,
            req.made_by,
        ) {
            Ok(v) => into_c_string(v.to_string()),
            Err(e) => into_c_string(
                serde_json::json!({ "resolved": false, "code": e.code_string(), "error": e.to_string() })
                    .to_string(),
            ),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_multimodal_fsm_batch_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        #[derive(Deserialize)]
        struct Req {
            #[serde(default)]
            config: Option<Value>,
            frames: Vec<multimodal_fsm::MultimodalFrame>,
        }
        let req: Req = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let cfg_str = match req.config {
            Some(v) => v.to_string(),
            None => include_str!("../../../read-data/default-gestures.json").to_string(),
        };
        let mut fsm = match multimodal_fsm::MultimodalGestureFSM::from_config_json_str(&cfg_str) {
            Ok(f) => f,
            Err(e) => return json_err(&e.to_string()),
        };
        let mut actions = Vec::new();
        for frame in &req.frames {
            match fsm.step(frame) {
                Ok(a) => actions.extend(a),
                Err(e) => return json_err(&e.to_string()),
            }
        }
        into_c_string(
            serde_json::json!({ "ok": true, "actions": actions, "current_gaze_xy": fsm.current_gaze_xy })
                .to_string(),
        )
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_dexter_classify_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        #[derive(Deserialize)]
        struct Req {
            rows: Vec<[f64; 5]>,
            #[serde(default)]
            held: bool,
            #[serde(default = "default_half")]
            button_threshold: f64,
            #[serde(default = "default_half")]
            scroll_threshold: f64,
            #[serde(default = "default_one_f64")]
            scroll_gain: f64,
            #[serde(default)]
            capture: Option<dexter_lane::Rect>,
        }
        fn default_half() -> f64 {
            0.5
        }
        fn default_one_f64() -> f64 {
            1.0
        }
        let req: Req = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match dexter_lane::classify_dexter_rows(
            &req.rows,
            req.held,
            req.button_threshold,
            req.scroll_threshold,
            req.scroll_gain,
        ) {
            Ok(g) => {
                let lines = req.capture.map(|cap| {
                    let mut lane = dexter_lane::DexterLane::new(cap, None);
                    lane.lines(&g)
                });
                into_c_string(
                    serde_json::json!({ "ok": true, "gesture": g, "lines": lines }).to_string(),
                )
            }
            Err(e) => json_err(&e.to_string()),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_gesture_step_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        #[derive(Deserialize)]
        struct HandFrame {
            hands: Vec<(String, Vec<gesture_tracker::Point3D>)>,
            #[serde(default = "default_aspect")]
            aspect: f64,
            now: f64,
        }
        fn default_aspect() -> f64 { 1.0 }
        #[derive(Deserialize)]
        struct Req {
            #[serde(default = "default_person")]
            person: String,
            #[serde(default = "default_mode")]
            mode: String,
            #[serde(default = "default_true_b")]
            fixture_only: bool,
            #[serde(default = "default_bounds")]
            bounds: (f64, f64, f64, f64),
            #[serde(default)]
            target_pid: Option<u32>,
            #[serde(default)]
            settings: gesture_tracker::FingerTrackerSettings,
            frames: Vec<HandFrame>,
        }
        fn default_person() -> String { "you".into() }
        fn default_mode() -> String { "virtual".into() }
        fn default_true_b() -> bool { true }
        fn default_bounds() -> (f64, f64, f64, f64) { (0.0, 0.0, 1920.0, 1080.0) }
        let req: Req = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let mut tracker = match gesture_tracker::FingerTracker::from_settings(
            &req.person,
            &req.mode,
            req.fixture_only,
            req.bounds,
            req.target_pid,
            req.settings,
        ) {
            Ok(t) => t,
            Err(e) => return json_err(&e.to_string()),
        };
        let mut results = Vec::with_capacity(req.frames.len());
        for fr in &req.frames {
            match tracker.step(&fr.hands, fr.aspect, fr.now) {
                Ok(v) => results.push(v),
                Err(e) => return json_err(&e.to_string()),
            }
        }
        into_c_string(serde_json::json!({ "ok": true, "frames": results }).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_steering_step_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        #[derive(Deserialize)]
        struct SteerFrame {
            now_ms: f64,
            #[serde(default)]
            left_point: Option<gesture_tracker::Point>,
            #[serde(default)]
            right_point: Option<gesture_tracker::Point>,
            #[serde(default)]
            angle_deg: Option<f64>,
            #[serde(default = "default_true_s")]
            hand_present: bool,
            #[serde(default)]
            gesture: Option<String>,
            #[serde(default)]
            frame_latency_ms: Option<f64>,
            #[serde(default)]
            captured_at_ms: Option<f64>,
            #[serde(default = "default_one_s")]
            aspect: f64,
            #[serde(default = "default_target_mode")]
            target_mode: String,
        }
        fn default_true_s() -> bool { true }
        fn default_one_s() -> f64 { 1.0 }
        fn default_target_mode() -> String { "fixture".into() }
        #[derive(Deserialize)]
        struct Req {
            #[serde(default)]
            bindings_json: Option<Value>,
            #[serde(default = "default_steer_mode")]
            mode: String,
            #[serde(default = "default_true_s")]
            fixture_only: bool,
            #[serde(default)]
            tweaks: Option<Map<String, Value>>,
            frames: Vec<SteerFrame>,
        }
        fn default_steer_mode() -> String { "viewport_3d".into() }
        let req: Req = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let b_str = match req.bindings_json {
            Some(v) => v.to_string(),
            None => include_str!("../../../read-data/default-gestures.json").to_string(),
        };
        let tbl = match gesture_tracker::GestureBindingTable::from_json_str(&b_str) {
            Ok(t) => t,
            Err(e) => return json_err(&e.to_string()),
        };
        let mut ctrl = gesture_tracker::SteeringController::new(tbl, &req.mode, req.fixture_only);
        if let Some(ref tw) = req.tweaks {
            if let Err(e) = ctrl.tweak(tw) {
                return json_err(&e.to_string());
            }
        }
        let mut outs = Vec::with_capacity(req.frames.len());
        for fr in &req.frames {
            match ctrl.step_frame_with_capture_ts(
                fr.now_ms,
                fr.left_point,
                fr.right_point,
                fr.angle_deg,
                fr.hand_present,
                fr.gesture.as_deref(),
                fr.frame_latency_ms,
                fr.captured_at_ms,
                fr.aspect,
                &fr.target_mode,
            ) {
                Ok(v) => outs.push(v),
                Err(e) => return json_err(&e.to_string()),
            }
        }
        into_c_string(
            serde_json::json!({ "ok": true, "config": ctrl.live_config(), "outputs": outs })
                .to_string(),
        )
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_replay_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        #[derive(Deserialize)]
        struct OpItem {
            op: String,
            #[serde(default)]
            args: Map<String, Value>,
        }
        #[derive(Deserialize)]
        struct Req {
            #[serde(default)]
            base_dir: Option<String>,
            ops: Vec<OpItem>,
        }
        let req: Req = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let mut store = match collaboration::SessionReplayStore::new(
            req.base_dir.map(std::path::PathBuf::from),
        ) {
            Ok(s) => s,
            Err(e) => return json_err(&e.to_string()),
        };
        let mut results = Vec::with_capacity(req.ops.len());
        for item in &req.ops {
            match store.dispatch_session_op(&item.op, &item.args) {
                Ok(v) => results.push(v),
                Err(e) => return json_err(&e.to_string()),
            }
        }
        into_c_string(serde_json::json!({ "ok": true, "results": results }).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_cursor_comment_op_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let v: Value = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let policy: collaboration::CursorCommentsPolicy = v
            .get("policy")
            .cloned()
            .and_then(|p| serde_json::from_value(p).ok())
            .unwrap_or_default();
        let token = v.get("expected_token").and_then(|x| x.as_str()).map(|s| s.to_string());
        let mut hub = collaboration::CursorCommentHub::new(policy, token, None);
        if let Some(sp) = v.get("state_path").and_then(|x| x.as_str()) {
            hub = hub.with_state_path(sp);
            if let Err(e) = hub.load_state() {
                return json_err(&e.to_string());
            }
        }
        let ops = v.get("ops").and_then(|x| x.as_array()).cloned().unwrap_or_default();
        let mut results = Vec::with_capacity(ops.len());
        for op_val in &ops {
            let op = op_val.get("op").and_then(|x| x.as_str()).unwrap_or("");
            let res = match op {
                "track_cursor" => hub.track_cursor(
                    op_val.get("surface_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("surface_kind").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("actor_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("actor_kind").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("x").and_then(|x| x.as_f64()).unwrap_or(f64::NAN),
                    op_val.get("y").and_then(|x| x.as_f64()).unwrap_or(f64::NAN),
                    op_val.get("element_id").and_then(|x| x.as_str()),
                    op_val.get("ts_ms").and_then(|x| x.as_u64()),
                ),
                "add_comment" => hub.add_comment(
                    op_val.get("surface_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("surface_kind").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("body").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("anchor_kind").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("anchor").and_then(|x| x.as_object()).cloned().unwrap_or_default(),
                    op_val.get("actor_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("actor_kind").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("target_actor_id").and_then(|x| x.as_str()),
                    op_val.get("spoken_turn").and_then(|x| x.as_bool()).unwrap_or(false),
                    op_val.get("ts_ms").and_then(|x| x.as_u64()),
                ),
                "speak_to_cursor" => hub.speak_to_cursor(
                    op_val.get("surface_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("target_cursor_actor_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("utterance").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("speaker_actor_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("speaker_actor_kind").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("ts_ms").and_then(|x| x.as_u64()),
                ),
                "reply_comment" => hub.reply_comment(
                    op_val.get("thread_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("body").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("actor_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("actor_kind").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("spoken_turn").and_then(|x| x.as_bool()).unwrap_or(false),
                    op_val.get("next_state").and_then(|x| x.as_str()),
                    op_val.get("ts_ms").and_then(|x| x.as_u64()),
                ),
                "list_surface_threads" => Ok(Value::Array(
                    hub.list_surface_threads(
                        op_val.get("surface_id").and_then(|x| x.as_str()).unwrap_or(""),
                    ),
                )),
                other => Err(perception_error::PerceptionError::InvalidInput {
                    field: "op".into(),
                    detail: format!("unknown cursor comment op '{other}'"),
                }),
            };
            match res {
                Ok(out) => results.push(out),
                Err(e) => return json_err(&e.to_string()),
            }
        }
        if let Err(e) = hub.save_state() {
            return json_err(&e.to_string());
        }
        into_c_string(serde_json::json!({ "ok": true, "results": results }).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_workspace_cursor_op_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let v: Value = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let policy: collaboration::WorkspaceCursorPolicy = v
            .get("policy")
            .cloned()
            .and_then(|p| serde_json::from_value(p).ok())
            .unwrap_or_default();
        let mut hub = collaboration::WorkspaceCursorHub::new(policy);
        if let Some(sp) = v.get("state_path").and_then(|x| x.as_str()) {
            hub = hub.with_state_path(sp);
            if let Err(e) = hub.load_state() {
                return json_err(&e.to_string());
            }
        }
        let ops = v.get("ops").and_then(|x| x.as_array()).cloned().unwrap_or_default();
        let mut results = Vec::with_capacity(ops.len());
        for op_val in &ops {
            let op = op_val.get("op").and_then(|x| x.as_str()).unwrap_or("");
            match op {
                "upsert" => match hub.upsert_cursor(
                    op_val.get("workspace_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("surface_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("surface_kind").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("actor_id").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("actor_kind").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("x").and_then(|x| x.as_f64()).unwrap_or(f64::NAN),
                    op_val.get("y").and_then(|x| x.as_f64()).unwrap_or(f64::NAN),
                    op_val.get("coord_mode").and_then(|x| x.as_str()).unwrap_or("normalized_0_1"),
                    op_val.get("now_ms").and_then(|x| x.as_f64()).unwrap_or(0.0),
                    op_val.get("label").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("anchor_ref").and_then(|x| x.as_str()).unwrap_or(""),
                    op_val.get("state").and_then(|x| x.as_str()).unwrap_or("active"),
                    op_val.get("made_by").and_then(|x| x.as_str()),
                ) {
                    Ok((row, changed)) => results.push(serde_json::json!({ "cursor": row, "changed": changed })),
                    Err(e) => return json_err(&e.to_string()),
                },
                "list" => {
                    let rows = hub.list_workspace_cursors(
                        op_val.get("workspace_id").and_then(|x| x.as_str()).unwrap_or(""),
                        op_val.get("surface_id").and_then(|x| x.as_str()),
                        op_val.get("surface_kind").and_then(|x| x.as_str()),
                        op_val.get("now_ms").and_then(|x| x.as_f64()),
                    );
                    results.push(serde_json::json!({ "cursors": rows }));
                }
                "prune" => {
                    let removed = hub.prune_stale(op_val.get("now_ms").and_then(|x| x.as_f64()).unwrap_or(0.0));
                    results.push(serde_json::json!({ "removed": removed }));
                }
                "deltas" => {
                    let since = op_val.get("since_seq").and_then(|x| x.as_u64()).unwrap_or(0);
                    results.push(hub.deltas_since(since));
                }
                other => return json_err(&format!("unknown workspace cursor op '{other}'")),
            }
        }
        if let Err(e) = hub.save_state() {
            return json_err(&e.to_string());
        }
        into_c_string(serde_json::json!({ "ok": true, "results": results }).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_sync_send_delta_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        #[derive(Deserialize)]
        struct PeerSpec {
            peer_id: String,
            address: String,
            #[serde(default = "default_peer_online")]
            online: bool,
        }
        fn default_peer_online() -> bool { true }
        #[derive(Deserialize)]
        struct Req {
            mode: String,
            room_id: String,
            actor_id: String,
            #[serde(default = "default_ak")]
            actor_kind: String,
            #[serde(default)]
            secret: Option<String>,
            #[serde(default)]
            policy: collaboration::SyncPolicyConfig,
            #[serde(default)]
            peers: Vec<PeerSpec>,
            delta: Value,
        }
        fn default_ak() -> String { "person".into() }
        let req: Req = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let mut coord = match collaboration::HybridSyncCoordinator::new(
            &req.mode,
            &req.room_id,
            &req.actor_id,
            &req.actor_kind,
            req.secret,
            req.policy,
        ) {
            Ok(c) => c,
            Err(e) => return json_err(&e.to_string()),
        };
        for p in &req.peers {
            if let Err(e) = coord.add_peer(&p.peer_id, &p.address, p.online) {
                return json_err(&e.to_string());
            }
        }
        match coord.send_delta(&req.delta) {
            Ok(v) => into_c_string(v.to_string()),
            Err(e) => json_err(&e.to_string()),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_sync_sign_envelope_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        #[derive(Deserialize)]
        struct Req {
            delta: Value,
            secret: String,
            room_id: String,
            actor_id: String,
            #[serde(default)]
            space_id: Option<String>,
            #[serde(default = "default_ak2")]
            actor_kind: String,
            #[serde(default)]
            made_by: Option<String>,
            #[serde(default = "default_seq1")]
            seq: u64,
            #[serde(default)]
            sent_at: Option<u64>,
            #[serde(default)]
            envelope_id: Option<String>,
            #[serde(default)]
            capability_token: Option<String>,
            #[serde(default)]
            policy: collaboration::SyncPolicyConfig,
        }
        fn default_ak2() -> String { "person".into() }
        fn default_seq1() -> u64 { 1 }
        let req: Req = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match collaboration::sign_sync_envelope(
            &req.delta,
            &req.secret,
            &req.room_id,
            &req.actor_id,
            req.space_id.as_deref(),
            &req.actor_kind,
            req.made_by.as_deref(),
            req.seq,
            req.sent_at,
            req.envelope_id.as_deref(),
            req.capability_token.as_deref(),
            &req.policy,
        ) {
            Ok(env) => into_c_string(serde_json::json!({ "ok": true, "envelope": env }).to_string()),
            Err(e) => json_err(&e.to_string()),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_sync_verify_envelope_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        #[derive(Deserialize)]
        struct Req {
            envelope: Value,
            secret: String,
            #[serde(default)]
            expected_room_id: Option<String>,
            #[serde(default)]
            require_capability_token: bool,
            #[serde(default)]
            now_ms: Option<u64>,
            #[serde(default)]
            policy: collaboration::SyncPolicyConfig,
        }
        let req: Req = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match collaboration::verify_sync_envelope(
            &req.envelope,
            &req.secret,
            req.expected_room_id.as_deref(),
            req.require_capability_token,
            req.now_ms,
            &req.policy,
        ) {
            Ok(res) => into_c_string(res.to_string()),
            Err(e) => json_err(&e.to_string()),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn space_layer_free_string(ptr: *mut c_char) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !ptr.is_null() {
            let _ = CString::from_raw(ptr);
        }
    }));
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn sample_policy() -> SpaceLayerPolicy {
        serde_json::from_str(include_str!("../../../read-data/space-layer-policy.json"))
            .expect("space-layer-policy.json parses")
    }

    #[test]
    fn blake3_identity_and_tamper_rejection() {
        let pol = sample_policy();
        let doc = json!({
            "kind": "space-layer-snapshot-v1",
            "space_id": "space:demo",
            "items": [
                {
                    "item_id": "c1",
                    "space_id": "space:demo",
                    "layer_id": "layer:alice",
                    "actor_id": "alice",
                    "made_by": "alice",
                    "computer": "mac-a",
                    "updated_at": 100.0,
                    "version": 1
                },
                {
                    "item_id": "c2",
                    "space_id": "space:demo",
                    "layer_id": "layer:stranger",
                    "actor_id": "stranger",
                    "made_by": "stranger",
                    "computer": "mac-a",
                    "updated_at": 100.0,
                    "version": 1
                }
            ]
        })
        .to_string();
        let ident = compute_identity(doc.as_bytes(), &pol.identity_prefix);
        assert!(ident.starts_with("1f:"));

        // Valid merge applies alice and rejects stranger
        let ok = merge_verified_snapshot(&LwwMergeRequest {
            policy: pol.clone(),
            claimed_identity: ident.clone(),
            payload: doc.clone(),
            existing: vec![],
            writable_actors: vec!["alice".into()],
        })
        .unwrap();
        assert_eq!(ok.applied, 1);
        assert_eq!(ok.rejected_unauthorized, 1);

        // Tampered payload fails closed
        let tampered = doc.replace("space:demo", "space:evil");
        let err = merge_verified_snapshot(&LwwMergeRequest {
            policy: pol,
            claimed_identity: ident,
            payload: tampered,
            existing: vec![],
            writable_actors: vec!["alice".into()],
        })
        .unwrap_err();
        assert!(err.contains("BLAKE3 identity mismatch"));
    }

    #[test]
    fn member_now_enforces_fail_closed_roles_and_revocation() {
        let pol = sample_policy();
        let viewer = eval_member_now(&MemberNowRequest {
            policy: pol.clone(),
            space_id: "s1".into(),
            actor_id: "v1".into(),
            role: "readonly".into(),
            state: "member".into(),
            invited: true,
            held_access: vec![],
            revoked_at: None,
            expires_at: None,
            now: 100.0,
            space_owner: None,
            space_join_rows: None,
        });
        assert!(viewer.is_member && viewer.can_read && !viewer.can_write);

        let revoked = eval_member_now(&MemberNowRequest {
            policy: pol,
            space_id: "s1".into(),
            actor_id: "bob".into(),
            role: "member".into(),
            state: "member".into(),
            invited: true,
            held_access: vec![],
            revoked_at: Some(90.0),
            expires_at: None,
            now: 100.0,
            space_owner: None,
            space_join_rows: None,
        });
        assert!(!revoked.is_member && !revoked.can_read && revoked.state == "revoked");
    }

    #[test]
    fn filter_layers_isolates_actor_and_hides_expired_and_deleted() {
        let items = vec![
            json!({"item_id": "1", "space_id": "s1", "layer_id": "l1", "actor_id": "alice", "made_by": "alice", "kind": "cursor", "hidden": false, "deleted": false, "expires_at": null})
                .as_object().unwrap().clone(),
            json!({"item_id": "2", "space_id": "s1", "layer_id": "l2", "actor_id": "ai:1", "made_by": "ai:1", "kind": "card", "hidden": false, "deleted": false, "expires_at": 50.0})
                .as_object().unwrap().clone(),
            json!({"item_id": "3", "space_id": "s1", "layer_id": "l2", "actor_id": "ai:1", "made_by": "ai:1", "kind": "card", "hidden": false, "deleted": false, "expires_at": 200.0})
                .as_object().unwrap().clone(),
        ];
        let res = eval_filter_layers(&FilterLayersRequest {
            items,
            actor_ids: Some(vec!["ai:1".into()]),
            space_ids: Some(vec!["s1".into()]),
            layer_ids: None,
            kinds: None,
            include_hidden: false,
            include_expired: false,
            include_deleted: false,
            created_after: None,
            created_before: None,
            now: 100.0,
        });
        assert_eq!(res.kept_indices, vec![2]);
        assert!(res.time_filtered);

        let timed_items = vec![
            json!({"item_id": "a", "space_id": "s1", "layer_id": "l1", "actor_id": "ai:1", "made_by": "ai:1", "kind": "card", "hidden": false, "deleted": false, "created_at": 10.0})
                .as_object().unwrap().clone(),
            json!({"item_id": "b", "space_id": "s1", "layer_id": "l1", "actor_id": "ai:1", "made_by": "ai:1", "kind": "card", "hidden": false, "deleted": false, "updated_at": 50.0})
                .as_object().unwrap().clone(),
            json!({"item_id": "c", "space_id": "s1", "layer_id": "l1", "actor_id": "ai:1", "made_by": "ai:1", "kind": "card", "hidden": false, "deleted": false, "created_at": 90.0})
                .as_object().unwrap().clone(),
        ];
        let timed = eval_filter_layers(&FilterLayersRequest {
            items: timed_items,
            actor_ids: None,
            space_ids: None,
            layer_ids: None,
            kinds: None,
            include_hidden: false,
            include_expired: false,
            include_deleted: false,
            created_after: Some(25.0),
            created_before: Some(75.0),
            now: 100.0,
        });
        assert_eq!(timed.kept_indices, vec![1]);
    }

    #[test]
    fn cursor_algebra_handles_liveness_grab_and_palette_colour() {
        let pol = sample_policy();
        let res = eval_cursor_algebra(&CursorAlgebraRequest {
            policy: pol,
            now: 100.0,
            local_computer: "mac-1".into(),
            colour_key: Some("Neon".into()),
            rows: vec![
                CursorRowInput {
                    id: "p1".into(),
                    actor: "brian".into(),
                    actor_kind: "person".into(),
                    computer: "mac-1".into(),
                    x: Some(300.0),
                    y: Some(400.0),
                    held_by: None,
                    updated_at: 99.5,
                },
                CursorRowInput {
                    id: "ai:neon".into(),
                    actor: "Neon".into(),
                    actor_kind: "ai".into(),
                    computer: "mac-1".into(),
                    x: Some(310.0),
                    y: Some(410.0),
                    held_by: Some("p1".into()),
                    updated_at: 99.8,
                },
                CursorRowInput {
                    id: "p_old".into(),
                    actor: "ghost".into(),
                    actor_kind: "person".into(),
                    computer: "mac-1".into(),
                    x: Some(10.0),
                    y: Some(10.0),
                    held_by: None,
                    updated_at: 90.0,
                },
            ],
        });
        assert!(res.colour.as_deref().unwrap().starts_with('#'));
        assert!(res.person_holds_ai);
        assert_eq!(res.newest_local_person_id.as_deref(), Some("p1"));
        assert_eq!(res.live_ids.len(), 2);
        assert_eq!(res.stale_ids, vec!["p_old".to_string()]);
        assert_eq!(res.live_count, 2);
        assert_eq!(res.stale_count, 1);
        assert_eq!(res.held_by_map.get("ai:neon").map(|s| s.as_str()), Some("p1"));
    }

    #[test]
    fn infinite_cursor_algebra_scales_across_1024_cursors_actors_and_computers() {
        let pol = sample_policy();
        let kinds = ["person", "ai", "script", "raccoon", "finger"];
        let mut rows = Vec::with_capacity(1024);
        for i in 0..1024usize {
            let kind = kinds[i % kinds.len()];
            let actor = format!("{kind}-{}", i / 10);
            let computer = format!("node-{}", i % 16);
            rows.push(CursorRowInput {
                id: format!("{computer}|{actor}:ptr-{i}"),
                actor,
                actor_kind: kind.to_string(),
                computer,
                x: Some((i % 1920) as f64),
                y: Some(((i * 3) % 1080) as f64),
                held_by: None,
                updated_at: 1000.0 - ((i % 10) as f64) * 0.05,
            });
        }
        let res = eval_cursor_algebra(&CursorAlgebraRequest {
            policy: pol,
            now: 1000.1,
            local_computer: "node-0".into(),
            colour_key: None,
            rows,
        });
        assert!(res.ok);
        assert_eq!(res.live_count, 1024);
        assert_eq!(res.stale_count, 0);
        assert_eq!(res.computer_counts.len(), 16);
        assert_eq!(res.newest_local_by_kind.len(), 5);
        assert!(res.newest_local_by_kind.contains_key("raccoon"));
        assert_eq!(res.resolved_colours.len(), 1024);
        // Verify infinite palette produces high colour diversity far beyond the 8-colour fixed palette
        let distinct: HashSet<&String> = res.resolved_colours.values().collect();
        assert!(distinct.len() >= 900, "expected >=900 distinct colours across 1024 cursors, got {}", distinct.len());
    }

    fn sample_layer(id: &str, space_id: &str, order: i64, opacity: f64) -> LayerNode {
        LayerNode {
            id: id.into(),
            space_id: space_id.into(),
            title: id.into(),
            parent_id: None,
            visible: true,
            opacity,
            blend_mode: "normal".into(),
            locked: false,
            selected: false,
            order,
            look_ref: None,
            actor_id: None,
            made_by: None,
            is_group: false,
            solo: false,
            merged_from_layers: vec![],
            archived: false,
            metadata: Map::new(),
        }
    }

    fn base_algebra_req(op: &str, layers: Vec<LayerNode>, items: Vec<Map<String, Value>>) -> LayerAlgebraRequest {
        LayerAlgebraRequest {
            op: op.into(),
            layers,
            items,
            space_id: Some("space:1".into()),
            layer_id: None,
            layer_ids: vec![],
            source_layer_ids: vec![],
            target_layer_id: None,
            ordered_layer_ids: vec![],
            opacity: None,
            mode: None,
            preserve_provenance: true,
            group_title: None,
            group_id: None,
            new_title: None,
            new_layer_id: None,
            look_ref: None,
            now: Some(1000.0),
        }
    }

    #[test]
    fn layer_algebra_opacity_view_all_and_look_ref() {
        let pol = sample_policy();
        assert_eq!(pol.layer_defaults.opacity, 1.0);
        assert_eq!(pol.layer_defaults.blend_mode, "normal");
        assert!(pol.blend_modes.contains(&"multiply".to_string()));

        let mut l1 = sample_layer("l1", "space:1", 0, 1.0);
        let mut l2 = sample_layer("l2", "space:1", 1, 0.35);
        l1.solo = true;
        l2.visible = false;

        // Set custom opacity on l1 (clamps >1.0 and <0.0; rejects NaN)
        let mut req = base_algebra_req("set_opacity", vec![l1, l2], vec![]);
        req.layer_id = Some("l1".into());
        req.opacity = Some(0.62);
        let res = eval_layer_algebra(&req).unwrap();
        assert!((res.layers[0].opacity - 0.62).abs() < 1e-9);

        let mut nan_req = base_algebra_req("set_opacity", res.layers.clone(), vec![]);
        nan_req.layer_id = Some("l1".into());
        nan_req.opacity = Some(f64::NAN);
        assert!(eval_layer_algebra(&nan_req).is_err());

        // view_all restores visibility & clears solo WITHOUT clobbering 0.62 or 0.35 opacity
        let va_req = base_algebra_req("view_all", res.layers, vec![]);
        let va = eval_layer_algebra(&va_req).unwrap();
        assert!(va.layers.iter().all(|l| l.visible && !l.solo));
        assert!((va.layers[0].opacity - 0.62).abs() < 1e-9);
        assert!((va.layers[1].opacity - 0.35).abs() < 1e-9);

        // set_layer_look sets and clears look_ref cleanly
        let mut lk_req = base_algebra_req("set_layer_look", va.layers, vec![]);
        lk_req.layer_id = Some("l2".into());
        lk_req.look_ref = Some("look:warm-paper".into());
        let lk = eval_layer_algebra(&lk_req).unwrap();
        assert_eq!(lk.layers[1].look_ref.as_deref(), Some("look:warm-paper"));
    }

    #[test]
    fn layer_algebra_select_merge_flatten_group_duplicate_reorder_closure() {
        let layers = vec![
            sample_layer("l1", "space:1", 0, 1.0),
            sample_layer("l2", "space:1", 1, 0.8),
            sample_layer("l3", "space:1", 2, 0.5),
        ];
        let items = vec![
            json!({"item_id": "i1", "space_id": "space:1", "layer_id": "l1", "actor_id": "alice", "made_by": "alice", "kind": "stroke", "version": 1})
                .as_object().unwrap().clone(),
            json!({"item_id": "i2", "space_id": "space:1", "layer_id": "l2", "actor_id": "ai:nova", "made_by": "ai:nova", "kind": "card", "version": 1})
                .as_object().unwrap().clone(),
            json!({"item_id": "i3", "space_id": "space:1", "layer_id": "l3", "actor_id": "raccoon:bandit", "made_by": "raccoon:bandit", "kind": "stroke", "version": 1})
                .as_object().unwrap().clone(),
        ];

        // Multi-select: replace -> add -> toggle
        let mut sel = base_algebra_req("select_layers", layers, items);
        sel.layer_ids = vec!["l1".into()];
        sel.mode = Some("replace".into());
        let r1 = eval_layer_algebra(&sel).unwrap();
        assert_eq!(r1.selected_layer_ids, vec!["l1"]);

        let mut sel_add = base_algebra_req("select_layers", r1.layers, r1.items);
        sel_add.layer_ids = vec!["l2".into()];
        sel_add.mode = Some("add".into());
        let r2 = eval_layer_algebra(&sel_add).unwrap();
        assert_eq!(r2.selected_layer_ids, vec!["l1", "l2"]);

        // Merge selected (l1, l2) into l1 preserving provenance & undo_record
        let mut mrg = base_algebra_req("merge_layers", r2.layers, r2.items);
        mrg.source_layer_ids = vec!["l1".into(), "l2".into()];
        mrg.target_layer_id = Some("l1".into());
        let r3 = eval_layer_algebra(&mrg).unwrap();
        assert_eq!(r3.merged_from_layers, vec!["l2"]);
        assert!(r3.undo_record.is_some());
        let l1_after = r3.layers.iter().find(|l| l.id == "l1").unwrap();
        assert_eq!(l1_after.merged_from_layers, vec!["l2"]);
        let l2_after = r3.layers.iter().find(|l| l.id == "l2").unwrap();
        assert!(l2_after.archived && !l2_after.visible);
        let moved_i2 = r3.items.iter().find(|it| it["item_id"] == "i2").unwrap();
        assert_eq!(moved_i2["layer_id"], "l1");
        assert_eq!(moved_i2["made_by"], "ai:nova");
        assert_eq!(moved_i2["original_layer_id"], "l2");

        // Duplicate merged l1 -> closure holds
        let mut dup = base_algebra_req("duplicate_layer", r3.layers, r3.items);
        dup.layer_id = Some("l1".into());
        dup.new_title = Some("Merged Backup".into());
        let r4 = eval_layer_algebra(&dup).unwrap();
        let copy_id = r4.affected_layer_id.clone().unwrap();
        assert_eq!(copy_id, "l1:copy");
        assert_eq!(r4.items.iter().filter(|it| it["layer_id"] == copy_id).count(), 2);

        // Group l1 and l3
        let mut grp = base_algebra_req("group_layers", r4.layers, r4.items);
        grp.layer_ids = vec!["l1".into(), "l3".into()];
        grp.group_title = Some("Notes Group".into());
        let r5 = eval_layer_algebra(&grp).unwrap();
        let gid = r5.affected_layer_id.clone().unwrap();
        assert_eq!(r5.layers.iter().find(|l| l.id == "l1").unwrap().parent_id.as_deref(), Some(gid.as_str()));
        assert_eq!(r5.layers.iter().find(|l| l.id == "l3").unwrap().parent_id.as_deref(), Some(gid.as_str()));

        // Reorder
        let mut reo = base_algebra_req("reorder_layers", r5.layers, r5.items);
        reo.ordered_layer_ids = vec!["l3".into(), copy_id.clone(), "l1".into()];
        let r6 = eval_layer_algebra(&reo).unwrap();
        assert_eq!(r6.layers[0].id, "l3");
        assert_eq!(r6.layers[1].id, copy_id);
        assert_eq!(r6.layers[2].id, "l1");

        // Flatten entire space:1 into flat:all
        let mut flt = base_algebra_req("flatten_layers", r6.layers, r6.items);
        flt.target_layer_id = Some("flat:all".into());
        let r7 = eval_layer_algebra(&flt).unwrap();
        assert_eq!(r7.affected_layer_id.as_deref(), Some("flat:all"));
        assert!(r7.items.iter().all(|it| it["layer_id"] == "flat:all"));
        // Every original actor made_by is still intact!
        let actors: HashSet<&str> = r7.items.iter().filter_map(|it| it["made_by"].as_str()).collect();
        assert!(actors.contains("alice") && actors.contains("ai:nova") && actors.contains("raccoon:bandit"));
    }

    #[test]
    fn gesture_tracker_fingers_affine_gaze_steering_and_attention_rows() {
        use crate::gesture_tracker::*;
        use std::collections::HashMap;

        // 1. PalmNormalizedTracker: 5-frame ready -> pinch down (3 frames) -> drag -> up -> 2-finger scroll
        let mut tr = PalmNormalizedTracker::new();
        for _ in 0..4 {
            assert_eq!(tr.feed(Point { x: 0.5, y: 0.5 }, 0.7, false).unwrap().action, "idle");
        }
        assert_eq!(tr.feed(Point { x: 0.5, y: 0.5 }, 0.7, false).unwrap().action, "move");
        assert_eq!(tr.feed(Point { x: 0.5, y: 0.5 }, 0.2, false).unwrap().action, "idle");
        assert_eq!(tr.feed(Point { x: 0.5, y: 0.5 }, 0.2, false).unwrap().action, "idle");
        assert_eq!(tr.feed(Point { x: 0.5, y: 0.5 }, 0.2, false).unwrap().action, "down");
        assert_eq!(tr.feed(Point { x: 0.6, y: 0.55 }, 0.25, false).unwrap().action, "drag");
        assert_eq!(tr.feed(Point { x: 0.6, y: 0.55 }, 0.6, false).unwrap().action, "up");
        for _ in 0..3 {
            assert_eq!(tr.feed(Point { x: 0.5, y: 0.5 }, 0.7, true).unwrap().action, "idle");
        }
        assert_eq!(tr.feed(Point { x: 0.5, y: 0.5 }, 0.7, true).unwrap().action, "idle");
        let sc = tr.feed(Point { x: 0.5, y: 0.45 }, 0.7, true).unwrap();
        assert_eq!(sc.action, "scroll");
        assert!(sc.dy > 0);

        // 2. PoseGate + 9-pt AffineGazeCalibrator + degeneracy reject
        let mut pg = PoseGate::default();
        assert!(!pg.update("palm", 1.0).unwrap());
        assert!(!pg.update("palm", 1.5).unwrap());
        assert!(pg.update("palm", 1.76).unwrap());
        assert!(!pg.update("palm", 2.5).unwrap()); // fires once per hold

        let mut cal = AffineGazeCalibrator::new();
        let good_pts: Vec<Point> = (0..9)
            .map(|i| {
                let t = AffineGazeCalibrator::target(i).unwrap();
                Point { x: t.x * 0.4 + 0.1, y: t.y * 0.3 + 0.2 }
            })
            .collect();
        assert!(cal.fit(Some(&good_pts)).unwrap());
        let p_mid = cal.predict(Point { x: 0.3, y: 0.35 });
        assert!((p_mid.x - 0.5).abs() < 0.02 && (p_mid.y - 0.5).abs() < 0.02);

        // Collinear samples must be rejected fail-closed
        let bad_pts = vec![Point { x: 0.5, y: 0.5 }; 9];
        assert!(!cal.fit(Some(&bad_pts)).unwrap());

        // 3. GestureBindingTable + fixture-only fence + SteeringController
        let tbl = GestureBindingTable::from_json_str(include_str!(
            "../../../read-data/default-gestures.json"
        ))
        .unwrap();
        assert!(assert_fixture_only(Some("system"), true, None, false).is_err());
        let mut steer = SteeringController::new(tbl, "viewport_3d", true);
        let s1 = steer
            .step_frame(100.0, None, None, Some(25.0), true, None, Some(10.0), 1.0, "fixture")
            .unwrap();
        assert!(s1["send_input"].as_bool().unwrap());
        assert!(s1["steer"].as_f64().unwrap() > 0.0);
        let s_lost = steer
            .step_frame(400.0, None, None, None, false, None, None, 1.0, "fixture")
            .unwrap();
        assert_eq!(s_lost["send_input"], false);
        assert_eq!(s_lost["steer"], 0.0);

        // 4. Attention rows: point, hover, gaze, struggle
        let samples = vec![
            CursorSample { actor: "alice".into(), x: 100.0, y: 100.0, time: 0.0, id: Some("c1".into()), display_id: None, pinched: false },
            CursorSample { actor: "alice".into(), x: 130.0, y: 100.0, time: 0.3, id: Some("c1".into()), display_id: None, pinched: false },
            CursorSample { actor: "alice".into(), x: 100.0, y: 100.0, time: 0.6, id: Some("c1".into()), display_id: None, pinched: false },
            CursorSample { actor: "alice".into(), x: 130.0, y: 100.0, time: 0.9, id: Some("c1".into()), display_id: None, pinched: false },
            CursorSample { actor: "alice".into(), x: 100.0, y: 100.0, time: 1.3, id: Some("c1".into()), display_id: None, pinched: false },
        ];
        let ph = point_and_hover_from_cursors(&samples, 16.0, 0.6, 40.0, "display:primary");
        assert!(ph.iter().any(|r| r["kind"] == "point"));
        assert!(ph.iter().any(|r| r["kind"] == "hover"));
        let st = detect_struggle_from_cursors(&samples, 1.2, 42.0, 3, 80.0, "display:primary");
        assert_eq!(st.len(), 1);
        assert_eq!(st[0]["kind"], "struggle");
        let gz = gaze_to_attention_row("alice", Point { x: 0.5, y: 0.5 }, None, (1920.0, 1080.0), "display:primary", 48.0, 1.0).unwrap();
        assert_eq!(gz["kind"], "gaze");

        // 5. FingerTracker + V73 3D verbs + fixture-only refusal of mode="system"
        assert!(FingerTracker::new("brian", "system", true, (0.0, 0.0, 1920.0, 1080.0), None).is_err());
        let mut ft = FingerTracker::new("brian", "virtual", true, (0.0, 0.0, 1920.0, 1080.0), Some(1234)).unwrap();
        let mut lms = vec![Point3D { x: 0.5, y: 0.8, z: 0.0 }; 21];
        lms[0] = Point3D { x: 0.5, y: 0.8, z: 0.0 }; // wrist
        lms[5] = Point3D { x: 0.48, y: 0.6, z: 0.0 }; // index mcp
        lms[8] = Point3D { x: 0.48, y: 0.3, z: -0.05 }; // index tip extended
        lms[9] = Point3D { x: 0.5, y: 0.6, z: 0.0 }; // middle mcp
        lms[12] = Point3D { x: 0.5, y: 0.62, z: 0.0 }; // curled
        lms[13] = Point3D { x: 0.52, y: 0.6, z: 0.0 };
        lms[16] = Point3D { x: 0.52, y: 0.62, z: 0.0 };
        lms[17] = Point3D { x: 0.54, y: 0.6, z: 0.0 };
        lms[20] = Point3D { x: 0.54, y: 0.62, z: 0.0 };
        lms[4] = Point3D { x: 0.42, y: 0.55, z: 0.0 }; // thumb
        let out = ft.step(&[("R".into(), lms)], 1.0, 1.0).unwrap();
        assert_eq!(out["cursors"].as_array().unwrap().len(), 5);
        assert!(out["verbs_3d"].as_array().unwrap().iter().any(|v| v["verb"] == "point"));
        let _ = HashMap::<String, bool>::new();
    }

    #[test]
    fn multimodal_fsm_blinks_wink_blendshape_head_combo_and_gaze_speech_fusion() {
        use crate::multimodal_fsm::*;
        use std::collections::HashMap;

        let mut fsm = MultimodalGestureFSM::from_config_json_str(include_str!(
            "../../../read-data/default-gestures.json"
        ))
        .unwrap();

        // Feed steady open gaze so targetHistory builds 80ms pre-onset anchor
        for i in 0..8 {
            let fr = MultimodalFrame {
                t_ms: i as f64 * 30.0,
                gaze_xy: Some([400.0, 300.0]),
                gaze_confidence: 0.95,
                ..Default::default()
            };
            fsm.step(&fr).unwrap();
        }

        // Hard blink (400ms closed with squint >= 0.35) -> pointer.click_at_gaze
        let mut bs_closed = HashMap::new();
        bs_closed.insert("eyeBlinkLeft".into(), 0.85);
        bs_closed.insert("eyeBlinkRight".into(), 0.88);
        bs_closed.insert("eyeSquintLeft".into(), 0.50);
        bs_closed.insert("eyeSquintRight".into(), 0.50);
        fsm.step(&MultimodalFrame {
            t_ms: 300.0,
            gaze_xy: Some([410.0, 310.0]),
            blendshapes: bs_closed.clone(),
            ..Default::default()
        })
        .unwrap();
        let fired_hard = fsm
            .step(&MultimodalFrame {
                t_ms: 700.0,
                gaze_xy: Some([400.0, 300.0]),
                blendshapes: HashMap::new(),
                ..Default::default()
            })
            .unwrap();
        assert!(fired_hard.iter().any(|a| a.detector_id == "hard_blink"));

        // Blendshape formula parser
        let mut bs_brow = HashMap::new();
        bs_brow.insert("browInnerUp".into(), 0.75);
        assert!(evaluate_blendshape_formula(
            "browInnerUp >= 0.65 && eyeBlinkLeft < 0.35 && eyeBlinkRight < 0.35",
            &bs_brow
        )
        .unwrap());

        // Double blink (after gap expires past triple_blink window)
        let mut b_blink = HashMap::new();
        b_blink.insert("eyeBlinkLeft".into(), 0.85);
        b_blink.insert("eyeBlinkRight".into(), 0.85);
        // Pulse 1: 1500..1620
        fsm.step(&MultimodalFrame { t_ms: 1500.0, blendshapes: b_blink.clone(), ..Default::default() }).unwrap();
        fsm.step(&MultimodalFrame { t_ms: 1620.0, ..Default::default() }).unwrap();
        // Pulse 2: 1780..1900
        fsm.step(&MultimodalFrame { t_ms: 1780.0, blendshapes: b_blink, ..Default::default() }).unwrap();
        fsm.step(&MultimodalFrame { t_ms: 1900.0, ..Default::default() }).unwrap();
        // Flush after max_gap_ms (420ms)
        let fired_dbl = fsm.step(&MultimodalFrame { t_ms: 2400.0, ..Default::default() }).unwrap();
        assert!(fired_dbl.iter().any(|a| a.detector_id == "double_blink"));

        // Combo: eye:fixation + sound:single_snap
        for i in 0..4 {
            fsm.step(&MultimodalFrame {
                t_ms: 3000.0 + i as f64 * 30.0,
                gaze_xy: Some([500.0, 400.0]),
                gaze_confidence: 0.9,
                ..Default::default()
            })
            .unwrap();
        }
        let combo_fired = fsm
            .push_external_event("sound:single_snap", 3120.0, json!({}))
            .unwrap();
        assert!(combo_fired.iter().any(|a| a.detector_id == "look_plus_snap"));

        // GazeSpeechFusionResolver + benchmark_gaze_candidates
        let mut resolver = GazeSpeechFusionResolver::new(GazeSpeechFusionPolicy::default());
        for i in 0..4 {
            resolver
                .push_gaze_sample(GazeSample {
                    t_ms: 1000.0 + i as f64 * 40.0,
                    x: 220.0 + i as f64,
                    y: 120.0,
                    confidence: 0.92,
                    display_id: "display:primary".into(),
                })
                .unwrap();
        }
        let targets = vec![
            FusionTarget {
                target_id: "btn:send".into(),
                label: "Send".into(),
                rect: TargetRect { x: 180.0, y: 100.0, w: 90.0, h: 40.0 },
                display_id: None,
            },
            FusionTarget {
                target_id: "btn:cancel".into(),
                label: "Cancel".into(),
                rect: TargetRect { x: 600.0, y: 100.0, w: 90.0, h: 40.0 },
                display_id: None,
            },
        ];
        let res = resolver
            .resolve_deictic_target("click that one", 1200.0, &targets, "display:primary", None)
            .unwrap();
        assert_eq!(res["selected_target"]["target_id"], "btn:send");

        let bench = benchmark_gaze_candidates(
            &[
                GazeCandidateInput {
                    candidate_id: "fast_accurate".into(),
                    predictions: vec![CandidatePrediction {
                        trial_id: "t1".into(),
                        x: 205.0,
                        y: 105.0,
                        latency_ms: 8.0,
                        selected_target_id: Some("btn:send".into()),
                    }],
                },
                GazeCandidateInput {
                    candidate_id: "slow_off".into(),
                    predictions: vec![CandidatePrediction {
                        trial_id: "t1".into(),
                        x: 350.0,
                        y: 250.0,
                        latency_ms: 40.0,
                        selected_target_id: Some("btn:cancel".into()),
                    }],
                },
            ],
            &[GroundTruthTrial {
                trial_id: "t1".into(),
                true_x: 200.0,
                true_y: 100.0,
                true_target_id: "btn:send".into(),
            }],
            &GazeSpeechFusionPolicy::default(),
        );
        assert_eq!(bench["winner"], "fast_accurate");
    }

    #[test]
    fn dexter_protocol_106_msgpack_gestures_lane_and_url_security() {
        use crate::dexter_lane::*;

        // 1. Encode/decode msgpack server_config & actions roundtrip
        let mut sched = BTreeMap::new();
        sched.insert("request_stride".into(), MpVal::Int(4));
        sched.insert("images_per_request".into(), MpVal::Int(2));
        sched.insert("image_stride".into(), MpVal::Int(1));
        sched.insert("image_on_every_capture".into(), MpVal::Bool(true));
        let mut play = BTreeMap::new();
        play.insert("button_threshold".into(), MpVal::Float(0.5));
        play.insert("cursor_deadzone".into(), MpVal::Float(0.01));
        play.insert("scroll_threshold".into(), MpVal::Float(0.5));
        play.insert("scroll_gain".into(), MpVal::Float(1.0));
        let mut combine = BTreeMap::new();
        combine.insert("name".into(), MpVal::Str("play_steps".into()));
        let mut sc = BTreeMap::new();
        sc.insert("type".into(), MpVal::Str("server_config".into()));
        sc.insert("protocol_version".into(), MpVal::Int(106));
        sc.insert("control_hz".into(), MpVal::Int(30));
        sc.insert("image_schedule".into(), MpVal::Map(sched));
        sc.insert("play".into(), MpVal::Map(play));
        sc.insert("combine".into(), MpVal::Map(combine));
        let mut bytes = Vec::new();
        mp_encode(&MpVal::Map(sc), &mut bytes);
        let decoded = decode_server_message(&bytes).unwrap();
        assert!(matches!(decoded, ServerMessage::ServerConfig(ref c) if c.control_hz == 30));

        // Client encoder produces valid msgpack
        let obs_bytes = pack_obs("pt_abc123", b"jpeg", [0.5, 0.5, 0.0, 0.0, 0.0], 1, 0.033, true).unwrap();
        assert!(mp_decode(&obs_bytes).is_ok());

        // 2. Gesture classification + hold -> drag conversion
        let cap = Rect { x: 0, y: 0, w: 1000, h: 800 };
        let mut lane = DexterLane::new(cap, Some((100, 100)));
        let g_hold = classify_dexter_rows(&[[0.2, 0.2, 0.9, 0.0, 0.0], [0.2, 0.2, 0.9, 0.0, 0.0]], false, 0.5, 0.5, 1.0).unwrap();
        assert_eq!(g_hold.kind, "hold");
        assert!(lane.lines(&g_hold).is_empty());
        let g_rel = classify_dexter_rows(&[[0.4, 0.4, 0.0, 0.0, 0.0]], true, 0.5, 0.5, 1.0).unwrap();
        assert_eq!(g_rel.kind, "release");
        assert_eq!(lane.lines(&g_rel), vec!["drag 200 160 400 320"]);

        // 3. URL validation refuses credentials, non-/ws, cleartext remote check
        assert!(check_dexter_url("ws://127.0.0.1:8765/ws").is_ok());
        assert!(check_dexter_url("ws://secret:pass@127.0.0.1:8765/ws").is_err());
        assert!(check_dexter_url("wss://host/other").is_err());
        assert!(!cleartext_remote("ws://127.0.0.1:8765/ws"));
        assert!(cleartext_remote("ws://example.com:8765/ws"));
    }

    #[test]
    fn sync_transports_replay_comments_and_workspace_cursors() {
        use crate::collaboration::*;

        // 1. Sync transports: address classifier + heavy compute leak block + HMAC sign/verify + failover
        assert_eq!(classify_peer_address("100.64.10.2:9000").network, "tailscale_cgnat");
        assert_eq!(classify_peer_address("mac.tailnet.ts.net").network, "tailscale_magicdns");
        assert!(!classify_peer_address("8.8.8.8").ok);
        assert!(!classify_peer_address("010.0.0.1").ok);

        let sp = SyncPolicyConfig::default();
        assert!(assert_no_heavy_compute_leak(&json!({"op": "stt", "payload": {}}), &sp).is_err());
        assert!(assert_no_heavy_compute_leak(&json!({"op": "pin_card", "payload": {"audioBytes": "abc"}}), &sp).is_err());
        let delta = json!({"op": "update_cursor", "payload": {"x": 120, "y": 340}});
        let mut coord = HybridSyncCoordinator::new("hybrid_failover", "room:1", "actor:brian", "person", Some("s3cr3t".into()), sp.clone()).unwrap();
        coord.add_peer("p1", "100.100.1.2:4433", false).unwrap(); // peer offline -> triggers failover!
        let sent = coord.send_delta(&delta).unwrap();
        assert_eq!(sent["transport"], "cloud_sync");
        assert_eq!(sent["failovered_from"], "tailscale_p2p");
        verify_sync_envelope(&sent["envelope"], "s3cr3t", Some("room:1"), true, None, &sp).unwrap();

        // 2. SessionReplayStore with native layer_algebra replay
        let mut store = SessionReplayStore::new(None).unwrap();
        store.append_event("sess-demo", "stroke_add", "alice", json!({"item_id": "s1", "layer_id": "l1", "x": 10, "y": 20}).as_object().unwrap().clone(), Some(1000)).unwrap();
        store.append_event("sess-demo", "layer_set_opacity", "alice", json!({"layer_id": "l1", "opacity": 0.45}).as_object().unwrap().clone(), Some(2000)).unwrap();
        let snap = store.save_session_snapshot("sess-demo", "Demo Session", Map::new(), Some(2500)).unwrap();
        assert!(snap["identity"].as_str().unwrap().starts_with("1f:"));
        let r_early = store.replay_session("sess-demo", Some(1500)).unwrap();
        assert_eq!(r_early["applied_events"], 1);
        assert_eq!(r_early["layers"][0]["opacity"], 1.0);
        let r_end = store.replay_session("sess-demo", None).unwrap();
        assert_eq!(r_end["applied_events"], 2);
        assert!((r_end["layers"][0]["opacity"].as_f64().unwrap() - 0.45).abs() < 1e-6);

        // 3. CursorCommentHub: guard + track + speak_to_cursor + reply
        let mut chub = CursorCommentHub::new(CursorCommentsPolicy::default(), Some("tok123".into()), None);
        assert!(chub.verify_request_guard(Some("wrong"), Some("localhost"), None).is_err());
        assert!(chub.verify_request_guard(Some("tok123"), Some("evil.com"), None).is_err());
        chub.verify_request_guard(Some("tok123"), Some("localhost:8080"), None).unwrap();
        chub.track_cursor("doc:1", "document", "ai:nova", "agent", 250.0, 400.0, Some("p3"), Some(1000)).unwrap();
        let spoke = chub.speak_to_cursor("doc:1", "ai:nova", "tighten this paragraph", "brian", "person", Some(1100)).unwrap();
        assert_eq!(spoke["dispatched"], true);
        let tid = spoke["thread"]["thread_id"].as_str().unwrap();
        let replied = chub.reply_comment(tid, "Done!", "ai:nova", "agent", false, Some("resolved"), Some(1200)).unwrap();
        assert_eq!(replied["state"], "resolved");

        // 4. WorkspaceCursorHub: coalesce, bounds, prune_stale, deltas_since
        let mut whub = WorkspaceCursorHub::new(WorkspaceCursorPolicy::default());
        let (_, ch1) = whub.upsert_cursor("ws:1", "ed:1", "code_editor", "brian", "person", 0.5, 0.5, "normalized_0_1", 1000.0, "Brian", "L42", "active", None).unwrap();
        assert!(ch1);
        let (_, ch2) = whub.upsert_cursor("ws:1", "ed:1", "code_editor", "brian", "person", 0.5001, 0.5001, "normalized_0_1", 1100.0, "Brian", "L42", "active", None).unwrap();
        assert!(!ch2); // coalesced within epsilon!
        assert!(whub.upsert_cursor("ws:1", "ed:1", "code_editor", "brian", "person", 1.5, 0.5, "normalized_0_1", 1200.0, "", "", "active", None).is_err());
        let pruned = whub.prune_stale(20_000.0);
        assert_eq!(pruned.len(), 1);
        assert_eq!(whub.deltas_since(0)["deltas"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn loads_all_real_read_data_policies_and_blocks_camelcase_audio_buffer() {
        use crate::collaboration::*;
        use crate::gesture_tracker::*;
        use crate::multimodal_fsm::*;

        // 1. REAL read-data/sync-policies.json (map shapes + camelCase audioBuffer!)
        let sync_pol: SyncPolicyConfig =
            serde_json::from_str(include_str!("../../../read-data/sync-policies.json")).unwrap();
        assert!(sync_pol.heavy_compute_workloads.contains("stt"));
        assert!(sync_pol.transport_modes.contains("hybrid_failover"));
        assert!(assert_no_heavy_compute_leak(
            &json!({"op": "update_cursor", "payload": {"audioBuffer": "pcm..."}}),
            &sync_pol
        )
        .is_err());

        // 2. REAL read-data/settings.json -> FingerTrackerSettings
        let ft_settings: FingerTrackerSettings =
            serde_json::from_str(include_str!("../../../read-data/settings.json")).unwrap();
        assert_eq!(ft_settings.fingertips.get("index"), Some(&8));
        assert!((ft_settings.pinch.close - 0.3).abs() < 1e-9);
        assert_eq!(ft_settings.verbs_3d.len(), 4);

        // 3. REAL read-data/cursor-comments-policy.json, workspace-cursor-policy.json, gaze-speech-fusion-policy.json
        let cc_pol: CursorCommentsPolicy =
            serde_json::from_str(include_str!("../../../read-data/cursor-comments-policy.json"))
                .unwrap();
        assert!(cc_pol.allowed_hosts.contains("localhost"));
        let wc_pol: WorkspaceCursorPolicy =
            serde_json::from_str(include_str!("../../../read-data/workspace-cursor-policy.json"))
                .unwrap();
        assert!(wc_pol.coordinate_modes.contains_key("normalized_0_1"));
        let gs_pol: GazeSpeechFusionPolicy = serde_json::from_str(include_str!(
            "../../../read-data/gaze-speech-fusion-policy.json"
        ))
        .unwrap();
        assert!(gs_pol.deictic_phrases.iter().any(|p| p == "that one"));
    }

    #[test]
    fn hostile_utf8_recursion_oom_replay_dexter_ws_finger_cleanup_and_ffi_guards() {
        use crate::collaboration::*;
        use crate::dexter_lane::*;
        use crate::gesture_tracker::*;
        use crate::multimodal_fsm::*;
        use std::collections::{HashMap, VecDeque};
        use std::sync::Arc;
        use std::time::{Duration, SystemTime, UNIX_EPOCH};

        // 1. UTF-8 multi-byte chars in formula tokenizer MUST NOT panic
        assert!(evaluate_blendshape_formula("é >= 0.5", &HashMap::new()).is_err());
        assert!(evaluate_blendshape_formula("x == 1 🚀", &HashMap::new()).is_err());

        // 2. Deep formula nesting (> 64) rejected cleanly without stack overflow
        let deep = format!("{}1{}", "(".repeat(120), ")".repeat(120));
        assert!(evaluate_blendshape_formula(&deep, &HashMap::new()).is_err());

        // 3. OOM bounds on rolling_median_frames & ring_buffer_capacity
        assert!(MultimodalGestureFSM::from_config_json_str(
            r#"{"gaze_control":{"rolling_median_frames":999999999}}"#
        )
        .is_err());
        let mut huge_pol = GazeSpeechFusionPolicy::default();
        huge_pol.ring_buffer_capacity = 999_999_999;
        assert!(GazeSpeechFusionResolver::try_new(huge_pol.clone()).is_err());
        let clamped_res = GazeSpeechFusionResolver::new(huge_pol);
        assert_eq!(clamped_res.policy.ring_buffer_capacity, MAX_RING_BUFFER_CAPACITY);

        // 4. Zero-weight gaze fusion NaN guard + NaN blendshape rejection
        let mut zero_pol = GazeSpeechFusionPolicy::default();
        zero_pol.fusion_window.min_sample_confidence = 0.0;
        let mut zres = GazeSpeechFusionResolver::new(zero_pol);
        for t in [100.0, 120.0, 140.0] {
            zres.push_gaze_sample(GazeSample {
                t_ms: t,
                x: 100.0,
                y: 100.0,
                confidence: 0.0,
                display_id: "display:primary".into(),
            })
            .unwrap();
        }
        assert!(zres
            .resolve_deictic_target("that one", 150.0, &[], "display:primary", None)
            .is_err());
        let mut fsm = MultimodalGestureFSM::from_config_json_str("{}").unwrap();
        let mut nan_bs = HashMap::new();
        nan_bs.insert("eyeBlinkLeft".into(), f64::NAN);
        assert!(fsm
            .step(&MultimodalFrame {
                t_ms: 10.0,
                blendshapes: nan_bs,
                ..Default::default()
            })
            .is_err());

        // 5. session_replay item_update/stroke_update preserves & merges nested payload fields
        let mut rstore = SessionReplayStore::new(None).unwrap();
        rstore
            .dispatch_session_op(
                "append_event",
                json!({
                    "session_id": "s-patch",
                    "event_type": "item_add",
                    "actor_id": "alice",
                    "ts_ms": 1000,
                    "payload": {
                        "item_id": "card1",
                        "layer_id": "l1",
                        "color": "#ff0000",
                        "text": "hello",
                        "x": 10,
                        "y": 20
                    }
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        rstore
            .dispatch_session_op(
                "append_event",
                json!({
                    "session_id": "s-patch",
                    "event_type": "item_update",
                    "actor_id": "alice",
                    "ts_ms": 2000,
                    "payload": {
                        "item_id": "card1",
                        "text": "updated",
                        "opacity": 0.75,
                        "x": 55
                    }
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        let rep = rstore.replay_session("s-patch", None).unwrap();
        let item = &rep["items"][0];
        assert_eq!(item["x"], 55);
        assert_eq!(item["payload"]["color"], "#ff0000"); // preserved!
        assert_eq!(item["payload"]["text"], "updated"); // updated!
        assert_eq!(item["payload"]["opacity"], 0.75); // merged!

        // 6. Dexter URL hardening + checked lit_bbox + split_spec + DexterPointer transport + max_presses
        assert!(check_dexter_url("ws://:8080/ws").is_err());
        assert!(check_dexter_url("ws:///ws").is_err());
        assert!(check_dexter_url("ws://127.0.0.1:abc/ws").is_err());
        assert!(check_dexter_url("ws://127.0.0.1:99999/ws").is_err());
        assert!(check_dexter_url("ws://127.0.0.1:0/ws").is_err());
        assert!(check_dexter_url("ws://[::1]:8765/ws").is_ok());
        assert!(cleartext_remote("WS://example.com:8765/ws"));
        assert!(lit_bbox_rgb(&[0u8; 3], usize::MAX, 2).is_none());
        assert_eq!(
            split_spec("dexter:ws://127.0.0.1:8765/ws"),
            ("dexter".into(), "ws://127.0.0.1:8765/ws".into())
        );
        assert!(resolve_pointer_url("dexter", Some("ws://127.0.0.1:8765/ws")).is_ok());

        struct MockDexter {
            incoming: VecDeque<Vec<u8>>,
            closed: bool,
        }
        impl DexterTransport for MockDexter {
            fn send_binary(&mut self, _payload: &[u8]) -> Result<(), perception_error::PerceptionError> {
                Ok(())
            }
            fn recv_binary(&mut self, _timeout: Duration) -> Result<Vec<u8>, perception_error::PerceptionError> {
                self.incoming.pop_front().ok_or_else(|| {
                    perception_error::PerceptionError::PointerError {
                        detail: "eof".into(),
                    }
                })
            }
            fn close(&mut self) {
                self.closed = true;
            }
        }
        let mut sched = std::collections::BTreeMap::new();
        sched.insert("request_stride".into(), MpVal::Int(2));
        sched.insert("images_per_request".into(), MpVal::Int(1));
        sched.insert("image_stride".into(), MpVal::Int(1));
        sched.insert("image_on_every_capture".into(), MpVal::Bool(false));
        let mut play = std::collections::BTreeMap::new();
        play.insert("button_threshold".into(), MpVal::Float(0.5));
        play.insert("cursor_deadzone".into(), MpVal::Float(0.01));
        play.insert("scroll_threshold".into(), MpVal::Float(0.5));
        play.insert("scroll_gain".into(), MpVal::Float(1.0));
        let mut combine = std::collections::BTreeMap::new();
        combine.insert("name".into(), MpVal::Str("replace".into()));
        let mut scfg_map = std::collections::BTreeMap::new();
        scfg_map.insert("type".into(), MpVal::Str("server_config".into()));
        scfg_map.insert("protocol_version".into(), MpVal::Int(PROTOCOL_VERSION));
        scfg_map.insert("control_hz".into(), MpVal::Int(10));
        scfg_map.insert("model".into(), MpVal::Str("mlx-dexter".into()));
        scfg_map.insert("image_schedule".into(), MpVal::Map(sched));
        scfg_map.insert("play".into(), MpVal::Map(play));
        scfg_map.insert("combine".into(), MpVal::Map(combine));
        let scfg_msg = mp_encode_vec(&MpVal::Map(scfg_map));

        let mut act_map = std::collections::BTreeMap::new();
        act_map.insert("type".into(), MpVal::Str("actions".into()));
        act_map.insert("session_id".into(), MpVal::Str("sess-1".into()));
        act_map.insert("rows".into(), MpVal::Array(vec![
            MpVal::Array(vec![
                MpVal::Float(0.5), MpVal::Float(0.5),
                MpVal::Float(1.0), MpVal::Float(0.0), MpVal::Float(0.0),
            ]),
            MpVal::Array(vec![
                MpVal::Float(0.5), MpVal::Float(0.5),
                MpVal::Float(0.0), MpVal::Float(0.0), MpVal::Float(0.0),
            ]),
        ]));
        act_map.insert("first_frame_id".into(), MpVal::Int(1));
        act_map.insert("read_frame_id".into(), MpVal::Int(0));
        act_map.insert("inference_ms".into(), MpVal::Float(12.0));
        let act_msg = mp_encode_vec(&MpVal::Map(act_map));

        let mut done_map = std::collections::BTreeMap::new();
        done_map.insert("type".into(), MpVal::Str("session_ended".into()));
        done_map.insert("session_id".into(), MpVal::Str("sess-1".into()));
        let done_msg = mp_encode_vec(&MpVal::Map(done_map));

        // Real pure-std RFC 6455 loopback TCP WebSocket probe test!
        {
            use std::io::{Read, Write};
            use std::net::TcpListener;
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let scfg_wire = scfg_msg.clone();
            let srv = std::thread::spawn(move || {
                let (mut sock, _) = listener.accept().unwrap();
                let mut hdr = Vec::new();
                let mut b = [0u8; 1];
                while !hdr.ends_with(b"\r\n\r\n") {
                    sock.read_exact(&mut b).unwrap();
                    hdr.push(b[0]);
                }
                let txt = String::from_utf8_lossy(&hdr);
                let key = txt
                    .lines()
                    .find_map(|l| {
                        let (k, v) = l.split_once(':')?;
                        if k.trim().eq_ignore_ascii_case("sec-websocket-key") {
                            Some(v.trim().to_string())
                        } else {
                            None
                        }
                    })
                    .unwrap();
                let accept = ws_accept_key(&key);
                let resp = format!(
                    "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
                );
                sock.write_all(resp.as_bytes()).unwrap();
                // Read client masked frame (config)
                let mut fh = [0u8; 2];
                sock.read_exact(&mut fh).unwrap();
                let plen = (fh[1] & 0x7f) as usize;
                let mut mask_and_body = vec![0u8; 4 + plen];
                sock.read_exact(&mut mask_and_body).unwrap();
                // Reply with unmasked binary frame containing server_config
                let mut out = vec![0x82u8];
                if scfg_wire.len() < 126 {
                    out.push(scfg_wire.len() as u8);
                } else {
                    out.push(126);
                    out.extend_from_slice(&(scfg_wire.len() as u16).to_be_bytes());
                }
                out.extend_from_slice(&scfg_wire);
                sock.write_all(&out).unwrap();
            });
            let real_cli = DexterPointer::new(&format!("ws://127.0.0.1:{port}/ws"), None).unwrap();
            let real_probe = real_cli.probe(Duration::from_secs(2)).unwrap();
            assert!(real_probe.contains("mlx-dexter"));
            srv.join().unwrap();
        }
        let ptr_cli = DexterPointer::new("ws://127.0.0.1:8765/ws", None).unwrap();
        let mut mock_probe = MockDexter { incoming: VecDeque::from([scfg_msg.clone()]), closed: false };
        let probe_line = ptr_cli.probe_with_transport(&mut mock_probe, Duration::from_secs(1)).unwrap();
        assert!(probe_line.contains("mlx-dexter"));
        let mut mock_run = MockDexter { incoming: VecDeque::from([scfg_msg, act_msg, done_msg]), closed: false };
        let mut dispatched = Vec::new();
        let pr = ptr_cli
            .point_with_transport(
                &mut mock_run,
                "Click Apply",
                Rect { x: 0, y: 0, w: 1000, h: 600 },
                &[0xff, 0xd8, 0xff, 0xd9],
                "sess-1",
                Duration::from_secs(1),
                |line| {
                    dispatched.push(line.to_string());
                    Ok(())
                },
            )
            .unwrap();
        assert_eq!(pr.status, "done");
        assert_eq!(dispatched, vec!["click 500 300"]);
        assert!(mock_run.closed);

        // 7. HybridSyncCoordinator send_fn failure -> auto-failover to cloud_sync
        let mut coord = HybridSyncCoordinator::new(
            "hybrid_failover",
            "room:2",
            "actor:brian",
            "person",
            Some("sec".into()),
            SyncPolicyConfig::default(),
        )
        .unwrap();
        coord
            .add_peer_with_sender(
                "p1",
                "100.64.1.2:4433",
                true,
                Some(Arc::new(|_env| Err("connection refused".into()))),
            )
            .unwrap();
        let res = coord
            .send_delta(&json!({"op": "update_cursor", "payload": {"x": 1, "y": 2}}))
            .unwrap();
        assert_eq!(res["transport"], "cloud_sync");
        assert_eq!(res["failovered_from"], "tailscale_p2p");

        // 8. CursorCommentHub & WorkspaceCursorHub persistence + Python SHA-256 receipt
        let tmp = std::env::temp_dir().join(format!(
            "space_layer_hostile_{}",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        let cc_path = tmp.join("comments.json");
        let mut chub = CursorCommentHub::new(CursorCommentsPolicy::default(), None, None)
            .with_state_path(&cc_path);
        let th = chub
            .add_comment("doc:1", "document", "nice", "cursor_point", Map::new(), "brian", "person", None, false, Some(100))
            .unwrap();
        chub.save_state().unwrap();
        let mut chub2 = CursorCommentHub::new(CursorCommentsPolicy::default(), None, None)
            .with_state_path(&cc_path);
        assert!(chub2.load_state().unwrap());
        assert_eq!(chub2.list_surface_threads("doc:1").len(), 1);
        assert_eq!(chub2.list_surface_threads("doc:1")[0]["receipt_sha256"], th["receipt_sha256"]);

        let wc_path = tmp.join("workspace_cursors.json");
        let mut whub = WorkspaceCursorHub::new(WorkspaceCursorPolicy::default()).with_state_path(&wc_path);
        whub.upsert_cursor("ws:1", "ed:1", "code_editor", "brian", "person", 0.5, 0.5, "normalized_0_1", 100.0, "B", "", "active", None).unwrap();
        whub.save_state().unwrap();
        let mut whub2 = WorkspaceCursorHub::new(WorkspaceCursorPolicy::default()).with_state_path(&wc_path);
        assert!(whub2.load_state().unwrap());
        assert_eq!(whub2.list_workspace_cursors("ws:1", None, None, None).len(), 1);
        let _ = std::fs::remove_dir_all(&tmp);

        // 9. FingerTracker stale-hand & paused cleanup releases palm_drag_active & pinched
        let mut ft = FingerTracker::new("brian", "virtual", true, (0.0, 0.0, 1000.0, 600.0), Some(42)).unwrap();
        let mut fist = vec![Point3D { x: 0.5, y: 0.6, z: 0.0 }; 21];
        fist[0] = Point3D { x: 0.5, y: 0.8, z: 0.0 };
        for mcp in [5usize, 9, 13, 17] {
            fist[mcp] = Point3D { x: 0.5, y: 0.6, z: 0.0 };
        }
        for tip in [8usize, 12, 16, 20] {
            fist[tip] = Point3D { x: 0.5, y: 0.65, z: 0.0 }; // curled ratio < 0.95
        }
        fist[4] = Point3D { x: 0.5, y: 0.65, z: 0.0 }; // pinched with index!
        let r_start = ft.step(&[("R".into(), fist)], 1.0, 1.0).unwrap();
        assert!(r_start["gesture_events"].as_array().unwrap().iter().any(|e| e["kind"] == "palm_drag_start"));
        // Hand disappears -> palm_drag_end emitted & pinched cleared!
        let r_lost = ft.step(&[], 1.0, 2.0).unwrap();
        assert!(r_lost["gesture_events"].as_array().unwrap().iter().any(|e| e["kind"] == "palm_drag_end"));
        assert!(ft.pinched.values().all(|&p| !p));

        // 10. New FFI exports + null pointer safety
        unsafe {
            let p_null = space_layer_replay_op_json(std::ptr::null());
            let s = CStr::from_ptr(p_null).to_str().unwrap().to_string();
            space_layer_free_string(p_null);
            assert!(s.contains("error"));

            let sign_req = CString::new(
                json!({
                    "delta": {"op": "update_cursor", "payload": {"x": 10, "y": 20}},
                    "secret": "top-secret",
                    "room_id": "r1",
                    "actor_id": "brian",
                    "seq": 1
                })
                .to_string(),
            )
            .unwrap();
            let p_sign = space_layer_sync_sign_envelope_json(sign_req.as_ptr());
            let s_sign = CStr::from_ptr(p_sign).to_str().unwrap().to_string();
            space_layer_free_string(p_sign);
            assert!(s_sign.contains("\"ok\":true"));
        }
    }
}
