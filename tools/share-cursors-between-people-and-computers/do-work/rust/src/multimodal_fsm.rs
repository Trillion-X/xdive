//! Pure-Rust port of `multimodal_fsm.py` (1,007L) + `gaze_speech_fusion.py` (271L):
//! - `VectorOneEuroFilter` (isotropic 2D vector-speed 1-Euro + saccade breakout)
//! - `TargetHistoryBuffer` (1.5s bounded `VecDeque` ring buffer, 80ms pre-onset rollback,
//!   200ms post-click freeze, yield-to-mouse, 2.5s stuck-drag watchdog, `recent_fixation`)
//! - `stabilize_wink_blinks` (Kalidokit yaw-compensated differential wink guard)
//! - Safe recursive-descent boolean/arithmetic parser `evaluate_blendshape_formula`
//! - `MultimodalGestureFSM` (open-DATA `detectors`: `blink_hold`, `blink_sequence` for arbitrary N
//!   with prefix-safe disambiguation, `wink`, `blendshape_threshold`, `head_oscillation`, `combo`)
//! - `GazeSpeechFusionResolver` & `benchmark_gaze_candidates` (deictic "that one" fusion).

use crate::perception_error::{check_finite, clamp, PerceptionError};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, VecDeque};

pub const MAX_FORMULA_DEPTH: usize = 64;
pub const MAX_ROLLING_MEDIAN_FRAMES: usize = 1024;
pub const MAX_RING_BUFFER_CAPACITY: usize = 65_536;
use std::f64::consts::PI;

// ---------------------------------------------------------------------------
// 1. Isotropic 2D Vector-Speed 1-Euro Filter
// ---------------------------------------------------------------------------

fn one_euro_alpha(cutoff_hz: f64, dt_s: f64) -> f64 {
    let cutoff = cutoff_hz.max(1e-4);
    let tau = 1.0 / (2.0 * PI * cutoff);
    1.0 / (1.0 + tau / dt_s.max(1e-6))
}

#[derive(Debug, Clone)]
pub struct VectorOneEuroFilter {
    pub min_cutoff_hz: f64,
    pub beta: f64,
    pub d_cutoff_hz: f64,
    pub saccade_velocity_px_per_s: f64,
    x: Option<(f64, f64)>,
    dx: (f64, f64),
    t_ms: Option<f64>,
    pub last_speed_px_per_s: f64,
    pub is_saccade: bool,
}

impl VectorOneEuroFilter {
    pub fn new(
        min_cutoff_hz: f64,
        beta: f64,
        d_cutoff_hz: f64,
        saccade_velocity_px_per_s: f64,
    ) -> Self {
        Self {
            min_cutoff_hz,
            beta,
            d_cutoff_hz,
            saccade_velocity_px_per_s,
            x: None,
            dx: (0.0, 0.0),
            t_ms: None,
            last_speed_px_per_s: 0.0,
            is_saccade: false,
        }
    }

    pub fn reset(&mut self) {
        self.x = None;
        self.dx = (0.0, 0.0);
        self.t_ms = None;
        self.last_speed_px_per_s = 0.0;
        self.is_saccade = false;
    }

    pub fn filter(&mut self, px: f64, py: f64, ts: f64) -> Result<(f64, f64), PerceptionError> {
        check_finite(px, "x")?;
        check_finite(py, "y")?;
        check_finite(ts, "t_ms")?;
        let (Some(prev_x), Some(prev_t)) = (self.x, self.t_ms) else {
            self.x = Some((px, py));
            self.dx = (0.0, 0.0);
            self.t_ms = Some(ts);
            self.last_speed_px_per_s = 0.0;
            self.is_saccade = false;
            return Ok((px, py));
        };

        let dt_s = (ts - prev_t) / 1000.0;
        if dt_s <= 1e-6 {
            return Ok(prev_x);
        }
        self.t_ms = Some(ts);

        let vx = (px - prev_x.0) / dt_s;
        let vy = (py - prev_x.1) / dt_s;
        let raw_speed = vx.hypot(vy);
        self.last_speed_px_per_s = raw_speed;

        if self.saccade_velocity_px_per_s > 0.0 && raw_speed >= self.saccade_velocity_px_per_s {
            self.x = Some((px, py));
            self.dx = (vx, vy);
            self.is_saccade = true;
            return Ok((px, py));
        }

        self.is_saccade = false;
        let a_d = one_euro_alpha(self.d_cutoff_hz, dt_s);
        let dx_x = a_d * vx + (1.0 - a_d) * self.dx.0;
        let dx_y = a_d * vy + (1.0 - a_d) * self.dx.1;
        self.dx = (dx_x, dx_y);

        let speed = dx_x.hypot(dx_y);
        let cutoff = self.min_cutoff_hz + self.beta * speed;
        let a = one_euro_alpha(cutoff, dt_s);
        let fx = a * px + (1.0 - a) * prev_x.0;
        let fy = a * py + (1.0 - a) * prev_x.1;
        self.x = Some((fx, fy));
        Ok((fx, fy))
    }
}

// ---------------------------------------------------------------------------
// 2. TargetHistoryBuffer (Bounded VecDeque Ring Buffer)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct TargetHistoryBuffer {
    pub history_ms: f64,
    pub anchor_lookback_ms: f64,
    pub max_freeze_ms: f64,
    pub freeze_after_click_ms: f64,
    pub yield_delta_pt: f64,
    pub yield_ms: f64,
    pub stuck_drag_watchdog_ms: f64,
    samples: VecDeque<(f64, f64, f64, f64)>,
    max_samples: usize,
    frozen_point: Option<(f64, f64)>,
    freeze_until_ms: f64,
    yield_until_ms: f64,
    last_mouse_xy: Option<(f64, f64)>,
    drag_started_ms: Option<f64>,
}

impl Default for TargetHistoryBuffer {
    fn default() -> Self {
        Self::new(1500.0, 80.0, 1200.0, 200.0, 12.0, 600.0, 2500.0)
    }
}

impl TargetHistoryBuffer {
    pub fn new(
        history_ms: f64,
        anchor_lookback_ms: f64,
        max_freeze_ms: f64,
        freeze_after_click_ms: f64,
        yield_delta_pt: f64,
        yield_ms: f64,
        stuck_drag_watchdog_ms: f64,
    ) -> Self {
        Self {
            history_ms,
            anchor_lookback_ms,
            max_freeze_ms,
            freeze_after_click_ms,
            yield_delta_pt,
            yield_ms,
            stuck_drag_watchdog_ms,
            samples: VecDeque::with_capacity(256),
            max_samples: 2048,
            frozen_point: None,
            freeze_until_ms: f64::NEG_INFINITY,
            yield_until_ms: f64::NEG_INFINITY,
            last_mouse_xy: None,
            drag_started_ms: None,
        }
    }

    pub fn push(&mut self, ts: f64, x: f64, y: f64, confidence: f64) {
        if self.samples.len() >= self.max_samples {
            self.samples.pop_front();
        }
        self.samples.push_back((ts, x, y, confidence));
        let cutoff = ts - self.history_ms;
        while let Some(&(t0, _, _, _)) = self.samples.front() {
            if t0 < cutoff {
                self.samples.pop_front();
            } else {
                break;
            }
        }
    }

    pub fn anchor_at(&self, target_t_ms: f64) -> Option<(f64, f64)> {
        if self.samples.is_empty() {
            return None;
        }
        let mut chosen = None;
        for &(ts, x, y, _) in &self.samples {
            if ts <= target_t_ms {
                chosen = Some((x, y));
            } else {
                break;
            }
        }
        chosen.or_else(|| self.samples.front().map(|&(_, x, y, _)| (x, y)))
    }

    pub fn freeze_for_onset(
        &mut self,
        onset_ms: f64,
        lookback_ms: Option<f64>,
        max_freeze_ms: Option<f64>,
    ) -> Option<(f64, f64)> {
        let lb = lookback_ms.unwrap_or(self.anchor_lookback_ms);
        let anchor = self.anchor_at(onset_ms - lb);
        if let Some(a) = anchor {
            self.frozen_point = Some(a);
            self.freeze_until_ms = onset_ms + max_freeze_ms.unwrap_or(self.max_freeze_ms);
        }
        anchor
    }

    pub fn freeze_after_click(&mut self, click_ms: f64, anchor: Option<(f64, f64)>) {
        if let Some(a) = anchor {
            self.frozen_point = Some(a);
        }
        self.freeze_until_ms = self.freeze_until_ms.max(click_ms + self.freeze_after_click_ms);
    }

    pub fn release_freeze(&mut self) {
        self.frozen_point = None;
        self.freeze_until_ms = f64::NEG_INFINITY;
    }

    pub fn is_frozen(&self, now_ms: f64) -> bool {
        self.frozen_point.is_some() && now_ms < self.freeze_until_ms
    }

    pub fn frozen_point(&self) -> Option<(f64, f64)> {
        self.frozen_point
    }

