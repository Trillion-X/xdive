//! A chat may ask. Only the paired app can approve. A transport reservation or
//! speech playback says nothing about whether that app actually opened its mic.
use super::*;
use crate::voice::session_ws::DEFAULT_PEER_STREAM_KEY;
use std::sync::atomic::Ordering;

#[derive(Clone)]
pub(super) struct Request {
    pub(super) client: String,
    chat: String,
    dictate: bool,
    id: String,
    audience: Vec<String>,
    turn: u64,
    input: u64,
    until: Instant,
    generation: Option<u64>,
    status: &'static str,
}

impl Request {
    pub(super) fn waiting(&self) -> bool {
        matches!(self.status, "awaiting_approval" | "connecting") && Instant::now() < self.until
    }

    fn current(&self, state: &ServiceState) -> bool {
        self.waiting() && !state.is_mic_paused() && state.live_input_generation() == self.input
            && state.current_turn_number() == self.turn && state.is_only_connection(&self.client)
            && !state.is_actor_kicked(&self.client) && !state.chats().has_left(&self.client)
            && state.chats().key_of(&self.client).as_ref() == Some(&self.chat)
            && state.targeted_actor_ids_snapshot() == self.audience
    }
}

fn result(status: &str) -> Value {
    json!({"ok":matches!(status, "dictating" | "awaiting_approval" | "connecting" | "connected" | "idle"),
        "status":status, "connected":status == "connected"})
}

impl ComputerRpcHub {
    pub(crate) fn request_live(&self, state: &ServiceState, client: Option<&str>, action: &str) -> Value {
        let start = action.starts_with("request_");
        let dictate = action.contains("dictation");
        let Some(client) = client.filter(|id| state.is_only_connection(id)) else { return result("chat_unavailable") };
        let Some(chat) = state.chats().key_of(client) else { return result("chat_unavailable") };
        let (session, last) = {
            let g = self.lock();
            let Some(app) = g.active_session.as_ref().filter(|app| app.owner) else { return result("owner_unavailable") };
            (app.session_id.clone(), app.live_request.clone())
        };
        if state.is_mic_paused() { return result("muted"); }
        let streams = state.peer_streams().lock().unwrap_or_else(|e| e.into_inner());
        let busy = streams.values().any(|s| s.is_active_or_pending());
        let slot = streams.get(DEFAULT_PEER_STREAM_KEY).filter(|s| s.owner_session_id() == Some(&session));
        let connected = slot.and_then(|s| {
            let live = s.current_transport()?;
            (s.is_live_on() && live.is_connected()).then(|| (s.generation(), live.adapter_id().to_owned()))
        });
        drop(streams);
        if let Some(old) = last.as_ref().filter(|r| r.client == client && r.chat == chat && r.dictate == dictate) {
            if old.status == "dictating" { return result("dictating"); }
            if old.status == "ready" {
                if let Some((_, adapter)) = connected.filter(|(g, _)| Some(*g) == old.generation) {
                    let mut answer = result("connected");
                    answer["adapter"] = json!(adapter);
                    return answer;
                }
            } else if old.current(state) { return result(old.status); }
            else if !start {
                return result(match old.status { "awaiting_approval" | "connecting" => "expired", s => s });
            }
        }
        if !start { return result("idle"); }
        if busy || last.as_ref().is_some_and(|r| r.status == "dictating" || r.current(state)) { return result("busy"); }
        if state.is_turn_number_stale(state.actor_turn_number(client)) { return result("stale_turn"); }
        let Some(name) = state.chats().name_of(client) else { return result("chat_unavailable") };
        let audience = state.targeted_actor_ids_snapshot();
        if !audience.is_empty() && !(audience.len() == 1 &&
            (audience[0] == client || state.chats().key_of(&audience[0]).as_ref() == Some(&chat))) {
            return result("different_audience");
        }
        let id = format!("live-{}", NEXT_CONFIRM_SEQ.fetch_add(1, Ordering::Relaxed));
        let request = Request { dictate, client: client.to_owned(), chat, id: id.clone(), audience, turn: state.current_turn_number(),
            input: state.live_input_generation(), until: Instant::now() + Duration::from_secs(30),
            generation: None, status: "awaiting_approval" };
        if !request.current(state) { return result("chat_unavailable"); }
        let mut g = self.lock();
        let Some(app) = g.active_session.as_mut().filter(|a| a.owner && a.session_id == session) else { return result("owner_unavailable") };
        if app.live_request.as_ref().map(|r| (&r.id, r.status)) != last.as_ref().map(|r| (&r.id, r.status)) { return result("busy"); }
        let data = json!({"request_id":id,"who":name, "targeted":!request.audience.is_empty(), "dictate":dictate});
        if app.outbound_tx.send(make_rpc_envelope("live.request", Some(&session), data)).is_err() {
            return result("owner_unavailable");
        }
        app.live_request = Some(request);
        result("awaiting_approval")
    }

