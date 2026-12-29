//! Native arm64 Rust OS-specific CLI platform descriptor & diagnostics hints.

use serde_json::{json, Value};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy)]
pub struct PlatformSpec {
    pub name: &'static str,
    pub display_unit: &'static str,
    pub brain_start_hint: &'static str,
    pub live_requires_tap_message: Option<&'static str>,
    pub supports_ax_chain: bool,
    pub supports_app_bundle: bool,
    pub supports_app_selection: bool,
}

const WINDOWS: PlatformSpec = PlatformSpec {
    name: "win32",
    display_unit: "px",
    brain_start_hint: "start with xdive serve",
    live_requires_tap_message: Some(
        "Windows live input requires the Esc and user-input hooks. Remove --no-tap.",
    ),
    supports_ax_chain: false,
    supports_app_bundle: false,
    supports_app_selection: false,
};

const MACOS: PlatformSpec = PlatformSpec {
    name: "darwin",
    display_unit: "pt",
    brain_start_hint: "xdive.app starts one by itself; by hand: xdive serve",
    live_requires_tap_message: None,
    supports_ax_chain: true,
    supports_app_bundle: true,
    supports_app_selection: true,
};

const POSIX: PlatformSpec = PlatformSpec {
    name: "posix",
    display_unit: "pt",
    brain_start_hint: "xdive.app starts one by itself; by hand: xdive serve",
    live_requires_tap_message: None,
    supports_ax_chain: true,
    supports_app_bundle: false,
    supports_app_selection: true,
};

pub fn spec_for(platform: Option<&str>) -> PlatformSpec {
    let p = platform.unwrap_or(if cfg!(target_os = "macos") {
        "darwin"
    } else if cfg!(target_os = "windows") {
        "win32"
    } else {
        "posix"
    });
    match p {
        "win32" => WINDOWS,
        "darwin" => MACOS,
        _ => POSIX,
    }
}

pub fn no_model_fix(spec: PlatformSpec) -> &'static str {
    if spec.name == "win32" {
        "No model is reachable. Set $env:OPENROUTER_API_KEY in PowerShell or start Ollama. For an offline demo run xdive run --provider fake:demo --text hi"
    } else {
        "No model is reachable: no API key in the environment and no local server running. Pick one: export OPENROUTER_API_KEY=... (one key, many models), start Ollama (ollama serve), or use your ChatGPT plan: install the Codex CLI, run codex login, then --provider chatgpt:. Using the app instead? Paste the key in xdive.app > Settings > \"Who answers you, and AI keys\"; the app hands it only to the brain it starts, not to this terminal. To try it with no model at all: xdive run --provider fake:demo --text hi"
    }
}

pub fn missing_key_note(spec: PlatformSpec, provider: &str, env_var: &str) -> String {
    if spec.name == "win32" {
        return format!(
            "model {provider} needs {env_var}, which is not set. Tasks will fail until you add {env_var} to your user environment variables and restart both the brain and xdive, or pick another model."
        );
    }
    let mut note = format!(
        "model {provider} needs {env_var}, which is not set: tasks will fail until you export {env_var}=... before starting this brain, or pick another model."
    );
    if spec.supports_app_bundle {
        note.push_str(" Keys saved in xdive.app reach only the brain the app starts");
    }
    note
}

pub fn port_in_use_command(spec: PlatformSpec, port: u16) -> String {
    if spec.name == "win32" {
        format!("netstat -ano | findstr :{port}")
    } else {
        format!("lsof -i :{port}")
    }
}

pub fn adapter_payload(platform: Option<&str>) -> Value {
    let s = spec_for(platform);
    json!({
        "ok": true,
        "name": s.name,
        "display_unit": s.display_unit,
        "brain_start_hint": s.brain_start_hint,
        "live_requires_tap_message": s.live_requires_tap_message,
        "supports_ax_chain": s.supports_ax_chain,
        "supports_app_bundle": s.supports_app_bundle,
        "supports_app_selection": s.supports_app_selection,
        "no_model_fix": no_model_fix(s),
    })
}

/// The full name of whoever is signed in on this computer.
#[cfg(unix)]
pub fn who_is_signed_in() -> Option<String> {
    let mut texts = [0 as libc::c_char; 4096];
    let mut found = std::ptr::null_mut();
    // SAFETY: every pointer is to something that lives in here, and what `row` points to lies in `texts` until the name is copied.
    let name = unsafe {
        let mut row: libc::passwd = std::mem::zeroed();
        if libc::getpwuid_r(libc::getuid(), &mut row, texts.as_mut_ptr(), texts.len(), &mut found) != 0 || found.is_null() || row.pw_gecos.is_null() {
            return None;
        }
        std::ffi::CStr::from_ptr(row.pw_gecos).to_string_lossy().into_owned()
    };
    // On Linux their office and phone number may follow after a comma.
    name.split(',').next().map(|name| name.trim().to_string()).filter(|name| !name.is_empty())
}

