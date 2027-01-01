//! Every AI's own desktop. The app says which desktops there are and whose. An AI that has one looks at it and works on it, and
//! never on the person's screen: there is no way back to that when something is wrong with the desktop, only a refusal that
//! says why. Each desktop has a hub of its own, so what one AI sees, is numbered and does never mixes with another's.
//!
//! The app looks at a desktop only once its AI asks, and stops a while after it last asked. One nobody uses costs nothing.

use super::{caller_is_gone, client, text, who, ComputerRpcHub, NEXT_CONFIRM_SEQ};
use crate::hub_ops::normalize_kick_key;
use crate::state::{ServiceError, ServiceState};
use serde_json::{json, Map, Value};
use std::sync::atomic::Ordering;
use std::sync::{mpsc, Arc, MutexGuard};
use std::time::{Duration, Instant};

/// How long the app has to open a desktop, and how long it keeps looking after its AI last asked.
const MS_TO_OPEN: u64 = 6_000;
const REST_AFTER: Duration = Duration::from_secs(90);
/// How long a question stands at most: some AI programs give up on a tool after 60 seconds.
pub(super) const LONGEST_QUESTION: Duration = Duration::from_secs(45);
const DID_NOT_OPEN: &str = "Your own desktop didn't answer. Try again in a moment. Nothing was done, and nothing reached the person's screen.";

/// Per-user setting key in `~/.xdive/capabilities-settings.json`. Absent or omitted defaults to `true` (ON).
pub const AI_DESKTOPS_SETTING_KEY: &str = "ai_desktops_enabled";

/// Default user data directory (`$XDIVE_DATA_DIR`, else `$HOME/.xdive`).
pub fn default_data_dir() -> std::path::PathBuf {
    if let Some(dir) = std::env::var_os("XDIVE_DATA_DIR").filter(|v| !v.is_empty()) {
        return std::path::PathBuf::from(dir);
    }
    std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::path::PathBuf::from("/tmp"))
        .join(".xdive")
}

/// A missing file or omitted key is a fresh preference. A read or parse failure cannot re-enable desktops.
pub fn are_on_in(data_dir: &std::path::Path) -> bool {
    use std::io::ErrorKind;

    let path = data_dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
    let bytes = match std::fs::read(&path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == ErrorKind::NotFound => {
            return std::fs::symlink_metadata(&path)
                .is_err_and(|error| error.kind() == ErrorKind::NotFound);
        }
        Err(_) => return false,
    };

    let Ok(Value::Object(preferences)) = serde_json::from_slice(&bytes) else { return false };
    preferences.get(AI_DESKTOPS_SETTING_KEY).map_or(true, |value| value.as_bool() == Some(true))
}

/// Whether AIs may use their own desktops for the current user.
pub fn are_on() -> bool {
    are_on_in(&default_data_dir())
}

pub(crate) const DISABLED_BY_USER: &str = "AI desktops are off. Check the desktop preference in xDive Settings.";

pub(super) struct Desk {
    id: String,
    name: Option<String>,
    display_uuid: Option<String>,
    /// The connection of its AI and the chat that is, in every spelling. Never its name: two chats can have the same one.
    of: Vec<String>,
    /// The person made it, or gave it a window with their own hand.
    is_theirs: bool,
    /// There while the app looks at it.
    hub: Option<Arc<ComputerRpcHub>>,
    asked_at: Instant,
}

#[derive(Debug, Clone)]
pub struct DeskSnapshot {
    pub id: String,
    pub name: Option<String>,
    pub owner: Option<String>,
    pub is_theirs: bool,
    pub display_uuid: Option<String>,
    pub has_hub: bool,
    pub frame_size: Option<(u32, u32)>,
}

/// Every spelling of what somebody goes by.
fn spellings<'a>(names: impl Iterator<Item = &'a str>) -> Vec<String> {
    names.flat_map(normalize_kick_key).collect()
}

