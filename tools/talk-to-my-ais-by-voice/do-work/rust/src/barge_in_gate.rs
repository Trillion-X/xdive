//! V4: Canonical single-clock Barge-In Gate (Pattern 2 Explicit State Machine + Pattern 5 Config).
//!
//! Full Rust port of `server/barge_in_gate.py`:
//! - Explicit `BargeInState` (`Idle`, `Playing`, `Held`, `Stopped`) with `transition()` and `allowed_operations()`.
//! - Single monotonic clock: holds within `<= hold_budget_ms` (60 ms) on first voiced frame.
//! - Loudspeaker without AEC (`aec_active = false`) refuses self-triggering on playback bleed.
//! - Brief cough/click/transient resumes playback on the EXACT SAME `epoch`.
//! - Sustained speech stops playback, increments `epoch` (rejecting stale chunks via `accept_playback_chunk`),
//!   and returns preroll + confirm PCM frames as `heard_pcm`.

use crate::error::VoiceDeskError;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::path::Path;
use std::sync::Arc;
use std::time::Instant;

pub const DEFAULT_BARGE_IN_JSON: &str = include_str!("../../../read-data/barge-in-gate.json");

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct BargeInConfig {
    #[serde(default = "default_hold_budget_ms")]
    pub hold_budget_ms: f64,
    #[serde(default = "default_frame_ms")]
    pub frame_ms: f64,
    #[serde(default = "default_sample_rate")]
    pub sample_rate: u32,
    #[serde(default = "default_hold_onset_frames")]
    pub hold_onset_frames: usize,
    #[serde(default = "default_confirm_ms")]
    pub confirm_ms: f64,
    #[serde(default = "default_min_speech_share")]
    pub min_speech_share: f64,
    #[serde(default = "default_speech_threshold")]
    pub speech_threshold: f64,
    #[serde(default = "default_rms_floor")]
    pub rms_floor: f64,
    #[serde(default = "default_cough_max_voiced_ms")]
    pub cough_max_voiced_ms: f64,
    #[serde(default = "default_preroll_frames")]
    pub preroll_frames: usize,
    #[serde(default = "default_loudspeakers")]
    pub loudspeaker_transports: Vec<String>,
    #[serde(default = "default_true")]
    pub aec_allows_loudspeaker: bool,
}

fn default_hold_budget_ms() -> f64 { 60.0 }
fn default_frame_ms() -> f64 { 20.0 }
fn default_sample_rate() -> u32 { 24_000 }
fn default_hold_onset_frames() -> usize { 1 }
fn default_confirm_ms() -> f64 { 200.0 }
fn default_min_speech_share() -> f64 { 0.60 }
fn default_speech_threshold() -> f64 { 0.70 }
fn default_rms_floor() -> f64 { 0.015 }
fn default_cough_max_voiced_ms() -> f64 { 140.0 }
fn default_preroll_frames() -> usize { 2 }
fn default_loudspeakers() -> Vec<String> { vec!["bltn".to_string()] }
fn default_true() -> bool { true }

impl BargeInConfig {
    pub fn load_default() -> Result<Self, VoiceDeskError> {
        let cfg: Self = serde_json::from_str(DEFAULT_BARGE_IN_JSON).map_err(|e| {
            VoiceDeskError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, VoiceDeskError> {
        let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| VoiceDeskError::Io {
            message: format!("failed to read {}: {e}", path.as_ref().display()),
        })?;
        let cfg: Self = serde_json::from_str(&raw).map_err(|e| VoiceDeskError::InvalidJson {
            message: e.to_string(),
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<(), VoiceDeskError> {
        if !self.hold_budget_ms.is_finite() || self.hold_budget_ms <= 0.0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "hold_budget_ms".to_string(),
                reason: "must be finite > 0".to_string(),
            });
        }
        if !self.frame_ms.is_finite() || self.frame_ms <= 0.0 || self.frame_ms > 1000.0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "frame_ms".to_string(),
                reason: "must be finite in (0.0, 1000.0]".to_string(),
            });
        }
        if self.sample_rate == 0 || self.sample_rate > 192_000 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "sample_rate".to_string(),
                reason: "must be in 1..=192000".to_string(),
            });
        }
        if self.hold_onset_frames == 0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "hold_onset_frames".to_string(),
                reason: "must be >= 1".to_string(),
            });
        }
        if !self.confirm_ms.is_finite() || self.confirm_ms <= 0.0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "confirm_ms".to_string(),
                reason: "must be finite > 0".to_string(),
            });
        }
        if !self.min_speech_share.is_finite() || !(0.0..=1.0).contains(&self.min_speech_share) {
            return Err(VoiceDeskError::InvalidConfig {
                field: "min_speech_share".to_string(),
                reason: "must be finite in [0.0, 1.0]".to_string(),
            });
        }
        if !self.speech_threshold.is_finite() || !(0.0..=1.0).contains(&self.speech_threshold) {
            return Err(VoiceDeskError::InvalidConfig {
                field: "speech_threshold".to_string(),
                reason: "must be finite in [0.0, 1.0]".to_string(),
            });
        }
        if !self.rms_floor.is_finite() || !(0.0..=1.0).contains(&self.rms_floor) {
            return Err(VoiceDeskError::InvalidConfig {
                field: "rms_floor".to_string(),
                reason: "must be finite in [0.0, 1.0]".to_string(),
            });
        }
        if !self.cough_max_voiced_ms.is_finite() || self.cough_max_voiced_ms < 0.0 {
            return Err(VoiceDeskError::InvalidConfig {
                field: "cough_max_voiced_ms".to_string(),
                reason: "must be finite >= 0".to_string(),
            });
        }
        Ok(())
    }
}

