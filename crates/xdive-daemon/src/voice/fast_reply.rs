//! Unified Voice Turn Bridge (`CoordinatorHarness` -> Kokoro `:8179` sentence-chunked TTS + parallel actor wake).
//!
//! All voice turns now run through the SINGLE AAIF Goose `oi-kit` + OpenMausBot `CoordinatorHarness`
//! (`state.coordinator_runtime()`), sharing one unified `ConversationMemory`, verified `[Speaker]`
//! identity, all 34 MCP + core tools, zero-bypass `libaction_gate.dylib`, and 11-event WAL —
//! with zero split-brain tag regex hacks and zero duplicate history stores.

use crate::instructions;
use crate::state::DaemonState;
use crate::voice::own_voice_echo::TtsEchoTracker;
use crate::voice::turn_pipeline::TurnDecision;
use coordinate_tools_and_turns::{RunStatus, TurnCancelToken};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::{Duration, Instant};

static ACTIVE_VOICE_GEN: AtomicU64 = AtomicU64::new(1);

/// Bump generation so any in-flight voice reply immediately stops speaking/streaming.
pub fn cancel_active_voice_turns() -> u64 {
    ACTIVE_VOICE_GEN.fetch_add(1, Ordering::AcqRel) + 1
}

/// Clear shared conversation history (legacy compatibility hook; callers with `DaemonState`
/// also clear `state.coordinator_runtime().harness().memory.clear()`).
pub fn clear_voice_history() {}

/// Detect a spoken or typed standing-rule directive (e.g. `"Remember: always open apps via Raycast"`,
/// `"Add to my instructions: ..."`, `"Forget the rule about ..."`) and atomically mutate
/// `~/.xdive/coordinator-instructions.md`, returning a crisp 1-sentence confirmation without
/// burning a slow LLM turn.
pub fn try_apply_standing_rule_from_turn(text: &str) -> Option<String> {
    let mutation = instructions::parse_standing_rule_intent(text)?;
    let path = instructions::default_instructions_path();
    instructions::apply_mutation_at(&path, &mutation)
        .ok()
        .map(|outcome| outcome.reply)
}

/// Data-directory scoped variant of [`try_apply_standing_rule_from_turn`] used by live turns
/// and isolated tests.
pub fn try_apply_standing_rule_from_turn_in(
    data_dir: &std::path::Path,
    text: &str,
) -> Option<String> {
    let mutation = instructions::parse_standing_rule_intent(text)?;
    let path = instructions::instructions_path_in(data_dir);
    instructions::apply_mutation_at(&path, &mutation)
        .ok()
        .map(|outcome| outcome.reply)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FastReplyConfig {
    pub splash_url: String,
    pub splash_model: String,
    pub kokoro_url: String,
    pub default_voice: String,
    pub play_audio_on_kokoro: bool,
    pub timeout_ms: u64,
}

/// Resolve default local LLM endpoint URL and model ID from env, coordinator config JSON,
/// or `tools/route-model-calls/read-data/byo-providers.json` — zero hardcoded model/URL literals.
fn resolve_default_llm_from_data() -> (String, String) {
    let mut url = String::new();
    let mut model = String::new();

    if let Some(home) = std::env::var_os("HOME").map(std::path::PathBuf::from) {
        let cfg_path = home.join(".xdive").join("coordinator-config.json");
        if let Ok(raw) = std::fs::read_to_string(&cfg_path) {
            if let Ok(val) = serde_json::from_str::<Value>(&raw) {
                if let Some(u) = val
                    .get("base_url")
                    .or_else(|| val.get("endpoint_url"))
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    let trimmed = u.trim_end_matches('/');
                    url = if trimmed.ends_with("/chat/completions") {
                        trimmed.to_string()
                    } else {
                        format!("{trimmed}/chat/completions")
                    };
                }
                if let Some(m) = val
                    .get("model")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    model = m.to_string();
                }
            }
        }
    }

    if url.is_empty() || model.is_empty() {
        let mut byo_candidates = Vec::new();
        if let Ok(cwd) = std::env::current_dir() {
            byo_candidates.push(cwd.join("tools/route-model-calls/read-data/byo-providers.json"));
        }
        if let Ok(exe) = std::env::current_exe() {
            if let Some(contents) = exe.parent().and_then(|p| p.parent()) {
                byo_candidates.push(
                    contents.join("Resources/brain/tools/route-model-calls/read-data/byo-providers.json"),
                );
            }
        }
        for path in byo_candidates {
            let Ok(raw) = std::fs::read_to_string(&path) else {
                continue;
            };
            let Ok(val) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            let Some(providers) = val.get("providers").and_then(|v| v.as_array()) else {
                continue;
            };
            let local_providers: Vec<&Value> = providers
                .iter()
                .filter(|p| p.get("kind").and_then(|v| v.as_str()) == Some("local"))
                .collect();
            let chosen = local_providers
                .iter()
                .copied()
                .find(|p| {
                    p.get("default_base_url")
                        .and_then(|v| v.as_str())
                        .and_then(parse_http_url)
                        .and_then(|parsed| {
                            format!("{}:{}", parsed.host, parsed.port)
                                .parse::<std::net::SocketAddr>()
                                .ok()
                        })
                        .map(|addr| {
                            TcpStream::connect_timeout(&addr, Duration::from_millis(15)).is_ok()
                        })
                        .unwrap_or(false)
                })
                .or_else(|| {
                    local_providers
                        .iter()
                        .copied()
                        .find(|p| p.get("id").and_then(|v| v.as_str()) == Some("splash-local"))
                })
                .or_else(|| local_providers.first().copied());
            if let Some(p) = chosen {
                if url.is_empty() {
                    if let Some(u) = p
                        .get("default_base_url")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        url = format!("{}/chat/completions", u.trim_end_matches('/'));
                    }
                }
                if model.is_empty() {
                    if let Some(m) = p
                        .get("example_models")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        model = m.to_string();
                    }
                }
                break;
            }
        }
    }

    (url, model)
}

