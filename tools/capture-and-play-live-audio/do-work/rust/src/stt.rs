//! Open-DATA Speech-to-Text (STT) provider trait, registry, and protocol adapters.
//!
//! Full Rust port of `stt.py` upgraded to Pattern 81 (Enum Dissolution):
//! - ZERO hardcoded vendor enums! Every provider/protocol (`multipart_wav`, `inline_json_audio`,
//!   `loopback_whisper`, `capped_multipart`, `off`, `fake`, or custom registered providers)
//!   is resolved via open string keys in `SttProviderRegistry` + DATA `SttProviderSpec`.
//! - Strict literal loopback enforcement (`127.0.0.0/8` or `::1`, refusing hostnames like
//!   `localhost` that `/etc/hosts` could redirect off-machine), zero proxy, zero redirects.

use crate::chimes::encode_wav_bytes;
use crate::error::LiveAudioError;
use crate::resample_pcm16;
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{IpAddr, TcpStream, ToSocketAddrs};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const LOCAL_VENDOR: &str = "whisper-local";
pub const HEARING_VENDOR: &str = "local";
pub const LOCAL_RATE: u32 = 16_000;
pub const LOCAL_DEFAULT_MODEL: &str = "whisper-1";

pub fn default_languages() -> HashMap<&'static str, &'static str> {
    HashMap::from([
        ("en", "English"),
        ("es", "Spanish"),
        ("fr", "French"),
        ("de", "German"),
        ("pt", "Portuguese"),
        ("ar", "Arabic"),
        ("hi", "Hindi"),
        ("zh", "Chinese"),
        ("ja", "Japanese"),
        ("ko", "Korean"),
        ("ru", "Russian"),
        ("it", "Italian"),
        ("nl", "Dutch"),
        ("pl", "Polish"),
        ("tr", "Turkish"),
        ("uk", "Ukrainian"),
    ])
}

/// Split `"vendor:model"` spec into `(vendor, model)`.
pub fn split_spec(spec: &str) -> (String, String) {
    let trimmed = spec.trim();
    if let Some((v, m)) = trimmed.split_once(':') {
        (v.trim().to_lowercase(), m.trim().to_string())
    } else {
        (trimmed.to_lowercase(), String::new())
    }
}

/// Normalize ISO 639-1 language code (`"pt-BR"` -> `"pt"`, `"auto"` / `""` -> `""`).
pub fn normalize_language(code: Option<&str>) -> Result<String, LiveAudioError> {
    let raw = code
        .unwrap_or("")
        .trim()
        .to_lowercase()
        .replace('_', "-");
    if raw.is_empty() || raw == "auto" || raw == "detect" {
        return Ok(String::new());
    }
    let base = raw.split('-').next().unwrap_or("");
    let ok = (2..=3).contains(&base.len()) && base.bytes().all(|b| b.is_ascii_lowercase());
    if !ok {
        return Err(LiveAudioError::UnknownLanguage {
            code: code.unwrap_or("").to_string(),
        });
    }
    Ok(base.to_string())
}

pub fn language_name(code: Option<&str>) -> Result<String, LiveAudioError> {
    let base = normalize_language(code)?;
    let map = default_languages();
    Ok(map
        .get(base.as_str())
        .map(|s| (*s).to_string())
        .unwrap_or(base))
}

/// Encode mono 16-bit PCM bytes into WAV bytes.
pub fn pcm_to_wav(pcm: &[u8], rate: u32) -> Vec<u8> {
    encode_wav_bytes(pcm, rate, 1)
}

/// Duration in seconds of 16-bit mono PCM bytes.
pub fn pcm_seconds(pcm: &[u8], rate: u32) -> f64 {
    if rate == 0 {
        0.0
    } else {
        (pcm.len() as f64) / (2.0 * rate as f64)
    }
}

