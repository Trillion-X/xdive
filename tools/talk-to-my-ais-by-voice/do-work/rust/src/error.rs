//! Pattern 1: Structured Error Taxonomy for `talk-to-my-ais-by-voice` voice desk engines.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "detail", rename_all = "snake_case")]
pub enum VoiceDeskError {
    InvalidStateTransition { from: String, event: String, reason: String },
    UnknownTalkMode { mode_id: String, allowed: Vec<String> },
    UnknownTalkEvent { event: String },
    MissingQuotedWords { mode_id: String },
    InvalidButtonRow { reason: String },
    UnknownButtonEvent { event_kind: String },
    GlobalCoordinateClickExcluded { message: String },
    UnknownEffectHandler { effect: String },
    InvalidConfig { field: String, reason: String },
    Sqlite { message: String },
    FileTooLarge { path: String, size: u64, max_bytes: u64 },
    Io { message: String },
    InvalidJson { message: String },
    UnknownOperation { op: String },
}

impl VoiceDeskError {
    pub fn code_string(&self) -> &'static str {
        match self {
            Self::InvalidStateTransition { .. } => "INVALID_STATE_TRANSITION",
            Self::UnknownTalkMode { .. } => "UNKNOWN_TALK_MODE",
            Self::UnknownTalkEvent { .. } => "UNKNOWN_TALK_EVENT",
            Self::MissingQuotedWords { .. } => "MISSING_QUOTED_WORDS",
            Self::InvalidButtonRow { .. } => "INVALID_BUTTON_ROW",
            Self::UnknownButtonEvent { .. } => "UNKNOWN_BUTTON_EVENT",
            Self::GlobalCoordinateClickExcluded { .. } => "GLOBAL_COORDINATE_CLICK_EXCLUDED",
            Self::UnknownEffectHandler { .. } => "UNKNOWN_EFFECT_HANDLER",
            Self::InvalidConfig { .. } => "INVALID_CONFIG",
            Self::Sqlite { .. } => "SQLITE_ERROR",
            Self::FileTooLarge { .. } => "FILE_TOO_LARGE",
            Self::Io { .. } => "IO_ERROR",
            Self::InvalidJson { .. } => "INVALID_JSON",
            Self::UnknownOperation { .. } => "UNKNOWN_OPERATION",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(self, Self::Sqlite { .. } | Self::Io { .. })
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self,
            Self::InvalidConfig { .. } | Self::GlobalCoordinateClickExcluded { .. }
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::InvalidStateTransition { .. } => "Issue an operation allowed in the current FSM state.",
            Self::UnknownTalkMode { .. } => "Choose one of the open-DATA modes declared in talk-mode-selector.json.",
            Self::UnknownTalkEvent { .. } => "Send an event listed in allowed_events.",
            Self::MissingQuotedWords { .. } => "Provide both the actor's exact quoted_words and source_ref.",
            Self::InvalidButtonRow { .. } => "Set input_kind='hardware_button' and a non-empty row_id.",
            Self::UnknownButtonEvent { .. } => "Use down, up, press, double_press, long_press, hold_start, or hold_end.",
            Self::GlobalCoordinateClickExcluded { .. } => "Press via live AX ref only; never enable coordinate click fallback.",
            Self::UnknownEffectHandler { .. } => "Register the effect handler before dispatching.",
            Self::InvalidConfig { .. } => "Fix the out-of-range or invalid field in read-data JSON.",
            Self::Sqlite { .. } => "Check SQLite file permissions and disk space.",
            Self::FileTooLarge { .. } => "Keep instruction/skill files within max_file_bytes.",
            Self::Io { .. } => "Verify filesystem path and permissions.",
            Self::InvalidJson { .. } => "Supply valid UTF-8 JSON.",
            Self::UnknownOperation { .. } => "Use a supported op name.",
        }
    }
}

impl fmt::Display for VoiceDeskError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidStateTransition { from, event, reason } => {
                write!(f, "invalid transition from {from} on {event}: {reason}")
            }
            Self::UnknownTalkMode { mode_id, .. } => {
                write!(f, "Requested talk mode '{mode_id}' is not declared in open-DATA modes.")
            }
            Self::UnknownTalkEvent { event } => {
                write!(f, "Input event '{event}' is not declared in open talk-mode policy.")
            }
            Self::MissingQuotedWords { .. } => {
                write!(f, "Confirming an actor default requires the actor's quoted words and source reference.")
            }
            Self::InvalidButtonRow { reason } => write!(f, "invalid hardware button row: {reason}"),
            Self::UnknownButtonEvent { event_kind } => {
                write!(f, "Unknown button event_kind: '{event_kind}'")
            }
            Self::GlobalCoordinateClickExcluded { message } => write!(f, "{message}"),
            Self::UnknownEffectHandler { effect } => {
                write!(f, "no Live Desk effect handler registered for '{effect}'")
            }
            Self::InvalidConfig { field, reason } => {
                write!(f, "invalid config field '{field}': {reason}")
            }
            Self::Sqlite { message } => write!(f, "SQLite error: {message}"),
            Self::FileTooLarge { path, size, max_bytes } => {
                write!(f, "file exceeds max size ({size} > {max_bytes} bytes): {path}")
            }
            Self::Io { message } => write!(f, "I/O error: {message}"),
            Self::InvalidJson { message } => write!(f, "invalid JSON: {message}"),
            Self::UnknownOperation { op } => write!(f, "unknown operation: {op}"),
        }
    }
}

impl std::error::Error for VoiceDeskError {}