    pub fn note_physical_mouse(&mut self, x: f64, y: f64, now_ms: f64) -> bool {
        let cur = (x, y);
        let Some(prev) = self.last_mouse_xy else {
            self.last_mouse_xy = Some(cur);
            return false;
        };
        let delta = (cur.0 - prev.0).hypot(cur.1 - prev.1);
        self.last_mouse_xy = Some(cur);
        if delta > self.yield_delta_pt {
            self.yield_until_ms = now_ms + self.yield_ms;
            return true;
        }
        false
    }

    pub fn is_yielded_to_mouse(&self, now_ms: f64) -> bool {
        now_ms < self.yield_until_ms
    }

    pub fn begin_drag(&mut self, now_ms: f64) {
        self.drag_started_ms = Some(now_ms);
    }

    pub fn end_drag(&mut self) {
        self.drag_started_ms = None;
    }

    pub fn check_stuck_drag_timeout(&mut self, now_ms: f64) -> bool {
        if let Some(start) = self.drag_started_ms {
            if (now_ms - start) >= self.stuck_drag_watchdog_ms {
                self.drag_started_ms = None;
                return true;
            }
        }
        false
    }

    pub fn recent_fixation(
        &self,
        now_ms: f64,
        window_ms: f64,
        min_confidence: f64,
        max_dispersion_px: f64,
    ) -> Option<(f64, f64, f64, f64, usize)> {
        let t_min = now_ms - window_ms;
        let pts: Vec<(f64, f64, f64)> = self
            .samples
            .iter()
            .filter(|&&(ts, _, _, c)| ts >= t_min && c >= min_confidence)
            .map(|&(_, x, y, c)| (x, y, c))
            .collect();
        if pts.is_empty() {
            return None;
        }
        let min_x = pts.iter().map(|p| p.0).fold(f64::INFINITY, f64::min);
        let max_x = pts.iter().map(|p| p.0).fold(f64::NEG_INFINITY, f64::max);
        let min_y = pts.iter().map(|p| p.1).fold(f64::INFINITY, f64::min);
        let max_y = pts.iter().map(|p| p.1).fold(f64::NEG_INFINITY, f64::max);
        let dispersion = (max_x - min_x) + (max_y - min_y);
        if dispersion > max_dispersion_px {
            return None;
        }
        let tw: f64 = pts.iter().map(|p| p.2).sum();
        if tw <= 0.0 {
            return None;
        }
        let fx = pts.iter().map(|p| p.0 * p.2).sum::<f64>() / tw;
        let fy = pts.iter().map(|p| p.1 * p.2).sum::<f64>() / tw;
        Some((fx, fy, dispersion, tw / pts.len() as f64, pts.len()))
    }
}

// ---------------------------------------------------------------------------
// 3. Kalidokit Differential Wink Stabilization
// ---------------------------------------------------------------------------

pub fn stabilize_wink_blinks(
    blink_left: f64,
    blink_right: f64,
    head_yaw_deg: f64,
    max_yaw_deg: f64,
    max_wink_diff: f64,
) -> (f64, f64, bool) {
    let mut bl = clamp(blink_left, 0.0, 1.0);
    let mut br = clamp(blink_right, 0.0, 1.0);
    let yaw_abs = head_yaw_deg.abs();
    if yaw_abs > max_yaw_deg {
        let shared = bl.min(br);
        return (shared, shared, false);
    }
    let yaw_bias = (yaw_abs / max_yaw_deg.max(1.0)) * 0.12;
    let diff = (bl - br).abs();
    if diff < max_wink_diff && bl.min(br) > 0.35 {
        let avg = 0.5 * (bl + br);
        return (avg, avg, true);
    }
    if bl > br {
        bl = (bl - yaw_bias).max(0.0);
    } else if br > bl {
        br = (br - yaw_bias).max(0.0);
    }
    (bl, br, true)
}

// ---------------------------------------------------------------------------
// 4. Safe Recursive-Descent Blendshape Expression Evaluator
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    Num(f64),
    Ident(String),
    And,
    Or,
    Not,
    Ge,
    Le,
    Gt,
    Lt,
    Eq,
    Ne,
    Plus,
    Minus,
    Star,
    Slash,
    LParen,
    RParen,
    Comma,
}

fn tokenize(s: &str) -> Result<Vec<Tok>, PerceptionError> {
    let bytes = s.as_bytes();
    let mut i = 0;
    let mut out = Vec::new();
    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_whitespace() {
            i += 1;
            continue;
        }
        if i + 1 < bytes.len() {
            match &bytes[i..i + 2] {
                b"&&" => { out.push(Tok::And); i += 2; continue; }
                b"||" => { out.push(Tok::Or); i += 2; continue; }
                b">=" => { out.push(Tok::Ge); i += 2; continue; }
                b"<=" => { out.push(Tok::Le); i += 2; continue; }
                b"==" => { out.push(Tok::Eq); i += 2; continue; }
                b"!=" => { out.push(Tok::Ne); i += 2; continue; }
                _ => {}
            }
        }
        match b {
            b'!' => { out.push(Tok::Not); i += 1; }
            b'>' => { out.push(Tok::Gt); i += 1; }
            b'<' => { out.push(Tok::Lt); i += 1; }
            b'+' => { out.push(Tok::Plus); i += 1; }
            b'-' => { out.push(Tok::Minus); i += 1; }
            b'*' => { out.push(Tok::Star); i += 1; }
            b'/' => { out.push(Tok::Slash); i += 1; }
            b'(' => { out.push(Tok::LParen); i += 1; }
            b')' => { out.push(Tok::RParen); i += 1; }
            b',' => { out.push(Tok::Comma); i += 1; }
            b'0'..=b'9' | b'.' => {
                let start = i;
                while i < bytes.len() && (bytes[i].is_ascii_digit() || bytes[i] == b'.') {
                    i += 1;
                }
                let v: f64 = s[start..i].parse().map_err(|_| PerceptionError::InvalidInput {
                    field: "formula".into(),
                    detail: format!("invalid number literal '{}'", &s[start..i]),
                })?;
                if !v.is_finite() {
                    return Err(PerceptionError::InvalidInput {
                        field: "formula".into(),
                        detail: "non-finite number literal in formula".into(),
                    });
                }
                out.push(Tok::Num(v));
            }
            b'a'..=b'z' | b'A'..=b'Z' | b'_' => {
                let start = i;
                while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') {
                    i += 1;
                }
                match &s[start..i] {
                    "and" => out.push(Tok::And),
                    "or" => out.push(Tok::Or),
                    "not" => out.push(Tok::Not),
                    ident => out.push(Tok::Ident(ident.to_string())),
                }
            }
            _ => {
                return Err(PerceptionError::InvalidInput {
                    field: "formula".into(),
                    detail: format!("unexpected byte 0x{b:02x} in formula"),
                });
            }
        }
    }
    Ok(out)
}

struct FormulaParser<'a> {
    toks: &'a [Tok],
    pos: usize,
    depth: usize,
    values: &'a HashMap<String, f64>,
}

impl<'a> FormulaParser<'a> {
    fn enter(&mut self) -> Result<(), PerceptionError> {
        self.depth += 1;
        if self.depth > MAX_FORMULA_DEPTH {
            return Err(PerceptionError::InvalidInput {
                field: "formula".into(),
                detail: format!("formula nesting exceeds limit {MAX_FORMULA_DEPTH}"),
            });
        }
        Ok(())
    }

    fn leave(&mut self) {
        self.depth = self.depth.saturating_sub(1);
    }

    fn peek(&self) -> Option<&Tok> {
        self.toks.get(self.pos)
    }

    fn parse_or(&mut self) -> Result<bool, PerceptionError> {
        self.enter()?;
        let res = (|| {
            let mut lhs = self.parse_and()?;
            while matches!(self.peek(), Some(Tok::Or)) {
                self.pos += 1;
                let rhs = self.parse_and()?;
                lhs = lhs || rhs;
            }
            Ok(lhs)
        })();
        self.leave();
        res
    }

    fn parse_and(&mut self) -> Result<bool, PerceptionError> {
        self.enter()?;
        let res = (|| {
            let mut lhs = self.parse_not()?;
            while matches!(self.peek(), Some(Tok::And)) {
                self.pos += 1;
                let rhs = self.parse_not()?;
                lhs = lhs && rhs;
            }
            Ok(lhs)
        })();
        self.leave();
        res
    }

    fn parse_not(&mut self) -> Result<bool, PerceptionError> {
        self.enter()?;
        let res = (|| {
            if matches!(self.peek(), Some(Tok::Not)) {
                self.pos += 1;
                return Ok(!self.parse_not()?);
            }
            if matches!(self.peek(), Some(Tok::LParen)) {
                // Try boolean parenthesized group first, backtrack to numeric comparison if needed.
                let saved = self.pos;
                self.pos += 1;
                match self.parse_or() {
                    Ok(b) => {
                        if matches!(self.peek(), Some(Tok::RParen)) {
                            self.pos += 1;
                            if !matches!(
                                self.peek(),
                                Some(Tok::Ge | Tok::Le | Tok::Gt | Tok::Lt | Tok::Eq | Tok::Ne | Tok::Plus | Tok::Minus | Tok::Star | Tok::Slash)
                            ) {
                                return Ok(b);
                            }
                        }
                    }
                    Err(e) if self.depth >= MAX_FORMULA_DEPTH => return Err(e),
                    Err(_) => {}
                }
                self.pos = saved;
            }
            self.parse_cmp()
        })();
        self.leave();
        res
    }

