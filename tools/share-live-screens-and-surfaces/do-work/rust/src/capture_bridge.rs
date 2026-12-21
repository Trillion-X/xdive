//! Host Capture & Live Overlay Bridge for `tools/share-live-screens-and-surfaces`
//! (port of `capture_bridge.py` + SSE/control framing state machine + Unix socket client).
//!
//! Matches `capture_bridge.py` and `app/Sources/XdiveClient/UI/SurfaceTileBridge.swift` 100%:
//! - Fail-closed ACL evaluation (`view` / `draw` / `control` + per-session host approval)
//! - Exact `xdive` control-socket payloads (`op: "act"`, `op: "put"`, `op: "space_layer_publish"`)
//! - Exact `DrawOverlay.swift` draw lines (`circle`, `stroke`, `arrow`, `line`, `box`, `label`, `erase`, `clear`)
//! - Incremental SSE & control-framing state machine with Pattern 30 bounded history buffer
//! - Real Unix domain socket transport (`XdiveOverlaySocketClient`)

use crate::config::SurfaceBridgeConfig;
use crate::errors::{SurfaceBridgeError, SurfaceBridgeErrorCode};
use crate::surface_coords::{
    normalize_surface_bounds, normalized_to_host, OverlayPrimitiveRegistry, SurfaceBounds,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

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
    chosen.chars().take(max_len).collect()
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

pub fn sanitize_label(raw: Option<&str>, max_len: usize) -> String {
    raw.unwrap_or("")
        .replace('"', "'")
        .replace('\n', " ")
        .trim()
        .chars()
        .take(max_len)
        .collect()
}

#[inline]
pub fn clamp_int(value: f64, lo: i64, hi: i64) -> i64 {
    let (min_v, max_v) = if lo <= hi { (lo, hi) } else { (hi, lo) };
    if !value.is_finite() {
        return min_v;
    }
    (value.round_ties_even() as i64).clamp(min_v, max_v)
}

pub fn default_xdive_socket_path(port: u16) -> PathBuf {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    home.join(".xdive").join(format!("control-{port}.sock"))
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
        })
    }

    pub fn register_surface(&mut self, surface: SharedSurfaceRecord) -> SharedSurfaceRecord {
        self.surfaces.insert(surface.surface_id.clone(), surface.clone());
        surface
    }

    pub fn register_surface_json(
        &mut self,
        surface: &Value,
    ) -> Result<SharedSurfaceRecord, SurfaceBridgeError> {
        let rec = SharedSurfaceRecord::from_json(surface)?;
        Ok(self.register_surface(rec))
    }

    pub fn set_layer_visible(&mut self, surface_id: &str, actor_id: &str, visible: bool) {
        let key = (surface_id.to_string(), actor_id.to_string());
        if visible {
            self.hidden_layers.remove(&key);
        } else {
            self.hidden_layers.insert(key);
        }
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
        let kind = obj
            .get("kind")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();

        let op = match kind.as_str() {
            "cursor" | "pointer" => "cursor",
            "control_click" | "control_key" | "control_scroll" => "control",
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

        if op == "control" {
            let mapped = if let (Some(u), Some(v)) = (
                obj.get("u").and_then(|v| v.as_f64()),
                obj.get("v").and_then(|v| v.as_f64()),
            ) {
                Some(serde_json::to_value(normalized_to_host(u, v, bounds, true)?).map_err(|e| {
                    SurfaceBridgeError::new(
                        SurfaceBridgeErrorCode::SerializationError,
                        "SERIALIZE_ERROR",
                        e.to_string(),
                    )
                })?)
            } else {
                None
            };
            return Ok(TranslatedOverlayEvent {
                surface_id,
                made_by: actor_id.clone(),
                actor_id,
                actor_kind,
                layer_id,
                effective_acl,
                operation: "control".into(),
                kind,
                mapped,
                draw_lines: Vec::new(),
                socket_payloads: Vec::new(),
            });
        }

        let mapped = self
            .primitive_registry
            .map_overlay_primitive_to_host(event, bounds)?;
        let mut socket_payloads: Vec<Value> = Vec::new();

        if kind == "cursor" || kind == "pointer" {
            let sx = round_n(mapped["screen_x"].as_f64().unwrap_or(0.0), 2);
            let sy = round_n(mapped["screen_y"].as_f64().unwrap_or(0.0), 2);
            if !hidden {
                socket_payloads.push(json!({
                    "op": "put",
                    "client": actor_id,
                    "item_id": format!("surface:{surface_id}:cursor:{actor_id}"),
                    "made_by": actor_id,
                    "kind": "cursor",
                    "title": actor_id,
                    "x": sx,
                    "y": sy,
                    "color": color,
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
                    .map(|a| &a[..a.len().min(self.config.max_stroke_points)])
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

// ---------------------------------------------------------------------------
// Capture-Bridge SSE / Control Framing State Machine (Pattern 2 & Pattern 30)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BridgeLifecycleState {
    Connecting,
    Connected,
    Revoked,
    Closed,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BridgeFrameOutput {
    pub event_name: String,
    pub state: BridgeLifecycleState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub surfaces: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub translated: Option<TranslatedOverlayEvent>,
    pub revoked: bool,
}

/// Deterministic incremental SSE + control framing state machine with bounded frame history (Pattern 30).
pub struct BridgeSessionStateMachine {
    pub state: BridgeLifecycleState,
    pub translator: OverlayEventTranslator,
    pending_line: String,
    current_event: String,
    current_data: Vec<String>,
    current_data_bytes: usize,
    pub recent_outputs: VecDeque<BridgeFrameOutput>,
    pub events_processed: u64,
}

impl BridgeSessionStateMachine {
    pub fn new(
        room_id: impl Into<String>,
        config: SurfaceBridgeConfig,
    ) -> Result<Self, SurfaceBridgeError> {
        let cap = config.max_frame_history;
        let translator = OverlayEventTranslator::new(room_id, config)?;
        Ok(Self {
            state: BridgeLifecycleState::Connecting,
            translator,
            pending_line: String::new(),
            current_event: "message".into(),
            current_data: Vec::new(),
            current_data_bytes: 0,
            recent_outputs: VecDeque::with_capacity(cap),
            events_processed: 0,
        })
    }

    pub fn close(&mut self) {
        self.state = BridgeLifecycleState::Closed;
    }

    fn record_output(&mut self, out: BridgeFrameOutput) -> BridgeFrameOutput {
        let cap = self.translator.config.max_frame_history;
        if self.recent_outputs.len() >= cap {
            self.recent_outputs.pop_front();
        }
        self.recent_outputs.push_back(out.clone());
        out
    }

    /// Feed raw SSE text chunk; returns every completed framed event in order.
    pub fn feed_sse_chunk(
        &mut self,
        chunk: &str,
        now_ms: Option<f64>,
    ) -> Result<Vec<BridgeFrameOutput>, SurfaceBridgeError> {
        if self.state == BridgeLifecycleState::Revoked || self.state == BridgeLifecycleState::Closed
        {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::RoomRevoked,
                "ROOM_REVOKED",
                "bridge session is already revoked or closed",
            ));
        }
        self.pending_line.push_str(chunk);
        if self.pending_line.len() > self.translator.config.max_sse_line_bytes {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::FrameBufferOverflow,
                "SSE_FRAME_OVERFLOW",
                "SSE pending buffer exceeded max_sse_line_bytes",
            ));
        }

        let mut outputs = Vec::new();
        while let Some(pos) = self.pending_line.find('\n') {
            let mut line = self.pending_line.drain(..=pos).collect::<String>();
            while line.ends_with('\n') || line.ends_with('\r') {
                line.pop();
            }
            if line.is_empty() {
                if !self.current_data.is_empty() {
                    let raw_data = self.current_data.join("\n");
                    let parsed: Value = serde_json::from_str(&raw_data)
                        .unwrap_or_else(|_| json!({ "raw": raw_data }));
                    let ev_name = std::mem::replace(&mut self.current_event, "message".into());
                    self.current_data.clear();
                    self.current_data_bytes = 0;
                    self.events_processed += 1;
                    let out = self.handle_event(&ev_name, &parsed, now_ms)?;
                    outputs.push(self.record_output(out));
                    if self.state == BridgeLifecycleState::Revoked {
                        break;
                    }
                }
                continue;
            }
            if line.starts_with(':') {
                continue;
            }
            if let Some(rest) = line.strip_prefix("event:") {
                self.current_event = rest.trim().to_string();
            } else if let Some(rest) = line.strip_prefix("data:") {
                let piece = rest.trim().to_string();
                self.current_data_bytes = self.current_data_bytes.saturating_add(piece.len());
                if self.current_data_bytes > self.translator.config.max_sse_line_bytes {
                    self.current_data.clear();
                    self.current_data_bytes = 0;
                    return Err(SurfaceBridgeError::new(
                        SurfaceBridgeErrorCode::FrameBufferOverflow,
                        "SSE_DATA_OVERFLOW",
                        "accumulated SSE data exceeded max_sse_line_bytes",
                    ));
                }
                self.current_data.push(piece);
            }
        }
        Ok(outputs)
    }

    pub fn handle_event(
        &mut self,
        ev_name: &str,
        data: &Value,
        now_ms: Option<f64>,
    ) -> Result<BridgeFrameOutput, SurfaceBridgeError> {
        match ev_name {
            "room.revoked" => {
                self.state = BridgeLifecycleState::Revoked;
                Ok(BridgeFrameOutput {
                    event_name: ev_name.into(),
                    state: self.state,
                    surfaces: None,
                    translated: None,
                    revoked: true,
                })
            }
            "room.snapshot" => {
                if let Some(arr) = data.get("surfaces").and_then(|v| v.as_array()) {
                    for surf in arr {
                        let _ = self.translator.register_surface_json(surf)?;
                    }
                }
                self.state = BridgeLifecycleState::Connected;
                Ok(BridgeFrameOutput {
                    event_name: ev_name.into(),
                    state: self.state,
                    surfaces: Some(self.translator.surfaces.keys().cloned().collect()),
                    translated: None,
                    revoked: false,
                })
            }
            "surface.published" => {
                if let Some(surf) = data.get("surface").filter(|v| v.is_object()) {
                    self.translator.register_surface_json(surf)?;
                }
                if self.state == BridgeLifecycleState::Connecting {
                    self.state = BridgeLifecycleState::Connected;
                }
                Ok(BridgeFrameOutput {
                    event_name: ev_name.into(),
                    state: self.state,
                    surfaces: Some(self.translator.surfaces.keys().cloned().collect()),
                    translated: None,
                    revoked: false,
                })
            }
            "layer.visibility" => {
                let sid = data.get("surface_id").and_then(|v| v.as_str()).unwrap_or("");
                let aid = data.get("actor_id").and_then(|v| v.as_str()).unwrap_or("");
                let vis = data.get("visible").and_then(|v| v.as_bool()).unwrap_or(true);
                self.translator.set_layer_visible(sid, aid, vis);
                Ok(BridgeFrameOutput {
                    event_name: ev_name.into(),
                    state: self.state,
                    surfaces: None,
                    translated: None,
                    revoked: false,
                })
            }
            "overlay.event" => {
                let sid = data.get("surface_id").and_then(|v| v.as_str()).unwrap_or("");
                if !self.translator.surfaces.contains_key(sid) {
                    return Ok(BridgeFrameOutput {
                        event_name: ev_name.into(),
                        state: self.state,
                        surfaces: None,
                        translated: None,
                        revoked: false,
                    });
                }
                let peer_acl = data.get("acl_mode").and_then(|v| v.as_str()).unwrap_or("draw");
                let translated = self.translator.translate(data, peer_acl, false, None, now_ms)?;
                Ok(BridgeFrameOutput {
                    event_name: ev_name.into(),
                    state: self.state,
                    surfaces: None,
                    translated: Some(translated),
                    revoked: false,
                })
            }
            _ => Ok(BridgeFrameOutput {
                event_name: ev_name.into(),
                state: self.state,
                surfaces: None,
                translated: None,
                revoked: false,
            }),
        }
    }
}

// ---------------------------------------------------------------------------
// Unix Control Socket Client (port of capture_bridge.py#XdiveOverlaySocketClient)
// ---------------------------------------------------------------------------

pub struct XdiveOverlaySocketClient {
    pub socket_path: PathBuf,
    pub timeout: Duration,
}

impl XdiveOverlaySocketClient {
    pub fn new(socket_path: Option<PathBuf>, timeout_ms: u64) -> Self {
        Self {
            socket_path: socket_path
                .unwrap_or_else(|| default_xdive_socket_path(crate::config::DEFAULT_CONTROL_PORT)),
            timeout: Duration::from_millis(timeout_ms.max(1)),
        }
    }

    pub fn path(&self) -> &Path {
        &self.socket_path
    }

    #[cfg(unix)]
    pub fn send(&self, payload: &Value) -> Result<Value, SurfaceBridgeError> {
        use std::os::unix::net::UnixStream;
        if !self.socket_path.exists() {
            return Ok(json!({
                "ok": false,
                "offline": true,
                "socket": self.socket_path.display().to_string(),
            }));
        }
        let mut wire = serde_json::to_string(payload).map_err(|e| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::SerializationError,
                "SERIALIZE_ERROR",
                e.to_string(),
            )
        })?;
        wire.push('\n');

        let mut stream = UnixStream::connect(&self.socket_path).map_err(|e| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::SocketIoError,
                "SOCKET_CONNECT_FAILED",
                format!("connect {} failed: {e}", self.socket_path.display()),
            )
        })?;
        let _ = stream.set_read_timeout(Some(self.timeout));
        let _ = stream.set_write_timeout(Some(self.timeout));
        stream.write_all(wire.as_bytes()).map_err(|e| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::SocketIoError,
                "SOCKET_WRITE_FAILED",
                format!("write failed: {e}"),
            )
        })?;

        let mut buf = Vec::new();
        let mut chunk = [0u8; 4096];
        loop {
            match stream.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => {
                    buf.extend_from_slice(&chunk[..n]);
                    if chunk[..n].contains(&b'\n') {
                        break;
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                Err(e) => {
                    return Err(SurfaceBridgeError::new(
                        SurfaceBridgeErrorCode::SocketIoError,
                        "SOCKET_READ_FAILED",
                        format!("read failed: {e}"),
                    ));
                }
            }
        }
        let raw = String::from_utf8_lossy(&buf).trim().to_string();
        if raw.is_empty() {
            return Ok(json!({ "ok": true }));
        }
        let first_line = raw.lines().next().unwrap_or("");
        match serde_json::from_str::<Value>(first_line) {
            Ok(v) => Ok(v),
            Err(_) => Ok(json!({ "ok": false, "raw": raw })),
        }
    }

    #[cfg(not(unix))]
    pub fn send(&self, _payload: &Value) -> Result<Value, SurfaceBridgeError> {
        Ok(json!({
            "ok": false,
            "offline": true,
            "socket": self.socket_path.display().to_string(),
        }))
    }

    pub fn dispatch_translated(
        &self,
        translated: &TranslatedOverlayEvent,
    ) -> Result<Vec<Value>, SurfaceBridgeError> {
        let mut results = Vec::with_capacity(translated.socket_payloads.len());
        for payload in &translated.socket_payloads {
            results.push(self.send(payload)?);
        }
        Ok(results)
    }
}

