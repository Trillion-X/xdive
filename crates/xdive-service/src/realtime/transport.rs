//! Open-DATA Realtime Multimodal Transport core contracts (`Pattern 32`, `Pattern 61`, `Pattern 62`, `Pattern 81`).
//!
//! Pure-`std`, zero `tokio`, zero closed vendor/model enums. All adapters, endpoints, policies,
//! sample rates, backpressure bounds, and circuit-breaker thresholds are loaded from
//! `transport-adapters.json` (`schema_version: 2`) at runtime.

use crate::voice::clause_fsm::TurnCancelToken;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// Media, Tool & Event Types
// ---------------------------------------------------------------------------

/// Normalized outbound audio chunk (mono PCM16LE) tagged with a monotonic playback generation
/// so barge-in invalidates queued stale audio in O(1).
#[derive(Debug, Clone)]
pub struct AudioChunk {
    pub pcm16_le: Vec<u8>,
    pub sample_rate_hz: u32,
    pub captured_at: Instant,
    pub seq: u64,
    pub generation: u64,
    input_revoked: Option<TurnCancelToken>,
}

impl AudioChunk {
    pub fn new(pcm16_le: Vec<u8>, sample_rate_hz: u32, seq: u64) -> Self {
        Self {
            pcm16_le,
            sample_rate_hz,
            captured_at: Instant::now(),
            seq,
            generation: 0,
            input_revoked: None,
        }
    }

    pub fn with_generation(mut self, generation: u64) -> Self {
        self.generation = generation;
        self
    }

    pub(crate) fn with_input_lifetime(mut self, revoked: TurnCancelToken) -> Self {
        self.input_revoked = Some(revoked);
        self
    }

    pub(super) fn input_is_current(&self) -> bool {
        !self.input_revoked.as_ref().is_some_and(TurnCancelToken::is_cancelled)
    }

    pub fn duration_ms(&self) -> u64 {
        let samples = (self.pcm16_le.len() / 2) as u64;
        if self.sample_rate_hz == 0 {
            return 0;
        }
        samples.saturating_mul(1000) / (self.sample_rate_hz as u64)
    }
}

/// Normalized screen frame (change-gated before enqueue, newest-wins coalescing mailbox).
#[derive(Debug, Clone)]
pub struct VideoFrame {
    pub jpeg_bytes: Arc<[u8]>,
    pub width: u32,
    pub height: u32,
    pub seq: u32,
    pub captured_at: Instant,
    /// Optional crop metadata `[x, y, w, h]` when adapter `video_policy.prefers_crops == true`.
    pub crop: Option<[u32; 4]>,
    pub note: Option<String>,
    pub mime_type: String,
}

impl VideoFrame {
    pub fn from_jpeg(jpeg_bytes: impl Into<Arc<[u8]>>, width: u32, height: u32, seq: u32) -> Self {
        Self {
            jpeg_bytes: jpeg_bytes.into(),
            width,
            height,
            seq,
            captured_at: Instant::now(),
            crop: None,
            note: None,
            mime_type: "image/jpeg".to_string(),
        }
    }
}

/// An aligned unit from the local capture boundary. The producer must mask the
/// composite before constructing this unit and revoke its lifetime on grant loss.
#[derive(Debug, Clone)]
pub struct OmniUnit {
    pub audio: Option<OmniAudio>,
    pub masked_jpegs: Vec<VideoFrame>,
    pub input_revoked: TurnCancelToken,
}

#[derive(Debug, Clone)]
pub enum OmniAudio {
    Captured(AudioChunk),
    /// One second of little-endian float32 PCM, validated at the capture boundary.
    Float32Le(Vec<u8>),
    /// The microphone was physically off or absent. No captured audio is used.
    MicAbsent,
}

pub(crate) fn valid_omni_input_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 96
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"_-.".contains(&byte))
}

impl OmniUnit {
    pub(super) fn lifetime(&self) -> OmniInputLifetime {
        OmniInputLifetime {
            unit: self.input_revoked.clone(),
            mic: match &self.audio {
                Some(OmniAudio::Captured(chunk)) => chunk.input_revoked.clone(),
                _ => None,
            },
        }
    }
}

#[derive(Debug, Clone)]
pub(super) struct OmniInputLifetime {
    unit: TurnCancelToken,
    mic: Option<TurnCancelToken>,
}

impl OmniInputLifetime {
    pub(super) fn is_current(&self) -> bool {
        !self.unit.is_cancelled() && !self.mic.as_ref().is_some_and(TurnCancelToken::is_cancelled)
    }

    pub(super) fn while_current<T>(
        &self,
        session: &TurnCancelToken,
        action: impl FnOnce() -> T,
    ) -> Option<T> {
        TurnCancelToken::while_current(
            [session, &self.unit, self.mic.as_ref().unwrap_or(session)],
            action,
        )
    }
}

/// Cloud access must be granted for this exact recipient on this connection.
pub enum OmniSessionScope {
    LocalOnly,
    Cloud { endpoint: String },
}

/// Owner for a wrapper's private temporary files. Keep it alive until the
/// child has exited; revoke removes its entire tree. The realtime client
/// keeps media in memory so its own abrupt exit cannot leave media files.
#[cfg(unix)]
pub struct PrivateScratchDir {
    path: Option<PathBuf>,
}

#[cfg(unix)]
impl PrivateScratchDir {
    pub fn new() -> io::Result<Self> {
        use std::os::unix::fs::DirBuilderExt;

        static NEXT: AtomicU64 = AtomicU64::new(0);
        let mut builder = fs::DirBuilder::new();
        builder.mode(0o700);
        let root = std::env::temp_dir();
        loop {
            let seq = NEXT.fetch_add(1, Ordering::Relaxed);
            let path = root.join(format!("xdive-private-{}-{seq}", std::process::id()));
            match builder.create(&path) {
                Ok(()) => return Ok(Self { path: Some(path) }),
                Err(err) if err.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(err) => return Err(err),
            }
        }
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn write_file(&self, name: &str, bytes: &[u8]) -> io::Result<PathBuf> {
        use std::os::unix::fs::OpenOptionsExt;
        use std::path::Component;

        let path = self
            .path()
            .ok_or_else(|| io::Error::other("scratch was revoked"))?;
        let mut components = Path::new(name).components();
        if !matches!(components.next(), Some(Component::Normal(part)) if part == name)
            || components.next().is_some()
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "expected a scratch filename",
            ));
        }
        let path = path.join(name);
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)?;
        file.write_all(bytes)?;
        Ok(path)
    }

    pub fn revoke(&mut self) -> io::Result<()> {
        if let Some(path) = self.path() {
            match fs::remove_dir_all(path) {
                Ok(()) => {}
                Err(err) if err.kind() == io::ErrorKind::NotFound => {}
                Err(err) => return Err(err),
            }
            self.path = None;
        }
        Ok(())
    }
}

#[cfg(unix)]
impl Drop for PrivateScratchDir {
    fn drop(&mut self) {
        let _ = self.revoke();
    }
}

/// Open tool specification (matches `read-data/tools.json` descriptor shape).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LiveToolSpec {
    pub name: String,
    pub description: String,
    pub parameters: Value,
    #[serde(default)]
    pub behavior: Option<String>,
    #[serde(default)]
    pub mutates_ui: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wire_declaration: Option<Value>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LiveUsageDelta {
    pub in_text: u64,
    pub in_audio: u64,
    pub in_image: u64,
    pub out_text: u64,
    pub out_audio: u64,
}

