//! Room overlay decisions for `xdive-daemon` (port of `capture_bridge.py`).
//!
//! Pure: no sockets, no threads. The clock is read only when the caller gives no `now_ms`.
//! - Fail-closed ACL evaluation (`view` / `draw` / `control` + per-session host approval)
//! - Exact `DrawOverlay.swift` draw lines (`circle`, `stroke`, `arrow`, `line`, `box`, `label`, `erase`, `clear`)
//! - Exact `xdive` payloads (`op: "act"`, `op: "put"`, `op: "space_layer_publish"`)
//! - Who may do what in a room (`roster`), and sealed items (`room_crypto`)
//! - Incremental SSE framing state machine with Pattern 30 bounded history buffer

use crate::config::SurfaceBridgeConfig;
use crate::errors::{SurfaceBridgeError, SurfaceBridgeErrorCode};
use crate::room_crypto::{self, RoomDataKey};
use crate::surface_coords::{
    normalize_surface_bounds, normalized_to_host, OverlayPrimitiveRegistry, SurfaceBounds,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::time::{SystemTime, UNIX_EPOCH};

fn refused(code: SurfaceBridgeErrorCode, acl_code: &str, message: impl Into<String>) -> SurfaceBridgeError {
    SurfaceBridgeError::new(code, acl_code, message)
}

#[inline]
fn round_n(val: f64, decimals: i32) -> f64 {
    let f = 10_f64.powi(decimals);
    (val * f).round_ties_even() / f
}

fn now_epoch_ms() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64() * 1000.0)
        .unwrap_or(0.0)
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SharedSurfaceRecord {
    pub surface_id: String,
    pub owner_actor: String,
    pub computer_id: String,
    pub kind: String,
    pub title: String,
    pub bounds: SurfaceBounds,
    pub acl_mode: String,
    pub fps: f64,
    pub codec: String,
}

impl SharedSurfaceRecord {
    pub fn from_json(data: &Value) -> Result<Self, SurfaceBridgeError> {
        let obj = data.as_object().ok_or_else(|| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::MissingField,
                "INVALID_SURFACE",
                "surface descriptor must be a JSON object",
            )
        })?;
        let surface_id = obj
            .get("surface_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                SurfaceBridgeError::new(
                    SurfaceBridgeErrorCode::MissingField,
                    "MISSING_SURFACE_ID",
                    "surface descriptor requires non-empty surface_id",
                )
            })?
            .to_string();

        let raw_bounds = match obj.get("bounds") {
            Some(b) if b.is_object() => b.clone(),
            _ => {
                let w = obj.get("width").and_then(|v| v.as_f64()).unwrap_or(1920.0);
                let h = obj.get("height").and_then(|v| v.as_f64()).unwrap_or(1080.0);
                json!({
                    "origin_x": 0.0,
                    "origin_y": 0.0,
                    "width_pt": w,
                    "height_pt": h,
                    "backing_scale": 1.0,
                    "stream_w": w,
                    "stream_h": h,
                })
            }
        };
        let bounds = normalize_surface_bounds(&raw_bounds)?;
        Ok(Self {
            owner_actor: obj
                .get("owner_actor")
                .and_then(|v| v.as_str())
                .unwrap_or("host")
                .to_string(),
            computer_id: obj
                .get("computer_id")
                .and_then(|v| v.as_str())
                .unwrap_or("host-mac")
                .to_string(),
            kind: obj
                .get("kind")
                .and_then(|v| v.as_str())
                .unwrap_or("display")
                .to_string(),
            title: obj
                .get("title")
                .and_then(|v| v.as_str())
                .unwrap_or(&surface_id)
                .to_string(),
            surface_id,
            bounds,
            acl_mode: obj
                .get("acl_mode")
                .and_then(|v| v.as_str())
                .unwrap_or("draw")
                .to_string(),
            fps: obj.get("fps").and_then(|v| v.as_f64()).unwrap_or(30.0),
            codec: obj
                .get("codec")
                .and_then(|v| v.as_str())
                .unwrap_or("video/H264")
                .to_string(),
        })
    }
}

/// Explicit per-session host control approval matching `capture_bridge.py` & `SurfaceTileBridge.swift`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ControlApproval {
    pub actor_id: String,
    #[serde(default)]
    pub approved_by: String,
    #[serde(default)]
    pub surface_id: Option<String>,
    pub expires_at: f64,
    #[serde(default)]
    pub revoked: bool,
}

impl ControlApproval {
    /// Fail-closed check: if `self.surface_id` is scoped, `surface_id` MUST explicitly match it
    /// (passing `surface_id: None` against a surface-scoped approval is ALWAYS refused).
    pub fn is_valid(&self, actor_id: &str, surface_id: Option<&str>, now_ms: f64) -> bool {
        if self.revoked || !self.expires_at.is_finite() || !now_ms.is_finite() {
            return false;
        }
        if self.actor_id != actor_id {
            return false;
        }
        if let Some(scoped) = self.surface_id.as_deref() {
            if surface_id != Some(scoped) {
                return false;
            }
        }
        now_ms <= self.expires_at
    }
}

