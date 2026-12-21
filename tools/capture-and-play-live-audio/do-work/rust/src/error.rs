//! Pattern 1: Structured Error Taxonomy for `capture-and-play-live-audio`.

use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "detail", rename_all = "snake_case")]
pub enum LiveAudioError {
    ConsentRequired { code: String, message: String },
    BotJoinForbidden { code: String, message: String },
    InvalidChannelRole { role: String, message: String },
    SessionNotActive { message: String },
    InvalidPcmAlignment { bytes: usize, width: usize },
    InvalidSampleRate { rate: u32 },
    UnsupportedWavFormat { message: String },
    NonLoopbackEndpoint { host: String, message: String },
    InvalidEndpointUrl { url: String, reason: String },
    MissingApiKey { provider_spec: String, vendor_label: String },
    AudioTooLong { vendor_label: String, seconds_ceil: u64, limit_s: u64 },
    SpeechOff { message: String },
    UnknownProvider { spec: String },
    UnknownLanguage { code: String },
    InvalidEarlyMode { mode: String },
    SilentWordsRejected { message: String },
    PlayerClosed,
    FileNotFound { path: String },
    UnsupportedAudioExtension { ext: String },
    ConfigValidation { field: String, reason: String },
    Io { message: String },
    Http { status: u16, message: String },
    InvalidJson { message: String },
    UnknownOperation { op: String },
}

impl LiveAudioError {
    pub fn code_string(&self) -> &'static str {
        match self {
            Self::ConsentRequired { .. } => "CONSENT_REQUIRED",
            Self::BotJoinForbidden { .. } => "BOT_JOIN_FORBIDDEN",
            Self::InvalidChannelRole { .. } => "INVALID_CHANNEL_ROLE",
            Self::SessionNotActive { .. } => "SESSION_NOT_ACTIVE",
            Self::InvalidPcmAlignment { .. } => "INVALID_PCM_ALIGNMENT",
            Self::InvalidSampleRate { .. } => "INVALID_SAMPLE_RATE",
            Self::UnsupportedWavFormat { .. } => "UNSUPPORTED_WAV_FORMAT",
            Self::NonLoopbackEndpoint { .. } => "NON_LOOPBACK_ENDPOINT",
            Self::InvalidEndpointUrl { .. } => "INVALID_ENDPOINT_URL",
            Self::MissingApiKey { .. } => "MISSING_API_KEY",
            Self::AudioTooLong { .. } => "AUDIO_TOO_LONG",
            Self::SpeechOff { .. } => "SPEECH_OFF",
            Self::UnknownProvider { .. } => "UNKNOWN_PROVIDER",
            Self::UnknownLanguage { .. } => "UNKNOWN_LANGUAGE",
            Self::InvalidEarlyMode { .. } => "INVALID_EARLY_MODE",
            Self::SilentWordsRejected { .. } => "SILENT_WORDS_REJECTED",
            Self::PlayerClosed => "PLAYER_CLOSED",
            Self::FileNotFound { .. } => "FILE_NOT_FOUND",
            Self::UnsupportedAudioExtension { .. } => "UNSUPPORTED_AUDIO_EXTENSION",
            Self::ConfigValidation { .. } => "CONFIG_VALIDATION",
            Self::Io { .. } => "IO_ERROR",
            Self::Http { .. } => "HTTP_ERROR",
            Self::InvalidJson { .. } => "INVALID_JSON",
            Self::UnknownOperation { .. } => "UNKNOWN_OPERATION",
        }
    }

    pub fn is_retryable(&self) -> bool {
        match self {
            Self::Io { .. } => true,
            Self::Http { status, .. } => *status == 429 || *status >= 500,
            _ => false,
        }
    }

    pub fn is_fatal(&self) -> bool {
        matches!(
            self,
            Self::ConsentRequired { .. }
                | Self::BotJoinForbidden { .. }
                | Self::NonLoopbackEndpoint { .. }
                | Self::ConfigValidation { .. }
                | Self::PlayerClosed
        )
    }

    pub fn remediation(&self) -> &'static str {
        match self {
            Self::ConsentRequired { .. } => {
                "Obtain and pass a valid consent_grant with consent_grant_id, granted_by_actor_id, and allowed scope."
            }
            Self::BotJoinForbidden { .. } => "Use local dual-stream capture; external meeting bots are disabled by policy.",
            Self::InvalidChannelRole { .. } => "Use a channel_role declared in read-data/botless-meeting-recording.json.",
            Self::SessionNotActive { .. } => "Start a new recording session before ingesting frames.",
            Self::InvalidPcmAlignment { .. } => "Pass PCM16 bytes whose length is a multiple of sample_width_bytes (2).",
            Self::InvalidSampleRate { .. } => "Supply a positive sample rate in Hz (e.g., 16000, 24000, 48000).",
            Self::UnsupportedWavFormat { .. } => "Provide 16-bit uncompressed PCM WAV audio.",
            Self::NonLoopbackEndpoint { .. } => "Point local audio endpoints strictly to 127.0.0.1 or ::1.",
            Self::InvalidEndpointUrl { .. } => "Supply a valid http(s):// URL without userinfo.",
            Self::MissingApiKey { .. } => "Configure an API key in the vault or switch to a local keyless provider.",
            Self::AudioTooLong { .. } => "Shorten or chunk the audio below the provider's per-request limit.",
            Self::SpeechOff { .. } => "Pick a speech model on this computer or configure an STT provider.",
            Self::UnknownProvider { .. } => "Register the provider spec in DATA or use a registered provider ID.",
            Self::UnknownLanguage { .. } => "Pass an ISO 639-1 code (e.g. 'en', 'es', 'pt-BR') or 'auto'.",
            Self::InvalidEarlyMode { .. } => "Set stt_early to one of: auto, on, off.",
            Self::SilentWordsRejected { .. } => "Train or record a clearer silently mouthed take above the model threshold.",
            Self::PlayerClosed => "Create a new ChimePlayer before playing further chimes.",
            Self::FileNotFound { .. } => "Verify the custom audio file exists on disk.",
            Self::UnsupportedAudioExtension { .. } => "Use a supported audio format (.wav, .mp3, .m4a, .aiff, .ogg, .flac, .caf).",
            Self::ConfigValidation { .. } => "Correct the invalid field in the read-data JSON configuration.",
            Self::Io { .. } => "Check filesystem permissions and retry.",
            Self::Http { .. } => "Check the target server availability and credentials.",
            Self::InvalidJson { .. } => "Pass well-formed UTF-8 JSON.",
            Self::UnknownOperation { .. } => "Provide a supported op name.",
        }
    }
}

