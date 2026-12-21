//! AAIF Goose `oi-kit` (`Apache-2.0`) Re-Entrant Multi-Step `StateMachine` combined with
//! OpenMausBot Core (`Apache-2.0`, zero `/enterprise`) safety, watchdog, race-guard,
//! output-trimmer (`SPILL_HINT = false`), and anti-hallucination receipt verification.

use crate::catalog::ToolCatalog;
use crate::compaction::{
    format_zone3_recalled_context, ColdRecallIndex, CompactionConfig, CompactionWorker,
    RecalledFactSource, MAX_CONTEXT_ERROR_COMPACTIONS,
};
use crate::events::{
    now_epoch_ms, EventObserver, StepLogWal, TurnTerminalGuard, WalRecoveryStats,
    EVENT_STEP_STARTED, EVENT_TEXT_DELTA, EVENT_TOOL_APPROVAL_REQUIRED, EVENT_TOOL_CALL,
    EVENT_TOOL_RESULT, EVENT_TURN_ESCALATED, EVENT_TURN_STARTED,
};
use crate::llm::{
    is_vision_unsupported, is_vision_unsupported_error, mark_vision_unsupported,
    strip_hidden_thinking, ChatRequest, EndpointSpec, LlmProvider, TurnCancelToken,
};
use crate::memory::{
    build_trailing_user_message, build_zone0_frozen_prefix, ChatMessage, ChatToolCall,
    ConversationMemory, VerifiedSpeaker,
};
use crate::policy::{ToolPolicyEvalRequest, ToolPolicyGate};
use crate::safety::{
    redact_before_truncate, trim_tool_result_json, TrimOptions, TurnRaceGuard, TurnWatchdog,
};
use mount_system_context_by_pointer::{CompiledPrefix, ContextMountManager};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashSet, VecDeque};
use std::sync::{Arc, Mutex, RwLock};
use std::thread;
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// Goose `oi-kit` Re-Entrant StateMachine Types
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunStatus {
    Continuing,
    Yielded,
    Cancelled,
    AwaitingApproval,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolReceipt {
    pub step_index: usize,
    pub tool_call_id: String,
    pub tool_name: String,
    pub ok: bool,
    pub denied_by: Option<String>,
    pub approval_required: bool,
    pub decision_id: Option<String>,
    pub duration_ms: u64,
    pub summary: String,
    pub output: Value,
}

#[derive(Debug, Clone)]
pub struct ToolExecutionInput {
    pub turn_id: String,
    pub step_id: String,
    pub tool_call_id: String,
    pub tool_name: String,
    pub daemon_op: String,
    pub arguments: Value,
    pub actor_id: String,
    pub modality: String,
    pub speaker: Option<VerifiedSpeaker>,
}

/// Pluggable tool executor implemented by the host project (e.g., `xdive-daemon`).
/// Built-in catalog tools (`catalog__search`, `catalog__hydrate`) are handled directly
/// inside the harness before falling through to `ToolExecutor::execute`.
pub trait ToolExecutor: Send + Sync {
    fn execute(&self, input: &ToolExecutionInput) -> Result<Value, String>;

    /// Optional hook to create a real Decision card when `ToolPolicyGate` returns `"ask"`.
    fn create_approval_decision(
        &self,
        input: &ToolExecutionInput,
        reason: &str,
        confirmation_tier: &str,
    ) -> Option<String> {
        let _ = (input, reason, confirmation_tier);
        None
    }
}

/// Mid-turn steering queue (Goose `SteerOperation`).
#[derive(Default)]
pub struct SteerQueue {
    pending: Mutex<VecDeque<String>>,
}

impl SteerQueue {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push(&self, text: impl Into<String>) {
        let t = text.into();
        if !t.trim().is_empty() {
            if let Ok(mut g) = self.pending.lock() {
                g.push_back(t.trim().to_string());
            }
        }
    }

    pub fn drain_all(&self) -> Vec<String> {
        self.pending
            .lock()
            .map(|mut g| g.drain(..).collect())
            .unwrap_or_default()
    }
}

/// Input request for one Coordinator turn (shared identically by voice AND typed modalities).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnRequest {
    pub turn_id: String,
    pub session_id: String,
    pub thread_id: String,
    pub user_event_id: String,
    pub user_text: String,
    pub modality: String, // "typed" | "voice"
    pub coordinator_id: String,
    pub coordinator_name: String,
    pub workspace_snapshot: String,
    pub speaker: Option<VerifiedSpeaker>,
    pub taint_sources: Vec<String>,
    pub availability_state: Option<String>,
    pub endpoint: EndpointSpec,
    pub max_steps_override: Option<usize>,
    pub max_tokens_override: Option<u32>,
    pub pre_hydrate_tools: Vec<String>,
    #[serde(default)]
    pub ephemeral_silent: bool,
}

/// Pattern 65 taint firewall check for speculative mid-sentence clauses and AI interjection checks.
pub fn is_speculative_or_interjection_taint(taint_sources: &[String]) -> bool {
    taint_sources.iter().any(|t| {
        let low = t.trim().to_ascii_lowercase();
        low == "speculative_early_clause" || low == "ai_interjection_check"
    })
}

/// Fail-closed read-only check enforced under `speculative_early_clause` and `ai_interjection_check`
/// taint sources. Returns `true` ONLY for strictly read-only / prefetch tools; returns `false` for
/// every mutating, side-effecting, or unknown tool/verb so the policy gate hard-denies (`"off"`).
pub fn is_strictly_readonly_for_speculative(tool_name: &str, verb: &str, mutating: bool) -> bool {
    if mutating {
        return false;
    }

    let tool_low = tool_name.trim().to_ascii_lowercase();
    let verb_low = verb.trim().to_ascii_lowercase();

    const MUTATING_VERBS: &[&str] = &[
        "act",
        "click",
        "type",
        "press",
        "key",
        "drag",
        "scroll",
        "shell",
        "exec",
        "run",
        "write",
        "edit",
        "delete",
        "rm",
        "send",
        "post",
        "steer",
        "delegate",
        "resolve",
        "launch",
        "open",
        "draw",
        "speak",
        "say",
        "notify",
        "publish",
        "share",
        "stop",
        "cancel",
        "set_mode",
        "freedom_pause",
        "escalate",
        "pay",
        "buy",
        "purchase",
        "grant",
        "wire",
        "transfer",
        "decision",
        "invoke",
        "create",
        "update",
        "put",
        "patch",
        "drop",
        "start",
        "restart",
        "kill",
        "mutate",
    ];

    let action_part = tool_low
        .split_once("__")
        .map(|(_, action)| action)
        .or_else(|| tool_low.strip_prefix("xdive_"))
        .unwrap_or(tool_low.as_str());

    let matches_mutating_token = |s: &str| {
        if s.is_empty() {
            return false;
        }
        MUTATING_VERBS.iter().any(|bad| {
            s == *bad
                || s.starts_with(&format!("{bad}_"))
                || s.ends_with(&format!("_{bad}"))
                || s.contains(&format!("_{bad}_"))
        })
    };

    if matches_mutating_token(&verb_low) || matches_mutating_token(action_part) {
        return false;
    }

    const READONLY_EXACT_TOOLS: &[&str] = &[
        "catalog__search",
        "catalog__hydrate",
        "context__search",
        "context__read_span",
        "context__list_mounts",
        "context__recall",
        "screen__check",
        "screen__read",
        "screen__observe",
        "screen__elements",
        "teammates__list",
        "actor__list",
        "inspect_teammates",
        "decisions__list",
        "decision__list",
        "list_decisions",
        "voice__list_stack",
        "xdive_observe",
        "xdive_elements",
        "xdive_tasks",
        "xdive_listen",
        "xdive_actors",
        "xdive_surface_list",
    ];

    if READONLY_EXACT_TOOLS.contains(&tool_low.as_str()) {
        return true;
    }

    const READONLY_PREFIXES: &[&str] = &[
        "read",
        "list",
        "get",
        "inspect",
        "check",
        "search",
        "find",
        "snapshot",
        "status",
        "observe",
        "elements",
        "recall",
        "hydrate",
    ];

    let has_readonly_prefix = |s: &str| {
        READONLY_PREFIXES
            .iter()
            .any(|p| s == *p || s.starts_with(&format!("{p}_")) || s.starts_with(&format!("{p}:")))
    };

    // Require BOTH verb (if non-empty) and/or action name to positively match read-only allowlist.
    if !verb_low.is_empty() && has_readonly_prefix(&verb_low) {
        return true;
    }
    if has_readonly_prefix(action_part) && (verb_low.is_empty() || verb_low == "read_only") {
        return true;
    }

    false
}

#[derive(Debug, Clone)]
pub struct TurnOutcome {
    pub turn_id: String,
    pub status: RunStatus,
    pub final_text: String,
    pub ttft_ms: Option<u64>,
    pub total_ms: u64,
    pub steps_taken: usize,
    pub receipts: Vec<ToolReceipt>,
    pub verified_ok_tool_count: usize,
    pub pending_approval_decision_id: Option<String>,
    pub cancelled_reason: Option<String>,
    pub error: Option<String>,
}

/// Mutable state passed through Goose `oi-kit` `Operation` steps within one turn.
pub struct TurnContext {
    pub req: TurnRequest,
    pub messages: Vec<ChatMessage>,
    pub hydrated_tools: HashSet<String>,
    pub pending_tool_calls: Vec<ChatToolCall>,
    pub receipts: Vec<ToolReceipt>,
    pub steps_taken: usize,
    pub max_steps: usize,
    pub max_tokens: u32,
    pub temperature: f32,
    pub retry_max_attempts: usize,
    pub retry_base_delay_ms: u64,
    pub last_assistant_text: String,
    pub ttft_ms: Option<u64>,
    pub started: Instant,
    pub empty_retry_done: bool,
    pub budget_nudge_sent: bool,
    pub emergency_compactions_done: usize,
    pub max_context_error_compactions: usize,
    pub turn_history_start_idx: usize,
    pub pending_approval_decision_id: Option<String>,
    pub escalated: bool,
}

impl TurnContext {
    pub fn has_pending_tool_calls(&self) -> bool {
        !self.pending_tool_calls.is_empty()
    }

    pub fn verified_ok_count(&self) -> usize {
        self.receipts.iter().filter(|r| r.ok).count()
    }
}

/// Goose `oi-kit`-patterned `Operation` trait executed in priority order by `StateMachine`.
pub trait StepOperation: Send + Sync {
    fn name(&self) -> &'static str;
    fn run(
        &self,
        ctx: &mut TurnContext,
        runtime: &HarnessServices<'_>,
        cancel: &TurnCancelToken,
    ) -> Result<Option<RunStatus>, String>;

    fn finalize_cancellation(&self, _ctx: &mut TurnContext, _runtime: &HarnessServices<'_>) {}
}

pub struct HarnessServices<'a> {
    pub catalog: &'a RwLock<ToolCatalog>,
    pub memory: &'a ConversationMemory,
    pub recall: &'a ColdRecallIndex,
    pub compaction_worker: &'a CompactionWorker,
    pub context_mounts: Option<Arc<ContextMountManager>>,
    pub zone0_prefix: Arc<String>,
    pub provider: &'a dyn LlmProvider,
    pub executor: &'a dyn ToolExecutor,
    pub policy_gate: &'a dyn ToolPolicyGate,
    pub wal: &'a StepLogWal,
    pub watchdog: &'a TurnWatchdog,
    pub race_guard: &'a TurnRaceGuard,
    pub steer_queue: &'a SteerQueue,
    pub trim_opts: &'a TrimOptions,
    pub observer: Option<&'a dyn EventObserver>,
    pub generation: u64,
    pub on_stream_text: Option<&'a Mutex<Box<dyn FnMut(&str) + Send>>>,
}

