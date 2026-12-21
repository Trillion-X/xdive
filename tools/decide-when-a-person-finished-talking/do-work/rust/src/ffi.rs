//! C-ABI JSON-in / JSON-out FFI surface for `turn-detector`.

use crate::config::SfxHearingConfig;
use crate::dsp::{log_mel, mel_filters};
use crate::errors::{TurnDetectorError, TurnDetectorErrorCode};
use crate::line_join::LineJoin;
use crate::sfx_detector::{score_against_hand_marks, HandMark, SfxFrameDetector, SfxHearingRow};
use crate::smart_turn::{SmartTurnOptions, SmartTurnScorer};
use serde::Deserialize;
use serde_json::json;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;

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
struct ScoreSamplesReq {
    samples: Vec<f32>,
    #[serde(default)]
    config_path: Option<PathBuf>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_detector_free_string`.
#[no_mangle]
pub unsafe extern "C" fn turn_detector_score_samples_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: ScoreSamplesReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let mut scorer = match SmartTurnScorer::new(SmartTurnOptions {
            allow_fallback: true,
            config_path: req.config_path,
            ..Default::default()
        }) {
            Ok(s) => s,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        match scorer.score_samples(&req.samples) {
            Ok(res) => to_c_string(json!({ "ok": true, "result": res }).to_string()),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct LogMelReq {
    samples: Vec<f32>,
    #[serde(default = "default_16k")]
    rate: u32,
}

fn default_16k() -> u32 {
    16_000
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_detector_free_string`.
#[no_mangle]
pub unsafe extern "C" fn turn_detector_log_mel_shape_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: LogMelReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        if req.rate == 0 {
            let err = TurnDetectorError::new(
                TurnDetectorErrorCode::InvalidSampleRate,
                "invalid_sample_rate",
                "rate must be > 0",
            );
            return to_c_string(json!({ "ok": false, "error": err }).to_string());
        }
        let filters = mel_filters(req.rate);
        match log_mel(&req.samples, &filters) {
            Ok(spec) => to_c_string(
                json!({
                    "ok": true,
                    "mels": spec.mels,
                    "frames": spec.frames,
                    "len": spec.data.len(),
                })
                .to_string(),
            ),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct SfxFrameReq {
    samples: Vec<f32>,
    at_ms: f64,
    #[serde(default)]
    policy_path: Option<PathBuf>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_detector_free_string`.
#[no_mangle]
pub unsafe extern "C" fn turn_detector_sfx_frame_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: SfxFrameReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let mut det = match SfxFrameDetector::from_default_or_path(req.policy_path.as_deref()) {
            Ok(d) => d,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let hit = det.process_frame(&req.samples, req.at_ms);
        to_c_string(json!({ "ok": true, "event": hit }).to_string())
    })
}

#[derive(Deserialize)]
struct SfxScoreMarksReq {
    events: Vec<SfxHearingRow>,
    hand_marks: Vec<HandMark>,
    #[serde(default)]
    tolerance_ms: Option<f64>,
    #[serde(default)]
    policy_path: Option<PathBuf>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_detector_free_string`.
#[no_mangle]
pub unsafe extern "C" fn turn_detector_sfx_score_marks_json(
    req_json: *const c_char,
) -> *mut c_char {
    ffi_catch(|| {
        let req: SfxScoreMarksReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let cfg = match SfxHearingConfig::load_default_or_path(req.policy_path.as_deref()) {
            Ok(c) => c,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        match score_against_hand_marks(&req.events, &req.hand_marks, req.tolerance_ms, Some(&cfg)) {
            Ok(score) => to_c_string(json!({ "ok": true, "score": score }).to_string()),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct LineJoinReq {
    window_s: f64,
    held_text: String,
    held_at_s: f64,
    next_text: String,
    query_at_s: f64,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `turn_detector_free_string`.
#[no_mangle]
pub unsafe extern "C" fn turn_detector_line_join_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: LineJoinReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let mut lj = match LineJoin::new(req.window_s) {
            Ok(l) => l,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        lj.hold(req.held_text, vec![], req.held_at_s);
        let wait_s = lj.wait_s(req.query_at_s);
        let (joined, _) = lj.join(&req.next_text, &[]);
        to_c_string(
            json!({
                "ok": true,
                "wait_s": wait_s,
                "joined_text": joined,
            })
            .to_string(),
        )
    })
}

/// # Safety
/// `ptr` must have been returned by one of `turn_detector_*_json` functions in this library.
#[no_mangle]
pub unsafe extern "C" fn turn_detector_free_string(ptr: *mut c_char) {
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
        unsafe { turn_detector_free_string(ptr) };
        assert_eq!(resp, r#"{"ok":false,"error":"internal_panic"}"#);
    }
}
