//! Native arm64 Rust engine for Wave 2B:
//! - WorkerMailbox & Coalescing State Machine (`wake_mailbox_op_json`)
//! - Hearing Presence / Targeting / Shared-Thread Deduplication / Anonymous-MCP Policy (`hearing_roster_op_json`)
//! - Safe C-ABI string lifecycle (`wake_hearing_free_string`)

pub mod hearing;
pub mod mailbox;

use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

fn ffi_dispatch<F>(input: *const c_char, handler: F) -> *mut c_char
where
    F: FnOnce(&Value) -> Value,
{
    let out = if input.is_null() {
        json!({"ok": false, "error": "null input pointer"})
    } else {
        match unsafe { CStr::from_ptr(input) }.to_str() {
            Ok(raw) => match serde_json::from_str::<Value>(raw) {
                Ok(req) => handler(&req),
                Err(e) => json!({"ok": false, "error": format!("invalid json: {e}")}),
            },
            Err(e) => json!({"ok": false, "error": format!("invalid utf8: {e}")}),
        }
    };
    let serialized = serde_json::to_string(&out)
        .unwrap_or_else(|_| r#"{"ok":false,"error":"serialization failed"}"#.to_string());
    CString::new(serialized)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul byte in output"}"#).unwrap())
        .into_raw()
}

/// Execute a JSON WorkerMailbox & Coalescing operation. Caller frees returned C string
/// with `wake_hearing_free_string`.
#[no_mangle]
pub extern "C" fn wake_mailbox_op_json(input: *const c_char) -> *mut c_char {
    ffi_dispatch(input, mailbox::handle_mailbox_op)
}

/// Execute a JSON Hearing Presence / Targeting / Deduplication operation. Caller frees
/// returned C string with `wake_hearing_free_string`.
#[no_mangle]
pub extern "C" fn hearing_roster_op_json(input: *const c_char) -> *mut c_char {
    ffi_dispatch(input, hearing::handle_hearing_op)
}

/// Free a C string previously returned by `wake_mailbox_op_json` or `hearing_roster_op_json`.
#[no_mangle]
pub extern "C" fn wake_hearing_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[cfg(test)]
mod ffi_tests {
    use super::*;

    fn call_ffi(fn_ptr: extern "C" fn(*const c_char) -> *mut c_char, req: Value) -> Value {
        let c_in = CString::new(serde_json::to_string(&req).unwrap()).unwrap();
        let out_ptr = fn_ptr(c_in.as_ptr());
        assert!(!out_ptr.is_null());
        let raw = unsafe { CStr::from_ptr(out_ptr) }.to_str().unwrap().to_string();
        wake_hearing_free_string(out_ptr);
        serde_json::from_str(&raw).unwrap()
    }

    #[test]
    fn ffi_mailbox_and_hearing_roundtrip() {
        call_ffi(wake_mailbox_op_json, json!({"op": "reset"}));
        let r = call_ffi(
            wake_mailbox_op_json,
            json!({"op": "set_worker_busy", "chat": "ffi-w1", "busy": true, "now_ms": 100}),
        );
        assert_eq!(r["ok"], true);
        assert_eq!(r["snapshot"]["in_flight"], true);
        call_ffi(wake_mailbox_op_json, json!({"op": "reset", "chat": "ffi-w1"}));

        let h = call_ffi(
            hearing_roster_op_json,
            json!({
                "op": "anonymous_mcp_fallback_policy",
                "policy": "fallback_only",
                "listeners": [
                    {"client": "mcp_11223344aabbccdd", "present": 1, "active": 10.0},
                    {"client": "c1#alpha", "chosen": "Alpha", "listens": true, "active": 10.0}
                ]
            }),
        );
        assert_eq!(h["ok"], true);
        assert_eq!(h["kept_clients"], json!(["c1#alpha"]));
        assert_eq!(h["filtered_anonymous"], json!(["mcp_11223344aabbccdd"]));
    }
}