impl<'a> HarnessServices<'a> {
    fn is_superseded(&self, thread_id: &str, cancel: &TurnCancelToken) -> bool {
        if cancel.is_cancelled() {
            return true;
        }
        if !self.race_guard.is_current_generation(thread_id, self.generation) {
            cancel.cancel("superseded_by_newer_turn");
            return true;
        }
        false
    }

    fn emit(&self, ctx: &TurnContext, kind: &str, step_id: Option<&str>, payload: Value) {
        self.watchdog.touch(&ctx.req.turn_id);
        let _ = self.wal.emit(
            &ctx.req.turn_id,
            None,
            &ctx.req.session_id,
            &ctx.req.coordinator_id,
            "actor:coordinator",
            &ctx.req.modality,
            kind,
            step_id,
            payload,
            self.observer,
        );
    }
}

// ---------------------------------------------------------------------------
// Built-in Goose `oi-kit` Operations
// ---------------------------------------------------------------------------

/// 1. Drains mid-turn steering instructions into the active conversation.
struct SteerOperation;

impl StepOperation for SteerOperation {
    fn name(&self) -> &'static str {
        "steer"
    }

    fn run(
        &self,
        ctx: &mut TurnContext,
        runtime: &HarnessServices<'_>,
        _cancel: &TurnCancelToken,
    ) -> Result<Option<RunStatus>, String> {
        let steers = runtime.steer_queue.drain_all();
        if steers.is_empty() {
            return Ok(None);
        }
        for s in steers {
            ctx.messages.push(ChatMessage::user(
                format!("[Mid-Turn User Steer]\n{s}"),
                Some(ctx.req.modality.clone()),
            ));
        }
        Ok(Some(RunStatus::Continuing))
    }
}

/// 2. Enforces `max_steps` ceiling (configurable via DATA, default 12) + penultimate `<turn-budget>` nudge.
struct MaxStepsOperation;

impl StepOperation for MaxStepsOperation {
    fn name(&self) -> &'static str {
        "max_steps"
    }

    fn run(
        &self,
        ctx: &mut TurnContext,
        _runtime: &HarnessServices<'_>,
        _cancel: &TurnCancelToken,
    ) -> Result<Option<RunStatus>, String> {
        if ctx.steps_taken >= ctx.max_steps {
            if !ctx.pending_tool_calls.is_empty() {
                // Inject synthetic tool errors for unexecuted calls before yielding
                for tc in ctx.pending_tool_calls.drain(..) {
                    ctx.messages.push(ChatMessage::tool_result(
                        tc.id,
                        tc.name,
                        json!({
                            "ok": false,
                            "error": format!("max_steps limit ({}) reached", ctx.max_steps),
                        })
                        .to_string(),
                    ));
                }
            }
            if ctx.last_assistant_text.trim().is_empty()
                && !is_speculative_or_interjection_taint(&ctx.req.taint_sources)
            {
                let ok_count = ctx.verified_ok_count();
                ctx.last_assistant_text = if ok_count > 0 {
                    format!(
                        "Completed {ok_count} verified tool step(s) and reached the {}-step turn ceiling.",
                        ctx.max_steps
                    )
                } else {
                    format!(
                        "Reached the {}-step turn ceiling without completing additional actions.",
                        ctx.max_steps
                    )
                };
            }
            return Ok(Some(RunStatus::Yielded));
        }

        if !ctx.budget_nudge_sent && ctx.max_steps >= 3 && ctx.steps_taken + 1 == ctx.max_steps {
            ctx.budget_nudge_sent = true;
            ctx.messages.push(ChatMessage::user(
                "<turn-budget>This is your final step in this turn. Summarize the verified results concisely without starting new multi-step work.</turn-budget>",
                Some("system_budget".to_string()),
            ));
        }
        Ok(None)
    }
}

/// 3. Executes pending tool calls via zero-bypass `ToolPolicyGate`, concurrent `ToolCallBatch`
///    for parallel-safe read tools, sequential execution for mutating tools, write-tool idempotency
///    journal, `mcp-gate` output budget trimmer (`SPILL_HINT = false`), and `ToolApproval` suspension.
struct ToolExecutionOperation;

impl StepOperation for ToolExecutionOperation {
    fn name(&self) -> &'static str {
        "tool_execution"
    }

    fn run(
        &self,
        ctx: &mut TurnContext,
        runtime: &HarnessServices<'_>,
        cancel: &TurnCancelToken,
    ) -> Result<Option<RunStatus>, String> {
        if !ctx.has_pending_tool_calls() {
            return Ok(None);
        }

        let calls = std::mem::take(&mut ctx.pending_tool_calls);
        let step_num = ctx.steps_taken;
        let step_id = format!("step:{step_num:02}");
        let parallel_group_id = format!("pg:{}:{step_num:02}", ctx.req.turn_id);

        // Emit `step.started` with live pill label from first tool's DATA template
        let step_label = {
            let cat = runtime.catalog.read().unwrap_or_else(|e| e.into_inner());
            calls
                .first()
                .and_then(|c| {
                    let args_val = serde_json::from_str::<Value>(&c.arguments)
                        .unwrap_or_else(|_| json!({}));
                    cat.get(&c.name)
                        .map(|d| d.render_progress_label(&args_val))
                })
                .unwrap_or_else(|| "Running tools…".to_string())
        };
        runtime.emit(
            ctx,
            EVENT_STEP_STARTED,
            Some(&step_id),
            json!({
                "step_index": step_num,
                "step_kind": "tool_batch",
                "label": step_label,
                "tool_count": calls.len(),
                "cancellable": true,
            }),
        );

        let mut any_waiting_approval = false;
        let mut batch_images: Vec<String> = Vec::new();
        let mut batch_image_sources: Vec<String> = Vec::new();

        // Partition into policy-evaluated calls; execute parallel-safe read-only calls concurrently
        // when there are >= 2 consecutive parallel-safe calls, and execute mutating tools in exact order!
        let mut idx = 0usize;
        while idx < calls.len() {
            if runtime.is_superseded(&ctx.req.thread_id, cancel) {
                // Re-insert remaining calls so finalize_cancellation emits interrupted_tool_responses
                ctx.pending_tool_calls = calls[idx..].to_vec();
                return Ok(Some(RunStatus::Cancelled));
            }

            // Check if we have a run of >= 2 parallel-safe auto-approved read-only calls
            let batch_end = find_parallel_read_batch_end(&calls, idx, runtime);
            if batch_end > idx + 1 {
                let slice = &calls[idx..batch_end];
                let batch_results: Vec<(ChatToolCall, ToolReceipt, Vec<String>)> =
                    thread::scope(|scope| {
                        let mut handles = Vec::with_capacity(slice.len());
                        for tc in slice {
                            let tc_clone = tc.clone();
                            let step_id_ref = step_id.as_str();
                            let pg_ref = parallel_group_id.as_str();
                            let req_ref = &ctx.req;
                            handles.push(scope.spawn(move || {
                                let (receipt, imgs) = execute_single_tool_call(
                                    &tc_clone,
                                    step_num,
                                    step_id_ref,
                                    pg_ref,
                                    req_ref,
                                    runtime,
                                    &mut None,
                                );
                                (tc_clone, receipt, imgs)
                            }));
                        }
                        handles
                            .into_iter()
                            .filter_map(|h| h.join().ok())
                            .collect()
                    });

                for (tc, receipt, imgs) in batch_results {
                    let result_str = serde_json::to_string(&receipt.output)
                        .unwrap_or_else(|_| "{}".to_string());
                    if !imgs.is_empty() {
                        if !batch_image_sources.contains(&tc.name) {
                            batch_image_sources.push(tc.name.clone());
                        }
                        batch_images.extend(imgs);
                    }
                    ctx.messages
                        .push(ChatMessage::tool_result(tc.id, tc.name, result_str));
                    if receipt.approval_required {
                        any_waiting_approval = true;
                        ctx.pending_approval_decision_id = receipt.decision_id.clone();
                    }
                    ctx.receipts.push(receipt);
                }
                idx = batch_end;
                continue;
            }

            // Sequential execution (mutating tools, catalog__hydrate, or single call)
            let tc = &calls[idx];
            let mut newly_hydrated = Some(&mut ctx.hydrated_tools);
            let (receipt, imgs) = execute_single_tool_call(
                tc,
                step_num,
                &step_id,
                &parallel_group_id,
                &ctx.req,
                runtime,
                &mut newly_hydrated,
            );
            if tc.name == "coordinator__escalate" && receipt.ok {
                ctx.escalated = true;
            }
            if !imgs.is_empty() {
                if !batch_image_sources.contains(&tc.name) {
                    batch_image_sources.push(tc.name.clone());
                }
                batch_images.extend(imgs);
            }
            let result_str =
                serde_json::to_string(&receipt.output).unwrap_or_else(|_| "{}".to_string());
            ctx.messages
                .push(ChatMessage::tool_result(tc.id.clone(), tc.name.clone(), result_str));
            if receipt.approval_required {
                any_waiting_approval = true;
                ctx.pending_approval_decision_id = receipt.decision_id.clone();
            }
            ctx.receipts.push(receipt);
            idx += 1;
        }

        if any_waiting_approval {
            runtime
                .watchdog
                .set_waiting_on_human(&ctx.req.turn_id, true);
            if ctx.last_assistant_text.trim().is_empty() {
                ctx.last_assistant_text =
                    "Paused for your approval before running that action.".to_string();
            }
            return Ok(Some(RunStatus::AwaitingApproval));
        }

        // Attach extracted screenshot image(s) as a follow-up multimodal `role: "user"` message
        // right AFTER all `role: "tool"` responses for this batch (preserving valid OpenAI
        // `assistant(tool_calls) -> tool -> user([text, image_url])` message ordering) and
        // cap active in-turn screenshots to the 2 most recent frames for sub-second VLM latency.
        if !batch_images.is_empty() && !is_vision_unsupported(&ctx.req.endpoint) {
            let src_label = if batch_image_sources.is_empty() {
                "screen observation".to_string()
            } else {
                batch_image_sources.join(", ")
            };
            let vision_text = format!(
                "Live screenshot attached visually from {src_label}. Inspect it directly (and use screen__elements if you need exact macOS UI coordinates) before taking your next action."
            );
            ctx.messages.push(ChatMessage::user_with_images(
                vision_text,
                batch_images,
                Some("tool_vision".to_string()),
            ));
            prune_active_vision_images(&mut ctx.messages, MAX_ACTIVE_VISION_IMAGES);
        }

        Ok(Some(RunStatus::Continuing))
    }

    fn finalize_cancellation(&self, ctx: &mut TurnContext, _runtime: &HarnessServices<'_>) {
        // Goose `interrupted_tool_responses`: preserve valid provider message alternation!
        for tc in ctx.pending_tool_calls.drain(..) {
            ctx.messages.push(ChatMessage::tool_result(
                tc.id,
                tc.name,
                json!({
                    "ok": false,
                    "interrupted": true,
                    "error": "Tool call was interrupted before completing",
                })
                .to_string(),
            ));
        }
    }
}

fn find_parallel_read_batch_end(
    calls: &[ChatToolCall],
    start: usize,
    runtime: &HarnessServices<'_>,
) -> usize {
    let cat = runtime.catalog.read().unwrap_or_else(|e| e.into_inner());
    let mut end = start;
    while end < calls.len() {
        let name = calls[end].name.as_str();
        // `catalog__hydrate` mutates `ctx.hydrated_tools`, so keep sequential
        if name == "catalog__hydrate" {
            break;
        }
        let is_parallel_read = cat
            .get(name)
            .map(|d| d.policy_meta.supports_parallel && !d.policy_meta.mutating)
            .unwrap_or(false);
        if !is_parallel_read {
            break;
        }
        end += 1;
    }
    end
}

const MIN_EMBEDDED_IMAGE_BASE64_LEN: usize = 64;
const MAX_ACTIVE_VISION_IMAGES: usize = 2;
const VISION_UNSUPPORTED_TOOL_NOTE: &str =
    "Endpoint is text-only; call screen__elements to get exact UI element coordinates and labels.";
