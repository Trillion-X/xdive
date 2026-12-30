use serde_json::{json, Value};
use std::{
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream, UdpSocket},
    path::PathBuf,
    time::Duration,
};
use xdive_service::{
    device_sync::{DeviceSyncStore, REMOTE_PLAYER_LOSS_GRACE_MS},
    output_router::OutputRoutingPolicy,
    socket::dispatch_op,
    state::{now_unix_ms, ServiceConfig, ServiceState},
    voice::delivery_receipt::*,
    ServiceHandle,
};

fn config(label: &str, voice: &TcpListener) -> (PathBuf, ServiceConfig) {
    // Never let a dead test service fall through to an installed speech server.
    static FIXTURES: std::sync::Once = std::sync::Once::new();
    FIXTURES.call_once(|| {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(format!(
            "target/receipt-engines-{}.json",
            std::process::id()
        ));
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(
            &path,
            json!({"engines":[],"own_server":{"protocol":"openai_audio_speech"}}).to_string(),
        )
        .unwrap();
        std::env::set_var("XDIVE_TTS_ENGINES_JSON", path);
    });
    // macOS limits a Unix socket path to 103 bytes, including the checkout prefix.
    let dir = PathBuf::from("/tmp").join(format!("xdive-receipt-{}-{label}", std::process::id()));
    use std::os::unix::fs::DirBuilderExt;
    fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
    fs::write(
        dir.join("voice-config.json"),
        json!({"tts_engine_id":"fixture"}).to_string(),
    )
    .unwrap();
    fs::write(
        dir.join("custom-voice-engines.json"),
        json!({"tts_engines":[{
            "id":"fixture","default_base_url":format!("http://{}/v1",voice.local_addr().unwrap())
        }]})
        .to_string(),
    )
    .unwrap();
    let cfg = ServiceConfig {
        auto_approve_rules_path: dir.join("rules.json"),
        socket_path: dir.join("s"),
        enable_native_engines: false,
        http_port: 0,
        ..Default::default()
    };
    (dir, cfg)
}
fn call(state: &ServiceState, op: &str, body: Value) -> Value {
    dispatch_op(state, op, body.as_object().unwrap(), None, None).unwrap()
}
fn follow(store: &DeviceSyncStore, body: Value) -> Value {
    store.reply_follow_op(body.as_object().unwrap())
}
fn speaker() -> Value {
    json!({"device_uid":"speaker","device_name":"Continuity Speaker","sink_class":"physical_shared","alive":true,"system_muted":false,"system_volume":0.7})
}
fn evidence() -> Value {
    json!({"audible":true,"backend":"coreaudio","rendered_ratio":1.0,"rendered_frames":100,"expected_frames":100,"effective_volume":0.6,"output_route":speaker()})
}
fn read_call(mut stream: TcpStream) -> Option<(TcpStream, String, Value)> {
    stream
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    let mut reader = BufReader::new(&mut stream);
    let mut line = String::new();
    if reader.read_line(&mut line).ok()? == 0 {
        return None;
    }
    let mut len = 0;
    loop {
        let mut header = String::new();
        if reader.read_line(&mut header).ok()? == 0 {
            return None;
        }
        if header == "\r\n" {
            break;
        }
        if let Some(v) = header.to_lowercase().strip_prefix("content-length:") {
            len = v.trim().parse().unwrap()
        }
    }
    let mut bytes = vec![0; len];
    reader.read_exact(&mut bytes).unwrap();
    // The public voice picker looks up an engine's voices independently of playback.
    if line.starts_with("GET /v1/audio/voices ") || line.starts_with("GET /v1/voices ") {
        reply(stream, json!({"voices":[]}));
        return None;
    }
    Some((
        stream,
        line,
        serde_json::from_slice(&bytes).unwrap_or_default(),
    ))
}
fn reply(mut stream: TcpStream, data: Value) {
    let body = data.to_string();
    write!(
        stream,
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
    .unwrap()
}
#[test]
fn a_virtual_default_takes_ordinary_replies_and_private_replies_require_explicit_selection() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("pin", &voice);
    let state = ServiceState::new(cfg);
    let server = std::thread::spawn(move || {
        let mut calls = vec![];
        for (mut stream, path, body) in voice.incoming().flatten().filter_map(read_call) {
            if path.starts_with("GET /v1/audio/devices ") {
                reply(
                    stream,
                    json!({"devices":[
 {"device_uid":"loom","device_name":"Studio Monitor","is_virtual":true,"is_default":true,"alive":true},
 {"device_uid":"zoom","device_name":"Aux Output","is_virtual":true,"alive":true},
 {"device_uid":"ear","device_name":"Headset","sink_class":"physical_personal","alive":false},
 {"device_uid":"muted","system_muted":true,"alive":true},
 {"device_uid":"zero","system_volume":0,"alive":true},speaker()]}),
                );
                if calls.len() == 2 {
                    break;
                }
            } else if path.starts_with("POST /v1/audio/say ") {
                calls.push(body);
                let mut played = evidence();
                played["output_route"] = json!({"device_uid":"loom","device_name":"Studio Monitor","is_virtual":true,"is_default":true,
                    "alive":true,"system_muted":false,"system_volume":0.7});
                reply(stream, played)
            } else {
                let _ = stream.flush();
                reply(stream, json!({}))
            }
        }
        calls
    });
    let (_, app) = state.subscribe_ws();
    let unpinned = call(&state, "say", json!({"text":"Play on the system default"}));
    assert_eq!(unpinned["audible"], true, "{unpinned}");
    let held = call(&state, "say", json!({"text":"Keep this private", "min_privacy_scope":"private_ear"}));
    assert_eq!(held["audible"], false, "{held}");
    assert!(held["receipt"]["audio"]["held_reply_id"].is_string(), "{held}");
    assert!(held["words"].as_str().unwrap().contains("goes into another app"), "{held}");
    assert!(frames(&app, "private_replies_changed").len() == 1);
    let first = call(&state, "say", json!({"text":"Test line","target_uid":"loom","user_pinned":true,"min_privacy_scope":"private_ear"}));
    assert_eq!(first["state"], "rendered_audible", "{first}");
    assert_eq!(first["confidence"], "medium");
    assert!(first["words"].as_str().unwrap().contains("virtual output"));
    let attempts = first["receipt"]["audio"]["recovery_attempts"]
        .as_array()
        .unwrap();
    assert_eq!(attempts.len(), 5);
    let second = call(
        &state,
        "say",
        json!({"text":"Test line","target_uid":"ear"}),
    );
    assert_eq!(second["audible"], false);
    // A disconnected headset is not permission to replay privately addressed words on wake.
    assert_eq!(second["state"], "failed");
    assert_eq!(second["receipt"]["outbox"]["queued"], false);
    assert_eq!(second["receipt"]["audio"]["latency_ms"], 0.0);
    let calls = server.join().unwrap();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0]["target_uid"], "loom");
    assert_eq!(calls[0]["user_pinned"], false);
    assert_eq!(calls[1]["target_uid"], "loom");
    assert_eq!(calls[1]["user_pinned"], true);
    assert_eq!(calls[1]["private_output"], true);
    fs::remove_dir_all(dir).unwrap();
}


