//! A spoken reply is heard to its end, and the next question is answered.
//!
//! Real: /v1/session, voice detector, speech to text, speaker check, echo check, turn queue, reply code, and
//! voice-local-server/serve.mjs with its playback queue (`--playback mute` waits each sentence's length, no sound).
//! Stand-ins: the reply model (a local HTTP server with fixed text) and the voice (macOS `say` writing to a file).
//! Run it with scripts/test-voice-replies.sh, which gives it a throwaway HOME and its own ports.

use serde_json::{json, Value};
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use xdive_service::state::ServiceConfig;
use xdive_service::voice::audio_capture::{MediaFrame, MediaKind};
use xdive_service::ServiceHandle;

const OWNER: &str = "Samantha";
const APP: &str = "Daniel";
const QUESTION: &str = "Can you read the screen?";
const REPLY: &str = "Yes, I can see the screen. It shows a code editor with three open files. Tell me which one you want me to read first.";
const OTHER_QUESTION: &str = "What time is the tennis match tomorrow?";
const OTHER_REPLY: &str = "The match starts at four in the afternoon.";

static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

fn speech(voice: &str, text: &str) -> Vec<i16> {
    let out = std::env::temp_dir().join(format!("line-{}-{}.wav", std::process::id(), rand()));
    let ok = Command::new("/usr/bin/say")
        .args(["-v", voice, "-o"]).arg(&out).args(["--data-format=LEI16@16000", "--", text])
        .status().unwrap().success();
    assert!(ok, "say could not write {text:?}");
    let raw = std::fs::read(&out).unwrap();
    let _ = std::fs::remove_file(&out);
    let at = raw.windows(4).position(|w| w == b"data").unwrap() + 8;
    raw[at..].chunks_exact(2).map(|c| i16::from_le_bytes([c[0], c[1]])).collect()
}

fn rand() -> u32 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().subsec_nanos()
}

/// One HTTP request: method + path, body.
fn read_request(s: &mut TcpStream) -> Option<(String, Vec<u8>)> {
    let _ = s.set_read_timeout(Some(Duration::from_secs(10)));
    let mut raw = Vec::new();
    let mut buf = [0u8; 4096];
    loop {
        if let Some(at) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&raw[..at]).to_string();
            let len = head.lines()
                .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap_or(0)))
                .unwrap_or(0);
            if raw.len() >= at + 4 + len {
                let line = head.lines().next().unwrap_or("").to_string();
                let mut parts = line.split_whitespace();
                let route = format!("{} {}", parts.next().unwrap_or(""), parts.next().unwrap_or(""));
                return Some((route, raw[at + 4..at + 4 + len].to_vec()));
            }
        }
        match s.read(&mut buf) {
            Ok(0) | Err(_) => return None,
            Ok(n) => raw.extend_from_slice(&buf[..n]),
        }
    }
}

