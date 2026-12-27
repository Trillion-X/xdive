//! Native arm64 Rust engine for auto-attaching xdive MCP across installed local agent
//! harnesses, 1-line call invites, installed harness discovery, and `actor_open_in`.
//!
//! Single source of truth: every harness ID, alias, MCP config path/format, companion bundle,
//! CLI resume flag, workspace-arg capability, and terminal app lives in canonical DATA
//! `tools/route-model-calls/read-data/agent-harnesses.json`.

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::env;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::ops::Range;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

pub const BUNDLED_APP_DAEMON: &str = "/Applications/xdive.app/Contents/MacOS/xdive-daemon";
pub const MCP_ARGS: &[&str] = &["mcp"];
pub const SERVER_NAME: &str = "xdive";

const HARNESS_CATALOG_CANDIDATES: &[&str] = &[
    "route-model-calls/read-data/harnesses.json",
    "route-model-calls/read-data/agent-harnesses.json",
];

const EXTRA_BIN_DIRS: &[&str] = &["/opt/homebrew/bin", "/usr/local/bin"];

static NEXT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

fn default_home_dir() -> PathBuf {
    env::var("HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    meta.is_file() && (meta.permissions().mode() & 0o111 != 0)
}

/// A disk image is ejected, and macOS runs a fresh download from a folder it makes up.
fn stays(path: &Path) -> bool {
    path.is_absolute() && !path.starts_with("/Volumes") && !path.components().any(|part| part.as_os_str() == "AppTranslocation")
}

/// How an AI app starts xdive's tools: this program, where the app stays.
pub fn resolve_mcp_command(bundled_daemon: Option<&Path>, executable: Option<&str>) -> Result<(String, Vec<String>), String> {
    let in_home = default_home_dir().join("Applications/xdive.app/Contents/MacOS/xdive-daemon");
    [bundled_daemon.map(PathBuf::from), Some(PathBuf::from(BUNDLED_APP_DAEMON)), Some(in_home), executable.map(PathBuf::from), env::current_exe().ok()]
        .into_iter()
        .flatten()
        .find(|program| stays(program) && is_executable_file(program))
        .map(|program| (program.to_string_lossy().into_owned(), MCP_ARGS.iter().map(|s| (*s).to_string()).collect()))
        .ok_or_else(|| "Move xdive to Applications, then connect.".to_string())
}

pub fn invite_chat_line(port: u16) -> String {
    format!(
        "Join my live xdive desktop call: use your xdive MCP tools (or ~/.xdive/control-{port}.sock) with op \"present\" so we can see, talk, and work together live."
    )
}

pub fn invite_chat_payload(port: u16) -> Value {
    json!({
        "ok": true,
        "line": invite_chat_line(port),
        "socket_path": format!("~/.xdive/control-{port}.sock"),
        "port": port,
    })
}

pub fn harness_catalog_path(
    catalog_path: Option<&Path>,
    extra_roots: &[PathBuf],
) -> Result<PathBuf, String> {
    if let Some(p) = catalog_path {
        return Ok(p.to_path_buf());
    }
    if let Ok(env_cat) = env::var("XDIVE_HARNESS_CATALOG") {
        let p = PathBuf::from(env_cat.trim());
        if p.is_file() {
            return Ok(p);
        }
    }

    let mut roots: Vec<PathBuf> = Vec::new();
    for r in extra_roots {
        if !roots.contains(r) {
            roots.push(r.clone());
        }
    }
    if let Ok(env_reg) = env::var("XDIVE_TOOL_REGISTRY") {
        let trimmed = env_reg.trim();
        if !trimmed.is_empty() {
            let p = PathBuf::from(trimmed).join("tools");
            if !roots.contains(&p) {
                roots.push(p);
            }
        }
    }
    for base in discovery_roots() {
        for sub in ["tools", "Contents/Resources/brain/tools"] {
            let p = base.join(sub);
            if !roots.contains(&p) {
                roots.push(p);
            }
        }
    }

    for root in &roots {
        for rel in HARNESS_CATALOG_CANDIDATES {
            let cand = root.join(rel);
            if cand.is_file() {
                return Ok(cand);
            }
        }
    }
    Err("canonical route-model-calls harness catalog json not found".to_string())
}

fn discovery_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Ok(env_root) = env::var("XDIVE_ROOT") {
        let trimmed = env_root.trim();
        if !trimmed.is_empty() {
            roots.push(PathBuf::from(trimmed));
        }
    }
    if let Ok(exe) = env::current_exe() {
        for anc in exe.ancestors().take(7) {
            let p = anc.to_path_buf();
            if !roots.contains(&p) {
                roots.push(p);
            }
        }
    }
    if let Ok(cwd) = env::current_dir() {
        for anc in cwd.ancestors().take(5) {
            let p = anc.to_path_buf();
            if !roots.contains(&p) {
                roots.push(p);
            }
        }
    }
    roots
}

fn load_catalog_doc(
    catalog_path: Option<&Path>,
    extra_roots: &[PathBuf],
) -> Result<Value, String> {
    let path = harness_catalog_path(catalog_path, extra_roots)?;
    let raw = fs::read_to_string(&path)
        .map_err(|e| format!("failed to read catalog {}: {e}", path.display()))?;
    let parsed: Value = serde_json::from_str(&raw)
        .map_err(|e| format!("invalid catalog json {}: {e}", path.display()))?;
    if parsed.is_object() {
        Ok(parsed)
    } else if parsed.is_array() {
        Ok(json!({ "harnesses": parsed, "terminal_apps": [] }))
    } else {
        Ok(json!({ "harnesses": [], "terminal_apps": [] }))
    }
}

pub fn load_harness_catalog_data(
    catalog_path: Option<&Path>,
    extra_roots: &[PathBuf],
) -> Result<Vec<Value>, String> {
    let doc = load_catalog_doc(catalog_path, extra_roots)?;
    let Some(items) = doc.get("harnesses").and_then(|v| v.as_array()) else {
        return Ok(Vec::new());
    };
    Ok(items
        .iter()
        .filter(|it| {
            it.as_object()
                .and_then(|o| o.get("id"))
                .map(|v| match v {
                    Value::String(s) => !s.is_empty(),
                    Value::Null | Value::Bool(false) => false,
                    _ => true,
                })
                .unwrap_or(false)
        })
        .cloned()
        .collect())
}

pub fn load_terminal_apps_data(
    catalog_path: Option<&Path>,
    extra_roots: &[PathBuf],
) -> Result<Vec<Value>, String> {
    let doc = load_catalog_doc(catalog_path, extra_roots)?;
    let Some(items) = doc.get("terminal_apps").and_then(|v| v.as_array()) else {
        return Ok(Vec::new());
    };
    Ok(items
        .iter()
        .filter(|it| {
            it.as_object()
                .and_then(|o| o.get("id"))
                .map(|v| match v {
                    Value::String(s) => !s.is_empty(),
                    Value::Null | Value::Bool(false) => false,
                    _ => true,
                })
                .unwrap_or(false)
        })
        .cloned()
        .collect())
}

// ------------------------------------------------------------------ Atomic Config Writers

pub fn atomic_write_text(path: &Path, text: &str, default_mode: u32) -> Result<(), String> {
    // Some people keep their settings elsewhere and have only a link here: the link stays.
    let real = fs::canonicalize(path).or_else(|_| fs::read_link(path).map(|to| path.parent().unwrap_or(Path::new("")).join(to)));
    let path = real.as_deref().unwrap_or(path);
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("failed to create directory {}: {e}", parent.display()))?;
        }
    }
    let mode = fs::metadata(path)
        .map(|m| m.permissions().mode() & 0o777)
        .unwrap_or(default_mode);

    let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("config");
    let tmp_path = path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(format!(".{file_name}.{pid}.{seq}.tmp"));

    let write_res = (|| -> Result<(), String> {
        let mut fh = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(mode)
            .open(&tmp_path)
            .map_err(|e| format!("failed to create temp file {}: {e}", tmp_path.display()))?;
        fh.write_all(text.as_bytes())
            .map_err(|e| format!("failed to write temp file: {e}"))?;
        let _ = fh.flush();
        let _ = fh.sync_all();
        drop(fh);
        let _ = fs::set_permissions(&tmp_path, fs::Permissions::from_mode(mode));
        fs::rename(&tmp_path, path)
            .map_err(|e| format!("failed to rename temp file into {}: {e}", path.display()))?;
        Ok(())
    })();

    if write_res.is_err() {
        let _ = fs::remove_file(&tmp_path);
    }
    write_res
}

fn json_entry_matches(existing: Option<&Value>, entry_style: &str, command: &str, args: &[String]) -> bool {
    let Some(obj) = existing.and_then(|v| v.as_object()) else {
        return false;
    };
    let expected_args: Vec<Value> = args.iter().map(|s| Value::String(s.clone())).collect();
    if entry_style == "opencode_local" {
        let mut expected_cmd = Vec::with_capacity(args.len() + 1);
        expected_cmd.push(Value::String(command.to_string()));
        expected_cmd.extend(expected_args);
        return obj.get("type").and_then(|v| v.as_str()) == Some("local")
            && obj.get("command").and_then(|v| v.as_array()) == Some(&expected_cmd)
            && obj.get("enabled") != Some(&Value::Bool(false));
    }
    if entry_style == "t3_transport" {
        let Some(transport) = obj.get("transport").and_then(|v| v.as_object()) else {
            return false;
        };
        return transport.get("type").and_then(|v| v.as_str()) == Some("stdio")
            && transport.get("command").and_then(|v| v.as_str()) == Some(command)
            && transport.get("args").and_then(|v| v.as_array()) == Some(&expected_args)
            && obj.get("enabled") != Some(&Value::Bool(false));
    }
    let base_ok = obj.get("command").and_then(|v| v.as_str()) == Some(command)
        && obj.get("args").and_then(|v| v.as_array()) == Some(&expected_args)
        && obj.get("disabled") != Some(&Value::Bool(true))
        && obj.get("enabled") != Some(&Value::Bool(false));
    if !base_ok {
        return false;
    }
    if entry_style == "stdio_type" {
        match obj.get("type") {
            None => true,
            Some(Value::String(s)) => s == "stdio",
            Some(_) => false,
        }
    } else {
        true
    }
}

fn build_json_entry(existing: Option<&Value>, entry_style: &str, command: &str, args: &[String]) -> Value {
    let mut entry: Map<String, Value> = existing
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();
    let args_val: Vec<Value> = args.iter().map(|s| Value::String(s.clone())).collect();
    if entry_style == "opencode_local" {
        let mut cmd_arr = Vec::with_capacity(args.len() + 1);
        cmd_arr.push(Value::String(command.to_string()));
        cmd_arr.extend(args_val);
        entry.insert("type".to_string(), Value::String("local".to_string()));
        entry.insert("command".to_string(), Value::Array(cmd_arr));
        entry.insert("enabled".to_string(), Value::Bool(true));
        return Value::Object(entry);
    }
    if entry_style == "t3_transport" {
        entry.insert("enabled".to_string(), Value::Bool(true));
        entry.insert(
            "transport".to_string(),
            json!({
                "type": "stdio",
                "command": command,
                "args": args_val,
                "env": [],
            }),
        );
        return Value::Object(entry);
    }
    if entry_style == "stdio_type" {
        entry.insert("type".to_string(), Value::String("stdio".to_string()));
    }
    entry.insert("command".to_string(), Value::String(command.to_string()));
    entry.insert("args".to_string(), Value::Array(args_val));
    if entry.get("disabled") == Some(&Value::Bool(true)) {
        entry.remove("disabled");
    }
    if entry.get("enabled") == Some(&Value::Bool(false)) {
        entry.insert("enabled".to_string(), Value::Bool(true));
    }
    Value::Object(entry)
}

fn attach_json_config(
    path: &Path,
    installed: bool,
    servers_key: &str,
    entry_style: &str,
    command: &str,
    args: &[String],
    dry_run: bool,
) -> Value {
    let path_str = path.to_string_lossy().into_owned();
    if !installed {
        return json!({ "path": path_str, "status": "skipped", "reason": "not installed" });
    }

    let mut data: Map<String, Value> = if path.is_file() {
        let raw = match fs::read_to_string(path) {
            Ok(s) => s,
            Err(e) => return json!({ "path": path_str, "status": "skipped", "reason": format!("read error: {e}") }),
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            Map::new()
        } else {
            let parsed: Value = match serde_json::from_str(trimmed) {
                Ok(v) => v,
                Err(e) => {
                    return json!({
                        "path": path_str,
                        "status": "skipped",
                        "reason": format!("invalid json: {e}"),
                    })
                }
            };
            match parsed.as_object() {
                Some(obj) => obj.clone(),
                None => {
                    return json!({
                        "path": path_str,
                        "status": "skipped",
                        "reason": "json root is not an object",
                    })
                }
            }
        }
    } else {
        Map::new()
    };

    if let Some(existing_servers) = data.get(servers_key) {
        if !existing_servers.is_object() {
            return json!({
                "path": path_str,
                "status": "skipped",
                "reason": format!("{servers_key} is not an object"),
            });
        }
    } else {
        data.insert(servers_key.to_string(), Value::Object(Map::new()));
    }

    let servers = data
        .get_mut(servers_key)
        .and_then(|v| v.as_object_mut())
        .expect("verified object");

    let existing = servers.get(SERVER_NAME);
    if json_entry_matches(existing, entry_style, command, args) {
        return json!({ "path": path_str, "status": "already_attached", "updated": false });
    }

    let updated_existing = servers.contains_key(SERVER_NAME);
    let new_entry = build_json_entry(existing, entry_style, command, args);
    servers.insert(SERVER_NAME.to_string(), new_entry);

    let mut rendered = serde_json::to_string_pretty(&Value::Object(data))
        .unwrap_or_else(|_| "{}".to_string());
    rendered.push('\n');

    if !dry_run {
        if let Err(e) = atomic_write_text(path, &rendered, 0o600) {
            return json!({ "path": path_str, "status": "skipped", "reason": e });
        }
    }
    json!({ "path": path_str, "status": "attached", "updated": updated_existing })
}

// ------------------------------------------------------------------ TOML and YAML Settings
// The same rules as the app's own writer (`HarnessMCPInstaller.swift`): the same file gives the same bytes. Only headers and keys
// are read, line by line. What is not understood is an error, and then nothing is written.

const UNREADABLE: &str = "its settings have something in them that xdive can’t read, so nothing was changed";
type Readable<T> = Result<T, &'static str>;

/// A file's text with xdive's entry in it: whether it had one, and the new text, or None when that entry is right already.
type WithXdive = fn(&str, &str, &str, &[String]) -> Readable<(bool, Option<String>)>;

fn attach_text_config(
    path: &Path,
    installed: bool,
    servers_key: &str,
    command: &str,
    args: &[String],
    dry_run: bool,
    with_xdive: WithXdive,
) -> Value {
    let path_str = path.to_string_lossy().into_owned();
    let skipped = |reason: &str| json!({ "path": path_str, "status": "skipped", "reason": reason });
    if !installed {
        return skipped("not installed");
    }
    let raw = match path.is_file().then(|| fs::read_to_string(path)).transpose() {
        Ok(raw) => raw.unwrap_or_default(),
        Err(e) => return skipped(&format!("read error: {e}")),
    };
    let (updated, text) = match with_xdive(&raw, servers_key, command, args) {
        Ok((_, None)) => return json!({ "path": path_str, "status": "already_attached", "updated": false }),
        Ok((updated, Some(text))) => (updated, text),
        Err(e) => return skipped(e),
    };
    // Read once more before it is written: xdive has to be in it, and right.
    if with_xdive(&text, servers_key, command, args) != Ok((true, None)) {
        return skipped(UNREADABLE);
    }
    if !dry_run {
        if let Err(e) = atomic_write_text(path, &text, 0o600) {
            return skipped(&e);
        }
    }
    json!({ "path": path_str, "status": "attached", "updated": updated })
}

/// The lines of a file, and what each has before its line break: nothing, or a return in a file with Windows line ends.
fn split_lines(text: &str) -> (Vec<String>, &'static str) {
    let mut lines: Vec<String> = text.split('\n').map(String::from).collect();
    let cr = if lines[0].ends_with('\r') { "\r" } else { "" };
    if let Some(last) = lines.last_mut().filter(|last| !last.is_empty()) {
        last.push_str(cr);
    }
    (lines, cr)
}

fn join_lines(mut lines: Vec<String>) -> String {
    if lines.last().is_some_and(|last| !last.is_empty()) {
        lines.push(String::new());
    }
    lines.join("\n")
}

/// The command and its arguments, as both TOML and YAML write them.
fn written(command: &str, args: &[String]) -> (String, String) {
    let quote = |text: &str| Value::from(text).to_string();
    (quote(command), format!("[{}]", args.iter().map(|arg| quote(arg)).collect::<Vec<_>>().join(", ")))
}

fn is_blank(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\r')
}

/// Nothing or a comment.
fn is_done(rest: &str) -> bool {
    let rest = rest.trim_start_matches(is_blank);
    rest.is_empty() || rest.starts_with('#')
}

