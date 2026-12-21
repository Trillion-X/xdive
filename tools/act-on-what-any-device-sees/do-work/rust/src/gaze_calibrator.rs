//! Pure-Rust 34-feature binocular gaze extractor & JSON-only Ridge polynomial calibrator
//! (`gaze_calibrator.py` 100% parity — ZERO numpy, ZERO sklearn, ZERO pickle).
//!
//! - Exact 34 engineered features from MediaPipe FaceLandmarker (478 landmarks, 10 iris pts 468-477,
//!   52 ARKit blendshapes, 4x4 metric head transform matrix).
//! - Pure-Rust Cholesky LLT solver with partial-pivoting Gaussian-elimination fallback for Ridge
//!   normal equations.
//! - 240-config Leave-One-Group-Out Cross-Validation (8 EYE_SETS x 3 HEAD_SETS x 5 ALPHAS x 2 degrees)
//!   with head-motion cancellation dots (`MOTION_CHUNKS = 8`, `MOTION_WEIGHT = 3.0`).
//! - Strict JSON-only persistence refusing `.pkl`/`.pickle`/`.joblib` and binary pickle magic bytes.

use crate::error::{check_finite, VisionEngineError};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub const NUM_FEATURES: usize = 34;

pub const FEATURE_NAMES: [&str; NUM_FEATURES] = [
    "iris_x",
    "iris_y",
    "gaze_h",
    "gaze_v",
    "lid_open",
    "iris_lid_y",
    "yaw",
    "pitch",
    "roll",
    "head_x",
    "head_y",
    "head_z",
    "left_iris_x",
    "left_iris_y",
    "left_iris_lid_y",
    "left_lid_open",
    "left_iris_ratio",
    "left_inner_open",
    "left_outer_open",
    "left_upper_curve",
    "left_lower_curve",
    "left_iris_depth",
    "right_iris_x",
    "right_iris_y",
    "right_iris_lid_y",
    "right_lid_open",
    "right_iris_ratio",
    "right_inner_open",
    "right_outer_open",
    "right_upper_curve",
    "right_lower_curve",
    "right_iris_depth",
    "binocular_x",
    "binocular_y",
];

pub const FEATURE_FLOOR: [f64; NUM_FEATURES] = [
    0.02, 0.02, 0.05, 0.05, 0.02, 0.03, 2.0, 2.0, 2.0, 1.0, 1.0, 2.0, // 0..12
    0.02, 0.02, 0.03, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.015, // 12..22 (left)
    0.02, 0.02, 0.03, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.015, // 22..32 (right)
    0.02, 0.02, // 32..34 (binocular)
];

pub const EYE_COLUMNS: [usize; 28] = [
    0, 1, 2, 3, 4, 5, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30,
    31, 32, 33,
];

pub const ALPHAS: [f64; 5] = [0.01, 0.03, 0.1, 0.3, 1.0];
pub const CLIP_MARGIN: f64 = 0.2;
pub const TIE_TOLERANCE: f64 = 1.03;
pub const MEDIAN_WINDOW: usize = 5;
pub const MOTION_CHUNKS: usize = 8;
pub const MOTION_WEIGHT: f64 = 3.0;

// (corner_a, corner_b, upper_lid, lower_lid, iris_center, [iris_ring_4pts])
const EYES: [(usize, usize, usize, usize, usize, [usize; 4]); 2] = [
    (33, 133, 159, 145, 468, [469, 470, 471, 472]),
    (362, 263, 386, 374, 473, [474, 475, 476, 477]),
];

const EYE_CONTOURS: [([usize; 9], [usize; 9]); 2] = [
    (
        [33, 246, 161, 160, 159, 158, 157, 173, 133],
        [33, 7, 163, 144, 145, 153, 154, 155, 133],
    ),
    (
        [362, 398, 384, 385, 386, 387, 388, 466, 263],
        [362, 382, 381, 380, 374, 373, 390, 249, 263],
    ),
];

fn eye_sets() -> Vec<(&'static str, Vec<&'static str>)> {
    vec![
        ("iris", vec!["iris_x", "iris_y"]),
        ("blendshape gaze", vec!["gaze_h", "gaze_v"]),
        ("iris + eyelids", vec!["iris_x", "iris_y", "iris_lid_y", "lid_open"]),
        ("iris + blendshape", vec!["iris_x", "iris_y", "gaze_h", "gaze_v"]),
        (
            "full eye scan",
            vec!["iris_x", "iris_y", "gaze_h", "gaze_v", "iris_lid_y", "lid_open"],
        ),
        (
            "independent irises",
            vec!["left_iris_x", "left_iris_y", "right_iris_x", "right_iris_y"],
        ),
        (
            "binocular geometry",
            vec![
                "iris_x",
                "iris_y",
                "binocular_x",
                "binocular_y",
                "left_iris_lid_y",
                "right_iris_lid_y",
            ],
        ),
        (
            "eye contours",
            vec![
                "iris_x",
                "iris_y",
                "gaze_h",
                "gaze_v",
                "left_iris_lid_y",
                "left_lid_open",
                "left_inner_open",
                "left_outer_open",
                "left_upper_curve",
                "left_lower_curve",
                "left_iris_ratio",
                "right_iris_lid_y",
                "right_lid_open",
                "right_inner_open",
                "right_outer_open",
                "right_upper_curve",
                "right_lower_curve",
                "right_iris_ratio",
            ],
        ),
    ]
}

fn head_sets() -> Vec<(&'static str, Vec<&'static str>)> {
    vec![
        ("no head", vec![]),
        ("head angles", vec!["yaw", "pitch"]),
        ("full head pose", vec!["yaw", "pitch", "roll", "head_x", "head_y", "head_z"]),
    ]
}

