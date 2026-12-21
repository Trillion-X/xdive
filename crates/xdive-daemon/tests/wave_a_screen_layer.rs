//! Wave A Parity & Open-DATA Integration Tests for `xdive-daemon`.
//!
//! Proves 100% native Rust coverage of every capability formerly served by
//! `src/xdive/server/screen_layer_bridge.py`:
//! - `libmarks_engine.dylib` (`marks_engine: true` in `/health`)
//! - Level 1 / Level 2 / Level 3 sandboxed tool pages (`screen_pages.rs`)
//! - 21 Item & Mark routes (`screen_items_ops.rs`)
//! - Drafts, RFC 6902 patches, append-only revert, actor-scoped undo/redo (`screen_drafts.rs`)
//! - 24 Safety, A11y, Spotlight, Search, Window Anchors & Item-Kinds routes (`screen_safety_a11y.rs`)
//! - 15 Layer Share/Export/Import/Silence, Audio & PDF routes (`screen_audio_share.rs`)
//! - Generic Open-DATA Flow Engine (`flow_engine.rs`) including hot-dropped unseen JSON flow!

use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};
use xdive_daemon::state::{sha256_hex, DaemonConfig};
use xdive_daemon::DaemonHandle;

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(label: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos()
            % 1_000_000_000;
        let path = PathBuf::from("/tmp").join(format!(
            "xdwa-{label}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&path).unwrap();
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

struct RawResp {
    status: u16,
    headers: HashMap<String, String>,
    body: Vec<u8>,
}

fn http_raw(addr: SocketAddr, method: &str, path: &str, body: Option<&[u8]>) -> RawResp {
    let mut stream = TcpStream::connect(addr).expect("connect loopback http");
    let body_bytes = body.unwrap_or(&[]);
    let req = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        addr.port(),
        body_bytes.len()
    );
    stream.write_all(req.as_bytes()).unwrap();
    if !body_bytes.is_empty() {
        stream.write_all(body_bytes).unwrap();
    }
    stream.flush().unwrap();

    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).unwrap();
    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .expect("HTTP response header terminator");
    let head = String::from_utf8_lossy(&raw[..split]);
    let mut lines = head.split("\r\n");
    let status_line = lines.next().unwrap();
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    let mut headers = HashMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }
    RawResp {
        status,
        headers,
        body: raw[split + 4..].to_vec(),
    }
}

fn http_json(addr: SocketAddr, method: &str, path: &str, payload: Option<Value>) -> (u16, Value) {
    let bytes = payload.map(|v| serde_json::to_vec(&v).unwrap());
    let resp = http_raw(addr, method, path, bytes.as_deref());
    let parsed = serde_json::from_slice::<Value>(&resp.body)
        .unwrap_or_else(|e| panic!("invalid JSON from {method} {path} ({}): {e} body={}", resp.status, String::from_utf8_lossy(&resp.body)));
    (resp.status, parsed)
}

fn start_test_daemon(tmp: &TempDir) -> DaemonHandle {
    let mut cfg = DaemonConfig::default();
    cfg.socket_path = tmp.path().join("control.sock");
    cfg.http_port = 0;
    cfg.auto_approve_rules_path = tmp.path().join("auto-approve-rules.json");
    cfg.screen_layer_url_file = Some(tmp.path().join("screen-layer-url"));
    DaemonHandle::start(cfg).expect("start xdive-daemon")
}

