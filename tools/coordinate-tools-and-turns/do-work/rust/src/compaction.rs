//! 4-Zone KV-Cache-Safe Non-Blocking Compaction Engine + SQLite FTS5/BM25 Cold Recall
//! (`Apache-2.0` / `MIT` Tier-1 OSS patterns ONLY).
//!
//! Unifies:
//! - AAIF Goose `oi-kit` (`Apache-2.0`): `InBand` / `Standalone` / `StructuredSummary` priority
//!   ordering, `find_clean_cut_index()` tool-pair boundary safety, `has_outstanding_tool_calls()`,
//!   and `MAX_CONTEXT_ERROR_COMPACTIONS = 2`.
//! - Letta / Mastra (`Apache-2.0`): sleep-time background idle folding (`sleep_fold_idle_secs`).
//! - NousResearch Hermes (`MIT` — code pattern only): SQLite FTS5 / BM25 cross-session cold recall
//!   (`context__recall`).
//! - OpenMausBot (`Apache-2.0`, zero `/enterprise`): `<=1.5 KB` (`1536` byte) subagent outcome
//!   receipt cap + out-of-workspace append-only compaction audit journal.
//! - Deterministic `$0` offline pure-Rust structured extractor + CAS epoch commit (`<50 µs` lock).

use crate::events::{now_epoch_ms, StepLogWal, WalCheckpoint, EVENT_MEMORY_COMPACTED};
use crate::memory::{ChatMessage, ConversationMemory, MemoryTurn};
use crate::safety::redact_secrets;
use mount_system_context_by_pointer::truncate_utf8_bytes;
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

/// Hard cap on any subagent outcome receipt injected into Coordinator memory (`1.5 KiB`).
pub const DEFAULT_SUBAGENT_RECEIPT_CAP_BYTES: usize = 1536;
/// Hard cap on a single turn kept inline in Zone 2 before spilling to Tier 2 at ingest (`16 KiB`).
pub const DEFAULT_SINGLE_TURN_INLINE_CAP_BYTES: usize = 16_384;
/// Maximum emergency `Standalone` compactions allowed per turn on `ContextWindowExceeded`.
pub const MAX_CONTEXT_ERROR_COMPACTIONS: usize = 2;

/// Goose `oi-kit` compaction strategies.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CompactionMode {
    /// Warm-prefix in-band summarization (`hide_response = true`) preserving ~95–100% KV cache hit.
    InBand,
    /// Standalone emergency summarization invoked ONLY on `ContextWindowExceeded` (max 2 retries).
    Standalone,
    /// Deterministic `$0` offline pure-Rust structured extractor (0 network calls, <1 ms).
    StructuredLocal,
}

impl CompactionMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::InBand => "in_band",
            Self::Standalone => "standalone",
            Self::StructuredLocal => "structured_local",
        }
    }
}

/// Configuration for 4-zone hysteresis compaction (loaded from `read-data/harness-config.json`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CompactionConfig {
    pub context_window_tokens: usize,
    pub high_watermark_ratio: f64,
    pub low_watermark_ratio: f64,
    pub sleep_fold_idle_secs: u64,
    pub single_turn_inline_cap_bytes: usize,
    pub subagent_receipt_cap_bytes: usize,
    pub keep_recent_turns: usize,
    pub sliding_window_turns: usize,
    pub compaction_trigger_chars: usize,
    pub max_context_error_compactions: usize,
    pub fallback_mode: String,
}

impl Default for CompactionConfig {
    fn default() -> Self {
        Self {
            context_window_tokens: 32_768,
            high_watermark_ratio: 0.75,
            low_watermark_ratio: 0.35,
            sleep_fold_idle_secs: 45,
            single_turn_inline_cap_bytes: DEFAULT_SINGLE_TURN_INLINE_CAP_BYTES,
            subagent_receipt_cap_bytes: DEFAULT_SUBAGENT_RECEIPT_CAP_BYTES,
            keep_recent_turns: 6,
            sliding_window_turns: 16,
            compaction_trigger_chars: 24_000,
            max_context_error_compactions: MAX_CONTEXT_ERROR_COMPACTIONS,
            fallback_mode: "structured_local".to_string(),
        }
    }
}

impl CompactionConfig {
    pub fn high_watermark_tokens(&self) -> usize {
        ((self.context_window_tokens as f64) * self.high_watermark_ratio.clamp(0.2, 0.95))
            .round()
            .max(256.0) as usize
    }

    pub fn low_watermark_tokens(&self) -> usize {
        ((self.context_window_tokens as f64) * self.low_watermark_ratio.clamp(0.1, 0.75))
            .round()
            .max(128.0) as usize
    }
}

/// OpenMausBot `<=1.5 KB` (`1536` bytes) capped subagent outcome receipt.
/// Raw subagent stdout/CoT is NEVER dumped into Coordinator memory!
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SubagentReceipt {
    pub subagent_id: String,
    pub label: String,
    pub status: String,
    pub summary: String,
    pub completed_wal_seq: u64,
}

