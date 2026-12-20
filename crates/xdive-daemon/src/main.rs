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
           --upstream-http <host:port>   Optional upstream HTTP backend for unported routes\n\
           --upstream-socket <path>      Optional upstream Unix control socket for unported ops\n\
           --wake-engine-dylib <path>    Optional explicit path to libwake_hearing_engine.dylib\n\
           --turn-router-dylib <path>    Optional explicit path to libturn_router.dylib\n\
           --action-gate-dylib <path>    Optional explicit path to libaction_gate.dylib\n\
           --space-layer-dylib <path>    Optional explicit path to libspace_layer_engine.dylib\n\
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
            "--upstream-http" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--upstream-http requires host:port".to_string())?;
                cfg.upstream_http = Some(val);
            }
            "--upstream-socket" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--upstream-socket requires a path".to_string())?;
                cfg.upstream_socket = Some(PathBuf::from(val));
            }
            "--upstream-screen-layer-http" => {
                let val = args
                    .next()
                    .ok_or_else(|| "--upstream-screen-layer-http requires host:port".to_string())?;
                cfg.upstream_screen_layer_http = Some(val);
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

    if cfg.upstream_http.is_none() {
        if let Ok(val) = std::env::var("XDIVE_UPSTREAM_HTTP") {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                cfg.upstream_http = Some(trimmed.to_string());
            }
        }
    }
    if cfg.upstream_socket.is_none() {
        if let Ok(val) = std::env::var("XDIVE_UPSTREAM_SOCKET") {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                cfg.upstream_socket = Some(PathBuf::from(trimmed));
            }
        } else if let Some(ref http_addr) = cfg.upstream_http {
            if let Some((_, port_str)) = http_addr.rsplit_once(':') {
                if let Ok(port) = port_str.parse::<u16>() {
                    let home = std::env::var_os("HOME")
                        .map(PathBuf::from)
                        .unwrap_or_else(|| PathBuf::from("/tmp"));
                    cfg.upstream_socket =
                        Some(home.join(".xdive").join(format!("control-{port}.sock")));
                }
            }
        }
    }

    if cfg.upstream_screen_layer_http.is_none() {
        if let Ok(val) = std::env::var("XDIVE_UPSTREAM_SCREEN_LAYER_HTTP") {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                cfg.upstream_screen_layer_http = Some(trimmed.to_string());
            }
        }
    }
    if cfg.upstream_cmd_json.is_none() {
        if let Ok(val) = std::env::var("XDIVE_UPSTREAM_CMD_JSON") {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                cfg.upstream_cmd_json = Some(trimmed.to_string());
            }
            std::env::remove_var("XDIVE_UPSTREAM_CMD_JSON");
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
