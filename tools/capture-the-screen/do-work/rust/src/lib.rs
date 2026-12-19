//! Native arm64 engine for `tools/capture-the-screen`:
//! - Single-pass dual-metric thumbnail change detection + tight 0-1000 bounding box
//! - 64-bit horizontal gradient perceptual hash (`dhash64`) + Hamming distance
//! - 0-1000 normalized coordinate algebra (frame pixels <-> normalized <-> multi-monitor display points)
//! - DATA-driven adaptive resolution selector & click-retry exponential backoff policy
//!
//! Zero hardcoded policy constants: every threshold, tier, coordinate range, and retry rule is
//! supplied from `read-data/capture-policy.json`.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::slice;

#[inline]
fn round_n(val: f64, decimals: i32) -> f64 {
    let factor = 10_f64.powi(decimals);
    (val * factor).round_ties_even() / factor
}

/// C-ABI result struct for zero-copy 30-60 Hz grayscale frame change measurement.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize)]
pub struct RawDiffResult {
    pub mean_diff: f64,
    pub peak_diff: f64,
    pub changed_fraction: f64,
    pub changed_pixels: u32,
    pub changed: u8,
    pub has_box: u8,
    pub _pad0: u16,
    pub dhash_hamming: u32,
    pub dhash_prev: u64,
    pub dhash_curr: u64,
    pub box_x1: f64,
    pub box_y1: f64,
    pub box_x2: f64,
    pub box_y2: f64,
}

/// Compute a 64-bit horizontal-gradient perceptual difference hash (dHash, 9x8 box-averaged grid).
pub fn compute_dhash64(pixels: &[u8], width: usize, height: usize) -> u64 {
    if width == 0 || height == 0 || pixels.len() < width * height {
        return 0;
    }
    const GW: usize = 9;
    const GH: usize = 8;
    let mut grid = [0u32; GW * GH];

    for gy in 0..GH {
        let y0 = (gy * height) / GH;
        let y1 = (((gy + 1) * height) / GH).max(y0 + 1).min(height);
        for gx in 0..GW {
            let x0 = (gx * width) / GW;
            let x1 = (((gx + 1) * width) / GW).max(x0 + 1).min(width);
            let mut sum: u32 = 0;
            let mut count: u32 = 0;
            for y in y0..y1 {
                let row_off = y * width;
                for x in x0..x1 {
                    sum += pixels[row_off + x] as u32;
                    count += 1;
                }
            }
            grid[gy * GW + gx] = if count > 0 { sum / count } else { 0 };
        }
    }

    let mut hash: u64 = 0;
    let mut bit: u32 = 0;
    for gy in 0..GH {
        let row = gy * GW;
        for gx in 0..(GW - 1) {
            if grid[row + gx] > grid[row + gx + 1] {
                hash |= 1u64 << bit;
            }
            bit += 1;
        }
    }
    hash
}