const VISION_UNSUPPORTED_FALLBACK_HINT: &str =
    "Note: this model endpoint is serving without vision; rely on screen__elements (macOS accessibility tree) and text metadata to locate exact coordinates.";

/// Extract embedded base64 image payloads (`jpeg`, `jpg`, `png`, `image_base64`, etc., >= 64 chars)
/// from a tool JSON output BEFORE budget trimming or WAL persistence.
/// Replaces the large base64 string with `"image_attached": true` so `role:"tool"`, WAL logs,
/// and Zone 2 memory never bloat with base64 text.
pub fn extract_embedded_images_from_json(val: &mut Value) -> Vec<String> {
    let mut images = Vec::new();
    extract_embedded_images_recursive(val, &mut images);
    images
}

fn extract_embedded_images_recursive(val: &mut Value, out: &mut Vec<String>) {
    match val {
        Value::Object(map) => {
            let mut extracted: Vec<(String, String)> = Vec::new();
            for (k, v) in map.iter() {
                let low = k.to_ascii_lowercase();
                let mime_hint = match low.as_str() {
                    "jpeg" | "jpg" | "jpeg_base64" | "jpg_base64" => Some("image/jpeg"),
                    "png" | "png_base64" => Some("image/png"),
                    "image_base64" | "screenshot_base64" | "image_data_url" => Some("auto"),
                    _ => None,
                };
                if let Some(hint) = mime_hint {
                    if let Some(raw) = v.as_str() {
                        let trimmed = raw.trim();
                        if trimmed.len() >= MIN_EMBEDDED_IMAGE_BASE64_LEN {
                            let data_url = if trimmed.starts_with("data:image/") {
                                trimmed.to_string()
                            } else {
                                let mime = if hint == "auto" {
                                    detect_image_mime_from_base64(trimmed)
                                } else {
                                    hint
                                };
                                format!("data:{mime};base64,{trimmed}")
                            };
                            extracted.push((k.clone(), data_url));
                        }
                    }
                }
            }
            if !extracted.is_empty() {
                for (k, data_url) in extracted {
                    map.remove(&k);
                    out.push(data_url);
                }
                map.insert("image_attached".to_string(), Value::Bool(true));
            }
            for v in map.values_mut() {
                extract_embedded_images_recursive(v, out);
            }
        }
        Value::Array(arr) => {
            for item in arr.iter_mut() {
                extract_embedded_images_recursive(item, out);
            }
        }
        _ => {}
    }
}

fn detect_image_mime_from_base64(b64: &str) -> &'static str {
    if b64.starts_with("iVBOR") {
        "image/png"
    } else if b64.starts_with("R0lGOD") {
        "image/gif"
    } else if b64.starts_with("UklGR") {
        "image/webp"
    } else {
        "image/jpeg"
    }
}

/// Keep at most `max_images` most-recent screenshot images attached in active turn `ctx.messages`,
/// stripping older base64 payloads cleanly to keep VLM inference fast.
pub fn prune_active_vision_images(messages: &mut [ChatMessage], max_images: usize) {
    let mut kept = 0usize;
    for msg in messages.iter_mut().rev() {
        if msg.images.is_empty() {
            continue;
        }
        if kept >= max_images {
            msg.images.clear();
            if msg.modality.as_deref() == Some("tool_vision") {
                msg.content = "[Earlier screenshot omitted to keep context fast.]".to_string();
            }
        } else {
            let remaining = max_images - kept;
            if msg.images.len() > remaining {
                let drop_n = msg.images.len() - remaining;
                msg.images.drain(0..drop_n);
            }
            kept += msg.images.len();
        }
    }
}

/// Strip all attached `images` from active `messages` when an endpoint rejects multimodal input.
pub fn strip_all_vision_images(messages: &mut [ChatMessage]) {
    for msg in messages.iter_mut() {
        if !msg.images.is_empty() {
            msg.images.clear();
            if msg.modality.as_deref() == Some("tool_vision") {
                msg.content = "[Screenshot omitted: endpoint is serving without vision.]".to_string();
            }
        }
    }
}

fn mark_images_omitted_text_only(val: &mut Value) {
    match val {
        Value::Object(map) => {
            if map.get("image_attached") == Some(&Value::Bool(true)) {
                map.insert("image_attached".to_string(), Value::Bool(false));
            }
            for v in map.values_mut() {
                mark_images_omitted_text_only(v);
            }
        }
        Value::Array(arr) => {
            for item in arr.iter_mut() {
                mark_images_omitted_text_only(item);
            }
        }
        _ => {}
    }
}

