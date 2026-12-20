//! Sub-millisecond Unix domain control socket server (`control-8765.sock` wire protocol).
//!
//! Reads one `\n`-delimited JSON request per connection (or holds the connection open for
//! `op: "present"` until client disconnect / daemon shutdown) and replies with a single
//! JSON line: `{"value": ...}\n` on success or `{"error": "..."}\n` on failure.

use crate::state::{DaemonError, DaemonState};
use serde_json::{json, Map, Value};
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

const MAX_CONTROL_LINE_BYTES: usize = 1024 * 1024;
const READ_TIMEOUT: Duration = Duration::from_secs(5);
const UPSTREAM_TIMEOUT: Duration = Duration::from_secs(30);
const PRESENT_POLL_TIMEOUT: Duration = Duration::from_millis(50);

pub struct SocketServer {
    path: PathBuf,
    listener: UnixListener,
}

impl SocketServer {
    pub fn bind(path: PathBuf) -> io::Result<Self> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        if path.exists() {
            let _ = fs::remove_file(&path);
        }
        let listener = UnixListener::bind(&path)?;
        let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
        Ok(Self { path, listener })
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
                        .name("xdive-sock-conn".to_string())
                        .spawn(move || handle_connection(stream, st, sd));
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
        let _ = fs::remove_file(&self.path);
    }
}

struct PresentGuard {
    state: Arc<DaemonState>,
    client: String,
}

impl Drop for PresentGuard {
    fn drop(&mut self) {
        self.state.release_present(&self.client);
    }
}

fn read_bounded_line(stream: &UnixStream) -> Result<String, DaemonError> {
    let mut reader = BufReader::new(stream.take(MAX_CONTROL_LINE_BYTES as u64));
    let mut line = String::new();
    match reader.read_line(&mut line) {
        Ok(0) => Err(DaemonError::BadRequest("empty control request".to_string())),
        Ok(_) => Ok(line),
        Err(e) => Err(DaemonError::BadRequest(format!("read failed: {e}"))),
    }
}

fn write_json_line(stream: &mut UnixStream, payload: &Value) {
    if let Ok(mut encoded) = serde_json::to_vec(payload) {
        encoded.push(b'\n');
        let _ = stream.write_all(&encoded);
        let _ = stream.flush();
    }
}

fn handle_connection(mut stream: UnixStream, state: Arc<DaemonState>, shutdown: Arc<AtomicBool>) {
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(READ_TIMEOUT));
    let _ = stream.set_write_timeout(Some(READ_TIMEOUT));

    let line = match read_bounded_line(&stream) {
        Ok(l) => l,
        Err(e) => {
            write_json_line(&mut stream, &json!({ "error": e.message() }));
            return;
        }
    };

    let parsed: Value = match serde_json::from_str(&line) {
        Ok(v) => v,
        Err(e) => {
            write_json_line(
                &mut stream,
                &json!({ "error": format!("invalid json: {e}") }),
            );
            return;
        }
    };

    let Some(mut req) = parsed.as_object().cloned() else {
        write_json_line(
            &mut stream,
            &json!({ "error": "control request must be a JSON object" }),
        );
        return;
    };

    let presented_token = req
        .remove("token")
        .and_then(|v| v.as_str().map(String::from));
    if let Err(err) = state.verify_token(presented_token.as_deref()) {
        write_json_line(&mut stream, &json!({ "error": err.message() }));
        return;
    }

    let client = req
        .remove("client")
        .and_then(|v| v.as_str().map(String::from));
    let kind = req.remove("kind").and_then(|v| v.as_str().map(String::from));
    let where_map = req
        .remove("where")
        .and_then(|v| v.as_object().cloned());

    if let Some(ref c) = client {
        if !c.trim().is_empty() {
            state.touch_client(c, kind.as_deref(), where_map.as_ref());
        }
    }

    let op = req
        .get("op")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();

    if op == "present" {
        handle_present(stream, state, shutdown, client, &req, &line);
        return;
    }

    if matches!(op.as_str(), "actors" | "actors_live") {
        if let Some(ref upstream_sock) = state.config().upstream_socket {
            let forward_line = if op == "actors" {
                let mut forwarded = req.clone();
                forwarded.insert("op".to_string(), Value::String("actors_live".to_string()));
                serde_json::to_string(&Value::Object(forwarded)).unwrap_or_else(|_| line.clone())
            } else {
                line.clone()
            };
            if let Some(raw_reply) = forward_socket_line(upstream_sock, &forward_line) {
                if !raw_reply.contains("\"error\"") {
                    let _ = stream.write_all(raw_reply.as_bytes());
                    if !raw_reply.ends_with('\n') {
                        let _ = stream.write_all(b"\n");
                    }
                    let _ = stream.flush();
                    return;
                }
            }
        }
    }

    let response = match dispatch_op(&state, &op, &req, client.as_deref(), kind.as_deref()) {
        Ok(val) => {
            if matches!(
                op.as_str(),
                "put" | "clear_placed" | "decision_put" | "proactive_suggest" | "decision_respond"
            ) {
                if let Some(upstream_sock) = state.config().upstream_socket.clone() {
                    let mirror_line = line.clone();
                    let _ = thread::Builder::new()
                        .name("xdive-sock-mirror".to_string())
                        .spawn(move || {
                            let _ = forward_socket_line(&upstream_sock, &mirror_line);
                        });
                }
            }
            json!({ "value": val })
        }
        Err(err) => {
            if err.message().starts_with("unknown op:") {
                if let Some(ref upstream_sock) = state.config().upstream_socket {
                    if let Some(raw_reply) = forward_socket_line(upstream_sock, &line) {
                        let _ = stream.write_all(raw_reply.as_bytes());
                        if !raw_reply.ends_with('\n') {
                            let _ = stream.write_all(b"\n");
                        }
                        let _ = stream.flush();
                        return;
                    }
                }
            }
            json!({ "error": err.message() })
        }
    };
    write_json_line(&mut stream, &response);
}