    fn parse_cmp(&mut self) -> Result<bool, PerceptionError> {
        self.enter()?;
        let res = (|| {
            let mut left = self.parse_add()?;
            let mut result = true;
            let mut saw_cmp = false;
            while let Some(op) = self.peek().cloned() {
                let is_cmp = matches!(op, Tok::Ge | Tok::Le | Tok::Gt | Tok::Lt | Tok::Eq | Tok::Ne);
                if !is_cmp {
                    break;
                }
                saw_cmp = true;
                self.pos += 1;
                let right = self.parse_add()?;
                let ok = match op {
                    Tok::Ge => left >= right,
                    Tok::Le => left <= right,
                    Tok::Gt => left > right,
                    Tok::Lt => left < right,
                    Tok::Eq => (left - right).abs() < 1e-12,
                    Tok::Ne => (left - right).abs() >= 1e-12,
                    _ => false,
                };
                result = result && ok;
                left = right;
            }
            Ok(if saw_cmp { result } else { left != 0.0 })
        })();
        self.leave();
        res
    }

    fn parse_add(&mut self) -> Result<f64, PerceptionError> {
        self.enter()?;
        let res = (|| {
            let mut val = self.parse_mul()?;
            while let Some(op) = self.peek().cloned() {
                match op {
                    Tok::Plus => {
                        self.pos += 1;
                        val += self.parse_mul()?;
                    }
                    Tok::Minus => {
                        self.pos += 1;
                        val -= self.parse_mul()?;
                    }
                    _ => break,
                }
            }
            Ok(val)
        })();
        self.leave();
        res
    }

    fn parse_mul(&mut self) -> Result<f64, PerceptionError> {
        self.enter()?;
        let res = (|| {
            let mut val = self.parse_unary()?;
            while let Some(op) = self.peek().cloned() {
                match op {
                    Tok::Star => {
                        self.pos += 1;
                        val *= self.parse_unary()?;
                    }
                    Tok::Slash => {
                        self.pos += 1;
                        let r = self.parse_unary()?;
                        val = if r.abs() > 1e-9 { val / r } else { 0.0 };
                    }
                    _ => break,
                }
            }
            Ok(val)
        })();
        self.leave();
        res
    }

    fn parse_unary(&mut self) -> Result<f64, PerceptionError> {
        self.enter()?;
        let res = (|| {
            if matches!(self.peek(), Some(Tok::Minus)) {
                self.pos += 1;
                return Ok(-self.parse_unary()?);
            }
            match self.peek().cloned() {
                Some(Tok::Num(v)) => {
                    self.pos += 1;
                    Ok(v)
                }
                Some(Tok::Ident(name)) => {
                    self.pos += 1;
                    if matches!(self.peek(), Some(Tok::LParen)) {
                        self.pos += 1;
                        let mut args = Vec::new();
                        if !matches!(self.peek(), Some(Tok::RParen)) {
                            loop {
                                args.push(self.parse_add()?);
                                if matches!(self.peek(), Some(Tok::Comma)) {
                                    self.pos += 1;
                                } else {
                                    break;
                                }
                            }
                        }
                        if !matches!(self.peek(), Some(Tok::RParen)) {
                            return Err(PerceptionError::InvalidInput {
                                field: "formula".into(),
                                detail: "missing closing ')'".into(),
                            });
                        }
                        self.pos += 1;
                        match name.as_str() {
                            "abs" if args.len() == 1 => Ok(args[0].abs()),
                            "min" if !args.is_empty() => Ok(args.into_iter().fold(f64::INFINITY, f64::min)),
                            "max" if !args.is_empty() => Ok(args.into_iter().fold(f64::NEG_INFINITY, f64::max)),
                            _ => Err(PerceptionError::InvalidInput {
                                field: "formula".into(),
                                detail: format!("unsupported function '{name}'"),
                            }),
                        }
                    } else {
                        Ok(self.values.get(&name).copied().unwrap_or(0.0))
                    }
                }
                Some(Tok::LParen) => {
                    self.pos += 1;
                    let v = self.parse_add()?;
                    if !matches!(self.peek(), Some(Tok::RParen)) {
                        return Err(PerceptionError::InvalidInput {
                            field: "formula".into(),
                            detail: "missing closing ')'".into(),
                        });
                    }
                    self.pos += 1;
                    Ok(v)
                }
                _ => Err(PerceptionError::InvalidInput {
                    field: "formula".into(),
                    detail: "unexpected token in numeric expression".into(),
                }),
            }
        })();
        self.leave();
        res
    }
}

pub fn evaluate_blendshape_formula(
    formula: &str,
    values: &HashMap<String, f64>,
) -> Result<bool, PerceptionError> {
    let toks = tokenize(formula)?;
    if toks.is_empty() {
        return Ok(false);
    }
    let mut parser = FormulaParser {
        toks: &toks,
        pos: 0,
        depth: 0,
        values,
    };
    let res = parser.parse_or()?;
    if parser.pos != toks.len() {
        return Err(PerceptionError::InvalidInput {
            field: "formula".into(),
            detail: "trailing tokens in blendshape formula".into(),
        });
    }
    Ok(res)
}

// ---------------------------------------------------------------------------
// 5. Unified MultimodalGestureFSM (`multimodal_fsm.py`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct MultimodalFrame {
    pub t_ms: f64,
    #[serde(default)]
    pub gaze_xy: Option<[f64; 2]>,
    #[serde(default = "default_one")]
    pub gaze_confidence: f64,
    #[serde(default)]
    pub blendshapes: HashMap<String, f64>,
    #[serde(default)]
    pub head_pose_deg: HashMap<String, f64>,
    #[serde(default)]
    pub discrete_events: Vec<String>,
}

