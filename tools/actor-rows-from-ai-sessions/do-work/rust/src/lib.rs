//! Native Rust `actor-discovery` for `tools/actor-rows-from-ai-sessions`.
//!
//! Sub-5ms filesystem + JSONL transcript scanner for Antigravity parent/subagent discovery
//! (including SIMD-prefiltered 1 MiB parent `invoke_subagent` tail scan), status inference,
//! and service/helper process filtering matching `local_actors.py`.

pub mod doing;
pub mod record;
mod store;

use memchr::memmem;
use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

const SUBAGENT_MARKERS: &[&str] = &[
    "you are running as a subagent",
    "invoked by a caller agent",
    "sender=",
    "[message] timestamp=",
];

const IGNORED_EXECUTABLES: &[&str] = &[
    "ps", "grep", "egrep", "fgrep", "rg", "pgrep", "pkill", "kill", "killall",
    "lsof", "awk", "sed", "tail", "head", "cat", "less", "vim", "nvim", "nano", "pytest",
];

const SERVICE_SUBCOMMANDS: &[&str] = &[
    "acp", "mcp", "mcp-server", "app-server", "serve", "server", "daemon",
    "lsp", "language-server", "proxy", "relay",
];

fn sender_id_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\bsender=([0-9a-fA-F-]{8,64})\b").unwrap())
}

fn created_subagent_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        RegexBuilder::new(r"Created the following subagent:\s*(\{.*?\})")
            .dot_matches_new_line(true)
            .build()
            .unwrap()
    })
}

fn role_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        RegexBuilder::new(r"(?:^|[\n.;])\s*(?:role|agent)\s*[:=]\s*([^\n.;]{2,64})")
            .case_insensitive(true)
            .build()
            .unwrap()
    })
}

fn task_bold_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        RegexBuilder::new(r"implementing\s+\*\*([^*\n]{2,80})\*\*")
            .case_insensitive(true)
            .build()
            .unwrap()
    })
}

fn alnum_tokens_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[a-z0-9]+").unwrap())
}

fn provider_alias(token: &str) -> Option<&'static str> {
    match token {
        "antigravity" | "agy" => Some("antigravity"),
        "claude" | "claude-code" | "claude code" | "anthropic" => Some("claude"),
        "codex" => Some("codex"),
        "openai" | "chatgpt" | "gpt" => Some("openai"),
        "t3" | "t3-code" | "t3 code" | "t3code" => Some("t3-code"),
        "opencode" | "open-code" => Some("opencode"),
        "hermes" => Some("hermes"),
        "pi" | "pi-agent" => Some("pi"),
        "cursor" | "cursor-agent" => Some("cursor"),
        "gemini" | "google" => Some("gemini"),
        "aider" => Some("aider"),
        "goose" => Some("goose"),
        "devin" | "devin-desktop" | "devin desktop" | "windsurf" => Some("windsurf"),
        "zed" => Some("zed"),
        "ollama" => Some("ollama"),
        "mlx" => Some("mlx"),
        "openrouter" => Some("openrouter"),
        "deepseek" => Some("deepseek"),
        "groq" => Some("groq"),
        _ => None,
    }
}

pub fn normalize_provider(raw: Option<&str>, default: &str) -> String {
    let Some(s) = raw else {
        return default.to_string();
    };
    let cleaned = s.trim().to_lowercase();
    if cleaned.is_empty() {
        return default.to_string();
    }
    if let Some(mapped) = provider_alias(&cleaned) {
        return mapped.to_string();
    }
    for m in alnum_tokens_re().find_iter(&cleaned) {
        if let Some(mapped) = provider_alias(m.as_str()) {
            return mapped.to_string();
        }
    }
    default.to_string()
}

fn collapse_ws(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn slice_chars(s: &str, max_chars: usize) -> &str {
    match s.char_indices().nth(max_chars) {
        Some((idx, _)) => &s[..idx],
        None => s,
    }
}

fn unquote_arg(raw: Option<&Value>) -> String {
    let Some(Value::String(s)) = raw else {
        return String::new();
    };
    let mut text = s.trim().to_string();
    if text.len() >= 2 && text.starts_with('"') && text.ends_with('"') {
        match serde_json::from_str::<Value>(&text) {
            Ok(Value::String(decoded)) => text = decoded.trim().to_string(),
            _ => text = text[1..text.len() - 1].trim().to_string(),
        }
    }
    collapse_ws(&text)
}

fn file_mtime_secs(path: &Path) -> Option<f64> {
    let meta = fs::metadata(path).ok()?;
    let modified = meta.modified().ok()?;
    let dur = modified.duration_since(UNIX_EPOCH).ok()?;
    Some(dur.as_secs_f64())
}

fn now_wall_secs() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

// ------------------------------------------------------------------ JSONL Head/Tail & Sidecar

fn read_jsonl_head(path: &Path, max_lines: usize) -> Vec<Map<String, Value>> {
    let Ok(file) = File::open(path) else {
        return Vec::new();
    };
    let mut reader = BufReader::new(file);
    let mut rows = Vec::with_capacity(max_lines);
    let mut buf = Vec::new();
    for _ in 0..max_lines {
        buf.clear();
        match reader.read_until(b'\n', &mut buf) {
            Ok(0) | Err(_) => break,
            Ok(_) => {
                let text = String::from_utf8_lossy(&buf);
                if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&text) {
                    rows.push(map);
                }
            }
        }
    }
    rows
}

fn read_jsonl_tail(path: &Path, max_bytes: usize) -> Vec<Map<String, Value>> {
    let Ok(mut file) = File::open(path) else {
        return Vec::new();
    };
    let Ok(meta) = file.metadata() else {
        return Vec::new();
    };
    let size = meta.len() as usize;
    let start = size.saturating_sub(max_bytes);
    if start > 0 && file.seek(SeekFrom::Start(start as u64)).is_err() {
        return Vec::new();
    }
    let mut bytes = Vec::with_capacity(size - start);
    if file.read_to_end(&mut bytes).is_err() {
        return Vec::new();
    }
    let text = String::from_utf8_lossy(&bytes);
    let mut lines = text.lines();
    if size > max_bytes {
        let _ = lines.next();
    }
    let mut rows = Vec::new();
    for raw in lines {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(trimmed) {
            rows.push(map);
        }
    }
    rows
}

fn load_sidecar_meta(conv_dir: &Path) -> Map<String, Value> {
    for filename in ["metadata.json", "session.json", "actor.json"] {
        let candidate = conv_dir.join(filename);
        if candidate.is_file() {
            if let Ok(raw) = fs::read_to_string(&candidate) {
                if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&raw) {
                    return map;
                }
            }
        }
    }
    Map::new()
}

// ------------------------------------------------------------------ 1 MiB Parent Subagent Map

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ParentSubagentInfo {
    pub parent_id: String,
    pub role: String,
    pub cwd: Option<String>,
}

