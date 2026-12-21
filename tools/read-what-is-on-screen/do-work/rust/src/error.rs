//! Pattern 1: Structured Error Taxonomy for `read-what-is-on-screen`.
//!
//! Machine-readable error codes, retryability, fatality, and human remediation.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "detail", rename_all = "snake_case")]
pub enum ScreenReadError {
    EmptyAppName,
    InvalidAppName { max_chars: usize },
    EmptyNote,
    NonPrintableNote,
    NoteTooLong { max_chars: usize },
    MaxAppsReached { max_apps: usize },
    DuplicateNote { app: String },
    MaxLinesReached { app: String, max_lines: usize },
    LockContention { message: String },
    StorageIo { message: String },
    CorruptStore { path: String, reason: String },
    UnsupportedVersion { path: String, version: i64 },
    InvalidElementTable { field: String, reason: String },
    InvalidElement { reason: String },
    ConfigValidation { field: String, reason: String },
    InvalidJson { message: String },
    UnknownOperation { op: String },
}

impl ScreenReadError {
    pub fn code_string(&self) -> &'static str {
        match self {
            Self::EmptyAppName => "EMPTY_APP_NAME",
            Self::InvalidAppName { .. } => "INVALID_APP_NAME",
            Self::EmptyNote => "EMPTY_NOTE",
            Self::NonPrintableNote => "NON_PRINTABLE_NOTE",
            Self::NoteTooLong { .. } => "NOTE_TOO_LONG",
            Self::MaxAppsReached { .. } => "MAX_APPS_REACHED",
            Self::DuplicateNote { .. } => "DUPLICATE_NOTE",
            Self::MaxLinesReached { .. } => "MAX_LINES_REACHED",
            Self::LockContention { .. } => "LOCK_CONTENTION",
            Self::StorageIo { .. } => "STORAGE_IO",
            Self::CorruptStore { .. } => "CORRUPT_STORE",
            Self::UnsupportedVersion { .. } => "UNSUPPORTED_VERSION",
            Self::InvalidElementTable { .. } => "INVALID_ELEMENT_TABLE",
            Self::InvalidElement { .. } => "INVALID_ELEMENT",
            Self::ConfigValidation { .. } => "CONFIG_VALIDATION",
            Self::InvalidJson { .. } => "INVALID_JSON",
            Self::UnknownOperation { .. } => "UNKNOWN_OPERATION",
        }
    }

    pub fn is_retryable(&self) -> bool {
        matches!(self, Self::LockContention { .. } | Self::StorageIo { .. })
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self,
            Self::CorruptStore { .. }
                | Self::UnsupportedVersion { .. }
                | Self::ConfigValidation { .. }
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::EmptyAppName => "Provide a non-empty application name.",
            Self::InvalidAppName { .. } => {
                "Use printable characters only and keep the application name within the maximum length."
            }
            Self::EmptyNote => "Provide a non-empty plain-text note.",
            Self::NonPrintableNote => "Write the note as one line of printable plain text.",
            Self::NoteTooLong { .. } => "Shorten the note to at most 200 characters.",
            Self::MaxAppsReached { .. } => "Remove an existing app's notes before adding a new app.",
            Self::DuplicateNote { .. } => "This exact note is already stored for the app.",
            Self::MaxLinesReached { .. } => "Remove an existing note for this app before adding another.",
            Self::LockContention { .. } => "Another process holds the notes lock; retry shortly.",
            Self::StorageIo { .. } => "Check disk permissions and available space, then retry.",
            Self::CorruptStore { .. } => "Repair or reset the app-notes.json file before writing.",
            Self::UnsupportedVersion { .. } => "Upgrade the tool to a version supporting this app-notes schema.",
            Self::InvalidElementTable { .. } => "Supply a valid element table payload with positive frame dimensions.",
            Self::InvalidElement { .. } => "Ensure every element has a unique positive id, role, and integer bounding box.",
            Self::ConfigValidation { .. } => "Fix the invalid field in read-data/rules.json.",
            Self::InvalidJson { .. } => "Pass well-formed UTF-8 JSON.",
            Self::UnknownOperation { .. } => "Use a supported op name.",
        }
    }
}

impl fmt::Display for ScreenReadError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::EmptyAppName => write!(f, "app name is empty"),
            Self::InvalidAppName { max_chars } => {
                write!(f, "app name must be printable and at most {max_chars} characters")
            }
            Self::EmptyNote => write!(f, "note is empty"),
            Self::NonPrintableNote => write!(f, "a note is one line of plain text"),
            Self::NoteTooLong { max_chars } => {
                write!(f, "a note is at most {max_chars} characters")
            }
            Self::MaxAppsReached { max_apps } => {
                write!(f, "notes are kept for at most {max_apps} apps; remove one first")
            }
            Self::DuplicateNote { app } => write!(f, "{app} already has that note"),
            Self::MaxLinesReached { app, max_lines } => {
                write!(f, "{app} already has {max_lines} notes; remove some first")
            }
            Self::LockContention { message } => write!(f, "{message}"),
            Self::StorageIo { message } => write!(f, "storage I/O error: {message}"),
            Self::CorruptStore { path, reason } => write!(f, "cannot read {path}: {reason}"),
            Self::UnsupportedVersion { path, version } => {
                write!(f, "cannot read {path}: unsupported app-notes version ({version})")
            }
            Self::InvalidElementTable { field, reason } => {
                write!(f, "invalid element table {field}: {reason}")
            }
            Self::InvalidElement { reason } => write!(f, "invalid element: {reason}"),
            Self::ConfigValidation { field, reason } => {
                write!(f, "invalid config field '{field}': {reason}")
            }
            Self::InvalidJson { message } => write!(f, "invalid JSON: {message}"),
            Self::UnknownOperation { op } => write!(f, "unknown operation: {op}"),
        }
    }
}

impl std::error::Error for ScreenReadError {}
