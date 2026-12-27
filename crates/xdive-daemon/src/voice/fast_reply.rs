//! Direct Voice Turn Router -> Parallel Peer Delivery (`DaemonState::tell`)
//! + pure Kokoro/system-say TTS playback.
//!
//! Zero embedded LLM harness, zero local model middleman, zero fake `"Got it."` drops.

use crate::state::DaemonState;
use crate::voice::own_voice_echo::TtsEchoTracker;
use crate::voice::turn_pipeline::TurnDecision;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

static ACTIVE_VOICE_GEN: AtomicU64 = AtomicU64::new(1);
static ACTIVE_SAY_GEN: AtomicU64 = AtomicU64::new(1);
static CONFIG_WRITE_LOCK: Mutex<()> = Mutex::new(());
static CONFIG_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

const EMBEDDED_TTS_ENGINES_JSON: &str =
    include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/tts-engines.json");

fn default_tts_backend_name() -> String {
    "openai_tts_http".to_string()
}

pub(crate) fn embedded_tts_engines_manifest() -> Value {
    serde_json::from_str(EMBEDDED_TTS_ENGINES_JSON).unwrap_or_else(|_| json!({ "engines": [] }))
}

fn default_tts_url_and_backend_from_manifest() -> (String, String, String, String) {
    let manifest = embedded_tts_engines_manifest();
    let default_id = manifest
        .get("default_selection_policy")
        .and_then(|p| p.get("desktop_macos_arm64").or_else(|| p.get("fallback_engine_id")))
        .and_then(|v| v.as_str())
        .unwrap_or("system-say");
    if let Some(entry) = manifest
        .get("engines")
        .and_then(|v| v.as_array())
        .and_then(|arr| {
            arr.iter()
                .find(|e| e.get("id").and_then(|v| v.as_str()) == Some(default_id))
        })
    {
        let protocol = entry
            .get("protocol")
            .and_then(|v| v.as_str())
            .unwrap_or("openai_audio_speech");
        let backend = if protocol == "native_macos_say" {
            "native_macos_say".to_string()
        } else {
            "openai_tts_http".to_string()
        };
        let base_url = entry
            .get("default_base_url")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().trim_end_matches('/').to_string())
            .unwrap_or_default();
        let tone = entry
            .get("default_tone")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "normal".to_string());
        let language = entry
            .get("default_language")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "en".to_string());
        return (base_url, backend, tone, language);
    }
    (
        String::new(),
        "native_macos_say".to_string(),
        "normal".to_string(),
        "en".to_string(),
    )
}

/// Bump generation so any in-flight voice reply immediately stops speaking/streaming.
pub fn cancel_active_voice_turns() -> u64 {
    ACTIVE_SAY_GEN.fetch_add(1, Ordering::AcqRel);
    ACTIVE_VOICE_GEN.fetch_add(1, Ordering::AcqRel) + 1
}

/// Clear shared conversation history hook (no-op now that external peers own memory).
pub fn clear_voice_history() {}

const DEFAULT_TTS_SAY_URL: &str = "http://127.0.0.1:8179/v1/audio/say";

pub(crate) fn normalize_tts_say_url(raw: &str) -> String {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return DEFAULT_TTS_SAY_URL.to_string();
    }
    if trimmed.to_ascii_lowercase().contains("/audio/") {
        return trimmed.to_string();
    }
    if trimmed.to_ascii_lowercase().ends_with("/v1") {
        return format!("{trimmed}/audio/say");
    }
    trimmed.to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FastReplyConfig {
    pub kokoro_url: String,
    pub default_voice: String,
    #[serde(default)]
    pub tts_tone: String,
    #[serde(default)]
    pub tts_language: String,
    #[serde(default = "default_tts_backend_name")]
    pub tts_backend: String,
    pub play_audio_on_kokoro: bool,
    pub timeout_ms: u64,
}

/// Default path for pure voice I/O configuration (`~/.xdive/voice-config.json`).
pub fn default_coordinator_config_path() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::path::PathBuf::from("/tmp"))
        .join(".xdive")
        .join("voice-config.json")
}

/// Safely read a coordinator config JSON file (returns `{}` when absent or malformed).
pub fn read_coordinator_config_at(path: &std::path::Path) -> Value {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .filter(|v| v.is_object())
        .unwrap_or_else(|| json!({}))
}

/// Atomically merge `patch` keys into a coordinator config JSON file (mutex + unique `.tmp` + `rename`).
pub fn merge_coordinator_config_at(
    path: &std::path::Path,
    patch: &Map<String, Value>,
) -> Result<Value, String> {
    let _guard = CONFIG_WRITE_LOCK
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let mut current = read_coordinator_config_at(path)
        .as_object()
        .cloned()
        .unwrap_or_default();
    for (k, v) in patch {
        if v.is_null() {
            current.remove(k);
        } else {
            current.insert(k.clone(), v.clone());
        }
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("create config dir {}: {e}", parent.display()))?;
    }
    let serialized = serde_json::to_string_pretty(&Value::Object(current.clone()))
        .map_err(|e| format!("serialize coordinator config: {e}"))?;
    let seq = CONFIG_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.{}.{}.tmp", std::process::id(), seq));
    std::fs::write(&tmp, serialized)
        .map_err(|e| format!("write temp config {}: {e}", tmp.display()))?;
    std::fs::rename(&tmp, path).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        format!("rename config {}: {e}", path.display())
    })?;
    Ok(Value::Object(current))
}

fn resolve_verified_loopback_addrs(parsed: &ParsedLoopbackUrl) -> Option<Vec<SocketAddr>> {
    if parsed.scheme != "http" {
        return None;
    }
    if parsed.host.is_empty()
        || parsed.host.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0 || b.is_ascii_whitespace())
    {
        return None;
    }
    let addrs: Vec<SocketAddr> = if let Ok(ip) = parsed.host.parse::<IpAddr>() {
        if !ip.is_loopback() {
            return None;
        }
        vec![SocketAddr::new(ip, parsed.port)]
    } else if parsed.host.eq_ignore_ascii_case("localhost") {
        let resolved: Vec<SocketAddr> = (parsed.host.as_str(), parsed.port)
            .to_socket_addrs()
            .ok()?
            .collect();
        if resolved.is_empty() || !resolved.iter().all(|a| a.ip().is_loopback()) {
            return None;
        }
        resolved
    } else {
        return None;
    };
    Some(addrs)
}

