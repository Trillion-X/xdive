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
        202 => "Accepted",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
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

fn write_custom_raw_response(
    stream: &mut TcpStream,
    resp: &crate::screen_pages::RawHttpResponse,
    is_head: bool,
) {
    let mut header = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nAccess-Control-Allow-Origin: *\r\n",
        resp.status,
        reason_phrase(resp.status),
        resp.content_type,
        resp.body.len()
    );
    for (k, v) in &resp.headers {
        header.push_str(k);
        header.push_str(": ");
        header.push_str(v);
        header.push_str("\r\n");
    }
    header.push_str("Connection: close\r\n\r\n");
    let _ = stream.write_all(header.as_bytes());
    if !is_head {
        let _ = stream.write_all(&resp.body);
    }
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

fn handle_mcp_http_post(state: &Arc<DaemonState>, req: &HttpRequest) -> (u16, Option<Value>) {
    if let Some(expected_tok) = state.config().token.as_deref() {
        let auth_vals: Vec<String> = req
            .headers
            .get("authorization")
            .cloned()
            .into_iter()
            .collect();
        let expected_header = format!("Bearer {expected_tok}");
        if !crate::mcp_ops::check_bearer_auth(&auth_vals, &expected_header) {
            return (
                401,
                Some(json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": { "code": -32001, "message": "Unauthorized" },
                })),
            );
        }
    }
    let msg: Value = match serde_json::from_slice(&req.body) {
        Ok(v) => v,
        Err(e) => {
            return (
                400,
                Some(json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": { "code": -32700, "message": format!("Parse error: {e}") },
                })),
            );
        }
    };
    let mcp_cfg = crate::mcp_stdio::McpStdioConfig {
        socket_path: state.socket_path().to_path_buf(),
        token: state.config().token.clone(),
        client_id: format!(
            "mcp_http_{:x}_{}",
            crate::state::now_epoch_ms(),
            std::process::id()
        ),
        hold_present: false,
        voice: std::env::var("XDIVE_VOICE")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty()),
        where_map: json!({}),
    };
    let mut ctx = crate::mcp_stdio::McpSessionContext::new(mcp_cfg);
    match crate::mcp_stdio::handle_jsonrpc_message(&msg, &mut ctx) {
        Some(resp) => (200, Some(resp)),
        None => (202, None),
    }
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

    // Native Level 1 / Level 2 / Level 3 Tool Pages (`/pages/tool:*`, `/pages/level3/*`)
    // and raw shared HTML / PDF export downloads (`/shared/{token}`, `/api/exports/pdf/{id}`)
    if matches!(req.method.as_str(), "GET" | "HEAD") {
        let origin = req
            .headers
            .get("host")
            .map(|h| format!("http://{h}"))
            .unwrap_or_else(|| state.http_url());
        if let Some(raw_resp) =
            crate::screen_pages::try_serve_page(&state, &req.path, &req.raw_target, &origin)
        {
            write_custom_raw_response(&mut stream, &raw_resp, req.method == "HEAD");
            return;
        }
        if let Some(raw_resp) =
            crate::screen_audio_share::try_serve_raw_audio_share(&state, &req.path)
        {
            write_custom_raw_response(&mut stream, &raw_resp, req.method == "HEAD");
            return;
        }
        if let Some((status, ctype, bytes)) =
            crate::stickers_media::try_serve_sticker_asset(&state, &req.path)
        {
            if req.method == "HEAD" {
                let header = format!(
                    "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: public, max-age=86400\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n",
                    status,
                    if status == 200 { "OK" } else { "Not Found" },
                    ctype,
                    bytes.len()
                );
                let _ = stream.write_all(header.as_bytes());
                let _ = stream.flush();
                return;
            }
            let header = format!(
                "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: public, max-age=86400\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n",
                status,
                if status == 200 { "OK" } else { "Not Found" },
                ctype,
                bytes.len()
            );
            let _ = stream.write_all(header.as_bytes());
            let _ = stream.write_all(&bytes);
            let _ = stream.flush();
            return;
        }
        if req.path == "/api/devices/qr" || req.path == "/v1/devices/qr" {
            let raw_q = req
                .raw_target
                .split_once('?')
                .map(|(_, q)| q)
                .unwrap_or("");
            let raw_resp = crate::device_sync::handle_get_devices_qr(&state, raw_q);
            write_custom_raw_response(&mut stream, &raw_resp, req.method == "HEAD");
            return;
        }
    }

    if req.method == "POST" && req.path == "/mcp" {
        let (status, maybe_payload) = handle_mcp_http_post(&state, &req);
        match maybe_payload {
            Some(payload) => write_json_response(&mut stream, status, &payload),
            None => write_raw_response(&mut stream, status, "application/json; charset=utf-8", b""),
        }
        return;
    }

    let (status, payload) = route_http(&state, &req);
    write_json_response(&mut stream, status, &payload);
}

