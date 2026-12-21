//! Live job progress watcher, sequenced JSONL event store, and canonical step-log SQL builder
//! (`watch_controller.py` + `event_store.py` + `step_log.py` 100% parity).

use crate::errors::{StepLogError, StepLogErrorCode, StepLogResult};
use crate::progress_tab::{progress_switch_in, progress_switch_is_on, progress_switch_set_on};
use crate::{
    append_event, append_ndjson_value, load_events, read_step_day, sql_literal, EventAppendRequest,
    EventLoadRequest, ReadDayRequest, StepRow,
};
use chrono::Utc;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, VecDeque};
use std::fs::{self, File};
use std::io::Write;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

static WATCH_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

pub const DEFAULT_STEP_LOG_JSON: &str = include_str!("../../../read-data/step-log.json");

pub const SILENT_AFTER_S: f64 = 60.0;
pub const TICK_S: f64 = 5.0;
pub const FAILED_WORDS: &[&str] = &[
    "failed",
    "refused",
    "did not",
    "could not",
    "error",
    "timed out",
    "not run",
];

fn url_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)https?://(?:www\.)?([^/\s]+)[^\s]*").unwrap())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LocalLogConfig {
    #[serde(default = "default_step_log_filename")]
    pub filename: String,
    #[serde(default = "default_outcome_done")]
    pub default_outcome: String,
}

