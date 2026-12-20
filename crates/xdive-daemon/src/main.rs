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
           --no-native-engines           Disable dynamic dylib loading and use minimal fallback state machines\n\
           --token <secret>              Optional shared control-socket auth token\n\
           --version                     Print version and exit\n\
           -h, --help                    Print help and exit"
    );
}

fn parse_args() -> Result<Option<DaemonConfig>, String> {
    let mut cfg = DaemonConfig::default();
    let mut args = std::env::args().skip(1);

    while let Some(arg) = args.next() {
        match arg.as_str() {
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
            }
            "--http-host" => {
                cfg.http_host = args
                    .next()
                    .ok_or_else(|| "--http-host requires a host address".to_string())?;
            }
            "--http-port" => {
                let raw = args
                    .next()
                    .ok_or_else(|| "--http-port requires a port number".to_string())?;
                cfg.http_port = raw
                    .parse::<u16>()
                    .map_err(|_| format!("invalid --http-port: {raw}"))?;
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

    let ready = serde_json::json!({
        "event": "ready",
        "daemon": DAEMON_NAME,
        "version": DAEMON_VERSION,
        "pid": std::process::id(),
        "socket": handle.socket_path().display().to_string(),
        "http_url": format!("http://{}", handle.http_addr()),
        "auto_approve_rules": handle.state().config().auto_approve_rules_path.display().to_string(),
        "native_engines": handle.state().status_payload()["native_engines"],
    });
    println!("{ready}");

    while !SIGNAL_STOP.load(Ordering::Acquire) {
        thread::sleep(Duration::from_millis(25));
    }

    handle.stop();
}