#[cfg(not(unix))]
pub fn who_is_signed_in() -> Option<String> {
    None
}

pub fn dispatch_platform_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "cli_platform_adapter" => {
            let platform = req.get("platform").and_then(|v| v.as_str());
            Some(adapter_payload(platform))
        }
        "cli_platform_missing_key_note" => {
            let platform = req.get("platform").and_then(|v| v.as_str());
            let provider = req.get("provider").and_then(|v| v.as_str()).unwrap_or("");
            let env_var = req.get("env").and_then(|v| v.as_str()).unwrap_or("");
            let spec = spec_for(platform);
            Some(json!({
                "ok": true,
                "note": missing_key_note(spec, provider, env_var),
            }))
        }
        "cli_platform_port_in_use_command" => {
            let platform = req.get("platform").and_then(|v| v.as_str());
            let port = req.get("port").and_then(|v| v.as_u64()).unwrap_or(8765) as u16;
            let spec = spec_for(platform);
            Some(json!({
                "ok": true,
                "command": port_in_use_command(spec, port),
            }))
        }
        _ => None,
    }
}

/// Resolve workspace directory from (1) `XDIVE_WORKSPACE_DIR`, (2) optional `workspace_dir`
/// in config (expanding leading `~/`), (3) process cwd ONLY if it is not filesystem root `/`
/// (macOS LaunchServices launches `.app` bundles with cwd = `/`).
pub fn resolve_workspace_dir(
    env_workspace: Option<PathBuf>,
    config_workspace: Option<&str>,
    cwd: Option<PathBuf>,
) -> Option<PathBuf> {
    if let Some(p) = env_workspace {
        if p != Path::new("/") && !p.as_os_str().is_empty() {
            return Some(p);
        }
    }
    if let Some(raw) = config_workspace.map(str::trim).filter(|s| !s.is_empty()) {
        let expanded = if let Some(rest) = raw.strip_prefix("~/") {
            std::env::var_os("HOME")
                .map(PathBuf::from)
                .map(|h| h.join(rest))
                .unwrap_or_else(|| PathBuf::from(raw))
        } else {
            PathBuf::from(raw)
        };
        if expanded != Path::new("/") && expanded.is_dir() {
            return Some(expanded);
        }
    }
    if let Some(p) = cwd {
        if p != Path::new("/") && !p.as_os_str().is_empty() {
            return Some(p);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn resolve_workspace_dir_rejects_root_and_prefers_env_then_config() {
        let tmp = std::env::temp_dir().join(format!(
            "xdive-ws-resolve-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();

        assert_eq!(
            resolve_workspace_dir(None, None, Some(PathBuf::from("/"))),
            None
        );
        assert_eq!(
            resolve_workspace_dir(None, tmp.to_str(), Some(PathBuf::from("/"))),
            Some(tmp.clone())
        );
        let env_dir = tmp.join("env-ws");
        fs::create_dir_all(&env_dir).unwrap();
        assert_eq!(
            resolve_workspace_dir(Some(env_dir.clone()), tmp.to_str(), Some(PathBuf::from("/"))),
            Some(env_dir)
        );
        assert_eq!(
            resolve_workspace_dir(None, Some("/"), Some(PathBuf::from("/"))),
            None
        );
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn platform_specs_and_helpers_match_python_parity() {
        let win = spec_for(Some("win32"));
        let mac = spec_for(Some("darwin"));
        let lin = spec_for(Some("linux"));

        assert_eq!(win.display_unit, "px");
        assert_eq!(mac.display_unit, "pt");
        assert_eq!(lin.display_unit, "pt");
        assert_eq!(port_in_use_command(win, 8765), "netstat -ano | findstr :8765");
        assert_eq!(port_in_use_command(mac, 8765), "lsof -i :8765");
        assert!(win.live_requires_tap_message.unwrap().contains("Windows"));
        assert!(mac.live_requires_tap_message.is_none());
        assert!(!win.supports_ax_chain);
        assert!(mac.supports_ax_chain);
        assert!(missing_key_note(mac, "openai", "OPENAI_API_KEY").contains("xdive.app"));
        assert!(!missing_key_note(lin, "openai", "OPENAI_API_KEY").contains("xdive.app"));
        assert!(missing_key_note(win, "openai", "OPENAI_API_KEY").contains("user environment variables"));
    }
}
