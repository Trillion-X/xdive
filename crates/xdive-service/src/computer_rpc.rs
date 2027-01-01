//! The screen, for whoever helps on this computer. An AI asks the service, and the service asks the app that shows the screen,
//! over the connection the app keeps open (`/v1/session`): what is there (`things`), to do something (`act`), to show the
//! person something (`marks`), how it looks (`looks`). Here are the connection itself and the mode.

mod act;
mod cursors;
pub(crate) mod desks;
mod line;
mod native;
mod locked;
mod looks;
mod marks;
mod may_i;
mod live_request;
mod strikes;
mod things;
mod wants;

use crate::action_ladder::{load_ladder_config, resolve_ladder, LadderResolution};
use crate::check_verifier::{load_check_policy, load_multimodal_endpoints, run_decide_native, verify_check, CheckRequest, NativeHttpCheckClient};
use crate::element_store::{AxSnapshotTable, ElementTableStore};
use crate::live_pictures::LivePicture;
use crate::state::{now_unix_ms, ServiceError, ServiceState};
use crate::target_resolver::{
    load_target_resolver_policy, parse_grounder_response, DisambiguateChoice, GrounderHit, ResolvedTarget, ResolverBackend,
};
pub(crate) use looks::{given, GIVEN};
pub use looks::FrameSnapshot;
use crate::voice::session_ws::realtime::base64_encode;
use serde_json::{json, Map, Value};
use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap};
use std::io::Read;
use std::os::unix::net::UnixStream;
use std::sync::atomic::AtomicU64;
use std::sync::{mpsc, Arc, Condvar, Mutex, MutexGuard, OnceLock, Weak};
use std::time::{Duration, Instant};
use strikes::{load_escalation_policy, EscalationPolicy, FailedStep};

pub(crate) const ONLY_THE_PERSON_ALLOWS_DRIVE: &str =
    "Only the person can let you use their mouse. They must allow it in Safety and choose Take over in General and colors. You can work in the background.";
/// Preview and Guide are the person's word that nothing is clicked. Their name, while the person has one of them picked.
fn held_by_the_person(picked: &str) -> Option<&'static str> {
    match picked { "dry-run" => Some("Preview"), "guide" => Some("Guide"), _ => None }
}
pub(crate) const HOW_THE_PERSON_ENDS_IT: &str =
    "Only the person can change this, in xDive's Settings, \"General and colors\", How they click and type, by choosing \"In the background\". Ask them.";
const HOW_THE_PERSON_SHOWS_MORE: &str =
    "Only the person can change this, in xDive's Settings, \"What AIs see and know\", What they see. Ask them.";
/// The app opens no session while it is closed, and none before the person agreed that their AIs see this screen.
const MAY_NOT_LOOK: &str = "xDive may not look at this screen or do anything on it yet: it isn't open here, or the person hasn't allowed it. If it's open, it asks them for you right now, so don't explain how to switch it on. End your turn, or call xdive_listen: you hear there how they answered, and then you go on. xdive_say still reaches them.";
thread_local! {
    /// The connection whose request this thread answers. When it ends, nobody waits for the answer any more.
    static CALLER: RefCell<Option<UnixStream>> = const { RefCell::new(None) };
}

pub(crate) fn answering<T>(caller: &UnixStream, answer: impl FnOnce() -> T) -> T {
    CALLER.with(|kept| *kept.borrow_mut() = caller.try_clone().ok());
    let answered = answer();
    CALLER.with(|kept| kept.borrow_mut().take());
    answered
}

/// A caller sends one request and then only reads: an end where more could come means it hung up.
fn caller_is_gone() -> bool {
    CALLER.with(|kept| {
        kept.borrow_mut().as_mut().is_some_and(|stream| {
            let _ = stream.set_nonblocking(true);
            let gone = matches!(stream.read(&mut [0u8; 1]), Ok(0));
            let _ = stream.set_nonblocking(false);
            gone
        })
    })
}

const NO_PICTURE_YET: &str =
    "There is no picture of the screen yet. Check that xDive is open on this computer and allowed to see the screen, then try again.";
/// A session that ended comes back at once when the person changes a setting, and its first picture follows.
const COMES_BACK_WITHIN: Duration = Duration::from_millis(2_500);
const SUPPORTED_MODES: &[&str] = &["dry-run", "background", "drive", "guide"];

static NEXT_CMD_SEQ: AtomicU64 = AtomicU64::new(1);
static NEXT_CONFIRM_SEQ: AtomicU64 = AtomicU64::new(1);
static NEXT_QUERY_SEQ: AtomicU64 = AtomicU64::new(1);

struct ActiveSessionSlot {
    owner: bool,
    live_request: Option<live_request::Request>,
    closing: HashMap<(String, String, Vec<String>), String>,
    session_id: String,
    outbound_tx: mpsc::Sender<String>,
}

const MAX_RESOLVED_REFS: usize = 64;

/// Who waits for what the app answers to an id, and whose step that is.
type Waits<T> = HashMap<String, (String, mpsc::Sender<T>)>;