/// Pattern 2 Explicit Lifecycle State Machine for `BargeInGate`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BargeInState {
    Idle,
    Playing,
    Held,
    Stopped,
}

impl BargeInState {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::Playing => "playing",
            Self::Held => "held",
            Self::Stopped => "stopped",
        }
    }

    pub fn allowed_operations(&self) -> &'static [&'static str] {
        match self {
            Self::Idle => &["begin_playback"],
            Self::Playing => &["feed_frame", "accept_playback_chunk", "end_playback", "hold"],
            Self::Held => &["feed_frame", "resume", "stop", "end_playback"],
            Self::Stopped => &["begin_playback", "end_playback"],
        }
    }

    pub fn transition(self, next: BargeInState) -> Result<BargeInState, VoiceDeskError> {
        let valid = match (self, next) {
            (Self::Idle, Self::Playing)
            | (Self::Playing, Self::Playing)
            | (Self::Playing, Self::Held)
            | (Self::Playing, Self::Idle)
            | (Self::Held, Self::Playing)
            | (Self::Held, Self::Stopped)
            | (Self::Held, Self::Idle)
            | (Self::Stopped, Self::Playing)
            | (Self::Stopped, Self::Idle)
            | (Self::Idle, Self::Idle) => true,
            _ => false,
        };
        if valid {
            Ok(next)
        } else {
            Err(VoiceDeskError::InvalidStateTransition {
                from: self.as_str().to_string(),
                event: next.as_str().to_string(),
                reason: "disallowed barge-in state transition".to_string(),
            })
        }
    }
}

/// Root-mean-square level of 16-bit signed little-endian mono PCM in `[0.0, 1.0]`.
pub fn pcm16_rms(pcm: &[u8]) -> f64 {
    let n = pcm.len() / 2;
    if n == 0 {
        return 0.0;
    }
    let mut acc = 0.0f64;
    for chunk in pcm.chunks_exact(2) {
        let s = i16::from_le_bytes([chunk[0], chunk[1]]) as f64 / 32768.0;
        acc += s * s;
    }
    (acc / (n as f64)).sqrt()
}

pub trait SpeechScorer: Send + Sync {
    fn speech_share(&self, pcm: &[u8], sample_rate: u32, threshold: f64) -> Option<f64>;
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GateAction {
    pub kind: String, // "none" | "hold" | "resume" | "stop"
    pub epoch: u64,
    pub first_voiced_ms: Option<f64>,
    pub decided_ms: Option<f64>,
    pub hold_latency_ms: Option<f64>,
    pub route_latency_ms: f64,
    pub total_hold_plus_route_ms: Option<f64>,
    pub speech_share: Option<f64>,
    pub reason: String,
    #[serde(skip_serializing_if = "Vec::is_empty", default)]
    pub heard_pcm: Vec<u8>,
    pub within_budget: Option<bool>,
}

impl GateAction {
    fn none(epoch: u64, route_latency_ms: f64, reason: &str) -> Self {
        Self {
            kind: "none".to_string(),
            epoch,
            first_voiced_ms: None,
            decided_ms: None,
            hold_latency_ms: None,
            route_latency_ms,
            total_hold_plus_route_ms: None,
            speech_share: None,
            reason: reason.to_string(),
            heard_pcm: Vec::new(),
            within_budget: None,
        }
    }
}

pub struct BargeInGate {
    pub config: BargeInConfig,
    scorer: Option<Arc<dyn SpeechScorer>>,
    origin: Instant,
    pub route_latency_ms: f64,
    pub output_transport: Option<String>,
    pub aec_active: bool,
    pub epoch: u64,
    pub state: BargeInState,
    loud_streak: usize,
    first_voiced_ms: Option<f64>,
    hold_issued_ms: Option<f64>,
    confirm_buf: Vec<u8>,
    voiced_frames_in_confirm: usize,
    total_frames_in_confirm: usize,
    preroll: VecDeque<Vec<u8>>,
    last_hold_latency_ms: Option<f64>,
}

impl BargeInGate {
    pub fn new(
        config: Option<BargeInConfig>,
        scorer: Option<Arc<dyn SpeechScorer>>,
        route_latency_ms: f64,
        output_transport: Option<String>,
        aec_active: bool,
    ) -> Result<Self, VoiceDeskError> {
        let cfg = match config {
            Some(c) => {
                c.validate()?;
                c
            }
            None => BargeInConfig::load_default()?,
        };
        Ok(Self {
            config: cfg,
            scorer,
            origin: Instant::now(),
            route_latency_ms,
            output_transport,
            aec_active,
            epoch: 1,
            state: BargeInState::Idle,
            loud_streak: 0,
            first_voiced_ms: None,
            hold_issued_ms: None,
            confirm_buf: Vec::new(),
            voiced_frames_in_confirm: 0,
            total_frames_in_confirm: 0,
            preroll: VecDeque::new(),
            last_hold_latency_ms: None,
        })
    }

