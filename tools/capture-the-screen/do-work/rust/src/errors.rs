//! Pattern 1: Structured Error Taxonomy for `capture-the-screen`.
//!
//! Machine-readable error codes (`E1xxx`..`E5xxx`), retryability/fatality classification,
//! actionable remediation hints, and structured JSON serialization.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CaptureErrorCode {
    // 1xxx: Configuration & Ingress Data Integrity Guards (Pattern 5 & Pattern 12)
    InvalidConfig,
    NonFiniteValue,
    InvalidDimensions,
    PixelBufferMismatch,
    InvalidRange,

    // 2xxx: Camera Read Source & Perspective Quad Validation
    UnsupportedSourceKind,
    QuadRequired,
    InvalidQuadCornerCount,
    QuadOutOfBounds,
    QuadZeroArea,
    QuadNonConvex,

    // 3xxx: Display Surfaces, Virtual Screen Geometry & Cross-Screen Routing
    UnsupportedSurfaceClass,
    UnknownTaskKind,
    UnknownVerb,
    UnknownSurface,
    UnknownCamera,
    SurfaceUnreachable,
    InvalidActorKind,
    InvalidItemKind,
    InvalidRect,
    PlacementNotFound,
    NoActiveDisplay,

    // 4xxx: Ring Buffer & Policy Resolution
    UnknownResolutionMode,
    MissingTier,
    InvalidRetryAttempt,
    RamBudgetExceeded,

    // 5xxx: Persistence & Serialization
    IoError,
    SerializationError,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CaptureError {
    pub code: CaptureErrorCode,
    pub reason_key: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<serde_json::Value>,
}

