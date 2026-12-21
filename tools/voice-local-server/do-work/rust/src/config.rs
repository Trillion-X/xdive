//! Pattern 5: Config extraction with open-DATA endpoint URL & `validate()`.

use crate::error::VoiceClientError;
use serde::{Deserialize, Serialize};
use url::Url;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VoiceClientConfig {
    /// Open-DATA base URL for the voice server (e.g. `"http://127.0.0.1:8788/v1"`).
    pub base_url: String,
    /// Timeout for `say` and `speech_stream` in milliseconds (default: 300_000, range: 500..=900_000).
    pub say_timeout_ms: u64,
    /// Timeout for `hold`, `resume`, `stop`, and `speed_set` in milliseconds (default: 5_000, range: 100..=60_000).
    pub control_timeout_ms: u64,
    /// Timeout for `playback_status` and `voices` in milliseconds (default: 1_000, range: 100..=30_000).
    pub status_timeout_ms: u64,
    /// Timeout for `speed_at` in milliseconds (default: 3_000, range: 100..=30_000).
    pub speed_timeout_ms: u64,
    /// Max retry attempts on transient connection/5xx errors for retryable endpoints (default: 2, range: 0..=10).
    pub max_retries: u32,
    /// Base retry backoff in milliseconds (exponentially doubled per attempt; default: 100, range: 10..=10_000).
    pub retry_base_backoff_ms: u64,
    /// Maximum buffered response body bytes for non-streaming endpoints (default: 16 MiB, range: 4 KiB..=128 MiB).
    pub max_response_bytes: usize,
}

impl Default for VoiceClientConfig {
    fn default() -> Self {
        Self {
            base_url: "http://127.0.0.1:8788/v1".to_string(),
            say_timeout_ms: 300_000,
            control_timeout_ms: 5_000,
            status_timeout_ms: 1_000,
            speed_timeout_ms: 3_000,
            max_retries: 2,
            retry_base_backoff_ms: 100,
            max_response_bytes: 16 * 1024 * 1024,
        }
    }
}

impl VoiceClientConfig {
    pub fn with_base_url(base_url: impl Into<String>) -> Self {
        Self {
            base_url: base_url.into(),
            ..Self::default()
        }
    }

    pub fn validate(&self) -> Result<(), VoiceClientError> {
        let trimmed = self.base_url.trim();
        let parsed = Url::parse(trimmed).map_err(|e| VoiceClientError::InvalidEndpointUrl {
            url: self.base_url.clone(),
            reason: e.to_string(),
        })?;
        if parsed.scheme() != "http" {
            return Err(VoiceClientError::InvalidEndpointUrl {
                url: self.base_url.clone(),
                reason: format!(
                    "expected http:// local/LAN voice endpoint scheme (got '{}')",
                    parsed.scheme()
                ),
            });
        }
        if parsed.host_str().is_none() {
            return Err(VoiceClientError::InvalidEndpointUrl {
                url: self.base_url.clone(),
                reason: "missing host".to_string(),
            });
        }
        if self.say_timeout_ms < 500 || self.say_timeout_ms > 900_000 {
            return Err(VoiceClientError::InvalidConfig {
                reason: format!("say_timeout_ms out of 500..=900000: {}", self.say_timeout_ms),
            });
        }
        if self.control_timeout_ms < 100 || self.control_timeout_ms > 60_000 {
            return Err(VoiceClientError::InvalidConfig {
                reason: format!(
                    "control_timeout_ms out of 100..=60000: {}",
                    self.control_timeout_ms
                ),
            });
        }
        if self.status_timeout_ms < 100 || self.status_timeout_ms > 30_000 {
            return Err(VoiceClientError::InvalidConfig {
                reason: format!(
                    "status_timeout_ms out of 100..=30000: {}",
                    self.status_timeout_ms
                ),
            });
        }
        if self.speed_timeout_ms < 100 || self.speed_timeout_ms > 30_000 {
            return Err(VoiceClientError::InvalidConfig {
                reason: format!(
                    "speed_timeout_ms out of 100..=30000: {}",
                    self.speed_timeout_ms
                ),
            });
        }
        if self.max_retries > 10 {
            return Err(VoiceClientError::InvalidConfig {
                reason: format!("max_retries out of 0..=10: {}", self.max_retries),
            });
        }
        if self.retry_base_backoff_ms < 10 || self.retry_base_backoff_ms > 10_000 {
            return Err(VoiceClientError::InvalidConfig {
                reason: format!(
                    "retry_base_backoff_ms out of 10..=10000: {}",
                    self.retry_base_backoff_ms
                ),
            });
        }
        if self.max_response_bytes < 4096 || self.max_response_bytes > 128 * 1024 * 1024 {
            return Err(VoiceClientError::InvalidConfig {
                reason: format!(
                    "max_response_bytes out of 4096..=128MiB: {}",
                    self.max_response_bytes
                ),
            });
        }
        Ok(())
    }
}
