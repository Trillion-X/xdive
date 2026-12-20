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