impl CaptureError {
    pub fn new(
        code: CaptureErrorCode,
        reason_key: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            code,
            reason_key: reason_key.into(),
            message: message.into(),
            context: None,
        }
    }

    pub fn with_context(mut self, ctx: serde_json::Value) -> Self {
        self.context = Some(ctx);
        self
    }

    /// Stable machine-readable error code string (SSOT).
    pub fn code_string(&self) -> &'static str {
        match self.code {
            CaptureErrorCode::InvalidConfig => "E1001",
            CaptureErrorCode::NonFiniteValue => "E1002",
            CaptureErrorCode::InvalidDimensions => "E1003",
            CaptureErrorCode::PixelBufferMismatch => "E1004",
            CaptureErrorCode::InvalidRange => "E1005",

            CaptureErrorCode::UnsupportedSourceKind => "E2001",
            CaptureErrorCode::QuadRequired => "E2002",
            CaptureErrorCode::InvalidQuadCornerCount => "E2003",
            CaptureErrorCode::QuadOutOfBounds => "E2004",
            CaptureErrorCode::QuadZeroArea => "E2005",
            CaptureErrorCode::QuadNonConvex => "E2006",

            CaptureErrorCode::UnsupportedSurfaceClass => "E3001",
            CaptureErrorCode::UnknownTaskKind => "E3002",
            CaptureErrorCode::UnknownVerb => "E3003",
            CaptureErrorCode::UnknownSurface => "E3004",
            CaptureErrorCode::UnknownCamera => "E3005",
            CaptureErrorCode::SurfaceUnreachable => "E3006",
            CaptureErrorCode::InvalidActorKind => "E3007",
            CaptureErrorCode::InvalidItemKind => "E3008",
            CaptureErrorCode::InvalidRect => "E3009",
            CaptureErrorCode::PlacementNotFound => "E3010",
            CaptureErrorCode::NoActiveDisplay => "E3011",

            CaptureErrorCode::UnknownResolutionMode => "E4001",
            CaptureErrorCode::MissingTier => "E4002",
            CaptureErrorCode::InvalidRetryAttempt => "E4003",
            CaptureErrorCode::RamBudgetExceeded => "E4004",

            CaptureErrorCode::IoError => "E5001",
            CaptureErrorCode::SerializationError => "E5002",
        }
    }

    /// Whether retrying the operation may succeed without changing inputs.
    pub fn is_retryable(&self) -> bool {
        matches!(
            self.code,
            CaptureErrorCode::SurfaceUnreachable
                | CaptureErrorCode::NoActiveDisplay
                | CaptureErrorCode::IoError
        )
    }

    /// Whether the caller should abort the current pipeline rather than skip this item.
    pub fn is_fatal(&self) -> bool {
        matches!(
            self.code,
            CaptureErrorCode::InvalidConfig | CaptureErrorCode::MissingTier
        )
    }

    /// Actionable remediation hint for callers/UI.
    pub fn remediation(&self) -> &'static str {
        match self.code {
            CaptureErrorCode::InvalidConfig => {
                "Fix configuration values to satisfy declared bounds and re-validate"
            }
            CaptureErrorCode::NonFiniteValue => {
                "Provide finite numeric inputs (no NaN or Infinity)"
            }
            CaptureErrorCode::InvalidDimensions => {
                "Provide strictly positive frame or display dimensions within allowed bounds"
            }
            CaptureErrorCode::PixelBufferMismatch => {
                "Ensure pixel buffer length equals width * height for 8-bit grayscale frames"
            }
            CaptureErrorCode::InvalidRange => {
                "Ensure minimum bound is strictly less than maximum bound"
            }
            CaptureErrorCode::UnsupportedSourceKind => {
                "Register the source_kind in camera-read-sources.json or choose a configured kind"
            }
            CaptureErrorCode::QuadRequired => {
                "Provide a valid 4-corner normalized [0, 1] perspective quad for this source_kind"
            }
            CaptureErrorCode::InvalidQuadCornerCount => {
                "Supply exactly 4 ordered (x, y) corner points"
            }
            CaptureErrorCode::QuadOutOfBounds => {
                "Keep all perspective quad corners within normalized [0.0, 1.0] bounds"
            }
            CaptureErrorCode::QuadZeroArea => {
                "Provide a non-degenerate perspective quad with area >= 1e-4"
            }
            CaptureErrorCode::QuadNonConvex => {
                "Order the 4 quad corners clockwise or counter-clockwise without self-intersection"
            }
            CaptureErrorCode::UnsupportedSurfaceClass => {
                "Register the surface_class in display-surface-rows.json or choose an existing class"
            }
            CaptureErrorCode::UnknownTaskKind => {
                "Add task_kind to task_preferences in display-surface-rows.json"
            }
            CaptureErrorCode::UnknownVerb => {
                "Use a placement verb listed in supported_verbs of cross-screen-placement.json"
            }
            CaptureErrorCode::UnknownSurface => {
                "Register the target display surface before routing placements to it"
            }
            CaptureErrorCode::UnknownCamera => {
                "Register the camera source before pinning its feed"
            }
            CaptureErrorCode::SurfaceUnreachable => {
                "Bring the target display surface online or enable wake_capable"
            }
            CaptureErrorCode::InvalidActorKind => {
                "Use an actor_kind listed in allowed_actor_kinds"
            }
            CaptureErrorCode::InvalidItemKind => {
                "Use an item_kind listed in allowed_item_kinds"
            }
            CaptureErrorCode::InvalidRect => {
                "Keep normalized placement rect within [0, 1] with width/height >= min_normalized_size"
            }
            CaptureErrorCode::PlacementNotFound => {
                "Place the item first before moving or mirroring its placement_id"
            }
            CaptureErrorCode::NoActiveDisplay => {
                "Wake or unlock the screen so at least one display is active"
            }
            CaptureErrorCode::UnknownResolutionMode => {
                "Use a configured resolution tier or task alias from capture-policy.json"
            }
            CaptureErrorCode::MissingTier => {
                "Define the requested resolution tier in capture-policy.json"
            }
            CaptureErrorCode::InvalidRetryAttempt => {
                "Pass failed_attempt >= 1 when requesting a click-retry decision"
            }
            CaptureErrorCode::RamBudgetExceeded => {
                "Increase max_ram_bytes or reduce frame size/capacity in RingBufferConfig"
            }
            CaptureErrorCode::IoError => {
                "Verify filesystem permissions and available disk space, then retry"
            }
            CaptureErrorCode::SerializationError => {
                "Check JSON payload formatting and schema fields"
            }
        }
    }

    pub fn to_json_value(&self) -> serde_json::Value {
        serde_json::json!({
            "error": true,
            "code": self.code_string(),
            "reason_code": self.reason_key,
            "message": self.message,
            "remediation": self.remediation(),
            "retryable": self.is_retryable(),
            "fatal": self.is_fatal(),
            "context": self.context,
        })
    }
}

impl fmt::Display for CaptureError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "[{}:{}] {}", self.code_string(), self.reason_key, self.message)
    }
}

impl std::error::Error for CaptureError {}

/// Pattern 12: Ingress finite number guard.
#[inline]
pub fn require_finite(val: f64, name: &str) -> Result<f64, CaptureError> {
    if !val.is_finite() {
        return Err(CaptureError::new(
            CaptureErrorCode::NonFiniteValue,
            "non_finite_value",
            format!("{name} must be finite, got {val}"),
        ));
    }
    Ok(val)
}

/// Pattern 12: Ingress strictly-positive finite guard.
#[inline]
pub fn require_positive_finite(val: f64, name: &str) -> Result<f64, CaptureError> {
    if !val.is_finite() || val <= 0.0 {
        return Err(CaptureError::new(
            CaptureErrorCode::InvalidDimensions,
            "invalid_positive_value",
            format!("{name} must be finite and > 0, got {val}"),
        ));
    }
    Ok(val)
}
