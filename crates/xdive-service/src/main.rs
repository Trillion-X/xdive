//! CLI entrypoint for `xdive-service`.
//!
//! Example:
//! ```sh
//! xdive-service \
//!   --socket ~/.xdive/control-8765.sock \
//!   --http-port 8766 \
//!   --auto-approve-rules ~/.xdive/auto-approve-rules.json
//! ```

use std::io::Read;
use std::os::fd::IntoRawFd;
use std::os::raw::c_int;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicI32, Ordering};
use std::thread;
use xdive_service::state::{ServiceConfig, SERVICE_NAME, SERVICE_VERSION};
use xdive_service::ServiceHandle;

const SIGINT: c_int = 2;
const SIGTERM: c_int = 15;

/// Whoever writes here ends the service. It sleeps until then.
static STOP: AtomicI32 = AtomicI32::new(-1);

extern "C" {
    fn signal(sig: c_int, handler: extern "C" fn(c_int)) -> usize;
}

extern "C" fn stop(_sig: c_int) {
    // Runs in the middle of anything, so it may do no more than this.
    unsafe { libc::write(STOP.load(Ordering::Acquire), [0u8].as_ptr().cast(), 1) };
}

fn print_usage() {
    eprintln!(
        "{SERVICE_NAME} {SERVICE_VERSION}\n\
         Standalone native arm64 Rust control-socket & loopback HTTP core server for xdive.\n\n\
         USAGE:\n\
           {SERVICE_NAME} [OPTIONS]\n\
           {SERVICE_NAME} tools        What an AI can do here from its shell\n\n\
         OPTIONS:\n\
           --socket <path>               Unix control socket path (default: ~/.xdive/control-8765.sock)\n\
           --http-host <addr>            Loopback HTTP bind host (default: 127.0.0.1)\n\
           --http-port <port>            Loopback HTTP bind port, 0 for ephemeral (default: 8766)\n\
           --auto-approve-rules <path>   Path to auto-approve-rules.json (default: ~/.xdive/auto-approve-rules.json)\n\
           --wake-engine-dylib <path>    Optional explicit path to libwake_hearing_engine.dylib\n\
           --turn-router-dylib <path>    Optional explicit path to libturn_router.dylib\n\
           --action-gate-dylib <path>    Optional explicit path to libaction_gate.dylib\n\
           --space-layer-dylib <path>    Optional explicit path to libspace_layer_engine.dylib\n\
           --marks-engine-dylib <path>   Optional explicit path to libmarks_engine.dylib\n\
           --live-audio-dsp-dylib <path> Optional explicit path to liblive_audio_dsp.dylib\n\
           --speaker-attribution-dylib <path> Optional explicit path to libspeaker_attribution.dylib\n\
           --seat-assigner-dylib <path>  Optional explicit path to libseat_assigner.dylib\n\
           --actor-discovery-dylib <path> Optional explicit path to libactor_discovery.dylib\n\
           --no-native-engines           Disable dynamic dylib loading and use minimal fallback state machines\n\
           --token <secret>              Optional shared control-socket auth token\n\
           --version                     Print version and exit\n\
           -h, --help                    Print help and exit"
    );
}

