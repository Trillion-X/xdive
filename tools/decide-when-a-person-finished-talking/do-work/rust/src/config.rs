//! Pattern 5: Open-DATA configuration structs + `validate()` for
//! `read-data/turn-detectors.json` and `read-data/sfx-hearing.json`.

use crate::errors::{Result, TurnDetectorError, TurnDetectorErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::path::{Path, PathBuf};

/// Locate a `read-data/<filename>` file at runtime without embedding build-machine paths.
fn resolve_read_data_file(filename: &str) -> Option<PathBuf> {
    if let Some(manifest_dir) = std::env::var_os("CARGO_MANIFEST_DIR").map(PathBuf::from) {
        let p = manifest_dir
            .join("..")
            .join("..")
            .join("read-data")
            .join(filename);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(parent) = exe.parent() {
            let direct = parent.join("read-data").join(filename);
            if direct.is_file() {
                return Some(direct);
            }
            let resources = parent
                .join("..")
                .join("Resources")
                .join("read-data")
                .join(filename);
            if resources.is_file() {
                return Some(resources);
            }
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        let p = cwd.join("read-data").join(filename);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

pub const DEFAULT_TURN_DETECTORS_JSON: &str =
    include_str!("../../../read-data/turn-detectors.json");

pub const DEFAULT_SFX_HEARING_JSON: &str = r#"{
  "schema_version": 1,
  "what_this_is": "Open BUDAG DATA for V72-8 SFX hearing row beside the turn gate and edit-recipe SFX cues. Lists both the optional Apache-2.0 neural route and the zero-GPU deterministic DSP transient detector used on CPU.",
  "model_route": {
    "route_id": "hearing:sfx:transient-detector",
    "optional_neural_candidate": {
      "license": "Apache-2.0",
      "quantized_size_gb": 1.13,
      "auto_download": false
    },
    "active_backend": "deterministic_dsp_cpu"
  },
  "audio": {
    "sample_rate_hz": 16000,
    "frame_ms": 20,
    "onset_rms_floor": 0.12,
    "onset_ratio_over_baseline": 3.5,
    "min_event_gap_ms": 180,
    "hand_mark_tolerance_ms": 60.0,
    "speed_budget_ms": 1.0
  },
  "classes": [
    {
      "kind": "bonk",
      "zcr_min": 0.04,
      "zcr_max": 0.18,
      "peak_crest_min": 1.2,
      "default_cue_gain_db": -3.0
    },
    {
      "kind": "thud",
      "zcr_min": 0.0,
      "zcr_max": 0.04,
      "peak_crest_min": 1.1,
      "default_cue_gain_db": -2.0
    },
    {
      "kind": "clap",
      "zcr_min": 0.18,
      "zcr_max": 0.55,
      "peak_crest_min": 1.3,
      "default_cue_gain_db": -4.0
    },
    {
      "kind": "chime",
      "zcr_min": 0.55,
      "zcr_max": 1.0,
      "peak_crest_min": 1.1,
      "default_cue_gain_db": -5.0
    }
  ],
  "edit_recipe_cue": {
    "track": "sfx",
    "default_duration_ms": 220,
    "provenance_tool": "tool:decide-when-a-person-finished-talking/sfx-detector"
  }
}"#;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProsodicWeights {
    #[serde(default = "default_bias")]
    pub bias: f64,
    #[serde(default = "default_trailing_quiet")]
    pub trailing_quiet: f64,
    #[serde(default = "default_energy_fall")]
    pub energy_fall: f64,
    #[serde(default = "default_zcr_drop")]
    pub zcr_drop: f64,
    #[serde(default = "default_duration_bonus")]
    pub duration_bonus: f64,
}

fn default_bias() -> f64 { -1.35 }
fn default_trailing_quiet() -> f64 { 2.1 }
fn default_energy_fall() -> f64 { 1.15 }
fn default_zcr_drop() -> f64 { 0.45 }
fn default_duration_bonus() -> f64 { 0.4 }

impl Default for ProsodicWeights {
    fn default() -> Self {
        Self {
            bias: default_bias(),
            trailing_quiet: default_trailing_quiet(),
            energy_fall: default_energy_fall(),
            zcr_drop: default_zcr_drop(),
            duration_bonus: default_duration_bonus(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProsodicFallbackConfig {
    #[serde(default = "default_frame_ms")]
    pub frame_ms: u32,
    #[serde(default = "default_speech_rms_floor")]
    pub speech_rms_floor: f64,
    #[serde(default = "default_quiet_rms_ceiling")]
    pub quiet_rms_ceiling: f64,
    #[serde(default = "default_min_speech_ms")]
    pub min_speech_ms: f64,
    #[serde(default = "default_target_quiet_ms")]
    pub target_quiet_ms: f64,
    #[serde(default = "default_terminal_window_ms")]
    pub terminal_window_ms: f64,
    #[serde(default)]
    pub weights: ProsodicWeights,
}

fn default_frame_ms() -> u32 { 10 }
fn default_speech_rms_floor() -> f64 { 0.015 }
fn default_quiet_rms_ceiling() -> f64 { 0.008 }
fn default_min_speech_ms() -> f64 { 160.0 }
fn default_target_quiet_ms() -> f64 { 200.0 }
fn default_terminal_window_ms() -> f64 { 240.0 }

impl Default for ProsodicFallbackConfig {
    fn default() -> Self {
        Self {
            frame_ms: default_frame_ms(),
            speech_rms_floor: default_speech_rms_floor(),
            quiet_rms_ceiling: default_quiet_rms_ceiling(),
            min_speech_ms: default_min_speech_ms(),
            target_quiet_ms: default_target_quiet_ms(),
            terminal_window_ms: default_terminal_window_ms(),
            weights: ProsodicWeights::default(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SmartTurnConfig {
    pub model: String,
    pub file: String,
    #[serde(default)]
    pub revision: String,
    #[serde(default)]
    pub sha256: String,
    #[serde(default)]
    pub license: String,
    pub rate: u32,
    pub seconds: f64,
    pub finished_above: f64,
    #[serde(default = "default_ask_points")]
    pub ask_after_quiet_ms: Vec<u32>,
    #[serde(default = "default_ask_floor")]
    pub ask_floor_ms: u32,
    #[serde(default = "default_hangover")]
    pub default_hangover_ms: u32,
    #[serde(default = "default_threads")]
    pub onnx_threads: u32,
    #[serde(default)]
    pub fallback: ProsodicFallbackConfig,
}

fn default_ask_points() -> Vec<u32> { vec![200] }
fn default_ask_floor() -> u32 { 200 }
fn default_hangover() -> u32 { 800 }
fn default_threads() -> u32 { 1 }

impl SmartTurnConfig {
    pub fn validate(&self) -> Result<()> {
        if self.model.trim().is_empty() || self.file.trim().is_empty() {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "empty_smart_turn_model",
                "smart_turn.model and smart_turn.file must be non-empty",
            ));
        }
        if self.rate == 0 || !self.seconds.is_finite() || self.seconds <= 0.0 {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "invalid_smart_turn_window",
                "smart_turn.rate must be > 0 and seconds must be finite > 0",
            ));
        }
        if !self.finished_above.is_finite()
            || self.finished_above < 0.0
            || self.finished_above > 1.0
        {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "invalid_threshold",
                "smart_turn.finished_above must be in [0.0, 1.0]",
            ));
        }
        if self.fallback.frame_ms == 0 || !self.fallback.target_quiet_ms.is_finite() || self.fallback.target_quiet_ms <= 0.0 {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "invalid_fallback_params",
                "smart_turn.fallback frame_ms and target_quiet_ms must be > 0",
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EarlybirdConfig {
    pub model: String,
    #[serde(default)]
    pub file: String,
    #[serde(default)]
    pub revision: String,
    #[serde(default)]
    pub sha256: String,
    #[serde(default)]
    pub license: String,
    #[serde(default = "default_required_files")]
    pub required_files: Vec<String>,
    pub rate: u32,
    #[serde(default = "default_chunk_ms")]
    pub chunk_ms: u32,
    #[serde(default = "default_chunk_samples")]
    pub chunk_samples: usize,
    #[serde(default = "default_guess_words")]
    pub guess_words: usize,
    #[serde(default = "default_commit_conf")]
    pub commit_confidence_threshold: f64,
    #[serde(default = "default_min_words")]
    pub min_words_to_commit: usize,
    #[serde(default = "default_stable_steps")]
    pub stable_steps_to_commit: usize,
    #[serde(default = "default_lead_ms")]
    pub predictive_lead_ms: u32,
    #[serde(default = "default_threads")]
    pub threads: u32,
    #[serde(default = "default_tok_per_s")]
    pub tok_per_s: f64,
    #[serde(default = "default_min_s")]
    pub min_s: f64,
}

fn default_required_files() -> Vec<String> { vec!["earlybird.safetensors".into()] }
fn default_chunk_ms() -> u32 { 80 }
fn default_chunk_samples() -> usize { 1280 }
fn default_guess_words() -> usize { 2 }
fn default_commit_conf() -> f64 { 0.78 }
fn default_min_words() -> usize { 1 }
fn default_stable_steps() -> usize { 2 }
fn default_lead_ms() -> u32 { 90 }
fn default_tok_per_s() -> f64 { 6.5 }
fn default_min_s() -> f64 { 0.24 }

impl EarlybirdConfig {
    pub fn validate(&self) -> Result<()> {
        if self.model.trim().is_empty() {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "empty_earlybird_model",
                "earlybird.model must be non-empty",
            ));
        }
        if self.rate == 0 || self.chunk_ms == 0 || self.chunk_samples == 0 {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "invalid_earlybird_chunk",
                "earlybird rate, chunk_ms, and chunk_samples must be > 0",
            ));
        }
        if !self.commit_confidence_threshold.is_finite()
            || self.commit_confidence_threshold < 0.0
            || self.commit_confidence_threshold > 1.0
        {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "invalid_commit_threshold",
                "commit_confidence_threshold must be in [0.0, 1.0]",
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnDetectorsConfig {
    pub schema_version: u32,
    #[serde(default)]
    pub about: String,
    pub smart_turn: SmartTurnConfig,
    pub earlybird: EarlybirdConfig,
}

impl TurnDetectorsConfig {
    pub fn default_config() -> Result<Self> {
        let cfg: Self = serde_json::from_str(DEFAULT_TURN_DETECTORS_JSON).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigParseError,
                "config_parse_error",
                format!("failed to parse embedded turn-detectors.json: {e}"),
            )
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn from_file(path: impl AsRef<Path>) -> Result<Self> {
        let p = path.as_ref();
        let raw = fs::read_to_string(p).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigIoError,
                "config_io_error",
                format!("failed to read {}: {e}", p.display()),
            )
        })?;
        let cfg: Self = serde_json::from_str(&raw).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigParseError,
                "config_parse_error",
                format!("invalid JSON in {}: {e}", p.display()),
            )
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn load_default_or_path(path: Option<&Path>) -> Result<Self> {
        if let Some(p) = path {
            return Self::from_file(p);
        }
        if let Some(relative) = resolve_read_data_file("turn-detectors.json") {
            return Self::from_file(&relative);
        }
        Self::default_config()
    }

    pub fn validate(&self) -> Result<()> {
        if self.schema_version == 0 {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "invalid_schema_version",
                "schema_version must be >= 1",
            ));
        }
        self.smart_turn.validate()?;
        self.earlybird.validate()?;
        Ok(())
    }
}

/// Deep-merge JSON override onto a base JSON object (`smart_turn._deep_merge` parity).
pub fn deep_merge_json(base: &Value, overlay: &Value) -> Value {
    match (base, overlay) {
        (Value::Object(b), Value::Object(o)) => {
            let mut merged = b.clone();
            for (k, v) in o {
                let next = match merged.get(k) {
                    Some(existing) => deep_merge_json(existing, v),
                    None => v.clone(),
                };
                merged.insert(k.clone(), next);
            }
            Value::Object(merged)
        }
        (_, over) => over.clone(),
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SfxModelRouteConfig {
    pub route_id: String,
    #[serde(default)]
    pub active_backend: String,
    #[serde(default)]
    pub optional_neural_candidate: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SfxAudioConfig {
    pub sample_rate_hz: u32,
    pub frame_ms: f64,
    pub onset_rms_floor: f64,
    pub onset_ratio_over_baseline: f64,
    pub min_event_gap_ms: f64,
    pub hand_mark_tolerance_ms: f64,
    #[serde(default = "default_speed_budget")]
    pub speed_budget_ms: f64,
}

fn default_speed_budget() -> f64 { 1.0 }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SfxClassSpec {
    /// Open-DATA sound effect kind string (Pattern 81 — zero closed enum).
    pub kind: String,
    pub zcr_min: f64,
    pub zcr_max: f64,
    pub peak_crest_min: f64,
    pub default_cue_gain_db: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EditRecipeCueConfig {
    pub track: String,
    pub default_duration_ms: u32,
    pub provenance_tool: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SfxHearingConfig {
    pub schema_version: u32,
    #[serde(default)]
    pub what_this_is: String,
    pub model_route: SfxModelRouteConfig,
    pub audio: SfxAudioConfig,
    pub classes: Vec<SfxClassSpec>,
    pub edit_recipe_cue: EditRecipeCueConfig,
}

impl SfxHearingConfig {
    pub fn default_config() -> Result<Self> {
        let cfg: Self = serde_json::from_str(DEFAULT_SFX_HEARING_JSON).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigParseError,
                "config_parse_error",
                format!("failed to parse embedded sfx-hearing.json: {e}"),
            )
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn from_file(path: impl AsRef<Path>) -> Result<Self> {
        let p = path.as_ref();
        let raw = fs::read_to_string(p).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigIoError,
                "config_io_error",
                format!("failed to read {}: {e}", p.display()),
            )
        })?;
        let cfg: Self = serde_json::from_str(&raw).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigParseError,
                "config_parse_error",
                format!("invalid JSON in {}: {e}", p.display()),
            )
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn load_default_or_path(path: Option<&Path>) -> Result<Self> {
        if let Some(p) = path {
            return Self::from_file(p);
        }
        if let Some(relative) = resolve_read_data_file("sfx-hearing.json") {
            return Self::from_file(&relative);
        }
        Self::default_config()
    }

    pub fn validate(&self) -> Result<()> {
        if self.schema_version == 0 || self.classes.is_empty() {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "invalid_sfx_config",
                "sfx-hearing schema_version must be >= 1 and classes must not be empty",
            ));
        }
        if self.audio.sample_rate_hz == 0
            || !self.audio.frame_ms.is_finite()
            || self.audio.frame_ms <= 0.0
            || !self.audio.onset_rms_floor.is_finite()
            || !self.audio.onset_ratio_over_baseline.is_finite()
        {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::ConfigValidationError,
                "invalid_sfx_audio_params",
                "sfx audio parameters must be finite and positive",
            ));
        }
        Ok(())
    }
}
