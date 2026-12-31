//! Brings what the person said to the AIs it is for through their backing harnesses.
//!
//! Pillar 1 (L244 / Dec 22 orthogonal split): zero custom memory or stateless LLM bypass inside
//! `xdive-service`. Every voice peer (including local Parakeet + Kokoro/Caramel peers) routes
//! through its configured harness in `agent-harnesses.json` / `wake.json`, streaming spoken
//! replies back via `xdive_say` / `say_its_answer` with `turn_number` barge-in fencing.

use crate::state::ServiceState;
use crate::voice::turn_pipeline::TurnDecision;
use serde_json::{json, Map, Value};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

pub(super) static CONFIG_WRITE_LOCK: Mutex<()> = Mutex::new(());
static CONFIG_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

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
    /// How long it was read out, until its last word was over.
    pub speaking_ms: f64,
    pub tts_bytes: usize,
    pub cancelled: bool,
    pub actors_woken: Vec<String>,
    pub model_used: String,
    pub turn_number: u64,
}

/// When words reach nobody and weren't meant for anybody, they're for xDive.
pub(super) fn who_has_it(state: &ServiceState, decision: &TurnDecision, capture_mode: &str) -> (Vec<String>, bool) {
    let row = state.capture_mode(capture_mode);
    let (mut woken, for_somebody) = if decision.called_by_name {
        (decision.target_actors.iter().filter(|id| id.as_str() != crate::hub_ops::NOBODY).cloned().collect(), true)
    } else {
        state.reaches(decision.target_actors.clone(), &row)
    };
    if !for_somebody {
        woken.retain(|id| !state.is_own_voice_partner(id));
    }
    let picked_nobody = state.targeted_actor_ids_snapshot().iter().any(|t| t == crate::hub_ops::NOBODY);
    let itself = woken.is_empty() && !for_somebody && !picked_nobody;
    (woken, itself)
}

/// A live voice hears what was said out loud to nobody by name, and answers it itself. So nobody else has to, and nobody has missed it.
pub(super) fn is_answered_live(state: &ServiceState, decision: &TurnDecision, speaker: Option<&super::speaker_gate::Speaker>, capture_mode: &str, goes_on: impl Fn() -> bool) -> bool {
    speaker.is_some() && !decision.called_by_name && !decision.text.trim().is_empty() && super::session_ws::a_live_voice_has_it(state, capture_mode, goes_on)
}