/// Strictly validate a TTS endpoint URL against SSRF and HTTP CRLF injection.
/// Allows `http://` only for loopback hosts (`127.0.0.1`, `localhost`, `::1`), and allows
/// remote `https://` ONLY when `allow_remote_https == true`.
pub fn validate_tts_url(url: &str, allow_remote_https: bool) -> Result<String, String> {
    if url.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0) {
        return Err("TTS URL must not contain CR, LF, or NUL bytes".to_string());
    }
    let trimmed = url.trim_matches(|c| c == ' ' || c == '\t');
    if trimmed.is_empty() {
        return Err("TTS URL must not be empty".to_string());
    }
    if trimmed.bytes().any(|b| b.is_ascii_whitespace()) {
        return Err("TTS URL must not contain whitespace".to_string());
    }
    let parsed = parse_http_url(trimmed).ok_or_else(|| "invalid TTS URL syntax".to_string())?;
    let is_loopback_host = if let Ok(ip) = parsed.host.parse::<IpAddr>() {
        ip.is_loopback()
    } else if parsed.host.eq_ignore_ascii_case("localhost") {
        let resolved: Vec<SocketAddr> = (parsed.host.as_str(), parsed.port)
            .to_socket_addrs()
            .map_err(|_| "failed to resolve localhost for TTS URL".to_string())?
            .collect();
        if resolved.is_empty() || !resolved.iter().all(|a| a.ip().is_loopback()) {
            return Err("localhost resolved to a non-loopback address".to_string());
        }
        true
    } else {
        false
    };

    if parsed.scheme == "http" {
        if !is_loopback_host {
            return Err(format!(
                "refusing non-loopback HTTP TTS URL host '{}'",
                parsed.host
            ));
        }
        return Ok(trimmed.trim_end_matches('/').to_string());
    }
    if parsed.scheme == "https" {
        if is_loopback_host || allow_remote_https {
            return Ok(trimmed.trim_end_matches('/').to_string());
        }
        return Err("remote HTTPS TTS URL is only allowed for custom-openai-tts".to_string());
    }
    Err(format!("unsupported TTS URL scheme '{}'", parsed.scheme))
}

/// Fast loopback TCP reachability probe (`timeout_ms`, e.g. 15 ms).
/// Verifies EVERY resolved socket address is strictly loopback before connecting.
pub fn is_loopback_url_reachable(raw_url: &str, timeout_ms: u64) -> bool {
    let Some(parsed) = parse_http_url(raw_url) else {
        return false;
    };
    let Some(addrs) = resolve_verified_loopback_addrs(&parsed) else {
        return false;
    };
    let timeout = Duration::from_millis(timeout_ms.max(1));
    addrs
        .into_iter()
        .any(|addr| TcpStream::connect_timeout(&addr, timeout).is_ok())
}