impl Default for FastReplyConfig {
    fn default() -> Self {
        let (data_url, data_model) = resolve_default_llm_from_data();
        let splash_url = std::env::var("XDIVE_FAST_LLM_URL")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(data_url);
        let splash_model = std::env::var("XDIVE_FAST_LLM_MODEL")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(data_model);
        let kokoro_url = std::env::var("XDIVE_VOICE_LOCAL_URL")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "http://127.0.0.1:8179/v1".to_string());
        let default_voice = std::env::var("XDIVE_DEFAULT_VOICE")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "record:voice:clive".to_string());
        let play_audio_on_kokoro = std::env::var("XDIVE_VOICE_MUTE_LOCAL_TTS")
            .map(|v| v != "1")
            .unwrap_or(true);
        Self {
            splash_url,
            splash_model,
            kokoro_url: kokoro_url.trim_end_matches('/').to_string(),
            default_voice,
            play_audio_on_kokoro,
            timeout_ms: 4000,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FastReplyOutcome {
    pub reply_text: String,
    pub first_clause: String,
    pub fast_spoke: bool,
    pub llm_ttft_ms: f64,
    pub llm_total_ms: f64,
    pub tts_first_ms: f64,
    pub tts_bytes: usize,
    pub cancelled: bool,
    pub actors_woken: Vec<String>,
    pub model_used: String,
}

#[derive(Debug, Clone)]
struct ParsedLoopbackUrl {
    host: String,
    port: u16,
    path: String,
}

fn parse_http_url(raw: &str) -> Option<ParsedLoopbackUrl> {
    let rest = raw.trim().strip_prefix("http://")?;
    let (host_port, path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], rest[idx..].to_string()),
        None => (rest, "/".to_string()),
    };
    let (host, port) = if let Some((h, p)) = host_port.rsplit_once(':') {
        (h.to_string(), p.parse::<u16>().ok()?)
    } else {
        (host_port.to_string(), 80)
    };
    if host.is_empty() {
        return None;
    }
    Some(ParsedLoopbackUrl { host, port, path })
}

pub struct FastReplyClient {
    pub config: FastReplyConfig,
    tts_echo: Option<Arc<TtsEchoTracker>>,
}

impl FastReplyClient {
    pub fn new(config: FastReplyConfig) -> Self {
        Self {
            config,
            tts_echo: None,
        }
    }