// ---------------------------------------------------------------------------
// macOS screencapture fallback + Pure-std HTTP/1.1 & SSE Client (parity with capture_bridge.py)
// ---------------------------------------------------------------------------

/// Capture one JPEG frame of a macOS display via built-in `screencapture`
/// (port of `capture_bridge.py#capture_macos_display_jpeg`).
pub fn capture_macos_display_jpeg(display_index: u32) -> Result<Vec<u8>, SurfaceBridgeError> {
    let tmp_path = std::env::temp_dir().join(format!(
        "xdive-cap-{}-{}-{}.jpg",
        std::process::id(),
        display_index,
        now_epoch_ms() as u64
    ));
    let out = std::process::Command::new("screencapture")
        .args([
            "-x",
            "-t",
            "jpg",
            "-D",
            &display_index.to_string(),
            &tmp_path.display().to_string(),
        ])
        .output();
    let res = match out {
        Ok(o) if o.status.success() => std::fs::read(&tmp_path).map_err(|e| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::SocketIoError,
                "SCREENCAPTURE_READ_FAILED",
                format!("failed reading screencapture output: {e}"),
            )
        }),
        Ok(o) => Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::SocketIoError,
            "SCREENCAPTURE_FAILED",
            format!(
                "screencapture exited with {}: {}",
                o.status,
                String::from_utf8_lossy(&o.stderr)
            ),
        )),
        Err(e) => Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::SocketIoError,
            "SCREENCAPTURE_EXEC_FAILED",
            format!("failed running screencapture: {e}"),
        )),
    };
    let _ = std::fs::remove_file(&tmp_path);
    res
}