fn answer(s: &mut TcpStream, body: &str) {
    let _ = write!(s, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
}

/// One request the service made to the voice server, and what the voice server answered.
#[derive(Debug, Clone)]
struct Call { route: String, input: String, asked_at: f64, answered: Option<(f64, Value)> }

struct Room {
    started: Instant,
    service: ServiceHandle,
    server: Child,
    dir: PathBuf,
    mic: Arc<Mutex<VecDeque<i16>>>,
    echo: Arc<Mutex<VecDeque<i16>>>,
    heard: Arc<Mutex<Vec<String>>>,
    calls: Arc<Mutex<Vec<Call>>>,
    events: Arc<Mutex<Vec<(f64, Value)>>>,
    stop: Arc<AtomicBool>,
}

impl Drop for Room {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        let _ = self.server.kill();
        let _ = self.server.wait();
        self.service.stop();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

impl Room {
    fn open(replies: &[&str], hears_itself: bool) -> Room { Room::open_for(replies, hears_itself, true) }

    /// `known`: whether the person has saved a voiceprint.
    fn open_for(replies: &[&str], hears_itself: bool, known: bool) -> Room {
        let started = Instant::now();
        let stop = Arc::new(AtomicBool::new(false));
        let here = PathBuf::from(std::env::var("STAND_IN_SPEECH").expect("STAND_IN_SPEECH"));
        let repo = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().parent().unwrap();

        // The reply model.
        let model = TcpListener::bind("127.0.0.1:0").unwrap();
        let model_port = model.local_addr().unwrap().port();
        let heard = Arc::new(Mutex::new(Vec::new()));
        {
            let heard = Arc::clone(&heard);
            let replies: Vec<String> = replies.iter().map(|r| r.to_string()).collect();
            std::thread::spawn(move || for conn in model.incoming() {
                let Ok(mut s) = conn else { return };
                let Some((_, body)) = read_request(&mut s) else { continue };
                let v: Value = serde_json::from_slice(&body).unwrap_or_default();
                let said = v["messages"].as_array().and_then(|m| m.last()).and_then(|m| m["content"].as_str()).unwrap_or("").to_string();
                let mut h = heard.lock().unwrap();
                let reply = replies.get(h.len()).cloned().unwrap_or_else(|| "I have nothing more to say here.".into());
                h.push(said);
                drop(h);
                answer(&mut s, &json!({ "choices": [{ "message": { "content": reply } }] }).to_string());
            });
        }

        // The real voice server, playing nothing.
        let free = TcpListener::bind("127.0.0.1:0").unwrap();
        let server_port = free.local_addr().unwrap().port();
        drop(free);
        let rows = r#"echo '[{"id":"record:voice:test","label":"Test","engine":"kokoro","agents":"default"}]'"#;
        let server = Command::new(std::env::var("NODE").unwrap_or("node".into()))
            .arg(repo.join("tools/voice-local-server/serve.mjs"))
            .args(["--speech"]).arg(&here)
            .args(["--rows", rows, "--port", &server_port.to_string(), "--playback", "mute"])
            .stdout(Stdio::null()).stderr(Stdio::inherit()).spawn().unwrap();
        let up = Instant::now();
        while TcpStream::connect(("127.0.0.1", server_port)).is_err() {
            assert!(up.elapsed() < Duration::from_secs(60), "voice server did not start");
            std::thread::sleep(Duration::from_millis(100));
        }

        // Between them, a recorder: what the service asked, when, and what came back.
        let recorder = TcpListener::bind("127.0.0.1:0").unwrap();
        let voice_port = recorder.local_addr().unwrap().port();
        let calls: Arc<Mutex<Vec<Call>>> = Arc::new(Mutex::new(Vec::new()));
        {
            let calls = Arc::clone(&calls);
            std::thread::spawn(move || for conn in recorder.incoming() {
                let Ok(mut s) = conn else { return };
                let calls = Arc::clone(&calls);
                std::thread::spawn(move || {
                    let Some((route, body)) = read_request(&mut s) else { return };
                    let v: Value = serde_json::from_slice(&body).unwrap_or_default();
                    let at = {
                        let mut c = calls.lock().unwrap();
                        c.push(Call { route: route.clone(), input: v["input"].as_str().unwrap_or("").into(), asked_at: started.elapsed().as_secs_f64(), answered: None });
                        c.len() - 1
                    };
                    let Ok(mut up) = TcpStream::connect(("127.0.0.1", server_port)) else { return };
                    let _ = write!(up, "{route} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n", body.len());
                    let _ = up.write_all(&body);
                    let mut raw = Vec::new();
                    let _ = up.read_to_end(&mut raw);
                    let split = raw.windows(4).position(|w| w == b"\r\n\r\n").map(|p| p + 4).unwrap_or(raw.len());
                    calls.lock().unwrap()[at].answered = Some((started.elapsed().as_secs_f64(), serde_json::from_slice(&raw[split..]).unwrap_or(Value::Null)));
                    let _ = s.write_all(&raw);
                });
            });
        }

        // The service, reading its settings from this test's own folder. It knows no other voice: a real one may run on this Mac.
        let home = PathBuf::from(std::env::var("HOME").unwrap());
        assert!(home.starts_with("/tmp") || home.starts_with("/private/tmp"), "run with a throwaway HOME");
        let dir = PathBuf::from(format!("/tmp/vrte-{}-{}", std::process::id(), rand()));
        std::fs::create_dir_all(&dir).unwrap();
        let save = |name: &str, what: Value| std::fs::write(dir.join(name), what.to_string()).unwrap();
        save("tts-engines.json", json!({ "own_server": { "protocol": "openai_audio_speech" }, "engines": [] }));
        std::env::set_var("XDIVE_TTS_ENGINES_JSON", dir.join("tts-engines.json"));
        save("custom-voice-engines.json", json!({
            "makers": [{ "id": "stand-in", "label": "Stand-in", "base_url": format!("http://127.0.0.1:{model_port}/v1") }],
            "tts_engines": [{ "id": "recorder", "default_base_url": format!("http://127.0.0.1:{voice_port}/v1"), "default_voice": "record:voice:test" }],
        }));
        save("voice-config.json", json!({
            "thinks_with": "stand-in:stand-in", "tts_engine_id": "recorder", "speak_replies": true,
            "voice_engine_id": "cascaded_local_splash_kokoro"
        }));
        let service = ServiceHandle::start(ServiceConfig {
            socket_path: dir.join("c.sock"),
            http_host: "127.0.0.1".into(),
            http_port: 0,
            auto_approve_rules_path: dir.join("rules.json"),
            enable_native_engines: true,
            ..ServiceConfig::default()
        }).expect("start service");
        let state = Arc::clone(service.state());
        assert_eq!(state.voice_runtime().readiness_summary()["native_voice_ready"], true, "speech models are needed");

        // Enrol the owner's voice, so the speaker check runs as it does for a person who set it up.
        let gate = state.voice_runtime().speaker_gate();
        let samples: Vec<Vec<f64>> = [QUESTION, OTHER_QUESTION, "Please open the calendar and show me the next week.", "Stop there, I want something else."]
            .iter().map(|t| gate.embed_16k(&state, &speech(OWNER, t)).expect("voice print")).collect();
        if known {
            std::fs::write(std::env::var("XDIVE_VOICE_PRINTS_PATH").unwrap(),
                json!({ "owner": { "person": "owner", "name": "Owner", "me": true, "samples": samples } }).to_string()).unwrap();
        } else {
            let _ = std::fs::remove_file(std::env::var("XDIVE_VOICE_PRINTS_PATH").unwrap());
        }
        assert_eq!(gate.reload_prints(), known as usize);

        // Live, as the app opens it on a Mac with echo cancelling.
        let mut ws = TcpStream::connect(service.http_addr()).unwrap();
        ws.set_nodelay(true).unwrap();
        write!(ws, "GET /v1/session HTTP/1.1\r\nHost: {}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", service.http_addr()).unwrap();
        let mut head = Vec::new();
        let mut one = [0u8; 1];
        while !head.ends_with(b"\r\n\r\n") { ws.read_exact(&mut one).unwrap(); head.push(one[0]); }
        assert!(head.starts_with(b"HTTP/1.1 101"));
        let events = Arc::new(Mutex::new(Vec::new()));
        let mic: Arc<Mutex<VecDeque<i16>>> = Arc::default();
        let echo: Arc<Mutex<VecDeque<i16>>> = Arc::default();
        {
            let (events, echo, mut ws, stop) = (Arc::clone(&events), Arc::clone(&echo), ws.try_clone().unwrap(), Arc::clone(&stop));
            std::thread::spawn(move || while !stop.load(Ordering::Acquire) {
                let Some((op, payload)) = read_frame(&mut ws) else { return };
                if op != 1 { continue }
                let Ok(v) = serde_json::from_slice::<Value>(&payload) else { continue };
                let t = started.elapsed().as_secs_f64();
                let kind = v["type"].as_str().unwrap_or("").to_string();
                if ["say", "live.transcript", "live.activity", "voice_gate_rejected", "coordinator:silent_ack", "error", "live.state"].contains(&kind.as_str()) {
                    eprintln!("  {t:6.2}s app gets {kind} {}", v["data"]);
                }
                if hears_itself && kind == "say" {
                    // What echo cancelling leaves of the app's own voice: 26 dB down.
                    let own = speech(APP, v["data"]["text"].as_str().unwrap_or(""));
                    echo.lock().unwrap().extend(own.iter().map(|s| s / 20));
                }
                events.lock().unwrap().push((t, v));
            });
        }
        send(&mut ws, 1, json!({ "type": "session.create", "data": { "client": "test", "mode": "background", "sample_rate": 16000, "end_on_silence_ms": 800, "vqe_backend": "voice-processing-io" } }).to_string().as_bytes());
        send(&mut ws, 1, json!({ "type": "audio.mode.set", "data": { "mode": "live_duplex" } }).to_string().as_bytes());
        send(&mut ws, 1, json!({ "type": "live.start", "data": { "adapter": "cascaded_duplex", "speak": true } }).to_string().as_bytes());
        {
            let (mic, echo, stop) = (Arc::clone(&mic), Arc::clone(&echo), Arc::clone(&stop));
            std::thread::spawn(move || {
                let (mut seq, mut noise, t0) = (0u32, 1u32, Instant::now());
                while !stop.load(Ordering::Acquire) {
                    let mut payload = Vec::with_capacity(1024);
                    {
                        let (mut m, mut e) = (mic.lock().unwrap(), echo.lock().unwrap());
                        for _ in 0..512 {
                            noise = noise.wrapping_mul(1664525).wrapping_add(1013904223);
                            let room = (noise >> 16) as i16 % 24;
                            let s = m.pop_front().unwrap_or(0).saturating_add(e.pop_front().unwrap_or(0)).saturating_add(room);
                            payload.extend_from_slice(&s.to_le_bytes());
                        }
                    }
                    seq += 1;
                    send(&mut ws, 2, &MediaFrame { kind: MediaKind::Pcm16, ts: seq as f64 * 0.032, seq, payload }.encode());
                    if let Some(wait) = Duration::from_millis(32 * seq as u64).checked_sub(t0.elapsed()) { std::thread::sleep(wait) }
                }
            });
        }
        std::thread::sleep(Duration::from_millis(1500));
        Room { started, service, server, dir, mic, echo, heard, calls, events, stop }
    }

    fn owner_says(&self, text: &str) {
        eprintln!("  {:6.2}s owner says {text:?}", self.started.elapsed().as_secs_f64());
        self.mic.lock().unwrap().extend(speech(OWNER, text));
        while !self.mic.lock().unwrap().is_empty() { std::thread::sleep(Duration::from_millis(20)) }
    }

    fn wait(&self, seconds: u64, what: impl Fn(&Room) -> bool) -> bool {
        let t = Instant::now();
        while t.elapsed() < Duration::from_secs(seconds) {
            if what(self) { return true }
            std::thread::sleep(Duration::from_millis(50));
        }
        false
    }

    fn lines(&self) -> Vec<Call> {
        self.calls.lock().unwrap().iter().filter(|c| c.route.ends_with("/audio/say")).cloned().collect()
    }
    fn stops(&self) -> usize { self.calls.lock().unwrap().iter().filter(|c| c.route.ends_with("/audio/stop")).count() }
    fn spoken(&self, n: usize) -> bool { self.lines().get(n).is_some_and(|c| c.answered.is_some()) }

    /// The n-th line was played whole: every sentence, not stopped, for as long as the speech lasts.
    fn assert_spoken_whole(&self, n: usize, text: &str, sentences: u64) {
        let Some(call) = self.lines().get(n).cloned() else { panic!("no reply was spoken; model heard {:?}", self.heard.lock().unwrap()) };
        let (at, got) = call.answered.clone().expect("the line never finished");
        eprintln!("  line {n}: asked {:.2}s, finished {at:.2}s, {got}", call.asked_at);
        assert_eq!(call.input, text);
        assert_eq!(got["stopped"], false, "the line was cut off");
        assert_eq!(got["sentences"], sentences);
        assert!(at - call.asked_at >= got["seconds"].as_f64().unwrap() - 0.05, "it ended before its sound did");
    }
}

fn read_frame(s: &mut TcpStream) -> Option<(u8, Vec<u8>)> {
    let mut h = [0u8; 2];
    s.read_exact(&mut h).ok()?;
    let mut len = (h[1] & 0x7f) as usize;
    if len == 126 { let mut e = [0u8; 2]; s.read_exact(&mut e).ok()?; len = u16::from_be_bytes(e) as usize }
    else if len == 127 { let mut e = [0u8; 8]; s.read_exact(&mut e).ok()?; len = u64::from_be_bytes(e) as usize }
    let mut p = vec![0u8; len];
    s.read_exact(&mut p).ok()?;
    Some((h[0] & 0x0f, p))
}

fn send(s: &mut TcpStream, op: u8, payload: &[u8]) {
    let mut f = vec![0x80 | op];
    if payload.len() < 126 { f.push(0x80 | payload.len() as u8) }
    else { f.push(0x80 | 126); f.extend_from_slice(&(payload.len() as u16).to_be_bytes()) }
    f.extend_from_slice(&[0; 4]);
    f.extend_from_slice(payload);
    let _ = s.write_all(&f);
}

/// The plan's test: three sentences to the end while the microphone hears the app, then a second turn.
#[test]
#[ignore = "needs the speech models; run scripts/test-voice-replies.sh"]
fn a_three_sentence_reply_is_spoken_whole_and_a_second_turn_is_answered() { three_sentences_and_a_second_turn(true) }

/// The same for somebody who never saved their voice: what echo cancelling leaves of xdive's own voice is not a person.
#[test]
#[ignore = "needs the speech models; run scripts/test-voice-replies.sh"]
fn a_three_sentence_reply_is_spoken_whole_without_a_voiceprint() { three_sentences_and_a_second_turn(false) }

fn three_sentences_and_a_second_turn(known: bool) {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let room = Room::open_for(&[REPLY, OTHER_REPLY], true, known);
    room.owner_says(QUESTION);
    room.wait(30, |r| r.spoken(0));
    room.assert_spoken_whole(0, REPLY, 3);
    assert_eq!(room.stops(), 0, "something stopped the voice");
    std::thread::sleep(Duration::from_millis(1000));
    room.owner_says(OTHER_QUESTION);
    room.wait(20, |r| r.spoken(1));
    room.assert_spoken_whole(1, OTHER_REPLY, 1);
}

/// What the owner did on Dec 22 after the cut: ask the same question again.
#[test]
#[ignore = "needs the speech models; run scripts/test-voice-replies.sh"]
fn the_same_question_asked_again_is_answered() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let room = Room::open(&[REPLY, OTHER_REPLY], false);
    room.owner_says(QUESTION);
    room.wait(30, |r| r.spoken(0));
    room.assert_spoken_whole(0, REPLY, 3);
    std::thread::sleep(Duration::from_millis(1500));
    room.owner_says(QUESTION);
    room.wait(15, |r| r.spoken(1));
    room.assert_spoken_whole(1, OTHER_REPLY, 1);
}

/// The same for someone with no saved voiceprint, once the reply is over.
#[test]
#[ignore = "needs the speech models; run scripts/test-voice-replies.sh"]
fn the_same_question_asked_again_is_answered_without_a_voiceprint() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let echo = format!("Sure. {QUESTION}");
    let room = Room::open_for(&[&echo, OTHER_REPLY], true, false);
    room.owner_says(QUESTION);
    assert!(room.wait(30, |r| r.spoken(0)), "the first answer was not spoken");
    std::thread::sleep(Duration::from_millis(5000));
    assert_eq!(room.heard.lock().unwrap().len(), 1, "it answered its own voice");
    assert_eq!(room.stops(), 0, "its own sound stopped the voice");
    room.owner_says(QUESTION);
    room.wait(15, |r| r.spoken(1));
    assert_eq!(room.lines().get(1).map(|l| l.input.clone()).as_deref(), Some(OTHER_REPLY));
    assert_eq!(room.heard.lock().unwrap().len(), 2, "it answered its own voice");
}