/// The text in the quotes `line` begins with, and what stands behind them. None when it begins with none.
fn quoted(line: &str) -> Readable<Option<(String, &str)>> {
    let Some(quote) = line.chars().next().filter(|c| matches!(c, '"' | '\'')) else {
        return Ok(None);
    };
    let mut escaped = false;
    let closes = |c: char| {
        let closes = c == quote && !escaped;
        escaped = quote == '"' && c == '\\' && !escaped;
        closes
    };
    let end = line[1..].find(closes).ok_or(UNREADABLE)? + 1;
    let inside = &line[1..end];
    let text = if quote == '"' && inside.contains('\\') {
        serde_json::from_str(&line[..=end]).map_err(|_| UNREADABLE)?
    } else {
        inside.to_string()
    };
    Ok(Some((text, &line[end + 1..])))
}

/// One text, in quotes or, where `bare` words are texts too (YAML), without.
fn scalar(text: &str, bare: bool) -> Option<String> {
    match quoted(text.trim_start_matches(is_blank)).ok()? {
        Some((text, rest)) => is_done(rest).then_some(text),
        None => bare.then(|| yaml_value(text).0.to_string()),
    }
}

/// The texts of a list, over as many lines as it takes: `["a", 'b']`, and in YAML also `[a, b]` or a line `- a` for each.
fn list(text: &str, bare: bool) -> Option<Vec<String>> {
    fn skip(mut rest: &str) -> &str {
        loop {
            rest = rest.trim_start();
            if !rest.starts_with('#') {
                return rest;
            }
            rest = rest.find('\n').map_or("", |end| &rest[end..]);
        }
    }
    let Some(mut rest) = skip(text).strip_prefix('[') else {
        return skip(text).lines().map(|line| scalar(line.trim_start().strip_prefix("- ").filter(|_| bare)?, bare)).collect();
    };
    let mut items = Vec::new();
    loop {
        rest = skip(rest);
        if let Some(behind) = rest.strip_prefix(']') {
            return skip(behind).is_empty().then_some(items);
        }
        let (item, behind) = match quoted(rest).ok()? {
            Some(item) => item,
            None => rest.find([',', ']']).filter(|_| bare).map(|end| (rest[..end].trim().to_string(), &rest[end..]))?,
        };
        items.push(item);
        rest = skip(behind);
        rest = rest.strip_prefix(',').or(rest.starts_with(']').then_some(rest))?;
    }
}

/// Whether an entry, as its keys and what stands behind each, starts this command and is not turned off.
fn is_right(entry: &[(String, String)], bare: bool, command: &str, args: &[String]) -> bool {
    let says = |key: &str| {
        let mut all = entry.iter().filter(|(name, _)| name == key).map(|(_, text)| text.as_str());
        all.next().filter(|_| all.next().is_none())
    };
    let off = |text: &str| matches!(text.split('#').next().unwrap_or("").trim().to_ascii_lowercase().as_str(), "false" | "no" | "off");
    says("command").and_then(|text| scalar(text, bare)).as_deref() == Some(command)
        && says("args").and_then(|text| list(text, bare)).as_deref() == Some(args)
        && !entry.iter().any(|(name, text)| name == "enabled" && off(text))
}

fn toml_with_xdive(raw: &str, servers_key: &str, command: &str, args: &[String]) -> Readable<(bool, Option<String>)> {
    let (mut lines, cr) = split_lines(raw);
    let (command_text, args_text) = written(command, args);
    let (command_line, args_line) = (format!("command = {command_text}{cr}"), format!("args = {args_text}{cr}"));
    let Some((header, parts)) = toml_table(&lines, servers_key)? else {
        if lines.last().is_some_and(String::is_empty) {
            lines.pop();
        }
        lines.extend([cr.to_string(), format!("[{servers_key}.{SERVER_NAME}]{cr}"), command_line, args_line]);
        return Ok((false, Some(join_lines(lines))));
    };
    let mut entry = Vec::new();
    let mut kept: Vec<String> = Vec::new();
    let (mut has_command, mut has_args) = (false, false);
    for (key, at) in &parts {
        let text = lines[at.clone()].join("\n");
        let key = if let [key] = key.as_slice() { key.as_str() } else { "" };
        if !key.is_empty() {
            entry.push((key.to_string(), toml_names(&text)?.1[1..].to_string()));
        }
        match key {
            "command" if !std::mem::replace(&mut has_command, true) => kept.push(command_line.clone()),
            "args" if !std::mem::replace(&mut has_args, true) => kept.push(args_line.clone()),
            "command" | "args" => {}
            "enabled" if lines[at.start].contains("false") => kept.push(format!("enabled = true{cr}")),
            _ => kept.extend_from_slice(&lines[at.clone()]),
        }
    }
    if is_right(&entry, false, command, args) {
        return Ok((true, None));
    }
    if !has_command {
        kept.insert(0, command_line);
    }
    if !has_args {
        kept.insert(1, args_line);
    }
    lines.splice(header + 1..parts.last().map_or(header + 1, |(_, at)| at.end), kept);
    Ok((true, Some(join_lines(lines))))
}

/// The names in `mcp_servers."xdive"`, and what stands behind them.
fn toml_names(line: &str) -> Readable<(Vec<String>, &str)> {
    let (mut names, mut rest) = (Vec::new(), line);
    loop {
        rest = rest.trim_start_matches(is_blank);
        let bare = rest.find(|c: char| !c.is_ascii_alphanumeric() && c != '_' && c != '-').unwrap_or(rest.len());
        let (name, behind) = quoted(rest)?.unwrap_or_else(|| (rest[..bare].to_string(), &rest[bare..]));
        if behind.len() == rest.len() {
            return Err(UNREADABLE);
        }
        names.push(name);
        rest = behind.trim_start_matches(is_blank);
        match rest.strip_prefix('.') {
            Some(more) => rest = more,
            None => return Ok((names, rest)),
        }
    }
}

/// The lines that begin something. The others go on with a list or a long text from a line above.
fn toml_starts(lines: &[String]) -> Readable<Vec<usize>> {
    let (mut starts, mut open, mut deep) = (Vec::new(), String::new(), 0);
    for (at, line) in lines.iter().enumerate() {
        if open.is_empty() && deep == 0 {
            starts.push(at);
        }
        let mut rest = line.as_str();
        while let Some(now) = rest.chars().next() {
            let mut behind = rest.chars();
            behind.next();
            if !open.is_empty() {
                if rest.starts_with(&open) {
                    // A long text may end with quotes of its own.
                    rest = if open.len() == 3 { rest.trim_start_matches(now) } else { behind.as_str() };
                    open.clear();
                    continue;
                }
                if now == '\\' && open.starts_with('"') {
                    behind.next();
                }
            } else {
                match now {
                    '#' => break,
                    '"' | '\'' => {
                        let long = now.to_string().repeat(3);
                        open = if rest.starts_with(&long) { long } else { now.to_string() };
                        rest = &rest[open.len()..];
                        continue;
                    }
                    '[' | '{' => deep += 1,
                    ']' | '}' => deep -= 1,
                    _ => {}
                }
            }
            rest = behind.as_str();
        }
        if open.len() == 1 || deep < 0 {
            return Err(UNREADABLE);
        }
    }
    if open.is_empty() && deep == 0 { Ok(starts) } else { Err(UNREADABLE) }
}

/// The line of a table's header, and what stands below it with the lines each part takes.
type TomlTable = (usize, Vec<(Vec<String>, Range<usize>)>);

/// xdive's own table. None when there is none.
fn toml_table(lines: &[String], servers_key: &str) -> Readable<Option<TomlTable>> {
    let own = [servers_key.to_string(), SERVER_NAME.to_string()];
    let starts = toml_starts(lines)?;
    let (mut table, mut found) = (Vec::new(), None::<TomlTable>);
    for (nth, &at) in starts.iter().enumerate() {
        let line = lines[at].trim_start_matches(is_blank);
        if line.starts_with('[') {
            let ends = if line.starts_with("[[") { "]]" } else { "]" };
            let (names, rest) = toml_names(&line[ends.len()..])?;
            let closed = rest.strip_prefix(ends).is_some_and(is_done);
            if !closed || (ends == "]]" && own.starts_with(&names)) || (names == own && found.is_some()) {
                return Err(UNREADABLE);
            }
            if names == own {
                found = Some((at, Vec::new()));
            }
            table = names;
            continue;
        }
        let mut key = Vec::new();
        if !is_done(line) {
            let (names, rest) = toml_names(line)?;
            // `mcp_servers = { … }`, `mcp_servers.xdive.command = …` and `xdive = { … }` leave no room for a table.
            if !rest.starts_with('=') || (table.is_empty() && names[0] == own[0]) || (table == own[..1] && names[0] == own[1]) {
                return Err(UNREADABLE);
            }
            key = names;
        }
        if let Some((_, parts)) = found.as_mut().filter(|_| table == own) {
            parts.push((key, at..starts.get(nth + 1).copied().unwrap_or(lines.len())));
        }
    }
    Ok(found)
}

fn yaml_with_xdive(raw: &str, servers_key: &str, command: &str, args: &[String]) -> Readable<(bool, Option<String>)> {
    let (mut lines, cr) = split_lines(raw);
    let servers = yaml_servers(&lines, servers_key)?;
    let pad = " ".repeat(servers.as_ref().map_or(2, |servers| servers.indent));
    let (command_text, args_text) = written(command, args);
    let entry = [
        format!("{pad}{SERVER_NAME}:{cr}"),
        format!("{pad}{pad}command: {command_text}{cr}"),
        format!("{pad}{pad}args: {args_text}{cr}"),
    ];
    let Some(servers) = servers else {
        if lines.last().is_some_and(String::is_empty) {
            lines.pop();
        }
        lines.push(format!("{servers_key}:{cr}"));
        lines.extend(entry);
        return Ok((false, Some(join_lines(lines))));
    };
    let updated = servers.own.is_some();
    if let Some(own) = servers.own {
        if yaml_entry(&lines[own.clone()]).is_some_and(|entry| is_right(&entry, true, command, args)) {
            return Ok((true, None));
        }
        // A part with a name (&name) may be used again elsewhere in the file.
        if lines[own.clone()].iter().any(|line| line.contains(" &")) {
            return Err(UNREADABLE);
        }
        lines.splice(own, entry);
    } else {
        if servers.end == lines.len() && lines.last().is_some_and(String::is_empty) {
            lines[servers.end - 1] = cr.to_string();
        }
        lines.splice(servers.end..servers.end, entry);
        if let Some(emptied) = servers.emptied {
            lines[servers.header] = emptied + cr;
        }
    }
    Ok((updated, Some(join_lines(lines))))
}

/// The keys of an entry and what stands behind each, its further lines too. None when it is not written key by key.
fn yaml_entry(own: &[String]) -> Option<Vec<(String, String)>> {
    let mut entry: Vec<(String, String)> = Vec::new();
    let mut indent = None;
    if !is_done(yaml_key(&own[0]).ok()??.1) {
        return None;
    }
    for line in own[1..].iter().filter(|line| !is_done(line)) {
        let depth = yaml_depth(line);
        let key = if depth == *indent.get_or_insert(depth) { yaml_key(line).ok()? } else { None };
        match key {
            Some((name, rest)) => entry.push((name, rest.to_string())),
            None => entry.last_mut()?.1.extend(["\n", line]),
        }
    }
    Some(entry)
}

fn yaml_depth(line: &str) -> usize {
    line.len() - line.trim_start_matches(' ').len()
}

/// The key a line begins with, and what stands behind its colon. None for a line of a list, or one that closes something.
fn yaml_key(line: &str) -> Readable<Option<(String, &str)>> {
    let ends = |rest: &str| rest.chars().next().is_none_or(is_blank);
    let text = line.trim_start_matches(is_blank);
    if text.starts_with(['}', ']']) || text.strip_prefix('-').is_some_and(ends) {
        return Ok(None);
    }
    let own = quoted(text)?;
    let from = own.as_ref().map_or(text, |(_, rest)| *rest);
    let colon = from.match_indices(':').map(|(at, _)| at).find(|at| ends(&from[at + 1..])).ok_or(UNREADABLE)?;
    let bare = from[..colon].trim();
    let odd = if own.is_some() { !bare.is_empty() } else { text.starts_with(|c: char| "&*!?{[|>%@`,\u{FEFF}".contains(c)) };
    if odd || bare.contains(" #") {
        return Err(UNREADABLE);
    }
    Ok(Some((own.map_or_else(|| bare.to_string(), |(name, _)| name), &from[colon + 1..])))
}

/// What stands behind a colon, and the comment behind that.
fn yaml_value(rest: &str) -> (&str, &str) {
    let sign = rest.match_indices('#').map(|(at, _)| at).find(|&at| rest[..at].ends_with(is_blank)).unwrap_or(rest.len());
    (rest[..sign].trim(), rest[sign..].trim())
}

/// The servers' part of a YAML file.
struct YamlServers {
    /// The line it begins with.
    header: usize,
    /// That line without its value, when the value says there are none.
    emptied: Option<String>,
    /// How far its entries are indented.
    indent: usize,
    /// xdive's own lines.
    own: Option<Range<usize>>,
    /// Where a new entry goes.
    end: usize,
}

/// None when there is no such part.
fn yaml_servers(lines: &[String], servers_key: &str) -> Readable<Option<YamlServers>> {
    let depth = |at: usize| yaml_depth(&lines[at]);
    let real: Vec<usize> = (0..lines.len()).filter(|&at| !is_done(&lines[at])).collect();
    let mut keys: Vec<(usize, String, &str)> = Vec::new();
    for &at in real.iter().filter(|&&at| at != real[0] || lines[at].trim() != "---") {
        if depth(at) == 0 {
            keys.extend(yaml_key(&lines[at])?.map(|(name, rest)| (at, name, rest)));
        }
        if keys.last().is_none_or(|(_, name, _)| name == "<<") || lines[at].starts_with('\t') {
            return Err(UNREADABLE);
        }
    }
    let Some(first) = keys.iter().position(|(_, name, _)| name == servers_key) else {
        return Ok(None);
    };
    let (header, _, rest) = keys[first];
    let stop = keys.get(first + 1).map_or(lines.len(), |key| key.0);
    let below: Vec<usize> = real.iter().copied().filter(|&at| at > header && at < stop).collect();
    let indent = below.first().map_or(2, |&at| depth(at));
    let (value, comment) = yaml_value(rest);
    let says_none = below.is_empty() && ["{}", "null", "~"].contains(&value.replace(' ', "").as_str());
    if keys[first + 1..].iter().any(|(_, name, _)| name == servers_key)
        || indent == 0
        || !(value.is_empty() || says_none)
        || below.iter().any(|&at| depth(at) < indent || lines[at][depth(at)..].starts_with('\t'))
    {
        return Err(UNREADABLE);
    }
    let mut entries: Vec<(usize, String)> = Vec::new();
    for &at in below.iter().filter(|&&at| depth(at) == indent) {
        entries.extend(yaml_key(&lines[at])?.map(|(name, _)| (at, name)));
    }
    let own: Vec<usize> = (0..entries.len()).filter(|&nth| entries[nth].1 == SERVER_NAME).collect();
    if entries.first().map(|entry| entry.0) != below.first().copied() || own.len() > 1 {
        return Err(UNREADABLE);
    }
    // A comment at the edge that has a colon in it stays below what is written, unless an entry goes on after it.
    let end = |from: usize, to: usize| {
        let edge = |at: &usize| {
            let next = below.iter().find(|&next| next > at && *next < to);
            !lines[*at].is_empty() && depth(*at) == 0 && lines[*at].contains(':') && next.is_none_or(|next| entries.iter().any(|entry| entry.0 == *next))
        };
        (from..to).find(edge).unwrap_or(to)
    };
    Ok(Some(YamlServers {
        header,
        emptied: (!value.is_empty()).then(|| {
            let line = &lines[header];
            format!("{}{}{comment}", &line[..line.len() - rest.len()], if comment.is_empty() { "" } else { " " })
        }),
        indent,
        own: own.first().map(|&nth| entries[nth].0..end(entries[nth].0 + 1, entries.get(nth + 1).map_or(stop, |next| next.0))),
        end: end(header + 1, stop),
    }))
}

