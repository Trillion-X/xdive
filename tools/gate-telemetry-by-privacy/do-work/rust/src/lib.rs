//! Pure-Rust engine for `tools/gate-telemetry-by-privacy`.
//!
//! Exports clean Rust APIs and C-ABI JSON-in/JSON-out functions (`libprivacy_telemetry_gate.dylib`).

pub mod config;
pub mod errors;
pub mod frame_privacy;
pub mod policy_gate;
pub mod telemetry;

use base64::Engine;
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::PathBuf;

fn into_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{\"error\":true,\"message\":\"nul byte\"}").unwrap())
        .into_raw()
}

fn json_err(msg: &str) -> *mut c_char {
    into_c_string(json!({ "error": true, "message": msg }).to_string())
}

unsafe fn read_c_str(ptr: *const c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("null json pointer".into());
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|e| format!("invalid utf-8: {e}"))
}

fn ffi_guard(f: impl FnOnce() -> *mut c_char) -> *mut c_char {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(ptr) => ptr,
        Err(_) => json_err("internal panic across FFI boundary"),
    }
}

/// C-ABI JSON-in/JSON-out: Check JPEG or raw grayscale frame privacy against allowed window rects.
#[no_mangle]
pub unsafe extern "C" fn privacy_gate_check_frame_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize)]
        struct FrameCheckReq {
            #[serde(default)]
            jpeg_b64: Option<String>,
            #[serde(default)]
            gray: Option<Vec<u8>>,
            #[serde(default)]
            width: u32,
            #[serde(default)]
            height: u32,
            rects: Vec<[i32; 4]>,
            #[serde(default)]
            config: config::FramePrivacyConfig,
        }
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: FrameCheckReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let rects: Vec<frame_privacy::WindowRect> = req
            .rects
            .into_iter()
            .filter_map(frame_privacy::WindowRect::from_array)
            .collect();

        let res = if let Some(ref b64) = req.jpeg_b64 {
            match base64::engine::general_purpose::STANDARD.decode(b64) {
                Ok(bytes) => frame_privacy::decode_jpeg_to_gray(&bytes).and_then(|(g, w, h)| {
                    let mut guard =
                        frame_privacy::FrameGuard::new(rects, Some((w, h)), req.config)?;
                    let ok = guard.evaluate_gray(&g, w, h, 0.0)?;
                    Ok(json!({
                        "ok": ok,
                        "tripped": guard.tripped,
                        "worst": guard.worst,
                        "passed": guard.passed,
                        "blocked": guard.blocked,
                        "held": guard.held,
                    }))
                }),
                Err(e) => Err(errors::PrivacyGateError::new(
                    errors::PrivacyGateErrorCode::InvalidImageData,
                    format!("invalid base64 jpeg: {e}"),
                )),
            }
        } else if let Some(ref gray) = req.gray {
            frame_privacy::FrameGuard::new(rects, Some((req.width, req.height)), req.config)
                .and_then(|mut guard| {
                    let ok = guard.evaluate_gray(gray, req.width, req.height, 0.0)?;
                    Ok(json!({
                        "ok": ok,
                        "tripped": guard.tripped,
                        "worst": guard.worst,
                        "passed": guard.passed,
                        "blocked": guard.blocked,
                        "held": guard.held,
                    }))
                })
        } else {
            Err(errors::PrivacyGateError::new(
                errors::PrivacyGateErrorCode::InvalidImageData,
                "provide either jpeg_b64 or gray+width+height",
            ))
        };

        match res {
            Ok(v) => into_c_string(v.to_string()),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

/// C-ABI JSON-in/JSON-out: Evaluate telemetry privacy policy class & sink allowance.
#[no_mangle]
pub unsafe extern "C" fn privacy_gate_policy_eval_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize)]
        struct PolicyEvalReq {
            surface: String,
            path: String,
            sink: String,
            #[serde(default)]
            headers: BTreeMap<String, String>,
            #[serde(default)]
            policy: Option<policy_gate::TelemetryPrivacyPolicy>,
        }
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: PolicyEvalReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let gate = match policy_gate::TelemetryPrivacyGate::new(req.policy.unwrap_or_default()) {
            Ok(g) => g,
            Err(e) => return into_c_string(e.to_json_value().to_string()),
        };
        let declared = req
            .headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(gate.header_name()))
            .map(|(_, v)| v.as_str());
        let privacy_class = gate.class_of(&req.surface, &req.path, declared);
        let allowed = gate.page_sends(&req.surface, &req.path, &req.headers, &req.sink);
        into_c_string(
            json!({
                "ok": true,
                "privacy_class": privacy_class,
                "sink": req.sink,
                "allowed": allowed,
            })
            .to_string(),
        )
    })
}

