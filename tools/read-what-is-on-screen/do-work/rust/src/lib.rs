//! Pure-Rust native engine for `read-what-is-on-screen`:
//! - `app_notes`: per-app notes CRUD, atomic locked persistence, search/ranking, and exact `AppNotesModel.swift` JSON contract.
//! - `elements`: structured AX element table parsing, formatting, filtering, V76-18b full-table archival, and Pattern 108 ref assignment & diffing.
//! - `config`: DATA-driven `read-data/rules.json` privacy filters and secret redaction.
//! - C ABI JSON-in/JSON-out exports for Swift / Python / service consumers.

pub mod app_notes;
pub mod config;
pub mod elements;
pub mod error;

use crate::app_notes::{AppNotesAnswer, AppNotesStore};
use crate::config::ScreenReadConfig;
use crate::elements::{filtered_read, parse_table, ElementStore, MAX_ELEMENTS, MAX_WAIT_TIMEOUT_MS};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::Path;
use std::sync::OnceLock;
use std::time::Duration;

static GLOBAL_ELEMENT_STORE: OnceLock<ElementStore> = OnceLock::new();

fn global_store() -> &'static ElementStore {
    GLOBAL_ELEMENT_STORE.get_or_init(ElementStore::new)
}

/// Dispatch JSON request for `app_notes` operations.
///
/// Supported `op` values:
/// - `list`, `add`, `remove`, `clear` -> returns exact `AppNotesAnswer` JSON (`ok`, `error`, `app`, `apps`, `enabled`)
/// - `for_app`, `search`, `shown_name_hint`, `choices`
pub fn handle_app_notes_op_json(raw: &str) -> Value {
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => {
            return serde_json::to_value(AppNotesAnswer::err_result(
                format!("invalid JSON: {e}"),
                None,
                BTreeMap::new(),
                true,
            ))
            .unwrap_or_else(|_| json!({"ok": false, "error": "serialize_error"}));
        }
    };

    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("list");
    let enabled = req.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);

    if op == "choices" {
        let own = req.get("own").and_then(|v| v.as_str());
        let running: Vec<(Option<String>, bool)> = req
            .get("running")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .map(|item| {
                        let name = item.get("name").and_then(|v| v.as_str()).map(String::from);
                        let regular = item
                            .get("regular")
                            .and_then(|v| v.as_bool())
                            .unwrap_or(false);
                        (name, regular)
                    })
                    .collect()
            })
            .unwrap_or_default();
        return json!({
            "ok": true,
            "choices": app_notes::running_app_choices(&running, own),
        });
    }

    if op == "shown_name_hint" {
        let app = req.get("app").and_then(|v| v.as_str()).unwrap_or("");
        let running: Vec<(String, String)> = req
            .get("running")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|item| {
                        let b = item.get(0).or_else(|| item.get("bundle"))?.as_str()?;
                        let s = item.get(1).or_else(|| item.get("shown"))?.as_str()?;
                        Some((b.to_string(), s.to_string()))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let hint = app_notes::shown_name_hint(app, &running).map(String::from);
        return json!({ "ok": true, "hint": hint });
    }

    let store = if let Some(p) = req.get("path").and_then(|v| v.as_str()) {
        AppNotesStore::new(p)
    } else if let Some(d) = req.get("data_dir").and_then(|v| v.as_str()) {
        AppNotesStore::in_data_dir(d)
    } else {
        return serde_json::to_value(AppNotesAnswer::err_result(
            "missing required 'path' or 'data_dir'",
            None,
            BTreeMap::new(),
            enabled,
        ))
        .unwrap_or_else(|_| json!({"ok": false}));
    };

    match op {
        "list" | "add" | "remove" | "clear" => {
            let app = req.get("app").and_then(|v| v.as_str());
            let note = req
                .get("note")
                .or_else(|| req.get("line"))
                .and_then(|v| v.as_str());
            let ans = store.run_answer_op(op, app, note, enabled);
            serde_json::to_value(ans).unwrap_or_else(|_| json!({"ok": false}))
        }
        "for_app" => {
            let app = req.get("app").and_then(|v| v.as_str()).unwrap_or("");
            match store.for_app(app) {
                Some((stored, lines)) => json!({
                    "ok": true,
                    "found": true,
                    "app": stored,
                    "lines": lines,
                }),
                None => json!({
                    "ok": true,
                    "found": false,
                    "app": Value::Null,
                    "lines": [],
                }),
            }
        }
        "search" => {
            let query = req.get("query").and_then(|v| v.as_str()).unwrap_or("");
            let limit = req.get("limit").and_then(|v| v.as_u64()).unwrap_or(20) as usize;
            match store.search(query, limit) {
                Ok(hits) => json!({
                    "ok": true,
                    "query": query,
                    "count": hits.len(),
                    "hits": hits,
                }),
                Err(e) => json!({
                    "ok": false,
                    "code": e.code_string(),
                    "error": e.to_string(),
                }),
            }
        }
        other => json!({
            "ok": false,
            "code": "UNKNOWN_OPERATION",
            "error": format!("unknown app_notes op: {other}"),
        }),
    }
}

