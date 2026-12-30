//! Pure-`std` + `rustls 0.23` RFC 6455 WebSocket Client & Pattern 60 Dedicated Writer Actor.
//!
//! - Zero `tokio` runtime.
//! - Reuses `rustls 0.23` (`ring` + `rustls-native-certs` + `rustls-pki-types`) already in `Cargo.toml`.
//! - Pattern 60: The outbound socket write half is **moved** into a single dedicated writer thread
//!   (`xdive-rt-tx`) and never wrapped in `Mutex` or `select!`. Callers enqueue onto bounded
//!   priority lanes:
//!     1. `control` (`sync_channel(256)` — reliable: tool results, cancel, close, pong, swap stream)
//!     2. `audio`   (`AudioRing(64)` — drop-oldest on overflow + O(1) barge-in flush)
//!     3. `video`   (`LatestFrameMailbox` — single-slot newest-wins)
//!     4. `keepalive` (`Condvar::wait_timeout` — zero busy-spin, fires silence keepalive at exact interval)

use super::transport::{
    AudioChunk, AudioRing, LatestFrameMailbox, RealtimeSessionMetrics, TransportError, TxWakeup,
    VideoFrame,
};
use crate::voice::clause_fsm::TurnCancelToken;
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

// ---------------------------------------------------------------------------
// Minimal Pure-Rust Base64 & SHA-1 (RFC 6455 Sec-WebSocket-Accept)
// ---------------------------------------------------------------------------

pub fn base64_encode(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let four = |three: [u8; 3]| {
        let n = u32::from_be_bytes([0, three[0], three[1], three[2]]);
        [18, 12, 6, 0].map(|by| TABLE[(n >> by & 0x3F) as usize])
    };
    let mut out = Vec::with_capacity(bytes.len().div_ceil(3) * 4);
    let threes = bytes.chunks_exact(3);
    let rest = threes.remainder();
    for three in threes {
        out.extend_from_slice(&four([three[0], three[1], three[2]]));
    }
    if let Some(&first) = rest.first() {
        let last = four([first, rest.get(1).copied().unwrap_or(0), 0]);
        out.extend_from_slice(&[last[0], last[1], if rest.len() > 1 { last[2] } else { b'=' }, b'=']);
    }
    String::from_utf8(out).unwrap_or_default() // always only signs of TABLE
}

pub fn base64_decode(input: &str) -> Result<Vec<u8>, String> {
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let bytes: Vec<u8> = input.bytes().filter(|b| !b.is_ascii_whitespace()).collect();
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    if bytes.len() % 4 != 0 {
        return Err("invalid base64 length".to_string());
    }
    let mut out = Vec::with_capacity((bytes.len() / 4) * 3);
    for chunk in bytes.chunks_exact(4) {
        let a = val(chunk[0]).ok_or("invalid base64 byte")?;
        let b = val(chunk[1]).ok_or("invalid base64 byte")?;
        out.push((a << 2) | (b >> 4));
        if chunk[2] != b'=' {
            let c = val(chunk[2]).ok_or("invalid base64 byte")?;
            out.push(((b & 0x0F) << 4) | (c >> 2));
            if chunk[3] != b'=' {
                let d = val(chunk[3]).ok_or("invalid base64 byte")?;
                out.push(((c & 0x03) << 6) | d);
            }
        }
    }
    Ok(out)
}

fn csprng_bytes(out: &mut [u8]) {
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        if f.read_exact(out).is_ok() {
            return;
        }
    }
    static COUNTER: AtomicU64 = AtomicU64::new(0x9E37_79B9_7F4A_7C15);
    let mut s = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0)
        ^ COUNTER.fetch_add(0xBF58_476D_1CE4_E5B9, Ordering::Relaxed);
    for b in out.iter_mut() {
        s ^= s >> 12;
        s ^= s << 25;
        s ^= s >> 27;
        let r = s.wrapping_mul(0x2545_F491_4F6C_DD1D);
        *b = (r >> 24) as u8;
    }
}

// ---------------------------------------------------------------------------
// WS URL Parser & Shared `rustls 0.23` ClientConfig
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WsUrl {
    pub is_tls: bool,
    pub host: String,
    pub port: u16,
    pub path_and_query: String,
}