/// C-ABI JSON-in/JSON-out: Redact secrets & PII from any JSON payload.
#[no_mangle]
pub unsafe extern "C" fn privacy_gate_redact_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let val: Value = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(e) => return json_err(&format!("invalid json: {e}")),
        };
        let redactor =
            match telemetry::SecretRedactor::from_config(&config::TelemetryConfig::default()) {
                Ok(r) => r,
                Err(e) => return into_c_string(e.to_json_value().to_string()),
            };
        into_c_string(redactor.redact_value(&val).to_string())
    })
}

/// C-ABI JSON-in/JSON-out: Append telemetry events or read a run file.
#[no_mangle]
pub unsafe extern "C" fn privacy_gate_telemetry_op_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize)]
        struct TelemetryOpReq {
            op: String,
            #[serde(default)]
            runs_dir: Option<String>,
            #[serde(default)]
            session_id: Option<String>,
            #[serde(default)]
            path: Option<String>,
            #[serde(default)]
            event_type: Option<String>,
            #[serde(default)]
            fields: Map<String, Value>,
            #[serde(default)]
            config: config::TelemetryConfig,
        }
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: TelemetryOpReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let res: Result<Value, errors::PrivacyGateError> = (|| match req.op.as_str() {
            "append" => {
                let dir = PathBuf::from(req.runs_dir.unwrap_or_else(|| "/tmp/xdive-runs".into()));
                let mut logger =
                    telemetry::TelemetryLogger::new(dir, req.session_id, None, req.config)?;
                let et = req.event_type.as_deref().unwrap_or("event");
                let wrote = logger.event(et, req.fields)?;
                let p = logger.path().map(|p| p.display().to_string());
                logger.close();
                Ok(json!({ "ok": true, "written": wrote, "path": p }))
            }
            "read_run" => {
                let p = PathBuf::from(req.path.unwrap_or_default());
                let rows = telemetry::read_run(&p)?;
                Ok(json!({ "ok": true, "rows": rows }))
            }
            other => Err(errors::PrivacyGateError::new(
                errors::PrivacyGateErrorCode::InvalidConfig,
                format!("unknown telemetry op: {other}"),
            )),
        })();
        match res {
            Ok(v) => into_c_string(v.to_string()),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn privacy_gate_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{FramePrivacyConfig, TelemetryConfig};
    use crate::errors::PrivacyGateErrorCode;
    use crate::frame_privacy::*;
    use crate::policy_gate::{TelemetryPrivacyGate, TelemetryPrivacyPolicy};
    use crate::telemetry::*;
    use image::{ImageBuffer, Rgb};
    use std::io::Cursor;

    fn make_jpeg(w: u32, h: u32, lit_rect: Option<(u32, u32, u32, u32)>) -> Vec<u8> {
        let mut img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_pixel(w, h, Rgb([0, 0, 0]));
        if let Some((x0, y0, x1, y1)) = lit_rect {
            for y in y0..=y1.min(h - 1) {
                for x in x0..=x1.min(w - 1) {
                    img.put_pixel(x, y, Rgb([220, 220, 220]));
                }
            }
        }
        let mut out = Cursor::new(Vec::new());
        img.write_to(&mut out, image::ImageFormat::Jpeg).unwrap();
        out.into_inner()
    }

    #[test]
    fn frame_guard_passes_masked_trips_on_leak_and_stays_tripped() {
        let good = make_jpeg(200, 200, Some((40, 40, 120, 120)));
        let bad = make_jpeg(200, 200, Some((0, 0, 199, 199)));

        let mut guard = FrameGuard::new(
            vec![WindowRect { x: 40, y: 40, w: 80, h: 80 }],
            Some((200, 200)),
            FramePrivacyConfig::default(),
        )
        .unwrap();

        assert!(guard.evaluate_jpeg(&good, 0.0).unwrap());
        assert_eq!(guard.passed, 1);
        assert!(guard.tripped.is_none());

        assert!(!guard.evaluate_jpeg(&bad, 0.1).unwrap());
        assert!(guard.tripped.is_some());
        // Stays tripped even when a good frame arrives later
        assert!(!guard.evaluate_jpeg(&good, 0.2).unwrap());
        assert_eq!(guard.blocked, 2);
    }

    #[test]
    fn frame_guard_fails_closed_on_unknown_size_and_trips_after_hold_timeout() {
        let frame = make_jpeg(160, 120, Some((20, 20, 60, 60)));
        let mut guard = FrameGuard::new(vec![], None, FramePrivacyConfig::default()).unwrap();

        assert!(!guard.evaluate_jpeg(&frame, 10.0).unwrap());
        assert_eq!(guard.unknown, Some((160, 120)));
        assert_eq!(guard.held, 1);
        assert!(guard.tripped.is_none());

        // Still within 2.0s hold window
        assert!(!guard.held_too_long(11.5));
        // Exceeds max_held_s (2.0s) -> trips fail-closed
        assert!(!guard.evaluate_jpeg(&frame, 12.5).unwrap());
        assert!(guard.tripped.is_some());
    }

    #[test]
    fn box_around_and_check_jpeg_fail_closed() {
        let b = box_around(&[WindowRect { x: 100, y: 100, w: 50, h: 40 }], 60, 80).unwrap();
        assert_eq!(b, BoxRect { x0: 40, y0: 20, x1: 210, y1: 220 });

        let clean = make_jpeg(200, 200, Some((50, 50, 100, 100)));
        let leaky = make_jpeg(200, 200, Some((0, 0, 199, 199)));
        let bx = BoxRect { x0: 45, y0: 45, x1: 105, y1: 105 };
        assert!(check_jpeg(&clean, bx, None).is_ok());
        assert_eq!(
            check_jpeg(&leaky, bx, None).unwrap_err().code,
            PrivacyGateErrorCode::FrameLeakDetected
        );
    }

    #[test]
    fn privacy_class_policy_gate_fails_closed_and_strictest_rank_wins() {
        let gate = TelemetryPrivacyGate::new(TelemetryPrivacyPolicy::default()).unwrap();
        // Public site route
        assert_eq!(gate.class_of("site", "/pricing", None), "public");
        assert!(gate.sends("public", "page_events"));
        // Longest prefix wins on app/spaces and app/work/customers
        assert_eq!(gate.class_of("app", "/spaces/123", None), "shared-with-others");
        assert!(!gate.sends("shared-with-others", "page_events"));
        assert!(gate.sends("shared-with-others", "client_health"));
        assert_eq!(gate.class_of("app", "/work/customers/42", None), "customer-scope");
        assert!(!gate.sends("customer-scope", "client_health"));
        // Handler header can make page MORE private, never LESS private
        assert_eq!(gate.class_of("site", "/", Some("customer-scope")), "customer-scope");
        assert_eq!(gate.class_of("app", "/work/customers/42", Some("public")), "customer-scope");
        // Unknown surface or declared class fails closed to unknown (feeds no sink)
        assert_eq!(gate.class_of("mystery", "/foo", None), "unknown");
        assert_eq!(gate.class_of("site", "/", Some("unregistered")), "unknown");
        assert!(!gate.sends("unknown", "server_events"));
    }

    #[test]
    fn telemetry_write_read_disabled_redaction_and_size_rotation() {
        let dir = tempfile::tempdir().unwrap();

        // Disabled logger creates no file
        let mut cfg_off = TelemetryConfig::default();
        cfg_off.enabled = false;
        let mut disabled = TelemetryLogger::new(dir.path().join("runs"), None, None, cfg_off).unwrap();
        assert!(!disabled.event("ignored", Map::new()).unwrap());
        assert!(disabled.path().is_none());

        // Enabled logger with secret/PII redaction + small size cap for rotation test
        let mut cfg = TelemetryConfig::default();
        cfg.max_file_bytes = 220;
        cfg.max_rotated_files = 2;
        let clock = ManualClock::new(1.25);
        let mut t = TelemetryLogger::new(
            dir.path().join("runs"),
            Some("s1".into()),
            Some(Box::new(clock)),
            cfg,
        )
        .unwrap();

        let mut f1 = Map::new();
        f1.insert("ok".into(), Value::Bool(true));
        f1.insert("api_key".into(), Value::String("sk-supersecret123456789012345".into()));
        f1.insert(
            "note".into(),
            Value::String("contact alice@example.com with Bearer tok_abc123456789".into()),
        );
        t.event("start", f1).unwrap();

        // Write more events to force size rotation
        for i in 0..8 {
            let mut f = Map::new();
            f.insert("idx".into(), Value::from(i));
            f.insert("padding".into(), Value::String("x".repeat(60)));
            t.event("step", f).unwrap();
        }
        assert!(t.rotations() >= 2);
        let active_path = t.path().unwrap().to_path_buf();
        t.close();

        // Rotated archive .1.jsonl and .2.jsonl exist, .3.jsonl pruned
        assert!(dir.path().join("runs/s1.1.jsonl").is_file());
        assert!(dir.path().join("runs/s1.2.jsonl").is_file());
        assert!(!dir.path().join("runs/s1.3.jsonl").is_file());

        // Verify redaction on active file and fresh redacted write
        let rows = read_run(&active_path).unwrap();
        assert!(!rows.is_empty());

        let mut t2 = TelemetryLogger::new(
            dir.path().join("runs"),
            Some("s_redact".into()),
            Some(Box::new(ManualClock::new(0.5))),
            TelemetryConfig::default(),
        )
        .unwrap();
        let mut rf = Map::new();
        rf.insert("password".into(), Value::String("hunter2".into()));
        rf.insert("msg".into(), Value::String("email bob@example.org ssn 123-45-6789".into()));
        t2.event("audit", rf).unwrap();
        let p2 = t2.path().unwrap().to_path_buf();
        t2.close();

        let r2 = read_run(&p2).unwrap();
        assert_eq!(r2[0]["password"], "[REDACTED]");
        let msg = r2[0]["msg"].as_str().unwrap();
        assert!(!msg.contains("bob@example.org"));
        assert!(!msg.contains("123-45-6789"));
        assert!(msg.contains("[REDACTED_EMAIL]"));
        assert!(msg.contains("[REDACTED_SSN]"));

        // Broken unterminated final JSONL line test (exact parity with test_privacy_and_telemetry.py)
        let bad_file = dir.path().join("broken.jsonl");
        std::fs::write(&bad_file, b"{\"type\":\"ok\"}\n{\"type\":").unwrap();
        let err = read_run(&bad_file).unwrap_err();
        assert_eq!(err.code, PrivacyGateErrorCode::InvalidJsonRecord);
        assert!(err.unterminated);
        assert_eq!(err.line, Some(2));
    }

    #[test]
    fn c_abi_policy_and_redaction_round_trip() {
        let req = CString::new(
            r#"{"surface":"app","path":"/spaces/room1","sink":"page_events","headers":{}}"#,
        )
        .unwrap();
        unsafe {
            let ptr = privacy_gate_policy_eval_json(req.as_ptr());
            let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
            privacy_gate_free_string(ptr);
            let v: Value = serde_json::from_str(&s).unwrap();
            assert_eq!(v["privacy_class"], "shared-with-others");
            assert_eq!(v["allowed"], false);
        }
    }

    #[test]
    fn hostile_i32_overflow_rects_and_box_never_panic_across_ffi() {
        // Hostile extreme i32 rects via C-ABI FFI + held count exposure
        let gray = vec![0u8; 16 * 16];
        let req_json = json!({
            "gray": gray,
            "width": 16,
            "height": 16,
            "rects": [[2147483640, 0, 100, 100], [-2147483648, 0, 100, 100]],
        })
        .to_string();
        let req = CString::new(req_json).unwrap();
        unsafe {
            let ptr = privacy_gate_check_frame_json(req.as_ptr());
            let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
            privacy_gate_free_string(ptr);
            let v: Value = serde_json::from_str(&s).unwrap();
            assert_eq!(v["ok"], true);
            assert_eq!(v["held"], 0);
        }

        // Hostile extreme BoxRect in lit_outside_gray (i32::MIN .. i32::MAX)
        let frac = lit_outside_gray(
            &vec![200u8; 16 * 16],
            16,
            16,
            BoxRect {
                x0: i32::MIN,
                y0: i32::MIN,
                x1: i32::MAX,
                y1: i32::MAX,
            },
            24,
        )
        .unwrap();
        assert_eq!(frac, 0.0);

        // Policy equal-length route tie-break picks first match
        let mut pol = TelemetryPrivacyPolicy::default();
        pol.routes.push(policy_gate::PrivacyRouteRow {
            surface: "app".into(),
            prefix: "/spaces".into(),
            class: "public".into(),
        });
        let gate = TelemetryPrivacyGate::new(pol).unwrap();
        assert_eq!(gate.class_of("app", "/spaces/abc", None), "shared-with-others");

        // Streaming iter_run works record-by-record
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("stream.jsonl");
        std::fs::write(&p, b"\xef\xbb\xbf{\"type\":\"a\"}\n\n{\"type\":\"b\",\"n\":2}\n").unwrap();
        let collected: Vec<Value> = iter_run(&p).unwrap().collect::<Result<_, _>>().unwrap();
        assert_eq!(collected.len(), 2);
        assert_eq!(collected[0]["type"], "a");
        assert_eq!(collected[1]["n"], 2);
    }
}
