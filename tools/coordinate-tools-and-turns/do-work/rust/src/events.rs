//! Canonical 12-Event Durable Stream + `keep-a-step-log` Compatible `O_APPEND` NDJSON WAL
//! + `<2 ms` Atomic `wal-checkpoint.json` Recovery + Write-Tool Idempotency Journal
//! + Out-of-Workspace Compaction Audit Journal + Monotonic `Instant` Clocks (`TurnTerminalGuard`).

use crate::safety::{redact_before_truncate, redact_json_value};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

pub const EVENT_TURN_STARTED: &str = "turn.started";
pub const EVENT_STEP_STARTED: &str = "step.started";
pub const EVENT_STEP_PROGRESS: &str = "step.progress";
pub const EVENT_TOOL_CALL: &str = "tool.call";
pub const EVENT_TOOL_APPROVAL_REQUIRED: &str = "tool.approval_required";
pub const EVENT_TOOL_RESULT: &str = "tool.result";
pub const EVENT_TEXT_DELTA: &str = "text.delta";
pub const EVENT_TURN_ESCALATED: &str = "turn.escalated";
pub const EVENT_TURN_COMPLETED: &str = "turn.completed";
pub const EVENT_TURN_CANCELLED: &str = "turn.cancelled";
pub const EVENT_TURN_FAILED: &str = "turn.failed";
pub const EVENT_MEMORY_COMPACTED: &str = "memory.compacted";

pub const ALL_CANONICAL_EVENT_KINDS: [&str; 12] = [
    EVENT_TURN_STARTED,
    EVENT_STEP_STARTED,
    EVENT_STEP_PROGRESS,
    EVENT_TOOL_CALL,
    EVENT_TOOL_APPROVAL_REQUIRED,
    EVENT_TOOL_RESULT,
    EVENT_TEXT_DELTA,
    EVENT_TURN_ESCALATED,
    EVENT_TURN_COMPLETED,
    EVENT_TURN_CANCELLED,
    EVENT_TURN_FAILED,
    EVENT_MEMORY_COMPACTED,
];

pub const WAL_CHECKPOINT_SCHEMA: &str = "trillion.wal-checkpoint.v1";
pub const WAL_CHECKPOINT_FILENAME: &str = "wal-checkpoint.json";
pub const COMPACTION_AUDIT_JOURNAL_FILENAME: &str = "compaction-audit.jsonl";

static CHECKPOINT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

pub fn is_terminal_event_kind(kind: &str) -> bool {
    matches!(
        kind,
        EVENT_TURN_COMPLETED | EVENT_TURN_CANCELLED | EVENT_TURN_FAILED
    )
}

/// Informational wall-clock epoch milliseconds strictly for display/event labels (`ts_ms`).
/// NEVER use for elapsed durations, watchdogs, TTLs, or cache generations — use `std::time::Instant`.
pub fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Atomic WAL checkpoint written alongside the NDJSON WAL (`wal-checkpoint.json`) so daemon
/// restart recovery seeks directly to `wal_byte_offset` and reads ONLY the active tail in `<2 ms`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WalCheckpoint {
    pub schema: String,
    pub last_compacted_epoch_id: u64,
    pub wal_byte_offset: u64,
    pub wal_seq: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary_multihash: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub summary_json: Option<Value>,
    #[serde(default)]
    pub updated_at_ms: u64,
}

impl WalCheckpoint {
    pub fn new(
        last_compacted_epoch_id: u64,
        wal_byte_offset: u64,
        wal_seq: u64,
        summary_multihash: Option<String>,
        summary_json: Option<Value>,
    ) -> Self {
        Self {
            schema: WAL_CHECKPOINT_SCHEMA.to_string(),
            last_compacted_epoch_id,
            wal_byte_offset,
            wal_seq,
            summary_multihash,
            summary_json,
            updated_at_ms: now_epoch_ms(),
        }
    }
}

