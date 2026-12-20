//! Native arm64 Rust CLI Doctor, Key/Server Status, Report Wrapping & Serve Notes Engine.
//!
//! Single authority (L101) replacing duplicated pure-Python diagnostics & formatting in
//! `src/xdive/cli.py`. Exposed via C-ABI (`xdive_daemon_op_json`), Unix control socket,
//! and loopback HTTP (`/v1/doctor/*`).

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::net::IpAddr;
use std::path::Path;

const REPORT_MIN_WIDTH: usize = 24;
const CLI_TRY: &str = r#"xdive run --text "open the Downloads folder""#;
const LOCAL_STT_START: &str =
    "whisper-server --host 127.0.0.1 --port 8178 --inference-path /v1/audio/transcriptions -l auto -m <model.bin>";

// ------------------------------------------------------------------ Report Word Wrapping

fn wrap_words(text: &str, width: usize, initial_indent: &str, subsequent_indent: &str) -> Vec<String> {
    let words: Vec<&str> = text.split_whitespace().collect();
    if words.is_empty() {
        return Vec::new();
    }
    let mut lines: Vec<String> = Vec::new();
    let mut cur = String::new();
    let mut cur_len: usize = 0;

    for word in words {
        let wlen = word.chars().count();
        if cur.is_empty() {
            let indent = if lines.is_empty() {
                initial_indent
            } else {
                subsequent_indent
            };
            cur.push_str(indent);
            cur.push_str(word);
            cur_len = indent.chars().count() + wlen;
        } else if cur_len + 1 + wlen <= width {
            cur.push(' ');
            cur.push_str(word);
            cur_len += 1 + wlen;
        } else {
            lines.push(cur);
            let mut next = String::with_capacity(subsequent_indent.len() + word.len());
            next.push_str(subsequent_indent);
            next.push_str(word);
            cur_len = subsequent_indent.chars().count() + wlen;
            cur = next;
        }
    }
    if !cur.is_empty() {
        lines.push(cur);
    }
    lines
}

pub fn report_lines(text: &str, first: &str, rest: Option<&str>, raw_width: usize) -> Vec<String> {
    let width = raw_width.max(REPORT_MIN_WIDTH);
    let first_len = first.chars().count();
    if !first.trim().is_empty() && first_len > width.saturating_sub(8) {
        let indent = "    ";
        let mut out = vec![first.trim_end().to_string()];
        out.extend(wrap_words(text, width, indent, indent));
        return out;
    }
    let default_rest = " ".repeat(first_len);
    let sub = rest.unwrap_or(&default_rest);
    let out = wrap_words(text, width, first, sub);
    if out.is_empty() {
        vec![first.to_string()]
    } else {
        out
    }
}

// ------------------------------------------------------------------ Spec / Vendor / Loopback

pub fn split_spec(spec: &str) -> (String, String) {
    let s = spec.trim();
    if let Some((v, rest)) = s.split_once(':') {
        (v.trim().to_ascii_lowercase(), rest.trim().to_string())
    } else {
        (s.to_ascii_lowercase(), String::new())
    }
}

pub fn key_vendor(spec: &str, key_vendor_map: Option<&Map<String, Value>>) -> Option<String> {
    let (vendor, rest) = split_spec(spec);
    if vendor.is_empty() || vendor == "off" || vendor == "none" {
        return None;
    }
    if vendor == "structured" {
        return key_vendor(&rest, key_vendor_map);
    }
    if (vendor == "jev" || vendor == "typesafe") && rest.starts_with("openrouter:") {
        return Some("openrouter".to_string());
    }
    if let Some(map) = key_vendor_map {
        if let Some(v) = map.get(&vendor) {
            return v.as_str().map(String::from);
        }
    }
    Some(vendor)
}

pub fn is_loopback(url: &str) -> bool {
    let trimmed = url.trim();
    let after_scheme = match trimmed.find("://") {
        Some(idx) => &trimmed[idx + 3..],
        None => return false,
    };
    let authority = after_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("");
    let host_port = match authority.rsplit_once('@') {
        Some((_, hp)) => hp,
        None => authority,
    };
    let host_raw = if let Some(rest) = host_port.strip_prefix('[') {
        match rest.split_once(']') {
            Some((h, _)) => h,
            None => rest,
        }
    } else {
        match host_port.rsplit_once(':') {
            Some((h, port_part)) if !port_part.is_empty() && port_part.bytes().all(|b| b.is_ascii_digit()) => h,
            _ => host_port,
        }
    };
    let host = host_raw.trim().to_ascii_lowercase();
    if host.is_empty() {
        return false;
    }
    if host == "localhost" || host == "::1" || host.ends_with(".localhost") {
        return true;
    }
    host.parse::<IpAddr>().map(|ip| ip.is_loopback()).unwrap_or(false)
}