/// The owner talks over the reply: it stops, and what they say next is answered.
#[test]
#[ignore = "needs the speech models; run scripts/test-voice-replies.sh"]
fn a_question_after_talking_over_the_reply_is_answered() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let room = Room::open(&[REPLY, OTHER_REPLY], false);
    room.owner_says(QUESTION);
    assert!(room.wait(30, |r| !r.lines().is_empty()), "no reply was spoken");
    std::thread::sleep(Duration::from_millis(1100));
    room.owner_says(QUESTION);
    assert!(room.wait(5, |r| r.stops() > 0), "talking over it did not stop it");
    assert!(room.wait(5, |r| r.spoken(0)), "the stopped line never finished");
    let (_, first) = room.lines()[0].answered.clone().unwrap();
    eprintln!("  first line ended: {first}");
    assert_eq!(first["stopped"], true, "the first line was not cut");
    if !room.wait(12, |r| r.lines().len() > 1) {
        room.owner_says(QUESTION);
        room.wait(12, |r| r.lines().len() > 1);
    }
    let heard = room.heard.lock().unwrap().clone();
    assert!(room.lines().len() > 1, "nothing was answered after the interruption; model heard {heard:?}");
    let n = room.lines().len() - 1;
    room.wait(20, |r| r.spoken(n));
    room.assert_spoken_whole(n, OTHER_REPLY, 1);
    let _ = (&room.echo, &room.events);
}