fn feature_index(name: &str) -> Option<usize> {
    FEATURE_NAMES.iter().position(|&n| n == name)
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct Landmark3D {
    pub x: f64,
    pub y: f64,
    #[serde(default)]
    pub z: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FaceGazeMeasurement {
    pub features: Vec<f64>, // length 34
    pub blink_mean: f64,
    pub eye_blinks: [f64; 2],
    pub eye_squints: [f64; 2],
    pub eye_open: [f64; 2],
    pub head_pose_deg_cm: [f64; 6],
    pub blendshapes: BTreeMap<String, f64>,
    pub iris_px: f64,
    pub quality: f64,
    pub timestamp_ms: f64,
    pub frame_size: [u32; 2],
}

/// Extract `(yaw_deg, pitch_deg, roll_deg, tx_cm, ty_cm, tz_cm)` from 4x4 metric face matrix.
pub fn extract_head_pose(matrix_4x4: &[[f64; 4]; 4]) -> Result<[f64; 6], VisionEngineError> {
    for r in 0..4 {
        for c in 0..4 {
            check_finite(matrix_4x4[r][c], "transform_matrix")?;
        }
    }
    let mut rot = [[0.0_f64; 3]; 3];
    for c in 0..3 {
        let norm = (matrix_4x4[0][c].powi(2) + matrix_4x4[1][c].powi(2) + matrix_4x4[2][c].powi(2))
            .sqrt();
        let denom = if norm < 1e-9 { 1.0 } else { norm };
        for r in 0..3 {
            rot[r][c] = matrix_4x4[r][c] / denom;
        }
    }
    let pitch = rot[2][1].atan2(rot[2][2]);
    let yaw = (-rot[2][0]).atan2(rot[2][1].hypot(rot[2][2]));
    let roll = rot[1][0].atan2(rot[0][0]);
    Ok([
        yaw.to_degrees(),
        pitch.to_degrees(),
        roll.to_degrees(),
        matrix_4x4[0][3],
        matrix_4x4[1][3],
        matrix_4x4[2][3],
    ])
}

#[derive(Debug, Clone, Copy)]
struct EyeGeom {
    iris_x: f64,
    iris_y: f64,
    iris_lid_y: f64,
    lid_open: f64,
    iris_ratio: f64,
    inner_open: f64,
    outer_open: f64,
    upper_curve: f64,
    lower_curve: f64,
    iris_depth: f64,
    iris_px: f64,
}

impl EyeGeom {
    fn details(&self) -> [f64; 10] {
        [
            self.iris_x,
            self.iris_y,
            self.iris_lid_y,
            self.lid_open,
            self.iris_ratio,
            self.inner_open,
            self.outer_open,
            self.upper_curve,
            self.lower_curve,
            self.iris_depth,
        ]
    }
}

fn median_slice(vals: &[f64]) -> f64 {
    if vals.is_empty() {
        return 0.0;
    }
    let mut v = vals.to_vec();
    v.sort_by(|a, b| a.total_cmp(b));
    let m = v.len() / 2;
    if v.len() % 2 == 1 {
        v[m]
    } else {
        (v[m - 1] + v[m]) * 0.5
    }
}

fn eye_geometry(
    landmarks: &[Landmark3D],
    width: f64,
    height: f64,
    eye: (usize, usize, usize, usize, usize, [usize; 4]),
    contour: ([usize; 9], [usize; 9]),
) -> Option<EyeGeom> {
    let (corner_a, corner_b, upper, lower, iris, ring) = eye;
    let pt_xy = |idx: usize| -> [f64; 2] { [landmarks[idx].x * width, landmarks[idx].y * height] };
    let pa = pt_xy(corner_a);
    let pb = pt_xy(corner_b);
    let (left, right) = if pa[0] <= pb[0] { (pa, pb) } else { (pb, pa) };
    let span = [right[0] - left[0], right[1] - left[1]];
    let eye_width = span[0].hypot(span[1]);
    if !eye_width.is_finite() || eye_width < 1e-3 {
        return None;
    }
    let along = [span[0] / eye_width, span[1] / eye_width];
    let across = [-along[1], along[0]];

    let upper_lid = pt_xy(upper);
    let lower_lid = pt_xy(lower);
    let center = pt_xy(iris);
    let mid = [(left[0] + right[0]) * 0.5, (left[1] + right[1]) * 0.5];
    let offset = [center[0] - mid[0], center[1] - mid[1]];
    let opening = (lower_lid[0] - upper_lid[0]) * across[0] + (lower_lid[1] - upper_lid[1]) * across[1];

    let r0 = pt_xy(ring[0]);
    let r1 = pt_xy(ring[1]);
    let r2 = pt_xy(ring[2]);
    let r3 = pt_xy(ring[3]);
    let iris_diameter = ((r0[0] - r2[0]).hypot(r0[1] - r2[1]) + (r1[0] - r3[0]).hypot(r1[1] - r3[1])) * 0.5;

    let iris_x = (offset[0] * along[0] + offset[1] * along[1]) / eye_width;
    let iris_y = (offset[0] * across[0] + offset[1] * across[1]) / eye_width;
    let iris_lid_y = if opening > 1e-3 {
        ((center[0] - upper_lid[0]) * across[0] + (center[1] - upper_lid[1]) * across[1]) / opening
    } else {
        0.5
    };

    let mut openings = [0.0_f64; 9];
    let mut upper_proj = [0.0_f64; 9];
    let mut lower_proj = [0.0_f64; 9];
    for i in 0..9 {
        let up = pt_xy(contour.0[i]);
        let lo = pt_xy(contour.1[i]);
        openings[i] = ((lo[0] - up[0]) * across[0] + (lo[1] - up[1]) * across[1]) / eye_width;
        upper_proj[i] = ((up[0] - left[0]) * across[0] + (up[1] - left[1]) * across[1]) / eye_width;
        lower_proj[i] = ((lo[0] - left[0]) * across[0] + (lo[1] - left[1]) * across[1]) / eye_width;
    }

    let lid_open = median_slice(&openings[2..7]);
    let (inner_open, outer_open) = if corner_a == 33 {
        (
            (openings[5] + openings[6]) * 0.5,
            (openings[2] + openings[3]) * 0.5,
        )
    } else {
        (
            (openings[2] + openings[3]) * 0.5,
            (openings[5] + openings[6]) * 0.5,
        )
    };
    let upper_curve = upper_proj[2..7].iter().sum::<f64>() / 5.0;
    let lower_curve = lower_proj[2..7].iter().sum::<f64>() / 5.0;
    let iris_ratio = iris_diameter / eye_width;
    let z_mid = (landmarks[corner_a].z + landmarks[corner_b].z) * 0.5;
    let iris_depth = (landmarks[iris].z - z_mid) * width / eye_width;

    Some(EyeGeom {
        iris_x,
        iris_y,
        iris_lid_y,
        lid_open,
        iris_ratio,
        inner_open,
        outer_open,
        upper_curve,
        lower_curve,
        iris_depth,
        iris_px: iris_diameter,
    })
}

/// Extract the full 34-feature vector + blink/squint/head-pose payload from MediaPipe outputs.
#[allow(clippy::too_many_arguments)]
pub fn extract_34_features(
    landmarks: &[Landmark3D],
    blendshapes: &HashMap<String, f64>,
    transform_matrix: &[[f64; 4]; 4],
    frame_width: u32,
    frame_height: u32,
    timestamp_ms: f64,
    luma: f64,
) -> Result<Option<FaceGazeMeasurement>, VisionEngineError> {
    check_finite(timestamp_ms, "timestamp_ms")?;
    check_finite(luma, "luma")?;
    if landmarks.len() < 478 {
        return Ok(None);
    }
    let w = frame_width as f64;
    let h = frame_height as f64;
    let g_right = match eye_geometry(landmarks, w, h, EYES[0], EYE_CONTOURS[0]) {
        Some(g) => g,
        None => return Ok(None),
    };
    let g_left = match eye_geometry(landmarks, w, h, EYES[1], EYE_CONTOURS[1]) {
        Some(g) => g,
        None => return Ok(None),
    };

    let bs_get = |k: &str| blendshapes.get(k).copied().filter(|v| v.is_finite()).unwrap_or(0.0);
    let gaze_h = (bs_get("eyeLookInLeft") + bs_get("eyeLookOutRight")
        - bs_get("eyeLookOutLeft")
        - bs_get("eyeLookInRight"))
        * 0.5;
    let gaze_v = (bs_get("eyeLookUpLeft") + bs_get("eyeLookUpRight")
        - bs_get("eyeLookDownLeft")
        - bs_get("eyeLookDownRight"))
        * 0.5;
    let head_pose = extract_head_pose(transform_matrix)?;

    let mut features = Vec::with_capacity(NUM_FEATURES);
    features.push(0.5 * (g_right.iris_x + g_left.iris_x));
    features.push(0.5 * (g_right.iris_y + g_left.iris_y));
    features.push(gaze_h);
    features.push(gaze_v);
    features.push(0.5 * (g_right.lid_open + g_left.lid_open));
    features.push(0.5 * (g_right.iris_lid_y + g_left.iris_lid_y));
    features.extend_from_slice(&head_pose);
    features.extend_from_slice(&g_left.details());
    features.extend_from_slice(&g_right.details());
    features.push(g_left.iris_x - g_right.iris_x);
    features.push(g_left.iris_y - g_right.iris_y);

    if features.len() != NUM_FEATURES || features.iter().any(|v| !v.is_finite()) {
        return Ok(None);
    }

    let iris_px = 0.5 * (g_right.iris_px + g_left.iris_px);
    let iris_quality = ((iris_px - 3.0) / 9.0).clamp(0.0, 1.0);
    let light_quality = 1.0_f64
        .min(luma / 65.0)
        .min(((255.0 - luma) / 35.0).max(0.0));
    let opening_quality = (g_right.lid_open.min(g_left.lid_open) / 0.12).clamp(0.0, 1.0);
    let quality = iris_quality.min(light_quality).min(opening_quality);

    let blink_l = bs_get("eyeBlinkLeft");
    let blink_r = bs_get("eyeBlinkRight");
    let squint_l = bs_get("eyeSquintLeft");
    let squint_r = bs_get("eyeSquintRight");

    let mut bs_sorted = BTreeMap::new();
    for (k, &v) in blendshapes {
        if v.is_finite() {
            bs_sorted.insert(k.clone(), v);
        }
    }

    Ok(Some(FaceGazeMeasurement {
        features,
        blink_mean: 0.5 * (blink_l + blink_r),
        eye_blinks: [blink_l, blink_r],
        eye_squints: [squint_l, squint_r],
        eye_open: [g_left.lid_open, g_right.lid_open],
        head_pose_deg_cm: head_pose,
        blendshapes: bs_sorted,
        iris_px,
        quality,
        timestamp_ms,
        frame_size: [frame_width, frame_height],
    }))
}

/// MAD-filtered average of fixation frames, rejecting saccades & glitches.
pub fn robust_center(samples: &[Vec<f64>]) -> Result<(Vec<f64>, usize), VisionEngineError> {
    if samples.is_empty() {
        return Err(VisionEngineError::CalibrationError {
            detail: "Calibration requires nonempty feature rows".into(),
        });
    }
    let dim = samples[0].len();
    if dim == 0 {
        return Err(VisionEngineError::CalibrationError {
            detail: "Feature rows must have nonzero width".into(),
        });
    }
    for row in samples {
        if row.len() != dim || row.iter().any(|v| !v.is_finite()) {
            return Err(VisionEngineError::CalibrationError {
                detail: "Calibration requires finite, uniform-width feature rows".into(),
            });
        }
    }

    let eye_cols: Vec<usize> = if dim == NUM_FEATURES {
        EYE_COLUMNS.to_vec()
    } else {
        (0..dim.min(6)).collect()
    };

    let n = samples.len();
    let mut center = vec![0.0_f64; eye_cols.len()];
    let mut spread = vec![0.0_f64; eye_cols.len()];
    for (j, &col) in eye_cols.iter().enumerate() {
        let col_vals: Vec<f64> = samples.iter().map(|r| r[col]).collect();
        let med = median_slice(&col_vals);
        let devs: Vec<f64> = col_vals.iter().map(|v| (v - med).abs()).collect();
        let mad = 1.4826 * median_slice(&devs);
        let floor = if col < NUM_FEATURES {
            0.25 * FEATURE_FLOOR[col]
        } else {
            0.005
        };
        center[j] = med;
        spread[j] = mad.max(floor);
    }

    let mut keep = vec![false; n];
    let mut kept_count = 0usize;
    for i in 0..n {
        let max_z = eye_cols
            .iter()
            .enumerate()
            .map(|(j, &col)| (samples[i][col] - center[j]).abs() / spread[j])
            .fold(0.0_f64, f64::max);
        if max_z <= 3.5 {
            keep[i] = true;
            kept_count += 1;
        }
    }
    if kept_count < 3.max(n / 2) {
        keep.fill(true);
        kept_count = n;
    }

    let mut mean = vec![0.0_f64; dim];
    for (i, row) in samples.iter().enumerate() {
        if keep[i] {
            for (m, &v) in mean.iter_mut().zip(row.iter()) {
                *m += v;
            }
        }
    }
    let inv = 1.0 / kept_count as f64;
    for m in &mut mean {
        *m *= inv;
    }
    Ok((mean, kept_count))
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CalibrationDataset {
    pub features: Vec<Vec<f64>>,
    pub targets: Vec<[f64; 2]>,
    pub weights: Vec<f64>,
    pub groups: Vec<String>,
}

impl CalibrationDataset {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add_static(
        &mut self,
        group: impl Into<String>,
        target_xy: [f64; 2],
        samples: &[Vec<f64>],
    ) -> Result<(), VisionEngineError> {
        check_finite(target_xy[0], "target_xy[0]")?;
        check_finite(target_xy[1], "target_xy[1]")?;
        let (center, _) = robust_center(samples)?;
        self.features.push(center);
        self.targets.push(target_xy);
        self.weights.push(1.0);
        self.groups.push(group.into());
        Ok(())
    }

    /// Fixed gaze while moving head: teaches Ridge regression to cancel head yaw/pitch/roll/xyz.
    pub fn add_motion(
        &mut self,
        group: impl Into<String>,
        target_xy: [f64; 2],
        samples: &[Vec<f64>],
    ) -> Result<(), VisionEngineError> {
        check_finite(target_xy[0], "target_xy[0]")?;
        check_finite(target_xy[1], "target_xy[1]")?;
        if samples.is_empty() {
            return Err(VisionEngineError::CalibrationError {
                detail: "Head-motion samples must be nonempty".into(),
            });
        }
        let dim = samples[0].len();
        for row in samples {
            if row.len() != dim || row.iter().any(|v| !v.is_finite()) {
                return Err(VisionEngineError::CalibrationError {
                    detail: "Head-motion samples must be finite and uniform-width".into(),
                });
            }
        }
        let grp = group.into();
        let n = samples.len();
        let chunks = MOTION_CHUNKS.min(n);
        let base_size = n / chunks;
        let rem = n % chunks;
        let mut offset = 0usize;
        for c_idx in 0..chunks {
            let sz = base_size + usize::from(c_idx < rem);
            let slice = &samples[offset..offset + sz];
            offset += sz;
            let mut med_row = vec![0.0_f64; dim];
            for col in 0..dim {
                let vals: Vec<f64> = slice.iter().map(|r| r[col]).collect();
                med_row[col] = median_slice(&vals);
            }
            self.features.push(med_row);
            self.targets.push(target_xy);
            self.weights.push(MOTION_WEIGHT / chunks as f64);
            self.groups.push(grp.clone());
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Pure-Rust Linear Solver: Cholesky LLT with Gaussian-Elimination Fallback
// ---------------------------------------------------------------------------

/// Solve SPD linear system `A X = B` where `A` is `p x p` and `B` is `p x 2`.
/// Uses Cholesky `L L^T` first; falls back to Gaussian elimination with partial pivoting if needed.
pub fn solve_linear_system_2rhs(
    a_mat: &[Vec<f64>],
    b_mat: &[[f64; 2]],
) -> Result<Vec<[f64; 2]>, VisionEngineError> {
    let p = a_mat.len();
    if p == 0 || b_mat.len() != p {
        return Err(VisionEngineError::LinearAlgebraError {
            detail: "empty or mismatched matrix dimensions".into(),
        });
    }
    if let Some(sol) = cholesky_solve_2rhs(a_mat, b_mat) {
        return Ok(sol);
    }
    gaussian_solve_2rhs(a_mat, b_mat)
}

fn cholesky_solve_2rhs(a_mat: &[Vec<f64>], b_mat: &[[f64; 2]]) -> Option<Vec<[f64; 2]>> {
    let p = a_mat.len();
    let mut l = vec![vec![0.0_f64; p]; p];
    for i in 0..p {
        for j in 0..=i {
            let mut sum = a_mat[i][j];
            for k in 0..j {
                sum -= l[i][k] * l[j][k];
            }
            if i == j {
                if !sum.is_finite() || sum <= 1e-15 {
                    return None;
                }
                l[i][j] = sum.sqrt();
            } else {
                l[i][j] = sum / l[j][j];
            }
        }
    }
    // Forward substitution L y = b
    let mut y = vec![[0.0_f64; 2]; p];
    for i in 0..p {
        for rhs in 0..2 {
            let mut s = b_mat[i][rhs];
            for k in 0..i {
                s -= l[i][k] * y[k][rhs];
            }
            y[i][rhs] = s / l[i][i];
        }
    }
    // Backward substitution L^T x = y
    let mut x = vec![[0.0_f64; 2]; p];
    for i in (0..p).rev() {
        for rhs in 0..2 {
            let mut s = y[i][rhs];
            for k in (i + 1)..p {
                s -= l[k][i] * x[k][rhs];
            }
            let val = s / l[i][i];
            if !val.is_finite() {
                return None;
            }
            x[i][rhs] = val;
        }
    }
    Some(x)
}

fn gaussian_solve_2rhs(
    a_mat: &[Vec<f64>],
    b_mat: &[[f64; 2]],
) -> Result<Vec<[f64; 2]>, VisionEngineError> {
    let p = a_mat.len();
    let mut aug = vec![vec![0.0_f64; p + 2]; p];
    for i in 0..p {
        aug[i][..p].copy_from_slice(&a_mat[i]);
        aug[i][p] = b_mat[i][0];
        aug[i][p + 1] = b_mat[i][1];
    }
    for col in 0..p {
        let mut pivot_row = col;
        let mut max_abs = aug[col][col].abs();
        for r in (col + 1)..p {
            let v = aug[r][col].abs();
            if v > max_abs {
                max_abs = v;
                pivot_row = r;
            }
        }
        if !max_abs.is_finite() || max_abs < 1e-14 {
            return Err(VisionEngineError::LinearAlgebraError {
                detail: format!("singular normal matrix at pivot column {col}"),
            });
        }
        if pivot_row != col {
            aug.swap(col, pivot_row);
        }
        let piv = aug[col][col];
        for r in (col + 1)..p {
            let factor = aug[r][col] / piv;
            if factor == 0.0 {
                continue;
            }
            for c in col..(p + 2) {
                aug[r][c] -= factor * aug[col][c];
            }
        }
    }
    let mut x = vec![[0.0_f64; 2]; p];
    for i in (0..p).rev() {
        for rhs in 0..2 {
            let mut s = aug[i][p + rhs];
            for k in (i + 1)..p {
                s -= aug[i][k] * x[k][rhs];
            }
            let val = s / aug[i][i];
            if !val.is_finite() {
                return Err(VisionEngineError::LinearAlgebraError {
                    detail: "non-finite solution in Gaussian elimination".into(),
                });
            }
            x[i][rhs] = val;
        }
    }
    Ok(x)
}

fn design_row(z: &[f64], degree: u8) -> Vec<f64> {
    let extra = if degree == 2 { 3 } else { 0 };
    let mut row = Vec::with_capacity(1 + z.len() + extra);
    row.push(1.0);
    row.extend_from_slice(z);
    if degree == 2 {
        row.push(z[0] * z[0]);
        row.push(z[1] * z[1]);
        row.push(z[0] * z[1]);
    }
    row
}

fn utc_iso_z_now() -> String {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let total_secs = dur.as_secs() as i64;
    let days = total_secs.div_euclid(86_400);
    let secs_of_day = total_secs.rem_euclid(86_400);
    let hour = secs_of_day / 3600;
    let min = (secs_of_day % 3600) / 60;
    let sec = secs_of_day % 60;
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + if m <= 2 { 1 } else { 0 };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{min:02}:{sec:02}Z")
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RidgeGazeModel {
    pub columns: Vec<usize>,
    pub degree: u8,
    pub mean: Vec<f64>,
    pub scale: Vec<f64>,
    pub weights: Vec<[f64; 2]>,
    pub low: Vec<f64>,
    pub high: Vec<f64>,
    #[serde(default = "default_calibrator_kind")]
    pub calibrator_kind: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub accuracy_receipt: Map<String, Value>,
}

fn default_calibrator_kind() -> String {
    "ridge_poly2_headpose".into()
}

impl RidgeGazeModel {
    #[allow(clippy::too_many_arguments)]
    pub fn fit(
        features: &[Vec<f64>],
        targets: &[[f64; 2]],
        sample_weights: &[f64],
        columns: &[usize],
        degree: u8,
        alpha: f64,
        description: String,
        accuracy_receipt: Map<String, Value>,
    ) -> Result<Self, VisionEngineError> {
        let n = features.len();
        let d = columns.len();
        if n < 2
            || targets.len() != n
            || sample_weights.len() != n
            || !(degree == 1 || degree == 2)
            || d < 2
            || !alpha.is_finite()
            || alpha <= 0.0
        {
            return Err(VisionEngineError::CalibrationError {
                detail: "Invalid calibration rows, columns, degree, or ridge alpha".into(),
            });
        }
        let mut w_sum = 0.0_f64;
        for &w in sample_weights {
            if !w.is_finite() || w <= 0.0 {
                return Err(VisionEngineError::CalibrationError {
                    detail: "Sample weights must be finite and > 0".into(),
                });
            }
            w_sum += w;
        }
        for t in targets {
            check_finite(t[0], "target[0]")?;
            check_finite(t[1], "target[1]")?;
        }

        // Extract columns
        let mut x = vec![vec![0.0_f64; d]; n];
        for i in 0..n {
            for (j, &col) in columns.iter().enumerate() {
                let val = *features[i].get(col).ok_or_else(|| {
                    VisionEngineError::CalibrationError {
                        detail: format!("feature column {col} out of bounds"),
                    }
                })?;
                check_finite(val, "feature")?;
                x[i][j] = val;
            }
        }

        let mut mean = vec![0.0_f64; d];
        for i in 0..n {
            for j in 0..d {
                mean[j] += x[i][j] * sample_weights[i];
            }
        }
        for m in &mut mean {
            *m /= w_sum;
        }

        let mut var = vec![0.0_f64; d];
        for i in 0..n {
            for j in 0..d {
                let diff = x[i][j] - mean[j];
                var[j] += diff * diff * sample_weights[i];
            }
        }
        let mut scale = vec![0.0_f64; d];
        let mut floor = vec![0.0_f64; d];
        for j in 0..d {
            floor[j] = FEATURE_FLOOR.get(columns[j]).copied().unwrap_or(0.02);
            scale[j] = (var[j] / w_sum).sqrt().max(floor[j]);
        }

        let p = 1 + d + if degree == 2 { 3 } else { 0 };
        let mut ata = vec![vec![0.0_f64; p]; p];
        let mut aty = vec![[0.0_f64; 2]; p];
        let mut z = vec![0.0_f64; d];

        for i in 0..n {
            for j in 0..d {
                z[j] = (x[i][j] - mean[j]) / scale[j];
            }
            let phi = design_row(&z, degree);
            let wi = sample_weights[i] / w_sum;
            for r in 0..p {
                let wr = wi * phi[r];
                aty[r][0] += wr * targets[i][0];
                aty[r][1] += wr * targets[i][1];
                for c in r..p {
                    ata[r][c] += wr * phi[c];
                }
            }
        }
        for r in 0..p {
            for c in 0..r {
                ata[r][c] = ata[c][r];
            }
            if r > 0 {
                ata[r][r] += alpha;
            }
        }

        let weights = solve_linear_system_2rhs(&ata, &aty)?;

        let mut low = vec![f64::INFINITY; d];
        let mut high = vec![f64::NEG_INFINITY; d];
        for i in 0..n {
            for j in 0..d {
                low[j] = low[j].min(x[i][j]);
                high[j] = high[j].max(x[i][j]);
            }
        }
        for j in 0..d {
            let margin = (CLIP_MARGIN * (high[j] - low[j])).max(0.75 * floor[j]);
            low[j] -= margin;
            high[j] += margin;
        }

        Ok(Self {
            columns: columns.to_vec(),
            degree,
            mean,
            scale,
            weights,
            low,
            high,
            calibrator_kind: default_calibrator_kind(),
            description,
            accuracy_receipt,
        })
    }

    pub fn predict(&self, feature_row: &[f64]) -> Result<[f64; 2], VisionEngineError> {
        let d = self.columns.len();
        let mut z = Vec::with_capacity(d);
        for (j, &col) in self.columns.iter().enumerate() {
            let v = *feature_row.get(col).ok_or_else(|| {
                VisionEngineError::InvalidInput {
                    field: "feature_row".into(),
                    detail: format!("missing feature column {col}"),
                }
            })?;
            check_finite(v, "feature_row")?;
            let clipped = v.clamp(self.low[j], self.high[j]);
            z.push((clipped - self.mean[j]) / self.scale[j]);
        }
        let phi = design_row(&z, self.degree);
        let mut px = 0.0_f64;
        let mut py = 0.0_f64;
        for (val, w) in phi.iter().zip(self.weights.iter()) {
            px += val * w[0];
            py += val * w[1];
        }
        Ok([px.clamp(0.0, 1.0), py.clamp(0.0, 1.0)])
    }

    pub fn predict_many(&self, rows: &[Vec<f64>]) -> Result<Vec<[f64; 2]>, VisionEngineError> {
        rows.iter().map(|r| self.predict(r)).collect()
    }

    pub fn to_json_value(&self) -> Value {
        json!({
            "schema": "trillion.gaze-calibration.v1",
            "schema_version": 1,
            "calibrator_kind": self.calibrator_kind,
            "feature_names": &FEATURE_NAMES[..],
            "columns": self.columns,
            "degree": self.degree,
            "description": self.description,
            "mean": self.mean,
            "scale": self.scale,
            "weights": self.weights,
            "low": self.low,
            "high": self.high,
            "accuracy_receipt": self.accuracy_receipt,
            "saved_at": utc_iso_z_now(),
        })
    }

    pub fn from_json_value(payload: &Value) -> Result<Self, VisionEngineError> {
        let obj = payload.as_object().ok_or_else(|| VisionEngineError::UnsafePayloadRejected {
            detail: "Calibration payload must be a JSON object".into(),
        })?;
        let schema_ok = match obj.get("schema_version") {
            None | Some(Value::Null) => true,
            Some(v) => v.as_u64() == Some(1),
        } || obj.get("schema").and_then(|s| s.as_str()) == Some("trillion.gaze-calibration.v1");
        if !schema_ok {
            return Err(VisionEngineError::UnsafePayloadRejected {
                detail: "Unsupported calibration schema version".into(),
            });
        }
        let fnames: Vec<String> = obj
            .get("feature_names")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|x| x.as_str().map(|s| s.to_string()))
                    .collect()
            })
            .unwrap_or_default();
        if fnames.len() != NUM_FEATURES
            || fnames
                .iter()
                .zip(FEATURE_NAMES.iter())
                .any(|(a, b)| a != b)
        {
            return Err(VisionEngineError::CalibrationError {
                detail: "Calibration feature schema differs; please recalibrate".into(),
            });
        }
        let raw_cols = obj
            .get("columns")
            .and_then(|v| v.as_array())
            .ok_or_else(|| VisionEngineError::CalibrationError {
                detail: "Invalid calibration feature columns".into(),
            })?;
        let degree_u64 = obj
            .get("degree")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| VisionEngineError::CalibrationError {
                detail: "Invalid calibration degree".into(),
            })?;
        if !(degree_u64 == 1 || degree_u64 == 2) || !(2..=NUM_FEATURES).contains(&raw_cols.len()) {
            return Err(VisionEngineError::CalibrationError {
                detail: "Invalid calibration feature columns or degree".into(),
            });
        }
        let mut columns = Vec::with_capacity(raw_cols.len());
        let mut seen = HashSet::new();
        for c in raw_cols {
            let idx = c.as_u64().ok_or_else(|| VisionEngineError::CalibrationError {
                detail: "Non-integer column index".into(),
            })? as usize;
            if idx >= NUM_FEATURES || !seen.insert(idx) {
                return Err(VisionEngineError::CalibrationError {
                    detail: "Out-of-bounds or duplicate column index".into(),
                });
            }
            columns.push(idx);
        }
        let degree = degree_u64 as u8;
        let size = columns.len();
        let expected_rows = 1 + size + if degree == 2 { 3 } else { 0 };

        let read_vec = |name: &str| -> Result<Vec<f64>, VisionEngineError> {
            let arr = obj
                .get(name)
                .and_then(|v| v.as_array())
                .ok_or_else(|| VisionEngineError::CalibrationError {
                    detail: format!("missing array '{name}'"),
                })?;
            if arr.len() != size {
                return Err(VisionEngineError::CalibrationError {
                    detail: format!("invalid length for '{name}'"),
                });
            }
            let mut out = Vec::with_capacity(size);
            for v in arr {
                let f = v.as_f64().ok_or_else(|| VisionEngineError::CalibrationError {
                    detail: format!("non-numeric entry in '{name}'"),
                })?;
                check_finite(f, name)?;
                out.push(f);
            }
            Ok(out)
        };

        let mean = read_vec("mean")?;
        let scale = read_vec("scale")?;
        let low = read_vec("low")?;
        let high = read_vec("high")?;
        if scale.iter().any(|&s| s <= 0.0) || low.iter().zip(high.iter()).any(|(l, h)| l > h) {
            return Err(VisionEngineError::CalibrationError {
                detail: "Invalid calibration numeric bounds (scale <= 0 or low > high)".into(),
            });
        }

        let w_arr = obj
            .get("weights")
            .and_then(|v| v.as_array())
            .ok_or_else(|| VisionEngineError::CalibrationError {
                detail: "missing weights array".into(),
            })?;
        if w_arr.len() != expected_rows {
            return Err(VisionEngineError::CalibrationError {
                detail: format!("weights len {} != expected {expected_rows}", w_arr.len()),
            });
        }
        let mut weights = Vec::with_capacity(expected_rows);
        for pair in w_arr {
            let p = pair.as_array().ok_or_else(|| VisionEngineError::CalibrationError {
                detail: "weight row is not a 2-element array".into(),
            })?;
            if p.len() != 2 {
                return Err(VisionEngineError::CalibrationError {
                    detail: "weight row must have length 2".into(),
                });
            }
            let w0 = p[0].as_f64().ok_or_else(|| VisionEngineError::CalibrationError {
                detail: "non-numeric weight".into(),
            })?;
            let w1 = p[1].as_f64().ok_or_else(|| VisionEngineError::CalibrationError {
                detail: "non-numeric weight".into(),
            })?;
            check_finite(w0, "weights")?;
            check_finite(w1, "weights")?;
            weights.push([w0, w1]);
        }

        let calibrator_kind = obj
            .get("calibrator_kind")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("ridge_poly2_headpose")
            .to_string();
        let description = obj
            .get("description")
            .and_then(|v| v.as_str())
            .unwrap_or("Saved Ridge model")
            .to_string();
        let accuracy_receipt = obj
            .get("accuracy_receipt")
            .and_then(|v| v.as_object())
            .cloned()
            .unwrap_or_default();

        Ok(Self {
            columns,
            degree,
            mean,
            scale,
            weights,
            low,
            high,
            calibrator_kind,
            description,
            accuracy_receipt,
        })
    }

    fn reject_pickle_extension(path: &Path) -> Result<(), VisionEngineError> {
        if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
            let low = ext.to_ascii_lowercase();
            if low == "pkl" || low == "pickle" || low == "joblib" {
                return Err(VisionEngineError::UnsafePayloadRejected {
                    detail: "Refused: pickle calibration files are banned; use JSON only".into(),
                });
            }
        }
        Ok(())
    }

    pub fn save_json(&self, path: impl AsRef<Path>) -> Result<PathBuf, VisionEngineError> {
        let target = path.as_ref();
        Self::reject_pickle_extension(target)?;
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent).map_err(|e| VisionEngineError::IoError {
                path: parent.display().to_string(),
                detail: e.to_string(),
            })?;
        }
        let body = serde_json::to_string_pretty(&self.to_json_value()).map_err(|e| {
            VisionEngineError::SerializationError {
                detail: e.to_string(),
            }
        })?;
        let tmp = target.with_extension(format!(
            "{}.tmp",
            target.extension().and_then(|s| s.to_str()).unwrap_or("json")
        ));
        fs::write(&tmp, format!("{body}\n")).map_err(|e| VisionEngineError::IoError {
            path: tmp.display().to_string(),
            detail: e.to_string(),
        })?;
        fs::rename(&tmp, target).map_err(|e| VisionEngineError::IoError {
            path: target.display().to_string(),
            detail: e.to_string(),
        })?;
        Ok(target.to_path_buf())
    }

    pub fn load_json(path: impl AsRef<Path>) -> Result<Self, VisionEngineError> {
        let target = path.as_ref();
        Self::reject_pickle_extension(target)?;
        let raw = fs::read(target).map_err(|e| VisionEngineError::IoError {
            path: target.display().to_string(),
            detail: e.to_string(),
        })?;
        if raw.starts_with(&[0x80]) || raw.iter().take(64).any(|&b| b == 0) {
            return Err(VisionEngineError::UnsafePayloadRejected {
                detail: "Refused: binary/pickle payload detected in gaze calibration file".into(),
            });
        }
        let text = std::str::from_utf8(&raw).map_err(|e| VisionEngineError::UnsafePayloadRejected {
            detail: format!("Refused: non-UTF-8 calibration file: {e}"),
        })?;
        let payload: Value = serde_json::from_str(text).map_err(|e| {
            VisionEngineError::SerializationError {
                detail: e.to_string(),
            }
        })?;
        Self::from_json_value(&payload)
    }
}