/// Normalized inbound event from ANY transport (cloud omni, local omni, or local cascade).
#[derive(Debug, Clone)]
pub enum RealtimeEvent {
    SessionReady {
        session_ref: Option<String>,
        resumed: bool,
    },
    TranscriptIn {
        text: String,
        is_final: bool,
    },
    TranscriptOut {
        text: String,
        is_final: bool,
    },
    AudioOut {
        pcm16_le: Vec<u8>,
        sample_rate_hz: u32,
    },
    UserActivity {
        active: bool,
    },
    ToolCall {
        call_id: String,
        name: String,
        args: Value,
    },
    ToolCancel {
        call_ids: Vec<String>,
    },
    Interrupted {
        source: String,
    },
    TurnComplete,
    Usage {
        delta: LiveUsageDelta,
    },
    Reconnecting {
        attempt: u32,
        reason: String,
    },
    Error {
        code: String,
        message: String,
        retryable: bool,
        fatal: bool,
    },
    Closed {
        code: u16,
        reason: String,
    },
}

/// Structured error taxonomy (Pattern 1) driving Pattern 62 `CircuitBreaker`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TransportError {
    pub code: String,
    pub message: String,
    pub retryable: bool,
    /// Permanent errors (`401`, `403`, `404`, `E_INVALID_CONFIG`) bypass the circuit breaker window.
    pub permanent: bool,
    pub remediation: String,
}

impl TransportError {
    pub fn permanent(code: impl Into<String>, message: impl Into<String>, remediation: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
            retryable: false,
            permanent: true,
            remediation: remediation.into(),
        }
    }

    pub fn transient(code: impl Into<String>, message: impl Into<String>, remediation: impl Into<String>) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
            retryable: true,
            permanent: false,
            remediation: remediation.into(),
        }
    }

    pub(super) fn cancelled() -> Self {
        Self::permanent("E_CANCELLED", "Connection cancelled", "Start a new session")
    }

    pub fn circuit_open(adapter_id: &str) -> Self {
        Self {
            code: "E_CIRCUIT_OPEN".to_string(),
            message: format!("circuit breaker OPEN for adapter '{adapter_id}'"),
            retryable: true,
            permanent: false,
            remediation: "Wait for open_s cooldown or fail over to fallback_adapter".to_string(),
        }
    }

    pub fn overload(msg: impl Into<String>) -> Self {
        Self::transient("E_OVERLOAD", msg, "Slow down outbound control submissions")
    }
}

impl std::fmt::Display for TransportError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for TransportError {}

// ---------------------------------------------------------------------------
// Open-DATA Descriptor Schema (`transport-adapters.json` v2)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct EndpointConfig {
    #[serde(default)]
    pub url_template: String,
    #[serde(default)]
    pub default_host: String,
    #[serde(default)]
    pub api_version: String,
    #[serde(default)]
    pub base_url_env: String,
    #[serde(default)]
    pub auth_header: String,
    #[serde(default)]
    pub auth_scheme: String,
    #[serde(default)]
    pub credential_name: String,
    #[serde(default)]
    pub standby_prewarm_ttl_s: Option<u64>,
    #[serde(default = "default_max_frame_bytes")]
    pub max_frame_bytes: usize,
}

