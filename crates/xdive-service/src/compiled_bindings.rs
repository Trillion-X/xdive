//! Saved direct-plane preferences and the service-owned, volatile lease table.

use crate::state::{ServiceError, ServiceState};
use crate::voice::clause_fsm::TurnCancelToken;
use crate::voice::session_ws::realtime::OmniEventReceiver;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, VecDeque};
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Condvar, Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const FILE_NAME: &str = "compiled-bindings.json";
const SCHEMA: &str = "compiled-binding.v1";
const UPDATED: &str = "compiled_bindings.updated";
static STORE: Mutex<()> = Mutex::new(());
static NEXT_TEMP: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct CompiledBindingTransfer {
    gain: f64,
    deadzone: f64,
    margin_inset: f64,
    mirror_x: bool,
    min_cutoff_hz: f64,
    beta: f64,
    fidelity: String,
    anticipate_abort_safe: bool,
    mapping_mode: String,
    acceleration: f64,
    stillness_radius_pt: f64,
    max_step_pt: f64,
}

impl Default for CompiledBindingTransfer {
    fn default() -> Self {
        Self {
            gain: 1.0,
            deadzone: 0.002,
            margin_inset: 0.14,
            mirror_x: true,
            min_cutoff_hz: 1.4,
            beta: 0.025,
            fidelity: "assisted".into(),
            anticipate_abort_safe: true,
            mapping_mode: "relative".into(),
            acceleration: 2.2,
            stillness_radius_pt: 3.5,
            max_step_pt: 140.0,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CompiledBinding {
    id: String,
    label: String,
    enabled: bool,
    source_feature: String,
    target_action: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    window_bundle_filter: Option<String>,
    transfer: CompiledBindingTransfer,
    capability_level: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct CompiledBindingsDocument {
    schema: String,
    bindings: Vec<CompiledBinding>,
}

fn starter() -> &'static CompiledBindingsDocument {
    static STARTER: OnceLock<CompiledBindingsDocument> = OnceLock::new();
    STARTER.get_or_init(|| {
        serde_json::from_str(include_str!("../read-data/compiled-bindings.json"))
            .expect("starter compiled bindings parse")
    })
}

fn load(path: &Path) -> Result<CompiledBindingsDocument, ServiceError> {
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(starter().clone()),
        Err(e) => {
            return Err(ServiceError::Internal(format!(
                "read compiled bindings: {e}"
            )))
        }
    };
    let doc: CompiledBindingsDocument = serde_json::from_slice(&bytes)
        .map_err(|e| ServiceError::Internal(format!("decode compiled bindings: {e}")))?;
    if doc.schema != SCHEMA {
        return Err(ServiceError::Internal(format!(
            "unsupported compiled bindings schema '{}': expected {SCHEMA}",
            doc.schema
        )));
    }
    Ok(doc)
}

fn save_atomic(path: &Path, doc: &CompiledBindingsDocument) -> Result<(), ServiceError> {
    let mut bytes = serde_json::to_vec_pretty(doc)
        .map_err(|e| ServiceError::Internal(format!("encode compiled bindings: {e}")))?;
    bytes.push(b'\n');
    write_atomic(path, &bytes)
        .map_err(|e| ServiceError::Internal(format!("save compiled bindings: {e}")))
}

pub(crate) fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let (temp, mut file) = loop {
        let seq = NEXT_TEMP.fetch_add(1, Ordering::Relaxed);
        let temp = path.with_extension(format!("json.tmp.{}.{seq}", std::process::id()));
        match OpenOptions::new().write(true).create_new(true).open(&temp) {
            Ok(file) => break (temp, file),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    };
    let written = file.write_all(bytes).and_then(|()| file.sync_all());
    drop(file);
    let result = written.and_then(|()| fs::rename(&temp, path));
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

fn requested_id(req: &Map<String, Value>) -> Result<&str, ServiceError> {
    req.get("id")
        .and_then(Value::as_str)
        .filter(|id| !id.trim().is_empty())
        .ok_or_else(|| ServiceError::BadRequest("a non-empty id is required".into()))
}

/// The caller holds STORE across read, write and publication so events follow commit order.
fn apply_locked(
    path: &Path,
    req: &Map<String, Value>,
) -> Result<(CompiledBindingsDocument, bool), ServiceError> {
    let action = match req.get("action") {
        Some(value) => value
            .as_str()
            .ok_or_else(|| ServiceError::BadRequest("action must be a string".into()))?,
        None => "get",
    };
    if action == "reset" {
        let doc = starter().clone();
        save_atomic(path, &doc)?;
        return Ok((doc, true));
    }

    let mut doc = load(path)?;
    let changed = match action {
        "get" => false,
        "replace" => {
            let bindings = req.get("bindings").ok_or_else(|| {
                ServiceError::BadRequest("bindings are required for replace".into())
            })?;
            let bindings = Vec::<CompiledBinding>::deserialize(bindings)
                .map_err(|err| ServiceError::BadRequest(format!("invalid bindings: {err}")))?;
            let mut ids = std::collections::HashSet::new();
            if bindings
                .iter()
                .any(|binding| binding.id.trim().is_empty() || !ids.insert(&binding.id))
            {
                return Err(ServiceError::BadRequest(
                    "binding IDs must be non-empty and unique".into(),
                ));
            }
            let changed = bindings != doc.bindings;
            doc.bindings = bindings;
            changed
        }
        "upsert" => {
            let value = req
                .get("binding")
                .ok_or_else(|| ServiceError::BadRequest("binding is required for upsert".into()))?;
            let binding = CompiledBinding::deserialize(value)
                .map_err(|e| ServiceError::BadRequest(format!("invalid binding: {e}")))?;
            if binding.id.trim().is_empty() {
                return Err(ServiceError::BadRequest(
                    "binding.id must be non-empty".into(),
                ));
            }
            match doc.bindings.iter_mut().find(|slot| slot.id == binding.id) {
                Some(slot) if *slot == binding => false,
                Some(slot) => {
                    *slot = binding;
                    true
                }
                None => {
                    doc.bindings.push(binding);
                    true
                }
            }
        }
        "set_enabled" => {
            let id = requested_id(req)?;
            let enabled = req
                .get("enabled")
                .and_then(Value::as_bool)
                .ok_or_else(|| ServiceError::BadRequest("enabled must be a boolean".into()))?;
            if let Some(binding) = doc
                .bindings
                .iter_mut()
                .find(|b| b.id == id && b.enabled != enabled)
            {
                binding.enabled = enabled;
                true
            } else {
                false
            }
        }
        "remove" => {
            let id = requested_id(req)?;
            let before = doc.bindings.len();
            doc.bindings.retain(|binding| binding.id != id);
            doc.bindings.len() != before
        }
        other => {
            return Err(ServiceError::BadRequest(format!(
                "unknown compiled_bindings action '{other}' (expected get, upsert, set_enabled, remove, replace, or reset)"
            )));
        }
    };
    if changed {
        save_atomic(path, &doc)?;
    }
    Ok((doc, changed))
}

pub fn op_compiled_bindings(
    state: &ServiceState,
    req: &Map<String, Value>,
) -> Result<Value, ServiceError> {
    let path = state
        .config()
        .auto_approve_rules_path
        .with_file_name(FILE_NAME);
    let _guard = STORE.lock().unwrap_or_else(|e| e.into_inner());
    let (doc, changed) = apply_locked(&path, req)?;
    if changed {
        let data = json!(doc);
        state.broadcast_ws(&json!({ "type": UPDATED, "data": data }));
        state.computer_rpc().tell_app(UPDATED, data);
    }
    Ok(json!({
        "ok": true,
        "changed": changed,
        "path": path.display().to_string(),
        "schema": doc.schema,
        "bindings": doc.bindings,
    }))
}

const LEASE_SCHEMA: &str = "compiled_leases.v1";
const LEASES_UPDATED: &str = "compiled_leases.updated";
const MAX_LEASE_MS: u64 = 750;

#[derive(Clone, Deserialize, Serialize)]
struct CompiledLease {
    lease_id: String,
    round: u64,
    generation: u64,
    actor: String,
    track: String,
    activity_ref: String,
    surface: String,
    grant_revision: u64,
    resource: String,
    expires_ms: u64,
    source_feature: String,
    target_action: String,
    phases: Vec<String>,
    basis: Vec<String>,
    transfer: CompiledBindingTransfer,
    window_bundle_filter: Option<String>,
    #[serde(default, skip_serializing)]
    explicit_user_control: bool,
    #[serde(skip)]
    inferred: bool,
}

impl CompiledLease {
    fn validate(&self, now_ms: u64) -> Result<(), ServiceError> {
        for (name, value) in [
            ("lease_id", self.lease_id.as_str()),
            ("actor", &self.actor),
            ("track", &self.track),
            ("activity_ref", &self.activity_ref),
            ("surface", &self.surface),
            ("resource", &self.resource),
            ("source_feature", &self.source_feature),
            ("target_action", &self.target_action),
            ("mapping_mode", &self.transfer.mapping_mode),
        ] {
            if !identifier(value) {
                return Err(lease_request(format!(
                    "{name} must be a nonempty identifier"
                )));
            }
        }
        if self
            .window_bundle_filter
            .as_deref()
            .is_some_and(|value| !identifier(value))
        {
            return Err(lease_request(
                "window_bundle_filter must be a nonempty identifier",
            ));
        }
        if self.phases.is_empty() || !self.phases.iter().all(|phase| identifier(phase)) {
            return Err(lease_request(
                "phases must name at least one permitted phase",
            ));
        }
        for (start, end) in [("down", "up"), ("begin", "end")] {
            let permits = |phase| self.phases.iter().any(|p| p == phase);
            if permits(start) != permits(end) {
                return Err(lease_request(format!(
                    "phases must balance '{start}' and '{end}'"
                )));
            }
        }
        evidence(&self.basis)?;
        validate_deadline(self.expires_ms, now_ms)
    }

    fn overlaps(&self, other: &Self) -> bool {
        self.track == other.track || self.resource == other.resource
    }
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
enum LeaseRequest {
    Get,
    Grant {
        lease: CompiledLease,
    },
    Replace {
        replaces: String,
        lease: CompiledLease,
    },
    Renew {
        round: u64,
        generation: u64,
        lease_id: String,
        expires_ms: u64,
        basis: Vec<String>,
    },
    Revoke {
        lease_id: Option<String>,
        track: Option<String>,
        resource: Option<String>,
        round: Option<u64>,
        #[serde(default)]
        all: bool,
    },
}

#[derive(Default)]
pub(crate) struct CompiledLeaseTable {
    inner: Mutex<LeaseState>,
    changed: Condvar,
    omni_changed: Condvar,
}

impl CompiledLeaseTable {
    pub(crate) fn watch_expiry(&self, state: &ServiceState, shutdown: &AtomicBool) {
        let mut table = self.inner.lock().unwrap_or_else(|err| err.into_inner());
        while !shutdown.load(Ordering::Acquire) {
            if let Ok(now_ms) = host_ms() {
                let before = table.generation;
                table.expire(now_ms);
                if table.generation != before {
                    let snapshot = table.snapshot();
                    table.publish(state, &snapshot);
                }
                if let Some(deadline) = table.leases.values().map(|lease| lease.expires_ms).min() {
                    let duration = Duration::from_millis(deadline - now_ms);
                    table = self
                        .changed
                        .wait_timeout(table, duration)
                        .unwrap_or_else(|err| err.into_inner())
                        .0;
                    continue;
                }
            }
            table = self
                .changed
                .wait(table)
                .unwrap_or_else(|err| err.into_inner());
        }
    }

    pub(crate) fn wake_on_shutdown(&self) {
        let _table = self.inner.lock().unwrap_or_else(|err| err.into_inner());
        self.changed.notify_one();
    }
}

struct LeaseState {
    round: u64,
    generation: u64,
    // Concurrent grants may share a generation. A removal is a barrier against
    // proposals from before the invalidation, even if their lease no longer exists.
    minimum_grant_generation: u64,
    leases: BTreeMap<String, CompiledLease>,
    session: Option<String>,
    active_omni: Option<(u64, TurnCancelToken)>,
    pending_omni: Option<u64>,
    last_omni_capture_ns: Option<u64>,
    recent_omni_inputs: VecDeque<String>,
}

impl Default for LeaseState {
    fn default() -> Self {
        Self {
            round: next_round(),
            generation: 0,
            minimum_grant_generation: 0,
            leases: BTreeMap::new(),
            session: None,
            active_omni: None,
            pending_omni: None,
            last_omni_capture_ns: None,
            recent_omni_inputs: VecDeque::new(),
        }
    }
}

fn next_round() -> u64 {
    static LAST_ROUND: AtomicU64 = AtomicU64::new(0);
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let micros = now.as_micros() as u64;
    LAST_ROUND
        .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |last| {
            Some(last.max(micros) + 1)
        })
        .expect("round update always returns Some")
        .max(micros)
        + 1
}

/// The absolute deadline uses the same host time domain as local frame capture.
pub(crate) fn host_ns() -> Result<u64, ServiceError> {
    #[cfg(target_vendor = "apple")]
    let clock = libc::CLOCK_UPTIME_RAW;
    #[cfg(not(target_vendor = "apple"))]
    let clock = libc::CLOCK_MONOTONIC;
    let mut time = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: time is writable for the duration of the call.
    if unsafe { libc::clock_gettime(clock, &mut time) } != 0 {
        return Err(ServiceError::Internal("read lease clock".into()));
    }
    Ok(time.tv_sec as u64 * 1_000_000_000 + time.tv_nsec as u64)
}

fn host_ms() -> Result<u64, ServiceError> {
    Ok(host_ns()? / 1_000_000)
}

fn lease_request(message: impl Into<String>) -> ServiceError {
    ServiceError::BadRequest(message.into())
}

fn identifier(value: &str) -> bool {
    !value.is_empty() && value.trim() == value && !value.chars().any(char::is_control)
}

fn validate_deadline(expires_ms: u64, now_ms: u64) -> Result<(), ServiceError> {
    match expires_ms.checked_sub(now_ms) {
        Some(1..=MAX_LEASE_MS) => Ok(()),
        _ => Err(lease_request(
            "expires_ms must be within the next 750 host-clock milliseconds",
        )),
    }
}

// A basis consists of positive observation references in source/sequence form.
fn evidence(basis: &[String]) -> Result<BTreeMap<&str, u64>, ServiceError> {
    if basis.is_empty() {
        return Err(lease_request("basis must contain positive observations"));
    }
    let mut refs = BTreeMap::new();
    for reference in basis {
        let (source, sequence) = reference
            .rsplit_once('/')
            .filter(|(source, _)| identifier(source))
            .and_then(|(source, sequence)| Some((source, sequence.parse::<u64>().ok()?)))
            .ok_or_else(|| lease_request("basis entries must use source/sequence"))?;
        if refs.insert(source, sequence).is_some() {
            return Err(lease_request("basis sources must be unique"));
        }
    }
    Ok(refs)
}

impl LeaseState {
    fn snapshot(&self) -> Value {
        json!({
            "schema": LEASE_SCHEMA,
            "round": self.round,
            "generation": self.generation,
            "leases": self.leases.values().collect::<Vec<_>>(),
        })
    }

    fn invalidate(&mut self) {
        self.generation += 1;
        self.minimum_grant_generation = self.generation;
    }

    fn expire(&mut self, now_ms: u64) {
        let count = self.leases.len();
        self.leases.retain(|_, lease| lease.expires_ms > now_ms);
        if self.leases.len() != count {
            self.invalidate();
        }
    }

    fn cancel_omni(&mut self) {
        self.pending_omni = None;
        if let Some((_, cancel)) = &self.active_omni {
            cancel.cancel("aligned input revoked");
        }
    }

    fn new_round(&mut self) {
        self.cancel_omni();
        self.last_omni_capture_ns = None;
        self.recent_omni_inputs.clear();
        self.leases.clear();
        self.round = next_round();
        self.invalidate();
    }

    fn publish(&self, state: &ServiceState, snapshot: &Value) {
        state.broadcast_ws(&json!({"type": LEASES_UPDATED, "data": snapshot}));
        if let Some(id) = &self.session {
            state
                .computer_rpc()
                .take_from(id, |hub| hub.tell_app(LEASES_UPDATED, snapshot.clone()));
        }
    }

    fn grant(
        &mut self,
        lease: CompiledLease,
        replaces: Option<&str>,
        owner: bool,
        now_ms: u64,
    ) -> Result<Option<&'static str>, ServiceError> {
        if lease.explicit_user_control && !owner {
            return Err(ServiceError::Forbidden(
                "Only the person can claim explicit control.".into(),
            ));
        }
        lease.validate(now_ms)?;
        Ok(self.install(lease, replaces))
    }

    fn install(
        &mut self,
        mut lease: CompiledLease,
        replaces: Option<&str>,
    ) -> Option<&'static str> {
        if lease.round != self.round {
            return Some("stale_round");
        }
        if lease.generation < self.minimum_grant_generation || lease.generation > self.generation {
            return Some("stale_generation");
        }
        if let Some(id) = replaces {
            let Some(previous) = self.leases.get(id) else {
                return Some("stale_lease");
            };
            if previous.generation > lease.generation
                || previous.actor != lease.actor
                || previous.track != lease.track
                || previous.activity_ref != lease.activity_ref
            {
                return Some("stale_lease");
            }
            if previous.explicit_user_control && !lease.explicit_user_control {
                return Some("conflict");
            }
        }
        if self.leases.contains_key(&lease.lease_id) && replaces != Some(&lease.lease_id) {
            return Some("lease_exists");
        }

        let conflicts =
            |id: &str, active: &CompiledLease| replaces != Some(id) && lease.overlaps(active);
        if !lease.explicit_user_control
            && self
                .leases
                .iter()
                .any(|(id, active)| conflicts(id, active) && active.explicit_user_control)
        {
            return Some("conflict");
        }
        if self.leases.iter().any(|(id, active)| {
            conflicts(id, active) && active.explicit_user_control == lease.explicit_user_control
        }) {
            self.leases.retain(|id, active| {
                replaces != Some(id.as_str())
                    && !(conflicts(id, active)
                        && active.explicit_user_control == lease.explicit_user_control)
            });
            self.invalidate();
            return Some("conflict");
        }
        let count = self.leases.len();
        self.leases
            .retain(|id, active| replaces != Some(id.as_str()) && !conflicts(id, active));
        if self.leases.len() == count {
            self.generation += 1;
        } else {
            self.invalidate();
        }
        lease.generation = self.generation;
        self.leases.insert(lease.lease_id.clone(), lease);
        None
    }

    fn apply(
        &mut self,
        request: LeaseRequest,
        owner: bool,
        now_ms: u64,
    ) -> Result<Option<&'static str>, ServiceError> {
        match request {
            LeaseRequest::Get => Ok(None),
            LeaseRequest::Grant { lease } => self.grant(lease, None, owner, now_ms),
            LeaseRequest::Replace { lease, replaces } => {
                if !identifier(&replaces) {
                    return Err(lease_request("replaces must name the previous lease"));
                }
                self.grant(lease, Some(&replaces), owner, now_ms)
            }
            LeaseRequest::Renew {
                lease_id,
                round,
                generation,
                expires_ms,
                basis,
            } => {
                validate_deadline(expires_ms, now_ms)?;
                let next = evidence(&basis)?;
                if round != self.round {
                    return Ok(Some("stale_round"));
                }
                let Some(lease) = self.leases.get_mut(&lease_id) else {
                    return Ok(Some("stale_lease"));
                };
                if lease.inferred || generation != lease.generation {
                    return Ok(Some("stale_generation"));
                }
                let previous = evidence(&lease.basis)?;
                let supplied = previous
                    .iter()
                    .filter_map(|(source, seq)| next.get(source).map(|new| (*seq, *new)));
                // An extra source alone is not proof that the old evidence advanced.
                if expires_ms <= lease.expires_ms
                    || supplied.clone().any(|(old, new)| new < old)
                    || !supplied.clone().any(|(old, new)| new > old)
                    || previous.keys().any(|source| !next.contains_key(source))
                {
                    return Ok(Some("stale_basis"));
                }
                self.generation += 1;
                lease.generation = self.generation;
                lease.expires_ms = expires_ms;
                lease.basis = basis;
                Ok(None)
            }
            LeaseRequest::Revoke {
                lease_id,
                track,
                resource,
                round,
                all,
            } => {
                if round.is_some_and(|round| round != self.round) {
                    return Ok(Some("stale_round"));
                }
                let selectors = [lease_id.as_deref(), track.as_deref(), resource.as_deref()];
                if selectors
                    .into_iter()
                    .flatten()
                    .any(|value| !identifier(value))
                {
                    return Err(lease_request(
                        "revoke selectors must be nonempty identifiers",
                    ));
                }
                if selectors.iter().all(Option::is_none) {
                    if !all && round.is_none() {
                        return Err(lease_request(
                            "revoke requires a lease_id, track, resource, round, or all",
                        ));
                    }
                    self.new_round();
                } else {
                    if all {
                        return Err(lease_request(
                            "all cannot be combined with a scoped selector",
                        ));
                    }
                    self.cancel_omni();
                    self.leases.retain(|id, lease| {
                        !(lease_id.as_ref().is_none_or(|wanted| id == wanted)
                            && track.as_ref().is_none_or(|wanted| &lease.track == wanted)
                            && resource
                                .as_ref()
                                .is_none_or(|wanted| &lease.resource == wanted))
                    });
                    self.invalidate();
                }
                Ok(None)
            }
        }
    }
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum OmniIntent {
    Aim,
    Draw,
    Rest,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct OmniProposal {
    pub(crate) intent: OmniIntent,
}

/// Supplied by the authenticated capture app. Model arguments never select
/// or widen an actor, source feature, target surface or policy revision.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct OmniLeaseScope {
    actor: String,
    track: String,
    activity_ref: String,
    surface: String,
    grant_revision: u64,
    source_feature: String,
}

struct ReversibleAction {
    target: &'static str,
    resource: &'static str,
    phases: &'static [&'static str],
    moves_mouse: bool,
}