fn attach_from_spec(
    root: &Path,
    item: &Value,
    spec: &Map<String, Value>,
    command: &str,
    args: &[String],
    dry_run: bool,
) -> Value {
    let app_bundles: Vec<String> = item
        .get("app_bundles")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();
    let apps_dirs = default_apps_dirs(root);
    let installed_app = app_bundles.iter().find(|name| apps_dirs.iter().any(|dir| dir.join(name).is_dir()));
    let for_app = installed_app.and_then(|name| spec.get("config_by_app")?.get(name.as_str()));
    let mut rel_targets: Vec<String> = Vec::new();
    if let Some(arr) = spec.get("targets").and_then(|v| v.as_array()) {
        for t in arr {
            if let Some(s) = t.as_str().filter(|s| !s.is_empty()) {
                if !rel_targets.iter().any(|x| x == s) {
                    rel_targets.push(s.to_string());
                }
            }
        }
    }
    if let Some(cp) = for_app.or_else(|| spec.get("config_path"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
    {
        if !rel_targets.iter().any(|x| x == cp) {
            rel_targets.insert(0, cp.to_string());
        }
    }
    if rel_targets.is_empty() {
        return json!({ "path": "", "status": "skipped", "reason": "no config_path" });
    }

    let require_file = spec
        .get("require_config_file")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let detect_dirs: Vec<PathBuf> = spec
        .get("detect_dirs")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(|s| root.join(s)))
                .collect()
        })
        .unwrap_or_default();
    let binaries: Vec<String> = item
        .get("binaries")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default();

    let search_path = default_path_env(root, None);
    let app_found = installed_app.is_some() || !app_bundles.is_empty() && find_app_bundle(&app_bundles, &apps_dirs).is_some();
    let bin_found = binaries.iter().any(|b| which_in_path(b, &search_path).is_some());
    let dir_found = detect_dirs.iter().any(|d| d.is_dir());

    let fmt = spec
        .get("format")
        .and_then(|v| v.as_str())
        .unwrap_or("json")
        .to_ascii_lowercase();
    let default_servers_key = if matches!(fmt.as_str(), "toml" | "yaml") {
        "mcp_servers"
    } else {
        "mcpServers"
    };
    let servers_key = spec
        .get("servers_key")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(default_servers_key);
    let entry_style = spec
        .get("entry_style")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("standard");

    let run_one = |path: &Path| -> Value {
        let installed = if require_file {
            path.is_file()
        } else {
            path.is_file() || dir_found || app_found || bin_found
        };
        match fmt.as_str() {
            "toml" => attach_text_config(path, installed, servers_key, command, args, dry_run, toml_with_xdive),
            "yaml" => attach_text_config(path, installed, servers_key, command, args, dry_run, yaml_with_xdive),
            _ => attach_json_config(path, installed, servers_key, entry_style, command, args, dry_run),
        }
    };

    if rel_targets.len() == 1 {
        return run_one(&root.join(&rel_targets[0]));
    }

    let mut per_target: Vec<Value> = Vec::with_capacity(rel_targets.len());
    let mut paths: Vec<String> = Vec::with_capacity(rel_targets.len());
    let mut any_attached = false;
    let mut all_already = true;
    let mut any_updated = false;
    for rel in &rel_targets {
        let p = root.join(rel);
        paths.push(p.to_string_lossy().into_owned());
        let res = run_one(&p);
        let st = res.get("status").and_then(|v| v.as_str()).unwrap_or("skipped");
        if st == "attached" {
            any_attached = true;
            all_already = false;
            if res.get("updated").and_then(|v| v.as_bool()) == Some(true) {
                any_updated = true;
            }
        } else if st != "already_attached" {
            all_already = false;
        }
        per_target.push(res);
    }
    let agg_status = if any_attached {
        "attached"
    } else if all_already {
        "already_attached"
    } else {
        "skipped"
    };
    json!({
        "path": paths.first().cloned().unwrap_or_default(),
        "paths": paths,
        "status": agg_status,
        "updated": any_updated,
        "targets": per_target,
    })
}

pub fn attach_all_harnesses(
    home: Option<&Path>,
    bundled_python: Option<&Path>,
    executable: Option<&str>,
    dry_run: bool,
    harnesses: Option<&[String]>,
    catalog_path: Option<&Path>,
    extra_roots: &[PathBuf],
) -> Result<Value, String> {
    let root = home.map(PathBuf::from).unwrap_or_else(default_home_dir);
    let (command, args) = resolve_mcp_command(bundled_python, executable)?;
    let only: Option<HashSet<String>> = harnesses.and_then(|list| {
        let set: HashSet<String> = list
            .iter()
            .map(|h| h.trim().to_ascii_lowercase())
            .filter(|h| !h.is_empty())
            .collect();
        if set.is_empty() {
            None
        } else {
            Some(set)
        }
    });

    let catalog = load_harness_catalog_data(catalog_path, extra_roots)?;
    let mut attached: Vec<String> = Vec::new();
    let mut already_attached: Vec<String> = Vec::new();
    let mut skipped: Vec<String> = Vec::new();
    let mut details: Map<String, Value> = Map::new();

    for item in catalog {
        let Some(spec) = item.get("mcp_config").and_then(|v| v.as_object()) else {
            continue;
        };
        if spec
            .get("config_path")
            .and_then(|v| v.as_str())
            .map(|s| s.is_empty())
            .unwrap_or(true)
        {
            continue;
        }
        let harness_id = item
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let aliases: HashSet<String> = item
            .get("aliases")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(|s| s.trim().to_ascii_lowercase()))
                    .collect()
            })
            .unwrap_or_default();

        if let Some(ref only_set) = only {
            if !only_set.contains(&harness_id) && aliases.is_disjoint(only_set) {
                continue;
            }
        } else if spec.get("auto_attach").and_then(|v| v.as_bool()) == Some(false) {
            continue;
        }

        let info = attach_from_spec(&root, &item, spec, &command, &args, dry_run);
        let status = info.get("status").and_then(|v| v.as_str()).unwrap_or("skipped");
        if status == "attached" {
            attached.push(harness_id.clone());
        } else if status == "already_attached" {
            already_attached.push(harness_id.clone());
        } else {
            skipped.push(harness_id.clone());
        }
        details.insert(harness_id, info);
    }

    Ok(json!({
        "ok": true,
        "command": command,
        "args": args,
        "attached": attached,
        "already_attached": already_attached,
        "skipped": skipped,
        "details": details,
        "dry_run": dry_run,
    }))
}

// ------------------------------------------------------------------ Installed Harnesses & Open-In

fn default_apps_dirs(home: &Path) -> Vec<PathBuf> {
    vec![
        PathBuf::from("/Applications"),
        home.join("Applications"),
        PathBuf::from("/System/Applications/Utilities"),
    ]
}

fn default_path_env(home: &Path, path_env: Option<&str>) -> String {
    if let Some(p) = path_env {
        return p.to_string();
    }
    let base = env::var("PATH").unwrap_or_default();
    let mut parts: Vec<String> = Vec::new();
    if !base.is_empty() {
        parts.push(base);
    }
    for d in EXTRA_BIN_DIRS {
        parts.push((*d).to_string());
    }
    parts.push(home.join(".local/bin").to_string_lossy().into_owned());
    parts.push(home.join(".hermes/bin").to_string_lossy().into_owned());
    parts.push(home.join(".npm-global/bin").to_string_lossy().into_owned());
    parts.join(":")
}

fn find_app_bundle(bundle_names: &[String], apps_dirs: &[PathBuf]) -> Option<PathBuf> {
    let stems: Vec<String> = bundle_names
        .iter()
        .filter(|n| !n.is_empty())
        .map(|n| {
            if n.to_ascii_lowercase().ends_with(".app") {
                n[..n.len() - 4].to_string()
            } else {
                n.clone()
            }
        })
        .collect();

    for directory in apps_dirs {
        if !directory.is_dir() {
            continue;
        }
        for name in bundle_names {
            let candidate = directory.join(name);
            if candidate.exists() {
                return Some(candidate);
            }
        }
        let Ok(rd) = fs::read_dir(directory) else {
            continue;
        };
        let mut entries: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
        entries.sort_by(|a, b| {
            let an = a
                .file_name()
                .map(|s| s.to_string_lossy().to_ascii_lowercase())
                .unwrap_or_default();
            let bn = b
                .file_name()
                .map(|s| s.to_string_lossy().to_ascii_lowercase())
                .unwrap_or_default();
            an.cmp(&bn)
        });
        for stem in &stems {
            let prefix = format!("{} ", stem.to_ascii_lowercase());
            for entry in &entries {
                let ename = entry
                    .file_name()
                    .map(|s| s.to_string_lossy().to_ascii_lowercase())
                    .unwrap_or_default();
                if ename.ends_with(".app") && ename.starts_with(&prefix) {
                    return Some(entry.clone());
                }
            }
        }
    }
    None
}

#[derive(Debug, Clone, Default)]
pub struct BundlePlistInfo {
    pub bundle_id: Option<String>,
    pub url_schemes: Vec<String>,
}

/// Probe `Contents/Info.plist` for `CFBundleIdentifier` and `CFBundleURLSchemes`.
/// Supports XML plists directly and falls back to `plutil -convert json -o -` for binary plists.
pub fn probe_bundle_info_plist(app_path: &Path) -> BundlePlistInfo {
    let plist_path = app_path.join("Contents").join("Info.plist");
    if !plist_path.is_file() {
        return BundlePlistInfo::default();
    }
    let bytes = match fs::read(&plist_path) {
        Ok(b) => b,
        Err(_) => return BundlePlistInfo::default(),
    };
    // Binary plist starts with "bplist00"
    if bytes.starts_with(b"bplist") {
        if let Ok(out) = Command::new("plutil")
            .args(["-convert", "json", "-o", "-"])
            .arg(&plist_path)
            .output()
        {
            if out.status.success() {
                if let Ok(val) = serde_json::from_slice::<Value>(&out.stdout) {
                    return extract_plist_json_info(&val);
                }
            }
        }
        return BundlePlistInfo::default();
    }
    // Lightweight XML plist parser (handles CFBundleIdentifier + CFBundleURLSchemes without subprocess)
    let text = String::from_utf8_lossy(&bytes);
    let mut info = BundlePlistInfo::default();
    if let Some(pos) = text.find("<key>CFBundleIdentifier</key>") {
        let rest = &text[pos + "<key>CFBundleIdentifier</key>".len()..];
        if let Some(s_start) = rest.find("<string>") {
            let after = &rest[s_start + "<string>".len()..];
            if let Some(s_end) = after.find("</string>") {
                let bid = after[..s_end].trim();
                if !bid.is_empty() {
                    info.bundle_id = Some(bid.to_string());
                }
            }
        }
    }
    let mut cursor = text.as_ref();
    while let Some(pos) = cursor.find("<key>CFBundleURLSchemes</key>") {
        let rest = &cursor[pos + "<key>CFBundleURLSchemes</key>".len()..];
        if let Some(a_start) = rest.find("<array>") {
            let inside = &rest[a_start + "<array>".len()..];
            if let Some(a_end) = inside.find("</array>") {
                let mut chunk = &inside[..a_end];
                while let Some(s0) = chunk.find("<string>") {
                    let after = &chunk[s0 + "<string>".len()..];
                    if let Some(s1) = after.find("</string>") {
                        let scheme = after[..s1].trim().to_ascii_lowercase();
                        if !scheme.is_empty() && !info.url_schemes.contains(&scheme) {
                            info.url_schemes.push(scheme);
                        }
                        chunk = &after[s1 + "</string>".len()..];
                    } else {
                        break;
                    }
                }
                cursor = &inside[a_end + "</array>".len()..];
                continue;
            }
        }
        break;
    }
    info
}

fn extract_plist_json_info(val: &Value) -> BundlePlistInfo {
    let mut info = BundlePlistInfo::default();
    info.bundle_id = val
        .get("CFBundleIdentifier")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    if let Some(url_types) = val.get("CFBundleURLTypes").and_then(|v| v.as_array()) {
        for ut in url_types {
            if let Some(schemes) = ut.get("CFBundleURLSchemes").and_then(|v| v.as_array()) {
                for s in schemes {
                    if let Some(raw) = s.as_str() {
                        let clean = raw.trim().to_ascii_lowercase();
                        if !clean.is_empty() && !info.url_schemes.contains(&clean) {
                            info.url_schemes.push(clean);
                        }
                    }
                }
            }
        }
    }
    info
}

fn deep_merge_json(base: &mut Value, overlay: &Value) {
    match (base, overlay) {
        (Value::Object(b_map), Value::Object(o_map)) => {
            for (k, v) in o_map {
                if let Some(existing) = b_map.get_mut(k) {
                    deep_merge_json(existing, v);
                } else {
                    b_map.insert(k.clone(), v.clone());
                }
            }
        }
        (b, o) => {
            *b = o.clone();
        }
    }
}

/// Load optional `~/.xdive/harness-overrides.json` (or legacy `harnesses.override.json`)
/// and deep-merge by `id` over bundled `agent-harnesses.json`.
pub fn load_user_harness_overrides(home: &Path) -> Option<Value> {
    for rel in [".xdive/harness-overrides.json", ".xdive/harnesses.override.json"] {
        let p = home.join(rel);
        if p.is_file() {
            if let Ok(raw) = fs::read_to_string(&p) {
                if let Ok(val) = serde_json::from_str::<Value>(&raw) {
                    return Some(val);
                }
            }
        }
    }
    None
}

fn merge_items_by_id(mut base: Vec<Value>, overlay: &[Value]) -> Vec<Value> {
    for ov in overlay {
        let Some(ov_id) = ov.get("id").and_then(|v| v.as_str()).map(|s| s.trim().to_ascii_lowercase()) else {
            continue;
        };
        if ov_id.is_empty() {
            continue;
        }
        if let Some(existing) = base.iter_mut().find(|it| {
            it.get("id")
                .and_then(|v| v.as_str())
                .map(|s| s.trim().to_ascii_lowercase() == ov_id)
                .unwrap_or(false)
        }) {
            deep_merge_json(existing, ov);
        } else {
            base.push(ov.clone());
        }
    }
    base
}

fn load_merged_catalog_and_terminals(
    home: &Path,
    catalog_path: Option<&Path>,
    extra_roots: &[PathBuf],
) -> Result<(Vec<Value>, Vec<Value>), String> {
    let mut harnesses = load_harness_catalog_data(catalog_path, extra_roots)?;
    let mut terminals = load_terminal_apps_data(catalog_path, extra_roots)?;
    if let Some(ov) = load_user_harness_overrides(home) {
        if let Some(ov_h) = ov.get("harnesses").and_then(|v| v.as_array()) {
            harnesses = merge_items_by_id(harnesses, ov_h);
        }
        if let Some(ov_t) = ov.get("terminal_apps").and_then(|v| v.as_array()) {
            terminals = merge_items_by_id(terminals, ov_t);
        }
    }
    Ok((harnesses, terminals))
}

pub fn load_open_prefs(home: &Path) -> Value {
    let p = home.join(".xdive").join("harness-open-prefs.json");
    if let Ok(raw) = fs::read_to_string(&p) {
        if let Ok(val) = serde_json::from_str::<Value>(&raw) {
            if val.is_object() {
                return val;
            }
        }
    }
    json!({
        "schema_version": 1,
        "favorites": [],
        "order": [],
        "preferred_terminal": Value::Null,
    })
}

pub fn save_open_prefs(home: &Path, prefs: &Value) -> Result<Value, String> {
    let mut doc = load_open_prefs(home);
    if let (Some(dst), Some(src)) = (doc.as_object_mut(), prefs.as_object()) {
        dst.insert("schema_version".to_string(), json!(1));
        for k in ["favorites", "order", "preferred_terminal", "default_open_behavior", "per_actor_overrides"] {
            if let Some(v) = src.get(k) {
                dst.insert(k.to_string(), v.clone());
            }
        }
    }
    let p = home.join(".xdive").join("harness-open-prefs.json");
    let serialized = serde_json::to_string_pretty(&doc).map_err(|e| e.to_string())? + "\n";
    atomic_write_text(&p, &serialized, 0o600)?;
    Ok(doc)
}

fn find_app_bundle_with_info(
    bundle_ids: &[String],
    bundle_names: &[String],
    apps_dirs: &[PathBuf],
) -> Option<(PathBuf, BundlePlistInfo)> {
    // 1. Match by CFBundleIdentifier FIRST across installed .app bundles
    if !bundle_ids.is_empty() {
        let wanted_ids: Vec<String> = bundle_ids
            .iter()
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .collect();
        for directory in apps_dirs {
            let Ok(rd) = fs::read_dir(directory) else {
                continue;
            };
            let mut entries: Vec<PathBuf> = rd
                .flatten()
                .map(|e| e.path())
                .filter(|p| {
                    p.file_name()
                        .and_then(|n| n.to_str())
                        .map(|s| s.to_ascii_lowercase().ends_with(".app"))
                        .unwrap_or(false)
                })
                .collect();
            entries.sort();
            for entry in entries {
                let info = probe_bundle_info_plist(&entry);
                if let Some(ref bid) = info.bundle_id {
                    if wanted_ids.contains(&bid.to_ascii_lowercase()) {
                        return Some((entry, info));
                    }
                }
            }
        }
    }
    // 2. Fallback to exact/prefix bundle filename
    let path = find_app_bundle(bundle_names, apps_dirs)?;
    let info = probe_bundle_info_plist(&path);
    Some((path, info))
}

fn find_installed_terminal(
    apps_dirs: &[PathBuf],
    terminal_specs: &[Value],
    preferred_id: Option<&str>,
) -> Option<(String, PathBuf, Value)> {
    let mut ordered: Vec<&Value> = Vec::with_capacity(terminal_specs.len());
    if let Some(pref) = preferred_id.map(|s| s.trim().to_ascii_lowercase()).filter(|s| !s.is_empty()) {
        for s in terminal_specs {
            if s.get("id").and_then(|v| v.as_str()).map(|x| x.eq_ignore_ascii_case(&pref)).unwrap_or(false) {
                ordered.push(s);
            }
        }
    }
    for s in terminal_specs {
        if !ordered.iter().any(|o| std::ptr::eq(*o, s)) {
            ordered.push(s);
        }
    }
    for spec in ordered {
        let term_id = spec
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        if term_id.is_empty() {
            continue;
        }
        let bundle_ids: Vec<String> = spec
            .get("bundle_ids")
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|v| v.as_str().map(String::from)).collect())
            .unwrap_or_default();
        let bundles: Vec<String> = spec
            .get("app_bundles")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default();
        if let Some((found, _info)) = find_app_bundle_with_info(&bundle_ids, &bundles, apps_dirs) {
            return Some((term_id, found, spec.clone()));
        }
    }
    None
}