fn default_max_frame_bytes() -> usize {
    16 * 1024 * 1024
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SessionPolicy {
    #[serde(default)]
    pub setup_event_type: String,
    #[serde(default)]
    pub store: Option<bool>,
    #[serde(default = "default_true")]
    pub supports_text_turns: bool,
    #[serde(default = "default_true")]
    pub emits_server_interrupted: bool,
    #[serde(default)]
    pub emits_tool_cancel: bool,
    #[serde(default = "default_true")]
    pub suppress_turn_complete_after_interrupt: bool,
    #[serde(default)]
    pub duplex_barge_in_on_user_transcript: bool,
    #[serde(default)]
    pub silence_keepalive_ms: u64,
    #[serde(default)]
    pub reconnect_event_type: String,
    #[serde(default)]
    pub reconnect_trigger_event: String,
    #[serde(default)]
    pub resumption_ttl_s: Option<u64>,
    #[serde(default)]
    pub max_reconnects: Option<u32>,
    #[serde(default)]
    pub server_vad_silence_ms: Option<u64>,
    #[serde(default)]
    pub input_transcription_model: Option<String>,
    #[serde(default)]
    pub send_response_create_on_tool_result: bool,
    #[serde(default)]
    pub enable_context_compression: bool,
    #[serde(default)]
    pub enable_session_resumption: bool,
    #[serde(default)]
    pub activity_handling: Option<String>,
    #[serde(default)]
    pub typed_turn_images_inline: bool,
    #[serde(default)]
    pub function_call_event: Option<String>,
    #[serde(default)]
    pub image_append_event: Option<String>,
    #[serde(default)]
    pub require_audio_before_image: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VideoPolicy {
    #[serde(default = "default_video_mode")]
    pub mode: String,
    #[serde(default)]
    pub wire_event_type: String,
    #[serde(default = "default_fps")]
    pub max_fps: f64,
    #[serde(default = "default_fps")]
    pub burst_fps: f64,
    #[serde(default)]
    pub burst_s: f64,
    #[serde(default = "default_idle_gap")]
    pub idle_gap_s: f64,
    #[serde(default = "default_max_edge")]
    pub max_edge_px: u32,
    #[serde(default = "default_jpeg_quality")]
    pub jpeg_quality: u8,
    #[serde(default)]
    pub prefers_crops: bool,
    #[serde(default)]
    pub crop_below_fraction: Option<f64>,
    #[serde(default)]
    pub keep_images: Option<usize>,
    #[serde(default = "default_max_coalesced")]
    pub max_coalesced_observations: usize,
}

fn default_video_mode() -> String {
    "on_demand_snapshot".to_string()
}
fn default_fps() -> f64 {
    1.0
}
fn default_idle_gap() -> f64 {
    3.0
}
fn default_max_edge() -> u32 {
    1280
}
fn default_jpeg_quality() -> u8 {
    75
}
fn default_max_coalesced() -> usize {
    64
}

impl Default for VideoPolicy {
    fn default() -> Self {
        Self {
            mode: default_video_mode(),
            wire_event_type: String::new(),
            max_fps: 1.0,
            burst_fps: 1.0,
            burst_s: 0.0,
            idle_gap_s: 3.0,
            max_edge_px: 1280,
            jpeg_quality: 75,
            prefers_crops: false,
            crop_below_fraction: None,
            keep_images: None,
            max_coalesced_observations: 64,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolPolicy {
    #[serde(default = "default_true")]
    pub non_blocking_default: bool,
    #[serde(default)]
    pub declaration_behavior: Option<String>,
    #[serde(default)]
    pub supports_tool_cancel: bool,
    #[serde(default = "default_max_tools")]
    pub max_concurrent_tools: usize,
    #[serde(default = "default_dedup_cap")]
    pub idempotency_cache_size: usize,
    #[serde(default = "default_mutating_tools")]
    pub mutating_tools: Vec<String>,
}

fn default_max_tools() -> usize {
    8
}
fn default_dedup_cap() -> usize {
    128
}
fn default_mutating_tools() -> Vec<String> {
    crate::shared_tools::default_mutating_tool_names()
}

impl Default for ToolPolicy {
    fn default() -> Self {
        Self {
            non_blocking_default: true,
            declaration_behavior: None,
            supports_tool_cancel: false,
            max_concurrent_tools: default_max_tools(),
            idempotency_cache_size: default_dedup_cap(),
            mutating_tools: default_mutating_tools(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BackpressurePolicy {
    #[serde(default = "default_ctrl_cap")]
    pub control_queue_cap: usize,
    #[serde(default = "default_audio_cap")]
    pub audio_ring_cap: usize,
    #[serde(default = "default_drop_oldest")]
    pub audio_overflow_policy: String,
    #[serde(default)]
    pub reconnect_mic_replay_ms: u64,
    #[serde(default = "default_latest_wins")]
    pub video_queue_mode: String,
}

fn default_ctrl_cap() -> usize {
    256
}
fn default_audio_cap() -> usize {
    64
}
fn default_drop_oldest() -> String {
    "drop_oldest".to_string()
}
fn default_latest_wins() -> String {
    "latest_wins".to_string()
}

impl Default for BackpressurePolicy {
    fn default() -> Self {
        Self {
            control_queue_cap: default_ctrl_cap(),
            audio_ring_cap: default_audio_cap(),
            audio_overflow_policy: default_drop_oldest(),
            reconnect_mic_replay_ms: 0,
            video_queue_mode: default_latest_wins(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CircuitBreakerConfig {
    #[serde(default = "default_cb_rate")]
    pub failure_rate_threshold: f64,
    #[serde(default = "default_cb_min_vol")]
    pub minimum_volume: usize,
    #[serde(default = "default_cb_window_s")]
    pub window_s: u64,
    #[serde(default = "default_cb_open_s")]
    pub open_s: u64,
    #[serde(default = "default_cb_probes")]
    pub half_open_probes: usize,
    #[serde(default = "default_cb_half_ok")]
    pub half_open_success_threshold: usize,
    #[serde(default = "default_permanent_codes")]
    pub permanent_error_codes: Vec<String>,
}

fn default_cb_rate() -> f64 {
    0.5
}
fn default_cb_min_vol() -> usize {
    4
}
fn default_cb_window_s() -> u64 {
    60
}
fn default_cb_open_s() -> u64 {
    30
}
fn default_cb_probes() -> usize {
    3
}
fn default_cb_half_ok() -> usize {
    2
}
fn default_permanent_codes() -> Vec<String> {
    vec![
        "E_AUTH_401".to_string(),
        "E_AUTH_403".to_string(),
        "E_NOT_FOUND_404".to_string(),
        "E_INVALID_CONFIG".to_string(),
    ]
}

impl Default for CircuitBreakerConfig {
    fn default() -> Self {
        Self {
            failure_rate_threshold: default_cb_rate(),
            minimum_volume: default_cb_min_vol(),
            window_s: default_cb_window_s(),
            open_s: default_cb_open_s(),
            half_open_probes: default_cb_probes(),
            half_open_success_threshold: default_cb_half_ok(),
            permanent_error_codes: default_permanent_codes(),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PricingConfig {
    #[serde(default)]
    pub per_session_minute_usd: f64,
    #[serde(default)]
    pub in_text_per_m: f64,
    #[serde(default)]
    pub in_audio_per_m: f64,
    #[serde(default)]
    pub in_image_per_m: f64,
    #[serde(default)]
    pub out_text_per_m: f64,
    #[serde(default)]
    pub out_audio_per_m: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TransportAdapterDescriptor {
    pub id: String,
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub wire_dialect: Option<String>,
    #[serde(default)]
    pub fallback_adapter: Option<String>,
    #[serde(default)]
    pub fallback_kind: Option<String>,
    #[serde(default)]
    pub description: String,
    #[serde(default = "default_true")]
    pub allows_live_start: bool,
    #[serde(default = "default_true")]
    pub duplex: bool,
    #[serde(default)]
    pub local_voice: bool,
    #[serde(default)]
    pub default_provider: Option<String>,
    #[serde(default)]
    pub endpoint_env: Option<String>,
    #[serde(default = "default_audio_rate")]
    pub audio_rate: u32,
    #[serde(default)]
    pub input_resample_from_hz: Option<u32>,
    #[serde(default = "default_output_audio_rate")]
    pub output_audio_rate: u32,
    #[serde(default)]
    pub fps: Option<f64>,
    #[serde(default)]
    pub provider_prefix: Option<String>,
    #[serde(default)]
    pub refusal_error: Option<String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub endpoint: EndpointConfig,
    #[serde(default)]
    pub session_policy: SessionPolicy,
    #[serde(default)]
    pub video_policy: VideoPolicy,
    #[serde(default)]
    pub tool_policy: ToolPolicy,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_format: Option<crate::shared_tools::WireToolFormat>,
    #[serde(default)]
    pub backpressure: BackpressurePolicy,
    #[serde(default)]
    pub circuit_breaker: CircuitBreakerConfig,
    #[serde(default)]
    pub pricing: PricingConfig,
}

fn default_audio_rate() -> u32 {
    16_000
}
fn default_output_audio_rate() -> u32 {
    24_000
}

impl TransportAdapterDescriptor {
    pub fn effective_dialect(&self) -> &str {
        if let Some(ref d) = self.wire_dialect {
            if !d.trim().is_empty() {
                return d.as_str();
            }
        }
        match self.kind.as_str() {
            "cascaded_duplex" => "local_cascade_inproc",
            _ => "openai_realtime_ws",
        }
    }

    /// The route on this Mac only passes sound on. What it hears is answered the ordinary way.
    pub fn answers_itself(&self) -> bool {
        self.effective_dialect() != "local_cascade_inproc"
    }

    pub fn effective_fallback(&self) -> Option<&str> {
        self.fallback_adapter
            .as_deref()
            .or(self.fallback_kind.as_deref())
            .filter(|s| !s.trim().is_empty())
    }

    pub fn model_name(&self) -> String {
        if let Some(ref dp) = self.default_provider {
            if let Some((_, m)) = dp.split_once(':') {
                return m.to_string();
            }
            return dp.clone();
        }
        String::new()
    }

    pub fn resolve_ws_url(&self) -> Result<String, TransportError> {
        if let Some(ref env_key) = self.endpoint_env {
            if let Ok(val) = std::env::var(env_key) {
                let trimmed = val.trim();
                if !trimmed.is_empty() {
                    return Ok(trimmed.to_string());
                }
            }
        }
        if !self.endpoint.base_url_env.trim().is_empty() {
            if let Ok(val) = std::env::var(self.endpoint.base_url_env.trim()) {
                let trimmed = val.trim();
                if !trimmed.is_empty() {
                    if trimmed.starts_with("ws://") || trimmed.starts_with("wss://") {
                        if self.endpoint.url_template.is_empty() {
                            return Ok(trimmed.to_string());
                        }
                        if let Some((_scheme, rest)) = trimmed.split_once("://") {
                            let host = rest.split('/').next().unwrap_or(rest);
                            let scheme = if trimmed.starts_with("wss://") { "wss" } else { "ws" };
                            let rendered = self
                                .endpoint
                                .url_template
                                .replace("wss://", &format!("{scheme}://"))
                                .replace("{host}", host)
                                .replace("{api_version}", &self.endpoint.api_version)
                                .replace("{model}", &self.model_name());
                            return Ok(rendered);
                        }
                    }
                    return Ok(trimmed.to_string());
                }
            }
        }
        if self.endpoint.url_template.trim().is_empty() {
            return Err(TransportError::permanent(
                "E_INVALID_CONFIG",
                format!("adapter '{}' has no endpoint url_template or configured env URL", self.id),
                "Set endpoint_env or endpoint.url_template in transport-adapters.json",
            ));
        }
        let host = self.endpoint.default_host.trim();
        if host.is_empty() {
            return Err(TransportError::permanent(
                "E_INVALID_CONFIG",
                format!("adapter '{}' has empty endpoint.default_host", self.id),
                "Set endpoint.default_host or base_url_env",
            ));
        }
        Ok(self
            .endpoint
            .url_template
            .replace("{host}", host)
            .replace("{api_version}", &self.endpoint.api_version)
            .replace("{model}", &self.model_name()))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AutoResolutionConfig {
    #[serde(default = "default_realtime_native")]
    pub fake_vendor_adapter: String,
    #[serde(default = "default_cascaded_duplex")]
    pub local_voice_adapter: String,
    #[serde(default = "default_realtime_native")]
    pub cloud_live_adapter: String,
    #[serde(default = "default_cascaded_duplex")]
    pub fallback_adapter: String,
}

impl Default for AutoResolutionConfig {
    fn default() -> Self {
        Self {
            fake_vendor_adapter: default_realtime_native(),
            local_voice_adapter: default_cascaded_duplex(),
            cloud_live_adapter: default_realtime_native(),
            fallback_adapter: default_cascaded_duplex(),
        }
    }
}

fn default_realtime_native() -> String {
    "realtime_native".to_string()
}
fn default_cascaded_duplex() -> String {
    "cascaded_duplex".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TransportCatalog {
    #[serde(default = "default_schema_v2")]
    pub schema_version: u32,
    #[serde(default = "default_mode_auto")]
    pub default_mode: String,
    #[serde(default = "default_mode_auto")]
    pub auto_mode_alias: String,
    #[serde(default)]
    pub auto_resolution: AutoResolutionConfig,
    #[serde(default)]
    pub adapters: HashMap<String, TransportAdapterDescriptor>,
}

fn default_schema_v2() -> u32 {
    2
}
fn default_mode_auto() -> String {
    "auto".to_string()
}

impl TransportCatalog {
    pub fn load_from_path(path: &Path) -> Result<Self, String> {
        let raw = fs::read_to_string(path)
            .map_err(|e| format!("read {}: {e}", path.display()))?;
        Self::from_json_str(&raw)
    }

    pub fn from_json_str(raw: &str) -> Result<Self, String> {
        let mut cat: TransportCatalog =
            serde_json::from_str(raw).map_err(|e| format!("parse transport-adapters.json: {e}"))?;
        for (key, desc) in &mut cat.adapters {
            if desc.id.is_empty() {
                desc.id = key.clone();
            }
        }
        Ok(cat)
    }

    pub fn load_from_roots(roots: &[PathBuf]) -> Option<Self> {
        for root in roots {
            let candidates = [
                root.join("tools/talk-to-my-ais-by-voice/read-data/transport-adapters.json"),
                root.join("Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/transport-adapters.json"),
                root.join("talk-to-my-ais-by-voice/read-data/transport-adapters.json"),
            ];
            for c in &candidates {
                if c.is_file() {
                    if let Ok(cat) = Self::load_from_path(c) {
                        return Some(cat);
                    }
                }
            }
        }
        None
    }

    pub fn fallback_default() -> Self {
        let mut adapters = HashMap::new();
        adapters.insert(
            "cascaded_duplex".to_string(),
            TransportAdapterDescriptor {
                id: "cascaded_duplex".to_string(),
                kind: "cascaded_duplex".to_string(),
                wire_dialect: Some("local_cascade_inproc".to_string()),
                fallback_adapter: None,
                fallback_kind: None,
                description: "Offline local cascaded duplex fallback".to_string(),
                allows_live_start: true,
                duplex: true,
                local_voice: true,
                default_provider: Some("cascaded:local".to_string()),
                endpoint_env: None,
                audio_rate: 16_000,
                input_resample_from_hz: Some(24_000),
                output_audio_rate: 24_000,
                fps: Some(1.0),
                provider_prefix: Some("cascaded".to_string()),
                refusal_error: None,
                enabled: true,
                endpoint: EndpointConfig::default(),
                session_policy: SessionPolicy::default(),
                video_policy: VideoPolicy::default(),
                tool_policy: ToolPolicy::default(),
                tool_format: None,
                backpressure: BackpressurePolicy::default(),
                circuit_breaker: CircuitBreakerConfig::default(),
                pricing: PricingConfig::default(),
            },
        );
        Self {
            schema_version: 2,
            default_mode: "auto".to_string(),
            auto_mode_alias: "auto".to_string(),
            auto_resolution: AutoResolutionConfig::default(),
            adapters,
        }
    }
}

// ---------------------------------------------------------------------------
// Pattern 61: CredentialProvider Thunk (Evaluated Lazily Per Connect/Rotate)
// ---------------------------------------------------------------------------

pub trait CredentialProvider: Send + Sync {
    fn resolve(&self, env_or_vault_key: &str) -> Result<String, TransportError>;
}

#[derive(Debug, Default)]
pub struct EnvCredentialProvider;

impl CredentialProvider for EnvCredentialProvider {
    fn resolve(&self, env_or_vault_key: &str) -> Result<String, TransportError> {
        let key = env_or_vault_key.trim();
        if key.is_empty() {
            return Ok(String::new());
        }
        match std::env::var(key) {
            Ok(v) if !v.trim().is_empty() => Ok(v.trim().to_string()),
            _ => Err(TransportError::permanent(
                "E_AUTH_401",
                format!("credential '{key}' is missing or empty"),
                format!("Store '{key}' in vault or export {key} before starting cloud live mode"),
            )),
        }
    }
}

// ---------------------------------------------------------------------------
// Pattern 62: 3-State Circuit Breaker (Permanent Errors Bypass Failure Window)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CircuitState {
    Closed,
    Open,
    HalfOpen,
}

struct CircuitInner {
    state: CircuitState,
    opened_at: Option<Instant>,
    half_open_probes_used: usize,
    half_open_successes: usize,
    /// `(timestamp, is_failure)` sliding window.
    outcomes: VecDeque<(Instant, bool)>,
}

pub struct CircuitBreaker {
    config: CircuitBreakerConfig,
    inner: Mutex<CircuitInner>,
}

impl CircuitBreaker {
    pub fn new(config: CircuitBreakerConfig) -> Self {
        Self {
            config,
            inner: Mutex::new(CircuitInner {
                state: CircuitState::Closed,
                opened_at: None,
                half_open_probes_used: 0,
                half_open_successes: 0,
                outcomes: VecDeque::new(),
            }),
        }
    }

    pub fn state(&self) -> CircuitState {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        self.refresh_open_to_half_open(&mut g, Instant::now());
        g.state
    }

    fn refresh_open_to_half_open(&self, g: &mut CircuitInner, now: Instant) {
        if g.state == CircuitState::Open {
            if let Some(opened) = g.opened_at {
                if now.duration_since(opened) >= Duration::from_secs(self.config.open_s) {
                    g.state = CircuitState::HalfOpen;
                    g.half_open_probes_used = 0;
                    g.half_open_successes = 0;
                }
            }
        }
    }

    fn prune_window(&self, g: &mut CircuitInner, now: Instant) {
        let window = Duration::from_secs(self.config.window_s.max(1));
        while let Some((ts, _)) = g.outcomes.front() {
            if now.duration_since(*ts) > window {
                g.outcomes.pop_front();
            } else {
                break;
            }
        }
    }

    pub fn allow_request(&self) -> bool {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        self.refresh_open_to_half_open(&mut g, now);
        match g.state {
            CircuitState::Closed => true,
            CircuitState::Open => false,
            CircuitState::HalfOpen => {
                if g.half_open_probes_used < self.config.half_open_probes.max(1) {
                    g.half_open_probes_used += 1;
                    true
                } else {
                    false
                }
            }
        }
    }

    pub fn record_success(&self) {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        self.refresh_open_to_half_open(&mut g, now);
        match g.state {
            CircuitState::HalfOpen => {
                g.half_open_successes += 1;
                if g.half_open_successes >= self.config.half_open_success_threshold.max(1) {
                    g.state = CircuitState::Closed;
                    g.opened_at = None;
                    g.outcomes.clear();
                    g.half_open_probes_used = 0;
                    g.half_open_successes = 0;
                }
            }
            CircuitState::Closed => {
                self.prune_window(&mut g, now);
                g.outcomes.push_back((now, false));
            }
            CircuitState::Open => {}
        }
    }

    /// Record a transport failure. **Permanent errors (`401`/`403`/`404`/`E_INVALID_CONFIG`)
    /// MUST bypass the failure window** so bad credentials surface immediately instead of
    /// silently tripping the breaker!
    pub fn record_failure(&self, err: &TransportError) {
        if err.permanent
            || self
                .config
                .permanent_error_codes
                .iter()
                .any(|c| c == &err.code)
        {
            return;
        }
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        self.refresh_open_to_half_open(&mut g, now);
        match g.state {
            CircuitState::HalfOpen => {
                g.state = CircuitState::Open;
                g.opened_at = Some(now);
                g.half_open_probes_used = 0;
                g.half_open_successes = 0;
            }
            CircuitState::Closed => {
                self.prune_window(&mut g, now);
                g.outcomes.push_back((now, true));
                let total = g.outcomes.len();
                if total >= self.config.minimum_volume.max(1) {
                    let fails = g.outcomes.iter().filter(|(_, f)| *f).count();
                    let rate = (fails as f64) / (total as f64);
                    if rate >= self.config.failure_rate_threshold {
                        g.state = CircuitState::Open;
                        g.opened_at = Some(now);
                    }
                }
            }
            CircuitState::Open => {}
        }
    }
}

// ---------------------------------------------------------------------------
// Bounded Priority Buffers (Patterns 7, 20, 60)
// ---------------------------------------------------------------------------

/// Shared notifier waking Pattern 60 writer threads immediately with zero polling sleep.
#[derive(Default)]
pub struct TxWakeup {
    seq: Mutex<u64>,
    cvar: Condvar,
}

impl TxWakeup {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn notify(&self) {
        let mut g = self.seq.lock().unwrap_or_else(|e| e.into_inner());
        *g = g.wrapping_add(1);
        self.cvar.notify_all();
    }

    pub fn current(&self) -> u64 {
        *self.seq.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn wait_timeout(&self, seen: u64, timeout: Duration) -> u64 {
        let g = self.seq.lock().unwrap_or_else(|e| e.into_inner());
        if *g != seen {
            return *g;
        }
        let (g2, _) = self
            .cvar
            .wait_timeout(g, timeout)
            .unwrap_or_else(|e| e.into_inner());
        *g2
    }
}

/// Bounded drop-oldest audio ring (`cap = 64` chunks) + O(1) generation flush + optional
/// bounded mic-replay buffer for seamless reconnect continuity.
pub struct AudioRing {
    cap: usize,
    replay_max_ms: u64,
    dropped_chunks: AtomicU64,
    inner: Mutex<AudioRingInner>,
    space: Condvar,
    wakeup: Arc<TxWakeup>,
}

struct AudioRingInner {
    queue: VecDeque<AudioChunk>,
    replay: VecDeque<AudioChunk>,
    replay_ms: u64,
}

impl AudioRing {
    pub fn new(cap: usize, replay_max_ms: u64, wakeup: Arc<TxWakeup>) -> Self {
        Self {
            cap: cap.max(1),
            replay_max_ms,
            dropped_chunks: AtomicU64::new(0),
            space: Condvar::new(),
            inner: Mutex::new(AudioRingInner {
                queue: VecDeque::with_capacity(cap.max(1)),
                replay: VecDeque::new(),
                replay_ms: 0,
            }),
            wakeup,
        }
    }

    /// Push a chunk; when full, drops the oldest chunk (fresh speech > stale buffered speech).
    /// Returns `true` if an older chunk was dropped.
    pub fn push_drop_oldest(&self, chunk: AudioChunk) -> bool {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let mut dropped = false;
        while g.queue.len() >= self.cap {
            g.queue.pop_front();
            self.dropped_chunks.fetch_add(1, Ordering::Relaxed);
            dropped = true;
        }
        if self.replay_max_ms > 0 {
            let d = chunk.duration_ms().max(1);
            g.replay.push_back(chunk.clone());
            g.replay_ms = g.replay_ms.saturating_add(d);
            while g.replay_ms > self.replay_max_ms {
                if let Some(old) = g.replay.pop_front() {
                    g.replay_ms = g.replay_ms.saturating_sub(old.duration_ms().max(1));
                } else {
                    break;
                }
            }
        }
        g.queue.push_back(chunk);
        drop(g);
        self.wakeup.notify();
        dropped
    }

    /// A whole checked turn can arrive faster than the writer can drain it.
    pub(super) fn wait_for_space(&self, timeout: Duration) -> bool {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let (g, _) = self.space.wait_timeout_while(g, timeout, |g| g.queue.len() >= self.cap)
            .unwrap_or_else(|e| e.into_inner());
        g.queue.len() < self.cap
    }

    pub fn pop_front(&self) -> Option<AudioChunk> {
        self.pop_fresh(0)
    }

    /// Pop next chunk whose generation is `>= min_gen`, discarding stale pre-barge-in audio.
    pub fn pop_fresh(&self, min_gen: u64) -> Option<AudioChunk> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        while let Some(chunk) = g.queue.pop_front() {
            self.space.notify_one();
            if chunk.generation >= min_gen && chunk.input_is_current() {
                return Some(chunk);
            }
            self.dropped_chunks.fetch_add(1, Ordering::Relaxed);
        }
        None
    }

    /// Discard all queued chunks strictly older than `min_gen`.
    pub fn flush_below_gen(&self, min_gen: u64) -> usize {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let before = g.queue.len();
        g.queue.retain(|c| c.generation >= min_gen);
        let removed = before.saturating_sub(g.queue.len());
        if removed > 0 { self.space.notify_all(); }
        self.dropped_chunks
            .fetch_add(removed as u64, Ordering::Relaxed);
        removed
    }

    pub fn drain_replay(&self) -> Vec<AudioChunk> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.replay_ms = 0;
        g.replay.drain(..).collect()
    }

    pub fn len(&self) -> usize {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).queue.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn dropped_count(&self) -> u64 {
        self.dropped_chunks.load(Ordering::Relaxed)
    }

    pub(super) fn discard_revoked_input(&self) {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let before = g.queue.len();
        g.queue.retain(AudioChunk::input_is_current);
        g.replay.retain(AudioChunk::input_is_current);
        g.replay_ms = g.replay.iter().map(|chunk| chunk.duration_ms().max(1)).sum();
        let removed = before - g.queue.len();
        if removed != 0 {
            self.space.notify_all();
            self.dropped_chunks.fetch_add(removed as u64, Ordering::Relaxed);
        }
    }

    pub fn clear(&self) {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let n = g.queue.len() as u64;
        g.queue.clear();
        self.space.notify_all();
        self.dropped_chunks.fetch_add(n, Ordering::Relaxed);
    }
}

/// Single-slot newest-wins screen frame mailbox with `Condvar` sequence wakeup.
pub struct LatestFrameMailbox {
    overwritten: AtomicU64,
    inner: Mutex<LatestFrameInner>,
    cvar: Condvar,
    wakeup: Arc<TxWakeup>,
}

struct LatestFrameInner {
    slot: Option<VideoFrame>,
    publish_seq: u64,
    closed: bool,
}

impl LatestFrameMailbox {
    pub fn new(wakeup: Arc<TxWakeup>) -> Self {
        Self {
            overwritten: AtomicU64::new(0),
            inner: Mutex::new(LatestFrameInner {
                slot: None,
                publish_seq: 0,
                closed: false,
            }),
            cvar: Condvar::new(),
            wakeup,
        }
    }

    /// Overwrites any unsent older JPEG frame. Never accumulates memory!
    pub fn publish(&self, frame: VideoFrame) -> u64 {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if g.slot.is_some() {
            self.overwritten.fetch_add(1, Ordering::Relaxed);
        }
        g.slot = Some(frame);
        g.publish_seq = g.publish_seq.wrapping_add(1);
        let seq = g.publish_seq;
        self.cvar.notify_all();
        drop(g);
        self.wakeup.notify();
        seq
    }

    pub fn take(&self) -> Option<VideoFrame> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.slot.take()
    }

    pub fn wait_newer_than(&self, last_seq: u64, timeout: Duration) -> Option<(u64, VideoFrame)> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let deadline = Instant::now() + timeout;
        while g.publish_seq == last_seq && !g.closed {
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() {
                return None;
            }
            let (g2, _) = self
                .cvar
                .wait_timeout(g, rem)
                .unwrap_or_else(|e| e.into_inner());
            g = g2;
        }
        g.slot.clone().map(|f| (g.publish_seq, f))
    }

    pub fn close(&self) {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.closed = true;
        self.cvar.notify_all();
    }

    pub fn has_frame(&self) -> bool {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .slot
            .is_some()
    }

    pub fn overwritten_count(&self) -> u64 {
        self.overwritten.load(Ordering::Relaxed)
    }
}

/// Bounded LRU(128) idempotency cache for `call_id` deduplication across socket rotation.
pub struct ToolCallDedup {
    cap: usize,
    inner: Mutex<DedupInner>,
}

struct DedupInner {
    order: VecDeque<String>,
    map: HashMap<String, Value>,
}

impl ToolCallDedup {
    pub fn new(cap: usize) -> Self {
        Self {
            cap: cap.max(1),
            inner: Mutex::new(DedupInner {
                order: VecDeque::with_capacity(cap.max(1)),
                map: HashMap::with_capacity(cap.max(1)),
            }),
        }
    }

    pub fn get(&self, call_id: &str) -> Option<Value> {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let val = g.map.get(call_id).cloned()?;
        if let Some(pos) = g.order.iter().position(|k| k == call_id) {
            g.order.remove(pos);
        }
        g.order.push_back(call_id.to_string());
        Some(val)
    }

    pub fn insert(&self, call_id: &str, result: Value) {
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if g.map.contains_key(call_id) {
            if let Some(pos) = g.order.iter().position(|k| k == call_id) {
                g.order.remove(pos);
            }
            g.order.push_back(call_id.to_string());
            g.map.insert(call_id.to_string(), result);
            return;
        }
        while g.order.len() >= self.cap {
            if let Some(oldest) = g.order.pop_front() {
                g.map.remove(&oldest);
            }
        }
        g.order.push_back(call_id.to_string());
        g.map.insert(call_id.to_string(), result);
    }

    pub fn len(&self) -> usize {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).map.len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

// ---------------------------------------------------------------------------
// Metrics & Unified Transport Trait
// ---------------------------------------------------------------------------

#[derive(Debug, Default)]
pub struct RealtimeSessionMetrics {
    pub frames_sent: AtomicU64,
    pub audio_chunks_sent: AtomicU64,
    pub audio_dropped: AtomicU64,
    pub video_frames_sent: AtomicU64,
    pub tool_calls: AtomicU64,
    pub tool_dedup_hits: AtomicU64,
    pub reconnects: AtomicU64,
    pub keepalives_sent: AtomicU64,
    pub cancelled_responses: AtomicU64,
}

impl RealtimeSessionMetrics {
    pub fn snapshot_json(&self) -> Value {
        serde_json::json!({
            "frames_sent": self.frames_sent.load(Ordering::Relaxed),
            "audio_chunks_sent": self.audio_chunks_sent.load(Ordering::Relaxed),
            "audio_dropped": self.audio_dropped.load(Ordering::Relaxed),
            "video_frames_sent": self.video_frames_sent.load(Ordering::Relaxed),
            "tool_calls": self.tool_calls.load(Ordering::Relaxed),
            "tool_dedup_hits": self.tool_dedup_hits.load(Ordering::Relaxed),
            "reconnects": self.reconnects.load(Ordering::Relaxed),
            "keepalives_sent": self.keepalives_sent.load(Ordering::Relaxed),
            "cancelled_responses": self.cancelled_responses.load(Ordering::Relaxed),
        })
    }
}

pub type RealtimeEventReceiver = std::sync::mpsc::Receiver<RealtimeEvent>;

/// A correlated event for the aligned-unit session. A commit follows all of
/// that unit's tool calls, including when the unit produced no proposal.
#[derive(Debug)]
pub enum OmniEvent {
    Event(RealtimeEvent),
    Committed { input_id: String },
}

struct QueuedOmniEvent {
    event: OmniEvent,
    lifetime: Option<OmniInputLifetime>,
    scoped: bool,
}

#[derive(Default)]
struct OmniQueue {
    events: VecDeque<QueuedOmniEvent>,
    finished: bool,
}

pub(super) struct OmniEventQueue {
    queue: Mutex<OmniQueue>,
    ready: Condvar,
    lifetime: TurnCancelToken,
    cancel: TurnCancelToken,
}

impl OmniEventQueue {
    const CAPACITY: usize = 64;

    pub(super) fn new(cancel: TurnCancelToken) -> (Arc<Self>, OmniEventReceiver) {
        let queue = Arc::new(Self {
            queue: Mutex::default(),
            ready: Condvar::new(),
            lifetime: TurnCancelToken::new(),
            cancel,
        });
        (queue.clone(), OmniEventReceiver(queue))
    }

    pub(super) fn push(&self, event: OmniEvent, lifetime: Option<OmniInputLifetime>) -> bool {
        self.push_batch(std::iter::once(event), lifetime)
    }

    pub(super) fn push_unit(
        &self,
        events: impl Iterator<Item = OmniEvent>,
        lifetime: OmniInputLifetime,
    ) -> bool {
        self.push_batch(events, Some(lifetime))
    }

    fn push_batch(
        &self,
        events: impl Iterator<Item = OmniEvent>,
        lifetime: Option<OmniInputLifetime>,
    ) -> bool {
        let mut queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        fn audio(event: &OmniEvent) -> bool {
            matches!(event, OmniEvent::Event(RealtimeEvent::AudioOut { .. }))
        }
        fn state(event: &OmniEvent) -> bool {
            matches!(event, OmniEvent::Event(RealtimeEvent::UserActivity { .. }))
        }
        for event in events {
            let terminal = matches!(
                event,
                OmniEvent::Event(
                    RealtimeEvent::Closed { .. } | RealtimeEvent::Error { fatal: true, .. }
                )
            );
            if queue.finished || (!terminal && !self.is_current()) {
                return false;
            }
            if state(&event) {
                queue.events.retain(|queued| !state(&queued.event));
            }
            if queue.events.len() == Self::CAPACITY {
                if let Some(oldest_audio) =
                    queue.events.iter().position(|queued| audio(&queued.event))
                {
                    queue.events.remove(oldest_audio);
                } else if audio(&event) || state(&event) {
                    continue;
                } else {
                    // Losing a transcript, proposal or commit would be ambiguous.
                    // Discard every scoped event before the receiver can dequeue.
                    self.lifetime.cancel("aligned event queue overflowed");
                    queue.events.retain(|queued| !queued.scoped);
                    return false;
                }
            }
            queue.events.push_back(QueuedOmniEvent {
                event,
                lifetime: lifetime.clone(),
                scoped: !terminal,
            });
        }
        self.ready.notify_one();
        true
    }

    pub(super) fn revoke(&self) {
        let mut queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        self.lifetime.cancel("aligned backend closed");
        queue.events.retain(|queued| !queued.scoped);
        self.ready.notify_one();
    }

    pub(super) fn is_current(&self) -> bool {
        !self.lifetime.is_cancelled() && !self.cancel.is_cancelled()
    }

    pub(super) fn finish(&self) {
        let mut queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        queue.finished = true;
        self.ready.notify_one();
    }
}

pub struct OmniEventReceiver(Arc<OmniEventQueue>);

impl std::fmt::Debug for OmniEventReceiver {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OmniEventReceiver").finish_non_exhaustive()
    }
}

impl OmniEventReceiver {
    pub(crate) fn is_current(&self) -> bool {
        self.0.is_current()
    }

    pub(crate) fn input_lifetime(&self) -> TurnCancelToken {
        self.0.lifetime.clone()
    }

    pub(crate) fn while_current<T>(&self, action: impl FnOnce() -> T) -> Option<T> {
        TurnCancelToken::while_current([&self.0.cancel, &self.0.lifetime], action)
    }

    pub fn recv_aligned_timeout(
        &self,
        timeout: Duration,
    ) -> Result<OmniEvent, mpsc::RecvTimeoutError> {
        let mut queue = self.0.queue.lock().unwrap_or_else(|e| e.into_inner());
        let started = Instant::now();
        loop {
            while let Some(queued) = queue.events.pop_front() {
                if (queued.scoped && !self.is_current()) || queued
                    .lifetime
                    .is_some_and(|lifetime| !lifetime.is_current())
                {
                    continue;
                }
                return Ok(queued.event);
            }
            if queue.finished || self.0.cancel.is_cancelled() {
                return Err(mpsc::RecvTimeoutError::Disconnected);
            }
            let remaining = timeout.saturating_sub(started.elapsed());
            if remaining.is_zero() {
                return Err(mpsc::RecvTimeoutError::Timeout);
            }
            queue = self
                .0
                .ready
                .wait_timeout(queue, remaining)
                .unwrap_or_else(|e| e.into_inner())
                .0;
        }
    }

    #[cfg(test)]
    pub(crate) fn recv_timeout(
        &self,
        timeout: Duration,
    ) -> Result<RealtimeEvent, mpsc::RecvTimeoutError> {
        let started = Instant::now();
        loop {
            if let OmniEvent::Event(event) =
                self.recv_aligned_timeout(timeout.saturating_sub(started.elapsed()))?
            {
                return Ok(event);
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn try_recv(&self) -> Result<RealtimeEvent, mpsc::TryRecvError> {
        self.recv_timeout(Duration::ZERO)
            .map_err(|error| match error {
                mpsc::RecvTimeoutError::Timeout => mpsc::TryRecvError::Empty,
                mpsc::RecvTimeoutError::Disconnected => mpsc::TryRecvError::Disconnected,
            })
    }
}

/// Unified session contract (`Pattern 32`). Zero vendor names, zero closed enums.
pub trait RealtimeTransport: Send + Sync {
    fn adapter_id(&self) -> &str;
    fn descriptor(&self) -> &TransportAdapterDescriptor;

    fn connect(
        &self,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        creds: Arc<dyn CredentialProvider>,
        cancel: TurnCancelToken,
    ) -> Result<RealtimeEventReceiver, TransportError>;

    /// Opens the same realtime session for aligned, locally masked inputs. Only
    /// trusted observation and reversible proposal handlers belong in `tools`.
    fn connect_omni(
        &self,
        _scope: OmniSessionScope,
        _system_prompt: &str,
        _tools: &[LiveToolSpec],
        _creds: Arc<dyn CredentialProvider>,
        _cancel: TurnCancelToken,
    ) -> Result<OmniEventReceiver, TransportError> {
        Err(TransportError::permanent("E_OMNI_UNSUPPORTED", "aligned media is unsupported", "Select a qualified omni route"))
    }

    /// Wait for the FC peer to acknowledge all preceding control frames.
    fn flush_omni_receipt(&self, _timeout: Duration) -> Result<(), TransportError> {
        Err(TransportError::permanent(
            "E_OMNI_UNSUPPORTED", "aligned receipts are unsupported", "Select a qualified omni route",
        ))
    }

    fn try_send_named_omni_unit(&self, _id: &str, unit: OmniUnit) -> Result<(), TransportError> {
        self.try_send_omni_unit(unit)
    }

    fn try_send_omni_unit(&self, _unit: OmniUnit) -> Result<(), TransportError> {
        Err(TransportError::permanent("E_OMNI_UNSUPPORTED", "aligned media is unsupported", "Select a qualified omni route"))
    }

    /// Only a worker replaying a checked turn waits. Live microphone input never does.
    fn wait_for_audio_space(&self, timeout: Duration) -> bool;

    /// Remove revoked microphone audio from the writer and its reconnect buffer.
    fn discard_revoked_input(&self) {}

    /// Non-blocking ingress — NEVER blocks the caller thread (Pattern 20).
    fn try_send_audio(&self, chunk: AudioChunk) -> Result<(), TransportError>;
    /// Single-slot newest-wins coalescing mailbox; returns `true` if accepted.
    fn offer_frame(&self, frame: VideoFrame) -> bool;
    /// Reliable control lane (text note, delegated job completion, tool result).
    fn send_text(&self, text: &str) -> Result<(), TransportError>;
    fn send_tool_result(
        &self,
        call_id: &str,
        name: &str,
        result: &Value,
        is_error: bool,
    ) -> Result<(), TransportError>;
    /// Barge-in / explicit stop: flush outbound audio & notify upstream if supported.
    fn cancel_response(&self, reason: &str) -> Result<(), TransportError>;
    fn close(&self, code: u16, reason: &str);
    fn is_connected(&self) -> bool;

    fn metrics(&self) -> Value {
        serde_json::json!({})
    }
}

// ---------------------------------------------------------------------------
// Open Registry (Pattern 81 + Pattern 39)
// ---------------------------------------------------------------------------

pub type DialectFactory = Arc<
    dyn Fn(TransportAdapterDescriptor, Arc<CircuitBreaker>) -> Arc<dyn RealtimeTransport>
        + Send
        + Sync,
>;

pub struct TransportRegistry {
    catalog: TransportCatalog,
    dialects: HashMap<String, DialectFactory>,
    breakers: Mutex<HashMap<String, Arc<CircuitBreaker>>>,
}

impl TransportRegistry {
    pub fn new(catalog: TransportCatalog) -> Self {
        Self {
            catalog,
            dialects: HashMap::new(),
            breakers: Mutex::new(HashMap::new()),
        }
    }

    pub fn catalog(&self) -> &TransportCatalog {
        &self.catalog
    }

    pub fn register_dialect(&mut self, dialect_id: impl Into<String>, factory: DialectFactory) {
        self.dialects.insert(dialect_id.into(), factory);
    }

    pub fn register_adapter_descriptor(&mut self, desc: TransportAdapterDescriptor) {
        self.catalog.adapters.insert(desc.id.clone(), desc);
    }

    pub fn descriptor(&self, adapter_id: &str) -> Option<&TransportAdapterDescriptor> {
        self.catalog.adapters.get(adapter_id)
    }

    pub fn circuit_breaker(&self, desc: &TransportAdapterDescriptor) -> Arc<CircuitBreaker> {
        let mut g = self.breakers.lock().unwrap_or_else(|e| e.into_inner());
        g.entry(desc.id.clone())
            .or_insert_with(|| Arc::new(CircuitBreaker::new(desc.circuit_breaker.clone())))
            .clone()
    }

    /// Resolve a requested mode/adapter ID (`"auto"`, `"cascaded_duplex"`, `"gpt_live"`,
    /// custom JSON `"acme_omni_ws"`, etc.) to an enabled descriptor.
    pub fn resolve_descriptor(&self, requested: Option<&str>) -> Result<TransportAdapterDescriptor, TransportError> {
        let raw = requested
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&self.catalog.default_mode);
        let key = if raw == self.catalog.auto_mode_alias || raw == "auto" {
            self.catalog.auto_resolution.local_voice_adapter.as_str()
        } else {
            raw
        };
        let desc = self.catalog.adapters.get(key).ok_or_else(|| {
            TransportError::permanent(
                "E_INVALID_CONFIG",
                format!("unknown transport adapter '{key}'"),
                "Check transport-adapters.json or register the adapter dynamically",
            )
        })?;
        if !desc.enabled {
            return Err(TransportError::permanent(
                "E_ADAPTER_DISABLED",
                format!("transport adapter '{key}' is disabled in transport-adapters.json"),
                "Enable the adapter in transport-adapters.json or pick another mode",
            ));
        }
        if !desc.allows_live_start {
            return Err(TransportError::permanent(
                "E_LIVE_REFUSED",
                desc.refusal_error
                    .clone()
                    .unwrap_or_else(|| format!("adapter '{key}' refuses live_start")),
                "Select a duplex transport adapter",
            ));
        }
        Ok(desc.clone())
    }

    /// Instantiate a `RealtimeTransport` for `requested` using open string-keyed dialect factories.
    pub fn resolve(&self, requested: Option<&str>) -> Result<Arc<dyn RealtimeTransport>, TransportError> {
        self.instantiate(self.resolve_descriptor(requested)?)
    }

    /// Aligned sessions opt in independently of the legacy voice live_start
    /// switch. The caller still has to authorize scope via connect_omni.
    pub(crate) fn resolve_omni(&self, adapter_id: &str) -> Result<Arc<dyn RealtimeTransport>, TransportError> {
        let desc = self.descriptor(adapter_id).filter(|desc| desc.enabled).ok_or_else(|| {
            TransportError::permanent("E_OMNI_UNSUPPORTED", "Aligned adapter is unavailable", "Select a qualified omni route")
        })?;
        self.instantiate(desc.clone())
    }

    fn instantiate(&self, desc: TransportAdapterDescriptor) -> Result<Arc<dyn RealtimeTransport>, TransportError> {
        let dialect = desc.effective_dialect().to_string();
        let factory = self.dialects.get(&dialect).ok_or_else(|| {
            TransportError::permanent(
                "E_UNKNOWN_DIALECT",
                format!("no dialect registered for '{dialect}' (adapter '{}')", desc.id),
                "Call register_dialect() before resolving this adapter",
            )
        })?;
        let cb = self.circuit_breaker(&desc);
        Ok(factory(desc, cb))
    }

    /// Resolve + connect with Pattern 62 `CircuitBreaker` failover to `fallback_adapter`.
    /// Permanent errors (`E_AUTH_401`, `E_AUTH_403`, `E_NOT_FOUND_404`, `E_INVALID_CONFIG`) bypass
    /// failover suppression and surface immediately unless `allow_fallback_on_permanent` is true.
    pub fn connect_with_failover(
        &self,
        requested: Option<&str>,
        system_prompt: &str,
        tools: &[LiveToolSpec],
        creds: Arc<dyn CredentialProvider>,
        cancel: TurnCancelToken,
    ) -> Result<(Arc<dyn RealtimeTransport>, RealtimeEventReceiver, Option<String>, Option<String>), TransportError> {
        if cancel.is_cancelled() {
            return Err(TransportError::cancelled());
        }
        let primary = self.resolve(requested)?;
        let primary_id = primary.adapter_id().to_string();
        let primary_desc = primary.descriptor().clone();
        let cb = self.circuit_breaker(&primary_desc);

        if !cb.allow_request() {
            if let Some(fb_id) = primary_desc.effective_fallback() {
                if fb_id != primary_id {
                    let fb = self.resolve(Some(fb_id))?;
                    let rx = fb.connect(system_prompt, tools, creds, cancel)?;
                    return Ok((
                        fb,
                        rx,
                        Some(primary_id.clone()),
                        Some(format!("circuit_open:{primary_id}")),
                    ));
                }
            }
            return Err(TransportError::circuit_open(&primary_id));
        }

        match primary.connect(system_prompt, tools, Arc::clone(&creds), cancel.clone()) {
            Ok(rx) => {
                cb.record_success();
                Ok((primary, rx, None, None))
            }
            Err(err) => {
                // A stopped attempt is not a provider failure or a reason to dial a fallback.
                if cancel.is_cancelled() {
                    return Err(err);
                }
                cb.record_failure(&err);
                if !err.permanent {
                    if let Some(fb_id) = primary_desc.effective_fallback() {
                        if fb_id != primary_id {
                            if let Ok(fb) = self.resolve(Some(fb_id)) {
                                if let Ok(rx) = fb.connect(system_prompt, tools, creds, cancel) {
                                    return Ok((
                                        fb,
                                        rx,
                                        Some(primary_id),
                                        Some(err.code),
                                    ));
                                }
                            }
                        }
                    }
                }
                Err(err)
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Active Tool Guard Helpers (denial_count + mutation serialization)
// ---------------------------------------------------------------------------

/// Shared non-blocking live tool coordinator state (`act_lock` + `denial_count` + `LRU(128)` dedup).
pub struct LiveToolState {
    pub act_lock: Mutex<()>,
    pub denial_count: AtomicU64,
    pub dedup: ToolCallDedup,
    pub heard_stop: AtomicBool,
    pub metrics: Arc<RealtimeSessionMetrics>,
}

impl LiveToolState {
    pub fn new(dedup_cap: usize, metrics: Arc<RealtimeSessionMetrics>) -> Self {
        Self {
            act_lock: Mutex::new(()),
            denial_count: AtomicU64::new(0),
            dedup: ToolCallDedup::new(dedup_cap),
            heard_stop: AtomicBool::new(false),
            metrics,
        }
    }

    pub fn current_denial_count(&self) -> u64 {
        self.denial_count.load(Ordering::Acquire)
    }

    pub fn bump_denial_count(&self) -> u64 {
        self.denial_count.fetch_add(1, Ordering::AcqRel) + 1
    }
}