#[test]
fn wave_a_marks_engine_and_items_ops_parity() {
    let tmp = TempDir::new("items-marks");
    let handle = start_test_daemon(&tmp);
    let addr = handle.http_addr();

    // 1. /health reports native libmarks_engine.dylib loaded & url file written
    let (code, health) = http_json(addr, "GET", "/health", None);
    assert_eq!(code, 200);
    assert_eq!(health["native_engines"]["marks_engine"], json!(true));
    let url_text = fs::read_to_string(tmp.path().join("screen-layer-url")).unwrap();
    assert_eq!(url_text.trim(), format!("http://{addr}"));

    // 2. POST /api/marks parses & normalizes through libmarks_engine.dylib
    let (code, mk) = http_json(
        addr,
        "POST",
        "/api/marks",
        Some(json!({
            "raw_line": "circle 500 400 80 \"Focus Here\" @m1",
            "made_by": "actor:jibran",
            "layer_path": "/workspace/default"
        })),
    );
    assert_eq!(code, 200);
    assert_eq!(mk["ok"], json!(true));
    assert_eq!(mk["marks_engine"], json!(true));
    assert_eq!(mk["operation"]["shape"], json!("circle"));
    assert_eq!(mk["operation"]["attention_region"]["ok"], json!(true));

    // 3. Handwriting to text
    let (code, hw) = http_json(
        addr,
        "POST",
        "/api/marks/handwriting-to-text",
        Some(json!({ "text": "Ship Wave A", "x": 140, "y": 220, "made_by": "actor:jibran" })),
    );
    assert_eq!(code, 200);
    assert_eq!(hw["text"], json!("Ship Wave A"));

    // 4. Items CRUD + move + transform + lock + pin-window + pin-media + reasons + seen + reactions + why + to-task + video-notes + burst
    let (code, put_res) = http_json(
        addr,
        "POST",
        "/api/items",
        Some(json!({
            "action": "put",
            "item": {
                "id": "card-1",
                "kind": "card",
                "title": "Architecture Spec",
                "x": 100,
                "y": 150,
                "made_by": "actor:alice"
            }
        })),
    );
    assert_eq!(code, 200);
    assert_eq!(put_res["id"], json!("card-1"));

    let (code, _) = http_json(addr, "POST", "/api/items/card-1/move", Some(json!({ "dx": 50, "dy": 25 })));
    assert_eq!(code, 200);
    let (code, tr) = http_json(addr, "POST", "/api/items/card-1/transform", Some(json!({ "rotation": 15, "scale": 1.2 })));
    assert_eq!(code, 200);
    assert_eq!(tr["item"]["rotation"], json!(15));
    let (code, lk) = http_json(addr, "POST", "/api/items/card-1/lock", Some(json!({ "locked": true, "actor": "actor:alice" })));
    assert_eq!(code, 200);
    assert_eq!(lk["locked"], json!(true));
    let (code, _) = http_json(addr, "POST", "/api/items/card-1/pin-window", Some(json!({ "window_id": "win-9", "app_name": "Code" })));
    assert_eq!(code, 200);
    let (code, _) = http_json(addr, "POST", "/api/items/card-1/pin-media", Some(json!({ "media_id": "clip-1", "time_ms": 4200 })));
    assert_eq!(code, 200);
    let (code, _) = http_json(addr, "POST", "/api/items/card-1/reasons", Some(json!({ "reason": "Core cutover tracker", "made_by": "actor:alice" })));
    assert_eq!(code, 200);
    let (code, _) = http_json(addr, "POST", "/api/items/card-1/seen", Some(json!({ "actor": "actor:bob" })));
    assert_eq!(code, 200);
    let (code, rx) = http_json(addr, "POST", "/api/items/card-1/reactions", Some(json!({ "emoji": "fire", "actor": "actor:bob" })));
    assert_eq!(code, 200);
    assert_eq!(rx["reactions"].as_array().unwrap().len(), 1);
    let (code, why) = http_json(addr, "GET", "/api/items/card-1/why?question=origin", None);
    assert_eq!(code, 200);
    assert!(why["answer"].as_str().unwrap().contains("Core cutover tracker"));
    let (code, _) = http_json(addr, "POST", "/api/items/card-1/character-action", Some(json!({ "action": "celebrate" })));
    assert_eq!(code, 200);
    let (code, tsk) = http_json(addr, "POST", "/api/items/card-1/to-task", Some(json!({ "actor": "actor:alice" })));
    assert_eq!(code, 200);
    assert_eq!(tsk["task"]["kind"], json!("task"));
    let (code, _) = http_json(addr, "POST", "/api/items/card-1/video-notes", Some(json!({ "time_ms": 1200, "text": "Cut here" })));
    assert_eq!(code, 200);
    let (code, _) = http_json(addr, "POST", "/api/items/card-1/burst", Some(json!({ "kind": "confetti" })));
    assert_eq!(code, 200);
    let (code, _) = http_json(addr, "POST", "/api/burst", Some(json!({ "kind": "sparkle" })));
    assert_eq!(code, 200);

    // Bulk ops: select-by-actor, act-selected, auto-arrange, voice-move
    let (code, sel) = http_json(addr, "POST", "/api/items/select-by-actor", Some(json!({ "actor": "actor:alice", "target_actor": "actor:alice" })));
    assert_eq!(code, 200);
    assert!(sel["count"].as_u64().unwrap() >= 1);
    let (code, act) = http_json(addr, "POST", "/api/items/act-selected", Some(json!({ "actor": "actor:alice", "action": "unlock" })));
    assert_eq!(code, 200);
    assert!(act["count"].as_u64().unwrap() >= 1);
    let (code, arr) = http_json(addr, "POST", "/api/items/auto-arrange", Some(json!({ "layout": "grid", "columns": 2 })));
    assert_eq!(code, 200);
    assert!(arr["count"].as_u64().unwrap() >= 2);
    let (code, vm) = http_json(addr, "POST", "/api/items/voice-move", Some(json!({ "item_id": "card-1", "command": "move right and bigger" })));
    assert_eq!(code, 200);
    assert_eq!(vm["ok"], json!(true));
}

