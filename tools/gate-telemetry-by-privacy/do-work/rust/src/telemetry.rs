//! Local-only privacy-gated JSONL telemetry logger with 0700/0600 permissions,
//! atomic append, size rotation, secret/PII redaction, and strict run reader
//! (port + 1000x upgrade of `telemetry.py`).

use crate::config::TelemetryConfig;
use crate::errors::{PrivacyGateError, PrivacyGateErrorCode};
use crate::policy_gate::TelemetryPrivacyGate;
use chrono::Utc;
use regex::Regex;
use serde_json::{Map, Value};
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::time::Instant;

/// Injectable session clock matching `telemetry.py#ClockLike`.
pub trait ClockLike: Send + Sync {
    fn now(&self) -> f64;
}

pub struct MonotonicClock {
    t0: Instant,
}

impl Default for MonotonicClock {
    fn default() -> Self {
        Self { t0: Instant::now() }
    }
}

impl ClockLike for MonotonicClock {
    fn now(&self) -> f64 {
        self.t0.elapsed().as_secs_f64()
    }
}

pub struct ManualClock {
    current: std::sync::Mutex<f64>,
}

impl ManualClock {
    pub fn new(start: f64) -> Self {
        Self {
            current: std::sync::Mutex::new(start),
        }
    }

    pub fn set(&self, val: f64) {
        if let Ok(mut guard) = self.current.lock() {
            *guard = val;
        }
    }

    pub fn advance(&self, delta: f64) {
        if let Ok(mut guard) = self.current.lock() {
            *guard += delta;
        }
    }
}

impl ClockLike for ManualClock {
    fn now(&self) -> f64 {
        self.current.lock().map(|g| *g).unwrap_or(0.0)
    }
}

/// Compiled secret & PII redactor driven by open DATA rules (Pattern 81).
pub struct SecretRedactor {
    sensitive_keys: Vec<String>,
    patterns: Vec<(Regex, String)>,
}

impl SecretRedactor {
    pub fn from_config(cfg: &TelemetryConfig) -> Result<Self, PrivacyGateError> {
        let mut patterns = Vec::with_capacity(cfg.value_redaction_rules.len());
        for rule in &cfg.value_redaction_rules {
            let re = Regex::new(&rule.pattern).map_err(|e| {
                PrivacyGateError::new(
                    PrivacyGateErrorCode::InvalidRedactionPattern,
                    format!("invalid redaction rule '{}': {e}", rule.id),
                )
            })?;
            patterns.push((re, rule.replacement.clone()));
        }
        Ok(Self {
            sensitive_keys: cfg
                .sensitive_key_substrings
                .iter()
                .map(|k| k.to_ascii_lowercase())
                .collect(),
            patterns,
        })
    }

    fn is_sensitive_key(&self, key: &str) -> bool {
        let lower = key.to_ascii_lowercase();
        self.sensitive_keys.iter().any(|sub| lower.contains(sub))
    }

    pub fn redact_str(&self, input: &str) -> String {
        let mut cur = input.to_string();
        for (re, repl) in &self.patterns {
            cur = re.replace_all(&cur, repl.as_str()).into_owned();
        }
        cur
    }

    pub fn redact_value(&self, value: &Value) -> Value {
        match value {
            Value::String(s) => Value::String(self.redact_str(s)),
            Value::Array(arr) => Value::Array(arr.iter().map(|v| self.redact_value(v)).collect()),
            Value::Object(map) => {
                let mut out = Map::with_capacity(map.len());
                for (k, v) in map {
                    if self.is_sensitive_key(k) {
                        out.insert(k.clone(), Value::String("[REDACTED]".into()));
                    } else {
                        out.insert(k.clone(), self.redact_value(v));
                    }
                }
                Value::Object(out)
            }
            other => other.clone(),
        }
    }
}

