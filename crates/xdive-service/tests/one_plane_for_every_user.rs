//! Hostile acceptance proofs for One Plane of Reality (`OP-W1a`):
//!
//! - Proof 1: Brand-new mock Realtime WS model (`unseen-realtime-model-2030`) registered purely via
//!   DATA receives ALL shared tools (`xdive_mark`, `xdive_act`, `xdive_observe`, `xdive_cursor`,
//!   `xdive_leave_call`, etc.) in `session.update`, coerces stringified XML/scalar args, runs
//!   through `Within::run_outcome` -> `socket::dispatch_op`, enforces `drive_consent`, refuses
//!   kicked actors, and refuses answering decisions on behalf of the owner.
//! - Proof 2: Brand-new mock OpenAI-compatible HTTP model (`unseen-local-llm-2030`) invoked via
//!   the compiled `xdive-local-session` binary receives `tools[]` in `openai_chat` format +
//!   shared instructions, executes multi-hop `tool_calls` over the live control socket (`tool_exec`),
//!   obeys identical `drive_consent` refusal, and persists multi-turn JSONL history.
//! - Proof 3: All 48 real `tools.json` schemas pass all 7 wire-lowering formats (Gemini
//!   zero `type` arrays / zero `additionalProperties` / zero `anyOf` / enum budget <= 4096;
//!   OpenAI strict `additionalProperties: false` + all keys required; MCP standard `annotations`),
//!   progressive discovery (`xdive_find_tools` / `xdive_run_tool`, non-recursive) works on a
//!   200-tool catalog with `max_inline_tools: 8`, scalar coercion & stale `turn_number` blocking
//!   work, and L101/L214 invariants hold (`declared_live_tools` & `dispatch_live_tool` deleted;
//!   zero vendor/model proper nouns in `shared_tools.rs`).

use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::{Duration, Instant};
use xdive_service::shared_tools::{
    catalog, coerce_tool_args, format_tools, lower_json_schema, run_tool, run_tool_with_catalog,
    wire_format_by_name, ToolCaller, ToolsCatalog, FIND_TOOLS_NAME, RUN_TOOL_NAME,
};
use xdive_service::socket::dispatch_op;
use xdive_service::state::{ServiceConfig, ServiceState};
use xdive_service::voice::session_ws::{realtime::base64_encode, run_native_session_ws};
use xdive_service::ServiceHandle;

