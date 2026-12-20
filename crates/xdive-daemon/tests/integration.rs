//! End-to-end integration tests for `xdive-daemon` over real temp Unix domain sockets
//! and loopback HTTP ports.

use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::thread;
use std::time::{Duration, Instant};
use xdive_daemon::state::DaemonConfig;
use xdive_daemon::DaemonHandle;

static TEMP_SEQ: AtomicU64 = AtomicU64::new(1);

struct TempHarness {
    dir: PathBuf,
    daemon: DaemonHandle,
}

impl TempHarness {
    fn start(enable_native_engines: bool) -> Self {
        let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "xdive-daemon-test-{}-{seq}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp test dir");

        let config = DaemonConfig {
            socket_path: dir.join("control.sock"),
            http_host: "127.0.0.1".to_string(),
            http_port: 0, // OS-assigned ephemeral loopback port
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines,
            ..DaemonConfig::default()
        };
        let daemon = DaemonHandle::start(config).expect("start xdive-daemon");
        Self { dir, daemon }
    }

    fn sock(&self) -> &Path {
        self.daemon.socket_path()
    }

    fn http_port(&self) -> u16 {
        self.daemon.http_port()
    }

    fn rules_path(&self) -> PathBuf {
        self.dir.join("auto-approve-rules.json")
    }
}

impl Drop for TempHarness {
    fn drop(&mut self) {
        self.daemon.stop();
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn send_socket(path: &Path, req: &Value) -> Value {
    let mut stream = UnixStream::connect(path).expect("connect unix socket");
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .expect("set read timeout");
    let mut line = serde_json::to_vec(req).expect("serialize req");
    line.push(b'\n');
    stream.write_all(&line).expect("write req");
    stream.flush().expect("flush req");

    let mut reader = BufReader::new(stream);
    let mut resp_line = String::new();
    reader.read_line(&mut resp_line).expect("read resp line");
    serde_json::from_str(&resp_line).expect("parse resp json")
}

fn http_request(port: u16, method: &str, path: &str, body: Option<&Value>) -> (u16, Value) {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).expect("connect http");
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .expect("set http read timeout");
    let body_bytes = body
        .map(|v| serde_json::to_vec(v).expect("serialize http body"))
        .unwrap_or_default();
    let req = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body_bytes.len()
    );
    stream.write_all(req.as_bytes()).expect("write http header");
    if !body_bytes.is_empty() {
        stream.write_all(&body_bytes).expect("write http body");
    }
    stream.flush().expect("flush http");

    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).expect("read http response");
    let text = String::from_utf8_lossy(&raw);
    let (head, body_str) = text
        .split_once("\r\n\r\n")
        .expect("http response header/body split");
    let status_code: u16 = head
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse().ok())
        .expect("parse http status code");
    let json_val: Value = serde_json::from_str(body_str).expect("parse http json body");
    (status_code, json_val)
}

#[test]
fn status_hello_and_http_health() {
    let h = TempHarness::start(true);

    let r_status = send_socket(h.sock(), &json!({"op": "status"}));
    assert_eq!(r_status["value"]["ok"], true);
    assert_eq!(r_status["value"]["daemon"], "xdive-daemon");
    assert_eq!(r_status["value"]["http_port"], h.http_port());
    assert!(r_status["value"]["native_engines"]["wake_hearing_engine"].is_boolean());
    assert_eq!(r_status["value"]["native_engines"]["turn_router"], true);
    assert_eq!(r_status["value"]["native_engines"]["placed_items_engine"], true);
    assert_eq!(r_status["value"]["native_engines"]["action_gate"], true);
    assert!(r_status["value"]["native_engines"]["action_gate_path"]
        .as_str()
        .unwrap_or("")
        .contains("libaction_gate"));

    let r_hello = send_socket(h.sock(), &json!({"op": "hello"}));
    assert_eq!(r_hello["value"]["ok"], true);
    assert_eq!(r_hello["value"]["daemon"], "xdive-daemon");

    let (code, health) = http_request(h.http_port(), "GET", "/health", None);
    assert_eq!(code, 200);
    assert_eq!(health["ok"], true);
    assert_eq!(health["status"], "healthy");
    assert_eq!(health["http_port"], h.http_port());
}

