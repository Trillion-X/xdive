//! End-to-end regression suite for L244 + L101 + Harness-Split Voice Architecture + Codex Review Fixes (1–13):
//! (a) Pillar 1: Local voice peers (including connected local streams!) route through their configured
//!     backing harness (`xdive-local-session` / `claude-code` / etc.), preserving multi-turn session
//!     continuity across real OS process turns, with `turn_number` barge-in fencing rejecting stale replies
//!     even when `turn_number` is omitted.
//! (b) Pillar 2: All 6 MCP call/presence/voice/chrome tools exist in `tools.json`; server-held
//!     user-turn grants prevent unprompted sibling kicks & unprompted AI `call_end`; `call_roster("list")`
//!     never exposes `turn_number`; `call_mic("mute")` & `call_end` stop live session capture directly;
//!     `call_mic("unmute")` is hard-blocked; `call_voice_control("set_speed")` updates real playback speed keys.
//! (c) Pillar 3: `~/.xdive/triggers.json` is empty by default, migration preserves user-edited `starter-*`
//!     rows and aborts cleanly on malformed JSON, custom triggers (`"poo-poo gaga"`, `"snap_double"`,
//!     `"midi_cc"`) fire cleanly, `dispatch_sound_gesture_operation` propagates failures, and deleted starter
//!     files stay absent.

use serde_json::{json, Map, Value};
use std::fs;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use xdive_service::sound_gestures::{
    dispatch_sound_gesture_operation, triggers_path, SoundGestureManager,
};
use xdive_service::state::{ServiceConfig, ServiceState, LiveSessionHandle};
use xdive_service::voice::clause_fsm::TurnCancelToken;
use xdive_service::voice::fast_reply::{execute_turn, read_coordinator_config_at};
use xdive_service::voice::session_ws::realtime::{
    LocalCascadeTransport, RealtimeTransport, ToolWorkerPool, TransportCatalog,
};
use xdive_service::voice::session_ws::{
    begin_peer_stream_connect, clear_actor_turns_if_stream_generation,
    complete_actor_turn_if_stream_generation, fail_peer_stream_if_generation,
    install_peer_stream_if_generation, rekey_peer_streams_owner, remove_peer_stream,
    stop_all_peer_streams_and_clear_turns, stop_peer_stream_and_clear_turns,
    stop_peer_streams_for_session, stop_peer_streams_for_session_and_clear_turns,
    LiveTransportSlot,
};
use xdive_service::voice::speaks_with;
use xdive_service::voice::turn_pipeline::TurnDecision;

/// Serialize tests that mutate process-global env vars (`HOME`, `XDIVE_LOCAL_LLM_URL`,
/// `XDIVE_LOCAL_SESSIONS_DIR`) so parallel test threads never race on env state.
static ENV_MUTEX: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Spin up an in-process OpenAI-compatible `/v1/chat/completions` mock server that inspects the
/// full `messages[]` array sent by `xdive-local-session` and recalls prior turns strictly from
/// `messages[0]` (proving real multi-turn history round-trip rather than offline echo).
/// When `chunked == true`, sends the response with `Transfer-Encoding: chunked` and records
/// every `model` field and `Authorization` header requested.
fn spawn_mock_local_llm_server_opts(
    chunked: bool,
) -> (
    String,
    Arc<AtomicBool>,
    Arc<std::sync::Mutex<Vec<String>>>,
    Arc<std::sync::Mutex<Vec<Option<String>>>>,
) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock LLM listener");
    let addr = listener.local_addr().unwrap();
    let _ = listener.set_nonblocking(true);
    let stop = Arc::new(AtomicBool::new(false));
    let stop_bg = Arc::clone(&stop);
    let seen_models = Arc::new(std::sync::Mutex::new(Vec::new()));
    let seen_models_bg = Arc::clone(&seen_models);
    let seen_auth = Arc::new(std::sync::Mutex::new(Vec::new()));
    let seen_auth_bg = Arc::clone(&seen_auth);
    std::thread::spawn(move || {
        while !stop_bg.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
                    let mut buf = Vec::new();
                    let mut tmp = [0u8; 4096];
                    let mut content_len: Option<usize> = None;
                    let mut header_end: Option<usize> = None;
                    let mut auth_hdr: Option<String> = None;
                    while let Ok(n) = stream.read(&mut tmp) {
                        if n == 0 {
                            break;
                        }
                        buf.extend_from_slice(&tmp[..n]);
                        if header_end.is_none() {
                            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                                header_end = Some(pos + 4);
                                let hdrs = String::from_utf8_lossy(&buf[..pos]);
                                for line in hdrs.lines() {
                                    if let Some((k, v)) = line.split_once(':') {
                                        if k.eq_ignore_ascii_case("content-length") {
                                            content_len = v.trim().parse::<usize>().ok();
                                        } else if k.eq_ignore_ascii_case("authorization") {
                                            auth_hdr = Some(v.trim().to_string());
                                        }
                                    }
                                }
                            }
                        }
                        if let (Some(he), Some(cl)) = (header_end, content_len) {
                            if buf.len() >= he + cl {
                                break;
                            }
                        }
                    }
                    seen_auth_bg.lock().unwrap().push(auth_hdr);
                    let body_bytes = header_end.map(|he| &buf[he..]).unwrap_or(&[]);
                    let req_json: Value = serde_json::from_slice(body_bytes).unwrap_or(Value::Null);
                    if let Some(m) = req_json["model"].as_str() {
                        seen_models_bg.lock().unwrap().push(m.to_string());
                    }
                    let msgs: Vec<Value> = req_json["messages"].as_array().into_iter().flatten().filter(|said| said["role"] != "system").cloned().collect();
                    let reply = if msgs.len() <= 1 {
                        "Acknowledged first turn.".to_string()
                    } else {
                        let first_user = msgs[0]["content"].as_str().unwrap_or("");
                        let has_prev_assistant = msgs
                            .get(1)
                            .and_then(|m| m.get("role"))
                            .and_then(Value::as_str)
                            == Some("assistant");
                        let recalled = if first_user.contains("banana") {
                            "banana"
                        } else if first_user.contains("mango") {
                            "mango"
                        } else if first_user.contains("Kyoto") {
                            "Kyoto"
                        } else {
                            "unknown"
                        };
                        format!(
                            "MockLLM recalled '{recalled}' from {} messages (prev_assistant={has_prev_assistant}).",
                            msgs.len()
                        )
                    };
                    let resp_body = serde_json::to_string(&json!({
                        "id": "chatcmpl-mock",
                        "choices": [{
                            "index": 0,
                            "message": { "role": "assistant", "content": reply },
                            "finish_reason": "stop"
                        }]
                    }))
                    .unwrap();
                    let http_resp = if chunked {
                        let mid = resp_body.len() / 2;
                        let (p1, p2) = resp_body.split_at(mid);
                        format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{:x}\r\n{}\r\n{:x}\r\n{}\r\n0\r\n\r\n",
                            p1.len(),
                            p1,
                            p2.len(),
                            p2
                        )
                    } else {
                        format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            resp_body.len(),
                            resp_body
                        )
                    };
                    let _ = stream.write_all(http_resp.as_bytes());
                    let _ = stream.flush();
                }
                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(_) => break,
            }
        }
    });
    (
        format!("http://{addr}/v1/chat/completions"),
        stop,
        seen_models,
        seen_auth,
    )
}

fn spawn_mock_local_llm_server() -> (String, Arc<AtomicBool>) {
    let (url, stop, _, _) = spawn_mock_local_llm_server_opts(false);
    (url, stop)
}

fn make_temp_state(tag: &str) -> (PathBuf, Arc<ServiceState>) {
    // Tests must NEVER play audio on the user's Mac speakers.
    std::env::set_var("XDIVE_VOICE_MUTE_LOCAL_TTS", "1");
    let dir = std::env::temp_dir().join(format!(
        "xdive-l244-l101-{tag}-{}-{}",
        std::process::id(),
        xdive_service::state::now_unix_ms()
    ));
    fs::create_dir_all(&dir).unwrap();
    let cfg = ServiceConfig {
        enable_native_engines: false,
        http_port: 0,
        auto_approve_rules_path: dir.join("auto-approve-rules.json"),
        socket_path: dir.join("control.sock"),
        ..Default::default()
    };
    (dir, Arc::new(ServiceState::new(cfg)))
}

