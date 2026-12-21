//! 4-Zone KV-Cache-Safe Multi-Turn Conversation Memory shared across BOTH voice AND typed turns.
//!
//! Architecture:
//! - **Zone 0 (`messages[0]`)**: Frozen `Arc<CompiledPrefix>` (`static_system_prompt` + Tier-0
//!   tool schemas + pointer-mounted progressive-disclosure manifest). Byte-identical across turns
//!   until BLAKE3 Multihash Δ — 0 hot-path disk reads, 100% Splash `:8181` KV prefix hit.
//! - **Zone 1 (`messages[1..=2]`)**: Hysteresis epoch-pinned `StructuredSummary` + Active Subagent
//!   Registry (`<=1.5 KB` receipts). Updated ONLY when background `CompactionWorker` commits
//!   (`75% -> 35%` hysteresis) via CAS on `(epoch_id, clear_generation)`.
//! - **Zone 2 (`messages[3..M-1]`)**: Append-only verbatim active window preserving REAL OpenAI
//!   `assistant.tool_calls` + `role: "tool"` (`tool_call_id`) pairs verbatim (never flattened!).
//!   Oversized single turns (`>16 KiB`) spill to Tier-2 SQLite FTS5 at ingest with pointer receipt.
//! - **Zone 3 (`messages[M]`)**: Ephemeral trailing turn (`[Speaker]`, `[Workspace]`, `[User]`)
//!   always last — NEVER mutates Zone 0, Zone 1, or Zone 2!
//!
//! NOTE: Synchronous hot-path `compact_if_needed()` is structurally DELETED (`F4`). Compaction
//! runs strictly off the hot turn thread via `CompactionWorker`.

