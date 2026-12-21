//! Native pure-Rust engine for `tools/stop-everything-an-ai-is-doing`:
//! - Fail-closed atomic `KillSwitch` with configurable open-DATA key/presses/window (`kill-switch.json`)
//! - Unified V14 `SilentSignalHub` writing one canonical `pause_resume` row schema across all
//!   non-verbal modalities: `head_nod`, `stem_press`, `watch_double_tap`, `camera_fist`,
//!   `camera_palm`, `mouthed_word`, `lip_motion`, and any open-DATA custom signal key.
//!
//! Architectural guarantees (1000x reference):
//! - Pattern 1: Structured Error Taxonomy (`code_string`, `is_retryable`, `is_fatal`, `remediation`)
//! - Pattern 2: Explicit Lifecycle State Machine with validated atomic transitions (`HubLifecycleState`)
//! - Pattern 5: Single validated Config loaded from `read-data/*.json` with bounds checks
//! - Pattern 12: Data Integrity Guards (NaN/Infinity/bounds checks at ingress)
//! - Pattern 30: Bounded `VecDeque` ring buffers (zero unbounded Vec growth)
//! - Pattern 81: Enum Dissolution (zero closed gesture/signal/modality/action/key enums)
//! - FFI Hardening: `std::panic::catch_unwind` on every `extern "C"` export; ZERO `.unwrap()` in production code.

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::ffi::{CStr, CString};
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::os::raw::{c_char, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

pub const CANONICAL_ROW_KEYS: &[&str] = &[
    "row_kind",
    "state",
    "signal_kind",
    "modality",
    "source_row_id",
    "actor_id",
    "epoch",
    "at",
    "ts_monotonic_ms",
    "confidence",
    "payload",
];

pub const DEFAULT_MAX_NOD_SAMPLES: usize = 512;
pub const DEFAULT_MAX_ROWS_IN_MEMORY: usize = 4096;
pub const DEFAULT_LOG_FILENAME: &str = "pause-resume-rows.jsonl";

// ---------------------------------------------------------------------------
// Pattern 1: Structured Error Taxonomy
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum StopAiError {
    InvalidConfig { field: String, detail: String },
    InvalidInput { field: String, detail: String },
    InvalidStateTransition { from: String, to: String, reason: String },
    UnknownSignal { signal_kind: String },
    IoError { path: String, detail: String },
    SerializationError { detail: String },
}

impl StopAiError {
    pub fn code_string(&self) -> &'static str {
        match self {
            Self::InvalidConfig { .. } => "STOP_AI_INVALID_CONFIG",
            Self::InvalidInput { .. } => "STOP_AI_INVALID_INPUT",
            Self::InvalidStateTransition { .. } => "STOP_AI_INVALID_STATE_TRANSITION",
            Self::UnknownSignal { .. } => "STOP_AI_UNKNOWN_SIGNAL",
            Self::IoError { .. } => "STOP_AI_IO_ERROR",
            Self::SerializationError { .. } => "STOP_AI_SERIALIZATION_ERROR",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(self, Self::IoError { .. })
    }

    pub fn is_fatal(&self) -> bool {
        matches!(self, Self::InvalidConfig { .. })
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::InvalidConfig { .. } => {
                "Fix read-data/kill-switch.json or read-data/silent-signals.json so all numeric thresholds are finite and in range."
            }
            Self::InvalidInput { .. } => {
                "Ensure timestamps, pitch degrees, confidence [0..1], filenames, and aperture values are valid."
            }
            Self::InvalidStateTransition { .. } => {
                "Check HubLifecycleState::allowed_operations() before invoking state-mutating operations."
            }
            Self::UnknownSignal { .. } => {
                "Register the signal_kind in read-data/silent-signals.json under the open `signals` map."
            }
            Self::IoError { .. } => {
                "Verify data_dir exists, is writable by the owner (0700), and has free disk space."
            }
            Self::SerializationError { .. } => {
                "Provide valid UTF-8 JSON matching the documented request schema."
            }
        }
    }
}

impl fmt::Display for StopAiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfig { field, detail } => {
                write!(f, "[{}] invalid config '{}': {}", self.code_string(), field, detail)
            }
            Self::InvalidInput { field, detail } => {
                write!(f, "[{}] invalid input '{}': {}", self.code_string(), field, detail)
            }
            Self::InvalidStateTransition { from, to, reason } => write!(
                f,
                "[{}] invalid transition {} -> {}: {}",
                self.code_string(),
                from,
                to,
                reason
            ),
            Self::UnknownSignal { signal_kind } => {
                write!(f, "[{}] unknown signal_kind '{}'", self.code_string(), signal_kind)
            }
            Self::IoError { path, detail } => {
                write!(f, "[{}] io error at '{}': {}", self.code_string(), path, detail)
            }
            Self::SerializationError { detail } => {
                write!(f, "[{}] serialization error: {}", self.code_string(), detail)
            }
        }
    }
}

impl std::error::Error for StopAiError {}

// ---------------------------------------------------------------------------
// Pattern 2: Explicit Lifecycle State Machine
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HubLifecycleState {
    Active,
    Paused,
    Stopped,
}

impl HubLifecycleState {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Paused => "paused",
            Self::Stopped => "stopped",
        }
    }

    pub fn allowed_operations(&self) -> &'static [&'static str] {
        match self {
            Self::Active => &["pause", "toggle_pause", "stop", "ingest_signal"],
            Self::Paused => &["resume", "toggle_pause", "stop", "ingest_signal"],
            Self::Stopped => &["read_state", "authorized_reset"],
        }
    }

    pub fn transition(self, next: Self) -> Result<Self, StopAiError> {
        match (self, next) {
            (Self::Active, Self::Active)
            | (Self::Active, Self::Paused)
            | (Self::Active, Self::Stopped)
            | (Self::Paused, Self::Active)
            | (Self::Paused, Self::Paused)
            | (Self::Paused, Self::Stopped)
            | (Self::Stopped, Self::Stopped) => Ok(next),
            (Self::Stopped, other) => Err(StopAiError::InvalidStateTransition {
                from: self.as_str().to_string(),
                to: other.as_str().to_string(),
                reason: "Stopped kill-switch state is fail-closed; requires explicit authorized reset"
                    .to_string(),
            }),
        }
    }
}

// ---------------------------------------------------------------------------
// Pattern 5 & Pattern 81: Open-DATA Validated Configuration
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KillSwitchConfig {
    #[serde(default = "default_window_s")]
    pub window_s: f64,
    #[serde(default = "default_presses_to_stop")]
    pub presses_to_stop: usize,
    #[serde(default = "default_kill_key")]
    pub key: String,
}

fn default_window_s() -> f64 {
    1.0
}
fn default_presses_to_stop() -> usize {
    2
}
fn default_kill_key() -> String {
    "escape".to_string()
}

impl Default for KillSwitchConfig {
    fn default() -> Self {
        Self {
            window_s: default_window_s(),
            presses_to_stop: default_presses_to_stop(),
            key: default_kill_key(),
        }
    }
}

impl KillSwitchConfig {
    pub fn from_path(path: impl AsRef<Path>) -> Result<Self, StopAiError> {
        let p = expand_tilde(path.as_ref());
        let raw = fs::read_to_string(&p).map_err(|e| StopAiError::IoError {
            path: p.display().to_string(),
            detail: e.to_string(),
        })?;
        Self::from_json_str(&raw)
    }

