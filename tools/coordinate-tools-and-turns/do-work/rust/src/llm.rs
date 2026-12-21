//! Dual HTTP / HTTPS OpenAI-Compatible Streaming Client (`Apache-2.0`).
//!
//! - Loopback `http://` fast-path (`TCP_NODELAY`, `enable_thinking: false` on loopback) preserves
//!   `<55 ms` warm KV-cached TTFT on local Splash `:8181` (`Qwen4-35B-A3B-4bit`).
//! - Remote `https://` path uses `rustls` (`ring` + `rustls-native-certs`) for TLS 1.2/1.3 frontier
//!   endpoints (OpenAI, Anthropic proxy, Gemini OpenAI compat, OpenRouter, managed gateway).
//! - Full SSE streaming parser supporting BOTH `choices[0].delta.content` AND multi-call native
//!   `choices[0].delta.tool_calls` accumulation + `finish_reason`.
//! - Cooperative cancellation (`TurnCancelToken`) checked on 50 ms socket read slices so Stop/barge-in
//!   aborts in `< 50 ms`.

use crate::memory::{ChatMessage, ChatToolCall};
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// Cooperative TurnCancelToken (hierarchical atomic cancellation)
// ---------------------------------------------------------------------------

#[derive(Debug, Default)]
struct CancelInner {
    cancelled: AtomicBool,
    reason: Mutex<Option<String>>,
    children: Mutex<Vec<Arc<CancelInner>>>,
}

#[derive(Debug, Clone, Default)]
pub struct TurnCancelToken {
    inner: Arc<CancelInner>,
}

impl TurnCancelToken {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn child_token(&self) -> Self {
        let child = Arc::new(CancelInner::default());
        if self.is_cancelled() {
            child.cancelled.store(true, Ordering::Release);
            if let (Ok(pr), Ok(mut cr)) = (self.inner.reason.lock(), child.reason.lock()) {
                *cr = pr.clone();
            }
        }
        if let Ok(mut children) = self.inner.children.lock() {
            children.push(Arc::clone(&child));
        }
        Self { inner: child }
    }

    pub fn cancel(&self, reason: impl Into<String>) {
        let r = reason.into();
        if let Ok(mut slot) = self.inner.reason.lock() {
            if slot.is_none() {
                *slot = Some(r.clone());
            }
        }
        self.inner.cancelled.store(true, Ordering::Release);
        if let Ok(children) = self.inner.children.lock() {
            for ch in children.iter() {
                if let Ok(mut slot) = ch.reason.lock() {
                    if slot.is_none() {
                        *slot = Some(r.clone());
                    }
                }
                ch.cancelled.store(true, Ordering::Release);
            }
        }
    }

    pub fn is_cancelled(&self) -> bool {
        self.inner.cancelled.load(Ordering::Acquire)
    }

    pub fn reason(&self) -> Option<String> {
        self.inner.reason.lock().ok().and_then(|g| g.clone())
    }
}

// ---------------------------------------------------------------------------
// Provider Request / Response / Trait
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EndpointSpec {
    pub base_url: String,
    pub model: String,
    #[serde(default)]
    pub api_key: Option<String>,
    #[serde(default = "default_true")]
    pub supports_native_tools: bool,
    #[serde(default)]
    pub disable_thinking_on_loopback: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone)]
pub struct ChatRequest {
    pub endpoint: EndpointSpec,
    pub messages: Vec<ChatMessage>,
    pub tools: Vec<Value>,
    pub max_tokens: u32,
    pub temperature: f32,
    pub retry_max_attempts: usize,
    pub retry_base_delay_ms: u64,
}

#[derive(Debug, Clone, Default)]
pub struct ChatResponse {
    pub content: String,
    pub tool_calls: Vec<ChatToolCall>,
    pub finish_reason: Option<String>,
    pub ttft_ms: Option<u64>,
    pub total_ms: u64,
    pub cancelled: bool,
}