fn default_step_log_filename() -> String {
    "step-log.jsonl".to_string()
}
fn default_outcome_done() -> String {
    "done".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventStoreConfig {
    #[serde(default = "default_watch_subdir")]
    pub subdir: String,
    #[serde(default = "default_events_filename")]
    pub filename: String,
    #[serde(default = "default_keep_mem")]
    pub keep_in_memory: usize,
    #[serde(default = "default_max_chars")]
    pub max_text_chars: usize,
}

fn default_watch_subdir() -> String {
    "watch".to_string()
}
fn default_events_filename() -> String {
    "events.jsonl".to_string()
}
fn default_keep_mem() -> usize {
    5000
}
fn default_max_chars() -> usize {
    400
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StepLogDataConfig {
    pub database: String,
    pub table: String,
    #[serde(default)]
    pub migration: String,
    pub local_log: LocalLogConfig,
    pub event_store: EventStoreConfig,
}

pub fn default_step_log_data() -> &'static StepLogDataConfig {
    static CFG: OnceLock<StepLogDataConfig> = OnceLock::new();
    CFG.get_or_init(|| {
        serde_json::from_str::<StepLogDataConfig>(DEFAULT_STEP_LOG_JSON)
            .expect("shipped read-data/step-log.json must parse")
    })
}

/// Make a task title or status line safe to read aloud: never spell out raw URLs or long prompts.
pub fn clean_for_speech(text: &str, max_chars: usize) -> String {
    let stripped = url_re().replace_all(text, "$1");
    let mut cleaned: String = stripped.split_whitespace().collect::<Vec<_>>().join(" ");
    if cleaned.chars().count() > max_chars {
        let mut cut: String = cleaned.chars().take(max_chars).collect();
        for sep in [". ", "! ", "? ", "; ", ", "] {
            if let Some(byte_idx) = cut.rfind(sep) {
                let char_pos = cut[..byte_idx].chars().count();
                if char_pos >= 24 {
                    cut.truncate(byte_idx);
                    break;
                }
            }
        }
        cleaned = cut
            .trim_end_matches(|c| matches!(c, ' ' | ',' | ';' | ':' | '-'))
            .to_string();
    }
    cleaned
}

// ------------------------------------------------------------------ StepLog SQL Builder (`step_log.py`)

pub struct StepLogSqlBuilder {
    pub table: String,
}

impl StepLogSqlBuilder {
    pub fn new(table: Option<&str>) -> Self {
        Self {
            table: table
                .unwrap_or(&default_step_log_data().table)
                .to_string(),
        }
    }

    pub fn build_insert_sql(
        &self,
        at_iso: &str,
        day: &str,
        agent: &str,
        step: &str,
        point: Option<[f64; 2]>,
        outcome: &str,
        error: &str,
        reason: &str,
    ) -> String {
        let (px, py) = match point {
            Some([x, y]) => (json!(x), json!(y)),
            None => (Value::Null, Value::Null),
        };
        format!(
            "INSERT INTO {} (at, day, agent, step, point_x, point_y, outcome, error, reason) VALUES ({}, {}, {}, {}, {}, {}, {}, {}, {})",
            self.table,
            sql_literal(&json!(at_iso)),
            sql_literal(&json!(day)),
            sql_literal(&json!(agent)),
            sql_literal(&json!(step)),
            sql_literal(&px),
            sql_literal(&py),
            sql_literal(&json!(outcome)),
            sql_literal(&json!(error)),
            sql_literal(&json!(reason)),
        )
    }

    pub fn build_read_day_sql(&self, day: &str) -> String {
        format!(
            "SELECT coalesce(json_agg(r ORDER BY r.at), '[]'::json) FROM (SELECT at, agent, step, \
            CASE WHEN point_x IS NULL THEN NULL ELSE json_build_array(point_x, point_y) END AS point, \
            outcome, error, reason FROM {} WHERE day = {}) r",
            self.table,
            sql_literal(&json!(day))
        )
    }
}

// ------------------------------------------------------------------ Concrete StepLog + LocalFallback + ResilientStepLog (`step_log.py`)

/// Pluggable SQL executor for `StepLog` (mirrors `step_log.py::psql_runner` and test doubles).
pub trait SqlExecutor: Send + Sync {
    fn run_sql(&self, sql: &str) -> StepLogResult<String>;
}

/// Concrete vault-backed `psql` executor matching `step_log.py::psql_runner`:
/// streams the connection credential from `reader_script` on stdin into `helper_script`
/// running `psql service=<database> -X -v ON_ERROR_STOP=1 -At -c <sql>` without shell interpolation.
#[derive(Debug, Clone)]
pub struct PsqlCommandExecutor {
    pub database: String,
    pub reader_script: PathBuf,
    pub helper_script: PathBuf,
}

impl PsqlCommandExecutor {
    pub fn new(
        database: impl Into<String>,
        reader_script: impl Into<PathBuf>,
        helper_script: impl Into<PathBuf>,
    ) -> Self {
        Self {
            database: database.into(),
            reader_script: reader_script.into(),
            helper_script: helper_script.into(),
        }
    }
}

impl SqlExecutor for PsqlCommandExecutor {
    fn run_sql(&self, sql: &str) -> StepLogResult<String> {
        let secret_out = Command::new("sh")
            .arg(&self.reader_script)
            .arg("read")
            .arg(format!("{}-connection", self.database))
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output()
            .map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::IoError,
                    "psql_reader_spawn_failed",
                    format!("failed spawning credential reader: {e}"),
                )
            })?;
        if !secret_out.status.success() {
            let stderr = String::from_utf8_lossy(&secret_out.stderr);
            return Err(StepLogError::new(
                StepLogErrorCode::IoError,
                "psql_reader_failed",
                format!("credential reader exited with {}: {}", secret_out.status, stderr.trim()),
            ));
        }

        let mut child = Command::new("python3")
            .arg("-I")
            .arg(&self.helper_script)
            .arg("psql")
            .arg(format!("service={}", self.database))
            .arg("-X")
            .arg("-v")
            .arg("ON_ERROR_STOP=1")
            .arg("-At")
            .arg("-c")
            .arg(sql)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::IoError,
                    "psql_helper_spawn_failed",
                    format!("failed spawning psql helper: {e}"),
                )
            })?;

        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(&secret_out.stdout).map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::IoError,
                    "psql_stdin_write_failed",
                    format!("failed piping secret to psql helper: {e}"),
                )
            })?;
        }
        let out = child.wait_with_output().map_err(|e| {
            StepLogError::new(
                StepLogErrorCode::IoError,
                "psql_wait_failed",
                format!("failed waiting on psql helper: {e}"),
            )
        })?;
        if !out.status.success() {
            let stderr = String::from_utf8_lossy(&out.stderr);
            return Err(StepLogError::new(
                StepLogErrorCode::IoError,
                "psql_query_failed",
                format!("psql exited with {}: {}", out.status, stderr.trim()),
            ));
        }
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    }
}

/// Primary SQL-backed step log (`step_log.py::StepLog` parity).
pub struct StepLog<E: SqlExecutor> {
    pub builder: StepLogSqlBuilder,
    pub executor: E,
}

impl<E: SqlExecutor> StepLog<E> {
    pub fn new(executor: E, table: Option<&str>) -> Self {
        Self {
            builder: StepLogSqlBuilder::new(table),
            executor,
        }
    }

    pub fn keep(
        &self,
        agent: &str,
        step: &str,
        point: Option<[f64; 2]>,
        outcome: &str,
        error: &str,
        reason: &str,
        at_iso: Option<&str>,
    ) -> StepLogResult<()> {
        let now = Utc::now();
        let at_str = at_iso
            .map(String::from)
            .unwrap_or_else(|| now.to_rfc3339_opts(chrono::SecondsFormat::Millis, true));
        let day: String = if at_str.chars().count() >= 10 {
            at_str.chars().take(10).collect()
        } else {
            now.format("%Y-%m-%d").to_string()
        };
        let sql = self.builder.build_insert_sql(
            &at_str, &day, agent, step, point, outcome, error, reason,
        );
        self.executor.run_sql(&sql)?;
        Ok(())
    }

