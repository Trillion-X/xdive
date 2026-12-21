//! Pure-Rust spoken playback-speed grammar & HTTP/Chunked/SSE voice server client.
//!
//! Full parity with `speech_speed.py` and `speak_client.py`:
//! - Pattern 1: Structured Error Taxonomy (`VoiceClientError`)
//! - Pattern 5: `VoiceClientConfig` with open-DATA endpoint URL & `validate()`
//! - Pattern 12: Finite positive speed guards, bounded response size, safe URL parsing
//! - Pattern 81: Open-DATA phrase table (`read-data/speech-speed.json`), zero closed enums

pub mod config;
pub mod error;
pub mod ffi;
pub mod speak_client;
pub mod speech_speed;

pub use config::VoiceClientConfig;
pub use error::VoiceClientError;
pub use speak_client::{SayResult, SseFrame, SseParser, VoiceServerClient};
pub use speech_speed::{
    apply_speed_action, clamp_speed, command_body, compute_native_and_stretch, format_reply,
    format_speed_number, parse, words, NativeSpeedRange, SpeechSpeedData, SpeedCommand,
};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::ffi::{CStr, CString};
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::thread;

    fn speed_data() -> SpeechSpeedData {
        let p = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("read-data")
            .join("speech-speed.json");
        SpeechSpeedData::load_from_path(&p).unwrap()
    }

    #[test]
    fn speech_speed_grammar_parity_and_reset_clamp() {
        let mut data = speed_data();
        let seats = vec!["Kora".to_string(), "Milo".to_string()];

        // Tokenization parity: "2.75x" & "2.75 times"
        assert_eq!(words("Kora speak at 2.75x"), vec!["kora", "speak", "at", "2.75"]);
        assert_eq!(words("Kora speak at 2.75 times"), vec!["kora", "speak", "at", "2.75"]);

        // Seat faster
        let c1 = parse("hey please Kora speak faster", &seats, &data).unwrap();
        assert_eq!(c1.kind, "speed");
        assert_eq!(c1.path, "speech.seat.Kora");
        assert_eq!(c1.action, "faster");
        assert_eq!(command_body(&c1), json!({"path": "speech.seat.Kora", "op": "faster"}));
        assert_eq!(
            format_reply(&c1, &data, Some(1.25)),
            "Kora now speaks at 1.25 times natural speed."
        );

        // Everyone slower
        let c2 = parse("everyone slower", &seats, &data).unwrap();
        assert_eq!(c2.path, "speech");
        assert_eq!(c2.action, "slower");
        assert_eq!(
            format_reply(&c2, &data, Some(1.0)),
            "Everyone now speaks at 1 times natural speed."
        );

        // Seat absolute speed
        let c3 = parse("milo speak at 2.75x", &seats, &data).unwrap();
        assert_eq!(c3.seat.as_deref(), Some("Milo"));
        assert_eq!(c3.action, "set");
        assert_eq!(c3.value, Some(2.75));
        assert_eq!(
            command_body(&c3),
            json!({"path": "speech.seat.Milo", "op": "set", "value": 2.75})
        );

        // Group target
        let c4 = parse("the core ops group speak slower", &seats, &data).unwrap();
        assert_eq!(c4.path, "speech.group.core.ops");
        assert_eq!(
            format_reply(&c4, &data, Some(0.8)),
            "The core ops group now speaks at 0.8 times natural speed."
        );

        // Join group
        let c5 = parse("put Kora in the voice team group", &seats, &data).unwrap();
        assert_eq!(c5.kind, "join");
        assert_eq!(c5.path, "speech.seat.Kora");
        assert_eq!(c5.group.as_deref(), Some("speech.group.voice.team"));
        assert_eq!(
            format_reply(&c5, &data, None),
            "Kora is now in the voice.team group."
        );

        // Unaddressed command returns None (goes to brain)
        assert!(parse("speak faster", &seats, &data).is_none());
        // Zero / negative speed refused
        assert!(parse("Kora speak at 0x", &seats, &data).is_none());

        // Open-DATA reset grammar
        data.reset_words = vec!["normal".into(), "reset".into()];
        let c6 = parse("Kora speak normal", &seats, &data).unwrap();
        assert_eq!(c6.action, "reset");
        assert_eq!(c6.value, Some(1.0));
        assert_eq!(
            command_body(&c6),
            json!({"path": "speech.seat.Kora", "op": "set", "value": 1.0})
        );

        // Relative + clamp + native/stretch computation
        let next = apply_speed_action(1.0, "faster", None, 1.25, Some(0.5), Some(3.0)).unwrap();
        assert!((next - 1.25).abs() < 1e-9);
        let clamped = clamp_speed(5.0, Some(0.5), Some(3.0)).unwrap();
        assert_eq!(clamped, 3.0);
        assert!(clamp_speed(f64::NAN, None, None).is_err());
        let (nat, stretch) = compute_native_and_stretch(2.5, &data.native).unwrap();
        assert_eq!(nat, 2.0);
        assert!((stretch - (2.5 * 0.631)).abs() < 1e-6);
    }

    #[test]
    fn speak_client_endpoints_chunked_sse_and_retry() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let speed_attempts = Arc::new(AtomicUsize::new(0));
        let sa = Arc::clone(&speed_attempts);

        let srv = thread::spawn(move || {
            for incoming in listener.incoming().take(8) {
                let mut stream = incoming.unwrap();
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).unwrap();
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                let first_line = req.lines().next().unwrap_or("");

                if first_line.starts_with("POST /v1/audio/say ") {
                    let resp = "HTTP/1.1 200 OK\r\nX-Voice-Queued: 1\r\nContent-Length: 2\r\n\r\nok";
                    stream.write_all(resp.as_bytes()).unwrap();
                } else if first_line.starts_with("POST /v1/audio/hold ") {
                    let body = r#"{"held":true}"#;
                    let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len());
                    stream.write_all(resp.as_bytes()).unwrap();
                } else if first_line.starts_with("POST /v1/audio/resume ") {
                    let body = r#"{"held":false}"#;
                    let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len());
                    stream.write_all(resp.as_bytes()).unwrap();
                } else if first_line.starts_with("GET /v1/audio/voices ") {
                    let body = r#"{"voices":[{"id":"af_heart","name":"Heart"},{"bad":true}]}"#;
                    let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len());
                    stream.write_all(resp.as_bytes()).unwrap();
                } else if first_line.starts_with("GET /v1/audio/speed?") {
                    let prev = sa.fetch_add(1, Ordering::SeqCst);
                    if prev == 0 {
                        // First attempt returns transient 503 -> client retries!
                        stream
                            .write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 4\r\n\r\nbusy")
                            .unwrap();
                    } else {
                        let body = r#"{"speed":1.5}"#;
                        let resp = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len());
                        stream.write_all(resp.as_bytes()).unwrap();
                    }
                } else if first_line.starts_with("POST /v1/audio/speech/stream ") {
                    if req.contains("Accept: text/event-stream") {
                        let sse = "event: chunk\nid: 1\ndata: pcm-a\n\nevent: done\ndata: ok\n\n";
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{}\r\n0\r\n\r\n",
                            sse.len(),
                            sse
                        );
                        stream.write_all(resp.as_bytes()).unwrap();
                    } else {
                        let resp = "HTTP/1.1 200 OK\r\nContent-Type: audio/pcm\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nABCD\r\n3\r\nEFG\r\n0\r\n\r\n";
                        stream.write_all(resp.as_bytes()).unwrap();
                    }
                }
            }
        });

        let mut cfg = VoiceClientConfig::with_base_url(format!("http://127.0.0.1:{port}/v1"));
        cfg.retry_base_backoff_ms = 10;
        let client = VoiceServerClient::new(cfg).unwrap();

        let mut saw_headers = false;
        let say = client
            .say(
                "Hello world",
                Some("af_heart"),
                Some(|h: &std::collections::BTreeMap<String, String>| {
                    saw_headers = h.get("x-voice-queued").map(String::as_str) == Some("1");
                }),
            )
            .unwrap();
        assert!(say.spoken && saw_headers);

        assert_eq!(client.hold().unwrap()["held"], true);
        assert_eq!(client.resume().unwrap()["held"], false);

        let vs = client.voices().unwrap();
        assert_eq!(vs.len(), 1);
        assert_eq!(vs[0]["id"], "af_heart");

        // Retry recovers from first 503
        let spd = client.speed_at("speech.seat.Kora").unwrap();
        assert_eq!(spd, 1.5);
        assert_eq!(speed_attempts.load(Ordering::SeqCst), 2);

        // Chunked binary PCM stream
        let mut received = Vec::new();
        let total = client
            .speech_stream(
                "Stream test",
                None,
                "pcm",
                None::<fn(&_)>,
                |chunk| {
                    received.extend_from_slice(chunk);
                    Ok(())
                },
            )
            .unwrap();
        assert_eq!(total, 7);
        assert_eq!(received, b"ABCDEFG");

        // SSE stream
        let mut frames = Vec::new();
        let frame_count = client
            .speech_sse_stream(
                "SSE test",
                None,
                "pcm",
                None::<fn(&_)>,
                |f| {
                    frames.push(f);
                    Ok(())
                },
            )
            .unwrap();
        assert_eq!(frame_count, 2);
        assert_eq!(frames[0].event.as_deref(), Some("chunk"));
        assert_eq!(frames[0].data, "pcm-a");
        assert_eq!(frames[1].event.as_deref(), Some("done"));

        srv.join().unwrap();
    }

    #[test]
    fn c_abi_smoke_test() {
        let data = speed_data();
        let req = CString::new(
            json!({
                "text": "Kora speak at 2x",
                "seat_names": ["Kora"],
                "data": data,
            })
            .to_string(),
        )
        .unwrap();
        let ptr = ffi::voice_speed_parse_json(req.as_ptr());
        let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
        ffi::voice_client_free_string(ptr);
        let parsed: Value = serde_json::from_str(&s).unwrap();
        assert_eq!(parsed["ok"], true);
        assert_eq!(parsed["command"]["action"], "set");
        assert_eq!(parsed["command"]["value"], 2.0);
    }

    #[test]
    fn speech_speed_edge_cases_legacy_fillers_speed_up_down_and_word_cap() {
        let data = speed_data();
        let seats = vec!["Kora".to_string(), "Milo".to_string()];

        // Legacy filler "freefall" stripped cleanly
        let c1 = parse("freefall hey Kora speed up please", &seats, &data).unwrap();
        assert_eq!(c1.action, "faster");
        assert_eq!(c1.seat.as_deref(), Some("Kora"));

        // "speed down" parsed as slower
        let c2 = parse("everyone speed down", &seats, &data).unwrap();
        assert_eq!(c2.action, "slower");
        assert_eq!(c2.path, "speech");

        // "move <seat> into <group> group"
        let c3 = parse("move milo into the alpha beta group", &seats, &data).unwrap();
        assert_eq!(c3.kind, "join");
        assert_eq!(c3.seat.as_deref(), Some("Milo"));
        assert_eq!(c3.group.as_deref(), Some("speech.group.alpha.beta"));

        // > 14 non-filler words rejected (goes to brain)
        let long_utt = "Kora speak faster one two three four five six seven eight nine ten eleven twelve";
        assert!(parse(long_utt, &seats, &data).is_none());

        // Unknown seat returns None
        assert!(parse("UnknownSeat speak faster", &seats, &data).is_none());
    }

    #[test]
    fn config_validation_and_stop_unreachable_is_non_fatal() {
        // Non-http scheme fails config validation
        let bad = VoiceClientConfig::with_base_url("ftp://127.0.0.1:8788");
        assert_eq!(
            VoiceServerClient::new(bad).unwrap_err().code_string(),
            "VOICE_INVALID_ENDPOINT_URL"
        );

        // stop() on unreachable loopback port never panics or errors
        let mut cfg = VoiceClientConfig::with_base_url("http://127.0.0.1:1/v1");
        cfg.control_timeout_ms = 200;
        cfg.status_timeout_ms = 200;
        cfg.max_retries = 0;
        let client = VoiceServerClient::new(cfg).unwrap();
        client.stop();
        assert!(client.playback_status().is_none());
        assert!(client.voices().is_none());
    }

    #[test]
    fn compute_native_and_stretch_ffi_rejects_inverted_or_nonpositive_bounds() {
        // Direct Rust checks
        let inverted = NativeSpeedRange {
            min: 2.0,
            max: 0.5,
            duration_ratio: vec![],
        };
        assert_eq!(
            compute_native_and_stretch(1.5, &inverted)
                .unwrap_err()
                .code_string(),
            "VOICE_INVALID_SPEED_VALUE"
        );
        let zero_min = NativeSpeedRange {
            min: 0.0,
            max: 2.0,
            duration_ratio: vec![],
        };
        assert_eq!(
            compute_native_and_stretch(1.5, &zero_min)
                .unwrap_err()
                .code_string(),
            "VOICE_INVALID_SPEED_VALUE"
        );

        // Hostile FFI call with inverted bounds must return structured JSON error, NEVER panic
        let req = CString::new(
            json!({
                "current_speed": 1.0,
                "action": "set",
                "value": 1.5,
                "native": {"min": 2.0, "max": 0.5}
            })
            .to_string(),
        )
        .unwrap();
        let ptr = ffi::voice_speed_compute_json(req.as_ptr());
        let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
        ffi::voice_client_free_string(ptr);
        let parsed: Value = serde_json::from_str(&s).unwrap();
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["code"], "VOICE_INVALID_SPEED_VALUE");
    }

    #[test]
    fn speed_set_does_not_retry_relative_ops_but_retries_idempotent_set() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let faster_calls = Arc::new(AtomicUsize::new(0));
        let set_calls = Arc::new(AtomicUsize::new(0));
        let fc = Arc::clone(&faster_calls);
        let sc = Arc::clone(&set_calls);

        let srv = thread::spawn(move || {
            for incoming in listener.incoming().take(3) {
                let mut stream = incoming.unwrap();
                let mut raw = Vec::new();
                let mut buf = [0u8; 4096];
                let header_end = loop {
                    let n = stream.read(&mut buf).unwrap();
                    if n == 0 {
                        break raw.len();
                    }
                    raw.extend_from_slice(&buf[..n]);
                    if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        break pos + 4;
                    }
                };
                let head = String::from_utf8_lossy(&raw[..header_end]);
                let cl: usize = head
                    .lines()
                    .find_map(|l| {
                        let (k, v) = l.split_once(':')?;
                        if k.eq_ignore_ascii_case("content-length") {
                            v.trim().parse().ok()
                        } else {
                            None
                        }
                    })
                    .unwrap_or(0);
                while raw.len() < header_end + cl {
                    let n = stream.read(&mut buf).unwrap();
                    if n == 0 {
                        break;
                    }
                    raw.extend_from_slice(&buf[..n]);
                }
                let req = String::from_utf8_lossy(&raw).to_string();
                if req.contains("\"faster\"") {
                    fc.fetch_add(1, Ordering::SeqCst);
                    stream
                        .write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 4\r\n\r\nbusy")
                        .unwrap();
                } else {
                    let prev = sc.fetch_add(1, Ordering::SeqCst);
                    if prev == 0 {
                        stream
                            .write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 4\r\n\r\nbusy")
                            .unwrap();
                    } else {
                        let body = r#"{"path":"speech","speed":1.75}"#;
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                            body.len()
                        );
                        stream.write_all(resp.as_bytes()).unwrap();
                    }
                }
            }
        });

        let mut cfg = VoiceClientConfig::with_base_url(format!("http://127.0.0.1:{port}/v1"));
        cfg.max_retries = 2;
        cfg.retry_base_backoff_ms = 10;
        let client = VoiceServerClient::new(cfg).unwrap();

        // Relative "faster" must NOT retry on 503 (prevents double-applying relative speed change)
        let err = client
            .speed_set(&json!({"path": "speech", "op": "faster"}))
            .unwrap_err();
        assert_eq!(err.code_string(), "VOICE_HTTP_STATUS");
        assert_eq!(faster_calls.load(Ordering::SeqCst), 1);

        // Idempotent "set" DOES retry on 503 and succeeds on attempt 2
        let ok = client
            .speed_set(&json!({"path": "speech", "op": "set", "value": 1.75}))
            .unwrap();
        assert_eq!(ok["speed"], 1.75);
        assert_eq!(set_calls.load(Ordering::SeqCst), 2);

        srv.join().unwrap();
    }

    #[test]
    fn sse_parser_preserves_split_multibyte_utf8_across_chunks() {
        let mut parser = SseParser::default();
        let raw = "event: msg\ndata: hello 🎉 café\n\n".as_bytes();
        // Feed 1 byte at a time so every multi-byte UTF-8 sequence is split across chunk boundaries!
        let mut frames = Vec::new();
        for b in raw {
            frames.extend(parser.feed(&[*b]));
        }
        assert_eq!(frames.len(), 1);
        assert_eq!(frames[0].event.as_deref(), Some("msg"));
        assert_eq!(frames[0].data, "hello 🎉 café");
    }
}
