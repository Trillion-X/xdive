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
    raw_target: String,
    path: String,
    query: HashMap<String, String>,
    headers: HashMap<String, String>,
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
    let mut headers = HashMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let key_lower = k.trim().to_ascii_lowercase();
            let val_trim = v.trim();
            if key_lower == "content-length" {
                content_length = val_trim
                    .parse::<usize>()
                    .map_err(|_| (400, "invalid Content-Length".to_string()))?;
                if content_length > MAX_BODY_BYTES {
                    return Err((413, "request body too large".to_string()));
                }
            }
            headers.insert(key_lower, val_trim.to_string());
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
        raw_target: raw_target.to_string(),
        path,
        query,
        headers,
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

fn write_raw_response(stream: &mut TcpStream, status: u16, content_type: &str, body: &[u8]) {
    let header = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Authorization\r\nConnection: close\r\n\r\n",
        status,
        reason_phrase(status),
        content_type,
        body.len()
    );
    let _ = stream.write_all(header.as_bytes());
    let _ = stream.write_all(body);
    let _ = stream.flush();
}

fn write_cors_preflight(stream: &mut TcpStream) {
    let resp = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Authorization\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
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

    // RFC 6455 WebSocket Upgrade (/v1/session, /ws, and /v1/xdive-probe Close 1008)
    let is_ws_upgrade = req
        .headers
        .get("upgrade")
        .map(|v| v.eq_ignore_ascii_case("websocket"))
        .unwrap_or(false);
    if req.method == "GET" && is_ws_upgrade {
        if let Some(ws_key) = req.headers.get("sec-websocket-key") {
            crate::ws::handle_websocket(stream, state, &req.path, ws_key);
            return;
        }
        write_json_response(
            &mut stream,
            400,
            &json!({ "ok": false, "error": "missing Sec-WebSocket-Key" }),
        );
        return;
    }

    // Static Screen-Layer Host & Coordinator Desk bundle assets (GET + HEAD probes)
    if matches!(req.method.as_str(), "GET" | "HEAD")
        && matches!(
            req.path.as_str(),
            "/"
                | "/screen-layer-host.html"
                | "/screen-layer-host.js"
                | "/screen-layer-host.css"
                | "/desk"
                | "/desk/"
                | "/coordinator-desk.html"
                | "/coordinator-desk.js"
                | "/coordinator-desk.css"
                | "/desk/coordinator-desk.js"
                | "/desk/coordinator-desk.css"
        )
    {
        let asset = req.path.trim_start_matches('/');
        if let Some((bytes, ctype)) = state.load_screen_layer_asset(asset) {
            if req.method == "HEAD" {
                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n",
                    ctype,
                    bytes.len()
                );
                let _ = stream.write_all(header.as_bytes());
                let _ = stream.flush();
                return;
            }
            write_raw_response(&mut stream, 200, ctype, &bytes);
            return;
        }
        write_json_response(
            &mut stream,
            404,
            &json!({ "ok": false, "error": format!("screen-layer asset not found: {}", req.path) }),
        );
        return;
    }

    if req.method == "HEAD" && req.path == "/health" {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        let _ = stream.write_all(header.as_bytes());
        let _ = stream.flush();
        return;
    }

    let (status, payload) = route_http(&state, &req);
    if status == 404 {
        if let Some(ref sl_upstream) = state.config().upstream_screen_layer_http {
            if proxy_http_to_upstream(sl_upstream, &req, &mut stream) {
                return;
            }
        }
        if let Some(ref upstream) = state.config().upstream_http {
            if proxy_http_to_upstream(upstream, &req, &mut stream) {
                return;
            }
        }
    }
    write_json_response(&mut stream, status, &payload);
}