    pub fn from_env() -> Self {
        Self::new(FastReplyConfig::default())
    }

    pub fn from_env_with_echo(tts_echo: Arc<TtsEchoTracker>) -> Self {
        Self {
            config: FastReplyConfig::default(),
            tts_echo: Some(tts_echo),
        }
    }

    /// Fetch available voices from local Kokoro `:8179` (`GET /v1/audio/voices`).
    pub fn fetch_voices(&self) -> Vec<Value> {
        let url = format!("{}/audio/voices", self.config.kokoro_url);
        let Some(parsed) = parse_http_url(&url) else {
            return Vec::new();
        };
        let Ok((status, body)) =
            http_request_bytes(&parsed, "GET", &[], Duration::from_millis(350))
        else {
            return Vec::new();
        };
        if !(200..300).contains(&status) {
            return Vec::new();
        }
        let Ok(val) = serde_json::from_slice::<Value>(&body) else {
            return Vec::new();
        };
        val.get("voices")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|row| {
                        let id = row.get("id").and_then(|x| x.as_str())?;
                        let label = row
                            .get("name")
                            .or_else(|| row.get("label"))
                            .and_then(|x| x.as_str())
                            .unwrap_or(id);
                        let is_default =
                            row.get("default").and_then(|x| x.as_bool()).unwrap_or(false);
                        Some(json!({
                            "id": id,
                            "label": label,
                            "default": is_default,
                        }))
                    })
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Stop active playback on Kokoro `:8179` immediately (barge-in).
    pub fn stop_kokoro_playback(&self) -> bool {
        if let Some(ref echo) = self.tts_echo {
            echo.mark_tts_stopped();
        }
        let url = format!("{}/audio/stop", self.config.kokoro_url);
        let Some(parsed) = parse_http_url(&url) else {
            return false;
        };
        http_request_bytes(&parsed, "POST", b"{}", Duration::from_millis(250))
            .map(|(s, _)| (200..300).contains(&s))
            .unwrap_or(false)
    }

    /// Speak text via Kokoro `:8179` (`POST /v1/audio/say` when `play_audio_on_kokoro` is true,
    /// else synthesize WAV via `POST /v1/audio/speech` for silent/test verification).
    pub fn speak_kokoro(
        &self,
        text: &str,
        voice: Option<&str>,
        synthesize_only: bool,
    ) -> (bool, f64, usize) {
        self.speak_kokoro_with_rate(text, voice, None, synthesize_only)
    }

