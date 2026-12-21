//! Generic physical display surface registry & cross-platform virtual screen / DPI geometry
//! (port of `display_surfaces.py`, `displays.py`, `displays_win.py`, `dpi.py`, `types.py`).
//!
//! Architecture patterns enforced:
//! - Pattern 1: Structured Error Taxonomy (`CaptureError`)
//! - Pattern 5: Validated open DATA config (`DisplaySurfaceConfig`)
//! - Pattern 12: Data Integrity Guards (strict positive dimensions, finite floats, valid DPI scale)
//! - Pattern 81: Open `BTreeMap<String, SurfaceClassSpec>` & `BTreeMap<String, Vec<String>>` — ZERO closed surface-class enum

use crate::errors::{require_finite, require_positive_finite, CaptureError, CaptureErrorCode};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

#[inline]
fn round_n(val: f64, decimals: i32) -> f64 {
    let f = 10_f64.powi(decimals);
    (val * f).round_ties_even() / f
}

// ---------------------------------------------------------------------------
// Virtual Screen & DPI Geometry (port of types.py, displays.py, displays_win.py, dpi.py)
// ---------------------------------------------------------------------------

/// Where a captured display sits in global virtual screen space.
/// Main display starts at `(0, 0)` with Y growing downward; monitors left/above have negative origins.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DisplayGeometry {
    pub display_id: i64,
    pub x: f64,
    pub y: f64,
    pub width_pt: f64,
    pub height_pt: f64,
    #[serde(default = "default_scale")]
    pub scale: f64,
    #[serde(default = "default_true")]
    pub is_main: bool,
}

fn default_scale() -> f64 { 2.0 }
fn default_true() -> bool { true }

impl DisplayGeometry {
    pub fn validate(&self) -> Result<(), CaptureError> {
        require_finite(self.x, "display.x")?;
        require_finite(self.y, "display.y")?;
        require_positive_finite(self.width_pt, "display.width_pt")?;
        require_positive_finite(self.height_pt, "display.height_pt")?;
        require_positive_finite(self.scale, "display.scale")?;
        Ok(())
    }

    pub fn contains(&self, px: f64, py: f64) -> bool {
        px >= self.x && px < self.x + self.width_pt && py >= self.y && py < self.y + self.height_pt
    }

    pub fn physical_width_px(&self) -> f64 {
        self.width_pt * self.scale
    }

    pub fn physical_height_px(&self) -> f64 {
        self.height_pt * self.scale
    }

    /// Convert a logical point `(x_pt, y_pt)` inside this display to physical pixels relative to display origin.
    pub fn logical_to_local_physical(&self, x_pt: f64, y_pt: f64) -> Result<(f64, f64), CaptureError> {
        self.validate()?;
        require_finite(x_pt, "x_pt")?;
        require_finite(y_pt, "y_pt")?;
        Ok(((x_pt - self.x) * self.scale, (y_pt - self.y) * self.scale))
    }

    /// Convert local physical pixels `(px, py)` back to global logical coordinates.
    pub fn local_physical_to_logical(&self, px: f64, py: f64) -> Result<(f64, f64), CaptureError> {
        self.validate()?;
        require_finite(px, "px")?;
        require_finite(py, "py")?;
        Ok((self.x + px / self.scale, self.y + py / self.scale))
    }
}

/// Bounding rectangle of the union of all monitors in virtual screen coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct VirtualScreenBounds {
    pub min_x: f64,
    pub min_y: f64,
    pub max_x: f64,
    pub max_y: f64,
    pub width: f64,
    pub height: f64,
}

/// Port of `displays_win.py#_display_number`: `'\\\\.\\DISPLAY2'` -> `2`, else `fallback`.
/// UTF-8 safe: operates on char boundaries (`trim_end_matches`), never panics on multibyte chars like `"€1"`.
pub fn parse_win32_display_number(device: &str, fallback: i64) -> i64 {
    let trimmed = device.trim();
    let digits_start = trimmed.trim_end_matches(|c: char| c.is_ascii_digit()).len();
    if digits_start < trimmed.len() {
        if let Ok(n) = trimmed[digits_start..].parse::<i64>() {
            return n;
        }
    }
    fallback
}

/// Sort displays deterministically: main display first, then by `(x, y)` ascending.
pub fn sort_displays(displays: &mut [DisplayGeometry]) {
    displays.sort_by(|a, b| {
        (!a.is_main)
            .cmp(&(!b.is_main))
            .then_with(|| a.x.total_cmp(&b.x))
            .then_with(|| a.y.total_cmp(&b.y))
    });
}