pub fn local_server_status(status_code: i64, body_text: &str, url: &str) -> String {
    if status_code != 200 {
        return format!("HTTP {status_code} ({url})");
    }
    let Ok(payload) = serde_json::from_str::<Value>(body_text) else {
        return format!("unexpected response ({url})");
    };
    let Some(obj) = payload.as_object() else {
        return format!("unexpected response ({url})");
    };
    let Some(data) = obj.get("data") else {
        return format!("unexpected response ({url})");
    };
    if data.is_null() {
        return format!("reachable at {url} (0 models)");
    }
    let Some(arr) = data.as_array() else {
        return format!("unexpected response ({url})");
    };
    format!("reachable at {url} ({} models)", arr.len())
}

pub fn local_up(rows: &[(String, String)]) -> Vec<String> {
    let mut seen: HashSet<String> = HashSet::new();
    let mut out: Vec<String> = Vec::new();
    for (v, s) in rows {
        if s.starts_with("reachable") && !s.ends_with("(0 models)") && seen.insert(v.clone()) {
            out.push(v.clone());
        }
    }
    out
}

pub fn host_app(term_program: &str) -> String {
    match term_program {
        "Apple_Terminal" => "Terminal".to_string(),
        "iTerm.app" => "iTerm".to_string(),
        "vscode" => "Visual Studio Code (or Cursor)".to_string(),
        "WezTerm" => "WezTerm".to_string(),
        "ghostty" => "Ghostty".to_string(),
        "WarpTerminal" => "Warp".to_string(),
        "" => "your terminal app".to_string(),
        other => other.to_string(),
    }
}

// ------------------------------------------------------------------ Doctor Reports & Fixes

fn perm_pane_info(name: &str) -> Option<(&'static str, &'static str, &'static str)> {
    match name {
        "Screen Recording" => Some((
            "Privacy_ScreenCapture",
            "Screen & System Audio Recording",
            "xdive cannot see the screen, so the model gets no frames.",
        )),
        "Accessibility" => Some((
            "Privacy_Accessibility",
            "Accessibility",
            "xdive cannot press buttons or type in live mode.",
        )),
        "Input Monitoring" => Some((
            "Privacy_ListenEvent",
            "Input Monitoring",
            "Esc twice (the stop key) and stop-on-touch do not work.",
        )),
        "Post events" => Some((
            "Privacy_Accessibility",
            "Accessibility",
            "live mode cannot post clicks or keys.",
        )),
        _ => None,
    }
}

fn local_server_info(vendor: &str) -> Option<(&'static str, &'static str)> {
    match vendor {
        "ollama" => Some(("Ollama", "ollama serve")),
        "lmstudio" => Some(("LM Studio", "start the server in LM Studio")),
        "vllm" => Some(("vLLM", "vllm serve <model>")),
        _ => None,
    }
}

pub fn terminal_permission_fixes(perms: &[(String, String, String)], host_app_name: &str) -> Vec<String> {
    let mut fixes = Vec::new();
    for (name, status, _why) in perms {
        if name == "Microphone" {
            if status == "DENIED" {
                fixes.push(format!(
                    "Microphone is blocked for {host_app_name}. Only needed for --voice. Turn it on in \
                     System Settings > Privacy & Security > Microphone, then restart the app."
                ));
            }
            continue;
        }
        if status == "ok" {
            continue;
        }
        let Some((pane, label, effect)) = perm_pane_info(name) else {
            continue;
        };
        fixes.push(format!(
            "{name} is off, so {effect} Open System Settings > Privacy & Security > {label}, turn on \
             {host_app_name}, then quit and reopen it. Shortcut: \
             open 'x-apple.systempreferences:com.apple.preference.security?{pane}'"
        ));
    }
    fixes
}

pub fn all_good_line(has_app: bool, terminal_ready: bool) -> String {
    if !has_app {
        return format!("All good. Try a safe dry run: {CLI_TRY}");
    }
    let mut line = "All good. Try a request in xdive.app: hold the talk shortcut, or click its menu bar icon and type.".to_string();
    if terminal_ready {
        line.push_str(&format!(" From this terminal: {CLI_TRY}"));
    }
    line
}

#[allow(clippy::too_many_arguments)]
pub fn selected_key_report(
    provider: &str,
    key_vendor_opt: Option<&str>,
    key_envs: &[String],
    api_key_source: Option<&str>,
    app_provider: Option<&str>,
    app_key_saved: Option<bool>,
    app_providers: &HashMap<String, String>,
    key_env_for: &HashMap<String, String>,
) -> Vec<String> {
    let mut lines = Vec::new();
    match key_vendor_opt {
        None => {
            lines.push(format!("Selected model: {provider} (needs no key)"));
        }
        Some(kv) => {
            let env = if key_envs.is_empty() {
                format!("a {kv} key")
            } else {
                key_envs.join(" or ")
            };
            if let Some(src) = api_key_source.filter(|s| !s.is_empty()) {
                lines.push(format!(
                    "Selected model: {provider}. Its key {env} is available here (from ${src})."
                ));
            } else {
                lines.push(format!(
                    "Selected model: {provider}. FAIL: its key {env} is NOT set in this terminal, so every \
                     request to a brain started here fails."
                ));
            }
        }
    }
    if let Some(ap) = app_provider.filter(|s| !s.is_empty()) {
        let mapped = app_providers
            .get(&ap.to_ascii_lowercase())
            .map(String::as_str)
            .unwrap_or("");
        let account = key_env_for.get(mapped);
        match account {
            None => {
                lines.push(format!("xdive.app uses {ap}, which needs no key."));
            }
            Some(acc) => match app_key_saved {
                Some(true) => lines.push(format!(
                    "xdive.app uses {ap}. Its key {acc} is saved in the Keychain and goes \
                     only to the brain the app starts. A brain you start here reads this terminal instead."
                )),
                Some(false) => lines.push(format!(
                    "FAIL: xdive.app uses {ap}, but no {acc} is saved in the app yet, so every \
                     request in the app fails. Paste it in xdive > Settings > Models."
                )),
                None => lines.push(format!(
                    "xdive.app uses {ap}; could not check the Keychain for {acc}."
                )),
            },
        }
    }
    lines
}

