//! Pattern 1: Structured Error Taxonomy for `gate-telemetry-by-privacy`.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PrivacyGateErrorCode {
    // 1xxx: Configuration & Ingress Guards
    InvalidConfig,
    NonFiniteValue,
    InvalidDimensions,
    InvalidImageData,
    InvalidRedactionPattern,

    // 2xxx: Frame Privacy Enforcement (fail-closed)
    FrameLeakDetected,
    UnknownSizeHeldTooLong,
    GuardTripped,

    // 3xxx: Telemetry JSONL & Rotation
    NotRegularFile,
    InvalidUtf8Record,
    InvalidJsonRecord,
    MissingEventType,
    IoError,
    SerializationError,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PrivacyGateError {
    pub code: PrivacyGateErrorCode,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<usize>,
    #[serde(default)]
    pub unterminated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<serde_json::Value>,
}

impl PrivacyGateError {
    pub fn new(code: PrivacyGateErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            line: None,
            unterminated: false,
            context: None,
        }
    }

    pub fn run_record(
        code: PrivacyGateErrorCode,
        line: usize,
        message: impl Into<String>,
        unterminated: bool,
    ) -> Self {
        Self {
            code,
            message: format!("line {line}: {}", message.into()),
            line: Some(line),
            unterminated,
            context: None,
        }
    }

    pub fn with_context(mut self, ctx: serde_json::Value) -> Self {
        self.context = Some(ctx);
        self
    }

    pub fn code_string(&self) -> &'static str {
        match self.code {
            PrivacyGateErrorCode::InvalidConfig => "E1001",
            PrivacyGateErrorCode::NonFiniteValue => "E1002",
            PrivacyGateErrorCode::InvalidDimensions => "E1003",
            PrivacyGateErrorCode::InvalidImageData => "E1004",
            PrivacyGateErrorCode::InvalidRedactionPattern => "E1005",

            PrivacyGateErrorCode::FrameLeakDetected => "E2001",
            PrivacyGateErrorCode::UnknownSizeHeldTooLong => "E2002",
            PrivacyGateErrorCode::GuardTripped => "E2003",

            PrivacyGateErrorCode::NotRegularFile => "E3001",
            PrivacyGateErrorCode::InvalidUtf8Record => "E3002",
            PrivacyGateErrorCode::InvalidJsonRecord => "E3003",
            PrivacyGateErrorCode::MissingEventType => "E3004",
            PrivacyGateErrorCode::IoError => "E3005",
            PrivacyGateErrorCode::SerializationError => "E3006",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(self.code, PrivacyGateErrorCode::IoError)
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self.code,
            PrivacyGateErrorCode::InvalidConfig
                | PrivacyGateErrorCode::FrameLeakDetected
                | PrivacyGateErrorCode::UnknownSizeHeldTooLong
                | PrivacyGateErrorCode::GuardTripped
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self.code {
            PrivacyGateErrorCode::InvalidConfig => "Fix PrivacyGateConfig/TelemetryConfig bounds and re-validate",
            PrivacyGateErrorCode::NonFiniteValue => "Provide finite floating-point thresholds/timestamps",
            PrivacyGateErrorCode::InvalidDimensions => "Supply strictly positive frame dimensions and valid rects",
            PrivacyGateErrorCode::InvalidImageData => "Supply valid JPEG or matching grayscale pixel bytes",
            PrivacyGateErrorCode::InvalidRedactionPattern => "Fix regex syntax in custom redaction rule",
            PrivacyGateErrorCode::FrameLeakDetected => "Halt capture immediately and re-verify target app window mask",
            PrivacyGateErrorCode::UnknownSizeHeldTooLong => "Learn window rectangles for the captured frame dimensions",
            PrivacyGateErrorCode::GuardTripped => "Reset FrameGuard only after verifying capture scoping is intact",
            PrivacyGateErrorCode::NotRegularFile => "Point read_run at a regular JSONL run file",
            PrivacyGateErrorCode::InvalidUtf8Record => "Check for truncated or corrupted final JSONL line",
            PrivacyGateErrorCode::InvalidJsonRecord => "Repair or truncate interrupted final JSONL record",
            PrivacyGateErrorCode::MissingEventType => "Ensure every JSONL record is an object containing string 'type'",
            PrivacyGateErrorCode::IoError => "Check directory permissions (0700/0600) and disk space",
            PrivacyGateErrorCode::SerializationError => "Ensure telemetry payload fields are JSON-serializable",
        }
    }

    pub fn to_json_value(&self) -> serde_json::Value {
        serde_json::json!({
            "error": true,
            "code": self.code_string(),
            "message": self.message,
            "line": self.line,
            "unterminated": self.unterminated,
            "remediation": self.remediation(),
            "retryable": self.is_retryable(),
            "fatal": self.is_fatal(),
            "context": self.context,
        })
    }
}

impl fmt::Display for PrivacyGateError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}] {}", self.code_string(), self.message)
    }
}

impl std::error::Error for PrivacyGateError {}