    pub fn speak_kokoro_with_rate(
        &self,
        text: &str,
        voice: Option<&str>,
        speed: Option<f64>,
        synthesize_only: bool,
    ) -> (bool, f64, usize) {
        let t0 = Instant::now();
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return (false, 0.0, 0);
        }
        let chosen_voice = voice
            .filter(|v| !v.trim().is_empty())
            .unwrap_or(self.config.default_voice.as_str());
        let plays_aloud = !synthesize_only && self.config.play_audio_on_kokoro;
        let endpoint = if plays_aloud {
            format!("{}/audio/say", self.config.kokoro_url)
        } else {
            format!("{}/audio/speech", self.config.kokoro_url)
        };
        let Some(parsed) = parse_http_url(&endpoint) else {
            return (false, 0.0, 0);
        };
        let mut payload = json!({
            "input": trimmed,
            "voice": chosen_voice,
        });
        if let Some(rate) = speed.filter(|r| r.is_finite() && *r > 0.25 && *r <= 2.5) {
            payload["speed"] = json!(rate);
        }
        let Ok(body) = serde_json::to_vec(&payload) else {
            return (false, 0.0, 0);
        };
        if plays_aloud {
            if let Some(ref echo) = self.tts_echo {
                let est_ms = TtsEchoTracker::estimate_duration_ms(trimmed, speed);
                echo.mark_tts_started(trimmed, est_ms);
            }
        }
        match http_request_bytes(
            &parsed,
            "POST",
            &body,
            Duration::from_millis(self.config.timeout_ms),
        ) {
            Ok((status, resp_bytes)) if (200..300).contains(&status) => {
                (true, t0.elapsed().as_secs_f64() * 1000.0, resp_bytes.len())
            }
            _ => {
                if plays_aloud {
                    if let Some(ref echo) = self.tts_echo {
                        echo.mark_tts_stopped();
                    }
                }
                (false, t0.elapsed().as_secs_f64() * 1000.0, 0)
            }
        }
    }

    /// Execute one unified voice Coordinator turn through `CoordinatorHarness` (Goose `oi-kit`
    /// multi-step loop + OpenMausBot safety + unified voice/typed memory + verified `[Speaker]` +
    /// zero-bypass `libaction_gate.dylib`) while streaming clauses immediately to Kokoro `:8179`!
    pub fn execute_turn<F>(
        &self,
        state: &Arc<DaemonState>,
        decision: &TurnDecision,
        voice_override: Option<&str>,
        tts_playing: &Arc<AtomicBool>,
        cancel_flag: &Arc<AtomicBool>,
        synthesize_only_tts: bool,
        mut on_clause: F,
    ) -> FastReplyOutcome
    where
        F: FnMut(&str),
    {
        // Supersede any older in-flight voice turn so turns NEVER stack up or talk over each other!
        let my_gen = cancel_active_voice_turns();
        cancel_flag.store(false, Ordering::Release);
        let is_stale = || {
            cancel_flag.load(Ordering::Acquire)
                || ACTIVE_VOICE_GEN.load(Ordering::Acquire) != my_gen
        };

        // Branch 2: Parallel deep-work dispatch (never blocks fast spoken reply!)
        let actors_woken = if decision.wake_actors {
            dispatch_to_actors_parallel(state, decision)
        } else {
            Vec::new()
        };

        let coord_settings = state.coordinator_runtime().current_settings();
        let resolved_ep = state.coordinator_runtime().resolve_active_endpoint();
        let active_model = resolved_ep
            .as_ref()
            .map(|ep| ep.model.clone())
            .filter(|m| !m.trim().is_empty())
            .unwrap_or_else(|| self.config.splash_model.clone());
        let effective_voice: Option<String> = voice_override
            .filter(|v| !v.trim().is_empty())
            .map(String::from)
            .or_else(|| coord_settings.tts_voice.clone());
        let tts_enabled = coord_settings.tts_enabled.unwrap_or(true);
        let tts_rate = coord_settings.tts_rate;

        if !decision.fast_spoke {
            return FastReplyOutcome {
                reply_text: String::new(),
                first_clause: String::new(),
                fast_spoke: false,
                llm_ttft_ms: 0.0,
                llm_total_ms: 0.0,
                tts_first_ms: 0.0,
                tts_bytes: 0,
                cancelled: false,
                actors_woken,
                model_used: active_model,
            };
        }

        let data_dir = state.data_dir_resolved();
        // Zero hot-path disk reads: inspect Decide-Once `Arc<CompiledPrefix>` inline standing rules!
        let compiled_ctx = state.coordinator_runtime().harness().compiled_context_prefix();
        let instructions_quiet = compiled_ctx
            .as_deref()
            .map(|p| {
                let l = p.inline_standing_rules.to_lowercase();
                l.contains("text only")
                    || l.contains("do not speak")
                    || l.contains("don't speak")
                    || l.contains("stay silent")
            })
            .unwrap_or(false);
        let tts_enabled = tts_enabled && !instructions_quiet;

        // Deterministic voice-editable standing instructions fast-path
        if let Some(rule_reply) = try_apply_standing_rule_from_turn_in(&data_dir, &decision.text) {
            // Decide-Once: refresh compiled prefix immediately on standing-rule write!
            let _ = state.coordinator_runtime().refresh_context();
            let mut tts_first_ms = 0.0_f64;
            let mut tts_bytes = 0usize;
            if !is_stale() {
                on_clause(&rule_reply);
                if tts_enabled {
                    if !synthesize_only_tts {
                        tts_playing.store(true, Ordering::Release);
                    }
                    let (_, ms, bytes) = self.speak_kokoro_with_rate(
                        &rule_reply,
                        effective_voice.as_deref(),
                        tts_rate,
                        synthesize_only_tts,
                    );
                    tts_first_ms = ms;
                    tts_bytes = bytes;
                    tts_playing.store(false, Ordering::Release);
                }
                state.coordinator_runtime().harness().memory.record_turn(
                    "voice",
                    None,
                    &decision.text,
                    &rule_reply,
                    Vec::new(),
                );
            }
            return FastReplyOutcome {
                reply_text: rule_reply.clone(),
                first_clause: rule_reply,
                fast_spoke: true,
                llm_ttft_ms: 0.0,
                llm_total_ms: 0.0,
                tts_first_ms,
                tts_bytes,
                cancelled: is_stale(),
                actors_woken,
                model_used: "deterministic:standing-instructions".to_string(),
            };
        }

        // Unified Goose `oi-kit` multi-step CoordinatorHarness execution with live sentence-chunked
        // Kokoro TTS streaming over an mpsc channel!
        let cancel_token = TurnCancelToken::new();
        let watcher_done = Arc::new(AtomicBool::new(false));
        let watcher_done_bg = Arc::clone(&watcher_done);
        let cancel_flag_bg = Arc::clone(cancel_flag);
        let cancel_tok_bg = cancel_token.clone();
        let watcher = thread::Builder::new()
            .name("xdive-voice-cancel-bridge".to_string())
            .spawn(move || {
                while !watcher_done_bg.load(Ordering::Acquire) {
                    if cancel_flag_bg.load(Ordering::Acquire)
                        || ACTIVE_VOICE_GEN.load(Ordering::Acquire) != my_gen
                    {
                        cancel_tok_bg.cancel("voice_barge_in");
                        break;
                    }
                    thread::sleep(Duration::from_millis(15));
                }
            })
            .ok();

        let (delta_tx, delta_rx) = mpsc::channel::<String>();
        let state_bg = Arc::clone(state);
        let prompt_text = if decision.wake_actors {
            format!("(delegated to agents) {}", decision.text)
        } else {
            decision.text.clone()
        };
        let cancel_for_harness = cancel_token.clone();

        if tts_enabled && !synthesize_only_tts {
            tts_playing.store(true, Ordering::Release);
        }

        let mut first_clause = String::new();
        let mut tts_first_ms = 0.0_f64;
        let mut tts_bytes = 0usize;
        let mut spoke_first = false;
        let mut pending_clause = String::new();

        let harness_res = thread::scope(|scope| {
            let worker = scope.spawn(move || {
                let res = state_bg.coordinator_runtime().run_voice_harness_turn(
                    &state_bg,
                    "voice:session",
                    &prompt_text,
                    None,
                    cancel_for_harness,
                    move |delta| {
                        let _ = delta_tx.send(delta.to_string());
                    },
                );
                res
            });

            // Stream clauses to Kokoro as deltas arrive from Splash `:8181`, checking `is_stale()`
            // before AND after every spoken clause so barge-in kills multi-sentence paragraphs at once!
            while let Ok(delta) = delta_rx.recv() {
                if is_stale() {
                    cancel_token.cancel("voice_barge_in");
                    let _ = self.stop_kokoro_playback();
                    break;
                }
                pending_clause.push_str(&delta);
                if is_clause_ready(&pending_clause) {
                    let clause = pending_clause.trim().to_string();
                    pending_clause.clear();
                    if !clause.is_empty() && !is_stale() {
                        if !spoke_first {
                            spoke_first = true;
                            first_clause = clause.clone();
                        }
                        on_clause(&clause);
                        if tts_enabled {
                            let (_, ms, bytes) = self.speak_kokoro_with_rate(
                                &clause,
                                effective_voice.as_deref(),
                                tts_rate,
                                synthesize_only_tts,
                            );
                            if tts_first_ms == 0.0 {
                                tts_first_ms = ms;
                            }
                            tts_bytes += bytes;
                            if is_stale() {
                                cancel_token.cancel("voice_barge_in");
                                let _ = self.stop_kokoro_playback();
                                break;
                            }
                        }
                    }
                }
            }

            worker.join().unwrap_or_else(|_| Err("voice harness worker panicked".to_string()))
        });

        watcher_done.store(true, Ordering::Release);
        if let Some(h) = watcher {
            let _ = h.join();
        }

        let (reply_text, llm_ttft_ms, llm_total_ms, cancelled) = match harness_res {
            Ok(outcome) => (
                outcome.final_text,
                outcome.ttft_ms.unwrap_or(outcome.total_ms) as f64,
                outcome.total_ms as f64,
                outcome.status == RunStatus::Cancelled || is_stale(),
            ),
            Err(_) => {
                let fallback = if decision.wake_actors {
                    "On it — I sent that to your team.".to_string()
                } else {
                    "Got it.".to_string()
                };
                if pending_clause.is_empty() && !spoke_first {
                    pending_clause = fallback.clone();
                }
                (fallback, 0.0, 0.0, is_stale())
            }
        };

        // Speak remaining tail clause (or final_text if model produced a summary without streaming deltas)
        let tail = if !pending_clause.trim().is_empty() {
            pending_clause.trim().to_string()
        } else if !spoke_first && !reply_text.trim().is_empty() {
            reply_text.trim().to_string()
        } else {
            String::new()
        };

        if !tail.is_empty() && !cancelled && !is_stale() {
            if !spoke_first {
                first_clause = tail.clone();
            }
            on_clause(&tail);
            if tts_enabled {
                let (_, ms, bytes) = self.speak_kokoro_with_rate(
                    &tail,
                    effective_voice.as_deref(),
                    tts_rate,
                    synthesize_only_tts,
                );
                if !spoke_first {
                    tts_first_ms = ms;
                    spoke_first = true;
                }
                tts_bytes += bytes;
            } else if !spoke_first {
                spoke_first = true;
            }
        }

        if cancelled || is_stale() {
            let _ = self.stop_kokoro_playback();
        }
        tts_playing.store(false, Ordering::Release);

        FastReplyOutcome {
            reply_text,
            first_clause,
            fast_spoke: spoke_first,
            llm_ttft_ms,
            llm_total_ms,
            tts_first_ms,
            tts_bytes,
            cancelled: cancelled || is_stale(),
            actors_woken,
            model_used: active_model,
        }
    }
}