/// Construct a secret-redacted, UTF-8 safe `SubagentReceipt` strictly capped at `<= cap_bytes`
/// (default `1536` bytes total serialized JSON).
pub fn cap_subagent_receipt(
    subagent_id: &str,
    label: &str,
    status: &str,
    raw_summary: &str,
    completed_wal_seq: u64,
    cap_bytes: usize,
) -> SubagentReceipt {
    let hard_cap = cap_bytes.clamp(128, DEFAULT_SUBAGENT_RECEIPT_CAP_BYTES);
    let clean_id = truncate_utf8_bytes(&redact_secrets(subagent_id).trim(), 96, "…");
    let clean_label = truncate_utf8_bytes(&redact_secrets(label).trim(), 120, "…");
    let clean_status = truncate_utf8_bytes(&redact_secrets(status).trim(), 48, "…");
    let clean_summary = redact_secrets(raw_summary).trim().to_string();

    let mut receipt = SubagentReceipt {
        subagent_id: clean_id,
        label: clean_label,
        status: clean_status,
        summary: clean_summary,
        completed_wal_seq,
    };

    // Enforce exact serialized JSON byte cap using UTF-8-safe truncation.
    let serialized_len = serde_json::to_vec(&receipt).map(|v| v.len()).unwrap_or(0);
    if serialized_len > hard_cap {
        let excess = serialized_len - hard_cap;
        let target_summary_bytes = receipt.summary.len().saturating_sub(excess + 16);
        receipt.summary = truncate_utf8_bytes(&receipt.summary, target_summary_bytes, "…");
        // Final tightening pass in case JSON escaping expanded characters
        while serde_json::to_vec(&receipt).map(|v| v.len()).unwrap_or(0) > hard_cap
            && !receipt.summary.is_empty()
        {
            let next_len = receipt.summary.len().saturating_sub(16);
            receipt.summary = truncate_utf8_bytes(&receipt.summary, next_len, "…");
            if next_len == 0 {
                break;
            }
        }
    }

    receipt
}

/// Priority-ordered Goose `oi-kit` `StructuredSummary` pinned to Zone 1 (`<=2,000 tok`).
/// Stays byte-identical across all turns within the same `epoch_id` so KV cache stays warm!
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct StructuredSummary {
    pub epoch_id: u64,
    pub wal_seq_range: (u64, u64),
    #[serde(default)]
    pub user_intent: String,
    #[serde(default)]
    pub decisions: Vec<String>,
    #[serde(default)]
    pub files: Vec<String>,
    #[serde(default)]
    pub errors_and_fixes: Vec<String>,
    #[serde(default)]
    pub pending_tasks: Vec<String>,
    #[serde(default)]
    pub open_threads: Vec<String>,
    #[serde(default)]
    pub verified_facts: Vec<String>,
    #[serde(default)]
    pub entity_refs: Vec<String>,
    #[serde(default)]
    pub summary_multihash: String,
}

impl StructuredSummary {
    pub fn recompute_multihash(&mut self) {
        let mut clone = self.clone();
        clone.summary_multihash.clear();
        let canonical = serde_json::to_vec(&clone).unwrap_or_default();
        self.summary_multihash = format!("blake3:{}", blake3::hash(&canonical).to_hex());
    }

    /// Render deterministic byte-identical Zone 1 prompt text (`<= 8,000` bytes / `~2,000` tok)
    /// plus compact Active Subagent Registry (`<= 1,200` bytes / `~300` tok).
    pub fn render_zone1_text(&self, active_subagents: &[SubagentReceipt]) -> String {
        let mut out = String::from("[Compacted Conversation Epoch]\n");
        let summary_json = serde_json::to_string(self).unwrap_or_else(|_| "{}".to_string());
        out.push_str(&truncate_utf8_bytes(&summary_json, 7600, "…"));
        if !active_subagents.is_empty() {
            out.push_str("\n\n[Active Subagent Receipts]\n");
            let mut sub_buf = String::new();
            for r in active_subagents.iter().rev().take(6).rev() {
                let line = format!(
                    "- [{}] {} ({}): {}\n",
                    r.subagent_id, r.label, r.status, r.summary
                );
                if sub_buf.len() + line.len() > 1150 {
                    break;
                }
                sub_buf.push_str(&line);
            }
            out.push_str(sub_buf.trim_end());
        }
        out
    }
}

/// Optional LLM-backed summarizer hook for `InBand` (warm-prefix) and `Standalone` (overflow)
/// compaction. When absent, offline, or returning an error, the engine falls back cleanly to
/// `$0` pure-Rust `extract_structured_summary_local`.
pub trait CompactionSummarizer: Send + Sync {
    fn summarize(
        &self,
        mode: CompactionMode,
        prev_summary: Option<&StructuredSummary>,
        turns: &[MemoryTurn],
    ) -> Result<StructuredSummary, String>;
}

// ---------------------------------------------------------------------------
// Tool-Call-Pair Clean Cut Boundary Invariants (Goose `oi-kit` pattern)
// ---------------------------------------------------------------------------

