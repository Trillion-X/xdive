//! Pattern 1: Structured Error Taxonomy for `token-gated-room`.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", content = "detail")]
pub enum RoomError {
    EmptyComment,
    CommentTooLong {
        actual: usize,
        max: usize,
    },
    ForbiddenHost {
        host: String,
    },
    ForbiddenOrigin {
        origin: String,
    },
    InvalidToken,
    PayloadTooLarge {
        actual: usize,
        max: usize,
    },
    InvalidJobId {
        job: String,
    },
    NotFound {
        resource: String,
    },
    InvalidConfig {
        reason: String,
    },
    InvalidInput {
        reason: String,
    },
    IoError {
        message: String,
    },
    SqliteError {
        message: String,
    },
    JsonError {
        message: String,
    },
}

impl RoomError {
    pub fn code_string(&self) -> &'static str {
        match self {
            Self::EmptyComment => "ROOM_EMPTY_COMMENT",
            Self::CommentTooLong { .. } => "ROOM_COMMENT_TOO_LONG",
            Self::ForbiddenHost { .. } => "ROOM_FORBIDDEN_HOST",
            Self::ForbiddenOrigin { .. } => "ROOM_FORBIDDEN_ORIGIN",
            Self::InvalidToken => "ROOM_INVALID_TOKEN",
            Self::PayloadTooLarge { .. } => "ROOM_PAYLOAD_TOO_LARGE",
            Self::InvalidJobId { .. } => "WATCH_INVALID_JOB_ID",
            Self::NotFound { .. } => "ROOM_NOT_FOUND",
            Self::InvalidConfig { .. } => "ROOM_INVALID_CONFIG",
            Self::InvalidInput { .. } => "ROOM_INVALID_INPUT",
            Self::IoError { .. } => "ROOM_IO_ERROR",
            Self::SqliteError { .. } => "ROOM_SQLITE_ERROR",
            Self::JsonError { .. } => "ROOM_JSON_ERROR",
        }
    }

    pub fn http_status(&self) -> u16 {
        match self {
            Self::EmptyComment | Self::CommentTooLong { .. } | Self::InvalidInput { .. } => 400,
            Self::ForbiddenHost { .. } | Self::ForbiddenOrigin { .. } | Self::InvalidToken => 403,
            Self::InvalidJobId { .. } | Self::NotFound { .. } => 404,
            Self::PayloadTooLarge { .. } => 413,
            Self::InvalidConfig { .. }
            | Self::IoError { .. }
            | Self::SqliteError { .. }
            | Self::JsonError { .. } => 500,
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(self, Self::IoError { .. } | Self::SqliteError { .. })
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self,
            Self::ForbiddenHost { .. }
                | Self::ForbiddenOrigin { .. }
                | Self::InvalidToken
                | Self::InvalidConfig { .. }
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::EmptyComment => "Provide non-empty comment text.",
            Self::CommentTooLong { .. } => "Shorten the comment to fit within max_comment_chars.",
            Self::ForbiddenHost { .. } => "Access the local room only via 127.0.0.1 or localhost on the bound port.",
            Self::ForbiddenOrigin { .. } => "Submit POST forms from the same loopback origin.",
            Self::InvalidToken => "Reload the room page to obtain a fresh CSRF token and resubmit.",
            Self::PayloadTooLarge { .. } => "Reduce POST body size below max_body_bytes.",
            Self::InvalidJobId { .. } => "Use a job ID matching ^[A-Za-z0-9_.-]{1,64}$.",
            Self::NotFound { .. } => "Check the requested route or job identifier.",
            Self::InvalidConfig { .. } => "Fix RoomServerConfig fields (loopback bind host, valid bounds).",
            Self::InvalidInput { .. } => "Fix malformed request parameters.",
            Self::IoError { .. } => "Verify data_dir permissions and disk availability, then retry.",
            Self::SqliteError { .. } => "Verify seeds.sqlite3 is writable and not locked, then retry.",
            Self::JsonError { .. } => "Provide valid UTF-8 JSON.",
        }
    }
}

impl fmt::Display for RoomError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::EmptyComment => write!(f, "a comment needs words"),
            Self::CommentTooLong { actual, max } => {
                write!(f, "a comment is at most {max} characters; this one is {actual}")
            }
            Self::ForbiddenHost { host } => write!(f, "forbidden host: '{host}'"),
            Self::ForbiddenOrigin { origin } => write!(f, "forbidden origin: '{origin}'"),
            Self::InvalidToken => write!(f, "forbidden: invalid or missing CSRF token"),
            Self::PayloadTooLarge { actual, max } => {
                write!(f, "payload too large: {actual} > {max} bytes")
            }
            Self::InvalidJobId { job } => write!(f, "no such job: '{job}'"),
            Self::NotFound { resource } => write!(f, "not found: '{resource}'"),
            Self::InvalidConfig { reason } => write!(f, "invalid config: {reason}"),
            Self::InvalidInput { reason } => write!(f, "invalid input: {reason}"),
            Self::IoError { message } => write!(f, "I/O error: {message}"),
            Self::SqliteError { message } => write!(f, "SQLite error: {message}"),
            Self::JsonError { message } => write!(f, "JSON error: {message}"),
        }
    }
}

impl std::error::Error for RoomError {}

impl From<std::io::Error> for RoomError {
    fn from(err: std::io::Error) -> Self {
        Self::IoError {
            message: err.to_string(),
        }
    }
}

impl From<rusqlite::Error> for RoomError {
    fn from(err: rusqlite::Error) -> Self {
        Self::SqliteError {
            message: err.to_string(),
        }
    }
}

impl From<serde_json::Error> for RoomError {
    fn from(err: serde_json::Error) -> Self {
        Self::JsonError {
            message: err.to_string(),
        }
    }
}