impl WsUrl {
    pub fn parse(raw: &str) -> Result<Self, TransportError> {
        let trimmed = raw.trim();
        let (is_tls, rest) = if let Some(r) = trimmed.strip_prefix("wss://") {
            (true, r)
        } else if let Some(r) = trimmed.strip_prefix("ws://") {
            (false, r)
        } else if let Some(r) = trimmed.strip_prefix("https://") {
            (true, r)
        } else if let Some(r) = trimmed.strip_prefix("http://") {
            (false, r)
        } else {
            return Err(TransportError::permanent(
                "E_INVALID_CONFIG",
                format!("unsupported WebSocket URL scheme: '{trimmed}'"),
                "Use ws:// or wss:// URL",
            ));
        };
        let default_port = if is_tls { 443 } else { 80 };
        let (host_port, path_and_query) = match rest.find('/') {
            Some(idx) => (&rest[..idx], rest[idx..].to_string()),
            None => (rest, "/".to_string()),
        };
        let (host, port) = if let Some(stripped) = host_port.strip_prefix('[') {
            let end = stripped.find(']').ok_or_else(|| {
                TransportError::permanent("E_INVALID_CONFIG", "unclosed IPv6 literal", "Fix URL")
            })?;
            let h = &stripped[..end];
            let after = &stripped[end + 1..];
            let p = if after.is_empty() {
                default_port
            } else {
                after.strip_prefix(':').and_then(|s| s.parse::<u16>().ok()).ok_or_else(|| {
                    TransportError::permanent("E_INVALID_CONFIG", "invalid IPv6 authority", "Fix URL")
                })?
            };
            (h.to_string(), p)
        } else if let Some((h, p_str)) = host_port.rsplit_once(':') {
            let p = p_str.parse::<u16>().map_err(|_| {
                TransportError::permanent("E_INVALID_CONFIG", format!("invalid port '{p_str}'"), "Fix URL")
            })?;
            (h.to_string(), p)
        } else {
            (host_port.to_string(), default_port)
        };
        if host.is_empty() || host.contains(['@', '?', '#']) || host.chars().any(|c| c.is_whitespace() || c.is_control()) {
            return Err(TransportError::permanent("E_INVALID_CONFIG", "invalid WS host", "Fix URL"));
        }
        Ok(Self {
            is_tls,
            host,
            port,
            path_and_query,
        })
    }

    pub fn host_header(&self) -> String {
        let host = if self.host.contains(':') {
            format!("[{}]", self.host)
        } else {
            self.host.clone()
        };
        if (self.is_tls && self.port == 443) || (!self.is_tls && self.port == 80) {
            host
        } else {
            format!("{host}:{}", self.port)
        }
    }

    pub(super) fn private_loopback(&self) -> bool {
        self.host.eq_ignore_ascii_case("localhost") || matches!(self.host.as_str(), "127.0.0.1" | "::1")
    }
}

fn shared_tls_config() -> Result<Arc<ClientConfig>, TransportError> {
    static CFG: OnceLock<Result<Arc<ClientConfig>, String>> = OnceLock::new();
    let res = CFG.get_or_init(|| {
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
    });
    res.clone()
        .map_err(|msg| TransportError::permanent("E_TLS_CONFIG", msg, "Install OS CA certificates"))
}

// ---------------------------------------------------------------------------
// RFC 6455 Client Framing (Masked Client -> Server, Unmasked Server -> Client)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub enum WsMessage {
    Text(String),
    Binary(Vec<u8>),
    Ping(Vec<u8>),
    Pong(Vec<u8>),
    Close(u16, String),
}

/// Encode and write a masked RFC 6455 client frame in a single contiguous `write_all`
/// so partial headers/payloads never interleave.
pub fn write_client_ws_frame<W: Write>(
    stream: &mut W,
    opcode: u8,
    payload: &[u8],
) -> io::Result<()> {
    write_client_frame_bytes(stream, &encode_client_ws_frame(opcode, payload))
}

fn encode_client_ws_frame(opcode: u8, payload: &[u8]) -> Vec<u8> {
    let mut mask = [0u8; 4];
    csprng_bytes(&mut mask);
    let len = payload.len();
    let mut buf = Vec::with_capacity(14 + len);
    buf.push(0x80 | (opcode & 0x0F));
    if len < 126 {
        buf.push(0x80 | (len as u8));
    } else if len <= u16::MAX as usize {
        buf.push(0x80 | 126);
        buf.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        buf.push(0x80 | 127);
        buf.extend_from_slice(&(len as u64).to_be_bytes());
    }
    buf.extend_from_slice(&mask);
    for (i, &b) in payload.iter().enumerate() {
        buf.push(b ^ mask[i & 3]);
    }
    buf
}

fn write_client_frame_bytes(stream: &mut impl Write, frame: &[u8]) -> io::Result<()> {
    stream.write_all(frame)?;
    stream.flush()
}

pub fn write_client_ws_close<W: Write>(
    stream: &mut W,
    code: u16,
    reason: &str,
) -> io::Result<()> {
    // RFC 6455 §5.5: control frame payload must be <= 125 bytes (2-byte status code + <= 123-byte UTF-8 reason).
    let mut end = reason.len().min(123);
    while !reason.is_char_boundary(end) {
        end -= 1;
    }
    let clipped = &reason[..end];
    let mut payload = Vec::with_capacity(2 + clipped.len());
    payload.extend_from_slice(&code.to_be_bytes());
    payload.extend_from_slice(clipped.as_bytes());
    write_client_ws_frame(stream, 0x8, &payload)
}

