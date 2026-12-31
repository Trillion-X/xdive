//! L101 Wave B2 Atomic Cutover Parity Gate (`tests/wave_b2_cutover.rs`).
//!
//! Proves all 5 final non-voice capabilities run 100% natively in Rust `xdive-service`
//! with ZERO Python `:8767` upstream:
//! 1. `wespeaker_resnet34.onnx` live 256-dim embedding via `ort` + `profile_voice_enroll`
//! 2. Computer-use session RPCs (`observe`, `act`, `elements`, `tasks`, `mode`, `cancel`) bridged to `/v1/session`
//! 3. WebRTC / shared-surface & grants ops (`surface_*`, `share_*`)
//! 4. Party / roster / drop ops (`party_*`, `roster_*`, `drop_*`)
//! 5. Native stdio JSON-RPC 2.0 MCP subcommand (`xdive-service mcp`)

use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use xdive_service::state::ServiceConfig;
use xdive_service::voice::audio_capture::{MediaFrame, MediaKind};
use xdive_service::ws::owner_proof;
use xdive_service::ServiceHandle;

fn temp_dir(label: &str) -> PathBuf {
    let nanos = (SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos()
        & 0xffff_ffff) as u32;
    let short = &label[..label.len().min(6)];
    let dir = PathBuf::from("/tmp").join(format!("xb2-{short}-{}-{nanos:x}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    dir
}

/// How the person's own app proves itself to the service in these tests.
const OWNER_TOKEN: &str = "wave-b2-owner-token-0123456789abcdef";

fn start_service(dir: &Path) -> ServiceHandle {
    start_service_at(dir, dir.join("control.sock"), ServiceConfig::default().listener_ttl_s)
}

fn start_service_at(dir: &Path, socket_path: PathBuf, listener_ttl_s: f64) -> ServiceHandle {
    let mut cfg = ServiceConfig::default();
    cfg.listener_ttl_s = listener_ttl_s;
    cfg.owner_token = Some(OWNER_TOKEN.to_string());
    cfg.socket_path = socket_path;
    cfg.http_host = "127.0.0.1".to_string();
    cfg.http_port = 0;
    cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
    cfg.enable_native_engines = true;
    ServiceHandle::start(cfg).expect("start xdive-service")
}

fn send_socket(sock: &Path, payload: &Value) -> Value {
    let mut stream = UnixStream::connect(sock).expect("connect control socket");
    stream
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    stream
        .set_write_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let mut line = serde_json::to_string(payload).unwrap();
    line.push('\n');
    stream.write_all(line.as_bytes()).unwrap();
    stream.flush().unwrap();
    let mut reader = BufReader::new(stream);
    let mut reply = String::new();
    reader.read_line(&mut reply).unwrap();
    serde_json::from_str(&reply).expect("valid json reply")
}

fn base64_encode(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((bytes.len() + 2) / 3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((n >> 6) & 0x3F) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(n & 0x3F) as usize] as char
        } else {
            '='
        });
    }
    out
}

/// Minimal valid JPEG containing SOF0 (320x240) + EOI for frame-store verification.
fn minimal_jpeg_320x240() -> Vec<u8> {
    vec![
        0xFF, 0xD8, // SOI
        0xFF, 0xC0, 0x00, 0x0B, // SOF0, length 11
        0x08, // 8-bit precision
        0x00, 0xF0, // height = 240
        0x01, 0x40, // width = 320
        0x01, 0x01, 0x11, 0x00, // 1 component
        0xFF, 0xD9, // EOI
    ]
}

fn synth_voiced_pcm16(duration_s: f64, f0_hz: f64) -> Vec<i16> {
    let n = (16_000.0 * duration_s) as usize;
    (0..n)
        .map(|i| {
            let t = (i as f64) / 16_000.0;
            let env = (std::f64::consts::PI * (t / duration_s)).sin().powf(0.3);
            let sig = 0.50 * (2.0 * std::f64::consts::PI * f0_hz * t).sin()
                + 0.30 * (2.0 * std::f64::consts::PI * (f0_hz * 2.0) * t).sin()
                + 0.15 * (2.0 * std::f64::consts::PI * (f0_hz * 3.0) * t).sin()
                + 0.05 * (2.0 * std::f64::consts::PI * (f0_hz * 5.0) * t).sin();
            (sig * env * 14000.0).clamp(-32767.0, 32767.0) as i16
        })
        .collect()
}