fn default_one() -> f64 {
    1.0
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TriggeredAction {
    pub detector_id: String,
    pub modality: String,
    pub evaluator: String,
    pub action: String,
    pub params: Map<String, Value>,
    pub t_ms: f64,
    pub onset_ms: f64,
    pub anchor_xy: Option<[f64; 2]>,
    pub meta: Map<String, Value>,
}

#[derive(Default)]
struct BlinkHoldState {
    closed: bool,
    onset_ms: f64,
    max_squint: f64,
    anchor: Option<(f64, f64)>,
}

#[derive(Default)]
struct BlinkSeqState {
    closed: bool,
    cur_onset_ms: f64,
    pulses: Vec<(f64, f64)>,
    first_anchor: Option<(f64, f64)>,
}

#[derive(Default)]
struct WinkState {
    active: bool,
    onset_ms: f64,
    anchor: Option<(f64, f64)>,
}

#[derive(Default)]
struct BlendshapeState {
    since_ms: Option<f64>,
    fired_in_hold: bool,
}

pub struct MultimodalGestureFSM {
    pub detectors: HashMap<String, Value>,
    pub rolling_median_frames: usize,
    pub blink_blank_threshold: f64,
    pub miss_grace_ms: f64,
    pub default_anchor_lookback_ms: f64,
    raw_gaze_window: VecDeque<(f64, f64)>,
    last_raw_gaze_ms: Option<f64>,
    pub one_euro: VectorOneEuroFilter,
    pub history: TargetHistoryBuffer,
    pub last_open_gaze_xy: Option<(f64, f64)>,
    pub current_gaze_xy: Option<(f64, f64)>,
    cooldown_until: HashMap<String, f64>,
    blink_hold_state: HashMap<String, BlinkHoldState>,
    seq_channel_state: HashMap<String, BlinkSeqState>,
    wink_state: HashMap<String, WinkState>,
    blendshape_state: HashMap<String, BlendshapeState>,
    head_history: VecDeque<(f64, f64, f64, f64)>,
    recent_refs: VecDeque<(f64, String, Value)>,
}

impl MultimodalGestureFSM {
    pub fn from_config_json_str(raw: &str) -> Result<Self, PerceptionError> {
        let cfg: Value = serde_json::from_str(raw).map_err(|e| PerceptionError::SerializationError {
            detail: e.to_string(),
        })?;
        let gc = cfg.get("gaze_control").and_then(|v| v.as_object());
        let oe = gc.and_then(|g| g.get("one_euro")).and_then(|v| v.as_object());
        let ytm = gc.and_then(|g| g.get("yield_to_mouse")).and_then(|v| v.as_object());

        let get_f = |m: Option<&Map<String, Value>>, k: &str, d: f64| {
            m.and_then(|o| o.get(k)).and_then(|v| v.as_f64()).unwrap_or(d)
        };
        let raw_rolling = gc
            .and_then(|g| g.get("rolling_median_frames"))
            .and_then(|v| v.as_u64())
            .unwrap_or(5);
        if raw_rolling == 0 || raw_rolling > MAX_ROLLING_MEDIAN_FRAMES as u64 {
            return Err(PerceptionError::InvalidConfig {
                field: "gaze_control.rolling_median_frames".into(),
                detail: format!(
                    "must be in 1..={MAX_ROLLING_MEDIAN_FRAMES}, got {raw_rolling}"
                ),
            });
        }
        let rolling_median_frames = raw_rolling as usize;
        let default_anchor_lookback_ms = get_f(gc, "anchor_lookback_ms", 80.0);

        let mut detectors = HashMap::new();
        if let Some(dets) = cfg.get("detectors").and_then(|v| v.as_object()) {
            for (k, v) in dets {
                detectors.insert(k.clone(), v.clone());
            }
        }

        Ok(Self {
            detectors,
            rolling_median_frames,
            blink_blank_threshold: get_f(gc, "blink_blank_threshold", 0.35),
            miss_grace_ms: get_f(gc, "miss_grace_ms", 200.0),
            default_anchor_lookback_ms,
            raw_gaze_window: VecDeque::with_capacity(rolling_median_frames),
            last_raw_gaze_ms: None,
            one_euro: VectorOneEuroFilter::new(
                get_f(oe, "min_cutoff_hz", 0.9),
                get_f(oe, "beta", 0.012),
                get_f(oe, "d_cutoff_hz", 1.0),
                get_f(gc, "saccade_velocity_px_per_s", 1400.0),
            ),
            history: TargetHistoryBuffer::new(
                get_f(gc, "target_history_ms", 1500.0),
                default_anchor_lookback_ms,
                get_f(gc, "max_freeze_ms", 1200.0),
                get_f(gc, "freeze_after_click_ms", 200.0),
                get_f(ytm, "delta_pt", 12.0),
                get_f(ytm, "yield_ms", 600.0),
                get_f(gc, "stuck_drag_watchdog_ms", 2500.0),
            ),
            last_open_gaze_xy: None,
            current_gaze_xy: None,
            cooldown_until: HashMap::new(),
            blink_hold_state: HashMap::new(),
            seq_channel_state: HashMap::new(),
            wink_state: HashMap::new(),
            blendshape_state: HashMap::new(),
            head_history: VecDeque::with_capacity(256),
            recent_refs: VecDeque::with_capacity(256),
        })
    }

    /// Hot-add or override ANY open-DATA detector (e.g. N=4/5 blink or custom combo) at runtime.
    pub fn set_detector(&mut self, detector_id: impl Into<String>, spec: Value) {
        self.detectors.insert(detector_id.into(), spec);
    }

    fn record_ref(&mut self, ts: f64, r: String, payload: Value) {
        if self.recent_refs.len() >= 1024 {
            self.recent_refs.pop_front();
        }
        self.recent_refs.push_back((ts, r, payload));
        while let Some(&(t0, _, _)) = self.recent_refs.front() {
            if ts - t0 > 2000.0 {
                self.recent_refs.pop_front();
            } else {
                break;
            }
        }
    }

    pub fn push_external_event(
        &mut self,
        r: &str,
        ts: f64,
        payload: Value,
    ) -> Result<Vec<TriggeredAction>, PerceptionError> {
        check_finite(ts, "t_ms")?;
        self.record_ref(ts, r.to_string(), payload);
        Ok(self.evaluate_combos(ts))
    }

    pub fn step(&mut self, frame: &MultimodalFrame) -> Result<Vec<TriggeredAction>, PerceptionError> {
        let ts = check_finite(frame.t_ms, "t_ms")?;
        check_finite(frame.gaze_confidence, "gaze_confidence")?;
        for (k, &v) in &frame.blendshapes {
            check_finite(v, &format!("blendshapes.{k}"))?;
        }
        for (k, &v) in &frame.head_pose_deg {
            check_finite(v, &format!("head_pose_deg.{k}"))?;
        }
        let bl_raw = frame.blendshapes.get("eyeBlinkLeft").copied().unwrap_or(0.0);
        let br_raw = frame.blendshapes.get("eyeBlinkRight").copied().unwrap_or(0.0);
        let blink_max = bl_raw.max(br_raw);

        if let Some([gx, gy]) = frame.gaze_xy {
            check_finite(gx, "gaze_xy[0]")?;
            check_finite(gy, "gaze_xy[1]")?;
            let smoothed = if blink_max >= self.blink_blank_threshold {
                if let Some(last_open) = self.last_open_gaze_xy {
                    last_open
                } else {
                    self.one_euro.filter(gx, gy, ts)?
                }
            } else {
                if let Some(last_t) = self.last_raw_gaze_ms {
                    if (ts - last_t) > self.miss_grace_ms {
                        self.raw_gaze_window.clear();
                        self.one_euro.reset();
                    }
                }
                self.last_raw_gaze_ms = Some(ts);
                if self.raw_gaze_window.len() >= self.rolling_median_frames {
                    self.raw_gaze_window.pop_front();
                }
                self.raw_gaze_window.push_back((gx, gy));
                let mut xs: Vec<f64> = self.raw_gaze_window.iter().map(|p| p.0).collect();
                let mut ys: Vec<f64> = self.raw_gaze_window.iter().map(|p| p.1).collect();
                xs.sort_by(|a, b| a.total_cmp(b));
                ys.sort_by(|a, b| a.total_cmp(b));
                let med_x = xs[xs.len() / 2];
                let med_y = ys[ys.len() / 2];
                let s = self.one_euro.filter(med_x, med_y, ts)?;
                self.last_open_gaze_xy = Some(s);
                self.history.push(ts, s.0, s.1, frame.gaze_confidence);
                s
            };
            self.current_gaze_xy = if self.history.is_frozen(ts) {
                self.history.frozen_point()
            } else {
                Some(smoothed)
            };
        }

        for r in &frame.discrete_events {
            self.record_ref(ts, r.clone(), json!({}));
        }

        if !frame.head_pose_deg.is_empty() {
            let pitch = frame.head_pose_deg.get("pitch_deg").copied().unwrap_or(0.0);
            let yaw = frame.head_pose_deg.get("yaw_deg").copied().unwrap_or(0.0);
            let roll = frame.head_pose_deg.get("roll_deg").copied().unwrap_or(0.0);
            if self.head_history.len() >= 1024 {
                self.head_history.pop_front();
            }
            self.head_history.push_back((ts, pitch, yaw, roll));
            while let Some(&(t0, _, _, _)) = self.head_history.front() {
                if ts - t0 > 2000.0 {
                    self.head_history.pop_front();
                } else {
                    break;
                }
            }
        }

        if self.history.is_yielded_to_mouse(ts) {
            return Ok(Vec::new());
        }

        let mut fired = Vec::new();
        fired.extend(self.step_blink_holds(ts, &frame.blendshapes));
        fired.extend(self.step_blink_sequences(ts, &frame.blendshapes));
        fired.extend(self.step_winks(ts, &frame.blendshapes, &frame.head_pose_deg));
        fired.extend(self.step_blendshape_thresholds(ts, &frame.blendshapes)?);
        fired.extend(self.step_head_oscillations(ts));
        fired.extend(self.evaluate_combos(ts));
        Ok(fired)
    }

    fn step_blink_holds(&mut self, ts: f64, bs: &HashMap<String, f64>) -> Vec<TriggeredAction> {
        let mut fired = Vec::new();
        let bl = bs.get("eyeBlinkLeft").copied().unwrap_or(0.0);
        let br = bs.get("eyeBlinkRight").copied().unwrap_or(0.0);
        let sl = bs.get("eyeSquintLeft").copied().unwrap_or(0.0);
        let sr = bs.get("eyeSquintRight").copied().unwrap_or(0.0);
        let dets: Vec<(String, Value)> = self
            .detectors
            .iter()
            .filter(|(_, s)| {
                s.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true)
                    && s.get("evaluator").and_then(|v| v.as_str()) == Some("blink_hold")
            })
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();

        for (det_id, spec) in dets {
            let eye = spec.get("eye").and_then(|v| v.as_str()).unwrap_or("both");
            let close_thr = spec.get("close_threshold").and_then(|v| v.as_f64()).unwrap_or(0.72);
            let open_thr = spec.get("open_threshold").and_then(|v| v.as_f64()).unwrap_or(0.30);
            let squint_min = spec.get("require_squint_min").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let min_ms = spec.get("min_closed_ms").and_then(|v| v.as_f64()).unwrap_or(320.0);
            let max_ms = spec.get("max_closed_ms").and_then(|v| v.as_f64()).unwrap_or(950.0);
            let cooldown_ms = spec.get("cooldown_ms").and_then(|v| v.as_f64()).unwrap_or(450.0);
            let lookback_ms = spec
                .get("anchor_lookback_ms")
                .and_then(|v| v.as_f64())
                .unwrap_or(self.default_anchor_lookback_ms);
            let freeze_on_onset = spec
                .get("freeze_aim_on_onset")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);

            let (val, sq) = match eye {
                "left" => (bl, sl),
                "right" => (br, sr),
                _ => (bl.min(br), sl.min(sr)),
            };
            let st = self.blink_hold_state.entry(det_id.clone()).or_default();
            if !st.closed {
                if val >= close_thr {
                    st.closed = true;
                    st.onset_ms = ts;
                    st.max_squint = sq;
                    st.anchor = if freeze_on_onset {
                        self.history.freeze_for_onset(ts, Some(lookback_ms), None)
                    } else {
                        self.current_gaze_xy
                    };
                }
            } else {
                st.max_squint = st.max_squint.max(sq);
                if val <= open_thr {
                    let dur = ts - st.onset_ms;
                    let onset_ms = st.onset_ms;
                    let anchor = st.anchor.take();
                    let max_sq = st.max_squint;
                    st.closed = false;
                    self.history.release_freeze();

                    let cd = self.cooldown_until.get(&det_id).copied().unwrap_or(f64::NEG_INFINITY);
                    if dur >= min_ms && dur <= max_ms && max_sq >= squint_min && ts >= cd {
                        self.cooldown_until.insert(det_id.clone(), ts + cooldown_ms);
                        self.history.freeze_after_click(ts, anchor);
                        let mut meta = Map::new();
                        meta.insert("closed_ms".into(), json!((dur * 10.0).round() / 10.0));
                        meta.insert("peak_squint".into(), json!((max_sq * 1000.0).round() / 1000.0));
                        fired.push(TriggeredAction {
                            detector_id: det_id,
                            modality: spec.get("modality").and_then(|v| v.as_str()).unwrap_or("eye").into(),
                            evaluator: "blink_hold".into(),
                            action: spec.get("action").and_then(|v| v.as_str()).unwrap_or("").into(),
                            params: spec.get("params").and_then(|v| v.as_object()).cloned().unwrap_or_default(),
                            t_ms: ts,
                            onset_ms,
                            anchor_xy: anchor.map(|(x, y)| [x, y]),
                            meta,
                        });
                    }
                }
            }
        }
        fired
    }

    fn step_blink_sequences(&mut self, ts: f64, bs: &HashMap<String, f64>) -> Vec<TriggeredAction> {
        let mut fired = Vec::new();
        let bl = bs.get("eyeBlinkLeft").copied().unwrap_or(0.0);
        let br = bs.get("eyeBlinkRight").copied().unwrap_or(0.0);

        let mut by_eye: BTreeMap<String, Vec<(String, Value)>> = BTreeMap::new();
        for (det_id, spec) in &self.detectors {
            if spec.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true)
                && spec.get("evaluator").and_then(|v| v.as_str()) == Some("blink_sequence")
            {
                let eye = spec.get("eye").and_then(|v| v.as_str()).unwrap_or("both").to_string();
                by_eye.entry(eye).or_default().push((det_id.clone(), spec.clone()));
            }
        }
        for group in by_eye.values_mut() {
            group.sort_by(|a, b| a.0.cmp(&b.0));
        }

        for (eye, group) in by_eye {
            let val = match eye.as_str() {
                "left" => bl,
                "right" => br,
                _ => bl.min(br),
            };
            let close_thr = group
                .iter()
                .map(|(_, s)| s.get("close_threshold").and_then(|v| v.as_f64()).unwrap_or(0.68))
                .fold(f64::INFINITY, f64::min);
            let open_thr = group
                .iter()
                .map(|(_, s)| s.get("open_threshold").and_then(|v| v.as_f64()).unwrap_or(0.30))
                .fold(f64::NEG_INFINITY, f64::max);
            let max_count = group
                .iter()
                .map(|(_, s)| s.get("count").and_then(|v| v.as_u64()).unwrap_or(2) as usize)
                .max()
                .unwrap_or(2);
            let max_gap_all = group
                .iter()
                .map(|(_, s)| s.get("max_gap_ms").and_then(|v| v.as_f64()).unwrap_or(420.0))
                .fold(f64::NEG_INFINITY, f64::max);
            let min_closed_all = group
                .iter()
                .map(|(_, s)| s.get("min_closed_ms").and_then(|v| v.as_f64()).unwrap_or(70.0))
                .fold(f64::INFINITY, f64::min);
            let max_closed_all = group
                .iter()
                .map(|(_, s)| s.get("max_closed_ms").and_then(|v| v.as_f64()).unwrap_or(340.0))
                .fold(f64::NEG_INFINITY, f64::max);
            let lookback_ms = group[0]
                .1
                .get("anchor_lookback_ms")
                .and_then(|v| v.as_f64())
                .unwrap_or(self.default_anchor_lookback_ms);

            let mut flush_pulses: Option<(Vec<(f64, f64)>, Option<(f64, f64)>)> = None;
            {
                let ch = self.seq_channel_state.entry(eye.clone()).or_default();
                if !ch.closed && !ch.pulses.is_empty() {
                    let last_end = ch.pulses[ch.pulses.len() - 1].1;
                    if (ts - last_end) > max_gap_all {
                        flush_pulses = Some((std::mem::take(&mut ch.pulses), ch.first_anchor.take()));
                    }
                }
            }
            if let Some((pulses, anchor)) = flush_pulses {
                self.history.release_freeze();
                fired.extend(self.dispatch_blink_sequence(ts, &group, &pulses, anchor));
            }

            let mut trigger_after_close: Option<(Vec<(f64, f64)>, Option<(f64, f64)>)> = None;
            let mut need_freeze_onset = false;
            {
                let ch = self.seq_channel_state.entry(eye.clone()).or_default();
                if !ch.closed {
                    if val >= close_thr {
                        ch.closed = true;
                        ch.cur_onset_ms = ts;
                        if ch.pulses.is_empty() {
                            need_freeze_onset = true;
                        }
                    }
                } else if val <= open_thr {
                    let onset_ms = ch.cur_onset_ms;
                    let dur = ts - onset_ms;
                    ch.closed = false;
                    if dur >= min_closed_all && dur <= max_closed_all {
                        if let Some(&(_, prev_end)) = ch.pulses.last() {
                            if (onset_ms - prev_end) > max_gap_all {
                                ch.pulses = vec![(onset_ms, ts)];
                                ch.first_anchor = self.history.anchor_at(onset_ms - lookback_ms);
                            } else {
                                ch.pulses.push((onset_ms, ts));
                            }
                        } else {
                            ch.pulses.push((onset_ms, ts));
                        }
                        if ch.pulses.len() >= max_count {
                            trigger_after_close =
                                Some((std::mem::take(&mut ch.pulses), ch.first_anchor.take()));
                        }
                    } else if !ch.pulses.is_empty() {
                        trigger_after_close =
                            Some((std::mem::take(&mut ch.pulses), ch.first_anchor.take()));
                    } else {
                        ch.first_anchor = None;
                    }
                }
            }
            if need_freeze_onset {
                let anchor = self.history.freeze_for_onset(ts, Some(lookback_ms), None);
                if let Some(ch) = self.seq_channel_state.get_mut(&eye) {
                    ch.first_anchor = anchor;
                }
            }
            if let Some((pulses, anchor)) = trigger_after_close {
                self.history.release_freeze();
                fired.extend(self.dispatch_blink_sequence(ts, &group, &pulses, anchor));
            }
        }
        fired
    }

    fn dispatch_blink_sequence(
        &mut self,
        ts: f64,
        group: &[(String, Value)],
        pulses: &[(f64, f64)],
        anchor: Option<(f64, f64)>,
    ) -> Vec<TriggeredAction> {
        let n = pulses.len();
        if n < 2 {
            return Vec::new();
        }
        let mut fired = Vec::new();
        for (det_id, spec) in group {
            let want = spec.get("count").and_then(|v| v.as_u64()).unwrap_or(2) as usize;
            if want != n {
                continue;
            }
            let min_c = spec.get("min_closed_ms").and_then(|v| v.as_f64()).unwrap_or(70.0);
            let max_c = spec.get("max_closed_ms").and_then(|v| v.as_f64()).unwrap_or(340.0);
            let min_g = spec.get("min_gap_ms").and_then(|v| v.as_f64()).unwrap_or(100.0);
            let max_g = spec.get("max_gap_ms").and_then(|v| v.as_f64()).unwrap_or(420.0);
            let cooldown_ms = spec.get("cooldown_ms").and_then(|v| v.as_f64()).unwrap_or(600.0);

            if !pulses.iter().all(|&(s, e)| (e - s) >= min_c && (e - s) <= max_c) {
                continue;
            }
            if !pulses.windows(2).all(|w| {
                let g = w[1].0 - w[0].1;
                g >= min_g && g <= max_g
            }) {
                continue;
            }
            let cd = self.cooldown_until.get(det_id).copied().unwrap_or(f64::NEG_INFINITY);
            if ts < cd {
                continue;
            }
            self.cooldown_until.insert(det_id.clone(), ts + cooldown_ms);
            self.history.freeze_after_click(ts, anchor);
            let mut meta = Map::new();
            meta.insert("count".into(), json!(n));
            fired.push(TriggeredAction {
                detector_id: det_id.clone(),
                modality: spec.get("modality").and_then(|v| v.as_str()).unwrap_or("eye").into(),
                evaluator: "blink_sequence".into(),
                action: spec.get("action").and_then(|v| v.as_str()).unwrap_or("").into(),
                params: spec.get("params").and_then(|v| v.as_object()).cloned().unwrap_or_default(),
                t_ms: ts,
                onset_ms: pulses[0].0,
                anchor_xy: anchor.map(|(x, y)| [x, y]),
                meta,
            });
        }
        fired
    }

    fn step_winks(
        &mut self,
        ts: f64,
        bs: &HashMap<String, f64>,
        head_pose_deg: &HashMap<String, f64>,
    ) -> Vec<TriggeredAction> {
        let mut fired = Vec::new();
        let bl_raw = bs.get("eyeBlinkLeft").copied().unwrap_or(0.0);
        let br_raw = bs.get("eyeBlinkRight").copied().unwrap_or(0.0);
        let yaw_deg = head_pose_deg.get("yaw_deg").copied().unwrap_or(0.0);

        let dets: Vec<(String, Value)> = self
            .detectors
            .iter()
            .filter(|(_, s)| {
                s.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true)
                    && s.get("evaluator").and_then(|v| v.as_str()) == Some("wink")
            })
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();

        for (det_id, spec) in dets {
            let active_eye = spec.get("active_eye").and_then(|v| v.as_str()).unwrap_or("left");
            let active_min = spec.get("active_min").and_then(|v| v.as_f64()).unwrap_or(0.72);
            let other_max = spec.get("other_max").and_then(|v| v.as_f64()).unwrap_or(0.25);
            let yaw_max = spec.get("stabilize_yaw_deg_max").and_then(|v| v.as_f64()).unwrap_or(25.0);
            let min_ms = spec.get("min_closed_ms").and_then(|v| v.as_f64()).unwrap_or(180.0);
            let max_ms = spec.get("max_closed_ms").and_then(|v| v.as_f64()).unwrap_or(650.0);
            let cooldown_ms = spec.get("cooldown_ms").and_then(|v| v.as_f64()).unwrap_or(500.0);
            let lookback_ms = spec
                .get("anchor_lookback_ms")
                .and_then(|v| v.as_f64())
                .unwrap_or(self.default_anchor_lookback_ms);
            let freeze_on_onset = spec
                .get("freeze_aim_on_onset")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);

            let (st_l, st_r, yaw_ok) = stabilize_wink_blinks(bl_raw, br_raw, yaw_deg, yaw_max, 0.45);
            let (active_val, other_val) = if active_eye == "left" {
                (st_l, st_r)
            } else {
                (st_r, st_l)
            };
            let is_winking = yaw_ok && active_val >= active_min && other_val <= other_max;

            let st = self.wink_state.entry(det_id.clone()).or_default();
            if !st.active {
                if is_winking {
                    st.active = true;
                    st.onset_ms = ts;
                    st.anchor = if freeze_on_onset {
                        self.history.freeze_for_onset(ts, Some(lookback_ms), None)
                    } else {
                        self.current_gaze_xy
                    };
                }
            } else if !is_winking {
                let dur = ts - st.onset_ms;
                let onset_ms = st.onset_ms;
                let anchor = st.anchor.take();
                st.active = false;
                self.history.release_freeze();
                let cd = self.cooldown_until.get(&det_id).copied().unwrap_or(f64::NEG_INFINITY);
                if yaw_ok && dur >= min_ms && dur <= max_ms && ts >= cd {
                    self.cooldown_until.insert(det_id.clone(), ts + cooldown_ms);
                    self.history.freeze_after_click(ts, anchor);
                    let mut meta = Map::new();
                    meta.insert("active_eye".into(), json!(active_eye));
                    meta.insert("closed_ms".into(), json!((dur * 10.0).round() / 10.0));
                    fired.push(TriggeredAction {
                        detector_id: det_id,
                        modality: spec.get("modality").and_then(|v| v.as_str()).unwrap_or("eye").into(),
                        evaluator: "wink".into(),
                        action: spec.get("action").and_then(|v| v.as_str()).unwrap_or("").into(),
                        params: spec.get("params").and_then(|v| v.as_object()).cloned().unwrap_or_default(),
                        t_ms: ts,
                        onset_ms,
                        anchor_xy: anchor.map(|(x, y)| [x, y]),
                        meta,
                    });
                }
            }
        }
        fired
    }

    fn step_blendshape_thresholds(
        &mut self,
        ts: f64,
        bs: &HashMap<String, f64>,
    ) -> Result<Vec<TriggeredAction>, PerceptionError> {
        let mut fired = Vec::new();
        let dets: Vec<(String, Value)> = self
            .detectors
            .iter()
            .filter(|(_, s)| {
                s.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true)
                    && s.get("evaluator").and_then(|v| v.as_str()) == Some("blendshape_threshold")
            })
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();

        for (det_id, spec) in dets {
            let formula = spec.get("formula").and_then(|v| v.as_str()).unwrap_or("");
            if formula.is_empty() {
                continue;
            }
            let min_hold_ms = spec.get("min_hold_ms").and_then(|v| v.as_f64()).unwrap_or(200.0);
            let cooldown_ms = spec.get("cooldown_ms").and_then(|v| v.as_f64()).unwrap_or(600.0);
            let matched = evaluate_blendshape_formula(formula, bs)?;
            let st = self.blendshape_state.entry(det_id.clone()).or_default();
            if matched {
                if let Some(since) = st.since_ms {
                    let cd = self.cooldown_until.get(&det_id).copied().unwrap_or(f64::NEG_INFINITY);
                    if !st.fired_in_hold && (ts - since) >= min_hold_ms && ts >= cd {
                        st.fired_in_hold = true;
                        self.cooldown_until.insert(det_id.clone(), ts + cooldown_ms);
                        let mut meta = Map::new();
                        meta.insert("formula".into(), json!(formula));
                        fired.push(TriggeredAction {
                            detector_id: det_id,
                            modality: spec.get("modality").and_then(|v| v.as_str()).unwrap_or("face").into(),
                            evaluator: "blendshape_threshold".into(),
                            action: spec.get("action").and_then(|v| v.as_str()).unwrap_or("").into(),
                            params: spec.get("params").and_then(|v| v.as_object()).cloned().unwrap_or_default(),
                            t_ms: ts,
                            onset_ms: since,
                            anchor_xy: self.current_gaze_xy.map(|(x, y)| [x, y]),
                            meta,
                        });
                    }
                } else {
                    st.since_ms = Some(ts);
                    st.fired_in_hold = false;
                }
            } else {
                st.since_ms = None;
                st.fired_in_hold = false;
            }
        }
        Ok(fired)
    }

    fn step_head_oscillations(&mut self, ts: f64) -> Vec<TriggeredAction> {
        if self.head_history.len() < 4 {
            return Vec::new();
        }
        let mut fired = Vec::new();
        let dets: Vec<(String, Value)> = self
            .detectors
            .iter()
            .filter(|(_, s)| {
                s.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true)
                    && s.get("evaluator").and_then(|v| v.as_str()) == Some("head_oscillation")
            })
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();

        for (det_id, spec) in dets {
            let cd = self.cooldown_until.get(&det_id).copied().unwrap_or(f64::NEG_INFINITY);
            if ts < cd {
                continue;
            }
            let axis = spec.get("axis").and_then(|v| v.as_str()).unwrap_or("pitch_deg");
            let min_amp = spec.get("min_amplitude_deg").and_then(|v| v.as_f64()).unwrap_or(9.0);
            let cycles = spec.get("cycles").and_then(|v| v.as_u64()).unwrap_or(2).max(1) as usize;
            let cross_ratio = spec.get("cross_axis_reject_ratio").and_then(|v| v.as_f64()).unwrap_or(0.6);
            let window_ms = spec.get("window_ms").and_then(|v| v.as_f64()).unwrap_or(950.0);
            let cooldown_ms = spec.get("cooldown_ms").and_then(|v| v.as_f64()).unwrap_or(800.0);

            let win: Vec<(f64, f64, f64, f64)> = self
                .head_history
                .iter()
                .copied()
                .filter(|&(t, _, _, _)| (ts - t) <= window_ms)
                .collect();
            if win.len() < 4 {
                continue;
            }
            let get_axis = |row: (f64, f64, f64, f64), ax: &str| match ax {
                "yaw_deg" => (row.2, row.1),
                "roll_deg" => (row.3, row.1),
                _ => (row.1, row.2),
            };
            let prim: Vec<f64> = win.iter().map(|&r| get_axis(r, axis).0).collect();
            let cross: Vec<f64> = win.iter().map(|&r| get_axis(r, axis).1).collect();
            let prim_span = prim.iter().copied().fold(f64::NEG_INFINITY, f64::max)
                - prim.iter().copied().fold(f64::INFINITY, f64::min);
            let cross_span = cross.iter().copied().fold(f64::NEG_INFINITY, f64::max)
                - cross.iter().copied().fold(f64::INFINITY, f64::min);
            if prim_span < min_amp || cross_span > (prim_span * cross_ratio).max(3.0) {
                continue;
            }

            let mut anchor = prim[0];
            let mut direction: i32 = 0;
            let mut swings = 0usize;
            for &v in prim.iter().skip(1) {
                let delta = v - anchor;
                if direction == 0 {
                    if delta.abs() >= min_amp * 0.65 {
                        direction = if delta > 0.0 { 1 } else { -1 };
                        anchor = v;
                        swings += 1;
                    }
                } else if (direction > 0 && v > anchor) || (direction < 0 && v < anchor) {
                    anchor = v;
                } else if (direction as f64) * (anchor - v) >= min_amp * 0.65 {
                    direction = -direction;
                    anchor = v;
                    swings += 1;
                }
            }
            if swings >= cycles {
                self.cooldown_until.insert(det_id.clone(), ts + cooldown_ms);
                let onset_ms = win[0].0;
                let anchor_xy = if spec.get("freeze_aim_on_onset").and_then(|v| v.as_bool()).unwrap_or(true) {
                    self.history.anchor_at(onset_ms - self.default_anchor_lookback_ms)
                } else {
                    self.current_gaze_xy
                };
                let mut meta = Map::new();
                meta.insert("axis".into(), json!(axis));
                meta.insert("span_deg".into(), json!((prim_span * 100.0).round() / 100.0));
                meta.insert("swings".into(), json!(swings));
                fired.push(TriggeredAction {
                    detector_id: det_id,
                    modality: spec.get("modality").and_then(|v| v.as_str()).unwrap_or("head").into(),
                    evaluator: "head_oscillation".into(),
                    action: spec.get("action").and_then(|v| v.as_str()).unwrap_or("").into(),
                    params: spec.get("params").and_then(|v| v.as_object()).cloned().unwrap_or_default(),
                    t_ms: ts,
                    onset_ms,
                    anchor_xy: anchor_xy.map(|(x, y)| [x, y]),
                    meta,
                });
            }
        }
        fired
    }

    fn evaluate_combos(&mut self, ts: f64) -> Vec<TriggeredAction> {
        let mut fired = Vec::new();
        let dets: Vec<(String, Value)> = self
            .detectors
            .iter()
            .filter(|(_, s)| {
                s.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true)
                    && s.get("evaluator").and_then(|v| v.as_str()) == Some("combo")
            })
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();

        for (det_id, spec) in dets {
            let cd = self.cooldown_until.get(&det_id).copied().unwrap_or(f64::NEG_INFINITY);
            if ts < cd {
                continue;
            }
            let Some(requires) = spec.get("requires").and_then(|v| v.as_array()) else {
                continue;
            };
            if requires.is_empty() {
                continue;
            }
            let window_ms = spec
                .get("window_ms")
                .or_else(|| spec.get("lookback_ms"))
                .and_then(|v| v.as_f64())
                .unwrap_or(450.0);
            let cooldown_ms = spec.get("cooldown_ms").and_then(|v| v.as_f64()).unwrap_or(500.0);

            let mut matched_fixation: Option<(f64, f64)> = None;
            let mut all_met = true;
            let mut earliest_onset = ts;
            let mut req_refs = Vec::new();
            for req in requires {
                let r = req.get("ref").and_then(|v| v.as_str()).unwrap_or("");
                req_refs.push(r.to_string());
                if r == "eye:fixation" {
                    let min_c = req.get("min_confidence").and_then(|v| v.as_f64()).unwrap_or(0.60);
                    let max_d = req.get("max_dispersion_px").and_then(|v| v.as_f64()).unwrap_or(140.0);
                    if let Some((fx, fy, _, _, _)) = self.history.recent_fixation(ts, window_ms, min_c, max_d) {
                        matched_fixation = Some((fx, fy));
                    } else {
                        all_met = false;
                        break;
                    }
                } else {
                    let hit = self
                        .recent_refs
                        .iter()
                        .rev()
                        .find(|(ev_t, ev_ref, _)| ev_ref == r && (ts - ev_t) <= window_ms);
                    if let Some(&(ev_t, _, _)) = hit {
                        earliest_onset = earliest_onset.min(ev_t);
                    } else {
                        all_met = false;
                        break;
                    }
                }
            }
            if all_met {
                self.cooldown_until.insert(det_id.clone(), ts + cooldown_ms);
                let anchor_xy = matched_fixation.or_else(|| {
                    self.current_gaze_xy
                        .and_then(|_| self.history.anchor_at(earliest_onset - self.default_anchor_lookback_ms))
                });
                let mut meta = Map::new();
                meta.insert("requires".into(), json!(req_refs));
                fired.push(TriggeredAction {
                    detector_id: det_id,
                    modality: spec.get("modality").and_then(|v| v.as_str()).unwrap_or("combo").into(),
                    evaluator: "combo".into(),
                    action: spec.get("action").and_then(|v| v.as_str()).unwrap_or("").into(),
                    params: spec.get("params").and_then(|v| v.as_object()).cloned().unwrap_or_default(),
                    t_ms: ts,
                    onset_ms: earliest_onset,
                    anchor_xy: anchor_xy.map(|(x, y)| [x, y]),
                    meta,
                });
            }
        }
        fired
    }
}