#[allow(clippy::too_many_arguments)]
pub fn doctor_fixes(
    perms: &[(String, String, String)],
    key_vendors: &HashSet<String>,
    local_up_set: &HashSet<String>,
    provider: &str,
    provider_key_vendor: Option<&str>,
    provider_has_key: bool,
    provider_base_url: Option<&str>,
    host_app_name: &str,
    app_name: Option<&str>,
    app_key_saved: Option<bool>,
    app_installed: bool,
    no_model_fix: &str,
    key_env_for: &HashMap<String, String>,
    default_ping_models: &[(String, String)],
    app_providers: &HashMap<String, String>,
) -> Vec<String> {
    let mut fixes = if app_installed {
        Vec::new()
    } else {
        terminal_permission_fixes(perms, host_app_name)
    };
    let (vendor, _) = split_spec(provider);
    let usable = !key_vendors.is_empty() || !local_up_set.is_empty();
    if !usable {
        fixes.push(no_model_fix.to_string());
    } else if !provider_has_key {
        let kv = provider_key_vendor.unwrap_or(&vendor);
        let fallback_env = format!("the {kv} key");
        let env = key_env_for.get(kv).map(String::as_str).unwrap_or(&fallback_env);
        let alt = default_ping_models
            .iter()
            .find(|(v, _)| key_vendors.contains(v))
            .map(|(_, m)| m.as_str());
        let hint = match alt {
            Some(a) => format!(", or use a model you have a key for: --provider {a}"),
            None => String::new(),
        };
        let mut fix = format!(
            "The configured model {provider} needs {env}, which is not set. Set {env} in your environment{hint}."
        );
        if let Some(an) = app_name.filter(|s| !s.is_empty()) {
            let mapped = app_providers.get(&an.to_ascii_lowercase()).map(String::as_str);
            if mapped != Some(kv) {
                fix.push_str(&format!(
                    " This is only for a brain you start in this terminal: xdive.app uses {an}."
                ));
            }
        }
        fixes.push(fix);
    } else if let Some((srv_name, start_cmd)) = local_server_info(&vendor) {
        if !local_up_set.contains(&vendor) {
            let where_str = match provider_base_url {
                Some(u) if !u.is_empty() => format!(" at {u}"),
                _ => String::new(),
            };
            let local_order = ["ollama", "lmstudio", "vllm"];
            let mut alt: Option<String> = local_order
                .iter()
                .find(|&&v| local_up_set.contains(v))
                .map(|v| format!("--provider {v}:<model>"));
            if alt.is_none() {
                alt = default_ping_models
                    .iter()
                    .find(|(v, _)| key_vendors.contains(v))
                    .map(|(_, m)| format!("--provider {m}"));
            }
            let hint = match alt {
                Some(a) => format!(", or use a model that is ready: {a}"),
                None => String::new(),
            };
            fixes.push(format!(
                "The configured model {provider} runs on {srv_name}, which is not serving any model{where_str}. \
                 Start it ({start_cmd}) and load a model{hint}."
            ));
        }
    }

    if let Some(an) = app_name.filter(|s| !s.is_empty()) {
        let mapped = app_providers
            .get(&an.to_ascii_lowercase())
            .map(String::as_str)
            .unwrap_or("");
        if let Some(app_account) = key_env_for.get(mapped) {
            if app_key_saved == Some(false) {
                fixes.push(format!(
                    "xdive.app uses {an}, which needs {app_account}, but none is saved in the app, so \
                     every request in the app fails. Paste the key in xdive > Settings > Models, or pick \
                     Local there to use Ollama on this Mac with no key."
                ));
            }
        }
    }
    fixes
}

pub fn doctor_notes(
    decider: &str,
    decider_has_key: bool,
    decider_key_vendor: Option<&str>,
    decider_key_envs: &[String],
    key_env_for: &HashMap<String, String>,
) -> Vec<String> {
    let mut notes = Vec::new();
    if !decider_has_key {
        let vendor = decider_key_vendor.unwrap_or("openai");
        let env = decider_key_envs
            .first()
            .map(String::as_str)
            .or_else(|| key_env_for.get(vendor).map(String::as_str))
            .unwrap_or("OPENAI_API_KEY");
        notes.push(format!(
            "The safety checker {decider} has no key, so xdive uses the offline 'local' checker. \
             That works; set {env} for a smarter one."
        ));
    }
    notes
}