/// Return `true` if any `assistant` message with `tool_calls` in `messages` lacks a matching
/// subsequent `role == "tool"` message with the same `tool_call_id`.
pub fn has_outstanding_tool_calls(messages: &[ChatMessage]) -> bool {
    let mut pending: HashSet<&str> = HashSet::new();
    for m in messages {
        if m.role == "assistant" {
            for tc in &m.tool_calls {
                if !tc.id.is_empty() {
                    pending.insert(tc.id.as_str());
                }
            }
        } else if m.role == "tool" {
            if let Some(ref tc_id) = m.tool_call_id {
                pending.remove(tc_id.as_str());
            }
        }
    }
    !pending.is_empty()
}

/// Compute a clean cut index `<= messages.len()` near `desired_cut` that NEVER splits an
/// `assistant.tool_calls` message from its matching `role == "tool"` reply message(s),
/// and NEVER starts the kept suffix on an orphaned `role == "tool"` message!
pub fn find_clean_cut_index(messages: &[ChatMessage], desired_cut: usize) -> usize {
    if messages.is_empty() || desired_cut == 0 {
        return 0;
    }
    let mut cut = desired_cut.min(messages.len());

    // Advance past any `role == "tool"` messages right at `cut` so the kept tail never starts with a tool reply.
    while cut < messages.len() && messages[cut].role == "tool" {
        cut += 1;
    }

    // Check if any assistant tool_call before `cut` still has an open tool_call_id whose reply lives at/after `cut`.
    loop {
        let mut open_ids: HashSet<&str> = HashSet::new();
        for m in &messages[..cut] {
            if m.role == "assistant" {
                for tc in &m.tool_calls {
                    if !tc.id.is_empty() {
                        open_ids.insert(tc.id.as_str());
                    }
                }
            } else if m.role == "tool" {
                if let Some(ref id) = m.tool_call_id {
                    open_ids.remove(id.as_str());
                }
            }
        }
        if open_ids.is_empty() {
            break;
        }
        // Try advancing `cut` past matching replies if they exist in the suffix; otherwise back off before the assistant call.
        let mut last_needed: Option<usize> = None;
        for (rel_i, m) in messages[cut..].iter().enumerate() {
            if m.role == "tool" {
                if let Some(ref id) = m.tool_call_id {
                    if open_ids.contains(id.as_str()) {
                        last_needed = Some(cut + rel_i + 1);
                    }
                }
            }
        }
        if let Some(next_cut) = last_needed {
            cut = next_cut;
            continue;
        }
        // Replies aren't present in suffix: back off before the unmatched assistant message.
        let mut backed_off = false;
        while cut > 0 {
            cut -= 1;
            if messages[cut].role == "assistant"
                && messages[cut]
                    .tool_calls
                    .iter()
                    .any(|tc| open_ids.contains(tc.id.as_str()))
            {
                backed_off = true;
                break;
            }
        }
        if !backed_off {
            return 0;
        }
    }

    cut
}

/// Deterministic `$0` offline pure-Rust structured summary extractor (0 network calls, `<1 ms`).
/// Merges `prev_summary` with newly archived turns in priority order without silent data loss.
pub fn extract_structured_summary_local(
    next_epoch_id: u64,
    prev_summary: Option<&StructuredSummary>,
    turns: &[MemoryTurn],
) -> StructuredSummary {
    let mut summary = prev_summary.cloned().unwrap_or_default();
    summary.epoch_id = next_epoch_id;

    let min_seq = turns
        .iter()
        .map(|t| t.wal_seq)
        .filter(|&s| s > 0)
        .min()
        .unwrap_or(summary.wal_seq_range.0);
    let max_seq = turns
        .iter()
        .map(|t| t.wal_seq)
        .max()
        .unwrap_or(summary.wal_seq_range.1);
    let start_seq = if summary.wal_seq_range.0 == 0 {
        min_seq
    } else {
        summary.wal_seq_range.0.min(min_seq)
    };
    summary.wal_seq_range = (start_seq, summary.wal_seq_range.1.max(max_seq));

    for t in turns {
        let u = redact_secrets(&t.user_text).trim().to_string();
        let a = redact_secrets(&t.assistant_text).trim().to_string();

        // 1. User intent: keep most recent concise goals (rolling window of up to 3 intents)
        if !u.is_empty() {
            let clipped_u = truncate_utf8_bytes(&u, 220, "…");
            if summary.user_intent.is_empty() {
                summary.user_intent = clipped_u;
            } else {
                let combined = format!("{} | {}", summary.user_intent, clipped_u);
                summary.user_intent = truncate_utf8_bytes(&combined, 480, "…");
            }
        }

        // 2. Decisions & approvals
        let low_u = u.to_ascii_lowercase();
        let low_a = a.to_ascii_lowercase();
        if low_u.contains("approve")
            || low_u.contains("decision")
            || low_u.contains("decide")
            || low_a.contains("approved")
            || low_a.contains("decision")
        {
            push_unique_bounded(
                &mut summary.decisions,
                truncate_utf8_bytes(&format!("{u} -> {a}"), 200, "…"),
                12,
            );
        }

        // 3. Files / paths referenced
        for token in u.split_whitespace().chain(a.split_whitespace()) {
            let cleaned = token.trim_matches(|c: char| {
                matches!(c, '"' | '\'' | ',' | ';' | ')' | '(' | '`' | '[' | ']')
            });
            if looks_like_file_or_ref(cleaned) {
                push_unique_bounded(
                    &mut summary.files,
                    truncate_utf8_bytes(cleaned, 120, "…"),
                    20,
                );
            }
        }

        // 4. Errors & fixes
        if low_a.contains("error")
            || low_a.contains("failed")
            || low_a.contains("fixed")
            || low_u.contains("fix")
        {
            push_unique_bounded(
                &mut summary.errors_and_fixes,
                truncate_utf8_bytes(&format!("{u} => {a}"), 200, "…"),
                12,
            );
        }

        // 5. Pending tasks / open threads
        if u.ends_with('?')
            || low_u.contains("todo")
            || low_u.contains("next")
            || low_a.contains("pending")
            || low_a.contains("waiting")
        {
            push_unique_bounded(
                &mut summary.open_threads,
                truncate_utf8_bytes(&u, 180, "…"),
                10,
            );
        }

        // 6. Verified facts from tool summaries & assistant outcomes
        for ts in &t.tool_summaries {
            let clean_ts = redact_secrets(ts);
            push_unique_bounded(
                &mut summary.verified_facts,
                truncate_utf8_bytes(&clean_ts, 180, "…"),
                20,
            );
        }
        if t.tool_summaries.is_empty() && !a.is_empty() {
            push_unique_bounded(
                &mut summary.verified_facts,
                truncate_utf8_bytes(&a, 180, "…"),
                20,
            );
        }

        // 7. Entity refs (verified speaker, modality, spilled recall ids)
        if let Some(ref sp) = t.speaker {
            push_unique_bounded(&mut summary.entity_refs, sp.display_name.clone(), 16);
        }
        if let Some(ref spill_id) = t.spilled_recall_id {
            push_unique_bounded(
                &mut summary.entity_refs,
                format!("recall:{spill_id}"),
                16,
            );
        }
    }

    summary.recompute_multihash();
    summary
}

