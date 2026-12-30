//! Mountable token-gated HTTP route handlers + standalone loopback HTTP/1.1 servers
//! (`serve_page.py`, `room_serve.py`, `watch_server.py` parity).
//!
//! Ready to mount directly into `xdive-service/src/http.rs` via `HttpRequest` / `HttpResponse`
//! OR run standalone on `127.0.0.1` via `start_room_server` / `start_watch_server`.

use crate::config::RoomServerConfig;
use crate::error::RoomError;
use crate::room_comments::{keep_comment, KeepCommentOptions};
use crate::room_page::{build_room_page, escape_html};
use crate::token::{
    constant_time_token_eq, generate_token, parse_form_urlencoded, validate_loopback_host,
    validate_same_origin,
};
use crate::watch::{
    build_job_payload, default_progress_on, is_valid_job_id, WatchStore, WATCH_PAGE_HTML,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

#[cfg(unix)]
use std::os::unix::fs::DirBuilderExt;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HttpRequest {
    pub method: String,
    pub path: String,
    #[serde(default)]
    pub query: BTreeMap<String, String>,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub body: Vec<u8>,
}

impl HttpRequest {
    pub fn header(&self, name: &str) -> Option<&str> {
        let lower = name.to_ascii_lowercase();
        self.headers
            .iter()
            .find(|(k, _)| k.to_ascii_lowercase() == lower)
            .map(|(_, v)| v.as_str())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HttpResponse {
    pub status: u16,
    pub content_type: String,
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
}

impl HttpResponse {
    pub fn html(status: u16, body: impl Into<String>, csp: &str, location: Option<String>) -> Self {
        let mut headers = BTreeMap::new();
        headers.insert("Cache-Control".to_string(), "no-store".to_string());
        headers.insert("Content-Security-Policy".to_string(), csp.to_string());
        headers.insert("X-Content-Type-Options".to_string(), "nosniff".to_string());
        if let Some(loc) = location {
            headers.insert("Location".to_string(), loc);
        }
        Self {
            status,
            content_type: "text/html; charset=utf-8".to_string(),
            headers,
            body: body.into().into_bytes(),
        }
    }

    pub fn text(status: u16, body: impl Into<String>) -> Self {
        let mut headers = BTreeMap::new();
        headers.insert("Cache-Control".to_string(), "no-store".to_string());
        headers.insert("X-Content-Type-Options".to_string(), "nosniff".to_string());
        Self {
            status,
            content_type: "text/plain; charset=utf-8".to_string(),
            headers,
            body: body.into().into_bytes(),
        }
    }

    pub fn json_body(status: u16, val: &Value) -> Self {
        let mut headers = BTreeMap::new();
        headers.insert("Cache-Control".to_string(), "no-store".to_string());
        headers.insert("X-Content-Type-Options".to_string(), "nosniff".to_string());
        let encoded = serde_json::to_vec(val).unwrap_or_else(|_| b"{}".to_vec());
        Self {
            status,
            content_type: "application/json; charset=utf-8".to_string(),
            headers,
            body: encoded,
        }
    }

    pub fn body_utf8(&self) -> String {
        String::from_utf8_lossy(&self.body).into_owned()
    }
}

pub type PageRenderFn = Arc<dyn Fn(&str) -> Result<String, RoomError> + Send + Sync>;
pub type PostRouteFn =
    Arc<dyn Fn(&BTreeMap<String, String>) -> Result<(u16, String, Option<String>), RoomError> + Send + Sync>;

/// Token-gated local page router (`serve_page.py` + `room_serve.py` parity).
/// Pattern 81: open `BTreeMap<String, PostRouteFn>` route registry — zero closed route enums.
pub struct TokenPageRouter {
    config: RoomServerConfig,
    port: u16,
    token: String,
    page: PageRenderFn,
    posts: BTreeMap<String, PostRouteFn>,
}

impl TokenPageRouter {
    pub fn new(
        config: RoomServerConfig,
        port: u16,
        token: Option<String>,
        page: PageRenderFn,
    ) -> Result<Self, RoomError> {
        config.validate()?;
        Ok(Self {
            config,
            port,
            token: token.unwrap_or_else(generate_token),
            page,
            posts: BTreeMap::new(),
        })
    }

    pub fn register_post(&mut self, path: impl Into<String>, handler: PostRouteFn) {
        self.posts.insert(path.into(), handler);
    }

    pub fn token(&self) -> &str {
        &self.token
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// Build a live-edit room router pre-wired with `GET /` and `POST /comment`.
    pub fn new_live_edit_room(
        data_dir: PathBuf,
        steps_provider: Arc<dyn Fn() -> Vec<Value> + Send + Sync>,
        config: RoomServerConfig,
        port: u16,
        token: Option<String>,
    ) -> Result<Self, RoomError> {
        let dir_for_page = data_dir.clone();
        let steps_for_page = Arc::clone(&steps_provider);
        let page: PageRenderFn = Arc::new(move |tok: &str| {
            let steps = steps_for_page();
            build_room_page(
                Some(&dir_for_page),
                Some(tok),
                &steps,
                None,
                "start the local room server",
            )
        });
        let mut router = Self::new(config.clone(), port, token, page)?;
        let max_chars = config.max_comment_chars;
        let dir_for_post = data_dir;
        router.register_post(
            "/comment",
            Arc::new(move |form: &BTreeMap<String, String>| {
                let text = form.get("text").map(String::as_str).unwrap_or("");
                keep_comment(
                    &dir_for_post,
                    text,
                    &KeepCommentOptions {
                        recipient: "assistant",
                        step_at: None,
                        point: None,
                        seed_db_path: None,
                        max_comment_chars: Some(max_chars),
                    },
                )?;
                Ok((303, String::new(), Some("/".to_string())))
            }),
        );
        Ok(router)
    }

    /// Handle one HTTP request (directly mountable in `xdive-service/src/http.rs` or standalone).
    pub fn handle(&self, req: &HttpRequest) -> HttpResponse {
        let host = req.header("host");
        if !validate_loopback_host(host, self.port) {
            return HttpResponse::html(403, "forbidden", &self.config.csp, None);
        }

        match req.method.to_ascii_uppercase().as_str() {
            "GET" => {
                if req.path != "/" && req.path != "/index.html" {
                    return HttpResponse::html(404, "not found", &self.config.csp, None);
                }
                match (self.page)(&self.token) {
                    Ok(doc) => HttpResponse::html(200, doc, &self.config.csp, None),
                    Err(err) => HttpResponse::html(
                        err.http_status(),
                        escape_html(&err.to_string()),
                        &self.config.csp,
                        None,
                    ),
                }
            }
            "POST" => {
                let origin = req.header("origin");
                if !validate_same_origin(origin, host) {
                    return HttpResponse::html(403, "forbidden", &self.config.csp, None);
                }
                let Some(route) = self.posts.get(&req.path) else {
                    return HttpResponse::html(404, "not found", &self.config.csp, None);
                };
                if req.body.len() > self.config.max_body_bytes {
                    return HttpResponse::html(413, "too large", &self.config.csp, None);
                }
                let form = parse_form_urlencoded(&req.body);
                let provided_token = form.get("token").map(String::as_str).unwrap_or("");
                if !constant_time_token_eq(provided_token, &self.token) {
                    return HttpResponse::html(403, "forbidden", &self.config.csp, None);
                }
                match route(&form) {
                    Ok((status, body, location)) => {
                        HttpResponse::html(status, body, &self.config.csp, location)
                    }
                    Err(err) => HttpResponse::html(
                        err.http_status(),
                        escape_html(&err.to_string()),
                        &self.config.csp,
                        None,
                    ),
                }
            }
            _ => HttpResponse::html(405, "method not allowed", &self.config.csp, None),
        }
    }
}

/// Mountable watch router (`watch_server.py` parity) serving `/watch/<job>` and `/watch/<job>.json?after=<seq>`.
pub struct WatchRouter {
    store: Arc<dyn WatchStore>,
    data_dir: PathBuf,
}

impl WatchRouter {
    pub fn new(store: Arc<dyn WatchStore>, data_dir: PathBuf) -> Self {
        Self { store, data_dir }
    }

    pub fn handle(&self, req: &HttpRequest) -> HttpResponse {
        if !req.method.eq_ignore_ascii_case("GET") {
            return HttpResponse::text(405, "Method not allowed");
        }
        let Some(name) = req.path.strip_prefix("/watch/") else {
            return HttpResponse::text(404, "Not found");
        };
        let (job, as_json) = match name.strip_suffix(".json") {
            Some(j) => (j, true),
            None => (name, false),
        };
        if !is_valid_job_id(job) {
            return HttpResponse::text(404, "No such job");
        }
        if !as_json {
            let mut headers = BTreeMap::new();
            headers.insert("Cache-Control".to_string(), "no-store".to_string());
            headers.insert("X-Content-Type-Options".to_string(), "nosniff".to_string());
            return HttpResponse {
                status: 200,
                content_type: "text/html; charset=utf-8".to_string(),
                headers,
                body: WATCH_PAGE_HTML.as_bytes().to_vec(),
            };
        }
        let after: i64 = req
            .query
            .get("after")
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0)
            .max(0);
        match build_job_payload(
            self.store.as_ref(),
            &self.data_dir,
            job,
            after,
            default_progress_on,
        ) {
            Some(payload) => HttpResponse::json_body(200, &payload),
            None => HttpResponse::json_body(404, &json!({ "error": "no such job" })),
        }
    }
}

fn status_reason(code: u16) -> &'static str {
    match code {
        200 => "OK",
        303 => "See Other",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        _ => "Unknown",
    }
}

fn parse_http_1_1_request(
    stream: &mut TcpStream,
    max_body_bytes: usize,
) -> Result<HttpRequest, HttpResponse> {
    let mut raw = Vec::with_capacity(2048);
    let mut buf = [0u8; 4096];
    let header_end;
    loop {
        let n = stream
            .read(&mut buf)
            .map_err(|_| HttpResponse::text(400, "read error"))?;
        if n == 0 {
            return Err(HttpResponse::text(400, "empty request"));
        }
        raw.extend_from_slice(&buf[..n]);
        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
        if raw.len() > 64 * 1024 {
            return Err(HttpResponse::text(413, "headers too large"));
        }
    }

    let head_str = String::from_utf8_lossy(&raw[..header_end - 4]);
    let mut lines = head_str.split("\r\n");
    let req_line = lines
        .next()
        .ok_or_else(|| HttpResponse::text(400, "missing request line"))?;
    let mut parts = req_line.split_whitespace();
    let method = parts
        .next()
        .ok_or_else(|| HttpResponse::text(400, "missing method"))?
        .to_string();
    let target = parts
        .next()
        .ok_or_else(|| HttpResponse::text(400, "missing target"))?;

    let (path, query) = match target.split_once('?') {
        Some((p, q)) => (p.to_string(), parse_form_urlencoded(q.as_bytes())),
        None => (target.to_string(), BTreeMap::new()),
    };

    let mut headers = BTreeMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }

    let content_length: usize = match headers.get("content-length") {
        Some(v) => v
            .parse::<usize>()
            .map_err(|_| HttpResponse::text(413, "too large"))?,
        None => 0,
    };
    if content_length > max_body_bytes {
        return Err(HttpResponse::text(413, "too large"));
    }

    let mut body = raw[header_end..].to_vec();
    while body.len() < content_length {
        let to_read = (content_length - body.len()).min(buf.len());
        let n = stream
            .read(&mut buf[..to_read])
            .map_err(|_| HttpResponse::text(400, "body read error"))?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&buf[..n]);
    }
    body.truncate(content_length);

    Ok(HttpRequest {
        method,
        path,
        query,
        headers,
        body,
    })
}