fn execute_single_tool_call(
    tc: &ChatToolCall,
    step_index: usize,
    step_id: &str,
    parallel_group_id: &str,
    req: &TurnRequest,
    runtime: &HarnessServices<'_>,
    hydrated_tools: &mut Option<&mut HashSet<String>>,
) -> (ToolReceipt, Vec<String>) {
    let started = Instant::now();
    let parsed_args: Value = serde_json::from_str(&tc.arguments).unwrap_or_else(|_| json!({}));

    let desc_opt = runtime
        .catalog
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .get(&tc.name)
        .cloned();

    let (canonical_uri, source_kind, daemon_op, policy_meta) = match desc_opt {
        Some(d) => (d.canonical_uri, d.source_kind, d.daemon_op, d.policy_meta),
        None => {
            // Unknown tool: fail closed!
            let out = json!({
                "ok": false,
                "tool": tc.name,
                "error": format!("Unknown tool '{}'. Use catalog__search to discover available tools.", tc.name),
            });
            runtime.wal.emit(
                &req.turn_id,
                None,
                &req.session_id,
                &req.coordinator_id,
                "actor:coordinator",
                &req.modality,
                EVENT_TOOL_RESULT,
                Some(step_id),
                json!({
                    "tool_call_id": tc.id,
                    "tool_name": tc.name,
                    "ok": false,
                    "duration_ms": started.elapsed().as_millis() as u64,
                    "summary": format!("Unknown tool {}", tc.name),
                    "output": out,
                    "denied_by": "catalog_not_found",
                    "error": "unknown_tool",
                    "interrupted": false,
                }),
                runtime.observer,
            );
            return (
                ToolReceipt {
                    step_index,
                    tool_call_id: tc.id.clone(),
                    tool_name: tc.name.clone(),
                    ok: false,
                    denied_by: Some("catalog_not_found".to_string()),
                    approval_required: false,
                    decision_id: None,
                    duration_ms: started.elapsed().as_millis() as u64,
                    summary: format!("Unknown tool {}", tc.name),
                    output: out,
                },
                Vec::new(),
            );
        }
    };

    // 1. ZERO-BYPASS POLICY GATE (`libaction_gate.dylib` / `ToolPolicyGate`)
    //    Propagate `untrusted_context_file:*` taint monotonically (`auto -> ask` on mutating tools).
    let policy_req = ToolPolicyEvalRequest {
        actor: req.coordinator_id.clone(),
        tool: policy_meta.tool_pattern_name.clone(),
        verb: policy_meta.verb.clone(),
        cost_usd: policy_meta.estimated_cost_usd,
        availability_state: req.availability_state.clone(),
        taint_sources: req.taint_sources.clone(),
        speaker_verified: req.speaker.as_ref().map(|s| s.verified_voice_signature),
        speaker_similarity: req.speaker.as_ref().and_then(|s| s.similarity),
        approval_grant_id: None,
        scope: Some(policy_meta.scope.clone()),
        arguments: parsed_args.clone(),
        mutating: policy_meta.mutating,
    };
    let mut verdict = runtime.policy_gate.evaluate(&policy_req);
    let has_speculative_taint = is_speculative_or_interjection_taint(&req.taint_sources);
    if has_speculative_taint
        && !is_strictly_readonly_for_speculative(&tc.name, &policy_meta.verb, policy_meta.mutating)
    {
        verdict.decision = "off".to_string();
        verdict.matched_rule_id = Some("taint_firewall:speculative_readonly_only".to_string());
        verdict.confirmation_tier = "tainted_speculative".to_string();
        verdict.reason = format!(
            "Pattern 65 taint firewall ({}) hard-denied non-read-only tool '{}'.",
            req.taint_sources.join(", "),
            tc.name
        );
    }
    let has_untrusted_context_taint = req
        .taint_sources
        .iter()
        .any(|t| t.starts_with("untrusted_context_file:"));
    if has_untrusted_context_taint && policy_meta.mutating && verdict.is_auto() {
        verdict.decision = "ask".to_string();
        verdict.confirmation_tier = "tainted_context".to_string();
        verdict.reason = format!(
            "Untrusted mounted context taint ({}) escalated mutating tool '{}' from auto to ask.",
            req.taint_sources.join(", "),
            tc.name
        );
    }
    let gate_decision = verdict.normalized_decision();

    // Emit `tool.call` AFTER policy evaluation and BEFORE execution
    runtime.watchdog.touch(&req.turn_id);
    runtime.wal.emit(
        &req.turn_id,
        None,
        &req.session_id,
        &req.coordinator_id,
        "actor:coordinator",
        &req.modality,
        EVENT_TOOL_CALL,
        Some(step_id),
        json!({
            "tool_call_id": tc.id,
            "tool_name": tc.name,
            "canonical_uri": canonical_uri,
            "source": source_kind,
            "arguments": parsed_args,
            "parallel_group_id": parallel_group_id,
            "gate_decision": gate_decision,
            "gate_elapsed_us": verdict.elapsed_us,
        }),
        runtime.observer,
    );

    let exec_input = ToolExecutionInput {
        turn_id: req.turn_id.clone(),
        step_id: step_id.to_string(),
        tool_call_id: tc.id.clone(),
        tool_name: tc.name.clone(),
        daemon_op: daemon_op.clone(),
        arguments: parsed_args.clone(),
        actor_id: req.coordinator_id.clone(),
        modality: req.modality.clone(),
        speaker: req.speaker.clone(),
    };

    // Handle `off` (hard deny)
    if gate_decision == "off" {
        let reason = if verdict.reason.is_empty() {
            format!("Tool '{}' denied by action gate policy", tc.name)
        } else {
            verdict.reason.clone()
        };
        let out = json!({
            "ok": false,
            "tool": tc.name,
            "denied_by": "action_gate",
            "error": reason,
        });
        let dur = started.elapsed().as_millis() as u64;
        runtime.wal.emit(
            &req.turn_id,
            None,
            &req.session_id,
            &req.coordinator_id,
            "actor:coordinator",
            &req.modality,
            EVENT_TOOL_RESULT,
            Some(step_id),
            json!({
                "tool_call_id": tc.id,
                "tool_name": tc.name,
                "ok": false,
                "duration_ms": dur,
                "summary": redact_before_truncate(&reason, 200),
                "output": out,
                "denied_by": "action_gate",
                "error": reason,
                "interrupted": false,
            }),
            runtime.observer,
        );
        return (
            ToolReceipt {
                step_index,
                tool_call_id: tc.id.clone(),
                tool_name: tc.name.clone(),
                ok: false,
                denied_by: Some("action_gate".to_string()),
                approval_required: false,
                decision_id: None,
                duration_ms: dur,
                summary: redact_before_truncate(&reason, 200),
                output: out,
            },
            Vec::new(),
        );
    }

    // Handle `ask` (suspend cleanly, emit `tool.approval_required`, create Decision card)
    if gate_decision == "ask" {
        let reason = if verdict.reason.is_empty() {
            format!("Confirmation required before running '{}'", tc.name)
        } else {
            verdict.reason.clone()
        };
        let decision_id = runtime
            .executor
            .create_approval_decision(&exec_input, &reason, &verdict.confirmation_tier)
            .unwrap_or_else(|| format!("decision:approval:{}:{}", req.turn_id, tc.id));

        runtime.wal.emit(
            &req.turn_id,
            None,
            &req.session_id,
            &req.coordinator_id,
            "actor:coordinator",
            &req.modality,
            EVENT_TOOL_APPROVAL_REQUIRED,
            Some(step_id),
            json!({
                "tool_call_id": tc.id,
                "tool_name": tc.name,
                "decision_id": decision_id,
                "confirmation_tier": verdict.confirmation_tier,
                "reason": reason,
                "budget_remaining": verdict.budget_remaining,
                "taint_sources": req.taint_sources,
            }),
            runtime.observer,
        );
        let out = json!({
            "ok": false,
            "approval_required": true,
            "decision_id": decision_id,
            "confirmation_tier": verdict.confirmation_tier,
            "reason": reason,
        });
        let dur = started.elapsed().as_millis() as u64;
        return (
            ToolReceipt {
                step_index,
                tool_call_id: tc.id.clone(),
                tool_name: tc.name.clone(),
                ok: false,
                denied_by: None,
                approval_required: true,
                decision_id: Some(decision_id),
                duration_ms: dur,
                summary: redact_before_truncate(&reason, 200),
                output: out,
            },
            Vec::new(),
        );
    }

    // 2. Write-tool idempotency journal check (never re-execute already-committed mutating calls)
    if policy_meta.mutating {
        if let Some(prev_payload) = runtime
            .wal
            .get_idempotent_tool_result(&req.turn_id, step_id, &tc.id)
        {
            let prev_ok = prev_payload
                .get("ok")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let prev_out = prev_payload
                .get("output")
                .cloned()
                .unwrap_or_else(|| json!({ "ok": prev_ok, "replayed_from_journal": true }));
            return (
                ToolReceipt {
                    step_index,
                    tool_call_id: tc.id.clone(),
                    tool_name: tc.name.clone(),
                    ok: prev_ok,
                    denied_by: None,
                    approval_required: false,
                    decision_id: None,
                    duration_ms: 0,
                    summary: "Replayed verified receipt from idempotency journal".to_string(),
                    output: prev_out,
                },
                Vec::new(),
            );
        }
    }

    // 3. Execute built-in catalog tools OR delegate to host `ToolExecutor`
    let raw_exec_res: Result<Value, String> = match tc.name.as_str() {
        "catalog__search" => {
            let query = parsed_args
                .get("query")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let limit = parsed_args
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(8) as usize;
            let t0 = Instant::now();
            let hits = runtime
                .catalog
                .read()
                .unwrap_or_else(|e| e.into_inner())
                .search(query, limit);
            let elapsed_us = t0.elapsed().as_micros() as u64;
            let items: Vec<Value> = hits
                .into_iter()
                .map(|h| {
                    json!({
                        "id": h.id,
                        "score": (h.score * 1000.0).round() / 1000.0,
                        "description": h.description,
                        "source_kind": h.source_kind,
                        "mutating": h.mutating,
                    })
                })
                .collect();
            Ok(json!({
                "ok": true,
                "query": query,
                "elapsed_us": elapsed_us,
                "count": items.len(),
                "tools": items,
            }))
        }
        "catalog__hydrate" => {
            let ids: Vec<String> = parsed_args
                .get("tool_ids")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|x| x.as_str().map(String::from))
                        .take(8)
                        .collect()
                })
                .unwrap_or_default();
            let cat = runtime.catalog.read().unwrap_or_else(|e| e.into_inner());
            let mut hydrated = Vec::new();
            let mut missing = Vec::new();
            for id in ids {
                if let Some(d) = cat.get(&id) {
                    if let Some(set) = hydrated_tools.as_deref_mut() {
                        set.insert(id.clone());
                    }
                    hydrated.push(json!({
                        "id": d.id,
                        "description": d.description,
                        "inputSchema": d.input_schema,
                    }));
                } else {
                    missing.push(id);
                }
            }
            Ok(json!({
                "ok": !hydrated.is_empty(),
                "hydrated": hydrated,
                "missing": missing,
            }))
        }
        "context__search" => {
            let query = parsed_args
                .get("query")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let limit = parsed_args
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(6)
                .clamp(1, 24) as usize;
            let t0 = Instant::now();
            let hits = runtime
                .context_mounts
                .as_ref()
                .map(|m| m.search(query, limit))
                .unwrap_or_default();
            let elapsed_us = t0.elapsed().as_micros() as u64;
            Ok(json!({
                "ok": true,
                "query": query,
                "elapsed_us": elapsed_us,
                "count": hits.len(),
                "hits": hits,
            }))
        }
        "context__read_span" => {
            let mount_id = parsed_args
                .get("mount_id")
                .or_else(|| parsed_args.get("path"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let start_line = parsed_args
                .get("start_line")
                .and_then(|v| v.as_u64())
                .unwrap_or(1) as usize;
            let max_lines = parsed_args
                .get("max_lines")
                .and_then(|v| v.as_u64())
                .unwrap_or(80)
                .clamp(1, 400) as usize;
            let max_bytes = parsed_args
                .get("max_bytes")
                .and_then(|v| v.as_u64())
                .unwrap_or(6144)
                .clamp(64, 32768) as usize;
            if let Some(ref mgr) = runtime.context_mounts {
                let span = mgr.read_span(mount_id, start_line, max_lines, max_bytes);
                Ok(serde_json::to_value(span).unwrap_or_else(|_| json!({ "ok": false })))
            } else {
                Ok(json!({
                    "ok": false,
                    "error": "No ContextMountManager attached to this harness.",
                }))
            }
        }
        "context__list_mounts" => {
            let mounts = runtime
                .context_mounts
                .as_ref()
                .map(|m| m.list_mounts())
                .unwrap_or_default();
            let prefix_meta = runtime.context_mounts.as_ref().map(|m| {
                let p = m.compiled_prefix();
                json!({
                    "generation": p.generation,
                    "prefix_multihash": p.prefix_multihash,
                    "taint_sources": p.taint_sources,
                    "budget_summary": p.lineage.budget_summary,
                })
            });
            Ok(json!({
                "ok": true,
                "count": mounts.len(),
                "prefix": prefix_meta,
                "mounts": mounts,
            }))
        }
        "context__recall" => {
            let query = parsed_args
                .get("query")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let session_id = parsed_args
                .get("session_id")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty());
            let limit = parsed_args
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(6)
                .clamp(1, 24) as usize;
            let t0 = Instant::now();
            let hits = runtime.recall.search_recall(query, session_id, limit);
            let recalled_facts = runtime.recall.recall_multi_query(query, limit);
            let screen_fact_hits: Vec<_> = recalled_facts
                .iter()
                .filter(|f| f.source == RecalledFactSource::ScreenFact)
                .cloned()
                .collect();
            let elapsed_us = t0.elapsed().as_micros() as u64;
            let total_count = hits.len() + screen_fact_hits.len();
            Ok(json!({
                "ok": true,
                "query": query,
                "elapsed_us": elapsed_us,
                "count": total_count,
                "total_archived": runtime.recall.count(),
                "total_screen_facts": runtime.recall.screen_fact_count(true),
                "hits": hits,
                "screen_fact_hits": screen_fact_hits,
                "recalled_facts": recalled_facts,
            }))
        }
        _ => runtime.executor.execute(&exec_input),
    };

    let dur = started.elapsed().as_millis() as u64;
    let mut extracted_images: Vec<String> = Vec::new();
    let (ok, output, err_opt) = match raw_exec_res {
        Ok(mut val) => {
            // Anti-hallucination invariant: honor explicit `ok: false` from tool responses!
            let tool_ok = val.get("ok").and_then(|v| v.as_bool()).unwrap_or(true);
            // Extract embedded base64 screenshots BEFORE trimming/WAL so base64 never spills
            // into text truncation or coordinator-turns.jsonl, and instead attaches visually!
            extracted_images = extract_embedded_images_from_json(&mut val);
            if is_vision_unsupported(&req.endpoint)
                && (!extracted_images.is_empty() || tc.name == "screen__observe")
            {
                if !extracted_images.is_empty() {
                    extracted_images.clear();
                    mark_images_omitted_text_only(&mut val);
                }
                if let Some(map) = val.as_object_mut() {
                    map.entry("image_attached".to_string())
                        .or_insert(Value::Bool(false));
                    map.insert(
                        "vision_note".to_string(),
                        Value::String(VISION_UNSUPPORTED_TOOL_NOTE.to_string()),
                    );
                }
            }
            let (trimmed_val, _) = trim_tool_result_json(&tc.name, &val, runtime.trim_opts);
            let err_msg = if !tool_ok {
                trimmed_val
                    .get("error")
                    .and_then(|v| v.as_str())
                    .map(String::from)
            } else {
                None
            };
            (tool_ok, trimmed_val, err_msg)
        }
        Err(e) => {
            let safe_err = redact_before_truncate(&e, 300);
            (
                false,
                json!({ "ok": false, "tool": tc.name, "error": safe_err }),
                Some(safe_err),
            )
        }
    };

    // Emit `turn.escalated` if `coordinator__escalate` returned ok: true
    if tc.name == "coordinator__escalate" && ok {
        runtime.wal.emit(
            &req.turn_id,
            None,
            &req.session_id,
            &req.coordinator_id,
            "actor:coordinator",
            &req.modality,
            EVENT_TURN_ESCALATED,
            Some(step_id),
            json!({
                "from_tier": "fast_front",
                "to_tier": "slow_back",
                "target_actor_id": output.get("target_actor_id").cloned().unwrap_or(Value::Null),
                "target_model": output.get("target_model").cloned().unwrap_or(Value::Null),
                "reason": parsed_args.get("reason").cloned().unwrap_or_else(|| json!("escalated")),
                "async_job_id": output.get("async_job_id").cloned().unwrap_or_else(|| json!(tc.id)),
                "label": "Handed off to specialist",
            }),
            runtime.observer,
        );
    }

    let summary_raw = output
        .get("summary")
        .and_then(|v| v.as_str())
        .map(String::from)
        .unwrap_or_else(|| {
            if ok {
                format!("{} succeeded", tc.name)
            } else {
                format!(
                    "{} failed: {}",
                    tc.name,
                    err_opt.as_deref().unwrap_or("unknown error")
                )
            }
        });
    let summary = redact_before_truncate(&summary_raw, 200);

    runtime.watchdog.touch(&req.turn_id);
    runtime.wal.emit(
        &req.turn_id,
        None,
        &req.session_id,
        &req.coordinator_id,
        "actor:coordinator",
        &req.modality,
        EVENT_TOOL_RESULT,
        Some(step_id),
        json!({
            "tool_call_id": tc.id,
            "tool_name": tc.name,
            "ok": ok,
            "duration_ms": dur,
            "summary": summary,
            "output": output,
            "denied_by": Value::Null,
            "error": err_opt,
            "interrupted": false,
        }),
        runtime.observer,
    );

    (
        ToolReceipt {
            step_index,
            tool_call_id: tc.id.clone(),
            tool_name: tc.name.clone(),
            ok,
            denied_by: None,
            approval_required: false,
            decision_id: None,
            duration_ms: dur,
            summary,
            output,
        },
        extracted_images,
    )
}

/// 4. Goose `Inference` step: calls `LlmProvider::stream_chat` with byte-identical Tier-0 +
///    hydrated Tier-1 tools, emits `text.delta`, queues native `tool_calls` (multiple per step!),
///    and yields when the model finishes with no pending tool calls.
struct InferenceOperation;