struct ComputerRpcInner {
    active_session: Option<ActiveSessionSlot>,
    /// The newest picture an app on another computer sent, and the one before it. One on this computer shows the screen in
    /// `ComputerRpcHub::live`.
    latest_frame: Option<FrameSnapshot>,
    prev_frame: Option<FrameSnapshot>,
    before_act: Option<looks::Before>,
    held_back: Option<String>,
    last_act_ts_ms: Option<i64>,
    element_store: ElementTableStore,
    resolved_refs: BTreeMap<String, ResolvedTarget>,
    /// The things each AI was shown, with their numbers.
    seen_by: HashMap<String, native::Observation>,
    shown: Vec<(String, things::Shown)>,
    next_ref_seq: u64,
    mode: String,
    /// The mode the person picked in their app. `mode` is the one in use, and an AI may have asked for it.
    picked_mode: String,
    drive_consent: bool,
    confirmations: bool,
    frontmost_app: Option<String>,
    held_keys: Vec<String>,
    label: String,
    target_app: Option<String>,
    capture_mode: String,
    /// The one app the person lets AIs see, while they have "One app" picked. Empty: they have not chosen it yet.
    only_app: Option<String>,
    /// The open apps that keep the person's passwords, by name and bundle id. No AI sees one or works in it.
    closed_apps: Vec<String>,
    forgotten_at: Option<Instant>,
    /// The steps of every AI that are not done yet. Whoever stops one leaves the words its AI is told.
    running: Vec<(String, Weak<OnceLock<&'static str>>)>,
    took_off: std::collections::HashSet<String>,
    pending_cmd_waiters: Waits<Value>,
    pending_confirm_waiters: Waits<Option<bool>>,
    pending_ax_waiters: HashMap<String, mpsc::Sender<Option<AxSnapshotTable>>>,
    /// Who waits to hear about its desktop.
    pending_surface_waiters: Vec<(String, mpsc::Sender<Value>)>,
    escalation_policy: EscalationPolicy,
    strikes: HashMap<String, strikes::Strikes>,
}

impl Default for ComputerRpcInner {
    fn default() -> Self {
        Self {
            active_session: None,
            latest_frame: None,
            prev_frame: None,
            before_act: None,
            held_back: None,
            last_act_ts_ms: None,
            element_store: ElementTableStore::new(8),
            resolved_refs: BTreeMap::new(),
            seen_by: HashMap::new(),
            shown: Vec::new(),
            took_off: Default::default(),
            next_ref_seq: 1,
            mode: "background".to_string(),
            picked_mode: "background".to_string(),
            drive_consent: false,
            confirmations: true,
            frontmost_app: None,
            held_keys: Vec::new(),
            label: "Listening".to_string(),
            target_app: None,
            capture_mode: "screen".to_string(),
            only_app: None,
            closed_apps: Vec::new(),
            forgotten_at: None,
            running: Vec::new(),
            pending_cmd_waiters: HashMap::new(),
            pending_confirm_waiters: HashMap::new(),
            pending_ax_waiters: HashMap::new(),
            pending_surface_waiters: Vec::new(),
            escalation_policy: load_escalation_policy(),
            strikes: HashMap::new(),
        }
    }
}

impl ComputerRpcInner {
    /// "One app" is the person's word that AIs see nothing else. An AI may name that app, and nothing beside it.
    fn may_look_at(&self, app: Option<&str>) -> Result<(), ServiceError> {
        let Some(only) = self.only_app.as_deref().filter(|only| !app.is_some_and(|app| app.eq_ignore_ascii_case(only))) else { return Ok(()) };
        let what = if only.is_empty() { "one app, and has not chosen it yet" } else { only };
        Err(ServiceError::Forbidden(format!("The person lets AIs see only {what}. {HOW_THE_PERSON_SHOWS_MORE}")))
    }

    /// There is nothing an AI may see or do without the app's session, or while "One app" is picked and no app yet. Nor may it in
    /// `app`, when that keeps the person's passwords.
    fn may_look(&self, app: Option<&str>) -> Result<(), ServiceError> {
        if !self.a_picture_comes() {
            return Err(ServiceError::BadRequest(MAY_NOT_LOOK.to_string()));
        }
        if self.only_app.as_deref() == Some("") {
            return self.may_look_at(None);
        }
        let closed = app.filter(|app| self.closed_apps.iter().any(|its| its.eq_ignore_ascii_case(app)));
        closed.map_or(Ok(()), |app| Err(ServiceError::Forbidden(format!("{app} is closed to you: {}.", line::error("password_manager")))))
    }

    /// The same for the picture there is. An AI may have chosen an app of theirs that wasn't open yet.
    fn may_see(&self) -> Result<(), ServiceError> {
        self.may_look(self.target_app.as_deref().filter(|_| self.capture_mode == "app"))
    }

    /// What was seen belongs to the session it was seen in: the person may let AIs see less in the next one, or nothing.
    fn forget_what_was_seen(&mut self) {
        self.seen_by.clear();
        (self.latest_frame, self.prev_frame, self.before_act, self.held_back, self.frontmost_app) = (None, None, None, None, None);
        (self.element_store, self.resolved_refs, self.shown, self.closed_apps) = (ElementTableStore::new(8), BTreeMap::new(), Vec::new(), Vec::new());
        self.strikes.values_mut().for_each(strikes::Strikes::forget_the_screen);
        self.forgotten_at = Some(Instant::now());
    }

    /// Whoever waits for something from a session that is gone hears it now, not when the time is up.
    fn end_the_waits(&mut self, why: &str) {
        for (_, (_, tell)) in self.pending_cmd_waiters.drain() {
            let _ = tell.send(json!({ "ok": false, "error": why }));
        }
        for (_, (_, tell)) in self.pending_confirm_waiters.drain() {
            let _ = tell.send(None);
        }
        for (_, tell) in self.pending_ax_waiters.drain() {
            let _ = tell.send(None);
        }
    }

