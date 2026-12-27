//! How the service asks other servers something, on this Mac or elsewhere, and the optional vision endpoint in its settings.
//!
//! The endpoint has no default: without a setting there is none, and one that nobody answers on is never called ready.

use rustls::{ClientConfig, ClientConnection, RootCertStore, StreamOwned};
use rustls_pki_types::ServerName;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::io::{self, Read, Write};
use std::net::{IpAddr, TcpStream, ToSocketAddrs};
use std::path::Path;
use std::sync::{mpsc, Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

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
    // Another address can hide behind an @, and what follows a line break would be a header of its own.
    if trimmed.bytes().any(|b| b.is_ascii_control() || b.is_ascii_whitespace()) {
        return None;
    }
    // A line that stays open (ws) begins as one of these.
    let (is_https, rest) = if let Some(r) = trimmed.strip_prefix("https://").or(trimmed.strip_prefix("wss://")) {
        (true, r)
    } else if let Some(r) = trimmed.strip_prefix("http://").or(trimmed.strip_prefix("ws://")) {
        (false, r)
    } else {
        return None;
    };
    let default_port = if is_https { 443 } else { 80 };
    let (host_port, path) = rest.split_at(rest.find(['/', '?', '#']).unwrap_or(rest.len()));
    let path = if path.starts_with('/') { path.to_string() } else { format!("/{path}") };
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
    if host.is_empty() || host.contains('@') {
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
    host.eq_ignore_ascii_case("localhost") || host.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
}

/// What a person calls a server of their own that isn't on this Mac. None for one that is.
pub fn your_server_elsewhere(url: &str) -> Option<String> {
    parse_http_or_https_url(url).filter(|it| !is_loopback_host(&it.host)).map(|it| format!("your server at {}", it.host))
}

/// Why nobody answers there, to be read under a name or behind it: "Kokoro isn't running."
pub fn nobody_there(elsewhere: Option<&str>) -> &'static str {
    if elsewhere.is_some() { "Can't be reached" } else { "Isn't running" }
}

/// What an AI hears when it wants to send something of the person's to another computer.
pub const ONLY_THE_PERSON: &str = "Only the person can add a server outside this Mac, or one with a key. Ask them to add it in Settings.";

/// Where a server is that somebody adds, tidied. One on this Mac anybody can add.
pub fn own_server_address(raw: &str, by_person: bool) -> Result<String, String> {
    let address = raw.trim().trim_end_matches('/');
    let there = parse_http_or_https_url(address).filter(|_| !address.contains(['?', '#']));
    let there = there.ok_or("That's not an address. One looks like http://127.0.0.1:8080/v1.")?;
    if by_person || is_loopback_host(&there.host) { Ok(address.to_string()) } else { Err(ONLY_THE_PERSON.to_string()) }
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

/// Whether somebody answers there. On this Mac that is known at once.
pub fn is_there(url: &str) -> bool {
    parse_http_or_https_url(url).is_some_and(|it| {
        let most = if is_loopback_host(&it.host) { 200 } else { 400 };
        connect(&it, Duration::from_millis(most)).is_ok()
    })
}

/// Asks all of them at once and waits for `most` at the longest. None: no answer by then.
pub fn ask_all<Who: Clone + Send + 'static, Answer: Send + 'static>(all: Vec<Who>, most: Duration, ask: fn(&Who) -> Answer) -> Vec<(Who, Option<Answer>)> {
    let until = Instant::now() + most;
    let asked: Vec<(Who, mpsc::Receiver<Answer>)> = all
        .into_iter()
        .map(|who| {
            let ((tell, told), one) = (mpsc::channel(), who.clone());
            std::thread::spawn(move || tell.send(ask(&one)));
            (who, told)
        })
        .collect();
    asked.into_iter().map(|(who, told)| (who, told.recv_timeout(until.saturating_duration_since(Instant::now())).ok())).collect()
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

/// The vision endpoint that is set up, if somebody answers there.
pub fn resolve_active_endpoint(data_dir: Option<&Path>) -> Option<ResolvedEndpoint> {
    let settings = load_vision_settings(data_dir);
    let base_url = settings
        .base_url
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())?
        .trim_end_matches('/')
        .to_string();
    if !is_there(&base_url) {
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
// Asking a server, over HTTP or HTTPS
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

impl TransportStream {
    fn socket(&self) -> &TcpStream {
        match self {
            Self::Plain(s) => s,
            Self::Tls(s) => &s.sock,
        }
    }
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

/// Why a server gave no answer at all.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NoAnswer {
    /// Nobody is there: no such name, no way to it, or nothing listens.
    NotThere(String),
    TooSlow,
    Broke(String),
}

impl std::fmt::Display for NoAnswer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotThere(why) | Self::Broke(why) => f.write_str(why),
            Self::TooSlow => f.write_str("HTTP request timed out"),
        }
    }
}

