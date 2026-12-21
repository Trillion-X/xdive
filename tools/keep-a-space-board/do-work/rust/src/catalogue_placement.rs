//! Bookmarked catalogue spatial placement engine with 3D AABB collision detection,
//! front/walkway clearances, grid/wall anchor snapping, and collision-avoiding auto-placement
//! (port + upgrade of `catalogue_placement.py`).
//!
//! Architecture patterns enforced:
//! - Pattern 1: Structured Error Taxonomy (`SpaceBoardError`)
//! - Pattern 5: Validated `CataloguePolicy`
//! - Pattern 12: Ingress finite/positive dimension & coordinate guards
//! - Pattern 81: Open `BTreeMap<String, f64>` units, open `BTreeSet<String>` mount_surfaces,
//!   open `BTreeMap<String, ClearanceSpec>` clearances — ZERO closed enums!

use crate::errors::{require_finite, require_positive, SpaceBoardError, SpaceBoardErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

#[inline]
fn round_n(val: f64, decimals: i32) -> f64 {
    let f = 10_f64.powi(decimals);
    (val * f).round_ties_even() / f
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ClearanceSpec {
    #[serde(default = "default_front")]
    pub front: f64,
    #[serde(default)]
    pub side: f64,
    #[serde(default)]
    pub back: f64,
}

fn default_front() -> f64 { 0.3 }

/// Open-DATA policy mirroring `read-data/catalogue-placement.json` (Pattern 81).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CataloguePolicy {
    #[serde(default = "default_schema_version")]
    pub schema_version: String,
    #[serde(default = "default_true")]
    pub actor_symmetry: bool,
    pub unit_to_meters: BTreeMap<String, f64>,
    pub mount_surfaces: BTreeSet<String>,
    pub default_clearances_m: BTreeMap<String, ClearanceSpec>,
    #[serde(default = "default_board_item_kind")]
    pub board_item_kind: String,
    #[serde(default = "default_walkway")]
    pub min_walkway_clearance_m: f64,
    #[serde(default = "default_eps")]
    pub collision_epsilon_m: f64,
}

fn default_schema_version() -> String { "1.0.0".into() }
fn default_true() -> bool { true }
fn default_board_item_kind() -> String { "model-3d".into() }
fn default_walkway() -> f64 { 0.60 }
fn default_eps() -> f64 { 0.001 }

impl Default for CataloguePolicy {
    fn default() -> Self {
        let mut unit_to_meters = BTreeMap::new();
        unit_to_meters.insert("m".into(), 1.0);
        unit_to_meters.insert("cm".into(), 0.01);
        unit_to_meters.insert("mm".into(), 0.001);
        unit_to_meters.insert("in".into(), 0.0254);
        unit_to_meters.insert("ft".into(), 0.3048);

        let mount_surfaces = ["floor", "wall", "tabletop", "ceiling"]
            .into_iter()
            .map(String::from)
            .collect();

        let mut default_clearances_m = BTreeMap::new();
        default_clearances_m.insert("seating".into(), ClearanceSpec { front: 0.60, side: 0.15, back: 0.05 });
        default_clearances_m.insert("table".into(), ClearanceSpec { front: 0.75, side: 0.60, back: 0.60 });
        default_clearances_m.insert("storage".into(), ClearanceSpec { front: 0.80, side: 0.05, back: 0.02 });
        default_clearances_m.insert("lighting".into(), ClearanceSpec { front: 0.15, side: 0.15, back: 0.15 });
        default_clearances_m.insert("equipment".into(), ClearanceSpec { front: 0.50, side: 0.20, back: 0.10 });
        default_clearances_m.insert("decor".into(), ClearanceSpec { front: 0.05, side: 0.05, back: 0.02 });

        Self {
            schema_version: default_schema_version(),
            actor_symmetry: true,
            unit_to_meters,
            mount_surfaces,
            default_clearances_m,
            board_item_kind: default_board_item_kind(),
            min_walkway_clearance_m: default_walkway(),
            collision_epsilon_m: default_eps(),
        }
    }
}

impl CataloguePolicy {
    pub fn validate(&self) -> Result<(), SpaceBoardError> {
        require_finite(self.collision_epsilon_m, "collision_epsilon_m")?;
        require_finite(self.min_walkway_clearance_m, "min_walkway_clearance_m")?;
        if self.collision_epsilon_m < 0.0 {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "invalid_collision_epsilon",
                "collision_epsilon_m must be >= 0",
            ));
        }
        if self.unit_to_meters.is_empty() || self.mount_surfaces.is_empty() {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "empty_catalogue_policy",
                "unit_to_meters and mount_surfaces must not be empty",
            ));
        }
        for (u, &scale) in &self.unit_to_meters {
            require_positive(scale, &format!("unit_to_meters[{u}]"))?;
        }
        Ok(())
    }
}