fn is_clause_ready(buf: &str) -> bool {
    let trimmed = buf.trim();
    if trimmed.len() < 10 {
        return false;
    }
    if trimmed.ends_with('.') || trimmed.ends_with('!') || trimmed.ends_with('?') {
        return true;
    }
    let words = trimmed.split_whitespace().count();
    words >= 9 && (trimmed.ends_with(',') || trimmed.ends_with(';') || trimmed.ends_with(':'))
}

/// Dispatch a work turn to connected AI actors & Coordinator Desk asynchronously so fast TTS never waits.
pub fn dispatch_to_actors_parallel(state: &Arc<DaemonState>, decision: &TurnDecision) -> Vec<String> {
    let actors_val = state.list_actors(None);
    let mut targets = decision.target_actors.clone();
    if targets.is_empty() {
        if let Some(arr) = actors_val.get("actors").and_then(|v| v.as_array()) {
            for row in arr {
                let on_call = row.get("on_call").and_then(|v| v.as_bool()).unwrap_or(false);
                if on_call {
                    if let Some(id) = row
                        .get("id")
                        .or_else(|| row.get("client"))
                        .and_then(|v| v.as_str())
                    {
                        targets.push(id.to_string());
                    }
                }
            }
        }
    }

    let state_bg = Arc::clone(state);
    let text = decision.text.clone();
    let targets_bg = targets.clone();
    let _ = thread::Builder::new()
        .name("xdive-voice-wake".to_string())
        .spawn(move || {
            let mut desk_ev = Map::new();
            desk_ev.insert("actor_id".to_string(), Value::String("actor:person".to_string()));
            desk_ev.insert("actor_name".to_string(), Value::String("You".to_string()));
            desk_ev.insert("mine".to_string(), Value::Bool(true));
            desk_ev.insert("modality".to_string(), Value::String("voice".to_string()));
            desk_ev.insert("text".to_string(), Value::String(text.clone()));
            desk_ev.insert("partial".to_string(), Value::Bool(false));
            let _ = state_bg.append_or_update_desk_event(&desk_ev);

            let mut focus = Map::new();
            focus.insert("utterance".to_string(), Value::String(text.clone()));
            focus.insert("actor".to_string(), Value::String("actor:person".to_string()));
            let _ = state_bg.update_speech_focus(&focus);

            state_bg.voice_runtime().enqueue_heard_line(&text, &targets_bg);
            if !targets_bg.is_empty() {
                let _ = state_bg.dispatch_wake_or_steer(&targets_bg, &text, "voice");
            }
        });

    targets
}

