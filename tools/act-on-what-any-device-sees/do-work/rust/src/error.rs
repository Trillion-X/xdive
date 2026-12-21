//! Pattern 1: Structured Error Taxonomy for `device-vision-engine`.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum VisionEngineError {
    InvalidConfig { field: String, detail: String },
    InvalidInput { field: String, detail: String },
    InvalidStateTransition { from: String, to: String, reason: String },
    NoSafeCameraAvailable { detail: String },
    CalibrationError { detail: String },
    UnsafePayloadRejected { detail: String },
    HashMismatch { expected: String, actual: String },
    LinearAlgebraError { detail: String },
    IoError { path: String, detail: String },
    SerializationError { detail: String },
    Cancelled { detail: String },
    DeviceHookError { detail: String },
}

impl VisionEngineError {
    pub fn code_string(&self) -> &'static str {
        match self {
            Self::InvalidConfig { .. } => "VISION_INVALID_CONFIG",
            Self::InvalidInput { .. } => "VISION_INVALID_INPUT",
            Self::InvalidStateTransition { .. } => "VISION_INVALID_STATE_TRANSITION",
            Self::NoSafeCameraAvailable { .. } => "VISION_NO_SAFE_CAMERA",
            Self::CalibrationError { .. } => "VISION_CALIBRATION_ERROR",
            Self::UnsafePayloadRejected { .. } => "VISION_UNSAFE_PAYLOAD_REJECTED",
            Self::HashMismatch { .. } => "VISION_MODEL_HASH_MISMATCH",
            Self::LinearAlgebraError { .. } => "VISION_LINEAR_ALGEBRA_ERROR",
            Self::IoError { .. } => "VISION_IO_ERROR",
            Self::SerializationError { .. } => "VISION_SERIALIZATION_ERROR",
            Self::Cancelled { .. } => "VISION_CANCELLED",
            Self::DeviceHookError { .. } => "VISION_DEVICE_HOOK_ERROR",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(
            self,
            Self::NoSafeCameraAvailable { .. }
                | Self::IoError { .. }
                | Self::Cancelled { .. }
                | Self::DeviceHookError { .. }
        )
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self,
            Self::InvalidConfig { .. }
                | Self::UnsafePayloadRejected { .. }
                | Self::HashMismatch { .. }
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::InvalidConfig { .. } => {
                "Validate read-data/camera-bus.json and read-data/settings.json bounds."
            }
            Self::InvalidInput { .. } => {
                "Ensure all landmarks, matrices, timestamps, and pixel values are finite and properly sized."
            }
            Self::InvalidStateTransition { .. } => {
                "Follow camera bus or session lifecycle transitions."
            }
            Self::NoSafeCameraAvailable { .. } => {
                "Connect a non-excluded camera (OBS/Sony/Cam Link/Elgato virtual cameras are excluded by DATA)."
            }
            Self::CalibrationError { .. } => {
                "Provide at least 4 independent calibration target groups with finite gaze samples."
            }
            Self::UnsafePayloadRejected { .. } => {
                "Use strict JSON calibration files only; pickle/binary files are permanently banned."
            }
            Self::HashMismatch { .. } => {
                "Re-download the model file and verify its BLAKE3 matches read-data/settings.json."
            }
            Self::LinearAlgebraError { .. } => {
                "Increase regularization alpha or supply non-degenerate calibration target positions."
            }
            Self::IoError { .. } => {
                "Check file path permissions and available disk space."
            }
            Self::SerializationError { .. } => {
                "Provide valid UTF-8 JSON matching the documented schema."
            }
            Self::Cancelled { .. } => {
                "Calibration or vision operation was cancelled by caller; retry when ready."
            }
            Self::DeviceHookError { .. } => {
                "Verify camera hardware permissions and native device adapter hook."
            }
        }
    }
}

impl fmt::Display for VisionEngineError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfig { field, detail } => {
                write!(f, "[{}] invalid config '{}': {}", self.code_string(), field, detail)
            }
            Self::InvalidInput { field, detail } => {
                write!(f, "[{}] invalid input '{}': {}", self.code_string(), field, detail)
            }
            Self::InvalidStateTransition { from, to, reason } => {
                write!(f, "[{}] invalid transition {} -> {}: {}", self.code_string(), from, to, reason)
            }
            Self::NoSafeCameraAvailable { detail } => {
                write!(f, "[{}] no safe camera available: {}", self.code_string(), detail)
            }
            Self::CalibrationError { detail } => {
                write!(f, "[{}] calibration error: {}", self.code_string(), detail)
            }
            Self::UnsafePayloadRejected { detail } => {
                write!(f, "[{}] unsafe payload rejected: {}", self.code_string(), detail)
            }
            Self::HashMismatch { expected, actual } => {
                write!(f, "[{}] BLAKE3 mismatch: expected {expected}, got {actual}", self.code_string())
            }
            Self::LinearAlgebraError { detail } => {
                write!(f, "[{}] linear algebra error: {}", self.code_string(), detail)
            }
            Self::IoError { path, detail } => {
                write!(f, "[{}] io error at '{}': {}", self.code_string(), path, detail)
            }
            Self::SerializationError { detail } => {
                write!(f, "[{}] serialization error: {}", self.code_string(), detail)
            }
            Self::Cancelled { detail } => {
                write!(f, "[{}] cancelled: {}", self.code_string(), detail)
            }
            Self::DeviceHookError { detail } => {
                write!(f, "[{}] device hook error: {}", self.code_string(), detail)
            }
        }
    }
}

impl std::error::Error for VisionEngineError {}

pub fn check_finite(v: f64, field: &str) -> Result<f64, VisionEngineError> {
    if !v.is_finite() {
        return Err(VisionEngineError::InvalidInput {
            field: field.into(),
            detail: format!("non-finite float: {v}"),
        });
    }
    Ok(v)
}