#[allow(clippy::too_many_arguments)]
pub fn execute_turn(
    state: &Arc<ServiceState>,
    decision: &TurnDecision,
    _tts_playing: &Arc<AtomicBool>,
    cancel_flag: &Arc<AtomicBool>,
    _session: Option<(&str, &Arc<AtomicBool>)>,
    _synthesize_only_tts: bool,
    turn_event_id: Option<&str>,
    speaker: Option<&super::speaker_gate::Speaker>,
    capture_mode: &str,
    mut on_clause: impl FnMut(&str),
) -> FastReplyOutcome {
    // Never open a fresh voice turn or wake actors if the mic is already paused/muted!
    if speaker.is_some() && state.is_mic_paused() {
        return FastReplyOutcome {
            cancelled: true,
            model_used: "harness:muted".to_string(),
            turn_number: state.current_turn_number(),
            ..FastReplyOutcome::default()
        };
    }

    // Supersede any older in-flight voice turn and open a real user-turn grant tied to the woken
    // actors so stale mid-tool-call responses / TTS outputs from an interrupted turn are fenced and dropped.
    let my_gen = state.voice_runtime().cancel_active_voice_turns();
    cancel_flag.store(false, Ordering::Release);

    let trimmed_user_text = decision.text.trim();
    let voice_requested = speaker.is_some();
    let modality = if voice_requested { "voice" } else { "text" };
    let (mut actors_woken, itself) = who_has_it(state, decision, capture_mode);
    let current = || !cancel_flag.load(Ordering::Acquire) && state.voice_runtime().turns.load(Ordering::Acquire) == my_gen;
    let itself = itself && !trimmed_user_text.is_empty();
    // One question gets one answer.
    let is_answered_live = actors_woken.is_empty() && is_answered_live(state, decision, speaker, capture_mode, current);
    let itself = itself && !is_answered_live;
    if is_answered_live { super::session_ws::they_ask_a_live_voice(state); }
    let mut problem = if itself {
        let choice = super::thinks_with::chosen_now(state.voice_runtime());
        if let Some(why) = choice.why_nobody() {
            Some(why.clone())
        } else if let Some(partner_id) = state.ensure_local_voice_partner() {
            actors_woken.push(partner_id);
            None
        } else {
            Some(super::thinks_with::problem("missing"))
        }
    } else {
        None
    };
    if !current() {
        return FastReplyOutcome { cancelled: true, turn_number: state.current_turn_number(), ..FastReplyOutcome::default() };
    }
    let session_hint = turn_event_id.and_then(|eid| {
        let rest = eid.strip_prefix("turn:")?;
        let (sid, _) = rest.rsplit_once(':')?;
        (!sid.is_empty()).then_some(sid)
    });
    let opened = (!trimmed_user_text.is_empty() && !actors_woken.is_empty())
        .then(|| state.open_user_turn_for_dispatch(session_hint, &actors_woken, true, true));
    let turn_number = opened.as_ref().map_or_else(|| state.revoke_user_turn(), |turn| turn.turn_number);
    if trimmed_user_text.is_empty() {
        state.revoke_user_turn_if_turn_number(turn_number);
    } else if problem.is_none() && !is_answered_live {
        if !actors_woken.is_empty() {
            let _ = state.update_speech_focus(&Map::from_iter([
                ("utterance".to_string(), json!(decision.text)),
                ("actor".to_string(), json!("user")),
            ]));
        }
        let said = crate::said::Said {
            called_by_name: decision.called_by_name,
            room: &decision.room,
            text: &decision.text,
            modality,
            speaker,
            from: None,
            event_id: turn_event_id,
            for_all: false,
            wakes: true,
            answered: false,
        };
        let handed = state.hand_over_with_turn(&said, &actors_woken, Some(turn_number));
        if let Some(opened) = &opened {
            state.prune_inactive_turn_targets(opened, &handed);
        }
        if handed["delivered"] != true {
            let elsewhere = voice_requested && state.device_sync().replies_play_on().is_some();
            problem = handed["error"].as_str().filter(|_| elsewhere)
                .map(|words| super::thinks_with::Problem { cause: "delivery", words: words.to_owned() })
                .or_else(|| itself.then(|| super::thinks_with::problem("missing")));
        }
    }

    if let Some(why) = problem {
        let aloud = show_reply(state, "xdive", "xdive", &why.words, Some(why.cause), voice_requested) && current();
        let (fast_spoke, speaking_ms, tts_bytes) = if aloud {
            on_clause(&why.words);
            let spoken = state.say_reply_if(&why.words, None, None, _synthesize_only_tts, voice_requested, turn_number, &current);
            let audible = !_synthesize_only_tts && crate::voice::delivery_receipt::evaluate_audibility(
                &spoken.audio, &state.device_sync().output_policy().audibility_gate).0;
            (audible, spoken.ms, spoken.bytes)
        } else {
            (false, 0.0, 0)
        };
        state.revoke_user_turn_if_turn_number(turn_number);
        return FastReplyOutcome {
            first_clause: why.words.clone(),
            reply_text: why.words,
            fast_spoke,
            llm_ttft_ms: 0.0,
            llm_total_ms: 0.0,
            speaking_ms,
            tts_bytes,
            cancelled: !current(),
            actors_woken,
            model_used: "none".to_string(),
            turn_number,
        };
    }

    FastReplyOutcome {
        reply_text: String::new(),
        first_clause: String::new(),
        fast_spoke: false,
        llm_ttft_ms: 0.0,
        llm_total_ms: 0.0,
        speaking_ms: 0.0,
        tts_bytes: 0,
        cancelled: !current(),
        actors_woken,
        model_used: "harness:routed".to_string(),
        turn_number,
    }
}

/// The desk event feeds both chat and NoticeFeed, including quiet repeats.
/// Record it before attempting speech, which can itself fail.
pub(crate) fn show_reply(state: &ServiceState, id: &str, name: &str, words: &str, cause: Option<&'static str>, voice_requested: bool) -> bool {
    let audience = state.device_sync().output_plan(&Value::Null).desk_audience;
    show_reply_to(state, id, name, words, cause, &audience);
    reply_can_speak(state, Some(id), cause, voice_requested)
}

