//! Minimal optional vision/HTTP endpoint configuration & pure-`std`+`rustls` JSON client.
//!
//! Replaces the removed embedded harness for the three legitimate non-harness consumers:
//! - `check_verifier.rs` (optional post-action predicate verifier)
//! - `decision_exec.rs` (loopback HTTP callback execution)
//! - `computer_rpc.rs` (optional vision endpoint for `check(question)`)
//!
//! **Honest probing invariant:** `resolve_active_endpoint()` performs a real bounded
//! `<= 80 ms` TCP connect probe before returning `Some(...)`. It NEVER defaults to any local
//! model port, NEVER hardcodes a model name, and NEVER claims an unreachable port is ready.

use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
use rustls_pki_types::ServerName;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

pub const DEFAULT_TCP_PROBE_TIMEOUT_MS: u64 = 80;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct VisionEndpointSettings {
    #[serde(default)]
    pub base_url: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default)]
    pub api_key_env: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResolvedEndpoint {
    pub base_url: String,
    pub model: String,
    pub provider: String,
    pub source: String,
}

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

/// Real bounded TCP connect probe (`timeout` clamped to `<= 80 ms`).
/// Returns `true` ONLY if a socket actually accepts a TCP handshake.
pub fn tcp_probe_reachable(raw_url: &str, timeout: Duration) -> bool {
    let Some(parsed) = parse_http_or_https_url(raw_url) else {
        return false;
    };
    let bounded = timeout.min(Duration::from_millis(DEFAULT_TCP_PROBE_TIMEOUT_MS));
    let Ok(addrs) = (parsed.host.as_str(), parsed.port).to_socket_addrs() else {
        return false;
    };
    for addr in addrs {
        if TcpStream::connect_timeout(&addr, bounded).is_ok() {
            return true;
        }
    }
    false
}

/// Load optional explicit vision endpoint settings from `<data_dir>/vision-endpoint.json`
/// (with `XDIVE_VISION_BASE_URL` / `XDIVE_VISION_MODEL` / `XDIVE_VISION_API_KEY_ENV` overrides).
pub fn load_vision_settings(data_dir: Option<&Path>) -> VisionEndpointSettings {
    let mut settings = data_dir
        .map(|d| d.join("vision-endpoint.json"))
        .and_then(|p| fs::read_to_string(p).ok())
        .and_then(|raw| serde_json::from_str::<VisionEndpointSettings>(&raw).ok())
        .unwrap_or_default();

    if let Ok(v) = std::env::var("XDIVE_VISION_BASE_URL") {
        let t = v.trim();
        if !t.is_empty() {
            settings.base_url = Some(t.to_string());
        }
    }
    if let Ok(v) = std::env::var("XDIVE_VISION_MODEL") {
        let t = v.trim();
        if !t.is_empty() {
            settings.model = Some(t.to_string());
        }
    }
    if let Ok(v) = std::env::var("XDIVE_VISION_API_KEY_ENV") {
        let t = v.trim();
        if !t.is_empty() {
            settings.api_key_env = Some(t.to_string());
        }
    }
    settings
}

/// Resolve an explicitly configured optional vision/check endpoint ONLY if reachable via a
/// real `<= 80 ms` TCP probe. Never guesses a local port, never returns `Some` for a dead port.
pub fn resolve_active_endpoint(data_dir: Option<&Path>) -> Option<ResolvedEndpoint> {
    let settings = load_vision_settings(data_dir);
    let base_url = settings
        .base_url
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())?
        .trim_end_matches('/')
        .to_string();
    if !tcp_probe_reachable(&base_url, Duration::from_millis(DEFAULT_TCP_PROBE_TIMEOUT_MS)) {
        return None;
    }
    let model = settings
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("default")
        .to_string();
    let provider = settings
        .provider
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("openai_compatible")
        .to_string();
    Some(ResolvedEndpoint {
        base_url,
        model,
        provider,
        source: "vision_endpoint_config".to_string(),
    })
}

/// Read the optional API key from the configured env var name.
pub fn current_api_key(data_dir: Option<&Path>) -> Option<String> {
    let settings = load_vision_settings(data_dir);
    settings
        .api_key_env
        .as_deref()
        .and_then(|k| std::env::var(k).ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

// ---------------------------------------------------------------------------
// Decide-Once Cache of Text-Only (Non-Vision) Endpoints
// ---------------------------------------------------------------------------

pub fn vision_endpoint_key(endpoint: &EndpointSpec) -> String {
    let base = endpoint.base_url.trim().trim_end_matches('/').to_ascii_lowercase();
    let model = endpoint.model.trim().to_ascii_lowercase();
    format!("{base}|{model}")
}

fn unsupported_vision_cache() -> &'static Mutex<HashSet<String>> {
    static CACHE: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashSet::new()))
}

pub fn is_vision_unsupported(endpoint: &EndpointSpec) -> bool {
    let key = vision_endpoint_key(endpoint);
    unsupported_vision_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .contains(&key)
}

pub fn mark_vision_unsupported(endpoint: &EndpointSpec) {
    let key = vision_endpoint_key(endpoint);
    unsupported_vision_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(key);
}

pub fn is_vision_unsupported_error(err: &str) -> bool {
    let low = err.to_ascii_lowercase();
    low.contains("image input is not supported")
        || low.contains("without vision")
        || low.contains("does not support image")
        || low.contains("vision is not")
        || low.contains("multimodal is not")
}

// ---------------------------------------------------------------------------
// Minimal Pure-`std` + `rustls 0.23` HTTP/HTTPS JSON Request Helper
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

pub fn simple_json_request(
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn tcp_probe_returns_false_for_dead_port_and_true_for_live_listener() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind ephemeral port");
        let port = listener.local_addr().unwrap().port();
        let url = format!("http://127.0.0.1:{port}/v1");
        assert!(tcp_probe_reachable(&url, Duration::from_millis(80)));

        drop(listener);
        let start = Instant::now();
        assert!(!tcp_probe_reachable(&url, Duration::from_millis(80)));
        assert!(start.elapsed() < Duration::from_millis(250));
    }

    #[test]
    fn resolve_active_endpoint_returns_none_without_config_or_on_dead_port() {
        let tmp = std::env::temp_dir().join(format!(
            "xdive-endpoint-cfg-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        assert!(resolve_active_endpoint(Some(&tmp)).is_none());

        let dead_port = {
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            l.local_addr().unwrap().port()
        };
        fs::write(
            tmp.join("vision-endpoint.json"),
            format!(r#"{{"base_url":"http://127.0.0.1:{dead_port}/v1","model":"test"}}"#),
        )
        .unwrap();
        assert!(resolve_active_endpoint(Some(&tmp)).is_none());
        let _ = fs::remove_dir_all(&tmp);
    }
}