#[allow(clippy::too_many_arguments)]
pub fn voice_check_format(
    stt: &str,
    vendor: &str,
    stt_language: Option<&str>,
    language_name: Option<&str>,
    is_local_speech: bool,
    local_speech_issue: Option<&str>,
    base_url: Option<&str>,
    stt_key_vendor: Option<&str>,
    stt_key_missing: bool,
    local_probe_status: Option<&str>,
    local_vendor: &str,
    key_env_for: &HashMap<String, String>,
) -> (String, Option<String>) {
    let lang = if stt_language.map(|s| !s.is_empty()).unwrap_or(false) {
        format!(", language {}", language_name.unwrap_or(""))
    } else {
        ", language auto".to_string()
    };
    if vendor == "fake" {
        return (
            format!("{stt} (scripted, no audio is sent anywhere){lang}"),
            None,
        );
    }
    if vendor == "off" {
        return (
            "off (your model runs on this computer; pick a speech model here with --stt parakeet:v3 \
             or Settings > Voice, or set stt to choose a hosted one)"
                .to_string(),
            None,
        );
    }
    if is_local_speech {
        let status = if local_speech_issue.is_none() {
            "ready"
        } else {
            "not ready"
        };
        return (
            format!("{stt}, audio stays on this device: {status}{lang}"),
            local_speech_issue.map(String::from),
        );
    }
    if vendor != local_vendor {
        let dest = base_url.filter(|s| !s.is_empty()).unwrap_or(vendor);
        let where_str = format!("sent to {dest}");
        let suffix = if stt_key_missing { " (key missing)" } else { "" };
        let line = format!("{stt}, audio is {where_str}{lang}{suffix}");
        let fix = if stt_key_missing {
            let key = stt_key_vendor.unwrap_or("");
            let fallback = format!("a {key} key");
            let env = key_env_for.get(key).map(String::as_str).unwrap_or(&fallback);
            Some(format!(
                "Voice uses {stt}, which needs {env}. Set it, or keep \
                 the voice on this Mac with a local Whisper server: --stt whisper-local (README: Voice that stays on your Mac)."
            ))
        } else {
            None
        };
        return (line, fix);
    }
    let base = base_url.unwrap_or("");
    let status = local_probe_status.unwrap_or("");
    let line = format!("{stt}, audio stays on this Mac: {status}{lang}");
    if status.starts_with("answers") {
        return (line, None);
    }
    if status.starts_with("REFUSED") {
        return (
            line,
            Some(format!(
                "The local speech-to-text URL is not on this Mac ({base}). Set \
                 XDIVE_WHISPER_LOCAL_BASE_URL=http://127.0.0.1:8178/v1."
            )),
        );
    }
    (
        line,
        Some(format!(
            "Voice is set to stay on this Mac, but no local Whisper server answers at {base}. \
             Start one (README: Voice that stays on your Mac): {LOCAL_STT_START}"
        )),
    )
}

pub fn chatgpt_plan_format(
    codex: Option<&str>,
    selected: bool,
    ownership_issue: bool,
    state: Option<&str>,
    install_hint: &str,
    sign_in_hint: &str,
) -> (String, Option<String>) {
    let Some(codex_path) = codex.filter(|s| !s.is_empty()) else {
        if ownership_issue {
            let line = "Codex CLI lookup skipped (file ownership checks unavailable on this platform)".to_string();
            let fix = if selected {
                Some("xdive cannot verify Codex CLI file ownership. Choose another provider.".to_string())
            } else {
                None
            };
            return (line, fix);
        }
        return (
            "Codex CLI not found (optional: lets xdive use your ChatGPT plan, provider chatgpt:)".to_string(),
            if selected {
                Some(install_hint.to_string())
            } else {
                None
            },
        );
    };
    let st = state.unwrap_or("unknown");
    let words = match st {
        "chatgpt" => "signed in with ChatGPT",
        "api-key" => "signed in with an API key (not a ChatGPT plan)",
        "signed-out" => "not signed in",
        _ => "sign-in state unknown",
    };
    let tail = if selected {
        "; selected"
    } else {
        "; use it with --provider chatgpt:"
    };
    let line = format!("Codex CLI at {codex_path}, {words}{tail}");
    let fix = if selected && (st == "signed-out" || st == "unknown") {
        Some(format!(
            "The ChatGPT plan is selected but the Codex CLI is {words}. {sign_in_hint}"
        ))
    } else {
        None
    };
    (line, fix)
}

