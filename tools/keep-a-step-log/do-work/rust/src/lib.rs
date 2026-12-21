//! Native arm64 engine for `tools/keep-a-step-log`:
//! - Single-syscall O_APPEND NDJSON step-log writer & streaming day-filtered reader
//! - Sequenced NDJSON event-store append + bounded ring-buffer tail loader + fast seq/job filter
//! - Canonical SQL literal escaper
//! - DATA-driven presence/heartbeat merge, dedupe, anonymous transport filter, on-call derivation,
//!   and stale-actor GC reducer (driven by `read-data/presence-policy.json`).

pub mod audit_ledger;
pub mod claim_verifier;
pub mod config;
pub mod disk_budget;
pub mod errors;
pub mod eval_harness;
pub mod history_timeline;
pub mod owner_parity;
pub mod progress_tab;
pub mod step_check_view;
pub mod watch;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, VecDeque};
use std::ffi::{CStr, CString};
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::os::raw::c_char;
use std::path::Path;

// ---------------------------------------------------------------------------
// 1. Local NDJSON Step Log (append + day-filtered streaming read + back-compat)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StepRow {
    pub at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub day: Option<String>,
    pub agent: String,
    pub step: String,
    pub point: Option<Value>,
    pub outcome: String,
    pub error: String,
    pub reason: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AppendStepRequest {
    pub path: String,
    pub row: Value,
}

#[derive(Debug, Clone, Serialize)]
pub struct AppendStepResponse {
    pub ok: bool,
    pub bytes_written: usize,
}

pub fn append_ndjson_value(path: &str, value: &Value) -> Result<usize, String> {
    let target = Path::new(path);
    if let Some(parent) = target.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir failed: {e}"))?;
        }
    }
    let mut line = serde_json::to_string(value).map_err(|e| format!("serialize failed: {e}"))?;
    line.push('\n');
    let mut file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(target)
        .map_err(|e| format!("open failed: {e}"))?;
    file.write_all(line.as_bytes())
        .map_err(|e| format!("write failed: {e}"))?;
    Ok(line.len())
}

#[derive(Debug, Clone, Deserialize)]
pub struct ReadDayRequest {
    pub path: String,
    pub day: String,
    #[serde(default = "default_outcome")]
    pub default_outcome: String,
}

fn default_outcome() -> String {
    "done".to_string()
}

#[derive(Debug, Clone, Serialize)]
pub struct ReadDayResponse {
    pub ok: bool,
    pub rows: Vec<StepRow>,
}

fn value_as_string(v: Option<&Value>, fallback: &str) -> String {
    match v {
        None | Some(Value::Null) => fallback.to_string(),
        Some(Value::String(s)) => {
            if s.is_empty() && !fallback.is_empty() {
                fallback.to_string()
            } else {
                s.clone()
            }
        }
        Some(other) => other.to_string(),
    }
}

