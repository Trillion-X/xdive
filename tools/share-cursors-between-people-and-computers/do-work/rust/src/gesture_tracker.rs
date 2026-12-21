//! Pure-Rust port of `gesture_tracker.py` (1,409L) + `fingers.py` (898L):
//! - Fail-closed `assert_fixture_only` fence refusing global OS HID input
//! - `PalmNormalizedTracker` (active-zone crop, 5-frame ready gate, pinch hysteresis, 2-finger scroll,
//!   deadzone + velocity-adaptive gain)
//! - `PoseGate` (open pose dwell map: 0.75s palm, 0.28s middle_pinch, custom poses)
//! - `AffineGazeCalibrator` (9-point least-squares affine fit with degeneracy & residual gates)
//! - `TargetCapture` & `GazeAccuracy` (5-point validation)
//! - `GestureBindingTable` (open DATA bindings, modes, profile overrides, fixture-only dispatch)
//! - `compute_wheel_angle_deg` & `SteeringController` (live tweak, hand-loss fail-safe stop,
//!   latency budget + over-steer guard)
//! - `point_and_hover_from_cursors`, `gaze_to_attention_row`, `detect_struggle_from_cursors`
//! - `fingers.py`: `hand_plate_angle_deg`, `AppTargetedSink` (bounded VecDeque), `HandVerb3DEvaluator`
//!   (V73 2g `point`, `target`, `path`, `volume`), and `FingerTracker` (EMA fingertip smoothing,
//!   pinch click/grab, V72-1a two-finger scroll, V72-1b palm pause dwell, V72-1c closed-fist palm drag).

use crate::perception_error::{check_finite, clamp, PerceptionError};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};

const GLOBAL_INPUT_PREFIXES: &[&str] = &["system.global", "os.hid", "global.", "hid.global"];