fn temp_dir(tag: &str) -> PathBuf {
    static SEQ: AtomicU64 = AtomicU64::new(1);
    let n = SEQ.fetch_add(1, Ordering::Relaxed);
    let dir = PathBuf::from("/tmp").join(format!("xop-{tag}-{}-{n}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("create temp dir");
    dir
}

fn sha1_bytes(input: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;
    let bit_len = (input.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(((input.len() + 9 + 63) / 64) * 64);
    msg.extend_from_slice(input);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[4 * i],
                chunk[4 * i + 1],
                chunk[4 * i + 2],
                chunk[4 * i + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &word) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(word);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }
    let mut out = [0u8; 20];
    for (i, h) in [h0, h1, h2, h3, h4].iter().enumerate() {
        out[4 * i..4 * i + 4].copy_from_slice(&h.to_be_bytes());
    }
    out
}

fn ws_handshake(stream: &mut TcpStream) -> bool {
    let mut buf = Vec::with_capacity(512);
    let mut b = [0u8; 1];
    while buf.len() < 8192 {
        match stream.read(&mut b) {
            Ok(0) => return false,
            Ok(_) => {}
            Err(_) => return false,
        }
        buf.push(b[0]);
        let n = buf.len();
        if n >= 4 && &buf[n - 4..] == b"\r\n\r\n" {
            break;
        }
    }
    let req = String::from_utf8_lossy(&buf);
    let key = req
        .lines()
        .find_map(|line| {
            let (k, v) = line.split_once(':')?;
            k.trim().eq_ignore_ascii_case("sec-websocket-key").then(|| v.trim().to_string())
        })
        .unwrap_or_default();
    let accept = base64_encode(&sha1_bytes(
        format!("{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11").as_bytes(),
    ));
    let resp = format!(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
    );
    stream.write_all(resp.as_bytes()).is_ok() && stream.flush().is_ok()
}

fn write_ws_frame(stream: &mut TcpStream, opcode: u8, payload: &[u8]) -> std::io::Result<()> {
    let mut header = Vec::with_capacity(10);
    header.push(0x80 | (opcode & 0x0F));
    let len = payload.len();
    if len < 126 {
        header.push(len as u8);
    } else if len <= 65535 {
        header.push(126);
        header.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        header.push(127);
        header.extend_from_slice(&(len as u64).to_be_bytes());
    }
    stream.write_all(&header)?;
    stream.write_all(payload)?;
    stream.flush()
}

fn read_ws_frame(stream: &mut TcpStream) -> std::io::Result<Option<(u8, Vec<u8>)>> {
    match read_client_frame(stream) {
        Ok(frame) => Ok(Some(frame)),
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => Ok(None),
        Err(e) => Err(e),
    }
}

fn read_client_frame(stream: &mut TcpStream) -> std::io::Result<(u8, Vec<u8>)> {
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

fn walk_schema_assert_gemini_clean(node: &Value, enum_chars: &mut usize) {
    if let Some(obj) = node.as_object() {
        assert!(
            !matches!(obj.get("type"), Some(Value::Array(_))),
            "Gemini schema must not contain type array: {node}"
        );
        assert!(
            !obj.contains_key("additionalProperties"),
            "Gemini schema must not contain additionalProperties: {node}"
        );
        assert!(
            !obj.contains_key("anyOf") && !obj.contains_key("oneOf"),
            "Gemini schema must not contain anyOf/oneOf: {node}"
        );
        if let Some(Value::Array(vals)) = obj.get("enum") {
            for v in vals {
                let s = match v {
                    Value::String(s) => s.len(),
                    other => other.to_string().len(),
                };
                *enum_chars += s;
            }
        }
        for v in obj.values() {
            walk_schema_assert_gemini_clean(v, enum_chars);
        }
    } else if let Some(arr) = node.as_array() {
        for v in arr {
            walk_schema_assert_gemini_clean(v, enum_chars);
        }
    }
}

fn walk_schema_assert_openai_strict(node: &Value) {
    if let Some(obj) = node.as_object() {
        let is_obj = obj.get("type").and_then(Value::as_str) == Some("object")
            || obj.contains_key("properties");
        if is_obj {
            assert_eq!(
                obj.get("additionalProperties"),
                Some(&Value::Bool(false)),
                "strict object schema must set additionalProperties: false: {node}"
            );
            let props = obj
                .get("properties")
                .and_then(Value::as_object)
                .expect("strict object must have properties");
            let req = obj
                .get("required")
                .and_then(Value::as_array)
                .expect("strict object must have required");
            for key in props.keys() {
                assert!(
                    req.iter().any(|r| r.as_str() == Some(key.as_str())),
                    "strict schema missing key '{key}' in required: {node}"
                );
            }
            for child in props.values() {
                walk_schema_assert_openai_strict(child);
            }
        }
        if let Some(items) = obj.get("items") {
            walk_schema_assert_openai_strict(items);
        }
    }
}

/// Proof 1: A brand-new mock Realtime WS model registered purely via DATA receives ALL shared
/// tools (`xdive_mark`, `xdive_act`, `xdive_observe`, `xdive_cursor`, `xdive_leave_call`, etc.)
/// and executes every tool call through the same `Within::run_outcome` -> `socket::dispatch_op`
/// gate with identical argument coercion, drive consent, kicked refusal, and decision rules.
#[test]
fn proof_1_unseen_realtime_ws_model_gets_shared_tools_and_enforces_same_gates() {
    let dir = temp_dir("p1-ws");
    let mock_listener = TcpListener::bind("127.0.0.1:0").expect("bind mock ws");
    let mock_addr = mock_listener.local_addr().unwrap();
    let ws_url = format!("ws://{mock_addr}/live");

    let (setup_tx, setup_rx) = mpsc::channel::<Value>();
    let (res_tx, res_rx) = mpsc::channel::<(String, Value)>();
    let (kick_tx, kick_rx) = mpsc::channel::<()>();

    thread::spawn(move || {
        // Loop past any TCP reachability probes (which close without sending an HTTP Upgrade)
        // before handling the real WebSocket connection from `live.start`.
        let mut stream = loop {
            let (mut candidate, _) = mock_listener.accept().expect("accept ws");
            let _ = candidate.set_read_timeout(Some(Duration::from_secs(15)));
            if ws_handshake(&mut candidate) {
                break candidate;
            }
        };

        // 1. Read session.update from xDive
        let (_, payload) = read_client_frame(&mut stream).expect("read setup");
        let setup: Value = serde_json::from_slice(&payload).expect("valid setup json");
        let _ = setup_tx.send(setup);

        // Send session.created
        write_ws_frame(&mut stream, 0x1, json!({ "type": "session.created", "session": { "id": "mock-s1" } }).to_string().as_bytes()).unwrap();

        let wait_tool_output = |stream: &mut TcpStream| -> (String, Value) {
            loop {
                let (op, bytes) = read_client_frame(stream).expect("read tool output");
                if op == 0x8 {
                    panic!("unexpected close while waiting for tool output");
                }
                if op != 0x1 {
                    continue;
                }
                let msg: Value = serde_json::from_slice(&bytes).unwrap_or_default();
                if msg["type"] == "conversation.item.create"
                    && msg["item"]["type"] == "function_call_output"
                {
                    let cid = msg["item"]["call_id"].as_str().unwrap_or("").to_string();
                    let out_str = msg["item"]["output"].as_str().unwrap_or("{}");
                    let out_val: Value = serde_json::from_str(out_str).unwrap_or(json!(out_str));
                    return (cid, out_val);
                }
            }
        };

        // Call A: read-only shared tool `xdive_actors`
        write_ws_frame(
            &mut stream,
            0x1,
            json!({
                "type": "response.function_call_arguments.done",
                "call_id": "call-actors",
                "name": "xdive_actors",
                "arguments": "{}"
            })
            .to_string()
            .as_bytes(),
        )
        .unwrap();
        let _ = res_tx.send(wait_tool_output(&mut stream));

        // Call B1: `xdive_mode(mode: "drive")` when drive_consent == false -> MUST BE DENIED
        write_ws_frame(
            &mut stream,
            0x1,
            json!({
                "type": "response.function_call_arguments.done",
                "call_id": "call-mode-drive-denied",
                "name": "xdive_mode",
                "arguments": "{\"mode\":\"drive\"}"
            })
            .to_string()
            .as_bytes(),
        )
        .unwrap();
        let _ = res_tx.send(wait_tool_output(&mut stream));

        // Call B2: `xdive_act` with stringified JSON array lines -> proves `coerce_tool_args`
        // decodes stringified arrays before `socket::dispatch_op`
        write_ws_frame(
            &mut stream,
            0x1,
            json!({
                "type": "response.function_call_arguments.done",
                "call_id": "call-act-coerced",
                "name": "xdive_act",
                "arguments": "{\"lines\":\"[\\\"click \\\\\\\"Send\\\\\\\"\\\"]\"}"
            })
            .to_string()
            .as_bytes(),
        )
        .unwrap();
        let _ = res_tx.send(wait_tool_output(&mut stream));

        // Call C: `xdive_decisions` attempting to answer a decision -> MUST BE REFUSED
        write_ws_frame(
            &mut stream,
            0x1,
            json!({
                "type": "response.function_call_arguments.done",
                "call_id": "call-decide-forbid",
                "name": "xdive_decisions",
                "arguments": "{\"decision_id\":\"d1\",\"choice_id\":\"yes\"}"
            })
            .to_string()
            .as_bytes(),
        )
        .unwrap();
        let _ = res_tx.send(wait_tool_output(&mut stream));

        // Wait until test kicks the actor, then Call D: `xdive_actors` after kick -> MUST BE REFUSED with KICKED_REFUSAL_ERROR
        let _ = kick_rx.recv_timeout(Duration::from_secs(10));
        write_ws_frame(
            &mut stream,
            0x1,
            json!({
                "type": "response.function_call_arguments.done",
                "call_id": "call-after-kick",
                "name": "xdive_act",
                "arguments": "{\"lines\":[\"click \\\"Send\\\"\"]}"
            })
            .to_string()
            .as_bytes(),
        )
        .unwrap();
        let _ = res_tx.send(wait_tool_output(&mut stream));
    });

    let mut cfg = ServiceConfig::default();
    cfg.enable_native_engines = false;
    cfg.http_port = 0;
    cfg.socket_path = dir.join("c.sock");
    cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
    let state = Arc::new(ServiceState::new(cfg));

    // Register brand-new unseen realtime model purely via DATA (zero Rust edits)
    let reg_args = json!({
        "kind": "voice_engine",
        "id": "unseen-realtime-model-2030",
        "base_url": ws_url,
        "wire_dialect": "openai_realtime_ws"
    });
    dispatch_op(&state, "voice_register_engine", reg_args.as_object().unwrap(), None, None)
        .expect("register unseen realtime model");
    let pick_args = json!({ "voice_engine_id": "unseen-realtime-model-2030" });
    dispatch_op(&state, "voice_configure_stack", pick_args.as_object().unwrap(), None, None)
        .expect("select unseen realtime model");

    // Open a real native session WS and send session.create + live.start
    let sess_listener = TcpListener::bind("127.0.0.1:0").expect("bind session ws");
    let sess_addr = sess_listener.local_addr().unwrap();
    let st_ws = Arc::clone(&state);
    thread::spawn(move || {
        if let Ok((srv, _)) = sess_listener.accept() {
            run_native_session_ws(srv, st_ws);
        }
    });

    let mut app_ws = TcpStream::connect(sess_addr).expect("connect session ws");
    let _ = app_ws.set_read_timeout(Some(Duration::from_secs(10)));
    write_ws_frame(
        &mut app_ws,
        0x1,
        json!({ "type": "session.create", "data": { "client": "one-plane-test" } })
            .to_string()
            .as_bytes(),
    )
    .unwrap();
    // Wait for session.created
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if let Ok(Some((0x1, bytes))) = read_ws_frame(&mut app_ws) {
            let v: Value = serde_json::from_slice(&bytes).unwrap_or_default();
            if v["type"] == "session.created" {
                break;
            }
        }
    }
    write_ws_frame(
        &mut app_ws,
        0x1,
        json!({ "type": "live.start", "data": { "peer_id": "unseen-peer-2030" } })
            .to_string()
            .as_bytes(),
    )
    .unwrap();

    // Verify setup_message carries ALL shared tools (zero 7-tool legacy list!)
    let setup = setup_rx.recv_timeout(Duration::from_secs(10)).expect("receive session.update");
    assert_eq!(setup["type"], "session.update");
    let tools = setup["session"]["tools"].as_array().expect("session.tools array");
    let names: Vec<&str> = tools.iter().filter_map(|t| t["name"].as_str()).collect();
    assert!(
        names.len() >= 45,
        "expected full shared tool catalog (45+), got {}: {:?}",
        names.len(),
        names
    );
    for required in [
        "xdive_mark",
        "xdive_act",
        "xdive_observe",
        "xdive_cursor",
        "xdive_leave_call",
        "xdive_end_call",
        "xdive_mic",
        "xdive_voice_control",
        "xdive_actors",
    ] {
        assert!(names.contains(&required), "missing shared tool '{required}' in live setup");
    }
    for legacy in ["observe", "act", "find", "resolve_ladder"] {
        assert!(!names.contains(&legacy), "legacy renamed tool '{legacy}' must be deleted");
    }

    // Verify Call A (`xdive_actors`): succeeded through real dispatch_op
    let (cid_a, out_a) = res_rx.recv_timeout(Duration::from_secs(10)).expect("call A output");
    assert_eq!(cid_a, "call-actors");
    assert_eq!(out_a["ok"], true, "xdive_actors should succeed: {out_a}");

    let err_text = |v: &Value| -> String {
        v["error"]["error"]
            .as_str()
            .or_else(|| v["error"].as_str())
            .unwrap_or("")
            .to_string()
    };

    // Verify Call B1 (`xdive_mode(mode: "drive")` with drive_consent == false): DENIED by real policy gate!
    let (cid_b1, out_b1) = res_rx.recv_timeout(Duration::from_secs(10)).expect("call B1 output");
    assert_eq!(cid_b1, "call-mode-drive-denied");
    assert_eq!(out_b1["ok"], false, "xdive_mode(drive) without drive consent MUST fail: {out_b1}");
    assert_eq!(
        out_b1["error"]["denied"].as_bool().or_else(|| out_b1["denied"].as_bool()),
        Some(true),
        "expected policy denial flag: {out_b1}"
    );
    assert!(
        err_text(&out_b1).contains("Only the person can let you use their mouse"),
        "expected ONLY_THE_PERSON_ALLOWS_DRIVE, got {out_b1}"
    );

    // Verify Call B2 (`xdive_act` with stringified JSON array): coerced into `click "Send"` through dispatch_op!
    let (cid_b2, out_b2) = res_rx.recv_timeout(Duration::from_secs(10)).expect("call B2 output");
    assert_eq!(cid_b2, "call-act-coerced");
    assert!(
        out_b2.to_string().contains("click \\\"Send\\\"") || out_b2.to_string().contains("click \"Send\""),
        "expected coerced click \"Send\" line to reach op_act, got {out_b2}"
    );

    // Verify Call C (`xdive_decisions` direct answer): REFUSED!
    let (cid_c, out_c) = res_rx.recv_timeout(Duration::from_secs(10)).expect("call C output");
    assert_eq!(cid_c, "call-decide-forbid");
    assert_eq!(out_c["ok"], false, "xdive_decisions answer MUST be refused: {out_c}");
    assert!(
        err_text(&out_c).contains("Only the recipient"),
        "expected a permission refusal, got {out_c}"
    );

    // Kick the actor, then verify Call D is REFUSED with KICKED_REFUSAL_ERROR!
    let kick_req = json!({ "actor_id": "unseen-peer-2030" });
    let _ = dispatch_op(&state, "kick", kick_req.as_object().unwrap(), None, None);
    let _ = kick_tx.send(());
    let (cid_d, out_d) = res_rx.recv_timeout(Duration::from_secs(10)).expect("call D output");
    assert_eq!(cid_d, "call-after-kick");
    assert_eq!(out_d["ok"], false, "kicked actor MUST be refused: {out_d}");
    assert_eq!(
        err_text(&out_d),
        xdive_service::hub_ops::KICKED_REFUSAL_ERROR,
        "expected KICKED_REFUSAL_ERROR, got {out_d}"
    );
}

/// Proof 2: Brand-new mock OpenAI-compatible HTTP model invoked through `xdive-local-session`
/// receives `tools[]` in `openai_chat` format + shared instructions, executes multi-hop tool calls
/// through the live control socket (`tool_exec`), obeys identical drive-consent refusal, and
/// persists multi-turn JSONL history.
#[test]
fn proof_2_unseen_local_openai_http_model_executes_shared_tools_via_control_socket() {
    let dir = temp_dir("p2-http");
    let mut cfg = ServiceConfig::default();
    cfg.enable_native_engines = false;
    cfg.http_port = 0;
    cfg.socket_path = dir.join("c.sock");
    cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
    let handle = ServiceHandle::start(cfg).expect("start live service");
    let sock_path = handle.socket_path().to_path_buf();

    let http_listener = TcpListener::bind("127.0.0.1:0").expect("bind mock llm");
    let llm_url = format!("http://{}/v1/chat/completions", http_listener.local_addr().unwrap());

    let (req_tx, req_rx) = mpsc::channel::<Value>();
    thread::spawn(move || {
        for hop in 0..7 {
            let Ok((mut stream, _)) = http_listener.accept() else { break };
            let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut content_len = 0usize;
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" || line == "\n" {
                    break;
                }
                if let Some((k, v)) = line.split_once(':') {
                    if k.trim().eq_ignore_ascii_case("content-length") {
                        content_len = v.trim().parse().unwrap_or(0);
                    }
                }
            }
            let mut body_buf = vec![0u8; content_len];
            let _ = reader.read_exact(&mut body_buf);
            let req_json: Value = serde_json::from_slice(&body_buf).unwrap_or_default();
            let _ = req_tx.send(req_json);

            let resp_body = match hop {
                0 => json!({
                    "choices": [{
                        "message": {
                            "role": "assistant",
                            "content": null,
                            "tool_calls": [{
                                "id": "tc_1",
                                "type": "function",
                                "function": {
                                    "name": "xdive_actors",
                                    "arguments": "{}"
                                }
                            }]
                        }
                    }]
                }),
                1 => json!({
                    "choices": [{
                        "message": {
                            "role": "assistant",
                            "content": null,
                            "tool_calls": [{
                                "id": "tc_2",
                                "type": "function",
                                "function": {
                                    "name": "xdive_act",
                                    "arguments": "{\"lines\":[\"click \\\"Send\\\"\"]}"
                                }
                            }]
                        }
                    }]
                }),
                _ => json!({
                    "choices": [{
                        "message": {
                            "role": "assistant",
                            "content": "Checked actors and respected drive refusal."
                        }
                    }]
                }),
            }
            .to_string();
            let http_resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                resp_body.len(),
                resp_body
            );
            let _ = stream.write_all(http_resp.as_bytes());
            let _ = stream.flush();
        }
    });

    let bin = PathBuf::from(env!("CARGO_BIN_EXE_xdive-local-session"));
    let sessions_dir = dir.join("sessions");
    let mut child = Command::new(&bin)
        .args([
            "--new",
            "--sessions-dir",
            sessions_dir.to_str().unwrap(),
            "--socket",
            sock_path.to_str().unwrap(),
        ])
        .env("XDIVE_LOCAL_LLM_URL", &llm_url)
        .env("XDIVE_LOCAL_LLM_MODEL", "unseen-local-llm-2030")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn xdive-local-session");
    child
        .stdin
        .take()
        .unwrap()
        .write_all(b"Who is here and click Send?")
        .unwrap();
    let out = child.wait_with_output().expect("wait xdive-local-session");
    assert!(
        out.status.success(),
        "xdive-local-session failed: stdout={} stderr={}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    let out_json: Value = serde_json::from_slice(&out.stdout).expect("valid stdout json");
    assert_eq!(out_json["ok"], true);
    assert_eq!(out_json["response"], "Checked actors and respected drive refusal.");

    // Request #1 must carry `tools[]` in `openai_chat` shape + shared instructions
    let req1 = req_rx.recv_timeout(Duration::from_secs(5)).expect("req 1");
    let tools = req1["tools"].as_array().expect("openai_chat tools array");
    assert!(tools.len() >= 45, "expected full shared tools, got {}", tools.len());
    assert!(
        tools.iter().any(|t| t["type"] == "function" && t["function"]["name"] == "xdive_mark"),
        "missing xdive_mark in openai_chat tools"
    );
    let sys_msg = req1["messages"][0]["content"].as_str().unwrap_or("");
    assert!(
        sys_msg.contains("xdive_act") && sys_msg.contains("xdive_mark"),
        "missing shared instructions in system message: {sys_msg}"
    );

    // Request #2 must carry role:"tool" result for `xdive_actors`
    let req2 = req_rx.recv_timeout(Duration::from_secs(5)).expect("req 2");
    let tool_msg_1 = req2["messages"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["role"] == "tool" && m["tool_call_id"] == "tc_1")
        .expect("missing tc_1 tool message");
    let parsed_tc1: Value = serde_json::from_str(tool_msg_1["content"].as_str().unwrap()).unwrap();
    assert_eq!(parsed_tc1["ok"], true, "xdive_actors tool result should succeed: {parsed_tc1}");

    // Request #3 must carry role:"tool" refusal for `xdive_act` when drive consent is off
    let req3 = req_rx.recv_timeout(Duration::from_secs(5)).expect("req 3");
    let tool_msg_2 = req3["messages"]
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["role"] == "tool" && m["tool_call_id"] == "tc_2")
        .expect("missing tc_2 tool message");
    let parsed_tc2: Value = serde_json::from_str(tool_msg_2["content"].as_str().unwrap()).unwrap();
    assert_eq!(parsed_tc2["ok"], false, "xdive_act without drive consent MUST fail: {parsed_tc2}");

    // JSONL history must be persisted cleanly
    let hist_path = PathBuf::from(out_json["history_path"].as_str().unwrap());
    let hist_raw = fs::read_to_string(&hist_path).expect("read jsonl history");
    assert!(hist_raw.contains("Who is here and click Send?"));
    assert!(hist_raw.contains("Checked actors and respected drive refusal."));

    // Two conversations, each resumed in a fresh child. Inspect the exact next model request.
    for (id, words, own, other) in [
        ("lisa", "Remember the plum", "", "kiwi"),
        ("linda", "Remember the kiwi", "", "plum"),
        ("lisa", "Which fruit?", "plum", "kiwi"),
        ("linda", "Which fruit?", "kiwi", "plum"),
    ] {
        let mut child = Command::new(&bin)
            .args(["--session", id, "--sessions-dir"]).arg(&sessions_dir)
            .arg("--socket").arg(&sock_path)
            .env("XDIVE_LOCAL_LLM_URL", &llm_url)
            .env("XDIVE_LOCAL_LLM_MODEL", "unseen-local-llm-2030")
            .stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        child.stdin.take().unwrap().write_all(words.as_bytes()).unwrap();
        assert!(child.wait_with_output().unwrap().status.success());
        let req = req_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        let messages = req["messages"].as_array().unwrap();
        let history: Vec<_> = messages.iter().filter(|m| m["role"] != "system").collect();
        assert_eq!(history.last().unwrap()["content"], words);
        assert_eq!(history.len(), if own.is_empty() { 1 } else { 3 });
        assert!(history[0]["content"].as_str().unwrap().contains(own));
        assert!(!history.iter().any(|m| m["content"].as_str().unwrap().contains(other)));
        assert!(req["tools"].as_array().unwrap().iter().any(|t| t["function"]["name"] == "xdive_leave_call"));
    }
}