pub fn sanitize_draw_id(raw: &str, max_len: usize) -> String {
    let mut out = String::new();
    let mut last_dash = false;
    for ch in raw.chars() {
        if ch.is_ascii_alphanumeric() || ch == '_' || ch == '-' {
            out.push(ch);
            last_dash = false;
        } else if !last_dash {
            out.push('-');
            last_dash = true;
        }
    }
    let trimmed = out.trim_matches('-');
    let chosen = if trimmed.is_empty() { "mark" } else { trimmed };
    if chosen.len() <= max_len {
        return chosen.to_string();
    }
    // Too long: its end says which drawing it is, so the whole id goes on as a short number.
    let mut whole = std::collections::hash_map::DefaultHasher::new();
    std::hash::Hash::hash(raw, &mut whole);
    let number = format!("-{:08x}", std::hash::Hasher::finish(&whole) as u32);
    chosen.chars().take(max_len.saturating_sub(number.len())).collect::<String>() + &number
}

/// The last thing a cursor did, `{"what": "waves", "run": 3}`. None when anything about it is wrong: the cursor goes on without it.
fn cursor_did(raw: Option<&Value>) -> Option<Value> {
    let what = raw?.get("what")?.as_str()?;
    let run = raw?.get("run")?.as_u64()?;
    let is_word = (1..=24).contains(&what.len()) && what.bytes().all(|b| b.is_ascii_lowercase() || b == b'-');
    (is_word && run <= 1_000_000_000).then(|| json!({ "what": what, "run": run }))
}

pub fn sanitize_color(raw: Option<&str>) -> String {
    let text = raw.unwrap_or("cyan").trim();
    if let Some(hex) = text.strip_prefix('#') {
        if (hex.len() == 6 || hex.len() == 8) && hex.chars().all(|c| c.is_ascii_hexdigit()) {
            return text.to_string();
        }
    } else if (3..=12).contains(&text.len()) && text.chars().all(|c| c.is_ascii_lowercase()) {
        return text.to_string();
    }
    "cyan".to_string()
}

/// What a label may not carry, because it could break out of the draw line's quoted text or disguise
/// it: the quote mark and backslash, control characters, U+0085, U+2028, U+2029 and the direction marks
/// U+202A to U+202E and U+2066 to U+2069. Each becomes a space, except the quote, which becomes `'`.
/// Everything else is kept, in every script, including emoji.
fn label_char_is_unsafe(c: char) -> bool {
    matches!(c, '"' | '\\')
        || c.is_control()
        || matches!(c as u32, 0x0085 | 0x2028 | 0x2029 | 0x202A..=0x202E | 0x2066..=0x2069)
}

/// Marks that belong to the visible character before them: joiners, variation selectors, skin tones,
/// combining marks (including the vowel signs of several scripts).
fn label_is_joiner(c: char) -> bool {
    matches!(c as u32,
        0x200C | 0x200D | 0xFE00..=0xFE0F | 0xE0100..=0xE01EF | 0x1F3FB..=0x1F3FF |
        0x0300..=0x036F | 0x0483..=0x0489 | 0x0591..=0x05BD | 0x0610..=0x061A |
        0x064B..=0x065F | 0x0670 | 0x06D6..=0x06ED | 0x0900..=0x0903 | 0x093A..=0x094F |
        0x0951..=0x0957 | 0x0962..=0x0963 | 0x0E31 | 0x0E34..=0x0E3A | 0x0E47..=0x0E4E |
        0x1AB0..=0x1AFF | 0x1DC0..=0x1DFF | 0x20D0..=0x20FF | 0xFE20..=0xFE2F)
}

/// A label is cut after `max_len` visible characters, never inside one: a joiner, a variation selector,
/// the character after a joiner (so a family emoji stays whole) and the two halves of a flag all count
/// as part of the character before them.
pub fn sanitize_label(raw: Option<&str>, max_len: usize) -> String {
    let cleaned: String = raw
        .unwrap_or("")
        .chars()
        .map(|c| match c {
            '"' => '\'',
            c if label_char_is_unsafe(c) => ' ',
            c => c,
        })
        .collect();
    let mut out = String::new();
    let mut visible = 0usize;
    let mut after_joiner = false;
    let mut regional_open = false;
    for c in cleaned.trim().chars() {
        let is_regional = matches!(c as u32, 0x1F1E6..=0x1F1FF);
        let joins = label_is_joiner(c) || after_joiner || (is_regional && regional_open);
        if !joins {
            if visible == max_len {
                break;
            }
            visible += 1;
        }
        regional_open = is_regional && !regional_open && !joins;
        after_joiner = c == '\u{200D}';
        out.push(c);
    }
    out
}

#[inline]
pub fn clamp_int(value: f64, lo: i64, hi: i64) -> i64 {
    let (min_v, max_v) = if lo <= hi { (lo, hi) } else { (hi, lo) };
    if !value.is_finite() {
        return min_v;
    }
    (value.round_ties_even() as i64).clamp(min_v, max_v)
}