// Mirror the local, reversible DirectPlane actuator contracts. The public
// capability registry can describe a capability but cannot grant authority.
impl OmniIntent {
    fn local_action(self) -> Option<ReversibleAction> {
        match self {
            Self::Aim => Some(ReversibleAction {
                target: "os.pointer_move",
                resource: "primary-pointer",
                phases: &["move"],
                moves_mouse: true,
            }),
            Self::Draw => Some(ReversibleAction {
                target: "overlay.ink_stroke",
                resource: "local-ink",
                phases: &["begin", "move", "end"],
                moves_mouse: false,
            }),
            Self::Rest => None,
        }
    }
}

pub(crate) struct OmniSubmission<'a> {
    state: &'a ServiceState,
    round: u64,
    sequence: u64,
    capture_end_ns: u64,
    mic_generation: Option<u64>,
    pub(crate) cancel: TurnCancelToken,
}

impl CompiledLeaseTable {
    pub(crate) fn pause_omni_input(&self, mark_paused: impl FnOnce()) {
        let mut table = self.inner.lock().unwrap_or_else(|err| err.into_inner());
        table.cancel_omni();
        mark_paused();
        self.omni_changed.notify_all();
    }

    pub(crate) fn begin_omni<'a>(
        &'a self,
        state: &'a ServiceState,
        round: u64,
        input_id: &str,
        capture_end_ns: u64,
        has_audio: bool,
    ) -> Result<OmniSubmission<'a>, ServiceError> {
        static NEXT_UNIT: AtomicU64 = AtomicU64::new(1);
        let mut table = self.inner.lock().unwrap_or_else(|err| err.into_inner());
        if table.round != round
            || !table
                .session
                .as_deref()
                .is_some_and(|id| state.has_live_session(id))
        {
            return Err(ServiceError::Forbidden(
                "The aligned unit requires the current authenticated app session.".into(),
            ));
        }
        let now_ns = host_ns()?;
        if capture_end_ns > now_ns
            || now_ns - capture_end_ns > 2_000_000_000
            || table
                .last_omni_capture_ns
                .is_some_and(|last| capture_end_ns <= last)
            || table.recent_omni_inputs.iter().any(|id| id == input_id)
        {
            return Err(lease_request(
                "The aligned capture is stale or has already been submitted",
            ));
        }
        let mic_generation = has_audio.then(|| state.live_input_generation());
        if has_audio && state.is_mic_paused() {
            return Err(ServiceError::Forbidden("The microphone is paused.".into()));
        }
        let sequence = NEXT_UNIT.fetch_add(1, Ordering::Relaxed);
        table.last_omni_capture_ns = Some(capture_end_ns);
        if table.recent_omni_inputs.len() == 64 {
            table.recent_omni_inputs.pop_front();
        }
        table.recent_omni_inputs.push_back(input_id.to_owned());
        if table.active_omni.is_some() || table.pending_omni.is_some() {
            table.pending_omni = Some(sequence);
            self.omni_changed.notify_all();
            loop {
                if table.pending_omni != Some(sequence) || table.round != round {
                    return Err(lease_request(
                        "The pending aligned unit was superseded or revoked",
                    ));
                }
                let remaining =
                    2_000_000_000_u64.saturating_sub(host_ns()?.saturating_sub(capture_end_ns));
                if remaining == 0 {
                    table.pending_omni = None;
                    return Err(lease_request("The pending aligned capture is stale"));
                }
                if table.active_omni.is_none() {
                    table.pending_omni = None;
                    break;
                }
                table = self
                    .omni_changed
                    .wait_timeout(table, Duration::from_nanos(remaining))
                    .unwrap_or_else(|err| err.into_inner())
                    .0;
            }
        }
        let cancel = TurnCancelToken::new();
        table.active_omni = Some((sequence, cancel.clone()));
        Ok(OmniSubmission {
            state,
            round,
            sequence,
            capture_end_ns,
            mic_generation,
            cancel,
        })
    }
}