#[allow(clippy::too_many_arguments)]
pub fn serve_notes(
    kept_local: &[String],
    provider: &str,
    provider_key_vendor: Option<&str>,
    provider_has_key: bool,
    provider_key_source: Option<&str>,
    decider: &str,
    decider_has_key: bool,
    stt: &str,
    stt_has_key: bool,
    stt_language: Option<&str>,
    stt_language_name: Option<&str>,
    stt_local_vendor: &str,
    stt_local_loopback_url: Option<&str>,
    stt_local_error: Option<&str>,
    from_app: Option<&str>,
    missing_key_note: &str,
    key_env_for: &HashMap<String, String>,
) -> Value {
    let mut notes: Vec<String> = kept_local.to_vec();
    let mut new_decider: Option<String> = None;
    let mut new_stt: Option<String> = None;
    let mut cur_stt = stt.to_string();
    let mut cur_stt_has_key = stt_has_key;

    if !decider_has_key {
        notes.push(format!(
            "safety checker {decider} has no key, using the offline 'local' checker"
        ));
        new_decider = Some("local".to_string());
    }
    if !cur_stt_has_key && provider_key_vendor == Some("deepseek") && provider_has_key {
        notes.push(format!(
            "speech-to-text {cur_stt} has no key, using deepseek:asr"
        ));
        cur_stt = "deepseek:asr".to_string();
        new_stt = Some(cur_stt.clone());
        cur_stt_has_key = true;
    }
    if !cur_stt_has_key {
        notes.push(format!(
            "speech-to-text {cur_stt} has no key, so push to talk is off until you pick a speech model \
             on this computer or give it its key"
        ));
        cur_stt = "off".to_string();
        new_stt = Some(cur_stt.clone());
    }
    if !provider_has_key {
        let kv = provider_key_vendor.unwrap_or("");
        let fallback_env = format!("a {kv} key");
        let env = key_env_for.get(kv).map(String::as_str).unwrap_or(&fallback_env);
        if from_app.is_some() {
            notes.push(format!(
                "model {provider} needs {env}, which is not saved in xdive.app: tasks will fail \
                 until you paste it in Settings > Models or pick another model"
            ));
        } else {
            notes.push(missing_key_note.to_string());
        }
    } else if provider_key_vendor.is_some() {
        let src = provider_key_source.unwrap_or("");
        let supplied: HashSet<&str> = from_app
            .unwrap_or("")
            .split(',')
            .filter(|s| !s.is_empty())
            .collect();
        let where_str = if supplied.contains(src) {
            "from xdive.app (Keychain)"
        } else {
            "from this environment"
        };
        notes.push(format!("model {provider} uses {src}, {where_str}"));
    }

    let (cur_stt_vendor, _) = split_spec(&cur_stt);
    if cur_stt_vendor == stt_local_vendor {
        if let Some(err) = stt_local_error.filter(|s| !s.is_empty()) {
            notes.push(format!("speech-to-text {cur_stt} is refused: {err}"));
        } else if let Some(url) = stt_local_loopback_url {
            notes.push(format!(
                "speech-to-text {cur_stt} at {url}: audio stays on this Mac"
            ));
        }
    }
    if let Some(lang) = stt_language.filter(|s| !s.is_empty()) {
        let lname = stt_language_name.unwrap_or(lang);
        notes.push(format!("spoken language: {lname} ({lang})"));
    }

    json!({
        "ok": true,
        "notes": notes,
        "new_decider": new_decider,
        "new_stt": new_stt,
    })
}

pub fn interpreter_line(
    executable: &str,
    prefix: &str,
    base_prefix: &str,
    python_version: &str,
) -> String {
    let p = Path::new(prefix);
    let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
    let parent = p.parent();
    let parent_name = parent
        .and_then(|par| par.file_name())
        .and_then(|s| s.to_str())
        .unwrap_or("");
    let origin = if name == "python"
        && parent_name == "brain"
        && parent.map(|par| par.join("manifest.json").exists()).unwrap_or(false)
    {
        "bundled in xdive.app".to_string()
    } else if prefix != base_prefix {
        format!("venv {prefix}")
    } else if name == "python"
        && parent.map(|par| par.join("AppRun").is_file() && par.join("usr/bin/xdive-linux").is_file()).unwrap_or(false)
    {
        "bundled in xdive AppImage".to_string()
    } else {
        "not bundled".to_string()
    };
    format!("brain python: {executable} (Python {python_version}, {origin})")
}

// ------------------------------------------------------------------ JSON Helpers & Dispatcher

fn json_str_map(val: Option<&Value>) -> HashMap<String, String> {
    let mut out = HashMap::new();
    if let Some(obj) = val.and_then(|v| v.as_object()) {
        for (k, v) in obj {
            if let Some(s) = v.as_str() {
                out.insert(k.clone(), s.to_string());
            }
        }
    }
    out
}

fn json_str_vec(val: Option<&Value>) -> Vec<String> {
    val.and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default()
}

fn json_str_set(val: Option<&Value>) -> HashSet<String> {
    json_str_vec(val).into_iter().collect()
}

fn json_perms(val: Option<&Value>) -> Vec<(String, String, String)> {
    val.and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|row| {
                    let a = row.as_array()?;
                    let n = a.first()?.as_str()?.to_string();
                    let s = a.get(1)?.as_str()?.to_string();
                    let w = a.get(2).and_then(|v| v.as_str()).unwrap_or("").to_string();
                    Some((n, s, w))
                })
                .collect()
        })
        .unwrap_or_default()
}