pub trait LlmProvider: Send + Sync {
    fn stream_chat(
        &self,
        req: &ChatRequest,
        cancel: &TurnCancelToken,
        on_text_delta: &mut dyn FnMut(&str),
    ) -> Result<ChatResponse, String>;
}

// ---------------------------------------------------------------------------
// URL Parser (HTTP + HTTPS)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedUrl {
    pub is_https: bool,
    pub host: String,
    pub port: u16,
    pub path: String,
}

pub fn parse_http_or_https_url(raw: &str) -> Option<ParsedUrl> {
    let trimmed = raw.trim();
    let (is_https, rest) = if let Some(r) = trimmed.strip_prefix("https://") {
        (true, r)
    } else if let Some(r) = trimmed.strip_prefix("http://") {
        (false, r)
    } else {
        return None;
    };
    let default_port = if is_https { 443 } else { 80 };
    let (host_port, path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], rest[idx..].to_string()),
        None => (rest, "/".to_string()),
    };
    let (host, port) = if let Some(stripped) = host_port.strip_prefix('[') {
        let end = stripped.find(']')?;
        let h = &stripped[..end];
        let after = &stripped[end + 1..];
        let p = after
            .strip_prefix(':')
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(default_port);
        (h.to_string(), p)
    } else if let Some((h, p_str)) = host_port.rsplit_once(':') {
        let p = p_str.parse::<u16>().ok()?;
        (h.to_string(), p)
    } else {
        (host_port.to_string(), default_port)
    };
    if host.is_empty() {
        return None;
    }
    Some(ParsedUrl {
        is_https,
        host,
        port,
        path,
    })
}

pub fn is_loopback_host(host: &str) -> bool {
    matches!(host, "127.0.0.1" | "localhost" | "::1")
}

pub fn chat_completions_url(base_url: &str) -> String {
    let clean = base_url.trim().trim_end_matches('/');
    if clean.ends_with("/chat/completions") {
        clean.to_string()
    } else if clean.ends_with("/v1") {
        format!("{clean}/chat/completions")
    } else {
        format!("{clean}/v1/chat/completions")
    }
}

// ---------------------------------------------------------------------------
// Decide-Once Cache of Text-Only (Non-Vision) Endpoints
// ---------------------------------------------------------------------------

/// Normalized cache key for `(base_url, model)`.
pub fn vision_endpoint_key(endpoint: &EndpointSpec) -> String {
    let base = endpoint.base_url.trim().trim_end_matches('/').to_ascii_lowercase();
    let model = endpoint.model.trim().to_ascii_lowercase();
    format!("{base}|{model}")
}

fn unsupported_vision_cache() -> &'static Mutex<HashSet<String>> {
    static CACHE: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashSet::new()))
}

/// Returns `true` if this `(base_url, model)` endpoint was previously proved text-only (no vision).
pub fn is_vision_unsupported(endpoint: &EndpointSpec) -> bool {
    let key = vision_endpoint_key(endpoint);
    unsupported_vision_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .contains(&key)
}

/// Records this `(base_url, model)` endpoint as text-only (Decide-Once: never send `image_url` again).
pub fn mark_vision_unsupported(endpoint: &EndpointSpec) {
    let key = vision_endpoint_key(endpoint);
    unsupported_vision_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(key);
}

/// Removes this `(base_url, model)` endpoint from the text-only cache (for tests or endpoint reload).
pub fn clear_vision_unsupported(endpoint: &EndpointSpec) {
    let key = vision_endpoint_key(endpoint);
    unsupported_vision_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&key);
}

/// Case-insensitive detection of HTTP/provider errors indicating vision/image input is unsupported.
pub fn is_vision_unsupported_error(err: &str) -> bool {
    let low = err.to_ascii_lowercase();
    low.contains("image input is not supported")
        || low.contains("without vision")
        || low.contains("does not support image")
        || low.contains("vision is not")
        || low.contains("multimodal is not")
}

// ---------------------------------------------------------------------------
// Shared `rustls` ClientConfig (Native OS Certs + Ring)
// ---------------------------------------------------------------------------