pub(crate) fn forward_socket_line(upstream_path: &std::path::Path, raw_line: &str) -> Option<String> {
    let mut upstream = UnixStream::connect(upstream_path).ok()?;
    let _ = upstream.set_read_timeout(Some(UPSTREAM_TIMEOUT));
    let _ = upstream.set_write_timeout(Some(READ_TIMEOUT));
    upstream.write_all(raw_line.as_bytes()).ok()?;
    if !raw_line.ends_with('\n') {
        upstream.write_all(b"\n").ok()?;
    }
    upstream.flush().ok()?;
    let mut reader = BufReader::new(upstream.take(MAX_CONTROL_LINE_BYTES as u64));
    let mut reply = String::new();
    match reader.read_line(&mut reply) {
        Ok(n) if n > 0 => Some(reply),
        _ => None,
    }
}

fn handle_present(
    mut stream: UnixStream,
    state: Arc<DaemonState>,
    shutdown: Arc<AtomicBool>,
    client: Option<String>,
    req: &Map<String, Value>,
    raw_line: &str,
) {
    let Some(client_id) = client.filter(|c| !c.trim().is_empty()) else {
        write_json_line(&mut stream, &json!({ "error": "present needs a client" }));
        return;
    };

    if let Err(err) = state.register_present(&client_id, req) {
        write_json_line(&mut stream, &json!({ "error": err.message() }));
        return;
    }

    let _guard = PresentGuard {
        state: Arc::clone(&state),
        client: client_id,
    };

    // Async non-blocking coherence mirror so upstream Python hearing.py sees present MCP actors.
    let mirror_stop = Arc::new(AtomicBool::new(false));
    if let Some(upstream_sock) = state.config().upstream_socket.clone() {
        let stop_flag = Arc::clone(&mirror_stop);
        let global_stop = Arc::clone(&shutdown);
        let mirror_line = raw_line.to_string();
        let _ = thread::Builder::new()
            .name("xdive-present-mirror".to_string())
            .spawn(move || {
                while !stop_flag.load(Ordering::Acquire) && !global_stop.load(Ordering::Acquire) {
                    if let Ok(mut up) = UnixStream::connect(&upstream_sock) {
                        let _ = up.set_write_timeout(Some(READ_TIMEOUT));
                        let _ = up.set_read_timeout(Some(PRESENT_POLL_TIMEOUT));
                        if up.write_all(mirror_line.as_bytes()).is_ok() {
                            if !mirror_line.ends_with('\n') {
                                let _ = up.write_all(b"\n");
                            }
                            let _ = up.flush();
                            let mut b = [0u8; 256];
                            while !stop_flag.load(Ordering::Acquire) && !global_stop.load(Ordering::Acquire) {
                                match up.read(&mut b) {
                                    Ok(0) => break,
                                    Ok(_) => continue,
                                    Err(ref e)
                                        if e.kind() == io::ErrorKind::WouldBlock
                                            || e.kind() == io::ErrorKind::TimedOut =>
                                    {
                                        continue;
                                    }
                                    Err(_) => break,
                                }
                            }
                        }
                    }
                    thread::sleep(Duration::from_millis(500));
                }
            });
    }

    write_json_line(&mut stream, &json!({ "value": "present" }));
    let _ = stream.set_read_timeout(Some(PRESENT_POLL_TIMEOUT));

    let mut buf = [0u8; 256];
    while !shutdown.load(Ordering::Acquire) {
        match stream.read(&mut buf) {
            Ok(0) => break, // client closed its socket
            Ok(_) => continue,
            Err(ref e)
                if e.kind() == io::ErrorKind::WouldBlock
                    || e.kind() == io::ErrorKind::TimedOut =>
            {
                continue;
            }
            Err(_) => break,
        }
    }
    mirror_stop.store(true, Ordering::Release);
}