impl fmt::Display for LiveAudioError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ConsentRequired { message, .. } => write!(f, "{message}"),
            Self::BotJoinForbidden { message, .. } => write!(f, "{message}"),
            Self::InvalidChannelRole { message, .. } => write!(f, "{message}"),
            Self::SessionNotActive { message } => write!(f, "{message}"),
            Self::InvalidPcmAlignment { bytes, width } => {
                write!(f, "PCM16 byte length ({bytes}) must be a multiple of {width}")
            }
            Self::InvalidSampleRate { rate } => write!(f, "sample_rate must be positive (got {rate})"),
            Self::UnsupportedWavFormat { message } => write!(f, "{message}"),
            Self::NonLoopbackEndpoint { message, .. } => write!(f, "{message}"),
            Self::InvalidEndpointUrl { url, reason } => write!(f, "invalid endpoint URL '{url}': {reason}"),
            Self::MissingApiKey { provider_spec, .. } => write!(f, "no API key for STT {provider_spec}"),
            Self::AudioTooLong {
                vendor_label,
                seconds_ceil,
                limit_s,
            } => write!(
                f,
                "{vendor_label} speech-to-text takes at most {limit_s} s at a time; this was {seconds_ceil} s, so nothing was sent"
            ),
            Self::SpeechOff { message } => write!(f, "{message}"),
            Self::UnknownProvider { spec } => write!(f, "unknown provider spec: {spec}"),
            Self::UnknownLanguage { code } => {
                write!(f, "unknown language '{code}': use an ISO 639-1 code such as es, fr or pt-BR, or auto")
            }
            Self::InvalidEarlyMode { mode } => {
                write!(f, "stt_early must be one of auto, on, off (got '{mode}')")
            }
            Self::SilentWordsRejected { message } => write!(f, "{message}"),
            Self::PlayerClosed => write!(f, "ChimePlayer is closed"),
            Self::FileNotFound { path } => write!(f, "custom chime file not found: {path}"),
            Self::UnsupportedAudioExtension { ext } => write!(f, "unsupported audio file extension: {ext}"),
            Self::ConfigValidation { field, reason } => {
                write!(f, "invalid config field '{field}': {reason}")
            }
            Self::Io { message } => write!(f, "I/O error: {message}"),
            Self::Http { status, message } => write!(f, "HTTP {status}: {message}"),
            Self::InvalidJson { message } => write!(f, "invalid JSON: {message}"),
            Self::UnknownOperation { op } => write!(f, "unknown operation: {op}"),
        }
    }
}

impl std::error::Error for LiveAudioError {}
