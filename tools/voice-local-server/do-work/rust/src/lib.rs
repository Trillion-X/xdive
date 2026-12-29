//! Pure-Rust HTTP/Chunked/SSE voice server client (`speak_client.py` parity).
//!
//! Spoken speed commands are handled by AI calling `xdive_voice_control(action: "set_speed")`
//! instead of hardcoded English word lists (L244 / L101).

pub mod config;
pub mod error;
pub mod ffi;
pub mod speak_client;

pub use config::VoiceClientConfig;
pub use error::VoiceClientError;
pub use speak_client::{SayResult, SseFrame, SseParser, VoiceServerClient};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_validation_and_stop_unreachable_is_non_fatal() {
        let bad = VoiceClientConfig::with_base_url("ftp://127.0.0.1:8788");
        assert_eq!(
            VoiceServerClient::new(bad).unwrap_err().code_string(),
            "VOICE_INVALID_ENDPOINT_URL"
        );

        let mut cfg = VoiceClientConfig::with_base_url("http://127.0.0.1:1/v1");
        cfg.control_timeout_ms = 200;
        cfg.status_timeout_ms = 200;
        cfg.max_retries = 0;
        let client = VoiceServerClient::new(cfg).unwrap();
        client.stop();
        assert!(client.playback_status().is_none());
        assert!(client.voices().is_none());
    }
}