    /// A session is open, or the next one is on its way.
    fn a_picture_comes(&self) -> bool {
        self.active_session.is_some() || self.forgotten_at.is_some_and(|at| at.elapsed() < COMES_BACK_WITHIN)
    }
}

pub struct ComputerRpcHub {
    inner: Mutex<ComputerRpcInner>,
    /// Held while a session begins or ends, and while something a session sent is taken: one after the other.
    changing: Mutex<()>,
    /// The next question's time starts only when the person can see it.
    asking: Mutex<()>,
    /// This screen as it is now, shown by the app in memory both look at.
    pub(crate) live: LivePicture,
    /// Rings when a picture was sent, or a live one begins.
    frame_cv: Condvar,
    /// The desktops the AIs have. Only the hub of the person's own screen knows them.
    desks: Mutex<Vec<desks::Desk>>,
    desk_cv: Condvar,
    /// For the hub of a desktop: the one of the person's screen, where they are asked.
    person: Weak<ComputerRpcHub>,
}

impl Default for ComputerRpcHub {
    fn default() -> Self {
        Self::new()
    }
}

impl ComputerRpcHub {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(ComputerRpcInner::default()),
            changing: Mutex::new(()),
            asking: Mutex::new(()),
            live: LivePicture::default(),
            frame_cv: Condvar::new(),
            desks: Mutex::new(Vec::new()),
            desk_cv: Condvar::new(),
            person: Weak::new(),
        }
    }

    /// A panic somewhere else must not stop every AI after it.
    fn lock(&self) -> MutexGuard<'_, ComputerRpcInner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Attach a live `/v1/session` WebSocket outbound JSON sender to receive RPC commands.
    /// Protects an already-attached Mac app session from being hijacked by non-owner probes!
    pub fn attach_session(&self, session_id: &str, outbound_tx: mpsc::Sender<String>) {
        self.attach_session_owned(session_id, false, outbound_tx);
    }

    pub fn attach_session_owned(
        &self,
        session_id: &str,
        is_owner: bool,
        outbound_tx: mpsc::Sender<String>,
    ) {
        let _changing = self.changing.lock();
        let incoming_is_probe =
            session_id.starts_with("verify-") || session_id.starts_with("rust-sess-");
        if (!is_owner || incoming_is_probe) && self.has_active_session() {
            return;
        }
        if !self.is_seen_through(session_id) {
            self.live.anew();
            let mut g = self.lock();
            g.forget_what_was_seen();
            // The last one may have done it, and what it says now is no longer taken. What was asked before there was one still stands.
            if g.active_session.is_some() {
                g.end_the_waits("no_answer");
            }
            (g.target_app, g.only_app, g.capture_mode) = (None, None, "screen".to_string()); // the last session's
        }
        self.lock().active_session = Some(ActiveSessionSlot { owner: is_owner, closing: HashMap::new(), live_request: None, session_id: session_id.to_string(), outbound_tx });
        self.frame_cv.notify_all();
    }

    /// Detach a `/v1/session` WebSocket when it closes, waking any blocked RPC waiters cleanly.
    pub fn detach_session(&self, session_id: &str) {
        let _changing = self.changing.lock();
        if self.is_seen_through(session_id) {
            self.live.anew();
            let mut g = self.lock();
            g.active_session = None;
            g.forget_what_was_seen();
            g.end_the_waits("closed");
            for (_, tx) in g.pending_surface_waiters.drain(..) {
                let _ = tx.send(json!({ "error": MAY_NOT_LOOK }));
            }
        }
        self.frame_cv.notify_all();
    }

    /// Whether this is the session AIs see the screen through.
    fn is_seen_through(&self, session_id: &str) -> bool {
        self.lock().active_session.as_ref().is_some_and(|its| its.session_id == session_id)
    }

    /// What a session sends is taken only while AIs see the screen through it. What another one still sends is from
    /// before the person's last choice.
    pub fn take_from(&self, session_id: &str, take: impl FnOnce(&Self)) {
        let _changing = self.changing.lock();
        if self.is_seen_through(session_id) {
            take(self);
        }
    }

    /// Asked first by all that reads the screen or works in it.
    fn may_look(&self, app: Option<&str>) -> Result<(), ServiceError> {
        self.lock().may_look(app)
    }

    /// Tells the app something it did not ask for. Lost when no app is connected: a new session is told everything.
    pub fn tell_app(&self, kind: &str, data: Value) {
        let Ok(g) = self.inner.lock() else { return };
        if let Some(slot) = &g.active_session {
            let _ = slot.outbound_tx.send(make_rpc_envelope(kind, Some(&slot.session_id), data));
        }
    }

    /// Whatever an AI wants here now is refused, because the person hasn't agreed yet or the app is closed.
    pub(crate) fn may_nobody_look(&self) -> bool {
        !self.lock().a_picture_comes()
    }

    /// What only the app does, and does now, needs its session at once.
    fn is_open(&self) -> Result<(), ServiceError> {
        if self.has_active_session() { Ok(()) } else { Err(ServiceError::BadRequest(MAY_NOT_LOOK.to_string())) }
    }

    pub fn has_active_session(&self) -> bool {
        self.inner
            .lock()
            .map(|g| g.active_session.is_some())
            .unwrap_or(false)
    }

    /// Store a newly received JPEG screenshot frame from `/v1/session` binary frames.
    pub fn record_jpeg_frame(&self, seq: u32, jpeg_bytes: Vec<u8>) {
        if jpeg_bytes.is_empty() {
            return;
        }
        let (width, height) = parse_jpeg_dimensions(&jpeg_bytes).unwrap_or((0, 0));
        if let Ok(mut g) = self.inner.lock() {
            let prev_w = g.latest_frame.as_ref().map(|f| f.width).unwrap_or(0);
            let prev_h = g.latest_frame.as_ref().map(|f| f.height).unwrap_or(0);
            if let Some(old) = g.latest_frame.take() {
                g.prev_frame = Some(old);
            }
            g.latest_frame = Some(FrameSnapshot {
                seq,
                jpeg_bytes: jpeg_bytes.into(),
                width: if width > 0 { width } else { prev_w },
                height: if height > 0 { height } else { prev_h },
                ts_ms: now_unix_ms(),
            });
        }
        self.frame_cv.notify_all();
    }

    /// Update frame metadata (e.g. `media.frame.meta` width/height/seq).
    pub fn update_frame_meta(&self, seq: u32, width: Option<u32>, height: Option<u32>) {
        if let Ok(mut g) = self.inner.lock() {
            if let Some(ref mut f) = g.latest_frame {
                if seq > 0 {
                    f.seq = seq;
                }
                if let Some(w) = width.filter(|&w| w > 0) {
                    f.width = w;
                }
                if let Some(h) = height.filter(|&h| h > 0) {
                    f.height = h;
                }
            }
        }
    }

    /// Sync session mode/target/consent updates originating from `/v1/session`.
    /// Returns `true` only when `drive_consent` transitions from `true` to `false` (revoked).
    pub fn sync_session_config(
        &self,
        mode: Option<&str>,
        target_app: Option<&str>,
        drive_consent: Option<bool>,
    ) -> bool {
        let mut drive_consent_revoked = false;
        if let Ok(mut g) = self.inner.lock() {
            if let Some(m) = mode {
                g.mode = m.to_string();
                g.picked_mode = m.to_string();
            }
            if let Some(app) = target_app {
                g.target_app = Some(app.to_string());
            }
            if let Some(c) = drive_consent {
                if g.drive_consent && !c {
                    drive_consent_revoked = true;
                }
                g.drive_consent = c;
            }
        }
        drive_consent_revoked
    }

    /// What the person lets AIs see, as their app says it when a session begins. An older app names only the app.
    pub fn sync_share(&self, capture: Option<&str>, app: Option<&str>) {
        let mut g = self.lock();
        let is_one = capture.map_or(app.is_some(), |capture| capture == "app");
        g.only_app = is_one.then(|| app.unwrap_or_default().trim().to_string());
        g.capture_mode = if is_one { "app" } else { "screen" }.to_string();
    }

    pub fn sync_confirmations(&self, confirmations: bool) {
        if let Ok(mut g) = self.inner.lock() {
            g.confirmations = confirmations;
        }
    }

    /// The app xdive works in and the app in front, as the Mac app reports them.
    pub fn apps_in_use(&self) -> Vec<String> {
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        g.target_app.iter().chain(g.frontmost_app.iter()).cloned().collect()
    }

    pub fn sync_client_state(&self, frontmost_app: Option<&str>, held: Option<Vec<String>>, closed_apps: Vec<String>) {
        if let Ok(mut g) = self.inner.lock() {
            g.closed_apps = closed_apps;
            if let Some(app) = frontmost_app {
                g.frontmost_app = Some(app.to_string());
            }
            if let Some(h) = held {
                g.held_keys = h;
            }
        }
    }

    /// Deliver `confirm.reply` from `/v1/session` to unblock a gated `op_act` confirmation wait. `None`: nobody answered.
    pub fn resolve_confirm_reply(&self, confirm_id: &str, approved: impl Into<Option<bool>>) -> bool {
        let Ok(mut g) = self.inner.lock() else {
            return false;
        };
        if let Some((_, tx)) = g.pending_confirm_waiters.remove(confirm_id) {
            let _ = tx.send(approved.into());
            return true;
        }
        false
    }

    /// Gives the app something to do and waits for how that went: `{ok, error?, observed?}`. `whose`: the AI that asked.
    fn ask_app(&self, whose: &str, what: &str, id: &str, data: Value, may_take: Duration) -> Value {
        self.ask_app_on_turn(whose, what, id, data, may_take, None).expect("unconditional send")
    }

    fn ask_app_on_turn(&self, whose: &str, what: &str, id: &str, data: Value, may_take: Duration, call: Option<&act::Call<'_>>) -> Result<Value, ServiceError> {
        let (tell, told) = mpsc::channel::<Value>();
        let is_sent = {
            let mut g = self.lock();
            let session = g.active_session.as_ref().map(|app| app.session_id.as_str());
            if let Some(call) = call { call.check_session(session)?; }
            let send = || {
                g.pending_cmd_waiters.insert(id.to_string(), (whose.to_string(), tell));
                g.active_session.as_ref().is_some_and(|app| app.outbound_tx.send(make_rpc_envelope(what, Some(&app.session_id), data)).is_ok())
            };
            match call { Some(call) => call.enqueue(send)?, None => send() }
        };
        let answer = if is_sent { told.recv_timeout(may_take).ok() } else { None };
        self.lock().pending_cmd_waiters.remove(id);
        Ok(answer.unwrap_or_else(|| json!({ "ok": false, "error": if is_sent { "no_answer" } else { "closed" } })))
    }

    /// Deliver `computer.command.results` from the connected `/v1/session` app.
    pub fn resolve_command_results(&self, data: &Value) {
        let mut g = match self.inner.lock() {
            Ok(g) => g,
            Err(_) => return,
        };

        // Support both `{ results: [ { cmd_id, ok, ... } ] }` and single `{ cmd_id, ok, ... }`
        if let Some(arr) = data.get("results").and_then(|v| v.as_array()) {
            for item in arr {
                if let Some(cid) = item
                    .get("cmd_id")
                    .or_else(|| item.get("id"))
                    .and_then(|v| v.as_str())
                {
                    if let Some((_, tx)) = g.pending_cmd_waiters.remove(cid) {
                        let _ = tx.send(item.clone());
                    }
                }
            }
            return;
        }

        if let Some(cid) = data
            .get("cmd_id")
            .or_else(|| data.get("id"))
            .and_then(|v| v.as_str())
        {
            if let Some((_, tx)) = g.pending_cmd_waiters.remove(cid) {
                let _ = tx.send(data.clone());
            }
            return;
        }

        // If app sent a single unnamed result and exactly one waiter is pending, fulfill it.
        if g.pending_cmd_waiters.len() == 1 {
            let key = g.pending_cmd_waiters.keys().next().cloned();
            if let Some(k) = key {
                if let Some((_, tx)) = g.pending_cmd_waiters.remove(&k) {
                    let _ = tx.send(data.clone());
                }
            }
        }
    }

    /// What the app says is on the screen: `ax.elements` after a picture, or `ax.result` for whoever asked.
    pub fn resolve_ax_result(&self, data: &Value) {
        let secret = load_target_resolver_policy().redact_secure_roles;
        let mut g = self.lock();
        // With an `error` (the person has not allowed xDive to read apps) an empty list says nothing about the screen.
        let is_list = data["error"].is_null() && (data["elements"].is_array() || data["unchanged"] == true);
        let list = is_list.then(|| g.element_store.ingest_ax_payload(data, now_unix_ms(), &secret).table_id);
        if let Some(tell) = data["query_id"].as_str().and_then(|asked| g.pending_ax_waiters.remove(asked)) {
            let _ = tell.send(list.and_then(|list| g.element_store.lookup_table(&list).cloned()));
        }
    }

    /// Gives what was found a name (`t7`) that stands for it from now on.
    fn remember(&self, mut found: ResolvedTarget) -> ResolvedTarget {
        let mut g = self.lock();
        found.ref_id = format!("t{}", g.next_ref_seq);
        g.next_ref_seq += 1;
        g.resolved_refs.insert(found.ref_id.clone(), found.clone());
        let too_old = g.next_ref_seq.saturating_sub(MAX_RESOLVED_REFS as u64 + 1);
        g.resolved_refs.remove(&format!("t{too_old}"));
        found
    }

    fn build_live_backend(&self, state: &ServiceState) -> LiveResolverBackend<'_> {
        let data_dir = state.data_dir_resolved();
        let ep = crate::endpoint_cfg::resolve_active_endpoint(Some(&data_dir));
        let api_key = crate::endpoint_cfg::current_api_key(Some(&data_dir));
        LiveResolverBackend {
            endpoints: load_multimodal_endpoints(),
            active_base_url: ep.as_ref().map(|e| e.base_url.clone()),
            active_model: ep.as_ref().map(|e| e.model.clone()),
            active_api_key: api_key,
            active_supports_vision: true,
            hub: self,
            litert_coreai: Arc::clone(state.litert_coreai()),
        }
    }

    /// Deliver `session.surface` report from `/v1/session`.
    pub fn resolve_surface_report(&self, data: &Value) {
        // Only the one it is about. The others wait for their own.
        let actor_id = data["actor_id"].as_str().unwrap_or("default");
        self.lock().pending_surface_waiters.retain(|(who, tx)| who != actor_id || tx.send(data.clone()).is_err());
    }

    // ------------------------------------------------------------------ Control-Socket RPCs

    /// `check`: Fast Pattern 113 non-vision-safe yes/no verifier (`ax_exact_delta -> roi_xxh3_diff -> ax_predicate_text -> vision_predicate`).
    pub fn op_check(&self, state: &ServiceState, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let question = req
            .get("question")
            .or_else(|| req.get("instructions"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("Say what to check in question, as something to answer with yes or no.".to_string()))?;
        self.may_look(None)?;
        let policy = load_check_policy();
        let endpoints = load_multimodal_endpoints();

        let expected_text = req
            .get("expected_text")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let expected_role = req
            .get("expected_role")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let pre_frame_seq = req.get("pre_frame_seq").and_then(|v| v.as_u64()).map(|v| v as u32);
        let after_act_ts_ms = req
            .get("after_act_ts_ms")
            .and_then(|v| v.as_i64())
            .or_else(|| self.inner.lock().ok().and_then(|g| g.last_act_ts_ms));

        if let (Some(before), Some(acted_ms)) = (pre_frame_seq, after_act_ts_ms) {
            if self.has_active_session() {
                self.let_it_show(before, acted_ms, Duration::from_millis(policy.post_action_settle_ms), Duration::from_millis(policy.post_action_wait_ms.min(2000)));
            }
        }

        let data_dir = state.data_dir_resolved();
        let ep = crate::endpoint_cfg::resolve_active_endpoint(Some(&data_dir));
        let api_key = crate::endpoint_cfg::current_api_key(Some(&data_dir));
        let active_supports_vision = req
            .get("supports_vision")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);

        let frame_diff = self.difference();
        let now = self.picture(Duration::ZERO);
        let (store_snap, delta_snap) = {
            let g = self.lock();
            (g.element_store.clone(), g.element_store.latest_delta().cloned())
        };
        let creq = CheckRequest {
            question: question.to_string(),
            expected_text,
            expected_role,
            after_act_ts_ms,
            pre_table_id: req.get("pre_table_id").and_then(|v| v.as_str()).map(String::from),
            pre_frame_seq,
            post_frame_seq: now.as_ref().map(|now| now.seq),
            frame_diff,
            post_frame_jpeg_b64: now.map(|now| base64_encode(&now.jpeg_bytes)),
        };
        // Mutex released before calling verify_check (which may invoke NativeHttpCheckClient).
        let outcome = verify_check(
            &creq,
            &store_snap,
            delta_snap.as_ref(),
            &policy,
            &endpoints,
            ep.as_ref().map(|e| e.base_url.as_str()),
            ep.as_ref().map(|e| e.model.as_str()),
            api_key.as_deref(),
            active_supports_vision,
            &NativeHttpCheckClient,
        );
        serde_json::to_value(outcome)
            .map_err(|e| ServiceError::Internal(format!("serialize check outcome: {e}")))
    }

    /// `resolve_ladder`: Read-only preview of the `V68` action execution ladder.
    pub fn op_resolve_ladder(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let task = req
            .get("task")
            .or_else(|| req.get("action"))
            .or_else(|| req.get("text"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let app = req.get("app").and_then(|v| v.as_str());
        let domain = req.get("domain").and_then(|v| v.as_str());
        let available: Option<Vec<String>> = req
            .get("available_interfaces")
            .or_else(|| req.get("available_rungs"))
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect());
        let extra_rungs: Vec<String> = req
            .get("extra_rungs")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
            .unwrap_or_default();
        let cfg = load_ladder_config();
        let res: LadderResolution = resolve_ladder(
            &cfg,
            task,
            app,
            domain,
            available.as_deref(),
            &extra_rungs,
        );
        serde_json::to_value(res)
            .map_err(|e| ServiceError::Internal(format!("serialize ladder resolution: {e}")))
    }

    /// Preview and Guide are the person's to end.
    fn may_change_to(&self, wanted: &str) -> Result<(), ServiceError> {
        let picked = self.lock().picked_mode.clone();
        let Some(name) = held_by_the_person(&picked).filter(|_| wanted != picked) else { return Ok(()) };
        self.tell_the_mode_held(&picked);
        Err(ServiceError::Forbidden(format!("xDive is in {name}, so nothing is clicked or typed. {HOW_THE_PERSON_ENDS_IT}")))
    }

    /// An AI was held back by the mode they picked. Their app shows it once.
    fn tell_the_mode_held(&self, picked: &str) {
        match self.person.upgrade() {
            Some(person) => person.tell_the_mode_held(picked),
            None => self.tell_app("mode.held", json!({ "mode": picked })),
        }
    }

    /// `mode` / `set_mode`: Get or set session operating mode (`dry-run`, `background`, `drive`, `guide`).
    pub fn op_mode(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let wanted = text(req, "mode");
        if let Some(new_mode) = wanted {
            if !SUPPORTED_MODES.contains(&new_mode) {
                return Err(ServiceError::BadRequest(format!(
                    "unsupported mode: {new_mode} (expected dry-run, background, drive, or guide)"
                )));
            }
            self.may_change_to(new_mode)?;
        }
        let mut g = self.lock();
        if let Some(new_mode) = wanted {
            // Drive moves the person's real pointer. Only they allow it, in the app's Settings: an AI can ask for
            // the mode, and nothing it sends counts as their yes.
            if new_mode == "drive" && !g.drive_consent {
                return Err(ServiceError::Forbidden(ONLY_THE_PERSON_ALLOWS_DRIVE.to_string()));
            }
            g.mode = new_mode.to_string();
            if let Some(ref slot) = g.active_session {
                let env = make_rpc_envelope(
                    "session.configure",
                    Some(&slot.session_id),
                    json!({ "mode": g.mode }),
                );
                let _ = slot.outbound_tx.send(env);
            }
        }
        Ok(json!({
            "mode": g.mode,
            "drive_consent": g.drive_consent,
            "label": g.label,
            "target_app": g.target_app,
            "capture_mode": g.capture_mode,
        }))
    }

    /// `cancel` / `stop`: an AI (`client`) ends its own steps. The person, and xDive for them, ends everybody's.
    pub fn op_cancel(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let steps: usize = self.stop(client(req)) + self.desk_hubs().iter().map(|desk| desk.stop(client(req))).sum::<usize>();
        Ok(json!(match steps {
            _ if client(req).is_empty() => "Everything is stopped.".to_string(),
            0 => "You had nothing going on.".to_string(),
            1 => "Your step is stopped.".to_string(),
            steps => format!("Your {steps} steps are stopped."),
        }))
    }

    /// Ends the steps of one AI, or of everybody when it is nobody's. How many there were.
    fn stop(&self, whose: &str) -> usize {
        let mut g = self.lock();
        let everybody = whose.is_empty();
        let ends = |its: &str| everybody || its == whose;
        if let Some(app) = g.active_session.as_mut() {
            if app.live_request.as_ref().is_some_and(|r| ends(&r.client) && r.waiting()) {
                app.live_request = None;
            }
        }
        let words = if everybody { "stopped by the person" } else { "stopped, as you asked" };
        let steps = g.running.iter().filter(|(its, _)| ends(its)).filter_map(|(_, step)| step.upgrade()?.set(words).ok()).count();
        for (_, (_, tell)) in g.pending_cmd_waiters.extract_if(|_, (its, _)| ends(its)) {
            let _ = tell.send(json!({ "ok": false, "error": "cancelled" }));
        }
        for (_, (_, tell)) in g.pending_confirm_waiters.extract_if(|_, (its, _)| ends(its)) {
            let _ = tell.send(Some(false));
        }
        if everybody {
            for (_, tell) in g.pending_ax_waiters.drain() {
                let _ = tell.send(None);
            }
            g.strikes.clear();
            g.label = "Listening".to_string();
            if let Some(app) = &g.active_session {
                let _ = app.outbound_tx.send(make_rpc_envelope("computer.label.updated", Some(&app.session_id), json!({ "label": "Listening", "detail": "cancelled" })));
            }
        }
        steps
    }

    /// `set_target`: Configure target app capture without stealing focus.
    pub fn op_set_target(&self, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let frame_seq = self.picture_number().unwrap_or(0);
        let mut g = self
            .inner
            .lock()
            .map_err(|_| ServiceError::Internal("computer_rpc lock poisoned".to_string()))?;
        let app_name = req
            .get("app")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let capture_mode = req
            .get("capture_mode")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| if app_name.is_some() { "app".to_string() } else { "screen".to_string() });
        g.may_look_at(app_name.as_deref().filter(|_| capture_mode == "app"))?;
        g.may_look(app_name.as_deref())?;
        g.target_app = app_name.clone();
        g.capture_mode = capture_mode.clone();
        if let Some(ref slot) = g.active_session {
            let mut cfg_data = json!({
                "capture_mode": capture_mode,
                "clear_target_app": app_name.is_none(),
            });
            if let Some(ref a) = app_name {
                cfg_data["target_app"] = Value::String(a.clone());
                cfg_data["actor_session"] = json!(text(req, "actor_session").unwrap_or("default"));
            }
            let env = make_rpc_envelope("session.configure", Some(&slot.session_id), cfg_data);
            let _ = slot.outbound_tx.send(env);
        }
        Ok(json!({
            "target_app": g.target_app,
            "capture_mode": g.capture_mode,
            "mode": g.mode,
            "frame_seq": frame_seq,
        }))
    }

    /// `virtual_display`: Manage off-screen virtual display attachment via `/v1/session`.
    pub fn op_virtual_display(&self, state: &ServiceState, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let action = req
            .get("action")
            .and_then(|v| v.as_str())
            .unwrap_or("attach")
            .trim()
            .to_ascii_lowercase();
        // Its own connection says whose the desktop is. Only xDive's workers, which have none, are named.
        let me = text(req, "client").map(|client| state.whoami(client)).unwrap_or_default();
        let actor_id = me["id"].as_str().map_or_else(|| who(req), |id| format!("present:{id}"));
        let chat = text(req, "client").and_then(|client| state.session_of(client));

        if action == "status" {
            return Ok(json!(if self.desk_of(state, req).is_some() { "You have a desktop of your own. Look at it with xdive_observe." } else { "You have no desktop of your own. You see the person's screen." }));
        }

        if !matches!(action.as_str(), "attach" | "detach" | "place_window") {
            return Err(ServiceError::BadRequest(format!(
                "unknown virtual_display action: {action} (use attach, detach, place_window, status)"
            )));
        }
        if action != "detach" {
            self.lock().may_look_at(None)?;
        }

        let app = text(req, "app").filter(|_| action != "detach");
        if let Some(app) = app.filter(|_| !yes(req, "create_new_window")) {
            self.may_take_window(state, req, app)?;
        }

        let (tx_opt, session_id, rx_opt) = {
            let mut g = self
                .inner
                .lock()
                .map_err(|_| ServiceError::Internal("computer_rpc lock poisoned".to_string()))?;
            if let Some((out_tx, sid)) = g
                .active_session
                .as_ref()
                .map(|slot| (slot.outbound_tx.clone(), slot.session_id.clone()))
            {
                let (wtx, wrx) = mpsc::channel();
                g.pending_surface_waiters.push((actor_id.clone(), wtx));
                (Some(out_tx), Some(sid), Some(wrx))
            } else {
                (None, None, None)
            }
        };

        let report = if let (Some(tx), Some(rx)) = (tx_opt, rx_opt) {
            let cfg_data = if action == "detach" {
                json!({ "detach_virtual": true, "actor_id": actor_id, "actor_session": chat })
            } else {
                let mut d = json!({
                    "surface": "virtual_display",
                    "actor_id": actor_id,
                    "actor_name": me["name"],
                    "actor_session": chat,
                    "virtual_width": req.get("width").and_then(|v| v.as_u64()).unwrap_or(1280),
                    "virtual_height": req.get("height").and_then(|v| v.as_u64()).unwrap_or(800),
                });
                if let Some(app) = app {
                    d["place_app_on_virtual"] = json!(app);
                    d["create_new_window"] = json!(yes(req, "create_new_window"));
                }
                d
            };
            let env = make_rpc_envelope("session.configure", session_id.as_deref(), cfg_data);
            let _ = tx.send(env);
            // An app may take a while to start.
            let told = rx.recv_timeout(Duration::from_secs(if app.is_some() { 30 } else { 10 }));
            self.lock().pending_surface_waiters.retain(|(who, _)| *who != actor_id);
            told.map_err(|_| ServiceError::BadRequest(NOT_SAID.to_string()))?
        } else {
            return Err(ServiceError::BadRequest(MAY_NOT_LOOK.to_string()));
        };
        match report["error"].as_str().filter(|_| report["width"].as_f64().unwrap_or(0.0) == 0.0) {
            Some(why) => Err(ServiceError::BadRequest(why.to_string())),
            None if action == "detach" => Ok(json!("Your desktop is closed, and what stood on it is back where it was. Now you see the person's own screen.")),
            None => Ok(json!(about_your_desktop(&report))),
        }
    }

    /// `decide`: Answer structured `predicate` / `choice` / `score` questions about the latest
    /// screen JPEG without taking any action (exact parity with `5ac881f:session.py:4363-4380`).
    pub fn op_decide(&self, state: &ServiceState, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        let questions = req
            .get("questions")
            .and_then(|v| v.as_array())
            .filter(|a| !a.is_empty())
            .ok_or_else(|| ServiceError::BadRequest("Give at least one question in questions, with name, kind and instructions.".to_string()))?;

        // Validate schema strictly before calling VLM
        for q in questions {
            let name = q.get("name").and_then(|v| v.as_str()).unwrap_or("").trim();
            let kind = q.get("kind").and_then(|v| v.as_str()).unwrap_or("").trim();
            let instr = q.get("instructions").and_then(|v| v.as_str()).unwrap_or("").trim();
            if name.is_empty() || instr.is_empty() {
                return Err(ServiceError::BadRequest("Every question needs a name and instructions.".to_string()));
            }
            match kind {
                "predicate" => {}
                "choice" => {
                    let opts_ok = q.get("options").and_then(|v| v.as_array()).map(|a| !a.is_empty()).unwrap_or(false);
                    if !opts_ok {
                        return Err(ServiceError::BadRequest(format!("choice question '{name}' requires non-empty options")));
                    }
                }
                "score" => {
                    let levels = q.get("levels").and_then(|v| v.as_u64()).unwrap_or(5);
                    if !(2..=10).contains(&levels) {
                        return Err(ServiceError::BadRequest(format!("score question '{name}' requires levels in 2..=10")));
                    }
                }
                other => {
                    return Err(ServiceError::BadRequest(format!("unsupported question kind: {other} (expected predicate, choice, or score)")));
                }
            }
        }

        let frame = self.picture(Duration::ZERO).ok_or_else(|| self.no_picture())?;
        let session_slot = self.lock().active_session.as_ref().map(|s| (s.session_id.clone(), s.outbound_tx.clone()));

        if let Some((ref sid, ref tx)) = session_slot {
            let _ = tx.send(make_rpc_envelope(
                "computer.label.updated",
                Some(sid),
                json!({ "label": "Thinking", "by": shown_as(state, &who(req)) }),
            ));
        }

        let endpoints = load_multimodal_endpoints();
        let data_dir = state.data_dir_resolved();
        let ep = crate::endpoint_cfg::resolve_active_endpoint(Some(&data_dir));
        let api_key = crate::endpoint_cfg::current_api_key(Some(&data_dir));

        let Some(role_ep) = endpoints
            .resolve_role(
                "checker_vision",
                ep.as_ref().map(|e| e.base_url.as_str()),
                ep.as_ref().map(|e| e.model.as_str()),
                api_key.as_deref(),
                true,
            )
            .or_else(|| {
                endpoints.resolve_role(
                    "checker_text",
                    ep.as_ref().map(|e| e.base_url.as_str()),
                    ep.as_ref().map(|e| e.model.as_str()),
                    api_key.as_deref(),
                    false,
                )
            })
        else {
            if let Some((ref sid, ref tx)) = session_slot {
                let _ = tx.send(make_rpc_envelope(
                    "computer.label.updated",
                    Some(sid),
                    json!({ "label": "Listening" }),
                ));
            }
            return Err(ServiceError::BadRequest(
                "No model that can look at pictures is chosen in xDive. Look yourself with xdive_observe, or ask the person to choose one in Settings.".to_string(),
            ));
        };

        let b64_img = if role_ep.supports_vision {
            Some(base64_encode(&frame.jpeg_bytes))
        } else {
            None
        };
        let vlm_res = run_decide_native(&role_ep, questions, b64_img.as_deref());

        if let Some((ref sid, ref tx)) = session_slot {
            let _ = tx.send(make_rpc_envelope(
                "computer.label.updated",
                Some(sid),
                json!({ "label": "Listening" }),
            ));
        }

        match vlm_res {
            Ok(arr) => Ok(Value::Array(arr)),
            Err(err) => Err(ServiceError::Internal(format!("decider failed: {err}"))),
        }
    }
}

