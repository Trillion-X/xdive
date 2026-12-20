//! Unbounded per-worker Mailbox & Coalescing State Machine plus deterministic
//! probe/spawn/wait-arg helpers. Zero hardcoded actor caps or society leaks.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::sync::{Mutex, OnceLock};

pub const DEFAULT_PENDING_MAX_CHARS: usize = 8000;
pub const MIN_PENDING_MAX_CHARS: usize = 64;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CoalescedIntent {
    pub parts: Vec<(i64, String)>,
    pub coalesced_turns: usize,
    pub dropped_turns: usize,
    pub first_at_ms: i64,
    pub updated_at_ms: i64,
    pub max_chars: usize,
    pub argv: Option<Vec<String>>,
}

impl CoalescedIntent {
    pub fn new(max_chars: usize) -> Self {
        Self {
            parts: Vec::new(),
            coalesced_turns: 0,
            dropped_turns: 0,
            first_at_ms: 0,
            updated_at_ms: 0,
            max_chars,
            argv: None,
        }
    }

    pub fn merge(
        &mut self,
        words: &str,
        now_ms: i64,
        argv: Option<Vec<String>>,
        include_monotonic_offsets: bool,
    ) {
        let text = words.trim();
        if self.parts.is_empty() && self.coalesced_turns == 0 {
            self.first_at_ms = now_ms;
        }
        self.updated_at_ms = now_ms.max(self.first_at_ms);
        self.coalesced_turns += 1;
        if let Some(a) = argv {
            self.argv = Some(a);
        }
        if !text.is_empty() {
            self.parts.push((self.updated_at_ms, text.to_string()));
        }
        self.enforce_cap(include_monotonic_offsets);
    }

    fn effective_cap(&self) -> Option<usize> {
        if self.max_chars == 0 {
            None
        } else {
            Some(self.max_chars.max(MIN_PENDING_MAX_CHARS))
        }
    }

    fn enforce_cap(&mut self, include_monotonic_offsets: bool) {
        let Some(cap) = self.effective_cap() else {
            return;
        };
        while self.parts.len() > 1 && self.render_unclamped(include_monotonic_offsets).chars().count() > cap {
            self.parts.remove(0);
            self.dropped_turns += 1;
        }
        if self.parts.len() == 1 && self.parts[0].1.chars().count() > cap {
            let truncated = truncate_with_ellipsis(&self.parts[0].1, cap);
            self.parts[0].1 = truncated;
        }
    }

    fn render_unclamped(&self, include_monotonic_offsets: bool) -> String {
        if self.parts.is_empty() {
            return String::new();
        }
        if self.parts.len() == 1 && self.dropped_turns == 0 {
            return self.parts[0].1.clone();
        }
        let span_s = ((self.updated_at_ms - self.first_at_ms).max(0) as f64) / 1000.0;
        let mut header = format!("[coalesced {} turns over {:.1}s", self.coalesced_turns, span_s);
        if self.dropped_turns > 0 {
            header.push_str(&format!("; {} earlier trimmed", self.dropped_turns));
        }
        header.push(']');
        let mut lines = Vec::with_capacity(self.parts.len() + 1);
        lines.push(header);
        for (ts, text) in &self.parts {
            if include_monotonic_offsets {
                let delta_s = ((*ts - self.first_at_ms).max(0) as f64) / 1000.0;
                lines.push(format!("[+{:.1}s] {}", delta_s, text));
            } else {
                lines.push(text.clone());
            }
        }
        lines.join("\n")
    }

    pub fn render(&self, include_monotonic_offsets: bool) -> String {
        let rendered = self.render_unclamped(include_monotonic_offsets);
        if rendered.is_empty() {
            return rendered;
        }
        if let Some(cap) = self.effective_cap() {
            if rendered.chars().count() > cap {
                return truncate_with_ellipsis(&rendered, cap);
            }
        }
        rendered
    }
}