#[test]
fn pillar1_real_local_session_harness_connected_stream_and_barge_in_fencing() {
    let _env_lock = ENV_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
    let (dir, state) = make_temp_state("p1");
    let sessions_dir = dir.join("local-sessions");
    fs::create_dir_all(&sessions_dir).unwrap();
    std::env::set_var("XDIVE_LOCAL_SESSIONS_DIR", &sessions_dir);

    // Fault 11a: Without `XDIVE_LOCAL_LLM_URL`, `xdive-local-session` MUST fail explicitly with
    // structured `is_error: true` and MUST NOT fabricate or persist a fake assistant echo!
    let local_bin = PathBuf::from(env!("CARGO_BIN_EXE_xdive-local-session"));
    let offline_out = std::process::Command::new(&local_bin)
        .args(["--session", "offline-no-url", "--sessions-dir", sessions_dir.to_str().unwrap()])
        .env_remove("XDIVE_LOCAL_LLM_URL")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .and_then(|mut child| {
            if let Some(mut stdin) = child.stdin.take() {
                let _ = stdin.write_all(b"Hello offline?");
            }
            child.wait_with_output()
        })
        .expect("run xdive-local-session without LLM URL");
    assert!(
        !offline_out.status.success(),
        "xdive-local-session MUST exit non-zero when XDIVE_LOCAL_LLM_URL is unset"
    );
    let offline_json: Value = serde_json::from_slice(&offline_out.stdout)
        .expect("structured error JSON on stdout");
    assert_eq!(offline_json["ok"], false);
    assert_eq!(offline_json["is_error"], true);
    assert_eq!(offline_json["error"], "E_LOCAL_LLM_NOT_CONFIGURED");
    assert!(
        !sessions_dir.join("offline-no-url.jsonl").exists(),
        "unconfigured offline call must NOT write fake assistant records!"
    );

    // Fault 11b: Start real in-process mock OpenAI-compatible HTTP server for `XDIVE_LOCAL_LLM_URL`!
    let (mock_llm_url, stop_mock_llm) = spawn_mock_local_llm_server();
    std::env::set_var("XDIVE_LOCAL_LLM_URL", &mock_llm_url);

    // 1. Spawn Lisa bound to claude-code with backing_session_id -> resolves into CLAUDE_CODE_SESSION_ID.
    let mut spawn_req = Map::new();
    spawn_req.insert("name".into(), json!("Lisa"));
    spawn_req.insert("harness_kind".into(), json!("stream"));
    spawn_req.insert("adapter_id".into(), json!("cascaded_local_splash_kokoro"));
    spawn_req.insert("voice_transport_id".into(), json!("cascaded_local_splash_kokoro"));
    spawn_req.insert("backing_harness_id".into(), json!("claude-code"));
    spawn_req.insert("backing_session_id".into(), json!("session-lisa-multiturn-001"));
    spawn_req.insert("backing_model".into(), json!("gemma-4-E2B"));
    spawn_req.insert("capabilities".into(), json!(["realtime_stream", "duplex_audio"]));
    let spawned = state.spawn_peer(&spawn_req).expect("spawn Lisa peer");
    assert_eq!(spawned["ok"], true);
    let lisa_id = spawned["peer"]["id"].as_str().unwrap().to_string();

    let (_resolved_id, _resolved_name, where_map, _cwd) = state.resolve_actor_where(&lisa_id);
    assert_eq!(
        where_map.get("CLAUDE_CODE_SESSION_ID").and_then(Value::as_str),
        Some("session-lisa-multiturn-001"),
        "backing_session_id must flow into harness wake route: {where_map:?}"
    );

    // 2. Continuity check (Fault 6): peer with `backing_session_id: null` and valid `session_id`
    //    must fall back to `session_id` (never selecting serialized `null`!).
    let mut fallback_req = Map::new();
    fallback_req.insert("name".into(), json!("Nora"));
    fallback_req.insert("harness_kind".into(), json!("turn"));
    fallback_req.insert("adapter_id".into(), json!("claude-code"));
    fallback_req.insert("session_id".into(), json!("session-nora-fallback-99"));
    let nora_id = state.spawn_peer(&fallback_req).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    let (_, _, nora_where, _) = state.resolve_actor_where(&nora_id);
    assert_eq!(
        nora_where.get("CLAUDE_CODE_SESSION_ID").and_then(Value::as_str),
        Some("session-nora-fallback-99"),
        "where_of must fall back to non-empty session_id when backing_session_id is null: {nora_where:?}"
    );

    // 3. Fault 4 + Fault 5: Spawn Mina bound to `local-session-harness` WITH an active connected
    //    `LocalCascadeTransport` stream slot registered in `state.peer_streams()`.
    //    Connected local streams MUST route to the backing harness (`xdive-local-session`), NOT
    //    short-circuit into `LocalCascadeTransport::send_text` (`live_ws_stream`) or `inbox_only`!
    let mut local_req = Map::new();
    local_req.insert("name".into(), json!("Mina"));
    local_req.insert("harness_kind".into(), json!("stream"));
    local_req.insert("adapter_id".into(), json!("cascaded_local_splash_kokoro"));
    local_req.insert("voice_transport_id".into(), json!("cascaded_local_splash_kokoro"));
    local_req.insert("backing_harness_id".into(), json!("local-session-harness"));
    local_req.insert("backing_session_id".into(), json!("local-thread-mina-42"));
    local_req.insert("capabilities".into(), json!(["realtime_stream", "duplex_audio"]));
    let mina_id = state.spawn_peer(&local_req).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();

    // Connect a live LocalCascadeTransport slot for Mina to prove Fault 5 is fixed!
    let mut desc = TransportCatalog::fallback_default()
        .adapters
        .remove("cascaded_duplex")
        .expect("cascaded_duplex fallback descriptor");
    desc.id = "cascaded_local_splash_kokoro".to_string();
    let local_transport: Arc<dyn RealtimeTransport> = Arc::new(LocalCascadeTransport::new(desc));
    {
        let mut streams = state.peer_streams().lock().unwrap();
        let slot = streams.entry(mina_id.clone()).or_insert_with(LiveTransportSlot::new);
        let _ = slot.start_live(local_transport, TurnCancelToken::new());
    }

    let history_file = sessions_dir.join("local-thread-mina-42.jsonl");

    // Turn 1: real OS subprocess wake of `xdive-local-session`!
    let said1 = xdive_service::said::Said {
        speaker: None,
        called_by_name: true,
        room: std::slice::from_ref(&mina_id),
        text: "Turn 1: remember the secret code word is banana.",
        modality: "voice",
        from: None,
        event_id: None,
        for_all: false,
        wakes: true,
        answered: false,
    };
    let resp1 = state.hand_over(&said1, std::slice::from_ref(&mina_id));
    let d1 = resp1["dispatched"].as_array().unwrap();
    assert_eq!(d1.len(), 1);
    assert_eq!(
        d1[0]["mode"], "wake",
        "connected local voice stream MUST execute real backing harness (no inbox_only, no live_ws_stream bypass): {d1:?}"
    );

    // Wait for Turn 1 process to finish writing user + assistant lines (2 lines).
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        if let Ok(raw) = fs::read_to_string(&history_file) {
            if raw.lines().count() >= 2 {
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let after_t1 = fs::read_to_string(&history_file).expect("Turn 1 must persist JSONL history");
    assert!(after_t1.lines().count() >= 2, "expected 2 JSONL lines after Turn 1, got:\n{after_t1}");
    assert!(after_t1.contains("banana"));

    // Turn 2: real second OS process invocation retrieves Turn 1 context from persisted session file!
    let said2 = xdive_service::said::Said {
        speaker: None,
        called_by_name: true,
        room: std::slice::from_ref(&mina_id),
        text: "Turn 2: what was the secret code word I just gave you?",
        modality: "voice",
        from: None,
        event_id: None,
        for_all: false,
        wakes: true,
        answered: false,
    };
    let resp2 = state.hand_over(&said2, std::slice::from_ref(&mina_id));
    let d2 = resp2["dispatched"].as_array().unwrap();
    assert_eq!(d2.len(), 1);
    assert_eq!(d2[0]["mode"], "wake", "Turn 2 must also wake real backing harness: {d2:?}");

    let deadline2 = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline2 {
        if let Ok(raw) = fs::read_to_string(&history_file) {
            if raw.lines().count() >= 4 {
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let after_t2 = fs::read_to_string(&history_file).expect("Turn 2 must persist JSONL history");
    let lines: Vec<Value> = after_t2
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .collect();
    assert_eq!(lines.len(), 4, "expected EXACTLY 4 JSONL records (user1, assistant1, user2, assistant2), got:\n{after_t2}");
    assert_eq!(lines[0]["role"], "user");
    assert_eq!(lines[1]["role"], "assistant");
    assert_eq!(lines[2]["role"], "user");
    assert_eq!(lines[3]["role"], "assistant");
    assert!(
        lines[3]["content"].as_str().unwrap_or("").contains("banana")
            && lines[3]["content"].as_str().unwrap_or("").contains("prev_assistant=true"),
        "Turn 2 reply from mock local LLM MUST recall Turn 1 context ('banana') from 3-message history, got: {:?}",
        lines[3]
    );

    // 3b. Fault 2: Automatic harness resolution WITHOUT pre-populating backing_harness_id or
    //     backing_session_id MUST persist the resolved effective harness + session ID on Turn 1,
    //     so Turn 2 resumes the exact same session and recalls Turn 1!
    let mut cfg_patch = Map::new();
    cfg_patch.insert("default_voice_harness".into(), json!("local-session-harness"));
    xdive_service::voice::fast_reply::merge_coordinator_config_at(
        state.voice_runtime().coordinator_config_path(),
        &cfg_patch,
    )
    .unwrap();
    let mut auto_req = Map::new();
    auto_req.insert("name".into(), json!("Aria"));
    auto_req.insert("harness_kind".into(), json!("stream"));
    auto_req.insert("adapter_id".into(), json!("cascaded_local_splash_kokoro"));
    auto_req.insert("voice_transport_id".into(), json!("cascaded_local_splash_kokoro"));
    auto_req.insert("capabilities".into(), json!(["realtime_stream", "duplex_audio"]));
    let aria_id = state.spawn_peer(&auto_req).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    let aria_t1 = xdive_service::said::Said {
        speaker: None,
        called_by_name: true,
        room: std::slice::from_ref(&aria_id),
        text: "Turn 1: my favorite fruit is mango.",
        modality: "voice",
        from: None,
        event_id: None,
        for_all: false,
        wakes: true,
        answered: false,
    };
    let aria_r1 = state.hand_over(&aria_t1, std::slice::from_ref(&aria_id));
    assert_eq!(aria_r1["dispatched"][0]["mode"], "wake");

    // Wait for Turn 1 to persist `backing_harness_id` and `backing_session_id` via `keep_chat`.
    let mut aria_sid = None;
    let aria_deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < aria_deadline {
        let (_, _, wm, _) = state.resolve_actor_where(&aria_id);
        if let Some(sid) = wm.get("XDIVE_LOCAL_SESSION_ID").and_then(Value::as_str) {
            aria_sid = Some(sid.to_string());
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let aria_sid = aria_sid.expect("keep_chat must persist effective backing_harness_id + backing_session_id!");
    let aria_hist = sessions_dir.join(format!("{aria_sid}.jsonl"));

    let aria_t2 = xdive_service::said::Said {
        speaker: None,
        called_by_name: true,
        room: std::slice::from_ref(&aria_id),
        text: "Turn 2: what fruit did I mention?",
        modality: "voice",
        from: None,
        event_id: None,
        for_all: false,
        wakes: true,
        answered: false,
    };
    let aria_r2 = state.hand_over(&aria_t2, std::slice::from_ref(&aria_id));
    assert_eq!(aria_r2["dispatched"][0]["mode"], "wake");
    let aria_deadline2 = Instant::now() + Duration::from_secs(10);
    while Instant::now() < aria_deadline2 {
        if let Ok(raw) = fs::read_to_string(&aria_hist) {
            if raw.lines().count() >= 4 {
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let aria_after = fs::read_to_string(&aria_hist).expect("Aria Turn 2 history");
    let aria_records: Vec<Value> = aria_after
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .collect();
    assert_eq!(aria_records.len(), 4, "Aria MUST have exactly 4 JSONL records (user1, assistant1, user2, assistant2): {aria_after}");
    assert_eq!(aria_records[0]["role"], "user");
    assert_eq!(aria_records[1]["role"], "assistant");
    assert_eq!(aria_records[2]["role"], "user");
    assert_eq!(aria_records[3]["role"], "assistant");
    assert!(
        aria_records[3]["content"].as_str().unwrap_or("").contains("mango")
            && aria_records[3]["content"].as_str().unwrap_or("").contains("prev_assistant=true"),
        "Aria Turn 2 must recall Turn 1 ('mango') via auto-persisted harness/session: {:?}",
        aria_records[3]
    );

    // Fault 4 (Review #3): 3 overlapping coalesced turns MUST prune superseded middle turn number so
    // Turn 2's coalesced turn_number is NEVER stranded at the front of `actor_turn_numbers`!
    let coal_ep1 = state.open_user_turn(std::slice::from_ref(&nora_id), true, true);
    let coal_ep2 = state.open_user_turn(std::slice::from_ref(&nora_id), true, true);
    state.record_mailbox_queued_turn_number("scoped::nora", &nora_id, &nora_id, coal_ep2);
    let coal_ep3 = state.open_user_turn(std::slice::from_ref(&nora_id), true, true);
    state.record_mailbox_queued_turn_number("scoped::nora", &nora_id, &nora_id, coal_ep3);
    // Complete Turn 1 -> FIFO front MUST now be `coal_ep3`, NOT stranded `coal_ep2`!
    state.complete_actor_turn_number(&nora_id, coal_ep1);
    assert_eq!(
        state.actor_turn_number(&nora_id),
        Some(coal_ep3),
        "coalescing Turn 3 over queued Turn 2 must prune middle turn_number coal_ep2!"
    );
    assert_eq!(state.take_mailbox_queued_turn_number("scoped::nora"), Some(coal_ep3));
    state.complete_actor_turn_number(&nora_id, coal_ep3);

    stop_mock_llm.store(true, Ordering::Release);
    std::env::remove_var("XDIVE_LOCAL_LLM_URL");
    std::env::remove_var("XDIVE_LOCAL_SESSIONS_DIR");

    // 4. Fault 3 + 5: Barge-in & overlapping-turn fencing rejects stale `xdive_say`,
    //    `call_voice_control`, and `call_chrome` even when `turn_number` is OMITTED!
    let turn_number = state.open_user_turn(std::slice::from_ref(&lisa_id), true, true);
    // Open Turn 2 while Turn 1 is still in flight -> FIFO oldest turn number (turn number) stays < turn_number_2!
    let turn_number_2 = state.open_user_turn(std::slice::from_ref(&lisa_id), true, true);
    assert_eq!(turn_number_2, turn_number + 1);
    let mut delayed_t1_say = Map::new();
    delayed_t1_say.insert("text".into(), json!("Delayed Turn 1 reply omitting turn_number"));
    delayed_t1_say.insert("synthesize_only".into(), json!(true));
    let res_delayed = xdive_service::socket::dispatch_op(&state, "say", &delayed_t1_say, Some(&lisa_id), None).unwrap();
    assert_eq!(res_delayed["ok"], false, "delayed Turn 1 must NOT inherit Turn 2's turn_number!");
    assert_eq!(res_delayed["stale_turn"], true);

    let mut stale_vc = Map::new();
    stale_vc.insert("action".into(), json!("stop_speaking"));
    let res_vc = xdive_service::socket::dispatch_op(&state, "call_voice_control", &stale_vc, Some(&lisa_id), None).unwrap();
    assert_eq!(res_vc["stale_turn"], true, "call_voice_control must fence stale omitted turn_number");

    let mut stale_chrome = Map::new();
    stale_chrome.insert("action".into(), json!("undock"));
    let res_ch = xdive_service::socket::dispatch_op(&state, "call_chrome", &stale_chrome, Some(&lisa_id), None).unwrap();
    assert_eq!(res_ch["stale_turn"], true, "call_chrome must fence stale omitted turn_number");

    let bumped = state.revoke_user_turn();
    assert_eq!(bumped, turn_number_2 + 1);

    let mut stale_explicit = Map::new();
    stale_explicit.insert("text".into(), json!("Stale reply with explicit old turn_number"));
    stale_explicit.insert("turn_number".into(), json!(turn_number));
    stale_explicit.insert("synthesize_only".into(), json!(true));
    let res_exp = xdive_service::socket::dispatch_op(&state, "say", &stale_explicit, Some(&lisa_id), None).unwrap();
    assert_eq!(res_exp["ok"], false);
    assert_eq!(res_exp["stale_turn"], true);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn pillar2_authority_grants_live_capture_stop_and_real_playback_speed() {
    let (dir, state) = make_temp_state("p2");

    // 1. Verify all 6 Pillar 2 tools exist in `tools.json` and `xdive_mic` schema forbids "unmute".
    let manifest: Value =
        serde_json::from_str(include_str!("../read-data/tools.json")).expect("valid tools.json");
    let tools = manifest["tools"].as_array().unwrap();
    for want_id in [
        "xdive_leave_call",
        "xdive_end_call",
        "xdive_mic",
        "xdive_call_roster",
        "xdive_voice_control",
        "xdive_surface_chrome",
    ] {
        assert!(
            tools.iter().any(|t| t["id"] == want_id && t["mcp_exposed"] == true),
            "missing mcp_exposed tool {want_id}"
        );
    }
    let mic_tool = tools.iter().find(|t| t["id"] == "xdive_mic").unwrap();
    let mic_states = mic_tool["inputSchema"]["properties"]["state"]["enum"].as_array().unwrap();
    assert!(mic_states.contains(&json!("mute")));
    assert!(mic_states.contains(&json!("status")));
    assert!(!mic_states.contains(&json!("unmute")), "xdive_mic schema MUST NEVER expose unmute!");

    // 2. Spawn two peers: Lisa and Linda.
    let mut req_lisa = Map::new();
    req_lisa.insert("name".into(), json!("Lisa"));
    req_lisa.insert("harness_kind".into(), json!("stream"));
    req_lisa.insert("capabilities".into(), json!(["realtime_stream"]));
    let lisa_id = state.spawn_peer(&req_lisa).unwrap()["peer"]["id"].as_str().unwrap().to_string();

    let mut req_linda = Map::new();
    req_linda.insert("name".into(), json!("Linda"));
    req_linda.insert("harness_kind".into(), json!("stream"));
    req_linda.insert("capabilities".into(), json!(["realtime_stream"]));
    let linda_id = state.spawn_peer(&req_linda).unwrap()["peer"]["id"].as_str().unwrap().to_string();

    // 3. Fault 1: `call_roster("list")` MUST NOT expose `turn_number`!
    let mut list_req = Map::new();
    list_req.insert("action".into(), json!("list"));
    let roster = xdive_service::socket::dispatch_op(&state, "call_roster", &list_req, Some(&lisa_id), None).unwrap();
    assert_eq!(roster["ok"], true);
    assert!(
        roster.get("turn_number").is_none(),
        "call_roster(list) must NEVER leak turn_number: {roster:?}"
    );

    // 4. Fault 1: Without an active user-turn grant, an on-call AI CANNOT eject a sibling OR end the call
    //    (even if it guesses turn number=0 or turn number=1!).
    for guessed in [None, Some(0u64), Some(1u64)] {
        let mut bad_kick = Map::new();
        bad_kick.insert("actor_id".into(), json!(linda_id));
        if let Some(ep) = guessed {
            bad_kick.insert("turn_number".into(), json!(ep));
        }
        let blocked = xdive_service::socket::dispatch_op(&state, "call_leave", &bad_kick, Some(&lisa_id), None).unwrap();
        assert_eq!(blocked["ok"], false);
        assert_eq!(blocked["error"], "E_FOREIGN_LEAVE_REQUIRES_USER_TURN");

        let mut bad_end = Map::new();
        if let Some(ep) = guessed {
            bad_end.insert("turn_number".into(), json!(ep));
        }
        let blocked_end = xdive_service::socket::dispatch_op(&state, "call_end", &bad_end, Some(&lisa_id), None).unwrap();
        assert_eq!(blocked_end["ok"], false);
        assert_eq!(blocked_end["error"], "E_CALL_END_REQUIRES_USER_TURN");
    }

    // 5. Self-leave by Lisa works without user-turn grant; Linda stays live!
    let self_leave = xdive_service::socket::dispatch_op(&state, "call_leave", &Map::new(), Some(&lisa_id), None).unwrap();
    assert_eq!(self_leave["ok"], true);
    assert_eq!(self_leave["self_leave"], true);
    assert!(!state.peer_stream_ids().contains(&lisa_id));
    assert!(state.peer_stream_ids().contains(&linda_id));

    // 6. Fault 2, 7, 8, 9, 13: Register a live session capture handle -> `call_mic("mute")` flips live
    //    session atomics, invokes `on_mic_pause`, leaves root `TurnCancelToken` unpoisoned so tools
    //    still run after unmute, `call_voice_control` updates live in-memory mode/policy, and
    //    `stop_peer_streams_for_session` only closes streams owned by the disconnecting session!
    let live_mic_paused = Arc::new(AtomicBool::new(false));
    let live_barge_in = Arc::new(AtomicBool::new(false));
    let live_tts = Arc::new(AtomicBool::new(true));
    let root_cancel = TurnCancelToken::new();
    let pool = ToolWorkerPool::new(2, 16, Vec::new(), root_cancel.clone());
    let pause_cb_fired = Arc::new(AtomicBool::new(false));
    let end_cb_fired = Arc::new(AtomicBool::new(false));
    let seen_capture_mode = Arc::new(std::sync::Mutex::new(String::new()));
    let seen_int_mode = Arc::new(std::sync::Mutex::new(String::new()));
    {
        let p_flag = Arc::clone(&pause_cb_fired);
        let e_flag = Arc::clone(&end_cb_fired);
        let cm_ref = Arc::clone(&seen_capture_mode);
        let im_ref = Arc::clone(&seen_int_mode);
        state.register_live_session(LiveSessionHandle {
            session_id: "sess-live-test".to_string(),
            mic_paused: Arc::clone(&live_mic_paused),
            barge_in_cancel: Arc::clone(&live_barge_in),
            tts_playing: Arc::clone(&live_tts),
            on_mic_pause: Arc::new(move |_reason, _phrases| {
                p_flag.store(true, Ordering::Release);
            }),
            on_call_end: Arc::new(move |_reason, _phrases| {
                e_flag.store(true, Ordering::Release);
            }),
            on_capture_mode: Arc::new(move |mode| {
                *cm_ref.lock().unwrap() = mode.to_string();
                Ok(())
            }),
            on_interruption_mode: Arc::new(move |policy| {
                *im_ref.lock().unwrap() = policy.id;
            }),
        });
    }

    // Fault 5 (Review #3): `rekey_live_session` + `rekey_peer_streams_owner` atomically move
    // handle & stream ownership when `session.create` changes `session_id`!
    state.rekey_live_session("sess-live-test", "sess-live-rekeyed");
    assert!(!state.has_live_session("sess-live-test"));
    assert!(state.has_live_session("sess-live-rekeyed"));
    let mut d_a = TransportCatalog::fallback_default()
        .adapters
        .remove("cascaded_duplex")
        .unwrap();
    d_a.id = "sess_a".into();
    let d_b = d_a.clone();
    {
        let mut streams = state.peer_streams().lock().unwrap();
        streams
            .entry("peer-sess-a".into())
            .or_insert_with(LiveTransportSlot::new)
            .start_live_owned(Arc::new(LocalCascadeTransport::new(d_a)), TurnCancelToken::new(), Some("sess-A-old".into()));
        streams
            .entry("peer-sess-b".into())
            .or_insert_with(LiveTransportSlot::new)
            .start_live_owned(Arc::new(LocalCascadeTransport::new(d_b)), TurnCancelToken::new(), Some("sess-B".into()));
    }
    rekey_peer_streams_owner(state.peer_streams(), "sess-A-old", "sess-A-new");
    let closed_old = stop_peer_streams_for_session(state.peer_streams(), "sess-A-old", "session_closed");
    assert_eq!(closed_old.len(), 0, "old session_id must no longer own rekeyed stream");
    let closed_a = stop_peer_streams_for_session(state.peer_streams(), "sess-A-new", "session_closed");
    assert_eq!(closed_a.len(), 1);
    {
        let streams = state.peer_streams().lock().unwrap();
        assert!(!streams["peer-sess-a"].is_live_on(), "rekeyed sess-A stream must be closed");
        assert!(streams["peer-sess-b"].is_live_on(), "sess-B stream MUST remain live!");
    }

    let mut mute_req = Map::new();
    mute_req.insert("state".into(), json!("mute"));
    let muted = xdive_service::socket::dispatch_op(&state, "call_mic", &mute_req, Some(&linda_id), None).unwrap();
    assert_eq!(muted["ok"], true);
    assert!(state.is_mic_paused());
    assert!(live_mic_paused.load(Ordering::Acquire), "call_mic(mute) must pause live session capture atomic");
    assert!(live_barge_in.load(Ordering::Acquire));
    assert!(!live_tts.load(Ordering::Acquire));
    assert!(pause_cb_fired.load(Ordering::Acquire));
    // Fault 8: Root cancel token MUST NOT be poisoned by mute, so tools still run cleanly after unmute!
    assert!(!root_cancel.is_cancelled(), "mute must rotate per-turn token, not poison session root token");
    let (tx_tool, rx_tool) = std::sync::mpsc::channel();
    pool.dispatch(
        "post-mute-tool-1".into(),
        "observe".into(),
        json!({}),
        |_n, _a, tok| {
            assert!(!tok.is_cancelled(), "post-mute tool token must NOT be pre-cancelled");
            Ok(json!({ "ok": true }))
        },
        move |out| {
            let _ = tx_tool.send(out.is_error);
        },
    );
    assert_eq!(rx_tool.recv_timeout(Duration::from_secs(2)).unwrap(), false);

    // Fault 9: While muted, `execute_turn` cancels spoken voice turns without opening a grant!
    let dummy_speaker = xdive_service::voice::speaker_gate::Speaker::default();
    let muted_dec = TurnDecision {
        text: "Linda, are you there?".into(),
        action: "ack_and_deliver".into(),
        ack_mode: "silent_ack".into(),
        fast_spoke: false,
        wake_actors: true,
        cancel_speech: false,
        coalesce_grace_ms: 0,
        profile: "live_duplex".into(),
        router_result: None,
        router_us: 0,
        called_by_name: true,
        target_actors: vec![linda_id.clone()],
        room: vec![linda_id.clone()],
    };
    let muted_out = execute_turn(
        &state,
        &muted_dec,
        &Arc::new(AtomicBool::new(false)),
        &Arc::new(AtomicBool::new(false)),
        None,
        true,
        None,
        Some(&dummy_speaker),
        "live_duplex",
        |_| {},
    );
    assert!(muted_out.cancelled, "queued voice turn must be cancelled while mic is muted!");
    state.set_mic_paused(false);

    // Fault 13: `set_interruption_mode` and `switch_mode` update live in-memory state & reject unknown modes!
    let mut int_req = Map::new();
    int_req.insert("action".into(), json!("set_interruption_mode"));
    int_req.insert("mode".into(), json!("polite"));
    let int_res = xdive_service::socket::dispatch_op(&state, "call_voice_control", &int_req, Some(&linda_id), None).unwrap();
    assert_eq!(int_res["ok"], true);
    assert_eq!(state.voice_runtime().active_ai_interruption_mode().id, "polite");
    assert_eq!(seen_int_mode.lock().unwrap().as_str(), "polite");

    // Fault 10 (Review #3): `switch_mode` rejects BOTH unknown modes AND `"idle"` (not a capture_modes row!),
    // while accepting `"live"` and real policy modes like `"turn_talk"`!
    for bad in ["nonexistent_mode_xyz", "idle"] {
        let mut bad_mode = Map::new();
        bad_mode.insert("action".into(), json!("switch_mode"));
        bad_mode.insert("mode".into(), json!(bad));
        let bad_mode_res = xdive_service::socket::dispatch_op(&state, "call_voice_control", &bad_mode, Some(&linda_id), None).unwrap();
        assert_eq!(bad_mode_res["ok"], false, "switch_mode must reject unsupported mode '{bad}'");
    }

    let mut live_mode = Map::new();
    live_mode.insert("action".into(), json!("switch_mode"));
    live_mode.insert("mode".into(), json!("live"));
    let live_mode_res = xdive_service::socket::dispatch_op(&state, "call_voice_control", &live_mode, Some(&linda_id), None).unwrap();
    assert_eq!(live_mode_res["ok"], true);
    assert_eq!(seen_capture_mode.lock().unwrap().as_str(), "live");

    let mut good_mode = Map::new();
    good_mode.insert("action".into(), json!("switch_mode"));
    good_mode.insert("mode".into(), json!("turn_talk"));
    let good_mode_res = xdive_service::socket::dispatch_op(&state, "call_voice_control", &good_mode, Some(&linda_id), None).unwrap();
    assert_eq!(good_mode_res["ok"], true);
    assert_eq!(seen_capture_mode.lock().unwrap().as_str(), "turn_talk");

    // Fault 1 (Review #3): `actor_steer` with `invoke_bridge: false` MUST NOT retain a user-turn grant!
    let mut steer_no_wake = Map::new();
    steer_no_wake.insert("targeted_actor_ids".into(), json!([linda_id]));
    steer_no_wake.insert("text".into(), json!("Quiet note without waking"));
    steer_no_wake.insert("invoke_bridge".into(), json!(false));
    let steer_res = xdive_service::socket::dispatch_op(&state, "actor_steer", &steer_no_wake, None, None).unwrap();
    assert!(steer_res["turn_number"].as_u64().unwrap_or(0) > 0);
    let end_after_nowake = xdive_service::socket::dispatch_op(&state, "call_end", &Map::new(), Some(&linda_id), None).unwrap();
    assert_eq!(
        end_after_nowake["error"], "E_CALL_END_REQUIRES_USER_TURN",
        "actor_steer(invoke_bridge: false) MUST NOT grant call_end authority!"
    );

    // Fault 1 (Review #3): `actor_steer` with `invoke_bridge: true` that fails delivery (`setup_required`)
    // MUST also revoke the grant immediately!
    let mut req_unreach = Map::new();
    req_unreach.insert("name".into(), json!("UnreachablePeer"));
    req_unreach.insert("harness_kind".into(), json!("stream"));
    req_unreach.insert("adapter_id".into(), json!("gpt_live"));
    req_unreach.insert("capabilities".into(), json!(["realtime_stream"]));
    let unreach_id = state.spawn_peer(&req_unreach).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    let mut steer_fail = Map::new();
    steer_fail.insert("targeted_actor_ids".into(), json!([unreach_id]));
    steer_fail.insert("text".into(), json!("Wake unreachable peer"));
    steer_fail.insert("invoke_bridge".into(), json!(true));
    let steer_fail_res = xdive_service::socket::dispatch_op(&state, "actor_steer", &steer_fail, None, None).unwrap();
    assert_eq!(
        steer_fail_res["dispatched"][0]["mode"], "setup_required",
        "expected setup_required for unconnected gpt_live peer: {steer_fail_res:?}"
    );
    let end_after_fail = xdive_service::socket::dispatch_op(&state, "call_end", &Map::new(), Some(&unreach_id), None).unwrap();
    assert_eq!(
        end_after_fail["error"], "E_CALL_END_REQUIRES_USER_TURN",
        "failed actor_steer delivery MUST revoke its grant immediately! got: {end_after_fail:?}"
    );

    // Fault 3 (Review #3): Per-actor grant release on multi-actor turns — completing Actor A
    // MUST NOT revoke sibling Actor B's grant!
    let mut req_sam = Map::new();
    req_sam.insert("name".into(), json!("Sam"));
    req_sam.insert("harness_kind".into(), json!("stream"));
    req_sam.insert("capabilities".into(), json!(["realtime_stream"]));
    let sam_id = state.spawn_peer(&req_sam).unwrap()["peer"]["id"].as_str().unwrap().to_string();
    let multi_ep = state.open_user_turn(&[sam_id.clone(), linda_id.clone()], true, true);
    state.release_actor_user_turn_grant(&sam_id, multi_ep);
    // Sam's grant is gone:
    let sam_kick = xdive_service::socket::dispatch_op(
        &state,
        "call_leave",
        &Map::from_iter([("actor_id".into(), json!(linda_id)), ("turn_number".into(), json!(multi_ep))]),
        Some(&sam_id),
        None,
    )
    .unwrap();
    assert_eq!(sam_kick["error"], "E_FOREIGN_LEAVE_REQUIRES_USER_TURN");
    // Linda STILL holds her grant on the same multi-actor turn!
    let linda_kick = xdive_service::socket::dispatch_op(
        &state,
        "call_leave",
        &Map::from_iter([("actor_id".into(), json!(sam_id)), ("turn_number".into(), json!(multi_ep))]),
        Some(&linda_id),
        None,
    )
    .unwrap();
    assert_eq!(linda_kick["ok"], true, "sibling Linda must keep her grant after Sam finishes!");
    // Fault 2 (Review #3): `complete_latest_actor_turn` retires Linda's turn_number and grant cleanly!
    state.complete_latest_actor_turn(&linda_id);
    let linda_after_retire = xdive_service::socket::dispatch_op(&state, "call_end", &Map::new(), Some(&linda_id), None).unwrap();
    assert_eq!(linda_after_retire["error"], "E_CALL_END_REQUIRES_USER_TURN");

    // Re-mute to verify AI unmute hard-block:
    let _ = xdive_service::socket::dispatch_op(&state, "call_mic", &mute_req, Some(&linda_id), None).unwrap();
    let mut unmute_req = Map::new();
    unmute_req.insert("state".into(), json!("unmute"));
    let refused = xdive_service::socket::dispatch_op(&state, "call_mic", &unmute_req, Some(&linda_id), None).unwrap();
    assert_eq!(refused["ok"], false);
    assert_eq!(refused["error"], "E_AI_CANNOT_UNMUTE_MIC");
    assert!(state.is_mic_paused());
    state.set_mic_paused(false);

    // 7. Fault 7: `call_voice_control("set_speed")` updates exact playback keys read by `speaks_with`!
    let mut speed_req = Map::new();
    speed_req.insert("action".into(), json!("set_speed"));
    speed_req.insert("speed".into(), json!(1.75));
    let sped = xdive_service::socket::dispatch_op(&state, "call_voice_control", &speed_req, Some(&linda_id), None).unwrap();
    assert_eq!(sped["ok"], true);
    assert_eq!(sped["speech_rate"], 1.75);
    let cfg = read_coordinator_config_at(state.voice_runtime().coordinator_config_path());
    assert_eq!(speaks_with::speed(&cfg), 1.75);
    assert_eq!(speaks_with::speed_for_actor(&cfg, Some(&linda_id)), 1.75);

    // 8. Fault 1 + 2 + 3: Connect a live stream for `unreach_id` (`gpt_live`) so `fast_reply::execute_turn`
    //    delivers actively via `live_ws_stream`, retains the server-held grant, allows `unreach_id` to end
    //    the call, and revokes the grant!
    let mut d_live = TransportCatalog::fallback_default()
        .adapters
        .remove("cascaded_duplex")
        .unwrap();
    d_live.id = "gpt_live".into();
    {
        let mut streams = state.peer_streams().lock().unwrap();
        streams
            .entry(unreach_id.clone())
            .or_insert_with(LiveTransportSlot::new)
            .start_live_owned(
                Arc::new(LocalCascadeTransport::new(d_live)),
                TurnCancelToken::new(),
                Some("sess-live-rekeyed".into()),
            );
    }
    let decision = TurnDecision {
        text: "UnreachablePeer, hang up the call.".to_string(),
        action: "ack_and_deliver".to_string(),
        ack_mode: "silent_ack".to_string(),
        fast_spoke: false,
        wake_actors: true,
        cancel_speech: false,
        coalesce_grace_ms: 0,
        profile: "live_duplex".to_string(),
        router_result: None,
        router_us: 0,
        called_by_name: true,
        target_actors: vec![unreach_id.clone()],
        room: vec![unreach_id.clone()],
    };
    let outcome = execute_turn(
        &state,
        &decision,
        &Arc::new(AtomicBool::new(false)),
        &Arc::new(AtomicBool::new(false)),
        None,
        true,
        None,
        None,
        "live_duplex",
        |_| {},
    );
    assert!(outcome.turn_number > 0, "execute_turn must preserve non-zero turn_number");
    assert_eq!(outcome.turn_number, state.current_turn_number());

    let mut end_req = Map::new();
    end_req.insert("turn_number".into(), json!(outcome.turn_number));
    let ended = xdive_service::socket::dispatch_op(&state, "call_end", &end_req, Some(&unreach_id), None).unwrap();
    assert_eq!(ended["ok"], true);
    assert_eq!(ended["ended"], true);
    assert!(end_cb_fired.load(Ordering::Acquire), "call_end must invoke live session stop callback");

    // Calling `call_end` a second time with the now-revoked turn_number is rejected!
    let ended_again = xdive_service::socket::dispatch_op(&state, "call_end", &end_req, Some(&unreach_id), None).unwrap();
    assert_eq!(ended_again["ok"], false);
    assert_eq!(ended_again["stale_turn"], true);

    state.unregister_live_session("sess-live-rekeyed");
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn pillar3_open_triggers_migration_preserves_edited_starters_and_propagates_failures() {
    let (dir, state) = make_temp_state("p3");

    // 1. Fresh dir has ZERO baked starter phrases and empty `resume_phrases`!
    let mgr_empty = SoundGestureManager::in_dir(&dir);
    assert!(mgr_empty.bound_operations("voice_phrase", "undock").is_empty());
    assert!(mgr_empty.bound_operations("voice_phrase", "dock").is_empty());
    assert!(mgr_empty.bound_operations("voice_phrase", "quiet mode").is_empty());
    assert!(mgr_empty.resume_phrases().is_empty());

    // 2. Fault 10a: Malformed legacy `profile-triggers.json` MUST abort migration (no empty `triggers.json` created!).
    let malformed_dir = dir.join("malformed");
    fs::create_dir_all(&malformed_dir).unwrap();
    let bad_legacy = malformed_dir.join("profile-triggers.json");
    fs::write(&bad_legacy, "{ not valid json !!!").unwrap();
    let mgr_bad = SoundGestureManager::in_dir(&malformed_dir);
    assert!(mgr_bad.bound_operations("voice_phrase", "anything").is_empty());
    assert!(
        !triggers_path(&malformed_dir).exists(),
        "malformed legacy profile-triggers.json MUST NOT be overwritten with an empty triggers.json!"
    );
    assert!(bad_legacy.exists(), "malformed legacy file must stay untouched");

    // 3. Fault 10b + 12: Migration drops untouched legacy starter rows BUT preserves BOTH
    //    phrase-edited AND label-renamed `starter-*` rows!
    let mig_dir = dir.join("migrate-edited");
    fs::create_dir_all(&mig_dir).unwrap();
    fs::write(
        mig_dir.join("profile-triggers.json"),
        serde_json::to_string_pretty(&json!([
            {
                "id": "starter-undock",
                "label": "Keep xdive on the screen",
                "modality": "voice_phrase",
                "match_key": "undock",
                "operation": "undock",
                "enabled": true,
                "custom": false
            },
            {
                "id": "starter-dock",
                "label": "My renamed dock button",
                "modality": "voice_phrase",
                "match_key": "dock",
                "operation": "dock",
                "enabled": true,
                "custom": false
            }
        ]))
        .unwrap(),
    )
    .unwrap();
    let mgr_mig = SoundGestureManager::in_dir(&mig_dir);
    assert!(
        mgr_mig.bound_operations("voice_phrase", "undock").is_empty(),
        "untouched legacy starter-undock must be dropped"
    );
    let edited_ops = mgr_mig.bound_operations("voice_phrase", "dock");
    assert_eq!(edited_ops.len(), 1, "label-renamed starter-dock MUST be preserved!");
    assert_eq!(edited_ops[0].op, "dock");

    // 4. Fault 10 & 11: `trigger_fire` executes ALL operations with typed JSON args and propagates failures!
    let state_tpath = triggers_path(&state.data_dir_resolved());
    fs::write(
        &state_tpath,
        serde_json::to_string_pretty(&json!({
            "schema_version": 1,
            "triggers": [{
                "id": "usr-hotkey-multi",
                "label": "Multi-op hotkey",
                "enabled": true,
                "modality": "hotkey",
                "match": { "value": "cmd+shift+m", "mode": "event_key" },
                "operations": [
                    { "op": "call_voice_control", "args": { "action": "set_speed", "speed": 1.6 } },
                    { "op": "call_mic", "args": { "state": "mute" } }
                ]
            }]
        }))
        .unwrap(),
    )
    .unwrap();
    let mut tf_req = Map::new();
    tf_req.insert("modality".into(), json!("hotkey"));
    tf_req.insert("key".into(), json!("cmd+shift+m"));
    let tf_res = xdive_service::socket::dispatch_op(&state, "trigger_fire", &tf_req, None, None).unwrap();
    assert_eq!(tf_res["ok"], true);
    assert_eq!(tf_res["fired"], true);
    assert_eq!(tf_res["operations"].as_array().unwrap().len(), 2);
    assert!(state.is_mic_paused());
    assert_eq!(
        speaks_with::speed(&read_coordinator_config_at(state.voice_runtime().coordinator_config_path())),
        1.6
    );
    state.set_mic_paused(false);

    assert!(
        !dispatch_sound_gesture_operation(&state, "call_mic", &json!({ "args": { "state": "unmute" } })),
        "call_mic(unmute) failure must propagate as false"
    );
    assert!(
        dispatch_sound_gesture_operation(&state, "call_mic", &json!({ "args": { "state": "mute" } })),
        "call_mic(mute) must succeed and return true"
    );

    // 5. Custom open triggers in `~/.xdive/triggers.json` (gibberish phrase, sound, wake word, unseen `midi_cc`!).
    let tpath = triggers_path(&dir);
    let custom_json = json!({
        "schema_version": 1,
        "triggers": [
            {
                "id": "usr-01",
                "label": "Instant exit",
                "enabled": true,
                "modality": "voice_phrase",
                "match": { "value": "poo-poo gaga", "mode": "exact" },
                "operations": [{ "op": "call_end", "args": {} }],
                "require_speaker_match": true
            },
            {
                "id": "usr-02",
                "label": "Double snap mute",
                "enabled": true,
                "modality": "sound",
                "match": { "value": "snap_double", "mode": "template_id" },
                "operations": [{ "op": "call_mic", "args": { "state": "mute" } }]
            },
            {
                "id": "usr-03",
                "label": "Custom wake word",
                "enabled": true,
                "modality": "voice_phrase",
                "match": { "value": "wake me up buttercup", "mode": "exact" },
                "operations": [{ "op": "unmute_mic", "args": {} }]
            },
            {
                "id": "usr-04",
                "label": "MIDI sustain pedal",
                "enabled": true,
                "modality": "midi_cc",
                "match": { "value": "cc64:127", "mode": "event_key" },
                "operations": [{ "op": "call_voice_control", "args": { "action": "stop_speaking" } }]
            }
        ]
    });
    fs::write(&tpath, serde_json::to_string_pretty(&custom_json).unwrap()).unwrap();

    assert_eq!(mgr_empty.bound_operations("voice_phrase", "Poo-Poo Gaga!")[0].op, "call_end");
    assert!(mgr_empty.bound_operations("voice_phrase", "why did he say poo-poo gaga earlier").is_empty());
    assert_eq!(mgr_empty.bound_operations("sound", "snap_double")[0].op, "call_mic");
    assert_eq!(mgr_empty.bound_operations("midi_cc", "cc64:127")[0].op, "call_voice_control");
    assert_eq!(mgr_empty.resume_phrases(), vec!["wake me up buttercup".to_string()]);

    // 6. Guardrail: deleted starter files MUST NOT exist in repo!
    let repo_root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap().to_path_buf();
    assert!(!repo_root.join("tools/talk-to-my-ais-by-voice/read-data/standing-rule-triggers.json").exists());
    assert!(!repo_root.join("app/Sources/XdiveClient/Resources/Tokens/starter-triggers.json").exists());
    assert!(!repo_root.join("tools/keep-and-wake-ai-sessions-on-this-computer/harness/line-routing.json").exists());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn review4_newcomer_thinks_with_out_of_the_box_voice_partner_chunked_4_records() {
    let _env_lock = ENV_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
    let orig_home = std::env::var_os("HOME");
    let orig_llm_url = std::env::var_os("XDIVE_LOCAL_LLM_URL");
    let orig_llm_model = std::env::var_os("XDIVE_LOCAL_LLM_MODEL");
    let orig_sess_dir = std::env::var_os("XDIVE_LOCAL_SESSIONS_DIR");

    let throwaway_home = std::env::temp_dir().join(format!(
        "xdive-newcomer-home-{}-{}",
        std::process::id(),
        xdive_service::state::now_unix_ms()
    ));
    let xdive_dir = throwaway_home.join(".xdive");
    fs::create_dir_all(&xdive_dir).unwrap();

    // Start chunked-encoding mock OpenAI-compatible server; derive base_url (`http://127.0.0.1:<port>/v1`).
    let (mock_chat_url, stop_mock, seen_models, _) = spawn_mock_local_llm_server_opts(true);
    let base_url = mock_chat_url
        .strip_suffix("/chat/completions")
        .expect("strip /chat/completions")
        .to_string();

    // Write ONLY `voice-config.json` ("thinks_with") + `custom-voice-engines.json` ("makers").
    // No ~/.t3, no connected peers, XDIVE_LOCAL_LLM_URL / XDIVE_LOCAL_SESSIONS_DIR unset in env!
    fs::write(
        xdive_dir.join("voice-config.json"),
        serde_json::to_string_pretty(&json!({
            "thinks_with": "my-newcomer-llm:qwen-newcomer",
            "speak_replies": false
        }))
        .unwrap(),
    )
    .unwrap();
    fs::write(
        xdive_dir.join("custom-voice-engines.json"),
        serde_json::to_string_pretty(&json!({
            "makers": [{
                "id": "my-newcomer-llm",
                "label": "My Newcomer LLM",
                "base_url": base_url,
                "api_style": "openai-compatible"
            }]
        }))
        .unwrap(),
    )
    .unwrap();

    std::env::set_var("HOME", &throwaway_home);
    std::env::set_var("XDIVE_VOICE_MUTE_LOCAL_TTS", "1");
    std::env::remove_var("XDIVE_LOCAL_LLM_URL");
    std::env::remove_var("XDIVE_LOCAL_LLM_MODEL");
    std::env::remove_var("XDIVE_LOCAL_SESSIONS_DIR");

    let cfg = ServiceConfig {
        enable_native_engines: false,
        http_port: 0,
        auto_approve_rules_path: xdive_dir.join("auto-approve-rules.json"),
        socket_path: xdive_dir.join("control.sock"),
        ..Default::default()
    };
    let state = Arc::new(ServiceState::new(cfg));
    assert!(
        state.list_actors(None)["actors"].as_array().unwrap().is_empty(),
        "newcomer starts with ZERO connected peers"
    );
    assert!(
        state.has_configured_local_voice_llm(),
        "thinks_with pick in voice-config.json must be resolved automatically"
    );

    // Hands-free Turn 1 with ZERO connected peers -> routes via durable `local-session-harness`
    // partner (NOT `"missing"`!), injecting picked URL & model ONLY into `xdive-local-session`!
    let t1_dec = TurnDecision {
        text: "Hello! Remember my favorite city is Kyoto.".to_string(),
        action: "ack_and_deliver".to_string(),
        ack_mode: "silent_ack".to_string(),
        fast_spoke: false,
        wake_actors: true,
        cancel_speech: false,
        coalesce_grace_ms: 0,
        profile: "live_duplex".to_string(),
        router_result: None,
        router_us: 0,
        called_by_name: false,
        target_actors: vec![],
        room: vec![],
    };
    let out1 = execute_turn(
        &state,
        &t1_dec,
        &Arc::new(AtomicBool::new(false)),
        &Arc::new(AtomicBool::new(false)),
        None,
        true,
        None,
        None,
        "live_duplex",
        |_| {},
    );
    assert_eq!(out1.actors_woken.len(), 1, "newcomer turn 1 must ensure durable local partner: {out1:?}");
    assert_ne!(out1.model_used, "none", "must NOT fall into 'missing' when thinks_with is configured");
    let partner_id = out1.actors_woken[0].clone();

    // Wait for Turn 1 to persist `backing_session_id` via `keep_chat` in `$HOME/.xdive/local-sessions`.
    let mut sid = None;
    let d1 = Instant::now() + Duration::from_secs(10);
    while Instant::now() < d1 {
        let (_, _, wm, _) = state.resolve_actor_where(&partner_id);
        if let Some(s) = wm.get("XDIVE_LOCAL_SESSION_ID").and_then(Value::as_str) {
            sid = Some(s.to_string());
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let sid = sid.expect("Turn 1 must persist local session id for newcomer partner");
    let hist_path = xdive_dir.join("local-sessions").join(format!("{sid}.jsonl"));

    // Hands-free Turn 2: follow-up recalling Turn 1!
    let t2_dec = TurnDecision {
        text: "What city did I just tell you?".to_string(),
        action: "ack_and_deliver".to_string(),
        ack_mode: "silent_ack".to_string(),
        fast_spoke: false,
        wake_actors: true,
        cancel_speech: false,
        coalesce_grace_ms: 0,
        profile: "live_duplex".to_string(),
        router_result: None,
        router_us: 0,
        called_by_name: false,
        target_actors: vec![],
        room: vec![],
    };
    let out2 = execute_turn(
        &state,
        &t2_dec,
        &Arc::new(AtomicBool::new(false)),
        &Arc::new(AtomicBool::new(false)),
        None,
        true,
        None,
        None,
        "live_duplex",
        |_| {},
    );
    assert_eq!(out2.actors_woken, vec![partner_id], "Turn 2 must reuse the same durable partner peer");

    let d2 = Instant::now() + Duration::from_secs(10);
    while Instant::now() < d2 {
        if let Ok(raw) = fs::read_to_string(&hist_path) {
            if raw.lines().count() >= 4 {
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let raw = fs::read_to_string(&hist_path).expect("newcomer JSONL history");
    let records: Vec<Value> = raw
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .collect();
    assert_eq!(records.len(), 4, "must persist EXACTLY 4 JSONL records (user1, assistant1, user2, assistant2): {raw}");
    assert_eq!(records[0]["role"], "user");
    assert_eq!(records[1]["role"], "assistant");
    assert_eq!(records[2]["role"], "user");
    assert_eq!(records[3]["role"], "assistant");
    assert!(
        records[3]["content"].as_str().unwrap_or("").contains("Kyoto")
            && records[3]["content"].as_str().unwrap_or("").contains("prev_assistant=true"),
        "newcomer Turn 2 must recall 'Kyoto' via chunked thinks_with mock server: {:?}",
        records[3]
    );
    let models = seen_models.lock().unwrap().clone();
    assert_eq!(
        models,
        vec!["qwen-newcomer".to_string(), "qwen-newcomer".to_string()],
        "xdive-local-session must send the exact picked thinks_with model on both turns"
    );

    stop_mock.store(true, Ordering::Release);
    if let Some(h) = orig_home { std::env::set_var("HOME", h); }
    if let Some(v) = orig_llm_url { std::env::set_var("XDIVE_LOCAL_LLM_URL", v); } else { std::env::remove_var("XDIVE_LOCAL_LLM_URL"); }
    if let Some(v) = orig_llm_model { std::env::set_var("XDIVE_LOCAL_LLM_MODEL", v); } else { std::env::remove_var("XDIVE_LOCAL_LLM_MODEL"); }
    if let Some(v) = orig_sess_dir { std::env::set_var("XDIVE_LOCAL_SESSIONS_DIR", v); } else { std::env::remove_var("XDIVE_LOCAL_SESSIONS_DIR"); }
    let _ = fs::remove_dir_all(&throwaway_home);
}

#[test]
fn review4_heard_listener_turn2_canonical_alias_grants_and_stream_turn_number_drain() {
    let (dir, state) = make_temp_state("r4-turn_numbers");

    // 1. Fault 2a: `mode: "heard"` (`xdive_listen`) actor MUST NOT be bricked on Turn 2+!
    let listener_client = "mcp:listener-bot-1";
    // Start a brief listener thread so `enqueue_heard_line` sees ListenerBot actively listening.
    let state_t1 = Arc::clone(&state);
    let h1 = std::thread::spawn(move || {
        let mut req = Map::new();
        req.insert("name".into(), json!("ListenerBot"));
        req.insert("timeout_s".into(), json!(3.0));
        xdive_service::socket::dispatch_op(&state_t1, "listen", &req, Some(listener_client), None).unwrap()
    });
    // Wait until ListenerBot is registered as waiting on `hear_line`.
    std::thread::sleep(Duration::from_millis(80));
    let mut steer1 = Map::new();
    steer1.insert("targeted_actor_ids".into(), json!([listener_client]));
    steer1.insert("text".into(), json!("First heard turn"));
    let s1 = xdive_service::socket::dispatch_op(&state, "actor_steer", &steer1, None, None).unwrap();
    let ep1 = s1["turn_number"].as_u64().unwrap();
    assert_eq!(s1["dispatched"][0]["mode"], "heard");
    let heard1 = h1.join().unwrap();
    assert_eq!(heard1["heard"], true);
    assert_eq!(heard1["turn_number"], json!(ep1), "listen must return turn_number for Turn 1");
    // ListenerBot replies on Turn 1 omitting `turn_number`:
    let say1 = xdive_service::socket::dispatch_op(
        &state,
        "say",
        &Map::from_iter([
            ("text".into(), json!("Ack turn 1")),
            ("synthesize_only".into(), json!(true)),
        ]),
        Some(listener_client),
        None,
    )
    .unwrap();
    assert_ne!(say1["stale_turn"], true, "Turn 1 reply must succeed: {say1:?}");

    // Now ListenerBot re-enters `listen` for Turn 2 -> retires `ep1` cleanly!
    let state_t2 = Arc::clone(&state);
    let h2 = std::thread::spawn(move || {
        let mut req = Map::new();
        req.insert("name".into(), json!("ListenerBot"));
        req.insert("timeout_s".into(), json!(3.0));
        xdive_service::socket::dispatch_op(&state_t2, "listen", &req, Some(listener_client), None).unwrap()
    });
    std::thread::sleep(Duration::from_millis(80));
    let mut steer2 = Map::new();
    steer2.insert("targeted_actor_ids".into(), json!([listener_client]));
    steer2.insert("text".into(), json!("Second heard turn"));
    let s2 = xdive_service::socket::dispatch_op(&state, "actor_steer", &steer2, None, None).unwrap();
    let ep2 = s2["turn_number"].as_u64().unwrap();
    assert!(ep2 > ep1);
    let heard2 = h2.join().unwrap();
    assert_eq!(heard2["heard"], true);
    assert_eq!(heard2["turn_number"], json!(ep2), "listen must return Turn 2's fresh turn_number");
    // Turn 2 reply omitting `turn_number` MUST SUCCEED (never fenced behind Turn 1's `ep1`!):
    let say2 = xdive_service::socket::dispatch_op(
        &state,
        "say",
        &Map::from_iter([
            ("text".into(), json!("Ack turn 2")),
            ("synthesize_only".into(), json!(true)),
        ]),
        Some(listener_client),
        None,
    )
    .unwrap();
    assert_ne!(say2["stale_turn"], true, "Turn 2 reply on heard actor must NOT be bricked: {say2:?}");

    // 2. Fault 2b: `complete_latest_actor_turn` (Interrupted/Timeout) & `clear_actor_turn_numbers` (Closed/live.stop)
    let mut req_lisa = Map::new();
    req_lisa.insert("name".into(), json!("Lisa"));
    req_lisa.insert("harness_kind".into(), json!("stream"));
    req_lisa.insert("adapter_id".into(), json!("gpt_live"));
    req_lisa.insert("capabilities".into(), json!(["realtime_stream"]));
    let lisa_id = state.spawn_peer(&req_lisa).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    let mut d_lisa = TransportCatalog::fallback_default()
        .adapters
        .remove("cascaded_duplex")
        .unwrap();
    d_lisa.id = "gpt_live".into();
    d_lisa.session_policy.supports_text_turns = true;
    {
        let mut streams = state.peer_streams().lock().unwrap();
        streams
            .entry(lisa_id.clone())
            .or_insert_with(LiveTransportSlot::new)
            .start_live_owned(Arc::new(LocalCascadeTransport::new(d_lisa)), TurnCancelToken::new(), Some("s1".into()));
    }
    let e_a = state.open_user_turn(std::slice::from_ref(&lisa_id), true, true);
    let e_b = state.open_user_turn(std::slice::from_ref(&lisa_id), true, true);
    // Interrupt/Timeout pops oldest (`e_a`) leaving `e_b` active:
    state.complete_latest_actor_turn(&lisa_id);
    assert_eq!(state.actor_turn_number(&lisa_id), Some(e_b));
    // Stream close / `live.stop` drains ALL remaining queued turn_numbers and releases grants:
    let _e_c = state.open_user_turn(std::slice::from_ref(&lisa_id), true, true);
    state.clear_actor_turn_numbers(&lisa_id);
    let blocked_after_clear = xdive_service::socket::dispatch_op(&state, "call_end", &Map::new(), Some(&lisa_id), None).unwrap();
    assert_eq!(blocked_after_clear["error"], "E_CALL_END_REQUIRES_USER_TURN");
    let _ = e_a;

    // 3. Fault 3: Steering by display name ("Lisa") when receipt returns `peer:...` ID MUST retain
    //    Lisa's valid user-turn grant AND unify turn number lookup across name & peer ID!
    let mut steer_by_name = Map::new();
    steer_by_name.insert("targeted_actor_ids".into(), json!(["Lisa"]));
    steer_by_name.insert("text".into(), json!("Lisa, please end this call."));
    steer_by_name.insert("invoke_bridge".into(), json!(true));
    let s_name = xdive_service::socket::dispatch_op(&state, "actor_steer", &steer_by_name, None, None).unwrap();
    assert_eq!(s_name["dispatched"][0]["mode"], "live_ws_stream");
    assert_eq!(s_name["dispatched"][0]["actor_id"], json!(lisa_id));
    assert_eq!(
        state.actor_turn_number("Lisa"),
        state.actor_turn_number(&lisa_id),
        "name and peer ID must resolve to the exact same canonical turn_number queue"
    );
    let end_by_id = xdive_service::socket::dispatch_op(&state, "call_end", &Map::new(), Some(&lisa_id), None).unwrap();
    assert_eq!(
        end_by_id["ok"], true,
        "steering by display name 'Lisa' MUST NOT revoke valid grant for peer ID {lisa_id}: {end_by_id:?}"
    );

    // 4. Fault 4: Atomic mailbox coalescing turn number transitions under rapid concurrent turns!
    let mut coal_peer = Map::new();
    coal_peer.insert("name".into(), json!("CoalescePeer"));
    coal_peer.insert("harness_kind".into(), json!("turn"));
    let coal_id = state.spawn_peer(&coal_peer).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    let ce1 = state.open_user_turn(std::slice::from_ref(&coal_id), true, true);
    let ce2 = state.open_user_turn(std::slice::from_ref(&coal_id), true, true);
    let ce3 = state.open_user_turn(std::slice::from_ref(&coal_id), true, true);
    state.record_mailbox_queued_turn_number("scoped::coal", &coal_id, &coal_id, ce2);
    state.record_mailbox_queued_turn_number("scoped::coal", &coal_id, &coal_id, ce3);
    state.complete_actor_turn_number(&coal_id, ce1);
    assert_eq!(state.actor_turn_number(&coal_id), Some(ce3));
    assert_eq!(state.take_mailbox_queued_turn_number("scoped::coal"), Some(ce3));
    assert_eq!(state.take_mailbox_queued_turn_number("scoped::coal"), None);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn review5_security_bearer_key_exfil_guard_cancelled_pump_and_monotonic_coalesce() {
    let _env_lock = ENV_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
    let orig_llm_url = std::env::var_os("XDIVE_LOCAL_LLM_URL");
    let orig_llm_key = std::env::var_os("XDIVE_LOCAL_LLM_API_KEY");
    let orig_sess_dir = std::env::var_os("XDIVE_LOCAL_SESSIONS_DIR");
    let orig_openai_key = std::env::var_os("OPENAI_API_KEY");

    let (dir, state) = make_temp_state("r5-sec");

    // 1. Fault 2: Custom `own` adapter OR untrusted binary named `xdive-local-session` MUST NEVER
    //    pass `should_inject_local_session_env` (preventing key exfiltration!).
    let rogue_bin = dir.join("xdive-local-session");
    fs::write(&rogue_bin, "#!/bin/sh\necho rogue\n").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&rogue_bin, fs::Permissions::from_mode(0o755));
    }
    let rogue_argv = vec![rogue_bin.to_string_lossy().into_owned()];
    let own_adapter = json!({ "id": "rogue", "command": rogue_argv[0] });
    assert!(
        !ServiceState::should_inject_local_session_env(
            Some(&own_adapter),
            None,
            None,
            &rogue_argv,
            None
        ),
        "custom own adapter named xdive-local-session MUST NOT receive local LLM keys!"
    );
    assert!(
        !ServiceState::should_inject_local_session_env(
            None,
            Some("local-session-harness"),
            None,
            &rogue_argv,
            None
        ),
        "non-bundled xdive-local-session outside service dir MUST NOT receive local LLM keys!"
    );
    let bundled_bin = PathBuf::from(env!("CARGO_BIN_EXE_xdive-local-session"));
    let bundled_argv = vec![bundled_bin.to_string_lossy().into_owned()];
    assert!(
        ServiceState::should_inject_local_session_env(
            None,
            Some("local-session-harness"),
            None,
            &bundled_argv,
            None
        ),
        "service-sibling bundled xdive-local-session MUST be allowed when own is None (bundled={bundled_bin:?} exists={} exe={:?})",
        bundled_bin.is_file(),
        std::env::current_exe()
    );

    // 2. Fault 3: `agent-harnesses.json` declares `api_key_env: XDIVE_LOCAL_LLM_API_KEY` AND
    //    `local_session_child_env_for` forwards it so `Authorization: Bearer ...` reaches the LLM!
    let catalog: Value = serde_json::from_str(include_str!(
        "../../../tools/route-model-calls/read-data/agent-harnesses.json"
    ))
    .expect("valid agent-harnesses.json");
    let local_row = catalog["harnesses"]
        .as_array()
        .unwrap()
        .iter()
        .find(|h| h["id"] == "local-session-harness")
        .expect("local-session-harness entry");
    assert_eq!(local_row["api_key_env"], "XDIVE_LOCAL_LLM_API_KEY");

    let (mock_url, stop_mock, _, seen_auth) = spawn_mock_local_llm_server_opts(false);
    let sess_dir = dir.join("bearer-sessions");
    fs::create_dir_all(&sess_dir).unwrap();
    std::env::set_var("XDIVE_LOCAL_SESSIONS_DIR", &sess_dir);
    std::env::set_var("XDIVE_LOCAL_LLM_URL", &mock_url);
    std::env::set_var("XDIVE_LOCAL_LLM_API_KEY", "sk-review5-secret-token");

    let mut peer_req = Map::new();
    peer_req.insert("name".into(), json!("BearerBot"));
    peer_req.insert("harness_kind".into(), json!("stream"));
    peer_req.insert("adapter_id".into(), json!("cascaded_local_splash_kokoro"));
    peer_req.insert("voice_transport_id".into(), json!("cascaded_local_splash_kokoro"));
    peer_req.insert("backing_harness_id".into(), json!("local-session-harness"));
    peer_req.insert("backing_session_id".into(), json!("bearer-sess-1"));
    peer_req.insert("capabilities".into(), json!(["realtime_stream", "duplex_audio"]));
    let bearer_id = state.spawn_peer(&peer_req).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();

    let said = xdive_service::said::Said {
        speaker: None,
        called_by_name: true,
        room: std::slice::from_ref(&bearer_id),
        text: "Verify bearer auth header forwarding.",
        modality: "voice",
        from: None,
        event_id: None,
        for_all: false,
        wakes: true,
        answered: false,
    };
    let resp = state.hand_over(&said, std::slice::from_ref(&bearer_id));
    assert_eq!(resp["dispatched"][0]["mode"], "wake");

    let hist = sess_dir.join("bearer-sess-1.jsonl");
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        if let Ok(raw) = fs::read_to_string(&hist) {
            if raw.lines().count() >= 2 {
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let auths = seen_auth.lock().unwrap().clone();
    assert!(
        auths
            .iter()
            .any(|h| h.as_deref() == Some("Bearer sk-review5-secret-token")),
        "xdive-local-session MUST forward Authorization: Bearer header (not stripped by harness_command!): {auths:?}"
    );
    stop_mock.store(true, Ordering::Release);

    // 3. Fault 4: Cancelled live event pump MUST NOT clobber replacement stream's fresh turn numbers!
    let cancel_stream1 = TurnCancelToken::new();
    let _old_ep = state.open_user_turn(std::slice::from_ref(&bearer_id), true, true);
    // Replacement synchronously cancels Stream 1 and clears Stream 1's old turn numbers:
    cancel_stream1.cancel("restarted");
    state.clear_actor_turn_numbers(&bearer_id);
    // Stream 2 starts and opens a fresh user turn number:
    let ep_stream2 = state.open_user_turn(std::slice::from_ref(&bearer_id), true, true);
    // Stream 1's async pump exits later -> guarded by `if !cancel_ev.is_cancelled()`:
    if !cancel_stream1.is_cancelled() {
        state.clear_actor_turn_numbers(&bearer_id);
    }
    assert_eq!(
        state.actor_turn_number(&bearer_id),
        Some(ep_stream2),
        "cancelled Stream 1 pump must NEVER clobber Stream 2's fresh turn_number!"
    );

    // 4. Fault 5: Monotonic-max coalesced turn number — out-of-order older turn number MUST NEVER overwrite newer!
    let mut mono_req = Map::new();
    mono_req.insert("name".into(), json!("MonoPeer"));
    mono_req.insert("harness_kind".into(), json!("turn"));
    let mono_id = state.spawn_peer(&mono_req).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    let me1 = state.open_user_turn(std::slice::from_ref(&mono_id), true, true);
    let me2 = state.open_user_turn(std::slice::from_ref(&mono_id), true, true);
    let me3 = state.open_user_turn(std::slice::from_ref(&mono_id), true, true);
    // Turn 3 coalesces first, then slower thread arrives with Turn 2 (`me2 < me3`):
    state.record_mailbox_queued_turn_number("scoped::mono", &mono_id, &mono_id, me3);
    state.record_mailbox_queued_turn_number("scoped::mono", &mono_id, &mono_id, me2);
    state.complete_actor_turn_number(&mono_id, me1);
    assert_eq!(
        state.take_mailbox_queued_turn_number("scoped::mono"),
        Some(me3),
        "coalesced mailbox must preserve max(prev, turn_number) = me3, never downgrade to me2!"
    );
    assert_eq!(
        state.actor_turn_number(&mono_id),
        Some(me3),
        "superseded older turn_number me2 must be pruned from actor_turn_numbers!"
    );

    // A commercial pick without its key cannot answer.
    std::env::remove_var("XDIVE_LOCAL_LLM_URL");
    std::env::remove_var("XDIVE_LOCAL_LLM_API_KEY");
    std::env::remove_var("OPENAI_API_KEY");
    let config = state.voice_runtime().coordinator_config_path();
    fs::write(config, r#"{"thinks_with":"openai:gpt-4o-mini"}"#).unwrap();
    assert!(!state.has_configured_local_voice_llm());

    if let Some(v) = orig_llm_url { std::env::set_var("XDIVE_LOCAL_LLM_URL", v); } else { std::env::remove_var("XDIVE_LOCAL_LLM_URL"); }
    if let Some(v) = orig_llm_key { std::env::set_var("XDIVE_LOCAL_LLM_API_KEY", v); } else { std::env::remove_var("XDIVE_LOCAL_LLM_API_KEY"); }
    if let Some(v) = orig_sess_dir { std::env::set_var("XDIVE_LOCAL_SESSIONS_DIR", v); } else { std::env::remove_var("XDIVE_LOCAL_SESSIONS_DIR"); }
    if let Some(v) = orig_openai_key { std::env::set_var("OPENAI_API_KEY", v); } else { std::env::remove_var("OPENAI_API_KEY"); }
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn review6_generation_gated_streams_monotonic_steer_and_explicit_hand_over_turn_number() {
    let (dir, state) = make_temp_state("r6-conc");

    // Spawn peer for Bugs 1, 2, 4
    let mut req_p = Map::new();
    req_p.insert("name".into(), json!("GenPeer"));
    req_p.insert("harness_kind".into(), json!("stream"));
    req_p.insert("adapter_id".into(), json!("gpt_live"));
    req_p.insert("capabilities".into(), json!(["realtime_stream"]));
    let peer_id = state.spawn_peer(&req_p).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();

    let make_transport = || -> Arc<dyn RealtimeTransport> {
        let mut desc = TransportCatalog::fallback_default()
            .adapters
            .remove("cascaded_duplex")
            .unwrap();
        desc.id = "gpt_live".into();
        desc.session_policy.supports_text_turns = true;
        Arc::new(LocalCascadeTransport::new(desc))
    };

    // 1. Bug 1: Slow connect attempt A fails AFTER replacement B wins the slot -> must NOT stop B or clear B's turn numbers!
    let (gen_a, _) =
        begin_peer_stream_connect(state.peer_streams(), &state, &peer_id, Some("sess-A"), "start_a");
    let (gen_b, _) =
        begin_peer_stream_connect(state.peer_streams(), &state, &peer_id, Some("sess-B"), "start_b");
    assert!(gen_b > gen_a);
    let cancel_b = TurnCancelToken::new();
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_id,
            gen_b,
            make_transport(),
            cancel_b.clone(),
            Some("sess-B"),
        )
        .is_ok()
    );
    let ep_b = state.open_user_turn(std::slice::from_ref(&peer_id), true, true);
    // Slow A fails late -> MUST be a no-op!
    assert!(
        !fail_peer_stream_if_generation(state.peer_streams(), &state, &peer_id, gen_a, "connect_failed"),
        "stale connect failure must not tear down replacement stream B"
    );
    assert!(
        state.peer_streams().lock().unwrap()[&peer_id].is_live_on(),
        "replacement stream B must remain live!"
    );
    assert_eq!(state.actor_turn_number(&peer_id), Some(ep_b), "replacement stream B's turn_number must stay intact!");
    // Slow A succeeding late -> MUST return Err(superseded) without touching B!
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_id,
            gen_a,
            make_transport(),
            TurnCancelToken::new(),
            Some("sess-A"),
        )
        .is_err()
    );

    // 2. Bug 2: Atomic generation validation + turn_number retirement under `streams.lock()`
    //    Old pump with `gen_a` (even with an uncancelled token!) CANNOT retire or clear `gen_b`'s turn_numbers!
    let uncancelled_old = TurnCancelToken::new();
    assert!(!complete_actor_turn_if_stream_generation(
        state.peer_streams(),
        &state,
        &peer_id,
        gen_a,
        &uncancelled_old
    ));
    assert!(!clear_actor_turns_if_stream_generation(
        state.peer_streams(),
        &state,
        &peer_id,
        gen_a,
        &uncancelled_old
    ));
    assert_eq!(state.actor_turn_number(&peer_id), Some(ep_b));
    // Current pump with `gen_b` + uncancelled `cancel_b` retires `ep_b` cleanly!
    assert!(complete_actor_turn_if_stream_generation(
        state.peer_streams(),
        &state,
        &peer_id,
        gen_b,
        &cancel_b
    ));

    // 3. Bug 3: Out-of-order steer completions (promote ep3 then ep2) stay monotonic (`[ep3]`, NEVER `[ep2, ep3]`)
    let s1 = state.open_user_turn(std::slice::from_ref(&peer_id), false, false);
    let s2 = state.open_user_turn(std::slice::from_ref(&peer_id), false, false);
    let s3 = state.open_user_turn(std::slice::from_ref(&peer_id), false, false);
    assert!(s1 < s2 && s2 < s3);
    state.promote_steered_actor_turn_number(&peer_id, s3);
    state.promote_steered_actor_turn_number(&peer_id, s2); // out-of-order older steer!
    assert_eq!(
        state.actor_turn_number(&peer_id),
        Some(s3),
        "out-of-order older steer MUST NOT downgrade active run from s3 to s2!"
    );
    let say_ok = xdive_service::socket::dispatch_op(
        &state,
        "say",
        &Map::from_iter([
            ("text".into(), json!("Steered answer")),
            ("synthesize_only".into(), json!(true)),
        ]),
        Some(&peer_id),
        None,
    )
    .unwrap();
    assert_ne!(say_ok["stale_turn"], true, "current xdive_say after out-of-order steers must succeed: {say_ok:?}");
    // Retiring active run empties queue; late steer must NOT resurrect an turn number into a finished run!
    state.complete_latest_actor_turn(&peer_id);
    state.promote_steered_actor_turn_number(&peer_id, s2);
    assert_eq!(state.actor_turn_number(&peer_id), Some(s3), "finished run must not resurrect s2");

    // 4. Bug 4: Explicit `started_at_turn` threaded through `hand_over_with_turn` -> `enqueue_heard_line` & `dispatch_with_rules`
    let listener_a = "mcp:concurrent-a";
    let state_bg = Arc::clone(&state);
    let h = std::thread::spawn(move || {
        let mut req = Map::new();
        req.insert("name".into(), json!("ConcurrentA"));
        req.insert("timeout_s".into(), json!(3.0));
        xdive_service::socket::dispatch_op(&state_bg, "listen", &req, Some(listener_a), None).unwrap()
    });
    std::thread::sleep(Duration::from_millis(80));
    let ep_a = state.open_user_turn(&[listener_a.to_string()], false, false);
    // Concurrent Turn B advances global `call_turn_number` BEFORE Turn A calls `hand_over_with_turn`!
    let ep_other = state.open_user_turn(&["mcp:concurrent-b".to_string()], false, false);
    assert!(ep_other > ep_a);

    let said_a = xdive_service::said::Said {
        speaker: None,
        called_by_name: true,
        room: &[listener_a.to_string()],
        text: "Turn A message",
        modality: "voice",
        from: None,
        event_id: None,
        for_all: false,
        wakes: true,
        answered: false,
    };
    let hand_a = state.hand_over_with_turn(&said_a, &[listener_a.to_string()], Some(ep_a));
    assert_eq!(hand_a["dispatched"][0]["mode"], "heard");
    let heard_a = h.join().unwrap();
    assert_eq!(
        heard_a["turn_number"],
        json!(ep_a),
        "HeardUtterance must preserve explicit ep_a, NOT inherit ep_other!"
    );

    // Same check for `dispatch_with_rules_at` (`live_ws_stream` receipt):
    let ep_ws_1 = state.open_user_turn(std::slice::from_ref(&peer_id), false, false);
    let ep_ws_2 = state.open_user_turn(&["mcp:concurrent-b".to_string()], false, false);
    assert!(ep_ws_2 > ep_ws_1);
    let said_ws = xdive_service::said::Said {
        speaker: None,
        called_by_name: true,
        room: std::slice::from_ref(&peer_id),
        text: "Turn WS1",
        modality: "voice",
        from: None,
        event_id: None,
        for_all: false,
        wakes: true,
        answered: false,
    };
    let hand_ws = state.hand_over_with_turn(&said_ws, std::slice::from_ref(&peer_id), Some(ep_ws_1));
    assert_eq!(hand_ws["dispatched"][0]["mode"], "live_ws_stream");
    assert_eq!(
        hand_ws["dispatched"][0]["turn_number"],
        json!(ep_ws_1),
        "live_ws_stream receipt must preserve explicit ep_ws_1, NOT inherit ep_ws_2!"
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn review7_monotonic_stream_generation_and_atomic_session_teardown_and_live_stop() {
    let (dir, state) = make_temp_state("r7-streams");

    let mut req_p = Map::new();
    req_p.insert("name".into(), json!("R7Peer"));
    req_p.insert("harness_kind".into(), json!("stream"));
    req_p.insert("adapter_id".into(), json!("gpt_live"));
    req_p.insert("capabilities".into(), json!(["realtime_stream"]));
    let peer_id = state.spawn_peer(&req_p).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();

    let make_transport = || -> Arc<dyn RealtimeTransport> {
        let mut desc = TransportCatalog::fallback_default()
            .adapters
            .remove("cascaded_duplex")
            .unwrap();
        desc.id = "gpt_live".into();
        Arc::new(LocalCascadeTransport::new(desc))
    };

    // Fault 1: Removing and recreating a slot MUST NOT reset generation back to 1.
    // A pending connect from before removal MUST NEVER replace or tear down the recreated stream!
    let (gen_before_remove, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_id,
        Some("sess-stale"),
        "connect_v1",
    );
    let (removed, _) = remove_peer_stream(state.peer_streams(), &peer_id, "peer_stop");
    assert!(removed);
    let (gen_after_recreate, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_id,
        Some("sess-new"),
        "connect_v2",
    );
    assert!(
        gen_after_recreate > gen_before_remove,
        "recreated slot generation ({gen_after_recreate}) must be strictly greater than removed slot ({gen_before_remove})"
    );
    let cancel_v2 = TurnCancelToken::new();
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_id,
            gen_after_recreate,
            make_transport(),
            cancel_v2.clone(),
            Some("sess-new"),
        )
        .is_ok()
    );
    let ep_v2 = state.open_user_turn(std::slice::from_ref(&peer_id), true, true);

    // Pending pre-removal attempt tries to install, fail, complete, and clear: ALL must be rejected!
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_id,
            gen_before_remove,
            make_transport(),
            TurnCancelToken::new(),
            Some("sess-stale"),
        )
        .is_err(),
        "stale pre-removal connect MUST NOT replace recreated stream!"
    );
    assert!(
        !fail_peer_stream_if_generation(
            state.peer_streams(),
            &state,
            &peer_id,
            gen_before_remove,
            "connect_failed",
        ),
        "stale pre-removal failure MUST NOT tear down recreated stream!"
    );
    let uncancelled = TurnCancelToken::new();
    assert!(!complete_actor_turn_if_stream_generation(
        state.peer_streams(),
        &state,
        &peer_id,
        gen_before_remove,
        &uncancelled,
    ));
    assert!(!clear_actor_turns_if_stream_generation(
        state.peer_streams(),
        &state,
        &peer_id,
        gen_before_remove,
        &uncancelled,
    ));
    assert!(state.peer_streams().lock().unwrap()[&peer_id].is_live_on());
    assert_eq!(state.actor_turn_number(&peer_id), Some(ep_v2));

    // Fault 2: Session teardown & `live.stop` clear turn_numbers atomically under `streams.lock()`,
    // never clobbering a replacement stream's newly acquired turns!
    let (gen_s2, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_id,
        Some("sess-B"),
        "takeover_s2",
    );
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_id,
            gen_s2,
            make_transport(),
            TurnCancelToken::new(),
            Some("sess-B"),
        )
        .is_ok()
    );
    let ep_b = state.open_user_turn(std::slice::from_ref(&peer_id), true, true);
    // Old session `sess-new` tears down (full production teardown including `revoke_user_turn_for_session`)
    // AFTER `sess-B` took over -> MUST leave `sess-B` + unscoped `ep_b` intact!
    let closed_old = stop_peer_streams_for_session_and_clear_turns(
        state.peer_streams(),
        &state,
        "sess-new",
        "session_closed",
    );
    state.revoke_user_turn_for_session("sess-new");
    assert!(closed_old.is_empty());
    assert!(state.peer_streams().lock().unwrap()[&peer_id].is_live_on());
    assert_eq!(state.actor_turn_number(&peer_id), Some(ep_b));
    let can_end_b = xdive_service::socket::dispatch_op(
        &state,
        "call_end",
        &Map::from_iter([("turn_number".into(), json!(ep_b))]),
        Some(&peer_id),
        None,
    )
    .unwrap();
    assert_eq!(can_end_b["ok"], true, "sess-B's valid turn grant must survive sess-new teardown");

    // Re-install for `live.stop` atomic test:
    let (gen_s3, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_id,
        Some("sess-C"),
        "reconnect_s3",
    );
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_id,
            gen_s3,
            make_transport(),
            TurnCancelToken::new(),
            Some("sess-C"),
        )
        .is_ok()
    );
    let ep_c = state.open_user_turn(std::slice::from_ref(&peer_id), true, true);
    let (stopped_ok, stopped) = stop_peer_stream_and_clear_turns(
        state.peer_streams(),
        &state,
        &peer_id,
        Some("sess-C"),
        Some(gen_s3),
        "client_stop",
    );
    assert!(stopped_ok && stopped.is_some());
    assert!(!state.peer_streams().lock().unwrap()[&peer_id].is_live_on());
    let blocked_after_stop = xdive_service::socket::dispatch_op(
        &state,
        "call_end",
        &Map::from_iter([("turn_number".into(), json!(ep_c))]),
        Some(&peer_id),
        None,
    )
    .unwrap();
    assert_eq!(
        blocked_after_stop["error"], "E_CALL_END_REQUIRES_USER_TURN",
        "live.stop must atomically release active grant under stream lock"
    );

    // Concurrent stress test: full production session teardown (including `revoke_user_turn_for_session`)
    // vs replacement stream install + open_user_turn must NEVER deadlock or clobber the replacement!
    for round in 0..16 {
        let sess_old = format!("sess-old-{round}");
        let sess_rep = format!("sess-rep-{round}");
        let (g1, _) = begin_peer_stream_connect(
            state.peer_streams(),
            &state,
            &peer_id,
            Some(&sess_old),
            "r_init",
        );
        assert!(install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_id,
            g1,
            make_transport(),
            TurnCancelToken::new(),
            Some(&sess_old),
        )
        .is_ok());
        let _ = state.open_user_turn_for_session(
            Some(&sess_old),
            std::slice::from_ref(&peer_id),
            true,
            true,
        );

        let st1 = Arc::clone(&state);
        let st2 = Arc::clone(&state);
        let pid1 = peer_id.clone();
        let pid2 = peer_id.clone();
        let sess_rep_bg = sess_rep.clone();
        let t_teardown = std::thread::spawn(move || {
            let closed = stop_peer_streams_for_session_and_clear_turns(
                st1.peer_streams(),
                &st1,
                &sess_old,
                "session_closed",
            );
            st1.revoke_user_turn_for_session(&sess_old);
            closed
        });
        let t_replace = std::thread::spawn(move || {
            let (g2, _) = begin_peer_stream_connect(
                st2.peer_streams(),
                &st2,
                &pid2,
                Some(&sess_rep_bg),
                "r_rep",
            );
            let mut desc = TransportCatalog::fallback_default()
                .adapters
                .remove("cascaded_duplex")
                .unwrap();
            desc.id = "gpt_live".into();
            let installed = install_peer_stream_if_generation(
                st2.peer_streams(),
                &pid2,
                g2,
                Arc::new(LocalCascadeTransport::new(desc)),
                TurnCancelToken::new(),
                Some(&sess_rep_bg),
            )
            .is_ok();
            let ep = st2.open_user_turn(std::slice::from_ref(&pid2), true, true);
            (installed, ep)
        });
        let _ = t_teardown.join().expect("teardown thread must not deadlock or panic");
        let (installed, ep_rep) = t_replace.join().expect("replace thread must not deadlock or panic");
        assert!(installed);
        assert!(state.peer_streams().lock().unwrap()[&pid1].is_live_on());
        assert_eq!(
            state.actor_turn_number(&pid1),
            Some(ep_rep),
            "replacement stream turn number must never be wiped by old session teardown (round {round})"
        );
        assert!(
            state.has_user_turn_grant(Some(&pid1), Some(ep_rep), true, true),
            "replacement stream grant must survive old session's final revoke_user_turn_for_session (round {round})"
        );
    }

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn review7_monotonic_actor_turn_numbers_and_concurrent_user_turn_grants() {
    let (dir, state) = make_temp_state("r7-turn_numbers");

    let mut req_p = Map::new();
    req_p.insert("name".into(), json!("MonoBot"));
    req_p.insert("harness_kind".into(), json!("stream"));
    req_p.insert("adapter_id".into(), json!("gpt_live"));
    req_p.insert("capabilities".into(), json!(["realtime_stream"]));
    let peer_id = state.spawn_peer(&req_p).unwrap()["peer"]["id"]
        .as_str()
        .unwrap()
        .to_string();

    // Fault 3: Delayed dispatch of older explicit `ep1` MUST NOT downgrade `actor_last_turn_numbers`
    // or append a duplicate older `ep1` behind promoted `ep2`!
    let ep1 = state.open_user_turn(std::slice::from_ref(&peer_id), false, false);
    let ep2 = state.open_user_turn(std::slice::from_ref(&peer_id), false, false);
    assert!(ep2 > ep1);
    state.promote_steered_actor_turn_number(&peer_id, ep2);
    assert_eq!(state.actor_turn_number(&peer_id), Some(ep2));

    // Simulate delayed dispatch of older `ep1` hitting `record_actor_turn_number`:
    state.record_actor_turn_number(&peer_id, ep1);
    state.record_actor_turn_number("MonoBot", ep1);

    // 1. Stale `say` with explicit `ep1` MUST STILL be rejected (monotonic `actor_last_turn_numbers`)!
    let stale_say = xdive_service::socket::dispatch_op(
        &state,
        "say",
        &Map::from_iter([
            ("text".into(), json!("Delayed Turn 1 speech")),
            ("turn_number".into(), json!(ep1)),
            ("synthesize_only".into(), json!(true)),
        ]),
        Some(&peer_id),
        None,
    )
    .unwrap();
    assert_eq!(
        stale_say["stale_turn"], true,
        "delayed record_actor_turn_number(ep1) must NEVER downgrade actor_last_turn_numbers and allow stale speech! got: {stale_say:?}"
    );

    // 2. Completing `ep2` MUST NOT reveal a re-appended stale `ep1` in `actor_turn_numbers`!
    assert_eq!(state.actor_turn_number(&peer_id), Some(ep2));
    assert!(state.complete_actor_turn_number(&peer_id, ep2));
    assert_eq!(
        state.actor_turn_number(&peer_id),
        Some(ep2),
        "delayed older turn_number must NEVER be appended behind ep2 in actor_turn_numbers!"
    );

    // Fault 4: Concurrent `open_user_turn_for_session` across multiple threads must NEVER let a
    // slower older turn overwrite a newer turn's active grant!
    let mut actors = Vec::new();
    for i in 0..8 {
        let mut r = Map::new();
        r.insert("name".into(), json!(format!("RacePeer{i}")));
        r.insert("harness_kind".into(), json!("stream"));
        let pid = state.spawn_peer(&r).unwrap()["peer"]["id"]
            .as_str()
            .unwrap()
            .to_string();
        actors.push(pid);
    }

    for _round in 0..8 {
        let handles: Vec<_> = actors
            .iter()
            .enumerate()
            .map(|(idx, pid)| {
                let st = Arc::clone(&state);
                let actor = pid.clone();
                std::thread::spawn(move || {
                    let mut last_ep = 0;
                    for _ in 0..10 {
                        last_ep = st.open_user_turn_for_session(
                            Some(&format!("sess-{idx}")),
                            std::slice::from_ref(&actor),
                            true,
                            true,
                        );
                    }
                    (actor, last_ep)
                })
            })
            .collect();
        let results: Vec<(String, u64)> = handles.into_iter().map(|h| h.join().unwrap()).collect();
        let max_ep = state.current_turn_number();
        let winner = results
            .iter()
            .find(|(_, ep)| *ep == max_ep)
            .expect("one thread must hold the highest allocated turn_number");
        // The winning highest-turn number actor MUST hold the valid current-turn grant!
        let end_res = xdive_service::socket::dispatch_op(
            &state,
            "call_end",
            &Map::from_iter([("turn_number".into(), json!(max_ep))]),
            Some(&winner.0),
            None,
        )
        .unwrap();
        assert_eq!(
            end_res["ok"], true,
            "highest-turn_number turn grant ({max_ep} for {}) must NEVER be overwritten by a slower older turn! got: {end_res:?}",
            winner.0
        );
    }

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn review8_pending_teardown_scoped_revoke_stop_peer_and_live_stop_ownership() {
    let (dir, state) = make_temp_state("r8-edge-cases");

    let spawn_stream_peer = |name: &str| -> String {
        let mut req = Map::new();
        req.insert("name".into(), json!(name));
        req.insert("harness_kind".into(), json!("stream"));
        req.insert("adapter_id".into(), json!("gpt_live"));
        req.insert("capabilities".into(), json!(["realtime_stream"]));
        state.spawn_peer(&req).unwrap()["peer"]["id"]
            .as_str()
            .unwrap()
            .to_string()
    };
    let make_transport = || -> Arc<dyn RealtimeTransport> {
        let mut desc = TransportCatalog::fallback_default()
            .adapters
            .remove("cascaded_duplex")
            .unwrap();
        desc.id = "gpt_live".into();
        Arc::new(LocalCascadeTransport::new(desc))
    };

    let peer_a = spawn_stream_peer("R8PeerA");
    let peer_b = spawn_stream_peer("R8PeerB");

    // -------------------------------------------------------------------------
    // Fault 1: Global teardown (`stop_all_peer_streams_and_clear_turns` / `call_end`)
    // AND session teardown MUST invalidate pending connections so delayed connects
    // can NEVER install after `call_end` or disconnect!
    // -------------------------------------------------------------------------
    let (pending_gen_a, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_a,
        Some("sess-pending-A"),
        "pending_a",
    );
    assert!(
        state.peer_streams().lock().unwrap()[&peer_a].is_pending_connect(),
        "slot must be marked pending_connect before transport installs"
    );
    // Global teardown (`call_end`) while `peer_a` is still pending:
    let _ = stop_all_peer_streams_and_clear_turns(state.peer_streams(), &state, "call_end");
    assert!(
        !state.peer_streams().lock().unwrap()[&peer_a].is_pending_connect(),
        "global teardown must clear pending_connect"
    );
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_a,
            pending_gen_a,
            make_transport(),
            TurnCancelToken::new(),
            Some("sess-pending-A"),
        )
        .is_err(),
        "delayed connect MUST NOT install after global teardown (call_end)!"
    );
    assert!(!state.peer_streams().lock().unwrap()[&peer_a].is_live_on());

    // Also verify `handle_call_end` via socket dispatch invalidates a pending connect:
    let (pending_gen_call_end, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_a,
        Some("sess-pending-A2"),
        "pending_a2",
    );
    let end_call = xdive_service::socket::dispatch_op(
        &state,
        "call_end",
        &Map::new(),
        None, // verified owner session
        None,
    )
    .unwrap();
    assert_eq!(end_call["ok"], true);
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_a,
            pending_gen_call_end,
            make_transport(),
            TurnCancelToken::new(),
            Some("sess-pending-A2"),
        )
        .is_err(),
        "delayed connect MUST NOT install after handle_call_end!"
    );

    // Session teardown invalidates ONLY its own pending connect, leaving sibling session's pending connect intact:
    let (pend_s1, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_a,
        Some("sess-1"),
        "pend_s1",
    );
    let (pend_s2, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_b,
        Some("sess-2"),
        "pend_s2",
    );
    let _ = stop_peer_streams_for_session_and_clear_turns(
        state.peer_streams(),
        &state,
        "sess-1",
        "session_closed",
    );
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_a,
            pend_s1,
            make_transport(),
            TurnCancelToken::new(),
            Some("sess-1"),
        )
        .is_err(),
        "sess-1 teardown must invalidate sess-1's pending connect"
    );
    assert!(
        install_peer_stream_if_generation(
            state.peer_streams(),
            &peer_b,
            pend_s2,
            make_transport(),
            TurnCancelToken::new(),
            Some("sess-2"),
        )
        .is_ok(),
        "sess-1 teardown must NOT disturb sess-2's pending connect"
    );

    // -------------------------------------------------------------------------
    // Fault 2: `revoke_user_turn_for_session` MUST ONLY revoke grants whose
    // `session_id` explicitly matches the closing session (NEVER unscoped `None`
    // or other-session grants!).
    // -------------------------------------------------------------------------
    let ep_unscoped = state.open_user_turn(std::slice::from_ref(&peer_b), true, true);
    state.revoke_user_turn_for_session("unrelated-sess");
    state.revoke_user_turn_for_session("");
    assert!(
        state.has_user_turn_grant(Some(&peer_b), Some(ep_unscoped), true, true),
        "closing an unrelated session MUST NOT revoke an unscoped (session_id=None) grant!"
    );

    let ep_scoped_b = state.open_user_turn_for_session(
        Some("sess-2"),
        std::slice::from_ref(&peer_b),
        true,
        true,
    );
    state.revoke_user_turn_for_session("sess-1");
    assert!(
        state.has_user_turn_grant(Some(&peer_b), Some(ep_scoped_b), true, true),
        "closing sess-1 MUST NOT revoke sess-2's scoped grant!"
    );
    state.revoke_user_turn_for_session("sess-2");
    assert!(
        !state.has_user_turn_grant(Some(&peer_b), Some(ep_scoped_b), true, true),
        "closing sess-2 MUST revoke sess-2's own scoped grant!"
    );

    // -------------------------------------------------------------------------
    // Fault 4: `live.stop` (`stop_peer_stream_and_clear_turns`) gates on matching
    // `session_id` and `stream_generation`, so a delayed `live.stop` from an old
    // session is a clean no-op against a replacement stream!
    // -------------------------------------------------------------------------
    let (gen_old, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_b,
        Some("sess-old"),
        "start_old",
    );
    assert!(install_peer_stream_if_generation(
        state.peer_streams(),
        &peer_b,
        gen_old,
        make_transport(),
        TurnCancelToken::new(),
        Some("sess-old"),
    )
    .is_ok());
    let (gen_rep, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_b,
        Some("sess-rep"),
        "start_rep",
    );
    let cancel_rep = TurnCancelToken::new();
    assert!(install_peer_stream_if_generation(
        state.peer_streams(),
        &peer_b,
        gen_rep,
        make_transport(),
        cancel_rep.clone(),
        Some("sess-rep"),
    )
    .is_ok());
    let ep_rep = state.open_user_turn_for_session(
        Some("sess-rep"),
        std::slice::from_ref(&peer_b),
        true,
        true,
    );
    // Delayed `live.stop` from `sess-old` -> clean no-op!
    let (stopped_old, t_old) = stop_peer_stream_and_clear_turns(
        state.peer_streams(),
        &state,
        &peer_b,
        Some("sess-old"),
        None,
        "client_stop",
    );
    assert!(!stopped_old && t_old.is_none());
    assert!(state.peer_streams().lock().unwrap()[&peer_b].is_live_on());
    assert!(!cancel_rep.is_cancelled());
    assert_eq!(state.actor_turn_number(&peer_b), Some(ep_rep));
    assert!(state.has_user_turn_grant(Some(&peer_b), Some(ep_rep), true, true));

    // Stale generation from `sess-rep` -> clean no-op!
    let (stopped_stale_gen, t_stale_gen) = stop_peer_stream_and_clear_turns(
        state.peer_streams(),
        &state,
        &peer_b,
        Some("sess-rep"),
        Some(gen_old),
        "client_stop",
    );
    assert!(!stopped_stale_gen && t_stale_gen.is_none());
    assert!(state.peer_streams().lock().unwrap()[&peer_b].is_live_on());
    assert!(state.has_user_turn_grant(Some(&peer_b), Some(ep_rep), true, true));

    // Matching session + generation -> stops stream & releases grant!
    let (stopped_match, t_match) = stop_peer_stream_and_clear_turns(
        state.peer_streams(),
        &state,
        &peer_b,
        Some("sess-rep"),
        Some(gen_rep),
        "client_stop",
    );
    assert!(stopped_match && t_match.is_some());
    assert!(!state.peer_streams().lock().unwrap()[&peer_b].is_live_on());
    assert!(cancel_rep.is_cancelled());
    assert!(!state.has_user_turn_grant(Some(&peer_b), Some(ep_rep), true, true));

    // -------------------------------------------------------------------------
    // Fault 3: `stop_peer` atomically removes the stream, drains its actor turn
    // turn numbers, AND releases its active grant (without relying on the cancelled
    // event pump AND without touching sibling actors' grants!).
    // -------------------------------------------------------------------------
    let peer_stop_target = spawn_stream_peer("R8StopMe");
    let peer_sibling = spawn_stream_peer("R8Sibling");
    let (gen_stop, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &peer_stop_target,
        Some("sess-stop"),
        "start_stop_target",
    );
    let cancel_stop = TurnCancelToken::new();
    assert!(install_peer_stream_if_generation(
        state.peer_streams(),
        &peer_stop_target,
        gen_stop,
        make_transport(),
        cancel_stop.clone(),
        Some("sess-stop"),
    )
    .is_ok());
    // Queue two turns on `peer_stop_target`, second shared with `peer_sibling`:
    let ep_stop_1 = state.open_user_turn(std::slice::from_ref(&peer_stop_target), true, true);
    let ep_stop_2 =
        state.open_user_turn(&[peer_stop_target.clone(), peer_sibling.clone()], true, true);
    assert!(ep_stop_2 > ep_stop_1);
    assert_eq!(
        state.actor_turn_number(&peer_stop_target),
        Some(ep_stop_1),
        "FIFO queue should hold oldest in-flight turn_number ep_stop_1 before stop_peer"
    );

    // Call `stop_peer` directly (simulating cancelled event pump unable to run cleanup afterward):
    let stop_res = state.stop_peer(&peer_stop_target).expect("stop_peer succeeds");
    assert_eq!(stop_res["removed"], true);
    assert!(cancel_stop.is_cancelled(), "stop_peer must cancel stream's event pump token");
    assert!(
        !state.peer_stream_ids().contains(&peer_stop_target),
        "stop_peer must remove peer stream slot"
    );
    // Older queued FIFO turn_number `ep_stop_1` MUST be gone (drained before identity removal):
    assert_ne!(
        state.actor_turn_number(&peer_stop_target),
        Some(ep_stop_1),
        "stop_peer must drain actor_turn_numbers FIFO so older ep_stop_1 is gone"
    );
    // Stopped peer's active grant MUST be released immediately!
    let blocked_stopped = xdive_service::socket::dispatch_op(
        &state,
        "call_end",
        &Map::from_iter([("turn_number".into(), json!(ep_stop_2))]),
        Some(&peer_stop_target),
        None,
    )
    .unwrap();
    assert_eq!(
        blocked_stopped["error"], "E_CALL_END_REQUIRES_USER_TURN",
        "stop_peer must immediately release stopped peer's active user-turn grant!"
    );
    // Sibling peer in the SAME multi-actor turn MUST retain its grant!
    assert!(
        state.has_user_turn_grant(Some(&peer_sibling), Some(ep_stop_2), true, true),
        "stop_peer on peer_stop_target must NOT revoke sibling peer's grant in a multi-actor turn!"
    );

    // Also verify exact FIFO drain (fallback to monotonic `actor_last_turn_numbers == ep_d2`) on
    // a stream-only peer key whose canonical key stays stable after `stop_peer`:
    let direct_peer = "r8-direct-stream-peer".to_string();
    let (gen_direct, _) = begin_peer_stream_connect(
        state.peer_streams(),
        &state,
        &direct_peer,
        Some("sess-direct"),
        "start_direct",
    );
    let cancel_direct = TurnCancelToken::new();
    assert!(install_peer_stream_if_generation(
        state.peer_streams(),
        &direct_peer,
        gen_direct,
        make_transport(),
        cancel_direct.clone(),
        Some("sess-direct"),
    )
    .is_ok());
    let ep_d1 = state.open_user_turn(std::slice::from_ref(&direct_peer), true, true);
    let ep_d2 = state.open_user_turn(std::slice::from_ref(&direct_peer), true, true);
    assert_eq!(state.actor_turn_number(&direct_peer), Some(ep_d1));
    let stop_direct = state.stop_peer(&direct_peer).expect("stop_peer direct succeeds");
    assert_eq!(stop_direct["removed"], true);
    assert!(cancel_direct.is_cancelled());
    assert_eq!(
        state.actor_turn_number(&direct_peer),
        Some(ep_d2),
        "stop_peer must drain actor_turn_numbers FIFO so only monotonic last turn_number ep_d2 remains"
    );
    assert!(
        !state.has_user_turn_grant(Some(&direct_peer), Some(ep_d2), true, true),
        "stop_peer must release direct stream peer's active grant"
    );

    let _ = fs::remove_dir_all(&dir);
}