impl StepOperation for InferenceOperation {
    fn name(&self) -> &'static str {
        "inference"
    }

    fn run(
        &self,
        ctx: &mut TurnContext,
        runtime: &HarnessServices<'_>,
        cancel: &TurnCancelToken,
    ) -> Result<Option<RunStatus>, String> {
        if ctx.has_pending_tool_calls() {
            return Ok(None);
        }
        if runtime.is_superseded(&ctx.req.thread_id, cancel) {
            return Ok(Some(RunStatus::Cancelled));
        }

        ctx.steps_taken += 1;
        let step_num = ctx.steps_taken;
        let step_id = format!("step:{step_num:02}");

        let step_kind = if ctx.receipts.is_empty() {
            "reason"
        } else {
            "summarize"
        };
        let label = if ctx.receipts.is_empty() {
            "Thinking…"
        } else {
            "Continuing…"
        };
        runtime.emit(
            ctx,
            EVENT_STEP_STARTED,
            Some(&step_id),
            json!({
                "step_index": step_num,
                "step_kind": step_kind,
                "label": label,
                "cancellable": true,
            }),
        );

        let tools = runtime
            .catalog
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .openai_tools_for_turn(&ctx.hydrated_tools);

        let chat_req = ChatRequest {
            endpoint: ctx.req.endpoint.clone(),
            messages: ctx.messages.clone(),
            tools,
            max_tokens: ctx.max_tokens,
            temperature: ctx.temperature,
            retry_max_attempts: ctx.retry_max_attempts,
            retry_base_delay_ms: ctx.retry_base_delay_ms,
        };

        let mut acc_len = 0usize;
        let mut first_delta_emitted = ctx.ttft_ms.is_some();
        let turn_started = ctx.started;
        let turn_id_ref = ctx.req.turn_id.clone();
        let session_id_ref = ctx.req.session_id.clone();
        let coord_id_ref = ctx.req.coordinator_id.clone();
        let modality_ref = ctx.req.modality.clone();
        let step_id_clone = step_id.clone();

        let resp = match runtime.provider.stream_chat(&chat_req, cancel, &mut |delta| {
            if delta.is_empty() {
                return;
            }
            runtime.watchdog.touch(&turn_id_ref);
            acc_len += delta.len();
            let ttft_now = if !first_delta_emitted {
                first_delta_emitted = true;
                Some(turn_started.elapsed().as_millis() as u64)
            } else {
                None
            };
            let _ = runtime.wal.emit(
                &turn_id_ref,
                None,
                &session_id_ref,
                &coord_id_ref,
                "actor:coordinator",
                &modality_ref,
                EVENT_TEXT_DELTA,
                Some(&step_id_clone),
                json!({
                    "delta": delta,
                    "accumulated_len": acc_len,
                    "channel": "answer",
                    "ttft_ms": ttft_now,
                }),
                runtime.observer,
            );
            if let Some(cb_mutex) = runtime.on_stream_text {
                if let Ok(mut cb) = cb_mutex.lock() {
                    cb(delta);
                }
            }
        }) {
            Ok(r) => r,
            Err(err) => {
                // Decide-Once non-vision fallback: if endpoint rejects multimodal image input,
                // remember it for this (base_url, model), strip images, guide to screen__elements,
                // and retry this exact step immediately with zero HTTP 400 surfaced to the user!
                if is_vision_unsupported_error(&err) {
                    let had_images = ctx.messages.iter().any(|m| !m.images.is_empty());
                    let newly_marked = !is_vision_unsupported(&ctx.req.endpoint);
                    mark_vision_unsupported(&ctx.req.endpoint);
                    if had_images || newly_marked {
                        strip_all_vision_images(&mut ctx.messages);
                        ctx.messages.push(ChatMessage::user(
                            VISION_UNSUPPORTED_FALLBACK_HINT.to_string(),
                            Some("system_vision_fallback".to_string()),
                        ));
                        ctx.steps_taken = ctx.steps_taken.saturating_sub(1);
                        return Ok(Some(RunStatus::Continuing));
                    }
                }
                // Goose `Standalone` emergency overflow compaction (bounded to MAX_CONTEXT_ERROR_COMPACTIONS = 2)
                if is_context_window_exceeded_error(&err)
                    && ctx.emergency_compactions_done < ctx.max_context_error_compactions
                {
                    ctx.emergency_compactions_done += 1;
                    if runtime.compaction_worker.emergency_standalone_compact() {
                        let tail_turn_msgs: Vec<ChatMessage> =
                            ctx.messages[ctx.turn_history_start_idx..].to_vec();
                        let mut rebuilt = vec![ChatMessage::system((*runtime.zone0_prefix).clone())];
                        rebuilt.extend(runtime.memory.history_messages());
                        ctx.turn_history_start_idx = rebuilt.len();
                        rebuilt.extend(tail_turn_msgs);
                        ctx.messages = rebuilt;
                        return Ok(Some(RunStatus::Continuing));
                    }
                }
                return Err(err);
            }
        };

        if resp.cancelled || runtime.is_superseded(&ctx.req.thread_id, cancel) {
            return Ok(Some(RunStatus::Cancelled));
        }
        if ctx.ttft_ms.is_none() {
            ctx.ttft_ms = resp.ttft_ms;
        }

        let cleaned = strip_hidden_thinking(&resp.content).trim().to_string();

        if !resp.tool_calls.is_empty() {
            ctx.messages.push(ChatMessage::assistant(
                cleaned.clone(),
                resp.tool_calls.clone(),
            ));
            ctx.pending_tool_calls = resp.tool_calls;
            if !cleaned.is_empty() {
                ctx.last_assistant_text = cleaned;
            }
            return Ok(Some(RunStatus::Continuing));
        }

        // EmptyResponseOperation guard: if model returned empty with no tool calls, nudge once
        if cleaned.is_empty() && !ctx.empty_retry_done && ctx.steps_taken < ctx.max_steps {
            ctx.empty_retry_done = true;
            ctx.messages.push(ChatMessage::user(
                "Please provide a concise, grounded response based on the verified tool results above.",
                Some("system_nudge".to_string()),
            ));
            return Ok(Some(RunStatus::Continuing));
        }

        ctx.last_assistant_text = cleaned.clone();
        ctx.messages.push(ChatMessage::assistant(cleaned, Vec::new()));
        Ok(Some(RunStatus::Yielded))
    }
}

// ---------------------------------------------------------------------------
// Top-Level CoordinatorHarness (Goose StateMachine + OpenMausBot Reliability)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HarnessConfig {
    #[serde(default = "default_max_steps")]
    pub max_steps: usize,
    #[serde(default = "default_max_steps")]
    pub max_steps_fast: usize,
    #[serde(default = "default_max_steps_slow")]
    pub max_steps_slow: usize,
    #[serde(default = "default_max_tokens_fast")]
    pub max_tokens_fast: u32,
    #[serde(default = "default_max_tokens_slow")]
    pub max_tokens_slow: u32,
    #[serde(default = "default_temperature")]
    pub temperature: f32,
    #[serde(default = "default_watchdog_stall_ms")]
    pub watchdog_stall_ms: u64,
    #[serde(default = "default_watchdog_check_ms")]
    pub watchdog_check_ms: u64,
    #[serde(default = "default_result_budget_chars")]
    pub result_budget_chars: usize,
    #[serde(default)]
    pub spill_hint: bool,
    #[serde(default = "default_sliding_window")]
    pub sliding_window_turns: usize,
    #[serde(default = "default_compaction_trigger")]
    pub compaction_trigger_chars: usize,
    #[serde(default = "default_compaction_keep")]
    pub compaction_keep_recent_turns: usize,
    #[serde(default = "default_tier0_inline_budget")]
    pub tier0_inline_budget_bytes: usize,
    #[serde(default = "default_tier0_index_budget")]
    pub tier0_index_budget_bytes: usize,
    #[serde(default = "default_context_window_tokens")]
    pub context_window_tokens: usize,
    #[serde(default = "default_high_watermark_ratio")]
    pub compaction_high_watermark_ratio: f64,
    #[serde(default = "default_low_watermark_ratio")]
    pub compaction_low_watermark_ratio: f64,
    #[serde(default = "default_sleep_fold_idle_secs")]
    pub sleep_fold_idle_secs: u64,
    #[serde(default = "default_single_turn_inline_cap")]
    pub single_turn_inline_cap_bytes: usize,
    #[serde(default = "default_subagent_receipt_cap")]
    pub subagent_receipt_cap_bytes: usize,
    #[serde(default = "default_compaction_fallback_mode")]
    pub compaction_fallback_mode: String,
    #[serde(default = "default_max_context_error_compactions")]
    pub max_context_error_compactions: usize,
    #[serde(default = "default_retired_limit")]
    pub retired_turn_limit: usize,
    #[serde(default = "default_pending_ttl")]
    pub pending_cancel_ttl_ms: u64,
    #[serde(default = "default_retry_max")]
    pub retry_max_attempts: usize,
    #[serde(default = "default_retry_base")]
    pub retry_base_delay_ms: u64,
    #[serde(default)]
    pub tier0_tool_ids: Vec<String>,
    #[serde(default)]
    pub bm25: crate::catalog::Bm25Config,
    #[serde(default)]
    pub static_system_prompt: String,
}

fn default_max_steps() -> usize {
    12
}
fn default_max_steps_slow() -> usize {
    25
}
fn default_max_tokens_fast() -> u32 {
    512
}
fn default_max_tokens_slow() -> u32 {
    4096
}
fn default_temperature() -> f32 {
    0.3
}
fn default_watchdog_stall_ms() -> u64 {
    20_000
}
fn default_watchdog_check_ms() -> u64 {
    250
}
fn default_result_budget_chars() -> usize {
    12_000
}
fn default_sliding_window() -> usize {
    16
}
fn default_compaction_trigger() -> usize {
    24_000
}
fn default_compaction_keep() -> usize {
    6
}
fn default_tier0_inline_budget() -> usize {
    4096
}
fn default_tier0_index_budget() -> usize {
    3072
}
fn default_context_window_tokens() -> usize {
    32_768
}
fn default_high_watermark_ratio() -> f64 {
    0.75
}
fn default_low_watermark_ratio() -> f64 {
    0.35
}
fn default_sleep_fold_idle_secs() -> u64 {
    45
}
fn default_single_turn_inline_cap() -> usize {
    16_384
}
fn default_subagent_receipt_cap() -> usize {
    1536
}
fn default_compaction_fallback_mode() -> String {
    "structured_local".to_string()
}
fn default_max_context_error_compactions() -> usize {
    MAX_CONTEXT_ERROR_COMPACTIONS
}
fn default_retired_limit() -> usize {
    4096
}

impl HarnessConfig {
    pub fn compaction_config(&self) -> CompactionConfig {
        CompactionConfig {
            context_window_tokens: self.context_window_tokens,
            high_watermark_ratio: self.compaction_high_watermark_ratio,
            low_watermark_ratio: self.compaction_low_watermark_ratio,
            sleep_fold_idle_secs: self.sleep_fold_idle_secs,
            single_turn_inline_cap_bytes: self.single_turn_inline_cap_bytes,
            subagent_receipt_cap_bytes: self.subagent_receipt_cap_bytes,
            keep_recent_turns: self.compaction_keep_recent_turns,
            sliding_window_turns: self.sliding_window_turns,
            compaction_trigger_chars: self.compaction_trigger_chars,
            max_context_error_compactions: self.max_context_error_compactions,
            fallback_mode: self.compaction_fallback_mode.clone(),
        }
    }
}

fn is_context_window_exceeded_error(err: &str) -> bool {
    let low = err.to_ascii_lowercase();
    low.contains("context_length_exceeded")
        || low.contains("context window")
        || low.contains("maximum context length")
        || low.contains("contextwindowexceeded")
}

struct CachedZone0Prefix {
    coordinator_name: String,
    context_multihash: String,
    rendered: Arc<String>,
}
fn default_pending_ttl() -> u64 {
    30_000
}
fn default_retry_max() -> usize {
    2
}
fn default_retry_base() -> u64 {
    200
}

pub const DEFAULT_HARNESS_CONFIG_JSON: &str = include_str!("../../../read-data/harness-config.json");

impl Default for HarnessConfig {
    fn default() -> Self {
        serde_json::from_str::<HarnessConfig>(DEFAULT_HARNESS_CONFIG_JSON)
            .expect("embedded read-data/harness-config.json must parse")
    }
}