fn shared_tls_config() -> Result<Arc<ClientConfig>, String> {
    static CFG: OnceLock<Result<Arc<ClientConfig>, String>> = OnceLock::new();
    CFG.get_or_init(|| {
        let mut root_store = RootCertStore::empty();
        let native = rustls_native_certs::load_native_certs();
        for cert in native.certs {
            let _ = root_store.add(cert);
        }
        if root_store.is_empty() {
            return Err("no native TLS root certificates available".to_string());
        }
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let config = ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .map_err(|e| format!("tls protocol config failed: {e}"))?
            .with_root_certificates(root_store)
            .with_no_client_auth();
        Ok(Arc::new(config))
    })
    .clone()
}

enum TransportStream {
    Plain(TcpStream),
    Tls(Box<StreamOwned<ClientConnection, TcpStream>>),
}

impl Read for TransportStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Self::Plain(s) => s.read(buf),
            Self::Tls(s) => s.read(buf),
        }
    }
}

impl Write for TransportStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Self::Plain(s) => s.write(buf),
            Self::Tls(s) => s.write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Self::Plain(s) => s.flush(),
            Self::Tls(s) => s.flush(),
        }
    }
}

fn connect_transport(parsed: &ParsedUrl, connect_timeout: Duration) -> Result<TransportStream, String> {
    let addrs: Vec<SocketAddr> = (parsed.host.as_str(), parsed.port)
        .to_socket_addrs()
        .map_err(|e| format!("resolve {}:{}: {e}", parsed.host, parsed.port))?
        .collect();
    let addr = addrs
        .into_iter()
        .next()
        .ok_or_else(|| format!("no address resolved for {}:{}", parsed.host, parsed.port))?;
    let tcp = TcpStream::connect_timeout(&addr, connect_timeout)
        .map_err(|e| format!("connect {}:{}: {e}", parsed.host, parsed.port))?;
    let _ = tcp.set_nodelay(true);
    // Short read slice enables <50ms cooperative cancellation without busy-spinning!
    let _ = tcp.set_read_timeout(Some(Duration::from_millis(50)));
    let _ = tcp.set_write_timeout(Some(Duration::from_secs(15)));

    if parsed.is_https {
        let cfg = shared_tls_config()?;
        let server_name = ServerName::try_from(parsed.host.clone())
            .map_err(|_| format!("invalid TLS server name: {}", parsed.host))?;
        let conn = ClientConnection::new(cfg, server_name)
            .map_err(|e| format!("TLS connection init failed: {e}"))?;
        Ok(TransportStream::Tls(Box::new(StreamOwned::new(conn, tcp))))
    } else {
        Ok(TransportStream::Plain(tcp))
    }
}

// ---------------------------------------------------------------------------
// OpenAI-Compatible Dual HTTP/HTTPS Provider Implementation
// ---------------------------------------------------------------------------

#[derive(Debug, Default, Clone)]
pub struct OpenAiCompatibleProvider;

impl OpenAiCompatibleProvider {
    pub fn new() -> Self {
        Self
    }