fn validate_dataset(dataset: &CalibrationDataset) -> Result<usize, VisionEngineError> {
    let n = dataset.features.len();
    if n == 0 {
        return Err(VisionEngineError::CalibrationError {
            detail: "Calibration dataset must not be empty".into(),
        });
    }
    if dataset.targets.len() != n || dataset.weights.len() != n || dataset.groups.len() != n {
        return Err(VisionEngineError::CalibrationError {
            detail: format!(
                "Mismatched dataset lengths: features={}, targets={}, weights={}, groups={}",
                n,
                dataset.targets.len(),
                dataset.weights.len(),
                dataset.groups.len()
            ),
        });
    }
    let width = dataset.features[0].len();
    if width < 2 {
        return Err(VisionEngineError::CalibrationError {
            detail: "Feature rows must have width >= 2".into(),
        });
    }
    for (i, row) in dataset.features.iter().enumerate() {
        if row.len() != width {
            return Err(VisionEngineError::CalibrationError {
                detail: format!("Feature row {i} length {} != expected {width}", row.len()),
            });
        }
        for &v in row {
            check_finite(v, "dataset.features")?;
        }
        check_finite(dataset.targets[i][0], "dataset.targets[0]")?;
        check_finite(dataset.targets[i][1], "dataset.targets[1]")?;
        let w = check_finite(dataset.weights[i], "dataset.weights")?;
        if w <= 0.0 {
            return Err(VisionEngineError::CalibrationError {
                detail: format!("dataset.weights[{i}] must be > 0, got {w}"),
            });
        }
    }
    Ok(width)
}

