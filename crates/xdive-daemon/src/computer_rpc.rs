//! The screen, for whoever helps on this computer. An AI asks the service, and the service asks the app that shows the screen,
//! over the connection the app keeps open (`/v1/session`): what is there (`things`), to do something (`act`), to show the
//! person something (`marks`). Here are the connection itself, the newest picture, the tasks and the mode.

mod act;
mod cursors;
mod desks;
mod line;
mod marks;
mod strikes;
mod things;

use crate::action_ladder::{load_ladder_config, resolve_ladder, LadderResolution};
use crate::check_verifier::{
    diff_frame_bytes, fast_roi_hash64, load_check_policy, load_multimodal_endpoints,
    run_decide_native, verify_check, CheckRequest, NativeHttpCheckClient,
};
use crate::element_store::{AxSnapshotTable, ElementTableStore};
use crate::state::{now_epoch_ms, DaemonError, DaemonState};
use crate::target_resolver::{
    load_target_resolver_policy, parse_grounder_response, DisambiguateChoice, GrounderHit, ResolvedTarget, ResolverBackend,
};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, MutexGuard, Weak};
use std::time::{Duration, Instant};
use strikes::{load_escalation_policy, EscalationPolicy, FailedStep};

pub(crate) const ONLY_THE_PERSON_ALLOWS_DRIVE: &str =
    "Only the person can allow Drive mode, in xDive's Settings under Direct control. Ask them, or use background mode.";
pub(crate) const NOT_OPEN: &str = "xDive is not open on this computer. Ask the person to open it, then try again.";
const NO_PICTURE_YET: &str =
    "There is no picture of the screen yet. Check that xDive is open on this computer and allowed to see the screen, then try again.";
const SUPPORTED_MODES: &[&str] = &["dry-run", "background", "drive", "guide"];

static NEXT_TASK_SEQ: AtomicU64 = AtomicU64::new(1);
static NEXT_CMD_SEQ: AtomicU64 = AtomicU64::new(1);
static NEXT_CONFIRM_SEQ: AtomicU64 = AtomicU64::new(1);
static NEXT_QUERY_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone)]
pub struct FrameSnapshot {
    pub seq: u32,
    pub jpeg_bytes: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub ts_ms: i64,
}

#[derive(Debug, Clone)]
pub struct SessionTaskRecord {
    pub task_id: u64,
    pub state: String,
    pub title: String,
    pub mode: String,
    pub origin: String,
    pub outcome: Option<String>,
    pub notes: Vec<String>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

impl SessionTaskRecord {
    pub fn to_mcp_json(&self) -> Value {
        json!({
            "id": self.task_id,
            "task_id": self.task_id,
            "state": self.state,
            "title": self.title,
            "mode": self.mode,
            "origin": self.origin,
            "outcome": self.outcome,
            "notes": self.notes,
            "created_at_ms": self.created_at_ms,
            "updated_at_ms": self.updated_at_ms,
        })
    }
}

struct ActiveSessionSlot {
    session_id: String,
    outbound_tx: mpsc::Sender<String>,
}

const MAX_RESOLVED_REFS: usize = 64;

struct ComputerRpcInner {
    active_session: Option<ActiveSessionSlot>,
    latest_frame: Option<FrameSnapshot>,
    prev_frame: Option<FrameSnapshot>,
    pre_act_frame_jpeg: Option<Vec<u8>>,
    latest_frame_hash: Option<u64>,
    last_act_ts_ms: Option<i64>,
    element_store: ElementTableStore,
    resolved_refs: BTreeMap<String, ResolvedTarget>,
    /// The things each AI was shown, with their numbers.
    shown: Vec<(String, things::Shown)>,
    next_ref_seq: u64,
    mode: String,
    drive_consent: bool,
    confirmations: bool,
    frontmost_app: Option<String>,
    held_keys: Vec<String>,
    label: String,
    target_app: Option<String>,
    capture_mode: String,
    virtual_surfaces: BTreeMap<String, Value>,
    tasks: BTreeMap<u64, SessionTaskRecord>,
    pending_cmd_waiters: HashMap<String, mpsc::Sender<Value>>,
    pending_confirm_waiters: HashMap<String, mpsc::Sender<bool>>,
    pending_ax_waiters: HashMap<String, mpsc::Sender<Option<AxSnapshotTable>>>,
    pending_surface_waiters: Vec<mpsc::Sender<Value>>,
    cancelled_epoch: u64,
    escalation_policy: EscalationPolicy,
    strikes: HashMap<String, strikes::Strikes>,
}

impl Default for ComputerRpcInner {
    fn default() -> Self {
        Self {
            active_session: None,
            latest_frame: None,
            prev_frame: None,
            pre_act_frame_jpeg: None,
            latest_frame_hash: None,
            last_act_ts_ms: None,
            element_store: ElementTableStore::new(8),
            resolved_refs: BTreeMap::new(),
            shown: Vec::new(),
            next_ref_seq: 1,
            mode: "background".to_string(),
            drive_consent: false,
            confirmations: true,
            frontmost_app: None,
            held_keys: Vec::new(),
            label: "Listening".to_string(),
            target_app: None,
            capture_mode: "screen".to_string(),
            virtual_surfaces: BTreeMap::new(),
            tasks: BTreeMap::new(),
            pending_cmd_waiters: HashMap::new(),
            pending_confirm_waiters: HashMap::new(),
            pending_ax_waiters: HashMap::new(),
            pending_surface_waiters: Vec::new(),
            cancelled_epoch: 0,
            escalation_policy: load_escalation_policy(),
            strikes: HashMap::new(),
        }
    }
}

pub struct ComputerRpcHub {
    inner: Mutex<ComputerRpcInner>,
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
        if let Ok(mut g) = self.inner.lock() {
            let incoming_is_probe =
                session_id.starts_with("verify-") || session_id.starts_with("rust-sess-");
            if (!is_owner || incoming_is_probe) && g.active_session.is_some() {
                return;
            }
            if g.active_session.as_ref().is_none_or(|before| before.session_id != session_id) {
                g.target_app = None; // the last session's
            }
            g.active_session = Some(ActiveSessionSlot {
                session_id: session_id.to_string(),
                outbound_tx,
            });
        }
    }

