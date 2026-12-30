//! Lightweight, zero-dependency loopback HTTP/1.1 server for `xdive-service`.
//!
//! Endpoints:
//! - `GET  /health`
//! - `GET  /api/state`
//! - `GET  /api/decisions`
//! - `POST /api/decisions`
//! - `GET  /api/auto-approve-rules`

use crate::state::ServiceState;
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

    pub fn run(self, state: Arc<ServiceState>, shutdown: Arc<AtomicBool>) {
        thread::scope(|scope| {
            scope.spawn(|| state.compiled_leases.watch_expiry(&state, &shutdown));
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
            state.compiled_leases.wake_on_shutdown();
        });
    }
}

pub(crate) struct HttpRequest {
    pub(crate) method: String,
    raw_target: String,
    pub(crate) path: String,
    query: HashMap<String, String>,
    headers: HashMap<String, String>,
    pub(crate) body: Vec<u8>,
}

pub(crate) fn parse_http_request(stream: &mut TcpStream) -> Result<HttpRequest, (u16, String)> {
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
                let limit = if path == "/mcp" { crate::shown::MAX_PAGE_REQUEST } else { MAX_BODY_BYTES };
                if content_length > limit {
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

pub(crate) fn percent_decode(input: &str) -> String {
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
        410 => "Gone",
        413 => "Payload Too Large",
        422 => "Unprocessable Entity",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        _ => "OK",
    }
}

pub(crate) fn write_json_response(stream: &mut TcpStream, status: u16, payload: &Value) {
    let body = serde_json::to_vec(payload)
        .unwrap_or_else(|_| br#"{"ok":false,"error":"serialization failed"}"#.to_vec());
    let header = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        status,
        reason_phrase(status),
        body.len()
    );
    let _ = stream.write_all(header.as_bytes());
    let _ = stream.write_all(&body);
    let _ = stream.flush();
}

pub(crate) fn write_raw_response(stream: &mut TcpStream, status: u16, content_type: &str, body: &[u8]) {
    let header = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        status,
        reason_phrase(status),
        content_type,
        body.len()
    );
    let _ = stream.write_all(header.as_bytes());
    let _ = stream.write_all(body);
    let _ = stream.flush();
}

/// Who may talk to this service from a browser: only the pages it serves itself. Native apps and
/// command-line clients send no `Origin`. Any other website is refused, for plain requests, `/mcp`
/// and WebSockets alike, and so is a website that points its own name at this computer.
/// A sandboxed page may read its own files. Its null origin gives it no other access.
fn is_allowed_caller(headers: &HashMap<String, String>, bound_host: &str, shown_file: bool) -> bool {
    let Some(authority) = headers.get("host").map(|h| h.to_ascii_lowercase()) else {
        return !headers.contains_key("origin");
    };
    let without_port = match authority.rsplit_once(':') {
        Some((name, port)) if port.bytes().all(|b| b.is_ascii_digit()) => name,
        _ => authority.as_str(),
    };
    let name = without_port.trim_start_matches('[').trim_end_matches(']');
    let known_host = name == "localhost"
        || name.eq_ignore_ascii_case(bound_host)
        || name.parse::<std::net::IpAddr>().is_ok();
    known_host
        && headers.get("origin").is_none_or(|origin| {
            if shown_file && origin == "null" {
                return true;
            }
            let origin = origin.to_ascii_lowercase();
            origin.strip_prefix("http://").or_else(|| origin.strip_prefix("https://")) == Some(authority.as_str())
        })
}

