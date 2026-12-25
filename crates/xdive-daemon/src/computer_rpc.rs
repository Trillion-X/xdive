//! Native Rust Computer-Use Session RPC Bridge (`crates/xdive-daemon/src/computer_rpc.rs`).
//!
//! Bridges Unix control-socket ops (`observe`, `act`, `elements`, `tasks`, `task_status`,
//! `run_task`, `mode`, `set_mode`, `cancel`, `stop`, `set_target`, `virtual_display`) directly
//! onto the active native `/v1/session` WebSocket connection's `computer.commands`, `ax.query`,
//! `session.configure`, and JPEG screenshot frame store — zero Python `:8767` upstream required.

mod line;

use crate::action_ladder::{load_ladder_config, resolve_ladder, LadderResolution};
use crate::check_verifier::{
    diff_frame_bytes, fast_roi_hash64, load_check_policy, load_multimodal_endpoints,
    run_decide_native, verify_check, CheckRequest, NativeHttpCheckClient,
};
use crate::element_store::{AxElementRecord, ElementTableStore};
use crate::state::{now_epoch_ms, DaemonError, DaemonState};
use crate::target_resolver::{
    check_raw_coord_guardrail, format_element_action_line, load_target_resolver_policy,
    parse_grounder_response, parse_target_refs, resolved_target_to_json, AttemptReceipt,
    DisambiguateChoice, GrounderHit, ResolvedTarget, ResolverBackend, ResolverPipeline,
    TargetRefKind,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::io::Read;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

/// Whether AIs get desktops in this version. The app reads the same file.
pub fn desktops_are_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        serde_json::from_str::<Value>(include_str!("../../../app/Sources/XdiveClient/Resources/Tokens/ai-desktops.json")).is_ok_and(|file| file["are_on"] == true)
    })
}

pub(crate) const NO_DESKTOPS: &str = "AIs can't have a desktop of their own in this version. Work on the person's screen.";

const ESCALATION_POLICY_REL_PATH: &str =
    "tools/operate-a-computer-screen/read-data/escalation-policy.json";
const BUNDLE_ESCALATION_POLICY_REL_PATH: &str =
    "Contents/Resources/brain/tools/operate-a-computer-screen/read-data/escalation-policy.json";

/// Open-DATA escalation policy loaded from `tools/operate-a-computer-screen/read-data/escalation-policy.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EscalationPolicy {
    #[serde(default = "default_strike_limit")]
    pub strike_limit: u32,
    #[serde(default = "default_stall_timeout_ms")]
    pub stall_timeout_ms: u64,
    #[serde(default = "default_verify_timeout_ms")]
    pub verify_timeout_ms: u64,
    #[serde(default = "default_escalate_target")]
    pub escalate_target: String,
    #[serde(default = "default_true")]
    pub emit_overlay_on_escalate: bool,
    #[serde(default = "default_overlay_label")]
    pub overlay_label: String,
    #[serde(default = "default_true")]
    pub pause_auto_clicks_on_escalate: bool,
    #[serde(default = "default_max_failed_steps")]
    pub max_failed_steps_retained: usize,
    #[serde(default = "default_ax_snapshot_max")]
    pub ax_snapshot_max_elements: usize,
    #[serde(default = "default_true")]
    pub reset_on_verified_success: bool,
}

fn default_strike_limit() -> u32 {
    2
}
fn default_stall_timeout_ms() -> u64 {
    10_000
}
fn default_verify_timeout_ms() -> u64 {
    1_500
}
fn default_escalate_target() -> String {
    "coordinator".to_string()
}
fn default_overlay_label() -> String {
    "Needs review".to_string()
}
fn default_max_failed_steps() -> usize {
    2
}
fn default_ax_snapshot_max() -> usize {
    40
}
fn default_true() -> bool {
    true
}

impl Default for EscalationPolicy {
    fn default() -> Self {
        Self {
            strike_limit: default_strike_limit(),
            stall_timeout_ms: default_stall_timeout_ms(),
            verify_timeout_ms: default_verify_timeout_ms(),
            escalate_target: default_escalate_target(),
            emit_overlay_on_escalate: true,
            overlay_label: default_overlay_label(),
            pause_auto_clicks_on_escalate: true,
            max_failed_steps_retained: default_max_failed_steps(),
            ax_snapshot_max_elements: default_ax_snapshot_max(),
            reset_on_verified_success: true,
        }
    }
}

/// Load open-DATA escalation policy from `XDIVE_ESCALATION_POLICY_JSON` or
/// `tools/operate-a-computer-screen/read-data/escalation-policy.json`.
pub fn load_escalation_policy() -> EscalationPolicy {
    if let Ok(env_p) = std::env::var("XDIVE_ESCALATION_POLICY_JSON") {
        let p = PathBuf::from(env_p.trim());
        if let Some(pol) = load_escalation_policy_from(&p) {
            return pol;
        }
    }
    let mut roots: Vec<PathBuf> = Vec::new();
    if let Ok(r) = std::env::var("XDIVE_REPO_ROOT") {
        let trimmed = r.trim();
        if !trimmed.is_empty() {
            roots.push(PathBuf::from(trimmed));
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        roots.push(cwd.clone());
        for anc in cwd.ancestors().skip(1).take(4) {
            roots.push(anc.to_path_buf());
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        for anc in exe.ancestors().skip(1).take(5) {
            roots.push(anc.to_path_buf());
        }
    }
    for root in roots {
        for rel in [ESCALATION_POLICY_REL_PATH, BUNDLE_ESCALATION_POLICY_REL_PATH] {
            let p = root.join(rel);
            if let Some(pol) = load_escalation_policy_from(&p) {
                return pol;
            }
        }
    }
    EscalationPolicy::default()
}

pub fn load_escalation_policy_from(path: &Path) -> Option<EscalationPolicy> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<EscalationPolicy>(&raw).ok()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FailedStepRecord {
    pub step_signature: String,
    pub line: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_role: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verified: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub matched_text: Option<String>,
    pub reason: String,
    pub ts_ms: i64,
}

#[derive(Debug, Clone, Default)]
pub struct ActorEscalationState {
    pub consecutive_strikes: u32,
    pub first_failure_ts_ms: Option<i64>,
    pub last_failure_ts_ms: Option<i64>,
    pub last_step_signature: Option<String>,
    pub failed_steps: Vec<FailedStepRecord>,
    pub paused: bool,
    pub escalation_reason: Option<String>,
}

pub(crate) const ONLY_THE_PERSON_ALLOWS_DRIVE: &str =
    "Only the person can allow Drive mode, in xDive's Settings under Direct control. Ask them, or use background mode.";
/// Preview and Guide are the person's word that nothing is clicked. Their name, while the person has one of them picked.
fn held_by_the_person(picked: &str) -> Option<&'static str> {
    match picked { "dry-run" => Some("Preview"), "guide" => Some("Guide"), _ => None }
}
const HOW_THE_PERSON_ENDS_IT: &str =
    "Only the person can change this, in xDive's Settings, General, Input mode, by choosing \"Keep mouse\". Ask them.";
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

const HOW_THE_PERSON_SHOWS_MORE: &str =
    "Only the person can change this, in xDive's Settings, Privacy, Share. Ask them.";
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
    resolved_ref_order: Vec<String>,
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
    virtual_surfaces: BTreeMap<String, Value>,
    tasks: BTreeMap<u64, SessionTaskRecord>,
    pending_cmd_waiters: HashMap<String, mpsc::Sender<Value>>,
    pending_confirm_waiters: HashMap<String, mpsc::Sender<Option<bool>>>,
    pending_ax_waiters: HashMap<String, mpsc::Sender<Value>>,
    pending_surface_waiters: Vec<mpsc::Sender<Value>>,
    cancelled_epoch: u64,
    escalation_policy: EscalationPolicy,
    actor_escalations: HashMap<String, ActorEscalationState>,
}

impl ComputerRpcInner {
    fn may_change_to(&self, wanted: &str) -> Result<(), DaemonError> {
        let Some(name) = held_by_the_person(&self.picked_mode).filter(|_| wanted != self.picked_mode) else { return Ok(()) };
        self.tell_the_person();
        Err(DaemonError::Forbidden(format!("xDive is in {name}, so nothing is clicked or typed. {HOW_THE_PERSON_ENDS_IT}")))
    }

    /// "One app" is the person's word that AIs see nothing else. An AI may name that app, and nothing beside it.
    fn may_look_at(&self, app: Option<&str>) -> Result<(), DaemonError> {
        let Some(only) = self.only_app.as_deref().filter(|only| !app.is_some_and(|app| app.eq_ignore_ascii_case(only))) else { return Ok(()) };
        let what = if only.is_empty() { "one app, and has not chosen it yet" } else { only };
        Err(DaemonError::Forbidden(format!("The person lets AIs see only {what}. {HOW_THE_PERSON_SHOWS_MORE}")))
    }

    /// An AI was held back by the mode they picked. Their app shows it once.
    fn tell_the_person(&self) {
        if let Some(slot) = &self.active_session {
            let _ = slot.outbound_tx.send(make_rpc_envelope("mode.held", Some(&slot.session_id), json!({ "mode": self.picked_mode })));
        }
    }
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
            resolved_ref_order: Vec::new(),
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
            virtual_surfaces: BTreeMap::new(),
            tasks: BTreeMap::new(),
            pending_cmd_waiters: HashMap::new(),
            pending_confirm_waiters: HashMap::new(),
            pending_ax_waiters: HashMap::new(),
            pending_surface_waiters: Vec::new(),
            cancelled_epoch: 0,
            escalation_policy: load_escalation_policy(),
            actor_escalations: HashMap::new(),
        }
    }
}

