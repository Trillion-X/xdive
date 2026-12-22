//! Direct Voice Turn Router -> Parallel Peer Delivery (`enqueue_heard_line` + `dispatch_wake_or_steer`)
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

    /// Fetch available voices from local Kokoro `:8179` (`GET /v1/audio/voices`).
    pub fn fetch_voices(&self) -> Vec<Value> {
        let url = format!("{}/audio/voices", self.config.kokoro_url);
        let Some(parsed) = parse_http_url(&url) else {
            return Vec::new();
        };
        let Ok((status, body)) =
            http_request_bytes(&parsed, "GET", &[], Duration::from_millis(350))
        else {
            return Vec::new();
        };
        if !(200..300).contains(&status) {
            return Vec::new();
        }
        let Ok(val) = serde_json::from_slice::<Value>(&body) else {
            return Vec::new();
        };
        val.get("voices")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|row| {
                        let id = row.get("id").and_then(|x| x.as_str())?;
                        let label = row
                            .get("name")
                            .or_else(|| row.get("label"))
                            .and_then(|x| x.as_str())
                            .unwrap_or(id);
                        let is_default =
                            row.get("default").and_then(|x| x.as_bool()).unwrap_or(false);
                        Some(json!({
                            "id": id,
                            "label": label,
                            "default": is_default,
                        }))
                    })
                    .collect()
            })
            .unwrap_or_default()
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

    fn speak_native_macos_say(
        &self,
        text: &str,
        voice: Option<&str>,
        speed: Option<f64>,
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
        cmd.arg("--")
            .arg(text)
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
        synthesize_only: bool,
    ) -> (bool, f64, usize) {
        self.speak_kokoro_with_rate(text, voice, None, synthesize_only)
    }

    pub fn speak_kokoro_with_rate(
        &self,
        text: &str,
        voice: Option<&str>,
        speed: Option<f64>,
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
        if self.config.tts_backend == "native_macos_say" {
            return self.speak_native_macos_say(
                trimmed,
                Some(chosen_voice),
                speed,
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
        let mut payload = json!({
            "input": trimmed,
            "voice": chosen_voice,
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
        let Ok(body) = serde_json::to_vec(&payload) else {
            return (false, 0.0, 0);
        };
        if plays_aloud {
            if let Some(ref echo) = self.tts_echo {
                let est_ms = TtsEchoTracker::estimate_duration_ms(trimmed, speed);
                echo.mark_tts_started(trimmed, est_ms);
            }
        }
        match http_request_bytes(
            &parsed,
            "POST",
            &body,
            Duration::from_millis(self.config.timeout_ms),
        ) {
            Ok((status, resp_bytes)) if (200..300).contains(&status) => {
                (true, t0.elapsed().as_secs_f64() * 1000.0, resp_bytes.len())
            }
            _ => {
                if plays_aloud {
                    if let Some(ref echo) = self.tts_echo {
                        echo.mark_tts_stopped();
                    }
                }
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
        _on_clause: F,
    ) -> FastReplyOutcome
    where
        F: FnMut(&str),
    {
        // Supersede any older in-flight voice turn so turns NEVER stack up or talk over each other!
        let _my_gen = cancel_active_voice_turns();
        cancel_flag.store(false, Ordering::Release);
        let _ = (session_id, speaker_similarity, voice_override, tts_playing, synthesize_only_tts);

        // Route committed STT utterance deterministically straight to compatible peers.
        // Never emit fake `"Sent to N peers"` into `say` / `live.transcript` (delivery receipts
        // travel strictly on `room:message_delivered`!).
        let actors_woken = if !decision.text.trim().is_empty() {
            dispatch_to_actors_parallel_with_context(state, decision, turn_event_id, capture_mode)
        } else {
            Vec::new()
        };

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

/// Dispatch a work turn to connected AI actors & Coordinator Desk asynchronously so fast TTS never waits.
pub fn dispatch_to_actors_parallel(state: &Arc<DaemonState>, decision: &TurnDecision) -> Vec<String> {
    dispatch_to_actors_parallel_with_context(state, decision, None, "turn_dictate")
}

/// Dispatch with explicit canonical `turn_event_id` and modality-safe `capture_mode` gate.
/// In `"live_duplex"`, strictly filters targets through `state.peer_supports_live_stream()` so
/// streaming audio chunks NEVER wake turn-based CLI/MCP peers!
pub fn dispatch_to_actors_parallel_with_context(
    state: &Arc<DaemonState>,
    decision: &TurnDecision,
    turn_event_id: Option<&str>,
    capture_mode: &str,
) -> Vec<String> {
    let mut targets = decision.target_actors.clone();
    let mut is_broadcast = false;
    if targets.is_empty() {
        let picked = state.targeted_actor_ids_snapshot();
        if !picked.is_empty() {
            targets = picked;
        } else {
            is_broadcast = true;
            targets = state.collect_broadcast_actor_targets(None);
        }
    }

    if capture_mode.eq_ignore_ascii_case("live_duplex") {
        targets.retain(|t| state.peer_supports_live_stream(t));
    }

    let state_bg = Arc::clone(state);
    let text = decision.text.clone();
    let targets_bg = targets.clone();
    let event_id_owned = turn_event_id.map(|s| s.to_string());
    let capture_mode_owned = capture_mode.to_string();
    let _ = thread::Builder::new()
        .name("xdive-voice-wake".to_string())
        .spawn(move || {
            let mut desk_ev = Map::new();
            if let Some(ref eid) = event_id_owned {
                if !eid.trim().is_empty() {
                    desk_ev.insert("id".to_string(), Value::String(eid.clone()));
                }
            }
            desk_ev.insert("actor_id".to_string(), Value::String("user".to_string()));
            desk_ev.insert("actor_name".to_string(), Value::String("You".to_string()));
            desk_ev.insert("mine".to_string(), Value::Bool(true));
            desk_ev.insert("modality".to_string(), Value::String("voice".to_string()));
            desk_ev.insert("text".to_string(), Value::String(text.clone()));
            desk_ev.insert("partial".to_string(), Value::Bool(false));
            let _ = state_bg.append_or_update_desk_event(&desk_ev);

            let mut focus = Map::new();
            focus.insert("utterance".to_string(), Value::String(text.clone()));
            focus.insert("actor".to_string(), Value::String("user".to_string()));
            let _ = state_bg.update_speech_focus(&focus);

            if !targets_bg.is_empty() {
                state_bg.voice_runtime().enqueue_heard_line(&text, &targets_bg);
            }
            let dispatched = if !targets_bg.is_empty() {
                state_bg.dispatch_wake_or_steer(&targets_bg, &text, "voice")
            } else {
                Vec::new()
            };
            state_bg.broadcast_ws(&json!({
                "type": "voice:heard",
                "text": text,
                "targets": targets_bg,
                "target_count": targets_bg.len(),
                "capture_mode": capture_mode_owned,
            }));
            state_bg.broadcast_ws(&json!({
                "type": "room:message_delivered",
                "text": text,
                "modality": "voice",
                "capture_mode": capture_mode_owned,
                "broadcast": is_broadcast,
                "delivered": !targets_bg.is_empty(),
                "targets": targets_bg,
                "target_count": targets_bg.len(),
                "dispatched_count": dispatched.len(),
            }));
        });

    targets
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

#[cfg(test)]
mod tests {
    use super::*;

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