    pub fn read_day(&self, day: &str) -> StepLogResult<Vec<StepRow>> {
        let sql = self.builder.build_read_day_sql(day);
        let raw = self.executor.run_sql(&sql)?;
        if raw.trim().is_empty() {
            return Ok(Vec::new());
        }
        serde_json::from_str::<Vec<StepRow>>(&raw).map_err(|e| {
            StepLogError::new(
                StepLogErrorCode::SerializationError,
                "step_log_sql_parse_failed",
                format!("failed parsing read_day JSON from SQL executor: {e}"),
            )
        })
    }
}

/// Local NDJSON fallback step log (`step_log.py::LocalStepLog` parity).
#[derive(Debug, Clone)]
pub struct LocalFallbackStepLog {
    pub path: PathBuf,
    pub default_outcome: String,
}

impl LocalFallbackStepLog {
    pub fn new(path: impl Into<PathBuf>, default_outcome: Option<&str>) -> Self {
        Self {
            path: path.into(),
            default_outcome: default_outcome
                .unwrap_or(&default_step_log_data().local_log.default_outcome)
                .to_string(),
        }
    }

    pub fn keep(
        &self,
        agent: &str,
        step: &str,
        point: Option<[f64; 2]>,
        outcome: &str,
        error: &str,
        reason: &str,
        at_iso: Option<&str>,
    ) -> StepLogResult<usize> {
        let now = Utc::now();
        let at_str = at_iso
            .map(String::from)
            .unwrap_or_else(|| now.to_rfc3339_opts(chrono::SecondsFormat::Millis, true));
        let day: String = if at_str.chars().count() >= 10 {
            at_str.chars().take(10).collect()
        } else {
            now.format("%Y-%m-%d").to_string()
        };
        let row = json!({
            "at": at_str,
            "day": day,
            "agent": agent,
            "step": step,
            "point": point,
            "outcome": if outcome.is_empty() { self.default_outcome.as_str() } else { outcome },
            "error": error,
            "reason": reason,
        });
        append_ndjson_value(&self.path.to_string_lossy(), &row).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "local_step_log_append_failed", e)
        })
    }

    pub fn read_day(&self, day: &str) -> StepLogResult<Vec<StepRow>> {
        let resp = read_step_day(&ReadDayRequest {
            path: self.path.to_string_lossy().to_string(),
            day: day.to_string(),
            default_outcome: self.default_outcome.clone(),
        })
        .map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "local_step_log_read_failed", e)
        })?;
        Ok(resp.rows)
    }
}

/// Primary-with-local-fallback step log (`step_log.py::FallbackStepLog` / `ResilientStepLog`).
pub struct ResilientStepLog<E: SqlExecutor> {
    pub primary: StepLog<E>,
    pub fallback: LocalFallbackStepLog,
}

#[derive(Debug, Clone, Serialize)]
pub struct ResilientKeepOutcome {
    pub used_fallback: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub primary_error: Option<String>,
}

impl<E: SqlExecutor> ResilientStepLog<E> {
    pub fn new(primary: StepLog<E>, fallback: LocalFallbackStepLog) -> Self {
        Self { primary, fallback }
    }

    pub fn keep(
        &self,
        agent: &str,
        step: &str,
        point: Option<[f64; 2]>,
        outcome: &str,
        error: &str,
        reason: &str,
        at_iso: Option<&str>,
    ) -> StepLogResult<ResilientKeepOutcome> {
        match self
            .primary
            .keep(agent, step, point, outcome, error, reason, at_iso)
        {
            Ok(()) => Ok(ResilientKeepOutcome {
                used_fallback: false,
                primary_error: None,
            }),
            Err(primary_err) => {
                self.fallback
                    .keep(agent, step, point, outcome, error, reason, at_iso)?;
                Ok(ResilientKeepOutcome {
                    used_fallback: true,
                    primary_error: Some(primary_err.message),
                })
            }
        }
    }

    pub fn read_day(&self, day: &str) -> StepLogResult<(Vec<StepRow>, bool)> {
        match self.primary.read_day(day) {
            Ok(rows) => Ok((rows, false)),
            Err(_) => {
                let rows = self.fallback.read_day(day)?;
                Ok((rows, true))
            }
        }
    }
}

// ------------------------------------------------------------------ Stateful EventStore (`event_store.py`)

pub struct EventStore {
    pub path: PathBuf,
    keep_in_memory: usize,
    max_text_chars: usize,
    events: VecDeque<Value>,
    mono_by_seq: BTreeMap<i64, f64>,
    seq: i64,
}

