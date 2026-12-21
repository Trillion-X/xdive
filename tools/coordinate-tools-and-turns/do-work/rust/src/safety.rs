//! OpenMausBot Core (`Apache-2.0`, strictly excluding `/enterprise`) + Jarhead (`MIT`)
//! reliability, cancellation-race, watchdog, redaction, and output-trimming primitives.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

// ---------------------------------------------------------------------------
// 1. Activity-Based TurnWatchdog (OpenMausBot `server/turn-watchdog.ts`)
//    Watches ACTIVITY, not total wall-clock duration, and exempts turns parked
//    waiting on a human approval decision.
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct WatchedTurn {
    pub turn_id: String,
    pub thread_id: String,
    pub started_at: Instant,
    pub last_event_at: Instant,
    pub waiting_on_human: bool,
}

pub struct TurnWatchdog {
    stall_timeout: Duration,
    turns: Mutex<HashMap<String, WatchedTurn>>,
}

impl TurnWatchdog {
    pub fn new(stall_ms: u64) -> Self {
        Self {
            stall_timeout: Duration::from_millis(stall_ms.max(10)),
            turns: Mutex::new(HashMap::new()),
        }
    }

    pub fn stall_timeout(&self) -> Duration {
        self.stall_timeout
    }

    pub fn watch(&self, turn_id: &str, thread_id: &str) {
        self.watch_at(turn_id, thread_id, Instant::now());
    }

    pub fn watch_at(&self, turn_id: &str, thread_id: &str, at: Instant) {
        if let Ok(mut g) = self.turns.lock() {
            g.insert(
                turn_id.to_string(),
                WatchedTurn {
                    turn_id: turn_id.to_string(),
                    thread_id: thread_id.to_string(),
                    started_at: at,
                    last_event_at: at,
                    waiting_on_human: false,
                },
            );
        }
    }

    pub fn touch(&self, turn_id: &str) {
        self.touch_at(turn_id, Instant::now());
    }

    pub fn touch_at(&self, turn_id: &str, at: Instant) {
        if let Ok(mut g) = self.turns.lock() {
            if let Some(t) = g.get_mut(turn_id) {
                t.last_event_at = at;
            }
        }
    }

    pub fn set_waiting_on_human(&self, turn_id: &str, waiting: bool) {
        if let Ok(mut g) = self.turns.lock() {
            if let Some(t) = g.get_mut(turn_id) {
                t.waiting_on_human = waiting;
                t.last_event_at = Instant::now();
            }
        }
    }

    pub fn settle(&self, turn_id: &str) {
        if let Ok(mut g) = self.turns.lock() {
            g.remove(turn_id);
        }
    }

    pub fn watching(&self, turn_id: &str) -> bool {
        self.turns
            .lock()
            .map(|g| g.contains_key(turn_id))
            .unwrap_or(false)
    }

    /// Remove and return all turns that have been silent for >= `stall_timeout`
    /// and are NOT parked waiting on a human approval.
    pub fn sweep(&self) -> Vec<WatchedTurn> {
        self.sweep_at(Instant::now())
    }

    pub fn sweep_at(&self, now: Instant) -> Vec<WatchedTurn> {
        let mut stalled = Vec::new();
        if let Ok(mut g) = self.turns.lock() {
            let keys: Vec<String> = g
                .iter()
                .filter_map(|(k, t)| {
                    if t.waiting_on_human {
                        return None;
                    }
                    if now.saturating_duration_since(t.last_event_at) >= self.stall_timeout {
                        Some(k.clone())
                    } else {
                        None
                    }
                })
                .collect();
            for k in keys {
                if let Some(removed) = g.remove(&k) {
                    stalled.push(removed);
                }
            }
        }
        stalled
    }
}

// ---------------------------------------------------------------------------
// 2. Turn Race & Cancellation Quarantine Guards
//    (OpenMausBot `server/turn-dispatch-guard.ts`)
// ---------------------------------------------------------------------------

/// Bounded FIFO tombstone registry for retired/cancelled turn IDs (default 4,096).
pub struct RetiredTurnRegistry {
    limit: usize,
    inner: Mutex<(HashSet<String>, VecDeque<String>)>,
}

impl RetiredTurnRegistry {
    pub fn new(limit: usize) -> Self {
        Self {
            limit: limit.max(16),
            inner: Mutex::new((HashSet::new(), VecDeque::new())),
        }
    }

