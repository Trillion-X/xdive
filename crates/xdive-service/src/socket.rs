//! Sub-millisecond Unix domain control socket server (`control-8765.sock` wire protocol).
//!
//! Reads one `\n`-delimited JSON request per connection (or holds the connection open for
//! `op: "present"` until client disconnect / service shutdown) and replies with a single
//! JSON line: `{"value": ...}\n` on success or `{"error": "..."}\n` on failure.

use crate::state::{ServiceError, ServiceState};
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

const MAX_CONTROL_LINE_BYTES: usize = crate::shown::MAX_PAGE_REQUEST;
const READ_TIMEOUT: Duration = Duration::from_secs(5);
/// An AI that goes, or that the person removes, ends its connection at once. This is only for when xDive itself stops.
const PRESENT_POLL_TIMEOUT: Duration = Duration::from_secs(1);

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

    pub fn run(self, state: Arc<ServiceState>, shutdown: Arc<AtomicBool>) {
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
    state: Arc<ServiceState>,
    client: String,
    handle_id: u64,
}

impl Drop for PresentGuard {
    fn drop(&mut self) {
        self.state.unregister_present_handle(self.handle_id);
        self.state.release_present(&self.client);
    }
}

fn read_bounded_line(stream: &UnixStream) -> Result<String, ServiceError> {
    let mut reader = BufReader::new(stream.take(MAX_CONTROL_LINE_BYTES as u64));
    let mut line = String::new();
    match reader.read_line(&mut line) {
        Ok(0) => Err(ServiceError::BadRequest("empty control request".to_string())),
        Ok(_) => Ok(line),
        Err(e) => Err(ServiceError::BadRequest(format!("read failed: {e}"))),
    }
}

fn write_json_line(stream: &mut UnixStream, payload: &Value) {
    if let Ok(mut encoded) = serde_json::to_vec(payload) {
        encoded.push(b'\n');
        let _ = stream.write_all(&encoded);
        let _ = stream.flush();
    }
}

fn handle_connection(mut stream: UnixStream, state: Arc<ServiceState>, shutdown: Arc<AtomicBool>) {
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
    if client.as_deref().map(str::trim) == Some(crate::surfaces_party::OWNER) {
        write_json_line(&mut stream, &json!({ "error": "This name belongs to the owner." }));
        return;
    }
    // The number of its program is in an AI's own name for its connection, and this computer knows who calls: that program, or a
    // command that this AI runs in its shell.
    let named = client.as_deref().and_then(|name| if crate::within::is_one(name) { Some(std::process::id()) } else { crate::at_work::pid_of_client(name) });
    let caller = crate::programs::at_the_other_end(&stream);
    if client.as_deref().is_some_and(|id| id.starts_with("mcp_rust_") && id.contains("_channel_"))
        && (caller.is_none() || named != caller) {
        write_json_line(&mut stream, &json!({"error":"Could not verify the connection."}));
        return;
    }
    if let (Some(named), Some(caller)) = (named, caller) {
        if named != caller && !crate::chats::ai_around(caller).is_some_and(|ai| ai.pid == named) {
            write_json_line(&mut stream, &json!({ "error": "That is the connection of another AI." }));
            return;
        }
    }
    // Only a verified app may use the internal owner path. A supplied name is never proof.
    let owner_app = crate::programs::is_owner_app(caller) && client.is_none();
    if let Some(id) = client.as_deref() {
        if (id.starts_with("turn:") && state.grants.turn(id).is_none())
            || (named.is_some() && caller.is_none() && state.grants.has_permissions(id)) {
            write_json_line(&mut stream, &json!({"error":"This connection is no longer active."}));
            return;
        }
    }
    let who = if owner_app {
        None
    } else {
        Some(client.clone().filter(|id| {
            let t = id.trim();
            !t.is_empty()
                && t != crate::moments::APP
                && !matches!(t, "actor:local" | "user" | "person" | "actor:person")
        })
            .unwrap_or_else(|| format!("guest:{}", caller.unwrap_or_default())))
    };
    let kind = req.remove("kind").and_then(|v| v.as_str().map(String::from));
    if let Some(asked) = req.remove("asked_kind") {
        req.insert("kind".to_string(), asked);
    }
    let mut where_map = req
        .remove("where")
        .and_then(|v| v.as_object().cloned());
    // Some programs name their chat around the connection, and some in their calls.
    if let Some(chat) = req.get("chat").and_then(Value::as_object) {
        where_map.get_or_insert_with(Map::new).extend(chat.clone());
    }

    let op = req
        .get("op")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();

    // Deliberately outside dispatch_op. HTTP, room guests and AI clients cannot
    // grant permission to hear a private reply through the computer's speakers.
    if op == "private_replies" {
        if !owner_app {
            write_json_line(&mut stream, &json!({"error":"Only the Mac app can open a private reply."}));
            return;
        }
        let result = match (req.get("action").and_then(Value::as_str), req.get("id").and_then(Value::as_str)) {
            (Some("list"), None) => state.private_replies.list(),
            (Some("read"), Some(id)) => state.private_replies.read(id),
            (Some(action @ ("play" | "discard")), Some(id)) => state.private_replies.action(&state, id, action == "discard"),
            _ => json!({"ok":false}),
        };
        write_json_line(&mut stream, &json!({"value":result}));
        return;
    }
    if op == "mac_input" && req.get("seq").and_then(Value::as_u64) == Some(state.device_sync().attention_seq())
        && owner_app {
        if let Some(payload) = state.device_sync().note_mac_use("mac_input") {
            state.broadcast_ws(&json!({"type":"devices.attention_changed","payload":payload}));
        }
        write_json_line(&mut stream, &json!({"value":state.device_sync().device_attention_get()}));
        return;
    }
    if op == "live_picture" {
        crate::live_pictures::take(stream, &state, &shutdown, who.as_deref(), &req);
        return;
    }
    if op == "observe" || (op == "tool_exec" && req.get("tool").and_then(Value::as_str) == Some("xdive_observe")) {
        crate::live_pictures::somebody_waits();
        crate::live_pictures::give_room(&stream);
    }

    if op == "present" {
        if let Some(ref k) = kind {
            req.entry("kind".to_string())
                .or_insert_with(|| Value::String(k.clone()));
        }
        if let Some(ref w) = where_map {
            req.insert("where".to_string(), Value::Object(w.clone()));
        }
        handle_present(stream, state, shutdown, client, &req);
        return;
    }

    let is_kick_control_op = matches!(
        op.as_str(),
        "kick"
            | "actor_kick"
            | "actor_leave"
            | "unkick"
            | "actor_unkick"
            | "reinvite"
            | "actor_reinvite"
            | "invite"
            | "actor_invite"
    );
    let has_explicit_target = ["actor_id", "id", "name", "thread_id", "session_id"]
        .iter()
        .any(|k| {
            req.get(*k)
                .and_then(|v| v.as_str())
                .map(|s| !s.trim().is_empty())
                .unwrap_or(false)
        });
    let mut is_answered = None;
    if is_kick_control_op {
        if !has_explicit_target {
            if let Some(ref c) = client {
                if !c.trim().is_empty() {
                    req.insert("client".to_string(), Value::String(c.clone()));
                }
            }
        }
        if let Some(ref w) = where_map {
            req.entry("where".to_string())
                .or_insert_with(|| Value::Object(w.clone()));
        }
    } else if let Some(ref c) = client {
        if !c.trim().is_empty() && state.grants.turn(c).is_none() {
            state.touch_client(c, kind.as_deref(), where_map.as_ref());
            if op == "say" && req.get("synthesize_only") != Some(&Value::Bool(true)) {
                is_answered = state.is_answered_for(c);
            }
        }
    }

    let who = if owner_app && (op.starts_with("moment:") || op.starts_with("moments_")) {
        Some(crate::moments::APP.into())
    } else { who };
    let answer = crate::computer_rpc::answering(&stream, || {
        if op == "compiled_leases" {
            return crate::compiled_bindings::op_compiled_leases(&state, &req, owner_app);
        }
        if owner_app && matches!(op.as_str(), "mode" | "set_mode") {
            return state.computer_rpc().op_mode(&req);
        }
        is_answered.map_or_else(|| dispatch_op(&state, &op, &req, who.as_deref(), kind.as_deref()), Ok)
    });
    // Record `spoke` for the raw socket client only AFTER `say` passes validation (non-stale,
    // non-kicked, non-muted, non-dash) when `client` differs from `who`; when `client == who`,
    // `dispatch_op("say")` already recorded it right before publication.
    if op == "say"
        && req.get("synthesize_only") != Some(&Value::Bool(true))
        && answer.as_ref().is_ok_and(|v| v.get("latency_ms").is_some())
    {
        if let Some(ref c) = client {
            if !c.trim().is_empty() && client.as_deref() != who.as_deref() {
                state.chats().spoke(c);
            }
        }
    }
    let response = match answer {
        Ok(val) => json!({ "value": val }),
        Err(err) if matches!(op.as_str(), "user_settings" | "compiled_leases" | "mode" | "set_mode") => {
            json!({ "error": err.message(), "status": err.http_status() })
        }
        Err(err) => json!({ "error": err.message() }),
    };
    write_json_line(&mut stream, &response);
}