pub fn read_server_ws_frame<R: Read>(
    stream: &mut R,
    max_frame_bytes: usize,
    frag_opcode: &mut Option<u8>,
    frag_buf: &mut Vec<u8>,
) -> io::Result<Option<WsMessage>> {
    // A timeout before a frame can be retried. After any byte has been read,
    // the stream cannot be resumed from a fresh header on a partial read.
    fn read_rest(stream: &mut impl Read, bytes: &mut [u8]) -> io::Result<()> {
        stream.read_exact(bytes).map_err(|err| match err.kind() {
            io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::UnexpectedEof =>
                io::Error::new(io::ErrorKind::InvalidData, "incomplete WebSocket frame"),
            _ => err,
        })
    }

    fn decode_text(data: Vec<u8>) -> io::Result<WsMessage> {
        String::from_utf8(data).map(WsMessage::Text)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "invalid WebSocket text encoding"))
    }

    loop {
        let mut hdr = [0u8; 2];
        match stream.read_exact(&mut hdr[..1]) {
            Ok(()) => {}
            Err(ref e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
            Err(e) => return Err(e),
        }
        read_rest(stream, &mut hdr[1..])?;
        let fin = (hdr[0] & 0x80) != 0;
        let opcode = hdr[0] & 0x0F;
        let masked = (hdr[1] & 0x80) != 0;
        let mut payload_len = (hdr[1] & 0x7F) as usize;
        if payload_len == 126 {
            let mut ext = [0u8; 2];
            read_rest(stream, &mut ext)?;
            payload_len = u16::from_be_bytes(ext) as usize;
        } else if payload_len == 127 {
            let mut ext = [0u8; 8];
            read_rest(stream, &mut ext)?;
            let len64 = u64::from_be_bytes(ext);
            if len64 > max_frame_bytes as u64 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "websocket frame exceeds max_frame_bytes",
                ));
            }
            payload_len = len64 as usize;
        }
        if payload_len > max_frame_bytes {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "websocket frame exceeds max_frame_bytes",
            ));
        }
        let mask_key = if masked {
            let mut m = [0u8; 4];
            read_rest(stream, &mut m)?;
            Some(m)
        } else {
            None
        };
        let mut payload = vec![0u8; payload_len];
        if payload_len > 0 {
            read_rest(stream, &mut payload)?;
        }
        if let Some(m) = mask_key {
            for (i, b) in payload.iter_mut().enumerate() {
                *b ^= m[i & 3];
            }
        }

        // Control frames may be interleaved inside fragmented messages per RFC 6455.
        match opcode {
            0x8 => {
                let (code, reason) = if payload.len() >= 2 {
                    let c = u16::from_be_bytes([payload[0], payload[1]]);
                    let r = String::from_utf8_lossy(&payload[2..]).into_owned();
                    (c, r)
                } else {
                    (1000, String::new())
                };
                return Ok(Some(WsMessage::Close(code, reason)));
            }
            0x9 => return Ok(Some(WsMessage::Ping(payload))),
            0xA => return Ok(Some(WsMessage::Pong(payload))),
            0x0 => {
                if frag_buf.len().saturating_add(payload.len()) > max_frame_bytes {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "fragmented websocket message exceeds max_frame_bytes",
                    ));
                }
                frag_buf.extend_from_slice(&payload);
                if fin {
                    let op = frag_opcode.take().unwrap_or(0x2);
                    let data = std::mem::take(frag_buf);
                    return Ok(Some(if op == 0x1 {
                        decode_text(data)?
                    } else {
                        WsMessage::Binary(data)
                    }));
                }
            }
            0x1 | 0x2 => {
                if fin {
                    return Ok(Some(if opcode == 0x1 {
                        decode_text(payload)?
                    } else {
                        WsMessage::Binary(payload)
                    }));
                } else {
                    *frag_opcode = Some(opcode);
                    frag_buf.clear();
                    frag_buf.extend_from_slice(&payload);
                }
            }
            _ => continue,
        }
    }
}

// ---------------------------------------------------------------------------
// Stream Wrapper & HTTP/1.1 Upgrade Client Handshake
// ---------------------------------------------------------------------------

pub enum ClientWsStream {
    Plain {
        reader: TcpStream,
        writer: TcpStream,
    },
    Tls(Box<StreamOwned<ClientConnection, TcpStream>>),
}

fn classify_http_status(status: u16, status_line: &str) -> TransportError {
    match status {
        401 => TransportError::permanent(
            "E_AUTH_401",
            format!("WebSocket upgrade rejected (HTTP 401): {status_line}"),
            "Refresh or fix API credential in vault/env",
        ),
        403 => TransportError::permanent(
            "E_AUTH_403",
            format!("WebSocket upgrade forbidden (HTTP 403): {status_line}"),
            "Verify credential scope and account access",
        ),
        404 => TransportError::permanent(
            "E_NOT_FOUND_404",
            format!("WebSocket endpoint not found (HTTP 404): {status_line}"),
            "Verify endpoint url_template and model name",
        ),
        429 => TransportError::transient(
            "E_RATE_429",
            format!("WebSocket rate limited (HTTP 429): {status_line}"),
            "Back off and retry or fail over to cascaded_duplex",
        ),
        500..=599 => TransportError::transient(
            format!("E_HTTP_{status}"),
            format!("WebSocket upstream error (HTTP {status}): {status_line}"),
            "Retry or fail over via circuit breaker",
        ),
        _ => TransportError::transient(
            "E_WS_HANDSHAKE",
            format!("WebSocket upgrade failed (HTTP {status}): {status_line}"),
            "Check endpoint compatibility",
        ),
    }
}