fn truncate_with_ellipsis(s: &str, cap: usize) -> String {
    let take_n = cap.saturating_sub(1);
    let prefix: String = s.chars().take(take_n).collect();
    let trimmed = prefix.trim_end();
    let mut out = String::with_capacity(trimmed.len() + 3);
    out.push_str(trimmed);
    out.push('…');
    out
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkerMailbox {
    pub chat: String,
    pub in_flight: bool,
    pub started_at_ms: Option<i64>,
    pub pending: Option<CoalescedIntent>,
    pub external_busy: bool,
    pub last_argv: Option<Vec<String>>,
    pub last_error: Option<String>,
    pub total_dispatches: usize,
    pub total_coalesced: usize,
    pub total_steered: usize,
}

impl WorkerMailbox {
    pub fn new(chat: String) -> Self {
        Self {
            chat,
            in_flight: false,
            started_at_ms: None,
            pending: None,
            external_busy: false,
            last_argv: None,
            last_error: None,
            total_dispatches: 0,
            total_coalesced: 0,
            total_steered: 0,
        }
    }

    pub fn is_busy(&self) -> bool {
        self.in_flight || self.external_busy
    }

    pub fn coalesce(
        &mut self,
        words: &str,
        now_ms: i64,
        argv: Option<Vec<String>>,
        max_chars: usize,
        include_monotonic_offsets: bool,
    ) -> &CoalescedIntent {
        if self.pending.is_none() {
            self.pending = Some(CoalescedIntent::new(max_chars));
        }
        let slot = self.pending.as_mut().unwrap();
        slot.merge(words, now_ms, argv, include_monotonic_offsets);
        self.total_coalesced += 1;
        self.pending.as_ref().unwrap()
    }

    pub fn pop_pending(&mut self, include_monotonic_offsets: bool) -> Option<(String, Option<Vec<String>>)> {
        let slot = self.pending.take()?;
        let rendered = slot.render(include_monotonic_offsets);
        if rendered.is_empty() {
            return None;
        }
        let argv = slot.argv.or_else(|| self.last_argv.clone());
        Some((rendered, argv))
    }

    pub fn snapshot(&self, now_ms: i64) -> WorkerSnapshot {
        let busy = self.is_busy();
        let elapsed_ms = if busy {
            self.started_at_ms.map(|s| (now_ms - s).max(0))
        } else {
            None
        };
        WorkerSnapshot {
            chat: self.chat.clone(),
            in_flight: busy,
            started_at_ms: if busy { self.started_at_ms } else { None },
            elapsed_ms,
            pending_count: usize::from(self.pending.is_some()),
            coalesced_turns: self.pending.as_ref().map_or(0, |p| p.coalesced_turns),
            total_dispatches: self.total_dispatches,
            total_coalesced: self.total_coalesced,
            total_steered: self.total_steered,
            last_error: self.last_error.clone(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct WorkerSnapshot {
    pub chat: String,
    pub in_flight: bool,
    pub started_at_ms: Option<i64>,
    pub elapsed_ms: Option<i64>,
    pub pending_count: usize,
    pub coalesced_turns: usize,
    pub total_dispatches: usize,
    pub total_coalesced: usize,
    pub total_steered: usize,
    pub last_error: Option<String>,
}

impl WorkerSnapshot {
    pub fn empty(chat: String) -> Self {
        Self {
            chat,
            in_flight: false,
            started_at_ms: None,
            elapsed_ms: None,
            pending_count: 0,
            coalesced_turns: 0,
            total_dispatches: 0,
            total_coalesced: 0,
            total_steered: 0,
            last_error: None,
        }
    }
}

#[derive(Debug, Default)]
pub struct MailboxRegistry {
    mailboxes: BTreeMap<String, WorkerMailbox>,
}

impl MailboxRegistry {
    pub fn new() -> Self {
        Self {
            mailboxes: BTreeMap::new(),
        }
    }

    fn entry_mut(&mut self, chat: &str) -> &mut WorkerMailbox {
        self.mailboxes
            .entry(chat.to_string())
            .or_insert_with(|| WorkerMailbox::new(chat.to_string()))
    }

    pub fn set_worker_busy(&mut self, chat: &str, busy: bool, now_ms: i64) -> WorkerSnapshot {
        let mbox = self.entry_mut(chat);
        mbox.external_busy = busy;
        if busy && mbox.started_at_ms.is_none() {
            mbox.started_at_ms = Some(now_ms);
        } else if !busy && !mbox.in_flight {
            mbox.started_at_ms = None;
        }
        mbox.snapshot(now_ms)
    }

    pub fn is_busy(&self, chat: &str) -> (bool, bool, bool) {
        match self.mailboxes.get(chat) {
            Some(mbox) => (mbox.is_busy(), mbox.in_flight, mbox.external_busy),
            None => (false, false, false),
        }
    }

    pub fn enqueue_or_dispatch(
        &mut self,
        chat: &str,
        words: &str,
        argv: Option<Vec<String>>,
        now_ms: i64,
        has_steer: bool,
        max_chars: usize,
        include_monotonic_offsets: bool,
    ) -> Value {
        let mbox = self.entry_mut(chat);
        if mbox.is_busy() {
            if has_steer {
                mbox.total_steered += 1;
                let snap = mbox.snapshot(now_ms);
                return json!({
                    "ok": true,
                    "action": "steer",
                    "words": words,
                    "snapshot": snap,
                });
            }
            mbox.coalesce(words, now_ms, argv, max_chars, include_monotonic_offsets);
            let snap = mbox.snapshot(now_ms);
            return json!({
                "ok": true,
                "action": "coalesced",
                "pending_count": snap.pending_count,
                "coalesced_turns": snap.coalesced_turns,
                "snapshot": snap,
            });
        }
        // Atomic idle -> in_flight transition.
        mbox.in_flight = true;
        mbox.started_at_ms = Some(now_ms);
        if let Some(ref a) = argv {
            mbox.last_argv = Some(a.clone());
        }
        mbox.last_error = None;
        mbox.total_dispatches += 1;
        let dispatch_argv = argv.or_else(|| mbox.last_argv.clone());
        let snap = mbox.snapshot(now_ms);
        json!({
            "ok": true,
            "action": "dispatch",
            "words": words,
            "argv": dispatch_argv,
            "snapshot": snap,
        })
    }

    pub fn coalesce_pending(
        &mut self,
        chat: &str,
        words: &str,
        argv: Option<Vec<String>>,
        now_ms: i64,
        max_chars: usize,
        include_monotonic_offsets: bool,
    ) -> Value {
        let mbox = self.entry_mut(chat);
        let rendered = {
            let slot = mbox.coalesce(words, now_ms, argv, max_chars, include_monotonic_offsets);
            slot.render(include_monotonic_offsets)
        };
        let snap = mbox.snapshot(now_ms);
        json!({
            "ok": true,
            "rendered": rendered,
            "coalesced_turns": snap.coalesced_turns,
            "dropped_turns": mbox.pending.as_ref().map_or(0, |p| p.dropped_turns),
            "snapshot": snap,
        })
    }

    pub fn finish_dispatch_and_next(
        &mut self,
        chat: &str,
        now_ms: i64,
        failed: Option<String>,
        blocks_until_turn_complete: bool,
        include_monotonic_offsets: bool,
    ) -> Value {
        let Some(mbox) = self.mailboxes.get_mut(chat) else {
            return json!({"ok": true, "action": "done", "snapshot": WorkerSnapshot::empty(chat.to_string())});
        };
        if let Some(err) = failed {
            mbox.last_error = Some(err.clone());
            mbox.in_flight = false;
            if !mbox.external_busy {
                mbox.started_at_ms = None;
            }
            return json!({
                "ok": true,
                "action": "failed",
                "error": err,
                "snapshot": mbox.snapshot(now_ms),
            });
        }
        if !blocks_until_turn_complete {
            mbox.external_busy = true;
            mbox.in_flight = false;
            return json!({
                "ok": true,
                "action": "external_busy",
                "snapshot": mbox.snapshot(now_ms),
            });
        }
        if mbox.external_busy {
            mbox.in_flight = false;
            return json!({
                "ok": true,
                "action": "external_busy",
                "snapshot": mbox.snapshot(now_ms),
            });
        }
        if let Some((next_words, next_argv)) = mbox.pop_pending(include_monotonic_offsets) {
            mbox.total_dispatches += 1;
            if let Some(ref a) = next_argv {
                mbox.last_argv = Some(a.clone());
            }
            return json!({
                "ok": true,
                "action": "dispatch_next",
                "words": next_words,
                "argv": next_argv,
                "snapshot": mbox.snapshot(now_ms),
            });
        }
        mbox.in_flight = false;
        mbox.started_at_ms = None;
        json!({
            "ok": true,
            "action": "done",
            "snapshot": mbox.snapshot(now_ms),
        })
    }

    pub fn abort_in_flight(&mut self, chat: &str, now_ms: i64) -> Value {
        if let Some(mbox) = self.mailboxes.get_mut(chat) {
            mbox.in_flight = false;
            if !mbox.external_busy {
                mbox.started_at_ms = None;
            }
            return json!({"ok": true, "snapshot": mbox.snapshot(now_ms)});
        }
        json!({"ok": true, "snapshot": WorkerSnapshot::empty(chat.to_string())})
    }

    pub fn drain_next_for_idle(
        &mut self,
        chat: &str,
        now_ms: i64,
        include_monotonic_offsets: bool,
    ) -> Value {
        let Some(mbox) = self.mailboxes.get_mut(chat) else {
            return json!({
                "ok": true,
                "action": "idle",
                "words": Value::Null,
                "argv": Value::Null,
                "snapshot": WorkerSnapshot::empty(chat.to_string()),
            });
        };
        mbox.external_busy = false;
        if mbox.in_flight {
            return json!({
                "ok": true,
                "action": "still_in_flight",
                "words": Value::Null,
                "argv": Value::Null,
                "snapshot": mbox.snapshot(now_ms),
            });
        }
        let Some((words, argv)) = mbox.pop_pending(include_monotonic_offsets) else {
            mbox.started_at_ms = None;
            return json!({
                "ok": true,
                "action": "idle",
                "words": Value::Null,
                "argv": Value::Null,
                "snapshot": mbox.snapshot(now_ms),
            });
        };
        let valid_argv = argv.filter(|a| !a.is_empty());
        let Some(run_argv) = valid_argv else {
            mbox.started_at_ms = None;
            return json!({
                "ok": true,
                "action": "idle",
                "words": Value::Null,
                "argv": Value::Null,
                "snapshot": mbox.snapshot(now_ms),
            });
        };
        mbox.in_flight = true;
        mbox.started_at_ms = Some(now_ms);
        mbox.last_argv = Some(run_argv.clone());
        mbox.last_error = None;
        mbox.total_dispatches += 1;
        json!({
            "ok": true,
            "action": "dispatch",
            "words": words,
            "argv": run_argv,
            "snapshot": mbox.snapshot(now_ms),
        })
    }

    pub fn mailbox_state(&self, chat: Option<&str>, now_ms: i64) -> Value {
        if let Some(cid) = chat {
            let snap = match self.mailboxes.get(cid) {
                Some(mbox) => mbox.snapshot(now_ms),
                None => WorkerSnapshot::empty(cid.to_string()),
            };
            return json!(snap);
        }
        let mut workers: BTreeMap<String, WorkerSnapshot> = BTreeMap::new();
        let mut in_flight_workers: Vec<String> = Vec::new();
        let mut pending_count = 0usize;
        let mut coalesced_turns = 0usize;
        let mut total_dispatches = 0usize;
        let mut total_coalesced = 0usize;
        let mut total_steered = 0usize;

        for (cid, mbox) in &self.mailboxes {
            let snap = mbox.snapshot(now_ms);
            if snap.in_flight {
                in_flight_workers.push(cid.clone());
            }
            pending_count += snap.pending_count;
            coalesced_turns += snap.coalesced_turns;
            total_dispatches += snap.total_dispatches;
            total_coalesced += snap.total_coalesced;
            total_steered += snap.total_steered;
            workers.insert(cid.clone(), snap);
        }

        json!({
            "in_flight": !in_flight_workers.is_empty(),
            "in_flight_count": in_flight_workers.len(),
            "in_flight_workers": in_flight_workers,
            "pending_count": pending_count,
            "coalesced_turns": coalesced_turns,
            "total_dispatches": total_dispatches,
            "total_coalesced": total_coalesced,
            "total_steered": total_steered,
            "workers": workers,
        })
    }

    pub fn reset(&mut self, chat: Option<&str>) {
        match chat {
            Some(cid) => {
                self.mailboxes.remove(cid);
            }
            None => self.mailboxes.clear(),
        }
    }
}

fn global_registry() -> &'static Mutex<MailboxRegistry> {
    static REG: OnceLock<Mutex<MailboxRegistry>> = OnceLock::new();
    REG.get_or_init(|| Mutex::new(MailboxRegistry::new()))
}

// ------------------------------------------------------------------ Deterministic Wake Helpers

fn extract_json_path<'a>(obj: &'a Value, dotted_path: &str) -> Option<&'a Value> {
    let mut cur = obj;
    for part in dotted_path.split('.') {
        cur = cur.as_object()?.get(part)?;
    }
    Some(cur)
}

fn contains_word_ci(haystack_lower: &str, needle_lower: &str) -> bool {
    if needle_lower.is_empty() {
        return false;
    }
    let h_chars: Vec<char> = haystack_lower.chars().collect();
    let n_chars: Vec<char> = needle_lower.chars().collect();
    if n_chars.len() > h_chars.len() {
        return false;
    }
    let is_word = |c: char| c.is_alphanumeric() || c == '_';
    for i in 0..=(h_chars.len() - n_chars.len()) {
        if i > 0 && is_word(h_chars[i - 1]) {
            continue;
        }
        let end = i + n_chars.len();
        if end < h_chars.len() && is_word(h_chars[end]) {
            continue;
        }
        if h_chars[i..end] == n_chars[..] {
            return true;
        }
    }
    false
}

pub fn interpret_probe_output(
    raw: &str,
    busy_statuses: &[String],
    idle_statuses: &[String],
    status_paths: &[String],
) -> Option<bool> {
    let text = raw.trim();
    if text.is_empty() {
        return None;
    }
    let busy_vals: Vec<String> = if busy_statuses.is_empty() {
        vec!["running".into(), "busy".into(), "working".into()]
    } else {
        busy_statuses.iter().map(|s| s.trim().to_lowercase()).collect()
    };
    let idle_vals: Vec<String> = if idle_statuses.is_empty() {
        vec!["idle".into(), "ready".into(), "completed".into(), "done".into()]
    } else {
        idle_statuses.iter().map(|s| s.trim().to_lowercase()).collect()
    };
    let paths: Vec<String> = if status_paths.is_empty() {
        vec!["status".into(), "state".into()]
    } else {
        status_paths.to_vec()
    };

    let json_slice = match text.find('{') {
        Some(idx) => &text[idx..],
        None => text,
    };
    if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(json_slice) {
        if let Some(Value::Bool(b)) = map.get("busy") {
            return Some(*b);
        }
        if let Some(Value::Bool(b)) = map.get("in_flight") {
            return Some(*b);
        }
        let wrapped = Value::Object(map);
        for p in &paths {
            if let Some(val) = extract_json_path(&wrapped, p) {
                match val {
                    Value::Bool(b) => return Some(*b),
                    Value::String(s) if !s.trim().is_empty() => {
                        let norm = s.trim().to_lowercase();
                        if busy_vals.iter().any(|b| b == &norm) {
                            return Some(true);
                        }
                        if idle_vals.iter().any(|i| i == &norm) {
                            return Some(false);
                        }
                    }
                    _ => {}
                }
            }
        }
        return None;
    }

    let low = text.to_lowercase();
    for b in &busy_vals {
        if contains_word_ci(&low, b) {
            return Some(true);
        }
    }
    for i in &idle_vals {
        if contains_word_ci(&low, i) {
            return Some(false);
        }
    }
    None
}

pub fn parse_spawn_output(raw: &str) -> Option<String> {
    let text = raw.trim();
    if text.is_empty() {
        return None;
    }
    let json_slice = match text.find('{') {
        Some(idx) => &text[idx..],
        None => text,
    };
    match serde_json::from_str::<Value>(json_slice) {
        Ok(Value::Object(map)) => {
            for key in ["threadId", "thread_id", "session_id", "conversation_id", "id"] {
                if let Some(val) = map.get(key) {
                    match val {
                        Value::String(s) if !s.is_empty() => return Some(s.clone()),
                        Value::Number(n) => return Some(n.to_string()),
                        _ => {}
                    }
                }
            }
            None
        }
        Ok(Value::String(s)) if !s.trim().is_empty() => Some(s.trim().to_string()),
        Ok(_) => None,
        Err(_) => text.lines().last().map(|s| s.trim().to_string()).filter(|s| !s.is_empty()),
    }
}

pub fn apply_wait_args(
    argv: &[String],
    supports_wait_flag: bool,
    wait_args: &[String],
    wait_args_index: Option<i64>,
    wait: bool,
) -> Vec<String> {
    let mut out = argv.to_vec();
    if !wait || !supports_wait_flag || wait_args.is_empty() {
        return out;
    }
    let to_add: Vec<String> = wait_args
        .iter()
        .filter(|flag| !flag.is_empty() && !out.iter().any(|a| a == *flag))
        .cloned()
        .collect();
    if to_add.is_empty() {
        return out;
    }
    if let Some(idx) = wait_args_index {
        if idx >= 1 && (idx as usize) <= out.len() {
            let pos = idx as usize;
            out.splice(pos..pos, to_add);
            return out;
        }
    }
    if out.len() >= 2 && out.last().map(|s| s.as_str()) == Some("-") {
        let pos = out.len() - 1;
        out.splice(pos..pos, to_add);
        return out;
    }
    out.extend(to_add);
    out
}

// ------------------------------------------------------------------ JSON Dispatch

pub fn handle_mailbox_op_in(reg: &mut MailboxRegistry, req: &Value) -> Value {
    let Some(op) = req.get("op").and_then(|v| v.as_str()) else {
        return json!({"ok": false, "error": "missing op"});
    };
    let now_ms = req.get("now_ms").and_then(|v| v.as_i64()).unwrap_or(0);
    let max_chars = req
        .get("max_chars")
        .and_then(|v| v.as_u64())
        .map(|v| v as usize)
        .unwrap_or(DEFAULT_PENDING_MAX_CHARS);
    let include_offsets = req
        .get("include_monotonic_offsets")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);

    match op {
        "set_worker_busy" => {
            let Some(chat) = req.get("chat").and_then(|v| v.as_str()) else {
                return json!({"ok": false, "error": "missing chat"});
            };
            let busy = req.get("busy").and_then(|v| v.as_bool()).unwrap_or(true);
            let snap = reg.set_worker_busy(chat, busy, now_ms);
            json!({"ok": true, "snapshot": snap})
        }
        "is_busy" => {
            let Some(chat) = req.get("chat").and_then(|v| v.as_str()) else {
                return json!({"ok": false, "error": "missing chat"});
            };
            let (busy, in_flight, external_busy) = reg.is_busy(chat);
            json!({
                "ok": true,
                "chat": chat,
                "busy": busy,
                "in_flight": in_flight,
                "external_busy": external_busy,
            })
        }
        "enqueue_or_dispatch" => {
            let Some(chat) = req.get("chat").and_then(|v| v.as_str()) else {
                return json!({"ok": false, "error": "missing chat"});
            };
            let words = req.get("words").and_then(|v| v.as_str()).unwrap_or("");
            let argv = parse_string_vec(req.get("argv"));
            let has_steer = req.get("has_steer").and_then(|v| v.as_bool()).unwrap_or(false);
            reg.enqueue_or_dispatch(chat, words, argv, now_ms, has_steer, max_chars, include_offsets)
        }
        "coalesce_pending" => {
            let Some(chat) = req.get("chat").and_then(|v| v.as_str()) else {
                return json!({"ok": false, "error": "missing chat"});
            };
            let words = req.get("words").and_then(|v| v.as_str()).unwrap_or("");
            let argv = parse_string_vec(req.get("argv"));
            reg.coalesce_pending(chat, words, argv, now_ms, max_chars, include_offsets)
        }
        "finish_dispatch_and_next" => {
            let Some(chat) = req.get("chat").and_then(|v| v.as_str()) else {
                return json!({"ok": false, "error": "missing chat"});
            };
            let failed = req.get("failed").and_then(|v| v.as_str()).map(String::from);
            let blocks = req
                .get("blocks_until_turn_complete")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            reg.finish_dispatch_and_next(chat, now_ms, failed, blocks, include_offsets)
        }
        "abort_in_flight" => {
            let Some(chat) = req.get("chat").and_then(|v| v.as_str()) else {
                return json!({"ok": false, "error": "missing chat"});
            };
            reg.abort_in_flight(chat, now_ms)
        }
        "drain_next_for_idle" => {
            let Some(chat) = req.get("chat").and_then(|v| v.as_str()) else {
                return json!({"ok": false, "error": "missing chat"});
            };
            reg.drain_next_for_idle(chat, now_ms, include_offsets)
        }
        "mailbox_state" => {
            let chat = req.get("chat").and_then(|v| v.as_str());
            let state = reg.mailbox_state(chat, now_ms);
            json!({"ok": true, "state": state})
        }
        "reset" => {
            let chat = req.get("chat").and_then(|v| v.as_str());
            reg.reset(chat);
            json!({"ok": true})
        }
        "interpret_probe_output" => {
            let raw = req.get("raw").and_then(|v| v.as_str()).unwrap_or("");
            let busy_s = parse_string_vec(req.get("busy_statuses")).unwrap_or_default();
            let idle_s = parse_string_vec(req.get("idle_statuses")).unwrap_or_default();
            let paths = parse_string_vec(req.get("status_paths")).unwrap_or_default();
            let verdict = interpret_probe_output(raw, &busy_s, &idle_s, &paths);
            json!({"ok": true, "verdict": verdict})
        }
        "parse_spawn_output" => {
            let raw = req.get("raw").and_then(|v| v.as_str()).unwrap_or("");
            let thread_id = parse_spawn_output(raw);
            json!({"ok": true, "thread_id": thread_id})
        }
        "apply_wait_args" => {
            let argv = parse_string_vec(req.get("argv")).unwrap_or_default();
            let supports = req
                .get("supports_wait_flag")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let wait_args = parse_string_vec(req.get("wait_args")).unwrap_or_default();
            let idx = req.get("wait_args_index").and_then(|v| v.as_i64());
            let wait = req.get("wait").and_then(|v| v.as_bool()).unwrap_or(true);
            let out = apply_wait_args(&argv, supports, &wait_args, idx, wait);
            json!({"ok": true, "argv": out})
        }
        other => json!({"ok": false, "error": format!("unknown mailbox op: {other}")}),
    }
}

pub fn handle_mailbox_op(req: &Value) -> Value {
    let mut reg = global_registry().lock().unwrap_or_else(|e| e.into_inner());
    handle_mailbox_op_in(&mut reg, req)
}

fn parse_string_vec(v: Option<&Value>) -> Option<Vec<String>> {
    let arr = v?.as_array()?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        if let Some(s) = item.as_str() {
            out.push(s.to_string());
        } else if !item.is_null() {
            out.push(item.to_string());
        }
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unbounded_100_parallel_workers_dispatch_concurrently() {
        let mut reg = MailboxRegistry::new();
        for i in 1..=100 {
            let chat = format!("worker-{i}");
            let r = reg.enqueue_or_dispatch(&chat, &format!("task {i}"), Some(vec!["bin".into()]), 1000, false, 8000, true);
            assert_eq!(r["action"], "dispatch");
        }
        let state = reg.mailbox_state(None, 1050);
        assert_eq!(state["in_flight"], true);
        assert_eq!(state["in_flight_count"], 100);
        assert_eq!(state["total_dispatches"], 100);
    }

    #[test]
    fn busy_worker_coalesces_many_turns_and_drains_once() {
        let mut reg = MailboxRegistry::new();
        let r1 = reg.enqueue_or_dispatch("c1", "first", Some(vec!["cmd".into()]), 1000, false, 8000, true);
        assert_eq!(r1["action"], "dispatch");
        assert!(reg.is_busy("c1").0);

        for i in 1..=35 {
            let rc = reg.enqueue_or_dispatch(
                "c1",
                &format!("followup {i}"),
                Some(vec!["cmd".into()]),
                1000 + i * 100,
                false,
                8000,
                true,
            );
            assert_eq!(rc["action"], "coalesced");
        }
        let snap = reg.mailbox_state(Some("c1"), 5000);
        assert_eq!(snap["pending_count"], 1);
        assert_eq!(snap["coalesced_turns"], 35);
        assert_eq!(snap["total_coalesced"], 35);

        let nxt = reg.finish_dispatch_and_next("c1", 5000, None, true, true);
        assert_eq!(nxt["action"], "dispatch_next");
        let words = nxt["words"].as_str().unwrap();
        assert!(words.starts_with("[coalesced 35 turns over 3.4s]"));
        assert!(words.contains("[+0.0s] followup 1"));
        assert!(words.contains("[+3.4s] followup 35"));

        let done = reg.finish_dispatch_and_next("c1", 5200, None, true, true);
        assert_eq!(done["action"], "done");
        assert!(!reg.is_busy("c1").0);
    }

    #[test]
    fn single_coalesced_turn_renders_plain_without_header() {
        let mut reg = MailboxRegistry::new();
        reg.enqueue_or_dispatch("c1", "one", Some(vec!["cmd".into()]), 100, false, 8000, true);
        reg.enqueue_or_dispatch("c1", "two", Some(vec!["cmd".into()]), 200, false, 8000, true);
        let nxt = reg.finish_dispatch_and_next("c1", 300, None, true, true);
        assert_eq!(nxt["action"], "dispatch_next");
        assert_eq!(nxt["words"], "two");
    }

    #[test]
    fn external_busy_and_drain_next_for_idle_flushes_pending() {
        let mut reg = MailboxRegistry::new();
        reg.set_worker_busy("w1", true, 1000);
        assert!(reg.is_busy("w1").0);

        let rc = reg.enqueue_or_dispatch("w1", "queued while busy", Some(vec!["run".into()]), 1200, false, 8000, true);
        assert_eq!(rc["action"], "coalesced");

        let d = reg.drain_next_for_idle("w1", 1500, true);
        assert_eq!(d["action"], "dispatch");
        assert_eq!(d["words"], "queued while busy");
        assert_eq!(d["argv"], json!(["run"]));
        assert!(reg.is_busy("w1").0);

        let done = reg.finish_dispatch_and_next("w1", 1600, None, true, true);
        assert_eq!(done["action"], "done");
        assert!(!reg.is_busy("w1").0);
    }

    #[test]
    fn steer_increments_total_steered_without_coalescing() {
        let mut reg = MailboxRegistry::new();
        reg.set_worker_busy("w-steer", true, 500);
        let rs = reg.enqueue_or_dispatch("w-steer", "adjust spacing", Some(vec!["send".into()]), 600, true, 8000, true);
        assert_eq!(rs["action"], "steer");
        assert_eq!(reg.mailbox_state(Some("w-steer"), 600)["total_steered"], 1);
        assert_eq!(reg.mailbox_state(Some("w-steer"), 600)["pending_count"], 0);
    }

    #[test]
    fn probe_and_spawn_and_wait_args_helpers() {
        assert_eq!(
            interpret_probe_output(r#"{"thread":{"status":"running"}}"#, &[], &[], &["thread.status".into()]),
            Some(true)
        );
        assert_eq!(
            interpret_probe_output(r#"{"thread":{"status":"idle"}}"#, &[], &[], &["thread.status".into()]),
            Some(false)
        );
        assert_eq!(
            parse_spawn_output(r#"log line\n{"threadId":"th-99"}"#),
            Some("th-99".to_string())
        );
        assert_eq!(
            apply_wait_args(
                &["/bin/t3".into(), "thread".into(), "send".into(), "t-1".into(), "-".into()],
                true,
                &["--wait".into()],
                Some(3),
                true
            ),
            vec!["/bin/t3", "thread", "send", "--wait", "t-1", "-"]
        );
    }
}