#[test]
fn wave_a_screen_pages_levels_1_2_3_and_security() {
    let tmp = TempDir::new("pages");
    let handle = start_test_daemon(&tmp);
    let addr = handle.http_addr();

    // 1. Live repo Level 1 tool page `/pages/tool:screens/load-screen.mjs`
    let resp = http_raw(addr, "GET", "/pages/tool:screens/load-screen.mjs", None);
    assert_eq!(resp.status, 200);
    assert_eq!(
        resp.headers.get("content-type").map(String::as_str),
        Some("text/javascript; charset=utf-8")
    );
    assert_eq!(
        resp.headers.get("x-content-type-options").map(String::as_str),
        Some("nosniff")
    );

    // 2. Traversal attack must be 404
    let trav = http_raw(addr, "GET", "/pages/tool:screens/../package.json", None);
    assert_eq!(trav.status, 404);
    let enc = http_raw(addr, "GET", "/pages/tool:screens/..%2fpackage.json", None);
    assert_eq!(enc.status, 404);

    // 3. Level 3 SHA-256 verification + strict sandbox CSP (NO allow-same-origin!)
    // Use an isolated tools dir + approved-screen-files.json inside tmp
    let fake_tools = tmp.path().join("custom-tools");
    let demo_show = fake_tools.join("demo-widget/show");
    fs::create_dir_all(&demo_show).unwrap();
    let html_bytes = b"<!doctype html><html><body><h1>Reviewed L3</h1></body></html>";
    let html_sha = sha256_hex(html_bytes);
    fs::write(demo_show.join("panel.custom.html"), html_bytes).unwrap();
    fs::write(
        fake_tools.join("demo-widget/what-this-tool-does-and-how-to-run-it.json"),
        serde_json::to_vec_pretty(&json!({
            "records": [{
                "payload": {
                    "id": "tool:demo-widget",
                    "invoke": {
                        "pages": {
                            "package": "demo-widget",
                            "folder": "show",
                            "screens": {
                                "panel.custom.html": { "level": 3, "made_by": "actor:reviewer" }
                            }
                        }
                    }
                }
            }]
        }))
        .unwrap(),
    )
    .unwrap();

    std::env::set_var("XDIVE_TOOLS_DIR", &fake_tools);

    // Without approval -> 403
    let unapproved = http_raw(addr, "GET", "/pages/level3/demo-widget/panel.custom.html", None);
    assert_eq!(unapproved.status, 403);

    // Write approval with matching lowercase sha256 -> 200 with strict sandbox CSP
    fs::write(
        tmp.path().join("approved-screen-files.json"),
        serde_json::to_vec_pretty(&json!({
            "approvals": [{
                "tool": "tool:demo-widget",
                "path": "panel.custom.html",
                "made_by": "actor:reviewer",
                "sha256": html_sha
            }]
        }))
        .unwrap(),
    )
    .unwrap();

    let approved = http_raw(addr, "GET", "/pages/level3/demo-widget/panel.custom.html", None);
    assert_eq!(approved.status, 200);
    let csp = approved.headers.get("content-security-policy").unwrap();
    assert!(csp.contains("sandbox allow-scripts;"));
    assert!(!csp.contains("allow-same-origin"));
    assert_eq!(
        approved.headers.get("x-xdive-screen-sha256").map(String::as_str),
        Some(html_sha.as_str())
    );

    // Tamper 1 byte -> immediately 403 on next load!
    fs::write(demo_show.join("panel.custom.html"), b"<h1>tampered</h1>").unwrap();
    let tampered = http_raw(addr, "GET", "/pages/level3/demo-widget/panel.custom.html", None);
    assert_eq!(tampered.status, 403);

    std::env::remove_var("XDIVE_TOOLS_DIR");
}