fn perform_upgrade<S: Read + Write>(
    stream: &mut S,
    url: &WsUrl,
    headers: &[(String, String)],
) -> Result<(), TransportError> {
    let mut key_raw = [0u8; 16];
    csprng_bytes(&mut key_raw);
    let sec_key = base64_encode(&key_raw);
    let expected_accept = crate::ws::ws_accept_key(&sec_key);

    let mut req = format!(
        "GET {} HTTP/1.1\r\n\
         Host: {}\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Key: {sec_key}\r\n\
         Sec-WebSocket-Version: 13\r\n",
        url.path_and_query,
        url.host_header()
    );
    for (k, v) in headers {
        if !k.trim().is_empty() && !v.trim().is_empty() {
            req.push_str(&format!("{}: {}\r\n", k.trim(), v.trim()));
        }
    }
    req.push_str("\r\n");

    stream.write_all(req.as_bytes()).map_err(|e| {
        TransportError::transient("E_WS_IO", format!("handshake write: {e}"), "Retry connection")
    })?;
    stream.flush().map_err(|e| {
        TransportError::transient("E_WS_IO", format!("handshake flush: {e}"), "Retry connection")
    })?;

    // Read HTTP response headers byte-by-byte until \r\n\r\n so we never over-read WS frame bytes.
    let mut resp_bytes = Vec::with_capacity(512);
    let mut b = [0u8; 1];
    loop {
        if resp_bytes.len() > 16 * 1024 {
            return Err(TransportError::transient(
                "E_WS_HANDSHAKE",
                "HTTP upgrade header exceeded 16 KiB",
                "Check proxy/endpoint response",
            ));
        }
        stream.read_exact(&mut b).map_err(|e| {
            TransportError::transient(
                "E_WS_HANDSHAKE",
                format!("handshake read: {e}"),
                "Check server availability",
            )
        })?;
        resp_bytes.push(b[0]);
        let n = resp_bytes.len();
        if n >= 4 && &resp_bytes[n - 4..] == b"\r\n\r\n" {
            break;
        }
    }

    let header_str = String::from_utf8_lossy(&resp_bytes);
    let mut lines = header_str.split("\r\n");
    let status_line = lines.next().unwrap_or("").trim();
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    if status != 101 {
        return Err(classify_http_status(status, status_line));
    }

    let mut accept_ok = false;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("sec-websocket-accept") {
                accept_ok = v.trim() == expected_accept;
            }
        }
    }
    if !accept_ok {
        return Err(TransportError::transient(
            "E_WS_HANDSHAKE",
            "Sec-WebSocket-Accept mismatch",
            "Check server RFC 6455 compliance",
        ));
    }
    Ok(())
}

/// Connect to a `ws://` or `wss://` endpoint and complete RFC 6455 HTTP 101 upgrade.
pub fn connect_ws(
    url_str: &str,
    headers: &[(String, String)],
    connect_timeout: Duration,
) -> Result<ClientWsStream, TransportError> {
    dial_ws(url_str, headers, connect_timeout, None, false)
}

/// DNS and connect_timeout are blocking std calls. Race the result against
/// cancellation, interrupting even a TLS or HTTP upgrade waiting on the wire.
/// A resolver that finishes late must recheck the token before opening TCP.
pub(crate) fn connect_ws_cancellable(
    url: &str,
    headers: &[(String, String)],
    timeout: Duration,
    cancel: &TurnCancelToken,
) -> Result<ClientWsStream, TransportError> {
    connect_ws_scoped(url, headers, timeout, cancel, false)
}

pub(super) fn connect_ws_scoped(
    url: &str,
    headers: &[(String, String)],
    timeout: Duration,
    cancel: &TurnCancelToken,
    loopback_only: bool,
) -> Result<ClientWsStream, TransportError> {
    if cancel.is_cancelled() {
        return Err(TransportError::cancelled());
    }
    let socket = Arc::new(OnceLock::<TcpStream>::new());
    let pending = Arc::clone(&socket);
    let token = cancel.clone();
    let url = url.to_owned();
    let headers = headers.to_vec();
    let (tx, rx) = mpsc::channel();
    thread::Builder::new().name("xdive-ws-dial".into()).spawn(move || {
        let _ = tx.send(dial_ws(&url, &headers, timeout, Some((&token, &pending)), loopback_only));
    }).map_err(|e| TransportError::transient("E_WS_CONNECT", e.to_string(), "Retry"))?;
    loop {
        let result = rx.recv_timeout(Duration::from_millis(10));
        if cancel.is_cancelled() {
            if let Some(tcp) = socket.get() {
                let _ = tcp.shutdown(std::net::Shutdown::Both);
            }
            return Err(TransportError::cancelled());
        }
        match result {
            Ok(result) => return result,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                return Err(TransportError::transient("E_WS_CONNECT", "Dial worker exited", "Retry"));
            }
        }
    }
}