    pub fn from_json_str(raw: &str) -> Result<Self, StopAiError> {
        let cfg: Self = serde_json::from_str(raw).map_err(|e| StopAiError::SerializationError {
            detail: e.to_string(),
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<(), StopAiError> {
        if !self.window_s.is_finite() || self.window_s <= 0.0 || self.window_s > 60.0 {
            return Err(StopAiError::InvalidConfig {
                field: "window_s".into(),
                detail: format!("must be finite in (0, 60], got {}", self.window_s),
            });
        }
        if self.presses_to_stop == 0 || self.presses_to_stop > 32 {
            return Err(StopAiError::InvalidConfig {
                field: "presses_to_stop".into(),
                detail: format!("must be in 1..=32, got {}", self.presses_to_stop),
            });
        }
        if self.key.trim().is_empty() {
            return Err(StopAiError::InvalidConfig {
                field: "key".into(),
                detail: "key name must not be empty".into(),
            });
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SignalDefinition {
    #[serde(default = "default_modality")]
    pub modality: String,
    #[serde(default)]
    pub source_row_id: Option<String>,
    #[serde(default = "default_action")]
    pub action: String,
    #[serde(default)]
    pub min_pitch_delta_deg: Option<f64>,
    #[serde(default)]
    pub min_cycles: Option<usize>,
    #[serde(default)]
    pub max_window_ms: Option<f64>,
    #[serde(default)]
    pub min_hold_ms: Option<f64>,
    #[serde(default)]
    pub min_confidence: Option<f64>,
    #[serde(default)]
    pub pause_words: Option<Vec<String>>,
    #[serde(default)]
    pub resume_words: Option<Vec<String>>,
    #[serde(default)]
    pub min_aperture_delta: Option<f64>,
    #[serde(default)]
    pub min_active_frames: Option<usize>,
    #[serde(default)]
    pub max_frame_gap_ms: Option<f64>,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

fn default_modality() -> String {
    "unknown".to_string()
}
fn default_action() -> String {
    "toggle_pause".to_string()
}

impl Default for SignalDefinition {
    fn default() -> Self {
        Self {
            modality: default_modality(),
            source_row_id: None,
            action: default_action(),
            min_pitch_delta_deg: None,
            min_cycles: None,
            max_window_ms: None,
            min_hold_ms: None,
            min_confidence: None,
            pause_words: None,
            resume_words: None,
            min_aperture_delta: None,
            min_active_frames: None,
            max_frame_gap_ms: None,
            extra: BTreeMap::new(),
        }
    }
}

impl SignalDefinition {
    pub fn validate(&self, key: &str) -> Result<(), StopAiError> {
        if let Some(v) = self.min_pitch_delta_deg {
            if !v.is_finite() || v <= 0.0 || v > 180.0 {
                return Err(StopAiError::InvalidConfig {
                    field: format!("signals.{key}.min_pitch_delta_deg"),
                    detail: format!("must be in (0, 180], got {v}"),
                });
            }
        }
        if let Some(v) = self.max_window_ms {
            if !v.is_finite() || v <= 0.0 || v > 60_000.0 {
                return Err(StopAiError::InvalidConfig {
                    field: format!("signals.{key}.max_window_ms"),
                    detail: format!("must be in (0, 60000], got {v}"),
                });
            }
        }
        if let Some(v) = self.min_hold_ms {
            if !v.is_finite() || v < 0.0 || v > 60_000.0 {
                return Err(StopAiError::InvalidConfig {
                    field: format!("signals.{key}.min_hold_ms"),
                    detail: format!("must be in [0, 60000], got {v}"),
                });
            }
        }
        if let Some(v) = self.min_confidence {
            if !v.is_finite() || !(0.0..=1.0).contains(&v) {
                return Err(StopAiError::InvalidConfig {
                    field: format!("signals.{key}.min_confidence"),
                    detail: format!("must be in [0, 1], got {v}"),
                });
            }
        }
        if let Some(v) = self.min_aperture_delta {
            if !v.is_finite() || v <= 0.0 || v > 10.0 {
                return Err(StopAiError::InvalidConfig {
                    field: format!("signals.{key}.min_aperture_delta"),
                    detail: format!("must be in (0, 10], got {v}"),
                });
            }
        }
        if let Some(v) = self.max_frame_gap_ms {
            if !v.is_finite() || v <= 0.0 || v > 60_000.0 {
                return Err(StopAiError::InvalidConfig {
                    field: format!("signals.{key}.max_frame_gap_ms"),
                    detail: format!("must be in (0, 60000], got {v}"),
                });
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SilentSignalsConfig {
    #[serde(default = "default_schema_version")]
    pub schema_version: String,
    #[serde(default = "default_row_kind")]
    pub row_kind: String,
    #[serde(default = "default_log_filename")]
    pub log_filename: String,
    #[serde(default = "default_speed_budget_ms")]
    pub speed_budget_ms: f64,
    #[serde(default = "default_signals_map")]
    pub signals: HashMap<String, SignalDefinition>,
    #[serde(default = "default_max_nod_samples")]
    pub max_nod_samples: usize,
    #[serde(default = "default_max_rows_in_memory")]
    pub max_rows_in_memory: usize,
}

fn default_schema_version() -> String {
    "1.0".to_string()
}
fn default_row_kind() -> String {
    "pause_resume".to_string()
}
fn default_log_filename() -> String {
    DEFAULT_LOG_FILENAME.to_string()
}
fn default_speed_budget_ms() -> f64 {
    1.0
}
fn default_max_nod_samples() -> usize {
    DEFAULT_MAX_NOD_SAMPLES
}
fn default_max_rows_in_memory() -> usize {
    DEFAULT_MAX_ROWS_IN_MEMORY
}

fn default_signals_map() -> HashMap<String, SignalDefinition> {
    let mut m = HashMap::new();
    m.insert(
        "head_nod".into(),
        SignalDefinition {
            modality: "head_motion".into(),
            min_pitch_delta_deg: Some(12.0),
            min_cycles: Some(1),
            max_window_ms: Some(900.0),
            action: "toggle_pause".into(),
            ..Default::default()
        },
    );
    m.insert(
        "stem_press".into(),
        SignalDefinition {
            modality: "hardware_button".into(),
            source_row_id: Some("input:button:earpiece-stem".into()),
            action: "toggle_pause".into(),
            ..Default::default()
        },
    );
    m.insert(
        "watch_double_tap".into(),
        SignalDefinition {
            modality: "wearable_gesture".into(),
            source_row_id: Some("input:button:wrist-double-tap".into()),
            action: "toggle_pause".into(),
            ..Default::default()
        },
    );
    m.insert(
        "camera_fist".into(),
        SignalDefinition {
            modality: "camera_hand".into(),
            min_hold_ms: Some(180.0),
            min_confidence: Some(0.70),
            action: "pause".into(),
            ..Default::default()
        },
    );
    m.insert(
        "camera_palm".into(),
        SignalDefinition {
            modality: "camera_hand".into(),
            min_hold_ms: Some(180.0),
            min_confidence: Some(0.70),
            action: "toggle_pause".into(),
            ..Default::default()
        },
    );
    m.insert(
        "mouthed_word".into(),
        SignalDefinition {
            modality: "silent_speech_motion".into(),
            pause_words: Some(
                ["pause", "stop", "hold", "wait", "quiet"]
                    .iter()
                    .map(|s| (*s).to_string())
                    .collect(),
            ),
            resume_words: Some(
                ["resume", "go", "continue", "unpause"]
                    .iter()
                    .map(|s| (*s).to_string())
                    .collect(),
            ),
            min_confidence: Some(0.85),
            action: "word_directed".into(),
            ..Default::default()
        },
    );
    m.insert(
        "lip_motion".into(),
        SignalDefinition {
            modality: "camera_lips_live".into(),
            min_aperture_delta: Some(0.06),
            min_active_frames: Some(3),
            max_frame_gap_ms: Some(250.0),
            action: "live_lip_cue".into(),
            ..Default::default()
        },
    );
    m
}

impl Default for SilentSignalsConfig {
    fn default() -> Self {
        Self {
            schema_version: default_schema_version(),
            row_kind: default_row_kind(),
            log_filename: default_log_filename(),
            speed_budget_ms: default_speed_budget_ms(),
            signals: default_signals_map(),
            max_nod_samples: default_max_nod_samples(),
            max_rows_in_memory: default_max_rows_in_memory(),
        }
    }
}

fn validate_safe_filename(filename: &str, field: &str) -> Result<(), StopAiError> {
    let trimmed = filename.trim();
    if trimmed.is_empty()
        || trimmed.contains("..")
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains('\0')
    {
        return Err(StopAiError::InvalidInput {
            field: field.into(),
            detail: format!("unsafe filename: {filename:?}"),
        });
    }
    Ok(())
}

pub fn expand_tilde(path: &Path) -> PathBuf {
    if let Some(s) = path.to_str() {
        if s == "~" {
            if let Ok(home) = std::env::var("HOME") {
                return PathBuf::from(home);
            }
        } else if let Some(rest) = s.strip_prefix("~/") {
            if let Ok(home) = std::env::var("HOME") {
                return PathBuf::from(home).join(rest);
            }
        }
    }
    path.to_path_buf()
}

impl SilentSignalsConfig {
    pub fn from_path(path: impl AsRef<Path>) -> Result<Self, StopAiError> {
        let p = expand_tilde(path.as_ref());
        let raw = fs::read_to_string(&p).map_err(|e| StopAiError::IoError {
            path: p.display().to_string(),
            detail: e.to_string(),
        })?;
        Self::from_json_str(&raw)
    }

    pub fn from_json_str(raw: &str) -> Result<Self, StopAiError> {
        let cfg: Self = serde_json::from_str(raw).map_err(|e| StopAiError::SerializationError {
            detail: e.to_string(),
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<(), StopAiError> {
        if self.row_kind.trim().is_empty() {
            return Err(StopAiError::InvalidConfig {
                field: "row_kind".into(),
                detail: "row_kind must not be empty".into(),
            });
        }
        validate_safe_filename(&self.log_filename, "log_filename").map_err(|_| {
            StopAiError::InvalidConfig {
                field: "log_filename".into(),
                detail: "log_filename must be a safe non-empty relative filename".into(),
            }
        })?;
        if !self.speed_budget_ms.is_finite() || self.speed_budget_ms <= 0.0 {
            return Err(StopAiError::InvalidConfig {
                field: "speed_budget_ms".into(),
                detail: format!("must be finite > 0, got {}", self.speed_budget_ms),
            });
        }
        if self.max_nod_samples < 3
            || self.max_nod_samples > 65_536
            || self.max_rows_in_memory == 0
            || self.max_rows_in_memory > 65_536
        {
            return Err(StopAiError::InvalidConfig {
                field: "ring_buffer_bounds".into(),
                detail: "max_nod_samples in 3..=65536 and max_rows_in_memory in 1..=65536 required"
                    .into(),
            });
        }
        for (k, def) in &self.signals {
            def.validate(k)?;
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SilentSpeechSettingsRef {
    #[serde(default = "default_speech_threshold")]
    pub threshold: f64,
    #[serde(default = "default_nothing_label")]
    pub nothing_label: String,
}

fn default_speech_threshold() -> f64 {
    0.85
}
fn default_nothing_label() -> String {
    "none".to_string()
}

impl Default for SilentSpeechSettingsRef {
    fn default() -> Self {
        Self {
            threshold: default_speech_threshold(),
            nothing_label: default_nothing_label(),
        }
    }
}

impl SilentSpeechSettingsRef {
    pub fn from_settings_json_str(raw: &str) -> Result<Self, StopAiError> {
        let v: Value = serde_json::from_str(raw).map_err(|e| StopAiError::SerializationError {
            detail: e.to_string(),
        })?;
        let threshold = v
            .get("defaults")
            .and_then(|d| d.get("threshold"))
            .and_then(|t| t.as_f64())
            .or_else(|| v.get("threshold").and_then(|t| t.as_f64()))
            .unwrap_or_else(default_speech_threshold);
        let nothing_label = v
            .get("nothing_label")
            .and_then(|s| s.as_str())
            .unwrap_or("none")
            .to_string();
        if !threshold.is_finite() || !(0.0..=1.0).contains(&threshold) {
            return Err(StopAiError::InvalidConfig {
                field: "defaults.threshold".into(),
                detail: format!("must be finite in [0, 1], got {threshold}"),
            });
        }
        Ok(Self {
            threshold,
            nothing_label,
        })
    }

    pub fn from_path_or_default(path: impl AsRef<Path>) -> Self {
        let p = expand_tilde(path.as_ref());
        match fs::read_to_string(&p) {
            Ok(raw) => Self::from_settings_json_str(&raw).unwrap_or_default(),
            Err(_) => Self::default(),
        }
    }
}

// ---------------------------------------------------------------------------
// Pattern 12: Data Integrity Guards
// ---------------------------------------------------------------------------

fn check_finite(val: f64, field: &str) -> Result<f64, StopAiError> {
    if !val.is_finite() {
        return Err(StopAiError::InvalidInput {
            field: field.into(),
            detail: format!("non-finite float: {val}"),
        });
    }
    Ok(val)
}

fn check_confidence(val: f64, field: &str) -> Result<f64, StopAiError> {
    let v = check_finite(val, field)?;
    if !(0.0..=1.0).contains(&v) {
        return Err(StopAiError::InvalidInput {
            field: field.into(),
            detail: format!("confidence must be in [0.0, 1.0], got {v}"),
        });
    }
    Ok(v)
}

fn round_n(v: f64, decimals: i32) -> f64 {
    let factor = 10_f64.powi(decimals);
    (v * factor).round() / factor
}

fn utc_iso8601_ms_now() -> String {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let total_secs = dur.as_secs() as i64;
    let millis = dur.subsec_millis();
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

    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{min:02}:{sec:02}.{millis:03}+00:00")
}

// ---------------------------------------------------------------------------
// Atomic Fail-Closed KillSwitch (parity with kill_switch.py + Pattern 2/5/12/30)
// ---------------------------------------------------------------------------

struct KillSwitchInner {
    press_timestamps: VecDeque<f64>,
    reason: Option<String>,
    triggered_at_s: Option<f64>,
}

pub struct KillSwitch {
    config: KillSwitchConfig,
    stopped: AtomicBool,
    inner: Mutex<KillSwitchInner>,
}

impl KillSwitch {
    pub fn new(config: KillSwitchConfig) -> Result<Self, StopAiError> {
        config.validate()?;
        Ok(Self {
            config,
            stopped: AtomicBool::new(false),
            inner: Mutex::new(KillSwitchInner {
                press_timestamps: VecDeque::with_capacity(8),
                reason: None,
                triggered_at_s: None,
            }),
        })
    }

    pub fn with_window_s(window_s: f64) -> Result<Self, StopAiError> {
        Self::new(KillSwitchConfig {
            window_s,
            ..Default::default()
        })
    }

    pub fn config(&self) -> &KillSwitchConfig {
        &self.config
    }

    pub fn on_key_press(&self, key: &str, t: f64) -> Result<bool, StopAiError> {
        let t = check_finite(t, "t")?;
        if !key.trim().eq_ignore_ascii_case(&self.config.key) {
            return Ok(false);
        }
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(&last) = guard.press_timestamps.back() {
            if t < last {
                guard.press_timestamps.clear();
            }
        }
        let cutoff = t - self.config.window_s;
        guard.press_timestamps.retain(|&ts| ts >= cutoff);
        guard.press_timestamps.push_back(t);
        if guard.press_timestamps.len() >= self.config.presses_to_stop {
            guard.press_timestamps.clear();
            let reason = if self.config.key.eq_ignore_ascii_case("escape")
                && self.config.presses_to_stop == 2
            {
                "Esc pressed twice".to_string()
            } else {
                format!(
                    "{} pressed {} times within {:.3}s",
                    self.config.key, self.config.presses_to_stop, self.config.window_s
                )
            };
            if !self.stopped.swap(true, Ordering::SeqCst) {
                guard.reason = Some(reason);
                guard.triggered_at_s = Some(t);
            }
            return Ok(true);
        }
        Ok(false)
    }

    pub fn on_escape(&self, t: f64) -> Result<bool, StopAiError> {
        let key = self.config.key.clone();
        self.on_key_press(&key, t)
    }

    pub fn trigger(&self, reason: impl Into<String>) {
        let reason_str = reason.into();
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if !self.stopped.swap(true, Ordering::SeqCst) {
            guard.reason = Some(reason_str);
        }
    }

    pub fn stopped(&self) -> bool {
        self.stopped.load(Ordering::SeqCst)
    }

    pub fn reason(&self) -> Option<String> {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.reason.clone()
    }

    pub fn snapshot(&self) -> KillSwitchSnapshot {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        KillSwitchSnapshot {
            stopped: self.stopped.load(Ordering::SeqCst),
            reason: guard.reason.clone(),
            triggered_at_s: guard.triggered_at_s,
            buffered_presses: guard.press_timestamps.len(),
            window_s: self.config.window_s,
            presses_to_stop: self.config.presses_to_stop,
            key: self.config.key.clone(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KillSwitchSnapshot {
    pub stopped: bool,
    pub reason: Option<String>,
    pub triggered_at_s: Option<f64>,
    pub buffered_presses: usize,
    pub window_s: f64,
    pub presses_to_stop: usize,
    pub key: String,
}

// ---------------------------------------------------------------------------
// Canonical PauseResumeRow & Owner-Only JSONL Log
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PauseResumeRow {
    pub row_kind: String,
    pub state: String,
    pub signal_kind: String,
    pub modality: String,
    pub source_row_id: Option<String>,
    pub actor_id: String,
    pub epoch: u64,
    pub at: String,
    pub ts_monotonic_ms: f64,
    pub confidence: f64,
    #[serde(default)]
    pub payload: Map<String, Value>,
}

pub fn write_pause_resume_row(
    data_dir: impl AsRef<Path>,
    row: &PauseResumeRow,
    filename: &str,
) -> Result<PathBuf, StopAiError> {
    validate_safe_filename(filename, "filename")?;
    let dir = expand_tilde(data_dir.as_ref());
    #[cfg(unix)]
    {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true).mode(0o700);
        builder.create(&dir).map_err(|e| StopAiError::IoError {
            path: dir.display().to_string(),
            detail: e.to_string(),
        })?;
    }
    #[cfg(not(unix))]
    {
        fs::create_dir_all(&dir).map_err(|e| StopAiError::IoError {
            path: dir.display().to_string(),
            detail: e.to_string(),
        })?;
    }

    let path = dir.join(filename);
    let mut opts = OpenOptions::new();
    opts.create(true).append(true).write(true);
    #[cfg(unix)]
    opts.mode(0o600);

    let mut fh = opts.open(&path).map_err(|e| StopAiError::IoError {
        path: path.display().to_string(),
        detail: e.to_string(),
    })?;
    let line = serde_json::to_string(row).map_err(|e| StopAiError::SerializationError {
        detail: e.to_string(),
    })?;
    writeln!(fh, "{line}").map_err(|e| StopAiError::IoError {
        path: path.display().to_string(),
        detail: e.to_string(),
    })?;
    Ok(path)
}

pub fn read_pause_resume_rows(
    data_dir: impl AsRef<Path>,
    filename: &str,
) -> Result<Vec<PauseResumeRow>, StopAiError> {
    validate_safe_filename(filename, "filename")?;
    let path = expand_tilde(data_dir.as_ref()).join(filename);
    if !path.is_file() {
        return Ok(Vec::new());
    }
    let fh = fs::File::open(&path).map_err(|e| StopAiError::IoError {
        path: path.display().to_string(),
        detail: e.to_string(),
    })?;
    let reader = BufReader::new(fh);
    let mut rows = Vec::new();
    for line_res in reader.lines() {
        let line = line_res.map_err(|e| StopAiError::IoError {
            path: path.display().to_string(),
            detail: e.to_string(),
        })?;
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let row: PauseResumeRow =
            serde_json::from_str(trimmed).map_err(|e| StopAiError::SerializationError {
                detail: e.to_string(),
            })?;
        rows.push(row);
    }
    Ok(rows)
}

// ---------------------------------------------------------------------------
// Live Mouthed Word & Lip Frame Outcomes
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MouthedWordOutcome {
    pub accepted: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    pub word: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub confidence: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lip_active: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ts_monotonic_ms: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub actor_id: Option<String>,
    pub row: Option<PauseResumeRow>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LipFrameOutcome {
    pub lip_active: bool,
    pub active_frames: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub word: Option<String>,
    pub row: Option<PauseResumeRow>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mouthed_outcome: Option<MouthedWordOutcome>,
}

// ---------------------------------------------------------------------------
// Unified V14 SilentSignalHub
// ---------------------------------------------------------------------------

pub type RowCallback = Box<dyn Fn(&PauseResumeRow) + Send + Sync>;
pub type LiveMouthedCallback = Box<dyn Fn(&MouthedWordOutcome) + Send + Sync>;

pub struct SilentSignalHub {
    data_dir: Option<PathBuf>,
    config: SilentSignalsConfig,
    speech_settings: SilentSpeechSettingsRef,
    lifecycle: HubLifecycleState,
    paused: bool,
    epoch: u64,
    rows: VecDeque<PauseResumeRow>,
    nod_samples: VecDeque<(f64, f64)>,
    hand_hold_start: HashMap<String, f64>,
    lip_active_frames: usize,
    lip_last_ts_ms: Option<f64>,
    lip_baseline: Option<f64>,
    on_row: Option<RowCallback>,
    on_live_mouthed: Option<LiveMouthedCallback>,
}

impl SilentSignalHub {
    pub fn new(
        data_dir: Option<PathBuf>,
        config: SilentSignalsConfig,
        speech_settings: SilentSpeechSettingsRef,
    ) -> Result<Self, StopAiError> {
        config.validate()?;
        let max_nod = config.max_nod_samples;
        let max_rows = config.max_rows_in_memory;
        Ok(Self {
            data_dir: data_dir.map(|p| expand_tilde(&p)),
            config,
            speech_settings,
            lifecycle: HubLifecycleState::Active,
            paused: false,
            epoch: 0,
            rows: VecDeque::with_capacity(max_rows.min(256)),
            nod_samples: VecDeque::with_capacity(max_nod.min(64)),
            hand_hold_start: HashMap::new(),
            lip_active_frames: 0,
            lip_last_ts_ms: None,
            lip_baseline: None,
            on_row: None,
            on_live_mouthed: None,
        })
    }

    pub fn set_on_row(&mut self, cb: Option<RowCallback>) {
        self.on_row = cb;
    }

    pub fn set_on_live_mouthed(&mut self, cb: Option<LiveMouthedCallback>) {
        self.on_live_mouthed = cb;
    }

    pub fn lifecycle_state(&self) -> HubLifecycleState {
        self.lifecycle
    }

    pub fn is_paused(&self) -> bool {
        self.paused
    }

    pub fn epoch(&self) -> u64 {
        self.epoch
    }

    pub fn rows(&self) -> &VecDeque<PauseResumeRow> {
        &self.rows
    }

    pub fn config(&self) -> &SilentSignalsConfig {
        &self.config
    }

    /// Engage fail-closed emergency stop (e.g., from KillSwitch).
    pub fn enter_stopped(&mut self) -> Result<(), StopAiError> {
        self.lifecycle = self.lifecycle.transition(HubLifecycleState::Stopped)?;
        self.paused = true;
        Ok(())
    }

    /// Explicit authorized reset from Stopped back to Active.
    pub fn authorized_reset(&mut self, actor_id: &str) -> Result<(), StopAiError> {
        if actor_id.trim().is_empty() {
            return Err(StopAiError::InvalidInput {
                field: "actor_id".into(),
                detail: "authorized_reset requires a non-empty actor_id".into(),
            });
        }
        self.lifecycle = HubLifecycleState::Active;
        self.paused = false;
        self.nod_samples.clear();
        self.hand_hold_start.clear();
        self.lip_active_frames = 0;
        Ok(())
    }

    fn next_toggle_state(&self) -> &'static str {
        if self.paused {
            "resumed"
        } else {
            "paused"
        }
    }

    /// Pattern 2 atomicity: validate transition & persist to disk BEFORE committing in-memory
    /// lifecycle/paused/epoch mutations so a failed write or refused transition never corrupts state.
    #[allow(clippy::too_many_arguments)]
    fn emit_row(
        &mut self,
        signal_kind: &str,
        target_state: &str,
        actor_id: &str,
        ts_ms: f64,
        confidence: f64,
        source_row_id: Option<&str>,
        payload: Map<String, Value>,
    ) -> Result<PauseResumeRow, StopAiError> {
        let next_lifecycle = match target_state {
            "paused" => HubLifecycleState::Paused,
            "resumed" => HubLifecycleState::Active,
            other => {
                return Err(StopAiError::InvalidInput {
                    field: "target_state".into(),
                    detail: format!("expected 'paused' or 'resumed', got {other:?}"),
                });
            }
        };
        let validated_lifecycle = self.lifecycle.transition(next_lifecycle)?;
        let sig_cfg = self.config.signals.get(signal_kind);
        let next_epoch = self.epoch + 1;

        let resolved_modality = sig_cfg
            .map(|c| c.modality.clone())
            .filter(|m| !m.is_empty())
            .unwrap_or_else(|| "unknown".to_string());
        let resolved_source = source_row_id
            .map(|s| s.to_string())
            .or_else(|| sig_cfg.and_then(|c| c.source_row_id.clone()));
        let clean_actor = if actor_id.trim().is_empty() {
            "actor:person".to_string()
        } else {
            actor_id.to_string()
        };

        let row = PauseResumeRow {
            row_kind: self.config.row_kind.clone(),
            state: target_state.to_string(),
            signal_kind: signal_kind.to_string(),
            modality: resolved_modality,
            source_row_id: resolved_source,
            actor_id: clean_actor,
            epoch: next_epoch,
            at: utc_iso8601_ms_now(),
            ts_monotonic_ms: ts_ms,
            confidence: round_n(confidence.clamp(0.0, 1.0), 4),
            payload,
        };

        if let Some(ref dir) = self.data_dir {
            write_pause_resume_row(dir, &row, &self.config.log_filename)?;
        }

        // Commit state atomically only after validation + persistence succeeded
        self.lifecycle = validated_lifecycle;
        self.paused = target_state == "paused";
        self.epoch = next_epoch;
        if self.rows.len() >= self.config.max_rows_in_memory {
            self.rows.pop_front();
        }
        self.rows.push_back(row.clone());

        if let Some(ref cb) = self.on_row {
            cb(&row);
        }
        Ok(row)
    }

    // 1. Head nod (pitch oscillation down-and-up)
    pub fn on_head_pitch(
        &mut self,
        pitch_deg: f64,
        ts_ms: f64,
        actor_id: &str,
        source_row_id: Option<&str>,
    ) -> Result<Option<PauseResumeRow>, StopAiError> {
        let pitch_deg = check_finite(pitch_deg, "pitch_deg")?;
        let ts_ms = check_finite(ts_ms, "ts_ms")?;

        let cfg = self.config.signals.get("head_nod");
        let min_delta = cfg.and_then(|c| c.min_pitch_delta_deg).unwrap_or(12.0);
        let max_win = cfg.and_then(|c| c.max_window_ms).unwrap_or(900.0);

        if self.nod_samples.len() >= self.config.max_nod_samples {
            self.nod_samples.pop_front();
        }
        self.nod_samples.push_back((ts_ms, pitch_deg));
        let cutoff = ts_ms - max_win;
        // Filter ALL out-of-window samples (safe even on out-of-order timestamps)
        self.nod_samples.retain(|&(t, _)| t >= cutoff);

        if self.nod_samples.len() < 3 {
            return Ok(None);
        }
        let (Some(&(_, start_p)), Some(&(_, end_p))) =
            (self.nod_samples.front(), self.nod_samples.back())
        else {
            return Ok(None);
        };
        let peak_down = self
            .nod_samples
            .iter()
            .map(|&(_, p)| p)
            .fold(f64::INFINITY, f64::min);
        let drop = start_p - peak_down;
        let recovery = end_p - peak_down;
        if drop >= min_delta && recovery >= min_delta * 0.5 {
            let mut payload = Map::new();
            payload.insert("pitch_drop_deg".into(), json!(round_n(drop, 2)));
            payload.insert("recovery_deg".into(), json!(round_n(recovery, 2)));
            let conf = (drop / (min_delta * 1.5)).min(1.0);
            let target = self.next_toggle_state();
            // Emit FIRST so failed transition/IO never clears buffered samples prematurely!
            let row =
                self.emit_row("head_nod", target, actor_id, ts_ms, conf, source_row_id, payload)?;
            self.nod_samples.clear();
            return Ok(Some(row));
        }
        Ok(None)
    }

    // 2. Stem press (hardware button / wearable stem)
    pub fn on_stem_press(
        &mut self,
        ts_ms: f64,
        actor_id: &str,
        source_row_id: Option<&str>,
        state_override: Option<&str>,
    ) -> Result<PauseResumeRow, StopAiError> {
        let ts_ms = check_finite(ts_ms, "ts_ms")?;
        let target = match state_override {
            Some("paused") => "paused",
            Some("resumed") => "resumed",
            _ => self.next_toggle_state(),
        };
        let mut payload = Map::new();
        payload.insert("trigger".into(), json!("stem_press"));
        self.emit_row("stem_press", target, actor_id, ts_ms, 1.0, source_row_id, payload)
    }

    // 3. Watch double tap
    pub fn on_watch_double_tap(
        &mut self,
        ts_ms: f64,
        actor_id: &str,
        source_row_id: Option<&str>,
        state_override: Option<&str>,
    ) -> Result<PauseResumeRow, StopAiError> {
        let ts_ms = check_finite(ts_ms, "ts_ms")?;
        let target = match state_override {
            Some("paused") => "paused",
            Some("resumed") => "resumed",
            _ => self.next_toggle_state(),
        };
        let mut payload = Map::new();
        payload.insert("trigger".into(), json!("watch_double_tap"));
        self.emit_row(
            "watch_double_tap",
            target,
            actor_id,
            ts_ms,
            1.0,
            source_row_id,
            payload,
        )
    }

    // 4 & 5. Camera hand pose
    pub fn on_camera_hand_pose(
        &mut self,
        pose: &str,
        confidence: f64,
        ts_ms: f64,
        actor_id: &str,
        source_row_id: Option<&str>,
    ) -> Result<Option<PauseResumeRow>, StopAiError> {
        let confidence = check_confidence(confidence, "confidence")?;
        let ts_ms = check_finite(ts_ms, "ts_ms")?;
        let clean_pose = pose.trim().to_ascii_lowercase();
        if clean_pose.is_empty() || clean_pose == "none" {
            self.hand_hold_start.clear();
            return Ok(None);
        }

        let prefixed = format!("camera_{clean_pose}");
        let signal_kind = if self.config.signals.contains_key(&prefixed) {
            prefixed
        } else if self.config.signals.contains_key(&clean_pose) {
            clean_pose.clone()
        } else {
            self.hand_hold_start.clear();
            return Ok(None);
        };

        let cfg = self.config.signals.get(&signal_kind);
        let min_conf = cfg.and_then(|c| c.min_confidence).unwrap_or(0.70);
        let min_hold_ms = cfg.and_then(|c| c.min_hold_ms).unwrap_or(180.0);
        let action = cfg
            .map(|c| c.action.clone())
            .unwrap_or_else(|| "toggle_pause".to_string());

        if confidence < min_conf {
            self.hand_hold_start.remove(&signal_kind);
            return Ok(None);
        }

        let start = match self.hand_hold_start.get(&signal_kind).copied() {
            Some(s) if ts_ms >= s => s,
            _ => {
                self.hand_hold_start.insert(signal_kind, ts_ms);
                return Ok(None);
            }
        };

        let held_ms = ts_ms - start;
        if held_ms < min_hold_ms {
            return Ok(None);
        }

        let target = match action.as_str() {
            "pause" => "paused",
            "resume" => "resumed",
            _ => self.next_toggle_state(),
        };
        let mut payload = Map::new();
        payload.insert("pose".into(), json!(clean_pose));
        payload.insert("held_ms".into(), json!(round_n(held_ms, 2)));
        // Emit FIRST so failed transition/IO does not clear hold tracking!
        let row = self.emit_row(
            &signal_kind,
            target,
            actor_id,
            ts_ms,
            confidence,
            source_row_id,
            payload,
        )?;
        self.hand_hold_start.remove(&signal_kind);
        Ok(Some(row))
    }

    // 6. Mouthed words on the live path
    pub fn on_mouthed_word(
        &mut self,
        word: &str,
        confidence: f64,
        ts_ms: f64,
        actor_id: &str,
        source_row_id: Option<&str>,
        lip_active: bool,
    ) -> Result<MouthedWordOutcome, StopAiError> {
        let confidence = check_confidence(confidence, "confidence")?;
        let ts_ms = check_finite(ts_ms, "ts_ms")?;

        let cfg = self.config.signals.get("mouthed_word");
        let nothing_label = self.speech_settings.nothing_label.to_ascii_lowercase();
        let min_conf = cfg
            .and_then(|c| c.min_confidence)
            .unwrap_or(self.speech_settings.threshold);
        let clean_word = word.trim().to_ascii_lowercase();

        if clean_word.is_empty() || clean_word == nothing_label || confidence < min_conf {
            return Ok(MouthedWordOutcome {
                accepted: false,
                kind: None,
                word: clean_word,
                confidence: None,
                lip_active: None,
                ts_monotonic_ms: None,
                actor_id: None,
                row: None,
                reason: Some("below_threshold_or_none".into()),
            });
        }

        let pause_words: HashSet<String> = cfg
            .and_then(|c| c.pause_words.as_ref())
            .map(|v| v.iter().map(|w| w.to_ascii_lowercase()).collect())
            .unwrap_or_else(|| {
                ["pause", "stop", "hold"]
                    .iter()
                    .map(|s| (*s).to_string())
                    .collect()
            });
        let resume_words: HashSet<String> = cfg
            .and_then(|c| c.resume_words.as_ref())
            .map(|v| v.iter().map(|w| w.to_ascii_lowercase()).collect())
            .unwrap_or_else(|| {
                ["resume", "go", "continue"]
                    .iter()
                    .map(|s| (*s).to_string())
                    .collect()
            });

        let mut payload = Map::new();
        payload.insert("word".into(), json!(clean_word));
        payload.insert("lip_active".into(), json!(lip_active));

        let row = if pause_words.contains(&clean_word) {
            Some(self.emit_row(
                "mouthed_word",
                "paused",
                actor_id,
                ts_ms,
                confidence,
                source_row_id,
                payload,
            )?)
        } else if resume_words.contains(&clean_word) {
            Some(self.emit_row(
                "mouthed_word",
                "resumed",
                actor_id,
                ts_ms,
                confidence,
                source_row_id,
                payload,
            )?)
        } else {
            None
        };

        let outcome = MouthedWordOutcome {
            accepted: true,
            kind: Some("mouthed_word".into()),
            word: clean_word,
            confidence: Some(round_n(confidence, 4)),
            lip_active: Some(lip_active),
            ts_monotonic_ms: Some(ts_ms),
            actor_id: Some(actor_id.to_string()),
            row,
            reason: None,
        };
        if let Some(ref cb) = self.on_live_mouthed {
            cb(&outcome);
        }
        Ok(outcome)
    }

    // 7. Live lip-aperture frames
    pub fn on_lip_frame(
        &mut self,
        aperture: f64,
        ts_ms: f64,
        word_hint: Option<&str>,
        confidence: f64,
        actor_id: &str,
        source_row_id: Option<&str>,
    ) -> Result<LipFrameOutcome, StopAiError> {
        let aperture = check_finite(aperture, "aperture")?;
        let ts_ms = check_finite(ts_ms, "ts_ms")?;
        let confidence = check_confidence(confidence, "confidence")?;

        let cfg = self.config.signals.get("lip_motion");
        let min_delta = cfg.and_then(|c| c.min_aperture_delta).unwrap_or(0.06);
        let min_frames = cfg.and_then(|c| c.min_active_frames).unwrap_or(3);
        let max_gap = cfg.and_then(|c| c.max_frame_gap_ms).unwrap_or(250.0);

        if let Some(last_ts) = self.lip_last_ts_ms {
            if (ts_ms - last_ts) > max_gap || ts_ms < last_ts {
                self.lip_active_frames = 0;
            }
        }
        self.lip_last_ts_ms = Some(ts_ms);

        let baseline = match self.lip_baseline {
            Some(b) => b,
            None => {
                self.lip_baseline = Some(aperture);
                return Ok(LipFrameOutcome {
                    lip_active: false,
                    active_frames: 0,
                    word: None,
                    row: None,
                    mouthed_outcome: None,
                });
            }
        };

        let delta = (aperture - baseline).abs();
        if delta >= min_delta {
            self.lip_active_frames += 1;
        } else {
            self.lip_baseline = Some(baseline * 0.9 + aperture * 0.1);
            self.lip_active_frames = 0;
        }

        let is_active = self.lip_active_frames >= min_frames;
        if is_active {
            if let Some(hint) = word_hint.filter(|w| !w.trim().is_empty()) {
                let res = self.on_mouthed_word(
                    hint,
                    confidence,
                    ts_ms,
                    actor_id,
                    source_row_id,
                    true,
                )?;
                // Both control words (row.is_some()) and accepted non-control mouthed words
                // (res.accepted && row.is_none(), which already fired `on_live_mouthed`) are returned!
                if res.accepted {
                    let row = res.row.clone();
                    self.lip_active_frames = 0;
                    return Ok(LipFrameOutcome {
                        lip_active: true,
                        active_frames: min_frames,
                        word: Some(hint.to_string()),
                        row,
                        mouthed_outcome: Some(res),
                    });
                }
            } else {
                let active_count = self.lip_active_frames;
                let mut payload = Map::new();
                payload.insert("aperture_delta".into(), json!(round_n(delta, 4)));
                payload.insert("active_frames".into(), json!(active_count));
                let target = self.next_toggle_state();
                let conf = (delta / (min_delta * 2.0)).min(1.0);
                let row = self.emit_row(
                    "lip_motion",
                    target,
                    actor_id,
                    ts_ms,
                    conf,
                    source_row_id,
                    payload,
                )?;
                self.lip_active_frames = 0;
                return Ok(LipFrameOutcome {
                    lip_active: true,
                    active_frames: min_frames,
                    word: None,
                    row: Some(row),
                    mouthed_outcome: None,
                });
            }
        }

        Ok(LipFrameOutcome {
            lip_active: is_active,
            active_frames: self.lip_active_frames,
            word: None,
            row: None,
            mouthed_outcome: None,
        })
    }

    /// Pattern 81: Open-DATA custom signal firing for any registered signal_kind.
    #[allow(clippy::too_many_arguments)]
    pub fn on_registered_signal(
        &mut self,
        signal_kind: &str,
        confidence: f64,
        ts_ms: f64,
        actor_id: &str,
        source_row_id: Option<&str>,
        state_override: Option<&str>,
        payload: Map<String, Value>,
    ) -> Result<Option<PauseResumeRow>, StopAiError> {
        let confidence = check_confidence(confidence, "confidence")?;
        let ts_ms = check_finite(ts_ms, "ts_ms")?;
        let def = self
            .config
            .signals
            .get(signal_kind)
            .ok_or_else(|| StopAiError::UnknownSignal {
                signal_kind: signal_kind.to_string(),
            })?
            .clone();
        if let Some(min_c) = def.min_confidence {
            if confidence < min_c {
                return Ok(None);
            }
        }
        let target = match state_override {
            Some("paused") => "paused",
            Some("resumed") => "resumed",
            _ => match def.action.as_str() {
                "pause" => "paused",
                "resume" => "resumed",
                _ => self.next_toggle_state(),
            },
        };
        let row = self.emit_row(
            signal_kind,
            target,
            actor_id,
            ts_ms,
            confidence,
            source_row_id,
            payload,
        )?;
        Ok(Some(row))
    }

    pub fn process_event(&mut self, event: &HubEvent) -> Result<Value, StopAiError> {
        let actor = event.actor_id.as_deref().unwrap_or("actor:person");
        let src = event.source_row_id.as_deref();
        match event.kind.as_str() {
            "enter_stopped" => {
                self.enter_stopped()?;
                Ok(json!({
                    "ok": true,
                    "lifecycle": self.lifecycle.as_str(),
                    "paused": self.paused,
                    "epoch": self.epoch,
                }))
            }
            "authorized_reset" => {
                let reset_actor = event.actor_id.as_deref().unwrap_or("");
                self.authorized_reset(reset_actor)?;
                Ok(json!({
                    "ok": true,
                    "lifecycle": self.lifecycle.as_str(),
                    "paused": self.paused,
                    "epoch": self.epoch,
                }))
            }
            "head_pitch" | "head_nod" => {
                let pitch = event.pitch_deg.ok_or_else(|| StopAiError::InvalidInput {
                    field: "pitch_deg".into(),
                    detail: "required for head_pitch event".into(),
                })?;
                let row = self.on_head_pitch(pitch, event.ts_ms, actor, src)?;
                Ok(json!({ "ok": true, "paused": self.paused, "epoch": self.epoch, "row": row }))
            }
            "stem_press" => {
                let row = self.on_stem_press(
                    event.ts_ms,
                    actor,
                    src,
                    event.state_override.as_deref(),
                )?;
                Ok(json!({ "ok": true, "paused": self.paused, "epoch": self.epoch, "row": row }))
            }
            "watch_double_tap" => {
                let row = self.on_watch_double_tap(
                    event.ts_ms,
                    actor,
                    src,
                    event.state_override.as_deref(),
                )?;
                Ok(json!({ "ok": true, "paused": self.paused, "epoch": self.epoch, "row": row }))
            }
            "camera_hand_pose" => {
                let pose = event.pose.as_deref().unwrap_or("none");
                let conf = event.confidence.unwrap_or(0.0);
                let row = self.on_camera_hand_pose(pose, conf, event.ts_ms, actor, src)?;
                Ok(json!({ "ok": true, "paused": self.paused, "epoch": self.epoch, "row": row }))
            }
            "mouthed_word" => {
                let word = event.word.as_deref().unwrap_or("");
                let conf = event.confidence.unwrap_or(0.0);
                let lip_active = event.lip_active.unwrap_or(true);
                let out = self.on_mouthed_word(word, conf, event.ts_ms, actor, src, lip_active)?;
                Ok(json!({ "ok": true, "paused": self.paused, "epoch": self.epoch, "outcome": out }))
            }
            "lip_frame" | "lip_motion" => {
                let aperture = event.aperture.ok_or_else(|| StopAiError::InvalidInput {
                    field: "aperture".into(),
                    detail: "required for lip_frame event".into(),
                })?;
                let conf = event.confidence.unwrap_or(0.9);
                let out = self.on_lip_frame(
                    aperture,
                    event.ts_ms,
                    event.word_hint.as_deref(),
                    conf,
                    actor,
                    src,
                )?;
                Ok(json!({ "ok": true, "paused": self.paused, "epoch": self.epoch, "outcome": out }))
            }
            other => {
                let conf = event.confidence.unwrap_or(1.0);
                let row = self.on_registered_signal(
                    other,
                    conf,
                    event.ts_ms,
                    actor,
                    src,
                    event.state_override.as_deref(),
                    event.payload.clone().unwrap_or_default(),
                )?;
                Ok(json!({ "ok": true, "paused": self.paused, "epoch": self.epoch, "row": row }))
            }
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubEvent {
    pub kind: String,
    #[serde(default)]
    pub ts_ms: f64,
    #[serde(default)]
    pub actor_id: Option<String>,
    #[serde(default)]
    pub source_row_id: Option<String>,
    #[serde(default)]
    pub pitch_deg: Option<f64>,
    #[serde(default)]
    pub pose: Option<String>,
    #[serde(default)]
    pub word: Option<String>,
    #[serde(default)]
    pub word_hint: Option<String>,
    #[serde(default)]
    pub aperture: Option<f64>,
    #[serde(default)]
    pub confidence: Option<f64>,
    #[serde(default)]
    pub lip_active: Option<bool>,
    #[serde(default)]
    pub state_override: Option<String>,
    #[serde(default)]
    pub payload: Option<Map<String, Value>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KillSwitchEvalRequest {
    #[serde(default)]
    pub config: KillSwitchConfig,
    #[serde(default)]
    pub presses: Vec<KillPressInput>,
    #[serde(default)]
    pub manual_trigger_reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KillPressInput {
    #[serde(default = "default_kill_key")]
    pub key: String,
    pub t: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubInitRequest {
    #[serde(default)]
    pub data_dir: Option<String>,
    #[serde(default)]
    pub config: SilentSignalsConfig,
    #[serde(default)]
    pub speech_settings: SilentSpeechSettingsRef,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubBatchRequest {
    #[serde(default)]
    pub init: Option<HubInitRequest>,
    pub events: Vec<HubEvent>,
}

pub fn eval_kill_switch_batch(req: &KillSwitchEvalRequest) -> Result<Value, StopAiError> {
    let ks = KillSwitch::new(req.config.clone())?;
    let mut triggers = Vec::with_capacity(req.presses.len());
    for p in &req.presses {
        triggers.push(ks.on_key_press(&p.key, p.t)?);
    }
    if let Some(ref reason) = req.manual_trigger_reason {
        ks.trigger(reason.clone());
    }
    Ok(json!({
        "ok": true,
        "triggers": triggers,
        "snapshot": ks.snapshot(),
    }))
}

pub fn eval_hub_batch(req: &HubBatchRequest) -> Result<Value, StopAiError> {
    let init = req.init.clone().unwrap_or(HubInitRequest {
        data_dir: None,
        config: SilentSignalsConfig::default(),
        speech_settings: SilentSpeechSettingsRef::default(),
    });
    let mut hub = SilentSignalHub::new(
        init.data_dir.map(PathBuf::from),
        init.config,
        init.speech_settings,
    )?;
    let mut results = Vec::with_capacity(req.events.len());
    for ev in &req.events {
        results.push(hub.process_event(ev)?);
    }
    Ok(json!({
        "ok": true,
        "lifecycle": hub.lifecycle_state().as_str(),
        "paused": hub.is_paused(),
        "epoch": hub.epoch(),
        "rows_emitted": hub.rows().len(),
        "results": results,
    }))
}

// ---------------------------------------------------------------------------
// C-ABI FFI Exports (ALL wrapped in catch_unwind; ZERO production .unwrap())
// ---------------------------------------------------------------------------

fn into_c_string(s: String) -> *mut c_char {
    let sanitized = if s.as_bytes().contains(&0) {
        s.replace('\0', "")
    } else {
        s
    };
    match CString::new(sanitized) {
        Ok(cs) => cs.into_raw(),
        Err(_) => c"{\"ok\":false,\"code\":\"STOP_AI_NUL_BYTE\",\"error\":\"nul byte in response\"}"
            .to_owned()
            .into_raw(),
    }
}

fn err_to_c_json(err: &StopAiError) -> *mut c_char {
    into_c_string(
        json!({
            "ok": false,
            "code": err.code_string(),
            "retryable": err.is_retryable(),
            "fatal": err.is_fatal(),
            "remediation": err.remediation(),
            "error": err.to_string(),
        })
        .to_string(),
    )
}

fn ffi_guard<F: FnOnce() -> *mut c_char>(f: F) -> *mut c_char {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(ptr) => ptr,
        Err(_) => into_c_string(
            json!({
                "ok": false,
                "code": "STOP_AI_INTERNAL_PANIC",
                "retryable": false,
                "fatal": true,
                "error": "internal panic caught at FFI boundary",
            })
            .to_string(),
        ),
    }
}

unsafe fn read_c_str(ptr: *const c_char) -> Result<String, StopAiError> {
    if ptr.is_null() {
        return Err(StopAiError::InvalidInput {
            field: "json_ptr".into(),
            detail: "null pointer".into(),
        });
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|e| StopAiError::SerializationError {
            detail: format!("invalid utf-8: {e}"),
        })
}

#[no_mangle]
pub unsafe extern "C" fn stop_ai_kill_switch_eval_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: KillSwitchEvalRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&StopAiError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match eval_kill_switch_batch(&req) {
            Ok(v) => into_c_string(v.to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn stop_ai_hub_batch_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: HubBatchRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&StopAiError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match eval_hub_batch(&req) {
            Ok(v) => into_c_string(v.to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn stop_ai_hub_create(init_json_ptr: *const c_char) -> *mut c_void {
    match catch_unwind(AssertUnwindSafe(|| {
        let init = if init_json_ptr.is_null() {
            HubInitRequest {
                data_dir: None,
                config: SilentSignalsConfig::default(),
                speech_settings: SilentSpeechSettingsRef::default(),
            }
        } else {
            let raw = match read_c_str(init_json_ptr) {
                Ok(s) => s,
                Err(_) => return std::ptr::null_mut(),
            };
            match serde_json::from_str(&raw) {
                Ok(r) => r,
                Err(_) => return std::ptr::null_mut(),
            }
        };
        match SilentSignalHub::new(
            init.data_dir.map(PathBuf::from),
            init.config,
            init.speech_settings,
        ) {
            Ok(hub) => Box::into_raw(Box::new(Mutex::new(hub))) as *mut c_void,
            Err(_) => std::ptr::null_mut(),
        }
    })) {
        Ok(ptr) => ptr,
        Err(_) => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn stop_ai_hub_process_json(
    handle: *mut c_void,
    event_json_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        if handle.is_null() {
            return err_to_c_json(&StopAiError::InvalidInput {
                field: "handle".into(),
                detail: "null hub handle".into(),
            });
        }
        let raw = match read_c_str(event_json_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let ev: HubEvent = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&StopAiError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        let mtx = &*(handle as *const Mutex<SilentSignalHub>);
        let mut hub = mtx.lock().unwrap_or_else(|e| e.into_inner());
        match hub.process_event(&ev) {
            Ok(v) => into_c_string(v.to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn stop_ai_hub_enter_stopped_json(handle: *mut c_void) -> *mut c_char {
    ffi_guard(|| {
        if handle.is_null() {
            return err_to_c_json(&StopAiError::InvalidInput {
                field: "handle".into(),
                detail: "null hub handle".into(),
            });
        }
        let mtx = &*(handle as *const Mutex<SilentSignalHub>);
        let mut hub = mtx.lock().unwrap_or_else(|e| e.into_inner());
        match hub.enter_stopped() {
            Ok(()) => into_c_string(
                json!({
                    "ok": true,
                    "lifecycle": hub.lifecycle_state().as_str(),
                    "paused": hub.is_paused(),
                })
                .to_string(),
            ),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn stop_ai_hub_authorized_reset_json(
    handle: *mut c_void,
    actor_json_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        if handle.is_null() {
            return err_to_c_json(&StopAiError::InvalidInput {
                field: "handle".into(),
                detail: "null hub handle".into(),
            });
        }
        let raw = match read_c_str(actor_json_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let v: Value = match serde_json::from_str(&raw) {
            Ok(val) => val,
            Err(e) => {
                return err_to_c_json(&StopAiError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        let actor_id = v.get("actor_id").and_then(|x| x.as_str()).unwrap_or("");
        let mtx = &*(handle as *const Mutex<SilentSignalHub>);
        let mut hub = mtx.lock().unwrap_or_else(|e| e.into_inner());
        match hub.authorized_reset(actor_id) {
            Ok(()) => into_c_string(
                json!({
                    "ok": true,
                    "lifecycle": hub.lifecycle_state().as_str(),
                    "paused": hub.is_paused(),
                })
                .to_string(),
            ),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn stop_ai_hub_state_json(handle: *mut c_void) -> *mut c_char {
    ffi_guard(|| {
        if handle.is_null() {
            return err_to_c_json(&StopAiError::InvalidInput {
                field: "handle".into(),
                detail: "null hub handle".into(),
            });
        }
        let mtx = &*(handle as *const Mutex<SilentSignalHub>);
        let hub = mtx.lock().unwrap_or_else(|e| e.into_inner());
        into_c_string(
            json!({
                "ok": true,
                "lifecycle": hub.lifecycle_state().as_str(),
                "allowed_operations": hub.lifecycle_state().allowed_operations(),
                "paused": hub.is_paused(),
                "epoch": hub.epoch(),
                "rows_in_memory": hub.rows().len(),
            })
            .to_string(),
        )
    })
}

#[no_mangle]
pub unsafe extern "C" fn stop_ai_hub_destroy(handle: *mut c_void) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !handle.is_null() {
            let _ = Box::from_raw(handle as *mut Mutex<SilentSignalHub>);
        }
    }));
}

#[no_mangle]
pub unsafe extern "C" fn stop_ai_free_string(ptr: *mut c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !ptr.is_null() {
            let _ = CString::from_raw(ptr);
        }
    }));
}

// ---------------------------------------------------------------------------
// Comprehensive & Hostile Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("stop_ai_engine_test_{tag}_{nanos}"))
    }

    #[test]
    fn loads_real_read_data_kill_switch_and_silent_signals_json() {
        let ks_cfg =
            KillSwitchConfig::from_json_str(include_str!("../../../read-data/kill-switch.json"))
                .unwrap();
        assert_eq!(ks_cfg.window_s, 1.0);
        assert_eq!(ks_cfg.presses_to_stop, 2);
        assert_eq!(ks_cfg.key, "escape");

        let sig_cfg = SilentSignalsConfig::from_json_str(include_str!(
            "../../../read-data/silent-signals.json"
        ))
        .unwrap();
        assert_eq!(sig_cfg.row_kind, "pause_resume");
        assert!(sig_cfg.signals.contains_key("head_nod"));
        assert!(sig_cfg.signals.contains_key("lip_motion"));
        assert!(sig_cfg.signals.contains_key("mouthed_word"));
    }

    #[test]
    fn kill_switch_double_esc_window_and_fail_closed_guards() {
        let ks = KillSwitch::with_window_s(1.0).unwrap();
        assert!(!ks.stopped());
        assert!(!ks.on_escape(10.0).unwrap());
        assert!(!ks.on_escape(11.5).unwrap());
        assert!(ks.on_escape(12.2).unwrap());
        assert!(ks.stopped());
        assert_eq!(ks.reason().as_deref(), Some("Esc pressed twice"));

        ks.trigger("second reason");
        assert_eq!(ks.reason().as_deref(), Some("Esc pressed twice"));

        let err = ks.on_escape(f64::NAN).unwrap_err();
        assert_eq!(err.code_string(), "STOP_AI_INVALID_INPUT");

        let ks2 = KillSwitch::with_window_s(1.0).unwrap();
        assert!(!ks2.on_escape(10.0).unwrap());
        assert!(!ks2.on_escape(9.5).unwrap());
        assert!(!ks2.stopped());
        assert!(ks2.on_escape(10.0).unwrap());
        assert!(ks2.stopped());
    }

    #[test]
    fn kill_switch_open_data_triple_press_custom_key() {
        let cfg = KillSwitchConfig::from_json_str(
            r#"{"window_s": 0.8, "presses_to_stop": 3, "key": "f12"}"#,
        )
        .unwrap();
        let ks = KillSwitch::new(cfg).unwrap();
        assert!(!ks.on_key_press("escape", 1.0).unwrap());
        assert!(!ks.on_key_press("f12", 1.0).unwrap());
        assert!(!ks.on_key_press("f12", 1.3).unwrap());
        assert!(ks.on_key_press("f12", 1.6).unwrap());
        assert!(ks.stopped());
    }

    #[test]
    fn all_seven_modalities_callbacks_and_non_control_mouthed_word_on_lip_path() {
        let dir = temp_dir("all7");
        let mut hub = SilentSignalHub::new(
            Some(dir.clone()),
            SilentSignalsConfig::default(),
            SilentSpeechSettingsRef::default(),
        )
        .unwrap();

        let row_hits = Arc::new(Mutex::new(Vec::<String>::new()));
        let mouthed_hits = Arc::new(Mutex::new(Vec::<String>::new()));
        let rh = Arc::clone(&row_hits);
        let mh = Arc::clone(&mouthed_hits);
        hub.set_on_row(Some(Box::new(move |r| {
            rh.lock().unwrap().push(r.signal_kind.clone());
        })));
        hub.set_on_live_mouthed(Some(Box::new(move |m| {
            mh.lock().unwrap().push(m.word.clone());
        })));

        // 1. head_nod (with out-of-order stale sample pruned cleanly!)
        assert!(hub.on_head_pitch(0.0, 50.0, "actor:brian", None).unwrap().is_none());
        assert!(hub.on_head_pitch(0.0, 1000.0, "actor:brian", None).unwrap().is_none());
        assert!(hub.on_head_pitch(-15.0, 1200.0, "actor:brian", None).unwrap().is_none());
        let r1 = hub
            .on_head_pitch(-2.0, 1400.0, "actor:brian", None)
            .unwrap()
            .expect("head nod should fire");
        assert_eq!(r1.signal_kind, "head_nod");

        // 2. stem_press
        let r2 = hub.on_stem_press(1500.0, "actor:brian", None, None).unwrap();
        assert_eq!(r2.state, "resumed");

        // 3. watch_double_tap
        let r3 = hub.on_watch_double_tap(1600.0, "actor:brian", None, None).unwrap();
        assert_eq!(r3.state, "paused");

        // 4. camera_palm
        assert!(hub.on_camera_hand_pose("palm", 0.9, 2000.0, "actor:brian", None).unwrap().is_none());
        let r4 = hub.on_camera_hand_pose("palm", 0.9, 2200.0, "actor:brian", None).unwrap().unwrap();
        assert_eq!(r4.state, "resumed");

        // 5. camera_fist
        assert!(hub.on_camera_hand_pose("fist", 0.85, 3000.0, "actor:brian", None).unwrap().is_none());
        let r5 = hub.on_camera_hand_pose("fist", 0.85, 3250.0, "actor:brian", None).unwrap().unwrap();
        assert_eq!(r5.state, "paused");

        // 6. mouthed_word (resume)
        let m_ok = hub.on_mouthed_word("resume", 0.92, 3500.0, "actor:brian", None, true).unwrap();
        assert!(m_ok.accepted);
        assert_eq!(m_ok.row.as_ref().unwrap().state, "resumed");

        // 7a. lip_motion with NON-CONTROL mouthed word ("bookmark") -> fires on_live_mouthed without dropping!
        hub.on_lip_frame(0.10, 4000.0, Some("bookmark"), 0.95, "actor:brian", None).unwrap();
        hub.on_lip_frame(0.20, 4050.0, Some("bookmark"), 0.95, "actor:brian", None).unwrap();
        hub.on_lip_frame(0.22, 4100.0, Some("bookmark"), 0.95, "actor:brian", None).unwrap();
        let lip_non_ctrl = hub
            .on_lip_frame(0.24, 4150.0, Some("bookmark"), 0.95, "actor:brian", None)
            .unwrap();
        assert!(lip_non_ctrl.lip_active);
        assert!(lip_non_ctrl.row.is_none());
        assert_eq!(lip_non_ctrl.mouthed_outcome.as_ref().unwrap().word, "bookmark");
        assert!(mouthed_hits.lock().unwrap().contains(&"bookmark".to_string()));

        // 7b. lip_motion pure cue
        hub.on_lip_frame(0.20, 5000.0, None, 0.9, "actor:brian", None).unwrap();
        hub.on_lip_frame(0.22, 5050.0, None, 0.9, "actor:brian", None).unwrap();
        let lip_cue = hub.on_lip_frame(0.24, 5100.0, None, 0.9, "actor:brian", None).unwrap();
        assert_eq!(lip_cue.row.as_ref().unwrap().signal_kind, "lip_motion");

        assert_eq!(row_hits.lock().unwrap().len(), 7);
        let persisted = read_pause_resume_rows(&dir, DEFAULT_LOG_FILENAME).unwrap();
        assert_eq!(persisted.len(), 7);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn hostile_path_traversal_atomicity_and_ffi_lifecycle_controls() {
        // Traversal rejected in read AND write
        assert!(read_pause_resume_rows("/tmp", "../etc/passwd").is_err());
        assert!(read_pause_resume_rows("/tmp", "a/b.jsonl").is_err());

        // Pattern 2 atomicity: while Stopped, nod fails WITHOUT clearing buffered nod samples
        let mut hub = SilentSignalHub::new(
            None,
            SilentSignalsConfig::default(),
            SilentSpeechSettingsRef::default(),
        )
        .unwrap();
        hub.enter_stopped().unwrap();
        assert!(hub.on_head_pitch(0.0, 100.0, "a", None).unwrap().is_none());
        assert!(hub.on_head_pitch(-15.0, 200.0, "a", None).unwrap().is_none());
        let err = hub.on_head_pitch(-1.0, 300.0, "a", None).unwrap_err();
        assert_eq!(err.code_string(), "STOP_AI_INVALID_STATE_TRANSITION");
        assert_eq!(hub.nod_samples.len(), 3); // NOT cleared on failed emit!

        // HubEvent enter_stopped & authorized_reset + FFI wrappers
        let h = unsafe { stop_ai_hub_create(std::ptr::null()) };
        assert!(!h.is_null());
        unsafe {
            let p1 = stop_ai_hub_enter_stopped_json(h);
            let s1: Value = serde_json::from_str(CStr::from_ptr(p1).to_str().unwrap()).unwrap();
            stop_ai_free_string(p1);
            assert_eq!(s1["lifecycle"], "stopped");

            let actor = CString::new(r#"{"actor_id":"actor:brian"}"#).unwrap();
            let p2 = stop_ai_hub_authorized_reset_json(h, actor.as_ptr());
            let s2: Value = serde_json::from_str(CStr::from_ptr(p2).to_str().unwrap()).unwrap();
            stop_ai_free_string(p2);
            assert_eq!(s2["lifecycle"], "active");

            // Null ptr safety
            let p3 = stop_ai_kill_switch_eval_json(std::ptr::null());
            let s3: Value = serde_json::from_str(CStr::from_ptr(p3).to_str().unwrap()).unwrap();
            stop_ai_free_string(p3);
            assert_eq!(s3["ok"], false);

            stop_ai_hub_destroy(h);
        }
    }
}