fn leave_one_group_out(
    dataset: &CalibrationDataset,
    unique_groups: &[String],
    columns: &[usize],
    degree: u8,
    alpha: f64,
    screen_size: [f64; 2],
    cancelled: Option<&dyn Fn() -> bool>,
) -> Result<f64, VisionEngineError> {
    let n = dataset.features.len();
    if dataset.targets.len() != n || dataset.weights.len() != n || dataset.groups.len() != n {
        return Err(VisionEngineError::CalibrationError {
            detail: "Mismatched dataset lengths in leave_one_group_out".into(),
        });
    }
    let mut group_errs = Vec::with_capacity(unique_groups.len());
    for grp in unique_groups {
        if let Some(check) = cancelled {
            if check() {
                return Err(VisionEngineError::Cancelled {
                    detail: "Calibration cancelled during leave-one-group-out CV".into(),
                });
            }
        }
        let mut tr_x = Vec::new();
        let mut tr_y = Vec::new();
        let mut tr_w = Vec::new();
        let mut te_x = Vec::new();
        let mut te_y = Vec::new();
        for i in 0..n {
            if &dataset.groups[i] == grp {
                te_x.push(dataset.features[i].clone());
                te_y.push(dataset.targets[i]);
            } else {
                tr_x.push(dataset.features[i].clone());
                tr_y.push(dataset.targets[i]);
                tr_w.push(dataset.weights[i]);
            }
        }
        let model = RidgeGazeModel::fit(
            &tr_x,
            &tr_y,
            &tr_w,
            columns,
            degree,
            alpha,
            String::new(),
            Map::new(),
        )?;
        let preds = model.predict_many(&te_x)?;
        let mean_dist = preds
            .iter()
            .zip(te_y.iter())
            .map(|(p, t)| {
                let dx = (p[0] - t[0]) * screen_size[0];
                let dy = (p[1] - t[1]) * screen_size[1];
                dx.hypot(dy)
            })
            .sum::<f64>()
            / preds.len().max(1) as f64;
        group_errs.push(mean_dist);
    }
    Ok(group_errs.iter().sum::<f64>() / group_errs.len().max(1) as f64)
}