fn dial_ws(
    url_str: &str,
    headers: &[(String, String)],
    connect_timeout: Duration,
    attempt: Option<(&TurnCancelToken, &OnceLock<TcpStream>)>,
    loopback_only: bool,
) -> Result<ClientWsStream, TransportError> {
    let url = WsUrl::parse(url_str)?;
    if loopback_only && !url.private_loopback() {
        return Err(TransportError::permanent(
            "E_OMNI_SCOPE", "omni endpoint is outside private loopback", "Select an authorized recipient",
        ));
    }
    let addrs: Vec<SocketAddr> = (url.host.as_str(), url.port)
        .to_socket_addrs()
        .map_err(|e| {
            TransportError::transient(
                "E_DNS",
                format!("resolve {}:{}: {e}", url.host, url.port),
                "Check network connectivity and hostname",
            )
        })?
        .collect();
    let mut addrs = addrs.into_iter().filter(|addr| !loopback_only || addr.ip().is_loopback());
    let addr = addrs.next().ok_or_else(|| {
        TransportError::transient(
            "E_DNS",
            format!("no address resolved for {}:{}", url.host, url.port),
            "Check DNS resolution",
        )
    })?;
    if attempt.is_some_and(|(cancel, _)| cancel.is_cancelled()) {
        return Err(TransportError::cancelled());
    }
    let mut tcp = TcpStream::connect_timeout(&addr, connect_timeout);
    if loopback_only {
        for addr in addrs {
            if tcp.is_ok() { break; }
            if attempt.is_some_and(|(cancel, _)| cancel.is_cancelled()) {
                return Err(TransportError::cancelled());
            }
            tcp = TcpStream::connect_timeout(&addr, connect_timeout);
        }
    }
    let tcp = tcp.map_err(|e| {
        TransportError::transient(
            "E_WS_CONNECT",
            format!("connect {}:{}: {e}", url.host, url.port),
            "Check server port/reachability",
        )
    })?;
    if let Some((cancel, socket)) = attempt {
        let _ = socket.set(tcp.try_clone().map_err(|e| {
            TransportError::transient("E_WS_IO", format!("clone tcp stream: {e}"), "Retry")
        })?);
        if cancel.is_cancelled() {
            return Err(TransportError::cancelled());
        }
    }
    let _ = tcp.set_nodelay(true);
    let _ = tcp.set_read_timeout(Some(Duration::from_secs(10)));
    let _ = tcp.set_write_timeout(Some(Duration::from_secs(10)));

    if url.is_tls {
        let cfg = shared_tls_config()?;
        let server_name = ServerName::try_from(url.host.clone()).map_err(|_| {
            TransportError::permanent(
                "E_INVALID_CONFIG",
                format!("invalid TLS server name: {}", url.host),
                "Check hostname in endpoint URL",
            )
        })?;
        let conn = ClientConnection::new(cfg, server_name).map_err(|e| {
            TransportError::transient("E_TLS_INIT", format!("TLS init: {e}"), "Retry connection")
        })?;
        let mut tls_stream = StreamOwned::new(conn, tcp);
        perform_upgrade(&mut tls_stream, &url, headers)?;
        let _ = tls_stream.sock.set_read_timeout(Some(Duration::from_millis(10)));
        Ok(ClientWsStream::Tls(Box::new(tls_stream)))
    } else {
        let mut reader = tcp;
        perform_upgrade(&mut reader, &url, headers)?;
        let writer = reader.try_clone().map_err(|e| {
            TransportError::transient("E_WS_IO", format!("clone tcp stream: {e}"), "Retry")
        })?;
        let _ = reader.set_read_timeout(Some(Duration::from_millis(100)));
        let _ = writer.set_write_timeout(Some(Duration::from_secs(5)));
        Ok(ClientWsStream::Plain { reader, writer })
    }
}

// ---------------------------------------------------------------------------
// Pattern 60 Dedicated Writer Actor (4 Priority Lanes, Zero Framing Corruption)
// ---------------------------------------------------------------------------

type ScopedWrite = Box<dyn FnOnce(&mut dyn FnMut() -> io::Result<()>) -> Option<io::Result<()>> + Send>;

fn write_scoped_text(
    stream: &mut impl Write,
    payload: &str,
    with_permission: ScopedWrite,
) -> Option<io::Result<()>> {
    let frame = encode_client_ws_frame(0x1, payload.as_bytes());
    with_permission(&mut || write_client_frame_bytes(stream, &frame))
}

pub enum ControlCmd {
    Text(String),
    ScopedText(String, ScopedWrite),
    ReplayAudio(AudioChunk),
    Binary(Vec<u8>),
    Pong(Vec<u8>),
    Ping(Vec<u8>),
    /// Atomic zero-downtime socket rotation on `goAway` / `interaction.requires_reconnection`.
    SwapPlainWriter(TcpStream),
    SwapTlsStream(Box<StreamOwned<ClientConnection, TcpStream>>),
    Close(u16, String),
}

pub struct Pattern60WriterConfig {
    pub control_cap: usize,
    pub audio_cap: usize,
    pub replay_max_ms: u64,
    pub silence_keepalive_ms: u64,
    pub keepalive_builder: Option<Arc<dyn Fn() -> Option<String> + Send + Sync>>,
    pub audio_encoder: Arc<dyn Fn(&AudioChunk) -> Option<String> + Send + Sync>,
    pub video_encoder: Arc<dyn Fn(&VideoFrame) -> Option<String> + Send + Sync>,
}

