//! Native arm64 Rust CLI operations: run-log replay parser/formatter, command validation,
//! and human report formatters (`cmd_replay`, `cmd_models`, `cmd_attach_all`, `cmd_actors`,
//! `cmd_notes`, `cmd_bench`, `cmd_run`, `pointer_check`, `cmd_doctor` sections).
//!
//! Zero extra Cargo dependencies (`std` + `serde_json` only).

use serde_json::{json, Value};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

// ------------------------------------------------------------------ Helpers

fn py_str(v: Option<&Value>) -> String {
    match v {
        None | Some(Value::Null) => "None".to_string(),
        Some(Value::Bool(true)) => "True".to_string(),
        Some(Value::Bool(false)) => "False".to_string(),
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        Some(other) => other.to_string(),
    }
}

fn fmt_g(val: f64) -> String {
    if val.fract() == 0.0 && val.abs() < 1e15 {
        format!("{}", val as i64)
    } else {
        let s = format!("{val:.6}");
        s.trim_end_matches('0').trim_end_matches('.').to_string()
    }
}

fn io_err_message(err: &io::Error) -> String {
    match err.kind() {
        io::ErrorKind::NotFound => "No such file or directory".to_string(),
        io::ErrorKind::PermissionDenied => "Permission denied".to_string(),
        io::ErrorKind::IsADirectory => "Is a directory".to_string(),
        _ => {
            let s = err.to_string();
            if let Some((msg, _)) = s.rsplit_once(" (os error ") {
                msg.to_string()
            } else {
                s
            }
        }
    }
}

// ------------------------------------------------------------------ Replay Engine

fn split_lines_keep_newline(bytes: &[u8]) -> Vec<&[u8]> {
    let mut lines = Vec::new();
    let mut start = 0usize;
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'\n' {
            lines.push(&bytes[start..=i]);
            start = i + 1;
        }
    }
    if start < bytes.len() {
        lines.push(&bytes[start..]);
    }
    lines
}

fn is_ascii_blank(bytes: &[u8]) -> bool {
    bytes
        .iter()
        .all(|b| matches!(b, b' ' | b'\t' | b'\r' | b'\n' | 0x0B | 0x0C))
}

fn find_latest_jsonl(dir: &Path) -> Result<Option<PathBuf>, io::Error> {
    let mut best: Option<(u128, String, PathBuf)> = None;
    for entry_res in fs::read_dir(dir)? {
        let Ok(entry) = entry_res else { continue };
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("jsonl") {
            continue;
        }
        let Ok(meta) = fs::metadata(&path) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let mtime_ns = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let name = entry.file_name().to_string_lossy().to_string();
        let take = match &best {
            None => true,
            Some((bm, bn, _)) => (mtime_ns, &name) > (*bm, bn),
        };
        if take {
            best = Some((mtime_ns, name, path));
        }
    }
    Ok(best.map(|(_, _, p)| p))
}

/// Parse and format a run log file (or latest `*.jsonl` in a directory) with exact `cmd_replay` semantics.
pub fn replay_file(raw_path: &str) -> Value {
    let mut path = PathBuf::from(raw_path);
    match fs::metadata(&path) {
        Ok(meta) => {
            if !meta.is_dir() && !meta.is_file() {
                return json!({
                    "ok": true,
                    "exit_code": 1,
                    "stdout_lines": [],
                    "stderr_lines": [format!("cannot replay {}: not a regular file", path.display())],
                    "timings": [],
                });
            }
            if meta.is_dir() {
                match find_latest_jsonl(&path) {
                    Ok(Some(latest)) => path = latest,
                    Ok(None) => {
                        return json!({
                            "ok": true,
                            "exit_code": 1,
                            "stdout_lines": [format!("no runs in {}", path.display())],
                            "stderr_lines": [],
                            "timings": [],
                        });
                    }
                    Err(e) => {
                        return json!({
                            "ok": true,
                            "exit_code": 1,
                            "stdout_lines": [],
                            "stderr_lines": [format!("cannot replay {}: {}", path.display(), io_err_message(&e))],
                            "timings": [],
                        });
                    }
                }
            }
        }
        Err(e) => {
            return json!({
                "ok": true,
                "exit_code": 1,
                "stdout_lines": [],
                "stderr_lines": [format!("cannot replay {}: {}", path.display(), io_err_message(&e))],
                "timings": [],
            });
        }
    }

    let raw_bytes = match fs::read(&path) {
        Ok(b) => b,
        Err(e) => {
            return json!({
                "ok": true,
                "exit_code": 1,
                "stdout_lines": [],
                "stderr_lines": [format!("cannot replay {}: {}", path.display(), io_err_message(&e))],
                "timings": [],
            });
        }
    };

    let display_path = path.display().to_string();
    let mut events: Vec<Value> = Vec::new();
    let mut incomplete = false;
    let mut stderr_lines: Vec<String> = Vec::new();

    for (idx, orig_row) in split_lines_keep_newline(&raw_bytes).into_iter().enumerate() {
        let lineno = idx + 1;
        let row = if lineno == 1 {
            orig_row.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(orig_row)
        } else {
            orig_row
        };
        if is_ascii_blank(row) {
            continue;
        }
        let unterminated = !row.ends_with(b"\n");
        let line_str = match std::str::from_utf8(row) {
            Ok(s) => s,
            Err(err) => {
                let partial_utf8 = unterminated && err.error_len().is_none();
                let msg = format!("line {lineno}: invalid UTF-8");
                if partial_utf8 && !events.is_empty() {
                    incomplete = true;
                    stderr_lines.push(format!(
                        "warning: {display_path}: {msg} at the end of the log; showing complete records only"
                    ));
                    break;
                }
                return json!({
                    "ok": true,
                    "exit_code": 1,
                    "stdout_lines": [],
                    "stderr_lines": [format!("cannot replay {display_path}: {msg}")],
                    "timings": [],
                });
            }
        };

        let record: Value = match serde_json::from_str(line_str) {
            Ok(v) => v,
            Err(_) => {
                let msg = format!("line {lineno}: invalid JSON record");
                if unterminated && !events.is_empty() {
                    incomplete = true;
                    stderr_lines.push(format!(
                        "warning: {display_path}: {msg} at the end of the log; showing complete records only"
                    ));
                    break;
                }
                return json!({
                    "ok": true,
                    "exit_code": 1,
                    "stdout_lines": [],
                    "stderr_lines": [format!("cannot replay {display_path}: {msg}")],
                    "timings": [],
                });
            }
        };

        let valid_obj = record
            .as_object()
            .and_then(|m| m.get("type"))
            .and_then(|v| v.as_str())
            .is_some();
        if !valid_obj {
            let msg = format!("line {lineno}: expected an event object with a string type");
            return json!({
                "ok": true,
                "exit_code": 1,
                "stdout_lines": [],
                "stderr_lines": [format!("cannot replay {display_path}: {msg}")],
                "timings": [],
            });
        }
        events.push(record);
    }

    let mut stdout_lines: Vec<String> = vec![format!("replay {display_path}")];
    let mut timings: Vec<Value> = Vec::new();
    for ev in &events {
        let kind = ev.get("type").and_then(|v| v.as_str()).unwrap_or("");
        match kind {
            "session" => {
                stdout_lines.push(format!(
                    "session: provider={} decider={} live={}",
                    py_str(ev.get("provider")),
                    py_str(ev.get("decider")),
                    py_str(ev.get("live")),
                ));
            }
            "turn" => {
                let t = ev.get("t").and_then(|v| v.as_f64()).unwrap_or(0.0);
                stdout_lines.push(format!(
                    "[{t:7.3}] turn {} frame #{}",
                    py_str(ev.get("turn")),
                    py_str(ev.get("frame_seq")),
                ));
            }
            "turn_done" => {
                let txt = ev.get("text").and_then(|v| v.as_str()).unwrap_or("");
                for l in txt.lines() {
                    if !l.trim().is_empty() {
                        stdout_lines.push(format!("           | {l}"));
                    }
                }
            }
            "timing" => {
                timings.push(ev.clone());
            }
            "run_done" => {
                let t = ev.get("t").and_then(|v| v.as_f64()).unwrap_or(0.0);
                let status = py_str(ev.get("status"));
                let summary = ev
                    .get("summary")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                stdout_lines.push(format!("[{t:7.3}] {status}: {summary}"));
            }
            _ => {}
        }
    }

    json!({
        "ok": true,
        "exit_code": if incomplete { 1 } else { 0 },
        "stdout_lines": stdout_lines,
        "stderr_lines": stderr_lines,
        "timings": timings,
    })
}

