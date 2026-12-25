//! Brings what the person said to the AIs it is for, and has xdive's own answer said when one of them answers through xdive's voice.
//!
//! Where that answer comes from stands in `thinks_with`, and who says it in `speaks_with`.

use crate::state::DaemonState;
use crate::voice::speaks_with::Spoken;
use crate::voice::thinks_with;
use crate::voice::turn_pipeline::TurnDecision;
use serde_json::{json, Map, Value};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Instant;

static ACTIVE_VOICE_GEN: AtomicU64 = AtomicU64::new(1);
static CONFIG_WRITE_LOCK: Mutex<()> = Mutex::new(());
static CONFIG_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Whatever is answered now is out of date: no later step of it is taken.
pub fn cancel_active_voice_turns() -> u64 {
    ACTIVE_VOICE_GEN.fetch_add(1, Ordering::AcqRel) + 1
}

/// Default path for pure voice I/O configuration (`~/.xdive/voice-config.json`).
pub fn default_coordinator_config_path() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::path::PathBuf::from("/tmp"))
        .join(".xdive")
        .join("voice-config.json")
}

/// Safely read a coordinator config JSON file (returns `{}` when absent or malformed).
pub fn read_coordinator_config_at(path: &std::path::Path) -> Value {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .filter(|v| v.is_object())
        .unwrap_or_else(|| json!({}))
}

/// Atomically merge `patch` keys into a coordinator config JSON file (mutex + unique `.tmp` + `rename`).
pub fn merge_coordinator_config_at(
    path: &std::path::Path,
    patch: &Map<String, Value>,
) -> Result<Value, String> {
    let _guard = CONFIG_WRITE_LOCK
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let mut current = read_coordinator_config_at(path)
        .as_object()
        .cloned()
        .unwrap_or_default();
    for (k, v) in patch {
        if v.is_null() {
            current.remove(k);
        } else {
            current.insert(k.clone(), v.clone());
        }
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("create config dir {}: {e}", parent.display()))?;
    }
    let serialized = serde_json::to_string_pretty(&Value::Object(current.clone()))
        .map_err(|e| format!("serialize coordinator config: {e}"))?;
    let seq = CONFIG_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.{}.{}.tmp", std::process::id(), seq));
    std::fs::write(&tmp, serialized)
        .map_err(|e| format!("write temp config {}: {e}", tmp.display()))?;
    std::fs::rename(&tmp, path).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        format!("rename config {}: {e}", path.display())
    })?;
    Ok(Value::Object(current))
}

#[derive(Debug, Clone, Default)]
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

