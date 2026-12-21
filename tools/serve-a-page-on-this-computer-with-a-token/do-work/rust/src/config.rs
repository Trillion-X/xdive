//! Pattern 5: Config extraction with loopback enforcement and `validate()`.

use crate::error::RoomError;
use serde::{Deserialize, Serialize};

pub const DEFAULT_PORT: u16 = 8768;
pub const DEFAULT_WATCH_PORT: u16 = 8797;
pub const DEFAULT_MAX_BODY: usize = 4096;
pub const DEFAULT_MAX_COMMENT: usize = 2000;
pub const DEFAULT_CSP: &str = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; form-action 'self'; base-uri 'none'";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RoomServerConfig {
    /// Must be loopback (`127.0.0.1` or `::1` or `localhost`) — never binds public interfaces.
    pub bind_host: String,
    /// Room server port (0 allows OS ephemeral port assignment).
    pub port: u16,
    /// Watch server port (0 allows OS ephemeral port assignment).
    pub watch_port: u16,
    /// Maximum POST request body bytes (default: 4096, range: 64..=1048576).
    pub max_body_bytes: usize,
    /// Maximum comment character count (default: 2000, range: 1..=32000).
    pub max_comment_chars: usize,
    /// Content-Security-Policy header attached to every page response.
    pub csp: String,
    /// Socket read/write timeout in milliseconds (default: 5000, range: 100..=60000).
    pub io_timeout_ms: u64,
}

impl Default for RoomServerConfig {
    fn default() -> Self {
        Self {
            bind_host: "127.0.0.1".to_string(),
            port: DEFAULT_PORT,
            watch_port: DEFAULT_WATCH_PORT,
            max_body_bytes: DEFAULT_MAX_BODY,
            max_comment_chars: DEFAULT_MAX_COMMENT,
            csp: DEFAULT_CSP.to_string(),
            io_timeout_ms: 5000,
        }
    }
}

impl RoomServerConfig {
    pub fn validate(&self) -> Result<(), RoomError> {
        let host = self.bind_host.trim().to_ascii_lowercase();
        if !matches!(host.as_str(), "127.0.0.1" | "localhost" | "::1") {
            return Err(RoomError::InvalidConfig {
                reason: format!("bind_host must be loopback (127.0.0.1, localhost, or ::1); got '{host}'"),
            });
        }
        if self.max_body_bytes < 64 || self.max_body_bytes > 1_048_576 {
            return Err(RoomError::InvalidConfig {
                reason: format!(
                    "max_body_bytes must be within 64..=1048576 (got {})",
                    self.max_body_bytes
                ),
            });
        }
        if self.max_comment_chars == 0 || self.max_comment_chars > 32_000 {
            return Err(RoomError::InvalidConfig {
                reason: format!(
                    "max_comment_chars must be within 1..=32000 (got {})",
                    self.max_comment_chars
                ),
            });
        }
        if self.io_timeout_ms < 100 || self.io_timeout_ms > 60_000 {
            return Err(RoomError::InvalidConfig {
                reason: format!(
                    "io_timeout_ms must be within 100..=60000 (got {})",
                    self.io_timeout_ms
                ),
            });
        }
        if self.csp.trim().is_empty() {
            return Err(RoomError::InvalidConfig {
                reason: "csp header must be non-empty".to_string(),
            });
        }
        Ok(())
    }
}