struct ParsedHttpUrl {
    scheme: String,
    host: String,
    port: u16,
    path_and_query: String,
}

fn parse_http_url(url: &str) -> Result<ParsedHttpUrl, SurfaceBridgeError> {
    let (scheme, rest) = if let Some(r) = url.strip_prefix("http://") {
        ("http".to_string(), r)
    } else if let Some(r) = url.strip_prefix("https://") {
        ("https".to_string(), r)
    } else {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::InvalidConfig,
            "INVALID_URL",
            format!("unsupported URL scheme: {url}"),
        ));
    };
    let (authority, path_and_query) = match rest.find('/') {
        Some(idx) => (&rest[..idx], rest[idx..].to_string()),
        None => (rest, "/".to_string()),
    };
    let default_port = if scheme == "https" { 443 } else { 80 };
    let (host, port) = if let Some(colon) = authority.rfind(':') {
        let p = authority[colon + 1..].parse::<u16>().map_err(|_| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::InvalidConfig,
                "INVALID_PORT",
                format!("invalid port in URL: {url}"),
            )
        })?;
        (authority[..colon].to_string(), p)
    } else {
        (authority.to_string(), default_port)
    };
    Ok(ParsedHttpUrl {
        scheme,
        host,
        port,
        path_and_query,
    })
}