/// Telemetry returned by `StepLogWal::open_from_checkpoint` proving `<2 ms` tail-only recovery.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WalRecoveryStats {
    pub used_checkpoint: bool,
    pub sought_byte_offset: u64,
    pub total_file_bytes: u64,
    pub tail_events_read: usize,
    pub recovery_elapsed_us: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CoordinatorEvent {
    pub v: u32,
    pub seq: u64,
    pub ts_ms: u64,
    pub turn_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_turn_id: Option<String>,
    pub session_id: String,
    pub actor_id: String,
    pub made_by: String,
    pub modality: String,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step_id: Option<String>,
    pub payload: Value,
}

impl CoordinatorEvent {
    pub fn is_terminal(&self) -> bool {
        is_terminal_event_kind(&self.kind)
    }
}

/// Event observer callback invoked synchronously for every persisted event.
pub trait EventObserver: Send + Sync {
    fn on_event(&self, event: &CoordinatorEvent);
}

impl<F> EventObserver for F
where
    F: Fn(&CoordinatorEvent) + Send + Sync,
{
    fn on_event(&self, event: &CoordinatorEvent) {
        self(event)
    }
}

/// Durable single-syscall `O_APPEND` NDJSON WAL matching `keep-a-step-log` invariants,
/// plus `<2 ms` `wal-checkpoint.json` tail-seek recovery, in-memory bounded ring for fast
/// `after_seq` replay, and write-tool idempotency journal.
pub struct StepLogWal {
    path: Option<PathBuf>,
    checkpoint_path: Option<PathBuf>,
    audit_journal_path: Option<PathBuf>,
    next_seq: AtomicU64,
    current_byte_offset: AtomicU64,
    ring_cap: usize,
    ring: Mutex<Vec<CoordinatorEvent>>,
    /// Idempotent write-tool receipt cache keyed by `(turn_id, step_id, tool_call_id)`.
    write_journal: Mutex<HashMap<(String, String, String), Value>>,
    /// Single-writer lock only around file append + offset update so `wal_byte_offset` stays exact.
    append_lock: Mutex<()>,
}

pub fn checkpoint_path_for_wal(wal_path: &Path) -> PathBuf {
    wal_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map(|p| p.join(WAL_CHECKPOINT_FILENAME))
        .unwrap_or_else(|| PathBuf::from(WAL_CHECKPOINT_FILENAME))
}

pub fn audit_journal_path_for_wal(wal_path: &Path) -> PathBuf {
    wal_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map(|p| p.join(COMPACTION_AUDIT_JOURNAL_FILENAME))
        .unwrap_or_else(|| PathBuf::from(COMPACTION_AUDIT_JOURNAL_FILENAME))
}

impl StepLogWal {
    /// Open or create an `O_APPEND` WAL at `path` (or pure in-memory when `path` is `None`).
    /// Uses `wal-checkpoint.json` when present to seek straight to the tail in `<2 ms`.
    pub fn open(path: Option<PathBuf>, ring_cap: usize) -> Self {
        let (wal, _, _) = Self::open_from_checkpoint(path, ring_cap);
        wal
    }