fn http_request_bytes(
    parsed: &ParsedLoopbackUrl,
    method: &str,
    body: &[u8],
    timeout: Duration,
) -> Result<(u16, Vec<u8>), String> {
    let mut stream = TcpStream::connect((parsed.host.as_str(), parsed.port))
        .map_err(|e| format!("connect {}:{}: {e}", parsed.host, parsed.port))?;
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));

    let head = if body.is_empty() {
        format!(
            "{} {} HTTP/1.1\r\nHost: {}:{}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
            method, parsed.path, parsed.host, parsed.port
        )
    } else {
        format!(
            "{} {} HTTP/1.1\r\nHost: {}:{}\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
            method,
            parsed.path,
            parsed.host,
            parsed.port,
            body.len()
        )
    };
    stream
        .write_all(head.as_bytes())
        .and_then(|_| {
            if !body.is_empty() {
                stream.write_all(body)
            } else {
                Ok(())
            }
        })
        .and_then(|_| stream.flush())
        .map_err(|e| format!("write req: {e}"))?;

    let mut raw = Vec::new();
    stream
        .read_to_end(&mut raw)
        .map_err(|e| format!("read resp: {e}"))?;

    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| "malformed HTTP response".to_string())?;
    let header_str = String::from_utf8_lossy(&raw[..split]);
    let status = header_str
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    let is_chunked = header_str
        .to_ascii_lowercase()
        .contains("transfer-encoding: chunked");
    let body_slice = &raw[split + 4..];
    let out = if is_chunked {
        decode_chunked(body_slice)
    } else {
        body_slice.to_vec()
    };
    Ok((status, out))
}