pub fn read_step_day(req: &ReadDayRequest) -> Result<ReadDayResponse, String> {
    let target = Path::new(&req.path);
    if !target.is_file() {
        return Ok(ReadDayResponse {
            ok: true,
            rows: Vec::new(),
        });
    }
    let file = fs::File::open(target).map_err(|e| format!("open failed: {e}"))?;
    let reader = BufReader::with_capacity(64 * 1024, file);
    let mut rows: Vec<StepRow> = Vec::new();

    for line_res in reader.lines() {
        let Ok(raw) = line_res else {
            continue;
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };

        if obj.contains_key("step") && obj.contains_key("agent") {
            let at_str = value_as_string(obj.get("at"), "");
            let row_day = match obj.get("day").and_then(|v| v.as_str()) {
                Some(d) if !d.is_empty() => d.to_string(),
                _ => {
                    if at_str.chars().count() >= 10 {
                        at_str.chars().take(10).collect()
                    } else {
                        req.day.clone()
                    }
                }
            };
            if row_day != req.day {
                continue;
            }
            let outcome = match obj.get("outcome") {
                Some(Value::String(s)) if !s.is_empty() => s.clone(),
                Some(v) if !v.is_null() => v.to_string(),
                _ => req.default_outcome.clone(),
            };
            rows.push(StepRow {
                at: at_str,
                day: None,
                agent: value_as_string(obj.get("agent"), ""),
                step: value_as_string(obj.get("step"), ""),
                point: obj.get("point").cloned(),
                outcome,
                error: value_as_string(obj.get("error"), ""),
                reason: value_as_string(obj.get("reason"), ""),
            });
        } else if obj.get("kind").and_then(|v| v.as_str()) == Some("keep") {
            if let Some(Value::Array(args)) = obj.get("args") {
                if args.len() >= 2 {
                    let kwargs = obj.get("kwargs").and_then(|v| v.as_object());
                    let point = args
                        .get(2)
                        .cloned()
                        .or_else(|| kwargs.and_then(|kw| kw.get("point").cloned()));
                    let outcome = args
                        .get(3)
                        .or_else(|| kwargs.and_then(|kw| kw.get("outcome")))
                        .map(|v| value_as_string(Some(v), &req.default_outcome))
                        .unwrap_or_else(|| req.default_outcome.clone());
                    let error = args
                        .get(4)
                        .or_else(|| kwargs.and_then(|kw| kw.get("error")))
                        .map(|v| value_as_string(Some(v), ""))
                        .unwrap_or_default();
                    let reason = args
                        .get(5)
                        .or_else(|| kwargs.and_then(|kw| kw.get("reason")))
                        .map(|v| value_as_string(Some(v), ""))
                        .unwrap_or_default();
                    rows.push(StepRow {
                        at: value_as_string(obj.get("at"), ""),
                        day: None,
                        agent: value_as_string(args.first(), ""),
                        step: value_as_string(args.get(1), ""),
                        point,
                        outcome,
                        error,
                        reason,
                    });
                }
            }
        }
    }

    Ok(ReadDayResponse { ok: true, rows })
}

// ---------------------------------------------------------------------------
// 2. Canonical SQL Literal Escaper
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub struct SqlLitRequest {
    pub value: Value,
}

#[derive(Debug, Clone, Serialize)]
pub struct SqlLitResponse {
    pub ok: bool,
    pub literal: String,
}

pub fn sql_literal(val: &Value) -> String {
    match val {
        Value::Null => "NULL".to_string(),
        Value::Number(n) => n.to_string(),
        Value::Bool(b) => {
            if *b {
                "'True'".to_string()
            } else {
                "'False'".to_string()
            }
        }
        Value::String(s) => {
            let mut out = String::with_capacity(s.len() + 2);
            out.push('\'');
            for ch in s.chars() {
                if ch == '\0' {
                    continue;
                }
                if ch == '\'' {
                    out.push_str("''");
                } else {
                    out.push(ch);
                }
            }
            out.push('\'');
            out
        }
        other => {
            let s = other.to_string();
            sql_literal(&Value::String(s))
        }
    }
}

// ---------------------------------------------------------------------------
// 3. Sequenced NDJSON Event Store (events.jsonl)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize)]
pub struct EventAppendRequest {
    pub path: String,
    pub seq: i64,
    pub ts: f64,
    pub at: String,
    pub job: String,
    pub kind: String,
    pub text: String,
    #[serde(default)]
    pub ok: Option<bool>,
    #[serde(default = "default_max_text")]
    pub max_text_chars: usize,
}

fn default_max_text() -> usize {
    400
}

#[derive(Debug, Clone, Serialize)]
pub struct EventAppendResponse {
    pub ok: bool,
    pub event: Value,
    pub bytes_written: usize,
}