// ------------------------------------------------------------------ CLI Formatters & Validators

pub fn format_models(
    vendor: &str,
    date: &str,
    source: &str,
    total_count: usize,
    models: &[Value],
    vision: bool,
    tools: bool,
) -> Vec<String> {
    let mut wants_parts = Vec::new();
    if vision {
        wants_parts.push("take images");
    }
    if tools {
        wants_parts.push("call tools");
    }
    let wants_suffix = if wants_parts.is_empty() {
        String::new()
    } else {
        format!(" that {}", wants_parts.join(" and "))
    };
    let mut lines = vec![format!(
        "{vendor} models{wants_suffix}: {} of {total_count} (catalog from {date}, {source})",
        models.len()
    )];
    for m in models {
        let id = m.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let has_vision = m.get("vision").and_then(|v| v.as_bool()).unwrap_or(false);
        let has_tools = m.get("tools").and_then(|v| v.as_bool()).unwrap_or(false);
        let tested = m.get("tested").and_then(|v| v.as_bool()).unwrap_or(false);
        let mark = if tested { "  tested with xdive" } else { "" };
        let mut cap_parts = Vec::new();
        if has_vision {
            cap_parts.push("images");
        }
        if has_tools {
            cap_parts.push("tools");
        }
        let caps = if cap_parts.is_empty() {
            "-".to_string()
        } else {
            cap_parts.join(",")
        };
        lines.push(format!("  {vendor}:{id:<48} {caps:<13}{mark}"));
    }
    if !vision || !tools {
        lines.push(format!(
            "xdive needs both: xdive models --provider {vendor} --vision --tools"
        ));
    }
    lines
}

