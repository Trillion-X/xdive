//! Pattern 1: Structured Error Taxonomy for `turn-detector`.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnDetectorErrorCode {
    // 1xxx: Configuration & DATA Policy
    ConfigIoError,
    ConfigParseError,
    ConfigValidationError,

    // 2xxx: Model Cache & Pluggable Runner
    TurnModelMissing,
    EarlybirdModelMissing,
    RunnerInferenceFailed,
    IncompleteTurnEntry,

    // 3xxx: Audio / DSP / Integrity Guards
    InvalidSampleRate,
    InvalidAudioData,
    InvalidWindowParameter,

    // 4xxx: WAV / SFX / Recipe Provenance
    WavIoError,
    WavFormatUnsupported,
    RecipeWriteError,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnDetectorError {
    pub code: TurnDetectorErrorCode,
    pub policy_code: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remediation: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<Value>,
}

impl TurnDetectorError {
    pub fn new(
        code: TurnDetectorErrorCode,
        policy_code: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            code,
            policy_code: policy_code.into(),
            message: message.into(),
            remediation: Some(default_remediation(code).to_string()),
            context: None,
        }
    }

    pub fn with_context(mut self, context: Value) -> Self {
        self.context = Some(context);
        self
    }

    pub fn code_string(&self) -> &'static str {
        match self.code {
            TurnDetectorErrorCode::ConfigIoError => "E1001",
            TurnDetectorErrorCode::ConfigParseError => "E1002",
            TurnDetectorErrorCode::ConfigValidationError => "E1003",
            TurnDetectorErrorCode::TurnModelMissing => "E2001",
            TurnDetectorErrorCode::EarlybirdModelMissing => "E2002",
            TurnDetectorErrorCode::RunnerInferenceFailed => "E2003",
            TurnDetectorErrorCode::IncompleteTurnEntry => "E2004",
            TurnDetectorErrorCode::InvalidSampleRate => "E3001",
            TurnDetectorErrorCode::InvalidAudioData => "E3002",
            TurnDetectorErrorCode::InvalidWindowParameter => "E3003",
            TurnDetectorErrorCode::WavIoError => "E4001",
            TurnDetectorErrorCode::WavFormatUnsupported => "E4002",
            TurnDetectorErrorCode::RecipeWriteError => "E4003",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(
            self.code,
            TurnDetectorErrorCode::ConfigIoError
                | TurnDetectorErrorCode::RunnerInferenceFailed
                | TurnDetectorErrorCode::WavIoError
                | TurnDetectorErrorCode::RecipeWriteError
        )
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self.code,
            TurnDetectorErrorCode::ConfigValidationError
                | TurnDetectorErrorCode::IncompleteTurnEntry
                | TurnDetectorErrorCode::InvalidSampleRate
                | TurnDetectorErrorCode::WavFormatUnsupported
        )
    }

    pub fn remediation(&self) -> Option<&str> {
        self.remediation.as_deref()
    }
}

fn default_remediation(code: TurnDetectorErrorCode) -> &'static str {
    match code {
        TurnDetectorErrorCode::ConfigIoError => "Verify read-data JSON file path and permissions.",
        TurnDetectorErrorCode::ConfigParseError => "Fix malformed JSON in turn-detectors or sfx-hearing DATA file.",
        TurnDetectorErrorCode::ConfigValidationError => "Fix out-of-range sample rates, thresholds, or empty class specs in DATA.",
        TurnDetectorErrorCode::TurnModelMissing => "Cache Smart Turn ONNX locally in HF_HUB_CACHE or enable allow_fallback=true.",
        TurnDetectorErrorCode::EarlybirdModelMissing => "Cache Earlybird-29M locally in HF_HUB_CACHE or supply a runner / allow_fallback=true.",
        TurnDetectorErrorCode::RunnerInferenceFailed => "Inspect ONNX/streaming runner health or fall back to deterministic prosodic scoring.",
        TurnDetectorErrorCode::IncompleteTurnEntry => "Provide rate, seconds, finished_above, ask_after_quiet_ms, model, file, and revision.",
        TurnDetectorErrorCode::InvalidSampleRate => "Provide a positive sample rate in Hz (e.g., 16000 or 24000).",
        TurnDetectorErrorCode::InvalidAudioData => "Ensure audio samples are finite floats or valid little-endian PCM16 bytes.",
        TurnDetectorErrorCode::InvalidWindowParameter => "Provide a finite, non-negative window duration.",
        TurnDetectorErrorCode::WavIoError => "Verify WAV source file exists and is readable.",
        TurnDetectorErrorCode::WavFormatUnsupported => "Supply a standard uncompressed 16-bit PCM RIFF WAV file.",
        TurnDetectorErrorCode::RecipeWriteError => "Check output directory permissions for edit-recipe JSON and .made-from.json.",
    }
}

impl fmt::Display for TurnDetectorError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}:{}] {}", self.code_string(), self.policy_code, self.message)
    }
}

impl std::error::Error for TurnDetectorError {}

pub type Result<T> = std::result::Result<T, TurnDetectorError>;
