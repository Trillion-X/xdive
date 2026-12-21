//! CLI runner for `privacy-telemetry-gate`:
//!   privacy-telemetry-gate check-frame  (JSON stdin -> JSON stdout)
//!   privacy-telemetry-gate policy-eval  (JSON stdin -> JSON stdout)
//!   privacy-telemetry-gate redact       (JSON stdin -> JSON stdout)
//!   privacy-telemetry-gate telemetry    (JSON stdin -> JSON stdout)

use privacy_telemetry_gate::{
    privacy_gate_check_frame_json, privacy_gate_free_string, privacy_gate_policy_eval_json,
    privacy_gate_redact_json, privacy_gate_telemetry_op_json,
};
use std::env;
use std::ffi::{CStr, CString};
use std::io::{self, Read};
use std::process::ExitCode;

fn call_c_fn(
    f: unsafe extern "C" fn(*const std::os::raw::c_char) -> *mut std::os::raw::c_char,
) -> ExitCode {
    let mut raw = String::new();
    if let Err(e) = io::stdin().read_to_string(&mut raw) {
        eprintln!("privacy-telemetry-gate: stdin read failed: {e}");
        return ExitCode::from(2);
    }
    let c_in = match CString::new(raw) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("privacy-telemetry-gate: invalid input: {e}");
            return ExitCode::from(2);
        }
    };
    unsafe {
        let ptr = f(c_in.as_ptr());
        let out = CStr::from_ptr(ptr).to_str().unwrap_or("").to_string();
        privacy_gate_free_string(ptr);
        println!("{out}");
    }
    ExitCode::SUCCESS
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("check-frame") => call_c_fn(privacy_gate_check_frame_json),
        Some("policy-eval") => call_c_fn(privacy_gate_policy_eval_json),
        Some("redact") => call_c_fn(privacy_gate_redact_json),
        Some("telemetry") => call_c_fn(privacy_gate_telemetry_op_json),
        _ => {
            eprintln!("usage: privacy-telemetry-gate <check-frame|policy-eval|redact|telemetry>");
            ExitCode::from(2)
        }
    }
}
