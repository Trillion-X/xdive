//! Pure-Rust HTTP/Chunked/SSE voice server client (`speak_client.py` parity).
//!
//! Spoken speed commands are handled by AI calling `xdive_voice_control(action: "set_speed")`
//! instead of hardcoded English word lists (L244 / L101).

pub mod config;
pub mod error;
pub mod ffi;
pub mod speak_client;

pub use config::VoiceClientConfig;
pub use error::VoiceClientError;
pub use speak_client::{SayResult, SseFrame, SseParser, VoiceServerClient};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::thread;

    #[test]
    fn speak_client_preserves_receipts_on_success_and_error() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let client = VoiceServerClient::new(VoiceClientConfig::with_base_url(format!("http://{}/v1", listener.local_addr().unwrap()))).unwrap();
        let server = thread::spawn(move || {
            let good = json!({"backend":"coreaudio","audible":true,"rendered_frames":90,"expected_frames":100,
                "rendered_ratio":0.9,"effective_volume":0.5,"output_route":{"device_uid":"ear","alive":true,"system_muted":false,"system_volume":0.5}});
            let mut cases = vec![(200, good.clone())];
            for (key, value) in [("request_volume",json!(0)), ("request_volume",json!(-1)), ("effective_volume",json!(0)), ("effective_volume",Value::Null)] {
                let mut bad = good.clone();
                bad[key] = value;
                cases.push((200, bad));
            }
            for key in ["system_muted","system_volume"] {
                let mut bad = good.clone();
                bad["output_route"][key] = Value::Null;
                cases.push((200, bad));
            }
            for (status, body) in cases.into_iter().chain([ (200, json!({"audible":true})), (503, json!({"error_code":"player_unavailable","rendered_frames":5}))]) {
                let mut stream = listener.accept().unwrap().0;
                let mut bytes = vec![];
                let mut buf = [0; 4096];
                while !bytes.ends_with(b"}") {
                    let n = stream.read(&mut buf).unwrap();
                    assert!(n > 0);
                    bytes.extend_from_slice(&buf[..n]);
                }
                assert!(bytes.starts_with(b"POST /v1/audio/say "));
                let body = body.to_string();
                write!(stream, "HTTP/1.1 {status} response\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
            }
        });
        let say = || client.say("Test", None, None::<fn(&std::collections::BTreeMap<String, String>)>).unwrap();
        let good = say();
        assert!(good.spoken && good.audible && good.verified);
        assert_eq!(good.receipt["output_route"]["device_uid"], "ear");
        for _ in 0..3 { assert!(!say().spoken); }
        for reason in ["volume_state_unknown", "mute_state_unknown", "volume_state_unknown"] {
            let unknown = say();
            assert!(!unknown.spoken);
            assert_eq!(unknown.detail.as_deref(), Some(reason));
        }
        assert!(!say().spoken);
        let failed = say();
        assert!(!failed.spoken);
        assert_eq!(failed.detail.as_deref(), Some("player_unavailable"));
        assert_eq!(failed.receipt["rendered_frames"], 5);
        server.join().unwrap();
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
        assert!(saw_headers && !say.spoken, "acceptance alone cannot prove playback");
        assert!(!say.audible && !say.verified, "a queue header does not prove playback");
        assert_eq!(say.state, "dispatched_to_sink");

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
    fn config_validation_and_stop_unreachable_is_non_fatal() {
        let bad = VoiceClientConfig::with_base_url("ftp://127.0.0.1:8788");
        assert_eq!(
            VoiceServerClient::new(bad).unwrap_err().code_string(),
            "VOICE_INVALID_ENDPOINT_URL"
        );

        let mut cfg = VoiceClientConfig::with_base_url("http://127.0.0.1:1/v1");
        cfg.control_timeout_ms = 200;
        cfg.status_timeout_ms = 200;
        cfg.max_retries = 0;
        let client = VoiceServerClient::new(cfg).unwrap();
        client.stop();
        assert!(client.playback_status().is_none());
        assert!(client.voices().is_none());
    }
}