pub fn format_attach_all(result: &Value, invite_line: &str) -> Vec<String> {
    let dry_run = result
        .get("dry_run")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let prefix = if dry_run { "[dry-run] " } else { "" };
    let command = result.get("command").and_then(|v| v.as_str()).unwrap_or("");
    let args: Vec<&str> = result
        .get("args")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
        .unwrap_or_default();
    let mut lines = vec![format!("{prefix}xdive MCP command: {command} {}", args.join(" "))];

    let attached: Vec<&str> = result
        .get("attached")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
        .unwrap_or_default();
    if !attached.is_empty() {
        lines.push(format!(
            "  attached ({}): {}",
            attached.len(),
            attached.join(", ")
        ));
    }
    let already: Vec<&str> = result
        .get("already_attached")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
        .unwrap_or_default();
    if !already.is_empty() {
        lines.push(format!(
            "  already attached ({}): {}",
            already.len(),
            already.join(", ")
        ));
    }
    let skipped: Vec<&str> = result
        .get("skipped")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
        .unwrap_or_default();
    if !skipped.is_empty() {
        let details = result.get("details").and_then(|v| v.as_object());
        let reasons: Vec<String> = skipped
            .iter()
            .map(|hid| {
                let reason = details
                    .and_then(|d| d.get(*hid))
                    .and_then(|v| v.get("reason"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("skipped");
                format!("{hid} ({reason})")
            })
            .collect();
        lines.push(format!(
            "  skipped ({}): {}",
            skipped.len(),
            reasons.join(", ")
        ));
    }
    lines.push(format!("\n1-line chat invite:\n  {invite_line}"));
    lines
}

pub fn format_actors_tsv(rows: &[Value]) -> Vec<String> {
    let fields = [
        "name",
        "chat",
        "session",
        "computer",
        "model",
        "provider",
        "working_on",
        "last_active",
    ];
    let mut lines = Vec::with_capacity(rows.len() + 2);
    lines.push(fields.join("\t"));
    for row in rows {
        let cols: Vec<String> = fields
            .iter()
            .map(|f| match row.get(*f) {
                None | Some(Value::Null) => String::new(),
                Some(Value::String(s)) => s.clone(),
                Some(Value::Bool(true)) => "True".to_string(),
                Some(Value::Bool(false)) => "False".to_string(),
                Some(Value::Number(n)) => n.to_string(),
                Some(other) => other.to_string(),
            })
            .collect();
        lines.push(cols.join("\t"));
    }
    lines.push(format!("{} actor rows", rows.len()));
    lines
}

pub fn format_notes_list(
    notes: &serde_json::Map<String, Value>,
    max_apps: i64,
    max_lines: i64,
    max_chars: i64,
    store_path: &str,
    app_notes_enabled: bool,
) -> Vec<String> {
    let mut lines = Vec::new();
    if notes.is_empty() {
        lines.push(r#"no app notes yet: xdive notes add <App> "<note>""#.to_string());
    }
    for (app, arr) in notes {
        lines.push(format!("{app}:"));
        if let Some(items) = arr.as_array() {
            for item in items {
                if let Some(s) = item.as_str() {
                    lines.push(format!("  - {s}"));
                }
            }
        }
    }
    lines.push(format!(
        "(up to {max_apps} apps, {max_lines} notes each, {max_chars} characters per note; stored in {store_path})"
    ));
    if !app_notes_enabled {
        lines.push("note: app_notes is off in the config, so these are not sent to the model".to_string());
    }
    lines
}

pub fn format_bench(
    backend_name: &str,
    width: i64,
    height: i64,
    jpeg_quality: i64,
    grabs: &[f64],
    encs: &[f64],
    sizes: &[i64],
) -> String {
    let med_f = |xs: &[f64]| -> f64 {
        if xs.is_empty() {
            return 0.0;
        }
        let mut s = xs.to_vec();
        s.sort_by(|a, b| a.total_cmp(b));
        s[s.len() / 2]
    };
    let med_i = |xs: &[i64]| -> i64 {
        if xs.is_empty() {
            return 0;
        }
        let mut s = xs.to_vec();
        s.sort();
        s[s.len() / 2]
    };
    format!(
        "capture {backend_name}: {width}x{height}, grab median {:.1} ms, jpeg q{jpeg_quality} median {:.1} ms, {} KB",
        med_f(grabs),
        med_f(encs),
        med_i(sizes) / 1024
    )
}

pub fn validate_run_args(req: &Value) -> Value {
    if let Some(vf) = req.get("voice_file").and_then(|v| v.as_str()) {
        if vf.trim().is_empty() {
            return json!({
                "ok": true,
                "error": {
                    "exit_code": 2,
                    "stream": "stderr",
                    "message": "error: --voice-file requires a nonblank WAV path",
                },
            });
        }
    }
    let has_voice = req.get("voice").and_then(|v| v.as_bool()).unwrap_or(false)
        || req
            .get("voice_file")
            .and_then(|v| v.as_str())
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false);
    if has_voice {
        if let Some(why) = req
            .get("local_speech_problem")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        {
            return json!({
                "ok": true,
                "error": {
                    "exit_code": 2,
                    "stream": "stderr",
                    "message": format!("error: {why}"),
                },
            });
        }
    }
    let live = req.get("live").and_then(|v| v.as_bool()).unwrap_or(false);
    let provider = req.get("provider").and_then(|v| v.as_str()).unwrap_or("");
    let provider_vendor = provider.split(':').next().unwrap_or("");
    if live {
        if provider_vendor == "fake" {
            return json!({
                "ok": true,
                "error": {
                    "exit_code": 2,
                    "stream": "stdout",
                    "message": format!(
                        "refusing --live: {provider} is a scripted model that does not look at the screen, so it runs in dry-run only. Pick a real model for --live."
                    ),
                },
            });
        }
        let no_tap = req.get("no_tap").and_then(|v| v.as_bool()).unwrap_or(false);
        if let Some(tap_msg) = req
            .get("tap_msg")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
        {
            if no_tap {
                return json!({
                    "ok": true,
                    "error": {
                        "exit_code": 2,
                        "stream": "stdout",
                        "message": tap_msg,
                    },
                });
            }
        }
    }
    let has_silent = req
        .get("silent_model")
        .and_then(|v| v.as_str())
        .map(|s| !s.is_empty())
        .unwrap_or(false);
    let has_text = req
        .get("text")
        .and_then(|v| v.as_str())
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false);
    if has_silent && (has_voice || has_text) {
        return json!({
            "ok": true,
            "error": {
                "exit_code": 2,
                "stream": "stderr",
                "message": "pass one of --silent-model, --text or --voice/--voice-file",
            },
        });
    }
    if !has_silent && !has_voice && !has_text {
        return json!({
            "ok": true,
            "error": {
                "exit_code": 2,
                "stream": "stdout",
                "message": "nothing to do: pass --text, --voice/--voice-file or --silent-model",
            },
        });
    }
    json!({ "ok": true, "error": Value::Null })
}

pub fn format_run_result(req: &Value) -> Value {
    let status = req.get("status").and_then(|v| v.as_str()).unwrap_or("");
    let turns = req.get("turns").and_then(|v| v.as_i64()).unwrap_or(0);
    let commands = req.get("commands").and_then(|v| v.as_i64()).unwrap_or(0);
    let summary = req.get("summary").and_then(|v| v.as_str()).unwrap_or("");
    let error = req.get("error").and_then(|v| v.as_str()).unwrap_or("");
    let live = req.get("live").and_then(|v| v.as_bool()).unwrap_or(false);

    let mut result_lines = Vec::new();
    if status == "unverified" {
        result_lines.push(format!(
            "result: unverified after {turns} turn(s), {commands} command(s); model claimed: {summary}"
        ));
        result_lines.push(format!("  why: {error}"));
    } else {
        let mut line = format!("result: {status} after {turns} turn(s), {commands} command(s)");
        if !summary.is_empty() {
            line.push_str(&format!(": {summary}"));
        }
        if !error.is_empty() {
            line.push_str(&format!(" [{error}]"));
        }
        result_lines.push(line);
    }

    let grabs = req.get("grabs").and_then(|v| v.as_i64()).unwrap_or(0);
    let kept = req.get("kept").and_then(|v| v.as_i64()).unwrap_or(0);
    let grab_ms = py_str(req.get("grab_ms"));
    let encode_ms = py_str(req.get("encode_ms"));
    let errors = req.get("errors").and_then(|v| v.as_i64()).unwrap_or(0);
    let last_error = py_str(req.get("last_error"));
    let err_suffix = if errors != 0 {
        format!(", errors {errors} ({last_error})")
    } else {
        String::new()
    };
    let capture_line = format!(
        "\ncapture: {grabs} grabs, {kept} kept by change gate, last grab {grab_ms} ms, encode {encode_ms} ms{err_suffix}"
    );

    let is_ok = matches!(status, "done" | "asked" | "max_turns") || (!live && status == "unverified");
    json!({
        "ok": true,
        "result_lines": result_lines,
        "capture_line": capture_line,
        "exit_code": if is_ok { 0 } else { 1 },
    })
}

pub fn format_pointer_check(req: &Value) -> Value {
    let pointer = req
        .get("pointer")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if pointer.is_empty() || matches!(pointer.to_lowercase().as_str(), "off" | "none") {
        return json!({
            "ok": true,
            "line": "off (optional: XDIVE_POINTER=dexter and XDIVE_DEXTER_URL=ws://host:port/ws)",
            "fix": Value::Null,
        });
    }
    if let Some(err) = req
        .get("url_error")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
    {
        return json!({
            "ok": true,
            "line": format!("MISCONFIGURED: {err}"),
            "fix": format!("The pointer lane is on but {err}."),
        });
    }
    let url = req.get("url").and_then(|v| v.as_str()).unwrap_or("");
    if let Some(err) = req
        .get("probe_error")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
    {
        return json!({
            "ok": true,
            "line": format!("NOT REACHABLE: {err}"),
            "fix": format!(
                "The pointer lane is on but no dexter-server answers at {url}. Start one (on a Mac: dexter-server serve --host 127.0.0.1 --port 8770 --device mlx), fix XDIVE_DEXTER_URL, or unset XDIVE_POINTER."
            ),
        });
    }
    let status = req.get("status").and_then(|v| v.as_str()).unwrap_or("");
    let cleartext = req
        .get("cleartext_remote")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let mut line = format!("{url} ok, {status}");
    if cleartext {
        line.push_str(
            " (WARNING: ws:// to another host sends app frames unencrypted; use wss:// or an SSH tunnel)",
        );
    }
    line.push_str(". Frames flow only from a client with a target app.");
    json!({
        "ok": true,
        "line": line,
        "fix": Value::Null,
    })
}

pub fn format_doctor_displays(displays: &[Value], cx: f64, cy: f64, unit: &str) -> Vec<String> {
    let mut lines = Vec::with_capacity(displays.len() + 1);
    for d in displays {
        let did = py_str(d.get("display_id"));
        let is_main = d.get("is_main").and_then(|v| v.as_bool()).unwrap_or(false);
        let main = if is_main { " main" } else { "" };
        let x = d.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let y = d.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let w = d.get("width_pt").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let h = d.get("height_pt").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let scale = d.get("scale").and_then(|v| v.as_f64()).unwrap_or(1.0);
        lines.push(format!(
            "  id {did}{main}: origin ({x:.0},{y:.0}) {w:.0}x{h:.0} {unit} @{}x",
            fmt_g(scale)
        ));
    }
    lines.push(format!("  cursor at ({cx:.0},{cy:.0})"));
    lines
}

pub fn dispatch_cli_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "cli_replay" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            Some(replay_file(path))
        }
        "cli_format_models" => {
            let vendor = req.get("vendor").and_then(|v| v.as_str()).unwrap_or("");
            let date = req.get("date").and_then(|v| v.as_str()).unwrap_or("");
            let source = req.get("source").and_then(|v| v.as_str()).unwrap_or("");
            let total_count = req
                .get("total_count")
                .and_then(|v| v.as_u64())
                .unwrap_or(0) as usize;
            let models = req
                .get("models")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            let vision = req.get("vision").and_then(|v| v.as_bool()).unwrap_or(false);
            let tools = req.get("tools").and_then(|v| v.as_bool()).unwrap_or(false);
            Some(json!({
                "ok": true,
                "lines": format_models(vendor, date, source, total_count, models, vision, tools),
            }))
        }
        "cli_format_attach_all" => {
            let result = req.get("result").unwrap_or(&Value::Null);
            let invite = req.get("invite_line").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "lines": format_attach_all(result, invite) }))
        }
        "cli_format_actors_tsv" => {
            let rows = req
                .get("rows")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            Some(json!({ "ok": true, "lines": format_actors_tsv(rows) }))
        }
        "cli_format_notes_list" => {
            let empty = serde_json::Map::new();
            let notes = req
                .get("notes")
                .and_then(|v| v.as_object())
                .unwrap_or(&empty);
            let max_apps = req.get("max_apps").and_then(|v| v.as_i64()).unwrap_or(0);
            let max_lines = req.get("max_lines").and_then(|v| v.as_i64()).unwrap_or(0);
            let max_chars = req.get("max_chars").and_then(|v| v.as_i64()).unwrap_or(0);
            let store_path = req.get("store_path").and_then(|v| v.as_str()).unwrap_or("");
            let enabled = req
                .get("app_notes_enabled")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            Some(json!({
                "ok": true,
                "lines": format_notes_list(notes, max_apps, max_lines, max_chars, store_path, enabled),
            }))
        }
        "cli_format_bench" => {
            let backend = req
                .get("backend_name")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let width = req.get("width").and_then(|v| v.as_i64()).unwrap_or(0);
            let height = req.get("height").and_then(|v| v.as_i64()).unwrap_or(0);
            let q = req
                .get("jpeg_quality")
                .and_then(|v| v.as_i64())
                .unwrap_or(0);
            let grabs: Vec<f64> = req
                .get("grabs")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_f64()).collect())
                .unwrap_or_default();
            let encs: Vec<f64> = req
                .get("encs")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_f64()).collect())
                .unwrap_or_default();
            let sizes: Vec<i64> = req
                .get("sizes")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_i64()).collect())
                .unwrap_or_default();
            Some(json!({
                "ok": true,
                "line": format_bench(backend, width, height, q, &grabs, &encs, &sizes),
            }))
        }
        "cli_validate_run_args" => Some(validate_run_args(req)),
        "cli_format_run_result" => Some(format_run_result(req)),
        "cli_pointer_check_format" => Some(format_pointer_check(req)),
        "cli_format_doctor_displays" => {
            let displays = req
                .get("displays")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            let cx = req.get("cursor_x").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let cy = req.get("cursor_y").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let unit = req.get("unit").and_then(|v| v.as_str()).unwrap_or("pt");
            Some(json!({
                "ok": true,
                "lines": format_doctor_displays(displays, cx, cy, unit),
            }))
        }
        "cli_parse_key_envs" => {
            let pairs: Vec<String> = req
                .get("pairs")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
                .unwrap_or_default();
            match parse_key_envs(&pairs) {
                Ok(parsed) => Some(json!({ "ok": true, "pairs": parsed })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "cli_format_doctor_provider_keys" => {
            let rows = req
                .get("rows")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            Some(json!({ "ok": true, "rows": format_doctor_provider_keys(rows) }))
        }
        "cli_format_speech_model_status" => {
            let py_ok = req
                .get("python_supported")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let runtime = req.get("runtime").and_then(|v| v.as_bool()).unwrap_or(false);
            let models = req
                .get("models")
                .and_then(|v| v.as_array())
                .map(|a| a.as_slice())
                .unwrap_or(&[]);
            let unsupported = req
                .get("unsupported")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            Some(format_speech_model_status(py_ok, runtime, models, unsupported))
        }
        "cli_validate_serve_port" => {
            let port = req.get("port").and_then(|v| v.as_i64()).unwrap_or(-1);
            Some(validate_serve_port(port))
        }
        "cli_format_serve_bind_error" => {
            let host = req.get("host").and_then(|v| v.as_str()).unwrap_or("");
            let port = req.get("port").and_then(|v| v.as_i64()).unwrap_or(0);
            let addr_in_use = req
                .get("addr_in_use")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let check_cmd = req.get("check_cmd").and_then(|v| v.as_str()).unwrap_or("");
            let gai_msg = req.get("gai_msg").and_then(|v| v.as_str());
            Some(json!({
                "ok": true,
                "message": format_serve_bind_error(host, port, addr_in_use, check_cmd, gai_msg),
            }))
        }
        "cli_build_share_surface_argv" => {
            let script = req.get("signal_script").and_then(|v| v.as_str()).unwrap_or("");
            let host = req.get("host").and_then(|v| v.as_str()).unwrap_or("0.0.0.0");
            let port = req.get("port").and_then(|v| v.as_i64()).unwrap_or(8788);
            let host_actor = req.get("host_actor").and_then(|v| v.as_str()).unwrap_or("host");
            let peer_actor = req.get("peer_actor").and_then(|v| v.as_str()).unwrap_or("guest");
            let peer_acl = req.get("peer_acl").and_then(|v| v.as_str()).unwrap_or("draw");
            let public_url = req.get("public_url").and_then(|v| v.as_str());
            Some(json!({
                "ok": true,
                "argv": build_share_surface_argv(script, host, port, host_actor, peer_actor, peer_acl, public_url),
            }))
        }
        "cli_build_share_bridge_argv" => {
            let Some(py_exe) = req
                .get("py_exe")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
            else {
                return Some(json!({
                    "ok": false,
                    "error": "missing required py_exe (no default python3 fallback)",
                }));
            };
            let bridge_script = req.get("bridge_script").and_then(|v| v.as_str()).unwrap_or("");
            let boot = req.get("boot").unwrap_or(&Value::Null);
            let socket_path = req.get("socket").and_then(|v| v.as_str());
            match build_share_bridge_argv(py_exe, bridge_script, boot, socket_path) {
                Ok(argv) => Some(json!({ "ok": true, "argv": argv })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "cli_format_voice_start_error" => Some(format_voice_start_error(req)),
        "cli_ping_specs" => Some(json!({ "ok": true, "specs": ping_specs(req) })),
        "cli_format_ping_result" => Some(format_ping_result(req)),
        "cli_parse_app_selection" => Some(parse_app_selection(req)),
        "cli_format_windows_perms" => Some(json!({ "ok": true, "rows": format_windows_perms(req) })),
        "cli_format_macos_perms" => Some(json!({ "ok": true, "rows": format_macos_perms(req) })),
        "cli_assemble_doctor_fixes" => Some(assemble_doctor_fixes(req)),
        "cli_format_notes_action" => Some(format_notes_action(req)),
        "cli_format_notes_json" => Some(format_notes_json(req)),
        "cli_format_voice_run_error" => Some(format_voice_run_error(req)),
        "cli_extract_boot_json" => Some(extract_boot_json(req)),
        "cli_format_capture_banner" => Some(json!({ "ok": true, "line": format_capture_banner(req) })),
        "cli_render_doctor_report" => Some(json!({ "ok": true, "lines": render_doctor_report(req) })),
        "cli_notes_config_error_json" => Some(format_notes_config_error_json(req)),
        "cli_check_live_confirm" => Some(check_live_confirm(req)),
        "cli_format_serve_startup" => Some(json!({ "ok": true, "lines": format_serve_startup(req) })),
        "cli_read_step_log_reader_words" => {
            let path = req.get("path").and_then(|v| v.as_str()).unwrap_or("");
            match read_step_log_reader_words(path) {
                Ok(words) => Some(json!({ "ok": true, "words": words })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "cli_parse_cursor_pins" => {
            let specs: Vec<String> = req
                .get("specs")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            match parse_cursor_pins(&specs) {
                Ok(pins) => Some(json!({ "ok": true, "pins": pins })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "cli_extract_config_overrides" => Some(extract_config_overrides(req)),
        _ => None,
    }
}

// ------------------------------------------------------------------ Wave 6 CLI Helpers

pub fn parse_key_envs(pairs: &[String]) -> Result<Vec<(String, String)>, String> {
    let mut out = Vec::with_capacity(pairs.len());
    for pair in pairs {
        match pair.split_once('=') {
            Some((vendor, env)) if !env.is_empty() => {
                out.push((vendor.trim().to_lowercase(), env.trim().to_string()));
            }
            _ => {
                let escaped = pair.replace('\'', "\\'");
                return Err(format!("--key-env expects VENDOR=ENV_NAME, got '{escaped}'"));
            }
        }
    }
    Ok(out)
}

pub fn format_doctor_provider_keys(rows: &[Value]) -> Vec<Value> {
    let mut out = Vec::with_capacity(rows.len());
    for row in rows {
        let vendor = row.get("vendor").and_then(|v| v.as_str()).unwrap_or("");
        let src = row.get("source").and_then(|v| v.as_str()).filter(|s| !s.is_empty());
        let envs: Vec<&str> = row
            .get("key_envs")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
            .unwrap_or_default();
        let status = if let Some(s) = src {
            format!("found in ${s}")
        } else {
            format!("missing ({})", envs.join(" | "))
        };
        out.push(json!({
            "first": format!("  {vendor:<18} "),
            "status": status,
        }));
    }
    out
}

pub fn format_speech_model_status(
    python_supported: bool,
    runtime: bool,
    models: &[Value],
    unsupported: &str,
) -> Value {
    if !python_supported {
        return json!({
            "ok": true,
            "stdout_lines": ["unavailable"],
            "stderr_lines": [unsupported],
        });
    }
    let mut stdout_lines = Vec::new();
    if !runtime {
        stdout_lines.push("needs-runtime".to_string());
    }
    for m in models {
        let spec = m.get("spec").and_then(|v| v.as_str()).unwrap_or("");
        let installed = m.get("installed").and_then(|v| v.as_bool()).unwrap_or(false);
        let state = if runtime && installed { "ready" } else { "missing" };
        stdout_lines.push(format!("{spec} {state}"));
    }
    json!({
        "ok": true,
        "stdout_lines": stdout_lines,
        "stderr_lines": [],
    })
}

pub fn validate_serve_port(port: i64) -> Value {
    if (0..=65535).contains(&port) {
        json!({ "ok": true, "valid": true, "error": Value::Null })
    } else {
        json!({
            "ok": true,
            "valid": false,
            "error": format!("error: port must be 0-65535, got {port}"),
        })
    }
}

pub fn format_serve_bind_error(
    host: &str,
    port: i64,
    addr_in_use: bool,
    check_cmd: &str,
    gai_msg: Option<&str>,
) -> Value {
    if addr_in_use {
        return Value::String(format!(
            "error: port {port} is already in use. Another brain may be running (check with: {check_cmd}), or pass --port."
        ));
    }
    if let Some(msg) = gai_msg {
        return Value::String(format!("error: cannot listen on {host}:{port}: {msg}"));
    }
    Value::Null
}

pub fn build_share_surface_argv(
    signal_script: &str,
    host: &str,
    port: i64,
    host_actor: &str,
    peer_actor: &str,
    peer_acl: &str,
    public_url: Option<&str>,
) -> Vec<String> {
    let mut argv = vec![
        "node".to_string(),
        signal_script.to_string(),
        "--host".to_string(),
        host.to_string(),
        "--port".to_string(),
        port.to_string(),
        "--create-room".to_string(),
        "--host-actor".to_string(),
        host_actor.to_string(),
        "--peer-actor".to_string(),
        peer_actor.to_string(),
        "--peer-acl".to_string(),
        peer_acl.to_string(),
    ];
    if let Some(url) = public_url.filter(|s| !s.is_empty()) {
        argv.push("--public-url".to_string());
        argv.push(url.to_string());
    }
    argv
}

pub fn build_share_bridge_argv(
    py_exe: &str,
    bridge_script: &str,
    boot: &Value,
    socket_path: Option<&str>,
) -> Result<Vec<String>, String> {
    let url = boot
        .get("listening")
        .and_then(|l| l.get("url"))
        .and_then(|v| v.as_str())
        .ok_or_else(|| "missing boot.listening.url".to_string())?;
    let room_id = boot
        .get("room_id")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "missing boot.room_id".to_string())?;
    let host_token = boot
        .get("host_token")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "missing boot.host_token".to_string())?;
    let mut argv = vec![
        py_exe.to_string(),
        "-B".to_string(),
        bridge_script.to_string(),
        "--signal-url".to_string(),
        url.to_string(),
        "--room-id".to_string(),
        room_id.to_string(),
        "--token".to_string(),
        host_token.to_string(),
    ];
    if let Some(sp) = socket_path.filter(|s| !s.is_empty()) {
        argv.push("--socket".to_string());
        argv.push(sp.to_string());
    }
    Ok(argv)
}

pub fn format_voice_start_error(req: &Value) -> Value {
    let kind = req.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    let message = match kind {
        "off" => {
            let provider = req.get("provider").and_then(|v| v.as_str()).unwrap_or("");
            format!(
                "speech-to-text: your model {provider} runs on this computer, so voice is not sent to a hosted service. Pass --stt with a speech model on this computer (parakeet:v3) or the hosted one you want."
            )
        }
        "missing_key" => {
            let stt_name = req.get("stt_name").and_then(|v| v.as_str()).unwrap_or("");
            let vendor = req.get("vendor").and_then(|v| v.as_str()).unwrap_or("");
            let env_hint = req
                .get("env_hint")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| format!("an API key for {vendor}"));
            format!(
                "No key for speech to text {stt_name}, so nothing was recorded. Set {env_hint}, pick another --stt, or run xdive doctor."
            )
        }
        "transcription_failed" => {
            let stt_name = req.get("stt_name").and_then(|v| v.as_str()).unwrap_or("");
            let failures: Vec<String> = req
                .get("failures")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let n = failures.len();
            let mut uniq: Vec<String> = Vec::new();
            for f in &failures {
                if !uniq.contains(f) {
                    uniq.push(f.clone());
                }
            }
            let plural = if n > 1 { "s" } else { "" };
            format!(
                "{stt_name} could not transcribe {n} utterance{plural} ({})",
                uniq.join(", ")
            )
        }
        _ => String::new(),
    };
    json!({ "ok": true, "message": message })
}

// ------------------------------------------------------------------ Wave 7 CLI Helpers

pub fn ping_specs(req: &Value) -> Vec<String> {
    let provider = req.get("provider").and_then(|v| v.as_str()).unwrap_or("");
    let selected_adapter = req.get("selected_adapter").and_then(|v| v.as_str());
    let vendor_adapters = req.get("vendor_adapters").and_then(|v| v.as_object());
    let active_keys: std::collections::HashSet<&str> = req
        .get("active_key_vendors")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
        .unwrap_or_default();
    let defaults = req
        .get("default_ping_models")
        .and_then(|v| v.as_array())
        .map(Vec::as_slice)
        .unwrap_or(&[]);

    let mut out = Vec::new();
    for pair in defaults {
        let Some(arr) = pair.as_array() else { continue };
        if arr.len() < 2 {
            continue;
        }
        let Some(vendor) = arr[0].as_str() else { continue };
        let Some(default_spec) = arr[1].as_str() else { continue };
        if !active_keys.contains(vendor) {
            continue;
        }
        let v_adapter = vendor_adapters
            .and_then(|m| m.get(vendor))
            .and_then(|v| v.as_str());
        if selected_adapter.is_some() && selected_adapter == v_adapter {
            out.push(provider.to_string());
        } else {
            out.push(default_spec.to_string());
        }
    }
    out
}

pub fn format_ping_result(req: &Value) -> Value {
    if let Some(exc_type) = req.get("exc_type").and_then(|v| v.as_str()) {
        let exc_msg: String = req
            .get("exc_msg")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .chars()
            .take(160)
            .collect();
        return json!({
            "ok": true,
            "ping_ok": false,
            "message": format!("FAIL {exc_type}: {exc_msg}"),
        });
    }
    let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("").trim();
    if text.is_empty() {
        return json!({
            "ok": true,
            "ping_ok": false,
            "message": "FAIL no text returned within the 20-token ping limit",
        });
    }
    let first = req.get("first_ms").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let total = req.get("total_ms").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let snippet: String = text.chars().take(20).collect();
    let repr_snippet = format!("'{}'", snippet.replace('\\', "\\\\").replace('\'', "\\'"));
    json!({
        "ok": true,
        "ping_ok": true,
        "message": format!("ok  first token {first:.0} ms, total {total:.0} ms, reply {repr_snippet}"),
    })
}

pub fn parse_app_selection(req: &Value) -> Value {
    let rc = req.get("returncode").and_then(|v| v.as_i64());
    let stdout = req.get("stdout").and_then(|v| v.as_str()).unwrap_or("").trim();
    if rc != Some(0) || stdout.is_empty() {
        return json!({ "ok": true, "name": Value::Null, "account": Value::Null });
    }
    let lower = stdout.to_lowercase();
    let vendor_key = req
        .get("app_providers")
        .and_then(|v| v.as_object())
        .and_then(|m| m.get(&lower))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let account = req
        .get("key_env_for")
        .and_then(|v| v.as_object())
        .and_then(|m| m.get(vendor_key))
        .and_then(|v| v.as_str());
    json!({
        "ok": true,
        "name": stdout,
        "account": account,
    })
}

pub fn format_windows_perms(req: &Value) -> Vec<Value> {
    let elevated = req.get("elevated").and_then(|v| v.as_bool()).unwrap_or(false);
    let mic_state = req.get("mic_state").and_then(|v| v.as_str()).unwrap_or("ok");
    let timeout_s = req.get("timeout_s").and_then(|v| v.as_f64()).unwrap_or(5.0);
    let mut rows = vec![
        json!(["Screen capture", "ok", "capture (no permission prompt on Windows)"]),
        json!([
            "Input injection",
            if elevated { "ok" } else { "limited" },
            if elevated {
                "--live"
            } else {
                "--live (elevated targets need running as administrator)"
            }
        ]),
    ];
    let mic_row = match mic_state {
        "import_error" => json!(["Microphone", "not checked", "--voice needs pip install 'xdive[voice]'"]),
        "portaudio_error" => json!(["Microphone", "unavailable", "--voice could not load PortAudio"]),
        "timeout" => json!([
            "Microphone",
            "unverified",
            format!(
                "--voice: the default input did not answer the 16 kHz mono PCM16 query within {} s (audio driver stuck?)",
                fmt_g(timeout_s)
            )
        ]),
        "unsupported" => json!(["Microphone", "unavailable", "--voice needs a default input supporting 16 kHz mono PCM16"]),
        _ => json!(["Microphone", "ok", "--voice (default input supports 16 kHz mono PCM16)"]),
    };
    rows.push(mic_row);
    rows
}

pub fn format_macos_perms(req: &Value) -> Vec<Value> {
    let mut rows = Vec::new();
    if let Some(qerr) = req.get("quartz_error").and_then(|v| v.as_str()) {
        rows.push(json!(["Quartz", format!("ERROR {qerr}"), ""]));
    } else {
        let screen = req.get("screen_ok").and_then(|v| v.as_bool()).unwrap_or(false);
        let input = req.get("input_ok").and_then(|v| v.as_bool()).unwrap_or(false);
        let post = req.get("post_ok").and_then(|v| v.as_bool()).unwrap_or(false);
        rows.push(json!(["Screen Recording", if screen { "ok" } else { "MISSING" }, "capture"]));
        rows.push(json!(["Input Monitoring", if input { "ok" } else { "MISSING" }, "user-input interrupt, Esc x2"]));
        rows.push(json!(["Post events", if post { "ok" } else { "MISSING" }, "--live injection"]));
    }
    let ax = req.get("ax_ok").and_then(|v| v.as_bool()).unwrap_or(false);
    rows.push(json!(["Accessibility", if ax { "ok" } else { "MISSING" }, "AX inspect, --live injection"]));
    if let Some(merr) = req.get("mic_error_type").and_then(|v| v.as_str()) {
        rows.push(json!(["Microphone", format!("unknown ({merr})"), "--voice"]));
    } else {
        let status_code = req.get("mic_status").and_then(|v| v.as_i64()).unwrap_or(-1);
        let status_name = match status_code {
            0 => "not asked yet".to_string(),
            1 => "restricted".to_string(),
            2 => "DENIED".to_string(),
            3 => "ok".to_string(),
            other => other.to_string(),
        };
        rows.push(json!(["Microphone", status_name, "--voice"]));
    }
    rows
}

pub fn assemble_doctor_fixes(req: &Value) -> Value {
    let mut fixes: Vec<String> = Vec::new();
    for key in ["app_fixes", "base_fixes"] {
        if let Some(arr) = req.get(key).and_then(|v| v.as_array()) {
            for item in arr {
                if let Some(s) = item.as_str() {
                    fixes.push(s.to_string());
                }
            }
        }
    }
    let failed_pings: Vec<&str> = req
        .get("failed_pings")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|v| v.as_str()).collect())
        .unwrap_or_default();
    if !failed_pings.is_empty() {
        fixes.push(format!(
            "Check the ping results above for {}. Verify the model name and access.",
            failed_pings.join(", ")
        ));
    }
    for opt_key in ["point_fix", "voice_fix", "plan_fix"] {
        if let Some(s) = req.get(opt_key).and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            fixes.push(s.to_string());
        }
    }
    json!({ "ok": true, "fixes": fixes })
}

pub fn format_notes_action(req: &Value) -> Value {
    let action = req.get("action").and_then(|v| v.as_str()).unwrap_or("list");
    let mut stdout_lines = Vec::new();
    let mut stderr_lines = Vec::new();
    let mut exit_code = 0i64;
    match action {
        "add" => {
            let app = req.get("app").and_then(|v| v.as_str()).unwrap_or("");
            let count = req.get("count").and_then(|v| v.as_u64()).unwrap_or(0);
            let max_lines = req.get("max_lines").and_then(|v| v.as_u64()).unwrap_or(10);
            stdout_lines.push(format!("{app}: {count} of {max_lines} notes"));
            if let Some(shown) = req.get("shown_hint").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                stderr_lines.push(format!(
                    "note: macOS shows this app as \"{shown}\" here, and notes are matched by that name, so these will not be used. Add them under it: xdive notes add \"{shown}\" \"...\""
                ));
            }
        }
        "remove" => {
            let app_arg = req.get("app_arg").and_then(|v| v.as_str()).unwrap_or("").trim();
            if let Some(removed) = req.get("app").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                stdout_lines.push(format!("removed the notes for {removed}"));
            } else {
                stdout_lines.push(format!("no notes for {app_arg}"));
                exit_code = 1;
            }
        }
        "clear" => {
            stdout_lines.push("removed all app notes".to_string());
        }
        _ => {}
    }
    json!({
        "ok": true,
        "stdout_lines": stdout_lines,
        "stderr_lines": stderr_lines,
        "exit_code": exit_code,
    })
}

fn json_escape_ascii(val: &Value) -> String {
    let raw = serde_json::to_string(val).unwrap_or_else(|_| "{}".to_string());
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        let cp = ch as u32;
        if cp < 0x80 {
            out.push(ch);
        } else if cp <= 0xFFFF {
            use std::fmt::Write;
            let _ = write!(&mut out, "\\u{cp:04x}");
        } else {
            let adj = cp - 0x10000;
            let hi = 0xD800 + (adj >> 10);
            let lo = 0xDC00 + (adj & 0x3FF);
            use std::fmt::Write;
            let _ = write!(&mut out, "\\u{hi:04x}\\u{lo:04x}");
        }
    }
    out
}

pub fn format_notes_json(req: &Value) -> Value {
    let ok_flag = req.get("ok_flag").and_then(|v| v.as_bool()).unwrap_or(true);
    let error = req.get("error").cloned().unwrap_or(Value::Null);
    let app = req.get("app").cloned().unwrap_or(Value::Null);
    let apps = req
        .get("apps")
        .filter(|v| v.is_object())
        .cloned()
        .unwrap_or_else(|| json!({}));
    let enabled = req.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);
    let payload = json!({
        "ok": ok_flag,
        "error": error,
        "app": app,
        "apps": apps,
        "enabled": enabled,
    });
    json!({
        "ok": true,
        "json_line": json_escape_ascii(&payload),
        "exit_code": if ok_flag { 0 } else { 1 },
    })
}