/// Without a voiceprint, being clearly louder than its own voice stops it, and nothing of the question is lost.
#[test]
#[ignore = "needs the speech models; run scripts/test-voice-replies.sh"]
fn talking_over_the_reply_stops_it_without_a_voiceprint() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let room = Room::open_for(&[REPLY, OTHER_REPLY], true, false);
    room.owner_says(QUESTION);
    assert!(room.wait(30, |r| !r.lines().is_empty()), "no reply was spoken");
    std::thread::sleep(Duration::from_millis(1500));
    assert_eq!(room.stops(), 0, "its own sound stopped the voice");
    room.owner_says(OTHER_QUESTION);
    assert!(room.wait(3, |r| r.stops() > 0), "talking over it did not stop it");
    room.echo.lock().unwrap().clear(); // a voice that has stopped leaves no echo
    assert!(room.wait(5, |r| r.spoken(0)), "the stopped line never finished");
    assert_eq!(room.lines()[0].answered.clone().unwrap().1["stopped"], true, "the first line was not cut");
    room.wait(20, |r| r.spoken(1));
    room.assert_spoken_whole(1, OTHER_REPLY, 1);
    let heard = room.heard.lock().unwrap()[1].to_lowercase();
    assert!(heard.contains("time is the tennis match"), "it lost the beginning: {heard:?}");
}