// ---------------------------------------------------------------------------
// 6. GazeSpeechFusionResolver & Candidate Benchmarker (`gaze_speech_fusion.py`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GazeFusionWindow {
    pub lookback_ms: f64,
    pub lookahead_ms: f64,
    pub min_samples: usize,
    pub min_sample_confidence: f64,
    pub max_dispersion_px: f64,
    pub max_target_distance_px: f64,
    pub ambiguity_score_margin: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GazeScoringWeights {
    pub proximity: f64,
    pub inside_bonus: f64,
    pub confidence: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CandidateBenchmarkWeights {
    pub top1_hit_rate: f64,
    pub accuracy_inverse_error: f64,
    pub latency_score: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GazeSpeechFusionPolicy {
    pub deictic_phrases: Vec<String>,
    pub fusion_window: GazeFusionWindow,
    pub ring_buffer_capacity: usize,
    pub scoring_weights: GazeScoringWeights,
    pub candidate_benchmark_weights: CandidateBenchmarkWeights,
    pub latency_budget_ms: f64,
    #[serde(default)]
    pub reason_codes: HashMap<String, String>,
}

impl Default for GazeSpeechFusionPolicy {
    fn default() -> Self {
        Self {
            deictic_phrases: [
                "that one", "this one", "right there", "over here",
                "click that", "open that", "select that", "focus that", "move that",
            ]
            .iter()
            .map(|s| (*s).to_string())
            .collect(),
            fusion_window: GazeFusionWindow {
                lookback_ms: 900.0,
                lookahead_ms: 150.0,
                min_samples: 3,
                min_sample_confidence: 0.60,
                max_dispersion_px: 140.0,
                max_target_distance_px: 160.0,
                ambiguity_score_margin: 0.08,
            },
            ring_buffer_capacity: 256,
            scoring_weights: GazeScoringWeights {
                proximity: 0.65,
                inside_bonus: 0.25,
                confidence: 0.10,
            },
            candidate_benchmark_weights: CandidateBenchmarkWeights {
                top1_hit_rate: 0.50,
                accuracy_inverse_error: 0.30,
                latency_score: 0.20,
            },
            latency_budget_ms: 16.0,
            reason_codes: HashMap::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GazeSample {
    pub t_ms: f64,
    pub x: f64,
    pub y: f64,
    pub confidence: f64,
    #[serde(default = "default_display_id")]
    pub display_id: String,
}

fn default_display_id() -> String {
    "display:primary".into()
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct TargetRect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FusionTarget {
    pub target_id: String,
    #[serde(default)]
    pub label: String,
    pub rect: TargetRect,
    #[serde(default)]
    pub display_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScoredTarget {
    pub target_id: String,
    pub label: String,
    pub distance_px: f64,
    pub inside: bool,
    pub score: f64,
}

pub struct GazeSpeechFusionResolver {
    pub policy: GazeSpeechFusionPolicy,
    phrases: Vec<String>,
    samples: VecDeque<GazeSample>,
}

impl GazeSpeechFusionResolver {
    pub fn try_new(policy: GazeSpeechFusionPolicy) -> Result<Self, PerceptionError> {
        if policy.ring_buffer_capacity == 0
            || policy.ring_buffer_capacity > MAX_RING_BUFFER_CAPACITY
        {
            return Err(PerceptionError::InvalidConfig {
                field: "ring_buffer_capacity".into(),
                detail: format!(
                    "must be in 1..={MAX_RING_BUFFER_CAPACITY}, got {}",
                    policy.ring_buffer_capacity
                ),
            });
        }
        Ok(Self::new(policy))
    }

    pub fn new(mut policy: GazeSpeechFusionPolicy) -> Self {
        let phrases = policy
            .deictic_phrases
            .iter()
            .map(|p| p.trim().to_lowercase())
            .collect();
        let cap = policy.ring_buffer_capacity.clamp(1, MAX_RING_BUFFER_CAPACITY);
        policy.ring_buffer_capacity = cap;
        Self {
            policy,
            phrases,
            samples: VecDeque::with_capacity(cap),
        }
    }

    pub fn push_gaze_sample(&mut self, sample: GazeSample) -> Result<(), PerceptionError> {
        check_finite(sample.t_ms, "t_ms")?;
        check_finite(sample.x, "x")?;
        check_finite(sample.y, "y")?;
        check_finite(sample.confidence, "confidence")?;
        if self.samples.len() >= self.policy.ring_buffer_capacity.max(1) {
            self.samples.pop_front();
        }
        self.samples.push_back(sample);
        Ok(())
    }

    pub fn match_deictic_phrase(&self, utterance: &str) -> Option<String> {
        let low = utterance.trim().to_lowercase();
        self.phrases.iter().find(|p| low.contains(p.as_str())).cloned()
    }

    pub fn resolve_deictic_target(
        &self,
        utterance: &str,
        utterance_t_ms: f64,
        targets: &[FusionTarget],
        display_id: &str,
        made_by: Option<Value>,
    ) -> Result<Value, PerceptionError> {
        check_finite(utterance_t_ms, "utterance_t_ms")?;
        let Some(matched_phrase) = self.match_deictic_phrase(utterance) else {
            return Err(PerceptionError::GazeResolutionFailed {
                code: "not_deictic_utterance".into(),
                detail: "Utterance does not contain a declared deictic gaze trigger phrase".into(),
            });
        };
        let win = &self.policy.fusion_window;
        let t_min = utterance_t_ms - win.lookback_ms;
        let t_max = utterance_t_ms + win.lookahead_ms;
        let window_samples: Vec<&GazeSample> = self
            .samples
            .iter()
            .filter(|s| {
                s.display_id == display_id
                    && s.t_ms >= t_min
                    && s.t_ms <= t_max
                    && s.confidence >= win.min_sample_confidence
            })
            .collect();
        if window_samples.len() < win.min_samples {
            return Err(PerceptionError::GazeResolutionFailed {
                code: "insufficient_gaze_samples".into(),
                detail: format!("found {} < required {}", window_samples.len(), win.min_samples),
            });
        }
        let min_x = window_samples.iter().map(|s| s.x).fold(f64::INFINITY, f64::min);
        let max_x = window_samples.iter().map(|s| s.x).fold(f64::NEG_INFINITY, f64::max);
        let min_y = window_samples.iter().map(|s| s.y).fold(f64::INFINITY, f64::min);
        let max_y = window_samples.iter().map(|s| s.y).fold(f64::NEG_INFINITY, f64::max);
        let dispersion = (max_x - min_x) + (max_y - min_y);
        if dispersion > win.max_dispersion_px {
            return Err(PerceptionError::GazeResolutionFailed {
                code: "gaze_dispersion_too_high".into(),
                detail: format!("dispersion {dispersion:.2}px > max {}", win.max_dispersion_px),
            });
        }

        let total_w: f64 = window_samples.iter().map(|s| s.confidence).sum();
        if !total_w.is_finite() || total_w <= 1e-12 {
            return Err(PerceptionError::GazeResolutionFailed {
                code: "insufficient_gaze_samples".into(),
                detail: "zero total gaze confidence weight in fusion window".into(),
            });
        }
        let fix_x = window_samples.iter().map(|s| s.x * s.confidence).sum::<f64>() / total_w;
        let fix_y = window_samples.iter().map(|s| s.y * s.confidence).sum::<f64>() / total_w;
        let mean_conf = total_w / window_samples.len() as f64;

        let mut scored = Vec::new();
        for t in targets {
            if t.display_id.as_deref().unwrap_or(display_id) != display_id {
                continue;
            }
            let cx_clamped = clamp(fix_x, t.rect.x, t.rect.x + t.rect.w);
            let cy_clamped = clamp(fix_y, t.rect.y, t.rect.y + t.rect.h);
            let dist = (fix_x - cx_clamped).hypot(fix_y - cy_clamped);
            let inside = fix_x >= t.rect.x
                && fix_x <= t.rect.x + t.rect.w
                && fix_y >= t.rect.y
                && fix_y <= t.rect.y + t.rect.h;
            if dist > win.max_target_distance_px {
                continue;
            }
            let prox = (1.0 - dist / win.max_target_distance_px).max(0.0);
            let center_dist = (fix_x - (t.rect.x + t.rect.w * 0.5))
                .hypot(fix_y - (t.rect.y + t.rect.h * 0.5));
            let center_tie = (1.0 - center_dist / (win.max_target_distance_px * 2.0).max(1.0)).max(0.0) * 0.05;
            let score = self.policy.scoring_weights.proximity * prox
                + if inside { self.policy.scoring_weights.inside_bonus } else { 0.0 }
                + self.policy.scoring_weights.confidence * mean_conf
                + center_tie;
            scored.push(ScoredTarget {
                target_id: t.target_id.clone(),
                label: t.label.clone(),
                distance_px: (dist * 1000.0).round() / 1000.0,
                inside,
                score: (score * 10000.0).round() / 10000.0,
            });
        }
        if scored.is_empty() {
            return Err(PerceptionError::GazeResolutionFailed {
                code: "no_target_near_gaze".into(),
                detail: format!("no target within {}px of ({fix_x:.1}, {fix_y:.1})", win.max_target_distance_px),
            });
        }
        scored.sort_by(|a, b| {
            b.score
                .total_cmp(&a.score)
                .then_with(|| a.distance_px.total_cmp(&b.distance_px))
                .then_with(|| a.target_id.cmp(&b.target_id))
        });
        if scored.len() >= 2 && (scored[0].score - scored[1].score) < win.ambiguity_score_margin {
            return Err(PerceptionError::GazeResolutionFailed {
                code: "ambiguous_gaze_target".into(),
                detail: format!(
                    "margin {:.4} < {:.4}",
                    scored[0].score - scored[1].score,
                    win.ambiguity_score_margin
                ),
            });
        }
        Ok(json!({
            "resolved": true,
            "matched_phrase": matched_phrase,
            "display_id": display_id,
            "fixation": {
                "x": (fix_x * 100.0).round() / 100.0,
                "y": (fix_y * 100.0).round() / 100.0,
                "dispersion_px": (dispersion * 100.0).round() / 100.0,
                "sample_count": window_samples.len(),
                "mean_confidence": (mean_conf * 10000.0).round() / 10000.0,
            },
            "selected_target": scored[0],
            "candidates": scored,
            "made_by": made_by.unwrap_or_else(|| json!({"actor_id": "actor:person", "actor_kind": "person"})),
        }))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CandidatePrediction {
    pub trial_id: String,
    pub x: f64,
    pub y: f64,
    pub latency_ms: f64,
    #[serde(default)]
    pub selected_target_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GazeCandidateInput {
    pub candidate_id: String,
    pub predictions: Vec<CandidatePrediction>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GroundTruthTrial {
    pub trial_id: String,
    pub true_x: f64,
    pub true_y: f64,
    pub true_target_id: String,
}

pub fn benchmark_gaze_candidates(
    candidates: &[GazeCandidateInput],
    trials: &[GroundTruthTrial],
    policy: &GazeSpeechFusionPolicy,
) -> Value {
    let truth: HashMap<&str, &GroundTruthTrial> =
        trials.iter().map(|t| (t.trial_id.as_str(), t)).collect();
    let w = &policy.candidate_benchmark_weights;
    let max_dist = policy.fusion_window.max_target_distance_px.max(1.0);

    let mut rows: Vec<(f64, f64, f64, Value)> = Vec::new();
    for cand in candidates {
        let mut errors = Vec::new();
        let mut lats = Vec::new();
        let mut hits = 0usize;
        for pred in &cand.predictions {
            let Some(&tr) = truth.get(pred.trial_id.as_str()) else {
                continue;
            };
            errors.push((pred.x - tr.true_x).hypot(pred.y - tr.true_y));
            lats.push(pred.latency_ms);
            if pred.selected_target_id.as_deref() == Some(tr.true_target_id.as_str()) {
                hits += 1;
            }
        }
        let n = errors.len().max(1) as f64;
        let mean_err = errors.iter().sum::<f64>() / n;
        let hit_rate = hits as f64 / n;
        if lats.is_empty() {
            lats.push(policy.latency_budget_ms);
        }
        lats.sort_by(|a, b| a.total_cmp(b));
        let p95 = lats[((0.95 * lats.len() as f64) as usize).min(lats.len() - 1)];
        let inv_err = (1.0 - mean_err / max_dist).max(0.0);
        let lat_score = clamp(policy.latency_budget_ms / p95.max(0.1), 0.0, 1.0);
        let composite = w.top1_hit_rate * hit_rate
            + w.accuracy_inverse_error * inv_err
            + w.latency_score * lat_score;
        rows.push((
            composite,
            mean_err,
            p95,
            json!({
                "candidate_id": cand.candidate_id,
                "trials": errors.len(),
                "top1_hit_rate": (hit_rate * 10000.0).round() / 10000.0,
                "mean_error_px": (mean_err * 100.0).round() / 100.0,
                "p95_latency_ms": (p95 * 100.0).round() / 100.0,
                "composite_score": (composite * 10000.0).round() / 10000.0,
            }),
        ));
    }
    rows.sort_by(|a, b| {
        b.0.total_cmp(&a.0)
            .then_with(|| a.1.total_cmp(&b.1))
            .then_with(|| a.2.total_cmp(&b.2))
    });
    let winner = rows
        .first()
        .and_then(|r| r.3.get("candidate_id").and_then(|v| v.as_str()))
        .map(|s| s.to_string());
    let rankings: Vec<Value> = rows.into_iter().map(|r| r.3).collect();
    json!({
        "winner": winner,
        "rankings": rankings,
    })
}