struct LiveResolverBackend<'a> {
    endpoints: crate::check_verifier::MultimodalEndpointsConfig,
    active_base_url: Option<String>,
    active_model: Option<String>,
    active_api_key: Option<String>,
    active_supports_vision: bool,
    /// Whose screen it is. A picture of it is made only when nothing else finds the thing.
    hub: &'a ComputerRpcHub,
    litert_coreai: Arc<crate::litert_coreai::LiteRtHandle>,
}

impl ResolverBackend for LiveResolverBackend<'_> {
    fn choose_ax_candidate(
        &self,
        query: &str,
        choices: &[(usize, String)],
    ) -> Result<Option<DisambiguateChoice>, String> {
        let mut last_err: Option<String> = None;
        if let Some(ep) = self.endpoints.resolve_role(
            "checker_text",
            self.active_base_url.as_deref(),
            self.active_model.as_deref(),
            self.active_api_key.as_deref(),
            self.active_supports_vision,
        ) {
            let list = choices
                .iter()
                .map(|(idx, desc)| format!("{idx}. {desc}"))
                .collect::<Vec<_>>()
                .join("\n");
            let body = json!({
                "model": ep.model,
                "stream": false,
                "temperature": 0.0,
                "max_tokens": 64,
                "messages": [
                    {
                        "role": "system",
                        "content": "Pick the element index matching the user target. Return ONLY JSON: {\"index\": int, \"probability\": 0.0..1.0}."
                    },
                    {
                        "role": "user",
                        "content": format!("Target: {query}\nCandidates:\n{list}")
                    }
                ]
            });
            match NativeHttpCheckClient::post_chat_json(&ep, &body) {
                Ok((status, resp)) if (200..300).contains(&status) => {
                    if let Ok(parsed) = serde_json::from_str::<Value>(&resp) {
                        let content = parsed["choices"][0]["message"]["content"]
                            .as_str()
                            .unwrap_or("");
                        if let (Some(s), Some(e)) = (content.find('{'), content.rfind('}')) {
                            if s <= e {
                                if let Ok(v) = serde_json::from_str::<Value>(&content[s..=e]) {
                                    if let Some(idx) = v.get("index").and_then(|x| x.as_u64()) {
                                        let prob = v
                                            .get("probability")
                                            .and_then(|x| x.as_f64())
                                            .unwrap_or(0.5);
                                        return Ok(Some(DisambiguateChoice {
                                            index: idx as usize,
                                            probability: prob,
                                            cost_usd: 0.0,
                                        }));
                                    }
                                }
                            }
                        }
                    }
                }
                Ok((status, _)) => last_err = Some(format!("ax_choice_text HTTP {status}")),
                Err(e) => last_err = Some(e),
            }
        }
        // Local Apple Neural Engine CoreAI fallback (`clone + score`, <50 ms).
        if self.litert_coreai.is_available() {
            if let Ok(Some((index, probability))) =
                self.litert_coreai.choose_ax_candidate(query, choices)
            {
                return Ok(Some(DisambiguateChoice {
                    index,
                    probability,
                    cost_usd: 0.0,
                }));
            }
        }
        if let Some(err) = last_err {
            Err(err)
        } else {
            Ok(None)
        }
    }

    fn ground_visually(&self, query: &str) -> Result<Option<GrounderHit>, String> {
        let Some(frame) = self.hub.picture(Duration::ZERO) else {
            return Ok(None);
        };
        let (w, h) = (frame.width.max(1), frame.height.max(1));
        let mut last_err: Option<String> = None;
        if let Some(ep) = self.endpoints.resolve_role(
            "grounder",
            self.active_base_url.as_deref(),
            self.active_model.as_deref(),
            self.active_api_key.as_deref(),
            self.active_supports_vision,
        ) {
            let b64 = base64_encode(&frame.jpeg_bytes);
            let body = json!({
                "model": ep.model,
                "stream": false,
                "temperature": 0.0,
                "max_tokens": 96,
                "messages": [
                    {
                        "role": "system",
                        "content": format!(
                            "Locate the requested UI target in the screenshot. Coordinates use space '{}'. Return ONLY JSON: {{\"found\": bool, \"x\": number, \"y\": number, \"confidence\": 0.0..1.0}}.",
                            ep.coord_space
                        )
                    },
                    {
                        "role": "user",
                        "content": [
                            { "type": "text", "text": format!("Target: {query}") },
                            { "type": "image_url", "image_url": { "url": format!("data:image/jpeg;base64,{b64}") } }
                        ]
                    }
                ]
            });
            match NativeHttpCheckClient::post_chat_json(&ep, &body) {
                Ok((status, resp)) if (200..300).contains(&status) => {
                    if let Ok(parsed) = serde_json::from_str::<Value>(&resp) {
                        let content = parsed["choices"][0]["message"]["content"]
                            .as_str()
                            .unwrap_or("");
                        if let Some((px, py, box_px, conf)) =
                            parse_grounder_response(content, &ep.coord_space, w, h)
                        {
                            let (bw, bh) = box_px.map(|b| (b[2], b[3])).unwrap_or((1, 1));
                            return Ok(Some(GrounderHit {
                                provider_id: ep.provider_id,
                                x: px,
                                y: py,
                                w: bw,
                                h: bh,
                                confidence: conf,
                                frame_seq: frame.seq,
                                cost_usd: 0.002,
                            }));
                        }
                    }
                }
                Ok((status, _)) => last_err = Some(format!("grounder HTTP {status}")),
                Err(e) => last_err = Some(e),
            }
        }
        // Local Apple Neural Engine / GPU vision CoreAI fallback.
        if self.litert_coreai.is_available() {
            let tmp_path = std::env::temp_dir().join(format!(
                "xdive-coreai-ground-{}-{}.jpg",
                std::process::id(),
                frame.seq
            ));
            if std::fs::write(&tmp_path, &frame.jpeg_bytes).is_ok() {
                struct TempGuard(std::path::PathBuf);
                impl Drop for TempGuard {
                    fn drop(&mut self) {
                        let _ = std::fs::remove_file(&self.0);
                    }
                }
                let _guard = TempGuard(tmp_path.clone());
                match self.litert_coreai.ground_image(&tmp_path, query) {
                    Ok((x_norm, y_norm, _raw)) => {
                        let (px, py) =
                            crate::litert_coreai::norm_xy_to_pixels(x_norm, y_norm, w, h);
                        return Ok(Some(GrounderHit {
                            provider_id: "coreai_npu_litert".to_string(),
                            x: px,
                            y: py,
                            w: 1,
                            h: 1,
                            confidence: 0.75,
                            frame_seq: frame.seq,
                            cost_usd: 0.0,
                        }));
                    }
                    Err(e) => last_err = Some(e),
                }
            }
        }
        if let Some(err) = last_err {
            Err(err)
        } else {
            Ok(None)
        }
    }
}