/// Close a scoped input and any grants inferred from it on mic pause or call
/// end. The same boundary retains explicit app controls.
pub(crate) fn revoke_omni_for_session(state: &ServiceState, id: &str) {
    let mut table = state
        .compiled_leases
        .inner
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    if table.session.as_deref() == Some(id) {
        table.cancel_omni();
        state.compiled_leases.omni_changed.notify_all();
        let count = table.leases.len();
        table.leases.retain(|_, lease| !lease.inferred);
        if table.leases.len() != count {
            table.invalidate();
            table.publish(state, &table.snapshot());
            state.compiled_leases.changed.notify_one();
        }
    }
}

impl OmniSubmission<'_> {
    fn check_input(&self) -> Result<(), ServiceError> {
        if self.cancel.is_cancelled()
            || self.mic_generation.is_some_and(|round| {
                self.state.is_mic_paused() || self.state.live_input_generation() != round
            })
        {
            self.cancel.cancel("aligned input revoked");
            return Err(ServiceError::Forbidden(
                "The aligned session input was revoked.".into(),
            ));
        }
        Ok(())
    }

    fn check_session(&self, table: &LeaseState) -> Result<(), ServiceError> {
        self.check_input()?;
        if table.round != self.round
            || !table
                .session
                .as_deref()
                .is_some_and(|id| self.state.has_live_session(id))
        {
            return Err(ServiceError::Forbidden("The aligned session ended.".into()));
        }
        Ok(())
    }

    pub(crate) fn check_current(&self) -> Result<(), ServiceError> {
        let table = self
            .state
            .compiled_leases
            .inner
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        self.check_session(&table)
    }

    pub(crate) fn compile_omni_proposal(
        &self,
        proposal: &OmniProposal,
        scope: Option<&OmniLeaseScope>,
        backend: Option<&OmniEventReceiver>,
    ) -> Result<Value, ServiceError> {
        let leases = &self.state.compiled_leases;
        let mut table = leases.inner.lock().unwrap_or_else(|err| err.into_inner());
        self.check_session(&table)?;
        let action = proposal.intent.local_action();
        if action.as_ref().is_some_and(|action| action.moves_mouse) {
            let mode = self.state.computer_rpc().op_mode(&Map::new())?;
            if mode["mode"] != "drive" || mode["drive_consent"] != true {
                return Err(ServiceError::Forbidden("Keep Mouse is on.".into()));
            }
        }

        let before = table.generation;
        let commit = || self.apply_omni_proposal(&mut table, action, scope);
        let result = match backend {
            Some(backend) => backend.while_current(commit).ok_or_else(|| {
                ServiceError::Forbidden("The aligned backend session ended.".into())
            })?,
            None => commit(),
        };
        if table.generation != before {
            table.publish(self.state, &table.snapshot());
            leases.changed.notify_one();
        }
        result
    }

    fn apply_omni_proposal(
        &self,
        table: &mut LeaseState,
        action: Option<ReversibleAction>,
        scope: Option<&OmniLeaseScope>,
    ) -> Result<Value, ServiceError> {
        let now_ns = host_ns()?;
        if now_ns.saturating_sub(self.capture_end_ns) > 500_000_000 {
            return Ok(json!({"status": "rejected", "reason": "stale_evidence"}));
        }
        let Some(action) = action else {
            let removed = table.leases.len();
            table.leases.retain(|_, lease| !lease.inferred);
            if table.leases.len() != removed {
                table.invalidate();
            }
            return Ok(json!({"status": "rest", "revoked": removed - table.leases.len()}));
        };
        let scope = scope
            .ok_or_else(|| lease_request("A reversible lease requires the app's binding_scope"))?;
        let now_ms = now_ns / 1_000_000;
        table.expire(now_ms);
        let id = format!("omni-{}-{}", self.round, self.sequence);
        let lease = CompiledLease {
            lease_id: id.clone(),
            round: self.round,
            generation: table.generation,
            actor: scope.actor.clone(),
            track: scope.track.clone(),
            activity_ref: scope.activity_ref.clone(),
            surface: scope.surface.clone(),
            grant_revision: scope.grant_revision,
            resource: action.resource.into(),
            expires_ms: self.capture_end_ns / 1_000_000 + MAX_LEASE_MS,
            source_feature: scope.source_feature.clone(),
            target_action: action.target.into(),
            phases: action.phases.iter().map(|phase| (*phase).into()).collect(),
            basis: vec![format!("aligned/{}", self.sequence)],
            transfer: CompiledBindingTransfer::default(),
            window_bundle_filter: None,
            explicit_user_control: false,
            inferred: true,
        };
        let replaces = table
            .leases
            .values()
            .find(|old| {
                old.inferred
                    && old.actor == lease.actor
                    && old.track == lease.track
                    && old.activity_ref == lease.activity_ref
            })
            .map(|old| old.lease_id.clone());
        Ok(
            match table.grant(lease, replaces.as_deref(), false, now_ms)? {
                Some(reason) => json!({"status": "rejected", "reason": reason}),
                None => {
                    json!({"status": "installed", "lease_id": id, "generation": table.generation})
                }
            },
        )
    }
}