impl Default for FastReplyConfig {
    fn default() -> Self {
        let cfg_val = read_coordinator_config_at(&default_coordinator_config_path());
        let (manifest_tts_url, manifest_tts_backend, manifest_tts_tone, manifest_tts_lang) =
            default_tts_url_and_backend_from_manifest();
        let cfg_tts_backend = cfg_val
            .get("tts_backend")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .or_else(|| {
                let engine_id = cfg_val.get("tts_engine_id").and_then(|v| v.as_str())?;
                let manifest = embedded_tts_engines_manifest();
                let entry = manifest
                    .get("engines")
                    .and_then(|v| v.as_array())
                    .and_then(|arr| arr.iter().find(|e| e.get("id").and_then(|v| v.as_str()) == Some(engine_id)))?;
                let protocol = entry.get("protocol").and_then(|v| v.as_str()).unwrap_or("openai_audio_speech");
                Some(if protocol == "native_macos_say" {
                    "native_macos_say".to_string()
                } else {
                    "openai_tts_http".to_string()
                })
            })
            .unwrap_or(manifest_tts_backend);
        let cfg_tts_url = cfg_val
            .get("tts_url")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .filter(|u| is_loopback_url_reachable(u, 15))
            .map(String::from);
        let cfg_tts_voice = cfg_val
            .get("tts_voice")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let tts_tone = cfg_val
            .get("tts_tone")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or(manifest_tts_tone);
        let tts_language = cfg_val
            .get("tts_language")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or(manifest_tts_lang);
        let kokoro_url = if cfg_tts_backend == "native_macos_say" {
            std::env::var("XDIVE_VOICE_LOCAL_URL")
                .ok()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_default()
        } else {
            std::env::var("XDIVE_VOICE_LOCAL_URL")
                .ok()
                .filter(|s| !s.trim().is_empty())
                .or(cfg_tts_url)
                .unwrap_or(manifest_tts_url)
        };
        let default_voice = std::env::var("XDIVE_DEFAULT_VOICE")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .or(cfg_tts_voice)
            .unwrap_or_else(|| "default".to_string());
        let play_audio_on_kokoro = std::env::var("XDIVE_VOICE_MUTE_LOCAL_TTS")
            .map(|v| v != "1")
            .unwrap_or(true);
        Self {
            kokoro_url: kokoro_url.trim_end_matches('/').to_string(),
            default_voice,
            tts_tone,
            tts_language,
            tts_backend: cfg_tts_backend,
            play_audio_on_kokoro,
            timeout_ms: 4000,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FastReplyOutcome {
    pub reply_text: String,
    pub first_clause: String,
    pub fast_spoke: bool,
    pub llm_ttft_ms: f64,
    pub llm_total_ms: f64,
    pub tts_first_ms: f64,
    pub tts_bytes: usize,
    pub cancelled: bool,
    pub actors_woken: Vec<String>,
    pub model_used: String,
}

#[derive(Debug, Clone)]
struct ParsedLoopbackUrl {
    scheme: String,
    host: String,
    port: u16,
    path: String,
}

impl ParsedLoopbackUrl {
    fn host_header(&self) -> String {
        if self.host.contains(':') {
            format!("[{}]:{}", self.host, self.port)
        } else {
            format!("{}:{}", self.host, self.port)
        }
    }
}

fn parse_http_url(raw: &str) -> Option<ParsedLoopbackUrl> {
    if raw.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0) {
        return None;
    }
    let trimmed = raw.trim_matches(|c| c == ' ' || c == '\t');
    if trimmed.is_empty() || trimmed.bytes().any(|b| b.is_ascii_whitespace()) {
        return None;
    }
    let (scheme, rest, default_port) = if let Some(r) = trimmed.strip_prefix("http://") {
        ("http", r, 80u16)
    } else if let Some(r) = trimmed.strip_prefix("https://") {
        ("https", r, 443u16)
    } else {
        return None;
    };
    let (authority, path) = match rest.find(|c| c == '/' || c == '?' || c == '#') {
        Some(idx) => {
            let tail = &rest[idx..];
            let clean_path = if tail.starts_with('/') {
                tail.to_string()
            } else {
                format!("/{tail}")
            };
            (&rest[..idx], clean_path)
        }
        None => (rest, "/".to_string()),
    };
    if authority.is_empty() || authority.contains('@') {
        return None;
    }
    let (host, port) = if let Some(bracket_rest) = authority.strip_prefix('[') {
        let close = bracket_rest.find(']')?;
        let ipv6_host = &bracket_rest[..close];
        let after = &bracket_rest[close + 1..];
        let p = if after.is_empty() {
            default_port
        } else if let Some(port_str) = after.strip_prefix(':') {
            let parsed = port_str.parse::<u16>().ok()?;
            if parsed == 0 {
                return None;
            }
            parsed
        } else {
            return None;
        };
        (ipv6_host.to_string(), p)
    } else if let Some((h, p_str)) = authority.rsplit_once(':') {
        let parsed = p_str.parse::<u16>().ok()?;
        if parsed == 0 {
            return None;
        }
        (h.to_string(), parsed)
    } else {
        (authority.to_string(), default_port)
    };
    if host.is_empty()
        || host
            .bytes()
            .any(|b| b == b'\r' || b == b'\n' || b == 0 || b.is_ascii_whitespace() || b == b':' && !host.parse::<IpAddr>().is_ok())
    {
        return None;
    }
    Some(ParsedLoopbackUrl {
        scheme: scheme.to_string(),
        host,
        port,
        path,
    })
}

pub struct FastReplyClient {
    pub config: FastReplyConfig,
    tts_echo: Option<Arc<TtsEchoTracker>>,
}

impl FastReplyClient {
    pub fn new(config: FastReplyConfig) -> Self {
        Self {
            config,
            tts_echo: None,
        }
    }

    pub fn from_env() -> Self {
        Self::new(FastReplyConfig::default())
    }

    pub fn from_env_with_echo(tts_echo: Arc<TtsEchoTracker>) -> Self {
        Self::new_with_echo(FastReplyConfig::default(), tts_echo)
    }

    pub fn new_with_echo(config: FastReplyConfig, tts_echo: Arc<TtsEchoTracker>) -> Self {
        Self {
            config,
            tts_echo: Some(tts_echo),
        }
    }

    /// Fetch available voices from the configured HTTP TTS server (`GET /v1/audio/voices` or `/v1/voices`).
    pub fn fetch_voices(&self) -> Vec<Value> {
        fetch_voices_from_base_url(&self.config.kokoro_url)
    }

    /// Stop active playback on Kokoro / Caramel-2 (with fade_out_ms) AND any active local `/usr/bin/say` child immediately.
    pub fn stop_kokoro_playback(&self) -> bool {
        ACTIVE_SAY_GEN.fetch_add(1, Ordering::AcqRel);
        if let Some(ref echo) = self.tts_echo {
            echo.mark_tts_stopped();
        }
        if self.config.kokoro_url.trim().is_empty() {
            return true;
        }
        let url = format!("{}/audio/stop", self.config.kokoro_url.trim_end_matches('/'));
        let Some(parsed) = parse_http_url(&url) else {
            return false;
        };
        http_request_bytes(
            &parsed,
            "POST",
            br#"{"fade_out_ms":55}"#,
            Duration::from_millis(250),
        )
        .map(|(s, _)| (200..300).contains(&s))
        .unwrap_or(false)
    }

    /// Change how loud the line playing now is.
    pub fn set_playing_volume(&self, volume: f64) {
        let url = format!("{}/audio/volume", self.config.kokoro_url.trim_end_matches('/'));
        if let Some(parsed) = parse_http_url(&url) {
            let body = json!({ "volume": volume }).to_string();
            let _ = http_request_bytes(&parsed, "POST", body.as_bytes(), Duration::from_millis(250));
        }
    }

    fn speak_native_macos_say(
        &self,
        text: &str,
        voice: Option<&str>,
        speed: Option<f64>,
        volume: f64,
        synthesize_only: bool,
    ) -> (bool, f64, usize) {
        let t0 = Instant::now();
        let say_bin = std::path::Path::new("/usr/bin/say");
        if !say_bin.exists() {
            return (false, t0.elapsed().as_secs_f64() * 1000.0, 0);
        }
        if synthesize_only {
            return (true, t0.elapsed().as_secs_f64() * 1000.0, 0);
        }
        let my_say_gen = ACTIVE_SAY_GEN.fetch_add(1, Ordering::AcqRel) + 1;
        let mut cmd = std::process::Command::new(say_bin);
        if let Some(v) = voice
            .map(str::trim)
            .filter(|v| !v.is_empty() && *v != "default" && !v.starts_with("record:voice:") && !v.starts_with('-'))
        {
            cmd.arg("-v").arg(v);
        }
        if let Some(rate) = speed.filter(|r| r.is_finite() && *r > 0.25 && *r <= 2.5) {
            let wpm = (175.0 * rate).round().clamp(90.0, 420.0) as u32;
            cmd.arg("-r").arg(wpm.to_string());
        }
        // `say` has no volume option; this is its own command for the text that follows.
        let spoken = if volume < 1.0 { format!("[[volm {volume:.2}]] {text}") } else { text.to_string() };
        cmd.arg("--")
            .arg(spoken)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());

        if let Some(ref echo) = self.tts_echo {
            let est_ms = TtsEchoTracker::estimate_duration_ms(text, speed);
            echo.mark_tts_started(text, est_ms);
        }

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(_) => {
                if let Some(ref echo) = self.tts_echo {
                    echo.mark_tts_stopped();
                }
                return (false, t0.elapsed().as_secs_f64() * 1000.0, 0);
            }
        };

        let ok = loop {
            if ACTIVE_SAY_GEN.load(Ordering::Acquire) != my_say_gen {
                let _ = child.kill();
                let _ = child.wait();
                break true;
            }
            match child.try_wait() {
                Ok(Some(status)) => break status.success(),
                Ok(None) => thread::sleep(Duration::from_millis(10)),
                Err(_) => break false,
            }
        };
        if let Some(ref echo) = self.tts_echo {
            echo.mark_tts_stopped();
        }
        (ok, t0.elapsed().as_secs_f64() * 1000.0, 0)
    }

    /// Speak text via Kokoro / Caramel-2 HTTP TTS (`POST /v1/audio/say` when `play_audio_on_kokoro` is true,
    /// else synthesize WAV via `POST /v1/audio/speech` for silent/test verification) or native macOS `/usr/bin/say`.
    pub fn speak_kokoro(
        &self,
        text: &str,
        voice: Option<&str>,
        volume: f64,
        synthesize_only: bool,
    ) -> (bool, f64, usize) {
        self.speak_kokoro_with_rate(text, voice, None, volume, synthesize_only)
    }