// ------------------------------------------------------------------ Helpers

const NOT_SAID: &str = "xDive didn't say whether your desktop is ready. Look with xdive_observe before you ask again.";

/// What an AI is told about its own desktop, from what the app said.
fn about_your_desktop(said: &Value) -> String {
    let size = format!("{} x {}", said["width"].as_f64().unwrap_or(0.0), said["height"].as_f64().unwrap_or(0.0));
    let app = match (said["placed_app"].as_str().filter(|app| !app.is_empty()), said["error"].as_str()) {
        (_, Some(why)) => format!(" But: {why}"),
        (Some(app), None) => format!(" {app} is on it."),
        (None, None) => " Nothing is on it yet: open an app with xdive_act.".to_string(),
    };
    format!("You have a desktop of your own, {size} pixels.{app}")
}

/// A word or a sentence somebody sent, when there is one.
fn text<'a>(req: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    req.get(key).and_then(Value::as_str).map(str::trim).filter(|text| !text.is_empty())
}

fn yes(req: &Map<String, Value>, key: &str) -> bool {
    req.get(key).and_then(Value::as_bool).unwrap_or(false)
}

/// Everything a rule of the person's can call it by: how it signs, its name, its program and who makes that.
fn signs(state: &ServiceState, req: &Map<String, Value>) -> String {
    let me = text(req, "client").map(|client| state.whoami(client)).unwrap_or_default();
    let signs = ["actor_id", "actor", "client"].iter().filter_map(|key| text(req, key));
    let known = ["name", "kind", "provider"].iter().filter_map(|key| me[*key].as_str());
    signs.chain(known).collect::<Vec<_>>().join(" ")
}