pub fn format_voice_run_error(req: &Value) -> Value {
    let kind = req.get("kind").and_then(|v| v.as_str()).unwrap_or("");
    let exc = req.get("exc").and_then(|v| v.as_str()).unwrap_or("");
    let (message, exit_code) = match kind {
        "transcription_failed" => (
            format!("speech-to-text failed: {exc}; check the speech-to-text service, its key and the network. Nothing to do"),
            3,
        ),
        "voice_decision_failed" => (
            "voice decision failed. Speech was transcribed, but the model could not tell whether you were addressing xdive. Check --decider and try again.".to_string(),
            3,
        ),
        "empty_utterance" => ("no utterance addressed to the agent; nothing to do".to_string(), 1),
        _ => (format!("voice input unavailable: {exc}"), 2),
    };
    json!({
        "ok": true,
        "message": message,
        "exit_code": exit_code,
    })
}

pub fn extract_boot_json(req: &Value) -> Value {
    let lines: Vec<&str> = req
        .get("lines")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|v| v.as_str()).collect())
        .unwrap_or_default();
    let mut depth: i64 = 0;
    let mut joined = String::new();
    for line in &lines {
        joined.push_str(line);
        for b in line.bytes() {
            if b == b'{' {
                depth += 1;
            } else if b == b'}' {
                depth -= 1;
            }
        }
    }
    if depth == 0 && !lines.is_empty() {
        match serde_json::from_str::<Value>(&joined) {
            Ok(boot) => json!({ "ok": true, "complete": true, "boot": boot }),
            Err(e) => json!({ "ok": false, "error": format!("invalid boot json: {e}") }),
        }
    } else {
        json!({ "ok": true, "complete": false, "boot": Value::Null })
    }
}