/// Dispatch JSON request for `elements` and privacy `rules` operations.
pub fn handle_elements_op_json(raw: &str) -> Value {
    let req: Value = match serde_json::from_str(raw) {
        Ok(v) => v,
        Err(e) => {
            return json!({
                "ok": false,
                "code": "INVALID_JSON",
                "error": e.to_string(),
            });
        }
    };

    let op = req.get("op").and_then(|v| v.as_str()).unwrap_or("parse");
    let space = req.get("space").and_then(|v| v.as_str()).unwrap_or("pixels");
    let limit = req
        .get("limit")
        .and_then(|v| v.as_u64())
        .map(|n| n as usize)
        .unwrap_or(MAX_ELEMENTS);

    match op {
        "parse" => {
            let payload = req.get("payload").unwrap_or(&req);
            match parse_table(payload) {
                Ok(table) => json!({
                    "ok": true,
                    "table": table.table,
                    "frame_seq": table.frame_seq,
                    "width": table.width,
                    "height": table.height,
                    "count": table.len(),
                    "total_elements": table.full_elements.len(),
                    "truncated": table.truncated,
                    "lines": table.lines(space, limit),
                    "state_text": table.state_text(40),
                }),
                Err(e) => json!({
                    "ok": false,
                    "code": e.code_string(),
                    "error": e.to_string(),
                }),
            }
        }
        "filtered_read" => {
            let payload = req.get("payload").unwrap_or(&req);
            let queries: Vec<String> = match req.get("query") {
                Some(Value::String(s)) => vec![s.clone()],
                Some(Value::Array(arr)) => arr
                    .iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect(),
                _ => Vec::new(),
            };
            let save_path = req
                .get("save_full_to")
                .and_then(|v| v.as_str())
                .map(Path::new);
            match filtered_read(payload, &queries, space, limit, save_path) {
                Ok(res) => json!({
                    "ok": true,
                    "query": res.query,
                    "lines": res.lines,
                    "matched_ids": res.matched_ids,
                    "total_elements": res.total_elements,
                    "saved_full_path": res.saved_full_path,
                    "formatted": res.format_output(),
                }),
                Err(e) => json!({
                    "ok": false,
                    "code": e.code_string(),
                    "error": e.to_string(),
                }),
            }
        }
        "store_receive" => {
            let payload = req.get("payload").unwrap_or(&req);
            match global_store().receive(payload) {
                Ok(diff) => {
                    let latest = global_store().latest();
                    json!({
                        "ok": true,
                        "received": global_store().received_count(),
                        "replace_gen": global_store().replace_gen(),
                        "frame_seq": latest.as_ref().map(|t| t.frame_seq),
                        "count": latest.as_ref().map(|t| t.len()).unwrap_or(0),
                        "diff": diff,
                    })
                }
                Err(e) => json!({
                    "ok": false,
                    "code": e.code_string(),
                    "error": e.to_string(),
                }),
            }
        }
        "store_wait_for" => {
            let seq = req.get("seq").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
            let width = req.get("width").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
            let height = req.get("height").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
            let timeout_ms = req
                .get("timeout_ms")
                .and_then(|v| v.as_u64())
                .unwrap_or(300)
                .min(MAX_WAIT_TIMEOUT_MS);
            let found = global_store().wait_for(seq, width, height, Duration::from_millis(timeout_ms));
            match found {
                Some(t) => json!({
                    "ok": true,
                    "found": true,
                    "table": t.table,
                    "frame_seq": t.frame_seq,
                    "replace_gen": global_store().replace_gen(),
                    "lines": t.lines(space, limit),
                }),
                None => json!({ "ok": true, "found": false }),
            }
        }
        "store_next_table" => {
            let previous_replace_gen = req
                .get("previous_replace_gen")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            let timeout_ms = req
                .get("timeout_ms")
                .and_then(|v| v.as_u64())
                .unwrap_or(300)
                .min(MAX_WAIT_TIMEOUT_MS);
            match global_store().next_table(previous_replace_gen, Duration::from_millis(timeout_ms)) {
                Some((gen, t)) => json!({
                    "ok": true,
                    "found": true,
                    "replace_gen": gen,
                    "table": t.table,
                    "frame_seq": t.frame_seq,
                    "lines": t.lines(space, limit),
                }),
                None => json!({
                    "ok": true,
                    "found": false,
                    "replace_gen": global_store().replace_gen(),
                }),
            }
        }
        "store_clear" => {
            global_store().clear();
            json!({ "ok": true })
        }
        "redact_secrets" => {
            let cfg = ScreenReadConfig::load_default().unwrap_or_default();
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let bundle = req.get("bundle_id").and_then(|v| v.as_str()).unwrap_or("");
            let title = req.get("title").and_then(|v| v.as_str()).unwrap_or("");
            let url = req.get("url").and_then(|v| v.as_str()).unwrap_or("");
            let skipped = cfg.should_skip_bundle(bundle)
                || cfg.should_skip_title(title)
                || cfg.should_skip_url(url);
            json!({
                "ok": true,
                "skipped": skipped,
                "text": if skipped { String::new() } else { cfg.redact_secrets(text) },
            })
        }
        other => json!({
            "ok": false,
            "code": "UNKNOWN_OPERATION",
            "error": format!("unknown elements op: {other}"),
        }),
    }
}