    /// Perform a single-shot HTTP/HTTPS JSON request (used for `/v1/models` probe or keep-warm).
    pub fn simple_json_request(
        &self,
        url: &str,
        method: &str,
        body: &str,
        bearer: Option<&str>,
        timeout: Duration,
    ) -> Result<(u16, String), String> {
        let parsed = parse_http_or_https_url(url)
            .ok_or_else(|| format!("invalid http/https URL: {url}"))?;
        let mut stream = connect_transport(&parsed, timeout)?;
        let host_hdr = if (parsed.is_https && parsed.port == 443)
            || (!parsed.is_https && parsed.port == 80)
        {
            parsed.host.clone()
        } else {
            format!("{}:{}", parsed.host, parsed.port)
        };
        let mut req = format!(
            "{method} {} HTTP/1.1\r\nHost: {host_hdr}\r\nAccept: application/json\r\nConnection: close\r\n",
            parsed.path
        );
        if let Some(tok) = bearer {
            req.push_str(&format!("Authorization: Bearer {tok}\r\n"));
        }
        if !body.is_empty() || method == "POST" {
            req.push_str("Content-Type: application/json\r\n");
            req.push_str(&format!("Content-Length: {}\r\n", body.len()));
        }
        req.push_str("\r\n");
        stream
            .write_all(req.as_bytes())
            .map_err(|e| format!("write headers: {e}"))?;
        if !body.is_empty() {
            stream
                .write_all(body.as_bytes())
                .map_err(|e| format!("write body: {e}"))?;
        }
        let _ = stream.flush();

        let deadline = Instant::now() + timeout;
        let mut raw = Vec::new();
        let mut buf = [0u8; 4096];
        loop {
            if Instant::now() > deadline {
                return Err("HTTP request timed out".to_string());
            }
            match stream.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => raw.extend_from_slice(&buf[..n]),
                Err(ref e)
                    if e.kind() == io::ErrorKind::WouldBlock
                        || e.kind() == io::ErrorKind::TimedOut =>
                {
                    continue;
                }
                Err(e) => return Err(format!("read response: {e}")),
            }
        }
        let text = String::from_utf8_lossy(&raw).to_string();
        let Some((head, rest)) = text.split_once("\r\n\r\n") else {
            return Err("malformed HTTP response".to_string());
        };
        let status = head
            .lines()
            .next()
            .and_then(|l| l.split_whitespace().nth(1))
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(0);
        let is_chunked = head.lines().any(|l| {
            let low = l.to_ascii_lowercase();
            low.starts_with("transfer-encoding:") && low.contains("chunked")
        });
        let decoded = if is_chunked {
            decode_chunked_body(rest)
        } else {
            rest.to_string()
        };
        Ok((status, decoded))
    }

    /// Send a 1-token keep-warm ping with the exact byte-identical `messages[0]` + Tier-0 `tools[]`
    /// so Splash `:8181` stays GPU-resident and 100% KV prefix-cached!
    pub fn warm_loopback_prefix(
        &self,
        endpoint: &EndpointSpec,
        static_system_prompt: &str,
        tier0_tools: &[Value],
    ) -> Result<(), String> {
        let url = chat_completions_url(&endpoint.base_url);
        let mut payload = json!({
            "model": endpoint.model,
            "messages": [
                { "role": "system", "content": static_system_prompt },
                { "role": "user", "content": "ok" }
            ],
            "max_tokens": 1,
            "temperature": 0.0,
            "stream": false,
            "chat_template_kwargs": { "enable_thinking": false },
        });
        if endpoint.supports_native_tools && !tier0_tools.is_empty() {
            payload["tools"] = Value::Array(tier0_tools.to_vec());
            payload["tool_choice"] = Value::String("auto".to_string());
        }
        let body = serde_json::to_string(&payload).map_err(|e| e.to_string())?;
        let (status, _) = self.simple_json_request(
            &url,
            "POST",
            &body,
            endpoint.api_key.as_deref(),
            Duration::from_secs(10),
        )?;
        if (200..300).contains(&status) {
            Ok(())
        } else {
            Err(format!("keep-warm HTTP {status}"))
        }
    }
}

impl LlmProvider for OpenAiCompatibleProvider {
    fn stream_chat(
        &self,
        req: &ChatRequest,
        cancel: &TurnCancelToken,
        on_text_delta: &mut dyn FnMut(&str),
    ) -> Result<ChatResponse, String> {
        let max_attempts = req.retry_max_attempts.max(1);
        let mut last_err = String::new();
        for attempt in 0..max_attempts {
            if cancel.is_cancelled() {
                return Ok(ChatResponse {
                    cancelled: true,
                    ..Default::default()
                });
            }
            match stream_once(req, cancel, on_text_delta) {
                Ok(resp) => return Ok(resp),
                Err((retryable, msg)) => {
                    last_err = msg;
                    if !retryable || attempt + 1 >= max_attempts || cancel.is_cancelled() {
                        break;
                    }
                    let delay_ms = req.retry_base_delay_ms.max(50) * (1u64 << attempt.min(3));
                    let slept_until = Instant::now() + Duration::from_millis(delay_ms);
                    while Instant::now() < slept_until {
                        if cancel.is_cancelled() {
                            return Ok(ChatResponse {
                                cancelled: true,
                                ..Default::default()
                            });
                        }
                        thread::sleep(Duration::from_millis(25));
                    }
                }
            }
        }
        Err(last_err)
    }
}