impl ComputerRpcHub {
    fn desks(&self) -> MutexGuard<'_, Vec<Desk>> {
        self.desks.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// `desktops`: what the app has open now, `[{id, of: [who], theirs}]`.
    pub fn know_desks(&self, data: &Value) {
        let mut desks = self.desks();
        let mut before = std::mem::take(&mut *desks);
        for row in data["desktops"].as_array().into_iter().flatten() {
            let Some(id) = row["id"].as_str() else { continue };
            let of = spellings(row["of"].as_array().into_iter().flatten().filter_map(Value::as_str));
            let name = row["name"].as_str().filter(|s| !s.trim().is_empty()).map(|s| s.trim().to_string());
            let display_uuid = row["display_uuid"].as_str().filter(|s| !s.trim().is_empty()).map(|s| s.trim().to_string());
            let known = before.iter().position(|desk| desk.id == id).map(|at| before.swap_remove(at));
            let (hub, asked_at) = known.map_or((None, Instant::now()), |desk| (desk.hub, desk.asked_at));
            desks.push(Desk { id: id.to_string(), name, display_uuid, of, is_theirs: row["theirs"] == true, hub, asked_at });
        }
        drop(desks);
        self.desk_cv.notify_all();
    }

    pub fn list_desks_snapshot(&self) -> Vec<DeskSnapshot> {
        let desks = self.desks();
        desks
            .iter()
            .map(|d| {
                let frame_size = d.hub.as_ref().and_then(|h| {
                    h.inner.lock().ok().and_then(|g| g.latest_frame.as_ref().map(|f| (f.width, f.height)))
                });
                DeskSnapshot {
                    id: d.id.clone(),
                    name: d.name.clone(),
                    owner: d.of.first().cloned(),
                    is_theirs: d.is_theirs,
                    display_uuid: d.display_uuid.clone(),
                    has_hub: d.hub.is_some(),
                    frame_size,
                }
            })
            .collect()
    }

    pub fn desk_latest_jpeg(&self, id: &str) -> Option<(u32, Arc<[u8]>)> {
        let hub = {
            let desks = self.desks();
            desks.iter().find(|d| d.id == id).and_then(|d| d.hub.clone())
        }?;
        let g = hub.inner.lock().ok()?;
        let f = g.latest_frame.as_ref()?;
        Some((f.seq, Arc::clone(&f.jpeg_bytes)))
    }

    /// Wakes an AI desktop if sleeping and refreshes its activity timestamp so `rest_desks()`
    /// does not rest it while an authorized visual source stream is actively reading frames.
    pub fn keep_desk_awake(&self, id: &str) -> bool {
        let needs_look = {
            let mut desks = self.desks();
            let Some(desk) = desks.iter_mut().find(|d| d.id == id) else {
                return false;
            };
            desk.asked_at = Instant::now();
            desk.hub.as_ref().is_none_or(|h| !h.has_active_session())
        };
        if needs_look && self.has_active_session() {
            self.tell_app("desktop.look", json!({ "id": id }));
        }
        true
    }

    /// The app looks at this desktop now, over a connection of its own.
    pub fn attach_desk(self: &Arc<Self>, id: &str, session_id: &str, tell: mpsc::Sender<String>) -> Option<Arc<ComputerRpcHub>> {
        let hub = Arc::new(ComputerRpcHub { person: Arc::downgrade(self), ..ComputerRpcHub::new() });
        hub.attach_session_owned(session_id, true, tell);
        let mut desks = self.desks();
        desks.iter_mut().find(|desk| desk.id == id)?.hub = Some(Arc::clone(&hub));
        drop(desks);
        self.desk_cv.notify_all();
        Some(hub)
    }

    /// The hub of this desktop is gone, unless a newer one took its place.
    pub fn leave_desk(&self, hub: &Arc<ComputerRpcHub>) {
        for desk in self.desks().iter_mut().filter(|desk| desk.hub.as_ref().is_some_and(|there| Arc::ptr_eq(there, hub))) {
            desk.hub = None;
        }
    }

    /// The desktop of whoever asks, when they have one.
    pub(super) fn desk_of(&self, state: &ServiceState, req: &Map<String, Value>) -> Option<String> {
        if !are_on_in(&state.data_dir_resolved()) {
            return None;
        }
        // Who really calls comes first: nobody gets another AI's desktop by naming it.
        let names = match text(req, "client") {
            Some(client) => {
                let (me, chat) = (state.whoami(client), state.session_of(client));
                spellings([Some(client), me["id"].as_str(), chat.as_deref()].into_iter().flatten())
            }
            None => spellings([who(req).as_str()].into_iter()),
        };
        self.desks().iter().find(|desk| desk.of.iter().any(|of| names.contains(of))).map(|desk| desk.id.clone())
    }