fn which_in_path(binary: &str, search_path: &str) -> Option<String> {
    if binary.is_empty() {
        return None;
    }
    if binary.contains('/') {
        let p = Path::new(binary);
        return is_executable_file(p).then(|| p.to_string_lossy().into_owned());
    }
    for dir in search_path.split(':') {
        if dir.is_empty() {
            continue;
        }
        let cand = Path::new(dir).join(binary);
        if is_executable_file(&cand) {
            return Some(cand.to_string_lossy().into_owned());
        }
    }
    None
}

/// The name a row's own program or app gives this chat: the value of one of its `session_env_keys` in the actor's `where`.
fn chat_name<'a>(actor: &'a Map<String, Value>, row: Option<&Value>) -> Option<&'a str> {
    let places = actor.get("where")?.as_object()?;
    row?.get("session_env_keys")?
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .find_map(|key| places.get(key)?.as_str().map(str::trim).filter(|s| !s.is_empty()))
}

/// The id a row's program knows this chat by: its own name for it, else the actor's session id, unless that id is the name
/// another program gave the chat.
fn session_in(actor: &Map<String, Value>, row: Option<&Value>, catalog: &[Value]) -> Option<String> {
    if let Some(own) = chat_name(actor, row) {
        return Some(own.to_string());
    }
    let sid = actor.get("session_id")?.as_str().map(str::trim).filter(|s| !s.is_empty())?;
    let anothers = catalog.iter().any(|other| chat_name(actor, Some(other)) == Some(sid));
    (!anothers).then(|| sid.to_string())
}

/// Whether one step of an `open_session` recipe can be taken: its host rule, and every value it needs.
fn step_can_run(step: &Value, is_host: bool, ctx: &HashMap<String, String>) -> bool {
    if step["require_same_host"] == true && !is_host {
        return false;
    }
    let mut needs = step["requires"].as_array().into_iter().flatten();
    needs.all(|r| r.as_str().is_some_and(|key| ctx.get(key).is_some_and(|v| !v.is_empty())))
}

/// An AI lives in an app when it has a value for one of that app's `session_env_keys`, whatever it calls itself. Else the
/// names have to agree.
fn lives_in(actor: Option<&Map<String, Value>>, row: &Value, harness_id: &str, provider: &str) -> bool {
    actor.is_some_and(|a| chat_name(a, Some(row)).is_some()) || actor_matches_harness(actor, harness_id, provider)
}

fn actor_matches_harness(actor: Option<&Map<String, Value>>, harness_id: &str, provider: &str) -> bool {
    let Some(actor) = actor else {
        return false;
    };
    let ah = actor
        .get("harness_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if !ah.is_empty() && ah == harness_id {
        return true;
    }
    let ap = actor
        .get("provider")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if !ap.is_empty() && (ap == provider || ap == harness_id) {
        return true;
    }
    let aid = actor
        .get("id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    aid.contains(harness_id) || (!provider.is_empty() && aid.contains(&format!(":{provider}:")))
}

pub fn list_installed_harnesses(
    apps_dirs: Option<&[PathBuf]>,
    path_env: Option<&str>,
    home: Option<&Path>,
    catalog_path: Option<&Path>,
    actor: Option<&Map<String, Value>>,
    extra_roots: &[PathBuf],
) -> Result<Value, String> {
    let root = home.map(PathBuf::from).unwrap_or_else(default_home_dir);
    let dirs = apps_dirs
        .map(|d| d.to_vec())
        .unwrap_or_else(|| default_apps_dirs(&root));
    let search_path = default_path_env(&root, path_env);
    let (catalog, terminal_specs) = load_merged_catalog_and_terminals(&root, catalog_path, extra_roots)?;
    let prefs = load_open_prefs(&root);
    let preferred_term = prefs.get("preferred_terminal").and_then(|v| v.as_str());
    let fav_list: Vec<String> = prefs
        .get("favorites")
        .and_then(|v| v.as_array())
        .map(|arr| arr.iter().filter_map(|v| v.as_str().map(|s| s.to_ascii_lowercase())).collect())
        .unwrap_or_default();
    let order_list: Vec<String> = prefs
        .get("order")
        .and_then(|v| v.as_array())
        .map(|arr| arr.iter().filter_map(|v| v.as_str().map(|s| s.to_ascii_lowercase())).collect())
        .unwrap_or_default();
    let terminal = find_installed_terminal(&dirs, &terminal_specs, preferred_term);

    let mut installed: Vec<Value> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();

    for item in &catalog {
        let hid = item
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let category = item
            .get("category")
            .and_then(|v| v.as_str())
            .unwrap_or("cli")
            .trim()
            .to_ascii_lowercase();
        if category == "protocol" {
            continue;
        }
        let name = item
            .get("name")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&hid)
            .to_string();

        let binaries: Vec<String> = item
            .get("binaries")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::trim))
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .collect()
            })
            .unwrap_or_default();

        let bundle_ids: Vec<String> = item
            .get("bundle_ids")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::trim))
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .collect()
            })
            .unwrap_or_default();

        let mut all_bundles: Vec<String> = item
            .get("app_bundles")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::trim))
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .collect()
            })
            .unwrap_or_default();
        if let Some(comp) = item.get("companion_app_bundles").and_then(|v| v.as_array()) {
            for v in comp {
                if let Some(s) = v.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    if !all_bundles.iter().any(|b| b == s) {
                        all_bundles.push(s.to_string());
                    }
                }
            }
        }

        let app_found = if all_bundles.is_empty() && bundle_ids.is_empty() {
            None
        } else {
            find_app_bundle_with_info(&bundle_ids, &all_bundles, &dirs)
        };
        let app_path = app_found.as_ref().map(|(p, _)| p.clone());
        let plist_info = app_found.as_ref().map(|(_, i)| i.clone()).unwrap_or_default();

        let mut binary_path: Option<String> = None;
        for bin in &binaries {
            if let Some(found) = which_in_path(bin, &search_path) {
                binary_path = Some(found);
                break;
            }
        }
        if app_path.is_none() && binary_path.is_none() {
            continue;
        }

        let provider = item
            .get("provider")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&hid)
            .to_ascii_lowercase();
        let is_host = lives_in(actor, item, &hid, &provider);
        let launch_kind = if app_path.is_some() && (category == "ide" || binary_path.is_none()) {
            "app"
        } else {
            "terminal"
        };
        let cli_resume_flag: Vec<String> = item
            .get("cli_resume_flag")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default();
        let accepts_workspace_arg = item
            .get("accepts_workspace_arg")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);

        let term_val = if launch_kind == "terminal" {
            terminal.as_ref().map(|(tid, _, _)| Value::String(tid.clone())).unwrap_or(Value::Null)
        } else {
            Value::Null
        };

        let mut url_schemes: Vec<String> = plist_info.url_schemes.clone();
        if let Some(decl_schemes) = item.get("url_schemes").and_then(|v| v.as_array()) {
            for s in decl_schemes {
                if let Some(raw) = s.as_str() {
                    let clean = raw.trim().to_ascii_lowercase();
                    if !clean.is_empty() && !url_schemes.contains(&clean) {
                        url_schemes.push(clean);
                    }
                }
            }
        }
        let resolved_bundle_id = plist_info
            .bundle_id
            .clone()
            .or_else(|| bundle_ids.first().cloned());
        let window_match_hints: Vec<String> = item
            .get("window_match_hints")
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|v| v.as_str().map(String::from)).collect())
            .unwrap_or_default();
        let is_favorite = fav_list.contains(&hid);
        seen_ids.insert(hid.clone());
        let mut row = json!({
            "id": hid,
            "name": name,
            "provider": provider,
            "category": category,
            "app_path": app_path.map(|p| p.to_string_lossy().into_owned()),
            "bundle_id": resolved_bundle_id,
            "url_schemes": url_schemes,
            "registered_url_schemes": plist_info.url_schemes,
            "window_match_hints": window_match_hints,
            "binary_path": binary_path,
            "launch_kind": launch_kind,
            "terminal": term_val,
            "is_host": is_host,
            "is_favorite": is_favorite,
            "cli_resume_flag": cli_resume_flag,
            "accepts_workspace_arg": accepts_workspace_arg,
        });
        let nobody = Map::new();
        let ctx = row.as_object().map(|r| resolve_open_context(actor.unwrap_or(&nobody), r, Some(item), &catalog, &root));
        let open_precision = item["open_session"]["steps"]
            .as_array()
            .zip(ctx.as_ref())
            .and_then(|(steps, ctx)| steps.iter().find(|step| step_can_run(step, is_host, ctx)))
            .and_then(|step| step["precision"].as_str())
            .unwrap_or(if launch_kind == "app" { "workspace_app" } else { "terminal_resume" });
        row["open_precision"] = json!(open_precision);
        installed.push(row);
    }

    for spec in &terminal_specs {
        let term_id = spec
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        if term_id.is_empty() || seen_ids.contains(&term_id) {
            continue;
        }
        let bundle_ids: Vec<String> = spec
            .get("bundle_ids")
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|v| v.as_str().map(String::from)).collect())
            .unwrap_or_default();
        let bundles: Vec<String> = spec
            .get("app_bundles")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default();
        let Some((term_app, plist_info)) = find_app_bundle_with_info(&bundle_ids, &bundles, &dirs) else {
            continue;
        };
        let name = spec
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(&term_id)
            .to_string();
        let is_favorite = fav_list.contains(&term_id);
        seen_ids.insert(term_id.clone());
        installed.push(json!({
            "id": term_id,
            "name": name,
            "provider": "local",
            "category": "terminal",
            "app_path": term_app.to_string_lossy().into_owned(),
            "bundle_id": plist_info.bundle_id.or_else(|| bundle_ids.first().cloned()),
            "url_schemes": plist_info.url_schemes,
            "binary_path": Value::Null,
            "launch_kind": "terminal",
            "terminal": term_id,
            "is_host": actor_matches_harness(actor, &term_id, "local"),
            "is_favorite": is_favorite,
            "open_precision": "terminal_resume",
        }));
    }

    installed.sort_by(|a, b| {
        let key = |h: &Value| {
            let hid = h.get("id").and_then(|v| v.as_str()).unwrap_or("").to_ascii_lowercase();
            // The app a chat is in comes before the program running inside it.
            let is_host = match h["is_host"].as_bool() {
                Some(true) if h["category"] != "cli" => 0u8,
                Some(true) => 1u8,
                _ => 2u8,
            };
            let is_fav = if fav_list.contains(&hid) { 0u8 } else { 1u8 };
            let order_pos = order_list
                .iter()
                .position(|x| x == &hid)
                .or_else(|| fav_list.iter().position(|x| x == &hid))
                .unwrap_or(usize::MAX);
            let is_term = if h.get("category").and_then(|v| v.as_str()) == Some("terminal") {
                1u8
            } else {
                0u8
            };
            let has_app = if h
                .get("app_path")
                .and_then(|v| v.as_str())
                .map(|s| !s.is_empty())
                .unwrap_or(false)
            {
                0u8
            } else {
                1u8
            };
            let name = h
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            (is_host, is_fav, order_pos, is_term, has_app, name)
        };
        key(a).cmp(&key(b))
    });

    let count = installed.len();
    Ok(json!({
        "ok": true,
        "harnesses": installed,
        "count": count,
        "terminal": terminal.map(|(tid, _, _)| tid),
        "prefs": prefs,
    }))
}

fn shlex_quote(s: &str) -> String {
    if s.is_empty() {
        return "''".to_string();
    }
    let safe = s.bytes().all(|b| {
        b.is_ascii_alphanumeric()
            || matches!(b, b'_' | b'@' | b'%' | b'+' | b'=' | b':' | b',' | b'.' | b'/' | b'-')
    });
    if safe {
        s.to_string()
    } else {
        format!("'{}'", s.replace('\'', "'\"'\"'"))
    }
}

fn build_cli_resume_command(
    harness: &Map<String, Value>,
    actor: &Map<String, Value>,
    session_id: Option<String>,
    resume_flags_by_id: &HashMap<String, Vec<String>>,
) -> String {
    let hid = harness.get("id").and_then(|v| v.as_str()).unwrap_or("");
    let binary = harness
        .get("binary_path")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(hid);
    let mut parts = vec![shlex_quote(binary)];
    if let Some(session_id) = session_id {
        let flags: Vec<String> = if let Some(arr) = harness.get("cli_resume_flag").and_then(|v| v.as_array()) {
            arr.iter()
                .filter_map(|v| v.as_str().map(String::from))
                .collect()
        } else {
            resume_flags_by_id
                .get(&hid.to_ascii_lowercase())
                .cloned()
                .unwrap_or_default()
        };
        if !flags.is_empty() {
            parts.extend(flags);
            parts.push(shlex_quote(&session_id));
        }
    }
    let mut cmd = parts.join(" ");
    let cwd = actor
        .get("cwd")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if !cwd.is_empty() && Path::new(cwd).is_dir() {
        cmd = format!("cd {} && {cmd}", shlex_quote(cwd));
    }
    cmd
}

fn write_launch_command(shell_command: &str) -> Result<String, String> {
    let launch_dir = default_home_dir().join(".xdive").join("launch");
    fs::create_dir_all(&launch_dir)
        .map_err(|e| format!("failed to create launch dir: {e}"))?;
    let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let path = launch_dir.join(format!("xdive-open-{pid}-{seq}.command"));
    let mut fh = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o700)
        .open(&path)
        .map_err(|e| format!("failed to create launch script: {e}"))?;
    let body = format!("#!/bin/zsh\n{shell_command}\n");
    fh.write_all(body.as_bytes())
        .map_err(|e| format!("failed to write launch script: {e}"))?;
    let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o700));
    Ok(path.to_string_lossy().into_owned())
}