/// Find the display containing `(x, y)` (port of `displays.py#display_at`).
pub fn display_at(x: f64, y: f64, displays: &[DisplayGeometry]) -> Option<DisplayGeometry> {
    if !x.is_finite() || !y.is_finite() {
        return None;
    }
    displays.iter().find(|d| d.contains(x, y)).cloned()
}

/// Pick display by 1-based index or cursor position when `index == 0` (port of `displays.py#pick_display`).
pub fn pick_display(
    index: usize,
    cursor: (f64, f64),
    displays: &[DisplayGeometry],
) -> Result<DisplayGeometry, CaptureError> {
    if displays.is_empty() {
        return Err(CaptureError::new(
            CaptureErrorCode::NoActiveDisplay,
            "no_active_display",
            "no active display: the screen is asleep or locked, wake it and retry",
        ));
    }
    let mut sorted = displays.to_vec();
    sort_displays(&mut sorted);
    if index > 0 {
        let idx = index.min(sorted.len()) - 1;
        return Ok(sorted[idx].clone());
    }
    Ok(display_at(cursor.0, cursor.1, &sorted).unwrap_or_else(|| sorted[0].clone()))
}

/// Compute union virtual screen bounding box across multi-monitor layouts (including negative origins).
pub fn virtual_screen_bounds(
    displays: &[DisplayGeometry],
) -> Result<VirtualScreenBounds, CaptureError> {
    if displays.is_empty() {
        return Err(CaptureError::new(
            CaptureErrorCode::NoActiveDisplay,
            "no_active_display",
            "cannot compute virtual screen bounds with zero displays",
        ));
    }
    let mut min_x = f64::INFINITY;
    let mut min_y = f64::INFINITY;
    let mut max_x = f64::NEG_INFINITY;
    let mut max_y = f64::NEG_INFINITY;
    for d in displays {
        d.validate()?;
        min_x = min_x.min(d.x);
        min_y = min_y.min(d.y);
        max_x = max_x.max(d.x + d.width_pt);
        max_y = max_y.max(d.y + d.height_pt);
    }
    Ok(VirtualScreenBounds {
        min_x,
        min_y,
        max_x,
        max_y,
        width: max_x - min_x,
        height: max_y - min_y,
    })
}

/// Convert DPI (e.g. 96, 144, 192 on Windows) to backing scale factor (1.0, 1.5, 2.0).
pub fn dpi_to_scale(dpi: f64) -> Result<f64, CaptureError> {
    require_positive_finite(dpi, "dpi")?;
    Ok(round_n(dpi / 96.0, 4))
}

// ---------------------------------------------------------------------------
// Physical Display Surface Registry (port of display_surfaces.py)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SurfaceClassSpec {
    pub label: String,
    pub typical_viewing_distance_m: f64,
    pub supports_direct_pointer: bool,
    pub supports_spatial_projection: bool,
    pub min_legible_font_pt: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DisplaySurfaceRow {
    pub surface_id: String,
    pub surface_class: String,
    pub label: String,
    pub room: String,
    pub host_computer_id: String,
    pub diagonal_in: f64,
    pub width_px: u32,
    pub height_px: u32,
    pub refresh_hz: u32,
    pub viewing_distance_m: f64,
    pub transport: String,
    #[serde(default = "default_true")]
    pub wake_capable: bool,
    #[serde(default)]
    pub online: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DisplaySurfaceRecord {
    pub surface_id: String,
    pub surface_class: String,
    pub label: String,
    pub room: String,
    pub host_computer_id: String,
    pub diagonal_in: f64,
    pub width_px: u32,
    pub height_px: u32,
    pub refresh_hz: u32,
    pub viewing_distance_m: f64,
    pub transport: String,
    pub wake_capable: bool,
    pub online: bool,
    pub ppi: f64,
    pub physical_width_m: f64,
    pub physical_height_m: f64,
    pub pixels_per_degree: f64,
}

impl DisplaySurfaceRow {
    pub fn validate(&self) -> Result<(), CaptureError> {
        if self.width_px == 0 || self.height_px == 0 {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidDimensions,
                "invalid_surface_resolution",
                "Display dimensions and resolution must be strictly positive",
            ));
        }
        require_positive_finite(self.diagonal_in, "diagonal_in")?;
        require_positive_finite(self.viewing_distance_m, "viewing_distance_m")?;
        Ok(())
    }

    pub fn ppi(&self) -> f64 {
        let diag_px = (self.width_px as f64).hypot(self.height_px as f64);
        round_n(diag_px / self.diagonal_in.max(0.1), 2)
    }

    pub fn physical_size_m(&self) -> (f64, f64) {
        let diag_px = (self.width_px as f64).hypot(self.height_px as f64).max(1.0);
        let w_in = self.diagonal_in * (self.width_px as f64 / diag_px);
        let h_in = self.diagonal_in * (self.height_px as f64 / diag_px);
        (round_n(w_in * 0.0254, 4), round_n(h_in * 0.0254, 4))
    }

    pub fn pixels_per_degree(&self) -> f64 {
        let (w_m, _) = self.physical_size_m();
        let horiz_fov_deg =
            (2.0 * ((w_m * 0.5) / self.viewing_distance_m.max(0.1)).atan()).to_degrees();
        round_n(self.width_px as f64 / horiz_fov_deg.max(1e-3), 2)
    }

    pub fn to_record(&self) -> DisplaySurfaceRecord {
        let (w_m, h_m) = self.physical_size_m();
        DisplaySurfaceRecord {
            surface_id: self.surface_id.clone(),
            surface_class: self.surface_class.clone(),
            label: self.label.clone(),
            room: self.room.clone(),
            host_computer_id: self.host_computer_id.clone(),
            diagonal_in: self.diagonal_in,
            width_px: self.width_px,
            height_px: self.height_px,
            refresh_hz: self.refresh_hz,
            viewing_distance_m: self.viewing_distance_m,
            transport: self.transport.clone(),
            wake_capable: self.wake_capable,
            online: self.online,
            ppi: self.ppi(),
            physical_width_m: w_m,
            physical_height_m: h_m,
            pixels_per_degree: self.pixels_per_degree(),
        }
    }
}

