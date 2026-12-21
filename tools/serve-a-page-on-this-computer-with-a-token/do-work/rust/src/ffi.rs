//! C-ABI JSON-in / JSON-out FFI exports for `token_gated_room` (`cdylib`).

use crate::config::RoomServerConfig;
use crate::error::RoomError;
use crate::http_router::{HttpRequest, TokenPageRouter};
use crate::room_ask::answer;
use crate::room_comments::{keep_comment, read_comment_seeds, read_comments, KeepCommentOptions};
use crate::room_page::build_room_page;
use crate::token::{constant_time_token_eq, generate_token};
use crate::watch::{build_job_payload, default_progress_on, InMemoryWatchStore, WatchEvent};
use serde::Deserialize;
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::PathBuf;
use std::sync::Arc;

fn to_c_string(val: &Value) -> *mut c_char {
    let text = serde_json::to_string(val)
        .unwrap_or_else(|_| r#"{"ok":false,"error":"serialize"}"#.into());
    CString::new(text)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul_byte"}"#).unwrap())
        .into_raw()
}

fn err_json(err: &RoomError) -> Value {
    json!({
        "ok": false,
        "code": err.code_string(),
        "status": err.http_status(),
        "error": err.to_string(),
        "retryable": err.is_retryable(),
        "fatal": err.is_fatal(),
        "remediation": err.remediation(),
    })
}

fn read_input(ptr: *const c_char) -> Result<String, RoomError> {
    if ptr.is_null() {
        return Err(RoomError::InvalidInput {
            reason: "null input pointer".to_string(),
        });
    }
    let cstr = unsafe { CStr::from_ptr(ptr) };
    cstr.to_str()
        .map(str::to_string)
        .map_err(|e| RoomError::InvalidInput {
            reason: format!("invalid utf-8: {e}"),
        })
}

#[derive(Deserialize)]
struct ValidateTokenReq {
    provided: Option<String>,
    expected: Option<String>,
    #[serde(default)]
    generate: bool,
}

#[no_mangle]
pub extern "C" fn room_validate_token_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, RoomError> {
        let raw = read_input(input_json)?;
        let req: ValidateTokenReq = serde_json::from_str(&raw)?;
        if req.generate {
            return Ok(json!({ "ok": true, "token": generate_token() }));
        }
        let matched = constant_time_token_eq(
            req.provided.as_deref().unwrap_or(""),
            req.expected.as_deref().unwrap_or(""),
        );
        Ok(json!({ "ok": true, "valid": matched }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct AskReq {
    #[serde(default)]
    question: String,
    #[serde(default)]
    rows: Vec<Value>,
    item: Option<Value>,
}

#[no_mangle]
pub extern "C" fn room_ask_answer_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, RoomError> {
        let raw = read_input(input_json)?;
        let req: AskReq = serde_json::from_str(&raw)?;
        let ans = answer(&req.question, &req.rows, req.item.as_ref());
        Ok(json!({ "ok": true, "result": ans }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct KeepCommentReq {
    data_dir: String,
    text: String,
    #[serde(default = "default_assistant")]
    recipient: String,
    step_at: Option<String>,
    point: Option<[f64; 2]>,
    seed_db_path: Option<String>,
}

fn default_assistant() -> String {
    "assistant".to_string()
}

#[no_mangle]
pub extern "C" fn room_keep_comment_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, RoomError> {
        let raw = read_input(input_json)?;
        let req: KeepCommentReq = serde_json::from_str(&raw)?;
        let db = req.seed_db_path.map(PathBuf::from);
        let seed = keep_comment(
            &PathBuf::from(req.data_dir),
            &req.text,
            &KeepCommentOptions {
                recipient: &req.recipient,
                step_at: req.step_at.as_deref(),
                point: req.point,
                seed_db_path: db.as_deref(),
                max_comment_chars: None,
            },
        )?;
        Ok(json!({ "ok": true, "result": seed }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ReadCommentsReq {
    data_dir: String,
    day: Option<String>,
}

#[no_mangle]
pub extern "C" fn room_read_comments_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, RoomError> {
        let raw = read_input(input_json)?;
        let req: ReadCommentsReq = serde_json::from_str(&raw)?;
        let rows = read_comments(&PathBuf::from(req.data_dir), req.day.as_deref())?;
        Ok(json!({ "ok": true, "result": rows }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ReadSeedsReq {
    data_dir: String,
    #[serde(default = "default_limit")]
    limit: usize,
    seed_db_path: Option<String>,
}

fn default_limit() -> usize {
    20
}

#[no_mangle]
pub extern "C" fn room_read_comment_seeds_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, RoomError> {
        let raw = read_input(input_json)?;
        let req: ReadSeedsReq = serde_json::from_str(&raw)?;
        let db = req.seed_db_path.map(PathBuf::from);
        let rows = read_comment_seeds(&PathBuf::from(req.data_dir), req.limit, db.as_deref())?;
        Ok(json!({ "ok": true, "result": rows }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct BuildPageReq {
    data_dir: Option<String>,
    token: Option<String>,
    #[serde(default)]
    steps: Vec<Value>,
    comments: Option<Vec<Value>>,
    #[serde(default = "default_hint")]
    serve_hint: String,
}

fn default_hint() -> String {
    "start the local room server".to_string()
}

#[no_mangle]
pub extern "C" fn room_build_page_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, RoomError> {
        let raw = read_input(input_json)?;
        let req: BuildPageReq = serde_json::from_str(&raw)?;
        let dir = req.data_dir.map(PathBuf::from);
        let html = build_room_page(
            dir.as_deref(),
            req.token.as_deref(),
            &req.steps,
            req.comments.as_deref(),
            &req.serve_hint,
        )?;
        Ok(json!({ "ok": true, "html": html }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct DispatchHttpReq {
    data_dir: String,
    port: u16,
    token: String,
    #[serde(default)]
    steps: Vec<Value>,
    request: HttpRequest,
}

#[no_mangle]
pub extern "C" fn room_dispatch_http_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, RoomError> {
        let raw = read_input(input_json)?;
        let req: DispatchHttpReq = serde_json::from_str(&raw)?;
        let steps = req.steps;
        let router = TokenPageRouter::new_live_edit_room(
            PathBuf::from(req.data_dir),
            Arc::new(move || steps.clone()),
            RoomServerConfig::default(),
            req.port,
            Some(req.token),
        )?;
        let resp = router.handle(&req.request);
        Ok(json!({
            "ok": true,
            "response": {
                "status": resp.status,
                "content_type": resp.content_type,
                "headers": resp.headers,
                "body": resp.body_utf8(),
            }
        }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct WatchPayloadReq {
    data_dir: String,
    job: String,
    #[serde(default)]
    after: i64,
    #[serde(default)]
    events: Vec<WatchEvent>,
    #[serde(default)]
    words: Vec<WatchEvent>,
}

#[no_mangle]
pub extern "C" fn room_watch_payload_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, RoomError> {
        let raw = read_input(input_json)?;
        let req: WatchPayloadReq = serde_json::from_str(&raw)?;
        let store = InMemoryWatchStore::new();
        for ev in req.events {
            store.push_event(ev);
        }
        for w in req.words {
            store.push_word(w);
        }
        let payload = build_job_payload(
            &store,
            &PathBuf::from(req.data_dir),
            &req.job,
            req.after,
            default_progress_on,
        );
        Ok(json!({ "ok": true, "result": payload }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[no_mangle]
pub extern "C" fn room_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}