#[allow(clippy::too_many_arguments)]
pub fn execute_turn(
    state: &Arc<DaemonState>,
    decision: &TurnDecision,
    tts_playing: &Arc<AtomicBool>,
    cancel_flag: &Arc<AtomicBool>,
    synthesize_only_tts: bool,
    turn_event_id: Option<&str>,
    capture_mode: &str,
    mut on_clause: impl FnMut(&str),
) -> FastReplyOutcome {
    // Supersede any older in-flight voice turn so turns NEVER stack up or talk over each other!
    let my_gen = cancel_active_voice_turns();
    cancel_flag.store(false, Ordering::Release);

    // Route committed STT utterance deterministically straight to compatible peers.
    let actors_woken = if !decision.text.trim().is_empty() {
        dispatch_to_actors_parallel(state, decision, turn_event_id, capture_mode)
    } else {
        Vec::new()
    };

    // Check if a targeted/broadcast streaming peer (or un-targeted solo Live room) should reply
    // via `local_cascade_inproc` (resolved purely from `voice-engines.json` + `~/.xdive/custom-voice-engines.json`).
    // Respects modality isolation: if the user explicitly targeted ONLY turn-based peers
    // (`!explicit_targets.is_empty() && actors_woken.is_empty()`), do NOT hijack the turn!
    let trimmed_user_text = decision.text.trim();
    let explicit_targets_nonempty = !decision.target_actors.is_empty()
        || !state.targeted_actor_ids_snapshot().is_empty();
    let (preferred_adapter_id, speaker_peer_id, speaker_peer_name) =
        resolve_local_cascade_peer(state, &actors_woken);
    let engine_entry = state
        .voice_runtime()
        .resolve_voice_engine_entry(preferred_adapter_id.as_deref());
    let is_local_cascade = engine_entry
        .as_ref()
        .and_then(|e| e.get("wire_dialect").and_then(|v| v.as_str()))
        == Some("local_cascade_inproc");
    let should_run_local_cascade = is_local_cascade
        && (!actors_woken.is_empty() || !explicit_targets_nonempty);

    if !trimmed_user_text.is_empty()
        && should_run_local_cascade
        && capture_mode.eq_ignore_ascii_case("live_duplex")
        && !cancel_flag.load(Ordering::Acquire)
    {
        if let Some(entry) = engine_entry {
            let t_llm = Instant::now();
            let voice = state.voice_runtime();
            // Without an answer the person hears why.
            let (reply_text, model_used) =
                thinks_with::answer(voice.coordinator_config_path(), state.litert_coreai(), &instructions(state, &entry), trimmed_user_text)
                    .unwrap_or_else(|why| (why, "none".to_string()));
            let llm_ms = t_llm.elapsed().as_secs_f64() * 1000.0;

            if !reply_text.is_empty()
                && !cancel_flag.load(Ordering::Acquire)
                && ACTIVE_VOICE_GEN.load(Ordering::Acquire) == my_gen
            {
                let reply_actor_id = speaker_peer_id
                    .unwrap_or_else(|| {
                        entry
                            .get("id")
                            .and_then(|v| v.as_str())
                            .unwrap_or("cascaded_local")
                            .to_string()
                    });
                let reply_actor_name = speaker_peer_name.unwrap_or_else(|| {
                    entry
                        .get("label")
                        .or_else(|| entry.get("display_name"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("Local voice")
                        .to_string()
                });

                // Record agent reply in Room Messages / desk events.
                let mut agent_ev = Map::new();
                agent_ev.insert("actor_id".to_string(), Value::String(reply_actor_id));
                agent_ev.insert("actor_name".to_string(), Value::String(reply_actor_name));
                agent_ev.insert("mine".to_string(), Value::Bool(false));
                agent_ev.insert("modality".to_string(), Value::String("voice".to_string()));
                agent_ev.insert("text".to_string(), Value::String(reply_text.clone()));
                agent_ev.insert("partial".to_string(), Value::Bool(false));
                agent_ev.insert("model".to_string(), Value::String(model_used.clone()));
                let _ = state.append_or_update_desk_event(&agent_ev);

                on_clause(&reply_text);

                let is_wanted = read_coordinator_config_at(voice.coordinator_config_path())["speak_replies"] != false;
                let spoken = if is_wanted && !cancel_flag.load(Ordering::Acquire) && ACTIVE_VOICE_GEN.load(Ordering::Acquire) == my_gen {
                    tts_playing.store(true, Ordering::Release);
                    let spoken = state.say_aloud(&reply_text, None, None, synthesize_only_tts);
                    tts_playing.store(false, Ordering::Release);
                    spoken
                } else {
                    Spoken::default()
                };

                return FastReplyOutcome {
                    first_clause: reply_text.clone(),
                    reply_text,
                    fast_spoke: spoken.ok,
                    llm_ttft_ms: llm_ms,
                    llm_total_ms: llm_ms,
                    tts_first_ms: spoken.ms,
                    tts_bytes: spoken.bytes,
                    cancelled: cancel_flag.load(Ordering::Acquire),
                    actors_woken,
                    model_used,
                };
            }
            eprintln!("[voice] answer_dropped llm_ms={llm_ms:.0} model={model_used} reason=stopped or a newer turn came");
        }
    }

    FastReplyOutcome {
        cancelled: cancel_flag.load(Ordering::Acquire),
        actors_woken,
        model_used: "direct:peer_steer".to_string(),
        ..FastReplyOutcome::default()
    }
}

fn resolve_local_cascade_peer(
    state: &Arc<DaemonState>,
    actors_woken: &[String],
) -> (Option<String>, Option<String>, Option<String>) {
    let listed = state.list_actors(None);
    let Some(actors) = listed.get("actors").and_then(|v| v.as_array()) else {
        return (None, None, None);
    };
    for target in actors_woken {
        if let Some(a) = crate::chats::who_is(actors, target) {
            let adapter_id = a
                .get("adapter_id")
                .and_then(|v| v.as_str())
                .map(String::from);
            let id = a.get("id").and_then(|v| v.as_str()).map(String::from);
            let name = a.get("name").and_then(|v| v.as_str()).map(String::from);
            return (adapter_id, id, name);
        }
    }
    (None, None, None)
}

/// Strips hidden `<think>...</think>` blocks and markdown formatting so TTS speaks clean prose.
pub(super) fn sanitize_spoken_reply(raw: &str) -> String {
    let mut s = raw.to_string();
    while let Some(start) = s.to_ascii_lowercase().find("<think>") {
        if let Some(rel_end) = s[start..].to_ascii_lowercase().find("</think>") {
            let end = start + rel_end + "</think>".len();
            s.replace_range(start..end, "");
        } else {
            s.truncate(start);
            break;
        }
    }
    s.replace("**", "")
        .replace('`', "")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// What the voice is told before a question: how to talk, and the person's notes for the app in use.
fn instructions(state: &DaemonState, engine: &Value) -> String {
    let how = engine
        .get("system_prompt")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("You are xdive, a live real-time voice assistant running on the user's Mac. Every word you output is automatically spoken aloud to the user right now through their local voice synthesizer, so you CAN speak out loud — never say you are a text-only model or cannot speak out loud. Reply in 1 to 2 short natural spoken sentences with no markdown.");
    format!("{how}{}", state.app_notes_block())
}

/// Dispatch with explicit canonical `turn_event_id` and modality-safe `capture_mode` gate.
/// In `"live_duplex"`, strictly filters targets through `state.peer_supports_live_stream()` so
/// streaming audio chunks NEVER wake turn-based CLI/MCP peers!
fn dispatch_to_actors_parallel(
    state: &Arc<DaemonState>,
    decision: &TurnDecision,
    turn_event_id: Option<&str>,
    capture_mode: &str,
) -> Vec<String> {
    let mut targets = decision.target_actors.clone();
    let mut is_broadcast = false;
    if targets.is_empty() {
        let picked = state.targeted_actor_ids_snapshot();
        if !picked.is_empty() {
            targets = picked;
        } else {
            is_broadcast = true;
            targets = state.collect_broadcast_actor_targets(None);
        }
    }

    if capture_mode.eq_ignore_ascii_case("live_duplex") {
        targets.retain(|t| state.peer_supports_live_stream(t));
    }

    let state_bg = Arc::clone(state);
    let text = decision.text.clone();
    let targets_bg = targets.clone();
    let event_id_owned = turn_event_id.map(|s| s.to_string());
    let capture_mode_owned = capture_mode.to_string();
    let _ = thread::Builder::new()
        .name("xdive-voice-wake".to_string())
        .spawn(move || {
            let mut desk_ev = Map::new();
            if let Some(ref eid) = event_id_owned {
                if !eid.trim().is_empty() {
                    desk_ev.insert("id".to_string(), Value::String(eid.clone()));
                }
            }
            desk_ev.insert("actor_id".to_string(), Value::String("user".to_string()));
            desk_ev.insert("actor_name".to_string(), Value::String("You".to_string()));
            desk_ev.insert("mine".to_string(), Value::Bool(true));
            desk_ev.insert("modality".to_string(), Value::String("voice".to_string()));
            desk_ev.insert("text".to_string(), Value::String(text.clone()));
            desk_ev.insert("partial".to_string(), Value::Bool(false));
            let _ = state_bg.append_or_update_desk_event(&desk_ev);

            let mut focus = Map::new();
            focus.insert("utterance".to_string(), Value::String(text.clone()));
            focus.insert("actor".to_string(), Value::String("user".to_string()));
            let _ = state_bg.update_speech_focus(&focus);

            let dispatched = if !targets_bg.is_empty() {
                state_bg.tell(&text, &targets_bg, Some("voice"))
            } else {
                Vec::new()
            };
            state_bg.broadcast_ws(&json!({
                "type": "voice:heard",
                "text": text,
                "targets": targets_bg,
                "target_count": targets_bg.len(),
                "capture_mode": capture_mode_owned,
            }));
            state_bg.broadcast_ws(&json!({
                "type": "room:message_delivered",
                "text": text,
                "modality": "voice",
                "capture_mode": capture_mode_owned,
                "broadcast": is_broadcast,
                "delivered": !targets_bg.is_empty(),
                "targets": targets_bg,
                "target_count": targets_bg.len(),
                "dispatched_count": dispatched.len(),
            }));
        });

    targets
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn concurrent_merge_coordinator_config_preserves_all_keys() {
        let dir = std::env::temp_dir().join(format!(
            "xdive-cfg-race-{}-{}",
            std::process::id(),
            crate::state::now_epoch_ms()
        ));
        let path = dir.join("coordinator-config.json");
        let n_threads = 12usize;
        let per_thread = 10usize;

        std::thread::scope(|scope| {
            for t in 0..n_threads {
                let p = &path;
                scope.spawn(move || {
                    for i in 0..per_thread {
                        let mut patch = Map::new();
                        patch.insert(format!("k_{t}_{i}"), json!(t * 100 + i));
                        merge_coordinator_config_at(p, &patch)
                            .expect("concurrent merge_coordinator_config_at must succeed");
                    }
                });
            }
        });

        let final_cfg = read_coordinator_config_at(&path);
        let obj = final_cfg.as_object().expect("config should be an object");
        assert_eq!(obj.len(), n_threads * per_thread);
        for t in 0..n_threads {
            for i in 0..per_thread {
                assert_eq!(obj.get(&format!("k_{t}_{i}")), Some(&json!(t * 100 + i)));
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