pub fn format_capture_banner(req: &Value) -> String {
    let backend = req.get("backend_name").and_then(|v| v.as_str()).unwrap_or("");
    let display_id = py_str(req.get("display_id"));
    let w = req.get("width_pt").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let h = req.get("height_pt").and_then(|v| v.as_f64()).unwrap_or(0.0);
    let unit = req.get("unit").and_then(|v| v.as_str()).unwrap_or("pt");
    let scale = req.get("scale").and_then(|v| v.as_f64()).unwrap_or(1.0);
    let max_edge = req.get("max_edge").and_then(|v| v.as_i64()).unwrap_or(0);
    let fps = req.get("fps").and_then(|v| v.as_f64()).unwrap_or(1.0);
    format!(
        "capture: {backend} display {display_id} {w:.0}x{h:.0} {unit} @{}x, <= {max_edge} px, {} fps max, change-gated",
        fmt_g(scale),
        fmt_g(fps),
    )
}

// ------------------------------------------------------------------ Wave 8 CLI & Room Helpers

pub fn render_doctor_report(req: &Value) -> Vec<String> {
    let width = req.get("width").and_then(|v| v.as_u64()).unwrap_or(80) as usize;
    let version = req.get("version").and_then(|v| v.as_str()).unwrap_or("0.0.0");
    let host_app = req
        .get("host_app")
        .and_then(|v| v.as_str())
        .unwrap_or("your terminal app");
    let mut out: Vec<String> = Vec::new();
    let push_rep = |out: &mut Vec<String>, text: &str, first: &str, rest: Option<&str>| {
        out.extend(crate::doctor::report_lines(text, first, rest, width));
    };

    out.push(format!("xdive {version} doctor"));
    out.push(String::new());
    push_rep(
        &mut out,
        &format!("Permissions of {host_app}, the app that runs this terminal (only for xdive run here):"),
        "",
        None,
    );
    if let Some(perms) = req.get("perms").and_then(|v| v.as_array()) {
        let rest_32 = " ".repeat(32);
        for row in perms {
            if let Some(arr) = row.as_array() {
                let name = arr.first().and_then(|v| v.as_str()).unwrap_or("");
                let status = arr.get(1).and_then(|v| v.as_str()).unwrap_or("");
                let why = arr.get(2).and_then(|v| v.as_str()).unwrap_or("");
                let first = format!("  {name:<17} {status:<14} ");
                push_rep(&mut out, why, &first, Some(&rest_32));
            }
        }
    }
    if let Some(app_lines) = req
        .get("app_lines")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
    {
        out.push(String::new());
        for ln in app_lines.iter().filter_map(|v| v.as_str()) {
            let trimmed = ln.trim_start();
            let lead = &ln[..ln.len() - trimmed.len()];
            let rest = format!("{lead}    ");
            push_rep(&mut out, trimmed, lead, Some(&rest));
        }
    }
    if let Some(err) = req
        .get("display_error")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
    {
        out.push(String::new());
        out.push(format!("Displays: error {err}"));
    } else {
        out.push(String::new());
        out.push("Displays:".to_string());
        let displays = req
            .get("displays")
            .and_then(|v| v.as_array())
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let cx = req.get("cursor_x").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let cy = req.get("cursor_y").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let unit = req.get("unit").and_then(|v| v.as_str()).unwrap_or("pt");
        out.extend(format_doctor_displays(displays, cx, cy, unit));
    }
    out.push(String::new());
    push_rep(
        &mut out,
        "Provider keys (env var names only, values never printed):",
        "",
        None,
    );
    let rest_20 = " ".repeat(20);
    if let Some(key_rows) = req.get("key_rows").and_then(|v| v.as_array()) {
        for row in format_doctor_provider_keys(key_rows) {
            let first = row.get("first").and_then(|v| v.as_str()).unwrap_or("");
            let status = row.get("status").and_then(|v| v.as_str()).unwrap_or("");
            push_rep(&mut out, status, first, Some(&rest_20));
        }
    }
    out.push(String::new());
    out.push("Local OpenAI-compatible servers:".to_string());
    if let Some(local) = req.get("local").and_then(|v| v.as_array()) {
        for item in local {
            if let Some(arr) = item.as_array() {
                let vendor = arr.first().and_then(|v| v.as_str()).unwrap_or("");
                let status = arr.get(1).and_then(|v| v.as_str()).unwrap_or("");
                let first = format!("  {vendor:<18} ");
                push_rep(&mut out, status, &first, Some(&rest_20));
            }
        }
    }
    if let Some(data_lines) = req.get("data_lines").and_then(|v| v.as_array()) {
        for ln in data_lines.iter().filter_map(|v| v.as_str()) {
            if ln.starts_with('\n') {
                out.push(String::new());
            }
            if ln.starts_with("  ") {
                push_rep(&mut out, ln.trim(), "  ", Some("    "));
            } else {
                push_rep(&mut out, ln.trim(), "", Some("  "));
            }
        }
    }
    out.push(String::new());
    let provider = req.get("provider").and_then(|v| v.as_str()).unwrap_or("");
    let decider = req.get("decider").and_then(|v| v.as_str()).unwrap_or("");
    let stt = req.get("stt").and_then(|v| v.as_str()).unwrap_or("");
    push_rep(
        &mut out,
        &format!("Configured: provider={provider} decider={decider} stt={stt}"),
        "",
        Some("  "),
    );
    if let Some(sel_lines) = req.get("selected_key_lines").and_then(|v| v.as_array()) {
        for ln in sel_lines.iter().filter_map(|v| v.as_str()) {
            push_rep(&mut out, ln, "", Some("  "));
        }
    }
    let brain_up = req.get("brain_up").and_then(|v| v.as_bool()).unwrap_or(false);
    let brain_hint = req
        .get("brain_start_hint")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let brain_line = if brain_up {
        "Brain on 127.0.0.1:8765: running".to_string()
    } else {
        format!("Brain on 127.0.0.1:8765: not running ({brain_hint})")
    };
    push_rep(&mut out, &brain_line, "", Some("  "));

    if req.get("ping_enabled").and_then(|v| v.as_bool()).unwrap_or(false) {
        out.push(String::new());
        out.push("Ping (tiny text requests, provider charges may apply):".to_string());
        if let Some(pings) = req.get("ping_results").and_then(|v| v.as_array()) {
            for p in pings {
                let spec = p.get("spec").and_then(|v| v.as_str()).unwrap_or("");
                let msg = p.get("message").and_then(|v| v.as_str()).unwrap_or("");
                out.push(format!("  {spec:<40} {msg}"));
            }
        }
    }
    let point_line = req.get("point_line").and_then(|v| v.as_str()).unwrap_or("");
    let voice_line = req.get("voice_line").and_then(|v| v.as_str()).unwrap_or("");
    let plan_line = req.get("plan_line").and_then(|v| v.as_str()).unwrap_or("");
    push_rep(&mut out, &format!("Pointer lane: {point_line}"), "", Some("  "));
    push_rep(
        &mut out,
        &format!("Voice (speech-to-text): {voice_line}"),
        "",
        Some("  "),
    );
    push_rep(&mut out, &format!("ChatGPT plan: {plan_line}"), "", Some("  "));
    push_rep(
        &mut out,
        "Agent CLIs signed in on this Mac (their own status command only):",
        "",
        None,
    );
    if let Some(acct_lines) = req.get("agent_account_lines").and_then(|v| v.as_array()) {
        for ln in acct_lines.iter().filter_map(|v| v.as_str()) {
            push_rep(&mut out, ln, "  ", Some("    "));
        }
    }
    if req.get("has_app").and_then(|v| v.as_bool()).unwrap_or(false) {
        if let Some(tfixes) = req.get("terminal_perm_fixes").and_then(|v| v.as_array()) {
            for fix in tfixes.iter().filter_map(|v| v.as_str()) {
                out.push(String::new());
                out.push(format!(
                    "Note (only for xdive run in this terminal, xdive.app does not need it): {fix}"
                ));
            }
        }
    }
    if let Some(notes) = req.get("doctor_notes").and_then(|v| v.as_array()) {
        for note in notes.iter().filter_map(|v| v.as_str()) {
            out.push(String::new());
            push_rep(&mut out, &format!("Note: {note}"), "", Some("  "));
        }
    }
    let fixes: Vec<&str> = req
        .get("fixes")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|v| v.as_str()).collect())
        .unwrap_or_default();
    if fixes.is_empty() {
        out.push(String::new());
        out.push(
            req.get("all_good_line")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
        );
    } else {
        out.push(String::new());
        out.push(format!("To fix ({}):", fixes.len()));
        for (idx, fix) in fixes.iter().enumerate() {
            let first = format!("  {}. ", idx + 1);
            push_rep(&mut out, fix, &first, None);
        }
    }
    out
}

