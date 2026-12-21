//! Pure-Rust engine for `tools/read-silently-mouthed-words-from-headphone-motion`:
//! - CoreMotion 6-axis IMU sample validation & mirroring (`rr`, `ua`, open channel DATA map)
//! - Native Swift `headphone-motion` subprocess bridge (`HeadphoneMotionBridge`)
//! - `ss-dataset` v1 session ingestion (`takes_of` + `exclude` clip filtering)
//! - Sub-millisecond prototype feature extraction & cosine-softmax classifier with virtual unknown
//!   competitor (`SilentSpeechPrototypeModel`, open N-word x K-sample training)
//! - Full zero-phase 2nd-order Butterworth high-pass (`filtfilt`), 50 Hz uniform grid interpolation,
//!   dependent multivariate Sakoe-Chiba DTW + distance-weighted k-NN classifier (`DtwKnnModel`),
//!   leave-one-take-out / leave-one-session-out cross-validation with `per_session` breakdown,
//!   and cached deterministic Mulberry32 label-permutation test
//! - Live per-word readback evaluator (`build_readback_table`)
//! - Mixed aloud-then-silent session lifecycle state machine & `0o600` JSONL persistence
//! - FFI Hardening: `std::panic::catch_unwind` on ALL `extern "C"` exports, strict OOB/OOM caps,
//!   and ZERO `.unwrap()` in production code.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::f64::consts::{PI, SQRT_2};
use std::ffi::{CStr, CString};
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

#[cfg(unix)]
use std::os::unix::fs::OpenOptionsExt;

pub const DEFAULT_MAX_SESSION_TURNS: usize = 4096;
pub const HARD_MAX_CLIP_SECONDS: f64 = 120.0;
pub const HARD_MAX_GRID_SAMPLES: usize = 120_000;

// ---------------------------------------------------------------------------
// Pattern 1: Structured Error Taxonomy
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SilentSpeechError {
    TrainingIncomplete {
        required_per_word: usize,
        missing_words: Vec<String>,
        counts: BTreeMap<String, usize>,
    },
    InvalidConfig {
        field: String,
        detail: String,
    },
    InvalidInput {
        field: String,
        detail: String,
    },
    InvalidStateTransition {
        from: String,
        to: String,
        reason: String,
    },
    ModelIncompatible {
        detail: String,
    },
    SubprocessError {
        detail: String,
    },
    IoError {
        path: String,
        detail: String,
    },
    SerializationError {
        detail: String,
    },
}

impl SilentSpeechError {
    pub fn code_string(&self) -> &'static str {
        match self {
            Self::TrainingIncomplete { .. } => "SILENT_SPEECH_TRAINING_INCOMPLETE",
            Self::InvalidConfig { .. } => "SILENT_SPEECH_INVALID_CONFIG",
            Self::InvalidInput { .. } => "SILENT_SPEECH_INVALID_INPUT",
            Self::InvalidStateTransition { .. } => "SILENT_SPEECH_INVALID_STATE_TRANSITION",
            Self::ModelIncompatible { .. } => "SILENT_SPEECH_MODEL_INCOMPATIBLE",
            Self::SubprocessError { .. } => "SILENT_SPEECH_SUBPROCESS_ERROR",
            Self::IoError { .. } => "SILENT_SPEECH_IO_ERROR",
            Self::SerializationError { .. } => "SILENT_SPEECH_SERIALIZATION_ERROR",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(
            self,
            Self::IoError { .. } | Self::TrainingIncomplete { .. } | Self::SubprocessError { .. }
        )
    }

    pub fn is_fatal(&self) -> bool {
        matches!(self, Self::InvalidConfig { .. } | Self::ModelIncompatible { .. })
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::TrainingIncomplete { .. } => {
                "Record at least samples_per_word_required valid takes for every word declared in training-session.json."
            }
            Self::InvalidConfig { .. } => {
                "Fix read-data/training-session.json or read-data/settings.json so all channels, bins, and caps are valid."
            }
            Self::InvalidInput { .. } => {
                "Ensure every motion sample has finite t, rr[3], and ua[3] within max_clip_seconds."
            }
            Self::InvalidStateTransition { .. } => {
                "Follow SilentSpeechSessionState lifecycle transitions."
            }
            Self::ModelIncompatible { .. } => {
                "Retrain the silent-speech model with matching channel count, norm stats, bins/L, and schema version."
            }
            Self::SubprocessError { .. } => {
                "Ensure compiled native headphone-motion helper exists and AirPods Motion permission is granted."
            }
            Self::IoError { .. } => {
                "Verify store_dir exists and is readable/writable by the current user."
            }
            Self::SerializationError { .. } => {
                "Provide valid UTF-8 JSON matching the silent-speech schema."
            }
        }
    }
}

impl fmt::Display for SilentSpeechError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::TrainingIncomplete {
                required_per_word,
                missing_words,
                counts,
            } => write!(
                f,
                "[{}] Training requires {} samples for each word; missing {:?}; counts {:?}",
                self.code_string(),
                required_per_word,
                missing_words,
                counts
            ),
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
            Self::ModelIncompatible { detail } => {
                write!(f, "[{}] model incompatible: {}", self.code_string(), detail)
            }
            Self::SubprocessError { detail } => {
                write!(f, "[{}] subprocess error: {}", self.code_string(), detail)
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

impl std::error::Error for SilentSpeechError {}

// ---------------------------------------------------------------------------
// Pattern 2: Explicit Lifecycle State Machine
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SilentSpeechSessionState {
    Idle,
    CollectingTraining,
    Trained,
    LiveAloud,
    LiveSilent,
    Closed,
}

impl SilentSpeechSessionState {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Idle => "idle",
            Self::CollectingTraining => "collecting_training",
            Self::Trained => "trained",
            Self::LiveAloud => "live_aloud",
            Self::LiveSilent => "live_silent",
            Self::Closed => "closed",
        }
    }

    pub fn allowed_operations(&self) -> &'static [&'static str] {
        match self {
            Self::Idle => &["start_training", "load_model", "close"],
            Self::CollectingTraining => &["add_take", "finish_training", "close"],
            Self::Trained => &["enter_aloud", "enter_silent", "evaluate", "close"],
            Self::LiveAloud => &["record_aloud_turn", "enter_silent", "close"],
            Self::LiveSilent => &["record_silent_turn", "classify_take", "enter_aloud", "close"],
            Self::Closed => &["read_summary"],
        }
    }

    pub fn transition(self, next: Self) -> Result<Self, SilentSpeechError> {
        let valid = matches!(
            (self, next),
            (Self::Idle, Self::CollectingTraining)
                | (Self::Idle, Self::Trained)
                | (Self::Idle, Self::Closed)
                | (Self::CollectingTraining, Self::CollectingTraining)
                | (Self::CollectingTraining, Self::Trained)
                | (Self::CollectingTraining, Self::Closed)
                | (Self::Trained, Self::LiveAloud)
                | (Self::Trained, Self::LiveSilent)
                | (Self::Trained, Self::CollectingTraining)
                | (Self::Trained, Self::Closed)
                | (Self::LiveAloud, Self::LiveAloud)
                | (Self::LiveAloud, Self::LiveSilent)
                | (Self::LiveAloud, Self::Closed)
                | (Self::LiveSilent, Self::LiveSilent)
                | (Self::LiveSilent, Self::LiveAloud)
                | (Self::LiveSilent, Self::Closed)
                | (Self::Closed, Self::Closed)
        );
        if valid {
            Ok(next)
        } else {
            Err(SilentSpeechError::InvalidStateTransition {
                from: self.as_str().into(),
                to: next.as_str().into(),
                reason: "transition not permitted by SilentSpeechSessionState".into(),
            })
        }
    }
}

// ---------------------------------------------------------------------------
// Pattern 5 & Pattern 81: Open-DATA Validated Configuration
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WordSpec {
    pub label: String,
    #[serde(default)]
    pub spoken_text: Option<String>,
}