pub fn append_event(req: &EventAppendRequest) -> Result<EventAppendResponse, String> {
    let clipped: String = req.text.chars().take(req.max_text_chars).collect();
    let mut obj = Map::new();
    obj.insert("seq".into(), Value::from(req.seq));
    obj.insert("ts".into(), Value::from(req.ts));
    obj.insert("at".into(), Value::from(req.at.clone()));
    obj.insert("job".into(), Value::from(req.job.clone()));
    obj.insert("kind".into(), Value::from(req.kind.clone()));
    obj.insert("text".into(), Value::from(clipped));
    if let Some(ok_flag) = req.ok {
        obj.insert("ok".into(), Value::from(ok_flag));
    }
    let val = Value::Object(obj);
    let bytes_written = append_ndjson_value(&req.path, &val)?;
    Ok(EventAppendResponse {
        ok: true,
        event: val,
        bytes_written,
    })
}

#[derive(Debug, Clone, Deserialize)]
pub struct EventLoadRequest {
    pub path: String,
    #[serde(default = "default_keep_in_memory")]
    pub keep_in_memory: usize,
}

fn default_keep_in_memory() -> usize {
    5000
}

#[derive(Debug, Clone, Serialize)]
pub struct EventLoadResponse {
    pub ok: bool,
    pub max_seq: i64,
    pub events: Vec<Value>,
}

pub fn load_events(req: &EventLoadRequest) -> Result<EventLoadResponse, String> {
    let target = Path::new(&req.path);
    if !target.is_file() {
        return Ok(EventLoadResponse {
            ok: true,
            max_seq: 0,
            events: Vec::new(),
        });
    }
    let file = fs::File::open(target).map_err(|e| format!("open failed: {e}"))?;
    let reader = BufReader::with_capacity(64 * 1024, file);
    let cap = req.keep_in_memory.max(1);
    let mut ring: VecDeque<Value> = VecDeque::with_capacity(cap.min(8192));
    let mut max_seq: i64 = 0;

    for line_res in reader.lines() {
        let Ok(raw) = line_res else {
            continue;
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let val: Value = serde_json::from_str(trimmed).map_err(|e| format!("parse failed: {e}"))?;
        if let Some(seq) = val.get("seq").and_then(|v| v.as_i64()) {
            if seq > max_seq {
                max_seq = seq;
            }
        }
        if ring.len() == cap {
            ring.pop_front();
        }
        ring.push_back(val);
    }

    Ok(EventLoadResponse {
        ok: true,
        max_seq,
        events: ring.into_iter().collect(),
    })
}

// ---------------------------------------------------------------------------
// 4. DATA-driven Presence-State / Actor Heartbeat Reducer
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PresencePolicy {
    pub stale_after_s: f64,
    pub dissolving_after_s: f64,
    #[serde(default)]
    pub anonymous_name_prefixes: Vec<String>,
    #[serde(default = "default_hex_len")]
    pub anonymous_name_min_hex_len: usize,
    #[serde(default)]
    pub on_call_sources: Vec<String>,
    #[serde(default)]
    pub on_call_transports: Vec<String>,
    #[serde(default)]
    pub on_call_id_prefixes: Vec<String>,
    #[serde(default)]
    pub preserve_fields: Vec<String>,
}

fn default_hex_len() -> usize {
    8
}

#[derive(Debug, Clone, Deserialize)]
pub struct PresenceReduceRequest {
    pub now: f64,
    pub policy: PresencePolicy,
    #[serde(default)]
    pub existing: Vec<Map<String, Value>>,
    #[serde(default)]
    pub incoming: Vec<Map<String, Value>>,
}

#[derive(Debug, Clone, Serialize)]
pub struct PresenceReduceResponse {
    pub ok: bool,
    pub actors: Vec<Map<String, Value>>,
    pub active_count: usize,
    pub on_call_count: usize,
    pub dissolving_ids: Vec<String>,
    pub evicted_ids: Vec<String>,
}

fn is_anonymous_handle(row: &Map<String, Value>, policy: &PresencePolicy) -> bool {
    let name = row
        .get("name")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .unwrap_or("");
    if name.is_empty() {
        return false;
    }
    let low = name.to_ascii_lowercase();
    for prefix in &policy.anonymous_name_prefixes {
        let p = prefix.to_ascii_lowercase();
        if let Some(rest) = low.strip_prefix(&p) {
            if rest.len() >= policy.anonymous_name_min_hex_len
                && rest.bytes().all(|b| b.is_ascii_hexdigit())
            {
                return true;
            }
        }
    }
    false
}

fn row_timestamp(row: &Map<String, Value>, fallback: f64) -> f64 {
    for key in ["updated_at", "last_seen", "ts"] {
        if let Some(v) = row.get(key).and_then(|x| x.as_f64()) {
            return v;
        }
    }
    fallback
}

fn is_non_empty_value(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => false,
        Some(Value::String(s)) => !s.trim().is_empty(),
        _ => true,
    }
}

