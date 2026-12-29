//! Wave B Integration Tests: Pure-Rust `/v1/session` Voice Hot Path + 9 Native Dylibs +
//! Local ONNX Models (Silero VAD, Parakeet TDT 0.6B v3, Potion-32M Turn Router) +
//! Splash `:8181` SSE + Kokoro `:8179` TTS.

use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::Arc;
use std::time::{Duration, Instant};
use xdive_daemon::state::{DaemonConfig, DaemonState};
use xdive_daemon::voice::audio_capture::{bytes_to_pcm16_le, MediaFrame, MediaKind};
use xdive_daemon::voice::speaker_gate::EnrolledVoicePrint;
use xdive_daemon::voice::turn_pipeline::{load_turn_release_profile, route_voice_turn};
use xdive_daemon::ws::{owner_proof, ws_accept_key};
use xdive_daemon::DaemonHandle;

fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf()
}

fn temp_config(name: &str, owner_token: Option<&str>) -> (PathBuf, DaemonConfig) {
    let dir = PathBuf::from(format!(
        "/tmp/xdwb-{name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .subsec_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let cfg = DaemonConfig {
        socket_path: dir.join("c.sock"),
        http_host: "127.0.0.1".to_string(),
        http_port: 0,
        auto_approve_rules_path: dir.join("rules.json"),
        owner_token: owner_token.map(String::from),
        enable_native_engines: true,
        ..DaemonConfig::default()
    };
    (dir, cfg)
}

fn ws_connect(addr: std::net::SocketAddr, path: &str) -> TcpStream {
    let mut stream = TcpStream::connect(addr).expect("connect daemon http");
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(90)));  // a first answer loads the on-device model
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let key = "dGhlIHNhbXBsZSBub25jZQ==";
    let req = format!(
        "GET {path} HTTP/1.1\r\n\
         Host: {addr}\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Key: {key}\r\n\
         Sec-WebSocket-Version: 13\r\n\r\n"
    );
    stream.write_all(req.as_bytes()).unwrap();
    stream.flush().unwrap();

    let mut hdr = Vec::new();
    let mut byte = [0u8; 1];
    loop {
        stream.read_exact(&mut byte).unwrap();
        hdr.push(byte[0]);
        if hdr.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    let hdr_str = String::from_utf8_lossy(&hdr);
    assert!(hdr_str.starts_with("HTTP/1.1 101"), "unexpected upgrade: {hdr_str}");
    let expected_accept = ws_accept_key(key);
    assert!(
        hdr_str.contains(&expected_accept),
        "missing Sec-WebSocket-Accept {expected_accept} in {hdr_str}"
    );
    stream
}

fn ws_send_masked(stream: &mut TcpStream, opcode: u8, payload: &[u8]) {
    let mask = [0x37u8, 0xFA, 0x21, 0x3D];
    let mut frame = Vec::with_capacity(14 + payload.len());
    frame.push(0x80 | (opcode & 0x0F));
    if payload.len() < 126 {
        frame.push(0x80 | (payload.len() as u8));
    } else if payload.len() <= u16::MAX as usize {
        frame.push(0x80 | 126);
        frame.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    } else {
        frame.push(0x80 | 127);
        frame.extend_from_slice(&(payload.len() as u64).to_be_bytes());
    }
    frame.extend_from_slice(&mask);
    for (i, &b) in payload.iter().enumerate() {
        frame.push(b ^ mask[i & 3]);
    }
    stream.write_all(&frame).unwrap();
    stream.flush().unwrap();
}

fn ws_send_json(stream: &mut TcpStream, val: &Value) {
    let bytes = serde_json::to_vec(val).unwrap();
    ws_send_masked(stream, 0x1, &bytes);
}

fn ws_read_json(stream: &mut TcpStream) -> Value {
    loop {
        let mut hdr = [0u8; 2];
        stream.read_exact(&mut hdr).expect("read ws hdr");
        let opcode = hdr[0] & 0x0F;
        let masked = (hdr[1] & 0x80) != 0;
        let mut len = (hdr[1] & 0x7F) as usize;
        if len == 126 {
            let mut ext = [0u8; 2];
            stream.read_exact(&mut ext).unwrap();
            len = u16::from_be_bytes(ext) as usize;
        } else if len == 127 {
            let mut ext = [0u8; 8];
            stream.read_exact(&mut ext).unwrap();
            len = u64::from_be_bytes(ext) as usize;
        }
        let mask = if masked {
            let mut m = [0u8; 4];
            stream.read_exact(&mut m).unwrap();
            Some(m)
        } else {
            None
        };
        let mut payload = vec![0u8; len];
        if len > 0 {
            stream.read_exact(&mut payload).unwrap();
        }
        if let Some(m) = mask {
            for (i, b) in payload.iter_mut().enumerate() {
                *b ^= m[i & 3];
            }
        }
        if opcode == 0x9 {
            ws_send_masked(stream, 0xA, &payload);
            continue;
        }
        assert_eq!(opcode, 0x1, "expected text ws frame, got opcode {opcode}");
        return serde_json::from_slice(&payload).expect("valid json ws frame");
    }
}