/// Open-DATA configuration mirroring `read-data/display-surface-rows.json` (Pattern 81).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DisplaySurfaceConfig {
    #[serde(default = "default_schema_version")]
    pub schema_version: String,
    #[serde(default = "default_true")]
    pub actor_symmetry: bool,
    pub surface_classes: BTreeMap<String, SurfaceClassSpec>,
    pub task_preferences: BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub default_house_rows: Vec<DisplaySurfaceRow>,
}

fn default_schema_version() -> String { "1.0.0".into() }

impl Default for DisplaySurfaceConfig {
    fn default() -> Self {
        let mut surface_classes = BTreeMap::new();
        surface_classes.insert(
            "projector".into(),
            SurfaceClassSpec {
                label: "Room Projector".into(),
                typical_viewing_distance_m: 3.0,
                supports_direct_pointer: false,
                supports_spatial_projection: true,
                min_legible_font_pt: 22,
            },
        );
        surface_classes.insert(
            "desktop_monitor".into(),
            SurfaceClassSpec {
                label: "Desktop Monitor".into(),
                typical_viewing_distance_m: 0.65,
                supports_direct_pointer: true,
                supports_spatial_projection: false,
                min_legible_font_pt: 11,
            },
        );
        surface_classes.insert(
            "television".into(),
            SurfaceClassSpec {
                label: "Living Room TV".into(),
                typical_viewing_distance_m: 2.6,
                supports_direct_pointer: false,
                supports_spatial_projection: false,
                min_legible_font_pt: 20,
            },
        );
        surface_classes.insert(
            "laptop_builtin".into(),
            SurfaceClassSpec {
                label: "Built-in Laptop Display".into(),
                typical_viewing_distance_m: 0.55,
                supports_direct_pointer: true,
                supports_spatial_projection: false,
                min_legible_font_pt: 11,
            },
        );
        surface_classes.insert(
            "tablet".into(),
            SurfaceClassSpec {
                label: "Tablet Display".into(),
                typical_viewing_distance_m: 0.45,
                supports_direct_pointer: true,
                supports_spatial_projection: false,
                min_legible_font_pt: 12,
            },
        );
        surface_classes.insert(
            "phone".into(),
            SurfaceClassSpec {
                label: "Phone Display".into(),
                typical_viewing_distance_m: 0.35,
                supports_direct_pointer: true,
                supports_spatial_projection: false,
                min_legible_font_pt: 13,
            },
        );

        let mut task_preferences = BTreeMap::new();
        task_preferences.insert(
            "coding_and_editing".into(),
            vec!["desktop_monitor".into(), "laptop_builtin".into(), "tablet".into()],
        );
        task_preferences.insert(
            "room_projection".into(),
            vec!["projector".into(), "television".into(), "desktop_monitor".into()],
        );
        task_preferences.insert(
            "group_viewing".into(),
            vec!["television".into(), "projector".into(), "desktop_monitor".into()],
        );
        task_preferences.insert(
            "mobile_glance".into(),
            vec!["phone".into(), "tablet".into(), "laptop_builtin".into()],
        );

        let default_house_rows = vec![
            DisplaySurfaceRow {
                surface_id: "screen:house:projector-main".into(),
                surface_class: "projector".into(),
                label: "Main Room Projector".into(),
                room: "main_room".into(),
                host_computer_id: "computer:primary-desk".into(),
                diagonal_in: 100.0,
                width_px: 3840,
                height_px: 2160,
                refresh_hz: 60,
                viewing_distance_m: 3.2,
                transport: "hdmi_or_airplay".into(),
                wake_capable: true,
                online: false,
            },
            DisplaySurfaceRow {
                surface_id: "screen:house:monitor-32".into(),
                surface_class: "desktop_monitor".into(),
                label: "32-inch Desk Monitor".into(),
                room: "office".into(),
                host_computer_id: "computer:primary-desk".into(),
                diagonal_in: 32.0,
                width_px: 3840,
                height_px: 2160,
                refresh_hz: 60,
                viewing_distance_m: 0.65,
                transport: "displayport_usbc".into(),
                wake_capable: true,
                online: true,
            },
            DisplaySurfaceRow {
                surface_id: "screen:house:tv-living".into(),
                surface_class: "television".into(),
                label: "Living Room TV".into(),
                room: "living_room".into(),
                host_computer_id: "computer:media-bridge".into(),
                diagonal_in: 65.0,
                width_px: 3840,
                height_px: 2160,
                refresh_hz: 60,
                viewing_distance_m: 2.8,
                transport: "lan_cast_or_hdmi".into(),
                wake_capable: true,
                online: false,
            },
        ];

        Self {
            schema_version: default_schema_version(),
            actor_symmetry: true,
            surface_classes,
            task_preferences,
            default_house_rows,
        }
    }
}