fn derive_on_call(row: &Map<String, Value>, policy: &PresencePolicy) -> bool {
    if let Some(Value::Bool(b)) = row.get("on_call") {
        return *b;
    }
    if let Some(src) = row.get("source").and_then(|v| v.as_str()) {
        if policy.on_call_sources.iter().any(|s| s == src) {
            return true;
        }
    }
    if let Some(tr) = row.get("transport").and_then(|v| v.as_str()) {
        if policy.on_call_transports.iter().any(|t| t == tr) {
            return true;
        }
    }
    if let Some(id) = row.get("id").and_then(|v| v.as_str()) {
        if policy.on_call_id_prefixes.iter().any(|p| id.starts_with(p)) {
            return true;
        }
    }
    false
}

/// Merge existing + incoming actor heartbeat rows, filter anonymous handles,
/// dedupe by `id` (latest timestamp wins with metadata preservation), derive `on_call`,
/// and evict stale actors in a single deterministic O(N log N) pass.
pub fn reduce_presence(req: &PresenceReduceRequest) -> PresenceReduceResponse {
    let mut merged: BTreeMap<String, (f64, Map<String, Value>)> = BTreeMap::new();

    for row in req.existing.iter().chain(req.incoming.iter()) {
        if is_anonymous_handle(row, &req.policy) {
            continue;
        }
        let Some(id) = row
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            continue;
        };
        let ts = row_timestamp(row, req.now);
        match merged.get_mut(id) {
            None => {
                merged.insert(id.to_string(), (ts, row.clone()));
            }
            Some((prev_ts, prev_row)) => {
                if ts >= *prev_ts {
                    let mut next = row.clone();
                    for field in &req.policy.preserve_fields {
                        if !is_non_empty_value(next.get(field)) {
                            if let Some(old_val) = prev_row.get(field) {
                                if is_non_empty_value(Some(old_val)) {
                                    next.insert(field.clone(), old_val.clone());
                                }
                            }
                        }
                    }
                    *prev_ts = ts;
                    *prev_row = next;
                } else {
                    for field in &req.policy.preserve_fields {
                        if !is_non_empty_value(prev_row.get(field)) {
                            if let Some(old_val) = row.get(field) {
                                if is_non_empty_value(Some(old_val)) {
                                    prev_row.insert(field.clone(), old_val.clone());
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    let mut actors: Vec<Map<String, Value>> = Vec::with_capacity(merged.len());
    let mut dissolving_ids: Vec<String> = Vec::new();
    let mut evicted_ids: Vec<String> = Vec::new();
    let mut active_count: usize = 0;
    let mut on_call_count: usize = 0;

    for (id, (ts, mut row)) in merged {
        let age = (req.now - ts).max(0.0);
        if age > req.policy.stale_after_s {
            evicted_ids.push(id);
            continue;
        }
        let on_call = derive_on_call(&row, &req.policy);
        row.insert("on_call".into(), Value::Bool(on_call));
        let dissolving = age > req.policy.dissolving_after_s;
        row.insert("dissolving".into(), Value::Bool(dissolving));
        if dissolving {
            dissolving_ids.push(id);
        } else {
            active_count += 1;
        }
        if on_call {
            on_call_count += 1;
        }
        actors.push(row);
    }

    PresenceReduceResponse {
        ok: true,
        actors,
        active_count,
        on_call_count,
        dissolving_ids,
        evicted_ids,
    }
}

// ---------------------------------------------------------------------------
// C FFI Exports
// ---------------------------------------------------------------------------

fn into_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"nul byte in response\"}").unwrap())
        .into_raw()
}

fn json_err(msg: &str) -> *mut c_char {
    into_c_string(serde_json::json!({ "ok": false, "error": msg }).to_string())
}

fn ffi_catch<F: FnOnce() -> *mut c_char>(f: F) -> *mut c_char {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(ptr) => ptr,
        Err(_) => json_err("internal_panic"),
    }
}

unsafe fn read_c_str(ptr: *const c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("null json pointer".to_string());
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|e| format!("invalid utf-8: {e}"))
}

#[no_mangle]
pub unsafe extern "C" fn step_log_append_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: AppendStepRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match append_ndjson_value(&req.path, &req.row) {
            Ok(bytes_written) => into_c_string(
                serde_json::to_string(&AppendStepResponse {
                    ok: true,
                    bytes_written,
                })
                .unwrap_or_default(),
            ),
            Err(e) => json_err(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_read_day_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: ReadDayRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match read_step_day(&req) {
            Ok(resp) => into_c_string(serde_json::to_string(&resp).unwrap_or_default()),
            Err(e) => json_err(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_sql_lit_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: SqlLitRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let literal = sql_literal(&req.value);
        into_c_string(
            serde_json::to_string(&SqlLitResponse { ok: true, literal }).unwrap_or_default(),
        )
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_event_append_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: EventAppendRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match append_event(&req) {
            Ok(resp) => into_c_string(serde_json::to_string(&resp).unwrap_or_default()),
            Err(e) => json_err(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_event_load_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: EventLoadRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match load_events(&req) {
            Ok(resp) => into_c_string(serde_json::to_string(&resp).unwrap_or_default()),
            Err(e) => json_err(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_reduce_presence_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: PresenceReduceRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let resp = reduce_presence(&req);
        into_c_string(serde_json::to_string(&resp).unwrap_or_default())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_audit_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: audit_ledger::AuditOpRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(audit_ledger::handle_audit_op(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_claim_verify_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: claim_verifier::ClaimVerifyRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(claim_verifier::handle_claim_verify(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_disk_budget_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: disk_budget::DiskBudgetOpRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(disk_budget::handle_disk_budget_op(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_eval_harness_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: eval_harness::EvalHarnessOpRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(eval_harness::handle_eval_harness_op(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_history_timeline_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: history_timeline::HistoryTimelineOpRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(history_timeline::handle_history_timeline_op(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_owner_parity_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: owner_parity::OwnerParityOpRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(owner_parity::handle_owner_parity_op(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_progress_tab_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: progress_tab::ProgressTabOpRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(progress_tab::handle_progress_tab_op(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_progress_switch_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: progress_tab::ProgressSwitchOpRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(progress_tab::handle_progress_switch_op(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_step_check_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: step_check_view::StepCheckOpRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(step_check_view::handle_step_check_op(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_watch_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: watch::WatchOpRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        into_c_string(watch::handle_watch_op(&req).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn step_log_free_string(ptr: *mut c_char) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !ptr.is_null() {
            let _ = CString::from_raw(ptr);
        }
    }));
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn load_presence_policy() -> PresencePolicy {
        let raw = include_str!("../../../read-data/presence-policy.json");
        serde_json::from_str(raw).expect("presence-policy.json parses")
    }

    #[test]
    fn pattern_5_suite_config_loads_and_validates_all_read_data() {
        let cfg = config::StepLogSuiteConfig::from_embedded_defaults();
        cfg.validate().expect("embedded suite config must validate");
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../read-data");
        let from_disk = config::StepLogSuiteConfig::load_from_dir(&dir)
            .expect("read-data directory must load and validate");
        assert_eq!(from_disk.audit_table.target_table, "action_audit_log");
    }

    #[test]
    fn c_abi_json_exports_round_trip_audit_claim_and_watch() {
        unsafe {
            let audit_req = CString::new(
                json!({
                    "op": "record_batch",
                    "actions": [{
                        "action_id": "ffi-1",
                        "actor_id": "agent:neon",
                        "actor_kind": "agent",
                        "action_kind": "test",
                        "target_resource": "crate:step-log-engine",
                        "decision": "recorded"
                    }]
                })
                .to_string(),
            )
            .unwrap();
            let ptr = step_log_audit_op_json(audit_req.as_ptr());
            let out: Value = serde_json::from_str(CStr::from_ptr(ptr).to_str().unwrap()).unwrap();
            step_log_free_string(ptr);
            assert_eq!(out["ok"], true);
            assert_eq!(out["rows"].as_array().unwrap().len(), 1);

            let claim_req = CString::new(
                json!({
                    "text": "Verified src/lib.rs:10 on record:audit:1 at 2026-12-20T12:00:00Z.",
                    "enforce": true
                })
                .to_string(),
            )
            .unwrap();
            let cptr = step_log_claim_verify_json(claim_req.as_ptr());
            let cout: Value = serde_json::from_str(CStr::from_ptr(cptr).to_str().unwrap()).unwrap();
            step_log_free_string(cptr);
            assert_eq!(cout["ok"], true);
            assert_eq!(cout["verdict"]["passed"], true);
        }
    }

    #[test]
    fn step_log_append_and_day_filter_with_legacy_compat() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("step-log.jsonl");
        let path_str = path.to_string_lossy().to_string();

        append_ndjson_value(
            &path_str,
            &json!({
                "at": "2026-12-19T10:00:00.000-06:00",
                "day": "2026-12-19",
                "agent": "Neon",
                "step": "click 100 200",
                "point": [100, 200],
                "outcome": "done",
                "error": "",
                "reason": "clicked save"
            }),
        )
        .unwrap();

        append_ndjson_value(
            &path_str,
            &json!({
                "at": "2026-12-18T10:00:00.000-06:00",
                "day": "2026-12-18",
                "agent": "Neon",
                "step": "old step",
                "point": null,
                "outcome": "done",
                "error": "",
                "reason": ""
            }),
        )
        .unwrap();

        // Legacy fallback format
        append_ndjson_value(
            &path_str,
            &json!({
                "at": "2026-12-19T10:01:00.000-06:00",
                "kind": "keep",
                "args": ["Codex", "type hi", [50, 60], "done", "", "legacy"]
            }),
        )
        .unwrap();

        let resp = read_step_day(&ReadDayRequest {
            path: path_str,
            day: "2026-12-19".into(),
            default_outcome: "done".into(),
        })
        .unwrap();
        assert_eq!(resp.rows.len(), 2);
        assert_eq!(resp.rows[0].agent, "Neon");
        assert_eq!(resp.rows[1].agent, "Codex");
        assert_eq!(resp.rows[1].reason, "legacy");
    }

    #[test]
    fn event_store_ring_truncates_and_tracks_max_seq() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("watch").join("events.jsonl");
        let path_str = path.to_string_lossy().to_string();

        for seq in 1..=10 {
            append_event(&EventAppendRequest {
                path: path_str.clone(),
                seq,
                ts: seq as f64,
                at: "2026-12-19T12:00:00+00:00".into(),
                job: if seq % 2 == 0 { "job-a".into() } else { "".into() },
                kind: "note".into(),
                text: "x".repeat(500),
                ok: Some(true),
                max_text_chars: 400,
            })
            .unwrap();
        }

        let loaded = load_events(&EventLoadRequest {
            path: path_str,
            keep_in_memory: 4,
        })
        .unwrap();
        assert_eq!(loaded.max_seq, 10);
        assert_eq!(loaded.events.len(), 4);
        assert_eq!(loaded.events[0]["seq"], 7);
        assert_eq!(loaded.events[3]["text"].as_str().unwrap().len(), 400);
    }

    #[test]
    fn sql_literal_escapes_quotes_and_drops_nuls() {
        assert_eq!(sql_literal(&Value::Null), "NULL");
        assert_eq!(sql_literal(&json!(42)), "42");
        assert_eq!(sql_literal(&json!("a'b\0c")), "'a''bc'");
    }

    #[test]
    fn presence_reducer_merges_filters_anon_and_evicts_stale() {
        let policy = load_presence_policy();
        let existing = vec![
            json!({"id": "present:neon", "name": "Neon", "voice": "af_nova", "updated_at": 900.0})
                .as_object()
                .unwrap()
                .clone(),
            json!({"id": "session:old", "name": "OldBot", "updated_at": 700.0})
                .as_object()
                .unwrap()
                .clone(),
            json!({"id": "session:fading", "name": "Fading", "updated_at": 880.0})
                .as_object()
                .unwrap()
                .clone(),
        ];
        let incoming = vec![
            // Newer heartbeat for Neon without voice -> must preserve voice from existing!
            json!({"id": "present:neon", "name": "Neon", "working_on": "rust", "updated_at": 995.0})
                .as_object()
                .unwrap()
                .clone(),
            // Anonymous MCP handle -> must be stripped!
            json!({"id": "client:anon", "name": "mcp_deadbeef12", "source": "socket", "updated_at": 999.0})
                .as_object()
                .unwrap()
                .clone(),
        ];

        let out = reduce_presence(&PresenceReduceRequest {
            now: 1000.0,
            policy,
            existing,
            incoming,
        });
        assert_eq!(out.evicted_ids, vec!["session:old".to_string()]);
        assert_eq!(out.dissolving_ids, vec!["session:fading".to_string()]);
        assert_eq!(out.active_count, 1);
        assert_eq!(out.on_call_count, 1);
        assert_eq!(out.actors.len(), 2);

        let neon = out.actors.iter().find(|a| a["id"] == "present:neon").unwrap();
        assert_eq!(neon["voice"], "af_nova");
        assert_eq!(neon["working_on"], "rust");
        assert_eq!(neon["on_call"], true);
        assert_eq!(neon["dissolving"], false);
    }

    #[test]
    fn read_step_day_handles_multibyte_utf8_at_without_panicking() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("utf8-step-log.jsonl");
        let path_str = path.to_string_lossy().to_string();

        // 4-byte emoji characters make byte length >= 10 while char index 10 splits UTF-8 if byte-sliced!
        append_ndjson_value(
            &path_str,
            &json!({
                "at": "🔥2026-12-20T10:00:00Z",
                "agent": "Neon",
                "step": "utf8 check",
                "outcome": "done"
            }),
        )
        .unwrap();
        append_ndjson_value(
            &path_str,
            &json!({
                "at": "🚀🚀🚀",
                "agent": "Neon",
                "step": "short multibyte fallback day",
                "outcome": "done"
            }),
        )
        .unwrap();

        let resp = read_step_day(&ReadDayRequest {
            path: path_str,
            day: "2026-12-20".into(),
            default_outcome: "done".into(),
        })
        .unwrap();
        // Second row has char count 3 (< 10) -> falls back to req.day without panicking on byte 10!
        assert_eq!(resp.rows.len(), 1);
        assert_eq!(resp.rows[0].step, "short multibyte fallback day");
    }

    #[test]
    fn ffi_catch_handles_panic_and_null_inputs_cleanly() {
        unsafe {
            let ptr = ffi_catch(|| panic!("simulated step_log ffi panic"));
            let v: Value = serde_json::from_str(CStr::from_ptr(ptr).to_str().unwrap()).unwrap();
            step_log_free_string(ptr);
            assert_eq!(v["ok"], false);
            assert_eq!(v["error"], "internal_panic");

            let null_ptr = step_log_read_day_json(std::ptr::null());
            let nv: Value =
                serde_json::from_str(CStr::from_ptr(null_ptr).to_str().unwrap()).unwrap();
            step_log_free_string(null_ptr);
            assert_eq!(nv["ok"], false);
            assert_eq!(nv["error"], "null json pointer");
            step_log_free_string(std::ptr::null_mut());
        }
    }
}