    fn now_ms(&self) -> f64 {
        self.origin.elapsed().as_secs_f64() * 1000.0
    }

    fn reset_window(&mut self) {
        self.loud_streak = 0;
        self.first_voiced_ms = None;
        self.hold_issued_ms = None;
        self.confirm_buf.clear();
        self.voiced_frames_in_confirm = 0;
        self.total_frames_in_confirm = 0;
        self.preroll.clear();
    }

    pub fn begin_playback(
        &mut self,
        route_latency_ms: Option<f64>,
        output_transport: Option<Option<String>>,
        aec_active: Option<bool>,
    ) -> u64 {
        if let Some(rl) = route_latency_ms {
            self.route_latency_ms = rl;
        }
        if let Some(ot) = output_transport {
            self.output_transport = ot;
        }
        if let Some(aec) = aec_active {
            self.aec_active = aec;
        }
        if let Ok(next) = self.state.transition(BargeInState::Playing) {
            self.state = next;
        } else {
            self.state = BargeInState::Playing;
        }
        self.reset_window();
        self.epoch
    }

    pub fn end_playback(&mut self) {
        self.state = BargeInState::Idle;
        self.reset_window();
    }

    /// Epoch playback guard: accept audio chunks ONLY for the active epoch while playing (not held/stopped).
    pub fn accept_playback_chunk(&self, chunk_epoch: u64) -> bool {
        self.state == BargeInState::Playing && chunk_epoch == self.epoch
    }

    fn can_trigger_on_route(&self) -> bool {
        let Some(ref transport) = self.output_transport else {
            return false;
        };
        if self
            .config
            .loudspeaker_transports
            .iter()
            .any(|t| t == transport)
        {
            return self.config.aec_allows_loudspeaker && self.aec_active;
        }
        true
    }

    fn default_speech_share(&self) -> f64 {
        if self.total_frames_in_confirm == 0 {
            return 0.0;
        }
        let voiced_ms = (self.voiced_frames_in_confirm as f64) * self.config.frame_ms;
        let ratio = (self.voiced_frames_in_confirm as f64) / (self.total_frames_in_confirm as f64);
        if voiced_ms <= self.config.cough_max_voiced_ms {
            ratio.min(0.35)
        } else {
            ratio
        }
    }