#[test]
fn explicit_speech_modality_obeys_the_muted_mac_default() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("muted-default", &voice);
    let (_calls, said) = listening_server(voice, Some(json!({"default_uid":"muted","devices":[
        {"device_uid":"muted","alive":true,"system_muted":true}, speaker()
    ]})));
    let state = ServiceState::new(cfg);
    for request in [json!({"text":"Follow the Mac"}), json!({"text":"Follow the Mac","modality":"speech.text"})] {
        let receipt = call(&state, "say", request);
        assert_eq!(receipt["audible"], false, "{receipt}");
        assert!(said.try_recv().is_err(), "the other speaker got the line");
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_private_reply_with_unknown_playback_waits_for_an_explicit_replay() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("private-unknown", &voice);
    let server = std::thread::spawn(move || {
        for (stream, path, _) in voice.incoming().flatten().filter_map(read_call) {
            if path.starts_with("GET /v1/audio/devices ") {
                reply(stream, json!({"devices":[{"device_uid":"speaker","sink_class":"physical_personal",
                    "alive":true,"system_muted":false,"system_volume":0.7}],"default_uid":"speaker"}));
            } else if path.starts_with("POST /v1/audio/say ") {
                reply(stream, json!({"error":"The player exited", "error_code":"player_unavailable",
                    "backend":"coreaudio", "rendered_frames":null, "rendered_ratio":null}));
                break;
            } else {
                reply(stream, json!({}));
            }
        }
    });
    let state = ServiceState::new(cfg);
    let held = call(&state, "say", json!({"text":"Keep this private","target_uid":"speaker",
        "user_pinned":true,"min_privacy_scope":"private_ear","again":true}));
    assert_eq!(held["receipt"]["audio"]["error_code"], "private_reply_waiting", "{held}");
    assert!(held["receipt"]["audio"]["held_reply_id"].is_string());
    assert_eq!(held["receipt"]["outbox"]["queued"], false);
    assert!(held["words"].as_str().unwrap().contains("The player exited"), "{held}");
    server.join().unwrap();
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_nondefault_virtual_output_is_never_automatically_selected() {
    let store = DeviceSyncStore::new(None);
    let inventory = json!({"default_uid":"speaker","devices":[speaker(),{"device_uid":"effect",
        "device_name":"Studio Monitor","is_virtual":true,"alive":true}]});
    let plan = store.plan_with_inventory(&Value::Null, &inventory);
    assert_eq!(plan.candidates.len(), 1);
    assert_eq!(plan.candidates[0].sink.sink_id, "ca:speaker");
    assert!(store.output_plan(&json!({"target_uid":"effect", "user_pinned":false})).candidates.is_empty());
    let req = json!({"target_uid":"effect","user_pinned":true,"min_privacy_scope":"private_ear"});
    assert_eq!(store.output_plan(&req).candidates[0].sink.sink_id, "ca:effect");
}

/// Somebody who records xDive through a virtual output has picked it for what everybody may hear.
#[test]
fn a_virtual_output_picked_for_everything_gets_no_private_line_until_it_is_picked_for_those() {
    let store = DeviceSyncStore::new(None);
    store.sync_local_audio_sinks(&json!({"default_uid":"speaker","devices":[speaker(),{"device_uid":"effect",
        "device_name":"Studio Monitor","is_virtual":true,"alive":true}]}));
    let picks = |policy: Value| assert_eq!(store.output_op("sink_set_policy", &json!({"sink_id":"ca:effect","user_policy":policy})).0, 200);
    let private = json!({"min_privacy_scope":"private_ear"});
    picks(json!({"pinned_by_user":true}));
    assert_eq!(store.output_plan(&Value::Null).candidates[0].sink.sink_id, "ca:effect");
    assert!(store.output_plan(&private).candidates.is_empty());
    picks(json!({"pinned_by_user":true,"privacy_scope":"private_ear"}));
    assert_eq!(store.output_plan(&private).candidates[0].sink.sink_id, "ca:effect");
}

/// They pick another voice that can't list the outputs, or the one they have doesn't answer that for a moment. That is no reason to say nothing.
#[test]
fn a_voice_that_cannot_list_the_outputs_is_still_heard() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("lists", &voice);
    let state = ServiceState::new(cfg);
    let (calls, said) = std::sync::mpsc::channel();
    let lists = std::sync::Arc::new(std::sync::atomic::AtomicU16::new(200));
    let can_list = std::sync::Arc::clone(&lists);
    std::thread::spawn(move || {
        for (mut stream, path, body) in voice.incoming().flatten().filter_map(read_call) {
            let status = if path.starts_with("GET /v1/audio/devices ") { can_list.load(std::sync::atomic::Ordering::Acquire) } else { 503 };
            if path.starts_with("POST /v1/audio/say ") {
                let _ = calls.send(body);
                reply(stream, evidence());
            } else if status == 200 {
                reply(stream, json!({"default_uid":"speaker","target_uid":"speaker","devices":[speaker()]}));
            } else {
                let _ = write!(stream, "HTTP/1.1 {status} No\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            }
        }
    });
    // It lists them, it doesn't answer for a moment, and another voice was picked, which can't list any.
    for (status, expected) in [(200, json!("speaker")), (503, json!("speaker")), (404, Value::Null)] {
        lists.store(status, std::sync::atomic::Ordering::Release);
        let answer = call(&state, "say", json!({"text":"Low Tide is on."}));
        assert_eq!(answer["ok"], true, "{answer}");
        assert_eq!(said.recv_timeout(Duration::from_secs(5)).expect("nobody said it")["target_uid"], expected);
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn macos_default_controls_unpinned_speech_even_when_silent() {
    let store = DeviceSyncStore::new(None);
    let headset = json!({"device_uid":"headset","alive":true,"sink_class":"physical_personal",
        "route_active":true,"in_use_or_worn":true});
    let mut default = speaker();
    let inventory = |default: &Value| json!({"default_uid":"speaker","devices":[default, headset]});
    let plan = store.plan_with_inventory(&Value::Null, &inventory(&default));
    assert_eq!(plan.candidates.len(), 1);
    assert_eq!(plan.candidates[0].sink.sink_id, "ca:speaker");
    for (field, value, why) in [
        ("system_muted", json!(true), "The output is muted"),
        ("system_volume", json!(0), "The volume is too low"),
        ("alive", json!(false), "The output is disconnected"),
    ] {
        let previous = std::mem::replace(&mut default[field], value);
        let plan = store.plan_with_inventory(&Value::Null, &inventory(&default));
        assert!(plan.candidates.is_empty());
        assert_eq!(plan.rejected["ca:speaker"], why);
        let explicit = store.output_plan(&json!({"target_uid":"headset"}));
        assert_eq!(explicit.candidates[0].sink.sink_id, "ca:headset");
        default[field] = previous;
    }
}
#[test]
fn unavailable_voice_dispatches_visual_then_queues_once_without_subscribers() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("dead", &voice);
    let state = ServiceState::new(cfg);
    drop(voice);
    let (_, rx) = state.subscribe_ws();
    let result = call(&state, "say", json!({"text":"Display"}));
    assert_eq!(result["state"], "delivered_visual_only", "{result}");
    assert_eq!(result["spoken"], false);
    for event in ["desk:event", "desk:event_receipt"] {
        let v: Value =
            serde_json::from_str(&rx.recv_timeout(Duration::from_secs(1)).unwrap()).unwrap();
        assert_eq!(v["type"], event);
    }
    drop(rx);
    let queued = call(&state, "say", json!({"text":"Keep once"}));
    assert_eq!(queued["state"], "queued_offline");
    assert_eq!(queued["receipt"]["visual"]["ws_subscriber_count"], 0);
    let wake =
        || follow(state.device_sync(), json!({"action":"deliver_on_wake"}))["delivered"].clone();
    let lines = wake();
    assert_eq!(lines.as_array().unwrap().len(), 1);
    assert_eq!(lines[0]["text"], "Keep once");
    assert_eq!(wake(), json!([]));
    fs::remove_dir_all(dir).unwrap();
}
#[test]
fn output_router_seq_handoff_and_lease_expiry() {
    let store = DeviceSyncStore::new(None);
    for id in ["mac", "iphone"] {
        let sink = json!({"sink_id":id,"surface_id":id,"capabilities":["speech.text"],"transport":{"kind":"xdive_ws_surface"}});
        assert_eq!(store.output_op("sink_register", &sink).0, 200);
        assert_eq!(
            follow(
                &store,
                json!({"action":"add_part","reply_id":"r","text":id})
            )["ok"],
            true
        );
    }
    for (i, id) in ["mac", "iphone"].iter().enumerate() {
        let touch = store
            .device_attention_set_with_context(id, Some("mic_speech_onset"), Some("mic"))
            .unwrap();
        assert_eq!(touch["seq"], i + 1);
        assert_eq!(touch["companion_input_id"], "mic");
        let plan = store.output_plan(&json!({}));
        assert_eq!(plan.candidates[0].sink.sink_id, *id);
        assert_eq!(
            follow(
                &store,
                json!({"action":"next_part","reply_id":"r","surface_id":id})
            )["part"]["key"],
            i
        );
        assert_eq!(
            follow(
                &store,
                json!({"action":"ack_part","reply_id":"r","surface_id":id,"key":i})
            )["ok"],
            true
        );
    }
    assert_eq!(
        follow(
            &store,
            json!({"action":"next_part","reply_id":"r","surface_id":"mac"})
        )["ok"],
        false
    );
    store.output_op(
        "sink_heartbeat",
        &json!({"sink_id":"iphone","telemetry":{"lease_ttl_ms":0}}),
    );
    assert!(store.output_plan(&json!({})).candidates.is_empty());
}
#[test]
fn open_signal_adapters_and_runtime_exec_refusal() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("open", &voice);
    let mut service = ServiceHandle::start(cfg).unwrap();
    drop(voice);
    let http = |method: &str, path: &str, data: Value| {
        let mut s = TcpStream::connect(service.http_addr()).unwrap();
        let body = data.to_string();
        write!(s,"{method} {path} HTTP/1.1\r\nHost: {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",service.http_addr(),body.len()).unwrap();
        let mut response = String::new();
        s.read_to_string(&mut response).unwrap();
        response
    };
    let refused = http(
        "POST",
        "/v1/sinks/register",
        json!({"sink_id":"bad","source":"local_catalog","transport":{"kind":"exec_pipe"}}),
    );
    assert!(
        refused.contains("403 Forbidden") && refused.contains("EXEC_PIPE_LOCAL_ONLY"),
        "{refused}"
    );
    let osc = UdpSocket::bind("127.0.0.1:0").unwrap();
    osc.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let web = TcpListener::bind("127.0.0.1:0").unwrap();
    for (id, kind, addr) in [
        (
            "bci",
            "osc_udp",
            format!("udp://{}/xdive/cue", osc.local_addr().unwrap()),
        ),
        (
            "parrot",
            "http_post",
            format!("http://{}/speak", web.local_addr().unwrap()),
        ),
    ] {
        let registered = http(
            "POST",
            "/v1/sinks/register",
            json!({"sink_id":id,"capabilities":[{"modality":format!("novel.{id}")}],"transport":{"kind":kind,"endpoint":addr}}),
        );
        assert!(registered.contains("200 OK"), "{registered}");
        assert!(http(
            "POST",
            &format!("/v1/sinks/{id}/heartbeat"),
            json!({"telemetry":{"alive":true}})
        )
        .contains("200 OK"));
        assert!(http(
            "POST",
            &format!("/v1/sinks/{id}/policy"),
            json!({"policy":{"priority_bias":1}})
        )
        .contains("200 OK"));
    }
    assert!(http("GET", "/v1/sinks", json!({})).contains("parrot"));
    assert!(http(
        "POST",
        "/v1/output/plan",
        json!({"profile":"custom_signal","modality":"novel.bci"})
    )
    .contains("osc_udp"));
    let receiver = std::thread::spawn(move || {
        let (stream, _, body) = read_call(web.accept().unwrap().0).unwrap();
        reply(stream, json!({"ok":true}));
        body
    });
    let (_, rx) = service.state().subscribe_ws();
    for id in ["bci", "parrot"] {
        let sent = call(
            service.state(),
            "say",
            json!({"profile":"custom_signal","sink_id":id,"text":"Pulse"}),
        );
        assert_eq!(sent["state"], "dispatched_to_sink", "{sent}");
        assert_eq!(sent["audible"], false);
        assert!(http("DELETE", &format!("/v1/sinks/{id}"), json!({})).contains("200 OK"));
    }
    let mut data = [0u8; 100];
    let n = osc.recv(&mut data).unwrap();
    assert!(data[..n].starts_with(b"/xdive/cue\0"));
    assert!(data[..n].windows(5).any(|v| v == b"Pulse"));
    assert_eq!(receiver.join().unwrap()["text"], "Pulse");
    drop(rx);
    service.stop();
    fs::remove_dir_all(dir).unwrap();
}
#[test]
fn every_state_and_confidence_is_honest_and_hardware_evidence_is_required() {
    use AudibilityConfidence::*;
    use DeliveryState::*;
    use VisualDeliveryState::*;
    let p = OutputRoutingPolicy::default();
    for patch in [
        json!({"system_muted":true}),
        json!({"alive":false}),
        json!({"system_volume":0}),
        json!({"sink_class":"virtual_capture"}),
        json!({"device_uid":"different"}),
    ] {
        let mut v = evidence();
        v["output_route"]
            .as_object_mut()
            .unwrap()
            .extend(patch.as_object().unwrap().clone());
        assert!(
            !evaluate_audibility(
                &AudioDeliveryDetail::from_response(&v, Some("speaker"), false),
                &p.audibility_gate
            )
            .0
        );
    }
    for patch in [
        json!({"rendered_ratio":0.7}),
        json!({"rendered_frames":0}),
        json!({"effective_volume":0}),
        json!({"backend":"mute"}),
        json!({"stopped":true}),
        json!({"interrupted_by":"preempted"}),
        json!({"error":"failed"}),
        json!({"audible":false}),
    ] {
        let mut v = evidence();
        v.as_object_mut()
            .unwrap()
            .extend(patch.as_object().unwrap().clone());
        assert!(
            !evaluate_audibility(
                &AudioDeliveryDetail::from_response(&v, Some("speaker"), false),
                &p.audibility_gate
            )
            .0
        );
    }
    let mut r = build_delivery_receipt(
        AudioDeliveryDetail::from_response(&json!({"ok":true}), Option::None, false),
        &p.audibility_gate,
        0,
        false,
        Option::None,
    );
    assert_eq!(r.state, RenderedUnverifiedOrMismatch);
    for state in [
        Synthesized,
        DispatchedToSink,
        RenderedAudible,
        RenderedUnverifiedOrMismatch,
        DeliveredVisualOnly,
        QueuedOffline,
        Failed,
    ] {
        for visual in [
            RenderedAcked,
            DispatchedToClients,
            SuppressedByUser,
            NoVisualClientConnected,
            SkippedSynthesizeOnly,
        ] {
            for confidence in [High, Medium, Low, None] {
                r.state = state;
                r.visual.state = visual;
                r.confidence = confidence;
                r.audible = state == RenderedAudible;
                assert!(!r.human_perception_verified);
                for name in [Option::None, Some("They heard you")] {
                    let words = format_truthful_words(&r, name);
                    assert!(!words.contains("They heard you") && !words.contains("saw your words"));
                }
            }
        }
    }
}

#[test]
fn remote_ws_handoff_cannot_replay_an_unacknowledged_dispatch() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("remote", &voice);
    let state = ServiceState::new(cfg);
    drop(voice);
    let (_, rx) = state.subscribe_ws_for_surface(Some("mac"));
    let (_, other) = state.subscribe_ws_for_surface(Some("iphone"));
    let (_, desk) = state.subscribe_ws();
    let store = state.device_sync();
    for surface in ["mac", "iphone"] {
        call(
            &state,
            "sink_register",
            json!({"sink_id":surface,"surface_id":surface,"capabilities":["speech.text"],"transport":{"kind":"xdive_ws_surface"}}),
        );
    }
    for _ in 0..2 {
        let notice: Value = serde_json::from_str(&desk.try_recv().unwrap()).unwrap();
        assert_eq!(notice["type"], "sink:notice");
    }
    store
        .device_attention_set_with_context("mac", Some("mic_speech_onset"), None)
        .unwrap();
    let said = call(&state, "say", json!({"reply_id":"line","text":"Part one"}));
    assert_eq!(said["state"], "dispatched_to_sink");
    let event = rx
        .try_iter()
        .map(|v| serde_json::from_str::<Value>(&v).unwrap())
        .find(|v| v["type"] == "output:dispatch")
        .unwrap();
    assert_eq!(event["part"]["key"], 0);
    assert_eq!(event["surface_id"], "mac");
    assert_eq!(said["receipt"]["visual"]["ws_subscriber_count"], 1);
    assert!(other.try_recv().is_err() && desk.try_recv().is_err());
    drop(rx);
    assert_eq!(
        state.send_ws_to_surface("mac", &json!({"text":"private"})),
        0
    );
    assert_eq!(state.send_ws_to_surface("", &json!({})), 0);
    let missed = call(
        &state,
        "say",
        json!({"reply_id":"offline","text":"Private line"}),
    );
    assert_eq!(missed["ok"], false, "{missed}");
    assert_eq!(missed["receipt"]["audio"]["dispatched"], false);
    assert_eq!(missed["receipt"]["outbox"]["queued"], false);
    assert!(other.try_recv().is_err() && desk.try_recv().is_err());
    store
        .device_attention_set_with_context("iphone", Some("touch"), None)
        .unwrap();
    let stale = call(
        &state,
        "say",
        json!({"sink_id":"mac","text":"Old destination"}),
    );
    assert_eq!(stale["ok"], false);
    assert!(other.try_recv().is_err() && desk.try_recv().is_err());
    let ack = |surface: &str| {
        follow(
            store,
            json!({"action":"ack_part","reply_id":"line","surface_id":surface,"key":0}),
        )
    };
    assert_eq!(ack("mac")["ok"], false);
    let next = follow(
        store,
        json!({"action":"next_part","reply_id":"line","surface_id":"iphone"}),
    );
    assert!(next["part"].is_null());
    assert_eq!(ack("iphone")["ok"], false);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn output_router_pin_survives_disconnect_and_ties_have_stable_order() {
    let store = DeviceSyncStore::new(None);
    let private = json!({"device_uid":"ear","device_name":"Headset","alive":true,"sink_class":"physical_personal"});
    store.sync_local_audio_sinks(&json!({"devices":[speaker(),private]}));
    let plan = store.output_plan(&json!({}));
    assert_eq!(plan.candidates.len(), 1, "failover cannot lower privacy");
    assert_eq!(plan.candidates[0].sink.sink_id, "ca:ear");
    assert_eq!(
        store
            .output_op(
                "sink_set_policy",
                &json!({"sink_id":"ca:ear","policy":{"pinned_by_user":true}})
            )
            .0,
        200
    );
    store.sync_local_audio_sinks(&json!({"devices":[speaker()]}));
    let plan = store.output_plan(&json!({}));
    assert!(plan.pinned && plan.candidates.is_empty());
    let other = DeviceSyncStore::new(None);
    for (id, ms) in [("c", 4), ("b", 1), ("a", 1)] {
        other.output_op("sink_register",&json!({"sink_id":id,"capabilities":["signal.new"],"transport":{"kind":"osc_udp"},"telemetry":{"latency_ms":ms}}));
    }
    let plan = other.output_plan(&json!({"profile":"custom_signal","modality":"signal.new"}));
    assert_eq!(plan.candidates[0].sink.sink_id, "a");
}

#[test]
fn output_router_honors_server_pin_even_when_it_disappears() {
    let store = DeviceSyncStore::new(None);
    let inventory = json!({"devices":[speaker()],"target_uid":"absent"});
    for req in [
        json!({}),
        json!({"target_uid":"speaker"}),
        json!({"sink_id":"ca:speaker"}),
    ] {
        let plan = store.plan_with_inventory(&req, &inventory);
        assert!(plan.pinned && plan.candidates.is_empty());
    }
    let plan = store.plan_with_inventory(&json!({}), &Value::Null);
    assert!(plan.pinned && plan.candidates.is_empty());
    let plan = store.plan_with_inventory(
        &json!({}),
        &json!({"devices":[speaker()],"target_uid":null}),
    );
    assert_eq!(plan.candidates[0].sink.sink_id, "ca:speaker");
}

#[test]
fn delivery_receipt_retries_only_a_confirmed_zero_frame_disconnect() {
    for (label, frames, should_retry) in [
        ("zero", json!(0), true),
        ("partial", json!(10), false),
        ("unknown", Value::Null, false),
    ] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config(label, &voice);
        let state = ServiceState::new(cfg);
        let worker = std::thread::spawn(move || {
            let mut sent = Vec::new();
            for (stream, path, body) in voice.incoming().flatten().filter_map(read_call) {
                if path.starts_with("GET /v1/audio/devices ") {
                    reply(
                        stream,
                        json!({"devices":[{"device_uid":"first","alive":true},speaker()]}),
                    );
                } else if path.starts_with("POST /v1/audio/say ") {
                    sent.push(body["target_uid"].clone());
                    if body["target_uid"] == "first" {
                        reply(
                            stream,
                            json!({"audible":false,"backend":"coreaudio","rendered_frames":frames,
                            "expected_frames":100,"interrupted_by":"device_disconnect","error_code":"target_unavailable"}),
                        );
                        if !should_retry {
                            break;
                        }
                    } else {
                        reply(stream, evidence());
                        break;
                    }
                } else {
                    reply(stream, json!({}));
                }
            }
            sent
        });
        let result = call(&state, "say", json!({"text":"A single line"}));
        assert_eq!(result["audible"], should_retry, "{result}");
        if should_retry {
            assert_eq!(
                result["receipt"]["audio"]["recovery_attempts"][0]["sink_id"],
                "ca:first"
            );
        } else {
            assert_eq!(result["receipt"]["audio"]["target_uid"], "first");
        }
        assert_eq!(
            json!(worker.join().unwrap()),
            if should_retry {
                json!(["first", "speaker"])
            } else {
                json!(["first"])
            }
        );
        fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn synthesis_never_dispatches_visual_audio_or_outbox_events() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("synthesis", &voice);
    let state = ServiceState::new(cfg);
    let (_, rx) = state.subscribe_ws();
    let worker = std::thread::spawn(move || {
        let (mut stream, path, _) = voice.incoming().flatten().find_map(read_call).unwrap();
        assert!(path.starts_with("POST /v1/audio/speech "), "{path}");
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nRIFF")
            .unwrap();
    });
    let result = call(
        &state,
        "say",
        json!({"text":"Prepare", "synthesize_only":true}),
    );
    assert_eq!(result["state"], "synthesized", "{result}");
    assert_eq!(result["bytes"], 4);
    assert_eq!(result["audible"], false);
    assert_eq!(result["receipt"]["outbox"]["queued"], false);
    assert!(rx.try_recv().is_err());
    worker.join().unwrap();
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn output_router_user_pin_survives_restart_and_can_be_released_while_offline() {
    let dir = std::env::temp_dir().join(format!("xdive-output-prefs-{}", std::process::id()));
    let store = DeviceSyncStore::new(Some(&dir));
    store.sync_local_audio_sinks(&json!({"devices":[{"device_uid":"ear","alive":true},speaker()]}));
    let pin = |value| json!({"sink_id":"ca:ear","policy":{"pinned_by_user":value}});
    assert_eq!(store.output_op("sink_set_policy", &pin(true)).0, 200);
    drop(store);
    let store = DeviceSyncStore::new(Some(&dir));
    store.sync_local_audio_sinks(&json!({"devices":[speaker()]}));
    let plan = store.output_plan(&json!({}));
    assert!(plan.pinned && plan.candidates.is_empty());
    assert_eq!(store.output_op("sink_set_policy", &pin(false)).0, 200);
    assert_eq!(
        store.output_plan(&json!({})).candidates[0].sink.sink_id,
        "ca:speaker"
    );
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn stopping_during_discovery_prevents_the_pending_line_from_playing() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("stop", &voice);
    let state = ServiceState::new(cfg);
    std::thread::scope(|scope| {
        let line = scope.spawn(|| call(&state, "say", json!({"text":"A cancelled line"})));
        let mut requests = voice.incoming().flatten().filter_map(read_call);
        let (inventory, path, _) = requests.next().unwrap();
        assert!(path.starts_with("GET /v1/audio/devices "));
        let stop = scope.spawn(|| state.voice_runtime().speaker().stop());
        let (cancel, path, _) = requests.next().unwrap();
        assert!(path.starts_with("POST /v1/audio/stop "));
        reply(cancel, json!({"stopped":true}));
        reply(inventory, json!({"devices":[speaker()]}));
        stop.join().unwrap();
        let result = line.join().unwrap();
        assert_eq!(result["receipt"]["audio"]["stopped_early"], true);
        assert_eq!(result["spoken"], false);
        voice.set_nonblocking(true).unwrap();
        assert!(voice.accept().is_err());
    });
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn output_router_rejects_a_new_destination_reusing_a_pinned_id() {
    let store = DeviceSyncStore::new(None);
    let sink = |port| {
        json!({"sink_id":"personal","capabilities":["speech.text"],
        "transport":{"kind":"http_post","endpoint":format!("http://127.0.0.1:{port}/speak")}})
    };
    assert_eq!(store.output_op("sink_register", &sink(1234)).0, 200);
    let pin = json!({"sink_id":"personal","policy":{"pinned_by_user":true}});
    assert_eq!(store.output_op("sink_set_policy", &pin).0, 200);
    assert_eq!(store.output_op("sink_unregister", &pin).0, 200);
    assert_eq!(store.output_op("sink_register", &sink(4321)).0, 403);
    assert!(store.output_plan(&json!({})).candidates.is_empty());
    assert_eq!(store.output_op("sink_register", &sink(1234)).0, 200);
    assert_eq!(
        store.output_plan(&json!({})).candidates[0].sink.sink_id,
        "personal"
    );
}

#[test]
fn queued_room_audio_is_cancelled_when_a_pin_or_attention_changes() {
    for change in ["pin", "attention", "server-pin"] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config(&format!("waiting-{change}"), &voice);
        let state = ServiceState::new(cfg);
        let store = state.device_sync();
        std::thread::scope(|scope| {
            let turn = state.tts_echo().takes_its_turn();
            let line = scope.spawn(|| state.say_aloud("Private line", None, None, false));
            let (stream, path, _) = voice.incoming().flatten().find_map(read_call).unwrap();
            assert!(path.starts_with("GET /v1/audio/devices "));
            let mut inventory = json!({"devices":[speaker(),{"device_uid":"ear","alive":false}]});
            if change == "server-pin" {
                inventory["target_uid"] = Value::Null;
            }
            reply(stream, inventory.clone());
            let deadline = std::time::Instant::now() + Duration::from_secs(3);
            while state.tts_echo().queued_lines() == 0 {
                assert!(std::time::Instant::now() < deadline);
                std::thread::yield_now();
            }
            if change == "pin" {
                assert_eq!(
                    store
                        .output_op(
                            "sink_set_policy",
                            &json!({"sink_id":"ca:ear","policy":{"pinned_by_user":true}})
                        )
                        .0,
                    200
                );
            } else if change == "attention" {
                store.device_attention_set("phone").unwrap();
            }
            drop(turn);
            if change == "server-pin" {
                let (stream, path, _) = voice.incoming().flatten().find_map(read_call).unwrap();
                assert!(path.starts_with("GET /v1/audio/devices "));
                inventory["target_uid"] = json!("ear");
                reply(stream, inventory);
            }
            assert_no_more_requests(&voice, &line);
            let said = line.join().unwrap();
            assert!(!said.ok && !said.audio.user_pinned, "{said:?}");
            if change == "server-pin" {
                assert!(store.output_plan(&json!({})).pinned);
            }
        });
        fs::remove_dir_all(dir).unwrap();
    }
}

fn assert_no_more_requests<T>(listener: &TcpListener, job: &std::thread::ScopedJoinHandle<'_, T>) {
    listener.set_nonblocking(true).unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    while !job.is_finished() {
        if let Ok((stream, _)) = listener.accept() {
            if let Some((stream, path, _)) = read_call(stream) {
                reply(stream, json!({}));
                panic!("unexpected request: {path}");
            }
        }
        assert!(std::time::Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(2));
    }
    assert!(listener.accept().is_err());
}

#[test]
fn incomplete_pins_cannot_select_a_default_or_empty_uid() {
    let store = DeviceSyncStore::new(None);
    store.sync_local_audio_sinks(&json!({"devices":[speaker(),{"device_uid":"  ","alive":true}]}));
    for req in [
        json!({"user_pinned":true}),
        json!({"user_pinned":true,"target_uid":null}),
        json!({"target_uid":""}),
        json!({"target_uid":"  "}),
    ] {
        let plan = store.output_plan(&req);
        assert!(plan.pinned && plan.candidates.is_empty(), "{req}");
    }
}

#[test]
fn bluetooth_requires_headphone_evidence_or_an_explicit_policy() {
    let store = DeviceSyncStore::new(None);
    for transport in ["blue", "blea", "Bluetooth", "bluetooth_le"] {
        let room = json!({"device_uid":"room","alive":true,"transport":transport,
            "sink_class":"physical_personal","privacy_scope":"private_ear"});
        let ear = json!({"device_uid":"ear","alive":true,"transport":transport,
            "sink_class":"physical_personal","data_source":"headphones"});
        store.sync_local_audio_sinks(&json!({"devices":[room,ear]}));
        let plan = store.output_plan(&json!({"min_privacy_scope":"private_ear"}));
        assert_eq!(plan.candidates.len(), 1);
        assert_eq!(plan.candidates[0].sink.sink_id, "ca:ear");
        let plan = store.output_plan(&json!({"target_uid":"room"}));
        assert_eq!(plan.candidates[0].sink.privacy_scope, "shared_room");
        assert_eq!(
            plan.candidates[0].sink.telemetry["sink_class"],
            "physical_shared"
        );
    }
    store.sync_local_audio_sinks(
        &json!({"devices":[{"device_uid":"room","alive":true,"route_kind":"bluetooth"}]}),
    );
    assert!(store
        .output_plan(&json!({"min_privacy_scope":"private_ear"}))
        .candidates
        .is_empty());
    assert_eq!(
        store
            .output_op(
                "sink_set_policy",
                &json!({"sink_id":"ca:room","policy":{"privacy_scope":"private_ear"}})
            )
            .0,
        200
    );
    assert_eq!(
        store.output_plan(&json!({})).candidates[0]
            .sink
            .privacy_scope,
        "private_ear"
    );
}

#[test]
fn zero_gain_and_unknown_hardware_cannot_certify_playback() {
    let gate = OutputRoutingPolicy::default().audibility_gate;
    for (key, value, reason) in [
        ("request_volume", json!(0), "Output volume is too low"),
        ("request_volume", json!(-0.1), "Output volume is too low"),
        ("effective_volume", json!(0), "Output volume is too low"),
        ("effective_volume", Value::Null, "volume_state_unknown"),
        ("system_muted", Value::Null, "mute_state_unknown"),
        ("system_volume", Value::Null, "volume_state_unknown"),
    ] {
        let mut v = evidence();
        if key.starts_with("system_") {
            v["output_route"][key] = value;
        } else {
            v[key] = value;
        }
        let r = build_delivery_receipt(
            AudioDeliveryDetail::from_response(&v, None, false),
            &gate,
            0,
            false,
            None,
        );
        assert_eq!(r.state, DeliveryState::RenderedUnverifiedOrMismatch, "{v}");
        assert!(!r.audible);
        assert_eq!(r.reason.as_deref(), Some(reason));
    }
}

#[test]
fn partial_playback_and_broken_responses_never_retry_a_voice_or_engine() {
    use xdive_service::voice::{own_voice_echo::TtsEchoTracker, speaks_with::Speaker};
    for (status, body) in [
        (400, json!({"rendered_frames":17})),
        (422, json!({"partial":true,"rendered_frames":0})),
        (200, Value::Null),
    ] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        // Both engines use this listener, so a single counter catches either replay path.
        let url = format!("http://{}/v1", voice.local_addr().unwrap());
        let speaker = Speaker::of(
            &json!({
                "engines":[{"id":"one","default_base_url":url},{"id":"two","default_base_url":url}],
                "default_selection_policy":{"fallback_engine_id":"two"}
            }),
            &json!({"tts_engine_id":"one"}),
            std::sync::Arc::new(TtsEchoTracker::from_roots(&[])),
            Default::default(),
        );
        std::thread::scope(|scope| {
            let line = scope.spawn(|| speaker.say_as("Once", &|_, _| Some("first".into()), &|_, _| (), 1., false, &|| true));
            let (mut stream, path, _) = voice.incoming().flatten().find_map(read_call).unwrap();
            assert!(path.starts_with("POST /v1/audio/say "));
            let data = body.to_string();
            let length = if body.is_null() { 100 } else { data.len() };
            write!(stream,"HTTP/1.1 {status} response\r\nContent-Length: {length}\r\nConnection: close\r\n\r\n{data}").unwrap();
            drop(stream);
            assert_no_more_requests(&voice, &line);
            let said = line.join().unwrap();
            assert!(!said.ok);
            if body.is_null() {
                assert!(said.is_unsure);
            } else {
                assert_eq!(said.audio.status_code, Some(status));
                assert_eq!(
                    said.audio.rendered_frames,
                    body["rendered_frames"].as_u64().unwrap()
                );
                assert_eq!(said.audio.partial, body["partial"] == true);
            }
        });
    }
}

#[test]
fn write_and_rename_failures_reject_both_offline_lines_and_pin_updates() {
    for obstacle in ["reply-follow-state.json.tmp", "reply-follow-state.json"] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config(obstacle, &voice);
        drop(voice);
        let state = ServiceState::new(cfg);
        let store = state.device_sync();
        store.sync_local_audio_sinks(&json!({"devices":[speaker()]}));
        let blocked = dir.join(obstacle);
        fs::create_dir(&blocked).unwrap();
        let (code, result) = store.output_op(
            "sink_set_policy",
            &json!({"sink_id":"ca:speaker","policy":{"pinned_by_user":true}}),
        );
        assert_eq!(code, 500);
        assert_eq!(result["ok"], false);
        assert!(result["error"].is_string());
        assert!(!store.output_plan(&json!({})).pinned);
        let saved = store.keep_offline_line("Rejected", None);
        assert_eq!(saved["ok"], false);
        assert!(saved["seq"].is_null() && saved["error"].is_string());
        let result = call(&state, "say", json!({"text":"No write"}));
        assert_eq!(result["ok"], false, "{result}");
        assert!(result["error"].is_string());
        assert_eq!(result["receipt"]["outbox"]["queued"], false);
        assert_eq!(result["state"], "failed");
        fs::remove_dir(blocked).unwrap();
        assert_eq!(store.keep_offline_line("Saved", None)["seq"], 1);
        let restarted = DeviceSyncStore::new(Some(&dir));
        let due = follow(&restarted, json!({"action":"deliver_on_wake"}));
        assert_eq!(due["delivered"], json!([{"seq":1,"text":"Saved"}]));
        fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn only_the_bound_websocket_receives_the_private_part_and_transcript() {
    fn frame(reader: &mut BufReader<TcpStream>) -> Value {
        let mut header = [0; 2];
        reader.read_exact(&mut header).unwrap();
        assert_eq!(header[0], 0x81);
        let size = match header[1] {
            126 => {
                let mut b = [0; 2];
                reader.read_exact(&mut b).unwrap();
                u16::from_be_bytes(b) as usize
            }
            127 => {
                let mut b = [0; 8];
                reader.read_exact(&mut b).unwrap();
                u64::from_be_bytes(b) as usize
            }
            n => n as usize,
        };
        let mut bytes = vec![0; size];
        reader.read_exact(&mut bytes).unwrap();
        serde_json::from_slice(&bytes).unwrap()
    }
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("bound-ws", &voice);
    let mut service = ServiceHandle::start(cfg).unwrap();
    drop(voice);
    let open = |path: &str| {
        let addr = service.http_addr();
        let mut stream = TcpStream::connect(addr).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        let upgrade = if path.starts_with("/ws") {
            "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        } else {
            ""
        };
        write!(
            stream,
            "GET {path} HTTP/1.1\r\nHost: {addr}\r\n{upgrade}\r\n"
        )
        .unwrap();
        let mut reader = BufReader::new(stream);
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        assert!(
            line.starts_with(if upgrade.is_empty() {
                "HTTP/1.1 200"
            } else {
                "HTTP/1.1 101"
            }),
            "{line}"
        );
        loop {
            line.clear();
            assert!(reader.read_line(&mut line).unwrap() > 0);
            if line == "\r\n" {
                break;
            }
        }
        reader
    };
    let mut target = open("/ws?surface_id=phone%3A1");
    let mut other = open("/ws?surface_id=phone%3A2");
    let mut desk = open("/v1/desk/stream?surface_id=phone%3A1");
    assert_eq!(frame(&mut target)["type"], "state");
    assert_eq!(frame(&mut other)["type"], "state");
    let mut snapshot = String::new();
    for _ in 0..3 {
        desk.read_line(&mut snapshot).unwrap();
    }
    assert!(snapshot.contains("desk:snapshot"));
    let state = service.state();
    let store = state.device_sync();
    assert_eq!(
        store
            .output_op(
                "sink_register",
                &json!({"sink_id":"phone","surface_id":"phone:1",
        "capabilities":["speech.text"],"transport":{"kind":"xdive_ws_surface"}})
            )
            .0,
        200
    );
    store.device_attention_set("phone:1").unwrap();
    let result = call(
        state,
        "say",
        json!({"text":"Private text","aloud":"Private audio"}),
    );
    assert_eq!(result["state"], "dispatched_to_sink", "{result}");
    assert_eq!(result["receipt"]["visual"]["ws_subscriber_count"], 1);
    // FIFO marker proves that neither of the other streams carried an earlier private event.
    assert_eq!(state.broadcast_ws(&json!({"type":"marker"})), 3);
    assert_eq!(frame(&mut target)["part"]["text"], "Private audio");
    assert_eq!(frame(&mut target)["event"]["text"], "Private text");
    assert_eq!(frame(&mut target)["type"], "desk:event_receipt");
    assert_eq!(frame(&mut other)["type"], "marker");
    let mut next = String::new();
    desk.read_line(&mut next).unwrap();
    assert_eq!(next, "event: marker\n");
    drop((target, other, desk));
    service.stop();
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn first_mac_attention_keeps_queued_speech_and_public_text_precedes_the_playback_turn() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("same-mac", &voice);
    let state = ServiceState::new(cfg);
    let (_, events) = state.subscribe_ws();
    let touch = || state.device_sync().device_attention_set("mac").unwrap();
    assert!(state.device_sync().device_attention_get()["holder"].is_null());
    std::thread::scope(|scope| {
        let turn = state.tts_echo().takes_its_turn();
        let line = scope.spawn(|| call(&state, "say", json!({"text":"Visible now"})));
        let mut calls = voice.incoming().flatten().filter_map(read_call);
        let (stream, path, _) = calls.next().unwrap();
        assert!(path.starts_with("GET /v1/audio/devices "));
        let inventory = json!({"devices":[speaker()],"target_uid":null});
        reply(stream, inventory.clone());
        let event: Value = serde_json::from_str(&events.recv_timeout(Duration::from_secs(2)).unwrap()).unwrap();
        assert_eq!(event["type"], "desk:event");
        assert_eq!(event["event"]["text"], "Visible now");
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while state.tts_echo().queued_lines() == 0 {
            assert!(std::time::Instant::now() < deadline);
            std::thread::yield_now();
        }
        touch();
        drop(turn);
        let (stream, path, _) = calls.next().unwrap();
        assert!(path.starts_with("GET /v1/audio/devices "));
        reply(stream, inventory);
        let (stream, path, body) = calls.next().unwrap();
        assert!(path.starts_with("POST /v1/audio/say "));
        assert_eq!(body["target_uid"], "speaker");
        reply(stream, evidence());
        assert_eq!(line.join().unwrap()["audible"], true);
    });
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn phone_handoff_interrupts_active_audio_and_replans_each_waiting_line_once() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("queued-handoff", &voice);
    let state = ServiceState::new(cfg);
    let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
    register_player(state.device_sync(), "phone");
    let inventory = json!({"devices":[speaker()],"default_uid":"speaker","target_uid":null});

    std::thread::scope(|scope| {
        let mut calls = voice.incoming().flatten().filter_map(read_call);
        let active = scope.spawn(|| call(&state, "say", json!({"text":"Already playing"})));
        let (stream, path, _) = calls.next().unwrap();
        assert!(path.starts_with("GET /v1/audio/devices "));
        reply(stream, inventory.clone());
        let (playing, path, _) = calls.next().unwrap();
        assert!(path.starts_with("POST /v1/audio/say "));

        let state = &state;
        let waiting = ["Waiting one", "Waiting two"]
            .map(|text| scope.spawn(move || call(state, "say", json!({"text":text}))));
        for _ in &waiting {
            let (stream, path, _) = calls.next().unwrap();
            assert!(path.starts_with("GET /v1/audio/devices "));
            reply(stream, inventory.clone());
        }
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while state.tts_echo().queued_lines() < 2 {
            assert!(std::time::Instant::now() < deadline);
            std::thread::yield_now();
        }

        let handoff = scope.spawn(|| call(state, "device_attention_set", json!({"surface_id":"phone"})));
        let (stream, path, _) = calls.next().unwrap();
        assert!(path.starts_with("POST /v1/audio/stop "));
        reply(stream, json!({}));
        assert_eq!(handoff.join().unwrap()["holder"], "phone");
        reply(playing, evidence());
        let stopped = active.join().unwrap();
        assert_eq!(stopped["receipt"]["audio"]["interrupted_by"], "device_handoff");
        assert_eq!(stopped["spoken"], false);

        for line in waiting {
            assert_no_more_requests(&voice, &line);
            assert_eq!(line.join().unwrap()["state"], "dispatched_to_sink");
        }
        let mut texts: Vec<_> = frames(&phone, "output:dispatch").into_iter()
            .map(|event| event["part"]["text"].as_str().unwrap().to_owned()).collect();
        texts.sort();
        assert_eq!(texts, ["Waiting one", "Waiting two"]);
    });
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn ai_cannot_choose_an_output_change_attention_or_bypass_virtual_capture_policy() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("ai", &voice);
    let state = ServiceState::new(cfg);
    let ai = |op: &str, req: Value| dispatch_op(&state, op, req.as_object().unwrap(), Some("mcp_test"), None);
    for op in ["sink_register", "sink_heartbeat", "sink_unregister", "sink_set_policy", "device_attention_set", "reply_follow_op"] {
        assert!(matches!(ai(op, json!({"action":"touch","surface_id":"other"})), Err(xdive_service::state::ServiceError::Forbidden(_))), "{op}");
    }
    std::thread::scope(|scope| {
        let line = scope.spawn(|| ai("say", json!({"text":"Only this line","target_uid":"loom","sink_id":"ca:loom",
            "target_sink_id":"ca:loom","user_pinned":true,"profile":"custom_signal",
            "min_privacy_scope":"private_ear","allow_virtual_capture":true})).unwrap());
        let mut calls = voice.incoming().flatten().filter_map(read_call);
        let (stream, path, _) = calls.next().unwrap();
        assert!(path.starts_with("GET /v1/audio/devices "));
        reply(stream, json!({"target_uid":null,"devices":[speaker(),{"device_uid":"loom","is_virtual":true,"alive":true}]}));
        // An uncontended null pin must not trigger a second inventory fetch.
        let (stream, path, request) = calls.next().unwrap();
        assert!(path.starts_with("POST /v1/audio/say "), "{path}");
        assert_eq!(request["target_uid"], "speaker");
        assert_eq!(request["user_pinned"], false);
        reply(stream, evidence());
        assert_eq!(line.join().unwrap()["audible"], true);
    });
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn stop_reaches_bound_surfaces_and_cancels_pending_parts_without_faking_an_ack() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("barge", &voice);
    let state = ServiceState::new(cfg);
    drop(voice);
    let store = state.device_sync();
    let (_, rx) = state.subscribe_ws_for_surface(Some("phone"));
    store.device_attention_set("phone").unwrap();
    let part = |text| follow(store, json!({"action":"add_part","reply_id":"r","text":text}));
    let next = || follow(store, json!({"action":"next_part","reply_id":"r","surface_id":"phone"}));
    assert_eq!(part("before")["key"], 0);
    assert_eq!(next()["part"]["text"], "before");
    state.voice_runtime().be_quiet();
    let stop: Value = serde_json::from_str(&rx.recv_timeout(Duration::from_secs(1)).unwrap()).unwrap();
    assert_eq!(stop, json!({"type":"output:stop","reason":"stop_or_barge_in"}));
    assert!(next()["part"].is_null());
    assert_eq!(next()["acked"], -1);
    let reopened = DeviceSyncStore::new(Some(&dir));
    assert!(follow(&reopened, json!({"action":"next_part","reply_id":"r","surface_id":"phone"}))["part"].is_null());
    assert_eq!(part("after")["key"], 1);
    assert_eq!(next()["part"]["text"], "after");
    let ack = |key| follow(store, json!({"action":"ack_part","reply_id":"r","surface_id":"phone","key":key}));
    assert_eq!(ack(0)["ok"], false);
    assert_eq!(ack(1)["ok"], true);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn quiet_hours_zero_gain_and_empty_aloud_cannot_dispatch_custom_speech() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("quiet", &voice);
    let state = ServiceState::new(cfg);
    drop(voice);
    let (_, app) = state.subscribe_ws();
    let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
    state.device_sync().device_attention_set("phone").unwrap();
    call(&state, "sink_register", json!({"sink_id":"ear","surface_id":"phone","capabilities":["speech.text"],"transport":{"kind":"xdive_ws_surface"}}));
    call(&state, "sink_set_policy", json!({"sink_id":"ear","policy":{"pinned_by_user":true}}));
    let notices = frames(&app, "sink:notice");
    assert_eq!(notices.len(), 2);
    assert_eq!(notices[0]["action"], "registered");
    assert_eq!(notices[1]["action"], "pinned");
    let refused = |words: &str, why: &str| {
        let said = call(&state, "say", json!({"text":"Visible","aloud":words,"profile":"custom_signal","sink_id":"ear"}));
        assert_eq!(said["receipt"]["audio"]["error_code"], why, "{said}");
        assert_eq!(said["receipt"]["outbox"]["queued"], false);
        assert!(phone.try_iter().all(|event| !event.contains("output:dispatch")));
    };
    refused("  ", "empty_text");
    call(&state, "voice_volume_set", json!({"volume":0}));
    refused("No sound", "zero_volume");
    call(&state, "voice_volume_set", json!({"volume":1}));
    fs::write(dir.join("chimes-schedules.json"), json!({"schedules":[{"enabled":true,"start_hhmm":"00:00","end_hhmm":"00:00",
        "days":["sun","mon","tue","wed","thu","fri","sat"],"posture":"dnd"}]}).to_string()).unwrap();
    refused("Quiet", "quiet_hours");
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_kept_reply_is_dropped_when_the_same_actor_has_newer_words() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("stale-part", &voice);
    let state = ServiceState::new(cfg);
    drop(voice);
    let store = state.device_sync();
    register_player(store, "phone");
    store.device_attention_set("phone").unwrap();
    let actor = "peer:rosa";
    let turn_number = state.open_user_turn(&[actor.into()], false, false);
    let ask = json!({"text":"An older answer","turn_number":turn_number});
    let said = dispatch_op(&state, "say", ask.as_object().unwrap(), Some(actor), None).unwrap();
    let id = said["receipt"]["audio"]["held_reply_id"].as_str().expect("kept for the phone");
    state.open_user_turn(&[actor.into()], false, false);
    register_player(store, "phone");
    let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
    let part = call(&state, "reply_follow_op", json!({"action":"next_part","surface_id":"phone","reply_id":id}));
    assert_eq!(part["ok"], true, "{part}");
    assert!(part["part"].is_null(), "{part}");
    assert!(!store.reply_follow_state().to_string().contains("An older answer"));
    assert!(frames(&phone, "output:dispatch").is_empty());
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn owner_token_guards_every_output_endpoint_and_surface_upgrade() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, mut cfg) = config("owner", &voice);
    drop(voice);
    cfg.owner_token = Some("test-owner".into());
    let mut service = ServiceHandle::start(cfg).unwrap();
    let send = |method: &str, path: &str, auth: &str| {
        let addr = service.http_addr();
        let mut stream = TcpStream::connect(addr).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let upgrade = if path.starts_with("/ws") { "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" } else { "" };
        write!(stream, "{method} {path} HTTP/1.1\r\nHost: {addr}\r\n{auth}{upgrade}Content-Length: 0\r\n\r\n").unwrap();
        let mut status = String::new();
        BufReader::new(stream).read_line(&mut status).unwrap();
        status
    };
    for (method, path) in [("GET","/v1/sinks"),("POST","/v1/sinks/register"),("POST","/v1/sinks/id/heartbeat"),
        ("POST","/v1/sinks/id/policy"),("DELETE","/v1/sinks/id"),("POST","/v1/output/plan"),
        ("GET","/api/devices/attention"),("POST","/v1/devices/attention"),("POST","/api/devices/reply-follow"),
        ("GET","/ws?surface_id=office")] {
        assert!(send(method,path,"").contains("403"), "{path}");
    }
    assert!(send("GET","/v1/sinks","Authorization: Bearer test-owner\r\n").contains("200"));
    assert!(send("GET","/ws?surface_id=office","Authorization: Bearer test-owner\r\n").contains("101"));
    service.stop();
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn legacy_success_never_requeues_and_never_invites_repetition() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("legacy", &voice);
    let state = ServiceState::new(cfg);
    std::thread::scope(|scope| {
        let line = scope.spawn(|| call(&state, "say", json!({"text":"Once"})));
        let mut calls = voice.incoming().flatten().filter_map(read_call);
        let (mut stream, _, _) = calls.next().unwrap();
        write!(stream,"HTTP/1.1 404 Absent\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
        drop(stream);
        let (stream, path, _) = calls.next().unwrap();
        assert!(path.starts_with("POST /v1/audio/say "));
        reply(stream, json!({"voice":"test","stopped":false}));
        let said = line.join().unwrap();
        assert_eq!(said["spoken"],true, "the legacy response reports success");
        assert_eq!(said["audible"],false);
        assert_eq!(said["verified"],false);
        assert_eq!(said["state"],"dispatched_to_sink");
        assert!(said["words"].as_str().unwrap().contains("do not repeat unless asked"));
        assert_eq!(said["receipt"]["outbox"]["queued"],false);
        assert_eq!(follow(state.device_sync(),json!({"action":"deliver_on_wake"}))["delivered"],json!([]));
    });
    fs::remove_dir_all(dir).unwrap();
}

/// A voice server that writes down every call. `devices`: what it knows about this Mac's outputs, or nothing when it is an older one.
fn listening_server(voice: TcpListener, devices: Option<Value>) -> (std::sync::mpsc::Receiver<(String, Value)>, std::sync::mpsc::Receiver<()>) {
    let ((calls, seen), (saying, said)) = (std::sync::mpsc::channel(), std::sync::mpsc::channel());
    std::thread::spawn(move || {
        for (mut stream, path, body) in voice.incoming().flatten().filter_map(read_call) {
            let path = path.split(' ').nth(1).unwrap_or_default().to_string();
            if calls.send((path.clone(), body)).is_err() {
                break;
            }
            match (path.as_str(), &devices) {
                ("/v1/audio/devices", Some(known)) => reply(stream, known.clone()),
                ("/v1/audio/devices", None) => {
                    write!(stream, "HTTP/1.1 404 Absent\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap()
                }
                ("/v1/audio/say", _) => {
                    let _ = saying.send(());
                    reply(stream, evidence())
                }
                _ => reply(stream, json!({})),
            }
        }
    });
    (seen, said)
}

fn frames(events: &std::sync::mpsc::Receiver<String>, kind: &str) -> Vec<Value> {
    events.try_iter().map(|raw| serde_json::from_str::<Value>(&raw).unwrap()).filter(|event| event["type"] == kind).collect()
}

fn register_player(store: &DeviceSyncStore, device: &str) {
    let row = json!({"sink_id":device, "surface_id":device, "capabilities":["speech.text"],
        "transport":{"kind":"xdive_ws_surface"}});
    assert_eq!(store.output_op("sink_register", &row).0, 200);
}

#[test]
fn output_router_unpaired_phone_keeps_mac_speech_unless_the_reply_is_private() {
    for device in ["phone", "watch"] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config(&format!("unpaired-{device}"), &voice);
        let state = ServiceState::new(cfg);
        let (calls, said) = listening_server(voice, Some(json!({"devices":[speaker()],"target_uid":null})));
        let (_, events) = state.subscribe_ws();
        let choice = call(&state, "device_attention_set", json!({"surface_id":device}));
        assert_eq!(choice["holder"], device);
        assert_eq!(choice["has_player"], false);
        assert_eq!(state.device_sync().replies_play_on(), None);
        assert!(calls.try_recv().is_err(), "Selecting a device without a player cut off the Mac");
        for capability in [None, Some("haptic.alert")] {
            if let Some(kind) = capability {
                call(&state, "sink_register", json!({"sink_id":"alert","surface_id":device,
                    "capabilities":[kind],"transport":{"kind":"xdive_ws_surface"}}));
            }
            let reply = call(&state, "say", json!({"text":"Ordinary reply"}));
            assert_eq!(reply["state"], "rendered_audible", "{reply}");
            assert_eq!(reply["receipt"]["audio"]["output_route"]["device_uid"], "speaker");
            said.try_recv().unwrap();
            let private = call(&state, "say", json!({"text":"Private reply","min_privacy_scope":"private_ear"}));
            assert_eq!(private["audible"], false, "{private}");
            assert_eq!(private["receipt"]["outbox"]["queued"], false);
            assert!(said.try_recv().is_err());
            assert!(!events.try_iter().any(|event| event.contains("Private reply")));
        }
        call(&state, "sink_register", json!({"sink_id":"player","surface_id":device,
            "capabilities":["speech.text"],"transport":{"kind":"xdive_ws_surface"}}));
        assert!(calls.try_iter().any(|(path, _)| path == "/v1/audio/stop"));
        assert_eq!(frames(&events, "devices.attention_changed")[0]["payload"]["has_player"], true);
        let reopened = DeviceSyncStore::new(Some(&dir));
        assert_eq!(reopened.replies_play_on().as_deref(), Some(device));
        fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn a_chosen_phone_or_watch_stays_silent_on_the_mac_during_grace() {
    let pinned = json!({"devices":[speaker()],"target_uid":"speaker"});
    for (label, device, devices) in [
        ("known", "phone", Some(json!({"devices":[speaker()],"target_uid":null}))),
        ("server-pin", "watch", Some(pinned)),
        ("older", "phone", None),
    ] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config(&format!("away-{label}"), &voice);
        let state = ServiceState::new(cfg);
        let (calls, said) = listening_server(voice, devices);
        let (_, app) = state.subscribe_ws();
        assert_eq!(call(&state, "say", json!({"text":"First"}))["spoken"], true, "{label}: this Mac speaks before");
        said.try_recv().unwrap();

        // During the grace period, the disconnected player can reclaim the reply.
        register_player(state.device_sync(), device);
        assert_eq!(state.device_sync().output_op("sink_unregister", &json!({"sink_id":device})).0, 200);
        assert_eq!(call(&state, "device_attention_set", json!({"surface_id":device}))["holder"], device);
        assert!(calls.try_iter().any(|(path, _)| path == "/v1/audio/stop"), "{label}: what the Mac says ends");
        assert_eq!(frames(&app, "devices.attention_changed")[0]["payload"]["holder"], device);
        // A microphone on this Mac is no answer to where they want to hear it.
        let store = state.device_sync();
        let onset = store.device_attention_set_with_context("mac", Some("mic_speech_onset"), None).unwrap();
        assert_eq!((onset["holder"].as_str(), onset["seq"].as_u64()), (Some(device), Some(1)));

        for text in ["Second", "Third"] {
            let away = call(&state, "say", json!({"text":text}));
            assert_eq!(away["spoken"], false, "{label}: {away}");
            assert_eq!(away["audible"], false);
            assert_eq!((&away["ok"], &away["state"]), (&json!(false), &json!("queued_offline")), "{label}: {away}");
            assert_eq!(away["receipt"]["audio"]["error_code"], "selected_device_unavailable");
            assert_eq!(away["receipt"]["audio"]["dispatched"], false);
            let held = &away["receipt"]["audio"]["held_reply_id"];
            assert!(held.is_string(), "{away}");
            let next = |surface: &str| follow(store, json!({"action":"next_part","reply_id":held,"surface_id":surface}));
            assert_eq!(next("mac")["ok"], false);
            assert_eq!(next(device)["part"]["text"], text);
            assert_eq!(follow(store, json!({"action":"deliver_on_wake"}))["delivered"], json!([]));
            assert_eq!(follow(store, json!({"action":"ack_part","reply_id":held,"surface_id":device,"key":0}))["ok"], true);
            assert!(next(device)["part"].is_null());
            let words = away["words"].as_str().unwrap();
            assert!(words.contains(&format!("your {device}")) && words.contains("isn't connected"), "{words}");
        }
        assert!(!state.say_aloud("A chat reply", None, None, false).ok);
        let shown: Vec<Value> = app.try_iter().map(|raw| serde_json::from_str(&raw).unwrap()).collect();
        assert_eq!(shown.iter().filter(|event| event["type"] == "voice:problem").count(), 1, "{label}: they are told once");
        assert!(!shown.iter().any(|event| event.to_string().contains("Second")), "{label}: its words showed on the Mac: {shown:?}");
        assert!(said.try_recv().is_err(), "{label}: it sounded on the Mac");

        call(&state, "device_attention_set", json!({"surface_id":"mac"}));
        assert_eq!(call(&state, "say", json!({"text":"Back"}))["spoken"], true, "{label}: and this Mac speaks again");
        said.try_recv().unwrap();
        fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn a_connected_phone_gets_the_line_even_when_a_mac_output_is_pinned() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("handed", &voice);
    let state = ServiceState::new(cfg);
    let (_calls, said) = listening_server(voice, Some(json!({"devices":[speaker()],"target_uid":null})));
    call(&state, "say", json!({"text":"First"}));
    said.try_recv().unwrap();
    call(&state, "sink_set_policy", json!({"sink_id":"ca:speaker","policy":{"pinned_by_user":true}}));
    let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
    call(&state, "sink_register", json!({"sink_id":"my-phone","surface_id":"phone","capabilities":["speech.text"],"transport":{"kind":"xdive_ws_surface"}}));
    // The reply-follow door moves attention the same way.
    call(&state, "reply_follow_op", json!({"action":"touch","surface_id":"phone"}));
    let sent = call(&state, "say", json!({"text":"For the phone"}));
    assert_eq!(sent["state"], "dispatched_to_sink", "{sent}");
    assert_eq!((&sent["spoken"], &sent["audible"]), (&json!(false), &json!(false)), "sent is not heard");
    assert_eq!(frames(&phone, "output:dispatch")[0]["part"]["text"], "For the phone");

    // Its connection breaks: the part waits for it, and nothing says it was played.
    drop(phone);
    let kept = call(&state, "say", json!({"text":"Later"}));
    assert_eq!(kept["ok"], false, "{kept}");
    assert_eq!(kept["receipt"]["audio"]["error_code"], "selected_device_unavailable");
    assert!(kept["words"].as_str().unwrap().contains("kept for it"), "{kept}");
    assert!(said.try_recv().is_err(), "it sounded on the Mac");
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn a_microphone_moves_attention_only_until_the_person_chooses() {
    let store = DeviceSyncStore::new(None);
    let hears = |surface: &str| store.device_attention_set_with_context(surface, Some("mic_speech_onset"), None).unwrap();
    let inventory = json!({"devices":[speaker()],"target_uid":null});
    register_player(&store, "phone");
    assert_eq!(store.output_op("sink_unregister", &json!({"sink_id":"phone"})).0, 200);
    assert_eq!(hears("phone")["chosen"], false);
    assert_eq!(store.replies_play_on().as_deref(), Some("phone"));
    assert!(store.plan_with_inventory(&json!({}), &inventory).candidates.is_empty());
    // An output they pinned on this Mac outranks a guess, but not their choice of another device.
    let pin = json!({"sink_id":"ca:speaker","policy":{"pinned_by_user":true}});
    assert_eq!(store.output_op("sink_set_policy", &pin).0, 200);
    assert_eq!(store.plan_with_inventory(&json!({}), &inventory).candidates.len(), 1);
    assert_eq!(store.device_attention_set("phone").unwrap()["chosen"], true);
    assert!(store.plan_with_inventory(&json!({}), &inventory).candidates.is_empty());
    assert_eq!(hears("mac")["holder"], "phone");
    // One line for one named output is still theirs to ask for.
    assert_eq!(store.plan_with_inventory(&json!({"target_uid":"speaker"}), &inventory).candidates.len(), 1);
    assert_eq!(store.device_attention_set("mac").unwrap()["holder"], "mac");
    assert_eq!(store.replies_play_on(), None);
    for _ in 0..200 {
        store.device_attention_set("phone").unwrap();
    }
    let now = store.device_attention_get();
    assert_eq!(now["touches"].as_array().unwrap().len(), 64);
    assert_eq!(now["seq"], now["touches"][63]["seq"]);
}

#[test]
fn output_router_private_local_requests_never_reach_shared_subscribers_or_wake_queue() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("private-local", &voice);
    let state = ServiceState::new(cfg);
    let (_calls, said) = listening_server(voice, Some(json!({"devices":[speaker()]})));
    let (subscriber, events) = state.subscribe_ws();
    for request in [
        json!({"text":"Private line", "min_privacy_scope":"private_ear"}),
        json!({"text":"Private line", "target_uid":"disconnected-headphones"}),
        json!({"text":"Private line", "sink_id":"ca:missing", "min_privacy_scope":"private_screen"}),
    ] {
        let result = call(&state, "say", request);
        assert_eq!(result["audible"], false, "{result}");
        assert_eq!(result["receipt"]["outbox"]["queued"], false, "{result}");
    }
    let store = state.device_sync();
    store.sync_local_audio_sinks(&json!({"devices":[{"device_uid":"ear","privacy_scope":"private_ear","alive":true}]}));
    assert_eq!(store.output_op("sink_set_policy", &json!({"sink_id":"ca:ear","policy":{"pinned_by_user":true}})).0, 200);
    let result = call(&state, "say", json!({"text":"Private line"}));
    assert_eq!(result["audible"], false, "{result}");
    assert!(!events.try_iter().any(|event| event.contains("Private line")));
    state.unsubscribe_ws(subscriber);
    let offline = call(&state, "say", json!({"text":"Private line","min_privacy_scope":"private_ear"}));
    assert_eq!(offline["receipt"]["outbox"]["queued"], false, "{offline}");
    assert!(said.try_recv().is_err());
    assert_eq!(follow(store, json!({"action":"deliver_on_wake"}))["delivered"], json!([]));
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn remote_player_loss_falls_back_to_mac_after_grace_and_returns_without_replay_duplicate() {
    assert_eq!(REMOTE_PLAYER_LOSS_GRACE_MS, 10_000);
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("loss-grace", &voice);
    let state = ServiceState::new(cfg);
    let (_calls, said) = listening_server(voice, Some(json!({"devices":[speaker()],"target_uid":null})));
    let (_, app) = state.subscribe_ws();
    let (_, phone_ws) = state.subscribe_ws_for_surface(Some("phone"));
    let store = state.device_sync();

    register_player(store, "phone");
    call(&state, "device_attention_set", json!({"surface_id":"phone"}));
    let on_phone = call(&state, "say", json!({"reply_id":"r1","text":"On phone"}));
    assert_eq!(on_phone["state"], "dispatched_to_sink", "{on_phone}");
    assert_eq!(frames(&phone_ws, "output:dispatch")[0]["part"]["text"], "On phone");
    assert_eq!(follow(store, json!({"action":"ack_part","reply_id":"r1","surface_id":"phone","key":0}))["ok"], true);
    assert!(said.try_recv().is_err());

    // Unregister the player: default grace countdown (~10s) starts and holds replies during grace.
    drop(phone_ws);
    assert_eq!(store.output_op("sink_unregister", &json!({"sink_id":"phone"})).0, 200);
    let remaining = store.next_remote_loss_deadline().expect("grace countdown active");
    assert!(remaining > Duration::ZERO && remaining <= Duration::from_secs(10), "{remaining:?}");

    store.set_remote_loss_grace(Duration::from_millis(40));
    assert_eq!(store.replies_play_on().as_deref(), Some("phone"));
    let during_grace = call(&state, "say", json!({"reply_id":"grace-line","text":"During grace"}));
    assert_eq!(during_grace["state"], "queued_offline", "{during_grace}");
    assert_eq!(during_grace["receipt"]["audio"]["error_code"], "selected_device_unavailable");
    assert!(during_grace["receipt"]["audio"]["held_reply_id"].is_string());
    assert!(said.try_recv().is_err());
    assert_eq!(follow(store, json!({"action":"deliver_on_wake"}))["delivered"], json!([]));

    // Once grace elapses, ordinary replies become audible on Mac while private requests never spill.
    std::thread::sleep(Duration::from_millis(60));
    let notice = store.poll_remote_player_loss().expect("timeout notice fires once");
    assert_eq!(notice["holder"], "phone");
    assert_eq!(notice["ordinary_fallback_to_mac"], true);
    assert_eq!(notice["fallback_reason"], "remote_player_timeout");
    assert_eq!(notice["player_connected"], false);
    assert!(store.poll_remote_player_loss().is_none());
    assert_eq!(store.replies_play_on(), None);

    let audible = call(&state, "say", json!({"reply_id":"after-loss","text":"Ordinary after timeout"}));
    assert_eq!(audible["state"], "rendered_audible", "{audible}");
    assert_eq!(audible["audible"], true);
    assert_eq!(audible["receipt"]["audio"]["output_route"]["device_uid"], "speaker");
    assert_eq!(audible["receipt"]["outbox"]["queued"], false);
    said.try_recv().unwrap();

    let private = call(&state, "say", json!({"text":"Private secret","min_privacy_scope":"private_ear"}));
    assert_eq!(private["audible"], false, "{private}");
    assert_eq!(private["receipt"]["outbox"]["queued"], false);
    assert!(said.try_recv().is_err());
    assert!(!app.try_iter().any(|event| event.contains("Private secret")));

    // Remote player returns: fallback clears and nothing already spoken on Mac is replayed on phone.
    let (_, phone_back) = state.subscribe_ws_for_surface(Some("phone"));
    register_player(store, "phone");
    assert_eq!(store.replies_play_on().as_deref(), Some("phone"));
    let attention = store.device_attention_get();
    assert_eq!(attention["ordinary_fallback_to_mac"], false);
    assert_eq!(attention["player_connected"], true);
    assert_eq!(follow(store, json!({"action":"next_part","reply_id":"after-loss","surface_id":"phone"}))["ok"], false);
    assert_eq!(follow(store, json!({"action":"deliver_on_wake"}))["delivered"], json!([]));

    let returned = call(&state, "say", json!({"reply_id":"r2","text":"Back on phone"}));
    assert_eq!(returned["state"], "dispatched_to_sink", "{returned}");
    assert_eq!(frames(&phone_back, "output:dispatch")[0]["part"]["text"], "Back on phone");
    assert!(said.try_recv().is_err());
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn remote_player_loss_falls_back_on_genuine_mac_use_and_ws_disconnect_before_lease_expiry() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("loss-mac-use", &voice);
    let state = ServiceState::new(cfg);
    let (_calls, said) = listening_server(voice, Some(json!({"devices":[speaker()],"target_uid":null})));
    let (_, app) = state.subscribe_ws();
    let (_, phone_ws) = state.subscribe_ws_for_surface(Some("phone"));
    let store = state.device_sync();

    register_player(store, "phone");
    call(&state, "device_attention_set", json!({"surface_id":"phone"}));

    // Genuine Mac use must NOT steal replies while the remote player is still connected.
    assert!(store.note_mac_use("mac_ui").is_none());
    assert_eq!(store.replies_play_on().as_deref(), Some("phone"));
    let connected_reply = call(&state, "say", json!({"text":"Still on phone"}));
    assert_eq!(connected_reply["state"], "dispatched_to_sink", "{connected_reply}");
    assert_eq!(frames(&phone_ws, "output:dispatch")[0]["part"]["text"], "Still on phone");
    assert!(said.try_recv().is_err());

    // WS disconnects while the 15s sink lease is still live: missed line is kept once, never duplicated on Mac.
    drop(phone_ws);
    let missed = call(&state, "say", json!({"reply_id":"ws-drop","text":"Missed on ws"}));
    assert_eq!(missed["ok"], false, "{missed}");
    assert_eq!(missed["receipt"]["audio"]["error_code"], "selected_device_unavailable");
    assert!(missed["receipt"]["audio"]["held_reply_id"].is_string());
    assert!(said.try_recv().is_err());

    // Ambient Mac microphone onset during grace does not trigger fallback.
    let onset = store.device_attention_set_with_context("mac", Some("mic_speech_onset"), None).unwrap();
    assert_eq!(onset["holder"], "phone");
    assert_eq!(store.replies_play_on().as_deref(), Some("phone"));

    // Genuine Mac use while away immediately restores ordinary Mac audio even before lease TTL expires.
    let fallback = store.note_mac_use("mac_ui").expect("mac use activates fallback");
    assert_eq!(fallback["holder"], "phone");
    assert_eq!(fallback["ordinary_fallback_to_mac"], true);
    assert_eq!(fallback["fallback_reason"], "mac_ui");
    assert!(store.note_mac_use("mac_ui").is_none());
    assert_eq!(store.replies_play_on(), None);

    let on_mac = call(&state, "say", json!({"text":"Audible on Mac now"}));
    assert_eq!(on_mac["state"], "rendered_audible", "{on_mac}");
    assert_eq!(on_mac["receipt"]["audio"]["output_route"]["device_uid"], "speaker");
    said.try_recv().unwrap();

    let private = call(&state, "say", json!({"text":"Private after mac use","min_privacy_scope":"private_ear"}));
    assert_eq!(private["audible"], false, "{private}");
    assert_eq!(private["receipt"]["outbox"]["queued"], false);
    assert!(said.try_recv().is_err());
    assert!(!app.try_iter().any(|event| event.contains("Private after mac use")));

    // WS reconnects while the lease is still live: playback returns to the phone cleanly.
    let (_, phone_reconnected) = state.subscribe_ws_for_surface(Some("phone"));
    let restored = store.device_attention_get();
    assert_eq!(restored["ordinary_fallback_to_mac"], false);
    assert_eq!(restored["player_connected"], true);
    assert_eq!(store.replies_play_on().as_deref(), Some("phone"));
    let back = call(&state, "say", json!({"text":"Returned on ws"}));
    assert_eq!(back["state"], "dispatched_to_sink", "{back}");
    assert_eq!(frames(&phone_reconnected, "output:dispatch")[0]["part"]["text"], "Returned on ws");
    assert!(said.try_recv().is_err());
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn remote_player_loss_fallback_survives_service_restart() {
    // Case A: fallback already active before service restart stays audible immediately after restart.
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("loss-restart-active", &voice);
    let (_calls, said) = listening_server(voice, Some(json!({"devices":[speaker()],"target_uid":null})));
    {
        let state = ServiceState::new(cfg.clone());
        let store = state.device_sync();
        register_player(store, "watch");
        call(&state, "device_attention_set", json!({"surface_id":"watch"}));
        assert_eq!(store.output_op("sink_unregister", &json!({"sink_id":"watch"})).0, 200);
        assert!(store.note_mac_use("mac_ui").is_some());
    }
    {
        let restarted = ServiceState::new(cfg);
        let (_, app) = restarted.subscribe_ws();
        assert_eq!(restarted.device_sync().replies_play_on(), None);
        assert_eq!(restarted.device_sync().device_attention_get()["ordinary_fallback_to_mac"], true);
        let reply = call(&restarted, "say", json!({"text":"After restart"}));
        assert_eq!(reply["state"], "rendered_audible", "{reply}");
        said.try_recv().unwrap();
        let private = call(&restarted, "say", json!({"text":"Private restart","min_privacy_scope":"private_ear"}));
        assert_eq!(private["audible"], false, "{private}");
        assert!(said.try_recv().is_err());
        assert!(!app.try_iter().any(|event| event.contains("Private restart")));
    }
    fs::remove_dir_all(dir).unwrap();

    // Case B: player was connected before restart, never reconnects after restart -> falls back after grace.
    let voice2 = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir2, cfg2) = config("loss-restart-grace", &voice2);
    let (_calls2, said2) = listening_server(voice2, Some(json!({"devices":[speaker()],"target_uid":null})));
    {
        let state = ServiceState::new(cfg2.clone());
        register_player(state.device_sync(), "phone");
        call(&state, "device_attention_set", json!({"surface_id":"phone"}));
    }
    {
        let restarted = ServiceState::new(cfg2.clone());
        assert_eq!(restarted.device_sync().replies_play_on().as_deref(), Some("phone"));
        restarted.device_sync().set_remote_loss_grace(Duration::from_millis(40));
        std::thread::sleep(Duration::from_millis(60));
        let reply = call(&restarted, "say", json!({"text":"After restart timeout"}));
        assert_eq!(reply["state"], "rendered_audible", "{reply}");
        said2.try_recv().unwrap();
        // Lazy reconciliation during `say` still leaves one pending notice for the timer loop.
        let notice = restarted.device_sync().poll_remote_player_loss().expect("pending notice");
        assert_eq!(notice["ordinary_fallback_to_mac"], true);
    }

    // Case C: persisted away_since_ms already older than 10s when service restarts -> immediate fallback.
    let state_path = dir2.join("reply-follow-state.json");
    let mut persisted: Value = serde_json::from_str(&fs::read_to_string(&state_path).unwrap()).unwrap();
    persisted["remote_player_loss"] = json!({
        "phone": {
            "away_since_ms": now_unix_ms() - 20_000,
            "ordinary_fallback_to_mac": false
        }
    });
    fs::write(&state_path, persisted.to_string()).unwrap();
    {
        let restarted = ServiceState::new(cfg2);
        assert_eq!(restarted.device_sync().replies_play_on(), None);
        let reply = call(&restarted, "say", json!({"text":"After long downtime"}));
        assert_eq!(reply["state"], "rendered_audible", "{reply}");
        said2.try_recv().unwrap();
    }
    fs::remove_dir_all(dir2).unwrap();
}

#[test]
fn remote_player_loss_never_spills_pinned_remote_or_pinned_private_local_outputs() {
    // Subcase A: pinned remote sink never falls back to Mac on timeout, Mac use, or restart.
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("loss-pinned-remote", &voice);
    let state = ServiceState::new(cfg);
    let (_calls, said) = listening_server(voice, Some(json!({"devices":[speaker()],"target_uid":null})));
    let (_, app) = state.subscribe_ws();
    let store = state.device_sync();

    register_player(store, "phone");
    assert_eq!(store.output_op("sink_set_policy", &json!({"sink_id":"phone","policy":{"pinned_by_user":true}})).0, 200);
    call(&state, "device_attention_set", json!({"surface_id":"phone"}));
    assert_eq!(store.output_op("sink_unregister", &json!({"sink_id":"phone"})).0, 200);
    store.set_remote_loss_grace(Duration::from_millis(20));
    std::thread::sleep(Duration::from_millis(40));

    assert!(store.poll_remote_player_loss().is_none());
    assert!(store.note_mac_use("mac_ui").is_none());
    assert_eq!(store.replies_play_on().as_deref(), Some("phone"));
    let pinned_refused = call(&state, "say", json!({"text":"Pinned remote line"}));
    assert_eq!(pinned_refused["audible"], false, "{pinned_refused}");
    assert_eq!(pinned_refused["receipt"]["outbox"]["queued"], false);
    assert!(said.try_recv().is_err());
    assert!(!app.try_iter().any(|event| event.contains("Pinned remote line")));

    let reopened = DeviceSyncStore::new(Some(&dir));
    assert_eq!(reopened.replies_play_on().as_deref(), Some("phone"));
    assert!(reopened.output_plan(&json!({})).candidates.is_empty());

    // Once the user releases the remote pin, ordinary fallback works normally.
    assert_eq!(store.output_op("sink_set_policy", &json!({"sink_id":"phone","policy":{"pinned_by_user":false}})).0, 200);
    let unpinned = call(&state, "say", json!({"text":"After unpin"}));
    assert_eq!(unpinned["state"], "rendered_audible", "{unpinned}");
    said.try_recv().unwrap();
    fs::remove_dir_all(dir).unwrap();

    // Subcase B: pinned disconnected local private headset never spills to Mac speaker after remote fallback.
    let voice2 = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir2, cfg2) = config("loss-pinned-local-private", &voice2);
    let state2 = ServiceState::new(cfg2);
    let (_calls2, said2) = listening_server(voice2, Some(json!({"devices":[speaker()],"target_uid":null})));
    let (_, app2) = state2.subscribe_ws();
    let store2 = state2.device_sync();

    store2.sync_local_audio_sinks(&json!({"devices":[speaker(), {"device_uid":"ear","device_name":"Headset","sink_class":"physical_personal","alive":true}]}));
    assert_eq!(store2.output_op("sink_set_policy", &json!({"sink_id":"ca:ear","policy":{"pinned_by_user":true}})).0, 200);
    register_player(store2, "phone");
    call(&state2, "device_attention_set", json!({"surface_id":"phone"}));
    assert_eq!(store2.output_op("sink_unregister", &json!({"sink_id":"phone"})).0, 200);
    assert!(store2.note_mac_use("mac_ui").is_some());
    let local_pin_refused = call(&state2, "say", json!({"text":"Pinned headset line"}));
    assert_eq!(local_pin_refused["audible"], false, "{local_pin_refused}");
    assert_eq!(local_pin_refused["receipt"]["outbox"]["queued"], false);
    assert!(said2.try_recv().is_err());
    assert!(!app2.try_iter().any(|event| event.contains("Pinned headset line")));
    fs::remove_dir_all(dir2).unwrap();

    // Subcase C: silent lease expiration (no explicit unregister) also triggers fallback after grace.
    let voice3 = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir3, cfg3) = config("loss-lease-expiry", &voice3);
    let state3 = ServiceState::new(cfg3);
    let (_calls3, said3) = listening_server(voice3, Some(json!({"devices":[speaker()],"target_uid":null})));
    let store3 = state3.device_sync();

    assert_eq!(
        store3
            .output_op(
                "sink_register",
                &json!({"sink_id":"phone","surface_id":"phone","capabilities":["speech.text"],
                    "transport":{"kind":"xdive_ws_surface"},"telemetry":{"lease_ttl_ms":20}})
            )
            .0,
        200
    );
    call(&state3, "device_attention_set", json!({"surface_id":"phone"}));
    store3.set_remote_loss_grace(Duration::from_millis(30));
    std::thread::sleep(Duration::from_millis(70));
    let after_expiry = call(&state3, "say", json!({"text":"After lease expiry"}));
    assert_eq!(after_expiry["state"], "rendered_audible", "{after_expiry}");
    said3.try_recv().unwrap();
    fs::remove_dir_all(dir3).unwrap();
}


#[test]
fn kept_actor_speech_only_survives_restart_without_newer_words() {
    for (label, newer) in [("before", Some(false)), ("after", Some(true)), ("none", None)] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config(label, &voice);
        drop(voice);
        let actor = "mcp_robin";
        let targets = [actor.to_owned()];
        let ask = |state: &ServiceState| {
            let turn_number = state.open_user_turn(&targets, false, false);
            state.hand_over_with_turn(&xdive_service::said::Said { speaker: None, called_by_name: false,
                room: &[], text: "Look again", modality: "text", from: None, event_id: None,
                for_all: false, wakes: false, answered: false }, &targets, Some(turn_number));
        };
        let state = ServiceState::new(cfg.clone());
        let store = state.device_sync();
        register_player(store, "phone");
        store.device_attention_set("phone").unwrap();
        let turn_number = (0..3).map(|_| state.open_user_turn(&targets, false, false)).last().unwrap();
        let kept = dispatch_op(&state, "say", json!({"text":"The older answer","turn_number":turn_number})
            .as_object().unwrap(), Some(actor), None).unwrap();
        let id = kept["receipt"]["audio"]["held_reply_id"].as_str().unwrap();
        if newer == Some(false) { ask(&state); }
        drop(state);

        let state = ServiceState::new(cfg);
        if newer == Some(true) { ask(&state); }
        if newer.is_some() {
            assert!(!fs::read_to_string(dir.join("reply-follow-state.json")).unwrap().contains("The older answer"));
        }
        register_player(state.device_sync(), "phone");
        let part = call(&state, "reply_follow_op", json!({"action":"next_part","surface_id":"phone","reply_id":id}));
        assert_eq!(part["ok"], true, "{part}");
        if newer.is_some() {
            assert!(part["part"].is_null(), "{part}");
        } else {
            assert_eq!(part["part"]["text"], "The older answer");
            let request = |action| call(&state, "reply_follow_op",
                json!({"action":action,"surface_id":"phone","reply_id":id,"key":part["part"]["key"]}));
            assert_eq!(request("start_part")["ok"], true);
            assert_eq!(request("ack_part")["ok"], true);
        }
        fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn kept_speech_waits_through_quiet_hours_and_an_actor_mute() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("quiet-fetch", &voice);
    drop(voice);
    let state = ServiceState::new(cfg);
    let store = state.device_sync();
    register_player(store, "phone");
    store.device_attention_set("phone").unwrap();
    let actor = "mcp_robin";
    let kept = dispatch_op(&state, "say", json!({"text":"An answer for later"})
        .as_object().unwrap(), Some(actor), None).unwrap();
    let id = kept["receipt"]["audio"]["held_reply_id"].as_str().unwrap();
    let _ = state.subscribe_ws_for_surface(Some("phone"));
    let next = || call(&state, "reply_follow_op", json!({"action":"next_part","reply_id":id,"surface_id":"phone"}));
    let start = || call(&state, "reply_follow_op", json!({"action":"start_part","reply_id":id,"surface_id":"phone","key":0}));
    let schedules = dir.join("chimes-schedules.json");
    fs::write(&schedules, json!({"schedules":[{"enabled":true,"start_hhmm":"00:00","end_hhmm":"00:00",
        "days":["sun","mon","tue","wed","thu","fri","sat"],"posture":"dnd"}]}).to_string()).unwrap();
    assert_eq!(next(), json!({"ok":false,"reason":"Quiet hours or Do Not Disturb are active"}));
    fs::remove_file(schedules).unwrap();
    assert_eq!(next()["part"]["text"], "An answer for later");
    let muted = dir.join("muted-actors.json");
    fs::write(&muted, json!({"muted":[actor]}).to_string()).unwrap();
    assert_eq!(start(), json!({"ok":false,"reason":"This voice is muted"}));
    fs::remove_file(muted).unwrap();
    assert_eq!(start()["ok"], true);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn private_reply_waits_across_restart_until_the_mac_app_asks_once() {
    use std::os::unix::net::UnixStream;
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("private-restart", &voice);
    let (_calls, said) = listening_server(voice, Some(json!({"devices":[speaker()], "default_uid":"speaker"})));
    {
        let state = ServiceState::new(cfg.clone());
        call(&state, "device_attention_set", json!({"surface_id":"phone"}));
        let held = call(&state, "say", json!({"text":"Private reply", "min_privacy_scope":"private_ear"}));
        assert_eq!(held["receipt"]["audio"]["error_code"], "private_reply_waiting", "{held}");
        assert_eq!(held["receipt"]["outbox"]["queued"], false);
        assert!(!state.device_sync().reply_follow_state().to_string().contains("Private reply"));
        assert!(said.try_recv().is_err());
    }
    let mut service = ServiceHandle::start(cfg).unwrap();
    let request = |data: Value| {
        let mut stream = UnixStream::connect(service.socket_path()).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        writeln!(stream, "{data}").unwrap();
        let mut response = String::new();
        BufReader::new(stream).read_line(&mut response).unwrap();
        serde_json::from_str::<Value>(&response).unwrap()
    };
    let list = json!({"op":"private_replies", "action":"list"});
    let pending = request(list.clone());
    assert!(!pending.to_string().contains("Private reply"));
    let id = pending["value"]["ids"][0].as_str().unwrap();
    assert_eq!(pending["value"]["replies"][0]["id"], id);
    assert_eq!(pending["value"]["replies"][0]["name"], "xDive");
    assert!(pending["value"]["replies"][0]["why"].is_string());
    let read = json!({"op":"private_replies","action":"read","id":id});
    assert!(request(json!({"op":"private_replies","action":"read","id":id,"client":"mcp_guest"}))["error"].is_string());
    assert_eq!(request(read.clone())["value"], json!({"ok":true,"text":"Private reply"}));
    assert_eq!(request(read)["value"]["ok"], true, "reading leaves the reply waiting");
    let mut play = json!({"op":"private_replies", "action":"play", "id":id,"client":"mcp_guest"});
    assert!(request(play.clone())["error"].is_string());
    assert!(said.try_recv().is_err());
    play.as_object_mut().unwrap().remove("client");
    assert_eq!(request(play.clone())["value"]["ok"], true);
    said.try_recv().unwrap();
    assert_eq!(request(play)["value"]["ok"], false);
    assert!(said.try_recv().is_err());
    assert_eq!(request(list)["value"]["ids"], json!([]));
    service.stop();
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn remote_player_loss_returns_only_undispatched_speech_once_after_restart() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("resume", &voice);
    let (_calls, said) = listening_server(voice, Some(json!({"devices":[speaker()]})));
    {
        let state = ServiceState::new(cfg.clone());
        let store = state.device_sync();
        register_player(store, "phone");
        call(&state, "device_attention_set", json!({"surface_id":"phone"}));
        store.output_op("sink_unregister", &json!({"sink_id":"phone"}));
        let cancelled = call(&state, "say", json!({"reply_id":"cancel","text":"Do not resume"}));
        assert_eq!(cancelled["state"], "queued_offline");
        state.voice_runtime().be_quiet();
        assert!(store.reply_follow_state()["state"]["unsent_speech"].is_null());
        let held = call(&state, "say", json!({"reply_id":"once","text":"Ordinary line"}));
        assert_eq!(held["state"], "queued_offline", "{held}");
        let private = call(&state, "say", json!({"text":"Only me","min_privacy_scope":"private_ear"}));
        assert_eq!(private["receipt"]["audio"]["error_code"], "private_reply_waiting");
        assert!(said.try_recv().is_err());
    }
    let mut service = ServiceHandle::start(cfg).unwrap();
    let store = service.state().device_sync();
    store.set_remote_loss_grace(Duration::ZERO);
    said.recv_timeout(Duration::from_secs(5)).unwrap();
    assert!(follow(store, json!({"action":"next_part","reply_id":"once","surface_id":"phone"}))["part"].is_null());
    assert!(said.recv_timeout(Duration::from_millis(1100)).is_err());
    service.stop();
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn private_speech_never_enters_reply_follow_even_when_the_player_disconnects_before_dispatch() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("private-disconnect", &voice);
    let state = ServiceState::new(cfg);
    drop(voice);
    let store = state.device_sync();
    let (_, app) = state.subscribe_ws();
    let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
    let sink = json!({"sink_id":"ear","surface_id":"phone","privacy_scope":"private_ear",
        "capabilities":["speech.text"],"transport":{"kind":"xdive_ws_surface"}});
    assert_eq!(store.output_op("sink_register", &sink).0, 200);
    store.device_attention_set("phone").unwrap();
    let line = json!({"text":"For one listener", "min_privacy_scope":"private_ear"});
    let sent = call(&state, "say", line.clone());
    assert_eq!(sent["state"], "dispatched_to_sink", "{sent}");
    let dispatch = frames(&phone, "output:dispatch");
    assert_eq!(dispatch[0]["part"]["text"], "For one listener");
    assert_eq!(dispatch[0]["ephemeral"], true);
    drop(phone);
    let held = call(&state, "say", line);
    assert_eq!(held["receipt"]["audio"]["error_code"], "private_reply_waiting", "{held}");
    assert_eq!(held["receipt"]["outbox"]["queued"], false);
    assert!(!store.reply_follow_state().to_string().contains("For one listener"));
    let events: Vec<_> = app.try_iter().collect();
    assert!(events.iter().any(|s| s.contains("private_replies_changed")));
    assert!(events.iter().all(|s| !s.contains("For one listener")));
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn waiting_line_refreshes_expired_lease_and_follows_new_mac_default() {
    let headset = || json!({"device_uid":"ear","device_name":"Headset","sink_class":"physical_personal",
        "alive":true,"system_muted":false,"system_volume":0.7});
    let played_on = |route: Value| {
        let mut out = evidence();
        out["output_route"] = route;
        out
    };
    // 1. A line waits past the local output lease TTL, refreshes it, and is heard once.
    {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config("lease-expired", &voice);
        let state = ServiceState::new(cfg);
        let mut short_speaker = speaker();
        short_speaker["lease_ttl_ms"] = json!(25);
        let inventory = json!({"default_uid":"speaker","devices":[short_speaker]});
        std::thread::scope(|scope| {
            let turn = state.tts_echo().takes_its_turn();
            let line = scope.spawn(|| call(&state, "say", json!({"text":"After the lease"})));
            let mut calls = voice.incoming().flatten().filter_map(read_call);
            let (stream, path, _) = calls.next().unwrap();
            assert!(path.starts_with("GET /v1/audio/devices "));
            reply(stream, inventory.clone());
            let deadline = std::time::Instant::now() + Duration::from_secs(2);
            while state.tts_echo().queued_lines() == 0 {
                assert!(std::time::Instant::now() < deadline);
                std::thread::yield_now();
            }
            std::thread::sleep(Duration::from_millis(60));
            drop(turn);
            let (stream, path, _) = calls.next().unwrap();
            assert!(path.starts_with("GET /v1/audio/devices "));
            reply(stream, inventory);
            let (stream, path, body) = calls.next().unwrap();
            assert!(path.starts_with("POST /v1/audio/say "));
            assert_eq!(body["target_uid"], "speaker");
            reply(stream, evidence());
            assert_eq!(line.join().unwrap()["audible"], true);
            voice.set_nonblocking(true).unwrap();
            assert!(voice.accept().is_err());
        });
        fs::remove_dir_all(dir).unwrap();
    }
    // 2. macOS default switches from speakers to headphones while a line waits: heard once on headphones.
    {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config("default-switch", &voice);
        let state = ServiceState::new(cfg);
        let before = json!({"default_uid":"speaker","devices":[speaker(), headset()]});
        let after = json!({"default_uid":"ear","devices":[speaker(), headset()]});
        let say_targets = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let targets_bg = std::sync::Arc::clone(&say_targets);
        let switched = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let switched_bg = std::sync::Arc::clone(&switched);
        let server = std::thread::spawn(move || {
            for (stream, path, body) in voice.incoming().flatten().filter_map(read_call) {
                if path.starts_with("GET /v1/audio/devices ") {
                    reply(stream, if switched_bg.load(std::sync::atomic::Ordering::Acquire) { after.clone() } else { before.clone() });
                } else if path.starts_with("POST /v1/audio/say ") {
                    let uid = body["target_uid"].as_str().unwrap_or("").to_owned();
                    targets_bg.lock().unwrap().push(uid.clone());
                    reply(stream, played_on(if uid == "ear" { headset() } else { speaker() }));
                    break;
                } else {
                    reply(stream, json!({}));
                }
            }
        });
        std::thread::scope(|scope| {
            let turn = state.tts_echo().takes_its_turn();
            let line = scope.spawn(|| call(&state, "say", json!({"text":"Onto headphones"})));
            let deadline = std::time::Instant::now() + Duration::from_secs(2);
            while state.tts_echo().queued_lines() == 0 {
                assert!(std::time::Instant::now() < deadline);
                std::thread::yield_now();
            }
            switched.store(true, std::sync::atomic::Ordering::Release);
            drop(turn);
            let result = line.join().unwrap();
            assert_eq!(result["audible"], true, "{result}");
        });
        server.join().unwrap();
        assert_eq!(*say_targets.lock().unwrap(), ["ear"]);
        fs::remove_dir_all(dir).unwrap();
    }
    // 3. A pinned line and a private line are still not sent anywhere else when the output changes while waiting.
    for private in [false, true] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config(if private { "wait-private" } else { "wait-pinned" }, &voice);
        let state = ServiceState::new(cfg);
        let initial = json!({"default_uid":"ear","devices":[speaker(), headset()]});
        let changed = json!({"default_uid":"speaker","devices":[speaker(), {"device_uid":"ear","sink_class":"physical_personal","alive":false}]});
        let req = if private {
            json!({"text":"Stay private","min_privacy_scope":"private_ear"})
        } else {
            json!({"text":"Stay pinned","target_uid":"ear","user_pinned":true})
        };
        std::thread::scope(|scope| {
            let turn = state.tts_echo().takes_its_turn();
            let line = scope.spawn(|| call(&state, "say", req.clone()));
            let mut calls = voice.incoming().flatten().filter_map(read_call);
            let (stream, path, _) = calls.next().unwrap();
            assert!(path.starts_with("GET /v1/audio/devices "));
            reply(stream, initial);
            let deadline = std::time::Instant::now() + Duration::from_secs(2);
            while state.tts_echo().queued_lines() == 0 {
                assert!(std::time::Instant::now() < deadline);
                std::thread::yield_now();
            }
            drop(turn);
            let (stream, path, _) = calls.next().unwrap();
            assert!(path.starts_with("GET /v1/audio/devices "));
            reply(stream, changed);
            assert_no_more_requests(&voice, &line);
            let result = line.join().unwrap();
            assert_eq!(result["audible"], false, "{result}");
            if private {
                assert_eq!(result["receipt"]["audio"]["error_code"], "private_reply_waiting", "{result}");
            } else {
                assert_eq!(result["receipt"]["audio"]["error_code"], "route_changed", "{result}");
            }
        });
        fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn waiting_line_on_headphones_or_virtual_default_moves_to_phone_once() {
    for (label, default_sink) in [
        ("headphones", json!({"device_uid":"ear","device_name":"Headset","sink_class":"physical_personal","alive":true,"system_muted":false,"system_volume":0.7})),
        ("virtual", json!({"device_uid":"loom","device_name":"Studio Monitor","is_virtual":true,"alive":true,"system_muted":false,"system_volume":0.7})),
    ] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config(&format!("handoff-{label}"), &voice);
        let state = ServiceState::new(cfg);
        let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
        register_player(state.device_sync(), "phone");
        let uid = default_sink["device_uid"].as_str().unwrap().to_owned();
        let inventory = json!({"default_uid":uid,"devices":[default_sink]});
        std::thread::scope(|scope| {
            let turn = state.tts_echo().takes_its_turn();
            let line = scope.spawn(|| call(&state, "say", json!({"text":"To the phone"})));
            let mut calls = voice.incoming().flatten().filter_map(read_call);
            let (stream, path, _) = calls.next().unwrap();
            assert!(path.starts_with("GET /v1/audio/devices "));
            reply(stream, inventory);
            let deadline = std::time::Instant::now() + Duration::from_secs(2);
            while state.tts_echo().queued_lines() == 0 {
                assert!(std::time::Instant::now() < deadline);
                std::thread::yield_now();
            }
            let handoff = scope.spawn(|| call(&state, "device_attention_set", json!({"surface_id":"phone"})));
            let (stream, path, _) = calls.next().unwrap();
            assert!(path.starts_with("POST /v1/audio/stop "));
            reply(stream, json!({}));
            assert_eq!(handoff.join().unwrap()["holder"], "phone");
            drop(turn);
            assert_no_more_requests(&voice, &line);
            assert_eq!(line.join().unwrap()["state"], "dispatched_to_sink");
        });
        let dispatched = frames(&phone, "output:dispatch");
        assert_eq!(dispatched.len(), 1, "{label}: {dispatched:?}");
        assert_eq!(dispatched[0]["part"]["text"], "To the phone");
        fs::remove_dir_all(dir).unwrap();
    }
}

#[test]
fn unavailable_picked_output_explains_silence_once_for_spoken_requests() {
    let voice = TcpListener::bind("127.0.0.1:0").unwrap();
    let (dir, cfg) = config("picked-gone", &voice);
    let state = ServiceState::new(cfg);
    let (_calls, _said) = listening_server(voice, Some(json!({
        "default_uid":"speaker","target_uid":"ear",
        "devices":[speaker(), {"device_uid":"ear","device_name":"Headset","sink_class":"physical_personal","alive":false}]
    })));
    let (_, app) = state.subscribe_ws();
    // Unasked speech does not post a voice:problem.
    let unasked = state.say_aloud("Unasked", None, None, false);
    assert_eq!(unasked.audio.error_code.as_deref(), Some("selected_output_unavailable"));
    assert!(frames(&app, "voice:problem").is_empty());

    let actor = "mcp_robin";
    state.register_present(actor, json!({"name":"Robin"}).as_object().unwrap()).unwrap();
    let targets = [actor.to_owned()];
    let turn_number = state.open_user_turn(&targets, false, false);
    state.hand_over_with_turn(&xdive_service::said::Said {
        speaker: None, called_by_name: false, room: &[], text: "Hello?", modality: "voice",
        from: None, event_id: None, for_all: false, wakes: false, answered: false,
    }, &targets, Some(turn_number));
    let say_asked = |text: &str| dispatch_op(&state, "say", json!({"text":text}).as_object().unwrap(), Some(actor), None).unwrap();
    let first = say_asked("First reply");
    assert_eq!(first["receipt"]["audio"]["error_code"], "selected_output_unavailable", "{first}");
    let problems = frames(&app, "voice:problem");
    assert_eq!(problems.len(), 1, "{problems:?}");
    assert_eq!(problems[0]["message"], "I couldn't say my reply out loud. The output is disconnected.");
    let second = say_asked("Second reply");
    assert_eq!(second["receipt"]["audio"]["error_code"], "selected_output_unavailable", "{second}");
    assert!(frames(&app, "voice:problem").is_empty(), "the same silence is told once");
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn private_reply_play_uses_picked_output_and_refuses_picked_virtual() {
    use std::os::unix::net::UnixStream;
    let headset = json!({"device_uid":"ear","device_name":"Headset","sink_class":"physical_personal",
        "alive":true,"system_muted":false,"system_volume":0.7});
    let loom = json!({"device_uid":"loom","device_name":"Studio Monitor","is_virtual":true,
        "alive":true,"system_muted":false,"system_volume":0.7});
    for (label, target_uid, pin_in_store, expect_ok) in [
        ("server-pin-headphones", Some("ear"), false, true),
        ("store-pin-headphones", None, true, true),
        ("server-pin-virtual", Some("loom"), false, false),
    ] {
        let voice = TcpListener::bind("127.0.0.1:0").unwrap();
        let (dir, cfg) = config(&format!("private-play-{label}"), &voice);
        let inventory = json!({"default_uid":"speaker","target_uid":target_uid,"devices":[speaker(), headset.clone(), loom.clone()]});
        let (say_tx, say_rx) = std::sync::mpsc::channel::<Value>();
        let ear_route = headset.clone();
        std::thread::spawn(move || {
            for (stream, path, body) in voice.incoming().flatten().filter_map(read_call) {
                if path.starts_with("GET /v1/audio/devices ") {
                    reply(stream, inventory.clone());
                } else if path.starts_with("POST /v1/audio/say ") {
                    let mut out = evidence();
                    if body["target_uid"] == "ear" { out["output_route"] = ear_route.clone(); }
                    if say_tx.send(body).is_err() { break; }
                    reply(stream, out);
                } else {
                    reply(stream, json!({}));
                }
            }
        });
        let mut service = ServiceHandle::start(cfg).unwrap();
        let state = service.state();
        let request = |data: Value| {
            let mut stream = UnixStream::connect(service.socket_path()).unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            writeln!(stream, "{data}").unwrap();
            let mut response = String::new();
            BufReader::new(stream).read_line(&mut response).unwrap();
            serde_json::from_str::<Value>(&response).unwrap()["value"].clone()
        };
        // Hold a private reply while attention is on the phone (no phone player).
        call(state, "device_attention_set", json!({"surface_id":"phone"}));
        let held = call(state, "say", json!({"text":"Private line","min_privacy_scope":"private_ear"}));
        assert_eq!(held["receipt"]["audio"]["error_code"], "private_reply_waiting", "{label}: {held}");
        let id = request(json!({"op":"private_replies","action":"list"}))["ids"][0].as_str().unwrap().to_owned();
        if pin_in_store {
            let _ = call(state, "output_plan", json!({}));
            assert_eq!(state.device_sync().output_op("sink_set_policy", &json!({"sink_id":"ca:ear","policy":{"pinned_by_user":true}})).0, 200);
        }
        let played = request(json!({"op":"private_replies","action":"play","id":id}));
        if expect_ok {
            assert_eq!(played["ok"], true, "{label}: {played}");
            let body = say_rx.try_recv().expect("should have played on headphones");
            assert_eq!(body["target_uid"], "ear", "{label}: {body}");
            assert_eq!(body["user_pinned"], true, "{label}: {body}");
            assert_eq!(request(json!({"op":"private_replies","action":"list"}))["ids"], json!([]));
        } else {
            assert_eq!(played, json!({"ok":false,"waiting":true}), "{label}: {played}");
            assert!(say_rx.try_recv().is_err(), "{label}: virtual output must not play");
            assert_eq!(request(json!({"op":"private_replies","action":"list"}))["ids"], json!([id]));
        }
        service.stop();
        fs::remove_dir_all(dir).unwrap();
    }
}