/// Fail-closed ACL check matching `capture_bridge.py#evaluate_acl` & `SurfaceTileBridge.swift`.
#[allow(clippy::too_many_arguments)]
pub fn evaluate_acl(
    actor_id: &str,
    peer_acl_mode: &str,
    surface_acl_mode: &str,
    operation: &str,
    is_owner: bool,
    control_approval: Option<&ControlApproval>,
    surface_id: Option<&str>,
    now_ms: Option<f64>,
    config: &SurfaceBridgeConfig,
) -> Result<String, SurfaceBridgeError> {
    let now = now_ms.unwrap_or_else(now_epoch_ms);
    let peer_key = peer_acl_mode.trim().to_ascii_lowercase();
    let surf_key = surface_acl_mode.trim().to_ascii_lowercase();

    let Some(&peer_rank) = config.acl_ranks.get(&peer_key) else {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::AclUnknown,
            "ACL_UNKNOWN",
            format!("unknown peer acl_mode: {peer_acl_mode}"),
        ));
    };
    let Some(&surf_rank) = config.acl_ranks.get(&surf_key) else {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::AclUnknown,
            "ACL_UNKNOWN",
            format!("unknown surface acl_mode: {surface_acl_mode}"),
        ));
    };

    let (effective, effective_rank) = if is_owner {
        let max_rank = config.acl_ranks.get("control").copied().unwrap_or(3);
        ("control".to_string(), max_rank)
    } else if peer_rank <= surf_rank {
        (peer_key, peer_rank)
    } else {
        (surf_key, surf_rank)
    };

    let op = operation.trim().to_ascii_lowercase();
    let Some(&required_rank) = config.op_min_ranks.get(&op) else {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::AclUnknownOperation,
            "ACL_UNKNOWN_OPERATION",
            format!("unknown operation: {op}"),
        ));
    };

    if effective_rank < required_rank {
        let (code, acl_code) = match op.as_str() {
            "cursor" => (SurfaceBridgeErrorCode::AclCursorRefused, "ACL_CURSOR_REFUSED"),
            "draw" => (SurfaceBridgeErrorCode::AclDrawRefused, "ACL_DRAW_REFUSED"),
            "erase" => (SurfaceBridgeErrorCode::AclEraseRefused, "ACL_ERASE_REFUSED"),
            "control" => (SurfaceBridgeErrorCode::AclControlRefused, "ACL_CONTROL_REFUSED"),
            _ => (SurfaceBridgeErrorCode::AclDrawRefused, "ACL_REFUSED"),
        };
        return Err(SurfaceBridgeError::new(
            code,
            acl_code,
            format!("actor '{actor_id}' has '{effective}' access; {op} is refused"),
        ));
    }

    if op == "control" && !is_owner {
        let valid = control_approval
            .map(|a| a.is_valid(actor_id, surface_id, now))
            .unwrap_or(false);
        if !valid {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::AclControlApprovalRequired,
                "ACL_CONTROL_APPROVAL_REQUIRED",
                format!(
                    "host control for '{actor_id}' requires active explicit per-session host approval"
                ),
            ));
        }
    }

    Ok(effective)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranslatedOverlayEvent {
    pub item_id: String,
    pub surface_id: String,
    pub actor_id: String,
    pub actor_kind: String,
    pub made_by: String,
    pub layer_id: String,
    pub effective_acl: String,
    pub operation: String,
    pub kind: String,
    pub mapped: Option<Value>,
    pub draw_lines: Vec<String>,
    pub socket_payloads: Vec<Value>,
}

/// Translates normalized `(u, v)` remote surface events into exact `xdive` control-socket payloads.
pub struct OverlayEventTranslator {
    pub room_id: String,
    pub config: SurfaceBridgeConfig,
    pub surfaces: BTreeMap<String, SharedSurfaceRecord>,
    pub hidden_layers: BTreeSet<(String, String)>,
    pub primitive_registry: OverlayPrimitiveRegistry,
    /// The host's own actor. Its posts come back from the relay and are never applied again.
    pub host_actor: String,
    /// Who may do what here: actor -> acl_mode, from the host's own invites.
    pub roster: BTreeMap<String, String>,
    /// Actors individually removed from this room (so a removed shared-link visitor cannot fall back to its shared pass).
    pub revoked_actors: BTreeSet<String>,
    /// Set when the room has a key: every relayed item must be sealed with it.
    pub room_key: Option<RoomDataKey>,
}

impl OverlayEventTranslator {
    pub fn new(
        room_id: impl Into<String>,
        config: SurfaceBridgeConfig,
    ) -> Result<Self, SurfaceBridgeError> {
        config.validate()?;
        Ok(Self {
            room_id: room_id.into(),
            config,
            surfaces: BTreeMap::new(),
            hidden_layers: BTreeSet::new(),
            primitive_registry: OverlayPrimitiveRegistry::default(),
            host_actor: String::new(),
            roster: BTreeMap::new(),
            revoked_actors: BTreeSet::new(),
            room_key: None,
        })
    }

    /// Resolves `actor`'s ACL from `roster`. A visitor who came via a shared pass (`<parent>~<id>`)
    /// inherits `<parent>`'s ACL unless individually revoked.
    pub fn acl_for_actor(&self, actor: &str) -> Option<&str> {
        if self.revoked_actors.contains(actor) {
            return None;
        }
        if let Some(acl) = self.roster.get(actor) {
            return Some(acl.as_str());
        }
        if let Some((parent, suffix)) = actor.rsplit_once('~') {
            if !parent.is_empty() && !suffix.is_empty() && !self.revoked_actors.contains(parent) {
                return self.roster.get(parent).map(String::as_str);
            }
        }
        None
    }

    /// Removes an actor (or shared pass) so future messages from it — and any visitor derived from it — are refused.
    pub fn revoke_actor(&mut self, actor: &str) {
        self.roster.remove(actor);
        self.revoked_actors.insert(actor.to_string());
    }

    /// Registers a surface the first time the relay names it. The host's own publish wins.
    pub fn learn_surface(&mut self, surface: &Value) -> Result<(), SurfaceBridgeError> {
        let rec = SharedSurfaceRecord::from_json(surface)?;
        if !self.surfaces.contains_key(&rec.surface_id) {
            self.register_surface(rec);
        }
        Ok(())
    }