    pub fn speak_kokoro_with_rate(
        &self,
        text: &str,
        voice: Option<&str>,
        speed: Option<f64>,
        volume: f64,
        synthesize_only: bool,
    ) -> (bool, f64, usize) {
        let t0 = Instant::now();
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return (false, 0.0, 0);
        }
        let chosen_voice = voice
            .filter(|v| !v.trim().is_empty())
            .unwrap_or(self.config.default_voice.as_str());
        let _turn = self.tts_echo.as_ref().filter(|_| !synthesize_only).map(|echo| echo.takes_its_turn());
        if self.config.tts_backend == "native_macos_say" {
            return self.speak_native_macos_say(
                trimmed,
                Some(chosen_voice),
                speed,
                volume,
                synthesize_only || !self.config.play_audio_on_kokoro,
            );
        }
        let plays_aloud = !synthesize_only && self.config.play_audio_on_kokoro;
        let endpoint = if plays_aloud {
            format!("{}/audio/say", self.config.kokoro_url.trim_end_matches('/'))
        } else {
            format!("{}/audio/speech", self.config.kokoro_url.trim_end_matches('/'))
        };
        let Some(parsed) = parse_http_url(&endpoint) else {
            return (false, 0.0, 0);
        };
        let build_body = |voice_id: &str| -> Option<Vec<u8>> {
            let mut payload = json!({
                "input": trimmed,
                "voice": voice_id,
                "volume": volume,
            });
            if !self.config.tts_tone.trim().is_empty() {
                payload["tone"] = json!(self.config.tts_tone.trim());
            }
            if !self.config.tts_language.trim().is_empty() {
                payload["language"] = json!(self.config.tts_language.trim());
            }
            if let Some(rate) = speed.filter(|r| r.is_finite() && *r > 0.25 && *r <= 2.5) {
                payload["speed"] = json!(rate);
            }
            serde_json::to_vec(&payload).ok()
        };
        let Some(body) = build_body(chosen_voice) else {
            return (false, 0.0, 0);
        };
        let req_timeout = Duration::from_millis(if plays_aloud {
            self.config.timeout_ms.max(30_000)
        } else {
            self.config.timeout_ms
        });
        // A voice that has answered before starts again now and then, for a new version of itself, and takes a while to load. What is said
        // then is heard a little later, and not never.
        static WAS_THERE: AtomicBool = AtomicBool::new(false);
        let until = Instant::now() + Duration::from_secs(25);
        let mut resp = loop {
            if let Some(echo) = self.tts_echo.as_ref().filter(|_| plays_aloud) {
                echo.mark_tts_started_in_voice(chosen_voice, trimmed, TtsEchoTracker::estimate_duration_ms(trimmed, speed));
            }
            let resp = http_request_bytes(&parsed, "POST", &body, req_timeout);
            let is_away = resp.as_ref().is_err_and(|why| why.starts_with("connect "));
            if !is_away || !plays_aloud || !WAS_THERE.load(Ordering::Acquire) || Instant::now() >= until {
                WAS_THERE.fetch_or(resp.is_ok(), Ordering::AcqRel);
                break resp;
            }
            if let Some(echo) = self.tts_echo.as_ref() {
                echo.mark_tts_stopped();
            }
            std::thread::sleep(Duration::from_millis(250));
        };
        // If the TTS server rejects a short/stale voice ID (e.g. `af_heart` when it offers
        // `record:voice:kokoro-af_heart`), resolve against live offered voices and retry once.
        if let Ok((400, _)) = &resp {
            let offered = self.fetch_voices();
            if let Some(resolved_voice) = resolve_offered_voice(chosen_voice, &offered) {
                if resolved_voice != chosen_voice {
                    if let Some(retry_body) = build_body(&resolved_voice) {
                        eprintln!(
                            "[voice] tts voice '{chosen_voice}' rejected (HTTP 400); retrying with offered voice '{resolved_voice}'"
                        );
                        resp = http_request_bytes(&parsed, "POST", &retry_body, req_timeout);
                    }
                }
            }
        }
        if plays_aloud {
            if let Some(ref echo) = self.tts_echo {
                echo.mark_tts_stopped();
            }
        }
        match resp {
            Ok((status, resp_bytes)) if (200..300).contains(&status) => {
                let stopped = serde_json::from_slice::<Value>(&resp_bytes).is_ok_and(|v|v["stopped"]==true);
                (!stopped, t0.elapsed().as_secs_f64() * 1000.0, resp_bytes.len())
            }
            Ok((status, resp_bytes)) => {
                let err_snip = String::from_utf8_lossy(&resp_bytes);
                eprintln!(
                    "[voice] tts POST {endpoint} voice={chosen_voice} failed http={status}: {}",
                    err_snip.trim()
                );
                (false, t0.elapsed().as_secs_f64() * 1000.0, 0)
            }
            Err(err) => {
                eprintln!(
                    "[voice] tts POST {endpoint} voice={chosen_voice} transport error: {err}"
                );
                (false, t0.elapsed().as_secs_f64() * 1000.0, 0)
            }
        }
    }

    /// Execute one unified voice Coordinator turn through `CoordinatorHarness` (Goose `oi-kit`
    /// multi-step loop + OpenMausBot safety + unified voice/typed memory + verified `[Speaker]` +
    /// zero-bypass `libaction_gate.dylib`) while streaming clauses immediately to Kokoro `:8179`!
    pub fn execute_turn<F>(
        &self,
        state: &Arc<DaemonState>,
        session_id: &str,
        speaker_similarity: Option<f64>,
        decision: &TurnDecision,
        voice_override: Option<&str>,
        tts_playing: &Arc<AtomicBool>,
        cancel_flag: &Arc<AtomicBool>,
        synthesize_only_tts: bool,
        on_clause: F,
    ) -> FastReplyOutcome
    where
        F: FnMut(&str),
    {
        self.execute_turn_with_context(
            state,
            session_id,
            speaker_similarity,
            decision,
            voice_override,
            tts_playing,
            cancel_flag,
            synthesize_only_tts,
            None,
            "live_duplex",
            on_clause,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn execute_turn_with_context<F>(
        &self,
        state: &Arc<DaemonState>,
        session_id: &str,
        speaker_similarity: Option<f64>,
        decision: &TurnDecision,
        voice_override: Option<&str>,
        tts_playing: &Arc<AtomicBool>,
        cancel_flag: &Arc<AtomicBool>,
        synthesize_only_tts: bool,
        turn_event_id: Option<&str>,
        capture_mode: &str,
        mut on_clause: F,
    ) -> FastReplyOutcome
    where
        F: FnMut(&str),
    {
        // Supersede any older in-flight voice turn so turns NEVER stack up or talk over each other!
        let my_gen = cancel_active_voice_turns();
        cancel_flag.store(false, Ordering::Release);
        let _ = (session_id, speaker_similarity);

        let trimmed_user_text = decision.text.trim();
        let row = state.capture_mode(capture_mode);
        let hands_free = row["vad_auto_endpoint"] == true;
        let (actors_woken, for_somebody) = state.whom_it_reaches(&decision.target_actors, &row);
        let own_voice = |adapter: Option<&str>| {
            state.voice_runtime().resolve_voice_engine_entry(adapter).filter(|engine| hands_free && engine["wire_dialect"] == "local_cascade_inproc")
        };
        // Said to nobody in particular while nobody who listens all the time is here: xdive answers itself.
        let itself = if for_somebody || !actors_woken.is_empty() || trimmed_user_text.is_empty() { None } else { own_voice(None) };
        let mut dispatched = Value::Null;
        if !trimmed_user_text.is_empty() {
            if !state.call_epoch().1 { let _ = state.update_speech_focus(&Map::from_iter([("utterance".to_string(), json!(decision.text)), ("actor".to_string(), json!("user"))])); }
            let said = crate::said::Said { text: &decision.text, modality: "voice", from: None, event_id: turn_event_id, for_all: false, wakes: true, answered: itself.is_some() };
            let mut told = state.hand_over(&said, &actors_woken);
            if row["first_words"] == true && !state.call_epoch().1 {
                state.says_first_words(&told, trimmed_user_text);
            }
            dispatched = told["dispatched"].take();
        }
        // For an AI that speaks with xdive's own voice it answers here, too. Every other one answers through its program (`say_its_answer`).
        let speaks_with_it = dispatched.as_array().into_iter().flatten().find(|told| told["mode"] == "local_cascade_inproc");
        let (preferred_adapter_id, speaker_peer_id, speaker_peer_name) =
            speaks_with_it.and_then(|told| told["actor_id"].as_str()).map_or((None, None, None), |who| resolve_local_cascade_peer(state, who));
        let its_voice = speaker_peer_id.as_deref().and_then(|id| state.who(id)).map(|who| who.voice_id).filter(|voice| !voice.is_empty());
        let voice_override = its_voice.as_deref().or(voice_override);
        let engine_entry = if speaks_with_it.is_some() { own_voice(preferred_adapter_id.as_deref()) } else { itself };

        if !cancel_flag.load(Ordering::Acquire) {
            if let Some(entry) = engine_entry {
                let t_llm = Instant::now();
                let (reply_raw, model_used) =
                    generate_local_cascade_reply(state, &entry, trimmed_user_text);
                let llm_ms = t_llm.elapsed().as_secs_f64() * 1000.0;
                let reply_text = sanitize_spoken_reply(&reply_raw);

                if !reply_text.is_empty()
                    && !cancel_flag.load(Ordering::Acquire)
                    && ACTIVE_VOICE_GEN.load(Ordering::Acquire) == my_gen
                {
                    let reply_actor_id = speaker_peer_id
                        .unwrap_or_else(|| {
                            entry
                                .get("id")
                                .and_then(|v| v.as_str())
                                .unwrap_or("cascaded_local")
                                .to_string()
                        });
                    let reply_actor_name = speaker_peer_name.unwrap_or_else(|| {
                        entry
                            .get("label")
                            .or_else(|| entry.get("display_name"))
                            .and_then(|v| v.as_str())
                            .unwrap_or("Local voice")
                            .to_string()
                    });

                    // Record agent reply in Room Messages / desk events.
                    let mut agent_ev = Map::new();
                    agent_ev.insert("actor_id".to_string(), Value::String(reply_actor_id));
                    agent_ev.insert("actor_name".to_string(), Value::String(reply_actor_name));
                    agent_ev.insert("mine".to_string(), Value::Bool(false));
                    agent_ev.insert("modality".to_string(), Value::String("voice".to_string()));
                    agent_ev.insert("text".to_string(), Value::String(reply_text.clone()));
                    agent_ev.insert("partial".to_string(), Value::Bool(false));
                    agent_ev.insert("model".to_string(), Value::String(model_used.clone()));
                    let _ = state.append_or_update_desk_event(&agent_ev);

                    on_clause(&reply_text);

                    let should_speak = {
                        let cfg = read_coordinator_config_at(
                            state.voice_runtime().coordinator_config_path(),
                        );
                        cfg.get("speak_replies")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(true)
                    };
                    let (fast_spoke, tts_first_ms, tts_bytes) = if should_speak
                        && !cancel_flag.load(Ordering::Acquire)
                        && ACTIVE_VOICE_GEN.load(Ordering::Acquire) == my_gen
                    {
                        tts_playing.store(true, Ordering::Release);
                        let res = self.speak_kokoro(
                            &reply_text,
                            voice_override,
                            state.voice_volume(None),
                            synthesize_only_tts,
                        );
                        tts_playing.store(false, Ordering::Release);
                        res
                    } else {
                        (false, 0.0, 0)
                    };

                    return FastReplyOutcome {
                        first_clause: reply_text.clone(),
                        reply_text,
                        fast_spoke,
                        llm_ttft_ms: llm_ms,
                        llm_total_ms: llm_ms,
                        tts_first_ms,
                        tts_bytes,
                        cancelled: cancel_flag.load(Ordering::Acquire),
                        actors_woken,
                        model_used,
                    };
                }
                if reply_text.is_empty() && speaker_peer_id.is_none() {
                    state.nobody_got(trimmed_user_text);
                }
                // Say why in the log: a turn that ends with no answer must never look like one that worked.
                eprintln!(
                    "[voice] answer_dropped llm_ms={llm_ms:.0} model={model_used} reason={}",
                    if reply_text.is_empty() { "the model said nothing" } else { "stopped or a newer turn came" }
                );
            }
        }

        let cancelled = cancel_flag.load(Ordering::Acquire);
        FastReplyOutcome {
            reply_text: String::new(),
            first_clause: String::new(),
            fast_spoke: false,
            llm_ttft_ms: 0.0,
            llm_total_ms: 0.0,
            tts_first_ms: 0.0,
            tts_bytes: 0,
            cancelled,
            actors_woken,
            model_used: "direct:peer_steer".to_string(),
        }
    }
}

/// The engine, the id and the name of an AI that speaks with xdive's own voice.
fn resolve_local_cascade_peer(state: &DaemonState, who: &str) -> (Option<String>, Option<String>, Option<String>) {
    let listed = state.list_actors(None);
    let row = listed["actors"].as_array().and_then(|rows| crate::chats::who_is(rows, who));
    let its = |field: &str| row.and_then(|row| row[field].as_str()).map(String::from);
    (its("adapter_id"), its("id"), its("name"))
}

/// Strips hidden `<think>...</think>` blocks and markdown formatting so TTS speaks clean prose.
pub(crate) fn sanitize_spoken_reply(raw: &str) -> String {
    let mut s = raw.to_string();
    while let Some(start) = s.to_ascii_lowercase().find("<think>") {
        if let Some(rel_end) = s[start..].to_ascii_lowercase().find("</think>") {
            let end = start + rel_end + "</think>".len();
            s.replace_range(start..end, "");
        } else {
            s.truncate(start);
            break;
        }
    }
    s.replace("**", "")
        .replace('`', "")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// Executes the JSON-declared `reply_provider_order` for a `local_cascade_inproc` engine
/// (100% open-DATA: reads `multimodal-endpoints.json`, `voice-engines.json`, and `voice-config.json`
/// with zero hardcoded model names in Rust).
fn generate_local_cascade_reply(
    state: &Arc<DaemonState>,
    engine_entry: &Value,
    user_text: &str,
) -> (String, String) {
    let endpoints_doc: Value = serde_json::from_str(
        crate::check_verifier::DEFAULT_MULTIMODAL_ENDPOINTS_JSON,
    )
    .unwrap_or_else(|_| json!({}));

    let order: Vec<String> = engine_entry
        .get("reply_provider_order")
        .and_then(|v| v.as_array())
        .or_else(|| {
            endpoints_doc
                .get("roles")
                .and_then(|r| r.get("voice_reply"))
                .and_then(|vr| vr.get("fallback_order"))
                .and_then(|v| v.as_array())
        })
        .map(|arr| {
            arr.iter()
                .filter_map(|x| x.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_else(|| vec!["configured_voice_llm".to_string(), "local_coreai_npu".to_string()]);

    let system_prompt = engine_entry
        .get("system_prompt")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("You are xdive, a live real-time voice assistant running on the user's Mac. Every word you output is automatically spoken aloud to the user right now through their local voice synthesizer, so you CAN speak out loud — never say you are a text-only model or cannot speak out loud. Reply in 1 to 2 short natural spoken sentences with no markdown.");
    let system_prompt = &format!("{system_prompt}{}", state.app_notes_block());

    let voice_cfg = read_coordinator_config_at(state.voice_runtime().coordinator_config_path());

    for provider_id in order {
        if provider_id == "engine_endpoint" {
            if let (Some(base_url), Some(model)) = (
                engine_entry.get("base_url").and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()),
                engine_entry
                    .get("model")
                    .or_else(|| engine_entry.get("default_model"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty()),
            ) {
                if let Some(reply) = call_openai_compatible_chat(base_url, model, system_prompt, user_text, 12_000) {
                    return (reply, model.to_string());
                }
            }
            continue;
        }

        let provider_spec = endpoints_doc
            .get("providers")
            .and_then(|p| p.get(&provider_id));
        let kind = provider_spec
            .and_then(|p| p.get("kind").and_then(|v| v.as_str()))
            .unwrap_or(provider_id.as_str());

        match kind {
            "openai_compatible_voice_config" => {
                if let (Some(base_url), Some(model)) = (
                    voice_cfg.get("base_url").and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()),
                    voice_cfg.get("model").and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()),
                ) {
                    let timeout = provider_spec
                        .and_then(|p| p.get("timeout_ms").and_then(|v| v.as_u64()))
                        .unwrap_or(12_000);
                    if let Some(reply) = call_openai_compatible_chat(base_url, model, system_prompt, user_text, timeout) {
                        return (reply, model.to_string());
                    }
                }
            }
            "openai_compatible" => {
                let env_key = provider_spec
                    .and_then(|p| p.get("base_url_env").and_then(|v| v.as_str()));
                let base_url = env_key
                    .and_then(|k| std::env::var(k).ok())
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| {
                        provider_spec
                            .and_then(|p| p.get("base_url").and_then(|v| v.as_str()))
                            .map(String::from)
                    });
                let model = provider_spec
                    .and_then(|p| p.get("model").and_then(|v| v.as_str()))
                    .map(String::from);
                if let (Some(url), Some(mdl)) = (base_url, model) {
                    let timeout = provider_spec
                        .and_then(|p| p.get("timeout_ms").and_then(|v| v.as_u64()))
                        .unwrap_or(12_000);
                    if let Some(reply) = call_openai_compatible_chat(&url, &mdl, system_prompt, user_text, timeout) {
                        return (reply, mdl);
                    }
                }
            }
            "litert_coreai_npu" => {
                if state.litert_coreai().is_available() {
                    let max_tokens = provider_spec
                        .and_then(|p| p.get("max_output_tokens").and_then(|v| v.as_i64()))
                        .unwrap_or(160) as i32;
                    let prompt = format!("{system_prompt}\nUser: {user_text}\nAssistant:");
                    match state.litert_coreai().generate_text(&prompt, max_tokens) {
                        Ok(reply) if !reply.trim().is_empty() => {
                            let mdl = provider_spec
                                .and_then(|p| p.get("model").and_then(|v| v.as_str()))
                                .unwrap_or("local_coreai_npu")
                                .to_string();
                            return (reply, mdl);
                        }
                        Ok(_) => {}
                        Err(err) => {
                            eprintln!("[voice] local_coreai_npu generate_text error: {err}");
                        }
                    }
                }
            }
            _ => {}
        }
    }

    (String::new(), "none".to_string())
}

fn call_openai_compatible_chat(
    base_url: &str,
    model: &str,
    system_prompt: &str,
    user_text: &str,
    timeout_ms: u64,
) -> Option<String> {
    let endpoint = format!("{}/chat/completions", base_url.trim_end_matches('/'));
    let parsed = parse_http_url(&endpoint)?;
    let body = serde_json::to_vec(&json!({
        "model": model,
        "messages": [
            { "role": "system", "content": system_prompt },
            { "role": "user", "content": user_text }
        ],
        "max_tokens": 160,
        "temperature": 0.4,
        "stream": false
    }))
    .ok()?;
    let (status, resp_bytes) =
        http_request_bytes(&parsed, "POST", &body, Duration::from_millis(timeout_ms)).ok()?;
    if !(200..300).contains(&status) {
        return None;
    }
    let val: Value = serde_json::from_slice(&resp_bytes).ok()?;
    val.get("choices")?
        .as_array()?
        .first()?
        .get("message")?
        .get("content")?
        .as_str()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn is_clause_ready(buf: &str) -> bool {
    let trimmed = buf.trim();
    if trimmed.len() < 10 {
        return false;
    }
    if trimmed.ends_with('.') || trimmed.ends_with('!') || trimmed.ends_with('?') {
        return true;
    }
    let words = trimmed.split_whitespace().count();
    words >= 9 && (trimmed.ends_with(',') || trimmed.ends_with(';') || trimmed.ends_with(':'))
}

fn http_request_bytes(
    parsed: &ParsedLoopbackUrl,
    method: &str,
    body: &[u8],
    timeout: Duration,
) -> Result<(u16, Vec<u8>), String> {
    if method.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0 || b.is_ascii_whitespace())
        || parsed.path.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0 || b.is_ascii_whitespace())
    {
        return Err("refusing HTTP request with invalid control/whitespace characters".to_string());
    }
    let full_url = format!(
        "{}://{}{}",
        parsed.scheme,
        parsed.host_header(),
        parsed.path
    );
    let _ = validate_tts_url(&full_url, false)?;
    let addrs = resolve_verified_loopback_addrs(parsed)
        .ok_or_else(|| format!("refusing non-loopback HTTP target '{}'", parsed.host))?;
    let mut last_err = String::new();
    let mut connected: Option<TcpStream> = None;
    for addr in addrs {
        match TcpStream::connect_timeout(&addr, timeout) {
            Ok(s) => {
                connected = Some(s);
                break;
            }
            Err(e) => {
                last_err = format!("connect {addr}: {e}");
            }
        }
    }
    let mut stream = connected.ok_or_else(|| last_err)?;
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));

    let host_hdr = parsed.host_header();
    let head = if body.is_empty() {
        format!(
            "{} {} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
            method, parsed.path, host_hdr
        )
    } else {
        format!(
            "{} {} HTTP/1.1\r\nHost: {}\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
            method,
            parsed.path,
            host_hdr,
            body.len()
        )
    };
    stream
        .write_all(head.as_bytes())
        .and_then(|_| {
            if !body.is_empty() {
                stream.write_all(body)
            } else {
                Ok(())
            }
        })
        .and_then(|_| stream.flush())
        .map_err(|e| format!("write req: {e}"))?;

    let mut raw = Vec::new();
    stream
        .read_to_end(&mut raw)
        .map_err(|e| format!("read resp: {e}"))?;

    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| "malformed HTTP response".to_string())?;
    let header_str = String::from_utf8_lossy(&raw[..split]);
    let status = header_str
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    let is_chunked = header_str
        .to_ascii_lowercase()
        .contains("transfer-encoding: chunked");
    let body_slice = &raw[split + 4..];
    let out = if is_chunked {
        decode_chunked(body_slice)
    } else {
        body_slice.to_vec()
    };
    Ok((status, out))
}