pub fn format_notes_config_error_json(req: &Value) -> Value {
    let exc = req.get("exc").and_then(|v| v.as_str()).unwrap_or("");
    let message = format!(
        "The brain's config file has an error, so notes cannot be read or changed until it is fixed: {exc}"
    );
    let payload = json!({
        "ok": false,
        "error": message,
        "app": Value::Null,
        "apps": {},
        "enabled": true,
    });
    json!({
        "ok": true,
        "json_line": json_escape_ascii(&payload),
        "exit_code": 2,
    })
}

pub fn check_live_confirm(req: &Value) -> Value {
    let kind = req.get("kind").and_then(|v| v.as_str()).unwrap_or("answer");
    match kind {
        "eof" => json!({
            "ok": true,
            "approved": false,
            "message": "aborted: no terminal to type the confirmation in; use --yes-live to skip it",
            "exit_code": 2,
        }),
        "flush_error" => {
            let exc = req.get("exc").and_then(|v| v.as_str()).unwrap_or("");
            json!({
                "ok": true,
                "approved": false,
                "message": format!("aborted: could not clear the keys typed before the prompt ({exc})"),
                "exit_code": 2,
            })
        }
        _ => {
            let answer = req.get("answer").and_then(|v| v.as_str()).unwrap_or("").trim();
            if answer == "live" {
                json!({ "ok": true, "approved": true, "message": Value::Null, "exit_code": 0 })
            } else {
                json!({ "ok": true, "approved": false, "message": "aborted", "exit_code": 2 })
            }
        }
    }
}