pub fn dispatch_op(
    state: &DaemonState,
    op: &str,
    req: &Map<String, Value>,
    client: Option<&str>,
    kind: Option<&str>,
) -> Result<Value, DaemonError> {
    match op {
        "status" | "hello" => Ok(state.status_payload()),
        "ping" => Ok(json!({ "ok": true, "pong": true, "daemon": crate::state::DAEMON_NAME })),
        "metrics" => Ok(state.metrics_payload()),
        "whoami" => {
            let Some(c) = client.filter(|s| !s.trim().is_empty()) else {
                return Err(DaemonError::BadRequest("whoami needs a client".to_string()));
            };
            Ok(state.whoami(c))
        }
        "actors" | "actors_live" => Ok(state.list_actors(Some(req))),
        "worker_busy" => {
            let chat = req
                .get("chat")
                .or_else(|| req.get("session_id"))
                .and_then(|v| v.as_str())
                .or(client)
                .unwrap_or("");
            let busy = req.get("busy").and_then(|v| v.as_bool()).unwrap_or(true);
            state.set_worker_busy(chat, busy)
        }
        "worker_idle" => {
            let chat = req
                .get("chat")
                .or_else(|| req.get("session_id"))
                .and_then(|v| v.as_str())
                .or(client)
                .unwrap_or("");
            state.mark_worker_idle(chat)
        }
        "wake_status" => {
            let chat = req
                .get("chat")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty());
            Ok(state.wake_status(chat))
        }
        "put" => {
            // Re-inject top-level `kind` only if `item_kind` wasn't explicitly set and `kind`
            // was intended as item_kind (e.g. `{"op":"put","space":"screen","kind":"card"}`).
            let mut put_req = req.clone();
            if !put_req.contains_key("item_kind") && !put_req.contains_key("kind") {
                if let Some(k) = kind {
                    put_req.insert("kind".to_string(), Value::String(k.to_string()));
                }
            }
            let fallback_actor = client.unwrap_or("person");
            state.put_placed_item(&put_req, fallback_actor)
        }
        "list_placed" | "placed_items" => Ok(state.list_placed_items(req)),
        "clear_placed" => Ok(state.clear_placed_items(req)),
        "decisions_list" => {
            let status_filter = req
                .get("status")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty());
            Ok(state.list_decisions(status_filter))
        }
        "decision_put" | "proactive_suggest" => state.put_decision(req),
        "decision_respond" => {
            let decision_id = req
                .get("decision_id")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let choice_id = req
                .get("choice_id")
                .or_else(|| req.get("decision"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let modality = req.get("modality").and_then(|v| v.as_str());
            let actor = req
                .get("actor")
                .and_then(|v| v.as_str())
                .or(client)
                .or(Some("actor:local"));
            let metadata = req.get("metadata").cloned();
            state.decision_respond(decision_id, choice_id, modality, actor, metadata, Some(req))
        }
        "auto_approve_rules" => Ok(json!({
            "ok": true,
            "rules": state.list_auto_approve_rules(),
        })),
        "policy_evaluate" | "policy_check" => {
            let action = req
                .get("action")
                .cloned()
                .unwrap_or_else(|| Value::Object(req.clone()));
            state.evaluate_auto_approve(&action)
        }
        "policy_op" => {
            let mut inner = req.clone();
            if let Some(sub) = req.get("policy_op").and_then(|v| v.as_str()) {
                inner.insert("op".to_string(), Value::String(sub.to_string()));
            }
            state.policy_op(&Value::Object(inner))
        }
        "turn_route" => state.route_turn(&Value::Object(req.clone())),
        "" => Err(DaemonError::BadRequest("missing op".to_string())),
        other => Err(DaemonError::BadRequest(format!("unknown op: {other}"))),
    }
}
