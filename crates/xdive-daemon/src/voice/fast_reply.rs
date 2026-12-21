//! Unified Voice Turn Bridge (`CoordinatorHarness` -> Kokoro `:8179` sentence-chunked TTS + parallel actor wake).
//!
//! All voice turns now run through the SINGLE AAIF Goose `oi-kit` + OpenMausBot `CoordinatorHarness`
//! (`state.coordinator_runtime()`), sharing one unified `ConversationMemory`, verified `[Speaker]`
//! identity, all 34 MCP + core tools, zero-bypass `libaction_gate.dylib`, and 11-event WAL —
//! with zero split-brain tag regex hacks and zero duplicate history stores.

use crate::instructions;
use crate::state::DaemonState;
use crate::voice::own_voice_echo::TtsEchoTracker;
use crate::voice::turn_pipeline::TurnDecision;
use coordinate_tools_and_turns::{RunStatus, TurnCancelToken};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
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

/// Clear shared conversation history (legacy compatibility hook; callers with `DaemonState`
/// also clear `state.coordinator_runtime().harness().memory.clear()`).
pub fn clear_voice_history() {}

/// Detect a spoken or typed standing-rule directive (e.g. `"Remember: always open apps via Raycast"`,
/// `"Add to my instructions: ..."`, `"Forget the rule about ..."`) and atomically mutate
/// `~/.xdive/coordinator-instructions.md`, returning a crisp 1-sentence confirmation without
/// burning a slow LLM turn.
pub fn try_apply_standing_rule_from_turn(text: &str) -> Option<String> {
    let mutation = instructions::parse_standing_rule_intent(text)?;
    let path = instructions::default_instructions_path();
    instructions::apply_mutation_at(&path, &mutation)
        .ok()
        .map(|outcome| outcome.reply)
}

/// Data-directory scoped variant of [`try_apply_standing_rule_from_turn`] used by live turns
/// and isolated tests.
pub fn try_apply_standing_rule_from_turn_in(
    data_dir: &std::path::Path,
    text: &str,
) -> Option<String> {
    let mutation = instructions::parse_standing_rule_intent(text)?;
    let path = instructions::instructions_path_in(data_dir);
    instructions::apply_mutation_at(&path, &mutation)
        .ok()
        .map(|outcome| outcome.reply)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FastReplyConfig {
    pub splash_url: String,
    pub splash_model: String,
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

/// Default path for the user's shared coordinator configuration JSON (`~/.xdive/coordinator-config.json`).
pub fn default_coordinator_config_path() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::path::PathBuf::from("/tmp"))
        .join(".xdive")
        .join("coordinator-config.json")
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

/// Resolve default local LLM endpoint URL and model ID from env, coordinator config JSON,
/// or `tools/route-model-calls/read-data/byo-providers.json` — zero hardcoded model/URL literals.
fn resolve_default_llm_from_data() -> (String, String) {
    let mut url = String::new();
    let mut model = String::new();

    let val = read_coordinator_config_at(&default_coordinator_config_path());
    if let Some(u) = val
        .get("base_url")
        .or_else(|| val.get("endpoint_url"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let trimmed = u.trim_end_matches('/');
        url = if trimmed.ends_with("/chat/completions") {
            trimmed.to_string()
        } else {
            format!("{trimmed}/chat/completions")
        };
    }
    if let Some(m) = val
        .get("model")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        model = m.to_string();
    }

    if url.is_empty() || model.is_empty() {
        let mut byo_candidates = Vec::new();
        if let Ok(cwd) = std::env::current_dir() {
            byo_candidates.push(cwd.join("tools/route-model-calls/read-data/byo-providers.json"));
        }
        if let Ok(exe) = std::env::current_exe() {
            if let Some(contents) = exe.parent().and_then(|p| p.parent()) {
                byo_candidates.push(
                    contents.join("Resources/brain/tools/route-model-calls/read-data/byo-providers.json"),
                );
            }
        }
        for path in byo_candidates {
            let Ok(raw) = std::fs::read_to_string(&path) else {
                continue;
            };
            let Ok(val) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            let Some(providers) = val.get("providers").and_then(|v| v.as_array()) else {
                continue;
            };
            let local_providers: Vec<&Value> = providers
                .iter()
                .filter(|p| p.get("kind").and_then(|v| v.as_str()) == Some("local"))
                .collect();
            let chosen = local_providers
                .iter()
                .copied()
                .find(|p| {
                    p.get("default_base_url")
                        .and_then(|v| v.as_str())
                        .map(|u| is_loopback_url_reachable(u, 15))
                        .unwrap_or(false)
                })
                .or_else(|| {
                    local_providers
                        .iter()
                        .copied()
                        .find(|p| p.get("id").and_then(|v| v.as_str()) == Some("splash-local"))
                })
                .or_else(|| local_providers.first().copied());
            if let Some(p) = chosen {
                if url.is_empty() {
                    if let Some(u) = p
                        .get("default_base_url")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        url = format!("{}/chat/completions", u.trim_end_matches('/'));
                    }
                }
                if model.is_empty() {
                    if let Some(m) = p
                        .get("example_models")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        model = m.to_string();
                    }
                }
                break;
            }
        }
    }

    (url, model)
}