/// Serialize a `ChatMessage` for OpenAI-compatible `/v1/chat/completions`.
/// When `msg.images` is non-empty, emits a multimodal `content` array:
/// `[{"type": "text", "text": msg.content}, {"type": "image_url", "image_url": {"url": img}}, ...]`.
/// When `msg.images` is empty, serializes `content` identically as a plain string to preserve
/// 100% byte-identical KV prefix caching on text-only turns.
pub fn serialize_openai_message(msg: &ChatMessage) -> Value {
    msg.to_openai_value()
}

fn stream_once(
    req: &ChatRequest,
    cancel: &TurnCancelToken,
    on_text_delta: &mut dyn FnMut(&str),
) -> Result<ChatResponse, (bool, String)> {
    let started = Instant::now();
    let url = chat_completions_url(&req.endpoint.base_url);
    let parsed = parse_http_or_https_url(&url)
        .ok_or_else(|| (false, format!("unsupported coordinator URL: {url}")))?;

    let skip_images = is_vision_unsupported(&req.endpoint);
    let msg_vals: Vec<Value> = req
        .messages
        .iter()
        .map(|m| {
            if skip_images && !m.images.is_empty() {
                let mut text_only = m.clone();
                text_only.images.clear();
                serialize_openai_message(&text_only)
            } else {
                serialize_openai_message(m)
            }
        })
        .collect();
    let mut payload = json!({
        "model": req.endpoint.model,
        "messages": msg_vals,
        "max_tokens": req.max_tokens,
        "temperature": req.temperature,
        "stream": true,
    });
    if req.endpoint.supports_native_tools && !req.tools.is_empty() {
        payload["tools"] = Value::Array(req.tools.clone());
        payload["tool_choice"] = Value::String("auto".to_string());
        payload["parallel_tool_calls"] = Value::Bool(true);
    }
    if req.endpoint.disable_thinking_on_loopback && is_loopback_host(&parsed.host) {
        payload["chat_template_kwargs"] = json!({ "enable_thinking": false });
    }
    let body = serde_json::to_string(&payload).map_err(|e| (false, e.to_string()))?;

    let mut stream = connect_transport(&parsed, Duration::from_secs(15))
        .map_err(|e| (true, e))?;

    let host_hdr = if (parsed.is_https && parsed.port == 443)
        || (!parsed.is_https && parsed.port == 80)
    {
        parsed.host.clone()
    } else {
        format!("{}:{}", parsed.host, parsed.port)
    };
    let mut http_req = format!(
        "POST {} HTTP/1.1\r\nHost: {host_hdr}\r\nContent-Type: application/json\r\nAccept: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n",
        parsed.path,
        body.len()
    );
    if let Some(ref tok) = req.endpoint.api_key {
        http_req.push_str(&format!("Authorization: Bearer {tok}\r\n"));
    }
    http_req.push_str("\r\n");

    stream
        .write_all(http_req.as_bytes())
        .map_err(|e| (true, format!("write headers: {e}")))?;
    stream
        .write_all(body.as_bytes())
        .map_err(|e| (true, format!("write body: {e}")))?;
    let _ = stream.flush();

    let mut reader = BufReader::new(stream);
    let status_line = read_line_cancellable(&mut reader, cancel, Duration::from_secs(30))?;
    if cancel.is_cancelled() {
        return Ok(ChatResponse {
            cancelled: true,
            total_ms: started.elapsed().as_millis() as u64,
            ..Default::default()
        });
    }
    let status_code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);

    let mut is_chunked = false;
    let mut is_json_non_stream = false;
    loop {
        let hdr = read_line_cancellable(&mut reader, cancel, Duration::from_secs(10))?;
        if hdr.is_empty() || hdr == "\r\n" || hdr == "\n" {
            break;
        }
        let low = hdr.to_ascii_lowercase();
        if low.starts_with("transfer-encoding:") && low.contains("chunked") {
            is_chunked = true;
        }
        if low.starts_with("content-type:") && low.contains("application/json") {
            is_json_non_stream = true;
        }
    }

    if !(200..300).contains(&status_code) {
        let err_body = read_remaining_bounded(&mut reader, 512, Duration::from_secs(2));
        let retryable = status_code == 429 || status_code >= 500 || status_code == 0;
        return Err((
            retryable,
            format!("HTTP {status_code}: {}", err_body.trim()),
        ));
    }

    // Handle providers that return a single non-streamed application/json object
    if is_json_non_stream {
        let raw_body = read_remaining_bounded(&mut reader, 256 * 1024, Duration::from_secs(20));
        let decoded = if is_chunked {
            decode_chunked_body(&raw_body)
        } else {
            raw_body
        };
        return parse_non_stream_completion(&decoded, started, on_text_delta)
            .map_err(|e| (false, e));
    }

    let mut acc = SseAccumulator::default();
    let mut sse_buf = String::new();
    let mut done = false;

    if is_chunked {
        while !done {
            if cancel.is_cancelled() {
                return Ok(acc.into_response(started, true));
            }
            let size_line = read_line_cancellable(&mut reader, cancel, Duration::from_secs(30))?;
            if size_line.is_empty() {
                break;
            }
            let hex = size_line.split(';').next().unwrap_or("").trim();
            let Ok(chunk_len) = usize::from_str_radix(hex, 16) else {
                break;
            };
            if chunk_len == 0 {
                break;
            }
            let chunk = read_exact_cancellable(&mut reader, chunk_len, cancel, Duration::from_secs(30))?;
            let _ = read_exact_cancellable(&mut reader, 2, cancel, Duration::from_secs(5));
            let text = String::from_utf8_lossy(&chunk);
            acc.feed_sse_chunk(&mut sse_buf, &text, started, &mut done, on_text_delta);
        }
    } else {
        while !done {
            if cancel.is_cancelled() {
                return Ok(acc.into_response(started, true));
            }
            let line = read_line_cancellable(&mut reader, cancel, Duration::from_secs(30))?;
            if line.is_empty() {
                break;
            }
            acc.feed_sse_chunk(&mut sse_buf, &line, started, &mut done, on_text_delta);
        }
    }

    Ok(acc.into_response(started, cancel.is_cancelled()))
}