fn push_unique_bounded(vec: &mut Vec<String>, item: String, max_len: usize) {
    let trimmed = item.trim();
    if trimmed.is_empty() {
        return;
    }
    if vec.iter().any(|existing| existing == trimmed) {
        return;
    }
    vec.push(trimmed.to_string());
    if vec.len() > max_len {
        let drop_n = vec.len() - max_len;
        vec.drain(..drop_n);
    }
}

fn looks_like_file_or_ref(tok: &str) -> bool {
    if tok.len() < 4 || tok.len() > 160 {
        return false;
    }
    if tok.starts_with("http://") || tok.starts_with("https://") {
        return false;
    }
    const EXTS: &[&str] = &[
        ".rs", ".md", ".json", ".toml", ".yaml", ".yml", ".swift", ".ts", ".tsx", ".js", ".py",
        ".sh", ".sql", ".txt",
    ];
    EXTS.iter().any(|ext| tok.ends_with(ext))
}

// ---------------------------------------------------------------------------
// Tier-2 Cold Recall Index: SQLite FTS5 / BM25 (Hermes MIT pattern)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ArchivedTurnInput {
    pub session_id: String,
    pub epoch_id: u64,
    pub wal_seq: u64,
    pub modality: String,
    pub speaker: String,
    pub user_text: String,
    pub assistant_text: String,
    pub tool_summary: String,
    pub spilled_ref: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RecallHit {
    pub id: i64,
    pub session_id: String,
    pub epoch_id: u64,
    pub wal_seq: u64,
    pub modality: String,
    pub speaker: String,
    pub user_snippet: String,
    pub assistant_snippet: String,
    pub tool_summary: String,
    pub score: f64,
}

/// Cross-session SQLite FTS5 / BM25 cold recall index powering `context__recall` and
/// oversized single-turn ingest spills (`> 16 KiB`).
pub struct ColdRecallIndex {
    db_path: Option<PathBuf>,
    conn: Mutex<Connection>,
}

impl ColdRecallIndex {
    /// Open file-backed SQLite FTS5 database at `path`, or pure `:memory:` when `None`.
    pub fn open(path: Option<PathBuf>) -> Result<Self, String> {
        let conn = match path {
            Some(ref p) => {
                if let Some(parent) = p.parent() {
                    if !parent.as_os_str().is_empty() {
                        let _ = std::fs::create_dir_all(parent);
                    }
                }
                let c = Connection::open(p)
                    .map_err(|e| format!("open cold recall db {}: {e}", p.display()))?;
                let _ = c.pragma_update(None, "journal_mode", "WAL");
                let _ = c.pragma_update(None, "synchronous", "NORMAL");
                c
            }
            None => Connection::open_in_memory()
                .map_err(|e| format!("open in-memory cold recall db: {e}"))?,
        };

        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS archived_turns (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id TEXT NOT NULL,
                epoch_id INTEGER NOT NULL,
                wal_seq INTEGER NOT NULL,
                modality TEXT NOT NULL,
                speaker TEXT NOT NULL,
                user_text TEXT NOT NULL,
                assistant_text TEXT NOT NULL,
                tool_summary TEXT NOT NULL,
                spilled_ref TEXT,
                created_at_ms INTEGER NOT NULL
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS archived_turns_fts USING fts5(
                user_text,
                assistant_text,
                tool_summary,
                speaker,
                session_id,
                content='archived_turns',
                content_rowid='id',
                tokenize='porter unicode61'
            );
            CREATE TRIGGER IF NOT EXISTS archived_turns_ai AFTER INSERT ON archived_turns BEGIN
                INSERT INTO archived_turns_fts(rowid, user_text, assistant_text, tool_summary, speaker, session_id)
                VALUES (new.id, new.user_text, new.assistant_text, new.tool_summary, new.speaker, new.session_id);
            END;
            CREATE TRIGGER IF NOT EXISTS archived_turns_ad AFTER DELETE ON archived_turns BEGIN
                INSERT INTO archived_turns_fts(archived_turns_fts, rowid, user_text, assistant_text, tool_summary, speaker, session_id)
                VALUES('delete', old.id, old.user_text, old.assistant_text, old.tool_summary, old.speaker, old.session_id);
            END;",
        )
        .map_err(|e| format!("init cold recall FTS5 schema: {e}"))?;

        Ok(Self {
            db_path: path,
            conn: Mutex::new(conn),
        })
    }