/// Fast 1 MiB tail scan pairing parent `invoke_subagent` calls (Role) with subsequent
/// `Created the following subagent:` results. Uses SIMD `memchr::memmem` to skip lines
/// that contain neither marker without JSON-parsing them (100% semantically equivalent).
pub fn extract_parent_subagent_map(
    parent_conv_id: &str,
    transcript: &Path,
    max_bytes: usize,
) -> HashMap<String, ParentSubagentInfo> {
    let Ok(mut file) = File::open(transcript) else {
        return HashMap::new();
    };
    let Ok(meta) = file.metadata() else {
        return HashMap::new();
    };
    let size = meta.len() as usize;
    let start = size.saturating_sub(max_bytes);
    if start > 0 && file.seek(SeekFrom::Start(start as u64)).is_err() {
        return HashMap::new();
    }
    let mut bytes = Vec::with_capacity(size - start);
    if file.read_to_end(&mut bytes).is_err() {
        return HashMap::new();
    }

    let invoke_finder = memmem::Finder::new(b"invoke_subagent");
    let created_finder = memmem::Finder::new(b"Created the following subagent:");

    let mut pending_roles: Vec<String> = Vec::new();
    let mut mapping: HashMap<String, ParentSubagentInfo> = HashMap::new();

    let mut slice: &[u8] = &bytes;
    if size > max_bytes {
        if let Some(nl) = memchr::memchr(b'\n', slice) {
            slice = &slice[nl + 1..];
        } else {
            return mapping;
        }
    }

    for line_bytes in slice.split(|&b| b == b'\n') {
        if line_bytes.is_empty() {
            continue;
        }
        let has_invoke = invoke_finder.find(line_bytes).is_some();
        let has_created = created_finder.find(line_bytes).is_some();
        if !has_invoke && !has_created {
            continue;
        }
        let line_str = String::from_utf8_lossy(line_bytes);
        let Ok(Value::Object(row)) = serde_json::from_str::<Value>(line_str.trim()) else {
            continue;
        };
        let rtype = row
            .get("type")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_uppercase();
        if rtype == "PLANNER_RESPONSE" {
            if let Some(Value::Array(tool_calls)) = row.get("tool_calls") {
                for tc in tool_calls {
                    if let Some(tc_obj) = tc.as_object() {
                        if tc_obj.get("name").and_then(|v| v.as_str()) == Some("invoke_subagent") {
                            let role = tc_obj
                                .get("args")
                                .and_then(|v| v.as_object())
                                .map(|args| unquote_arg(args.get("Role")))
                                .unwrap_or_default();
                            pending_roles.push(role);
                        }
                    }
                }
            }
        } else if rtype == "GENERIC" || rtype == "TOOL_RESULT" {
            let Some(Value::String(content)) = row.get("content") else {
                continue;
            };
            if !content.contains("Created the following subagent:") {
                continue;
            }
            let Some(caps) = created_subagent_re().captures(content) else {
                continue;
            };
            let Ok(Value::Object(payload)) = serde_json::from_str::<Value>(&caps[1]) else {
                continue;
            };
            let child_id = payload
                .get("conversationId")
                .and_then(|v| v.as_str())
                .map(|s| s.trim().to_string())
                .unwrap_or_default();
            if child_id.is_empty() {
                continue;
            }
            let role = if pending_roles.is_empty() {
                String::new()
            } else {
                pending_roles.remove(0)
            };
            let mut cwd: Option<String> = None;
            if let Some(Value::Array(uris)) = payload.get("workspaceUris") {
                if let Some(Value::String(first_uri)) = uris.first() {
                    let trimmed = first_uri.trim();
                    if let Some(rest) = trimmed.strip_prefix("file://") {
                        cwd = Some(rest.to_string());
                    }
                }
            }
            mapping.insert(
                child_id,
                ParentSubagentInfo {
                    parent_id: parent_conv_id.to_string(),
                    role,
                    cwd,
                },
            );
        }
    }

    mapping
}

// ------------------------------------------------------------------ Filesystem Iteration

fn iter_antigravity_conversations(roots: &[PathBuf]) -> Vec<(String, PathBuf, PathBuf)> {
    let mut found = Vec::new();
    let mut seen_dirs: HashSet<PathBuf> = HashSet::new();

    let mut try_add = |conv_dir: PathBuf, transcript: PathBuf| {
        if !transcript.is_file() {
            return;
        }
        if !seen_dirs.insert(conv_dir.clone()) {
            return;
        }
        if let Some(name) = conv_dir.file_name().and_then(|n| n.to_str()) {
            found.push((name.to_string(), conv_dir, transcript));
        }
    };

    for raw_root in roots {
        if !raw_root.is_dir() {
            continue;
        }
        let root = fs::canonicalize(raw_root).unwrap_or_else(|_| raw_root.clone());
        let Ok(entries) = fs::read_dir(&root) else {
            continue;
        };
        let mut level1: Vec<PathBuf> = entries
            .filter_map(|e| e.ok().map(|ent| ent.path()))
            .filter(|p| p.is_dir())
            .collect();
        level1.sort();

        // Pattern 1: */antigravity-acp/brain/*/.system_generated/logs/transcript.jsonl
        for acct in &level1 {
            let brain = acct.join("antigravity-acp").join("brain");
            if brain.is_dir() {
                if let Ok(convs) = fs::read_dir(&brain) {
                    for entry in convs.flatten() {
                        let cdir = entry.path();
                        if cdir.is_dir() {
                            let tr = cdir.join(".system_generated").join("logs").join("transcript.jsonl");
                            try_add(cdir, tr);
                        }
                    }
                }
            }
        }
        // Pattern 2: brain/*/.system_generated/logs/transcript.jsonl
        let direct_brain = root.join("brain");
        if direct_brain.is_dir() {
            if let Ok(convs) = fs::read_dir(&direct_brain) {
                for entry in convs.flatten() {
                    let cdir = entry.path();
                    if cdir.is_dir() {
                        let tr = cdir.join(".system_generated").join("logs").join("transcript.jsonl");
                        try_add(cdir, tr);
                    }
                }
            }
        }
        // Pattern 3: */.system_generated/logs/transcript.jsonl
        for cdir in &level1 {
            let tr = cdir.join(".system_generated").join("logs").join("transcript.jsonl");
            try_add(cdir.clone(), tr);
        }
        // Pattern 4: */transcript.jsonl
        for cdir in &level1 {
            let tr = cdir.join("transcript.jsonl");
            try_add(cdir.clone(), tr);
        }
    }

    found
}

// ------------------------------------------------------------------ Identity & Status Inference

fn meta_str<'a>(meta: &'a Map<String, Value>, key: &str) -> Option<&'a str> {
    meta.get(key)
        .and_then(|v| v.as_str())
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
}

fn infer_agy_identity(
    meta: &Map<String, Value>,
    head: &[Map<String, Value>],
    tail: &[Map<String, Value>],
    parent_info: Option<&ParentSubagentInfo>,
) -> (Option<String>, bool, Option<String>, bool, Option<String>) {
    // 1. Ephemeral detection
    let ephemeral = if let Some(Value::Bool(b)) = meta.get("ephemeral") {
        *b
    } else if meta.get("subagent") == Some(&Value::Bool(true))
        || meta_str(meta, "parent_id").is_some()
        || meta_str(meta, "kind")
            .map(|k| k.eq_ignore_ascii_case("subagent"))
            .unwrap_or(false)
        || parent_info
            .map(|pi| !pi.parent_id.is_empty())
            .unwrap_or(false)
    {
        true
    } else {
        let head_blob = head
            .iter()
            .take(3)
            .filter_map(|r| r.get("content").and_then(|v| v.as_str()))
            .collect::<Vec<_>>()
            .join(" ")
            .to_lowercase();
        SUBAGENT_MARKERS.iter().any(|m| head_blob.contains(m))
    };

    // 2. Name / role
    let explicit_raw = meta_str(meta, "role")
        .or_else(|| meta_str(meta, "name"))
        .or_else(|| meta_str(meta, "title"));
    let mut name: Option<String> = explicit_raw.map(|s| s.to_string());
    let mut explicit_name = name.is_some();
    let mut working_on: Option<String> = meta_str(meta, "working_on")
        .or_else(|| meta_str(meta, "task"))
        .map(|s| s.to_string());
    let parent_role: Option<String> = parent_info
        .map(|pi| pi.role.trim().to_string())
        .filter(|s| !s.is_empty());

    let mut first_content = "";
    for row in head.iter().take(3) {
        if let Some(Value::String(c)) = row.get("content") {
            if !c.trim().is_empty() {
                first_content = c.as_str();
                break;
            }
        }
    }

    if name.is_none() && !first_content.is_empty() {
        if let Some(caps) = task_bold_re().captures(first_content) {
            let task_label = collapse_ws(&caps[1]);
            let short_title = if let Some((left, _)) = task_label.split_once(':') {
                left.trim().to_string()
            } else {
                slice_chars(&task_label, 36).to_string()
            };
            name = Some(if short_title.is_empty() {
                slice_chars(&task_label, 36).to_string()
            } else {
                short_title
            });
            explicit_name = true;
            if working_on.is_none() {
                working_on = Some(slice_chars(&task_label, 96).to_string());
            }
        } else if let Some(caps) = role_re().captures(first_content) {
            let role_lbl = collapse_ws(&caps[1]);
            name = Some(slice_chars(&role_lbl, 48).to_string());
            explicit_name = true;
        }
    }

    // 3. Working-on summary from tail
    if working_on.is_none() {
        for row in tail.iter().rev() {
            if let Some(Value::Array(tool_calls)) = row.get("tool_calls") {
                if let Some(Value::Object(last_tc)) = tool_calls.last() {
                    if let Some(Value::Object(args)) = last_tc.get("args") {
                        let summary = unquote_arg(args.get("toolSummary"));
                        if !summary.is_empty() {
                            working_on = Some(slice_chars(&summary, 96).to_string());
                            break;
                        }
                    }
                    if let Some(tname) = last_tc.get("name").and_then(|v| v.as_str()) {
                        let trimmed = tname.trim();
                        if !trimmed.is_empty() {
                            let args = last_tc.get("args").and_then(|v| v.as_object());
                            let mut tool_name = trimmed.to_string();
                            let mut command = String::new();
                            let mut file = String::new();
                            if let Some(args) = args {
                                if trimmed.eq_ignore_ascii_case("call_mcp_tool") {
                                    let srv = unquote_arg(args.get("ServerName"));
                                    let inner = unquote_arg(args.get("ToolName"));
                                    if !inner.is_empty() {
                                        tool_name = if srv.is_empty() { inner } else { format!("{srv}.{inner}") };
                                    }
                                } else if trimmed.eq_ignore_ascii_case("tool_call") {
                                    let inner = unquote_arg(args.get("name"));
                                    if !inner.is_empty() {
                                        tool_name = inner;
                                    }
                                }
                                command = unquote_arg(args.get("CommandLine").or_else(|| args.get("command")));
                                file = unquote_arg(args.get("Path").or_else(|| args.get("file_path")).or_else(|| args.get("path")));
                            }
                            let step = doing::Step {
                                kind: "tool".to_string(),
                                tool: tool_name,
                                command,
                                file,
                                about: String::new(),
                            };
                            let plain = doing::Words::shipped().reads(&step);
                            if !plain.is_empty() {
                                working_on = Some(slice_chars(&plain, 96).to_string());
                                break;
                            }
                        }
                    }
                }
            }
        }
    }

    if working_on.is_none() {
        if let Some(ref pr) = parent_role {
            working_on = Some(slice_chars(pr, 96).to_string());
        }
    }

    (name, ephemeral, working_on, explicit_name, parent_role)
}