fn uri_percent_encode(raw: &str, preserve_path: bool) -> String {
    let mut out = String::with_capacity(raw.len());
    for &b in raw.as_bytes() {
        let ok = b.is_ascii_alphanumeric()
            || matches!(b, b'-' | b'_' | b'.' | b'~')
            || (preserve_path && matches!(b, b'/' | b':' | b'@' | b'+'));
        if ok {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

/// RFC 6570 Level-3 subset URI template expansion (`{var}` percent-encoded, `{+var}` reserved-safe).
fn expand_uri_template(tmpl: &str, ctx: &HashMap<String, String>) -> Option<String> {
    let mut out = String::with_capacity(tmpl.len() + 32);
    let mut rest = tmpl;
    while let Some(open) = rest.find('{') {
        out.push_str(&rest[..open]);
        let after = &rest[open + 1..];
        let close = after.find('}')?;
        let expr = after[..close].trim();
        let (preserve_path, var_name) = if let Some(v) = expr.strip_prefix('+') {
            (true, v.trim())
        } else {
            (false, expr)
        };
        let val = ctx.get(var_name).map(|s| s.as_str()).unwrap_or("");
        if val.is_empty() {
            return None;
        }
        if var_name.ends_with("_uri") {
            out.push_str(val);
        } else {
            out.push_str(&uri_percent_encode(val, preserve_path));
        }
        rest = &after[close + 1..];
    }
    out.push_str(rest);
    Some(out)
}

/// Exact `{var}` template expansion for argv strings (zero shell interpolation!).
fn expand_argv_template(tmpl: &str, ctx: &HashMap<String, String>) -> Option<String> {
    let mut out = String::with_capacity(tmpl.len() + 16);
    let mut rest = tmpl;
    while let Some(open) = rest.find('{') {
        out.push_str(&rest[..open]);
        let after = &rest[open + 1..];
        let close = after.find('}')?;
        let var_name = after[..close].trim();
        let val = ctx.get(var_name).map(|s| s.as_str()).unwrap_or("");
        if val.is_empty() {
            return None;
        }
        out.push_str(val);
        rest = &after[close + 1..];
    }
    out.push_str(rest);
    Some(out)
}

/// DATA-driven terminal launcher (ZERO hardcoded `match term_id`!).
/// Reads `launch_mode`, `run_cmd_argv`, and `open_dir_argv` from `terminal_apps[]`.
fn build_terminal_argv_from_spec(
    term_spec: Option<&Value>,
    app_path: &str,
    shell_command: Option<&str>,
    valid_cwd: &str,
) -> Result<Vec<String>, String> {
    let fallback_name = term_spec
        .and_then(|s| s.get("name").and_then(|v| v.as_str()))
        .filter(|s| !s.is_empty())
        .unwrap_or("Terminal");
    let effective_app = if app_path.is_empty() {
        fallback_name.to_string()
    } else {
        app_path.to_string()
    };

    let launch_mode = term_spec
        .and_then(|s| s.get("launch_mode").and_then(|v| v.as_str()))
        .unwrap_or("command_file");

    let mut ctx: HashMap<String, String> = HashMap::new();
    ctx.insert("app_path".to_string(), effective_app.clone());
    if !valid_cwd.is_empty() {
        ctx.insert("cwd".to_string(), valid_cwd.to_string());
        ctx.insert("cwd_uri".to_string(), uri_percent_encode(valid_cwd, false));
    }
    if let Some(cmd) = shell_command {
        ctx.insert("shell_command".to_string(), cmd.to_string());
        ctx.insert("shell_command_uri".to_string(), uri_percent_encode(cmd, false));
        if launch_mode == "command_file" {
            let script = write_launch_command(cmd)?;
            ctx.insert("launch_script_path".to_string(), script);
        }
    }

    let template_key = if shell_command.is_some() {
        "run_cmd_argv"
    } else {
        "open_dir_argv"
    };

    if let Some(arr) = term_spec
        .and_then(|s| s.get(template_key))
        .and_then(|v| v.as_array())
    {
        let mut argv = Vec::with_capacity(arr.len());
        let mut all_ok = true;
        for item in arr {
            if let Some(s) = item.as_str() {
                if let Some(expanded) = expand_argv_template(s, &ctx) {
                    argv.push(expanded);
                } else {
                    all_ok = false;
                    break;
                }
            }
        }
        if all_ok && !argv.is_empty() {
            return Ok(argv);
        }
    }

    // Generic fallback when custom terminal spec omits `run_cmd_argv` / `open_dir_argv`
    if let Some(cmd) = shell_command {
        if launch_mode == "dir_only" {
            let mut argv = vec!["open".into(), "-a".into(), effective_app];
            if !valid_cwd.is_empty() {
                argv.push(valid_cwd.to_string());
            }
            return Ok(argv);
        }
        let script = ctx
            .get("launch_script_path")
            .cloned()
            .unwrap_or_else(|| write_launch_command(cmd).unwrap_or_default());
        if !script.is_empty() {
            return Ok(vec!["open".into(), "-a".into(), effective_app, script]);
        }
    }
    let mut argv = vec!["open".into(), "-a".into(), effective_app];
    if !valid_cwd.is_empty() {
        argv.push(valid_cwd.to_string());
    }
    Ok(argv)
}

/// Resolve normalized `OpenContext` variables + declarative `context_probes` (e.g. T3 `environment-id`).
pub fn resolve_open_context(
    actor: &Map<String, Value>,
    harness_installed: &Map<String, Value>,
    catalog_entry: Option<&Value>,
    catalog: &[Value],
    home: &Path,
) -> HashMap<String, String> {
    let mut ctx: HashMap<String, String> = HashMap::new();
    ctx.insert("home".to_string(), home.to_string_lossy().into_owned());

    if let Some(where_obj) = actor.get("where").and_then(|v| v.as_object()) {
        for (k, v) in where_obj {
            if let Some(s) = v.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                ctx.insert(k.clone(), s.to_string());
            }
        }
    }

    let session_id = session_in(actor, catalog_entry, catalog);
    if let Some(ref sid) = session_id {
        ctx.insert("session_id".to_string(), sid.clone());
    }

    let thread_id = chat_name(actor, catalog_entry)
        .or_else(|| actor.get("thread_id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()))
        .map(String::from)
        .or(session_id);
    if let Some(tid) = thread_id {
        ctx.insert("thread_id".to_string(), tid);
    }

    let cwd_raw = actor
        .get("cwd")
        .or_else(|| actor.get("workdir"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or_else(|| ctx.get("cwd").cloned())
        .unwrap_or_default();
    if !cwd_raw.is_empty() && Path::new(&cwd_raw).is_dir() {
        ctx.insert("cwd".to_string(), cwd_raw.clone());
        ctx.insert("cwd_uri".to_string(), uri_percent_encode(&cwd_raw, false));
        if let Some(bn) = Path::new(&cwd_raw).file_name().and_then(|n| n.to_str()) {
            ctx.insert("cwd_basename".to_string(), bn.to_string());
        }
    }

    if let Some(name) = actor.get("name").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
        ctx.insert("actor_name".to_string(), name.to_string());
    }
    if let Some(wt) = actor
        .get("window_title")
        .or_else(|| actor.get("session_title"))
        .or_else(|| actor.get("working_on"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        ctx.insert("window_title".to_string(), wt.to_string());
    }
    if let Some(ap) = harness_installed.get("app_path").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        ctx.insert("app_path".to_string(), ap.to_string());
    }
    if let Some(bid) = harness_installed.get("bundle_id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        ctx.insert("bundle_id".to_string(), bid.to_string());
    }
    if let Some(bp) = harness_installed.get("binary_path").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        ctx.insert("binary_path".to_string(), bp.to_string());
    }

    // Evaluate declarative read-only `context_probes` (file_trim | json_path | env_var)
    if let Some(probes) = catalog_entry
        .and_then(|e| e.get("context_probes"))
        .and_then(|v| v.as_array())
    {
        for probe in probes {
            let Some(var) = probe.get("var").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) else {
                continue;
            };
            if ctx.contains_key(var) {
                continue;
            }
            let kind = probe.get("kind").and_then(|v| v.as_str()).unwrap_or("");
            match kind {
                "file_trim" => {
                    if let Some(raw_path) = probe.get("path").and_then(|v| v.as_str()) {
                        let expanded = raw_path.replace("{home}", &home.to_string_lossy());
                        let max_bytes = probe.get("max_bytes").and_then(|v| v.as_u64()).unwrap_or(256) as usize;
                        if let Ok(mut body) = fs::read_to_string(&expanded) {
                            if body.len() > max_bytes {
                                body.truncate(max_bytes);
                            }
                            let trimmed = body.trim().to_string();
                            if !trimmed.is_empty() {
                                ctx.insert(var.to_string(), trimmed);
                            }
                        }
                    }
                }
                "json_path" => {
                    if let (Some(raw_path), Some(jpath)) = (
                        probe.get("path").and_then(|v| v.as_str()),
                        probe.get("json_path").and_then(|v| v.as_str()),
                    ) {
                        let expanded = raw_path.replace("{home}", &home.to_string_lossy());
                        if let Ok(raw) = fs::read_to_string(&expanded) {
                            if let Ok(mut cur) = serde_json::from_str::<Value>(&raw) {
                                let mut ok = true;
                                for seg in jpath.split('.') {
                                    if let Some(next) = cur.get(seg) {
                                        cur = next.clone();
                                    } else {
                                        ok = false;
                                        break;
                                    }
                                }
                                if ok {
                                    if let Some(s) = cur.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                                        ctx.insert(var.to_string(), s.to_string());
                                    }
                                }
                            }
                        }
                    }
                }
                "env_var" => {
                    if let Some(en) = probe.get("env").and_then(|v| v.as_str()) {
                        if let Ok(v) = env::var(en) {
                            let trimmed = v.trim().to_string();
                            if !trimmed.is_empty() {
                                ctx.insert(var.to_string(), trimmed);
                            }
                        }
                    }
                }
                _ => {}
            }
        }
    }

    ctx
}

pub fn open_actor_in_harness(
    actor: &Map<String, Value>,
    harness_id: &str,
    installed: Option<&[Value]>,
    apps_dirs: Option<&[PathBuf]>,
    path_env: Option<&str>,
    home: Option<&Path>,
    catalog_path: Option<&Path>,
    dry_run: bool,
    launch: bool,
    extra_roots: &[PathBuf],
) -> Result<Value, String> {
    let wanted = harness_id.trim().to_ascii_lowercase();
    if wanted.is_empty() {
        return Err("actor_open_in requires harness_id".to_string());
    }

    let root = home.map(PathBuf::from).unwrap_or_else(default_home_dir);
    let dirs = apps_dirs
        .map(|d| d.to_vec())
        .unwrap_or_else(|| default_apps_dirs(&root));
    let (catalog, terminal_specs) = load_merged_catalog_and_terminals(&root, catalog_path, extra_roots)?;
    let prefs = load_open_prefs(&root);
    let preferred_term = prefs.get("preferred_terminal").and_then(|v| v.as_str());

    let terminal_ids: HashSet<String> = terminal_specs
        .iter()
        .filter_map(|s| s.get("id").and_then(|v| v.as_str()).map(|id| id.trim().to_ascii_lowercase()))
        .collect();

    let mut resume_flags_by_id: HashMap<String, Vec<String>> = HashMap::new();
    let mut workspace_arg_ids: HashSet<String> = HashSet::new();
    for item in &catalog {
        let id = item
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        if id.is_empty() {
            continue;
        }
        let flags = item
            .get("cli_resume_flag")
            .and_then(|v| v.as_array())
            .map(|arr| arr.iter().filter_map(|v| v.as_str().map(String::from)).collect())
            .unwrap_or_default();
        resume_flags_by_id.insert(id.clone(), flags);
        if item.get("accepts_workspace_arg").and_then(|v| v.as_bool()) == Some(true) {
            workspace_arg_ids.insert(id);
        }
    }

    let harnesses_owned: Vec<Value>;
    let harnesses_slice: &[Value] = if let Some(inst) = installed {
        inst
    } else {
        let out = list_installed_harnesses(
            Some(&dirs),
            path_env,
            Some(&root),
            catalog_path,
            Some(actor),
            extra_roots,
        )?;
        harnesses_owned = out
            .get("harnesses")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        &harnesses_owned
    };

    let Some(harness_val) = harnesses_slice.iter().find(|h| {
        h.get("id")
            .and_then(|v| v.as_str())
            .map(|s| s.to_ascii_lowercase() == wanted)
            .unwrap_or(false)
    }) else {
        return Err(format!("harness '{harness_id}' is not installed on this computer"));
    };
    let Some(harness) = harness_val.as_object() else {
        return Err(format!("harness '{harness_id}' is not installed on this computer"));
    };

    let hid = harness.get("id").and_then(|v| v.as_str()).unwrap_or("");
    let hname = harness.get("name").and_then(|v| v.as_str()).unwrap_or(hid);
    let provider = harness.get("provider").and_then(|v| v.as_str()).unwrap_or(hid);
    let app_path_str = harness.get("app_path").and_then(|v| v.as_str()).unwrap_or("");
    let launch_kind = harness
        .get("launch_kind")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(if !app_path_str.is_empty() { "app" } else { "terminal" });
    let is_host = harness
        .get("is_host")
        .and_then(|v| v.as_bool())
        .unwrap_or_else(|| actor_matches_harness(Some(actor), &hid.to_ascii_lowercase(), provider));

    let catalog_entry = catalog.iter().find(|c| {
        c.get("id")
            .and_then(|v| v.as_str())
            .map(|s| s.eq_ignore_ascii_case(hid))
            .unwrap_or(false)
    });

    let ctx = resolve_open_context(actor, harness, catalog_entry, &catalog, &root);
    let valid_cwd = ctx.get("cwd").map(|s| s.as_str()).unwrap_or("");

    let is_terminal = harness.get("category").and_then(|v| v.as_str()) == Some("terminal")
        || terminal_ids.contains(&hid.to_ascii_lowercase());

    // Build optional clipboard fallback descriptor from open_session DATA
    let clipboard_fallback_val = catalog_entry
        .and_then(|c| c.get("open_session"))
        .and_then(|o| o.get("clipboard_fallback"))
        .and_then(|cf| {
            let var = cf.get("var").and_then(|v| v.as_str())?;
            let label = cf.get("label").and_then(|v| v.as_str()).unwrap_or(var);
            let value = ctx.get(var)?;
            Some(json!({ "label": label, "value": value }))
        });

    // If the harness declares `open_session.steps`, run the generic 5-primitive evaluator!
    if !is_terminal {
        if let Some(steps) = catalog_entry
            .and_then(|c| c.get("open_session"))
            .and_then(|o| o.get("steps"))
            .and_then(|v| v.as_array())
        {
            let installed_schemes: HashSet<String> = harness
                .get("url_schemes")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(|s| s.to_ascii_lowercase()))
                        .collect()
                })
                .unwrap_or_default();

            for step in steps {
                let kind = step.get("kind").and_then(|v| v.as_str()).unwrap_or("");
                let precision = step
                    .get("precision")
                    .and_then(|v| v.as_str())
                    .unwrap_or(kind);
                if !step_can_run(step, is_host, &ctx) {
                    continue;
                }

                match kind {
                    "url_open" => {
                        if let Some(scheme) = step.get("scheme").and_then(|v| v.as_str()) {
                            let sc = scheme.trim().to_ascii_lowercase();
                            if !sc.is_empty()
                                && !installed_schemes.is_empty()
                                && !installed_schemes.contains(&sc)
                            {
                                continue;
                            }
                        }
                        let Some(tmpl) = step.get("url_template").and_then(|v| v.as_str()) else {
                            continue;
                        };
                        let Some(url) = expand_uri_template(tmpl, &ctx) else {
                            continue;
                        };
                        let argv = vec!["open".to_string(), url.clone()];
                        if !dry_run && launch {
                            let _ = Command::new(&argv[0])
                                .args(&argv[1..])
                                .stdin(Stdio::null())
                                .stdout(Stdio::null())
                                .stderr(Stdio::null())
                                .spawn();
                        }
                        return Ok(json!({
                            "ok": true,
                            "executed": !dry_run && launch,
                            "actor_id": actor.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                            "actor_name": actor.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                            "harness_id": hid,
                            "harness_name": hname,
                            "launch_kind": launch_kind,
                            "step_kind": "url_open",
                            "precision": precision,
                            "resolved_url": url,
                            "argv": argv,
                            "shell_command": Value::Null,
                            "window_focus_hint": Value::Null,
                            "clipboard_fallback": Value::Null,
                            "toast": format!("Opened {hname}"),
                            "dry_run": dry_run,
                        }));
                    }
                    "cli_exec" => {
                        let Some(raw_argv) = step.get("argv").and_then(|v| v.as_array()) else {
                            continue;
                        };
                        let mut argv = Vec::with_capacity(raw_argv.len());
                        let mut expanded_ok = true;
                        for tok in raw_argv {
                            let Some(s) = tok.as_str() else {
                                expanded_ok = false;
                                break;
                            };
                            if let Some(exp) = expand_argv_template(s, &ctx) {
                                argv.push(exp);
                            } else {
                                expanded_ok = false;
                                break;
                            }
                        }
                        if !expanded_ok || argv.is_empty() {
                            continue;
                        }
                        if !dry_run && launch {
                            let mut cmd = Command::new(&argv[0]);
                            cmd.args(&argv[1..])
                                .stdin(Stdio::null())
                                .stdout(Stdio::null())
                                .stderr(Stdio::null());
                            if !valid_cwd.is_empty() {
                                cmd.current_dir(valid_cwd);
                            }
                            if let Ok(mut child) = cmd.spawn() {
                                // Brief check for immediate non-zero exit so we fall through cleanly
                                std::thread::sleep(std::time::Duration::from_millis(80));
                                if let Ok(Some(st)) = child.try_wait() {
                                    if !st.success() {
                                        continue;
                                    }
                                }
                            } else {
                                continue;
                            }
                        }
                        return Ok(json!({
                            "ok": true,
                            "executed": !dry_run && launch,
                            "actor_id": actor.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                            "actor_name": actor.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                            "harness_id": hid,
                            "harness_name": hname,
                            "launch_kind": launch_kind,
                            "step_kind": "cli_exec",
                            "precision": precision,
                            "resolved_url": Value::Null,
                            "argv": argv,
                            "shell_command": Value::Null,
                            "window_focus_hint": Value::Null,
                            "clipboard_fallback": Value::Null,
                            "toast": format!("Opened {hname}"),
                            "dry_run": dry_run,
                        }));
                    }
                    "terminal_exec" => {
                        let Some(raw_argv) = step.get("argv").and_then(|v| v.as_array()) else {
                            continue;
                        };
                        let mut cmd_parts = Vec::with_capacity(raw_argv.len());
                        let mut expanded_ok = true;
                        for tok in raw_argv {
                            let Some(s) = tok.as_str() else {
                                expanded_ok = false;
                                break;
                            };
                            if let Some(exp) = expand_argv_template(s, &ctx) {
                                cmd_parts.push(shlex_quote(&exp));
                            } else {
                                expanded_ok = false;
                                break;
                            }
                        }
                        if !expanded_ok || cmd_parts.is_empty() {
                            continue;
                        }
                        let mut shell_cmd = cmd_parts.join(" ");
                        if !valid_cwd.is_empty() {
                            shell_cmd = format!("cd {} && {shell_cmd}", shlex_quote(valid_cwd));
                        }
                        let terminal = find_installed_terminal(&dirs, &terminal_specs, preferred_term);
                        let (term_app, term_spec) = match terminal {
                            Some((_, tpath, tspec)) => (tpath.to_string_lossy().into_owned(), Some(tspec)),
                            None => (String::new(), None),
                        };
                        let argv = build_terminal_argv_from_spec(
                            term_spec.as_ref(),
                            &term_app,
                            Some(&shell_cmd),
                            valid_cwd,
                        )?;
                        if !dry_run && launch && !argv.is_empty() {
                            let _ = Command::new(&argv[0])
                                .args(&argv[1..])
                                .stdin(Stdio::null())
                                .stdout(Stdio::null())
                                .stderr(Stdio::null())
                                .spawn();
                        }
                        return Ok(json!({
                            "ok": true,
                            "executed": !dry_run && launch,
                            "actor_id": actor.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                            "actor_name": actor.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                            "harness_id": hid,
                            "harness_name": hname,
                            "launch_kind": "terminal",
                            "step_kind": "terminal_exec",
                            "precision": precision,
                            "resolved_url": Value::Null,
                            "argv": argv,
                            "shell_command": shell_cmd,
                            "window_focus_hint": Value::Null,
                            "clipboard_fallback": Value::Null,
                            "toast": format!("Resumed {hname} in terminal"),
                            "dry_run": dry_run,
                        }));
                    }
                    "window_focus" => {
                        let bundle_ids: Vec<String> = step
                            .get("bundle_ids")
                            .and_then(|v| v.as_array())
                            .map(|arr| arr.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                            .unwrap_or_default();
                        let titles: Vec<String> = step
                            .get("title_contains_any")
                            .and_then(|v| v.as_array())
                            .map(|arr| {
                                arr.iter()
                                    .filter_map(|v| v.as_str())
                                    .filter_map(|t| expand_argv_template(t, &ctx))
                                    .filter(|s| !s.trim().is_empty())
                                    .collect()
                            })
                            .unwrap_or_default();
                        if bundle_ids.is_empty() || titles.is_empty() {
                            continue;
                        }
                        let mut argv = Vec::new();
                        if let Some(first_bid) = bundle_ids.first() {
                            argv = vec!["open".into(), "-b".into(), first_bid.clone()];
                        } else if !app_path_str.is_empty() {
                            argv = vec!["open".into(), "-a".into(), app_path_str.to_string()];
                        }
                        return Ok(json!({
                            "ok": true,
                            "executed": false,
                            "actor_id": actor.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                            "actor_name": actor.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                            "harness_id": hid,
                            "harness_name": hname,
                            "launch_kind": launch_kind,
                            "step_kind": "window_focus",
                            "precision": precision,
                            "resolved_url": Value::Null,
                            "argv": argv,
                            "shell_command": Value::Null,
                            "window_focus_hint": {
                                "bundle_ids": bundle_ids,
                                "title_contains_any": titles,
                            },
                            "clipboard_fallback": clipboard_fallback_val,
                            "toast": format!("Focused {hname}"),
                            "dry_run": dry_run,
                        }));
                    }
                    "app_activate" => {
                        let copy_fb = step.get("copy_fallback").and_then(|v| v.as_bool()).unwrap_or(false);
                        let bid = step
                            .get("bundle_ids")
                            .and_then(|v| v.as_array())
                            .and_then(|arr| arr.first())
                            .and_then(|v| v.as_str())
                            .filter(|s| !s.is_empty())
                            .or_else(|| ctx.get("bundle_id").map(|s| s.as_str()));
                        let argv = if let Some(b) = bid {
                            vec!["open".into(), "-b".into(), b.to_string()]
                        } else if !app_path_str.is_empty() {
                            vec!["open".into(), "-a".into(), app_path_str.to_string()]
                        } else {
                            continue;
                        };
                        if !dry_run && launch {
                            let _ = Command::new(&argv[0])
                                .args(&argv[1..])
                                .stdin(Stdio::null())
                                .stdout(Stdio::null())
                                .stderr(Stdio::null())
                                .spawn();
                        }
                        let fb = if copy_fb { clipboard_fallback_val.clone() } else { None };
                        let toast = if let Some(ref f) = fb {
                            let lbl = f.get("label").and_then(|v| v.as_str()).unwrap_or("ID");
                            format!("Opened {hname} · Copied {lbl}")
                        } else {
                            format!("Opened {hname}")
                        };
                        return Ok(json!({
                            "ok": true,
                            "executed": !dry_run && launch,
                            "actor_id": actor.get("id").and_then(|v| v.as_str()).unwrap_or(""),
                            "actor_name": actor.get("name").and_then(|v| v.as_str()).unwrap_or(""),
                            "harness_id": hid,
                            "harness_name": hname,
                            "launch_kind": launch_kind,
                            "step_kind": "app_activate",
                            "precision": precision,
                            "resolved_url": Value::Null,
                            "argv": argv,
                            "shell_command": Value::Null,
                            "window_focus_hint": Value::Null,
                            "clipboard_fallback": fb,
                            "toast": toast,
                            "dry_run": dry_run,
                        }));
                    }
                    _ => {}
                }
            }
        }
    }

    // Auto-default fallback when harness omits `open_session` or is a terminal app
    let mut shell_command: Option<String> = None;
    let argv: Vec<String> = if is_terminal {
        // The program to resume in a terminal: a command-line one the chat lives in, before an app's own command.
        let said = |h: &Map<String, Value>, key: &str| h.get(key).and_then(|v| v.as_str()).unwrap_or("").to_string();
        let hosts: Vec<&Map<String, Value>> = harnesses_slice
            .iter()
            .filter_map(|v| v.as_object())
            .filter(|h| {
                said(h, "category") != "terminal"
                    && !said(h, "binary_path").is_empty()
                    && (h.get("is_host") == Some(&Value::Bool(true))
                        || actor_matches_harness(Some(actor), &said(h, "id"), &said(h, "provider")))
            })
            .collect();
        let host_cli = hosts.iter().find(|h| said(h, "category") == "cli").or_else(|| hosts.first()).copied();
        if let Some(cli_h) = host_cli {
            let id = cli_h.get("id").and_then(|v| v.as_str()).unwrap_or("");
            let row = catalog.iter().find(|c| c["id"].as_str().is_some_and(|s| s.eq_ignore_ascii_case(id)));
            let session = session_in(actor, row, &catalog);
            shell_command = Some(build_cli_resume_command(cli_h, actor, session, &resume_flags_by_id));
        } else if !valid_cwd.is_empty() {
            shell_command = Some(format!("cd {}", shlex_quote(valid_cwd)));
        }
        let tspec = terminal_specs.iter().find(|s| {
            s.get("id")
                .and_then(|v| v.as_str())
                .map(|x| x.eq_ignore_ascii_case(hid))
                .unwrap_or(false)
        });
        build_terminal_argv_from_spec(tspec, app_path_str, shell_command.as_deref(), valid_cwd)?
    } else if launch_kind == "app" && !app_path_str.is_empty() {
        let mut a = vec!["open".into(), "-a".into(), app_path_str.to_string()];
        let accepts_ws = harness
            .get("accepts_workspace_arg")
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
            || workspace_arg_ids.contains(&hid.to_ascii_lowercase());
        if accepts_ws && !valid_cwd.is_empty() {
            a.push(valid_cwd.to_string());
        }
        a
    } else {
        let session = session_in(actor, catalog_entry, &catalog);
        shell_command = Some(build_cli_resume_command(harness, actor, session, &resume_flags_by_id));
        let terminal = find_installed_terminal(&dirs, &terminal_specs, preferred_term);
        let (term_app, term_spec) = match terminal {
            Some((_, tpath, tspec)) => (tpath.to_string_lossy().into_owned(), Some(tspec)),
            None => (String::new(), None),
        };
        build_terminal_argv_from_spec(term_spec.as_ref(), &term_app, shell_command.as_deref(), valid_cwd)?
    };

    if !dry_run && launch && !argv.is_empty() {
        let _ = Command::new(&argv[0])
            .args(&argv[1..])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
    }

    let step_kind = if is_terminal || launch_kind == "terminal" {
        "terminal_exec"
    } else {
        "app_activate"
    };
    let precision = if is_terminal || launch_kind == "terminal" {
        "terminal_resume"
    } else {
        "workspace_app"
    };

    Ok(json!({
        "ok": true,
        "executed": !dry_run && launch,
        "actor_id": actor.get("id").and_then(|v| v.as_str()).unwrap_or(""),
        "actor_name": actor.get("name").and_then(|v| v.as_str()).unwrap_or(""),
        "harness_id": hid,
        "harness_name": hname,
        "launch_kind": launch_kind,
        "step_kind": step_kind,
        "precision": precision,
        "resolved_url": Value::Null,
        "argv": argv,
        "shell_command": shell_command,
        "window_focus_hint": Value::Null,
        "clipboard_fallback": clipboard_fallback_val,
        "toast": format!("Opened {hname}"),
        "dry_run": dry_run,
    }))
}