/// 240-config leave-one-group-out CV selecting simplest model within 3% of lowest px error.
pub fn select_ridge_model(
    dataset: &CalibrationDataset,
    screen_size: [f64; 2],
    alphas: &[f64],
) -> Result<(RidgeGazeModel, f64), VisionEngineError> {
    select_ridge_model_cancellable(dataset, screen_size, alphas, None)
}

/// Cancellable variant of `select_ridge_model` matching `gaze_calibrator.py`'s `cancelled` hook.
pub fn select_ridge_model_cancellable(
    dataset: &CalibrationDataset,
    screen_size: [f64; 2],
    alphas: &[f64],
    cancelled: Option<&dyn Fn() -> bool>,
) -> Result<(RidgeGazeModel, f64), VisionEngineError> {
    check_finite(screen_size[0], "screen_size[0]")?;
    check_finite(screen_size[1], "screen_size[1]")?;
    if screen_size[0] <= 0.0 || screen_size[1] <= 0.0 {
        return Err(VisionEngineError::InvalidInput {
            field: "screen_size".into(),
            detail: "screen_size dimensions must be > 0".into(),
        });
    }
    let feat_width = validate_dataset(dataset)?;
    let unique_groups: Vec<String> = dataset
        .groups
        .iter()
        .cloned()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    if unique_groups.len() < 4 {
        return Err(VisionEngineError::CalibrationError {
            detail: "At least 4 independent calibration targets are needed".into(),
        });
    }
    let alpha_list = if alphas.is_empty() { &ALPHAS[..] } else { alphas };
    for &a in alpha_list {
        if !a.is_finite() || a <= 0.0 {
            return Err(VisionEngineError::InvalidInput {
                field: "alphas".into(),
                detail: format!("ridge alpha must be finite and > 0, got {a}"),
            });
        }
    }

    struct Candidate {
        err: f64,
        complexity: usize,
        neg_alpha: f64,
        columns: Vec<usize>,
        degree: u8,
        alpha: f64,
        label: String,
    }
    let mut candidates: Vec<Candidate> = Vec::with_capacity(240);

    for (eye_name, eye_cols) in eye_sets() {
        for (head_name, head_cols) in head_sets() {
            let mut cols = Vec::with_capacity(eye_cols.len() + head_cols.len());
            let mut valid = true;
            for name in eye_cols.iter().chain(head_cols.iter()) {
                match feature_index(name) {
                    Some(idx) if idx < feat_width => cols.push(idx),
                    _ => {
                        valid = false;
                        break;
                    }
                }
            }
            if !valid {
                continue;
            }
            for &alpha in alpha_list {
                for degree in [1u8, 2u8] {
                    if let Some(check) = cancelled {
                        if check() {
                            return Err(VisionEngineError::Cancelled {
                                detail: "Calibration cancelled before candidate fit".into(),
                            });
                        }
                    }
                    let err = leave_one_group_out(
                        dataset,
                        &unique_groups,
                        &cols,
                        degree,
                        alpha,
                        screen_size,
                        cancelled,
                    )?;
                    let complexity = cols.len() + if degree == 2 { 3 } else { 0 };
                    let kind_word = if degree == 2 { "curved" } else { "linear" };
                    let label = format!("{eye_name} + {head_name}, {kind_word}, ridge {alpha}");
                    candidates.push(Candidate {
                        err,
                        complexity,
                        neg_alpha: -alpha,
                        columns: cols.clone(),
                        degree,
                        alpha,
                        label,
                    });
                }
            }
        }
    }

    let best_err = candidates
        .iter()
        .map(|c| c.err)
        .fold(f64::INFINITY, f64::min);
    let winner = candidates
        .into_iter()
        .filter(|c| c.err <= best_err * TIE_TOLERANCE)
        .min_by(|a, b| {
            a.complexity
                .cmp(&b.complexity)
                .then_with(|| a.neg_alpha.total_cmp(&b.neg_alpha))
                .then_with(|| a.err.total_cmp(&b.err))
        })
        .ok_or_else(|| VisionEngineError::CalibrationError {
            detail: "No valid calibration candidate found".into(),
        })?;

    let deg_err = pixels_to_degrees(winner.err, screen_size[0], 345.0, 600.0);
    let mut receipt = Map::new();
    receipt.insert("sample_count".into(), json!(dataset.features.len()));
    receipt.insert("target_groups".into(), json!(unique_groups.len()));
    receipt.insert("mean_error_px".into(), json!((winner.err * 100.0).round() / 100.0));
    receipt.insert("mean_error_deg".into(), json!((deg_err * 1000.0).round() / 1000.0));
    receipt.insert(
        "screen_size".into(),
        json!(format!("{}x{}", screen_size[0] as i64, screen_size[1] as i64)),
    );
    receipt.insert("calibrator_kind".into(), json!("ridge_poly2_headpose"));
    receipt.insert("selected_config".into(), json!(winner.label));

    let model = RidgeGazeModel::fit(
        &dataset.features,
        &dataset.targets,
        &dataset.weights,
        &winner.columns,
        winner.degree,
        winner.alpha,
        winner.label,
        receipt,
    )?;
    Ok((model, winner.err))
}