fn tool_call_names(row: &Map<String, Value>) -> Option<HashSet<String>> {
    let arr = row.get("tool_calls")?.as_array()?;
    if arr.is_empty() {
        return None;
    }
    let mut names = HashSet::new();
    for tc in arr {
        if let Some(obj) = tc.as_object() {
            let nm = obj
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            names.insert(nm);
        }
    }
    Some(names)
}

pub fn infer_agy_status(
    meta: &Map<String, Value>,
    tail: &[Map<String, Value>],
    age_s: f64,
    working_window_s: f64,
) -> &'static str {
    if let Some(ms) = meta_str(meta, "status") {
        let low = ms.to_lowercase();
        if matches!(low.as_str(), "working" | "running" | "active" | "in_progress") {
            return "working";
        }
        if matches!(low.as_str(), "done" | "completed" | "finished" | "idle" | "stopped") {
            return "idle";
        }
    }

    if tail.is_empty() {
        return if age_s <= working_window_s { "working" } else { "idle" };
    }

    let last = tail.last().unwrap();
    let last_status = last
        .get("status")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_uppercase();
    let last_type = last
        .get("type")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_uppercase();

    if last_status == "RUNNING" {
        return "working";
    }

    if last_type == "PLANNER_RESPONSE" && last_status == "DONE" {
        if let Some(names) = tool_call_names(last) {
            if names.len() == 1 && names.contains("send_message") {
                return "idle";
            }
            return if age_s <= working_window_s { "working" } else { "idle" };
        }
        return "idle";
    }

    if matches!(
        last_type.as_str(),
        "SYSTEM_MESSAGE" | "USER_MESSAGE" | "USER_INPUT" | "TOOL_RESULT" | "GENERIC"
    ) {
        if last_type == "GENERIC" || last_type == "TOOL_RESULT" {
            for prev in tail[..tail.len() - 1].iter().rev() {
                let ptype = prev
                    .get("type")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_uppercase();
                if ptype == "PLANNER_RESPONSE" {
                    if let Some(pnames) = tool_call_names(prev) {
                        if pnames.len() == 1 && pnames.contains("send_message") {
                            return "idle";
                        }
                    }
                    break;
                }
            }
        }
        if age_s <= working_window_s {
            return "working";
        }
    }

    "idle"
}

// ------------------------------------------------------------------ Antigravity Discovery API

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct DiscoverAgyRequest {
    pub roots: Vec<String>,
    #[serde(default)]
    pub wall_now: Option<f64>,
    #[serde(default)]
    pub mono_now: Option<f64>,
    #[serde(default = "default_active_window")]
    pub active_window_s: f64,
    #[serde(default = "default_working_window")]
    pub working_window_s: f64,
    #[serde(default)]
    pub idle_inline_window_s: Option<f64>,
    #[serde(default)]
    pub idle_drawer_window_s: Option<f64>,
    #[serde(default = "default_parent_tail_bytes")]
    pub parent_tail_bytes: usize,
}

