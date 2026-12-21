//! Pure-Rust token-gated live-edit room & live watch server library.
//!
//! Full parity with `room_ask.py`, `room_comments.py`, `room_page.py`, `watch_page.py`,
//! `watch_server.py`, `room_serve.py`, and `serve_page.py`:
//! - Pattern 1: Structured Error Taxonomy (`RoomError`)
//! - Pattern 5: `RoomServerConfig` with loopback-only validation
//! - Pattern 12: Constant-time CSRF token validation, Host & Origin enforcement, strict job ID allowlist, XSS escaping
//! - Pattern 81: Open `BTreeMap<String, PostRouteFn>` route registry

pub mod config;
pub mod error;
pub mod ffi;
pub mod http_router;
pub mod room_ask;
pub mod room_comments;
pub mod room_page;
pub mod token;
pub mod watch;

pub use config::{
    RoomServerConfig, DEFAULT_CSP, DEFAULT_MAX_BODY, DEFAULT_MAX_COMMENT, DEFAULT_PORT,
    DEFAULT_WATCH_PORT,
};
pub use error::RoomError;
pub use http_router::{
    start_room_server, start_watch_server, HttpRequest, HttpResponse, RunningLoopbackServer,
    TokenPageRouter, WatchRouter,
};
pub use room_ask::{answer, ask_live_cursor, format_clock, AskAnswer, LiveCursorAnswer};
pub use room_comments::{
    keep_comment, read_comment_seeds, read_comments, write_comment_seed, CommentSeedRow,
    KeepCommentOptions, MAX_COMMENT,
};
pub use room_page::{build_room_page, escape_html, render_room_page, LIVE_COMMENTS, SCRIPT, STYLE};
pub use token::{
    constant_time_token_eq, generate_token, parse_form_urlencoded, validate_loopback_host,
    validate_same_origin,
};
pub use watch::{
    build_job_payload, default_progress_on, is_valid_job_id, InMemoryWatchStore, WatchEvent,
    WatchStore, WATCH_PAGE_HTML,
};

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::collections::BTreeMap;
    use std::ffi::{CStr, CString};
    use std::io::{Read, Write};
    use std::net::TcpStream;
    use std::sync::{Arc, Mutex};
    use tempfile::tempdir;

    #[test]
    fn constant_time_token_and_host_origin_guards() {
        let tok = generate_token();
        assert_eq!(tok.len(), 32);
        assert!(constant_time_token_eq(&tok, &tok));
        assert!(!constant_time_token_eq("wrong", &tok));
        assert!(!constant_time_token_eq("", ""));

        assert!(validate_loopback_host(Some("127.0.0.1:8768"), 8768));
        assert!(validate_loopback_host(Some("localhost:8768"), 8768));
        assert!(!validate_loopback_host(Some("evil.com:8768"), 8768));
        assert!(!validate_loopback_host(Some("127.0.0.1:9999"), 8768));

        assert!(validate_same_origin(None, Some("127.0.0.1:8768")));
        assert!(validate_same_origin(
            Some("http://127.0.0.1:8768"),
            Some("127.0.0.1:8768")
        ));
        assert!(!validate_same_origin(
            Some("https://evil.example"),
            Some("127.0.0.1:8768")
        ));
    }

    #[test]
    fn room_ask_and_v44_live_cursor() {
        let empty = answer("what happened?", &[], None);
        assert!(empty.text.contains("No step"));
        assert!(empty.point.is_none());

        let rows = vec![json!({
            "at": "2026-12-19T10:00:00-06:00",
            "agent": "Kora",
            "step": "click 10 20",
            "point": [10, 20],
            "outcome": "done",
            "error": "",
            "reason": "open inbox",
            "step_id": "step:42"
        })];

        let ans = answer("why did you do that?", &rows, None);
        assert!(ans.text.contains("open inbox"));
        assert_eq!(ans.point, Some([10.0, 20.0]));

        // V44 live cursor glide
        let moved = Arc::new(Mutex::new(None::<(String, f64, f64)>));
        let m_clone = Arc::clone(&moved);
        let live = ask_live_cursor(
            "why?",
            &rows,
            Some(move |agent: &str, x: f64, y: f64, _preview: &str| {
                *m_clone.lock().unwrap() = Some((agent.to_string(), x, y));
            }),
            None,
            None,
        );
        assert!(live.cursor_moved);
        assert_eq!(live.agent, "Kora");
        assert_eq!(*moved.lock().unwrap(), Some(("Kora".to_string(), 10.0, 20.0)));
    }

    #[test]
    fn comments_jsonl_and_v44_sqlite_seeds_roundtrip() {
        let dir = tempdir().unwrap();
        // Empty comment rejected
        assert_eq!(
            keep_comment(dir.path(), "   ", &KeepCommentOptions::default())
                .unwrap_err()
                .code_string(),
            "ROOM_EMPTY_COMMENT"
        );
        // Oversized comment rejected
        let huge = "a".repeat(MAX_COMMENT + 1);
        assert_eq!(
            keep_comment(dir.path(), &huge, &KeepCommentOptions::default())
                .unwrap_err()
                .code_string(),
            "ROOM_COMMENT_TOO_LONG"
        );

        let seed = keep_comment(
            dir.path(),
            "Looks good!",
            &KeepCommentOptions {
                recipient: "Kora",
                step_at: Some("2026-12-19T10:00:00Z"),
                point: Some([12.0, 34.0]),
                seed_db_path: None,
                max_comment_chars: None,
            },
        )
        .unwrap();
        assert!(seed.id.starts_with("seed:comment:"));
        assert_eq!(seed.came_from["how"], "comment");
        assert_eq!(seed.came_from["to"], "Kora");

        let jsonl = read_comments(dir.path(), None).unwrap();
        assert_eq!(jsonl.len(), 1);
        assert_eq!(jsonl[0]["text"], "Looks good!");

        let seeds = read_comment_seeds(dir.path(), 10, None).unwrap();
        assert_eq!(seeds.len(), 1);
        assert_eq!(seeds[0].words, "Looks good!");
    }

    #[test]
    fn room_page_xss_escaping_and_static_render() {
        let dir = tempdir().unwrap();
        let xss_step = json!({
            "at": "2026-12-19T10:00:00Z",
            "agent": "<script>alert(1)</script>",
            "step": "click <b>bold</b>",
            "point": [1, 2],
            "outcome": "refused",
            "error": "\"quoted\" & 'single'",
            "reason": "<img src=x onerror=alert(2)>"
        });
        let html = build_room_page(
            Some(dir.path()),
            Some("tok\"123"),
            &[xss_step.clone()],
            Some(&[json!({"at": "2026-12-19T10:01:00Z", "text": "<svg onload=alert(3)>"})]),
            "run room",
        )
        .unwrap();
        assert!(!html.contains("<script>alert(1)</script>"));
        assert!(!html.contains("<img src=x onerror=alert(2)>"));
        assert!(!html.contains("<svg onload=alert(3)>"));
        assert!(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"));
        assert!(html.contains("tok&quot;123"));

        let out_path = render_room_page(dir.path(), &[xss_step], "run room").unwrap();
        assert!(out_path.is_file());
    }

    #[test]
    fn token_router_and_live_loopback_http_server() {
        let dir = tempdir().unwrap();
        let mut cfg = RoomServerConfig::default();
        cfg.port = 0; // ephemeral loopback port

        let server = start_room_server(
            dir.path().to_path_buf(),
            Arc::new(|| {
                vec![json!({
                    "at": "2026-12-19T10:00:00Z",
                    "agent": "Kora",
                    "step": "open file",
                    "point": [5, 6],
                    "outcome": "done",
                    "error": "",
                    "reason": "check diff"
                })]
            }),
            cfg,
        )
        .unwrap();
        let port = server.port();
        let tok = server.token.clone().unwrap();

        // 1. GET / with valid Host -> 200 with CSP + token
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        write!(
            stream,
            "GET / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        let mut resp = String::new();
        stream.read_to_string(&mut resp).unwrap();
        assert!(resp.starts_with("HTTP/1.1 200 OK"));
        assert!(resp.contains("Content-Security-Policy:"));
        assert!(resp.contains(&tok));

        // 2. POST /comment with bad token -> 403
        let bad_body = "token=badtoken&text=hello";
        let mut stream2 = TcpStream::connect(("127.0.0.1", port)).unwrap();
        write!(
            stream2,
            "POST /comment HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Length: {}\r\n\r\n{bad_body}",
            bad_body.len()
        )
        .unwrap();
        let mut resp2 = String::new();
        stream2.read_to_string(&mut resp2).unwrap();
        assert!(resp2.starts_with("HTTP/1.1 403 Forbidden"));

        // 3. POST /comment with valid token -> 303 See Other and persisted
        let ok_body = format!("token={tok}&text=Ship+it");
        let mut stream3 = TcpStream::connect(("127.0.0.1", port)).unwrap();
        write!(
            stream3,
            "POST /comment HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nOrigin: http://127.0.0.1:{port}\r\nContent-Length: {}\r\n\r\n{ok_body}",
            ok_body.len()
        )
        .unwrap();
        let mut resp3 = String::new();
        stream3.read_to_string(&mut resp3).unwrap();
        assert!(resp3.starts_with("HTTP/1.1 303 See Other"));

        let comments = read_comments(dir.path(), None).unwrap();
        assert_eq!(comments.len(), 1);
        assert_eq!(comments[0]["text"], "Ship it");

        server.stop();
    }

    #[test]
    fn watch_router_and_c_abi_smoke_test() {
        let dir = tempdir().unwrap();
        let store = Arc::new(InMemoryWatchStore::new());
        store.push_event(WatchEvent {
            seq: 1,
            ts: 100.0,
            job: "job-1".into(),
            kind: "started".into(),
            text: "Run tests".into(),
            ok: None,
        });
        let router = WatchRouter::new(store, dir.path().to_path_buf());

        let html_resp = router.handle(&HttpRequest {
            method: "GET".into(),
            path: "/watch/job-1".into(),
            query: BTreeMap::new(),
            headers: BTreeMap::new(),
            body: Vec::new(),
        });
        assert_eq!(html_resp.status, 200);
        assert!(html_resp.body_utf8().contains("<title>Live watch</title>"));

        let json_resp = router.handle(&HttpRequest {
            method: "GET".into(),
            path: "/watch/job-1.json".into(),
            query: BTreeMap::new(),
            headers: BTreeMap::new(),
            body: Vec::new(),
        });
        assert_eq!(json_resp.status, 200);
        let parsed: Value = serde_json::from_slice(&json_resp.body).unwrap();
        assert_eq!(parsed["title"], "Run tests");
        assert_eq!(parsed["state"], "running");

        // Invalid job ID with path traversal fails closed with 404
        let bad = router.handle(&HttpRequest {
            method: "GET".into(),
            path: "/watch/..%2Fetc".into(),
            query: BTreeMap::new(),
            headers: BTreeMap::new(),
            body: Vec::new(),
        });
        assert_eq!(bad.status, 404);

        // C-ABI smoke test
        let req = CString::new(json!({"generate": true}).to_string()).unwrap();
        let ptr = ffi::room_validate_token_json(req.as_ptr());
        let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
        ffi::room_free_string(ptr);
        let out: Value = serde_json::from_str(&s).unwrap();
        assert_eq!(out["ok"], true);
        assert_eq!(out["token"].as_str().unwrap().len(), 32);
    }

    #[test]
    fn room_ask_item_focused_and_refused_step_phrasing() {
        let rows = vec![json!({
            "at": "2026-12-19T10:05:00Z",
            "agent": "Milo",
            "step": "delete file",
            "step_id": "st-9",
            "point": [100, 200],
            "outcome": "refused",
            "error": "policy denied",
            "reason": "cleanup"
        })];
        let item = json!({
            "id": "item-1",
            "title": "Temp File",
            "step_id": "st-9"
        });
        let ans = answer("why?", &rows, Some(&item));
        assert!(ans.text.contains("refused: policy denied"));
        assert!(ans.text.contains("Why: cleanup."));
        assert_eq!(ans.point, Some([100.0, 200.0]));
        assert_eq!(ans.item_id, Some(json!("item-1")));

        // Item without matching step falls back to item x/y & reason
        let item_only = json!({
            "id": "pin-7",
            "title": "Draft Card",
            "x": 50,
            "y": 75,
            "reason": "pinned by user",
            "made_by": "Brian"
        });
        let ans2 = answer("why?", &[], Some(&item_only));
        assert!(ans2.text.contains("Brian placed Draft Card."));
        assert!(ans2.text.contains("Why: pinned by user."));
        assert_eq!(ans2.point, Some([50.0, 75.0]));
    }

    #[test]
    fn token_router_rejects_foreign_host_origin_and_oversized_body_and_custom_post() {
        let dir = tempdir().unwrap();
        let mut cfg = RoomServerConfig::default();
        cfg.max_body_bytes = 128;

        let mut router = TokenPageRouter::new_live_edit_room(
            dir.path().to_path_buf(),
            Arc::new(Vec::new),
            cfg,
            8768,
            Some("secret-tok-123".into()),
        )
        .unwrap();

        // Pattern 81: register custom POST route without modifying enum
        router.register_post(
            "/ping",
            Arc::new(|_form| Ok((200, "pong".to_string(), None))),
        );

        let mut host_hdr = BTreeMap::new();
        host_hdr.insert("host".into(), "evil.test:8768".into());
        assert_eq!(
            router
                .handle(&HttpRequest {
                    method: "GET".into(),
                    path: "/".into(),
                    query: BTreeMap::new(),
                    headers: host_hdr,
                    body: Vec::new(),
                })
                .status,
            403
        );

        let mut bad_origin = BTreeMap::new();
        bad_origin.insert("host".into(), "127.0.0.1:8768".into());
        bad_origin.insert("origin".into(), "https://attacker.tld".into());
        assert_eq!(
            router
                .handle(&HttpRequest {
                    method: "POST".into(),
                    path: "/ping".into(),
                    query: BTreeMap::new(),
                    headers: bad_origin,
                    body: b"token=secret-tok-123".to_vec(),
                })
                .status,
            403
        );

        let mut ok_hdrs = BTreeMap::new();
        ok_hdrs.insert("host".into(), "127.0.0.1:8768".into());
        ok_hdrs.insert("origin".into(), "http://127.0.0.1:8768".into());
        // Oversized body -> 413
        assert_eq!(
            router
                .handle(&HttpRequest {
                    method: "POST".into(),
                    path: "/ping".into(),
                    query: BTreeMap::new(),
                    headers: ok_hdrs.clone(),
                    body: vec![b'x'; 200],
                })
                .status,
            413
        );
        // Valid custom POST -> 200 pong
        let ok_resp = router.handle(&HttpRequest {
            method: "POST".into(),
            path: "/ping".into(),
            query: BTreeMap::new(),
            headers: ok_hdrs,
            body: b"token=secret-tok-123".to_vec(),
        });
        assert_eq!(ok_resp.status, 200);
        assert_eq!(ok_resp.body_utf8(), "pong");
    }

    #[test]
    fn standalone_watch_server_writes_port_json_and_serves_stream() {
        let dir = tempdir().unwrap();
        let store = Arc::new(InMemoryWatchStore::new());
        store.push_event(WatchEvent {
            seq: 1,
            ts: 1000.0,
            job: "build_99".into(),
            kind: "started".into(),
            text: "Build release".into(),
            ok: None,
        });
        store.push_event(WatchEvent {
            seq: 2,
            ts: 1001.0,
            job: "build_99".into(),
            kind: "finished".into(),
            text: "Done".into(),
            ok: Some(true),
        });
        store.push_word(WatchEvent {
            seq: 2,
            ts: 1001.0,
            job: String::new(),
            kind: "word".into(),
            text: "ship it".into(),
            ok: None,
        });

        let mut cfg = RoomServerConfig::default();
        cfg.watch_port = 0;
        let srv = start_watch_server(store, dir.path().to_path_buf(), cfg).unwrap();
        let port = srv.port();

        // port.json written cleanly
        let port_doc: Value = serde_json::from_str(
            &std::fs::read_to_string(dir.path().join("watch").join("port.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(port_doc["port"], port);

        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        write!(
            stream,
            "GET /watch/build_99.json?after=1 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        let mut resp = String::new();
        stream.read_to_string(&mut resp).unwrap();
        assert!(resp.starts_with("HTTP/1.1 200 OK"));
        let body = resp.split("\r\n\r\n").nth(1).unwrap();
        let payload: Value = serde_json::from_str(body).unwrap();
        assert_eq!(payload["state"], "finished");
        assert_eq!(payload["events"].as_array().unwrap().len(), 1);
        assert_eq!(payload["words"][0]["text"], "ship it");

        srv.stop();
    }
}