#[test]
fn present_whoami_and_actors_lifecycle() {
    let h = TempHarness::start(true);

    // Hold a real `present` connection open
    let mut present_stream = UnixStream::connect(h.sock()).expect("connect present");
    present_stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let msg = json!({
        "op": "present",
        "client": "cli-alpha",
        "kind": "claude-code",
        "name": "Alpha",
        "provider": "anthropic",
        "working_on": "Rust Wave 2D",
        "where": {"session_id": "sess-alpha-1"}
    });
    let mut bytes = serde_json::to_vec(&msg).unwrap();
    bytes.push(b'\n');
    present_stream.write_all(&bytes).unwrap();
    present_stream.flush().unwrap();

    let mut reader = BufReader::new(present_stream.try_clone().unwrap());
    let mut ack = String::new();
    reader.read_line(&mut ack).unwrap();
    let ack_val: Value = serde_json::from_str(&ack).unwrap();
    assert_eq!(ack_val["value"], "present");

    // Verify whoami resolves the named listener
    let who = send_socket(h.sock(), &json!({"op": "whoami", "client": "cli-alpha"}));
    assert_eq!(who["value"]["id"], "cli-alpha#alpha");
    assert_eq!(who["value"]["name"], "Alpha");
    assert_eq!(who["value"]["provider"], "anthropic");
    assert_eq!(who["value"]["working_on"], "Rust Wave 2D");

    // Verify actors list includes Alpha as connected / on_call
    let actors = send_socket(h.sock(), &json!({"op": "actors"}));
    assert_eq!(actors["value"]["ok"], true);
    let arr = actors["value"]["actors"].as_array().unwrap();
    assert!(arr.iter().any(|a| a["id"] == "cli-alpha#alpha" && a["on_call"] == true));
    assert!(actors["value"]["on_call_count"].as_u64().unwrap() >= 1);

    let status_live = send_socket(h.sock(), &json!({"op": "status"}));
    assert_eq!(status_live["value"]["present_connections"], 1);

    // Close the present connection and verify cleanup drops present_connections to 0
    drop(reader);
    drop(present_stream);
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let st = send_socket(h.sock(), &json!({"op": "status"}));
        if st["value"]["present_connections"] == 0 {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "present_connections did not drop to 0 after disconnect"
        );
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn worker_busy_idle_and_wake_status_native_and_fallback() {
    for enable_native in [true, false] {
        let h = TempHarness::start(enable_native);

        let r_busy = send_socket(
            h.sock(),
            &json!({"op": "worker_busy", "chat": "worker-chat-42", "busy": true}),
        );
        assert_eq!(r_busy["value"]["ok"], true);
        assert_eq!(r_busy["value"]["mailbox"]["chat"], "worker-chat-42");
        assert_eq!(r_busy["value"]["mailbox"]["in_flight"], true);

        let r_status_one = send_socket(
            h.sock(),
            &json!({"op": "wake_status", "chat": "worker-chat-42"}),
        );
        assert_eq!(r_status_one["value"]["ok"], true);
        assert_eq!(r_status_one["value"]["mailbox"]["in_flight"], true);

        let r_status_all = send_socket(h.sock(), &json!({"op": "wake_status"}));
        assert_eq!(r_status_all["value"]["ok"], true);
        assert_eq!(
            r_status_all["value"]["mailbox"]["worker-chat-42"]["in_flight"],
            true
        );

        let r_idle = send_socket(
            h.sock(),
            &json!({"op": "worker_idle", "chat": "worker-chat-42"}),
        );
        assert_eq!(r_idle["value"]["ok"], true);
        assert_eq!(r_idle["value"]["mailbox"]["in_flight"], false);

        let r_after = send_socket(
            h.sock(),
            &json!({"op": "wake_status", "chat": "worker-chat-42"}),
        );
        assert_eq!(r_after["value"]["mailbox"]["in_flight"], false);
    }
}

#[test]
fn put_list_and_clear_placed_items() {
    for enable_native in [true, false] {
        let h = TempHarness::start(enable_native);

        let p1 = send_socket(
            h.sock(),
            &json!({
                "op": "put",
                "item_id": "card-1",
                "space": "screen",
                "item_kind": "card",
                "made_by": "actor:worker-3",
                "layer": "overlay",
                "text": "Hello from native Rust daemon"
            }),
        );
        assert_eq!(p1["value"]["count"], 1);
        assert_eq!(p1["value"]["placed"]["item_id"], "card-1");
        assert_eq!(p1["value"]["placed"]["payload"]["text"], "Hello from native Rust daemon");

        let p2 = send_socket(
            h.sock(),
            &json!({
                "op": "put",
                "item_id": "badge-2",
                "space": "window:Dia",
                "item_kind": "badge",
                "made_by": "actor:worker-4",
                "persistence": "ephemeral",
                "payload": {"label": "LIVE"}
            }),
        );
        assert_eq!(p2["value"]["count"], 2);

        // Invalid space must be refused cleanly
        let bad = send_socket(
            h.sock(),
            &json!({"op": "put", "space": "mars:orbit", "item_kind": "card", "made_by": "actor:x"}),
        );
        assert!(bad["error"].as_str().unwrap().contains("space must be"));

        // Filter by space
        let list_win = send_socket(
            h.sock(),
            &json!({"op": "list_placed", "space": "window:Dia"}),
        );
        assert_eq!(list_win["value"]["items"].as_array().unwrap().len(), 1);
        assert_eq!(list_win["value"]["items"][0]["item_id"], "badge-2");

        // Partial clear by item_id
        let clr1 = send_socket(
            h.sock(),
            &json!({"op": "clear_placed", "item_id": "card-1"}),
        );
        assert_eq!(clr1["value"]["removed"], 1);
        assert_eq!(clr1["value"]["count"], 1);

        // Full clear
        let clr_all = send_socket(h.sock(), &json!({"op": "clear_placed"}));
        assert_eq!(clr_all["value"]["removed"], 1);
        assert_eq!(clr_all["value"]["count"], 0);
    }
}

#[test]
fn decisions_and_idempotent_always_auto_run_rules_socket_and_http() {
    let h = TempHarness::start(true);

    // Create a decision via HTTP POST /api/decisions
    let (code, created) = http_request(
        h.http_port(),
        "POST",
        "/api/decisions",
        Some(&json!({
            "decision_id": "dec-auto-1",
            "title": "Run cargo test after edit",
            "summary": "Automatically run cargo test when src/ changes",
            "made_by": "actor:proactive",
            "worker_id": "worker-rust",
            "rule_pattern": "cargo test in xdive-daemon",
            "tool": "shell-runner",
            "action_kind": "run_tests"
        })),
    );
    assert_eq!(code, 200);
    assert_eq!(created["ok"], true);
    assert_eq!(created["decision"]["decision_id"], "dec-auto-1");

    // List decisions over Unix socket
    let listed = send_socket(h.sock(), &json!({"op": "decisions_list"}));
    assert_eq!(listed["value"]["ok"], true);
    assert_eq!(listed["value"]["decisions"].as_array().unwrap().len(), 1);

    // Respond via Unix socket with `always_auto_run`
    let resp1 = send_socket(
        h.sock(),
        &json!({
            "op": "decision_respond",
            "decision_id": "dec-auto-1",
            "choice_id": "always_auto_run",
            "modality": "voice",
            "actor": "actor:brian"
        }),
    );
    assert_eq!(resp1["value"]["ok"], true);
    assert_eq!(resp1["value"]["status"], "approved");
    assert_eq!(resp1["value"]["choice_kind"], "always_auto_run");
    let rule_id = resp1["value"]["auto_rule"]["rule_id"]
        .as_str()
        .expect("rule_id string")
        .to_string();
    assert!(rule_id.starts_with("rule:"));
    assert_eq!(rule_id.len(), 5 + 12);

    // Verify file written to `--auto-approve-rules` path
    let raw_file = fs::read_to_string(h.rules_path()).expect("read auto-approve-rules.json");
    let file_json: Value = serde_json::from_str(&raw_file).expect("parse rules file");
    assert_eq!(file_json["version"], 1);
    assert_eq!(file_json["rules"].as_array().unwrap().len(), 1);
    assert_eq!(file_json["rules"][0]["rule_id"], rule_id);
    assert_eq!(file_json["rules"][0]["approved_by"], "actor:brian");

    // Respond AGAIN via HTTP POST /api/decisions/respond -> must be IDEMPOTENT (still 1 rule!)
    let (code2, resp2) = http_request(
        h.http_port(),
        "POST",
        "/api/decisions/respond",
        Some(&json!({
            "decision_id": "dec-auto-1",
            "choice_id": "always_auto_run",
            "modality": "click",
            "actor": "actor:brian"
        })),
    );
    assert_eq!(code2, 200);
    assert_eq!(resp2["ok"], true);
    assert_eq!(resp2["auto_rule"]["rule_id"], rule_id);

    // Verify GET /api/auto-approve-rules & GET /api/decisions & GET /api/state
    let (c_rules, rules_resp) = http_request(h.http_port(), "GET", "/api/auto-approve-rules", None);
    assert_eq!(c_rules, 200);
    assert_eq!(rules_resp["ok"], true);
    assert_eq!(rules_resp["rules"].as_array().unwrap().len(), 1);
    assert_eq!(rules_resp["rules"][0]["rule_id"], rule_id);

    let (c_dec, dec_resp) = http_request(h.http_port(), "GET", "/api/decisions", None);
    assert_eq!(c_dec, 200);
    assert_eq!(dec_resp["decisions"].as_array().unwrap().len(), 1);
    assert_eq!(dec_resp["decisions"][0]["status"], "approved");

    let (c_st, st_resp) = http_request(h.http_port(), "GET", "/api/state", None);
    assert_eq!(c_st, 200);
    assert_eq!(st_resp["ok"], true);
    assert_eq!(st_resp["auto_approve_rules"].as_array().unwrap().len(), 1);

    // Verify Decide-Once policy evaluation via canonical `libaction_gate.dylib` (Unix socket & HTTP)
    let eval_sock = send_socket(
        h.sock(),
        &json!({
            "op": "policy_evaluate",
            "action": {
                "tool": "shell-runner",
                "action_kind": "run_tests",
                "pattern": "cargo test in xdive-daemon",
                "modality": "voice"
            }
        }),
    );
    assert_eq!(eval_sock["value"]["ok"], true);
    assert_eq!(eval_sock["value"]["auto_execute"], true);
    assert_eq!(eval_sock["value"]["verdict"], "auto_execute");
    assert_eq!(eval_sock["value"]["rule_id"], rule_id);

    let (c_eval, eval_http) = http_request(
        h.http_port(),
        "POST",
        "/api/policy/evaluate",
        Some(&json!({
            "action": {
                "tool": "shell-runner",
                "action_kind": "run_tests",
                "pattern": "rm -rf /",
            }
        })),
    );
    assert_eq!(c_eval, 200);
    assert_eq!(eval_http["ok"], true);
    assert_eq!(eval_http["auto_execute"], false);
    assert_eq!(eval_http["verdict"], "needs_person");

    // Unknown decision returns 404 over HTTP
    let (c_404, err_404) = http_request(
        h.http_port(),
        "POST",
        "/api/decisions/respond",
        Some(&json!({"decision_id": "does-not-exist", "choice_id": "approve"})),
    );
    assert_eq!(c_404, 404);
    assert_eq!(err_404["ok"], false);

    // Put a decision card via Unix socket `put` (kind=decision) and respond with jump_to_worker & dismiss
    let put_dec = send_socket(
        h.sock(),
        &json!({
            "op": "put",
            "item_id": "decision:sock-2",
            "space": "screen",
            "item_kind": "decision",
            "made_by": "actor:worker-2",
            "title": "Jump test",
            "worker_id": "worker-2"
        }),
    );
    assert_eq!(put_dec["value"]["placed"]["item_id"], "decision:sock-2");

    let jump = send_socket(
        h.sock(),
        &json!({
            "op": "decision_respond",
            "decision_id": "decision:sock-2",
            "choice_id": "jump_to_worker",
            "modality": "gesture",
            "actor": "actor:brian"
        }),
    );
    assert_eq!(jump["value"]["status"], "jumped");
    assert_eq!(jump["value"]["worker_jump"]["worker_id"], "worker-2");

    let dismiss = send_socket(
        h.sock(),
        &json!({
            "op": "decision_respond",
            "decision_id": "decision:sock-2",
            "choice_id": "dismiss",
            "modality": "keyboard",
            "actor": "actor:brian"
        }),
    );
    assert_eq!(dismiss["value"]["status"], "dismissed");
}

#[test]
fn token_auth_enforced_when_configured() {
    let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "xdive-daemon-auth-{}-{seq}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();

    let mut daemon = DaemonHandle::start(DaemonConfig {
        socket_path: dir.join("auth.sock"),
        http_host: "127.0.0.1".to_string(),
        http_port: 0,
        auto_approve_rules_path: dir.join("rules.json"),
        token: Some("top-secret-token".to_string()),
        ..DaemonConfig::default()
    })
    .unwrap();

    let unauth = send_socket(daemon.socket_path(), &json!({"op": "status"}));
    assert_eq!(unauth["error"], "unauthorized");

    let wrong = send_socket(
        daemon.socket_path(),
        &json!({"op": "status", "token": "wrong"}),
    );
    assert_eq!(wrong["error"], "unauthorized");

    let ok = send_socket(
        daemon.socket_path(),
        &json!({"op": "status", "token": "top-secret-token"}),
    );
    assert_eq!(ok["value"]["ok"], true);

    daemon.stop();
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn concurrent_50_client_stress_and_latency_measurement() {
    let h = TempHarness::start(true);
    let sock_path = h.sock().to_path_buf();
    let http_port = h.http_port();

    // Warm up socket path
    let _ = send_socket(&sock_path, &json!({"op": "status"}));

    // Spawn 50 concurrent clients performing mixed socket + HTTP operations
    let mut handles = Vec::with_capacity(50);
    for i in 0..50usize {
        let sp = sock_path.clone();
        handles.push(thread::spawn(move || {
            let mut lats_us = Vec::with_capacity(4);

            let t0 = Instant::now();
            let s = send_socket(&sp, &json!({"op": "status", "client": format!("stress-{i}")}));
            lats_us.push(t0.elapsed().as_micros() as u64);
            assert_eq!(s["value"]["ok"], true);

            let t1 = Instant::now();
            let b = send_socket(
                &sp,
                &json!({"op": "worker_busy", "chat": format!("stress-chat-{i}"), "busy": true}),
            );
            lats_us.push(t1.elapsed().as_micros() as u64);
            assert_eq!(b["value"]["ok"], true);
            assert_eq!(b["value"]["mailbox"]["in_flight"], true);

            let t2 = Instant::now();
            let p = send_socket(
                &sp,
                &json!({
                    "op": "put",
                    "item_id": format!("stress-item-{i}"),
                    "space": "screen",
                    "item_kind": "card",
                    "made_by": format!("stress-{i}"),
                    "text": format!("payload-{i}")
                }),
            );
            lats_us.push(t2.elapsed().as_micros() as u64);
            assert_eq!(p["value"]["placed"]["item_id"], format!("stress-item-{i}"));

            let t3 = Instant::now();
            let id = send_socket(
                &sp,
                &json!({"op": "worker_idle", "chat": format!("stress-chat-{i}")}),
            );
            lats_us.push(t3.elapsed().as_micros() as u64);
            assert_eq!(id["value"]["ok"], true);
            assert_eq!(id["value"]["mailbox"]["in_flight"], false);

            // Every 5th client also checks HTTP /health concurrently
            if i % 5 == 0 {
                let (code, body) = http_request(http_port, "GET", "/health", None);
                assert_eq!(code, 200);
                assert_eq!(body["ok"], true);
            }

            lats_us
        }));
    }

    let mut all_lats = Vec::with_capacity(200);
    for handle in handles {
        all_lats.extend(handle.join().expect("stress client thread succeeded"));
    }
    all_lats.sort_unstable();
    let p50 = all_lats[all_lats.len() / 2];
    let p95 = all_lats[(all_lats.len() * 95) / 100];

    // Verify all 50 items landed cleanly with zero race loss
    let listed = send_socket(&sock_path, &json!({"op": "list_placed", "space": "screen"}));
    assert_eq!(listed["value"]["items"].as_array().unwrap().len(), 50);

    // Measure sequential single-client steady-state Unix socket round-trip p50/p95
    let mut seq_lats = Vec::with_capacity(100);
    for _ in 0..100 {
        let t = Instant::now();
        let r = send_socket(&sock_path, &json!({"op": "status"}));
        seq_lats.push(t.elapsed().as_micros() as u64);
        assert_eq!(r["value"]["ok"], true);
    }
    seq_lats.sort_unstable();
    let seq_p50 = seq_lats[50];
    let seq_p95 = seq_lats[95];
    println!(
        "xdive-daemon latency: seq p50={seq_p50}us p95={seq_p95}us | 50-client stress p50={p50}us p95={p95}us"
    );
}

#[test]
fn all_four_native_engines_load_and_space_layer_ffi_executes() {
    let env = TempHarness::start(true);
    let (code, health) = http_request(env.http_port(), "GET", "/health", None);
    assert_eq!(code, 200);
    let ne = &health["native_engines"];
    assert_eq!(ne["action_gate"], true, "action_gate should be true: {ne}");
    assert_eq!(ne["turn_router"], true, "turn_router should be true: {ne}");
    assert_eq!(
        ne["placed_items_engine"], true,
        "placed_items_engine should be true: {ne}"
    );
    assert_eq!(
        ne["wake_hearing_engine"], true,
        "wake_hearing_engine should be true: {ne}"
    );
    assert_eq!(
        ne["space_layer_engine"], true,
        "space_layer_engine should be true: {ne}"
    );

    // Live FFI call into libspace_layer_engine.dylib over HTTP
    let (fcode, fbody) = http_request(
        env.http_port(),
        "POST",
        "/v1/space-layers/filter",
        Some(&json!({
            "items": [
                {"item_id": "1", "space_id": "s1", "layer_id": "l1", "actor_id": "alice", "made_by": "alice", "kind": "cursor", "hidden": false, "deleted": false, "expires_at": null},
                {"item_id": "2", "space_id": "s1", "layer_id": "l2", "actor_id": "ai:1", "made_by": "ai:1", "kind": "card", "hidden": false, "deleted": false, "expires_at": 200.0}
            ],
            "actor_ids": ["ai:1"],
            "space_ids": ["s1"],
            "include_hidden": false,
            "include_expired": false,
            "include_deleted": false,
            "now": 100.0
        })),
    );
    assert_eq!(fcode, 200, "space-layers/filter failed: {fbody}");
    assert_eq!(fbody["kept_indices"], json!([1]));
}

#[test]
fn screen_layer_hot_path_layers_links_comments_speech_captions_lead_diff_and_sse() {
    let env = TempHarness::start(false);
    let port = env.http_port();

    // 1. Layers CRUD
    let (c, l_create) = http_request(
        port,
        "POST",
        "/api/layers",
        Some(&json!({"name": "Review Notes", "made_by": "actor:brian"})),
    );
    assert_eq!(c, 200);
    assert_eq!(l_create["activeLayerPath"], "/workspace/review-notes");
    assert_eq!(l_create["layers"].as_array().unwrap().len(), 2);

    let (c, l_toggle) = http_request(
        port,
        "PATCH",
        "/api/layers",
        Some(&json!({"action": "toggle", "path": "/workspace/review-notes"})),
    );
    assert_eq!(c, 200);
    let rev = l_toggle["layers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|l| l["path"] == "/workspace/review-notes")
        .unwrap();
    assert_eq!(rev["visible"], false);

    // 2. Links CRUD
    let (c, lnk) = http_request(
        port,
        "POST",
        "/api/links",
        Some(&json!({"from_id": "item-1", "to_id": "item-2", "label": "depends on"})),
    );
    assert_eq!(c, 200);
    let link_id = lnk["link"]["id"].as_str().unwrap().to_string();
    let (c, listed_links) = http_request(port, "GET", "/api/links?item_id=item-1", None);
    assert_eq!(c, 200);
    assert_eq!(listed_links["links"].as_array().unwrap().len(), 1);

    let (c, del_lnk) = http_request(port, "DELETE", &format!("/api/links/{link_id}"), None);
    assert_eq!(c, 200);
    assert_eq!(del_lnk["removed"], true);

    // 3. Threaded item comments
    let (c, cm) = http_request(
        port,
        "POST",
        "/api/items/card-99/comments",
        Some(&json!({"text": "Ship it!", "made_by": "actor:brian"})),
    );
    assert_eq!(c, 200);
    assert_eq!(cm["comments"].as_array().unwrap().len(), 1);
    let (c, cm_get) = http_request(port, "GET", "/api/items/card-99/comments", None);
    assert_eq!(c, 200);
    assert_eq!(cm_get["comments"][0]["text"], "Ship it!");

    // 4. Speech Focus
    let (c, sf) = http_request(
        port,
        "POST",
        "/api/speech-focus",
        Some(&json!({"utterance": "Please show the rust daemon benchmarks now", "actor": "actor:brian", "now_ms": 123456})),
    );
    assert_eq!(c, 200);
    assert_eq!(
        sf["speech_focus"]["keywords"],
        json!(["rust", "daemon", "benchmarks"])
    );

    // 5. Room Captions
    let (c, cap) = http_request(
        port,
        "POST",
        "/api/captions",
        Some(&json!({"speaker_id": "actor:brian", "speaker": "Brian", "text": "Hello from native Rust daemon"})),
    );
    assert_eq!(c, 200);
    assert_eq!(cap["item"]["kind"], "voice-line");
    assert_eq!(cap["item"]["layer_path"], "/workspace/captions");

    // 6. Lead Mode
    let (c, lm) = http_request(
        port,
        "POST",
        "/v1/space-layers/lead-mode",
        Some(&json!({"enabled": true, "leader_actor_id": "actor:brian", "x": 320, "y": 480})),
    );
    assert_eq!(c, 200);
    assert_eq!(lm["lead_mode"]["enabled"], true);
    assert_eq!(lm["lead_mode"]["active_focus_target"]["x"], 320.0);

    // 7. Unified Diff Parser
    let (c, dp) = http_request(
        port,
        "POST",
        "/api/flows/pr-diff-parse",
        Some(&json!({"diff": "diff --git a/a.rs b/a.rs\n@@ -1,1 +1,2 @@\n-old\n+new1\n+new2\n"})),
    );
    assert_eq!(c, 200);
    assert_eq!(dp["count"], 1);
    assert_eq!(dp["files"][0]["after"], "new1\nnew2");

    // 8. Live /api/state reflects all new subsystems
    let (c, snap) = http_request(port, "GET", "/api/state", None);
    assert_eq!(c, 200);
    assert_eq!(snap["activeLayerPath"], "/workspace/review-notes");
    assert_eq!(snap["speech_focus"]["updated_at_ms"], 123456);
    assert_eq!(snap["lead_mode"]["enabled"], true);
    assert!(snap["comments_by_item"]["card-99"].as_array().unwrap().len() == 1);

    // 9. SSE stream (/v1/desk/stream) receives initial desk:snapshot + live desk:event
    let mut sse = TcpStream::connect(("127.0.0.1", port)).expect("connect SSE");
    sse.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
    sse.write_all(
        b"GET /v1/desk/stream HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n",
    )
    .unwrap();
    sse.flush().unwrap();

    // Trigger a live desk event from another thread while reading SSE
    let pusher = thread::spawn(move || {
        thread::sleep(Duration::from_millis(80));
        let (sc, _) = http_request(
            port,
            "POST",
            "/v1/desk/events",
            Some(&json!({"actor_id": "coordinator", "text": "live sse ping", "partial": false})),
        );
        assert_eq!(sc, 200);
    });

    let mut collected = String::new();
    let mut buf = [0u8; 4096];
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        match sse.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                collected.push_str(&String::from_utf8_lossy(&buf[..n]));
                if collected.contains("event: desk:snapshot")
                    && collected.contains("live sse ping")
                {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    pusher.join().unwrap();
    assert!(
        collected.contains("text/event-stream"),
        "expected SSE header, got: {collected}"
    );
    assert!(
        collected.contains("event: desk:snapshot"),
        "expected initial snapshot frame, got: {collected}"
    );
    assert!(
        collected.contains("live sse ping"),
        "expected live desk:event frame, got: {collected}"
    );
}

#[test]
fn harness_attach_profiles_and_app_status_native_socket_http_and_ffi() {
    use std::ffi::{CStr, CString};
    use std::os::unix::fs::PermissionsExt;

    let env = TempHarness::start(false);
    let port = env.http_port();
    let sock = env.daemon.socket_path().to_path_buf();

    // 1. Invite chat line via HTTP and Unix control socket
    let (code, inv_http) = http_request(port, "GET", "/v1/invite-chat-line?port=8766", None);
    assert_eq!(code, 200);
    assert_eq!(inv_http["ok"], true);
    assert_eq!(inv_http["port"], 8766);
    assert_eq!(inv_http["socket_path"], "~/.xdive/control-8766.sock");

    let inv_sock = send_socket(&sock, &json!({"op": "invite_chat_line", "port": 8765}));
    assert_eq!(inv_sock["value"]["ok"], true);
    assert!(inv_sock["value"]["line"]
        .as_str()
        .unwrap()
        .contains("op \"present\""));

    // 2. Attach all harnesses & list installed harnesses via HTTP + socket
    let home = env.dir.join("fake_home");
    fs::create_dir_all(home.join(".cursor")).unwrap();
    fs::write(home.join(".cursor/mcp.json"), r#"{"mcpServers": {}}"#).unwrap();
    let apps = env.dir.join("Applications");
    fs::create_dir_all(apps.join("Cursor.app")).unwrap();
    fs::create_dir_all(apps.join("Terminal.app")).unwrap();
    let fake_py = env.dir.join("python3");
    fs::write(&fake_py, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&fake_py, fs::Permissions::from_mode(0o755)).unwrap();

    let catalog = env.dir.join("agent-harnesses.json");
    fs::write(
        &catalog,
        serde_json::to_string(&json!({
            "terminal_apps": [
                {"id": "terminal", "name": "Terminal", "app_bundles": ["Terminal.app"]}
            ],
            "harnesses": [
                {
                    "id": "cursor",
                    "name": "Cursor",
                    "provider": "cursor",
                    "category": "ide",
                    "app_bundles": ["Cursor.app"],
                    "accepts_workspace_arg": true,
                    "mcp_config": {
                        "config_path": ".cursor/mcp.json",
                        "detect_dirs": [".cursor"],
                        "format": "json",
                        "servers_key": "mcpServers",
                        "entry_style": "standard",
                        "auto_attach": true
                    }
                }
            ]
        }))
        .unwrap(),
    )
    .unwrap();

    let (acode, att_http) = http_request(
        port,
        "POST",
        "/v1/harnesses/attach-all",
        Some(&json!({
            "home": home.to_string_lossy(),
            "bundled_python": fake_py.to_string_lossy(),
            "catalog_path": catalog.to_string_lossy(),
        })),
    );
    assert_eq!(acode, 200, "attach-all failed: {att_http}");
    assert_eq!(att_http["attached"], json!(["cursor"]));

    // Idempotent second call over Unix socket
    let att_sock = send_socket(
        &sock,
        &json!({
            "op": "attach_all_harnesses",
            "home": home.to_string_lossy(),
            "bundled_python": fake_py.to_string_lossy(),
            "catalog_path": catalog.to_string_lossy(),
        }),
    );
    assert_eq!(att_sock["value"]["already_attached"], json!(["cursor"]));

    // Installed harnesses & actor_open_in (dry_run) over Unix socket
    let inst_sock = send_socket(
        &sock,
        &json!({
            "op": "installed_harnesses",
            "apps_dirs": [apps.to_string_lossy()],
            "path_env": "",
            "home": home.to_string_lossy(),
            "catalog_path": catalog.to_string_lossy(),
            "actor": {"id": "present:cursor", "provider": "cursor", "harness_id": "cursor", "cwd": env.dir.to_string_lossy()}
        }),
    );
    assert_eq!(inst_sock["value"]["ok"], true);
    assert_eq!(inst_sock["value"]["harnesses"][0]["id"], "cursor");
    assert_eq!(inst_sock["value"]["harnesses"][0]["is_host"], true);

    let open_sock = send_socket(
        &sock,
        &json!({
            "op": "actor_open_in",
            "actor": {"id": "present:cursor", "name": "Cursor", "provider": "cursor", "cwd": env.dir.to_string_lossy()},
            "harness_id": "cursor",
            "apps_dirs": [apps.to_string_lossy()],
            "path_env": "",
            "home": home.to_string_lossy(),
            "catalog_path": catalog.to_string_lossy(),
            "dry_run": true,
        }),
    );
    assert_eq!(open_sock["value"]["ok"], true);
    assert_eq!(open_sock["value"]["launch_kind"], "app");

    // 3. App status check via HTTP & socket
    let status_file = home.join("Library/Application Support/xdive/readiness.json");
    fs::create_dir_all(status_file.parent().unwrap()).unwrap();
    fs::write(
        &status_file,
        serde_json::to_string(&json!({
            "version": 1,
            "checked_at": "2027-01-15T07:57:00Z",
            "app_path": "/Applications/xdive.app",
            "screen_recording": false,
            "accessibility": true,
            "microphone": "allowed"
        }))
        .unwrap(),
    )
    .unwrap();

    let (scode, st_http) = http_request(
        port,
        "GET",
        &format!("/v1/app-status?home={}&now=1800000000", home.to_string_lossy()),
        None,
    );
    assert_eq!(scode, 200);
    assert_eq!(st_http["has_app"], true);
    assert_eq!(st_http["fixes"].as_array().unwrap().len(), 1);

    let st_sock = send_socket(
        &sock,
        &json!({"op": "app_status", "home": home.to_string_lossy(), "now": 1_800_000_000.0}),
    );
    assert_eq!(st_sock["value"]["has_app"], true);
    assert_eq!(st_sock["value"]["fixes"].as_array().unwrap().len(), 1);

    // 4. Direct C-ABI FFI roundtrip (`xdive_daemon_op_json`) for profiles engine
    let c_in = CString::new(
        json!({
            "op": "profile_create_fallback",
            "req": {"display_name": "Ana Ruiz", "talk_shortcut": "⌥X"}
        })
        .to_string(),
    )
    .unwrap();
    let raw_out = unsafe { xdive_daemon::screen_layer::xdive_daemon_op_json(c_in.as_ptr()) };
    assert!(!raw_out.is_null());
    let parsed_out: Value =
        serde_json::from_str(unsafe { CStr::from_ptr(raw_out) }.to_str().unwrap()).unwrap();
    unsafe { xdive_daemon::screen_layer::xdive_daemon_free_string(raw_out) };
    assert_eq!(parsed_out["ok"], true);
    assert_eq!(parsed_out["profile"]["actor_id"], "human:ana-ruiz");
}

#[test]
fn wake_actors_platform_and_profile_summary_native_socket_http_and_ffi() {
    use std::ffi::{CStr, CString};

    let env = TempHarness::start(false);
    let port = env.http_port();
    let sock = env.daemon.socket_path().to_path_buf();

    // 1. Native HTTP + control socket wake routes & harnesses
    let (rc, routes_http) = http_request(port, "GET", "/v1/wake/routes", None);
    assert_eq!(rc, 200);
    assert_eq!(routes_http["ok"], true);
    assert!(routes_http["routes"].as_array().unwrap().len() >= 4);

    let (hc, harnesses_http) = http_request(port, "GET", "/v1/wake/harnesses", None);
    assert_eq!(hc, 200);
    assert_eq!(harnesses_http["ok"], true);
    assert!(harnesses_http["specs"].as_array().unwrap().len() >= 22);

    let sock_keys = send_socket(&sock, &json!({"op": "wake_needs_keys"}));
    assert_eq!(sock_keys["value"]["ok"], true);
    let keys = sock_keys["value"]["keys"].as_array().unwrap();
    assert!(keys.iter().any(|k| k == "T3CODE_THREAD_ID"));
    assert!(keys.iter().any(|k| k == "CLAUDE_CODE_SESSION_ID"));

    let sock_res = send_socket(
        &sock,
        &json!({"op": "wake_resolve_harness", "harness": "pi", "project": "/tmp/ws"}),
    );
    assert_eq!(sock_res["value"]["ok"], true);
    assert_eq!(sock_res["value"]["spec"]["id"], "pi");

    // 2. Native HTTP + control socket platform adapter
    let (pc, plat_http) = http_request(port, "GET", "/v1/platform?platform=win32", None);
    assert_eq!(pc, 200);
    assert_eq!(plat_http["display_unit"], "px");
    assert_eq!(plat_http["supports_ax_chain"], false);

    let plat_sock = send_socket(&sock, &json!({"op": "cli_platform", "platform": "darwin"}));
    assert_eq!(plat_sock["value"]["display_unit"], "pt");
    assert_eq!(plat_sock["value"]["supports_app_bundle"], true);

    // 3. Direct C-ABI FFI roundtrip for actors + profile_summarize
    let call_ffi = |payload: Value| -> Value {
        let c_in = CString::new(payload.to_string()).unwrap();
        let raw_out = unsafe { xdive_daemon::screen_layer::xdive_daemon_op_json(c_in.as_ptr()) };
        assert!(!raw_out.is_null());
        let parsed: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(raw_out) }.to_str().unwrap()).unwrap();
        unsafe { xdive_daemon::screen_layer::xdive_daemon_free_string(raw_out) };
        parsed
    };

    let actors_out = call_ffi(json!({
        "op": "actors_normalize_rows",
        "producer_rows": [{"id": "chat:1", "session_id": "s1", "provider": "codex"}],
        "settings": {"words": {"not_recorded": "not recorded"}, "session_env": {"codex": "CODEX_SESSION_ID"}},
        "seats_by_session": {"s1": {"name": "Alec", "voice": "kokoro:adam"}}
    }));
    assert_eq!(actors_out["ok"], true);
    assert_eq!(actors_out["rows"][0]["name"], "Alec");
    assert_eq!(actors_out["rows"][0]["route_where"]["CODEX_SESSION_ID"], "s1");

    let sum_out = call_ffi(json!({
        "op": "profile_summarize",
        "profile": {"actor_id": "human:alex", "display_name": "Alex"},
        "voice_prints": {"alex": {"samples": [[1.0, 0.5, 0.25, 0.75, 1.0, 0.5, 0.25, 0.75, 1.0, 0.5, 0.25, 0.75]]}},
        "face_prints": {},
        "active_profile_id": "human:alex",
        "voice_gate_enabled": true
    }));
    assert_eq!(sum_out["ok"], true);
    assert_eq!(sum_out["summary"]["active"], true);
    assert_eq!(sum_out["summary"]["voice_samples_count"], 1);
    assert_eq!(
        sum_out["summary"]["signature"]["voice_bands"].as_array().unwrap().len(),
        12
    );
}

#[test]
fn wave4_doctor_and_hub_ops_native_socket_http_and_ffi() {
    use std::ffi::{CStr, CString};

    let env = TempHarness::start(false);
    let port = env.http_port();
    let sock = env.daemon.socket_path().to_path_buf();

    // 1. Targeted actors state over HTTP + Unix control socket
    let (gc, initial_t) = http_request(port, "GET", "/v1/targeted-actors", None);
    assert_eq!(gc, 200);
    assert_eq!(initial_t["mode"], "all");
    assert_eq!(initial_t["count"], 0);

    let (sc, set_t) = http_request(
        port,
        "POST",
        "/v1/targeted-actors",
        Some(&json!({"targeted_actor_ids": ["actor:codex", "actor:claude", "actor:codex"]})),
    );
    assert_eq!(sc, 200);
    assert_eq!(set_t["mode"], "subset");
    assert_eq!(set_t["count"], 2);
    assert_eq!(set_t["targeted_actor_ids"], json!(["actor:codex", "actor:claude"]));

    let sock_t = send_socket(&sock, &json!({"op": "get_targeted_actors"}));
    assert_eq!(sock_t["value"]["mode"], "subset");
    assert_eq!(sock_t["value"]["count"], 2);

    let sock_clear = send_socket(&sock, &json!({"op": "set_targeted_actors", "targeted_actor_ids": []}));
    assert_eq!(sock_clear["value"]["mode"], "all");
    assert_eq!(sock_clear["value"]["count"], 0);

    // 2. Doctor fixes & serve_notes over HTTP + Unix control socket
    let (fc, fixes_http) = http_request(
        port,
        "POST",
        "/v1/doctor/fixes",
        Some(&json!({
            "perms": [["Screen Recording", "ok", ""]],
            "key_vendors": [],
            "local_up": ["ollama"],
            "provider": "openai:gpt-5",
            "provider_key_vendor": "openai",
            "provider_has_key": false,
            "host_app": "Terminal",
            "app_installed": true,
            "no_model_fix": "none",
            "key_env_for": {"openai": "OPENAI_API_KEY"},
            "default_ping_models": [],
            "app_providers": {}
        })),
    );
    assert_eq!(fc, 200);
    assert_eq!(fixes_http["ok"], true);
    assert!(fixes_http["fixes"][0]
        .as_str()
        .unwrap()
        .contains("OPENAI_API_KEY"));

    let sn_sock = send_socket(
        &sock,
        &json!({
            "op": "doctor_serve_notes",
            "kept_local": [],
            "provider": "deepseek:chat",
            "provider_key_vendor": "deepseek",
            "provider_has_key": true,
            "provider_key_source": "DEEPSEEK_API_KEY",
            "decider": "openai:mini",
            "decider_has_key": false,
            "stt": "openai:whisper",
            "stt_has_key": false,
            "key_env_for": {"deepseek": "DEEPSEEK_API_KEY"}
        }),
    );
    assert_eq!(sn_sock["value"]["new_decider"], "local");
    assert_eq!(sn_sock["value"]["new_stt"], "deepseek:asr");

    // 3. Direct C-ABI FFI roundtrip for hub_ops (owner_proof, drop_send, tours)
    let call_ffi = |payload: Value| -> Value {
        let c_in = CString::new(payload.to_string()).unwrap();
        let raw_out = unsafe { xdive_daemon::screen_layer::xdive_daemon_op_json(c_in.as_ptr()) };
        assert!(!raw_out.is_null());
        let parsed: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(raw_out) }.to_str().unwrap()).unwrap();
        unsafe { xdive_daemon::screen_layer::xdive_daemon_free_string(raw_out) };
        parsed
    };

    let nonce = "a".repeat(40);
    let tok = "k".repeat(48);
    let app_proof = call_ffi(json!({
        "op": "hub_owner_proof",
        "token": tok,
        "role": "xdive owner app\n",
        "nonce": nonce
    }));
    assert_eq!(app_proof["ok"], true);
    let verified = call_ffi(json!({
        "op": "hub_verify_owner_proof",
        "token": tok,
        "nonce": nonce,
        "presented": app_proof["proof"],
        "used_nonces": []
    }));
    assert!(verified["proof"].as_str().unwrap().len() == 64);

    let drop_prep = call_ffi(json!({
        "op": "hub_drop_send_prepare",
        "req": {"op": "drop_send", "target_actor_id": "actor:1", "text": "hello"},
        "client": null,
        "kind": null
    }));
    assert_eq!(drop_prep["op_req"]["to_actor_id"], "actor:1");
    assert_eq!(drop_prep["op_req"]["payload_kind"], "note");
}

#[test]
fn flow_dispatch_tours_and_cli_ops_native_socket_http_and_ffi() {
    let env = TempHarness::start(false);
    let sock = env.daemon.socket_path().to_path_buf();
    let port = env.http_port();

    // 1. Socket + HTTP decide_dispatch & filter_actor_surfaces & actor_filter
    let disp_sock = send_socket(
        &sock,
        &json!({
            "op": "decide_dispatch",
            "trigger": {"by": "person", "modality": "voice", "intents": ["Job 1", "Job 2"]},
            "sessions": [{"session_id": "s1", "actor": "Neon", "state": "ready", "space": "screen"}],
            "options": {}
        }),
    );
    assert_eq!(disp_sock["value"]["ok"], true);
    let actions = disp_sock["value"]["plan"]["actions"].as_array().unwrap();
    assert_eq!(actions.len(), 2);
    assert_eq!(actions[0]["decision"], "wake");
    assert_eq!(actions[1]["decision"], "spawn");

    let (fc, fbody) = http_request(
        port,
        "POST",
        "/v1/surfaces/filter",
        Some(&json!({
            "surfaces": [
                {"id": "w1", "actor_id": "neon", "active": true},
                {"id": "w2", "actor_id": "worker-1", "active": true}
            ],
            "filter": {"actor_ids": ["worker-1"], "include_unassigned": false}
        })),
    );
    assert_eq!(fc, 200);
    assert_eq!(fbody["surfaces"].as_array().unwrap().len(), 1);
    assert_eq!(fbody["surfaces"][0]["id"], "w2");

    // Stateful actor_filter over socket & HTTP
    let _ = send_socket(
        &sock,
        &json!({"op": "put", "item_id": "i1", "space": "screen", "item_kind": "text", "made_by": "ai:neon", "text": "one"}),
    );
    let _ = send_socket(
        &sock,
        &json!({"op": "put", "item_id": "i2", "space": "screen", "item_kind": "text", "made_by": "ai:worker-1", "text": "two"}),
    );
    let af_set = send_socket(&sock, &json!({"op": "set_actor_filter", "actor_ids": ["ai:worker-1"]}));
    assert_eq!(af_set["value"]["visible_count"], 1);
    let (afc, af_http) = http_request(port, "GET", "/v1/actor-filter", None);
    assert_eq!(afc, 200);
    assert_eq!(af_http["visible_count"], 1);

    // 2. HTTP + socket guided-tours step / may-advance / proactive_decide_suggestion
    let tour = json!({
        "id": "t1",
        "entry_step": "a",
        "steps": [{"id": "a"}, {"id": "b"}]
    });
    let (tc, t_started) = http_request(
        port,
        "POST",
        "/v1/tours/step",
        Some(&json!({"tour": tour, "action": "start"})),
    );
    assert_eq!(tc, 200);
    assert_eq!(t_started["result"]["step"]["id"], "a");

    let (mc, m_out) = http_request(
        port,
        "POST",
        "/v1/tours/may-advance",
        Some(&json!({
            "condition": {"op": "surface-completed", "args": {"completion_ref": "xdive:put"}},
            "signals": {"surface_completion_refs": ["xdive:put"]}
        })),
    );
    assert_eq!(mc, 200);
    assert_eq!(m_out["may_advance"], true);

    let pd = send_socket(
        &sock,
        &json!({
            "op": "proactive_decide_suggestion",
            "suggestion": {"suggestion_id": "sug:9", "proposed_text": "run tests", "app": "Terminal"},
            "verdict": "approved",
            "actor": "brian"
        }),
    );
    assert_eq!(pd["value"]["result"]["execute"], true);
    assert_eq!(pd["value"]["result"]["trigger"]["made_by"], "brian");

    // 3. HTTP cli_replay & wake_active_spawns
    let log_path = env.dir.join("sample.jsonl");
    fs::write(
        &log_path,
        "{\"type\":\"session\",\"provider\":\"fake:demo\"}\n{\"type\":\"run_done\",\"t\":1.25,\"status\":\"done\",\"summary\":\"ok\"}\n",
    )
    .unwrap();
    let (rc, rbody) = http_request(
        port,
        "POST",
        "/v1/cli/replay",
        Some(&json!({"path": log_path.to_str().unwrap()})),
    );
    assert_eq!(rc, 200);
    assert_eq!(rbody["exit_code"], 0);
    assert!(rbody["stdout_lines"][1]
        .as_str()
        .unwrap()
        .contains("provider=fake:demo"));

    let (sc, sbody) = http_request(port, "GET", "/v1/wake/spawns", None);
    assert_eq!(sc, 200);
    assert_eq!(sbody["ok"], true);

    // 4. Native V80-7 harnesses_list & byo_list_providers over socket & HTTP
    let hl_sock = send_socket(&sock, &json!({"op": "harnesses_list", "path_env": "", "apps_dir": false}));
    assert_eq!(hl_sock["value"]["ok"], true);
    assert!(hl_sock["value"]["harnesses"].is_array());
    let (bc, bbody) = http_request(port, "GET", "/v1/byo/providers", None);
    assert_eq!(bc, 200);
    assert_eq!(bbody["ok"], true);
    assert!(bbody["providers"].is_array());
}

#[test]
fn wave6_moment_tours_profiles_proactive_and_ops_native_socket_http_and_ffi() {
    use std::ffi::{CStr, CString};

    let env = TempHarness::start(false);
    let port = env.http_port();
    let sock = env.daemon.socket_path().to_path_buf();

    // 1. Canonical profiles: create, calibrate, gesture, setups, validate, tts-config over socket & HTTP
    let (tc, tbody) = http_request(port, "GET", "/v1/profiles/tts-config?engine_id=caramel-2", None);
    assert_eq!(tc, 200);
    assert_eq!(tbody["engine"]["license"], "Apache-2.0");

    let created = send_socket(
        &sock,
        &json!({
            "op": "profile_create",
            "req": { "display_name": "Nadia Patel", "actor_kind": "human", "talk_shortcut": "Fn" }
        }),
    );
    let profile = created["value"]["profile"].clone();
    assert_eq!(profile["actor_id"], "human:nadia-patel");
    assert_eq!(profile["voice_signature"]["preferred_tts_engine"], "caramel-2");

    let (vc, vbody) = http_request(
        port,
        "POST",
        "/v1/profiles/validate",
        Some(&json!({ "profile": profile })),
    );
    assert_eq!(vc, 200);
    assert_eq!(vbody["result"]["valid"], true);

    let cal = send_socket(
        &sock,
        &json!({
            "op": "profile_update_calibration",
            "profile": profile,
            "kind": "face_gaze",
            "data": {
                "affine_matrix": [[1.0, 0.0, 4.0], [0.0, 1.0, -2.0]],
                "accuracy_receipt": { "sample_count": 9, "mean_error_px": 10.5 }
            }
        }),
    );
    assert_eq!(cal["value"]["profile"]["face_gaze_calibration"]["calibrated"], true);

    // 2. Moment Tours: discover, brief, compile (valid + fail-closed XSS) over socket & HTTP
    let tools_dir = env.dir.join("tools_cap");
    fs::create_dir_all(tools_dir.join("demo-tool")).unwrap();
    fs::write(
        tools_dir.join("demo-tool").join("what-this-tool-does-and-how-to-run-it.json"),
        serde_json::to_string(&json!({
            "records": [{
                "payload": {
                    "id": "tool:demo-tool",
                    "label": "Demo Tool",
                    "job": "Verify native moment tours",
                    "status": "active"
                }
            }]
        }))
        .unwrap(),
    )
    .unwrap();

    let (dc, dbody) = http_request(
        port,
        "POST",
        "/v1/capabilities/discover",
        Some(&json!({ "tools_dir": tools_dir.to_str().unwrap() })),
    );
    assert_eq!(dc, 200);
    assert_eq!(dbody["count"], 1);
    assert_eq!(dbody["capabilities"][0]["id"], "tool:demo-tool");

    let (brc, brbody) = http_request(
        port,
        "POST",
        "/v1/moment-tours/brief",
        Some(&json!({
            "tools_dir": tools_dir.to_str().unwrap(),
            "person_profile": profile,
            "current_context": { "active_app": "Cursor" }
        })),
    );
    assert_eq!(brc, 200);
    assert_eq!(brbody["result"]["human_context"]["profile"]["display_name"], "Nadia Patel");

    let (cc, cbody) = http_request(
        port,
        "POST",
        "/v1/moment-tours/compile",
        Some(&json!({
            "authored_by": "ai:neon",
            "spec": {
                "title": "Native Moment Tour",
                "category": "onboarding",
                "steps": [{ "title": "First", "body": "Try voice" }]
            }
        })),
    );
    assert_eq!(cc, 200);
    assert_eq!(cbody["result"]["tour"]["id"], "moment:native-moment-tour");

    let (bad_cc, _) = http_request(
        port,
        "POST",
        "/v1/moment-tours/compile",
        Some(&json!({
            "spec": {
                "title": "Bad Tour",
                "category": "onboarding",
                "steps": [{ "title": "XSS", "body": "<script>alert(1)</script>" }]
            }
        })),
    );
    assert_eq!(bad_cc, 400);

    // 3. Local-first Proactive Next-Step: redact, should-propose, propose over socket & HTTP
    let (prc, prbody) = http_request(
        port,
        "POST",
        "/v1/proactive/redact",
        Some(&json!({ "text": "contact bob@example.com token sk-abcdefghijklmnop12345" })),
    );
    assert_eq!(prc, 200);
    assert!(prbody["text"].as_str().unwrap().contains("[REDACTED_EMAIL]"));
    assert!(prbody["text"].as_str().unwrap().contains("[REDACTED_TOKEN]"));

    let (spc, spbody) = http_request(
        port,
        "POST",
        "/v1/proactive/should-propose",
        Some(&json!({ "observation": { "app": "1Password", "text": "vault" } })),
    );
    assert_eq!(spc, 200);
    assert_eq!(spbody["result"]["eligible"], false);

    let (ppc, ppbody) = http_request(
        port,
        "POST",
        "/v1/proactive/propose",
        Some(&json!({
            "observation": { "app": "Cursor", "window": "lib.rs", "text": "cargo test" },
            "options": {
                "mock_response": "{\"propose\":true,\"title\":\"Run tests\",\"action_summary\":\"Run cargo test\",\"proposed_text\":\"cargo test\",\"confidence\":0.95}"
            }
        })),
    );
    assert_eq!(ppc, 200);
    assert_eq!(ppbody["result"]["propose"], true);
    assert_eq!(ppbody["result"]["suggestion"]["requires_approval"], true);

    // 4. Direct C-ABI FFI roundtrip for Wave 6 hub/cli/wake helpers
    let call_ffi = |payload: Value| -> Value {
        let c_in = CString::new(payload.to_string()).unwrap();
        let raw_out = unsafe { xdive_daemon::screen_layer::xdive_daemon_op_json(c_in.as_ptr()) };
        assert!(!raw_out.is_null());
        let parsed: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(raw_out) }.to_str().unwrap()).unwrap();
        unsafe { xdive_daemon::screen_layer::xdive_daemon_free_string(raw_out) };
        parsed
    };

    let ke = call_ffi(json!({ "op": "cli_parse_key_envs", "pairs": ["Anthropic=MY_KEY"] }));
    assert_eq!(ke["ok"], true);
    assert_eq!(ke["pairs"][0], json!(["anthropic", "MY_KEY"]));

    let vp = call_ffi(json!({ "op": "cli_validate_serve_port", "port": 70000 }));
    assert_eq!(vp["valid"], false);
}