/// Single-pass dual-metric thumbnail change measurement with tight 0-1000 bounding box and dHash64.
#[allow(clippy::too_many_arguments)]
pub fn measure_change_bytes(
    prev: Option<&[u8]>,
    curr: &[u8],
    width: usize,
    height: usize,
    mean_threshold: f64,
    peak_threshold: f64,
    min_changed_fraction: f64,
    norm_min: f64,
    norm_max: f64,
) -> RawDiffResult {
    let total = (width * height).max(1);
    let dhash_curr = compute_dhash64(curr, width, height);

    let Some(prev_bytes) = prev else {
        return RawDiffResult {
            mean_diff: 255.0,
            peak_diff: 255.0,
            changed_fraction: 1.0,
            changed_pixels: total as u32,
            changed: 1,
            has_box: 1,
            _pad0: 0,
            dhash_hamming: 64,
            dhash_prev: 0,
            dhash_curr,
            box_x1: norm_min,
            box_y1: norm_min,
            box_x2: norm_max,
            box_y2: norm_max,
        };
    };

    let dhash_prev = compute_dhash64(prev_bytes, width, height);
    let dhash_hamming = (dhash_prev ^ dhash_curr).count_ones();
    let peak_idx = (peak_threshold.ceil() as i32).clamp(1, 255) as u8;

    let mut sum_diff: u64 = 0;
    let mut peak: u8 = 0;
    let mut changed_pixels: u32 = 0;

    let mut min_x = usize::MAX;
    let mut min_y = usize::MAX;
    let mut max_x: usize = 0;
    let mut max_y: usize = 0;

    let mut nz_min_x = usize::MAX;
    let mut nz_min_y = usize::MAX;
    let mut nz_max_x: usize = 0;
    let mut nz_max_y: usize = 0;

    let len = (width * height).min(prev_bytes.len()).min(curr.len());
    let mut idx = 0usize;
    for y in 0..height {
        if idx >= len {
            break;
        }
        for x in 0..width {
            if idx >= len {
                break;
            }
            let a = prev_bytes[idx];
            let b = curr[idx];
            idx += 1;
            let d = a.abs_diff(b);
            if d == 0 {
                continue;
            }
            sum_diff += d as u64;
            if d > peak {
                peak = d;
            }
            if x < nz_min_x {
                nz_min_x = x;
            }
            if y < nz_min_y {
                nz_min_y = y;
            }
            if x > nz_max_x {
                nz_max_x = x;
            }
            if y > nz_max_y {
                nz_max_y = y;
            }
            if d >= peak_idx {
                changed_pixels += 1;
                if x < min_x {
                    min_x = x;
                }
                if y < min_y {
                    min_y = y;
                }
                if x > max_x {
                    max_x = x;
                }
                if y > max_y {
                    max_y = y;
                }
            }
        }
    }

    let mean_raw = (sum_diff as f64) / (total as f64);
    let peak_raw = peak as f64;
    let frac_raw = (changed_pixels as f64) / (total as f64);

    let is_changed = (mean_raw >= mean_threshold)
        || (peak_raw >= peak_threshold && frac_raw >= min_changed_fraction);

    let (has_box, bx1, by1, bx2, by2) = if is_changed && width > 0 && height > 0 {
        let (left, upper, right, lower) = if min_x <= max_x && min_y <= max_y {
            (min_x, min_y, max_x + 1, max_y + 1)
        } else if nz_min_x <= nz_max_x && nz_min_y <= nz_max_y {
            (nz_min_x, nz_min_y, nz_max_x + 1, nz_max_y + 1)
        } else {
            (0, 0, width, height)
        };
        let span = norm_max - norm_min;
        let wf = width as f64;
        let hf = height as f64;
        (
            1u8,
            round_n(norm_min + (left as f64 / wf) * span, 2),
            round_n(norm_min + (upper as f64 / hf) * span, 2),
            round_n(norm_min + (right as f64 / wf) * span, 2),
            round_n(norm_min + (lower as f64 / hf) * span, 2),
        )
    } else {
        (0u8, 0.0, 0.0, 0.0, 0.0)
    };

    RawDiffResult {
        mean_diff: round_n(mean_raw, 4),
        peak_diff: round_n(peak_raw, 2),
        changed_fraction: round_n(frac_raw, 6),
        changed_pixels,
        changed: u8::from(is_changed),
        has_box,
        _pad0: 0,
        dhash_hamming,
        dhash_prev,
        dhash_curr,
        box_x1: bx1,
        box_y1: by1,
        box_x2: bx2,
        box_y2: by2,
    }
}

// ---------------------------------------------------------------------------
// DATA-driven Policy Types (mirroring read-data/capture-policy.json)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TierEntry {
    pub max_edge_px: i64,
    pub jpeg_quality: i64,
    #[serde(default)]
    pub purpose: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolutionPolicy {
    pub default_tier: String,
    #[serde(default = "default_escalate_attempt")]
    pub escalate_on_retry_attempt: i64,
    pub tiers: BTreeMap<String, TierEntry>,
    #[serde(default)]
    pub task_tier_map: BTreeMap<String, String>,
}

