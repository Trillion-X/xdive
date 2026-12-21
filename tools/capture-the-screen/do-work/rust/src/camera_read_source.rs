//! Physical whiteboard, room photo, and desk document camera read source
//! (port of `camera_read_source.py`).
//!
//! Architecture patterns enforced:
//! - Pattern 1: Structured Error Taxonomy (`CaptureError`)
//! - Pattern 5: Validated `CameraReadPolicy` config with bounds
//! - Pattern 12: Data Integrity Guards (quad finiteness/bounds/area/convexity, frame dimension & byte checks)
//! - Pattern 81: Open `BTreeMap<String, CameraSourceKindConfig>` — zero closed source-kind enum

use crate::errors::{require_finite, CaptureError, CaptureErrorCode};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, VecDeque};
use std::fs;
use std::path::Path;

#[inline]
fn round_n(val: f64, decimals: i32) -> f64 {
    let f = 10_f64.powi(decimals);
    (val * f).round_ties_even() / f
}

/// Open-DATA configuration for one camera read source kind (Pattern 81).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CameraSourceKindConfig {
    pub label: String,
    pub change_delta_threshold: f64,
    pub ink_contrast_delta: u8,
    pub min_region_pixels: usize,
    pub merge_padding_px: usize,
    #[serde(default)]
    pub require_quad_bounds: bool,
}

/// Open-DATA policy mirroring `read-data/camera-read-sources.json` (Pattern 5 & Pattern 81).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CameraReadPolicy {
    #[serde(default = "default_schema_version")]
    pub schema_version: String,
    #[serde(default = "default_true")]
    pub zero_gpu_required: bool,
    #[serde(default = "default_true")]
    pub actor_symmetry: bool,
    pub source_kinds: BTreeMap<String, CameraSourceKindConfig>,
    #[serde(default = "default_max_dim")]
    pub max_frame_dimension_px: usize,
    #[serde(default = "default_hash_bins")]
    pub change_hash_bins: usize,
}

fn default_schema_version() -> String { "1.0.0".into() }
fn default_true() -> bool { true }
fn default_max_dim() -> usize { 4096 }
fn default_hash_bins() -> usize { 16 }

impl Default for CameraReadPolicy {
    fn default() -> Self {
        let mut source_kinds = BTreeMap::new();
        source_kinds.insert(
            "whiteboard_frame".into(),
            CameraSourceKindConfig {
                label: "Physical Whiteboard".into(),
                change_delta_threshold: 0.025,
                ink_contrast_delta: 38,
                min_region_pixels: 6,
                merge_padding_px: 2,
                require_quad_bounds: true,
            },
        );
        source_kinds.insert(
            "room_photo".into(),
            CameraSourceKindConfig {
                label: "Room Photo".into(),
                change_delta_threshold: 0.04,
                ink_contrast_delta: 45,
                min_region_pixels: 12,
                merge_padding_px: 4,
                require_quad_bounds: false,
            },
        );
        source_kinds.insert(
            "desk_document".into(),
            CameraSourceKindConfig {
                label: "Desk Document".into(),
                change_delta_threshold: 0.02,
                ink_contrast_delta: 32,
                min_region_pixels: 4,
                merge_padding_px: 2,
                require_quad_bounds: true,
            },
        );
        Self {
            schema_version: default_schema_version(),
            zero_gpu_required: true,
            actor_symmetry: true,
            source_kinds,
            max_frame_dimension_px: default_max_dim(),
            change_hash_bins: default_hash_bins(),
        }
    }
}