fn decode_chunked_body(raw: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut idx = 0usize;
    while idx < raw.len() {
        let Some(rel_end) = raw[idx..].windows(2).position(|w| w == b"\r\n") else {
            break;
        };
        let size_str = std::str::from_utf8(&raw[idx..idx + rel_end])
            .unwrap_or("")
            .split(';')
            .next()
            .unwrap_or("")
            .trim();
        let Ok(sz) = usize::from_str_radix(size_str, 16) else {
            break;
        };
        idx += rel_end + 2;
        if sz == 0 || idx + sz > raw.len() {
            break;
        }
        out.extend_from_slice(&raw[idx..idx + sz]);
        idx += sz + 2;
    }
    out
}

/// Pure-`std` HTTP/1.1 JSON client (with `curl` fallback for `https://`),
/// matching `capture_bridge.py#http_json`.
pub fn http_json(
    url: &str,
    method: &str,
    payload: Option<&Value>,
    token: Option<&str>,
) -> Result<Value, SurfaceBridgeError> {
    let parsed = parse_http_url(url)?;
    if parsed.scheme == "https" {
        let mut cmd = std::process::Command::new("curl");
        cmd.args(["-fsS", "-X", method, "-H", "accept: application/json", "--max-time", "10"]);
        if let Some(tok) = token {
            cmd.args(["-H", &format!("authorization: Bearer {tok}")]);
        }
        if let Some(body) = payload {
            cmd.args(["-H", "content-type: application/json", "--data-raw", &body.to_string()]);
        }
        cmd.arg(url);
        let out = cmd.output().map_err(|e| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::SocketIoError,
                "HTTP_EXEC_FAILED",
                format!("https request failed: {e}"),
            )
        })?;
        if !out.status.success() {
            return Err(SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::SocketIoError,
                "HTTP_STATUS_ERROR",
                format!("https error: {}", String::from_utf8_lossy(&out.stderr)),
            ));
        }
        return serde_json::from_slice(&out.stdout).map_err(|e| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::SerializationError,
                "HTTP_JSON_PARSE_FAILED",
                e.to_string(),
            )
        });
    }

    use std::net::TcpStream;
    let addr = format!("{}:{}", parsed.host, parsed.port);
    let mut stream = TcpStream::connect(&addr).map_err(|e| {
        SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::SocketIoError,
            "HTTP_CONNECT_FAILED",
            format!("connect {addr} failed: {e}"),
        )
    })?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));

    let body_bytes = payload.map(|p| p.to_string().into_bytes()).unwrap_or_default();
    let mut req = format!(
        "{method} {} HTTP/1.1\r\nHost: {}:{}\r\nAccept: application/json\r\nConnection: close\r\n",
        parsed.path_and_query, parsed.host, parsed.port
    );
    if let Some(tok) = token {
        req.push_str(&format!("Authorization: Bearer {tok}\r\n"));
    }
    if payload.is_some() {
        req.push_str("Content-Type: application/json\r\n");
        req.push_str(&format!("Content-Length: {}\r\n", body_bytes.len()));
    }
    req.push_str("\r\n");

    stream.write_all(req.as_bytes()).map_err(|e| {
        SurfaceBridgeError::new(SurfaceBridgeErrorCode::SocketIoError, "HTTP_WRITE_FAILED", e.to_string())
    })?;
    if !body_bytes.is_empty() {
        stream.write_all(&body_bytes).map_err(|e| {
            SurfaceBridgeError::new(SurfaceBridgeErrorCode::SocketIoError, "HTTP_WRITE_FAILED", e.to_string())
        })?;
    }

    let mut resp = Vec::new();
    stream.read_to_end(&mut resp).map_err(|e| {
        SurfaceBridgeError::new(SurfaceBridgeErrorCode::SocketIoError, "HTTP_READ_FAILED", e.to_string())
    })?;
    let header_end = resp
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::SocketIoError,
                "HTTP_MALFORMED_RESPONSE",
                "malformed HTTP response",
            )
        })?;
    let headers_str = String::from_utf8_lossy(&resp[..header_end]);
    let status_code = headers_str
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(500);
    if !(200..300).contains(&status_code) {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::SocketIoError,
            "HTTP_STATUS_ERROR",
            format!("HTTP {status_code} for {method} {url}"),
        ));
    }
    let is_chunked = headers_str
        .to_ascii_lowercase()
        .contains("transfer-encoding: chunked");
    let raw_body = &resp[header_end + 4..];
    let decoded = if is_chunked {
        decode_chunked_body(raw_body)
    } else {
        raw_body.to_vec()
    };
    serde_json::from_slice(&decoded).map_err(|e| {
        SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::SerializationError,
            "HTTP_JSON_PARSE_FAILED",
            e.to_string(),
        )
    })
}