fn proxy_http_to_upstream(upstream_addr: &str, req: &HttpRequest, client: &mut TcpStream) -> bool {
    let target = upstream_addr
        .strip_prefix("http://")
        .unwrap_or(upstream_addr)
        .trim_end_matches('/');
    let Ok(mut upstream) = TcpStream::connect(target) else {
        return false;
    };
    let _ = upstream.set_read_timeout(Some(Duration::from_secs(30)));
    let _ = upstream.set_write_timeout(Some(IO_TIMEOUT));
    let _ = upstream.set_nodelay(true);

    let mut head = format!(
        "{} {} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\nContent-Length: {}\r\n",
        req.method,
        req.raw_target,
        target,
        req.body.len()
    );
    for (k, v) in &req.headers {
        if matches!(
            k.as_str(),
            "host" | "connection" | "content-length" | "transfer-encoding"
        ) {
            continue;
        }
        head.push_str(k);
        head.push_str(": ");
        head.push_str(v);
        head.push_str("\r\n");
    }
    head.push_str("\r\n");
    if upstream.write_all(head.as_bytes()).is_err() {
        return false;
    }
    if !req.body.is_empty() && upstream.write_all(&req.body).is_err() {
        return false;
    }
    let _ = upstream.flush();

    let mut buf = [0u8; 8192];
    let mut forwarded_any = false;
    loop {
        match upstream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                forwarded_any = true;
                if client.write_all(&buf[..n]).is_err() {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    let _ = client.flush();
    forwarded_any
}

fn route_http(state: &DaemonState, req: &HttpRequest) -> (u16, Value) {
    match (req.method.as_str(), req.path.as_str()) {
        ("GET", "/health") => (200, state.health_payload()),
        ("GET", "/status") => (200, state.status_payload()),
        ("GET", "/metrics") => (200, state.metrics_payload()),
        ("GET", "/api/state") => (200, state.http_state_snapshot()),
        ("GET", "/v1/actors") | ("GET", "/api/actors") => (200, state.list_actors(None)),
        ("GET", "/v1/wake/status") => (200, state.wake_status(req.query.get("chat").map(|s| s.as_str()))),
        ("GET", "/v1/placed-items") | ("GET", "/api/placed-items") => {
            (200, state.list_placed_items(&serde_json::Map::new()))
        }
        ("POST", "/v1/placed-items") | ("POST", "/api/placed-items") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "placed item payload must be an object" }));
            };
            match state.put_placed_item(obj, "http") {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("DELETE", "/v1/placed-items") | ("DELETE", "/api/placed-items") => {
            (200, state.clear_placed_items(&serde_json::Map::new()))
        }
        ("GET", "/v1/desk/events") | ("GET", "/api/desk/events") => {
            let after_seq = req
                .query
                .get("after_seq")
                .and_then(|s| s.parse::<u64>().ok());
            let limit = req
                .query
                .get("limit")
                .and_then(|s| s.parse::<usize>().ok());
            (200, state.list_desk_events(after_seq, limit))
        }
        ("POST", "/v1/desk/events") | ("POST", "/api/desk/events") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (
                    400,
                    json!({ "ok": false, "error": "desk event payload must be an object" }),
                );
            };
            match state.append_or_update_desk_event(obj) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/desk/send") | ("POST", "/api/desk/send") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (
                    400,
                    json!({ "ok": false, "error": "desk send payload must be an object" }),
                );
            };
            match state.send_desk_message(obj) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/decisions") | ("GET", "/v1/decisions") => {
            let status_filter = req.query.get("status").map(|s| s.as_str());
            (200, state.list_decisions(status_filter))
        }
        ("POST", "/api/decisions") | ("POST", "/v1/decisions") => {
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
        ("POST", "/api/decisions/respond") | ("POST", "/v1/decisions/respond") => {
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
        ("GET", "/api/auto-approve-rules") | ("GET", "/v1/auto-approve-rules") => (
            200,
            json!({
                "ok": true,
                "rules": state.list_auto_approve_rules(),
            }),
        ),
        ("POST", "/api/policy/evaluate") | ("POST", "/v1/policy/check") => {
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
        ("POST", "/v1/turn/route") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.route_turn(&val) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        (_, "/health")
        | (_, "/status")
        | (_, "/metrics")
        | (_, "/api/state")
        | (_, "/v1/actors")
        | (_, "/v1/placed-items")
        | (_, "/api/decisions")
        | (_, "/v1/decisions")
        | (_, "/api/decisions/respond")
        | (_, "/v1/decisions/respond")
        | (_, "/api/auto-approve-rules")
        | (_, "/v1/auto-approve-rules")
        | (_, "/api/policy/evaluate")
        | (_, "/v1/policy/check")
        | (_, "/v1/turn/route")
        | (_, "/v1/desk/events")
        | (_, "/api/desk/events")
        | (_, "/v1/desk/send")
        | (_, "/api/desk/send") => (
            405,
            json!({ "ok": false, "error": format!("method {} not allowed for {}", req.method, req.path) }),
        ),
        _ => (
            404,
            json!({ "ok": false, "error": format!("not found: {}", req.path) }),
        ),
    }
}
