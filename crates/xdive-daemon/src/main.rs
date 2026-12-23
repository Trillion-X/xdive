//! CLI entrypoint for `xdive-daemon`.
//!
//! Example:
//! ```sh
//! xdive-daemon \
//!   --socket ~/.xdive/control-8765.sock \
//!   --http-port 8766 \
//!   --auto-approve-rules ~/.xdive/auto-approve-rules.json
//! ```

use std::os::raw::c_int;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;
use xdive_daemon::state::{DaemonConfig, DAEMON_NAME, DAEMON_VERSION};
use xdive_daemon::DaemonHandle;

const SIGINT: c_int = 2;
const SIGTERM: c_int = 15;

static SIGNAL_STOP: AtomicBool = AtomicBool::new(false);

extern "C" {
    fn signal(sig: c_int, handler: extern "C" fn(c_int)) -> usize;
}

extern "C" fn handle_termination_signal(_sig: c_int) {
    SIGNAL_STOP.store(true, Ordering::SeqCst);
}

fn print_usage() {
    eprintln!(
        "{DAEMON_NAME} {DAEMON_VERSION}\n\
         Standalone native arm64 Rust control-socket & loopback HTTP core server for xdive.\n\n\
         USAGE:\n\
           {DAEMON_NAME} [OPTIONS]\n\n\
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

fn parse_args() -> Result<Option<DaemonConfig>, String> {
    let mut cfg = DaemonConfig::default();
    let mut explicit_socket = false;
    let mut args = std::env::args().skip(1);

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "serve" => {
                // Compatible with BrainLaunch `serve --host ... --port ... --app-provider ...`
            }
            "-h" | "--help" => {
                print_usage();
                return Ok(None);
            }
            "--version" | "-V" => {
                println!("{DAEMON_NAME} {DAEMON_VERSION}");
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
            "--app-provider" => {
                cfg.app_provider = Some(
                    args.next()
                        .ok_or_else(|| "--app-provider requires a provider spec".to_string())?,
                );
            }
            "--stt" | "--stt-language" | "--answer-routes" => {
                let _ = args
                    .next()
                    .ok_or_else(|| format!("{arg} requires a value"))?;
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
    // Subcommand: `xdive-daemon bootstrap (--plan | --apply | --verify | --rollback | --prompt) [OPTIONS]`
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
                        "{DAEMON_NAME} bootstrap {DAEMON_VERSION}\n\
                         Transactional workspace bootstrapper (--plan, --apply, --verify, --rollback, --prompt).\n\n\
                         USAGE:\n\
                           {DAEMON_NAME} bootstrap (--plan | --apply | --verify | --rollback | --prompt) [OPTIONS]"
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
                "--daemon" => {
                    if let Some(v) = iter.next() {
                        opts.daemon_binary_override = Some(PathBuf::from(v));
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

    // Subcommand: `xdive-daemon speech-model status | install ID | remove ID`
    if raw_args.first().map(|s| s.as_str()) == Some("speech-model") {
        std::process::exit(xdive_daemon::voice::model_files::run(&raw_args[1..]));
    }

    // Subcommand: `xdive-daemon mcp [--socket <path>] [--port <port>] [--token <secret>] [--no-present]`
    if raw_args.first().map(|s| s.as_str()) == Some("mcp") {
        let mut mcp_cfg = xdive_daemon::mcp_stdio::McpStdioConfig::default_from_env();
        let mut iter = raw_args.into_iter().skip(1);
        while let Some(arg) = iter.next() {
            match arg.as_str() {
                "-h" | "--help" => {
                    eprintln!(
                        "{DAEMON_NAME} mcp {DAEMON_VERSION}\n\
                         Native JSON-RPC 2.0 stdio MCP server talking to the live xdive-daemon control socket.\n\n\
                         USAGE:\n\
                           {DAEMON_NAME} mcp [--socket <path>] [--port <port>] [--token <secret>] [--no-present]"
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
        if let Err(e) = xdive_daemon::mcp_stdio::run_stdio_server(mcp_cfg) {
            eprintln!("error: mcp stdio server failed: {e}");
            std::process::exit(1);
        }
        return;
    }

    // Subcommand: `xdive-daemon voice-stack <list|set|register> [flags]`
    if raw_args.first().map(|s| s.as_str()) == Some("voice-stack") {
        let mut iter = raw_args.into_iter().skip(1);
        let action = iter.next().unwrap_or_else(|| "list".to_string());
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp"));
        let mut socket_path = home.join(".xdive").join("control-8765.sock");
        let mut payload = serde_json::Map::new();
        while let Some(arg) = iter.next() {
            match arg.as_str() {
                "-h" | "--help" => {
                    eprintln!(
                        "{DAEMON_NAME} voice-stack {DAEMON_VERSION}\n\
                         Inspect, switch, or register Open-DATA voice/STT/TTS engines via the live daemon.\n\n\
                         USAGE:\n\
                           {DAEMON_NAME} voice-stack list [--port 8765]\n\
                           {DAEMON_NAME} voice-stack set [--voice-engine ID] [--stt ID] [--tts ID] [--voice ID] [--base-url URL] [--model ID]\n\
                           {DAEMON_NAME} voice-stack register --kind voice_engine|tts|stt --id ID [--label NAME] [--base-url URL] [--model ID] [--select]"
                    );
                    return;
                }
                "--socket" => {
                    if let Some(val) = iter.next() {
                        socket_path = PathBuf::from(val);
                    }
                }
                "--port" => {
                    if let Some(val) = iter.next() {
                        if let Ok(port) = val.parse::<u16>() {
                            socket_path = home.join(".xdive").join(format!("control-{port}.sock"));
                        }
                    }
                }
                "--kind" => { if let Some(v) = iter.next() { payload.insert("kind".into(), serde_json::Value::String(v)); } }
                "--id" => { if let Some(v) = iter.next() { payload.insert("id".into(), serde_json::Value::String(v)); } }
                "--label" => { if let Some(v) = iter.next() { payload.insert("label".into(), serde_json::Value::String(v)); } }
                "--voice-engine" => { if let Some(v) = iter.next() { payload.insert("voice_engine_id".into(), serde_json::Value::String(v)); } }
                "--stt" => { if let Some(v) = iter.next() { payload.insert("stt_engine_id".into(), serde_json::Value::String(v)); } }
                "--tts" => { if let Some(v) = iter.next() { payload.insert("tts_engine_id".into(), serde_json::Value::String(v)); } }
                "--voice" => { if let Some(v) = iter.next() { payload.insert("tts_voice".into(), serde_json::Value::String(v)); } }
                "--base-url" => { if let Some(v) = iter.next() { payload.insert("base_url".into(), serde_json::Value::String(v)); } }
                "--model" => { if let Some(v) = iter.next() { payload.insert("model".into(), serde_json::Value::String(v)); } }
                "--wire-dialect" => { if let Some(v) = iter.next() { payload.insert("wire_dialect".into(), serde_json::Value::String(v)); } }
                "--spdx" => { if let Some(v) = iter.next() { payload.insert("spdx_license".into(), serde_json::Value::String(v)); } }
                "--select" => { payload.insert("select".into(), serde_json::Value::Bool(true)); }
                _ => {}
            }
        }
        let op = match action.as_str() {
            "list" => "voice_list_stack",
            "set" | "configure" => "voice_configure_stack",
            "register" | "add" => "voice_register_engine",
            other => {
                eprintln!("error: unknown voice-stack action '{other}' (expected list, set, or register)");
                std::process::exit(2);
            }
        };
        payload.insert("op".into(), serde_json::Value::String(op.into()));
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;
        match UnixStream::connect(&socket_path) {
            Ok(mut stream) => {
                let line = format!("{}\n", serde_json::Value::Object(payload));
                if let Err(e) = stream.write_all(line.as_bytes()) {
                    eprintln!("error: write to {}: {e}", socket_path.display());
                    std::process::exit(1);
                }
                let mut reader = BufReader::new(stream);
                let mut resp = String::new();
                if let Err(e) = reader.read_line(&mut resp) {
                    eprintln!("error: read from {}: {e}", socket_path.display());
                    std::process::exit(1);
                }
                println!("{}", resp.trim());
            }
            Err(e) => {
                eprintln!("error: could not connect to {}: {e}", socket_path.display());
                std::process::exit(1);
            }
        }
        return;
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

    unsafe {
        signal(SIGINT, handle_termination_signal);
        signal(SIGTERM, handle_termination_signal);
    }

    let mut handle = match DaemonHandle::start(config) {
        Ok(h) => h,
        Err(e) => {
            eprintln!("error: failed to start {DAEMON_NAME}: {e}");
            std::process::exit(1);
        }
    };

    if let Some(ref spec) = handle.state().config().app_provider {
        eprintln!("xdive-daemon provider={spec}");
    }
    if let Ok(app_keys) = std::env::var("XDIVE_APP_KEYS")
        .or_else(|_| std::env::var("FREEFALL_APP_KEYS"))
    {
        for key_name in app_keys.split(',').map(str::trim).filter(|s| !s.is_empty()) {
            if std::env::var_os(key_name).is_some() {
                eprintln!("xdive-daemon uses {key_name}, from xdive.app (Keychain)");
            }
        }
    }

    if std::env::var("XDIVE_EXIT_WITH_APP").as_deref() == Ok("1")
        || std::env::var("FREEFALL_EXIT_WITH_APP").as_deref() == Ok("1")
    {
        let _ = thread::Builder::new()
            .name("xdive-stdin-eof".to_string())
            .spawn(|| {
                use std::io::Read;
                let mut stdin = std::io::stdin();
                let mut buf = [0u8; 64];
                while let Ok(n) = stdin.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                }
                SIGNAL_STOP.store(true, Ordering::SeqCst);
            });
    }

    xdive_daemon::voice::own_voice::keep_running();

    let ready = serde_json::json!({
        "event": "ready",
        "daemon": DAEMON_NAME,
        "version": DAEMON_VERSION,
        "engine": "rust",
        "pid": std::process::id(),
        "socket": handle.socket_path().display().to_string(),
        "http_url": format!("http://{}", handle.http_addr()),
        "ws_session_url": format!("ws://{}/v1/session", handle.http_addr()),
        "auto_approve_rules": handle.state().config().auto_approve_rules_path.display().to_string(),
        "native_engines": handle.state().status_payload()["native_engines"],
    });
    println!("{ready}");

    while !SIGNAL_STOP.load(Ordering::Acquire) {
        thread::sleep(Duration::from_millis(25));
    }

    handle.stop();
}