    /// The screen of whoever asks: their own desktop when they have one, else the one everybody shares.
    pub fn screen_of(self: &Arc<Self>, state: &ServiceState, req: &Map<String, Value>) -> Result<Arc<ComputerRpcHub>, ServiceError> {
        if !are_on_in(&state.data_dir_resolved()) {
            return Ok(Arc::clone(self));
        }
        let Some(id) = self.desk_of(state, req) else { return Ok(Arc::clone(self)) };
        // "One app" is the person's word that AIs see nothing else. Only a desktop they gave themselves stays open then.
        if !self.desks().iter().any(|desk| desk.id == id && desk.is_theirs) {
            self.lock().may_look_at(None)?;
        }
        let mut desks = self.desks();
        let deadline = Instant::now() + Duration::from_millis(MS_TO_OPEN);
        let mut has_asked = false;
        loop {
            let Some(desk) = desks.iter_mut().find(|desk| desk.id == id) else {
                return Err(ServiceError::BadRequest("Your own desktop was closed. Ask for a new one with xdive_virtual_display, or go on without.".to_string()));
            };
            desk.asked_at = Instant::now();
            if let Some(hub) = desk.hub.clone().filter(|hub| hub.has_active_session()) {
                drop(desks);
                // The person's answer to "ask first?" holds everywhere, and so do Preview and Guide.
                let (asks, picked) = { let g = self.lock(); (g.confirmations, g.picked_mode.clone()) };
                hub.sync_confirmations(asks);
                hub.sync_session_config(Some(super::held_by_the_person(&picked).map_or("background", |_| &picked)), None, None);
                return Ok(hub);
            }
            if !has_asked {
                has_asked = true;
                self.is_open()?;
                self.tell_app("desktop.look", json!({ "id": id }));
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(ServiceError::BadRequest(DID_NOT_OPEN.to_string()));
            }
            desks = self.desk_cv.wait_timeout(desks, left).unwrap_or_else(|e| e.into_inner()).0;
        }
    }

    /// Tells the app to stop looking at desktops whose AI has not asked for a while.
    pub fn rest_desks(&self) {
        let rests: Vec<String> = self.desks().iter().filter(|desk| desk.hub.is_some() && desk.asked_at.elapsed() >= REST_AFTER).map(|desk| desk.id.clone()).collect();
        for id in rests {
            self.tell_app("desktop.rest", json!({ "id": id }));
        }
    }

    /// While "One app" is on, an AI asks before it opens another app on its desktop. Then this is that one app, empty while they
    /// have not chosen it yet.
    pub(super) fn one_app_beside(&self, app: &str) -> Option<String> {
        let only = self.person.upgrade()?.lock().only_app.clone()?;
        (!only.eq_ignore_ascii_case(app.trim())).then_some(only)
    }

    /// The hubs of the desktops the app looks at now.
    pub(super) fn desk_hubs(&self) -> Vec<Arc<ComputerRpcHub>> {
        self.desks().iter().filter_map(|desk| desk.hub.clone()).collect()
    }

    /// The screen one session of the app shows: the person's, or an AI's own desktop.
    pub(crate) fn shown_by(self: &Arc<Self>, session: &str) -> Option<Arc<ComputerRpcHub>> {
        let shows = |hub: &Arc<ComputerRpcHub>| hub.lock().active_session.as_ref().is_some_and(|its| its.session_id == session);
        std::iter::once(Arc::clone(self)).chain(self.desk_hubs()).find(shows)
    }