    /// Detach a `/v1/session` WebSocket when it closes, waking any blocked RPC waiters cleanly.
    pub fn detach_session(&self, session_id: &str) {
        if let Ok(mut g) = self.inner.lock() {
            if g.active_session
                .as_ref()
                .map(|s| s.session_id == session_id)
                .unwrap_or(false)
            {
                g.active_session = None;
                for (_, tx) in g.pending_cmd_waiters.drain() {
                    let _ = tx.send(json!({ "ok": false, "error": "closed" }));
                }
                for (_, tx) in g.pending_confirm_waiters.drain() {
                    let _ = tx.send(false);
                }
                for (_, tx) in g.pending_ax_waiters.drain() {
                    let _ = tx.send(None);
                }
                for tx in g.pending_surface_waiters.drain(..) {
                    let _ = tx.send(json!({ "error": "session disconnected" }));
                }
            }
        }
        self.frame_cv.notify_all();
    }

    /// Tells the app something it did not ask for. Lost when no app is connected: a new session is told everything.
    pub fn tell_app(&self, kind: &str, data: Value) {
        let Ok(g) = self.inner.lock() else { return };
        if let Some(slot) = &g.active_session {
            let _ = slot.outbound_tx.send(make_rpc_envelope(kind, Some(&slot.session_id), data));
        }
    }

    pub fn has_active_session(&self) -> bool {
        self.inner
            .lock()
            .map(|g| g.active_session.is_some())
            .unwrap_or(false)
    }

    pub fn latest_frame_dims(&self) -> (u32, u32) {
        self.inner
            .lock()
            .ok()
            .and_then(|g| g.latest_frame.as_ref().map(|f| (f.width, f.height)))
            .filter(|&(w, h)| w > 0 && h > 0)
            .unwrap_or((1728, 1117))
    }