/// Fail-closed fence preventing fixture/steering/game paths from posting global OS HID input.
pub fn assert_fixture_only(
    target_mode: Option<&str>,
    fixture_only: bool,
    action: Option<&str>,
    global_hid: bool,
) -> Result<(), PerceptionError> {
    if !fixture_only {
        return Ok(());
    }
    if global_hid {
        return Err(PerceptionError::GlobalInputRefused {
            detail: "fixture-only fence: global OS HID input is refused".into(),
        });
    }
    if let Some(m) = target_mode {
        let low = m.trim().to_ascii_lowercase();
        if matches!(low.as_str(), "system" | "global" | "os_hid" | "hid") {
            return Err(PerceptionError::GlobalInputRefused {
                detail: format!("fixture-only fence: target mode '{m}' would emit global OS input"),
            });
        }
    }
    if let Some(a) = action {
        let low = a.trim().to_ascii_lowercase();
        if GLOBAL_INPUT_PREFIXES.iter().any(|p| low.starts_with(p)) {
            return Err(PerceptionError::GlobalInputRefused {
                detail: format!("fixture-only fence: action '{a}' targets global OS input"),
            });
        }
    }
    Ok(())
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Point3D {
    pub x: f64,
    pub y: f64,
    #[serde(default)]
    pub z: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GestureEvent {
    pub action: String, // Open string (Pattern 81): idle | move | down | drag | up | scroll | custom
    pub point: Point,
    pub dy: i64,
}

pub fn palm_normalized_gap(
    thumb_tip: Point,
    finger_tip: Point,
    wrist: Point,
    middle_mcp: Point,
    aspect: f64,
) -> Result<f64, PerceptionError> {
    check_finite(aspect, "aspect")?;
    let palm = ((wrist.x - middle_mcp.x) * aspect).hypot(wrist.y - middle_mcp.y);
    if palm <= 1e-9 {
        return Ok(0.0);
    }
    Ok(((thumb_tip.x - finger_tip.x) * aspect).hypot(thumb_tip.y - finger_tip.y) / palm)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PalmNormalizedTracker {
    pub cursor: Point,
    pub ready: bool,
    pub held: bool,
    pub scrolling: bool,
    pub open_frames: usize,
    pub closed_frames: usize,
    pub spread_frames: usize,
    pub last_y: f64,
}

impl Default for PalmNormalizedTracker {
    fn default() -> Self {
        Self::new()
    }
}

impl PalmNormalizedTracker {
    pub const CROP_X_OFFSET: f64 = 0.18;
    pub const CROP_X_SPAN: f64 = 0.64;
    pub const CROP_Y_OFFSET: f64 = 0.15;
    pub const CROP_Y_SPAN: f64 = 0.65;
    pub const OPEN_GAP: f64 = 0.55;
    pub const READY_FRAMES: usize = 5;
    pub const PINCH_DOWN_GAP: f64 = 0.32;
    pub const PINCH_DOWN_FRAMES: usize = 3;
    pub const PINCH_UP_GAP: f64 = 0.52;
    pub const SCROLL_DEADZONE_FRAMES: usize = 4;
    pub const SCROLL_SCALE: f64 = 1400.0;
    pub const SCROLL_CLAMP: i64 = 70;
    pub const SCROLL_MIN_DY: i64 = 4;
    pub const MOVE_DEADZONE: f64 = 0.004;
    pub const GAIN_SLOPE: f64 = 5.0;
    pub const GAIN_MIN: f64 = 0.22;
    pub const GAIN_MAX: f64 = 0.72;

    pub fn new() -> Self {
        Self {
            cursor: Point::default(),
            ready: false,
            held: false,
            scrolling: false,
            open_frames: 0,
            closed_frames: 0,
            spread_frames: 0,
            last_y: 0.0,
        }
    }

    pub fn reset(&mut self) -> GestureEvent {
        let ev = GestureEvent {
            action: if self.held { "up" } else { "idle" }.into(),
            point: self.cursor,
            dy: 0,
        };
        *self = Self::new();
        ev
    }

    pub fn feed(
        &mut self,
        tip: Point,
        gap: f64,
        two_fingers: bool,
    ) -> Result<GestureEvent, PerceptionError> {
        check_finite(tip.x, "tip.x")?;
        check_finite(tip.y, "tip.y")?;
        check_finite(gap, "gap")?;

        let target = Point {
            x: clamp((tip.x - Self::CROP_X_OFFSET) / Self::CROP_X_SPAN, 0.0, 1.0),
            y: clamp((tip.y - Self::CROP_Y_OFFSET) / Self::CROP_Y_SPAN, 0.0, 1.0),
        };

        if !self.ready {
            self.cursor = target;
            self.open_frames = if gap > Self::OPEN_GAP {
                self.open_frames + 1
            } else {
                0
            };
            self.ready = self.open_frames >= Self::READY_FRAMES;
            return Ok(GestureEvent {
                action: if self.ready { "move" } else { "idle" }.into(),
                point: self.cursor,
                dy: 0,
            });
        }

        if self.held && gap > Self::PINCH_UP_GAP {
            self.held = false;
            self.closed_frames = 0;
            return Ok(GestureEvent {
                action: "up".into(),
                point: self.cursor,
                dy: 0,
            });
        }

        if !self.held && two_fingers && gap > Self::OPEN_GAP {
            self.closed_frames = 0;
            self.spread_frames += 1;
            if self.spread_frames < Self::SCROLL_DEADZONE_FRAMES {
                return Ok(GestureEvent {
                    action: "idle".into(),
                    point: self.cursor,
                    dy: 0,
                });
            }
            if !self.scrolling {
                self.scrolling = true;
                self.last_y = tip.y;
            }
            let raw_dy = ((self.last_y - tip.y) * Self::SCROLL_SCALE) as i64;
            let dy = raw_dy.clamp(-Self::SCROLL_CLAMP, Self::SCROLL_CLAMP);
            if dy.abs() < Self::SCROLL_MIN_DY {
                return Ok(GestureEvent {
                    action: "idle".into(),
                    point: self.cursor,
                    dy: 0,
                });
            }
            self.last_y = tip.y;
            return Ok(GestureEvent {
                action: "scroll".into(),
                point: self.cursor,
                dy,
            });
        }

        self.spread_frames = 0;
        self.scrolling = false;

        if !self.held && gap < Self::PINCH_DOWN_GAP {
            self.closed_frames += 1;
            if self.closed_frames >= Self::PINCH_DOWN_FRAMES {
                self.held = true;
                return Ok(GestureEvent {
                    action: "down".into(),
                    point: self.cursor,
                    dy: 0,
                });
            }
            return Ok(GestureEvent {
                action: "idle".into(),
                point: self.cursor,
                dy: 0,
            });
        }

        self.closed_frames = 0;
        let d = (target.x - self.cursor.x).hypot(target.y - self.cursor.y);
        if d > Self::MOVE_DEADZONE {
            let k = clamp(d * Self::GAIN_SLOPE, Self::GAIN_MIN, Self::GAIN_MAX);
            self.cursor.x += k * (target.x - self.cursor.x);
            self.cursor.y += k * (target.y - self.cursor.y);
        }

        Ok(GestureEvent {
            action: if self.held { "drag" } else { "move" }.into(),
            point: self.cursor,
            dy: 0,
        })
    }
}

// ---------------------------------------------------------------------------
// PoseGate
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct PoseGate {
    pub current: String,
    pub since: f64,
    pub fired: bool,
    dwells: HashMap<String, f64>,
}

impl Default for PoseGate {
    fn default() -> Self {
        Self::new(None)
    }
}

impl PoseGate {
    pub const PALM_DWELL_S: f64 = 0.75;
    pub const PINCH_DWELL_S: f64 = 0.28;

    pub fn new(dwell_overrides: Option<&HashMap<String, f64>>) -> Self {
        let mut dwells = HashMap::new();
        dwells.insert("palm".into(), Self::PALM_DWELL_S);
        dwells.insert("middle_pinch".into(), Self::PINCH_DWELL_S);
        if let Some(ov) = dwell_overrides {
            for (k, &v) in ov {
                dwells.insert(k.clone(), v);
            }
        }
        Self {
            current: "none".into(),
            since: 0.0,
            fired: false,
            dwells,
        }
    }

    pub fn dwell_for(&self, pose: &str) -> f64 {
        self.dwells.get(pose).copied().unwrap_or(Self::PINCH_DWELL_S)
    }

    pub fn update(&mut self, pose: &str, now: f64) -> Result<bool, PerceptionError> {
        check_finite(now, "now")?;
        if self.current != pose {
            self.current = pose.to_string();
            self.since = now;
            self.fired = false;
        }
        if pose == "none" || self.fired {
            return Ok(false);
        }
        if (now - self.since) + 1e-9 < self.dwell_for(pose) {
            return Ok(false);
        }
        self.fired = true;
        Ok(true)
    }

    pub fn reset(&mut self) {
        self.current = "none".into();
        self.since = 0.0;
        self.fired = false;
    }
}

// ---------------------------------------------------------------------------
// 9-Point AffineGazeCalibrator, TargetCapture, GazeAccuracy
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AffineGazeCalibrator {
    pub samples: [Point; 9],
    pub mean: Point,
    pub x_axis: Point,
    pub y_axis: Point,
    pub ready: bool,
    pub mean_error: Option<f64>,
}

impl Default for AffineGazeCalibrator {
    fn default() -> Self {
        Self::new()
    }
}

impl AffineGazeCalibrator {
    pub const MIN_DET: f64 = 1e-9;
    pub const MIN_CONDITION_RATIO: f64 = 0.08;
    pub const MAX_MEAN_ERROR: f64 = 0.19;

    pub fn new() -> Self {
        Self {
            samples: [Point::default(); 9],
            mean: Point::default(),
            x_axis: Point::default(),
            y_axis: Point::default(),
            ready: false,
            mean_error: None,
        }
    }

    pub fn target(index: usize) -> Result<Point, PerceptionError> {
        if index >= 9 {
            return Err(PerceptionError::InvalidInput {
                field: "index".into(),
                detail: format!("calibration target index must be in 0..8, got {index}"),
            });
        }
        Ok(Point {
            x: 0.1 + 0.4 * (index % 3) as f64,
            y: 0.1 + 0.4 * (index / 3) as f64,
        })
    }

    pub fn predict(&self, sample: Point) -> Point {
        let x = sample.x - self.mean.x;
        let y = sample.y - self.mean.y;
        Point {
            x: clamp(0.5 + x * self.x_axis.x + y * self.x_axis.y, 0.0, 1.0),
            y: clamp(0.5 + x * self.y_axis.x + y * self.y_axis.y, 0.0, 1.0),
        }
    }

    pub fn fit(&mut self, samples: Option<&[Point]>) -> Result<bool, PerceptionError> {
        if let Some(s) = samples {
            if s.len() != 9 {
                return Err(PerceptionError::InvalidInput {
                    field: "samples".into(),
                    detail: format!("expected 9 calibration samples, got {}", s.len()),
                });
            }
            for (i, &p) in s.iter().enumerate() {
                check_finite(p.x, "sample.x")?;
                check_finite(p.y, "sample.y")?;
                self.samples[i] = p;
            }
        }
        self.ready = false;
        self.mean_error = None;
        let mx = self.samples.iter().map(|p| p.x).sum::<f64>() / 9.0;
        let my = self.samples.iter().map(|p| p.y).sum::<f64>() / 9.0;
        self.mean = Point { x: mx, y: my };

        let (mut xx, mut xy, mut yy, mut xu, mut xv, mut yu, mut yv) =
            (0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
        for i in 0..9 {
            let t = Self::target(i)?;
            let x = self.samples[i].x - mx;
            let y = self.samples[i].y - my;
            xx += x * x;
            xy += x * y;
            yy += y * y;
            xu += x * (t.x - 0.5);
            xv += x * (t.y - 0.5);
            yu += y * (t.x - 0.5);
            yv += y * (t.y - 0.5);
        }

        let det = xx * yy - xy * xy;
        if det < Self::MIN_DET || det < Self::MIN_CONDITION_RATIO * xx * yy {
            return Ok(false);
        }
        self.x_axis = Point {
            x: (yy * xu - xy * yu) / det,
            y: (xx * yu - xy * xu) / det,
        };
        self.y_axis = Point {
            x: (yy * xv - xy * yv) / det,
            y: (xx * yv - xy * xv) / det,
        };

        let mut error = 0.0;
        for i in 0..9 {
            let pred = self.predict(self.samples[i]);
            let t = Self::target(i)?;
            error += (pred.x - t.x).hypot(pred.y - t.y);
        }
        let mean_err = error / 9.0;
        self.mean_error = Some(mean_err);
        self.ready = mean_err < Self::MAX_MEAN_ERROR;
        Ok(self.ready)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TargetCapture {
    pub settle_s: f64,
    pub hold_s: f64,
    pub timeout_s: f64,
    pub feedback_s: f64,
    pub start: f64,
    pub previous: f64,
    pub elapsed: f64,
    pub saved: f64,
    pub count: usize,
    pub sum_point: Point,
}

impl TargetCapture {
    pub fn new(start: f64) -> Self {
        Self {
            settle_s: 2.0,
            hold_s: 1.5,
            timeout_s: 18.0,
            feedback_s: 0.65,
            start,
            previous: 0.0,
            elapsed: 0.0,
            saved: 0.0,
            count: 0,
            sum_point: Point::default(),
        }
    }

    pub fn expired(&self, now: f64) -> bool {
        self.saved == 0.0 && (now - self.start) >= self.timeout_s
    }

    pub fn progress(&self) -> f64 {
        (self.elapsed / self.hold_s).min(1.0)
    }

    pub fn feed(&mut self, point: Point, valid: bool, now: f64) -> bool {
        if self.saved != 0.0 || self.expired(now) || (now - self.start) < self.settle_s {
            return false;
        }
        if !valid {
            self.previous = 0.0;
            return false;
        }
        if self.previous != 0.0 && now > self.previous && (now - self.previous) < 0.4 {
            self.elapsed += now - self.previous;
        }
        self.previous = now;
        self.sum_point.x += point.x;
        self.sum_point.y += point.y;
        self.count += 1;
        if self.elapsed < self.hold_s || self.count < 8 {
            return false;
        }
        self.saved = now;
        true
    }

    pub fn average(&self) -> Point {
        if self.count == 0 {
            Point::default()
        } else {
            Point {
                x: self.sum_point.x / self.count as f64,
                y: self.sum_point.y / self.count as f64,
            }
        }
    }
}

#[derive(Debug, Clone)]
pub struct GazeAccuracy {
    pub distance: f64,
    pub worst: f64,
    pub local_sum: f64,
    pub frames: usize,
    pub inside: usize,
    pub completed: usize,
    pub filtered: Point,
}

impl Default for GazeAccuracy {
    fn default() -> Self {
        Self::new()
    }
}

impl GazeAccuracy {
    pub const TARGETS: [Point; 5] = [
        Point { x: 0.28, y: 0.28 },
        Point { x: 0.74, y: 0.65 },
        Point { x: 0.31, y: 0.76 },
        Point { x: 0.69, y: 0.22 },
        Point { x: 0.52, y: 0.61 },
    ];

    pub fn new() -> Self {
        Self {
            distance: 0.0,
            worst: 0.0,
            local_sum: 0.0,
            frames: 0,
            inside: 0,
            completed: 0,
            filtered: Point::default(),
        }
    }

    pub fn sample(&mut self, prediction: Point, width: f64, height: f64) {
        if self.completed >= Self::TARGETS.len() {
            return;
        }
        if self.frames == 0 {
            self.filtered = prediction;
        } else {
            self.filtered.x += 0.2 * (prediction.x - self.filtered.x);
            self.filtered.y += 0.2 * (prediction.y - self.filtered.y);
        }
        let t = Self::TARGETS[self.completed];
        let d = ((self.filtered.x - t.x) * width).hypot((self.filtered.y - t.y) * height);
        self.local_sum += d;
        self.frames += 1;
    }

    pub fn finish(&mut self) {
        if self.frames == 0 || self.completed >= Self::TARGETS.len() {
            return;
        }
        let err = self.local_sum / self.frames as f64;
        self.distance += err;
        self.worst = self.worst.max(err);
        if err <= 22.0 {
            self.inside += 1;
        }
        self.completed += 1;
        self.frames = 0;
        self.local_sum = 0.0;
    }

    pub fn mean(&self) -> f64 {
        if self.completed == 0 {
            0.0
        } else {
            self.distance / self.completed as f64
        }
    }
}

// ---------------------------------------------------------------------------
// Open-DATA GestureBindingTable & SteeringController
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GestureBinding {
    pub gesture: String,
    pub action: Option<String>,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub dwell_s: f64,
    #[serde(default)]
    pub params: Map<String, Value>,
    #[serde(default)]
    pub disabled: bool,
    #[serde(default)]
    pub source: String,
}

#[derive(Debug, Clone, Default)]
pub struct GestureBindingTable {
    defaults: HashMap<String, GestureBinding>,
    dwell_seconds: HashMap<String, f64>,
    modes: HashMap<String, HashMap<String, Option<GestureBinding>>>,
    profiles: HashMap<String, HashMap<String, Option<GestureBinding>>>,
    pub steering_defaults: Map<String, Value>,
    pub attention_defaults: Map<String, Value>,
}

impl GestureBindingTable {
    pub fn from_json_str(raw: &str) -> Result<Self, PerceptionError> {
        let v: Value = serde_json::from_str(raw).map_err(|e| PerceptionError::SerializationError {
            detail: e.to_string(),
        })?;
        let mut tbl = Self::default();
        tbl.dwell_seconds.insert("palm".into(), PoseGate::PALM_DWELL_S);
        tbl.dwell_seconds
            .insert("middle_pinch".into(), PoseGate::PINCH_DWELL_S);
        if let Some(dw) = v.get("dwell_seconds").and_then(|x| x.as_object()) {
            for (k, val) in dw {
                if let Some(f) = val.as_f64() {
                    tbl.dwell_seconds.insert(k.clone(), f);
                }
            }
        }
        if let Some(bs) = v.get("bindings").and_then(|x| x.as_object()) {
            for (g, spec) in bs {
                tbl.defaults
                    .insert(g.clone(), Self::parse_spec(g, spec, "default")?);
            }
        }
        if let Some(ms) = v.get("modes").and_then(|x| x.as_object()) {
            for (mname, mval) in ms {
                if let Some(mobj) = mval.as_object() {
                    tbl.register_mode(mname, mobj)?;
                }
            }
        }
        if let Some(sd) = v.get("steering_defaults").and_then(|x| x.as_object()) {
            tbl.steering_defaults = sd.clone();
        }
        if let Some(ad) = v.get("attention_defaults").and_then(|x| x.as_object()) {
            tbl.attention_defaults = ad.clone();
        }
        Ok(tbl)
    }

    fn parse_spec(gesture: &str, spec: &Value, source: &str) -> Result<GestureBinding, PerceptionError> {
        if let Some(s) = spec.as_str() {
            let act = s.trim();
            if act.is_empty() {
                return Err(PerceptionError::InvalidConfig {
                    field: gesture.into(),
                    detail: "action must be non-empty".into(),
                });
            }
            return Ok(GestureBinding {
                gesture: gesture.into(),
                action: Some(act.into()),
                description: String::new(),
                dwell_s: 0.0,
                params: Map::new(),
                disabled: false,
                source: source.into(),
            });
        }
        let obj = spec.as_object().ok_or_else(|| PerceptionError::InvalidConfig {
            field: gesture.into(),
            detail: "binding must be object or string".into(),
        })?;
        let disabled = obj.get("disabled").and_then(|v| v.as_bool()).unwrap_or(false);
        let action = obj
            .get("action")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        if !disabled && action.is_none() {
            return Err(PerceptionError::InvalidConfig {
                field: gesture.into(),
                detail: "binding missing non-empty action".into(),
            });
        }
        Ok(GestureBinding {
            gesture: gesture.into(),
            action: if disabled { None } else { action },
            description: obj
                .get("description")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .into(),
            dwell_s: obj.get("dwell_s").and_then(|v| v.as_f64()).unwrap_or(0.0),
            params: obj
                .get("params")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default(),
            disabled,
            source: source.into(),
        })
    }

    pub fn register_mode(
        &mut self,
        mode: &str,
        bindings: &Map<String, Value>,
    ) -> Result<(), PerceptionError> {
        let mname = mode.trim();
        if mname.is_empty() {
            return Err(PerceptionError::InvalidInput {
                field: "mode".into(),
                detail: "mode name must be non-empty".into(),
            });
        }
        let bucket = self.modes.entry(mname.into()).or_default();
        for (g, spec) in bindings {
            if spec.is_null() {
                bucket.insert(g.clone(), None);
            } else {
                bucket.insert(
                    g.clone(),
                    Some(Self::parse_spec(g, spec, &format!("mode:{mname}"))?),
                );
            }
        }
        Ok(())
    }

    pub fn register_profile(
        &mut self,
        profile_id: &str,
        overrides: &Map<String, Value>,
    ) -> Result<(), PerceptionError> {
        let pid = profile_id.trim();
        if pid.is_empty() {
            return Err(PerceptionError::InvalidInput {
                field: "profile_id".into(),
                detail: "profile_id must be non-empty".into(),
            });
        }
        let bucket = self.profiles.entry(pid.into()).or_default();
        for (g, spec) in overrides {
            if spec.is_null() {
                bucket.insert(g.clone(), None);
            } else {
                bucket.insert(
                    g.clone(),
                    Some(Self::parse_spec(g, spec, &format!("profile:{pid}"))?),
                );
            }
        }
        Ok(())
    }

    /// Resolve gesture with precedence: profile -> mode -> default.
    pub fn resolve(
        &self,
        gesture: &str,
        profile_id: Option<&str>,
        mode: Option<&str>,
    ) -> Option<GestureBinding> {
        let g = gesture.trim();
        if let Some(pid) = profile_id {
            if let Some(ov) = self.profiles.get(pid) {
                if let Some(entry_opt) = ov.get(g) {
                    return entry_opt
                        .as_ref()
                        .filter(|b| !b.disabled)
                        .cloned();
                }
            }
        }
        if let Some(m) = mode {
            if let Some(mb) = self.modes.get(m) {
                if let Some(entry_opt) = mb.get(g) {
                    return entry_opt
                        .as_ref()
                        .filter(|b| !b.disabled)
                        .cloned();
                }
            }
        }
        self.defaults.get(g).filter(|b| !b.disabled).cloned()
    }

    pub fn clear_profile(&mut self, profile_id: &str) -> bool {
        self.profiles.remove(profile_id.trim()).is_some()
    }

    pub fn list_modes(&self) -> Vec<String> {
        let mut names: Vec<String> = self.modes.keys().cloned().collect();
        names.sort();
        names
    }

    pub fn list_bindings(
        &self,
        profile_id: Option<&str>,
        mode: Option<&str>,
    ) -> BTreeMap<String, GestureBinding> {
        let mut keys: HashSet<String> = self.defaults.keys().cloned().collect();
        if let Some(m) = mode {
            if let Some(mb) = self.modes.get(m) {
                keys.extend(mb.keys().cloned());
            }
        }
        if let Some(pid) = profile_id {
            if let Some(pb) = self.profiles.get(pid) {
                keys.extend(pb.keys().cloned());
            }
        }
        let mut out = BTreeMap::new();
        for g in keys {
            if let Some(resolved) = self.resolve(&g, profile_id, mode) {
                out.insert(g, resolved);
            }
        }
        out
    }

    pub fn make_pose_gate(&self, profile_id: Option<&str>, mode: Option<&str>) -> PoseGate {
        let mut dwells = self.dwell_seconds.clone();
        for (g, b) in self.list_bindings(profile_id, mode) {
            if b.dwell_s > 0.0 && b.dwell_s.is_finite() {
                dwells.insert(g, b.dwell_s);
            }
        }
        PoseGate::new(Some(&dwells))
    }

    pub fn dispatch_gesture(
        &self,
        gesture: &str,
        payload: Map<String, Value>,
        profile_id: Option<&str>,
        mode: Option<&str>,
        fixture_only: bool,
        target_mode: Option<&str>,
    ) -> Result<Option<Value>, PerceptionError> {
        assert_fixture_only(target_mode, fixture_only, None, false)?;
        let Some(resolved) = self.resolve(gesture, profile_id, mode) else {
            return Ok(None);
        };
        let action = resolved.action.clone().unwrap_or_default();
        let param_fix = resolved
            .params
            .get("fixture_only")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        assert_fixture_only(target_mode, fixture_only || param_fix, Some(&action), false)?;
        Ok(Some(json!({
            "gesture": resolved.gesture,
            "action": action,
            "mode": mode,
            "profile_id": profile_id,
            "source": resolved.source,
            "params": resolved.params,
            "payload": payload,
            "fixture_only": fixture_only,
        })))
    }
}

pub fn compute_wheel_angle_deg(
    left_point: Point,
    right_point: Point,
    aspect: f64,
    zero_offset_deg: f64,
) -> f64 {
    let dx = (right_point.x - left_point.x) * aspect;
    let dy = right_point.y - left_point.y;
    if dx.abs() <= 1e-12 && dy.abs() <= 1e-12 {
        return 0.0;
    }
    let mut raw = dy.atan2(dx).to_degrees() - zero_offset_deg;
    while raw > 180.0 {
        raw -= 360.0;
    }
    while raw < -180.0 {
        raw += 360.0;
    }
    (raw * 10000.0).round() / 10000.0
}

#[derive(Debug, Clone)]
pub struct SteeringController {
    pub bindings: GestureBindingTable,
    pub mode: String,
    pub profile_id: Option<String>,
    pub fixture_only: bool,
    pub dead_zone_deg: f64,
    pub max_angle_deg: f64,
    pub sensitivity: f64,
    pub smoothing: f64,
    pub control_budget_ms: f64,
    pub severe_latency_multiplier: f64,
    pub max_steer_rate_per_s: f64,
    pub hand_loss_timeout_ms: f64,
    pub invert: bool,
    pub zero_offset_deg: f64,
    pub steer: f64,
    pub active: bool,
    pub stopped_reason: Option<String>,
    pub last_valid_ms: Option<f64>,
    pub last_tick_ms: Option<f64>,
}

impl SteeringController {
    pub fn new(bindings: GestureBindingTable, mode: &str, fixture_only: bool) -> Self {
        let get_f = |k: &str, def: f64| {
            bindings
                .steering_defaults
                .get(k)
                .and_then(|v| v.as_f64())
                .unwrap_or(def)
        };
        let invert = bindings
            .steering_defaults
            .get("invert")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        Self {
            dead_zone_deg: get_f("dead_zone_deg", 4.0),
            max_angle_deg: get_f("max_angle_deg", 45.0).max(1.0),
            sensitivity: get_f("sensitivity", 1.0),
            smoothing: clamp(get_f("smoothing", 0.35), 0.01, 1.0),
            control_budget_ms: get_f("control_budget_ms", 80.0).max(1.0),
            severe_latency_multiplier: get_f("severe_latency_multiplier", 2.0).max(1.0),
            max_steer_rate_per_s: get_f("max_steer_rate_per_s", 3.0).max(0.1),
            hand_loss_timeout_ms: get_f("hand_loss_timeout_ms", 250.0).max(1.0),
            invert,
            bindings,
            mode: mode.into(),
            profile_id: None,
            fixture_only,
            zero_offset_deg: 0.0,
            steer: 0.0,
            active: false,
            stopped_reason: None,
            last_valid_ms: None,
            last_tick_ms: None,
        }
    }

    pub fn calibrate_zero(&mut self, left: Point, right: Point, aspect: f64) -> f64 {
        self.zero_offset_deg = compute_wheel_angle_deg(left, right, aspect, 0.0);
        self.zero_offset_deg
    }

    pub fn live_config(&self) -> Value {
        json!({
            "mode": self.mode,
            "profile_id": self.profile_id,
            "fixture_only": self.fixture_only,
            "dead_zone_deg": self.dead_zone_deg,
            "max_angle_deg": self.max_angle_deg,
            "sensitivity": self.sensitivity,
            "smoothing": self.smoothing,
            "control_budget_ms": self.control_budget_ms,
            "severe_latency_multiplier": self.severe_latency_multiplier,
            "max_steer_rate_per_s": self.max_steer_rate_per_s,
            "hand_loss_timeout_ms": self.hand_loss_timeout_ms,
            "invert": self.invert,
            "zero_offset_deg": self.zero_offset_deg,
        })
    }

    pub fn tweak(&mut self, updates: &Map<String, Value>) -> Result<Value, PerceptionError> {
        for (k, v) in updates {
            match k.as_str() {
                "dead_zone_deg" => {
                    let f = check_finite(v.as_f64().unwrap_or(f64::NAN), "dead_zone_deg")?;
                    if f < 0.0 {
                        return Err(PerceptionError::InvalidConfig {
                            field: "dead_zone_deg".into(),
                            detail: "must be >= 0".into(),
                        });
                    }
                    self.dead_zone_deg = f;
                }
                "max_angle_deg" => {
                    let f = check_finite(v.as_f64().unwrap_or(f64::NAN), "max_angle_deg")?;
                    self.max_angle_deg = f.max(1.0);
                }
                "sensitivity" => {
                    let f = check_finite(v.as_f64().unwrap_or(f64::NAN), "sensitivity")?;
                    if f <= 0.0 {
                        return Err(PerceptionError::InvalidConfig {
                            field: "sensitivity".into(),
                            detail: "must be > 0".into(),
                        });
                    }
                    self.sensitivity = f;
                }
                "smoothing" => {
                    let f = check_finite(v.as_f64().unwrap_or(f64::NAN), "smoothing")?;
                    self.smoothing = clamp(f, 0.01, 1.0);
                }
                "control_budget_ms" => {
                    let f = check_finite(v.as_f64().unwrap_or(f64::NAN), "control_budget_ms")?;
                    self.control_budget_ms = f.max(1.0);
                }
                "severe_latency_multiplier" => {
                    let f = check_finite(v.as_f64().unwrap_or(f64::NAN), "severe_latency_multiplier")?;
                    self.severe_latency_multiplier = f.max(1.0);
                }
                "max_steer_rate_per_s" => {
                    let f = check_finite(v.as_f64().unwrap_or(f64::NAN), "max_steer_rate_per_s")?;
                    self.max_steer_rate_per_s = f.max(0.1);
                }
                "hand_loss_timeout_ms" => {
                    let f = check_finite(v.as_f64().unwrap_or(f64::NAN), "hand_loss_timeout_ms")?;
                    self.hand_loss_timeout_ms = f.max(1.0);
                }
                "zero_offset_deg" => {
                    self.zero_offset_deg =
                        check_finite(v.as_f64().unwrap_or(f64::NAN), "zero_offset_deg")?;
                }
                "invert" => {
                    if let Some(b) = v.as_bool() {
                        self.invert = b;
                    }
                }
                "mode" => {
                    if let Some(m) = v.as_str() {
                        self.mode = m.to_string();
                    }
                }
                "profile_id" => {
                    self.profile_id = v.as_str().map(|s| s.to_string());
                }
                _ => {}
            }
        }
        Ok(self.live_config())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn step_frame(
        &mut self,
        now_ms: f64,
        left_point: Option<Point>,
        right_point: Option<Point>,
        angle_deg: Option<f64>,
        hand_present: bool,
        gesture: Option<&str>,
        frame_latency_ms: Option<f64>,
        aspect: f64,
        target_mode: &str,
    ) -> Result<Value, PerceptionError> {
        self.step_frame_with_capture_ts(
            now_ms,
            left_point,
            right_point,
            angle_deg,
            hand_present,
            gesture,
            frame_latency_ms,
            None,
            aspect,
            target_mode,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn step_frame_with_capture_ts(
        &mut self,
        now_ms: f64,
        left_point: Option<Point>,
        right_point: Option<Point>,
        angle_deg: Option<f64>,
        hand_present: bool,
        gesture: Option<&str>,
        frame_latency_ms: Option<f64>,
        captured_at_ms: Option<f64>,
        aspect: f64,
        target_mode: &str,
    ) -> Result<Value, PerceptionError> {
        check_finite(now_ms, "now_ms")?;
        check_finite(aspect, "aspect")?;
        assert_fixture_only(Some(target_mode), self.fixture_only, None, false)?;

        let dt_s = self
            .last_tick_ms
            .map(|prev| ((now_ms - prev) / 1000.0).max(1e-3))
            .unwrap_or(1.0 / 30.0);
        self.last_tick_ms = Some(now_ms);

        let computed_latency_ms = match frame_latency_ms {
            Some(lat) => check_finite(lat, "frame_latency_ms")?.max(0.0),
            None => match captured_at_ms {
                Some(cap) => (now_ms - check_finite(cap, "captured_at_ms")?).max(0.0),
                None => 0.0,
            },
        };

        if gesture == Some("fist_stop") {
            self.steer = 0.0;
            self.active = false;
            self.stopped_reason = Some("fist_stop".into());
            let resolved = self
                .bindings
                .resolve("fist_stop", self.profile_id.as_deref(), Some(&self.mode));
            let action = resolved
                .as_ref()
                .and_then(|b| b.action.clone())
                .unwrap_or_else(|| "control.emergency_stop".into());
            let params = resolved.map(|b| b.params).unwrap_or_default();
            return Ok(json!({
                "active": false,
                "send_input": true,
                "steer": 0.0,
                "angle_deg": 0.0,
                "gesture": "fist_stop",
                "action": action,
                "params": params,
                "stopped_reason": "fist_stop",
                "over_steer_guarded": false,
                "latency_ms": (computed_latency_ms * 100.0).round() / 100.0,
                "control_budget_ms": self.control_budget_ms,
                "fixture_only": self.fixture_only,
                "now_ms": now_ms,
            }));
        }

        let has_pose = hand_present && (angle_deg.is_some() || (left_point.is_some() && right_point.is_some()));
        if !has_pose {
            let timed_out = self
                .last_valid_ms
                .map(|lv| (now_ms - lv) >= self.hand_loss_timeout_ms)
                .unwrap_or(false);
            let was_active = self.active;
            self.steer = 0.0;
            self.active = false;
            self.stopped_reason = Some(
                if timed_out {
                    "hand_loss_timeout"
                } else {
                    "hand_out_of_frame"
                }
                .into(),
            );
            return Ok(json!({
                "active": false,
                "send_input": false,
                "was_active": was_active,
                "steer": 0.0,
                "stopped_reason": self.stopped_reason,
                "over_steer_guarded": false,
                "control_budget_ms": self.control_budget_ms,
                "fixture_only": self.fixture_only,
                "now_ms": now_ms,
            }));
        }

        let ang = match (angle_deg, left_point, right_point) {
            (Some(a), _, _) => check_finite(a, "angle_deg")? - self.zero_offset_deg,
            (None, Some(lp), Some(rp)) => {
                check_finite(lp.x, "left_point.x")?;
                check_finite(lp.y, "left_point.y")?;
                check_finite(rp.x, "right_point.x")?;
                check_finite(rp.y, "right_point.y")?;
                compute_wheel_angle_deg(lp, rp, aspect, self.zero_offset_deg)
            }
            _ => {
                return Err(PerceptionError::InvalidInput {
                    field: "steering_pose".into(),
                    detail: "missing angle_deg or left/right points".into(),
                });
            }
        };
        let latency_ms = computed_latency_ms;
        let severe_limit = self.control_budget_ms * self.severe_latency_multiplier;
        if latency_ms > severe_limit {
            self.steer = ((self.steer * 0.5) * 10000.0).round() / 10000.0;
            return Ok(json!({
                "active": self.active,
                "send_input": false,
                "steer": self.steer,
                "angle_deg": (ang * 10000.0).round() / 10000.0,
                "over_steer_guarded": true,
                "guard_reason": "latency_severely_above_budget",
                "latency_ms": (latency_ms * 100.0).round() / 100.0,
                "control_budget_ms": self.control_budget_ms,
                "fixture_only": self.fixture_only,
                "now_ms": now_ms,
            }));
        }

        let mut raw_steer = if ang.abs() <= self.dead_zone_deg {
            0.0
        } else {
            let eff = (ang.abs() - self.dead_zone_deg) / (self.max_angle_deg - self.dead_zone_deg).max(1.0);
            clamp(eff * self.sensitivity, 0.0, 1.0).copysign(ang)
        };
        if self.invert {
            raw_steer = -raw_steer;
        }

        let mut over_steer_guarded = false;
        let mut guard_reason: Option<&str> = None;
        let mut alpha = self.smoothing;
        if latency_ms > self.control_budget_ms {
            over_steer_guarded = true;
            guard_reason = Some("latency_above_budget");
            let ratio = self.control_budget_ms / latency_ms.max(1e-6);
            alpha = alpha.min((alpha * ratio * 0.5).max(0.05));
        }

        let blended = self.steer + alpha * (raw_steer - self.steer);
        let mut max_delta = self.max_steer_rate_per_s * dt_s;
        if over_steer_guarded {
            max_delta *= 0.5;
        }
        let delta = clamp(blended - self.steer, -max_delta, max_delta);
        self.steer = (clamp(self.steer + delta, -1.0, 1.0) * 10000.0).round() / 10000.0;
        self.active = true;
        self.stopped_reason = None;
        self.last_valid_ms = Some(now_ms);

        let gname = gesture.unwrap_or("plate_steer");
        let resolved = self
            .bindings
            .resolve(gname, self.profile_id.as_deref(), Some(&self.mode));
        let action = resolved
            .as_ref()
            .and_then(|b| b.action.clone())
            .unwrap_or_else(|| "viewport.steer".into());
        let params = resolved.map(|b| b.params).unwrap_or_default();
        assert_fixture_only(Some(target_mode), self.fixture_only, Some(&action), false)?;

        Ok(json!({
            "active": true,
            "send_input": true,
            "steer": self.steer,
            "raw_steer": (raw_steer * 10000.0).round() / 10000.0,
            "angle_deg": (ang * 10000.0).round() / 10000.0,
            "gesture": gname,
            "action": action,
            "params": params,
            "over_steer_guarded": over_steer_guarded,
            "guard_reason": guard_reason,
            "latency_ms": (latency_ms * 100.0).round() / 100.0,
            "control_budget_ms": self.control_budget_ms,
            "fixture_only": self.fixture_only,
            "now_ms": now_ms,
        }))
    }
}

// ---------------------------------------------------------------------------
// Attention Row Derivers: point/hover, gaze, struggle (`gesture_tracker.py`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CursorSample {
    pub actor: String,
    pub x: f64,
    pub y: f64,
    pub time: f64,
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub display_id: Option<String>,
    #[serde(default)]
    pub pinched: bool,
}

pub fn point_and_hover_from_cursors(
    samples: &[CursorSample],
    point_radius_px: f64,
    hover_dwell_s: f64,
    hover_radius_px: f64,
    default_display_id: &str,
) -> Vec<Value> {
    let mut by_actor: BTreeMap<&str, Vec<&CursorSample>> = BTreeMap::new();
    for s in samples {
        if !s.actor.trim().is_empty() && s.x.is_finite() && s.y.is_finite() && s.time.is_finite() {
            by_actor.entry(s.actor.as_str()).or_default().push(s);
        }
    }
    let mut out = Vec::new();
    for (actor, mut pts) in by_actor {
        pts.sort_by(|a, b| a.time.total_cmp(&b.time));
        let newest = pts[pts.len() - 1];
        let pt_id = format!("attn:point:{actor}:{}", (newest.time * 1000.0).round() as i64);
        out.push(json!({
            "id": pt_id,
            "actor": actor,
            "kind": "point",
            "region": {
                "space": "display",
                "display_id": newest.display_id.as_deref().unwrap_or(default_display_id),
                "box": {
                    "x": ((newest.x - point_radius_px) * 100.0).round() / 100.0,
                    "y": ((newest.y - point_radius_px) * 100.0).round() / 100.0,
                    "width": (point_radius_px * 200.0).round() / 100.0,
                    "height": (point_radius_px * 200.0).round() / 100.0,
                }
            },
            "time": newest.time,
            "updated_at": newest.time,
            "cursor_id": newest.id,
            "pinched": newest.pinched,
        }));

        let mut anchor = (pts[0].x, pts[0].y);
        let mut start_t = pts[0].time;
        let mut cluster = vec![pts[0]];
        let flush = |cl: &[&CursorSample], t0: f64, t1: f64, dest: &mut Vec<Value>| {
            if (t1 - t0) + 1e-9 < hover_dwell_s || cl.len() < 2 {
                return;
            }
            let cx = cl.iter().map(|p| p.x).sum::<f64>() / cl.len() as f64;
            let cy = cl.iter().map(|p| p.y).sum::<f64>() / cl.len() as f64;
            let hv_id = format!("attn:hover:{actor}:{}", (t1 * 1000.0).round() as i64);
            dest.push(json!({
                "id": hv_id,
                "actor": actor,
                "kind": "hover",
                "region": {
                    "space": "display",
                    "display_id": cl[cl.len() - 1].display_id.as_deref().unwrap_or(default_display_id),
                    "box": {
                        "x": ((cx - hover_radius_px) * 100.0).round() / 100.0,
                        "y": ((cy - hover_radius_px) * 100.0).round() / 100.0,
                        "width": (hover_radius_px * 200.0).round() / 100.0,
                        "height": (hover_radius_px * 200.0).round() / 100.0,
                    }
                },
                "time": t1,
                "updated_at": t1,
                "dwell_s": ((t1 - t0) * 1000.0).round() / 1000.0,
                "cursor_id": cl[cl.len() - 1].id,
            }));
        };
        for &s in pts.iter().skip(1) {
            if (s.x - anchor.0).hypot(s.y - anchor.1) <= hover_radius_px {
                cluster.push(s);
            } else {
                let prev_t = cluster[cluster.len() - 1].time;
                flush(&cluster, start_t, prev_t, &mut out);
                anchor = (s.x, s.y);
                start_t = s.time;
                cluster = vec![s];
            }
        }
        let end_t = cluster[cluster.len() - 1].time;
        flush(&cluster, start_t, end_t, &mut out);
    }
    out
}

pub fn gaze_to_attention_row(
    actor: &str,
    sample_or_point: Point,
    calibrator: Option<&AffineGazeCalibrator>,
    surface_size: (f64, f64),
    display_id: &str,
    radius_px: f64,
    time_s: f64,
) -> Result<Value, PerceptionError> {
    if actor.trim().is_empty() {
        return Err(PerceptionError::InvalidInput {
            field: "actor".into(),
            detail: "gaze_to_attention_row requires non-empty actor".into(),
        });
    }
    let norm = match calibrator {
        Some(cal) => {
            if !cal.ready {
                return Err(PerceptionError::InvalidInput {
                    field: "calibrator".into(),
                    detail: "AffineGazeCalibrator is not calibrated (ready=false)".into(),
                });
            }
            cal.predict(sample_or_point)
        }
        None => sample_or_point,
    };
    let (sw, sh) = surface_size;
    let px = clamp(norm.x, 0.0, 1.0) * sw;
    let py = clamp(norm.y, 0.0, 1.0) * sh;
    let x0 = clamp(px - radius_px, 0.0, sw);
    let y0 = clamp(py - radius_px, 0.0, sh);
    let x1 = clamp(px + radius_px, 0.0, sw);
    let y1 = clamp(py + radius_px, 0.0, sh);
    let row_id = format!("attn:gaze:{}:{}", actor.trim(), (time_s * 1000.0).round() as i64);
    Ok(json!({
        "id": row_id,
        "actor": actor.trim(),
        "kind": "gaze",
        "region": {
            "space": "display",
            "display_id": display_id,
            "display_width": (sw * 100.0).round() / 100.0,
            "display_height": (sh * 100.0).round() / 100.0,
            "box": {
                "x": (x0 * 100.0).round() / 100.0,
                "y": (y0 * 100.0).round() / 100.0,
                "width": ((x1 - x0).max(1.0) * 100.0).round() / 100.0,
                "height": ((y1 - y0).max(1.0) * 100.0).round() / 100.0,
            }
        },
        "time": time_s,
        "updated_at": time_s,
        "normalized_gaze": {
            "x": (norm.x * 10000.0).round() / 10000.0,
            "y": (norm.y * 10000.0).round() / 10000.0,
        }
    }))
}

pub fn detect_struggle_from_cursors(
    samples: &[CursorSample],
    min_dwell_s: f64,
    dwell_radius_px: f64,
    min_reversals: usize,
    min_path_px: f64,
    default_display_id: &str,
) -> Vec<Value> {
    detect_struggle_from_cursors_with_formula(
        samples,
        min_dwell_s,
        dwell_radius_px,
        min_reversals,
        min_path_px,
        default_display_id,
        None,
    )
}

pub fn detect_struggle_from_cursors_with_formula(
    samples: &[CursorSample],
    min_dwell_s: f64,
    dwell_radius_px: f64,
    min_reversals: usize,
    min_path_px: f64,
    default_display_id: &str,
    formula: Option<&str>,
) -> Vec<Value> {
    let mut by_actor: BTreeMap<&str, Vec<&CursorSample>> = BTreeMap::new();
    for s in samples {
        if !s.actor.trim().is_empty() && s.x.is_finite() && s.y.is_finite() && s.time.is_finite() {
            by_actor.entry(s.actor.as_str()).or_default().push(s);
        }
    }
    let mut out = Vec::new();
    let max_spread_px = dwell_radius_px * 4.0;
    for (actor, mut pts) in by_actor {
        if pts.len() < 4 {
            continue;
        }
        pts.sort_by(|a, b| a.time.total_cmp(&b.time));
        let span_s = pts[pts.len() - 1].time - pts[0].time;
        let mut reversals = 0usize;
        let mut path_px = 0.0_f64;
        let mut prev_v: Option<(f64, f64)> = None;
        for i in 1..pts.len() {
            let vx = pts[i].x - pts[i - 1].x;
            let vy = pts[i].y - pts[i - 1].y;
            let seg = vx.hypot(vy);
            if seg < 1.0 {
                continue;
            }
            path_px += seg;
            if let Some((pvx, pvy)) = prev_v {
                if pvx * vx + pvy * vy < 0.0 {
                    reversals += 1;
                }
            }
            prev_v = Some((vx, vy));
        }
        let min_x = pts.iter().map(|p| p.x).fold(f64::INFINITY, f64::min);
        let max_x = pts.iter().map(|p| p.x).fold(f64::NEG_INFINITY, f64::max);
        let min_y = pts.iter().map(|p| p.y).fold(f64::INFINITY, f64::min);
        let max_y = pts.iter().map(|p| p.y).fold(f64::NEG_INFINITY, f64::max);
        let spread = (max_x - min_x).hypot(max_y - min_y);

        let matched = if let Some(expr) = formula.filter(|s| !s.trim().is_empty()) {
            let mut vars = HashMap::new();
            vars.insert("dwell_s".into(), span_s);
            vars.insert("direction_reversals".into(), reversals as f64);
            vars.insert("path_px".into(), path_px);
            vars.insert("spread_px".into(), spread);
            vars.insert("max_spread_px".into(), max_spread_px);
            vars.insert("min_dwell_s".into(), min_dwell_s);
            vars.insert("min_reversals".into(), min_reversals as f64);
            vars.insert("min_path_px".into(), min_path_px);
            crate::multimodal_fsm::evaluate_blendshape_formula(expr, &vars).unwrap_or(false)
        } else {
            span_s + 1e-9 >= min_dwell_s
                && reversals >= min_reversals
                && path_px >= min_path_px
                && spread <= max_spread_px
        };

        if matched {
            let t_last = pts[pts.len() - 1].time;
            let row_id = format!("attn:struggle:{actor}:{}", (t_last * 1000.0).round() as i64);
            out.push(json!({
                "id": row_id,
                "actor": actor,
                "kind": "struggle",
                "evaluated_by": if formula.is_some() { "formula-eval" } else { "rust-native" },
                "region": {
                    "space": "display",
                    "display_id": pts[pts.len() - 1].display_id.as_deref().unwrap_or(default_display_id),
                    "box": {
                        "x": (min_x * 100.0).round() / 100.0,
                        "y": (min_y * 100.0).round() / 100.0,
                        "width": ((max_x - min_x).max(12.0) * 100.0).round() / 100.0,
                        "height": ((max_y - min_y).max(12.0) * 100.0).round() / 100.0,
                    }
                },
                "time": t_last,
                "updated_at": t_last,
                "metrics": {
                    "dwell_s": (span_s * 1000.0).round() / 1000.0,
                    "direction_reversals": reversals,
                    "path_px": (path_px * 100.0).round() / 100.0,
                    "spread_px": (spread * 100.0).round() / 100.0,
                }
            }));
        }
    }
    out
}

// ---------------------------------------------------------------------------
// fingers.py parity: hand_plate_angle_deg, AppTargetedSink, HandVerb3DEvaluator, FingerTracker
// ---------------------------------------------------------------------------

fn dist2(a: Point3D, b: Point3D, aspect: f64) -> f64 {
    ((a.x - b.x) * aspect).hypot(a.y - b.y)
}

fn lm_mirrored_xyz(lm: Point3D) -> [f64; 3] {
    [1.0 - lm.x, lm.y, lm.z]
}

fn dist3(a: [f64; 3], b: [f64; 3]) -> f64 {
    let dx = a[0] - b[0];
    let dy = a[1] - b[1];
    let dz = a[2] - b[2];
    (dx * dx + dy * dy + dz * dz).sqrt()
}

pub fn hand_plate_angle_deg(
    hands: &[Vec<Point3D>],
    aspect: f64,
    zero_offset_deg: f64,
) -> Option<f64> {
    if hands.is_empty() {
        return None;
    }
    let (left_pt, right_pt) = if hands.len() >= 2 && hands[0].len() > 9 && hands[1].len() > 9 {
        let mut centers: Vec<Point> = hands[..2]
            .iter()
            .map(|lms| Point {
                x: 1.0 - (lms[0].x + lms[9].x) * 0.5,
                y: (lms[0].y + lms[9].y) * 0.5,
            })
            .collect();
        centers.sort_by(|a, b| a.x.total_cmp(&b.x));
        (centers[0], centers[1])
    } else if hands[0].len() > 17 {
        let lms = &hands[0];
        (
            Point {
                x: 1.0 - lms[5].x,
                y: lms[5].y,
            },
            Point {
                x: 1.0 - lms[17].x,
                y: lms[17].y,
            },
        )
    } else {
        return None;
    };
    Some(compute_wheel_angle_deg(left_pt, right_pt, aspect, zero_offset_deg))
}

fn finger_extension_ratios(lms: &[Point3D], aspect: f64) -> HashMap<&'static str, f64> {
    let mut out = HashMap::new();
    if lms.len() <= 20 {
        return out;
    }
    let wrist = lms[0];
    for (name, tip, mcp) in [("index", 8, 5), ("middle", 12, 9), ("ring", 16, 13), ("pinky", 20, 17)]
    {
        let mcp_d = dist2(wrist, lms[mcp], aspect).max(1e-6);
        out.insert(name, dist2(wrist, lms[tip], aspect) / mcp_d);
    }
    out
}

/// V72-1a/1b/1c bounded app-targeted event sink (NEVER posts global OS HID).
#[derive(Debug, Clone)]
pub struct AppTargetedSink {
    pub target_pid: Option<u32>,
    pub events: VecDeque<Value>,
    max_events: usize,
}

impl AppTargetedSink {
    pub fn new(target_pid: Option<u32>) -> Result<Self, PerceptionError> {
        if let Some(0) = target_pid {
            return Err(PerceptionError::InvalidInput {
                field: "target_pid".into(),
                detail: "target_pid must be positive".into(),
            });
        }
        Ok(Self {
            target_pid,
            events: VecDeque::with_capacity(128),
            max_events: 4096,
        })
    }

    pub fn emit(&mut self, mut event: Map<String, Value>) -> Value {
        event
            .entry("delivery_path")
            .or_insert_with(|| json!("app_targeted_pid"));
        if let Some(pid) = self.target_pid {
            event.entry("target_pid").or_insert_with(|| json!(pid));
        }
        let val = Value::Object(event);
        if self.events.len() >= self.max_events {
            self.events.pop_front();
        }
        self.events.push_back(val.clone());
        val
    }
}

/// V73 2g deterministic evaluator for 3D hand cursor verbs (`point`, `target`, `path`, `volume`).
#[derive(Debug, Clone)]
pub struct HandVerb3DEvaluator {
    dwell_anchor: HashMap<String, ([f64; 3], f64)>,
    path_points: HashMap<String, Vec<[f64; 3]>>,
    pub max_path_points: usize,
}

impl Default for HandVerb3DEvaluator {
    fn default() -> Self {
        Self {
            dwell_anchor: HashMap::new(),
            path_points: HashMap::new(),
            max_path_points: 256,
        }
    }
}

impl HandVerb3DEvaluator {
    pub fn evaluate(
        &mut self,
        hands: &[(String, Vec<Point3D>)],
        aspect: f64,
        now: f64,
        pinched_by_hand: &HashMap<String, bool>,
    ) -> Vec<Value> {
        let mut frame_events = Vec::new();
        let mut seen_hands = HashSet::new();

        for (hand, lms) in hands {
            if lms.len() <= 20 {
                continue;
            }
            seen_hands.insert(hand.clone());
            let ratios = finger_extension_ratios(lms, aspect);
            let is_pinched = pinched_by_hand.get(hand).copied().unwrap_or(false);

            // 1. point verb (3D unit ray MCP 5 -> tip 8)
            let is_pointing = ratios.get("index").copied().unwrap_or(0.0) >= 1.35
                && ratios.get("middle").copied().unwrap_or(9.0) <= 1.15
                && ratios.get("ring").copied().unwrap_or(9.0) <= 1.15
                && ratios.get("pinky").copied().unwrap_or(9.0) <= 1.15;
            if is_pointing {
                let origin = lm_mirrored_xyz(lms[5]);
                let tip = lm_mirrored_xyz(lms[8]);
                let dx = tip[0] - origin[0];
                let dy = tip[1] - origin[1];
                let dz = tip[2] - origin[2];
                let norm = (dx * dx + dy * dy + dz * dz).sqrt().max(1e-12);
                frame_events.push(json!({
                    "verb_id": "verb:3d:point",
                    "verb": "point",
                    "hand": hand,
                    "timestamp": now,
                    "origin": origin,
                    "tip": tip,
                    "direction": [dx / norm, dy / norm, dz / norm],
                }));
            }

            // 2. target verb (pinch confirm or 0.35s dwell within 0.035 jitter)
            let pt = lm_mirrored_xyz(lms[8]);
            if is_pinched {
                self.dwell_anchor.insert(hand.clone(), (pt, now));
                frame_events.push(json!({
                    "verb_id": "verb:3d:target",
                    "verb": "target",
                    "hand": hand,
                    "timestamp": now,
                    "point": pt,
                    "locked_by": "pinch",
                    "dwell_s": 0.0,
                }));
            } else if is_pointing {
                match self.dwell_anchor.get(hand).copied() {
                    Some((prev_pt, since)) if dist3(prev_pt, pt) <= 0.035 => {
                        let elapsed = now - since;
                        if elapsed >= 0.35 {
                            frame_events.push(json!({
                                "verb_id": "verb:3d:target",
                                "verb": "target",
                                "hand": hand,
                                "timestamp": now,
                                "point": pt,
                                "locked_by": "dwell",
                                "dwell_s": (elapsed * 10000.0).round() / 10000.0,
                            }));
                        }
                    }
                    _ => {
                        self.dwell_anchor.insert(hand.clone(), (pt, now));
                    }
                }
            } else {
                self.dwell_anchor.remove(hand);
            }

            // 3. path verb (3D polyline trail while pinching or pointing)
            if is_pinched || is_pointing {
                let pts = self.path_points.entry(hand.clone()).or_default();
                let should_add = pts.last().map(|&last| dist3(last, pt) >= 0.015).unwrap_or(true);
                if should_add && pts.len() < self.max_path_points {
                    pts.push(pt);
                }
                if pts.len() >= 2 {
                    let len3: f64 = pts.windows(2).map(|w| dist3(w[0], w[1])).sum();
                    frame_events.push(json!({
                        "verb_id": "verb:3d:path",
                        "verb": "path",
                        "hand": hand,
                        "timestamp": now,
                        "points": pts,
                        "point_count": pts.len(),
                        "length_3d": (len3 * 1e6).round() / 1e6,
                        "closed": false,
                    }));
                }
            } else if let Some(pts) = self.path_points.remove(hand) {
                if pts.len() >= 2 {
                    let len3: f64 = pts.windows(2).map(|w| dist3(w[0], w[1])).sum();
                    frame_events.push(json!({
                        "verb_id": "verb:3d:path",
                        "verb": "path",
                        "hand": hand,
                        "timestamp": now,
                        "points": pts,
                        "point_count": pts.len(),
                        "length_3d": (len3 * 1e6).round() / 1e6,
                        "closed": true,
                    }));
                }
            }
        }

        self.dwell_anchor.retain(|k, _| seen_hands.contains(k));
        self.path_points.retain(|k, _| seen_hands.contains(k));

        // 4. Two-hand volume verb (3D bounding box)
        let valid_hands: Vec<&(String, Vec<Point3D>)> =
            hands.iter().filter(|(_, lms)| lms.len() > 20).collect();
        if valid_hands.len() >= 2 {
            let a = lm_mirrored_xyz(valid_hands[0].1[8]);
            let b = lm_mirrored_xyz(valid_hands[1].1[8]);
            let mn = [a[0].min(b[0]), a[1].min(b[1]), a[2].min(b[2])];
            let mx = [a[0].max(b[0]), a[1].max(b[1]), a[2].max(b[2])];
            let ext = [mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2]];
            if ext[0].max(ext[1]).max(ext[2]) >= 0.04 {
                let center = [
                    (mn[0] + mx[0]) * 0.5,
                    (mn[1] + mx[1]) * 0.5,
                    (mn[2] + mx[2]) * 0.5,
                ];
                frame_events.push(json!({
                    "verb_id": "verb:3d:volume",
                    "verb": "volume",
                    "hands": [valid_hands[0].0, valid_hands[1].0],
                    "timestamp": now,
                    "min": mn,
                    "max": mx,
                    "center": center,
                    "extent": ext,
                    "volume_units": ext[0] * ext[1] * ext[2],
                }));
            }
        }

        frame_events
    }
}

/// Open-DATA settings loaded from `read-data/settings.json` for `FingerTracker`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PinchThresholds {
    #[serde(default = "default_pinch_close")]
    pub close: f64,
    #[serde(default = "default_pinch_open")]
    pub open: f64,
}
fn default_pinch_close() -> f64 { 0.30 }
fn default_pinch_open() -> f64 { 0.45 }
impl Default for PinchThresholds {
    fn default() -> Self {
        Self { close: default_pinch_close(), open: default_pinch_open() }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScrollGestureConfig {
    #[serde(default = "default_ext_ratio")]
    pub extension_ratio: f64,
    #[serde(default = "default_curl_ratio")]
    pub curl_ratio: f64,
    #[serde(default = "default_deadzone_px")]
    pub deadzone_px: f64,
    #[serde(default = "default_scroll_gain")]
    pub gain: f64,
    #[serde(default = "default_max_delta")]
    pub max_delta_per_frame: f64,
    #[serde(default)]
    pub invert: bool,
}
fn default_ext_ratio() -> f64 { 1.35 }
fn default_curl_ratio() -> f64 { 1.15 }
fn default_deadzone_px() -> f64 { 4.0 }
fn default_scroll_gain() -> f64 { 1.2 }
fn default_max_delta() -> f64 { 48.0 }
impl Default for ScrollGestureConfig {
    fn default() -> Self {
        Self {
            extension_ratio: default_ext_ratio(),
            curl_ratio: default_curl_ratio(),
            deadzone_px: default_deadzone_px(),
            gain: default_scroll_gain(),
            max_delta_per_frame: default_max_delta(),
            invert: false,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PalmPauseConfig {
    #[serde(default = "default_four")]
    pub open_fingers_min: usize,
    #[serde(default = "default_ext_ratio")]
    pub extension_ratio: f64,
    #[serde(default = "default_palm_dwell")]
    pub dwell_seconds: f64,
    #[serde(default = "default_palm_cooldown")]
    pub cooldown_seconds: f64,
}
fn default_four() -> usize { 4 }
fn default_palm_dwell() -> f64 { 0.65 }
fn default_palm_cooldown() -> f64 { 0.8 }
impl Default for PalmPauseConfig {
    fn default() -> Self {
        Self {
            open_fingers_min: default_four(),
            extension_ratio: default_ext_ratio(),
            dwell_seconds: default_palm_dwell(),
            cooldown_seconds: default_palm_cooldown(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PalmDragConfig {
    #[serde(default = "default_four")]
    pub closed_fingers_min: usize,
    #[serde(default = "default_drag_curl")]
    pub curl_ratio: f64,
    #[serde(default = "default_min_move_px")]
    pub min_move_px: f64,
}
fn default_drag_curl() -> f64 { 0.95 }
fn default_min_move_px() -> f64 { 2.5 }
impl Default for PalmDragConfig {
    fn default() -> Self {
        Self {
            closed_fingers_min: default_four(),
            curl_ratio: default_drag_curl(),
            min_move_px: default_min_move_px(),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct AppTargetedGesturesConfig {
    #[serde(default)]
    pub scroll: ScrollGestureConfig,
    #[serde(default)]
    pub palm_pause: PalmPauseConfig,
    #[serde(default)]
    pub palm_drag: PalmDragConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FingerTrackerSettings {
    #[serde(default = "default_fingertips")]
    pub fingertips: BTreeMap<String, usize>,
    #[serde(default)]
    pub pinch: PinchThresholds,
    #[serde(default = "default_smooth")]
    pub smooth: f64,
    #[serde(default = "default_grab_radius")]
    pub grab_radius_points: f64,
    #[serde(default)]
    pub app_targeted_gestures: AppTargetedGesturesConfig,
    #[serde(default)]
    pub verbs_3d: Vec<Value>,
}
fn default_smooth() -> f64 { 0.5 }
fn default_grab_radius() -> f64 { 90.0 }
fn default_fingertips() -> BTreeMap<String, usize> {
    let mut m = BTreeMap::new();
    m.insert("thumb".into(), 4);
    m.insert("index".into(), 8);
    m.insert("middle".into(), 12);
    m.insert("ring".into(), 16);
    m.insert("pinky".into(), 20);
    m
}
impl Default for FingerTrackerSettings {
    fn default() -> Self {
        Self {
            fingertips: default_fingertips(),
            pinch: PinchThresholds::default(),
            smooth: default_smooth(),
            grab_radius_points: default_grab_radius(),
            app_targeted_gestures: AppTargetedGesturesConfig::default(),
            verbs_3d: Vec::new(),
        }
    }
}

/// Core stateful fingertip cursor + V72 app-targeted gesture tracker (`fingers.py::FingerTracker`).
pub struct FingerTracker {
    pub person: String,
    pub mode: String,
    pub fixture_only: bool,
    pub bounds: (f64, f64, f64, f64), // (x0, y0, width, height)
    pub settings: FingerTrackerSettings,
    pub alpha: f64,
    pub pinch_close: f64,
    pub pinch_open: f64,
    pub grab_radius: f64,
    pub smooth: HashMap<String, (f64, f64)>,
    pub pinched: HashMap<String, bool>,
    pub clicks: HashMap<String, u64>,
    pub paused: bool,
    palm_open_since: HashMap<String, f64>,
    palm_pause_cooldown_until: HashMap<String, f64>,
    scroll_prev: HashMap<String, (f64, f64)>,
    palm_drag_active: HashMap<String, (f64, f64)>,
    pub app_sink: AppTargetedSink,
    pub verb_3d: HandVerb3DEvaluator,
}

impl FingerTracker {
    pub fn new(
        person: &str,
        mode: &str,
        fixture_only: bool,
        bounds: (f64, f64, f64, f64),
        target_pid: Option<u32>,
    ) -> Result<Self, PerceptionError> {
        Self::from_settings(
            person,
            mode,
            fixture_only,
            bounds,
            target_pid,
            FingerTrackerSettings::default(),
        )
    }

    pub fn from_settings(
        person: &str,
        mode: &str,
        fixture_only: bool,
        bounds: (f64, f64, f64, f64),
        target_pid: Option<u32>,
        settings: FingerTrackerSettings,
    ) -> Result<Self, PerceptionError> {
        let fix = fixture_only || mode == "fixture";
        if fix && mode == "system" {
            return Err(PerceptionError::GlobalInputRefused {
                detail: "fixture-only fence: FingerTracker refuses mode='system'".into(),
            });
        }
        let mut verb_3d = HandVerb3DEvaluator::default();
        for v in &settings.verbs_3d {
            if v.get("verb").and_then(|x| x.as_str()) == Some("path") {
                if let Some(mp) = v.get("max_points").and_then(|x| x.as_u64()) {
                    verb_3d.max_path_points = (mp as usize).clamp(2, 4096);
                }
            }
        }
        let alpha = clamp(settings.smooth, 0.01, 1.0);
        let pinch_close = settings.pinch.close;
        let pinch_open = settings.pinch.open;
        let grab_radius = settings.grab_radius_points;
        Ok(Self {
            person: person.into(),
            mode: mode.into(),
            fixture_only: fix,
            bounds,
            settings,
            alpha,
            pinch_close,
            pinch_open,
            grab_radius,
            smooth: HashMap::new(),
            pinched: HashMap::new(),
            clicks: HashMap::new(),
            paused: false,
            palm_open_since: HashMap::new(),
            palm_pause_cooldown_until: HashMap::new(),
            scroll_prev: HashMap::new(),
            palm_drag_active: HashMap::new(),
            app_sink: AppTargetedSink::new(target_pid)?,
            verb_3d,
        })
    }

    fn to_screen(&self, lm: Point3D) -> (f64, f64) {
        let (x0, y0, w, h) = self.bounds;
        (x0 + (1.0 - lm.x) * w, y0 + lm.y * h)
    }

    fn clear_hand_pinches(&mut self, hand: &str) {
        let prefix = format!("{}:{hand}-", self.person);
        for (cid, state) in self.pinched.iter_mut() {
            if cid.starts_with(&prefix) {
                *state = false;
            }
        }
    }

    /// Process one frame of tracked hands (`(hand_label "L"|"R", 21 landmarks)`).
    pub fn step(
        &mut self,
        hands: &[(String, Vec<Point3D>)],
        aspect: f64,
        now: f64,
    ) -> Result<Value, PerceptionError> {
        check_finite(aspect, "aspect")?;
        check_finite(now, "now")?;
        let fingertips: Vec<(String, usize)> = self
            .settings
            .fingertips
            .iter()
            .map(|(k, &v)| (k.clone(), v))
            .collect();
        let scroll_cfg = self.settings.app_targeted_gestures.scroll.clone();
        let pause_cfg = self.settings.app_targeted_gestures.palm_pause.clone();
        let drag_cfg = self.settings.app_targeted_gestures.palm_drag.clone();

        let mut cursor_rows = Vec::new();
        let mut gesture_events = Vec::new();
        let mut pinched_by_hand = HashMap::new();
        let mut seen_hands = HashSet::new();

        for (hand, lms) in hands {
            if lms.len() <= 20 {
                continue;
            }
            seen_hands.insert(hand.clone());
            let scale = dist2(lms[0], lms[9], aspect).max(1e-6);
            let mut index_pinched = false;
            for (fname, idx) in &fingertips {
                if *idx >= lms.len() {
                    continue;
                }
                let cid = format!("{}:{hand}-{fname}", self.person);
                let (mut sx, mut sy) = self.to_screen(lms[*idx]);
                if let Some(&(ox, oy)) = self.smooth.get(&cid) {
                    sx = self.alpha * sx + (1.0 - self.alpha) * ox;
                    sy = self.alpha * sy + (1.0 - self.alpha) * oy;
                }
                self.smooth.insert(cid.clone(), (sx, sy));
                let was = self.pinched.get(&cid).copied().unwrap_or(false);
                let pinch_now = if !self.paused && fname != "thumb" {
                    let ratio = dist2(lms[4], lms[*idx], aspect) / scale;
                    ratio < self.pinch_close || (was && ratio < self.pinch_open)
                } else {
                    false
                };
                if fname == "index" && pinch_now {
                    index_pinched = true;
                }
                self.pinched.insert(cid.clone(), pinch_now);
                if pinch_now && !was {
                    *self.clicks.entry(cid.clone()).or_insert(0) += 1;
                }
                cursor_rows.push(json!({
                    "id": cid,
                    "actor": self.person,
                    "actor_kind": "person",
                    "source": "finger",
                    "mode": self.mode,
                    "x": sx,
                    "y": sy,
                    "pinched": pinch_now,
                    "clicks": self.clicks.get(&cid).copied().unwrap_or(0),
                }));
            }
            pinched_by_hand.insert(hand.clone(), index_pinched);

            // V72-1a/1b/1c App-targeted palm pause, two-finger scroll, palm drag
            let ratios = finger_extension_ratios(lms, aspect);
            let palm_lm = Point3D {
                x: (lms[0].x + lms[9].x) * 0.5,
                y: (lms[0].y + lms[9].y) * 0.5,
                z: (lms[0].z + lms[9].z) * 0.5,
            };
            let (palm_x, palm_y) = self.to_screen(palm_lm);

            let open_cnt = ratios
                .values()
                .filter(|&&r| r >= pause_cfg.extension_ratio)
                .count();
            if open_cnt >= pause_cfg.open_fingers_min {
                if now >= self.palm_pause_cooldown_until.get(hand).copied().unwrap_or(0.0) {
                    let started = *self.palm_open_since.entry(hand.clone()).or_insert(now);
                    if now - started >= pause_cfg.dwell_seconds {
                        self.paused = !self.paused;
                        self.palm_open_since.remove(hand);
                        self.palm_pause_cooldown_until
                            .insert(hand.clone(), now + pause_cfg.cooldown_seconds);
                        if self.paused {
                            self.clear_hand_pinches(hand);
                        }
                        let mut ev = Map::new();
                        ev.insert("kind".into(), json!("palm_pause"));
                        ev.insert("paused".into(), json!(self.paused));
                        ev.insert("hand".into(), json!(hand));
                        ev.insert("x".into(), json!((palm_x * 100.0).round() / 100.0));
                        ev.insert("y".into(), json!((palm_y * 100.0).round() / 100.0));
                        ev.insert("timestamp".into(), json!(now));
                        gesture_events.push(self.app_sink.emit(ev));
                    }
                }
                self.scroll_prev.remove(hand);
                if self.palm_drag_active.remove(hand).is_some() {
                    let mut ev = Map::new();
                    ev.insert("kind".into(), json!("palm_drag_end"));
                    ev.insert("hand".into(), json!(hand));
                    ev.insert("x".into(), json!((palm_x * 100.0).round() / 100.0));
                    ev.insert("y".into(), json!((palm_y * 100.0).round() / 100.0));
                    ev.insert("timestamp".into(), json!(now));
                    gesture_events.push(self.app_sink.emit(ev));
                }
                continue;
            } else {
                self.palm_open_since.remove(hand);
            }

            if self.paused {
                self.scroll_prev.remove(hand);
                self.clear_hand_pinches(hand);
                if self.palm_drag_active.remove(hand).is_some() {
                    let mut ev = Map::new();
                    ev.insert("kind".into(), json!("palm_drag_end"));
                    ev.insert("hand".into(), json!(hand));
                    ev.insert("x".into(), json!((palm_x * 100.0).round() / 100.0));
                    ev.insert("y".into(), json!((palm_y * 100.0).round() / 100.0));
                    ev.insert("reason".into(), json!("paused"));
                    ev.insert("timestamp".into(), json!(now));
                    gesture_events.push(self.app_sink.emit(ev));
                }
                continue;
            }

            let is_scroll = ratios.get("index").copied().unwrap_or(0.0) >= scroll_cfg.extension_ratio
                && ratios.get("middle").copied().unwrap_or(0.0) >= scroll_cfg.extension_ratio
                && ratios.get("ring").copied().unwrap_or(9.0) <= scroll_cfg.curl_ratio
                && ratios.get("pinky").copied().unwrap_or(9.0) <= scroll_cfg.curl_ratio;
            if is_scroll {
                let (ix, iy) = self.to_screen(lms[8]);
                let (mx, my) = self.to_screen(lms[12]);
                let (mid_x, mid_y) = ((ix + mx) * 0.5, (iy + my) * 0.5);
                if let Some((px, py)) = self.scroll_prev.insert(hand.clone(), (mid_x, mid_y)) {
                    let rdx = mid_x - px;
                    let rdy = mid_y - py;
                    if rdy.abs() >= scroll_cfg.deadzone_px || rdx.abs() >= scroll_cfg.deadzone_px {
                        let sign = if scroll_cfg.invert { -1.0 } else { 1.0 };
                        let mut ev = Map::new();
                        ev.insert("kind".into(), json!("scroll"));
                        ev.insert("hand".into(), json!(hand));
                        ev.insert(
                            "dx".into(),
                            json!(clamp(
                                sign * rdx * scroll_cfg.gain,
                                -scroll_cfg.max_delta_per_frame,
                                scroll_cfg.max_delta_per_frame
                            )),
                        );
                        ev.insert(
                            "dy".into(),
                            json!(clamp(
                                sign * rdy * scroll_cfg.gain,
                                -scroll_cfg.max_delta_per_frame,
                                scroll_cfg.max_delta_per_frame
                            )),
                        );
                        ev.insert("timestamp".into(), json!(now));
                        gesture_events.push(self.app_sink.emit(ev));
                    }
                }
                continue;
            } else {
                self.scroll_prev.remove(hand);
            }

            let curled_cnt = ratios.values().filter(|&&r| r <= drag_cfg.curl_ratio).count();
            if curled_cnt >= drag_cfg.closed_fingers_min {
                if let Some(&(ox, oy)) = self.palm_drag_active.get(hand) {
                    if (palm_x - ox).hypot(palm_y - oy) >= drag_cfg.min_move_px {
                        self.palm_drag_active.insert(hand.clone(), (palm_x, palm_y));
                        let mut ev = Map::new();
                        ev.insert("kind".into(), json!("palm_drag_move"));
                        ev.insert("hand".into(), json!(hand));
                        ev.insert("dx".into(), json!(((palm_x - ox) * 100.0).round() / 100.0));
                        ev.insert("dy".into(), json!(((palm_y - oy) * 100.0).round() / 100.0));
                        ev.insert("timestamp".into(), json!(now));
                        gesture_events.push(self.app_sink.emit(ev));
                    }
                } else {
                    self.palm_drag_active.insert(hand.clone(), (palm_x, palm_y));
                    let mut ev = Map::new();
                    ev.insert("kind".into(), json!("palm_drag_start"));
                    ev.insert("hand".into(), json!(hand));
                    ev.insert("x".into(), json!((palm_x * 100.0).round() / 100.0));
                    ev.insert("y".into(), json!((palm_y * 100.0).round() / 100.0));
                    ev.insert("timestamp".into(), json!(now));
                    gesture_events.push(self.app_sink.emit(ev));
                }
            } else if self.palm_drag_active.remove(hand).is_some() {
                let mut ev = Map::new();
                ev.insert("kind".into(), json!("palm_drag_end"));
                ev.insert("hand".into(), json!(hand));
                ev.insert("x".into(), json!((palm_x * 100.0).round() / 100.0));
                ev.insert("y".into(), json!((palm_y * 100.0).round() / 100.0));
                ev.insert("timestamp".into(), json!(now));
                gesture_events.push(self.app_sink.emit(ev));
            }
        }

        // Release active drags and pinches for any vanished/stale hands
        let vanished_drags: Vec<(String, (f64, f64))> = self
            .palm_drag_active
            .iter()
            .filter(|(h, _)| !seen_hands.contains(*h))
            .map(|(h, &pt)| (h.clone(), pt))
            .collect();
        for (h, (lx, ly)) in vanished_drags {
            self.palm_drag_active.remove(&h);
            let mut ev = Map::new();
            ev.insert("kind".into(), json!("palm_drag_end"));
            ev.insert("hand".into(), json!(h));
            ev.insert("x".into(), json!((lx * 100.0).round() / 100.0));
            ev.insert("y".into(), json!((ly * 100.0).round() / 100.0));
            ev.insert("reason".into(), json!("hand_lost"));
            ev.insert("timestamp".into(), json!(now));
            gesture_events.push(self.app_sink.emit(ev));
        }
        let stale_pinch_keys: Vec<String> = self
            .pinched
            .keys()
            .filter(|cid| {
                let Some(rest) = cid.strip_prefix(&format!("{}:", self.person)) else {
                    return false;
                };
                let hand_label = rest.split('-').next().unwrap_or("");
                !seen_hands.contains(hand_label)
            })
            .cloned()
            .collect();
        for cid in stale_pinch_keys {
            self.pinched.insert(cid, false);
        }

        self.scroll_prev.retain(|h, _| seen_hands.contains(h));
        self.palm_open_since.retain(|h, _| seen_hands.contains(h));
        let verbs_3d = if self.paused {
            Vec::new()
        } else {
            self.verb_3d.evaluate(hands, aspect, now, &pinched_by_hand)
        };

        Ok(json!({
            "cursors": cursor_rows,
            "gesture_events": gesture_events,
            "verbs_3d": verbs_3d,
            "paused": self.paused,
        }))
    }
}