/// Who acts: the worker that is named, else the AI's own connection.
fn who(req: &Map<String, Value>) -> String {
    ["actor_id", "actor", "client"].iter().find_map(|key| text(req, key)).unwrap_or("default").to_string()
}

/// The connection an AI asks over. Empty when the person asks, or xDive for them.
fn client(req: &Map<String, Value>) -> &str {
    text(req, "client").unwrap_or_default()
}

/// The AI as the app knows it, so its own cursor does what it does: its chat, else its connection.
fn shown_as(state: &ServiceState, who: &str) -> String {
    state.session_of(who).unwrap_or_else(|| who.to_string())
}

pub(crate) fn make_rpc_envelope(msg_type: &str, session_id: Option<&str>, data: Value) -> String {
    let mut obj = Map::new();
    obj.insert("type".to_string(), Value::String(msg_type.to_string()));
    obj.insert(
        "id".to_string(),
        Value::String(format!("rpc_{:012x}", now_unix_ms() as u64)),
    );
    if let Some(sid) = session_id {
        obj.insert("session".to_string(), Value::String(sid.to_string()));
    }
    obj.insert("ts".to_string(), json!(0.0));
    obj.insert("data".to_string(), data);
    serde_json::to_string(&Value::Object(obj)).unwrap_or_else(|_| "{}".to_string())
}