#[derive(Default)]
struct PartialToolCall {
    id: String,
    name: String,
    arguments: String,
}

#[derive(Default)]
struct SseAccumulator {
    content: String,
    tool_calls: BTreeMap<usize, PartialToolCall>,
    finish_reason: Option<String>,
    ttft_ms: Option<u64>,
}

impl SseAccumulator {
    fn feed_sse_chunk(
        &mut self,
        sse_buf: &mut String,
        chunk: &str,
        started: Instant,
        done: &mut bool,
        on_text_delta: &mut dyn FnMut(&str),
    ) {
        sse_buf.push_str(chunk);
        while let Some(nl) = sse_buf.find('\n') {
            let line = sse_buf[..nl].trim_end_matches('\r').trim().to_string();
            sse_buf.drain(..=nl);
            if line.is_empty() || line.starts_with(':') {
                continue;
            }
            if let Some(data) = line.strip_prefix("data:") {
                let data = data.trim();
                if data == "[DONE]" {
                    *done = true;
                    return;
                }
                if let Ok(val) = serde_json::from_str::<Value>(data) {
                    self.ingest_chunk_json(&val, started, on_text_delta);
                }
            }
        }
    }

    fn ingest_chunk_json(
        &mut self,
        val: &Value,
        started: Instant,
        on_text_delta: &mut dyn FnMut(&str),
    ) {
        let Some(choice) = val.get("choices").and_then(|c| c.get(0)) else {
            return;
        };
        if let Some(fr) = choice.get("finish_reason").and_then(|v| v.as_str()) {
            if !fr.is_empty() {
                self.finish_reason = Some(fr.to_string());
            }
        }
        let Some(delta) = choice.get("delta") else {
            return;
        };
        if let Some(txt) = delta.get("content").and_then(|v| v.as_str()) {
            if !txt.is_empty() {
                if self.ttft_ms.is_none() {
                    self.ttft_ms = Some(started.elapsed().as_millis() as u64);
                }
                self.content.push_str(txt);
                on_text_delta(txt);
            }
        }
        if let Some(calls) = delta.get("tool_calls").and_then(|v| v.as_array()) {
            for (pos, tc) in calls.iter().enumerate() {
                if self.ttft_ms.is_none() {
                    self.ttft_ms = Some(started.elapsed().as_millis() as u64);
                }
                let idx = tc
                    .get("index")
                    .and_then(|v| v.as_u64())
                    .map(|u| u as usize)
                    .unwrap_or(pos);
                let entry = self.tool_calls.entry(idx).or_default();
                if let Some(id) = tc.get("id").and_then(|v| v.as_str()) {
                    if !id.is_empty() {
                        entry.id = id.to_string();
                    }
                }
                if let Some(func) = tc.get("function") {
                    if let Some(name) = func.get("name").and_then(|v| v.as_str()) {
                        entry.name.push_str(name);
                    }
                    if let Some(args) = func.get("arguments").and_then(|v| v.as_str()) {
                        entry.arguments.push_str(args);
                    }
                }
            }
        }
    }