fn default_active_window() -> f64 {
    14400.0
}
fn default_working_window() -> f64 {
    180.0
}
fn default_parent_tail_bytes() -> usize {
    1_048_576
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct DiscoveredAgyActor {
    pub id: String,
    pub name: String,
    pub provider: String,
    pub ephemeral: bool,
    pub status: String,
    pub lifecycle: String,
    pub idle_s: f64,
    pub transport: String,
    pub working_on: Option<String>,
    pub source: String,
    pub session_id: String,
    pub cwd: Option<String>,
    pub where_map: HashMap<String, String>,
    pub harness_id: String,
    pub aliases: Vec<String>,
    pub seen_at: f64,
    pub explicit_name: bool,
    pub subagent_role: Option<String>,
    pub mtime: f64,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct DiscoverAgyResponse {
    pub actors: Vec<DiscoveredAgyActor>,
    pub scanned_conversations: usize,
    pub elapsed_us: u64,
}

pub fn discover_antigravity_actors(req: &DiscoverAgyRequest) -> DiscoverAgyResponse {
    let t0 = Instant::now();
    let wall_now = req.wall_now.unwrap_or_else(now_wall_secs);
    let mono_now = req.mono_now.unwrap_or(wall_now);
    let root_paths: Vec<PathBuf> = req.roots.iter().map(PathBuf::from).collect();

    let all_convs = iter_antigravity_conversations(&root_paths);
    let scanned_conversations = all_convs.len();

    let mut by_conv_id: HashMap<String, PathBuf> = HashMap::with_capacity(all_convs.len());
    for (cid, _cdir, tr) in &all_convs {
        by_conv_id.insert(cid.clone(), tr.clone());
    }

    struct ActiveConv {
        mtime: f64,
        conv_id: String,
        age_s: f64,
        meta: Map<String, Value>,
        head: Vec<Map<String, Value>>,
        tail: Vec<Map<String, Value>>,
    }

    let mut active_convs: Vec<ActiveConv> = Vec::new();
    let mut parent_ids_to_scan: HashSet<String> = HashSet::new();

    for (conv_id, conv_dir, transcript) in &all_convs {
        let Some(mtime) = file_mtime_secs(transcript) else {
            continue;
        };
        let age_s = (wall_now - mtime).max(0.0);
        let meta = load_sidecar_meta(conv_dir);
        let meta_status = meta_str(&meta, "status")
            .map(|s| s.to_lowercase())
            .unwrap_or_default();
        if age_s > req.active_window_s
            && !matches!(meta_status.as_str(), "working" | "running" | "active")
        {
            continue;
        }
        let head = read_jsonl_head(transcript, 8);
        let tail = read_jsonl_tail(transcript, 32_768);

        let head_blob = head
            .iter()
            .take(2)
            .filter_map(|r| r.get("content").and_then(|v| v.as_str()))
            .collect::<Vec<_>>()
            .join(" ");
        if let Some(caps) = sender_id_re().captures(&head_blob) {
            parent_ids_to_scan.insert(caps[1].to_string());
        }
        let head_low = head_blob.to_lowercase();
        if !SUBAGENT_MARKERS.iter().any(|m| head_low.contains(m)) {
            parent_ids_to_scan.insert(conv_id.clone());
        }

        active_convs.push(ActiveConv {
            mtime,
            conv_id: conv_id.clone(),
            age_s,
            meta,
            head,
            tail,
        });
    }

    let mut subagent_roles: HashMap<String, ParentSubagentInfo> = HashMap::new();
    for parent_id in parent_ids_to_scan {
        if let Some(parent_transcript) = by_conv_id.get(&parent_id) {
            let extracted =
                extract_parent_subagent_map(&parent_id, parent_transcript, req.parent_tail_bytes);
            subagent_roles.extend(extracted);
        }
    }

    // Newest first
    active_convs.sort_by(|a, b| b.mtime.total_cmp(&a.mtime));

    let truth_cfg = default_activity_truth_config();
    let idle_inline_window_s = req
        .idle_inline_window_s
        .unwrap_or(truth_cfg.idle_inline_window_s)
        .max(0.0);
    let idle_drawer_window_s = req
        .idle_drawer_window_s
        .unwrap_or(truth_cfg.idle_drawer_window_s)
        .max(idle_inline_window_s);

    let mut actors = Vec::with_capacity(active_convs.len());
    for item in active_convs {
        let parent_info = subagent_roles.get(&item.conv_id);
        let (name_opt, ephemeral, working_on, explicit_name, subagent_role) =
            infer_agy_identity(&item.meta, &item.head, &item.tail, parent_info);
        let status = infer_agy_status(&item.meta, &item.tail, item.age_s, req.working_window_s);
        let lifecycle = if status == "working" {
            "active"
        } else if item.age_s <= idle_inline_window_s {
            "idle_ready"
        } else if item.age_s <= idle_drawer_window_s {
            "dormant"
        } else {
            "archived"
        };
        let provider = normalize_provider(
            item.meta.get("provider").and_then(|v| v.as_str()),
            "antigravity",
        );
        let cwd = item
            .meta
            .get("cwd")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string())
            .or_else(|| parent_info.and_then(|pi| pi.cwd.clone()));

        let short_id = slice_chars(&item.conv_id, 8).to_string();
        let mut aliases = vec![short_id.clone()];
        if let Some(ref sr) = subagent_role {
            if !aliases.contains(sr) {
                aliases.push(sr.clone());
            }
        }
        let mut where_map = HashMap::new();
        where_map.insert("AGY_CONVERSATION_ID".to_string(), item.conv_id.clone());

        actors.push(DiscoveredAgyActor {
            id: format!("agy:{}", item.conv_id),
            name: name_opt.unwrap_or_else(|| format!("Antigravity · {short_id}")),
            provider,
            ephemeral,
            status: status.to_string(),
            lifecycle: lifecycle.to_string(),
            idle_s: item.age_s,
            transport: "inbox".to_string(),
            working_on,
            source: "antigravity".to_string(),
            session_id: item.conv_id,
            cwd,
            where_map,
            harness_id: "antigravity".to_string(),
            aliases,
            seen_at: mono_now,
            explicit_name,
            subagent_role,
            mtime: item.mtime,
        });
    }

    DiscoverAgyResponse {
        actors,
        scanned_conversations,
        elapsed_us: t0.elapsed().as_micros() as u64,
    }
}

// ------------------------------------------------------------------ Service & Helper Process Filtering

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct ActivityTruthConfig {
    pub schema_version: u32,
    pub working_window_s: f64,
    pub active_working_window_s: f64,
    pub idle_inline_window_s: f64,
    pub idle_drawer_window_s: f64,
    pub listener_ttl_s: f64,
    pub cpu_active_pct_threshold: f64,
    pub max_inline_idle_peers: usize,
    pub archive_threshold_s: f64,
    pub exclude_idle_zombies_from_active_strip: bool,
}

impl Default for ActivityTruthConfig {
    fn default() -> Self {
        Self {
            schema_version: 2,
            working_window_s: 180.0,
            active_working_window_s: 180.0,
            idle_inline_window_s: 1800.0,
            idle_drawer_window_s: 14400.0,
            listener_ttl_s: 600.0,
            cpu_active_pct_threshold: 1.0,
            max_inline_idle_peers: 6,
            archive_threshold_s: 14400.0,
            exclude_idle_zombies_from_active_strip: true,
        }
    }
}

/// Parse `ps` `etime` strings (`MM:SS`, `HH:MM:SS`, `D-HH:MM:SS`) into seconds.
pub fn parse_ps_etime_s(raw: &str) -> Option<f64> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let (days, rest) = if let Some((d, r)) = s.split_once('-') {
        (d.trim().parse::<u64>().ok()?, r.trim())
    } else {
        (0u64, s)
    };
    let parts: Vec<&str> = rest.split(':').collect();
    let secs = match parts.len() {
        2 => {
            let m = parts[0].parse::<u64>().ok()?;
            let sec = parts[1].parse::<u64>().ok()?;
            days * 86400 + m * 60 + sec
        }
        3 => {
            let h = parts[0].parse::<u64>().ok()?;
            let m = parts[1].parse::<u64>().ok()?;
            let sec = parts[2].parse::<u64>().ok()?;
            days * 86400 + h * 3600 + m * 60 + sec
        }
        _ => return None,
    };
    Some(secs as f64)
}

pub fn has_interactive_tty(tty: Option<&str>) -> bool {
    tty.map(|t| {
        let s = t.trim();
        !s.is_empty() && s != "?" && s != "??" && s != "-"
    })
    .unwrap_or(false)
}

pub fn classify_lifecycle(
    is_working: bool,
    idle_s: Option<f64>,
    has_tty: bool,
    is_on_call: bool,
    is_pinned: bool,
    idle_inline_window_s: f64,
    idle_drawer_window_s: f64,
) -> &'static str {
    if is_working {
        return "active";
    }
    if is_on_call || is_pinned || has_tty {
        return "idle_ready";
    }
    match idle_s {
        Some(age) if age <= idle_inline_window_s => "idle_ready",
        Some(age) if age <= idle_drawer_window_s => "dormant",
        _ => "archived",
    }
}

pub fn default_activity_truth_config() -> &'static ActivityTruthConfig {
    static CFG: OnceLock<ActivityTruthConfig> = OnceLock::new();
    CFG.get_or_init(|| {
        serde_json::from_str(include_str!("../../../read-data/activity-truth.json"))
            .unwrap_or_default()
    })
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct ProcessInput {
    pub pid: i64,
    pub ppid: i64,
    pub stat: String,
    pub command: String,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub recent_activity_age_s: Option<f64>,
    #[serde(default)]
    pub cpu_pct: Option<f64>,
    #[serde(default)]
    pub etime_s: Option<f64>,
    #[serde(default)]
    pub etime: Option<String>,
    #[serde(default)]
    pub tty: Option<String>,
    #[serde(default)]
    pub on_call: bool,
    #[serde(default)]
    pub pinned: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct HarnessSpecInput {
    pub id: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default)]
    pub binaries: Vec<String>,
    #[serde(default)]
    pub ephemeral_flags: Vec<String>,
    #[serde(default)]
    pub session_flags: Vec<String>,
    #[serde(default)]
    pub cwd_flags: Vec<String>,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct FilterProcsRequest {
    pub processes: Vec<ProcessInput>,
    pub harness_catalog: Vec<HarnessSpecInput>,
    #[serde(default)]
    pub own_pid: Option<i64>,
    #[serde(default)]
    pub extra_ignored_executables: Vec<String>,
    #[serde(default)]
    pub mono_now: Option<f64>,
    #[serde(default)]
    pub working_window_s: Option<f64>,
    #[serde(default)]
    pub idle_inline_window_s: Option<f64>,
    #[serde(default)]
    pub idle_drawer_window_s: Option<f64>,
    #[serde(default)]
    pub cpu_active_pct_threshold: Option<f64>,
    #[serde(default)]
    pub activity_truth: Option<ActivityTruthConfig>,
    #[serde(default)]
    pub pinned_actor_ids: Vec<String>,
    #[serde(default)]
    pub on_call_actor_ids: Vec<String>,
    #[serde(default)]
    pub active_strip_only: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct DiscoveredProcessActor {
    pub id: String,
    pub name: String,
    pub provider: String,
    pub ephemeral: bool,
    pub status: String,
    pub lifecycle: String,
    pub idle_s: Option<f64>,
    pub has_tty: bool,
    pub transport: String,
    pub working_on: Option<String>,
    pub source: String,
    pub session_id: Option<String>,
    pub pid: i64,
    pub cwd: Option<String>,
    pub where_map: HashMap<String, String>,
    pub harness_id: String,
    pub aliases: Vec<String>,
    pub seen_at: f64,
    pub on_call: bool,
    pub pinned: bool,
    pub recent_activity_age_s: Option<f64>,
    pub is_idle_zombie: bool,
    pub active_strip: bool,
}

fn split_argv_shlex(command: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut cur = String::new();
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    let mut has_token = false;

    for ch in command.chars() {
        if escaped {
            cur.push(ch);
            escaped = false;
            has_token = true;
            continue;
        }
        if in_single {
            if ch == '\'' {
                in_single = false;
            } else {
                cur.push(ch);
            }
            continue;
        }
        if in_double {
            match ch {
                '"' => in_double = false,
                '\\' => escaped = true,
                other => cur.push(other),
            }
            continue;
        }
        match ch {
            '\\' => {
                escaped = true;
                has_token = true;
            }
            '\'' => {
                in_single = true;
                has_token = true;
            }
            '"' => {
                in_double = true;
                has_token = true;
            }
            c if c.is_whitespace() => {
                if has_token {
                    tokens.push(std::mem::take(&mut cur));
                    has_token = false;
                }
            }
            other => {
                cur.push(other);
                has_token = true;
            }
        }
    }
    if in_single || in_double {
        return command.split_whitespace().map(|s| s.to_string()).collect();
    }
    if has_token {
        tokens.push(cur);
    }
    tokens
}

fn base_name_lower(tok: &str) -> String {
    Path::new(tok)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("")
        .to_lowercase()
}

fn extract_flag_value(tokens: &[String], flags: &[String]) -> Option<String> {
    for (i, tok) in tokens.iter().enumerate() {
        for flag in flags {
            if tok == flag && i + 1 < tokens.len() {
                let val = tokens[i + 1].trim();
                if !val.is_empty() && !val.starts_with('-') {
                    return Some(val.to_string());
                }
            } else if flag.starts_with("--") {
                if let Some(rest) = tok.strip_prefix(flag.as_str()).and_then(|r| r.strip_prefix('=')) {
                    let val = rest.trim();
                    if !val.is_empty() {
                        return Some(val.to_string());
                    }
                }
            }
        }
    }
    None
}

fn extract_process_task(tokens: &[String], bin_idx: usize) -> Option<String> {
    let rest = tokens.get(bin_idx + 1..)?;
    let mut skip_next = false;
    let mut candidates: Vec<&str> = Vec::new();
    for tok in rest {
        if skip_next {
            skip_next = false;
            continue;
        }
        if matches!(
            tok.as_str(),
            "--cd"
                | "-C"
                | "--cwd"
                | "--add-dir"
                | "--project"
                | "--resume"
                | "--session"
                | "--session-id"
                | "--conversation"
                | "--model"
                | "-m"
                | "--output-format"
                | "--input-format"
        ) {
            skip_next = true;
            continue;
        }
        if tok.starts_with('-') {
            continue;
        }
        if matches!(tok.as_str(), "exec" | "resume" | "run" | "thread" | "send" | "start") {
            continue;
        }
        if ["sk-", "AIza", "ghp_", "xoxb-"].iter().any(|p| tok.starts_with(p)) {
            continue;
        }
        if tok.contains('/') && tok.len() > 40 {
            continue;
        }
        candidates.push(tok.as_str());
    }
    if candidates.is_empty() {
        return None;
    }
    let text = candidates.join(" ");
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(slice_chars(trimmed, 96).to_string())
    }
}