impl Default for FastReplyConfig {
    fn default() -> Self {
        let (data_url, data_model) = resolve_default_llm_from_data();
        let splash_url = std::env::var("XDIVE_FAST_LLM_URL")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(data_url);
        let splash_model = std::env::var("XDIVE_FAST_LLM_MODEL")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(data_model);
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
            splash_url,
            splash_model,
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
        mut on_clause: F,
    ) -> FastReplyOutcome
    where
        F: FnMut(&str),
    {
        // Supersede any older in-flight voice turn so turns NEVER stack up or talk over each other!
        let my_gen = cancel_active_voice_turns();
        cancel_flag.store(false, Ordering::Release);
        let is_stale = || {
            cancel_flag.load(Ordering::Acquire)
                || ACTIVE_VOICE_GEN.load(Ordering::Acquire) != my_gen
        };

        // Branch 2: Parallel deep-work dispatch (never blocks fast spoken reply!)
        let actors_woken = if decision.wake_actors {
            dispatch_to_actors_parallel(state, decision)
        } else {
            Vec::new()
        };

        let coord_settings = state.coordinator_runtime().current_settings();
        let resolved_ep = state.coordinator_runtime().resolve_active_endpoint();
        let active_model = resolved_ep
            .as_ref()
            .map(|ep| ep.model.clone())
            .filter(|m| !m.trim().is_empty())
            .unwrap_or_else(|| self.config.splash_model.clone());
        let effective_voice: Option<String> = voice_override
            .filter(|v| !v.trim().is_empty())
            .map(String::from)
            .or_else(|| coord_settings.tts_voice.clone());
        let tts_enabled = coord_settings.tts_enabled.unwrap_or(true);
        let tts_rate = coord_settings.tts_rate;

        if !decision.fast_spoke {
            return FastReplyOutcome {
                reply_text: String::new(),
                first_clause: String::new(),
                fast_spoke: false,
                llm_ttft_ms: 0.0,
                llm_total_ms: 0.0,
                tts_first_ms: 0.0,
                tts_bytes: 0,
                cancelled: false,
                actors_woken,
                model_used: active_model,
            };
        }

        let data_dir = state.data_dir_resolved();
        // Zero hot-path disk reads: inspect Decide-Once `Arc<CompiledPrefix>` inline standing rules!
        let compiled_ctx = state.coordinator_runtime().harness().compiled_context_prefix();
        let instructions_quiet = compiled_ctx
            .as_deref()
            .map(|p| {
                let l = p.inline_standing_rules.to_lowercase();
                l.contains("text only")
                    || l.contains("do not speak")
                    || l.contains("don't speak")
                    || l.contains("stay silent")
            })
            .unwrap_or(false);
        let tts_enabled = tts_enabled && !instructions_quiet;

        // Deterministic voice-editable standing instructions fast-path
        if let Some(rule_reply) = try_apply_standing_rule_from_turn_in(&data_dir, &decision.text) {
            // Decide-Once: refresh compiled prefix immediately on standing-rule write!
            let _ = state.coordinator_runtime().refresh_context();
            let mut tts_first_ms = 0.0_f64;
            let mut tts_bytes = 0usize;
            if !is_stale() {
                on_clause(&rule_reply);
                if tts_enabled {
                    if !synthesize_only_tts {
                        tts_playing.store(true, Ordering::Release);
                    }
                    let (_, ms, bytes) = self.speak_kokoro_with_rate(
                        &rule_reply,
                        effective_voice.as_deref(),
                        tts_rate,
                        synthesize_only_tts,
                    );
                    tts_first_ms = ms;
                    tts_bytes = bytes;
                    tts_playing.store(false, Ordering::Release);
                }
                let wal_seq = state.coordinator_runtime().harness().wal.current_max_seq();
                state
                    .coordinator_runtime()
                    .harness()
                    .memory
                    .record_turn_detailed(
                        session_id,
                        wal_seq,
                        "voice",
                        None,
                        &decision.text,
                        &rule_reply,
                        Vec::new(),
                        Vec::new(),
                    );
            }
            return FastReplyOutcome {
                reply_text: rule_reply.clone(),
                first_clause: rule_reply,
                fast_spoke: true,
                llm_ttft_ms: 0.0,
                llm_total_ms: 0.0,
                tts_first_ms,
                tts_bytes,
                cancelled: is_stale(),
                actors_woken,
                model_used: "deterministic:standing-instructions".to_string(),
            };
        }

        // Unified Goose `oi-kit` multi-step CoordinatorHarness execution with live sentence-chunked
        // Kokoro TTS streaming over an mpsc channel!
        let cancel_token = TurnCancelToken::new();
        let watcher_done = Arc::new(AtomicBool::new(false));
        let watcher_done_bg = Arc::clone(&watcher_done);
        let cancel_flag_bg = Arc::clone(cancel_flag);
        let cancel_tok_bg = cancel_token.clone();
        let watcher = thread::Builder::new()
            .name("xdive-voice-cancel-bridge".to_string())
            .spawn(move || {
                while !watcher_done_bg.load(Ordering::Acquire) {
                    if cancel_flag_bg.load(Ordering::Acquire)
                        || ACTIVE_VOICE_GEN.load(Ordering::Acquire) != my_gen
                    {
                        cancel_tok_bg.cancel("voice_barge_in");
                        break;
                    }
                    thread::sleep(Duration::from_millis(15));
                }
            })
            .ok();

        let (delta_tx, delta_rx) = mpsc::channel::<String>();
        let state_bg = Arc::clone(state);
        let prompt_text = if decision.wake_actors {
            format!("(delegated to agents) {}", decision.text)
        } else {
            decision.text.clone()
        };
        let cancel_for_harness = cancel_token.clone();

        if tts_enabled && !synthesize_only_tts {
            tts_playing.store(true, Ordering::Release);
        }

        let mut first_clause = String::new();
        let mut tts_first_ms = 0.0_f64;
        let mut tts_bytes = 0usize;
        let mut spoke_first = false;
        let mut pending_clause = String::new();

        let effective_session_id = if session_id.trim().is_empty() {
            "voice:session".to_string()
        } else {
            session_id.to_string()
        };
        let harness_res = thread::scope(|scope| {
            let worker = scope.spawn(move || {
                let res = state_bg.coordinator_runtime().run_voice_harness_turn(
                    &state_bg,
                    &effective_session_id,
                    &prompt_text,
                    speaker_similarity,
                    cancel_for_harness,
                    move |delta| {
                        let _ = delta_tx.send(delta.to_string());
                    },
                );
                res
            });

            // Stream clauses to Kokoro as deltas arrive from Splash `:8181`, checking `is_stale()`
            // before AND after every spoken clause so barge-in kills multi-sentence paragraphs at once!
            while let Ok(delta) = delta_rx.recv() {
                if is_stale() {
                    cancel_token.cancel("voice_barge_in");
                    let _ = self.stop_kokoro_playback();
                    break;
                }
                pending_clause.push_str(&delta);
                if is_clause_ready(&pending_clause) {
                    let clause = pending_clause.trim().to_string();
                    pending_clause.clear();
                    if !clause.is_empty() && !is_stale() {
                        if !spoke_first {
                            spoke_first = true;
                            first_clause = clause.clone();
                        }
                        on_clause(&clause);
                        if tts_enabled {
                            let (_, ms, bytes) = self.speak_kokoro_with_rate(
                                &clause,
                                effective_voice.as_deref(),
                                tts_rate,
                                synthesize_only_tts,
                            );
                            if tts_first_ms == 0.0 {
                                tts_first_ms = ms;
                            }
                            tts_bytes += bytes;
                            if is_stale() {
                                cancel_token.cancel("voice_barge_in");
                                let _ = self.stop_kokoro_playback();
                                break;
                            }
                        }
                    }
                }
            }

            worker.join().unwrap_or_else(|_| Err("voice harness worker panicked".to_string()))
        });

        watcher_done.store(true, Ordering::Release);
        if let Some(h) = watcher {
            let _ = h.join();
        }

        let (reply_text, llm_ttft_ms, llm_total_ms, cancelled) = match harness_res {
            Ok(outcome) => (
                outcome.final_text,
                outcome.ttft_ms.unwrap_or(outcome.total_ms) as f64,
                outcome.total_ms as f64,
                outcome.status == RunStatus::Cancelled || is_stale(),
            ),
            Err(_) => {
                let fallback = if decision.wake_actors {
                    "On it — I sent that to your team.".to_string()
                } else {
                    "Got it.".to_string()
                };
                if pending_clause.is_empty() && !spoke_first {
                    pending_clause = fallback.clone();
                }
                (fallback, 0.0, 0.0, is_stale())
            }
        };

        // Speak remaining tail clause (or final_text if model produced a summary without streaming deltas)
        let tail = if !pending_clause.trim().is_empty() {
            pending_clause.trim().to_string()
        } else if !spoke_first && !reply_text.trim().is_empty() {
            reply_text.trim().to_string()
        } else {
            String::new()
        };

        if !tail.is_empty() && !cancelled && !is_stale() {
            if !spoke_first {
                first_clause = tail.clone();
            }
            on_clause(&tail);
            if tts_enabled {
                let (_, ms, bytes) = self.speak_kokoro_with_rate(
                    &tail,
                    effective_voice.as_deref(),
                    tts_rate,
                    synthesize_only_tts,
                );
                if !spoke_first {
                    tts_first_ms = ms;
                    spoke_first = true;
                }
                tts_bytes += bytes;
            } else if !spoke_first {
                spoke_first = true;
            }
        }

        if cancelled || is_stale() {
            let _ = self.stop_kokoro_playback();
        }
        tts_playing.store(false, Ordering::Release);

        FastReplyOutcome {
            reply_text,
            first_clause,
            fast_spoke: spoke_first,
            llm_ttft_ms,
            llm_total_ms,
            tts_first_ms,
            tts_bytes,
            cancelled: cancelled || is_stale(),
            actors_woken,
            model_used: active_model,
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
    let actors_val = state.list_actors(None);
    let mut targets = decision.target_actors.clone();
    if targets.is_empty() {
        if let Some(arr) = actors_val.get("actors").and_then(|v| v.as_array()) {
            for row in arr {
                let on_call = row.get("on_call").and_then(|v| v.as_bool()).unwrap_or(false);
                if on_call {
                    if let Some(id) = row
                        .get("id")
                        .or_else(|| row.get("client"))
                        .and_then(|v| v.as_str())
                    {
                        targets.push(id.to_string());
                    }
                }
            }
        }
    }

    let state_bg = Arc::clone(state);
    let text = decision.text.clone();
    let targets_bg = targets.clone();
    let _ = thread::Builder::new()
        .name("xdive-voice-wake".to_string())
        .spawn(move || {
            let mut desk_ev = Map::new();
            desk_ev.insert("actor_id".to_string(), Value::String("actor:person".to_string()));
            desk_ev.insert("actor_name".to_string(), Value::String("You".to_string()));
            desk_ev.insert("mine".to_string(), Value::Bool(true));
            desk_ev.insert("modality".to_string(), Value::String("voice".to_string()));
            desk_ev.insert("text".to_string(), Value::String(text.clone()));
            desk_ev.insert("partial".to_string(), Value::Bool(false));
            let _ = state_bg.append_or_update_desk_event(&desk_ev);

            let mut focus = Map::new();
            focus.insert("utterance".to_string(), Value::String(text.clone()));
            focus.insert("actor".to_string(), Value::String("actor:person".to_string()));
            let _ = state_bg.update_speech_focus(&focus);

            state_bg.voice_runtime().enqueue_heard_line(&text, &targets_bg);
            if !targets_bg.is_empty() {
                let _ = state_bg.dispatch_wake_or_steer(&targets_bg, &text, "voice");
            }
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
    fn standing_rule_turn_helper_mutates_and_replies_crisply() {
        let dir = std::env::temp_dir().join(format!(
            "xdive-fast-reply-rules-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let instr_path = dir.join("coordinator-instructions.md");
        let _ = std::fs::remove_file(&instr_path);

        let reply = try_apply_standing_rule_from_turn_in(
            &dir,
            "Remember: always open apps via Raycast",
        );
        assert_eq!(
            reply.as_deref(),
            Some("Saved to your instructions: always open apps via Raycast.")
        );
        let saved = std::fs::read_to_string(&instr_path).unwrap();
        assert!(saved.contains("always open apps via Raycast"));

        let forget = try_apply_standing_rule_from_turn_in(&dir, "Forget the rule about Raycast");
        assert_eq!(
            forget.as_deref(),
            Some("Removed from your instructions: always open apps via Raycast.")
        );
        let after = std::fs::read_to_string(&instr_path).unwrap();
        assert!(!after.contains("Raycast"));

        assert_eq!(
            try_apply_standing_rule_from_turn_in(&dir, "What is on my screen?"),
            None
        );
        let _ = std::fs::remove_dir_all(&dir);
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
