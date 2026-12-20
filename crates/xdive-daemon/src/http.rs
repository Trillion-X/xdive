//! Lightweight, zero-dependency loopback HTTP/1.1 server for `xdive-daemon`.
//!
//! Endpoints:
//! - `GET  /health`
//! - `GET  /api/state`
//! - `GET  /api/decisions`
//! - `POST /api/decisions`
//! - `POST /api/decisions/respond`
//! - `GET  /api/auto-approve-rules`

use crate::state::DaemonState;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

const MAX_HEADER_BYTES: usize = 64 * 1024;
const MAX_BODY_BYTES: usize = 2 * 1024 * 1024;
const IO_TIMEOUT: Duration = Duration::from_secs(5);

pub struct HttpServer {
    listener: TcpListener,
    local_addr: SocketAddr,
}

impl HttpServer {
    pub fn bind(host: &str, port: u16) -> io::Result<Self> {
        let listener = TcpListener::bind((host, port))?;
        let local_addr = listener.local_addr()?;
        Ok(Self {
            listener,
            local_addr,
        })
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    pub fn run(self, state: Arc<DaemonState>, shutdown: Arc<AtomicBool>) {
        while !shutdown.load(Ordering::Acquire) {
            match self.listener.accept() {
                Ok((stream, _addr)) => {
                    if shutdown.load(Ordering::Acquire) {
                        break;
                    }
                    let st = Arc::clone(&state);
                    let _ = thread::Builder::new()
                        .name("xdive-http-conn".to_string())
                        .spawn(move || handle_http_connection(stream, st));
                }
                Err(ref e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => {
                    if shutdown.load(Ordering::Acquire) {
                        break;
                    }
                    thread::sleep(Duration::from_millis(1));
                }
            }
        }
    }
}

struct HttpRequest {
    method: String,
    path: String,
    query: HashMap<String, String>,
    body: Vec<u8>,
}

fn parse_http_request(stream: &mut TcpStream) -> Result<HttpRequest, (u16, String)> {
    let mut raw = Vec::with_capacity(2048);
    let mut buf = [0u8; 4096];
    let header_end;

    loop {
        match stream.read(&mut buf) {
            Ok(0) => {
                if raw.is_empty() {
                    return Err((400, "empty request".to_string()));
                }
                return Err((400, "incomplete HTTP headers".to_string()));
            }
            Ok(n) => {
                raw.extend_from_slice(&buf[..n]);
                if let Some(pos) = find_subsequence(&raw, b"\r\n\r\n") {
                    header_end = pos + 4;
                    break;
                }
                if raw.len() > MAX_HEADER_BYTES {
                    return Err((431, "request headers too large".to_string()));
                }
            }
            Err(e) => return Err((400, format!("read error: {e}"))),
        }
    }

    let header_str = String::from_utf8_lossy(&raw[..header_end - 4]);
    let mut lines = header_str.split("\r\n");
    let request_line = lines
        .next()
        .ok_or_else(|| (400, "missing request line".to_string()))?;
    let mut parts = request_line.split_whitespace();
    let method = parts
        .next()
        .ok_or_else(|| (400, "missing HTTP method".to_string()))?
        .to_uppercase();
    let raw_target = parts
        .next()
        .ok_or_else(|| (400, "missing HTTP target".to_string()))?;

    let (path, query) = split_path_query(raw_target);

    let mut content_length: usize = 0;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                content_length = v
                    .trim()
                    .parse::<usize>()
                    .map_err(|_| (400, "invalid Content-Length".to_string()))?;
                if content_length > MAX_BODY_BYTES {
                    return Err((413, "request body too large".to_string()));
                }
            }
        }
    }

    let mut body = Vec::with_capacity(content_length);
    if raw.len() > header_end {
        let take = (raw.len() - header_end).min(content_length);
        body.extend_from_slice(&raw[header_end..header_end + take]);
    }
    while body.len() < content_length {
        let remaining = content_length - body.len();
        let to_read = remaining.min(buf.len());
        match stream.read(&mut buf[..to_read]) {
            Ok(0) => return Err((400, "unexpected EOF while reading body".to_string())),
            Ok(n) => body.extend_from_slice(&buf[..n]),
            Err(e) => return Err((400, format!("body read error: {e}"))),
        }
    }

    Ok(HttpRequest {
        method,
        path,
        query,
        body,
    })
}