    pub fn retire(&self, turn_id: &str) {
        if turn_id.trim().is_empty() {
            return;
        }
        if let Ok(mut g) = self.inner.lock() {
            if g.0.insert(turn_id.to_string()) {
                g.1.push_back(turn_id.to_string());
                while g.0.len() > self.limit {
                    if let Some(oldest) = g.1.pop_front() {
                        g.0.remove(&oldest);
                    } else {
                        break;
                    }
                }
            }
        }
    }

    pub fn has(&self, turn_id: &str) -> bool {
        self.inner
            .lock()
            .map(|g| g.0.contains(turn_id))
            .unwrap_or(false)
    }

    pub fn len(&self) -> usize {
        self.inner.lock().map(|g| g.0.len()).unwrap_or(0)
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GenerationOwner {
    pub thread_id: String,
    pub generation: u64,
}

/// Correlates an internal generation token with its turn ID, failing closed on late binds
/// after completion/retirement.
pub struct ProviderTurnGenerationRegistry {
    owners: Mutex<HashMap<String, GenerationOwner>>,
    completed: RetiredTurnRegistry,
}

impl ProviderTurnGenerationRegistry {
    pub fn new(limit: usize) -> Self {
        Self {
            owners: Mutex::new(HashMap::new()),
            completed: RetiredTurnRegistry::new(limit),
        }
    }

    pub fn bind(&self, thread_id: &str, generation: u64, turn_id: &str) -> bool {
        if self.completed.has(turn_id) {
            return false;
        }
        if let Ok(mut g) = self.owners.lock() {
            g.insert(
                turn_id.to_string(),
                GenerationOwner {
                    thread_id: thread_id.to_string(),
                    generation,
                },
            );
            return true;
        }
        false
    }

    pub fn complete(&self, thread_id: &str, turn_id: &str) -> Option<GenerationOwner> {
        self.completed.retire(turn_id);
        let mut g = self.owners.lock().ok()?;
        let matches = g
            .get(turn_id)
            .map(|o| o.thread_id == thread_id)
            .unwrap_or(false);
        if matches {
            g.remove(turn_id)
        } else {
            None
        }
    }

    pub fn delete_generation(&self, thread_id: &str, generation: u64) {
        if let Ok(mut g) = self.owners.lock() {
            g.retain(|_, o| !(o.thread_id == thread_id && o.generation == generation));
        }
    }
}

/// Thread quarantine during the narrow interval between Cancel and provider turn ID arrival.
pub struct PendingTurnCancellations {
    ttl: Duration,
    owners_by_thread: Mutex<HashMap<String, HashMap<String, Instant>>>,
}

impl PendingTurnCancellations {
    pub fn new(ttl_ms: u64) -> Self {
        Self {
            ttl: Duration::from_millis(ttl_ms.max(10)),
            owners_by_thread: Mutex::new(HashMap::new()),
        }
    }

    pub fn mark(&self, thread_id: &str, owner_id: &str) {
        if let Ok(mut g) = self.owners_by_thread.lock() {
            let expires_at = Instant::now() + self.ttl;
            g.entry(thread_id.to_string())
                .or_default()
                .insert(owner_id.to_string(), expires_at);
        }
    }

    pub fn clear(&self, thread_id: &str, owner_id: &str) {
        if let Ok(mut g) = self.owners_by_thread.lock() {
            if let Some(owners) = g.get_mut(thread_id) {
                owners.remove(owner_id);
                if owners.is_empty() {
                    g.remove(thread_id);
                }
            }
        }
    }

    pub fn has(&self, thread_id: &str) -> bool {
        let now = Instant::now();
        if let Ok(mut g) = self.owners_by_thread.lock() {
            if let Some(owners) = g.get_mut(thread_id) {
                owners.retain(|_, exp| *exp > now);
                if owners.is_empty() {
                    g.remove(thread_id);
                    return false;
                }
                return true;
            }
        }
        false
    }
}

/// Unified race guard combining generation-token superseding, retired tombstones,
/// and pending-cancel quarantine.
pub struct TurnRaceGuard {
    next_gen: AtomicU64,
    active_gen_by_thread: Mutex<HashMap<String, u64>>,
    pub retired: RetiredTurnRegistry,
    pub generations: ProviderTurnGenerationRegistry,
    pub pending_cancels: PendingTurnCancellations,
}

impl TurnRaceGuard {
    pub fn new(retired_limit: usize, pending_ttl_ms: u64) -> Self {
        Self {
            next_gen: AtomicU64::new(1),
            active_gen_by_thread: Mutex::new(HashMap::new()),
            retired: RetiredTurnRegistry::new(retired_limit),
            generations: ProviderTurnGenerationRegistry::new(retired_limit),
            pending_cancels: PendingTurnCancellations::new(pending_ttl_ms),
        }
    }

    /// Issue a new generation for `thread_id`, superseding any previous active generation on that thread.
    pub fn begin_generation(&self, thread_id: &str, turn_id: &str) -> u64 {
        let gen = self.next_gen.fetch_add(1, Ordering::AcqRel);
        if let Ok(mut g) = self.active_gen_by_thread.lock() {
            g.insert(thread_id.to_string(), gen);
        }
        let _ = self.generations.bind(thread_id, gen, turn_id);
        gen
    }

    /// Check whether `(thread_id, generation)` is still the latest active generation.
    pub fn is_current_generation(&self, thread_id: &str, generation: u64) -> bool {
        self.active_gen_by_thread
            .lock()
            .ok()
            .and_then(|g| g.get(thread_id).copied())
            .map(|cur| cur == generation)
            .unwrap_or(false)
    }

    /// Supersede all active turns on `thread_id`.
    pub fn supersede_thread(&self, thread_id: &str) -> u64 {
        let gen = self.next_gen.fetch_add(1, Ordering::AcqRel);
        if let Ok(mut g) = self.active_gen_by_thread.lock() {
            g.insert(thread_id.to_string(), gen);
        }
        gen
    }

    /// Two-stage quarantine check from OpenMausBot `isTurnEventQuarantined`.
    pub fn is_event_quarantined(&self, thread_id: &str, turn_id: Option<&str>) -> bool {
        if let Some(tid) = turn_id {
            if self.retired.has(tid) {
                return true;
            }
        }
        if !self.pending_cancels.has(thread_id) {
            return false;
        }
        if let Some(tid) = turn_id {
            self.retired.retire(tid);
        }
        true
    }
}

// ---------------------------------------------------------------------------
// 3. Redact-Before-Truncate (`server/tool-summary.ts`)
//    Always redact secrets BEFORE slicing so a half-sliced credential never
//    slips past secret pattern detectors.
// ---------------------------------------------------------------------------

/// Redact common API keys, Bearer tokens, JWTs, AWS keys, GitHub/Slack tokens,
/// and inline `password=` / `api_key=` / `token=` assignments.
pub fn redact_secrets(input: &str) -> String {
    if input.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(input.len());
    let chars: Vec<char> = input.chars().collect();
    let n = chars.len();
    let mut i = 0;

    while i < n {
        // 1. Check `Bearer <token>` (case-insensitive)
        if matches_ascii_ci(&chars, i, "bearer ") {
            let start_tok = i + 7;
            let mut end_tok = start_tok;
            while end_tok < n && is_token_char(chars[end_tok]) {
                end_tok += 1;
            }
            if end_tok > start_tok + 6 {
                out.push_str("Bearer [REDACTED]");
                i = end_tok;
                continue;
            }
        }

        // 2. Check known secret token prefixes at token boundary
        let at_boundary = i == 0 || !is_ident_char(chars[i - 1]);
        if at_boundary {
            const PREFIXES: &[(&str, usize)] = &[
                ("sk-proj-", 10),
                ("sk-ant-", 10),
                ("sk-live-", 10),
                ("sk-test-", 10),
                ("sk-", 16),
                ("ghp_", 16),
                ("gho_", 16),
                ("ghu_", 16),
                ("github_pat_", 16),
                ("xoxb-", 12),
                ("xoxp-", 12),
                ("xoxa-", 12),
                ("AKIA", 16),
                ("AIza", 20),
                ("eyJ", 24), // JWT header
            ];
            let mut matched_prefix = false;
            for (pfx, min_total) in PREFIXES {
                if matches_exact(&chars, i, pfx) {
                    let mut end = i + pfx.len();
                    while end < n && is_token_char(chars[end]) {
                        end += 1;
                    }
                    if end - i >= *min_total {
                        out.push_str("[REDACTED]");
                        i = end;
                        matched_prefix = true;
                        break;
                    }
                }
            }
            if matched_prefix {
                continue;
            }

            // 3. Check `api_key=`, `apikey=`, `secret=`, `password=`, `token=` (or `:` in JSON/headers)
            const KV_KEYS: &[&str] = &[
                "api_key",
                "apikey",
                "access_token",
                "auth_token",
                "secret_key",
                "client_secret",
                "password",
                "passwd",
            ];
            let mut matched_kv = false;
            for key in KV_KEYS {
                if matches_ascii_ci(&chars, i, key) {
                    let mut j = i + key.len();
                    // Allow optional quote before separator (`"api_key": "..."`)
                    let mut has_end_quote = false;
                    if j < n && (chars[j] == '"' || chars[j] == '\'') {
                        has_end_quote = true;
                        j += 1;
                    }
                    while j < n && chars[j] == ' ' {
                        j += 1;
                    }
                    if j < n && (chars[j] == '=' || chars[j] == ':') {
                        let sep_end = j + 1;
                        let mut k = sep_end;
                        while k < n && chars[k] == ' ' {
                            k += 1;
                        }
                        let val_quote = if k < n && (chars[k] == '"' || chars[k] == '\'') {
                            let q = chars[k];
                            k += 1;
                            Some(q)
                        } else {
                            None
                        };
                        let val_start = k;
                        while k < n {
                            let c = chars[k];
                            if let Some(q) = val_quote {
                                if c == q {
                                    break;
                                }
                            } else if c.is_whitespace() || matches!(c, ',' | ';' | '&' | ')' | '}') {
                                break;
                            }
                            k += 1;
                        }
                        if k > val_start {
                            // Keep key + separator + opening quote, redact value
                            for ch in &chars[i..val_start] {
                                out.push(*ch);
                            }
                            out.push_str("[REDACTED]");
                            if let Some(q) = val_quote {
                                if k < n && chars[k] == q {
                                    out.push(q);
                                    k += 1;
                                }
                            }
                            let _ = has_end_quote;
                            i = k;
                            matched_kv = true;
                            break;
                        }
                    }
                }
            }
            if matched_kv {
                continue;
            }
        }

        out.push(chars[i]);
        i += 1;
    }
    out
}

fn is_token_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '+' | '/' | '=')
}