pub fn filter_process_actors(req: &FilterProcsRequest) -> Vec<DiscoveredProcessActor> {
    let mut binary_map: HashMap<String, &HarnessSpecInput> = HashMap::new();
    for spec in &req.harness_catalog {
        for b in &spec.binaries {
            let clean = b.trim().to_lowercase();
            if !clean.is_empty() {
                binary_map.insert(clean, spec);
            }
        }
    }

    let mut ignored: HashSet<String> = IGNORED_EXECUTABLES.iter().map(|s| s.to_string()).collect();
    for x in &req.extra_ignored_executables {
        let c = x.trim().to_lowercase();
        if !c.is_empty() {
            ignored.insert(c);
        }
    }

    let own_pid = req.own_pid.unwrap_or(-1);
    let now = req.mono_now.unwrap_or_else(now_wall_secs);
    let truth_cfg = req
        .activity_truth
        .as_ref()
        .unwrap_or_else(|| default_activity_truth_config());
    let working_window_s = req
        .working_window_s
        .unwrap_or(truth_cfg.active_working_window_s.min(truth_cfg.working_window_s))
        .max(0.0);
    let idle_inline_window_s = req
        .idle_inline_window_s
        .unwrap_or(truth_cfg.idle_inline_window_s)
        .max(working_window_s);
    let idle_drawer_window_s = req
        .idle_drawer_window_s
        .unwrap_or(truth_cfg.idle_drawer_window_s)
        .max(idle_inline_window_s);
    let cpu_threshold = req
        .cpu_active_pct_threshold
        .unwrap_or(truth_cfg.cpu_active_pct_threshold)
        .max(0.0);
    let pinned_set: HashSet<String> = req
        .pinned_actor_ids
        .iter()
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty())
        .collect();
    let on_call_set: HashSet<String> = req
        .on_call_actor_ids
        .iter()
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty())
        .collect();
    let mut out = Vec::new();

    for proc in &req.processes {
        if proc.pid == own_pid || proc.stat.contains('Z') {
            continue;
        }
        let tokens = split_argv_shlex(&proc.command);
        if tokens.is_empty() {
            continue;
        }
        let first_base = base_name_lower(&tokens[0]);
        if ignored.contains(&first_base) {
            continue;
        }
        // Skip macOS GUI app helpers/renderers inside .app/Contents/, but DO NOT
        // blanket-skip real embedded CLI binaries (e.g. ChatGPT.app/Contents/.../codex or claude)
        // when the executable basename itself is registered in the harness catalog.
        if proc.command.contains(".app/Contents/") {
            let is_gui_helper = proc.command.contains("--type=renderer")
                || proc.command.contains("--type=gpu-process")
                || proc.command.contains("--type=utility")
                || proc.command.contains("Helper (")
                || proc.command.contains("Crashpad");
            if is_gui_helper || !binary_map.contains_key(&first_base) {
                continue;
            }
        }
        let matched: Option<(&HarnessSpecInput, usize)> = if let Some(&spec) = binary_map.get(&first_base) {
            Some((spec, 0))
        } else if matches!(
            first_base.as_str(),
            "node" | "nodejs" | "bun" | "deno" | "npx" | "env" | "python" | "python3"
        ) {
            let mut found = None;
            for idx in 1..tokens.len().min(4) {
                if tokens[idx].starts_with('-') {
                    continue;
                }
                let base = base_name_lower(&tokens[idx]);
                if ignored.contains(&base) {
                    found = None;
                    break;
                }
                if let Some(&spec) = binary_map.get(&base) {
                    found = Some((spec, idx));
                    break;
                }
            }
            found
        } else {
            None
        };

        let Some((spec, bin_idx)) = matched else {
            continue;
        };
        let rest = &tokens[bin_idx + 1..];
        let first_subcmd = rest
            .iter()
            .find(|t| !t.starts_with('-'))
            .map(|t| t.to_lowercase());
        if let Some(ref sub) = first_subcmd {
            if SERVICE_SUBCOMMANDS.contains(&sub.as_str()) {
                continue;
            }
        }
        if rest
            .iter()
            .any(|t| t == "antigravity-acp" || t.ends_with("/antigravity-acp"))
        {
            continue;
        }

        let provider = normalize_provider(spec.provider.as_deref().or(Some(spec.id.as_str())), "custom");
        let harness_id = spec.id.clone();
        let cwd = proc
            .cwd
            .clone()
            .or_else(|| extract_flag_value(rest, &spec.cwd_flags));
        let session_id = extract_flag_value(rest, &spec.session_flags);
        let ephemeral = rest
            .iter()
            .any(|t| spec.ephemeral_flags.iter().any(|ef| ef == t));

        let project = cwd
            .as_deref()
            .map(|c| c.trim_end_matches('/'))
            .and_then(|c| Path::new(c).file_name())
            .and_then(|n| n.to_str())
            .map(|s| s.to_string());
        let display_base = spec
            .name
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or(&harness_id)
            .to_string();
        let name = match &project {
            Some(p) => format!("{display_base} · {p}"),
            None => display_base.clone(),
        };
        let task_hint = extract_process_task(&tokens, bin_idx);
        let working_on = Some(task_hint.unwrap_or_else(|| match &project {
            Some(p) => format!("Active in {p}"),
            None => format!("Running {display_base}"),
        }));

        let mut where_map = HashMap::new();
        if let Some(ref sid) = session_id {
            match harness_id.as_str() {
                "claude-code" => {
                    where_map.insert("CLAUDE_CODE_SESSION_ID".to_string(), sid.clone());
                }
                "codex" => {
                    where_map.insert("CODEX_SESSION_ID".to_string(), sid.clone());
                }
                "antigravity" => {
                    where_map.insert("AGY_CONVERSATION_ID".to_string(), sid.clone());
                }
                "t3-code" => {
                    where_map.insert("T3CODE_THREAD_ID".to_string(), sid.clone());
                }
                _ => {}
            }
        }

        let actor_id = match &session_id {
            Some(sid) => format!("proc:{provider}:{sid}"),
            None => format!("proc:{provider}:{}", proc.pid),
        };
        let mut aliases = vec![display_base];
        if let Some(p) = project {
            aliases.push(p);
        }

        let actor_id_lc = actor_id.to_lowercase();
        let pid_str = proc.pid.to_string();
        let is_on_call = proc.on_call
            || on_call_set.contains(&actor_id_lc)
            || on_call_set.contains(&pid_str)
            || session_id
                .as_deref()
                .map(|sid| on_call_set.contains(&sid.to_lowercase()))
                .unwrap_or(false);
        let is_pinned = proc.pinned
            || pinned_set.contains(&actor_id_lc)
            || pinned_set.contains(&pid_str)
            || session_id
                .as_deref()
                .map(|sid| pinned_set.contains(&sid.to_lowercase()))
                .unwrap_or(false);

        let parsed_etime = proc
            .etime_s
            .or_else(|| proc.etime.as_deref().and_then(parse_ps_etime_s))
            .map(|e| e.max(0.0));
        let has_tty = has_interactive_tty(proc.tty.as_deref());
        let effective_age: Option<f64> = if let Some(age) = proc.recent_activity_age_s {
            Some(age.max(0.0))
        } else if proc.cpu_pct.map(|c| c >= cpu_threshold).unwrap_or(false) {
            Some(0.0)
        } else {
            parsed_etime
        };

        let is_cpu_active = proc.cpu_pct.map(|c| c >= cpu_threshold).unwrap_or(false);
        let is_recently_working = effective_age
            .map(|age| age <= working_window_s)
            .unwrap_or(false);
        let is_working = is_cpu_active || is_recently_working || ephemeral;
        let lifecycle = classify_lifecycle(
            is_working,
            effective_age,
            has_tty,
            is_on_call,
            is_pinned,
            idle_inline_window_s,
            idle_drawer_window_s,
        );
        let active_strip = matches!(lifecycle, "active" | "idle_ready");
        let is_idle_zombie = lifecycle == "archived";
        let status = if is_working {
            "working".to_string()
        } else {
            "idle".to_string()
        };

        if req.active_strip_only && !active_strip {
            continue;
        }

        out.push(DiscoveredProcessActor {
            id: actor_id,
            name,
            provider,
            ephemeral,
            status,
            lifecycle: lifecycle.to_string(),
            idle_s: effective_age,
            has_tty,
            transport: "inbox".to_string(),
            working_on,
            source: "process".to_string(),
            session_id,
            pid: proc.pid,
            cwd,
            where_map,
            harness_id,
            aliases,
            seen_at: now,
            on_call: is_on_call || active_strip,
            pinned: is_pinned,
            recent_activity_age_s: effective_age,
            is_idle_zombie,
            active_strip,
        });
    }

    out
}