fn default_escalate_attempt() -> i64 {
    1
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CoordinatesPolicy {
    pub norm_min: f64,
    pub norm_max: f64,
    #[serde(default = "default_true")]
    pub clamp: bool,
    #[serde(default = "default_true")]
    pub clamp_inside_bounds: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClickRetryConfig {
    pub max_attempts: i64,
    pub base_delay_ms: f64,
    pub backoff_multiplier: f64,
    pub max_delay_ms: f64,
    pub verify_change_timeout_ms: f64,
    #[serde(default = "default_escalate_tier")]
    pub escalate_resolution_tier: String,
    #[serde(default)]
    pub retryable_reasons: Vec<String>,
    #[serde(default)]
    pub non_retryable_reasons: Vec<String>,
}

fn default_escalate_tier() -> String {
    "annotation".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CapturePolicyData {
    pub resolution: ResolutionPolicy,
    pub coordinates: CoordinatesPolicy,
    pub click_retry: ClickRetryConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolutionSpec {
    pub tier: String,
    pub max_edge_px: i64,
    pub jpeg_quality: i64,
    pub reason: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct SelectResolutionRequest {
    pub policy: CapturePolicyData,
    #[serde(default)]
    pub mode: Option<String>,
    #[serde(default)]
    pub task: Option<String>,
    #[serde(default)]
    pub annotate: bool,
    #[serde(default)]
    pub detail: bool,
    #[serde(default)]
    pub retry_attempt: i64,
}

pub fn select_resolution(req: &SelectResolutionRequest) -> Result<ResolutionSpec, String> {
    let res_cfg = &req.policy.resolution;
    let tiers = &res_cfg.tiers;
    let task_map = &res_cfg.task_tier_map;

    let make_spec = |tier_name: &str, reason: String| -> Result<ResolutionSpec, String> {
        let entry = tiers
            .get(tier_name)
            .ok_or_else(|| format!("missing tier '{tier_name}' in policy"))?;
        Ok(ResolutionSpec {
            tier: tier_name.to_string(),
            max_edge_px: entry.max_edge_px,
            jpeg_quality: entry.jpeg_quality,
            reason,
        })
    };

    if req.annotate {
        return make_spec("annotation", "annotate_flag".to_string());
    }
    if req.detail {
        return make_spec("detail", "detail_flag".to_string());
    }
    if req.retry_attempt >= res_cfg.escalate_on_retry_attempt {
        return make_spec(
            &req.policy.click_retry.escalate_resolution_tier,
            format!("retry_escalation_attempt_{}", req.retry_attempt),
        );
    }

    if let Some(ref mode) = req.mode {
        let key = mode.trim().to_ascii_lowercase();
        if tiers.contains_key(&key) {
            return make_spec(&key, format!("mode:{key}"));
        }
        if let Some(mapped) = task_map.get(&key) {
            return make_spec(mapped, format!("mode_alias:{key}"));
        }
        let mut expected: BTreeSet<String> = tiers.keys().cloned().collect();
        expected.extend(task_map.keys().cloned());
        let expected_list: Vec<String> = expected.into_iter().collect();
        return Err(format!(
            "unknown resolution mode {mode:?}; expected one of {expected_list:?}"
        ));
    }

    if let Some(ref task) = req.task {
        let key = task.trim().to_ascii_lowercase();
        if tiers.contains_key(&key) {
            return make_spec(&key, format!("task:{key}"));
        }
        if let Some(mapped) = task_map.get(&key) {
            return make_spec(mapped, format!("task_alias:{key}"));
        }
    }

    make_spec(&res_cfg.default_tier, "default".to_string())
}

// ---------------------------------------------------------------------------
// 0-1000 Coordinate Algebra
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub struct DisplayInput {
    pub x: f64,
    pub y: f64,
    pub width_pt: f64,
    pub height_pt: f64,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CoordsRequest {
    pub op: String,
    pub norm_min: f64,
    pub norm_max: f64,
    #[serde(default = "default_true")]
    pub clamp: bool,
    #[serde(default = "default_true")]
    pub clamp_inside_bounds: bool,
    #[serde(default)]
    pub x: f64,
    #[serde(default)]
    pub y: f64,
    #[serde(default)]
    pub x1: f64,
    #[serde(default)]
    pub y1: f64,
    #[serde(default)]
    pub x2: f64,
    #[serde(default)]
    pub y2: f64,
    #[serde(default)]
    pub frame_width: i64,
    #[serde(default)]
    pub frame_height: i64,
    #[serde(default)]
    pub display: Option<DisplayInput>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CoordsResponse {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub px: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub py: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub x: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub y: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub box_px: Option<[i64; 4]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub box_pt: Option<[f64; 4]>,
}

fn bound_norm(val: f64, axis: &str, norm_min: f64, norm_max: f64, clamp: bool) -> Result<f64, String> {
    if clamp {
        return Ok(val.clamp(norm_min, norm_max));
    }
    if val < norm_min || val > norm_max {
        return Err(format!("{axis}={val} outside [{norm_min}, {norm_max}]"));
    }
    Ok(val)
}

pub fn eval_coords(req: &CoordsRequest) -> Result<CoordsResponse, String> {
    if req.norm_max <= req.norm_min {
        return Err(format!(
            "invalid coordinate range: [{}, {}]",
            req.norm_min, req.norm_max
        ));
    }
    let span = req.norm_max - req.norm_min;
    let empty = || CoordsResponse {
        ok: true,
        px: None,
        py: None,
        x: None,
        y: None,
        box_px: None,
        box_pt: None,
    };

    match req.op.as_str() {
        "to_frame_pixels" => {
            if req.frame_width <= 0 || req.frame_height <= 0 {
                return Err(format!(
                    "frame dimensions must be positive: {}x{}",
                    req.frame_width, req.frame_height
                ));
            }
            let nx = bound_norm(req.x, "x", req.norm_min, req.norm_max, req.clamp)?;
            let ny = bound_norm(req.y, "y", req.norm_min, req.norm_max, req.clamp)?;
            let u = (nx - req.norm_min) / span;
            let v = (ny - req.norm_min) / span;
            let mut px = (u * (req.frame_width as f64)).round_ties_even() as i64;
            let mut py = (v * (req.frame_height as f64)).round_ties_even() as i64;
            if req.clamp_inside_bounds {
                px = px.clamp(0, req.frame_width - 1);
                py = py.clamp(0, req.frame_height - 1);
            }
            let mut r = empty();
            r.px = Some(px);
            r.py = Some(py);
            Ok(r)
        }
        "from_frame_pixels" => {
            if req.frame_width <= 0 || req.frame_height <= 0 {
                return Err(format!(
                    "frame dimensions must be positive: {}x{}",
                    req.frame_width, req.frame_height
                ));
            }
            let nx = (req.x / (req.frame_width as f64)) * span + req.norm_min;
            let ny = (req.y / (req.frame_height as f64)) * span + req.norm_min;
            let bx = bound_norm(nx, "x", req.norm_min, req.norm_max, req.clamp)?;
            let by = bound_norm(ny, "y", req.norm_min, req.norm_max, req.clamp)?;
            let mut r = empty();
            r.x = Some(bx);
            r.y = Some(by);
            Ok(r)
        }
        "to_display_points" => {
            let d = req
                .display
                .as_ref()
                .ok_or_else(|| "display is required".to_string())?;
            if d.width_pt <= 0.0 || d.height_pt <= 0.0 {
                return Err(format!(
                    "display dimensions must be positive: {}x{}",
                    d.width_pt, d.height_pt
                ));
            }
            let nx = bound_norm(req.x, "x", req.norm_min, req.norm_max, req.clamp)?;
            let ny = bound_norm(req.y, "y", req.norm_min, req.norm_max, req.clamp)?;
            let u = (nx - req.norm_min) / span;
            let v = (ny - req.norm_min) / span;
            let mut gx = d.x + u * d.width_pt;
            let mut gy = d.y + v * d.height_pt;
            if req.clamp_inside_bounds {
                let max_x = d.x + (d.width_pt - 1.0).max(0.0);
                let max_y = d.y + (d.height_pt - 1.0).max(0.0);
                gx = gx.clamp(d.x, max_x);
                gy = gy.clamp(d.y, max_y);
            }
            let mut r = empty();
            r.x = Some(round_n(gx, 3));
            r.y = Some(round_n(gy, 3));
            Ok(r)
        }
        "from_display_points" => {
            let d = req
                .display
                .as_ref()
                .ok_or_else(|| "display is required".to_string())?;
            if d.width_pt <= 0.0 || d.height_pt <= 0.0 {
                return Err(format!(
                    "display dimensions must be positive: {}x{}",
                    d.width_pt, d.height_pt
                ));
            }
            let nx = ((req.x - d.x) / d.width_pt) * span + req.norm_min;
            let ny = ((req.y - d.y) / d.height_pt) * span + req.norm_min;
            let bx = bound_norm(nx, "x", req.norm_min, req.norm_max, req.clamp)?;
            let by = bound_norm(ny, "y", req.norm_min, req.norm_max, req.clamp)?;
            let mut r = empty();
            r.x = Some(bx);
            r.y = Some(by);
            Ok(r)
        }
        "frame_pixels_to_display_points" => {
            let norm = eval_coords(&CoordsRequest {
                op: "from_frame_pixels".to_string(),
                ..req.clone()
            })?;
            eval_coords(&CoordsRequest {
                op: "to_display_points".to_string(),
                x: norm.x.unwrap_or(0.0),
                y: norm.y.unwrap_or(0.0),
                ..req.clone()
            })
        }
        "box_to_frame_pixels" => {
            if req.frame_width <= 0 || req.frame_height <= 0 {
                return Err(format!(
                    "frame dimensions must be positive: {}x{}",
                    req.frame_width, req.frame_height
                ));
            }
            let p1x = bound_norm(req.x1.min(req.x2), "x", req.norm_min, req.norm_max, req.clamp)?;
            let p1y = bound_norm(req.y1.min(req.y2), "y", req.norm_min, req.norm_max, req.clamp)?;
            let p2x = bound_norm(req.x1.max(req.x2), "x", req.norm_min, req.norm_max, req.clamp)?;
            let p2y = bound_norm(req.y1.max(req.y2), "y", req.norm_min, req.norm_max, req.clamp)?;
            let x1 = (((p1x - req.norm_min) / span) * (req.frame_width as f64)).round_ties_even() as i64;
            let y1 = (((p1y - req.norm_min) / span) * (req.frame_height as f64)).round_ties_even() as i64;
            let x2 = (((p2x - req.norm_min) / span) * (req.frame_width as f64)).round_ties_even() as i64;
            let y2 = (((p2y - req.norm_min) / span) * (req.frame_height as f64)).round_ties_even() as i64;
            let mut r = empty();
            r.box_px = Some([
                x1.clamp(0, req.frame_width),
                y1.clamp(0, req.frame_height),
                x2.clamp(0, req.frame_width),
                y2.clamp(0, req.frame_height),
            ]);
            Ok(r)
        }
        "box_to_display_points" => {
            let d = req
                .display
                .as_ref()
                .ok_or_else(|| "display is required".to_string())?;
            if d.width_pt <= 0.0 || d.height_pt <= 0.0 {
                return Err(format!(
                    "display dimensions must be positive: {}x{}",
                    d.width_pt, d.height_pt
                ));
            }
            let p1x = bound_norm(req.x1.min(req.x2), "x", req.norm_min, req.norm_max, req.clamp)?;
            let p1y = bound_norm(req.y1.min(req.y2), "y", req.norm_min, req.norm_max, req.clamp)?;
            let p2x = bound_norm(req.x1.max(req.x2), "x", req.norm_min, req.norm_max, req.clamp)?;
            let p2y = bound_norm(req.y1.max(req.y2), "y", req.norm_min, req.norm_max, req.clamp)?;
            let x1 = d.x + ((p1x - req.norm_min) / span) * d.width_pt;
            let y1 = d.y + ((p1y - req.norm_min) / span) * d.height_pt;
            let x2 = d.x + ((p2x - req.norm_min) / span) * d.width_pt;
            let y2 = d.y + ((p2y - req.norm_min) / span) * d.height_pt;
            let mut r = empty();
            r.box_pt = Some([round_n(x1, 3), round_n(y1, 3), round_n(x2, 3), round_n(y2, 3)]);
            Ok(r)
        }
        other => Err(format!("unknown coordinate op: {other}")),
    }
}

// ---------------------------------------------------------------------------
// Click-Retry Policy
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub struct ClickRetryRequest {
    pub policy: CapturePolicyData,
    pub failed_attempt: i64,
    #[serde(default = "default_failure_reason")]
    pub failure_reason: String,
    #[serde(default = "default_routine")]
    pub current_mode: String,
}

fn default_failure_reason() -> String {
    "no_screen_change".to_string()
}

fn default_routine() -> String {
    "routine".to_string()
}

#[derive(Debug, Clone, Serialize)]
pub struct RetryDecision {
    pub should_retry: bool,
    pub next_attempt: i64,
    pub delay_ms: f64,
    pub resolution: ResolutionSpec,
    pub verify_change_timeout_ms: f64,
    pub reason: String,
}

pub fn decide_click_retry(req: &ClickRetryRequest) -> Result<RetryDecision, String> {
    if req.failed_attempt < 1 {
        return Err(format!("failed_attempt must be >= 1, got {}", req.failed_attempt));
    }
    let cfg = &req.policy.click_retry;
    let base_res = select_resolution(&SelectResolutionRequest {
        policy: req.policy.clone(),
        mode: Some(req.current_mode.clone()),
        task: None,
        annotate: false,
        detail: false,
        retry_attempt: 0,
    })?;

    if cfg.non_retryable_reasons.iter().any(|r| r == &req.failure_reason) {
        return Ok(RetryDecision {
            should_retry: false,
            next_attempt: req.failed_attempt,
            delay_ms: 0.0,
            resolution: base_res,
            verify_change_timeout_ms: cfg.verify_change_timeout_ms,
            reason: format!("non_retryable:{}", req.failure_reason),
        });
    }

    if req.failed_attempt >= cfg.max_attempts {
        return Ok(RetryDecision {
            should_retry: false,
            next_attempt: req.failed_attempt,
            delay_ms: 0.0,
            resolution: base_res,
            verify_change_timeout_ms: cfg.verify_change_timeout_ms,
            reason: "max_attempts_exhausted".to_string(),
        });
    }

    let retry_index = req.failed_attempt;
    let delay_ms = if retry_index <= 0 {
        0.0
    } else {
        let raw = cfg.base_delay_ms * cfg.backoff_multiplier.powi((retry_index - 1) as i32);
        raw.min(cfg.max_delay_ms)
    };
    let escalated = select_resolution(&SelectResolutionRequest {
        policy: req.policy.clone(),
        mode: Some(req.current_mode.clone()),
        task: None,
        annotate: false,
        detail: false,
        retry_attempt: retry_index,
    })?;

    Ok(RetryDecision {
        should_retry: true,
        next_attempt: req.failed_attempt + 1,
        delay_ms,
        resolution: escalated,
        verify_change_timeout_ms: cfg.verify_change_timeout_ms,
        reason: format!("retry:{}", req.failure_reason),
    })
}

// ---------------------------------------------------------------------------
// C FFI Exports
// ---------------------------------------------------------------------------

fn into_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{\"error\":\"nul byte in response\"}").unwrap())
        .into_raw()
}

fn json_err(msg: &str) -> *mut c_char {
    let val = serde_json::json!({ "error": msg });
    into_c_string(val.to_string())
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

/// Zero-copy 30-60 Hz raw grayscale pixel change detection + dHash64 + 0-1000 bbox.
/// Returns 0 on success, -1 on invalid arguments.
#[no_mangle]
pub unsafe extern "C" fn frame_diff_measure_raw(
    prev_ptr: *const u8,
    curr_ptr: *const u8,
    width: u32,
    height: u32,
    mean_threshold: f64,
    peak_threshold: f64,
    min_changed_fraction: f64,
    norm_min: f64,
    norm_max: f64,
    out_ptr: *mut RawDiffResult,
) -> i32 {
    if curr_ptr.is_null() || out_ptr.is_null() || width == 0 || height == 0 {
        return -1;
    }
    let w = width as usize;
    let h = height as usize;
    let len = match w.checked_mul(h) {
        Some(n) => n,
        None => return -1,
    };
    let curr = slice::from_raw_parts(curr_ptr, len);
    let prev = if prev_ptr.is_null() {
        None
    } else {
        Some(slice::from_raw_parts(prev_ptr, len))
    };
    *out_ptr = measure_change_bytes(
        prev,
        curr,
        w,
        h,
        mean_threshold,
        peak_threshold,
        min_changed_fraction,
        norm_min,
        norm_max,
    );
    0
}

#[no_mangle]
pub unsafe extern "C" fn frame_diff_dhash64_raw(
    pixels_ptr: *const u8,
    width: u32,
    height: u32,
) -> u64 {
    if pixels_ptr.is_null() || width == 0 || height == 0 {
        return 0;
    }
    let len = match (width as usize).checked_mul(height as usize) {
        Some(n) => n,
        None => return 0,
    };
    let pixels = slice::from_raw_parts(pixels_ptr, len);
    compute_dhash64(pixels, width as usize, height as usize)
}

#[no_mangle]
pub unsafe extern "C" fn frame_diff_select_resolution_json(req_ptr: *const c_char) -> *mut c_char {
    let raw = match read_c_str(req_ptr) {
        Ok(s) => s,
        Err(e) => return json_err(&e),
    };
    let req: SelectResolutionRequest = match serde_json::from_str(&raw) {
        Ok(r) => r,
        Err(e) => return json_err(&format!("invalid request: {e}")),
    };
    match select_resolution(&req) {
        Ok(spec) => into_c_string(serde_json::to_string(&spec).unwrap_or_default()),
        Err(e) => json_err(&e),
    }
}

#[no_mangle]
pub unsafe extern "C" fn frame_diff_coords_json(req_ptr: *const c_char) -> *mut c_char {
    let raw = match read_c_str(req_ptr) {
        Ok(s) => s,
        Err(e) => return json_err(&e),
    };
    let req: CoordsRequest = match serde_json::from_str(&raw) {
        Ok(r) => r,
        Err(e) => return json_err(&format!("invalid request: {e}")),
    };
    match eval_coords(&req) {
        Ok(resp) => into_c_string(serde_json::to_string(&resp).unwrap_or_default()),
        Err(e) => json_err(&e),
    }
}

#[no_mangle]
pub unsafe extern "C" fn frame_diff_click_retry_json(req_ptr: *const c_char) -> *mut c_char {
    let raw = match read_c_str(req_ptr) {
        Ok(s) => s,
        Err(e) => return json_err(&e),
    };
    let req: ClickRetryRequest = match serde_json::from_str(&raw) {
        Ok(r) => r,
        Err(e) => return json_err(&format!("invalid request: {e}")),
    };
    match decide_click_retry(&req) {
        Ok(dec) => into_c_string(serde_json::to_string(&dec).unwrap_or_default()),
        Err(e) => json_err(&e),
    }
}

#[no_mangle]
pub unsafe extern "C" fn frame_diff_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_policy() -> CapturePolicyData {
        let raw = include_str!("../../../read-data/capture-policy.json");
        serde_json::from_str(raw).expect("capture-policy.json parses")
    }

    #[test]
    fn first_frame_reports_full_change_and_box() {
        let curr = vec![32u8; 96 * 60];
        let res = measure_change_bytes(None, &curr, 96, 60, 1.5, 18.0, 0.0005, 0.0, 1000.0);
        assert_eq!(res.changed, 1);
        assert_eq!(res.has_box, 1);
        assert_eq!(res.mean_diff, 255.0);
        assert_eq!(res.changed_pixels, 96 * 60);
        assert_eq!((res.box_x1, res.box_y1, res.box_x2, res.box_y2), (0.0, 0.0, 1000.0, 1000.0));
    }

    #[test]
    fn identical_frames_are_unchanged_with_zero_hamming() {
        let mut frame = vec![0u8; 96 * 60];
        for y in 0..60 {
            for x in 0..96 {
                frame[y * 96 + x] = ((x * 2 + y) % 255) as u8;
            }
        }
        let res = measure_change_bytes(
            Some(&frame),
            &frame,
            96,
            60,
            1.5,
            18.0,
            0.0005,
            0.0,
            1000.0,
        );
        assert_eq!(res.changed, 0);
        assert_eq!(res.has_box, 0);
        assert_eq!(res.mean_diff, 0.0);
        assert_eq!(res.peak_diff, 0.0);
        assert_eq!(res.dhash_hamming, 0);
        assert_eq!(res.dhash_prev, res.dhash_curr);
    }

    #[test]
    fn localized_badge_detected_despite_tiny_global_mean() {
        let prev = vec![24u8; 96 * 60];
        let mut curr = prev.clone();
        // Draw a 4x4 bright badge at (48..52, 30..34) => 16 pixels = 0.00277 fraction (> 0.0005)
        for y in 30..34 {
            for x in 48..52 {
                curr[y * 96 + x] = 240;
            }
        }
        let res = measure_change_bytes(
            Some(&prev),
            &curr,
            96,
            60,
            1.5,
            18.0,
            0.0005,
            0.0,
            1000.0,
        );
        assert_eq!(res.changed, 1);
        assert_eq!(res.changed_pixels, 16);
        assert!(res.mean_diff < 1.5);
        assert_eq!(res.peak_diff, 216.0);
        assert_eq!(res.has_box, 1);
        // PIL getbbox returns (48, 30, 52, 34) => normalized (500.0, 500.0, 541.67, 566.67)
        assert_eq!(res.box_x1, 500.0);
        assert_eq!(res.box_y1, 500.0);
        assert_eq!(res.box_x2, 541.67);
        assert_eq!(res.box_y2, 566.67);
    }

    #[test]
    fn single_pixel_jitter_rejected_below_fraction_floor() {
        let prev = vec![24u8; 96 * 60];
        let mut curr = prev.clone();
        curr[10 * 96 + 10] = 250; // 1 / 5760 = 0.0001736 < 0.0005
        let res = measure_change_bytes(
            Some(&prev),
            &curr,
            96,
            60,
            1.5,
            18.0,
            0.0005,
            0.0,
            1000.0,
        );
        assert_eq!(res.changed, 0);
        assert_eq!(res.changed_pixels, 1);
        assert_eq!(res.has_box, 0);
    }

    #[test]
    fn resolution_and_click_retry_match_policy_data() {
        let pol = sample_policy();
        let routine = select_resolution(&SelectResolutionRequest {
            policy: pol.clone(),
            mode: Some("routine".into()),
            task: None,
            annotate: false,
            detail: false,
            retry_attempt: 0,
        })
        .unwrap();
        assert_eq!((routine.tier.as_str(), routine.max_edge_px, routine.jpeg_quality), ("routine", 1024, 70));

        let ocr = select_resolution(&SelectResolutionRequest {
            policy: pol.clone(),
            mode: None,
            task: Some("ocr".into()),
            annotate: false,
            detail: false,
            retry_attempt: 0,
        })
        .unwrap();
        assert_eq!((ocr.tier.as_str(), ocr.max_edge_px), ("detail", 1280));

        let d1 = decide_click_retry(&ClickRetryRequest {
            policy: pol.clone(),
            failed_attempt: 1,
            failure_reason: "no_screen_change".into(),
            current_mode: "routine".into(),
        })
        .unwrap();
        assert!(d1.should_retry);
        assert_eq!(d1.delay_ms, 250.0);
        assert_eq!(d1.resolution.tier, "annotation");

        let denied = decide_click_retry(&ClickRetryRequest {
            policy: pol,
            failed_attempt: 1,
            failure_reason: "person_busy".into(),
            current_mode: "routine".into(),
        })
        .unwrap();
        assert!(!denied.should_retry);
        assert_eq!(denied.reason, "non_retryable:person_busy");
    }

    #[test]
    fn multi_monitor_negative_origin_coordinate_round_trip() {
        let disp = DisplayInput {
            x: -1920.0,
            y: 100.0,
            width_pt: 1920.0,
            height_pt: 1200.0,
        };
        let px_1024 = eval_coords(&CoordsRequest {
            op: "to_frame_pixels".into(),
            norm_min: 0.0,
            norm_max: 1000.0,
            clamp: true,
            clamp_inside_bounds: true,
            x: 375.0,
            y: 625.0,
            x1: 0.0,
            y1: 0.0,
            x2: 0.0,
            y2: 0.0,
            frame_width: 1024,
            frame_height: 640,
            display: None,
        })
        .unwrap();
        assert_eq!((px_1024.px, px_1024.py), (Some(384), Some(400)));

        let pt = eval_coords(&CoordsRequest {
            op: "to_display_points".into(),
            norm_min: 0.0,
            norm_max: 1000.0,
            clamp: true,
            clamp_inside_bounds: true,
            x: 375.0,
            y: 625.0,
            x1: 0.0,
            y1: 0.0,
            x2: 0.0,
            y2: 0.0,
            frame_width: 0,
            frame_height: 0,
            display: Some(disp.clone()),
        })
        .unwrap();
        assert_eq!((pt.x, pt.y), (Some(-1200.0), Some(850.0)));

        let box_pt = eval_coords(&CoordsRequest {
            op: "box_to_display_points".into(),
            norm_min: 0.0,
            norm_max: 1000.0,
            clamp: true,
            clamp_inside_bounds: true,
            x: 0.0,
            y: 0.0,
            x1: 100.0,
            y1: 200.0,
            x2: 500.0,
            y2: 600.0,
            frame_width: 0,
            frame_height: 0,
            display: Some(disp),
        })
        .unwrap();
        assert_eq!(box_pt.box_pt, Some([-1728.0, 340.0, -960.0, 820.0]));
    }
}
