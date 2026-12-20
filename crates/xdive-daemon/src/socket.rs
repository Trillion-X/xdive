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
        "space_layer_filter" => state.space_layer_filter(&Value::Object(req.clone())),
        "space_layer_algebra" => state.space_layer_algebra(&Value::Object(req.clone())),
        "space_layer_merge" => state.space_layer_merge(&Value::Object(req.clone())),
        "space_layer_member" => state.space_layer_member(&Value::Object(req.clone())),
        "space_layer_cursors" => state.space_layer_cursors(&Value::Object(req.clone())),
        "lead_mode" => {
            if req.len() <= 1 {
                Ok(state.get_lead_mode())
            } else {
                state.set_lead_mode(req)
            }
        }
        "layers" => {
            if req.get("action").is_none() && req.get("path").is_none() && req.get("name").is_none() && req.get("layer").is_none() {
                Ok(state.list_layers())
            } else {
                Ok(state.mutate_layers(req, "create"))
            }
        }
        "links_list" => Ok(state.list_links(req.get("item_id").and_then(|v| v.as_str()))),
        "link_create" => state.create_link(req),
        "link_delete" => {
            let lid = req
                .get("id")
                .or_else(|| req.get("link_id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            state.delete_link(lid)
        }
        "comments_list" => {
            let iid = req.get("item_id").and_then(|v| v.as_str()).unwrap_or("");
            Ok(state.list_item_comments(iid))
        }
        "comment_add" => {
            let iid = req.get("item_id").and_then(|v| v.as_str()).unwrap_or("");
            state.add_item_comment(iid, req)
        }
        "speech_focus" => {
            if req.get("utterance").is_none() && req.get("text").is_none() && req.get("keywords").is_none() {
                Ok(state.get_speech_focus())
            } else {
                Ok(state.update_speech_focus(req))
            }
        }
        "add_caption" => state.add_room_caption(req),
        "invite_chat_line" => {
            let port = req
                .get("port")
                .and_then(|v| v.as_u64())
                .unwrap_or(8765) as u16;
            Ok(crate::harness_attach::invite_chat_payload(port))
        }
        "attach_all_harnesses" => {
            let val = Value::Object(req.clone());
            let resp = crate::harness_attach::dispatch_harness_op("harness_attach_all", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "attach_all_harnesses failed" }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("attach_all_harnesses failed")
                        .to_string(),
                ))
            }
        }
        "installed_harnesses" => {
            let mut enriched = req.clone();
            if !enriched.contains_key("actor") {
                if let Some(aid) = enriched.get("actor_id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                    let actors_payload = state.list_actors(None);
                    if let Some(found) = actors_payload
                        .get("actors")
                        .and_then(|v| v.as_array())
                        .and_then(|arr| arr.iter().find(|a| a.get("id").and_then(|v| v.as_str()) == Some(aid)))
                    {
                        enriched.insert("actor".to_string(), found.clone());
                    }
                }
            }
            let val = Value::Object(enriched);
            let resp = crate::harness_attach::dispatch_harness_op("harness_list_installed", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "installed_harnesses failed" }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("installed_harnesses failed")
                        .to_string(),
                ))
            }
        }
        "actor_open_in" => {
            let mut enriched = req.clone();
            if !enriched.contains_key("actor") {
                if let Some(aid) = enriched.get("actor_id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                    let actors_payload = state.list_actors(None);
                    if let Some(found) = actors_payload
                        .get("actors")
                        .and_then(|v| v.as_array())
                        .and_then(|arr| arr.iter().find(|a| a.get("id").and_then(|v| v.as_str()) == Some(aid)))
                    {
                        enriched.insert("actor".to_string(), found.clone());
                    } else {
                        enriched.insert("actor".to_string(), json!({ "id": aid }));
                    }
                }
            }
            let val = Value::Object(enriched);
            let resp = crate::harness_attach::dispatch_harness_op("harness_open_actor_in", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "actor_open_in failed" }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("actor_open_in failed")
                        .to_string(),
                ))
            }
        }
        "app_status" => {
            let val = Value::Object(req.clone());
            Ok(crate::app_status::dispatch_app_status_op("app_status_check", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "app_status failed" })))
        }
        "wake_routes" => {
            let val = Value::Object(req.clone());
            Ok(crate::wake::dispatch_wake_op("wake_all_routes", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "wake_routes failed" })))
        }
        "wake_spawn_routes" => {
            let val = Value::Object(req.clone());
            Ok(crate::wake::dispatch_wake_op("wake_all_spawn_routes", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "wake_spawn_routes failed" })))
        }
        "wake_resolve_harness" => {
            let val = Value::Object(req.clone());
            Ok(crate::wake::dispatch_wake_op("wake_resolve_harness", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "wake_resolve_harness failed" })))
        }
        "wake_needs_keys" => {
            let val = Value::Object(req.clone());
            Ok(crate::wake::dispatch_wake_op("wake_needs_keys", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "wake_needs_keys failed" })))
        }
        "cli_platform" => {
            let val = Value::Object(req.clone());
            Ok(crate::platform::dispatch_platform_op("cli_platform_adapter", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "cli_platform failed" })))
        }
        "set_targeted_actors" => state.set_targeted_actors(req),
        "get_targeted_actors" => Ok(state.get_targeted_actors()),
        "doctor_fixes" | "doctor_serve_notes" | "doctor_report_lines" | "doctor_selected_key_report" => {
            let val = Value::Object(req.clone());
            Ok(crate::doctor::dispatch_doctor_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") })))
        }
        "byo_models_load" => {
            let val = Value::Object(req.clone());
            let resp = crate::hub_ops::dispatch_hub_op("byo_models_load_file", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "byo_models_load failed" }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("byo_models_load failed")
                        .to_string(),
                ))
            }
        }
        "tours_load" => {
            let val = Value::Object(req.clone());
            let resp = crate::hub_ops::dispatch_hub_op("tours_load_file", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "tours_load failed" }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("tours_load failed")
                        .to_string(),
                ))
            }
        }
        "set_actor_filter" => Ok(state.set_actor_filter(req)),
        "get_actor_filter" => Ok(state.get_actor_filter()),
        "decide_dispatch" => {
            let val = Value::Object(req.clone());
            Ok(crate::flow_dispatch::dispatch_flow_op("flow_decide_dispatch", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "decide_dispatch failed" })))
        }
        "filter_actor_surfaces" => {
            let val = Value::Object(req.clone());
            Ok(crate::flow_dispatch::dispatch_flow_op("flow_filter_actor_surfaces", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "filter_actor_surfaces failed" })))
        }
        "tours_step" | "tours_may_advance" | "tours_find" | "proactive_decide_suggestion" => {
            let val = Value::Object(req.clone());
            let resp = crate::tours_engine::dispatch_tours_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("tours op failed")
                        .to_string(),
                ))
            }
        }
        "cli_replay" => {
            let val = Value::Object(req.clone());
            Ok(crate::cli_ops::dispatch_cli_op("cli_replay", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "cli_replay failed" })))
        }
        "wake_active_spawns" => {
            let val = Value::Object(req.clone());
            Ok(crate::wake::dispatch_wake_op("wake_active_spawns", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "wake_active_spawns failed" })))
        }
        "harnesses_list" => {
            let val = Value::Object(req.clone());
            let resp = crate::byo::dispatch_byo_op("byo_list_harnesses", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "harnesses_list failed" }));
            let mut out = resp.get("result").and_then(|v| v.as_object()).cloned().unwrap_or_default();
            out.insert("ok".to_string(), Value::Bool(true));
            Ok(Value::Object(out))
        }
        "byo_list_providers" => {
            let val = Value::Object(req.clone());
            Ok(crate::byo::dispatch_byo_op("byo_list_providers", &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "byo_list_providers failed" })))
        }
        "capabilities_discover" | "moment_tour_brief" | "moment_tour_compile" => {
            let mapped = match op {
                "capabilities_discover" => "moment_tours_discover",
                "moment_tour_brief" => "moment_tours_brief",
                _ => "moment_tours_compile",
            };
            let val = Value::Object(req.clone());
            let resp = crate::moment_tours::dispatch_moment_tours_op(mapped, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("moment_tours op failed")
                        .to_string(),
                ))
            }
        }
        "profile_validate" | "profile_tts_config" | "profile_update_calibration" | "profile_set_gesture" | "profile_list_setups" => {
            let mut enriched = req.clone();
            if op == "profile_update_calibration" && !enriched.contains_key("kind") {
                if let Some(ck) = enriched
                    .get("calibration_kind")
                    .and_then(|v| v.as_str())
                    .map(String::from)
                    .or_else(|| kind.map(String::from))
                {
                    enriched.insert("kind".to_string(), Value::String(ck));
                }
            }
            let val = Value::Object(enriched);
            let resp = crate::profiles::dispatch_profile_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("profile op failed")
                        .to_string(),
                ))
            }
        }
        "profile_create" => {
            if req.get("req").and_then(|v| v.as_object()).is_some() {
                let val = Value::Object(req.clone());
                let resp = crate::profiles::dispatch_profile_op(op, &val)
                    .unwrap_or_else(|| json!({ "ok": false, "error": "profile_create failed" }));
                if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                    Ok(resp)
                } else {
                    Err(DaemonError::BadRequest(
                        resp.get("error")
                            .and_then(|v| v.as_str())
                            .unwrap_or("profile_create failed")
                            .to_string(),
                    ))
                }
            } else {
                state.profile_stateful_op("create", req, kind)
            }
        }
        "proactive_redact" | "proactive_should_propose" | "proactive_build_prompt" | "proactive_propose_next_step" => {
            let val = Value::Object(req.clone());
            let resp = crate::proactive::dispatch_proactive_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("proactive op failed")
                        .to_string(),
                ))
            }
        }
        "profiles_list" => Ok(state.profiles_list_stateful()),
        "profile_select" => state.profile_stateful_op("select", req, kind),
        "profile_get" => state.profile_stateful_op("get", req, kind),
        "profile_rename" => state.profile_stateful_op("rename", req, kind),
        "profile_set_calibration" => state.profile_stateful_op("set_calibration", req, kind),
        "profile_returnable_setups" => state.profile_stateful_op("returnable_setups", req, kind),
        "voice_gate_set" => state.set_voice_gate(req),
        "voice_gate_get" => Ok(state.get_voice_gate()),
        "moment_tour_publish" => state.moment_tour_publish_stateful(req),
        "byo_models_list" => state.byo_models_stateful_op("list", req),
        "byo_models_save" => state.byo_models_stateful_op("save", req),
        "byo_models_remove" => state.byo_models_stateful_op("remove", req),
        "tour" => state.tour_stateful_op(req),
        "mcp_validate_token" | "mcp_format_point" | "mcp_parse_http_bind" => {
            let val = Value::Object(req.clone());
            let resp = crate::mcp_ops::dispatch_mcp_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("mcp op failed")
                        .to_string(),
                ))
            }
        }
        "wake_seeds_terms" | "wake_seeds_block" | "wake_read_seeds_direct" => {
            let val = Value::Object(req.clone());
            let resp = crate::wake_seeds::dispatch_wake_seeds_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("wake seeds op failed")
                        .to_string(),
                ))
            }
        }
        "hub_next_task_id_block" | "hub_classify_control_op" | "hub_plan_busy_dispatch" => {
            let val = Value::Object(req.clone());
            let resp = crate::hub_control::dispatch_hub_control_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(DaemonError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("hub control op failed")
                        .to_string(),
                ))
            }
        }
        "cli_render_doctor_report" => {
            let val = Value::Object(req.clone());
            Ok(crate::cli_ops::dispatch_cli_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": "cli_render_doctor_report failed" })))
        }
        "" => Err(DaemonError::BadRequest("missing op".to_string())),
        other => Err(DaemonError::BadRequest(format!("unknown op: {other}"))),
    }
}