fn is_ident_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}

fn matches_exact(chars: &[char], idx: usize, needle: &str) -> bool {
    let mut k = idx;
    for nc in needle.chars() {
        if k >= chars.len() || chars[k] != nc {
            return false;
        }
        k += 1;
    }
    true
}

fn matches_ascii_ci(chars: &[char], idx: usize, needle: &str) -> bool {
    let mut k = idx;
    for nc in needle.chars() {
        if k >= chars.len() || !chars[k].eq_ignore_ascii_case(&nc) {
            return false;
        }
        k += 1;
    }
    true
}

/// Redact secrets FIRST, then trim whitespace and slice to at most `limit` characters.
pub fn redact_before_truncate(text: &str, limit: usize) -> String {
    let redacted = redact_secrets(text);
    let trimmed = redacted.trim();
    if trimmed.chars().count() <= limit {
        trimmed.to_string()
    } else if limit <= 1 {
        trimmed.chars().take(limit).collect()
    } else {
        let mut s: String = trimmed.chars().take(limit - 1).collect();
        s.push('…');
        s
    }
}

/// Redact all string leaves inside an arbitrary JSON value (used before logging arguments/results).
pub fn redact_json_value(val: &Value) -> Value {
    match val {
        Value::String(s) => Value::String(redact_secrets(s)),
        Value::Array(arr) => Value::Array(arr.iter().map(redact_json_value).collect()),
        Value::Object(obj) => {
            let mut out = Map::new();
            for (k, v) in obj {
                let low = k.to_ascii_lowercase();
                if (low.contains("secret")
                    || low.contains("password")
                    || low.contains("api_key")
                    || low.contains("apikey")
                    || low.contains("access_token")
                    || low == "authorization")
                    && v.is_string()
                {
                    out.insert(k.clone(), Value::String("[REDACTED]".to_string()));
                } else {
                    out.insert(k.clone(), redact_json_value(v));
                }
            }
            Value::Object(out)
        }
        other => other.clone(),
    }
}