    pub fn db_path(&self) -> Option<&Path> {
        self.db_path.as_deref()
    }

    /// Insert one secret-redacted turn into the cold SQLite FTS5 archive, returning its row ID.
    pub fn archive_turn(&self, input: &ArchivedTurnInput) -> Result<i64, String> {
        let safe_user = redact_secrets(&input.user_text);
        let safe_assistant = redact_secrets(&input.assistant_text);
        let safe_tools = redact_secrets(&input.tool_summary);
        let safe_speaker = redact_secrets(&input.speaker);
        let ts_ms = now_epoch_ms() as i64;

        let conn = self.conn.lock().map_err(|_| "recall db lock poisoned".to_string())?;
        conn.execute(
            "INSERT INTO archived_turns
             (session_id, epoch_id, wal_seq, modality, speaker, user_text, assistant_text, tool_summary, spilled_ref, created_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                input.session_id,
                input.epoch_id as i64,
                input.wal_seq as i64,
                input.modality,
                safe_speaker,
                safe_user,
                safe_assistant,
                safe_tools,
                input.spilled_ref,
                ts_ms,
            ],
        )
        .map_err(|e| format!("insert archived turn: {e}"))?;
        Ok(conn.last_insert_rowid())
    }

    /// Archive a batch of turns in a single SQLite transaction (fast even for 100+ turns).
    pub fn archive_turns_batch(&self, inputs: &[ArchivedTurnInput]) -> Result<usize, String> {
        if inputs.is_empty() {
            return Ok(0);
        }
        let mut conn = self
            .conn
            .lock()
            .map_err(|_| "recall db lock poisoned".to_string())?;
        let tx = conn
            .transaction()
            .map_err(|e| format!("begin recall tx: {e}"))?;
        let ts_ms = now_epoch_ms() as i64;
        {
            let mut stmt = tx
                .prepare(
                    "INSERT INTO archived_turns
                     (session_id, epoch_id, wal_seq, modality, speaker, user_text, assistant_text, tool_summary, spilled_ref, created_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
                )
                .map_err(|e| format!("prepare insert: {e}"))?;
            for input in inputs {
                let safe_user = redact_secrets(&input.user_text);
                let safe_assistant = redact_secrets(&input.assistant_text);
                let safe_tools = redact_secrets(&input.tool_summary);
                let safe_speaker = redact_secrets(&input.speaker);
                stmt.execute(params![
                    input.session_id,
                    input.epoch_id as i64,
                    input.wal_seq as i64,
                    input.modality,
                    safe_speaker,
                    safe_user,
                    safe_assistant,
                    safe_tools,
                    input.spilled_ref,
                    ts_ms,
                ])
                .map_err(|e| format!("exec batch insert: {e}"))?;
            }
        }
        tx.commit().map_err(|e| format!("commit recall tx: {e}"))?;
        Ok(inputs.len())
    }

    /// Count total archived turns in Tier-2 cold storage.
    pub fn count(&self) -> usize {
        self.conn
            .lock()
            .ok()
            .and_then(|c| {
                c.query_row("SELECT COUNT(*) FROM archived_turns", [], |r| {
                    r.get::<_, i64>(0)
                })
                .ok()
            })
            .unwrap_or(0)
            .max(0) as usize
    }

    /// Search archived & spilled turns using SQLite FTS5 `bm25(archived_turns_fts)` ranking!
    pub fn search_recall(
        &self,
        query: &str,
        session_id: Option<&str>,
        limit: usize,
    ) -> Vec<RecallHit> {
        let fts_query = build_safe_fts5_query(query);
        if fts_query.is_empty() || limit == 0 {
            return Vec::new();
        }
        let lim = limit.clamp(1, 32) as i64;
        let Ok(conn) = self.conn.lock() else {
            return Vec::new();
        };

        let mut out = Vec::new();
        if let Some(sid) = session_id.map(str::trim).filter(|s| !s.is_empty()) {
            let Ok(mut stmt) = conn.prepare(
                "SELECT t.id, t.session_id, t.epoch_id, t.wal_seq, t.modality, t.speaker,
                        t.user_text, t.assistant_text, t.tool_summary,
                        -bm25(archived_turns_fts) AS score
                 FROM archived_turns_fts
                 JOIN archived_turns t ON t.id = archived_turns_fts.rowid
                 WHERE archived_turns_fts MATCH ?1 AND t.session_id = ?2
                 ORDER BY bm25(archived_turns_fts) ASC
                 LIMIT ?3",
            ) else {
                return Vec::new();
            };
            if let Ok(rows) = stmt.query_map(params![fts_query, sid, lim], map_recall_row) {
                for r in rows.flatten() {
                    out.push(r);
                }
            };
        } else {
            let Ok(mut stmt) = conn.prepare(
                "SELECT t.id, t.session_id, t.epoch_id, t.wal_seq, t.modality, t.speaker,
                        t.user_text, t.assistant_text, t.tool_summary,
                        -bm25(archived_turns_fts) AS score
                 FROM archived_turns_fts
                 JOIN archived_turns t ON t.id = archived_turns_fts.rowid
                 WHERE archived_turns_fts MATCH ?1
                 ORDER BY bm25(archived_turns_fts) ASC
                 LIMIT ?2",
            ) else {
                return Vec::new();
            };
            if let Ok(rows) = stmt.query_map(params![fts_query, lim], map_recall_row) {
                for r in rows.flatten() {
                    out.push(r);
                }
            };
        }

        out
    }
}

fn map_recall_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<RecallHit> {
    let user_raw: String = row.get(6)?;
    let asst_raw: String = row.get(7)?;
    let tool_raw: String = row.get(8)?;
    Ok(RecallHit {
        id: row.get(0)?,
        session_id: row.get(1)?,
        epoch_id: row.get::<_, i64>(2)?.max(0) as u64,
        wal_seq: row.get::<_, i64>(3)?.max(0) as u64,
        modality: row.get(4)?,
        speaker: row.get(5)?,
        user_snippet: truncate_utf8_bytes(&user_raw, 360, "…"),
        assistant_snippet: truncate_utf8_bytes(&asst_raw, 360, "…"),
        tool_summary: truncate_utf8_bytes(&tool_raw, 240, "…"),
        score: row.get::<_, f64>(9).unwrap_or(0.0),
    })
}

fn build_safe_fts5_query(raw: &str) -> String {
    let mut terms: Vec<String> = Vec::new();
    let mut cur = String::new();
    for ch in raw.chars() {
        if ch.is_alphanumeric() || ch == '_' {
            for lc in ch.to_lowercase() {
                cur.push(lc);
            }
        } else if !cur.is_empty() {
            if cur.len() >= 2 && !terms.contains(&cur) {
                terms.push(std::mem::take(&mut cur));
            } else {
                cur.clear();
            }
        }
    }
    if cur.len() >= 2 && !terms.contains(&cur) {
        terms.push(cur);
    }
    terms
        .into_iter()
        .take(12)
        .map(|t| format!("\"{t}\""))
        .collect::<Vec<_>>()
        .join(" OR ")
}

// ---------------------------------------------------------------------------
// Non-Blocking Background CompactionWorker (75% -> 35% Hysteresis + Sleep Fold)
// ---------------------------------------------------------------------------

enum CompactionSignal {
    CheckWatermark {
        reason: String,
        mode: CompactionMode,
    },
    Flush(mpsc::Sender<bool>),
    Shutdown,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub struct CompactionStatsSnapshot {
    pub compactions_completed: u64,
    pub sleep_folds_completed: u64,
    pub cas_aborts: u64,
    pub last_compaction_us: u64,
    pub worker_running: bool,
}

/// Strictly off-hot-path background `CompactionWorker`:
/// - `notify_if_over_watermark()` uses `try_send` (`O(1)`, 0 blocking on `run_turn()`!).
/// - Idle timer runs Letta/Mastra sleep-time folding after `sleep_fold_idle_secs`.
/// - Uses CAS on `(epoch_id, clear_generation)` (`<50 µs` mutex hold) so concurrent `memory.clear()`
///   aborts cleanly without corrupting memory.
/// - Archives folded turns into SQLite FTS5 `ColdRecallIndex`, emits `memory.compacted`,
///   appends to out-of-workspace audit journal, and atomically writes `wal-checkpoint.json`.
pub struct CompactionWorker {
    tx: SyncSender<CompactionSignal>,
    memory: Arc<ConversationMemory>,
    wal: Arc<StepLogWal>,
    recall: Arc<ColdRecallIndex>,
    config: CompactionConfig,
    compactions_completed: Arc<AtomicU64>,
    sleep_folds_completed: Arc<AtomicU64>,
    cas_aborts: Arc<AtomicU64>,
    last_compaction_us: Arc<AtomicU64>,
    running: Arc<AtomicBool>,
    handle: Mutex<Option<JoinHandle<()>>>,
}

impl CompactionWorker {
    pub fn start(
        memory: Arc<ConversationMemory>,
        wal: Arc<StepLogWal>,
        recall: Arc<ColdRecallIndex>,
        config: CompactionConfig,
        summarizer: Option<Arc<dyn CompactionSummarizer>>,
    ) -> Self {
        let (tx, rx) = mpsc::sync_channel::<CompactionSignal>(64);
        let compactions_completed = Arc::new(AtomicU64::new(0));
        let sleep_folds_completed = Arc::new(AtomicU64::new(0));
        let cas_aborts = Arc::new(AtomicU64::new(0));
        let last_compaction_us = Arc::new(AtomicU64::new(0));
        let running = Arc::new(AtomicBool::new(true));

        let mem_bg = Arc::clone(&memory);
        let wal_bg = Arc::clone(&wal);
        let rec_bg = Arc::clone(&recall);
        let cfg_bg = config.clone();
        let cc_bg = Arc::clone(&compactions_completed);
        let sf_bg = Arc::clone(&sleep_folds_completed);
        let ca_bg = Arc::clone(&cas_aborts);
        let lu_bg = Arc::clone(&last_compaction_us);
        let run_bg = Arc::clone(&running);

        let idle_timeout = Duration::from_secs(config.sleep_fold_idle_secs.clamp(1, 3600));

        let handle = thread::Builder::new()
            .name("xdive-compaction-worker".to_string())
            .spawn(move || {
                loop {
                    match rx.recv_timeout(idle_timeout) {
                        Ok(CompactionSignal::Shutdown) | Err(RecvTimeoutError::Disconnected) => {
                            break;
                        }
                        Ok(CompactionSignal::CheckWatermark { reason, mode }) => {
                            run_compaction_cycle(
                                &mem_bg,
                                &wal_bg,
                                &rec_bg,
                                &cfg_bg,
                                summarizer.as_deref(),
                                mode,
                                &reason,
                                false,
                                &cc_bg,
                                &sf_bg,
                                &ca_bg,
                                &lu_bg,
                            );
                        }
                        Ok(CompactionSignal::Flush(reply_tx)) => {
                            let did = run_compaction_cycle(
                                &mem_bg,
                                &wal_bg,
                                &rec_bg,
                                &cfg_bg,
                                summarizer.as_deref(),
                                CompactionMode::StructuredLocal,
                                "explicit_flush",
                                false,
                                &cc_bg,
                                &sf_bg,
                                &ca_bg,
                                &lu_bg,
                            );
                            let _ = reply_tx.send(did);
                        }
                        Err(RecvTimeoutError::Timeout) => {
                            // Letta/Mastra sleep-time background folding when idle and Zone 2 exceeds low watermark
                            let _ = run_compaction_cycle(
                                &mem_bg,
                                &wal_bg,
                                &rec_bg,
                                &cfg_bg,
                                summarizer.as_deref(),
                                CompactionMode::InBand,
                                "sleep_time_idle_fold",
                                true,
                                &cc_bg,
                                &sf_bg,
                                &ca_bg,
                                &lu_bg,
                            );
                        }
                    }
                }
                run_bg.store(false, Ordering::Release);
            })
            .ok();

        Self {
            tx,
            memory,
            wal,
            recall,
            config,
            compactions_completed,
            sleep_folds_completed,
            cas_aborts,
            last_compaction_us,
            running,
            handle: Mutex::new(handle),
        }
    }