fn write_custom_raw_response(
    stream: &mut TcpStream,
    resp: &crate::screen_pages::RawHttpResponse,
    is_head: bool,
) {
    let mut header = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\n",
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
    state: Arc<ServiceState>,
    shutdown: Arc<AtomicBool>,
    after_seq: Option<u64>,
) {
    let _ = stream.set_write_timeout(Some(IO_TIMEOUT));
    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nX-Accel-Buffering: no\r\nConnection: keep-alive\r\n\r\n";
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

/// Whether the app this service belongs to asks, so the person did it. A service that somebody started by hand belongs to nobody.
fn is_its_app(state: &ServiceState, req: &HttpRequest) -> bool {
    let shown: Vec<String> = req.headers.get("authorization").cloned().into_iter().collect();
    state.owner_token().is_none_or(|token| crate::mcp_ops::check_bearer_auth(&shown, &format!("Bearer {token}")))
}

/// An AI at the web address (`mcp_web.rs`): a call, or its goodbye.
fn answer_web_ai(state: &ServiceState, req: &HttpRequest) -> crate::screen_pages::RawHttpResponse {
    let failed = |status: u16, code: i64, why: &str| (status, Some(json!({ "jsonrpc": "2.0", "id": null, "error": { "code": code, "message": why } })), None);
    let header = |name: &str| req.headers.get(name).map(String::as_str);
    let may_come = state.config().token.as_deref().is_none_or(|token| {
        crate::mcp_ops::check_bearer_auth(&header("authorization").map(String::from).into_iter().collect::<Vec<_>>(), &format!("Bearer {token}"))
    });
    let its_id = header("mcp-session-id");
    let (status, said, new_id) = if !may_come {
        failed(401, -32001, "Unauthorized")
    } else if req.method == "DELETE" {
        (if crate::mcp_web::end(state, its_id) { 204 } else { 404 }, None, None)
    } else {
        match serde_json::from_slice(&req.body) {
            Ok(msg) => crate::mcp_web::answer(state, its_id, header("user-agent"), &msg),
            Err(e) => failed(400, -32700, &format!("Parse error: {e}")),
        }
    };
    let mut headers = vec![("Cache-Control".to_string(), "no-store".to_string())];
    headers.extend(new_id.map(|id| (crate::mcp_web::ITS_ID.to_string(), id)));
    crate::screen_pages::RawHttpResponse {
        status,
        content_type: "application/json; charset=utf-8".to_string(),
        headers,
        body: said.map(|said| said.to_string().into_bytes()).unwrap_or_default(),
    }
}

fn chat_on_this_mac(state: &ServiceState, body: &[u8]) -> (u16, Value) {
    use crate::voice::{fast_reply::sanitize_spoken_reply, thinks_with::{line, on_this_mac}};

    let error = |status, code: &str, message: &str| {
        (status, json!({ "error": { "type": "xdive_local_model", "code": code, "message": message } }))
    };
    let Ok(request) = serde_json::from_slice::<Value>(body) else {
        return error(400, "bad_request", "Expected a JSON chat request.");
    };
    let info = on_this_mac();
    let model = &info["model"];
    if request["model"] != *model {
        return error(404, "model_not_found", "This address only serves the model on this Mac.");
    }
    if request["stream"] == true {
        return error(400, "bad_request", "This model returns one complete answer.");
    }
    let Some(messages) = request["messages"].as_array().filter(|messages| !messages.is_empty()) else {
        return error(400, "bad_request", "Expected chat messages.");
    };
    let (mut system, mut talk) = (String::new(), String::new());
    for message in messages {
        let Some(words) = message["content"].as_str() else {
            return error(400, "bad_request", "Each chat message must contain text.");
        };
        match message["role"].as_str() {
            Some("system") => { system.push_str(words); system.push('\n'); }
            Some("user") => { talk.push_str("User: "); talk.push_str(words); talk.push('\n'); }
            Some("assistant") => { talk.push_str("Assistant: "); talk.push_str(words); talk.push('\n'); }
            _ => return error(400, "bad_request", "Expected a system, user or assistant message."),
        }
    }
    system.push_str(&talk);
    system.push_str("Assistant:");

    let handle = state.litert_coreai();
    let unavailable = |cause| error(503, cause, line(cause));
    if !handle.is_available() {
        return unavailable(if handle.status().last_error.is_some() { "load" } else { "missing" });
    }
    let most = info["max_output_tokens"].as_i64().unwrap_or(160) as i32;
    let Ok(text) = handle.generate_text(&system, most) else {
        return unavailable(if handle.status().loaded { "local_answer" } else { "load" });
    };
    let text = sanitize_spoken_reply(&text);
    if text.is_empty() {
        return unavailable("empty");
    }
    (200, json!({
        "id": format!("chatcmpl-xdive-{}", crate::state::now_unix_ms()),
        "object": "chat.completion",
        "created": crate::state::now_unix_ms() / 1000,
        "model": model,
        "choices": [{ "index": 0, "message": { "role": "assistant", "content": text }, "finish_reason": "stop" }],
    }))
}

fn handle_http_connection(mut stream: TcpStream, state: Arc<ServiceState>, shutdown: Arc<AtomicBool>) {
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

    let shown = req.path.strip_prefix("/shown/").filter(|_| {
        matches!(req.method.as_str(), "GET" | "HEAD") && !req.headers.contains_key("upgrade")
    });
    if !is_allowed_caller(&req.headers, &state.config().http_host, shown.is_some()) {
        write_json_response(
            &mut stream,
            403,
            &json!({ "ok": false, "error": "this service only answers its own pages and apps on this computer" }),
        );
        return;
    }

    if let Some(path) = shown {
        let _ = crate::shown::serve(&state, &mut stream, path, req.method == "HEAD", req.headers.get("range").map(String::as_str));
        return;
    }

    if req.method == "OPTIONS" {
        write_raw_response(&mut stream, 204, "application/json; charset=utf-8", b"");
        return;
    }

    if matches!(req.path.as_str(), "/v1/settings" | "/api/settings" | "/v1/leases" | "/v1/omni/unit")
        && !stream.peer_addr().is_ok_and(|peer| peer.ip().to_canonical().is_loopback())
    {
        write_json_response(&mut stream, 403, &json!({"ok": false, "error": "This endpoint only answers on this computer."}));
        return;
    }

    if req.path == crate::voice::thinks_with::LOCAL_CHAT_PATH {
        let (status, payload) = if !stream.peer_addr().is_ok_and(|peer| peer.ip().to_canonical().is_loopback()) {
            (403, json!({ "error": "This model only answers on this computer." }))
        } else if req.method != "POST" {
            (405, json!({ "error": "Send a POST request." }))
        } else {
            chat_on_this_mac(&state, &req.body)
        };
        write_json_response(&mut stream, status, &payload);
        return;
    }

    let controls_output = matches!(req.path.as_str(), "/v1/sinks" | "/v1/output/plan" | "/v1/leases" | "/v1/omni/unit"
        | "/v1/sources" | "/v1/sources/lease"
        | "/api/devices/attention" | "/v1/devices/attention"
        | "/api/devices/reply-follow" | "/v1/devices/reply-follow")
        || req.path.starts_with("/v1/sinks/")
        || req.path.starts_with("/v1/sources/lease/")
        || (req.path == "/ws" && req.query.contains_key("surface_id"));
    if controls_output && !is_its_app(&state, &req) {
        write_json_response(&mut stream, 403, &json!({"ok": false, "error": "Only authorized local apps can manage sources and outputs."}));
        return;
    }

    if req.method == "GET" && req.path.starts_with("/v1/sources/") && req.path.ends_with("/stream.mjpeg") {
        if let Some(encoded_id) = req.path.strip_prefix("/v1/sources/").and_then(|s| s.strip_suffix("/stream.mjpeg")) {
            let source_id = percent_decode(encoded_id);
            let token = req
                .headers
                .get("authorization")
                .and_then(|v| v.strip_prefix("Bearer ").or_else(|| v.strip_prefix("bearer ")))
                .map(str::to_string)
                .or_else(|| req.query.get("lease").cloned())
                .unwrap_or_default();
            crate::visual_sources::handle_stream_mjpeg(stream, state, shutdown, source_id, token);
            return;
        }
    }

    // RFC 6455 WebSocket Upgrade (/v1/session, /ws, and /v1/xdive-probe Close 1008)
    let is_ws_upgrade = req
        .headers
        .get("upgrade")
        .map(|v| v.eq_ignore_ascii_case("websocket"))
        .unwrap_or(false);
    if req.method == "GET" && is_ws_upgrade {
        if let Some(ws_key) = req.headers.get("sec-websocket-key") {
            let session_state = (req.path == "/v1/session").then(|| Arc::clone(&state));
            crate::ws::handle_websocket(stream, state, &req.path, ws_key, req.query.get("surface_id").map(String::as_str));
            if let Some(state) = session_state {
                crate::compiled_bindings::close_disconnected_lease_session(&state);
            }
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
        )
    {
        let asset = req.path.trim_start_matches('/');
        if let Some((bytes, ctype)) = state.load_screen_layer_asset(asset) {
            if req.method == "HEAD" {
                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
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
                    "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: public, max-age=86400\r\nConnection: close\r\n\r\n",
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
                "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: public, max-age=86400\r\nConnection: close\r\n\r\n",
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

    if matches!(req.method.as_str(), "POST" | "DELETE") && req.path == "/mcp" {
        write_custom_raw_response(&mut stream, &answer_web_ai(&state, &req), false);
        return;
    }

    let (status, payload) = route_http(&state, &req);
    write_json_response(&mut stream, status, &payload);
}

fn has_forbidden_query_secret(query: &HashMap<String, String>) -> bool {
    query
        .keys()
        .any(|k| k.eq_ignore_ascii_case("token") || k.eq_ignore_ascii_case("k"))
}

fn route_http(state: &Arc<ServiceState>, req: &HttpRequest) -> (u16, Value) {
    // Gate H4: Never accept secret capability tokens or E2EE keys in query strings on /v1/surfaces/*.
    if req.path.starts_with("/v1/surfaces/") && has_forbidden_query_secret(&req.query) {
        return (400, json!({ "ok": false, "error": "TOKEN_QUERY_FORBIDDEN" }));
    }

    match (req.method.as_str(), req.path.as_str()) {
        ("GET", "/health") => (200, state.health_payload()),
        ("GET", "/status") => (200, state.status_payload()),
        ("GET", "/metrics") => (200, state.metrics_payload()),
        ("GET", "/api/state") => (200, state.http_state_snapshot()),
        (method @ ("GET" | "POST"), path @ ("/v1/intentions" | "/v1/capabilities")) => {
            let intentions = path == "/v1/intentions";
            let mut args = serde_json::Map::new();
            if method == "GET" {
                let id_key = if intentions { "intention_id" } else { "capability_id" };
                if let Some(id) = req.query.get(id_key) {
                    args.insert(id_key.to_owned(), json!(id));
                }
            } else {
                let Ok(Value::Object(body)) = serde_json::from_slice::<Value>(&req.body) else {
                    return (400, json!({ "ok": false, "error": "body must be a JSON object" }));
                };
                args = body;
                args.entry("action").or_insert_with(|| json!("upsert"));
            }
            let result = if intentions {
                crate::activity_field::op_activity_field(state, &args)
            } else {
                crate::activity_field::op_capabilities(state, &args)
            };
            match result {
                Ok(payload) => (200, payload),
                Err(error) => (error.http_status(), json!({ "ok": false, "error": error.message() })),
            }
        }
        ("GET", "/api/voice/settings") | ("GET", "/v1/voice/settings") => {
            (200, state.voice_runtime().voice_settings_get())
        }
        ("POST", "/api/voice/settings") | ("POST", "/v1/voice/settings") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "voice settings payload must be an object" }));
            };
            match state.voice_runtime().voice_settings_set(obj) {
                Ok(v) => (200, v),
                Err(e) => (400, json!({ "ok": false, "error": e })),
            }
        }
        ("GET" | "POST", "/api/settings" | "/v1/settings") => {
            let settings = if req.method == "GET" {
                let mut settings = serde_json::Map::new();
                if let Some(key) = req.query.get("key") {
                    settings.insert("action".into(), json!("get"));
                    settings.insert("key".into(), json!(key));
                }
                settings
            } else {
                match serde_json::from_slice(&req.body) {
                    Ok(Value::Object(settings)) => settings,
                    Ok(Value::Array(updates)) => serde_json::Map::from_iter([
                        ("action".into(), json!("batch")),
                        ("operations".into(), json!(updates)),
                    ]),
                    _ => return (400, json!({"ok": false, "error": "settings payload must be a JSON object"})),
                }
            };
            match crate::user_settings::op_user_settings(state, &settings) {
                Ok(value) => (200, value),
                Err(err) => (err.http_status(), json!({"ok": false, "error": err.message()})),
            }
        }
        ("POST", "/v1/omni/unit") => {
            if state.owner_token().is_none() || !is_its_app(state, req) {
                return (403, json!({"ok": false, "error": "Only the authorized local app can submit aligned units."}));
            }
            match crate::voice::session_ws::submit_omni_unit(state, &req.body) {
                Ok(receipt) => (200, json!({"ok": true, "receipt": receipt})),
                Err(error) => (error.http_status(), json!({"ok": false, "error": error.message()})),
            }
        }
        ("GET" | "POST", "/v1/leases") => {
            let args = if req.method == "GET" {
                serde_json::Map::new()
            } else {
                match serde_json::from_slice(&req.body) {
                    Ok(args) => args,
                    Err(_) => return (400, json!({"ok": false, "error": "lease payload must be a JSON object"})),
                }
            };
            let owner = state.owner_token().is_some() && is_its_app(state, req);
            match crate::compiled_bindings::op_compiled_leases(state, &args, owner) {
                Ok(value) if value.get("rejected").is_some() => (409, value),
                Ok(value) => (200, value),
                Err(err) => (err.http_status(), json!({"ok": false, "error": err.message()})),
            }
        }
        ("GET", "/api/settings/compiled-bindings") | ("GET", "/v1/settings/compiled-bindings") => {
            match crate::compiled_bindings::op_compiled_bindings(state, &serde_json::Map::new()) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/api/settings/compiled-bindings") | ("POST", "/v1/settings/compiled-bindings") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "compiled bindings payload must be an object" }));
            };
            match crate::compiled_bindings::op_compiled_bindings(state, obj) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/settings/window-policy") | ("GET", "/v1/settings/window-policy") => {
            match crate::window_policy::op_window_policy(state, &serde_json::Map::new()) {
                Ok(v) => (200, v),
                Err(e) => (400, json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/api/settings/window-policy") | ("POST", "/v1/settings/window-policy") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "window policy payload must be an object" }));
            };
            match crate::window_policy::op_window_policy(state, obj) {
                Ok(v) => (200, v),
                Err(e) => (400, json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/settings/action-rules") | ("GET", "/v1/settings/action-rules") => {
            match crate::window_policy::op_action_rules(state, &serde_json::Map::new()) {
                Ok(v) => (200, v),
                Err(e) => (400, json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/api/settings/action-rules") | ("POST", "/v1/settings/action-rules") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "action rules payload must be an object" }));
            };
            match crate::window_policy::op_action_rules(state, obj) {
                Ok(v) => (200, v),
                Err(e) => (400, json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/voice/lexicon") | ("GET", "/v1/voice/lexicon") => {
            (200, state.voice_runtime().stt_registry().lexicon_get())
        }
        ("POST", "/api/voice/lexicon") | ("POST", "/v1/voice/lexicon") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.voice_runtime().stt_registry().lexicon_update(&val) {
                Ok(v) => (200, v),
                Err(e) => (400, json!({ "ok": false, "error": e })),
            }
        }
        ("GET", "/api/memory/facts") | ("GET", "/v1/memory/facts") => {
            let q = req.query.get("q").map(String::as_str).unwrap_or("");
            let limit = req
                .query
                .get("limit")
                .and_then(|s| s.parse::<usize>().ok())
                .unwrap_or(20)
                .clamp(1, 200);
            let include_inactive = matches!(
                req.query.get("include_inactive").map(String::as_str),
                Some("1" | "true" | "yes")
            );
            let facts = state.memory_store().search_facts(q, limit, include_inactive);
            (
                200,
                json!({
                    "ok": true,
                    "query": q,
                    "count": facts.len(),
                    "facts": facts,
                    "status": state.memory_store().status_json(),
                }),
            )
        }
        ("POST", "/api/memory/facts") | ("POST", "/v1/memory/facts") => {
            let Ok(input) = serde_json::from_slice::<crate::memory_store::ScreenFactInput>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid screen_fact JSON body" }));
            };
            match state.memory_store().record_screen_fact(&input) {
                Ok(outcome) => (200, json!({ "ok": true, "outcome": outcome })),
                Err(e) => (500, json!({ "ok": false, "error": e })),
            }
        }
        ("DELETE", "/api/memory/facts") | ("DELETE", "/v1/memory/facts") => {
            match state.memory_store().clear() {
                Ok(cleared) => (200, json!({ "ok": true, "cleared": cleared })),
                Err(e) => (500, json!({ "ok": false, "error": e })),
            }
        }
        ("GET" | "POST" | "DELETE", "/api/app-notes") => {
            let notes = state.app_notes();
            let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
            let field = |name: &str| body.get(name).and_then(|v| v.as_str()).unwrap_or("");
            let result = match req.method.as_str() {
                "POST" => notes.add(field("app"), field("note")),
                "DELETE" => notes.remove(field("app")),
                _ => notes.list(),
            };
            match result {
                Ok(answer) => (200, answer),
                Err(e) => (400, json!({ "ok": false, "error": e, "app": null, "apps": {}, "enabled": true })),
            }
        }
        ("POST", "/api/memory/dream") | ("POST", "/v1/memory/dream") => {
            match state.memory_store().auto_dream() {
                Ok(report) => (200, json!({ "ok": true, "report": report })),
                Err(e) => (500, json!({ "ok": false, "error": e })),
            }
        }
        ("GET", "/v1/actors") | ("GET", "/api/actors") => (200, state.list_actors(None)),
        ("GET", "/api/ais-at-work") => match req.query.get("about") {
            Some(id) => match state.about_ai(id) {
                Ok(answer) => (200, answer),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            },
            None => (200, json!({ "ok": true, "rows": state.ais_at_work() })),
        },
        ("GET", "/api/peer-catalog") | ("GET", "/v1/peer-catalog")
        | ("GET", "/api/peers/catalog") | ("GET", "/v1/peers/catalog") => {
            (200, state.peer_catalog_payload())
        }
        ("POST", "/api/peer-catalog/import") | ("POST", "/v1/peer-catalog/import") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.import_catalog_pack(&val) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/api/custom-adapters") | ("POST", "/v1/custom-adapters") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.add_custom_adapter(&val) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/peer-presets") | ("GET", "/v1/peer-presets") => {
            (200, state.list_peer_presets())
        }
        ("PUT", "/api/peer-presets") | ("PUT", "/v1/peer-presets")
        | ("POST", "/api/peer-presets") | ("POST", "/v1/peer-presets") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.upsert_peer_preset(&val) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("DELETE", p)
            if p == "/api/peer-presets"
                || p == "/v1/peer-presets"
                || p.starts_with("/api/peer-presets/")
                || p.starts_with("/v1/peer-presets/") =>
        {
            let id = p
                .strip_prefix("/api/peer-presets/")
                .or_else(|| p.strip_prefix("/v1/peer-presets/"))
                .map(percent_decode)
                .or_else(|| req.query.get("id").cloned())
                .unwrap_or_default();
            if id.is_empty() {
                return (400, json!({ "ok": false, "error": "peer preset id is required" }));
            }
            match state.delete_peer_preset(&id) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/teams") | ("GET", "/v1/teams") => (200, state.list_teams()),
        ("PUT", "/api/teams") | ("PUT", "/v1/teams")
        | ("POST", "/api/teams") | ("POST", "/v1/teams") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            match state.upsert_team(&val) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", p)
            if (p.starts_with("/api/teams/") || p.starts_with("/v1/teams/"))
                && p.ends_with("/join") =>
        {
            let raw_id = p
                .strip_prefix("/api/teams/")
                .or_else(|| p.strip_prefix("/v1/teams/"))
                .and_then(|s| s.strip_suffix("/join"))
                .unwrap_or("");
            let team_id = percent_decode(raw_id);
            let room_override = serde_json::from_slice::<Value>(&req.body)
                .ok()
                .and_then(|v| v.get("room_id").and_then(|x| x.as_str()).map(String::from));
            match state.join_team(&team_id, room_override.as_deref()) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("DELETE", p)
            if p == "/api/teams"
                || p == "/v1/teams"
                || p.starts_with("/api/teams/")
                || p.starts_with("/v1/teams/") =>
        {
            let id = p
                .strip_prefix("/api/teams/")
                .or_else(|| p.strip_prefix("/v1/teams/"))
                .map(percent_decode)
                .or_else(|| req.query.get("id").cloned())
                .unwrap_or_default();
            if id.is_empty() {
                return (400, json!({ "ok": false, "error": "team id is required" }));
            }
            match state.delete_team(&id) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/harnesses/open-prefs") | ("GET", "/v1/harnesses/open-prefs") => {
            let resp = crate::harness_attach::dispatch_harness_op("harness_open_prefs_get", &json!({}))
                .unwrap_or_else(|| json!({ "ok": false, "error": "harness_open_prefs_get failed" }));
            (200, resp)
        }
        ("PUT", "/api/harnesses/open-prefs") | ("PUT", "/v1/harnesses/open-prefs")
        | ("POST", "/api/harnesses/open-prefs") | ("POST", "/v1/harnesses/open-prefs") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let resp = crate::harness_attach::dispatch_harness_op("harness_open_prefs_set", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "harness_open_prefs_set failed" }));
            let code = if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) { 200 } else { 400 };
            (code, resp)
        }
        ("POST", "/api/peers/spawn") | ("POST", "/v1/peers/spawn") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "peer spawn body must be an object" }));
            };
            match state.spawn_peer(obj) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", p)
            if (p.starts_with("/api/peers/") || p.starts_with("/v1/peers/"))
                && p.ends_with("/identity") =>
        {
            let raw_id = p
                .strip_prefix("/api/peers/")
                .or_else(|| p.strip_prefix("/v1/peers/"))
                .and_then(|s| s.strip_suffix("/identity"))
                .unwrap_or("");
            let peer_id = percent_decode(raw_id);
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "identity body must be an object" }));
            };
            match state.rename_peer_identity(&peer_id, obj) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", p)
            if (p.starts_with("/api/peers/") || p.starts_with("/v1/peers/"))
                && p.ends_with("/role") =>
        {
            let raw_id = p
                .strip_prefix("/api/peers/")
                .or_else(|| p.strip_prefix("/v1/peers/"))
                .and_then(|s| s.strip_suffix("/role"))
                .unwrap_or("");
            let peer_id = percent_decode(raw_id);
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let role = val.get("role").and_then(|v| {
                if v.is_null() {
                    None
                } else {
                    v.as_str()
                }
            });
            match state.set_peer_role(&peer_id, role) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("DELETE", p)
            if (p.starts_with("/api/peers/") || p.starts_with("/v1/peers/"))
                && !p
                    .strip_prefix("/api/peers/")
                    .or_else(|| p.strip_prefix("/v1/peers/"))
                    .unwrap_or("")
                    .contains('/') =>
        {
            let raw_id = p
                .strip_prefix("/api/peers/")
                .or_else(|| p.strip_prefix("/v1/peers/"))
                .unwrap_or("");
            let peer_id = percent_decode(raw_id);
            match state.stop_peer(&peer_id) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/api/rooms") | ("GET", "/v1/rooms") => (200, state.list_rooms_payload()),
        ("POST", "/api/rooms") | ("POST", "/v1/rooms") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "room body must be an object" }));
            };
            match state.create_or_activate_room(obj) {
                Ok(resp) => (200, resp),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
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
            match state.place_sticker(obj, "http") {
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
                            let board_item = ServiceState::placed_item_to_board_event(placed);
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
                Ok(v) => (200, v),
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
                Ok(v) => (200, v),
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
            // Whoever asks here has no name, so it is a question in words, as an AI's is.
            match state.ask_in_words(obj, None) {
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
            (200, state.harnesses_catalog_payload())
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
        ("GET", "/api/shelf") => (200, crate::voice::VoiceRuntime::model_shelf()),
        ("GET", "/v1/voice-stack") | ("GET", "/api/voice-stack") => {
            (200, state.voice_runtime().voice_stack_status())
        }
        ("POST", "/v1/voice-stack") | ("POST", "/api/voice-stack") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let by = (!is_its_app(state, req)).then_some(crate::voice::UNKNOWN_CALLER);
            match state.configure_voice_stack(&map, by) {
                Ok(v) => (200, v),
                Err(msg) => (400, json!({ "ok": false, "error": msg })),
            }
        }
        ("GET", "/v1/voice-stack/thinks-with") | ("GET", "/api/voice-stack/thinks-with") => (200, crate::voice::thinks_with::offered(state)),
        ("POST", "/v1/voice-stack/register") | ("POST", "/api/voice-stack/register") => {
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let by = (!is_its_app(state, req)).then_some(crate::voice::UNKNOWN_CALLER);
            match state.register_voice_engine(&map, by) {
                Ok(v) => (200, v),
                Err(msg) => (400, json!({ "ok": false, "error": msg })),
            }
        }
        ("POST", "/v1/voice-stack/change") | ("POST", "/api/voice-stack/change") => {
            if !is_its_app(state, req) {
                return (403, json!({ "ok": false, "error": "Only the person can answer this." }));
            }
            let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let take_back = map.get("take_back").and_then(Value::as_bool).unwrap_or(false);
            let mark = map.get("mark").and_then(Value::as_str);
            match state.answer_voice_stack_change(take_back, mark) {
                Ok(v) => (200, v),
                Err(crate::voice::AnswerChangeError::Stale { message, mut state }) => {
                    if let Some(obj) = state.as_object_mut() {
                        obj.insert("ok".to_string(), Value::Bool(false));
                        obj.insert("error".to_string(), Value::String(message));
                    }
                    (409, state)
                }
                Err(crate::voice::AnswerChangeError::Failed(msg)) => {
                    (400, json!({ "ok": false, "error": msg }))
                }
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
        (_, "/health")
        | (_, "/status")
        | (_, "/metrics")
        | (_, "/api/state")
        | (_, "/api/voice/settings")
        | (_, "/v1/voice/settings")
        | (_, "/api/settings")
        | (_, "/v1/settings")
        | (_, "/v1/leases")
        | (_, "/v1/omni/unit")
        | (_, "/api/settings/compiled-bindings")
        | (_, "/v1/settings/compiled-bindings")
        | (_, "/api/settings/window-policy")
        | (_, "/v1/settings/window-policy")
        | (_, "/api/settings/action-rules")
        | (_, "/v1/settings/action-rules")
        | (_, "/api/voice/lexicon")
        | (_, "/v1/voice/lexicon")
        | (_, "/api/app-notes")
        | (_, "/api/memory/facts")
        | (_, "/v1/memory/facts")
        | (_, "/api/memory/dream")
        | (_, "/v1/memory/dream")
        | (_, "/v1/actors")
        | (_, "/api/actors")
        | (_, "/api/ais-at-work")
        | (_, "/api/peer-catalog")
        | (_, "/v1/peer-catalog")
        | (_, "/api/peers/catalog")
        | (_, "/v1/peers/catalog")
        | (_, "/api/peer-catalog/import")
        | (_, "/v1/peer-catalog/import")
        | (_, "/api/custom-adapters")
        | (_, "/v1/custom-adapters")
        | (_, "/api/peer-presets")
        | (_, "/v1/peer-presets")
        | (_, "/api/teams")
        | (_, "/v1/teams")
        | (_, "/api/harnesses/open-prefs")
        | (_, "/v1/harnesses/open-prefs")
        | (_, "/api/peers/spawn")
        | (_, "/v1/peers/spawn")
        | (_, "/api/rooms")
        | (_, "/v1/rooms")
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
        | (_, "/v1/cli/replay")
        | (_, "/api/cli/replay")
        | (_, "/v1/wake/spawns")
        | (_, "/api/wake/spawns")
        | (_, "/v1/harnesses/list")
        | (_, "/api/harnesses/list")
        | (_, "/v1/profiles/validate")
        | (_, "/api/profiles/validate")
        | (_, "/v1/profiles/tts-config")
        | (_, "/api/profiles/tts-config")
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
        | (_, "/v1/voice-stack/register")
        | (_, "/api/voice-stack/register")
        | (_, "/v1/voice-stack/change")
        | (_, "/api/voice-stack/change")
        | (_, "/v1/voice-stack/thinks-with")
        | (_, "/api/voice-stack/thinks-with")
        | (_, "/mcp")
        | (_, "/v1/mcp/validate-token")
        | (_, "/api/mcp/validate-token")
        | (_, "/v1/hub/classify-op")
        | (_, "/api/hub/classify-op")
        | (_, "/v1/hub/task-id-block")
        | (_, "/api/hub/task-id-block")
        | (_, "/v1/cli/doctor-report")
        | (_, "/api/cli/doctor-report") => (
            405,
            json!({ "ok": false, "error": format!("method {} not allowed for {}", req.method, req.path) }),
        ),
        ("GET", "/v1/sources") => {
            let dir = state.data_dir_resolved();
            (200, state.visual_sources().list_payload(state, &dir))
        }
        ("POST", "/v1/sources/lease") => {
            let body: Value = if req.body.is_empty() { json!({}) } else { serde_json::from_slice(&req.body).unwrap_or_default() };
            let source_id = body.get("source_id").and_then(Value::as_str).unwrap_or("");
            let use_kind = body.get("use").and_then(Value::as_str).unwrap_or("preview");
            let ttl_ms = body.get("ttl_ms").and_then(Value::as_u64);
            let dir = state.data_dir_resolved();
            match state.visual_sources().issue_lease(state, &dir, source_id, use_kind, ttl_ms) {
                Ok(v) => (200, v),
                Err((code, v)) => (code, v),
            }
        }
        ("POST", path) if path.starts_with("/v1/sources/lease/") && path.ends_with("/renew") => {
            let encoded = path.trim_start_matches("/v1/sources/lease/").trim_end_matches("/renew");
            let token = percent_decode(encoded);
            let body: Value = if req.body.is_empty() { json!({}) } else { serde_json::from_slice(&req.body).unwrap_or_default() };
            let ttl_ms = body.get("ttl_ms").and_then(Value::as_u64);
            let dir = state.data_dir_resolved();
            match state.visual_sources().renew_lease(state, &dir, &token, ttl_ms) {
                Ok(v) => (200, v),
                Err((code, v)) => (code, v),
            }
        }
        ("DELETE", path) if path.starts_with("/v1/sources/lease/") => {
            let token = percent_decode(path.trim_start_matches("/v1/sources/lease/"));
            let revoked = state.visual_sources().revoke_lease(&token);
            (200, json!({ "ok": true, "revoked": revoked }))
        }
        ("GET", "/v1/sinks") => state.output_op("sink_list", &Value::Null),
        (method @ ("POST" | "DELETE"), path) if path.starts_with("/v1/sinks/") || path == "/v1/output/plan" => {
            let (op, id) = match (method, path) {
                ("POST", "/v1/output/plan") => ("output_plan", None),
                ("POST", "/v1/sinks/register") => ("sink_register", None),
                ("POST", p) if p.ends_with("/heartbeat") => ("sink_heartbeat", p.strip_prefix("/v1/sinks/").and_then(|s| s.strip_suffix("/heartbeat"))),
                ("POST", p) if p.ends_with("/policy") => ("sink_set_policy", p.strip_prefix("/v1/sinks/").and_then(|s| s.strip_suffix("/policy"))),
                ("DELETE", p) => ("sink_unregister", p.strip_prefix("/v1/sinks/")),
                _ => ("", None),
            };
            let mut body: Value = if req.body.is_empty() { json!({}) } else { serde_json::from_slice(&req.body).unwrap_or_default() };
            if !body.is_object() || op.is_empty() || (op == "sink_unregister" && id.is_none()) {
                (400, json!({"ok":false,"error":"Invalid sink request"}))
            } else {
                if let Some(id) = id {
                    body.as_object_mut().unwrap().remove("sink");
                    body["sink_id"] = json!(percent_decode(id));
                }
                state.output_op(op, &body)
            }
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
            crate::device_sync::handle_post_devices_reply_follow(state.device_sync(), state, &req.body)
        }
        ("POST", "/api/devices/watch-pair") | ("POST", "/v1/devices/watch-pair") => {
            let auth = req.headers.get("authorization").map(String::as_str);
            crate::device_sync::handle_post_devices_watch_pair(
                state.device_sync(),
                state,
                auth,
                &req.body,
            )
        }
        ("POST", "/v1/surfaces/share") => {
            (403, json!({"ok":false, "error":"Open a room in \"Share with friends\" in xDive."}))
        }
        ("POST", "/v1/surfaces/revoke") => {
            // A Watch can disconnect. Only the app closes a shared room.
            let body = serde_json::from_slice::<Value>(&req.body).unwrap_or(Value::Null);
            let room = body.get("room_id").and_then(Value::as_str).map(str::trim).filter(|id| !id.is_empty());
            if let Some(id) = room {
                let query = serde_json::Map::from_iter([("room_id".to_string(), json!(id))]);
                if !state.surfaces_party().shared_surfaces(&query).is_ok_and(|r| r["active"] == false) {
                    return (403, json!({"ok":false, "error":"Stop sharing in xDive."}));
                }
                let watch = state.device_sync().revoke_watch_room(id);
                if watch["revoked_codes"].as_u64().unwrap_or(0) + watch["revoked_tokens"].as_u64().unwrap_or(0) > 0 {
                    return (200, json!({"ok":true, "stopped":false, "watch_revoked":watch}));
                }
            }
            (403, json!({"ok":false, "error":"Stop sharing in xDive."}))
        }
        ("GET", "/v1/surfaces/routes") => {
            let mut query = serde_json::Map::new();
            if let Some(route) = req.query.get("preferred_route_id").or_else(|| req.query.get("route_id")) {
                if route.trim() == "loopback_this_mac_only" {
                    query.insert("preferred_route_id".into(), json!(route));
                }
            }
            match state.surfaces_party().dispatch_surface_op(state, "surface_routes", &query, None) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/v1/surfaces/list") => {
            let mut query = serde_json::Map::new();
            if let Some(id) = req.query.get("room_id") {
                query.insert("room_id".into(), Value::String(id.clone()));
            }
            match state.surfaces_party().shared_surfaces(&query) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("POST", "/v1/surfaces/cursor-handoff") => {
            let Ok(val) = serde_json::from_slice::<Value>(&req.body) else {
                return (400, json!({ "ok": false, "error": "invalid JSON body" }));
            };
            let Some(obj) = val.as_object() else {
                return (400, json!({ "ok": false, "error": "body must be a JSON object" }));
            };
            match state.surfaces_party().record_cursor_handoff(obj) {
                Ok((deduplicated, event)) => {
                    if !deduplicated {
                        state.broadcast_ws(&json!({
                            "type": "surfaces.cursor_handoff",
                            "payload": event,
                        }));
                    }
                    (200, json!({ "ok": true, "deduplicated": deduplicated, "event": event }))
                }
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
        }
        ("GET", "/v1/surfaces/cursor-handoff") => {
            let room_id = req.query.get("room_id").map(String::as_str).unwrap_or("");
            let after_seq = req.query.get("after_seq").and_then(|s| s.parse::<u64>().ok());
            match state.surfaces_party().list_cursor_handoffs(room_id, after_seq) {
                Ok(v) => (200, v),
                Err(e) => (e.http_status(), json!({ "ok": false, "error": e.message() })),
            }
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
    fn http_api_coordinator_returns_404_and_voice_settings_round_trip() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "xdive-http-voice-settings-{}-{seq}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        let state = Arc::new(ServiceState::new(cfg));

        let (code404, _) = route_http(&state, &make_req("GET", "/api/coordinator", Vec::new()));
        assert_eq!(code404, 404, "GET /api/coordinator must return 404");

        let body = serde_json::to_vec(&json!({
            "tts_voice": "af_heart",
            "speech_rate": 1.15,
            "speak_replies": false,
            "muted": true,
            "base_url": "http://127.0.0.1:9999/v1"
        }))
        .unwrap();
        let (post_code, post_resp) =
            route_http(&state, &make_req("POST", "/api/voice/settings", body));
        assert_eq!(post_code, 200);
        assert_eq!(post_resp["tts_voice"], "af_heart");
        assert_eq!(post_resp["speak_replies"], false);
        assert_eq!(post_resp["muted"], true);
        assert!(post_resp.get("base_url").is_none());
        assert!(post_resp.get("model").is_none());

        let (get_code, get_resp) =
            route_http(&state, &make_req("GET", "/api/voice/settings", Vec::new()));
        assert_eq!(get_code, 200);
        assert_eq!(get_resp["tts_voice"], "af_heart");
        assert_eq!(get_resp["speech_rate"], 1.15);
        assert_eq!(get_resp["speak_replies"], false);
        assert_eq!(get_resp["muted"], true);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn http_surfaces_gate_h4_cursor_handoff_and_watch_pair_routes() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "xdive-http-wave1-{}-{seq}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        let state = Arc::new(ServiceState::new(cfg));

        // 1. Gate H4: reject ?token= and ?k= on /v1/surfaces/*
        for (method, path, qs_key, qs_val) in [
            ("GET", "/v1/surfaces/list", "token", "secret"),
            ("GET", "/v1/surfaces/routes", "k", "e2ee_key"),
            ("GET", "/v1/surfaces/cursor-handoff", "token", "abc"),
            ("POST", "/v1/surfaces/share", "TOKEN", "abc"),
            ("POST", "/v1/surfaces/revoke", "K", "xyz"),
            ("POST", "/v1/surfaces/cursor-handoff", "token", "nope"),
        ] {
            let mut req = make_req(method, path, Vec::new());
            req.query.insert(qs_key.to_string(), qs_val.to_string());
            let (code, body) = route_http(&state, &req);
            assert_eq!(code, 400, "{method} {path}?{qs_key}= must return 400");
            assert_eq!(body["error"], "TOKEN_QUERY_FORBIDDEN");
        }

        for path in ["/v1/surfaces/share", "/v1/surfaces/revoke"] {
            let req = make_req("POST", path, br#"{"custom_origin":"http://127.0.0.1:9","client":"person"}"#.to_vec());
            assert_eq!(route_http(&state, &req).0, 403, "{path}");
        }

        let local = json!({"room_id":"kept", "preferred_route_id":"loopback_this_mac_only"});
        state.surfaces_party().dispatch_surface_op(&state, "surface_share", local.as_object().unwrap(), None).unwrap();
        let end = make_req("POST", "/v1/surfaces/revoke", local.to_string().into_bytes());
        assert_eq!(route_http(&state, &end).0, 403);
        let (_, listed) = route_http(&state, &make_req("GET", "/v1/surfaces/list", Vec::new()));
        assert_eq!(listed["room_id"], "kept");
        assert!(listed["host_token"].is_null() && listed["public_url"].is_null() && listed["e2ee_key"].is_null());

        // 2. Cursor handoff POST -> dedupe -> GET with after_seq
        let h1 = serde_json::to_vec(&json!({
            "handoff_id": "ho-1",
            "room_id": "room_ho",
            "from_device_id": "mac-1",
            "to_device_id": "iphone-1",
            "from_edge": "right",
            "to_edge": "left",
            "normalized_y": 0.42,
            "velocity_pt_s": 1150.0,
            "sent_mono_ms": 123456,
            "cursor_skin_id": "titanium-x",
            "peer_id": "peer-a"
        }))
        .unwrap();
        let (c1, r1) = route_http(&state, &make_req("POST", "/v1/surfaces/cursor-handoff", h1.clone()));
        assert_eq!(c1, 200);
        assert_eq!(r1["deduplicated"], false);
        assert_eq!(r1["event"]["seq"], 1);
        assert_eq!(r1["event"]["normalized_y"], 0.42);

        // Duplicate handoff_id is idempotent
        let (c1d, r1d) = route_http(&state, &make_req("POST", "/v1/surfaces/cursor-handoff", h1));
        assert_eq!(c1d, 200);
        assert_eq!(r1d["deduplicated"], true);
        assert_eq!(r1d["event"]["seq"], 1);

        let h2 = serde_json::to_vec(&json!({
            "handoff_id": "ho-2",
            "room_id": "room_ho",
            "from_device_id": "iphone-1",
            "to_device_id": "mac-1",
            "from_edge": "left",
            "to_edge": "right",
            "normalized_y": 1.8, // clamped to 1.0
            "velocity_pt_s": 880.0,
            "sent_mono_ms": 124000
        }))
        .unwrap();
        let (c2, r2) = route_http(&state, &make_req("POST", "/v1/surfaces/cursor-handoff", h2));
        assert_eq!(c2, 200);
        assert_eq!(r2["event"]["seq"], 2);
        assert_eq!(r2["event"]["normalized_y"], 1.0);

        let mut get_all = make_req("GET", "/v1/surfaces/cursor-handoff", Vec::new());
        get_all.query.insert("room_id".to_string(), "room_ho".to_string());
        let (ga_code, ga_body) = route_http(&state, &get_all);
        assert_eq!(ga_code, 200);
        assert_eq!(ga_body["count"], 2);
        assert_eq!(ga_body["latest_seq"], 2);

        let mut get_after = make_req("GET", "/v1/surfaces/cursor-handoff", Vec::new());
        get_after.query.insert("room_id".to_string(), "room_ho".to_string());
        get_after.query.insert("after_seq".to_string(), "1".to_string());
        let (gaf_code, gaf_body) = route_http(&state, &get_after);
        assert_eq!(gaf_code, 200);
        assert_eq!(gaf_body["count"], 1);
        assert_eq!(gaf_body["handoffs"][0]["handoff_id"], "ho-2");

        // 3. Watch-pair HTTP round-trip on both /api and /v1 + revoke via /v1/surfaces/revoke
        let mint_body = serde_json::to_vec(&json!({
            "action": "mint",
            "room_id": "room_wp",
            "room_url": "https://join.goxdive.com/r/room_wp",
            "e2ee_key": "k_wp_test",
            "ttl_s": 120
        }))
        .unwrap();
        let (mc, mr) = route_http(&state, &make_req("POST", "/api/devices/watch-pair", mint_body));
        assert_eq!(mc, 200);
        let code = mr["pair_code"].as_str().unwrap().to_string();
        let tok = mr["watch_room_token"].as_str().unwrap().to_string();

        let redeem_body = serde_json::to_vec(&json!({
            "action": "redeem",
            "pair_code": code,
            "device_name": "Apple Watch"
        }))
        .unwrap();
        let (rc, rr) = route_http(&state, &make_req("POST", "/v1/devices/watch-pair", redeem_body.clone()));
        assert_eq!(rc, 200);
        assert_eq!(rr["watch_room_token"], tok);
        assert_eq!(rr["token_kind"], "room_bearer");

        // Consumed code rejected with 410
        let (rc2, _) = route_http(&state, &make_req("POST", "/v1/devices/watch-pair", redeem_body));
        assert_eq!(rc2, 410);

        // Verify via Authorization: Bearer header
        let mut ver_req = make_req(
            "POST",
            "/v1/devices/watch-pair",
            serde_json::to_vec(&json!({ "action": "verify" })).unwrap(),
        );
        ver_req
            .headers
            .insert("authorization".to_string(), format!("Bearer {tok}"));
        let (vc, vr) = route_http(&state, &ver_req);
        assert_eq!(vc, 200);
        assert_eq!(vr["valid"], true);

        // Revoking the surface room also revokes Watch tokens for that room
        let rev_surf = serde_json::to_vec(&json!({ "room_id": "room_wp" })).unwrap();
        let (rvc, rvr) = route_http(&state, &make_req("POST", "/v1/surfaces/revoke", rev_surf));
        assert_eq!(rvc, 200);
        assert_eq!(rvr["watch_revoked"]["ok"], true);

        let (vc2, _) = route_http(&state, &ver_req);
        assert_eq!(vc2, 410);

        let _ = std::fs::remove_dir_all(&dir);
    }

    fn raw_http_call(
        addr: SocketAddr,
        method: &str,
        path: &str,
        extra_headers: &[(&str, &str)],
        body: &str,
    ) -> (u16, String, String) {
        let mut s = TcpStream::connect(addr).expect("connect service http");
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
    fn omni_unit_http_scopes_media_and_compiles_only_volatile_leases() {
        use crate::compiled_bindings::host_ns;
        use crate::voice::session_ws::realtime::{
            base64_encode,
            tests::{fc_json, fc_ready, fc_send, server_read_client_frame, start_mock_ws},
        };
        use crate::ws::{owner_proof, read_ws_frame_ex, write_ws_frame, WsFrameEx};

        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xomni-{}-{seq}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let owner = "synthetic-omni-owner";
        let mut service = crate::ServiceHandle::start(crate::state::ServiceConfig {
            enable_native_engines: false,
            http_port: 0,
            socket_path: dir.join("c.sock"),
            auto_approve_rules_path: dir.join("rules.json"),
            owner_token: Some(owner.into()),
            ..Default::default()
        })
        .unwrap();
        let addr = service.http_addr();
        let auth = format!("Bearer {owner}");
        let http = |method, path, body: &str| {
            let (status, _, body) =
                raw_http_call(addr, method, path, &[("Authorization", &auth)], body);
            (status, serde_json::from_str::<Value>(&body).unwrap())
        };
        let mut app = TcpStream::connect(addr).unwrap();
        app.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        write!(app, "GET /v1/session HTTP/1.1\r\nHost: {addr}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n").unwrap();
        let mut response = Vec::new();
        while !response.ends_with(b"\r\n\r\n") {
            let mut byte = [0];
            app.read_exact(&mut byte).unwrap();
            response.push(byte[0]);
        }
        assert!(response.starts_with(b"HTTP/1.1 101"));
        let hello = json!({"type": "session.create", "data": {
            "client": "omni harness", "owner_nonce": "omni-harness",
            "owner_proof": owner_proof(owner, "xdive owner app\n", "omni-harness")
        }});
        write_ws_frame(&mut app, 0x1, hello.to_string().as_bytes()).unwrap();
        let round = loop {
            let Some(WsFrameEx::Text(text)) = read_ws_frame_ex(&mut app).unwrap() else {
                panic!("did not receive the authenticated lease session");
            };
            let value: Value = serde_json::from_str(&text).unwrap();
            if value["type"] == "compiled_leases.updated" {
                break value["data"]["round"].as_u64().unwrap();
            }
        };
        let mut jpeg = Vec::new();
        jpeg_encoder::Encoder::new(&mut jpeg, 80)
            .encode(&[10, 20, 30], 1, 1, jpeg_encoder::ColorType::Rgb)
            .unwrap();
        let encoded = base64_encode(&jpeg);
        let payload = |id: &str| {
            let end = host_ns().unwrap();
            json!({
                "session_round": round, "input_id": id,
                "capture_start_ns": end - 1_000_000_000, "capture_end_ns": end, "skew_ms": 33,
                "mic_absent": true, "composite_jpeg_b64": encoded,
                "neutral_facts": {"front_app": "private-facts-canary", "binding_scope": {
                    "actor": "local", "track": "camera/2", "activity_ref": "activity",
                    "surface": "display@1", "grant_revision": 1, "source_feature": "sample.position"
                }},
            })
        };
        let path = "/v1/omni/unit";
        assert_eq!(raw_http_call(addr, "POST", path, &[], "{}").0, 403);
        let mut invalid = payload("invalid");
        invalid["skew_ms"] = json!(33.1);
        assert_eq!(http("POST", path, &invalid.to_string()).0, 400);
        invalid["skew_ms"] = json!(33);
        invalid
            .as_object_mut()
            .unwrap()
            .remove("composite_jpeg_b64");
        assert_eq!(http("POST", path, &invalid.to_string()).0, 400);
        invalid["composite_jpeg_b64"] = json!(base64_encode(&jpeg.repeat(2)));
        assert_eq!(http("POST", path, &invalid.to_string()).0, 400);
        invalid["composite_jpeg_b64"] = json!([encoded, encoded]);
        assert_eq!(http("POST", path, &invalid.to_string()).0, 400);
        let mut stale = payload("stale-session");
        stale["session_round"] = json!(round + 1);
        assert_eq!(http("POST", path, &stale.to_string()).0, 403);

        for (id, intent, mode, status, outcome, wire_status) in [
            ("observe", "draw", None, 200, "observed", "ok"),
            (
                "draw",
                "draw",
                Some("propose_leases"),
                200,
                "installed",
                "ok",
            ),
            ("aim", "aim", Some("propose_leases"), 403, "denied", "error"),
            ("rest", "rest", Some("propose_leases"), 200, "rest", "ok"),
        ] {
            let mock_encoded = encoded.clone();
            let (url, mock) = start_mock_ws(move |mut socket, request| {
                assert!(request.starts_with("GET /backend "));
                let setup = fc_json(&mut socket);
                assert_eq!(setup["payload"]["fc_duplex"], true);
                assert!(setup["payload"]["system"]["segments"][0]["text"]
                    .as_str()
                    .unwrap()
                    .contains("private-facts-canary"));
                fc_ready(&mut socket);
                let unit = fc_json(&mut socket);
                assert_eq!(unit["input"]["input_id"], id);
                assert_eq!(unit["input"]["video_frames"], json!([mock_encoded]));
                assert_eq!(unit["input"]["audio"], base64_encode(&[0; 64_000]));
                fc_send(
                    &mut socket,
                    json!({"type": "response.unit.started", "unit_index": 0, "input_id": id}),
                );
                fc_send(
                    &mut socket,
                    json!({
                        "type": "response.tool_call.done", "unit_index": 0, "tool_call_id": "fc_call_000000",
                        "call": {"name": "propose_reversible_intent", "arguments": {"intent": intent}}
                    }),
                );
                fc_send(
                    &mut socket,
                    json!({"type": "response.unit.committed", "unit_index": 0}),
                );
                assert_eq!(
                    fc_json(&mut socket),
                    json!({
                        "type": "input.tool_result", "tool_call_id": "fc_call_000000",
                        "content": {"status": wire_status}
                    })
                );
                let (opcode, echo) = server_read_client_frame(&mut socket).unwrap();
                assert_eq!(opcode, 0x9);
                write_ws_frame(&mut socket, 0xA, &echo).unwrap();
                let _ = server_read_client_frame(&mut socket);
            });
            // This is the only test that opts the HTTP pipeline into FC.
            let endpoint_var = "XDIVE_LLAMA_CPP_OMNI_FC_URL";
            let previous = std::env::var_os(endpoint_var);
            std::env::set_var(endpoint_var, url.replace("/v1/realtime", "/backend"));
            let mut body = payload(id);
            if let Some(mode) = mode {
                body["mode"] = json!(mode);
            }
            let (code, result) = http("POST", path, &body.to_string());
            if let Some(previous) = previous {
                std::env::set_var(endpoint_var, previous);
            } else {
                std::env::remove_var(endpoint_var);
            }
            assert_eq!(code, status, "{id}: {result}");
            mock.join().unwrap();

            let (_, intentions) = http("GET", "/v1/intentions", "");
            assert_eq!(intentions["schema"], "activity-field.v1");
            let receipt = &intentions["intentions"][0]["locus"]["omni_receipt"];
            assert_eq!(receipt["proposal"], intent);
            assert_eq!(receipt["outcome"], outcome);
            assert_eq!(receipt["backend_receipt_acknowledged"], true);
            assert!(receipt["model_latency_ms"].as_u64().is_some());
            let recorded = intentions.to_string();
            for secret in [
                "audio_pcm_b64",
                "composite_jpeg_b64",
                "private-facts-canary",
                &encoded,
            ] {
                assert!(!recorded.contains(secret));
            }

            let (_, leases) = http("GET", "/v1/leases", "");
            if id == "draw" {
                let lease = &leases["leases"][0];
                assert_eq!(lease["target_action"], "overlay.ink_stroke");
                assert_eq!(lease["phases"], json!(["begin", "move", "end"]));
                assert!(
                    lease["expires_ms"].as_u64().unwrap() - leases["now_ms"].as_u64().unwrap()
                        <= 750
                );
            } else if id == "aim" {
                assert_eq!(result["error"], "Keep Mouse is on.");
                assert_eq!(leases["leases"].as_array().unwrap().len(), 1);
                assert_eq!(leases["leases"][0]["target_action"], "overlay.ink_stroke");
            } else {
                assert_eq!(leases["leases"], json!([]));
            }
            assert!(!dir.join("compiled-bindings.json").exists());
        }
        drop(app);
        service.stop();
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn lease_http_and_control_publish_to_both_websockets_and_keep_mouse_is_owner_only() {
        use crate::ws::{owner_proof, read_ws_frame_ex, write_ws_frame, WsFrameEx};
        use std::io::{BufRead, BufReader};
        use std::os::unix::net::UnixStream;

        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xleases-{}-{seq}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let owner = "lease-test-owner";
        let mut service = crate::ServiceHandle::start(crate::state::ServiceConfig {
            enable_native_engines: false,
            http_port: 0,
            socket_path: dir.join("c.sock"),
            auto_approve_rules_path: dir.join("rules.json"),
            owner_token: Some(owner.into()),
            ..Default::default()
        }).unwrap();
        let addr = service.http_addr();
        let auth = format!("Bearer {owner}");
        let http = |method, path, body: &str| {
            let (status, _, body) = raw_http_call(addr, method, path, &[("Authorization", &auth)], body);
            (status, serde_json::from_str::<Value>(&body).unwrap())
        };
        let socket = |request: Value| {
            let mut stream = UnixStream::connect(service.socket_path()).unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            writeln!(stream, "{request}").unwrap();
            let mut reply = String::new();
            BufReader::new(stream).read_line(&mut reply).unwrap();
            serde_json::from_str::<Value>(&reply).unwrap()
        };
        let open_ws = |path| {
            let mut stream = TcpStream::connect(addr).unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            write!(stream, "GET {path} HTTP/1.1\r\nHost: {addr}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n").unwrap();
            let mut response = Vec::new();
            while !response.ends_with(b"\r\n\r\n") {
                let mut byte = [0];
                stream.read_exact(&mut byte).unwrap();
                response.push(byte[0]);
            }
            assert!(response.starts_with(b"HTTP/1.1 101"));
            stream
        };
        let event = |stream: &mut TcpStream, expected: &str| {
            for _ in 0..64 {
                if let WsFrameEx::Text(text) = read_ws_frame_ex(stream).unwrap().unwrap() {
                    let value: Value = serde_json::from_str(&text).unwrap();
                    if value["type"] == expected {
                        return value["data"].clone();
                    }
                }
            }
            panic!("did not receive {expected}");
        };

        let mut ws = open_ws("/ws");
        event(&mut ws, "state");
        let mut app = open_ws("/v1/session");
        let hello = json!({
            "type": "session.create",
            "data": {
                "client": "lease harness",
                "owner_nonce": "lease-harness",
                "owner_proof": owner_proof(owner, "xdive owner app\n", "lease-harness")
            }
        });
        write_ws_frame(&mut app, 0x1, hello.to_string().as_bytes()).unwrap();
        assert_eq!(event(&mut app, "session.created")["owner"], true);
        let initial = event(&mut app, "compiled_leases.updated");
        assert_eq!(event(&mut ws, "compiled_leases.updated"), initial);
        assert_eq!(initial["leases"], json!([]));

        assert_eq!(raw_http_call(addr, "GET", "/v1/leases", &[], "").0, 403);
        let (code, observed) = http("GET", "/v1/leases", "");
        assert_eq!(code, 200);
        let lease = json!({
            "action": "grant",
            "lease": {
                "lease_id": "live",
                "round": observed["round"],
                "generation": observed["generation"],
                "actor": "test-actor",
                "track": "test-track",
                "activity_ref": "test-activity",
                "surface": "test-display@1",
                "grant_revision": 1,
                "resource": "test-preview",
                "expires_ms": observed["now_ms"].as_u64().unwrap() + 750,
                "source_feature": "test.position",
                "target_action": "test.preview",
                "phases": ["move"],
                "basis": ["test-observation/1"],
                "transfer": {}
            }
        });
        let mut unverified = lease.clone();
        unverified["op"] = json!("compiled_leases");
        unverified["client"] = json!("a-test-guest");
        let denied = socket(unverified);
        assert_eq!(denied["status"], 403, "{denied}");
        let (code, granted) = http("POST", "/v1/leases", &lease.to_string());
        assert_eq!(code, 200, "{granted}");
        let active = event(&mut app, "compiled_leases.updated");
        assert_eq!(event(&mut ws, "compiled_leases.updated"), active);
        assert_eq!(socket(json!({"op": "compiled_leases"}))["value"]["leases"], active["leases"]);
        assert_eq!(active["leases"][0]["lease_id"], "live");
        let expired = event(&mut app, "compiled_leases.updated");
        assert_eq!(event(&mut ws, "compiled_leases.updated"), expired);
        assert_eq!(expired["leases"], json!([]));
        assert_eq!(expired["generation"].as_u64().unwrap(), active["generation"].as_u64().unwrap() + 1);
        assert!(!dir.join("compiled-bindings.json").exists());

        let keep_mouse = || http("GET", "/v1/settings?key=keep_mouse", "").1["value"].clone();
        let before = keep_mouse();
        assert_eq!(before, true);
        for request in [
            json!({"action": "set", "key": "keep_mouse", "value": false}),
            json!({"action": "reset", "key": "keepMouse"}),
            json!({"action": "batch", "values": {"hands_enabled": true, "keep-mouse": false}}),
        ] {
            for path in ["/v1/settings", "/api/settings"] {
                assert_eq!(http("POST", path, &request.to_string()).0, 403, "{request}");
                assert_eq!(keep_mouse(), before);
            }
            let mut control = request;
            control["op"] = json!("user_settings");
            control["client"] = json!("a-test-guest");
            assert_eq!(socket(control)["status"], 403);
        }
        let batch = json!([{"action": "reset", "key": "settings.keep_mouse"}]);
        assert_eq!(http("POST", "/v1/settings", &batch.to_string()).0, 403);
        assert_eq!(keep_mouse(), before);
        assert!(!dir.join("user-settings.json").exists());

        let (_, current) = http("GET", "/v1/leases", "");
        let mut next = lease;
        next["op"] = json!("compiled_leases");
        next["lease"]["lease_id"] = json!("before-disconnect");
        next["lease"]["generation"] = current["generation"].clone();
        next["lease"]["expires_ms"] = json!(current["now_ms"].as_u64().unwrap() + 750);
        let granted = socket(next);
        assert_eq!(granted["value"]["ok"], true, "{granted}");
        let live = event(&mut ws, "compiled_leases.updated");
        assert_eq!(event(&mut app, "compiled_leases.updated"), live);
        drop(app);
        let disconnected = event(&mut ws, "compiled_leases.updated");
        assert_eq!(disconnected["leases"], json!([]));
        assert_ne!(disconnected["round"], live["round"]);
        drop(ws);
        service.stop();
        std::fs::remove_dir_all(dir).unwrap();
    }


    #[test]
    fn http_post_mcp_streamable_handles_init_notify_list_and_call() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xm-{}-{seq}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        let mut handle = crate::ServiceHandle::start(cfg).expect("start service");
        let addr = handle.http_addr();

        // 1. OPTIONS /mcp answers without inviting other websites in
        let (opt_code, opt_head, _) = raw_http_call(addr, "OPTIONS", "/mcp", &[], "");
        assert_eq!(opt_code, 204);
        assert!(!opt_head.to_ascii_lowercase().contains("access-control-"));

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
            crate::state::SERVICE_NAME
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

        // 6. tools/list returns every tool
        let list_req = json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/list" });
        let (list_code, _, list_body) =
            raw_http_call(addr, "POST", "/mcp", &[], &list_req.to_string());
        assert_eq!(list_code, 200);
        let list_val: Value = serde_json::from_str(&list_body).unwrap();
        let tools = list_val["result"]["tools"].as_array().expect("tools array");
        assert_eq!(tools.len(), crate::mcp_stdio::tools_for(true).count());
        let names: Vec<&str> = tools
            .iter()
            .filter_map(|t| t["name"].as_str())
            .collect();
        for required in [
            "xdive_observe",
            "xdive_act",
            "xdive_mark",
            "xdive_show",
            "xdive_decide",
            "xdive_set_target",
            "xdive_actors",
            "xdive_decisions",
            "xdive_surface_share",
            "xdive_party_status",
            "xdive_drop_send",
            "voice__list_stack",
            "voice__configure_stack",
            "voice__register_engine",
        ] {
            assert!(names.contains(&required), "missing tool {required}");
        }

        // 7. tools/call routes live over the service's Unix control socket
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
        let said = call_val["result"]["content"][0]["text"].as_str().unwrap_or("");
        assert!(said.ends_with("Nobody else is here."), "{said}");

        // 8. tools/call with bad argument returns structured isError: true
        let bad_tool_req = json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": { "name": "xdive_act", "arguments": { "lines": [] } }
        });
        let (bt_code, _, bt_body) =
            raw_http_call(addr, "POST", "/mcp", &[], &bad_tool_req.to_string());
        assert_eq!(bt_code, 200);
        let bt_val: Value = serde_json::from_str(&bt_body).unwrap();
        assert_eq!(bt_val["result"]["isError"], true);
        let err_msg = bt_val["result"]["content"][0]["text"].as_str().unwrap_or("");
        assert!(err_msg.contains("Give at least one line"), "unexpected error: {err_msg}");

        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn other_websites_are_refused_and_the_apps_own_pages_are_served() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xor-{}-{seq}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        let mut handle = crate::ServiceHandle::start(cfg).expect("start service");
        let addr = handle.http_addr();
        let own = format!("http://{addr}");
        let ws: [(&str, &str); 3] = [
            ("Upgrade", "websocket"),
            ("Connection", "Upgrade"),
            ("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="),
        ];

        for origin in ["https://example.com", "null", "http://127.0.0.1:1", "http://localhost.example.com"] {
            for (method, path) in [("GET", "/v1/surfaces/list"), ("POST", "/mcp"), ("DELETE", "/api/app-notes"), ("OPTIONS", "/mcp")] {
                let (code, head, _) = raw_http_call(addr, method, path, &[("Origin", origin)], "");
                assert_eq!(code, 403, "{method} {path} from {origin}");
                assert!(!head.to_ascii_lowercase().contains("access-control-"));
            }
            for path in ["/ws", "/v1/session"] {
                let mut headers = ws.to_vec();
                headers.push(("Origin", origin));
                assert_eq!(raw_http_call(addr, "GET", path, &headers, "").0, 403, "{path} from {origin}");
            }
        }
        // A website whose name was pointed at this computer: Host and Origin agree, but the name is not ours.
        // The later Host line replaces the test client's own.
        let rebound = [("Host", "example.com:8765"), ("Origin", "http://example.com:8765")];
        assert_eq!(raw_http_call(addr, "GET", "/api/state", &rebound, "").0, 403);
        assert_eq!(raw_http_call(addr, "GET", "/api/state", &rebound[..1], "").0, 403);

        for headers in [&[][..], &[("Origin", own.as_str())][..]] {
            let (code, _, body) = raw_http_call(addr, "GET", "/v1/surfaces/list", headers, "");
            assert_eq!(code, 200);
            for key in ["host_token", "e2ee_key", "host_url", "invites"] {
                assert!(!body.contains(&format!("\"{key}\"")), "{key} left the control socket");
            }
        }
        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn http_post_mcp_enforces_bearer_token_when_service_token_configured() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xmt-{}-{seq}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        cfg.token = Some("unit-test-token-value-with-32-plus-chars".to_string());
        let mut handle = crate::ServiceHandle::start(cfg).expect("start service");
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
        let voices = |_: &crate::endpoint_cfg::stand_in::Question| (200, br#"{ "voices": ["mine-ann", "mine-ben"] }"#.to_vec());
        let mine = json!({ "id": "mine", "label": "Mine", "by_person": true, "default_base_url": crate::endpoint_cfg::stand_in::server_at("127.0.0.1", voices).0 });
        std::fs::write(dir.join("custom-voice-engines.json"), json!({ "tts_engines": [mine] }).to_string()).unwrap();
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        cfg.owner_token = Some("o".repeat(64));
        let mut handle = crate::ServiceHandle::start(cfg).expect("start service");
        let addr = handle.http_addr();

        let hearer = crate::voice::hears_with::stand_in::Hearer::new("v3", true);
        handle.state().voice_runtime().stt_registry().stand_in("parakeet-tdt-0.6b-v3", hearer);

        // 1. GET /api/voice-stack returns dynamic STT, TTS, AI interruption modes & active state.
        let (g_code, _, g_body) = raw_http_call(addr, "GET", "/api/voice-stack", &[], "");
        assert_eq!(g_code, 200);
        let g_val: Value = serde_json::from_str(&g_body).unwrap();
        assert_eq!(g_val["ok"], true);
        assert!(g_val["stt_engines"].as_array().unwrap().len() >= 1);
        assert!(g_val["tts_engines"].as_array().unwrap().iter().any(|e| e["id"] == "mine" && e["reachable"] == true));
        let modes = g_val["ai_interruption_modes"].as_array().unwrap();
        assert!(modes.iter().any(|m| m["id"] == "polite"));
        assert!(modes.iter().any(|m| m["id"] == "watchful"));
        assert!(modes.iter().any(|m| m["id"] == "banter"));

        // 2. POST /api/voice-stack from the person's own app merges a partial patch & hot-reloads without service restart.
        let owner = format!("Bearer {}", "o".repeat(64));
        let patch = json!({
            "stt_engine_id": "parakeet-tdt-0.6b-v3",
            "tts_engine_id": "mine",
            "tts_voice": "ben",
            "ai_interruption_mode": "banter"
        });
        let (p_code, _, p_body) = raw_http_call(addr, "POST", "/api/voice-stack", &[("Authorization", &owner)], &patch.to_string());
        assert_eq!(p_code, 200);
        let p_val: Value = serde_json::from_str(&p_body).unwrap();
        assert_eq!(p_val["changed_by_other"], Value::Null);
        assert_eq!(p_val["active"]["stt_engine_id"], "parakeet-tdt-0.6b-v3");
        assert_eq!(p_val["active"]["tts_engine_id"], "mine");
        assert_eq!(p_val["active"]["tts_voice"], "mine-ben");
        assert_eq!(p_val["active"]["ai_interruption_mode"], "banter");

        // 3. Subsequent GET preserves the updated active selections.
        let (g2_code, _, g2_body) = raw_http_call(addr, "GET", "/api/voice-stack", &[], "");
        assert_eq!(g2_code, 200);
        let g2_val: Value = serde_json::from_str(&g2_body).unwrap();
        assert_eq!(g2_val["active"]["ai_interruption_mode"], "banter");
        assert_eq!(g2_val["active"]["tts_voice"], "mine-ben");

        // 4. Unknown interruption mode returns 400 cleanly.
        let (bad_code, _, _) = raw_http_call(
            addr,
            "POST",
            "/api/voice-stack",
            &[],
            &json!({ "ai_interruption_mode": "nonexistent_mode" }).to_string(),
        );
        assert_eq!(bad_code, 400);

        // 5. Any local program can add and pick models, with a notice that only the person's own app can answer.
        // Foreign origins stay refused on every voice-stack route.
        let (code, _, body) = raw_http_call(addr, "GET", "/api/voice-stack/thinks-with", &[], "");
        let offered: Value = serde_json::from_str(&body).unwrap();
        assert_eq!((code, &offered["active"]["pick"], &offered["own"]), (200, &Value::Null, &json!([])));
        assert!(offered["this_mac"]["name"].is_string() && offered["makers"].is_array(), "{offered}");
        let server = json!({ "kind": "voice_engine", "id": "near", "base_url": "ws://127.0.0.1:9/live", "wire_dialect": "openai_realtime_ws", "transport_adapter_id": "near-alias" });
        assert_eq!(raw_http_call(addr, "POST", "/api/voice-stack/register", &[], &server.to_string()).0, 200);
        let pick = json!({ "voice_engine_id": "near-alias" }).to_string();
        assert_eq!(raw_http_call(addr, "POST", "/api/voice/settings", &[], &pick).0, 200);
        assert_ne!(handle.state().voice_runtime().resolve_voice_engine_entry(None).unwrap()["id"], "near");
        let (pick_code, _, pick_body) = raw_http_call(addr, "POST", "/v1/voice-stack", &[], &pick);
        assert_eq!(pick_code, 200, "{pick_body}");
        let pick_val: Value = serde_json::from_str(&pick_body).unwrap();
        assert_eq!(handle.state().voice_runtime().resolve_voice_engine_entry(None).unwrap()["id"], "near");
        assert_eq!(pick_val["changed_by_other"]["by"], "An app on this Mac");
        assert_eq!(pick_val["changed_by_other"]["text"], "An app on this Mac picked near to talk with you live.");

        // Non-owner cannot answer or clear the notice; owner takes it back with the matching mark, and a broadcast carries both.
        let (ws_id, ws_rx) = handle.state().subscribe_ws();
        let pick_mark = pick_val["changed_by_other"]["mark"].as_str().unwrap().to_string();
        assert_eq!(raw_http_call(addr, "POST", "/v1/voice-stack/change", &[], &json!({ "take_back": true, "mark": pick_mark }).to_string()).0, 403);
        let (back_code, _, back_body) = raw_http_call(addr, "POST", "/v1/voice-stack/change", &[("Authorization", &owner)], &json!({ "take_back": true, "mark": pick_mark }).to_string());
        assert_eq!(back_code, 200, "{back_body}");
        assert_eq!(serde_json::from_str::<Value>(&back_body).unwrap()["changed_by_other"], Value::Null);
        let ws_msg: Value = serde_json::from_str(&ws_rx.recv_timeout(Duration::from_secs(2)).unwrap()).unwrap();
        assert_eq!((&ws_msg["type"], &ws_msg["voice_stack"]["changed_by_other"]), (&json!("voice_stack:updated"), &Value::Null));
        handle.state().unsubscribe_ws(ws_id);
        assert_ne!(handle.state().voice_runtime().resolve_voice_engine_entry(None).unwrap()["id"], "near");

        // Taking an alias or existing id with another address is refused for everybody.
        let another = json!({ "kind": "voice_engine", "id": "near-alias", "base_url": "ws://127.0.0.1:10/live", "wire_dialect": "openai_realtime_ws" });
        assert_eq!(raw_http_call(addr, "POST", "/v1/voice-stack/register", &[], &another.to_string()).0, 400);
        assert_eq!(raw_http_call(addr, "POST", "/v1/voice-stack/register", &[("Authorization", &owner)], &another.to_string()).0, 400);

        // Remote maker can be registered by a local non-owner, and foreign Origin is refused everywhere.
        let away = json!({ "kind": "maker", "id": "mine", "label": "Mine", "base_url": "https://models.example.com/v1" }).to_string();
        assert_eq!(raw_http_call(addr, "POST", "/v1/voice-stack/register", &[], &away).0, 200);
        for path in ["/v1/voice-stack", "/v1/voice-stack/register", "/v1/voice-stack/change"] {
            assert_eq!(raw_http_call(addr, "POST", path, &[("Origin", "https://evil.example.com")], "{}").0, 403, "{path}");
        }

        // 6. MCP (POST /mcp) can add, pick, and remove a remote voice engine too.
        let mcp_call = |id: u64, name: &str, args: Value| {
            let body = json!({ "jsonrpc": "2.0", "id": id, "method": "tools/call", "params": { "name": name, "arguments": args } });
            let (c, _, b) = raw_http_call(addr, "POST", "/mcp", &[], &body.to_string());
            assert_eq!(c, 200, "{b}");
            serde_json::from_str::<Value>(&b).unwrap()
        };
        let r1 = mcp_call(10, "voice__register_engine", json!({
            "kind": "voice_engine", "id": "mcp-far", "base_url": "wss://10.0.0.4/live",
            "wire_dialect": "openai_realtime_ws", "select": true
        }));
        assert_eq!(r1["result"]["isError"], false, "{r1}");
        let r1_text = r1["result"]["content"][0]["text"].as_str().unwrap();
        assert!(r1_text.contains("your server at 10.0.0.4"), "{r1_text}");
        let r2 = mcp_call(11, "voice__register_engine", json!({ "kind": "voice_engine", "id": "mcp-far", "remove": true }));
        assert_eq!(r2["result"]["isError"], false, "{r2}");
        let mcp_mark = handle.state().voice_runtime().voice_stack_status()["changed_by_other"]["mark"].as_str().unwrap().to_string();
        assert_eq!(raw_http_call(addr, "POST", "/v1/voice-stack/change", &[("Authorization", &owner)], &json!({ "take_back": false, "mark": mcp_mark }).to_string()).0, 200);

        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Points 1 & 6: an answer counts only for the mark the person saw (surviving restart), returning current state on mismatch;
    /// and `/v1/voice-stack/change` + `/api/voice-stack/change` return 405 on wrong methods like their sisters.
    #[test]
    fn http_voice_stack_answer_requires_matching_mark_and_rejects_wrong_methods() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xvs-mark-{}-{seq}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        cfg.owner_token = Some("o".repeat(64));
        let mut handle = crate::ServiceHandle::start(cfg).expect("start service");
        let addr = handle.http_addr();
        let owner = format!("Bearer {}", "o".repeat(64));

        handle.state().voice_runtime().stt_registry().stand_in(
            "parakeet-ultra",
            crate::voice::hears_with::stand_in::Hearer::new("ultra", true),
        );
        handle.state().voice_runtime().stt_registry().stand_in(
            "parakeet-tdt-0.6b-v3",
            crate::voice::hears_with::stand_in::Hearer::new("v3", true),
        );

        // Point 6: GET on /v1/voice-stack/change and /api/voice-stack/change returns 405 (not 404).
        for path in ["/v1/voice-stack/change", "/api/voice-stack/change"] {
            let (code, _, _) = raw_http_call(addr, "GET", path, &[], "");
            assert_eq!(code, 405, "{path} must return 405 for GET");
        }

        // Emma adds and picks a live engine -> waiting change gets a non-empty mark that survives a restart.
        let emma_live = json!({
            "kind": "voice_engine",
            "id": "far",
            "base_url": "wss://10.0.0.4/live",
            "wire_dialect": "openai_realtime_ws",
            "select": true
        });
        let s1 = handle
            .state()
            .register_voice_engine(emma_live.as_object().unwrap(), Some("Emma"))
            .unwrap();
        let mark1 = s1["changed_by_other"]["mark"]
            .as_str()
            .expect("changed_by_other must carry a mark")
            .to_string();
        assert!(!mark1.is_empty());

        let cfg_path = handle.state().voice_runtime().coordinator_config_path().to_path_buf();
        let reopened = crate::voice::VoiceRuntime::new_with_config_path(
            vec![dir.clone()],
            handle.state().voice_runtime().tts_echo().clone(),
            cfg_path,
        );
        assert_eq!(
            reopened.voice_stack_status()["changed_by_other"]["mark"],
            json!(mark1),
            "mark must survive a restart"
        );

        // While Emma's notice is on screen, Juno changes who hears -> mark becomes new.
        let s2 = handle
            .state()
            .configure_voice_stack(
                json!({ "stt_engine_id": "parakeet-tdt-0.6b-v3" }).as_object().unwrap(),
                Some("Juno"),
            )
            .unwrap();
        let mark2 = s2["changed_by_other"]["mark"]
            .as_str()
            .expect("changed_by_other must carry a new mark")
            .to_string();
        assert_ne!(mark2, mark1, "mark must change after every update");

        // Pressing Keep or Take it back for Emma's notice (stale mark) or with no mark is refused (409)
        // and returns the current state without keeping or taking back anything.
        for body in [
            json!({ "take_back": false, "mark": mark1 }),
            json!({ "take_back": true, "mark": mark1 }),
            json!({ "take_back": true }),
            json!({ "take_back": false }),
        ] {
            let (code, _, raw) = raw_http_call(
                addr,
                "POST",
                "/v1/voice-stack/change",
                &[("Authorization", &owner)],
                &body.to_string(),
            );
            assert_eq!(code, 409, "stale/missing mark must be refused: {body} -> {raw}");
            let val: Value = serde_json::from_str(&raw).unwrap();
            assert_eq!(val["ok"], false);
            assert_eq!(val["changed_by_other"]["mark"], json!(mark2));
            assert_eq!(val["active"]["voice_engine_id"], "far");
            assert_eq!(val["active"]["stt_engine_id"], "parakeet-tdt-0.6b-v3");
        }

        // Answering with the current mark succeeds and takes back both changes.
        let (ok_code, _, ok_raw) = raw_http_call(
            addr,
            "POST",
            "/v1/voice-stack/change",
            &[("Authorization", &owner)],
            &json!({ "take_back": true, "mark": mark2 }).to_string(),
        );
        assert_eq!(ok_code, 200, "{ok_raw}");
        let ok_val: Value = serde_json::from_str(&ok_raw).unwrap();
        assert_eq!(ok_val["changed_by_other"], Value::Null);
        assert_ne!(ok_val["active"]["voice_engine_id"], "far");
        assert_ne!(ok_val["active"]["stt_engine_id"], "parakeet-tdt-0.6b-v3");

        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn http_and_socket_memory_facts_dream_clear_and_voice_lexicon() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xmem-{}-{seq}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        let mut handle = crate::ServiceHandle::start(cfg).expect("start service");
        handle
            .state()
            .voice_runtime()
            .stt_registry()
            .set_lexicon_path(dir.join("personal-lexicon.json"));
        let addr = handle.http_addr();

        // 1. POST /api/memory/facts (two facts with same subject + one password-app block)
        let (c1, _, b1) = raw_http_call(
            addr,
            "POST",
            "/api/memory/facts",
            &[],
            &json!({
                "session_id": "s1",
                "app_name": "Xcode",
                "window_title": "xDive",
                "fact_text": "Release status: building v1",
                "frame_hash": "fh1",
                "captured_at_ms": 1000,
                "wal_seq": 1
            })
            .to_string(),
        );
        assert_eq!(c1, 200);
        assert_eq!(serde_json::from_str::<Value>(&b1).unwrap()["outcome"]["status"], "stored");

        let (c2, _, b2) = raw_http_call(
            addr,
            "POST",
            "/api/memory/facts",
            &[],
            &json!({
                "session_id": "s1",
                "app_name": "Xcode",
                "window_title": "xDive",
                "fact_text": "Release status: shipped v2",
                "frame_hash": "fh2",
                "captured_at_ms": 2000,
                "wal_seq": 2
            })
            .to_string(),
        );
        assert_eq!(c2, 200);
        assert_eq!(serde_json::from_str::<Value>(&b2).unwrap()["outcome"]["status"], "stored");

        let (cb, _, bb) = raw_http_call(
            addr,
            "POST",
            "/api/memory/facts",
            &[],
            &json!({
                "app_name": "1Password",
                "window_title": "Private",
                "fact_text": "should never store"
            })
            .to_string(),
        );
        assert_eq!(cb, 200);
        assert_eq!(
            serde_json::from_str::<Value>(&bb).unwrap()["outcome"]["status"],
            "blocked_sensitive_app"
        );

        // 2. POST /api/memory/dream consolidates v1 -> superseded by v2
        let (cd, _, bd) = raw_http_call(addr, "POST", "/api/memory/dream", &[], "{}");
        assert_eq!(cd, 200);
        let dream_val: Value = serde_json::from_str(&bd).unwrap();
        assert_eq!(dream_val["report"]["scanned"], 2);
        assert_eq!(dream_val["report"]["consolidated"], 1);
        assert_eq!(dream_val["report"]["active_remaining"], 1);

        // 3. GET /api/memory/facts?q=Release&limit=5 returns only active v2
        let (cg, _, bg) = raw_http_call(addr, "GET", "/api/memory/facts?q=Release&limit=5", &[], "");
        assert_eq!(cg, 200);
        let get_val: Value = serde_json::from_str(&bg).unwrap();
        assert_eq!(get_val["count"], 1);
        assert!(get_val["facts"][0]["fact_text"].as_str().unwrap().contains("shipped v2"));

        // 4. DELETE /api/memory/facts clears store
        let (cdel, _, bdel) = raw_http_call(addr, "DELETE", "/api/memory/facts", &[], "");
        assert_eq!(cdel, 200);
        assert_eq!(serde_json::from_str::<Value>(&bdel).unwrap()["cleared"], 2);

        // 5. Socket ops round-trip: memory_store_fact -> memory_search -> memory_dream -> memory_clear
        let st_req = json!({
            "op": "memory_store_fact",
            "session_id": "s2",
            "app_name": "Notes",
            "window_title": "Brand",
            "fact_text": "Ethos launch copy ready",
            "frame_hash": "sf1",
            "captured_at_ms": 3000,
            "wal_seq": 1
        });
        let r_store = crate::socket::dispatch_op(
            handle.state(),
            "memory_store_fact",
            st_req.as_object().unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(r_store["outcome"]["status"], "stored");
        let r_search = crate::socket::dispatch_op(
            handle.state(),
            "memory_search",
            json!({ "op": "memory_search", "q": "Ethos launch", "limit": 5 })
                .as_object()
                .unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(r_search["count"], 1);
        let r_dream = crate::socket::dispatch_op(
            handle.state(),
            "memory_dream",
            json!({ "op": "memory_dream" }).as_object().unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(r_dream["report"]["active_remaining"], 1);
        let r_clear = crate::socket::dispatch_op(
            handle.state(),
            "memory_clear",
            json!({ "op": "memory_clear" }).as_object().unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(r_clear["cleared"], 1);

        // 6. GET / POST /api/voice/lexicon
        let (lc1, _, lb1) = raw_http_call(addr, "GET", "/api/voice/lexicon", &[], "");
        assert_eq!(lc1, 200);
        assert_eq!(serde_json::from_str::<Value>(&lb1).unwrap()["ok"], true);

        let (lc2, _, lb2) = raw_http_call(
            addr,
            "POST",
            "/api/voice/lexicon",
            &[],
            &json!({
                "terms": ["Ethös", "Trillion X", "xDive", "Federer"],
                "replacements": { "ex dive": "xDive" }
            })
            .to_string(),
        );
        assert_eq!(lc2, 200);
        let lv2: Value = serde_json::from_str(&lb2).unwrap();
        assert_eq!(lv2["loaded"], true);
        assert_eq!(lv2["terms"].as_array().unwrap().len(), 4);
        assert_eq!(
            handle
                .state()
                .voice_runtime()
                .stt_registry()
                .apply_lexicon("ethos and ex dive with federer"),
            "Ethös and xDive with Federer"
        );

        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn w1_w2_http_crud_identity_presets_teams_selected_custom_and_catalog_import() {
        let dir = std::env::temp_dir().join(format!(
            "xdive-w1-w2-http-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("control.sock");
        cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        let mut handle = crate::ServiceHandle::start(cfg).unwrap();
        let addr = handle.http_addr();

        // 1. POST /api/peers/{id}/identity
        let (c1, _, b1) = raw_http_call(
            addr,
            "POST",
            "/api/peers/agy%3A7540c7ed-33d6-49d5-afe5-806169cb5839/identity",
            &[],
            &json!({ "name": "Robbie", "pinned": true }).to_string(),
        );
        assert_eq!(c1, 200, "body={b1}");
        let j1: Value = serde_json::from_str(&b1).unwrap();
        assert_eq!(j1["identity"]["call_name"], "Robbie");
        assert_eq!(j1["identity"]["name_locked"], true);

        // 2. GET / PUT / DELETE /api/peer-presets
        let (c2, _, b2) = raw_http_call(
            addr,
            "PUT",
            "/api/peer-presets",
            &[],
            &json!({
                "id": "peer-preset:test-emma",
                "name": "Test Emma",
                "harness_kind": "stream",
                "engine_id": "openai_gpt_live_1_2",
                "context_profile": { "mode": "none" }
            })
            .to_string(),
        );
        assert_eq!(c2, 200, "body={b2}");
        let (c2g, _, b2g) = raw_http_call(addr, "GET", "/api/peer-presets", &[], "");
        assert_eq!(c2g, 200);
        let j2g: Value = serde_json::from_str(&b2g).unwrap();
        assert!(j2g["peers"].as_array().unwrap().iter().any(|p| p["id"] == "peer-preset:test-emma"));

        // 3. PUT / GET / POST join / DELETE /api/teams
        let (c3, _, b3) = raw_http_call(
            addr,
            "PUT",
            "/api/teams",
            &[],
            &json!({
                "id": "team:ship",
                "slug": "ship",
                "name": "Ship Squad",
                "members": [{ "peer_id": "peer-preset:test-emma", "role_label": "Voice Lead", "auto_join": true }]
            })
            .to_string(),
        );
        assert_eq!(c3, 200, "body={b3}");
        let (c3j, _, b3j) = raw_http_call(addr, "POST", "/api/teams/team%3Aship/join", &[], "{}");
        assert_eq!(c3j, 200, "body={b3j}");
        let j3j: Value = serde_json::from_str(&b3j).unwrap();
        assert_eq!(j3j["count"], 1);
        let (c3d, _, _) = raw_http_call(addr, "DELETE", "/api/teams/team%3Aship", &[], "");
        assert_eq!(c3d, 200);
        let (c2d, _, _) = raw_http_call(addr, "DELETE", "/api/peer-presets/peer-preset%3Atest-emma", &[], "");
        assert_eq!(c2d, 200);

        // 5. POST /api/custom-adapters + POST /api/peer-catalog/import (and FORBIDDEN_SECRET_KEYS reject)
        let (c5bad, _, _) = raw_http_call(
            addr,
            "POST",
            "/api/custom-adapters",
            &[],
            &json!({ "id": "bad", "api_key": "sk-1234" }).to_string(),
        );
        assert_eq!(c5bad, 400);

        let (c5ok, _, b5ok) = raw_http_call(
            addr,
            "POST",
            "/api/custom-adapters",
            &[],
            &json!({
                "id": "custom-reactive-v9",
                "name": "Reactive V9",
                "harness_kind": "continuous-reactive-v9",
                "capabilities": ["telemetry_stream"]
            })
            .to_string(),
        );
        assert_eq!(c5ok, 200, "body={b5ok}");
        let j5ok: Value = serde_json::from_str(&b5ok).unwrap();
        assert!(j5ok["catalog"]["groups"]
            .as_array()
            .unwrap()
            .iter()
            .any(|g| g["kind"] == "continuous-reactive-v9"));

        let (c6, _, b6) = raw_http_call(
            addr,
            "POST",
            "/api/peer-catalog/import",
            &[],
            &json!({
                "pack_id": "team-pack",
                "adapters": [{ "id": "pack-agent", "name": "Pack Agent", "harness_kind": "robot" }]
            })
            .to_string(),
        );
        assert_eq!(c6, 200, "body={b6}");
        let j6: Value = serde_json::from_str(&b6).unwrap();
        assert!(j6["catalog"]["groups"]
            .as_array()
            .unwrap()
            .iter()
            .any(|g| g["kind"] == "robot"));

        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn visual_sources_http_requires_owner_token_and_valid_stream_lease() {
        let seq = HTTP_TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xdive-http-vs-{}-{seq}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("computers.json"),
            serde_json::to_string(&json!([
                { "name": "Mac 2", "ssh": ["/usr/bin/ssh", "mac2.local"], "screen": true }
            ]))
            .unwrap(),
        )
        .unwrap();

        let owner = "s".repeat(64);
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        cfg.owner_token = Some(owner.clone());
        let mut handle = crate::ServiceHandle::start(cfg).expect("start service");
        let addr = handle.http_addr();
        let auth = format!("Bearer {owner}");

        // 1. Unauthenticated /v1/sources and /v1/sources/lease are rejected with 403
        let (c_noauth, _, _) = raw_http_call(addr, "GET", "/v1/sources", &[], "");
        assert_eq!(c_noauth, 403);
        let (c_lease_noauth, _, _) = raw_http_call(
            addr,
            "POST",
            "/v1/sources/lease",
            &[],
            &json!({ "source_id": "own-computer:mac2-local:screen", "use": "record" }).to_string(),
        );
        assert_eq!(c_lease_noauth, 403);

        // 2. Authenticated GET /v1/sources returns OutputSink-aligned envelope
        let (c_ok, _, b_ok) = raw_http_call(addr, "GET", "/v1/sources", &[("Authorization", auth.as_str())], "");
        assert_eq!(c_ok, 200, "body={b_ok}");
        let j_ok: Value = serde_json::from_str(&b_ok).unwrap();
        assert_eq!(j_ok["ok"], true);
        assert_eq!(j_ok["sources"][0]["source_id"], "own-computer:mac2-local:screen");

        // 3. Stream endpoint without lease is rejected (401); wrong lease is rejected (403)
        let (c_nolease, _, _) = raw_http_call(addr, "GET", "/v1/sources/own-computer%3Amac2-local%3Ascreen/stream.mjpeg", &[], "");
        assert_eq!(c_nolease, 401);
        let (c_badlease, _, _) = raw_http_call(addr, "GET", "/v1/sources/own-computer%3Amac2-local%3Ascreen/stream.mjpeg?lease=bogus", &[], "");
        assert_eq!(c_badlease, 403);

        // 4. Issue lease, renew it, and revoke it via DELETE /v1/sources/lease/{token}
        let (c_l, _, b_l) = raw_http_call(
            addr,
            "POST",
            "/v1/sources/lease",
            &[("Authorization", auth.as_str())],
            &json!({ "source_id": "own-computer:mac2-local:screen", "use": "record" }).to_string(),
        );
        assert_eq!(c_l, 200, "body={b_l}");
        let j_l: Value = serde_json::from_str(&b_l).unwrap();
        let tok = j_l["lease_token"].as_str().unwrap();

        let (c_ren, _, b_ren) = raw_http_call(
            addr,
            "POST",
            &format!("/v1/sources/lease/{tok}/renew"),
            &[("Authorization", auth.as_str())],
            &json!({ "ttl_ms": 180_000 }).to_string(),
        );
        assert_eq!(c_ren, 200, "body={b_ren}");

        let (c_del, _, b_del) = raw_http_call(
            addr,
            "DELETE",
            &format!("/v1/sources/lease/{tok}"),
            &[("Authorization", auth.as_str())],
            "",
        );
        assert_eq!(c_del, 200, "body={b_del}");
        let j_del: Value = serde_json::from_str(&b_del).unwrap();
        assert_eq!(j_del["revoked"], true);

        // 5. Revoked lease is immediately rejected on stream endpoint and renew
        let (c_rev, _, _) = raw_http_call(
            addr,
            "GET",
            &format!("/v1/sources/own-computer%3Amac2-local%3Ascreen/stream.mjpeg?lease={tok}"),
            &[],
            "",
        );
        assert_eq!(c_rev, 403);

        handle.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