use crate::compaction::{
    cap_subagent_receipt, find_clean_cut_index, ArchivedTurnInput, ColdRecallIndex,
    CompactionConfig, StructuredSummary, SubagentReceipt, DEFAULT_SINGLE_TURN_INLINE_CAP_BYTES,
    DEFAULT_SUBAGENT_RECEIPT_CAP_BYTES,
};
use crate::events::{CoordinatorEvent, WalCheckpoint, EVENT_TURN_COMPLETED};
use crate::safety::redact_secrets;
use mount_system_context_by_pointer::truncate_utf8_bytes;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct VerifiedSpeaker {
    pub display_name: String,
    #[serde(default)]
    pub actor_id: Option<String>,
    #[serde(default)]
    pub verified_voice_signature: bool,
    #[serde(default)]
    pub similarity: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ChatToolCall {
    pub id: String,
    pub name: String,
    /// Raw JSON string arguments (OpenAI `function.arguments` format).
    pub arguments: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ChatMessage {
    pub role: String, // "system" | "user" | "assistant" | "tool"
    #[serde(default)]
    pub content: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tool_calls: Vec<ChatToolCall>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub modality: Option<String>,
}

impl ChatMessage {
    pub fn system(content: impl Into<String>) -> Self {
        Self {
            role: "system".to_string(),
            content: content.into(),
            images: Vec::new(),
            tool_calls: Vec::new(),
            tool_call_id: None,
            name: None,
            modality: None,
        }
    }

    pub fn user(content: impl Into<String>, modality: Option<String>) -> Self {
        Self {
            role: "user".to_string(),
            content: content.into(),
            images: Vec::new(),
            tool_calls: Vec::new(),
            tool_call_id: None,
            name: None,
            modality,
        }
    }

    pub fn user_with_images(
        content: impl Into<String>,
        images: Vec<String>,
        modality: Option<String>,
    ) -> Self {
        Self {
            role: "user".to_string(),
            content: content.into(),
            images,
            tool_calls: Vec::new(),
            tool_call_id: None,
            name: None,
            modality,
        }
    }

    pub fn assistant(content: impl Into<String>, tool_calls: Vec<ChatToolCall>) -> Self {
        Self {
            role: "assistant".to_string(),
            content: content.into(),
            images: Vec::new(),
            tool_calls,
            tool_call_id: None,
            name: None,
            modality: None,
        }
    }

    pub fn tool_result(
        tool_call_id: impl Into<String>,
        tool_name: impl Into<String>,
        content: impl Into<String>,
    ) -> Self {
        Self {
            role: "tool".to_string(),
            content: content.into(),
            images: Vec::new(),
            tool_calls: Vec::new(),
            tool_call_id: Some(tool_call_id.into()),
            name: Some(tool_name.into()),
            modality: None,
        }
    }

    pub fn to_openai_value(&self) -> Value {
        let mut obj = serde_json::Map::new();
        obj.insert("role".to_string(), Value::String(self.role.clone()));
        if !self.tool_calls.is_empty() {
            if self.content.is_empty() {
                obj.insert("content".to_string(), Value::Null);
            } else {
                obj.insert("content".to_string(), Value::String(self.content.clone()));
            }
            let calls: Vec<Value> = self
                .tool_calls
                .iter()
                .map(|tc| {
                    json!({
                        "id": tc.id,
                        "type": "function",
                        "function": {
                            "name": tc.name,
                            "arguments": tc.arguments,
                        }
                    })
                })
                .collect();
            obj.insert("tool_calls".to_string(), Value::Array(calls));
        } else if !self.images.is_empty() {
            let mut parts: Vec<Value> = Vec::with_capacity(self.images.len() + 1);
            parts.push(json!({
                "type": "text",
                "text": self.content,
            }));
            for img in &self.images {
                parts.push(json!({
                    "type": "image_url",
                    "image_url": { "url": img },
                }));
            }
            obj.insert("content".to_string(), Value::Array(parts));
        } else {
            obj.insert("content".to_string(), Value::String(self.content.clone()));
        }
        if let Some(ref tc_id) = self.tool_call_id {
            obj.insert("tool_call_id".to_string(), Value::String(tc_id.clone()));
        }
        if let Some(ref name) = self.name {
            obj.insert("name".to_string(), Value::String(name.clone()));
        }
        Value::Object(obj)
    }

    pub fn approx_chars(&self) -> usize {
        self.content.len()
            + self
                .tool_calls
                .iter()
                .map(|tc| tc.name.len() + tc.arguments.len() + tc.id.len())
                .sum::<usize>()
    }

    pub fn approx_tokens(&self) -> usize {
        (self.approx_chars() / 4).max(1)
    }
}

/// One completed turn stored in Zone 2 (and preserved non-destructively when folded to Tier 2).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryTurn {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub wal_seq: u64,
    pub modality: String,
    pub speaker: Option<VerifiedSpeaker>,
    pub user_text: String,
    pub assistant_text: String,
    pub tool_summaries: Vec<String>,
    /// Verbatim intermediate `assistant(tool_calls)` + `role:"tool"(tool_call_id)` pairs so
    /// multi-turn tool continuity is NEVER flattened into `[Executed: ...]`.
    #[serde(default)]
    pub tool_exchange: Vec<ChatMessage>,
    /// Non-destructive visibility flag: `false` once folded into Zone 1 (UI scrollback intact!).
    #[serde(default = "default_true")]
    pub agent_visible: bool,
    /// Set when an oversized single turn (`>16 KiB`) was spilled to Tier-2 `ColdRecallIndex` at ingest.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spilled_recall_id: Option<String>,
}

fn default_true() -> bool {
    true
}

impl MemoryTurn {
    pub fn approx_chars(&self) -> usize {
        self.user_text.len()
            + self.assistant_text.len()
            + self
                .tool_exchange
                .iter()
                .map(ChatMessage::approx_chars)
                .sum::<usize>()
    }

    pub fn approx_tokens(&self) -> usize {
        (self.approx_chars() / 4).max(1)
    }

    /// Render this turn as verbatim OpenAI-compatible Zone-2 messages preserving real
    /// `assistant.tool_calls` + `role: "tool"` (`tool_call_id`) continuity!
    pub fn to_zone2_messages(&self) -> Vec<ChatMessage> {
        let mut out = Vec::new();
        if !self.user_text.is_empty() {
            let prefix = self
                .speaker
                .as_ref()
                .map(|s| format!("[{}] ", s.display_name))
                .unwrap_or_default();
            out.push(ChatMessage::user(
                format!("{prefix}{}", self.user_text),
                Some(self.modality.clone()),
            ));
        }
        if !self.tool_exchange.is_empty() {
            out.extend(self.tool_exchange.iter().cloned());
        }
        if !self.assistant_text.is_empty() {
            out.push(ChatMessage::assistant(self.assistant_text.clone(), Vec::new()));
        } else if self.tool_exchange.is_empty() && !self.tool_summaries.is_empty() {
            out.push(ChatMessage::assistant(
                format!("Completed: {}", self.tool_summaries.join("; ")),
                Vec::new(),
            ));
        }
        out
    }
}

/// Snapshot passed to background `CompactionWorker` outside the memory lock.
pub(crate) struct CompactionSnapshot {
    pub epoch_id: u64,
    pub clear_generation: u64,
    pub fold_turn_count: usize,
    pub prev_summary: Option<StructuredSummary>,
    pub turns_to_fold: Vec<MemoryTurn>,
}

/// Shared 4-zone conversation store used identically by BOTH voice AND typed turns.
pub struct ConversationMemory {
    sliding_window_turns: usize,
    compaction_trigger_chars: usize,
    compaction_keep_recent_turns: usize,
    single_turn_inline_cap_bytes: usize,
    subagent_receipt_cap_bytes: usize,
    recall: Option<Arc<ColdRecallIndex>>,
    reported_context_tokens: AtomicU64,
    unreported_tool_tokens: AtomicU64,
    inner: Mutex<MemoryState>,
}

#[derive(Default)]
struct MemoryState {
    epoch_id: u64,
    clear_generation: u64,
    structured_summary: Option<StructuredSummary>,
    /// Cached byte-identical Zone 1 rendered text for the current `epoch_id` (KV-cache warm!).
    pinned_zone1_text: Option<String>,
    subagent_receipts: Vec<SubagentReceipt>,
    /// Non-destructive turn buffer: folded turns stay with `agent_visible = false` up to UI cap.
    turns: Vec<MemoryTurn>,
}

impl ConversationMemory {
    pub fn new(
        sliding_window_turns: usize,
        compaction_trigger_chars: usize,
        compaction_keep_recent_turns: usize,
    ) -> Self {
        Self::with_options(
            sliding_window_turns,
            compaction_trigger_chars,
            compaction_keep_recent_turns,
            DEFAULT_SINGLE_TURN_INLINE_CAP_BYTES,
            DEFAULT_SUBAGENT_RECEIPT_CAP_BYTES,
            None,
        )
    }

    pub fn with_options(
        sliding_window_turns: usize,
        compaction_trigger_chars: usize,
        compaction_keep_recent_turns: usize,
        single_turn_inline_cap_bytes: usize,
        subagent_receipt_cap_bytes: usize,
        recall: Option<Arc<ColdRecallIndex>>,
    ) -> Self {
        Self {
            sliding_window_turns: sliding_window_turns.max(2),
            compaction_trigger_chars: compaction_trigger_chars.max(1024),
            compaction_keep_recent_turns: compaction_keep_recent_turns.max(2),
            single_turn_inline_cap_bytes: single_turn_inline_cap_bytes.max(1024),
            subagent_receipt_cap_bytes: subagent_receipt_cap_bytes
                .clamp(128, DEFAULT_SUBAGENT_RECEIPT_CAP_BYTES),
            recall,
            reported_context_tokens: AtomicU64::new(0),
            unreported_tool_tokens: AtomicU64::new(0),
            inner: Mutex::new(MemoryState::default()),
        }
    }

    /// Record a completed user -> assistant turn (strictly `O(1)` non-blocking on hot path!).
    /// Oversized single turns (`> single_turn_inline_cap_bytes`, default 16 KiB) spill to
    /// Tier-2 `ColdRecallIndex` at ingest with a compact pointer receipt.
    pub fn record_turn(
        &self,
        modality: &str,
        speaker: Option<VerifiedSpeaker>,
        user_text: &str,
        assistant_text: &str,
        tool_summaries: Vec<String>,
    ) {
        self.record_turn_detailed(
            "sess:default",
            0,
            modality,
            speaker,
            user_text,
            assistant_text,
            tool_summaries,
            Vec::new(),
        );
    }

    /// Detailed turn recording preserving verbatim `assistant.tool_calls` + `role: "tool"`
    /// exchanges in Zone 2 and spilling oversized single turns (`>16 KiB`) to Tier 2 at ingest.
    #[allow(clippy::too_many_arguments)]
    pub fn record_turn_detailed(
        &self,
        session_id: &str,
        wal_seq: u64,
        modality: &str,
        speaker: Option<VerifiedSpeaker>,
        user_text: &str,
        assistant_text: &str,
        tool_summaries: Vec<String>,
        tool_exchange: Vec<ChatMessage>,
    ) {
        let mut u = redact_secrets(user_text).trim().to_string();
        let mut a = redact_secrets(assistant_text).trim().to_string();
        if u.is_empty() && a.is_empty() && tool_exchange.is_empty() {
            return;
        }

        // Spill oversized single turn (`>16 KiB`) to Tier-2 cold archive AT INGEST!
        let mut spilled_recall_id: Option<String> = None;
        let raw_bytes = u.len() + a.len();
        if raw_bytes > self.single_turn_inline_cap_bytes {
            let speaker_label = speaker
                .as_ref()
                .map(|s| s.display_name.clone())
                .unwrap_or_else(|| "User".to_string());
            if let Some(ref recall) = self.recall {
                if let Ok(row_id) = recall.archive_turn(&ArchivedTurnInput {
                    session_id: session_id.to_string(),
                    epoch_id: self.epoch_id(),
                    wal_seq,
                    modality: modality.to_string(),
                    speaker: speaker_label,
                    user_text: u.clone(),
                    assistant_text: a.clone(),
                    tool_summary: tool_summaries.join("; "),
                    spilled_ref: Some(format!("oversized_turn:{raw_bytes}B")),
                }) {
                    spilled_recall_id = Some(row_id.to_string());
                }
            }
            let ptr = spilled_recall_id
                .as_deref()
                .map(|id| format!("cold recall id={id}; call context__recall to retrieve"))
                .unwrap_or_else(|| "cold archive".to_string());
            if u.len() > 2048 {
                let preview = truncate_utf8_bytes(&u, 1024, "…");
                u = format!(
                    "{preview}\n[Spilled oversized user turn ({} bytes) to {ptr}]",
                    user_text.len()
                );
            }
            if a.len() > 2048 {
                let preview = truncate_utf8_bytes(&a, 1024, "…");
                a = format!(
                    "{preview}\n[Spilled oversized assistant reply ({} bytes) to {ptr}]",
                    assistant_text.len()
                );
            }
        }

        let tool_tokens: u64 = tool_exchange
            .iter()
            .map(|m| m.approx_tokens() as u64)
            .sum();
        if tool_tokens > 0 {
            self.unreported_tool_tokens
                .fetch_add(tool_tokens, Ordering::AcqRel);
        }

        // Sanitize tool_exchange so there are never orphaned tool_calls or raw base64 images left in Zone 2.
        let mut clean_exchange = if !tool_exchange.is_empty() {
            let cut = find_clean_cut_index(&tool_exchange, tool_exchange.len());
            tool_exchange[..cut].to_vec()
        } else {
            Vec::new()
        };
        for msg in &mut clean_exchange {
            msg.images.clear();
        }

        if let Ok(mut g) = self.inner.lock() {
            g.turns.push(MemoryTurn {
                session_id: session_id.to_string(),
                wal_seq,
                modality: modality.to_string(),
                speaker,
                user_text: u,
                assistant_text: a,
                tool_summaries,
                tool_exchange: clean_exchange,
                agent_visible: true,
                spilled_recall_id,
            });
        }
    }

    /// Record a subagent completion receipt strictly capped at `<= 1.5 KB` (`1536` bytes).
    /// NEVER dumps raw subagent stdout/CoT into Coordinator memory!
    pub fn record_subagent_receipt(
        &self,
        subagent_id: &str,
        label: &str,
        status: &str,
        raw_summary: &str,
        completed_wal_seq: u64,
    ) -> SubagentReceipt {
        let receipt = cap_subagent_receipt(
            subagent_id,
            label,
            status,
            raw_summary,
            completed_wal_seq,
            self.subagent_receipt_cap_bytes,
        );
        if let Ok(mut g) = self.inner.lock() {
            g.subagent_receipts
                .retain(|r| r.subagent_id != receipt.subagent_id);
            g.subagent_receipts.push(receipt.clone());
            if g.subagent_receipts.len() > 12 {
                let drop_n = g.subagent_receipts.len() - 12;
                g.subagent_receipts.drain(..drop_n);
            }
            // Note: do NOT mutate `pinned_zone1_text` mid-epoch! Zone 1 stays byte-identical
            // until the next background compaction epoch commit!
        }
        receipt
    }

    pub fn subagent_receipts(&self) -> Vec<SubagentReceipt> {
        self.inner
            .lock()
            .map(|g| g.subagent_receipts.clone())
            .unwrap_or_default()
    }

    pub fn record_reported_context_tokens(&self, tokens: u64) {
        self.reported_context_tokens.store(tokens, Ordering::Release);
        self.unreported_tool_tokens.store(0, Ordering::Release);
    }

    /// Clear shared conversation memory (bumps `clear_generation` so any in-flight background
    /// compaction aborts cleanly on CAS instead of re-inserting stale summaries!).
    pub fn clear(&self) {
        self.reported_context_tokens.store(0, Ordering::Release);
        self.unreported_tool_tokens.store(0, Ordering::Release);
        if let Ok(mut g) = self.inner.lock() {
            g.clear_generation = g.clear_generation.wrapping_add(1);
            g.epoch_id = 0;
            g.structured_summary = None;
            g.pinned_zone1_text = None;
            g.subagent_receipts.clear();
            g.turns.clear();
        }
    }

    pub fn epoch_id(&self) -> u64 {
        self.inner.lock().map(|g| g.epoch_id).unwrap_or(0)
    }

    /// Count of active (`agent_visible == true`) turns currently in Zone 2.
    pub fn turn_count(&self) -> usize {
        self.inner
            .lock()
            .map(|g| g.turns.iter().filter(|t| t.agent_visible).count())
            .unwrap_or(0)
    }

    /// Total non-destructive turns (including `agent_visible == false` UI scrollback turns).
    pub fn total_ui_turn_count(&self) -> usize {
        self.inner.lock().map(|g| g.turns.len()).unwrap_or(0)
    }

    pub fn structured_summary(&self) -> Option<StructuredSummary> {
        self.inner
            .lock()
            .ok()
            .and_then(|g| g.structured_summary.clone())
    }

    pub fn compacted_summary(&self) -> Option<String> {
        self.inner
            .lock()
            .ok()
            .and_then(|g| g.pinned_zone1_text.clone())
    }

    /// Estimated active context tokens (Zone 1 + Zone 2 + unreported tool tokens, reconciled with
    /// provider-reported context tokens if available).
    pub fn estimated_active_tokens(&self) -> usize {
        let local_est = self
            .inner
            .lock()
            .map(|g| {
                let z1 = g
                    .pinned_zone1_text
                    .as_ref()
                    .map(|s| s.len() / 4)
                    .unwrap_or(0);
                let z2: usize = g
                    .turns
                    .iter()
                    .filter(|t| t.agent_visible)
                    .map(MemoryTurn::approx_tokens)
                    .sum();
                z1 + z2
            })
            .unwrap_or(0);
        let reported = self.reported_context_tokens.load(Ordering::Acquire) as usize;
        let unreported = self.unreported_tool_tokens.load(Ordering::Acquire) as usize;
        local_est.max(reported.saturating_add(unreported))
    }

    /// Check whether Zone 2 crossed the high watermark (`>= 75%` token budget OR chars/sliding window).
    pub fn needs_high_watermark_compaction(&self, config: &CompactionConfig) -> bool {
        let Ok(g) = self.inner.lock() else {
            return false;
        };
        let visible: Vec<&MemoryTurn> = g.turns.iter().filter(|t| t.agent_visible).collect();
        if visible.len() <= config.keep_recent_turns.max(1) {
            return false;
        }
        let z2_chars: usize = visible.iter().map(|t| t.approx_chars()).sum();
        let z1_chars = g.pinned_zone1_text.as_ref().map(|s| s.len()).unwrap_or(0);
        let est_tokens = (z1_chars + z2_chars) / 4;
        let reported = self.reported_context_tokens.load(Ordering::Acquire) as usize
            + self.unreported_tool_tokens.load(Ordering::Acquire) as usize;
        let total_tokens = est_tokens.max(reported);

        total_tokens >= config.high_watermark_tokens()
            || z2_chars >= config.compaction_trigger_chars.max(self.compaction_trigger_chars)
            || visible.len() > config.sliding_window_turns.max(self.sliding_window_turns)
    }

    /// Brief (`<10 µs`) snapshot for the background `CompactionWorker`.
    /// Selects a clean fold prefix dropping down to the `35%` low watermark (hysteresis!)
    /// while always keeping `keep_recent_turns` verbatim in Zone 2.
    pub(crate) fn snapshot_for_compaction(
        &self,
        config: &CompactionConfig,
        is_sleep_fold: bool,
    ) -> Option<CompactionSnapshot> {
        let g = self.inner.lock().ok()?;
        let visible_indices: Vec<usize> = g
            .turns
            .iter()
            .enumerate()
            .filter(|(_, t)| t.agent_visible)
            .map(|(i, _)| i)
            .collect();

        let keep_min = config
            .keep_recent_turns
            .min(self.compaction_keep_recent_turns)
            .max(1);
        if visible_indices.len() <= keep_min {
            return None;
        }

        let z1_tokens = g
            .pinned_zone1_text
            .as_ref()
            .map(|s| s.len() / 4)
            .unwrap_or(0);
        let z2_chars: usize = visible_indices
            .iter()
            .map(|&idx| g.turns[idx].approx_chars())
            .sum();
        let est_tokens = z1_tokens + (z2_chars / 4);
        let reported = self.reported_context_tokens.load(Ordering::Acquire) as usize
            + self.unreported_tool_tokens.load(Ordering::Acquire) as usize;
        let total_tokens = est_tokens.max(reported);

        let trigger = if is_sleep_fold {
            // Sleep-time idle fold triggers gently whenever Zone 2 exceeds 35% low watermark or > keep_min + 2 turns
            total_tokens > config.low_watermark_tokens() || visible_indices.len() > keep_min + 2
        } else {
            total_tokens >= config.high_watermark_tokens()
                || z2_chars >= config.compaction_trigger_chars.min(self.compaction_trigger_chars)
                || visible_indices.len()
                    > config.sliding_window_turns.min(self.sliding_window_turns)
        };
        if !trigger {
            return None;
        }

        // Hysteresis target: fold oldest visible turns until remaining Zone 2 <= low_watermark_tokens (35%)
        // AND remaining turns <= sliding_window_turns, while keeping at least `keep_min` recent turns.
        let low_target = config.low_watermark_tokens();
        let max_fold = visible_indices.len().saturating_sub(keep_min);
        let mut fold_count = 0usize;
        let mut remaining_tokens = est_tokens;
        let mut remaining_chars = z2_chars;

        while fold_count < max_fold {
            let remaining_turns = visible_indices.len() - fold_count;
            let still_over = remaining_tokens > low_target
                || remaining_chars > (self.compaction_trigger_chars / 2)
                || remaining_turns > self.sliding_window_turns
                || (is_sleep_fold && remaining_turns > keep_min);
            if !still_over && fold_count > 0 {
                break;
            }
            let turn = &g.turns[visible_indices[fold_count]];
            remaining_tokens = remaining_tokens.saturating_sub(turn.approx_tokens());
            remaining_chars = remaining_chars.saturating_sub(turn.approx_chars());
            fold_count += 1;
        }

        if fold_count == 0 {
            return None;
        }

        let turns_to_fold: Vec<MemoryTurn> = visible_indices[..fold_count]
            .iter()
            .map(|&idx| g.turns[idx].clone())
            .collect();

        Some(CompactionSnapshot {
            epoch_id: g.epoch_id,
            clear_generation: g.clear_generation,
            fold_turn_count: fold_count,
            prev_summary: g.structured_summary.clone(),
            turns_to_fold,
        })
    }

    /// Atomic CAS commit called by background `CompactionWorker` (`<20 µs` mutex hold).
    /// Returns `false` and aborts cleanly if `memory.clear()` or another epoch raced!
    pub(crate) fn commit_compaction_cas(
        &self,
        expected_epoch_id: u64,
        expected_clear_generation: u64,
        fold_turn_count: usize,
        new_summary: StructuredSummary,
    ) -> bool {
        let Ok(mut g) = self.inner.lock() else {
            return false;
        };
        if g.epoch_id != expected_epoch_id || g.clear_generation != expected_clear_generation {
            return false;
        }

        // Non-destructively mark the oldest `fold_turn_count` visible turns as `agent_visible = false`
        let mut marked = 0usize;
        for turn in &mut g.turns {
            if turn.agent_visible {
                turn.agent_visible = false;
                marked += 1;
                if marked >= fold_turn_count {
                    break;
                }
            }
        }
        // Keep bounded UI scrollback buffer (max 256 hidden turns in RAM; full history lives in SQLite FTS5!)
        let hidden_count = g.turns.iter().filter(|t| !t.agent_visible).count();
        if hidden_count > 256 {
            let mut to_drop = hidden_count - 256;
            g.turns.retain(|t| {
                if !t.agent_visible && to_drop > 0 {
                    to_drop -= 1;
                    false
                } else {
                    true
                }
            });
        }

        let rendered_zone1 = new_summary.render_zone1_text(&g.subagent_receipts);
        g.epoch_id = new_summary.epoch_id;
        g.structured_summary = Some(new_summary);
        g.pinned_zone1_text = Some(rendered_zone1);
        self.reported_context_tokens.store(0, Ordering::Release);
        self.unreported_tool_tokens.store(0, Ordering::Release);
        true
    }

    /// Restore Zone 1 (`StructuredSummary` + `epoch_id`) from `wal-checkpoint.json` and
    /// replay ONLY tail `turn.completed` events after `checkpoint.wal_seq` into Zone 2 in `<2 ms`!
    pub fn restore_from_wal_checkpoint(
        &self,
        checkpoint: Option<&WalCheckpoint>,
        tail_events: &[CoordinatorEvent],
    ) {
        let Ok(mut g) = self.inner.lock() else {
            return;
        };
        let mut checkpoint_seq = 0u64;
        if let Some(cp) = checkpoint {
            checkpoint_seq = cp.wal_seq;
            g.epoch_id = cp.last_compacted_epoch_id;
            if let Some(ref val) = cp.summary_json {
                if let Ok(summary) = serde_json::from_value::<StructuredSummary>(val.clone()) {
                    let rendered = summary.render_zone1_text(&g.subagent_receipts);
                    g.structured_summary = Some(summary);
                    g.pinned_zone1_text = Some(rendered);
                }
            }
        }

        // Replay only tail completed turns strictly after `checkpoint_seq`
        let mut prompt_by_turn: std::collections::HashMap<&str, String> =
            std::collections::HashMap::new();
        for ev in tail_events {
            if ev.seq <= checkpoint_seq {
                continue;
            }
            if ev.kind == crate::events::EVENT_TURN_STARTED {
                if let Some(p) = ev.payload.get("prompt_preview").and_then(|v| v.as_str()) {
                    prompt_by_turn.insert(ev.turn_id.as_str(), p.to_string());
                }
            } else if ev.kind == EVENT_TURN_COMPLETED {
                let final_text = ev
                    .payload
                    .get("final_text")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let user_text = prompt_by_turn
                    .remove(ev.turn_id.as_str())
                    .unwrap_or_default();
                if !user_text.is_empty() || !final_text.is_empty() {
                    g.turns.push(MemoryTurn {
                        session_id: ev.session_id.clone(),
                        wal_seq: ev.seq,
                        modality: ev.modality.clone(),
                        speaker: None,
                        user_text,
                        assistant_text: final_text,
                        tool_summaries: Vec::new(),
                        tool_exchange: Vec::new(),
                        agent_visible: true,
                        spilled_recall_id: None,
                    });
                }
            }
        }
    }

    /// Export Zone 1 (epoch-pinned immutable `StructuredSummary`) + Zone 2 (verbatim active tail)
    /// as OpenAI-compatible `ChatMessage` sequence (excluding Zone 0 `messages[0]` and Zone 3
    /// trailing dynamic user message).
    ///
    /// Strictly read-only, `<50 µs` on hot path, zero disk I/O, zero compaction work!
    pub fn history_messages(&self) -> Vec<ChatMessage> {
        let Ok(g) = self.inner.lock() else {
            return Vec::new();
        };
        let mut out = Vec::new();

        // ZONE 1: Hysteresis epoch-pinned StructuredSummary (byte-identical for K turns!)
        if let Some(ref zone1) = g.pinned_zone1_text {
            if !zone1.trim().is_empty() {
                out.push(ChatMessage::user(
                    zone1.clone(),
                    Some("compaction_epoch".to_string()),
                ));
                out.push(ChatMessage::assistant(
                    "Understood, continuing with that compacted epoch context.",
                    Vec::new(),
                ));
            }
        }

        // ZONE 2: Append-only verbatim active window preserving real tool_calls + tool replies!
        for t in g.turns.iter().filter(|t| t.agent_visible) {
            out.extend(t.to_zone2_messages());
        }
        out
    }
}

/// Build the byte-identical static system prompt (`messages[0]`) so Splash `:8181` hits its KV prefix cache.
pub fn build_static_system_prompt(base_prompt: &str, coordinator_name: &str) -> String {
    let clean_name = coordinator_name.trim();
    if clean_name.is_empty() {
        base_prompt.to_string()
    } else {
        format!("{base_prompt}\nYour display name is {clean_name}.")
    }
}

/// Build Zone 0 frozen prefix combining base persona + coordinator name + Decide-Once
/// pointer-mounted system context block (`CompiledPrefix::compiled_system_block`).
pub fn build_zone0_frozen_prefix(
    base_prompt: &str,
    coordinator_name: &str,
    mounted_system_block: &str,
) -> String {
    let base = build_static_system_prompt(base_prompt, coordinator_name);
    let block = mounted_system_block.trim();
    if block.is_empty() {
        base
    } else {
        format!("{base}\n\n{block}")
    }
}

/// Format the Zone 3 dynamic trailing user message containing `[Speaker]` (verified identity)
/// + `[Workspace]` + `[User]` prompt without ever mutating Zone 0 / Zone 1 / Zone 2!
pub fn build_trailing_user_message(
    speaker: Option<&VerifiedSpeaker>,
    workspace_snapshot: &str,
    user_text: &str,
) -> String {
    let mut dynamic_ctx = String::new();
    if let Some(sp) = speaker {
        let qualifier = if sp.verified_voice_signature {
            match sp.similarity {
                Some(sim) => format!("verified owner voice signature, similarity={sim:.2}"),
                None => "verified owner voice signature".to_string(),
            }
        } else {
            "active profile".to_string()
        };
        dynamic_ctx.push_str(&format!(
            "[Speaker] {} ({qualifier}) — human talking to you now; NEVER address them by an AI teammate name.\n",
            sp.display_name
        ));
    }
    if !workspace_snapshot.trim().is_empty() {
        dynamic_ctx.push_str(workspace_snapshot.trim());
    }
    if dynamic_ctx.is_empty() {
        user_text.trim().to_string()
    } else {
        format!("[Workspace]\n{dynamic_ctx}\n\n[User]\n{}", user_text.trim())
    }
}