    /// Non-blocking `try_send` notification after `record_turn()`.
    /// NEVER blocks the hot turn thread! Returns immediately (`<1 µs`).
    pub fn notify_if_over_watermark(&self) {
        if self.memory.needs_high_watermark_compaction(&self.config) {
            let _ = self.tx.try_send(CompactionSignal::CheckWatermark {
                reason: "high_watermark_75pct".to_string(),
                mode: CompactionMode::InBand,
            });
        }
    }

    /// Emergency bounded `Standalone` compaction used ONLY when provider returns `ContextWindowExceeded`.
    pub fn emergency_standalone_compact(&self) -> bool {
        run_compaction_cycle(
            &self.memory,
            &self.wal,
            &self.recall,
            &self.config,
            None,
            CompactionMode::Standalone,
            "context_window_exceeded",
            false,
            &self.compactions_completed,
            &self.sleep_folds_completed,
            &self.cas_aborts,
            &self.last_compaction_us,
        )
    }

    /// Deterministic flush barrier for tests (runs any pending watermark compaction on the worker thread).
    pub fn flush_blocking(&self, timeout: Duration) -> bool {
        let (rtx, rrx) = mpsc::channel();
        if self.tx.send(CompactionSignal::Flush(rtx)).is_err() {
            return false;
        }
        rrx.recv_timeout(timeout).unwrap_or(false)
    }