pub struct CoordinatorHarness {
    pub config: HarnessConfig,
    pub catalog: Arc<RwLock<ToolCatalog>>,
    pub memory: Arc<ConversationMemory>,
    pub wal: Arc<StepLogWal>,
    pub recall: Arc<ColdRecallIndex>,
    pub compaction_worker: Arc<CompactionWorker>,
    pub watchdog: Arc<TurnWatchdog>,
    pub race_guard: Arc<TurnRaceGuard>,
    pub trim_opts: TrimOptions,
    pub recovery_stats: WalRecoveryStats,
    context_mounts: RwLock<Option<Arc<ContextMountManager>>>,
    zone0_cache: RwLock<Option<CachedZone0Prefix>>,
    active_cancels: Mutex<std::collections::HashMap<String, TurnCancelToken>>,
    active_steers: Mutex<std::collections::HashMap<String, Arc<SteerQueue>>>,
}

impl CoordinatorHarness {
    pub fn new(config: HarnessConfig, wal_path: Option<std::path::PathBuf>) -> Self {
        Self::with_context_mounts(config, wal_path, None)
    }

    pub fn with_context_mounts(
        config: HarnessConfig,
        wal_path: Option<std::path::PathBuf>,
        context_mounts: Option<Arc<ContextMountManager>>,
    ) -> Self {
        let catalog = ToolCatalog::from_embedded_defaults(
            config.bm25.clone(),
            config.tier0_tool_ids.clone(),
        );
        let recall_path = wal_path
            .as_deref()
            .and_then(|p| p.parent())
            .map(|d| d.join("coordinator-recall.sqlite3"));
        let recall = Arc::new(
            ColdRecallIndex::open(recall_path)
                .or_else(|_| ColdRecallIndex::open(None))
                .expect("SQLite FTS5 ColdRecallIndex must initialize"),
        );

        let (wal_raw, checkpoint, recovery_stats) = StepLogWal::open_from_checkpoint(wal_path.clone(), 4096);
        let wal = Arc::new(wal_raw);

        let memory = Arc::new(ConversationMemory::with_options(
            config.sliding_window_turns,
            config.compaction_trigger_chars,
            config.compaction_keep_recent_turns,
            config.single_turn_inline_cap_bytes,
            config.subagent_receipt_cap_bytes,
            Some(Arc::clone(&recall)),
        ));

        // `<2 ms` WAL checkpoint restore: loads Zone 1 summary from `wal-checkpoint.json`
        // and replays ONLY tail events after `checkpoint.wal_seq` into Zone 2!
        let tail_events = wal.buffered_events();
        memory.restore_from_wal_checkpoint(checkpoint.as_ref(), &tail_events);

        let compaction_worker = Arc::new(CompactionWorker::start(
            Arc::clone(&memory),
            Arc::clone(&wal),
            Arc::clone(&recall),
            config.compaction_config(),
            None,
        ));

        let watchdog = TurnWatchdog::new(config.watchdog_stall_ms);
        let race_guard =
            TurnRaceGuard::new(config.retired_turn_limit, config.pending_cancel_ttl_ms);
        let spill_dir = wal_path
            .as_deref()
            .and_then(|p| p.parent())
            .map(|d| d.join("coordinator-spills"));
        let trim_opts = TrimOptions {
            budget_chars: config.result_budget_chars,
            spill_hint: config.spill_hint,
            spill_dir,
        };
        Self {
            config,
            catalog: Arc::new(RwLock::new(catalog)),
            memory,
            wal,
            recall,
            compaction_worker,
            watchdog: Arc::new(watchdog),
            race_guard: Arc::new(race_guard),
            trim_opts,
            recovery_stats,
            context_mounts: RwLock::new(context_mounts),
            zone0_cache: RwLock::new(None),
            active_cancels: Mutex::new(std::collections::HashMap::new()),
            active_steers: Mutex::new(std::collections::HashMap::new()),
        }
    }

    pub fn set_context_mounts(&self, mounts: Arc<ContextMountManager>) {
        if let Ok(mut g) = self.context_mounts.write() {
            *g = Some(mounts);
        }
        if let Ok(mut c) = self.zone0_cache.write() {
            *c = None;
        }
    }

    pub fn context_mounts(&self) -> Option<Arc<ContextMountManager>> {
        self.context_mounts
            .read()
            .ok()
            .and_then(|g| g.clone())
    }

    /// Hot-path read of Decide-Once `Arc<CompiledPrefix>` (0 disk reads on hot turns!).
    pub fn compiled_context_prefix(&self) -> Option<Arc<CompiledPrefix>> {
        self.context_mounts().map(|m| m.compiled_prefix())
    }

    /// Frozen Zone-0 `messages[0]` system prefix (`Arc<String>`), rebuilt ONLY when
    /// `CompiledPrefix::prefix_multihash` or `coordinator_name` changes (0 hot-path disk reads,
    /// 100% KV-cache byte identity across turns and keep-warm pings!).
    pub fn compiled_tier0_prefix(&self, coordinator_name: &str) -> Arc<String> {
        let compiled = self.compiled_context_prefix();
        let multihash = compiled
            .as_ref()
            .map(|p| p.prefix_multihash.as_str())
            .unwrap_or("");
        let clean_name = coordinator_name.trim();

        if let Ok(g) = self.zone0_cache.read() {
            if let Some(ref cached) = *g {
                if cached.coordinator_name == clean_name && cached.context_multihash == multihash {
                    return Arc::clone(&cached.rendered);
                }
            }
        }

        let mounted_block = compiled
            .as_ref()
            .map(|p| p.compiled_system_block.as_str())
            .unwrap_or("");
        let rendered = Arc::new(build_zone0_frozen_prefix(
            &self.config.static_system_prompt,
            clean_name,
            mounted_block,
        ));

        if let Ok(mut g) = self.zone0_cache.write() {
            *g = Some(CachedZone0Prefix {
                coordinator_name: clean_name.to_string(),
                context_multihash: multihash.to_string(),
                rendered: Arc::clone(&rendered),
            });
        }
        rendered
    }

    /// Assemble the 4-Zone KV-cache-safe prompt messages (`Zone 0` frozen prefix + `Zone 1`
    /// epoch-pinned summary + `Zone 2` verbatim active window + `Zone 3` trailing dynamic turn)
    /// and collect any `untrusted_context_file:*` taint sources from `CompiledPrefix`.
    /// Strictly non-blocking, zero disk reads, `<1 ms` even under compaction flood!
    pub fn assemble_prompt_messages(
        &self,
        coordinator_name: &str,
        speaker: Option<&VerifiedSpeaker>,
        workspace_snapshot: &str,
        user_text: &str,
        modality: &str,
    ) -> (Vec<ChatMessage>, Vec<String>, Arc<String>) {
        let compiled = self.compiled_context_prefix();
        let zone0_prefix = self.compiled_tier0_prefix(coordinator_name);
        let context_taints = compiled
            .as_ref()
            .map(|p| p.taint_sources.clone())
            .unwrap_or_default();

        let mut messages = vec![ChatMessage::system((*zone0_prefix).clone())];
        messages.extend(self.memory.history_messages());
        let trailing = build_trailing_user_message(speaker, workspace_snapshot, user_text);
        messages.push(ChatMessage::user(trailing, Some(modality.to_string())));
        (messages, context_taints, zone0_prefix)
    }

    pub fn cancel_turn(&self, turn_id: &str, reason: &str) -> bool {
        self.race_guard.retired.retire(turn_id);
        let token = self
            .active_cancels
            .lock()
            .ok()
            .and_then(|g| g.get(turn_id).cloned());
        if let Some(tok) = token {
            tok.cancel(reason);
            true
        } else {
            false
        }
    }