    /// Stores a parsed surface record under its id, replacing any record with that id.
    pub fn register_surface(&mut self, rec: SharedSurfaceRecord) {
        self.surfaces.insert(rec.surface_id.clone(), rec);
    }

    /// Parses and stores a surface record, returning the stored copy.
    pub fn register_surface_json(
        &mut self,
        surface: &Value,
    ) -> Result<SharedSurfaceRecord, SurfaceBridgeError> {
        let rec = SharedSurfaceRecord::from_json(surface)?;
        self.register_surface(rec.clone());
        Ok(rec)
    }

    /// Hides or shows one actor's layer on one surface. Hidden layers are dropped in `translate`.
    pub fn set_layer_visible(&mut self, surface_id: &str, actor_id: &str, visible: bool) {
        let key = (surface_id.to_string(), actor_id.to_string());
        if visible {
            self.hidden_layers.remove(&key);
        } else {
            self.hidden_layers.insert(key);
        }
    }

    /// True when every normalized point of the item lies on the shared surface (0 to 1).
    /// An item with no point (such as `clear`) is not placed on the surface, so it is not shared.
    pub fn lies_on_surface(&self, event: &Value) -> bool {
        let Some(sid) = event.get("surface_id").and_then(Value::as_str) else {
            return false;
        };
        if !self.surfaces.contains_key(sid) {
            return false;
        }
        let inside = |n: f64| n.is_finite() && (0.0..=1.0).contains(&n);
        let mut placed = false;
        for key in ["u", "v", "u1", "v1", "u2", "v2"] {
            if let Some(n) = event.get(key).and_then(Value::as_f64) {
                if !inside(n) {
                    return false;
                }
                placed = true;
            }
        }
        if let Some(points) = event.get("points").and_then(Value::as_array) {
            for p in points {
                match point_uv(p) {
                    Some((u, v)) if inside(u) && inside(v) => placed = true,
                    _ => return false,
                }
            }
        }
        placed
    }

    /// Decides one message from a room member. Pure: no I/O, no network.
    /// `from_actor` is the person whose verified connection carried it; it is never read from the message.
    /// `payload` is the text exactly as it arrived: a sealed envelope (or, in a room without a key, plain JSON).
    /// Returns what to show. An empty list is a message that is not a drawing (a style, a tool).
    pub fn accept_room_message(
        &self,
        from_actor: &str,
        payload: &str,
        now_ms: Option<f64>,
    ) -> Result<Vec<TranslatedOverlayEvent>, SurfaceBridgeError> {
        self.accept_room_message_with_control(from_actor, payload, None, now_ms)
    }

    /// Same as `accept_room_message`, supplying the host's in-memory `ControlApproval` (never taken from the guest payload).
    pub fn accept_room_message_with_control(
        &self,
        from_actor: &str,
        payload: &str,
        control_approval: Option<&ControlApproval>,
        now_ms: Option<f64>,
    ) -> Result<Vec<TranslatedOverlayEvent>, SurfaceBridgeError> {
        let from = from_actor.trim();
        if from.is_empty() {
            return Err(refused(SurfaceBridgeErrorCode::MissingField, "MISSING_ACTOR_ID", "room message needs its sender"));
        }
        if from == self.host_actor {
            return Ok(Vec::new());
        }
        let peer_acl = self
            .acl_for_actor(from)
            .map(str::to_string)
            .ok_or_else(|| refused(SurfaceBridgeErrorCode::RoomPeerUnknown, "ROOM_PEER_UNKNOWN", format!("'{from}' is not in this room")))?;
        if payload.len() > room_crypto::max_wire_bytes() {
            return Err(refused(SurfaceBridgeErrorCode::RoomItemRefused, "ROOM_ITEM_TOO_LARGE", "room message is too large"));
        }
        let wire: Value = serde_json::from_str(payload)
            .map_err(|_| refused(SurfaceBridgeErrorCode::SerializationError, "ROOM_ITEM_MALFORMED", "room message is not JSON"))?;
        let plain = if wire.get("encrypted").and_then(Value::as_bool) == Some(true) {
            let key = self
                .room_key
                .as_ref()
                .ok_or_else(|| refused(SurfaceBridgeErrorCode::RoomDecryptFailed, "E2EE_KEY_MISSING", "no room key to open this item"))?;
            let envelope = wire
                .get("envelope")
                .ok_or_else(|| refused(SurfaceBridgeErrorCode::RoomItemRefused, "ROOM_ITEM_MALFORMED", "sealed item has no envelope"))?;
            if envelope.get("actor_id").and_then(Value::as_str) != Some(from) {
                return Err(refused(
                    SurfaceBridgeErrorCode::RoomActorMismatch,
                    "ROOM_ITEM_MISMATCH",
                    "sealed item was made by someone other than the connection that sent it",
                ));
            }
            room_crypto::open_envelope(key, envelope)?
        } else {
            if self.room_key.is_some() {
                return Err(refused(
                    SurfaceBridgeErrorCode::RoomEncryptionRequired,
                    "ROOM_ENCRYPTION_REQUIRED",
                    "this room has a key, so the item must be sealed",
                ));
            }
            wire
        };
        self.apply_room_plain(from, &peer_acl, &plain, control_approval, now_ms)
    }