/// Handle to the Pattern 60 dedicated writer thread (`xdive-rt-tx`).
/// Callers NEVER touch the socket directly.
pub struct Pattern60Sender {
    control_tx: mpsc::SyncSender<ControlCmd>,
    pub audio_ring: Arc<AudioRing>,
    pub video_mailbox: Arc<LatestFrameMailbox>,
    wakeup: Arc<TxWakeup>,
    stop: Arc<AtomicBool>,
    pub metrics: Arc<RealtimeSessionMetrics>,
    handle: Option<JoinHandle<()>>,
}

impl Pattern60Sender {
    pub fn spawn_plain(
        writer: TcpStream,
        cfg: Pattern60WriterConfig,
        metrics: Arc<RealtimeSessionMetrics>,
    ) -> Self {
        let wakeup = Arc::new(TxWakeup::new());
        let (control_tx, control_rx) = mpsc::sync_channel::<ControlCmd>(cfg.control_cap.max(8));
        let audio_ring = Arc::new(AudioRing::new(
            cfg.audio_cap.max(1),
            cfg.replay_max_ms,
            Arc::clone(&wakeup),
        ));
        let video_mailbox = Arc::new(LatestFrameMailbox::new(Arc::clone(&wakeup)));
        let stop = Arc::new(AtomicBool::new(false));

        let audio_bg = Arc::clone(&audio_ring);
        let video_bg = Arc::clone(&video_mailbox);
        let wake_bg = Arc::clone(&wakeup);
        let stop_bg = Arc::clone(&stop);
        let metrics_bg = Arc::clone(&metrics);
        let audio_enc = cfg.audio_encoder;
        let video_enc = cfg.video_encoder;
        let keepalive_ms = cfg.silence_keepalive_ms;
        let keepalive_builder = cfg.keepalive_builder;

        let handle = thread::Builder::new()
            .name("xdive-rt-tx".to_string())
            .spawn(move || {
                let mut sock = writer;
                let mut last_keepalive = Instant::now();

                loop {
                    if stop_bg.load(Ordering::Acquire) {
                        break;
                    }
                    // Lane 1: Control (highest priority, reliable)
                    let mut did_work = false;
                    while let Ok(cmd) = control_rx.try_recv() {
                        did_work = true;
                        let res = match cmd {
                            ControlCmd::Text(s) => write_client_ws_frame(&mut sock, 0x1, s.as_bytes()),
                            ControlCmd::ScopedText(s, with_permission) => {
                                let Some(result) = write_scoped_text(&mut sock, &s, with_permission) else {
                                    continue;
                                };
                                result
                            }
                            ControlCmd::ReplayAudio(chunk) => {
                                let Some(text) = audio_enc(&chunk).filter(|_| chunk.input_is_current()) else { continue; };
                                write_client_ws_frame(&mut sock, 0x1, text.as_bytes())
                            },
                            ControlCmd::Binary(b) => write_client_ws_frame(&mut sock, 0x2, &b),
                            ControlCmd::Pong(p) => write_client_ws_frame(&mut sock, 0xA, &p),
                            ControlCmd::Ping(p) => write_client_ws_frame(&mut sock, 0x9, &p),
                            ControlCmd::SwapPlainWriter(new_sock) => {
                                sock = new_sock;
                                Ok(())
                            }
                            ControlCmd::SwapTlsStream(_) => Ok(()),
                            ControlCmd::Close(code, reason) => {
                                let _ = write_client_ws_close(&mut sock, code, &reason);
                                stop_bg.store(true, Ordering::Release);
                                return;
                            }
                        };
                        if res.is_err() {
                            let _ = sock.shutdown(std::net::Shutdown::Both);
                            stop_bg.store(true, Ordering::Release);
                            return;
                        }
                        metrics_bg.frames_sent.fetch_add(1, Ordering::Relaxed);
                        last_keepalive = Instant::now();
                    }

                    // Lane 2: Audio (bounded drop-oldest ring)
                    if let Some(chunk) = audio_bg.pop_front() {
                        if let Some(text) = audio_enc(&chunk).filter(|_| chunk.input_is_current()) {
                            if write_client_ws_frame(&mut sock, 0x1, text.as_bytes()).is_err() {
                                stop_bg.store(true, Ordering::Release);
                                return;
                            }
                            metrics_bg.frames_sent.fetch_add(1, Ordering::Relaxed);
                            metrics_bg.audio_chunks_sent.fetch_add(1, Ordering::Relaxed);
                            last_keepalive = Instant::now();
                        }
                        // Loop immediately so Control always preempts subsequent audio chunks!
                        continue;
                    }

                    // Lane 3: Video (single-slot newest-wins coalescing mailbox)
                    if let Some(frame) = video_bg.take() {
                        if let Some(text) = video_enc(&frame) {
                            if write_client_ws_frame(&mut sock, 0x1, text.as_bytes()).is_err() {
                                stop_bg.store(true, Ordering::Release);
                                return;
                            }
                            metrics_bg.frames_sent.fetch_add(1, Ordering::Relaxed);
                            metrics_bg.video_frames_sent.fetch_add(1, Ordering::Relaxed);
                        }
                        continue;
                    }

                    // Lane 4: Keepalive (Condvar::wait_timeout, zero busy-spin!)
                    if keepalive_ms > 0 {
                        if let Some(ref kb) = keepalive_builder {
                            let interval = Duration::from_millis(keepalive_ms);
                            if last_keepalive.elapsed() >= interval {
                                if let Some(text) = kb().filter(|s| !s.is_empty()) {
                                    if write_client_ws_frame(&mut sock, 0x1, text.as_bytes()).is_err() {
                                        stop_bg.store(true, Ordering::Release);
                                        return;
                                    }
                                    metrics_bg.frames_sent.fetch_add(1, Ordering::Relaxed);
                                    metrics_bg.keepalives_sent.fetch_add(1, Ordering::Relaxed);
                                    last_keepalive = Instant::now();
                                    continue;
                                }
                                last_keepalive = Instant::now();
                            }
                            if !did_work {
                                let seen = wake_bg.current();
                                let rem = interval.saturating_sub(last_keepalive.elapsed());
                                let _ = wake_bg.wait_timeout(seen, rem.max(Duration::from_millis(5)));
                            }
                            continue;
                        }
                    }

                    if !did_work {
                        let seen = wake_bg.current();
                        let _ = wake_bg.wait_timeout(seen, Duration::from_millis(250));
                    }
                }
            })
            .ok();

        Self {
            control_tx,
            audio_ring,
            video_mailbox,
            wakeup,
            stop,
            metrics,
            handle,
        }
    }

