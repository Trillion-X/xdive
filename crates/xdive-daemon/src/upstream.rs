//! Orphan-proof supervisor for the optional upstream Python worker child process.
//!
//! Keeps `stdin` piped so `XDIVE_EXIT_WITH_APP=1` kills Python automatically even if `xdive-daemon`
//! receives `SIGKILL`, inherits `stdout`/`stderr` so logs stay in the same 0600 `brain.log`, and
//! re-injects `XDIVE_OWNER_TOKEN` only into the supervised child's environment.

use serde::Deserialize;
use std::io;
use std::os::raw::c_int;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

const SIGTERM: c_int = 15;

extern "C" {
    fn kill(pid: i32, sig: c_int) -> c_int;
}

#[derive(Debug, Clone, Deserialize)]
pub struct UpstreamCommandSpec {
    pub executable: String,
    #[serde(default)]
    pub arguments: Vec<String>,
}

pub struct UpstreamSupervisor {
    child: Option<Child>,
    stdin_guard: Option<ChildStdin>,
}

impl UpstreamSupervisor {
    pub fn spawn_from_json(
        raw_json: &str,
        owner_token: Option<&str>,
        screen_layer_port: Option<u16>,
    ) -> io::Result<Self> {
        let spec: UpstreamCommandSpec = serde_json::from_str(raw_json)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, format!("invalid XDIVE_UPSTREAM_CMD_JSON: {e}")))?;

        let mut args = spec.arguments.clone();
        let exe_name = std::path::Path::new(&spec.executable)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        if (exe_name == "python" || exe_name.starts_with("python3"))
            && !args.iter().any(|a| a == "-B")
        {
            if let Some(m_idx) = args.iter().position(|a| a == "-m") {
                args.insert(m_idx, "-B".to_string());
            } else {
                args.insert(0, "-B".to_string());
            }
        }

        let mut cmd = Command::new(&spec.executable);
        cmd.args(&args)
            .stdin(Stdio::piped())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit())
            .env("XDIVE_UPSTREAM_WORKER", "1")
            .env("XDIVE_EXIT_WITH_APP", "1")
            .env("FREEFALL_EXIT_WITH_APP", "1")
            .env("PYTHONDONTWRITEBYTECODE", "1")
            .env("XDIVE_SCREEN_LAYER_SKIP_URL_FILE", "1");

        if let Some(sl_port) = screen_layer_port {
            cmd.env("XDIVE_SCREEN_LAYER_PORT", sl_port.to_string());
        }
        if let Some(tok) = owner_token {
            cmd.env("XDIVE_OWNER_TOKEN", tok);
            cmd.env("FREEFALL_OWNER_TOKEN", tok);
        }

        let mut child = cmd.spawn()?;
        let stdin_guard = child.stdin.take();
        Ok(Self {
            child: Some(child),
            stdin_guard,
        })
    }

    pub fn stop(&mut self) {
        // Close piped stdin first so XDIVE_EXIT_WITH_APP=1 wakes immediately.
        let _ = self.stdin_guard.take();
        if let Some(mut child) = self.child.take() {
            let pid = child.id() as i32;
            unsafe {
                let _ = kill(pid, SIGTERM);
            }
            let deadline = Instant::now() + Duration::from_secs(2);
            loop {
                match child.try_wait() {
                    Ok(Some(_)) => return,
                    Ok(None) if Instant::now() < deadline => {
                        thread::sleep(Duration::from_millis(25));
                    }
                    _ => break,
                }
            }
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Drop for UpstreamSupervisor {
    fn drop(&mut self) {
        self.stop();
    }
}
