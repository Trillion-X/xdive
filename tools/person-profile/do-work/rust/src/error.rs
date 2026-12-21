//! Pattern 1: Structured Error Taxonomy for `person-profile`.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", content = "detail")]
pub enum ProfileError {
    ForbiddenKey {
        key: String,
        path: String,
    },
    MaxDepthExceeded {
        limit: usize,
        path: String,
    },
    CycleDetected {
        chain: Vec<String>,
    },
    LayerNotFound {
        layer_id: String,
    },
    UnknownTimezone {
        timezone: String,
    },
    InvalidDatetime {
        value: String,
    },
    InvalidTimeOfDay {
        value: String,
    },
    InvalidDate {
        value: String,
    },
    InvalidWeekday {
        value: String,
    },
    InvalidConfig {
        reason: String,
    },
    InvalidBundle {
        reason: String,
    },
    DigestMismatch {
        expected: String,
        actual: String,
    },
    UnsupportedImportMode {
        mode: String,
    },
    NegativeActorCount {
        count: i64,
    },
    IoError {
        message: String,
    },
    JsonError {
        message: String,
    },
}

impl ProfileError {
    pub fn code_string(&self) -> &'static str {
        match self {
            Self::ForbiddenKey { .. } => "PROFILE_FORBIDDEN_KEY",
            Self::MaxDepthExceeded { .. } => "PROFILE_MAX_DEPTH_EXCEEDED",
            Self::CycleDetected { .. } => "PROFILE_INHERITANCE_CYCLE",
            Self::LayerNotFound { .. } => "PROFILE_LAYER_NOT_FOUND",
            Self::UnknownTimezone { .. } => "SCHEDULE_UNKNOWN_TIMEZONE",
            Self::InvalidDatetime { .. } => "SCHEDULE_INVALID_DATETIME",
            Self::InvalidTimeOfDay { .. } => "SCHEDULE_INVALID_TIME_OF_DAY",
            Self::InvalidDate { .. } => "SCHEDULE_INVALID_DATE",
            Self::InvalidWeekday { .. } => "SCHEDULE_INVALID_WEEKDAY",
            Self::InvalidConfig { .. } => "PROFILE_INVALID_CONFIG",
            Self::InvalidBundle { .. } => "PROFILE_INVALID_BUNDLE",
            Self::DigestMismatch { .. } => "PROFILE_DIGEST_MISMATCH",
            Self::UnsupportedImportMode { .. } => "PROFILE_UNSUPPORTED_IMPORT_MODE",
            Self::NegativeActorCount { .. } => "PROFILE_NEGATIVE_ACTOR_COUNT",
            Self::IoError { .. } => "PROFILE_IO_ERROR",
            Self::JsonError { .. } => "PROFILE_JSON_ERROR",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(self, Self::IoError { .. })
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self,
            Self::ForbiddenKey { .. }
                | Self::CycleDetected { .. }
                | Self::DigestMismatch { .. }
                | Self::InvalidConfig { .. }
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::ForbiddenKey { .. } => "Remove prototype/code-execution keys before submitting profile data.",
            Self::MaxDepthExceeded { .. } => "Flatten profile nesting below the configured max_nesting_depth.",
            Self::CycleDetected { .. } => "Break the circular reference in inheritance.extends so layers form a DAG.",
            Self::LayerNotFound { .. } => "Register the referenced base/profile/overlay ID in the store or starter packs.",
            Self::UnknownTimezone { .. } => "Use a valid IANA timezone identifier such as 'America/Chicago' or 'UTC'.",
            Self::InvalidDatetime { .. } => "Supply an RFC 3339 / ISO-8601 datetime string (e.g. '2026-12-20T15:30:00Z').",
            Self::InvalidTimeOfDay { .. } => "Supply a valid HH:MM or HH:MM:SS time string (00:00 through 24:00).",
            Self::InvalidDate { .. } => "Supply a valid YYYY-MM-DD ISO date string.",
            Self::InvalidWeekday { .. } => "Use weekday indices 0..6 (Mon..Sun) or names like 'mon', 'tue', 'wednesday'.",
            Self::InvalidConfig { .. } => "Fix out-of-range ProfileConfig parameters and re-run validate().",
            Self::InvalidBundle { .. } => "Provide a valid 'actor-profile-portable' JSON object with a 'facets' map.",
            Self::DigestMismatch { .. } => "Re-export the bundle or verify it was not modified in transit.",
            Self::UnsupportedImportMode { .. } => "Specify import mode 'merge' or 'replace'.",
            Self::NegativeActorCount { .. } => "Provide a non-negative active_actor_count (>= 0).",
            Self::IoError { .. } => "Verify file path existence and read permissions, then retry.",
            Self::JsonError { .. } => "Provide syntactically valid UTF-8 JSON.",
        }
    }
}

impl fmt::Display for ProfileError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ForbiddenKey { key, path } => {
                write!(f, "Forbidden key \"{key}\" refused in {path}")
            }
            Self::MaxDepthExceeded { limit, path } => {
                write!(f, "maximum nesting depth ({limit}) exceeded in {path}")
            }
            Self::CycleDetected { chain } => {
                write!(f, "profile inheritance cycle detected: {}", chain.join(" -> "))
            }
            Self::LayerNotFound { layer_id } => {
                write!(f, "profile or overlay not found: '{layer_id}'")
            }
            Self::UnknownTimezone { timezone } => {
                write!(f, "unknown timezone: '{timezone}'")
            }
            Self::InvalidDatetime { value } => {
                write!(f, "invalid ISO datetime: '{value}'")
            }
            Self::InvalidTimeOfDay { value } => {
                write!(f, "invalid HH:MM[:SS] time string: '{value}'")
            }
            Self::InvalidDate { value } => {
                write!(f, "invalid ISO date: '{value}'")
            }
            Self::InvalidWeekday { value } => {
                write!(f, "invalid weekday specifier: '{value}'")
            }
            Self::InvalidConfig { reason } => write!(f, "invalid config: {reason}"),
            Self::InvalidBundle { reason } => write!(f, "{reason}"),
            Self::DigestMismatch { expected, actual } => {
                write!(f, "portable bundle digest mismatch: expected {expected}, got '{actual}'")
            }
            Self::UnsupportedImportMode { mode } => {
                write!(f, "unsupported import mode: '{mode}'; use 'merge' or 'replace'")
            }
            Self::NegativeActorCount { count } => {
                write!(f, "active_actor_count must be >= 0 (got {count})")
            }
            Self::IoError { message } => write!(f, "I/O error: {message}"),
            Self::JsonError { message } => write!(f, "JSON error: {message}"),
        }
    }
}

impl std::error::Error for ProfileError {}

impl From<std::io::Error> for ProfileError {
    fn from(err: std::io::Error) -> Self {
        Self::IoError {
            message: err.to_string(),
        }
    }
}

impl From<serde_json::Error> for ProfileError {
    fn from(err: serde_json::Error) -> Self {
        Self::JsonError {
            message: err.to_string(),
        }
    }
}