    pub fn cancel_all_turns(&self, reason: &str) -> usize {
        let tokens: Vec<(String, TurnCancelToken)> = self
            .active_cancels
            .lock()
            .ok()
            .map(|g| g.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
            .unwrap_or_default();
        for (tid, tok) in &tokens {
            self.race_guard.retired.retire(tid);
            tok.cancel(reason);
        }
        tokens.len()
    }

    pub fn steer_turn(&self, turn_id: &str, text: &str) -> bool {
        let q = self
            .active_steers
            .lock()
            .ok()
            .and_then(|g| g.get(turn_id).cloned());
        if let Some(queue) = q {
            queue.push(text);
            true
        } else {
            false
        }
    }

    /// Run one full multi-step Goose `StateMachine` turn synchronously, guaranteeing a terminal
    /// event (`turn.completed` | `turn.cancelled` | `turn.failed`) on EVERY exit path!
    #[allow(clippy::too_many_arguments)]
    pub fn run_turn(
        &self,
        req: TurnRequest,
        provider: &dyn LlmProvider,
        executor: &dyn ToolExecutor,
        policy_gate: &dyn ToolPolicyGate,
        observer: Option<Arc<dyn EventObserver>>,
        external_cancel: Option<TurnCancelToken>,
        on_stream_text: Option<Box<dyn FnMut(&str) + Send>>,
    ) -> TurnOutcome {
        let started = Instant::now();
        let turn_id = req.turn_id.clone();
        let thread_id = req.thread_id.clone();
        let cancel = external_cancel.unwrap_or_else(TurnCancelToken::new);
        let steer_queue = Arc::new(SteerQueue::new());

        // Register generation + active cancel/steer handles + watchdog
        let generation = self.race_guard.begin_generation(&thread_id, &turn_id);
        if let Ok(mut g) = self.active_cancels.lock() {
            g.insert(turn_id.clone(), cancel.clone());
        }
        if let Ok(mut g) = self.active_steers.lock() {
            g.insert(turn_id.clone(), Arc::clone(&steer_queue));
        }
        self.watchdog.watch(&turn_id, &thread_id);

        // Background activity watchdog thread for this turn (exits immediately when turn settles!)
        let wd_done = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let wd_done_bg = Arc::clone(&wd_done);
        let wd_ref = Arc::clone(&self.watchdog);
        let wd_cancel = cancel.clone();
        let wd_turn_id = turn_id.clone();
        let wd_check = Duration::from_millis(self.config.watchdog_check_ms.clamp(20, 1000));
        let wd_handle = thread::Builder::new()
            .name(format!("xdive-wd-{turn_id}"))
            .spawn(move || {
                while !wd_done_bg.load(std::sync::atomic::Ordering::Acquire) {
                    thread::sleep(wd_check);
                    if wd_done_bg.load(std::sync::atomic::Ordering::Acquire) {
                        break;
                    }
                    let stalled = wd_ref.sweep();
                    if stalled.iter().any(|s| s.turn_id == wd_turn_id) {
                        wd_cancel.cancel("watchdog_stall_timeout");
                        break;
                    }
                }
            })
            .ok();

        // RAII guard guarantees terminal WAL + observer event on EVERY exit path!
        let terminal_guard = TurnTerminalGuard::new(
            Arc::clone(&self.wal),
            observer.clone(),
            turn_id.clone(),
            req.session_id.clone(),
            req.coordinator_id.clone(),
            req.modality.clone(),
        );

        // Emit `turn.started`
        let req_ephemeral =
            req.ephemeral_silent || is_speculative_or_interjection_taint(&req.taint_sources);
        let _ = self.wal.emit(
            &turn_id,
            None,
            &req.session_id,
            &req.coordinator_id,
            "actor:coordinator",
            &req.modality,
            EVENT_TURN_STARTED,
            None,
            json!({
                "user_event_id": req.user_event_id,
                "prompt_preview": redact_before_truncate(&req.user_text, 160),
                "tier": "fast_front",
                "model": req.endpoint.model,
                "endpoint_id": req.endpoint.base_url,
                "cancellable": true,
                "label": "Thinking…",
                "ephemeral_silent": req_ephemeral,
            }),
            observer.as_deref(),
        );

        // Assemble 4-Zone KV-cache-safe prompt (0 hot-path disk reads, 0 synchronous compaction!)
        let (mut messages, context_taints, zone0_prefix) = self.assemble_prompt_messages(
            &req.coordinator_name,
            req.speaker.as_ref(),
            &req.workspace_snapshot,
            &req.user_text,
            &req.modality,
        );
        // Zone 3 multi-query BM25 recall across active `screen_facts` and `archived_turns`
        // (strictly appended inside the trailing dynamic user message so Zone 0/1 KV cache stays frozen!).
        if !req_ephemeral
            && req.user_text.trim().len() >= 12
            && (self.recall.screen_fact_count(true) > 0 || self.recall.count() > 0)
        {
            let recalled = self.recall.recall_multi_query(&req.user_text, 4);
            let zone3_block = format_zone3_recalled_context(&recalled);
            if !zone3_block.is_empty() {
                if let Some(last) = messages.last_mut() {
                    if last.role == "user" {
                        last.content = format!("{zone3_block}\n\n{}", last.content);
                    }
                }
            }
        }
        let turn_history_start_idx = messages.len().saturating_sub(1);

        // Merge `untrusted_context_file:*` taint from ContextMountManager into TurnRequest
        let mut effective_req = req;
        for taint in context_taints {
            if !effective_req.taint_sources.contains(&taint) {
                effective_req.taint_sources.push(taint);
            }
        }

        let mut hydrated_tools: HashSet<String> =
            effective_req.pre_hydrate_tools.iter().cloned().collect();
        // Auto-prehydrate any explicitly mentioned tool IDs in the user prompt
        {
            let cat = self.catalog.read().unwrap_or_else(|e| e.into_inner());
            for desc in cat.all_descriptors() {
                if desc.tier > 0 && effective_req.user_text.contains(&desc.id) {
                    hydrated_tools.insert(desc.id.clone());
                }
            }
        }

        let max_steps = effective_req
            .max_steps_override
            .unwrap_or(self.config.max_steps)
            .max(1);
        let max_tokens = effective_req
            .max_tokens_override
            .unwrap_or(self.config.max_tokens_fast);

        let mut ctx = TurnContext {
            req: effective_req.clone(),
            messages,
            hydrated_tools,
            pending_tool_calls: Vec::new(),
            receipts: Vec::new(),
            steps_taken: 0,
            max_steps,
            max_tokens,
            temperature: self.config.temperature,
            retry_max_attempts: self.config.retry_max_attempts,
            retry_base_delay_ms: self.config.retry_base_delay_ms,
            last_assistant_text: String::new(),
            ttft_ms: None,
            started,
            empty_retry_done: false,
            budget_nudge_sent: false,
            emergency_compactions_done: 0,
            max_context_error_compactions: self.config.max_context_error_compactions,
            turn_history_start_idx,
            pending_approval_decision_id: None,
            escalated: false,
        };

        let stream_cb_mutex = on_stream_text.map(Mutex::new);
        let context_mounts_arc = self.context_mounts();
        let services = HarnessServices {
            catalog: &self.catalog,
            memory: &self.memory,
            recall: &self.recall,
            compaction_worker: &self.compaction_worker,
            context_mounts: context_mounts_arc,
            zone0_prefix,
            provider,
            executor,
            policy_gate,
            wal: &self.wal,
            watchdog: &self.watchdog,
            race_guard: &self.race_guard,
            steer_queue: &steer_queue,
            trim_opts: &self.trim_opts,
            observer: observer.as_deref(),
            generation,
            on_stream_text: stream_cb_mutex.as_ref(),
        };

        // Goose `oi-kit` re-entrant ordered operation pipeline
        let ops: Vec<Box<dyn StepOperation>> = vec![
            Box::new(SteerOperation),
            Box::new(MaxStepsOperation),
            Box::new(ToolExecutionOperation),
            Box::new(InferenceOperation),
        ];

        let mut final_status;
        let mut run_error: Option<String> = None;

        'machine: loop {
            if services.is_superseded(&thread_id, &cancel) {
                final_status = RunStatus::Cancelled;
                break 'machine;
            }
            let mut applied_any = false;
            for op in &ops {
                match op.run(&mut ctx, &services, &cancel) {
                    Ok(None) => continue,
                    Ok(Some(status)) => {
                        applied_any = true;
                        match status {
                            RunStatus::Continuing => break,
                            RunStatus::Yielded
                            | RunStatus::Cancelled
                            | RunStatus::AwaitingApproval => {
                                final_status = status;
                                break 'machine;
                            }
                        }
                    }
                    Err(err) => {
                        run_error = Some(err);
                        final_status = RunStatus::Yielded;
                        break 'machine;
                    }
                }
            }
            if !applied_any {
                final_status = RunStatus::Yielded;
                break 'machine;
            }
        }

        // Goose `finalize_cancellation`: inject synthetic interrupted_tool_responses if cancelled
        if final_status == RunStatus::Cancelled || cancel.is_cancelled() {
            for op in &ops {
                op.finalize_cancellation(&mut ctx, &services);
            }
            final_status = RunStatus::Cancelled;
        }

        // Clean up watchdog & active registries BEFORE settling terminal event
        wd_done.store(true, std::sync::atomic::Ordering::Release);
        self.watchdog.settle(&turn_id);
        if let Some(h) = wd_handle {
            let _ = h.join();
        }
        if let Ok(mut g) = self.active_cancels.lock() {
            g.remove(&turn_id);
        }
        if let Ok(mut g) = self.active_steers.lock() {
            g.remove(&turn_id);
        }
        let _ = self.race_guard.generations.complete(&thread_id, &turn_id);

        let total_ms = started.elapsed().as_millis() as u64;
        let verified_ok = ctx.verified_ok_count();

        if let Some(err) = run_error {
            let _ = terminal_guard.settle_failed("provider_error", &err, true);
            return TurnOutcome {
                turn_id,
                status: RunStatus::Yielded,
                final_text: format!("Coordinator model call failed ({err})."),
                ttft_ms: ctx.ttft_ms,
                total_ms,
                steps_taken: ctx.steps_taken,
                receipts: ctx.receipts,
                verified_ok_tool_count: verified_ok,
                pending_approval_decision_id: None,
                cancelled_reason: None,
                error: Some(err),
            };
        }

        if final_status == RunStatus::Cancelled {
            let reason = cancel
                .reason()
                .unwrap_or_else(|| "user_stop".to_string());
            self.race_guard.retired.retire(&turn_id);
            let aborted_tools: Vec<String> = ctx
                .receipts
                .iter()
                .filter(|r| !r.ok)
                .map(|r| r.tool_name.clone())
                .collect();
            let _ = terminal_guard.settle_cancelled(json!({
                "cancelled_by": reason,
                "partial_text": if ctx.last_assistant_text.is_empty() {
                    Value::Null
                } else {
                    Value::String(ctx.last_assistant_text.clone())
                },
                "elapsed_ms": total_ms,
                "aborted_tools": aborted_tools,
            }));
            return TurnOutcome {
                turn_id,
                status: RunStatus::Cancelled,
                final_text: ctx.last_assistant_text,
                ttft_ms: ctx.ttft_ms,
                total_ms,
                steps_taken: ctx.steps_taken,
                receipts: ctx.receipts,
                verified_ok_tool_count: verified_ok,
                pending_approval_decision_id: None,
                cancelled_reason: Some(reason),
                error: None,
            };
        }

        // Anti-hallucination final text check: if all executed tools failed and model still
        // returned empty, emit a truthful failure summary rather than a fake success!
        // For speculative / AI interjection probes, keep empty output empty so callers drop
        // silent/ceiling probes cleanly instead of speaking "Ready." or "Done: ...".
        let final_text = if ctx.last_assistant_text.trim().is_empty() {
            if is_speculative_or_interjection_taint(&effective_req.taint_sources) {
                String::new()
            } else if !ctx.receipts.is_empty() && verified_ok == 0 {
                let errs: Vec<String> = ctx.receipts.iter().map(|r| r.summary.clone()).collect();
                format!("Could not complete the action: {}", errs.join("; "))
            } else if verified_ok > 0 {
                let oks: Vec<String> = ctx
                    .receipts
                    .iter()
                    .filter(|r| r.ok)
                    .map(|r| r.summary.clone())
                    .collect();
                format!("Done: {}", oks.join("; "))
            } else {
                "Ready.".to_string()
            }
        } else {
            ctx.last_assistant_text.clone()
        };

        // Preserve real `assistant.tool_calls` + `role:"tool"` exchanges verbatim in Zone 2
        // while NEVER persisting base64 screenshot payloads into Zone 2 memory!
        let tool_exchange: Vec<ChatMessage> = ctx
            .messages
            .iter()
            .skip(ctx.turn_history_start_idx + 1)
            .filter(|m| (m.role == "assistant" && !m.tool_calls.is_empty()) || m.role == "tool")
            .map(|m| {
                let mut clean = m.clone();
                clean.images.clear();
                clean
            })
            .collect();

        // Record into unified voice + typed shared memory (oversized single turns spill at ingest!)
        let tool_summaries: Vec<String> = ctx
            .receipts
            .iter()
            .filter(|r| r.ok)
            .map(|r| format!("{} ({})", r.tool_name, r.summary))
            .collect();

        let is_ephemeral = effective_req.ephemeral_silent
            || is_speculative_or_interjection_taint(&effective_req.taint_sources);
        let completed_ev = terminal_guard.settle_completed(json!({
            "final_text": final_text,
            "reply_event_id": format!("reply:{turn_id}"),
            "ttft_ms": ctx.ttft_ms.unwrap_or(total_ms),
            "total_ms": total_ms,
            "steps_count": ctx.steps_taken,
            "tool_calls_count": ctx.receipts.len(),
            "verified_ok_tool_count": verified_ok,
            "model": effective_req.endpoint.model,
            "tier": if ctx.escalated { "slow_back" } else { "fast_front" },
            "awaiting_approval": final_status == RunStatus::AwaitingApproval,
            "decision_id": ctx.pending_approval_decision_id,
            "spoken": false,
            "ephemeral_silent": is_ephemeral,
            "completed_at_ms": now_epoch_ms(),
        }));
        let completed_seq = completed_ev
            .as_ref()
            .map(|e| e.seq)
            .unwrap_or_else(|| self.wal.current_max_seq());

        if !is_ephemeral {
            self.memory.record_turn_detailed(
                &effective_req.session_id,
                completed_seq,
                &effective_req.modality,
                effective_req.speaker.clone(),
                &effective_req.user_text,
                &final_text,
                tool_summaries,
                tool_exchange,
            );

            // Strictly NON-BLOCKING `try_send` watermark notification to background CompactionWorker!
            self.compaction_worker.notify_if_over_watermark();
        }

        TurnOutcome {
            turn_id,
            status: final_status,
            final_text,
            ttft_ms: ctx.ttft_ms,
            total_ms,
            steps_taken: ctx.steps_taken,
            receipts: ctx.receipts,
            verified_ok_tool_count: verified_ok,
            pending_approval_decision_id: ctx.pending_approval_decision_id,
            cancelled_reason: None,
            error: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::llm::ChatResponse;
    use crate::policy::ConfigurableTestGate;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct ScriptedProvider {
        responses: Mutex<VecDeque<ChatResponse>>,
    }

    impl ScriptedProvider {
        fn new(responses: Vec<ChatResponse>) -> Self {
            Self {
                responses: Mutex::new(responses.into()),
            }
        }
    }

    impl LlmProvider for ScriptedProvider {
        fn stream_chat(
            &self,
            _req: &ChatRequest,
            _cancel: &TurnCancelToken,
            on_delta: &mut dyn FnMut(&str),
        ) -> Result<ChatResponse, String> {
            let resp = self
                .responses
                .lock()
                .unwrap()
                .pop_front()
                .unwrap_or(ChatResponse {
                    content: "SKIP".to_string(),
                    ttft_ms: Some(1),
                    ..Default::default()
                });
            if !resp.content.is_empty() {
                on_delta(&resp.content);
            }
            Ok(resp)
        }
    }

    struct CountingExecutor {
        calls: Mutex<Vec<String>>,
        exec_count: AtomicUsize,
    }

    impl CountingExecutor {
        fn new() -> Self {
            Self {
                calls: Mutex::new(Vec::new()),
                exec_count: AtomicUsize::new(0),
            }
        }
    }

    impl ToolExecutor for CountingExecutor {
        fn execute(&self, input: &ToolExecutionInput) -> Result<Value, String> {
            self.exec_count.fetch_add(1, Ordering::AcqRel);
            self.calls.lock().unwrap().push(input.tool_name.clone());
            Ok(json!({ "ok": true, "tool": input.tool_name }))
        }
    }

    fn test_req(turn_id: &str, taint_sources: Vec<String>, ephemeral_silent: bool) -> TurnRequest {
        TurnRequest {
            turn_id: turn_id.to_string(),
            session_id: "sess:taint-test".to_string(),
            thread_id: "thread:taint-test".to_string(),
            user_event_id: format!("ev:{turn_id}"),
            user_text: "speculative user clause".to_string(),
            modality: "voice".to_string(),
            coordinator_id: "coordinator:local".to_string(),
            coordinator_name: "Coordinator".to_string(),
            workspace_snapshot: String::new(),
            speaker: Some(VerifiedSpeaker {
                display_name: "Jibran".to_string(),
                actor_id: Some("person:jibran".to_string()),
                verified_voice_signature: true,
                similarity: Some(0.95),
            }),
            taint_sources,
            availability_state: Some("open".to_string()),
            endpoint: EndpointSpec {
                base_url: "http://127.0.0.1:8181/v1".to_string(),
                model: "mock".to_string(),
                api_key: None,
                supports_native_tools: true,
                disable_thinking_on_loopback: true,
            },
            max_steps_override: Some(4),
            max_tokens_override: Some(128),
            pre_hydrate_tools: Vec::new(),
            ephemeral_silent,
        }
    }

    #[test]
    fn speculative_readonly_filter_denies_mutating_and_allows_readonly() {
        for bad in [
            ("act", "act", true),
            ("act", "act", false),
            ("screen__act", "act", true),
            ("shell", "exec_shell", true),
            ("shell", "run", false),
            ("delete", "delete", true),
            ("delete", "delete", false),
            ("click", "click", false),
            ("open", "open", false),
            ("xdive_say", "speak", false),
            ("unknown_tool", "invoke", false),
        ] {
            assert!(
                !is_strictly_readonly_for_speculative(bad.0, bad.1, bad.2),
                "expected {:?} to be hard-denied under speculative taint",
                bad
            );
        }

        for ok in [
            ("screen__check", "check", false),
            ("screen__read", "read_only", false),
            ("list_decisions", "list", false),
            ("inspect_teammates", "inspect", false),
            ("actor__list", "read_only", false),
            ("decision__list", "read_only", false),
            ("voice__list_stack", "list", false),
            ("screen__observe", "read_only", false),
        ] {
            assert!(
                is_strictly_readonly_for_speculative(ok.0, ok.1, ok.2),
                "expected {:?} to be allowed under speculative taint",
                ok
            );
        }
    }

    #[test]
    fn speculative_taint_hard_denies_mutating_tools_and_keeps_memory_clean() {
        let harness = CoordinatorHarness::new(HarnessConfig::default(), None);
        let provider = ScriptedProvider::new(vec![
            ChatResponse {
                tool_calls: vec![
                    ChatToolCall {
                        id: "tc_bad".to_string(),
                        name: "screen__act".to_string(),
                        arguments: r#"{"lines":["click 10 10"]}"#.to_string(),
                    },
                    ChatToolCall {
                        id: "tc_ok_1".to_string(),
                        name: "actor__list".to_string(),
                        arguments: "{}".to_string(),
                    },
                    ChatToolCall {
                        id: "tc_ok_2".to_string(),
                        name: "decision__list".to_string(),
                        arguments: "{}".to_string(),
                    },
                ],
                ttft_ms: Some(1),
                ..Default::default()
            },
            ChatResponse {
                content: "SKIP".to_string(),
                ttft_ms: Some(1),
                ..Default::default()
            },
        ]);
        let executor = CountingExecutor::new();
        let allow_all_gate = ConfigurableTestGate::allow_all();

        let outcome = harness.run_turn(
            test_req(
                "turn:spec-1",
                vec!["speculative_early_clause".to_string()],
                false,
            ),
            &provider,
            &executor,
            &allow_all_gate,
            None,
            None,
            None,
        );

        let bad_receipt = outcome
            .receipts
            .iter()
            .find(|r| r.tool_name == "screen__act")
            .expect("screen__act receipt must exist");
        assert!(!bad_receipt.ok);
        assert_eq!(bad_receipt.denied_by.as_deref(), Some("action_gate"));

        let ok_actor = outcome
            .receipts
            .iter()
            .find(|r| r.tool_name == "actor__list")
            .expect("actor__list receipt must exist");
        assert!(ok_actor.ok);

        let ok_dec = outcome
            .receipts
            .iter()
            .find(|r| r.tool_name == "decision__list")
            .expect("decision__list receipt must exist");
        assert!(ok_dec.ok);

        let executed = executor.calls.lock().unwrap().clone();
        assert!(!executed.contains(&"screen__act".to_string()));
        assert!(executed.contains(&"actor__list".to_string()));
        assert!(executed.contains(&"decision__list".to_string()));

        // Speculative taint must NOT pollute shared conversation memory!
        assert_eq!(harness.memory.turn_count(), 0);
        assert_eq!(harness.memory.total_ui_turn_count(), 0);
    }

    #[test]
    fn ephemeral_silent_flag_skips_memory_even_without_taint() {
        let harness = CoordinatorHarness::new(HarnessConfig::default(), None);
        let provider = ScriptedProvider::new(vec![
            ChatResponse {
                content: "SKIP".to_string(),
                ttft_ms: Some(1),
                ..Default::default()
            },
            ChatResponse {
                content: "Real answer.".to_string(),
                ttft_ms: Some(1),
                ..Default::default()
            },
        ]);
        let executor = CountingExecutor::new();
        let gate = ConfigurableTestGate::allow_all();

        let _ = harness.run_turn(
            test_req("turn:eph-1", Vec::new(), true),
            &provider,
            &executor,
            &gate,
            None,
            None,
            None,
        );
        assert_eq!(harness.memory.turn_count(), 0);

        let _ = harness.run_turn(
            test_req("turn:real-1", Vec::new(), false),
            &provider,
            &executor,
            &gate,
            None,
            None,
            None,
        );
        assert_eq!(harness.memory.turn_count(), 1);
    }

    #[test]
    fn ai_interjection_check_taint_denies_mutating_and_skips_memory() {
        let harness = CoordinatorHarness::new(HarnessConfig::default(), None);
        let provider = ScriptedProvider::new(vec![
            ChatResponse {
                tool_calls: vec![ChatToolCall {
                    id: "tc_mut".to_string(),
                    name: "decision__respond".to_string(),
                    arguments: r#"{"decision_id":"d1","choice_id":"approve"}"#.to_string(),
                }],
                ttft_ms: Some(1),
                ..Default::default()
            },
            ChatResponse {
                content: "SKIP".to_string(),
                ttft_ms: Some(1),
                ..Default::default()
            },
        ]);
        let executor = CountingExecutor::new();
        let gate = ConfigurableTestGate::allow_all();

        let outcome = harness.run_turn(
            test_req(
                "turn:int-1",
                vec!["ai_interjection_check".to_string()],
                true,
            ),
            &provider,
            &executor,
            &gate,
            None,
            None,
            None,
        );
        assert_eq!(outcome.receipts.len(), 1);
        assert!(!outcome.receipts[0].ok);
        assert_eq!(outcome.receipts[0].denied_by.as_deref(), Some("action_gate"));
        assert_eq!(executor.exec_count.load(Ordering::Acquire), 0);
        assert_eq!(harness.memory.turn_count(), 0);
    }

    #[test]
    fn ai_interjection_max_steps_ceiling_returns_empty_not_garbage() {
        let harness = CoordinatorHarness::new(HarnessConfig::default(), None);
        let provider = ScriptedProvider::new(vec![ChatResponse {
            tool_calls: vec![ChatToolCall {
                id: "tc_obs".to_string(),
                name: "actor__list".to_string(),
                arguments: "{}".to_string(),
            }],
            ttft_ms: Some(1),
            ..Default::default()
        }]);
        let executor = CountingExecutor::new();
        let gate = ConfigurableTestGate::allow_all();

        let mut req = test_req(
            "turn:int-cap-1",
            vec!["ai_interjection_check".to_string()],
            true,
        );
        req.max_steps_override = Some(1);

        let outcome = harness.run_turn(req, &provider, &executor, &gate, None, None, None);
        assert_eq!(
            outcome.final_text.trim(),
            "",
            "interjection probe hitting max_steps=1 must stay empty, never emit ceiling text"
        );
        assert_eq!(harness.memory.turn_count(), 0);
    }

    #[test]
    fn zone3_and_context_recall_surface_screen_facts_without_mutating_zone0() {
        let harness = CoordinatorHarness::new(HarnessConfig::default(), None);
        let zone0_before = (*harness.compiled_tier0_prefix("xdive")).clone();

        let _ = harness
            .recall
            .record_screen_fact(&crate::compaction::ScreenFactInput::new(
                "sess:s1",
                "Xcode",
                "Build Settings",
                "macOS deployment target is 14.5 with Swift 6 strict concurrency.",
                "hash-xcode-145",
                1_700_000_000_000,
                42,
            ))
            .unwrap();

        let captured_prompts: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        struct CapturingProvider(Arc<Mutex<Vec<String>>>, Mutex<VecDeque<ChatResponse>>);
        impl LlmProvider for CapturingProvider {
            fn stream_chat(
                &self,
                req: &ChatRequest,
                _cancel: &TurnCancelToken,
                _on_delta: &mut dyn FnMut(&str),
            ) -> Result<ChatResponse, String> {
                let dump = req
                    .messages
                    .iter()
                    .map(|m| format!("[{}]{}", m.role, m.content))
                    .collect::<Vec<_>>()
                    .join("\n---\n");
                self.0.lock().unwrap().push(dump);
                self.1
                    .lock()
                    .unwrap()
                    .pop_front()
                    .ok_or_else(|| "no scripted response".to_string())
            }
        }

        let provider = CapturingProvider(
            Arc::clone(&captured_prompts),
            Mutex::new(
                vec![
                    ChatResponse {
                        tool_calls: vec![ChatToolCall {
                            id: "tc_rec_sf".to_string(),
                            name: "context__recall".to_string(),
                            arguments: r#"{"query":"Xcode deployment target"}"#.to_string(),
                        }],
                        ttft_ms: Some(1),
                        ..Default::default()
                    },
                    ChatResponse {
                        content: "It is macOS 14.5.".to_string(),
                        ttft_ms: Some(1),
                        ..Default::default()
                    },
                ]
                .into(),
            ),
        );
        let executor = CountingExecutor::new();
        let gate = ConfigurableTestGate::allow_all();
        let mut req = test_req("turn:sf-1", Vec::new(), false);
        req.user_text = "What macOS deployment target was in Xcode?".to_string();

        let outcome = harness.run_turn(req, &provider, &executor, &gate, None, None, None);
        assert_eq!(outcome.receipts.len(), 1);
        assert_eq!(outcome.receipts[0].tool_name, "context__recall");
        assert!(outcome.receipts[0].output["count"].as_u64().unwrap_or(0) >= 1);
        assert!(
            outcome.receipts[0].output["screen_fact_hits"]
                .as_array()
                .map(|a| !a.is_empty())
                .unwrap_or(false),
            "context__recall must return matching screen_facts via recall_multi_query"
        );
        let zone0_after = (*harness.compiled_tier0_prefix("xdive")).clone();
        assert_eq!(zone0_before, zone0_after, "Zone 0 must stay byte-identical");
        let first_prompt = captured_prompts.lock().unwrap()[0].clone();
        assert!(
            first_prompt.contains("<recalled_memory_context zone=\"3\""),
            "Zone 3 must include recalled screen fact context"
        );
        assert!(first_prompt.contains("14.5"));
    }
}
