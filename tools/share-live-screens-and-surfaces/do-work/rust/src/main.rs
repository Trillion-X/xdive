//! CLI runner for `surface-bridge-engine`:
//!   surface-bridge-engine coords     (JSON stdin -> JSON stdout)
//!   surface-bridge-engine acl        (JSON stdin -> JSON stdout)
//!   surface-bridge-engine translate  (JSON stdin -> JSON stdout)
//!   surface-bridge-engine --signal-url <URL> --room-id <ID> --token <TOK> [--socket <PATH>] [--max-events <N>]

use serde_json::json;
use std::env;
use std::ffi::{CStr, CString};
use std::io::{self, Read};
use std::path::PathBuf;
use std::process::ExitCode;
use surface_bridge_engine::capture_bridge::{
    stream_sse_events, BridgeSessionStateMachine, XdiveOverlaySocketClient,
};
use surface_bridge_engine::config::SurfaceBridgeConfig;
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

fn run_live_bridge(args: &[String]) -> ExitCode {
    let mut signal_url: Option<String> = None;
    let mut room_id: Option<String> = None;
    let mut token: Option<String> = None;
    let mut socket_path: Option<PathBuf> = None;
    let mut max_events: Option<usize> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--signal-url" if i + 1 < args.len() => {
                signal_url = Some(args[i + 1].clone());
                i += 2;
            }
            "--room-id" if i + 1 < args.len() => {
                room_id = Some(args[i + 1].clone());
                i += 2;
            }
            "--token" if i + 1 < args.len() => {
                token = Some(args[i + 1].clone());
                i += 2;
            }
            "--socket" if i + 1 < args.len() => {
                socket_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--max-events" if i + 1 < args.len() => {
                match args[i + 1].parse::<usize>() {
                    Ok(n) => max_events = Some(n),
                    Err(_) => {
                        eprintln!("surface-bridge-engine: invalid --max-events value");
                        return ExitCode::from(2);
                    }
                }
                i += 2;
            }
            other => {
                eprintln!("surface-bridge-engine: unknown argument '{other}'");
                return ExitCode::from(2);
            }
        }
    }

    let (Some(origin_raw), Some(rid), Some(tok)) = (signal_url, room_id, token) else {
        eprintln!("usage: surface-bridge-engine --signal-url <URL> --room-id <ID> --token <TOK> [--socket <PATH>] [--max-events <N>]");
        return ExitCode::from(2);
    };

    let origin = origin_raw.trim_end_matches('/');
    let events_url = format!("{origin}/rooms/{rid}/events");
    let mut sm = match BridgeSessionStateMachine::new(&rid, SurfaceBridgeConfig::default()) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("surface-bridge-engine: {e}");
            return ExitCode::from(1);
        }
    };
    let sock_client = XdiveOverlaySocketClient::new(socket_path, 2000);

    let stream_res = stream_sse_events(&events_url, Some(&tok), max_events, |ev_name, data| {
        match sm.handle_event(ev_name, data, None) {
            Ok(out) => {
                if out.revoked {
                    println!("{}", json!({ "revoked": true, "room_id": rid }));
                    return false;
                }
                if ev_name == "room.snapshot" {
                    println!(
                        "{}",
                        json!({
                            "connected": true,
                            "room_id": rid,
                            "surfaces": out.surfaces.unwrap_or_default(),
                        })
                    );
                } else if let Some(ref translated) = out.translated {
                    let results = sock_client.dispatch_translated(translated).unwrap_or_default();
                    println!(
                        "{}",
                        json!({
                            "dispatched": true,
                            "surface_id": translated.surface_id,
                            "actor_id": translated.actor_id,
                            "kind": translated.kind,
                            "draw_lines": translated.draw_lines,
                            "results": results,
                        })
                    );
                }
                true
            }
            Err(e) => {
                eprintln!("surface-bridge-engine: event error: {e}");
                true
            }
        }
    });

    match stream_res {
        Ok(_) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("surface-bridge-engine: stream failed: {e}");
            ExitCode::from(1)
        }
    }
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
        Some(flag) if flag.starts_with("--") => run_live_bridge(&args),
        _ => {
            eprintln!("usage: surface-bridge-engine <coords|acl|translate|classify-origin|resolve-origin|invite-url|validate-invite-url|--signal-url ...>");
            ExitCode::from(2)
        }
    }
}
