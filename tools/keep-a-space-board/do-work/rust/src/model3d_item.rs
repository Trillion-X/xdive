//! 3D model screen-layer item kind (`model-3d`) validator, header inspector, LOD budget checker,
//! 3D bounding-box / transform math, and perspective layer rectangle projector
//! (port + upgrade of `model3d_item.py`).
//!
//! Architecture patterns enforced:
//! - Pattern 1: Structured Error Taxonomy (`SpaceBoardError`)
//! - Pattern 5: Validated `Model3DPolicy`
//! - Pattern 12: Ingress finite/positive dimension, scale, viewport, and binary magic/length checks
//! - Pattern 81: Open `BTreeMap<String, FormatSpec>` (`.glb`, `.gltf`, `.usdz`, `.vrm`, `.obj` + runtime additions)
//!   and open `BTreeMap<String, LodBudget>` — ZERO closed format or LOD enums!

use crate::board_store::ItemKindRegistry;
use crate::errors::{require_finite, require_positive, SpaceBoardError, SpaceBoardErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

#[inline]
fn round_n(val: f64, decimals: i32) -> f64 {
    let f = 10_f64.powi(decimals);
    (val * f).round_ties_even() / f
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FormatSpec {
    pub mime: String,
    pub magic_hex: Option<String>,
    pub stage_renderer: String,
    #[serde(default)]
    pub validation_mode: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LodBudget {
    pub max_triangles: u64,
    pub max_file_bytes: u64,
    pub max_texture_px: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CameraSpec {
    pub fov_deg: f64,
    pub distance_m: f64,
    pub near_m: f64,
    pub far_m: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Transform3D {
    pub position: [f64; 3],
    pub rotation_deg: [f64; 3],
    pub scale: [f64; 3],
}

impl Default for Transform3D {
    fn default() -> Self {
        Self {
            position: [0.0, 0.0, 0.0],
            rotation_deg: [0.0, 0.0, 0.0],
            scale: [1.0, 1.0, 1.0],
        }
    }
}

impl Transform3D {
    pub fn validate(&self) -> Result<(), SpaceBoardError> {
        for (i, &v) in self.position.iter().enumerate() {
            require_finite(v, &format!("position[{i}]"))?;
        }
        for (i, &v) in self.rotation_deg.iter().enumerate() {
            require_finite(v, &format!("rotation_deg[{i}]"))?;
        }
        for (i, &v) in self.scale.iter().enumerate() {
            require_positive(v, &format!("scale[{i}]"))?;
        }
        Ok(())
    }

    /// Transform a local-space AABB `([min_x, min_y, min_z], [max_x, max_y, max_z])`
    /// by scale -> XYZ Euler rotation -> translation, returning world-space AABB.
    pub fn transform_aabb(
        &self,
        local_min: [f64; 3],
        local_max: [f64; 3],
    ) -> Result<([f64; 3], [f64; 3]), SpaceBoardError> {
        self.validate()?;
        for i in 0..3 {
            require_finite(local_min[i], "local_min")?;
            require_finite(local_max[i], "local_max")?;
        }
        let (rx, ry, rz) = (
            self.rotation_deg[0].to_radians(),
            self.rotation_deg[1].to_radians(),
            self.rotation_deg[2].to_radians(),
        );
        let (sx_r, cx_r) = rx.sin_cos();
        let (sy_r, cy_r) = ry.sin_cos();
        let (sz_r, cz_r) = rz.sin_cos();

        let xs = [local_min[0], local_max[0]];
        let ys = [local_min[1], local_max[1]];
        let zs = [local_min[2], local_max[2]];

        let mut out_min = [f64::INFINITY; 3];
        let mut out_max = [f64::NEG_INFINITY; 3];

        for &lx in &xs {
            for &ly in &ys {
                for &lz in &zs {
                    // Scale
                    let px = lx * self.scale[0];
                    let py = ly * self.scale[1];
                    let pz = lz * self.scale[2];
                    // Rotate X
                    let y1 = py * cx_r - pz * sx_r;
                    let z1 = py * sx_r + pz * cx_r;
                    let x1 = px;
                    // Rotate Y
                    let x2 = x1 * cy_r + z1 * sy_r;
                    let z2 = -x1 * sy_r + z1 * cy_r;
                    let y2 = y1;
                    // Rotate Z
                    let x3 = x2 * cz_r - y2 * sz_r;
                    let y3 = x2 * sz_r + y2 * cz_r;
                    let z3 = z2;
                    // Translate
                    let wx = x3 + self.position[0];
                    let wy = y3 + self.position[1];
                    let wz = z3 + self.position[2];
                    let pt = [wx, wy, wz];
                    for i in 0..3 {
                        out_min[i] = out_min[i].min(pt[i]);
                        out_max[i] = out_max[i].max(pt[i]);
                    }
                }
            }
        }
        Ok((
            [round_n(out_min[0], 4), round_n(out_min[1], 4), round_n(out_min[2], 4)],
            [round_n(out_max[0], 4), round_n(out_max[1], 4), round_n(out_max[2], 4)],
        ))
    }
}

/// Open-DATA policy mirroring `read-data/model3d-item-policy.json` (+ `.obj` open-DATA support).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Model3DPolicy {
    #[serde(default = "default_schema_version")]
    pub schema_version: String,
    #[serde(default = "default_item_kind")]
    pub item_kind: String,
    #[serde(default = "default_true")]
    pub actor_symmetry: bool,
    pub supported_formats: BTreeMap<String, FormatSpec>,
    pub lod_budgets: BTreeMap<String, LodBudget>,
    pub default_camera: CameraSpec,
    pub default_transform: Transform3D,
}

fn default_schema_version() -> String { "1.0.0".into() }
fn default_item_kind() -> String { "model-3d".into() }
fn default_true() -> bool { true }

impl Default for Model3DPolicy {
    fn default() -> Self {
        let mut supported_formats = BTreeMap::new();
        supported_formats.insert(
            ".glb".into(),
            FormatSpec {
                mime: "model/gltf-binary".into(),
                magic_hex: Some("676c5446".into()),
                stage_renderer: "gltf-stage".into(),
                validation_mode: Some("glb_v2".into()),
            },
        );
        supported_formats.insert(
            ".gltf".into(),
            FormatSpec {
                mime: "model/gltf+json".into(),
                magic_hex: None,
                stage_renderer: "gltf-stage".into(),
                validation_mode: Some("gltf_json".into()),
            },
        );
        supported_formats.insert(
            ".usdz".into(),
            FormatSpec {
                mime: "model/vnd.usdz+zip".into(),
                magic_hex: Some("504b0304".into()),
                stage_renderer: "quicklook-stage".into(),
                validation_mode: Some("zip_magic".into()),
            },
        );
        supported_formats.insert(
            ".vrm".into(),
            FormatSpec {
                mime: "model/gltf-binary".into(),
                magic_hex: Some("676c5446".into()),
                stage_renderer: "show-an-ai-as-a-living-face/vrm-stage".into(),
                validation_mode: Some("glb_v2".into()),
            },
        );
        supported_formats.insert(
            ".obj".into(),
            FormatSpec {
                mime: "model/obj".into(),
                magic_hex: None,
                stage_renderer: "obj-stage".into(),
                validation_mode: Some("wavefront_obj".into()),
            },
        );

        let mut lod_budgets = BTreeMap::new();
        lod_budgets.insert(
            "overlay_card".into(),
            LodBudget {
                max_triangles: 50_000,
                max_file_bytes: 15_728_640,
                max_texture_px: 2048,
            },
        );
        lod_budgets.insert(
            "room_spatial".into(),
            LodBudget {
                max_triangles: 150_000,
                max_file_bytes: 52_428_800,
                max_texture_px: 4096,
            },
        );
        lod_budgets.insert(
            "thumbnail_glance".into(),
            LodBudget {
                max_triangles: 15_000,
                max_file_bytes: 5_242_880,
                max_texture_px: 1024,
            },
        );

        Self {
            schema_version: default_schema_version(),
            item_kind: default_item_kind(),
            actor_symmetry: true,
            supported_formats,
            lod_budgets,
            default_camera: CameraSpec {
                fov_deg: 38.0,
                distance_m: 2.4,
                near_m: 0.05,
                far_m: 100.0,
            },
            default_transform: Transform3D::default(),
        }
    }
}

impl Model3DPolicy {
    pub fn validate(&self) -> Result<(), SpaceBoardError> {
        require_positive(self.default_camera.fov_deg, "camera.fov_deg")?;
        if self.default_camera.fov_deg >= 180.0 {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "invalid_fov",
                "camera.fov_deg must be in (0, 180)",
            ));
        }
        require_positive(self.default_camera.distance_m, "camera.distance_m")?;
        require_positive(self.default_camera.near_m, "camera.near_m")?;
        require_positive(self.default_camera.far_m, "camera.far_m")?;
        self.default_transform.validate()?;
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ModelHeaderInfo {
    pub extension: String,
    pub mime: String,
    pub stage_renderer: String,
    pub byte_size: u64,
    pub gltf_version: Option<u32>,
    pub sha256: String,
}

/// Inspect in-memory 3D model bytes against open-DATA format descriptors.
pub fn inspect_model_bytes(
    extension: &str,
    raw: &[u8],
    policy: &Model3DPolicy,
) -> Result<ModelHeaderInfo, SpaceBoardError> {
    policy.validate()?;
    let ext = if extension.starts_with('.') {
        extension.to_ascii_lowercase()
    } else {
        format!(".{}", extension.to_ascii_lowercase())
    };
    let fmt = policy.supported_formats.get(&ext).ok_or_else(|| {
        SpaceBoardError::new(
            SpaceBoardErrorCode::UnsupportedExtension,
            "unsupported_extension",
            format!("Unsupported 3D model extension '{ext}'"),
        )
    })?;

    let mut gltf_version: Option<u32> = None;
    let mode = fmt.validation_mode.as_deref();

    if let Some(ref expected_hex) = fmt.magic_hex {
        let magic_bytes = hex::decode(expected_hex).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidConfig,
                "invalid_magic_hex",
                format!("policy magic_hex invalid: {e}"),
            )
        })?;
        if !raw.starts_with(&magic_bytes) {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidMagicHeader,
                "invalid_magic_header",
                format!("Asset does not start with expected {ext} magic bytes {expected_hex}"),
            ));
        }
        if ext == ".glb" || ext == ".vrm" || mode == Some("glb_v2") {
            if raw.len() < 12 {
                return Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::TruncatedGlbHeader,
                    "truncated_glb_header",
                    "GLB/VRM header shorter than 12 bytes",
                ));
            }
            let version = u32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]]);
            let declared_len = u32::from_le_bytes([raw[8], raw[9], raw[10], raw[11]]) as usize;
            gltf_version = Some(version);
            if version != 2 {
                return Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::UnsupportedGltfVersion,
                    "unsupported_gltf_version",
                    format!("Expected glTF v2, got v{version}"),
                ));
            }
            if declared_len != raw.len() {
                return Err(SpaceBoardError::new(
                    SpaceBoardErrorCode::GlbLengthMismatch,
                    "glb_length_mismatch",
                    format!(
                        "GLB declared length {declared_len} != actual file bytes {}",
                        raw.len()
                    ),
                ));
            }
        }
    } else if ext == ".obj" || mode == Some("wavefront_obj") {
        let text = std::str::from_utf8(raw).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidObjData,
                "invalid_obj_data",
                format!("OBJ file is not valid UTF-8: {e}"),
            )
        })?;
        let has_vertex = text.lines().any(|line| {
            let trimmed = line.trim_start();
            trimmed.starts_with("v ") || trimmed.starts_with("v\t")
        });
        if !has_vertex {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidObjData,
                "invalid_obj_data",
                "OBJ text must declare at least one vertex ('v x y z')",
            ));
        }
    } else {
        let text = std::str::from_utf8(raw).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidGltfJson,
                "invalid_gltf_json",
                format!("Invalid glTF UTF-8: {e}"),
            )
        })?;
        let doc: Value = serde_json::from_str(text).map_err(|e| {
            SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidGltfJson,
                "invalid_gltf_json",
                format!("Invalid glTF JSON: {e}"),
            )
        })?;
        if !doc.is_object() || doc.get("asset").is_none() {
            return Err(SpaceBoardError::new(
                SpaceBoardErrorCode::InvalidGltfSchema,
                "invalid_gltf_schema",
                "glTF JSON must contain an 'asset' object",
            ));
        }
        gltf_version = Some(2);
    }

    Ok(ModelHeaderInfo {
        extension: ext,
        mime: fmt.mime.clone(),
        stage_renderer: fmt.stage_renderer.clone(),
        byte_size: raw.len() as u64,
        gltf_version,
        sha256: hex::encode(Sha256::digest(raw)),
    })
}