    /// Asks the person and waits for the answer. `None`: nobody answered, or the AI is gone. `who`: the AI that asks, and its name. A desktop has nobody in front of it: its questions
    /// are asked on the person's screen.
    /// `early`: it's about nothing on their screen. So it can be asked before they have agreed to what is sent, when the app has no session yet, and it stands as long as the AI waits.
    /// It tells the app that way, and whether anybody heard.
    pub(super) fn ask_the_person(&self, who: (&str, Option<&str>), id: &str, question: &str, tier: &str, may_take: Duration, early: Option<&dyn Fn(Value) -> bool>) -> Option<bool> {
        if let Some(person) = self.person.upgrade() {
            return person.ask_the_person(who, id, question, tier, may_take, early);
        }
        let (whose, name) = who;
        let asked = format!("cfm_{:012}", NEXT_CONFIRM_SEQ.fetch_add(1, Ordering::Relaxed));
        let (tell, told) = mpsc::channel();
        {
            let mut screen = self.lock();
            if screen.active_session.is_none() && early.is_none() {
                return None;
            }
            screen.pending_confirm_waiters.insert(asked.clone(), (whose.to_string(), tell));
        }
        let say = |kind: &str, data: Value| match early {
            Some(tell) if !self.has_active_session() => tell(json!({ "type": kind, "data": data })),
            _ => { self.tell_app(kind, data); true }
        };
        // A stop or a closed session takes back even the questions waiting their turn.
        let _turn = self.asking.lock().unwrap_or_else(|e| e.into_inner());
        if caller_is_gone() || !self.lock().pending_confirm_waiters.contains_key(&asked) {
            self.lock().pending_confirm_waiters.remove(&asked);
            return None;
        }
        self.tell_app("computer.label.updated", json!({ "label": "Waiting for you" }));
        let mut request = json!({ "confirm_id": asked, "cmd_id": id, "summary": question, "who": name, "countdown_s": may_take.as_secs_f64(), "confirmation_tier": tier });
        if early.is_some() {
            request["stays"] = json!(true);
        }
        if !say("confirm.request", request) {
            self.lock().pending_confirm_waiters.remove(&asked);
            return None;
        }
        let until = Instant::now() + may_take;
        let answer = loop {
            let left = until.saturating_duration_since(Instant::now());
            match told.recv_timeout(left.min(Duration::from_millis(250))) {
                Err(mpsc::RecvTimeoutError::Timeout) if !left.is_zero() && !caller_is_gone() => {}
                answer => break answer.unwrap_or(None).filter(|_| !caller_is_gone()),
            }
        };
        self.lock().pending_confirm_waiters.remove(&asked);
        if answer != Some(true) {
            say("confirm.withdrawn", json!({ "confirm_id": asked }));
        }
        self.tell_app("computer.label.updated", json!({ "label": "Working", "by": whose }));
        answer
    }