impl NoAnswer {
    fn from_io(doing: &str, e: io::Error) -> Self {
        match e.kind() {
            io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut => Self::TooSlow,
            _ => Self::Broke(format!("{doing}: {e}")),
        }
    }
}

/// The longest one address of a server may take to answer the first knock. The next address is tried then.
const KNOCK: Duration = Duration::from_secs(3);

/// A line to a server. A name for this Mac only ever leads to this Mac.
fn connect(there: &ParsedUrl, most: Duration) -> Result<TcpStream, NoAnswer> {
    let (host, port) = (there.host.as_str(), there.port);
    let until = Instant::now() + most;
    let addrs = (host, port).to_socket_addrs().map_err(|e| NoAnswer::NotThere(format!("resolve {host}:{port}: {e}")))?;
    let mut last = NoAnswer::NotThere(format!("no address resolved for {host}:{port}"));
    for addr in addrs.filter(|addr| addr.ip().is_loopback() || !is_loopback_host(host)) {
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(NoAnswer::TooSlow);
        }
        match TcpStream::connect_timeout(&addr, left.min(KNOCK)) {
            Ok(tcp) => return Ok(tcp),
            Err(e) => last = NoAnswer::NotThere(format!("connect {host}:{port}: {e}")),
        }
    }
    Err(last)
}

fn connect_transport(there: &ParsedUrl, most: Duration) -> Result<TransportStream, NoAnswer> {
    let tcp = connect(there, most)?;
    let _ = tcp.set_nodelay(true);
    let _ = tcp.set_write_timeout(Some(most));
    let _ = tcp.set_read_timeout(Some(most));
    if !there.is_https {
        return Ok(TransportStream::Plain(tcp));
    }
    let name = ServerName::try_from(there.host.clone()).map_err(|_| NoAnswer::Broke(format!("invalid TLS server name: {}", there.host)))?;
    let conn = ClientConnection::new(shared_tls_config().map_err(NoAnswer::Broke)?, name)
        .map_err(|e| NoAnswer::Broke(format!("TLS connection init failed: {e}")))?;
    Ok(TransportStream::Tls(Box::new(StreamOwned::new(conn, tcp))))
}

/// An answer that is still coming in.
#[derive(Default)]
struct Incoming {
    raw: Vec<u8>,
    status: u16,
    body: Vec<u8>,
    /// Where the body begins, once the head is here; in a chunked answer, where its next chunk begins.
    at: Option<usize>,
    chunked: bool,
    length: Option<usize>,
    whole: bool,
}

impl Incoming {
    /// No answer this service asks for is bigger.
    const MOST: usize = 32 << 20;

    fn take(&mut self, bytes: &[u8]) -> Result<(), NoAnswer> {
        let broke = |why: &str| NoAnswer::Broke(format!("malformed HTTP response: {why}"));
        self.raw.extend_from_slice(bytes);
        if self.raw.len() > Self::MOST {
            return Err(broke("too big"));
        }
        if self.at.is_none() {
            let Some(end) = self.raw.windows(4).position(|w| w == b"\r\n\r\n") else { return Ok(()) };
            let head = String::from_utf8_lossy(&self.raw[..end]).to_ascii_lowercase();
            self.status = head.split_whitespace().nth(1).and_then(|s| s.parse().ok()).ok_or_else(|| broke("no status"))?;
            let header = |name: &str| head.lines().find_map(|l| l.strip_prefix(name)?.strip_prefix(':').map(str::trim));
            self.chunked = header("transfer-encoding").is_some_and(|how| how.contains("chunked"));
            self.length = header("content-length").and_then(|n| n.parse().ok());
            self.at = Some(end + 4);
        }
        let mut at = self.at.unwrap_or_default();
        if !self.chunked {
            self.whole = self.length.is_some_and(|n| self.raw.len() - at >= n);
            return Ok(());
        }
        // Counted in bytes: a chunk may end in the middle of a letter.
        while let Some(line) = self.raw[at..].windows(2).position(|w| w == b"\r\n") {
            let size = std::str::from_utf8(&self.raw[at..at + line]).ok().and_then(|l| usize::from_str_radix(l.split(';').next()?.trim(), 16).ok());
            let (size, from) = (size.filter(|n| *n <= Self::MOST).ok_or_else(|| broke("chunk size"))?, at + line + 2);
            if size == 0 {
                self.whole = true;
                break;
            }
            if self.raw.len() < from + size + 2 {
                break;
            }
            self.body.extend_from_slice(&self.raw[from..from + size]);
            at = from + size + 2;
            self.at = Some(at);
        }
        Ok(())
    }