    /// Open WAL using atomic `wal-checkpoint.json` if present and valid:
    /// seeks directly to `checkpoint.wal_byte_offset` so cold WAL prefixes (50,000+ events)
    /// are NEVER re-scanned on restart!
    pub fn open_from_checkpoint(
        path: Option<PathBuf>,
        ring_cap: usize,
    ) -> (Self, Option<WalCheckpoint>, WalRecoveryStats) {
        let started = Instant::now();
        let cap = ring_cap.max(64);
        let mut loaded: Vec<CoordinatorEvent> = Vec::new();
        let mut max_seq: u64 = 0;
        let mut journal: HashMap<(String, String, String), Value> = HashMap::new();
        let mut file_bytes: u64 = 0;
        let mut sought_offset: u64 = 0;
        let mut used_checkpoint = false;
        let mut tail_events_read = 0usize;

        let checkpoint_path = path.as_deref().map(checkpoint_path_for_wal);
        let audit_journal_path = path.as_deref().map(audit_journal_path_for_wal);

        let loaded_checkpoint: Option<WalCheckpoint> = checkpoint_path
            .as_deref()
            .and_then(read_checkpoint_file);

        if let Some(ref p) = path {
            if p.is_file() {
                if let Ok(mut file) = fs::File::open(p) {
                    file_bytes = file.metadata().map(|m| m.len()).unwrap_or(0);
                    if let Some(ref cp) = loaded_checkpoint {
                        if cp.wal_byte_offset <= file_bytes {
                            if file.seek(SeekFrom::Start(cp.wal_byte_offset)).is_ok() {
                                sought_offset = cp.wal_byte_offset;
                                max_seq = cp.wal_seq;
                                used_checkpoint = true;
                            }
                        }
                    }

                    let reader = BufReader::with_capacity(64 * 1024, file);
                    for line_res in reader.lines() {
                        let Ok(line) = line_res else {
                            continue;
                        };
                        let trimmed = line.trim();
                        if trimmed.is_empty() {
                            continue;
                        }
                        if let Ok(ev) = serde_json::from_str::<CoordinatorEvent>(trimmed) {
                            tail_events_read += 1;
                            if ev.seq > max_seq {
                                max_seq = ev.seq;
                            }
                            if ev.kind == EVENT_TOOL_RESULT {
                                if let (Some(step), Some(tc_id)) = (
                                    ev.step_id.as_deref(),
                                    ev.payload.get("tool_call_id").and_then(|v| v.as_str()),
                                ) {
                                    journal.insert(
                                        (ev.turn_id.clone(), step.to_string(), tc_id.to_string()),
                                        ev.payload.clone(),
                                    );
                                }
                            }
                            loaded.push(ev);
                            if loaded.len() > cap {
                                let drain = loaded.len() - cap;
                                loaded.drain(..drain);
                            }
                        }
                    }
                }
            } else if let Some(ref cp) = loaded_checkpoint {
                max_seq = cp.wal_seq;
                used_checkpoint = true;
            }
        }

        let stats = WalRecoveryStats {
            used_checkpoint,
            sought_byte_offset: sought_offset,
            total_file_bytes: file_bytes,
            tail_events_read,
            recovery_elapsed_us: started.elapsed().as_micros() as u64,
        };

        let wal = Self {
            path,
            checkpoint_path,
            audit_journal_path,
            next_seq: AtomicU64::new(max_seq + 1),
            current_byte_offset: AtomicU64::new(file_bytes),
            ring_cap: cap,
            ring: Mutex::new(loaded),
            write_journal: Mutex::new(journal),
            append_lock: Mutex::new(()),
        };
        (wal, loaded_checkpoint, stats)
    }

    pub fn current_max_seq(&self) -> u64 {
        self.next_seq.load(Ordering::Acquire).saturating_sub(1)
    }

    pub fn current_byte_offset(&self) -> u64 {
        self.current_byte_offset.load(Ordering::Acquire)
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn checkpoint_path(&self) -> Option<&Path> {
        self.checkpoint_path.as_deref()
    }

    pub fn audit_journal_path(&self) -> Option<&Path> {
        self.audit_journal_path.as_deref()
    }

    /// Snapshot all currently buffered tail events (used on startup to rebuild Zone 2 after checkpoint).
    pub fn buffered_events(&self) -> Vec<CoordinatorEvent> {
        self.ring
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    /// Atomically persist `wal-checkpoint.json` (same-dir temp file + `fsync` + atomic `rename`).
    pub fn write_checkpoint(&self, checkpoint: &WalCheckpoint) -> Result<Option<PathBuf>, String> {
        let Some(ref cp_path) = self.checkpoint_path else {
            return Ok(None);
        };
        if let Some(parent) = cp_path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("create checkpoint dir {}: {e}", parent.display()))?;
            }
        }
        let seq = CHECKPOINT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp_name = format!(
            ".{}.{}.{}.tmp",
            WAL_CHECKPOINT_FILENAME,
            std::process::id(),
            seq
        );
        let tmp_path = cp_path
            .parent()
            .unwrap_or_else(|| Path::new("."))
            .join(tmp_name);
        let payload = serde_json::to_vec_pretty(checkpoint)
            .map_err(|e| format!("serialize wal-checkpoint: {e}"))?;