fn parse_args() -> Result<Option<ServiceConfig>, String> {
    let mut cfg = ServiceConfig::default();
    let mut explicit_socket = false;
    let mut args = std::env::args().skip(1);

    while let Some(arg) = args.next() {
        match arg.as_str() {
            // Compatible with BrainLaunch `serve --host ... --port ...`
            "serve" => {}
            "-h" | "--help" => {
                print_usage();
                return Ok(None);
            }
            "--version" | "-V" => {
                println!("{SERVICE_NAME} {SERVICE_VERSION}");
                return Ok(None);
            }
            "--socket" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--socket requires a path".to_string())?;
                cfg.socket_path = PathBuf::from(val);
                explicit_socket = true;
            }
            "--http-host" | "--host" => {
                cfg.http_host = args
                    .next()
                    .ok_or_else(|| "--http-host requires a host address".to_string())?;
            }
            "--http-port" | "--port" => {
                let raw = args
                    .next()
                    .ok_or_else(|| "--http-port requires a port number".to_string())?;
                cfg.http_port = raw
                    .parse::<u16>()
                    .map_err(|_| format!("invalid --http-port: {raw}"))?;
                if !explicit_socket && cfg.http_port > 0 {
                    let home = std::env::var_os("HOME")
                        .map(PathBuf::from)
                        .unwrap_or_else(|| PathBuf::from("/tmp"));
                    cfg.socket_path = home
                        .join(".xdive")
                        .join(format!("control-{}.sock", cfg.http_port));
                }
            }
            "--screen-layer-dir" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--screen-layer-dir requires a path".to_string())?;
                cfg.screen_layer_dir = Some(PathBuf::from(val));
            }
            "--auto-approve-rules" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--auto-approve-rules requires a path".to_string())?;
                cfg.auto_approve_rules_path = PathBuf::from(val);
            }
            "--wake-engine-dylib" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--wake-engine-dylib requires a path".to_string())?;
                cfg.wake_engine_dylib = Some(PathBuf::from(val));
            }
            "--turn-router-dylib" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--turn-router-dylib requires a path".to_string())?;
                cfg.turn_router_dylib = Some(PathBuf::from(val));
            }
            "--action-gate-dylib" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--action-gate-dylib requires a path".to_string())?;
                cfg.action_gate_dylib = Some(PathBuf::from(val));
            }
            "--space-layer-dylib" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--space-layer-dylib requires a path".to_string())?;
                cfg.space_layer_dylib = Some(PathBuf::from(val));
            }
            "--marks-engine-dylib" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--marks-engine-dylib requires a path".to_string())?;
                cfg.marks_engine_dylib = Some(PathBuf::from(val));
            }
            "--live-audio-dsp-dylib" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--live-audio-dsp-dylib requires a path".to_string())?;
                cfg.live_audio_dsp_dylib = Some(PathBuf::from(val));
            }
            "--speaker-attribution-dylib" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--speaker-attribution-dylib requires a path".to_string())?;
                cfg.speaker_attribution_dylib = Some(PathBuf::from(val));
            }
            "--seat-assigner-dylib" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--seat-assigner-dylib requires a path".to_string())?;
                cfg.seat_assigner_dylib = Some(PathBuf::from(val));
            }
            "--actor-discovery-dylib" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--actor-discovery-dylib requires a path".to_string())?;
                cfg.actor_discovery_dylib = Some(PathBuf::from(val));
            }
            "--no-native-engines" => {
                cfg.enable_native_engines = false;
            }
            "--token" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--token requires a value".to_string())?;
                cfg.token = Some(val);
            }
            other => return Err(format!("unknown argument: {other}")),
        }
    }

    if cfg.screen_layer_url_file.is_none()
        && cfg.http_port > 0
        && std::env::var("XDIVE_SKIP_URL_FILE").as_deref() != Ok("1")
    {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp"));
        cfg.screen_layer_url_file = Some(home.join(".xdive").join("screen-layer-url"));
    }

    // Pop owner token from env once at start (never logged or echoed)
    if let Ok(tok) = std::env::var("XDIVE_OWNER_TOKEN")
        .or_else(|_| std::env::var("FREEFALL_OWNER_TOKEN"))
    {
        if !tok.trim().is_empty() {
            cfg.owner_token = Some(tok);
        }
        std::env::remove_var("XDIVE_OWNER_TOKEN");
        std::env::remove_var("FREEFALL_OWNER_TOKEN");
    }

    Ok(Some(cfg))
}