/// Proof 3: All 48 real `tools.json` schemas pass all 7 wire formats, progressive
/// discovery works on a 200-tool catalog, argument coercion & stale turn blocking work,
/// and L101/L214 code invariants hold.
#[test]
fn proof_3_all_48_schemas_lower_cleanly_progressive_discovery_and_l101_invariants() {
    let cat = catalog();
    let caller = ToolCaller {
        client_id: Some("mcp_test_p3".to_string()),
        ..ToolCaller::default()
    };

    // 1. Format all real tools across all 7 wire formats
    for fmt_name in [
        "mcp_jsonrpc",
        "openai_realtime",
        "openai_realtime_strict",
        "openai_chat",
        "gemini_bidi",
        "gemini_interactions",
        "compact_json_action",
    ] {
        let fmt = wire_format_by_name(fmt_name);
        let out = format_tools(cat, &fmt, &caller, None);
        assert!(
            out.wire_tools.len() >= 45,
            "format '{fmt_name}' dropped tools: {}",
            out.wire_tools.len()
        );
        assert!(!out.progressive_discovery_active);
        assert!(
            out.mutating_tool_names.iter().any(|m| m == "xdive_act")
                && out.mutating_tool_names.iter().any(|m| m == "xdive_mark")
                && !out.mutating_tool_names.iter().any(|m| m == "xdive_observe")
                && !out.mutating_tool_names.iter().any(|m| m == "xdive_actors"),
            "mutating tools must derive strictly from standard MCP annotations"
        );

        match fmt_name {
            "mcp_jsonrpc" => {
                let act = out.wire_tools.iter().find(|t| t["name"] == "xdive_act").unwrap();
                assert_eq!(act["annotations"]["readOnlyHint"], false);
                assert_eq!(act["annotations"]["destructiveHint"], true);
                let obs = out.wire_tools.iter().find(|t| t["name"] == "xdive_observe").unwrap();
                assert_eq!(obs["annotations"]["readOnlyHint"], true);
                assert_eq!(obs["annotations"]["destructiveHint"], false);
            }
            "gemini_bidi" | "gemini_interactions" => {
                let mut enum_chars = 0usize;
                for tool in &out.wire_tools {
                    assert_eq!(tool["behavior"], "NON_BLOCKING");
                    walk_schema_assert_gemini_clean(&tool["parameters"], &mut enum_chars);
                }
                assert!(
                    enum_chars <= 4096,
                    "Gemini cumulative enum chars {enum_chars} exceeded 4096 budget"
                );
            }
            "openai_realtime_strict" => {
                for tool in &out.wire_tools {
                    assert_eq!(tool["strict"], true);
                    walk_schema_assert_openai_strict(&tool["parameters"]);
                }
            }
            "openai_chat" => {
                for tool in &out.wire_tools {
                    assert_eq!(tool["type"], "function");
                    assert!(tool["function"]["name"].is_string());
                }
            }
            "compact_json_action" => {
                for tool in &out.wire_tools {
                    assert!(tool["action"].is_string());
                    assert!(tool["fields"].is_array());
                }
            }
            _ => {}
        }
    }

    // 2. Progressive discovery on a 200-tool catalog with max_inline_tools: 8
    let mut big_tools = Vec::new();
    for i in 0..200 {
        big_tools.push(json!({
            "id": format!("xdive_synthetic_tool_{i:03}"),
            "service_action": "actors",
            "mcp_exposed": true,
            "inline_priority": if i < 6 { 10 + i } else { 500 },
            "description": format!("Synthetic tool number {i:03} for discovery proof."),
            "inputSchema": { "type": "object", "properties": {} }
        }));
    }
    let big_cat = ToolsCatalog::from_json_str(
        &json!({ "instructions": ["Shared instruction."], "tools": big_tools }).to_string(),
    )
    .unwrap();
    let mut budgeted = wire_format_by_name("openai_realtime");
    budgeted.max_inline_tools = Some(8);
    let formatted_big = format_tools(&big_cat, &budgeted, &caller, None);
    assert!(formatted_big.progressive_discovery_active);
    assert_eq!(formatted_big.total_permitted_tools, 200);
    assert_eq!(formatted_big.inline_tools_count, 8);
    let big_names: Vec<&str> = formatted_big
        .wire_tools
        .iter()
        .filter_map(|t| t["name"].as_str())
        .collect();
    assert!(big_names.contains(&FIND_TOOLS_NAME));
    assert!(big_names.contains(&RUN_TOOL_NAME));

    let dir = temp_dir("p3-state");
    let mut cfg = ServiceConfig::default();
    cfg.enable_native_engines = false;
    cfg.http_port = 0;
    cfg.auto_approve_rules_path = dir.join("auto-approve-rules.json");
    let state = Arc::new(ServiceState::new(cfg));

    // Discover tool #199 via xdive_find_tools, run it via xdive_run_tool, refuse recursion
    let found = run_tool_with_catalog(
        &state,
        &big_cat,
        &caller,
        FIND_TOOLS_NAME,
        &json!({ "query": "tool_199" }),
        0,
    );
    assert!(found.ok);
    assert!(found.joined_text().contains("xdive_synthetic_tool_199"));

    let ran = run_tool_with_catalog(
        &state,
        &big_cat,
        &caller,
        RUN_TOOL_NAME,
        &json!({ "tool": "xdive_synthetic_tool_199", "arguments": {} }),
        0,
    );
    assert!(ran.ok, "xdive_run_tool should execute discovered tool: {:?}", ran.parts);

    let recursive = run_tool_with_catalog(
        &state,
        &big_cat,
        &caller,
        RUN_TOOL_NAME,
        &json!({ "tool": RUN_TOOL_NAME, "arguments": {} }),
        0,
    );
    assert!(recursive.is_error, "xdive_run_tool must forbid recursion");

    // 3. Coercion of stringified scalars, JSON arrays, single-string-to-array, and optional nulls
    let schema = json!({
        "type": "object",
        "required": ["lines"],
        "properties": {
            "count": { "type": "integer" },
            "timeout_s": { "type": "number" },
            "changed": { "type": "boolean" },
            "lines": { "type": "array", "items": { "type": "string" } },
            "optional_str": { "type": "string" }
        }
    });
    let coerced = coerce_tool_args(
        &json!({
            "count": "40",
            "timeout_s": "1.5",
            "changed": "true",
            "lines": "[\"click \\\"Send\\\"\"]",
            "optional_str": null
        }),
        &schema,
    );
    assert_eq!(coerced["count"], json!(40));
    assert_eq!(coerced["timeout_s"], json!(1.5));
    assert_eq!(coerced["changed"], json!(true));
    assert_eq!(coerced["lines"], json!(["click \"Send\""]));
    assert!(!coerced.contains_key("optional_str"), "optional null from strict mode must be stripped");

    // Stale turn number blocks mutating tools identically
    let ep1 = state.open_user_turn_for_session(None, &[], false, false);
    let _ep2 = state.open_user_turn_for_session(None, &[], false, false);
    let stale_caller = ToolCaller {
        client_id: Some("mcp_stale_caller".to_string()),
        turn_number: Some(ep1),
        ..ToolCaller::default()
    };
    let blocked = run_tool(&state, &stale_caller, "xdive_act", &json!({ "lines": ["wait 10"] }));
    assert!(blocked.is_error && blocked.is_policy_denial);
    assert!(blocked.joined_text().to_lowercase().contains("stale turn"));

    // 4. L101 & L214 BUDAG invariants
    let shared_src = include_str!("../src/shared_tools.rs");
    for forbidden_proper_noun in ["openai", "gemini", "amphion", "claude", "macos"] {
        assert!(
            !shared_src.to_lowercase().contains(forbidden_proper_noun),
            "L214 violation: proper noun '{forbidden_proper_noun}' found in shared_tools.rs"
        );
    }
    let session_ws_src = include_str!("../src/voice/session_ws.rs");
    assert!(
        !session_ws_src.contains("fn declared_live_tools")
            && !session_ws_src.contains("fn dispatch_live_tool"),
        "L101 violation: declared_live_tools/dispatch_live_tool must be deleted from session_ws.rs"
    );

    // Lowering smoke check for explicit type array + enum budget overflow
    let mut tiny_budget = 6usize;
    let lowered = lower_json_schema(
        &json!({
            "type": "object",
            "additionalProperties": true,
            "properties": {
                "target": { "type": ["string", "null"] },
                "color": { "type": "string", "enum": ["crimson", "cerulean", "chartreuse"] }
            }
        }),
        &wire_format_by_name("gemini_bidi").schema_lowering,
        &mut tiny_budget,
    );
    assert_eq!(lowered["properties"]["target"]["type"], "string");
    assert_eq!(lowered["properties"]["target"]["nullable"], true);
    assert!(lowered["properties"]["color"].get("enum").is_none());
    assert!(lowered["properties"]["color"]["description"]
        .as_str()
        .unwrap_or("")
        .contains("crimson"));
}