    pub fn control_tx_ref(&self) -> &mpsc::SyncSender<ControlCmd> {
        &self.control_tx
    }

    pub fn send_control(&self, cmd: ControlCmd) -> Result<(), TransportError> {
        self.control_tx.try_send(cmd).map_err(|e| match e {
            mpsc::TrySendError::Full(_) => {
                TransportError::overload("Pattern 60 control queue full")
            }
            mpsc::TrySendError::Disconnected(_) => {
                TransportError::transient("E_WS_CLOSED", "writer thread disconnected", "Reconnect")
            }
        })?;
        self.wakeup.notify();
        Ok(())
    }

    pub fn try_send_audio(&self, chunk: AudioChunk) -> Result<(), TransportError> {
        if self.stop.load(Ordering::Acquire) {
            return Err(TransportError::transient(
                "E_WS_CLOSED",
                "writer stopped",
                "Reconnect",
            ));
        }
        let dropped = self.audio_ring.push_drop_oldest(chunk);
        if dropped {
            self.metrics.audio_dropped.fetch_add(1, Ordering::Relaxed);
        }
        Ok(())
    }

    pub fn offer_frame(&self, frame: VideoFrame) -> bool {
        if self.stop.load(Ordering::Acquire) {
            return false;
        }
        self.video_mailbox.publish(frame);
        true
    }

    pub fn is_alive(&self) -> bool {
        !self.stop.load(Ordering::Acquire)
    }

    pub fn shutdown(&self) {
        self.stop.store(true, Ordering::Release);
        self.video_mailbox.close();
        self.wakeup.notify();
    }

