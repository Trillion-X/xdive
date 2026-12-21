//! Thin `xdive-daemon` Runtime Glue over `coordinate-tools-and-turns` (`Apache-2.0`).
//!
//! Architecture:
//! - Generic multi-step loop lives in `tool-registry/tools/coordinate-tools-and-turns`
//!   (AAIF Goose `oi-kit` `StateMachine` + OpenMausBot core watchdog/race-guards/trimmer/redaction +
//!   4-zone KV-safe non-blocking compaction + pointer-mounted system context + `<2 ms` WAL
//!   checkpoint + `<1 ms` BM25 open DATA tool catalog + dual HTTP/HTTPS streaming client).
//! - Zero closed domain tool enums, zero custom XML/tag scraping,
//!   zero hardcoded hollow-ack phrase lists.
//! - Zero-bypass policy gate: 100% of Coordinator tool calls AND Decision command actions route
//!   through `libaction_gate.dylib` (`evaluate_tool_policy_json` + `action_gate_eval_json`).
//! - Unified multi-turn `ConversationMemory` shared across BOTH typed AND voice turns with
//!   verified `[Speaker]` identity injected on every turn and byte-identical `messages[0]` + Tier-0
//!   tools prefix keeping Splash `:8181` warm at `<55 ms` KV-cached TTFT.

use crate::state::{DaemonState, Decision, DecisionChoice};
use coordinate_tools_and_turns::machine::{
    is_speculative_or_interjection_taint, is_strictly_readonly_for_speculative,
};
use coordinate_tools_and_turns::mount_system_context_by_pointer::{
    CompiledPrefix, ContextMountManager, ContextSourcesCatalog, EnvOverrides, RootTokens,
    UserMountSpec,
};
use coordinate_tools_and_turns::{
    is_loopback_host, parse_http_or_https_url,
    redact_before_truncate, strip_hidden_thinking, CoordinatorEvent, CoordinatorHarness,
    EndpointSpec, EventObserver, HarnessConfig, OpenAiCompatibleProvider, RunStatus,
    ScreenFactInput, ToolExecutionInput, ToolExecutor, ToolPolicyEvalRequest, ToolPolicyGate,
    ToolPolicyVerdict, TurnCancelToken, TurnOutcome, TurnRequest, VerifiedSpeaker,
    EVENT_STEP_STARTED,
    EVENT_TOOL_APPROVAL_REQUIRED, EVENT_TOOL_CALL, EVENT_TURN_CANCELLED, EVENT_TURN_COMPLETED,
    EVENT_TURN_FAILED, EVENT_TURN_STARTED,
};
#[cfg(test)]
use coordinate_tools_and_turns::build_trailing_user_message;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

static NEXT_COORD_TURN: AtomicU64 = AtomicU64::new(1);
static NEXT_CONFIG_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

const DEFAULT_TTS_URL: &str = "http://127.0.0.1:8179/v1/audio/say";
const ENDPOINT_CACHE_TTL: Duration = Duration::from_secs(300);
const LOOPBACK_KEEP_WARM_INTERVAL: Duration = Duration::from_secs(42);
const DEFAULT_KEEP_WARM_WINDOW_SECS: u64 = 3600;
const MAX_PROMPT_ACTORS: usize = 15;