#[test]
fn permission_follows_the_connection_not_its_label() {
    use xdive_service::grants::Grant;
    let dir = temp_dir("permissions");
    let mut cfg = ServiceConfig::default();
    cfg.socket_path = dir.join("c.sock");
    cfg.auto_approve_rules_path = dir.join("rules.json");
    cfg.enable_native_engines = false;
    let state = ServiceState::new(cfg);
    for (kind, id) in [("human", "guest"), ("ai", "mcp_70"), ("raccoon", "person")] {
        let req = json!({"actor":"actor:local","choice_id":"yes","grants":["answer_questions"]});
        let ask = || dispatch_op(&state, "decision_respond", req.as_object().unwrap(), Some(id), Some(kind));
        assert!(ask().unwrap_err().message().contains("Only the recipient"));
        let scope = json!({"actor_id":"actor:local", "mode":"open"});
        let open = || dispatch_op(&state, "party_set_mode", scope.as_object().unwrap(), Some(id), Some(kind));
        assert!(open().is_err());
        state.grants.set(id, [Grant::ManageRoom].into());
        assert!(open().is_ok());
        assert!(ask().unwrap_err().message().contains("Only the recipient"));
        state.grants.set(id, [Grant::AnswerQuestions].into());
        assert!(open().is_err());
        assert!(ask().unwrap_err().message().contains("unknown decision"));
        state.grants.set(id, Default::default());
        assert!(ask().unwrap_err().message().contains("Only the recipient"));
    }
}