    pub fn join(&mut self) {
        self.shutdown();
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

impl Drop for Pattern60Sender {
    fn drop(&mut self) {
        self.shutdown();
    }
}

/// Spawn a single-owner TLS I/O pump (`xdive-rt-tls-io`) so `rustls::StreamOwned` is NEVER shared
/// across threads or wrapped in a cross-thread `Mutex`. Drains all 4 priority lanes strictly
/// sequentially before polling inbound frames (`read_timeout = 10ms`), preserving Pattern 60!
pub fn spawn_tls_io_actor(
    mut tls: Box<StreamOwned<ClientConnection, TcpStream>>,
    cfg: Pattern60WriterConfig,
    max_frame_bytes: usize,
    metrics: Arc<RealtimeSessionMetrics>,
    session_cancel: Option<TurnCancelToken>,
    on_message: Box<dyn FnMut(WsMessage) -> bool + Send>,
) -> io::Result<(Pattern60Sender, JoinHandle<()>)> {
    let wakeup = Arc::new(TxWakeup::new());
    let (control_tx, control_rx) = mpsc::sync_channel::<ControlCmd>(cfg.control_cap.max(8));
    let audio_ring = Arc::new(AudioRing::new(
        cfg.audio_cap.max(1),
        cfg.replay_max_ms,
        Arc::clone(&wakeup),
    ));
    let video_mailbox = Arc::new(LatestFrameMailbox::new(Arc::clone(&wakeup)));
    let stop = Arc::new(AtomicBool::new(false));

    let audio_bg = Arc::clone(&audio_ring);
    let video_bg = Arc::clone(&video_mailbox);
    let stop_bg = Arc::clone(&stop);
    let metrics_bg = Arc::clone(&metrics);
    let audio_enc = cfg.audio_encoder;
    let video_enc = cfg.video_encoder;
    let keepalive_ms = cfg.silence_keepalive_ms;
    let keepalive_builder = cfg.keepalive_builder;
    let mut on_msg = on_message;

    let handle = thread::Builder::new()
        .name("xdive-rt-tls-io".to_string())
        .spawn(move || {
            let mut last_keepalive = Instant::now();
            let mut frag_opcode = None;
            let mut frag_buf = Vec::new();
            let _ = tls.sock.set_read_timeout(Some(Duration::from_millis(10)));

            while !stop_bg.load(Ordering::Acquire)
                && !session_cancel.as_ref().is_some_and(TurnCancelToken::is_cancelled)
            {
                // 1. Control lane
                while let Ok(cmd) = control_rx.try_recv() {
                    let res = match cmd {
                        ControlCmd::Text(s) => write_client_ws_frame(&mut *tls, 0x1, s.as_bytes()),
                        ControlCmd::ScopedText(s, with_permission) => {
                            let Some(result) = write_scoped_text(&mut *tls, &s, with_permission) else {
                                continue;
                            };
                            result
                        }
                        ControlCmd::ReplayAudio(chunk) => {
                            let Some(text) = audio_enc(&chunk).filter(|_| chunk.input_is_current()) else { continue; };
                            write_client_ws_frame(&mut *tls, 0x1, text.as_bytes())
                        },
                        ControlCmd::Binary(b) => write_client_ws_frame(&mut *tls, 0x2, &b),
                        ControlCmd::Pong(p) => write_client_ws_frame(&mut *tls, 0xA, &p),
                        ControlCmd::Ping(p) => write_client_ws_frame(&mut *tls, 0x9, &p),
                        ControlCmd::SwapPlainWriter(_) => Ok(()),
                        ControlCmd::SwapTlsStream(new_tls) => {
                            let _ = new_tls.sock.set_read_timeout(Some(Duration::from_millis(10)));
                            tls = new_tls;
                            frag_opcode = None;
                            frag_buf.clear();
                            Ok(())
                        }
                        ControlCmd::Close(code, reason) => {
                            let _ = write_client_ws_close(&mut *tls, code, &reason);
                            stop_bg.store(true, Ordering::Release);
                            return;
                        }
                    };
                    if res.is_err() {
                        let _ = tls.sock.shutdown(std::net::Shutdown::Both);
                        stop_bg.store(true, Ordering::Release);
                        return;
                    }
                    metrics_bg.frames_sent.fetch_add(1, Ordering::Relaxed);
                    last_keepalive = Instant::now();
                }

                // 2. Audio lane (drop-oldest, fresh gen only)
                if let Some(chunk) = audio_bg.pop_front() {
                    if let Some(text) = audio_enc(&chunk).filter(|_| chunk.input_is_current()) {
                        if write_client_ws_frame(&mut *tls, 0x1, text.as_bytes()).is_err() {
                            stop_bg.store(true, Ordering::Release);
                            return;
                        }
                        metrics_bg.frames_sent.fetch_add(1, Ordering::Relaxed);
                        metrics_bg.audio_chunks_sent.fetch_add(1, Ordering::Relaxed);
                        last_keepalive = Instant::now();
                    }
                }

                // 3. Video lane (single-slot newest-wins)
                if let Some(frame) = video_bg.take() {
                    if let Some(text) = video_enc(&frame) {
                        if write_client_ws_frame(&mut *tls, 0x1, text.as_bytes()).is_err() {
                            stop_bg.store(true, Ordering::Release);
                            return;
                        }
                        metrics_bg.frames_sent.fetch_add(1, Ordering::Relaxed);
                        metrics_bg.video_frames_sent.fetch_add(1, Ordering::Relaxed);
                    }
                }

                // 4. Keepalive timer
                if keepalive_ms > 0 {
                    if let Some(ref kb) = keepalive_builder {
                        if last_keepalive.elapsed() >= Duration::from_millis(keepalive_ms) {
                            if let Some(text) = kb().filter(|s| !s.is_empty()) {
                                if write_client_ws_frame(&mut *tls, 0x1, text.as_bytes()).is_err() {
                                    stop_bg.store(true, Ordering::Release);
                                    return;
                                }
                                metrics_bg.frames_sent.fetch_add(1, Ordering::Relaxed);
                                metrics_bg.keepalives_sent.fetch_add(1, Ordering::Relaxed);
                            }
                            last_keepalive = Instant::now();
                        }
                    }
                }

                // 5. Read inbound frame (short 10 ms slice; no partial-write interleaving possible!)
                match read_server_ws_frame(&mut *tls, max_frame_bytes, &mut frag_opcode, &mut frag_buf) {
                    Ok(Some(WsMessage::Ping(p))) => {
                        let _ = write_client_ws_frame(&mut *tls, 0xA, &p);
                    }
                    Ok(Some(msg)) => {
                        if !on_msg(msg) {
                            stop_bg.store(true, Ordering::Release);
                            return;
                        }
                    }
                    Ok(None) => {
                        stop_bg.store(true, Ordering::Release);
                        return;
                    }
                    Err(ref e)
                        if e.kind() == io::ErrorKind::WouldBlock
                            || e.kind() == io::ErrorKind::TimedOut => {}
                    Err(_) => {
                        stop_bg.store(true, Ordering::Release);
                        return;
                    }
                }
            }
            stop_bg.store(true, Ordering::Release);
        })?;

    let sender = Pattern60Sender {
        control_tx,
        audio_ring,
        video_mailbox,
        wakeup,
        stop,
        metrics,
        handle: None,
    };
    Ok((sender, handle))
}