fn find_subsequence(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn split_path_query(target: &str) -> (String, HashMap<String, String>) {
    let mut query = HashMap::new();
    let (path, qs) = match target.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (target, None),
    };
    if let Some(qs) = qs {
        for pair in qs.split('&') {
            if pair.is_empty() {
                continue;
            }
            if let Some((k, v)) = pair.split_once('=') {
                query.insert(percent_decode(k), percent_decode(v));
            } else {
                query.insert(percent_decode(pair), String::new());
            }
        }
    }
    (path.to_string(), query)
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((h << 4) | l);
                i += 3;
                continue;
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn reason_phrase(status: u16) -> &'static str {
    match status {
        200 => "OK",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        _ => "OK",
    }
}

fn write_json_response(stream: &mut TcpStream, status: u16, payload: &Value) {
    let body = serde_json::to_vec(payload)
        .unwrap_or_else(|_| br#"{"ok":false,"error":"serialization failed"}"#.to_vec());
    let header = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Authorization\r\nConnection: close\r\n\r\n",
        status,
        reason_phrase(status),
        body.len()
    );
    let _ = stream.write_all(header.as_bytes());
    let _ = stream.write_all(&body);
    let _ = stream.flush();
}

fn write_cors_preflight(stream: &mut TcpStream) {
    let resp = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Authorization\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}

fn handle_http_connection(mut stream: TcpStream, state: Arc<DaemonState>) {
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(IO_TIMEOUT));
    let _ = stream.set_write_timeout(Some(IO_TIMEOUT));
    let _ = stream.set_nodelay(true);

    let req = match parse_http_request(&mut stream) {
        Ok(r) => r,
        Err((code, msg)) => {
            write_json_response(&mut stream, code, &json!({ "ok": false, "error": msg }));
            return;
        }
    };

    if req.method == "OPTIONS" {
        write_cors_preflight(&mut stream);
        return;
    }

    let (status, payload) = route_http(&state, &req);
    write_json_response(&mut stream, status, &payload);
}

fn route_http(state: &DaemonState, req: &HttpRequest) -> (u16, Value) {
    match (req.method.as_str(), req.path.as_str()) {
        ("GET", "/health") => (200, state.health_payload()),
        ("GET", "/api/state") => (200, state.http_state_snapshot()),
        ("GET", "/api/decisions") => {
            let status_filter = req.query.get("status").map(|s| s.as_str());
            (200, state.list_decisions(status_filter))
        }
        ("POST", "/api/decisions") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (
                    400,
                    json!({ "ok": false, "error": "invalid JSON body" }),
                );
            };
            let Some(obj) = val.as_object() else {
                return (
                    400,
                    json!({ "ok": false, "error": "decision payload must be an object" }),
                );
            };
            match state.put_decision(obj) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/api/decisions/respond") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (
                    400,
                    json!({ "ok": false, "error": "invalid JSON body" }),
                );
            };
            let Some(obj) = val.as_object() else {
                return (
                    400,
                    json!({ "ok": false, "error": "decision response must be an object" }),
                );
            };
            let decision_id = obj
                .get("decision_id")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let choice_id = obj
                .get("choice_id")
                .or_else(|| obj.get("decision"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let modality = obj.get("modality").and_then(|v| v.as_str());
            let actor = obj.get("actor").and_then(|v| v.as_str());
            let metadata = obj.get("metadata").cloned();
            match state.decision_respond(
                decision_id,
                choice_id,
                modality,
                actor,
                metadata,
                Some(obj),
            ) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/auto-approve-rules") => (
            200,
            json!({
                "ok": true,
                "rules": state.list_auto_approve_rules(),
            }),
        ),
        ("POST", "/api/policy/evaluate") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (
                    400,
                    json!({ "ok": false, "error": "invalid JSON body" }),
                );
            };
            let action = val.get("action").cloned().unwrap_or(val);
            match state.evaluate_auto_approve(&action) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        (_, "/health")
        | (_, "/api/state")
        | (_, "/api/decisions")
        | (_, "/api/decisions/respond")
        | (_, "/api/auto-approve-rules")
        | (_, "/api/policy/evaluate") => (
            405,
            json!({ "ok": false, "error": format!("method {} not allowed for {}", req.method, req.path) }),
        ),
        _ => (
            404,
            json!({ "ok": false, "error": format!("not found: {}", req.path) }),
        ),
    }
}