/// Inspect a 3D model file on disk (port of `model3d_item.py#inspect_model_header`).
pub fn inspect_model_header(
    file_path: &Path,
    policy: &Model3DPolicy,
) -> Result<ModelHeaderInfo, SpaceBoardError> {
    let ext = file_path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| format!(".{}", s.to_ascii_lowercase()))
        .unwrap_or_default();
    if !policy.supported_formats.contains_key(&ext) {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::UnsupportedExtension,
            "unsupported_extension",
            format!("Unsupported 3D model extension '{ext}'"),
        ));
    }
    if !file_path.is_file() {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::MissingAsset,
            "missing_asset",
            format!("3D model file not found: {}", file_path.display()),
        ));
    }
    let raw = fs::read(file_path).map_err(|e| {
        SpaceBoardError::new(
            SpaceBoardErrorCode::IoError,
            "model_read_failed",
            format!("failed reading {}: {e}", file_path.display()),
        )
    })?;
    inspect_model_bytes(&ext, &raw, policy)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LodValidationResult {
    pub passed: bool,
    pub tier: String,
    pub triangles: u64,
    pub byte_size: u64,
    pub max_texture_px: u32,
}

/// Validate triangle count, byte size, and texture resolution against open-DATA LOD budgets.
pub fn validate_lod_budget(
    tier: &str,
    triangles: u64,
    byte_size: u64,
    max_texture_px: u32,
    policy: &Model3DPolicy,
) -> Result<LodValidationResult, SpaceBoardError> {
    let b = policy.lod_budgets.get(tier).ok_or_else(|| {
        SpaceBoardError::new(
            SpaceBoardErrorCode::UnknownLodTier,
            "unknown_lod_tier",
            format!("Unknown LOD tier '{tier}'"),
        )
    })?;
    if triangles > b.max_triangles {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::TriangleBudgetExceeded,
            "triangle_budget_exceeded",
            format!("triangles {triangles} > {} ({tier})", b.max_triangles),
        ));
    }
    if byte_size > b.max_file_bytes {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::ByteBudgetExceeded,
            "byte_budget_exceeded",
            format!("bytes {byte_size} > {} ({tier})", b.max_file_bytes),
        ));
    }
    if max_texture_px > b.max_texture_px {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::TextureBudgetExceeded,
            "texture_budget_exceeded",
            format!("texture {max_texture_px}px > {}px ({tier})", b.max_texture_px),
        ));
    }
    Ok(LodValidationResult {
        passed: true,
        tier: tier.to_string(),
        triangles,
        byte_size,
        max_texture_px,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct LayerRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// Project a 3D bounding box into a clamped screen-layer pixel rectangle using open-DATA camera defaults.
pub fn project_to_layer_rect(
    bounds_extents_m: [f64; 3],
    scale: [f64; 3],
    viewport_px: [u32; 2],
    anchor_norm: [f64; 2],
    policy: &Model3DPolicy,
) -> Result<LayerRect, SpaceBoardError> {
    policy.validate()?;
    for (i, &v) in bounds_extents_m.iter().enumerate() {
        require_positive(v, &format!("bounds_extents_m[{i}]"))?;
    }
    for (i, &v) in scale.iter().enumerate() {
        require_positive(v, &format!("scale[{i}]"))?;
    }
    require_finite(anchor_norm[0], "anchor_norm[0]")?;
    require_finite(anchor_norm[1], "anchor_norm[1]")?;
    if viewport_px[0] == 0 || viewport_px[1] == 0 {
        return Err(SpaceBoardError::new(
            SpaceBoardErrorCode::InvalidDimensions,
            "invalid_viewport",
            "viewport_px dimensions must be > 0",
        ));
    }

    let cam = &policy.default_camera;
    let fov_rad = cam.fov_deg.to_radians();
    let dist = cam.near_m.max(cam.distance_m);
    let visible_h_m = 2.0 * dist * (fov_rad * 0.5).tan();
    let vw = viewport_px[0] as f64;
    let vh = viewport_px[1] as f64;
    let px_per_m = vh / visible_h_m.max(1e-6);

    let w_px = (bounds_extents_m[0] * scale[0] * px_per_m)
        .max(48.0)
        .min(vw);
    let h_px = (bounds_extents_m[1] * scale[1] * px_per_m)
        .max(48.0)
        .min(vh);
    let x_px = (anchor_norm[0] * vw - w_px * 0.5).clamp(0.0, (vw - w_px).max(0.0));
    let y_px = (anchor_norm[1] * vh - h_px * 0.5).clamp(0.0, (vh - h_px).max(0.0));
    Ok(LayerRect {
        x: round_n(x_px, 2),
        y: round_n(y_px, 2),
        width: round_n(w_px, 2),
        height: round_n(h_px, 2),
    })
}

/// Build a validated canonical `model-3d` screen-layer item descriptor ready for layer placement.
#[allow(clippy::too_many_arguments)]
pub fn build_model3d_screen_layer_item(
    item_id: &str,
    title: &str,
    file_path: &Path,
    made_by: &str,
    triangles: u64,
    max_texture_px: u32,
    lod_tier: &str,
    bounds_extents_m: [f64; 3],
    anchor_norm: [f64; 2],
    viewport_px: [u32; 2],
    policy: &Model3DPolicy,
    item_kinds: &ItemKindRegistry,
) -> Result<Value, SpaceBoardError> {
    let kind_row = item_kinds.get_exact(&policy.item_kind).ok_or_else(|| {
        SpaceBoardError::new(
            SpaceBoardErrorCode::MissingItemKind,
            "missing_item_kind",
            format!("Canonical '{}' item kind not found in item-kinds.json", policy.item_kind),
        )
    })?;
    let header = inspect_model_header(file_path, policy)?;
    let lod = validate_lod_budget(lod_tier, triangles, header.byte_size, max_texture_px, policy)?;
    let rect = project_to_layer_rect(
        bounds_extents_m,
        [1.0, 1.0, 1.0],
        viewport_px,
        anchor_norm,
        policy,
    )?;

    Ok(json!({
        "id": item_id,
        "kind": kind_row["kind"],
        "ledger_id": kind_row.get("ledger_id").cloned().unwrap_or(Value::Null),
        "renderer_owner": kind_row["renderer_owner"],
        "a2ui_component": kind_row.get("a2ui_component").cloned().unwrap_or(Value::Null),
        "stage_renderer": header.stage_renderer,
        "title": title,
        "made_by": made_by,
        "asset": {
            "path": file_path.display().to_string(),
            "extension": header.extension,
            "mime": header.mime,
            "byte_size": header.byte_size,
            "sha256": header.sha256,
            "gltf_version": header.gltf_version,
        },
        "lod": lod,
        "transform": policy.default_transform,
        "layer_rect": rect,
    }))
}