impl EventStore {
    pub fn open(data_dir: impl AsRef<Path>, cfg: Option<&EventStoreConfig>) -> StepLogResult<Self> {
        let ec = cfg.unwrap_or(&default_step_log_data().event_store);
        let folder = data_dir.as_ref().join(&ec.subdir);
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true).mode(0o700);
        builder.create(&folder).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "mkdir_failed", e.to_string())
        })?;
        let path = folder.join(&ec.filename);
        let mut store = Self {
            path: path.clone(),
            keep_in_memory: ec.keep_in_memory.max(1),
            max_text_chars: ec.max_text_chars.max(1),
            events: VecDeque::new(),
            mono_by_seq: BTreeMap::new(),
            seq: 0,
        };
        if path.exists() {
            let loaded = load_events(&EventLoadRequest {
                path: path.to_string_lossy().to_string(),
                keep_in_memory: store.keep_in_memory,
            })
            .map_err(|e| StepLogError::new(StepLogErrorCode::IoError, "event_load_failed", e))?;
            store.seq = loaded.max_seq;
            store.events = loaded.events.into_iter().collect();
        }
        Ok(store)
    }

    pub fn add(
        &mut self,
        job: &str,
        kind: &str,
        text: &str,
        ok: Option<bool>,
        mono_now: f64,
    ) -> StepLogResult<Value> {
        self.seq += 1;
        let at_iso = Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
        let resp = append_event(&EventAppendRequest {
            path: self.path.to_string_lossy().to_string(),
            seq: self.seq,
            ts: mono_now,
            at: at_iso,
            job: job.to_string(),
            kind: kind.to_string(),
            text: text.to_string(),
            ok,
            max_text_chars: self.max_text_chars,
        })
        .map_err(|e| StepLogError::new(StepLogErrorCode::IoError, "event_append_failed", e))?;
        self.mono_by_seq.insert(self.seq, mono_now);
        if self.events.len() == self.keep_in_memory {
            self.events.pop_front();
        }
        self.events.push_back(resp.event.clone());
        Ok(resp.event)
    }

    pub fn mono_for(&self, seq: i64) -> Option<f64> {
        self.mono_by_seq.get(&seq).copied()
    }

    pub fn read(&self, job: Option<&str>, after: i64) -> Vec<Value> {
        self.events
            .iter()
            .filter(|e| {
                let seq = e.get("seq").and_then(|v| v.as_i64()).unwrap_or(0);
                let job_match = match job {
                    None => true,
                    Some(j) => e.get("job").and_then(|v| v.as_str()) == Some(j),
                };
                seq > after && job_match
            })
            .cloned()
            .collect()
    }

    pub fn words_since(&self, seq: i64) -> Vec<Value> {
        self.read(Some(""), seq)
    }

    pub fn last_seq(&self) -> i64 {
        self.seq
    }
}

// ------------------------------------------------------------------ Watch Controller (`watch_controller.py`)

#[derive(Debug, Clone, Deserialize)]
pub struct TaskUpdate {
    pub task_id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub origin: String,
    #[serde(default)]
    pub notes: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct WatchEffect {
    pub emitted_links: Vec<(String, String)>,
    pub spoken_lines: Vec<String>,
    pub events_added: Vec<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct JobWatchState {
    notes: Vec<String>,
    started: bool,
    finished: bool,
    said_for: Option<i64>,
    last_mono: f64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PersistedWatchState {
    schema_version: u32,
    jobs: BTreeMap<String, JobWatchState>,
}

pub struct WatchController {
    pub data_dir: PathBuf,
    pub store: EventStore,
    state_path: PathBuf,
    jobs: BTreeMap<String, JobWatchState>,
}

impl WatchController {
    pub fn open(data_dir: impl AsRef<Path>) -> StepLogResult<Self> {
        let dir = data_dir.as_ref().to_path_buf();
        let store = EventStore::open(&dir, None)?;
        let state_path = dir
            .join(&default_step_log_data().event_store.subdir)
            .join("state.json");
        let mut jobs: BTreeMap<String, JobWatchState> = if state_path.exists() {
            let raw = fs::read_to_string(&state_path).map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::IoError,
                    "watch_state_read_failed",
                    e.to_string(),
                )
            })?;
            serde_json::from_str::<PersistedWatchState>(&raw)
                .map(|s| s.jobs)
                .unwrap_or_default()
        } else {
            BTreeMap::new()
        };

        // Reconstruct any job present in events.jsonl that is missing from state.json
        for ev in store.read(None, 0) {
            let Some(job) = ev
                .get("job")
                .and_then(|v| v.as_str())
                .filter(|j| !j.is_empty())
            else {
                continue;
            };
            let kind = ev.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            let text = ev.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let ts = ev.get("ts").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let entry = jobs.entry(job.to_string()).or_insert_with(|| JobWatchState {
                notes: Vec::new(),
                started: false,
                finished: false,
                said_for: None,
                last_mono: ts,
            });
            if kind == "started" {
                entry.started = true;
            } else if kind == "finished" {
                entry.finished = true;
            } else if matches!(kind, "check" | "failed") && !entry.notes.iter().any(|n| n == text) {
                entry.notes.push(text.to_string());
            }
            if kind != "silence" && ts > entry.last_mono {
                entry.last_mono = ts;
            }
        }

        Ok(Self {
            data_dir: dir,
            store,
            state_path,
            jobs,
        })
    }