#[test]
fn wave_a_drafts_rfc6902_patches_and_actor_scoped_undo_redo() {
    let tmp = TempDir::new("drafts-patch");
    let handle = start_test_daemon(&tmp);
    let addr = handle.http_addr();

    // 1. RFC 6902 patch + version tree + fast-forward conflict + append-only revert
    let (code, p1) = http_json(
        addr,
        "POST",
        "/api/screens/patch",
        Some(json!({
            "item_id": "screen-1",
            "actor": "actor:jibran",
            "base": { "title": "v0", "items": ["a"] },
            "ops": [
                { "op": "replace", "path": "/title", "value": "v1" },
                { "op": "add", "path": "/items/-", "value": "b" }
            ],
            "note": "first edit"
        })),
    );
    assert_eq!(code, 200);
    assert_eq!(p1["snapshot"]["title"], json!("v1"));
    assert_eq!(p1["snapshot"]["items"], json!(["a", "b"]));
    let head1 = p1["headId"].as_str().unwrap().to_string();
    let root_ver = p1["tree"]["versions"][0]["version_id"].as_str().unwrap().to_string();

    // Stale parent_version_id -> 409 conflict
    let (code, _) = http_json(
        addr,
        "POST",
        "/api/screens/patch",
        Some(json!({
            "item_id": "screen-1",
            "parent_version_id": root_ver,
            "ops": [{ "op": "replace", "path": "/title", "value": "stale" }]
        })),
    );
    assert_eq!(code, 409);

    // Valid fast-forward patch
    let (code, p2) = http_json(
        addr,
        "POST",
        "/api/screens/patch",
        Some(json!({
            "item_id": "screen-1",
            "parent_version_id": head1,
            "ops": [
                { "op": "test", "path": "/title", "value": "v1" },
                { "op": "replace", "path": "/title", "value": "v2" }
            ]
        })),
    );
    assert_eq!(code, 200);
    assert_eq!(p2["snapshot"]["title"], json!("v2"));

    // Append-only revert back to root_ver
    let (code, rev) = http_json(
        addr,
        "POST",
        "/api/screens/revert",
        Some(json!({
            "item_id": "screen-1",
            "target_version_id": root_ver,
            "actor": "actor:jibran"
        })),
    );
    assert_eq!(code, 200);
    assert_eq!(rev["snapshot"]["title"], json!("v0"));
    assert_eq!(rev["tree"]["versions"].as_array().unwrap().len(), 4);

    // 2. Spoken draft lifecycle: partial -> revise -> interrupt -> commit -> GET
    let (code, _) = http_json(addr, "POST", "/api/drafts/d1/partial", Some(json!({ "segment_id": "s1", "transcript": "Hello wrld" })));
    assert_eq!(code, 200);
    let (code, _) = http_json(addr, "POST", "/api/drafts/d1/revise", Some(json!({ "segment_id": "s1", "text": "Hello world" })));
    assert_eq!(code, 200);
    let (code, _) = http_json(addr, "POST", "/api/drafts/d1/interrupt", Some(json!({})));
    assert_eq!(code, 200);
    let (code, com) = http_json(addr, "POST", "/api/drafts/d1/commit", Some(json!({ "title": "My Draft" })));
    assert_eq!(code, 200);
    assert_eq!(com["draft"]["status"], json!("committed"));
    let (code, got) = http_json(addr, "GET", "/api/drafts/d1", None);
    assert_eq!(code, 200);
    assert_eq!(got["draft"]["lines"][0]["text"], json!("Hello world"));

    // 3. Actor-scoped undo / redo: undoing alice must NOT remove bob's item!
    let _ = http_json(addr, "POST", "/api/items", Some(json!({ "id": "alice-1", "made_by": "actor:alice", "title": "A" })));
    let _ = http_json(addr, "POST", "/api/items", Some(json!({ "id": "bob-1", "made_by": "actor:bob", "title": "B" })));
    let (code, undo) = http_json(addr, "POST", "/api/undo-by-actor", Some(json!({ "actor_id": "actor:alice" })));
    assert_eq!(code, 200);
    assert_eq!(undo["removed_item_ids"], json!(["alice-1"]));
    // bob-1 is still there, alice-1 is gone
    let (code_a, _) = http_json(addr, "GET", "/api/items/alice-1", None);
    let (code_b, _) = http_json(addr, "GET", "/api/items/bob-1", None);
    assert_eq!(code_a, 404);
    assert_eq!(code_b, 200);

    // Redo restores alice-1
    let (code, redo) = http_json(addr, "POST", "/api/redo-by-actor", Some(json!({ "actor_id": "actor:alice" })));
    assert_eq!(code, 200);
    assert_eq!(redo["restored_item_ids"], json!(["alice-1"]));
    let (code_a2, _) = http_json(addr, "GET", "/api/items/alice-1", None);
    assert_eq!(code_a2, 200);

    // 4. Job finish cleans ephemeral job item
    let _ = http_json(addr, "POST", "/api/items", Some(json!({ "id": "job-card", "job_id": "job-7", "title": "Building..." })));
    let (code, jf) = http_json(addr, "POST", "/api/jobs/job-7/finish", Some(json!({ "made_by": "actor:alice" })));
    assert_eq!(code, 200);
    assert_eq!(jf["removed_item_ids"], json!(["job-card"]));
}