/// Strict literal loopback URL check: ONLY `127.0.0.0/8` or `::1` pass (refuses `localhost`, DNS names, and userinfo).
pub fn loopback_url(url: &str) -> Result<String, LiveAudioError> {
    let trimmed = url.trim();
    let rest = if let Some(r) = trimmed.strip_prefix("http://") {
        r
    } else if let Some(r) = trimmed.strip_prefix("https://") {
        r
    } else {
        return Err(LiveAudioError::InvalidEndpointUrl {
            url: url.to_string(),
            reason: "local speech-to-text URL must be http://127.0.0.1:PORT/v1".to_string(),
        });
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.is_empty() {
        return Err(LiveAudioError::InvalidEndpointUrl {
            url: url.to_string(),
            reason: "missing host".to_string(),
        });
    }
    if authority.contains('@') {
        return Err(LiveAudioError::InvalidEndpointUrl {
            url: url.to_string(),
            reason: "local speech-to-text URL must not carry a user name or password".to_string(),
        });
    }
    let host = if authority.starts_with('[') {
        authority
            .split(']')
            .next()
            .unwrap_or("")
            .trim_start_matches('[')
    } else {
        authority.split(':').next().unwrap_or("")
    };
    let is_literal_loopback = host
        .parse::<IpAddr>()
        .map(|ip| ip.is_loopback())
        .unwrap_or(false);
    if !is_literal_loopback {
        return Err(LiveAudioError::NonLoopbackEndpoint {
            host: host.to_string(),
            message: format!(
                "local speech-to-text must listen on 127.0.0.1 (this Mac only), got host '{host}'"
            ),
        });
    }
    Ok(trimmed.trim_end_matches('/').to_string())
}

/// True when `stt_spec` stays strictly on this machine according to open local vendor prefixes.
pub fn voice_stays_local(stt_spec: &str, local_vendors: &[String]) -> bool {
    let (vendor, _) = split_spec(stt_spec);
    if vendor == LOCAL_VENDOR || vendor == HEARING_VENDOR {
        return true;
    }
    if local_vendors.is_empty() {
        matches!(vendor.as_str(), "parakeet" | "canary" | "whisper" | "moonshine")
    } else {
        local_vendors
            .iter()
            .any(|v| v.eq_ignore_ascii_case(&vendor))
    }
}

/// Build an RFC 7578 `multipart/form-data` body carrying text fields + `file` (`audio.wav`).
pub fn build_multipart_wav_body(
    fields: &[(String, String)],
    wav_bytes: &[u8],
    boundary: &str,
) -> Vec<u8> {
    let mut body = Vec::with_capacity(wav_bytes.len() + 512);
    for (k, v) in fields {
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(
            format!("Content-Disposition: form-data; name=\"{k}\"\r\n\r\n{v}\r\n").as_bytes(),
        );
    }
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(
        b"Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n",
    );
    body.extend_from_slice(wav_bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    body
}

/// Open DATA descriptor for an STT request/provider configuration (zero closed vendor enums).
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct SttProviderSpec {
    pub id: String,
    pub vendor: String,
    pub model: String,
    /// Open protocol key: e.g. `"multipart_wav"`, `"inline_json_audio"`, `"loopback_whisper"`,
    /// `"capped_multipart"`, `"off"`, `"fake"`, or any user-registered protocol.
    pub protocol: String,
    #[serde(default)]
    pub base_url: String,
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub api_key: Option<String>,
    #[serde(default)]
    pub keyless: bool,
    #[serde(default)]
    pub language: String,
    #[serde(default)]
    pub max_seconds: Option<f64>,
    #[serde(default = "default_timeout_s")]
    pub timeout_s: f64,
    #[serde(default)]
    pub extra: HashMap<String, Value>,
}

fn default_timeout_s() -> f64 {
    30.0
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SttTranscript {
    pub text: String,
    pub provider: String,
    pub latency_ms: f64,
    pub audio_seconds: f64,
    pub language: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SttHttpRequestPreview {
    pub url: String,
    pub method: String,
    pub content_type: String,
    pub headers: HashMap<String, String>,
    pub form_fields: HashMap<String, String>,
    pub body_bytes: usize,
}

/// Open HTTP transport trait so real loopback/HTTPS HTTP and deterministic mock transports share one path.
pub trait SttHttpTransport: Send + Sync {
    fn post(
        &self,
        url: &str,
        headers: &[(String, String)],
        content_type: &str,
        body: &[u8],
        timeout: Duration,
    ) -> Result<(u16, Vec<u8>), LiveAudioError>;

    fn get(
        &self,
        url: &str,
        headers: &[(String, String)],
        timeout: Duration,
    ) -> Result<(u16, Vec<u8>), LiveAudioError> {
        let _ = (url, headers, timeout);
        Err(LiveAudioError::Io {
            message: "HTTP GET not implemented for this transport".to_string(),
        })
    }
}

/// Decode an HTTP/1.1 `Transfer-Encoding: chunked` body cleanly without panicking on malformed frames.
pub fn decode_chunked_body(raw: &[u8]) -> Result<Vec<u8>, LiveAudioError> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < raw.len() {
        let Some(rel_end) = raw[pos..].windows(2).position(|w| w == b"\r\n") else {
            return Err(LiveAudioError::Http {
                status: 0,
                message: "malformed chunked HTTP body (missing CRLF)".to_string(),
            });
        };
        let size_line = std::str::from_utf8(&raw[pos..pos + rel_end]).map_err(|_| {
            LiveAudioError::Http {
                status: 0,
                message: "malformed chunk size line".to_string(),
            }
        })?;
        let hex_part = size_line.split(';').next().unwrap_or("").trim();
        let chunk_len = usize::from_str_radix(hex_part, 16).map_err(|_| LiveAudioError::Http {
            status: 0,
            message: format!("invalid chunk size '{hex_part}'"),
        })?;
        pos += rel_end + 2;
        if chunk_len == 0 {
            break;
        }
        let end = pos.checked_add(chunk_len).ok_or_else(|| LiveAudioError::Http {
            status: 0,
            message: "chunk size overflow".to_string(),
        })?;
        if end > raw.len() {
            return Err(LiveAudioError::Http {
                status: 0,
                message: "truncated chunked HTTP body".to_string(),
            });
        }
        out.extend_from_slice(&raw[pos..end]);
        pos = end;
        if raw.get(pos..pos + 2) == Some(b"\r\n") {
            pos += 2;
        }
    }
    Ok(out)
}

fn parse_http_response(raw: &[u8]) -> Result<(u16, Vec<u8>), LiveAudioError> {
    let header_end = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| LiveAudioError::Http {
            status: 0,
            message: "malformed HTTP response".to_string(),
        })?;
    let head_str = String::from_utf8_lossy(&raw[..header_end]);
    let status = head_str
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    let is_chunked = head_str.lines().skip(1).any(|line| {
        if let Some((k, v)) = line.split_once(':') {
            k.trim().eq_ignore_ascii_case("transfer-encoding")
                && v.to_ascii_lowercase().contains("chunked")
        } else {
            false
        }
    });
    let body_raw = &raw[header_end + 4..];
    let body = if is_chunked {
        decode_chunked_body(body_raw)?
    } else {
        body_raw.to_vec()
    };
    Ok((status, body))
}

#[allow(deprecated)]
fn build_rustls_client_config() -> Result<Arc<rustls::ClientConfig>, LiveAudioError> {
    let mut roots = rustls::RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let cfg = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|e| LiveAudioError::Io {
            message: format!("TLS protocol config error: {e}"),
        })?
        .with_root_certificates(roots)
        .with_no_client_auth();
    Ok(Arc::new(cfg))
}

/// Pure-Rust HTTP/1.1 + HTTPS (`rustls`) transport with chunked transfer decoding,
/// zero redirects, and zero proxy env vars.
pub struct StdHttpTransport;

impl StdHttpTransport {
    pub fn request(
        &self,
        method: &str,
        url: &str,
        headers: &[(String, String)],
        content_type: Option<&str>,
        body: &[u8],
        timeout: Duration,
    ) -> Result<(u16, Vec<u8>), LiveAudioError> {
        let (is_tls, rest) = if let Some(r) = url.strip_prefix("https://") {
            (true, r)
        } else if let Some(r) = url.strip_prefix("http://") {
            (false, r)
        } else {
            return Err(LiveAudioError::InvalidEndpointUrl {
                url: url.to_string(),
                reason: "unsupported URL scheme (expected http:// or https://)".to_string(),
            });
        };
        let (authority, path) = match rest.find('/') {
            Some(idx) => (&rest[..idx], &rest[idx..]),
            None => (rest, "/"),
        };
        if authority.is_empty() || authority.contains('@') {
            return Err(LiveAudioError::InvalidEndpointUrl {
                url: url.to_string(),
                reason: "invalid authority (empty or carries userinfo)".to_string(),
            });
        }
        let default_port = if is_tls { 443 } else { 80 };
        let (host, addr_str) = if authority.starts_with('[') {
            let host_only = authority
                .split(']')
                .next()
                .unwrap_or("")
                .trim_start_matches('[');
            let has_port = authority
                .split_once("]:")
                .map(|(_, p)| !p.is_empty())
                .unwrap_or(false);
            let addr = if has_port {
                authority.to_string()
            } else {
                format!("{authority}:{default_port}")
            };
            (host_only.to_string(), addr)
        } else if let Some((h, p)) = authority.rsplit_once(':') {
            (h.to_string(), format!("{h}:{p}"))
        } else {
            (authority.to_string(), format!("{authority}:{default_port}"))
        };

        let sock_addr = addr_str
            .to_socket_addrs()
            .map_err(|e| LiveAudioError::Io {
                message: format!("resolve {addr_str}: {e}"),
            })?
            .next()
            .ok_or_else(|| LiveAudioError::Io {
                message: format!("no socket address for {addr_str}"),
            })?;

        let clamped_timeout = timeout.clamp(Duration::from_millis(50), Duration::from_secs(600));
        let mut tcp = TcpStream::connect_timeout(
            &sock_addr,
            clamped_timeout.min(Duration::from_secs(5)),
        )
        .map_err(|e| LiveAudioError::Io {
            message: format!("connect {addr_str}: {e}"),
        })?;
        let _ = tcp.set_read_timeout(Some(clamped_timeout));
        let _ = tcp.set_write_timeout(Some(clamped_timeout));

        let mut req_head = format!("{method} {path} HTTP/1.1\r\nHost: {authority}\r\n");
        if let Some(ct) = content_type {
            req_head.push_str(&format!("Content-Type: {ct}\r\n"));
        }
        if !body.is_empty() || method.eq_ignore_ascii_case("POST") || method.eq_ignore_ascii_case("PUT") {
            req_head.push_str(&format!("Content-Length: {}\r\n", body.len()));
        }
        req_head.push_str("Connection: close\r\n");
        for (k, v) in headers {
            req_head.push_str(&format!("{k}: {v}\r\n"));
        }
        req_head.push_str("\r\n");

        let mut req_buf = Vec::with_capacity(req_head.len() + body.len());
        req_buf.extend_from_slice(req_head.as_bytes());
        req_buf.extend_from_slice(body);

        let mut raw = Vec::new();
        if is_tls {
            let tls_cfg = build_rustls_client_config()?;
            let server_name = rustls_pki_types::ServerName::try_from(host.clone()).map_err(|_| {
                LiveAudioError::InvalidEndpointUrl {
                    url: url.to_string(),
                    reason: format!("invalid TLS server name '{host}'"),
                }
            })?;
            let mut conn = rustls::ClientConnection::new(tls_cfg, server_name).map_err(|e| {
                LiveAudioError::Io {
                    message: format!("TLS client init error: {e}"),
                }
            })?;
            let mut tls_stream = rustls::Stream::new(&mut conn, &mut tcp);
            tls_stream
                .write_all(&req_buf)
                .and_then(|_| tls_stream.flush())
                .map_err(|e| LiveAudioError::Io {
                    message: format!("write HTTPS request: {e}"),
                })?;
            if let Err(e) = tls_stream.read_to_end(&mut raw) {
                // Some servers close TLS without close_notify after sending full HTTP body.
                if raw.is_empty() {
                    return Err(LiveAudioError::Io {
                        message: format!("read HTTPS response: {e}"),
                    });
                }
            }
        } else {
            tcp.write_all(&req_buf).map_err(|e| LiveAudioError::Io {
                message: format!("write HTTP request: {e}"),
            })?;
            tcp.read_to_end(&mut raw).map_err(|e| LiveAudioError::Io {
                message: format!("read HTTP response: {e}"),
            })?;
        }

        parse_http_response(&raw)
    }
}

impl SttHttpTransport for StdHttpTransport {
    fn post(
        &self,
        url: &str,
        headers: &[(String, String)],
        content_type: &str,
        body: &[u8],
        timeout: Duration,
    ) -> Result<(u16, Vec<u8>), LiveAudioError> {
        self.request("POST", url, headers, Some(content_type), body, timeout)
    }

    fn get(
        &self,
        url: &str,
        headers: &[(String, String)],
        timeout: Duration,
    ) -> Result<(u16, Vec<u8>), LiveAudioError> {
        self.request("GET", url, headers, None, &[], timeout)
    }
}

/// Sanitize and clamp a timeout in seconds into `[1.0, 600.0]` safely (rejecting NaN/Inf panics).
pub fn safe_timeout_duration(timeout_s: f64) -> Duration {
    let clamped = if timeout_s.is_finite() {
        timeout_s.clamp(1.0, 600.0)
    } else {
        30.0
    };
    Duration::from_secs_f64(clamped)
}

/// Probe whether a local Whisper server answers on loopback (`GET {base}/models`, then `GET {origin}/`).
/// Plain words, never panics, enforces literal loopback, zero redirects, zero proxies (`stt.py:308-329`).
pub fn probe_local(base_url: &str, timeout_s: f64) -> String {
    let base = match loopback_url(base_url) {
        Ok(b) => b,
        Err(e) => return format!("REFUSED: {e}"),
    };
    let origin = if let Some(scheme_end) = base.find("://") {
        let after = &base[scheme_end + 3..];
        let auth = after.split(['/', '?', '#']).next().unwrap_or(after);
        format!("{}{auth}/", &base[..scheme_end + 3])
    } else {
        format!("{base}/")
    };
    let timeout = if timeout_s.is_finite() {
        Duration::from_secs_f64(timeout_s.clamp(0.05, 60.0))
    } else {
        Duration::from_secs(1)
    };
    let transport = StdHttpTransport;
    let mut last_status = 0u16;
    for url in [format!("{base}/models"), origin] {
        match transport.get(&url, &[], timeout) {
            Ok((status, _)) => {
                last_status = status;
                if (300..400).contains(&status) {
                    return format!("REFUSED: {url} redirects elsewhere");
                }
                if (1..400).contains(&status) {
                    return format!("answers at {base}");
                }
            }
            Err(_) => {
                return format!("not running ({base})");
            }
        }
    }
    format!("answers at {base} (HTTP {last_status} on GET; transcription not checked)")
}

/// Pattern 81 open trait for any STT provider implementation.
pub trait SttProvider: Send + Sync {
    fn name(&self) -> String;
    fn key_missing(&self) -> bool;
    fn transcribe(&self, pcm: &[u8], rate: u32) -> Result<SttTranscript, LiveAudioError>;
}

/// `stt = "off"` provider: refuses every utterance before audio leaves.
pub struct OffStt;

impl SttProvider for OffStt {
    fn name(&self) -> String {
        "off".to_string()
    }
    fn key_missing(&self) -> bool {
        false
    }
    fn transcribe(&self, _pcm: &[u8], _rate: u32) -> Result<SttTranscript, LiveAudioError> {
        Err(LiveAudioError::SpeechOff {
            message: "push to talk is off: pick a speech model on this computer, or set stt"
                .to_string(),
        })
    }
}

/// Deterministic `fake:<text>` provider matching Python's `FakeSTT` (partial growth by audio length).
pub struct FakeStt {
    pub text: String,
    calls: Mutex<u64>,
}

impl FakeStt {
    pub fn new(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            calls: Mutex::new(0),
        }
    }

    pub fn calls(&self) -> u64 {
        *self.calls.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl SttProvider for FakeStt {
    fn name(&self) -> String {
        "fake".to_string()
    }
    fn key_missing(&self) -> bool {
        false
    }
    fn transcribe(&self, pcm: &[u8], rate: u32) -> Result<SttTranscript, LiveAudioError> {
        let t0 = Instant::now();
        *self.calls.lock().unwrap_or_else(|e| e.into_inner()) += 1;
        let words: Vec<&str> = self.text.split_whitespace().collect();
        let secs = pcm_seconds(pcm, rate);
        let n = ((secs * 3.0) as usize).clamp(1, words.len().max(1));
        let out = if words.is_empty() {
            String::new()
        } else {
            words[..n.min(words.len())].join(" ")
        };
        Ok(SttTranscript {
            text: out,
            provider: self.name(),
            latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
            audio_seconds: secs,
            language: String::new(),
        })
    }
}

/// Generic DATA-driven HTTP STT client supporting `multipart_wav`, `loopback_whisper`,
/// `capped_multipart`, and `inline_json_audio` without hardcoding vendor enums!
pub struct DataDrivenHttpStt {
    pub spec: SttProviderSpec,
    transport: Arc<dyn SttHttpTransport>,
}

impl DataDrivenHttpStt {
    pub fn new(
        mut spec: SttProviderSpec,
        transport: Arc<dyn SttHttpTransport>,
    ) -> Result<Self, LiveAudioError> {
        spec.language = normalize_language(Some(&spec.language))?;
        if spec.protocol == "loopback_whisper" {
            spec.base_url = loopback_url(&spec.base_url)?;
            spec.keyless = true;
            if spec.model.trim().is_empty() {
                spec.model = LOCAL_DEFAULT_MODEL.to_string();
            }
        }
        Ok(Self { spec, transport })
    }

    pub fn form_fields(&self) -> HashMap<String, String> {
        let mut fields = HashMap::new();
        if self.spec.protocol != "capped_multipart" && !self.spec.model.is_empty() {
            fields.insert("model".to_string(), self.spec.model.clone());
            fields.insert("response_format".to_string(), "json".to_string());
        }
        if !self.spec.language.is_empty() && self.spec.protocol != "capped_multipart" {
            fields.insert("language".to_string(), self.spec.language.clone());
        }
        fields
    }

    pub fn preview_request(&self, pcm: &[u8], rate: u32) -> Result<SttHttpRequestPreview, LiveAudioError> {
        let base = self.spec.base_url.trim_end_matches('/');
        if self.spec.protocol == "inline_json_audio" {
            let model = self.spec.model.trim_start_matches("models/");
            let path = if self.spec.path.is_empty() {
                format!("/models/{model}:generateContent")
            } else {
                self.spec.path.clone()
            };
            let wav = pcm_to_wav(pcm, rate);
            let b64 = base64::engine::general_purpose::STANDARD.encode(&wav);
            let lang_prefix = if self.spec.language.is_empty() {
                String::new()
            } else {
                format!(
                    "The speaker uses {}. ",
                    language_name(Some(&self.spec.language)).unwrap_or_default()
                )
            };
            let prompt = format!(
                "{lang_prefix}Transcribe this audio verbatim. Return only the spoken words, or an empty string if there is no speech."
            );
            let payload = json!({
                "contents": [{
                    "role": "user",
                    "parts": [
                        {"inline_data": {"mime_type": "audio/wav", "data": b64}},
                        {"text": prompt}
                    ]
                }],
                "generationConfig": {"temperature": 0.0, "maxOutputTokens": 256}
            });
            let body = serde_json::to_vec(&payload).unwrap_or_default();
            let mut headers = HashMap::new();
            headers.insert("content-type".to_string(), "application/json".to_string());
            if let Some(ref k) = self.spec.api_key {
                if !k.is_empty() {
                    headers.insert("x-goog-api-key".to_string(), "<redacted>".to_string());
                }
            }
            return Ok(SttHttpRequestPreview {
                url: format!("{base}{path}"),
                method: "POST".to_string(),
                content_type: "application/json".to_string(),
                headers,
                form_fields: HashMap::new(),
                body_bytes: body.len(),
            });
        }

        let path = if !self.spec.path.is_empty() {
            self.spec.path.clone()
        } else if self.spec.protocol == "capped_multipart" {
            "/v1/tools/asr".to_string()
        } else {
            "/audio/transcriptions".to_string()
        };
        let fields = self.form_fields();
        let pairs: Vec<(String, String)> =
            fields.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
        let wav = pcm_to_wav(pcm, rate);
        let boundary = "----LiveAudioDspBoundary";
        let body = build_multipart_wav_body(&pairs, &wav, boundary);
        let mut headers = HashMap::new();
        if self.spec.api_key.as_deref().is_some_and(|k| !k.is_empty()) && !self.spec.keyless {
            headers.insert("authorization".to_string(), "Bearer <redacted>".to_string());
        }
        Ok(SttHttpRequestPreview {
            url: format!("{base}{path}"),
            method: "POST".to_string(),
            content_type: format!("multipart/form-data; boundary={boundary}"),
            headers,
            form_fields: fields,
            body_bytes: body.len(),
        })
    }
}

impl SttProvider for DataDrivenHttpStt {
    fn name(&self) -> String {
        if self.spec.model.is_empty() {
            self.spec.vendor.clone()
        } else {
            format!("{}:{}", self.spec.vendor, self.spec.model)
        }
    }

    fn key_missing(&self) -> bool {
        if self.spec.keyless {
            return false;
        }
        self.spec
            .api_key
            .as_deref()
            .map(str::trim)
            .unwrap_or("")
            .is_empty()
    }

    fn transcribe(&self, pcm: &[u8], rate: u32) -> Result<SttTranscript, LiveAudioError> {
        if self.key_missing() {
            return Err(LiveAudioError::MissingApiKey {
                provider_spec: self.name(),
                vendor_label: self.spec.vendor.clone(),
            });
        }
        let secs = pcm_seconds(pcm, rate);
        if let Some(limit_s) = self.spec.max_seconds {
            if secs > limit_s {
                return Err(LiveAudioError::AudioTooLong {
                    vendor_label: self.spec.vendor.clone(),
                    seconds_ceil: secs.ceil() as u64,
                    limit_s: limit_s as u64,
                });
            }
        }

        let t0 = Instant::now();
        let timeout = safe_timeout_duration(self.spec.timeout_s);
        let base = self.spec.base_url.trim_end_matches('/');

        let (status, resp_bytes) = if self.spec.protocol == "inline_json_audio" {
            let model = self.spec.model.trim_start_matches("models/");
            let path = if self.spec.path.is_empty() {
                format!("/models/{model}:generateContent")
            } else {
                self.spec.path.clone()
            };
            let wav = pcm_to_wav(pcm, rate);
            let b64 = base64::engine::general_purpose::STANDARD.encode(&wav);
            let lang_prefix = if self.spec.language.is_empty() {
                String::new()
            } else {
                format!(
                    "The speaker uses {}. ",
                    language_name(Some(&self.spec.language)).unwrap_or_default()
                )
            };
            let prompt = format!(
                "{lang_prefix}Transcribe this audio verbatim. Return only the spoken words, or an empty string if there is no speech."
            );
            let payload = json!({
                "contents": [{
                    "role": "user",
                    "parts": [
                        {"inline_data": {"mime_type": "audio/wav", "data": b64}},
                        {"text": prompt}
                    ]
                }],
                "generationConfig": {"temperature": 0.0, "maxOutputTokens": 256}
            });
            let body = serde_json::to_vec(&payload).unwrap_or_default();
            let mut headers = Vec::new();
            if let Some(ref key) = self.spec.api_key {
                headers.push(("x-goog-api-key".to_string(), key.clone()));
            }
            self.transport.post(
                &format!("{base}{path}"),
                &headers,
                "application/json",
                &body,
                timeout,
            )?
        } else {
            let effective_wav = if self.spec.protocol == "loopback_whisper" && rate != LOCAL_RATE {
                let mut i16s = Vec::with_capacity(pcm.len() / 2);
                for chunk in pcm.chunks_exact(2) {
                    i16s.push(i16::from_le_bytes([chunk[0], chunk[1]]));
                }
                let resampled = resample_pcm16(&i16s, rate, LOCAL_RATE);
                let mut rbytes = Vec::with_capacity(resampled.len() * 2);
                for s in resampled {
                    rbytes.extend_from_slice(&s.to_le_bytes());
                }
                pcm_to_wav(&rbytes, LOCAL_RATE)
            } else {
                pcm_to_wav(pcm, rate)
            };
            let path = if !self.spec.path.is_empty() {
                self.spec.path.clone()
            } else if self.spec.protocol == "capped_multipart" {
                "/v1/tools/asr".to_string()
            } else {
                "/audio/transcriptions".to_string()
            };
            let fields: Vec<(String, String)> = self.form_fields().into_iter().collect();
            let boundary = "----LiveAudioDspBoundary";
            let body = build_multipart_wav_body(&fields, &effective_wav, boundary);
            let mut headers = Vec::new();
            if !self.spec.keyless {
                if let Some(ref key) = self.spec.api_key {
                    if !key.is_empty() {
                        headers.push(("authorization".to_string(), format!("Bearer {key}")));
                    }
                }
            }
            self.transport.post(
                &format!("{base}{path}"),
                &headers,
                &format!("multipart/form-data; boundary={boundary}"),
                &body,
                timeout,
            )?
        };

        let latency_ms = t0.elapsed().as_secs_f64() * 1000.0;
        if (300..400).contains(&status) && self.spec.protocol == "loopback_whisper" {
            return Err(LiveAudioError::Http {
                status,
                message: format!("Local Whisper redirected (HTTP {status}); not followed."),
            });
        }
        if status >= 400 || status == 0 {
            let preview = String::from_utf8_lossy(&resp_bytes[..resp_bytes.len().min(200)])
                .into_owned();
            return Err(LiveAudioError::Http {
                status,
                message: preview,
            });
        }

        let parsed: Value =
            serde_json::from_slice(&resp_bytes).map_err(|e| LiveAudioError::InvalidJson {
                message: e.to_string(),
            })?;
        let text = if self.spec.protocol == "inline_json_audio" {
            let mut out = String::new();
            if let Some(cands) = parsed.get("candidates").and_then(|v| v.as_array()) {
                for cand in cands {
                    if let Some(parts) = cand
                        .get("content")
                        .and_then(|c| c.get("parts"))
                        .and_then(|p| p.as_array())
                    {
                        for p in parts {
                            if p.get("thought").and_then(|v| v.as_bool()) == Some(true) {
                                continue;
                            }
                            if let Some(t) = p.get("text").and_then(|v| v.as_str()) {
                                out.push_str(t);
                            }
                        }
                    }
                }
            }
            out.trim().to_string()
        } else {
            parsed
                .get("text")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string()
        };

        Ok(SttTranscript {
            text,
            provider: self.name(),
            latency_ms,
            audio_seconds: secs,
            language: self.spec.language.clone(),
        })
    }
}

/// Pattern 81 Open STT Provider Registry (`HashMap<String, Arc<dyn SttProvider>>`).
#[derive(Default)]
pub struct SttProviderRegistry {
    providers: HashMap<String, Arc<dyn SttProvider>>,
}

impl SttProviderRegistry {
    pub fn new() -> Self {
        let mut reg = Self::default();
        reg.register("off", Arc::new(OffStt));
        reg
    }

    pub fn register(&mut self, id: impl Into<String>, provider: Arc<dyn SttProvider>) {
        self.providers.insert(id.into(), provider);
    }

    pub fn register_from_spec(
        &mut self,
        spec: SttProviderSpec,
        transport: Option<Arc<dyn SttHttpTransport>>,
    ) -> Result<(), LiveAudioError> {
        let id = spec.id.clone();
        match spec.protocol.as_str() {
            "off" => self.register(id, Arc::new(OffStt)),
            "fake" => self.register(id, Arc::new(FakeStt::new(spec.model))),
            _ => {
                let tr = transport.unwrap_or_else(|| Arc::new(StdHttpTransport));
                let client = DataDrivenHttpStt::new(spec, tr)?;
                self.register(id, Arc::new(client));
            }
        }
        Ok(())
    }

    pub fn get(&self, id: &str) -> Option<Arc<dyn SttProvider>> {
        self.providers.get(id).cloned()
    }

    pub fn list(&self) -> Vec<String> {
        let mut keys: Vec<String> = self.providers.keys().cloned().collect();
        keys.sort();
        keys
    }
}