fn decode_chunked(input: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0usize;
    while i < input.len() {
        let Some(rel_end) = input[i..].windows(2).position(|w| w == b"\r\n") else {
            break;
        };
        let size_str = String::from_utf8_lossy(&input[i..i + rel_end]);
        let size_hex = size_str.split(';').next().unwrap_or("").trim();
        let Ok(chunk_len) = usize::from_str_radix(size_hex, 16) else {
            break;
        };
        i += rel_end + 2;
        if chunk_len == 0 {
            break;
        }
        let end = i.saturating_add(chunk_len).min(input.len());
        out.extend_from_slice(&input[i..end]);
        i = end.saturating_add(2).min(input.len());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clause_boundary_splitter_detects_sentences_and_long_clauses() {
        assert!(!is_clause_ready("Hi."));
        assert!(is_clause_ready("Sure, I can help with that."));
        assert!(is_clause_ready("One two three four five six seven eight nine,"));
        assert!(!is_clause_ready("One two three,"));
    }

    #[test]
    fn standing_rule_turn_helper_mutates_and_replies_crisply() {
        let dir = std::env::temp_dir().join(format!(
            "xdive-fast-reply-rules-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let instr_path = dir.join("coordinator-instructions.md");
        let _ = std::fs::remove_file(&instr_path);

        let reply = try_apply_standing_rule_from_turn_in(
            &dir,
            "Remember: always open apps via Raycast",
        );
        assert_eq!(
            reply.as_deref(),
            Some("Saved to your instructions: always open apps via Raycast.")
        );
        let saved = std::fs::read_to_string(&instr_path).unwrap();
        assert!(saved.contains("always open apps via Raycast"));

        let forget = try_apply_standing_rule_from_turn_in(&dir, "Forget the rule about Raycast");
        assert_eq!(
            forget.as_deref(),
            Some("Removed from your instructions: always open apps via Raycast.")
        );
        let after = std::fs::read_to_string(&instr_path).unwrap();
        assert!(!after.contains("Raycast"));

        assert_eq!(
            try_apply_standing_rule_from_turn_in(&dir, "What is on my screen?"),
            None
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}