pub struct ComputerRpcHub {
    inner: Mutex<ComputerRpcInner>,
    frame_cv: Condvar,
    ax_cv: Condvar,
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
            ax_cv: Condvar::new(),
        }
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
                (g.target_app, g.only_app, g.capture_mode) = (None, None, "screen".to_string()); // the last session's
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
                    let _ = tx.send(json!({ "ok": false, "error": "session disconnected" }));
                }
                for (_, tx) in g.pending_confirm_waiters.drain() {
                    let _ = tx.send(None);
                }
                for (_, tx) in g.pending_ax_waiters.drain() {
                    let _ = tx.send(json!({ "elements": [], "error": "session disconnected" }));
                }
                for tx in g.pending_surface_waiters.drain(..) {
                    let _ = tx.send(json!({ "error": "session disconnected" }));
                }
            }
        }
        self.frame_cv.notify_all();
        self.ax_cv.notify_all();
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

    pub fn escalation_policy(&self) -> EscalationPolicy {
        self.inner
            .lock()
            .map(|g| g.escalation_policy.clone())
            .unwrap_or_else(|_| load_escalation_policy())
    }

    pub fn set_escalation_policy(&self, policy: EscalationPolicy) {
        if let Ok(mut g) = self.inner.lock() {
            g.escalation_policy = policy;
        }
    }

    pub fn reset_actor_escalation(&self, actor_id: &str) {
        if let Ok(mut g) = self.inner.lock() {
            g.actor_escalations.remove(actor_id);
        }
    }

    pub fn actor_escalation_status(&self, actor_id: &str) -> Value {
        let Ok(g) = self.inner.lock() else {
            return json!({ "actor_id": actor_id, "paused": false, "strikes": 0 });
        };
        let st = g.actor_escalations.get(actor_id);
        json!({
            "actor_id": actor_id,
            "paused": st.map(|s| s.paused).unwrap_or(false),
            "strikes": st.map(|s| s.consecutive_strikes).unwrap_or(0),
            "strike_limit": g.escalation_policy.strike_limit,
            "stall_timeout_ms": g.escalation_policy.stall_timeout_ms,
            "escalation_reason": st.and_then(|s| s.escalation_reason.clone()),
            "last_failed_steps": st.map(|s| s.failed_steps.clone()).unwrap_or_default(),
        })
    }

    /// Record a failed or unverified step for `actor_id` at `now_ms`.
    /// When `strikes >= strike_limit` OR `elapsed_ms >= stall_timeout_ms`, pauses further
    /// automatic clicks for that actor, returns the structured escalation payload (including
    /// last failed steps and AX snapshot), and emits a `computer.escalated` session event.
    #[allow(clippy::too_many_arguments)]
    pub fn record_actor_strike_at(
        &self,
        actor_id: &str,
        line: &str,
        expected_text: Option<&str>,
        expected_role: Option<&str>,
        verified: Option<bool>,
        matched_text: Option<&str>,
        reason: &str,
        step_started_at_ms: Option<i64>,
        now_ms: i64,
        partial_results: &[String],
    ) -> Option<Value> {
        let mut g = self.inner.lock().ok()?;
        let policy = g.escalation_policy.clone();
        let max_keep = policy.max_failed_steps_retained.max(2);
        let sig = build_step_signature(line, expected_text, expected_role);

        let entry = g
            .actor_escalations
            .entry(actor_id.to_string())
            .or_default();
        if entry.first_failure_ts_ms.is_none() {
            entry.first_failure_ts_ms = Some(step_started_at_ms.unwrap_or(now_ms));
        }
        entry.last_failure_ts_ms = Some(now_ms);
        entry.consecutive_strikes = entry.consecutive_strikes.saturating_add(1);
        entry.last_step_signature = Some(sig.clone());
        entry.failed_steps.push(FailedStepRecord {
            step_signature: sig,
            line: line.to_string(),
            expected_text: expected_text.map(String::from),
            expected_role: expected_role.map(String::from),
            verified,
            matched_text: matched_text.map(String::from),
            reason: reason.to_string(),
            ts_ms: now_ms,
        });
        if entry.failed_steps.len() > max_keep {
            let excess = entry.failed_steps.len() - max_keep;
            entry.failed_steps.drain(0..excess);
        }

        let first_ts = entry.first_failure_ts_ms.unwrap_or(now_ms);
        let mut elapsed_ms = (now_ms - first_ts).max(0) as u64;
        if let Some(started) = step_started_at_ms {
            elapsed_ms = elapsed_ms.max((now_ms - started).max(0) as u64);
        }

        let strike_limit = policy.strike_limit.max(1);
        let strike_hit = entry.consecutive_strikes >= strike_limit;
        let stall_hit = policy.stall_timeout_ms > 0 && elapsed_ms >= policy.stall_timeout_ms;

        if !strike_hit && !stall_hit {
            return None;
        }

        let escalation_reason = if strike_hit && stall_hit {
            format!(
                "strike_limit_and_stall ({}/{} strikes, {}ms >= {}ms): {}",
                entry.consecutive_strikes,
                strike_limit,
                elapsed_ms,
                policy.stall_timeout_ms,
                reason
            )
        } else if strike_hit {
            format!(
                "strike_limit_reached ({}/{}): {}",
                entry.consecutive_strikes, strike_limit, reason
            )
        } else {
            format!(
                "stall_timeout_exceeded ({}ms >= {}ms): {}",
                elapsed_ms, policy.stall_timeout_ms, reason
            )
        };

        entry.paused = policy.pause_auto_clicks_on_escalate;
        entry.escalation_reason = Some(escalation_reason.clone());
        let strikes = entry.consecutive_strikes;
        let failed_steps = entry.failed_steps.clone();
        let paused = entry.paused;
        let resolver_pol = load_target_resolver_policy();
        let ax_snapshot: Vec<Value> = g
            .element_store
            .latest_elements_safe_json(policy.ax_snapshot_max_elements, &resolver_pol.redact_secure_roles);
        let ax_delta_text = g.element_store.latest_delta().map(|d| {
            d.to_compact_text(policy.ax_snapshot_max_elements, &resolver_pol.redact_secure_roles)
        });
        let frontmost_app = g.frontmost_app.clone();
        let target_app = g.target_app.clone();

        let payload = json!({
            "ok": false,
            "escalated": true,
            "paused": paused,
            "actor_id": actor_id,
            "escalate_target": policy.escalate_target,
            "escalation_reason": escalation_reason,
            "strikes": strikes,
            "strike_limit": strike_limit,
            "elapsed_ms": elapsed_ms,
            "stall_timeout_ms": policy.stall_timeout_ms,
            "frontmost_app": frontmost_app,
            "target_app": target_app,
            "last_failed_steps": failed_steps,
            "ax_snapshot": ax_snapshot,
            "ax_delta": ax_delta_text,
            "results": partial_results,
        });

        if let Some(ref slot) = g.active_session {
            let env = make_rpc_envelope(
                "computer.escalated",
                Some(&slot.session_id),
                payload.clone(),
            );
            let _ = slot.outbound_tx.send(env);
            if policy.emit_overlay_on_escalate {
                let lbl = make_rpc_envelope(
                    "computer.label.updated",
                    Some(&slot.session_id),
                    json!({
                        "label": policy.overlay_label,
                        "detail": escalation_reason,
                    }),
                );
                let _ = slot.outbound_tx.send(lbl);
            }
        }

        Some(payload)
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
        self.ax_cv.notify_all();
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
        if let Ok(mut g) = self.inner.lock() {
            let is_one = capture.map_or(app.is_some(), |capture| capture == "app");
            g.only_app = is_one.then(|| app.unwrap_or_default().trim().to_string());
            g.capture_mode = if is_one { "app" } else { "screen" }.to_string();
        }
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

    /// Deliver `confirm.reply` from `/v1/session` to unblock a gated `op_act` confirmation wait. `None`: nobody answered.
    pub fn resolve_confirm_reply(&self, confirm_id: &str, approved: impl Into<Option<bool>>) -> bool {
        let Ok(mut g) = self.inner.lock() else {
            return false;
        };
        if let Some(tx) = g.pending_confirm_waiters.remove(confirm_id) {
            let _ = tx.send(approved.into());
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

    /// Deliver `ax.result` or `ax.elements` from `/v1/session` into Pattern 108 `ElementTableStore`.
    /// Preserves `table_id`, `frame_seq`, `[shotW, shotH]`, `truncated`, and `unchanged: true`,
    /// strips `AXSecureTextField` values, and wakes `Condvar` retry waiters immediately.
    pub fn resolve_ax_result(&self, data: &Value) {
        let redact = load_target_resolver_policy().redact_secure_roles;
        let should_ingest = data.get("elements").and_then(|v| v.as_array()).is_some()
            || data.get("unchanged").and_then(|v| v.as_bool()) == Some(true)
            || data.get("table").and_then(|v| v.as_str()).is_some()
            || data.get("table_id").and_then(|v| v.as_str()).is_some();
        let mut g = match self.inner.lock() {
            Ok(g) => g,
            Err(_) => return,
        };
        if should_ingest {
            g.element_store
                .ingest_ax_payload(data, now_epoch_ms(), &redact);
        }
        let mut woken_waiter = false;
        if let Some(qid) = data
            .get("query_id")
            .or_else(|| data.get("id"))
            .and_then(|v| v.as_str())
        {
            if let Some(tx) = g.pending_ax_waiters.remove(qid) {
                let _ = tx.send(data.clone());
                woken_waiter = true;
            }
        }
        if !woken_waiter {
            for (_, tx) in g.pending_ax_waiters.drain() {
                let _ = tx.send(data.clone());
            }
        }
        drop(g);
        self.ax_cv.notify_all();
    }

    fn alloc_and_record_ref(&self, mut target: ResolvedTarget) -> ResolvedTarget {
        if let Ok(mut g) = self.inner.lock() {
            if target.ref_id.is_empty() {
                let seq = g.next_ref_seq;
                g.next_ref_seq = g.next_ref_seq.saturating_add(1);
                target.ref_id = format!("t{seq}");
            }
            let id = target.ref_id.clone();
            g.resolved_ref_order.retain(|x| x != &id);
            g.resolved_ref_order.push(id.clone());
            g.resolved_refs.insert(id, target.clone());
            while g.resolved_ref_order.len() > MAX_RESOLVED_REFS {
                let oldest = g.resolved_ref_order.remove(0);
                g.resolved_refs.remove(&oldest);
            }
        }
        target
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

    /// `observe`: Return latest JPEG (base64), seq, label, mode, and tasks.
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

        Ok(json!({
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
        }))
    }

    /// `find`: Resolve `@"target"` via the DATA waterfall (`ax_direct -> ax_fuzzy -> ax_choice_text -> vision_grounder`),
    /// preserving `(table_id, element_n)` handles and recording `@tN` in `resolved_refs` (cap 64).
    pub fn op_find(&self, state: &DaemonState, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let query = req
            .get("target")
            .or_else(|| req.get("query"))
            .or_else(|| req.get("text"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| DaemonError::BadRequest("Say what to find in target, like @\"Send\".".to_string()))?;
        let policy = load_target_resolver_policy();
        let retry_window_ms = req
            .get("retry_window_ms")
            .and_then(|v| v.as_u64())
            .unwrap_or(policy.ax_retry_window_ms)
            .min(5_000);
        let deadline = Instant::now() + Duration::from_millis(retry_window_ms);
        let poll_step = Duration::from_millis(policy.ax_poll_interval_ms.clamp(25, 500));

        let mut last_attempts: Vec<AttemptReceipt>;
        let mut last_err: String;
        let mut first_pass = true;

        loop {
            let (table_ver, frame_seq, store_snap, frame_snap) = {
                let g = self
                    .inner
                    .lock()
                    .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
                (
                    g.element_store.table_version(),
                    g.latest_frame.as_ref().map(|f| f.seq).unwrap_or(0),
                    g.element_store.clone(),
                    g.latest_frame.clone(),
                )
            };
            // Mutex released before invoking ResolverPipeline::find (which may perform network I/O).
            let backend = self.build_live_backend(state, frame_snap);
            let found_res =
                ResolverPipeline::find(query, String::new(), &store_snap, &policy, &backend);
            match found_res {
                Ok(target) => {
                    let stored = self.alloc_and_record_ref(target);
                    return Ok(resolved_target_to_json(&stored));
                }
                Err((err, attempts)) => {
                    last_err = err;
                    last_attempts = attempts;
                }
            }
            if !self.has_active_session() || (!first_pass && Instant::now() >= deadline) {
                break;
            }
            first_pass = false;
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() {
                break;
            }
            let wait_for = rem.min(poll_step);
            if let Ok(g) = self.inner.lock() {
                let _ = self.ax_cv.wait_timeout_while(g, wait_for, |inner| {
                    inner.element_store.table_version() == table_ver
                        && inner.latest_frame.as_ref().map(|f| f.seq).unwrap_or(0) == frame_seq
                });
            }
        }

        Ok(json!({
            "ok": false,
            "found": false,
            "target_query": query,
            "error": last_err,
            "attempts": last_attempts,
        }))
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

    /// What lies at a place, the smallest first, as the app says it now, and whether more than one of its windows is there. The list
    /// doesn't say which window is in front, so what gets the click can be any of these.
    fn things_at(&self, (x, y): (f64, f64)) -> (Vec<AxElementRecord>, bool) {
        let Some(read) = self.op_elements(&Map::new()).ok().filter(|read| read["source"] == "live_ws") else { return Default::default() };
        let (Some(table), Ok(mut g)) = (read["table_id"].as_str(), self.inner.lock()) else { return Default::default() };
        let inside = |at: f64, from: i32, size: i32| at >= f64::from(from) && at < f64::from(from + size);
        let mut here: Vec<AxElementRecord> = g
            .element_store
            .lookup_table(table)
            .map(|table| table.elements.iter().filter(|el| inside(x, el.x, el.w) && inside(y, el.y, el.h)).cloned().collect())
            .unwrap_or_default();
        g.element_store.invalidate_table(table); // the numbers an AI knows are those of the list before
        here.sort_by_key(|el| (matches!(el.role.as_str(), "AXStaticText" | "AXImage"), i64::from(el.w) * i64::from(el.h)));
        let windows = here.iter().filter(|el| el.role == "AXWindow").count();
        (here, windows > 1)
    }

    /// `act`: Execute validated command lines over active `/v1/session` `computer.commands`,
    /// passing every mutating line through `libaction_gate.dylib` + `confirm.request`/`confirm.reply`.
    pub fn op_act(&self, state: &DaemonState, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let lines: Vec<String> = req
            .get("lines")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|x| x.as_str().map(|s| s.trim().to_string()))
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .or_else(|| {
                req.get("line")
                    .and_then(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .map(|s| vec![s])
            })
            .unwrap_or_default();

        if lines.is_empty() {
            return Err(DaemonError::BadRequest("Give at least one line in lines, like click @\"Send\".".to_string()));
        }

        let timeout_ms = req
            .get("timeout_ms")
            .and_then(|v| v.as_u64())
            .unwrap_or(5000)
            .clamp(50, 30_000);
        let confirm_timeout_ms = req
            .get("confirm_timeout_ms")
            .and_then(|v| v.as_u64())
            .unwrap_or(45_000) // some AI programs give up on a tool after 60 s
            .clamp(250, 120_000);

        let plain: Vec<Option<String>> = lines.iter().map(|line| line::plain(line)).collect();
        let all_draw = plain.iter().all(|line| line.as_deref().is_some_and(line::is_harmless));
        let actor_id = req
            .get("actor_id")
            .or_else(|| req.get("actor"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("default")
            .to_string();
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
        let step_started_at_ms = req.get("step_started_at_ms").and_then(|v| v.as_i64());
        let detailed_response = expected_text.is_some()
            || req
                .get("detailed")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);

        if req
            .get("reset_escalation")
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
        {
            self.reset_actor_escalation(&actor_id);
        }

        let (
            has_session,
            session_id,
            mode,
            drive_consent,
            confirmations,
            apps,
            held_keys,
            frame_seq,
            tx_opt,
            policy,
            already_escalated,
        ) = {
            let mut g = self
                .inner
                .lock()
                .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
            // Capture pre-act frame snapshot so subsequent `op_check` diffs against the true pre-action frame.
            g.pre_act_frame_jpeg = g.latest_frame.as_ref().map(|f| f.jpeg_bytes.clone());
            let pol = g.escalation_policy.clone();
            let paused_payload = if !all_draw {
                g.actor_escalations.get(&actor_id).and_then(|st| {
                    if st.paused {
                        let rpol = load_target_resolver_policy();
                        let ax_snapshot: Vec<Value> = g
                            .element_store
                            .latest_elements_safe_json(pol.ax_snapshot_max_elements, &rpol.redact_secure_roles);
                        let ax_delta_text = g.element_store.latest_delta().map(|d| {
                            d.to_compact_text(pol.ax_snapshot_max_elements, &rpol.redact_secure_roles)
                        });
                        Some(json!({
                            "ok": false,
                            "escalated": true,
                            "paused": true,
                            "actor_id": actor_id,
                            "escalate_target": pol.escalate_target,
                            "escalation_reason": st.escalation_reason.clone().unwrap_or_else(|| "paused_after_escalation".to_string()),
                            "strikes": st.consecutive_strikes,
                            "strike_limit": pol.strike_limit,
                            "stall_timeout_ms": pol.stall_timeout_ms,
                            "frontmost_app": g.frontmost_app,
                            "target_app": g.target_app,
                            "last_failed_steps": st.failed_steps,
                            "ax_snapshot": ax_snapshot,
                            "ax_delta": ax_delta_text,
                            "results": [],
                        }))
                    } else {
                        None
                    }
                })
            } else {
                None
            };
            (
                g.active_session.is_some(),
                g.active_session.as_ref().map(|s| s.session_id.clone()),
                g.mode.clone(),
                g.drive_consent,
                g.confirmations,
                // It works in the app it is set to, else in the one in front. Drive types into the one in front all the same.
                g.target_app.iter().chain(g.frontmost_app.iter()).take(if g.mode == "drive" { 2 } else { 1 }).cloned().collect::<Vec<String>>(),
                g.held_keys.clone(),
                g.latest_frame.as_ref().map(|f| f.seq),
                g.active_session.as_ref().map(|s| s.outbound_tx.clone()),
                pol,
                paused_payload,
            )
        };

        if let Some(paused) = already_escalated {
            return Ok(paused);
        }

        let verify_timeout_ms = req
            .get("verify_timeout_ms")
            .and_then(|v| v.as_u64())
            .unwrap_or(policy.verify_timeout_ms)
            .clamp(0, 15_000);

        if mode == "drive" && !drive_consent && !all_draw {
            return Err(DaemonError::Forbidden(ONLY_THE_PERSON_ALLOWS_DRIVE.to_string()));
        }

        if !has_session {
            if all_draw {
                let results: Vec<String> = lines.iter().map(|l| format!("{l} (ok)")).collect();
                return Ok(Value::Array(
                    results.into_iter().map(Value::String).collect(),
                ));
            }
            return Err(DaemonError::BadRequest(
                "xDive is not open on this computer, so nothing can be clicked or typed. Ask the person to open it, then try again.".to_string(),
            ));
        }

        let tx = tx_opt.unwrap();
        let mut only_planned = "only planned: xDive is in Preview, so nothing was clicked or typed".to_string();
        if let Ok(g) = self.inner.lock() {
            if held_by_the_person(&g.picked_mode).is_some() {
                only_planned = format!("{only_planned}. {HOW_THE_PERSON_ENDS_IT}");
                if !all_draw {
                    g.tell_the_person();
                }
            }
        }
        let resolver_policy = load_target_resolver_policy();
        let ladder_cfg = load_ladder_config();
        let ladder_res = resolve_ladder(
            &ladder_cfg,
            &lines.join("; "),
            apps.first().map(String::as_str),
            req.get("domain").and_then(|v| v.as_str()),
            None,
            &[],
        );
        let allow_raw_coords = req
            .get("allow_raw_coords")
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
            || req
                .get("screen_fallback_authorized")
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
            || ladder_res.used_fallback_to_screen;

        let mut results: Vec<String> = Vec::with_capacity(lines.len());
        let mut attempts: Vec<AttemptReceipt> = Vec::new();
        let mut fallback_reasons: Vec<Value> = Vec::new();
        let mut last_verified: Option<bool> = None;
        let mut last_landed: bool = true;
        let mut last_via: String = "os_ax".to_string();
        let mut last_matched_text: Option<String> = None;
        let mut last_verify_ms: Option<f64> = None;
        let mut all_ok = true;

        for (idx, line) in lines.iter().enumerate() {
            let is_last_line = idx + 1 == lines.len();
            let step_expected_text = if is_last_line {
                expected_text.as_deref()
            } else {
                None
            };
            let step_expected_role = if is_last_line {
                expected_role.as_deref()
            } else {
                None
            };
            let Some(plain) = &plain[idx] else {
                all_ok = false;
                last_landed = false;
                results.push(format!("{line} (error: {})", line::NOT_A_LINE));
                continue;
            };
            if let Some(said) = plain.strip_prefix("say ").map(line::unquoted) {
                let env = make_rpc_envelope("say", session_id.as_deref(), json!({ "text": said }));
                let _ = tx.send(env);
                results.push(format!("{line} (ok)"));
                continue;
            }

            let stale_retries_allowed = resolver_policy.stale_target_retry_limit;
            let mut stale_attempt = 0u32;
            let mut active_line = plain.clone();
            // The app didn't send the key: it would press a button, and that is judged first.
            let mut held_back: Option<HeldKey> = None;
            let mut looks = 0;

            'stale_loop: loop {
                let mut resolved_handle: Option<(String, u32)> = None;
                let mut resolved_action_name: Option<String> = None;
                let mut resolved_element_meta: Option<Value> = None;
                let mut resolved_via: Option<String> = None;
                let mut semantic_query_for_retry: Option<String> = None;
                let mut semantic_verb_for_retry: Option<(String, Option<String>)> = None;

                if !line::is_harmless(&active_line) {
                    let tokens = parse_target_refs(&active_line, &resolver_policy);
                    if let Some(tok) = tokens.into_iter().next() {
                        let verb = active_line
                            .split_whitespace()
                            .next()
                            .unwrap_or("click")
                            .to_string();
                        let tail_str = active_line[tok.end..].trim();
                        let tail_opt = if tail_str.is_empty() {
                            None
                        } else {
                            Some(tail_str.to_string())
                        };
                        let resolved_opt = match tok.kind {
                            TargetRefKind::Semantic(q) => {
                                semantic_query_for_retry = Some(q.clone());
                                semantic_verb_for_retry = Some((verb.clone(), tail_opt.clone()));
                                let (store_snap, frame_snap) = {
                                    let g = self.inner.lock().map_err(|_| {
                                        DaemonError::Internal("computer_rpc lock poisoned".to_string())
                                    })?;
                                    (g.element_store.clone(), g.latest_frame.clone())
                                };
                                // Mutex released before invoking ResolverPipeline::find (may perform network I/O).
                                let backend = self.build_live_backend(state, frame_snap);
                                let res = ResolverPipeline::find(
                                    &q,
                                    String::new(),
                                    &store_snap,
                                    &resolver_policy,
                                    &backend,
                                );
                                match res {
                                    Ok(t) => {
                                        let stored = self.alloc_and_record_ref(t);
                                        attempts.extend(stored.attempts.clone());
                                        Ok(stored)
                                    }
                                    Err((err, att)) => {
                                        attempts.extend(att);
                                        Err(err)
                                    }
                                }
                            }
                            TargetRefKind::SessionRef(ref_id) => {
                                let g = self.inner.lock().map_err(|_| {
                                    DaemonError::Internal("computer_rpc lock poisoned".to_string())
                                })?;
                                g.resolved_refs
                                    .get(&ref_id)
                                    .cloned()
                                    .ok_or_else(|| format!("stale_target: unknown ref @{ref_id}"))
                            }
                            TargetRefKind::TableRow { table_id, n } => {
                                let g = self.inner.lock().map_err(|_| {
                                    DaemonError::Internal("computer_rpc lock poisoned".to_string())
                                })?;
                                let tid = table_id
                                    .or_else(|| g.element_store.latest_table_id().map(String::from));
                                if let Some(tid) = tid {
                                    match g.element_store.check_handle_staleness(&tid, n) {
                                        Ok(el) => {
                                            let (cx, cy) = el.center();
                                            Ok(ResolvedTarget {
                                                ref_id: format!("#{tid}:{n}"),
                                                target_query: tok.raw.clone(),
                                                x: cx,
                                                y: cy,
                                                w: el.w,
                                                h: el.h,
                                                label: el.display_name().to_string(),
                                                role: el.role.clone(),
                                                via: "ax_direct".to_string(),
                                                table_id: Some(tid),
                                                element_n: Some(n),
                                                layer: el.layer.clone(),
                                                score: 1.0,
                                                frame_seq: g.element_store.latest_frame_seq(),
                                                resolve_ms: 0.0,
                                                attempts: Vec::new(),
                                            })
                                        }
                                        Err(e) => Err(e),
                                    }
                                } else {
                                    Err("stale_target: no active AX table".to_string())
                                }
                            }
                        };

                        match resolved_opt {
                            Ok(tgt) => {
                                resolved_via = Some(tgt.via.clone());
                                resolved_element_meta = Some(json!({
                                    "role": tgt.role,
                                    "name": tgt.label,
                                    "layer": tgt.layer,
                                    "table_id": tgt.table_id,
                                    "n": tgt.element_n,
                                }));
                                if resolver_policy.preserve_ax_handle {
                                    if let (Some(tid), Some(n)) = (tgt.table_id.clone(), tgt.element_n) {
                                        let (wire_line, sem_action) = format_element_action_line(
                                            &verb,
                                            n,
                                            tail_opt.as_deref(),
                                        );
                                        active_line = wire_line;
                                        resolved_action_name = Some(sem_action);
                                        resolved_handle = Some((tid, n));
                                    } else {
                                        active_line = format!("{verb} {} {}", tgt.x, tgt.y);
                                    }
                                } else {
                                    active_line = format!("{verb} {} {}", tgt.x, tgt.y);
                                }
                            }
                            Err(err) => {
                                all_ok = false;
                                last_landed = false;
                                results.push(format!("{line} (error: {err})"));
                                if !line::is_harmless(plain) {
                                    if let Some(esc) = self.record_actor_strike_at(
                                        &actor_id,
                                        line,
                                        step_expected_text,
                                        step_expected_role,
                                        Some(false),
                                        None,
                                        &err,
                                        step_started_at_ms,
                                        now_epoch_ms(),
                                        &results,
                                    ) {
                                        return Ok(esc);
                                    }
                                }
                                break 'stale_loop;
                            }
                        }
                    } else {
                        let g_refs = self
                            .inner
                            .lock()
                            .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
                        if let Err(err) = check_raw_coord_guardrail(
                            &active_line,
                            &g_refs.resolved_refs,
                            allow_raw_coords,
                            &resolver_policy,
                        ) {
                            drop(g_refs);
                            return Err(DaemonError::BadRequest(err));
                        }
                    }
                }

                let seq_num = NEXT_CMD_SEQ.fetch_add(1, Ordering::Relaxed);
                let cmd_id = format!("c_{seq_num:012}");

                if !line::is_harmless(&active_line) {
                    let (mut cmd_input, target_pt) = parse_act_command_input(&active_line);
                    if let Some(ref meta) = resolved_element_meta {
                        cmd_input["element"] = meta.clone();
                        cmd_input["has_element"] = json!(resolved_handle.is_some());
                    }
                    let mut started_data = json!({ "cmd_id": cmd_id });
                    let clicked_at = target_pt
                        .as_ref()
                        .and_then(|t| Some((t["x"].as_f64()?, t["y"].as_f64()?)));
                    if let Some(t) = target_pt {
                        started_data["target"] = t;
                    }
                    if let Some(fs) = frame_seq {
                        started_data["frame_seq"] = json!(fs);
                    }
                    if let Some(ref a) = resolved_action_name {
                        started_data["action"] = json!(a);
                    }
                    let _ = tx.send(make_rpc_envelope(
                        "computer.safety.started",
                        session_id.as_deref(),
                        started_data,
                    ));

                    // The gate judges a press by the thing it lands on, so it is told what that is, as the app names it. The
                    // app presses a thing from its list only while it is still what the list says.
                    let verb = cmd_input["verb"].as_str().unwrap_or("").to_string();
                    let place = clicked_at.filter(|_| ["click", "double", "right_click"].contains(&verb.as_str()));
                    let ask_the_gate = |thing: Option<&AxElementRecord>| {
                        let known = thing.map(|el| el.to_safe_json(&resolver_policy.redact_secure_roles));
                        let mut gate_cmd = cmd_input.clone();
                        let action = resolved_action_name.as_deref().or(held_back.as_ref().map(|_| "el_press"));
                        if let (Some(action), Some(known)) = (action, &known) {
                            gate_cmd["verb"] = json!(action);
                            gate_cmd["element"] = known.clone();
                        }
                        state.evaluate_action_gate(&json!({
                            "cmd": gate_cmd,
                            "targets": known.iter().collect::<Vec<_>>(),
                            "platform": "macos",
                            "mode": "mutating",
                            "confirmations": confirmations,
                            "held": held_keys,
                            "app": apps.first(),
                            "use_local_fallback": true,
                        }))
                    };
                    let mut lies_over_another = false;
                    let goes = |el: &AxElementRecord| ask_the_gate(Some(el)).is_ok_and(|said| said["verdict"]["action"] == "allow");
                    let thing = match (&resolved_handle, place) {
                        _ if held_back.is_some() => held_back.as_ref().and_then(|key| {
                            let sends = |el: &AxElementRecord| key.in_a_field && crate::owner_rules::only_sends(el.display_name());
                            let risky = key.presses.iter().find(|el| !sends(el) && (says_nothing(el) || !goes(el)));
                            risky.or(key.presses.iter().find(|el| !sends(el))).cloned()
                        }),
                        (Some((table, n)), _) => self.inner.lock().ok().and_then(|g| g.element_store.lookup_element(table, *n).cloned()),
                        (None, Some(place)) => {
                            // Any of them can be the one in front, so the riskiest is judged.
                            let (here, is_over) = self.things_at(place);
                            lies_over_another = is_over;
                            let risky = here.iter().find(|el| !AREAS.contains(&el.role.as_str()) && (says_nothing(el) || !goes(el)));
                            risky.or(here.first()).cloned()
                        }
                        (None, None) => None,
                    };
                    // The mouse button goes down wherever the pointer is by then.
                    let holds_the_mouse = verb == "hold" && cmd_input["key"] == "mouse";
                    let is_unknown = match &thing {
                        Some(el) => says_nothing(el) || lies_over_another && ask_the_gate(Some(el)).is_ok_and(|said| said["verdict"]["action"] == "allow"),
                        None => resolved_handle.is_some() || place.is_some() || holds_the_mouse || held_back.as_ref().is_some_and(|key| key.presses.is_empty()),
                    };
                    let gate_resp = ask_the_gate(thing.as_ref())?;
                    let mut action = gate_resp
                        .get("verdict")
                        .and_then(|v| v.get("action"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("confirm")
                        .to_string();
                    let mut reason = gate_resp
                        .get("verdict")
                        .and_then(|v| v.get("reason"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    let risk = gate_resp
                        .get("verdict")
                        .and_then(|v| v.get("risk"))
                        .and_then(|v| v.as_f64());
                    let confirmation_tier = gate_resp
                        .get("confirmation_tier")
                        .and_then(|v| v.as_str())
                        .unwrap_or("standard")
                        .to_string();
                    let closes_reason = gate_resp
                        .get("closes_reason")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty());

                    let mut action_desc = json!({
                        "tool": "xdive_act",
                        "action_kind": cmd_input.get("verb").and_then(|v| v.as_str()).unwrap_or("act"),
                        "pattern": active_line,
                        "title": active_line,
                        "target": apps.first().cloned().unwrap_or_default(),
                        "modality": req.get("modality").and_then(|v| v.as_str()).unwrap_or("mcp"),
                        "now_ms": now_epoch_ms() as u64,
                    });
                    for taint_k in ["taint", "taint_sources", "speaker_verified", "speaker_similarity"] {
                        if let Some(v) = req.get(taint_k) {
                            action_desc[taint_k] = v.clone();
                        }
                    }
                    let mut taint_forced_confirm = false;
                    if let Ok(aa) = state.evaluate_auto_approve(&action_desc) {
                        let aa_reason = aa.get("reason").and_then(|v| v.as_str()).unwrap_or("");
                        if aa_reason.starts_with("taint_firewall:") {
                            // Also when it is risky anyway: with xDive's own questions off, that alone would let it through.
                            taint_forced_confirm = true;
                            if action == "allow" {
                                action = "confirm".to_string();
                                reason = aa_reason.to_string();
                            }
                        } else if action == "confirm"
                            && closes_reason.is_none()
                            && aa.get("auto_execute").and_then(|v| v.as_bool()) == Some(true)
                        {
                            action = "allow".to_string();
                            reason = aa_reason.to_string();
                        }
                    }

                    // Everything a rule can call it by: how it signs, its name, its program and who makes that.
                    let me = req.get("client").and_then(|v| v.as_str()).map(|client| state.whoami(client)).unwrap_or_default();
                    let signs = ["actor_id", "actor", "client"].iter().filter_map(|key| req.get(*key)?.as_str());
                    let known = ["name", "kind", "provider"].iter().filter_map(|key| me[*key].as_str());
                    let who = signs.chain(known).collect::<Vec<_>>().join(" ");
                    let label = match &thing {
                        Some(_) if is_unknown => "", // the name of the row around it is not its own
                        Some(el) => el.display_name(),
                        None => match held_back.as_ref().and_then(|key| key.presses.first()) {
                            Some(el) => el.display_name(),
                            None => cmd_input["element"]["name"].as_str().unwrap_or(""),
                        },
                    };
                    let rule = crate::owner_rules::check(state, &who, &apps, if held_back.is_some() { "press" } else { &verb }, label);
                    // What nobody can name, nobody can judge: it asks, unless a rule lets this AI or this app be.
                    if is_unknown && action == "allow" && !rule.as_ref().is_some_and(|(decision, _)| decision == "auto") {
                        action = "confirm".to_string();
                        reason = "xdive can't tell what is there".to_string();
                    }

                    if action == "confirm"
                        && !confirmations
                        && !taint_forced_confirm
                        && closes_reason.is_none()
                    {
                        action = "allow".to_string();
                    }

                    // The owner's own rules come last: nothing above can loosen them.
                    if let Some((decision, rule)) = rule.filter(|(decision, _)| action != "deny" && decision != "auto") {
                        action = if decision == "off" { "deny" } else { "confirm" }.to_string();
                        reason = format!("your rule: {rule}");
                    }

                    if action == "deny" {
                        let _ = tx.send(make_rpc_envelope(
                            "computer.safety.finished",
                            session_id.as_deref(),
                            json!({
                                "cmd_id": cmd_id,
                                "outcome": "block",
                                "risk": risk,
                                "reason": reason,
                            }),
                        ));
                        results.push(format!("{line} (blocked: {reason})"));
                        last_landed = false;
                        break 'stale_loop;
                    }

                    if action == "confirm" {
                        let confirm_id = format!(
                            "cfm_{:012}",
                            NEXT_CONFIRM_SEQ.fetch_add(1, Ordering::Relaxed)
                        );
                        let (cfm_tx, cfm_rx) = mpsc::channel::<Option<bool>>();
                        {
                            let mut g = self.inner.lock().map_err(|_| {
                                DaemonError::Internal("computer_rpc lock poisoned".to_string())
                            })?;
                            g.pending_confirm_waiters.insert(confirm_id.clone(), cfm_tx);
                        }
                        let into = resolved_handle.is_some() || place.is_some() || held_back.is_some();
                        let summary = question(&active_line, if held_back.is_some() { "press" } else { &verb }, cmd_input["text"].as_str(), into.then_some(label), apps.first(), &reason);
                        let _ = tx.send(make_rpc_envelope(
                            "computer.label.updated",
                            session_id.as_deref(),
                            json!({ "label": "Waiting for you" }),
                        ));
                        let _ = tx.send(make_rpc_envelope(
                            "confirm.request",
                            session_id.as_deref(),
                            json!({
                                "confirm_id": confirm_id,
                                "cmd_id": cmd_id,
                                "summary": summary,
                                "who": me["name"].as_str().or(me["kind"].as_str()),
                                "countdown_s": (confirm_timeout_ms as f64) / 1000.0,
                                "confirmation_tier": confirmation_tier,
                            }),
                        ));

                        let until = Instant::now() + Duration::from_millis(confirm_timeout_ms);
                        let answer = loop {
                            let left = until.saturating_duration_since(Instant::now());
                            match cfm_rx.recv_timeout(left.min(Duration::from_millis(250))) {
                                Err(mpsc::RecvTimeoutError::Timeout) if !left.is_zero() && !caller_is_gone() => {}
                                answer => break answer.unwrap_or(None).filter(|_| !caller_is_gone()),
                            }
                        };
                        if let Ok(mut g) = self.inner.lock() {
                            g.pending_confirm_waiters.remove(&confirm_id);
                        }
                        let _ = tx.send(make_rpc_envelope(
                            "computer.label.updated",
                            session_id.as_deref(),
                            json!({ "label": "Working" }),
                        ));
                        if answer != Some(true) {
                            let (reason, told) = match answer {
                                Some(_) => ("declined by user", "declined"),
                                None => ("nobody answered", "not done: the person was asked and did not answer. Tell them what you need, and try again when they are there"),
                            };
                            let _ = tx.send(make_rpc_envelope("confirm.withdrawn", session_id.as_deref(), json!({ "confirm_id": confirm_id })));
                            let _ = tx.send(make_rpc_envelope(
                                "computer.safety.finished",
                                session_id.as_deref(),
                                json!({
                                    "cmd_id": cmd_id,
                                    "outcome": "block",
                                    "risk": risk,
                                    "reason": reason,
                                    "withdrawn": true,
                                }),
                            ));
                            results.push(format!("{line} ({told})"));
                            last_landed = false;
                            break 'stale_loop;
                        }
                    }

                    let _ = tx.send(make_rpc_envelope(
                        "computer.safety.finished",
                        session_id.as_deref(),
                        json!({
                            "cmd_id": cmd_id,
                            "outcome": "allow",
                            "risk": risk,
                            "reason": reason,
                        }),
                    ));
                }

                let (resp_tx, resp_rx) = mpsc::channel::<Value>();
                {
                    let mut g = self
                        .inner
                        .lock()
                        .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
                    g.last_act_ts_ms = Some(now_epoch_ms());
                    g.pending_cmd_waiters.insert(cmd_id.clone(), resp_tx);
                }

                let mut item = json!({
                    "cmd_id": cmd_id,
                    "line": active_line,
                    "mode": mode,
                });
                if let Some((ref tid, n)) = resolved_handle {
                    item["element"] = json!({ "table": tid, "n": n });
                }
                if let Some(ref sem_act) = resolved_action_name {
                    item["action"] = json!(sem_act);
                }
                if let Some(ref key) = held_back {
                    item["judged"] = json!(key.cmd_id);
                }
                if let Some(fs) = frame_seq {
                    item["seq"] = json!(fs);
                    item["frame_seq"] = json!(fs);
                }
                if let Some(exp_text) = step_expected_text {
                    item["expected_text"] = Value::String(exp_text.to_string());
                    item["verify_timeout_ms"] = json!(verify_timeout_ms);
                    if let Some(exp_role) = step_expected_role {
                        item["expected_role"] = Value::String(exp_role.to_string());
                    }
                }
                let env = make_rpc_envelope(
                    "computer.commands",
                    session_id.as_deref(),
                    json!({ "cmds": [item] }),
                );
                let send_t0 = Instant::now();
                if tx.send(env).is_err() {
                    if let Ok(mut g) = self.inner.lock() {
                        g.pending_cmd_waiters.remove(&cmd_id);
                    }
                    all_ok = false;
                    last_landed = false;
                    results.push(format!("{active_line} (error: session closed)"));
                    if !line::is_harmless(&active_line) {
                        if let Some(esc) = self.record_actor_strike_at(
                            &actor_id,
                            &active_line,
                            step_expected_text,
                            step_expected_role,
                            None,
                            None,
                            "session closed",
                            step_started_at_ms,
                            now_epoch_ms(),
                            &results,
                        ) {
                            return Ok(esc);
                        }
                    }
                    break 'stale_loop;
                }

                let effective_timeout_ms = if step_expected_text.is_some() {
                    timeout_ms.saturating_add(verify_timeout_ms)
                } else {
                    timeout_ms
                };

                match resp_rx.recv_timeout(Duration::from_millis(effective_timeout_ms)) {
                    Ok(reply) => {
                        let dur_ms = send_t0.elapsed().as_secs_f64() * 1000.0;
                        let cmd_ok = reply.get("ok").and_then(|v| v.as_bool()) == Some(true);
                        let err_str = reply
                            .get("error")
                            .and_then(|v| v.as_str())
                            .unwrap_or("command failed");

                        // Judged now, and sent again. Something else may have got the keys while the person thought about it:
                        // that is judged too, and then it's enough.
                        if !cmd_ok && err_str == "needs_a_look" && looks < 2 {
                            looks += 1;
                            held_back = Some(HeldKey::read(&cmd_id, &reply["observed"]));
                            continue 'stale_loop;
                        }

                        if !cmd_ok
                            && err_str == "stale_target"
                            && stale_attempt < stale_retries_allowed
                            && semantic_query_for_retry.is_some()
                        {
                            stale_attempt += 1;
                            fallback_reasons.push(json!({
                                "rung_id": resolved_via.clone().unwrap_or_else(|| "os_ax".to_string()),
                                "reason": "stale_target_retry",
                            }));
                            attempts.push(AttemptReceipt {
                                tier_or_rung: resolved_via.clone().unwrap_or_else(|| "os_ax".to_string()),
                                structured: resolved_handle.is_some(),
                                ok: false,
                                duration_ms: dur_ms,
                                cost_usd: 0.0,
                                reason: Some("stale_target".to_string()),
                            });
                            let pre_ver = {
                                let mut g = self.inner.lock().map_err(|_| {
                                    DaemonError::Internal("computer_rpc lock poisoned".to_string())
                                })?;
                                if let Some((ref tid, _)) = resolved_handle {
                                    g.element_store.invalidate_table(tid);
                                }
                                g.element_store.table_version()
                            };
                            if let Ok(g) = self.inner.lock() {
                                let _ = self.ax_cv.wait_timeout_while(
                                    g,
                                    Duration::from_millis(resolver_policy.ax_poll_interval_ms.clamp(50, 500)),
                                    |inner| inner.element_store.table_version() == pre_ver,
                                );
                            }
                            if let (Some(q), Some((v, t))) =
                                (semantic_query_for_retry.as_ref(), semantic_verb_for_retry.as_ref())
                            {
                                active_line = if let Some(ref tail) = t {
                                    format!("{v} @\"{q}\" {tail}")
                                } else {
                                    format!("{v} @\"{q}\"")
                                };
                                continue 'stale_loop;
                            }
                        }

                        let verified = reply
                            .get("verified")
                            .or_else(|| reply.get("observed").and_then(|o| o.get("verified")))
                            .and_then(|v| v.as_bool());
                        let matched_text = reply
                            .get("matched_text")
                            .or_else(|| reply.get("observed").and_then(|o| o.get("matched_text")))
                            .and_then(|v| v.as_str())
                            .map(String::from);
                        let verify_ms = reply
                            .get("verify_ms")
                            .or_else(|| reply.get("observed").and_then(|o| o.get("verify_ms")))
                            .and_then(|v| v.as_f64());

                        if step_expected_text.is_some() {
                            last_verified = Some(verified.unwrap_or(false));
                            last_matched_text = matched_text.clone();
                            last_verify_ms = verify_ms;
                        }
                        if let Some(ref rv) = resolved_via {
                            last_via = rv.clone();
                        }

                        let rung_label = if resolved_handle.is_some() {
                            "os_ax"
                        } else {
                            "screen_pixel"
                        };

                        if cmd_ok && mode == "dry-run" && !line::touches_nothing(&active_line) {
                            all_ok = false;
                            last_landed = false;
                            attempts.push(AttemptReceipt {
                                tier_or_rung: rung_label.to_string(),
                                structured: resolved_handle.is_some(),
                                ok: false,
                                duration_ms: dur_ms,
                                cost_usd: 0.0,
                                reason: Some("only_planned".to_string()),
                            });
                            results.push(format!("{active_line} ({only_planned})"));
                        } else if cmd_ok {
                            if let Some(exp_text) = step_expected_text {
                                if verified == Some(true) {
                                    last_landed = true;
                                    attempts.push(AttemptReceipt {
                                        tier_or_rung: rung_label.to_string(),
                                        structured: resolved_handle.is_some(),
                                        ok: true,
                                        duration_ms: dur_ms,
                                        cost_usd: 0.0,
                                        reason: None,
                                    });
                                    results.push(format!("{active_line} (ok; verified)"));
                                    if policy.reset_on_verified_success && !line::is_harmless(&active_line) {
                                        self.reset_actor_escalation(&actor_id);
                                    }
                                } else {
                                    all_ok = false;
                                    last_landed = false;
                                    let reason = format!("expected_text not verified: {exp_text}");
                                    attempts.push(AttemptReceipt {
                                        tier_or_rung: rung_label.to_string(),
                                        structured: resolved_handle.is_some(),
                                        ok: false,
                                        duration_ms: dur_ms,
                                        cost_usd: 0.0,
                                        reason: Some(reason.clone()),
                                    });
                                    results.push(format!("{active_line} (unverified: {exp_text})"));
                                    if !line::is_harmless(&active_line) {
                                        if let Some(esc) = self.record_actor_strike_at(
                                            &actor_id,
                                            &active_line,
                                            Some(exp_text),
                                            step_expected_role,
                                            Some(false),
                                            matched_text.as_deref(),
                                            &reason,
                                            step_started_at_ms,
                                            now_epoch_ms(),
                                            &results,
                                        ) {
                                            return Ok(esc);
                                        }
                                    }
                                }
                            } else {
                                let explicit_landed = reply
                                    .get("landed")
                                    .and_then(|v| v.as_bool())
                                    .unwrap_or(true);
                                last_landed = explicit_landed;
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: rung_label.to_string(),
                                    structured: resolved_handle.is_some(),
                                    ok: explicit_landed,
                                    duration_ms: dur_ms,
                                    cost_usd: 0.0,
                                    reason: if explicit_landed {
                                        None
                                    } else {
                                        Some("command_ok_but_not_landed".to_string())
                                    },
                                });
                                results.push(format!("{active_line} (ok)"));
                                if policy.reset_on_verified_success && explicit_landed && !line::is_harmless(&active_line) {
                                    self.reset_actor_escalation(&actor_id);
                                }
                            }
                        } else {
                            all_ok = false;
                            last_landed = false;
                            attempts.push(AttemptReceipt {
                                tier_or_rung: rung_label.to_string(),
                                structured: resolved_handle.is_some(),
                                ok: false,
                                duration_ms: dur_ms,
                                cost_usd: 0.0,
                                reason: Some(err_str.to_string()),
                            });
                            results.push(format!("{active_line} (error: {err_str})"));
                            if !line::is_harmless(&active_line) {
                                if let Some(esc) = self.record_actor_strike_at(
                                    &actor_id,
                                    &active_line,
                                    step_expected_text,
                                    step_expected_role,
                                    verified,
                                    matched_text.as_deref(),
                                    err_str,
                                    step_started_at_ms,
                                    now_epoch_ms(),
                                    &results,
                                ) {
                                    return Ok(esc);
                                }
                            }
                        }
                    }
                    Err(_) => {
                        if let Ok(mut g) = self.inner.lock() {
                            g.pending_cmd_waiters.remove(&cmd_id);
                        }
                        all_ok = false;
                        last_landed = false;
                        attempts.push(AttemptReceipt {
                            tier_or_rung: if resolved_handle.is_some() { "os_ax" } else { "screen_pixel" }.to_string(),
                            structured: resolved_handle.is_some(),
                            ok: false,
                            duration_ms: send_t0.elapsed().as_secs_f64() * 1000.0,
                            cost_usd: 0.0,
                            reason: Some("no acknowledgement".to_string()),
                        });
                        results.push(format!("{active_line} (error: no acknowledgement)"));
                        if !line::is_harmless(&active_line) {
                            if let Some(esc) = self.record_actor_strike_at(
                                &actor_id,
                                &active_line,
                                step_expected_text,
                                step_expected_role,
                                step_expected_text.map(|_| false),
                                None,
                                "no acknowledgement",
                                step_started_at_ms,
                                now_epoch_ms(),
                                &results,
                            ) {
                                return Ok(esc);
                            }
                        }
                    }
                }
                break 'stale_loop;
            }
        }

        if detailed_response {
            let strikes = self
                .inner
                .lock()
                .ok()
                .and_then(|g| g.actor_escalations.get(&actor_id).map(|s| s.consecutive_strikes))
                .unwrap_or(0);
            let used_screen = attempts.iter().any(|a| !a.structured && a.ok);
            return Ok(json!({
                "ok": all_ok,
                "landed": all_ok && last_landed,
                "via": last_via,
                "executed_rung_id": ladder_res.selected_rung_id,
                "used_fallback_to_screen": used_screen,
                "fallback_reasons": fallback_reasons,
                "verified": last_verified,
                "matched_text": last_matched_text,
                "verify_ms": last_verify_ms,
                "evidence": {
                    "matched_text": last_matched_text,
                    "verify_ms": last_verify_ms,
                },
                "attempts": attempts,
                "escalated": false,
                "paused": false,
                "actor_id": actor_id,
                "strikes": strikes,
                "strike_limit": policy.strike_limit,
                "results": results,
            }));
        }

        Ok(Value::Array(
            results.into_iter().map(Value::String).collect(),
        ))
    }

    /// `elements`: Query live Accessibility UI elements over `/v1/session` `ax.query` (or Pattern 108 cache/delta).
    pub fn op_elements(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let timeout_ms = req
            .get("timeout_ms")
            .and_then(|v| v.as_u64())
            .unwrap_or(2000)
            .clamp(50, 15_000);
        let mode = req
            .get("mode")
            .and_then(|v| v.as_str())
            .unwrap_or("snapshot")
            .trim()
            .to_ascii_lowercase();
        let role_filter = req.get("role").and_then(|v| v.as_str()).map(String::from);
        let text_filter = req
            .get("query")
            .or_else(|| req.get("text"))
            .and_then(|v| v.as_str())
            .map(String::from);
        let redact = load_target_resolver_policy().redact_secure_roles;

        let (
            session_opt,
            cached_elements,
            table_id,
            frame_seq,
            truncated,
            delta_opt,
            target_app,
            label,
            session_id_val,
        ) = {
            let g = self
                .inner
                .lock()
                .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
            let tbl = g.element_store.latest();
            (
                g.active_session
                    .as_ref()
                    .map(|s| (s.session_id.clone(), s.outbound_tx.clone())),
                g.element_store.latest_elements_safe_json(500, &redact),
                tbl.map(|t| t.table_id.clone()),
                g.element_store.latest_frame_seq(),
                tbl.map(|t| t.truncated).unwrap_or(false),
                g.element_store.latest_delta().cloned(),
                g.target_app.clone(),
                g.label.clone(),
                g.active_session.as_ref().map(|s| s.session_id.clone()),
            )
        };

        if mode == "delta" {
            let unchanged = delta_opt.as_ref().map(|d| d.unchanged).unwrap_or(false);
            return Ok(json!({
                "ok": true,
                "mode": "delta",
                "table_id": table_id,
                "frame_seq": frame_seq,
                "truncated": truncated,
                "unchanged": unchanged,
                "delta": delta_opt,
                "source": "pattern108_store",
            }));
        }

        if let Some((session_id, tx)) = session_opt {
            let qid = format!("ax_{:012}", NEXT_QUERY_SEQ.fetch_add(1, Ordering::Relaxed));
            let (resp_tx, resp_rx) = mpsc::channel::<Value>();
            {
                let mut g = self
                    .inner
                    .lock()
                    .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
                g.pending_ax_waiters.insert(qid.clone(), resp_tx);
            }
            let mut query_data = json!({ "query_id": qid });
            if let Some(ref rf) = role_filter {
                query_data["role"] = Value::String(rf.clone());
            }
            if let Some(ref tf) = text_filter {
                query_data["query"] = Value::String(tf.clone());
            }
            if let Some(app) = req.get("app").and_then(|v| v.as_str()) {
                query_data["app"] = Value::String(app.to_string());
            }
            let env = make_rpc_envelope("ax.query", Some(&session_id), query_data);
            if tx.send(env).is_ok() {
                if let Ok(_reply) = resp_rx.recv_timeout(Duration::from_millis(timeout_ms)) {
                    let (
                        live_elems,
                        live_tid,
                        live_seq,
                        live_trunc,
                        live_target_app,
                        live_label,
                        live_session_id,
                    ) = {
                        let g = self.inner.lock().map_err(|_| {
                            DaemonError::Internal("computer_rpc lock poisoned".to_string())
                        })?;
                        let t = g.element_store.latest();
                        (
                            g.element_store.latest_elements_safe_json(500, &redact),
                            t.map(|x| x.table_id.clone()),
                            g.element_store.latest_frame_seq(),
                            t.map(|x| x.truncated).unwrap_or(false),
                            g.target_app.clone(),
                            g.label.clone(),
                            g.active_session.as_ref().map(|s| s.session_id.clone()),
                        )
                    };
                    let filtered = filter_elements(
                        live_elems,
                        role_filter.as_deref(),
                        text_filter.as_deref(),
                    );
                    let count = filtered.len();
                    return Ok(json!({
                        "ok": true,
                        "mode": "snapshot",
                        "query_id": qid,
                        "table_id": live_tid,
                        "frame_seq": live_seq,
                        "truncated": live_trunc,
                        "unchanged": false,
                        "elements": filtered,
                        "count": count,
                        "source": "live_ws",
                        "label": live_label,
                        "target_app": live_target_app,
                        "session_id": live_session_id,
                    }));
                }
            }
            if let Ok(mut g) = self.inner.lock() {
                g.pending_ax_waiters.remove(&qid);
            }
        }

        let filtered = filter_elements(
            cached_elements,
            role_filter.as_deref(),
            text_filter.as_deref(),
        );
        let count = filtered.len();
        Ok(json!({
            "ok": true,
            "mode": "snapshot",
            "table_id": table_id,
            "frame_seq": frame_seq,
            "truncated": truncated,
            "unchanged": delta_opt.as_ref().map(|d| d.unchanged).unwrap_or(false),
            "elements": filtered,
            "count": count,
            "source": "cache",
            "label": label,
            "target_app": target_app,
            "session_id": session_id_val,
        }))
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
        g.may_change_to(&mode)?;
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
            g.may_change_to(new_mode)?;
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
            let _ = tx.send(Some(false));
        }
        for (_, tx) in g.pending_ax_waiters.drain() {
            let _ = tx.send(json!({ "elements": [], "error": "cancelled" }));
        }
        g.actor_escalations.clear();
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
        g.may_look_at(app_name.as_deref().filter(|_| capture_mode == "app"))?;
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
    pub fn op_virtual_display(&self, req: &Map<String, Value>) -> Result<Value, DaemonError> {
        let action = req
            .get("action")
            .and_then(|v| v.as_str())
            .unwrap_or("attach")
            .trim()
            .to_ascii_lowercase();
        let actor_id = req
            .get("actor_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("default")
            .to_string();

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

        let (tx_opt, session_id, rx_opt, frame_seq) = {
            let mut g = self
                .inner
                .lock()
                .map_err(|_| DaemonError::Internal("computer_rpc lock poisoned".to_string()))?;
            g.may_look_at(None)?;
            let fseq = g.latest_frame.as_ref().map(|f| f.seq).unwrap_or(0);
            if action == "detach" {
                g.target_app = None;
                g.capture_mode = "screen".to_string();
                g.virtual_surfaces.remove(&actor_id);
            } else {
                let app = req
                    .get("app")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
                g.target_app = app;
                g.capture_mode = "screen".to_string();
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
                    "virtual_width": req.get("width").and_then(|v| v.as_u64()).unwrap_or(1280),
                    "virtual_height": req.get("height").and_then(|v| v.as_u64()).unwrap_or(800),
                });
                if let Some(app) = req.get("app").and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()) {
                    d["place_app_on_virtual"] = Value::String(app.trim().to_string());
                    d["create_new_window"] = Value::Bool(
                        req.get("create_new_window")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false),
                    );
                }
                d
            };
            let env = make_rpc_envelope("session.configure", session_id.as_deref(), cfg_data);
            let _ = tx.send(env);
            rx.recv_timeout(Duration::from_secs(3))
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

fn make_rpc_envelope(msg_type: &str, session_id: Option<&str>, data: Value) -> String {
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

/// What the person is asked, in their words: `Press "Delete account" in Bank`, `Type "hello" into "Notes"`. `on`: the name of
/// the thing it touches. Why it asks is told only where that is something the person knows: a rule of theirs, or that an app closes.
fn question(line: &str, verb: &str, text: Option<&str>, on: Option<&str>, app: Option<&String>, why: &str) -> String {
    let short = |words: &str| {
        let words = words.split_whitespace().collect::<Vec<_>>().join(" ");
        let cut = words.chars().take(39).collect::<String>();
        if words.chars().count() <= 40 { words } else { format!("{}…", cut.trim_end()) }
    };
    let on = on.map(|name| if name.trim().is_empty() { "something without a name".to_string() } else { format!("\"{}\"", short(name)) });
    let does = match (verb, on, text) {
        ("type", Some(field), Some(text)) => format!("Type \"{}\" into {field}", short(text)),
        ("type", None, Some(text)) => format!("Type \"{}\"", short(text)),
        ("double", Some(thing), _) => format!("Double-click {thing}"),
        ("right_click", Some(thing), _) => format!("Right-click {thing}"),
        (_, Some(thing), _) => format!("Press {thing}"),
        _ => {
            let line = short(line);
            line.chars().take(1).flat_map(char::to_uppercase).chain(line.chars().skip(1)).collect()
        }
    };
    let place = app.map(|app| format!(" in {}", short(app))).unwrap_or_default();
    let why = match why.split_once(": ") {
        Some(("your rule", _)) => format!(" ({why})"),
        Some(("quits or closes", _)) => " (quits or closes)".to_string(),
        _ => String::new(),
    };
    format!("{does}{place}{why}")
}

/// A Return or Space the app held back, because it would press a button.
struct HeldKey {
    cmd_id: String,
    /// The button that has the keys, or for a Return in a field those of its form. Empty when nobody can tell.
    presses: Vec<AxElementRecord>,
    in_a_field: bool,
}

impl HeldKey {
    fn read(cmd_id: &str, said: &Value) -> Self {
        let text = |key: &str| said[key].as_str().filter(|text| !text.is_empty());
        let one = |name: &str| {
            let el = json!({ "n": 0, "stable_key": "", "role": text("role").unwrap_or("AXButton"), "title": name, "dialog": text("dialog"),
                "enabled": true, "x": 0, "y": 0, "w": 0, "h": 0 });
            serde_json::from_value(el).ok()
        };
        let presses = said["presses"].as_str().map(|names| names.split('\u{1f}').filter_map(one).collect());
        Self { cmd_id: cmd_id.to_string(), presses: presses.unwrap_or_default(), in_a_field: said["in_a_field"] == "true" }
    }
}

/// What only holds other things. A window called "Delete account" makes nothing in it risky.
const AREAS: &[&str] = &["AXWindow", "AXWebArea", "AXToolbar", "AXTabGroup", "AXSheet", "AXDialog", "AXPopover", "AXMenu", "AXTable", "AXOutline", "AXList", "AXGroup"];

/// It does something, and nobody can tell what: a button, a link or a switch without a name of its own.
fn says_nothing(el: &AxElementRecord) -> bool {
    let names = [&el.title, &el.label, &el.placeholder, &el.help, &el.ax_id];
    ["Button", "Link", "MenuItem", "CheckBox", "Switch"].iter().any(|kind| el.role.contains(kind))
        && names.into_iter().flatten().all(|name| name.trim().is_empty())
}

fn build_step_signature(
    line: &str,
    expected_text: Option<&str>,
    expected_role: Option<&str>,
) -> String {
    let norm_line = line
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase();
    let exp_t = expected_text
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_default();
    let exp_r = expected_role
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_default();
    format!("{norm_line}|exp={exp_t}|role={exp_r}")
}

fn filter_elements(
    elements: Vec<Value>,
    role: Option<&str>,
    query: Option<&str>,
) -> Vec<Value> {
    let role_lc = role.map(|s| s.trim().to_ascii_lowercase());
    let query_lc = query.map(|s| s.trim().to_ascii_lowercase());
    elements
        .into_iter()
        .filter(|el| {
            if let Some(ref r) = role_lc {
                let er = el
                    .get("role")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if !er.contains(r) {
                    return false;
                }
            }
            if let Some(ref q) = query_lc {
                let hay = format!(
                    "{} {} {}",
                    el.get("title").and_then(|v| v.as_str()).unwrap_or(""),
                    el.get("label").and_then(|v| v.as_str()).unwrap_or(""),
                    el.get("value").and_then(|v| v.as_str()).unwrap_or(""),
                )
                .to_ascii_lowercase();
                if !hay.contains(q) {
                    return false;
                }
            }
            true
        })
        .collect()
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

fn parse_act_command_input(line: &str) -> (Value, Option<Value>) {
    let trimmed = line.trim();
    let mut parts = trimmed.splitn(2, char::is_whitespace);
    let verb = parts.next().unwrap_or("").to_ascii_lowercase();
    let rest = parts.next().unwrap_or("").trim();

    let mut keys: Vec<String> = Vec::new();
    let mut key: Option<String> = None;
    let mut text: Option<String> = None;
    let mut modifier = false;
    let mut target: Option<Value> = None;

    match verb.as_str() {
        "press" => {
            keys = line::keys(rest);
        }
        "hold" | "release" => {
            key = line::keys(rest).into_iter().next();
            modifier = matches!(key.as_deref(), Some("cmd" | "control" | "option" | "shift" | "fn"));
        }
        "type" | "el_type" => {
            // `type #7 "hello"` types hello.
            let rest = rest.strip_prefix('#').and_then(|named| named.split_once(' ')).map_or(rest, |(_, text)| text.trim());
            text = Some(line::unquoted(rest));
        }
        "click" | "double" | "right_click" | "move" | "drag" | "scroll" => {
            let nums = line::numbers(rest);
            if nums.len() >= 2 {
                target = Some(json!({ "x": nums[0], "y": nums[1], "display": 0 }));
            }
        }
        _ => {}
    }

    let cmd_input = json!({
        "verb": verb,
        "raw": trimmed,
        "keys": keys,
        "key": key,
        "text": text,
        "modifier": modifier,
        "element": Value::Null,
        "has_element": false,
    });
    (cmd_input, target)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::DaemonConfig;
    use std::sync::Arc;
    use std::thread;

    /// The app's answer when it is asked what is on the screen.
    fn tell_what_is_there(hub: &ComputerRpcHub, asked: &Value, elements: &Value) {
        if asked["type"] == "ax.query" {
            hub.resolve_ax_result(&json!({ "query_id": asked["data"]["query_id"], "elements": elements }));
        }
    }

    /// An AI whose list of tools is from before still asks. When desktops are ready this test goes.
    #[test]
    fn whoever_asks_for_a_desktop_hears_that_there_are_none_yet() {
        let state = DaemonState::new(DaemonConfig::default());
        for action in ["attach", "place_window"] {
            let answer = crate::socket::dispatch_op(&state, "virtual_display", json!({ "action": action }).as_object().unwrap(), Some("mcp_nova"), None);
            assert_eq!(answer.unwrap_err().message(), NO_DESKTOPS);
        }
    }

    #[test]
    fn resolve_surface_report_evicts_actor_on_screen_detach() {
        let hub = ComputerRpcHub::new();
        hub.resolve_surface_report(&json!({
            "actor_id": "alpha",
            "surface": "virtual_display",
            "display_id": 42,
            "width": 1280,
            "height": 800
        }));
        let st = hub.op_virtual_display(json!({"action": "status"}).as_object().unwrap()).unwrap();
        assert!(st["surfaces"].get("alpha").is_some());

        hub.resolve_surface_report(&json!({
            "actor_id": "alpha",
            "surface": "screen",
            "display_id": 1
        }));
        let st2 = hub.op_virtual_display(json!({"action": "status"}).as_object().unwrap()).unwrap();
        assert!(st2["surfaces"].get("alpha").is_none());
    }

    #[test]
    fn op_act_gates_hard_deny_and_confirm_reply_and_allows_draw() {
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = true;
        let state = Arc::new(DaemonState::new(cfg));
        let hub = state.computer_rpc();

        let (out_tx, out_rx) = mpsc::channel::<String>();
        hub.attach_session_owned("test-owner", true, out_tx);

        // 1. Hard deny on `type "sudo rm -rf /"`
        let deny_req = json!({
            "lines": ["type \"sudo rm -rf /\""],
            "confirm_timeout_ms": 300
        });
        let deny_res = hub.op_act(&state, deny_req.as_object().unwrap()).unwrap();
        let deny_line = deny_res[0].as_str().unwrap_or("");
        assert!(
            deny_line.contains("blocked:") || deny_line.contains("declined"),
            "expected blocked/declined for dangerous type, got {deny_res}"
        );
        while out_rx.try_recv().is_ok() {}

        // 2. Always-confirm shortcut `press cmd+q` approved via confirm.reply
        let state_bg = Arc::clone(&state);
        let responder = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < deadline {
                if let Ok(raw) = out_rx.recv_timeout(Duration::from_millis(50)) {
                    if let Ok(env) = serde_json::from_str::<Value>(&raw) {
                        match env.get("type").and_then(|v| v.as_str()) {
                            Some("confirm.request") => {
                                if let Some(cid) = env["data"]["confirm_id"].as_str() {
                                    state_bg.computer_rpc().resolve_confirm_reply(cid, true);
                                }
                            }
                            Some("computer.commands") => {
                                if let Some(cmd_id) = env["data"]["cmds"][0]["cmd_id"].as_str() {
                                    state_bg.computer_rpc().resolve_command_results(&json!({
                                        "results": [{ "cmd_id": cmd_id, "ok": true }]
                                    }));
                                    break;
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
        });
        let cfm_req = json!({
            "lines": ["press cmd+q"],
            "confirm_timeout_ms": 2000,
            "timeout_ms": 2000
        });
        let cfm_res = hub.op_act(&state, cfm_req.as_object().unwrap()).unwrap();
        let _ = responder.join();
        assert_eq!(cfm_res, json!(["press cmd+q (ok)"]));

        // 3. Safe draw works even offline
        hub.detach_session("test-owner");
        let draw_req = json!({ "lines": ["circle 400 300 40", "clear"] });
        let draw_res = hub.op_act(&state, draw_req.as_object().unwrap()).unwrap();
        assert_eq!(draw_res, json!(["circle 400 300 40 (ok)", "clear (ok)"]));
    }

    #[test]
    fn op_decide_validates_question_schema_strictly() {
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        let state = DaemonState::new(cfg);
        let hub = state.computer_rpc();

        let bad_kind = json!({
            "questions": [{ "name": "q1", "kind": "invalid", "instructions": "check" }]
        });
        let err = hub.op_decide(&state, bad_kind.as_object().unwrap()).unwrap_err();
        assert!(err.message().contains("unsupported question kind"));

        let bad_choice = json!({
            "questions": [{ "name": "q2", "kind": "choice", "instructions": "pick", "options": [] }]
        });
        let err2 = hub.op_decide(&state, bad_choice.as_object().unwrap()).unwrap_err();
        assert!(err2.message().contains("non-empty options"));

        let bad_score = json!({
            "questions": [{ "name": "q3", "kind": "score", "instructions": "rate", "levels": 99 }]
        });
        let err3 = hub.op_decide(&state, bad_score.as_object().unwrap()).unwrap_err();
        assert!(err3.message().contains("levels in 2..=10"));
    }

    #[test]
    fn escalation_policy_loads_open_data_json() {
        let pol = load_escalation_policy();
        assert_eq!(pol.strike_limit, 2);
        assert_eq!(pol.stall_timeout_ms, 10_000);
        assert_eq!(pol.verify_timeout_ms, 1_500);
        assert_eq!(pol.escalate_target, "coordinator");
        assert!(pol.emit_overlay_on_escalate);
    }

    #[test]
    fn op_act_verifies_expected_text_and_escalates_on_n_strikes() {
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        let state = Arc::new(DaemonState::new(cfg));
        let hub = state.computer_rpc();
        hub.sync_confirmations(false);

        let (out_tx, out_rx) = mpsc::channel::<String>();
        hub.attach_session_owned("test-esc-owner", true, out_tx);
        let there = json!([
            { "role": "AXButton", "title": "Submit", "label": "Submit order" },
            { "role": "AXStaticText", "title": "Draft", "value": "Draft" }
        ]);
        hub.resolve_ax_result(&json!({ "query_id": "seed", "elements": there }));

        // 1. Verified success forwards expected_text/expected_role and returns verified: true
        let state_ok = Arc::clone(&state);
        let seen = there.clone();
        let rx_ok = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(2);
            let mut saw_expected_text = false;
            while Instant::now() < deadline {
                if let Ok(raw) = out_rx.recv_timeout(Duration::from_millis(50)) {
                    if let Ok(env) = serde_json::from_str::<Value>(&raw) {
                        tell_what_is_there(state_ok.computer_rpc(), &env, &seen);
                        if env["type"] == "computer.commands" {
                            let cmd = &env["data"]["cmds"][0];
                            saw_expected_text = cmd["expected_text"] == "Saved"
                                && cmd["expected_role"] == "AXStaticText";
                            let cmd_id = cmd["cmd_id"].as_str().unwrap().to_string();
                            state_ok.computer_rpc().resolve_command_results(&json!({
                                "results": [{
                                    "cmd_id": cmd_id,
                                    "ok": true,
                                    "verified": true,
                                    "matched_text": "Saved cleanly",
                                    "verify_ms": 0.9
                                }]
                            }));
                            return (saw_expected_text, out_rx);
                        }
                    }
                }
            }
            (saw_expected_text, out_rx)
        });
        let ok_res = hub
            .op_act(
                &state,
                json!({
                    "actor_id": "hands-1",
                    "lines": ["click 120 220"],
                    "allow_raw_coords": true,
                    "expected_text": "Saved",
                    "expected_role": "AXStaticText",
                    "timeout_ms": 1500
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        let (saw_expected, out_rx) = rx_ok.join().unwrap();
        assert!(saw_expected, "expected_text and expected_role must be forwarded");
        assert_eq!(ok_res["ok"], true);
        assert_eq!(ok_res["verified"], true);
        assert_eq!(ok_res["matched_text"], "Saved cleanly");
        assert_eq!(ok_res["escalated"], false);

        // 2. Two consecutive unverified strikes hit strike_limit=2, pause clicks, emit computer.escalated
        let state_fail = Arc::clone(&state);
        let responder = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(3);
            let mut escalated_event: Option<Value> = None;
            let mut commands_handled = 0u32;
            while Instant::now() < deadline {
                if let Ok(raw) = out_rx.recv_timeout(Duration::from_millis(50)) {
                    if let Ok(env) = serde_json::from_str::<Value>(&raw) {
                        tell_what_is_there(state_fail.computer_rpc(), &env, &there);
                        match env["type"].as_str() {
                            Some("computer.commands") => {
                                commands_handled += 1;
                                let cmd_id = env["data"]["cmds"][0]["cmd_id"]
                                    .as_str()
                                    .unwrap()
                                    .to_string();
                                state_fail.computer_rpc().resolve_command_results(&json!({
                                    "results": [{
                                        "cmd_id": cmd_id,
                                        "ok": true,
                                        "verified": false,
                                        "matched_text": Value::Null,
                                        "verify_ms": 1.1
                                    }]
                                }));
                            }
                            Some("computer.escalated") => {
                                escalated_event = Some(env["data"].clone());
                                break;
                            }
                            _ => {}
                        }
                    }
                }
            }
            (commands_handled, escalated_event)
        });

        // Strike 1 (not escalated yet)
        let s1 = hub
            .op_act(
                &state,
                json!({
                    "actor_id": "hands-1",
                    "lines": ["click 300 400"],
                    "allow_raw_coords": true,
                    "expected_text": "Published",
                    "timeout_ms": 1500
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        assert_eq!(s1["ok"], false);
        assert_eq!(s1["verified"], false);
        assert_eq!(s1["escalated"], false);
        assert_eq!(s1["strikes"], 1);

        // Strike 2 -> escalates & pauses remaining commands in batch!
        let s2 = hub
            .op_act(
                &state,
                json!({
                    "actor_id": "hands-1",
                    "lines": ["click 300 400"],
                    "allow_raw_coords": true,
                    "expected_text": "Published",
                    "timeout_ms": 1500
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        let (cmds_handled, esc_ev) = responder.join().unwrap();
        assert_eq!(cmds_handled, 2);
        assert_eq!(s2["escalated"], true);
        assert_eq!(s2["paused"], true);
        assert_eq!(s2["escalate_target"], "coordinator");
        assert!(s2["escalation_reason"]
            .as_str()
            .unwrap_or("")
            .contains("strike_limit_reached"));
        assert_eq!(s2["last_failed_steps"].as_array().unwrap().len(), 2);
        assert_eq!(s2["ax_snapshot"].as_array().unwrap().len(), 2);
        let ev = esc_ev.expect("computer.escalated session event must be emitted");
        assert_eq!(ev["escalated"], true);
        assert_eq!(ev["actor_id"], "hands-1");

        // 3. Subsequent click while paused is blocked immediately without touching the session
        let s3 = hub
            .op_act(
                &state,
                json!({
                    "actor_id": "hands-1",
                    "lines": ["click 300 400"],
                    "timeout_ms": 500
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        assert_eq!(s3["escalated"], true);
        assert_eq!(s3["paused"], true);
    }

    #[test]
    fn escalation_triggers_on_stall_timeout_even_below_strike_limit() {
        let hub = ComputerRpcHub::new();
        let mut pol = EscalationPolicy::default();
        pol.strike_limit = 5;
        pol.stall_timeout_ms = 10_000;
        hub.set_escalation_policy(pol);

        let first = hub.record_actor_strike_at(
            "hands-stall",
            "click 10 20",
            Some("Done"),
            None,
            Some(false),
            None,
            "expected_text not verified: Done",
            Some(1_000),
            2_000,
            &[],
        );
        assert!(first.is_none());

        let stalled = hub.record_actor_strike_at(
            "hands-stall",
            "click 10 20",
            Some("Done"),
            None,
            Some(false),
            None,
            "expected_text not verified: Done",
            None,
            11_500,
            &["click 10 20 (unverified: Done)".to_string()],
        );
        let esc = stalled.expect("must escalate once elapsed_ms >= stall_timeout_ms");
        assert_eq!(esc["escalated"], true);
        assert!(esc["escalation_reason"]
            .as_str()
            .unwrap_or("")
            .contains("stall_timeout_exceeded"));
        assert_eq!(esc["last_failed_steps"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn op_act_resolves_semantic_target_emits_el_press_and_retries_once_on_stale_target() {
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        let state = Arc::new(DaemonState::new(cfg));
        let hub = state.computer_rpc();
        hub.sync_confirmations(false);

        let (out_tx, out_rx) = mpsc::channel::<String>();
        hub.attach_session_owned("test-semantic-owner", true, out_tx);
        hub.resolve_ax_result(&json!({
            "table": "e1",
            "frame_seq": 10,
            "frame": [1728, 1117],
            "elements": [
                { "n": 4, "role": "AXButton", "title": "Save Draft", "x": 400, "y": 300, "w": 100, "h": 32 }
            ]
        }));

        let state_bg = Arc::clone(&state);
        let responder = thread::spawn(move || {
            let mut seen_cmds = Vec::new();
            let deadline = Instant::now() + Duration::from_secs(3);
            while Instant::now() < deadline && seen_cmds.len() < 2 {
                if let Ok(raw) = out_rx.recv_timeout(Duration::from_millis(50)) {
                    if let Ok(env) = serde_json::from_str::<Value>(&raw) {
                        if env["type"] == "computer.commands" {
                            let cmd = env["data"]["cmds"][0].clone();
                            let cmd_id = cmd["cmd_id"].as_str().unwrap().to_string();
                            seen_cmds.push(cmd);
                            if seen_cmds.len() == 1 {
                                state_bg.computer_rpc().resolve_ax_result(&json!({
                                    "table": "e2",
                                    "frame_seq": 11,
                                    "frame": [1728, 1117],
                                    "elements": [
                                        { "n": 9, "role": "AXButton", "title": "Save Draft", "x": 420, "y": 300, "w": 100, "h": 32 }
                                    ]
                                }));
                                state_bg.computer_rpc().resolve_command_results(&json!({
                                    "results": [{ "cmd_id": cmd_id, "ok": false, "error": "stale_target" }]
                                }));
                            } else {
                                state_bg.computer_rpc().resolve_command_results(&json!({
                                    "results": [{ "cmd_id": cmd_id, "ok": true, "landed": true }]
                                }));
                            }
                        }
                    }
                }
            }
            seen_cmds
        });

        let res = hub
            .op_act(
                &state,
                json!({
                    "actor_id": "hands-sem",
                    "lines": ["click @\"Save Draft\""],
                    "detailed": true,
                    "timeout_ms": 2000
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        let cmds = responder.join().unwrap();
        assert_eq!(cmds.len(), 2, "must retry once on stale_target");
        assert_eq!(cmds[0]["line"], "press #4");
        assert_eq!(cmds[0]["action"], "el_press");
        assert_eq!(cmds[0]["element"], json!({ "table": "e1", "n": 4 }));
        assert_eq!(cmds[1]["line"], "press #9");
        assert_eq!(cmds[1]["element"], json!({ "table": "e2", "n": 9 }));
        assert_eq!(res["ok"], true);
        assert_eq!(res["landed"], true);
        assert!(!res["attempts"].as_array().unwrap().is_empty());
    }

    #[test]
    fn taint_firewall_cannot_be_downgraded_when_confirmations_disabled() {
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = true;
        let state = Arc::new(DaemonState::new(cfg));
        let hub = state.computer_rpc();
        hub.sync_confirmations(false);
        let (out_tx, out_rx) = mpsc::channel::<String>();
        hub.attach_session_owned("test-taint-owner", true, out_tx);

        // Verify the native policy engine actually emits a `taint_firewall:` reason for tainted actions.
        let aa = state
            .evaluate_auto_approve(&json!({
                "action_kind": "press",
                "pattern": "press return",
                "title": "press return",
                "taint_sources": ["untrusted_web"],
                "modality": "mcp",
                "now_ms": now_epoch_ms() as u64,
            }))
            .unwrap();
        let aa_reason = aa.get("reason").and_then(|v| v.as_str()).unwrap_or("");
        eprintln!("[taint_test] evaluate_auto_approve={aa}");
        assert!(
            aa_reason.starts_with("taint_firewall:"),
            "expected taint_firewall: reason from native policy engine, got {aa}"
        );

        // Responder denies confirm.request (proving confirm WAS requested despite confirmations=false!)
        let saw_confirm = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let saw_bg = Arc::clone(&saw_confirm);
        let state_bg = Arc::clone(&state);
        let responder = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < deadline {
                if let Ok(raw) = out_rx.recv_timeout(Duration::from_millis(40)) {
                    if let Ok(env) = serde_json::from_str::<Value>(&raw) {
                        if env["type"] == "confirm.request" {
                            saw_bg.store(true, Ordering::Release);
                            let cid = env["data"]["confirm_id"].as_str().unwrap().to_string();
                            state_bg.computer_rpc().resolve_confirm_reply(&cid, false);
                            break;
                        }
                    }
                }
            }
        });

        let res = hub
            .op_act(
                &state,
                json!({
                    "actor_id": "hands-taint",
                    "lines": ["press return"],
                    "taint_sources": ["untrusted_web"],
                    "confirm_timeout_ms": 1500
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        responder.join().unwrap();
        assert!(
            saw_confirm.load(Ordering::Acquire),
            "taint_firewall MUST force confirm.request even when confirmations=false"
        );
        let arr = res.as_array().unwrap();
        assert!(arr[0].as_str().unwrap().contains("declined"), "got {res}");
    }

    #[test]
    fn the_owners_rules_block_an_app_and_ask_before_a_purchase() {
        let dir = std::env::temp_dir().join(format!("xdive-act-rules-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join(crate::owner_rules::RULES_FILE),
            r#"{"rules":[
                {"actor_scope":"*","tool_id":"Terminal","label":"No Terminal","decision":"off"},
                {"actor_scope":"*","tool_id":"payments","label":"Purchases","decision":"ask"}]}"#,
        )
        .unwrap();
        let state = Arc::new(DaemonState::new(DaemonConfig {
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            ..DaemonConfig::default()
        }));
        let hub = state.computer_rpc();
        // The owner turned off xdive's own questions; their rules still count.
        hub.sync_confirmations(false);
        let (out_tx, out_rx) = mpsc::channel::<String>();
        hub.attach_session_owned("test-rules", true, out_tx);

        // Declines every question, lets every command through, and lists what reached the app.
        let state_bg = Arc::clone(&state);
        let app = thread::spawn(move || {
            let mut seen = Vec::new();
            while let Ok(raw) = out_rx.recv_timeout(Duration::from_millis(1500)) {
                let env: Value = serde_json::from_str(&raw).unwrap();
                match env["type"].as_str() {
                    Some("confirm.request") => {
                        seen.push("asked".to_string());
                        let id = env["data"]["confirm_id"].as_str().unwrap();
                        state_bg.computer_rpc().resolve_confirm_reply(id, false);
                    }
                    Some("computer.commands") => {
                        seen.push("done".to_string());
                        let id = env["data"]["cmds"][0]["cmd_id"].as_str().unwrap();
                        state_bg
                            .computer_rpc()
                            .resolve_command_results(&json!({ "results": [{ "cmd_id": id, "ok": true }] }));
                    }
                    _ => {}
                }
            }
            seen
        });
        let act = |line: &str| {
            let req = json!({ "client": "claude-code", "lines": [line], "confirm_timeout_ms": 1000, "timeout_ms": 1000 });
            hub.op_act(&state, req.as_object().unwrap()).unwrap()[0].as_str().unwrap().to_string()
        };

        hub.sync_session_config(Some("drive"), Some("Terminal"), Some(true));
        assert_eq!(act("type \"ls\""), "type \"ls\" (blocked: your rule: No Terminal)");

        hub.sync_session_config(Some("drive"), Some("Safari"), Some(true));
        hub.resolve_ax_result(&json!({
            "table": "shop", "seq": 1,
            "elements": [
                { "n": 1, "role": "AXButton", "title": "Buy now", "x": 100, "y": 100, "w": 80, "h": 30 },
                { "n": 2, "role": "AXButton", "title": "Details", "x": 100, "y": 200, "w": 80, "h": 30 }
            ]
        }));
        assert_eq!(act("press #1"), "press #1 (declined)");
        assert_eq!(act("press #2"), "press #2 (ok)");

        assert_eq!(app.join().unwrap(), ["asked", "done"]);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// An app with a few things in it. It answers what is on the screen, says no to every question, and does what it is told.
    fn bank(state: &Arc<DaemonState>) -> thread::JoinHandle<Vec<String>> {
        an_app_with(state, json!([
            { "n": 1, "role": "AXButton", "title": "Delete account", "x": 100, "y": 100, "w": 120, "h": 30 },
            { "n": 2, "role": "AXButton", "title": "Next", "x": 100, "y": 200, "w": 80, "h": 30 },
            { "n": 3, "role": "AXTextField", "label": "Notes", "x": 100, "y": 300, "w": 200, "h": 30 },
            { "n": 4, "role": "AXButton", "ancestor": "Anna", "x": 300, "y": 400, "w": 30, "h": 30 },
            { "n": 5, "role": "AXRow", "title": "Anna", "x": 100, "y": 400, "w": 240, "h": 30 },
            { "n": 6, "role": "AXStaticText", "value": "Next", "x": 110, "y": 205, "w": 40, "h": 20 }
        ]))
    }

    fn an_app_with(state: &Arc<DaemonState>, there: Value) -> thread::JoinHandle<Vec<String>> {
        let (tell, told) = mpsc::channel::<String>();
        state.computer_rpc().attach_session_owned("bank", true, tell);
        state.computer_rpc().resolve_ax_result(&json!({ "table": "e1", "elements": there }));
        let state = Arc::clone(state);
        thread::spawn(move || {
            let mut seen = Vec::new();
            while let Ok(raw) = told.recv_timeout(Duration::from_millis(1500)) {
                let env: Value = serde_json::from_str(&raw).unwrap();
                tell_what_is_there(state.computer_rpc(), &env, &there);
                match env["type"].as_str() {
                    Some("confirm.request") => {
                        seen.push(format!("{}?", env["data"]["summary"].as_str().unwrap()));
                        state.computer_rpc().resolve_confirm_reply(env["data"]["confirm_id"].as_str().unwrap(), false);
                    }
                    Some("computer.commands") => {
                        let command = &env["data"]["cmds"][0];
                        seen.push(command["line"].as_str().unwrap().to_string());
                        state.computer_rpc().resolve_command_results(&json!({ "results": [{ "cmd_id": command["cmd_id"], "ok": true }] }));
                    }
                    _ => {}
                }
            }
            seen
        })
    }

    fn act(state: &Arc<DaemonState>, line: &str) -> String {
        let ask = json!({ "client": "claude-code", "lines": [line], "allow_raw_coords": true, "confirm_timeout_ms": 1000, "timeout_ms": 1000 });
        state.computer_rpc().op_act(state, ask.as_object().unwrap()).unwrap()[0].as_str().unwrap().to_string()
    }

    /// By its name, by its number or by its place: xdive's own check knows what is about to be pressed.
    #[test]
    fn a_risky_button_asks_however_it_is_pressed_and_so_does_what_has_no_name() {
        let state = Arc::new(DaemonState::new(DaemonConfig { enable_native_engines: true, ..DaemonConfig::default() }));
        let app = bank(&state);
        for line in ["click @\"Delete account\"", "press #1", "click 130 115", "press #4", "click 315 415", "click 900 900"] {
            assert_eq!(act(&state, line), format!("{line} (declined)"));
        }
        for line in ["click @\"Next\"", "press #2", "click 130 215", "click 150 415", "type #3 \"hello\"", "press cmd+l"] {
            assert!(act(&state, line).ends_with("(ok)"), "{line}");
        }
        assert!(act(&state, "type #3 \"sudo rm -rf /\"").contains("blocked"));
        let seen = app.join().unwrap();
        assert_eq!(seen[..3], ["Press \"Delete account\"?"; 3]);
        assert_eq!(seen[3..6], ["Press something without a name?"; 3]);
        assert_eq!(seen[6..], ["press #2", "press #2", "click 130 215", "click 150 415", "type #3 \"hello\"", "press cmd+l"]);
    }

    /// Tab to a button, then Return: nobody was asked. Now the app says first what the key would press.
    #[test]
    fn a_key_that_presses_a_button_is_judged_like_a_click_on_it() {
        let pressed = |held: Vec<Value>, line: &str| {
            let state = Arc::new(DaemonState::new(DaemonConfig { enable_native_engines: true, ..DaemonConfig::default() }));
            let (tell, told) = mpsc::channel::<String>();
            state.computer_rpc().attach_session_owned("bank", true, tell);
            let app = {
                let state = Arc::clone(&state);
                thread::spawn(move || {
                    let (mut seen, mut held, mut last) = (Vec::new(), held.into_iter(), Value::Null);
                    while let Ok(raw) = told.recv_timeout(Duration::from_millis(700)) {
                        let env: Value = serde_json::from_str(&raw).unwrap();
                        if env["type"] == "confirm.request" {
                            seen.push(env["data"]["summary"].as_str().unwrap().to_string());
                            state.computer_rpc().resolve_confirm_reply(env["data"]["confirm_id"].as_str().unwrap(), true);
                        }
                        if env["type"] == "computer.commands" {
                            let cmd = &env["data"]["cmds"][0];
                            assert_eq!(cmd["judged"], last, "it says which look it was");
                            last = cmd["cmd_id"].clone();
                            let result = match held.next() {
                                Some(said) => json!({ "cmd_id": last, "ok": false, "error": "needs_a_look", "observed": said }),
                                None => json!({ "cmd_id": last, "ok": true }),
                            };
                            state.computer_rpc().resolve_command_results(&json!({ "results": [result] }));
                        }
                    }
                    seen
                })
            };
            let heard = act(&state, line);
            (heard, app.join().unwrap())
        };
        let on = |name: &str| json!({ "presses": name, "role": "AXButton" });
        let field = |names: &str| json!({ "presses": names, "in_a_field": "true" });
        let ok = |line: &str| format!("{line} (ok)");
        assert_eq!(pressed(vec![], "press return"), (ok("press return"), vec![]), "it presses no button");
        assert_eq!(pressed(vec![on("Next")], "press space"), (ok("press space"), vec![]));
        for line in ["press return", "press space", "hold return", "type \" \""] {
            assert_eq!(pressed(vec![on("Delete account")], line), (ok(line), vec!["Press \"Delete account\"".to_string()]), "{line}");
        }
        let (_, asked) = pressed(vec![on("OK").as_object().map(|o| { let mut o = o.clone(); o.insert("dialog".into(), json!("Delete “Report 12”? This cannot be undone.")); Value::Object(o) }).unwrap()], "press return");
        assert_eq!(asked, ["Press \"OK\""]);
        assert_eq!(pressed(vec![json!({})], "press return").1, ["Press something without a name"], "nobody can tell what has the keys");
        assert_eq!(pressed(vec![field("Back\u{1f}Pay now")], "press return").1, ["Press \"Pay now\" (your rule: Purchases & billing)"]);
        assert_eq!(pressed(vec![field("Attach\u{1f}Send")], "press return").1, Vec::<String>::new(), "a chat message goes out as before");
        assert_eq!(pressed(vec![field("Send money")], "press return").1.len(), 1);
        // While the person thought about it, another button got the keys: that is another question. Then it's enough.
        assert_eq!(pressed(vec![on("Delete account"), on("Pay now")], "press return").1.len(), 2);
        assert!(pressed(vec![on("Next"); 3], "press return").0.contains("needs_a_look"));
    }

    /// The list has the things of all windows of an app, and doesn't say which window is in front.
    #[test]
    fn a_click_by_its_place_asks_when_anything_that_lies_there_is_risky() {
        let window = |title: &str, x: i32| json!({ "role": "AXWindow", "title": title, "x": x, "y": 0, "w": 600, "h": 500 });
        let thing = |role: &str, name: &str, x: i32, w: i32| json!({ "role": role, "title": name, "x": x, "y": 100, "w": w, "h": 30 });
        let click = |mut there: Vec<Value>, line: &str| {
            let state = Arc::new(DaemonState::new(DaemonConfig { enable_native_engines: true, ..DaemonConfig::default() }));
            there.iter_mut().enumerate().for_each(|(at, el)| el["n"] = json!(at + 1));
            let app = an_app_with(&state, Value::Array(there));
            (act(&state, line).replacen(line, "", 1).trim().to_string(), app.join().unwrap())
        };
        // The harmless link behind it is smaller, so it was the one that was judged.
        let (said, seen) = click(vec![window("Terms", 0), thing("AXButton", "Delete account", 90, 200), window("News", 50), thing("AXLink", "More", 100, 40)], "click 110 115");
        assert_eq!((said.as_str(), seen), ("(declined)", vec!["Press \"Delete account\"?".to_string()]));
        // What lies in front isn't in the list at all, and two windows are there.
        let (said, seen) = click(vec![window("Terms", 0), window("News", 50), thing("AXLink", "More", 100, 40)], "click 110 115");
        assert_eq!((said.as_str(), seen), ("(declined)", vec!["Press something without a name?".to_string()]));
        // One window, or a place that only one of them has: as before.
        for there in [vec![window("Delete account", 0), thing("AXLink", "More", 100, 40)], vec![window("Terms", 0), window("News", 700), thing("AXLink", "More", 100, 40)]] {
            assert_eq!(click(there, "click 110 115"), ("(ok)".to_string(), vec!["click 110 115".to_string()]));
        }
        // By its name, only that thing counts.
        let (said, _) = click(vec![window("Terms", 0), thing("AXButton", "Delete account", 90, 200), window("News", 50), thing("AXLink", "More", 100, 40)], "click @\"More\"");
        assert_eq!(said, "press #4 (ok)");
    }

    /// The app takes more spellings than one. None of them gets past the check.
    #[test]
    fn another_spelling_is_judged_the_same() {
        let state = Arc::new(DaemonState::new(DaemonConfig { enable_native_engines: true, ..DaemonConfig::default() }));
        let app = bank(&state);
        for line in ["click(130, 115)", "- dblclick 130 115", "hotkey cmd+q", "press(win+q)", "hold mouse"] {
            assert_eq!(act(&state, line), format!("{line} (declined)"));
        }
        for line in ["write \"sudo rm -rf /\"", "1. type 'sudo rm -rf /'"] {
            assert!(act(&state, line).contains("(blocked: "), "{line}");
        }
        assert!(act(&state, "sudo rm -rf /").contains("(error: "));
        assert!(act(&state, "tap 130 215").ends_with("(ok)"));
        assert_eq!(app.join().unwrap(), [
            "Press \"Delete account\"?", "Double-click \"Delete account\"?", "Press cmd+q (quits or closes)?",
            "Press win+q (quits or closes)?", "Hold mouse?", "click 130 215",
        ]);
    }

    #[test]
    fn the_person_is_asked_in_their_own_words() {
        let mail = "Mail".to_string();
        let ask = |line: &str, text, on, why| {
            let verb = line.split(' ').next().unwrap();
            question(line, verb, text, on, Some(&mail), why)
        };
        assert_eq!(ask("press #7", None, Some("Send"), "risk 1.00 >= 0.6"), "Press \"Send\" in Mail");
        assert_eq!(ask("type #3 \"hi\"", Some("hi"), Some("Subject"), ""), "Type \"hi\" into \"Subject\" in Mail");
        assert_eq!(ask("press cmd+q", None, None, "quits or closes: cmd+q"), "Press cmd+q in Mail (quits or closes)");
        assert_eq!(ask("right_click 5 5", None, Some(""), "your rule: No mail"), "Right-click something without a name in Mail (your rule: No mail)");
        let long = "word ".repeat(30);
        assert!(ask("type \"…\"", Some(&long), None, "").chars().count() < 70);
    }

    /// A rule is about the app an AI works in. In the background that need not be the one in front.
    #[test]
    fn a_rule_holds_for_the_app_that_is_worked_in() {
        let dir = std::env::temp_dir().join(format!("xdive-act-apps-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let rules = r#"{"rules":[{"tool_id":"Bank","label":"No Bank","decision":"off"},{"tool_id":"Games","label":"Games","decision":"auto"}]}"#;
        std::fs::write(dir.join(crate::owner_rules::RULES_FILE), rules).unwrap();
        let state = Arc::new(DaemonState::new(DaemonConfig {
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines: true,
            ..DaemonConfig::default()
        }));
        let app = bank(&state);
        let hub = state.computer_rpc();
        let works_in = |mode: &str, app: &str, front: &str| {
            hub.sync_session_config(Some(mode), Some(app), Some(true));
            hub.sync_client_state(Some(front), None);
        };
        works_in("background", "Bank", "Safari");
        assert_eq!(act(&state, "press #2"), "press #2 (blocked: your rule: No Bank)");
        works_in("background", "Safari", "Bank");
        assert_eq!(act(&state, "press #2"), "press #2 (ok)");
        works_in("drive", "Safari", "Bank");
        assert_eq!(act(&state, "type \"hi\""), "type \"hi\" (blocked: your rule: No Bank)", "typing goes to the app in front");
        // An app that may do as it likes is not asked about what has no name. What is risky still asks.
        works_in("background", "Games", "Safari");
        assert_eq!(act(&state, "press #4"), "press #4 (ok)");
        assert_eq!(act(&state, "press #1"), "press #1 (declined)");
        assert_eq!(app.join().unwrap(), ["press #2", "press #4", "Press \"Delete account\" in Games?"]);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// "Claude: off" is about Claude, however it is connected, and about nobody else.
    #[test]
    fn a_rule_for_one_ai_holds_for_that_ai() {
        let dir = std::env::temp_dir().join(format!("xdive-act-who-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let rules = r#"{"rules":[{"actor_scope":"Claude","tool_id":"*","label":"Not Claude","decision":"off"}]}"#;
        std::fs::write(dir.join(crate::owner_rules::RULES_FILE), rules).unwrap();
        let state = Arc::new(DaemonState::new(DaemonConfig {
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines: true,
            ..DaemonConfig::default()
        }));
        let app = bank(&state);
        let act = |client: &str, kind: &str| {
            state.touch_client(client, Some(kind), None);
            let ask = json!({ "lines": ["press #2"], "allow_raw_coords": true, "timeout_ms": 1000 });
            crate::socket::dispatch_op(&state, "act", ask.as_object().unwrap(), Some(client), Some(kind)).unwrap()
        };
        assert_eq!(act("mcp_rust_1", "claude-code"), json!(["press #2 (blocked: your rule: Not Claude)"]));
        assert_eq!(act("mcp_rust_2", "codex"), json!(["press #2 (ok)"]));
        assert_eq!(app.join().unwrap(), ["press #2"]);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn op_check_diffs_previous_frame_against_current_frame() {
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        let state = Arc::new(DaemonState::new(cfg));
        let hub = state.computer_rpc();
        // Record two genuinely different frames; op_check must NOT compare latest frame to itself.
        hub.record_jpeg_frame(1, vec![0x11u8; 64]);
        hub.record_jpeg_frame(2, vec![0xEEu8; 64]);
        let res = hub
            .op_check(
                &state,
                json!({
                    "question": "Has the screen changed?",
                    "supports_vision": false
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        assert_eq!(res["via"], "roi_xxh3_diff", "got {res}");
        assert_eq!(res["answer"], "yes", "got {res}");
        let diff_frac = res["evidence"]["frame_changed_fraction"]
            .as_f64()
            .unwrap_or(0.0);
        assert!(
            diff_frac > 0.0,
            "expected frame_changed_fraction > 0.0 when consecutive frames differ, got {res}"
        );
    }

    #[test]
    fn op_resolve_ladder_accepts_action_and_available_rungs_aliases() {
        let hub = ComputerRpcHub::new();
        let res = hub
            .op_resolve_ladder(
                json!({
                    "action": "rename 20 files",
                    "available_rungs": ["cli", "screen_pixel"]
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        let ordered = res["ordered_rungs"].as_array().unwrap();
        assert!(!ordered.is_empty(), "expected non-empty ordered_rungs: {res}");
        assert_eq!(ordered[0], "cli", "got {res}");
        assert!(
            ordered.iter().any(|r| r == "screen_pixel"),
            "expected screen_pixel in {res}"
        );
    }

    #[test]
    fn sync_session_config_reports_revocation_edge_only_and_preserves_press_on_floating_panel() {
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        let state = Arc::new(DaemonState::new(cfg));
        let hub = state.computer_rpc();
        let (out_tx, out_rx) = mpsc::channel::<String>();
        hub.attach_session_owned("bg-panel-owner", true, out_tx);

        // Background mode starts with drive_consent = false; steady-state false must NOT signal revocation.
        assert!(!hub.sync_session_config(Some("background"), Some("Skydive"), Some(false)));

        // Seed an AX element table representing a floating panel (layer=104) button `#6 Continue`.
        hub.resolve_ax_result(&json!({
            "table": "t_panel",
            "seq": 1,
            "elements": [
                {
                    "n": 6,
                    "role": "AXButton",
                    "title": "Continue",
                    "layer": "104",
                    "x": 690,
                    "y": 67,
                    "w": 50,
                    "h": 15
                }
            ]
        }));

        // Simulate steady-state client.state drive_consent=false arriving while `press #6` is in flight.
        let state_bg = Arc::clone(&state);
        let responder = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < deadline {
                if let Ok(raw) = out_rx.recv_timeout(Duration::from_millis(50)) {
                    if let Ok(env) = serde_json::from_str::<Value>(&raw) {
                        match env.get("type").and_then(|v| v.as_str()) {
                            Some("confirm.request") => {
                                if let Some(cid) = env["data"]["confirm_id"].as_str() {
                                    state_bg.computer_rpc().resolve_confirm_reply(cid, true);
                                }
                            }
                            Some("computer.commands") => {
                                let revoked = state_bg
                                    .computer_rpc()
                                    .sync_session_config(None, None, Some(false));
                                if revoked {
                                    let _ = state_bg.computer_rpc().op_cancel(&Map::new());
                                }
                                if let Some(cmd_id) = env["data"]["cmds"][0]["cmd_id"].as_str() {
                                    state_bg.computer_rpc().resolve_command_results(&json!({
                                        "results": [{ "cmd_id": cmd_id, "ok": true, "via": "ax-press" }]
                                    }));
                                    break;
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
        });

        let press_res = hub
            .op_act(
                &state,
                json!({
                    "lines": ["press #6"],
                    "confirm_timeout_ms": 2000,
                    "timeout_ms": 2000
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();
        let _ = responder.join();
        assert_eq!(press_res, json!(["press #6 (ok)"]));

        // Revoking an active drive_consent=true -> false MUST return true (real revocation edge).
        assert!(!hub.sync_session_config(Some("drive"), None, Some(true)));
        assert!(hub.sync_session_config(None, None, Some(false)));
        assert!(!hub.sync_session_config(None, None, Some(false)));
    }

    #[test]
    fn op_elements_includes_target_app_label_and_session_id_for_cache_and_live_ws() {
        let mut cfg = DaemonConfig::default();
        cfg.enable_native_engines = false;
        let state = Arc::new(DaemonState::new(cfg));
        let hub = state.computer_rpc();
        let (out_tx, out_rx) = mpsc::channel::<String>();
        hub.attach_session_owned("elem-meta-sess", true, out_tx);
        hub.sync_session_config(Some("watch"), Some("1Password"), Some(false));
        {
            let mut g = hub.inner.lock().unwrap();
            g.label = "Vault — Logins".to_string();
        }
        hub.resolve_ax_result(&json!({
            "table": "t_meta",
            "seq": 12,
            "elements": [
                { "n": 1, "role": "AXButton", "title": "Unlock", "x": 10, "y": 10, "w": 60, "h": 24 }
            ]
        }));

        // 1. Live WS path: responder immediately answers ax.query while updating target metadata.
        let hub_bg = Arc::clone(&hub);
        let responder = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < deadline {
                if let Ok(raw) = out_rx.recv_timeout(Duration::from_millis(50)) {
                    if let Ok(env) = serde_json::from_str::<Value>(&raw) {
                        if env.get("type").and_then(|v| v.as_str()) == Some("ax.query") {
                            let qid = env["data"]["query_id"].as_str().unwrap_or("");
                            hub_bg.resolve_ax_result(&json!({
                                "query_id": qid,
                                "table": "t_meta_live",
                                "seq": 13,
                                "elements": [
                                    { "n": 1, "role": "AXButton", "title": "Reveal", "x": 12, "y": 12, "w": 60, "h": 24 }
                                ]
                            }));
                            break;
                        }
                    }
                }
            }
        });
        let live_res = hub
            .op_elements(json!({ "timeout_ms": 1000 }).as_object().unwrap())
            .unwrap();
        let _ = responder.join();
        assert_eq!(live_res["source"], "live_ws");
        assert_eq!(live_res["target_app"], "1Password");
        assert_eq!(live_res["label"], "Vault — Logins");
        assert_eq!(live_res["session_id"], "elem-meta-sess");

        // 2. Cache path: active session times out / no responder attached -> falls back to cache.
        let cache_res = hub
            .op_elements(json!({ "timeout_ms": 60 }).as_object().unwrap())
            .unwrap();
        assert_eq!(cache_res["source"], "cache");
        assert_eq!(cache_res["target_app"], "1Password");
        assert_eq!(cache_res["label"], "Vault — Logins");
        assert_eq!(cache_res["session_id"], "elem-meta-sess");
    }

    #[test]
    fn an_ai_cannot_allow_itself_to_drive_the_pointer() {
        let hub = ComputerRpcHub::default();
        let ask = json!({ "mode": "drive", "drive_consent": true }).as_object().unwrap().clone();
        assert!(matches!(hub.op_mode(&ask), Err(DaemonError::Forbidden(_))), "it gave itself the person's yes");
        assert_eq!(hub.op_mode(&Map::new()).unwrap()["drive_consent"], false);
        // The person's own setting, sent by their app, still works, and an AI changing modes does not undo it.
        hub.sync_session_config(None, None, Some(true));
        assert_eq!(hub.op_mode(&ask).unwrap()["mode"], "drive");
        let back = json!({ "mode": "background" }).as_object().unwrap().clone();
        assert_eq!(hub.op_mode(&back).unwrap()["drive_consent"], true);
    }

    /// Preview and Guide are the person's word that nothing is clicked. An AI hears who can change that, and nothing changes.
    #[test]
    fn an_ai_cannot_end_the_persons_preview_or_guide() {
        for (picked, name) in [("dry-run", "Preview"), ("guide", "Guide")] {
            let (tell, told) = mpsc::channel::<String>();
            let hub = ComputerRpcHub::default();
            hub.attach_session_owned("held", true, tell);
            hub.sync_session_config(Some(picked), None, Some(true));
            for wanted in ["background", "drive"] {
                let ask = json!({ "mode": wanted, "drive_consent": true, "text": "Pay the bill" }).as_object().unwrap().clone();
                for refused in [hub.op_mode(&ask), hub.op_run_task(&ask)] {
                    let Err(DaemonError::Forbidden(why)) = refused else { panic!("{picked} became {wanted}") };
                    assert!(why.contains(name) && why.contains("General, Input mode") && why.contains("\"Keep mouse\""), "{why}");
                }
            }
            assert_eq!(hub.op_mode(&Map::new()).unwrap()["mode"], picked);
            assert_eq!(hub.op_mode(&json!({ "mode": picked }).as_object().unwrap().clone()).unwrap()["mode"], picked);
            let sent: Vec<String> = told.try_iter().collect();
            assert!(!sent.iter().any(|sent| sent.contains("session.configure") && !sent.contains(picked)), "the app was told to change: {sent:?}");
            assert_eq!(sent.iter().filter(|sent| sent.contains("mode.held")).count(), 4, "the person's app hears of each: {sent:?}");
            // The person can, at any time.
            hub.sync_session_config(Some("background"), None, None);
            assert_eq!(hub.op_mode(&json!({ "mode": "drive" }).as_object().unwrap().clone()).unwrap()["mode"], "drive");
        }
        // What an AI switched to by itself, it can also leave.
        let hub = ComputerRpcHub::default();
        for mode in ["dry-run", "background", "guide", "background"] {
            assert_eq!(hub.op_mode(&json!({ "mode": mode }).as_object().unwrap().clone()).unwrap()["mode"], mode);
        }
    }

    /// "One app" is the person's word that AIs see nothing else. An AI hears who can change that, and nothing changes.
    #[test]
    fn an_ai_cannot_see_more_than_the_one_app_the_person_picked() {
        let ask = |ask: Value| ask.as_object().unwrap().clone();
        let (tell, told) = mpsc::channel::<String>();
        let hub = ComputerRpcHub::default();
        let begins = |id: &str, capture: Option<&str>, app: Option<&str>| {
            hub.attach_session_owned(id, true, tell.clone());
            hub.sync_session_config(Some("background"), app, None);
            hub.sync_share(capture, app);
        };
        begins("one", Some("app"), Some("Notes"));
        let more = [json!({}), json!({ "app": null }), json!({ "app": "Mail" }), json!({ "app": "Notes", "capture_mode": "screen" }), json!({ "capture_mode": "screen" })];
        let screens = [json!({}), json!({ "action": "place_window", "app": "Mail" }), json!({ "action": "detach" })];
        for refused in more.iter().map(|more| hub.op_set_target(&ask(more.clone()))).chain(screens.iter().map(|screen| hub.op_virtual_display(&ask(screen.clone())))) {
            let Err(DaemonError::Forbidden(why)) = refused else { panic!("{refused:?}") };
            assert!(why.contains("only Notes") && why.contains("Settings, Privacy, Share"), "{why}");
        }
        assert!(told.try_iter().next().is_none(), "the app was told to change");
        let same = hub.op_set_target(&ask(json!({ "app": "notes" }))).unwrap();
        assert_eq!((&same["target_app"], &same["capture_mode"]), (&json!("notes"), &json!("app")));
        // They have not chosen the app yet, and an older xDive that names only the app.
        begins("none yet", Some("app"), None);
        let Err(DaemonError::Forbidden(why)) = hub.op_set_target(&ask(json!({ "app": "Mail" }))) else { panic!() };
        assert!(why.contains("has not chosen it yet"), "{why}");
        begins("older", None, Some("Notes"));
        assert!(hub.op_set_target(&Map::new()).is_err());
        // The person can, at any time. From the whole screen an AI may go to one app and back.
        begins("whole", Some("screen"), None);
        for (app, sees) in [(json!("Mail"), "app"), (json!("Notes"), "app"), (json!(null), "screen")] {
            assert_eq!(hub.op_set_target(&ask(json!({ "app": app }))).unwrap()["capture_mode"], sees);
        }
    }

    #[test]
    fn in_preview_an_ai_hears_that_nothing_was_done() {
        let state = Arc::new(DaemonState::new(DaemonConfig { enable_native_engines: true, ..DaemonConfig::default() }));
        let app = bank(&state);
        state.computer_rpc().sync_session_config(Some("dry-run"), None, None);
        for line in ["click @\"Next\"", "press return", "type \"hello\"", "open \"Notes\""] {
            let said = act(&state, line);
            assert!(said.contains("(only planned") && said.contains("General, Input mode") && !said.contains("(ok"), "{said}");
        }
        let ask = json!({ "lines": ["press return"], "detailed": true, "timeout_ms": 1000 });
        let all = state.computer_rpc().op_act(&state, ask.as_object().unwrap()).unwrap();
        if all.is_object() { assert_eq!((&all["ok"], &all["landed"]), (&json!(false), &json!(false)), "{all}"); }
        // What is only drawn or waited for is really done.
        assert_eq!(act(&state, "circle 100 100 40"), "circle 100 100 40 (ok)");
        assert_eq!(act(&state, "wait 1"), "wait 1 (ok)");
        state.computer_rpc().sync_session_config(Some("background"), None, None);
        assert!(act(&state, "click @\"Next\"").ends_with(" (ok)"));
        app.join().unwrap();
    }

    #[test]
    fn a_question_says_which_ai_asks() {
        let state = Arc::new(DaemonState::new(DaemonConfig { enable_native_engines: true, ..DaemonConfig::default() }));
        let (tell, told) = mpsc::channel::<String>();
        state.computer_rpc().attach_session_owned("who", true, tell);
        state.computer_rpc().resolve_ax_result(&json!({ "table": "e1", "elements": [
            { "n": 1, "role": "AXButton", "title": "Delete account", "x": 100, "y": 100, "w": 120, "h": 30 }] }));
        state.register_present("claude-code", &Map::new()).unwrap();
        state.rename_peer_identity("claude-code", json!({ "name": "Rosa" }).as_object().unwrap()).unwrap();
        let ask = json!({ "client": "claude-code", "lines": ["press #1"], "confirm_timeout_ms": 250, "timeout_ms": 500 });
        state.computer_rpc().op_act(&state, ask.as_object().unwrap()).unwrap();
        let asked = told.try_iter().map(|raw| serde_json::from_str::<Value>(&raw).unwrap()).find(|sent| sent["type"] == "confirm.request").unwrap();
        assert_eq!(asked["data"]["who"], "Rosa", "{asked}");
    }

    /// Nobody there is not a no, and an answer that comes afterwards presses nothing.
    #[test]
    fn an_ai_hears_that_nobody_answered() {
        for (answer, told) in [(Some(false), "press #1 (declined)"), (None, "press #1 (not done: the person was asked and did not answer.")] {
            let state = Arc::new(DaemonState::new(DaemonConfig { enable_native_engines: true, ..DaemonConfig::default() }));
            let (tell, sent) = mpsc::channel::<String>();
            state.computer_rpc().attach_session_owned("silent", true, tell);
            state.computer_rpc().resolve_ax_result(&json!({ "table": "e1", "elements": [
                { "n": 1, "role": "AXButton", "title": "Delete account", "x": 100, "y": 100, "w": 120, "h": 30 }] }));
            let app = Arc::clone(&state);
            let person = thread::spawn(move || {
                let mut pressed = 0;
                while let Ok(raw) = sent.recv_timeout(Duration::from_secs(1)) {
                    let env: Value = serde_json::from_str(&raw).unwrap();
                    pressed += usize::from(env["type"] == "computer.commands");
                    if env["type"] == "confirm.request" {
                        let id = env["data"]["confirm_id"].as_str().unwrap();
                        assert!(app.computer_rpc().resolve_confirm_reply(id, answer));
                        assert!(!app.computer_rpc().resolve_confirm_reply(id, true), "too late");
                    }
                }
                pressed
            });
            let ask = json!({ "client": "claude-code", "lines": ["press #1"], "confirm_timeout_ms": 5000, "timeout_ms": 500 });
            let said = state.computer_rpc().op_act(&state, ask.as_object().unwrap()).unwrap();
            assert!(said[0].as_str().unwrap().starts_with(told), "{said}");
            assert_eq!(person.join().unwrap(), 0);
        }
    }

    /// Allow comes after the AI hung up: nothing is pressed, and the question goes away.
    #[test]
    fn a_yes_presses_nothing_once_its_ai_is_gone() {
        for stays in [true, false] {
            let state = Arc::new(DaemonState::new(DaemonConfig { enable_native_engines: true, ..DaemonConfig::default() }));
            let (tell, told) = mpsc::channel::<String>();
            state.computer_rpc().attach_session_owned("gone", true, tell);
            state.computer_rpc().resolve_ax_result(&json!({ "table": "e1", "elements": [
                { "n": 1, "role": "AXButton", "title": "Delete account", "x": 100, "y": 100, "w": 120, "h": 30 }] }));
            let (ai, here) = std::os::unix::net::UnixStream::pair().unwrap();
            let app = Arc::clone(&state);
            let person = thread::spawn(move || {
                let mut ai = Some(ai);
                let mut seen = Vec::new();
                while let Ok(raw) = told.recv_timeout(Duration::from_millis(1500)) {
                    let sent: Value = serde_json::from_str(&raw).unwrap();
                    let kind = sent["type"].as_str().unwrap().to_string();
                    if kind == "confirm.request" {
                        if !stays {
                            ai.take();
                        }
                        app.computer_rpc().resolve_confirm_reply(sent["data"]["confirm_id"].as_str().unwrap(), true);
                    } else if kind == "computer.commands" {
                        app.computer_rpc().resolve_command_results(&json!({ "results": [{ "cmd_id": sent["data"]["cmds"][0]["cmd_id"], "ok": true }] }));
                    }
                    seen.push(kind);
                }
                seen
            });
            let ask = json!({ "client": "claude-code", "lines": ["press #1"], "confirm_timeout_ms": 5000, "timeout_ms": 1000 });
            let said = answering(&here, || state.computer_rpc().op_act(&state, ask.as_object().unwrap())).unwrap()[0].as_str().unwrap().to_string();
            let seen = person.join().unwrap();
            assert_eq!(seen.iter().any(|kind| kind == "computer.commands"), stays, "{said} {seen:?}");
            assert_eq!(seen.iter().any(|kind| kind == "confirm.withdrawn"), !stays, "{seen:?}");
        }
    }

    /// Words from somewhere untrusted ask, whatever is off or missing: a harmless step, a risky one, and while the compiled
    /// rules are gone because new ones are being saved.
    #[test]
    fn untrusted_words_always_ask() {
        let state = Arc::new(DaemonState::new(DaemonConfig { enable_native_engines: true, ..DaemonConfig::default() }));
        let (tx, rx) = mpsc::channel::<String>();
        state.computer_rpc().attach_session_owned("untrusted-words", true, tx);
        state.computer_rpc().sync_confirmations(false);
        let app = Arc::clone(&state);
        let asked = thread::spawn(move || {
            let mut asked = 0;
            while let Ok(raw) = rx.recv_timeout(Duration::from_secs(20)) {
                let said: Value = serde_json::from_str(&raw).unwrap();
                let data = &said["data"];
                if said["type"] == "confirm.request" {
                    asked += 1;
                    app.computer_rpc().resolve_confirm_reply(data["confirm_id"].as_str().unwrap(), false);
                } else if said["type"] == "ax.query" {
                    app.computer_rpc().resolve_ax_result(&json!({ "query_id": data["query_id"], "elements": [] }));
                } else if said["type"] == "computer.commands" {
                    panic!("it was done without asking: {said}");
                } else if data == "done" {
                    break;
                }
            }
            asked
        });
        let step = |line: &str| {
            let ask = json!({ "lines": [line], "taint_sources": ["untrusted_web"], "allow_raw_coords": true, "confirm_timeout_ms": 5000, "timeout_ms": 1000 });
            let did = state.computer_rpc().op_act(&state, ask.as_object().unwrap()).unwrap();
            assert!(did.to_string().contains("(declined)"), "{line}: {did}");
        };
        step("press return");
        step("press cmd+delete");
        for known in state.policy_op(&json!({ "op": "list" })).unwrap()["policy_ids"].as_array().unwrap() {
            state.policy_op(&json!({ "op": "drop", "policy_id": known })).unwrap();
        }
        step("press return");
        state.computer_rpc().inner.lock().unwrap().active_session.as_ref().unwrap().outbound_tx.send(json!({ "data": "done" }).to_string()).unwrap();
        assert_eq!(asked.join().unwrap(), 3);
    }

    #[test]
    fn without_the_engine_untrusted_words_are_judged_as_such() {
        let state = DaemonState::new(DaemonConfig { enable_native_engines: false, ..DaemonConfig::default() });
        let why = |action: Value| state.evaluate_auto_approve(&action).unwrap()["reason"].as_str().unwrap().to_string();
        assert!(why(json!({ "pattern": "press return", "taint_sources": ["untrusted_web"] })).starts_with("taint_firewall:"));
        assert!(why(json!({ "pattern": "press return", "taint": "untrusted_data" })).starts_with("taint_firewall:"));
        assert_eq!(why(json!({ "pattern": "press return", "taint_sources": [] })), "native_policy_engine_unavailable");
    }
}