impl Drop for OmniSubmission<'_> {
    fn drop(&mut self) {
        let mut table = self
            .state
            .compiled_leases
            .inner
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        if table
            .active_omni
            .as_ref()
            .is_some_and(|(sequence, _)| *sequence == self.sequence)
        {
            table.active_omni = None;
            self.state.compiled_leases.omni_changed.notify_all();
        }
        self.cancel.cancel("aligned unit finished");
    }
}

/// Opening an authenticated app session fences off every pre-reconnect lease.
pub(crate) fn open_lease_session(state: &ServiceState, id: &str) {
    let mut table = state
        .compiled_leases
        .inner
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    table.new_round();
    state.compiled_leases.omni_changed.notify_all();
    table.session = Some(id.to_owned());
    let snapshot = table.snapshot();
    table.publish(state, &snapshot);
    state.compiled_leases.changed.notify_one();
}

pub(crate) fn close_lease_session(state: &ServiceState, id: &str) {
    close_lease_session_if(state, |session| session == id);
}

pub(crate) fn close_disconnected_lease_session(state: &ServiceState) {
    close_lease_session_if(state, |session| !state.has_live_session(session));
}

fn close_lease_session_if(state: &ServiceState, matches: impl FnOnce(&str) -> bool) {
    let leases = &state.compiled_leases;
    let mut table = leases.inner.lock().unwrap_or_else(|err| err.into_inner());
    if table.session.as_deref().is_some_and(matches) {
        table.session = None;
        table.new_round();
        table.publish(state, &table.snapshot());
        leases.changed.notify_one();
        leases.omni_changed.notify_all();
    }
}