pub fn format_serve_startup(req: &Value) -> Vec<String> {
    let mut lines = Vec::new();
    if let Some(interp) = req.get("interpreter_line").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        lines.push(interp.to_string());
    }
    if let Some(pnote) = req.get("provider_note").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        lines.push(format!("note: {pnote}"));
    }
    if let Some(notes) = req.get("serve_notes").and_then(|v| v.as_array()) {
        for n in notes.iter().filter_map(|v| v.as_str()) {
            lines.push(format!("note: {n}"));
        }
    }
    if let Some(why) = req
        .get("local_speech_problem")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
    {
        lines.push(format!("note: push to talk will not work yet. {why}"));
    }
    if let (Some(ptr), Some(ptr_url)) = (
        req.get("pointer").and_then(|v| v.as_str()).filter(|s| !s.is_empty()),
        req.get("pointer_url").and_then(|v| v.as_str()).filter(|s| !s.is_empty()),
    ) {
        lines.push(format!(
            "pointer lane: {ptr} at {ptr_url} (used only by clients with a target app)"
        ));
    }
    if let (Some(host), Some(port), Some(provider), Some(decider)) = (
        req.get("host").and_then(|v| v.as_str()),
        req.get("port").and_then(|v| v.as_i64()),
        req.get("provider").and_then(|v| v.as_str()),
        req.get("decider").and_then(|v| v.as_str()),
    ) {
        lines.push(format!(
            "brain listening on ws://{host}:{port}/v1/session (provider={provider} decider={decider})"
        ));
    }
    lines
}