impl CameraReadPolicy {
    pub fn load_from_path(path: &Path) -> Result<Self, CaptureError> {
        let raw = fs::read_to_string(path).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::IoError,
                "policy_read_failed",
                format!("failed to read camera policy {}: {e}", path.display()),
            )
        })?;
        let policy: Self = serde_json::from_str(&raw).map_err(|e| {
            CaptureError::new(
                CaptureErrorCode::SerializationError,
                "policy_parse_failed",
                format!("invalid camera policy JSON: {e}"),
            )
        })?;
        policy.validate()?;
        Ok(policy)
    }

    pub fn validate(&self) -> Result<(), CaptureError> {
        if self.max_frame_dimension_px == 0 || self.max_frame_dimension_px > 16_384 {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_max_frame_dimension",
                format!(
                    "max_frame_dimension_px={} must be in [1..=16384]",
                    self.max_frame_dimension_px
                ),
            ));
        }
        if self.change_hash_bins == 0 || self.change_hash_bins > 1024 {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidConfig,
                "invalid_change_hash_bins",
                format!("change_hash_bins={} must be in [1..=1024]", self.change_hash_bins),
            ));
        }
        for (kind, cfg) in &self.source_kinds {
            require_finite(cfg.change_delta_threshold, "change_delta_threshold")?;
            if cfg.change_delta_threshold < 0.0 || cfg.change_delta_threshold > 1.0 {
                return Err(CaptureError::new(
                    CaptureErrorCode::InvalidConfig,
                    "invalid_change_delta_threshold",
                    format!(
                        "source_kind={kind} change_delta_threshold={} outside [0, 1]",
                        cfg.change_delta_threshold
                    ),
                ));
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct QuadValidation {
    pub valid: bool,
    pub area_norm: f64,
    pub bbox_norm: [f64; 4],
}

/// Verify 4 ordered normalized `[0, 1]` corners form a positive-area convex quadrilateral.
pub fn validate_perspective_quad(quad: &[[f64; 2]]) -> Result<QuadValidation, CaptureError> {
    if quad.len() != 4 {
        return Err(CaptureError::new(
            CaptureErrorCode::InvalidQuadCornerCount,
            "invalid_quad_corner_count",
            format!("Perspective quad must have exactly 4 corners; got {}", quad.len()),
        ));
    }
    for (i, &[x, y]) in quad.iter().enumerate() {
        require_finite(x, &format!("quad[{i}].x"))?;
        require_finite(y, &format!("quad[{i}].y"))?;
        if !(0.0..=1.0).contains(&x) || !(0.0..=1.0).contains(&y) {
            return Err(CaptureError::new(
                CaptureErrorCode::QuadOutOfBounds,
                "quad_out_of_bounds",
                format!("Quad corner ({x}, {y}) outside normalized [0, 1] bounds"),
            ));
        }
    }

    let mut area2 = 0.0_f64;
    let mut pos_sign = false;
    let mut neg_sign = false;
    for i in 0..4 {
        let [x1, y1] = quad[i];
        let [x2, y2] = quad[(i + 1) % 4];
        let [x3, y3] = quad[(i + 2) % 4];
        area2 += x1 * y2 - x2 * y1;
        let cross = (x2 - x1) * (y3 - y2) - (y2 - y1) * (x3 - x2);
        if cross.abs() > 1e-9 {
            if cross > 0.0 {
                pos_sign = true;
            } else {
                neg_sign = true;
            }
        }
    }

    let area = area2.abs() * 0.5;
    if pos_sign && neg_sign {
        return Err(CaptureError::new(
            CaptureErrorCode::QuadNonConvex,
            "quad_non_convex",
            "Perspective quad is non-convex or self-intersecting",
        ));
    }
    if area < 1e-4 {
        return Err(CaptureError::new(
            CaptureErrorCode::QuadZeroArea,
            "quad_zero_area",
            "Perspective quad has near-zero area",
        ));
    }

    let min_x = quad.iter().map(|p| p[0]).fold(f64::INFINITY, f64::min);
    let min_y = quad.iter().map(|p| p[1]).fold(f64::INFINITY, f64::min);
    let max_x = quad.iter().map(|p| p[0]).fold(f64::NEG_INFINITY, f64::max);
    let max_y = quad.iter().map(|p| p[1]).fold(f64::NEG_INFINITY, f64::max);

    Ok(QuadValidation {
        valid: true,
        area_norm: round_n(area, 6),
        bbox_norm: [
            round_n(min_x, 4),
            round_n(min_y, 4),
            round_n(max_x, 4),
            round_n(max_y, 4),
        ],
    })
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct InkRegion {
    pub region_id: String,
    pub role: String,
    pub x: usize,
    pub y: usize,
    pub width: usize,
    pub height: usize,
    pub norm_bbox: [f64; 4],
    pub ink_pixels: usize,
}

/// Connected-component bounding boxes of dark-on-light strokes over 8-bit grayscale.
pub fn extract_ink_regions(
    pixels: &[u8],
    width: usize,
    height: usize,
    contrast_delta: u8,
    min_pixels: usize,
    merge_pad: usize,
) -> Vec<InkRegion> {
    let total = width.saturating_mul(height);
    if total == 0 || pixels.len() < total {
        return Vec::new();
    }

    let mut hist = [0usize; 256];
    for &v in &pixels[..total] {
        hist[v as usize] += 1;
    }
    let target_rank = (total as f64 * 0.75) as usize;
    let mut acc = 0usize;
    let mut bg_luma: u8 = 255;
    for (val, &cnt) in hist.iter().enumerate() {
        acc += cnt;
        if acc >= target_rank {
            bg_luma = val as u8;
            break;
        }
    }
    let ink_cutoff = bg_luma.saturating_sub(contrast_delta);

    let mut visited = vec![0u8; total];
    let mut raw_boxes: Vec<[usize; 5]> = Vec::new();
    let mut queue: VecDeque<usize> = VecDeque::new();

    for idx in 0..total {
        if visited[idx] != 0 || pixels[idx] > ink_cutoff {
            continue;
        }
        queue.clear();
        queue.push_back(idx);
        visited[idx] = 1;
        let mut min_x = idx % width;
        let mut max_x = min_x;
        let mut min_y = idx / width;
        let mut max_y = min_y;
        let mut count = 0usize;

        while let Some(cur) = queue.pop_front() {
            count += 1;
            let cx = cur % width;
            let cy = cur / width;
            if cx < min_x { min_x = cx; }
            if cx > max_x { max_x = cx; }
            if cy < min_y { min_y = cy; }
            if cy > max_y { max_y = cy; }

            if cx > 0 && visited[cur - 1] == 0 && pixels[cur - 1] <= ink_cutoff {
                visited[cur - 1] = 1;
                queue.push_back(cur - 1);
            }
            if cx + 1 < width && visited[cur + 1] == 0 && pixels[cur + 1] <= ink_cutoff {
                visited[cur + 1] = 1;
                queue.push_back(cur + 1);
            }
            if cy > 0 && visited[cur - width] == 0 && pixels[cur - width] <= ink_cutoff {
                visited[cur - width] = 1;
                queue.push_back(cur - width);
            }
            if cy + 1 < height && visited[cur + width] == 0 && pixels[cur + width] <= ink_cutoff {
                visited[cur + width] = 1;
                queue.push_back(cur + width);
            }
        }
        if count >= min_pixels {
            raw_boxes.push([min_x, min_y, max_x + 1, max_y + 1, count]);
        }
    }

    raw_boxes.sort_by_key(|b| (b[1], b[0]));
    let mut merged: Vec<[usize; 5]> = Vec::new();
    for b in raw_boxes {
        let mut joined = false;
        for m in &mut merged {
            if b[0] <= m[2].saturating_add(merge_pad)
                && b[2].saturating_add(merge_pad) >= m[0]
                && b[1] <= m[3].saturating_add(merge_pad)
                && b[3].saturating_add(merge_pad) >= m[1]
            {
                m[0] = m[0].min(b[0]);
                m[1] = m[1].min(b[1]);
                m[2] = m[2].max(b[2]);
                m[3] = m[3].max(b[3]);
                m[4] += b[4];
                joined = true;
                break;
            }
        }
        if !joined {
            merged.push(b);
        }
    }

    let wf = width as f64;
    let hf = height as f64;
    merged
        .into_iter()
        .enumerate()
        .map(|(i, [x0, y0, x1, y1, px_count])| InkRegion {
            region_id: format!("cam-region-{}", i + 1),
            role: "ink_region".into(),
            x: x0,
            y: y0,
            width: x1 - x0,
            height: y1 - y0,
            norm_bbox: [
                round_n(x0 as f64 / wf, 4),
                round_n(y0 as f64 / hf, 4),
                round_n(x1 as f64 / wf, 4),
                round_n(y1 as f64 / hf, 4),
            ],
            ink_pixels: px_count,
        })
        .collect()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CameraReadResult {
    pub source_id: String,
    pub source_kind: String,
    pub camera_id: String,
    pub frame_sha256_short: String,
    pub width: usize,
    pub height: usize,
    pub quad: Option<QuadValidation>,
    pub region_count: usize,
    pub regions: Vec<InkRegion>,
    pub cached_unchanged: bool,
    pub frame_delta: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provenance_path: Option<String>,
}

/// Decide-once camera read source turning whiteboard frames and room photos into structured rows.
pub struct CameraReadSource {
    pub source_id: String,
    pub source_kind: String,
    pub camera_id: String,
    policy: CameraReadPolicy,
    kind_cfg: CameraSourceKindConfig,
    last_signature: Option<(String, Vec<f64>)>,
    last_result: Option<CameraReadResult>,
}

impl CameraReadSource {
    pub fn new(
        source_id: impl Into<String>,
        source_kind: impl Into<String>,
        camera_id: impl Into<String>,
        policy: CameraReadPolicy,
    ) -> Result<Self, CaptureError> {
        policy.validate()?;
        let sk = source_kind.into();
        let kind_cfg = policy.source_kinds.get(&sk).cloned().ok_or_else(|| {
            CaptureError::new(
                CaptureErrorCode::UnsupportedSourceKind,
                "unsupported_source_kind",
                format!("Unsupported source_kind '{sk}'"),
            )
        })?;
        Ok(Self {
            source_id: source_id.into(),
            source_kind: sk,
            camera_id: camera_id.into(),
            policy,
            kind_cfg,
            last_signature: None,
            last_result: None,
        })
    }

    fn frame_signature(&self, pixels: &[u8]) -> (String, String, Vec<f64>) {
        let bins = self.policy.change_hash_bins.max(1);
        let full_hash = hex::encode(Sha256::digest(pixels));
        let short_hash = full_hash[..16].to_string();
        let n = pixels.len();
        if n == 0 {
            return (full_hash, short_hash, vec![0.0; bins]);
        }
        let step = (n / bins).max(1);
        let mut means = Vec::with_capacity(bins);
        for b in 0..bins {
            let start = b * step;
            let end = if b == bins - 1 {
                n
            } else {
                (start + step).min(n)
            };
            if start < end {
                let chunk = &pixels[start..end];
                let sum: u64 = chunk.iter().map(|&v| v as u64).sum();
                means.push(sum as f64 / (chunk.len() as f64 * 255.0));
            } else {
                means.push(0.0);
            }
        }
        (full_hash, short_hash, means)
    }

    pub fn read_frame(
        &mut self,
        pixels: &[u8],
        width: usize,
        height: usize,
        quad: Option<&[[f64; 2]]>,
        snapshot_out: Option<&Path>,
    ) -> Result<CameraReadResult, CaptureError> {
        let max_dim = self.policy.max_frame_dimension_px;
        if width == 0 || height == 0 || width > max_dim || height > max_dim {
            return Err(CaptureError::new(
                CaptureErrorCode::InvalidDimensions,
                "invalid_frame_dimensions",
                format!("Frame dimensions ({width}, {height}) outside allowed [1..{max_dim}]"),
            ));
        }
        let expected = width.checked_mul(height).ok_or_else(|| {
            CaptureError::new(
                CaptureErrorCode::InvalidDimensions,
                "dimension_overflow",
                "width * height overflow",
            )
        })?;
        if pixels.len() != expected {
            return Err(CaptureError::new(
                CaptureErrorCode::PixelBufferMismatch,
                "pixel_buffer_mismatch",
                format!(
                    "Expected {expected} 8-bit grayscale bytes, got {}",
                    pixels.len()
                ),
            ));
        }

        let quad_info = match quad {
            Some(q) => Some(validate_perspective_quad(q)?),
            None if self.kind_cfg.require_quad_bounds => {
                return Err(CaptureError::new(
                    CaptureErrorCode::QuadRequired,
                    "quad_required",
                    format!(
                        "source_kind='{}' requires a valid 4-corner perspective quad",
                        self.source_kind
                    ),
                ));
            }
            None => None,
        };

        let (full_hash, short_hash, sig_means) = self.frame_signature(pixels);
        let delta = if let (Some((prev_short, prev_means)), Some(prev_res)) =
            (&self.last_signature, &self.last_result)
        {
            if prev_short == &short_hash {
                let mut cached = prev_res.clone();
                cached.cached_unchanged = true;
                cached.frame_delta = 0.0;
                return Ok(cached);
            }
            let d: f64 = sig_means
                .iter()
                .zip(prev_means.iter())
                .map(|(a, b)| (a - b).abs())
                .sum::<f64>()
                / (sig_means.len() as f64);
            if d < self.kind_cfg.change_delta_threshold {
                let mut cached = prev_res.clone();
                cached.cached_unchanged = true;
                cached.frame_delta = round_n(d, 5);
                return Ok(cached);
            }
            d
        } else {
            1.0
        };

        let regions = extract_ink_regions(
            pixels,
            width,
            height,
            self.kind_cfg.ink_contrast_delta,
            self.kind_cfg.min_region_pixels,
            self.kind_cfg.merge_padding_px,
        );

        let mut result = CameraReadResult {
            source_id: self.source_id.clone(),
            source_kind: self.source_kind.clone(),
            camera_id: self.camera_id.clone(),
            frame_sha256_short: short_hash.clone(),
            width,
            height,
            quad: quad_info,
            region_count: regions.len(),
            regions,
            cached_unchanged: false,
            frame_delta: round_n(delta, 5),
            provenance_path: None,
        };

        if let Some(out_p) = snapshot_out {
            if let Some(parent) = out_p.parent().filter(|d| !d.as_os_str().is_empty()) {
                fs::create_dir_all(parent).map_err(|e| {
                    CaptureError::new(
                        CaptureErrorCode::IoError,
                        "snapshot_dir_failed",
                        format!("failed creating snapshot directory: {e}"),
                    )
                })?;
            }
            let payload = serde_json::to_string_pretty(&result).map_err(|e| {
                CaptureError::new(
                    CaptureErrorCode::SerializationError,
                    "snapshot_serialize_failed",
                    e.to_string(),
                )
            })?;
            fs::write(out_p, &payload).map_err(|e| {
                CaptureError::new(
                    CaptureErrorCode::IoError,
                    "snapshot_write_failed",
                    format!("failed writing snapshot: {e}"),
                )
            })?;

            let prov_name = format!(
                "{}.made-from.json",
                out_p
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or("snapshot")
            );
            let prov_path = out_p.with_file_name(prov_name);
            let snapshot_sha256 = hex::encode(Sha256::digest(payload.as_bytes()));
            let prov = serde_json::json!({
                "tool": "capture-the-screen/camera_read_source",
                "source_id": self.source_id,
                "camera_id": self.camera_id,
                "frame_sha256": full_hash,
                "snapshot_sha256": snapshot_sha256,
                "created_at": Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
            });
            let prov_json = serde_json::to_string_pretty(&prov).map_err(|e| {
                CaptureError::new(
                    CaptureErrorCode::SerializationError,
                    "provenance_serialize_failed",
                    e.to_string(),
                )
            })?;
            fs::write(&prov_path, prov_json).map_err(|e| {
                CaptureError::new(
                    CaptureErrorCode::IoError,
                    "provenance_write_failed",
                    format!("failed writing provenance file: {e}"),
                )
            })?;
            result.provenance_path = Some(prov_path.display().to_string());
        }

        self.last_signature = Some((short_hash, sig_means));
        self.last_result = Some(result.clone());
        Ok(result)
    }
}
