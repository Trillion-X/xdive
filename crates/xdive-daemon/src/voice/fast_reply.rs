//! Brings what the person said to the AIs it is for, and has xdive's own answer said when one of them answers through xdive's voice.
//!
//! Where that answer comes from stands in `thinks_with`, and who says it in `speaks_with`.

use crate::state::DaemonState;
use crate::voice::thinks_with;
use crate::voice::turn_pipeline::TurnDecision;
use serde_json::{json, Map, Value};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

static ACTIVE_VOICE_GEN: AtomicU64 = AtomicU64::new(1);
pub(super) static CONFIG_WRITE_LOCK: Mutex<()> = Mutex::new(());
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
    let _guard = CONFIG_WRITE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    save_coordinator_config(path, super::settings_for_write(path)?, patch)
}

pub(super) fn save_coordinator_config(
    path: &std::path::Path,
    mut current: Map<String, Value>,
    patch: &Map<String, Value>,
) -> Result<Value, String> {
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

/// xdive's own voice, where the mode ends a thought by itself.
fn own_voice(state: &DaemonState, row: &Value, adapter: Option<&str>) -> Option<Value> {
    state.voice_runtime().resolve_voice_engine_entry(adapter).filter(|engine| row["vad_auto_endpoint"] == true && engine["wire_dialect"] == "local_cascade_inproc")
}

/// Who has what was said: these AIs, or xdive itself, when it was for nobody in particular and nobody who listens all the time is here. Nobody at all: then
/// it was for somebody in the room, and stays nowhere.
pub(super) fn who_has_it(state: &DaemonState, decision: &TurnDecision, capture_mode: &str) -> (Vec<String>, Option<Value>) {
    let row = state.capture_mode(capture_mode);
    // Whoever is called by name hears it, however everybody else is listening.
    let (woken, for_somebody) = if decision.called_by_name { (decision.target_actors.clone(), true) } else { state.reaches(decision.target_actors.clone(), &row) };
    let itself = if for_somebody || !woken.is_empty() || decision.text.trim().is_empty() { None } else { own_voice(state, &row, None) };
    (woken, itself)
}

#[allow(clippy::too_many_arguments)]
pub fn execute_turn(
    state: &Arc<DaemonState>,
    decision: &TurnDecision,
    tts_playing: &Arc<AtomicBool>,
    cancel_flag: &Arc<AtomicBool>,
    session: Option<(&str, &Arc<AtomicBool>)>,
    synthesize_only_tts: bool,
    turn_event_id: Option<&str>,
    speaker: Option<&super::speaker_gate::Speaker>,
    capture_mode: &str,
    mut on_clause: impl FnMut(&str),
) -> FastReplyOutcome {
    // Supersede any older in-flight voice turn so turns NEVER stack up or talk over each other!
    let my_gen = cancel_active_voice_turns();
    cancel_flag.store(false, Ordering::Release);

    let trimmed_user_text = decision.text.trim();
    let modality = if speaker.is_some() { "voice" } else { "text" };
    let (actors_woken, itself) = who_has_it(state, decision, capture_mode);
    let mut dispatched = Value::Null;
    if !trimmed_user_text.is_empty() {
        if !actors_woken.is_empty() || itself.is_some() {
            let _ = state.update_speech_focus(&Map::from_iter([("utterance".to_string(), json!(decision.text)), ("actor".to_string(), json!("user"))]));
        }
        let said = crate::said::Said { called_by_name: decision.called_by_name, room: &decision.room, text: &decision.text, modality, speaker, from: None, event_id: turn_event_id, for_all: false, wakes: true, answered: itself.is_some() };
        let mut told = state.hand_over(&said, &actors_woken);
        dispatched = told["dispatched"].take();
    }
    // For an AI that speaks with xdive's own voice it answers here, too. Every other one answers through its program (`say_its_answer`).
    let speaks_with_it = dispatched.as_array().into_iter().flatten().find(|told| told["mode"] == "local_cascade_inproc");
    let (preferred_adapter_id, speaker_peer_id, speaker_peer_name) =
        speaks_with_it.and_then(|told| told["actor_id"].as_str()).map_or((None, None, None), |who| resolve_local_cascade_peer(state, who));
    let its_voice = speaker_peer_id.as_deref().and_then(|id| state.who(id)).map(|who| who.voice_id).filter(|voice| !voice.is_empty());

    let engine_entry = if speaks_with_it.is_some() { own_voice(state, &state.capture_mode(capture_mode), preferred_adapter_id.as_deref()) } else { itself };
    let current = || !cancel_flag.load(Ordering::Acquire) && ACTIVE_VOICE_GEN.load(Ordering::Acquire) == my_gen;
    if let Some(entry) = engine_entry.filter(|_| current()) {
        let voice = state.voice_runtime();
        let speak = |words: &str| {
            tts_playing.store(true, Ordering::Release);
            let spoken = state.say_aloud(words, its_voice.as_deref(), speaker_peer_id.as_deref(), synthesize_only_tts);
            tts_playing.store(false, Ordering::Release);
            (spoken.ok, spoken.ms, spoken.bytes)
        };
        let t_llm = Instant::now();
        let screen = session.map(|(session, paused)| thinks_with::Screen { hub: state.computer_rpc(), session, paused, current: &current });
        let words = || speaks_with_it.and_then(|peer| peer["words"].as_str()).map(str::to_owned).unwrap_or_else(|| {
            let mut words = state.words_for_ai(trimmed_user_text, modality, speaker, false);
            let key = state.line_key("xdive", &mut None);
            state.room().add_notice(&key, &mut words);
            words
        });
        let answer = thinks_with::answer(
            voice.coordinator_config_path(), state.litert_coreai(), &instructions(state, &entry, speaker_peer_name.as_deref().unwrap_or("xdive")), words, screen,
            || {
                if current() && voice.speaks_replies() {
                    let words = thinks_with::line("preparing");
                    on_clause(words);
                    if current() { speak(words); }
                }
            },
        );
        let llm_ms = t_llm.elapsed().as_secs_f64() * 1000.0;
        // A stop or an interruption withdraws the request. Never resume an
        // older turn over the person or speak on a closed session.
        if current() {
            let (reply_text, model_used, problem) = match answer {
                Ok((text, model)) if !text.trim().is_empty() => (text, model, None),
                other => {
                    let why = other.err().unwrap_or_else(|| thinks_with::problem("empty"));
                    (why.words, "none".into(), Some(why.cause))
                }
            };
            let id = speaker_peer_id.as_deref().unwrap_or("xdive");
            let name = speaker_peer_name.as_deref().unwrap_or("xdive");
            let aloud = show_reply(state, id, name, &reply_text, problem) && current();
            // The client can also speak a say event. Suppress that event for
            // repeats, but always return text for live.transcript.
            let (fast_spoke, tts_first_ms, tts_bytes) = if aloud {
                on_clause(&reply_text);
                let result = if current() { speak(&reply_text) } else { (false, 0.0, 0) };
                if !result.0 && current() && problem.is_none() {
                    eprintln!("[voice] answer_delivery cause=speech");
                    state.broadcast_ws(&json!({ "type": "voice:problem", "message": thinks_with::line("speech") }));
                }
                result
            } else {
                (false, 0.0, 0)
            };
            return FastReplyOutcome {
                first_clause: reply_text.clone(), reply_text, fast_spoke,
                llm_ttft_ms: llm_ms, llm_total_ms: llm_ms, tts_first_ms, tts_bytes,
                cancelled: !current(), actors_woken, model_used,
            };
        }
        eprintln!("[voice] answer_cancelled llm_ms={llm_ms:.0} reason=stopped_or_superseded");
    }

    let cancelled = !current();
    FastReplyOutcome {
        reply_text: String::new(),
        first_clause: String::new(),
        fast_spoke: false,
        llm_ttft_ms: 0.0,
        llm_total_ms: 0.0,
        tts_first_ms: 0.0,
        tts_bytes: 0,
        cancelled,
        actors_woken,
        model_used: "direct:peer_steer".to_string(),
    }
}

/// The desk event feeds both chat and NoticeFeed, including quiet repeats.
/// Record it before attempting speech, which can itself fail.
pub(super) fn show_reply(state: &DaemonState, id: &str, name: &str, words: &str, cause: Option<&'static str>) -> bool {
    if let Some(why) = cause {
        eprintln!("[voice] no_answer cause={why}");
    }
    let event = json!({
        "actor_id": id, "actor_name": name, "speaker_id": id, "speaker_name": name,
        "mine": false, "modality": "voice", "text": words, "partial": false,
    });
    let _ = state.append_or_update_desk_event(event.as_object().unwrap());
    let voice = state.voice_runtime();
    voice.speaks_replies() && cause.is_none_or(|why| voice.first_reminder(why, Instant::now()))
}

/// The engine, the id and the name of an AI that speaks with xdive's own voice.
fn resolve_local_cascade_peer(state: &DaemonState, who: &str) -> (Option<String>, Option<String>, Option<String>) {
    let listed = state.list_actors(None);
    let row = listed["actors"].as_array().and_then(|rows| crate::chats::who_is(rows, who));
    let its = |field: &str| row.and_then(|row| row[field].as_str()).map(String::from);
    (its("adapter_id"), its("id"), its("name"))
}

/// Strips hidden `<think>...</think>` blocks and markdown formatting so TTS speaks clean prose.
pub(crate) fn sanitize_spoken_reply(raw: &str) -> String {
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
fn instructions(state: &DaemonState, engine: &Value, name: &str) -> String {
    let how = engine
        .get("system_prompt")
        .and_then(|v| v.as_str())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("You are {name}, a voice assistant running on the user's Mac. Every word you output is automatically spoken aloud to the user right now through their speakers, so you CAN speak out loud — never say you are a text-only model or cannot speak out loud. Reply in 1 to 2 short natural spoken sentences with no markdown.");
    format!("{}{}", how.replace("{name}", name), state.app_notes_block())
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