pub fn read_step_log_reader_words(path: &str) -> Result<Vec<String>, String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("could not read {path}: {e}"))?;
    let parsed: Value = serde_json::from_str(&raw).map_err(|e| format!("invalid JSON in {path}: {e}"))?;
    let arr = parsed
        .get("held_value_reader")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
        .ok_or_else(|| format!("{path} names no held_value_reader"))?;
    Ok(arr
        .iter()
        .map(|w| match w {
            Value::String(s) => s.clone(),
            other => other.to_string(),
        })
        .collect())
}

pub fn parse_cursor_pins(specs: &[String]) -> Result<Vec<Value>, String> {
    let mut pins = Vec::with_capacity(specs.len());
    for spec in specs {
        let (name, xy) = spec
            .split_once('@')
            .ok_or_else(|| format!("invalid pin {spec:?}: expected NAME@X,Y"))?;
        let (xs, ys) = xy
            .split_once(',')
            .ok_or_else(|| format!("invalid pin {spec:?}: expected NAME@X,Y"))?;
        let x: f64 = xs
            .trim()
            .parse()
            .map_err(|_| format!("invalid x coordinate in {spec:?}"))?;
        let y: f64 = ys
            .trim()
            .parse()
            .map_err(|_| format!("invalid y coordinate in {spec:?}"))?;
        pins.push(json!([name, x, y]));
    }
    Ok(pins)
}

pub fn extract_config_overrides(req: &Value) -> Value {
    let args = req.get("args").and_then(|v| v.as_object());
    let mut overrides = serde_json::Map::new();
    for key in [
        "provider",
        "decider",
        "max_turns",
        "fps",
        "display",
        "stt",
        "stt_language",
        "answer_routes",
        "runs_dir",
        "pointer",
    ] {
        let val = args.and_then(|m| m.get(key)).cloned().unwrap_or(Value::Null);
        overrides.insert(key.to_string(), val);
    }
    let mut extra = serde_json::Map::new();
    if let Some(ap) = args
        .and_then(|m| m.get("app_provider"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
    {
        extra.insert("app_provider".to_string(), Value::String(ap.to_string()));
    }
    json!({
        "ok": true,
        "overrides": Value::Object(overrides),
        "extra": Value::Object(extra),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replay_handles_bom_partial_tail_and_non_regular_files() {
        let dir = std::env::temp_dir().join(format!(
            "xdive-replay-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        // BOM + valid CRLF + truncated UTF-8 tail
        let p = dir.join("partial.jsonl");
        let mut raw = vec![0xEF, 0xBB, 0xBF];
        raw.extend_from_slice(b"\r\n{\"type\":\"session\",\"provider\":\"fake:demo\"}\r\n{\"type\":\"\xe2\x82");
        fs::write(&p, &raw).unwrap();

        let res = replay_file(p.to_str().unwrap());
        assert_eq!(res["exit_code"], 1);
        let out = res["stdout_lines"].as_array().unwrap();
        assert!(out.iter().any(|l| l.as_str().unwrap().contains("provider=fake:demo")));
        let err = res["stderr_lines"].as_array().unwrap();
        assert!(err[0].as_str().unwrap().contains("line 3: invalid UTF-8"));
        assert!(err[0].as_str().unwrap().contains("showing complete records only"));

        // Non-regular file refused
        let dev = replay_file("/dev/zero");
        assert_eq!(dev["exit_code"], 1);
        assert!(dev["stderr_lines"][0]
            .as_str()
            .unwrap()
            .contains("not a regular file"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn bench_and_run_result_formatting_match_cli_contract() {
        let line = format_bench("quartz", 1280, 800, 75, &[12.0, 10.0, 14.0], &[3.0, 2.0, 4.0], &[40960, 30720, 51200]);
        assert_eq!(
            line,
            "capture quartz: 1280x800, grab median 12.0 ms, jpeg q75 median 3.0 ms, 40 KB"
        );

        let res = format_run_result(&json!({
            "status": "unverified",
            "turns": 2,
            "commands": 3,
            "summary": "opened settings",
            "error": "dry-run",
            "live": false,
            "grabs": 10,
            "kept": 4,
            "grab_ms": 5,
            "encode_ms": 2,
            "errors": 0,
        }));
        assert_eq!(res["exit_code"], 0);
        assert_eq!(
            res["result_lines"][0],
            "result: unverified after 2 turn(s), 3 command(s); model claimed: opened settings"
        );
    }

    #[test]
    fn wave7_cli_helpers_match_python_contract() {
        let specs = ping_specs(&json!({
            "provider": "gemini-live:gemini-2.5",
            "selected_adapter": "gemini",
            "vendor_adapters": {"gemini": "gemini", "openai": "openai"},
            "default_ping_models": [["gemini", "gemini:flash"], ["openai", "openai:gpt-5"]],
            "active_key_vendors": ["gemini", "openai"],
        }));
        assert_eq!(specs, vec!["gemini-live:gemini-2.5", "openai:gpt-5"]);

        let nj = format_notes_json(&json!({
            "ok_flag": true,
            "error": null,
            "app": "Mail",
            "apps": {"Mail": ["Café"]},
            "enabled": true,
        }));
        assert_eq!(nj["exit_code"], 0);
        assert!(nj["json_line"].as_str().unwrap().contains("\\u00e9"));

        let boot = extract_boot_json(&json!({ "lines": ["{\n", "  \"room_id\": \"r1\"\n", "}\n"] }));
        assert_eq!(boot["complete"], true);
        assert_eq!(boot["boot"]["room_id"], "r1");
    }

    #[test]
    fn wave8_cli_doctor_serve_and_room_helpers_match_contract() {
        let lines = render_doctor_report(&json!({
            "version": "0.3.0",
            "host_app": "Terminal",
            "perms": [["Screen Recording", "ok", "capture"]],
            "app_lines": [],
            "displays": [{"display_id": 1, "is_main": true, "x": 0, "y": 0, "width_pt": 1440, "height_pt": 900, "scale": 2.0}],
            "cursor_x": 100.0,
            "cursor_y": 200.0,
            "unit": "pt",
            "key_rows": [{"vendor": "openai", "source": "OPENAI_API_KEY", "key_envs": ["OPENAI_API_KEY"]}],
            "local": [["ollama", "not running (http://127.0.0.1:11434)"]],
            "data_lines": ["\nData folder: ~/.xdive"],
            "provider": "openai:gpt-5",
            "decider": "local",
            "stt": "parakeet:v3",
            "selected_key_lines": [],
            "brain_up": true,
            "brain_start_hint": "open xdive.app",
            "ping_enabled": false,
            "point_line": "off",
            "voice_line": "ready",
            "plan_line": "not installed",
            "agent_account_lines": ["codex: signed in"],
            "has_app": false,
            "terminal_perm_fixes": [],
            "doctor_notes": [],
            "fixes": [],
            "all_good_line": "All good!",
            "width": 80,
        }));
        assert_eq!(lines[0], "xdive 0.3.0 doctor");
        assert!(lines.iter().any(|l| l.contains("Brain on 127.0.0.1:8765: running")));
        assert_eq!(lines.last().unwrap(), "All good!");

        let c_ok = check_live_confirm(&json!({"kind": "answer", "answer": "  live  "}));
        assert_eq!(c_ok["approved"], true);
        let c_no = check_live_confirm(&json!({"kind": "answer", "answer": "no"}));
        assert_eq!(c_no["approved"], false);
        assert_eq!(c_no["message"], "aborted");

        let pins = parse_cursor_pins(&["Claude@100,200.5".to_string()]).unwrap();
        assert_eq!(pins, vec![json!(["Claude", 100.0, 200.5])]);
    }
}