    fn save_state(&self) -> StepLogResult<()> {
        if let Some(parent) = self.state_path.parent() {
            let mut builder = fs::DirBuilder::new();
            builder.recursive(true).mode(0o700);
            builder.create(parent).map_err(|e| {
                StepLogError::new(StepLogErrorCode::IoError, "mkdir_failed", e.to_string())
            })?;
        }
        let payload = PersistedWatchState {
            schema_version: 1,
            jobs: self.jobs.clone(),
        };
        let mut raw = serde_json::to_string_pretty(&payload).map_err(|e| {
            StepLogError::new(
                StepLogErrorCode::SerializationError,
                "watch_state_serialize_failed",
                e.to_string(),
            )
        })?;
        raw.push('\n');
        let seq = WATCH_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = self
            .state_path
            .with_extension(format!("wstate.{}.{}.tmp", std::process::id(), seq));
        let mut f = File::create(&tmp).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "tmp_create_failed", e.to_string())
        })?;
        f.write_all(raw.as_bytes()).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "tmp_write_failed", e.to_string())
        })?;
        f.sync_all().map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "tmp_fsync_failed", e.to_string())
        })?;
        drop(f);
        fs::rename(&tmp, &self.state_path).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            StepLogError::new(StepLogErrorCode::IoError, "rename_failed", e.to_string())
        })?;
        Ok(())
    }

    pub fn link(&self, job: &str) -> String {
        format!("/watch/{job}")
    }

    fn maybe_speak(&self, line: &str, out: &mut Vec<String>) {
        if progress_switch_is_on(&self.data_dir) {
            let spoken = clean_for_speech(line, 140);
            if !spoken.is_empty() {
                out.push(spoken);
            }
        }
    }

    pub fn on_task(&mut self, data: &TaskUpdate, mono_now: f64) -> StepLogResult<WatchEffect> {
        let mut emitted_links = Vec::new();
        let mut spoken_lines = Vec::new();
        let mut events_added = Vec::new();
        let job = data.task_id.clone();
        let spoken_title = clean_for_speech(&data.title, 72);

        if !self.jobs.contains_key(&job) {
            let past = self.store.read(Some(&job), 0);
            let past_notes: Vec<String> = past
                .iter()
                .filter(|e| matches!(e.get("kind").and_then(|v| v.as_str()), Some("check" | "failed")))
                .filter_map(|e| e.get("text").and_then(|v| v.as_str()).map(String::from))
                .collect();
            let started = past
                .iter()
                .any(|e| e.get("kind").and_then(|v| v.as_str()) == Some("started"));
            let finished = past
                .iter()
                .any(|e| e.get("kind").and_then(|v| v.as_str()) == Some("finished"));
            self.jobs.insert(
                job.clone(),
                JobWatchState {
                    notes: past_notes,
                    started,
                    finished,
                    said_for: None,
                    last_mono: mono_now,
                },
            );
            emitted_links.push((job.clone(), self.link(&job)));
        }

        let started_now = {
            let st = self.jobs.get_mut(&job).unwrap();
            if data.state == "active" && !st.started {
                st.started = true;
                st.last_mono = mono_now;
                true
            } else {
                false
            }
        };
        if started_now {
            events_added.push(self.store.add(&job, "started", &data.title, None, mono_now)?);
            if data.origin != "model" {
                self.maybe_speak(&format!("Started: {spoken_title}."), &mut spoken_lines);
            }
        }

        let new_notes: Vec<String> = {
            let prev = &self.jobs[&job].notes;
            if data.notes.len() >= prev.len() && data.notes[..prev.len()] == prev[..] {
                data.notes[prev.len()..].to_vec()
            } else {
                data.notes
                    .iter()
                    .filter(|n| !prev.contains(*n))
                    .cloned()
                    .collect()
            }
        };
        for note in &new_notes {
            let low = note.to_lowercase();
            let failed = FAILED_WORDS.iter().any(|w| low.contains(w));
            let kind = if failed { "failed" } else { "check" };
            events_added.push(self.store.add(&job, kind, note, Some(!failed), mono_now)?);
            if let Some(st) = self.jobs.get_mut(&job) {
                st.last_mono = mono_now;
            }
            if failed && data.origin != "model" {
                self.maybe_speak(note, &mut spoken_lines);
            }
        }
        if let Some(st) = self.jobs.get_mut(&job) {
            st.notes.extend(new_notes);
        }

        let finished_outcome = {
            let st = self.jobs.get_mut(&job).unwrap();
            if (data.state == "done" || data.state == "stopped") && !st.finished {
                st.finished = true;
                st.last_mono = mono_now;
                Some(if data.state == "stopped" {
                    "stopped"
                } else {
                    "finished"
                })
            } else {
                None
            }
        };
        if let Some(outcome) = finished_outcome {
            events_added.push(self.store.add(
                &job,
                "finished",
                &format!("{outcome}: {}", data.title),
                None,
                mono_now,
            )?);
            if data.origin != "model" {
                let cap = if outcome == "stopped" {
                    "Stopped"
                } else {
                    "Finished"
                };
                self.maybe_speak(&format!("{cap}: {spoken_title}."), &mut spoken_lines);
            }
        }

        self.save_state()?;

        Ok(WatchEffect {
            emitted_links,
            spoken_lines,
            events_added,
        })
    }

    pub fn heard(&mut self, text: &str, mono_now: f64) -> StepLogResult<(bool, Vec<String>)> {
        let line = text.trim();
        if line.is_empty() {
            return Ok((false, Vec::new()));
        }
        self.store.add("", "words", line, None, mono_now)?;
        let Some(on) = progress_switch_in(line) else {
            return Ok((false, Vec::new()));
        };
        progress_switch_set_on(&self.data_dir, on, line)?;
        let mut spoken = Vec::new();
        if on {
            self.maybe_speak("Progress on.", &mut spoken);
        }
        Ok((true, spoken))
    }

    pub fn silent_check(&mut self, mono_now: f64) -> StepLogResult<WatchEffect> {
        let mut spoken_lines = Vec::new();
        let mut events_added = Vec::new();
        let job_keys: Vec<String> = self.jobs.keys().cloned().collect();
        for job in job_keys {
            let (started, finished, said_for, fallback_mono) = {
                let st = &self.jobs[&job];
                (st.started, st.finished, st.said_for, st.last_mono)
            };
            if !started || finished {
                continue;
            }
            let real: Vec<Value> = self
                .store
                .read(Some(&job), 0)
                .into_iter()
                .filter(|e| e.get("kind").and_then(|v| v.as_str()) != Some("silence"))
                .collect();
            let Some(last) = real.last() else {
                continue;
            };
            let last_seq = last.get("seq").and_then(|v| v.as_i64()).unwrap_or(0);
            let last_text = last.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let last_mono = self
                .store
                .mono_for(last_seq)
                .or_else(|| last.get("ts").and_then(|v| v.as_f64()))
                .unwrap_or(fallback_mono);
            if mono_now - last_mono < SILENT_AFTER_S || said_for == Some(last_seq) {
                continue;
            }
            if let Some(st) = self.jobs.get_mut(&job) {
                st.said_for = Some(last_seq);
            }
            let msg = format!(
                "No new event for {} s. Last real event: {last_text}",
                SILENT_AFTER_S as i64
            );
            events_added.push(self.store.add(&job, "silence", &msg, None, mono_now)?);
            self.maybe_speak(
                &format!("No new event for a minute. Last event: {last_text}"),
                &mut spoken_lines,
            );
        }
        self.save_state()?;
        Ok(WatchEffect {
            emitted_links: Vec::new(),
            spoken_lines,
            events_added,
        })
    }
}