fn handle_present(
    mut stream: UnixStream,
    state: Arc<ServiceState>,
    shutdown: Arc<AtomicBool>,
    client: Option<String>,
    req: &Map<String, Value>,
) {
    let Some(client_id) = client.filter(|c| !c.trim().is_empty()) else {
        write_json_line(&mut stream, &json!({ "error": "present needs a client" }));
        return;
    };

    if state.is_kicked_request(Some(&client_id), req) {
        write_json_line(
            &mut stream,
            &json!({
                "ok": false,
                "kicked": true,
                "error": crate::hub_ops::KICKED_REFUSAL_ERROR,
            }),
        );
        return;
    }

    if let Err(err) = state.register_present(&client_id, req) {
        match err {
            ServiceError::Forbidden(_) => write_json_line(
                &mut stream,
                &json!({
                    "ok": false,
                    "kicked": true,
                    "error": crate::hub_ops::KICKED_REFUSAL_ERROR,
                }),
            ),
            other => write_json_line(&mut stream, &json!({ "error": other.message() })),
        }
        return;
    }

    let cloned_stream = stream.try_clone().ok();
    let (handle_id, kicked_flag) =
        state.register_present_handle(&client_id, req, cloned_stream);
    let guard = PresentGuard {
        state: Arc::clone(&state),
        client: client_id,
        handle_id,
    };

    if kicked_flag.load(Ordering::Acquire) {
        write_json_line(
            &mut stream,
            &json!({
                "ok": false,
                "kicked": true,
                "error": crate::hub_ops::KICKED_REFUSAL_ERROR,
            }),
        );
        return;
    }

    write_json_line(&mut stream, &json!({ "value": "present", "we_run_it": state.chats().is_ours(&guard.client) }));
    let _ = stream.set_read_timeout(Some(PRESENT_POLL_TIMEOUT));

    let mut buf = [0u8; 256];
    while !shutdown.load(Ordering::Acquire) && !kicked_flag.load(Ordering::Acquire) {
        match stream.read(&mut buf) {
            // Its command is over. An AI that calls from its shell is here for as long as its own program runs.
            Ok(0) if state.is_only_connection(&guard.client) && crate::chats::holds_itself(&guard.client) => thread::sleep(PRESENT_POLL_TIMEOUT),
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
}

pub fn dispatch_op(
    state: &ServiceState,
    op: &str,
    req: &Map<String, Value>,
    client: Option<&str>,
    kind: Option<&str>,
) -> Result<Value, ServiceError> {
    dispatch_op_inner(state, op, req, client, kind, false, None)
}

pub(crate) fn dispatch_speech_reply(
    state: &ServiceState,
    req: &Map<String, Value>,
    actor: &str,
    voice_requested: bool,
) -> Result<Value, ServiceError> {
    dispatch_op_inner(state, "say", req, Some(actor), None, voice_requested, None)
}

pub(crate) fn dispatch_op_inner(
    state: &ServiceState,
    op: &str,
    req: &Map<String, Value>,
    client: Option<&str>,
    kind: Option<&str>,
    voice_requested: bool,
    action: Option<crate::state::ActionTurn>,
) -> Result<Value, ServiceError> {
    use crate::grants::{resolve_user_session, Grant};
    let session = resolve_user_session(state, client);
    let tool_caller = || -> Result<_, ServiceError> {
        let turn = client.and_then(|id| state.grants.turn(id));
        // A child can finish after the socket check. Never downgrade its expired
        // connection to an ordinary caller with a request-supplied turn.
        if turn.is_none() && client.is_some_and(|id| id.starts_with("turn:")) {
            return Err(ServiceError::Forbidden("This connection is no longer active.".into()));
        }
        let child = client.zip(turn.as_ref().map(|(id, _)| id.as_str()));
        let session_turn = turn.as_ref().map(|(_, number)| *number);
        let client = turn.as_ref().map(|(id, _)| id.as_str()).or(client);
        let turn_number = session_turn.or_else(|| client.and_then(|id| state.actor_turn_number(id))).or_else(|| crate::state::requested_turn_number(req));
        Ok(crate::shared_tools::ToolCaller {
            client_id: client.map(String::from),
            actor_key: client.map(|id| state.chats().key_of(id).unwrap_or_else(|| id.to_owned())),
            kind: kind.map(String::from),
            we_run_it: client.is_some_and(|id| crate::within::is_one(id) || state.chats().is_ours(id) == Some(true)),
            turn_number,
            action_turn: Some(state.action_turn(turn_number, child)),
            allowed_tool_globs: None,
            denied_tool_globs: crate::shared_tools::desktop_tool_denials(state.ai_desktops_enabled()),
        })
    };
    match op {
        "set_participant_permissions" => {
            if client.is_some() {
                return Err(ServiceError::Forbidden("Only the owner can change permissions.".into()));
            }
            let id = req.get("connection").and_then(Value::as_str).unwrap_or_default();
            let grants = serde_json::from_value(req.get("permissions").cloned().unwrap_or_default())
                .map_err(|_| ServiceError::BadRequest("Choose permissions from the list.".into()))?;
            state.set_permissions(id, grants)?;
            Ok(json!({"ok":true}))
        }
        "decision_respond" | "look_later" | "confirm_reply" if !session.may(Grant::AnswerQuestions) => Err(ServiceError::Forbidden(
            "Only the recipient or someone they chose can answer this question.".to_string(),
        )),
        // Shortcuts can start listening and change access to a room.
        "trigger_fire" | "profile_set_gesture" | "sound_gesture_record_start" | "sound_gesture_record_sample" | "sound_gesture_record_save"
        | "sound_gesture_delete" | "sound_gesture_practice_match" if !session.may(Grant::ManageShortcuts) => Err(ServiceError::Forbidden(
            "Gestures and sounds are the person's own. Ask them, or use the screen with xdive_act.".to_string(),
        )),
        // It says which company reads what the person's new chats are called.
        "capabilities_set_preferences" if !session.may(Grant::EditLists) && req.contains_key(crate::lists::arrive::SORTED_BY) => {
            Err(ServiceError::Forbidden("Only the person says who sorts new chats.".to_string()))
        }
        // A participant cannot change the user's desktop preference.
        "capabilities_set_preferences"
            if client.is_some() && req.contains_key(crate::computer_rpc::desks::AI_DESKTOPS_SETTING_KEY) =>
        {
            Err(ServiceError::Forbidden("Only the person can turn AI desktops on or off.".to_string()))
        }
        "lists_undo" | "lists_redo" | "lists_remove" if !session.may(Grant::EditLists) => {
            Err(ServiceError::Forbidden("Only the person takes something out of the list or takes a change back here. Use xdive_organize.".to_string()))
        }
        "sink_register" | "sink_heartbeat" | "sink_unregister" | "sink_set_policy" | "device_attention_set"
        | "reply_follow_op" | "reply_follow_state" if session.connection.is_some() => Err(ServiceError::Forbidden(
            "Only the person can manage outputs and device attention.".to_string(),
        )),
        "sink_register" | "sink_heartbeat" | "sink_unregister" | "sink_list" | "sink_set_policy" | "output_plan" => {
            Ok(state.output_op(op, &Value::Object(req.clone())).1)
        }
        "status" | "hello" => Ok(state.status_payload()),
        "ping" => Ok(json!({ "ok": true, "pong": true, "service": crate::state::SERVICE_NAME })),
        "metrics" => Ok(state.metrics_payload()),
        "whoami" => {
            let Some(c) = client.filter(|s| !s.trim().is_empty()) else {
                return Err(ServiceError::BadRequest("whoami needs a client".to_string()));
            };
            Ok(state.whoami(c))
        }
        "actors" if req.get("in_words") == Some(&json!(true)) => Ok(Value::String(state.who_is_here(client))),
        "change_ai" => crate::change_ai::change_ai(state, req, client),
        "actors" | "actors_live" => {
            let mut listed = state.list_actors(Some(req));
            // Working folders require a separate permission.
            if !session.may(Grant::SeeWorkingFolders) {
                listed["actors"].as_array_mut().into_iter().flatten().filter_map(Value::as_object_mut).for_each(|row| drop(row.remove("cwd")));
            }
            Ok(listed)
        }
        "peer_catalog" => Ok(state.peer_catalog_payload()),
        "peer_spawn" => state.spawn_peer(req),
        "peer_set_role" => {
            let id = req
                .get("id")
                .or_else(|| req.get("peer_id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let role = req.get("role").and_then(|v| if v.is_null() { None } else { v.as_str() });
            state.set_peer_role(id, role)
        }
        "peer_stop" => {
            let id = req
                .get("id")
                .or_else(|| req.get("peer_id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            state.stop_peer(id)
        }
        "lists_show" | "lists_add" | "lists_also" | "lists_move" | "lists_name" | "lists_colour" | "lists_icon"
        | "lists_says" | "lists_place" | "lists_picture"
        | "lists_fold" | "lists_pin" | "lists_close" | "lists_group" | "lists_ungroup" | "lists_remove" | "lists_undo" | "lists_redo" => crate::lists::op(state, op, req, client),
        "lists_gaps" => crate::lists::gaps(state, req),
        "organize" => crate::lists::organize(state, req, client),
        "rooms_list" => Ok(state.list_rooms_payload()),
        "room_create" => state.create_or_activate_room(req),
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
        "place_sticker" => {
            let fallback_actor = client.unwrap_or("person");
            state.place_sticker(req, fallback_actor)
        }
        "delete_sticker" => {
            let item_id = req
                .get("item_id")
                .or_else(|| req.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            state.delete_sticker(item_id)
        }
        "sticker_catalog" => Ok(state.sticker_catalog()),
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
        "decision_put" | "proactive_suggest" if client.is_some() => {
            state.ask_in_words(req, None)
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
            let actor = client.or(Some("actor:local"));
            if let Some(card) = req.get("card").and_then(Value::as_str) {
                return state.answer_a_card(card, choice_id, modality, actor);
            }
            let metadata = req.get("metadata").cloned();
            state.decision_respond(decision_id, choice_id, modality, actor, metadata)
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
                Err(ServiceError::BadRequest(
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
                        .and_then(|arr| crate::chats::who_is(arr, aid))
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
                Err(ServiceError::BadRequest(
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
                        .and_then(|arr| crate::chats::who_is(arr, aid))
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
                if !crate::hub_ops::kicked_req_keys(req, None).is_empty() {
                    let _ = state.unkick_actor(req);
                }
                Ok(resp)
            } else {
                Err(ServiceError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("actor_open_in failed")
                        .to_string(),
                ))
            }
        }
        "harness_open_prefs_get" | "harness_open_prefs_set" => {
            let val = Value::Object(req.clone());
            let resp = crate::harness_attach::dispatch_harness_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(ServiceError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("harness_open_prefs failed")
                        .to_string(),
                ))
            }
        }
        "actor_rename" => {
            let peer_id = req
                .get("actor_id")
                .or_else(|| req.get("id"))
                .or_else(|| req.get("key"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            state.rename_peer_identity(peer_id, req)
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
        "proactive_decide_suggestion" => {
            let val = Value::Object(req.clone());
            let resp = crate::hub_ops::dispatch_hub_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(ServiceError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("proactive op failed")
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
            Ok(state.harnesses_catalog_payload())
        }
        "sound_gesture_list"
        | "sound_gesture_record_start"
        | "sound_gesture_record_sample"
        | "sound_gesture_record_save"
        | "sound_gesture_delete"
        | "sound_gesture_practice_match"
        | "gesture_pool_list"
        | "gesture_pool_install_pack" => state
            .sound_gestures()
            .handle_op(op, req)
            .map_err(ServiceError::BadRequest),
        // A gesture, hotkey, or silently spoken word the app noticed: execute ALL bound operations with typed args.
        "trigger_fire" => {
            let word = |k: &str| req.get(k).and_then(|v| v.as_str()).map(str::trim).unwrap_or("");
            let modality = word("modality");
            let key = word("key");
            let mut ops = state.sound_gestures().bound_operations(modality, key);
            if ops.is_empty() {
                let fallback_op = Some(word("action").to_string())
                    .filter(|action| !action.is_empty())
                    .or_else(|| state.moments().takes(modality, key));
                if let Some(op_name) = fallback_op {
                    let fallback_args = req
                        .get("args")
                        .cloned()
                        .filter(|v| v.is_object())
                        .unwrap_or_else(|| json!({}));
                    ops.push(crate::sound_gestures::TriggerOpCall {
                        op: op_name,
                        args: fallback_args,
                    });
                }
            }
            let mut results: Vec<Value> = Vec::with_capacity(ops.len());
            let mut all_ok = true;
            for call in &ops {
                let mut params = json!({
                    "modality": modality,
                    "key": key,
                    "args": call.args,
                });
                if let (Some(obj), Some(args_obj)) = (params.as_object_mut(), call.args.as_object()) {
                    for (k, v) in args_obj {
                        obj.insert(k.clone(), v.clone());
                    }
                }
                let ok = crate::sound_gestures::dispatch_trigger_operation(state, &call.op, &params, client);
                if !ok {
                    all_ok = false;
                }
                results.push(json!({ "op": call.op, "ok": ok }));
            }
            let first_op = ops.first().map(|c| c.op.clone()).unwrap_or_default();
            let fired = !ops.is_empty() && all_ok;
            Ok(json!({
                "ok": ops.is_empty() || all_ok,
                "fired": fired,
                "operation": first_op,
                "operations": results,
            }))
        }
        // An AI says something happened ("Build failed"); the app plays the chime picked for it, if there is one.
        "chime" => {
            let event = req.get("event").and_then(|v| v.as_str()).map(str::trim).unwrap_or("");
            if event.is_empty() {
                return Err(ServiceError::BadRequest("chime needs an event, such as \"Build failed\"".to_string()));
            }
            let plain = crate::voice::turn_pipeline::normalize_command_phrase;
            let saved: Value = std::fs::read_to_string(state.data_dir_resolved().join("chimes-schedules.json"))
                .ok()
                .and_then(|raw| serde_json::from_str(&raw).ok())
                .unwrap_or_default();
            let events: Vec<&str> = saved["chimes"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|c| c["enabled"] == true)
                .filter_map(|c| c["event_kind"].as_str())
                .collect();
            let sent = events.iter().any(|e| plain(e) == plain(event))
                && !state.is_kicked_request(client, req)
                && !state.is_actor_muted(client);
            if sent {
                state.broadcast_ws(&json!({ "type": "chime:event", "event": event, "actor_id": client.unwrap_or("") }));
            }
            Ok(json!({ "ok": true, "sent": sent, "events": events }))
        }
        // The app names the person; only tools that hold a whole profile pass it in.
        "profile_set_gesture" if !req.contains_key("profile") => state.profile_stateful_op("set_gesture", req, kind),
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
                Err(ServiceError::BadRequest(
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
                    Err(ServiceError::BadRequest(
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
        "profiles_list" => Ok(state.profiles_list_stateful()),
        "profile_select" => state.profile_stateful_op("select", req, kind),
        "profile_get" => state.profile_stateful_op("get", req, kind),
        "shelf_inspect" => Ok(crate::voice::VoiceRuntime::model_shelf()),
        "voice_list_stack" => Ok(state.voice_runtime().voice_stack_status()),
        "voice_configure_stack" => {
            let by = state.voice_changer(client);
            state
                .configure_voice_stack(req, Some(by.as_str()))
                .map_err(ServiceError::BadRequest)
        }
        "voice_register_engine" => {
            let by = state.voice_changer(client);
            state
                .register_voice_engine(req, Some(by.as_str()))
                .map_err(ServiceError::BadRequest)
        }
        "voice_answer_change" => Err(ServiceError::Forbidden(
            "Only the person can answer this.".to_string(),
        )),
        "profile_rename" => state.profile_stateful_op("rename", req, kind),
        "profile_set_calibration" => state.profile_stateful_op("set_calibration", req, kind),
        "profile_returnable_setups" => state.profile_stateful_op("returnable_setups", req, kind),
        "voice_gate_set" => state.set_voice_gate(req),
        "voice_gate_get" => Ok(state.get_voice_gate()),
        "profile_voice_enroll" => state
            .voice_runtime()
            .speaker_gate()
            .enroll_voice_sample(state, req),
        "show" => {
            if state.is_kicked_request(client, req) {
                return Err(ServiceError::Forbidden(crate::hub_ops::KICKED_REFUSAL_ERROR.to_string()));
            }
            let who = client.filter(|s| !s.is_empty()).ok_or_else(|| ServiceError::BadRequest("Show the page from your own chat.".into()))?;
            let shown = crate::shown::show(state, req, who)?;
            let clear = Map::from_iter([("client".to_string(), json!(who))]);
            let place = ["x", "y", "width", "height"].map(|key| &shown["place"][key]);
            if let Ok(screen) = state.computer_rpc().screen_of(state, &clear) {
                let _ = screen.clear_marks(state, &clear, &[], Some(place));
            }
            Ok(shown)
        }
        "may_i" => {
            let ai = client.unwrap_or_default();
            let Some(name) = state.chats().running_name(ai).filter(|_| !state.is_kicked_request(client, req)) else {
                return Ok(json!({ "behavior": "deny", "message": "Only a program xDive started can ask this way." }));
            };
            Ok(state.computer_rpc().may_i(ai, &name, req, Duration::from_secs(120), &|say| state.broadcast_ws(&say) > 0))
        }
        // What they said to an AI that asked before the app had a session. No `approved`: nobody answered.
        "confirm_reply" => {
            let id = req.get("confirm_id").and_then(Value::as_str).unwrap_or_default();
            Ok(json!({ "ok": state.computer_rpc().resolve_confirm_reply(id, req.get("approved").and_then(Value::as_bool)) }))
        }
        "observe" | "find" | "elements" | "act" | "mark" | "cursor" => {
            // A direct act and a tool use the same server binding. Never recover it from arguments.
            let direct = if op == "act" && action.is_none() { Some(tool_caller()?) } else { None };
            let client = direct.as_ref().and_then(|caller| caller.client_id.as_deref()).or(client);
            let action = action.as_ref().or_else(|| direct.as_ref()?.action_turn.as_ref());
            if let Some(turn) = action { state.with_action(turn, || ())?; }
            // Whom the person sent away neither sees the screen nor touches it.
            if state.is_kicked_request(client, req) {
                return Err(ServiceError::Forbidden(crate::hub_ops::KICKED_REFUSAL_ERROR.to_string()));
            }
            // What the person gave it is no look at their screen.
            if let Some(name) = req.get("picture").and_then(Value::as_str).filter(|_| op == "observe") {
                let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
                return crate::computer_rpc::given(&home.join(crate::computer_rpc::GIVEN), name);
            }
            // What an AI is told and does is its own: its numbers, its marks, the person's rules about it.
            let mut asked = req.clone();
            asked.insert("client".to_string(), json!(client));
            let screen = state.computer_rpc().screen_of(state, &asked)?;
            // It may not look yet: the person is asked now.
            if let Some(ai) = client.filter(|_| op != "cursor" && Arc::ptr_eq(&screen, state.computer_rpc()) && screen.may_nobody_look()) {
                state.wants_to_look(ai);
            }
            match op {
                "observe" => screen.op_observe(state, &asked),
                "find" => screen.op_find(state, &asked),
                "elements" => screen.op_elements(&asked),
                "mark" => screen.op_mark(state, &asked),
                // The cursors are on the person's own screen.
                "cursor" => state.computer_rpc().op_cursor(state, &asked),
                _ => screen.act_on_turn(state, &asked, action.expect("act resolved its caller")),
            }
        }
        // Per-user data switch in capabilities-settings.json (`ai_desktops_enabled`, default true).
        "virtual_display" if !state.ai_desktops_enabled() => Err(ServiceError::BadRequest(crate::computer_rpc::desks::DISABLED_BY_USER.to_string())),
        "check" | "decide" | "virtual_display" => {
            let mut asked = req.clone();
            asked.insert("client".to_string(), json!(client));
            let all = state.computer_rpc();
            match op {
                "virtual_display" => all.op_virtual_display(state, &asked),
                "check" => all.screen_of(state, &asked)?.op_check(state, &asked),
                _ => all.screen_of(state, &asked)?.op_decide(state, &asked),
            }
        }
        // They said "Later" to an AI that wanted to look.
        "look_later" => {
            state.tell_who_waits(false);
            Ok(json!({ "ok": true }))
        }
        "resolve_ladder" => state.computer_rpc().op_resolve_ladder(req),
        "user_settings" => crate::user_settings::op_user_settings(state, req),
        "compiled_bindings" => crate::compiled_bindings::op_compiled_bindings(state, req),
        "compiled_leases" => crate::compiled_bindings::op_compiled_leases(state, req, false),
        "window_policy" => crate::window_policy::op_window_policy(state, req),
        "activity_field" => crate::activity_field::op_activity_field(state, req),
        "capabilities" => crate::activity_field::op_capabilities(state, req),
        "mode" | "set_mode" => crate::user_settings::op_public_mode(state, req),
        "cancel" | "stop" => {
            if client.is_none() { state.revoke_user_turn(); }
            let mut asked = req.clone();
            asked.insert("client".to_string(), json!(client));
            state.computer_rpc().op_cancel(&asked)
        }
        "set_target" => {
            let mut asked = req.clone();
            let session = client.map(|id| state.session_of(id).unwrap_or_else(|| id.to_string()));
            asked.insert("actor_session".to_string(), json!(session));
            state.computer_rpc().op_set_target(&asked)
        }
        "surface_share"
        | "surface_list"
        | "surface_stop"
        | "surface_revoke"
        | "surface_routes"
        | "surface_publish"
        | "surface_join"
        | "surface_acl"
        | "share_grant"
        | "share_revoke"
        | "share_list" => {
            let mut prepared = req.clone();
            if op == "surface_publish" && !prepared.contains_key("kind") {
                if let Some(sk) = prepared
                    .get("surface_kind")
                    .and_then(|v| v.as_str())
                    .map(String::from)
                    .or_else(|| kind.map(String::from))
                {
                    prepared.insert("kind".to_string(), Value::String(sk));
                }
            }
            state
                .surfaces_party()
                .dispatch_surface_op(state, op, &prepared, client)
        }
        "party_status"
        | "party_set_mode"
        | "party_knock"
        | "party_respond"
        | "roster_list"
        | "roster_upsert"
        | "roster_presence"
        | "drop_send"
        | "drop_list"
        | "drop_ack" => {
            let mut prepared = req.clone();
            if op == "drop_send" && !prepared.contains_key("payload_kind") {
                if let Some(k) = kind {
                    prepared.insert("payload_kind".to_string(), Value::String(k.to_string()));
                }
            } else if matches!(op, "roster_list" | "roster_upsert") && !prepared.contains_key("kind") {
                if let Some(k) = kind {
                    prepared.insert("kind".to_string(), Value::String(k.to_string()));
                }
            }
            state
                .surfaces_party()
                .dispatch_party_or_drop_op(state, op, &prepared, client)
        }
        "tour" => crate::tours::op(state, req, client),
        "mcp_validate_token" | "mcp_parse_http_bind" => {
            let val = Value::Object(req.clone());
            let resp = crate::mcp_ops::dispatch_mcp_op(op, &val)
                .unwrap_or_else(|| json!({ "ok": false, "error": format!("{op} failed") }));
            if resp.get("ok").and_then(|v| v.as_bool()) == Some(true) {
                Ok(resp)
            } else {
                Err(ServiceError::BadRequest(
                    resp.get("error")
                        .and_then(|v| v.as_str())
                        .unwrap_or("mcp op failed")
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
                Err(ServiceError::BadRequest(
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
        "voice_readiness" => Ok(state.voice_runtime().readiness_summary()),
        "memory_store_fact" => {
            let input: crate::memory_store::ScreenFactInput =
                serde_json::from_value(Value::Object(req.clone()))
                    .map_err(|e| ServiceError::BadRequest(format!("invalid memory_store_fact payload: {e}")))?;
            match state.memory_store().record_screen_fact(&input) {
                Ok(outcome) => Ok(json!({ "ok": true, "outcome": outcome })),
                Err(e) => Err(ServiceError::Internal(e)),
            }
        }
        "memory_search" => {
            let q = req.get("q").or_else(|| req.get("query")).and_then(|v| v.as_str()).unwrap_or("");
            let limit = req
                .get("limit")
                .and_then(|v| v.as_u64())
                .map(|n| n as usize)
                .unwrap_or(20)
                .clamp(1, 200);
            let include_inactive = req
                .get("include_inactive")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let facts = state.memory_store().search_facts(q, limit, include_inactive);
            Ok(json!({
                "ok": true,
                "query": q,
                "count": facts.len(),
                "facts": facts,
                "status": state.memory_store().status_json(),
            }))
        }
        "memory_dream" => match state.memory_store().auto_dream() {
            Ok(report) => Ok(json!({ "ok": true, "report": report })),
            Err(e) => Err(ServiceError::Internal(e)),
        },
        "memory_clear" => match state.memory_store().clear() {
            Ok(cleared) => Ok(json!({ "ok": true, "cleared": cleared })),
            Err(e) => Err(ServiceError::Internal(e)),
        },
        "listen" => {
            let timeout_s = req
                .get("timeout_s")
                .and_then(|v| v.as_f64())
                .unwrap_or(0.0)
                .clamp(0.0, 60.0);
            let actor = req
                .get("name")
                .and_then(|v| v.as_str())
                .or(client);
            // When a listening AI re-enters `listen`, retire the previous `"heard"` turn's
            // turn number & grant so Turn 2+ replies are never fenced behind Turn 1's stale turn number.
            if let Some(listener_id) = client.or(actor) {
                state.retire_previous_heard_turn(listener_id);
            }
            // Somebody who is removed while they listen hears nothing more.
            let is_out = || state.is_kicked_request(actor, req) || state.is_kicked_request(client, req);
            let heard = if is_out() { None } else { state.hear_line(actor, client, Duration::from_secs_f64(timeout_s), is_out) };
            Ok(match heard {
                Some(heard) => {
                    let heard_turn_number = client
                        .or(actor)
                        .and_then(|id| state.begin_heard_turn(id, heard.started_at_turn));
                    let mut out = json!({
                        "heard": true,
                        "text": heard.text,
                        "targets": heard.target_actors,
                        "ts_ms": heard.ts_ms,
                    });
                    if let Some(ep) = heard_turn_number.filter(|&e| e > 0) {
                        out["turn_number"] = json!(ep);
                    }
                    out
                }
                None if is_out() => json!({
                    "ok": false,
                    "kicked": true,
                    "heard": false,
                    "error": crate::hub_ops::KICKED_REFUSAL_ERROR,
                }),
                None => Value::Null,
            })
        }
        "say" => {
            let text = req
                .get("text")
                .or_else(|| req.get("input"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if text.is_empty() {
                return Err(ServiceError::BadRequest("say requires non-empty text".to_string()));
            }
            if state.is_kicked_request(client, req) {
                return Ok(json!({
                    "ok": false,
                    "spoken": false,
                    "kicked": true,
                    "error": crate::hub_ops::KICKED_REFUSAL_ERROR,
                    "words": crate::hub_ops::KICKED_REFUSAL_ERROR,
                }));
            }
            let requested_turn_number = crate::state::requested_turn_number(req);
            let effective_turn_number = requested_turn_number.or_else(|| client.and_then(|c| state.actor_turn_number(c)));
            let is_late = || effective_turn_number.is_some_and(|turn_number| client.map_or_else(|| state.is_turn_number_stale(Some(turn_number)), |client| state.has_newer_words(client, turn_number)));
            // Whatever cut it off may have been a cough, and then this still counts.
            let (began, turn) = (std::time::Instant::now(), state.newest_words());
            if effective_turn_number.is_some() && state.is_cut_off() { state.hears_them_out(began, turn); }
            let superseded = |name: Option<&str>| {
                let words = crate::voice::speaks_with::SUPERSEDED;
                json!({
                    "ok": false, "spoken": false, "stale_turn": true,
                    "current_turn_number": state.current_turn_number(),
                    "words": name.map_or_else(|| words.to_owned(), |name| format!("{words} You are {name} here.")),
                })
            };
            if is_late() { return Ok(superseded(None)); }
            let is_wanted = || !is_late();
            let from_ai = client.is_some();
            let voice_requested = voice_requested || (from_ai && client.is_some_and(|actor| state.was_asked_out_loud(actor)));
            // Use the same cursor and volume when the program speaks over its own connection.
            let raw_client = client;
            let added = client.and_then(|id| state.chats().key_of(id)).filter(|key| key.starts_with("peer:"));
            let client = added.as_deref().or(client);
            if crate::said::is_a_dash(text) {
                client.into_iter().for_each(|client| state.kept_quiet(client));
                return Ok(json!({ "ok": true, "spoken": false, "words": "Nobody hears a dash, so it stays quiet.", "engine": "rust:kokoro" }));
            }
            if state.is_actor_muted(client) {
                return Ok(json!({
                    "ok": true,
                    "spoken": false,
                    "muted": true,
                    "words": "The person has muted you, so nobody heard that.",
                }));
            }
            // Who speaks is who is connected: nobody puts words beside somebody else's cursor.
            let who = client.and_then(|client| state.who(client));
            let asked_voice = req.get("voice").and_then(|v| v.as_str());
            let synthesize_only = req
                .get("synthesize_only")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let said = |keys: &[&str]| keys.iter().find_map(|key| req.get(*key)?.as_str()).map(str::trim).filter(|said| !said.is_empty());
            let name = who.map(|who| who.call_name).or_else(|| said(&["speaker", "speaker_name", "name"]).map(String::from));
            // What is spoken, when that is less than what is shown.
            let aloud = req.get("aloud").and_then(|v| v.as_str()).unwrap_or(text);
            // What its quick half says isn't what the chat itself brings.
            if !synthesize_only && req.get("quick_half") != Some(&json!(true)) {
                if let Some(raw_c) = raw_client.filter(|c| !c.trim().is_empty()) {
                    state.chats().spoke(raw_c);
                }
            }
            use crate::voice::delivery_receipt::{build_delivery_receipt, format_truthful_words, DeliveryState};
            let policy = state.device_sync().output_policy();
            let id = crate::output_router::next_line_id();
            let mut envelope = req.clone();
            envelope.entry("reply_id").or_insert_with(|| json!(id));
            if from_ai {
                for key in ["target_uid", "sink_id", "target_sink_id", "user_pinned", "allow_virtual_capture",
                            "min_privacy_scope", "profile", "modality", "surface_id"] {
                    envelope.remove(key);
                }
                envelope.insert("reply_id".into(), json!(id));
            }
            envelope.insert("turn_number".into(), json!(effective_turn_number));
            let envelope = Value::Object(envelope);
            let prepared = crate::output_router::prepare(state, &envelope, synthesize_only, voice_requested);
            use crate::output_router::DeskAudience;
            let show_words = !synthesize_only && req.get("again").and_then(Value::as_bool) != Some(true);
            let explicit_targets: Vec<String> = req
                .get("to")
                .or_else(|| req.get("target_actor_ids"))
                .map(|v| match v {
                    Value::String(s) => vec![s.clone()],
                    Value::Array(arr) => arr.iter().filter_map(|x| x.as_str().map(String::from)).collect(),
                    _ => Vec::new(),
                })
                .unwrap_or_default();
            let mut delivered_to: Vec<String> = Vec::new();
            let desk_event = if show_words {
                let speaker_id = client.or_else(|| said(&["actor_id", "speaker_id"])).unwrap_or("");
                let speaker_name = name.as_deref().unwrap_or(if matches!(speaker_id, "" | "client") { "Peer" } else { speaker_id });
                // Which AIs may know it was decided when it was asked for, and not by where it plays. A private line is for the person alone.
                if !speaker_id.is_empty() && !policy.private_speech(&envelope) {
                    let room_text = if aloud.trim().is_empty() { text } else { aloud };
                    state.spoke_in_room(speaker_id, speaker_name, room_text);
                    if req.get("quick_half") != Some(&json!(true)) {
                        delivered_to = state.deliver_ai_room_speech(
                            speaker_id,
                            room_text,
                            &explicit_targets,
                            &id,
                            effective_turn_number,
                        );
                    }
                }
                json!({ "type": policy.visual_fallback.event, "event": {
                    "id": id,
                    "mine": false,
                    "actor_id": speaker_id,
                    "speaker_id": speaker_id,
                    "speaker_name": speaker_name,
                    "text": text,
                    "modality": "voice",
                    "partial": false,
                } })
            } else { Value::Null };
            let mut ws_subscriber_count = if show_words && matches!(prepared.plan.desk_audience, DeskAudience::Everyone) {
                state.broadcast_ws(&desk_event)
            } else { 0 };
            let (spoken, available) = state.say_routed(prepared, aloud, asked_voice, client, synthesize_only, &envelope, &is_wanted);
            if spoken.was_withheld() { return Ok(superseded(name.as_deref())); }
            let send = |event: &Value| match &spoken.desk_audience {
                DeskAudience::Surface(surface) => state.send_ws_to_surface(surface, event),
                DeskAudience::Everyone => state.broadcast_ws(event),
                DeskAudience::Suppressed => 0,
            };
            if show_words && matches!(spoken.desk_audience, DeskAudience::Surface(_)) {
                ws_subscriber_count = send(&desk_event);
            }
            let mut receipt = build_delivery_receipt(spoken.audio, &policy.audibility_gate, ws_subscriber_count, synthesize_only, None);
            let mut queue_error = None;
            if !synthesize_only {
                // A surface already has a keyed part. Never duplicate it in the shared wake queue.
                if !spoken.ok && !matches!(receipt.audio.error_code.as_deref(), Some("quiet_hours" | "voice_locked" | "empty_text" | "zero_volume" | "route_changed" | "macos_output_unavailable"))
                    && !receipt.audio.stopped_early && !receipt.audible && ws_subscriber_count == 0 && matches!(spoken.desk_audience, DeskAudience::Everyone)
                    && !receipt.audio.dispatched && !spoken.is_unsure && !receipt.audio.partial && receipt.audio.rendered_frames == 0 {
                    if is_late() { return Ok(superseded(name.as_deref())); }
                    let saved = state.device_sync().keep_offline_line(text, envelope["surface_id"].as_str());
                    if let Some(seq) = saved["seq"].as_u64().filter(|_| saved["ok"] == true) {
                        receipt.outbox.queued = true;
                        receipt.outbox.seq = Some(seq);
                        receipt.state = DeliveryState::QueuedOffline;
                    } else {
                        queue_error = Some(saved["error"].as_str().unwrap_or("Could not save the offline line").to_owned());
                        receipt.reason = queue_error.clone();
                        receipt.state = DeliveryState::Failed;
                    }
                }
                send(&json!({
                    "type": policy.visual_fallback.receipt_event, "id": id, "receipt": receipt,
                    "available_physical_sinks": available, "elevated_dwell_ms": policy.visual_fallback.elevated_dwell_ms,
                }));
            }
            Ok(json!({
                "ok": queue_error.is_none() && (spoken.ok || ws_subscriber_count > 0 || receipt.outbox.queued),
                "error": queue_error,
                "spoken": !synthesize_only && spoken.ok && !receipt.audio.dispatched
                    && !receipt.audio.stopped_early && !matches!(receipt.audio.backend.as_str(), "mute" | "stream")
                    && receipt.audio.audible != Some(false),
                "audible": receipt.audible,
                "verified": receipt.audible && receipt.confidence != crate::voice::delivery_receipt::AudibilityConfidence::Low,
                "state": receipt.state, "confidence": receipt.confidence, "receipt": receipt,
                "cut_before_playback": receipt.audio.stopped_early && receipt.audio.confirmed_zero_frames,
                "voice": spoken.voice.as_deref().or(asked_voice), "latency_ms": spoken.ms, "bytes": spoken.bytes,
                "engine": receipt.audio.backend,
                "delivered_to": delivered_to,
                "words": format_truthful_words(&receipt, name.as_deref()),
            }))
        }
        "voice_volume_set" => state.set_voice_volume(req).map_err(ServiceError::BadRequest),
        "actor_mute" | "actor_unmute" => {
            let actor_id = req
                .get("actor_id")
                .or_else(|| req.get("id"))
                .or_else(|| req.get("name"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            Ok(state.set_actor_muted(actor_id, op == "actor_mute"))
        }
        "kick" | "actor_kick" | "actor_leave" => Ok(state.kick_actor(req)),
        "call_leave" => Ok(state.handle_call_leave(req, client)),
        "call_end" => Ok(state.handle_call_end(req, client)),
        "call_mic" => Ok(state.handle_call_mic(req, client)),
        "call_roster" => Ok(state.handle_call_roster(req, client)),
        "call_voice_control" => Ok(state.handle_call_voice_control(req, client)),
        "call_chrome" => Ok(state.handle_call_chrome(req, client)),
        "unkick" | "actor_unkick" | "reinvite" | "actor_reinvite" | "invite" | "actor_invite" => {
            Ok(state.unkick_actor(req))
        }
        "kicked_actors" | "actors_kicked" => Ok(state.list_kicked_actors()),
        "capabilities_set_preferences" => {
            let reply = state.save_capabilities_preferences(req);
            if reply["ok"] == true && req.contains_key(crate::lists::arrive::SORTED_BY) {
                crate::lists::arrive::tell_sorting(state);
            }
            Ok(reply)
        }
        "space_layer_publish"
        | "space_layer_grant"
        | "space_layer_revoke"
        | "space_layer_sync" => Ok(state.space_layer_control_op(op, req)),
        "mic" => {
            let mic_state = req
                .get("state")
                .and_then(|v| v.as_str())
                .unwrap_or("open");
            Ok(json!({ "ok": true, "state": mic_state }))
        }
        "actor_steer" => {
            let text = req
                .get("text")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            if text.is_empty() {
                return Err(ServiceError::BadRequest("actor_steer requires text".to_string()));
            }
            let mut targets: Vec<String> = req
                .get("targeted_actor_ids")
                .or_else(|| req.get("actor_ids"))
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(str::trim).filter(|s| !s.is_empty()).map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            if let Some(single) = req
                .get("actor_id")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if !targets.iter().any(|t| t == single) {
                    targets.push(single.to_string());
                }
            }
            let had_explicit_targets = !targets.is_empty();
            if !had_explicit_targets {
                let req_room = req.get("room_id").and_then(|v| v.as_str());
                targets = state.collect_broadcast_actor_targets(req_room);
            }
            let (allowed_targets, skipped_kicked) = state.filter_kicked_targets(&targets);
            if had_explicit_targets && allowed_targets.is_empty() {
                return Ok(json!({
                    "ok": false,
                    "kicked": true,
                    "delivered": false,
                    "targets": [],
                    "target_count": 0,
                    "skipped_kicked": skipped_kicked,
                    "dispatched": [],
                    "dispatched_count": 0,
                    "error": crate::hub_ops::KICKED_REFUSAL_ERROR,
                    "engine": "rust",
                }));
            }
            let modality = req.get("modality").and_then(|v| v.as_str()).unwrap_or("text");
            let takers = if modality == "voice" && session.may(Grant::OpenTurns) {
                state.who_takes(&allowed_targets, text)
            } else {
                crate::voice::room::Takers { who: allowed_targets.clone(), room: allowed_targets.clone(), ..Default::default() }
            };
            let (targets, called_by_name) = (takers.who, takers.called_by_name);
            let opens_turn = session.may(Grant::OpenTurns);
            let wakes = req.get("invoke_bridge").and_then(|v| v.as_bool()).unwrap_or(true);
            let opened = (opens_turn && wakes && !targets.is_empty() && crate::hub_ops::is_somebody(&targets))
                .then(|| state.open_user_turn_for_dispatch(None, &targets, true, true));
            let turn_number = opened.as_ref().map(|turn| turn.turn_number)
                .or_else(|| opens_turn.then(|| state.revoke_user_turn()));
            let said = crate::said::Said {
                speaker: None,
                called_by_name,
                room: &takers.room,
                text,
                modality,
                from: client,
                event_id: None,
                for_all: !had_explicit_targets,
                wakes,
                answered: false,
            };
            let mut resp = state.hand_over_with_turn(&said, &targets, turn_number);
            if let Some(opened) = &opened {
                state.prune_inactive_turn_targets(opened, &resp);
            }
            if let Some(ep) = turn_number {
                resp["turn_number"] = json!(ep);
            }
            if !skipped_kicked.is_empty() {
                resp["skipped_kicked"] = json!(skipped_kicked);
            }
            Ok(resp)
        }
        "trigger" => {
            let dry_run = req.get("dry_run").and_then(|v| v.as_bool()).unwrap_or(false);
            let wait_for_spawns = req.get("wait_for_spawns").and_then(|v| v.as_bool()).unwrap_or(false);
            // Whom the person calls stays in the room. No AI can bring one that does.
            let stays = req.get("stays") == Some(&json!(true)) && session.may(Grant::KeepInRoom);
            let project = req.get("project").and_then(|v| v.as_str());
            let harness = req.get("harness").and_then(|v| v.as_str());
            let (trigger, options) = crate::flow_dispatch::build_trigger_request(
                &Value::Object(req.clone()),
                client.unwrap_or("person"),
            );
            let sessions: Vec<Value> = if let Some(explicit) = req.get("sessions").and_then(|v| v.as_array()) {
                explicit.clone()
            } else {
                let normalized_listeners: Vec<Value> = state
                    .listening_actors(None)
                    .into_iter()
                    .map(|mut row| {
                        if let Some(obj) = row.as_object_mut() {
                            if obj.get("client").and_then(|v| v.as_str()).unwrap_or("").is_empty() {
                                if let Some(id) = obj.get("id").and_then(|v| v.as_str()).map(String::from) {
                                    obj.insert("client".to_string(), Value::String(id));
                                }
                            }
                        }
                        row
                    })
                    .collect();
                let active_spawns = crate::wake::list_active_spawns(false);
                crate::flow_dispatch::build_open_session_rows(&normalized_listeners, &active_spawns)
            };
            let sessions = state.filter_kicked_sessions(&sessions);
            let plan = crate::flow_dispatch::decide_dispatch(&trigger, &sessions, &options, None, None);
            if plan.get("ok").and_then(|v| v.as_bool()) != Some(true) {
                return Err(ServiceError::BadRequest(
                    plan.get("refused")
                        .and_then(|v| v.as_str())
                        .unwrap_or("trigger refused")
                        .to_string(),
                ));
            }
            let actions = plan.get("actions").and_then(|v| v.as_array()).cloned().unwrap_or_default();
            let mut woken = Vec::new();
            let mut steered = Vec::new();
            let mut spawned = Vec::new();
            if !dry_run {
                let text = trigger.get("text").and_then(|v| v.as_str()).unwrap_or("");
                let modality = trigger.get("modality").and_then(|v| v.as_str()).unwrap_or("trigger");
                for act in &actions {
                    let dec = act.get("decision").and_then(|v| v.as_str()).unwrap_or("");
                    let sid = act.get("session_id").and_then(|v| v.as_str()).unwrap_or("");
                    let actor = act.get("actor").and_then(|v| v.as_str()).unwrap_or("worker");
                    match dec {
                        "wake" | "steer" if !sid.is_empty() => {
                            let recs = state.tell(text, &[sid.to_string()], Some(modality));
                            if dec == "steer" {
                                steered.extend(recs);
                            } else {
                                woken.extend(recs);
                            }
                        }
                        "spawn" => {
                            let title = act.get("title").and_then(|v| v.as_str()).or(Some(text));
                            let words = state.words_for_ai(text, modality, None, modality == "voice" && state.voice_runtime().speaks_replies());
                            spawned.push(match harness.filter(|_| stays) {
                                Some(harness) => state.call_to_stay(project, harness, &words, actor)?,
                                None => state.spawn_parallel_worker(project, title, harness, &words, actor, wait_for_spawns)?,
                            });
                        }
                        _ => {}
                    }
                }
            }
            Ok(json!({
                "ok": true,
                "modality": plan.get("modality"),
                "actions": actions,
                "woken": woken,
                "steered": steered,
                "spawned": spawned,
            }))
        }
        "tool_catalog" => {
            let wire_name = req
                .get("wire_format")
                .and_then(Value::as_str)
                .unwrap_or("mcp_jsonrpc");
            let wire_fmt = crate::shared_tools::wire_format_by_name(wire_name);
            let caller = tool_caller()?;
            let formatted = crate::shared_tools::format_tools(
                crate::shared_tools::model_catalog(),
                &wire_fmt,
                &caller,
                req.get("preamble").and_then(Value::as_str),
            );
            Ok(json!({
                "ok": true,
                "wire_format": wire_fmt.wire_format,
                "tools": formatted.wire_tools,
                "instructions": formatted.shared_instructions,
                "mutating_tools": formatted.mutating_tool_names,
                "progressive_discovery_active": formatted.progressive_discovery_active,
                "total_permitted_tools": formatted.total_permitted_tools,
                "inline_tools_count": formatted.inline_tools_count,
                "format_us": formatted.format_us,
                "wire_schema_bytes": formatted.wire_schema_bytes,
            }))
        }
        "tool_exec" => {
            let tool_name = req
                .get("tool")
                .or_else(|| req.get("name"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| ServiceError::BadRequest("missing tool name".to_string()))?;
            let raw_args = req
                .get("arguments")
                .cloned()
                .unwrap_or_else(|| Value::Object(Map::new()));
            let wire_name = req
                .get("wire_format")
                .and_then(Value::as_str)
                .unwrap_or("mcp_jsonrpc");
            let caller = tool_caller()?;
            let outcome = if req.contains_key("wire_format") || matches!(tool_name, "observe" | "act") {
                crate::shared_tools::for_model(state, &caller, tool_name, &raw_args)
            } else {
                crate::shared_tools::run_tool(state, &caller, tool_name, &raw_args)
            };
            Ok(crate::shared_tools::format_tool_result(&outcome, wire_name))
        }
        op if op.starts_with("moments_") || op.starts_with("moment:") => crate::moments::op(state, op, req, client),
        "" => Err(ServiceError::BadRequest("missing op".to_string())),
        other => {
            if let Some(resp) =
                crate::device_sync::handle_socket_op(state.device_sync(), state, other, req)
            {
                return Ok(resp);
            }
            Err(ServiceError::BadRequest(format!("unknown op: {other}")))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;

    fn temp_state(tag: &str) -> (Arc<ServiceState>, PathBuf) {
        let short_tag = tag;
        let dir = PathBuf::from("/tmp").join(format!(
            "xdk-{short_tag}-{}-{}",
            std::process::id(),
            crate::state::now_unix_ms() % 1_000_000
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let mut cfg = ServiceConfig::default();
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        cfg.enable_native_engines = false;
        (Arc::new(ServiceState::new(cfg)), dir)
    }

    #[test]
    fn only_the_owner_can_lend_a_permission_and_it_ends_on_disconnect() {
        let (state, dir) = temp_state("grant");
        let id = format!("mcp_rust_test_{}", std::process::id());
        let request = json!({"connection":id,"permissions":["manage_room"]});
        let grant = |from| dispatch_op(&state, "set_participant_permissions", request.as_object().unwrap(), from, None);
        assert!(grant(None).is_err());
        state.register_present(&id, &Map::new()).unwrap();
        assert!(grant(Some(&id)).is_err());
        grant(None).unwrap();
        let session = crate::grants::resolve_user_session(&state, Some(&id));
        assert!(session.may(crate::grants::Grant::ManageRoom));
        assert!(!session.may(crate::grants::Grant::AnswerQuestions));
        state.release_present(&id);
        assert!(!session.may(crate::grants::Grant::ManageRoom));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn tools_from_a_local_session_keep_the_original_turn_after_interruption() {
        let (state, dir) = temp_state("bound");
        let actor = "peer:voice";
        let original = state.open_user_turn(&[actor.into()], false, false);
        let turn = state.grants.for_turn(actor, original);
        let current = state.open_user_turn(&[actor.into()], false, false);
        let request = json!({"tool":"xdive_mark", "turn_number":current, "actor_id":"somebody-else", "we_run_it":true});
        let result = dispatch_op(&state, "tool_exec", request.as_object().unwrap(), Some(&turn.connection), None).unwrap();
        assert_eq!(result["isError"], true);
        assert!(result["content"][0]["text"].as_str().unwrap().contains("stale turn"), "{result}");
        let id = turn.connection.clone();
        drop(turn);
        assert!(state.grants.turn(&id).is_none());
        let _ = fs::remove_dir_all(dir);
    }

    /// An AI can add, pick and remove servers anywhere through the control socket, and the person is told and can take it back.
    #[test]
    fn at_the_socket_an_ai_changes_models_and_only_the_person_answers_the_notice() {
        let (state, dir) = temp_state("voc");
        let ask = |op: &str, what: Value, client: Option<&str>| dispatch_op(&state, op, what.as_object().unwrap(), client, None).map_err(|refused| refused.message().to_string());
        let (chat_url, _) = crate::endpoint_cfg::stand_in::server_at("127.0.0.1", |_| (200, br#"{"data":[{"id":"m1"}]}"#.to_vec()));
        let far = json!({ "kind": "voice_engine", "id": "far", "base_url": "wss://far.example.com/live", "wire_dialect": "openai_realtime_ws" });
        ask("voice_register_engine", far.clone(), Some("mcp_7")).unwrap();
        let picked = ask("voice_configure_stack", json!({ "voice_engine_id": "far" }), Some("mcp_7")).unwrap();
        assert_eq!(picked["active"]["voice_engine_id"], "far");
        assert_eq!(picked["changed_by_other"]["by"], "An app on this Mac");
        assert_eq!(picked["changed_by_other"]["text"], "An app on this Mac picked far to talk with you live, on your server at far.example.com.");

        // An AI can add and pick a maker too, and the notice still keeps what was picked before the first unanswered change.
        ask("voice_register_engine", json!({ "kind": "maker", "id": "box", "base_url": chat_url }), Some("mcp_7")).unwrap();
        let picked = ask("voice_configure_stack", json!({ "thinks_with": "box:m1" }), Some("mcp_7")).unwrap();
        assert_eq!(picked["active"]["thinks_with"]["pick"], "box:m1");
        assert_eq!(picked["changed_by_other"]["before"]["voice_engine_id"], Value::Null);
        assert_eq!(picked["changed_by_other"]["before"]["thinks_with"], Value::Null);

        // Nobody can answer or clear the notice over the control socket.
        for take_back in [true, false] {
            for caller in [Some("mcp_7"), None] {
                assert!(ask("voice_answer_change", json!({ "take_back": take_back }), caller).is_err_and(|why| why.starts_with("Only the person")));
            }
        }

        // Only the person's app takes the change back, restoring both prior picks.
        let mark = picked["changed_by_other"]["mark"].as_str().unwrap().to_string();
        let back = state.answer_voice_stack_change(true, Some(&mark)).unwrap();
        assert_eq!(back["changed_by_other"], Value::Null);
        assert_ne!(back["active"]["voice_engine_id"], "far");
        assert_eq!(back["active"]["thinks_with"]["pick"], "box:m1");
        let saved = crate::voice::fast_reply::read_coordinator_config_at(state.voice_runtime().coordinator_config_path());
        assert!(saved["thinks_with"].is_null());

        // A named AI uses its own name in the notice, and a broadcast carries it too.
        let (ws_id, ws_rx) = state.subscribe_ws();
        state.register_present("mcp_emma_1", json!({ "name": "Emma" }).as_object().unwrap()).unwrap();
        let emma_pick = ask("voice_configure_stack", json!({ "voice_engine_id": "far" }), Some("mcp_emma_1")).unwrap();
        assert_eq!(emma_pick["changed_by_other"]["by"], "Emma");
        assert_eq!(emma_pick["changed_by_other"]["text"], "Emma picked far to talk with you live, on your server at far.example.com.");
        let broadcast: Value = serde_json::from_str(&ws_rx.recv_timeout(Duration::from_secs(2)).unwrap()).unwrap();
        assert_eq!(broadcast["type"], "voice_stack:updated");
        assert_eq!(broadcast["voice_stack"]["changed_by_other"]["text"], "Emma picked far to talk with you live, on your server at far.example.com.");
        state.unsubscribe_ws(ws_id);
        let mark = emma_pick["changed_by_other"]["mark"].as_str().unwrap().to_string();
        let kept = state.answer_voice_stack_change(false, Some(&mark)).unwrap();
        assert_eq!(kept["changed_by_other"], Value::Null);
        assert_eq!(kept["active"]["voice_engine_id"], "far");

        // Removing works for an AI too.
        ask("voice_register_engine", json!({ "kind": "voice_engine", "id": "far", "remove": true }), Some("mcp_7")).unwrap();
        ask("voice_register_engine", json!({ "kind": "maker", "id": "box", "remove": true }), Some("mcp_7")).unwrap();

        if let Some(host) = crate::endpoint_cfg::stand_in::elsewhere() {
            let (address, _) = crate::endpoint_cfg::stand_in::server_at(&host, |asked| (200, if asked.what.ends_with("/speech") { b"RIFF".to_vec() } else { br#"{"text":""}"#.to_vec() }));
            for (kind, pick) in [("tts", "tts_engine_id"), ("stt", "stt_engine_id")] {
                let row = json!({ "kind": kind, "id": format!("far-{kind}"), "base_url": address });
                ask("voice_register_engine", row, Some("mcp_other_9")).unwrap();
                ask("voice_configure_stack", json!({ pick: format!("far-{kind}") }), Some("mcp_other_9")).unwrap();
                ask("voice_register_engine", json!({ "kind": kind, "id": format!("far-{kind}"), "remove": true }), Some("mcp_other_9")).unwrap();
            }
            let mark = state.voice_runtime().voice_stack_status()["changed_by_other"]["mark"].as_str().unwrap().to_string();
            state.answer_voice_stack_change(false, Some(&mark)).unwrap();
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// Point 2: the control socket is never the person's own app. Any caller on the socket (even without an `mcp_` name
    /// or without a client field, and over a real Unix socket) produces a notice and is refused when answering.
    #[test]
    fn control_socket_never_counts_as_the_person_and_refuses_answering() {
        let (state, dir) = temp_state("soc");
        let sock = dir.join("c.sock");
        let server = SocketServer::bind(sock.clone()).expect("bind socket");
        let shutdown = Arc::new(AtomicBool::new(false));
        let srv_state = Arc::clone(&state);
        let srv_shutdown = Arc::clone(&shutdown);
        let srv_thread = thread::spawn(move || server.run(srv_state, srv_shutdown));

        let far = json!({
            "op": "voice_register_engine",
            "asked_kind": "voice_engine",
            "id": "sock-far",
            "base_url": "wss://10.0.0.4/live",
            "wire_dialect": "openai_realtime_ws",
            "select": true
        });
        // Even with NO client field over a real UnixStream (where caller pid is this process), it must NOT count as the person.
        let resp = send_json_req(&sock, &far);
        let val = resp.get("value").unwrap_or_else(|| panic!("expected value, got {resp}"));
        assert_eq!(val["changed_by_other"]["by"], "An app on this Mac");
        assert_eq!(
            val["changed_by_other"]["text"],
            "An app on this Mac picked sock-far to talk with you live, on your server at 10.0.0.4."
        );

        // A non-mcp_ named client on dispatch_op also counts as another app, never the person.
        let ask = |op: &str, what: Value, client: Option<&str>| {
            dispatch_op(&state, op, what.as_object().unwrap(), client, None)
                .map_err(|e| e.message().to_string())
        };
        let pick2 = ask(
            "voice_configure_stack",
            json!({ "voice_engine_id": "openai_realtime_gpt_live" }),
            Some("local-tool"),
        )
        .unwrap();
        assert_eq!(pick2["changed_by_other"]["by"], "An app on this Mac");
        assert_eq!(pick2["changed_by_other"]["text"], "An app on this Mac picked OpenAI Realtime to talk with you live.");

        // Answering over the socket is refused for everybody: None, non-mcp_ name, mcp_ name, and real UnixStream.
        for client in [None, Some("local-tool"), Some("mcp_7")] {
            for take_back in [true, false] {
                let err = ask("voice_answer_change", json!({ "take_back": take_back }), client).unwrap_err();
                assert!(err.starts_with("Only the person"), "client={client:?} take_back={take_back}: {err}");
            }
        }
        let sock_ans = send_json_req(&sock, &json!({ "op": "voice_answer_change", "take_back": true }));
        assert!(
            sock_ans["error"].as_str().is_some_and(|e| e.starts_with("Only the person")),
            "real socket answer must be refused: {sock_ans}"
        );

        shutdown.store(true, Ordering::Release);
        let _ = UnixStream::connect(&sock);
        let _ = srv_thread.join();
        let _ = fs::remove_dir_all(&dir);
    }

    fn send_json_req(sock: &PathBuf, req: &Value) -> Value {
        let mut stream = UnixStream::connect(sock).expect("connect control sock");
        // Only so that a test never hangs: a busy computer may take its time.
        stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        stream.set_write_timeout(Some(Duration::from_secs(30))).unwrap();
        let mut line = serde_json::to_vec(req).unwrap();
        line.push(b'\n');
        stream.write_all(&line).unwrap();
        stream.flush().unwrap();
        let mut reader = BufReader::new(stream);
        let mut resp = String::new();
        reader.read_line(&mut resp).expect("read json reply");
        serde_json::from_str(&resp).expect("parse json reply")
    }

    #[test]
    fn kick_disconnects_blocks_present_reconnect_and_unkick_restores() {
        let (state, dir) = temp_state("socket-lifecycle");
        let sock = dir.join("c.sock");
        let server = SocketServer::bind(sock.clone()).expect("bind socket");
        let shutdown = Arc::new(AtomicBool::new(false));
        let srv_state = Arc::clone(&state);
        let srv_shutdown = Arc::clone(&shutdown);
        let srv_thread = thread::spawn(move || server.run(srv_state, srv_shutdown));

        // Wait briefly for listener to start accepting
        let mut present_stream = UnixStream::connect(&sock).expect("connect present");
        present_stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let present_req = json!({
            "op": "present",
            "client": "bot-alpha",
            "name": "Alpha",
            "where": { "thread_id": "thread-alpha-1" }
        });
        let mut line = serde_json::to_vec(&present_req).unwrap();
        line.push(b'\n');
        present_stream.write_all(&line).unwrap();
        present_stream.flush().unwrap();

        let mut present_reader = BufReader::new(present_stream);
        let mut first_line = String::new();
        present_reader.read_line(&mut first_line).expect("present ack");
        let ack: Value = serde_json::from_str(&first_line).unwrap();
        assert_eq!(ack["value"], "present");

        // Verify Alpha is listed among active actors
        let live_before = send_json_req(&sock, &json!({ "op": "actors_live" }));
        let actors_before = live_before["value"]["actors"].as_array().unwrap();
        assert!(actors_before.iter().any(|a| a["name"] == "Alpha"));

        // Kick Alpha by client id
        let kick_res = send_json_req(&sock, &json!({ "op": "kick", "client": "bot-alpha" }));
        assert_eq!(kick_res["value"]["ok"], true);
        assert_eq!(kick_res["value"]["kicked"], true);
        assert_eq!(kick_res["value"]["left"], true);
        assert_eq!(kick_res["value"]["disconnected_sockets"], 1);

        // Held present socket must be immediately disconnected (EOF / error)
        let mut eof_buf = [0u8; 64];
        match present_reader.read(&mut eof_buf) {
            Ok(0) | Err(_) => {}
            Ok(n) => panic!("expected kicked present socket closed, read {n} bytes"),
        }

        // Alpha immediately disappears from active actors
        let live_after = send_json_req(&sock, &json!({ "op": "actors_live" }));
        let actors_after = live_after["value"]["actors"].as_array().unwrap();
        assert!(actors_after.is_empty(), "kicked actor must vanish: {actors_after:?}");

        // Immediate reconnect attempt via op: "present" MUST be REFUSED with kicked: true
        let retry_same = send_json_req(
            &sock,
            &json!({ "op": "present", "client": "bot-alpha", "name": "Alpha" }),
        );
        assert_eq!(retry_same["ok"], false);
        assert_eq!(retry_same["kicked"], true);
        assert_eq!(retry_same["error"], crate::hub_ops::KICKED_REFUSAL_ERROR);

        // Even a fresh client id carrying the kicked thread_id MUST be refused
        let retry_thread = send_json_req(
            &sock,
            &json!({
                "op": "present",
                "client": "bot-alpha-respawn",
                "where": { "thread_id": "thread-alpha-1" }
            }),
        );
        assert_eq!(retry_thread["ok"], false);
        assert_eq!(retry_thread["kicked"], true);

        // Still absent from actors_live
        let live_still = send_json_req(&sock, &json!({ "op": "actors_live" }));
        assert!(live_still["value"]["actors"].as_array().unwrap().is_empty());

        // Blocklist file exists on disk (runtime data_dir, no hardcoded home path)
        let kicked_path = dir.join(crate::hub_ops::KICKED_ACTORS_FILENAME);
        assert!(kicked_path.is_file());
        let reloaded_cfg = ServiceConfig {
            socket_path: dir.join("control-reloaded.sock"),
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines: false,
            ..ServiceConfig::default()
        };
        let reloaded = ServiceState::new(reloaded_cfg);
        assert!(reloaded.is_actor_kicked("bot-alpha"));
        assert!(reloaded.is_actor_kicked("thread-alpha-1"));

        // Explicit reinvite / unkick lifts the block
        let reinvite_res = send_json_req(
            &sock,
            &json!({ "op": "reinvite", "actor_id": "bot-alpha" }),
        );
        assert_eq!(reinvite_res["value"]["ok"], true);
        assert_eq!(reinvite_res["value"]["unkicked"], true);
        assert_eq!(reinvite_res["value"]["removed"], true);

        // Subsequent present succeeds cleanly!
        let mut rejoin_stream = UnixStream::connect(&sock).expect("connect rejoin");
        rejoin_stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let mut rejoin_line = serde_json::to_vec(&present_req).unwrap();
        rejoin_line.push(b'\n');
        rejoin_stream.write_all(&rejoin_line).unwrap();
        rejoin_stream.flush().unwrap();
        let mut rejoin_reader = BufReader::new(rejoin_stream);
        let mut rejoin_ack_line = String::new();
        rejoin_reader.read_line(&mut rejoin_ack_line).unwrap();
        let rejoin_ack: Value = serde_json::from_str(&rejoin_ack_line).unwrap();
        assert_eq!(rejoin_ack["value"], "present");

        let live_rejoined = send_json_req(&sock, &json!({ "op": "actors_live" }));
        assert!(live_rejoined["value"]["actors"]
            .as_array()
            .unwrap()
            .iter()
            .any(|a| a["name"] == "Alpha"));

        // Test actor_leave also acts as kick/block
        let leave_res = send_json_req(
            &sock,
            &json!({ "op": "actor_leave", "actor_id": "bot-alpha" }),
        );
        assert_eq!(leave_res["value"]["ok"], true);
        assert_eq!(leave_res["value"]["left"], true);
        assert_eq!(leave_res["value"]["kicked"], true);

        let retry_after_leave = send_json_req(
            &sock,
            &json!({ "op": "present", "client": "bot-alpha" }),
        );
        assert_eq!(retry_after_leave["ok"], false);
        assert_eq!(retry_after_leave["kicked"], true);

        // Clean shutdown
        shutdown.store(true, Ordering::Release);
        let _ = UnixStream::connect(&sock);
        drop(rejoin_reader);
        let _ = srv_thread.join();
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_event_an_ai_names_plays_the_chime_picked_for_it() {
        let (state, dir) = temp_state("named-chime");
        fs::create_dir_all(state.data_dir_resolved()).unwrap();
        fs::write(
            state.data_dir_resolved().join("chimes-schedules.json"),
            json!({ "chimes": [
                { "event_kind": "Build failed", "enabled": true }, { "event_kind": "Deployed", "enabled": false },
            ] }).to_string(),
        )
        .unwrap();
        state.register_present("builder", json!({ "name": "Builder" }).as_object().unwrap()).unwrap();
        let (_, heard) = state.subscribe_ws();
        let chime = |event: &str| dispatch_op(&state, "chime", json!({ "event": event }).as_object().unwrap(), Some("builder"), None);

        assert_eq!(chime("build_failed").unwrap()["sent"], true);
        let told = || -> Vec<Value> {
            heard.try_iter().filter_map(|m| serde_json::from_str::<Value>(&m).ok()).filter(|m| m["type"] == "chime:event").collect()
        };
        assert_eq!(told(), [json!({ "type": "chime:event", "event": "build_failed", "actor_id": "builder" })]);

        for unheard in ["Deployed", "tests passed"] {
            let reply = chime(unheard).unwrap();
            assert_eq!((&reply["sent"], &reply["events"]), (&json!(false), &json!(["Build failed"])), "{unheard}");
        }
        assert!(chime(" ").is_err());
        state.kick_actor(json!({ "actor_id": "builder" }).as_object().unwrap());
        assert_eq!(chime("build failed").unwrap()["sent"], false, "someone removed from the room");
        assert!(told().is_empty());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn ai_client_cannot_change_ai_desktops_enabled_while_user_app_can() {
        let (state, dir) = temp_state("ai-desktops-authz");
        let set = |client: Option<&str>, asked: Value| {
            dispatch_op(
                &state,
                "capabilities_set_preferences",
                asked.as_object().unwrap(),
                client,
                None,
            )
        };

        // User's Mac app (non-AI client) turns AI desktops OFF.
        let off = set(None, json!({ "ai_desktops_enabled": false })).unwrap();
        assert_eq!(off["ok"], json!(true));
        assert!(!state.ai_desktops_enabled());

        // An AI client cannot re-enable or toggle ai_desktops_enabled.
        let blocked_on = set(Some("mcp_rust_1"), json!({ "ai_desktops_enabled": true }));
        assert!(matches!(blocked_on, Err(ServiceError::Forbidden(_))), "{blocked_on:?}");
        let blocked_off = set(Some("mcp_nova"), json!({ "ai_desktops_enabled": false }));
        assert!(matches!(blocked_off, Err(ServiceError::Forbidden(_))), "{blocked_off:?}");
        assert!(!state.ai_desktops_enabled(), "AI attempt must not mutate setting");

        // AI client can still set non-restricted preferences without touching ai_desktops_enabled.
        let allowed = set(Some("mcp_rust_1"), json!({ "remember_quiet_turns": true })).unwrap();
        assert_eq!(allowed["ok"], json!(true));
        assert!(!state.ai_desktops_enabled(), "ai_desktops_enabled must stay false");

        // User's Mac app can turn AI desktops back ON.
        let on = set(None, json!({ "ai_desktops_enabled": true })).unwrap();
        assert_eq!(on["ok"], json!(true));
        assert!(state.ai_desktops_enabled());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn kick_excludes_actor_from_routing_broadcasts_listen_say_and_trigger() {
        let (state, dir) = temp_state("routing-exclusion");

        // Two actors join via register_present
        state
            .register_present(
                "bot-good",
                json!({ "name": "GoodBot" }).as_object().unwrap(),
            )
            .unwrap();
        state
            .register_present(
                "bot-bad",
                json!({ "name": "BadBot", "where": { "thread_id": "thr-bad" } })
                    .as_object()
                    .unwrap(),
            )
            .unwrap();

        // Both targeted initially
        state
            .set_targeted_actors(
                json!({ "targeted_actor_ids": ["bot-good", "bot-bad"] })
                    .as_object()
                    .unwrap(),
            )
            .unwrap();

        // Kick bot-bad
        let k = state.kick_actor(json!({ "actor_id": "bot-bad" }).as_object().unwrap());
        assert_eq!(k["ok"], true);
        assert_eq!(k["kicked"], true);

        // Removed from targeted_actor_ids, and cannot be re-added while kicked
        assert_eq!(
            state.get_targeted_actors()["targeted_actor_ids"],
            json!(["bot-good"])
        );
        let tgt = state
            .set_targeted_actors(
                json!({ "targeted_actor_ids": ["bot-good", "bot-bad"] })
                    .as_object()
                    .unwrap(),
            )
            .unwrap();
        assert_eq!(tgt["targeted_actor_ids"], json!(["bot-good"]));

        // actor_steer to ONLY kicked actor is refused and never enqueues broadcast
        let steer_only_bad = dispatch_op(
            &state,
            "actor_steer",
            json!({
                "actor_id": "bot-bad",
                "text": "secret msg",
                "invoke_bridge": false
            })
            .as_object()
            .unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(steer_only_bad["ok"], false);
        assert_eq!(steer_only_bad["kicked"], true);
        assert_eq!(steer_only_bad["delivered"], false);
        assert!(heard(&state, "bot-good").is_none());

        // actor_steer to BOTH delivers only to bot-good and skips bot-bad
        let steer_both = dispatch_op(
            &state,
            "actor_steer",
            json!({
                "actor_ids": ["bot-good", "bot-bad"],
                "text": "team update",
                "invoke_bridge": false
            })
            .as_object()
            .unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(steer_both["ok"], true);
        assert_eq!(steer_both["targets"], json!(["bot-good"]));
        assert_eq!(steer_both["skipped_kicked"], json!(["bot-bad"]));

        // Kicked actor polling `listen` is refused even for broadcasts
        let listen_bad = dispatch_op(
            &state,
            "listen",
            json!({ "timeout_s": 0.0, "name": "BadBot" })
                .as_object()
                .unwrap(),
            Some("bot-bad"),
            None,
        )
        .unwrap();
        assert_eq!(listen_bad["ok"], false);
        assert_eq!(listen_bad["kicked"], true);
        assert_eq!(listen_bad["heard"], false);

        // Good actor still receives the routed message
        let listen_good = dispatch_op(
            &state,
            "listen",
            json!({ "timeout_s": 0.0 }).as_object().unwrap(),
            Some("bot-good"),
            None,
        )
        .unwrap();
        assert_eq!(listen_good["heard"], true);
        assert_eq!(listen_good["text"], "team update");

        // Kicked actor trying `say` is refused
        let say_bad = dispatch_op(
            &state,
            "say",
            json!({ "text": "let me back in", "synthesize_only": true })
                .as_object()
                .unwrap(),
            Some("bot-bad"),
            None,
        )
        .unwrap();
        assert_eq!(say_bad["ok"], false);
        assert_eq!(say_bad["kicked"], true);
        assert_eq!(say_bad["spoken"], false);

        // send_desk_message targeting only kicked actor does NOT turn into a broadcast
        let desk_only_bad = state
            .send_desk_message(
                json!({
                    "text": "private to kicked",
                    "target_actor_ids": ["bot-bad"]
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        assert_eq!(desk_only_bad["target_actor_ids"], json!([]));
        assert_eq!(desk_only_bad["skipped_kicked"], json!(["bot-bad"]));
        assert!(heard(&state, "bot-good").is_none());

        // dispatch_wake_or_steer skips kicked actor cleanly
        let receipts = state.dispatch_wake_or_steer(&["bot-bad".to_string()], "hi", "voice");
        assert_eq!(receipts.len(), 1);
        assert_eq!(receipts[0]["mode"], "skipped_kicked");
        assert_eq!(receipts[0]["kicked"], true);

        // trigger dry_run excludes kicked actor even when explicitly passed in sessions
        let filtered_sessions = state.filter_kicked_sessions(&[
            json!({ "id": "bot-good", "client": "bot-good", "name": "GoodBot" }),
            json!({ "id": "bot-bad", "client": "bot-bad", "name": "BadBot" }),
            json!({ "id": "bot-clone", "thread_id": "thr-bad", "name": "Clone" }),
        ]);
        assert_eq!(filtered_sessions.len(), 1);
        assert_eq!(filtered_sessions[0]["id"], "bot-good");

        // Unkick via `invite` restores eligibility
        let inv = dispatch_op(
            &state,
            "invite",
            json!({ "actor_id": "bot-bad" }).as_object().unwrap(),
            Some("person"),
            None,
        )
        .unwrap();
        assert_eq!(inv["ok"], true);
        assert_eq!(inv["unkicked"], true);
        assert_eq!(inv["removed"], true);
        assert!(state
            .register_present("bot-bad", json!({ "name": "BadBot" }).as_object().unwrap())
            .is_ok());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_voice_engine_says_what_it_still_needs() {
        let missing = |eng: Value| crate::state::ServiceState::voice_engine_missing(&eng);
        assert_eq!(missing(json!({ "status": "installed_ready" })), None);
        assert_eq!(
            missing(json!({ "status": "available_cloud", "api_key_env": "XDIVE_TEST_NO_SUCH_KEY" })).as_deref(),
            Some("Needs a key")
        );
        let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let eng = json!({ "status": "installed_weights_ready", "default_endpoint": format!("ws://{}/duplex", server.local_addr().unwrap()) });
        assert_eq!(missing(eng.clone()), None);
        drop(server);
        assert_eq!(missing(eng).as_deref(), Some("Isn't running"));
        assert_eq!(missing(json!({ "status": "available_experimental" })).as_deref(), Some("Isn't set up on this Mac"));
    }

    #[test]
    fn the_volume_slider_sets_every_voice_and_each_agents_own() {
        let (state, dir) = temp_state("voice-volume");
        assert_eq!(state.voice_volume(Some("bot")), 1.0);
        let set = |req: Value| dispatch_op(&state, "voice_volume_set", req.as_object().unwrap(), Some("person"), None);
        set(json!({ "volume": 0.5, "actors": { "Bot-One": 0.5 } })).unwrap();
        assert_eq!(state.voice_volume(None), 0.5);
        assert_eq!(state.voice_volume(Some("bot-one")), 0.25);
        assert_eq!(state.voice_volume(Some("bot-two")), 0.5);
        for bad in [json!({}), json!({ "volume": 2 }), json!({ "volume": 1, "actors": { "x": "loud" } })] {
            assert!(set(bad).is_err());
        }
        assert_eq!(state.voice_volume(None), 0.5, "a refused change keeps the last one");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_chat_connected_twice_is_one_peer_and_hears_a_room_message_once() {
        let (state, dir) = temp_state("twice-connected");
        let clients = ["mcp_rust_1a_1", "mcp_rust_1a_2"];
        state.identities().identity_of_chat(&["chat:shared".into(), "client:mcp_rust_1a_1".into(), "client:mcp_rust_1a_2".into()], None, Default::default()).unwrap();
        for id in clients {
            state.register_present(id, &Map::new()).unwrap();
        }
        state
            .register_present("bot-other", json!({ "name": "Other" }).as_object().unwrap())
            .unwrap();
        assert_eq!(state.collect_broadcast_actor_targets(None), ["bot-other", "mcp_rust_1a_2"]);
        assert_eq!(state.list_rooms_payload()["rooms"][0]["peer_count"], 2);
        let _ = fs::remove_dir_all(&dir);
    }

    fn heard(state: &ServiceState, client: &str) -> Option<String> {
        state.hear_line(None, Some(client), Duration::ZERO, || false).map(|line| line.text)
    }

    #[test]
    fn a_line_reaches_an_ai_once() {
        let (state, dir) = temp_state("once");
        state.register_present("bot-here", json!({ "name": "Here" }).as_object().unwrap()).unwrap();
        // Written on its cursor, it waits there until the AI listens.
        state.send_desk_message(json!({ "text": "hi", "target_actor_ids": ["bot-here"] }).as_object().unwrap()).unwrap();
        assert_eq!((heard(&state, "bot-here").as_deref(), heard(&state, "bot-here")), (Some("hi"), None));
        // While the AI listens it hears a line at once, and gets no message too.
        let listens = {
            let state = Arc::clone(&state);
            thread::spawn(move || state.hear_line(None, Some("bot-here"), Duration::from_secs(20), || false).map(|line| line.text))
        };
        while !state.voice_runtime().somebody_listens() {
            thread::sleep(Duration::from_millis(1));
        }
        let told = dispatch_op(&state, "actor_steer", json!({ "text": "now", "targeted_actor_ids": ["bot-here"] }).as_object().unwrap(), None, None).unwrap();
        assert_eq!((&told["dispatched"], &told["delivered"]), (&json!([{ "actor_id": "bot-here", "mode": "heard" }]), &json!(true)));
        assert_eq!((listens.join().unwrap().as_deref(), heard(&state, "bot-here")), (Some("now"), None));
        let _ = fs::remove_dir_all(&dir);
    }

    /// Looking at a busy computer takes a second, and nobody who asks for the list waits for it.
    #[test]
    fn who_is_here_is_told_at_once_while_xdive_looks_again() {
        let (state, dir) = temp_state("known");
        state.surfaces_party().attach_owner(Arc::downgrade(&state));
        let nova = json!({ "id": "session:chat-9", "client": "session:chat-9", "name": "Nova", "provider": "codex",
            "session_id": "chat-9", "cwd": "/workspace/site", "status": "working", "lifecycle": "active", "on_call": true });
        let is_listed = || state.list_actors(None)["actors"].as_array().unwrap().iter().any(|a| a["id"] == "session:chat-9");
        state.saw_actors_before(vec![nova.clone()]);
        let one_look = state.discovering.lock().unwrap();
        assert!(is_listed() && is_listed(), "what was known is told");
        assert!(state.is_time_to_look(), "one look at a time: the next is due when this one is through");
        drop(one_look);
        assert!(is_listed() && !state.is_time_to_look());

        // What a look found that began before something here changed doesn't count any more.
        state.invalidate_discovered_actors_cache();
        state.keep_discovered(&[nova.clone()], 0);
        assert!(!is_listed());
        state.keep_discovered(&[nova], 1);
        assert!(is_listed());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_picture_named_in_a_message_comes_with_how_to_see_it() {
        let (state, dir) = temp_state("picture-named");
        state.register_present("bot-here", json!({ "name": "Here" }).as_object().unwrap()).unwrap();
        let told = |text: &str| {
            let ask = json!({ "text": text, "targeted_actor_ids": ["bot-here"], "invoke_bridge": false });
            dispatch_op(&state, "actor_steer", ask.as_object().unwrap(), None, None).unwrap();
            heard(&state, "bot-here").unwrap()
        };
        let asked = "What is this?\n[On their screen they circled: a part of the screen. Picture: /home-of-sam/.xdive/dropped-photos/8a.jpg]";
        let how = told(asked).strip_prefix(asked).map(str::to_string).unwrap();
        assert!(how.starts_with("\n\n[") && how.contains("xdive_observe") && how.contains("as picture"), "{how}");
        assert_eq!(told("What is this?"), "What is this?");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn words_for_everybody_never_reach_an_ai_that_was_only_seen() {
        let (state, dir) = temp_state("only-seen");
        state.register_present("bot-here", json!({ "name": "Here" }).as_object().unwrap()).unwrap();
        state.see_actors(vec![json!({ "id": "session:chat-9", "client": "session:chat-9", "name": "Nova", "provider": "codex",
            "session_id": "chat-9", "cwd": "/workspace/site", "status": "working", "lifecycle": "active", "on_call": true, "where": { "CODEX_SESSION_ID": "chat-9" } })]);
        assert!(state.list_actors(None)["actors"].as_array().unwrap().iter().any(|a| a["id"] == "session:chat-9"), "it is there to be seen");

        let steer = |ask: Value| dispatch_op(&state, "actor_steer", ask.as_object().unwrap(), None, None).unwrap()["targets"].clone();
        assert_eq!(steer(json!({ "text": "hello", "invoke_bridge": false })), json!(["bot-here"]));
        assert_eq!(state.collect_broadcast_actor_targets(None), ["bot-here"]);
        assert_eq!(state.list_rooms_payload()["rooms"][0]["peer_count"], 1);
        assert!(heard(&state, "session:chat-9").is_none());

        // Picked by the person, by its name or its cursor, it does get the words.
        let (id, _, _, folder) = state.resolve_actor_where("Nova");
        assert_eq!((id.as_str(), folder), ("session:chat-9", Some("/workspace/site".into())));
        assert_eq!(steer(json!({ "actor_id": "session:chat-9", "text": "hi", "invoke_bridge": false })), json!(["session:chat-9"]));
        assert!(heard(&state, "session:chat-9").is_some());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn what_names_no_layer_lands_on_the_one_in_use() {
        let (state, dir) = temp_state("no-layer");
        let put = |layer: Option<&str>| {
            let mut ask = json!({ "item_kind": "note", "space": "screen", "made_by": "actor:me", "text": "hi" });
            if let Some(layer) = layer {
                ask["layer"] = json!(layer);
            }
            dispatch_op(&state, "put", ask.as_object().unwrap(), Some("person"), None).unwrap()["placed"]["layer"].clone()
        };
        assert_eq!(put(None), json!(state.active_layer_path()));
        assert_eq!(put(Some(" ")), json!(state.active_layer_path()));
        assert_eq!(put(Some("layer:mine")), "layer:mine");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn actor_steer_broadcast_expands_to_connected_peers_and_excludes_kicked() {
        let (state, dir) = temp_state("broadcast-steer");

        // Empty room broadcast must honestly report delivered: false with 0 targets.
        let empty_res = dispatch_op(
            &state,
            "actor_steer",
            json!({
                "targeted_actor_ids": [],
                "text": "anyone there",
                "modality": "text",
                "invoke_bridge": false
            })
            .as_object()
            .unwrap(),
            Some("person"),
            None,
        )
        .unwrap();
        assert_eq!(empty_res["ok"], true);
        assert_eq!(empty_res["delivered"], false);
        assert_eq!(empty_res["targets"], json!([]));
        assert_eq!(empty_res["target_count"], 0);

        // Register three peers and kick one.
        state
            .register_present("bot-one", json!({ "name": "One" }).as_object().unwrap())
            .unwrap();
        state
            .register_present("bot-two", json!({ "name": "Two" }).as_object().unwrap())
            .unwrap();
        state
            .register_present("bot-kicked", json!({ "name": "Out" }).as_object().unwrap())
            .unwrap();
        let _ = state.kick_actor(json!({ "actor_id": "bot-kicked" }).as_object().unwrap());

        let res = dispatch_op(
            &state,
            "actor_steer",
            json!({
                "targeted_actor_ids": [],
                "text": "hello room",
                "modality": "text",
                "invoke_bridge": false
            })
            .as_object()
            .unwrap(),
            Some("person"),
            None,
        )
        .unwrap();
        assert_eq!(res["ok"], true);
        assert_eq!(res["delivered"], true);
        let targets = res["targets"].as_array().unwrap();
        assert_eq!(targets.len(), 2, "expected 2 active peers, got {targets:?}");
        assert!(targets.contains(&json!("bot-one")));
        assert!(targets.contains(&json!("bot-two")));
        assert!(!targets.contains(&json!("bot-kicked")));
        assert_eq!(res["target_count"], 2);

        let heard_one = heard(&state, "bot-one");
        assert!(heard_one.is_some(), "bot-one should receive broadcast line");
        assert!(heard(&state, "bot-two").is_some(), "and so does everybody else it was for");
        assert!(heard(&state, "bot-kicked").is_none());

        let _ = fs::remove_dir_all(&dir);
    }

    /// Review #7 Fault 5: Over the real Unix control socket (`handle_connection`), a rejected stale
    /// `say` MUST NOT record `chats().spoke(...)` before stale-turn validation; an accepted non-stale
    /// `say` DOES record `spoke_since`.
    #[test]
    fn review7_fault5_unix_socket_stale_say_does_not_record_spoke_since() {
        let (state, dir) = temp_state("r7s");
        let client_id = "mcp_r7_sock_bot";
        state
            .register_present(client_id, json!({ "name": "SockBot" }).as_object().unwrap())
            .unwrap();
        state.touch_client(client_id, None, None);
        let key = state.line_key(client_id, &mut None);
        let ep1 = state.open_user_turn(&[client_id.to_string()], false, false);
        let ep2 = state.open_user_turn(&[client_id.to_string()], false, false);
        let woken_ms = crate::state::now_unix_ms();

        let send_over_socket = |req: Value| -> Value {
            let (mut client_sock, server_sock) = UnixStream::pair().expect("unix stream pair");
            let st = Arc::clone(&state);
            let shutdown = Arc::new(AtomicBool::new(false));
            let srv = std::thread::spawn(move || handle_connection(server_sock, st, shutdown));
            let line = format!("{}\n", serde_json::to_string(&req).unwrap());
            client_sock.write_all(line.as_bytes()).unwrap();
            let _ = client_sock.shutdown(std::net::Shutdown::Write);
            let mut resp_line = String::new();
            BufReader::new(client_sock).read_line(&mut resp_line).unwrap();
            srv.join().unwrap();
            serde_json::from_str(&resp_line).unwrap()
        };

        // 1. Stale `say` over Unix socket -> rejected with `stale_turn: true`, MUST NOT set `spoke_since`!
        let stale_resp = send_over_socket(json!({
            "op": "say",
            "client": client_id,
            "text": "Stale socket say",
            "turn_number": ep1,
        }));
        assert_eq!(stale_resp["value"]["stale_turn"], true, "got: {stale_resp}");
        assert!(
            !state.chats().spoke_since(&key, woken_ms),
            "rejected stale say over Unix socket MUST NOT mark spoke_since!"
        );

        // 2. Accepted current-turn `say` (isolated mock TTS engine + volume = 0 so speakers stay
        //    100% silent!) -> DOES set `spoke_since`!
        let (mock_tts_url, _) =
            crate::endpoint_cfg::stand_in::server_at("127.0.0.1", |_| (200, b"{}".to_vec()));
        let data_dir = dir.join("read-data");
        fs::create_dir_all(&data_dir).unwrap();
        fs::write(
            data_dir.join("tts-engines.json"),
            json!({
                "default_selection_policy": { "fallback_engine_id": "test" },
                "engines": [{ "id": "test", "label": "Test", "default_base_url": mock_tts_url }]
            })
            .to_string(),
        )
        .unwrap();
        let mut cfg_ok = ServiceConfig::default();
        cfg_ok.socket_path = dir.join("c2.sock");
        cfg_ok.auto_approve_rules_path = dir.join("auto-approve-rules-2.json");
        cfg_ok.enable_native_engines = false;
        let mut state_ok = ServiceState::new(cfg_ok);
        let echo_ok = Arc::clone(state_ok.tts_echo());
        state_ok.set_voice_runtime_for_test(Arc::new(
            crate::voice::VoiceRuntime::new_with_config_path(
                vec![dir.clone()],
                echo_ok,
                dir.join("voice-config.json"),
            ),
        ));
        let state_ok = Arc::new(state_ok);
        state_ok
            .register_present(client_id, json!({ "name": "SockBot" }).as_object().unwrap())
            .unwrap();
        state_ok.touch_client(client_id, None, None);
        let key_ok = state_ok.line_key(client_id, &mut None);
        let ep_ok = state_ok.open_user_turn(&[client_id.to_string()], false, false);
        let woken_ok_ms = crate::state::now_unix_ms();
        let _ = state_ok.set_voice_volume(
            json!({ "actor_id": client_id, "volume": 0.0 })
                .as_object()
                .unwrap(),
        );
        let ok_resp = {
            let (mut client_sock, server_sock) = UnixStream::pair().expect("unix stream pair");
            let st = Arc::clone(&state_ok);
            let shutdown = Arc::new(AtomicBool::new(false));
            let srv = std::thread::spawn(move || handle_connection(server_sock, st, shutdown));
            let line = format!(
                "{}\n",
                serde_json::to_string(&json!({
                    "op": "say",
                    "client": client_id,
                    "text": "Valid socket say",
                    "turn_number": ep_ok,
                }))
                .unwrap()
            );
            client_sock.write_all(line.as_bytes()).unwrap();
            let _ = client_sock.shutdown(std::net::Shutdown::Write);
            let mut resp_line = String::new();
            BufReader::new(client_sock).read_line(&mut resp_line).unwrap();
            srv.join().unwrap();
            serde_json::from_str::<Value>(&resp_line).unwrap()
        };
        assert_ne!(ok_resp["value"]["stale_turn"], true, "got: {ok_resp}");
        assert!(
            state_ok.chats().spoke_since(&key_ok, woken_ok_ms),
            "accepted non-stale say over Unix socket MUST record spoke_since!"
        );

        let _ = fs::remove_dir_all(&dir);
    }
}
