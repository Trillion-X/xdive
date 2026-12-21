//! Cross-screen and camera-aware placement router across every screen and camera in a house
//! (port of `cross_screen_router.py`).
//!
//! Architecture patterns enforced:
//! - Pattern 1: Structured Error Taxonomy (`CaptureError`)
//! - Pattern 5: Validated `CrossScreenPolicy` with bounds
//! - Pattern 12: Data Integrity Guards (finite normalized rects within `[0, 1]`, min size enforcement)
//! - Pattern 81: Open `BTreeSet<String>` for verbs, actor kinds, item kinds — ZERO closed enums!

use crate::display_surfaces::{DisplaySurfaceRecord, DisplaySurfaceRegistry, DisplaySurfaceRow};
use crate::errors::{require_finite, CaptureError, CaptureErrorCode};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CameraSourceRow {
    pub camera_id: String,
    pub label: String,
    pub room: String,
    pub host_computer_id: String,
    pub source_kind: String,
    #[serde(default)]
    pub online: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CrossScreenPlacement {
    pub placement_id: String,
    pub item_id: String,
    pub item_kind: String,
    pub surface_id: String,
    pub room: String,
    pub actor_id: String,
    pub actor_kind: String,
    pub made_by: String,
    pub norm_rect: [f64; 4],
    pub pixel_rect: [i64; 4],
    pub camera_id: Option<String>,
    #[serde(default)]
    pub requires_wake: bool,
}

/// Open-DATA policy mirroring `read-data/cross-screen-placement.json` (Pattern 81).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CrossScreenPolicy {
    #[serde(default = "default_schema_version")]
    pub schema_version: u32,
    #[serde(default = "default_owner_tool")]
    pub owner_tool: String,
    pub supported_verbs: BTreeSet<String>,
    pub allowed_actor_kinds: BTreeSet<String>,
    pub allowed_item_kinds: BTreeSet<String>,
    #[serde(default)]
    pub default_camera_rows: Vec<CameraSourceRow>,
    #[serde(default = "default_min_norm_size")]
    pub min_normalized_size: f64,
    #[serde(default = "default_true")]
    pub require_online_or_wake_capable: bool,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
}

fn default_schema_version() -> u32 { 1 }
fn default_owner_tool() -> String { "capture-the-screen".into() }
fn default_min_norm_size() -> f64 { 0.02 }
fn default_true() -> bool { true }

impl Default for CrossScreenPolicy {
    fn default() -> Self {
        let supported_verbs = [
            "place_item",
            "move_item",
            "mirror_item",
            "hand_off_focus",
            "pin_camera_feed",
        ]
        .into_iter()
        .map(String::from)
        .collect();

        let allowed_actor_kinds = ["person", "agent", "device"]
            .into_iter()
            .map(String::from)
            .collect();

        let allowed_item_kinds = [
            "card",
            "note",
            "window_snapshot",
            "model-3d",
            "camera_feed",
            "cursor_anchor",
            "media_preview",
        ]
        .into_iter()
        .map(String::from)
        .collect();

        let default_camera_rows = vec![
            CameraSourceRow {
                camera_id: "cam-studio-whiteboard".into(),
                label: "Studio Whiteboard Camera".into(),
                room: "studio".into(),
                host_computer_id: "computer:primary-workstation".into(),
                source_kind: "whiteboard_frame".into(),
                online: false,
            },
            CameraSourceRow {
                camera_id: "cam-living-room-wide".into(),
                label: "Living Room Wide Camera".into(),
                room: "living_room".into(),
                host_computer_id: "computer:media-host".into(),
                source_kind: "room_photo".into(),
                online: false,
            },
        ];

        let mut reason_codes = BTreeMap::new();
        reason_codes.insert(
            "unknown_verb".into(),
            "Placement verb is not listed in supported_verbs.".into(),
        );
        reason_codes.insert(
            "unknown_surface".into(),
            "Target screen surface is not registered.".into(),
        );
        reason_codes.insert(
            "unknown_camera".into(),
            "Referenced camera source is not registered.".into(),
        );
        reason_codes.insert(
            "surface_unreachable".into(),
            "Target screen surface is offline and not wake-capable.".into(),
        );
        reason_codes.insert(
            "invalid_actor_kind".into(),
            "Actor kind is not listed in allowed_actor_kinds.".into(),
        );
        reason_codes.insert(
            "invalid_item_kind".into(),
            "Item kind is not listed in allowed_item_kinds.".into(),
        );
        reason_codes.insert(
            "invalid_rect".into(),
            "Normalized placement rect must stay within [0, 1] with positive width and height."
                .into(),
        );
        reason_codes.insert(
            "placement_not_found".into(),
            "Cannot move or mirror a placement_id that does not exist.".into(),
        );

        Self {
            schema_version: 1,
            owner_tool: default_owner_tool(),
            supported_verbs,
            allowed_actor_kinds,
            allowed_item_kinds,
            default_camera_rows,
            min_normalized_size: default_min_norm_size(),
            require_online_or_wake_capable: true,
            reason_codes,
        }
    }
}