// ------------------------------------------------------------------ JSON Dispatch Entry

fn extra_roots_from_req(req: &Value) -> Vec<PathBuf> {
    req.get("tools_roots")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(PathBuf::from))
                .collect()
        })
        .unwrap_or_default()
}

pub fn dispatch_harness_op(op: &str, req: &Value) -> Option<Value> {
    let extra_roots = extra_roots_from_req(req);
    let catalog_path = req
        .get("catalog_path")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from);

    match op {
        "harness_resolve_mcp_command" => {
            let bundled = req
                .get("bundled_daemon")
                .or_else(|| req.get("bundled_python"))
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from);
            let executable = req.get("executable").and_then(|v| v.as_str());
            Some(match resolve_mcp_command(bundled.as_deref(), executable) {
                Ok((cmd, args)) => json!({ "ok": true, "command": cmd, "args": args }),
                Err(why) => json!({ "ok": false, "error": why }),
            })
        }
        "bootstrap_plan" | "bootstrap_apply" | "bootstrap_verify" | "bootstrap_rollback" => {
            let mut opts = bootstrap_workspace::BootstrapOptions::default();
            if let Some(h) = req.get("home").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                opts.home = PathBuf::from(h);
                opts.apps_dirs = vec![PathBuf::from("/Applications"), opts.home.join("Applications")];
            }
            if let Some(ws) = req.get("workspace").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                opts.workspace = Some(PathBuf::from(ws));
            }
            if let Some(ref cat) = catalog_path {
                opts.catalog_path = Some(cat.clone());
            }
            if let Some(d) = req.get("daemon").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                opts.daemon_binary_override = Some(PathBuf::from(d));
            }
            if let Some(ph) = req.get("plan_hash").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                opts.plan_hash = Some(ph.to_string());
            }
            if let Some(arr) = req.get("harnesses").and_then(|v| v.as_array()) {
                let list: Vec<String> = arr
                    .iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect();
                if !list.is_empty() {
                    opts.harnesses = Some(list);
                }
            }
            opts.dry_run = req.get("dry_run").and_then(|v| v.as_bool()).unwrap_or(false);
            let res: Result<Value, String> = match op {
                "bootstrap_plan" => bootstrap_workspace::plan(&opts)
                    .and_then(|v| serde_json::to_value(v).map_err(|e| e.to_string())),
                "bootstrap_apply" => bootstrap_workspace::apply(&opts)
                    .and_then(|v| serde_json::to_value(v).map_err(|e| e.to_string())),
                "bootstrap_verify" => bootstrap_workspace::verify(&opts)
                    .and_then(|v| serde_json::to_value(v).map_err(|e| e.to_string())),
                "bootstrap_rollback" => {
                    let txn = req.get("txn_id").and_then(|v| v.as_str());
                    let force = req.get("force").and_then(|v| v.as_bool()).unwrap_or(false);
                    bootstrap_workspace::rollback(&opts, txn, force)
                        .and_then(|v| serde_json::to_value(v).map_err(|e| e.to_string()))
                }
                _ => unreachable!(),
            };
            match res {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "harness_invite_chat_payload" => {
            let port = req.get("port").and_then(|v| v.as_u64()).unwrap_or(8765) as u16;
            Some(invite_chat_payload(port))
        }
        "harness_catalog_path" => match harness_catalog_path(catalog_path.as_deref(), &extra_roots) {
            Ok(p) => Some(json!({ "ok": true, "path": p.to_string_lossy() })),
            Err(e) => Some(json!({ "ok": false, "error": e, "code": "not_found" })),
        },
        "harness_catalog_data" => match load_harness_catalog_data(catalog_path.as_deref(), &extra_roots) {
            Ok(harnesses) => Some(json!({ "ok": true, "harnesses": harnesses })),
            Err(e) => Some(json!({ "ok": false, "error": e })),
        },
        "harness_terminal_apps_data" => match load_terminal_apps_data(catalog_path.as_deref(), &extra_roots) {
            Ok(terminal_apps) => Some(json!({ "ok": true, "terminal_apps": terminal_apps })),
            Err(e) => Some(json!({ "ok": false, "error": e })),
        },
        "harness_attach_all" => {
            let home = req
                .get("home")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from);
            let bundled = req
                .get("bundled_python")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from);
            let executable = req.get("executable").and_then(|v| v.as_str());
            let dry_run = req.get("dry_run").and_then(|v| v.as_bool()).unwrap_or(false);
            let harnesses: Option<Vec<String>> = req
                .get("harnesses")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(String::from))
                        .collect()
                });
            match attach_all_harnesses(
                home.as_deref(),
                bundled.as_deref(),
                executable,
                dry_run,
                harnesses.as_deref(),
                catalog_path.as_deref(),
                &extra_roots,
            ) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "harness_list_installed" => {
            let apps_dirs: Option<Vec<PathBuf>> = req
                .get("apps_dirs")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(PathBuf::from))
                        .collect()
                });
            let path_env = req.get("path_env").and_then(|v| v.as_str());
            let home = req
                .get("home")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from);
            let actor = req.get("actor").and_then(|v| v.as_object());
            match list_installed_harnesses(
                apps_dirs.as_deref(),
                path_env,
                home.as_deref(),
                catalog_path.as_deref(),
                actor,
                &extra_roots,
            ) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "harness_open_actor_in" => {
            let actor_map = req
                .get("actor")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let harness_id = req.get("harness_id").and_then(|v| v.as_str()).unwrap_or("");
            let installed: Option<Vec<Value>> = req
                .get("installed")
                .and_then(|v| v.as_array())
                .cloned();
            let apps_dirs: Option<Vec<PathBuf>> = req
                .get("apps_dirs")
                .and_then(|v| v.as_array())
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(PathBuf::from))
                        .collect()
                });
            let path_env = req.get("path_env").and_then(|v| v.as_str());
            let home = req
                .get("home")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from);
            let dry_run = req.get("dry_run").and_then(|v| v.as_bool()).unwrap_or(false);
            let launch = req.get("launch").and_then(|v| v.as_bool()).unwrap_or(true);
            match open_actor_in_harness(
                &actor_map,
                harness_id,
                installed.as_deref(),
                apps_dirs.as_deref(),
                path_env,
                home.as_deref(),
                catalog_path.as_deref(),
                dry_run,
                launch,
                &extra_roots,
            ) {
                Ok(v) => Some(v),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "harness_open_prefs_get" => {
            let home = req
                .get("home")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(default_home_dir);
            Some(json!({ "ok": true, "prefs": load_open_prefs(&home) }))
        }
        "harness_open_prefs_set" => {
            let home = req
                .get("home")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(default_home_dir);
            let prefs_in = req.get("prefs").unwrap_or(req);
            match save_open_prefs(&home, prefs_in) {
                Ok(saved) => Some(json!({ "ok": true, "prefs": saved })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        _ => None,
    }
}

// ------------------------------------------------------------------ Unit Tests

#[cfg(test)]
mod tests {
    use super::*;

    fn make_temp_dir(tag: &str) -> PathBuf {
        let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = env::temp_dir().join(format!("xdive-harness-test-{}-{tag}-{seq}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn make_exec(path: &Path) {
        if let Some(p) = path.parent() {
            fs::create_dir_all(p).unwrap();
        }
        fs::write(path, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    fn devin_desktop_uses_its_own_config_unless_only_windsurf_is_installed() {
        let catalog: Value = serde_json::from_str(include_str!("../../../tools/route-model-calls/read-data/agent-harnesses.json")).unwrap();
        let item = catalog["harnesses"].as_array().unwrap().iter().find(|item| item["id"] == "windsurf").unwrap();
        assert_eq!(item["name"], "Devin Desktop");
        assert_eq!(item["binaries"], json!(["devin-desktop", "windsurf"]));
        for (present, expected) in [(true, "devin-desktop"), (false, "windsurf")] {
            let binaries = json!({ "devin-desktop": present.then_some("devin-desktop"), "windsurf": "windsurf" });
            let cmd = crate::wake::resolve_spawn_command(&json!({}), std::slice::from_ref(item), Some("project"), None, Some("windsurf"), None, None, None, None, binaries.as_object());
            assert_eq!(cmd.unwrap(), [expected, "project"]);
        }
        let new = ".config/devin/mcp_config.json";
        let old = ".codeium/windsurf/mcp_config.json";
        for (bundles, wanted) in [(vec!["Windsurf.app"], old), (vec!["Devin.app"], new), (vec!["Windsurf.app", "Devin.app"], new)] {
            let home = make_temp_dir("devin");
            for bundle in bundles { fs::create_dir_all(home.join("Applications").join(bundle)).unwrap(); }
            let attach = || attach_from_spec(&home, item, item["mcp_config"].as_object().unwrap(), "xdive-daemon", &["mcp".into()], false);
            assert_eq!(attach()["status"], "attached");
            assert_eq!(attach()["status"], "already_attached");
            assert!(home.join(wanted).is_file());
            assert!(!home.join(if wanted == new { old } else { new }).exists());
            let _ = fs::remove_dir_all(home);
        }
    }

    #[test]
    fn invite_chat_line_and_payload_match_exact_copy() {
        let line = invite_chat_line(8765);
        assert_eq!(
            line,
            "Join my live xdive desktop call: use your xdive MCP tools (or ~/.xdive/control-8765.sock) with op \"present\" so we can see, talk, and work together live."
        );
        let payload = invite_chat_payload(8766);
        assert_eq!(payload["ok"], true);
        assert_eq!(payload["port"], 8766);
        assert_eq!(payload["socket_path"], "~/.xdive/control-8766.sock");
    }

    #[test]
    fn toml_and_yaml_and_json_attach_idempotently_and_preserve_comments() {
        let tmp = make_temp_dir("attach");
        let fake_daemon = tmp.join("bin/xdive-daemon");
        make_exec(&fake_daemon);
        let home = tmp.join("home");
        fs::create_dir_all(home.join(".codex")).unwrap();
        fs::create_dir_all(home.join(".hermes")).unwrap();
        fs::create_dir_all(home.join(".cursor")).unwrap();
        fs::create_dir_all(home.join(".gemini/antigravity")).unwrap();

        let codex_path = home.join(".codex/config.toml");
        fs::write(
            &codex_path,
            "# Codex configuration\nmodel = \"gpt-5.4\"\n\n[mcp_servers.xdive]\ncommand = \"/old/py\"\nargs = [\"-m\", \"old\"]\nenabled = false\nstartup_timeout_sec = 30\n\n[mcp_servers.keep_me]\nurl = \"https://example.com/mcp\"\n",
        )
        .unwrap();

        let hermes_path = home.join(".hermes/config.yaml");
        fs::write(
            &hermes_path,
            "# Hermes config\nmodel: claude\nmcp_servers:\n  other:\n    command: echo\n    args: [hi]\n",
        )
        .unwrap();

        let cursor_path = home.join(".cursor/mcp.json");
        fs::write(&cursor_path, "{corrupt json").unwrap();

        let catalog_path = tmp.join("agent-harnesses.json");
        fs::write(
            &catalog_path,
            serde_json::to_string(&json!({
                "harnesses": [
                    {
                        "id": "codex",
                        "mcp_config": { "config_path": ".codex/config.toml", "detect_dirs": [".codex"], "format": "toml", "servers_key": "mcp_servers", "auto_attach": true }
                    },
                    {
                        "id": "hermes",
                        "mcp_config": { "config_path": ".hermes/config.yaml", "detect_dirs": [".hermes"], "format": "yaml", "servers_key": "mcp_servers", "auto_attach": true }
                    },
                    {
                        "id": "antigravity",
                        "mcp_config": {
                            "config_path": ".gemini/config/mcp_config.json",
                            "targets": [".gemini/config/mcp_config.json", ".gemini/antigravity/mcp_config.json"],
                            "detect_dirs": [".gemini", ".gemini/antigravity"],
                            "format": "json",
                            "servers_key": "mcpServers",
                            "auto_attach": true
                        }
                    },
                    {
                        "id": "cursor",
                        "mcp_config": { "config_path": ".cursor/mcp.json", "detect_dirs": [".cursor"], "format": "json", "servers_key": "mcpServers", "auto_attach": true }
                    }
                ]
            }))
            .unwrap(),
        )
        .unwrap();

        let first = attach_all_harnesses(
            Some(&home),
            Some(&fake_daemon),
            None,
            false,
            None,
            Some(&catalog_path),
            &[],
        )
        .unwrap();
        assert_eq!(first["command"], json!(fake_daemon.to_string_lossy()));
        assert_eq!(first["args"], json!(["mcp"]));
        assert_eq!(first["attached"], json!(["codex", "hermes", "antigravity"]));
        assert_eq!(first["skipped"], json!(["cursor"]));
        assert_eq!(fs::read_to_string(&cursor_path).unwrap(), "{corrupt json");
        assert!(home.join(".gemini/config/mcp_config.json").is_file());
        assert!(home.join(".gemini/antigravity/mcp_config.json").is_file());

        let codex_after = fs::read_to_string(&codex_path).unwrap();
        assert!(codex_after.contains("# Codex configuration"));
        assert!(codex_after.contains("enabled = true"));
        assert!(codex_after.contains("args = [\"mcp\"]"));
        assert!(codex_after.contains("startup_timeout_sec = 30"));
        assert!(codex_after.contains("[mcp_servers.keep_me]"));

        let hermes_after = fs::read_to_string(&hermes_path).unwrap();
        assert!(hermes_after.contains("# Hermes config"));
        assert!(hermes_after.contains("other:"));
        assert!(hermes_after.contains("xdive:"));
        assert!(hermes_after.contains("args: [\"mcp\"]"));

        // Second run is 100% idempotent
        let second = attach_all_harnesses(
            Some(&home),
            Some(&fake_daemon),
            None,
            false,
            None,
            Some(&catalog_path),
            &[],
        )
        .unwrap();
        assert_eq!(second["attached"], json!([]));
        assert_eq!(second["already_attached"], json!(["codex", "hermes", "antigravity"]));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn open_in_opens_the_exact_chat_of_whoever_lives_in_the_app() {
        let tmp = make_temp_dir("exact-chat");
        let home = tmp.join("home");
        fs::create_dir_all(home.join(".t3/userdata")).unwrap();
        fs::write(home.join(".t3/userdata/environment-id"), "a8b70436-93a0-4579-93af-5b2018082006\n").unwrap();
        let apps = tmp.join("Applications");
        for (app, id, schemes) in [
            ("T3 Code (Nightly).app", "com.t3tools.t3code", "<string>t3code</string>"),
            ("ChatGPT.app", "com.openai.codex", "<string>codex</string>"),
            ("Claude.app", "com.anthropic.claudefordesktop", "<string>claude</string>"),
        ] {
            let plist = apps.join(app).join("Contents/Info.plist");
            fs::create_dir_all(plist.parent().unwrap()).unwrap();
            fs::write(
                &plist,
                format!("<plist><dict><key>CFBundleIdentifier</key><string>{id}</string><key>CFBundleURLTypes</key><array><dict><key>CFBundleURLSchemes</key><array>{schemes}</array></dict></array></dict></plist>"),
            )
            .unwrap();
        }
        let bin = tmp.join("bin");
        make_exec(&bin.join("claude"));
        make_exec(&bin.join("codex"));
        let catalog = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../tools/route-model-calls/read-data/agent-harnesses.json");
        let search = bin.to_string_lossy().into_owned();
        let open = |actor: &Value, app: &str| {
            open_actor_in_harness(
                actor.as_object().unwrap(), app, None, Some(&[apps.clone()]), Some(&search), Some(&home), Some(&catalog), true, false, &[],
            )
            .unwrap()
        };
        let listed = |actor: &Value| {
            let out = list_installed_harnesses(Some(&[apps.clone()]), Some(&search), Some(&home), Some(&catalog), actor.as_object(), &[]).unwrap();
            out["harnesses"].as_array().unwrap().clone()
        };

        // Five T3 chats as they arrive today: every one says it is "mcp-stdio", and its session id is Claude Code's.
        let claude = "63499459-823e-4314-b3b0-f800519c77ba";
        let threads = [
            ("thread:delegated-task:command%3Amcp%3Af39acd65-6a19-47a3-b1a5-373900052ecb%3Adelegate-task%3A53aaef06-e98a-4499-b964-1999eee538e3",
             "thread%3Adelegated-task%3Acommand%253Amcp%253Af39acd65-6a19-47a3-b1a5-373900052ecb%253Adelegate-task%253A53aaef06-e98a-4499-b964-1999eee538e3"),
            ("046f92d6-c578-446e-8f5f-92c0dd043f52", "046f92d6-c578-446e-8f5f-92c0dd043f52"),
            ("import:codex:01a07f1e-a9c9-7d31-9c55-0a1b2c3d4e5f", "import%3Acodex%3A01a07f1e-a9c9-7d31-9c55-0a1b2c3d4e5f"),
            ("mcp:launch:cf4bac335ff8bb083d83e98004628c53", "mcp%3Alaunch%3Acf4bac335ff8bb083d83e98004628c53"),
            ("import:claudeAgent:b21d02ad-6f65-46c4-a8ef-4f7c5eeb579e", "import%3AclaudeAgent%3Ab21d02ad-6f65-46c4-a8ef-4f7c5eeb579e"),
        ];
        for (thread, encoded) in threads {
            let actor = json!({
                "id": "mcp_rust_1_2", "harness_id": "mcp-stdio", "provider": "mcp-stdio", "session_id": claude,
                "where": { "CLAUDE_CODE_SESSION_ID": claude, "T3CODE_THREAD_ID": thread },
            });
            let opened = open(&actor, "t3-code");
            println!("MEASURED {thread} -> {}", opened["resolved_url"].as_str().unwrap_or("no link"));
            assert_eq!(opened["precision"], "exact_thread", "{thread}");
            assert_eq!(opened["resolved_url"], format!("t3code://threads/a8b70436-93a0-4579-93af-5b2018082006/{encoded}"));

            let list = listed(&actor);
            assert_eq!(list[0]["id"], "t3-code", "the app the chat is in comes first");
            assert_eq!(list[0]["open_precision"], "exact_thread");
            let host = |id: &str| list.iter().find(|h| h["id"] == id).map(|h| h["is_host"] == true);
            assert_eq!(host("claude-code"), Some(true), "Claude Code runs this chat too");
            assert_eq!(host("codex"), Some(false));
        }

        // Claude Code's own session opens in Claude Desktop by the link that app accepts.
        let terminal = json!({
            "id": "mcp_rust_3_4", "harness_id": "mcp-stdio", "provider": "mcp-stdio", "session_id": claude,
            "where": { "CLAUDE_CODE_SESSION_ID": claude },
        });
        assert_eq!(open(&terminal, "claude-desktop")["resolved_url"], format!("claude://resume?session={claude}"));
        let in_claude = open(&terminal, "claude-code");
        let argv = in_claude["argv"].as_array().unwrap();
        assert_eq!(&argv[1..], &[json!("--desktop"), json!("--resume"), json!(claude)]);

        // A chat that is not in T3 gets no made-up T3 link from another program's id, even when its app says it is T3.
        for harness in ["mcp-stdio", "t3-code"] {
            let actor = json!({
                "id": "mcp_rust_5_6", "harness_id": harness, "session_id": claude,
                "where": { "CLAUDE_CODE_SESSION_ID": claude },
            });
            assert_ne!(open(&actor, "t3-code")["precision"], "exact_thread", "{harness}");
            let list = listed(&actor);
            let t3 = list.iter().find(|h| h["id"] == "t3-code").unwrap();
            assert_ne!(t3["open_precision"], "exact_thread", "{harness}");
        }

        // Codex is asked for its own id, not Claude Code's.
        let codex = "01a07f1e-a9c9-7d31-9c55-0a1b2c3d4e5f";
        let both = json!({
            "id": "mcp_rust_7_8", "harness_id": "mcp-stdio", "session_id": claude,
            "where": { "CLAUDE_CODE_SESSION_ID": claude, "CODEX_SESSION_ID": codex },
        });
        assert_eq!(open(&both, "codex")["resolved_url"], format!("codex://threads/{codex}"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn installed_harnesses_and_open_in_match_python_contract() {
        let tmp = make_temp_dir("installed");
        let apps = tmp.join("Applications");
        fs::create_dir_all(apps.join("Cursor.app")).unwrap();
        fs::create_dir_all(apps.join("T3 Code (Nightly).app")).unwrap();
        fs::create_dir_all(apps.join("Terminal.app")).unwrap();
        let bin_dir = tmp.join("bin");
        make_exec(&bin_dir.join("codex"));

        let catalog_path = tmp.join("agent-harnesses.json");
        fs::write(
            &catalog_path,
            serde_json::to_string(&json!({
                "terminal_apps": [
                    { "id": "terminal", "name": "Terminal", "app_bundles": ["Terminal.app"] }
                ],
                "harnesses": [
                    { "id": "cursor", "name": "Cursor", "provider": "cursor", "category": "ide", "app_bundles": ["Cursor.app"], "accepts_workspace_arg": true },
                    { "id": "t3-code", "name": "T3 Code", "provider": "t3", "category": "ide", "app_bundles": ["T3 Code.app"] },
                    { "id": "codex", "name": "Codex", "provider": "openai", "category": "cli", "binaries": ["codex"], "cli_resume_flag": ["resume"] },
                    { "id": "windsurf", "name": "Devin Desktop", "provider": "windsurf", "category": "ide", "app_bundles": ["Devin.app", "Windsurf.app"] }
                ]
            }))
            .unwrap(),
        )
        .unwrap();

        let actor_val = json!({
            "id": "present:mcp_1",
            "name": "Cursor",
            "provider": "cursor",
            "harness_id": "cursor",
            "cwd": tmp.to_string_lossy(),
        });
        let actor = actor_val.as_object().unwrap();

        let out = list_installed_harnesses(
            Some(&[apps.clone()]),
            Some(&bin_dir.to_string_lossy()),
            Some(&tmp),
            Some(&catalog_path),
            Some(actor),
            &[],
        )
        .unwrap();
        let arr = out["harnesses"].as_array().unwrap();
        assert_eq!(arr[0]["id"], "cursor");
        assert_eq!(arr[0]["is_host"], true);
        let ids: Vec<&str> = arr.iter().filter_map(|h| h["id"].as_str()).collect();
        assert!(ids.contains(&"t3-code"));
        assert!(ids.contains(&"codex"));
        assert!(!ids.contains(&"windsurf"));

        let opened = open_actor_in_harness(
            actor,
            "cursor",
            Some(arr),
            Some(&[apps]),
            None,
            Some(&tmp),
            Some(&catalog_path),
            true,
            false,
            &[],
        )
        .unwrap();
        assert_eq!(
            opened["argv"],
            json!(["open", "-a", tmp.join("Applications/Cursor.app").to_string_lossy(), tmp.to_string_lossy()])
        );

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn open_session_evaluates_require_same_host_context_probes_overrides_and_open_prefs() {
        let tmp = make_temp_dir("open-session-v3");
        let apps = tmp.join("Applications");
        let home = tmp.join("home");
        let workdir = tmp.join("repo");
        fs::create_dir_all(&workdir).unwrap();
        fs::create_dir_all(home.join(".t3/userdata")).unwrap();
        fs::write(home.join(".t3/userdata/environment-id"), "env_local_42\n").unwrap();

        // Install fake T3 Code (Nightly).app with Info.plist CFBundleIdentifier + CFBundleURLSchemes
        let t3_plist = apps.join("T3 Code (Nightly).app/Contents/Info.plist");
        fs::create_dir_all(t3_plist.parent().unwrap()).unwrap();
        fs::write(
            &t3_plist,
            r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.t3tools.t3code</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLSchemes</key><array><string>t3code</string></array>
  </dict></array>
</dict></plist>"#,
        )
        .unwrap();

        // Install fake ChatGPT.app carrying Codex bundle_id + scheme
        let codex_plist = apps.join("ChatGPT.app/Contents/Info.plist");
        fs::create_dir_all(codex_plist.parent().unwrap()).unwrap();
        fs::write(
            &codex_plist,
            r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.openai.codex</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLSchemes</key><array><string>codex</string></array>
  </dict></array>
</dict></plist>"#,
        )
        .unwrap();

        let bin_dir = tmp.join("bin");
        make_exec(&bin_dir.join("codex"));
        make_exec(&bin_dir.join("custom-v9"));

        // Drop a brand-new unseen harness via ~/.xdive/harness-overrides.json (ZERO recompile!)
        fs::create_dir_all(home.join(".xdive")).unwrap();
        fs::write(
            home.join(".xdive/harness-overrides.json"),
            serde_json::to_string_pretty(&json!({
                "harnesses": [{
                    "id": "custom-future-v9",
                    "name": "Custom Future V9",
                    "provider": "future",
                    "category": "cli",
                    "binaries": ["custom-v9"],
                    "open_session": {
                        "steps": [{
                            "kind": "cli_exec",
                            "precision": "workspace_app",
                            "requires": ["binary_path", "cwd"],
                            "argv": ["{binary_path}", "--open", "{cwd}"]
                        }]
                    }
                }]
            }))
            .unwrap(),
        )
        .unwrap();

        // Save favorites & order prefs
        save_open_prefs(
            &home,
            &json!({ "favorites": ["t3-code"], "order": ["t3-code", "codex"] }),
        )
        .unwrap();

        let real_catalog = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .join("tools/route-model-calls/read-data/agent-harnesses.json");

        // 1. Codex peer -> Codex (same host!) -> url_open codex://threads/{id}
        let codex_actor = json!({
            "id": "codex:thr-123",
            "name": "Leo",
            "provider": "openai",
            "harness_id": "codex",
            "session_id": "thr-123",
            "cwd": workdir.to_string_lossy(),
        });
        let opened_same = open_actor_in_harness(
            codex_actor.as_object().unwrap(),
            "codex",
            None,
            Some(&[apps.clone()]),
            Some(&bin_dir.to_string_lossy()),
            Some(&home),
            Some(&real_catalog),
            true,
            false,
            &[],
        )
        .unwrap();
        assert_eq!(opened_same["step_kind"], "url_open");
        assert_eq!(opened_same["precision"], "exact_thread");
        assert_eq!(opened_same["resolved_url"], "codex://threads/thr-123");

        // 2. Claude peer -> Codex (cross-host!) -> skips require_same_host step 1, runs cli_exec `codex app {cwd}`!
        let claude_actor = json!({
            "id": "claude:sess-999",
            "name": "Emma",
            "provider": "claude",
            "harness_id": "claude-code",
            "session_id": "sess-999",
            "cwd": workdir.to_string_lossy(),
        });
        let opened_cross = open_actor_in_harness(
            claude_actor.as_object().unwrap(),
            "codex",
            None,
            Some(&[apps.clone()]),
            Some(&bin_dir.to_string_lossy()),
            Some(&home),
            Some(&real_catalog),
            true,
            false,
            &[],
        )
        .unwrap();
        assert_eq!(opened_cross["step_kind"], "cli_exec");
        assert_eq!(opened_cross["precision"], "workspace_app");
        assert_eq!(
            opened_cross["argv"],
            json!([bin_dir.join("codex").to_string_lossy(), "app", workdir.to_string_lossy()])
        );

        // 3. T3 peer -> T3 Code reads ~/.t3/userdata/environment-id via context_probes!
        let t3_actor = json!({
            "id": "t3:5bab9ceb",
            "name": "Robbie",
            "provider": "t3-code",
            "harness_id": "t3-code",
            "thread_id": "5bab9ceb",
            "cwd": workdir.to_string_lossy(),
        });
        let opened_t3 = open_actor_in_harness(
            t3_actor.as_object().unwrap(),
            "t3-code",
            None,
            Some(&[apps.clone()]),
            Some(&bin_dir.to_string_lossy()),
            Some(&home),
            Some(&real_catalog),
            true,
            false,
            &[],
        )
        .unwrap();
        assert_eq!(opened_t3["step_kind"], "url_open");
        assert_eq!(opened_t3["precision"], "exact_thread");
        assert_eq!(opened_t3["resolved_url"], "t3code://threads/env_local_42/5bab9ceb");

        // 4. Custom override harness works end-to-end with zero recompile!
        let opened_custom = open_actor_in_harness(
            claude_actor.as_object().unwrap(),
            "custom-future-v9",
            None,
            Some(&[apps]),
            Some(&bin_dir.to_string_lossy()),
            Some(&home),
            Some(&real_catalog),
            true,
            false,
            &[],
        )
        .unwrap();
        assert_eq!(opened_custom["step_kind"], "cli_exec");
        assert_eq!(
            opened_custom["argv"],
            json!([bin_dir.join("custom-v9").to_string_lossy(), "--open", workdir.to_string_lossy()])
        );

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn connect_writes_only_a_place_xdive_stays() {
        assert!(!stays(Path::new("/Volumes/xdive/xdive.app/Contents/MacOS/xdive-daemon")));
        assert!(!stays(Path::new("/private/var/folders/x/T/AppTranslocation/1A2B/d/xdive.app/Contents/MacOS/xdive-daemon")));
        assert!(!stays(Path::new("xdive")));
        let (command, args) = resolve_mcp_command(None, Some("xdive")).unwrap();
        assert!(is_executable_file(Path::new(&command)), "{command} is not there");
        assert_eq!(args, ["mcp"]);
    }

    /// The program of a made-up home folder, and one AI app's settings in it.
    struct Settings {
        tmp: PathBuf,
        program: PathBuf,
        file: PathBuf,
        id: &'static str,
    }

    impl Settings {
        fn of(id: &'static str) -> Self {
            let tmp = make_temp_dir("yours");
            let program = tmp.join("xdive.app/Contents/MacOS/xdive-daemon");
            make_exec(&program);
            let file = tmp.join(match id {
                "codex" => ".codex/config.toml",
                "hermes" => ".hermes/config.yaml",
                _ => ".cursor/mcp.json",
            });
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            Self { tmp, program, file, id }
        }

        fn attach(&self, dry_run: bool) -> Value {
            let catalog = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tools/route-model-calls/read-data/agent-harnesses.json");
            let only = [self.id.to_string()];
            attach_all_harnesses(Some(&self.tmp), Some(&self.program), None, dry_run, Some(&only), Some(&catalog), &[]).unwrap()["details"][self.id].clone()
        }

        fn text(&self) -> String {
            fs::read_to_string(&self.file).unwrap()
        }
    }

    impl Drop for Settings {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.tmp);
        }
    }

    /// Attaches twice, the second time nothing is written. `<xdive>` is the program. Names every case that comes out differently.
    fn becomes(cases: &[(&'static str, &str, &str)]) {
        let mut wrong = Vec::new();
        for (id, before, after) in cases {
            let settings = Settings::of(id);
            let wanted = after.replace("<xdive>", &settings.program.to_string_lossy());
            fs::write(&settings.file, before).unwrap();
            let (first, text) = (settings.attach(false), settings.text());
            let (again, later) = (settings.attach(false), settings.text());
            if first["status"] != "attached" || text != wanted || again["status"] != "already_attached" || later != wanted {
                wrong.push(format!("CASE {id} {before:?}\n  {} then {}: {text:?}", first["status"], again["status"]));
            }
        }
        assert!(wrong.is_empty(), "{} of {} cases differ\n{}", wrong.len(), cases.len(), wrong.join("\n"));
    }

    /// Each of these got a second entry, and Codex could not read its settings any more.
    #[test]
    fn codex_finds_its_entry_however_it_is_written() {
        let headers = ["[mcp_servers.\"xdive\"]", "['mcp_servers'.xdive]", "[ mcp_servers . xdive ]", "[mcp_servers.xdive] # mine", "\t[mcp_servers.\"\\u0078dive\"]"];
        let texts = headers.map(|header| {
            (
                format!("a = 1\n\n{header}\n\"command\" = \"/old\" # was here\nargs = [\n  [\"x\"], # ]\n]\nenv.A = \"b\"\n\n[z]\nb = 2\n"),
                format!("a = 1\n\n{header}\ncommand = \"<xdive>\"\nargs = [\"mcp\"]\nenv.A = \"b\"\n\n[z]\nb = 2\n"),
            )
        });
        becomes(&texts.each_ref().map(|(before, after)| ("codex", before.as_str(), after.as_str())));
    }

    #[test]
    fn windows_line_ends_stay() {
        becomes(&[
            ("codex", "a = 1\r\n[mcp_servers.xdive]\r\ncommand = \"/old\"\r\nenabled = false\r\n\r\n[z]\r\nb = 2\r\n",
             "a = 1\r\n[mcp_servers.xdive]\r\ncommand = \"<xdive>\"\r\nargs = [\"mcp\"]\r\nenabled = true\r\n\r\n[z]\r\nb = 2\r\n"),
            ("codex", "a = 1\r\nb = 2", "a = 1\r\nb = 2\r\n\r\n[mcp_servers.xdive]\r\ncommand = \"<xdive>\"\r\nargs = [\"mcp\"]\r\n"),
            ("hermes", "mcp_servers:\r\n  a:\r\n    command: x\r\nz: 1\r\n",
             "mcp_servers:\r\n  a:\r\n    command: x\r\n  xdive:\r\n    command: \"<xdive>\"\r\n    args: [\"mcp\"]\r\nz: 1\r\n"),
            ("hermes", "mcp_servers:\r\n  a: 1\r\n", "mcp_servers:\r\n  a: 1\r\n\r\n  xdive:\r\n    command: \"<xdive>\"\r\n    args: [\"mcp\"]\r\n"),
        ]);
    }

    #[test]
    fn hermes_keeps_the_indentation_of_the_file() {
        becomes(&[
            ("hermes", "mcp_servers:\n    a:\n        command: x\nz: 1\n",
             "mcp_servers:\n    a:\n        command: x\n    xdive:\n        command: \"<xdive>\"\n        args: [\"mcp\"]\nz: 1\n"),
            ("hermes", "\"mcp_servers\": # mine\n    'xdive': # old\n        command: /old\n    a:\n        command: x\n",
             "\"mcp_servers\": # mine\n    xdive:\n        command: \"<xdive>\"\n        args: [\"mcp\"]\n    a:\n        command: x\n"),
        ]);
    }

    #[test]
    fn hermes_fills_an_empty_part() {
        let texts = ["{}", "{ }", "null", "~"].map(|empty| (format!("a: 1\nmcp_servers: {empty}\nz: 1\n"), format!("mcp_servers: {empty}  # none yet\nz: 1\n")));
        let entry = "  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\nz: 1\n";
        let (plain, noted) = (format!("a: 1\nmcp_servers:\n{entry}"), format!("mcp_servers: # none yet\n{entry}"));
        let cases: Vec<_> = texts.iter().flat_map(|(a, b)| [("hermes", a.as_str(), plain.as_str()), ("hermes", b.as_str(), noted.as_str())]).collect();
        becomes(&cases);
    }

    /// The same words inside a long text, or in somebody else's entry, are not xdive's place.
    #[test]
    fn the_same_words_elsewhere_are_left_alone() {
        becomes(&[
            ("codex", "a = '''\n[mcp_servers.xdive]\n'''\n", "a = '''\n[mcp_servers.xdive]\n'''\n\n[mcp_servers.xdive]\ncommand = \"<xdive>\"\nargs = [\"mcp\"]\n"),
            ("hermes", "c: |\n  mcp_servers:\nmcp_servers:\n  a:\n    xdive: 1\nz: 1\n",
             "c: |\n  mcp_servers:\nmcp_servers:\n  a:\n    xdive: 1\n  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\nz: 1\n"),
        ]);
    }

    /// An entry somebody wrote by hand, for an app that is gone.
    #[test]
    fn an_entry_for_an_app_that_is_gone_is_replaced() {
        becomes(&[
            ("codex", "[mcp_servers.'xdive']\ncommand = '/gone/xdive'\n", "[mcp_servers.'xdive']\ncommand = \"<xdive>\"\nargs = [\"mcp\"]\n"),
            ("hermes", "mcp_servers:\n  xdive:\n    command: /gone/xdive # mine\n", "mcp_servers:\n  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\n"),
        ]);
    }

    /// What was right before stays the same to the letter.
    #[test]
    fn ordinary_settings_are_written_as_the_app_writes_them() {
        becomes(&[
            ("codex", "", "\n[mcp_servers.xdive]\ncommand = \"<xdive>\"\nargs = [\"mcp\"]\n"),
            ("codex", "a = 1\n[projects.\"/a.b/c\"]\nt = \"x\"", "a = 1\n[projects.\"/a.b/c\"]\nt = \"x\"\n\n[mcp_servers.xdive]\ncommand = \"<xdive>\"\nargs = [\"mcp\"]\n"),
            ("codex", "[mcp_servers.xdive]\nenabled = false\n# mine\ntimeout = 3\n\n[mcp_servers.xdive.env]\nA = \"b\"\n",
             "[mcp_servers.xdive]\ncommand = \"<xdive>\"\nargs = [\"mcp\"]\nenabled = true\n# mine\ntimeout = 3\n\n[mcp_servers.xdive.env]\nA = \"b\"\n"),
            ("hermes", "", "mcp_servers:\n  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\n"),
            ("hermes", "---\na:\n- b: 1\nc: {\n}\n", "---\na:\n- b: 1\nc: {\n}\nmcp_servers:\n  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\n"),
            ("hermes", "mcp_servers:\n  a:\n    command: x\n\n# more: here\nz: 1\n",
             "mcp_servers:\n  a:\n    command: x\n\n  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\n# more: here\nz: 1\n"),
            ("hermes", "mcp_servers:\n  xdive:\n    command: /old\n  a:\n    command: x\n",
             "mcp_servers:\n  xdive:\n    command: \"<xdive>\"\n    args: [\"mcp\"]\n  a:\n    command: x\n"),
        ]);
    }

    /// Codex and Hermes could not read what came out.
    #[test]
    fn what_cannot_be_changed_safely_stays() {
        let mut wrong = Vec::new();
        for (id, text) in [
            ("codex", "mcp_servers = { a = { command = \"x\" } }\n"), ("codex", "mcp_servers.xdive.command = \"/bin/ls\"\n"), ("codex", "\"mcp_servers\".a.command = \"x\"\n"),
            ("codex", "[mcp_servers]\nxdive = { command = \"/bin/ls\" }\n"), ("codex", "[mcp_servers]\nxdive.command = \"/bin/ls\"\n"), ("codex", "[[mcp_servers]]\na = 1\n"),
            ("codex", "[mcp_servers.xdive]\ncommand = \"/bin/ls\"\n[mcp_servers.\"xdive\"]\n"), ("codex", "[mcp_servers.xdive\n"), ("codex", "a = \"\"\"\nno end\n"), ("codex", "just words\n"),
            ("hermes", "mcp_servers: { a: { command: x } }\n"), ("hermes", "mcp_servers: &all\n  a:\n    command: x\n"), ("hermes", "mcp_servers:\n\ta:\n\t\tcommand: x\n"),
            ("hermes", "mcp_servers:\n- a\n"), ("hermes", "mcp_servers:\n    a: 1\n  b: 2\n"), ("hermes", "{ mcp_servers: {} }\n"), ("hermes", "a: 1\n---\nb: 2\n"), ("hermes", "  a: 1\n"),
            ("hermes", "mcp_servers:\n  xdive: &x\n    command: /bin/ls\nb: *x\n"), ("hermes", "mcp_servers: {}\nmcp_servers: {}\n"), ("hermes", "just words\n"),
        ] {
            let settings = Settings::of(id);
            fs::write(&settings.file, text).unwrap();
            let result = settings.attach(false);
            let nothing_changed = result["reason"].as_str().is_some_and(|reason| reason.contains("nothing was changed"));
            if result["status"] != "skipped" || !nothing_changed || settings.text() != text {
                wrong.push(format!("CASE {id} {text:?}\n  {result}: {:?}", settings.text()));
            }
        }
        assert!(wrong.is_empty(), "{} cases differ\n{}", wrong.len(), wrong.join("\n"));
    }

    /// Letters another program saved in its own way cannot be read, and are not taken for an empty file.
    #[test]
    fn a_file_in_another_alphabet_stays() {
        for id in ["codex", "hermes", "cursor"] {
            let settings = Settings::of(id);
            let bytes = [0x61, 0xFF, 0xFE, 0xC0, 0x62];
            fs::write(&settings.file, bytes).unwrap();
            assert_eq!(settings.attach(false)["status"], "skipped", "{id}");
            assert_eq!(fs::read(&settings.file).unwrap(), bytes, "{id}");
        }
    }

    /// Some people keep their settings elsewhere and have only a link here.
    #[test]
    fn a_link_to_your_settings_stays_a_link() {
        let mut wrong = Vec::new();
        for (id, there) in [("codex", true), ("hermes", true), ("cursor", true), ("codex", false)] {
            let settings = Settings::of(id);
            let real = settings.tmp.join("dotfiles/settings");
            fs::create_dir_all(real.parent().unwrap()).unwrap();
            if there {
                fs::write(&real, "").unwrap();
                fs::set_permissions(&real, fs::Permissions::from_mode(0o640)).unwrap();
            }
            std::os::unix::fs::symlink("../dotfiles/settings", &settings.file).unwrap();
            let status = settings.attach(false)["status"].clone();
            let mode = fs::metadata(&real).map(|meta| meta.permissions().mode() & 0o777).unwrap_or(0);
            let written = fs::read_to_string(&real).unwrap_or_default().contains("xdive");
            if status != "attached" || fs::read_link(&settings.file).is_err() || !written || mode != if there { 0o640 } else { 0o600 } {
                wrong.push(format!("CASE {id}, its file is there: {there}. {status}, written: {written}, mode {mode:o}"));
            }
        }
        assert!(wrong.is_empty(), "{}", wrong.join("\n"));
    }

    /// An entry that already says the right thing is left as somebody wrote it, and a dry run writes nothing.
    #[test]
    fn an_entry_that_is_right_is_not_written_again() {
        let mut wrong = Vec::new();
        for (id, text, status) in [
            ("codex", "[mcp_servers.\"xdive\"]\nargs = [ # mine\n  'mcp',\n]\ncommand = '<xdive>' # here\nenabled = true # never false\ntimeout = 3\n", "already_attached"),
            ("codex", "[mcp_servers.xdive]\r\ncommand = \"<xdive>\"\r\nargs = [\"mcp\"]\r\n", "already_attached"),
            ("codex", "[mcp_servers.xdive]\ncommand = \"<xdive>\"\nargs = [\"mcp\", \"more\"]\n", "attached"),
            ("codex", "[mcp_servers.xdive]\ncommand = \"<xdive>\"\nargs = [\"mcp\"]\nenabled = false\n", "attached"),
            ("hermes", "mcp_servers:\n  xdive:\n    command: <xdive> # here\n    args:\n    - mcp\n    env:\n      A: b\n    timeout: 3\n", "already_attached"),
            ("hermes", "mcp_servers:\n  xdive:\n    args: [mcp]\n    command: '<xdive>'\n    enabled: true\n", "already_attached"),
            ("hermes", "mcp_servers:\n  xdive:\n    command: <xdive>\n    args:\n      - mcp\n      - more\n", "attached"),
            ("hermes", "mcp_servers:\n  xdive:\n    command: <xdive>\n    args: [mcp]\n    enabled: false\n", "attached"),
        ] {
            let settings = Settings::of(id);
            let text = text.replace("<xdive>", &settings.program.to_string_lossy());
            fs::write(&settings.file, &text).unwrap();
            let result = settings.attach(true);
            if result["status"] != status || result["updated"] != (status == "attached") || settings.text() != text {
                wrong.push(format!("CASE {id} {text:?}\n  {result}"));
            }
        }
        assert!(wrong.is_empty(), "{} cases differ\n{}", wrong.len(), wrong.join("\n"));
    }
}