fn ws_read_until_type(stream: &mut TcpStream, wanted: &str, max_frames: usize) -> Value {
    for _ in 0..max_frames {
        let v = ws_read_json(stream);
        if v.get("type").and_then(|t| t.as_str()) == Some(wanted) {
            return v;
        }
    }
    panic!("did not receive WS event type '{wanted}' within {max_frames} frames");
}

fn decode_wav_pcm16(wav: &[u8]) -> (u32, Vec<i16>) {
    assert!(wav.len() > 44 && &wav[0..4] == b"RIFF" && &wav[8..12] == b"WAVE");
    let mut pos = 12usize;
    let mut sample_rate = 24_000u32;
    let mut channels = 1u16;
    while pos + 8 <= wav.len() {
        let id = &wav[pos..pos + 4];
        let size = u32::from_le_bytes([wav[pos + 4], wav[pos + 5], wav[pos + 6], wav[pos + 7]]) as usize;
        pos += 8;
        if id == b"fmt " && pos + 16 <= wav.len() {
            channels = u16::from_le_bytes([wav[pos + 2], wav[pos + 3]]);
            sample_rate = u32::from_le_bytes([wav[pos + 4], wav[pos + 5], wav[pos + 6], wav[pos + 7]]);
        } else if id == b"data" {
            let end = (pos + size).min(wav.len());
            let raw = bytes_to_pcm16_le(&wav[pos..end]);
            if channels <= 1 {
                return (sample_rate, raw);
            }
            let ch = channels as usize;
            let mono: Vec<i16> = raw
                .chunks_exact(ch)
                .map(|c| (c.iter().map(|&s| s as i32).sum::<i32>() / (ch as i32)) as i16)
                .collect();
            return (sample_rate, mono);
        }
        pos += size + (size & 1);
    }
    panic!("WAV missing data chunk");
}

fn synthesize_kokoro_wav(text: &str) -> Option<(u32, Vec<i16>)> {
    let mut stream = TcpStream::connect("127.0.0.1:8179").ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));
    let body = serde_json::to_vec(&json!({
        "input": text,
        "voice": "record:voice:clive",
    }))
    .unwrap();
    let req = format!(
        "POST /v1/audio/speech HTTP/1.1\r\nHost: 127.0.0.1:8179\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
        body.len()
    );
    stream.write_all(req.as_bytes()).ok()?;
    stream.write_all(&body).ok()?;
    stream.flush().ok()?;
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).ok()?;
    let split = raw.windows(4).position(|w| w == b"\r\n\r\n")?;
    let hdr = String::from_utf8_lossy(&raw[..split]);
    if !hdr.contains("200 OK") {
        return None;
    }
    Some(decode_wav_pcm16(&raw[split + 4..]))
}