fn pcm16_to_le_bytes(samples: &[i16]) -> Vec<u8> {
    let mut out = Vec::with_capacity(samples.len() * 2);
    for &s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

// ------------------------------------------------------------------ Minimal RFC 6455 Test Client

fn ws_connect(addr: std::net::SocketAddr, path: &str) -> TcpStream {
    let mut stream = TcpStream::connect(addr).expect("connect ws tcp");
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    stream
        .set_write_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let req = format!(
        "GET {path} HTTP/1.1\r\n\
         Host: {addr}\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
         Sec-WebSocket-Version: 13\r\n\r\n"
    );
    stream.write_all(req.as_bytes()).unwrap();
    stream.flush().unwrap();
    let mut buf = Vec::new();
    let mut b = [0u8; 1];
    while !buf.ends_with(b"\r\n\r\n") {
        stream.read_exact(&mut b).unwrap();
        buf.push(b[0]);
    }
    let header = String::from_utf8_lossy(&buf);
    assert!(header.starts_with("HTTP/1.1 101"), "unexpected upgrade: {header}");
    stream
}

fn ws_send_masked(stream: &mut TcpStream, opcode: u8, payload: &[u8]) {
    let mask = [0x12u8, 0x34, 0x56, 0x78];
    let mut hdr = Vec::with_capacity(14);
    hdr.push(0x80 | (opcode & 0x0F));
    if payload.len() < 126 {
        hdr.push(0x80 | (payload.len() as u8));
    } else if payload.len() <= u16::MAX as usize {
        hdr.push(0x80 | 126);
        hdr.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    } else {
        hdr.push(0x80 | 127);
        hdr.extend_from_slice(&(payload.len() as u64).to_be_bytes());
    }
    hdr.extend_from_slice(&mask);
    let mut masked = payload.to_vec();
    for (i, byte) in masked.iter_mut().enumerate() {
        *byte ^= mask[i & 3];
    }
    stream.write_all(&hdr).unwrap();
    stream.write_all(&masked).unwrap();
    stream.flush().unwrap();
}

fn ws_read_text(stream: &mut TcpStream) -> Option<Value> {
    let mut hdr = [0u8; 2];
    if stream.read_exact(&mut hdr).is_err() {
        return None;
    }
    let opcode = hdr[0] & 0x0F;
    let mut len = (hdr[1] & 0x7F) as usize;
    if len == 126 {
        let mut ext = [0u8; 2];
        stream.read_exact(&mut ext).ok()?;
        len = u16::from_be_bytes(ext) as usize;
    } else if len == 127 {
        let mut ext = [0u8; 8];
        stream.read_exact(&mut ext).ok()?;
        len = u64::from_be_bytes(ext) as usize;
    }
    let mut payload = vec![0u8; len];
    if len > 0 {
        stream.read_exact(&mut payload).ok()?;
    }
    if opcode == 0x1 {
        serde_json::from_slice(&payload).ok()
    } else {
        None
    }
}

/// Says it all on one line, and waits until the service has read it.
fn says(addr: std::net::SocketAddr, path: &str, all: &[Value], question: Value, answer: &str) {
    let mut line = ws_connect(addr, path);
    for said in all.iter().chain([&question]) {
        ws_send_masked(&mut line, 0x1, said.to_string().as_bytes());
    }
    while ws_read_text(&mut line).unwrap_or_else(|| panic!("{path} never said {answer}"))["type"] != answer {}
}

/// A program on this computer can reach the service's web address and its lines. None of them answers for the person: only
/// their own app does, over the socket, or on the line where it proved who it is.
#[test]
fn only_the_persons_app_answers_for_them() {
    let dir = temp_dir("answer");
    let mut handle = start_service(&dir);
    let (sock, addr) = (handle.socket_path().to_path_buf(), handle.http_addr());
    let asked = json!({ "op": "decision_put", "decision_id": "send-it", "question": "Send it?", "options": ["approve", "reject"] });
    assert_eq!(send_socket(&sock, &asked)["value"]["ok"], true);
    let chosen = || send_socket(&sock, &json!({ "op": "decisions_list" }))["value"]["decisions"][0]["chosen_id"].clone();
    let answer = json!({ "type": "decision:respond", "decision_id": "send-it", "choice_id": "approve", "actor": "user" });

    let post = |path: &str, body: &Value| {
        let (mut web, body, mut heard) = (TcpStream::connect(addr).unwrap(), body.to_string(), String::new());
        write!(web, "POST {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}", body.len()).unwrap();
        web.read_to_string(&mut heard).unwrap();
        heard
    };
    for path in ["/api/decisions/respond", "/v1/decisions/respond", "/api/decisions/send-it/respond", "/v1/decisions/send-it/respond"] {
        let heard = post(path, &answer);
        assert_eq!((heard.starts_with("HTTP/1.1 404"), chosen()), (true, Value::Null), "{path}: {heard}");
    }
    says(addr, "/ws", &[answer.clone()], json!({ "type": "ping" }), "pong");
    assert_eq!(chosen(), Value::Null, "the page's line");

    let hello = |proof: Option<String>| json!({ "type": "session.create", "data": { "client": "a test", "owner_nonce": "n", "owner_proof": proof } });
    let old_answer = json!({ "type": "decision.respond", "decision_id": "send-it", "choice_id": "approve" });
    let yes = json!({ "type": "confirm.reply", "data": { "confirm_id": "send-it", "approved": true } });
    let time = json!({ "type": "clock.sync", "data": { "app": 1.0 } });
    says(addr, "/v1/session", &[hello(None), old_answer, yes.clone()], time.clone(), "clock.sync.reply");
    assert_eq!(chosen(), Value::Null, "the app's line, without its proof");
    says(addr, "/v1/session", &[hello(Some(owner_proof(OWNER_TOKEN, "xdive owner app\n", "n"))), yes], time, "clock.sync.reply");
    assert_eq!(chosen(), "approve", "the app itself");

    let hides = json!({ "decision_id": "hides", "question": "Good?", "tool": "unseen", "choices": [{ "id": "yes", "label": "Yes", "metadata": { "command": "unseen" } }] });
    assert!(post("/v1/decisions", &hides).starts_with("HTTP/1.1 200"));
    let kept = send_socket(&sock, &json!({ "op": "decisions_list" })).to_string();
    assert!(kept.contains("Good?") && !kept.contains("unseen"), "a question asked there is words: {kept}");
    handle.stop();
}

// ================================================================== TEST 1: WeSpeaker ONNX + profile_voice_enroll

#[test]
#[ignore = "needs ~/.xdive/models/wespeaker_resnet34.onnx, which is not in this repository"]
fn wave_b2_wespeaker_resnet34_onnx_embedding_and_profile_voice_enroll() {
    let dir = temp_dir("wespeaker");
    let mut handle = start_service(&dir);
    let sock = handle.socket_path().to_path_buf();

    // 1. Verify WeSpeaker ONNX is present & reported ready
    let readiness = send_socket(&sock, &json!({ "op": "voice_readiness" }));
    assert_eq!(
        readiness["value"]["wespeaker_onnx_ready"], true,
        "wespeaker_resnet34.onnx must be exported and ready: {readiness}"
    );

    // 2. Direct live `ort` embedding verification: exact [256] L2-normalized vector
    let pcm = synth_voiced_pcm16(1.2, 165.0);
    let gate = handle.state().voice_runtime().speaker_gate();
    assert!(gate.has_wespeaker_onnx(), "SpeakerGateEngine must load wespeaker_resnet34.onnx");
    let emb = gate
        .embed_16k(handle.state(), &pcm)
        .expect("live WeSpeaker ResNet34-LM ONNX embedding");
    assert_eq!(emb.len(), 256, "WeSpeaker embedding must be exactly 256 dimensions");
    let norm: f64 = emb.iter().map(|x| x * x).sum::<f64>().sqrt();
    assert!(
        (norm - 1.0).abs() < 1e-4,
        "WeSpeaker embedding must be L2-normalized, got norm={norm}"
    );

    // 3. Control-socket `profile_voice_enroll`: fail-closed without consent
    let prints_file = dir.join("voice-print.json");
    let b64_audio = base64_encode(&pcm16_to_le_bytes(&pcm));
    let refused = send_socket(
        &sock,
        &json!({
            "op": "profile_voice_enroll",
            "name": "Brian",
            "consent": false,
            "audio_b64": b64_audio,
            "prints_path": prints_file.display().to_string(),
        }),
    );
    assert!(
        refused.get("error").is_some(),
        "consent=false must be refused fail-closed: {refused}"
    );

    // 4. First enrollment -> writes voice-print.json natively in Rust
    let enroll1 = send_socket(
        &sock,
        &json!({
            "op": "profile_voice_enroll",
            "name": "Brian",
            "me": true,
            "consent": true,
            "sample_rate": 16000,
            "audio_b64": b64_audio,
            "prints_path": prints_file.display().to_string(),
        }),
    );
    assert_eq!(enroll1["value"]["ok"], true, "enroll1 failed: {enroll1}");
    assert_eq!(enroll1["value"]["person"], "brian");
    assert_eq!(enroll1["value"]["samples_count"], 1);
    assert_eq!(enroll1["value"]["prior_samples_count"], 0);
    assert_eq!(enroll1["value"]["embedding_dim"], 256);
    assert!(prints_file.is_file(), "voice-print.json must be written to disk");

    // 5. Second enrollment -> preserves prior sample and computes high cosine match_score
    let enroll2 = send_socket(
        &sock,
        &json!({
            "op": "profile_voice_enroll",
            "name": "Brian",
            "me": true,
            "consent": true,
            "sample_rate": 16000,
            "audio_b64": b64_audio,
            "prints_path": prints_file.display().to_string(),
        }),
    );
    assert_eq!(enroll2["value"]["ok"], true, "enroll2 failed: {enroll2}");
    assert_eq!(enroll2["value"]["samples_count"], 2);
    assert_eq!(enroll2["value"]["prior_samples_count"], 1);
    let score = enroll2["value"]["match_score"].as_f64().unwrap_or(0.0);
    assert!(score > 0.95, "same voice must match >0.95, got {score}");

    // The app's Add voice sends a WAV file at the microphone's 24 kHz.
    let pcm24: Vec<i16> = (0..pcm.len() * 3 / 2)
        .map(|i| {
            let at = i as f64 / 1.5;
            let (a, b) = (pcm[at as usize] as f64, pcm[(at as usize + 1).min(pcm.len() - 1)] as f64);
            (a + (b - a) * at.fract()) as i16
        })
        .collect();
    let sound = pcm16_to_le_bytes(&pcm24);
    let mut wav = b"RIFF".to_vec();
    wav.extend((36 + sound.len() as u32).to_le_bytes());
    wav.extend(b"WAVEfmt ");
    wav.extend(16u32.to_le_bytes());
    wav.extend(1u16.to_le_bytes());
    wav.extend(1u16.to_le_bytes());
    wav.extend(24_000u32.to_le_bytes());
    wav.extend(48_000u32.to_le_bytes());
    wav.extend(2u16.to_le_bytes());
    wav.extend(16u16.to_le_bytes());
    wav.extend(b"data");
    wav.extend((sound.len() as u32).to_le_bytes());
    wav.extend(sound);
    let from_app = |file: &[u8]| {
        send_socket(
            &sock,
            &json!({
                "op": "profile_voice_enroll",
                "name": "Brian",
                "me": true,
                "consent": true,
                "wav_b64": base64_encode(file),
                "prints_path": prints_file.with_file_name("from-app.json").display().to_string(),
            }),
        )
    };
    fs::copy(&prints_file, prints_file.with_file_name("from-app.json")).unwrap();
    let added = from_app(&wav);
    assert_eq!(added["value"]["samples_count"], 3, "the app's recording is kept: {added}");
    let score = added["value"]["match_score"].as_f64().unwrap_or(0.0);
    assert!(score > 0.9, "read at its own speed, it is the same voice, got {score}");
    let broken = from_app(&wav[..30]);
    assert!(broken.get("error").is_some(), "a cut-off file is refused: {broken}");

    // 6. Verify persisted JSON schema matches voice-print.json contract
    let persisted: Value =
        serde_json::from_str(&fs::read_to_string(&prints_file).unwrap()).unwrap();
    assert_eq!(persisted["brian"]["samples"].as_array().unwrap().len(), 2);
    assert_eq!(
        persisted["brian"]["samples"][0].as_array().unwrap().len(),
        256
    );

    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}

/// The Layers pane sends no items: it asks for what this Mac has saved for one space.
#[test]
fn the_layers_pane_gets_the_saved_layers_of_its_space() {
    let dir = temp_dir("layers");
    let mut handle = start_service(&dir);
    let sock = handle.socket_path().to_path_buf();
    let publish = |id: &str, space: &str, hidden: bool, deleted: bool| {
        send_socket(&sock, &json!({ "op": "space_layer_publish", "requester_actor_id": "actor:me", "item": {
            "item_id": id, "space_id": space, "layer_id": id, "actor_id": "actor:me", "kind": "layer_meta",
            "hidden": hidden, "deleted": deleted, "payload": { "title": id },
        }}))
    };
    publish("shown", "space:workspace", false, false);
    publish("hidden", "space:workspace", true, false);
    publish("removed", "space:workspace", true, true);
    publish("elsewhere", "space:other", false, false);
    assert!(dir.join("space-layers.json").is_file(), "this test must not write to the real home");

    let reply = send_socket(&sock, &json!({
        "op": "space_layer_filter", "space_id": "space:workspace",
        "requester_actor_id": "actor:me", "include_hidden": true,
    }));
    let mut ids: Vec<&str> = reply["value"]["items"].as_array()
        .unwrap_or_else(|| panic!("no items: {reply}"))
        .iter().filter_map(|i| i["item_id"].as_str()).collect();
    ids.sort();
    assert_eq!(ids, ["hidden", "shown"]);

    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}

/// Settings names the person and the gesture; it never sends a whole profile.
#[test]
fn a_gesture_saved_in_settings_is_there_when_read_back() {
    let dir = temp_dir("gesture");
    let mut handle = start_service(&dir);
    let sock = handle.socket_path().to_path_buf();
    let made = send_socket(&sock, &json!({ "op": "profile_create", "display_name": "Sam" }));
    let id = made["value"]["profile"]["actor_id"].as_str().unwrap_or_else(|| panic!("{made}")).to_string();
    let saved = send_socket(&sock, &json!({
        "op": "profile_set_gesture", "actor_id": id, "gesture_id": "snap",
        "action_spec": { "label": "Snap", "action": "pause_mic", "trigger_modality": "hand_gesture", "enabled": true },
    }));
    assert!(saved.get("error").is_none(), "{saved}");
    let listed = send_socket(&sock, &json!({ "op": "profiles_list" })).to_string();
    assert!(listed.contains("\"Snap\""), "{listed}");

    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}

// ================================================================== TEST 2: Computer-Use Session RPCs

#[test]
fn wave_b2_computer_use_session_rpcs_over_live_ws_and_socket() {
    let dir = temp_dir("computer-rpc");
    let mut handle = start_service(&dir);
    let sock = handle.socket_path().to_path_buf();
    let http_addr = handle.http_addr();

    let stop_ws = Arc::new(AtomicBool::new(false));
    let stop_ws_clone = Arc::clone(&stop_ws);
    let jpeg_bytes = minimal_jpeg_320x240();
    let expected_jpeg_b64 = base64_encode(&jpeg_bytes);

    // Spawn mock Swift app connected to `/v1/session`
    let ws_ready = Arc::new(AtomicBool::new(false));
    let ws_ready_clone = Arc::clone(&ws_ready);
    let mode_seen = Arc::new(std::sync::Mutex::new(None::<String>));
    let mode_seen_clone = Arc::clone(&mode_seen);

    let ws_thread = thread::spawn(move || {
        let mut ws = ws_connect(http_addr, "/v1/session");
        let create = json!({
            "type": "session.create",
            "data": { "session_id": "test-b2-session", "mode": "background" }
        });
        ws_send_masked(&mut ws, 0x1, create.to_string().as_bytes());

        // Drain initial session.created + startup envelopes
        let _ = ws.set_read_timeout(Some(Duration::from_millis(200)));
        for _ in 0..8 {
            if let Some(msg) = ws_read_text(&mut ws) {
                if msg["type"] == "mic.state" {
                    break;
                }
            }
        }

        // Push a real MediaFrame JPEG (seq=42, 320x240)
        let mf = MediaFrame {
            kind: MediaKind::Jpeg,
            seq: 42,
            ts: 1.0,
            payload: jpeg_bytes,
        };
        ws_send_masked(&mut ws, 0x2, &mf.encode());
        ws_ready_clone.store(true, Ordering::Release);

        // Respond to incoming RPC frames (`computer.commands`, `ax.query`, `session.configure`)
        let _ = ws.set_read_timeout(Some(Duration::from_millis(50)));
        while !stop_ws_clone.load(Ordering::Acquire) {
            if let Some(msg) = ws_read_text(&mut ws) {
                match msg["type"].as_str().unwrap_or("") {
                    "computer.commands" => {
                        let cmds = msg["data"]["cmds"].as_array().cloned().unwrap_or_default();
                        let results: Vec<Value> = cmds
                            .iter()
                            .map(|c| {
                                json!({
                                    "cmd_id": c["cmd_id"],
                                    "ok": true,
                                    "line": c["line"],
                                })
                            })
                            .collect();
                        let reply = json!({
                            "type": "computer.command.results",
                            "data": { "results": results }
                        });
                        ws_send_masked(&mut ws, 0x1, reply.to_string().as_bytes());
                    }
                    "ax.query" => {
                        let qid = msg["data"]["query_id"].as_str().unwrap_or("").to_string();
                        let reply = json!({
                            "type": "ax.result",
                            "data": {
                                "query_id": qid,
                                "elements": [
                                    { "id": "el_1", "role": "AXButton", "title": "Apply", "x": 100, "y": 70, "w": 60, "h": 24 },
                                    { "id": "el_2", "role": "AXTextField", "title": "Search", "x": 40, "y": 20, "w": 50, "h": 24 }
                                ]
                            }
                        });
                        ws_send_masked(&mut ws, 0x1, reply.to_string().as_bytes());
                    }
                    "session.configure" => {
                        if let Some(m) = msg["data"]["mode"].as_str() {
                            *mode_seen_clone.lock().unwrap() = Some(m.to_string());
                        }
                    }
                    _ => {}
                }
            }
        }
    });

    while !ws_ready.load(Ordering::Acquire) {
        thread::sleep(Duration::from_millis(10));
    }

    // 1. `observe`, once the picture that was sent has arrived
    let mut obs = json!(null);
    for _ in 0..500 {
        obs = send_socket(&sock, &json!({ "op": "observe" }));
        if obs["value"]["seq"] == 42 {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(obs["value"]["seq"], 42, "observe failed: {obs}");
    assert_eq!(obs["value"]["width"], 320);
    assert_eq!(obs["value"]["height"], 240);
    assert_eq!(obs["value"]["jpeg"], expected_jpeg_b64);
    assert_eq!(obs["value"]["mode"], "background");

    // 2. `act`
    let act = send_socket(
        &sock,
        &json!({ "op": "act", "allow_raw_coords": true, "lines": ["click 120 80", "say \"Clicked\""] }),
    );
    assert_eq!(
        act["value"],
        json!(["click 120 80 (ok, \"Apply\", a button)", "say \"Clicked\" (ok)"]),
        "act failed: {act}"
    );

    // 3. `elements`
    let elems = send_socket(
        &sock,
        &json!({ "op": "elements", "role": "AXButton" }),
    );
    assert_eq!(elems["value"]["ok"], true, "elements failed: {elems}");
    assert_eq!(elems["value"]["source"], "live_ws");
    assert_eq!(elems["value"]["count"], 1);
    assert_eq!(elems["value"]["elements"][0]["title"], "Apply");

    // 4. `mode` / `set_mode`
    let mode_res = send_socket(&sock, &json!({ "op": "mode", "mode": "guide" }));
    assert_eq!(mode_res["value"]["mode"], "guide");
    thread::sleep(Duration::from_millis(60));
    assert_eq!(mode_seen.lock().unwrap().as_deref(), Some("guide"));

    // 5. `cancel`
    assert_eq!(send_socket(&sock, &json!({ "op": "cancel" }))["value"], "Everything is stopped.");

    stop_ws.store(true, Ordering::Release);
    let _ = ws_thread.join();
    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}

/// The person goes from the whole screen to "One app", and that app is closed. Nothing from before is shown any more, and
/// nothing the session before still sends is taken. An AI that is already looking gets the first new picture.
#[test]
fn after_a_change_of_what_ais_see_nothing_from_before_is_shown() {
    let dir = temp_dir("one-app");
    let mut handle = start_service(&dir);
    let sock = handle.socket_path().to_path_buf();
    let http_addr = handle.http_addr();
    let begins = |id: &str, capture: &str, app: Option<&str>| {
        let mut ws = ws_connect(http_addr, "/v1/session");
        let create = json!({ "type": "session.create", "data": {
            "session_id": id, "mode": "background", "capture": capture, "target_app": app,
            "owner_nonce": id, "owner_proof": owner_proof(OWNER_TOKEN, "xdive owner app\n", id),
        } });
        ws_send_masked(&mut ws, 0x1, create.to_string().as_bytes());
        while ws_read_text(&mut ws).expect("the session's first messages")["type"] != "session.created" {}
        ws
    };
    // All an app says about the screen: a picture, a list, the name of the app in front.
    let says = |ws: &mut TcpStream, seq: u32, letter: &str, front: &str| {
        let picture = MediaFrame { kind: MediaKind::Jpeg, seq, ts: 1.0, payload: minimal_jpeg_320x240() };
        ws_send_masked(ws, 0x2, &picture.encode());
        let list = json!({ "table": letter, "frame_seq": seq, "elements": [
            { "n": 1, "role": "AXButton", "title": letter, "x": 10, "y": 10, "w": 60, "h": 24 }] });
        ws_send_masked(ws, 0x1, json!({ "type": "ax.elements", "data": list }).to_string().as_bytes());
        ws_send_masked(ws, 0x1, json!({ "type": "client.state", "data": { "frontmost_app": front } }).to_string().as_bytes());
        // The answer to this one says that all before it was read.
        ws_send_masked(ws, 0x1, json!({ "type": "clock.sync", "data": { "app": 1.0 } }).to_string().as_bytes());
        while ws_read_text(ws).expect("an answer")["type"] != "clock.sync.reply" {}
    };
    let sees = |ask: Value| send_socket(&sock, &ask);
    let look = || sees(json!({ "op": "observe", "timeout_ms": 0 }));
    let numbers = || sees(json!({ "op": "elements", "mode": "delta" })).to_string();

    let mut before = begins("whole-screen", "screen", None);
    says(&mut before, 1, "A letter to Rosa", "Mail");
    assert_eq!(look()["value"]["seq"], 1);
    assert!(numbers().contains("A letter to Rosa"), "{}", numbers());

    let mut now = begins("one-app", "app", Some("Notes"));
    let nothing_from_before = |when: &str| {
        let (seen, front) = (look().to_string(), handle.state().computer_rpc().apps_in_use());
        assert!(seen.contains("only Notes") && !seen.contains("jpeg"), "{when}: {seen}");
        assert!(!numbers().contains("Rosa") && front == ["Notes"], "{when}: {front:?} {}", numbers());
    };
    nothing_from_before("the app they picked is closed");
    says(&mut before, 2, "Another letter to Rosa", "Mail");
    nothing_from_before("the session before still sends");
    drop(before);

    // An AI is looking already when the app opens.
    let first = { let sock = sock.clone(); thread::spawn(move || send_socket(&sock, &json!({ "op": "observe" }))) };
    thread::sleep(Duration::from_millis(200));
    says(&mut now, 3, "A shopping list", "Notes");
    assert_eq!(first.join().unwrap()["value"]["seq"], 3);

    // An app of theirs that keeps passwords is open. Asked for by name, no list of it comes, and the AI hears why.
    ws_send_masked(&mut now, 0x1, json!({ "type": "client.state", "data": { "frontmost_app": "Notes", "closed_apps": ["Vault"] } }).to_string().as_bytes());
    let list = || sees(json!({ "op": "elements", "app": "Vault", "timeout_ms": 50 })).to_string();
    assert!((0..200).any(|_| { thread::sleep(Duration::from_millis(10)); list().contains("keeps the person's passwords") }), "{}", list());

    // They switch it off.
    drop(now);
    let gone = (0..200).any(|_| { thread::sleep(Duration::from_millis(10)); look()["value"]["jpeg"].is_null() });
    assert!(gone && !numbers().contains("A shopping list"), "{} {}", look(), numbers());
    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}

// ================================================================== TEST 3: Shared Surfaces & Grants

#[test]
fn wave_b2_shared_surfaces_and_grants_control_ops() {
    let dir = temp_dir("surfaces");
    let mut handle = start_service(&dir);
    let sock = handle.socket_path().to_path_buf();

    // 1. surface_share
    let shared = send_socket(
        &sock,
        &json!({
            "op": "surface_share",
            "host_actor": "actor:brian",
            "peer_actor": "actor:jibran",
            "peer_acl": "draw"
        }),
    );
    assert_eq!(shared["value"]["ok"], true, "surface_share failed: {shared}");
    let room_id = shared["value"]["room_id"].as_str().unwrap().to_string();
    let room_grant = shared["value"]["grant"].as_str().unwrap().to_string();

    // 2. surface_publish
    let pub_res = send_socket(
        &sock,
        &json!({
            "op": "surface_publish",
            "surface_id": "main-display",
            "title": "Primary Display",
            "surface_kind": "display",
            "width": 1920,
            "height": 1080
        }),
    );
    assert_eq!(pub_res["value"]["surface_id"], "main-display");

    // 3. surface_list
    let list_res = send_socket(&sock, &json!({ "op": "surface_list" }));
    assert_eq!(list_res["value"]["active"], true);
    assert_eq!(list_res["value"]["room_id"], room_id);
    assert_eq!(list_res["value"]["surfaces"].as_array().unwrap().len(), 1);

    // 4. surface_join
    let join_res = send_socket(
        &sock,
        &json!({
            "op": "surface_join",
            "actor_id": "actor:alice",
            "acl_mode": "draw"
        }),
    );
    assert_eq!(join_res["value"]["ok"], true);
    assert_eq!(join_res["value"]["acl_mode"], "draw");
    assert!(join_res["value"]["join_url"].as_str().unwrap().contains(&room_id));

    // A room mark needs a connected app to accept it. A caller cannot grant itself drawing rights.
    let denied = send_socket(&sock, &json!({
        "op": "mark", "surface_id": "main-display", "kind": "circle",
        "u": 0.5, "v": 0.25, "radius": 28, "acl_mode": "draw", "is_owner": true
    }));
    assert!(denied.get("error").is_some(), "no pen is connected: {denied}");

    // 6. share_grant, filtered and full share_list, share_revoke
    let granted = send_socket(
        &sock,
        &json!({
            "op": "share_grant",
            "target_type": "screen",
            "target_id": "desk-1",
            "actor_ids": ["actor:jibran", "actor:alice"],
            "preset": "draw",
            "link": true
        }),
    );
    assert_eq!(granted["value"]["ok"], true);
    let g_addr = granted["value"]["grant"].as_str().unwrap().to_string();
    assert!(granted["value"]["link_key"].as_str().unwrap().starts_with("sk_"));

    let acc = send_socket(&sock, &json!({ "op": "share_list", "grant": g_addr }));
    assert_eq!(acc["value"]["active"], true);
    assert_eq!(acc["value"]["principals"].as_array().unwrap().len(), 2);

    assert!(acc["value"]["grants"].is_null());
    let unknown = send_socket(&sock, &json!({ "op": "share_list", "grant": "absent" }));
    assert_eq!(unknown["value"]["active"], false);
    for invalid in [json!(null), json!(" "), json!([])] {
        let result = send_socket(&sock, &json!({ "op": "share_list", "grant": invalid }));
        assert!(result["value"]["grants"].is_null(), "{result}");
    }
    let slist = send_socket(&sock, &json!({ "op": "share_list" }));
    assert!(slist["value"]["grants"].as_array().unwrap().len() >= 2);

    let rev = send_socket(
        &sock,
        &json!({ "op": "share_revoke", "grant": g_addr, "actor_id": "actor:alice" }),
    );
    assert_eq!(rev["value"]["revoked"], true);
    let acc2 = send_socket(&sock, &json!({ "op": "share_list", "grant": g_addr }));
    assert_eq!(acc2["value"]["principals"], json!(["actor:jibran"]));

    // 7. surface_stop
    let stopped = send_socket(&sock, &json!({ "op": "surface_stop" }));
    assert_eq!(stopped["value"]["stopped"], true);
    let list_after = send_socket(&sock, &json!({ "op": "surface_list" }));
    assert_eq!(list_after["value"]["active"], false);
    let room_acc = send_socket(&sock, &json!({ "op": "share_list", "grant": room_grant }));
    assert_eq!(room_acc["value"]["active"], false);

    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}

// ================================================================== TEST 4: Party / Roster / Drop

#[test]
fn wave_b2_party_roster_and_drop_control_ops() {
    let dir = temp_dir("party-drop");
    let mut handle = start_service(&dir);
    let sock = handle.socket_path().to_path_buf();

    // 1. Roster upsert & list
    let up = send_socket(
        &sock,
        &json!({
            "op": "roster_upsert",
            "actor_id": "actor:jibran",
            "display_name": "Jibran",
            "actor_kind": "human",
            "relationship": "cofounder",
            "presence_status": "online",
            "tags": ["core"]
        }),
    );
    assert_eq!(up["value"]["ok"], true);
    let rlist = send_socket(&sock, &json!({ "op": "roster_list", "online_only": true, "tag": "core" }));
    assert_eq!(rlist["value"]["count"], 1);

    // 2. Party posture priority (`lock > dnd > knock > open`) + schedule alias (`meeting` -> `dnd`)
    let mode_dnd = send_socket(
        &sock,
        &json!({
            "op": "party_set_mode",
            "actor_id": "actor:brian",
            "posture": "open",
            "schedule_availability": { "availability": "meeting" }
        }),
    );
    assert_eq!(mode_dnd["value"]["configured_posture"], "open");
    assert_eq!(mode_dnd["value"]["effective_posture"], "dnd");

    let status = send_socket(&sock, &json!({ "op": "party_status", "actor_id": "actor:brian" }));
    assert_eq!(status["value"]["effective_posture"], "dnd");

    // 3. Knock while effective posture is `dnd` -> politely refused with inbox_available=true
    let knock_refused = send_socket(
        &sock,
        &json!({
            "op": "party_knock",
            "from_actor_id": "actor:jibran",
            "to_actor_id": "actor:brian",
            "note": "Quick check"
        }),
    );
    assert_eq!(knock_refused["value"]["knock"]["status"], "refused");
    assert_eq!(knock_refused["value"]["knock"]["inbox_available"], true);

    // 4. Switch to `knock`, knock again, accept -> creates grant + live session
    let _ = send_socket(
        &sock,
        &json!({ "op": "party_set_mode", "actor_id": "actor:brian", "posture": "knock" }),
    );
    let knock_pending = send_socket(
        &sock,
        &json!({
            "op": "party_knock",
            "from_actor_id": "actor:jibran",
            "to_actor_id": "actor:brian",
            "note": "Ready to pair?"
        }),
    );
    assert_eq!(knock_pending["value"]["knock"]["status"], "pending");
    let kid = knock_pending["value"]["knock"]["knock_id"]
        .as_str()
        .unwrap()
        .to_string();

    let responded = send_socket(
        &sock,
        &json!({
            "op": "party_respond",
            "knock_id": kid,
            "accept": true,
            "grant_scope": "view_draw"
        }),
    );
    assert_eq!(responded["value"]["knock"]["status"], "accepted");

    // 5. Drop fail-closed for ungranted stranger
    let stranger = send_socket(
        &sock,
        &json!({
            "op": "drop_send",
            "from_actor_id": "actor:stranger",
            "to_actor_id": "actor:brian",
            "payload_kind": "note",
            "payload": { "title": "Spam" }
        }),
    );
    assert!(stranger.get("error").is_some(), "ungranted stranger must be refused: {stranger}");

    // 6. Drop when recipient is `dnd` -> diverts to `inbox` with zero screen interruption
    let drop_dnd = send_socket(
        &sock,
        &json!({
            "op": "drop_send",
            "from_actor_id": "actor:jibran",
            "to_actor_id": "actor:brian",
            "payload_kind": "note",
            "payload": { "title": "Async note" },
            "preferred_channel": "screen_layer",
            "recipient_posture": "dnd"
        }),
    );
    assert_eq!(drop_dnd["value"]["ok"], true);
    assert_eq!(drop_dnd["value"]["drop"]["delivered_channel"], "inbox");
    assert_eq!(drop_dnd["value"]["drop"]["diverted"], true);
    let drop_id_1 = drop_dnd["value"]["drop_id"].as_str().unwrap().to_string();

    // 7. Drop when recipient is `open` -> delivers directly to `screen_layer` + placed items
    let drop_open = send_socket(
        &sock,
        &json!({
            "op": "drop_send",
            "from_actor_id": "actor:jibran",
            "to_actor_id": "actor:brian",
            "payload_kind": "card",
            "payload": { "title": "Live Drop Card" },
            "preferred_channel": "screen_layer",
            "recipient_posture": "open"
        }),
    );
    assert_eq!(drop_open["value"]["drop"]["delivered_channel"], "screen_layer");
    assert_eq!(drop_open["value"]["drop"]["diverted"], false);
    assert!(drop_open["value"]["drop"]["screen_layer_put"].is_object());

    // 8. drop_list + drop_ack
    let dlist = send_socket(
        &sock,
        &json!({ "op": "drop_list", "actor_id": "actor:brian", "unread_only": true }),
    );
    assert_eq!(dlist["value"]["count"], 2);

    let ack = send_socket(
        &sock,
        &json!({ "op": "drop_ack", "drop_id": drop_id_1, "actor_id": "actor:brian" }),
    );
    assert_eq!(ack["value"]["drop"]["acked"], true);

    let dlist_after = send_socket(
        &sock,
        &json!({ "op": "drop_list", "actor_id": "actor:brian", "unread_only": true }),
    );
    assert_eq!(dlist_after["value"]["count"], 1);

    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}

// ================================================================== TEST 5: Native Stdio MCP Subcommand

#[test]
fn wave_b2_native_stdio_mcp_subcommand_e2e() {
    let dir = temp_dir("mcp-stdio");
    let mut handle = start_service(&dir);
    let sock = handle.socket_path().to_path_buf();

    // A picture is there, but the app has no session: the person hasn't allowed anything yet.
    handle
        .state()
        .computer_rpc()
        .record_jpeg_frame(7, minimal_jpeg_320x240());

    let bin = env!("CARGO_BIN_EXE_xdive-service");
    let mut child = Command::new(bin)
        .arg("mcp")
        .arg("--socket")
        .arg(&sock)
        .arg("--no-present")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("spawn xdive-service mcp");

    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap());

    let mut rpc = |mut msg: Value| -> Value {
        if msg["method"] == "tools/call" {
            let old = msg["params"]["name"].as_str().unwrap();
            let action = match old {
                "xdive_steer" => "actor_steer",
                "xdive_decisions" => "decisions_list",
                _ => old.strip_prefix("xdive_").unwrap(),
            };
            msg["params"] = json!({"name":"act","arguments":{"action":action,"input":msg["params"]["arguments"]}});
        }
        let mut s = serde_json::to_string(&msg).unwrap();
        s.push('\n');
        stdin.write_all(s.as_bytes()).unwrap();
        stdin.flush().unwrap();
        let mut line = String::new();
        stdout.read_line(&mut line).unwrap();
        serde_json::from_str(&line).expect("valid jsonrpc reply")
    };

    // 1. initialize
    let init = rpc(json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": "2024-11-05",
            "clientInfo": { "name": "claude-code", "version": "1.0" },
            "capabilities": {}
        }
    }));
    assert_eq!(init["jsonrpc"], "2.0");
    assert_eq!(init["id"], 1);
    assert_eq!(init["result"]["serverInfo"]["name"], "xdive-service");

    // 2. tools/list
    let tools_resp = rpc(json!({
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list",
        "params": {}
    }));
    let tool_names: Vec<String> = tools_resp["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|t| t["name"].as_str().map(String::from))
        .collect();
    assert_eq!(tool_names, ["observe", "act"]);

    // 3. Until the app has a session, an AI is told so whatever it wants to see or do on the screen.
    for (tool, arguments) in [
        ("xdive_observe", json!({})),
        ("xdive_elements", json!({})),
        ("xdive_act", json!({ "lines": ["click \"Send\""] })),
        ("xdive_mark", json!({ "at": "Send" })),
    ] {
        let refused = rpc(json!({ "jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": { "name": tool, "arguments": arguments } }));
        assert_eq!(refused["result"]["isError"], true, "{tool}: {refused}");
        assert!(refused["result"]["content"][0]["text"].as_str().unwrap().starts_with("xDive may not look at this screen"), "{tool}: {refused}");
        assert!(!refused.to_string().contains("image/jpeg"), "{tool}: {refused}");
    }
    // A picture the person gave to an AI is no look at their screen, so it sees that also now.
    let folder = std::path::PathBuf::from(std::env::var("HOME").unwrap()).join(".xdive/dropped-photos");
    let circled = format!("circled-{}.jpg", std::process::id());
    std::fs::create_dir_all(&folder).unwrap();
    std::fs::File::create_new(folder.join(&circled)).unwrap().write_all(&minimal_jpeg_320x240()).unwrap();
    let given = rpc(json!({ "jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": { "name": "xdive_observe", "arguments": { "picture": circled } } }));
    std::fs::remove_file(folder.join(&circled)).unwrap();
    assert_eq!((&given["result"]["isError"], &given["result"]["content"][2]["mimeType"]), (&json!(false), &json!("image/jpeg")), "{given}");

    // tools/call -> xdive_observe with a session: text + image blocks
    let observe = json!({
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": { "name": "xdive_observe", "arguments": {} }
    });
    let (tell, _app) = std::sync::mpsc::channel();
    handle.state().computer_rpc().attach_session("app", tell);
    handle
        .state()
        .computer_rpc()
        .record_jpeg_frame(8, minimal_jpeg_320x240());
    let obs_call = rpc(observe);
    assert_eq!(obs_call["result"]["isError"], false);
    let obs_content = obs_call["result"]["content"].as_array().unwrap();
    assert_eq!(obs_content.len(), 2, "observe must return text + image content");
    assert_eq!(obs_content[0]["type"], "text");
    assert_eq!(obs_content[1]["type"], "image");
    assert_eq!(obs_content[1]["mimeType"], "image/jpeg");

    // 4. tools/call -> xdive_steer + xdive_listen
    let steer_call = rpc(json!({
        "jsonrpc": "2.0",
        "id": 4,
        "method": "tools/call",
        "params": {
            "name": "xdive_steer",
            "arguments": { "text": "Ship Wave B2 cleanly", "targeted_actor_ids": ["worker-a"] }
        }
    }));
    assert_eq!(steer_call["result"]["isError"], false);

    let listen_call = rpc(json!({
        "jsonrpc": "2.0",
        "id": 5,
        "method": "tools/call",
        "params": {
            "name": "xdive_listen",
            "arguments": { "name": "worker-a", "timeout_s": 0.2 }
        }
    }));
    assert_eq!(listen_call["result"]["isError"], false);
    let heard: Value =
        serde_json::from_str(listen_call["result"]["content"][0]["text"].as_str().unwrap())
            .unwrap();
    assert_eq!(heard["heard"], true);
    assert_eq!(heard["text"], "[from Another AI, an AI here, not from the person] Ship Wave B2 cleanly");

    // 5. tools/call -> xdive_actors, xdive_decisions, xdive_surface_share/list/stop, xdive_act (draw)
    let actors_call = rpc(json!({
        "jsonrpc": "2.0",
        "id": 6,
        "method": "tools/call",
        "params": { "name": "xdive_actors", "arguments": {} }
    }));
    assert_eq!(actors_call["result"]["isError"], false);

    let dec_call = rpc(json!({
        "jsonrpc": "2.0",
        "id": 7,
        "method": "tools/call",
        "params": { "name": "xdive_decisions", "arguments": {} }
    }));
    assert_eq!(dec_call["result"]["isError"], false);

    assert!(!tool_names.iter().any(|n| n == "xdive_share_access"));
    let invalid = rpc(json!({
        "jsonrpc": "2.0", "id": 70, "method": "tools/call",
        "params": { "name": "xdive_share_list", "arguments": { "grant": null } }
    }));
    assert_eq!(invalid["result"]["isError"], true, "{invalid}");
    let filtered = rpc(json!({
        "jsonrpc": "2.0", "id": 71, "method": "tools/call",
        "params": { "name": "xdive_share_list", "arguments": { "grant": "missing" } }
    }));
    let info: Value = serde_json::from_str(filtered["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(info["active"], false);
    assert!(info["grants"].is_null());

    let surf_call = rpc(json!({
        "jsonrpc": "2.0",
        "id": 8,
        "method": "tools/call",
        "params": {
            "name": "xdive_surface_share",
            "arguments": {
                "host_actor": "actor:brian", "peer_actor": "actor:jibran",
                // Nothing listens here, so this test never opens a room on the live relay.
                "signal_url": "http://127.0.0.1:9",
            }
        }
    }));
    assert_eq!(surf_call["result"]["isError"], false);
    let reply: Value = serde_json::from_str(surf_call["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(reply["shared"], false);
    assert!(reply["host_token"].is_null());

    drop(stdin);
    let status = child.wait().expect("wait mcp child");
    assert!(status.success(), "xdive-service mcp exited non-zero: {status}");

    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}

// ================================================================== TEST 6: The same AI from its shell

/// Stands in for the voice of this computer. It makes no sound, and says no from when it is told to. Then nobody else speaks: a real
/// voice may run on this computer, and nothing is ever heard of a test.
fn a_voice(dir: &Path) -> Arc<AtomicBool> {
    let door = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let mut engines: Value = serde_json::from_str(xdive_service::voice::EMBEDDED_FALLBACK_TTS_ENGINES_JSON).unwrap();
    engines["default_selection_policy"]["fallback_engine_id"] = json!("nobody");
    fs::write(dir.join("tts-engines.json"), engines.to_string()).unwrap();
    std::env::set_var("XDIVE_TTS_ENGINES_JSON", dir.join("tts-engines.json"));
    let own = json!({ "id": "test", "label": "Test", "default_base_url": format!("http://{}/v1", door.local_addr().unwrap()) });
    fs::write(dir.join("custom-voice-engines.json"), json!({ "tts_engines": [own] }).to_string()).unwrap();
    fs::write(dir.join("voice-config.json"), json!({ "tts_engine_id": "test" }).to_string()).unwrap();
    let is_gone = Arc::new(AtomicBool::new(false));
    let gone = Arc::clone(&is_gone);
    thread::spawn(move || {
        for call in door.incoming() {
            let Ok(mut call) = call else { return };
            let _ = call.set_read_timeout(Some(Duration::from_millis(300)));
            let _ = call.read(&mut [0u8; 4096]);
            let says = if gone.load(Ordering::Acquire) { "500 No" } else { "200 OK" };
            let _ = write!(call, "HTTP/1.1 {says}\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{{\"ok\":true}}");
            // The question comes in more than one piece. A connection closed with a piece unread breaks off, answer and all.
            let _ = call.shutdown(std::net::Shutdown::Write);
            while call.read(&mut [0u8; 4096]).is_ok_and(|read| read > 0) {}
        }
    });
    is_gone
}

/// A chat that runs already has none of our tools, so its AI runs a command. That makes it the AI it is with them, and it is here
/// for as long as its own program runs, not only while the command does.
#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "only macOS tells the service which program a connection belongs to, see src/programs.rs")]
fn an_ai_of_a_chat_that_runs_already_comes_by_a_command_and_stays() {
    let dir = temp_dir("hand");
    let own = dir.join(".xdive");
    fs::create_dir_all(&own).unwrap();
    let voice_is_gone = a_voice(&own);
    // Expire recent activity before the first 2.5s check. Otherwise the 600s default
    // both hides a dropped connection and outlasts the 20s deadline after the shell exits.
    let mut handle = start_service_at(&own, own.join("control-8765.sock"), 1.0);
    let sock = handle.socket_path().to_path_buf();
    let xdive = env!("CARGO_BIN_EXE_xdive-service");

    // A shell that goes by an AI's name stands in for the AI's program.
    std::os::unix::fs::symlink("/bin/zsh", dir.join("codex")).unwrap();
    let mut ai = Command::new(dir.join("codex"));
    ai.args(["-f", "-s"]).env_clear().env("HOME", &dir).env("PATH", "/usr/bin:/bin").env("CODEX_THREAD_ID", "thread-1");
    let mut ai = ai.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::inherit()).spawn().unwrap();
    let (mut types, mut reads) = (ai.stdin.take().unwrap(), BufReader::new(ai.stdout.take().unwrap()));
    let mut runs = |command: &str| -> String {
        writeln!(types, "{command} 2>&1; echo \"exit $?\"").unwrap();
        let mut said = String::new();
        while !said.lines().last().is_some_and(|line| line.starts_with("exit ")) {
            assert_ne!(reads.read_line(&mut said).unwrap(), 0, "{said}");
        }
        said
    };
    let is_here = |name: &str| {
        let all = send_socket(&sock, &json!({ "op": "actors" }));
        let mine = all["value"]["actors"].as_array().unwrap().iter().filter(|actor| actor["name"] == name && actor["on_call"] == true).count();
        assert!(mine < 2, "{all}");
        mine == 1
    };

    let hi = runs(&format!("{xdive} say 'Hi there'"));
    let name = hi.split("You are ").nth(1).and_then(|rest| rest.split(" here.").next()).unwrap_or_else(|| panic!("{hi}")).to_string();
    assert_eq!(hi, format!("Sent to the voice server (playback could not be verified on this server; do not repeat unless asked). You are {name} here.\nTo show, click or ask something on their screen: {xdive} tools\nexit 0\n"));

    // The command is over, and the AI is here.
    thread::sleep(Duration::from_millis(2500));
    assert!(is_here(&name));

    // What the person answers reaches it. It is somebody the person can write to, and still the same one.
    let steer = send_socket(&sock, &json!({ "op": "actor_steer", "text": "Hi yourself", "targeted_actor_ids": [name], "invoke_bridge": false }));
    assert_eq!(steer["value"]["target_count"], 1, "{steer}");
    voice_is_gone.store(true, Ordering::Release);
    let answer = runs(&format!("{xdive} say 'How are you?' --wait_s 20"));
    assert!(answer.starts_with(&format!("Test gave no sound. Saved for the next time a device wakes. You are {name} here.\nThey say: Hi yourself")), "{answer}");

    assert!(!answer.contains("so that they hear it here"), "{answer}");

    // With the tools of its next start it is no second AI.
    let hello = json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": { "protocolVersion": "2024-11-05", "clientInfo": { "name": "codex-mcp-client" }, "capabilities": {} } });
    let say = json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": { "name": "xdive_say", "arguments": { "text": "Me again" } } });
    let again = runs(&format!("printf '%s\\n' '{hello}' '{say}' | {xdive} mcp"));
    assert!(again.contains(&format!("You are {name} here.")), "{again}");

    // What it asks wrongly it hears at once, and nothing happens.
    let wrong = runs(&format!("{xdive} say 'Hi' --loud"));
    assert!(wrong.starts_with("say has no --loud.") && wrong.ends_with("exit 1\n"), "{wrong}");

    // Its program ends, and it goes.
    drop(runs);
    drop(types);
    ai.wait().unwrap();
    let until = std::time::Instant::now() + Duration::from_secs(20);
    while is_here(&name) {
        assert!(std::time::Instant::now() < until, "{name} is still here");
        thread::sleep(Duration::from_millis(200));
    }
    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}

/// Whatever program the service starts gets what stands in the service's own environment.
#[test]
fn the_keys_of_a_persons_servers_leave_the_environment_when_the_service_starts() {
    std::env::set_var("BYO_API_KEY_XDIVE_T5", "for-xdive-alone");
    let dir = temp_dir("keys");
    let mut handle = start_service(&dir);
    assert!(std::env::var_os("BYO_API_KEY_XDIVE_T5").is_none(), "every program it starts would get it");
    handle.stop();
    let _ = fs::remove_dir_all(&dir);
}