// ------------------------------------------------------------------ C ABI JSON FFI

fn to_c_string(json: String) -> *mut c_char {
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"nul_byte\"}").unwrap())
        .into_raw()
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `read_screen_free_string`.
#[no_mangle]
pub unsafe extern "C" fn read_screen_app_notes_op_json(req_json: *const c_char) -> *mut c_char {
    let out = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if req_json.is_null() {
            return "{\"ok\":false,\"code\":\"NULL_INPUT\",\"error\":\"null_input\"}".to_string();
        }
        let raw = match CStr::from_ptr(req_json).to_str() {
            Ok(s) => s,
            Err(_) => {
                return "{\"ok\":false,\"code\":\"INVALID_UTF8\",\"error\":\"invalid_utf8\"}"
                    .to_string();
            }
        };
        handle_app_notes_op_json(raw).to_string()
    }))
    .unwrap_or_else(|_| {
        "{\"ok\":false,\"code\":\"INTERNAL_PANIC\",\"error\":\"panic caught at FFI boundary\"}"
            .to_string()
    });
    to_c_string(out)
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `read_screen_free_string`.
#[no_mangle]
pub unsafe extern "C" fn read_screen_elements_op_json(req_json: *const c_char) -> *mut c_char {
    let out = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if req_json.is_null() {
            return "{\"ok\":false,\"code\":\"NULL_INPUT\",\"error\":\"null_input\"}".to_string();
        }
        let raw = match CStr::from_ptr(req_json).to_str() {
            Ok(s) => s,
            Err(_) => {
                return "{\"ok\":false,\"code\":\"INVALID_UTF8\",\"error\":\"invalid_utf8\"}"
                    .to_string();
            }
        };
        handle_elements_op_json(raw).to_string()
    }))
    .unwrap_or_else(|_| {
        "{\"ok\":false,\"code\":\"INTERNAL_PANIC\",\"error\":\"panic caught at FFI boundary\"}"
            .to_string()
    });
    to_c_string(out)
}

