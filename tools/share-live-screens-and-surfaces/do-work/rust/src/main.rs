//! CLI runner for `surface-bridge-engine` (JSON on stdin, JSON on stdout):
//!   surface-bridge-engine coords | acl | translate | classify-origin | resolve-origin | invite-url | validate-invite-url
//! The live room runs inside `xdive-service`, which uses this crate as a library.

use std::env;
use std::ffi::{CStr, CString};
use std::io::{self, Read};
use std::process::ExitCode;
use surface_bridge_engine::{
    surface_bridge_acl_json, surface_bridge_build_invite_url_json,
    surface_bridge_classify_origin_json, surface_bridge_coords_json, surface_bridge_free_string,
    surface_bridge_resolve_origin_json, surface_bridge_translate_json,
    surface_bridge_validate_invite_url_json,
};

fn read_stdin() -> Result<String, String> {
    let mut raw = String::new();
    io::stdin()
        .read_to_string(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    Ok(raw)
}

fn call_c_fn(
    f: unsafe extern "C" fn(*const std::os::raw::c_char) -> *mut std::os::raw::c_char,
) -> ExitCode {
    let raw = match read_stdin() {
        Ok(s) => s,
        Err(e) => {
            eprintln!("surface-bridge-engine: {e}");
            return ExitCode::from(2);
        }
    };
    let c_in = match CString::new(raw) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("surface-bridge-engine: invalid input: {e}");
            return ExitCode::from(2);
        }
    };
    unsafe {
        let ptr = f(c_in.as_ptr());
        let out = CStr::from_ptr(ptr).to_str().unwrap_or("").to_string();
        surface_bridge_free_string(ptr);
        println!("{out}");
    }
    ExitCode::SUCCESS
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("coords") => call_c_fn(surface_bridge_coords_json),
        Some("acl") => call_c_fn(surface_bridge_acl_json),
        Some("translate") => call_c_fn(surface_bridge_translate_json),
        Some("classify-origin") => call_c_fn(surface_bridge_classify_origin_json),
        Some("resolve-origin") => call_c_fn(surface_bridge_resolve_origin_json),
        Some("invite-url") => call_c_fn(surface_bridge_build_invite_url_json),
        Some("validate-invite-url") => call_c_fn(surface_bridge_validate_invite_url_json),
        _ => {
            eprintln!("usage: surface-bridge-engine <coords|acl|translate|classify-origin|resolve-origin|invite-url|validate-invite-url>");
            ExitCode::from(2)
        }
    }
}