    fn apply_room_plain(
        &self,
        from: &str,
        peer_acl: &str,
        plain: &Value,
        control_approval: Option<&ControlApproval>,
        now_ms: Option<f64>,
    ) -> Result<Vec<TranslatedOverlayEvent>, SurfaceBridgeError> {
        let malformed = || refused(SurfaceBridgeErrorCode::RoomItemRefused, "ROOM_ITEM_MALFORMED", "room item is not a known kind");
        let mismatch = || refused(SurfaceBridgeErrorCode::RoomActorMismatch, "ROOM_ITEM_MISMATCH", "room item names another sender");
        let mut events: Vec<Value> = Vec::new();
        if plain.get("type").and_then(Value::as_str) == Some("overlay.event") {
            let event = plain.get("event").and_then(Value::as_object).ok_or_else(malformed)?;
            if event.get("actor_id").and_then(Value::as_str) != Some(from) {
                return Err(mismatch());
            }
            let kind = event.get("kind").and_then(Value::as_str).unwrap_or("").to_ascii_lowercase();
            if kind == "clear" {
                return Err(refused(SurfaceBridgeErrorCode::AclEraseRefused, "ROOM_CLEAR_REFUSED", "only the host may clear the overlay"));
            }
            let mut inner = event.clone();
            let raw = inner.get("item_id").and_then(Value::as_str).filter(|s| !s.is_empty()).unwrap_or(&kind).to_string();
            // Ids are namespaced by sender, so one person's erase can never reach another's drawing.
            inner.insert("item_id".into(), Value::String(format!("{from}:{raw}")));
            events.push(Value::Object(inner));
        } else if plain.get("channel").and_then(Value::as_str) == Some("sl") {
            if plain.get("actor_id").and_then(Value::as_str) != Some(from) {
                return Err(mismatch());
            }
            let surface_id = plain.get("surface_id").and_then(Value::as_str).ok_or_else(malformed)?;
            if plain.get("event_type").and_then(Value::as_str) == Some("mark:operation") {
                let op = plain.pointer("/payload/operation").ok_or_else(malformed)?;
                events.extend(mark_events(op, from, surface_id));
            }
            // Styles, tools and pieces are not drawings, so nothing is shown for them.
        } else {
            return Err(malformed());
        }
        events
            .iter()
            .map(|event| self.translate(event, peer_acl, false, control_approval, now_ms))
            .collect()
    }