    /// What came: the status and the body. An answer that named no length is whole when the server hangs up.
    fn end(self) -> Result<(u16, Vec<u8>), NoAnswer> {
        let at = self.at.filter(|_| self.whole || !(self.chunked || self.length.is_some()));
        let at = at.ok_or_else(|| NoAnswer::Broke("the answer broke off".to_string()))?;
        let body = if self.chunked { self.body } else { self.raw[at..self.length.map_or(self.raw.len(), |n| at + n)].to_vec() };
        Ok((self.status, body))
    }
}

/// The same with JSON, and the answer as text.
pub fn simple_json_request(
    url: &str,
    method: &str,
    body: &str,
    headers: &[(&str, &str)],
    most: Duration,
) -> Result<(u16, String), NoAnswer> {
    let body = (!body.is_empty() || method == "POST").then_some(("application/json", body.as_bytes()));
    request(url, method, body, headers, most).map(|(status, said)| (status, String::from_utf8_lossy(&said).into_owned()))
}

/// Asks a server and waits for its whole answer, for `most` at the longest: the status and the body. What goes out is named with its kind.
pub fn request(
    url: &str,
    method: &str,
    body: Option<(&str, &[u8])>,
    headers: &[(&str, &str)],
    most: Duration,
) -> Result<(u16, Vec<u8>), NoAnswer> {
    let until = Instant::now() + most;
    let parsed = parse_http_or_https_url(url).ok_or_else(|| NoAnswer::Broke(format!("invalid http/https URL: {url}")))?;
    let mut stream = connect_transport(&parsed, most)?;
    let usual_port = if parsed.is_https { 443 } else { 80 };
    let host = if parsed.host.contains(':') { format!("[{}]", parsed.host) } else { parsed.host.clone() };
    let port = if parsed.port == usual_port { String::new() } else { format!(":{}", parsed.port) };
    let mut req = format!(
        "{method} {} HTTP/1.1\r\nHost: {host}{port}\r\nUser-Agent: xdive\r\nAccept: application/json, */*\r\nConnection: close\r\n",
        parsed.path
    );
    for (name, value) in headers {
        req.push_str(&format!("{name}: {value}\r\n"));
    }
    if let Some((kind, bytes)) = body {
        req.push_str(&format!("Content-Type: {kind}\r\nContent-Length: {}\r\n", bytes.len()));
    }
    req.push_str("\r\n");
    let sent = [req.as_bytes(), body.map_or(&[][..], |(_, bytes)| bytes)].concat();
    stream.write_all(&sent).and_then(|()| stream.flush()).map_err(|e| NoAnswer::from_io("write request", e))?;

    let mut answer = Incoming::default();
    let mut buf = [0u8; 16 * 1024];
    while !answer.whole {
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(NoAnswer::TooSlow);
        }
        let _ = stream.socket().set_read_timeout(Some(left));
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => answer.take(&buf[..n])?,
            // Many servers hang up without saying so first.
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => break,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(NoAnswer::from_io("read response", e)),
        }
    }
    answer.end()
}