fn json_pairs(val: Option<&Value>) -> Vec<(String, String)> {
    val.and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|row| {
                    let a = row.as_array()?;
                    let k = a.first()?.as_str()?.to_string();
                    let v = a.get(1)?.as_str()?.to_string();
                    Some((k, v))
                })
                .collect()
        })
        .unwrap_or_default()
}

pub fn dispatch_doctor_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "doctor_report_lines" => {
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let first = req.get("first").and_then(|v| v.as_str()).unwrap_or("");
            let rest = req.get("rest").and_then(|v| v.as_str());
            let width = req.get("width").and_then(|v| v.as_u64()).unwrap_or(80) as usize;
            Some(json!({ "ok": true, "lines": report_lines(text, first, rest, width) }))
        }
        "doctor_key_vendor" => {
            let spec = req.get("spec").and_then(|v| v.as_str()).unwrap_or("");
            let kv_map = req.get("key_vendor_map").and_then(|v| v.as_object());
            Some(json!({ "ok": true, "vendor": key_vendor(spec, kv_map) }))
        }
        "doctor_is_loopback" => {
            let url = req.get("url").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "loopback": is_loopback(url) }))
        }
        "doctor_local_server_status" => {
            let code = req.get("status_code").and_then(|v| v.as_i64()).unwrap_or(0);
            let body = req.get("body").and_then(|v| v.as_str()).unwrap_or("");
            let url = req.get("url").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "status": local_server_status(code, body, url) }))
        }
        "doctor_local_up" => {
            let rows = json_pairs(req.get("local"));
            Some(json!({ "ok": true, "up": local_up(&rows) }))
        }
        "doctor_host_app" => {
            let term = req.get("term_program").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "host_app": host_app(term) }))
        }
        "doctor_all_good_line" => {
            let has_app = req.get("has_app").and_then(|v| v.as_bool()).unwrap_or(false);
            let terminal_ready = req.get("terminal_ready").and_then(|v| v.as_bool()).unwrap_or(false);
            Some(json!({ "ok": true, "line": all_good_line(has_app, terminal_ready) }))
        }
        "doctor_terminal_permission_fixes" => {
            let perms = json_perms(req.get("perms"));
            let host = req.get("host_app").and_then(|v| v.as_str()).unwrap_or("your terminal app");
            Some(json!({ "ok": true, "fixes": terminal_permission_fixes(&perms, host) }))
        }
        "doctor_selected_key_report" => {
            let provider = req.get("provider").and_then(|v| v.as_str()).unwrap_or("");
            let kv = req.get("key_vendor").and_then(|v| v.as_str());
            let key_envs = json_str_vec(req.get("key_envs"));
            let src = req.get("api_key_source").and_then(|v| v.as_str());
            let app_provider = req.get("app_provider").and_then(|v| v.as_str());
            let app_key_saved = req.get("app_key_saved").and_then(|v| v.as_bool());
            let app_providers = json_str_map(req.get("app_providers"));
            let key_env_for = json_str_map(req.get("key_env_for"));
            let lines = selected_key_report(
                provider,
                kv,
                &key_envs,
                src,
                app_provider,
                app_key_saved,
                &app_providers,
                &key_env_for,
            );
            Some(json!({ "ok": true, "lines": lines }))
        }
        "doctor_fixes" => {
            let perms = json_perms(req.get("perms"));
            let key_vendors = json_str_set(req.get("key_vendors"));
            let local_up_set = json_str_set(req.get("local_up"));
            let provider = req.get("provider").and_then(|v| v.as_str()).unwrap_or("");
            let provider_kv = req.get("provider_key_vendor").and_then(|v| v.as_str());
            let provider_has_key = req.get("provider_has_key").and_then(|v| v.as_bool()).unwrap_or(false);
            let provider_base_url = req.get("provider_base_url").and_then(|v| v.as_str());
            let host = req.get("host_app").and_then(|v| v.as_str()).unwrap_or("your terminal app");
            let app_name = req.get("app_name").and_then(|v| v.as_str());
            let app_key_saved = req.get("app_key_saved").and_then(|v| v.as_bool());
            let app_installed = req.get("app_installed").and_then(|v| v.as_bool()).unwrap_or(false);
            let no_model_fix = req.get("no_model_fix").and_then(|v| v.as_str()).unwrap_or("");
            let key_env_for = json_str_map(req.get("key_env_for"));
            let default_ping_models = json_pairs(req.get("default_ping_models"));
            let app_providers = json_str_map(req.get("app_providers"));
            let fixes = doctor_fixes(
                &perms,
                &key_vendors,
                &local_up_set,
                provider,
                provider_kv,
                provider_has_key,
                provider_base_url,
                host,
                app_name,
                app_key_saved,
                app_installed,
                no_model_fix,
                &key_env_for,
                &default_ping_models,
                &app_providers,
            );
            Some(json!({ "ok": true, "fixes": fixes }))
        }
        "doctor_notes" => {
            let decider = req.get("decider").and_then(|v| v.as_str()).unwrap_or("");
            let decider_has_key = req.get("decider_has_key").and_then(|v| v.as_bool()).unwrap_or(true);
            let decider_kv = req.get("decider_key_vendor").and_then(|v| v.as_str());
            let decider_key_envs = json_str_vec(req.get("decider_key_envs"));
            let key_env_for = json_str_map(req.get("key_env_for"));
            let notes = doctor_notes(
                decider,
                decider_has_key,
                decider_kv,
                &decider_key_envs,
                &key_env_for,
            );
            Some(json!({ "ok": true, "notes": notes }))
        }
        "doctor_voice_check_format" => {
            let stt = req.get("stt").and_then(|v| v.as_str()).unwrap_or("");
            let vendor = req.get("vendor").and_then(|v| v.as_str()).unwrap_or("");
            let stt_language = req.get("stt_language").and_then(|v| v.as_str());
            let language_name = req.get("language_name").and_then(|v| v.as_str());
            let is_local_speech = req.get("is_local_speech").and_then(|v| v.as_bool()).unwrap_or(false);
            let local_speech_issue = req.get("local_speech_issue").and_then(|v| v.as_str());
            let base_url = req.get("base_url").and_then(|v| v.as_str());
            let stt_kv = req.get("stt_key_vendor").and_then(|v| v.as_str());
            let stt_key_missing = req.get("stt_key_missing").and_then(|v| v.as_bool()).unwrap_or(false);
            let local_probe_status = req.get("local_probe_status").and_then(|v| v.as_str());
            let local_vendor = req.get("local_vendor").and_then(|v| v.as_str()).unwrap_or("whisper-local");
            let key_env_for = json_str_map(req.get("key_env_for"));
            let (line, fix) = voice_check_format(
                stt,
                vendor,
                stt_language,
                language_name,
                is_local_speech,
                local_speech_issue,
                base_url,
                stt_kv,
                stt_key_missing,
                local_probe_status,
                local_vendor,
                &key_env_for,
            );
            Some(json!({ "ok": true, "line": line, "fix": fix }))
        }
        "doctor_chatgpt_plan_format" => {
            let codex = req.get("codex").and_then(|v| v.as_str());
            let selected = req.get("selected").and_then(|v| v.as_bool()).unwrap_or(false);
            let ownership_issue = req.get("ownership_issue").and_then(|v| v.as_bool()).unwrap_or(false);
            let state = req.get("state").and_then(|v| v.as_str());
            let install_hint = req.get("install_hint").and_then(|v| v.as_str()).unwrap_or("");
            let sign_in_hint = req.get("sign_in_hint").and_then(|v| v.as_str()).unwrap_or("");
            let (line, fix) = chatgpt_plan_format(codex, selected, ownership_issue, state, install_hint, sign_in_hint);
            Some(json!({ "ok": true, "line": line, "fix": fix }))
        }
        "doctor_serve_notes" => {
            let kept_local = json_str_vec(req.get("kept_local"));
            let provider = req.get("provider").and_then(|v| v.as_str()).unwrap_or("");
            let provider_kv = req.get("provider_key_vendor").and_then(|v| v.as_str());
            let provider_has_key = req.get("provider_has_key").and_then(|v| v.as_bool()).unwrap_or(false);
            let provider_key_source = req.get("provider_key_source").and_then(|v| v.as_str());
            let decider = req.get("decider").and_then(|v| v.as_str()).unwrap_or("");
            let decider_has_key = req.get("decider_has_key").and_then(|v| v.as_bool()).unwrap_or(true);
            let stt = req.get("stt").and_then(|v| v.as_str()).unwrap_or("");
            let stt_has_key = req.get("stt_has_key").and_then(|v| v.as_bool()).unwrap_or(true);
            let stt_language = req.get("stt_language").and_then(|v| v.as_str());
            let stt_language_name = req.get("stt_language_name").and_then(|v| v.as_str());
            let stt_local_vendor = req.get("stt_local_vendor").and_then(|v| v.as_str()).unwrap_or("whisper-local");
            let stt_local_url = req.get("stt_local_loopback_url").and_then(|v| v.as_str());
            let stt_local_err = req.get("stt_local_error").and_then(|v| v.as_str());
            let from_app = req.get("from_app").and_then(|v| v.as_str());
            let missing_key_note = req.get("missing_key_note").and_then(|v| v.as_str()).unwrap_or("");
            let key_env_for = json_str_map(req.get("key_env_for"));
            Some(serve_notes(
                &kept_local,
                provider,
                provider_kv,
                provider_has_key,
                provider_key_source,
                decider,
                decider_has_key,
                stt,
                stt_has_key,
                stt_language,
                stt_language_name,
                stt_local_vendor,
                stt_local_url,
                stt_local_err,
                from_app,
                missing_key_note,
                &key_env_for,
            ))
        }
        "doctor_interpreter_line" => {
            let executable = req.get("executable").and_then(|v| v.as_str()).unwrap_or("");
            let prefix = req.get("prefix").and_then(|v| v.as_str()).unwrap_or("");
            let base_prefix = req.get("base_prefix").and_then(|v| v.as_str()).unwrap_or("");
            let python_version = req.get("python_version").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({
                "ok": true,
                "line": interpreter_line(executable, prefix, base_prefix, python_version),
            }))
        }
        _ => None,
    }
}