    pub fn translate(
        &self,
        event: &Value,
        peer_acl_mode: &str,
        is_owner: bool,
        control_approval: Option<&ControlApproval>,
        now_ms: Option<f64>,
    ) -> Result<TranslatedOverlayEvent, SurfaceBridgeError> {
        let obj = event.as_object().ok_or_else(|| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::MissingField,
                "INVALID_EVENT",
                "overlay event must be a JSON object",
            )
        })?;
        let surface_id = obj
            .get("surface_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let surface = self.surfaces.get(&surface_id).ok_or_else(|| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::UnknownSurface,
                "UNKNOWN_SURFACE",
                format!("unknown surface_id: '{surface_id}'"),
            )
        })?;

        let actor_id = obj
            .get("actor_id")
            .or_else(|| obj.get("made_by"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        if actor_id.is_empty() {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::MissingField,
                "MISSING_ACTOR_ID",
                "overlay event requires actor_id",
            ));
        }

        let actor_kind = obj
            .get("actor_kind")
            .and_then(|v| v.as_str())
            .unwrap_or("person")
            .to_string();
        let kind = match obj.get("kind").and_then(|v| v.as_str()).unwrap_or("").trim().to_ascii_lowercase().as_str() {
            "pointer" => "cursor".to_string(),
            "rect" => "box".to_string(),
            "text" => "label".to_string(),
            "mark" => "circle".to_string(),
            other => other.to_string(),
        };

        let op = match kind.as_str() {
            "cursor" | "pointer" => "cursor",
            "control_click"
            | "control_double_click"
            | "control_right_click"
            | "control_mouse_down"
            | "control_mouse_up"
            | "control_mouse_move"
            | "control_mouse_drag"
            | "control_drag"
            | "control_scroll"
            | "control_key_down"
            | "control_key_up"
            | "control_key_tap"
            | "control_key"
            | "control_text" => "control",
            "erase" | "clear" => "erase",
            _ => "draw",
        };

        let effective_acl = evaluate_acl(
            &actor_id,
            peer_acl_mode,
            &surface.acl_mode,
            op,
            is_owner || actor_id == surface.owner_actor,
            control_approval,
            Some(&surface_id),
            now_ms,
            &self.config,
        )?;

        let layer_id = format!("surface:{surface_id}:actor:{actor_id}");
        let space_id = format!("surface:{}:{surface_id}", self.room_id);
        let hidden = self
            .hidden_layers
            .contains(&(surface_id.clone(), actor_id.clone()));
        let default_item_id = format!("{actor_id}-{kind}");
        let raw_item_id = obj
            .get("item_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(&default_item_id);
        let item_id = sanitize_draw_id(raw_item_id, self.config.max_draw_id_len);
        let color = sanitize_color(Some(
            obj.get("color")
                .and_then(|v| v.as_str())
                .unwrap_or("#00E5FF"),
        ));
        let width = clamp_int(
            obj.get("width").and_then(|v| v.as_f64()).unwrap_or(4.0),
            self.config.stroke_width_min,
            self.config.stroke_width_max,
        );
        let bounds = &surface.bounds;
        let max_sx = ((bounds.stream_w.round_ties_even() as i64) - 1).max(1);
        let max_sy = ((bounds.stream_h.round_ties_even() as i64) - 1).max(1);

        let shown_name = sanitize_label(obj.get("display_name").and_then(|v| v.as_str()), self.config.max_label_len);
        let title = if shown_name.is_empty() { actor_id.clone() } else { shown_name };

        if op == "control" {
            let mapped_pt = if let (Some(u), Some(v)) = (
                obj.get("u").and_then(|v| v.as_f64()),
                obj.get("v").and_then(|v| v.as_f64()),
            ) {
                Some(normalized_to_host(u, v, bounds, true)?)
            } else {
                None
            };
            let mapped_pt2 = if let (Some(u2), Some(v2)) = (
                obj.get("u2").and_then(|v| v.as_f64()),
                obj.get("v2").and_then(|v| v.as_f64()),
            ) {
                Some(normalized_to_host(u2, v2, bounds, true)?)
            } else {
                None
            };
            let mapped = match &mapped_pt {
                Some(pt) => Some(serde_json::to_value(pt).map_err(|e| {
                    SurfaceBridgeError::new(
                        SurfaceBridgeErrorCode::SerializationError,
                        "SERIALIZE_ERROR",
                        e.to_string(),
                    )
                })?),
                None => None,
            };
            let normalized_kind = kind.strip_prefix("control_").unwrap_or(&kind);
            let mut control_payload = json!({
                "op": "control_input",
                "surface_id": surface_id,
                "actor_id": actor_id,
                "kind": normalized_kind,
            });
            if let Some(pt) = &mapped_pt {
                control_payload["u"] = json!(pt.u);
                control_payload["v"] = json!(pt.v);
                control_payload["screen_x"] = json!(round_n(pt.screen_x, 2));
                control_payload["screen_y"] = json!(round_n(pt.screen_y, 2));
            }
            if let Some(pt2) = &mapped_pt2 {
                control_payload["u2"] = json!(pt2.u);
                control_payload["v2"] = json!(pt2.v);
                control_payload["screen_x2"] = json!(round_n(pt2.screen_x, 2));
                control_payload["screen_y2"] = json!(round_n(pt2.screen_y, 2));
            }
            if let Some(btn) = obj.get("button").and_then(|v| v.as_str()) {
                control_payload["button"] = json!(btn);
            }
            if let Some(clicks) = obj.get("clicks").and_then(|v| v.as_i64()) {
                control_payload["clicks"] = json!(clicks.clamp(1, 3));
            }
            if let Some(dx) = obj.get("dx").and_then(|v| v.as_i64()) {
                control_payload["dx"] = json!(dx.clamp(-1000, 1000));
            }
            if let Some(dy) = obj.get("dy").and_then(|v| v.as_i64()) {
                control_payload["dy"] = json!(dy.clamp(-1000, 1000));
            }
            if let Some(key) = obj.get("key").and_then(|v| v.as_str()) {
                control_payload["key"] = json!(key);
            }
            if let Some(text) = obj.get("text").and_then(|v| v.as_str()) {
                // Keep per-event text bounded; HostControlDoor chunks further at <= 16 UTF-16 units (H6).
                let bounded: String = text.chars().take(256).collect();
                control_payload["text"] = json!(bounded);
            }
            if let Some(mods) = obj.get("modifiers").and_then(|v| v.as_array()) {
                let clean_mods: Vec<String> = mods
                    .iter()
                    .filter_map(|m| m.as_str())
                    .filter(|m| matches!(*m, "cmd" | "shift" | "option" | "control"))
                    .map(String::from)
                    .collect();
                control_payload["modifiers"] = json!(clean_mods);
            }
            return Ok(TranslatedOverlayEvent {
                surface_id,
                made_by: actor_id.clone(),
                item_id: item_id.clone(),
                actor_id,
                actor_kind,
                layer_id,
                effective_acl,
                operation: "control".into(),
                kind,
                mapped,
                draw_lines: Vec::new(),
                socket_payloads: vec![control_payload],
            });
        }

        let mapped = self
            .primitive_registry
            .map_overlay_primitive_to_host(event, bounds)?;
        let mut socket_payloads: Vec<Value> = Vec::new();

        if kind == "cursor" || kind == "pointer" {
            let sx = round_n(mapped["screen_x"].as_f64().unwrap_or(0.0), 2);
            let sy = round_n(mapped["screen_y"].as_f64().unwrap_or(0.0), 2);
            // A cursor says whether it has gone, and for an AI its state and what it does. Anything else is idle, silent.
            let gone = obj.get("gone").and_then(|v| v.as_bool()).unwrap_or(false);
            let state = match obj.get("state").and_then(|v| v.as_str()) {
                Some(st @ ("idle" | "working" | "needsYou" | "speaking")) => st.to_string(),
                _ => "idle".to_string(),
            };
            let say = sanitize_label(obj.get("say").and_then(|v| v.as_str()), self.config.max_label_len);
            if !hidden {
                let mut put = json!({
                    "op": "put",
                    "client": actor_id,
                    "item_id": format!("surface:{surface_id}:cursor:{actor_id}"),
                    "made_by": actor_id,
                    "kind": "cursor",
                    "title": title,
                    "x": sx,
                    "y": sy,
                    "color": color,
                    "gone": gone,
                    "state": state,
                    "say": say,
                    "layer": layer_id,
                    "surface_id": surface_id,
                });
                if let Some(did) = cursor_did(obj.get("did")) {
                    put["did"] = did;
                }
                socket_payloads.push(put);
            }
            socket_payloads.push(json!({
                "op": "space_layer_publish",
                "space_id": space_id,
                "actor_id": actor_id,
                "actor_kind": actor_kind,
                "layer_id": layer_id,
                "item_id": format!("cursor:{actor_id}"),
                "kind": "cursor",
                "payload": {
                    "u": mapped["u"],
                    "v": mapped["v"],
                    "screen_x": sx,
                    "screen_y": sy,
                    "color": color,
                },
            }));
            return Ok(TranslatedOverlayEvent {
                surface_id,
                made_by: actor_id.clone(),
                item_id: item_id.clone(),
                actor_id,
                actor_kind,
                layer_id,
                effective_acl,
                operation: op.into(),
                kind,
                mapped: Some(mapped),
                draw_lines: Vec::new(),
                socket_payloads,
            });
        }

        let mut draw_lines: Vec<String> = Vec::new();
        match kind.as_str() {
            "circle" => {
                let cx = clamp_int(mapped["stream_x"].as_f64().unwrap_or(0.0), 0, max_sx);
                let cy = clamp_int(mapped["stream_y"].as_f64().unwrap_or(0.0), 0, max_sy);
                let r = (mapped["radius_stream"].as_f64().unwrap_or(4.0).round_ties_even() as i64)
                    .max(4);
                let label = sanitize_label(
                    obj.get("label").and_then(|v| v.as_str()),
                    self.config.max_label_len,
                );
                let label_part = if label.is_empty() {
                    String::new()
                } else {
                    format!(" \"{label}\"")
                };
                draw_lines.push(format!("circle {cx} {cy} {r}{label_part} color={color} @{item_id}"));
            }
            "stroke" => {
                let pts = mapped["mapped_points"]
                    .as_array()
                    .map(|a| a.as_slice())
                    .unwrap_or(&[]);
                let mut coords = Vec::with_capacity(pts.len() * 2);
                for pt in pts {
                    coords.push(
                        clamp_int(pt["stream_x"].as_f64().unwrap_or(0.0), 0, max_sx).to_string(),
                    );
                    coords.push(
                        clamp_int(pt["stream_y"].as_f64().unwrap_or(0.0), 0, max_sy).to_string(),
                    );
                }
                draw_lines.push(format!(
                    "stroke {} color={color} width={width} @{item_id}",
                    coords.join(" ")
                ));
            }
            "arrow" | "line" => {
                let x1 = clamp_int(mapped["stream_x1"].as_f64().unwrap_or(0.0), 0, max_sx);
                let y1 = clamp_int(mapped["stream_y1"].as_f64().unwrap_or(0.0), 0, max_sy);
                let x2 = clamp_int(mapped["stream_x2"].as_f64().unwrap_or(0.0), 0, max_sx);
                let y2 = clamp_int(mapped["stream_y2"].as_f64().unwrap_or(0.0), 0, max_sy);
                let label = sanitize_label(
                    obj.get("label").and_then(|v| v.as_str()),
                    self.config.max_label_len,
                );
                let label_part = if !label.is_empty() && kind == "arrow" {
                    format!(" \"{label}\"")
                } else {
                    String::new()
                };
                draw_lines.push(format!(
                    "{kind} {x1} {y1} {x2} {y2}{label_part} color={color} width={width} @{item_id}"
                ));
            }
            "box" => {
                let x = clamp_int(mapped["stream_x"].as_f64().unwrap_or(0.0), 0, max_sx);
                let y = clamp_int(mapped["stream_y"].as_f64().unwrap_or(0.0), 0, max_sy);
                let w = (mapped["width_stream"].as_f64().unwrap_or(2.0).round_ties_even() as i64)
                    .max(2);
                let h = (mapped["height_stream"].as_f64().unwrap_or(2.0).round_ties_even() as i64)
                    .max(2);
                let label = sanitize_label(
                    obj.get("label").and_then(|v| v.as_str()),
                    self.config.max_label_len,
                );
                let label_part = if label.is_empty() {
                    String::new()
                } else {
                    format!(" \"{label}\"")
                };
                draw_lines.push(format!("box {x} {y} {w} {h}{label_part} color={color} @{item_id}"));
            }
            "label" => {
                let x = clamp_int(mapped["stream_x"].as_f64().unwrap_or(0.0), 0, max_sx);
                let y = clamp_int(mapped["stream_y"].as_f64().unwrap_or(0.0), 0, max_sy);
                let text = sanitize_label(
                    obj.get("text")
                        .or_else(|| obj.get("label"))
                        .and_then(|v| v.as_str())
                        .or(Some(actor_id.as_str())),
                    self.config.max_label_len,
                );
                draw_lines.push(format!("label {x} {y} \"{text}\" color={color} @{item_id}"));
            }
            "erase" => {
                draw_lines.push(format!("erase @{item_id}"));
            }
            "clear" => {
                draw_lines.push("clear".to_string());
            }
            _ => {}
        }

        if !draw_lines.is_empty() && !hidden {
            socket_payloads.push(json!({
                "op": "act",
                "client": actor_id,
                "kind": actor_kind,
                "lines": draw_lines,
                "layer": layer_id,
                "surface_id": surface_id,
            }));
        }

        socket_payloads.push(json!({
            "op": "space_layer_publish",
            "space_id": space_id,
            "actor_id": actor_id,
            "actor_kind": actor_kind,
            "layer_id": layer_id,
            "item_id": item_id,
            "kind": kind,
            "payload": {
                "surface_id": surface_id,
                "color": color,
                "width": width,
                "draw_lines": draw_lines,
                "mapped": mapped,
            },
        }));

        Ok(TranslatedOverlayEvent {
            surface_id,
            made_by: actor_id.clone(),
            item_id: item_id.clone(),
            actor_id,
            actor_kind,
            layer_id,
            effective_acl,
            operation: op.into(),
            kind,
            mapped: Some(mapped),
            draw_lines,
            socket_payloads,
        })
    }
}