    fn into_response(self, started: Instant, cancelled: bool) -> ChatResponse {
        let tool_calls: Vec<ChatToolCall> = self
            .tool_calls
            .into_iter()
            .filter(|(_, tc)| !tc.name.trim().is_empty())
            .map(|(idx, tc)| ChatToolCall {
                id: if tc.id.trim().is_empty() {
                    format!("call_{idx}")
                } else {
                    tc.id
                },
                name: tc.name.trim().to_string(),
                arguments: if tc.arguments.trim().is_empty() {
                    "{}".to_string()
                } else {
                    tc.arguments
                },
            })
            .collect();
        ChatResponse {
            content: self.content,
            tool_calls,
            finish_reason: self.finish_reason,
            ttft_ms: self.ttft_ms,
            total_ms: started.elapsed().as_millis() as u64,
            cancelled,
        }
    }
}

fn parse_non_stream_completion(
    body: &str,
    started: Instant,
    on_text_delta: &mut dyn FnMut(&str),
) -> Result<ChatResponse, String> {
    let val: Value = serde_json::from_str(body).map_err(|e| format!("parse JSON completion: {e}"))?;
    let Some(choice) = val.get("choices").and_then(|c| c.get(0)) else {
        return Err("missing choices[0] in completion response".to_string());
    };
    let finish_reason = choice
        .get("finish_reason")
        .and_then(|v| v.as_str())
        .map(String::from);
    let msg = choice.get("message").unwrap_or(&Value::Null);
    let content = msg
        .get("content")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    if !content.is_empty() {
        on_text_delta(&content);
    }
    let tool_calls: Vec<ChatToolCall> = msg
        .get("tool_calls")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .enumerate()
                .filter_map(|(idx, tc)| {
                    let func = tc.get("function")?;
                    let name = func.get("name")?.as_str()?.trim().to_string();
                    if name.is_empty() {
                        return None;
                    }
                    let id = tc
                        .get("id")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map(String::from)
                        .unwrap_or_else(|| format!("call_{idx}"));
                    let arguments = match func.get("arguments") {
                        Some(Value::String(s)) => s.clone(),
                        Some(other) => other.to_string(),
                        None => "{}".to_string(),
                    };
                    Some(ChatToolCall {
                        id,
                        name,
                        arguments,
                    })
                })
                .collect()
        })
        .unwrap_or_default();

    let total_ms = started.elapsed().as_millis() as u64;
    Ok(ChatResponse {
        content,
        tool_calls,
        finish_reason,
        ttft_ms: Some(total_ms),
        total_ms,
        cancelled: false,
    })
}