// ------------------------------------------------------------------ C ABI JSON FFI

fn to_c_string(json: String) -> *mut c_char {
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"error\":\"nul_byte\"}").unwrap())
        .into_raw()
}

#[derive(Deserialize)]
struct ParentMapReq {
    parent_conv_id: String,
    transcript_path: String,
    #[serde(default = "default_parent_tail_bytes")]
    max_bytes: usize,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `actor_discovery_free_string`.
#[no_mangle]
pub unsafe extern "C" fn actor_discovery_discover_antigravity_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<DiscoverAgyRequest>(raw) {
        Ok(req) => to_c_string(
            serde_json::to_string(&discover_antigravity_actors(&req))
                .unwrap_or_else(|_| "{}".to_string()),
        ),
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `actor_discovery_free_string`.
#[no_mangle]
pub unsafe extern "C" fn actor_discovery_extract_parent_map_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<ParentMapReq>(raw) {
        Ok(req) => {
            let map = extract_parent_subagent_map(
                &req.parent_conv_id,
                Path::new(&req.transcript_path),
                req.max_bytes,
            );
            to_c_string(serde_json::to_string(&map).unwrap_or_else(|_| "{}".to_string()))
        }
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `actor_discovery_free_string`.
#[no_mangle]
pub unsafe extern "C" fn actor_discovery_filter_processes_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    let raw = match CStr::from_ptr(req_json).to_str() {
        Ok(s) => s,
        Err(_) => return to_c_string("{\"error\":\"invalid_utf8\"}".to_string()),
    };
    match serde_json::from_str::<FilterProcsRequest>(raw) {
        Ok(req) => {
            let actors = filter_process_actors(&req);
            let active_strip: Vec<&DiscoveredProcessActor> =
                actors.iter().filter(|a| a.active_strip && !a.is_idle_zombie).collect();
            let truth_cfg = req
                .activity_truth
                .as_ref()
                .unwrap_or_else(|| default_activity_truth_config());
            let working_window_s = req.working_window_s.unwrap_or(truth_cfg.working_window_s);
            to_c_string(
                serde_json::json!({
                    "actors": actors,
                    "active_strip": active_strip,
                    "working_window_s": working_window_s,
                })
                .to_string(),
            )
        }
        Err(e) => to_c_string(serde_json::json!({ "error": e.to_string() }).to_string()),
    }
}

/// What every AI on this computer is doing now, or, with `"about": "<id>"`, exactly what one of them is doing.
/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees with `actor_discovery_free_string`.
#[no_mangle]
pub unsafe extern "C" fn actor_discovery_doing_json(req_json: *const c_char) -> *mut c_char {
    if req_json.is_null() {
        return to_c_string("{\"error\":\"null_input\"}".to_string());
    }
    to_c_string(match CStr::from_ptr(req_json).to_str() {
        Ok(raw) => doing::answer(raw),
        Err(_) => "{\"error\":\"invalid_utf8\"}".to_string(),
    })
}

/// # Safety
/// `ptr` must be a pointer returned by an `actor_discovery_*_json` function (or null).
#[no_mangle]
pub unsafe extern "C" fn actor_discovery_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

// ------------------------------------------------------------------ Tests

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    fn write_conv(root: &Path, conv_id: &str, lines: &[Value], meta: Option<Value>) -> PathBuf {
        let conv_dir = root
            .join("acct-hash")
            .join("antigravity-acp")
            .join("brain")
            .join(conv_id);
        let logs = conv_dir.join(".system_generated").join("logs");
        fs::create_dir_all(&logs).unwrap();
        let tr = logs.join("transcript.jsonl");
        let body = lines
            .iter()
            .map(|v| serde_json::to_string(v).unwrap())
            .collect::<Vec<_>>()
            .join("\n")
            + "\n";
        fs::write(&tr, body).unwrap();
        if let Some(m) = meta {
            fs::write(conv_dir.join("metadata.json"), serde_json::to_string(&m).unwrap()).unwrap();
        }
        tr
    }

    #[test]
    fn discovers_parent_and_subagents_with_1mib_tail_and_status_inference() {
        let dir = tempdir().unwrap();
        let parent_id = "7540c7ed-33d6-49d5-afe5-806169cb5839";
        let child_a = "3339be72-e42d-44ad-ab7b-1c2d61513075";
        let child_b = "80d8a5db-1111-4444-8888-aaaaaaaaaaaa";
        let child_done = "99999999-2222-3333-4444-bbbbbbbbbbbb";

        let mut parent_lines = vec![serde_json::json!({
            "step_index": 0, "type": "USER_INPUT", "status": "DONE", "content": "Ship fixes"
        })];
        // Add ~200 KiB of unrelated log noise to verify fast 1 MiB SIMD tail scanning
        let pad = "x".repeat(4096);
        for k in 1..50 {
            parent_lines.push(serde_json::json!({
                "step_index": k, "type": "GENERIC", "status": "DONE", "content": pad
            }));
        }
        parent_lines.push(serde_json::json!({
            "step_index": 51,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [
                {"name": "invoke_subagent", "args": {"Role": "\"Voice Gate & Multi-Target Fixer\""}},
                {"name": "invoke_subagent", "args": {"Role": "\"Subagent Auto-Discovery Fixer\""}}
            ]
        }));
        parent_lines.push(serde_json::json!({
            "step_index": 52,
            "type": "GENERIC",
            "status": "DONE",
            "content": format!("Created the following subagent:\n{}", serde_json::json!({
                "conversationId": child_a,
                "workspaceUris": ["file:///srv/test-home/dev/sample-project"]
            }))
        }));
        parent_lines.push(serde_json::json!({
            "step_index": 53,
            "type": "GENERIC",
            "status": "DONE",
            "content": format!("Created the following subagent:\n{}", serde_json::json!({
                "conversationId": child_b,
                "workspaceUris": ["file:///srv/test-home/dev/sample-project"]
            }))
        }));
        write_conv(dir.path(), parent_id, &parent_lines, None);

        // Child A mid-turn on GENERIC tool output -> MUST be "working"
        write_conv(
            dir.path(),
            child_a,
            &[
                serde_json::json!({"type": "SYSTEM_MESSAGE", "status": "DONE", "content": format!("[Message] timestamp=2026-12-19T14:13:19Z sender={parent_id} content=Fix gate")}),
                serde_json::json!({"type": "PLANNER_RESPONSE", "status": "DONE", "tool_calls": [{"name": "read_file", "args": {"Path": "/tmp/a.py"}}]}),
                serde_json::json!({"type": "GENERIC", "status": "DONE", "content": "Showing lines 1-50"}),
            ],
            None,
        );

        // Child B actively running tool command
        write_conv(
            dir.path(),
            child_b,
            &[
                serde_json::json!({"type": "SYSTEM_MESSAGE", "status": "DONE", "content": format!("[Message] timestamp=2026-12-19T14:13:19Z sender={parent_id} content=Fix popover")}),
                serde_json::json!({"type": "PLANNER_RESPONSE", "status": "RUNNING", "tool_calls": [{"name": "run_command", "args": {"toolSummary": "Run unit tests"}}]}),
            ],
            None,
        );

        // Finished subagent whose final tool call was send_message -> MUST be "idle"
        write_conv(
            dir.path(),
            child_done,
            &[
                serde_json::json!({"type": "SYSTEM_MESSAGE", "status": "DONE", "content": "You are running as a subagent. Role: Finished Auditor"}),
                serde_json::json!({"type": "PLANNER_RESPONSE", "status": "DONE", "tool_calls": [{"name": "send_message", "args": {"Recipient": parent_id}}]}),
                serde_json::json!({"type": "GENERIC", "status": "DONE", "content": "Message sent"}),
            ],
            None,
        );

        let _ = doing::Words::shipped();
        let res = discover_antigravity_actors(&DiscoverAgyRequest {
            roots: vec![dir.path().to_string_lossy().to_string()],
            wall_now: None,
            mono_now: Some(1000.0),
            active_window_s: 180.0,
            working_window_s: 90.0,
            idle_inline_window_s: None,
            idle_drawer_window_s: None,
            parent_tail_bytes: 1_048_576,
        });

        assert_eq!(res.actors.len(), 4);
        #[cfg(not(debug_assertions))]
        assert!(res.elapsed_us < 5_000, "full scan took {} us (>5 ms)", res.elapsed_us);
        #[cfg(debug_assertions)]
        assert!(res.elapsed_us < 50_000, "debug full scan took {} us (>50 ms)", res.elapsed_us);

        let by_id: HashMap<&str, &DiscoveredAgyActor> =
            res.actors.iter().map(|a| (a.id.as_str(), a)).collect();

        let sub_a = by_id[format!("agy:{child_a}").as_str()];
        assert!(sub_a.ephemeral);
        assert_eq!(sub_a.status, "working");
        assert_eq!(sub_a.subagent_role.as_deref(), Some("Voice Gate & Multi-Target Fixer"));
        assert_eq!(sub_a.cwd.as_deref(), Some("/srv/test-home/dev/sample-project"));

        let sub_b = by_id[format!("agy:{child_b}").as_str()];
        assert!(sub_b.ephemeral);
        assert_eq!(sub_b.status, "working");
        assert_eq!(sub_b.working_on.as_deref(), Some("Run unit tests"));
        assert_eq!(sub_b.subagent_role.as_deref(), Some("Subagent Auto-Discovery Fixer"));

        let done = by_id[format!("agy:{child_done}").as_str()];
        assert!(done.ephemeral);
        assert_eq!(done.status, "idle");
    }

    #[test]
    fn filters_services_gui_helpers_zombies_and_keeps_real_cli_agents() {
        let catalog = vec![
            HarnessSpecInput {
                id: "antigravity".into(),
                name: Some("Antigravity".into()),
                provider: Some("antigravity".into()),
                binaries: vec!["agy".into()],
                ephemeral_flags: vec!["--oneshot".into(), "--print".into()],
                session_flags: vec!["--conversation".into()],
                cwd_flags: vec!["--cwd".into()],
            },
            HarnessSpecInput {
                id: "claude-code".into(),
                name: Some("Claude Code".into()),
                provider: Some("claude".into()),
                binaries: vec!["claude".into()],
                ephemeral_flags: vec!["--print".into(), "-p".into()],
                session_flags: vec!["--resume".into()],
                cwd_flags: vec!["--cwd".into()],
            },
            HarnessSpecInput {
                id: "codex".into(),
                name: Some("Codex".into()),
                provider: Some("codex".into()),
                binaries: vec!["codex".into()],
                ephemeral_flags: vec!["exec".into()],
                session_flags: vec!["resume".into()],
                cwd_flags: vec!["--cd".into()],
            },
        ];

        let procs = vec![
            ProcessInput {
                pid: 1001,
                ppid: 1,
                stat: "Ss".into(),
                command: "/srv/test-home/.local/bin/agy acp --app-data-dir antigravity-acp".into(),
                ..ProcessInput::default()
            },
            ProcessInput {
                pid: 1002,
                ppid: 1,
                stat: "S".into(),
                command: "/Applications/T3 Code.app/Contents/MacOS/T3 Code".into(),
                ..ProcessInput::default()
            },
            ProcessInput {
                pid: 1003,
                ppid: 1,
                stat: "Z".into(),
                command: "codex exec zombie".into(),
                ..ProcessInput::default()
            },
            ProcessInput {
                pid: 1004,
                ppid: 1,
                stat: "S".into(),
                command: "grep claude /tmp/log.txt".into(),
                ..ProcessInput::default()
            },
            ProcessInput {
                pid: 2001,
                ppid: 1,
                stat: "S+".into(),
                command: "claude --resume sess-99 --cwd /workspace/sample-project".into(),
                cwd: Some("/workspace/sample-project".into()),
                recent_activity_age_s: Some(15.0),
                ..ProcessInput::default()
            },
            ProcessInput {
                pid: 2002,
                ppid: 1,
                stat: "S".into(),
                command: "codex exec --cd /workspace/sample-project fix tests".into(),
                cwd: Some("/workspace/sample-project".into()),
                recent_activity_age_s: Some(5.0),
                ..ProcessInput::default()
            },
        ];

        let actors = filter_process_actors(&FilterProcsRequest {
            processes: procs,
            harness_catalog: catalog,
            own_pid: Some(99999),
            mono_now: Some(1000.0),
            ..FilterProcsRequest::default()
        });
        assert_eq!(actors.len(), 2);
        assert_eq!(actors[0].id, "proc:claude:sess-99");
        assert!(!actors[0].ephemeral);
        assert!(!actors[0].is_idle_zombie);
        assert!(actors[0].active_strip);
        assert_eq!(actors[1].provider, "codex");
        assert!(actors[1].ephemeral);
        assert!(!actors[1].is_idle_zombie);
        assert!(actors[1].active_strip);
        assert_eq!(actors[1].working_on.as_deref(), Some("fix tests"));
    }

    #[test]
    fn marks_idle_zombie_terminals_and_excludes_from_active_strip_unless_on_call_recent_or_pinned() {
        let catalog = vec![
            HarnessSpecInput {
                id: "claude-code".into(),
                name: Some("Claude Code".into()),
                provider: Some("claude".into()),
                binaries: vec!["claude".into()],
                ephemeral_flags: vec!["--print".into(), "-p".into()],
                session_flags: vec!["--resume".into()],
                cwd_flags: vec!["--cwd".into()],
            },
            HarnessSpecInput {
                id: "codex".into(),
                name: Some("Codex".into()),
                provider: Some("codex".into()),
                binaries: vec!["codex".into()],
                ephemeral_flags: vec!["exec".into()],
                session_flags: vec!["resume".into()],
                cwd_flags: vec!["--cd".into()],
            },
        ];

        let procs = vec![
            // 1. Recently idle claude (age 900s <= 1800s) -> idle_ready (stays visible, NOT zombie!)
            ProcessInput {
                pid: 3001,
                ppid: 1,
                stat: "S+".into(),
                command: "claude --cwd /workspace/recent-idle".into(),
                cwd: Some("/workspace/recent-idle".into()),
                recent_activity_age_s: Some(900.0),
                ..ProcessInput::default()
            },
            // 2. Idle codex with NO activity evidence and NO tty -> archived (zombie)
            ProcessInput {
                pid: 3002,
                ppid: 1,
                stat: "S".into(),
                command: "codex --cd /workspace/forgotten".into(),
                cwd: Some("/workspace/forgotten".into()),
                ..ProcessInput::default()
            },
            // 3. Recently active claude (age 120s <= 180s) -> active!
            ProcessInput {
                pid: 3003,
                ppid: 1,
                stat: "S+".into(),
                command: "claude --cwd /workspace/live".into(),
                cwd: Some("/workspace/live".into()),
                recent_activity_age_s: Some(120.0),
                ..ProcessInput::default()
            },
            // 4. Old claude that IS on_call -> idle_ready!
            ProcessInput {
                pid: 3004,
                ppid: 1,
                stat: "S".into(),
                command: "claude --cwd /workspace/call".into(),
                cwd: Some("/workspace/call".into()),
                recent_activity_age_s: Some(20000.0),
                on_call: true,
                ..ProcessInput::default()
            },
            // 5. Old claude that IS pinned -> idle_ready!
            ProcessInput {
                pid: 3005,
                ppid: 1,
                stat: "S".into(),
                command: "claude --cwd /workspace/pinned".into(),
                cwd: Some("/workspace/pinned".into()),
                recent_activity_age_s: Some(20000.0),
                pinned: true,
                ..ProcessInput::default()
            },
            // 6. Dormant claude (age 3600s in 1800..14400s, no tty) -> dormant (drawer)
            ProcessInput {
                pid: 3006,
                ppid: 1,
                stat: "S".into(),
                command: "claude --cwd /workspace/dormant".into(),
                cwd: Some("/workspace/dormant".into()),
                etime: Some("01:00:00".into()),
                ..ProcessInput::default()
            },
            // 7. Embedded CLI under .app/Contents/ with interactive tty -> kept as idle_ready!
            ProcessInput {
                pid: 3007,
                ppid: 1,
                stat: "S".into(),
                command: "/Applications/ChatGPT.app/Contents/Resources/codex --cd /workspace/embedded".into(),
                cwd: Some("/workspace/embedded".into()),
                etime: Some("02:00:00".into()),
                tty: Some("ttys004".into()),
                ..ProcessInput::default()
            },
        ];

        let all = filter_process_actors(&FilterProcsRequest {
            processes: procs.clone(),
            harness_catalog: catalog.clone(),
            own_pid: Some(99999),
            mono_now: Some(1000.0),
            ..FilterProcsRequest::default()
        });
        assert_eq!(all.len(), 7);
        assert_eq!(all[0].lifecycle, "idle_ready");
        assert!(!all[0].is_idle_zombie && all[0].active_strip && all[0].status == "idle");
        assert_eq!(all[1].lifecycle, "archived");
        assert!(all[1].is_idle_zombie && !all[1].active_strip && all[1].status == "idle");
        assert_eq!(all[2].lifecycle, "active");
        assert!(!all[2].is_idle_zombie && all[2].active_strip && all[2].status == "working");
        assert_eq!(all[3].lifecycle, "idle_ready");
        assert!(!all[3].is_idle_zombie && all[3].active_strip && all[3].on_call);
        assert_eq!(all[4].lifecycle, "idle_ready");
        assert!(!all[4].is_idle_zombie && all[4].active_strip && all[4].pinned);
        assert_eq!(all[5].lifecycle, "dormant");
        assert!(!all[5].is_idle_zombie && !all[5].active_strip);
        assert_eq!(all[6].lifecycle, "idle_ready");
        assert!(all[6].has_tty && all[6].active_strip);

        // Configurable DATA thresholds exclude age 900s when idle_inline_window_s = 60s
        let tight = filter_process_actors(&FilterProcsRequest {
            processes: procs,
            harness_catalog: catalog,
            own_pid: Some(99999),
            working_window_s: Some(60.0),
            idle_inline_window_s: Some(60.0),
            active_strip_only: true,
            ..FilterProcsRequest::default()
        });
        assert_eq!(
            tight.iter().map(|a| a.pid).collect::<Vec<_>>(),
            vec![3004, 3005, 3007]
        );
    }

    #[test]
    fn antigravity_done_turn_transitions_across_four_lifecycle_states() {
        let dir = tempdir().unwrap();
        let conv = "7540c7ed-33d6-49d5-afe5-806169cb5839";
        let tr = write_conv(
            dir.path(),
            conv,
            &[
                serde_json::json!({"type": "USER_INPUT", "status": "DONE", "content": "Ship it"}),
                serde_json::json!({"type": "PLANNER_RESPONSE", "status": "DONE", "content": "Done"}),
            ],
            None,
        );
        let mtime = file_mtime_secs(&tr).unwrap();

        for (offset, expected_lc) in [
            (0.0, "idle_ready"),
            (181.0, "idle_ready"),
            (1799.0, "idle_ready"),
            (1801.0, "dormant"),
        ] {
            let _ = doing::Words::shipped();
        let res = discover_antigravity_actors(&DiscoverAgyRequest {
                roots: vec![dir.path().to_string_lossy().to_string()],
                wall_now: Some(mtime + offset),
                mono_now: Some(1000.0),
                active_window_s: 14400.0,
                working_window_s: 180.0,
                idle_inline_window_s: Some(1800.0),
                idle_drawer_window_s: Some(14400.0),
                parent_tail_bytes: 65536,
            });
            assert_eq!(res.actors.len(), 1, "offset={offset}");
            assert_eq!(res.actors[0].lifecycle, expected_lc, "offset={offset}");
        }

        // > 14400s archived -> excluded by active_window_s = 14400
        let archived = discover_antigravity_actors(&DiscoverAgyRequest {
            roots: vec![dir.path().to_string_lossy().to_string()],
            wall_now: Some(mtime + 14401.0),
            mono_now: Some(1000.0),
            active_window_s: 14400.0,
            working_window_s: 180.0,
            idle_inline_window_s: Some(1800.0),
            idle_drawer_window_s: Some(14400.0),
            parent_tail_bytes: 65536,
        });
        assert!(archived.actors.is_empty());
    }

    #[test]
    fn raw_tool_names_translate_to_plain_human_words() {
        let dir = tempdir().unwrap();
        let conv_mcp = "11111111-2222-3333-4444-555555555555";
        let conv_steps = "22222222-3333-4444-5555-666666666666";
        write_conv(
            dir.path(),
            conv_mcp,
            &[serde_json::json!({
                "type": "PLANNER_RESPONSE",
                "status": "RUNNING",
                "tool_calls": [{"name": "call_mcp_tool", "args": {"ServerName": "t3-code", "ToolName": "t3_thread_send"}}]
            })],
            None,
        );
        write_conv(
            dir.path(),
            conv_steps,
            &[serde_json::json!({
                "type": "PLANNER_RESPONSE",
                "status": "RUNNING",
                "tool_calls": [{"name": "update_steps", "args": {"steps": []}}]
            })],
            None,
        );
        let _ = doing::Words::shipped();
        let res = discover_antigravity_actors(&DiscoverAgyRequest {
            roots: vec![dir.path().to_string_lossy().to_string()],
            wall_now: None,
            mono_now: Some(1000.0),
            active_window_s: 14400.0,
            working_window_s: 180.0,
            idle_inline_window_s: Some(1800.0),
            idle_drawer_window_s: Some(14400.0),
            parent_tail_bytes: 65536,
        });
        let by_session: HashMap<String, String> = res
            .actors
            .into_iter()
            .filter_map(|a| a.working_on.map(|w| (a.session_id, w)))
            .collect();
        assert_eq!(by_session.get(conv_mcp).map(String::as_str), Some("Talking to another AI"));
        assert_eq!(by_session.get(conv_steps).map(String::as_str), Some("Planning"));
    }
}