impl WordSpec {
    pub fn resolved_spoken_text(&self) -> String {
        self.spoken_text
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&self.label)
            .to_string()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StorageConfig {
    #[serde(default = "default_model_filename")]
    pub model_filename: String,
    #[serde(default = "default_readback_filename")]
    pub readback_filename: String,
    #[serde(default = "default_session_log_filename")]
    pub session_log_filename: String,
}

fn default_model_filename() -> String {
    "silent-speech-model.json".into()
}
fn default_readback_filename() -> String {
    "silent-speech-readback.json".into()
}
fn default_session_log_filename() -> String {
    "mixed-sessions.jsonl".into()
}

impl Default for StorageConfig {
    fn default() -> Self {
        Self {
            model_filename: default_model_filename(),
            readback_filename: default_readback_filename(),
            session_log_filename: default_session_log_filename(),
        }
    }
}

fn validate_safe_rel_filename(name: &str, field: &str) -> Result<(), SilentSpeechError> {
    let t = name.trim();
    if t.is_empty() || t.contains("..") || t.contains('/') || t.contains('\\') || t.contains('\0') {
        return Err(SilentSpeechError::InvalidConfig {
            field: field.into(),
            detail: format!("unsafe filename {name:?}"),
        });
    }
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrainingPolicyConfig {
    #[serde(default = "default_schema_v1")]
    pub schema_version: u32,
    #[serde(default = "default_words")]
    pub words: Vec<WordSpec>,
    #[serde(default = "default_samples_per_word")]
    pub samples_per_word_required: usize,
    #[serde(default = "default_channel_list")]
    pub channels: Vec<String>,
    #[serde(default = "default_feature_bins")]
    pub feature_bins: usize,
    #[serde(default = "default_confidence_threshold")]
    pub confidence_threshold: f64,
    #[serde(default = "default_speed_budget_ms")]
    pub speed_budget_ms: f64,
    #[serde(default = "default_mixed_session_modes")]
    pub mixed_session_modes: Vec<String>,
    #[serde(default)]
    pub storage: StorageConfig,
}

fn default_schema_v1() -> u32 {
    1
}
fn default_words() -> Vec<WordSpec> {
    ["pause", "resume", "next", "stop"]
        .iter()
        .map(|w| WordSpec {
            label: (*w).to_string(),
            spoken_text: Some((*w).to_string()),
        })
        .collect()
}
fn default_samples_per_word() -> usize {
    10
}
fn default_channel_list() -> Vec<String> {
    ["rr.x", "rr.y", "rr.z", "ua.x", "ua.y", "ua.z"]
        .iter()
        .map(|s| (*s).to_string())
        .collect()
}
fn default_feature_bins() -> usize {
    16
}
fn default_confidence_threshold() -> f64 {
    0.75
}
fn default_speed_budget_ms() -> f64 {
    1.0
}
fn default_mixed_session_modes() -> Vec<String> {
    vec!["aloud".into(), "silent".into()]
}

impl Default for TrainingPolicyConfig {
    fn default() -> Self {
        Self {
            schema_version: default_schema_v1(),
            words: default_words(),
            samples_per_word_required: default_samples_per_word(),
            channels: default_channel_list(),
            feature_bins: default_feature_bins(),
            confidence_threshold: default_confidence_threshold(),
            speed_budget_ms: default_speed_budget_ms(),
            mixed_session_modes: default_mixed_session_modes(),
            storage: StorageConfig::default(),
        }
    }
}

impl TrainingPolicyConfig {
    pub fn from_path(path: impl AsRef<Path>) -> Result<Self, SilentSpeechError> {
        let p = path.as_ref();
        let raw = fs::read_to_string(p).map_err(|e| SilentSpeechError::IoError {
            path: p.display().to_string(),
            detail: e.to_string(),
        })?;
        Self::from_json_str(&raw)
    }

    pub fn from_json_str(raw: &str) -> Result<Self, SilentSpeechError> {
        let cfg: Self =
            serde_json::from_str(raw).map_err(|e| SilentSpeechError::SerializationError {
                detail: e.to_string(),
            })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<(), SilentSpeechError> {
        if self.words.is_empty() {
            return Err(SilentSpeechError::InvalidConfig {
                field: "words".into(),
                detail: "at least one word must be declared".into(),
            });
        }
        if self.samples_per_word_required == 0 || self.samples_per_word_required > 10_000 {
            return Err(SilentSpeechError::InvalidConfig {
                field: "samples_per_word_required".into(),
                detail: format!("must be in 1..=10000, got {}", self.samples_per_word_required),
            });
        }
        if self.channels.is_empty() {
            return Err(SilentSpeechError::InvalidConfig {
                field: "channels".into(),
                detail: "channels list must not be empty".into(),
            });
        }
        if self.feature_bins < 2 || self.feature_bins > 2048 {
            return Err(SilentSpeechError::InvalidConfig {
                field: "feature_bins".into(),
                detail: format!("must be in 2..=2048, got {}", self.feature_bins),
            });
        }
        if !self.confidence_threshold.is_finite() || !(0.0..=1.0).contains(&self.confidence_threshold)
        {
            return Err(SilentSpeechError::InvalidConfig {
                field: "confidence_threshold".into(),
                detail: format!("must be finite in [0, 1], got {}", self.confidence_threshold),
            });
        }
        if !self.speed_budget_ms.is_finite() || self.speed_budget_ms <= 0.0 {
            return Err(SilentSpeechError::InvalidConfig {
                field: "speed_budget_ms".into(),
                detail: format!("must be finite > 0, got {}", self.speed_budget_ms),
            });
        }
        if self.mixed_session_modes.is_empty() {
            return Err(SilentSpeechError::InvalidConfig {
                field: "mixed_session_modes".into(),
                detail: "must declare at least one mode".into(),
            });
        }
        validate_safe_rel_filename(&self.storage.model_filename, "storage.model_filename")?;
        validate_safe_rel_filename(&self.storage.readback_filename, "storage.readback_filename")?;
        validate_safe_rel_filename(
            &self.storage.session_log_filename,
            "storage.session_log_filename",
        )?;
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChannelMeta {
    pub field: String,
    pub index: usize,
    #[serde(default)]
    pub mirrors: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DtwOptions {
    #[serde(default = "default_channel_list")]
    pub channels: Vec<String>,
    #[serde(rename = "L", default = "default_dtw_l")]
    pub l: usize,
    #[serde(rename = "hpHz", default = "default_hp_hz")]
    pub hp_hz: f64,
    #[serde(default = "default_band")]
    pub band: f64,
    #[serde(default = "default_k")]
    pub k: usize,
    #[serde(default = "default_norm_mode")]
    pub norm: String,
    #[serde(default = "default_dtw_threshold")]
    pub threshold: f64,
    #[serde(rename = "budNorm", default = "default_bud_norm")]
    pub bud_norm: String,
}

fn default_dtw_l() -> usize {
    96
}
fn default_hp_hz() -> f64 {
    1.0
}
fn default_band() -> f64 {
    0.05
}
fn default_k() -> usize {
    3
}
fn default_norm_mode() -> String {
    "clip".into()
}
fn default_dtw_threshold() -> f64 {
    0.85
}
fn default_bud_norm() -> String {
    "mirror".into()
}

impl Default for DtwOptions {
    fn default() -> Self {
        Self {
            channels: default_channel_list(),
            l: default_dtw_l(),
            hp_hz: default_hp_hz(),
            band: default_band(),
            k: default_k(),
            norm: default_norm_mode(),
            threshold: default_dtw_threshold(),
            bud_norm: default_bud_norm(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PermutationsConfig {
    #[serde(default = "default_perm_default")]
    pub default: usize,
    #[serde(default = "default_perm_max")]
    pub max: usize,
    #[serde(default = "default_perm_seed")]
    pub seed: u32,
}

fn default_perm_default() -> usize {
    100
}
fn default_perm_max() -> usize {
    1000
}
fn default_perm_seed() -> u32 {
    1
}

impl Default for PermutationsConfig {
    fn default() -> Self {
        Self {
            default: default_perm_default(),
            max: default_perm_max(),
            seed: default_perm_seed(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MotionSettingsConfig {
    #[serde(default = "default_grid_hz")]
    pub grid_hz: f64,
    #[serde(default = "default_grid_eps")]
    pub grid_eps: f64,
    #[serde(default = "default_max_clip_seconds")]
    pub max_clip_seconds: f64,
    #[serde(default = "default_std_floor")]
    pub std_floor: f64,
    #[serde(default = "default_channels_meta")]
    pub channels: HashMap<String, ChannelMeta>,
    #[serde(default)]
    pub defaults: DtwOptions,
    #[serde(default = "default_nothing_label")]
    pub nothing_label: String,
    #[serde(default = "default_separation_tau")]
    pub separation_tau: f64,
    #[serde(default = "default_unknown_at")]
    pub unknown_at: f64,
    #[serde(default = "default_stillness_at")]
    pub stillness_at: f64,
    #[serde(default = "default_vote_eps")]
    pub vote_eps: f64,
    #[serde(default)]
    pub permutations: PermutationsConfig,
    #[serde(default = "default_coverage_bars")]
    pub coverage_bars: Vec<f64>,
}

fn default_grid_hz() -> f64 {
    50.0
}
fn default_grid_eps() -> f64 {
    1e-6
}
fn default_max_clip_seconds() -> f64 {
    60.0
}
fn default_std_floor() -> f64 {
    1e-8
}
fn default_nothing_label() -> String {
    "none".into()
}
fn default_separation_tau() -> f64 {
    0.1
}
fn default_unknown_at() -> f64 {
    1.7
}
fn default_stillness_at() -> f64 {
    1.25
}
fn default_vote_eps() -> f64 {
    1e-9
}
fn default_coverage_bars() -> Vec<f64> {
    vec![0.5, 0.6, 0.7, 0.75, 0.8, 0.85, 0.9]
}

fn default_channels_meta() -> HashMap<String, ChannelMeta> {
    let mut m = HashMap::new();
    m.insert("rr.x".into(), ChannelMeta { field: "rr".into(), index: 0, mirrors: false });
    m.insert("rr.y".into(), ChannelMeta { field: "rr".into(), index: 1, mirrors: true });
    m.insert("rr.z".into(), ChannelMeta { field: "rr".into(), index: 2, mirrors: true });
    m.insert("ua.x".into(), ChannelMeta { field: "ua".into(), index: 0, mirrors: true });
    m.insert("ua.y".into(), ChannelMeta { field: "ua".into(), index: 1, mirrors: false });
    m.insert("ua.z".into(), ChannelMeta { field: "ua".into(), index: 2, mirrors: false });
    m
}

impl Default for MotionSettingsConfig {
    fn default() -> Self {
        Self {
            grid_hz: default_grid_hz(),
            grid_eps: default_grid_eps(),
            max_clip_seconds: default_max_clip_seconds(),
            std_floor: default_std_floor(),
            channels: default_channels_meta(),
            defaults: DtwOptions::default(),
            nothing_label: default_nothing_label(),
            separation_tau: default_separation_tau(),
            unknown_at: default_unknown_at(),
            stillness_at: default_stillness_at(),
            vote_eps: default_vote_eps(),
            permutations: PermutationsConfig::default(),
            coverage_bars: default_coverage_bars(),
        }
    }
}

impl MotionSettingsConfig {
    pub fn from_path(path: impl AsRef<Path>) -> Result<Self, SilentSpeechError> {
        let p = path.as_ref();
        let raw = fs::read_to_string(p).map_err(|e| SilentSpeechError::IoError {
            path: p.display().to_string(),
            detail: e.to_string(),
        })?;
        Self::from_json_str(&raw)
    }

    pub fn from_json_str(raw: &str) -> Result<Self, SilentSpeechError> {
        let cfg: Self =
            serde_json::from_str(raw).map_err(|e| SilentSpeechError::SerializationError {
                detail: e.to_string(),
            })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<(), SilentSpeechError> {
        if !self.grid_hz.is_finite() || self.grid_hz <= 0.0 || self.grid_hz > 1000.0 {
            return Err(SilentSpeechError::InvalidConfig {
                field: "grid_hz".into(),
                detail: format!("must be in (0, 1000], got {}", self.grid_hz),
            });
        }
        if !self.max_clip_seconds.is_finite()
            || self.max_clip_seconds <= 0.0
            || self.max_clip_seconds > HARD_MAX_CLIP_SECONDS
        {
            return Err(SilentSpeechError::InvalidConfig {
                field: "max_clip_seconds".into(),
                detail: format!(
                    "must be finite in (0, {HARD_MAX_CLIP_SECONDS}], got {}",
                    self.max_clip_seconds
                ),
            });
        }
        if !self.std_floor.is_finite() || self.std_floor <= 0.0 {
            return Err(SilentSpeechError::InvalidConfig {
                field: "std_floor".into(),
                detail: format!("must be finite > 0, got {}", self.std_floor),
            });
        }
        self.validate_options(&self.defaults)?;
        Ok(())
    }

    pub fn validate_options(&self, o: &DtwOptions) -> Result<(), SilentSpeechError> {
        if o.channels.is_empty() {
            return Err(SilentSpeechError::InvalidConfig {
                field: "options.channels".into(),
                detail: "must not be empty".into(),
            });
        }
        for c in &o.channels {
            if !self.channels.contains_key(c) {
                return Err(SilentSpeechError::InvalidConfig {
                    field: "options.channels".into(),
                    detail: format!("unknown channel '{c}'"),
                });
            }
        }
        if o.l < 2 || o.l > 4096 {
            return Err(SilentSpeechError::InvalidConfig {
                field: "options.L".into(),
                detail: format!("must be in 2..=4096, got {}", o.l),
            });
        }
        if o.k < 1 {
            return Err(SilentSpeechError::InvalidConfig {
                field: "options.k".into(),
                detail: "must be >= 1".into(),
            });
        }
        if !o.band.is_finite() || o.band < 0.0 {
            return Err(SilentSpeechError::InvalidConfig {
                field: "options.band".into(),
                detail: format!("must be finite >= 0, got {}", o.band),
            });
        }
        if !o.hp_hz.is_finite() || o.hp_hz < 0.0 || o.hp_hz >= self.grid_hz / 2.0 {
            return Err(SilentSpeechError::InvalidConfig {
                field: "options.hpHz".into(),
                detail: format!("must be in [0, {}), got {}", self.grid_hz / 2.0, o.hp_hz),
            });
        }
        if o.norm != "clip" && o.norm != "global" {
            return Err(SilentSpeechError::InvalidConfig {
                field: "options.norm".into(),
                detail: format!("must be 'clip' or 'global', got {:?}", o.norm),
            });
        }
        if !o.threshold.is_finite() || !(0.0..=1.0).contains(&o.threshold) {
            return Err(SilentSpeechError::InvalidConfig {
                field: "options.threshold".into(),
                detail: format!("must be in [0, 1], got {}", o.threshold),
            });
        }
        if o.bud_norm != "mirror" && o.bud_norm != "none" {
            return Err(SilentSpeechError::InvalidConfig {
                field: "options.budNorm".into(),
                detail: format!("must be 'mirror' or 'none', got {:?}", o.bud_norm),
            });
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// CoreMotion IMU Sample, Take, Native Swift Bridge & ss-dataset v1 Ingestion
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImuSample {
    pub t: f64,
    pub rr: [f64; 3],
    pub ua: [f64; 3],
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

impl ImuSample {
    pub fn validate(&self) -> Result<(), SilentSpeechError> {
        if !self.t.is_finite() {
            return Err(SilentSpeechError::InvalidInput {
                field: "sample.t".into(),
                detail: "non-finite timestamp".into(),
            });
        }
        for (i, &v) in self.rr.iter().enumerate() {
            if !v.is_finite() {
                return Err(SilentSpeechError::InvalidInput {
                    field: format!("sample.rr[{i}]"),
                    detail: "non-finite rotation rate".into(),
                });
            }
        }
        for (i, &v) in self.ua.iter().enumerate() {
            if !v.is_finite() {
                return Err(SilentSpeechError::InvalidInput {
                    field: format!("sample.ua[{i}]"),
                    detail: "non-finite user acceleration".into(),
                });
            }
        }
        Ok(())
    }

    pub fn channel_value(&self, meta: &ChannelMeta) -> Result<f64, SilentSpeechError> {
        let val = match meta.field.as_str() {
            "rr" => *self.rr.get(meta.index).ok_or_else(|| SilentSpeechError::InvalidConfig {
                field: "channel.index".into(),
                detail: format!("rr index {} out of bounds", meta.index),
            })?,
            "ua" => *self.ua.get(meta.index).ok_or_else(|| SilentSpeechError::InvalidConfig {
                field: "channel.index".into(),
                detail: format!("ua index {} out of bounds", meta.index),
            })?,
            other => self
                .extra
                .get(other)
                .and_then(|v| v.as_array())
                .and_then(|arr| arr.get(meta.index))
                .and_then(|v| v.as_f64())
                .ok_or_else(|| SilentSpeechError::InvalidInput {
                    field: format!("sample.{other}[{}]", meta.index),
                    detail: "missing custom channel array value".into(),
                })?,
        };
        if !val.is_finite() {
            return Err(SilentSpeechError::InvalidInput {
                field: format!("sample.{}[{}]", meta.field, meta.index),
                detail: "non-finite channel value".into(),
            });
        }
        Ok(val)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HeadphoneMotionStatus {
    pub available: bool,
    pub authorization: String,
    pub connected: Option<bool>,
    pub loc: String,
    pub hz: f64,
    #[serde(default)]
    pub said: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HeadphoneMotionTakePayload {
    pub loc: String,
    pub hz: f64,
    pub samples: Vec<ImuSample>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HeadphoneMotionOutput {
    #[serde(default)]
    pub status: Option<HeadphoneMotionStatus>,
    #[serde(default)]
    pub take: Option<HeadphoneMotionTakePayload>,
    #[serde(default)]
    pub error: Option<String>,
}

/// Clean Rust subprocess bridge to the compiled native macOS Swift `headphone-motion` helper.
pub struct HeadphoneMotionBridge {
    binary_path: PathBuf,
}

impl HeadphoneMotionBridge {
    pub fn new(binary_path: impl Into<PathBuf>) -> Self {
        Self {
            binary_path: binary_path.into(),
        }
    }

    fn run_args(&self, args: &[String]) -> Result<HeadphoneMotionOutput, SilentSpeechError> {
        let out = Command::new(&self.binary_path)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output()
            .map_err(|e| SilentSpeechError::SubprocessError {
                detail: format!("failed to spawn '{}': {e}", self.binary_path.display()),
            })?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        let last_line = stdout
            .lines()
            .rev()
            .find(|l| !l.trim().is_empty())
            .ok_or_else(|| SilentSpeechError::SubprocessError {
                detail: format!(
                    "headphone-motion produced no JSON output (exit {:?}, stderr: {})",
                    out.status.code(),
                    String::from_utf8_lossy(&out.stderr).trim()
                ),
            })?;
        let parsed: HeadphoneMotionOutput =
            serde_json::from_str(last_line).map_err(|e| SilentSpeechError::SerializationError {
                detail: format!("invalid JSON from headphone-motion: {e}"),
            })?;
        if let Some(ref err_msg) = parsed.error {
            return Err(SilentSpeechError::SubprocessError {
                detail: err_msg.clone(),
            });
        }
        Ok(parsed)
    }

    pub fn check(&self, wait_seconds: f64) -> Result<HeadphoneMotionOutput, SilentSpeechError> {
        if !wait_seconds.is_finite() || wait_seconds <= 0.0 {
            return Err(SilentSpeechError::InvalidInput {
                field: "wait_seconds".into(),
                detail: "must be finite > 0".into(),
            });
        }
        self.run_args(&[
            "--check".into(),
            "--wait".into(),
            format!("{wait_seconds}"),
        ])
    }

    pub fn record_seconds(
        &self,
        seconds: f64,
        wait_seconds: f64,
    ) -> Result<HeadphoneMotionOutput, SilentSpeechError> {
        if !seconds.is_finite() || seconds <= 0.0 || seconds > HARD_MAX_CLIP_SECONDS {
            return Err(SilentSpeechError::InvalidInput {
                field: "seconds".into(),
                detail: format!("must be in (0, {HARD_MAX_CLIP_SECONDS}]"),
            });
        }
        if !wait_seconds.is_finite() || wait_seconds <= 0.0 {
            return Err(SilentSpeechError::InvalidInput {
                field: "wait_seconds".into(),
                detail: "must be finite > 0".into(),
            });
        }
        self.run_args(&[
            "--seconds".into(),
            format!("{seconds}"),
            "--wait".into(),
            format!("{wait_seconds}"),
        ])
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LabeledTake {
    pub label: String,
    #[serde(default = "default_loc_left")]
    pub loc: String,
    #[serde(default)]
    pub session: Option<String>,
    pub samples: Vec<ImuSample>,
}

fn default_loc_left() -> String {
    "left".into()
}

/// `ss-dataset` v1 session ingestion (`read-silently-mouthed-words.mjs::takesOf` parity).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SsDatasetClass {
    pub id: String,
    #[serde(default)]
    pub sentence: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SsDatasetDevice {
    #[serde(default)]
    pub loc: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SsDatasetClip {
    #[serde(default)]
    pub id: Option<String>,
    pub label: String,
    pub samples: Vec<ImuSample>,
    #[serde(default)]
    pub loc: Option<String>,
    #[serde(default)]
    pub session: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SsDatasetSession {
    pub format: String,
    pub v: u32,
    #[serde(default)]
    pub session: Option<String>,
    #[serde(default)]
    pub device: Option<SsDatasetDevice>,
    #[serde(default)]
    pub classes: Vec<SsDatasetClass>,
    pub clips: Vec<SsDatasetClip>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DatasetIngestInput {
    #[serde(default)]
    pub takes: Vec<LabeledTake>,
    #[serde(default)]
    pub sessions: Vec<SsDatasetSession>,
    #[serde(default)]
    pub words: BTreeMap<String, String>,
    #[serde(default)]
    pub exclude: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DatasetIngestOutput {
    pub takes: Vec<LabeledTake>,
    pub words: BTreeMap<String, String>,
}

pub fn takes_of(
    input: &DatasetIngestInput,
    nothing_label: &str,
) -> Result<DatasetIngestOutput, SilentSpeechError> {
    let mut takes = input.takes.clone();
    let mut words = input.words.clone();
    let skip: HashSet<&str> = input.exclude.iter().map(|s| s.as_str()).collect();

    for (i, sess) in input.sessions.iter().enumerate() {
        if sess.format != "ss-dataset" || sess.v != 1 {
            return Err(SilentSpeechError::InvalidInput {
                field: format!("sessions[{i}]"),
                detail: format!(
                    "expected format='ss-dataset' v=1, got {:?} v={}",
                    sess.format, sess.v
                ),
            });
        }
        for c in &sess.classes {
            if !c.id.is_empty() && c.id != nothing_label {
                if let Some(ref sentence) = c.sentence {
                    if !sentence.is_empty() {
                        words.entry(c.id.clone()).or_insert_with(|| sentence.clone());
                    }
                }
            }
        }
        let dev_loc = sess
            .device
            .as_ref()
            .and_then(|d| d.loc.clone())
            .unwrap_or_else(default_loc_left);
        for clip in &sess.clips {
            if let Some(ref cid) = clip.id {
                if skip.contains(cid.as_str()) {
                    continue;
                }
            }
            takes.push(LabeledTake {
                label: clip.label.clone(),
                loc: clip.loc.clone().unwrap_or_else(|| dev_loc.clone()),
                session: clip.session.clone().or_else(|| sess.session.clone()),
                samples: clip.samples.clone(),
            });
        }
    }
    Ok(DatasetIngestOutput { takes, words })
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn round_n(v: f64, decimals: i32) -> f64 {
    let f = 10_f64.powi(decimals);
    (v * f).round() / f
}

fn mean_std(x: &[f64]) -> (f64, f64) {
    if x.is_empty() {
        return (0.0, 0.0);
    }
    let mean = x.iter().sum::<f64>() / x.len() as f64;
    let var = x.iter().map(|v| (v - mean).powi(2)).sum::<f64>() / x.len() as f64;
    (mean, var.sqrt())
}

fn median_f64(values: &[f64]) -> Option<f64> {
    let mut s: Vec<f64> = values.iter().copied().filter(|v| v.is_finite()).collect();
    if s.is_empty() {
        return None;
    }
    s.sort_by(|a, b| a.total_cmp(b));
    let h = s.len() / 2;
    if s.len() % 2 == 1 {
        Some(s[h])
    } else {
        Some((s[h - 1] + s[h]) * 0.5)
    }
}

fn utc_iso8601_now() -> String {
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
// Fast Sub-ms Prototype Extractor & Classifier (parity with silent_speech_session.py)
// ---------------------------------------------------------------------------

pub fn extract_feature_vector(
    samples: &[ImuSample],
    channels: &[String],
    bins: usize,
    mirror_right: bool,
    settings: &MotionSettingsConfig,
) -> Result<Vec<f64>, SilentSpeechError> {
    if samples.is_empty() {
        return Err(SilentSpeechError::InvalidInput {
            field: "samples".into(),
            detail: "take has no motion samples".into(),
        });
    }
    if !(2..=2048).contains(&bins) {
        return Err(SilentSpeechError::InvalidConfig {
            field: "bins".into(),
            detail: format!("bins must be in 2..=2048, got {bins}"),
        });
    }
    for s in samples {
        s.validate()?;
    }

    let mut ordered: Vec<&ImuSample> = samples.iter().collect();
    ordered.sort_by(|a, b| a.t.total_cmp(&b.t));
    let m = ordered.len();

    let mut vec = Vec::with_capacity(channels.len().saturating_mul(bins));
    for ch_name in channels {
        let meta = settings
            .channels
            .get(ch_name)
            .ok_or_else(|| SilentSpeechError::InvalidConfig {
                field: "channels".into(),
                detail: format!("unknown channel '{ch_name}'"),
            })?;
        let sign = if mirror_right && meta.mirrors { -1.0 } else { 1.0 };
        let mut raw = Vec::with_capacity(m);
        for s in &ordered {
            raw.push(sign * s.channel_value(meta)?);
        }

        let mut resampled = Vec::with_capacity(bins);
        if m == 1 {
            resampled.resize(bins, raw[0]);
        } else {
            let step = (m - 1) as f64 / (bins - 1) as f64;
            for j in 0..bins {
                let pos = j as f64 * step;
                let lo = (pos.floor() as usize).min(m - 1);
                let hi = (lo + 1).min(m - 1);
                let frac = pos - lo as f64;
                resampled.push(raw[lo] + frac * (raw[hi] - raw[lo]));
            }
        }
        let mean = resampled.iter().sum::<f64>() / bins as f64;
        for v in resampled {
            vec.push(v - mean);
        }
    }

    let norm = vec.iter().map(|v| v * v).sum::<f64>().sqrt();
    if norm <= 1e-12 {
        return Ok(vec![0.0; vec.len()]);
    }
    let inv = 1.0 / norm;
    for v in &mut vec {
        *v *= inv;
    }
    Ok(vec)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CandidateScore {
    pub label: String,
    pub similarity: f64,
    pub confidence: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReadbackDecision {
    pub label: String,
    pub words: String,
    pub confidence: f64,
    pub accepted: bool,
    pub elapsed_ms: f64,
    pub top: Vec<CandidateScore>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SilentSpeechPrototypeModel {
    #[serde(default = "default_proto_kind")]
    pub kind: String,
    #[serde(default = "default_schema_v1")]
    pub v: u32,
    pub channels: Vec<String>,
    pub bins: usize,
    pub threshold: f64,
    pub sample_counts: BTreeMap<String, usize>,
    #[serde(rename = "words")]
    pub words_map: BTreeMap<String, String>,
    pub prototypes: BTreeMap<String, Vec<f64>>,
    #[serde(default = "default_nothing_label")]
    pub nothing_label: String,
}

fn default_proto_kind() -> String {
    "silent-speech-prototype".into()
}

impl SilentSpeechPrototypeModel {
    pub fn validate(&self) -> Result<(), SilentSpeechError> {
        if self.kind != "silent-speech-prototype" || self.v != 1 {
            return Err(SilentSpeechError::ModelIncompatible {
                detail: format!(
                    "expected kind='silent-speech-prototype' v=1, got {} v={}",
                    self.kind, self.v
                ),
            });
        }
        let expected_dim = self
            .channels
            .len()
            .checked_mul(self.bins)
            .filter(|&d| d > 0)
            .ok_or_else(|| SilentSpeechError::ModelIncompatible {
                detail: "channels * bins must be > 0 and non-overflowing".into(),
            })?;
        for (lbl, proto) in &self.prototypes {
            if proto.len() != expected_dim || proto.iter().any(|x| !x.is_finite()) {
                return Err(SilentSpeechError::ModelIncompatible {
                    detail: format!(
                        "prototype '{}' has len {} (expected {}) or non-finite values",
                        lbl,
                        proto.len(),
                        expected_dim
                    ),
                });
            }
        }
        if !self.threshold.is_finite() || !(0.0..=1.0).contains(&self.threshold) {
            return Err(SilentSpeechError::ModelIncompatible {
                detail: format!("invalid threshold {}", self.threshold),
            });
        }
        Ok(())
    }

    pub fn classify_vector(&self, vec: &[f64]) -> Result<ReadbackDecision, SilentSpeechError> {
        let t0 = Instant::now();
        let expected_dim = self.channels.len().saturating_mul(self.bins);
        if vec.len() != expected_dim || vec.iter().any(|x| !x.is_finite()) {
            return Err(SilentSpeechError::InvalidInput {
                field: "vec".into(),
                detail: format!(
                    "expected finite feature vector of length {expected_dim}, got {}",
                    vec.len()
                ),
            });
        }
        if self.prototypes.is_empty() {
            return Ok(ReadbackDecision {
                label: self.nothing_label.clone(),
                words: String::new(),
                confidence: 0.0,
                accepted: false,
                elapsed_ms: round_n(t0.elapsed().as_secs_f64() * 1000.0, 6),
                top: Vec::new(),
            });
        }

        let mut sims: Vec<(&String, f64)> = self
            .prototypes
            .iter()
            .map(|(lbl, proto)| {
                let dot: f64 = vec.iter().zip(proto.iter()).map(|(a, b)| a * b).sum();
                (lbl, dot)
            })
            .collect();
        sims.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(b.0)));

        let tau = 0.15_f64;
        let max_sim = sims[0].1;
        let exps: Vec<f64> = sims.iter().map(|(_, s)| ((s - max_sim) / tau).exp()).collect();
        let unknown_exp = ((0.35 - max_sim) / tau).exp();
        let denom = exps.iter().sum::<f64>() + unknown_exp;
        let probs: Vec<f64> = exps.iter().map(|e| e / denom).collect();

        let best_label = sims[0].0.clone();
        let confidence = if max_sim > 0.35 { probs[0] } else { 0.0 };
        let accepted = best_label != self.nothing_label && confidence >= self.threshold;
        let elapsed_ms = round_n(t0.elapsed().as_secs_f64() * 1000.0, 6);

        let top = sims
            .iter()
            .zip(probs.iter())
            .take(3)
            .map(|((lbl, sim), prob)| CandidateScore {
                label: (*lbl).clone(),
                similarity: round_n(*sim, 4),
                confidence: round_n(*prob, 4),
            })
            .collect();

        Ok(ReadbackDecision {
            label: if accepted {
                best_label.clone()
            } else {
                self.nothing_label.clone()
            },
            words: if accepted {
                self.words_map
                    .get(&best_label)
                    .cloned()
                    .unwrap_or(best_label)
            } else {
                String::new()
            },
            confidence: round_n(confidence, 6),
            accepted,
            elapsed_ms,
            top,
        })
    }

    pub fn read_take(
        &self,
        samples: &[ImuSample],
        loc: &str,
        settings: &MotionSettingsConfig,
    ) -> Result<ReadbackDecision, SilentSpeechError> {
        let vec = extract_feature_vector(
            samples,
            &self.channels,
            self.bins,
            loc.eq_ignore_ascii_case("right"),
            settings,
        )?;
        self.classify_vector(&vec)
    }

    pub fn to_json_value(&self) -> Value {
        let rounded_protos: BTreeMap<String, Vec<f64>> = self
            .prototypes
            .iter()
            .map(|(k, v)| (k.clone(), v.iter().map(|x| round_n(*x, 6)).collect()))
            .collect();
        json!({
            "kind": self.kind,
            "v": self.v,
            "channels": self.channels,
            "bins": self.bins,
            "threshold": self.threshold,
            "sample_counts": self.sample_counts,
            "words": self.words_map,
            "prototypes": rounded_protos,
            "nothing_label": self.nothing_label,
        })
    }

    pub fn from_json_str(raw: &str) -> Result<Self, SilentSpeechError> {
        let m: Self =
            serde_json::from_str(raw).map_err(|e| SilentSpeechError::SerializationError {
                detail: e.to_string(),
            })?;
        m.validate()?;
        Ok(m)
    }
}

pub fn train_word_session(
    takes: &[LabeledTake],
    policy: &TrainingPolicyConfig,
    settings: &MotionSettingsConfig,
    enforce_minimums: bool,
) -> Result<SilentSpeechPrototypeModel, SilentSpeechError> {
    policy.validate()?;
    settings.validate()?;

    let mut expected_words = BTreeMap::new();
    for w in &policy.words {
        expected_words.insert(w.label.clone(), w.resolved_spoken_text());
    }

    let mut grouped: BTreeMap<String, Vec<Vec<f64>>> = BTreeMap::new();
    for take in takes {
        let vec = extract_feature_vector(
            &take.samples,
            &policy.channels,
            policy.feature_bins,
            take.loc.eq_ignore_ascii_case("right"),
            settings,
        )?;
        grouped.entry(take.label.clone()).or_default().push(vec);
    }

    if enforce_minimums {
        let mut missing = Vec::new();
        let mut counts = BTreeMap::new();
        for w in expected_words.keys() {
            let c = grouped.get(w).map(|v| v.len()).unwrap_or(0);
            counts.insert(w.clone(), c);
            if c < policy.samples_per_word_required {
                missing.push(w.clone());
            }
        }
        if !missing.is_empty() {
            return Err(SilentSpeechError::TrainingIncomplete {
                required_per_word: policy.samples_per_word_required,
                missing_words: missing,
                counts,
            });
        }
    }

    let mut prototypes = BTreeMap::new();
    let mut sample_counts = BTreeMap::new();
    for (lbl, vecs) in &grouped {
        let Some(first) = vecs.first() else {
            continue;
        };
        let dim = first.len();
        let mut mean = vec![0.0_f64; dim];
        for v in vecs {
            for (m, &x) in mean.iter_mut().zip(v.iter()) {
                *m += x;
            }
        }
        let n = vecs.len() as f64;
        for m in &mut mean {
            *m /= n;
        }
        let norm = mean.iter().map(|x| x * x).sum::<f64>().sqrt();
        let scale = if norm > 0.0 { 1.0 / norm } else { 1.0 };
        for m in &mut mean {
            *m *= scale;
        }
        prototypes.insert(lbl.clone(), mean);
        sample_counts.insert(lbl.clone(), vecs.len());
    }

    let mut words_map = expected_words;
    for lbl in grouped.keys() {
        words_map.entry(lbl.clone()).or_insert_with(|| lbl.clone());
    }

    let model = SilentSpeechPrototypeModel {
        kind: default_proto_kind(),
        v: 1,
        channels: policy.channels.clone(),
        bins: policy.feature_bins,
        threshold: policy.confidence_threshold,
        sample_counts,
        words_map,
        prototypes,
        nothing_label: settings.nothing_label.clone(),
    };
    model.validate()?;
    Ok(model)
}

// ---------------------------------------------------------------------------
// Per-Word Readback Evaluator
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReadbackWordRow {
    pub word: String,
    pub trained_samples: usize,
    pub tested: usize,
    pub correct: usize,
    pub accepted: usize,
    pub accuracy: f64,
    pub avg_confidence: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReadbackTable {
    pub words_trained: usize,
    pub total_trained_samples: usize,
    pub total_tested: usize,
    pub total_correct: usize,
    pub overall_accuracy: f64,
    pub table: Vec<ReadbackWordRow>,
}

pub fn build_readback_table(
    model: &SilentSpeechPrototypeModel,
    held_out_takes: &[LabeledTake],
    settings: &MotionSettingsConfig,
) -> Result<ReadbackTable, SilentSpeechError> {
    model.validate()?;
    struct Acc {
        trained_samples: usize,
        tested: usize,
        correct: usize,
        accepted: usize,
        conf_sum: f64,
    }
    let mut rows: BTreeMap<String, Acc> = BTreeMap::new();
    for (lbl, &cnt) in &model.sample_counts {
        rows.insert(
            lbl.clone(),
            Acc {
                trained_samples: cnt,
                tested: 0,
                correct: 0,
                accepted: 0,
                conf_sum: 0.0,
            },
        );
    }

    let mut total_correct = 0usize;
    for take in held_out_takes {
        let dec = model.read_take(&take.samples, &take.loc, settings)?;
        let entry = rows.entry(take.label.clone()).or_insert(Acc {
            trained_samples: 0,
            tested: 0,
            correct: 0,
            accepted: 0,
            conf_sum: 0.0,
        });
        entry.tested += 1;
        entry.conf_sum += dec.confidence;
        if dec.accepted {
            entry.accepted += 1;
        }
        if dec.accepted && dec.label == take.label {
            entry.correct += 1;
            total_correct += 1;
        }
    }

    let table: Vec<ReadbackWordRow> = rows
        .into_iter()
        .map(|(word, a)| ReadbackWordRow {
            word,
            trained_samples: a.trained_samples,
            tested: a.tested,
            correct: a.correct,
            accepted: a.accepted,
            accuracy: if a.tested > 0 {
                round_n(a.correct as f64 / a.tested as f64, 4)
            } else {
                0.0
            },
            avg_confidence: if a.tested > 0 {
                round_n(a.conf_sum / a.tested as f64, 4)
            } else {
                0.0
            },
        })
        .collect();

    Ok(ReadbackTable {
        words_trained: model.sample_counts.len(),
        total_trained_samples: model.sample_counts.values().sum(),
        total_tested: held_out_takes.len(),
        total_correct,
        overall_accuracy: if held_out_takes.is_empty() {
            0.0
        } else {
            round_n(total_correct as f64 / held_out_takes.len() as f64, 4)
        },
        table,
    })
}

// ---------------------------------------------------------------------------
// Zero-Phase Butterworth High-Pass + Sakoe-Chiba Multivariate DTW-kNN
// ---------------------------------------------------------------------------

pub fn to_grid(
    samples: &[ImuSample],
    channels: &[String],
    mirror: bool,
    settings: &MotionSettingsConfig,
) -> Result<Vec<Vec<f64>>, SilentSpeechError> {
    settings.validate()?;
    if samples.is_empty() {
        return Err(SilentSpeechError::InvalidInput {
            field: "samples".into(),
            detail: "a take has no samples".into(),
        });
    }
    for s in samples {
        s.validate()?;
    }
    let mut order: Vec<usize> = (0..samples.len()).collect();
    order.sort_by(|&i, &j| samples[i].t.total_cmp(&samples[j].t).then_with(|| i.cmp(&j)));

    let mut keep = vec![order[0]];
    for &idx in order.iter().skip(1) {
        if let Some(&last_idx) = keep.last() {
            if samples[idx].t > samples[last_idx].t {
                keep.push(idx);
            }
        }
    }
    let m = keep.len();
    let t: Vec<f64> = keep.iter().map(|&i| samples[i].t).collect();
    let span = t[m - 1] - t[0];
    if span > settings.max_clip_seconds {
        return Err(SilentSpeechError::InvalidInput {
            field: "samples".into(),
            detail: format!(
                "take spans {span:.1}s > max_clip_seconds {}",
                settings.max_clip_seconds
            ),
        });
    }
    let n_f = (span * settings.grid_hz + settings.grid_eps).floor();
    if !n_f.is_finite() || n_f < 0.0 || (n_f as usize) + 1 > HARD_MAX_GRID_SAMPLES {
        return Err(SilentSpeechError::InvalidInput {
            field: "samples".into(),
            detail: "grid length exceeds safety cap".into(),
        });
    }
    let n = (n_f as usize) + 1;
    let mut out = Vec::with_capacity(channels.len());
    for ch in channels {
        let meta = settings
            .channels
            .get(ch)
            .ok_or_else(|| SilentSpeechError::InvalidConfig {
                field: "channels".into(),
                detail: format!("unknown channel '{ch}'"),
            })?;
        let sign = if mirror && meta.mirrors { -1.0 } else { 1.0 };
        let mut v = Vec::with_capacity(m);
        for &i in &keep {
            v.push(sign * samples[i].channel_value(meta)?);
        }
        let mut g = vec![0.0_f64; n];
        let mut p = 0usize;
        for (k, slot) in g.iter_mut().enumerate() {
            let x = t[0] + (k as f64) / settings.grid_hz;
            while p + 1 < m && t[p + 1] <= x {
                p += 1;
            }
            if m == 1 || x >= t[m - 1] {
                *slot = v[m - 1];
            } else if x <= t[0] {
                *slot = v[0];
            } else {
                let p_lo = p.min(m - 2);
                *slot =
                    v[p_lo] + ((v[p_lo + 1] - v[p_lo]) / (t[p_lo + 1] - t[p_lo])) * (x - t[p_lo]);
            }
        }
        out.push(g);
    }
    Ok(out)
}

pub fn butter_highpass2(fc: f64, fs: f64) -> ([f64; 3], [f64; 3]) {
    let k = (PI * fc / fs).tan();
    let k2 = k * k;
    let norm = 1.0 / (1.0 + SQRT_2 * k + k2);
    let b = [norm, -2.0 * norm, norm];
    let a = [
        1.0,
        2.0 * (k2 - 1.0) * norm,
        (1.0 - SQRT_2 * k + k2) * norm,
    ];
    (b, a)
}

fn lfilter_zi(b: &[f64; 3], a: &[f64; 3]) -> [f64; 2] {
    let m00 = 1.0 + a[1];
    let m01 = -1.0;
    let m10 = a[2];
    let m11 = 1.0;
    let r0 = b[1] - a[1] * b[0];
    let r1 = b[2] - a[2] * b[0];
    let det = m00 * m11 - m01 * m10;
    [(r0 * m11 - m01 * r1) / det, (m00 * r1 - m10 * r0) / det]
}

fn lfilter(b: &[f64; 3], a: &[f64; 3], x: &[f64], mut z0: f64, mut z1: f64) -> Vec<f64> {
    let mut y = vec![0.0_f64; x.len()];
    for (i, &xi) in x.iter().enumerate() {
        let yi = b[0] * xi + z0;
        z0 = b[1] * xi + z1 - a[1] * yi;
        z1 = b[2] * xi - a[2] * yi;
        y[i] = yi;
    }
    y
}

pub fn filtfilt(b: &[f64; 3], a: &[f64; 3], x: &[f64], padlen: usize) -> Vec<f64> {
    let n = x.len();
    if n == 0 {
        return Vec::new();
    }
    let e = padlen.min(n.saturating_sub(1));
    let mut ext = vec![0.0_f64; n + 2 * e];
    for i in 0..e {
        ext[i] = 2.0 * x[0] - x[e - i];
    }
    ext[e..e + n].copy_from_slice(x);
    for i in 0..e {
        ext[e + n + i] = 2.0 * x[n - 1] - x[n - 2 - i];
    }
    let zi = lfilter_zi(b, a);
    let mut forward = lfilter(b, a, &ext, zi[0] * ext[0], zi[1] * ext[0]);
    forward.reverse();
    let mut backward = lfilter(b, a, &forward, zi[0] * forward[0], zi[1] * forward[0]);
    backward.reverse();
    backward[e..e + n].to_vec()
}

pub fn highpass(x: &[f64], hp_hz: f64, fs: f64) -> Vec<f64> {
    if !(hp_hz > 0.0) || x.len() < 2 {
        return x.to_vec();
    }
    let (b, a) = butter_highpass2(hp_hz, fs);
    filtfilt(&b, &a, x, 9.min(x.len() - 1))
}

pub fn resample_linear(x: &[f64], target_len: usize) -> Vec<f64> {
    let n = x.len();
    if n == 0 || target_len == 0 {
        return Vec::new();
    }
    if n == 1 {
        return vec![x[0]; target_len];
    }
    let mut out = vec![0.0_f64; target_len];
    for (j, slot) in out.iter_mut().enumerate() {
        let pos = (j * (n - 1)) as f64 / (target_len - 1).max(1) as f64;
        let i = (pos.floor() as usize).min(n - 1);
        *slot = if i >= n - 1 {
            x[n - 1]
        } else {
            x[i] + (pos - i as f64) * (x[i + 1] - x[i])
        };
    }
    out
}

pub fn preprocess_raw(
    samples: &[ImuSample],
    opts: &DtwOptions,
    loc: &str,
    settings: &MotionSettingsConfig,
) -> Result<Vec<Vec<f64>>, SilentSpeechError> {
    let mirror = opts.bud_norm == "mirror" && loc.eq_ignore_ascii_case("right");
    let grid = to_grid(samples, &opts.channels, mirror, settings)?;
    Ok(grid
        .into_iter()
        .map(|g| resample_linear(&highpass(&g, opts.hp_hz, settings.grid_hz), opts.l))
        .collect())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NormStats {
    pub mean: Vec<f64>,
    pub std: Vec<f64>,
}

impl NormStats {
    pub fn validate(&self, channel_count: usize) -> Result<(), SilentSpeechError> {
        if self.mean.len() != channel_count || self.std.len() != channel_count {
            return Err(SilentSpeechError::ModelIncompatible {
                detail: format!(
                    "norm stats channel mismatch: mean={}, std={}, expected={}",
                    self.mean.len(),
                    self.std.len(),
                    channel_count
                ),
            });
        }
        if self.mean.iter().any(|v| !v.is_finite())
            || self.std.iter().any(|v| !v.is_finite() || *v <= 0.0)
        {
            return Err(SilentSpeechError::ModelIncompatible {
                detail: "norm stats contain non-finite or non-positive std values".into(),
            });
        }
        Ok(())
    }
}

pub fn compute_norm(
    raws: &[Vec<Vec<f64>>],
    mode: &str,
    channel_count: usize,
    std_floor: f64,
) -> NormStats {
    if mode == "clip" {
        let std = if raws.is_empty() {
            vec![std_floor; channel_count]
        } else {
            (0..channel_count)
                .map(|c| {
                    let stds: Vec<f64> = raws.iter().map(|r| mean_std(&r[c]).1).collect();
                    let med = median_f64(&stds).unwrap_or(0.0);
                    (0.5 * med).max(std_floor)
                })
                .collect()
        };
        return NormStats {
            mean: vec![0.0; channel_count],
            std,
        };
    }

    let mut mean = vec![0.0; channel_count];
    let mut std = vec![1.0; channel_count];
    if !raws.is_empty() {
        for c in 0..channel_count {
            let mut s = 0.0;
            let mut n = 0usize;
            for r in raws {
                for &v in &r[c] {
                    s += v;
                    n += 1;
                }
            }
            let m = s / n.max(1) as f64;
            let mut v2 = 0.0;
            for r in raws {
                for &v in &r[c] {
                    v2 += (v - m).powi(2);
                }
            }
            mean[c] = m;
            std[c] = (v2 / n.max(1) as f64).sqrt().max(std_floor);
        }
    }
    NormStats { mean, std }
}

pub fn normalize_interleaved(
    raw: &[Vec<f64>],
    mode: &str,
    norm: &NormStats,
    std_floor: f64,
) -> Result<Vec<f32>, SilentSpeechError> {
    if raw.is_empty() {
        return Err(SilentSpeechError::InvalidInput {
            field: "raw".into(),
            detail: "raw channels slice must not be empty".into(),
        });
    }
    norm.validate(raw.len())?;
    let c_len = raw.len();
    let n = raw[0].len();
    if n == 0 || raw.iter().any(|ch| ch.len() != n) {
        return Err(SilentSpeechError::InvalidInput {
            field: "raw".into(),
            detail: "all raw channels must be non-empty and equal length".into(),
        });
    }
    let mut out = vec![0.0_f32; n.saturating_mul(c_len)];
    for c in 0..c_len {
        let (m, s) = mean_std(&raw[c]);
        let mean = if mode == "global" { norm.mean[c] } else { m };
        let sd = if mode == "global" {
            norm.std[c].max(std_floor)
        } else {
            s.max(norm.std[c]).max(std_floor)
        };
        for i in 0..n {
            out[i * c_len + c] = ((raw[c][i] - mean) / sd) as f32;
        }
    }
    Ok(out)
}

pub fn band_radius(band: f64, l: usize) -> usize {
    ((band * l as f64 + 0.5).floor() as usize).max(1)
}

pub fn dtw_distance(
    a: &[f32],
    n: usize,
    b: &[f32],
    m: usize,
    c_len: usize,
    r: usize,
    cutoff: f64,
) -> f64 {
    if n == 0 || m == 0 {
        return if n == m { 0.0 } else { f64::INFINITY };
    }
    if a.len() < n.saturating_mul(c_len) || b.len() < m.saturating_mul(c_len) {
        return f64::INFINITY;
    }
    let rad = r.max(n.abs_diff(m));
    let mut prev = vec![f64::INFINITY; m + 1];
    let mut cur = vec![f64::INFINITY; m + 1];
    prev[0] = 0.0;

    for i in 0..n {
        let jlo = i.saturating_sub(rad);
        let jhi = (i + rad).min(m - 1);
        cur[jlo] = f64::INFINITY;
        let ai = i * c_len;
        let mut row_min = f64::INFINITY;
        let mut diag = prev[jlo];
        let mut left = f64::INFINITY;
        for j in jlo..=jhi {
            let bj = j * c_len;
            let mut cost = 0.0_f64;
            for c in 0..c_len {
                let d = (a[ai + c] - b[bj + c]) as f64;
                cost += d * d;
            }
            let up = prev[j + 1];
            let best = diag.min(up).min(left);
            let v = cost + best;
            cur[j + 1] = v;
            if v < row_min {
                row_min = v;
            }
            diag = up;
            left = v;
        }
        if jhi + 2 <= m {
            cur[jhi + 2] = f64::INFINITY;
        }
        if row_min > cutoff {
            return f64::INFINITY;
        }
        std::mem::swap(&mut prev, &mut cur);
    }
    prev[m]
}

#[derive(Debug, Clone)]
pub struct DtwTemplate {
    pub label: String,
    pub x: Vec<f32>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DtwTopCandidate {
    pub label: String,
    pub score: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DtwClassification {
    pub label: String,
    pub words: String,
    pub confidence: f64,
    pub accepted: bool,
    pub top: Vec<DtwTopCandidate>,
}

#[derive(Debug, Clone)]
pub struct DtwKnnModel {
    pub opts: DtwOptions,
    pub norm: NormStats,
    pub templates: Vec<DtwTemplate>,
    pub words: BTreeMap<String, String>,
    pub labels: Vec<String>,
    pub d_ref: Option<f64>,
    pub settings: MotionSettingsConfig,
}

impl DtwKnnModel {
    pub fn new(
        opts: DtwOptions,
        norm: NormStats,
        templates: Vec<DtwTemplate>,
        words: BTreeMap<String, String>,
        settings: MotionSettingsConfig,
    ) -> Result<Self, SilentSpeechError> {
        settings.validate()?;
        settings.validate_options(&opts)?;
        norm.validate(opts.channels.len())?;
        let expected_len = opts
            .l
            .checked_mul(opts.channels.len())
            .ok_or_else(|| SilentSpeechError::ModelIncompatible {
                detail: "L * channels overflow".into(),
            })?;
        for tp in &templates {
            if tp.x.len() != expected_len || tp.x.iter().any(|v| !v.is_finite()) {
                return Err(SilentSpeechError::ModelIncompatible {
                    detail: format!(
                        "template '{}' has len {} (expected {}) or non-finite values",
                        tp.label,
                        tp.x.len(),
                        expected_len
                    ),
                });
            }
        }
        let labels: Vec<String> = templates
            .iter()
            .map(|t| t.label.clone())
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();
        let mut model = Self {
            opts,
            norm,
            templates,
            words,
            labels,
            d_ref: None,
            settings,
        };
        model.d_ref = model.compute_reference_distance();
        Ok(model)
    }

    fn compute_reference_distance(&self) -> Option<f64> {
        let n = self.templates.len();
        if n < 2 {
            return None;
        }
        let c_len = self.opts.channels.len();
        let l = self.opts.l;
        let r = band_radius(self.opts.band, l);
        let mut nearest = vec![f64::INFINITY; n];
        for a in 0..n {
            for b in (a + 1)..n {
                if self.templates[a].label != self.templates[b].label {
                    continue;
                }
                let cutoff = nearest[a].max(nearest[b]);
                let d = dtw_distance(
                    &self.templates[a].x,
                    l,
                    &self.templates[b].x,
                    l,
                    c_len,
                    r,
                    cutoff,
                );
                if d < nearest[a] {
                    nearest[a] = d;
                }
                if d < nearest[b] {
                    nearest[b] = d;
                }
            }
        }
        median_f64(&nearest)
    }

    pub fn prepare(&self, samples: &[ImuSample], loc: &str) -> Result<Vec<f32>, SilentSpeechError> {
        let raw = preprocess_raw(samples, &self.opts, loc, &self.settings)?;
        normalize_interleaved(&raw, &self.opts.norm, &self.norm, self.settings.std_floor)
    }

    pub fn read(
        &self,
        samples: &[ImuSample],
        loc: &str,
    ) -> Result<DtwClassification, SilentSpeechError> {
        let q = self.prepare(samples, loc)?;
        self.classify_interleaved(&q)
    }

    pub fn classify_interleaved(&self, q: &[f32]) -> Result<DtwClassification, SilentSpeechError> {
        let n_templates = self.templates.len();
        let n_labels = self.labels.len();
        let nothing = &self.settings.nothing_label;
        let c_len = self.opts.channels.len();
        let l = self.opts.l;
        let expected_len = l.saturating_mul(c_len);
        if q.len() != expected_len {
            return Err(SilentSpeechError::InvalidInput {
                field: "query".into(),
                detail: format!("query len {} != expected L*C ({expected_len})", q.len()),
            });
        }
        if q.iter().any(|v| !v.is_finite()) {
            return Err(SilentSpeechError::InvalidInput {
                field: "query".into(),
                detail: "query contains non-finite values".into(),
            });
        }
        if n_templates == 0 {
            return Ok(DtwClassification {
                label: nothing.clone(),
                words: String::new(),
                confidence: 0.0,
                accepted: false,
                top: Vec::new(),
            });
        }

        let r = band_radius(self.opts.band, l);
        let k = self.opts.k.min(n_templates);
        let label_index: HashMap<&str, usize> = self
            .labels
            .iter()
            .enumerate()
            .map(|(i, s)| (s.as_str(), i))
            .collect();

        let mut nearest = vec![f64::INFINITY; n_labels];
        let mut kd = vec![f64::INFINITY; k];
        let mut kl: Vec<Option<usize>> = vec![None; k];

        for tp in &self.templates {
            let Some(&li) = label_index.get(tp.label.as_str()) else {
                continue;
            };
            let cutoff = nearest[li].max(kd[k - 1]);
            let d = dtw_distance(q, l, &tp.x, l, c_len, r, cutoff);
            if !d.is_finite() {
                continue;
            }
            if d < nearest[li] {
                nearest[li] = d;
            }
            if d < kd[k - 1] {
                let mut s = k - 1;
                while s > 0 && kd[s - 1] > d {
                    kd[s] = kd[s - 1];
                    kl[s] = kl[s - 1];
                    s -= 1;
                }
                kd[s] = d;
                kl[s] = Some(li);
            }
        }

        let mut w = vec![0.0_f64; n_labels];
        let mut w_sum = 0.0_f64;
        for s in 0..k {
            if let Some(li) = kl[s] {
                if kd[s].is_finite() {
                    let v = 1.0 / (kd[s] + self.settings.vote_eps);
                    w[li] += v;
                    w_sum += v;
                }
            }
        }

        let mut voted: Vec<usize> = (0..n_labels).filter(|&i| w[i] > 0.0).collect();
        if voted.is_empty() || w_sum <= 0.0 || !w_sum.is_finite() {
            return Ok(DtwClassification {
                label: nothing.clone(),
                words: String::new(),
                confidence: 0.0,
                accepted: false,
                top: Vec::new(),
            });
        }
        voted.sort_by(|&x, &y| {
            w[y].total_cmp(&w[x])
                .then_with(|| nearest[x].total_cmp(&nearest[y]))
                .then_with(|| x.cmp(&y))
        });
        let best = voted[0];
        let d_best = nearest.iter().copied().fold(f64::INFINITY, f64::min);
        let ref_val = self.d_ref.filter(|&rv| rv > 0.0 && rv.is_finite());
        let safe = n_labels >= 2 && ref_val.is_some();
        let t_temp = match ref_val {
            Some(rv) if safe => self.settings.separation_tau * rv,
            _ => self.settings.separation_tau * d_best + 1e-12,
        };
        let d_unknown = match ref_val {
            Some(rv) if safe => self.settings.unknown_at * rv,
            _ => f64::INFINITY,
        };
        let energy: f64 = q.iter().map(|&v| (v as f64) * (v as f64)).sum();
        let d_still = if safe {
            self.settings.stillness_at * energy
        } else {
            f64::INFINITY
        };
        let top_exp = -d_best.min(d_unknown).min(d_still) / t_temp;
        let share = |d: f64| -> f64 {
            if d.is_infinite() {
                0.0
            } else {
                (-d / t_temp - top_exp).exp()
            }
        };
        let mut z = share(d_unknown) + share(d_still);
        for &d in &nearest {
            z += share(d);
        }
        let sep_of = |i: usize| if z > 0.0 { share(nearest[i]) / z } else { 0.0 };
        let label = self.labels[best].clone();
        let mut confidence = (w[best] / w_sum)
            * (sep_of(best)
                + if &label == nothing && z > 0.0 {
                    share(d_still) / z
                } else {
                    0.0
                });
        if !safe {
            confidence = confidence.min((self.opts.threshold / 2.0).max(0.0));
        }

        let mut rest: Vec<usize> = (0..n_labels).filter(|&i| i != best).collect();
        rest.sort_by(|&x, &y| nearest[x].total_cmp(&nearest[y]).then_with(|| x.cmp(&y)));
        rest.truncate(2);

        let mut top = vec![DtwTopCandidate {
            label: label.clone(),
            score: confidence,
        }];
        for i in rest {
            top.push(DtwTopCandidate {
                label: self.labels[i].clone(),
                score: sep_of(i).min(confidence),
            });
        }

        let words = if &label == nothing {
            String::new()
        } else {
            self.words
                .get(&label)
                .cloned()
                .unwrap_or_else(|| label.clone())
        };
        Ok(DtwClassification {
            accepted: &label != nothing && confidence >= self.opts.threshold,
            label,
            words,
            confidence,
            top,
        })
    }

    pub fn to_json_value(&self) -> Value {
        let c_len = self.opts.channels.len();
        let l = self.opts.l;
        let templates_json: Vec<Value> = self
            .templates
            .iter()
            .map(|t| {
                let channels_arr: Vec<Vec<f32>> = (0..c_len)
                    .map(|c| (0..l).map(|i| t.x[i * c_len + c]).collect())
                    .collect();
                json!({ "label": t.label, "x": channels_arr })
            })
            .collect();
        json!({
            "kind": "dtw-knn",
            "v": 1,
            "opts": self.opts,
            "norm": self.norm,
            "labels": self.labels,
            "words": self.words,
            "templates": templates_json,
        })
    }

    pub fn from_json_value(
        val: &Value,
        settings: MotionSettingsConfig,
    ) -> Result<Self, SilentSpeechError> {
        let kind = val.get("kind").and_then(|v| v.as_str()).unwrap_or("");
        let ver = val.get("v").and_then(|v| v.as_u64()).unwrap_or(0);
        if kind != "dtw-knn" || ver != 1 {
            return Err(SilentSpeechError::ModelIncompatible {
                detail: format!("expected kind='dtw-knn' v=1, got {kind:?} v={ver}"),
            });
        }
        let opts: DtwOptions =
            serde_json::from_value(val.get("opts").cloned().unwrap_or(Value::Null)).map_err(
                |e| SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                },
            )?;
        let norm: NormStats =
            serde_json::from_value(val.get("norm").cloned().unwrap_or(Value::Null)).map_err(
                |e| SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                },
            )?;
        let words: BTreeMap<String, String> = val
            .get("words")
            .cloned()
            .map(serde_json::from_value)
            .transpose()
            .map_err(|e| SilentSpeechError::SerializationError {
                detail: e.to_string(),
            })?
            .unwrap_or_default();
        let raw_templates = val
            .get("templates")
            .and_then(|v| v.as_array())
            .ok_or_else(|| SilentSpeechError::ModelIncompatible {
                detail: "missing templates array".into(),
            })?;
        let c_len = opts.channels.len();
        let l = opts.l;
        let mut templates = Vec::with_capacity(raw_templates.len());
        for t in raw_templates {
            let label = t
                .get("label")
                .and_then(|v| v.as_str())
                .ok_or_else(|| SilentSpeechError::ModelIncompatible {
                    detail: "template missing label".into(),
                })?
                .to_string();
            let rows = t
                .get("x")
                .and_then(|v| v.as_array())
                .ok_or_else(|| SilentSpeechError::ModelIncompatible {
                    detail: format!("template '{label}' missing x array"),
                })?;
            if rows.len() != c_len {
                return Err(SilentSpeechError::ModelIncompatible {
                    detail: format!("template '{label}' channel count {} != {c_len}", rows.len()),
                });
            }
            let mut x = vec![0.0_f32; l.saturating_mul(c_len)];
            for (c, row) in rows.iter().enumerate() {
                let vals = row
                    .as_array()
                    .ok_or_else(|| SilentSpeechError::ModelIncompatible {
                        detail: format!("template '{label}' row {c} is not an array"),
                    })?;
                if vals.len() != l {
                    return Err(SilentSpeechError::ModelIncompatible {
                        detail: format!("template '{label}' row {c} len {} != {l}", vals.len()),
                    });
                }
                for (i, v) in vals.iter().enumerate() {
                    let f = v.as_f64().ok_or_else(|| SilentSpeechError::ModelIncompatible {
                        detail: format!("template '{label}' non-numeric value"),
                    })? as f32;
                    if !f.is_finite() {
                        return Err(SilentSpeechError::ModelIncompatible {
                            detail: format!("template '{label}' non-finite value"),
                        });
                    }
                    x[i * c_len + c] = f;
                }
            }
            templates.push(DtwTemplate { label, x });
        }
        Self::new(opts, norm, templates, words, settings)
    }
}

pub fn train_dtw_knn(
    takes: &[LabeledTake],
    opts: DtwOptions,
    words: BTreeMap<String, String>,
    settings: MotionSettingsConfig,
) -> Result<DtwKnnModel, SilentSpeechError> {
    settings.validate()?;
    settings.validate_options(&opts)?;
    let mut raws = Vec::with_capacity(takes.len());
    for take in takes {
        raws.push(preprocess_raw(&take.samples, &opts, &take.loc, &settings)?);
    }
    let norm = compute_norm(&raws, &opts.norm, opts.channels.len(), settings.std_floor);
    let mut templates = Vec::with_capacity(takes.len());
    for (take, raw) in takes.iter().zip(raws.iter()) {
        let x = normalize_interleaved(raw, &opts.norm, &norm, settings.std_floor)?;
        templates.push(DtwTemplate {
            label: take.label.clone(),
            x,
        });
    }
    DtwKnnModel::new(opts, norm, templates, words, settings)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CrossValRow {
    pub label: String,
    pub predicted: String,
    pub confidence: f64,
    pub accepted: bool,
    pub group: String,
}

fn cross_validate_prepared(
    prepared: &[Vec<Vec<f64>>],
    groups: &[String],
    labels: &[String],
    opts: &DtwOptions,
    protocol: &str,
    settings: &MotionSettingsConfig,
) -> Result<Vec<CrossValRow>, SilentSpeechError> {
    let folds: Vec<String> = groups
        .iter()
        .cloned()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    if protocol == "session" && folds.len() < 2 {
        return Err(SilentSpeechError::InvalidInput {
            field: "protocol".into(),
            detail: "leave-one-session-out needs takes from at least 2 sessions".into(),
        });
    }
    let mut out: Vec<Option<CrossValRow>> = vec![None; prepared.len()];
    for fold in &folds {
        let mut kept = Vec::new();
        let mut held = Vec::new();
        for (i, g) in groups.iter().enumerate() {
            if g == fold {
                held.push(i);
            } else {
                kept.push(i);
            }
        }
        let kept_raws: Vec<Vec<Vec<f64>>> = kept.iter().map(|&i| prepared[i].clone()).collect();
        let norm = compute_norm(&kept_raws, &opts.norm, opts.channels.len(), settings.std_floor);
        let mut templates = Vec::with_capacity(kept.len());
        for (&idx, raw) in kept.iter().zip(kept_raws.iter()) {
            templates.push(DtwTemplate {
                label: labels[idx].clone(),
                x: normalize_interleaved(raw, &opts.norm, &norm, settings.std_floor)?,
            });
        }
        let model =
            DtwKnnModel::new(opts.clone(), norm, templates, BTreeMap::new(), settings.clone())?;
        for i in held {
            let q = normalize_interleaved(&prepared[i], &opts.norm, &model.norm, settings.std_floor)?;
            let p = model.classify_interleaved(&q)?;
            out[i] = Some(CrossValRow {
                label: labels[i].clone(),
                predicted: p.label,
                confidence: p.confidence,
                accepted: p.accepted,
                group: groups[i].clone(),
            });
        }
    }
    Ok(out.into_iter().flatten().collect())
}

pub fn cross_validate(
    takes: &[LabeledTake],
    opts: &DtwOptions,
    protocol: &str,
    settings: &MotionSettingsConfig,
    override_labels: Option<&[String]>,
) -> Result<Vec<CrossValRow>, SilentSpeechError> {
    settings.validate()?;
    settings.validate_options(opts)?;
    if takes.len() < 2 {
        return Err(SilentSpeechError::InvalidInput {
            field: "takes".into(),
            detail: "measuring needs at least 2 takes".into(),
        });
    }
    let labels: Vec<String> = match override_labels {
        Some(l) if l.len() == takes.len() => l.to_vec(),
        Some(_) => {
            return Err(SilentSpeechError::InvalidInput {
                field: "override_labels".into(),
                detail: "length must match takes".into(),
            });
        }
        None => takes.iter().map(|t| t.label.clone()).collect(),
    };
    let groups: Vec<String> = takes
        .iter()
        .enumerate()
        .map(|(i, t)| {
            if protocol == "take" {
                i.to_string()
            } else {
                t.session.clone().unwrap_or_default()
            }
        })
        .collect();
    let mut prepared = Vec::with_capacity(takes.len());
    for t in takes {
        prepared.push(preprocess_raw(&t.samples, opts, &t.loc, settings)?);
    }
    cross_validate_prepared(&prepared, &groups, &labels, opts, protocol, settings)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CoverageBarRow {
    pub bar: f64,
    pub fired: usize,
    pub wrong: usize,
    pub of: usize,
    pub nothing_fired: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PerSessionStat {
    pub takes: usize,
    pub right: usize,
    pub accuracy: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EvalSummary {
    pub protocol: String,
    pub takes: usize,
    pub right: usize,
    pub accuracy: f64,
    pub chance: f64,
    pub labels: Vec<String>,
    pub confusion: Vec<Vec<usize>>,
    pub coverage: Vec<CoverageBarRow>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub per_session: Option<BTreeMap<String, PerSessionStat>>,
}

pub fn summarize_eval(
    results: &[CrossValRow],
    protocol: &str,
    settings: &MotionSettingsConfig,
) -> EvalSummary {
    let mut label_set = BTreeSet::new();
    for r in results {
        label_set.insert(r.label.clone());
        label_set.insert(r.predicted.clone());
    }
    let labels: Vec<String> = label_set.into_iter().collect();
    let ix: HashMap<&str, usize> = labels
        .iter()
        .enumerate()
        .map(|(i, s)| (s.as_str(), i))
        .collect();
    let mut confusion = vec![vec![0usize; labels.len()]; labels.len()];
    let mut right = 0usize;
    let mut per_group: BTreeMap<String, (usize, usize)> = BTreeMap::new();
    for r in results {
        if let (Some(&li), Some(&pi)) = (ix.get(r.label.as_str()), ix.get(r.predicted.as_str())) {
            confusion[li][pi] += 1;
        }
        let is_right = r.label == r.predicted;
        if is_right {
            right += 1;
        }
        if protocol == "session" {
            let e = per_group.entry(r.group.clone()).or_insert((0, 0));
            e.0 += 1;
            if is_right {
                e.1 += 1;
            }
        }
    }
    let nothing = &settings.nothing_label;
    let words: Vec<&CrossValRow> = results.iter().filter(|r| &r.label != nothing).collect();
    let nothings: Vec<&CrossValRow> = results.iter().filter(|r| &r.label == nothing).collect();
    let coverage = settings
        .coverage_bars
        .iter()
        .map(|&bar| {
            let fired: Vec<&&CrossValRow> = words
                .iter()
                .filter(|r| &r.predicted != nothing && r.confidence >= bar)
                .collect();
            let wrong = fired.iter().filter(|r| r.predicted != r.label).count();
            let nothing_fired = nothings
                .iter()
                .filter(|r| &r.predicted != nothing && r.confidence >= bar)
                .count();
            CoverageBarRow {
                bar,
                fired: fired.len(),
                wrong,
                of: words.len(),
                nothing_fired,
            }
        })
        .collect();
    let classes: HashSet<&str> = results.iter().map(|r| r.label.as_str()).collect();
    let per_session = if protocol == "session" {
        Some(
            per_group
                .into_iter()
                .map(|(g, (t, r))| {
                    (
                        g,
                        PerSessionStat {
                            takes: t,
                            right: r,
                            accuracy: if t > 0 { r as f64 / t as f64 } else { 0.0 },
                        },
                    )
                })
                .collect(),
        )
    } else {
        None
    };

    EvalSummary {
        protocol: protocol.to_string(),
        takes: results.len(),
        right,
        accuracy: if results.is_empty() {
            0.0
        } else {
            right as f64 / results.len() as f64
        },
        chance: if classes.is_empty() {
            0.0
        } else {
            1.0 / classes.len() as f64
        },
        labels,
        confusion,
        coverage,
        per_session,
    }
}

struct Mulberry32(u32);
impl Mulberry32 {
    fn next_f64(&mut self) -> f64 {
        self.0 = self.0.wrapping_add(0x6D2B_79F5);
        let mut t = self.0;
        t = (t ^ (t >> 15)).wrapping_mul(t | 1);
        t ^= t.wrapping_add((t ^ (t >> 7)).wrapping_mul(t | 61));
        ((t ^ (t >> 14)) as f64) / 4_294_967_296.0
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PermutationResult {
    pub shuffles: usize,
    pub p_value: f64,
    pub shuffled_accuracy_median: f64,
    pub shuffled_accuracy_max: f64,
}

/// Cached permutation test: preprocesses raw IMU takes ONCE before shuffling labels
/// and enforces `count <= settings.permutations.max`.
pub fn permutation_test(
    takes: &[LabeledTake],
    opts: &DtwOptions,
    protocol: &str,
    accuracy: f64,
    count: usize,
    seed: u32,
    settings: &MotionSettingsConfig,
) -> Result<PermutationResult, SilentSpeechError> {
    settings.validate()?;
    settings.validate_options(opts)?;
    if count > settings.permutations.max {
        return Err(SilentSpeechError::InvalidInput {
            field: "count".into(),
            detail: format!(
                "shuffles {} exceeds permutations.max ({})",
                count, settings.permutations.max
            ),
        });
    }
    if takes.len() < 2 {
        return Err(SilentSpeechError::InvalidInput {
            field: "takes".into(),
            detail: "measuring needs at least 2 takes".into(),
        });
    }
    // Cache preprocessing ONCE outside shuffle loop
    let mut prepared = Vec::with_capacity(takes.len());
    for t in takes {
        prepared.push(preprocess_raw(&t.samples, opts, &t.loc, settings)?);
    }
    let groups: Vec<String> = takes
        .iter()
        .enumerate()
        .map(|(i, t)| {
            if protocol == "take" {
                i.to_string()
            } else {
                t.session.clone().unwrap_or_default()
            }
        })
        .collect();

    let mut rng = Mulberry32(seed);
    let mut at_least = 0usize;
    let mut scores = Vec::with_capacity(count);
    for _ in 0..count {
        let mut labels: Vec<String> = takes.iter().map(|t| t.label.clone()).collect();
        for i in (1..labels.len()).rev() {
            let j = (rng.next_f64() * (i + 1) as f64).floor() as usize;
            labels.swap(i, j.min(i));
        }
        let res = cross_validate_prepared(&prepared, &groups, &labels, opts, protocol, settings)?;
        let acc = if res.is_empty() {
            0.0
        } else {
            res.iter().filter(|r| r.label == r.predicted).count() as f64 / res.len() as f64
        };
        scores.push(acc);
        if acc >= accuracy {
            at_least += 1;
        }
    }
    scores.sort_by(|a, b| a.total_cmp(b));
    Ok(PermutationResult {
        shuffles: count,
        p_value: (1 + at_least) as f64 / (count + 1) as f64,
        shuffled_accuracy_median: scores.get(scores.len() / 2).copied().unwrap_or(0.0),
        shuffled_accuracy_max: scores.last().copied().unwrap_or(0.0),
    })
}

// ---------------------------------------------------------------------------
// Mixed Aloud-Then-Silent Session State Machine & JSONL Log
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionTurn {
    pub mode: String,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub confidence: Option<f64>,
    #[serde(default)]
    pub ts_ms: Option<f64>,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MixedSessionRow {
    pub session_id: String,
    pub kind: String,
    pub recorded_at: String,
    pub aloud_to_silent_order: bool,
    pub aloud_count: usize,
    pub silent_count: usize,
    pub turns: Vec<SessionTurn>,
}

pub struct MixedSessionStateMachine {
    pub session_id: String,
    state: SilentSpeechSessionState,
    allowed_modes: HashSet<String>,
    turns: VecDeque<SessionTurn>,
    max_turns: usize,
}

impl MixedSessionStateMachine {
    pub fn new(
        session_id: impl Into<String>,
        policy: &TrainingPolicyConfig,
    ) -> Result<Self, SilentSpeechError> {
        policy.validate()?;
        Ok(Self {
            session_id: session_id.into(),
            state: SilentSpeechSessionState::Trained,
            allowed_modes: policy.mixed_session_modes.iter().cloned().collect(),
            turns: VecDeque::with_capacity(64),
            max_turns: DEFAULT_MAX_SESSION_TURNS,
        })
    }

    pub fn state(&self) -> SilentSpeechSessionState {
        self.state
    }

    pub fn record_turn(&mut self, turn: SessionTurn) -> Result<(), SilentSpeechError> {
        if !self.allowed_modes.contains(&turn.mode) {
            return Err(SilentSpeechError::InvalidInput {
                field: "turn.mode".into(),
                detail: format!("unsupported turn mode {:?}", turn.mode),
            });
        }
        let target_state = if turn.mode == "aloud" {
            SilentSpeechSessionState::LiveAloud
        } else {
            SilentSpeechSessionState::LiveSilent
        };
        self.state = self.state.transition(target_state)?;
        if self.turns.len() >= self.max_turns {
            self.turns.pop_front();
        }
        self.turns.push_back(turn);
        Ok(())
    }

    pub fn finalize_and_persist(
        &mut self,
        store_dir: impl AsRef<Path>,
        policy: &TrainingPolicyConfig,
    ) -> Result<MixedSessionRow, SilentSpeechError> {
        let turns: Vec<SessionTurn> = self.turns.iter().cloned().collect();
        let row = record_mixed_session_row(&self.session_id, &turns, store_dir, policy)?;
        self.state = self.state.transition(SilentSpeechSessionState::Closed)?;
        Ok(row)
    }
}

pub fn record_mixed_session_row(
    session_id: &str,
    turns: &[SessionTurn],
    store_dir: impl AsRef<Path>,
    policy: &TrainingPolicyConfig,
) -> Result<MixedSessionRow, SilentSpeechError> {
    policy.validate()?;
    let allowed: HashSet<&str> = policy
        .mixed_session_modes
        .iter()
        .map(|s| s.as_str())
        .collect();
    for t in turns {
        if !allowed.contains(t.mode.as_str()) {
            return Err(SilentSpeechError::InvalidInput {
                field: "turns.mode".into(),
                detail: format!("Unsupported turn mode {:?}", t.mode),
            });
        }
    }
    let aloud_indices: Vec<usize> = turns
        .iter()
        .enumerate()
        .filter(|(_, t)| t.mode == "aloud")
        .map(|(i, _)| i)
        .collect();
    let silent_indices: Vec<usize> = turns
        .iter()
        .enumerate()
        .filter(|(_, t)| t.mode == "silent")
        .map(|(i, _)| i)
        .collect();
    if aloud_indices.is_empty() || silent_indices.is_empty() {
        return Err(SilentSpeechError::InvalidInput {
            field: "turns".into(),
            detail: "A mixed session row must contain at least one 'aloud' turn and one 'silent' turn."
                .into(),
        });
    }

    let row = MixedSessionRow {
        session_id: session_id.to_string(),
        kind: "mixed_aloud_then_silent_session".into(),
        recorded_at: utc_iso8601_now(),
        aloud_to_silent_order: aloud_indices[0] < silent_indices[0],
        aloud_count: aloud_indices.len(),
        silent_count: silent_indices.len(),
        turns: turns.to_vec(),
    };

    let dir = store_dir.as_ref();
    fs::create_dir_all(dir).map_err(|e| SilentSpeechError::IoError {
        path: dir.display().to_string(),
        detail: e.to_string(),
    })?;
    let log_path = dir.join(&policy.storage.session_log_filename);
    let mut opts = OpenOptions::new();
    opts.create(true).append(true).write(true);
    #[cfg(unix)]
    opts.mode(0o600);
    let mut fh = opts.open(&log_path).map_err(|e| SilentSpeechError::IoError {
        path: log_path.display().to_string(),
        detail: e.to_string(),
    })?;
    let line = serde_json::to_string(&row).map_err(|e| SilentSpeechError::SerializationError {
        detail: e.to_string(),
    })?;
    writeln!(fh, "{line}").map_err(|e| SilentSpeechError::IoError {
        path: log_path.display().to_string(),
        detail: e.to_string(),
    })?;
    Ok(row)
}

pub fn read_mixed_session_rows(
    store_dir: impl AsRef<Path>,
    policy: &TrainingPolicyConfig,
) -> Result<Vec<MixedSessionRow>, SilentSpeechError> {
    policy.validate()?;
    let log_path = store_dir
        .as_ref()
        .join(&policy.storage.session_log_filename);
    if !log_path.is_file() {
        return Ok(Vec::new());
    }
    let fh = fs::File::open(&log_path).map_err(|e| SilentSpeechError::IoError {
        path: log_path.display().to_string(),
        detail: e.to_string(),
    })?;
    let reader = BufReader::new(fh);
    let mut out = Vec::new();
    for line_res in reader.lines() {
        let line = line_res.map_err(|e| SilentSpeechError::IoError {
            path: log_path.display().to_string(),
            detail: e.to_string(),
        })?;
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let row: MixedSessionRow =
            serde_json::from_str(trimmed).map_err(|e| SilentSpeechError::SerializationError {
                detail: e.to_string(),
            })?;
        out.push(row);
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// JSON Request Contracts & C-ABI FFI Exports (ALL wrapped in catch_unwind)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrainPrototypeRequest {
    pub takes: Vec<LabeledTake>,
    #[serde(default)]
    pub policy: TrainingPolicyConfig,
    #[serde(default)]
    pub settings: MotionSettingsConfig,
    #[serde(default = "default_true")]
    pub enforce_minimums: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClassifyPrototypeRequest {
    pub model: SilentSpeechPrototypeModel,
    pub samples: Vec<ImuSample>,
    #[serde(default = "default_loc_left")]
    pub loc: String,
    #[serde(default)]
    pub settings: MotionSettingsConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ReadbackTableRequest {
    pub model: SilentSpeechPrototypeModel,
    pub held_out_takes: Vec<LabeledTake>,
    #[serde(default)]
    pub settings: MotionSettingsConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrainDtwRequest {
    pub takes: Vec<LabeledTake>,
    #[serde(default)]
    pub options: DtwOptions,
    #[serde(default)]
    pub words: BTreeMap<String, String>,
    #[serde(default)]
    pub settings: MotionSettingsConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClassifyDtwRequest {
    pub model: Value,
    pub samples: Vec<ImuSample>,
    #[serde(default = "default_loc_left")]
    pub loc: String,
    #[serde(default)]
    pub settings: MotionSettingsConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CrossValidateRequest {
    pub takes: Vec<LabeledTake>,
    #[serde(default)]
    pub options: DtwOptions,
    #[serde(default = "default_protocol_take")]
    pub protocol: String,
    #[serde(default)]
    pub shuffles: usize,
    #[serde(default)]
    pub seed: Option<u32>,
    #[serde(default)]
    pub settings: MotionSettingsConfig,
}

fn default_protocol_take() -> String {
    "take".into()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecordMixedSessionRequest {
    pub session_id: String,
    pub turns: Vec<SessionTurn>,
    pub store_dir: String,
    #[serde(default)]
    pub policy: TrainingPolicyConfig,
}

fn into_c_string(s: String) -> *mut c_char {
    let sanitized = if s.as_bytes().contains(&0) {
        s.replace('\0', "")
    } else {
        s
    };
    match CString::new(sanitized) {
        Ok(cs) => cs.into_raw(),
        Err(_) => c"{\"ok\":false,\"code\":\"SILENT_SPEECH_NUL_BYTE\",\"error\":\"nul byte\"}"
            .to_owned()
            .into_raw(),
    }
}

fn err_to_c_json(err: &SilentSpeechError) -> *mut c_char {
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
                "code": "SILENT_SPEECH_INTERNAL_PANIC",
                "retryable": false,
                "fatal": true,
                "error": "internal panic caught at FFI boundary",
            })
            .to_string(),
        ),
    }
}

unsafe fn read_c_str(ptr: *const c_char) -> Result<String, SilentSpeechError> {
    if ptr.is_null() {
        return Err(SilentSpeechError::InvalidInput {
            field: "json_ptr".into(),
            detail: "null pointer".into(),
        });
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|e| SilentSpeechError::SerializationError {
            detail: format!("invalid utf-8: {e}"),
        })
}

#[no_mangle]
pub unsafe extern "C" fn silent_speech_train_prototype_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: TrainPrototypeRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match train_word_session(&req.takes, &req.policy, &req.settings, req.enforce_minimums) {
            Ok(model) => {
                into_c_string(json!({ "ok": true, "model": model.to_json_value() }).to_string())
            }
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn silent_speech_classify_prototype_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: ClassifyPrototypeRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match req
            .model
            .validate()
            .and_then(|_| req.model.read_take(&req.samples, &req.loc, &req.settings))
        {
            Ok(dec) => into_c_string(json!({ "ok": true, "decision": dec }).to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn silent_speech_readback_table_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: ReadbackTableRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match build_readback_table(&req.model, &req.held_out_takes, &req.settings) {
            Ok(tbl) => into_c_string(json!({ "ok": true, "readback": tbl }).to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn silent_speech_train_dtw_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: TrainDtwRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match train_dtw_knn(&req.takes, req.options, req.words, req.settings) {
            Ok(model) => {
                into_c_string(json!({ "ok": true, "model": model.to_json_value() }).to_string())
            }
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn silent_speech_classify_dtw_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: ClassifyDtwRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match DtwKnnModel::from_json_value(&req.model, req.settings)
            .and_then(|m| m.read(&req.samples, &req.loc))
        {
            Ok(res) => into_c_string(json!({ "ok": true, "classification": res }).to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn silent_speech_cross_validate_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: CrossValidateRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match cross_validate(&req.takes, &req.options, &req.protocol, &req.settings, None) {
            Ok(rows) => {
                let summary = summarize_eval(&rows, &req.protocol, &req.settings);
                let signal = if req.shuffles > 0 {
                    match permutation_test(
                        &req.takes,
                        &req.options,
                        &req.protocol,
                        summary.accuracy,
                        req.shuffles,
                        req.seed.unwrap_or(req.settings.permutations.seed),
                        &req.settings,
                    ) {
                        Ok(p) => Some(p),
                        Err(e) => return err_to_c_json(&e),
                    }
                } else {
                    None
                };
                into_c_string(
                    json!({ "ok": true, "summary": summary, "signal": signal }).to_string(),
                )
            }
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn silent_speech_ingest_dataset_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: DatasetIngestInput = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match takes_of(&req, "none") {
            Ok(out) => into_c_string(json!({ "ok": true, "dataset": out }).to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn silent_speech_record_mixed_session_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: RecordMixedSessionRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&SilentSpeechError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match record_mixed_session_row(
            &req.session_id,
            &req.turns,
            PathBuf::from(&req.store_dir),
            &req.policy,
        ) {
            Ok(row) => into_c_string(json!({ "ok": true, "row": row }).to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn silent_speech_free_string(ptr: *mut c_char) {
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

    fn synthetic_word_samples(word_idx: usize, variation: f64, loc: &str) -> Vec<ImuSample> {
        let mirror = loc == "right";
        let n = 45usize;
        let phase = (word_idx as f64) * 1.15 + variation * 0.35;
        let freq = 1.5 + (word_idx as f64) * 0.7;
        let amp = 1.0 + variation * 0.15;
        (0..n)
            .map(|i| {
                let t = i as f64 * 0.02;
                let u = i as f64 / (n - 1) as f64;
                let mut rr = [
                    (2.0 * PI * freq * u + phase).sin() * 0.4 * amp,
                    (2.0 * PI * (freq + 0.5) * u - phase).cos() * 0.3 * amp,
                    ((word_idx as f64 + 1.0) * PI * u + variation * 0.2).sin() * 0.25,
                ];
                let mut ua = [
                    (PI * u * (word_idx as f64 + 1.0) + variation * 0.25).cos() * 0.15,
                    (2.0 * PI * u + phase).sin() * 0.20 * amp,
                    (3.0 * PI * u - phase).cos() * 0.12,
                ];
                if mirror {
                    rr[1] = -rr[1];
                    rr[2] = -rr[2];
                    ua[0] = -ua[0];
                }
                ImuSample {
                    t,
                    rr,
                    ua,
                    extra: BTreeMap::new(),
                }
            })
            .collect()
    }

    #[test]
    fn loads_real_read_data_training_session_and_settings_json() {
        let pol = TrainingPolicyConfig::from_json_str(include_str!(
            "../../../read-data/training-session.json"
        ))
        .unwrap();
        assert_eq!(pol.words.len(), 4);
        assert_eq!(pol.samples_per_word_required, 10);

        let st = MotionSettingsConfig::from_json_str(include_str!(
            "../../../read-data/settings.json"
        ))
        .unwrap();
        assert_eq!(st.grid_hz, 50.0);
        assert_eq!(st.defaults.l, 96);
    }

    #[test]
    fn open_n_word_k_sample_prototype_training_readback_and_stillness_reject() {
        let mut policy = TrainingPolicyConfig::default();
        policy.words = ["pause", "resume", "next", "stop", "bookmark"]
            .iter()
            .map(|w| WordSpec {
                label: (*w).to_string(),
                spoken_text: Some(format!("cmd:{w}")),
            })
            .collect();
        policy.samples_per_word_required = 6;
        let settings = MotionSettingsConfig::default();

        let partial = vec![LabeledTake {
            label: "pause".into(),
            loc: "left".into(),
            session: Some("s1".into()),
            samples: synthetic_word_samples(0, 0.0, "left"),
        }];
        let err = train_word_session(&partial, &policy, &settings, true).unwrap_err();
        assert_eq!(err.code_string(), "SILENT_SPEECH_TRAINING_INCOMPLETE");

        let mut train_takes = Vec::new();
        let mut held_out = Vec::new();
        for (wi, w) in policy.words.iter().enumerate() {
            for k in 0..6 {
                let loc = if k % 2 == 0 { "left" } else { "right" };
                train_takes.push(LabeledTake {
                    label: w.label.clone(),
                    loc: loc.into(),
                    session: Some(format!("s{}", k % 2)),
                    samples: synthetic_word_samples(wi, k as f64 * 0.05, loc),
                });
            }
            held_out.push(LabeledTake {
                label: w.label.clone(),
                loc: "right".into(),
                session: Some("eval".into()),
                samples: synthetic_word_samples(wi, 0.12, "right"),
            });
        }

        let model = train_word_session(&train_takes, &policy, &settings, true).unwrap();
        let readback = build_readback_table(&model, &held_out, &settings).unwrap();
        assert_eq!(readback.overall_accuracy, 1.0);

        let reloaded = SilentSpeechPrototypeModel::from_json_str(&model.to_json_value().to_string()).unwrap();
        let dec = reloaded.read_take(&held_out[4].samples, "right", &settings).unwrap();
        assert!(dec.accepted && dec.label == "bookmark" && dec.words == "cmd:bookmark");

        let flat: Vec<ImuSample> = (0..20)
            .map(|i| ImuSample {
                t: i as f64 * 0.02,
                rr: [0.0; 3],
                ua: [0.0; 3],
                extra: BTreeMap::new(),
            })
            .collect();
        let still_dec = reloaded.read_take(&flat, "left", &settings).unwrap();
        assert!(!still_dec.accepted && still_dec.label == "none");
    }

    #[test]
    fn dtw_knn_per_session_breakdown_ss_dataset_and_hostile_guards() {
        let settings = MotionSettingsConfig::default();
        let mut opts = DtwOptions::default();
        opts.l = 32;
        opts.k = 3;
        opts.threshold = 0.60;

        // ss-dataset v1 ingestion with exclude filter
        let ds_in = DatasetIngestInput {
            takes: vec![],
            sessions: vec![SsDatasetSession {
                format: "ss-dataset".into(),
                v: 1,
                session: Some("day-1".into()),
                device: Some(SsDatasetDevice { loc: Some("right".into()) }),
                classes: vec![SsDatasetClass { id: "pause".into(), sentence: Some("pause now".into()) }],
                clips: vec![
                    SsDatasetClip { id: Some("keep-1".into()), label: "pause".into(), samples: synthetic_word_samples(0, 0.1, "right"), loc: None, session: None },
                    SsDatasetClip { id: Some("drop-1".into()), label: "pause".into(), samples: synthetic_word_samples(0, 0.2, "right"), loc: None, session: None },
                ],
            }],
            words: BTreeMap::new(),
            exclude: vec!["drop-1".into()],
        };
        let ingested = takes_of(&ds_in, "none").unwrap();
        assert_eq!(ingested.takes.len(), 1);
        assert_eq!(ingested.takes[0].loc, "right");
        assert_eq!(ingested.words.get("pause").map(String::as_str), Some("pause now"));

        let labels = ["pause", "resume", "stop"];
        let mut takes = Vec::new();
        for (wi, &lbl) in labels.iter().enumerate() {
            for s in 0..4 {
                let loc = if s % 2 == 0 { "left" } else { "right" };
                takes.push(LabeledTake {
                    label: lbl.into(),
                    loc: loc.into(),
                    session: Some(format!("sess_{}", s % 2)),
                    samples: synthetic_word_samples(wi, s as f64 * 0.04, loc),
                });
            }
        }
        let mut words = BTreeMap::new();
        for &l in &labels {
            words.insert(l.into(), l.into());
        }
        let model = train_dtw_knn(&takes, opts.clone(), words, settings.clone()).unwrap();
        let pred = model
            .read(&synthetic_word_samples(1, 0.02, "left"), "left")
            .unwrap();
        assert!(pred.accepted && pred.label == "resume");

        // per_session breakdown present when protocol == "session"
        let cv = cross_validate(&takes, &opts, "session", &settings, None).unwrap();
        let summary = summarize_eval(&cv, "session", &settings);
        assert_eq!(summary.accuracy, 1.0);
        let ps = summary.per_session.expect("per_session breakdown required");
        assert_eq!(ps.len(), 2);
        assert_eq!(ps["sess_0"].accuracy, 1.0);

        // permutation_test respects permutations.max cap
        assert!(permutation_test(&takes, &opts, "take", 1.0, 5000, 1, &settings).is_err());
        let perm = permutation_test(&takes, &opts, "take", summary.accuracy, 10, 42, &settings).unwrap();
        assert!(perm.p_value <= 0.25);

        // Hostile FFI / OOM / OOB guards
        let mut oom_st = MotionSettingsConfig::default();
        oom_st.max_clip_seconds = 1e9;
        assert!(oom_st.validate().is_err());

        let mut bad_pol = TrainingPolicyConfig::default();
        bad_pol.storage.session_log_filename = "../escape.jsonl".into();
        assert!(bad_pol.validate().is_err());

        // Mismatched query length rejected cleanly (no OOB panic!)
        assert!(model.classify_interleaved(&[0.0_f32; 5]).is_err());
        // Mismatched norm.mean / norm.std rejected cleanly!
        let bad_norm = NormStats { mean: vec![0.0], std: vec![1.0] };
        assert!(DtwKnnModel::new(opts, bad_norm, vec![], BTreeMap::new(), settings).is_err());
    }

    #[test]
    fn mixed_session_state_machine_jsonl_and_ffi_safety() {
        let policy = TrainingPolicyConfig::default();
        let dir = std::env::temp_dir().join(format!(
            "silent_speech_test_{}",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));

        let mut fsm = MixedSessionStateMachine::new("sess-01", &policy).unwrap();
        fsm.record_turn(SessionTurn {
            mode: "aloud".into(),
            text: Some("open notes".into()),
            label: None,
            confidence: Some(0.99),
            ts_ms: Some(100.0),
            extra: BTreeMap::new(),
        })
        .unwrap();
        fsm.record_turn(SessionTurn {
            mode: "silent".into(),
            text: Some("pause".into()),
            label: Some("pause".into()),
            confidence: Some(0.91),
            ts_ms: Some(500.0),
            extra: BTreeMap::new(),
        })
        .unwrap();
        let row = fsm.finalize_and_persist(&dir, &policy).unwrap();
        assert!(row.aloud_to_silent_order);

        let persisted = read_mixed_session_rows(&dir, &policy).unwrap();
        assert_eq!(persisted.len(), 1);
        let _ = fs::remove_dir_all(&dir);

        unsafe {
            let p = silent_speech_classify_dtw_json(std::ptr::null());
            let v: Value = serde_json::from_str(CStr::from_ptr(p).to_str().unwrap()).unwrap();
            silent_speech_free_string(p);
            assert_eq!(v["ok"], false);
        }
    }
}