/// Consume an SSE stream from `signal_server.mjs` using `Authorization: Bearer` and invoke `on_event`
/// (port of `capture_bridge.py#stream_sse_events`).
pub fn stream_sse_events<F>(
    events_url: &str,
    token: Option<&str>,
    max_events: Option<usize>,
    mut on_event: F,
) -> Result<usize, SurfaceBridgeError>
where
    F: FnMut(&str, &Value) -> bool,
{
    use std::io::{BufRead, BufReader};
    let parsed = parse_http_url(events_url)?;
    let mut count = 0usize;
    let mut event_name = "message".to_string();
    let mut data_lines: Vec<String> = Vec::new();

    let mut process_line = |raw_line: &str| -> bool {
        let line = raw_line.trim_end_matches(&['\r', '\n'][..]);
        if line.is_empty() {
            if !data_lines.is_empty() {
                let raw_data = data_lines.join("\n");
                let parsed_json: Value = serde_json::from_str(&raw_data)
                    .unwrap_or_else(|_| json!({ "raw": raw_data }));
                count += 1;
                let keep_going = on_event(&event_name, &parsed_json);
                event_name = "message".to_string();
                data_lines.clear();
                if !keep_going || max_events.map_or(false, |m| count >= m) {
                    return false;
                }
            }
            return true;
        }
        if line.starts_with(':') {
            return true;
        }
        if let Some(rest) = line.strip_prefix("event:") {
            event_name = rest.trim().to_string();
        } else if let Some(rest) = line.strip_prefix("data:") {
            data_lines.push(rest.trim().to_string());
        }
        true
    };

    if parsed.scheme == "https" {
        let mut cmd = std::process::Command::new("curl");
        cmd.args(["-sSN", "-H", "accept: text/event-stream", "--max-time", "60"]);
        if let Some(tok) = token {
            cmd.args(["-H", &format!("authorization: Bearer {tok}")]);
        }
        cmd.arg(events_url);
        cmd.stdout(std::process::Stdio::piped());
        let mut child = cmd.spawn().map_err(|e| {
            SurfaceBridgeError::new(
                SurfaceBridgeErrorCode::SocketIoError,
                "SSE_EXEC_FAILED",
                format!("failed spawning curl SSE stream: {e}"),
            )
        })?;
        if let Some(stdout) = child.stdout.take() {
            let mut reader = BufReader::new(stdout);
            let mut line = String::new();
            while reader.read_line(&mut line).unwrap_or(0) > 0 {
                let cont = process_line(&line);
                line.clear();
                if !cont {
                    break;
                }
            }
        }
        let _ = child.kill();
        let _ = child.wait();
        return Ok(count);
    }

    use std::net::TcpStream;
    let addr = format!("{}:{}", parsed.host, parsed.port);
    let mut stream = TcpStream::connect(&addr).map_err(|e| {
        SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::SocketIoError,
            "SSE_CONNECT_FAILED",
            format!("connect {addr} failed: {e}"),
        )
    })?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(60)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));

    let mut req = format!(
        "GET {} HTTP/1.1\r\nHost: {}:{}\r\nAccept: text/event-stream\r\nConnection: close\r\n",
        parsed.path_and_query, parsed.host, parsed.port
    );
    if let Some(tok) = token {
        req.push_str(&format!("Authorization: Bearer {tok}\r\n"));
    }
    req.push_str("\r\n");
    stream.write_all(req.as_bytes()).map_err(|e| {
        SurfaceBridgeError::new(SurfaceBridgeErrorCode::SocketIoError, "SSE_WRITE_FAILED", e.to_string())
    })?;

    let mut reader = BufReader::new(stream);
    let mut status_line = String::new();
    reader.read_line(&mut status_line).map_err(|e| {
        SurfaceBridgeError::new(SurfaceBridgeErrorCode::SocketIoError, "SSE_READ_FAILED", e.to_string())
    })?;
    let status_code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(500);
    if !(200..300).contains(&status_code) {
        return Err(SurfaceBridgeError::new(
            SurfaceBridgeErrorCode::SocketIoError,
            "SSE_HTTP_ERROR",
            format!("HTTP {status_code} opening SSE stream {events_url}"),
        ));
    }

    let mut is_chunked = false;
    loop {
        let mut hdr = String::new();
        if reader.read_line(&mut hdr).unwrap_or(0) == 0 {
            break;
        }
        if hdr == "\r\n" || hdr == "\n" {
            break;
        }
        if hdr.to_ascii_lowercase().contains("transfer-encoding: chunked") {
            is_chunked = true;
        }
    }

    if is_chunked {
        let mut pending = String::new();
        loop {
            let mut size_line = String::new();
            if reader.read_line(&mut size_line).unwrap_or(0) == 0 {
                break;
            }
            let sz_str = size_line.split(';').next().unwrap_or("").trim();
            let Ok(sz) = usize::from_str_radix(sz_str, 16) else {
                break;
            };
            if sz == 0 {
                break;
            }
            let mut chunk = vec![0u8; sz];
            if reader.read_exact(&mut chunk).is_err() {
                break;
            }
            let mut crlf = [0u8; 2];
            let _ = reader.read_exact(&mut crlf);
            pending.push_str(&String::from_utf8_lossy(&chunk));
            while let Some(pos) = pending.find('\n') {
                let line: String = pending.drain(..=pos).collect();
                if !process_line(&line) {
                    return Ok(count);
                }
            }
        }
    } else {
        let mut line = String::new();
        while reader.read_line(&mut line).unwrap_or(0) > 0 {
            let cont = process_line(&line);
            line.clear();
            if !cont {
                break;
            }
        }
    }

    Ok(count)
}
