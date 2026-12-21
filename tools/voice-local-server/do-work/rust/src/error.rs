//! Pattern 1: Structured Error Taxonomy for `voice-local-client`.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", content = "detail")]
pub enum VoiceClientError {
    InvalidConfig {
        reason: String,
    },
    InvalidEndpointUrl {
        url: String,
        reason: String,
    },
    InvalidSpeedValue {
        value: String,
        reason: String,
    },
    ConnectionFailed {
        endpoint: String,
        message: String,
    },
    HttpStatus {
        status: u16,
        detail: String,
    },
    ProtocolError {
        message: String,
    },
    ResponseTooLarge {
        actual: usize,
        max: usize,
    },
    IoError {
        message: String,
    },
    JsonError {
        message: String,
    },
}

impl VoiceClientError {
    pub fn code_string(&self) -> &'static str {
        match self {
            Self::InvalidConfig { .. } => "VOICE_INVALID_CONFIG",
            Self::InvalidEndpointUrl { .. } => "VOICE_INVALID_ENDPOINT_URL",
            Self::InvalidSpeedValue { .. } => "VOICE_INVALID_SPEED_VALUE",
            Self::ConnectionFailed { .. } => "VOICE_CONNECTION_FAILED",
            Self::HttpStatus { .. } => "VOICE_HTTP_STATUS",
            Self::ProtocolError { .. } => "VOICE_PROTOCOL_ERROR",
            Self::ResponseTooLarge { .. } => "VOICE_RESPONSE_TOO_LARGE",
            Self::IoError { .. } => "VOICE_IO_ERROR",
            Self::JsonError { .. } => "VOICE_JSON_ERROR",
        }
    }

    pub fn is_retryable(&self) -> bool {
        match self {
            Self::ConnectionFailed { .. } | Self::IoError { .. } => true,
            Self::HttpStatus { status, .. } => *status >= 500 || *status == 429,
            _ => false,
        }
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self,
            Self::InvalidConfig { .. }
                | Self::InvalidEndpointUrl { .. }
                | Self::InvalidSpeedValue { .. }
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::InvalidConfig { .. } => "Fix out-of-range VoiceClientConfig values and re-run validate().",
            Self::InvalidEndpointUrl { .. } => "Supply an http:// base URL with a valid host and optional port/path.",
            Self::InvalidSpeedValue { .. } => "Supply a finite positive speed value (> 0.0).",
            Self::ConnectionFailed { .. } => "Verify the local voice server is running and reachable at base_url.",
            Self::HttpStatus { .. } => "Inspect server response detail and retry if 5xx/429.",
            Self::ProtocolError { .. } => "Verify the voice server returns valid HTTP/1.1 or SSE framing.",
            Self::ResponseTooLarge { .. } => "Stream audio with speech_stream() or raise max_response_bytes.",
            Self::IoError { .. } => "Check local socket/file I/O and retry.",
            Self::JsonError { .. } => "Provide syntactically valid UTF-8 JSON.",
        }
    }
}

impl fmt::Display for VoiceClientError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidConfig { reason } => write!(f, "invalid config: {reason}"),
            Self::InvalidEndpointUrl { url, reason } => {
                write!(f, "invalid voice endpoint URL '{url}': {reason}")
            }
            Self::InvalidSpeedValue { value, reason } => {
                write!(f, "invalid speed '{value}': {reason}")
            }
            Self::ConnectionFailed { endpoint, message } => {
                write!(f, "failed connecting to voice server '{endpoint}': {message}")
            }
            Self::HttpStatus { status, detail } => {
                write!(f, "voice server HTTP {status}: {detail}")
            }
            Self::ProtocolError { message } => write!(f, "HTTP/SSE protocol error: {message}"),
            Self::ResponseTooLarge { actual, max } => {
                write!(f, "voice response too large ({actual} > {max} bytes)")
            }
            Self::IoError { message } => write!(f, "I/O error: {message}"),
            Self::JsonError { message } => write!(f, "JSON error: {message}"),
        }
    }
}

impl std::error::Error for VoiceClientError {}

impl From<std::io::Error> for VoiceClientError {
    fn from(err: std::io::Error) -> Self {
        Self::IoError {
            message: err.to_string(),
        }
    }
}

impl From<serde_json::Error> for VoiceClientError {
    fn from(err: serde_json::Error) -> Self {
        Self::JsonError {
            message: err.to_string(),
        }
    }
}