/// Dec 23: words sounded like a desk knock and three claps, so Live turned itself off and answers were dropped.
#[test]
#[ignore = "needs the speech models; run scripts/test-voice-replies.sh"]
fn talking_never_counts_as_a_clap_or_a_knock() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let said = [
        "Hey, can you hear me? I was thinking about eating some pasta for dinner. Do you have any ideas for that at all?",
        "I'm thinking some carbonara, maybe some lasagna, maybe something else. Tell me in very long detail what I should do.",
        "I just pressed the button at the top, and it then said something, and a loading state, then it said on it.",
        "And I have no idea if it actually sent it to you. I'm looking at our chat. It doesn't seem like it sent anything.",
    ];
    let replies = ["Yes, I can hear you.", "Start with the sauce.", "I see it now.", "It did arrive."];
    let room = Room::open(&replies, false);
    for (n, words) in said.iter().enumerate() {
        room.owner_says(words);
        room.wait(20, |r| r.spoken(n));
        std::thread::sleep(Duration::from_millis(1000));
    }
    let taken_for: Vec<Value> = room.events.lock().unwrap().iter()
        .filter(|(_, v)| v["type"] == "gesture.sound").map(|(t, v)| json!([t, v["data"]["template_id"], v["data"]["operation"]])).collect();
    assert_eq!(taken_for, Vec::<Value>::new(), "words were taken for these sounds");
    assert_eq!(room.lines().iter().map(|l| l.input.as_str()).collect::<Vec<_>>(), replies);
    assert!(room.lines().iter().all(|l| l.answered.as_ref().is_some_and(|(_, a)| a["stopped"] == false)), "an answer was cut off");
}