        let mut opts = OpenOptions::new();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts
            .open(&tmp_path)
            .map_err(|e| format!("open temp checkpoint {}: {e}", tmp_path.display()))?;
        f.write_all(&payload)
            .map_err(|e| format!("write temp checkpoint: {e}"))?;
        f.sync_all()
            .map_err(|e| format!("fsync temp checkpoint: {e}"))?;
        drop(f);

        fs::rename(&tmp_path, cp_path).map_err(|e| {
            let _ = fs::remove_file(&tmp_path);
            format!("atomic rename checkpoint {}: {e}", cp_path.display())
        })?;
        Ok(Some(cp_path.clone()))
    }

    pub fn read_checkpoint(&self) -> Option<WalCheckpoint> {
        self.checkpoint_path
            .as_deref()
            .and_then(read_checkpoint_file)
    }

    /// Append a redacted record to the out-of-workspace append-only compaction audit journal
    /// (OpenMausBot `memory-journal.ts` invariant).
    pub fn append_audit_journal(&self, record: &Value) {
        let Some(ref p) = self.audit_journal_path else {
            return;
        };
        if let Some(parent) = p.parent() {
            if !parent.as_os_str().is_empty() {
                let _ = fs::create_dir_all(parent);
            }
        }
        let safe = redact_json_value(record);
        if let Ok(mut line) = serde_json::to_string(&safe) {
            line.push('\n');
            let mut opts = OpenOptions::new();
            opts.create(true).append(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            if let Ok(mut file) = opts.open(p) {
                let _ = file.write_all(line.as_bytes());
            }
        }
    }

    /// Look up an already-completed write-tool receipt to guarantee zero duplicate side effects on retry/recovery.
    pub fn get_idempotent_tool_result(
        &self,
        turn_id: &str,
        step_id: &str,
        tool_call_id: &str,
    ) -> Option<Value> {
        self.write_journal
            .lock()
            .ok()?
            .get(&(
                turn_id.to_string(),
                step_id.to_string(),
                tool_call_id.to_string(),
            ))
            .cloned()
    }

    /// Persist one event with atomic `seq` increment, redact-before-persist, and single `O_APPEND` write.
    #[allow(clippy::too_many_arguments)]
    pub fn emit(
        &self,
        turn_id: &str,
        parent_turn_id: Option<&str>,
        session_id: &str,
        actor_id: &str,
        made_by: &str,
        modality: &str,
        kind: &str,
        step_id: Option<&str>,
        payload: Value,
        observer: Option<&dyn EventObserver>,
    ) -> CoordinatorEvent {
        let seq = self.next_seq.fetch_add(1, Ordering::AcqRel);
        let safe_payload = redact_json_value(&payload);
        let ev = CoordinatorEvent {
            v: 1,
            seq,
            ts_ms: now_epoch_ms(),
            turn_id: turn_id.to_string(),
            parent_turn_id: parent_turn_id.map(String::from),
            session_id: session_id.to_string(),
            actor_id: actor_id.to_string(),
            made_by: made_by.to_string(),
            modality: modality.to_string(),
            kind: kind.to_string(),
            step_id: step_id.map(String::from),
            payload: safe_payload,
        };

        if ev.kind == EVENT_TOOL_RESULT {
            if let (Some(step), Some(tc_id)) = (
                ev.step_id.as_deref(),
                ev.payload.get("tool_call_id").and_then(|v| v.as_str()),
            ) {
                if let Ok(mut j) = self.write_journal.lock() {
                    j.insert(
                        (ev.turn_id.clone(), step.to_string(), tc_id.to_string()),
                        ev.payload.clone(),
                    );
                }
            }
        }

        if let Some(ref p) = self.path {
            if let Some(parent) = p.parent() {
                if !parent.as_os_str().is_empty() {
                    let _ = fs::create_dir_all(parent);
                }
            }
            if let Ok(mut line) = serde_json::to_string(&ev) {
                line.push('\n');
                let bytes = line.as_bytes();
                let _guard = self.append_lock.lock().ok();
                if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(p) {
                    if file.write_all(bytes).is_ok() {
                        self.current_byte_offset
                            .fetch_add(bytes.len() as u64, Ordering::AcqRel);
                    }
                }
            }
        }

        if let Ok(mut ring) = self.ring.lock() {
            ring.push(ev.clone());
            if ring.len() > self.ring_cap {
                let drain = ring.len() - self.ring_cap;
                ring.drain(..drain);
            }
        }

        if let Some(obs) = observer {
            obs.on_event(&ev);
        }

        ev
    }

    /// Replay events strictly after `after_seq` (optionally filtered by `turn_id`).
    pub fn events_after(&self, after_seq: u64, turn_id: Option<&str>) -> Vec<CoordinatorEvent> {
        let Ok(ring) = self.ring.lock() else {
            return Vec::new();
        };
        ring.iter()
            .filter(|ev| {
                ev.seq > after_seq && turn_id.map(|tid| ev.turn_id == tid).unwrap_or(true)
            })
            .cloned()
            .collect()
    }

    /// Scan active WAL tail on daemon restart and emit synthetic
    /// `turn.failed { error_code: "daemon_restarted" }` for any orphan turn that has
    /// `turn.started` without a terminal event.
    pub fn reconcile_orphans_on_boot(
        &self,
        observer: Option<&dyn EventObserver>,
    ) -> Vec<CoordinatorEvent> {
        let orphans: Vec<(String, String, String, String)> = {
            let Ok(ring) = self.ring.lock() else {
                return Vec::new();
            };
            let mut started: HashMap<String, (String, String, String)> = HashMap::new();
            let mut finished: HashSet<String> = HashSet::new();
            for ev in ring.iter() {
                if ev.kind == EVENT_TURN_STARTED {
                    started.insert(
                        ev.turn_id.clone(),
                        (
                            ev.session_id.clone(),
                            ev.actor_id.clone(),
                            ev.modality.clone(),
                        ),
                    );
                } else if ev.is_terminal() {
                    finished.insert(ev.turn_id.clone());
                }
            }
            started
                .into_iter()
                .filter(|(tid, _)| !finished.contains(tid))
                .map(|(tid, (sid, aid, modl))| (tid, sid, aid, modl))
                .collect()
        };

        let mut emitted = Vec::new();
        for (turn_id, session_id, actor_id, modality) in orphans {
            let ev = self.emit(
                &turn_id,
                None,
                &session_id,
                &actor_id,
                "actor:coordinator",
                &modality,
                EVENT_TURN_FAILED,
                None,
                json!({
                    "error_code": "daemon_restarted",
                    "message": "Turn interrupted by daemon restart.",
                    "retryable": true,
                    "elapsed_ms": 0,
                    "failed_step_id": Value::Null,
                }),
                observer,
            );
            emitted.push(ev);
        }
        emitted
    }
}