pub(crate) fn op_compiled_leases(
    state: &ServiceState,
    req: &Map<String, Value>,
    owner: bool,
) -> Result<Value, ServiceError> {
    let mut request = req.clone();
    request.entry("action").or_insert_with(|| json!("get"));
    let request = LeaseRequest::deserialize(Value::Object(request))
        .map_err(|error| lease_request(format!("invalid lease request: {error}")))?;
    if state.owner_token().is_some() && !owner && !matches!(request, LeaseRequest::Get) {
        return Err(ServiceError::Forbidden(
            "Only the authorized local app can manage leases.".into(),
        ));
    }
    // Hold one lock through expiry, commit and both publications so old snapshots
    // cannot be published after the generation that supersedes them.
    let mut table = state
        .compiled_leases
        .inner
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    let now_ms = host_ms()?;
    let before = table.generation;
    table.expire(now_ms);
    let revoking = matches!(request, LeaseRequest::Revoke { .. });
    let result = table.apply(request, owner, now_ms);
    if revoking {
        state.compiled_leases.omni_changed.notify_all();
    }
    let mut snapshot = table.snapshot();
    if table.generation != before {
        table.publish(state, &snapshot);
        state.compiled_leases.changed.notify_one();
    }
    let rejection = result?;
    snapshot["ok"] = json!(rejection.is_none());
    snapshot["now_ms"] = json!(now_ms);
    if let Some(reason) = rejection {
        snapshot["rejected"] = json!(reason);
    }
    Ok(snapshot)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::path::PathBuf;
    use std::sync::mpsc;
    use std::time::Duration;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new() -> Self {
            let seq = NEXT_TEMP.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "xdive-compiled-bindings-{}-{seq}",
                std::process::id()
            ));
            fs::create_dir(&path).unwrap();
            Self(path)
        }

        fn state(&self) -> ServiceState {
            ServiceState::new(ServiceConfig {
                auto_approve_rules_path: self.0.join("auto-approve-rules.json"),
                enable_native_engines: false,
                ..ServiceConfig::default()
            })
        }

        fn path(&self) -> PathBuf {
            self.0.join(FILE_NAME)
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn dispatch(state: &ServiceState, request: Value) -> Result<Value, ServiceError> {
        crate::socket::dispatch_op(
            state,
            "compiled_bindings",
            request.as_object().unwrap(),
            None,
            None,
        )
    }

    fn saved_binding() -> Value {
        json!({
            "id": "custom-point",
            "label": "Custom point",
            "enabled": true,
            "sourceFeature": "custom.feature",
            "targetAction": "custom.action",
            "windowBundleFilter": "org.example.editor",
            "capabilityLevel": "L1_operate",
            "transfer": CompiledBindingTransfer::default(),
        })
    }

    #[test]
    fn starter_is_empty_and_old_transfer_round_trips_with_swift_wire_names() {
        assert_eq!(json!(starter()), json!({"schema": SCHEMA, "bindings": []}));
        let expected = saved_binding();
        let mut old = expected.clone();
        let transfer = old["transfer"].as_object_mut().unwrap();
        for key in [
            "mappingMode",
            "acceleration",
            "stillnessRadiusPt",
            "maxStepPt",
        ] {
            assert!(transfer.remove(key).is_some());
        }
        let decoded: CompiledBinding = serde_json::from_value(old).unwrap();
        assert_eq!(json!(decoded), expected);
        assert_eq!(expected["transfer"]["mappingMode"], "relative");
        assert_eq!(expected["transfer"]["acceleration"], 2.2);
        assert_eq!(expected["transfer"]["stillnessRadiusPt"], 3.5);
        assert_eq!(expected["transfer"]["maxStepPt"], 140.0);
    }

    #[test]
    fn operations_persist_and_report_changes() {
        let dir = TestDir::new();
        let state = dir.state();
        let initial = dispatch(&state, json!({})).unwrap();
        assert_eq!(initial["changed"], false);
        assert_eq!(initial["bindings"], json!(starter().bindings));
        assert!(!dir.path().exists());

        let mut binding = saved_binding();
        let upsert = dispatch(&state, json!({ "action": "upsert", "binding": binding })).unwrap();
        assert_eq!(upsert["changed"], true);
        assert_eq!(upsert["bindings"][0], binding);
        binding["label"] = json!("Updated custom point");
        let replace = dispatch(&state, json!({ "action": "upsert", "binding": binding })).unwrap();
        assert_eq!(replace["bindings"][0], binding);
        assert_eq!(replace["bindings"].as_array().unwrap().len(), 1);
        let repeated = dispatch(&state, json!({ "action": "upsert", "binding": binding })).unwrap();
        assert_eq!(repeated["changed"], false);

        let toggle = json!({ "action": "set_enabled", "id": "custom-point", "enabled": false });
        assert_eq!(dispatch(&state, toggle.clone()).unwrap()["changed"], true);
        assert_eq!(dispatch(&state, toggle).unwrap()["changed"], false);
        let saved = load(&dir.path()).unwrap();
        assert!(!saved.bindings[0].enabled);
        assert_eq!(saved.bindings[0].label, "Updated custom point");

        let remove = json!({ "action": "remove", "id": "custom-point" });
        assert_eq!(dispatch(&state, remove.clone()).unwrap()["changed"], true);
        assert_eq!(dispatch(&state, remove).unwrap()["changed"], false);
        assert_eq!(
            dispatch(&state, json!({ "action": "reset" })).unwrap()["changed"],
            true
        );
        assert_eq!(&load(&dir.path()).unwrap(), starter());
    }

    #[test]
    fn invalid_input_preserves_file_and_reset_recovers_a_bad_document() {
        let dir = TestDir::new();
        let state = dir.state();
        dispatch(&state, json!({ "action": "reset" })).unwrap();
        let original = fs::read(dir.path()).unwrap();
        for invalid in [
            json!({ "action": "upsert", "binding": { "id": "incomplete" } }),
            json!({ "action": "set_enabled", "id": "custom-point", "enabled": "false" }),
            json!({ "action": "remove", "id": " " }),
            json!({ "action": 3 }),
            json!({ "action": "replace" }),
        ] {
            assert!(matches!(
                dispatch(&state, invalid),
                Err(ServiceError::BadRequest(_))
            ));
            assert_eq!(fs::read(dir.path()).unwrap(), original);
        }

        for invalid in [
            b"broken JSON".as_slice(),
            br#"{"schema":"compiled-binding.v2","bindings":[]}"#.as_slice(),
        ] {
            fs::write(dir.path(), invalid).unwrap();
            assert!(matches!(
                dispatch(&state, json!({})),
                Err(ServiceError::Internal(_))
            ));
            assert!(dispatch(&state, json!({ "action": "remove", "id": "custom-point" })).is_err());
            assert_eq!(fs::read(dir.path()).unwrap(), invalid);
            dispatch(&state, json!({ "action": "reset" })).unwrap();
            assert_eq!(&load(&dir.path()).unwrap(), starter());
        }
    }

    #[test]
    fn concurrent_upserts_preserve_every_binding() {
        let dir = TestDir::new();
        let state = dir.state();
        std::thread::scope(|threads| {
            for index in 0..8 {
                let state = &state;
                threads.spawn(move || {
                    let mut binding = saved_binding();
                    binding["id"] = json!(format!("custom-{index}"));
                    dispatch(state, json!({ "action": "upsert", "binding": binding })).unwrap();
                });
            }
        });
        let doc = load(&dir.path()).unwrap();
        assert_eq!(doc.bindings.len(), starter().bindings.len() + 8);
        for index in 0..8 {
            assert!(doc
                .bindings
                .iter()
                .any(|binding| binding.id == format!("custom-{index}")));
        }
        assert!(fs::read_dir(&dir.0).unwrap().all(|entry| {
            !entry
                .unwrap()
                .file_name()
                .to_string_lossy()
                .contains(".json.tmp.")
        }));
    }

    #[test]
    fn publishes_the_saved_document_on_both_transports() {
        let dir = TestDir::new();
        let state = dir.state();
        dispatch(
            &state,
            json!({"action": "upsert", "binding": saved_binding()}),
        )
        .unwrap();
        let (_, ws) = state.subscribe_ws();
        let (tx, app) = mpsc::channel();
        state.computer_rpc().attach_session("test-app", tx);
        let toggle = json!({
            "action": "set_enabled", "id": "custom-point", "enabled": false
        });
        dispatch(&state, toggle.clone()).unwrap();
        let expected = json!(load(&dir.path()).unwrap());
        for receiver in [&ws, &app] {
            let event: Value = loop {
                let message = receiver.recv_timeout(Duration::from_secs(1)).unwrap();
                let message: Value = serde_json::from_str(&message).unwrap();
                if message["type"] == UPDATED {
                    break message;
                }
            };
            assert_eq!(event["data"], expected);
        }
        dispatch(&state, toggle).unwrap();
        for receiver in [&ws, &app] {
            assert!(receiver.try_iter().all(|message| {
                serde_json::from_str::<Value>(&message).unwrap()["type"] != UPDATED
            }));
        }
    }

    fn lease(round: u64, generation: u64, id: &str, track: &str, resource: &str) -> Value {
        json!({
            "lease_id": id,
            "round": round,
            "generation": generation,
            "actor": "person-1",
            "track": track,
            "activity_ref": "activity-1",
            "surface": "display@1",
            "grant_revision": 12,
            "resource": resource,
            "expires_ms": 1750,
            "source_feature": "input.position",
            "target_action": "action.preview",
            "phases": ["move"],
            "basis": ["cam/48", "screen/11"],
            "transfer": {},
            "window_bundle_filter": "org.example.editor",
        })
    }

    fn apply_leases(
        table: &mut LeaseState,
        request: Value,
        owner: bool,
        now_ms: u64,
    ) -> Result<Option<&'static str>, ServiceError> {
        table.expire(now_ms);
        table.apply(serde_json::from_value(request).unwrap(), owner, now_ms)
    }

    fn open_omni_test_session(state: &ServiceState) -> u64 {
        state.register_live_session(crate::state::LiveSessionHandle {
            session_id: "test-app".into(),
            mic_paused: Default::default(),
            barge_in_cancel: Default::default(),
            tts_playing: Default::default(),
            on_mic_pause: std::sync::Arc::new(|_, _| {}),
            on_call_end: std::sync::Arc::new(|_, _| {}),
            on_capture_mode: std::sync::Arc::new(|_| Ok(())),
            on_interruption_mode: std::sync::Arc::new(|_| {}),
        });
        open_lease_session(state, "test-app");
        state.compiled_leases.inner.lock().unwrap().round
    }

    fn omni_scope() -> OmniLeaseScope {
        OmniLeaseScope {
            actor: "person-1".into(),
            track: "cam/1".into(),
            activity_ref: "activity-1".into(),
            surface: "display@1".into(),
            grant_revision: 12,
            source_feature: "input.position".into(),
        }
    }

    #[test]
    fn closed_fc_cancels_dequeued_proposal_before_lease_installation() {
        use crate::voice::session_ws::realtime::tests::{
            fc_fixture, fc_json, fc_ready, fc_send, fc_transport, start_mock_ws, StaticCreds,
        };
        use crate::voice::session_ws::realtime::{
            LiveToolSpec, OmniAudio, OmniEvent, OmniSessionScope, RealtimeEvent,
        };
        use std::sync::Arc;

        let dir = TestDir::new();
        let state = dir.state();
        let round = open_omni_test_session(&state);
        let submission = state
            .compiled_leases
            .begin_omni(&state, round, "capture", host_ns().unwrap(), false)
            .unwrap();
        let (close_tx, close_rx) = mpsc::channel();
        let (url, peer) = start_mock_ws(move |mut socket, _| {
            assert_eq!(fc_json(&mut socket)["type"], "session.init");
            fc_ready(&mut socket);
            assert_eq!(fc_json(&mut socket)["input"]["input_id"], "capture");
            fc_send(
                &mut socket,
                json!({
                    "type": "response.unit.started", "input_id": "capture", "unit_index": 0,
                }),
            );
            fc_send(
                &mut socket,
                json!({
                    "type": "response.tool_call.done", "unit_index": 0, "tool_call_id": "fc_call_000000",
                    "call": {"name": "propose", "arguments": {"intent": "draw"}},
                }),
            );
            fc_send(
                &mut socket,
                json!({"type": "response.unit.committed", "unit_index": 0}),
            );
            close_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            fc_send(&mut socket, json!({"type": "session.closed"}));
        });

        let transport = fc_transport(&url.replace("/v1/realtime", "/backend"));
        let timeout = Duration::from_secs(2);
        let events = transport.connect_omni(
            OmniSessionScope::LocalOnly,
            "",
            &[LiveToolSpec {
                name: "propose".into(),
                description: "Report intent".into(),
                parameters: json!({
                    "type": "object", "properties": {"intent": {"type": "string"}}, "required": ["intent"],
                }),
                behavior: None,
                mutates_ui: false,
                wire_declaration: None,
            }],
            Arc::new(StaticCreds("")),
            submission.cancel.clone(),
        ).unwrap();
        assert!(matches!(
            events.recv_aligned_timeout(timeout).unwrap(),
            OmniEvent::Event(RealtimeEvent::SessionReady { .. })
        ));
        let input_cancel = events.input_lifetime();
        let mut input = fc_fixture(Some(OmniAudio::MicAbsent));
        input.input_revoked = input_cancel.clone();
        transport
            .try_send_named_omni_unit("capture", input)
            .unwrap();
        let OmniEvent::Event(RealtimeEvent::ToolCall { args, .. }) =
            events.recv_aligned_timeout(timeout).unwrap()
        else {
            panic!("expected a proposal");
        };
        let proposal = serde_json::from_value(args).unwrap();
        assert!(
            matches!(events.recv_aligned_timeout(timeout).unwrap(), OmniEvent::Committed { input_id } if input_id == "capture")
        );
        assert!(!input_cancel.is_cancelled());

        close_tx.send(()).unwrap();
        assert!(matches!(
            events.recv_aligned_timeout(timeout).unwrap(),
            OmniEvent::Event(RealtimeEvent::Closed { .. })
        ));
        peer.join().unwrap();
        assert!(input_cancel.is_cancelled());
        submission.check_current().unwrap();
        assert!(matches!(
            submission.compile_omni_proposal(&proposal, Some(&omni_scope()), Some(&events)),
            Err(ServiceError::Forbidden(_)),
        ));
        assert!(state
            .compiled_leases
            .inner
            .lock()
            .unwrap()
            .leases
            .is_empty());
    }

    #[test]
    fn stale_omni_rest_and_draw_leave_newer_leases_intact() {
        let dir = TestDir::new();
        let state = dir.state();
        let round = open_omni_test_session(&state);
        let now = host_ns().unwrap();
        let submission = state
            .compiled_leases
            .begin_omni(&state, round, "older-capture", now - 600_000_000, false)
            .unwrap();
        let before = {
            let mut table = state.compiled_leases.inner.lock().unwrap();
            let mut newer = lease(round, table.generation, "newer-lease", "cam/1", "local-ink");
            newer["expires_ms"] = json!(now / 1_000_000 + MAX_LEASE_MS);
            let mut newer: CompiledLease = serde_json::from_value(newer).unwrap();
            newer.inferred = true;
            assert_eq!(
                table.grant(newer, None, false, now / 1_000_000).unwrap(),
                None
            );
            table.snapshot()
        };

        for intent in [OmniIntent::Rest, OmniIntent::Draw] {
            assert_eq!(
                submission
                    .compile_omni_proposal(&OmniProposal { intent }, Some(&omni_scope()), None)
                    .unwrap(),
                json!({"status": "rejected", "reason": "stale_evidence"}),
            );
            assert_eq!(
                state.compiled_leases.inner.lock().unwrap().snapshot(),
                before
            );
        }

        drop(submission);
        let fresh = state
            .compiled_leases
            .begin_omni(&state, round, "fresh-capture", host_ns().unwrap(), false)
            .unwrap();
        assert_eq!(
            fresh
                .compile_omni_proposal(
                    &OmniProposal {
                        intent: OmniIntent::Rest
                    },
                    None,
                    None
                )
                .unwrap(),
            json!({"status": "rest", "revoked": 1}),
        );
    }

    #[test]
    fn same_priority_abstains_on_track_and_resource_conflicts() {
        for second in [("cam/2", "pointer"), ("cam/1", "ink")] {
            let mut table = LeaseState::default();
            let a = lease(table.round, 0, "a", "cam/1", "pointer");
            let mut b = lease(table.round, 0, "b", second.0, second.1);
            b["actor"] = json!("person-2");
            assert_eq!(
                apply_leases(
                    &mut table,
                    json!({"action": "grant", "lease": a}),
                    false,
                    1000
                )
                .unwrap(),
                None
            );
            assert_eq!(
                apply_leases(
                    &mut table,
                    json!({"action": "grant", "lease": b}),
                    false,
                    1000
                )
                .unwrap(),
                Some("conflict")
            );
            assert_eq!(table.snapshot()["leases"], json!([]));
            assert_eq!(table.generation, 2);
        }
    }

    #[test]
    fn explicit_control_preempts_both_owners_and_cannot_be_forged() {
        let mut table = LeaseState::default();
        let a = lease(table.round, 0, "a", "cam/1", "pointer");
        let b = lease(table.round, 0, "b", "cam/2", "ink");
        let mut explicit = lease(table.round, 0, "explicit", "cam/1", "ink");
        explicit["explicit_user_control"] = json!(true);
        for entry in [a, b] {
            assert_eq!(
                apply_leases(
                    &mut table,
                    json!({"action": "grant", "lease": entry}),
                    false,
                    1000
                )
                .unwrap(),
                None
            );
        }
        let grant = json!({"action": "grant", "lease": explicit});
        assert_eq!(
            apply_leases(&mut table, grant.clone(), false, 1000)
                .unwrap_err()
                .http_status(),
            403
        );
        assert_eq!(table.leases.len(), 2);
        assert_eq!(apply_leases(&mut table, grant, true, 1000).unwrap(), None);
        let late = lease(table.round, table.generation, "b", "cam/2", "ink");
        assert_eq!(
            apply_leases(
                &mut table,
                json!({"action": "grant", "lease": late}),
                false,
                1000
            )
            .unwrap(),
            Some("conflict")
        );
        assert!(table.leases.contains_key("explicit"));
        assert_eq!(table.leases.len(), 1);
    }

    #[test]
    fn replacement_fences_stale_renewals_and_requires_advancing_evidence() {
        let mut table = LeaseState::default();
        let previous = lease(table.round, 0, "a", "cam/1", "pointer");
        apply_leases(
            &mut table,
            json!({"action": "grant", "lease": previous}),
            false,
            1000,
        )
        .unwrap();
        let replacement = lease(table.round, 1, "b", "cam/1", "ink");
        assert_eq!(
            apply_leases(
                &mut table,
                json!({"action": "replace", "replaces": "a", "lease": replacement}),
                false,
                1000
            )
            .unwrap(),
            None
        );
        assert_eq!(table.leases.len(), 1);
        let renew = |id, generation, basis| {
            json!({
                "action": "renew", "lease_id": id, "round": replacement["round"],
                "generation": generation, "expires_ms": 1800, "basis": basis
            })
        };
        assert_eq!(
            apply_leases(&mut table, renew("a", 1, json!(["cam/49"])), false, 1050).unwrap(),
            Some("stale_lease")
        );
        for basis in [
            json!(["cam/48", "screen/11"]),
            json!(["cam/49", "screen/10"]),
            json!(["cam/48", "screen/11", "mic/99"]),
            json!(["cam/49"]),
        ] {
            assert_eq!(
                apply_leases(&mut table, renew("b", 2, basis), false, 1050).unwrap(),
                Some("stale_basis")
            );
        }
        assert!(apply_leases(&mut table, renew("b", 2, json!([])), false, 1050).is_err());
        let fresh = renew("b", 2, json!(["cam/49", "screen/11"]));
        assert_eq!(
            apply_leases(&mut table, fresh.clone(), false, 1050).unwrap(),
            None
        );
        assert_eq!(
            apply_leases(&mut table, fresh, false, 1050).unwrap(),
            Some("stale_generation")
        );
        table.expire(1800);
        assert_eq!(table.snapshot()["leases"], json!([]));
        assert_eq!(table.generation, 4);
    }

    #[test]
    fn grants_fail_on_invalid_scope_basis_and_deadline() {
        let mut table = LeaseState::default();
        let original = lease(table.round, 0, "a", "cam/1", "pointer");
        for (field, value) in [
            ("lease_id", json!("")),
            ("surface", json!(" ")),
            ("phases", json!([])),
            ("basis", json!(["cam/1", "cam/2"])),
            ("basis", json!(["cam"])),
            ("expires_ms", json!(1751)),
            ("expires_ms", json!(1000)),
        ] {
            let mut invalid = original.clone();
            invalid[field] = value;
            assert!(
                apply_leases(
                    &mut table,
                    json!({"action": "grant", "lease": invalid}),
                    false,
                    1000
                )
                .is_err(),
                "{field}"
            );
        }
        assert_eq!(table.generation, 0);
        assert!(table.leases.is_empty());
    }

    #[test]
    fn revoke_selectors_invalidate_immediately_and_fence_delayed_grants() {
        for selector in ["lease_id", "track", "resource", "round", "all"] {
            let mut table = LeaseState::default();
            let a = lease(table.round, 0, "a", "cam/1", "pointer");
            let delayed = lease(table.round, 1, "b", "cam/1", "pointer");
            apply_leases(
                &mut table,
                json!({"action": "grant", "lease": a}),
                false,
                1000,
            )
            .unwrap();
            let mut revoke = json!({"action": "revoke"});
            revoke[selector] = if selector == "all" {
                json!(true)
            } else {
                a[selector].clone()
            };
            assert_eq!(apply_leases(&mut table, revoke, false, 1001).unwrap(), None);
            assert!(table.leases.is_empty());
            assert_eq!(table.generation, 2);
            let reason = if matches!(selector, "round" | "all") {
                "stale_round"
            } else {
                "stale_generation"
            };
            assert_eq!(
                apply_leases(
                    &mut table,
                    json!({"action": "grant", "lease": delayed}),
                    false,
                    1001
                )
                .unwrap(),
                Some(reason)
            );
        }
    }

    #[test]
    fn lease_session_reconnect_and_socket_updates_publish_identical_volatile_snapshots() {
        let dir = TestDir::new();
        let state = dir.state();
        dispatch(&state, json!({"action": "reset"})).unwrap();
        let original = fs::read(dir.path()).unwrap();
        let (_, ws) = state.subscribe_ws();
        let (first_tx, first_app) = mpsc::channel();
        state
            .computer_rpc()
            .attach_session_owned("first", true, first_tx);
        open_lease_session(&state, "first");

        let call = |request: Value| {
            crate::socket::dispatch_op(
                &state,
                "compiled_leases",
                request.as_object().unwrap(),
                None,
                None,
            )
            .unwrap()
        };
        let event = |receiver: &mpsc::Receiver<String>| {
            let value: Value =
                serde_json::from_str(&receiver.recv_timeout(Duration::from_secs(1)).unwrap())
                    .unwrap();
            assert_eq!(value["type"], LEASES_UPDATED);
            value["data"].clone()
        };
        let initial = event(&ws);
        assert_eq!(event(&first_app), initial);
        let current = call(json!({"action": "get"}));
        let mut entry = lease(
            current["round"].as_u64().unwrap(),
            current["generation"].as_u64().unwrap(),
            "a",
            "cam/1",
            "pointer",
        );
        entry["expires_ms"] = json!(current["now_ms"].as_u64().unwrap() + 750);
        let result = call(json!({"action": "grant", "lease": entry}));
        assert_eq!(result["ok"], true);
        let updated = event(&ws);
        assert_eq!(event(&first_app), updated);
        assert_eq!(updated["leases"], result["leases"]);

        let (next_tx, next_app) = mpsc::channel();
        state
            .computer_rpc()
            .attach_session_owned("next", true, next_tx);
        open_lease_session(&state, "next");
        let renewed = event(&ws);
        assert_eq!(event(&next_app), renewed);
        assert_eq!(renewed["leases"], json!([]));
        assert_ne!(renewed["round"], updated["round"]);
        assert_eq!(
            call(json!({"action": "grant", "lease": entry}))["rejected"],
            "stale_round"
        );
        assert!(first_app.try_recv().is_err());
        assert_eq!(fs::read(dir.path()).unwrap(), original);
    }
}
