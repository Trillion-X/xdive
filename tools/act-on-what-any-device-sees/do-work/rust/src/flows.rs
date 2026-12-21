//! Pure-Rust ports of `gestures.py`, `look-and-say-that-one.py`, `steer-a-stream.py`,
//! `teach.py`, `classify.py`, and `common.py` in `tools/act-on-what-any-device-sees`.
//!
//! Zero OpenCV, zero numpy, zero PyTorch:
//! - Pure-Rust sRGB/BGR -> OpenCV-compatible 8-bit CIE L*a*b* + 8x8 homography perspective warp
//! - Pure-Rust 3x3 least-squares affine gaze fit + bounded `VecDeque` EyeSampleBuffer
//! - Pure-Rust deliberate hand+eye hold/arm state machine
//! - Pure-Rust voice + head-turn stream steering state machine
//! - Pure-Rust CLIP cosine-softmax zero-shot label scorer + BLAKE3 model verifier + percentiles

use crate::error::{check_finite, VisionEngineError};
use crate::gaze_calibrator::{solve_linear_system_2rhs, Landmark3D};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

pub const MAX_IMAGE_DIM: usize = 8192;
pub const MAX_GRID_DIM: usize = 512;

// ---------------------------------------------------------------------------
// common.py parity: heard_all, percentiles, BLAKE3 model cache, peak_rss_mb
// ---------------------------------------------------------------------------

pub fn expand_tilde(path: impl AsRef<Path>) -> PathBuf {
    let raw = path.as_ref().to_string_lossy();
    if raw == "~" {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home);
        }
    } else if let Some(rest) = raw.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(rest);
        }
    }
    path.as_ref().to_path_buf()
}

pub fn cache_folder(cache_name: &str) -> PathBuf {
    if let Ok(env_dir) = std::env::var("MODEL_CACHE") {
        let trimmed = env_dir.trim();
        if !trimmed.is_empty() {
            return expand_tilde(trimmed);
        }
    }
    expand_tilde(format!("~/Library/Caches/{cache_name}"))
}

fn validate_safe_filename(name: &str, field: &str) -> Result<(), VisionEngineError> {
    if name.is_empty()
        || name.contains("..")
        || name.contains('/')
        || name.contains('\\')
        || name.contains('\0')
    {
        return Err(VisionEngineError::InvalidInput {
            field: field.into(),
            detail: format!("unsafe filename '{name}'"),
        });
    }
    Ok(())
}

/// Atomic `.partial` + BLAKE3 verified cache helper matching `common.py::model_file`.
pub fn model_file_cached<F>(
    cache_dir: impl AsRef<Path>,
    filename: &str,
    expected_blake3: &str,
    fetch_bytes: F,
) -> Result<PathBuf, VisionEngineError>
where
    F: FnOnce() -> Result<Vec<u8>, VisionEngineError>,
{
    validate_safe_filename(filename, "filename")?;
    let dir = expand_tilde(cache_dir);
    let target = dir.join(filename);
    if target.exists() {
        let existing = fs::read(&target).map_err(|e| VisionEngineError::IoError {
            path: target.display().to_string(),
            detail: e.to_string(),
        })?;
        if verify_model_blake3(&existing, expected_blake3).is_ok() {
            return Ok(target);
        }
    }
    fs::create_dir_all(&dir).map_err(|e| VisionEngineError::IoError {
        path: dir.display().to_string(),
        detail: e.to_string(),
    })?;
    let bytes = fetch_bytes()?;
    let partial = dir.join(format!("{filename}.partial"));
    fs::write(&partial, &bytes).map_err(|e| VisionEngineError::IoError {
        path: partial.display().to_string(),
        detail: e.to_string(),
    })?;
    if let Err(err) = verify_model_blake3(&bytes, expected_blake3) {
        let _ = fs::remove_file(&partial);
        return Err(err);
    }
    fs::rename(&partial, &target).map_err(|e| VisionEngineError::IoError {
        path: target.display().to_string(),
        detail: e.to_string(),
    })?;
    Ok(target)
}

/// Current process RSS in MiB (safe subprocess query, zero unsafe FFI struct layout assumptions).
pub fn peak_rss_mb() -> f64 {
    let pid = std::process::id().to_string();
    let Ok(out) = Command::new("ps").args(["-o", "rss=", "-p", &pid]).output() else {
        return 0.0;
    };
    if !out.status.success() {
        return 0.0;
    }
    let kb: f64 = String::from_utf8_lossy(&out.stdout)
        .trim()
        .parse()
        .unwrap_or(0.0);
    ((kb / 1024.0) * 100.0).round() / 100.0
}