#[test]
fn wave7_hub_lifecycle_mcp_and_cli_native_socket_http_and_ffi() {
    use std::ffi::{CStr, CString};

    let env = TempHarness::start(false);
    let port = env.http_port();
    let sock = env.daemon.socket_path().to_path_buf();

    // 1. Stateful Profiles + Voice Gate over HTTP & Unix Control Socket
    let (pc, created) = http_request(
        port,
        "POST",
        "/v1/profiles",
        Some(&json!({ "name": "Brian", "actor_kind": "human" })),
    );
    assert_eq!(pc, 200);
    let pid = created["id"].as_str().unwrap().to_string();
    assert_eq!(created["active_profile_id"], pid);

    let (lc, listed) = http_request(port, "GET", "/v1/profiles", None);
    assert_eq!(lc, 200);
    assert_eq!(listed["active_profile_id"], pid);
    assert_eq!(listed["profiles"].as_array().unwrap().len(), 1);

    let (rc, renamed) = http_request(
        port,
        "POST",
        "/v1/profiles/rename",
        Some(&json!({ "id": pid, "name": "Brian A" })),
    );
    assert_eq!(rc, 200);
    assert_eq!(renamed["name"], "Brian A");

    let sock_sel = send_socket(&sock, &json!({ "op": "profile_select", "id": pid }));
    assert_eq!(sock_sel["value"]["active_profile_id"], pid);

    let (vc, vg) = http_request(port, "POST", "/v1/voice-gate", Some(&json!({ "enabled": false })));
    assert_eq!(vc, 200);
    assert_eq!(vg["voice_gate_enabled"], false);
    let sock_vg = send_socket(&sock, &json!({ "op": "voice_gate_get" }));
    assert_eq!(sock_vg["value"]["enabled"], false);

    // 2. Stateful BYO Models CRUD over HTTP & Socket
    let (bc, saved_byo) = http_request(
        port,
        "POST",
        "/v1/byo/models",
        Some(&json!({
            "id": "local-qwen",
            "display_name": "Local Qwen",
            "provider": "ollama",
            "base_url": "http://127.0.0.1:11434/v1",
            "model_id": "qwen2.5"
        })),
    );
    assert_eq!(bc, 200);
    assert_eq!(saved_byo["created"], true);
    let sock_byo = send_socket(&sock, &json!({ "op": "byo_models_list" }));
    assert_eq!(sock_byo["value"]["models"].as_array().unwrap().len(), 1);
    let (dc, del_byo) = http_request(port, "DELETE", "/v1/byo/models?id=local-qwen", None);
    assert_eq!(dc, 200);
    assert_eq!(del_byo["removed"], true);

    // 3. Stateful Moment Tour Publish + Interactive Tour Stepping over HTTP & Socket
    let (mtc, published) = http_request(
        port,
        "POST",
        "/v1/moment-tours/publish",
        Some(&json!({
            "authored_by": "ai:neon",
            "spec": {
                "title": "Wave 7 Tour",
                "category": "onboarding",
                "steps": [
                    { "id": "s1", "title": "First", "body": "Welcome" },
                    { "id": "s2", "title": "Second", "body": "Done" }
                ]
            }
        })),
    );
    assert_eq!(mtc, 200);
    let tid = published["tour_id"].as_str().unwrap().to_string();

    let (tac, started) = http_request(
        port,
        "POST",
        "/v1/tours/action",
        Some(&json!({ "action": "start", "tour_id": tid })),
    );
    assert_eq!(tac, 200);
    assert_eq!(started["step"]["id"], "s1");

    let sock_adv = send_socket(&sock, &json!({ "op": "tour", "action": "advance" }));
    assert_eq!(sock_adv["value"]["step"]["id"], "s2");
    let sock_done = send_socket(&sock, &json!({ "op": "tour", "action": "advance" }));
    assert_eq!(sock_done["value"]["finished"], true);

    // 4. Native MCP Token & Point Formatting over HTTP & Socket
    let (mtok_bad, _) = http_request(
        port,
        "POST",
        "/v1/mcp/validate-token",
        Some(&json!({ "token": "too-short" })),
    );
    assert_eq!(mtok_bad, 400);
    let (mtok_ok, mtok_body) = http_request(
        port,
        "POST",
        "/v1/mcp/validate-token",
        Some(&json!({ "token": "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6" })),
    );
    assert_eq!(mtok_ok, 200);
    assert!(mtok_body["expected"].as_str().unwrap().starts_with("Bearer "));

    let sock_pt = send_socket(
        &sock,
        &json!({ "op": "mcp_format_point", "instruction": "Click \"Apply\"" }),
    );
    assert_eq!(sock_pt["value"]["line"], "point \"Click \\\"Apply\\\"\"");

    // 5. Direct C-ABI FFI roundtrip for Wave 7 ops
    let call_ffi = |payload: Value| -> Value {
        let c_in = CString::new(payload.to_string()).unwrap();
        let raw_out = unsafe { xdive_daemon::screen_layer::xdive_daemon_op_json(c_in.as_ptr()) };
        assert!(!raw_out.is_null());
        let parsed: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(raw_out) }.to_str().unwrap()).unwrap();
        unsafe { xdive_daemon::screen_layer::xdive_daemon_free_string(raw_out) };
        parsed
    };

    let sl = call_ffi(json!({ "op": "space_layer_sync_mode", "req": { "snapshot": {} } }));
    assert_eq!(sl["ok"], true);
    assert_eq!(sl["mode"], "merge");

    let notes_j = call_ffi(json!({
        "op": "cli_format_notes_json",
        "ok_flag": true,
        "error": null,
        "app": "Notes",
        "apps": { "Notes": ["hello"] },
        "enabled": true
    }));
    assert_eq!(notes_j["exit_code"], 0);
}