pub(crate) fn show_reply_to(state: &ServiceState, id: &str, name: &str, words: &str,
    cause: Option<&'static str>, audience: &crate::output_router::DeskAudience) {
    let event = json!({
        "id": crate::output_router::next_line_id(),
        "actor_id": id, "actor_name": name, "speaker_id": id, "speaker_name": name,
        "mine": false, "modality": "voice", "text": words, "partial": false,
        "opens": cause.and_then(super::thinks_with::page),
    });
    match audience {
        crate::output_router::DeskAudience::Everyone => { let _ = state.append_or_update_desk_event(event.as_object().unwrap()); }
        crate::output_router::DeskAudience::Surface(surface) => {
            state.send_ws_to_surface(surface, &json!({"type":state.device_sync().output_policy().visual_fallback.event,"event":event}));
        }
        crate::output_router::DeskAudience::Suppressed => {}
    }
}

fn reply_can_speak(state: &ServiceState, actor: Option<&str>, cause: Option<&'static str>, voice_requested: bool) -> bool {
    if let Some(why) = cause {
        eprintln!("[voice] no_answer cause={why}");
    }
    let voice = state.voice_runtime();
    let silence = state.surfaces_party().speech_silence(voice_requested)
        .or_else(|| state.is_actor_muted(actor).then_some(("actor_muted", "This voice is muted")))
        .or_else(|| (!voice.speaks_replies()).then_some(("speak_replies_off", "Speak replies is off in xDive's voice settings")));
    if voice_requested && silence.is_some() {
        state.explain_speech_silence(silence);
    }
    silence.is_none() && cause.is_none_or(|why| why == "delivery" || voice.first_reminder(why, Instant::now()))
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

#[cfg(test)]
mod tests {
    use super::*;

    use crate::endpoint_cfg::{simple_json_request, stand_in::{server_at, Asked}};
    use std::{fs, path::PathBuf, time::Duration};

    struct Desk {
        service: crate::ServiceHandle,
        dir: PathBuf,
        spoken: Asked,
    }

    impl Desk {
        fn new(pick: Option<&str>, makers: Value) -> Self {
            use std::sync::atomic::AtomicUsize;
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let dir = std::env::temp_dir().join(format!("xdive-own-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
            fs::create_dir_all(&dir).unwrap();
            let (voice, spoken) = server_at("127.0.0.1", |_| (200, b"RIFF".to_vec()));
            fs::write(dir.join("voice-config.json"), json!({
                "thinks_with": pick, "speak_replies": true, "tts_engine_id": "pretend"
            }).to_string()).unwrap();
            fs::write(dir.join("custom-voice-engines.json"), json!({
                "makers": makers, "tts_engines": [{ "id": "pretend", "default_base_url": voice }]
            }).to_string()).unwrap();
            let service = crate::ServiceHandle::start(crate::state::ServiceConfig {
                enable_native_engines: false,
                socket_path: dir.join("c.sock"),
                auto_approve_rules_path: dir.join("rules.json"),
                http_port: 0,
                ..Default::default()
            }).unwrap();
            Self { service, dir, spoken }
        }

        fn state(&self) -> &Arc<ServiceState> { self.service.state() }

        fn asks(&self, text: &str) -> FastReplyOutcome {
            self.asks_in("turn_talk", text)
        }

        fn asks_in(&self, mode: &str, text: &str) -> FastReplyOutcome {
            let decision = TurnDecision {
                text: text.into(),
                action: "ack_and_deliver".into(),
                ack_mode: "silent_ack".into(),
                fast_spoke: false,
                wake_actors: true,
                cancel_speech: false,
                coalesce_grace_ms: 0,
                profile: "turn_talk".into(),
                router_result: None,
                router_us: 0,
                called_by_name: false,
                target_actors: vec![],
                room: vec![],
            };
            let speaker = super::super::speaker_gate::Speaker::default();
            execute_turn(self.state(), &decision, &Arc::default(), &Arc::default(), None, true, None, Some(&speaker), mode, |_| {})
        }

        fn hears(&self, words: &str) {
            until(|| self.spoken.lock().unwrap().iter().any(|q| q.json()["input"] == words));
        }

        fn gets_reason(&self, cause: &'static str) {
            let words = super::super::thinks_with::line(cause);
            assert_eq!(self.asks("Who can answer me?").reply_text, words);
            self.hears(words);
            let events = self.state().list_desk_events(None, None);
            let reply = events["events"].as_array().unwrap().iter().find(|event| event["text"] == words).unwrap();
            assert_eq!(reply["opens"], "screen:xdive/pane-models");
        }
    }

    impl Drop for Desk {
        fn drop(&mut self) {
            self.service.stop();
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    fn until(mut ready: impl FnMut() -> bool) {
        let end = Instant::now() + Duration::from_secs(8);
        while !ready() {
            assert!(Instant::now() < end, "the reply never arrived");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn own_server() -> (Value, Asked) {
        let (url, asked) = server_at("127.0.0.1", |q| {
            let body = if q.what.ends_with("/models") {
                json!({ "data": [{ "id": "embedding" }, { "id": "my-model", "name": "My model" }] })
            } else {
                let question = q.json();
                let remembers = question["messages"].as_array().unwrap().iter().any(|line| {
                    line["role"] == "assistant" && line["content"] == "I'll remember Kyoto."
                });
                let content = if remembers { "You said Kyoto." } else { "I'll remember Kyoto." };
                json!({ "choices": [{ "message": { "role": "assistant", "content": content } }] })
            };
            (200, body.to_string().into_bytes())
        });
        (json!([{ "id": "mine", "label": "Mine", "base_url": url, "api_style": "openai-compatible" }]), asked)
    }

    #[test]
    fn nobody_picked_and_no_model_answers_in_the_chat_and_aloud() {
        Desk::new(None, json!([])).gets_reason("missing");
    }

    /// A live voice that hears them answers itself, and nobody else does. Any other sentence is still answered the ordinary way.
    #[test]
    fn a_question_to_a_live_voice_gets_one_answer() {
        use super::super::session_ws::{begin_peer_stream_connect, fail_peer_stream_if_generation, install_peer_stream_if_generation, reserve_peer_stream, DEFAULT_PEER_STREAM_KEY as LIVE};
        use super::super::session_ws::realtime::{EnvCredentialProvider, LocalCascadeTransport, RealtimeTransport, TransportCatalog};
        let voice = |dialect: &str| {
            let mut desc = TransportCatalog::fallback_default().adapters.remove("cascaded_duplex").unwrap();
            desc.wire_dialect = Some(dialect.into());
            let live = Arc::new(LocalCascadeTransport::new(desc));
            let _ = live.connect("", &[], Arc::new(EnvCredentialProvider), Default::default()).unwrap();
            live
        };
        let (elsewhere, here) = ("openai_realtime_ws", "local_cascade_inproc");
        let desk = Desk::new(None, json!([]));
        let (state, streams) = (desk.state(), desk.state().peer_streams());
        let is_answered = |mode: &str| desk.asks_in(mode, "Who can answer me?").reply_text == super::super::thinks_with::line("missing");
        let starts = |key: &str, dialect: &str| {
            let live = voice(dialect);
            let (attempt, _) = begin_peer_stream_connect(streams, state, key, None, "start");
            assert!(install_peer_stream_if_generation(streams, key, attempt, live.clone(), Default::default(), None).is_ok());
            live
        };
        for key in ["emma", LIVE] {
            let live = starts(key, elsewhere);
            let app = state.subscribe_ws().1;
            assert!(!is_answered("live_duplex"), "{key} answers itself");
            assert!(!app.try_iter().any(|told| told.contains("message_delivered")), "{key} has it, so nobody hears that it was missed");
            assert!(is_answered("turn_talk"), "there it hears nothing");
            live.close(1000, "gone");
            assert!(is_answered("live_duplex"), "nobody is at the other end any more");
        }
        // One whose call was broken off never comes.
        let (gone, began) = (super::super::clause_fsm::TurnCancelToken::new(), Instant::now());
        gone.cancel("hung up");
        reserve_peer_stream(streams, state, LIVE, None, "start", gone);
        assert!(is_answered("live_duplex") && began.elapsed() < Duration::from_secs(5), "nobody waits for it: {:?}", began.elapsed());
        starts(LIVE, here);
        assert!(is_answered("live_duplex"), "that one only passes sound on");
        // The connection is still being made while they speak.
        for comes in [true, false] {
            let (attempt, _) = begin_peer_stream_connect(streams, state, LIVE, None, "start");
            let (streams, state, live) = (Arc::clone(streams), Arc::clone(state), voice(elsewhere));
            let connects = std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(400));
                if comes { let _ = install_peer_stream_if_generation(&streams, LIVE, attempt, live, Default::default(), None); }
                else { fail_peer_stream_if_generation(&streams, &state, LIVE, attempt, "connect_failed"); }
            });
            assert_eq!(is_answered("live_duplex"), !comes, "comes: {comes}");
            connects.join().unwrap();
        }
    }

    #[test]
    fn nobody_picked_and_a_turn_taking_ai_is_here_still_gets_an_answer() {
        let desk = Desk::new(None, json!([]));
        let peer = json!({ "name": "Emma", "harness_kind": "turn" });
        desk.state().spawn_peer(peer.as_object().unwrap()).unwrap();
        assert_eq!(desk.state().list_actors(None)["actors"].as_array().unwrap().len(), 1);
        desk.gets_reason("missing");
    }

    #[test]
    fn nobody_picked_uses_the_persons_server_and_remembers_the_talk() {
        let (makers, asked) = own_server();
        let desk = Desk::new(None, makers);
        let app = desk.state().subscribe_ws().1;
        let one = desk.asks("Remember Kyoto.");
        assert_eq!(one.actors_woken.len(), 1, "{one:?}");
        until(|| app.try_iter().any(|event| event.contains("I'll remember Kyoto.")));
        desk.hears("I'll remember Kyoto.");
        let two = desk.asks("What did I say?");
        assert_eq!(two.actors_woken, one.actors_woken);
        until(|| app.try_iter().any(|event| event.contains("You said Kyoto.")));
        desk.hears("You said Kyoto.");
        let offered = super::super::thinks_with::offered(desk.state());
        assert_eq!(offered["active"]["pick"], "mine:my-model");
        assert_eq!(offered["active"]["name"], "My model");
        assert_eq!(desk.state().voice_runtime().voice_stack_status()["active"]["thinks_with"], offered["active"]);
        assert_eq!(asked.lock().unwrap().iter().filter(|q| q.what.ends_with("/models")).count(), 1);
        assert!(read_coordinator_config_at(&desk.dir.join("voice-config.json"))["thinks_with"].is_null());
    }

    #[test]
    fn what_they_told_one_model_goes_to_no_other() {
        let ((mut makers, _), (others, asked)) = (own_server(), own_server());
        let mut other = others[0].clone();
        other["id"] = json!("other");
        makers.as_array_mut().unwrap().push(other);
        let desk = Desk::new(Some("mine:my-model"), makers);
        let picks = |pick: &str| {
            fs::write(desk.dir.join("voice-config.json"), json!({ "thinks_with": pick, "speak_replies": true, "tts_engine_id": "pretend" }).to_string()).unwrap();
            until(|| super::super::thinks_with::offered(desk.state())["active"]["pick"] == pick);
        };
        let gets = |words: &str, answer: &str| {
            let app = desk.state().subscribe_ws().1;
            desk.asks(words);
            until(|| app.try_iter().any(|event| event.contains(answer)));
        };
        gets("Remember Kyoto.", "I'll remember Kyoto.");
        picks("other:my-model");
        gets("What did I say?", "I'll remember Kyoto.");
        let read: String = asked.lock().unwrap().iter().filter(|q| q.what.ends_with("/chat/completions")).map(|q| q.json()["messages"].to_string()).collect();
        assert!(read.contains("What did I say?") && !read.contains("Remember Kyoto."), "{read}");
        picks("mine:my-model");
        gets("What did I say?", "You said Kyoto.");
    }

    #[test]
    fn nobody_picked_uses_only_the_local_small_model_at_its_address() {
        let (makers, asked) = own_server();
        let desk = Desk::new(None, makers);
        let (see, prompts) = std::sync::mpsc::channel();
        desk.state().litert_coreai().stand_in(move |prompt| {
            see.send(prompt.to_owned()).unwrap();
            std::thread::sleep(Duration::from_millis(950));
            Ok("<think>not aloud</think> Hello from this Mac.".into())
        });
        let app = desk.state().subscribe_ws().1;
        let out = desk.asks("Hello?");
        assert_eq!(out.actors_woken.len(), 1, "{out:?}");
        desk.hears(super::super::thinks_with::line("preparing"));
        until(|| app.try_iter().any(|event| event.contains("Hello from this Mac.")));
        desk.hears("Hello from this Mac.");
        let prompt = prompts.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(prompt.starts_with(super::super::thinks_with::HOW_IT_TALKS));
        assert!(prompt.ends_with("\nAssistant:") && prompt.contains("User: ") && prompt.contains("Hello?"), "{prompt}");
        assert!(asked.lock().unwrap().is_empty(), "the built-in model takes priority");

        let url = format!("http://{}/v1/chat/completions", desk.service.http_addr());
        let model = super::super::thinks_with::on_this_mac()["model"].clone();
        let body = json!({ "model": model, "messages": [
            { "role": "system", "content": "Be brief." },
            { "role": "user", "content": "First question." },
            { "role": "assistant", "content": "First answer." },
            { "role": "user", "content": "Next question." }
        ]});
        let request = |body: &Value, headers: &[(&str, &str)]| {
            simple_json_request(&url, "POST", &body.to_string(), headers, Duration::from_secs(3)).unwrap()
        };
        assert_eq!(request(&body, &[("Origin", "https://foreign.example")]).0, 403);
        assert_eq!(request(&json!({ "model": "another-model" }), &[]).0, 404);
        assert!(prompts.try_recv().is_err(), "forbidden requests never reach the model");
        let (status, answer) = request(&body, &[]);
        assert_eq!(status, 200);
        assert_eq!(serde_json::from_str::<Value>(&answer).unwrap()["choices"][0]["message"]["content"], "Hello from this Mac.");
        assert_eq!(prompts.recv_timeout(Duration::from_secs(2)).unwrap(),
            "Be brief.\nUser: First question.\nAssistant: First answer.\nUser: Next question.\nAssistant:");
    }

    #[test]
    fn nobody_picked_hears_when_the_small_model_fails_to_load() {
        let desk = Desk::new(None, json!([]));
        desk.state().litert_coreai().stand_in(|_| Err("internal error".into()));
        assert_eq!(desk.asks("Hello?").actors_woken.len(), 1);
        desk.hears(super::super::thinks_with::line("load"));
        let event = desk.state().list_desk_events(None, None)["events"].as_array().unwrap().iter()
            .find(|event| event["text"] == super::super::thinks_with::line("load")).unwrap().clone();
        assert_eq!(event["opens"], "screen:xdive/pane-models");
    }

    #[test]
    fn nobody_picked_does_not_ask_a_company_even_with_its_key() {
        let (url, asked) = server_at("127.0.0.1", |_| (200, br#"{"data":[{"id":"some-model"}]}"#.to_vec()));
        let key = "XDIVE_TEST_COMPANY_ONLY_API_KEY";
        std::env::set_var(key, "test-key");
        let desk = Desk::new(None, json!([]));
        desk.state().voice_runtime().model_lists.stand_in("company-only", &json!({
            "company": "Company", "chat_path": "/chat/completions", "base_url": url, "key_env": [key]
        }));
        assert!(!desk.state().has_configured_local_voice_llm());
        desk.gets_reason("missing");
        std::env::remove_var(key);
        assert!(asked.lock().unwrap().is_empty(), "automatic discovery never contacts the company");
    }

    #[test]
    fn nobody_picked_keeps_the_words_at_home() {
        for (address, is_at_home) in [
            ("http://127.0.0.1:9", true), ("http://192.168.1.20:8080/v1", true), ("http://100.80.1.2:1234/v1", true), ("http://studio.local:1234/v1", true),
            ("https://api.a-company-we-dont-know.example/v1", false), ("https://8.8.8.8/v1", false),
        ] {
            let there = crate::surfaces_party::classify_origin_reach_scope(address).reach_scope;
            assert_eq!(matches!(there.as_str(), "loopback" | "lan"), is_at_home, "{address}: {there}");
        }
        // They added this one, but it stands somewhere on the internet. It waits until they pick it.
        let desk = Desk::new(None, json!([{ "id": "far", "base_url": "https://api.a-company-we-dont-know.example/v1" }]));
        desk.gets_reason("missing");
    }

    /// The first of their servers never says which models it has.
    #[test]
    fn a_server_that_is_off_holds_up_nobody() {
        let (makers, _asked) = own_server();
        let mut makers = makers.as_array().unwrap().clone();
        let (off, _) = server_at("127.0.0.1", |_| { std::thread::sleep(Duration::from_secs(30)); (200, Vec::new()) });
        makers.insert(0, json!({ "id": "off", "label": "Off", "base_url": off }));
        let desk = Desk::new(None, Value::Array(makers));
        let began = Instant::now();
        assert_eq!(desk.asks("Remember Kyoto.").actors_woken.len(), 1);
        assert!(began.elapsed() < Duration::from_secs(4), "{:?}", began.elapsed());
        desk.hears("I'll remember Kyoto.");
    }

    /// Linda, added and written to the way the app does it.
    struct Linda {
        desk: Desk,
        id: String,
        app: std::sync::mpsc::Receiver<String>,
        shown: Vec<Value>,
    }

    impl Linda {
        /// `thinks` is what she was told to think with. "Add an AI" says nothing about it, and then it's xDive's own session, too.
        fn comes(pick: Option<&str>, makers: Value, thinks: Option<&str>) -> Self {
            let desk = Desk::new(pick, makers);
            let url = format!("http://{}/api/peers/spawn", desk.service.http_addr());
            let mut asks = json!({
                "room_id": "main", "name": "Linda", "harness_kind": "stream", "adapter_id": "cascaded_local_splash_kokoro",
                "modalities": ["duplex_audio", "text"], "operated_targets": ["screen", "room", "delegated_peers"],
                "model": "cascaded-local", "protocol_dialect": "local_cascade_inproc"
            });
            if let Some(thinks) = thinks { asks["backing_harness_id"] = json!(thinks); }
            let (status, added) = simple_json_request(&url, "POST", &asks.to_string(), &[], Duration::from_secs(3)).unwrap();
            assert_eq!(status, 200, "{added}");
            let id = serde_json::from_str::<Value>(&added).unwrap()["peer"]["id"].as_str().unwrap().to_string();
            let app = desk.state().subscribe_ws().1;
            Self { desk, id, app, shown: Vec::new() }
        }

        fn reads_aloud(&self, on: bool) {
            self.desk.state().voice_runtime().voice_settings_set(json!({ "speak_replies": on }).as_object().unwrap()).unwrap();
        }

        /// Her own card sends her id, and the field in the menu a list of everybody it's for.
        fn is_written(&self, text: &str, from_her_card: bool) -> Value {
            let mut line = json!({ "text": text, "modality": "text" });
            if from_her_card { line["actor_id"] = json!(self.id); } else { line["targeted_actor_ids"] = json!([self.id]); }
            crate::socket::dispatch_op(self.desk.state(), "actor_steer", line.as_object().unwrap(), None, None).unwrap()
        }

        /// Everything the app has been told to show that isn't from the person: who said it, and what.
        fn has_answered(&mut self) -> Vec<(String, String, String)> {
            self.shown.extend(self.app.try_iter().map(|event| serde_json::from_str(&event).unwrap()));
            let text = |event: &Value, field: &str| event["event"][field].as_str().unwrap_or_default().to_string();
            self.shown.iter().filter(|event| event["type"] == "desk:event" && event["event"]["mine"] == false)
                .map(|event| (text(event, "actor_id"), text(event, "actor_name"), text(event, "text"))).collect()
        }

        fn said(&self, words: &str) -> (String, String, String) { (self.id.clone(), "Linda".into(), words.into()) }

        fn said_aloud(&self) -> Vec<Value> {
            // It's also asked for its voices, and to stop.
            self.desk.spoken.lock().unwrap().iter().filter(|q| q.what.contains("/audio/speech") || q.what.contains("/audio/say"))
                .map(|q| q.json()["input"].clone()).collect()
        }
    }

    #[test]
    fn a_voice_that_thinks_here_answers_what_is_written_to_it() {
        for thinks in [None, Some("local-session-harness")] {
            let (makers, _asked) = own_server();
            let mut linda = Linda::comes(None, makers, thinks);
            linda.reads_aloud(false);
            let told = linda.is_written("Remember Kyoto.", true);
            assert_eq!((&told["delivered"], &told["targets"], &told["error"]), (&json!(true), &json!([linda.id]), &Value::Null), "{told}");
            until(|| !linda.has_answered().is_empty());

            linda.reads_aloud(true);
            let told = linda.is_written("What did I say?", false);
            assert_eq!(told["delivered"], true, "{told}");
            linda.desk.hears("You said Kyoto.");
            assert_eq!(linda.has_answered(), [linda.said("I'll remember Kyoto."), linda.said("You said Kyoto.")], "each answer once, under her name");
            assert_eq!(linda.said_aloud(), ["You said Kyoto."], "the first one was only to be read");
        }
    }

    #[test]
    fn a_voice_whose_model_is_off_says_why_when_it_is_written_to() {
        let picked = "I can\u{2019}t reach Mine on this Mac, so please open it and ask me again.";
        for (pick, why) in [(Some("mine:my-model"), picked), (None, super::super::thinks_with::line("missing"))] {
            let off = json!([{ "id": "mine", "label": "Mine", "base_url": crate::endpoint_cfg::stand_in::nobody(), "api_style": "openai-compatible" }]);
            let mut linda = Linda::comes(pick, off, None);
            linda.reads_aloud(false);
            linda.is_written("Remember Kyoto.", true);
            until(|| !linda.has_answered().is_empty());
            // It's through with that one when it takes the next.
            linda.reads_aloud(true);
            linda.is_written("What did I say?", true);
            linda.desk.hears(why);
            assert_eq!(linda.has_answered(), [linda.said(why), linda.said(why)], "the reason once for each message, under her name");
            assert_eq!(linda.said_aloud(), [why], "the first one was only to be read");
        }
    }

    #[test]
    fn nobody_picked_can_use_a_local_program_if_own_servers_have_no_chat_model() {
        let (own, asked_own) = server_at("127.0.0.1", |_| (200, br#"{"data":[{"id":"text-embedding"}]}"#.to_vec()));
        let (local, asked_local) = server_at("127.0.0.1", |q| {
            let body = if q.what.ends_with("/models") {
                json!({"data":[{"id":"local-model"}]})
            } else {
                json!({"choices":[{"message":{"content":"Here on this Mac."}}]})
            };
            (200, body.to_string().into_bytes())
        });
        let desk = Desk::new(None, json!([{ "id": "embeds", "base_url": own }]));
        desk.state().voice_runtime().model_lists.stand_in("local-program", &json!({
            "chat_path": "/chat/completions", "base_url": local
        }));
        assert_eq!(desk.asks("Hello?").actors_woken.len(), 1);
        desk.hears("Here on this Mac.");
        assert_eq!(asked_own.lock().unwrap().len(), 1);
        assert_eq!(asked_local.lock().unwrap().len(), 2);
    }

    #[test]
    fn nobody_picked_does_not_replace_a_gone_pick() {
        let (makers, asked) = own_server();
        let desk = Desk::new(Some("gone:model"), makers);
        desk.gets_reason("gone");
        assert!(asked.lock().unwrap().is_empty());
    }

    #[test]
    fn muted_peer_still_has_text_but_never_triggers_a_spoken_clause() {
        let dir = std::env::temp_dir().join(format!("xdive-fast-mute-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("voice-config.json"), r#"{"speak_replies":true}"#).unwrap();
        let state = ServiceState::new(crate::state::ServiceConfig {
            auto_approve_rules_path: dir.join("rules.json"), enable_native_engines: false, ..Default::default()
        });
        assert!(show_reply(&state, "a", "A", "first", None, false));
        state.set_actor_muted("a", true);
        assert!(!show_reply(&state, "a", "A", "still visible", None, false));
        assert!(show_reply(&state, "b", "B", "other", None, false));
        assert!(state.list_desk_events(None, None).to_string().contains("still visible"));
        drop(state);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn quiet_hours_allow_voice_requests_and_lock_explains_silence_once() {
        let dir = std::env::temp_dir().join(format!("xdive-fast-quiet-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("voice-config.json"), r#"{"speak_replies":true}"#).unwrap();
        let state = ServiceState::new(crate::state::ServiceConfig {
            auto_approve_rules_path: dir.join("rules.json"), enable_native_engines: false, ..Default::default()
        });
        let (_, app) = state.subscribe_ws();
        let (_, other) = state.subscribe_ws_for_surface(Some("other"));
        let posture = |posture| std::fs::write(dir.join("chimes-schedules.json"), json!({"schedules":[{
            "enabled":true, "start_hhmm":"00:00", "end_hhmm":"00:00",
            "days":["sun","mon","tue","wed","thu","fri","sat"], "posture":posture
        }]}).to_string()).unwrap();

        posture("dnd");
        assert!(!reply_can_speak(&state, None, None, false));
        assert!(reply_can_speak(&state, None, None, true));
        assert!(app.try_recv().is_err());

        posture("lock");
        assert!(!reply_can_speak(&state, None, None, false));
        for _ in 0..2 {
            assert!(!reply_can_speak(&state, None, None, true));
        }
        let notice: Value = serde_json::from_str(&app.try_recv().unwrap()).unwrap();
        assert_eq!(notice["message"], "Replies are silent while xDive is locked");
        assert!(app.try_recv().is_err() && other.try_recv().is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn concurrent_merge_coordinator_config_preserves_all_keys() {
        let dir = std::env::temp_dir().join(format!(
            "xdive-cfg-race-{}-{}",
            std::process::id(),
            crate::state::now_unix_ms()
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