// ------------------------------------------------------------------ Unit Tests

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn report_lines_wraps_narrow_and_preserves_hanging_indent() {
        let lines = report_lines(
            "Brain on 127.0.0.1:8765: not running (start xdive serve in a terminal)",
            "  1. ",
            None,
            40,
        );
        assert!(lines.len() >= 2);
        assert!(lines[0].starts_with("  1. "));
        for l in &lines[1..] {
            assert!(l.starts_with("     "), "expected 5-space indent, got: {l:?}");
            assert!(l.chars().count() <= 40);
        }

        // Prefix wider than width - 8 puts text on next line indented by 4 spaces
        let wide_first = report_lines("capture", "  Screen Recording  MISSING        ", None, 24);
        assert_eq!(wide_first[0], "  Screen Recording  MISSING");
        assert_eq!(wide_first[1], "    capture");
    }

    #[test]
    fn key_vendor_and_loopback_and_local_status_match_python_parity() {
        let mut vmap = Map::new();
        vmap.insert("openai-responses".to_string(), json!("openai"));
        vmap.insert("claude".to_string(), json!("anthropic"));
        vmap.insert("ollama".to_string(), Value::Null);

        assert_eq!(key_vendor("openai-responses:gpt-5", Some(&vmap)), Some("openai".to_string()));
        assert_eq!(key_vendor("structured:claude:haiku", Some(&vmap)), Some("anthropic".to_string()));
        assert_eq!(key_vendor("typesafe:openrouter:foo", Some(&vmap)), Some("openrouter".to_string()));
        assert_eq!(key_vendor("off", Some(&vmap)), None);
        assert_eq!(key_vendor("ollama:llama3", Some(&vmap)), None);

        assert!(is_loopback("http://127.0.0.1:11434/v1"));
        assert!(is_loopback("http://localhost:8000/v1"));
        assert!(is_loopback("http://[::1]:1234/v1"));
        assert!(is_loopback("http://api.localhost:9000"));
        assert!(!is_loopback("https://api.openai.com/v1"));

        assert_eq!(
            local_server_status(200, r#"{"data":[{"id":"a"},{"id":"b"}]}"#, "http://127.0.0.1:1234/v1"),
            "reachable at http://127.0.0.1:1234/v1 (2 models)"
        );
        assert_eq!(
            local_server_status(200, r#"{"data":null}"#, "http://127.0.0.1:1234/v1"),
            "reachable at http://127.0.0.1:1234/v1 (0 models)"
        );
        assert_eq!(
            local_server_status(503, "down", "http://127.0.0.1:1234/v1"),
            "HTTP 503 (http://127.0.0.1:1234/v1)"
        );
        assert_eq!(
            local_up(&[
                ("ollama".into(), "reachable at http://127.0.0.1:11434/v1 (0 models)".into()),
                ("lmstudio".into(), "reachable at http://127.0.0.1:1234/v1 (2 models)".into()),
            ]),
            vec!["lmstudio".to_string()]
        );
    }

    #[test]
    fn doctor_fixes_and_serve_notes_match_exact_wording() {
        let mut key_env_for = HashMap::new();
        key_env_for.insert("anthropic".into(), "ANTHROPIC_API_KEY".into());
        key_env_for.insert("openrouter".into(), "OPENROUTER_API_KEY".into());
        let mut app_providers = HashMap::new();
        app_providers.insert("anthropic".into(), "anthropic".into());
        app_providers.insert("openrouter".into(), "openrouter".into());

        let fixes = doctor_fixes(
            &[],
            &HashSet::new(),
            &HashSet::from(["ollama".to_string()]),
            "claude:claude-haiku-5-5",
            Some("anthropic"),
            false,
            None,
            "Terminal",
            Some("OpenRouter"),
            Some(false),
            true,
            "no model",
            &key_env_for,
            &[("openrouter".into(), "openrouter:foo".into())],
            &app_providers,
        );
        assert_eq!(fixes.len(), 2);
        assert!(fixes[0].contains("needs ANTHROPIC_API_KEY, which is not set"));
        assert!(fixes[0].ends_with("This is only for a brain you start in this terminal: xdive.app uses OpenRouter."));
        assert!(fixes[1].contains("xdive.app uses OpenRouter, which needs OPENROUTER_API_KEY"));

        let sn = serve_notes(
            &[],
            "deepseek:chat",
            Some("deepseek"),
            true,
            Some("DEEPSEEK_API_KEY"),
            "openai:mini",
            false,
            "openai:whisper",
            false,
            Some("en"),
            Some("English"),
            "whisper-local",
            None,
            None,
            None,
            "missing key",
            &key_env_for,
        );
        assert_eq!(sn["new_decider"], "local");
        assert_eq!(sn["new_stt"], "deepseek:asr");
        let notes = sn["notes"].as_array().unwrap();
        assert!(notes.iter().any(|n| n.as_str().unwrap().contains("using deepseek:asr")));
        assert!(notes.iter().any(|n| n.as_str().unwrap().contains("spoken language: English (en)")));
    }
}