fn write_http_1_1_response(stream: &mut TcpStream, resp: &HttpResponse) {
    let mut head = format!(
        "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nConnection: close\r\n",
        resp.status,
        status_reason(resp.status),
        resp.content_type,
        resp.body.len()
    );
    for (k, v) in &resp.headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(&resp.body);
    let _ = stream.flush();
}

/// Handle to a running standalone loopback HTTP server (drops/stops cleanly via `shutdown`).
pub struct RunningLoopbackServer {
    pub addr: SocketAddr,
    pub token: Option<String>,
    shutdown: Arc<AtomicBool>,
    handle: Option<thread::JoinHandle<()>>,
}

impl RunningLoopbackServer {
    pub fn port(&self) -> u16 {
        self.addr.port()
    }

    pub fn stop(mut self) {
        self.shutdown.store(true, Ordering::Release);
        let _ = TcpStream::connect(self.addr);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

/// Start a standalone loopback token-gated room server on `127.0.0.1` (falling back to ephemeral port if `port == 0`).
pub fn start_room_server(
    data_dir: PathBuf,
    steps_provider: Arc<dyn Fn() -> Vec<Value> + Send + Sync>,
    config: RoomServerConfig,
) -> Result<RunningLoopbackServer, RoomError> {
    config.validate()?;
    let listener = TcpListener::bind((config.bind_host.as_str(), config.port))?;
    let addr = listener.local_addr()?;
    let router = Arc::new(TokenPageRouter::new_live_edit_room(
        data_dir,
        steps_provider,
        config.clone(),
        addr.port(),
        None,
    )?);
    let token = router.token().to_string();
    let shutdown = Arc::new(AtomicBool::new(false));
    let sd = Arc::clone(&shutdown);
    let timeout = Duration::from_millis(config.io_timeout_ms);
    let max_body = config.max_body_bytes;

    let handle = thread::Builder::new()
        .name("local-room-http".to_string())
        .spawn(move || {
            for incoming in listener.incoming() {
                if sd.load(Ordering::Acquire) {
                    break;
                }
                let Ok(mut stream) = incoming else {
                    continue;
                };
                let _ = stream.set_read_timeout(Some(timeout));
                let _ = stream.set_write_timeout(Some(timeout));
                let r = Arc::clone(&router);
                thread::spawn(move || {
                    let resp = match parse_http_1_1_request(&mut stream, max_body) {
                        Ok(req) => r.handle(&req),
                        Err(err_resp) => err_resp,
                    };
                    write_http_1_1_response(&mut stream, &resp);
                });
            }
        })?;

    Ok(RunningLoopbackServer {
        addr,
        token: Some(token),
        shutdown,
        handle: Some(handle),
    })
}

/// Start a standalone loopback live-watch server on `127.0.0.1` and persist `data_dir/watch/port.json`.
pub fn start_watch_server(
    store: Arc<dyn WatchStore>,
    data_dir: PathBuf,
    config: RoomServerConfig,
) -> Result<RunningLoopbackServer, RoomError> {
    config.validate()?;
    let listener = TcpListener::bind(("127.0.0.1", config.watch_port))
        .or_else(|_| TcpListener::bind(("127.0.0.1", 0)))?;
    let addr = listener.local_addr()?;
    let port = addr.port();

    let watch_dir = data_dir.join("watch");
    if !watch_dir.exists() {
        #[cfg(unix)]
        {
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(&watch_dir)?;
        }
        #[cfg(not(unix))]
        {
            fs::create_dir_all(&watch_dir)?;
        }
    }
    fs::write(watch_dir.join("port.json"), json!({ "port": port }).to_string())?;

    let router = Arc::new(WatchRouter::new(store, data_dir));
    let shutdown = Arc::new(AtomicBool::new(false));
    let sd = Arc::clone(&shutdown);
    let timeout = Duration::from_millis(config.io_timeout_ms);

    let handle = thread::Builder::new()
        .name("live-watch-http".to_string())
        .spawn(move || {
            for incoming in listener.incoming() {
                if sd.load(Ordering::Acquire) {
                    break;
                }
                let Ok(mut stream) = incoming else {
                    continue;
                };
                let _ = stream.set_read_timeout(Some(timeout));
                let _ = stream.set_write_timeout(Some(timeout));
                let r = Arc::clone(&router);
                thread::spawn(move || {
                    let resp = match parse_http_1_1_request(&mut stream, 4096) {
                        Ok(req) => r.handle(&req),
                        Err(err_resp) => err_resp,
                    };
                    write_http_1_1_response(&mut stream, &resp);
                });
            }
        })?;

    Ok(RunningLoopbackServer {
        addr,
        token: None,
        shutdown,
        handle: Some(handle),
    })
}