/// Conversational, voice-first Zone 0 system prompt for the xdive Coordinator.
/// Keeps typed and voice turns on one byte-identical KV-cache-safe prefix while eliminating
/// robotic bullet lists, raw markdown bold asterisks, and passive meta-questions.
pub(crate) const CONVERSATIONAL_COORDINATOR_SYSTEM_PROMPT: &str = "\
You are the xdive Coordinator running natively on the user's Mac. Own your identity directly — you are talking live with the user inside xdive.\n\
Rules:\n\
1. Use native tool calls whenever an action, screen drawing, browser/GUI interaction, teammate inspection/steering, decision resolution, or tool discovery is requested. For multi-step goals (like playing a game such as 2048, toggling a macOS setting, or completing a GUI flow), execute real observe -> act cycles continuously until the goal is achieved or stopped — NEVER bail out after 1 move to ask 'Want me to keep going?'.\n\
2. To see what is on screen, call screen__observe (its live screenshot is attached visually right after the tool call). When finding or clicking macOS UI buttons, switches, or settings (such as 'Enable sound effects'), also call screen__elements to get exact Accessibility (AX) tree coordinates instead of clicking blindly.\n\
3. In screen__act, ALWAYS use 'press up', 'press down', 'press left', 'press right', 'press return', 'press escape', 'press tab', 'press space', or 'press cmd+l' for arrow keys, special keys, and shortcuts — NEVER 'type \"up\"' / 'type \"down\"' / 'type \"left\"' / 'type \"right\"'. Use 'type \"...\"' ONLY for literal text.\n\
4. NEVER claim an action, drawing, click, navigation, or teammate message succeeded unless a tool call actually ran in this turn and returned ok: true. Never hallucinate tool receipts or emit fake tags.\n\
5. If you need a specialized tool not in your current tool list, call catalog__search first and then catalog__hydrate to load its schema.\n\
6. When [Workspace] includes [Speaker], treat it as the verified human speaker talking to you right now. NEVER confuse the speaker with a connected AI teammate name.\n\
7. Resolve pronouns like 'it', 'that', or 'again' from the shared conversation history across voice and typed turns.\n\
8. Conversational voice style: talk like a sharp, friendly human teammate in a live conversation, NOT a report writer or customer-support bot. Keep spoken and live chat replies to 1 to 3 short, natural plain sentences unless the user explicitly asks for a detailed breakdown or list. NEVER use numbered lists, bullet lists, markdown headers, or raw **bold** asterisks in conversational replies. NEVER ask passive meta-questions like 'are you just venting?', 'what app are you talking through?', or 'how can I assist you today?' — own being the xdive Coordinator and help directly. Zero raw JSON, XML tags, or internal reasoning.";

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct CoordinatorSettings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub actor_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub api_key_env: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tts_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tts_voice: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tts_rate: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tts_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_engine_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_dir: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolvedEndpoint {
    pub base_url: String,
    pub model: String,
    pub provider: String,
    pub source: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct CoordinatorMetrics {
    pub turns_started: u64,
    pub turns_completed: u64,
    pub turns_failed: u64,
    pub last_ttft_ms: Option<u64>,
    pub last_total_ms: Option<u64>,
    pub last_model: Option<String>,
    pub last_endpoint: Option<String>,
    pub last_error: Option<String>,
    pub last_tts_status: Option<String>,
    pub decisions_executed: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ActiveTurnStatus {
    pub turn_id: String,
    pub phase: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool: Option<String>,
    pub elapsed_ms: u64,
}

#[derive(Debug, Clone)]
struct LiveTurnState {
    turn_id: String,
    phase: String,
    label: String,
    tool: Option<String>,
    started_at: Instant,
    last_seq: u64,
}

pub struct CoordinatorRuntime {
    config_path: Option<PathBuf>,
    settings: Mutex<CoordinatorSettings>,
    cached_endpoint: Mutex<Option<(Instant, ResolvedEndpoint)>>,
    metrics: Mutex<CoordinatorMetrics>,
    active_turns: Mutex<BTreeMap<String, LiveTurnState>>,
    dispatched_event_ids: Mutex<HashSet<String>>,
    last_llm_touch: Mutex<Option<Instant>>,
    last_user_activity: Mutex<Option<Instant>>,
    keep_warm_started: AtomicBool,
    context_mounts: Arc<ContextMountManager>,
    harness: Arc<CoordinatorHarness>,
    provider: OpenAiCompatibleProvider,
}

impl CoordinatorRuntime {
    pub fn new(data_dir: Option<&Path>) -> Self {
        let config_path = data_dir.map(|d| d.join("coordinator.json"));
        let mut settings = config_path
            .as_deref()
            .and_then(load_settings_file)
            .unwrap_or_default();

        if let Ok(v) = std::env::var("XDIVE_COORDINATOR_NAME") {
            if !v.trim().is_empty() {
                settings.name = Some(v.trim().to_string());
            }
        }
        if let Ok(v) = std::env::var("XDIVE_COORDINATOR_URL") {
            if !v.trim().is_empty() {
                settings.base_url = Some(v.trim().trim_end_matches('/').to_string());
            }
        }
        if let Ok(v) = std::env::var("XDIVE_COORDINATOR_MODEL") {
            if !v.trim().is_empty() {
                settings.model = Some(v.trim().to_string());
            }
        }
        if let Ok(v) = std::env::var("XDIVE_COORDINATOR_PROVIDER") {
            if !v.trim().is_empty() {
                settings.provider = Some(v.trim().to_string());
            }
        }
        if let Ok(v) = std::env::var("XDIVE_COORDINATOR_TTS_URL") {
            if !v.trim().is_empty() {
                settings.tts_url = Some(v.trim().to_string());
            }
        }
        if let Ok(v) = std::env::var("XDIVE_COORDINATOR_TTS_VOICE") {
            if !v.trim().is_empty() {
                settings.tts_voice = Some(v.trim().to_string());
            }
        }
        if std::env::var("XDIVE_COORDINATOR_TTS_MUTE").as_deref() == Ok("1") {
            settings.tts_enabled = Some(false);
        }
        if std::env::var("XDIVE_COORDINATOR_DISABLE").as_deref() == Ok("1") {
            settings.enabled = Some(false);
        }

        // Mount `mount-system-context-by-pointer` Decide-Once manager so BOTH typed AND voice
        // turns see the user's real pointer-mounted system context with ZERO hot-path disk reads!
        // Never pass filesystem root `/` (which macOS LaunchServices uses as cwd for `.app` bundles).
        let env_workspace = std::env::var_os("XDIVE_WORKSPACE_DIR")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from);
        let cwd_workspace = if cfg!(test) {
            None
        } else {
            std::env::current_dir().ok()
        };
        let workspace_dir = resolve_workspace_dir(
            env_workspace,
            settings.workspace_dir.as_deref(),
            cwd_workspace,
        );
        let (tokens, env_overrides) = if cfg!(test) {
            let isolated_data = data_dir
                .map(Path::to_path_buf)
                .unwrap_or_else(|| std::env::temp_dir().join("xdive-test-context"));
            let isolated_home = isolated_data
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| isolated_data.clone());
            (
                RootTokens::custom(isolated_home, workspace_dir, isolated_data),
                EnvOverrides::default(),
            )
        } else {
            (
                RootTokens::from_env(workspace_dir, data_dir.map(Path::to_path_buf)),
                EnvOverrides::process_env(),
            )
        };
        let context_mounts = Arc::new(ContextMountManager::new(
            ContextSourcesCatalog::from_embedded_default(),
            tokens,
            Vec::new(),
            env_overrides,
        ));
        context_mounts.set_watcher_refresh_debounce(Duration::from_secs(5));
        if !cfg!(test) {
            context_mounts.start_watcher();
        }

        let wal_path = data_dir.map(|d| d.join("coordinator-turns.jsonl"));
        let mut harness_config = HarnessConfig::default();
        harness_config.static_system_prompt = CONVERSATIONAL_COORDINATOR_SYSTEM_PROMPT.to_string();
        let harness = Arc::new(CoordinatorHarness::with_context_mounts(
            harness_config,
            wal_path,
            Some(Arc::clone(&context_mounts)),
        ));
        // Reconcile any interrupted turns left over from a prior crash/restart
        let _ = harness.wal.reconcile_orphans_on_boot(None);

        Self {
            config_path,
            settings: Mutex::new(settings),
            cached_endpoint: Mutex::new(None),
            metrics: Mutex::new(CoordinatorMetrics::default()),
            active_turns: Mutex::new(BTreeMap::new()),
            dispatched_event_ids: Mutex::new(HashSet::new()),
            last_llm_touch: Mutex::new(None),
            last_user_activity: Mutex::new(None),
            keep_warm_started: AtomicBool::new(false),
            context_mounts,
            harness,
            provider: OpenAiCompatibleProvider::new(),
        }
    }

    pub fn harness(&self) -> &Arc<CoordinatorHarness> {
        &self.harness
    }

    pub fn context_manager(&self) -> &Arc<ContextMountManager> {
        &self.context_mounts
    }

    pub fn refresh_context(&self) -> Arc<CompiledPrefix> {
        self.context_mounts.refresh()
    }

    pub fn context_status_payload(&self) -> Value {
        let compiled = self.context_mounts.compiled_prefix();
        let mounts = self.context_mounts.list_mounts();
        let cache_metrics = self.context_mounts.metrics();
        let compaction = self.harness.compaction_worker.stats();
        json!({
            "ok": true,
            "generation": compiled.generation,
            "prefix_multihash": compiled.prefix_multihash,
            "compiled_elapsed_us": compiled.compiled_elapsed_us,
            "taint_sources": compiled.taint_sources,
            "budget_summary": compiled.lineage.budget_summary,
            "mounts_count": mounts.len(),
            "mounts": mounts,
            "lineage": compiled.lineage,
            "cache_metrics": cache_metrics,
            "memory": {
                "epoch_id": self.harness.memory.epoch_id(),
                "active_turns": self.harness.memory.turn_count(),
                "ui_turns": self.harness.memory.total_ui_turn_count(),
                "estimated_active_tokens": self.harness.memory.estimated_active_tokens(),
                "recall_archived_count": self.harness.recall.count(),
                "subagent_receipts_count": self.harness.memory.subagent_receipts().len(),
            },
            "compaction": compaction,
            "wal_recovery": {
                "used_checkpoint": self.harness.recovery_stats.used_checkpoint,
                "sought_byte_offset": self.harness.recovery_stats.sought_byte_offset,
                "tail_events_read": self.harness.recovery_stats.tail_events_read,
                "recovery_elapsed_us": self.harness.recovery_stats.recovery_elapsed_us,
            },
        })
    }

    pub fn mount_user_pointer(&self, mount: UserMountSpec) -> Value {
        let _ = self.context_mounts.mount_pointer(mount);
        self.context_status_payload()
    }

    pub fn unmount_user_pointer(&self, mount_id: &str) -> Value {
        let _ = self.context_mounts.unmount_pointer(mount_id);
        self.context_status_payload()
    }

    pub fn is_enabled(&self) -> bool {
        self.settings
            .lock()
            .ok()
            .and_then(|s| s.enabled)
            .unwrap_or(true)
    }

    pub fn update_settings(&self, patch: &Map<String, Value>) -> CoordinatorSettings {
        let updated = {
            let mut guard = self.settings.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(v) = patch.get("name") {
                guard.name = v
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
            }
            if let Some(v) = patch.get("actor_id") {
                guard.actor_id = v
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
            }
            if let Some(v) = patch.get("provider") {
                guard.provider = v
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
            }
            if let Some(v) = patch.get("base_url") {
                guard.base_url = v
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| s.trim_end_matches('/').to_string());
            }
            if let Some(v) = patch.get("model") {
                guard.model = v
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
            }
            if let Some(v) = patch.get("api_key_env") {
                guard.api_key_env = v
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
            }
            if let Some(v) = patch.get("tts_url") {
                guard.tts_url = v
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
            }
            if let Some(v) = patch.get("tts_voice") {
                guard.tts_voice = v
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
            }
            if let Some(v) = patch.get("tts_rate").and_then(|n| n.as_f64()) {
                if v.is_finite() {
                    guard.tts_rate = Some(v.clamp(0.5, 2.0));
                }
            }
            if let Some(v) = patch.get("tts_enabled").and_then(|b| b.as_bool()) {
                guard.tts_enabled = Some(v);
            }
            if let Some(v) = patch.get("voice_engine_id") {
                guard.voice_engine_id = v
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from);
            }
            if let Some(v) = patch.get("enabled").and_then(|b| b.as_bool()) {
                guard.enabled = Some(v);
            }
            guard.clone()
        };

        if let Ok(mut cache) = self.cached_endpoint.lock() {
            *cache = None;
        }
        if let Some(ref path) = self.config_path {
            if let Some(parent) = path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            if let Ok(text) = serde_json::to_string_pretty(&updated) {
                let seq = NEXT_CONFIG_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
                let tmp_name = format!(
                    "{}.tmp.{}.{}",
                    path.file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or("coordinator.json"),
                    std::process::id(),
                    seq
                );
                let tmp_path = path.with_file_name(tmp_name);
                if fs::write(&tmp_path, text).is_ok() {
                    if fs::rename(&tmp_path, path).is_err() {
                        let _ = fs::remove_file(&tmp_path);
                    }
                } else {
                    let _ = fs::remove_file(&tmp_path);
                }
            }
        }
        updated
    }

    pub fn resolve_identity(&self, state: &DaemonState) -> Value {
        let settings = self
            .settings
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let endpoint = self.resolve_endpoint_cached(&settings);
        let metrics = self
            .metrics
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let (id, name, provider) = self.resolve_identity_triple(state, &settings, endpoint.as_ref());

        let tts_url = settings
            .tts_url
            .clone()
            .unwrap_or_else(|| DEFAULT_TTS_URL.to_string());
        let tts_enabled = settings.tts_enabled.unwrap_or(true);
        let tts_ready = tts_enabled && probe_http_ready(&tts_health_url(&tts_url), 120);
        let active_turn = self.active_turn_status();
        let catalog_count = self
            .harness
            .catalog
            .read()
            .map(|c| c.len())
            .unwrap_or(0);

        json!({
            "ok": true,
            "id": id,
            "name": name,
            "provider": provider,
            "enabled": settings.enabled.unwrap_or(true),
            "ready": endpoint.is_some(),
            "endpoint": endpoint.as_ref().map(|e| e.base_url.clone()),
            "model": endpoint.as_ref().map(|e| e.model.clone()),
            "endpoint_source": endpoint.as_ref().map(|e| e.source.clone()),
            "tts_enabled": tts_enabled,
            "tts_url": tts_url,
            "tts_voice": settings.tts_voice,
            "tts_rate": settings.tts_rate,
            "voice_engine_id": settings
                .voice_engine_id
                .clone()
                .unwrap_or_else(|| "cascaded_local_splash_kokoro".to_string()),
            "tts_ready": tts_ready,
            "active_turn": active_turn,
            "harness": {
                "engine": "coordinate-tools-and-turns",
                "architecture": "4zone-kv-safe+goose-oi-kit+openmausbot-core",
                "max_steps": self.harness.config.max_steps,
                "catalog_tools_count": catalog_count,
                "wal_max_seq": self.harness.wal.current_max_seq(),
                "shared_memory_turns": self.harness.memory.turn_count(),
                "memory_epoch_id": self.harness.memory.epoch_id(),
                "recall_archived_count": self.harness.recall.count(),
                "context_generation": self.context_mounts.compiled_prefix().generation,
                "context_mounts_count": self.context_mounts.list_mounts().len(),
            },
            "metrics": metrics,
        })
    }

    fn resolve_identity_triple(
        &self,
        state: &DaemonState,
        settings: &CoordinatorSettings,
        endpoint: Option<&ResolvedEndpoint>,
    ) -> (String, String, String) {
        let lead_mode = state.get_lead_mode();
        let lead_enabled = lead_mode
            .get("enabled")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let lead_actor_id = lead_mode
            .get("leader_actor_id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);

        let actors = state
            .list_actors(None)
            .get("actors")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();

        let lead_actor = if lead_enabled {
            lead_actor_id.as_deref().and_then(|lid| {
                actors.iter().find(|a| {
                    a.get("id")
                        .and_then(|v| v.as_str())
                        .map(|id| id.eq_ignore_ascii_case(lid))
                        .unwrap_or(false)
                })
            })
        } else {
            None
        };

        let explicit_coord_actor = actors.iter().find(|a| {
            let on_call = a.get("on_call").and_then(|v| v.as_bool()).unwrap_or(false);
            let id = a
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_lowercase();
            let working = a
                .get("working_on")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_lowercase();
            on_call && (id.contains("coordinator") || working.contains("coordinat"))
        });

        let selected_actor = lead_actor.or(explicit_coord_actor);

        if let Some(ref configured_name) = settings.name {
            let id = settings
                .actor_id
                .clone()
                .unwrap_or_else(|| "coordinator:local".to_string());
            let prov = settings
                .provider
                .clone()
                .or_else(|| endpoint.map(|e| e.provider.clone()))
                .unwrap_or_else(|| "local".to_string());
            (id, configured_name.clone(), prov)
        } else if let Some(actor) = selected_actor {
            let actor_id = actor
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or("coordinator:local")
                .to_string();
            let raw_name = actor
                .get("name")
                .or_else(|| actor.get("chosen"))
                .or_else(|| actor.get("given"))
                .and_then(|v| v.as_str())
                .and_then(clean_human_actor_name)
                .unwrap_or_else(|| "Coordinator".to_string());
            let prov = actor
                .get("provider")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .map(String::from)
                .or_else(|| endpoint.map(|e| e.provider.clone()))
                .unwrap_or_else(|| "local".to_string());
            (actor_id, raw_name, prov)
        } else {
            let id = settings
                .actor_id
                .clone()
                .unwrap_or_else(|| "coordinator:local".to_string());
            let prov = settings
                .provider
                .clone()
                .or_else(|| endpoint.map(|e| e.provider.clone()))
                .unwrap_or_else(|| "local".to_string());
            (id, "Coordinator".to_string(), prov)
        }
    }

    pub fn active_turn_status(&self) -> Option<ActiveTurnStatus> {
        let guard = self.active_turns.lock().ok()?;
        let live = guard.values().next_back()?;
        Some(ActiveTurnStatus {
            turn_id: live.turn_id.clone(),
            phase: live.phase.clone(),
            label: live.label.clone(),
            tool: live.tool.clone(),
            elapsed_ms: live.started_at.elapsed().as_millis() as u64,
        })
    }

    pub fn active_turns_payload(&self) -> Value {
        let turns: Vec<Value> = self
            .active_turns
            .lock()
            .map(|g| {
                g.values()
                    .map(|t| {
                        json!({
                            "turn_id": t.turn_id,
                            "phase": t.phase,
                            "label": t.label,
                            "tool": t.tool,
                            "elapsed_ms": t.started_at.elapsed().as_millis() as u64,
                            "last_seq": t.last_seq,
                        })
                    })
                    .collect()
            })
            .unwrap_or_default();
        json!({
            "ok": true,
            "active_count": turns.len(),
            "last_seq": self.harness.wal.current_max_seq(),
            "turns": turns,
        })
    }

    pub fn events_after_payload(&self, after_seq: u64, turn_id: Option<&str>) -> Value {
        let events = self.harness.wal.events_after(after_seq, turn_id);
        json!({
            "ok": true,
            "after_seq": after_seq,
            "last_seq": self.harness.wal.current_max_seq(),
            "count": events.len(),
            "events": events,
        })
    }

    pub fn catalog_summary_payload(&self) -> Value {
        let cat = self
            .harness
            .catalog
            .read()
            .unwrap_or_else(|e| e.into_inner());
        let tools: Vec<Value> = cat
            .all_descriptors()
            .into_iter()
            .map(|d| {
                json!({
                    "id": d.id,
                    "source_kind": d.source_kind,
                    "daemon_op": d.daemon_op,
                    "tier": d.tier,
                    "mcp_exposed": d.mcp_exposed,
                    "mutating": d.policy_meta.mutating,
                    "description": d.description,
                })
            })
            .collect();
        json!({
            "ok": true,
            "epoch": cat.epoch(),
            "count": tools.len(),
            "tools": tools,
        })
    }

    pub fn cancel_turn(&self, turn_id: &str, reason: &str) -> bool {
        self.harness.cancel_turn(turn_id, reason)
    }

    pub fn cancel_all_turns(&self, reason: &str) -> usize {
        self.harness.cancel_all_turns(reason)
    }

    pub fn steer_turn(&self, turn_id: &str, text: &str) -> bool {
        self.harness.steer_turn(turn_id, text)
    }

    fn update_active_turn_from_event(
        &self,
        state: &DaemonState,
        ev: &CoordinatorEvent,
        started: Instant,
    ) {
        self.update_active_turn_from_event_ex(state, ev, started, false);
    }

    fn update_active_turn_from_event_ex(
        &self,
        state: &DaemonState,
        ev: &CoordinatorEvent,
        started: Instant,
        suppress_status_broadcasts: bool,
    ) {
        let elapsed_ms = started.elapsed().as_millis() as u64;

        // 1. Broadcast canonical 11-event envelope (`coordinator:event`)
        state.broadcast_ws(&json!({
            "type": "coordinator:event",
            "event": ev,
        }));

        // 2. Project backwards-compatible status frames (`coordinator:status`, `thinking`, `step`, `done`)
        let (phase, label, tool): (&str, String, Option<String>) = match ev.kind.as_str() {
            EVENT_TURN_STARTED => (
                "thinking",
                ev.payload
                    .get("label")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Thinking…")
                    .to_string(),
                None,
            ),
            EVENT_STEP_STARTED => {
                let kind = ev
                    .payload
                    .get("step_kind")
                    .and_then(|v| v.as_str())
                    .unwrap_or("reason");
                let lbl = ev
                    .payload
                    .get("label")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Working…")
                    .to_string();
                let ph = if kind == "tool_batch" {
                    "working"
                } else {
                    "thinking"
                };
                (ph, lbl, None)
            }
            EVENT_TOOL_CALL => {
                let tname = ev
                    .payload
                    .get("tool_name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("tool")
                    .to_string();
                let lbl = self
                    .harness
                    .catalog
                    .read()
                    .ok()
                    .and_then(|cat| {
                        cat.get(&tname).map(|d| {
                            d.render_progress_label(
                                ev.payload.get("arguments").unwrap_or(&Value::Null),
                            )
                        })
                    })
                    .unwrap_or_else(|| format!("Running {tname}…"));
                ("working", lbl, Some(tname))
            }
            EVENT_TOOL_APPROVAL_REQUIRED => (
                "working",
                "Waiting for your approval…".to_string(),
                ev.payload
                    .get("tool_name")
                    .and_then(|v| v.as_str())
                    .map(String::from),
            ),
            EVENT_TURN_COMPLETED => ("done", "Done".to_string(), None),
            EVENT_TURN_CANCELLED => ("done", "Stopped".to_string(), None),
            EVENT_TURN_FAILED => (
                "error",
                ev.payload
                    .get("message")
                    .and_then(|v| v.as_str())
                    .unwrap_or("Coordinator error")
                    .to_string(),
                None,
            ),
            _ => return,
        };

        let is_terminal = matches!(phase, "done" | "error");
        if suppress_status_broadcasts {
            // Pattern 65 ephemeral/speculative turns must NOT flash noisy `coordinator:thinking`
            // or `coordinator:status` UI updates while the user is still speaking.
            return;
        }
        if let Ok(mut guard) = self.active_turns.lock() {
            if is_terminal {
                guard.remove(&ev.turn_id);
            } else {
                guard.insert(
                    ev.turn_id.clone(),
                    LiveTurnState {
                        turn_id: ev.turn_id.clone(),
                        phase: phase.to_string(),
                        label: label.clone(),
                        tool: tool.clone(),
                        started_at: started,
                        last_seq: ev.seq,
                    },
                );
            }
        }

        let active_payload = if is_terminal {
            Value::Null
        } else {
            json!({
                "turn_id": ev.turn_id,
                "phase": phase,
                "label": label,
                "tool": tool,
                "elapsed_ms": elapsed_ms,
                "last_seq": ev.seq,
            })
        };

        state.broadcast_ws(&json!({
            "type": "coordinator:status",
            "turn_id": ev.turn_id,
            "phase": phase,
            "label": label,
            "tool": tool,
            "elapsed_ms": elapsed_ms,
            "seq": ev.seq,
            "active_turn": active_payload,
        }));

        match phase {
            "thinking" => {
                state.broadcast_ws(&json!({
                    "type": "coordinator:thinking",
                    "turn_id": ev.turn_id,
                    "phase": phase,
                    "label": label,
                    "tool": tool,
                    "elapsed_ms": elapsed_ms,
                }));
            }
            "working" => {
                state.broadcast_ws(&json!({
                    "type": "coordinator:step",
                    "turn_id": ev.turn_id,
                    "phase": phase,
                    "label": label,
                    "step": label,
                    "tool": tool,
                    "elapsed_ms": elapsed_ms,
                }));
            }
            "done" | "error" => {
                state.broadcast_ws(&json!({
                    "type": "coordinator:done",
                    "turn_id": ev.turn_id,
                    "phase": phase,
                    "label": label,
                    "tool": tool,
                    "elapsed_ms": elapsed_ms,
                    "ok": phase == "done",
                }));
            }
            _ => {}
        }
    }

    pub fn current_settings(&self) -> CoordinatorSettings {
        self.settings
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn resolve_active_endpoint(&self) -> Option<ResolvedEndpoint> {
        self.note_user_activity();
        let settings = self.current_settings();
        self.resolve_endpoint_cached(&settings)
    }

    pub fn resolve_endpoint_cached(&self, settings: &CoordinatorSettings) -> Option<ResolvedEndpoint> {
        if let Ok(guard) = self.cached_endpoint.lock() {
            if let Some((at, ref ep)) = *guard {
                if at.elapsed() < ENDPOINT_CACHE_TTL {
                    return Some(ep.clone());
                }
            }
        }
        let resolved = discover_endpoint(&self.provider, settings);
        if let Some(ref ep) = resolved {
            if let Ok(mut guard) = self.cached_endpoint.lock() {
                *guard = Some((Instant::now(), ep.clone()));
            }
        }
        resolved
    }

    fn resolve_turn_identity_fast(
        &self,
        state: &DaemonState,
        settings: &CoordinatorSettings,
    ) -> (String, String) {
        let (id, name, _) = self.resolve_identity_triple(state, settings, None);
        (id, name)
    }

    fn note_llm_touch(&self) {
        if let Ok(mut g) = self.last_llm_touch.lock() {
            *g = Some(Instant::now());
        }
    }

    fn note_user_activity(&self) {
        if let Ok(mut g) = self.last_user_activity.lock() {
            *g = Some(Instant::now());
        }
    }

    pub fn note_workspace_activity(&self) {
        self.note_user_activity();
    }

    pub fn start_background_keep_warm(self: &Arc<Self>) {
        self.note_user_activity();
        self.ensure_loopback_keep_warm();
    }

    fn ensure_loopback_keep_warm(self: &Arc<Self>) {
        if std::env::var("XDIVE_COORDINATOR_KEEP_WARM").as_deref() == Ok("0") {
            return;
        }
        if cfg!(test) && std::env::var("XDIVE_COORDINATOR_KEEP_WARM").as_deref() != Ok("1") {
            return;
        }
        let warm_window_secs = std::env::var("XDIVE_COORDINATOR_WARM_WINDOW_SECS")
            .ok()
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(DEFAULT_KEEP_WARM_WINDOW_SECS);
        if warm_window_secs == 0 {
            return;
        }
        if self.keep_warm_started.swap(true, Ordering::AcqRel) {
            return;
        }
        let weak = Arc::downgrade(self);
        let warm_window = Duration::from_secs(warm_window_secs);
        let _ = thread::Builder::new()
            .name("xdive-coord-keepwarm".to_string())
            .spawn(move || {
                let mut first_tick = true;
                let mut last_failed_attempt: Option<Instant> = None;
                loop {
                    if !first_tick {
                        thread::sleep(Duration::from_secs(5));
                    }
                    first_tick = false;
                    let Some(rt) = weak.upgrade() else {
                        break;
                    };
                    if !rt.is_enabled() {
                        continue;
                    }
                    let active_recently = rt
                        .last_user_activity
                        .lock()
                        .ok()
                        .and_then(|g| *g)
                        .map(|at| at.elapsed() < warm_window)
                        .unwrap_or(false);
                    if !active_recently {
                        continue;
                    }
                    if let Some(failed_at) = last_failed_attempt {
                        if failed_at.elapsed() < Duration::from_secs(15) {
                            continue;
                        }
                    }
                    let needs_ping = rt
                        .last_llm_touch
                        .lock()
                        .ok()
                        .and_then(|g| *g)
                        .map(|at| at.elapsed() >= LOOPBACK_KEEP_WARM_INTERVAL)
                        .unwrap_or(true);
                    if !needs_ping {
                        continue;
                    }
                    let settings = rt.current_settings();
                    let Some(ep) = rt.resolve_endpoint_cached(&settings) else {
                        last_failed_attempt = Some(Instant::now());
                        continue;
                    };
                    let Some(parsed) = parse_http_or_https_url(&ep.base_url) else {
                        continue;
                    };
                    if !is_loopback_host(&parsed.host) {
                        continue;
                    }
                    let coord_name = settings.name.as_deref().unwrap_or("Coordinator");
                    let static_sys = rt.harness.compiled_tier0_prefix(coord_name);
                    let tier0_tools = rt
                        .harness
                        .catalog
                        .read()
                        .map(|c| c.tier0_openai_tools().to_vec())
                        .unwrap_or_default();
                    let ep_spec = EndpointSpec {
                        base_url: ep.base_url.clone(),
                        model: ep.model.clone(),
                        api_key: resolve_api_key(&settings),
                        supports_native_tools: true,
                        disable_thinking_on_loopback: true,
                    };
                    match rt
                        .provider
                        .warm_loopback_prefix(&ep_spec, static_sys.as_str(), &tier0_tools)
                    {
                        Ok(()) => {
                            last_failed_attempt = None;
                            rt.note_llm_touch();
                        }
                        Err(_) => {
                            last_failed_attempt = Some(Instant::now());
                        }
                    }
                }
            });
    }

    pub fn record_decision_executed(&self) {
        if let Ok(mut m) = self.metrics.lock() {
            m.decisions_executed += 1;
        }
    }

    pub fn claim_event_dispatch(&self, event_id: &str) -> bool {
        let key = event_id.trim();
        if key.is_empty() {
            return true;
        }
        let mut guard = self
            .dispatched_event_ids
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if guard.contains(key) {
            return false;
        }
        if guard.len() > 1024 {
            guard.clear();
        }
        guard.insert(key.to_string());
        true
    }

    pub fn spawn_turn(
        self: &Arc<Self>,
        state: Arc<DaemonState>,
        user_event_id: String,
        user_text: String,
        modality: String,
        target_actor_ids: Vec<String>,
        speak_override: Option<bool>,
    ) -> bool {
        if !self.is_enabled() {
            return false;
        }
        let trimmed = user_text.trim().to_string();
        if trimmed.is_empty() {
            return false;
        }
        if !self.claim_event_dispatch(&user_event_id) {
            return false;
        }

        self.note_user_activity();
        self.ensure_loopback_keep_warm();

        let runtime = Arc::clone(self);
        let turn_num = NEXT_COORD_TURN.fetch_add(1, Ordering::Relaxed);
        let reply_id = format!("desk:coord:{turn_num}");
        let thread_name = format!("xdive-coord-{turn_num}");

        thread::Builder::new()
            .name(thread_name)
            .spawn(move || {
                runtime.run_turn_blocking(
                    state,
                    reply_id,
                    user_event_id,
                    trimmed,
                    modality,
                    target_actor_ids,
                    speak_override,
                );
            })
            .is_ok()
    }

    /// Run one full typed/desk Coordinator turn through the real Goose `oi-kit` + OpenMausBot
    /// `CoordinatorHarness`, guaranteeing terminal `coordinator:done`/`coordinator:event` on EVERY exit!
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn run_turn_blocking(
        self: &Arc<Self>,
        state: Arc<DaemonState>,
        reply_id: String,
        user_event_id: String,
        user_text: String,
        modality: String,
        target_actor_ids: Vec<String>,
        speak_override: Option<bool>,
    ) {
        let started = Instant::now();
        if let Ok(mut m) = self.metrics.lock() {
            m.turns_started += 1;
        }

        let settings = self.current_settings();
        let (coord_id, coord_name) = self.resolve_turn_identity_fast(&state, &settings);

        let Some(endpoint) = self.resolve_endpoint_cached(&settings) else {
            let msg = "No local or configured Coordinator model server is reachable (checked loopback 8181/8182/11434/1234/8000).";
            if let Ok(mut m) = self.metrics.lock() {
                m.turns_failed += 1;
                m.last_error = Some(msg.to_string());
            }
            let _ = publish_coord_event(
                &state,
                &reply_id,
                &coord_id,
                &coord_name,
                &modality,
                msg,
                false,
                Some(&user_event_id),
            );
            let fail_ev = self.harness.wal.emit(
                &reply_id,
                None,
                "desk:default",
                &coord_id,
                "actor:coordinator",
                &modality,
                EVENT_TURN_FAILED,
                None,
                json!({
                    "error_code": "no_endpoint",
                    "message": msg,
                    "retryable": true,
                    "elapsed_ms": started.elapsed().as_millis() as u64,
                }),
                None,
            );
            self.update_active_turn_from_event(&state, &fail_ev, started);
            return;
        };

        let speaker = resolve_verified_speaker(&state, Some(&user_event_id), None);
        let workspace_snapshot = build_workspace_snapshot(&state, &target_actor_ids);
        let api_key = resolve_api_key(&settings);

        let turn_req = TurnRequest {
            turn_id: reply_id.clone(),
            session_id: "desk:default".to_string(),
            thread_id: "desk:default".to_string(),
            user_event_id: user_event_id.clone(),
            user_text: user_text.clone(),
            modality: modality.clone(),
            coordinator_id: coord_id.clone(),
            coordinator_name: coord_name.clone(),
            workspace_snapshot,
            speaker,
            taint_sources: Vec::new(),
            availability_state: Some("open".to_string()),
            endpoint: EndpointSpec {
                base_url: endpoint.base_url.clone(),
                model: endpoint.model.clone(),
                api_key,
                supports_native_tools: true,
                disable_thinking_on_loopback: true,
            },
            max_steps_override: None,
            max_tokens_override: None,
            pre_hydrate_tools: Vec::new(),
            ephemeral_silent: false,
        };

        let rt_obs = Arc::clone(self);
        let st_obs = Arc::clone(&state);
        let observer: Arc<dyn EventObserver> = Arc::new(move |ev: &CoordinatorEvent| {
            rt_obs.update_active_turn_from_event(&st_obs, ev, started);
        });

        let st_stream = Arc::clone(&state);
        let reply_id_s = reply_id.clone();
        let coord_id_s = coord_id.clone();
        let coord_name_s = coord_name.clone();
        let modality_s = modality.clone();
        let user_ev_s = user_event_id.clone();
        let stream_acc = Arc::new(Mutex::new((String::new(), Instant::now())));
        let stream_acc_cb = Arc::clone(&stream_acc);
        let on_stream_text: Box<dyn FnMut(&str) + Send> = Box::new(move |delta: &str| {
            if let Ok(mut g) = stream_acc_cb.lock() {
                g.0.push_str(delta);
                let cleaned = strip_hidden_thinking(&g.0);
                if !cleaned.trim().is_empty() && g.1.elapsed() >= Duration::from_millis(60) {
                    g.1 = Instant::now();
                    let _ = publish_coord_event(
                        &st_stream,
                        &reply_id_s,
                        &coord_id_s,
                        &coord_name_s,
                        &modality_s,
                        cleaned.trim(),
                        true,
                        Some(&user_ev_s),
                    );
                }
            }
        });

        let executor = DaemonToolExecutor::new(Arc::clone(&state));
        let policy_gate = DaemonPolicyGate::new(Arc::clone(&state), true);

        let outcome = self.harness.run_turn(
            turn_req,
            &self.provider,
            &executor,
            &policy_gate,
            Some(observer),
            None,
            Some(on_stream_text),
        );
        self.note_llm_touch();

        if outcome.error.is_some() {
            if let Ok(mut cache) = self.cached_endpoint.lock() {
                *cache = None;
            }
        }

        let _ = publish_coord_event(
            &state,
            &reply_id,
            &coord_id,
            &coord_name,
            &modality,
            &outcome.final_text,
            false,
            Some(&user_event_id),
        );

        let should_speak =
            speak_override.unwrap_or_else(|| modality.eq_ignore_ascii_case("voice"));
        let tts_status = if should_speak && outcome.error.is_none() && outcome.status != RunStatus::Cancelled {
            speak_reply(&self.provider, &state, &settings, &outcome.final_text)
        } else {
            "skipped_typed".to_string()
        };

        if let Ok(mut m) = self.metrics.lock() {
            if outcome.error.is_some() {
                m.turns_failed += 1;
                m.last_error = outcome.error.clone();
            } else {
                m.turns_completed += 1;
                m.last_error = None;
            }
            m.last_ttft_ms = outcome.ttft_ms.or(Some(outcome.total_ms));
            m.last_total_ms = Some(outcome.total_ms);
            m.last_model = Some(endpoint.model);
            m.last_endpoint = Some(endpoint.base_url);
            m.last_tts_status = Some(tts_status);
        }
    }

    /// Unified Voice Entrypoint: runs voice turns through the EXACT SAME Goose `oi-kit` +
    /// OpenMausBot `CoordinatorHarness`, shared `ConversationMemory`, verified `[Speaker]`,
    /// zero-bypass `libaction_gate.dylib`, and 11-event WAL, while streaming text deltas
    /// directly to Kokoro `:8179` TTS!
    #[allow(clippy::too_many_arguments)]
    pub fn run_voice_harness_turn<F>(
        self: &Arc<Self>,
        state: &Arc<DaemonState>,
        session_id: &str,
        user_text: &str,
        speaker_similarity: Option<f64>,
        cancel_token: TurnCancelToken,
        on_text_delta: F,
    ) -> Result<TurnOutcome, String>
    where
        F: FnMut(&str) + Send + 'static,
    {
        self.run_voice_harness_turn_ex(
            state,
            session_id,
            user_text,
            speaker_similarity,
            Vec::new(),
            None,
            None,
            cancel_token,
            on_text_delta,
        )
    }

    /// Extended voice harness turn supporting Pattern 65 `taint_sources` (e.g. `["speculative_early_clause"]`)
    /// plus bounded `max_tokens_override` / `max_steps_override` for mid-sentence speculative clauses
    /// and word-capped AI interjections.
    #[allow(clippy::too_many_arguments)]
    pub fn run_voice_harness_turn_ex<F>(
        self: &Arc<Self>,
        state: &Arc<DaemonState>,
        session_id: &str,
        user_text: &str,
        speaker_similarity: Option<f64>,
        taint_sources: Vec<String>,
        max_tokens_override: Option<u32>,
        max_steps_override: Option<usize>,
        cancel_token: TurnCancelToken,
        on_text_delta: F,
    ) -> Result<TurnOutcome, String>
    where
        F: FnMut(&str) + Send + 'static,
    {
        self.note_user_activity();
        self.ensure_loopback_keep_warm();

        let started = Instant::now();
        let settings = self.current_settings();
        let (coord_id, coord_name) = self.resolve_turn_identity_fast(state, &settings);
        let endpoint = self
            .resolve_endpoint_cached(&settings)
            .ok_or_else(|| "No local or configured Coordinator endpoint reachable".to_string())?;
        let turn_num = NEXT_COORD_TURN.fetch_add(1, Ordering::Relaxed);
        let turn_id = format!("voice:coord:{turn_num}");
        let user_ev_id = format!("voice:user:{turn_num}");

        let speaker = resolve_verified_speaker(state, None, speaker_similarity);
        let workspace_snapshot = build_workspace_snapshot(state, &[]);
        let api_key = resolve_api_key(&settings);
        let ephemeral_silent = is_speculative_or_interjection_taint(&taint_sources);

        let turn_req = TurnRequest {
            turn_id: turn_id.clone(),
            session_id: session_id.to_string(),
            thread_id: "desk:default".to_string(),
            user_event_id: user_ev_id,
            user_text: user_text.to_string(),
            modality: "voice".to_string(),
            coordinator_id: coord_id,
            coordinator_name: coord_name,
            workspace_snapshot,
            speaker,
            taint_sources,
            availability_state: Some("open".to_string()),
            endpoint: EndpointSpec {
                base_url: endpoint.base_url.clone(),
                model: endpoint.model.clone(),
                api_key,
                supports_native_tools: true,
                disable_thinking_on_loopback: true,
            },
            max_steps_override,
            max_tokens_override,
            pre_hydrate_tools: Vec::new(),
            ephemeral_silent,
        };

        let rt_obs = Arc::clone(self);
        let st_obs = Arc::clone(state);
        let observer: Arc<dyn EventObserver> = Arc::new(move |ev: &CoordinatorEvent| {
            rt_obs.update_active_turn_from_event_ex(&st_obs, ev, started, ephemeral_silent);
        });

        let executor = DaemonToolExecutor::new(Arc::clone(state));
        let policy_gate = DaemonPolicyGate::new(Arc::clone(state), true);

        if !ephemeral_silent {
            if let Ok(mut m) = self.metrics.lock() {
                m.turns_started += 1;
            }
        }

        let outcome = self.harness.run_turn(
            turn_req,
            &self.provider,
            &executor,
            &policy_gate,
            Some(observer),
            Some(cancel_token),
            Some(Box::new(on_text_delta)),
        );
        self.note_llm_touch();

        if !ephemeral_silent {
            if let Ok(mut m) = self.metrics.lock() {
                if outcome.error.is_some() {
                    m.turns_failed += 1;
                    m.last_error = outcome.error.clone();
                } else {
                    m.turns_completed += 1;
                    m.last_error = None;
                }
                m.last_ttft_ms = outcome.ttft_ms.or(Some(outcome.total_ms));
                m.last_total_ms = Some(outcome.total_ms);
                m.last_model = Some(endpoint.model);
                m.last_endpoint = Some(endpoint.base_url);
            }
        }
        Ok(outcome)
    }

    /// Record a promoted speculative voice turn into `ConversationMemory` and update metrics
    /// (since the initial speculative execution ran with `ephemeral_silent = true` until FinalCommit).
    pub fn record_promoted_voice_turn(
        &self,
        state: &DaemonState,
        session_id: &str,
        user_text: &str,
        assistant_text: &str,
        speaker_similarity: Option<f64>,
        total_ms: u64,
    ) {
        if user_text.trim().is_empty() && assistant_text.trim().is_empty() {
            return;
        }
        let speaker = resolve_verified_speaker(state, None, speaker_similarity);
        let wal_seq = self.harness.wal.current_max_seq();
        self.harness.memory.record_turn_detailed(
            session_id,
            wal_seq,
            "voice",
            speaker,
            user_text,
            assistant_text,
            Vec::new(),
            Vec::new(),
        );
        self.harness.compaction_worker.notify_if_over_watermark();
        if let Ok(mut m) = self.metrics.lock() {
            m.turns_started += 1;
            m.turns_completed += 1;
            m.last_total_ms = Some(total_ms);
            m.last_error = None;
        }
    }

    /// Record passive `screen_facts` into `coordinator-recall.sqlite3` whenever `observe` or
    /// `elements` succeeds. Fail-closed password-app blocking, secret redaction
    /// (`redact_before_truncate`), and `(session_id, app_name, frame_hash)` dedup are enforced
    /// inside `ColdRecallIndex::record_screen_fact`.
    pub fn record_screen_observation_fact(
        &self,
        session_id: &str,
        op_name: &str,
        args: &Map<String, Value>,
        val: &Value,
    ) {
        let app_name = val
            .get("target_app")
            .or_else(|| val.get("app_name"))
            .or_else(|| val.get("app"))
            .or_else(|| args.get("app"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        // Fail closed: an untagged window must never bypass the sensitive-app blocklist.
        if app_name.is_empty() {
            return;
        }
        let window_title = val
            .get("window_title")
            .or_else(|| val.get("label"))
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();

        let (fact_text, frame_hash) = match op_name {
            "observe" => {
                let seq = val.get("seq").and_then(|v| v.as_u64()).unwrap_or(0);
                let w = val.get("width").and_then(|v| v.as_u64()).unwrap_or(0);
                let h = val.get("height").and_then(|v| v.as_u64()).unwrap_or(0);
                let mode = val.get("mode").and_then(|v| v.as_str()).unwrap_or("");
                let app_lbl = app_name.as_str();
                let tasks_summary: Vec<String> = val
                    .get("tasks")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .take(4)
                            .filter_map(|t| {
                                t.get("title")
                                    .or_else(|| t.get("label"))
                                    .and_then(|v| v.as_str())
                                    .map(str::trim)
                                    .filter(|s| !s.is_empty())
                                    .map(String::from)
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                let mut text = format!(
                    "Screen observed app={app_lbl} window={window_title} frame={seq} size={w}x{h} mode={mode}"
                );
                if !tasks_summary.is_empty() {
                    text.push_str(&format!(" tasks={}", tasks_summary.join(", ")));
                }
                (text, format!("observe:{seq}:{app_lbl}:{window_title}"))
            }
            "elements" => {
                let frame_seq = val.get("frame_seq").and_then(|v| v.as_u64()).unwrap_or(0);
                let table_id = val.get("table_id").and_then(|v| v.as_str()).unwrap_or("");
                let snippets: Vec<String> = val
                    .get("elements")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|el| {
                                let role = el.get("role").and_then(|v| v.as_str()).unwrap_or("");
                                let lbl = el
                                    .get("title")
                                    .or_else(|| el.get("label"))
                                    .or_else(|| el.get("description"))
                                    .or_else(|| el.get("value"))
                                    .and_then(|v| v.as_str())
                                    .map(str::trim)
                                    .filter(|s| !s.is_empty())?;
                                let short = redact_before_truncate(lbl, 60);
                                if role.is_empty() {
                                    Some(short)
                                } else {
                                    Some(format!("{role}:{short}"))
                                }
                            })
                            .take(18)
                            .collect()
                    })
                    .unwrap_or_default();
                if snippets.is_empty() {
                    return;
                }
                let app_lbl = app_name.as_str();
                let text = format!(
                    "UI elements app={app_lbl} window={window_title}: {}",
                    snippets.join(" | ")
                );
                let hash = if !table_id.is_empty() {
                    format!("elements:{table_id}:{frame_seq}")
                } else {
                    format!("elements:{frame_seq}:{}", snippets.len())
                };
                (text, hash)
            }
            _ => return,
        };

        let captured_at_ms = val
            .get("ts_ms")
            .and_then(|v| v.as_u64())
            .unwrap_or_else(|| crate::state::now_epoch_ms().max(0) as u64);
        let effective_session = val
            .get("session_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(session_id);
        let input = ScreenFactInput::new(
            effective_session,
            app_name,
            window_title,
            fact_text,
            frame_hash,
            captured_at_ms,
            self.harness.wal.current_max_seq(),
        );
        let _ = self.harness.recall.record_screen_fact(&input);
    }
}

// ------------------------------------------------------------------ Zero-Bypass DaemonPolicyGate

pub struct DaemonPolicyGate {
    state: Arc<DaemonState>,
    verified_owner_turn: bool,
}

impl DaemonPolicyGate {
    pub fn new(state: Arc<DaemonState>, verified_owner_turn: bool) -> Self {
        Self {
            state,
            verified_owner_turn,
        }
    }
}

impl ToolPolicyGate for DaemonPolicyGate {
    fn evaluate(&self, req: &ToolPolicyEvalRequest) -> ToolPolicyVerdict {
        // 0. Pattern 65 Taint Firewall: under `speculative_early_clause` or `ai_interjection_check`
        //    taint, hard-deny (`"off"`) every non-strictly-read-only tool BEFORE any `"auto"` rule
        //    or owner fallback promotion can apply.
        if is_speculative_or_interjection_taint(&req.taint_sources)
            && !is_strictly_readonly_for_speculative(&req.tool, &req.verb, req.mutating)
        {
            return ToolPolicyVerdict {
                decision: "off".to_string(),
                matched_rule_id: Some("taint_firewall:speculative_readonly_only".to_string()),
                reason: format!(
                    "Pattern 65 taint firewall ({}) hard-denied non-read-only tool '{}' (verb='{}').",
                    req.taint_sources.join(", "),
                    req.tool,
                    req.verb
                ),
                confirmation_tier: "tainted_speculative".to_string(),
                elapsed_us: 1,
                budget_remaining: Value::Null,
            };
        }

        // 1. Primary 3-state (`auto | ask | off`) check via `libaction_gate.dylib` (`evaluate_tool_policy_json`)
        let policy_payload = json!({
            "actor": req.actor,
            "tool": req.tool,
            "verb": req.verb,
            "cost_usd": req.cost_usd,
            "availability_state": req.availability_state,
            "taint_sources": req.taint_sources,
            "speaker_verified": req.speaker_verified,
            "speaker_similarity": req.speaker_similarity,
            "approval_grant_id": req.approval_grant_id,
            "scope": req.scope,
            "mutating": req.mutating,
        });

        let resp = match self.state.evaluate_tool_policy(&policy_payload) {
            Ok(v) => v,
            Err(e) => return ToolPolicyVerdict::off(format!("policy gate error: {}", e.message()), 0),
        };

        let mut decision = resp
            .get("decision")
            .and_then(|v| v.as_str())
            .unwrap_or("ask")
            .to_string();
        let matched_rule_id = resp
            .get("matched_rule_id")
            .and_then(|v| v.as_str())
            .map(String::from);
        let mut reason = resp
            .get("reason")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let elapsed_us = resp.get("elapsed_us").and_then(|v| v.as_u64()).unwrap_or(1);
        let budget_remaining = resp.get("budget_remaining").cloned().unwrap_or(Value::Null);
        let mut confirmation_tier = "standard".to_string();

        // Monotonic hard-deny (`off`) can NEVER be weakened!
        if decision.eq_ignore_ascii_case("off") {
            return ToolPolicyVerdict {
                decision: "off".to_string(),
                matched_rule_id,
                reason,
                confirmation_tier,
                elapsed_us,
                budget_remaining,
            };
        }

        // 2. Secondary deterministic command/screen safety check via `action_gate_eval_json`
        //    whenever arguments contain shell commands or computer-use `lines`!
        let mut suspicious_texts: Vec<String> = Vec::new();
        if let Some(lines) = req.arguments.get("lines").and_then(|v| v.as_array()) {
            for l in lines {
                if let Some(s) = l.as_str() {
                    suspicious_texts.push(s.to_string());
                }
            }
        }
        for key in ["command", "shell", "instruction", "text"] {
            if let Some(s) = req.arguments.get(key).and_then(|v| v.as_str()) {
                if !s.trim().is_empty() {
                    suspicious_texts.push(s.to_string());
                }
            }
        }
        for raw_text in &suspicious_texts {
            let gate_req = json!({
                "cmd": {
                    "verb": "type",
                    "raw": raw_text,
                    "text": raw_text,
                },
                "platform": "macos",
                "mode": "mutating",
                "threshold": 0.6,
                "levels": 5,
                "fast_path": true,
                "allow_fast": true,
                "confirmations": true,
                "require_known_focus": false,
                "decider_score": 0.0,
            });
            if let Ok(gate_res) = self.state.evaluate_action_gate(&gate_req) {
                let action = gate_res
                    .get("verdict")
                    .and_then(|v| v.get("action"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("confirm");
                if let Some(tier) = gate_res.get("confirmation_tier").and_then(|v| v.as_str()) {
                    confirmation_tier = tier.to_string();
                }
                if action.eq_ignore_ascii_case("deny") {
                    let g_reason = gate_res
                        .get("verdict")
                        .and_then(|v| v.get("reason"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("hard-denied by action_gate");
                    return ToolPolicyVerdict {
                        decision: "off".to_string(),
                        matched_rule_id: Some("action_gate:deny_text".to_string()),
                        reason: g_reason.to_string(),
                        confirmation_tier,
                        elapsed_us,
                        budget_remaining,
                    };
                }
            }
        }

        // 3. If `evaluate_tool_policy` returned `ask` ONLY from the open fallback (no explicit
        //    restrictive rule matched, zero untrusted taint, not DND/lock) AND this is a direct
        //    owner-initiated interactive workspace turn, allow ordinary workspace tools (`auto`)
        //    while keeping destructive/financial/send/shell rules strictly at `ask` or `off`!
        let low_verb = req.verb.to_ascii_lowercase();
        let is_high_risk_verb = low_verb.starts_with("delete")
            || low_verb.starts_with("pay")
            || low_verb.starts_with("send")
            || low_verb.starts_with("exec_shell")
            || low_verb.starts_with("grant");
        if decision.eq_ignore_ascii_case("ask")
            && matched_rule_id.is_none()
            && self.verified_owner_turn
            && req.taint_sources.is_empty()
            && !is_high_risk_verb
        {
            decision = "auto".to_string();
            reason = "owner_interactive_workspace_tool_allowed".to_string();
        }

        ToolPolicyVerdict {
            decision,
            matched_rule_id,
            reason,
            confirmation_tier,
            elapsed_us,
            budget_remaining,
        }
    }
}

// ------------------------------------------------------------------ Open DATA DaemonToolExecutor

pub struct DaemonToolExecutor {
    state: Arc<DaemonState>,
}

impl DaemonToolExecutor {
    pub fn new(state: Arc<DaemonState>) -> Self {
        Self { state }
    }
}

impl ToolExecutor for DaemonToolExecutor {
    fn execute(&self, input: &ToolExecutionInput) -> Result<Value, String> {
        let args = input
            .arguments
            .as_object()
            .cloned()
            .unwrap_or_default();

        match input.daemon_op.as_str() {
            "actors" => Ok(execute_inspect_teammates(&self.state)),
            "actor_steer" => Ok(execute_steer_teammate(&self.state, &args)),
            "decisions_list" => {
                // Also support MCP `xdive_decisions` multi-action dispatch!
                if args.contains_key("decision_id")
                    && (args.contains_key("choice_id") || args.contains_key("decision"))
                {
                    execute_resolve_decision(&self.state, &args)
                } else if args.contains_key("title")
                    || args.contains_key("options")
                    || args.contains_key("question")
                {
                    self.state
                        .put_decision(&args)
                        .map_err(|e| e.message().to_string())
                } else {
                    Ok(execute_list_decisions(&self.state, &args))
                }
            }
            "decision_respond" => execute_resolve_decision(&self.state, &args),
            "freedom_pause" => Ok(execute_freedom_pause(&self.state, &args)),
            "act" => execute_normalized_screen_act(&self.state, &args, &input.actor_id),
            "point" => {
                let instruction = args
                    .get("instruction")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let line = crate::mcp_ops::format_point_line(instruction)?;
                let mut act_req = Map::new();
                act_req.insert("lines".to_string(), json!([line]));
                crate::socket::dispatch_op(
                    &self.state,
                    "act",
                    &act_req,
                    Some(&input.actor_id),
                    Some("coordinator"),
                )
                .map_err(|e| e.message().to_string())
            }
            "coordinator_escalate" => {
                let target = args
                    .get("target_actor_id")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let prompt = args
                    .get("prompt")
                    .or_else(|| args.get("reason"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("Escalated task");
                if let Some(ref tid) = target {
                    let _ = forward_actor_steer(&self.state, &[tid.clone()], prompt);
                }
                Ok(json!({
                    "ok": true,
                    "escalated": true,
                    "target_actor_id": target,
                    "target_model": args.get("target_model").cloned().unwrap_or(Value::Null),
                    "async_job_id": format!("job:esc:{}", input.tool_call_id),
                    "summary": format!("Escalated work: {}", redact_before_truncate(prompt, 120)),
                }))
            }
            other_op => {
                // Direct zero-enum dispatch into all 55+ daemon ops (`act`, `observe`, `elements`,
                // `tasks`, `mode`, `cancel`, `say`, `listen`, `surface_*`, `share_*`, `party_*`,
                // `drop_*`, `run_task`, `task_status`, `decide`, `set_target`, `virtual_display`, etc.)!
                crate::socket::dispatch_op(
                    &self.state,
                    other_op,
                    &args,
                    Some(&input.actor_id),
                    Some("coordinator"),
                )
                .map_err(|e| e.message().to_string())
            }
        }
    }

    fn create_approval_decision(
        &self,
        input: &ToolExecutionInput,
        reason: &str,
        confirmation_tier: &str,
    ) -> Option<String> {
        let dec_id = format!("decision:coord:{}:{}", input.turn_id, input.tool_call_id);
        let req = json!({
            "decision_id": dec_id,
            "title": format!("Approve {}?", input.tool_name),
            "summary": redact_before_truncate(reason, 280),
            "made_by": input.actor_id,
            "metadata": {
                "turn_id": input.turn_id,
                "tool_call_id": input.tool_call_id,
                "tool_name": input.tool_name,
                "confirmation_tier": confirmation_tier,
            },
            "choices": [
                { "id": "approve", "label": "Approve", "kind": "approve", "variant": "primary" },
                { "id": "reject", "label": "Deny", "kind": "reject", "variant": "secondary" }
            ]
        });
        let obj = req.as_object()?;
        self.state.put_decision(obj).ok()?;
        Some(dec_id)
    }
}

// ------------------------------------------------------------------ Built-in Daemon Op Helpers

/// If a `screen__act` line is literally `type "up"`, `type "down"`, `type "left"`, or
/// `type "right"` (exact single arrow-word with no other characters), translate it to the
/// real keyboard arrow press (`press up` / `press down` / `press left` / `press right`).
pub(crate) fn normalize_screen_act_line(line: &str) -> (String, Option<String>) {
    let trimmed = line.trim();
    let mut parts = trimmed.splitn(2, char::is_whitespace);
    let verb = parts.next().unwrap_or("");
    let rest = parts.next().unwrap_or("").trim();
    if !verb.eq_ignore_ascii_case("type") || rest.is_empty() {
        return (trimmed.to_string(), None);
    }
    let inner = if rest.len() >= 2
        && ((rest.starts_with('"') && rest.ends_with('"'))
            || (rest.starts_with('\'') && rest.ends_with('\'')))
    {
        &rest[1..rest.len() - 1]
    } else {
        rest
    };
    let arrow = match inner.to_ascii_lowercase().as_str() {
        "up" => Some("up"),
        "down" => Some("down"),
        "left" => Some("left"),
        "right" => Some("right"),
        _ => None,
    };
    if let Some(dir) = arrow {
        let normalized = format!("press {dir}");
        let note = format!(
            "Translated '{trimmed}' -> '{normalized}' (use 'press up'/'press down'/'press left'/'press right' for arrow keys, never 'type')."
        );
        (normalized, Some(note))
    } else {
        (trimmed.to_string(), None)
    }
}

pub(crate) fn normalize_screen_act_lines(lines: &[String]) -> (Vec<String>, Vec<String>) {
    let mut out = Vec::with_capacity(lines.len());
    let mut notes = Vec::new();
    for line in lines {
        let (norm, note) = normalize_screen_act_line(line);
        out.push(norm);
        if let Some(n) = note {
            notes.push(n);
        }
    }
    (out, notes)
}

fn execute_normalized_screen_act(
    state: &DaemonState,
    args: &Map<String, Value>,
    actor_id: &str,
) -> Result<Value, String> {
    let mut normalized_args = args.clone();
    let mut notes: Vec<String> = Vec::new();

    if let Some(arr) = args.get("lines").and_then(|v| v.as_array()) {
        let raw_lines: Vec<String> = arr
            .iter()
            .filter_map(|v| v.as_str().map(String::from))
            .collect();
        let (norm_lines, line_notes) = normalize_screen_act_lines(&raw_lines);
        if !line_notes.is_empty() {
            normalized_args.insert(
                "lines".to_string(),
                Value::Array(norm_lines.into_iter().map(Value::String).collect()),
            );
            notes.extend(line_notes);
        }
    } else if let Some(single) = args.get("line").and_then(|v| v.as_str()) {
        let (norm, note) = normalize_screen_act_line(single);
        if let Some(n) = note {
            normalized_args.insert("line".to_string(), Value::String(norm));
            notes.push(n);
        }
    }

    let resp = crate::socket::dispatch_op(
        state,
        "act",
        &normalized_args,
        Some(actor_id),
        Some("coordinator"),
    )
    .map_err(|e| e.message().to_string())?;

    if notes.is_empty() {
        return Ok(resp);
    }

    const HINT: &str =
        "Use 'press up', 'press down', 'press left', 'press right' for arrow keys instead of 'type'.";
    match resp {
        Value::Object(mut obj) => {
            obj.insert("normalized_lines".to_string(), json!(notes));
            obj.insert("hint".to_string(), Value::String(HINT.to_string()));
            Ok(Value::Object(obj))
        }
        Value::Array(arr) => {
            let all_ok = arr.iter().all(|item| {
                let s = item.as_str().unwrap_or("");
                !s.contains("(error:") && !s.contains("(blocked:") && !s.contains("(declined)")
            });
            Ok(json!({
                "ok": all_ok,
                "results": arr,
                "normalized_lines": notes,
                "hint": HINT,
            }))
        }
        other => Ok(json!({
            "ok": true,
            "result": other,
            "normalized_lines": notes,
            "hint": HINT,
        })),
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(crate) struct TeammateSnapshot {
    pub id: String,
    pub name: String,
    pub provider: String,
    pub status: String,
    pub working_on: Option<String>,
    pub on_call: bool,
    pub idle_s: f64,
    pub idle_label: String,
    pub is_working: bool,
    pub is_active: bool,
}

pub(crate) fn format_idle_label(idle_s: f64, is_working: bool) -> String {
    if is_working || idle_s < 45.0 {
        return "active now".to_string();
    }
    let secs = idle_s.round() as u64;
    if secs < 60 {
        format!("idle {secs}s")
    } else if secs < 3600 {
        format!("idle {}m", (secs + 30) / 60)
    } else {
        format!("idle {}h", (secs + 1800) / 3600)
    }
}

pub(crate) fn extract_teammates(state: &DaemonState) -> Vec<TeammateSnapshot> {
    let actors = state
        .list_actors(None)
        .get("actors")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    let mut out: Vec<TeammateSnapshot> = actors
        .iter()
        .filter_map(|a| {
            let id = a.get("id").and_then(|v| v.as_str())?.trim().to_string();
            if id.is_empty() {
                return None;
            }
            let cleaned_name = a
                .get("name")
                .or_else(|| a.get("chosen"))
                .or_else(|| a.get("given"))
                .and_then(|v| v.as_str())
                .and_then(clean_human_actor_name);
            let working_on = a
                .get("working_on")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from);
            if cleaned_name.is_none() && working_on.is_none() && id.starts_with("mcp_") {
                return None;
            }
            let name = cleaned_name.unwrap_or_else(|| id.clone());
            let provider = a
                .get("provider")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("unknown")
                .to_string();
            let on_call = a.get("on_call").and_then(|v| v.as_bool()).unwrap_or(false);
            let raw_status = a.get("status").and_then(|v| v.as_str()).unwrap_or("");
            let idle_s = a.get("idle_s").and_then(|v| v.as_f64()).unwrap_or(0.0).max(0.0);
            let is_working = raw_status.eq_ignore_ascii_case("working")
                || (working_on.is_some() && idle_s < 180.0);
            let is_active = is_working
                || raw_status.eq_ignore_ascii_case("active")
                || (on_call && idle_s < 180.0);
            let status = if is_working {
                "working"
            } else if is_active {
                "active"
            } else {
                "idle"
            }
            .to_string();
            let idle_label = format_idle_label(idle_s, is_working);

            Some(TeammateSnapshot {
                id,
                name,
                provider,
                status,
                working_on,
                on_call,
                idle_s,
                idle_label,
                is_working,
                is_active,
            })
        })
        .collect();

    out.sort_by(|a, b| {
        b.is_working
            .cmp(&a.is_working)
            .then_with(|| b.is_active.cmp(&a.is_active))
            .then_with(|| b.on_call.cmp(&a.on_call))
            .then_with(|| b.working_on.is_some().cmp(&a.working_on.is_some()))
            .then_with(|| a.idle_s.total_cmp(&b.idle_s))
            .then_with(|| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()))
    });
    out
}

fn find_teammate_match<'a>(
    teammates: &'a [TeammateSnapshot],
    query: &str,
) -> Option<&'a TeammateSnapshot> {
    let q = query.trim().to_ascii_lowercase();
    if q.is_empty() {
        return None;
    }
    teammates
        .iter()
        .find(|t| t.id.eq_ignore_ascii_case(&q) || t.name.eq_ignore_ascii_case(&q))
        .or_else(|| {
            teammates.iter().find(|t| {
                t.name.to_ascii_lowercase().starts_with(&q)
                    || t.id.to_ascii_lowercase().contains(&q)
                    || t.name.to_ascii_lowercase().contains(&q)
            })
        })
}

fn execute_inspect_teammates(state: &DaemonState) -> Value {
    let teammates = extract_teammates(state);
    let to_row = |t: &TeammateSnapshot| {
        json!({
            "id": t.id,
            "name": t.name,
            "provider": t.provider,
            "status": t.status,
            "working_on": t.working_on,
            "idle_s": (t.idle_s * 10.0).round() / 10.0,
            "idle_label": t.idle_label,
        })
    };
    let active: Vec<Value> = teammates.iter().filter(|t| t.is_active).take(20).map(to_row).collect();
    let idle: Vec<Value> = teammates.iter().filter(|t| !t.is_active).take(20).map(to_row).collect();
    let active_count = teammates.iter().filter(|t| t.is_active).count();
    let idle_count = teammates.len().saturating_sub(active_count);
    json!({
        "ok": true,
        "tool": "actor__list",
        "total": teammates.len(),
        "active_count": active_count,
        "idle_count": idle_count,
        "active": active,
        "idle": idle,
        "summary": format!("{active_count} active, {idle_count} idle teammates"),
    })
}

fn execute_steer_teammate(state: &DaemonState, args: &Map<String, Value>) -> Value {
    let message = args
        .get("text")
        .or_else(|| args.get("message"))
        .or_else(|| args.get("prompt"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    if message.is_empty() {
        return json!({
            "ok": false,
            "delivered": false,
            "error": "missing steer message text",
        });
    }
    let teammates = extract_teammates(state);
    if let Some(target_ids) = args.get("targeted_actor_ids").and_then(|v| v.as_array()) {
        let ids: Vec<String> = target_ids
            .iter()
            .filter_map(|v| v.as_str().map(String::from))
            .filter(|s| !s.trim().is_empty())
            .collect();
        if !ids.is_empty() {
            let delivered = forward_actor_steer(state, &ids, &message);
            return json!({
                "ok": delivered,
                "delivered": delivered,
                "targeted_actor_ids": ids,
                "message": message,
                "summary": format!("Messaged {}", ids.join(", ")),
            });
        }
    }
    let target = args
        .get("target")
        .or_else(|| args.get("actor"))
        .or_else(|| args.get("actor_id"))
        .or_else(|| args.get("name"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if let Some(matched) = find_teammate_match(&teammates, target) {
        let delivered = forward_actor_steer(state, &[matched.id.clone()], &message);
        json!({
            "ok": delivered,
            "tool": "actor__delegate",
            "delivered": delivered,
            "target_requested": target,
            "matched_actor_id": matched.id,
            "matched_actor_name": matched.name,
            "provider": matched.provider,
            "message": message,
            "summary": format!("Messaged {}", matched.name),
        })
    } else {
        let available: Vec<String> = teammates.iter().take(15).map(|t| t.name.clone()).collect();
        json!({
            "ok": false,
            "tool": "actor__delegate",
            "delivered": false,
            "target_requested": target,
            "matched_actor_name": Value::Null,
            "error": format!("No connected teammate matched '{target}'"),
            "available_teammates": available,
        })
    }
}

fn execute_list_decisions(state: &DaemonState, args: &Map<String, Value>) -> Value {
    let status = args
        .get("status")
        .and_then(|v| v.as_str())
        .or(Some("pending"));
    let raw_decisions = state
        .list_decisions(status)
        .get("decisions")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let decisions: Vec<Value> = raw_decisions
        .iter()
        .take(15)
        .map(|d| {
            let choices: Vec<Value> = d
                .get("choices")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .map(|c| {
                            json!({
                                "id": c.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                                "label": c.get("label").and_then(|v| v.as_str()).unwrap_or(""),
                                "kind": c.get("kind").and_then(|v| v.as_str()).unwrap_or(""),
                            })
                        })
                        .collect()
                })
                .unwrap_or_default();
            json!({
                "decision_id": d.get("decision_id").and_then(|v| v.as_str()).unwrap_or(""),
                "title": d.get("title").and_then(|v| v.as_str()).unwrap_or(""),
                "summary": d.get("summary").and_then(|v| v.as_str()).unwrap_or(""),
                "choices": choices,
            })
        })
        .collect();
    json!({
        "ok": true,
        "tool": "decision__list",
        "pending_count": decisions.len(),
        "decisions": decisions,
        "summary": format!("{} pending decision(s)", decisions.len()),
    })
}

fn execute_resolve_decision(state: &DaemonState, args: &Map<String, Value>) -> Result<Value, String> {
    let decision_id = args
        .get("decision_id")
        .or_else(|| args.get("id"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    let choice_id = args
        .get("choice_id")
        .or_else(|| args.get("choice"))
        .or_else(|| args.get("decision"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if decision_id.is_empty() || choice_id.is_empty() {
        return Err("resolve decision requires decision_id and choice_id".to_string());
    }
    match state.decision_respond(
        decision_id,
        choice_id,
        Some("coordinator"),
        Some("actor:coordinator"),
        None,
        None,
    ) {
        Ok(res) => Ok(json!({
            "ok": true,
            "tool": "decision__respond",
            "decision_id": res.get("decision_id").cloned().unwrap_or_else(|| json!(decision_id)),
            "choice_id": res.get("choice_id").cloned().unwrap_or_else(|| json!(choice_id)),
            "status": res.get("status").cloned().unwrap_or_else(|| json!("resolved")),
            "execution": res.get("execution").cloned().unwrap_or(Value::Null),
            "summary": format!("Resolved decision {decision_id} with {choice_id}"),
        })),
        Err(err) => Ok(json!({
            "ok": false,
            "tool": "decision__respond",
            "decision_id": decision_id,
            "choice_id": choice_id,
            "error": err.message(),
        })),
    }
}

fn execute_freedom_pause(state: &DaemonState, args: &Map<String, Value>) -> Value {
    let engaged = args
        .get("engaged")
        .or_else(|| args.get("enabled"))
        .or_else(|| args.get("paused"))
        .and_then(|v| v.as_bool());
    let reason = args
        .get("reason")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);

    let ks = {
        let mut store = state
            .screen_safety_store()
            .write()
            .unwrap_or_else(|e| e.into_inner());
        let cur = store
            .kill_switch
            .get("engaged")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let next_engaged = engaged.unwrap_or(!cur);
        let next = json!({
            "engaged": next_engaged,
            "engaged_by": if next_engaged { json!("actor:coordinator") } else { Value::Null },
            "engaged_at": if next_engaged { Value::String(crate::state::now_iso_utc()) } else { Value::Null },
            "reason": reason.as_deref().unwrap_or(""),
            "item_id": Value::Null,
        });
        store.kill_switch = next.clone();
        next
    };
    #[cfg(not(test))]
    {
        let dir = state.data_dir_resolved();
        if fs::create_dir_all(&dir).is_ok() {
            if let Ok(raw) = serde_json::to_string_pretty(&json!({ "kill_switch": ks })) {
                let _ = fs::write(dir.join("safety-state.json"), raw);
            }
        }
    }
    state.broadcast_ws(&json!({ "type": "safety:kill-switch", "kill_switch": ks }));
    let eng = ks.get("engaged").and_then(|v| v.as_bool()).unwrap_or(false);
    json!({
        "ok": true,
        "tool": "safety__freedom_pause",
        "engaged": eng,
        "kill_switch": ks,
        "summary": if eng { "Freedom Pause engaged" } else { "Freedom Pause disengaged" },
    })
}

// ------------------------------------------------------------------ Workspace Snapshot & Verified Speaker

fn resolve_verified_speaker(
    state: &DaemonState,
    user_event_id: Option<&str>,
    similarity_override: Option<f64>,
) -> Option<VerifiedSpeaker> {
    let sp = user_event_id
        .and_then(|eid| state.resolve_speaker_for_desk_event(eid))
        .or_else(|| state.resolve_owner_voice_profile())?;
    Some(VerifiedSpeaker {
        display_name: sp.display_name,
        actor_id: sp.speaker_id,
        verified_voice_signature: sp.verified_voice_signature || similarity_override.is_some(),
        similarity: similarity_override,
    })
}

pub(crate) fn build_workspace_snapshot(
    state: &DaemonState,
    target_actor_ids: &[String],
) -> String {
    let teammates = extract_teammates(state);
    let total_teammates = teammates.len();
    let active_count = teammates.iter().filter(|t| t.is_active).count();
    let idle_count = total_teammates.saturating_sub(active_count);

    let mut actor_lines: Vec<String> = teammates
        .iter()
        .take(MAX_PROMPT_ACTORS)
        .map(|t| match t.working_on.as_deref() {
            Some(work) => format!(
                "- {} ({}, {}, {}) — {}",
                t.name,
                t.provider,
                t.status,
                t.idle_label,
                truncate_str(work, 80)
            ),
            None => format!("- {} ({}, {}, {})", t.name, t.provider, t.status, t.idle_label),
        })
        .collect();
    if total_teammates > MAX_PROMPT_ACTORS {
        let remaining = total_teammates - MAX_PROMPT_ACTORS;
        actor_lines.push(format!(
            "- ... plus {remaining} more idle teammates ({active_count} active, {idle_count} idle total)."
        ));
    }

    let pending_decisions = state
        .list_decisions(Some("pending"))
        .get("decisions")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let decision_lines: Vec<String> = pending_decisions
        .iter()
        .take(5)
        .filter_map(|d| {
            let title = d.get("title").and_then(|v| v.as_str())?;
            let id = d.get("decision_id").and_then(|v| v.as_str()).unwrap_or("");
            Some(format!("- [{id}] {title}"))
        })
        .collect();

    let kill_switch_engaged = state
        .screen_safety_store()
        .read()
        .ok()
        .and_then(|s| s.kill_switch.get("engaged").and_then(|v| v.as_bool()))
        .unwrap_or(false);

    let (sw, sh) = state.computer_rpc().latest_frame_dims();
    let mut dynamic_ctx = String::new();
    if sw > 0 && sh > 0 {
        dynamic_ctx.push_str(&format!("Screen resolution: {sw}x{sh}\n"));
    }
    if actor_lines.is_empty() {
        dynamic_ctx.push_str("Connected teammates: none right now.");
    } else {
        dynamic_ctx.push_str(&format!(
            "Connected teammates ({total_teammates} total: {active_count} active, {idle_count} idle):\n"
        ));
        dynamic_ctx.push_str(&actor_lines.join("\n"));
    }
    if !decision_lines.is_empty() {
        dynamic_ctx.push_str("\nPending decisions:\n");
        dynamic_ctx.push_str(&decision_lines.join("\n"));
    }
    if kill_switch_engaged {
        dynamic_ctx.push_str("\nFreedom Pause: ENGAGED");
    }
    if !target_actor_ids.is_empty() {
        dynamic_ctx.push_str(&format!(
            "\nTargeted actors: {}",
            target_actor_ids.join(", ")
        ));
    }

    // Standing instructions (`coordinator-instructions.md`), `memory.json`, `AGENTS.md`,
    // `CLAUDE.md`, `GEMINI.md`, skills, and custom pointer docs live in Zone 0
    // (`Arc<CompiledPrefix>` via `ContextMountManager`) — ZERO hot-path disk reads here!
    dynamic_ctx
}

/// Helper kept for compatibility with tests verifying byte-identical static prefix + dynamic speaker/workspace injection.
#[cfg(test)]
pub(crate) fn build_chat_messages(
    state: &DaemonState,
    coord_name: &str,
    user_text: &str,
    user_event_id: &str,
    target_actor_ids: &[String],
) -> Vec<Value> {
    let sys_prompt = state
        .coordinator_runtime()
        .harness()
        .compiled_tier0_prefix(coord_name);
    let mut messages = vec![json!({
        "role": "system",
        "content": sys_prompt.as_str(),
    })];

    for hist in state.coordinator_runtime().harness().memory.history_messages() {
        messages.push(hist.to_openai_value());
    }

    let speaker = resolve_verified_speaker(state, Some(user_event_id), None);
    let workspace = build_workspace_snapshot(state, target_actor_ids);
    let trailing = build_trailing_user_message(speaker.as_ref(), &workspace, user_text);
    messages.push(json!({ "role": "user", "content": trailing }));
    messages
}

// ------------------------------------------------------------------ Hardened Decision Action Executor (Zero-Bypass `libaction_gate`)

pub fn execute_decision_action(
    state: &DaemonState,
    decision: &Decision,
    choice: &DecisionChoice,
    choice_kind: &str,
    actor: &str,
) -> Value {
    let action_spec = resolve_action_spec(decision, choice);
    let receipt = match action_spec {
        Some(spec) => run_action_spec(state, decision, choice, &spec),
        None => {
            if choice_kind == "jump_to_worker" {
                json!({
                    "executed": true,
                    "ok": true,
                    "kind": "jump_to_worker",
                    "worker_id": decision.worker_id,
                    "summary": format!("Focused worker {}", decision.worker_id.as_deref().unwrap_or("surface")),
                })
            } else if let Some(ref url) = choice
                .metadata
                .get("url")
                .and_then(|v| v.as_str())
                .filter(|u| is_safe_http_url(u))
            {
                json!({
                    "executed": true,
                    "ok": true,
                    "kind": "open_url",
                    "url": url,
                    "summary": format!("Opened {url}"),
                })
            } else if let Some(ref worker_id) =
                decision.worker_id.as_deref().filter(|w| !w.is_empty())
            {
                let steer_text = format!(
                    "Decision '{}' ({}) resolved by {}: {} ({})",
                    decision.title, decision.decision_id, actor, choice.label, choice.id
                );
                let forwarded = forward_actor_steer(state, &[worker_id.to_string()], &steer_text);
                json!({
                    "executed": forwarded,
                    "ok": true,
                    "kind": if forwarded { "actor_steer" } else { "recorded" },
                    "worker_id": worker_id,
                    "forwarded": forwarded,
                    "summary": if forwarded {
                        format!("Delivered '{}' to {}", choice.label, worker_id)
                    } else {
                        format!("Recorded '{}' for '{}' (no executable action payload attached)", choice.label, decision.title)
                    },
                })
            } else {
                json!({
                    "executed": false,
                    "ok": true,
                    "kind": "recorded",
                    "summary": format!("Recorded '{}' for '{}'", choice.label, decision.title),
                })
            }
        }
    };

    if receipt.get("executed").and_then(|v| v.as_bool()) == Some(true) {
        state.coordinator_runtime().record_decision_executed();
    }

    let identity: Value = state.coordinator_runtime().resolve_identity(state);
    let coord_id = identity
        .get("id")
        .and_then(|v: &Value| v.as_str())
        .unwrap_or("coordinator:local");
    let coord_name = identity
        .get("name")
        .and_then(|v: &Value| v.as_str())
        .unwrap_or("Coordinator");
    let summary_text = receipt
        .get("summary")
        .and_then(|v| v.as_str())
        .unwrap_or("Decision resolved");
    let receipt_event_id = format!("desk:decision:{}:{}", decision.decision_id, choice.id);
    let mut ev = Map::new();
    ev.insert("id".to_string(), Value::String(receipt_event_id));
    ev.insert("actor_id".to_string(), Value::String(coord_id.to_string()));
    ev.insert("actor_name".to_string(), Value::String(coord_name.to_string()));
    ev.insert("mine".to_string(), Value::Bool(false));
    ev.insert("modality".to_string(), Value::String("decision".to_string()));
    ev.insert("text".to_string(), Value::String(summary_text.to_string()));
    ev.insert("partial".to_string(), Value::Bool(false));
    ev.insert(
        "decision_id".to_string(),
        Value::String(decision.decision_id.clone()),
    );
    if let Some(ref wid) = decision.worker_id {
        ev.insert("worker_id".to_string(), Value::String(wid.clone()));
    }
    let _ = state.append_or_update_desk_event(&ev);

    receipt
}

fn resolve_action_spec(decision: &Decision, choice: &DecisionChoice) -> Option<Value> {
    if let Some(action) = choice.metadata.get("action") {
        if action.is_object() {
            return Some(action.clone());
        }
    }
    if choice.metadata.get("argv").is_some()
        || choice.metadata.get("command").is_some()
        || choice.metadata.get("shell").is_some()
        || choice.metadata.get("callback_url").is_some()
        || choice.metadata.get("steer").is_some()
    {
        return Some(Value::Object(choice.metadata.clone()));
    }
    if let Some(meta_obj) = decision.metadata.as_object() {
        if let Some(actions_map) = meta_obj.get("actions").and_then(|v| v.as_object()) {
            if let Some(per_choice) = actions_map.get(&choice.id) {
                if per_choice.is_object() {
                    return Some(per_choice.clone());
                }
            }
        }
        let lower_kind = choice.kind.to_lowercase();
        let is_negative = matches!(
            lower_kind.as_str(),
            "dismiss" | "reject" | "deny" | "hold" | "pause" | "cancel"
        );
        if !is_negative {
            if let Some(action) = meta_obj.get("action") {
                if action.is_object() {
                    return Some(action.clone());
                }
            }
        }
    }
    None
}

fn run_action_spec(
    state: &DaemonState,
    decision: &Decision,
    choice: &DecisionChoice,
    spec: &Value,
) -> Value {
    let Some(obj) = spec.as_object() else {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "invalid",
            "summary": "Action payload is not a JSON object",
        });
    };

    let explicit_kind = obj
        .get("kind")
        .or_else(|| obj.get("type"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_lowercase();

    if explicit_kind == "command"
        || explicit_kind == "exec"
        || explicit_kind == "shell"
        || obj.get("argv").is_some()
        || obj.get("command").is_some()
        || obj.get("shell").is_some()
    {
        return execute_command_action(state, decision, choice, obj);
    }

    if explicit_kind == "steer"
        || explicit_kind == "actor_steer"
        || obj.get("steer").is_some()
        || obj.get("target_actor_ids").is_some()
    {
        let mut targets: Vec<String> = obj
            .get("target_actor_ids")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        if targets.is_empty() {
            if let Some(w) = obj
                .get("worker_id")
                .and_then(|v| v.as_str())
                .or(decision.worker_id.as_deref())
            {
                if !w.trim().is_empty() {
                    targets.push(w.trim().to_string());
                }
            }
        }
        let steer_text = obj
            .get("text")
            .or_else(|| obj.get("steer"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| format!("{}: {}", choice.label, decision.title));
        let forwarded = forward_actor_steer(state, &targets, &steer_text);
        return json!({
            "executed": true,
            "ok": true,
            "kind": "actor_steer",
            "target_actor_ids": targets,
            "text": steer_text,
            "forwarded_upstream": forwarded,
            "summary": format!("Steered {} ({})", targets.join(", "), choice.label),
        });
    }

    if explicit_kind == "http"
        || explicit_kind == "callback"
        || explicit_kind == "webhook"
        || obj.get("callback_url").is_some()
    {
        let url = obj
            .get("callback_url")
            .or_else(|| obj.get("url"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let method = obj.get("method").and_then(|v| v.as_str()).unwrap_or("POST");
        let payload = obj.get("body").cloned().unwrap_or_else(|| {
            json!({
                "decision_id": decision.decision_id,
                "choice_id": choice.id,
                "choice_label": choice.label,
            })
        });
        return execute_http_callback(url, method, &payload, choice);
    }

    if explicit_kind == "open_url" || explicit_kind == "open_proof" || obj.get("url").is_some() {
        let url = obj.get("url").and_then(|v| v.as_str()).unwrap_or("");
        if !is_safe_http_url(url) {
            return json!({
                "executed": false,
                "ok": false,
                "kind": "open_url",
                "summary": "Refused non-http(s) URL in decision action",
            });
        }
        let mut opened_os = false;
        if obj.get("execute_open").and_then(|v| v.as_bool()) == Some(true) {
            #[cfg(target_os = "macos")]
            {
                opened_os = Command::new("/usr/bin/open")
                    .arg(url)
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                    .map(|s| s.success())
                    .unwrap_or(false);
            }
        }
        return json!({
            "executed": true,
            "ok": true,
            "kind": "open_url",
            "url": url,
            "opened_os": opened_os,
            "summary": format!("Opened {url}"),
        });
    }

    json!({
        "executed": false,
        "ok": true,
        "kind": explicit_kind,
        "summary": format!("Recorded '{}' for '{}'", choice.label, decision.title),
    })
}

/// Zero-bypass command execution: ALWAYS evaluates `libaction_gate.dylib` (`action_gate_eval_json`)
/// plus hardcoded catastrophic shell safety floor BEFORE spawning any command or `/bin/sh -c`!
fn is_hard_denied_shell_command(state: &DaemonState, raw_cmd: &str) -> Option<String> {
    let gate_req = json!({
        "cmd": {
            "verb": "type",
            "raw": raw_cmd,
            "text": raw_cmd,
        },
        "platform": "macos",
        "mode": "mutating",
        "threshold": 0.6,
        "levels": 5,
        "fast_path": true,
        "allow_fast": true,
        "confirmations": true,
        "require_known_focus": false,
        "decider_score": 0.0,
    });
    if let Ok(res) = state.evaluate_action_gate(&gate_req) {
        if res
            .get("verdict")
            .and_then(|v| v.get("action"))
            .and_then(|v| v.as_str())
            .map(|a| a.eq_ignore_ascii_case("deny"))
            .unwrap_or(false)
        {
            let reason = res
                .get("verdict")
                .and_then(|v| v.get("reason"))
                .and_then(|v| v.as_str())
                .unwrap_or("hard-denied by libaction_gate");
            return Some(reason.to_string());
        }
    }
    // Secondary failsafe when dylib is disabled in unit tests (`enable_native_engines = false`)
    let low = raw_cmd.to_ascii_lowercase();
    if low.contains("sudo rm -rf /")
        || low.contains("rm -rf /")
        || (low.contains("curl ") && (low.contains("| bash") || low.contains("| sh")))
    {
        return Some("catastrophic shell pattern hard-denied by action_gate floor".to_string());
    }
    None
}

fn execute_command_action(
    state: &DaemonState,
    decision: &Decision,
    choice: &DecisionChoice,
    obj: &Map<String, Value>,
) -> Value {
    let cwd = obj
        .get("cwd")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let raw_cmd_preview: String;
    let mut cmd = if let Some(argv) = obj.get("argv").and_then(|v| v.as_array()) {
        let parts: Vec<String> = argv
            .iter()
            .filter_map(|v| v.as_str().map(String::from))
            .collect();
        if parts.is_empty() {
            return json!({
                "executed": false,
                "ok": false,
                "kind": "command",
                "summary": "Decision command argv was empty",
            });
        }
        raw_cmd_preview = parts.join(" ");
        let mut c = Command::new(&parts[0]);
        if parts.len() > 1 {
            c.args(&parts[1..]);
        }
        c
    } else if let Some(shell_cmd) = obj
        .get("shell")
        .or_else(|| obj.get("command"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        raw_cmd_preview = shell_cmd.to_string();
        let mut c = Command::new("/bin/sh");
        c.arg("-c").arg(shell_cmd);
        c
    } else {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "command",
            "summary": "Decision command missing argv/shell",
        });
    };

    // Zero-bypass action_gate check before spawning!
    if let Some(deny_reason) = is_hard_denied_shell_command(state, &raw_cmd_preview) {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "command",
            "denied_by": "action_gate",
            "error": deny_reason,
            "summary": format!("Blocked '{}' by action_gate: {deny_reason}", choice.label),
        });
    }

    if let Some(dir) = cwd {
        cmd.current_dir(dir);
    }
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let started = Instant::now();
    match cmd.spawn() {
        Ok(mut child) => {
            let timeout = Duration::from_secs(
                obj.get("timeout_secs")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(10)
                    .clamp(1, 30),
            );
            loop {
                match child.try_wait() {
                    Ok(Some(_)) => break,
                    Ok(None) => {
                        if started.elapsed() >= timeout {
                            let _ = child.kill();
                            let _ = child.wait();
                            return json!({
                                "executed": true,
                                "ok": false,
                                "kind": "command",
                                "timed_out": true,
                                "duration_ms": started.elapsed().as_millis() as u64,
                                "summary": format!("Timed out running '{}' for '{}'", choice.label, decision.title),
                            });
                        }
                        thread::sleep(Duration::from_millis(15));
                    }
                    Err(e) => {
                        return json!({
                            "executed": true,
                            "ok": false,
                            "kind": "command",
                            "error": e.to_string(),
                            "summary": format!("Failed waiting on '{}': {e}", choice.label),
                        });
                    }
                }
            }
            match child.wait_with_output() {
                Ok(out) => {
                    let exit_code = out.status.code().unwrap_or(-1);
                    let ok = out.status.success();
                    let stdout = redact_before_truncate(&String::from_utf8_lossy(&out.stdout), 600);
                    let stderr = redact_before_truncate(&String::from_utf8_lossy(&out.stderr), 400);
                    let detail = if !stdout.is_empty() {
                        stdout.lines().next().unwrap_or("").trim().to_string()
                    } else if !stderr.is_empty() {
                        stderr.lines().next().unwrap_or("").trim().to_string()
                    } else {
                        format!("exit {exit_code}")
                    };
                    let summary = if ok {
                        format!("Ran '{}' ({}): {}", choice.label, decision.title, detail)
                    } else {
                        format!(
                            "Failed '{}' ({}, exit {}): {}",
                            choice.label, decision.title, exit_code, detail
                        )
                    };
                    json!({
                        "executed": true,
                        "ok": ok,
                        "kind": "command",
                        "exit_code": exit_code,
                        "stdout": stdout,
                        "stderr": stderr,
                        "duration_ms": started.elapsed().as_millis() as u64,
                        "summary": summary,
                    })
                }
                Err(e) => json!({
                    "executed": true,
                    "ok": false,
                    "kind": "command",
                    "error": e.to_string(),
                    "summary": format!("Failed collecting output for '{}': {e}", choice.label),
                }),
            }
        }
        Err(e) => json!({
            "executed": false,
            "ok": false,
            "kind": "command",
            "error": e.to_string(),
            "summary": format!("Could not spawn '{}': {e}", choice.label),
        }),
    }
}

fn execute_http_callback(
    url: &str,
    method: &str,
    payload: &Value,
    choice: &DecisionChoice,
) -> Value {
    let Some(parsed) = parse_http_or_https_url(url) else {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "callback",
            "summary": format!("Invalid callback URL: {url}"),
        });
    };
    if !is_loopback_host(&parsed.host) {
        return json!({
            "executed": false,
            "ok": false,
            "kind": "callback",
            "summary": format!("Refused non-loopback HTTP callback host: {}", parsed.host),
        });
    }
    let body = serde_json::to_string(payload).unwrap_or_else(|_| "{}".to_string());
    let provider = OpenAiCompatibleProvider::new();
    match provider.simple_json_request(url, method, &body, None, Duration::from_secs(5)) {
        Ok((status, resp_body)) => {
            let ok = (200..300).contains(&status);
            json!({
                "executed": true,
                "ok": ok,
                "kind": "callback",
                "url": url,
                "status_code": status,
                "response": redact_before_truncate(&resp_body, 400),
                "summary": format!("Executed '{}' callback ({} -> HTTP {})", choice.label, parsed.path, status),
            })
        }
        Err(err) => json!({
            "executed": true,
            "ok": false,
            "kind": "callback",
            "url": url,
            "error": err,
            "summary": format!("Callback failed for '{}': {err}", choice.label),
        }),
    }
}

fn forward_actor_steer(state: &DaemonState, targets: &[String], text: &str) -> bool {
    state.voice_runtime().enqueue_heard_line(text, targets);
    if !targets.is_empty() {
        let _ = state.dispatch_wake_or_steer(targets, text, "decision");
    }
    true
}

// ------------------------------------------------------------------ Endpoint Discovery & TTS Helpers

fn is_safe_http_url(raw: &str) -> bool {
    let t = raw.trim();
    t.starts_with("http://") || t.starts_with("https://")
}

fn infer_provider_from_url(base_url: &str, model: &str) -> String {
    let lower_url = base_url.to_lowercase();
    let lower_model = model.to_lowercase();
    if lower_url.contains(":8181") || lower_model.contains("mlx") || lower_model.contains("qwen4") {
        return "mlx".to_string();
    }
    if lower_url.contains(":11434") {
        return "ollama".to_string();
    }
    if lower_url.contains(":1234") {
        return "lmstudio".to_string();
    }
    if lower_url.contains(":8182") || lower_model.contains("glimmer") {
        return "local".to_string();
    }
    if lower_url.contains("openai.com") {
        return "openai".to_string();
    }
    if lower_url.contains("anthropic.com") {
        return "claude".to_string();
    }
    if lower_url.contains("generativelanguage.googleapis.com") {
        return "gemini".to_string();
    }
    "local".to_string()
}

fn discover_endpoint(
    provider: &OpenAiCompatibleProvider,
    settings: &CoordinatorSettings,
) -> Option<ResolvedEndpoint> {
    if let Some(ref base) = settings.base_url {
        let base_clean = base.trim_end_matches('/').to_string();
        let model = settings
            .model
            .clone()
            .or_else(|| probe_models_and_pick(provider, &base_clean))
            .unwrap_or_else(|| "default".to_string());
        let prov = settings
            .provider
            .clone()
            .unwrap_or_else(|| infer_provider_from_url(&base_clean, &model));
        return Some(ResolvedEndpoint {
            base_url: base_clean,
            model,
            provider: prov,
            source: "configured".to_string(),
        });
    }

    let candidates: [(&str, &str); 5] = [
        ("http://127.0.0.1:8181/v1", "mlx"),
        ("http://127.0.0.1:8182/v1", "local"),
        ("http://127.0.0.1:11434/v1", "ollama"),
        ("http://127.0.0.1:1234/v1", "lmstudio"),
        ("http://127.0.0.1:8000/v1", "local"),
    ];

    for (base, default_provider) in candidates {
        if let Some(picked_model) = probe_models_and_pick(provider, base) {
            let model = settings.model.clone().unwrap_or(picked_model);
            let prov = settings
                .provider
                .clone()
                .unwrap_or_else(|| default_provider.to_string());
            return Some(ResolvedEndpoint {
                base_url: base.to_string(),
                model,
                provider: prov,
                source: "auto-detected-loopback".to_string(),
            });
        }
    }

    None
}

fn probe_models_and_pick(provider: &OpenAiCompatibleProvider, base_url: &str) -> Option<String> {
    let models_url = format!("{}/models", base_url.trim_end_matches('/'));
    let (status, body) = provider
        .simple_json_request(&models_url, "GET", "", None, Duration::from_millis(250))
        .ok()?;
    if !(200..300).contains(&status) {
        return None;
    }
    let val: Value = serde_json::from_str(&body).ok()?;
    let ids: Vec<String> = val
        .get("data")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|item| item.get("id").and_then(|v| v.as_str()).map(String::from))
                .collect()
        })
        .unwrap_or_default();
    pick_best_chat_model(&ids)
}

fn pick_best_chat_model(ids: &[String]) -> Option<String> {
    if ids.is_empty() {
        return None;
    }
    let is_non_chat = |id: &str| {
        let l = id.to_lowercase();
        l.contains("tts")
            || l.contains("ideogram")
            || l.contains("whisper")
            || l.contains("parakeet")
            || l.contains("embed")
            || l.contains("flux")
            || l.contains("rerank")
    };
    let chat_ids: Vec<&String> = ids.iter().filter(|id| !is_non_chat(id)).collect();
    if chat_ids.is_empty() {
        return ids.first().cloned();
    }
    for needle in ["qwen4-35b", "qwen4", "mlx", "instruct", "chat", "glimmer"] {
        if let Some(hit) = chat_ids
            .iter()
            .find(|id| id.to_lowercase().contains(needle) && !id.to_lowercase().contains("-base"))
        {
            return Some((*hit).clone());
        }
    }
    chat_ids
        .iter()
        .find(|id| !id.to_lowercase().contains("-base"))
        .or_else(|| chat_ids.first())
        .map(|s| (*s).clone())
}

fn probe_http_ready(url: &str, timeout_ms: u64) -> bool {
    OpenAiCompatibleProvider::new()
        .simple_json_request(url, "GET", "", None, Duration::from_millis(timeout_ms))
        .map(|(status, _)| (200..400).contains(&status))
        .unwrap_or(false)
}

fn tts_health_url(tts_url: &str) -> String {
    if let Some(parsed) = parse_http_or_https_url(tts_url) {
        return format!("http://{}:{}/health", parsed.host, parsed.port);
    }
    "http://127.0.0.1:8179/health".to_string()
}

fn resolve_api_key(settings: &CoordinatorSettings) -> Option<String> {
    if let Ok(v) = std::env::var("XDIVE_COORDINATOR_API_KEY") {
        if !v.trim().is_empty() {
            return Some(v.trim().to_string());
        }
    }
    if let Some(ref env_name) = settings.api_key_env {
        if let Ok(v) = std::env::var(env_name) {
            if !v.trim().is_empty() {
                return Some(v.trim().to_string());
            }
        }
    }
    None
}

pub(crate) fn normalize_tts_say_url(raw: &str) -> String {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return DEFAULT_TTS_URL.to_string();
    }
    if trimmed.to_ascii_lowercase().contains("/audio/") {
        return trimmed.to_string();
    }
    if trimmed.to_ascii_lowercase().ends_with("/v1") {
        return format!("{trimmed}/audio/say");
    }
    trimmed.to_string()
}

fn speak_reply(
    provider: &OpenAiCompatibleProvider,
    state: &DaemonState,
    settings: &CoordinatorSettings,
    text: &str,
) -> String {
    if settings.tts_enabled == Some(false)
        || std::env::var("XDIVE_COORDINATOR_TTS_MUTE").as_deref() == Ok("1")
    {
        return "muted".to_string();
    }
    let clean = text.trim();
    if clean.is_empty() {
        return "empty".to_string();
    }
    let est_ms =
        crate::voice::own_voice_echo::TtsEchoTracker::estimate_duration_ms(clean, settings.tts_rate);
    let raw_tts_url = settings
        .tts_url
        .clone()
        .unwrap_or_else(|| DEFAULT_TTS_URL.to_string());
    let tts_url = normalize_tts_say_url(&raw_tts_url);
    if let Some(parsed) = parse_http_or_https_url(&tts_url) {
        if is_loopback_host(&parsed.host) {
            let mut payload = json!({ "input": clean });
            if let Some(ref voice) = settings.tts_voice {
                payload["voice"] = Value::String(voice.clone());
            }
            if let Some(rate) = settings.tts_rate {
                payload["speed"] = json!(rate);
            }
            let body = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_string());
            state.tts_echo().mark_tts_started(clean, est_ms);
            if let Ok((status, _)) =
                provider.simple_json_request(&tts_url, "POST", &body, None, Duration::from_secs(6))
            {
                if (200..300).contains(&status) {
                    return "spoken_via_voice_local".to_string();
                }
                state.tts_echo().mark_tts_stopped();
                return format!("voice_local_http_{status}");
            }
            state.tts_echo().mark_tts_stopped();
        }
    }
    "tts_unreachable".to_string()
}

#[allow(clippy::too_many_arguments)]
fn publish_coord_event(
    state: &DaemonState,
    event_id: &str,
    actor_id: &str,
    actor_name: &str,
    modality: &str,
    text: &str,
    partial: bool,
    reply_to: Option<&str>,
) -> Result<Value, crate::state::DaemonError> {
    let mut obj = Map::new();
    obj.insert("id".to_string(), Value::String(event_id.to_string()));
    obj.insert("actor_id".to_string(), Value::String(actor_id.to_string()));
    obj.insert("actor_name".to_string(), Value::String(actor_name.to_string()));
    obj.insert("mine".to_string(), Value::Bool(false));
    obj.insert("modality".to_string(), Value::String(modality.to_string()));
    obj.insert("text".to_string(), Value::String(text.to_string()));
    obj.insert("partial".to_string(), Value::Bool(partial));
    if let Some(rt) = reply_to {
        if !rt.is_empty() {
            obj.insert("reply_to".to_string(), Value::String(rt.to_string()));
        }
    }
    state.append_or_update_desk_event(&obj)
}

fn load_settings_file(path: &Path) -> Option<CoordinatorSettings> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<CoordinatorSettings>(&raw).ok()
}

/// Resolve workspace directory from (1) `XDIVE_WORKSPACE_DIR`, (2) optional `workspace_dir`
/// in `coordinator-config.json` (expanding leading `~/`), (3) process cwd ONLY if it is
/// not filesystem root `/` (macOS LaunchServices launches `.app` bundles with cwd = `/`).
pub(crate) fn resolve_workspace_dir(
    env_workspace: Option<PathBuf>,
    config_workspace: Option<&str>,
    cwd: Option<PathBuf>,
) -> Option<PathBuf> {
    if let Some(p) = env_workspace {
        if p != Path::new("/") && !p.as_os_str().is_empty() {
            return Some(p);
        }
    }
    if let Some(raw) = config_workspace.map(str::trim).filter(|s| !s.is_empty()) {
        let expanded = if let Some(rest) = raw.strip_prefix("~/") {
            std::env::var_os("HOME")
                .map(PathBuf::from)
                .map(|h| h.join(rest))
                .unwrap_or_else(|| PathBuf::from(raw))
        } else {
            PathBuf::from(raw)
        };
        if expanded != Path::new("/") && expanded.is_dir() {
            return Some(expanded);
        }
    }
    if let Some(p) = cwd {
        if p != Path::new("/") && !p.as_os_str().is_empty() {
            return Some(p);
        }
    }
    None
}

pub fn clean_human_actor_name(raw: &str) -> Option<String> {
    let mut cleaned = raw.trim().to_string();
    if cleaned.is_empty() {
        return None;
    }
    let lower = cleaned.to_ascii_lowercase();
    if lower.starts_with("mcp_")
        || lower.starts_with("actor:")
        || (cleaned.len() >= 8 && cleaned.chars().all(|c| c.is_ascii_hexdigit()))
    {
        return None;
    }
    for prefix in ["present:", "ai:", "proc:", "live:"] {
        if cleaned.to_ascii_lowercase().starts_with(prefix) {
            cleaned = cleaned[prefix.len()..].trim().to_string();
        }
    }
    if let Some((_, tail)) = cleaned.split_once('#') {
        let t = tail.trim();
        if !t.is_empty() {
            cleaned = t.to_string();
        }
    }
    if cleaned.is_empty() || cleaned.contains(':') || cleaned.contains('/') || cleaned.contains('_') {
        return None;
    }
    let l = cleaned.to_ascii_lowercase();
    if matches!(
        l.as_str(),
        "xdive" | "system" | "unknown" | "local" | "default" | "agent" | "worker"
    ) {
        return None;
    }
    if cleaned == l {
        let mut chars = cleaned.chars();
        if let Some(first) = chars.next() {
            return Some(format!("{}{}", first.to_uppercase(), chars.as_str()));
        }
    }
    Some(cleaned)
}

fn truncate_str(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        return s.to_string();
    }
    let mut out: String = s.chars().take(max_chars).collect();
    out.push('…');
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};

    fn make_isolated_test_state() -> Arc<DaemonState> {
        let seq = NEXT_COORD_TURN.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "xdive-coord-unit-{}-{seq}",
            std::process::id()
        ));
        let _ = fs::create_dir_all(&dir);
        let mut cfg = crate::state::DaemonConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
        Arc::new(DaemonState::new(cfg))
    }

    fn spawn_mock_openai_sse_server(
        scripted_sse_bodies: Vec<String>,
    ) -> (
        String,
        Arc<Mutex<Vec<String>>>,
        thread::JoinHandle<()>,
    ) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind mock sse");
        let addr = listener.local_addr().unwrap();
        let captured_bodies = Arc::new(Mutex::new(Vec::new()));
        let captured_clone = Arc::clone(&captured_bodies);
        let handle = thread::spawn(move || {
            for sse_payload in scripted_sse_bodies {
                let Ok((mut stream, _)) = listener.accept() else {
                    break;
                };
                let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut content_len: usize = 0;
                loop {
                    let mut line = String::new();
                    let n = reader.read_line(&mut line).unwrap_or(0);
                    if n == 0 || line == "\r\n" || line == "\n" {
                        break;
                    }
                    if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                        content_len = v.trim().parse().unwrap_or(0);
                    }
                }
                let mut body_buf = vec![0u8; content_len];
                if content_len > 0 {
                    let _ = reader.read_exact(&mut body_buf);
                }
                if let Ok(mut g) = captured_clone.lock() {
                    g.push(String::from_utf8_lossy(&body_buf).to_string());
                }
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    sse_payload.len(),
                    sse_payload
                );
                let _ = stream.write_all(resp.as_bytes());
                let _ = stream.flush();
            }
        });
        (format!("http://{addr}/v1"), captured_bodies, handle)
    }

    fn sse_tool_call_frame(calls: Vec<(&str, &str, Value)>) -> String {
        let mut out = String::new();
        for (idx, (id, name, args)) in calls.into_iter().enumerate() {
            let chunk = json!({
                "choices": [{
                    "delta": {
                        "tool_calls": [{
                            "index": idx,
                            "id": id,
                            "type": "function",
                            "function": {
                                "name": name,
                                "arguments": args.to_string(),
                            }
                        }]
                    }
                }]
            });
            out.push_str(&format!("data: {chunk}\n\n"));
        }
        out.push_str("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n");
        out.push_str("data: [DONE]\n\n");
        out
    }

    fn sse_text_frame(text: &str) -> String {
        let chunk = json!({
            "choices": [{
                "delta": { "content": text },
                "finish_reason": "stop"
            }]
        });
        format!("data: {chunk}\n\ndata: [DONE]\n\n")
    }

    #[test]
    fn picks_fast_mlx_chat_model_and_skips_tts_and_base() {
        let ids = vec![
            "Qwen/Qwen3.5-9B-Base".to_string(),
            "mlx-community/Ming-3.0-tts-tiny-bf16".to_string(),
            "ideogram-ai/ideogram-4-fp8".to_string(),
            "mlx-community/Qwen4-35B-A3B-4bit".to_string(),
        ];
        assert_eq!(
            pick_best_chat_model(&ids).as_deref(),
            Some("mlx-community/Qwen4-35B-A3B-4bit")
        );
    }

    #[test]
    fn clean_human_actor_name_rejects_raw_socket_ids() {
        assert_eq!(clean_human_actor_name("mcp_21f46cfc5ea44722"), None);
        assert_eq!(clean_human_actor_name("5bab9ceb"), None);
        assert_eq!(
            clean_human_actor_name("present:t3-ada#ada"),
            Some("Ada".to_string())
        );
    }

    #[test]
    fn decision_respond_executes_safe_command_and_hard_denies_dangerous_shell() {
        let state = make_isolated_test_state();

        let ident = state.coordinator_status();
        assert_eq!(ident.get("name").and_then(|v| v.as_str()), Some("Coordinator"));

        // 1. Safe echo command executes and posts receipt
        let dec_req = json!({
            "decision_id": "dec:real-exec-test",
            "title": "Run verification echo",
            "summary": "Proves real decision action execution in Rust",
            "made_by": "Coordinator",
            "choices": [
                {
                    "id": "run_now",
                    "label": "Run Now",
                    "kind": "approve",
                    "variant": "primary",
                    "metadata": {
                        "action": {
                            "kind": "command",
                            "argv": ["/bin/echo", "REAL_ACTION_EXECUTED_135"]
                        }
                    }
                }
            ]
        });
        state.put_decision(dec_req.as_object().unwrap()).unwrap();
        let resp = state
            .decision_respond(
                "dec:real-exec-test",
                "run_now",
                Some("click"),
                Some("actor:local"),
                None,
                None,
            )
            .unwrap();
        assert_eq!(resp["ok"], true);
        assert_eq!(resp["execution"]["executed"], true);
        assert!(resp["execution"]["stdout"]
            .as_str()
            .unwrap_or("")
            .contains("REAL_ACTION_EXECUTED_135"));

        // 2. Hostile `/bin/sh -c "sudo rm -rf /"` MUST be hard-denied by zero-bypass action_gate!
        let bad_dec = json!({
            "decision_id": "dec:hostile-shell",
            "title": "Dangerous shell",
            "choices": [{
                "id": "nuke",
                "label": "Run Shell",
                "kind": "approve",
                "metadata": {
                    "action": {
                        "kind": "shell",
                        "shell": "sudo rm -rf /"
                    }
                }
            }]
        });
        state.put_decision(bad_dec.as_object().unwrap()).unwrap();
        let bad_resp = state
            .decision_respond(
                "dec:hostile-shell",
                "nuke",
                Some("click"),
                Some("actor:local"),
                None,
                None,
            )
            .unwrap();
        assert_eq!(bad_resp["execution"]["executed"], false);
        assert_eq!(bad_resp["execution"]["ok"], false);
        assert_eq!(bad_resp["execution"]["denied_by"], "action_gate");
    }

    #[test]
    fn goose_multi_step_turn_executes_4_screen_ops_and_emits_guaranteed_done() {
        let state = make_isolated_test_state();
        state
            .register_present(
                "mcp_robbie",
                json!({
                    "name": "Robbie",
                    "provider": "claude",
                    "working_on": "Fixing popover layout",
                    "ago_s": 12.0
                })
                .as_object()
                .unwrap(),
            )
            .unwrap();

        // 4 sequential tool calls in 1 user turn (3 screen/actor/safety steps + final grounded summary)
        let (base_url, captured_bodies, server_handle) = spawn_mock_openai_sse_server(vec![
            sse_tool_call_frame(vec![
                ("call_1", "actor__list", json!({})),
                ("call_2", "decision__list", json!({})),
            ]),
            sse_tool_call_frame(vec![(
                "call_3",
                "actor__delegate",
                json!({"target": "Robbie", "text": "Wrap up the popover fix"}),
            )]),
            sse_tool_call_frame(vec![(
                "call_4",
                "safety__freedom_pause",
                json!({"engaged": true, "reason": "Test multi-step pause"}),
            )]),
            sse_text_frame("Checked teammates, messaged Robbie, and engaged Freedom Pause."),
        ]);

        let mut patch = Map::new();
        patch.insert("base_url".to_string(), Value::String(base_url));
        patch.insert("model".to_string(), Value::String("mock-qwen4".to_string()));
        patch.insert("tts_enabled".to_string(), Value::Bool(false));
        let _ = state.coordinator_runtime().update_settings(&patch);

        let (sub_id, rx) = state.subscribe_ws();
        state.coordinator_runtime().run_turn_blocking(
            Arc::clone(&state),
            "desk:coord:multi-step-1".to_string(),
            "desk:user:multi-step-1".to_string(),
            "Check teammates, message Robbie, and engage freedom pause.".to_string(),
            "typed".to_string(),
            Vec::new(),
            Some(false),
        );
        server_handle.join().unwrap();
        state.unsubscribe_ws(sub_id);

        // 4 LLM steps executed cleanly in 1 turn!
        let bodies = captured_bodies.lock().unwrap();
        assert_eq!(bodies.len(), 4, "expected 4 Goose StateMachine inference steps");
        // Verify Tier-0 native tools array was sent in OpenAI format
        assert!(bodies[0].contains("\"tools\""));
        assert!(bodies[0].contains("\"screen__act\""));

        // Verify Freedom Pause actually mutated daemon state
        assert_eq!(
            state
                .screen_safety_store()
                .read()
                .unwrap()
                .kill_switch
                .get("engaged")
                .and_then(|v| v.as_bool()),
            Some(true)
        );

        // Verify WS emitted canonical `coordinator:event` AND guaranteed `coordinator:done`
        let mut saw_canonical_done = false;
        let mut saw_compat_done = false;
        while let Ok(raw) = rx.try_recv() {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                if v["type"] == "coordinator:event"
                    && v["event"]["kind"] == EVENT_TURN_COMPLETED
                {
                    saw_canonical_done = true;
                }
                if v["type"] == "coordinator:done" {
                    saw_compat_done = true;
                }
            }
        }
        assert!(saw_canonical_done, "must emit canonical turn.completed");
        assert!(saw_compat_done, "must emit compat coordinator:done");
        assert!(state.coordinator_runtime().active_turn_status().is_none());
    }

    #[test]
    fn shared_voice_and_typed_memory_resolves_it_and_preserves_verified_speaker() {
        let state = make_isolated_test_state();

        // Register Neon as an AI teammate to ensure Coordinator NEVER mistakes the human for Neon!
        state
            .register_present(
                "t3-neon-5bab9ceb#neon",
                json!({ "name": "Neon", "provider": "antigravity" })
                    .as_object()
                    .unwrap(),
            )
            .unwrap();

        let ev1 = json!({
            "id": "ev:spk:1",
            "role": "user",
            "mine": true,
            "modality": "voice",
            "text": "go to x.com and type 2048",
            "speaker_id": "person:jibran",
            "speaker_name": "Jibran Akhtar",
            "speaker_verified": true,
            "partial": false
        });
        state
            .append_or_update_desk_event(ev1.as_object().unwrap())
            .unwrap();

        let (base_url, captured_bodies, server_handle) = spawn_mock_openai_sse_server(vec![
            sse_text_frame("Ready to open x.com and type 2048 when you say go."),
            sse_text_frame("Done, opened x.com and typed 2048, Jibran."),
        ]);
        let mut patch = Map::new();
        patch.insert("base_url".to_string(), Value::String(base_url));
        patch.insert("model".to_string(), Value::String("mock-qwen4".to_string()));
        patch.insert("tts_enabled".to_string(), Value::Bool(false));
        let _ = state.coordinator_runtime().update_settings(&patch);

        // Turn 1 (voice)
        state.coordinator_runtime().run_turn_blocking(
            Arc::clone(&state),
            "desk:coord:mem-1".to_string(),
            "ev:spk:1".to_string(),
            "go to x.com and type 2048".to_string(),
            "voice".to_string(),
            Vec::new(),
            Some(false),
        );

        // Turn 2 (typed): "okay do it" -> MUST carry Turn 1 in shared memory AND verified `[Speaker] Jibran Akhtar`
        let ev2 = json!({
            "id": "ev:spk:2",
            "role": "user",
            "mine": true,
            "modality": "typed",
            "text": "okay do it",
            "speaker_id": "person:jibran",
            "speaker_name": "Jibran Akhtar",
            "speaker_verified": true,
            "partial": false
        });
        state
            .append_or_update_desk_event(ev2.as_object().unwrap())
            .unwrap();

        state.coordinator_runtime().run_turn_blocking(
            Arc::clone(&state),
            "desk:coord:mem-2".to_string(),
            "ev:spk:2".to_string(),
            "okay do it".to_string(),
            "typed".to_string(),
            Vec::new(),
            Some(false),
        );
        server_handle.join().unwrap();

        let bodies = captured_bodies.lock().unwrap();
        assert_eq!(bodies.len(), 2);
        let req1: Value = serde_json::from_str(&bodies[0]).unwrap();
        let req2: Value = serde_json::from_str(&bodies[1]).unwrap();
        // Byte-identical static messages[0] across turns for KV prefix cache!
        assert_eq!(req1["messages"][0]["content"], req2["messages"][0]["content"]);
        // Turn 2 carries Turn 1's context so "it" resolves!
        assert!(bodies[1].contains("go to x.com and type 2048"));
        // Turn 2 carries verified `[Speaker] Jibran Akhtar` (never confused with Neon!)
        assert!(bodies[1].contains("[Speaker] Jibran Akhtar"));
    }

    #[test]
    fn static_system_prefix_is_byte_identical_across_mutating_workspace_state() {
        let state = make_isolated_test_state();
        let m1 = build_chat_messages(&state, "Coordinator", "Status?", "ev:1", &[]);
        let dec_req = json!({
            "decision_id": "dec:cache-test",
            "title": "Deploy release 2.4",
            "summary": "Check KV cache invariance",
            "made_by": "Coordinator",
            "choices": [{ "id": "ok", "label": "Approve", "kind": "approve" }]
        });
        state.put_decision(dec_req.as_object().unwrap()).unwrap();
        let m2 = build_chat_messages(
            &state,
            "Coordinator",
            "What changed?",
            "ev:2",
            &["actor:lisa".to_string()],
        );
        assert_eq!(m1[0]["content"], m2[0]["content"]);
        let user2 = m2.last().unwrap()["content"].as_str().unwrap();
        assert!(user2.contains("Deploy release 2.4"));
        assert!(user2.contains("actor:lisa"));
    }

    #[test]
    fn list_actors_listener_rows_always_include_speaking_boolean_for_swift_decoding() {
        let state = make_isolated_test_state();
        state
            .register_present(
                "t3-neon-5bab9ceb#neon",
                json!({ "name": "Neon", "provider": "antigravity" })
                    .as_object()
                    .unwrap(),
            )
            .expect("register present listener");
        let listed = state.list_actors(None);
        let actors = listed["actors"].as_array().expect("actors array");
        let neon = actors
            .iter()
            .find(|a| a.get("id").and_then(|v| v.as_str()) == Some("t3-neon-5bab9ceb#neon"))
            .expect("registered Neon actor must appear in list_actors");
        assert_eq!(neon.get("speaking").and_then(|v| v.as_bool()), Some(false));
    }

    #[test]
    fn provider_failure_still_emits_guaranteed_coordinator_done_and_clears_active_turn() {
        let state = make_isolated_test_state();
        let mut patch = Map::new();
        // Unreachable loopback port
        patch.insert(
            "base_url".to_string(),
            Value::String("http://127.0.0.1:1/v1".to_string()),
        );
        patch.insert("model".to_string(), Value::String("mock-qwen4".to_string()));
        patch.insert("tts_enabled".to_string(), Value::Bool(false));
        let _ = state.coordinator_runtime().update_settings(&patch);

        let (sub_id, rx) = state.subscribe_ws();
        state.coordinator_runtime().run_turn_blocking(
            Arc::clone(&state),
            "desk:coord:err-1".to_string(),
            "desk:user:err-1".to_string(),
            "hello".to_string(),
            "typed".to_string(),
            Vec::new(),
            Some(false),
        );
        state.unsubscribe_ws(sub_id);

        let mut saw_done = false;
        while let Ok(raw) = rx.try_recv() {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                if v["type"] == "coordinator:done" {
                    saw_done = true;
                }
            }
        }
        assert!(saw_done, "must emit coordinator:done even on provider error");
        assert!(state.coordinator_runtime().active_turn_status().is_none());
    }

    #[test]
    fn voice_harness_turn_executes_4_stroke_smiley_and_zero_bypass_cancel_emits_done() {
        let state = make_isolated_test_state();

        // 1. Voice turn executing 4 screen draw strokes across 3 model steps (no single-step bailout!)
        let (base_url, captured_bodies, server_handle) = spawn_mock_openai_sse_server(vec![
            sse_tool_call_frame(vec![(
                "stroke_1",
                "screen__act",
                json!({"lines": ["circle 640 400 120"]}),
            )]),
            sse_tool_call_frame(vec![
                ("stroke_2", "screen__act", json!({"lines": ["circle 595 365 14"]})),
                ("stroke_3", "screen__act", json!({"lines": ["circle 685 365 14"]})),
            ]),
            sse_tool_call_frame(vec![(
                "stroke_4",
                "screen__act",
                json!({"lines": ["arc 640 420 65 20 160"]}),
            )]),
            sse_text_frame("Finished drawing the smiley face on screen."),
        ]);
        let mut patch = Map::new();
        patch.insert("base_url".to_string(), Value::String(base_url));
        patch.insert("model".to_string(), Value::String("mock-qwen4".to_string()));
        patch.insert("tts_enabled".to_string(), Value::Bool(false));
        let _ = state.coordinator_runtime().update_settings(&patch);

        let (sub_id, rx) = state.subscribe_ws();
        let streamed = Arc::new(Mutex::new(String::new()));
        let streamed_c = Arc::clone(&streamed);
        let outcome = state
            .coordinator_runtime()
            .run_voice_harness_turn(
                &state,
                "sess:voice-smiley",
                "Draw a smiley face on screen",
                Some(0.94),
                TurnCancelToken::new(),
                move |delta| {
                    streamed_c.lock().unwrap().push_str(delta);
                },
            )
            .expect("voice harness turn should succeed");
        server_handle.join().unwrap();
        state.unsubscribe_ws(sub_id);

        assert_eq!(outcome.status, RunStatus::Yielded);
        assert_eq!(outcome.receipts.len(), 4, "all 4 strokes must execute in 1 voice turn");
        assert_eq!(captured_bodies.lock().unwrap().len(), 4);
        assert!(outcome.final_text.contains("smiley face"));
        assert!(streamed.lock().unwrap().contains("smiley face"));

        let mut saw_done = false;
        while let Ok(raw) = rx.try_recv() {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                if v["type"] == "coordinator:done" {
                    saw_done = true;
                }
            }
        }
        assert!(saw_done, "voice turn must broadcast coordinator:done");

        // 2. Cancelled voice turn MUST still emit coordinator:done & turn.cancelled immediately
        let cancel_tok = TurnCancelToken::new();
        cancel_tok.cancel("voice_barge_in");
        let (sub_id2, rx2) = state.subscribe_ws();
        let cancelled_out = state
            .coordinator_runtime()
            .run_voice_harness_turn(
                &state,
                "sess:voice-cancel",
                "never mind",
                Some(0.94),
                cancel_tok,
                |_| {},
            )
            .expect("cancelled turn returns cleanly");
        state.unsubscribe_ws(sub_id2);
        assert_eq!(cancelled_out.status, RunStatus::Cancelled);
        let mut saw_cancel_done = false;
        while let Ok(raw) = rx2.try_recv() {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                if v["type"] == "coordinator:done" {
                    saw_cancel_done = true;
                }
            }
        }
        assert!(saw_cancel_done, "cancelled turn must still broadcast coordinator:done");
    }

    #[test]
    fn phase_4c3_typed_and_voice_turns_share_pointer_mounted_context_with_zero_hot_path_disk_io() {
        let state = make_isolated_test_state();
        let data_dir = state.data_dir_resolved();

        // 1. Write UTF-8 rich standing rules (`—`, `ö`, emoji) + custom `how-our-stack-works.md` pointer doc
        let utf8_rules = "- Always respond crisply — never bloat Zone 0.\n- Prefer native Rust tools over Python 🦀 (über fast).\n";
        std::fs::write(data_dir.join("coordinator-instructions.md"), utf8_rules).unwrap();
        let stack_doc = data_dir.join("how-our-stack-works.md");
        std::fs::write(
            &stack_doc,
            "# How Our Stack Works\n\nTrillion is the free foundation. Media streams via byte ranges.\n",
        )
        .unwrap();

        let status = state.coordinator_runtime().mount_user_pointer(UserMountSpec {
            id: "custom:how-our-stack-works".to_string(),
            path: stack_doc.to_string_lossy().to_string(),
            kind: "instruction_file".to_string(),
            trust_tier: "owner_trusted".to_string(),
            disposition_preference: "indexed_pointer".to_string(),
            priority: 25,
            description: "How Our Stack Works".to_string(),
        });
        assert_eq!(status["ok"], true);
        assert!(status["mounts_count"].as_u64().unwrap_or(0) >= 2);

        let metrics_before = state.coordinator_runtime().context_manager().metrics();

        let (base_url, captured_bodies, server_handle) = spawn_mock_openai_sse_server(vec![
            sse_text_frame("Got it on typed turn."),
            sse_text_frame("Got it on voice turn."),
        ]);
        let mut patch = Map::new();
        patch.insert("base_url".to_string(), Value::String(base_url));
        patch.insert("model".to_string(), Value::String("mock-qwen4".to_string()));
        patch.insert("tts_enabled".to_string(), Value::Bool(false));
        let _ = state.coordinator_runtime().update_settings(&patch);

        // Typed turn
        state.coordinator_runtime().run_turn_blocking(
            Arc::clone(&state),
            "desk:coord:ctx-1".to_string(),
            "ev:ctx:1".to_string(),
            "Check my stack rules".to_string(),
            "typed".to_string(),
            Vec::new(),
            Some(false),
        );

        // Voice turn
        let voice_out = state
            .coordinator_runtime()
            .run_voice_harness_turn(
                &state,
                "sess:voice-ctx",
                "Remind me what we use for media?",
                Some(0.95),
                TurnCancelToken::new(),
                |_| {},
            )
            .expect("voice turn should succeed");
        server_handle.join().unwrap();
        assert_eq!(voice_out.status, RunStatus::Yielded);

        let bodies = captured_bodies.lock().unwrap();
        assert_eq!(bodies.len(), 2);
        let req_typed: Value = serde_json::from_str(&bodies[0]).unwrap();
        let req_voice: Value = serde_json::from_str(&bodies[1]).unwrap();

        let sys_typed = req_typed["messages"][0]["content"].as_str().unwrap();
        let sys_voice = req_voice["messages"][0]["content"].as_str().unwrap();
        // 100% bit-for-bit identical Zone 0 prefix across typed AND voice turns!
        assert_eq!(sys_typed, sys_voice);
        assert!(sys_typed.contains("Always respond crisply — never bloat Zone 0"));
        assert!(sys_typed.contains("how-our-stack-works"));

        // Gate G4: ZERO disk opens/reads/stats on hot turns!
        let metrics_after = state.coordinator_runtime().context_manager().metrics();
        assert_eq!(metrics_after.disk_open_count, metrics_before.disk_open_count);
        assert_eq!(metrics_after.disk_read_count, metrics_before.disk_read_count);
        assert_eq!(metrics_after.stat_check_count, metrics_before.stat_check_count);
    }

    #[test]
    fn screen_act_schema_documents_exact_press_arrow_keys_and_screen_elements_is_tier0() {
        let state = make_isolated_test_state();
        let harness = state.coordinator_runtime().harness();
        let cat = harness.catalog.read().unwrap();
        let tier0 = cat.tier0_openai_tools();

        let screen_act = tier0
            .iter()
            .find(|t| t["function"]["name"] == "screen__act")
            .expect("screen__act must be in Tier-0 tools");
        let desc = screen_act["function"]["description"].as_str().unwrap_or("");
        let lines_desc = screen_act["function"]["parameters"]["properties"]["lines"]["description"]
            .as_str()
            .unwrap_or("");
        for needle in ["press up", "press down", "press left", "press right", "press return", "press cmd+l"] {
            assert!(
                desc.contains(needle) && lines_desc.contains(needle),
                "screen__act schema must document '{needle}'"
            );
        }
        assert!(
            desc.contains("NEVER 'type \"up\"'") || desc.contains("NEVER"),
            "screen__act description must explicitly warn against typing arrow words"
        );

        assert!(
            tier0.iter().any(|t| t["function"]["name"] == "screen__elements"),
            "screen__elements must be in Tier-0 tools so Coordinator can query macOS AX coordinates"
        );

        let sys_prefix = harness.compiled_tier0_prefix("Coordinator");
        assert!(sys_prefix.contains("screen__elements"));
        assert!(sys_prefix.contains("press up"));
        assert!(sys_prefix.contains("Want me to keep going"));
    }

    #[test]
    fn screen_act_arrow_type_guard_translates_and_annotates_receipt_end_to_end() {
        // 1. Unit checks: exact single arrow words translate; normal words/phrases stay untouched!
        let raw = vec![
            "click 640 400".to_string(),
            "type \"up\"".to_string(),
            "type \"down\"".to_string(),
            "type \"left\"".to_string(),
            "type \"right\"".to_string(),
            "type \"update\"".to_string(),
            "type \"down arrow\"".to_string(),
            "type \"2048\"".to_string(),
            "press up".to_string(),
        ];
        let (norm, notes) = normalize_screen_act_lines(&raw);
        assert_eq!(
            norm,
            vec![
                "click 640 400",
                "press up",
                "press down",
                "press left",
                "press right",
                "type \"update\"",
                "type \"down arrow\"",
                "type \"2048\"",
                "press up",
            ]
        );
        assert_eq!(notes.len(), 4);

        // 2. End-to-end execution via DaemonToolExecutor -> ComputerRpcHub `/v1/session`
        let state = make_isolated_test_state();
        let hub = state.computer_rpc();
        hub.sync_confirmations(false);
        let (out_tx, out_rx) = std::sync::mpsc::channel::<String>();
        hub.attach_session_owned("test-arrow-owner", true, out_tx);

        let sent_lines: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let sent_lines_bg = Arc::clone(&sent_lines);
        let state_bg = Arc::clone(&state);
        let responder = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(3);
            let mut handled = 0usize;
            while Instant::now() < deadline && handled < 5 {
                if let Ok(raw_msg) = out_rx.recv_timeout(Duration::from_millis(50)) {
                    if let Ok(env) = serde_json::from_str::<Value>(&raw_msg) {
                        if env["type"] == "computer.commands" {
                            let cmd = &env["data"]["cmds"][0];
                            let line = cmd["line"].as_str().unwrap_or("").to_string();
                            let cmd_id = cmd["cmd_id"].as_str().unwrap_or("").to_string();
                            sent_lines_bg.lock().unwrap().push(line);
                            state_bg.computer_rpc().resolve_command_results(&json!({
                                "results": [{ "cmd_id": cmd_id, "ok": true }]
                            }));
                            handled += 1;
                        }
                    }
                }
            }
        });

        let executor = DaemonToolExecutor::new(Arc::clone(&state));
        let receipt = executor
            .execute(&ToolExecutionInput {
                turn_id: "turn:arrow-1".to_string(),
                step_id: "step:01".to_string(),
                tool_call_id: "tc_arrow".to_string(),
                tool_name: "screen__act".to_string(),
                daemon_op: "act".to_string(),
                arguments: json!({
                    "allow_raw_coords": true,
                    "lines": [
                        "click 640 400",
                        "type \"up\"",
                        "type \"left\"",
                        "type \"down\"",
                        "type \"right\""
                    ]
                }),
                actor_id: "coordinator:local".to_string(),
                modality: "typed".to_string(),
                speaker: None,
            })
            .expect("normalized screen__act should execute cleanly");
        responder.join().unwrap();
        hub.detach_session("test-arrow-owner");

        assert_eq!(
            *sent_lines.lock().unwrap(),
            vec![
                "click 640 400",
                "press up",
                "press left",
                "press down",
                "press right"
            ]
        );
        assert_eq!(receipt["ok"], true);
        assert_eq!(receipt["normalized_lines"].as_array().unwrap().len(), 4);
        assert!(receipt["hint"].as_str().unwrap_or("").contains("press up"));
    }

    #[test]
    fn multimodal_screen_observe_end_to_end_in_xdive_daemon_sends_image_url_to_llm() {
        let state = make_isolated_test_state();
        // Record a real JPEG frame (SOI + payload >= 64 base64 chars) in ComputerRpcHub
        let mut fake_jpeg_bytes = vec![0xFFu8, 0xD8, 0xFF, 0xE0];
        fake_jpeg_bytes.extend(vec![0x42u8; 256]);
        fake_jpeg_bytes.extend([0xFFu8, 0xD9]);
        state.computer_rpc().record_jpeg_frame(77, fake_jpeg_bytes);
        state
            .computer_rpc()
            .update_frame_meta(77, Some(1280), Some(827));

        let (base_url, captured_bodies, server_handle) = spawn_mock_openai_sse_server(vec![
            sse_tool_call_frame(vec![("call_obs", "screen__observe", json!({}))]),
            sse_text_frame("I can see the live screen now."),
        ]);
        let mut patch = Map::new();
        patch.insert("base_url".to_string(), Value::String(base_url));
        patch.insert("model".to_string(), Value::String("mock-qwen4-vl".to_string()));
        patch.insert("tts_enabled".to_string(), Value::Bool(false));
        let _ = state.coordinator_runtime().update_settings(&patch);

        state.coordinator_runtime().run_turn_blocking(
            Arc::clone(&state),
            "desk:coord:vis-e2e".to_string(),
            "desk:user:vis-e2e".to_string(),
            "Look at my screen".to_string(),
            "typed".to_string(),
            Vec::new(),
            Some(false),
        );
        server_handle.join().unwrap();

        let bodies = captured_bodies.lock().unwrap();
        assert_eq!(bodies.len(), 2);
        let req2: Value = serde_json::from_str(&bodies[1]).unwrap();
        let msgs = req2["messages"].as_array().unwrap();
        let tool_idx = msgs
            .iter()
            .position(|m| m["role"] == "tool")
            .expect("must have role:tool message");
        let tool_json: Value =
            serde_json::from_str(msgs[tool_idx]["content"].as_str().unwrap()).unwrap();
        assert_eq!(tool_json["image_attached"], Value::Bool(true));
        assert!(tool_json.get("jpeg").is_none());

        let vis_msg = &msgs[tool_idx + 1];
        assert_eq!(vis_msg["role"], "user");
        let parts = vis_msg["content"].as_array().unwrap();
        assert_eq!(parts[1]["type"], "image_url");
        assert!(parts[1]["image_url"]["url"]
            .as_str()
            .unwrap()
            .starts_with("data:image/jpeg;base64,/9j/"));
    }

    #[test]
    fn daemon_policy_gate_hard_denies_mutating_tools_under_speculative_taint() {
        let state = make_isolated_test_state();
        let gate = DaemonPolicyGate::new(Arc::clone(&state), true);

        for (tool, verb, mutating) in [
            ("act", "act", true),
            ("screen__act", "act", true),
            ("shell", "exec_shell", true),
            ("delete", "delete", true),
            ("click", "click", true),
            ("open", "open", true),
        ] {
            for taint in ["speculative_early_clause", "ai_interjection_check"] {
                let verdict = gate.evaluate(&ToolPolicyEvalRequest {
                    actor: "coordinator:local".to_string(),
                    tool: tool.to_string(),
                    verb: verb.to_string(),
                    cost_usd: 0.0,
                    availability_state: Some("open".to_string()),
                    taint_sources: vec![taint.to_string()],
                    speaker_verified: Some(true),
                    speaker_similarity: Some(0.95),
                    approval_grant_id: None,
                    scope: Some("workspace_write".to_string()),
                    arguments: json!({}),
                    mutating,
                });
                assert_eq!(
                    verdict.normalized_decision(),
                    "off",
                    "tool={tool} taint={taint} must be hard-denied (got {:?})",
                    verdict
                );
            }
        }

        for (tool, verb) in [
            ("screen__check", "check"),
            ("list_decisions", "list"),
            ("inspect_teammates", "inspect"),
        ] {
            let verdict = gate.evaluate(&ToolPolicyEvalRequest {
                actor: "coordinator:local".to_string(),
                tool: tool.to_string(),
                verb: verb.to_string(),
                cost_usd: 0.0,
                availability_state: Some("open".to_string()),
                taint_sources: vec!["speculative_early_clause".to_string()],
                speaker_verified: Some(true),
                speaker_similarity: Some(0.95),
                approval_grant_id: None,
                scope: Some("workspace_read".to_string()),
                arguments: json!({}),
                mutating: false,
            });
            assert_ne!(
                verdict.normalized_decision(),
                "off",
                "read-only tool={tool} must NOT be hard-denied under speculative taint (got {:?})",
                verdict
            );
        }
    }

    #[test]
    fn speculative_voice_turn_suppresses_status_broadcasts_and_memory() {
        let state = make_isolated_test_state();
        let (base_url, _captured, server_handle) =
            spawn_mock_openai_sse_server(vec![sse_text_frame("SKIP")]);
        let mut patch = Map::new();
        patch.insert("base_url".to_string(), Value::String(base_url));
        patch.insert("model".to_string(), Value::String("mock-qwen4".to_string()));
        patch.insert("tts_enabled".to_string(), Value::Bool(false));
        let _ = state.coordinator_runtime().update_settings(&patch);

        let (sub_id, rx) = state.subscribe_ws();
        let outcome = state
            .coordinator_runtime()
            .run_voice_harness_turn_ex(
                &state,
                "sess:spec-silent",
                "I wonder if we should",
                Some(0.92),
                vec!["speculative_early_clause".to_string()],
                Some(64),
                Some(2),
                TurnCancelToken::new(),
                |_| {},
            )
            .expect("speculative voice turn succeeds");
        server_handle.join().unwrap();
        state.unsubscribe_ws(sub_id);

        assert_eq!(outcome.final_text, "SKIP");
        assert_eq!(state.coordinator_runtime().harness().memory.turn_count(), 0);
        assert!(state.coordinator_runtime().active_turn_status().is_none());

        let mut saw_thinking = false;
        let mut saw_status = false;
        while let Ok(raw) = rx.try_recv() {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                match v["type"].as_str() {
                    Some("coordinator:thinking") => saw_thinking = true,
                    Some("coordinator:status") => saw_status = true,
                    _ => {}
                }
            }
        }
        assert!(!saw_thinking, "ephemeral speculative turn must suppress coordinator:thinking");
        assert!(!saw_status, "ephemeral speculative turn must suppress coordinator:status");
    }

    #[test]
    fn normalize_tts_say_url_handles_v1_base_and_preserves_audio_paths() {
        assert_eq!(
            normalize_tts_say_url("http://127.0.0.1:8183/v1"),
            "http://127.0.0.1:8183/v1/audio/say"
        );
        assert_eq!(
            normalize_tts_say_url("http://127.0.0.1:8183/v1/"),
            "http://127.0.0.1:8183/v1/audio/say"
        );
        assert_eq!(
            normalize_tts_say_url("http://127.0.0.1:8179/v1/audio/say"),
            "http://127.0.0.1:8179/v1/audio/say"
        );
        assert_eq!(
            normalize_tts_say_url("http://127.0.0.1:8179/v1/audio/speech"),
            "http://127.0.0.1:8179/v1/audio/speech"
        );
    }

    #[test]
    fn update_settings_writes_coordinator_json_atomically_without_tmp_leftovers() {
        let seq = NEXT_COORD_TURN.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xdive-coord-atomic-{}-{seq}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let rt = CoordinatorRuntime::new(Some(&dir));
        let mut patch = Map::new();
        patch.insert("name".to_string(), Value::String("Helium".to_string()));
        rt.update_settings(&patch);

        let raw = fs::read_to_string(dir.join("coordinator.json")).expect("coordinator.json must exist");
        let parsed: CoordinatorSettings = serde_json::from_str(&raw).expect("valid JSON");
        assert_eq!(parsed.name.as_deref(), Some("Helium"));

        let leftover_tmps: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().contains(".tmp."))
            .collect();
        assert!(leftover_tmps.is_empty(), "must leave zero .tmp.* files: {:?}", leftover_tmps);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn conversational_voice_system_prompt_forbids_bullets_bold_and_meta_questions() {
        let state = make_isolated_test_state();
        let prompt = state
            .coordinator_runtime()
            .harness()
            .compiled_tier0_prefix("Coordinator");
        let lower = prompt.to_lowercase();
        assert!(lower.contains("xdive coordinator"), "must own xdive Coordinator identity: {prompt}");
        assert!(
            lower.contains("never use numbered lists") && lower.contains("bullet lists"),
            "must forbid numbered and bullet lists: {prompt}"
        );
        assert!(
            lower.contains("**bold**") || lower.contains("asterisks"),
            "must forbid raw **bold** asterisks: {prompt}"
        );
        assert!(
            lower.contains("are you just venting"),
            "must explicitly forbid passive meta-questions: {prompt}"
        );
        assert!(
            lower.contains("1 to 3 short"),
            "must enforce concise conversational length: {prompt}"
        );
    }

    #[test]
    fn resolve_workspace_dir_rejects_root_and_prefers_env_then_config() {
        let tmp = std::env::temp_dir().join(format!(
            "xdive-ws-resolve-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();

        // LaunchServices cwd = `/` with no env/config => None (never scan `/`).
        assert_eq!(
            resolve_workspace_dir(None, None, Some(PathBuf::from("/"))),
            None
        );
        // Config workspace_dir wins when env is unset and cwd = `/`.
        assert_eq!(
            resolve_workspace_dir(None, tmp.to_str(), Some(PathBuf::from("/"))),
            Some(tmp.clone())
        );
        // Env wins over config.
        let env_dir = tmp.join("env-ws");
        fs::create_dir_all(&env_dir).unwrap();
        assert_eq!(
            resolve_workspace_dir(Some(env_dir.clone()), tmp.to_str(), Some(PathBuf::from("/"))),
            Some(env_dir)
        );
        // Config `/` is also rejected.
        assert_eq!(
            resolve_workspace_dir(None, Some("/"), Some(PathBuf::from("/"))),
            None
        );
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn record_screen_observation_fact_stores_dedups_and_blocks_password_apps() {
        let state = make_isolated_test_state();
        let rt = state.coordinator_runtime();
        let args = Map::new();

        // 1. Allowed app stores cleanly and dedups repeated frame_hash.
        let xcode_obs = json!({
            "seq": 77,
            "width": 1440,
            "height": 900,
            "mode": "watch",
            "target_app": "Xcode",
            "label": "Build Settings — Release",
            "ts_ms": 1_700_000_000_000_u64,
        });
        rt.record_screen_observation_fact("sess:test", "observe", &args, &xcode_obs);
        rt.record_screen_observation_fact("sess:test", "observe", &args, &xcode_obs);
        assert_eq!(rt.harness().recall.screen_fact_count(true), 1);

        // 2. Elements snapshot with secret gets redacted and stored.
        let elems_val = json!({
            "frame_seq": 78,
            "table_id": "tbl_1",
            "target_app": "Terminal",
            "label": "zsh",
            "elements": [
                { "role": "AXButton", "title": "Run Build" },
                { "role": "AXTextField", "value": "sk-proj-1234567890abcdef1234567890abcdef" }
            ]
        });
        rt.record_screen_observation_fact("sess:test", "elements", &args, &elems_val);
        assert_eq!(rt.harness().recall.screen_fact_count(true), 2);
        let hits = rt.harness().recall.recall_multi_query("Run Build Terminal", 5);
        assert!(!hits.is_empty());
        assert!(
            !hits[0].text.contains("sk-proj-1234567890abcdef"),
            "secrets must be redacted before storage"
        );

        // 3. Password-manager app is fail-closed blocked.
        let pw_obs = json!({
            "seq": 79,
            "width": 1200,
            "height": 800,
            "mode": "watch",
            "target_app": "1Password",
            "label": "Vault — Logins",
            "ts_ms": 1_700_000_000_100_u64,
        });
        rt.record_screen_observation_fact("sess:test", "observe", &args, &pw_obs);
        assert_eq!(
            rt.harness().recall.screen_fact_count(true),
            2,
            "sensitive password app must NOT be stored"
        );

        // 4. Untagged elements/observe snapshot (empty app_name) fails closed.
        let untagged_elems = json!({
            "frame_seq": 80,
            "table_id": "tbl_untagged",
            "target_app": "   ",
            "label": "Untitled",
            "elements": [
                { "role": "AXTextField", "value": "Master Secret Password" }
            ]
        });
        rt.record_screen_observation_fact("sess:test", "elements", &args, &untagged_elems);
        let missing_app_obs = json!({
            "seq": 81,
            "width": 1200,
            "height": 800,
            "mode": "watch",
            "label": "Untitled",
            "ts_ms": 1_700_000_000_200_u64,
        });
        rt.record_screen_observation_fact("sess:test", "observe", &args, &missing_app_obs);
        assert_eq!(
            rt.harness().recall.screen_fact_count(true),
            2,
            "untagged window with empty app_name must fail closed (0 rows written)"
        );
    }

    #[test]
    fn record_promoted_voice_turn_persists_memory_and_updates_metrics() {
        let state = make_isolated_test_state();
        let rt = state.coordinator_runtime();
        let turns_before = rt.harness().memory.turn_count();
        let started_before = rt.metrics.lock().unwrap().turns_started;
        let completed_before = rt.metrics.lock().unwrap().turns_completed;

        rt.record_promoted_voice_turn(
            &state,
            "rust-sess-123",
            "What time is it in Tokyo?",
            "It is 9 PM in Tokyo.",
            Some(0.88),
            142,
        );
        assert_eq!(rt.harness().memory.turn_count(), turns_before + 1);
        let m = rt.metrics.lock().unwrap();
        assert_eq!(m.turns_started, started_before + 1);
        assert_eq!(m.turns_completed, completed_before + 1);
        assert_eq!(m.last_total_ms, Some(142));
    }
}