fn create_dir_0700(dir: &Path) -> Result<(), PrivacyGateError> {
    fs::create_dir_all(dir).map_err(|e| {
        PrivacyGateError::new(
            PrivacyGateErrorCode::IoError,
            format!("failed creating runs dir {}: {e}", dir.display()),
        )
    })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

fn open_append_0600(path: &Path) -> Result<File, PrivacyGateError> {
    let mut opts = OpenOptions::new();
    opts.create(true).append(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    opts.open(path).map_err(|e| {
        PrivacyGateError::new(
            PrivacyGateErrorCode::IoError,
            format!("failed opening telemetry file {}: {e}", path.display()),
        )
    })
}

fn default_session_id() -> String {
    use sha2::{Digest, Sha256};
    let now = Utc::now();
    let mut h = Sha256::new();
    h.update(now.timestamp_nanos_opt().unwrap_or(0).to_le_bytes());
    h.update(std::process::id().to_le_bytes());
    let hex_suffix = hex::encode(h.finalize());
    format!("{}-{}", now.format("%Y%m%d-%H%M%S"), &hex_suffix[..6])
}

/// Privacy-gated local JSONL telemetry logger with size rotation, atomic append, and secret/PII redaction.
pub struct TelemetryLogger {
    config: TelemetryConfig,
    clock: Box<dyn ClockLike>,
    pub session_id: String,
    runs_dir: PathBuf,
    path: Option<PathBuf>,
    file: Option<File>,
    current_bytes: u64,
    rotations: u64,
    redactor: SecretRedactor,
}

impl TelemetryLogger {
    pub fn new(
        runs_dir: impl Into<PathBuf>,
        session_id: Option<String>,
        clock: Option<Box<dyn ClockLike>>,
        config: TelemetryConfig,
    ) -> Result<Self, PrivacyGateError> {
        config.validate()?;
        let redactor = SecretRedactor::from_config(&config)?;
        let sid = session_id.unwrap_or_else(default_session_id);
        let dir = runs_dir.into();
        let (path, file, current_bytes) = if config.enabled {
            create_dir_0700(&dir)?;
            let p = dir.join(format!("{sid}.jsonl"));
            let fh = open_append_0600(&p)?;
            let len = fh.metadata().map(|m| m.len()).unwrap_or(0);
            (Some(p), Some(fh), len)
        } else {
            (None, None, 0)
        };
        Ok(Self {
            config,
            clock: clock.unwrap_or_else(|| Box::new(MonotonicClock::default())),
            session_id: sid,
            runs_dir: dir,
            path,
            file,
            current_bytes,
            rotations: 0,
            redactor,
        })
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn enabled(&self) -> bool {
        self.config.enabled
    }

    pub fn rotations(&self) -> u64 {
        self.rotations
    }

    fn rotated_path(&self, index: usize) -> PathBuf {
        self.runs_dir
            .join(format!("{}.{index}.jsonl", self.session_id))
    }

    fn rotate_if_needed(&mut self, incoming_bytes: u64) -> Result<(), PrivacyGateError> {
        if self.current_bytes == 0
            || self.current_bytes.saturating_add(incoming_bytes) <= self.config.max_file_bytes
        {
            return Ok(());
        }
        let Some(active_path) = self.path.clone() else {
            return Ok(());
        };
        if let Some(mut fh) = self.file.take() {
            let _ = fh.flush();
        }

        let max_rot = self.config.max_rotated_files;
        if max_rot > 0 {
            let oldest = self.rotated_path(max_rot);
            if oldest.exists() {
                let _ = fs::remove_file(&oldest);
            }
            for idx in (1..max_rot).rev() {
                let src = self.rotated_path(idx);
                let dst = self.rotated_path(idx + 1);
                if src.exists() {
                    let _ = fs::rename(&src, &dst);
                }
            }
            let first = self.rotated_path(1);
            if active_path.exists() {
                fs::rename(&active_path, &first).map_err(|e| {
                    PrivacyGateError::new(
                        PrivacyGateErrorCode::IoError,
                        format!("rotation rename failed: {e}"),
                    )
                })?;
            }
        } else if active_path.exists() {
            let _ = fs::remove_file(&active_path);
        }

        let new_fh = open_append_0600(&active_path)?;
        self.file = Some(new_fh);
        self.current_bytes = 0;
        self.rotations += 1;
        Ok(())
    }

    /// Emit one telemetry event (automatically redacted if `redact_secrets` is enabled).
    pub fn event(
        &mut self,
        event_type: &str,
        fields: Map<String, Value>,
    ) -> Result<bool, PrivacyGateError> {
        if self.file.is_none() {
            return Ok(false);
        }
        let t_raw = self.clock.now();
        let t_rounded = (t_raw * 10_000.0).round() / 10_000.0;
        let mut rec = Map::new();
        rec.insert("t".into(), Value::from(t_rounded));
        rec.insert("type".into(), Value::String(event_type.to_string()));
        for (k, v) in fields {
            rec.insert(k, v);
        }
        let final_val = if self.config.redact_secrets {
            self.redactor.redact_value(&Value::Object(rec))
        } else {
            Value::Object(rec)
        };
        let mut line = serde_json::to_string(&final_val).map_err(|e| {
            PrivacyGateError::new(PrivacyGateErrorCode::SerializationError, e.to_string())
        })?;
        line.push('\n');
        let bytes = line.as_bytes();
        self.rotate_if_needed(bytes.len() as u64)?;

        if let Some(ref mut fh) = self.file {
            fh.write_all(bytes).map_err(|e| {
                PrivacyGateError::new(
                    PrivacyGateErrorCode::IoError,
                    format!("telemetry append failed: {e}"),
                )
            })?;
            fh.flush().map_err(|e| {
                PrivacyGateError::new(
                    PrivacyGateErrorCode::IoError,
                    format!("telemetry flush failed: {e}"),
                )
            })?;
            self.current_bytes += bytes.len() as u64;
        }
        Ok(true)
    }

    /// Emit an event ONLY if the privacy gate permits `(privacy_class, sink)`.
    pub fn event_gated(
        &mut self,
        gate: &TelemetryPrivacyGate,
        privacy_class: &str,
        sink: &str,
        event_type: &str,
        fields: Map<String, Value>,
    ) -> Result<bool, PrivacyGateError> {
        if !gate.sends(privacy_class, sink) {
            return Ok(false);
        }
        self.event(event_type, fields)
    }

    pub fn close(&mut self) {
        if let Some(mut fh) = self.file.take() {
            let _ = fh.flush();
        }
    }
}

/// Streaming iterator over JSONL run records (port of `telemetry.py#iter_run`).
pub struct RunRecordIter {
    path: PathBuf,
    reader: BufReader<File>,
    buf: Vec<u8>,
    lineno: usize,
    done: bool,
}

impl Iterator for RunRecordIter {
    type Item = Result<Value, PrivacyGateError>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.done {
            return None;
        }
        loop {
            self.buf.clear();
            let n = match self.reader.read_until(b'\n', &mut self.buf) {
                Ok(n) => n,
                Err(e) => {
                    self.done = true;
                    return Some(Err(PrivacyGateError::new(
                        PrivacyGateErrorCode::IoError,
                        format!("read failed on {}: {e}", self.path.display()),
                    )));
                }
            };
            if n == 0 {
                self.done = true;
                return None;
            }
            self.lineno += 1;
            let mut slice: &[u8] = &self.buf;
            if self.lineno == 1 && slice.starts_with(&[0xEF, 0xBB, 0xBF]) {
                slice = &slice[3..];
            }
            if slice.iter().all(|b| b.is_ascii_whitespace()) {
                continue;
            }
            let unterminated = !slice.ends_with(b"\n");
            let line = match std::str::from_utf8(slice) {
                Ok(s) => s,
                Err(err) => {
                    self.done = true;
                    let incomplete_utf8 = err.error_len().is_none();
                    return Some(Err(PrivacyGateError::run_record(
                        PrivacyGateErrorCode::InvalidUtf8Record,
                        self.lineno,
                        "invalid UTF-8",
                        unterminated && incomplete_utf8,
                    )));
                }
            };
            let record: Value = match serde_json::from_str(line) {
                Ok(r) => r,
                Err(_) => {
                    self.done = true;
                    return Some(Err(PrivacyGateError::run_record(
                        PrivacyGateErrorCode::InvalidJsonRecord,
                        self.lineno,
                        "invalid JSON record",
                        unterminated,
                    )));
                }
            };
            let has_str_type = record
                .as_object()
                .and_then(|o| o.get("type"))
                .and_then(|v| v.as_str())
                .is_some();
            if !has_str_type {
                self.done = true;
                return Some(Err(PrivacyGateError::run_record(
                    PrivacyGateErrorCode::MissingEventType,
                    self.lineno,
                    "expected an event object with a string type",
                    false,
                )));
            }
            return Some(Ok(record));
        }
    }
}

/// Open a streaming iterator over JSONL events in a run file (port of `telemetry.py#iter_run`).
pub fn iter_run(path: &Path) -> Result<RunRecordIter, PrivacyGateError> {
    if path.exists() && !path.is_file() {
        return Err(PrivacyGateError::run_record(
            PrivacyGateErrorCode::NotRegularFile,
            0,
            "not a regular file",
            false,
        ));
    }
    let file = File::open(path).map_err(|e| {
        PrivacyGateError::new(
            PrivacyGateErrorCode::IoError,
            format!("failed opening {}: {e}", path.display()),
        )
    })?;
    Ok(RunRecordIter {
        path: path.to_path_buf(),
        reader: BufReader::new(file),
        buf: Vec::new(),
        lineno: 0,
        done: false,
    })
}

/// Read all JSONL events from a run file in order, identifying interrupted final writes
/// (100% parity with `telemetry.py#read_run`).
pub fn read_run(path: &Path) -> Result<Vec<Value>, PrivacyGateError> {
    iter_run(path)?.collect()
}