/// Minimal JPEG SOF0/SOF2 dimension parser (zero external crate dependencies).
fn parse_jpeg_dimensions(data: &[u8]) -> Option<(u32, u32)> {
    if data.len() < 4 || data[0] != 0xFF || data[1] != 0xD8 {
        return None;
    }
    let mut i = 2usize;
    while i + 4 < data.len() {
        if data[i] != 0xFF {
            i += 1;
            continue;
        }
        while i < data.len() && data[i] == 0xFF {
            i += 1;
        }
        if i >= data.len() {
            break;
        }
        let marker = data[i];
        i += 1;
        if marker == 0xD9 || marker == 0xDA {
            break;
        }
        if i + 2 > data.len() {
            break;
        }
        let seg_len = u16::from_be_bytes([data[i], data[i + 1]]) as usize;
        if seg_len < 2 || i + seg_len > data.len() {
            break;
        }
        if matches!(marker, 0xC0 | 0xC1 | 0xC2) && seg_len >= 7 {
            let h = u16::from_be_bytes([data[i + 3], data[i + 4]]) as u32;
            let w = u16::from_be_bytes([data[i + 5], data[i + 6]]) as u32;
            return Some((w, h));
        }
        i += seg_len;
    }
    None
}

#[cfg(test)]
mod tests;