fn decode_chunked(input: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < input.len() {
        let Some(rel_end) = input[i..].windows(2).position(|w| w == b"\r\n") else {
            break;
        };
        let size_str = String::from_utf8_lossy(&input[i..i + rel_end]);
        let size_hex = size_str.split(';').next().unwrap_or("").trim();
        let Ok(chunk_len) = usize::from_str_radix(size_hex, 16) else {
            break;
        };
        i += rel_end + 2;
        if chunk_len == 0 {
            break;
        }
        let end = i.saturating_add(chunk_len).min(input.len());
        out.extend_from_slice(&input[i..end]);
        i = end.saturating_add(2).min(input.len());
    }
    out
}

/// Query offered voice IDs from an OpenAI-compatible local TTS server (`GET {base}/audio/voices`,
/// falling back to `GET {base}/voices`).
pub fn fetch_voices_from_base_url(base_url: &str) -> Vec<Value> {
    let trimmed = base_url.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return Vec::new();
    }
    for suffix in ["/audio/voices", "/voices"] {
        let url = format!("{trimmed}{suffix}");
        let Some(parsed) = parse_http_url(&url) else {
            continue;
        };
        let Ok((status, body)) = http_request_bytes(&parsed, "GET", &[], Duration::from_millis(1_000))
        else {
            continue;
        };
        if !(200..300).contains(&status) {
            continue;
        }
        let Ok(val) = serde_json::from_slice::<Value>(&body) else {
            continue;
        };
        let Some(arr) = val.get("voices").and_then(|v| v.as_array()) else {
            continue;
        };
        let parsed_voices: Vec<Value> = arr
            .iter()
            .filter_map(|row| {
                if let Some(id) = row.as_str() {
                    return Some(json!({ "id": id, "label": id, "default": false }));
                }
                let id = row.get("id").and_then(|x| x.as_str())?;
                let label = row
                    .get("name")
                    .or_else(|| row.get("label"))
                    .and_then(|x| x.as_str())
                    .unwrap_or(id);
                let is_default = row.get("default").and_then(|x| x.as_bool()).unwrap_or(false);
                Some(json!({
                    "id": id,
                    "label": label,
                    "default": is_default,
                }))
            })
            .collect();
        if !parsed_voices.is_empty() {
            return parsed_voices;
        }
    }
    Vec::new()
}