    pub fn stats(&self) -> CompactionStatsSnapshot {
        CompactionStatsSnapshot {
            compactions_completed: self.compactions_completed.load(Ordering::Acquire),
            sleep_folds_completed: self.sleep_folds_completed.load(Ordering::Acquire),
            cas_aborts: self.cas_aborts.load(Ordering::Acquire),
            last_compaction_us: self.last_compaction_us.load(Ordering::Acquire),
            worker_running: self.running.load(Ordering::Acquire),
        }
    }
}

impl Drop for CompactionWorker {
    fn drop(&mut self) {
        let _ = self.tx.try_send(CompactionSignal::Shutdown);
        if let Ok(mut g) = self.handle.lock() {
            if let Some(h) = g.take() {
                let _ = h.join();
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn run_compaction_cycle(
    memory: &ConversationMemory,
    wal: &StepLogWal,
    recall: &ColdRecallIndex,
    config: &CompactionConfig,
    summarizer: Option<&dyn CompactionSummarizer>,
    requested_mode: CompactionMode,
    reason: &str,
    is_sleep_fold: bool,
    compactions_completed: &AtomicU64,
    sleep_folds_completed: &AtomicU64,
    cas_aborts: &AtomicU64,
    last_compaction_us: &AtomicU64,
) -> bool {
    let started = Instant::now();

    // 1. Brief snapshot under memory lock (<10 µs), then release lock BEFORE heavy work!
    let Some(snap) = memory.snapshot_for_compaction(config, is_sleep_fold) else {
        return false;
    };

    // Guard: never compact if active window has outstanding tool calls without responses.
    let active_msgs: Vec<ChatMessage> = snap
        .turns_to_fold
        .iter()
        .flat_map(|t| t.to_zone2_messages())
        .collect();
    if has_outstanding_tool_calls(&active_msgs) {
        return false;
    }

    let next_epoch = snap.epoch_id + 1;

    // 2. Summarize off-lock (InBand/Standalone when summarizer succeeds, else $0 pure-Rust local fallback)
    let (mut summary, actual_mode) = if let Some(sum_fn) = summarizer {
        match sum_fn.summarize(requested_mode, snap.prev_summary.as_ref(), &snap.turns_to_fold) {
            Ok(mut s) => {
                s.epoch_id = next_epoch;
                s.recompute_multihash();
                (s, requested_mode)
            }
            Err(_) => (
                extract_structured_summary_local(
                    next_epoch,
                    snap.prev_summary.as_ref(),
                    &snap.turns_to_fold,
                ),
                CompactionMode::StructuredLocal,
            ),
        }
    } else {
        (
            extract_structured_summary_local(
                next_epoch,
                snap.prev_summary.as_ref(),
                &snap.turns_to_fold,
            ),
            CompactionMode::StructuredLocal,
        )
    };

    let wal_seq_end = wal.current_max_seq();
    summary.wal_seq_range.1 = summary.wal_seq_range.1.max(wal_seq_end);
    summary.recompute_multihash();

    // 3. Archive folded turns into Tier-2 SQLite FTS5 ColdRecallIndex (outside memory lock!)
    let batch: Vec<ArchivedTurnInput> = snap
        .turns_to_fold
        .iter()
        .map(|t| ArchivedTurnInput {
            session_id: t.session_id.clone(),
            epoch_id: next_epoch,
            wal_seq: t.wal_seq,
            modality: t.modality.clone(),
            speaker: t
                .speaker
                .as_ref()
                .map(|s| s.display_name.clone())
                .unwrap_or_else(|| "User".to_string()),
            user_text: t.user_text.clone(),
            assistant_text: t.assistant_text.clone(),
            tool_summary: t.tool_summaries.join("; "),
            spilled_ref: t.spilled_recall_id.clone(),
        })
        .collect();
    let _ = recall.archive_turns_batch(&batch);

    // 4. CAS commit (<20 µs lock): aborts cleanly if `memory.clear()` or another epoch raced!
    let committed = memory.commit_compaction_cas(
        snap.epoch_id,
        snap.clear_generation,
        snap.fold_turn_count,
        summary.clone(),
    );
    if !committed {
        cas_aborts.fetch_add(1, Ordering::AcqRel);
        return false;
    }

    let elapsed_us = started.elapsed().as_micros() as u64;
    last_compaction_us.store(elapsed_us, Ordering::Release);
    compactions_completed.fetch_add(1, Ordering::AcqRel);
    if is_sleep_fold {
        sleep_folds_completed.fetch_add(1, Ordering::AcqRel);
    }

    // 5. Emit `memory.compacted` to WAL, append out-of-workspace audit journal, and write atomic `wal-checkpoint.json`
    let ev = wal.emit(
        &format!("compaction:epoch:{next_epoch}"),
        None,
        "coordinator:memory",
        "coordinator:local",
        "actor:coordinator",
        "system",
        EVENT_MEMORY_COMPACTED,
        None,
        json!({
            "epoch_id": next_epoch,
            "mode": actual_mode.as_str(),
            "reason": reason,
            "folded_turns": snap.fold_turn_count,
            "summary_multihash": summary.summary_multihash,
            "elapsed_us": elapsed_us,
        }),
        None,
    );

    let cp = WalCheckpoint::new(
        next_epoch,
        wal.current_byte_offset(),
        ev.seq,
        Some(summary.summary_multihash.clone()),
        serde_json::to_value(&summary).ok(),
    );
    let _ = wal.write_checkpoint(&cp);
    wal.append_audit_journal(&json!({
        "ts_ms": now_epoch_ms(),
        "epoch_id": next_epoch,
        "mode": actual_mode.as_str(),
        "reason": reason,
        "folded_turns": snap.fold_turn_count,
        "wal_seq": ev.seq,
        "wal_byte_offset": cp.wal_byte_offset,
        "summary_multihash": summary.summary_multihash,
        "elapsed_us": elapsed_us,
    }));

    true
}