/// Convert a length value in `unit` to meters using open-DATA unit table.
pub fn to_meters(value: f64, unit: &str, policy: &CataloguePolicy) -> Result<f64, SpaceBoardError> {
    require_finite(value, "length value")?;
    let key = unit.trim().to_ascii_lowercase();
    let Some(&scale) = policy.unit_to_meters.get(&key) else {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::UnsupportedUnit,
            "unsupported_unit",
            format!("Unsupported length unit '{unit}'"),
        ));
    };
    Ok(value * scale)
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RoomBounds {
    pub room_id: String,
    pub width_m: f64,
    pub depth_m: f64,
    pub height_m: f64,
}

impl RoomBounds {
    pub fn validate(&self) -> Result<(), SpaceBoardError> {
        require_positive(self.width_m, "room.width_m")?;
        require_positive(self.depth_m, "room.depth_m")?;
        require_positive(self.height_m, "room.height_m")?;
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DimensionsM {
    pub width: f64,
    pub depth: f64,
    pub height: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CatalogueBookmark {
    pub bookmark_id: String,
    pub title: String,
    pub category: String,
    pub mount_surface: String,
    pub dimensions_m: DimensionsM,
    pub source_url: String,
    pub asset_uri: String,
    pub asset_sha256: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub bookmarked_by: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlacedCatalogueItem {
    pub placement_id: String,
    pub bookmark_id: String,
    pub room_id: String,
    pub placed_by: String,
    pub x_m: f64,
    pub y_m: f64,
    pub z_m: f64,
    pub yaw_deg: f64,
    pub width_m: f64,
    pub depth_m: f64,
    pub height_m: f64,
    pub board_item_kind: String,
}

impl PlacedCatalogueItem {
    /// Compute axis-aligned 3D bounding box `[x0, y0, z0, x1, y1, z1]` accounting for yaw rotation.
    pub fn aabb(&self) -> [f64; 6] {
        let (w, d) = rotated_footprint(self.width_m, self.depth_m, self.yaw_deg);
        [
            self.x_m,
            self.y_m,
            self.z_m,
            self.x_m + w,
            self.y_m + d,
            self.z_m + self.height_m,
        ]
    }

    pub fn to_board_op(&self, bookmark: &CatalogueBookmark) -> Value {
        json!({
            "op": "place_catalogue_item",
            "placement_id": self.placement_id,
            "kind": self.board_item_kind,
            "room_id": self.room_id,
            "made_by": self.placed_by,
            "bookmark_id": self.bookmark_id,
            "title": bookmark.title,
            "asset_uri": bookmark.asset_uri,
            "asset_sha256": bookmark.asset_sha256,
            "transform": {
                "position_m": [round_n(self.x_m, 4), round_n(self.y_m, 4), round_n(self.z_m, 4)],
                "yaw_deg": round_n(self.yaw_deg, 2),
                "dimensions_m": [round_n(self.width_m, 4), round_n(self.depth_m, 4), round_n(self.height_m, 4)],
            },
        })
    }
}

pub fn rotated_footprint(width_m: f64, depth_m: f64, yaw_deg: f64) -> (f64, f64) {
    let rem = yaw_deg.rem_euclid(180.0);
    if (rem - 90.0).abs() < 1e-6 {
        (depth_m, width_m)
    } else if rem < 1e-6 || (180.0 - rem).abs() < 1e-6 {
        (width_m, depth_m)
    } else {
        let rad = yaw_deg.to_radians();
        let c = rad.cos().abs();
        let s = rad.sin().abs();
        (width_m * c + depth_m * s, width_m * s + depth_m * c)
    }
}

pub fn boxes_overlap(a: [f64; 6], b: [f64; 6], eps: f64) -> bool {
    (a[0] + eps < b[3] && a[3] - eps > b[0])
        && (a[1] + eps < b[4] && a[4] - eps > b[1])
        && (a[2] + eps < b[5] && a[5] - eps > b[2])
}

/// Snap `(x_m, y_m)` onto a uniform metric grid (e.g. 0.05 m = 5 cm).
pub fn snap_to_grid(x_m: f64, y_m: f64, grid_m: f64) -> Result<(f64, f64), SpaceBoardError> {
    require_finite(x_m, "x_m")?;
    require_finite(y_m, "y_m")?;
    require_positive(grid_m, "grid_m")?;
    let sx = (x_m / grid_m).round() * grid_m;
    let sy = (y_m / grid_m).round() * grid_m;
    Ok((round_n(sx, 4), round_n(sy, 4)))
}

/// Compute snapped `(x_m, y_m)` for named room wall/corner/center anchors.
pub fn snap_to_anchor(
    room: &RoomBounds,
    width_m: f64,
    depth_m: f64,
    yaw_deg: f64,
    anchor: &str,
    margin_m: f64,
) -> Result<(f64, f64), SpaceBoardError> {
    room.validate()?;
    require_positive(width_m, "width_m")?;
    require_positive(depth_m, "depth_m")?;
    require_finite(yaw_deg, "yaw_deg")?;
    require_finite(margin_m, "margin_m")?;
    let m = margin_m.max(0.0);
    let (fw, fd) = rotated_footprint(width_m, depth_m, yaw_deg);
    let key = anchor.trim().to_ascii_lowercase();
    let (x, y) = match key.as_str() {
        "center" => ((room.width_m - fw) * 0.5, (room.depth_m - fd) * 0.5),
        "north_wall" => ((room.width_m - fw) * 0.5, m),
        "south_wall" => ((room.width_m - fw) * 0.5, (room.depth_m - fd - m).max(0.0)),
        "west_wall" => (m, (room.depth_m - fd) * 0.5),
        "east_wall" => ((room.width_m - fw - m).max(0.0), (room.depth_m - fd) * 0.5),
        "nw_corner" => (m, m),
        "ne_corner" => ((room.width_m - fw - m).max(0.0), m),
        "sw_corner" => (m, (room.depth_m - fd - m).max(0.0)),
        "se_corner" => (
            (room.width_m - fw - m).max(0.0),
            (room.depth_m - fd - m).max(0.0),
        ),
        other => {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::UnknownAnchor,
                "unknown_anchor",
                format!("Unknown spatial anchor '{other}'"),
            ));
        }
    };
    Ok((round_n(x, 4), round_n(y, 4)))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FitCheckResult {
    pub fits: bool,
    pub aabb: [f64; 6],
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedCatalogueStore {
    bookmarks: Vec<CatalogueBookmark>,
    placements: Vec<PlacedCatalogueItem>,
}

/// Bookmark store + physical fit & collision validator + collision-avoiding placement search.
pub struct CataloguePlacementStore {
    pub policy: CataloguePolicy,
    store_path: Option<PathBuf>,
    pub bookmarks: BTreeMap<String, CatalogueBookmark>,
    pub placements: BTreeMap<String, PlacedCatalogueItem>,
}

impl CataloguePlacementStore {
    pub fn new(
        store_path: Option<PathBuf>,
        policy: CataloguePolicy,
    ) -> Result<Self, SpaceBoardError> {
        policy.validate()?;
        let mut store = Self {
            policy,
            store_path,
            bookmarks: BTreeMap::new(),
            placements: BTreeMap::new(),
        };
        if let Some(ref p) = store.store_path.clone() {
            if p.is_file() {
                store.load(p)?;
            }
        }
        Ok(store)
    }

    fn load(&mut self, path: &Path) -> Result<(), SpaceBoardError> {
        let raw = fs::read_to_string(path).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::IoError,
                "catalogue_read_failed",
                format!("failed reading {}: {e}", path.display()),
            )
        })?;
        let doc: PersistedCatalogueStore = serde_json::from_str(&raw).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::SerializationError,
                "catalogue_parse_failed",
                e.to_string(),
            )
        })?;
        for bm in doc.bookmarks {
            self.bookmarks.insert(bm.bookmark_id.clone(), bm);
        }
        for pl in doc.placements {
            self.placements.insert(pl.placement_id.clone(), pl);
        }
        Ok(())
    }

    fn save(&self) -> Result<(), SpaceBoardError> {
        let Some(ref p) = self.store_path else {
            return Ok(());
        };
        if let Some(parent) = p.parent().filter(|d| !d.as_os_str().is_empty()) {
            fs::create_dir_all(parent).map_err(|e| {
                SpaceBoardError::new(
                    SpaceBoardErrorCode::IoError,
                    "catalogue_dir_failed",
                    e.to_string(),
                )
            })?;
        }
        let doc = PersistedCatalogueStore {
            bookmarks: self.bookmarks.values().cloned().collect(),
            placements: self.placements.values().cloned().collect(),
        };
        let payload = serde_json::to_string_pretty(&doc).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::SerializationError,
                "catalogue_serialize_failed",
                e.to_string(),
            )
        })?;
        let tmp = p.with_extension("json.tmp");
        fs::write(&tmp, payload).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::IoError,
                "catalogue_write_failed",
                e.to_string(),
            )
        })?;
        fs::rename(&tmp, p).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::IoError,
                "catalogue_rename_failed",
                e.to_string(),
            )
        })?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn add_bookmark(
        &mut self,
        title: &str,
        category: &str,
        mount_surface: &str,
        width: f64,
        depth: f64,
        height: f64,
        unit: &str,
        source_url: &str,
        asset_uri: &str,
        asset_sha256: &str,
        bookmarked_by: &str,
        tags: Vec<String>,
        bookmark_id: Option<String>,
    ) -> Result<CatalogueBookmark, SpaceBoardError> {
        if !self.policy.mount_surfaces.contains(mount_surface) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::UnsupportedMountSurface,
                "unsupported_mount_surface",
                format!(
                    "Unsupported mount_surface '{mount_surface}'; expected one of {:?}",
                    self.policy.mount_surfaces
                ),
            ));
        }
        let w_m = to_meters(width, unit, &self.policy)?;
        let d_m = to_meters(depth, unit, &self.policy)?;
        let h_m = to_meters(height, unit, &self.policy)?;
        if w_m <= 0.0 || d_m <= 0.0 || h_m <= 0.0 {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidDimensions,
                "invalid_dimensions",
                "Catalogue item dimensions must be strictly positive",
            ));
        }

        let bid = bookmark_id.unwrap_or_else(|| {
            let raw = format!("{title}|{source_url}|{asset_sha256}");
            let h = hex::encode(Sha256::digest(raw.as_bytes()));
            format!("cat:{}", &h[..12])
        });
        let bm = CatalogueBookmark {
            bookmark_id: bid.clone(),
            title: title.to_string(),
            category: category.to_string(),
            mount_surface: mount_surface.to_string(),
            dimensions_m: DimensionsM {
                width: round_n(w_m, 4),
                depth: round_n(d_m, 4),
                height: round_n(h_m, 4),
            },
            source_url: source_url.to_string(),
            asset_uri: asset_uri.to_string(),
            asset_sha256: asset_sha256.to_string(),
            tags,
            bookmarked_by: bookmarked_by.to_string(),
        };
        self.bookmarks.insert(bid, bm.clone());
        self.save()?;
        Ok(bm)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn check_fit(
        &self,
        bookmark_id: &str,
        room: &RoomBounds,
        x_m: f64,
        y_m: f64,
        z_m: f64,
        yaw_deg: f64,
        require_front_clearance: bool,
    ) -> Result<FitCheckResult, SpaceBoardError> {
        room.validate()?;
        require_finite(x_m, "x_m")?;
        require_finite(y_m, "y_m")?;
        require_finite(z_m, "z_m")?;
        require_finite(yaw_deg, "yaw_deg")?;

        let bm = self.bookmarks.get(bookmark_id).ok_or_else(|| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::UnknownBookmark,
                "unknown_bookmark",
                format!("Unknown bookmark_id '{bookmark_id}'"),
            )
        })?;
        let eps = self.policy.collision_epsilon_m;
        if bm.mount_surface == "floor" && z_m.abs() > eps {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::FloorMountRequired,
                "floor_mount_required",
                "Floor-mounted items must be placed at z=0.0m",
            ));
        }

        let cand = PlacedCatalogueItem {
            placement_id: "preview".into(),
            bookmark_id: bm.bookmark_id.clone(),
            room_id: room.room_id.clone(),
            placed_by: String::new(),
            x_m,
            y_m,
            z_m,
            yaw_deg,
            width_m: bm.dimensions_m.width,
            depth_m: bm.dimensions_m.depth,
            height_m: bm.dimensions_m.height,
            board_item_kind: self.policy.board_item_kind.clone(),
        };
        let aabb = cand.aabb();
        let [x0, y0, z0, x1, y1, z1] = aabb;
        if x0 < -eps
            || y0 < -eps
            || z0 < -eps
            || x1 > room.width_m + eps
            || y1 > room.depth_m + eps
            || z1 > room.height_m + eps
        {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::OutOfRoomBounds,
                "out_of_room_bounds",
                format!(
                    "Item AABB ({x0:.3}, {y0:.3}, {z0:.3}, {x1:.3}, {y1:.3}, {z1:.3}) exceeds room {} ({}x{}x{}m)",
                    room.room_id, room.width_m, room.depth_m, room.height_m
                ),
            ));
        }

        if require_front_clearance {
            let front_m = self
                .policy
                .default_clearances_m
                .get(&bm.category)
                .map(|c| c.front)
                .unwrap_or(0.3);
            if (room.depth_m - y1) + eps < front_m && y0 + eps < front_m {
                return Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::InsufficientFrontClearance,
                    "insufficient_front_clearance",
                    format!(
                        "Category '{}' requires at least {front_m}m front clearance",
                        bm.category
                    ),
                ));
            }
        }

        for existing in self.placements.values() {
            if existing.room_id != room.room_id {
                continue;
            }
            if boxes_overlap(aabb, existing.aabb(), eps) {
                return Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::CollisionWithExistingItem,
                    "collision_with_existing_item",
                    format!(
                        "Placement collides with existing item {}",
                        existing.placement_id
                    ),
                )
                .with_details(json!({ "colliding_placement_id": existing.placement_id })));
            }
        }

        Ok(FitCheckResult {
            fits: true,
            aabb: [
                round_n(x0, 4),
                round_n(y0, 4),
                round_n(z0, 4),
                round_n(x1, 4),
                round_n(y1, 4),
                round_n(z1, 4),
            ],
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub fn place_item(
        &mut self,
        bookmark_id: &str,
        room: &RoomBounds,
        placed_by: &str,
        x_m: f64,
        y_m: f64,
        z_m: f64,
        yaw_deg: f64,
        require_front_clearance: bool,
        placement_id: Option<String>,
    ) -> Result<Value, SpaceBoardError> {
        self.check_fit(
            bookmark_id,
            room,
            x_m,
            y_m,
            z_m,
            yaw_deg,
            require_front_clearance,
        )?;
        let bm = self.bookmarks[bookmark_id].clone();
        let pid = placement_id
            .unwrap_or_else(|| format!("place:{}:{}", room.room_id, self.placements.len() + 1));
        let item = PlacedCatalogueItem {
            placement_id: pid.clone(),
            bookmark_id: bm.bookmark_id.clone(),
            room_id: room.room_id.clone(),
            placed_by: placed_by.to_string(),
            x_m,
            y_m,
            z_m,
            yaw_deg,
            width_m: bm.dimensions_m.width,
            depth_m: bm.dimensions_m.depth,
            height_m: bm.dimensions_m.height,
            board_item_kind: self.policy.board_item_kind.clone(),
        };
        self.placements.insert(pid, item.clone());
        self.save()?;
        Ok(item.to_board_op(&bm))
    }

    /// Collision-avoiding spatial placement search: scans outward from `(preferred_x, preferred_y)`
    /// on a `step_m` grid to find the nearest valid collision-free position in `room`.
    #[allow(clippy::too_many_arguments)]
    pub fn find_non_colliding_position(
        &self,
        bookmark_id: &str,
        room: &RoomBounds,
        preferred_x: f64,
        preferred_y: f64,
        z_m: f64,
        yaw_deg: f64,
        step_m: f64,
        require_front_clearance: bool,
    ) -> Result<(f64, f64), SpaceBoardError> {
        room.validate()?;
        require_finite(preferred_x, "preferred_x")?;
        require_finite(preferred_y, "preferred_y")?;
        require_positive(step_m, "step_m")?;

        let bm = self.bookmarks.get(bookmark_id).ok_or_else(|| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::UnknownBookmark,
                "unknown_bookmark",
                format!("Unknown bookmark_id '{bookmark_id}'"),
            )
        })?;
        let (fw, fd) = rotated_footprint(bm.dimensions_m.width, bm.dimensions_m.depth, yaw_deg);
        let max_x = (room.width_m - fw).max(0.0);
        let max_y = (room.depth_m - fd).max(0.0);

        if self
            .check_fit(
                bookmark_id,
                room,
                preferred_x,
                preferred_y,
                z_m,
                yaw_deg,
                require_front_clearance,
            )
            .is_ok()
        {
            return Ok((round_n(preferred_x, 4), round_n(preferred_y, 4)));
        }

        let mut best: Option<(f64, f64, f64)> = None;
        let nx = ((max_x / step_m).floor() as usize).min(200);
        let ny = ((max_y / step_m).floor() as usize).min(200);
        for iy in 0..=ny {
            let cy = (iy as f64 * step_m).min(max_y);
            for ix in 0..=nx {
                let cx = (ix as f64 * step_m).min(max_x);
                if self
                    .check_fit(
                        bookmark_id,
                        room,
                        cx,
                        cy,
                        z_m,
                        yaw_deg,
                        require_front_clearance,
                    )
                    .is_ok()
                {
                    let dist2 = (cx - preferred_x).powi(2) + (cy - preferred_y).powi(2);
                    if best.map_or(true, |b| dist2 < b.0) {
                        best = Some((dist2, cx, cy));
                    }
                }
            }
        }

        match best {
            Some((_, x, y)) => Ok((round_n(x, 4), round_n(y, 4))),
            None => Err(SpaceBoardError::new(
                SpaceBoardErrorCode::NoCollisionFreeSlot,
                "no_collision_free_slot",
                format!(
                    "No collision-free placement found for '{bookmark_id}' in room '{}'",
                    room.room_id
                ),
            )),
        }
    }
}