    /// Whether an AI may have a window of the person's on its own desktop. The person says so, unless a rule of theirs already does.
    pub(super) fn may_take_window(&self, state: &ServiceState, req: &Map<String, Value>, app: &str) -> Result<(), ServiceError> {
        let rule = crate::owner_rules::check(state, &super::signs(state, req), &[app.to_string()], "open", "");
        match rule.as_ref().map(|(decision, rule)| (decision.as_str(), rule)) {
            Some(("auto", _)) => return Ok(()),
            Some(("off", rule)) => return Err(ServiceError::Forbidden(format!("The person's rule doesn't allow that: {rule}"))),
            _ => {}
        }
        let me = text(req, "client").map(|client| state.whoami(client)).unwrap_or_default();
        let name = me["name"].as_str().map_or_else(|| "An AI".to_string(), String::from);
        if self.ask_the_person((client(req), None), "", &format!("{name} wants to move your {app} window to its own desktop"), "standard", LONGEST_QUESTION, None) == Some(true) {
            return Ok(());
        }
        Err(ServiceError::Forbidden(format!("The person didn't allow moving their {app} window. Work without it, or ask for a new window with create_new_window.")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::thread;

    /// An app with desktops for Nova and Kai. It opens one when it is told to, unless it is `broken`.
    fn app(broken: bool) -> (Arc<ServiceState>, mpsc::Receiver<String>) {
        let folder = std::env::temp_dir().join(format!("xdive-desks-{}-{}", std::process::id(), NEXT_CONFIRM_SEQ.fetch_add(1, Ordering::Relaxed)));
        std::fs::create_dir_all(&folder).unwrap();
        std::env::set_var("XDIVE_LITERT_DISABLE", "1"); // no model on this computer in tests
        let config = ServiceConfig {
            auto_approve_rules_path: folder.join("rules.json"),
            enable_native_engines: true,
            ..ServiceConfig::default()
        };
        let state = Arc::new(ServiceState::new(config));
        let (tell, told) = mpsc::channel::<String>();
        let (heard, seen) = mpsc::channel::<String>();
        let all = state.computer_rpc();
        all.attach_session_owned("person", true, tell);
        all.record_jpeg_frame(1, vec![1]);
        all.know_desks(&json!({ "desktops": [{ "id": "d1", "of": ["present:mcp_nova"] }, { "id": "d2", "of": ["present:mcp_kai"] }] }));
        let service = Arc::downgrade(&state);
        thread::spawn(move || {
            for raw in told {
                let Some(state) = service.upgrade() else { return };
                let said: Value = serde_json::from_str(&raw).unwrap();
                let _ = heard.send(format!("{} {}", said["type"].as_str().unwrap(), said["data"]["id"].as_str().or(said["data"]["summary"].as_str()).unwrap_or("")));
                match said["type"].as_str().unwrap() {
                    "desktop.look" if !broken => {
                        let id = said["data"]["id"].as_str().unwrap();
                        let (tell, desk_told) = mpsc::channel::<String>();
                        let hub = state.computer_rpc().attach_desk(id, &format!("look-{id}"), tell).unwrap();
                        hub.record_jpeg_frame(if id == "d1" { 11 } else { 22 }, vec![2]);
                        // The desktop's own hands: every step works.
                        thread::spawn(move || {
                            for raw in desk_told {
                                let said: Value = serde_json::from_str(&raw).unwrap();
                                if said["type"] == "computer.commands" {
                                    hub.resolve_command_results(&json!({ "results": [{ "cmd_id": said["data"]["cmds"][0]["cmd_id"], "ok": true }] }));
                                } else if said["type"] == "ax.query" {
                                    hub.resolve_ax_result(&json!({ "query_id": said["data"]["query_id"], "table": "e1", "app": "Mail", "frame": [1000, 800], "elements": [] }));
                                }
                            }
                        });
                    }
                    "confirm.request" => {
                        state.computer_rpc().resolve_confirm_reply(said["data"]["confirm_id"].as_str().unwrap(), true);
                    }
                    _ => {}
                }
            }
        });
        (state, seen)
    }

    fn sees(state: &Arc<ServiceState>, client: &str) -> Result<u64, String> {
        let ask = json!({ "client": client });
        let ask = ask.as_object().unwrap();
        let screen = state.computer_rpc().screen_of(state, ask).map_err(|e| e.message().to_string())?;
        screen.op_observe(state, ask).map(|seen| seen["seq"].as_u64().unwrap()).map_err(|e| e.message().to_string())
    }

    #[test]
    fn each_ai_sees_its_own_desktop_and_one_without_sees_the_shared_screen() {
        let (state, seen) = app(false);
        let all: Vec<_> = ["mcp_nova", "mcp_kai", "mcp_ada"].into_iter().map(|client| {
            let state = Arc::clone(&state);
            thread::spawn(move || (0..20).map(|_| sees(&state, client).unwrap()).collect::<Vec<_>>())
        }).collect();
        let all: Vec<Vec<u64>> = all.into_iter().map(|one| one.join().unwrap()).collect();
        assert_eq!(all, [vec![11; 20], vec![22; 20], vec![1; 20]]);
        assert_eq!(seen.try_iter().filter(|said| said.starts_with("desktop.look")).count(), 2, "opened once each, only when asked");
    }

    #[test]
    fn a_desktop_that_does_not_answer_is_a_refusal_and_never_the_persons_screen() {
        let (state, _seen) = app(true);
        assert_eq!(sees(&state, "mcp_nova").unwrap_err(), DID_NOT_OPEN);
        assert_eq!(sees(&state, "mcp_ada"), Ok(1));
    }

    #[test]
    fn naming_another_ai_does_not_open_its_desktop() {
        let (state, _seen) = app(false);
        let ask = json!({ "client": "mcp_ada", "actor_id": "present:mcp_nova" });
        let screen = state.computer_rpc().screen_of(&state, ask.as_object().unwrap()).unwrap();
        assert!(Arc::ptr_eq(&screen, state.computer_rpc()));
    }

    #[test]
    fn a_chat_has_its_desktop_over_every_connection_and_another_chat_does_not() {
        let (state, _seen) = app(false);
        for (client, chat) in [("mcp_first", "chat-1"), ("mcp_second", "chat-1"), ("mcp_other", "chat-2")] {
            state.identities().identity_of_chat(&[chat.into(), format!("client:{client}")], None, Default::default()).unwrap();
            state.register_present(client, json!({ "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": "same-label" } }).as_object().unwrap()).unwrap();
            assert_eq!(state.session_of(client).as_deref(), Some(chat));
        }
        state.computer_rpc().know_desks(&json!({ "desktops": [{ "id": "d1", "of": ["present:mcp_first", "chat-1"] }] }));
        assert_eq!([sees(&state, "mcp_first"), sees(&state, "mcp_second"), sees(&state, "mcp_other")], [Ok(11), Ok(11), Ok(1)]);
    }

    #[test]
    fn fresh_user_has_ai_desktops_on_by_default_and_can_toggle_live_in_data() {
        let (state, _seen) = app(false);
        let data_dir = state.data_dir_resolved();

        // (a) Default for a fresh user (no capabilities-settings.json yet) is ON (true).
        assert!(!data_dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME).exists());
        assert!(are_on_in(&data_dir));
        assert!(state.ai_desktops_enabled());
        let status_on = crate::socket::dispatch_op(&state, "virtual_display", json!({ "action": "status" }).as_object().unwrap(), Some("mcp_nova"), None);
        assert!(status_on.is_ok(), "fresh user should allow virtual_display by default: {status_on:?}");

        // (b) User explicitly toggles AI desktops OFF in per-user data without recompiling.
        let saved_off = crate::socket::dispatch_op(&state, "capabilities_set_preferences", json!({ "ai_desktops_enabled": false }).as_object().unwrap(), None, None).unwrap();
        assert_eq!(saved_off["preferences"]["ai_desktops_enabled"], json!(false));
        assert!(!are_on_in(&data_dir));
        assert!(!state.ai_desktops_enabled());
        let blocked = crate::socket::dispatch_op(&state, "virtual_display", json!({ "action": "attach" }).as_object().unwrap(), Some("mcp_nova"), None);
        assert_eq!(blocked.unwrap_err().message(), DISABLED_BY_USER);

        // (c) User toggles AI desktops back ON in per-user data; takes effect immediately.
        let saved_on = crate::socket::dispatch_op(&state, "capabilities_set_preferences", json!({ "ai_desktops_enabled": true }).as_object().unwrap(), None, None).unwrap();
        assert_eq!(saved_on["preferences"]["ai_desktops_enabled"], json!(true));
        assert!(are_on_in(&data_dir));
        assert!(state.ai_desktops_enabled());
        let re_enabled = crate::socket::dispatch_op(&state, "virtual_display", json!({ "action": "status" }).as_object().unwrap(), Some("mcp_nova"), None);
        assert!(re_enabled.is_ok(), "re-enabling ai_desktops_enabled must work immediately: {re_enabled:?}");
    }

    #[test]
    fn a_desktop_asks_on_the_persons_screen_and_works_on_its_own() {
        let (state, seen) = app(false);
        let ask = json!({ "client": "mcp_nova", "lines": ["press cmd+q"], "confirm_timeout_ms": 2000 });
        let ask = ask.as_object().unwrap();
        let answer = state.computer_rpc().screen_of(&state, ask).unwrap().op_act(&state, ask).unwrap();
        assert!(answer[0].as_str().unwrap().starts_with("press cmd+q (ok"), "{answer}");
        let seen: Vec<String> = seen.try_iter().collect();
        assert!(seen.iter().any(|said| said.starts_with("confirm.request")), "{seen:?}");
        assert!(!seen.iter().any(|said| said.starts_with("computer.commands")), "nothing is done on the person's screen: {seen:?}");
    }

    #[test]
    fn with_one_app_a_desktop_stays_and_another_app_on_it_is_asked_about() {
        let (state, seen) = app(false);
        let all = state.computer_rpc();
        all.sync_confirmations(false); // "Ask before risky actions" is off, and it is asked all the same
        let opens = |app: &str| {
            let ask = json!({ "client": "mcp_nova", "lines": [format!("open \"{app}\"")], "confirm_timeout_ms": 2000 });
            let ask = ask.as_object().unwrap();
            let answer = all.screen_of(&state, ask).unwrap().op_act(&state, ask).unwrap();
            assert!(answer[0].as_str().unwrap().contains("(ok"), "{answer}");
            seen.try_iter().filter(|said| said.starts_with("confirm.request")).collect::<Vec<_>>()
        };
        all.sync_share(Some("app"), Some("Mail"));
        assert!(sees(&state, "mcp_nova").unwrap_err().contains("only Mail"), "one it got by itself is closed");
        all.know_desks(&json!({ "desktops": [{ "id": "d1", "of": ["present:mcp_nova"], "theirs": true }] }));
        assert_eq!(sees(&state, "mcp_nova"), Ok(11), "the desktop they gave it stays");
        assert_eq!(opens("Notes"), ["confirm.request Open \"Notes\" on its own desktop (you show AIs only Mail)"]);
        assert!(opens("mail").is_empty(), "the app they picked");
        all.sync_share(Some("app"), None);
        assert_eq!(opens("Notes"), ["confirm.request Open \"Notes\" on its own desktop (you show AIs only one app)"]);
        all.sync_share(Some("screen"), None);
        assert!(opens("Notes").is_empty(), "with the whole screen shown it need not ask");
    }

    #[test]
    fn the_persons_window_is_taken_only_after_they_say_yes() {
        let (state, seen) = app(false);
        let ask = |more: Value| {
            let mut ask = json!({ "client": "mcp_ada", "action": "place_window", "app": "Mail" }).as_object().unwrap().clone();
            ask.extend(more.as_object().unwrap().clone());
            ask
        };
        state.computer_rpc().may_take_window(&state, &ask(json!({})), "Mail").unwrap();
        let said: Vec<String> = seen.try_iter().collect();
        assert!(said.iter().any(|said| said.starts_with("confirm.request") && said.contains("your Mail window")), "{said:?}");
    }

    #[test]
    fn a_closed_desktop_leaves_the_list_and_a_newer_look_is_not_taken_away() {
        let (state, _seen) = app(false);
        let all = state.computer_rpc();
        assert_eq!(sees(&state, "mcp_nova"), Ok(11));
        let old = all.desks()[0].hub.clone().unwrap();
        let (tell, _told) = mpsc::channel();
        let new = all.attach_desk("d1", "again", tell).unwrap();
        all.leave_desk(&old);
        assert!(Arc::ptr_eq(all.desks()[0].hub.as_ref().unwrap(), &new));
        all.know_desks(&json!({ "desktops": [{ "id": "d2", "of": ["present:mcp_kai"] }] }));
        assert_eq!(sees(&state, "mcp_nova"), Ok(1), "without a desktop it sees what everybody sees");
        assert_eq!(sees(&state, "mcp_kai"), Ok(22));
        // Whoever made it, the AI is told the same.
        let told = |client: &str| all.op_virtual_display(&state, json!({ "client": client, "action": "status" }).as_object().unwrap()).unwrap().to_string();
        assert!(told("mcp_kai").contains("a desktop of your own.") && told("mcp_nova").contains("no desktop"));
    }

    #[test]
    fn toggling_ai_desktops_off_stops_routing_observe_and_act_to_stale_desktops() {
        let (state, _seen) = app(false);
        let all = state.computer_rpc();
        // While ON, Nova sees her desktop (frame seq 11).
        assert_eq!(sees(&state, "mcp_nova"), Ok(11));

        // User turns AI desktops OFF while stale desktop entries remain in memory.
        let saved_off = crate::socket::dispatch_op(
            &state,
            "capabilities_set_preferences",
            json!({ "ai_desktops_enabled": false }).as_object().unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(saved_off["ok"], json!(true));
        let ask = json!({ "client": "mcp_nova" });
        let ask_obj = ask.as_object().unwrap();
        assert!(all.desk_of(&state, ask_obj).is_none(), "desk_of must return None when disabled");
        let screen = all.screen_of(&state, ask_obj).unwrap();
        assert!(Arc::ptr_eq(&screen, all), "screen_of must not route to stale AI desktop when disabled");
        assert_eq!(sees(&state, "mcp_nova"), Ok(1), "observe falls back to shared screen, never stale AI desktop");

        // User turns AI desktops back ON -> routes to desktop again.
        let saved_on = crate::socket::dispatch_op(
            &state,
            "capabilities_set_preferences",
            json!({ "ai_desktops_enabled": true }).as_object().unwrap(),
            None,
            None,
        )
        .unwrap();
        assert_eq!(saved_on["ok"], json!(true));
        assert_eq!(sees(&state, "mcp_nova"), Ok(11));
    }

    #[test]
    fn invalid_desktop_preferences_stay_off_until_the_profile_recovers() {
        let dir = std::env::temp_dir().join(format!("xdive-desks-fallback-{}-{}", std::process::id(), NEXT_CONFIRM_SEQ.fetch_add(1, Ordering::Relaxed)));
        std::fs::create_dir_all(&dir).unwrap();
        let settings = dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME);

        for raw in [
            "",
            "{",
            r#"{"ai_desktops_enabled": fals"#,
            "not json at all",
            "[]",
            "false",
            r#"{"ai_desktops_enabled": "false"}"#,
            r#"{"ai_desktops_enabled": 0}"#,
            r#"{"ai_desktops_enabled": null}"#,
            r#"{"ai_desktops_enabled": []}"#,
            r#"{"ai_desktops_enabled": {}}"#,
        ] {
            std::fs::write(&settings, raw).unwrap();
            assert!(!are_on_in(&dir), "invalid payload `{raw}` must stay off");
        }
        std::fs::remove_file(&settings).unwrap();
        std::os::unix::fs::symlink(dir.join("missing.json"), &settings).unwrap();
        assert!(!are_on_in(&dir), "an unreadable settings link must stay off");
        std::fs::remove_file(&settings).unwrap();
        std::fs::write(&settings, r#"{"ai_desktops_enabled": false}"#).unwrap();
        assert!(!are_on_in(&dir));
        std::fs::write(&settings, r#"{"other_key": false}"#).unwrap();
        assert!(are_on_in(&dir), "an omitted key in a valid profile defaults to on");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn save_capabilities_preferences_is_atomic_preserves_siblings_and_propagates_write_errors() {
        let (state, _seen) = app(false);
        let data_dir = state.data_dir_resolved();

        // Concurrent writers updating distinct keys must not clobber each other.
        let s1 = Arc::clone(&state);
        let s2 = Arc::clone(&state);
        let t1 = thread::spawn(move || {
            for i in 0..20 {
                let res = s1.save_capabilities_preferences(
                    json!({ "ai_desktops_enabled": i % 2 == 0 }).as_object().unwrap(),
                );
                assert_eq!(res["ok"], json!(true), "{res}");
            }
        });
        let t2 = thread::spawn(move || {
            for i in 0..20 {
                let res = s2.save_capabilities_preferences(
                    json!({ "livestream_camera_quiet_mode": i % 2 == 1 }).as_object().unwrap(),
                );
                assert_eq!(res["ok"], json!(true), "{res}");
            }
        });
        t1.join().unwrap();
        t2.join().unwrap();

        let raw = std::fs::read_to_string(data_dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME)).unwrap();
        let doc: Value = serde_json::from_str(&raw).unwrap();
        assert!(doc["ai_desktops_enabled"].is_boolean(), "ai_desktops_enabled preserved: {doc}");
        assert!(doc["livestream_camera_quiet_mode"].is_boolean(), "livestream_camera_quiet_mode preserved: {doc}");

        // Write failure must return ok: false with an error message (never silently swallowed).
        let bad_dir = std::env::temp_dir().join(format!("xdive-desks-bad-{}-{}", std::process::id(), NEXT_CONFIRM_SEQ.fetch_add(1, Ordering::Relaxed)));
        std::fs::create_dir_all(bad_dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME)).unwrap();
        let bad_state = ServiceState::new(ServiceConfig {
            auto_approve_rules_path: bad_dir.join("rules.json"),
            enable_native_engines: false,
            ..ServiceConfig::default()
        });
        let failed = bad_state.save_capabilities_preferences(json!({ "ai_desktops_enabled": false }).as_object().unwrap());
        assert_eq!(failed["ok"], json!(false), "write over a directory must report ok:false: {failed}");
        assert!(failed["error"].as_str().is_some_and(|e| !e.is_empty()), "must include error message: {failed}");
        let _ = std::fs::remove_dir_all(&bad_dir);
    }
}