impl CrossScreenPolicy {
    pub fn load_from_path(path: &Path) -> Result<Self, CaptureError> {
        let raw = fs::read_to_string(path).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::IoError,
                "cross_screen_policy_read_failed",
                format!("failed reading {}: {e}", path.display()),
            )
        })?;
        let policy: Self = serde_json::from_str(&raw).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::SerializationError,
                "cross_screen_policy_parse_failed",
                format!("invalid cross-screen policy JSON: {e}"),
            )
        })?;
        policy.validate()?;
        Ok(policy)
    }

    pub fn validate(&self) -> Result<(), CaptureError> {
        require_finite(self.min_normalized_size, "min_normalized_size")?;
        if self.min_normalized_size <= 0.0 || self.min_normalized_size > 1.0 {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_min_normalized_size",
                format!(
                    "min_normalized_size={} must be in (0.0, 1.0]",
                    self.min_normalized_size
                ),
            ));
        }
        Ok(())
    }

    fn reason<'a>(&'a self, key: &'a str) -> &'a str {
        self.reason_codes
            .get(key)
            .map(|s| s.as_str())
            .unwrap_or(key)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecuteVerbRequest {
    pub verb: String,
    pub actor_id: String,
    pub actor_kind: String,
    pub surface_id: String,
    #[serde(default)]
    pub item_id: String,
    #[serde(default = "default_card_kind")]
    pub item_kind: String,
    #[serde(default)]
    pub placement_id: Option<String>,
    #[serde(default = "default_rect")]
    pub rect: [f64; 4],
    #[serde(default)]
    pub camera_id: Option<String>,
    #[serde(default)]
    pub made_by: Option<String>,
    #[serde(default)]
    pub persist: bool,
}

fn default_card_kind() -> String { "card".into() }
fn default_rect() -> [f64; 4] { [0.1, 0.1, 0.4, 0.4] }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecuteVerbResponse {
    pub verb: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub placement: Option<CrossScreenPlacement>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub surface_pixel_size: Option<[u32; 2]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub actor_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub actor_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub surface_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub room: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requires_wake: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HouseTopology {
    pub surfaces: Vec<DisplaySurfaceRecord>,
    pub cameras: Vec<CameraSourceRow>,
    pub placements: Vec<CrossScreenPlacement>,
    pub focused_surface_by_actor: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedRouterState {
    cameras: Vec<CameraSourceRow>,
    placements: Vec<CrossScreenPlacement>,
    focused_surface_by_actor: BTreeMap<String, String>,
}

/// Routes item placements, focus handoffs, and camera pins across every screen and camera.
pub struct CrossScreenPlacementRouter {
    pub policy: CrossScreenPolicy,
    pub displays: DisplaySurfaceRegistry,
    state_path: Option<PathBuf>,
    pub cameras: BTreeMap<String, CameraSourceRow>,
    pub placements: BTreeMap<String, CrossScreenPlacement>,
    pub focused_surface_by_actor: BTreeMap<String, String>,
}

impl CrossScreenPlacementRouter {
    pub fn new(
        displays: DisplaySurfaceRegistry,
        policy: CrossScreenPolicy,
        state_path: Option<PathBuf>,
    ) -> Result<Self, CaptureError> {
        policy.validate()?;
        let mut cameras = BTreeMap::new();
        for c in &policy.default_camera_rows {
            cameras.insert(c.camera_id.clone(), c.clone());
        }
        let mut router = Self {
            policy,
            displays,
            state_path,
            cameras,
            placements: BTreeMap::new(),
            focused_surface_by_actor: BTreeMap::new(),
        };
        if let Some(ref p) = router.state_path.clone() {
            if p.is_file() {
                router.load_state(p)?;
            }
        }
        Ok(router)
    }

    fn load_state(&mut self, path: &Path) -> Result<(), CaptureError> {
        let raw = fs::read_to_string(path).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::IoError,
                "router_state_read_failed",
                format!("failed reading router state {}: {e}", path.display()),
            )
        })?;
        let doc: PersistedRouterState = serde_json::from_str(&raw).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::SerializationError,
                "router_state_parse_failed",
                format!("invalid router state JSON: {e}"),
            )
        })?;
        for c in doc.cameras {
            self.cameras.insert(c.camera_id.clone(), c);
        }
        for p in doc.placements {
            self.placements.insert(p.placement_id.clone(), p);
        }
        self.focused_surface_by_actor = doc.focused_surface_by_actor;
        Ok(())
    }

    pub fn save_state(&self) -> Result<(), CaptureError> {
        let Some(ref p) = self.state_path else {
            return Ok(());
        };
        if let Some(parent) = p.parent().filter(|d| !d.as_os_str().is_empty()) {
            fs::create_dir_all(parent).map_err(|e| {
                CaptureError::new(
                    CaptureErrorCode::IoError,
                    "router_state_dir_failed",
                    e.to_string(),
                )
            })?;
        }
        let doc = PersistedRouterState {
            cameras: self.cameras.values().cloned().collect(),
            placements: self.placements.values().cloned().collect(),
            focused_surface_by_actor: self.focused_surface_by_actor.clone(),
        };
        let payload = serde_json::to_string_pretty(&doc).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::SerializationError,
                "router_state_serialize_failed",
                e.to_string(),
            )
        })?;
        let tmp = p.with_extension("json.tmp");
        fs::write(&tmp, payload).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::IoError,
                "router_state_write_failed",
                e.to_string(),
            )
        })?;
        fs::rename(&tmp, p).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::IoError,
                "router_state_rename_failed",
                e.to_string(),
            )
        })?;
        Ok(())
    }

    pub fn upsert_camera(&mut self, camera: CameraSourceRow) -> CameraSourceRow {
        self.cameras.insert(camera.camera_id.clone(), camera.clone());
        camera
    }

    fn resolve_surface(&self, surface_id: &str) -> Result<DisplaySurfaceRow, CaptureError> {
        let surface = self
            .displays
            .surfaces
            .get(surface_id)
            .cloned()
            .ok_or_else(|| {
                CaptureError::new(
                    CaptureErrorCode::UnknownSurface,
                    "unknown_surface",
                    format!("{}: '{surface_id}'", self.policy.reason("unknown_surface")),
                )
            })?;
        if self.policy.require_online_or_wake_capable && !surface.online && !surface.wake_capable {
            return Err(CaptureError::new(
                CaptureErrorCode::SurfaceUnreachable,
                "surface_unreachable",
                format!(
                    "{}: '{surface_id}'",
                    self.policy.reason("surface_unreachable")
                ),
            ));
        }
        Ok(surface)
    }

    fn validate_rect(&self, rect: [f64; 4]) -> Result<[f64; 4], CaptureError> {
        let [fx, fy, fw, fh] = rect;
        require_finite(fx, "rect.x")?;
        require_finite(fy, "rect.y")?;
        require_finite(fw, "rect.w")?;
        require_finite(fh, "rect.h")?;
        if fw < self.policy.min_normalized_size
            || fh < self.policy.min_normalized_size
            || fx < 0.0
            || fy < 0.0
            || (fx + fw) > 1.0 + 1e-6
            || (fy + fh) > 1.0 + 1e-6
        {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidRect,
                "invalid_rect",
                format!(
                    "{}: ({fx}, {fy}, {fw}, {fh})",
                    self.policy.reason("invalid_rect")
                ),
            ));
        }
        Ok([fx, fy, fw, fh])
    }

    /// Execute one cross-screen placement verb uniformly for any actor (person, agent, device).
    pub fn execute_verb(
        &mut self,
        req: &ExecuteVerbRequest,
    ) -> Result<ExecuteVerbResponse, CaptureError> {
        if !self.policy.supported_verbs.contains(&req.verb) {
            return Err(CaptureError::new(
                CaptureErrorCode::UnknownVerb,
                "unknown_verb",
                format!("{}: '{}'", self.policy.reason("unknown_verb"), req.verb),
            ));
        }
        if !self.policy.allowed_actor_kinds.contains(&req.actor_kind) {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidActorKind,
                "invalid_actor_kind",
                format!(
                    "{}: '{}'",
                    self.policy.reason("invalid_actor_kind"),
                    req.actor_kind
                ),
            ));
        }

        let surface = self.resolve_surface(&req.surface_id)?;
        let requires_wake = !surface.online && surface.wake_capable;

        if req.verb == "hand_off_focus" {
            self.focused_surface_by_actor
                .insert(req.actor_id.clone(), surface.surface_id.clone());
            if req.persist {
                self.save_state()?;
            }
            return Ok(ExecuteVerbResponse {
                verb: req.verb.clone(),
                placement: None,
                surface_pixel_size: None,
                actor_id: Some(req.actor_id.clone()),
                actor_kind: Some(req.actor_kind.clone()),
                surface_id: Some(surface.surface_id),
                room: Some(surface.room),
                requires_wake: Some(requires_wake),
            });
        }

        let mut item_id = req.item_id.clone();
        let mut item_kind = req.item_kind.clone();
        let mut camera_id = req.camera_id.clone();

        if req.verb == "pin_camera_feed" {
            let cid = camera_id.as_deref().unwrap_or("");
            if cid.is_empty() || !self.cameras.contains_key(cid) {
                return Err(CaptureError::new(
                    CaptureErrorCode::UnknownCamera,
                    "unknown_camera",
                    format!("{}: '{cid}'", self.policy.reason("unknown_camera")),
                ));
            }
            item_kind = "camera_feed".into();
            if item_id.is_empty() {
                item_id = cid.to_string();
            }
        }

        let target_pid = if req.verb == "move_item" || req.verb == "mirror_item" {
            let pid = req.placement_id.as_deref().unwrap_or("");
            let existing = self.placements.get(pid).cloned().ok_or_else(|| {
                CaptureError::new(
                    CaptureErrorCode::PlacementNotFound,
                    "placement_not_found",
                    format!("{}: '{pid}'", self.policy.reason("placement_not_found")),
                )
            })?;
            item_id = existing.item_id;
            item_kind = existing.item_kind;
            camera_id = existing.camera_id;
            if req.verb == "move_item" {
                pid.to_string()
            } else {
                format!("{pid}:mirror:{}", surface.surface_id)
            }
        } else {
            if !self.policy.allowed_item_kinds.contains(&item_kind) {
                return Err(CaptureError::new(
                    CaptureErrorCode::InvalidItemKind,
                    "invalid_item_kind",
                    format!(
                        "{}: '{item_kind}'",
                        self.policy.reason("invalid_item_kind")
                    ),
                ));
            }
            req.placement_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| {
                    let suffix = if item_id.is_empty() {
                        (self.placements.len() + 1).to_string()
                    } else {
                        item_id.clone()
                    };
                    format!("pl:{}:{}", surface.surface_id, suffix)
                })
        };

        let [nx, ny, nw, nh] = self.validate_rect(req.rect)?;
        let px = (nx * surface.width_px as f64).round_ties_even() as i64;
        let py = (ny * surface.height_px as f64).round_ties_even() as i64;
        let pw = (nw * surface.width_px as f64).round_ties_even() as i64;
        let ph = (nh * surface.height_px as f64).round_ties_even() as i64;

        let row = CrossScreenPlacement {
            placement_id: target_pid.clone(),
            item_id,
            item_kind,
            surface_id: surface.surface_id.clone(),
            room: surface.room.clone(),
            actor_id: req.actor_id.clone(),
            actor_kind: req.actor_kind.clone(),
            made_by: req
                .made_by
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| req.actor_id.clone()),
            norm_rect: [nx, ny, nw, nh],
            pixel_rect: [px, py, pw, ph],
            camera_id,
            requires_wake,
        };
        self.placements.insert(target_pid, row.clone());
        if req.persist {
            self.save_state()?;
        }
        Ok(ExecuteVerbResponse {
            verb: req.verb.clone(),
            placement: Some(row),
            surface_pixel_size: Some([surface.width_px, surface.height_px]),
            actor_id: None,
            actor_kind: None,
            surface_id: None,
            room: None,
            requires_wake: None,
        })
    }

    pub fn list_house_topology(&self) -> HouseTopology {
        HouseTopology {
            surfaces: self.displays.surfaces.values().map(|s| s.to_record()).collect(),
            cameras: self.cameras.values().cloned().collect(),
            placements: self.placements.values().cloned().collect(),
            focused_surface_by_actor: self.focused_surface_by_actor.clone(),
        }
    }
}
