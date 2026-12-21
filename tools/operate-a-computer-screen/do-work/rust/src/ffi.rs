//! C-ABI JSON-in / JSON-out FFI surface for `screen-ops-gate`.

use crate::contracts::{
    plan_events, press_ref, AxElement, DisplayMapping, HeldState, InputCommand,
};
use crate::errors::{ScreenOpsError, ScreenOpsErrorCode};
use crate::escalation::{EscalationPolicy, EscalationTracker};
use crate::fault_to_patch::{FaultToPatchOracleLoop, PatchAttemptRequest};
use crate::no_global_input_gate::NoGlobalInputGate;
use serde::Deserialize;
use serde_json::json;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

/// C-ABI callback type for binding a signed live OS AXPress implementation (e.g., `XdiveClient/AX.swift`).
pub type LiveAxPressCallback = unsafe extern "C" fn(ref_id: *const c_char) -> bool;

static LIVE_AX_PRESS_CB: AtomicUsize = AtomicUsize::new(0);

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul_byte"}"#).unwrap())
        .into_raw()
}

fn ffi_catch<F: FnOnce() -> *mut c_char>(f: F) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(f))
        .unwrap_or_else(|_| to_c_string(r#"{"ok":false,"error":"internal_panic"}"#.to_string()))
}

fn ffi_catch_void<F: FnOnce()>(f: F) {
    let _ = catch_unwind(AssertUnwindSafe(f));
}

/// Register (or clear with `None`) a live OS AXPress callback from the signed host client.
#[no_mangle]
pub extern "C" fn screen_ops_register_ax_press_callback(cb: Option<LiveAxPressCallback>) {
    ffi_catch_void(|| {
        let addr = cb.map(|f| f as usize).unwrap_or(0);
        LIVE_AX_PRESS_CB.store(addr, Ordering::SeqCst);
    });
}

unsafe fn parse_c_json<T: for<'de> Deserialize<'de>>(ptr: *const c_char) -> Result<T, String> {
    if ptr.is_null() {
        return Err("null_input".to_string());
    }
    let raw = CStr::from_ptr(ptr)
        .to_str()
        .map_err(|_| "invalid_utf8".to_string())?;
    serde_json::from_str(raw).map_err(|e| format!("invalid_json: {e}"))
}

#[derive(Deserialize)]
struct CheckNoGlobalInputReq {
    isolation_mode: String,
    #[serde(default)]
    mechanisms: Vec<String>,
    #[serde(default)]
    policy_path: Option<PathBuf>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `screen_ops_free_string`.
#[no_mangle]
pub unsafe extern "C" fn screen_ops_check_no_global_input_json(
    req_json: *const c_char,
) -> *mut c_char {
    ffi_catch(|| {
        let req: CheckNoGlobalInputReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let gate = match NoGlobalInputGate::new(None, req.policy_path.as_deref()) {
            Ok(g) => g,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        match gate.check_action(&req.isolation_mode, &req.mechanisms) {
            Ok(res) => to_c_string(json!({ "ok": true, "result": res }).to_string()),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct CheckCandidateReq {
    candidate_id: String,
    #[serde(default)]
    store_path: Option<PathBuf>,
    #[serde(default)]
    policy_path: Option<PathBuf>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `screen_ops_free_string`.
#[no_mangle]
pub unsafe extern "C" fn screen_ops_check_candidate_host_run_json(
    req_json: *const c_char,
) -> *mut c_char {
    ffi_catch(|| {
        let req: CheckCandidateReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let gate = match NoGlobalInputGate::new(req.store_path, req.policy_path.as_deref()) {
            Ok(g) => g,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        match gate.check_candidate_for_host_run(&req.candidate_id) {
            Ok(res) => to_c_string(json!({ "ok": true, "result": res }).to_string()),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct FaultPatchReq {
    #[serde(flatten)]
    attempt: PatchAttemptRequest,
    #[serde(default)]
    store_path: Option<PathBuf>,
    #[serde(default)]
    policy_path: Option<PathBuf>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `screen_ops_free_string`.
#[no_mangle]
pub unsafe extern "C" fn screen_ops_fault_patch_attempt_json(
    req_json: *const c_char,
) -> *mut c_char {
    ffi_catch(|| {
        let req: FaultPatchReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let mut ctrl = match FaultToPatchOracleLoop::new(req.store_path, req.policy_path.as_deref())
        {
            Ok(c) => c,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let ep_id = req.attempt.episode_id.clone();
        match ctrl.record_patch_attempt(req.attempt) {
            Ok(step) => {
                let summary = ctrl.episode_summary(&ep_id);
                to_c_string(
                    json!({
                        "ok": true,
                        "step": step,
                        "summary": summary,
                        "digest": ctrl.digest(),
                    })
                    .to_string(),
                )
            }
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct VerifyFootprintReq {
    claimed_kb: f64,
    measured_kb: f64,
    #[serde(default)]
    policy_path: Option<PathBuf>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `screen_ops_free_string`.
#[no_mangle]
pub unsafe extern "C" fn screen_ops_verify_footprint_json(
    req_json: *const c_char,
) -> *mut c_char {
    ffi_catch(|| {
        let req: VerifyFootprintReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let ctrl = match FaultToPatchOracleLoop::new(None, req.policy_path.as_deref()) {
            Ok(c) => c,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        match ctrl.verify_footprint_claim(req.claimed_kb, req.measured_kb) {
            Ok(res) => to_c_string(json!({ "ok": true, "result": res }).to_string()),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct EscalationEvalReq {
    failures: Vec<EscalationFailureItem>,
    #[serde(default)]
    policy_path: Option<PathBuf>,
}

#[derive(Deserialize)]
struct EscalationFailureItem {
    step_id: String,
    summary: String,
    reason: String,
    verify_elapsed_ms: u64,
    now_ms: u64,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `screen_ops_free_string`.
#[no_mangle]
pub unsafe extern "C" fn screen_ops_evaluate_escalation_json(
    req_json: *const c_char,
) -> *mut c_char {
    ffi_catch(|| {
        let req: EscalationEvalReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let pol = match EscalationPolicy::load_default_or_path(req.policy_path.as_deref()) {
            Ok(p) => p,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let mut tracker = match EscalationTracker::new(pol) {
            Ok(t) => t,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let mut last = None;
        for f in req.failures {
            last = Some(tracker.record_failure(
                f.step_id,
                f.summary,
                f.reason,
                f.verify_elapsed_ms,
                f.now_ms,
            ));
        }
        to_c_string(json!({ "ok": true, "decision": last }).to_string())
    })
}

#[derive(Deserialize)]
struct PlanEventsReq {
    command: InputCommand,
    #[serde(default)]
    mapping: Option<DisplayMapping>,
    #[serde(default)]
    held: HeldState,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `screen_ops_free_string`.
#[no_mangle]
pub unsafe extern "C" fn screen_ops_plan_events_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let mut req: PlanEventsReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        match plan_events(&req.command, req.mapping.as_ref(), &mut req.held) {
            Ok(events) => to_c_string(
                json!({
                    "ok": true,
                    "events": events,
                    "held": req.held,
                })
                .to_string(),
            ),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct PressRefReq {
    element: AxElement,
    #[serde(default)]
    allow_coordinate_fallback: bool,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `screen_ops_free_string`.
/// Fails closed with `E2006` (`ax_backend_unavailable`) unless a real OS AXPress callback has been
/// registered via `screen_ops_register_ax_press_callback` — NEVER fakes success.
#[no_mangle]
pub unsafe extern "C" fn screen_ops_press_ref_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: PressRefReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        if req.allow_coordinate_fallback {
            let err = ScreenOpsError::new(
                ScreenOpsErrorCode::GlobalCoordinateClickExcluded,
                "global_coordinate_click_excluded",
                "Global coordinate clicks are excluded under the V75-C AX ref-press path.",
            );
            return to_c_string(json!({ "ok": false, "error": err }).to_string());
        }
        if req
            .element
            .ref_id
            .as_deref()
            .is_none_or(|s| s.trim().is_empty())
        {
            return to_c_string(
                json!({ "ok": true, "result": { "ok": false, "reason": "missing_ref" } })
                    .to_string(),
            );
        }
        let cb_addr = LIVE_AX_PRESS_CB.load(Ordering::SeqCst);
        if cb_addr == 0 {
            let err = ScreenOpsError::new(
                ScreenOpsErrorCode::AxBackendUnavailable,
                "ax_backend_unavailable",
                "No live OS AXPress callback is bound; fake FFI simulation is refused fail-closed.",
            );
            return to_c_string(json!({ "ok": false, "error": err }).to_string());
        }
        let cb: LiveAxPressCallback = std::mem::transmute(cb_addr);
        match press_ref(&req.element, false, |ref_id| {
            CString::new(ref_id)
                .map(|c| cb(c.as_ptr()))
                .unwrap_or(false)
        }) {
            Ok(res) => to_c_string(json!({ "ok": true, "result": res }).to_string()),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

/// # Safety
/// `ptr` must have been returned by one of `screen_ops_*_json` functions in this library.
#[no_mangle]
pub unsafe extern "C" fn screen_ops_free_string(ptr: *mut c_char) {
    ffi_catch_void(|| {
        if !ptr.is_null() {
            drop(CString::from_raw(ptr));
        }
    });
}

#[cfg(test)]
mod ffi_panic_tests {
    use super::*;

    #[test]
    fn ffi_catch_traps_panic_and_returns_structured_json() {
        let ptr = ffi_catch(|| panic!("boom"));
        let resp = unsafe { CStr::from_ptr(ptr).to_str().unwrap().to_string() };
        unsafe { screen_ops_free_string(ptr) };
        assert_eq!(resp, r#"{"ok":false,"error":"internal_panic"}"#);
    }
}