fn read_line_cancellable<R: BufRead>(
    reader: &mut R,
    cancel: &TurnCancelToken,
    max_wait: Duration,
) -> Result<String, (bool, String)> {
    let deadline = Instant::now() + max_wait;
    let mut line = String::new();
    loop {
        if cancel.is_cancelled() {
            return Ok(String::new());
        }
        match reader.read_line(&mut line) {
            Ok(0) => return Ok(line),
            Ok(_) => {
                if line.ends_with('\n') {
                    return Ok(line);
                }
            }
            Err(ref e)
                if e.kind() == io::ErrorKind::WouldBlock
                    || e.kind() == io::ErrorKind::TimedOut =>
            {
                if Instant::now() >= deadline {
                    return Err((true, "LLM stream read timed out".to_string()));
                }
                continue;
            }
            Err(e) => return Err((true, format!("stream read error: {e}"))),
        }
    }
}

fn read_exact_cancellable<R: Read>(
    reader: &mut R,
    len: usize,
    cancel: &TurnCancelToken,
    max_wait: Duration,
) -> Result<Vec<u8>, (bool, String)> {
    let deadline = Instant::now() + max_wait;
    let mut buf = vec![0u8; len];
    let mut filled = 0;
    while filled < len {
        if cancel.is_cancelled() {
            buf.truncate(filled);
            return Ok(buf);
        }
        match reader.read(&mut buf[filled..]) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(ref e)
                if e.kind() == io::ErrorKind::WouldBlock
                    || e.kind() == io::ErrorKind::TimedOut =>
            {
                if Instant::now() >= deadline {
                    return Err((true, "LLM chunk read timed out".to_string()));
                }
                continue;
            }
            Err(e) => return Err((true, format!("chunk read error: {e}"))),
        }
    }
    buf.truncate(filled);
    Ok(buf)
}

fn read_remaining_bounded<R: Read>(reader: &mut R, max_bytes: usize, max_wait: Duration) -> String {
    let deadline = Instant::now() + max_wait;
    let mut out = Vec::new();
    let mut buf = [0u8; 2048];
    while out.len() < max_bytes && Instant::now() < deadline {
        let want = (max_bytes - out.len()).min(buf.len());
        match reader.read(&mut buf[..want]) {
            Ok(0) => break,
            Ok(n) => out.extend_from_slice(&buf[..n]),
            Err(ref e)
                if e.kind() == io::ErrorKind::WouldBlock
                    || e.kind() == io::ErrorKind::TimedOut =>
            {
                continue;
            }
            Err(_) => break,
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

fn decode_chunked_body(raw: &str) -> String {
    let mut out = String::new();
    let mut rest = raw;
    loop {
        let Some((len_line, after_len)) = rest.split_once("\r\n") else {
            break;
        };
        let len_hex = len_line.split(';').next().unwrap_or("").trim();
        let Ok(len) = usize::from_str_radix(len_hex, 16) else {
            break;
        };
        if len == 0 || after_len.len() < len {
            break;
        }
        out.push_str(&after_len[..len]);
        rest = after_len[len..]
            .strip_prefix("\r\n")
            .unwrap_or(&after_len[len..]);
    }
    out
}

/// Strip hidden `<think>...</think>` blocks from streamed or final assistant text.
pub fn strip_hidden_thinking(raw: &str) -> String {
    let mut out = raw.to_string();
    for (open, close) in [("<think>", "</think>"), ("<reasoning>", "</reasoning>")] {
        while let Some(s) = out.find(open) {
            if let Some(rel_e) = out[s + open.len()..].find(close) {
                let end = s + open.len() + rel_e + close.len();
                out.replace_range(s..end, "");
            } else {
                out.truncate(s);
                break;
            }
        }
    }
    out
}