#[test]
fn wave8_wake_seeds_hub_control_and_cli_doctor_native_socket_http_and_ffi() {
    use std::ffi::{CStr, CString};

    let env = TempHarness::start(false);
    let port = env.http_port();
    let sock = env.daemon.socket_path().to_path_buf();

    // 1. Wake seeds term extraction over HTTP & Unix socket
    let (tc, terms_http) = http_request(
        port,
        "POST",
        "/v1/wake/seeds/terms",
        Some(&json!({ "text": "Check the deployment pipeline status today", "limit": 8 })),
    );
    assert_eq!(tc, 200);
    assert_eq!(terms_http["terms"], json!(["check", "deployment", "pipeline", "status"]));

    let sock_terms = send_socket(
        &sock,
        &json!({ "op": "wake_seeds_terms", "text": "hi ok yes" }),
    );
    assert_eq!(sock_terms["value"]["terms"], json!([]));

    // 2. Hub Control op classifier & task ID block allocator over HTTP & Unix socket
    let (bc1, blk1) = http_request(port, "POST", "/v1/hub/task-id-block", Some(&json!({})));
    assert_eq!(bc1, 200);
    let s1 = blk1["start"].as_u64().unwrap();
    let blk2 = send_socket(&sock, &json!({ "op": "hub_next_task_id_block" }));
    let s2 = blk2["value"]["start"].as_u64().unwrap();
    assert_eq!(s2 - s1, 100_000);

    let (cc, cls_http) = http_request(
        port,
        "POST",
        "/v1/hub/classify-op",
        Some(&json!({
            "raw_line": r#"{"op":"surface_publish","surface_kind":"window","client":"mcp_7"}"#,
            "has_sessions": true,
            "session_count": 1,
            "draw_verbs": ["circle", "arrow"],
            "has_bridge": true
        })),
    );
    assert_eq!(cc, 200);
    assert_eq!(cls_http["route"], "shared_surface");
    assert_eq!(cls_http["prepared_req"]["kind"], "window");

    let sock_cls = send_socket(
        &sock,
        &json!({
            "op": "hub_classify_control_op",
            "raw_line": r#"{"op":"act","lines":["circle 10 20 30"]}"#,
            "has_sessions": false,
            "session_count": 0,
            "draw_verbs": ["circle", "arrow"],
            "has_bridge": false
        }),
    );
    assert_eq!(sock_cls["value"]["route"], "act_offline_draw");

    // 3. CLI Doctor full report renderer over HTTP & Unix socket
    let doctor_req = json!({
        "version": "0.3.0",
        "host_app": "Terminal",
        "perms": [["Screen Recording", "ok", "capture"]],
        "app_lines": [],
        "displays": [{"display_id": 1, "is_main": true, "x": 0, "y": 0, "width_pt": 1440, "height_pt": 900, "scale": 2.0}],
        "cursor_x": 10.0,
        "cursor_y": 20.0,
        "unit": "pt",
        "key_rows": [],
        "local": [["ollama", "not running (http://127.0.0.1:11434)"]],
        "data_lines": [],
        "provider": "openai:gpt-5",
        "decider": "local",
        "stt": "parakeet:v3",
        "selected_key_lines": [],
        "brain_up": true,
        "brain_start_hint": "open xdive.app",
        "ping_enabled": false,
        "point_line": "off",
        "voice_line": "ready",
        "plan_line": "not installed",
        "agent_account_lines": [],
        "has_app": false,
        "terminal_perm_fixes": [],
        "doctor_notes": [],
        "fixes": [],
        "all_good_line": "Ready to roll!",
        "width": 80
    });
    let (dc, doc_http) = http_request(port, "POST", "/v1/cli/doctor-report", Some(&doctor_req));
    assert_eq!(dc, 200);
    let doc_lines = doc_http["lines"].as_array().unwrap();
    assert_eq!(doc_lines[0], "xdive 0.3.0 doctor");
    assert_eq!(doc_lines.last().unwrap(), "Ready to roll!");

    // 4. Direct C-ABI FFI roundtrip for Wave 8 ops
    let call_ffi = |payload: Value| -> Value {
        let c_in = CString::new(payload.to_string()).unwrap();
        let raw_out = unsafe { xdive_daemon::screen_layer::xdive_daemon_op_json(c_in.as_ptr()) };
        assert!(!raw_out.is_null());
        let parsed: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(raw_out) }.to_str().unwrap()).unwrap();
        unsafe { xdive_daemon::screen_layer::xdive_daemon_free_string(raw_out) };
        parsed
    };

    let bdp = call_ffi(json!({
        "op": "hub_plan_busy_dispatch",
        "plan": { "actions": [{ "decision": "steer", "actor": "Claude" }] },
        "name": "Claude",
        "text": "Fix the bug",
        "has_steer_cmd": true,
        "worker_suffix": true
    }));
    assert_eq!(bdp["decision"], "steer");

    let proc_err = call_ffi(json!({
        "op": "wake_format_proc_error",
        "kind": "spawn_async",
        "limit_s": 45.0
    }));
    assert_eq!(proc_err["message"], "spawn timed out after 45 s");

    let confirm_ok = call_ffi(json!({
        "op": "cli_check_live_confirm",
        "kind": "answer",
        "answer": "live"
    }));
    assert_eq!(confirm_ok["approved"], true);
}