/// Held-out evaluation matching live tracking (5-frame rolling median -> predict).
pub fn evaluate_frames(
    model: &RidgeGazeModel,
    frames_by_dot: &[Vec<Vec<f64>>],
    targets: &[[f64; 2]],
    screen_size: [f64; 2],
    median_window: usize,
) -> Result<Vec<f64>, VisionEngineError> {
    check_finite(screen_size[0], "screen_size[0]")?;
    check_finite(screen_size[1], "screen_size[1]")?;
    if median_window == 0 {
        return Err(VisionEngineError::InvalidInput {
            field: "median_window".into(),
            detail: "must be >= 1".into(),
        });
    }
    if frames_by_dot.len() != targets.len() {
        return Err(VisionEngineError::InvalidInput {
            field: "frames_by_dot".into(),
            detail: format!(
                "frames_by_dot len {} != targets len {}",
                frames_by_dot.len(),
                targets.len()
            ),
        });
    }
    let mut errors = Vec::with_capacity(frames_by_dot.len());
    for (dot_idx, (frames, target)) in frames_by_dot.iter().zip(targets.iter()).enumerate() {
        check_finite(target[0], "targets[0]")?;
        check_finite(target[1], "targets[1]")?;
        if frames.len() < median_window {
            return Err(VisionEngineError::CalibrationError {
                detail: format!("Need at least {median_window} verification frames per dot"),
            });
        }
        let dim = frames[0].len();
        if dim == 0 {
            return Err(VisionEngineError::CalibrationError {
                detail: format!("Dot {dot_idx} has empty feature rows"),
            });
        }
        for (row_idx, row) in frames.iter().enumerate() {
            if row.len() != dim {
                return Err(VisionEngineError::CalibrationError {
                    detail: format!(
                        "Dot {dot_idx} frame {row_idx} width {} != expected {dim}",
                        row.len()
                    ),
                });
            }
            for &v in row {
                check_finite(v, "frames_by_dot")?;
            }
        }
        let mut medians = Vec::with_capacity(frames.len() - median_window + 1);
        for end in (median_window - 1)..frames.len() {
            let start = end + 1 - median_window;
            let mut med = vec![0.0_f64; dim];
            for col in 0..dim {
                let vals: Vec<f64> = frames[start..=end].iter().map(|r| r[col]).collect();
                med[col] = median_slice(&vals);
            }
            medians.push(med);
        }
        let preds = model.predict_many(&medians)?;
        let mean_dist = preds
            .iter()
            .map(|p| {
                let dx = (p[0] - target[0]) * screen_size[0];
                let dy = (p[1] - target[1]) * screen_size[1];
                dx.hypot(dy)
            })
            .sum::<f64>()
            / preds.len().max(1) as f64;
        errors.push(mean_dist);
    }
    Ok(errors)
}

pub fn pixels_to_degrees(pixels: f64, screen_px: f64, screen_mm: f64, distance_mm: f64) -> f64 {
    let mm = pixels * screen_mm / screen_px.max(1.0);
    mm.atan2(distance_mm).to_degrees()
}