/// A server that stands in for a real one in tests.
#[cfg(test)]
pub(crate) mod stand_in {
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};

    #[derive(Clone, Debug)]
    pub struct Question {
        /// Like `GET /v1/models`.
        pub what: String,
        pub key: String,
        pub body: Vec<u8>,
    }

    impl Question {
        pub fn json(&self) -> serde_json::Value {
            serde_json::from_slice(&self.body).unwrap_or_default()
        }
    }

    pub type Asked = Arc<Mutex<Vec<Question>>>;

    /// Its address, and what it was asked. It answers each question the way `how` says, all at once if they come at once.
    pub fn server_at(host: &str, how: impl Fn(&Question) -> (u16, Vec<u8>) + Send + Sync + 'static) -> (String, Asked) {
        let door = TcpListener::bind((host, 0)).unwrap();
        let address = format!("http://{}/v1", door.local_addr().unwrap());
        let (asked, how) = (Asked::default(), Arc::new(how));
        let keep = Arc::clone(&asked);
        std::thread::spawn(move || {
            for line in door.incoming() {
                let (mut line, keep, how) = (line.unwrap(), Arc::clone(&keep), Arc::clone(&how));
                std::thread::spawn(move || {
                    let (mut raw, mut buf) = (Vec::new(), [0u8; 4096]);
                    let (head, at) = loop {
                        let n = line.read(&mut buf).unwrap_or(0);
                        raw.extend_from_slice(&buf[..n]);
                        let at = raw.windows(4).position(|w| w == b"\r\n\r\n").map_or(raw.len(), |end| end + 4);
                        let head = String::from_utf8_lossy(&raw[..at]).into_owned();
                        let length = head.lines().find_map(|l| l.strip_prefix("Content-Length: ")?.parse().ok()).unwrap_or(0);
                        if n == 0 || (head.ends_with("\r\n\r\n") && raw.len() >= at + length) {
                            break (head, at);
                        }
                    };
                    // Somebody who only looked whether the door opens asked nothing.
                    let Some((what, _)) = head.split_once(" HTTP/") else { return };
                    let key = head.lines().find_map(|l| l.strip_prefix("Authorization: ")).unwrap_or_default().to_string();
                    let question = Question { what: what.to_string(), key, body: raw[at..].to_vec() };
                    keep.lock().unwrap().push(question.clone());
                    let (status, answer) = how(&question);
                    let head = format!("HTTP/1.1 {status} X\r\nContent-Length: {}\r\n\r\n", answer.len());
                    let _ = line.write_all(&[head.as_bytes(), &answer].concat());
                });
            }
        });
        (address, asked)
    }

    /// An address on this Mac where nobody is.
    pub fn nobody() -> String {
        format!("http://{}/v1", TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap())
    }

    /// An address of this computer in its network. To xdive it is no address on this Mac, so it stands for another computer.
    pub fn elsewhere() -> Option<String> {
        let way = std::net::UdpSocket::bind("0.0.0.0:0").unwrap();
        if way.connect("192.0.2.1:9").is_err() {
            eprintln!("not checked: this computer has no network");
            return None;
        }
        Some(way.local_addr().unwrap().ip().to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn an_address_leads_where_it_says() {
        let host = |url: &str| parse_http_or_https_url(url).map(|it| (it.host, it.port, it.path));
        let is = |host: &str, port: u16, path: &str| Some((host.to_string(), port, path.to_string()));
        assert_eq!(host(" http://127.0.0.1:8183/v1 "), is("127.0.0.1", 8183, "/v1"));
        assert_eq!(host("https://a.example"), is("a.example", 443, "/"));
        assert_eq!(host("http://[::1]:9/v1"), is("::1", 9, "/v1"));
        assert_eq!((host("wss://a.example/live"), host("ws://127.0.0.1:9/live")), (is("a.example", 443, "/live"), is("127.0.0.1", 9, "/live")));
        assert_eq!(host("http://a.example?to=/b"), is("a.example", 80, "/?to=/b"));
        for url in ["http://127.0.0.1@a.example/v1", "http://127.0.0.1:9/v1\r\nX: 1", "http://127.0.0.1:9/a b", "http://a\0b/", "ftp://127.0.0.1/", "http://", "http://a:b/"] {
            assert_eq!(host(url), None, "{url:?}");
        }
        for (host, here) in [("127.0.0.1", true), ("127.9.9.9", true), ("LocalHost", true), ("::1", true), ("0.0.0.0", false), ("localhost.example.com", false), ("10.0.0.4", false)] {
            assert_eq!(is_loopback_host(host), here, "{host}");
        }
        assert_eq!(own_server_address(" http://127.0.0.1:9/v1/ ", false), Ok("http://127.0.0.1:9/v1".to_string()));
        assert_eq!(own_server_address("http://10.0.0.4:9/v1", false), Err(ONLY_THE_PERSON.to_string()));
        assert_eq!(own_server_address("http://10.0.0.4:9/v1", true), Ok("http://10.0.0.4:9/v1".to_string()));
        for url in ["", "somewhere", "http://127.0.0.1:9/v1?a=b", "http://127.0.0.1@a.example/v1"] {
            assert!(own_server_address(url, true).unwrap_err().starts_with("That's not an address"), "{url:?}");
        }
    }

    #[test]
    fn who_is_there_is_known_at_once() {
        let door = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/v1", door.local_addr().unwrap());
        assert!(is_there(&url));
        drop(door);
        assert!(!is_there(&url) && !is_there("not an address"));

        let asked = ask_all(vec![1u64, 60_000], Duration::from_secs(1), |ms| {
            std::thread::sleep(Duration::from_millis(*ms));
            ms * 2
        });
        assert_eq!(asked, [(1, Some(2)), (60_000, None)], "one who doesn't answer keeps nobody waiting");
    }

    #[test]
    fn what_goes_out_and_comes_back_need_not_be_text() {
        let (url, asked) = stand_in::server_at("127.0.0.1", |_| (200, vec![0xff, 0, 0xfe, b'\r', b'\n']));
        let sound = [0u8, 0xff, 0x80, b'\n'];
        assert_eq!(request(&url, "POST", Some(("audio/wav", &sound)), &[], KNOCK), Ok((200, vec![0xff, 0, 0xfe, b'\r', b'\n'])));
        assert_eq!(asked.lock().unwrap()[0].body, sound);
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

    /// Asks a server that sends these pieces, each on its own. Then it hangs up, or keeps the line until it is left.
    fn ask(pieces: &'static [&'static [u8]], hangs_up: bool, most: Duration) -> Result<(u16, String), NoAnswer> {
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/v1/models", server.local_addr().unwrap());
        let serving = std::thread::spawn(move || {
            let (mut line, _) = server.accept().unwrap();
            let _ = line.set_nodelay(true);
            let _ = line.read(&mut [0u8; 4096]);
            for piece in pieces {
                let _ = line.write_all(piece);
                std::thread::sleep(Duration::from_millis(20));
            }
            if !hangs_up {
                let _ = line.read(&mut [0u8; 1]);
            }
        });
        let got = simple_json_request(&url, "GET", "", &[], most);
        serving.join().unwrap();
        got
    }

    #[test]
    fn an_answer_is_read_to_its_end_and_not_longer() {
        let (whole, most) = (|text: &str| Ok((200, text.to_string())), Duration::from_secs(20));
        // One letter in two chunks.
        let letters: &[&[u8]] = &[b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nGr\xc3", b"\r\n4\r", b"\n\xbc\xc3\x9fe\r\n0\r\n\r\n"];
        assert_eq!(ask(letters, false, most), whole("Gr\u{fc}\u{df}e"));
        assert_eq!(ask(&[b"HTTP/1.1 200 OK\r\ncontent-length: 4\r\n", b"\r\nfour and more"], false, most), whole("four"));
        assert_eq!(ask(&[b"HTTP/1.1 200 OK\r\n\r\nuntil it", b" hangs up"], true, most), whole("until it hangs up"));
    }

    #[test]
    fn an_answer_that_breaks_off_or_never_comes_is_none() {
        let broken: [&'static [&'static [u8]]; 3] = [
            &[b"HTTP/1.1 200 OK\r\nContent-Length: 40\r\n\r\nonly this"],
            &[b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nfour\r\n"],
            &[b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nffffffffffffffff\r\n"],
        ];
        for pieces in broken {
            assert!(matches!(ask(pieces, true, Duration::from_secs(20)), Err(NoAnswer::Broke(_))));
        }
        assert_eq!(ask(&[], false, Duration::from_millis(200)), Err(NoAnswer::TooSlow));
        let nobody = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        assert!(matches!(simple_json_request(&format!("http://{nobody}/"), "GET", "", &[], KNOCK), Err(NoAnswer::NotThere(_))));
    }
}