fn route_http(state: &Arc<DaemonState>, req: &HttpRequest) -> (u16, Value) {
    match (req.method.as_str(), req.path.as_str()) {
        ("GET", "/health") => (200, state.health_payload()),
        ("GET", "/status") => (200, state.status_payload()),
        ("GET", "/metrics") => (200, state.metrics_payload()),
        ("GET", "/api/state") => (200, state.http_state_snapshot()),
        ("GET", "/v1/coordinator") | ("GET", "/api/coordinator") => (200, state.coordinator_status()),
        ("POST", "/v1/coordinator") | ("POST", "/api/coordinator") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "coordinator config must be an object" }));
            };
            (200, state.update_coordinator(obj))
        }
        ("GET", "/v1/coordinator/turns") | ("GET", "/api/coordinator/turns") => {
            (200, state.coordinator_runtime().active_turns_payload())
        }
        ("GET", "/v1/coordinator/tools") | ("GET", "/api/coordinator/tools") => {
            (200, state.coordinator_runtime().catalog_summary_payload())
        }
        ("GET", "/v1/coordinator/events") | ("GET", "/api/coordinator/events") => {
            let after_seq = req
                .query
                .get("after_seq")
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0);
            let turn_id = req.query.get("turn_id").map(String::as_str);
            (
                200,
                state
                    .coordinator_runtime()
                    .events_after_payload(after_seq, turn_id),
            )
        }
        ("GET", "/v1/context") | ("GET", "/api/context") => {
            (200, state.coordinator_runtime().context_status_payload())
        }
        ("POST", "/v1/context/refresh") | ("POST", "/api/context/refresh") => {
            let _ = state.coordinator_runtime().refresh_context();
            (200, state.coordinator_runtime().context_status_payload())
        }
        ("POST", "/v1/context/mount") | ("POST", "/api/context/mount") => {
            let Ok(spec) = serde_json::from_slice::<
                coordinate_tools_and_turns::mount_system_context_by_pointer::UserMountSpec,
            >(&req.body) else {
                return (
                    400,
                    json!({ "ok": false, "error": "invalid UserMountSpec JSON body (requires id and path)" }),
                );
            };
            (200, state.coordinator_runtime().mount_user_pointer(spec))
        }
        ("GET", "/v1/coordinator/instructions") | ("GET", "/api/coordinator/instructions") => {
            match crate::instructions::op_get(&state.data_dir_resolved()) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("PUT", "/v1/coordinator/instructions")
        | ("PUT", "/api/coordinator/instructions")
        | ("POST", "/v1/coordinator/instructions")
        | ("POST", "/api/coordinator/instructions") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (
                    400,
                    json!({ "ok": false, "error": "coordinator instructions payload must be an object with content string" }),
                );
            };
            match crate::instructions::op_set(&state.data_dir_resolved(), obj) {
                Ok(v) => {
                    let _ = state.coordinator_runtime().refresh_context();
                    (200, v)
                }
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("PATCH", "/v1/coordinator/instructions") | ("PATCH", "/api/coordinator/instructions") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (
                    400,
                    json!({ "ok": false, "error": "coordinator instructions patch must be an object" }),
                );
            };
            match crate::instructions::op_patch(&state.data_dir_resolved(), obj) {
                Ok(v) => {
                    let _ = state.coordinator_runtime().refresh_context();
                    (200, v)
                }
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/v1/actors") | ("GET", "/api/actors") => (200, state.list_actors(None)),
        ("GET", "/v1/wake/status") => (200, state.wake_status(req.query.get("chat").map(|s| s.as_str()))),
        ("GET", "/v1/stickers") | ("GET", "/api/stickers") => (200, state.sticker_catalog()),
        ("GET", "/v1/stickers/search") | ("GET", "/api/stickers/search") => {
            let q = req.query.get("q").map(String::as_str).unwrap_or("");
            let kind = req.query.get("kind").map(String::as_str).unwrap_or("gif");
            let limit = req
                .query
                .get("limit")
                .and_then(|s| s.parse::<usize>().ok())
                .unwrap_or(24);
            (200, crate::stickers_media::search_media(state, q, kind, limit))
        }
        ("GET", "/v1/stickers/trending") | ("GET", "/api/stickers/trending") => {
            let kind = req.query.get("kind").map(String::as_str).unwrap_or("gif");
            let limit = req
                .query
                .get("limit")
                .and_then(|s| s.parse::<usize>().ok())
                .unwrap_or(24);
            (200, crate::stickers_media::trending_media(state, kind, limit))
        }
        ("POST", "/v1/stickers/place-url") | ("POST", "/api/stickers/place-url") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "sticker payload must be an object" }));
            };
            match crate::stickers_media::place_sticker_url(state, obj, "http") {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/v1/placed-items") | ("GET", "/api/placed-items") => {
            let mut filt = serde_json::Map::new();
            for key in ["item_id", "space", "made_by", "kind", "layer", "persistence"] {
                if let Some(v) = req.query.get(key).filter(|s| !s.is_empty()) {
                    filt.insert(key.to_string(), Value::String(v.clone()));
                }
            }
            (200, state.list_placed_items(&filt))
        }
        ("POST", "/v1/placed-items") | ("POST", "/api/placed-items") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "placed item payload must be an object" }));
            };
            let req_kind = obj
                .get("item_kind")
                .or_else(|| obj.get("kind"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if req_kind.eq_ignore_ascii_case("sticker") {
                match state.place_sticker(obj, "http") {
                    Ok(v) => (200, v),
                    Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
                }
            } else {
                match state.put_placed_item(obj, "http") {
                    Ok(v) => {
                        if let Some(placed) = v.get("placed") {
                            let board_item = DaemonState::placed_item_to_board_event(placed);
                            state.broadcast_ws(&json!({ "type": "item:put", "item": board_item }));
                        }
                        (200, v)
                    }
                    Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
                }
            }
        }
        ("DELETE", "/v1/placed-items") | ("DELETE", "/api/placed-items") => {
            let mut filt = serde_json::from_slice::<Value>(&req.body)
                .ok()
                .and_then(|v| v.as_object().cloned())
                .unwrap_or_default();
            for key in ["item_id", "space", "made_by", "kind", "layer", "persistence"] {
                if !filt.contains_key(key) {
                    if let Some(v) = req.query.get(key).filter(|s| !s.is_empty()) {
                        filt.insert(key.to_string(), Value::String(v.clone()));
                    }
                }
            }
            let single_id = filt
                .get("item_id")
                .and_then(|v| v.as_str())
                .map(String::from);
            let res = state.clear_placed_items(&filt);
            if let Some(id) = single_id {
                if res.get("removed").and_then(|v| v.as_u64()).unwrap_or(0) > 0 {
                    state.broadcast_ws(&json!({ "type": "item:remove", "id": id }));
                }
            } else {
                state.broadcast_ws(&json!({ "type": "items:cleared", "result": res }));
            }
            (200, res)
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
                Ok(mut v) => {
                    let allow_dispatch = obj
                        .get("dispatch_coordinator")
                        .and_then(|b| b.as_bool())
                        .unwrap_or(true);
                    let speak_override = obj.get("speak").and_then(|b| b.as_bool());
                    let dispatched = if allow_dispatch {
                        v.get("event")
                            .map(|ev| state.dispatch_coordinator_for_desk_event(ev, Vec::new(), speak_override))
                            .unwrap_or(false)
                    } else {
                        false
                    };
                    if let Some(map) = v.as_object_mut() {
                        map.insert("coordinator_dispatched".to_string(), Value::Bool(dispatched));
                    }
                    (200, v)
                }
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("DELETE", "/v1/desk/events") | ("DELETE", "/api/desk/events") => {
            (200, state.clear_desk_events())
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
                Ok(mut v) => {
                    let allow_dispatch = obj
                        .get("dispatch_coordinator")
                        .and_then(|b| b.as_bool())
                        .unwrap_or(true);
                    let speak_override = obj.get("speak").and_then(|b| b.as_bool());
                    let targets: Vec<String> = v
                        .get("target_actor_ids")
                        .and_then(|a| a.as_array())
                        .map(|arr| {
                            arr.iter()
                                .filter_map(|x| x.as_str().map(String::from))
                                .collect()
                        })
                        .unwrap_or_default();
                    let dispatched = if allow_dispatch {
                        v.get("event")
                            .map(|ev| state.dispatch_coordinator_for_desk_event(ev, targets, speak_override))
                            .unwrap_or(false)
                    } else {
                        false
                    };
                    if let Some(map) = v.as_object_mut() {
                        map.insert("coordinator_dispatched".to_string(), Value::Bool(dispatched));
                    }
                    (200, v)
                }
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/decisions") | ("GET", "/v1/decisions") => {
            let status_filter = req.query.get("status").map(|s| s.as_str());
            (200, state.list_decisions(status_filter))
        }
        ("DELETE", "/api/decisions") | ("DELETE", "/v1/decisions") => {
            (200, state.clear_decisions())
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
                .or_else(|| obj.get("choice"))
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
        ("POST", p)
            if (p.starts_with("/api/decisions/") || p.starts_with("/v1/decisions/"))
                && p.ends_with("/respond") =>
        {
            let trimmed = p
                .strip_prefix("/api/decisions/")
                .or_else(|| p.strip_prefix("/v1/decisions/"))
                .and_then(|s| s.strip_suffix("/respond"))
                .unwrap_or("");
            let decision_id = percent_decode(trimmed);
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
            let choice_id = obj
                .get("choice_id")
                .or_else(|| obj.get("choice"))
                .or_else(|| obj.get("decision"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let modality = obj.get("modality").and_then(|v| v.as_str());
            let actor = obj.get("actor").and_then(|v| v.as_str());
            let metadata = obj.get("metadata").cloned();
            match state.decision_respond(
                &decision_id,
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
        ("DELETE", p) if p.starts_with("/api/decisions/") || p.starts_with("/v1/decisions/") => {
            let raw_id = p
                .strip_prefix("/api/decisions/")
                .or_else(|| p.strip_prefix("/v1/decisions/"))
                .unwrap_or("");
            let decision_id = percent_decode(raw_id);
            match state.delete_decision(&decision_id) {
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
        ("GET", "/v1/voice-stack") | ("GET", "/api/voice-stack") => {
            (200, state.voice_runtime().voice_stack_status())
        }
        ("POST", "/v1/voice-stack") | ("POST", "/api/voice-stack") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.configure_voice_stack(&map) {
                Ok(v) => (200, v),
                Err(msg) => (400, json!({ "ok": false, "error": msg })),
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
        ("POST", "/mcp") => {
            let (status, maybe_payload) = handle_mcp_http_post(state, req);
            (status, maybe_payload.unwrap_or_else(|| json!({})))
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
        // Native Wave A Screen-Layer Modules (Items, Marks, Drafts, RFC 6902 Patches, Safety/A11y, Audio/Share, Open-DATA Flows)
        ("POST", "/api/marks") | ("POST", "/v1/marks") => {
            crate::screen_items_ops::handle_post_marks(state, &req.body)
        }
        ("POST", "/api/marks/handwriting-to-text") | ("POST", "/v1/marks/handwriting-to-text") => {
            crate::screen_items_ops::handle_handwriting_to_text(state, &req.body)
        }
        ("POST", "/api/burst") | ("POST", "/v1/burst") => {
            crate::screen_items_ops::handle_global_burst(state, &req.body)
        }
        (_, "/api/items") | (_, "/v1/items") => {
            crate::screen_items_ops::handle_items_collection(state, &req.method, &req.query, &req.body)
        }
        (_, p) if p.starts_with("/api/items/") || p.starts_with("/v1/items/") => {
            let sub = p
                .strip_prefix("/api/items/")
                .or_else(|| p.strip_prefix("/v1/items/"))
                .unwrap_or("");
            let decoded = percent_decode(sub);
            match crate::screen_items_ops::dispatch_items_route(
                state,
                &req.method,
                &decoded,
                &req.query,
                &req.body,
            ) {
                Some(res) => res,
                None => (
                    405,
                    json!({ "ok": false, "error": format!("method {} not allowed for {}", req.method, req.path) }),
                ),
            }
        }
        ("POST", "/api/screens/patch") | ("POST", "/v1/screens/patch") => {
            crate::screen_drafts::handle_screens_patch(state, &req.body)
        }
        ("POST", "/api/screens/revert") | ("POST", "/v1/screens/revert") => {
            crate::screen_drafts::handle_screens_revert(state, &req.body)
        }
        ("POST", "/api/undo-by-actor") | ("POST", "/v1/undo-by-actor") => {
            crate::screen_drafts::handle_undo_by_actor(state, &req.body)
        }
        ("POST", "/api/redo-by-actor") | ("POST", "/v1/redo-by-actor") => {
            crate::screen_drafts::handle_redo_by_actor(state, &req.body)
        }
        (_, p) if p.starts_with("/api/drafts/") || p.starts_with("/v1/drafts/") => {
            let sub = p
                .strip_prefix("/api/drafts/")
                .or_else(|| p.strip_prefix("/v1/drafts/"))
                .unwrap_or("");
            let decoded = percent_decode(sub);
            match crate::screen_drafts::dispatch_drafts_route(state, &req.method, &decoded, &req.body) {
                Some(res) => res,
                None => (
                    405,
                    json!({ "ok": false, "error": format!("method {} not allowed for {}", req.method, req.path) }),
                ),
            }
        }
        ("POST", p)
            if (p.starts_with("/api/jobs/") || p.starts_with("/v1/jobs/"))
                && p.ends_with("/finish") =>
        {
            let jid = p
                .strip_prefix("/api/jobs/")
                .or_else(|| p.strip_prefix("/v1/jobs/"))
                .and_then(|s| s.strip_suffix("/finish"))
                .unwrap_or("");
            crate::screen_drafts::handle_job_finish(state, &percent_decode(jid), &req.body)
        }
        (_, p)
            if p.starts_with("/v1/coordinator/turns/")
                || p.starts_with("/api/coordinator/turns/") =>
        {
            let rest = p
                .strip_prefix("/v1/coordinator/turns/")
                .or_else(|| p.strip_prefix("/api/coordinator/turns/"))
                .unwrap_or("");
            let decoded = percent_decode(rest);
            let (turn_id, subpath) = match decoded.rsplit_once('/') {
                Some((tid, sub)) if !tid.is_empty() && !sub.is_empty() => (tid, Some(sub)),
                _ => (decoded.as_str(), None),
            };
            match (req.method.as_str(), subpath) {
                ("GET", Some("events")) => {
                    let after_seq = req
                        .query
                        .get("after_seq")
                        .and_then(|s| s.parse::<u64>().ok())
                        .unwrap_or(0);
                    (
                        200,
                        state
                            .coordinator_runtime()
                            .events_after_payload(after_seq, Some(turn_id)),
                    )
                }
                ("POST", Some("cancel")) => {
                    let reason = serde_json::from_slice::<Value>(&req.body)
                        .ok()
                        .and_then(|v| v.get("reason").and_then(|r| r.as_str()).map(String::from))
                        .unwrap_or_else(|| "user_stop".to_string());
                    let cancelled = state.coordinator_runtime().cancel_turn(turn_id, &reason);
                    (
                        200,
                        json!({
                            "ok": true,
                            "turn_id": turn_id,
                            "cancelled": cancelled,
                            "reason": reason,
                        }),
                    )
                }
                ("POST", Some("steer")) => {
                    let text = serde_json::from_slice::<Value>(&req.body)
                        .ok()
                        .and_then(|v| {
                            v.get("text")
                                .or_else(|| v.get("message"))
                                .and_then(|s| s.as_str())
                                .map(String::from)
                        })
                        .unwrap_or_default();
                    if text.trim().is_empty() {
                        (400, json!({ "ok": false, "error": "steer requires non-empty text" }))
                    } else {
                        let queued = state.coordinator_runtime().steer_turn(turn_id, &text);
                        (
                            200,
                            json!({
                                "ok": true,
                                "turn_id": turn_id,
                                "queued": queued,
                            }),
                        )
                    }
                }
                _ => (
                    405,
                    json!({ "ok": false, "error": format!("method {} not allowed for {}", req.method, req.path) }),
                ),
            }
        }
        ("GET", "/api/flows") | ("GET", "/v1/flows") => {
            crate::flow_engine::list_flows_http(state)
        }
        (_, p) if p.starts_with("/api/flows/") || p.starts_with("/v1/flows/") => {
            let rest = p
                .strip_prefix("/api/flows/")
                .or_else(|| p.strip_prefix("/v1/flows/"))
                .unwrap_or("");
            let decoded = percent_decode(rest);
            let (flow_id, subpath) = match decoded.split_once('/') {
                Some((fid, sub)) if !sub.is_empty() => (fid, Some(sub)),
                Some((fid, _)) => (fid, None),
                None => (decoded.as_str(), None),
            };
            let body_val = if req.body.is_empty() {
                json!({})
            } else {
                match serde_json::from_slice::<Value>(&req.body) {
                    Ok(v) => v,
                    Err(_) => return (400, json!({ "ok": false, "error": "invalid JSON body" })),
                }
            };
            crate::flow_engine::dispatch_flow_http(state, &req.method, flow_id, subpath, &body_val)
        }
        (_, "/health")
        | (_, "/status")
        | (_, "/metrics")
        | (_, "/api/state")
        | (_, "/v1/coordinator")
        | (_, "/api/coordinator")
        | (_, "/v1/context")
        | (_, "/api/context")
        | (_, "/v1/context/refresh")
        | (_, "/api/context/refresh")
        | (_, "/v1/context/mount")
        | (_, "/api/context/mount")
        | (_, "/v1/coordinator/instructions")
        | (_, "/api/coordinator/instructions")
        | (_, "/v1/actors")
        | (_, "/v1/placed-items")
        | (_, "/api/placed-items")
        | (_, "/v1/stickers")
        | (_, "/api/stickers")
        | (_, "/v1/stickers/search")
        | (_, "/api/stickers/search")
        | (_, "/v1/stickers/trending")
        | (_, "/api/stickers/trending")
        | (_, "/v1/stickers/place-url")
        | (_, "/api/stickers/place-url")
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
        | (_, "/v1/voice-stack")
        | (_, "/api/voice-stack")
        | (_, "/v1/byo/models")
        | (_, "/api/byo/models")
        | (_, "/v1/moment-tours/publish")
        | (_, "/api/moment-tours/publish")
        | (_, "/v1/tours/action")
        | (_, "/api/tours/action")
        | (_, "/mcp")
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
        ("POST", "/v1/tours/tutor/event") | ("POST", "/api/tours/tutor/event") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::tours_engine::dispatch_tours_op("tours_tutor_event", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "tours_tutor_event failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/v1/tours/tutor/guard") | ("POST", "/api/tours/tutor/guard") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::tours_engine::dispatch_tours_op("tours_tutor_guard", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "tours_tutor_guard failed" }));
            (200, resp)
        }
        ("GET", "/v1/moment-tours/tutor/preset") | ("GET", "/api/moment-tours/tutor/preset") => {
            let resp = crate::moment_tours::dispatch_moment_tours_op("moment_tours_tutor_preset", &json!({}))
                .unwrap_or_else(|| json!({ "ok": false, "error": "moment_tours_tutor_preset failed" }));
            (200, resp)
        }
        ("POST", "/v1/moment-tours/tutor/compile") | ("POST", "/api/moment-tours/tutor/compile") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::moment_tours::dispatch_moment_tours_op("moment_tours_tutor_compile", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "moment_tours_tutor_compile failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("GET", "/api/devices/sync") | ("GET", "/v1/devices/sync") => {
            let raw_q = req.raw_target.split_once('?').map(|(_, q)| q).unwrap_or("");
            crate::device_sync::handle_get_devices_sync(state.device_sync(), state, raw_q)
        }
        ("POST", "/api/devices/sync") | ("POST", "/v1/devices/sync") => {
            crate::device_sync::handle_post_devices_sync(state.device_sync(), state, &req.body)
        }
        ("POST", "/api/devices/watch-haptic") | ("POST", "/v1/devices/watch-haptic") => {
            crate::device_sync::handle_post_devices_watch_haptic(state.device_sync(), state, &req.body)
        }
        ("POST", "/api/devices/iphone-mirror") | ("POST", "/v1/devices/iphone-mirror") => {
            crate::device_sync::handle_post_devices_iphone_mirror(state.device_sync(), state, &req.body)
        }
        ("GET", "/api/devices/attention") | ("GET", "/v1/devices/attention") => {
            crate::device_sync::handle_get_devices_attention(state.device_sync())
        }
        ("POST", "/api/devices/attention") | ("POST", "/v1/devices/attention") => {
            crate::device_sync::handle_post_devices_attention(state.device_sync(), state, &req.body)
        }
        ("POST", "/api/devices/route") | ("POST", "/v1/devices/route") => {
            crate::device_sync::handle_post_devices_route(state.device_sync(), &req.body)
        }
        ("GET", "/api/devices/reply-follow") | ("GET", "/v1/devices/reply-follow") => {
            crate::device_sync::handle_get_devices_reply_follow(state.device_sync())
        }
        ("POST", "/api/devices/reply-follow") | ("POST", "/v1/devices/reply-follow") => {
            crate::device_sync::handle_post_devices_reply_follow(state.device_sync(), &req.body)
        }
        _ => {
            if let Some(res) = crate::screen_safety_a11y::dispatch_safety_a11y_route(
                state,
                &req.method,
                &req.path,
                &req.query,
                &req.body,
            ) {
                return res;
            }
            if let Some(res) = crate::screen_audio_share::dispatch_audio_share_route(
                state,
                &req.method,
                &req.path,
                &req.body,
            ) {
                return res;
            }
            if let Some(res) = crate::routines::dispatch_routines_http(
                &req.method,
                &req.path,
                &req.query,
                &req.body,
            ) {
                return res;
            }
            (
                404,
                json!({ "ok": false, "error": format!("not found: {}", req.path) }),
            )
        }
    }
}

#[cfg(test)]
mod context_http_tests {
    use super::*;
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicU64, Ordering};

    static HTTP_TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    fn make_req(method: &str, path: &str, body: Vec<u8>) -> HttpRequest {
        HttpRequest {
            method: method.to_string(),
            raw_target: path.to_string(),
            path: path.to_string(),
            query: HashMap::new(),
            headers: HashMap::new(),
            body,
        }
    }

    #[test]
    fn http_v1_context_and_coordinator_instructions_get_put_utf8_safe_and_refresh_prefix() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "xdive-http-ctx-{}-{seq}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::DaemonConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        let state = Arc::new(DaemonState::new(cfg));

        // 1. GET /v1/context returns initial Decide-Once status payload
        let (code, ctx0) = route_http(&state, &make_req("GET", "/v1/context", Vec::new()));
        assert_eq!(code, 200);
        assert_eq!(ctx0["ok"], true);
        let gen0 = ctx0["generation"].as_u64().unwrap_or(0);

        // 2. PUT /v1/coordinator/instructions with rich multi-byte UTF-8 (`—`, `ö`, emoji) > 400 bytes
        let long_utf8 = format!(
            "- Keep replies concise — zero filler 🦀.\n- Handle Unicode safely (über, naïve, 日本語): {}\n",
            "café—🚀 ".repeat(80)
        );
        let put_body = serde_json::to_vec(&json!({ "content": long_utf8 })).unwrap();
        let (put_code, put_resp) = route_http(
            &state,
            &make_req("PUT", "/v1/coordinator/instructions", put_body),
        );
        assert_eq!(put_code, 200);
        assert_eq!(put_resp["ok"], true);

        // 3. GET /v1/coordinator/instructions reads back exact UTF-8 rules
        let (get_code, get_resp) = route_http(
            &state,
            &make_req("GET", "/v1/coordinator/instructions", Vec::new()),
        );
        assert_eq!(get_code, 200);
        assert_eq!(get_resp["ok"], true);
        assert!(get_resp["content"]
            .as_str()
            .unwrap_or("")
            .contains("zero filler 🦀"));

        // 4. GET /v1/context reflects monotonic generation bump + mounted standing rules!
        let (code2, ctx1) = route_http(&state, &make_req("GET", "/v1/context", Vec::new()));
        assert_eq!(code2, 200);
        assert!(
            ctx1["generation"].as_u64().unwrap_or(0) > gen0,
            "PUT /v1/coordinator/instructions must Decide-Once refresh CompiledPrefix generation"
        );
        let zone0 = state
            .coordinator_runtime()
            .harness()
            .compiled_tier0_prefix("Coordinator");
        assert!(zone0.contains("zero filler 🦀"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    fn raw_http_call(
        addr: SocketAddr,
        method: &str,
        path: &str,
        extra_headers: &[(&str, &str)],
        body: &str,
    ) -> (u16, String, String) {
        let mut s = TcpStream::connect(addr).expect("connect daemon http");
        let _ = s.set_read_timeout(Some(Duration::from_secs(5)));
        let _ = s.set_write_timeout(Some(Duration::from_secs(5)));
        let mut hdrs = format!(
            "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n",
            body.len()
        );
        for (k, v) in extra_headers {
            hdrs.push_str(&format!("{k}: {v}\r\n"));
        }
        hdrs.push_str("\r\n");
        s.write_all(hdrs.as_bytes()).unwrap();
        if !body.is_empty() {
            s.write_all(body.as_bytes()).unwrap();
        }
        s.flush().unwrap();
        let mut raw = String::new();
        s.read_to_string(&mut raw).unwrap();
        let (head, resp_body) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
        let status_line = head.lines().next().unwrap_or("");
        let code: u16 = status_line
            .split_whitespace()
            .nth(1)
            .and_then(|c| c.parse().ok())
            .unwrap_or(0);
        (code, head.to_string(), resp_body.to_string())
    }

    #[test]
    fn http_post_mcp_streamable_handles_init_notify_list_and_call() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xm-{}-{seq}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::DaemonConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        let mut handle = crate::DaemonHandle::start(cfg).expect("start daemon");
        let addr = handle.http_addr();

        // 1. OPTIONS /mcp returns 204 CORS preflight
        let (opt_code, opt_head, _) = raw_http_call(addr, "OPTIONS", "/mcp", &[], "");
        assert_eq!(opt_code, 204);
        assert!(opt_head.to_ascii_lowercase().contains("access-control-allow-methods:"));

        // 2. GET /mcp returns 405 Method Not Allowed
        let (get_code, _, _) = raw_http_call(addr, "GET", "/mcp", &[], "");
        assert_eq!(get_code, 405);

        // 3. Invalid JSON returns 400 with JSON-RPC -32700 parse error
        let (bad_code, _, bad_body) = raw_http_call(addr, "POST", "/mcp", &[], "{not-json");
        assert_eq!(bad_code, 400);
        let bad_val: Value = serde_json::from_str(&bad_body).unwrap();
        assert_eq!(bad_val["jsonrpc"], "2.0");
        assert_eq!(bad_val["error"]["code"], -32700);

        // 4. initialize returns 200 with protocolVersion and serverInfo
        let init_req = json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2025-03-26",
                "clientInfo": { "name": "http-test" },
                "capabilities": {}
            }
        });
        let (init_code, _, init_body) =
            raw_http_call(addr, "POST", "/mcp", &[], &init_req.to_string());
        assert_eq!(init_code, 200);
        let init_val: Value = serde_json::from_str(&init_body).unwrap();
        assert_eq!(init_val["id"], 1);
        assert_eq!(init_val["result"]["protocolVersion"], "2025-03-26");
        assert_eq!(
            init_val["result"]["serverInfo"]["name"],
            crate::state::DAEMON_NAME
        );

        // 5. notifications/initialized (no id) returns 202 Accepted with empty body
        let notif_req = json!({
            "jsonrpc": "2.0",
            "method": "notifications/initialized"
        });
        let (notif_code, _, notif_body) =
            raw_http_call(addr, "POST", "/mcp", &[], &notif_req.to_string());
        assert_eq!(notif_code, 202);
        assert!(notif_body.is_empty(), "notification must return empty 202 body");

        // 6. tools/list returns all 36 pure-Rust MCP tools
        let list_req = json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/list" });
        let (list_code, _, list_body) =
            raw_http_call(addr, "POST", "/mcp", &[], &list_req.to_string());
        assert_eq!(list_code, 200);
        let list_val: Value = serde_json::from_str(&list_body).unwrap();
        let tools = list_val["result"]["tools"].as_array().expect("tools array");
        assert_eq!(tools.len(), 36, "expected all 36 pure-Rust MCP tools");
        let names: Vec<&str> = tools
            .iter()
            .filter_map(|t| t["name"].as_str())
            .collect();
        for required in [
            "xdive_observe",
            "xdive_act",
            "xdive_run_task",
            "xdive_point",
            "xdive_actors",
            "xdive_decisions",
            "xdive_surface_share",
            "xdive_party_status",
            "xdive_drop_send",
            "voice__list_stack",
            "voice__configure_stack",
        ] {
            assert!(names.contains(&required), "missing tool {required}");
        }

        // 7. tools/call routes live over the daemon's Unix control socket
        let call_req = json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": { "name": "xdive_actors", "arguments": {} }
        });
        let (call_code, _, call_body) =
            raw_http_call(addr, "POST", "/mcp", &[], &call_req.to_string());
        assert_eq!(call_code, 200);
        let call_val: Value = serde_json::from_str(&call_body).unwrap();
        assert_eq!(call_val["id"], 3);
        assert_eq!(
            call_val["result"]["isError"], false,
            "xdive_actors failed: {call_val}"
        );
        let inner_text = call_val["result"]["content"][0]["text"].as_str().unwrap_or("");
        let inner_val: Value = serde_json::from_str(inner_text).expect("valid JSON tool output");
        assert_eq!(inner_val["ok"], true);

        // 8. tools/call with bad argument returns structured isError: true
        let bad_tool_req = json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": { "name": "xdive_point", "arguments": { "instruction": "" } }
        });
        let (bt_code, _, bt_body) =
            raw_http_call(addr, "POST", "/mcp", &[], &bad_tool_req.to_string());
        assert_eq!(bt_code, 200);
        let bt_val: Value = serde_json::from_str(&bt_body).unwrap();
        assert_eq!(bt_val["result"]["isError"], true);
        let err_msg = bt_val["result"]["content"][0]["text"].as_str().unwrap_or("");
        assert!(err_msg.contains("instruction"), "unexpected error: {err_msg}");

        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn http_post_mcp_enforces_bearer_token_when_daemon_token_configured() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xmt-{}-{seq}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::DaemonConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        cfg.token = Some("unit-test-token-value-with-32-plus-chars".to_string());
        let mut handle = crate::DaemonHandle::start(cfg).expect("start daemon");
        let addr = handle.http_addr();

        let body = json!({ "jsonrpc": "2.0", "id": 1, "method": "ping" }).to_string();
        let (unauth_code, _, _) = raw_http_call(addr, "POST", "/mcp", &[], &body);
        assert_eq!(unauth_code, 401);

        let (wrong_code, _, _) = raw_http_call(
            addr,
            "POST",
            "/mcp",
            &[("Authorization", "Bearer wrong-token")],
            &body,
        );
        assert_eq!(wrong_code, 401);

        let (ok_code, _, ok_body) = raw_http_call(
            addr,
            "POST",
            "/mcp",
            &[("Authorization", "Bearer unit-test-token-value-with-32-plus-chars")],
            &body,
        );
        assert_eq!(ok_code, 200);
        let ok_val: Value = serde_json::from_str(&ok_body).unwrap();
        assert_eq!(ok_val["id"], 1);
        assert_eq!(ok_val["result"], json!({}));

        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn http_voice_stack_get_and_post_round_trip_and_hot_reload() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xvs-{}-{seq}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::DaemonConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        let mut handle = crate::DaemonHandle::start(cfg).expect("start daemon");
        let addr = handle.http_addr();

        // 1. GET /api/voice-stack returns dynamic STT, TTS, AI interruption modes & active state.
        let (g_code, _, g_body) = raw_http_call(addr, "GET", "/api/voice-stack", &[], "");
        assert_eq!(g_code, 200);
        let g_val: Value = serde_json::from_str(&g_body).unwrap();
        assert_eq!(g_val["ok"], true);
        assert!(g_val["stt_engines"].as_array().unwrap().len() >= 1);
        assert!(g_val["tts_engines"].as_array().unwrap().len() >= 4);
        let modes = g_val["ai_interruption_modes"].as_array().unwrap();
        assert!(modes.iter().any(|m| m["id"] == "polite"));
        assert!(modes.iter().any(|m| m["id"] == "watchful"));
        assert!(modes.iter().any(|m| m["id"] == "banter"));

        // 2. POST /api/voice-stack merges a partial patch & hot-reloads without daemon restart.
        let patch = json!({
            "stt_engine_id": "parakeet-tdt-0.6b-v3",
            "tts_engine_id": "caramel-2",
            "tts_voice": "caramel-2-male",
            "tts_language": "en",
            "ai_interruption_mode": "banter"
        });
        let (p_code, _, p_body) = raw_http_call(addr, "POST", "/api/voice-stack", &[], &patch.to_string());
        assert_eq!(p_code, 200);
        let p_val: Value = serde_json::from_str(&p_body).unwrap();
        assert_eq!(p_val["active"]["stt_engine_id"], "parakeet-tdt-0.6b-v3");
        assert_eq!(p_val["active"]["tts_engine_id"], "caramel-2");
        assert_eq!(p_val["active"]["tts_url"], "http://127.0.0.1:8183/v1");
        assert_eq!(p_val["active"]["tts_voice"], "caramel-2-male");
        assert_eq!(p_val["active"]["ai_interruption_mode"], "banter");

        // 3. Subsequent GET preserves the updated active selections.
        let (g2_code, _, g2_body) = raw_http_call(addr, "GET", "/api/voice-stack", &[], "");
        assert_eq!(g2_code, 200);
        let g2_val: Value = serde_json::from_str(&g2_body).unwrap();
        assert_eq!(g2_val["active"]["ai_interruption_mode"], "banter");
        assert_eq!(g2_val["active"]["tts_voice"], "caramel-2-male");

        // 4. Unknown interruption mode returns 400 cleanly.
        let (bad_code, _, _) = raw_http_call(
            addr,
            "POST",
            "/api/voice-stack",
            &[],
            &json!({ "ai_interruption_mode": "nonexistent_mode" }).to_string(),
        );
        assert_eq!(bad_code, 400);

        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