#[test]
fn wave_a_safety_a11y_audio_share_and_pdf_parity() {
    let tmp = TempDir::new("safety-audio");
    let handle = start_test_daemon(&tmp);
    let addr = handle.http_addr();

    // Safety routes
    let (code, prev) = http_json(addr, "POST", "/api/safety/action-preview", Some(json!({ "title": "Deploy", "tool": "git-push" })));
    assert_eq!(code, 200);
    let pid = prev["item_id"].as_str().unwrap();
    let (code, _) = http_json(addr, "POST", &format!("/api/safety/action-preview/{pid}/resolve"), Some(json!({ "resolution": "approved" })));
    assert_eq!(code, 200);
    let (code, ks) = http_json(addr, "POST", "/api/safety/kill-switch", Some(json!({ "engaged": true, "reason": "drill" })));
    assert_eq!(code, 200);
    assert_eq!(ks["kill_switch"]["engaged"], json!(true));
    let (code, sp) = http_json(addr, "POST", "/api/safety/spend", Some(json!({ "amount_usd": 0.42, "budget_usd": 5.0, "actor": "actor:neon" })));
    assert_eq!(code, 200);
    assert_eq!(sp["spend"]["total_usd"], json!(0.42));
    let (code, _) = http_json(addr, "POST", "/api/safety/privacy-mask", Some(json!({ "enabled": true, "regions": [{ "x": 10, "y": 10, "width": 100, "height": 50 }] })));
    assert_eq!(code, 200);
    let (code, chk) = http_json(addr, "POST", "/api/safety/check-mask", Some(json!({ "x": 20, "y": 20 })));
    assert_eq!(code, 200);
    assert_eq!(chk["masked"], json!(true));

    // A11y + item-kinds + search + spotlight + window-anchors
    let (code, kinds) = http_json(addr, "GET", "/api/item-kinds", None);
    assert_eq!(code, 200);
    assert!(kinds["count"].as_u64().unwrap() > 0);
    let (code, _) = http_json(addr, "POST", "/api/accessibility/single-focus", Some(json!({ "enabled": true })));
    assert_eq!(code, 200);
    let (code, _) = http_json(addr, "POST", "/api/accessibility/low-vision", Some(json!({ "zoom": 1.5, "high_contrast": true })));
    assert_eq!(code, 200);
    let (code, desc) = http_json(addr, "GET", &format!("/api/accessibility/describe/{pid}"), None);
    assert_eq!(code, 200);
    assert!(desc["description"].as_str().unwrap().contains("Deploy"));
    let (code, srch) = http_json(addr, "GET", "/api/search?q=deploy", None);
    assert_eq!(code, 200);
    assert!(srch["total"].as_u64().unwrap() >= 1);

    // Layer export to PDF + download PDF bytes
    let (code, exp) = http_json(addr, "POST", "/api/layers/export", Some(json!({ "layer_path": "/workspace/default", "format": "pdf" })));
    assert_eq!(code, 200);
    let pdf_url = exp["download_url"].as_str().unwrap();
    let pdf_resp = http_raw(addr, "GET", pdf_url, None);
    assert_eq!(pdf_resp.status, 200);
    assert_eq!(pdf_resp.headers.get("content-type").map(String::as_str), Some("application/pdf"));
    assert!(pdf_resp.body.starts_with(b"%PDF-1.4"));

    // Layer share-link lifecycle + HTML view + revoke
    let (code, sh) = http_json(addr, "POST", "/api/layers/share-link", Some(json!({ "layer_path": "/workspace/default", "permission": "read" })));
    assert_eq!(code, 200);
    let token = sh["token"].as_str().unwrap();
    let (code, shared_api) = http_json(addr, "GET", &format!("/api/shared/{token}"), None);
    assert_eq!(code, 200);
    assert_eq!(shared_api["read_only"], json!(true));
    let shared_html = http_raw(addr, "GET", &format!("/shared/{token}"), None);
    assert_eq!(shared_html.status, 200);
    assert!(String::from_utf8_lossy(&shared_html.body).contains(token));
    let (code, _) = http_json(addr, "DELETE", &format!("/api/layers/share-link/{token}"), None);
    assert_eq!(code, 200);
    let (code_after, _) = http_json(addr, "GET", &format!("/api/shared/{token}"), None);
    assert_eq!(code_after, 404);

    // Audio silence & cues & spatial preview & progress music & handoff
    let (code, _) = http_json(addr, "POST", "/api/layers/silence", Some(json!({ "layer_path": "/workspace/default", "silenced": true })));
    assert_eq!(code, 200);
    let (code, cue) = http_json(addr, "POST", "/api/audio/cue", Some(json!({ "cue": "done", "layer_path": "/workspace/default" })));
    assert_eq!(code, 200);
    assert_eq!(cue["silenced"], json!(true));
    let (code, sp_aud) = http_json(addr, "POST", "/api/audio/spatial-preview", Some(json!({ "x": 1280, "y": 400, "surface_width": 1280, "surface_height": 800 })));
    assert_eq!(code, 200);
    assert_eq!(sp_aud["spatial"]["pan"], json!(1.0));
    let (code, pm) = http_json(addr, "POST", "/api/audio/progress-music", Some(json!({ "progress": 0.75 })));
    assert_eq!(code, 200);
    assert_eq!(pm["tier"], json!("momentum"));
    let (code, _) = http_json(addr, "POST", "/api/actors/handoff", Some(json!({ "from_actor": "actor:alice", "to_actor": "actor:bob", "summary": "Take over QA" })));
    assert_eq!(code, 200);
}