// ---------------------------------------------------------------------------
// 4. Budget Trimmer with `SPILL_HINT = false` (OpenMausBot `server/mcp-gate.ts`)
//    Empirical law: never leak spilled file paths back to the model by default,
//    because the model reads the full file back into context.
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrimOptions {
    pub budget_chars: usize,
    /// Empirical default is `false`: do NOT tell the model where spilled bytes live.
    pub spill_hint: bool,
    pub spill_dir: Option<PathBuf>,
}

impl Default for TrimOptions {
    fn default() -> Self {
        Self {
            budget_chars: 12_000,
            spill_hint: false,
            spill_dir: None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct TrimOutcome {
    pub text: String,
    pub trimmed: bool,
    pub original_chars: usize,
    pub spill_path: Option<PathBuf>,
}

static SPILL_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Redact-before-truncate and budget-trim a large tool result text.
/// Optionally writes the redacted full text to `0600` spill file when `spill_dir` is set,
/// while honoring `SPILL_HINT = false` (never revealing the path to the model unless enabled).
pub fn trim_tool_result_text(tool_name: &str, raw_text: &str, opts: &TrimOptions) -> TrimOutcome {
    let redacted = redact_secrets(raw_text);
    let orig_chars = redacted.chars().count();
    let budget = opts.budget_chars.max(128);
    if orig_chars <= budget {
        return TrimOutcome {
            text: redacted,
            trimmed: false,
            original_chars: orig_chars,
            spill_path: None,
        };
    }

    let spill_path = opts
        .spill_dir
        .as_deref()
        .and_then(|dir| write_spill_file(dir, tool_name, &redacted));

    let notice = if opts.spill_hint {
        if let Some(ref p) = spill_path {
            format!(
                "\n... [trimmed {} chars from {}; full output saved at {}]",
                orig_chars.saturating_sub(budget),
                tool_name,
                p.display()
            )
        } else {
            format!(
                "\n... [trimmed {} chars from {}]",
                orig_chars.saturating_sub(budget),
                tool_name
            )
        }
    } else {
        format!(
            "\n... [trimmed {} chars from {} to fit context budget]",
            orig_chars.saturating_sub(budget),
            tool_name
        )
    };

    let notice_chars = notice.chars().count();
    let keep = budget.saturating_sub(notice_chars).max(64);
    let head = (keep * 3) / 4;
    let tail = keep.saturating_sub(head);
    let head_str: String = redacted.chars().take(head).collect();
    let tail_str: String = if tail > 0 {
        redacted
            .chars()
            .skip(orig_chars.saturating_sub(tail))
            .collect()
    } else {
        String::new()
    };

    let combined = if tail_str.is_empty() {
        format!("{head_str}{notice}")
    } else {
        format!("{head_str}{notice}\n{tail_str}")
    };

    TrimOutcome {
        text: combined,
        trimmed: true,
        original_chars: orig_chars,
        spill_path,
    }
}

/// Redact and budget-trim a JSON tool result, returning valid JSON or a compact redacted summary.
pub fn trim_tool_result_json(tool_name: &str, raw: &Value, opts: &TrimOptions) -> (Value, bool) {
    let redacted = redact_json_value(raw);
    let serialized = serde_json::to_string(&redacted).unwrap_or_else(|_| "{}".to_string());
    if serialized.chars().count() <= opts.budget_chars.max(128) {
        return (redacted, false);
    }
    let outcome = trim_tool_result_text(tool_name, &serialized, opts);
    let ok_flag = redacted
        .get("ok")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);
    let trimmed_val = serde_json::json!({
        "ok": ok_flag,
        "trimmed": true,
        "original_chars": outcome.original_chars,
        "preview": outcome.text,
    });
    (trimmed_val, true)
}

fn write_spill_file(dir: &Path, tool_name: &str, text: &str) -> Option<PathBuf> {
    let _ = fs::create_dir_all(dir);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
    }
    sweep_old_spills(dir, Duration::from_secs(24 * 3600));
    let safe: String = tool_name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-') {
                c
            } else {
                '-'
            }
        })
        .take(60)
        .collect();
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let seq = SPILL_COUNTER.fetch_add(1, Ordering::Relaxed);
    let path = dir.join(format!("{ts}-{}-{seq}-{safe}.json", std::process::id()));
    let mut opts = OpenOptions::new();
    opts.create(true).write(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts.open(&path).ok()?;
    f.write_all(text.as_bytes()).ok()?;
    Some(path)
}

fn sweep_old_spills(dir: &Path, max_age: Duration) {
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let now = SystemTime::now();
    for entry in rd.flatten() {
        if let Ok(meta) = entry.metadata() {
            if let Ok(mtime) = meta.modified() {
                if now.duration_since(mtime).unwrap_or_default() > max_age {
                    let _ = fs::remove_file(entry.path());
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 5. Real-Event-Only Voice Narration Verdict (Jarhead `MIT` pattern)
//    Never speak raw tool names or synthetic holding fillers; keep mechanical
//    tool chatter on `"timeline"` and speak only verified outcomes/questions.
// ---------------------------------------------------------------------------

pub fn narration_verdict(event_kind: &str, text: &str) -> &'static str {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return "timeline";
    }
    match event_kind {
        "turn.completed" | "turn.failed" | "tool.approval_required" | "turn.escalated" => {
            // Do not read raw tool IDs like `xdive_surface_draw` or `catalog__search` aloud
            if trimmed.contains("__") && trimmed.split_whitespace().count() <= 3 {
                return "timeline";
            }
            "speak"
        }
        _ => "timeline",
    }
}