#[derive(Debug, Deserialize)]
pub struct WatchOpRequest {
    pub op: String, // "clean_speech" | "link" | "task" | "heard" | "silent_check" | "read_events" | "words_since"
    #[serde(default)]
    pub data_dir: Option<String>,
    #[serde(default)]
    pub text: String,
    #[serde(default = "default_speech_max")]
    pub max_chars: usize,
    #[serde(default)]
    pub task: Option<TaskUpdate>,
    #[serde(default)]
    pub job: Option<String>,
    #[serde(default)]
    pub after: i64,
    #[serde(default)]
    pub mono_now: f64,
}

fn default_speech_max() -> usize {
    80
}

pub fn handle_watch_op(req: &WatchOpRequest) -> Value {
    if req.op == "clean_speech" {
        return json!({ "ok": true, "cleaned": clean_for_speech(&req.text, req.max_chars) });
    }
    if req.op == "link" {
        let Some(job) = req.job.as_deref().map(str::trim).filter(|j| !j.is_empty()) else {
            return json!({
                "ok": false,
                "error": StepLogError::new(StepLogErrorCode::InvalidInput, "missing_job", "link op requires non-empty job")
            });
        };
        return json!({ "ok": true, "job": job, "link": format!("/watch/{job}") });
    }
    let Some(dir) = req.data_dir.as_deref() else {
        return json!({
            "ok": false,
            "error": StepLogError::new(StepLogErrorCode::InvalidInput, "missing_data_dir", "watch op requires data_dir")
        });
    };
    let mut watch = match WatchController::open(dir) {
        Ok(w) => w,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    match req.op.as_str() {
        "task" => match &req.task {
            Some(t) => match watch.on_task(t, req.mono_now) {
                Ok(eff) => json!({ "ok": true, "effect": eff, "last_seq": watch.store.last_seq() }),
                Err(e) => json!({ "ok": false, "error": e }),
            },
            None => json!({
                "ok": false,
                "error": StepLogError::new(StepLogErrorCode::InvalidInput, "missing_task", "task op requires task")
            }),
        },
        "heard" => match watch.heard(&req.text, req.mono_now) {
            Ok((toggled, spoken)) => json!({ "ok": true, "toggled": toggled, "spoken_lines": spoken }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "silent_check" => match watch.silent_check(req.mono_now) {
            Ok(eff) => json!({ "ok": true, "effect": eff, "last_seq": watch.store.last_seq() }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "read_events" => json!({
            "ok": true,
            "events": watch.store.read(req.job.as_deref(), req.after),
            "last_seq": watch.store.last_seq(),
        }),
        "words_since" => json!({
            "ok": true,
            "words": watch.store.words_since(req.after),
            "last_seq": watch.store.last_seq(),
        }),
        other => json!({
            "ok": false,
            "error": StepLogError::new(StepLogErrorCode::InvalidInput, "unknown_op", format!("unsupported watch op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn watch_controller_tracks_lifecycle_silence_speech_and_sql_builder() {
        let cleaned = clean_for_speech("Check https://www.example.com/a/b/c?x=1 right now", 80);
        assert_eq!(cleaned, "Check example.com right now");

        let dir = tempfile::tempdir().unwrap();
        let mut watch = WatchController::open(dir.path()).unwrap();

        let eff = watch
            .on_task(
                &TaskUpdate {
                    task_id: "job-1".into(),
                    title: "Build release".into(),
                    state: "active".into(),
                    origin: "user".into(),
                    notes: vec!["compiling crate".into(), "lint failed on line 5".into()],
                },
                100.0,
            )
            .unwrap();
        assert_eq!(eff.emitted_links, vec![("job-1".into(), "/watch/job-1".into())]);
        assert_eq!(eff.events_added.len(), 3); // started + check + failed
        assert_eq!(eff.spoken_lines.len(), 2); // Started + failed note

        // Silence check after 65s fires once
        let sil1 = watch.silent_check(165.0).unwrap();
        assert_eq!(sil1.events_added.len(), 1);
        let sil2 = watch.silent_check(200.0).unwrap();
        assert!(sil2.events_added.is_empty()); // no duplicate alert for same seq

        // Spoken toggle turns off progress speech
        let (toggled, _) = watch.heard("stop progress please", 205.0).unwrap();
        assert!(toggled);
        let fin = watch
            .on_task(
                &TaskUpdate {
                    task_id: "job-1".into(),
                    title: "Build release".into(),
                    state: "done".into(),
                    origin: "user".into(),
                    notes: vec!["compiling crate".into(), "lint failed on line 5".into()],
                },
                210.0,
            )
            .unwrap();
        assert!(fin.spoken_lines.is_empty());

        // StepLogSqlBuilder escapes quotes safely
        let sb = StepLogSqlBuilder::new(None);
        let sql = sb.build_insert_sql("2026-12-20T12:00:00Z", "2026-12-20", "Neon", "click 'Save'", Some([1.0, 2.0]), "done", "", "ok");
        assert!(sql.contains("INSERT INTO room_steps"));
        assert!(sql.contains("'click ''Save'''"));
    }

    #[test]
    fn ffi_handle_watch_op_persists_silent_check_state_and_exposes_link() {
        let dir = tempfile::tempdir().unwrap();
        let data_dir = dir.path().to_string_lossy().to_string();

        // Link op works without requiring data_dir
        let link_res = handle_watch_op(&WatchOpRequest {
            op: "link".into(),
            data_dir: None,
            text: String::new(),
            max_chars: 80,
            task: None,
            job: Some("job-99".into()),
            after: 0,
            mono_now: 0.0,
        });
        assert_eq!(link_res["ok"], true);
        assert_eq!(link_res["link"], "/watch/job-99");

        // Start a task in FFI call #1
        let start_res = handle_watch_op(&WatchOpRequest {
            op: "task".into(),
            data_dir: Some(data_dir.clone()),
            text: String::new(),
            max_chars: 80,
            task: Some(TaskUpdate {
                task_id: "job-99".into(),
                title: "Sync cluster".into(),
                state: "active".into(),
                origin: "user".into(),
                notes: vec!["step 1 ok".into()],
            }),
            job: None,
            after: 0,
            mono_now: 100.0,
        });
        assert_eq!(start_res["ok"], true);

        // Separate FFI call #2: silent_check at +65s fires exactly once
        let sil1 = handle_watch_op(&WatchOpRequest {
            op: "silent_check".into(),
            data_dir: Some(data_dir.clone()),
            text: String::new(),
            max_chars: 80,
            task: None,
            job: None,
            after: 0,
            mono_now: 165.0,
        });
        assert_eq!(sil1["ok"], true);
        assert_eq!(sil1["effect"]["events_added"].as_array().unwrap().len(), 1);

        // Separate FFI call #3: silent_check at +120s must NOT duplicate silence alert!
        let sil2 = handle_watch_op(&WatchOpRequest {
            op: "silent_check".into(),
            data_dir: Some(data_dir),
            text: String::new(),
            max_chars: 80,
            task: None,
            job: None,
            after: 0,
            mono_now: 220.0,
        });
        assert_eq!(sil2["ok"], true);
        assert!(sil2["effect"]["events_added"].as_array().unwrap().is_empty());
    }

    struct MockSqlExecutor {
        fail: bool,
        captured: std::sync::Mutex<Vec<String>>,
        read_payload: String,
    }

    impl SqlExecutor for MockSqlExecutor {
        fn run_sql(&self, sql: &str) -> StepLogResult<String> {
            self.captured.lock().unwrap().push(sql.to_string());
            if self.fail {
                return Err(StepLogError::new(
                    StepLogErrorCode::IoError,
                    "db_unreachable",
                    "primary postgres offline",
                ));
            }
            if sql.starts_with("SELECT") {
                Ok(self.read_payload.clone())
            } else {
                Ok(String::new())
            }
        }
    }

    #[test]
    fn resilient_step_log_uses_primary_when_up_and_falls_back_to_local_jsonl_on_error() {
        let dir = tempfile::tempdir().unwrap();
        let fallback_path = dir.path().join("fallback-steps.jsonl");

        // Primary healthy -> writes to SQL executor, does not touch fallback file
        let ok_exec = MockSqlExecutor {
            fail: false,
            captured: std::sync::Mutex::new(Vec::new()),
            read_payload: json!([{
                "at": "2026-12-20T12:00:00.000Z",
                "agent": "Neon",
                "step": "primary step",
                "point": null,
                "outcome": "done",
                "error": "",
                "reason": "ok"
            }])
            .to_string(),
        };
        let resilient_ok = ResilientStepLog::new(
            StepLog::new(ok_exec, None),
            LocalFallbackStepLog::new(&fallback_path, None),
        );
        let out_ok = resilient_ok
            .keep(
                "Neon",
                "primary step",
                None,
                "done",
                "",
                "ok",
                Some("2026-12-20T12:00:00.000Z"),
            )
            .unwrap();
        assert!(!out_ok.used_fallback);
        assert!(!fallback_path.exists());
        let (rows_ok, used_fb) = resilient_ok.read_day("2026-12-20").unwrap();
        assert!(!used_fb);
        assert_eq!(rows_ok.len(), 1);
        assert_eq!(rows_ok[0].step, "primary step");

        // Primary offline -> automatically falls back to local JSONL for both write and read!
        let fail_exec = MockSqlExecutor {
            fail: true,
            captured: std::sync::Mutex::new(Vec::new()),
            read_payload: String::new(),
        };
        let resilient_fb = ResilientStepLog::new(
            StepLog::new(fail_exec, None),
            LocalFallbackStepLog::new(&fallback_path, None),
        );
        let out_fb = resilient_fb
            .keep(
                "Neon",
                "offline fallback step",
                Some([12.0, 34.0]),
                "done",
                "",
                "db offline",
                Some("2026-12-20T12:05:00.000Z"),
            )
            .unwrap();
        assert!(out_fb.used_fallback);
        assert!(out_fb.primary_error.unwrap().contains("offline"));
        let (rows_fb, read_used_fb) = resilient_fb.read_day("2026-12-20").unwrap();
        assert!(read_used_fb);
        assert_eq!(rows_fb.len(), 1);
        assert_eq!(rows_fb[0].step, "offline fallback step");
    }
}