/// A point as the browser writes it: `{u, v}`, `{x, y}` (both in picture space), or `{values: [u, v, ...]}`.
pub fn point_uv(p: &Value) -> Option<(f64, f64)> {
    if let Some(values) = p.get("values").and_then(Value::as_array) {
        return Some((values.first()?.as_f64()?, values.get(1)?.as_f64()?));
    }
    let u = p.get("u").or_else(|| p.get("x"))?.as_f64()?;
    let v = p.get("v").or_else(|| p.get("y"))?.as_f64()?;
    Some((u, v))
}

/// One bridge operation from a friend's page, as draw events for the translator.
/// Erase, undo and hide all arrive as `effects.hide_refs`, each naming one of the sender's own
/// operations. Pen, highlight and polygon become strokes; line, arrow, rectangle and ellipse
/// become their primitives. Other tools (selection, moves) draw nothing.
/// Tools that choose or move the view, never a drawing.
fn is_select_or_move(tool: &str) -> bool {
    let t = tool.to_ascii_lowercase();
    ["select", "move", "pan", "zoom", "hand", "lasso_select"].iter().any(|w| t.contains(w))
}

pub fn mark_events(op: &Value, actor: &str, surface_id: &str) -> Vec<Value> {
    let body = op.get("body").unwrap_or(&Value::Null);
    // A mark's paths: the first is shown under the mark's own name, the others with their number after it. The page
    // calls them `<mark>:set:<number>` when it erases one.
    let item_of = |id: &str, path: &str| if path == "0" { format!("{actor}:{id}") } else { format!("{actor}:{id}-{path}") };
    let mut events = Vec::new();
    for raw in body
        .pointer("/effects/hide_refs")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
    {
        events.push(json!({
            "kind": "erase",
            "surface_id": surface_id,
            "actor_id": actor,
            "actor_kind": "person",
            "item_id": raw.rsplit_once(":set:").map_or_else(|| item_of(raw, "0"), |(id, path)| item_of(id, path)),
        }));
    }
    let tool = op.get("tool_ref").and_then(Value::as_str).unwrap_or("");
    if tool == "tool:erase" {
        return events;
    }
    let id = op.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()).unwrap_or("mark");
    let sets: Vec<Vec<(f64, f64)>> = body
        .get("coordinate_sets")
        .or_else(|| body.get("coordinateSets"))
        .and_then(Value::as_array)
        .map(|sets| {
            sets.iter()
                .map(|set| {
                    set.get("points")
                        .and_then(Value::as_array)
                        .map(|pts| pts.iter().filter_map(point_uv).collect())
                        .unwrap_or_default()
                })
                .collect()
        })
        .unwrap_or_default();
    for (i, pts) in sets.iter().enumerate() {
        let item = item_of(id, &i.to_string());
        let base = |kind: &str| {
            json!({ "kind": kind, "surface_id": surface_id, "actor_id": actor, "actor_kind": "person", "item_id": item })
        };
        match (tool, pts.as_slice()) {
            ("tool:draw" | "tool:highlight" | "tool:custom" | "tool:polygon", p) if p.len() >= 2 => {
                let mut ev = base("stroke");
                ev["points"] = Value::Array(p.iter().map(|(u, v)| json!({ "u": u, "v": v })).collect());
                events.push(ev);
            }
            ("tool:line" | "tool:arrow", [(u1, v1), (u2, v2), ..]) => {
                let mut ev = base(if tool == "tool:line" { "line" } else { "arrow" });
                ev["u1"] = json!(u1);
                ev["v1"] = json!(v1);
                ev["u2"] = json!(u2);
                ev["v2"] = json!(v2);
                events.push(ev);
            }
            ("tool:rectangle", [(u1, v1), (u2, v2), ..]) => {
                let mut ev = base("box");
                ev["u"] = json!(u1.min(*u2));
                ev["v"] = json!(v1.min(*v2));
                ev["w_norm"] = json!((u2 - u1).abs());
                ev["h_norm"] = json!((v2 - v1).abs());
                events.push(ev);
            }
            ("tool:ellipse", [(u1, v1), (u2, v2), ..]) => {
                let mut ev = base("circle");
                ev["u"] = json!((u1 + u2) / 2.0);
                ev["v"] = json!((v1 + v2) / 2.0);
                ev["radius_norm"] = json!((u2 - u1).abs().max((v2 - v1).abs()) / 2.0);
                events.push(ev);
            }
            // Any other mark tool with a path draws as a stroke (the experience chat adds new marks).
            // Tools that only select, move, pan or zoom draw nothing.
            (t, p) if p.len() >= 2 && !is_select_or_move(t) => {
                let mut ev = base("stroke");
                ev["points"] = Value::Array(p.iter().map(|(u, v)| json!({ "u": u, "v": v })).collect());
                events.push(ev);
            }
            _ => {}
        }
    }
    events
}
