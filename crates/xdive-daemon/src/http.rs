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
                    let sd = Arc::clone(&shutdown);
                    let _ = thread::Builder::new()
                        .name("xdive-http-conn".to_string())
                        .spawn(move || handle_http_connection(stream, st, sd));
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
        "HTTP/1.1 {} {}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, PATCH, DELETE, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Authorization\r\nConnection: close\r\n\r\n",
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
    let resp = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: GET, POST, PATCH, DELETE, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type, Authorization\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}

fn handle_desk_sse(
    mut stream: TcpStream,
    state: Arc<DaemonState>,
    shutdown: Arc<AtomicBool>,
    after_seq: Option<u64>,
) {
    let _ = stream.set_write_timeout(Some(IO_TIMEOUT));
    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nX-Accel-Buffering: no\r\nAccess-Control-Allow-Origin: *\r\nConnection: keep-alive\r\n\r\n";
    if stream.write_all(header.as_bytes()).is_err() || stream.flush().is_err() {
        return;
    }

    let (sub_id, rx) = state.subscribe_ws();
    let initial = state.list_desk_events(after_seq, None);
    let init_line = format!(
        "event: desk:snapshot\ndata: {}\n\n",
        serde_json::to_string(&initial).unwrap_or_else(|_| "{}".to_string())
    );
    if stream.write_all(init_line.as_bytes()).is_err() || stream.flush().is_err() {
        state.unsubscribe_ws(sub_id);
        return;
    }

    let mut idle_ticks: u32 = 0;
    while !shutdown.load(Ordering::Acquire) {
        match rx.recv_timeout(Duration::from_millis(250)) {
            Ok(msg) => {
                idle_ticks = 0;
                let ev_name = serde_json::from_str::<Value>(&msg)
                    .ok()
                    .and_then(|v| v.get("type").and_then(|t| t.as_str()).map(String::from))
                    .unwrap_or_else(|| "message".to_string());
                let frame = format!("event: {ev_name}\ndata: {msg}\n\n");
                if stream.write_all(frame.as_bytes()).is_err() || stream.flush().is_err() {
                    break;
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                idle_ticks += 1;
                if idle_ticks >= 60 {
                    idle_ticks = 0;
                    if stream.write_all(b": keepalive\n\n").is_err() || stream.flush().is_err() {
                        break;
                    }
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }
    state.unsubscribe_ws(sub_id);
}

fn handle_http_connection(mut stream: TcpStream, state: Arc<DaemonState>, shutdown: Arc<AtomicBool>) {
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

    if req.method == "GET" && matches!(req.path.as_str(), "/v1/desk/stream" | "/api/desk/stream") {
        let after_seq = req
            .query
            .get("after_seq")
            .and_then(|s| s.parse::<u64>().ok());
        handle_desk_sse(stream, state, shutdown, after_seq);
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
        // Native Space-Layer Engine endpoints (libspace_layer_engine.dylib)
        ("POST", "/v1/space-layers/filter") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.space_layer_filter(&val) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/space-layers/algebra") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.space_layer_algebra(&val) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/space-layers/merge") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.space_layer_merge(&val) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/space-layers/member") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.space_layer_member(&val) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/space-layers/cursors") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.space_layer_cursors(&val) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/v1/space-layers/lead-mode") => (200, state.get_lead_mode()),
        ("POST", "/v1/space-layers/lead-mode") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "lead_mode payload must be an object" }));
            };
            match state.set_lead_mode(obj) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        // Native Screen-Layer Hot-Path endpoints (Layers, Links, Comments, Speech Focus, Captions, Diff)
        ("GET", "/api/layers") | ("GET", "/v1/layers") => (200, state.list_layers()),
        ("POST", "/api/layers")
        | ("PATCH", "/api/layers")
        | ("DELETE", "/api/layers")
        | ("POST", "/v1/layers")
        | ("PATCH", "/v1/layers")
        | ("DELETE", "/v1/layers") => {
            let body_obj = if req.body.is_empty() {
                serde_json::Map::new()
            } else {
                let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                    return (400, json!({ "ok": false, "error": "invalid JSON body" }));
                };
                let Some(obj) = val.as_object().cloned() else {
                    return (400, json!({ "ok": false, "error": "layer payload must be an object" }));
                };
                obj
            };
            let default_action = match req.method.as_str() {
                "DELETE" => "delete",
                "PATCH" => "update",
                _ => "create",
            };
            (200, state.mutate_layers(&body_obj, default_action))
        }
        ("GET", "/api/links") | ("GET", "/v1/links") => {
            (200, state.list_links(req.query.get("item_id").map(|s| s.as_str())))
        }
        ("POST", "/api/links") | ("POST", "/v1/links") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "link payload must be an object" }));
            };
            match state.create_link(obj) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("DELETE", "/api/links") | ("DELETE", "/v1/links") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "link payload must be an object" }));
            };
            let link_id = obj
                .get("id")
                .or_else(|| obj.get("link_id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            match state.delete_link(link_id) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/speech-focus") | ("GET", "/v1/speech-focus") => (200, state.get_speech_focus()),
        ("POST", "/api/speech-focus") | ("POST", "/v1/speech-focus") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "object payload required" }));
            };
            (200, state.update_speech_focus(obj))
        }
        ("POST", "/api/captions") | ("POST", "/v1/captions") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "object payload required" }));
            };
            match state.add_room_caption(obj) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/api/flows/pr-diff-parse") | ("POST", "/v1/flows/pr-diff-parse") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "object payload required" }));
            };
            match state.parse_unified_diff_op(obj) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("DELETE", p) if p.starts_with("/api/links/") || p.starts_with("/v1/links/") => {
            let raw_id = p
                .strip_prefix("/api/links/")
                .or_else(|| p.strip_prefix("/v1/links/"))
                .unwrap_or("");
            let link_id = percent_decode(raw_id);
            match state.delete_link(&link_id) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", p)
            if (p.starts_with("/api/items/") || p.starts_with("/v1/items/"))
                && p.ends_with("/comments") =>
        {
            let trimmed = p
                .strip_prefix("/api/items/")
                .or_else(|| p.strip_prefix("/v1/items/"))
                .and_then(|s| s.strip_suffix("/comments"))
                .unwrap_or("");
            let item_id = percent_decode(trimmed);
            (200, state.list_item_comments(&item_id))
        }
        ("POST", p)
            if (p.starts_with("/api/items/") || p.starts_with("/v1/items/"))
                && p.ends_with("/comments") =>
        {
            let trimmed = p
                .strip_prefix("/api/items/")
                .or_else(|| p.strip_prefix("/v1/items/"))
                .and_then(|s| s.strip_suffix("/comments"))
                .unwrap_or("");
            let item_id = percent_decode(trimmed);
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "comment payload must be an object" }));
            };
            match state.add_item_comment(&item_id, obj) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        // Native Harness Auto-Attach, Installed Harnesses, Open-In & App Status endpoints
        ("GET", "/v1/invite-chat-line") | ("GET", "/api/invite-chat-line") => {
            let port = req
                .query
                .get("port")
                .and_then(|s| s.parse::<u16>().ok())
                .unwrap_or(8765);
            (200, crate::harness_attach::invite_chat_payload(port))
        }
        ("GET", "/v1/harnesses/installed") | ("GET", "/api/harnesses/installed") => {
            let mut body = serde_json::Map::new();
            if let Some(home) = req.query.get("home") {
                body.insert("home".to_string(), Value::String(home.clone()));
            }
            if let Some(path_env) = req.query.get("path_env") {
                body.insert("path_env".to_string(), Value::String(path_env.clone()));
            }
            if let Some(cat) = req.query.get("catalog_path") {
                body.insert("catalog_path".to_string(), Value::String(cat.clone()));
            }
            let resp = crate::harness_attach::dispatch_harness_op(
                "harness_list_installed",
                &Value::Object(body),
            )
            .unwrap_or_else(|| json!({ "ok": false, "error": "installed_harnesses failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                200
            } else {
                400
            };
            (code, resp)
        }
        ("POST", "/v1/harnesses/attach-all") | ("POST", "/api/harnesses/attach-all") => {
            let val = if req.body.is_empty() {
                json!({})
            } else {
                match serde_json::from_slice::<Value>(&req.body) {
                    Ok(v) => v,
                    Err(_) => return (400, json!({ "ok": false, "error": "invalid JSON body" })),
                }
            };
            let resp = crate::harness_attach::dispatch_harness_op("harness_attach_all", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "attach_all failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                200
            } else {
                400
            };
            (code, resp)
        }
        ("POST", "/v1/harnesses/open-in") | ("POST", "/api/harnesses/open-in") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::harness_attach::dispatch_harness_op("harness_open_actor_in", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "open_in failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                200
            } else {
                400
            };
            (code, resp)
        }
        ("GET", "/v1/app-status") | ("GET", "/api/app-status") => {
            let mut body = serde_json::Map::new();
            if let Some(home) = req.query.get("home") {
                body.insert("home".to_string(), Value::String(home.clone()));
            }
            if let Some(now) = req.query.get("now").and_then(|s| s.parse::<f64>().ok()) {
                body.insert("now".to_string(), json!(now));
            }
            let resp = crate::app_status::dispatch_app_status_op(
                "app_status_check",
                &Value::Object(body),
            )
            .unwrap_or_else(|| json!({ "ok": false, "error": "app_status failed" }));
            (200, resp)
        }
        ("GET", "/v1/wake/routes") | ("GET", "/api/wake/routes") => {
            let mut body = serde_json::Map::new();
            if let Some(cat) = req.query.get("catalog_path") {
                body.insert("catalog_path".to_string(), Value::String(cat.clone()));
            }
            let resp = crate::wake::dispatch_wake_op("wake_all_routes", &Value::Object(body))
                .unwrap_or_else(|| json!({ "ok": false, "error": "wake_routes failed" }));
            (200, resp)
        }
        ("GET", "/v1/wake/harnesses") | ("GET", "/api/wake/harnesses") => {
            let mut body = serde_json::Map::new();
            if let Some(cat) = req.query.get("catalog_path") {
                body.insert("catalog_path".to_string(), Value::String(cat.clone()));
            }
            let resp = crate::wake::dispatch_wake_op(
                "wake_list_harness_dispatch_specs",
                &Value::Object(body),
            )
            .unwrap_or_else(|| json!({ "ok": false, "error": "wake_harnesses failed" }));
            (200, resp)
        }
        ("GET", "/v1/platform") | ("GET", "/api/platform") => {
            let mut body = serde_json::Map::new();
            if let Some(plat) = req.query.get("platform") {
                body.insert("platform".to_string(), Value::String(plat.clone()));
            }
            let resp = crate::platform::dispatch_platform_op(
                "cli_platform_adapter",
                &Value::Object(body),
            )
            .unwrap_or_else(|| json!({ "ok": false, "error": "platform failed" }));
            (200, resp)
        }
        ("GET", "/v1/targeted-actors") | ("GET", "/api/targeted-actors") => {
            (200, state.get_targeted_actors())
        }
        ("POST", "/v1/targeted-actors") | ("POST", "/api/targeted-actors") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.set_targeted_actors(&map) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/doctor/fixes") | ("POST", "/api/doctor/fixes") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::doctor::dispatch_doctor_op("doctor_fixes", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "doctor_fixes failed" }));
            (200, resp)
        }
        ("POST", "/v1/doctor/serve-notes") | ("POST", "/api/doctor/serve-notes") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::doctor::dispatch_doctor_op("doctor_serve_notes", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "doctor_serve_notes failed" }));
            (200, resp)
        }
        ("GET", "/v1/actor-filter") | ("GET", "/api/actor-filter") => {
            (200, state.get_actor_filter())
        }
        ("POST", "/v1/actor-filter") | ("POST", "/api/actor-filter") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            (200, state.set_actor_filter(&map))
        }
        ("POST", "/v1/dispatch/decide") | ("POST", "/api/dispatch/decide") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::flow_dispatch::dispatch_flow_op("flow_decide_dispatch", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "decide_dispatch failed" }));
            (200, resp)
        }
        ("POST", "/v1/surfaces/filter") | ("POST", "/api/surfaces/filter") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::flow_dispatch::dispatch_flow_op("flow_filter_actor_surfaces", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "filter_actor_surfaces failed" }));
            (200, resp)
        }
        ("POST", "/v1/tours/step") | ("POST", "/api/tours/step") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::tours_engine::dispatch_tours_op("tours_step", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "tours_step failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/tours/may-advance") | ("POST", "/api/tours/may-advance") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::tours_engine::dispatch_tours_op("tours_may_advance", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "tours_may_advance failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/tours/find") | ("POST", "/api/tours/find") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::tours_engine::dispatch_tours_op("tours_find", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "tours_find failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/cli/replay") | ("POST", "/api/cli/replay") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::cli_ops::dispatch_cli_op("cli_replay", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "cli_replay failed" }));
            (200, resp)
        }
        ("GET", "/v1/wake/spawns") | ("GET", "/api/wake/spawns") => {
            let include_finished = req
                .query
                .get("include_finished")
                .map(|s| s != "false" && s != "0")
                .unwrap_or(true);
            let resp = crate::wake::dispatch_wake_op(
                "wake_active_spawns",
                &json!({ "include_finished": include_finished }),
            )
            .unwrap_or_else(|| json!({ "ok": false, "error": "wake_active_spawns failed" }));
            (200, resp)
        }
        ("GET", "/v1/harnesses/list") | ("GET", "/api/harnesses/list") => {
            let resp = crate::byo::dispatch_byo_op("byo_list_harnesses", &json!({}))
                .unwrap_or_else(|| json!({ "ok": false, "error": "harnesses_list failed" }));
            (200, resp)
        }
        ("GET", "/v1/byo/providers") | ("GET", "/api/byo/providers") => {
            let resp = crate::byo::dispatch_byo_op("byo_list_providers", &json!({}))
                .unwrap_or_else(|| json!({ "ok": false, "error": "byo_list_providers failed" }));
            (200, resp)
        }
        ("POST", "/v1/capabilities/discover") | ("POST", "/api/capabilities/discover") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::moment_tours::dispatch_moment_tours_op("moment_tours_discover", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "capabilities_discover failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/moment-tours/brief") | ("POST", "/api/moment-tours/brief") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::moment_tours::dispatch_moment_tours_op("moment_tours_brief", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "moment_tour_brief failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/moment-tours/compile") | ("POST", "/api/moment-tours/compile") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::moment_tours::dispatch_moment_tours_op("moment_tours_compile", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "moment_tour_compile failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/profiles/validate") | ("POST", "/api/profiles/validate") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::profiles::dispatch_profile_op("profile_validate", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "profile_validate failed" }));
            (200, resp)
        }
        ("GET", "/v1/profiles/tts-config") | ("GET", "/api/profiles/tts-config") => {
            let mut body = serde_json::Map::new();
            if let Some(eng) = req.query.get("engine_id") {
                body.insert("engine_id".to_string(), Value::String(eng.clone()));
            }
            let resp = crate::profiles::dispatch_profile_op("profile_tts_config", &Value::Object(body))
                .unwrap_or_else(|| json!({ "ok": false, "error": "profile_tts_config failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/proactive/redact") | ("POST", "/api/proactive/redact") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::proactive::dispatch_proactive_op("proactive_redact", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "proactive_redact failed" }));
            (200, resp)
        }
        ("POST", "/v1/proactive/should-propose") | ("POST", "/api/proactive/should-propose") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::proactive::dispatch_proactive_op("proactive_should_propose", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "proactive_should_propose failed" }));
            (200, resp)
        }
        ("POST", "/v1/proactive/propose") | ("POST", "/api/proactive/propose") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::proactive::dispatch_proactive_op("proactive_propose_next_step", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "proactive_propose_next_step failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("GET", "/v1/profiles") | ("GET", "/api/profiles") => (200, state.profiles_list_stateful()),
        ("POST", "/v1/profiles") | ("POST", "/api/profiles") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.profile_stateful_op("create", &map, None) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/profiles/select") | ("POST", "/api/profiles/select") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.profile_stateful_op("select", &map, None) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/profiles/rename") | ("POST", "/api/profiles/rename") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.profile_stateful_op("rename", &map, None) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/v1/voice-gate") | ("GET", "/api/voice-gate") => (200, state.get_voice_gate()),
        ("POST", "/v1/voice-gate") | ("POST", "/api/voice-gate") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.set_voice_gate(&map) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/v1/byo/models") | ("GET", "/api/byo/models") => {
            match state.byo_models_stateful_op("list", &serde_json::Map::new()) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/byo/models") | ("POST", "/api/byo/models") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.byo_models_stateful_op("save", &map) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("DELETE", "/v1/byo/models") | ("DELETE", "/api/byo/models") => {
            let mut map = serde_json::Map::new();
            if let Ok(Value::Object(body_map)) = serde_json::from_slice::<Value>(&req.body) {
                map = body_map;
            } else if let Some(id) = req.query.get("id") {
                map.insert("id".to_string(), Value::String(id.clone()));
            }
            match state.byo_models_stateful_op("remove", &map) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/moment-tours/publish") | ("POST", "/api/moment-tours/publish") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.moment_tour_publish_stateful(&map) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/tours/action") | ("POST", "/api/tours/action") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.tour_stateful_op(&map) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/mcp/validate-token") | ("POST", "/api/mcp/validate-token") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::mcp_ops::dispatch_mcp_op("mcp_validate_token", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "mcp_validate_token failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/mcp/format-point") | ("POST", "/api/mcp/format-point") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::mcp_ops::dispatch_mcp_op("mcp_format_point", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "mcp_format_point failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/wake/seeds/terms") | ("POST", "/api/wake/seeds/terms") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::wake_seeds::dispatch_wake_seeds_op("wake_seeds_terms", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "wake_seeds_terms failed" }));
            (200, resp)
        }
        ("POST", "/v1/wake/seeds") | ("POST", "/api/wake/seeds") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::wake_seeds::dispatch_wake_seeds_op("wake_seeds_block", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "wake_seeds_block failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/hub/classify-op") | ("POST", "/api/hub/classify-op") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::hub_control::dispatch_hub_control_op("hub_classify_control_op", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "hub_classify_control_op failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/hub/task-id-block") | ("POST", "/api/hub/task-id-block") => {
            let resp = crate::hub_control::dispatch_hub_control_op("hub_next_task_id_block", &json!({}))
                .unwrap_or_else(|| json!({ "ok": false, "error": "hub_next_task_id_block failed" }));
            (200, resp)
        }
        ("POST", "/v1/cli/doctor-report") | ("POST", "/api/cli/doctor-report") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::cli_ops::dispatch_cli_op("cli_render_doctor_report", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "cli_render_doctor_report failed" }));
            (200, resp)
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
        | (_, "/api/desk/send")
        | (_, "/v1/desk/stream")
        | (_, "/api/desk/stream")
        | (_, "/api/layers")
        | (_, "/v1/layers")
        | (_, "/api/links")
        | (_, "/v1/links")
        | (_, "/api/speech-focus")
        | (_, "/v1/speech-focus")
        | (_, "/api/captions")
        | (_, "/v1/captions")
        | (_, "/api/flows/pr-diff-parse")
        | (_, "/v1/flows/pr-diff-parse")
        | (_, "/v1/space-layers/filter")
        | (_, "/v1/space-layers/algebra")
        | (_, "/v1/space-layers/merge")
        | (_, "/v1/space-layers/member")
        | (_, "/v1/space-layers/cursors")
        | (_, "/v1/space-layers/lead-mode")
        | (_, "/v1/invite-chat-line")
        | (_, "/api/invite-chat-line")
        | (_, "/v1/harnesses/installed")
        | (_, "/api/harnesses/installed")
        | (_, "/v1/harnesses/attach-all")
        | (_, "/api/harnesses/attach-all")
        | (_, "/v1/harnesses/open-in")
        | (_, "/api/harnesses/open-in")
        | (_, "/v1/app-status")
        | (_, "/api/app-status")
        | (_, "/v1/wake/routes")
        | (_, "/api/wake/routes")
        | (_, "/v1/wake/harnesses")
        | (_, "/api/wake/harnesses")
        | (_, "/v1/platform")
        | (_, "/api/platform")
        | (_, "/v1/targeted-actors")
        | (_, "/api/targeted-actors")
        | (_, "/v1/doctor/fixes")
        | (_, "/api/doctor/fixes")
        | (_, "/v1/doctor/serve-notes")
        | (_, "/api/doctor/serve-notes")
        | (_, "/v1/actor-filter")
        | (_, "/api/actor-filter")
        | (_, "/v1/dispatch/decide")
        | (_, "/api/dispatch/decide")
        | (_, "/v1/surfaces/filter")
        | (_, "/api/surfaces/filter")
        | (_, "/v1/tours/step")
        | (_, "/api/tours/step")
        | (_, "/v1/tours/may-advance")
        | (_, "/api/tours/may-advance")
        | (_, "/v1/tours/find")
        | (_, "/api/tours/find")
        | (_, "/v1/cli/replay")
        | (_, "/api/cli/replay")
        | (_, "/v1/wake/spawns")
        | (_, "/api/wake/spawns")
        | (_, "/v1/harnesses/list")
        | (_, "/api/harnesses/list")
        | (_, "/v1/byo/providers")
        | (_, "/api/byo/providers")
        | (_, "/v1/capabilities/discover")
        | (_, "/api/capabilities/discover")
        | (_, "/v1/moment-tours/brief")
        | (_, "/api/moment-tours/brief")
        | (_, "/v1/moment-tours/compile")
        | (_, "/api/moment-tours/compile")
        | (_, "/v1/profiles/validate")
        | (_, "/api/profiles/validate")
        | (_, "/v1/profiles/tts-config")
        | (_, "/api/profiles/tts-config")
        | (_, "/v1/proactive/redact")
        | (_, "/api/proactive/redact")
        | (_, "/v1/proactive/should-propose")
        | (_, "/api/proactive/should-propose")
        | (_, "/v1/proactive/propose")
        | (_, "/api/proactive/propose")
        | (_, "/v1/profiles")
        | (_, "/api/profiles")
        | (_, "/v1/profiles/select")
        | (_, "/api/profiles/select")
        | (_, "/v1/profiles/rename")
        | (_, "/api/profiles/rename")
        | (_, "/v1/voice-gate")
        | (_, "/api/voice-gate")
        | (_, "/v1/byo/models")
        | (_, "/api/byo/models")
        | (_, "/v1/moment-tours/publish")
        | (_, "/api/moment-tours/publish")
        | (_, "/v1/tours/action")
        | (_, "/api/tours/action")
        | (_, "/v1/mcp/validate-token")
        | (_, "/api/mcp/validate-token")
        | (_, "/v1/mcp/format-point")
        | (_, "/api/mcp/format-point")
        | (_, "/v1/wake/seeds/terms")
        | (_, "/api/wake/seeds/terms")
        | (_, "/v1/wake/seeds")
        | (_, "/api/wake/seeds")
        | (_, "/v1/hub/classify-op")
        | (_, "/api/hub/classify-op")
        | (_, "/v1/hub/task-id-block")
        | (_, "/api/hub/task-id-block")
        | (_, "/v1/cli/doctor-report")
        | (_, "/api/cli/doctor-report") => (
            405,
            json!({ "ok": false, "error": format!("method {} not allowed for {}", req.method, req.path) }),
        ),
        _ => (
            404,
            json!({ "ok": false, "error": format!("not found: {}", req.path) }),
        ),
    }
}