    // Never take a service or stream lock while holding the app's lock.
    pub(crate) fn approve_live(&self, state: &ServiceState, session: &str, id: &str, dictate: bool) -> bool {
        let request = self.lock().active_session.as_ref().filter(|a| a.owner && a.session_id == session)
            .and_then(|a| a.live_request.clone());
        let Some(r) = request.filter(|r| r.id == id && r.dictate == dictate && r.status == "awaiting_approval" && r.current(state)) else { return false };
        self.update_live(session, id, |pending| {
            if pending.status != r.status || !pending.waiting() { return false; }
            pending.status = "connecting";
            true
        })
    }

    pub(crate) fn still_connecting(&self, state: &ServiceState, session: &str, id: &str, generation: u64) -> bool {
        let request = self.lock().active_session.as_ref().filter(|a| a.owner && a.session_id == session)
            .and_then(|a| a.live_request.clone());
        request.is_some_and(|r| r.id == id && r.status == "connecting"
            && r.generation == Some(generation) && r.current(state))
    }

    fn update_live(&self, session: &str, id: &str, f: impl FnOnce(&mut Request) -> bool) -> bool {
        self.lock().active_session.as_mut().filter(|a| a.owner && a.session_id == session)
            .and_then(|a| a.live_request.as_mut()).filter(|r| r.id == id).is_some_and(f)
    }

    pub(crate) fn live_connecting(&self, session: &str, id: &str, generation: u64) {
        self.update_live(session, id, |r| { r.generation = Some(generation); true });
    }

    pub(crate) fn live_reply(&self, session: &str, id: &str, status: &str) {
        self.update_live(session, id, |r| {
            r.status = match status {
                "dictating" if r.dictate && r.status == "connecting" && r.waiting() => "dictating",
                "ready" if r.status == "connecting" && r.waiting() && r.generation.is_some() => "ready",
                "muted" => "muted",
                "declined" => "declined",
                "unavailable" => "unavailable",
                _ => "stopped",
            };
            true
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;

    #[test]
    fn only_the_paired_session_can_start_once_for_the_requesting_chat() {
        let state = ServiceState::new(ServiceConfig { enable_native_engines: false, ..Default::default() });
        let hub = state.computer_rpc();
        let client = "mcp_rust_a1_12345";
        let other = "mcp_rust_b2_12346";
        for c in [client, other] {
            state.register_present(c, json!({"kind":"codex","where":{"session_id":c}}).as_object().unwrap()).unwrap();
        }
        let ask = |c| hub.request_live(&state, Some(c), "request_live");
        let (tx, rx) = mpsc::channel();
        hub.attach_session("observer", tx.clone());
        assert_eq!(ask(client)["status"], "owner_unavailable");
        hub.attach_session_owned("app", true, tx);
        assert_eq!(ask(client)["status"], "awaiting_approval");
        let next = || loop {
            let frame: Value = serde_json::from_str(&rx.recv_timeout(Duration::from_secs(1)).unwrap()).unwrap();
            if frame["type"] == "live.request" { break frame["data"]["request_id"].as_str().unwrap().to_owned(); }
            assert_eq!(frame["type"], "computer.label.updated");
        };
        let id = next();
        assert_eq!(ask(other)["status"], "busy");
        assert_eq!(hub.request_live(&state, Some(other), "live_status")["status"], "idle");
        assert!(!hub.approve_live(&state, "observer", &id, false));
        assert!(hub.approve_live(&state, "app", &id, false));
        assert!(!hub.approve_live(&state, "app", &id, false));
        hub.live_connecting("app",&id,123);
        assert!(hub.still_connecting(&state, "app", &id, 123));
        assert!(!hub.still_connecting(&state, "app", &id, 124));
        hub.live_reply("app",&id,"ready");
        assert_eq!(hub.request_live(&state, Some(client), "live_status")["connected"], false);
        assert_eq!(ask(client)["status"], "awaiting_approval");
        let id = next();
        state.set_mic_paused(true);
        assert_eq!(ask(client)["status"], "muted");
        state.set_mic_paused(false);
        assert!(!hub.approve_live(&state,"app",&id, false));
        assert_eq!(ask(client)["status"], "awaiting_approval");
        let id = next();
        hub.op_cancel(&Map::new()).unwrap();
        assert!(!hub.approve_live(&state,"app",&id, false));
        assert_eq!(ask(client)["status"], "awaiting_approval");
        let id = next();
        hub.live_reply("app",&id,"declined");
        assert!(!hub.approve_live(&state,"app",&id, false));
        assert_eq!(hub.request_live(&state, Some(client),"live_status")["status"],"declined");
        assert_eq!(ask(client)["status"], "awaiting_approval");
        let id = next();
        assert!(!hub.approve_live(&state, "app", &id, true));
        hub.live_reply("app", &id, "declined");
        assert_eq!(hub.request_live(&state, Some(client), "request_dictation")["status"], "awaiting_approval");
        let id = next();
        assert!(!hub.approve_live(&state, "app", &id, false));
        assert!(hub.approve_live(&state, "app", &id, true));
        hub.live_reply("app", &id, "dictating");
        assert_eq!(hub.request_live(&state, Some(client), "dictation_status")["status"], "dictating");
        assert_eq!(ask(other)["status"], "busy");
        hub.live_reply("app", &id, "stopped");
        assert_eq!(ask(client)["status"], "awaiting_approval");
        let id = next();
        state.release_present(client);
        assert!(!hub.approve_live(&state,"app",&id, false));
    }
}