    /// Store a newly received JPEG screenshot frame from `/v1/session` binary frames.
    pub fn record_jpeg_frame(&self, seq: u32, jpeg_bytes: Vec<u8>) {
        if jpeg_bytes.is_empty() {
            return;
        }
        let (width, height) = parse_jpeg_dimensions(&jpeg_bytes).unwrap_or((0, 0));
        let fhash = fast_roi_hash64(&jpeg_bytes);
        if let Ok(mut g) = self.inner.lock() {
            let prev_w = g.latest_frame.as_ref().map(|f| f.width).unwrap_or(0);
            let prev_h = g.latest_frame.as_ref().map(|f| f.height).unwrap_or(0);
            if let Some(old) = g.latest_frame.take() {
                g.prev_frame = Some(old);
            }
            g.latest_frame_hash = Some(fhash);
            g.latest_frame = Some(FrameSnapshot {
                seq,
                jpeg_bytes,
                width: if width > 0 { width } else { prev_w },
                height: if height > 0 { height } else { prev_h },
                ts_ms: now_epoch_ms(),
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

    pub fn sync_client_state(&self, frontmost_app: Option<&str>, held: Option<Vec<String>>) {
        if let Ok(mut g) = self.inner.lock() {
            if let Some(app) = frontmost_app {
                g.frontmost_app = Some(app.to_string());
            }
            if let Some(h) = held {
                g.held_keys = h;
            }
        }
    }

    /// Deliver `confirm.reply` from `/v1/session` to unblock a gated `op_act` confirmation wait.
    pub fn resolve_confirm_reply(&self, confirm_id: &str, approved: bool) -> bool {
        let Ok(mut g) = self.inner.lock() else {
            return false;
        };
        if let Some(tx) = g.pending_confirm_waiters.remove(confirm_id) {
            let _ = tx.send(approved);
            return true;
        }
        false
    }

    /// Upsert a task row from `/v1/session` (`task.activate`, `task.dismiss`, `task.finish`).
    pub fn upsert_task_from_ws(&self, task_id_raw: &str, state: &str, title: &str, origin: &str) {
        let tid = task_id_raw
            .parse::<u64>()
            .unwrap_or_else(|_| NEXT_TASK_SEQ.fetch_add(1, Ordering::Relaxed));
        let now = now_epoch_ms();
        let outcome = match state {
            "done" => Some("completed".to_string()),
            "dismissed" | "stopped" => Some("stopped".to_string()),
            _ => None,
        };
        if let Ok(mut g) = self.inner.lock() {
            let mode = g.mode.clone();
            let entry = g.tasks.entry(tid).or_insert_with(|| SessionTaskRecord {
                task_id: tid,
                state: state.to_string(),
                title: title.to_string(),
                mode,
                origin: origin.to_string(),
                outcome: outcome.clone(),
                notes: Vec::new(),
                created_at_ms: now,
                updated_at_ms: now,
            });
            entry.state = state.to_string();
            if !title.is_empty() {
                entry.title = title.to_string();
            }
            entry.outcome = outcome;
            entry.updated_at_ms = now;
        }
    }

    /// Gives the app something to do and waits for how that went: `{ok, error?, observed?}`.
    fn ask_app(&self, what: &str, id: &str, data: Value, may_take: Duration) -> Value {
        let (tell, told) = mpsc::channel::<Value>();
        let is_sent = {
            let mut g = self.lock();
            g.pending_cmd_waiters.insert(id.to_string(), tell);
            g.active_session.as_ref().is_some_and(|app| app.outbound_tx.send(make_rpc_envelope(what, Some(&app.session_id), data)).is_ok())
        };
        let answer = if is_sent { told.recv_timeout(may_take).ok() } else { None };
        self.lock().pending_cmd_waiters.remove(id);
        answer.unwrap_or_else(|| json!({ "ok": false, "error": if is_sent { "no_answer" } else { "closed" } }))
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
                    if let Some(tx) = g.pending_cmd_waiters.remove(cid) {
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
            if let Some(tx) = g.pending_cmd_waiters.remove(cid) {
                let _ = tx.send(data.clone());
            }
            return;
        }

        // If app sent a single unnamed result and exactly one waiter is pending, fulfill it.
        if g.pending_cmd_waiters.len() == 1 {
            let key = g.pending_cmd_waiters.keys().next().cloned();
            if let Some(k) = key {
                if let Some(tx) = g.pending_cmd_waiters.remove(&k) {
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
        let list = is_list.then(|| g.element_store.ingest_ax_payload(data, now_epoch_ms(), &secret).table_id);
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

    fn build_live_backend(
        &self,
        state: &DaemonState,
        frame_opt: Option<FrameSnapshot>,
    ) -> LiveResolverBackend {
        let data_dir = state.data_dir_resolved();
        let ep = crate::endpoint_cfg::resolve_active_endpoint(Some(&data_dir));
        let api_key = crate::endpoint_cfg::current_api_key(Some(&data_dir));
        LiveResolverBackend {
            endpoints: load_multimodal_endpoints(),
            active_base_url: ep.as_ref().map(|e| e.base_url.clone()),
            active_model: ep.as_ref().map(|e| e.model.clone()),
            active_api_key: api_key,
            active_supports_vision: true,
            frame: frame_opt,
            litert_coreai: Arc::clone(state.litert_coreai()),
        }
    }

    /// Deliver `session.surface` report from `/v1/session`.
    pub fn resolve_surface_report(&self, data: &Value) {
        let mut g = match self.inner.lock() {
            Ok(g) => g,
            Err(_) => return,
        };
        let actor_id = data
            .get("actor_id")
            .and_then(|v| v.as_str())
            .unwrap_or("default")
            .to_string();
        let is_detached = data.get("detached").and_then(|v| v.as_bool()) == Some(true)
            || data.get("surface").and_then(|v| v.as_str()) == Some("screen");
        if is_detached {
            g.virtual_surfaces.remove(&actor_id);
        } else {
            g.virtual_surfaces.insert(actor_id, data.clone());
        }
        for tx in g.pending_surface_waiters.drain(..) {
            let _ = tx.send(data.clone());
        }
    }

    // ------------------------------------------------------------------ Control-Socket RPCs

    /// `observe`: the newest picture of the screen, with what belongs to it. With `in_words`, also said as an AI reads it.
    pub fn op_observe(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let wait_ms = req
            .get("timeout_ms")
            .and_then(|v| v.as_u64())
            .or_else(|| {
                req.get("timeout_s")
                    .and_then(|v| v.as_f64())
                    .map(|s| (s.clamp(0.0, 15.0) * 1000.0) as u64)
            })
            .unwrap_or(500);
        let deadline = Instant::now() + Duration::from_millis(wait_ms);

        let mut g = self
            .inner
            .lock()
            .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;

        while g.latest_frame.is_none() && g.active_session.is_some() {
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() {
                break;
            }
            let (next_g, _) = self
                .frame_cv
                .wait_timeout(g, rem)
                .map_err(|_| DaemonError::Internal("computer_rpc condvar poisoned".to_string()))?;
            g = next_g;
        }

        let Some(frame) = g.latest_frame.clone() else {
            return Err(DaemonError::BadRequest(NO_PICTURE_YET.to_string()));
        };

        let tasks: Vec<Value> = g.tasks.values().map(|t| t.to_mcp_json()).collect();
        let session_id = g
            .active_session
            .as_ref()
            .map(|s| s.session_id.clone());
        let latest_table_id = g.element_store.latest_table_id().map(String::from);
        let frame_age_ms = (now_epoch_ms() - frame.ts_ms).max(0);

        let mut seen = json!({
            "jpeg": base64_encode(&frame.jpeg_bytes),
            "seq": frame.seq,
            "width": frame.width,
            "height": frame.height,
            "ts_ms": frame.ts_ms,
            "frame_age_ms": frame_age_ms,
            "latest_table_id": latest_table_id,
            "label": g.label,
            "mode": g.mode,
            "target_app": g.target_app,
            "tasks": tasks,
            "session_id": session_id,
        });
        if yes(req, "in_words") {
            seen["words"] = json!(in_words(&frame, frame_age_ms, &g.mode, g.target_app.as_deref().filter(|_| g.capture_mode == "app")));
        }
        Ok(seen)
    }

    /// `check`: Fast Pattern 113 non-vision-safe yes/no verifier (`ax_exact_delta -> roi_xxh3_diff -> ax_predicate_text -> vision_predicate`).
    pub fn op_check(&self, state: &DaemonState, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let question = req
            .get("question")
            .or_else(|| req.get("instructions"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| DaemonError::BadRequest("Say what to check in question, as something to answer with yes or no.".to_string()))?;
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

        if let (Some(pre_seq), Some(act_ts)) = (pre_frame_seq, after_act_ts_ms) {
            if self.has_active_session() {
                let target_ts = act_ts.saturating_add(policy.post_action_settle_ms as i64);
                let deadline = Instant::now() + Duration::from_millis(policy.post_action_wait_ms.min(2000));
                if let Ok(mut g) = self.inner.lock() {
                    while Instant::now() < deadline {
                        let ready = g
                            .latest_frame
                            .as_ref()
                            .map(|f| f.seq > pre_seq && f.ts_ms >= target_ts)
                            .unwrap_or(false);
                        if ready {
                            break;
                        }
                        let rem = deadline.saturating_duration_since(Instant::now());
                        if rem.is_zero() {
                            break;
                        }
                        let Ok((next_g, _)) = self.frame_cv.wait_timeout(g, rem) else {
                            break;
                        };
                        g = next_g;
                    }
                }
            }
        }

        let data_dir = state.data_dir_resolved();
        let ep = crate::endpoint_cfg::resolve_active_endpoint(Some(&data_dir));
        let api_key = crate::endpoint_cfg::current_api_key(Some(&data_dir));
        let active_supports_vision = req
            .get("supports_vision")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);

        let (post_frame_b64, post_frame_seq, frame_diff, store_snap, delta_snap) = {
            let g = self
                .inner
                .lock()
                .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
            let post_b64 = g.latest_frame.as_ref().map(|f| base64_encode(&f.jpeg_bytes));
            let post_seq = g.latest_frame.as_ref().map(|f| f.seq);
            let prior_bytes = g
                .pre_act_frame_jpeg
                .as_deref()
                .or_else(|| g.prev_frame.as_ref().map(|f| f.jpeg_bytes.as_slice()));
            let diff = match (prior_bytes, g.latest_frame.as_ref()) {
                (Some(prev), Some(curr)) => Some(diff_frame_bytes(prev, &curr.jpeg_bytes)),
                _ => None,
            };
            (
                post_b64,
                post_seq,
                diff,
                g.element_store.clone(),
                g.element_store.latest_delta().cloned(),
            )
        };
        let creq = CheckRequest {
            question: question.to_string(),
            expected_text,
            expected_role,
            after_act_ts_ms,
            pre_table_id: req.get("pre_table_id").and_then(|v| v.as_str()).map(String::from),
            pre_frame_seq,
            post_frame_seq,
            frame_diff,
            post_frame_jpeg_b64: post_frame_b64,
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
            .map_err(|e| DaemonError::Internal(format!("serialize check outcome: {e}")))
    }

    /// `resolve_ladder`: Read-only preview of the `V68` action execution ladder.
    pub fn op_resolve_ladder(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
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
            .map_err(|e| DaemonError::Internal(format!("serialize ladder resolution: {e}")))
    }

    /// `tasks`: Return list of this session's active, queued, done, and stopped tasks.
    pub fn op_tasks(&self) -> Result<Value, DaemonError> {
        let g = self
            .inner
            .lock()
            .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
        let rows: Vec<Value> = g.tasks.values().map(|t| t.to_mcp_json()).collect();
        Ok(Value::Array(rows))
    }

    /// `task_status`: Look up one task by numeric `id` / `task_id`.
    pub fn op_task_status(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let tid = req
            .get("id")
            .or_else(|| req.get("task_id"))
            .and_then(|v| v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse().ok())))
            .ok_or_else(|| DaemonError::BadRequest("Give the task's number in id, as xdive_tasks shows it.".to_string()))?;
        let g = self
            .inner
            .lock()
            .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
        let Some(rec) = g.tasks.get(&tid) else {
            return Err(DaemonError::NotFound(format!("There is no task {tid} now. xdive_tasks lists the ones there are.")));
        };
        Ok(rec.to_mcp_json())
    }

    /// `run_task`: Register and start a tracked task in the session.
    pub fn op_run_task(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let text = req
            .get("text")
            .or_else(|| req.get("title"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        if text.is_empty() {
            return Err(DaemonError::BadRequest("Say what the task is in text.".to_string()));
        }
        let mut g = self
            .inner
            .lock()
            .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
        let mode = req
            .get("mode")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| g.mode.clone());
        if !SUPPORTED_MODES.contains(&mode.as_str()) {
            return Err(DaemonError::BadRequest(format!(
                "unsupported mode: {mode} (expected dry-run, background, drive, or guide)"
            )));
        }
        let tid = NEXT_TASK_SEQ.fetch_add(1, Ordering::Relaxed);
        let now = now_epoch_ms();
        let rec = SessionTaskRecord {
            task_id: tid,
            state: "active".to_string(),
            title: text,
            mode,
            origin: "mcp".to_string(),
            outcome: None,
            notes: Vec::new(),
            created_at_ms: now,
            updated_at_ms: now,
        };
        let payload = rec.to_mcp_json();
        g.tasks.insert(tid, rec);
        if let Some(ref slot) = g.active_session {
            let env = make_rpc_envelope("task.updated", Some(&slot.session_id), payload.clone());
            let _ = slot.outbound_tx.send(env);
        }
        Ok(payload)
    }

    /// `mode` / `set_mode`: Get or set session operating mode (`dry-run`, `background`, `drive`, `guide`).
    pub fn op_mode(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let mut g = self
            .inner
            .lock()
            .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
        if let Some(new_mode) = req.get("mode").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            if !SUPPORTED_MODES.contains(&new_mode) {
                return Err(DaemonError::BadRequest(format!(
                    "unsupported mode: {new_mode} (expected dry-run, background, drive, or guide)"
                )));
            }
            // Drive moves the person's real pointer. Only they allow it, in the app's Settings: an AI can ask for
            // the mode, and nothing it sends counts as their yes.
            if new_mode == "drive" && !g.drive_consent {
                return Err(DaemonError::Forbidden(ONLY_THE_PERSON_ALLOWS_DRIVE.to_string()));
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

    /// `cancel` / `stop`: Cancel active tasks, unblock pending commands, and notify `/v1/session`.
    pub fn op_cancel(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        self.cancel_desks();
        let target_tid = req
            .get("task_id")
            .or_else(|| req.get("id"))
            .and_then(|v| v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse().ok())));

        let mut g = self
            .inner
            .lock()
            .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;

        let now = now_epoch_ms();
        g.cancelled_epoch += 1;
        let mut cancelled_ids: Vec<u64> = Vec::new();
        for (tid, rec) in g.tasks.iter_mut() {
            if let Some(only) = target_tid {
                if *tid != only {
                    continue;
                }
            }
            if matches!(rec.state.as_str(), "active" | "queued" | "running") {
                rec.state = "stopped".to_string();
                rec.outcome = Some("stopped".to_string());
                rec.updated_at_ms = now;
                cancelled_ids.push(*tid);
            }
        }

        let cancelled_cmds = g.pending_cmd_waiters.len();
        for (_, tx) in g.pending_cmd_waiters.drain() {
            let _ = tx.send(json!({ "ok": false, "error": "cancelled" }));
        }
        for (_, tx) in g.pending_confirm_waiters.drain() {
            let _ = tx.send(false);
        }
        for (_, tx) in g.pending_ax_waiters.drain() {
            let _ = tx.send(None);
        }
        g.strikes.clear();
        g.label = "Listening".to_string();

        if let Some(ref slot) = g.active_session {
            for &tid in &cancelled_ids {
                if let Some(rec) = g.tasks.get(&tid) {
                    let env = make_rpc_envelope(
                        "task.updated",
                        Some(&slot.session_id),
                        rec.to_mcp_json(),
                    );
                    let _ = slot.outbound_tx.send(env);
                }
            }
            let env = make_rpc_envelope(
                "computer.label.updated",
                Some(&slot.session_id),
                json!({ "label": "Listening", "detail": "cancelled" }),
            );
            let _ = slot.outbound_tx.send(env);
        }

        Ok(json!({
            "ok": true,
            "stopped": true,
            "cancelled": true,
            "cancelled_tasks": cancelled_ids,
            "cancelled_commands": cancelled_cmds,
            "cancel_epoch": g.cancelled_epoch,
        }))
    }

    /// `set_target`: Configure target app capture without stealing focus.
    pub fn op_set_target(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let mut g = self
            .inner
            .lock()
            .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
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
        g.target_app = app_name.clone();
        g.capture_mode = capture_mode.clone();
        let frame_seq = g.latest_frame.as_ref().map(|f| f.seq).unwrap_or(0);
        if let Some(ref slot) = g.active_session {
            let mut cfg_data = json!({
                "capture_mode": capture_mode,
                "clear_target_app": app_name.is_none(),
            });
            if let Some(ref a) = app_name {
                cfg_data["target_app"] = Value::String(a.clone());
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
    pub fn op_virtual_display(&self, state: &DaemonState, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let action = req
            .get("action")
            .and_then(|v| v.as_str())
            .unwrap_or("attach")
            .trim()
            .to_ascii_lowercase();
        // Its own connection says whose the desktop is. Only xDive's workers, which have none, are named.
        let me = text(req, "client").map(|client| state.whoami(client)).unwrap_or_default();
        let actor_id = me["id"].as_str().map_or_else(|| who(req), |id| format!("present:{id}"));

        if action == "status" {
            let g = self
                .inner
                .lock()
                .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
            return Ok(json!({
                "surfaces": g.virtual_surfaces,
                "mode": g.mode,
                "target_app": g.target_app,
            }));
        }

        if !matches!(action.as_str(), "attach" | "detach" | "place_window") {
            return Err(DaemonError::BadRequest(format!(
                "unknown virtual_display action: {action} (use attach, detach, place_window, status)"
            )));
        }

        let app = text(req, "app").filter(|_| action != "detach");
        if let Some(app) = app.filter(|_| !yes(req, "create_new_window")) {
            self.may_take_window(state, req, app)?;
        }

        let (tx_opt, session_id, rx_opt, frame_seq) = {
            let mut g = self
                .inner
                .lock()
                .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
            let fseq = g.latest_frame.as_ref().map(|f| f.seq).unwrap_or(0);
            if action == "detach" {
                g.virtual_surfaces.remove(&actor_id);
            }
            if let Some((out_tx, sid)) = g
                .active_session
                .as_ref()
                .map(|slot| (slot.outbound_tx.clone(), slot.session_id.clone()))
            {
                let (wtx, wrx) = mpsc::channel();
                g.pending_surface_waiters.push(wtx);
                (Some(out_tx), Some(sid), Some(wrx), fseq)
            } else {
                (None, None, None, fseq)
            }
        };

        let report = if let (Some(tx), Some(rx)) = (tx_opt, rx_opt) {
            let cfg_data = if action == "detach" {
                json!({ "detach_virtual": true, "actor_id": actor_id })
            } else {
                let mut d = json!({
                    "surface": "virtual_display",
                    "actor_id": actor_id,
                    "actor_name": me["name"],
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
            rx.recv_timeout(Duration::from_secs(8))
                .unwrap_or_else(|_| json!({ "actor_id": actor_id, "status": action }))
        } else {
            json!({ "actor_id": actor_id, "status": action, "offline": true })
        };

        let surfaces = self
            .inner
            .lock()
            .map(|g| g.virtual_surfaces.clone())
            .unwrap_or_default();
        Ok(json!({
            "action": action,
            "surface": report,
            "frame_seq": frame_seq,
            "surfaces": surfaces,
        }))
    }

    /// `decide`: Answer structured `predicate` / `choice` / `score` questions about the latest
    /// screen JPEG without taking any action (exact parity with `5ac881f:session.py:4363-4380`).
    pub fn op_decide(&self, state: &DaemonState, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let questions = req
            .get("questions")
            .and_then(|v| v.as_array())
            .filter(|a| !a.is_empty())
            .ok_or_else(|| DaemonError::BadRequest("Give at least one question in questions, with name, kind and instructions.".to_string()))?;

        // Validate schema strictly before calling VLM
        for q in questions {
            let name = q.get("name").and_then(|v| v.as_str()).unwrap_or("").trim();
            let kind = q.get("kind").and_then(|v| v.as_str()).unwrap_or("").trim();
            let instr = q.get("instructions").and_then(|v| v.as_str()).unwrap_or("").trim();
            if name.is_empty() || instr.is_empty() {
                return Err(DaemonError::BadRequest("Every question needs a name and instructions.".to_string()));
            }
            match kind {
                "predicate" => {}
                "choice" => {
                    let opts_ok = q.get("options").and_then(|v| v.as_array()).map(|a| !a.is_empty()).unwrap_or(false);
                    if !opts_ok {
                        return Err(DaemonError::BadRequest(format!("choice question '{name}' requires non-empty options")));
                    }
                }
                "score" => {
                    let levels = q.get("levels").and_then(|v| v.as_u64()).unwrap_or(5);
                    if !(2..=10).contains(&levels) {
                        return Err(DaemonError::BadRequest(format!("score question '{name}' requires levels in 2..=10")));
                    }
                }
                other => {
                    return Err(DaemonError::BadRequest(format!("unsupported question kind: {other} (expected predicate, choice, or score)")));
                }
            }
        }

        let (frame, session_slot) = {
            let g = self
                .inner
                .lock()
                .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
            (
                g.latest_frame.clone(),
                g.active_session
                    .as_ref()
                    .map(|s| (s.session_id.clone(), s.outbound_tx.clone())),
            )
        };
        let Some(frame) = frame else {
            return Err(DaemonError::BadRequest(NO_PICTURE_YET.to_string()));
        };

        if let Some((ref sid, ref tx)) = session_slot {
            let _ = tx.send(make_rpc_envelope(
                "computer.label.updated",
                Some(sid),
                json!({ "label": "Thinking" }),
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
            return Err(DaemonError::BadRequest(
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
            Err(err) => Err(DaemonError::Internal(format!("decider failed: {err}"))),
        }
    }
}

struct LiveResolverBackend {
    endpoints: crate::check_verifier::MultimodalEndpointsConfig,
    active_base_url: Option<String>,
    active_model: Option<String>,
    active_api_key: Option<String>,
    active_supports_vision: bool,
    frame: Option<FrameSnapshot>,
    litert_coreai: Arc<crate::litert_coreai::LiteRtHandle>,
}

impl ResolverBackend for LiveResolverBackend {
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
        let Some(ref frame) = self.frame else {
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

/// What an AI is told with a picture.
fn in_words(frame: &FrameSnapshot, age_ms: i64, mode: &str, app: Option<&str>) -> String {
    let of = app.map_or_else(|| "the screen".to_string(), |app| format!("{app}, the app you work in"));
    let when = if age_ms < 2_000 { "is now".to_string() } else { format!("was {} seconds ago", age_ms / 1_000) };
    let how = match mode {
        "background" => "",
        "guide" => " You may only show, not touch (guide mode).",
        "dry-run" => " Nothing you do here happens for real (dry-run mode).",
        _ => " You move the person's own pointer (drive mode).",
    };
    format!("This is {of}, {} x {} pixels, as it {when}. Name what you see in xdive_act or xdive_mark.{how}", frame.width, frame.height)
}

/// A word or a sentence somebody sent, when there is one.
fn text<'a>(req: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    req.get(key).and_then(Value::as_str).map(str::trim).filter(|text| !text.is_empty())
}

fn yes(req: &Map<String, Value>, key: &str) -> bool {
    req.get(key).and_then(Value::as_bool).unwrap_or(false)
}

/// Everything a rule of the person's can call it by: how it signs, its name, its program and who makes that.
fn signs(state: &DaemonState, req: &Map<String, Value>) -> String {
    let me = text(req, "client").map(|client| state.whoami(client)).unwrap_or_default();
    let signs = ["actor_id", "actor", "client"].iter().filter_map(|key| text(req, key));
    let known = ["name", "kind", "provider"].iter().filter_map(|key| me[*key].as_str());
    signs.chain(known).collect::<Vec<_>>().join(" ")
}

/// Who acts: the worker that is named, else the AI's own connection.
fn who(req: &Map<String, Value>) -> String {
    ["actor_id", "actor", "client"].iter().find_map(|key| text(req, key)).unwrap_or("default").to_string()
}

/// The AI as the app knows it, so its own cursor does what it does: its chat, else its connection.
fn shown_as(state: &DaemonState, who: &str) -> String {
    state.session_of(who).unwrap_or_else(|| who.to_string())
}

pub(crate) fn make_rpc_envelope(msg_type: &str, session_id: Option<&str>, data: Value) -> String {
    let mut obj = Map::new();
    obj.insert("type".to_string(), Value::String(msg_type.to_string()));
    obj.insert(
        "id".to_string(),
        Value::String(format!("rpc_{:012x}", now_epoch_ms() as u64)),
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

fn base64_encode(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((bytes.len() + 2) / 3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((n >> 6) & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(n & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

#[cfg(test)]
mod tests;