impl DisplaySurfaceConfig {
    pub fn load_from_path(path: &Path) -> Result<Self, CaptureError> {
        let raw = fs::read_to_string(path).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::IoError,
                "surface_config_read_failed",
                format!("failed to read {}: {e}", path.display()),
            )
        })?;
        serde_json::from_str(&raw).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::SerializationError,
                "surface_config_parse_failed",
                format!("invalid display surface config JSON: {e}"),
            )
        })
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SurfaceSelectionResult {
    pub selected: Option<DisplaySurfaceRecord>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub class_capabilities: Option<SurfaceClassSpec>,
    pub needs_wake: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub task_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// In-memory & JSON-persisted registry of physical display surface rows with deterministic routing.
pub struct DisplaySurfaceRegistry {
    pub config: DisplaySurfaceConfig,
    state_path: Option<PathBuf>,
    pub surfaces: BTreeMap<String, DisplaySurfaceRow>,
}

impl DisplaySurfaceRegistry {
    pub fn new(
        config: DisplaySurfaceConfig,
        state_path: Option<PathBuf>,
        load_defaults: bool,
    ) -> Result<Self, CaptureError> {
        let mut reg = Self {
            config,
            state_path,
            surfaces: BTreeMap::new(),
        };
        if load_defaults {
            let defaults = reg.config.default_house_rows.clone();
            for row in defaults {
                reg.upsert(row, false)?;
            }
        }
        if let Some(ref p) = reg.state_path.clone() {
            if p.is_file() {
                let raw = fs::read_to_string(p).map_err(|e| {
                    CaptureError::new(
                        CaptureErrorCode::IoError,
                        "surface_state_read_failed",
                        format!("failed reading surface state {}: {e}", p.display()),
                    )
                })?;
                let rows: Vec<DisplaySurfaceRow> = serde_json::from_str(&raw).map_err(|e| {
                    CaptureError::new(
                        CaptureErrorCode::SerializationError,
                        "surface_state_parse_failed",
                        format!("invalid surface state JSON: {e}"),
                    )
                })?;
                for row in rows {
                    reg.upsert(row, false)?;
                }
            }
        }
        Ok(reg)
    }

    fn persist(&self) -> Result<(), CaptureError> {
        let Some(ref p) = self.state_path else {
            return Ok(());
        };
        if let Some(parent) = p.parent().filter(|d| !d.as_os_str().is_empty()) {
            fs::create_dir_all(parent).map_err(|e| {
                CaptureError::new(
                    CaptureErrorCode::IoError,
                    "surface_state_dir_failed",
                    e.to_string(),
                )
            })?;
        }
        let records: Vec<DisplaySurfaceRecord> =
            self.surfaces.values().map(|s| s.to_record()).collect();
        let data = serde_json::to_string_pretty(&records).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::SerializationError,
                "surface_state_serialize_failed",
                e.to_string(),
            )
        })?;
        let tmp = p.with_extension("json.tmp");
        fs::write(&tmp, data).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::IoError,
                "surface_state_write_failed",
                e.to_string(),
            )
        })?;
        fs::rename(&tmp, p).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::IoError,
                "surface_state_rename_failed",
                e.to_string(),
            )
        })?;
        Ok(())
    }

    pub fn upsert(
        &mut self,
        row: DisplaySurfaceRow,
        persist: bool,
    ) -> Result<DisplaySurfaceRow, CaptureError> {
        if !self.config.surface_classes.contains_key(&row.surface_class) {
            let expected: Vec<&String> = self.config.surface_classes.keys().collect();
            return Err(CaptureError::new(
                CaptureErrorCode::UnsupportedSurfaceClass,
                "unsupported_surface_class",
                format!(
                    "Unsupported surface_class '{}'; expected one of {expected:?}",
                    row.surface_class
                ),
            ));
        }
        row.validate()?;
        self.surfaces.insert(row.surface_id.clone(), row.clone());
        if persist {
            self.persist()?;
        }
        Ok(row)
    }

    pub fn set_online(
        &mut self,
        surface_id: &str,
        online: bool,
    ) -> Result<DisplaySurfaceRow, CaptureError> {
        let mut updated = self
            .surfaces
            .get(surface_id)
            .cloned()
            .ok_or_else(|| {
                CaptureError::new(
                    CaptureErrorCode::UnknownSurface,
                    "unknown_surface",
                    format!("Unknown surface_id '{surface_id}'"),
                )
            })?;
        updated.online = online;
        self.upsert(updated, true)
    }

    pub fn list_by_room(&self, room: Option<&str>) -> Vec<DisplaySurfaceRow> {
        self.surfaces
            .values()
            .filter(|s| room.map_or(true, |r| s.room == r))
            .cloned()
            .collect()
    }

    pub fn select_best_surface_for_task(
        &self,
        task_kind: &str,
        room: Option<&str>,
        require_online: bool,
        allow_wake: bool,
    ) -> Result<SurfaceSelectionResult, CaptureError> {
        let prefs = self
            .config
            .task_preferences
            .get(task_kind)
            .filter(|v| !v.is_empty())
            .ok_or_else(|| {
                CaptureError::new(
                    CaptureErrorCode::UnknownTaskKind,
                    "unknown_task_kind",
                    format!("Unknown task_kind '{task_kind}'"),
                )
            })?;

        let rank_map: BTreeMap<&str, usize> = prefs
            .iter()
            .enumerate()
            .map(|(idx, cls)| (cls.as_str(), idx))
            .collect();

        let mut candidates: Vec<(usize, u8, i128, String, &DisplaySurfaceRow)> = Vec::new();
        for s in self.surfaces.values() {
            if let Some(r) = room {
                if s.room != r {
                    continue;
                }
            }
            if require_online && !s.online && !(allow_wake && s.wake_capable) {
                continue;
            }
            let Some(&cls_rank) = rank_map.get(s.surface_class.as_str()) else {
                continue;
            };
            let online_rank = if s.online { 0u8 } else { 1u8 };
            let res_rank = -((s.width_px as i128) * (s.height_px as i128));
            candidates.push((cls_rank, online_rank, res_rank, s.surface_id.clone(), s));
        }

        if candidates.is_empty() {
            return Ok(SurfaceSelectionResult {
                selected: None,
                class_capabilities: None,
                needs_wake: false,
                task_kind: None,
                reason: Some("no_matching_surface".into()),
            });
        }

        candidates.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then_with(|| a.1.cmp(&b.1))
                .then_with(|| a.2.cmp(&b.2))
                .then_with(|| a.3.cmp(&b.3))
        });

        let best = candidates[0].4;
        let cls_meta = self.config.surface_classes.get(&best.surface_class).cloned();
        Ok(SurfaceSelectionResult {
            selected: Some(best.to_record()),
            class_capabilities: cls_meta,
            needs_wake: !best.online,
            task_kind: Some(task_kind.to_string()),
            reason: None,
        })
    }
}