/// # Safety
/// `ptr` must be null or a pointer previously returned by `read_screen_*_json`.
#[no_mangle]
pub unsafe extern "C" fn read_screen_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app_notes::{app_key, shown_name_hint, AppNotesStore, MAX_APPS, MAX_LINES};
    use crate::elements::{element_describe, element_names, parse_table, ElementStore};
    use std::path::PathBuf;

    fn temp_dir(name: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "read-what-is-on-screen-test-{name}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn test_rules_config_loads_and_validates() {
        let cfg = ScreenReadConfig::load_default().expect("default rules.json valid");
        assert!(cfg.should_skip_bundle("com.1password.1password"));
        assert!(!cfg.should_skip_bundle("com.apple.TextEdit"));
        assert!(cfg.should_skip_title("My Bank (Incognito)"));
        assert!(cfg.should_skip_url("https://accounts.google.com/signin/v2"));
        let redacted = cfg.redact_secrets("key sk-ant-1234567890abcdefghij123456 end");
        assert!(redacted.contains("[removed]"));
        assert!(!redacted.contains("sk-ant-"));
    }

    #[test]
    fn test_app_notes_crud_limits_matching_and_search() {
        let dir = temp_dir("app-notes");
        let store = AppNotesStore::in_data_dir(&dir);

        assert_eq!(app_key("  Mail.APP "), "mail");
        assert_eq!(app_key("Slack.exe"), "slack");

        let (stored, lines) = store.add("Mail", "Always confirm before sending").unwrap();
        assert_eq!(stored, "Mail");
        assert_eq!(lines, vec!["Always confirm before sending"]);

        let (stored2, lines2) = store
            .add("mail.app", "Use archive instead of delete")
            .unwrap();
        assert_eq!(stored2, "Mail");
        assert_eq!(lines2.len(), 2);

        let found = store.for_app("MAIL.APP").unwrap();
        assert_eq!(found.0, "Mail");
        assert_eq!(found.1.len(), 2);

        // Duplicate rejected
        let dup_err = store.add("Mail", "Always confirm before sending").unwrap_err();
        assert_eq!(dup_err.code_string(), "DUPLICATE_NOTE");

        // Search & rank
        let hits = store.search("archive", 5).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].app, "Mail");

        // Swift JSON contract check
        let ans = store.run_answer_op("list", None, None, true);
        let serialized = serde_json::to_string(&ans).unwrap();
        let parsed: Value = serde_json::from_str(&serialized).unwrap();
        assert_eq!(parsed["ok"], true);
        assert_eq!(parsed["enabled"], true);
        assert_eq!(parsed["apps"]["Mail"].as_array().unwrap().len(), 2);

        // Max lines limit
        for i in 3..=MAX_LINES {
            store.add("Mail", &format!("Note {i}")).unwrap();
        }
        assert_eq!(
            store.add("Mail", "One too many").unwrap_err().code_string(),
            "MAX_LINES_REACHED"
        );

        // Remove and verify file cleanup when empty
        assert_eq!(store.remove("mail.app").unwrap(), Some("Mail".to_string()));
        assert!(store.for_app("Mail").is_none());
        assert!(!store.path.exists());

        // Max apps limit
        for i in 0..MAX_APPS {
            store.add(&format!("App{i}"), "Rule").unwrap();
        }
        assert_eq!(
            store.add("AppOverflow", "Rule").unwrap_err().code_string(),
            "MAX_APPS_REACHED"
        );

        store.clear().unwrap();
        assert!(store.all().unwrap().is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_shown_name_hint_and_choices() {
        let running = vec![
            ("Mail".to_string(), "Courrier".to_string()),
            ("Safari".to_string(), "Safari".to_string()),
        ];
        assert_eq!(shown_name_hint("mail.app", &running), Some("Courrier"));
        assert_eq!(shown_name_hint("Safari", &running), None);

        let raw_choices = vec![
            (Some("Safari".to_string()), true),
            (Some("xdive".to_string()), true),
            (Some("Helper".to_string()), false),
            (Some("safari".to_string()), true),
            (Some("Mail".to_string()), true),
        ];
        assert_eq!(
            app_notes::running_app_choices(&raw_choices, Some("xdive")),
            vec!["Mail".to_string(), "Safari".to_string()]
        );
    }

    #[test]
    fn test_elements_parse_format_filter_save_and_pattern_108_diff() {
        let payload = json!({
            "table": "tbl-1",
            "frame_seq": 5,
            "frame": [1000, 500],
            "elements": [
                {"n": 1, "role": "AXButton", "title": "Se\u{200b}nd", "x": 100, "y": 50, "w": 80, "h": 40, "layer": "dialog"},
                {"n": 2, "role": "AXButton", "title": "Offscreen", "x": 2000, "y": 10, "w": 50, "h": 30},
                {"n": 3, "role": "AXTextField", "placeholder": "Search", "value": "hello", "x": 200, "y": 100, "w": 200, "h": 30}
            ]
        });
        let table = parse_table(&payload).unwrap();
        assert_eq!(table.len(), 2);
        assert!(table.get(2).is_none());
        let el1 = table.get(1).unwrap();
        assert_eq!(el1.title.as_deref(), Some("Send"));
        assert_eq!(element_describe(el1), "button \"Send\"");
        assert_eq!(element_names(el1), vec!["Send"]);

        let px_lines = table.lines("pixels", MAX_ELEMENTS);
        assert_eq!(px_lines[0], "#1 button \"Send\" (in open dialog) @140,70");
        assert_eq!(px_lines[1], "#3 textfield \"Search\" = \"hello\" @300,115");

        let norm_lines = table.lines("norm1000", MAX_ELEMENTS);
        assert!(norm_lines[0].contains("@140,140"));

        // Filtered read + save_full_table
        let dir = temp_dir("elements");
        let full_path = dir.join("full.json");
        let filtered = table
            .filtered_lines(&["search".to_string()], "pixels", 10, Some(&full_path))
            .unwrap();
        assert_eq!(filtered.matched_ids, vec![3]);
        assert!(full_path.is_file());
        assert!(filtered.format_output().contains("[filtered elements: 1/2"));

        // ElementStore receive + unchanged advance + Pattern 108 diff
        let store = ElementStore::new();
        assert!(store.receive(&payload).unwrap().is_none());
        store
            .receive(&json!({
                "unchanged": true,
                "table": "tbl-1",
                "frame_seq": 9,
                "frame": [1000, 500]
            }))
            .unwrap();
        let found = store
            .wait_for(9, 1000, 500, Duration::from_millis(50))
            .unwrap();
        assert_eq!(found.frame_seq, 9);

        let payload2 = json!({
            "table": "tbl-1",
            "frame_seq": 10,
            "frame": [1000, 500],
            "elements": [
                {"n": 1, "role": "AXButton", "title": "Send", "x": 100, "y": 50, "w": 80, "h": 40, "layer": "dialog"},
                {"n": 4, "role": "AXButton", "title": "Cancel", "x": 300, "y": 50, "w": 80, "h": 40}
            ]
        });
        let diff = store.receive(&payload2).unwrap().expect("diff emitted");
        assert_eq!(diff.added.len(), 1);
        assert_eq!(diff.removed.len(), 1);
        assert_eq!(diff.unchanged_count, 1);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_c_abi_ffi_roundtrip() {
        let dir = temp_dir("ffi");
        let req = json!({
            "op": "add",
            "data_dir": dir.to_string_lossy(),
            "app": "Slack",
            "note": "Never send messages without confirmation"
        })
        .to_string();
        let c_req = CString::new(req).unwrap();
        let ptr = unsafe { read_screen_app_notes_op_json(c_req.as_ptr()) };
        assert!(!ptr.is_null());
        let resp = unsafe { CStr::from_ptr(ptr).to_str().unwrap().to_string() };
        unsafe { read_screen_free_string(ptr) };
        let parsed: Value = serde_json::from_str(&resp).unwrap();
        assert_eq!(parsed["ok"], true);
        assert_eq!(parsed["app"], "Slack");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_element_store_next_table_ignores_unchanged_and_wakes_on_put() {
        use std::sync::Arc;
        let store = Arc::new(ElementStore::new());
        let p1 = json!({
            "table": "t1",
            "frame_seq": 1,
            "frame": [800, 600],
            "elements": [{"n": 1, "role": "AXButton", "title": "Go", "x": 10, "y": 10, "w": 50, "h": 30}]
        });
        store.receive(&p1).unwrap();
        let gen1 = store.replace_gen();
        assert_eq!(gen1, 1);

        // `unchanged: true` advances frame_seq but does NOT advance replace_gen.
        store
            .receive(&json!({
                "unchanged": true,
                "table": "t1",
                "frame_seq": 2,
                "frame": [800, 600]
            }))
            .unwrap();
        assert_eq!(store.replace_gen(), gen1);
        assert!(store.next_table(gen1, Duration::from_millis(15)).is_none());

        // A real put() wakes next_table from another thread.
        let store_bg = Arc::clone(&store);
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(15));
            store_bg
                .receive(&json!({
                    "table": "t2",
                    "frame_seq": 3,
                    "frame": [800, 600],
                    "elements": [{"n": 1, "role": "AXButton", "title": "Done", "x": 10, "y": 10, "w": 50, "h": 30}]
                }))
                .unwrap();
        });
        let (gen2, tbl) = store
            .next_table(gen1, Duration::from_millis(500))
            .expect("should wake on put");
        handle.join().unwrap();
        assert_eq!(gen2, 2);
        assert_eq!(tbl.table, "t2");
        assert_eq!(tbl.frame_seq, 3);
    }

    #[test]
    fn test_wait_for_u64_max_timeout_never_panics_across_ffi() {
        let store = ElementStore::new();
        // Empty store returns immediately even with u64::MAX duration (no Instant overflow panic!).
        let none = store.wait_for(5, 1000, 500, Duration::from_millis(u64::MAX));
        assert!(none.is_none());

        // Also verify via C ABI FFI with u64::MAX timeout_ms on empty store.
        let clear_req = CString::new(json!({"op": "store_clear"}).to_string()).unwrap();
        let p_clear = unsafe { read_screen_elements_op_json(clear_req.as_ptr()) };
        unsafe { read_screen_free_string(p_clear) };

        let req = CString::new(
            json!({
                "op": "store_wait_for",
                "seq": 999_999,
                "width": 1000,
                "height": 500,
                "timeout_ms": u64::MAX
            })
            .to_string(),
        )
        .unwrap();
        let ptr = unsafe { read_screen_elements_op_json(req.as_ptr()) };
        assert!(!ptr.is_null());
        let resp = unsafe { CStr::from_ptr(ptr).to_str().unwrap().to_string() };
        unsafe { read_screen_free_string(ptr) };
        let parsed: Value = serde_json::from_str(&resp).unwrap();
        assert_eq!(parsed["ok"], true);
    }
}