    pub fn feed_frame(&mut self, pcm: &[u8], ts_ms: Option<f64>) -> GateAction {
        let now_ms = ts_ms.unwrap_or_else(|| self.now_ms());
        if self.state != BargeInState::Playing && self.state != BargeInState::Held {
            return GateAction::none(self.epoch, self.route_latency_ms, "");
        }

        let level = pcm16_rms(pcm);
        let is_voiced = level >= self.config.rms_floor;

        if self.state == BargeInState::Playing {
            if !self.can_trigger_on_route() {
                return GateAction::none(
                    self.epoch,
                    self.route_latency_ms,
                    "loudspeaker_without_aec",
                );
            }
            if is_voiced {
                if self.loud_streak == 0 {
                    self.first_voiced_ms = Some(now_ms);
                }
                self.loud_streak += 1;
                self.confirm_buf.extend_from_slice(pcm);
                self.voiced_frames_in_confirm += 1;
                self.total_frames_in_confirm += 1;
                if self.loud_streak >= self.config.hold_onset_frames {
                    self.state = self
                        .state
                        .transition(BargeInState::Held)
                        .unwrap_or(BargeInState::Held);
                    let decided_ms = ts_ms.unwrap_or_else(|| self.now_ms());
                    self.hold_issued_ms = Some(decided_ms);
                    let first = self.first_voiced_ms.unwrap_or(decided_ms);
                    let hold_elapsed = (decided_ms - first).max(0.0);
                    self.last_hold_latency_ms = Some(hold_elapsed);
                    return GateAction {
                        kind: "hold".to_string(),
                        epoch: self.epoch,
                        first_voiced_ms: self.first_voiced_ms,
                        decided_ms: Some(decided_ms),
                        hold_latency_ms: Some(hold_elapsed),
                        route_latency_ms: self.route_latency_ms,
                        total_hold_plus_route_ms: Some(hold_elapsed + self.route_latency_ms),
                        speech_share: None,
                        reason: "first_voiced_frame_hold".to_string(),
                        heard_pcm: Vec::new(),
                        within_budget: Some(hold_elapsed <= self.config.hold_budget_ms),
                    };
                }
            } else {
                self.loud_streak = 0;
                self.first_voiced_ms = None;
                self.confirm_buf.clear();
                self.voiced_frames_in_confirm = 0;
                self.total_frames_in_confirm = 0;
                self.preroll.push_back(pcm.to_vec());
                while self.preroll.len() > self.config.preroll_frames {
                    self.preroll.pop_front();
                }
            }
            return GateAction::none(self.epoch, self.route_latency_ms, "");
        }

        // State == Held: accumulate until confirm_ms, then decide resume (cough) vs stop (speech)
        self.confirm_buf.extend_from_slice(pcm);
        self.total_frames_in_confirm += 1;
        if is_voiced {
            self.voiced_frames_in_confirm += 1;
        }

        let confirm_bytes_target =
            ((self.config.confirm_ms * (self.config.sample_rate as f64) * 2.0) / 1000.0) as usize;
        let elapsed_since_first = now_ms - self.first_voiced_ms.unwrap_or(now_ms);
        if self.confirm_buf.len() < confirm_bytes_target
            && elapsed_since_first < self.config.confirm_ms
        {
            return GateAction::none(self.epoch, self.route_latency_ms, "");
        }

        let share = self
            .scorer
            .as_ref()
            .and_then(|s| {
                s.speech_share(
                    &self.confirm_buf,
                    self.config.sample_rate,
                    self.config.speech_threshold,
                )
            })
            .unwrap_or_else(|| self.default_speech_share());

        let decided_ms = ts_ms.unwrap_or_else(|| self.now_ms());
        let first_v = self.first_voiced_ms;
        let hold_lat = self.last_hold_latency_ms;
        let within = hold_lat.map(|h| h <= self.config.hold_budget_ms);
        let total_lat = hold_lat.map(|h| h + self.route_latency_ms);
        let rounded_share = (share * 10_000.0).round() / 10_000.0;

        if share >= self.config.min_speech_share {
            let mut heard = Vec::new();
            for p in &self.preroll {
                heard.extend_from_slice(p);
            }
            heard.extend_from_slice(&self.confirm_buf);
            self.epoch += 1;
            self.state = self
                .state
                .transition(BargeInState::Stopped)
                .unwrap_or(BargeInState::Stopped);
            self.reset_window();
            return GateAction {
                kind: "stop".to_string(),
                epoch: self.epoch,
                first_voiced_ms: first_v,
                decided_ms: Some(decided_ms),
                hold_latency_ms: hold_lat,
                route_latency_ms: self.route_latency_ms,
                total_hold_plus_route_ms: total_lat,
                speech_share: Some(rounded_share),
                reason: "confirmed_speech_stop".to_string(),
                heard_pcm: heard,
                within_budget: within,
            };
        }

        // Transient / cough / non-speech -> RESUME on the EXACT SAME epoch!
        self.state = self
            .state
            .transition(BargeInState::Playing)
            .unwrap_or(BargeInState::Playing);
        self.reset_window();
        GateAction {
            kind: "resume".to_string(),
            epoch: self.epoch,
            first_voiced_ms: first_v,
            decided_ms: Some(decided_ms),
            hold_latency_ms: hold_lat,
            route_latency_ms: self.route_latency_ms,
            total_hold_plus_route_ms: total_lat,
            speech_share: Some(rounded_share),
            reason: "transient_or_cough_resume".to_string(),
            heard_pcm: Vec::new(),
            within_budget: within,
        }
    }
}