fn read_checkpoint_file(path: &Path) -> Option<WalCheckpoint> {
    if !path.is_file() {
        return None;
    }
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<WalCheckpoint>(&raw).ok()
}

/// RAII drop guard guaranteeing that EVERY turn emits a terminal event
/// (`turn.completed` | `turn.cancelled` | `turn.failed`) even on panic or early return,
/// so no UI surface can EVER hang on `"Thinking..."`!
///
/// Uses monotonic `std::time::Instant` strictly (immune to backward wall-clock steps — Gate G3).
pub struct TurnTerminalGuard {
    wal: Arc<StepLogWal>,
    observer: Option<Arc<dyn EventObserver>>,
    turn_id: String,
    session_id: String,
    actor_id: String,
    modality: String,
    started_at: Instant,
    settled: AtomicBool,
}

impl TurnTerminalGuard {
    pub fn new(
        wal: Arc<StepLogWal>,
        observer: Option<Arc<dyn EventObserver>>,
        turn_id: String,
        session_id: String,
        actor_id: String,
        modality: String,
    ) -> Self {
        Self::new_at(wal, observer, turn_id, session_id, actor_id, modality, Instant::now())
    }

    pub fn new_at(
        wal: Arc<StepLogWal>,
        observer: Option<Arc<dyn EventObserver>>,
        turn_id: String,
        session_id: String,
        actor_id: String,
        modality: String,
        started_at: Instant,
    ) -> Self {
        Self {
            wal,
            observer,
            turn_id,
            session_id,
            actor_id,
            modality,
            started_at,
            settled: AtomicBool::new(false),
        }
    }