/// A cheap headset in another room: the telephone band only, hiss, and an echo after it.
fn through_another_microphone(dry: &[i16]) -> Vec<i16> {
    let (mut one, mut two, mut low, mut noise, mut out) = (0.0f64, 0.0f64, 0.0f64, 1u32, vec![0.0f64; dry.len()]);
    for (i, s) in dry.iter().enumerate() {
        one += 0.3 * (*s as f64 - one);
        two += 0.3 * (one - two);
        low += 0.1 * (two - low);
        noise = noise.wrapping_mul(1664525).wrapping_add(1013904223);
        let hiss = ((noise >> 16) as f64 / 65536.0 - 0.5) * 600.0;
        out[i] = two - low + hiss + if i >= 1100 { out[i - 1100] * 0.35 } else { 0.0 };
    }
    let peak = out.iter().fold(1.0f64, |a, b| a.max(b.abs()));
    out.iter().map(|x| (x / peak * 20000.0) as i16).collect()
}

/// Nobody records their voice again for a new room or headset: what they say there teaches it.
#[test]
#[ignore = "needs the speech models; run scripts/test-voice-replies.sh"]
fn a_new_microphone_is_learned_from_normal_talking() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let room = Room::open(&[REPLY], false);
    let state = Arc::clone(room.service.state());
    let gate = state.voice_runtime().speaker_gate();
    let file = std::env::var("XDIVE_VOICE_PRINTS_PATH").unwrap();
    let saved = || serde_json::from_str::<Value>(&std::fs::read_to_string(&file).unwrap()).unwrap()["owner"].clone();
    let recorded = saved()["samples"].as_array().unwrap().clone();
    let there = |voice: &str, text: &str| through_another_microphone(&speech(voice, text));
    let later = there(OWNER, "What is on my calendar for the rest of this week?");
    let before = gate.gate_utterance_16k(&state, &later);
    let lines = ["Can you hear me from over here? I am in the kitchen now.", "I moved to another room and put my headphones on.",
        "Tell me what I missed while I was walking around the house."];
    let learned = lines.iter().filter(|l| gate.learn_from_speech(&state, &there(OWNER, l), "live_mic")).count();
    let after = gate.gate_utterance_16k(&state, &later);
    eprintln!("  before {before:?}\n  after {after:?}\n  learned {learned}");
    assert!(learned > 0 && after.admitted && after.score > before.score, "it did not learn the new microphone");

    // A stranger teaches it nothing and stays a stranger.
    let stranger = there(APP, "Can you hear me from over here? I am in the kitchen now.");
    assert!(!gate.learn_from_speech(&state, &stranger, "live_mic"));
    assert!(!gate.gate_utterance_16k(&state, &stranger).admitted, "a stranger was let in");
    // What the person recorded is never replaced, and learning stops at its limit.
    let now = saved();
    assert_eq!(now["samples"].as_array().unwrap()[..recorded.len()], recorded[..]);
    assert_eq!(now["enrolled_samples_count"], recorded.len());
    assert_eq!(now["samples"].as_array().unwrap().len(), recorded.len() + learned);
}