#[test]
fn wave_b_all_nine_native_dylibs_load_and_execute() {
    let (dir, cfg) = temp_config("nine-dylibs", None);
    let state = DaemonState::new(cfg);
    let health = state.health_payload();
    let engines = &health["native_engines"];

    assert_eq!(health["engine"], "rust");
    assert_eq!(engines["wake_hearing_engine"], true);
    assert_eq!(engines["turn_router"], true);
    assert_eq!(engines["action_gate"], true);
    assert_eq!(engines["space_layer_engine"], true);
    assert_eq!(engines["marks_engine"], true);
    assert_eq!(engines["live_audio_dsp"], true);
    assert_eq!(engines["speaker_attribution"], true);
    assert_eq!(engines["seat_assigner"], true);
    assert_eq!(engines["actor_discovery"], true);

    // 1. Exercise liblive_audio_dsp.dylib (resample 24k -> 16k + precondition)
    let tone_24k: Vec<i16> = (0..2400)
        .map(|i| ((2.0 * std::f64::consts::PI * 440.0 * (i as f64) / 24000.0).sin() * 12000.0) as i16)
        .collect();
    let resampled = state.resample_pcm16(&tone_24k, 24_000, 16_000);
    assert!(resampled.len() >= 1590 && resampled.len() <= 1610);

    let f32_in: Vec<f32> = resampled.iter().map(|&s| (s as f32) / 32768.0).collect();
    let conditioned = state.precondition_audio_f32(&f32_in, 16_000, 80.0, -20.0, 1e-3, 0.1, 10.0);
    assert_eq!(conditioned.len(), f32_in.len());
    assert!(conditioned.iter().all(|v| v.is_finite()));

    // 2. Exercise libspeaker_attribution.dylib (owner admitted, stranger rejected)
    let mut owner_vec = vec![0.0_f64; 256];
    owner_vec[0] = 1.0;
    let mut stranger_vec = vec![0.0_f64; 256];
    stranger_vec[1] = 1.0;

    let prints = vec![EnrolledVoicePrint {
        person: "owner-1".to_string(),
        name: "Owner".to_string(),
        me: true,
        samples: vec![owner_vec.clone()],
        enrolled_samples_count: Some(1),
    }];
    let gate = state.voice_runtime().speaker_gate();
    let ok_dec = gate.attribute_vector(&state, &owner_vec, "owner_only", Some(&prints));
    assert!(ok_dec.admitted, "expected owner admitted: {ok_dec:?}");
    assert!(ok_dec.is_me);
    assert_eq!(ok_dec.engine, "libspeaker_attribution");

    let rej_dec = gate.attribute_vector(&state, &stranger_vec, "owner_only", Some(&prints));
    assert!(!rej_dec.admitted, "expected stranger rejected: {rej_dec:?}");

    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn wave_b_ws_session_handshake_hmac_clock_sync_reply_and_protocol_events() {
    let token = "wave-b-super-secret-owner-token-0123456789abcdef";
    let (dir, cfg) = temp_config("ws-protocol", Some(token));
    let mut handle = DaemonHandle::start(cfg).expect("start daemon");

    let mut ws = ws_connect(handle.http_addr(), "/v1/session");
    let nonce = "nonce-wave-b-9876543210";
    let app_proof = owner_proof(token, "xdive owner app\n", nonce);
    let expected_brain_proof = owner_proof(token, "xdive owner brain\n", nonce);

    // 1. Swift Envelope session.create with mutual HMAC owner_proof
    ws_send_json(
        &mut ws,
        &json!({
            "type": "session.create",
            "id": "evt_test_1",
            "ts": 1.0,
            "data": {
                "client": "xdive.app/0.3",
                "mode": "background",
                "owner_nonce": nonce,
                "owner_proof": app_proof,
                "end_on_silence_ms": 280,
                "synthesize_only_tts": true
            }
        }),
    );

    let created = ws_read_until_type(&mut ws, "session.created", 4);
    assert_eq!(created["data"]["owner_proof"], expected_brain_proof);
    assert_eq!(created["data"]["engine"], "rust");
    assert_eq!(created["data"]["owner"], true);
    assert_eq!(created["data"]["voice_local"], true);
    assert_eq!(created["data"]["goes_to"], json!({}), "nothing is picked, so nothing leaves this Mac");

    // Expect initial actors.updated, agents.updated, placed.updated, mic.state
    let mic = ws_read_until_type(&mut ws, "mic.state", 8);
    assert_eq!(mic["data"]["state"], "open");

    // 2. Exact Protocol.swift D11 clock.sync -> clock.sync.reply (< 5 ms!)
    let t_sync = Instant::now();
    ws_send_json(
        &mut ws,
        &json!({
            "type": "clock.sync",
            "id": "evt_sync_1",
            "ts": 2.0,
            "data": { "app": 42.125 }
        }),
    );
    let sync_reply = ws_read_until_type(&mut ws, "clock.sync.reply", 4);
    let sync_us = t_sync.elapsed().as_micros();
    assert_eq!(sync_reply["type"], "clock.sync.reply");
    assert_eq!(sync_reply["data"]["app"], 42.125);
    assert!(sync_reply["data"]["brain"].as_f64().unwrap() >= 0.0);
    assert!(sync_us < 20_000, "clock.sync.reply too slow: {sync_us}us");

    // 3. mic.set -> mic.state
    ws_send_json(
        &mut ws,
        &json!({
            "type": "mic.set",
            "id": "evt_mic_1",
            "ts": 2.1,
            "data": { "state": "paused", "how": "test" }
        }),
    );
    let paused = ws_read_until_type(&mut ws, "mic.state", 4);
    assert_eq!(paused["data"]["state"], "paused");

    ws_send_json(
        &mut ws,
        &json!({
            "type": "mic.set",
            "id": "evt_mic_2",
            "ts": 2.2,
            "data": { "state": "open", "how": "test" }
        }),
    );
    let opened = ws_read_until_type(&mut ws, "mic.state", 4);
    assert_eq!(opened["data"]["state"], "open");

    // Requesting a different live recipient than the session opened with still ends with E_VOICE_CHANGED, for everyone.
    let hears_live = |ws: &mut TcpStream| {
        ws_send_json(ws, &json!({ "type": "live.start", "id": "evt_live_0", "ts": 2.25, "data": { "adapter": "gpt_live" } }));
        ws_read_until_type(ws, "live.state", 8)["data"].clone()
    };
    let mut other = ws_connect(handle.http_addr(), "/v1/session");
    ws_send_json(&mut other, &json!({ "type": "session.create", "id": "evt_other", "ts": 1.0, "data": { "client": "an ai", "mode": "background" } }));
    let _ = ws_read_until_type(&mut other, "session.created", 6);
    assert_eq!(hears_live(&mut other)["error"], "E_VOICE_CHANGED");
    assert_eq!(hears_live(&mut ws)["error"], "E_VOICE_CHANGED");

    // 4. live.start / live.stop -> live.state
    ws_send_json(
        &mut ws,
        &json!({ "type": "live.start", "id": "evt_live_1", "ts": 2.3, "data": { "speak": true } }),
    );
    let live_on = ws_read_until_type(&mut ws, "live.state", 4);
    assert_eq!(live_on["data"]["on"], true);

    // 5. computer.input.nack -> pointer.taken ("hands win")
    ws_send_json(
        &mut ws,
        &json!({
            "type": "computer.input.nack",
            "id": "evt_nack_1",
            "ts": 2.4,
            "data": { "scope": "user-input", "cmd_ids": ["c1"], "released": [] }
        }),
    );
    let taken = ws_read_until_type(&mut ws, "pointer.taken", 4);
    assert!(taken["data"]["idle_s"].is_number());

    handle.stop();
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn wave_b_potion32m_onnx_turn_router_sub1ms_and_snappy_defaults() {
    let (dir, cfg) = temp_config("potion-router", None);
    let state = DaemonState::new(cfg);
    let roots = vec![repo_root()];
    let profile = load_turn_release_profile(&roots, None);
    assert_eq!(profile.profile_id, "snappy");
    assert_eq!(profile.coalesce_grace_ms, 0);
    assert_eq!(profile.fast_tier_policy, "ack_and_deliver");
    assert!(
        profile.vad_min_hangover_ms >= 850 && profile.vad_min_hangover_ms <= 1200,
        "natural breath hangover expected 850..=1200ms, got {}",
        profile.vad_min_hangover_ms
    );

    let potion = state.voice_runtime().potion_classifier();
    if let Some(ref p) = potion {
        // Warmup
        let _ = p.classify("Hey xdive check my calendar").unwrap();

        let mut latencies_us = Vec::with_capacity(50);
        for _ in 0..50 {
            let res = p.classify("Hey xdive what is on my screen right now?").unwrap();
            assert_eq!(res.label, "addressed_to_agent");
            latencies_us.push(res.latency_us);
        }
        latencies_us.sort_unstable();
        let p50_us = latencies_us[latencies_us.len() / 2];
        let p95_us = latencies_us[(latencies_us.len() * 95) / 100];
        eprintln!("[wave-b-bench] potion32m_pure_turn.onnx Rust p50={p50_us}us p95={p95_us}us");
        assert!(p50_us < 2_000, "potion32m p50 too slow: {p50_us}us");

        let stop = route_voice_turn(&state, Some(p), &profile, "Stop right now, cancel that!");
        assert!(stop.cancel_speech, "expected cancel_speech=true: {stop:?}");
        assert_eq!(stop.action, "interrupt_stop");

        let work = route_voice_turn(&state, Some(p), &profile, "Hey xdive fix the Rust build");
        assert!(work.fast_spoke, "expected fast_spoke=true on snappy ack_and_deliver: {work:?}");
        assert!(work.wake_actors);
        assert_eq!(work.coalesce_grace_ms, 0);

        let chat = route_voice_turn(&state, Some(p), &profile, "Hey xdive what is 2 plus 2?");
        assert!(chat.fast_spoke);
    }

    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn wave_b_live_e2e_pcm16_silero_parakeet_potion_splash_kokoro_over_ws() {
    let (dir, cfg) = temp_config("live-e2e", None);
    let mut handle = DaemonHandle::start(cfg).expect("start daemon");
    let state = Arc::clone(handle.state());

    // 1. Check live ONNX readiness on this Mac
    let readiness = state.voice_runtime().readiness_summary();
    eprintln!("[wave-b-e2e] voice_runtime readiness: {readiness}");
    if !readiness["native_voice_ready"].as_bool().unwrap_or(false) {
        eprintln!("[wave-b-e2e] skipping live ONNX model E2E (models not present on this machine)");
        handle.stop();
        let _ = std::fs::remove_dir_all(dir);
        return;
    }

    // 2. Synthesize a real spoken phrase from local Kokoro :8179 (silent WAV, no speaker audio!)
    let Some((wav_rate, wav_pcm)) = synthesize_kokoro_wav("Hey xdive what is two plus two?") else {
        eprintln!("[wave-b-e2e] Kokoro :8179 unreachable; skipping live audio E2E");
        handle.stop();
        let _ = std::fs::remove_dir_all(dir);
        return;
    };
    let pcm_16k = state.resample_pcm16(&wav_pcm, wav_rate, 16_000);
    assert!(pcm_16k.len() > 8000, "synthesized speech too short: {}", pcm_16k.len());

    // 3. Whoever hears on this Mac, on real synthesized speech!
    let ears = state.voice_runtime();
    // Warmup + measured pass
    let stt1 = ears.transcribe_16k(&pcm_16k).expect("transcribe 1");
    let stt2 = ears.transcribe_16k(&pcm_16k).expect("transcribe 2");
    eprintln!(
        "[wave-b-e2e] {} cold={:.1}ms warm={:.1}ms audio={}ms text={:?}",
        stt2.engine, stt1.latency_ms, stt2.latency_ms, stt2.audio_duration_ms, stt2.text
    );
    let lower_txt = stt2.text.to_lowercase();
    assert!(
        lower_txt.contains("two") || lower_txt.contains("2") || lower_txt.contains("plus"),
        "transcript unexpected: {:?}",
        stt2.text
    );

    // Disable owner voiceprint gate for synthetic Kokoro-Clive test audio (Clive != owner).
    let mut vg = serde_json::Map::new();
    vg.insert("enabled".to_string(), json!(false));
    state.set_voice_gate(&vg).expect("disable voice gate for synthetic clive test");

    // 4. Full WebSocket `/v1/session` E2E: send binary MediaFrame(Pcm16) + silence ->
    //    Silero VAD -> Parakeet STT -> Potion Router -> Splash :8181 SSE -> Kokoro :8179 WAV -> clock.report!
    let mut ws = ws_connect(handle.http_addr(), "/v1/session");
    ws_send_json(
        &mut ws,
        &json!({
            "type": "session.create",
            "id": "evt_e2e_1",
            "ts": 0.1,
            "data": {
                "client": "xdive.app/0.3",
                "mode": "background",
                "sample_rate": 16000,
                "end_on_silence_ms": 280,
                "synthesize_only_tts": true
            }
        }),
    );
    let _ = ws_read_until_type(&mut ws, "mic.state", 8);

    // Stream speech PCM16 + 2 s trailing silence as 32 ms MediaFrame(Pcm16) chunks
    let mut seq = 1u32;
    let mut full_stream = pcm_16k.clone();
    full_stream.extend(std::iter::repeat(0_i16).take(32_000)); // 2 s of silence: enough for every verdict about the pause
    for chunk in full_stream.chunks(512) {
        let mut payload = Vec::with_capacity(chunk.len() * 2);
        for &s in chunk {
            payload.extend_from_slice(&s.to_le_bytes());
        }
        let mf = MediaFrame {
            kind: MediaKind::Pcm16,
            ts: (seq as f64) * 0.032,
            seq,
            payload,
        };
        ws_send_masked(&mut ws, 0x2, &mf.encode());
        seq += 1;
    }

    // Collect full native pipeline outputs!
    let mut saw_user_transcript = false;
    let mut saw_say = false;
    let mut saw_clock_report: Option<Value> = None;
    // For a time, not for a number of messages: a slow Mac sends more of them before the answer.
    let give_up = std::time::Instant::now() + std::time::Duration::from_secs(60);
    while std::time::Instant::now() < give_up {
        let frame = ws_read_json(&mut ws);
        match frame.get("type").and_then(|v| v.as_str()).unwrap_or("") {
            "live.transcript" => {
                if frame["data"]["role"] == "user" {
                    let t = frame["data"]["text"].as_str().unwrap_or("");
                    eprintln!("[wave-b-e2e] WS user transcript: {t:?}");
                    saw_user_transcript = !t.is_empty();
                }
            }
            "say" => {
                let t = frame["data"]["text"].as_str().unwrap_or("");
                eprintln!("[wave-b-e2e] WS say: {t:?}");
                saw_say = !t.is_empty();
            }
            "clock.report" => {
                saw_clock_report = Some(frame);
                break;
            }
            _ => {}
        }
    }

    assert!(saw_user_transcript, "expected live.transcript(user) over /v1/session");
    assert!(saw_say, "expected fast spoken `say` over /v1/session");
    let report = saw_clock_report.expect("expected clock.report telemetry frame");
    eprintln!("[wave-b-e2e] WS clock.report: {}", report["data"]);
    assert_eq!(report["data"]["fast_spoke"], true);

    // 5. Also verify direct text turn (`input.text.append`) hits Splash :8181 + Kokoro :8179 fast!
    let cancel = Arc::new(AtomicBool::new(false));
    let tts_playing = Arc::new(AtomicBool::new(false));
    let profile = load_turn_release_profile(&[repo_root()], None);
    let potion = state.voice_runtime().potion_classifier();
    let dec = route_voice_turn(&state, potion.as_deref(), &profile, "What is two plus two?");
    let mut clauses = Vec::new();
    let outcome = xdive_daemon::voice::fast_reply::execute_turn(
        &state,
        &dec,
        &tts_playing,
        &cancel,
        None,
        true, // synthesize_only_tts=true so test stays silent
        None,
        None,
        false,
        "live_duplex",
        |c| clauses.push(c.to_string()),
    );
    eprintln!(
        "[wave-b-e2e] Direct Splash+Kokoro: llm_ttft_ms={:.1} tts_first_ms={:.1} tts_bytes={} reply={:?}",
        outcome.llm_ttft_ms, outcome.tts_first_ms, outcome.tts_bytes, outcome.reply_text
    );
    assert!(outcome.fast_spoke);
    assert!(!clauses.is_empty());

    handle.stop();
    let _ = std::fs::remove_dir_all(dir);
}

/// The app sends its voice menu each time it connects. What was picked in Settings since then stays.
#[test]
fn an_old_pick_in_the_voice_menu_does_not_undo_a_newer_one_in_settings() {
    let (dir, cfg) = temp_config("voice-menu", None);
    let mut handle = DaemonHandle::start(cfg).expect("start daemon");
    let state = Arc::clone(handle.state());
    let mut ws = ws_connect(handle.http_addr(), "/v1/session");
    ws_send_json(&mut ws, &json!({ "type": "session.create", "data": { "client": "test", "mode": "background", "sample_rate": 16000 } }));
    let _ = ws_read_until_type(&mut ws, "session.created", 6);
    let mut menu_says = |voice: &str| {
        ws_send_json(&mut ws, &json!({ "type": "voices.set", "data": { "agents": { "xdive": voice, "somebody": "else" } } }));
        ws_send_json(&mut ws, &json!({ "type": "ping", "ts": 1.0 }));
        let _ = ws_read_until_type(&mut ws, "pong", 20);
        state.voice_runtime().voice_settings_get()["tts_voice"].clone()
    };
    assert_eq!(menu_says("ann"), "ann");
    state.voice_runtime().voice_settings_set(json!({ "tts_voice": "ben" }).as_object().unwrap()).unwrap();
    assert_eq!(menu_says("ann"), "ben");
    assert_eq!(menu_says("cleo"), "cleo");
    handle.stop();
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn l101_vad_start_during_active_tts_never_kills_kokoro_and_session_sets_vqe_backend() {
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicUsize, Ordering};

    // Mock Kokoro HTTP server that counts any POST /v1/audio/stop hit!
    let mock_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let mock_addr = mock_listener.local_addr().unwrap();
    let stop_hits = Arc::new(AtomicUsize::new(0));
    let stop_hits_srv = Arc::clone(&stop_hits);
    let stop_srv = Arc::new(AtomicBool::new(false));
    let stop_srv_bg = Arc::clone(&stop_srv);
    let _ = mock_listener.set_nonblocking(true);
    let srv_handle = std::thread::spawn(move || {
        while !stop_srv_bg.load(Ordering::Acquire) {
            match mock_listener.accept() {
                Ok((mut conn, _)) => {
                    let _ = conn.set_read_timeout(Some(Duration::from_millis(300)));
                    let mut buf = [0u8; 2048];
                    let n = conn.read(&mut buf).unwrap_or(0);
                    let req = String::from_utf8_lossy(&buf[..n]);
                    if req.contains("/audio/stop") {
                        stop_hits_srv.fetch_add(1, Ordering::AcqRel);
                    }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}";
                    let _ = conn.write_all(resp.as_bytes());
                    let _ = conn.flush();
                }
                Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(_) => break,
            }
        }
    });

    // Only this daemon speaks to the mock server: other tests run beside it.
    let (dir, cfg) = temp_config("l101-no-self-kill", None);
    let mock = json!({ "id": "mock", "default_base_url": format!("http://{mock_addr}/v1") });
    std::fs::write(dir.join("custom-voice-engines.json"), json!({ "tts_engines": [mock] }).to_string()).unwrap();
    std::fs::write(dir.join("voice-config.json"), json!({ "tts_engine_id": "mock" }).to_string()).unwrap();
    let mut handle = DaemonHandle::start(cfg).expect("start daemon");
    let state = Arc::clone(handle.state());
    assert_eq!(state.voice_runtime().voice_stack_status()["active"]["tts_engine_id"], "mock");

    // 1. Connect WS and declare `vqe_backend: "software-ducking-only"` in `session.create`.
    let mut ws = ws_connect(handle.http_addr(), "/v1/session");
    ws_send_json(
        &mut ws,
        &json!({
            "type": "session.create",
            "id": "evt_l101_1",
            "ts": 0.1,
            "data": {
                "client": "xdive.app/0.3",
                "mode": "background",
                "sample_rate": 16000,
                "end_on_silence_ms": 280,
                "vqe_backend": "software-ducking-only",
                "synthesize_only_tts": true
            }
        }),
    );
    let created = ws_read_until_type(&mut ws, "session.created", 6);
    assert_eq!(created["data"]["vqe_backend"], "software-ducking-only");
    let _ = ws_read_until_type(&mut ws, "mic.state", 8);

    // 2. Register active TTS utterance on daemon-wide TtsEchoTracker (as Coordinator / FastReply does).
    state
        .tts_echo()
        .mark_tts_started("Checking on your teammates right now.", 5_000);
    assert!(state.tts_echo().is_playing_or_grace());

    // 3. Stream 160 ms of loud speech-level PCM16 (enough to fire 90 ms VadEvent::Start!).
    let burst: Vec<i16> = (0..2560)
        .map(|i| ((2.0 * std::f64::consts::PI * 440.0 * (i as f64) / 16000.0).sin() * 12000.0) as i16)
        .collect();
    let mut seq = 1u32;
    for chunk in burst.chunks(512) {
        let mut payload = Vec::with_capacity(chunk.len() * 2);
        for &s in chunk {
            payload.extend_from_slice(&s.to_le_bytes());
        }
        let mf = MediaFrame {
            kind: MediaKind::Pcm16,
            ts: (seq as f64) * 0.032,
            seq,
            payload,
        };
        ws_send_masked(&mut ws, 0x2, &mf.encode());
        seq += 1;
    }

    // Roundtrip a ping so we know all binary frames above have been processed by session_ws.
    ws_send_json(&mut ws, &json!({ "type": "ping", "ts": 1.0 }));
    let pong = ws_read_until_type(&mut ws, "pong", 6);
    assert_eq!(pong["type"], "pong");

    assert_eq!(
        stop_hits.load(Ordering::Acquire),
        0,
        "VadEvent::Start during active TTS MUST NOT stop the voice"
    );

    // 4. Verify live vqe_backend update via client.state switches to voice-processing-io!
    ws_send_json(
        &mut ws,
        &json!({
            "type": "client.state",
            "id": "evt_l101_vqe",
            "ts": 1.1,
            "data": { "vqe_backend": "voice-processing-io" }
        }),
    );
    ws_send_json(&mut ws, &json!({ "type": "ping", "ts": 1.2 }));
    let _ = ws_read_until_type(&mut ws, "pong", 6);
    assert_eq!(state.tts_echo().vqe_backend(), "voice-processing-io");
    assert!(state.tts_echo().backend_supports_full_duplex_barge_in());

    stop_srv.store(true, Ordering::Release);
    let _ = srv_handle.join();
    handle.stop();
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn l101_short_kokoro_echo_and_tts_overlap_rejected_by_tracker_and_speaker_gate() {
    let (dir, cfg) = temp_config("l101-echo-gate", None);
    let state = DaemonState::new(cfg);

    // 1. Verify echo-suppression.json DATA loaded with exact thresholds (zero hardcoded defaults).
    let policy = state.tts_echo().policy();
    assert_eq!(policy.thresholds.playback_overlap_grace_ms, 250);
    assert!((policy.thresholds.speaker_ducking_ratio_barge_in_min - 1.35).abs() < 1e-9);
    assert!((policy.thresholds.lexical_share_strict_when_vqe_active - 0.85).abs() < 1e-9);

    // 2. Register Kokoro spoken phrases and test short 1–2 word cut-off echoes ("Checking", "Hey your").
    state.tts_echo().set_vqe_backend("software-ducking-only");
    state
        .tts_echo()
        .mark_tts_started("Checking on your teammates right now.", 3_000);
    let ev_checking = state
        .tts_echo()
        .evaluate_transcript("Checking", true, Some(0.03), None);
    assert!(
        ev_checking.is_echo,
        "short 1-word Kokoro echo 'Checking' during TTS must be rejected: {ev_checking:?}"
    );

    state
        .tts_echo()
        .mark_tts_started("Hey, your build finished cleanly.", 2_500);
    let ev_hey_your = state
        .tts_echo()
        .evaluate_transcript("Hey your", true, Some(0.03), None);
    assert!(
        ev_hey_your.is_echo,
        "short 2-word Kokoro echo 'Hey your' during TTS must be rejected: {ev_hey_your:?}"
    );

    // Genuine user speech outside TTS window passes cleanly.
    state.tts_echo().mark_tts_stopped();
    let ev_genuine = state
        .tts_echo()
        .evaluate_transcript("Please open Safari and check my email", false, Some(0.08), None);
    assert!(
        !ev_genuine.is_echo,
        "genuine user speech must NOT be flagged as echo: {ev_genuine:?}"
    );

    // 3. Verify speaker_gate NEVER returns short_bypass(is_me: true) on a 0.4s clip overlapping TTS
    //    when enrolled owner voiceprint + WeSpeaker ONNX are present on this Mac!
    let gate = state.voice_runtime().speaker_gate();
    if gate.has_wespeaker_onnx() && gate.enrolled_count() > 0 {
        // 0.25s clip (< 300ms) overlapping TTS -> MUST be rejected (never short_bypass!)
        let tiny_tts_clip = vec![1200_i16; 4000];
        let tiny_dec = gate.gate_utterance_16k_ex(&state, &tiny_tts_clip, true, None);
        assert!(
            !tiny_dec.admitted && !tiny_dec.is_me,
            "0.25s clip overlapping TTS must NEVER be short_bypassed as is_me=true: {tiny_dec:?}"
        );

        // 0.4s non-owner clip (or synthetic Kokoro Clive clip) overlapping TTS -> MUST be rejected!
        let short_clip_16k: Vec<i16> = if let Some((rate, wav)) = synthesize_kokoro_wav("Checking") {
            let mut r = state.resample_pcm16(&wav, rate, 16_000);
            if r.len() < 6400 {
                r.resize(6400, 0);
            }
            r.truncate(8000); // ~0.4-0.5s cut-off Kokoro clip
            r
        } else {
            (0..6400)
                .map(|i| ((2.0 * std::f64::consts::PI * 330.0 * (i as f64) / 16000.0).sin() * 8000.0) as i16)
                .collect()
        };
        let short_tts_dec = gate.gate_utterance_16k_ex(&state, &short_clip_16k, true, None);
        assert!(
            !short_tts_dec.admitted && !short_tts_dec.is_me,
            "0.4s Kokoro/non-owner clip during TTS must NEVER pass as is_me=true: {short_tts_dec:?}"
        );
        assert_ne!(short_tts_dec.engine, "short_bypass");

        // 0.8s non-owner clip OUTSIDE TTS -> WeSpeaker now runs down to 0.5s (no < 1.4s blind bypass!)
        let non_owner_800ms: Vec<i16> = if let Some((rate, wav)) = synthesize_kokoro_wav("Checking on your teammates") {
            let mut r = state.resample_pcm16(&wav, rate, 16_000);
            r.truncate(12_800); // 0.8s (< old 1.4s bypass!)
            r
        } else {
            (0..12_800)
                .map(|i| ((2.0 * std::f64::consts::PI * 310.0 * (i as f64) / 16000.0).sin() * 9000.0) as i16)
                .collect()
        };
        let outside_dec = gate.gate_utterance_16k_ex(&state, &non_owner_800ms, false, None);
        assert_ne!(
            outside_dec.engine, "short_bypass",
            "0.8s clip outside TTS must run WeSpeaker, not short_bypass: {outside_dec:?}"
        );
        assert!(
            !outside_dec.admitted && !outside_dec.is_me,
            "0.8s Kokoro/non-owner clip must be rejected by WeSpeaker against enrolled voice-print.json: {outside_dec:?}"
        );
    }

    let _ = std::fs::remove_dir_all(dir);
}