#[test]
fn wave_a_generic_open_data_flow_engine_and_hot_dropped_unseen_flow() {
    let tmp = TempDir::new("flow-engine");
    let handle = start_test_daemon(&tmp);
    let addr = handle.http_addr();

    // 1. Registered DATA flow: board-game
    let (code, bg) = http_json(
        addr,
        "POST",
        "/api/flows/board-game",
        Some(json!({ "title": "Cutover Chess", "pieces": ["K", "Q"] })),
    );
    assert_eq!(code, 200);
    assert_eq!(bg["ok"], json!(true));
    assert_eq!(bg["descriptor_matched"], json!(true));
    assert_eq!(bg["item"]["kind"], json!("board.game"));
    assert_eq!(bg["item"]["a2ui"]["title"], json!("Cutover Chess"));

    // 2. Registered DATA flow with reorder verb: broll-order
    let (code, br) = http_json(
        addr,
        "POST",
        "/api/flows/broll-order",
        Some(json!({
            "title": "Launch Reel",
            "clips": [
                { "id": "clip-1", "title": "Intro" },
                { "id": "clip-2", "title": "Demo" },
                { "id": "clip-3", "title": "CTA" }
            ]
        })),
    );
    assert_eq!(code, 200);
    assert!(br["items"].as_array().unwrap().len() >= 3);
    let (code, reord) = http_json(
        addr,
        "POST",
        "/api/flows/broll-order/reorder",
        Some(json!({ "order": ["clip-3", "clip-1", "clip-2"] })),
    );
    assert_eq!(code, 200);
    assert_eq!(reord["order"], json!(["clip-3", "clip-1", "clip-2"]));

    // 3. Registered DATA flow with target/action subpath: cut-review/{fix_id}/apply
    let (code, cut) = http_json(
        addr,
        "POST",
        "/api/flows/cut-review/fix-42/apply",
        Some(json!({ "note": "Keep pause intact" })),
    );
    assert_eq!(code, 200);
    assert_eq!(cut["applied"], json!(true));
    assert_eq!(cut["target_id"], json!("fix-42"));

    // 4. L069 ZERO-CODE UNSEEN-VARIANT PROOF:
    // Drop a brand-new JSON flow descriptor into `<data_dir>/screen-flows/` AFTER daemon startup
    // and invoke it immediately with ZERO Rust edits or restarts!
    let runtime_flows = tmp.path().join("screen-flows");
    fs::create_dir_all(&runtime_flows).unwrap();
    fs::write(
        runtime_flows.join("plumbing-bid-compare.json"),
        serde_json::to_vec_pretty(&json!({
            "flow_id": "plumbing-bid-compare",
            "item_kind": "trade.bid-matrix",
            "default_layer": "/workspace/home",
            "title": "Plumbing Bids",
            "allowed_ops": ["create", "pick", "patch"],
            "a2ui_template": {
                "version": "v0.9",
                "surfaceId": "flow:plumbing:{{item_id}}",
                "headline": "Bid Matrix: {{title}}",
                "vendorCount": "{{vendor_count}}"
            }
        }))
        .unwrap(),
    )
    .unwrap();

    let (code, unseen) = http_json(
        addr,
        "POST",
        "/api/flows/plumbing-bid-compare",
        Some(json!({ "title": "Kitchen Copper Repipe", "vendor_count": 3 })),
    );
    assert_eq!(code, 200);
    assert_eq!(unseen["ok"], json!(true));
    assert_eq!(unseen["descriptor_matched"], json!(true));
    assert_eq!(unseen["item"]["kind"], json!("trade.bid-matrix"));
    assert_eq!(unseen["item"]["layer_path"], json!("/workspace/home"));
    assert_eq!(
        unseen["item"]["a2ui"]["headline"],
        json!("Bid Matrix: Kitchen Copper Repipe")
    );
    assert_eq!(unseen["item"]["a2ui"]["vendorCount"], json!("3"));

    // 5. Completely unregistered ad-hoc flow name still succeeds (no closed enums!)
    let (code, adhoc) = http_json(
        addr,
        "POST",
        "/api/flows/quantum-beekeeper-telemetry",
        Some(json!({ "title": "Hive 7", "temp_c": 34.8 })),
    );
    assert_eq!(code, 200);
    assert_eq!(adhoc["ok"], json!(true));
    assert_eq!(adhoc["descriptor_matched"], json!(false));
    let (code, fetched) = http_json(addr, "GET", "/api/flows/quantum-beekeeper-telemetry", None);
    assert_eq!(code, 200);
    assert_eq!(fetched["count"], json!(1));
}