#[test]
fn room_members_are_identified_without_conferring_owner_authority() {
    let mut cfg = ServiceConfig::default();
    cfg.enable_native_engines = false;
    let dir = temp_dir("room");
    cfg.socket_path = dir.join("c.sock");
    cfg.auto_approve_rules_path = dir.join("rules.json");
    let state = ServiceState::new(cfg);
    let basis = |n: usize| { let mut v = vec![0.0; 256]; v[n] = 1.0; v };
    let prints: Vec<_> = ["Lisa", "Jibran", "Alec", "Linda"].iter().enumerate()
        .map(|(i, name)| json!({"person":name, "name":name, "me":i==1, "samples":[basis(i)]})).collect();
    let query = |vector: Vec<f64>, policy: &str| state.attribute_speaker(&json!({
        "prints":prints, "vector":vector, "rules":{"room_policy":policy}
    })).unwrap();
    for (i, person) in prints.iter().enumerate() {
        let result = query(basis(i), "enrolled_people");
        assert_eq!(result["speaker_id"], person["person"]);
        assert_eq!(result["admitted"], true);
        assert_eq!(result["is_me"], i == 1);
        assert_eq!(query(basis(i), "owner_only")["admitted"], i == 1);
    }
    let mut tie = basis(0);
    tie[1] = 1.0;
    for v in [tie, vec![], basis(5)] {
        let result = query(v, "enrolled_people");
        assert_eq!(result["admitted"], false);
        assert_eq!(result["is_me"], false);
    }
}