/// True when every phrase is heard as adjacent lowercase words in `said`.
pub fn heard_all(said: &[String], phrases: &[String]) -> bool {
    let lower_said: Vec<String> = said
        .iter()
        .map(|w| w.trim_matches(|c: char| ".,!?".contains(c)).to_lowercase())
        .filter(|w| !w.is_empty())
        .collect();
    for phrase in phrases {
        let words: Vec<String> = phrase
            .to_lowercase()
            .split_whitespace()
            .map(|s| s.to_string())
            .collect();
        let n = words.len();
        if n == 0 {
            continue;
        }
        if lower_said.len() < n || !lower_said.windows(n).any(|w| w == words.as_slice()) {
            return false;
        }
    }
    true
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub struct Percentiles {
    pub p50: f64,
    pub p95: f64,
}

pub fn percentiles(values: &[f64]) -> Option<Percentiles> {
    let mut ordered: Vec<f64> = values.iter().copied().filter(|v| v.is_finite()).collect();
    if ordered.is_empty() {
        return None;
    }
    ordered.sort_by(|a, b| a.total_cmp(b));
    let n = ordered.len();
    let med = if n % 2 == 1 {
        ordered[n / 2]
    } else {
        (ordered[n / 2 - 1] + ordered[n / 2]) * 0.5
    };
    let p95_idx = ((0.95 * n as f64) as usize).min(n - 1);
    Some(Percentiles {
        p50: (med * 10.0).round() / 10.0,
        p95: (ordered[p95_idx] * 10.0).round() / 10.0,
    })
}

pub fn verify_model_blake3(bytes: &[u8], expected_hex: &str) -> Result<String, VisionEngineError> {
    let actual = blake3::hash(bytes).to_hex().to_string();
    if actual.eq_ignore_ascii_case(expected_hex.trim()) {
        Ok(actual)
    } else {
        Err(VisionEngineError::HashMismatch {
            expected: expected_hex.to_string(),
            actual,
        })
    }
}

// ---------------------------------------------------------------------------
// gestures.py parity: gaze_of, hand_to_read, DeliberateGestureEngine
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EyePointIndices {
    pub inner: usize,
    pub outer: usize,
    pub top: usize,
    pub bottom: usize,
    pub iris: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DeliberateRule {
    pub gesture: String,
    pub action: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GestureSettings {
    pub deliberate: Vec<DeliberateRule>,
    #[serde(default = "default_min_score")]
    pub min_score: f64,
    #[serde(default = "default_hold_frames")]
    pub hold_frames: usize,
    #[serde(default = "default_true")]
    pub look_at_screen: bool,
    #[serde(default = "default_true")]
    pub mirror: bool,
    #[serde(default = "default_fingertip_point")]
    pub fingertip_point: usize,
    #[serde(default = "default_gaze_edge")]
    pub gaze_edge: f64,
    #[serde(default = "default_eye_points")]
    pub eye_points: HashMap<String, EyePointIndices>,
    #[serde(default = "default_screen_size")]
    pub screen: ScreenSize,
}

fn default_min_score() -> f64 {
    0.7
}
fn default_hold_frames() -> usize {
    4
}
fn default_true() -> bool {
    true
}
fn default_fingertip_point() -> usize {
    8
}
fn default_gaze_edge() -> f64 {
    0.3
}
fn default_eye_points() -> HashMap<String, EyePointIndices> {
    let mut m = HashMap::new();
    m.insert(
        "left".into(),
        EyePointIndices {
            inner: 133,
            outer: 33,
            top: 159,
            bottom: 145,
            iris: 468,
        },
    );
    m.insert(
        "right".into(),
        EyePointIndices {
            inner: 362,
            outer: 263,
            top: 386,
            bottom: 374,
            iris: 473,
        },
    );
    m
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct ScreenSize {
    pub width: f64,
    pub height: f64,
}

fn default_screen_size() -> ScreenSize {
    ScreenSize {
        width: 1728.0,
        height: 1117.0,
    }
}

impl Default for GestureSettings {
    fn default() -> Self {
        Self {
            deliberate: vec![DeliberateRule {
                gesture: "Pointing_Up".into(),
                action: "click".into(),
            }],
            min_score: default_min_score(),
            hold_frames: default_hold_frames(),
            look_at_screen: true,
            mirror: true,
            fingertip_point: default_fingertip_point(),
            gaze_edge: default_gaze_edge(),
            eye_points: default_eye_points(),
            screen: default_screen_size(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SimpleGazeReading {
    pub across: String,
    pub down: String,
    pub x: f64,
    pub y: f64,
    pub on_screen: bool,
}

/// Exact port of `gestures.py::gaze_of`.
pub fn gaze_of(
    face: &[Landmark3D],
    settings: &GestureSettings,
) -> Result<Option<SimpleGazeReading>, VisionEngineError> {
    let mut xs = Vec::new();
    let mut ys = Vec::new();
    for eye_key in ["left", "right"] {
        let Some(m) = settings.eye_points.get(eye_key) else {
            continue;
        };
        let max_idx = m.inner.max(m.outer).max(m.top).max(m.bottom).max(m.iris);
        if face.len() <= max_idx {
            return Ok(None);
        }
        let inner = face[m.inner];
        let outer = face[m.outer];
        let top = face[m.top];
        let bottom = face[m.bottom];
        let iris = face[m.iris];
        let left = inner.x.min(outer.x);
        let right = inner.x.max(outer.x);
        let dx = if (right - left).abs() > 1e-9 { right - left } else { 1e-6 };
        let dy = if (bottom.y - top.y).abs() > 1e-9 {
            bottom.y - top.y
        } else {
            1e-6
        };
        xs.push((iris.x - left) / dx);
        ys.push((iris.y - top.y) / dy);
    }
    if xs.is_empty() {
        return Ok(None);
    }
    let x = xs.iter().sum::<f64>() / xs.len() as f64;
    let y = ys.iter().sum::<f64>() / ys.len() as f64;
    check_finite(x, "gaze_x")?;
    check_finite(y, "gaze_y")?;
    let edge = settings.gaze_edge;
    let across = if x < edge {
        "left"
    } else if x > 1.0 - edge {
        "right"
    } else {
        "centre"
    };
    let down = if y < edge {
        "up"
    } else if y > 1.0 - edge {
        "down"
    } else {
        "centre"
    };
    Ok(Some(SimpleGazeReading {
        across: across.into(),
        down: down.into(),
        x: (x * 1000.0).round() / 1000.0,
        y: (y * 1000.0).round() / 1000.0,
        on_screen: across == "centre" && down != "up",
    }))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DetectedHandGesture {
    pub category_name: String,
    pub score: f64,
    pub fingertip: [f64; 2], // normalized [x, y]
}

/// Exact port of `gestures.py::hand_to_read`, filtering out non-finite scores safely.
pub fn hand_to_read(
    hands: &[DetectedHandGesture],
    deliberate: &HashMap<String, String>,
) -> Option<(String, f64, usize)> {
    hands
        .iter()
        .enumerate()
        .filter(|(_, h)| h.score.is_finite() && h.fingertip[0].is_finite() && h.fingertip[1].is_finite())
        .max_by(|(_, a), (_, b)| {
            let da = deliberate.contains_key(&a.category_name);
            let db = deliberate.contains_key(&b.category_name);
            da.cmp(&db).then_with(|| a.score.total_cmp(&b.score))
        })
        .map(|(i, h)| (h.category_name.clone(), h.score, i))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GestureActionEvent {
    pub device: String,
    pub gesture: String,
    pub score: f64,
    pub gaze: Option<SimpleGazeReading>,
    pub action: String,
    pub app: String,
    pub target_x: i64,
    pub target_y: i64,
    pub dry_run: bool,
    pub taken_ms: i64,
    pub decided_ms: i64,
    pub frame_to_decision_ms: i64,
}

pub struct DeliberateGestureEngine {
    settings: GestureSettings,
    deliberate_map: HashMap<String, String>,
    held: HashMap<String, usize>,
    armed: HashMap<String, bool>,
    last_stamp: HashMap<String, i64>,
    pub gestures_seen: BTreeMap<String, u64>,
    pub gaze_seen: BTreeMap<String, u64>,
    pub frames_seen: u64,
}

impl DeliberateGestureEngine {
    pub fn new(settings: GestureSettings) -> Self {
        let deliberate_map = settings
            .deliberate
            .iter()
            .map(|r| (r.gesture.clone(), r.action.clone()))
            .collect();
        Self {
            settings,
            deliberate_map,
            held: HashMap::new(),
            armed: HashMap::new(),
            last_stamp: HashMap::new(),
            gestures_seen: BTreeMap::new(),
            gaze_seen: BTreeMap::new(),
            frames_seen: 0,
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn process_frame(
        &mut self,
        device: &str,
        taken_ms: i64,
        decided_ms: i64,
        app: &str,
        dry_run: bool,
        hands: &[DetectedHandGesture],
        gaze: Option<SimpleGazeReading>,
    ) -> Result<Option<GestureActionEvent>, VisionEngineError> {
        for h in hands {
            check_finite(h.score, "hand.score")?;
            check_finite(h.fingertip[0], "hand.fingertip[0]")?;
            check_finite(h.fingertip[1], "hand.fingertip[1]")?;
        }
        if let Some(ref g) = gaze {
            check_finite(g.x, "gaze.x")?;
            check_finite(g.y, "gaze.y")?;
        }
        if let Some(&prev) = self.last_stamp.get(device) {
            if taken_ms <= prev {
                return Ok(None);
            }
        }
        self.last_stamp.insert(device.to_string(), taken_ms);
        self.frames_seen += 1;

        if let Some(ref g) = gaze {
            let key = format!("{}-{}", g.across, g.down);
            *self.gaze_seen.entry(key).or_insert(0) += 1;
        }

        let (name, score, tip) = match hand_to_read(hands, &self.deliberate_map) {
            Some((n, sc, idx)) => (Some(n), sc, Some(hands[idx].fingertip)),
            None => (None, 0.0, None),
        };

        if let Some(ref n) = name {
            if score >= self.settings.min_score {
                *self.gestures_seen.entry(n.clone()).or_insert(0) += 1;
            }
        }

        let rule_action = name
            .as_ref()
            .and_then(|n| self.deliberate_map.get(n))
            .cloned();
        let looking = gaze.as_ref().map(|g| g.on_screen).unwrap_or(false);

        if rule_action.is_some()
            && score >= self.settings.min_score
            && (looking || !self.settings.look_at_screen)
        {
            *self.held.entry(device.to_string()).or_insert(0) += 1;
        } else {
            self.held.insert(device.to_string(), 0);
            if rule_action.is_none() {
                self.armed.insert(device.to_string(), true);
            }
        }

        let held_count = *self.held.get(device).unwrap_or(&0);
        let is_armed = *self.armed.get(device).unwrap_or(&true);
        if let (Some(action), Some(n), Some(ft)) = (rule_action, name, tip) {
            if held_count >= self.settings.hold_frames && is_armed {
                self.armed.insert(device.to_string(), false);
                let raw_x = if self.settings.mirror {
                    1.0 - ft[0]
                } else {
                    ft[0]
                };
                let x = (raw_x.clamp(0.0, 1.0) * self.settings.screen.width).round() as i64;
                let y = (ft[1].clamp(0.0, 1.0) * self.settings.screen.height).round() as i64;
                return Ok(Some(GestureActionEvent {
                    device: device.to_string(),
                    gesture: n,
                    score: (score * 1000.0).round() / 1000.0,
                    gaze,
                    action,
                    app: app.to_string(),
                    target_x: x,
                    target_y: y,
                    dry_run,
                    taken_ms,
                    decided_ms,
                    frame_to_decision_ms: decided_ms - taken_ms,
                }));
            }
        }
        Ok(None)
    }
}

// ---------------------------------------------------------------------------
// look-and-say-that-one.py parity: AffineGazeFit, EyeSampleBuffer, element_under, decide_that_one
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub struct DisplayRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl DisplayRect {
    pub fn contains(&self, pt: [f64; 2]) -> bool {
        pt[0] >= self.x
            && pt[0] <= self.x + self.width
            && pt[1] >= self.y
            && pt[1] <= self.y + self.height
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScreenElement {
    #[serde(default)]
    pub source: Option<String>,
    #[serde(default)]
    pub role: Option<String>,
    #[serde(default)]
    pub label: Option<String>,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// Smallest element whose center-based box holds `point`.
pub fn element_under(elements: &[ScreenElement], point: [f64; 2]) -> Option<ScreenElement> {
    elements
        .iter()
        .filter(|e| {
            e.width > 0.0
                && e.height > 0.0
                && (point[0] - e.x).abs() <= e.width * 0.5
                && (point[1] - e.y).abs() <= e.height * 0.5
        })
        .min_by(|a, b| (a.width * a.height).total_cmp(&(b.width * b.height)))
        .cloned()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CalibrationMark {
    pub name: String,
    pub gx: f64,
    pub gy: f64,
    pub sx: f64,
    pub sy: f64,
    pub samples: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AffineGazeFit {
    pub x: [f64; 3],
    pub y: [f64; 3],
    pub display: DisplayRect,
    pub marks: Vec<CalibrationMark>,
    pub mean_error_points: f64,
}

impl AffineGazeFit {
    pub fn fit(marks: Vec<CalibrationMark>, display: DisplayRect) -> Result<Self, VisionEngineError> {
        if marks.len() < 3 {
            return Err(VisionEngineError::CalibrationError {
                detail: "Affine gaze calibration requires at least 3 marks".into(),
            });
        }
        let mut ata = vec![vec![0.0_f64; 3]; 3];
        let mut aty = vec![[0.0_f64; 2]; 3];
        for m in &marks {
            check_finite(m.gx, "mark.gx")?;
            check_finite(m.gy, "mark.gy")?;
            check_finite(m.sx, "mark.sx")?;
            check_finite(m.sy, "mark.sy")?;
            let row = [m.gx, m.gy, 1.0];
            for r in 0..3 {
                aty[r][0] += row[r] * m.sx;
                aty[r][1] += row[r] * m.sy;
                for c in 0..3 {
                    ata[r][c] += row[r] * row[c];
                }
            }
        }
        let sol = solve_linear_system_2rhs(&ata, &aty)?;
        let cx = [sol[0][0], sol[1][0], sol[2][0]];
        let cy = [sol[0][1], sol[1][1], sol[2][1]];
        let mut fit = Self {
            x: cx,
            y: cy,
            display,
            marks: Vec::new(),
            mean_error_points: 0.0,
        };
        let err_sum: f64 = marks
            .iter()
            .map(|m| {
                let p = fit.to_screen(m.gx, m.gy);
                (p[0] - m.sx).hypot(p[1] - m.sy)
            })
            .sum();
        fit.mean_error_points = ((err_sum / marks.len() as f64) * 10.0).round() / 10.0;
        fit.marks = marks;
        Ok(fit)
    }

    pub fn to_screen(&self, gx: f64, gy: f64) -> [f64; 2] {
        [
            self.x[0] * gx + self.x[1] * gy + self.x[2],
            self.y[0] * gx + self.y[1] * gy + self.y[2],
        ]
    }

    pub fn matches_display(&self, display: &DisplayRect) -> bool {
        self.display == *display
    }

    pub fn save_calibration(&self, path: impl AsRef<Path>) -> Result<PathBuf, VisionEngineError> {
        let target = expand_tilde(path);
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent).map_err(|e| VisionEngineError::IoError {
                path: parent.display().to_string(),
                detail: e.to_string(),
            })?;
        }
        let body = serde_json::to_string_pretty(self).map_err(|e| {
            VisionEngineError::SerializationError {
                detail: e.to_string(),
            }
        })?;
        let tmp = target.with_extension("json.tmp");
        fs::write(&tmp, format!("{body}\n")).map_err(|e| VisionEngineError::IoError {
            path: tmp.display().to_string(),
            detail: e.to_string(),
        })?;
        fs::rename(&tmp, &target).map_err(|e| VisionEngineError::IoError {
            path: target.display().to_string(),
            detail: e.to_string(),
        })?;
        Ok(target)
    }
}

/// Load a saved affine gaze calibration from disk if it exists and matches `display`.
pub fn saved_calibration(
    path: impl AsRef<Path>,
    display: &DisplayRect,
) -> Result<Option<AffineGazeFit>, VisionEngineError> {
    let target = expand_tilde(path);
    if !target.exists() {
        return Ok(None);
    }
    let raw = fs::read_to_string(&target).map_err(|e| VisionEngineError::IoError {
        path: target.display().to_string(),
        detail: e.to_string(),
    })?;
    let fit: AffineGazeFit =
        serde_json::from_str(&raw).map_err(|e| VisionEngineError::SerializationError {
            detail: e.to_string(),
        })?;
    if !fit.matches_display(display) {
        return Ok(None);
    }
    Ok(Some(fit))
}

/// Pattern 30: Bounded `VecDeque` gaze sample buffer (default capacity 400, matching `look-and-say-that-one.py`).
pub struct EyeSampleBuffer {
    samples: VecDeque<(f64, f64, f64)>,
    capacity: usize,
}

impl EyeSampleBuffer {
    pub fn new(capacity: usize) -> Self {
        Self {
            samples: VecDeque::with_capacity(capacity.max(1)),
            capacity: capacity.max(1),
        }
    }

    pub fn push(&mut self, ts_ms: f64, gx: f64, gy: f64) -> Result<(), VisionEngineError> {
        check_finite(ts_ms, "ts_ms")?;
        check_finite(gx, "gx")?;
        check_finite(gy, "gy")?;
        if self.samples.len() >= self.capacity {
            self.samples.pop_front();
        }
        self.samples.push_back((ts_ms, gx, gy));
        Ok(())
    }

    pub fn ratio_between(&self, start_ms: f64, end_ms: f64) -> Option<(f64, f64, usize)> {
        let mut xs = Vec::new();
        let mut ys = Vec::new();
        for &(t, gx, gy) in &self.samples {
            if t >= start_ms && t <= end_ms {
                xs.push(gx);
                ys.push(gy);
            }
        }
        if xs.is_empty() {
            return None;
        }
        xs.sort_by(|a, b| a.total_cmp(b));
        ys.sort_by(|a, b| a.total_cmp(b));
        let n = xs.len();
        let med = |v: &[f64]| {
            if n % 2 == 1 {
                v[n / 2]
            } else {
                (v[n / 2 - 1] + v[n / 2]) * 0.5
            }
        };
        Some((med(&xs), med(&ys), n))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ThatOneDecision {
    pub said: String,
    pub gaze_point: Option<[f64; 2]>,
    pub app: Option<String>,
    pub target: Option<ScreenElement>,
    pub why: Option<String>,
}

#[allow(clippy::too_many_arguments)]
pub fn decide_that_one(
    heard: &str,
    sound_ended_ms: f64,
    buffer: &EyeSampleBuffer,
    fit: &AffineGazeFit,
    display: &DisplayRect,
    elements: &[ScreenElement],
    app_name: Option<String>,
    gaze_window_ms: f64,
) -> ThatOneDecision {
    if !sound_ended_ms.is_finite() || !gaze_window_ms.is_finite() || gaze_window_ms < 0.0 {
        return ThatOneDecision {
            said: heard.to_string(),
            gaze_point: None,
            app: app_name,
            target: None,
            why: Some("invalid gaze window or timestamp".into()),
        };
    }
    let Some((gx, gy, _)) = buffer.ratio_between(sound_ended_ms - gaze_window_ms, sound_ended_ms)
    else {
        return ThatOneDecision {
            said: heard.to_string(),
            gaze_point: None,
            app: app_name,
            target: None,
            why: Some("no gaze was measured in the window of the words".into()),
        };
    };
    let pt = fit.to_screen(gx, gy);
    let rounded = [(pt[0] * 10.0).round() / 10.0, (pt[1] * 10.0).round() / 10.0];
    if !display.contains(pt) {
        return ThatOneDecision {
            said: heard.to_string(),
            gaze_point: Some(rounded),
            app: app_name,
            target: None,
            why: Some("the eyes were not on the screen".into()),
        };
    }
    let hit = element_under(elements, pt);
    let why = if hit.is_none() {
        Some("no element is under the gaze point".into())
    } else {
        None
    };
    ThatOneDecision {
        said: heard.to_string(),
        gaze_point: Some(rounded),
        app: app_name,
        target: hit,
        why,
    }
}

// ---------------------------------------------------------------------------
// steer-a-stream.py parity: head_turn_degrees & StreamSteerController
// ---------------------------------------------------------------------------

/// Degrees the head is turned (negative: picture's left), from nose (1) vs cheeks (234, 454).
pub fn head_turn_degrees(face: &[Landmark3D]) -> Result<Option<f64>, VisionEngineError> {
    if face.len() <= 454 {
        return Ok(None);
    }
    let nose = face[1];
    let left = face[234];
    let right = face[454];
    let span = if (right.x - left.x).abs() > 1e-9 {
        right.x - left.x
    } else {
        1e-6
    };
    let ratio = (((nose.x - left.x) / span) - 0.5) * 2.0;
    check_finite(ratio, "head_turn_ratio")?;
    Ok(Some(ratio.clamp(-1.0, 1.0).asin().to_degrees()))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SteerCommandRule {
    pub words: Vec<String>,
    pub command: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SteerDeviceSpec {
    pub id: String,
    #[serde(default)]
    pub words: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SteerEvent {
    pub command: String,
    pub device: Option<String>,
    pub by: String, // open string ("words" | "head" | custom)
    pub heard: Option<String>,
    pub turn_degrees: Option<f64>,
    pub showing: String,
    pub live: bool,
    pub command_to_change_ms: f64,
}

pub struct StreamSteerController {
    device_ids: Vec<String>,
    device_words: HashMap<String, Vec<String>>,
    commands: Vec<SteerCommandRule>,
    turns: HashMap<String, String>, // open direction -> device_id (Pattern 81)
    turn_degrees: f64,
    hold_frames: usize,
    dedup_window_s: f64,
    pub showing: String,
    pub live: bool,
    last_voice_cmd: HashMap<(String, Option<String>), f64>,
    held_sides: HashMap<String, usize>,
    part_count: usize,
    to_template: String,
    pub parts: Vec<String>,
}

impl StreamSteerController {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        devices: Vec<SteerDeviceSpec>,
        commands: Vec<SteerCommandRule>,
        turns: HashMap<String, String>,
        turn_degrees: f64,
        hold_frames: usize,
        heard_seconds: f64,
        overlap_seconds: f64,
        start_live: bool,
        to_template: String,
    ) -> Result<Self, VisionEngineError> {
        if devices.is_empty() {
            return Err(VisionEngineError::InvalidInput {
                field: "devices".into(),
                detail: "steer controller requires at least one device".into(),
            });
        }
        check_finite(turn_degrees, "turn_degrees")?;
        check_finite(heard_seconds, "heard_seconds")?;
        check_finite(overlap_seconds, "overlap_seconds")?;
        if turn_degrees <= 0.0 || hold_frames == 0 {
            return Err(VisionEngineError::InvalidInput {
                field: "turn_degrees".into(),
                detail: "turn_degrees must be > 0 and hold_frames >= 1".into(),
            });
        }
        let device_ids: Vec<String> = devices.iter().map(|d| d.id.clone()).collect();
        let showing = device_ids[0].clone();
        let device_words = devices
            .into_iter()
            .map(|d| (d.id, d.words.into_iter().map(|w| w.to_lowercase()).collect()))
            .collect();
        Ok(Self {
            device_ids,
            device_words,
            commands,
            turns,
            turn_degrees,
            hold_frames,
            dedup_window_s: heard_seconds + overlap_seconds,
            showing,
            live: start_live,
            last_voice_cmd: HashMap::new(),
            held_sides: HashMap::new(),
            part_count: 0,
            to_template,
            parts: Vec::new(),
        })
    }

    fn apply_command(&mut self, command: &str, device: Option<&str>) {
        match command {
            "start" => {
                if !self.live {
                    self.live = true;
                    self.part_count += 1;
                    self.parts
                        .push(self.to_template.replace("{part}", &self.part_count.to_string()));
                }
            }
            "stop" => {
                self.live = false;
            }
            "switch" => {
                if let Some(d) = device {
                    if self.device_ids.iter().any(|id| id == d) {
                        self.showing = d.to_string();
                    }
                }
            }
            _ => {}
        }
    }

    pub fn on_heard_text(
        &mut self,
        text: &str,
        sound_ended_s: f64,
        now_ms: f64,
    ) -> Result<Option<SteerEvent>, VisionEngineError> {
        check_finite(sound_ended_s, "sound_ended_s")?;
        check_finite(now_ms, "now_ms")?;
        let said: Vec<String> = text
            .to_lowercase()
            .split_whitespace()
            .map(|w| w.trim_matches(|c: char| ".,!?".contains(c)).to_string())
            .filter(|w| !w.is_empty())
            .collect();
        for rule in &self.commands {
            if heard_all(&said, &rule.words) {
                let device = self
                    .device_words
                    .iter()
                    .find(|(_, names)| {
                        !names.is_empty() && names.iter().any(|n| said.iter().any(|s| s == n))
                    })
                    .map(|(id, _)| id.clone());
                let key = (rule.command.clone(), device.clone());
                if let Some(&prev) = self.last_voice_cmd.get(&key) {
                    if sound_ended_s - prev < self.dedup_window_s {
                        return Ok(None);
                    }
                }
                self.last_voice_cmd.insert(key, sound_ended_s);
                let cmd = rule.command.clone();
                self.apply_command(&cmd, device.as_deref());
                return Ok(Some(SteerEvent {
                    command: cmd,
                    device,
                    by: "words".into(),
                    heard: Some(text.trim().to_lowercase()),
                    turn_degrees: None,
                    showing: self.showing.clone(),
                    live: self.live,
                    command_to_change_ms: (now_ms - sound_ended_s * 1000.0).max(0.0),
                }));
            }
        }
        Ok(None)
    }

    pub fn on_head_turn_deg(
        &mut self,
        turn_deg: f64,
        seen_ms: f64,
        now_ms: f64,
    ) -> Result<Option<SteerEvent>, VisionEngineError> {
        check_finite(turn_deg, "turn_deg")?;
        check_finite(seen_ms, "seen_ms")?;
        check_finite(now_ms, "now_ms")?;
        let side: Option<&str> = if turn_deg < -self.turn_degrees {
            Some("left")
        } else if turn_deg > self.turn_degrees {
            Some("right")
        } else {
            None
        };
        for s in ["left", "right"] {
            if side == Some(s) {
                *self.held_sides.entry(s.into()).or_insert(0) += 1;
            } else {
                self.held_sides.insert(s.into(), 0);
            }
        }
        if let Some(s) = side {
            if self.held_sides.get(s).copied().unwrap_or(0) == self.hold_frames {
                if let Some(target_dev) = self.turns.get(s).cloned() {
                    self.apply_command("switch", Some(&target_dev));
                    return Ok(Some(SteerEvent {
                        command: "switch".into(),
                        device: Some(target_dev),
                        by: "head".into(),
                        heard: None,
                        turn_degrees: Some((turn_deg * 10.0).round() / 10.0),
                        showing: self.showing.clone(),
                        live: self.live,
                        command_to_change_ms: (now_ms - seen_ms).max(0.0),
                    }));
                }
            }
        }
        Ok(None)
    }

    pub fn spawn_pipe_encoder(
        &self,
        encoder_template: &[String],
        width: usize,
        height: usize,
        to_override: Option<&str>,
    ) -> Result<StreamPipeEncoder, VisionEngineError> {
        let target = to_override.map(|s| s.to_string()).unwrap_or_else(|| {
            let part = self.part_count.max(1);
            self.to_template.replace("{part}", &part.to_string())
        });
        StreamPipeEncoder::spawn(encoder_template, width, height, &target)
    }
}

/// Real `ffmpeg` subprocess rawvideo BGR24 pipe encoder matching `steer-a-stream.py::Encoder`.
pub struct StreamPipeEncoder {
    child: Option<Child>,
    width: usize,
    height: usize,
    frames_written: u64,
}

impl StreamPipeEncoder {
    pub fn spawn(
        encoder_template: &[String],
        width: usize,
        height: usize,
        to_target: &str,
    ) -> Result<Self, VisionEngineError> {
        if encoder_template.is_empty() {
            return Err(VisionEngineError::InvalidConfig {
                field: "steer.encoder".into(),
                detail: "encoder command template must not be empty".into(),
            });
        }
        if width == 0 || height == 0 || width > MAX_IMAGE_DIM || height > MAX_IMAGE_DIM {
            return Err(VisionEngineError::InvalidInput {
                field: "encoder_size".into(),
                detail: format!("invalid encoder dimensions {width}x{height}"),
            });
        }
        let size_arg = format!("{width}x{height}");
        let mut args: Vec<String> = encoder_template
            .iter()
            .map(|a| a.replace("{size}", &size_arg).replace("{to}", to_target))
            .collect();
        let program = args.remove(0);
        let child = Command::new(&program)
            .args(&args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| VisionEngineError::IoError {
                path: program,
                detail: format!("failed to spawn stream encoder: {e}"),
            })?;
        Ok(Self {
            child: Some(child),
            width,
            height,
            frames_written: 0,
        })
    }

    pub fn write_bgr_frame(
        &mut self,
        bgr: &[u8],
        src_w: usize,
        src_h: usize,
    ) -> Result<(), VisionEngineError> {
        let expected_src = src_w
            .checked_mul(src_h)
            .and_then(|n| n.checked_mul(3))
            .ok_or_else(|| VisionEngineError::InvalidInput {
                field: "frame".into(),
                detail: "frame dimension overflow".into(),
            })?;
        if bgr.len() < expected_src {
            return Err(VisionEngineError::InvalidInput {
                field: "frame".into(),
                detail: "frame buffer shorter than src_w * src_h * 3".into(),
            });
        }
        let payload = if src_w == self.width && src_h == self.height {
            bgr[..expected_src].to_vec()
        } else {
            straighten_bgr(bgr, src_w, src_h, None, self.width, self.height)?
        };
        let child = self.child.as_mut().ok_or_else(|| VisionEngineError::InvalidStateTransition {
            from: "stopped".into(),
            to: "writing".into(),
            reason: "stream encoder already stopped".into(),
        })?;
        let stdin = child.stdin.as_mut().ok_or_else(|| VisionEngineError::IoError {
            path: "encoder_stdin".into(),
            detail: "encoder stdin pipe unavailable".into(),
        })?;
        stdin
            .write_all(&payload)
            .map_err(|e| VisionEngineError::IoError {
                path: "encoder_stdin".into(),
                detail: e.to_string(),
            })?;
        self.frames_written += 1;
        Ok(())
    }

    pub fn frames_written(&self) -> u64 {
        self.frames_written
    }

    pub fn stop(&mut self) -> Result<i32, VisionEngineError> {
        let Some(mut child) = self.child.take() else {
            return Ok(0);
        };
        drop(child.stdin.take());
        let status = child.wait().map_err(|e| VisionEngineError::IoError {
            path: "encoder_wait".into(),
            detail: e.to_string(),
        })?;
        Ok(status.code().unwrap_or(-1))
    }
}

impl Drop for StreamPipeEncoder {
    fn drop(&mut self) {
        let _ = self.stop();
    }
}

// ---------------------------------------------------------------------------
// teach.py parity: Pure-Rust BGR->CIE Lab (OpenCV 8-bit scale), 8x8 Homography Warp & TeachSession
// ---------------------------------------------------------------------------

/// Convert one BGR pixel `(b, g, r)` in `0..=255` to OpenCV-scaled CIE L*a*b* (`[0..255, 0..255, 0..255]`).
pub fn bgr_to_cv_lab(b: u8, g: u8, r: u8) -> [f64; 3] {
    let srgb_to_linear = |u: u8| -> f64 {
        let c = u as f64 / 255.0;
        if c <= 0.04045 {
            c / 12.92
        } else {
            ((c + 0.055) / 1.055).powf(2.4)
        }
    };
    let rl = srgb_to_linear(r);
    let gl = srgb_to_linear(g);
    let bl = srgb_to_linear(b);

    // D65 sRGB -> XYZ
    let x = (0.412453 * rl + 0.357580 * gl + 0.180423 * bl) / 0.950456;
    let y = 0.212671 * rl + 0.715160 * gl + 0.072169 * bl;
    let z = (0.019334 * rl + 0.119193 * gl + 0.950227 * bl) / 1.088754;

    let f = |t: f64| -> f64 {
        if t > 0.008856 {
            t.cbrt()
        } else {
            7.787 * t + 16.0 / 116.0
        }
    };
    let fx = f(x);
    let fy = f(y);
    let fz = f(z);

    let l_star = if y > 0.008856 {
        116.0 * fy - 16.0
    } else {
        903.3 * y
    };
    let a_star = 500.0 * (fx - fy);
    let b_star = 200.0 * (fy - fz);

    // Match cv2.COLOR_BGR2LAB 8-bit scaling: L*255/100, a+128, b+128
    [
        (l_star * 255.0 / 100.0).clamp(0.0, 255.0),
        (a_star + 128.0).clamp(0.0, 255.0),
        (b_star + 128.0).clamp(0.0, 255.0),
    ]
}

/// Solve 3x3 homography mapping 4 source points -> 4 destination points (via 8x8 Gaussian elimination).
pub fn compute_homography(src: [[f64; 2]; 4], dst: [[f64; 2]; 4]) -> Result<[f64; 9], VisionEngineError> {
    let mut a = [[0.0_f64; 9]; 8];
    for i in 0..4 {
        let x = check_finite(src[i][0], "src_x")?;
        let y = check_finite(src[i][1], "src_y")?;
        let u = check_finite(dst[i][0], "dst_x")?;
        let v = check_finite(dst[i][1], "dst_y")?;
        a[2 * i] = [x, y, 1.0, 0.0, 0.0, 0.0, -u * x, -u * y, u];
        a[2 * i + 1] = [0.0, 0.0, 0.0, x, y, 1.0, -v * x, -v * y, v];
    }
    for col in 0..8 {
        let mut piv = col;
        let mut max_v = a[col][col].abs();
        for r in (col + 1)..8 {
            if a[r][col].abs() > max_v {
                max_v = a[r][col].abs();
                piv = r;
            }
        }
        if max_v < 1e-12 || !max_v.is_finite() {
            return Err(VisionEngineError::LinearAlgebraError {
                detail: "degenerate quadrilateral for perspective transform".into(),
            });
        }
        a.swap(col, piv);
        let d = a[col][col];
        for r in (col + 1)..8 {
            let f = a[r][col] / d;
            for c in col..9 {
                a[r][c] -= f * a[col][c];
            }
        }
    }
    let mut h = [0.0_f64; 9];
    h[8] = 1.0;
    for i in (0..8).rev() {
        let mut s = a[i][8];
        for k in (i + 1)..8 {
            s -= a[i][k] * h[k];
        }
        h[i] = s / a[i][i];
    }
    Ok(h)
}

/// Pure-Rust perspective warp / resize of packed BGR24 image onto `(out_w, out_h)`.
pub fn straighten_bgr(
    src_bgr: &[u8],
    src_w: usize,
    src_h: usize,
    corners: Option<[[f64; 2]; 4]>,
    out_w: usize,
    out_h: usize,
) -> Result<Vec<u8>, VisionEngineError> {
    if src_w == 0
        || src_h == 0
        || out_w == 0
        || out_h == 0
        || src_w > MAX_IMAGE_DIM
        || src_h > MAX_IMAGE_DIM
        || out_w > MAX_IMAGE_DIM
        || out_h > MAX_IMAGE_DIM
    {
        return Err(VisionEngineError::InvalidInput {
            field: "image".into(),
            detail: format!(
                "BGR24 dimensions must be in 1..={MAX_IMAGE_DIM}, got src={src_w}x{src_h} out={out_w}x{out_h}"
            ),
        });
    }
    let src_needed = src_w
        .checked_mul(src_h)
        .and_then(|n| n.checked_mul(3))
        .ok_or_else(|| VisionEngineError::InvalidInput {
            field: "image".into(),
            detail: "source BGR24 dimension overflow".into(),
        })?;
    let out_needed = out_w
        .checked_mul(out_h)
        .and_then(|n| n.checked_mul(3))
        .ok_or_else(|| VisionEngineError::InvalidInput {
            field: "image".into(),
            detail: "output BGR24 dimension overflow".into(),
        })?;
    if src_bgr.len() < src_needed {
        return Err(VisionEngineError::InvalidInput {
            field: "image".into(),
            detail: format!("source BGR24 len {} < required {src_needed}", src_bgr.len()),
        });
    }
    let mut out = vec![0u8; out_needed];
    let sample_bilinear = |sx: f64, sy: f64| -> [u8; 3] {
        if sx < 0.0 || sy < 0.0 || sx > (src_w - 1) as f64 || sy > (src_h - 1) as f64 {
            return [0, 0, 0];
        }
        let x0 = sx.floor() as usize;
        let y0 = sy.floor() as usize;
        let x1 = (x0 + 1).min(src_w - 1);
        let y1 = (y0 + 1).min(src_h - 1);
        let fx = sx - x0 as f64;
        let fy = sy - y0 as f64;
        let mut px = [0u8; 3];
        for ch in 0..3 {
            let p00 = src_bgr[(y0 * src_w + x0) * 3 + ch] as f64;
            let p10 = src_bgr[(y0 * src_w + x1) * 3 + ch] as f64;
            let p01 = src_bgr[(y1 * src_w + x0) * 3 + ch] as f64;
            let p11 = src_bgr[(y1 * src_w + x1) * 3 + ch] as f64;
            let top = p00 + fx * (p10 - p00);
            let bot = p01 + fx * (p11 - p01);
            px[ch] = (top + fy * (bot - top)).round().clamp(0.0, 255.0) as u8;
        }
        px
    };

    if let Some(c) = corners {
        // Compute inverse homography: dst -> src so we can sample cleanly for each output pixel.
        let dst = [
            [0.0, 0.0],
            [out_w as f64, 0.0],
            [out_w as f64, out_h as f64],
            [0.0, out_h as f64],
        ];
        let h_inv = compute_homography(dst, c)?;
        for y in 0..out_h {
            for x in 0..out_w {
                let xf = x as f64;
                let yf = y as f64;
                let w = h_inv[6] * xf + h_inv[7] * yf + h_inv[8];
                if w.abs() < 1e-12 {
                    continue;
                }
                let sx = (h_inv[0] * xf + h_inv[1] * yf + h_inv[2]) / w;
                let sy = (h_inv[3] * xf + h_inv[4] * yf + h_inv[5]) / w;
                let px = sample_bilinear(sx, sy);
                let idx = (y * out_w + x) * 3;
                out[idx..idx + 3].copy_from_slice(&px);
            }
        }
    } else {
        let sx_scale = (src_w as f64) / (out_w as f64);
        let sy_scale = (src_h as f64) / (out_h as f64);
        for y in 0..out_h {
            for x in 0..out_w {
                let px = sample_bilinear(x as f64 * sx_scale, y as f64 * sy_scale);
                let idx = (y * out_w + x) * 3;
                out[idx..idx + 3].copy_from_slice(&px);
            }
        }
    }
    Ok(out)
}

pub fn lab_cells(
    bgr: &[u8],
    width: usize,
    height: usize,
    rows: usize,
    cols: usize,
) -> Result<Vec<Vec<[f64; 3]>>, VisionEngineError> {
    if rows == 0
        || cols == 0
        || width == 0
        || height == 0
        || rows > MAX_GRID_DIM
        || cols > MAX_GRID_DIM
        || width > MAX_IMAGE_DIM
        || height > MAX_IMAGE_DIM
    {
        return Err(VisionEngineError::InvalidInput {
            field: "lab_cells".into(),
            detail: format!(
                "grid ({rows}x{cols}, max {MAX_GRID_DIM}) or image ({width}x{height}, max {MAX_IMAGE_DIM}) out of bounds"
            ),
        });
    }
    let needed = width
        .checked_mul(height)
        .and_then(|n| n.checked_mul(3))
        .ok_or_else(|| VisionEngineError::InvalidInput {
            field: "lab_cells".into(),
            detail: "image dimension overflow".into(),
        })?;
    if bgr.len() < needed {
        return Err(VisionEngineError::InvalidInput {
            field: "lab_cells".into(),
            detail: format!("image buffer len {} < required {needed}", bgr.len()),
        });
    }
    let mut grid = vec![vec![[0.0_f64; 3]; cols]; rows];
    for r in 0..rows {
        let y0 = r * height / rows;
        let y1 = ((r + 1) * height / rows).max(y0 + 1).min(height);
        for c in 0..cols {
            let x0 = c * width / cols;
            let x1 = ((c + 1) * width / cols).max(x0 + 1).min(width);
            let mut sum = [0.0_f64; 3];
            let mut count = 0usize;
            for y in y0..y1 {
                for x in x0..x1 {
                    let idx = (y * width + x) * 3;
                    let lab = bgr_to_cv_lab(bgr[idx], bgr[idx + 1], bgr[idx + 2]);
                    sum[0] += lab[0];
                    sum[1] += lab[1];
                    sum[2] += lab[2];
                    count += 1;
                }
            }
            let inv = 1.0 / count.max(1) as f64;
            grid[r][c] = [sum[0] * inv, sum[1] * inv, sum[2] * inv];
        }
    }
    Ok(grid)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TeachWords {
    pub rows: [String; 3],
    pub cols: [String; 3],
    pub lighter: String,
    pub darker: String,
    pub redder: String,
    pub greener: String,
    pub yellower: String,
    pub bluer: String,
    pub step: String,
    pub matches: String,
    pub done: String,
}

impl Default for TeachWords {
    fn default() -> Self {
        Self {
            rows: ["top".into(), "middle".into(), "bottom".into()],
            cols: ["left".into(), "centre".into(), "right".into()],
            lighter: "lighter".into(),
            darker: "darker".into(),
            redder: "redder".into(),
            greener: "greener".into(),
            yellower: "more yellow".into(),
            bluer: "more blue".into(),
            step: "Next: the {place} needs to be {change}.".into(),
            matches: "closer to the picture".into(),
            done: "That matches the picture.".into(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TeachSettings {
    pub grid: [usize; 2],
    pub min_change: f64,
    pub repeat_seconds: f64,
    pub words: TeachWords,
}

impl Default for TeachSettings {
    fn default() -> Self {
        Self {
            grid: [6, 6],
            min_change: 12.0,
            repeat_seconds: 8.0,
            words: TeachWords::default(),
        }
    }
}

pub fn step_words(seen: [f64; 3], want: [f64; 3], r: usize, c: usize, settings: &TeachSettings) -> String {
    let rows = settings.grid[0].max(1);
    let cols = settings.grid[1].max(1);
    let place = format!(
        "{} {}",
        settings.words.rows[(r * 3 / rows).min(2)],
        settings.words.cols[(c * 3 / cols).min(2)]
    )
    .trim()
    .to_string();
    let dl = want[0] - seen[0];
    let da = want[1] - seen[1];
    let db = want[2] - seen[2];
    let mut moves = Vec::new();
    if dl.abs() >= settings.min_change {
        moves.push(if dl > 0.0 {
            settings.words.lighter.as_str()
        } else {
            settings.words.darker.as_str()
        });
    }
    if da.abs() >= settings.min_change {
        moves.push(if da > 0.0 {
            settings.words.redder.as_str()
        } else {
            settings.words.greener.as_str()
        });
    }
    if db.abs() >= settings.min_change {
        moves.push(if db > 0.0 {
            settings.words.yellower.as_str()
        } else {
            settings.words.bluer.as_str()
        });
    }
    let change = if moves.is_empty() {
        settings.words.matches.clone()
    } else {
        moves.join(" and ")
    };
    settings
        .words
        .step
        .replace("{place}", &place)
        .replace("{change}", &change)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TeachStepOutput {
    pub step: String,
    pub cell: [usize; 2],
    pub gap: f64,
    pub match_score: f64,
    pub should_speak: bool,
}

pub struct TeachSession {
    settings: TeachSettings,
    want: Vec<Vec<[f64; 3]>>,
    target_w: usize,
    target_h: usize,
    last_words: Option<String>,
    last_at_s: f64,
}

/// Decode an uncompressed 24-bit or 32-bit BMP into packed BGR24 `(bytes, width, height)`.
pub fn decode_bmp_to_bgr(data: &[u8]) -> Result<(Vec<u8>, usize, usize), VisionEngineError> {
    if data.len() < 54 || &data[0..2] != b"BM" {
        return Err(VisionEngineError::InvalidInput {
            field: "bmp".into(),
            detail: "not a valid BMP header".into(),
        });
    }
    let pixel_offset = u32::from_le_bytes([data[10], data[11], data[12], data[13]]) as usize;
    let raw_w = i32::from_le_bytes([data[18], data[19], data[20], data[21]]);
    let raw_h = i32::from_le_bytes([data[22], data[23], data[24], data[25]]);
    let bpp = u16::from_le_bytes([data[28], data[29]]);
    let compression = u32::from_le_bytes([data[30], data[31], data[32], data[33]]);
    if raw_w <= 0 || raw_h == 0 || (bpp != 24 && bpp != 32) || (compression != 0 && compression != 3)
    {
        return Err(VisionEngineError::InvalidInput {
            field: "bmp".into(),
            detail: format!("unsupported BMP layout ({raw_w}x{raw_h}, bpp={bpp}, comp={compression})"),
        });
    }
    let width = raw_w as usize;
    let top_down = raw_h < 0;
    let height = raw_h.unsigned_abs() as usize;
    if width > MAX_IMAGE_DIM || height > MAX_IMAGE_DIM {
        return Err(VisionEngineError::InvalidInput {
            field: "bmp".into(),
            detail: format!("BMP dimensions {width}x{height} exceed {MAX_IMAGE_DIM}"),
        });
    }
    let bytes_per_px = (bpp / 8) as usize;
    let row_raw = width
        .checked_mul(bytes_per_px)
        .ok_or_else(|| VisionEngineError::InvalidInput {
            field: "bmp".into(),
            detail: "BMP row width overflow".into(),
        })?;
    let row_stride = (row_raw + 3) & !3;
    let total_src = row_stride
        .checked_mul(height)
        .and_then(|n| pixel_offset.checked_add(n))
        .ok_or_else(|| VisionEngineError::InvalidInput {
            field: "bmp".into(),
            detail: "BMP size overflow".into(),
        })?;
    if data.len() < total_src {
        return Err(VisionEngineError::InvalidInput {
            field: "bmp".into(),
            detail: "BMP truncated before pixel data end".into(),
        });
    }
    let out_len = width
        .checked_mul(height)
        .and_then(|n| n.checked_mul(3))
        .ok_or_else(|| VisionEngineError::InvalidInput {
            field: "bmp".into(),
            detail: "BGR24 output size overflow".into(),
        })?;
    let mut bgr = vec![0u8; out_len];
    for y in 0..height {
        let src_row = if top_down { y } else { height - 1 - y };
        let src_off = pixel_offset + src_row * row_stride;
        let dst_off = y * width * 3;
        for x in 0..width {
            let s = src_off + x * bytes_per_px;
            let d = dst_off + x * 3;
            bgr[d] = data[s];
            bgr[d + 1] = data[s + 1];
            bgr[d + 2] = data[s + 2];
        }
    }
    Ok((bgr, width, height))
}

/// Decode a PNG, JPEG, BMP, HEIC, or WebP image file on disk into packed BGR24 `(bytes, width, height)`.
pub fn decode_image_to_bgr(path: impl AsRef<Path>) -> Result<(Vec<u8>, usize, usize), VisionEngineError> {
    let src = expand_tilde(path);
    let raw = fs::read(&src).map_err(|e| VisionEngineError::IoError {
        path: src.display().to_string(),
        detail: e.to_string(),
    })?;
    if raw.len() >= 54 && &raw[0..2] == b"BM" {
        return decode_bmp_to_bgr(&raw);
    }
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let tmp_bmp = std::env::temp_dir().join(format!(
        "device_vision_decode_{}_{}.bmp",
        std::process::id(),
        stamp
    ));
    let output = Command::new("/usr/bin/sips")
        .args(["-s", "format", "bmp"])
        .arg(&src)
        .arg("--out")
        .arg(&tmp_bmp)
        .output()
        .map_err(|e| VisionEngineError::IoError {
            path: src.display().to_string(),
            detail: format!("image decode via sips failed: {e}"),
        })?;
    if !output.status.success() {
        let _ = fs::remove_file(&tmp_bmp);
        return Err(VisionEngineError::InvalidInput {
            field: "image_path".into(),
            detail: format!(
                "sips could not decode '{}': {}",
                src.display(),
                String::from_utf8_lossy(&output.stderr).trim()
            ),
        });
    }
    let bmp_bytes = fs::read(&tmp_bmp);
    let _ = fs::remove_file(&tmp_bmp);
    let bmp_bytes = bmp_bytes.map_err(|e| VisionEngineError::IoError {
        path: tmp_bmp.display().to_string(),
        detail: e.to_string(),
    })?;
    decode_bmp_to_bgr(&bmp_bytes)
}

impl TeachSession {
    pub fn from_image_path(
        target_path: impl AsRef<Path>,
        settings: TeachSettings,
    ) -> Result<Self, VisionEngineError> {
        let (bgr, w, h) = decode_image_to_bgr(target_path)?;
        Self::new(&bgr, w, h, settings)
    }

    pub fn new(
        target_bgr: &[u8],
        target_w: usize,
        target_h: usize,
        settings: TeachSettings,
    ) -> Result<Self, VisionEngineError> {
        let want = lab_cells(target_bgr, target_w, target_h, settings.grid[0], settings.grid[1])?;
        Ok(Self {
            settings,
            want,
            target_w,
            target_h,
            last_words: None,
            last_at_s: f64::NEG_INFINITY,
        })
    }

    pub fn evaluate_frame(
        &mut self,
        view_bgr: &[u8],
        view_w: usize,
        view_h: usize,
        corners: Option<[[f64; 2]; 4]>,
        now_s: f64,
    ) -> Result<TeachStepOutput, VisionEngineError> {
        check_finite(now_s, "now_s")?;
        let warped = straighten_bgr(view_bgr, view_w, view_h, corners, self.target_w, self.target_h)?;
        let seen = lab_cells(
            &warped,
            self.target_w,
            self.target_h,
            self.settings.grid[0],
            self.settings.grid[1],
        )?;
        let mut max_gap = -1.0_f64;
        let mut best_cell = [0usize, 0usize];
        let mut gap_sum = 0.0_f64;
        let mut count = 0usize;
        for r in 0..self.settings.grid[0] {
            for c in 0..self.settings.grid[1] {
                let dl = self.want[r][c][0] - seen[r][c][0];
                let da = self.want[r][c][1] - seen[r][c][1];
                let db = self.want[r][c][2] - seen[r][c][2];
                let g = (dl * dl + da * da + db * db).sqrt();
                gap_sum += g;
                count += 1;
                if g > max_gap {
                    max_gap = g;
                    best_cell = [r, c];
                }
            }
        }
        let words = if max_gap >= self.settings.min_change {
            step_words(
                seen[best_cell[0]][best_cell[1]],
                self.want[best_cell[0]][best_cell[1]],
                best_cell[0],
                best_cell[1],
                &self.settings,
            )
        } else {
            self.settings.words.done.clone()
        };
        let should_speak = self.last_words.as_deref() != Some(words.as_str())
            || (now_s - self.last_at_s) >= self.settings.repeat_seconds;
        if should_speak {
            self.last_words = Some(words.clone());
            self.last_at_s = now_s;
        }
        let mean_gap = gap_sum / count.max(1) as f64;
        let match_score = ((1.0 - mean_gap / 255.0) * 1000.0).round() / 1000.0;
        Ok(TeachStepOutput {
            step: words,
            cell: best_cell,
            gap: (max_gap * 10.0).round() / 10.0,
            match_score,
            should_speak,
        })
    }
}

// ---------------------------------------------------------------------------
// classify.py parity: Zero-Shot CLIP Embedding Softmax Scorer
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClipClassification {
    pub label: String,
    pub score: f64,
    pub scores: BTreeMap<String, f64>,
}

/// Exact port of `classify.py`: L2-normalize image & text embeddings, compute `softmax(scale * img @ text.T)`.
pub fn score_clip_embeddings(
    image_embedding: &[f64],
    text_embeddings: &[Vec<f64>],
    labels: &[String],
    logit_scale: f64,
) -> Result<ClipClassification, VisionEngineError> {
    check_finite(logit_scale, "logit_scale")?;
    if labels.len() < 2 || text_embeddings.len() != labels.len() || image_embedding.is_empty() {
        return Err(VisionEngineError::InvalidInput {
            field: "labels".into(),
            detail: "give at least two labels with matching non-empty embeddings".into(),
        });
    }
    let dim = image_embedding.len();
    for &v in image_embedding {
        check_finite(v, "image_embedding")?;
    }
    let img_norm = image_embedding.iter().map(|x| x * x).sum::<f64>().sqrt();
    if img_norm <= 1e-12 {
        return Err(VisionEngineError::InvalidInput {
            field: "image_embedding".into(),
            detail: "zero-norm image embedding".into(),
        });
    }

    let mut logits = Vec::with_capacity(labels.len());
    for (idx, txt) in text_embeddings.iter().enumerate() {
        if txt.len() != dim {
            return Err(VisionEngineError::InvalidInput {
                field: format!("text_embeddings[{idx}]"),
                detail: format!("dimension {} != image dim {dim}", txt.len()),
            });
        }
        let mut t_norm_sq = 0.0_f64;
        let mut dot = 0.0_f64;
        for (&a, &b) in image_embedding.iter().zip(txt.iter()) {
            check_finite(b, "text_embedding")?;
            t_norm_sq += b * b;
            dot += a * b;
        }
        let t_norm = t_norm_sq.sqrt();
        if t_norm <= 1e-12 {
            return Err(VisionEngineError::InvalidInput {
                field: format!("text_embeddings[{idx}]"),
                detail: "zero-norm text embedding".into(),
            });
        }
        logits.push(logit_scale * (dot / (img_norm * t_norm)));
    }

    let max_logit = logits.iter().copied().fold(f64::NEG_INFINITY, f64::max);
    let exps: Vec<f64> = logits.iter().map(|&l| (l - max_logit).exp()).collect();
    let denom: f64 = exps.iter().sum();
    let probs: Vec<f64> = exps.iter().map(|e| e / denom).collect();

    let (best_idx, &best_score) = probs
        .iter()
        .enumerate()
        .max_by(|(_, a), (_, b)| a.total_cmp(b))
        .ok_or_else(|| VisionEngineError::InvalidInput {
            field: "labels".into(),
            detail: "empty probability vector".into(),
        })?;
    let mut scores = BTreeMap::new();
    for (lbl, &p) in labels.iter().zip(probs.iter()) {
        scores.insert(lbl.clone(), (p * 1000.0).round() / 1000.0);
    }
    Ok(ClipClassification {
        label: labels[best_idx].clone(),
        score: (best_score * 1000.0).round() / 1000.0,
        scores,
    })
}

pub fn format_prompt(template: &str, label: &str) -> String {
    template.replace("{label}", label)
}

pub fn answer_envelope(result: Value) -> Value {
    json!({ "answer": result })
}