fn main() {
    // Subcommand: `xdive-service bootstrap (--plan | --apply | --verify | --rollback | --prompt) [OPTIONS]`
    let raw_args: Vec<String> = std::env::args().skip(1).collect();
    if raw_args.first().map(|s| s.as_str()) == Some("bootstrap") {
        let mut mode: Option<&'static str> = None;
        let mut opts = bootstrap_workspace::BootstrapOptions::default();
        let mut txn_id: Option<String> = None;
        let mut force = false;
        let mut iter = raw_args.into_iter().skip(1);
        while let Some(arg) = iter.next() {
            match arg.as_str() {
                "-h" | "--help" => {
                    eprintln!(
                        "{SERVICE_NAME} bootstrap {SERVICE_VERSION}\n\
                         Transactional workspace bootstrapper (--plan, --apply, --verify, --rollback, --prompt).\n\n\
                         USAGE:\n\
                           {SERVICE_NAME} bootstrap (--plan | --apply | --verify | --rollback | --prompt) [OPTIONS]"
                    );
                    return;
                }
                "--plan" => mode = Some("plan"),
                "--apply" | "--auto" => mode = Some("apply"),
                "--verify" => mode = Some("verify"),
                "--rollback" => mode = Some("rollback"),
                "--prompt" => mode = Some("prompt"),
                "--dry-run" => opts.dry_run = true,
                "--force" => force = true,
                "--json" => {}
                "--home" => {
                    if let Some(v) = iter.next() {
                        opts.home = PathBuf::from(v);
                        opts.apps_dirs = vec![PathBuf::from("/Applications"), opts.home.join("Applications")];
                    }
                }
                "--workspace" => {
                    if let Some(v) = iter.next() {
                        opts.workspace = Some(PathBuf::from(v));
                    }
                }
                "--catalog" => {
                    if let Some(v) = iter.next() {
                        opts.catalog_path = Some(PathBuf::from(v));
                    }
                }
                "--service" | "--daemon" => { // OP-W5 compatibility for existing scripts.
                    if let Some(v) = iter.next() {
                        opts.service_binary_override = Some(PathBuf::from(v));
                    }
                }
                "--harnesses" => {
                    if let Some(v) = iter.next() {
                        let list: Vec<String> = v
                            .split(',')
                            .map(|s| s.trim().to_string())
                            .filter(|s| !s.is_empty())
                            .collect();
                        if !list.is_empty() {
                            opts.harnesses = Some(list);
                        }
                    }
                }
                "--plan-hash" => {
                    opts.plan_hash = iter.next();
                }
                "--txn" => {
                    txn_id = iter.next();
                }
                other => {
                    eprintln!("error: unknown bootstrap argument: {other}");
                    std::process::exit(2);
                }
            }
        }
        match mode.unwrap_or("plan") {
            "prompt" => match bootstrap_workspace::load_manifest(opts.manifest_path.as_deref()) {
                Ok((m, _)) => println!("{}", m.ai_setup_prompt),
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(1);
                }
            },
            "plan" => match bootstrap_workspace::plan(&opts) {
                Ok(p) => println!("{}", serde_json::to_string_pretty(&p).unwrap()),
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(1);
                }
            },
            "apply" => match bootstrap_workspace::apply(&opts) {
                Ok(r) => println!("{}", serde_json::to_string_pretty(&r).unwrap()),
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(1);
                }
            },
            "verify" => match bootstrap_workspace::verify(&opts) {
                Ok(r) => {
                    println!("{}", serde_json::to_string_pretty(&r).unwrap());
                    if !r.ok {
                        std::process::exit(1);
                    }
                }
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(1);
                }
            },
            "rollback" => match bootstrap_workspace::rollback(&opts, txn_id.as_deref(), force) {
                Ok(r) => {
                    println!("{}", serde_json::to_string_pretty(&r).unwrap());
                    if !r.ok {
                        std::process::exit(1);
                    }
                }
                Err(e) => {
                    eprintln!("error: {e}");
                    std::process::exit(1);
                }
            },
            _ => unreachable!(),
        }
        return;
    }

    if raw_args.first().is_some_and(|arg| arg == "shelf") {
        if raw_args.len() == 2 && raw_args[1] == "inspect" {
            println!("{}", xdive_service::voice::VoiceRuntime::model_shelf());
            return;
        }
        if raw_args.len() == 4 && raw_args[1] == "sync" {
            match xdive_service::voice::VoiceRuntime::sync_model_shelf(&raw_args[2], &raw_args[3]) {
                Ok(result) => println!("{result}"),
                Err(error) => { eprintln!("{error}"); std::process::exit(1); }
            }
            return;
        }
        eprintln!("usage: xdive-service shelf inspect | sync HTTPS_URL ED25519_PUBLIC_KEY_BASE64");
        std::process::exit(2);
    }

    // Subcommand: `xdive-service speech-model status | install ID | remove ID`
    if raw_args.first().map(|s| s.as_str()) == Some("speech-model") {
        std::process::exit(xdive_service::voice::model_files::run(&raw_args[1..]));
    }

    // Subcommand: `xdive-service mcp [--socket <path>] [--port <port>] [--token <secret>] [--no-present]`
    if raw_args.first().map(|s| s.as_str()) == Some("mcp") {
        let mut mcp_cfg = xdive_service::mcp_stdio::McpStdioConfig::default_from_env();
        let mut iter = raw_args.into_iter().skip(1);
        while let Some(arg) = iter.next() {
            match arg.as_str() {
                "-h" | "--help" => {
                    eprintln!(
                        "{SERVICE_NAME} mcp {SERVICE_VERSION}\n\
                         Native JSON-RPC 2.0 stdio MCP server talking to the live xdive-service control socket.\n\n\
                         USAGE:\n\
                           {SERVICE_NAME} mcp [--socket <path>] [--port <port>] [--token <secret>] [--no-present]"
                    );
                    return;
                }
                "--socket" => {
                    if let Some(val) = iter.next() {
                        mcp_cfg.socket_path = PathBuf::from(val);
                    }
                }
                "--port" => {
                    if let Some(val) = iter.next() {
                        if let Ok(port) = val.parse::<u16>() {
                            let home = std::env::var_os("HOME")
                                .map(PathBuf::from)
                                .unwrap_or_else(|| PathBuf::from("/tmp"));
                            mcp_cfg.socket_path =
                                home.join(".xdive").join(format!("control-{port}.sock"));
                        }
                    }
                }
                "--token" => {
                    mcp_cfg.token = iter.next();
                }
                "--no-present" => {
                    mcp_cfg.hold_present = false;
                }
                _ => {}
            }
        }
        if let Err(e) = xdive_service::mcp_stdio::run_stdio_server(mcp_cfg) {
            eprintln!("error: mcp stdio server failed: {e}");
            std::process::exit(1);
        }
        return;
    }

    // Thin CLI for user-configurable window policy (`xdive-service settings window-policy [get|upsert|remove|reset]`).
    if raw_args.first().map(String::as_str) == Some("settings")
        && raw_args.get(1).map(String::as_str) == Some("window-policy")
    {
        let action = raw_args.get(2).map(String::as_str).unwrap_or("get");
        let mut req = serde_json::Map::new();
        req.insert("action".to_string(), serde_json::json!(action));
        if let Some(arg) = raw_args.get(3) {
            if action == "remove" || action == "delete" {
                req.insert("id".to_string(), serde_json::json!(arg));
            } else if let Ok(val) = serde_json::from_str::<serde_json::Value>(arg) {
                if action == "replace" {
                    req.insert("rules".to_string(), val);
                } else {
                    req.insert("rule".to_string(), val);
                }
            } else {
                eprintln!("error: expected JSON payload for settings window-policy {action}");
                std::process::exit(2);
            }
        }
        let path = xdive_service::window_policy::default_policy_path();
        match xdive_service::window_policy::apply_mutation(&path, &req) {
            Ok((doc, changed)) => {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&serde_json::json!({
                        "ok": true,
                        "changed": changed,
                        "path": path.display().to_string(),
                        "version": doc.version,
                        "rules": doc.rules,
                    }))
                    .unwrap_or_default()
                );
                return;
            }
            Err(e) => {
                eprintln!("error: {e}");
                std::process::exit(1);
            }
        }
    }

    // Thin CLI for user settings (`xdive-service settings list | get [KEY] | set KEY JSON | reset KEY`).
    if raw_args.first().map(String::as_str) == Some("settings") {
        use serde_json::{json, Map, Value};
        let (action, key, value) = match &raw_args[1..] {
            [action] if action == "list" || action == "get" => (action, None, None),
            [action, key] if action == "get" || action == "reset" => (action, Some(key), None),
            [action, key, raw] if action == "set" => match serde_json::from_str::<Value>(raw) {
                Ok(value) => (action, Some(key), Some(value)),
                Err(err) => {
                    eprintln!("settings set expects a JSON value: {err}");
                    std::process::exit(2);
                }
            },
            _ => {
                eprintln!("Usage: xdive-service settings list | get [KEY] | set KEY JSON | reset KEY");
                std::process::exit(2);
            }
        };
        let mut request = Map::from_iter([("action".into(), json!(action))]);
        if let Some(key) = key {
            request.insert("key".into(), json!(key));
        }
        if let Some(value) = value {
            request.insert("value".into(), value);
        }
        let mut config = xdive_service::mcp_stdio::McpStdioConfig::of_the_ai_around();
        if let Some(path) = std::env::var_os("XDIVE_CONTROL_SOCKET").filter(|path| !path.is_empty()) {
            config.socket_path = PathBuf::from(path);
        }
        let context = xdive_service::mcp_stdio::McpSessionContext::new(config);
        match context.call_control("user_settings", &request) {
            Ok(value) => println!("{}", serde_json::to_string_pretty(&value).expect("serializable response")),
            Err(err) => {
                eprintln!("{err}");
                std::process::exit(1);
            }
        }
        return;
    }

    // An AI's tools from its shell: `xdive-service say "Hi"`, and `xdive-service tools` for all of them.
    if raw_args.first().is_some_and(|command| xdive_service::by_hand::knows(command)) {
        std::process::exit(xdive_service::by_hand::run(&raw_args));
    }

    let config = match parse_args() {
        Ok(Some(c)) => c,
        Ok(None) => return,
        Err(msg) => {
            eprintln!("error: {msg}");
            print_usage();
            std::process::exit(2);
        }
    };

    let (tells, mut told) = UnixStream::pair().expect("a line to stop the service");
    STOP.store(tells.into_raw_fd(), Ordering::Release);
    unsafe {
        signal(SIGINT, stop);
        signal(SIGTERM, stop);
    }

    let mut handle = match ServiceHandle::start(config) {
        Ok(h) => h,
        Err(e) => {
            eprintln!("error: failed to start {SERVICE_NAME}: {e}");
            std::process::exit(1);
        }
    };

    for key_name in xdive_service::wake::app_key_names() {
        if std::env::var_os(&key_name).is_some() {
            eprintln!("xdive-service uses {key_name}, from xdive.app (Keychain)");
        }
    }

    if std::env::var("XDIVE_EXIT_WITH_APP").as_deref() == Ok("1")
        || std::env::var("FREEFALL_EXIT_WITH_APP").as_deref() == Ok("1")
    {
        let _ = thread::Builder::new()
            .name("xdive-stdin-eof".to_string())
            .spawn(|| {
                let mut stdin = std::io::stdin();
                let mut buf = [0u8; 64];
                while let Ok(n) = stdin.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                }
                stop(0);
            });
    }

    xdive_service::voice::own_voice::keep_running();
    // Whoever saved their voice talks to their AIs. With plenty of memory, the first thing they say is heard as fast as the next ones.
    let voice = handle.state().voice_runtime();
    if voice.stt_registry().stays_ready() && voice.speaker_gate().knows_a_voice() {
        xdive_service::voice::session_ws::get_ready_to_hear(handle.state(), None);
    }

    let ready = serde_json::json!({
        "event": "ready",
        "service": SERVICE_NAME,
        "version": SERVICE_VERSION,
        "engine": "rust",
        "pid": std::process::id(),
        "socket": handle.socket_path().display().to_string(),
        "http_url": format!("http://{}", handle.http_addr()),
        "ws_session_url": format!("ws://{}/v1/session", handle.http_addr()),
        "auto_approve_rules": handle.state().config().auto_approve_rules_path.display().to_string(),
        "native_engines": handle.state().status_payload()["native_engines"],
    });
    println!("{ready}");

    let _ = told.read_exact(&mut [0u8]);

    handle.stop();
}