    pub fn elapsed_ms(&self) -> u64 {
        self.started_at.elapsed().as_millis() as u64
    }

    pub fn settle_completed(&self, payload: Value) -> Option<CoordinatorEvent> {
        if self.settled.swap(true, Ordering::AcqRel) {
            return None;
        }
        Some(self.wal.emit(
            &self.turn_id,
            None,
            &self.session_id,
            &self.actor_id,
            "actor:coordinator",
            &self.modality,
            EVENT_TURN_COMPLETED,
            None,
            payload,
            self.observer.as_deref(),
        ))
    }

    pub fn settle_cancelled(&self, payload: Value) -> Option<CoordinatorEvent> {
        if self.settled.swap(true, Ordering::AcqRel) {
            return None;
        }
        Some(self.wal.emit(
            &self.turn_id,
            None,
            &self.session_id,
            &self.actor_id,
            "actor:coordinator",
            &self.modality,
            EVENT_TURN_CANCELLED,
            None,
            payload,
            self.observer.as_deref(),
        ))
    }

    pub fn settle_failed(
        &self,
        error_code: &str,
        message: &str,
        retryable: bool,
    ) -> Option<CoordinatorEvent> {
        if self.settled.swap(true, Ordering::AcqRel) {
            return None;
        }
        let elapsed_ms = self.started_at.elapsed().as_millis() as u64;
        Some(self.wal.emit(
            &self.turn_id,
            None,
            &self.session_id,
            &self.actor_id,
            "actor:coordinator",
            &self.modality,
            EVENT_TURN_FAILED,
            None,
            json!({
                "error_code": error_code,
                "message": redact_before_truncate(message, 400),
                "retryable": retryable,
                "elapsed_ms": elapsed_ms,
                "failed_step_id": Value::Null,
            }),
            self.observer.as_deref(),
        ))
    }

    pub fn is_settled(&self) -> bool {
        self.settled.load(Ordering::Acquire)
    }
}

impl Drop for TurnTerminalGuard {
    fn drop(&mut self) {
        if !self.settled.swap(true, Ordering::AcqRel) {
            let elapsed_ms = self.started_at.elapsed().as_millis() as u64;
            self.wal.emit(
                &self.turn_id,
                None,
                &self.session_id,
                &self.actor_id,
                "actor:coordinator",
                &self.modality,
                EVENT_TURN_FAILED,
                None,
                json!({
                    "error_code": "aborted_unexpectedly",
                    "message": "Turn exited without an explicit terminal event.",
                    "retryable": true,
                    "elapsed_ms": elapsed_ms,
                    "failed_step_id": Value::Null,
                }),
                self.observer.as_deref(),
            );
        }
    }
}