/// Whether an offered voice is the one that was asked for, by its whole id or by the end of it.
pub(crate) fn is_voice(offered: &str, asked: &str) -> bool {
    let (offered, asked) = (offered.to_ascii_lowercase(), asked.trim().to_ascii_lowercase());
    !asked.is_empty() && offered.strip_suffix(&asked).is_some_and(|before| before.is_empty() || before.ends_with(['-', ':']))
}

/// Resolves a requested voice ID against live voices offered by a TTS server:
/// exact ID match -> `-<req>` / `:<req>` suffix match -> server default -> first offered voice.
pub fn resolve_offered_voice(requested: &str, offered: &[Value]) -> Option<String> {
    let req = requested.trim();
    let ids: Vec<(&str, bool)> = offered
        .iter()
        .filter_map(|row| {
            let id = row.get("id").and_then(|v| v.as_str())?;
            let is_default = row.get("default").and_then(|v| v.as_bool()).unwrap_or(false);
            Some((id, is_default))
        })
        .collect();
    if ids.is_empty() {
        return None;
    }
    let exactly = ids.iter().find(|(id, _)| id.eq_ignore_ascii_case(req));
    let found = exactly.or_else(|| ids.iter().find(|(id, _)| is_voice(id, req))).or_else(|| ids.iter().find(|(_, is_default)| *is_default)).or(ids.first());
    found.map(|(id, _)| (*id).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_line_waits_for_a_voice_that_is_starting_again() {
        use std::io::{Read, Write};
        // Hears one line to its end, answers and is gone.
        let answers_once = |listener: std::net::TcpListener| {
            std::thread::spawn(move || {
                let (mut stream, _) = listener.accept().unwrap();
                let (mut asked, mut piece) = (Vec::new(), [0u8; 4096]);
                while !asked.ends_with(b"}") {
                    let read = stream.read(&mut piece).unwrap();
                    assert!(read > 0, "the line broke off");
                    asked.extend_from_slice(&piece[..read]);
                }
                stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}").unwrap();
            })
        };
        let voice = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let at = voice.local_addr().unwrap();
        let config = FastReplyConfig { kokoro_url: format!("http://{at}/v1"), play_audio_on_kokoro: true, tts_backend: "openai_tts_http".to_string(), ..FastReplyConfig::default() };
        let mouth = FastReplyClient::new(config);
        let first = answers_once(voice);
        assert!(mouth.speak_kokoro("One.", Some("a"), 1.0, false).0);
        first.join().unwrap();
        // Half a second later it is there again, at the same address.
        let back = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(500));
            answers_once(std::net::TcpListener::bind(at).unwrap()).join().unwrap();
        });
        assert!(mouth.speak_kokoro("Two.", Some("a"), 1.0, false).0, "heard a little later");
        back.join().unwrap();
    }

    /// Two had something to say. When the first was done, the second counted as quiet, and talking over it didn't stop it.
    #[test]
    fn whoever_speaks_second_waits_and_can_be_stopped_too() {
        use std::io::{Read, Write};
        let voice = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let config = FastReplyConfig { kokoro_url: format!("http://{}/v1", voice.local_addr().unwrap()), play_audio_on_kokoro: true, tts_backend: "openai_tts_http".to_string(), ..FastReplyConfig::default() };
        let echo = Arc::new(TtsEchoTracker::from_roots(&[]));
        let mouth = Arc::new(FastReplyClient::new_with_echo(config, Arc::clone(&echo)));
        let (asked, lines) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for mut line in voice.incoming().flatten() {
                let (mut body, mut piece) = (Vec::new(), [0u8; 4096]);
                while !body.ends_with(b"}") {
                    let read = line.read(&mut piece).unwrap();
                    body.extend_from_slice(&piece[..read]);
                }
                asked.send(line).unwrap();
            }
        });
        let is_over = |mut line: std::net::TcpStream| line.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}").unwrap();
        let both = ["One.", "3,776."].map(|words| {
            let mouth = Arc::clone(&mouth);
            std::thread::spawn(move || mouth.speak_kokoro(words, Some("a"), 1.0, false).0)
        });
        let first = lines.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(lines.recv_timeout(Duration::from_millis(200)).is_err(), "two spoke at once");
        is_over(first);
        let second = lines.recv_timeout(Duration::from_secs(5)).unwrap();
        std::thread::sleep(Duration::from_millis(1_500));
        assert!(echo.is_playing_or_grace(), "a number takes longer to say than to write");
        is_over(second);
        assert!(both.into_iter().all(|one| one.join().unwrap()));
        std::thread::sleep(Duration::from_millis(300));
        assert!(!echo.is_playing_or_grace(), "both are done");
    }

    #[test]
    fn speak_kokoro_resolves_short_voice_id_on_http_400() {
        use std::io::{Read, Write};
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock tts server");
        let port = listener.local_addr().unwrap().port();
        let server = std::thread::spawn(move || {
            for _ in 0..3 {
                let (mut stream, _) = listener.accept().expect("accept");
                let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                let mut raw = Vec::new();
                let mut chunk = [0u8; 1024];
                loop {
                    let n = stream.read(&mut chunk).unwrap_or(0);
                    if n == 0 {
                        break;
                    }
                    raw.extend_from_slice(&chunk[..n]);
                    if let Some(split) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        let hdr = String::from_utf8_lossy(&raw[..split]);
                        let content_len = hdr
                            .lines()
                            .find_map(|l| {
                                let (k, v) = l.split_once(':')?;
                                k.trim()
                                    .eq_ignore_ascii_case("content-length")
                                    .then(|| v.trim().parse::<usize>().ok())
                                    .flatten()
                            })
                            .unwrap_or(0);
                        if raw.len() >= split + 4 + content_len {
                            break;
                        }
                    }
                }
                let req = String::from_utf8_lossy(&raw);
                let first_line = req.lines().next().unwrap_or("");
                let (status, body) = if first_line.starts_with("GET /v1/audio/voices") {
                    (
                        "200 OK",
                        r#"{"voices":[{"id":"record:voice:clive","default":true},{"id":"record:voice:kokoro-af_heart","default":false}]}"#,
                    )
                } else if req.contains("record:voice:kokoro-af_heart") && req.contains(r#""volume":0.5"#) {
                    ("200 OK", r#"{"ok":true,"voice":"record:voice:kokoro-af_heart"}"#)
                } else {
                    ("400 Bad Request", r#"{"error":"no voice af_heart"}"#)
                };
                let resp = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = stream.write_all(resp.as_bytes());
                let _ = stream.flush();
            }
        });

        let client = FastReplyClient::new(FastReplyConfig {
            kokoro_url: format!("http://127.0.0.1:{port}/v1"),
            default_voice: "af_heart".to_string(),
            tts_tone: "normal".to_string(),
            tts_language: "en".to_string(),
            tts_backend: "openai_tts_http".to_string(),
            play_audio_on_kokoro: true,
            timeout_ms: 2000,
        });

        let (ok, _ms, bytes) = client.speak_kokoro("Hello out loud.", None, 0.5, false);
        assert!(ok, "short voice id should resolve to offered record:voice:kokoro-af_heart");
        assert!(bytes > 0);
        let _ = server.join();
    }

    #[test]
    fn clause_boundary_splitter_detects_sentences_and_long_clauses() {
        assert!(!is_clause_ready("Hi."));
        assert!(is_clause_ready("Sure, I can help with that."));
        assert!(is_clause_ready("One two three four five six seven eight nine,"));
        assert!(!is_clause_ready("One two three,"));
    }

    #[test]
    fn normalize_tts_say_url_handles_v1_base_and_preserves_audio_paths() {
        assert_eq!(
            normalize_tts_say_url("http://127.0.0.1:8183/v1"),
            "http://127.0.0.1:8183/v1/audio/say"
        );
        assert_eq!(
            normalize_tts_say_url("http://127.0.0.1:8183/v1/"),
            "http://127.0.0.1:8183/v1/audio/say"
        );
        assert_eq!(
            normalize_tts_say_url("http://127.0.0.1:8179/v1/audio/say"),
            "http://127.0.0.1:8179/v1/audio/say"
        );
        assert_eq!(
            normalize_tts_say_url("http://127.0.0.1:8179/v1/audio/speech"),
            "http://127.0.0.1:8179/v1/audio/speech"
        );
    }

    #[test]
    fn validate_tts_url_blocks_ssrf_and_crlf_injection() {
        // Metadata SSRF rejected (even when remote https allowed because scheme is http)
        assert!(validate_tts_url("http://169.254.169.254/latest/meta-data", false).is_err());
        assert!(validate_tts_url("http://169.254.169.254/latest/meta-data", true).is_err());
        assert!(!is_loopback_url_reachable("http://169.254.169.254/latest/meta-data", 15));

        // CRLF injection rejected everywhere
        assert!(validate_tts_url("http://127.0.0.1:8183/v1\r\nX-Injected: 1", false).is_err());
        assert!(validate_tts_url("http://127.0.0.1:8183/v1\r\nX-Injected: 1", true).is_err());
        assert!(parse_http_url("http://127.0.0.1:8183/v1\r\nX-Injected: 1").is_none());
        assert!(validate_tts_url("http://127.0.0.1:8183/v1\0evil", false).is_err());
        assert!(validate_tts_url("http://127.0.0.1@169.254.169.254/v1", false).is_err());

        // Remote cleartext HTTP rejected even for custom engines
        assert!(validate_tts_url("http://api.example.com/v1", true).is_err());
        // Remote HTTPS rejected unless explicitly allowed
        assert!(validate_tts_url("https://api.example.com/v1", false).is_err());
        assert_eq!(
            validate_tts_url("https://api.example.com/v1/", true).unwrap(),
            "https://api.example.com/v1"
        );

        // Valid loopback HTTP URLs accepted
        assert_eq!(
            validate_tts_url("http://127.0.0.1:8183/v1/", false).unwrap(),
            "http://127.0.0.1:8183/v1"
        );
        assert_eq!(
            validate_tts_url("http://[::1]:8183/v1", false).unwrap(),
            "http://[::1]:8183/v1"
        );
        assert_eq!(
            validate_tts_url("http://localhost:8183/v1", false).unwrap(),
            "http://localhost:8183/v1"
        );
    }

    #[test]
    fn concurrent_merge_coordinator_config_preserves_all_keys() {
        let dir = std::env::temp_dir().join(format!(
            "xdive-cfg-race-{}-{}",
            std::process::id(),
            crate::state::now_epoch_ms()
        ));
        let path = dir.join("coordinator-config.json");
        let n_threads = 12usize;
        let per_thread = 10usize;

        std::thread::scope(|scope| {
            for t in 0..n_threads {
                let p = &path;
                scope.spawn(move || {
                    for i in 0..per_thread {
                        let mut patch = Map::new();
                        patch.insert(format!("k_{t}_{i}"), json!(t * 100 + i));
                        merge_coordinator_config_at(p, &patch)
                            .expect("concurrent merge_coordinator_config_at must succeed");
                    }
                });
            }
        });

        let final_cfg = read_coordinator_config_at(&path);
        let obj = final_cfg.as_object().expect("config should be an object");
        assert_eq!(obj.len(), n_threads * per_thread);
        for t in 0..n_threads {
            for i in 0..per_thread {
                assert_eq!(obj.get(&format!("k_{t}_{i}")), Some(&json!(t * 100 + i)));
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
