//! Pure-`std` + `rustls 0.23` Open-DATA Realtime Multimodal Transport (`xdive::realtime`).
//!
//! Zero `tokio`, zero closed vendor/model enums, Pattern 60 dedicated writer thread,
//! Pattern 61 lazy `CredentialProvider`, Pattern 62 `CircuitBreaker`, bounded priority lanes
//! (`control` > `audio` drop-oldest > `video` newest-wins > `Condvar` keepalive),
//! `LRU(128)` `ToolCallDedup`, and non-blocking `ToolWorkerPool (N=8)`.

pub mod dialects;
pub mod transport;
pub mod ws_client;

pub(crate) use dialects::valid_omni_pcm;
pub use dialects::{
    default_transport_registry, DialectCodec, DialectDecodeState, GeminiBidiDialect,
    GeminiInteractionsDialect, LlamaCppOmniFcDialect, LocalCascadeTransport, OpenAiRealtimeDialect, ToolCallOutcome,
    ToolWorkerPool, WsRealtimeTransport, HUSHED,
};
pub use transport::{
    AudioChunk, AudioRing, AutoResolutionConfig, BackpressurePolicy,
    CircuitBreaker, CircuitBreakerConfig, CircuitState, CredentialProvider, DialectFactory,
    EndpointConfig, EnvCredentialProvider, LatestFrameMailbox, LiveToolSpec, LiveToolState,
    LiveUsageDelta, OmniAudio, OmniEvent, OmniEventReceiver, OmniSessionScope, OmniUnit, PricingConfig, RealtimeEvent, RealtimeEventReceiver, RealtimeSessionMetrics,
    RealtimeTransport, SessionPolicy, ToolCallDedup, ToolPolicy, TransportAdapterDescriptor,
    TransportCatalog, TransportError, TransportRegistry, TxWakeup, VideoFrame, VideoPolicy,
};
#[cfg(unix)]
pub use transport::PrivateScratchDir;
pub use ws_client::{
    base64_decode, base64_encode, connect_ws, read_server_ws_frame, write_client_ws_close,
    write_client_ws_frame, ClientWsStream, ControlCmd, Pattern60Sender, Pattern60WriterConfig,
    WsMessage, WsUrl,
};

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// The values the standard itself gives (RFC 4648, part 10).
    #[test]
    fn bytes_become_base64_as_the_standard_says() {
        let all = [("", ""), ("f", "Zg=="), ("fo", "Zm8="), ("foo", "Zm9v"), ("foob", "Zm9vYg=="), ("fooba", "Zm9vYmE="), ("foobar", "Zm9vYmFy")];
        for (bytes, text) in all {
            assert_eq!(base64_encode(bytes.as_bytes()), text);
            assert_eq!(base64_decode(text).unwrap(), bytes.as_bytes());
        }
        let every: Vec<u8> = (0..=255).collect();
        assert_eq!(base64_decode(&base64_encode(&every)).unwrap(), every);
    }
    use crate::ws::ws_accept_key;
    use crate::voice::clause_fsm::TurnCancelToken;
    use serde_json::{json, Value};
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{mpsc, Arc, Mutex};
    use std::thread;
    use std::time::{Duration, Instant};

    /// Minimal RFC 6455 loopback mock server helper (unmasked server->client, masked client->server).
    /// Returns `None` for empty TCP reachability probes that close without sending an upgrade request.
    pub(crate) fn server_handshake(stream: &mut TcpStream) -> Option<String> {
        let mut buf = Vec::with_capacity(512);
        let mut b = [0u8; 1];
        while buf.len() < 8192 {
            match stream.read(&mut b) {
                Ok(0) if buf.is_empty() => return None,
                Ok(0) => panic!("unexpected EOF during ws handshake"),
                Ok(_) => {}
                Err(e) => panic!("ws handshake read failed: {e}"),
            }
            buf.push(b[0]);
            let n = buf.len();
            if n >= 4 && &buf[n - 4..] == b"\r\n\r\n" {
                break;
            }
        }
        let req = String::from_utf8_lossy(&buf).into_owned();
        let mut key = String::new();
        for line in req.lines() {
            if let Some((k, v)) = line.split_once(':') {
                if k.trim().eq_ignore_ascii_case("sec-websocket-key") {
                    key = v.trim().to_string();
                }
            }
        }
        let accept = ws_accept_key(&key);
        let resp = format!(
            "HTTP/1.1 101 Switching Protocols\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Accept: {accept}\r\n\r\n"
        );
        stream.write_all(resp.as_bytes()).unwrap();
        stream.flush().unwrap();
        Some(req)
    }

    pub(crate) fn server_read_client_frame(stream: &mut TcpStream) -> std::io::Result<(u8, Vec<u8>)> {
        let mut hdr = [0u8; 2];
        stream.read_exact(&mut hdr)?;
        let opcode = hdr[0] & 0x0F;
        let masked = (hdr[1] & 0x80) != 0;
        let mut len = (hdr[1] & 0x7F) as usize;
        if len == 126 {
            let mut ext = [0u8; 2];
            stream.read_exact(&mut ext)?;
            len = u16::from_be_bytes(ext) as usize;
        } else if len == 127 {
            let mut ext = [0u8; 8];
            stream.read_exact(&mut ext)?;
            len = u64::from_be_bytes(ext) as usize;
        }
        let mask = if masked {
            let mut m = [0u8; 4];
            stream.read_exact(&mut m)?;
            Some(m)
        } else {
            None
        };
        let mut payload = vec![0u8; len];
        if len > 0 {
            stream.read_exact(&mut payload)?;
        }
        if let Some(m) = mask {
            for (i, b) in payload.iter_mut().enumerate() {
                *b ^= m[i & 3];
            }
        }
        Ok((opcode, payload))
    }

    fn server_write_text(stream: &mut TcpStream, text: &str) -> std::io::Result<()> {
        crate::ws::write_ws_frame(stream, 0x1, text.as_bytes())
    }

    pub(crate) fn start_mock_ws<F>(handler: F) -> (String, thread::JoinHandle<()>)
    where
        F: FnOnce(TcpStream, String) + Send + 'static,
    {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let url = format!("ws://127.0.0.1:{port}/v1/realtime");
        let jh = thread::spawn(move || loop {
            let (mut sock, _) = listener.accept().unwrap();
            let _ = sock.set_nodelay(true);
            let _ = sock.set_read_timeout(Some(Duration::from_secs(5)));
            if let Some(req) = server_handshake(&mut sock) {
                handler(sock, req);
                break;
            }
        });
        (url, jh)
    }

    pub(crate) struct StaticCreds(pub(crate) &'static str);
    impl CredentialProvider for StaticCreds {
        fn resolve(&self, _key: &str) -> Result<String, TransportError> {
            Ok(self.0.to_string())
        }
    }

    pub(crate) fn fc_transport(url: &str) -> Arc<dyn RealtimeTransport> {
        let catalog = TransportCatalog::from_json_str(&json!({
            "adapters": {
                "llama_cpp_omni_fc": {
                    "id": "llama_cpp_omni_fc",
                    "wire_dialect": "llama_cpp_omni_fc",
                    "endpoint": {
                        "url_template": url, "default_host": "127.0.0.1",
                        "auth_header": "Authorization", "credential_name": "SYNTHETIC_FC_CREDENTIAL"
                    }
                }
            }
        }).to_string()).unwrap();
        default_transport_registry(catalog)
            .resolve(Some("llama_cpp_omni_fc"))
            .unwrap()
    }

    pub(crate) fn fc_fixture(audio: Option<OmniAudio>) -> OmniUnit {
        let mut jpeg = Vec::new();
        jpeg_encoder::Encoder::new(&mut jpeg, 80)
            .encode(&[30, 50, 80], 1, 1, jpeg_encoder::ColorType::Rgb)
            .unwrap();
        OmniUnit {
            audio,
            masked_jpegs: vec![VideoFrame::from_jpeg(jpeg, 1, 1, 0)],
            input_revoked: TurnCancelToken::new(),
        }
    }

    pub(crate) fn fc_json(sock: &mut TcpStream) -> Value {
        let (opcode, bytes) = server_read_client_frame(sock).unwrap();
        assert_eq!(opcode, 1);
        serde_json::from_slice(&bytes).unwrap()
    }

    pub(crate) fn fc_send(sock: &mut TcpStream, event: Value) {
        server_write_text(sock, &event.to_string()).unwrap();
    }

    pub(crate) fn fc_ready(sock: &mut TcpStream) {
        fc_send(
            sock,
            json!({
                "type": "session.created", "session_id": "test-session", "mode": "full_duplex",
                "session_config": {
                    "input_mode": "omni", "decoding_policy": "constrained_decoding",
                    "unit_policy": { "unit_sec": 1.0 }
                }
            }),
        );
    }

    fn fc_connect(transport: &dyn RealtimeTransport) -> OmniEventReceiver {
        let tools = [LiveToolSpec {
            name: "propose".into(),
            description: "Return a reversible proposal".into(),
            parameters: json!({"type":"object", "properties": {"label": {"type":"string"}}, "required": ["label"]}),
            behavior: None,
            mutates_ui: false,
            wire_declaration: None,
        }];
        let events = transport
            .connect_omni(
                OmniSessionScope::LocalOnly,
                "observe",
                &tools,
                Arc::new(StaticCreds("")),
                TurnCancelToken::new(),
            )
            .unwrap();
        assert!(
            matches!(events.recv_timeout(Duration::from_secs(2)).unwrap(),
            RealtimeEvent::SessionReady { session_ref: Some(ref id), resumed: false } if id == "test-session")
        );
        events
    }

    fn fc_begin_and_call(sock: &mut TcpStream, id: &Value) {
        fc_send(
            sock,
            json!({ "type": "response.unit.started", "unit_index": 0, "input_id": id }),
        );
        fc_send(
            sock,
            json!({
                "type": "response.tool_call.done", "unit_index": 0, "tool_call_id": "fc_call_000000",
                "call": { "name": "propose", "arguments": { "label": "preview" } }
            }),
        );
    }

    #[test]
    fn fc_loopback_validates_media_and_releases_only_committed_tool_calls() {
        let (commit_tx, commit_rx) = mpsc::channel();
        let (buffered_tx, buffered_rx) = mpsc::channel();
        let (url, server) = start_mock_ws(move |mut sock, request| {
            assert!(request.starts_with("GET /backend HTTP/1.1\r\n"));
            let init = fc_json(&mut sock);
            assert_eq!(init["type"], "session.init");
            let payload = &init["payload"];
            assert_eq!(payload["mode"], "full_duplex");
            assert_eq!(payload["fc_duplex"], true);
            assert_eq!(payload["input_mode"], "omni");
            assert_eq!(payload["config"]["decoding_policy"], "constrained_decoding");
            assert_eq!(payload["config"]["keep_output"], false);
            assert_eq!(
                payload["system"]["tools"][0]["function"]["parameters"]["additionalProperties"],
                false
            );
            fc_ready(&mut sock);

            let append = fc_json(&mut sock);
            assert_eq!(append["type"], "input.append");
            let input = &append["input"];
            let id = &input["input_id"];
            assert!(!id.as_str().unwrap().is_empty());
            let audio = base64_decode(input["audio"].as_str().unwrap()).unwrap();
            assert_eq!(audio.len(), 64_000);
            assert_eq!(audio[..4], (-1.0_f32).to_le_bytes());
            assert!(audio[4..].iter().all(|&byte| byte == 0));
            let images = input["video_frames"].as_array().unwrap();
            assert_eq!(images.len(), 1);
            assert!(base64_decode(images[0].as_str().unwrap())
                .unwrap()
                .starts_with(&[255, 216]));
            fc_begin_and_call(&mut sock, id);
            crate::ws::write_ws_frame(&mut sock, 0x9, b"buffered").unwrap();
            assert_eq!(
                server_read_client_frame(&mut sock).unwrap(),
                (0xA, b"buffered".to_vec())
            );
            buffered_tx.send(()).unwrap();
            commit_rx.recv_timeout(Duration::from_secs(3)).unwrap();
            // FC commit has neither session_id nor input_id at the pinned revision.
            fc_send(
                &mut sock,
                json!({"type":"response.unit.committed", "unit_index":0}),
            );
            assert_eq!(
                fc_json(&mut sock),
                json!({
                    "type": "input.tool_result", "tool_call_id": "fc_call_000000", "content": { "status":"ok" }
                })
            );

            let silent = fc_json(&mut sock);
            assert_ne!(silent["input"]["input_id"], *id);
            let audio = base64_decode(silent["input"]["audio"].as_str().unwrap()).unwrap();
            assert_eq!(audio, vec![0; 64_000]);
        });
        let transport = fc_transport(&url.replace("/v1/realtime", "/backend"));
        let events = fc_connect(&*transport);
        assert_eq!(
            transport
                .try_send_omni_unit(fc_fixture(None))
                .unwrap_err()
                .code,
            "E_OMNI_INPUT"
        );
        let mut unit = fc_fixture(Some(OmniAudio::MicAbsent));
        let frame = unit.masked_jpegs.pop().unwrap();
        assert_eq!(
            transport.try_send_omni_unit(unit.clone()).unwrap_err().code,
            "E_OMNI_INPUT"
        );
        unit.masked_jpegs = vec![frame.clone(), frame];
        assert_eq!(
            transport.try_send_omni_unit(unit).unwrap_err().code,
            "E_OMNI_INPUT"
        );
        assert!(transport
            .try_send_audio(AudioChunk::new(vec![0; 32_000], 16_000, 0))
            .is_err());
        let mut pcm = vec![0; 32_000];
        pcm[..2].copy_from_slice(&i16::MIN.to_le_bytes());
        transport
            .try_send_omni_unit(fc_fixture(Some(OmniAudio::Captured(AudioChunk::new(
                pcm, 16_000, 1,
            )))))
            .unwrap();
        buffered_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(matches!(events.try_recv(), Err(mpsc::TryRecvError::Empty)));
        assert!(transport
            .send_tool_result("fc_call_000000", "propose", &json!({}), false)
            .is_err());
        commit_tx.send(()).unwrap();
        let RealtimeEvent::ToolCall {
            call_id,
            name,
            args,
        } = events.recv_timeout(Duration::from_secs(2)).unwrap()
        else {
            panic!("expected the committed tool call");
        };
        assert_eq!(args, json!({ "label": "preview" }));
        assert!(call_id.starts_with("xdive_") && call_id.ends_with("/fc_call_000000"));
        assert!(transport
            .send_tool_result(&call_id, "wrong", &json!({}), false)
            .is_err());
        transport
            .send_tool_result(
                &call_id,
                &name,
                &json!({"ok":true, "data":"private canary"}),
                false,
            )
            .unwrap();
        assert!(transport
            .send_tool_result(&call_id, &name, &json!({}), false)
            .is_err());
        transport
            .try_send_omni_unit(fc_fixture(Some(OmniAudio::MicAbsent)))
            .unwrap();
        server.join().unwrap();
    }

    #[test]
    fn fc_loopback_discards_uncorrelated_failed_and_disconnected_units() {
        let failures = [
            Some(json!({"type":"response.unit.started","unit_index":0,"input_id":"other-input"})),
            Some(json!({"type":"response.unit.committed","unit_index":0,"input_id":"other-input"})),
            Some(json!({"type":"response.unit.committed","unit_index":1})),
            Some(
                json!({"type":"response.unit.committed","unit_index":0,"session_id":"other-session"}),
            ),
            Some(
                json!({"type":"response.spoken.delta","unit_index":0,"audio":"%%%%","sample_rate":24000}),
            ),
            Some(
                json!({"type":"session.closed","session_id":"test-session","reason":"decode_failed"}),
            ),
            None,
        ];
        for failure in failures {
            let (url, server) = start_mock_ws(move |mut sock, _| {
                assert_eq!(fc_json(&mut sock)["type"], "session.init");
                fc_ready(&mut sock);
                let append = fc_json(&mut sock);
                if !failure.as_ref().is_some_and(|event| event["type"] == "response.unit.started") {
                    fc_begin_and_call(&mut sock, &append["input"]["input_id"]);
                }
                if let Some(failure) = failure {
                    fc_send(&mut sock, failure);
                    let _ = server_read_client_frame(&mut sock);
                }
            });
            let transport = fc_transport(&url.replace("/v1/realtime", "/backend"));
            let events = fc_connect(&*transport);
            transport
                .try_send_omni_unit(fc_fixture(Some(OmniAudio::MicAbsent)))
                .unwrap();
            assert!(matches!(
                events.recv_timeout(Duration::from_secs(2)).unwrap(),
                RealtimeEvent::Error { fatal: true, .. } | RealtimeEvent::Closed { .. }
            ));
            assert!(transport
                .try_send_omni_unit(fc_fixture(Some(OmniAudio::MicAbsent)))
                .is_err());
            assert!(!std::iter::from_fn(|| events.try_recv().ok())
                .any(|event| matches!(event, RealtimeEvent::ToolCall { .. })));
            server.join().unwrap();
        }
    }

    #[test]
    fn fc_loopback_keeps_one_latest_pending_unit_and_revokes_output() {
        let (commit_tx, commit_rx) = mpsc::channel();
        let (pending_tx, pending_rx) = mpsc::channel();
        let (finish_tx, finish_rx) = mpsc::channel();
        let (url, server) = start_mock_ws(move |mut sock, _| {
            fc_json(&mut sock);
            fc_ready(&mut sock);
            let first = fc_json(&mut sock);
            commit_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            fc_send(
                &mut sock,
                json!({"type":"response.unit.started", "unit_index":0,"input_id":first["input"]["input_id"]}),
            );
            fc_send(
                &mut sock,
                json!({"type":"response.unit.committed","unit_index":0}),
            );
            let latest = fc_json(&mut sock);
            let audio = base64_decode(latest["input"]["audio"].as_str().unwrap()).unwrap();
            assert_eq!(audio[..4], (0.5_f32).to_le_bytes());
            fc_send(
                &mut sock,
                json!({"type":"response.unit.started", "unit_index":1,"input_id":latest["input"]["input_id"]}),
            );
            crate::ws::write_ws_frame(&mut sock, 0x9, b"started").unwrap();
            assert_eq!(
                server_read_client_frame(&mut sock).unwrap(),
                (0xA, b"started".to_vec())
            );
            pending_tx.send(()).unwrap();
            finish_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            fc_send(
                &mut sock,
                json!({
                    "type":"response.spoken.delta", "unit_index":1,
                    "steps":[{"kind":"text", "text":"revoked output"}]
                }),
            );
            assert!(server_read_client_frame(&mut sock).is_err());
        });
        let transport = fc_transport(&url.replace("/v1/realtime", "/backend"));
        let events = fc_connect(&*transport);
        transport
            .try_send_omni_unit(fc_fixture(Some(OmniAudio::MicAbsent)))
            .unwrap();
        transport
            .try_send_omni_unit(fc_fixture(Some(OmniAudio::MicAbsent)))
            .unwrap();
        let latest = fc_fixture(Some(OmniAudio::Captured(AudioChunk::new(
            16384_i16.to_le_bytes().repeat(16_000),
            16_000,
            3,
        ))));
        let revoke = latest.input_revoked.clone();
        transport.try_send_omni_unit(latest).unwrap();
        commit_tx.send(()).unwrap();
        pending_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        revoke.cancel("revoked");
        finish_tx.send(()).unwrap();
        assert!(matches!(
            events.recv_timeout(Duration::from_secs(2)).unwrap(),
            RealtimeEvent::Error { fatal: true, .. }
        ));
        server.join().unwrap();
    }

    #[test]
    fn fc_queued_audio_transcript_and_committed_calls_drop_on_revocation() {
        for revoke in ["session_close", "root_cancel", "input_revoked"] {
            let (queued_tx, queued_rx) = mpsc::channel();
            let (finish_tx, finish_rx) = mpsc::channel();
            let (url, server) = start_mock_ws(move |mut sock, _| {
                fc_json(&mut sock);
                fc_ready(&mut sock);
                let append = fc_json(&mut sock);
                fc_begin_and_call(&mut sock, &append["input"]["input_id"]);
                fc_send(
                    &mut sock,
                    json!({
                        "type": "response.spoken.delta", "unit_index": 0,
                        "audio": base64_encode(&0.25_f32.to_le_bytes()), "sample_rate": 24000,
                    }),
                );
                fc_send(
                    &mut sock,
                    json!({
                        "type": "response.spoken.delta", "unit_index": 0,
                        "steps": [{"kind": "text", "text": "queued transcript"}],
                    }),
                );
                fc_send(
                    &mut sock,
                    json!({"type": "response.unit.committed", "unit_index": 0}),
                );
                // Reading the reply proves the transport consumed all preceding frames.
                crate::ws::write_ws_frame(&mut sock, 0x9, b"queued").unwrap();
                assert_eq!(
                    server_read_client_frame(&mut sock).unwrap(),
                    (0xA, b"queued".to_vec())
                );
                queued_tx.send(()).unwrap();
                finish_rx.recv_timeout(Duration::from_secs(3)).unwrap();
            });
            let transport = fc_transport(&url.replace("/v1/realtime", "/backend"));
            let cancel = TurnCancelToken::new();
            let events = transport.connect_omni(
                OmniSessionScope::LocalOnly, "", &[LiveToolSpec {
                    name: "propose".into(), description: "Report intent".into(),
                    parameters: json!({"type": "object", "properties": {"label": {"type": "string"}}}),
                    behavior: None, mutates_ui: false, wire_declaration: None,
                }], Arc::new(StaticCreds("")), cancel.clone(),
            ).unwrap();
            assert!(matches!(
                events.recv_timeout(Duration::from_secs(2)).unwrap(),
                RealtimeEvent::SessionReady { .. }
            ));
            let input = fc_fixture(Some(OmniAudio::MicAbsent));
            let input_revoked = input.input_revoked.clone();
            transport.try_send_omni_unit(input).unwrap();
            queued_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            match revoke {
                "session_close" => transport.close(1000, "revoked"),
                "root_cancel" => cancel.cancel("revoked"),
                "input_revoked" => input_revoked.cancel("revoked"),
                _ => unreachable!(),
            }
            let remaining: Vec<_> = std::iter::from_fn(|| events.try_recv().ok()).collect();
            assert!(
                !remaining.iter().any(|event| matches!(
                    event,
                    RealtimeEvent::AudioOut { .. }
                        | RealtimeEvent::TranscriptOut { .. }
                        | RealtimeEvent::ToolCall { .. }
                )),
                "{revoke}: {remaining:?}"
            );
            finish_tx.send(()).unwrap();
            server.join().unwrap();
        }
    }

    #[test]
    fn fc_queue_drops_oldest_audio_and_only_keeps_latest_state() {
        use super::transport::OmniEventQueue;
        let (queue, receiver) = OmniEventQueue::new(TurnCancelToken::new());
        for index in 0..100 {
            assert!(queue.push(
                OmniEvent::Event(RealtimeEvent::AudioOut {
                    pcm16_le: vec![index, 0],
                    sample_rate_hz: 24_000,
                }),
                None
            ));
            assert!(queue.push(
                OmniEvent::Event(RealtimeEvent::UserActivity {
                    active: index % 2 == 0
                }),
                None
            ));
        }
        let events: Vec<_> = std::iter::from_fn(|| receiver.try_recv().ok()).collect();
        assert_eq!(events.len(), 64);
        assert!(
            matches!(events.first(), Some(RealtimeEvent::AudioOut { pcm16_le, .. }) if pcm16_le == &[37, 0])
        );
        assert!(matches!(
            events.last(),
            Some(RealtimeEvent::UserActivity { active: false })
        ));
        assert_eq!(
            events
                .iter()
                .filter(|event| matches!(event, RealtimeEvent::UserActivity { .. }))
                .count(),
            1
        );
    }

    #[test]
    fn fc_private_scope_refuses_non_loopback_before_credentials_or_dial() {
        struct NoCredentialLookup;
        impl CredentialProvider for NoCredentialLookup {
            fn resolve(&self, _: &str) -> Result<String, TransportError> {
                panic!("scope refusal must precede credential lookup");
            }
        }
        let transport = fc_transport("ws://192.0.2.1:8080/backend");
        let error = transport
            .connect(
                "observe",
                &[],
                Arc::new(NoCredentialLookup),
                TurnCancelToken::new(),
            )
            .unwrap_err();
        assert_eq!(error.code, "E_OMNI_SCOPE");
        let error = transport
            .connect_omni(
                OmniSessionScope::Cloud {
                    endpoint: "ws://192.0.2.1:8080/backend".into(),
                },
                "observe",
                &[],
                Arc::new(NoCredentialLookup),
                TurnCancelToken::new(),
            )
            .unwrap_err();
        assert_eq!(error.code, "E_OMNI_SCOPE");
    }

    #[cfg(unix)]
    #[test]
    fn private_scratch_permissions_and_teardown() {
        use std::os::unix::fs::PermissionsExt;
        let root = {
            let scratch = PrivateScratchDir::new().unwrap();
            let root = scratch.path().unwrap().to_owned();
            assert_eq!(
                std::fs::metadata(&root).unwrap().permissions().mode() & 0o777,
                0o700
            );
            let file = scratch.write_file("synthetic.wav", &[1, 2]).unwrap();
            assert_eq!(
                std::fs::metadata(file).unwrap().permissions().mode() & 0o777,
                0o600
            );
            assert!(scratch.write_file("../other.jpeg", &[3]).is_err());
            root
        };
        assert!(!root.exists());
        let mut scratch = PrivateScratchDir::new().unwrap();
        let root = scratch.path().unwrap().to_owned();
        scratch.write_file("synthetic.jpeg", &[4]).unwrap();
        scratch.revoke().unwrap();
        assert!(!root.exists());
        assert!(scratch.write_file("later.jpeg", &[5]).is_err());
    }

    // TEST 1: Zero closed enums — fake "acme_omni_ws" injected in runtime JSON DATA connects cleanly!
    #[test]
    fn test_zero_closed_enums_fake_acme_omni_ws_data_adapter() {
        let (url, jh) = start_mock_ws(|mut sock, _req| {
            let (op, setup_bytes) = server_read_client_frame(&mut sock).unwrap();
            assert_eq!(op, 0x1);
            let setup: Value = serde_json::from_slice(&setup_bytes).unwrap();
            assert_eq!(setup["type"], "session.update");
            server_write_text(
                &mut sock,
                &json!({ "type": "session.created", "session": { "id": "acme-123" } }).to_string(),
            )
            .unwrap();
            let _ = server_read_client_frame(&mut sock);
        });

        let raw_json = json!({
            "schema_version": 2,
            "default_mode": "auto",
            "auto_mode_alias": "auto",
            "auto_resolution": { "local_voice_adapter": "cascaded_duplex", "fallback_adapter": "cascaded_duplex" },
            "adapters": {
                "acme_omni_ws": {
                    "id": "acme_omni_ws",
                    "kind": "realtime_native",
                    "wire_dialect": "openai_realtime_ws",
                    "fallback_adapter": "cascaded_duplex",
                    "allows_live_start": true,
                    "duplex": true,
                    "local_voice": false,
                    "audio_rate": 24000,
                    "output_audio_rate": 24000,
                    "enabled": true,
                    "endpoint": {
                        "url_template": url,
                        "default_host": "127.0.0.1",
                        "auth_header": "",
                        "auth_scheme": "none",
                        "credential_name": ""
                    }
                }
            }
        })
        .to_string();

        let catalog = TransportCatalog::from_json_str(&raw_json).unwrap();
        let reg = default_transport_registry(catalog);
        let t = reg.resolve(Some("acme_omni_ws")).unwrap();
        assert_eq!(t.adapter_id(), "acme_omni_ws");

        let rx = t
            .connect("hello", &[], Arc::new(StaticCreds("")), TurnCancelToken::new())
            .unwrap();
        let ev = rx.recv_timeout(Duration::from_secs(2)).unwrap();
        match ev {
            RealtimeEvent::SessionReady { session_ref, .. } => {
                assert_eq!(session_ref.as_deref(), Some("acme-123"));
            }
            other => panic!("expected SessionReady, got {other:?}"),
        }
        t.close(1000, "done");
        jh.join().unwrap();
    }

    // TEST 2: Pattern 60 framing integrity — 1000 audio chunks + 50 JPEGs + 20 concurrent cancel_response()!
    #[test]
    fn test_pattern60_framing_integrity_under_concurrent_barge_in() {
        let received_valid = Arc::new(AtomicUsize::new(0));
        let received_bg = Arc::clone(&received_valid);

        let (url, jh) = start_mock_ws(move |mut sock, _req| {
            let _ = sock.set_read_timeout(Some(Duration::from_millis(500)));
            loop {
                match server_read_client_frame(&mut sock) {
                    Ok((0x1, payload)) => {
                        let parsed: Value = serde_json::from_slice(&payload)
                            .expect("Pattern 60 violation: corrupted JSON WS frame!");
                        assert!(parsed.get("type").is_some(), "missing type field");
                        received_bg.fetch_add(1, Ordering::Relaxed);
                    }
                    Ok((0x8, _)) => break,
                    Ok(_) => {}
                    Err(ref e)
                        if e.kind() == std::io::ErrorKind::WouldBlock
                            || e.kind() == std::io::ErrorKind::TimedOut =>
                    {
                        break;
                    }
                    Err(_) => break,
                }
            }
        });

        let desc = TransportAdapterDescriptor {
            id: "test_p60".to_string(),
            kind: "realtime_native".to_string(),
            wire_dialect: Some("openai_realtime_ws".to_string()),
            endpoint: EndpointConfig {
                url_template: url,
                default_host: "127.0.0.1".to_string(),
                auth_scheme: "none".to_string(),
                ..Default::default()
            },
            backpressure: BackpressurePolicy {
                control_queue_cap: 256,
                audio_ring_cap: 64,
                ..Default::default()
            },
            ..TransportCatalog::fallback_default().adapters["cascaded_duplex"].clone()
        };
        let t = Arc::new(WsRealtimeTransport::new(
            desc,
            Arc::new(OpenAiRealtimeDialect),
            Arc::new(CircuitBreaker::new(CircuitBreakerConfig::default())),
        ));
        let _rx = t
            .connect("sys", &[], Arc::new(StaticCreds("")), TurnCancelToken::new())
            .unwrap();

        let t_a = Arc::clone(&t);
        let h_a = thread::spawn(move || {
            for seq in 0..1000 {
                let _ = t_a.try_send_audio(AudioChunk::new(vec![0u8; 64], 16_000, seq));
            }
        });
        let t_v = Arc::clone(&t);
        let h_v = thread::spawn(move || {
            for seq in 0..50 {
                let _ = t_v.offer_frame(VideoFrame::from_jpeg(vec![0xFF, 0xD8, seq as u8], 64, 64, seq));
            }
        });
        let t_c = Arc::clone(&t);
        let h_c = thread::spawn(move || {
            for _ in 0..20 {
                let _ = t_c.cancel_response("barge_in");
                thread::sleep(Duration::from_millis(1));
            }
        });
        h_a.join().unwrap();
        h_v.join().unwrap();
        h_c.join().unwrap();
        thread::sleep(Duration::from_millis(80));
        t.close(1000, "done");
        jh.join().unwrap();
        assert!(received_valid.load(Ordering::Relaxed) >= 20);
    }

    // TEST 3: Non-blocking mid-sentence tool + `interrupted` cancels `act` & suppresses trailing `turnComplete`!
    #[test]
    fn test_nonblocking_mid_sentence_tool_and_interrupted_race_guard() {
        let root_cancel = TurnCancelToken::new();
        let pool = ToolWorkerPool::new(8, 128, vec!["act".to_string()], root_cancel.clone());
        let (done_tx, done_rx) = mpsc::channel();
        let line2_ran = Arc::new(AtomicBool::new(false));
        let line2_bg = Arc::clone(&line2_ran);

        // Slow 300ms `check` runs in parallel with `act` (and does not block caller thread).
        let t0 = Instant::now();
        let tx_chk = done_tx.clone();
        pool.dispatch(
            "chk-1".to_string(),
            "check".to_string(),
            json!({ "q": "ready?" }),
            |_name, _args, _tok| {
                thread::sleep(Duration::from_millis(150));
                Ok(json!({ "ok": true }))
            },
            move |out| {
                let _ = tx_chk.send(out);
            },
        );
        // Dispatch returns immediately (<50ms).
        assert!(t0.elapsed() < Duration::from_millis(50));

        // Dispatch `act` and cancel on `interrupted` before line 2 runs.
        let tx_act = done_tx.clone();
        pool.dispatch(
            "act-1".to_string(),
            "act".to_string(),
            json!({ "lines": ["line1", "line2"] }),
            move |_name, _args, tok| {
                thread::sleep(Duration::from_millis(60));
                if tok.is_cancelled() {
                    return Err(("cancelled".to_string(), false));
                }
                line2_bg.store(true, Ordering::Release);
                Ok(json!({ "ok": true }))
            },
            move |out| {
                let _ = tx_act.send(out);
            },
        );
        thread::sleep(Duration::from_millis(15));
        pool.cancel_all("interrupted");

        let r1 = done_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        let r2 = done_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(!line2_ran.load(Ordering::Acquire), "act line 2 must NOT execute after interrupt");
        let results = [r1, r2];
        assert!(results.iter().any(|r| r.call_id == "chk-1" && !r.is_error));
        assert!(results.iter().any(|r| r.call_id == "act-1" && r.is_error));

        // Verify Gemini race guard: `interrupted` suppresses trailing `turnComplete`.
        let desc = TransportCatalog::fallback_default().adapters["cascaded_duplex"].clone();
        let mut dstate = DialectDecodeState::default();
        let evs1 = GeminiBidiDialect.decode_text(
            &desc,
            &json!({ "serverContent": { "interrupted": true } }).to_string(),
            &mut dstate,
        );
        assert!(evs1.iter().any(|e| matches!(e, RealtimeEvent::Interrupted { .. })));
        let evs2 = GeminiBidiDialect.decode_text(
            &desc,
            &json!({ "serverContent": { "turnComplete": true } }).to_string(),
            &mut dstate,
        );
        assert!(evs2.is_empty(), "trailing turnComplete after interrupted must be suppressed");
        // Next clean turnComplete passes through!
        let evs3 = GeminiBidiDialect.decode_text(
            &desc,
            &json!({ "serverContent": { "turnComplete": true } }).to_string(),
            &mut dstate,
        );
        assert!(evs3.iter().any(|e| matches!(e, RealtimeEvent::TurnComplete)));
    }

    #[test]
    fn what_still_comes_of_a_hushed_answer_is_thrown_away_and_the_next_one_is_not() {
        let desc = TransportCatalog::fallback_default().adapters["cascaded_duplex"].clone();
        let read = |codec: &dyn DialectCodec, state: &mut DialectDecodeState, message: Value| {
            let events = codec.decode_text(&desc, &message.to_string(), state);
            state.still_wanted(events).into_iter().map(|ev| match ev {
                RealtimeEvent::AudioOut { .. } => "sound".to_string(),
                RealtimeEvent::Interrupted { source } => source,
                RealtimeEvent::TurnComplete => "over".to_string(),
                other => format!("{other:?}"),
            }).collect::<Vec<_>>()
        };
        let (openai, gemini) = (&OpenAiRealtimeDialect, &GeminiBidiDialect);
        let says = |of: Value| json!({"type":"response.audio.delta", "response_id":of, "delta":"AAA="});
        let done = |of: Value, status: &str| json!({"type":"response.done", "response":{"id":of, "status":status}});
        let nothing: [&str; 0] = [];
        let long_ago = || Instant::now() - Duration::from_secs(2);

        let mut state = DialectDecodeState::default();
        assert_eq!(read(openai, &mut state, says(json!("a"))), ["sound"]);
        assert_eq!(read(openai, &mut state, done(json!("a"), "cancelled")), ["server"], "it gave way by itself");
        state.hush(Instant::now()); // that one is over, so there's nothing to throw away
        assert_eq!(read(openai, &mut state, says(json!("b"))), ["sound"]);
        state.hush(long_ago());
        assert_eq!(read(openai, &mut state, says(json!("b"))), nothing);
        // A server that doesn't know the word says its answer to the end.
        assert_eq!(read(openai, &mut state, done(json!("b"), "completed")), [HUSHED]);
        assert_eq!(read(openai, &mut state, says(json!("c"))), ["sound"]);
        assert_eq!(read(openai, &mut state, done(json!("c"), "completed")), ["over"]);

        // A server without names.
        assert_eq!(read(openai, &mut state, says(Value::Null)), ["sound"]);
        state.hush(long_ago());
        assert_eq!(read(openai, &mut state, says(Value::Null)), nothing);
        assert_eq!(read(openai, &mut state, json!({"type":"response.done"})), [HUSHED]);
        assert_eq!(read(openai, &mut state, says(Value::Null)), ["sound"]);

        // A server that closes the answer and says the rest of it under a new name.
        let begins = |of: &str| json!({"type":"response.created", "response":{"id":of}});
        let cancelled = |of: Value| json!({"type":"response.cancelled", "response_id":of});
        for hears_them in [false, true] {
            let mut state = DialectDecodeState::default();
            assert_eq!(read(openai, &mut state, says(json!("a"))), ["sound"]);
            state.hush(Instant::now());
            assert_eq!(read(openai, &mut state, cancelled(json!("a"))), [HUSHED]);
            assert_eq!(read(openai, &mut state, done(json!("a"), "cancelled")), nothing);
            if hears_them {
                read(openai, &mut state, json!({"type":"input_audio_buffer.speech_stopped"}));
            }
            read(openai, &mut state, begins("b"));
            assert_eq!(read(openai, &mut state, says(json!("b"))).is_empty(), !hears_them, "only an answer to something new is played");
            read(openai, &mut state, done(json!("b"), "completed"));
            read(openai, &mut state, begins("c"));
            assert_eq!(read(openai, &mut state, says(json!("c"))), ["sound"]);
            assert_eq!(read(openai, &mut state, done(json!("c"), "completed")), ["over"]);
            // Told to stop while nothing is under way: that leaves nothing behind.
            state.hush(Instant::now());
            assert_eq!(read(openai, &mut state, cancelled(Value::Null)), nothing);
            read(openai, &mut state, begins("d"));
            assert_eq!(read(openai, &mut state, says(json!("d"))), ["sound"]);
            assert_eq!(read(openai, &mut state, done(json!("d"), "completed")), ["over"]);
        }

        let mut state = DialectDecodeState::default();
        let says = json!({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"data":"AAA="}}]}}});
        assert_eq!(read(gemini, &mut state, says.clone()), ["sound"]);
        state.hush(long_ago());
        assert_eq!(read(gemini, &mut state, says.clone()), nothing);
        assert_eq!(read(gemini, &mut state, json!({"serverContent":{"interrupted":true}})), [HUSHED]);
        assert_eq!(read(gemini, &mut state, says), ["sound"]);
    }

    /// A server that speaks OpenAI's language, and wants to be asked for the next answer after a tool.
    fn talks_to(url: String) -> (WsRealtimeTransport, mpsc::Receiver<RealtimeEvent>) {
        let mut desc = TransportCatalog::fallback_default().adapters["cascaded_duplex"].clone();
        desc.endpoint = EndpointConfig { url_template: url, default_host: "127.0.0.1".into(), auth_scheme: "none".into(), ..Default::default() };
        desc.session_policy.send_response_create_on_tool_result = true;
        desc.backpressure.audio_ring_cap = 4;
        let live = WsRealtimeTransport::new(desc, Arc::new(OpenAiRealtimeDialect), Arc::new(CircuitBreaker::new(CircuitBreakerConfig::default())));
        let events = live.connect("", &[], Arc::new(StaticCreds("")), TurnCancelToken::new()).unwrap();
        (live, events)
    }

    #[test]
    fn a_stopped_answer_does_nothing_any_more_and_the_stop_says_which_one_it_means() {
        let (url, server) = start_mock_ws(|mut sock, _| {
            let next = |sock: &mut TcpStream| serde_json::from_slice::<Value>(&server_read_client_frame(sock).unwrap().1).unwrap();
            let says = |sock: &mut TcpStream, what: Value| server_write_text(sock, &what.to_string()).unwrap();
            let wants = |of: &str, id: &str| json!({"type":"response.function_call_arguments.done", "response_id":of, "call_id":id, "name":"look", "arguments":"{}"});
            let begins = |of: &str| json!({"type":"response.created", "response":{"id":of}});
            let done = |of: &str| json!({"type":"response.done", "response":{"id":of, "status":"completed"}});
            next(&mut sock);
            says(&mut sock, begins("a"));
            says(&mut sock, json!({"type":"response.audio.delta", "response_id":"a", "delta":"AAA="}));
            assert_eq!(next(&mut sock), json!({"type":"response.cancel", "response_id":"a"}));
            // Before it is over and after, and what a server says of it under a new name.
            for what in [wants("a", "1"), done("a"), wants("a", "2"), begins("b"), wants("b", "3"), done("b"), begins("c"), wants("a", "4"), wants("c", "5")] {
                says(&mut sock, what);
            }
            for id in ["1", "2", "3", "4"] {
                let hears = next(&mut sock);
                assert_eq!((&hears["type"], &hears["item"]["call_id"]), (&json!("conversation.item.create"), &json!(id)), "and it isn't asked for another answer");
                assert!(hears["item"]["output"].as_str().unwrap().contains("Not done: they stopped you."));
            }
        });
        let (live, events) = talks_to(url);
        let next = || events.recv_timeout(Duration::from_secs(5)).unwrap();
        while !matches!(next(), RealtimeEvent::AudioOut { .. }) {}
        live.cancel_response("voice_barge_in").unwrap();
        let wanted = loop {
            if let RealtimeEvent::ToolCall { call_id, .. } = next() { break call_id; }
        };
        assert_eq!(wanted, "5", "only what the next answer wants is carried out");
        server.join().unwrap();
    }

    #[test]
    fn what_waits_to_go_up_when_an_answer_is_stopped_still_goes_up() {
        let (reads, may_read) = mpsc::channel::<u8>();
        let (url, server) = start_mock_ws(move |mut sock, _| {
            let sent = may_read.recv().unwrap(); // until then it takes nothing, so the rest has to wait
            let mut heard = Vec::new();
            while heard.len() < sent as usize {
                let said: Value = serde_json::from_slice(&server_read_client_frame(&mut sock).unwrap().1).unwrap();
                if said["type"] == "input_audio_buffer.append" {
                    heard.push(base64_decode(&said["audio"].as_str().unwrap()[..4]).unwrap()[0]);
                }
            }
            assert_eq!(heard, (0..sent).collect::<Vec<_>>());
        });
        let (live, _events) = talks_to(url);
        let mut sent = 0;
        while live.wait_for_audio_space(Duration::from_millis(500)) {
            live.try_send_audio(AudioChunk::new(vec![sent; 1 << 20], 16_000, 0)).unwrap();
            sent += 1;
        }
        live.cancel_response("voice_barge_in").unwrap();
        reads.send(sent).unwrap();
        server.join().unwrap();
    }

    #[test]
    fn whoever_begins_to_speak_when_no_answer_is_under_way_costs_the_next_one_nothing() {
        let desc = TransportCatalog::fallback_default().adapters["cascaded_duplex"].clone();
        for (is_under_way, is_told) in [(false, true), (true, false)] {
            let mut state = DialectDecodeState::default();
            let mut read = |message: Value| {
                let events = OpenAiRealtimeDialect.decode_text(&desc, &message.to_string(), &mut state);
                state.still_wanted(events)
            };
            if is_under_way { read(json!({"type":"response.created", "response":{"id":"a"}})); }
            read(json!({"type":"input_audio_buffer.speech_started"}));
            if !is_under_way { read(json!({"type":"response.created", "response":{"id":"a"}})); }
            let over = read(json!({"type":"response.done", "response":{"id":"a", "status":"completed", "usage":{"input_tokens":3, "output_tokens":4}}}));
            assert_eq!(matches!(over[..], [RealtimeEvent::Usage { .. }, RealtimeEvent::TurnComplete]), is_told);
        }
    }

    // TEST 4: Idempotent LRU(128) call_id dedup across rotation/replay!
    #[test]
    fn test_idempotent_tool_call_dedup_lru128() {
        let dedup = ToolCallDedup::new(128);
        let pool = ToolWorkerPool::new(8, 128, vec!["act".to_string()], TurnCancelToken::new());
        let exec_count = Arc::new(AtomicUsize::new(0));
        let (tx, rx) = mpsc::channel();

        for i in 0..2 {
            let c = Arc::clone(&exec_count);
            let tx_i = tx.clone();
            pool.dispatch(
                "call-dup-42".to_string(),
                "act".to_string(),
                json!({ "line": "click 10 10" }),
                move |_n, _a, _t| {
                    c.fetch_add(1, Ordering::Relaxed);
                    Ok(json!({ "ok": true, "run": i }))
                },
                move |out| {
                    let _ = tx_i.send(out);
                },
            );
            let out = rx.recv_timeout(Duration::from_secs(2)).unwrap();
            if i == 0 {
                assert!(!out.dedup_hit);
            } else {
                assert!(out.dedup_hit);
                assert_eq!(out.result["run"], 0);
            }
        }
        assert_eq!(exec_count.load(Ordering::Relaxed), 1);

        // Verify bounded LRU eviction at 128.
        for i in 0..130 {
            dedup.insert(&format!("k-{i}"), json!(i));
        }
        assert_eq!(dedup.len(), 128);
        assert!(dedup.get("k-0").is_none());
        assert!(dedup.get("k-1").is_some() == false);
        assert_eq!(dedup.get("k-129"), Some(json!(129)));
    }

    // TEST 5: Denial count guard skips queued mutating `act` after earlier denial!
    #[test]
    fn test_denial_count_skips_queued_mutating_act() {
        let pool = ToolWorkerPool::new(8, 128, vec!["act".to_string()], TurnCancelToken::new());
        let second_ran = Arc::new(AtomicBool::new(false));
        let second_bg = Arc::clone(&second_ran);
        let (tx, rx) = mpsc::channel();

        // First `act` sleeps 50ms then fails with denial = true, bumping denial_count.
        let tx1 = tx.clone();
        pool.dispatch(
            "act-deny-1".to_string(),
            "act".to_string(),
            json!({}),
            |_n, _a, _t| {
                thread::sleep(Duration::from_millis(50));
                Err(("policy denied".to_string(), true))
            },
            move |o| {
                let _ = tx1.send(o);
            },
        );
        // Second `act` starts with the same denial count, waits on act_lock, sees the count increase!
        let tx2 = tx.clone();
        pool.dispatch(
            "act-deny-2".to_string(),
            "act".to_string(),
            json!({}),
            move |_n, _a, _t| {
                second_bg.store(true, Ordering::Release);
                Ok(json!({ "ok": true }))
            },
            move |o| {
                let _ = tx2.send(o);
            },
        );
        let o1 = rx.recv_timeout(Duration::from_secs(2)).unwrap();
        let o2 = rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(!second_ran.load(Ordering::Acquire));
        let both = [o1, o2];
        assert!(both.iter().any(|o| o.call_id == "act-deny-1" && o.is_error));
        assert!(both.iter().any(|o| o.call_id == "act-deny-2" && o.skipped_due_to_denial));
    }

    // TEST 6: Backpressure bounds (`audio_ring <= 64`, `video_slot <= 1`, drop-oldest, control preempts).
    #[test]
    fn test_backpressure_drop_oldest_and_latest_frame_mailbox() {
        let wake = Arc::new(TxWakeup::new());
        let ring = AudioRing::new(64, 1500, Arc::clone(&wake));
        let mbox = LatestFrameMailbox::new(Arc::clone(&wake));

        for seq in 0..200u64 {
            ring.push_drop_oldest(AudioChunk::new(vec![0u8; 32], 16_000, seq));
        }
        assert_eq!(ring.len(), 64);
        assert_eq!(ring.dropped_count(), 136);
        let oldest_kept = ring.pop_front().unwrap();
        assert_eq!(oldest_kept.seq, 136);

        for seq in 0..100u32 {
            mbox.publish(VideoFrame::from_jpeg(vec![seq as u8], 10, 10, seq));
        }
        assert_eq!(mbox.overwritten_count(), 99);
        let newest = mbox.take().unwrap();
        assert_eq!(newest.seq, 99);
        assert!(!mbox.has_frame());

        // Barge-in generation flush drops all stale chunks (62 remaining gen-0 + 1 gen-1) in O(1).
        ring.push_drop_oldest(AudioChunk::new(vec![1u8; 32], 16_000, 1).with_generation(1));
        ring.push_drop_oldest(AudioChunk::new(vec![2u8; 32], 16_000, 2).with_generation(2));
        assert_eq!(ring.flush_below_gen(2), 63);
        assert_eq!(ring.pop_front().unwrap().generation, 2);
    }

    // TEST 7: Circuit breaker permanent 401 bypass + 4x 503 OPEN failover to `cascaded_duplex`!
    #[test]
    fn test_circuit_breaker_permanent_401_bypass_and_503_failover() {
        // Part A: 10x 401 permanent errors keep circuit CLOSED!
        let cb = CircuitBreaker::new(CircuitBreakerConfig::default());
        let auth_err = TransportError::permanent("E_AUTH_401", "unauthorized", "fix key");
        for _ in 0..10 {
            cb.record_failure(&auth_err);
        }
        assert_eq!(cb.state(), CircuitState::Closed);

        // Part B: 4x 503 transient errors trip OPEN and `connect_with_failover` switches to `cascaded_duplex`.
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let jh = thread::spawn(move || {
            for _ in 0..4 {
                if let Ok((mut s, _)) = listener.accept() {
                    let mut buf = [0u8; 512];
                    let _ = s.read(&mut buf);
                    let _ = s.write_all(
                        b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n",
                    );
                    let _ = s.flush();
                }
            }
        });

        let raw_json = json!({
            "schema_version": 2,
            "default_mode": "auto",
            "auto_mode_alias": "auto",
            "auto_resolution": { "local_voice_adapter": "cascaded_duplex", "fallback_adapter": "cascaded_duplex" },
            "adapters": {
                "cascaded_duplex": {
                    "id": "cascaded_duplex",
                    "kind": "cascaded_duplex",
                    "wire_dialect": "local_cascade_inproc",
                    "allows_live_start": true,
                    "duplex": true,
                    "local_voice": true,
                    "audio_rate": 16000,
                    "output_audio_rate": 24000,
                    "enabled": true
                },
                "flaky_cloud": {
                    "id": "flaky_cloud",
                    "kind": "realtime_native",
                    "wire_dialect": "openai_realtime_ws",
                    "fallback_adapter": "cascaded_duplex",
                    "allows_live_start": true,
                    "duplex": true,
                    "local_voice": false,
                    "audio_rate": 24000,
                    "output_audio_rate": 24000,
                    "enabled": true,
                    "endpoint": {
                        "url_template": format!("ws://127.0.0.1:{port}/v1/realtime"),
                        "default_host": "127.0.0.1",
                        "auth_scheme": "none"
                    },
                    "circuit_breaker": {
                        "failure_rate_threshold": 0.5,
                        "minimum_volume": 4,
                        "window_s": 60,
                        "open_s": 30,
                        "half_open_probes": 3,
                        "half_open_success_threshold": 2
                    }
                }
            }
        })
        .to_string();

        let reg = default_transport_registry(TransportCatalog::from_json_str(&raw_json).unwrap());
        let flaky_desc = reg.descriptor("flaky_cloud").unwrap().clone();
        let cb_flaky = reg.circuit_breaker(&flaky_desc);

        for _ in 0..4 {
            let (t, _rx, fb_from, _reason) = reg
                .connect_with_failover(
                    Some("flaky_cloud"),
                    "sys",
                    &[],
                    Arc::new(StaticCreds("")),
                    TurnCancelToken::new(),
                )
                .unwrap();
            assert_eq!(t.adapter_id(), "cascaded_duplex");
            assert_eq!(fb_from.as_deref(), Some("flaky_cloud"));
        }
        assert_eq!(cb_flaky.state(), CircuitState::Open);
        jh.join().unwrap();
    }

    // TEST 8: Duplex 100 ms zero-PCM silence keepalive on `gemini_interactions_ws` (zero busy-spin)!
    #[test]
    fn test_duplex_silence_keepalive_100ms() {
        let keepalives = Arc::new(AtomicUsize::new(0));
        let k_bg = Arc::clone(&keepalives);

        let (url, jh) = start_mock_ws(move |mut sock, _req| {
            let _ = sock.set_read_timeout(Some(Duration::from_millis(500)));
            while let Ok((0x1, payload)) = server_read_client_frame(&mut sock) {
                let v: Value = serde_json::from_slice(&payload).unwrap();
                if v["type"] == "input.audio.append" {
                    let b64 = v["data"].as_str().unwrap();
                    let raw = base64_decode(b64).unwrap();
                    assert!(raw.iter().all(|&b| b == 0), "keepalive must be zero PCM");
                    k_bg.fetch_add(1, Ordering::Relaxed);
                }
            }
        });

        let desc = TransportAdapterDescriptor {
            id: "gemini_live_duplex_test".to_string(),
            kind: "realtime_native".to_string(),
            wire_dialect: Some("gemini_interactions_ws".to_string()),
            audio_rate: 16_000,
            endpoint: EndpointConfig {
                url_template: url,
                default_host: "127.0.0.1".to_string(),
                auth_scheme: "none".to_string(),
                ..Default::default()
            },
            session_policy: SessionPolicy {
                silence_keepalive_ms: 100,
                ..Default::default()
            },
            ..TransportCatalog::fallback_default().adapters["cascaded_duplex"].clone()
        };
        let t = WsRealtimeTransport::new(
            desc,
            Arc::new(GeminiInteractionsDialect),
            Arc::new(CircuitBreaker::new(CircuitBreakerConfig::default())),
        );
        let _rx = t
            .connect("sys", &[], Arc::new(StaticCreds("")), TurnCancelToken::new())
            .unwrap();
        thread::sleep(Duration::from_millis(370));
        t.close(1000, "done");
        jh.join().unwrap();
        assert!(
            keepalives.load(Ordering::Relaxed) >= 3,
            "expected >= 3 zero-PCM keepalives in 370 ms, got {}",
            keepalives.load(Ordering::Relaxed)
        );
    }

    // TEST 9: Offline `cascaded_duplex` parity through unified `RealtimeTransport` trait!
    #[test]
    fn test_offline_cascaded_duplex_parity() {
        let reg = default_transport_registry(TransportCatalog::fallback_default());
        let (t, rx, fb_from, _reason) = reg
            .connect_with_failover(
                Some("auto"),
                "offline assistant",
                &[],
                Arc::new(EnvCredentialProvider),
                TurnCancelToken::new(),
            )
            .unwrap();
        assert_eq!(t.adapter_id(), "cascaded_duplex");
        assert!(fb_from.is_none());
        assert!(t.is_connected());
        assert!(matches!(
            rx.recv_timeout(Duration::from_secs(1)).unwrap(),
            RealtimeEvent::SessionReady { .. }
        ));
        t.try_send_audio(AudioChunk::new(vec![0u8; 320], 16_000, 1))
            .unwrap();
        assert!(t.offer_frame(VideoFrame::from_jpeg(vec![0xFF, 0xD8], 100, 100, 1)));
        t.send_text("hello offline").unwrap();
        assert!(matches!(
            rx.recv_timeout(Duration::from_secs(1)).unwrap(),
            RealtimeEvent::TranscriptIn { text, is_final: true } if text == "hello offline"
        ));
        t.cancel_response("barge_in").unwrap();
        assert!(matches!(
            rx.recv_timeout(Duration::from_secs(1)).unwrap(),
            RealtimeEvent::Interrupted { source } if source == "barge_in"
        ));
        t.close(1000, "client_stop");
        assert!(!t.is_connected());
        let _ = Mutex::new(());
    }
}
