//! Native arm64 Rust wake route resolution, 22+ harness catalog merging, command/steer/probe/spawn
//! argv resolution, `SAFE_ID` validation, and wake message / seeds compaction engine.
//!
//! Single source of truth for DATA-driven route tables (`wake.json` +
//! `tools/route-model-calls/read-data/agent-harnesses.json`), zero hardcoded harnesses, and
//! zero extra Cargo dependencies.

use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::env;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::{mpsc, Mutex, OnceLock};
use std::time::SystemTime;

const DEFAULT_CATALOG_REL: &str = "route-model-calls/read-data/agent-harnesses.json";
const EMBEDDED_WAKE_RULES_JSON: &str = include_str!("../read-data/wake.json");
const EMBEDDED_HARNESS_CATALOG_JSON: &str =
    include_str!("../../../tools/route-model-calls/read-data/agent-harnesses.json");
const DEFAULT_BRIEF_TEXT_LIMIT: usize = 300;
const SEEDS_READ_INSTRUCTION: &str =
    "Before you state what was decided or what state something is in, read these rows. End your reply with one line exactly: SEEDS-READ: {\"subject\": \"<the terms>\", \"read_seed_ids\": [<the ids you read, newest first>], \"statement\": \"<your answer in one sentence>\"}.";

struct CatalogCache {
    key: String,
    mtime: SystemTime,
    rows: Vec<Value>,
}

static CATALOG_CACHE: OnceLock<Mutex<Option<CatalogCache>>> = OnceLock::new();

fn catalog_cache() -> &'static Mutex<Option<CatalogCache>> {
    CATALOG_CACHE.get_or_init(|| Mutex::new(None))
}

fn home_dir() -> PathBuf {
    env::var("HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

pub(crate) fn expand_tilde(raw: &str) -> PathBuf {
    if raw == "~" {
        return home_dir();
    }
    if let Some(rest) = raw.strip_prefix("~/") {
        return home_dir().join(rest);
    }
    PathBuf::from(raw)
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    meta.is_file() && (meta.permissions().mode() & 0o111 != 0)
}

/// The characters a chat's name may hold. `%` too: T3 Code's own thread ids have `%3A` in them. No value goes through a shell.
pub fn is_safe_id(s: &str) -> bool {
    let len = s.len();
    // One that began with a dash would be read as a setting of the program that gets it.
    if len == 0 || len > 200 || s.starts_with('-') {
        return false;
    }
    s.bytes().all(|b| {
        b.is_ascii_alphanumeric() || matches!(b, b':' | b'.' | b'_' | b'@' | b'/' | b'-' | b'%')
    })
}

pub fn clean_where(val: Option<&Value>) -> Map<String, Value> {
    let mut out = Map::new();
    let Some(obj) = val.and_then(|v| v.as_object()) else {
        return out;
    };
    for (k, v) in obj {
        if let Some(s) = v.as_str() {
            if is_safe_id(s) {
                out.insert(k.clone(), Value::String(s.to_string()));
            }
        }
    }
    out
}

fn collapse_whitespace_title(raw: Option<&str>) -> String {
    let input = raw.unwrap_or("Parallel task").trim();
    let collapsed: String = input.split_whitespace().collect::<Vec<_>>().join(" ");
    let truncated: String = collapsed.chars().take(80).collect();
    if truncated.is_empty() {
        "Parallel task".to_string()
    } else {
        truncated
    }
}

pub fn interpolate_template(template: &str, values: &HashMap<String, String>, keep_missing: bool) -> String {
    let bytes = template.as_bytes();
    let len = bytes.len();
    let mut out = String::with_capacity(len);
    let mut i = 0;
    while i < len {
        if bytes[i] == b'{' {
            let mut j = i + 1;
            while j < len && (bytes[j].is_ascii_alphanumeric() || bytes[j] == b'_') {
                j += 1;
            }
            if j > i + 1 && j < len && bytes[j] == b'}' {
                let key = &template[i + 1..j];
                if let Some(val) = values.get(key) {
                    out.push_str(val);
                } else if let Some(val) = of_xdive(key) {
                    out.push_str(&val);
                } else if keep_missing {
                    out.push_str(&template[i..=j]);
                }
                i = j + 1;
                continue;
            }
        }
        let ch = template[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// What xDive itself puts into the command of an AI it wakes or starts.
fn of_xdive(key: &str) -> Option<String> {
    let unasked = |write: fn(&str) -> String| crate::mcp_stdio::manifest().tools.iter().filter(|tool| tool.unasked).map(|tool| write(&tool.id)).collect::<Vec<_>>().join(",");
    match key {
        // This program itself: the AI gets its tools from here.
        "xdive" => Some(env::current_exe().map_or_else(|_| "xdive-service".to_string(), |path| path.display().to_string())),
        // The tools it may use without its own program asking, as Claude Code writes them and as Codex does.
        "mcp__xdive" => Some(unasked(|tool| format!("mcp__xdive__{tool}"))),
        "xdive_tools" => Some(unasked(|tool| format!("'{tool}'"))),
        _ => None,
    }
}

/// The modality of words that another AI sends, and not the person.
pub const FROM_AN_AI: &str = "ai";

/// What another AI says, under its name: nobody may take it for the person's words.
pub fn words_of_an_ai(name: &str, text: &str) -> String {
    let (rules, _) = load_runtime_rules_and_catalog(None);
    let template = rules["message_from_an_ai"].as_str().unwrap_or("[from {name}, an AI here, not from the person] {text}");
    let name = name.replace(['[', ']', '\n'], " ").trim().to_string();
    interpolate_template(template, &HashMap::from([("name".to_string(), name), ("text".to_string(), text.to_string())]), true)
}

/// Only the voice service can put a speaker mark at the start of a line.
pub(crate) fn written_words(text: &str, modality: &str) -> String {
    if !text.trim_start().starts_with("[voice") { return text.to_string(); }
    if modality == FROM_AN_AI { words_of_an_ai("Another AI", text) } else { format!("[typed] {text}") }
}

/// How an AI sees a picture that is named in what it gets, or nothing when there is none: with xDive's own tool. Its program may open no
/// file outside of its folder, and some have no files at all.
pub fn how_to_see_it(text: &str) -> String {
    if !text.contains(crate::computer_rpc::GIVEN) {
        return String::new();
    }
    let (rules, _) = load_runtime_rules_and_catalog(None);
    rules["message_with_a_picture"].as_str().map(|words| format!("\n\n{words}")).unwrap_or_default()
}

pub fn interpolate_argv(
    template: &[String],
    values: &HashMap<String, String>,
    keep_missing: bool,
) -> Vec<String> {
    template
        .iter()
        .map(|arg| interpolate_template(arg, values, keep_missing))
        .collect()
}

pub fn apply_wait_args(argv: &[String], route: &Value, wait: bool) -> Vec<String> {
    let mut out = argv.to_vec();
    if !wait {
        return out;
    }
    if !route
        .get("supports_wait_flag")
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
    {
        return out;
    }
    let Some(raw_wait) = route.get("wait_args").and_then(|v| v.as_array()) else {
        return out;
    };
    let flags: Vec<String> = raw_wait
        .iter()
        .filter_map(|v| match v {
            Value::String(s) if !s.is_empty() => Some(s.clone()),
            _ => None,
        })
        .filter(|f| !out.contains(f))
        .collect();
    if flags.is_empty() {
        return out;
    }
    if let Some(idx) = route.get("wait_args_index").and_then(|v| v.as_i64()) {
        let pos = if idx < 0 {
            (out.len() as i64 + idx).max(0) as usize
        } else {
            (idx as usize).min(out.len())
        };
        for (offset, flag) in flags.into_iter().enumerate() {
            out.insert(pos + offset, flag);
        }
    } else {
        out.extend(flags);
    }
    out
}

pub fn resolve_catalog_path(
    catalog_path: Option<&str>,
    rules: &Value,
    tools_roots: &[PathBuf],
    project_root: Option<&Path>,
    env_catalog: Option<&str>,
    env_tool_registry: Option<&str>,
) -> Option<PathBuf> {
    if let Some(cp) = catalog_path.filter(|s| !s.trim().is_empty()) {
        let p = PathBuf::from(cp);
        return if p.is_file() { Some(p) } else { None };
    }
    let env_cat = env_catalog
        .map(String::from)
        .or_else(|| env::var("XDIVE_HARNESS_CATALOG").ok());
    if let Some(ec) = env_cat.filter(|s| !s.trim().is_empty()) {
        let p = expand_tilde(ec.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    let rel = rules
        .get("harness_catalog")
        .and_then(|v| v.as_str())
        .unwrap_or(DEFAULT_CATALOG_REL)
        .trim();
    if rel.is_empty() {
        return None;
    }
    let mut candidates: Vec<PathBuf> = Vec::new();
    for root in tools_roots {
        candidates.push(root.join(rel));
    }
    if let Some(pr) = project_root {
        candidates.push(pr.join("tools").join(rel));
    }
    let env_reg = env_tool_registry
        .map(String::from)
        .or_else(|| env::var("XDIVE_TOOL_REGISTRY").ok());
    if let Some(reg) = env_reg.filter(|s| !s.trim().is_empty()) {
        candidates.push(expand_tilde(reg.trim()).join("tools").join(rel));
    }
    // Also fallback to discovery roots (like service binary's repo/bundle)
    if let Ok(exe) = env::current_exe() {
        for anc in exe.ancestors().take(6) {
            candidates.push(anc.join("tools").join(rel));
            candidates.push(anc.join("Contents/Resources/brain/tools").join(rel));
        }
    }
    if let Ok(cwd) = env::current_dir() {
        for anc in cwd.ancestors().take(5) {
            candidates.push(anc.join("tools").join(rel));
        }
    }
    for cand in candidates {
        if cand.is_file() {
            return Some(cand);
        }
    }
    None
}

pub fn load_harness_catalog(
    catalog_path: Option<&str>,
    rules: &Value,
    tools_roots: &[PathBuf],
    project_root: Option<&Path>,
    env_catalog: Option<&str>,
    env_tool_registry: Option<&str>,
) -> Vec<Value> {
    let Some(target) = resolve_catalog_path(
        catalog_path,
        rules,
        tools_roots,
        project_root,
        env_catalog,
        env_tool_registry,
    ) else {
        if catalog_path.is_some() {
            return Vec::new();
        }
        return serde_json::from_str::<Value>(EMBEDDED_HARNESS_CATALOG_JSON)
            .ok()
            .and_then(|raw| raw.get("harnesses").and_then(|v| v.as_array()).cloned())
            .unwrap_or_default()
            .into_iter()
            .filter(|v| v.is_object())
            .collect();
    };
    let Ok(meta) = fs::metadata(&target) else {
        return Vec::new();
    };
    let Ok(mtime) = meta.modified() else {
        return Vec::new();
    };
    let key = target.to_string_lossy().into_owned();
    if catalog_path.is_none() {
        if let Ok(guard) = catalog_cache().lock() {
            if let Some(ref cached) = *guard {
                if cached.key == key && cached.mtime == mtime {
                    return cached.rows.clone();
                }
            }
        }
    }
    let rows: Vec<Value> = fs::read_to_string(&target)
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .map(|raw| {
            let items = if let Some(obj) = raw.as_object() {
                obj.get("harnesses").and_then(|v| v.as_array())
            } else {
                raw.as_array()
            };
            items
                .map(|arr| {
                    arr.iter()
                        .filter(|it| {
                            it.as_object()
                                .and_then(|o| o.get("id"))
                                .map(|id| match id {
                                    Value::String(s) => !s.is_empty(),
                                    Value::Null | Value::Bool(false) => false,
                                    _ => true,
                                })
                                .unwrap_or(false)
                        })
                        .cloned()
                        .collect()
                })
                .unwrap_or_default()
        })
        .unwrap_or_default();

    if catalog_path.is_none() {
        if let Ok(mut guard) = catalog_cache().lock() {
            *guard = Some(CatalogCache {
                key,
                mtime,
                rows: rows.clone(),
            });
        }
    }
    rows
}

fn harness_lookup_map(catalog: &[Value]) -> HashMap<String, Value> {
    let mut by_key = HashMap::new();
    for row in catalog {
        let hid = row
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_lowercase();
        if !hid.is_empty() {
            by_key.insert(hid, row.clone());
        }
        if let Some(aliases) = row.get("aliases").and_then(|v| v.as_array()) {
            for alias in aliases {
                if let Some(s) = alias.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    by_key.entry(s.to_lowercase()).or_insert_with(|| row.clone());
                }
            }
        }
    }
    by_key
}

pub(crate) fn string_list(val: Option<&Value>, trimmed: bool) -> Vec<String> {
    let Some(arr) = val.and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|v| v.as_str())
        .map(|s| if trimmed { s.trim() } else { s })
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect()
}

pub fn catalog_route_from_harness(row: &Value) -> Option<Value> {
    let hid = row.get("id").and_then(|v| v.as_str()).unwrap_or("").trim();
    let env_keys = string_list(row.get("session_env_keys"), true);
    if env_keys.is_empty() {
        return None;
    }
    let send_cmd = row
        .get("send_cmd")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
        .cloned()
        .unwrap_or_default();
    let has_send = !send_cmd.is_empty();
    let mut route = Map::new();
    route.insert("id".to_string(), Value::String(hid.to_string()));
    route.insert("harness_id".to_string(), Value::String(hid.to_string()));
    route.insert(
        "needs".to_string(),
        Value::Array(env_keys.into_iter().map(Value::String).collect()),
    );
    route.insert("run".to_string(), Value::Array(send_cmd));
    route.insert(
        "supports_wait_flag".to_string(),
        Value::Bool(
            row.get("supports_wait_flag")
                .and_then(|v| v.as_bool())
                .unwrap_or(false),
        ),
    );
    route.insert(
        "wait_args".to_string(),
        Value::Array(
            row.get("wait_args")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default(),
        ),
    );
    route.insert(
        "blocks_until_turn_complete".to_string(),
        Value::Bool(
            row.get("blocks_until_turn_complete")
                .and_then(|v| v.as_bool())
                .unwrap_or(has_send),
        ),
    );
    if let Some(idx) = row.get("wait_args_index").and_then(|v| v.as_i64()) {
        route.insert("wait_args_index".to_string(), json!(idx));
    }
    if let Some(codes) = row
        .get("ok_exit_codes")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
    {
        let parsed: Vec<Value> = codes
            .iter()
            .filter_map(|c| c.as_i64().map(|n| json!(n)))
            .collect();
        route.insert("ok_exit_codes".to_string(), Value::Array(parsed));
    }
    if let Some(steer) = row
        .get("steer_cmd")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
    {
        route.insert("steer".to_string(), Value::Array(steer.clone()));
    }
    if let Some(probe) = row.get("busy_probe").and_then(|v| v.as_object()) {
        route.insert("busy_probe".to_string(), Value::Object(probe.clone()));
    }
    if let Some(places) = row.get("answer_at").filter(|v| v.is_array()) {
        route.insert("answer_at".to_string(), places.clone());
    }
    Some(Value::Object(route))
}

pub fn catalog_spawn_from_harness(row: &Value) -> Option<Value> {
    let hid = row.get("id").and_then(|v| v.as_str()).unwrap_or("").trim();
    let spawn_cmd = row
        .get("spawn_cmd")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())?;
    if hid.is_empty() {
        return None;
    }
    let mut aliases = string_list(row.get("aliases"), true);
    let provider = row
        .get("provider")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    if !provider.is_empty()
        && !provider.eq_ignore_ascii_case(hid)
        && !aliases.iter().any(|a| a == provider)
    {
        aliases.push(provider.to_string());
    }
    let display_name = row
        .get("name")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(hid);
    Some(json!({
        "id": hid,
        "harness_id": hid,
        "aliases": aliases,
        "what_this_is": format!("Spawn a parallel {display_name} worker from canonical agent-harnesses.json."),
        "project_default": ".",
        "run": spawn_cmd,
        "fallback_binaries": row.get("spawn_fallback_binaries"),
    }))
}

pub fn all_routes(
    rules: &Value,
    catalog: &[Value],
) -> Vec<Value> {
    let by_key = harness_lookup_map(catalog);
    let mut by_needs: HashMap<Vec<String>, Value> = HashMap::new();
    for h in catalog {
        let keys = string_list(h.get("session_env_keys"), false);
        if !keys.is_empty() {
            by_needs.insert(keys, h.clone());
        }
    }

    let mut merged: Vec<Value> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut seen_needs: HashSet<Vec<String>> = HashSet::new();

    if let Some(raw_routes) = rules.get("routes").and_then(|v| v.as_array()) {
        for raw_row in raw_routes {
            let Some(orig_obj) = raw_row.as_object() else {
                continue;
            };
            let mut row = orig_obj.clone();
            let needs = string_list(row.get("needs"), false);
            let hid_key = row
                .get("harness_id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_lowercase();
            let id_key = row
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_lowercase();
            let mut matched_h = by_key
                .get(&hid_key)
                .or_else(|| by_key.get(&id_key))
                .cloned();
            if matched_h.is_none() {
                if let Some(cand) = by_needs.get(&needs) {
                    let run_bin = row
                        .get("run")
                        .and_then(|v| v.as_array())
                        .and_then(|a| a.first())
                        .and_then(|v| v.as_str())
                        .and_then(|s| Path::new(s).file_name())
                        .and_then(|n| n.to_str())
                        .unwrap_or("")
                        .to_lowercase();
                    let cand_bins: HashSet<String> = cand
                        .get("binaries")
                        .and_then(|v| v.as_array())
                        .map(|a| {
                            a.iter()
                                .filter_map(|v| v.as_str())
                                .map(|s| s.trim().to_lowercase())
                                .collect()
                        })
                        .unwrap_or_default();
                    if !run_bin.is_empty() && cand_bins.contains(&run_bin) {
                        matched_h = Some(cand.clone());
                    }
                }
            }
            if let Some(mh) = matched_h {
                if !row.contains_key("harness_id") {
                    if let Some(id_val) = mh.get("id") {
                        row.insert("harness_id".to_string(), id_val.clone());
                    }
                }
                if !row.contains_key("supports_wait_flag") {
                    if let Some(b) = mh.get("supports_wait_flag").and_then(|v| v.as_bool()) {
                        row.insert("supports_wait_flag".to_string(), Value::Bool(b));
                    }
                }
                if !row.contains_key("wait_args") {
                    if let Some(arr) = mh.get("wait_args").and_then(|v| v.as_array()) {
                        row.insert("wait_args".to_string(), Value::Array(arr.clone()));
                    }
                }
                if !row.contains_key("wait_args_index") {
                    if let Some(idx) = mh.get("wait_args_index").and_then(|v| v.as_i64()) {
                        row.insert("wait_args_index".to_string(), json!(idx));
                    }
                }
                if !row.contains_key("ok_exit_codes") {
                    if let Some(arr) = mh.get("ok_exit_codes").and_then(|v| v.as_array()) {
                        row.insert("ok_exit_codes".to_string(), Value::Array(arr.clone()));
                    }
                }
                if !row.contains_key("blocks_until_turn_complete") {
                    if let Some(b) = mh.get("blocks_until_turn_complete").and_then(|v| v.as_bool()) {
                        row.insert("blocks_until_turn_complete".to_string(), Value::Bool(b));
                    }
                }
                if !row.contains_key("steer") {
                    if let Some(arr) = mh
                        .get("steer_cmd")
                        .and_then(|v| v.as_array())
                        .filter(|a| !a.is_empty())
                    {
                        row.insert("steer".to_string(), Value::Array(arr.clone()));
                    }
                }
                if !row.contains_key("busy_probe") {
                    if let Some(obj) = mh.get("busy_probe").and_then(|v| v.as_object()) {
                        row.insert("busy_probe".to_string(), Value::Object(obj.clone()));
                    }
                }
            }
            if let Some(id_s) = row.get("id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                seen_ids.insert(id_s.to_lowercase());
            }
            if let Some(hid_s) = row.get("harness_id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                seen_ids.insert(hid_s.to_lowercase());
            }
            if !needs.is_empty() {
                seen_needs.insert(needs);
            }
            merged.push(Value::Object(row));
        }
    }

    for h in catalog {
        let hid = h
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_lowercase();
        let Some(cat_route) = catalog_route_from_harness(h) else {
            continue;
        };
        let needs = string_list(cat_route.get("needs"), false);
        if seen_ids.contains(&hid) || seen_needs.contains(&needs) {
            continue;
        }
        merged.push(cat_route);
        seen_ids.insert(hid);
        seen_needs.insert(needs);
    }

    merged
}

pub fn all_spawn_routes(rules: &Value, catalog: &[Value]) -> Vec<Value> {
    let raw_routes: Vec<Value> = match rules.get("spawn_routes").and_then(|v| v.as_array()) {
        Some(arr) if !arr.is_empty() => arr.clone(),
        _ => match rules.get("spawn") {
            Some(v) if v.is_object() => vec![v.clone()],
            _ => Vec::new(),
        },
    };

    let mut merged: Vec<Value> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    for raw in raw_routes {
        let Some(obj) = raw.as_object() else {
            continue;
        };
        let has_run = obj
            .get("run")
            .and_then(|v| v.as_array())
            .map(|a| !a.is_empty())
            .unwrap_or(false);
        if !has_run {
            continue;
        }
        for key in ["id", "harness_id"] {
            if let Some(s) = obj.get(key).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                seen_ids.insert(s.to_lowercase());
            }
        }
        merged.push(Value::Object(obj.clone()));
    }

    for h in catalog {
        let hid = h
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_lowercase();
        if hid.is_empty() || seen_ids.contains(&hid) {
            continue;
        }
        if let Some(spec) = catalog_spawn_from_harness(h) {
            merged.push(spec);
            seen_ids.insert(hid);
        }
    }

    merged
}

pub fn resolve_harness(
    harness_id_or_alias: &str,
    rules: &Value,
    catalog: &[Value],
    where_map: Option<&HashMap<String, String>>,
    project: Option<&str>,
    title: Option<&str>,
    wait: bool,
) -> Option<Value> {
    let wanted = harness_id_or_alias.trim().to_lowercase();
    if wanted.is_empty() {
        return None;
    }
    let matched = catalog.iter().find(|row| {
        let id = row
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_lowercase();
        if id == wanted {
            return true;
        }
        row.get("aliases")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter().any(|a| {
                    a.as_str()
                        .map(|s| s.trim().to_lowercase() == wanted)
                        .unwrap_or(false)
                })
            })
            .unwrap_or(false)
    })?;

    let matched_id = matched.get("id").and_then(|v| v.as_str()).unwrap_or("");
    let env_keys = string_list(matched.get("session_env_keys"), false);
    let mut send_tmpl = string_list(matched.get("send_cmd"), false);
    let spawn_tmpl = string_list(matched.get("spawn_cmd"), false);
    let mut steer_tmpl = string_list(matched.get("steer_cmd"), false);
    let mut busy_probe = matched.get("busy_probe").filter(|v| v.is_object()).cloned();

    let hid_lc = matched_id.trim().to_lowercase();
    if let Some(routes) = rules.get("routes").and_then(|v| v.as_array()) {
        for r in routes {
            let Some(ro) = r.as_object() else {
                continue;
            };
            let r_hid = ro
                .get("harness_id")
                .or_else(|| ro.get("id"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_lowercase();
            let r_needs = string_list(ro.get("needs"), false);
            if r_hid == hid_lc || (!env_keys.is_empty() && r_needs == env_keys) {
                let r_run = string_list(ro.get("run"), false);
                if !r_run.is_empty() {
                    send_tmpl = r_run;
                }
                let r_steer = string_list(ro.get("steer"), false);
                if !r_steer.is_empty() {
                    steer_tmpl = r_steer;
                }
                if let Some(bp) = ro.get("busy_probe").filter(|v| v.is_object()) {
                    busy_probe = Some(bp.clone());
                }
                break;
            }
        }
    }

    let mut vals: HashMap<String, String> = where_map.cloned().unwrap_or_default();
    if let Some(proj) = project {
        vals.entry("project".to_string())
            .or_insert_with(|| proj.to_string());
    }
    vals.entry("title".to_string())
        .or_insert_with(|| collapse_whitespace_title(title));

    let has_where = where_map.map(|m| !m.is_empty()).unwrap_or(false);
    let send_cmd = if !send_tmpl.is_empty() {
        let base = if has_where {
            interpolate_argv(&send_tmpl, &vals, true)
        } else {
            send_tmpl
        };
        Some(apply_wait_args(&base, matched, wait))
    } else {
        None
    };

    let spawn_cmd = if !spawn_tmpl.is_empty() {
        Some(if project.is_some() {
            interpolate_argv(&spawn_tmpl, &vals, true)
        } else {
            spawn_tmpl
        })
    } else {
        None
    };

    let steer_cmd = if !steer_tmpl.is_empty() {
        Some(if has_where {
            interpolate_argv(&steer_tmpl, &vals, true)
        } else {
            steer_tmpl
        })
    } else {
        None
    };

    let ok_exit_codes: Vec<Value> = matched
        .get("ok_exit_codes")
        .and_then(|v| v.as_array())
        .filter(|a| !a.is_empty())
        .cloned()
        .unwrap_or_else(|| vec![json!(0)]);

    Some(json!({
        "id": matched_id,
        "name": matched.get("name").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or(matched_id),
        "provider": matched.get("provider").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or(matched_id),
        "category": matched.get("category").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).unwrap_or("protocol"),
        "protocols": matched.get("protocols").and_then(|v| v.as_array()).cloned().unwrap_or_default(),
        "aliases": matched.get("aliases").and_then(|v| v.as_array()).cloned().unwrap_or_default(),
        "session_env_keys": env_keys,
        "send_cmd": send_cmd,
        "spawn_cmd": spawn_cmd,
        "steer_cmd": steer_cmd,
        "busy_probe": busy_probe,
        "supports_wait_flag": matched.get("supports_wait_flag").and_then(|v| v.as_bool()).unwrap_or(false),
        "wait_args": matched.get("wait_args").and_then(|v| v.as_array()).cloned().unwrap_or_default(),
        "wait_args_index": matched.get("wait_args_index").cloned().unwrap_or(Value::Null),
        "ok_exit_codes": ok_exit_codes,
        "blocks_until_turn_complete": matched.get("blocks_until_turn_complete").and_then(|v| v.as_bool()).unwrap_or(false),
        "default_socket_env": matched.get("default_socket_env").cloned().unwrap_or(Value::Null),
    }))
}

pub fn list_harness_dispatch_specs(rules: &Value, catalog: &[Value]) -> Vec<Value> {
    catalog
        .iter()
        .filter_map(|row| {
            let id = row.get("id").and_then(|v| v.as_str())?;
            resolve_harness(id, rules, catalog, None, None, None, true)
        })
        .collect()
}

pub fn needs_keys(rules: &Value, catalog: &[Value]) -> Vec<String> {
    let mut seen: Vec<String> = Vec::new();
    for row in all_routes(rules, catalog) {
        for name in string_list(row.get("needs"), false) {
            if !seen.contains(&name) {
                seen.push(name);
            }
        }
    }
    seen
}

/// What a program's environment says about the chat it runs in: every word that a route needs or that an AI's row names.
pub fn where_of(env_map: &Map<String, Value>, rules: &Value, catalog: &[Value]) -> Map<String, Value> {
    let mut names = needs_keys(rules, catalog);
    names.extend(catalog.iter().flat_map(|row| string_list(row.get("session_env_keys"), false)));
    names.sort();
    names.dedup();
    let mut out = Map::new();
    for n in names {
        if let Some(val) = env_map.get(&n).and_then(|v| v.as_str()) {
            if is_safe_id(val) {
                out.insert(n, Value::String(val.to_string()));
            }
        }
    }
    // A program can call its chat by more than one word. The first in its row is the one it goes by here.
    for words in catalog.iter().filter_map(|row| row["session_env_keys"].as_array()) {
        let said = words.iter().find_map(|word| out.get(word.as_str()?).cloned());
        if let (Some(first), Some(said)) = (words.first().and_then(Value::as_str), said) {
            out.insert(first.to_string(), said);
        }
    }
    out
}

pub fn where_for_actor(
    existing_where: Option<&Value>,
    session_id: Option<&str>,
    harness_id: Option<&str>,
    provider: Option<&str>,
    rules: &Value,
    catalog: &[Value],
) -> Map<String, Value> {
    let cleaned = clean_where(existing_where);
    if !cleaned.is_empty() {
        return cleaned;
    }
    let Some(sid) = session_id else {
        return Map::new();
    };
    if !is_safe_id(sid) {
        return Map::new();
    }
    for cand in [harness_id, provider].into_iter().flatten() {
        let trimmed = cand.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(spec) = resolve_harness(trimmed, rules, catalog, None, None, None, true) {
            if let Some(first_key) = spec
                .get("session_env_keys")
                .and_then(|v| v.as_array())
                .and_then(|a| a.first())
                .and_then(|v| v.as_str())
            {
                let mut out = Map::new();
                out.insert(first_key.to_string(), Value::String(sid.to_string()));
                return out;
            }
        }
    }
    Map::new()
}

/// Where the programs that come with the service are: beside it. A test runs from a folder of its own, further inside.
pub(crate) fn own_program_dirs() -> Vec<PathBuf> {
    let Ok(exe) = env::current_exe() else { return Vec::new() };
    let exe = fs::canonicalize(&exe).unwrap_or(exe);
    let mut dirs: Vec<PathBuf> = exe.parent().map(PathBuf::from).into_iter().collect();
    if let Some(built) = built_beside(&exe) {
        dirs.push(built.to_path_buf());
        // The build folder can be set apart from the one the finished programs go to.
        #[cfg(test)]
        dirs.extend(["debug", "release"].map(|profile| Path::new(env!("CARGO_MANIFEST_DIR")).join("target").join(profile)));
    }
    dirs
}

/// The folder of the finished programs for a test at `exe`: `<it>/deps/test`, and with newer build tools `<it>/build/<package>/<hash>/out/test`.
fn built_beside(exe: &Path) -> Option<&Path> {
    let dir = exe.parent()?;
    if dir.ends_with("deps") { return dir.parent(); }
    let build = dir.ends_with("out").then(|| dir.ancestors().nth(3))??;
    build.ends_with("build").then(|| build.parent())?
}

pub fn search_path(path_env: Option<&str>, rules: &Value) -> String {
    let base_path = path_env
        .map(String::from)
        .unwrap_or_else(|| env::var("PATH").unwrap_or_default());
    let mut raw_entries: Vec<String> = vec![base_path];
    if let Some(arr) = rules.get("search_path").and_then(|v| v.as_array()) {
        for item in arr {
            if let Some(s) = item.as_str() {
                raw_entries.push(expand_tilde(s).to_string_lossy().into_owned());
            }
        }
    }
    raw_entries.extend(own_program_dirs().iter().map(|dir| dir.to_string_lossy().into_owned()));
    // Always include standard user & Homebrew binary locations so Finder/LaunchServices
    // launches (PATH=/usr/bin:/bin:/usr/sbin:/sbin) still find agy, t3, claude, codex, etc.
    for fallback in ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] {
        raw_entries.push(expand_tilde(fallback).to_string_lossy().into_owned());
    }
    let mut parts: Vec<String> = Vec::new();
    for raw in raw_entries {
        for entry in raw.split(':') {
            if !entry.is_empty() && !parts.iter().any(|p| p == entry) {
                parts.push(entry.to_string());
            }
        }
    }
    parts.join(":")
}

pub(crate) fn which_program(
    cmd: &str,
    search_path_str: &str,
    which_overrides: Option<&Map<String, Value>>,
) -> Option<String> {
    if let Some(overrides) = which_overrides {
        if let Some(val) = overrides.get(cmd) {
            return val.as_str().map(String::from);
        }
    }
    if cmd.is_empty() {
        return None;
    }
    if cmd.contains('/') {
        let p = Path::new(cmd);
        return if is_executable_file(p) {
            Some(cmd.to_string())
        } else {
            None
        };
    }
    for dir in search_path_str.split(':') {
        if dir.is_empty() {
            continue;
        }
        let cand = Path::new(dir).join(cmd);
        if is_executable_file(&cand) {
            return Some(cand.to_string_lossy().into_owned());
        }
    }
    None
}

fn json_map_to_string_map(obj: &Map<String, Value>) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for (k, v) in obj {
        if let Some(s) = v.as_str() {
            out.insert(k.clone(), s.to_string());
        }
    }
    out
}

pub fn route_for(
    where_obj: &Map<String, Value>,
    rules: &Value,
    catalog: &[Value],
    require_binary: bool,
    path_env: Option<&str>,
    which_overrides: Option<&Map<String, Value>>,
) -> Option<Value> {
    if where_obj.is_empty() {
        return None;
    }
    let sp = if require_binary {
        Some(search_path(path_env, rules))
    } else {
        None
    };
    for row in all_routes(rules, catalog) {
        let needs = string_list(row.get("needs"), false);
        if needs.is_empty() || !needs.iter().all(|n| where_obj.contains_key(n)) {
            continue;
        }
        if require_binary {
            let run_spec = string_list(row.get("run"), false);
            if run_spec.is_empty() {
                continue;
            }
            if which_program(&run_spec[0], sp.as_deref().unwrap_or(""), which_overrides).is_none() {
                continue;
            }
        }
        return Some(row);
    }
    None
}

pub fn resolve_command(
    where_obj: &Map<String, Value>,
    rules: &Value,
    catalog: &[Value],
    wait: bool,
    path_env: Option<&str>,
    which_overrides: Option<&Map<String, Value>>,
) -> Option<Vec<String>> {
    if where_obj.is_empty() {
        return None;
    }
    let sp = search_path(path_env, rules);
    let where_str = json_map_to_string_map(where_obj);
    for row in all_routes(rules, catalog) {
        let needs = string_list(row.get("needs"), false);
        let run_spec = string_list(row.get("run"), false);
        if needs.is_empty() || run_spec.is_empty() {
            continue;
        }
        if !needs.iter().all(|n| where_obj.contains_key(n)) {
            continue;
        }
        let Some(program) = which_program(&run_spec[0], &sp, which_overrides) else {
            continue;
        };
        let mut argv = vec![program];
        argv.extend(interpolate_argv(&run_spec[1..], &where_str, true));
        return Some(apply_wait_args(&argv, &row, wait));
    }
    None
}

/// The other commands of a chat's row: `steer` tells it something while it works, and `anew` begins it again under its own name
/// when its app has thrown it away.
pub fn resolve_other_command(
    what: &str,
    where_obj: &Map<String, Value>,
    rules: &Value,
    catalog: &[Value],
    path_env: Option<&str>,
    which_overrides: Option<&Map<String, Value>>,
) -> Option<Vec<String>> {
    if where_obj.is_empty() {
        return None;
    }
    let sp = search_path(path_env, rules);
    let where_str = json_map_to_string_map(where_obj);
    for row in all_routes(rules, catalog) {
        let needs = string_list(row.get("needs"), false);
        if needs.is_empty() || !needs.iter().all(|n| where_obj.contains_key(n)) {
            continue;
        }
        let spec = string_list(row.get(what), false);
        if spec.is_empty() {
            return None;
        }
        let program = which_program(&spec[0], &sp, which_overrides)?;
        let mut argv = vec![program];
        argv.extend(interpolate_argv(&spec[1..], &where_str, true));
        return Some(argv);
    }
    None
}

pub fn resolve_busy_probe_command(
    where_obj: &Map<String, Value>,
    rules: &Value,
    catalog: &[Value],
    path_env: Option<&str>,
    which_overrides: Option<&Map<String, Value>>,
) -> Option<(Vec<String>, Value)> {
    if where_obj.is_empty() {
        return None;
    }
    let row = route_for(where_obj, rules, catalog, false, path_env, which_overrides)?;
    let probe = row.get("busy_probe").filter(|v| v.is_object())?;
    if probe.get("kind").and_then(|v| v.as_str()) != Some("command") {
        return None;
    }
    let cmd = string_list(probe.get("cmd"), false);
    if cmd.is_empty() {
        return None;
    }
    let sp = search_path(path_env, rules);
    let program = which_program(&cmd[0], &sp, which_overrides)?;
    let where_str = json_map_to_string_map(where_obj);
    let mut argv = vec![program];
    argv.extend(interpolate_argv(&cmd[1..], &where_str, false));
    Some((argv, probe.clone()))
}

#[allow(clippy::too_many_arguments)]
pub fn resolve_spawn_command(
    rules: &Value,
    catalog: &[Value],
    project: Option<&str>,
    title: Option<&str>,
    harness: Option<&str>,
    project_root: Option<&str>,
    env_spawn_harness: Option<&str>,
    env_spawn_project: Option<&str>,
    path_env: Option<&str>,
    which_overrides: Option<&Map<String, Value>>,
) -> Option<Vec<String>> {
    let routes = all_spawn_routes(rules, catalog);
    if routes.is_empty() {
        return None;
    }
    let wanted = harness
        .filter(|s| !s.trim().is_empty())
        .or_else(|| env_spawn_harness.filter(|s| !s.trim().is_empty()))
        .unwrap_or("")
        .trim()
        .to_lowercase();

    let mut ordered: Vec<Value> = routes
        .into_iter()
        .filter(|r| {
            r.get("run")
                .and_then(|v| v.as_array())
                .map(|a| !a.is_empty())
                .unwrap_or(false)
        })
        .collect();

    if !wanted.is_empty() {
        let exact: Vec<Value> = ordered
            .into_iter()
            .filter(|r| {
                let id = r.get("id").and_then(|v| v.as_str()).unwrap_or("").trim().to_lowercase();
                let hid = r.get("harness_id").and_then(|v| v.as_str()).unwrap_or("").trim().to_lowercase();
                if id == wanted || hid == wanted {
                    return true;
                }
                r.get("aliases")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter().any(|a| {
                            a.as_str()
                                .map(|s| s.trim().to_lowercase() == wanted)
                                .unwrap_or(false)
                        })
                    })
                    .unwrap_or(false)
            })
            .collect();
        if exact.is_empty() {
            return None;
        }
        ordered = exact;
    }

    let sp = search_path(path_env, rules);
    let safe_title = collapse_whitespace_title(title);

    for spec in ordered {
        let run_spec = string_list(spec.get("run"), false);
        if run_spec.is_empty() {
            continue;
        }
        let fallback = string_list(spec.get("fallback_binaries"), false);
        let Some(program) = std::iter::once(&run_spec[0]).chain(&fallback).find_map(|bin| which_program(bin, &sp, which_overrides)) else {
            continue;
        };
        let is_t3 = spec
            .get("id")
            .and_then(|v| v.as_str())
            .is_some_and(|s| s.eq_ignore_ascii_case("t3-code"))
            || spec
                .get("harness_id")
                .and_then(|v| v.as_str())
                .is_some_and(|s| s.eq_ignore_ascii_case("t3-code"));
        let t3_scratch_fallback = is_t3
            .then(|| {
                std::env::var_os("HOME")
                    .map(PathBuf::from)
                    .map(|h| h.join(".t3").join("scratch"))
                    .filter(|p| p.is_dir())
                    .map(|p| p.to_string_lossy().into_owned())
            })
            .flatten();
        let proj = env_spawn_project
            .filter(|s| !s.is_empty())
            .or_else(|| project.filter(|s| !s.is_empty()))
            .or_else(|| spec.get("project_default").and_then(|v| v.as_str()).filter(|s| !s.is_empty()))
            .or(project_root)
            .or(t3_scratch_fallback.as_deref())
            .unwrap_or(".");
        let mut vals = HashMap::new();
        vals.insert("project".to_string(), proj.to_string());
        vals.insert("title".to_string(), safe_title.clone());
        let mut argv = vec![program];
        argv.extend(interpolate_argv(&run_spec[1..], &vals, false));
        return Some(argv);
    }
    None
}

// ------------------------------------------------------------------ Seeds & Message Formatting

pub fn parse_bool_env(raw: Option<&str>) -> Option<bool> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() {
        return None;
    }
    match trimmed.to_lowercase().as_str() {
        "1" | "true" | "yes" | "on" => Some(true),
        "0" | "false" | "no" | "off" => Some(false),
        _ => None,
    }
}

pub fn seeds_enabled(
    include_seeds: Option<bool>,
    env_wake_seeds: Option<&str>,
    profile: Option<&Value>,
    rules: &Value,
) -> bool {
    if let Some(flag) = include_seeds {
        return flag;
    }
    if let Some(env_flag) = parse_bool_env(env_wake_seeds) {
        return env_flag;
    }
    if let Some(p) = profile.and_then(|v| v.as_object()) {
        if let Some(b) = p.get("wake_seeds").and_then(|v| v.as_bool()) {
            return b;
        }
        if let Some(b) = p
            .get("wake")
            .and_then(|v| v.as_object())
            .and_then(|w| w.get("seeds_enabled"))
            .and_then(|v| v.as_bool())
        {
            return b;
        }
    }
    rules
        .get("seeds")
        .and_then(|v| v.as_object())
        .and_then(|s| s.get("enabled"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
}

pub fn include_metadata(
    env_include_metadata: Option<&str>,
    profile: Option<&Value>,
    rules: &Value,
) -> bool {
    if let Some(env_flag) = parse_bool_env(env_include_metadata) {
        return env_flag;
    }
    if let Some(b) = profile
        .and_then(|v| v.as_object())
        .and_then(|p| p.get("wake"))
        .and_then(|v| v.as_object())
        .and_then(|w| w.get("include_metadata"))
        .and_then(|v| v.as_bool())
    {
        return b;
    }
    rules
        .get("include_metadata")
        .and_then(|v| v.as_bool())
        .unwrap_or(false)
}

pub fn short_heard_at(heard_at: &str) -> String {
    let raw = heard_at.trim();
    if let Some((_, after_t)) = raw.split_once('T') {
        let mut time_part = after_t;
        for sep in ['+', '-', 'Z', '.'] {
            if let Some((before, _)) = time_part.split_once(sep) {
                time_part = before;
            }
        }
        if !time_part.is_empty() {
            return time_part.to_string();
        }
    }
    raw.to_string()
}

pub fn compact_block(
    block: &str,
    limit: usize,
    text_limit: usize,
    include_read_instruction: bool,
) -> String {
    let mut out: Vec<String> = Vec::new();
    let mut row_count = 0usize;
    for raw_line in block.lines() {
        let mut line = raw_line.trim().to_string();
        if line.is_empty() {
            continue;
        }
        if !include_read_instruction
            && (line.contains("SEEDS-READ:")
                || line.starts_with("Before you state what was decided"))
        {
            continue;
        }
        if line.starts_with("- ") {
            if row_count >= limit {
                continue;
            }
            row_count += 1;
            if line.chars().count() > text_limit + 40 {
                let prefix: String = line.chars().take(text_limit + 39).collect();
                line = format!("{}…", prefix.trim_end());
            }
        }
        out.push(line);
    }
    out.join("\n")
}

pub fn format_brief_block(
    rows: &[Value],
    text_limit: usize,
    include_read_instruction: bool,
) -> String {
    let mut lines: Vec<String> = vec![format!(
        "Newest shared seeds about this line ({} rows, newest first; the person's own words):",
        rows.len()
    )];
    for row in rows {
        let id = row.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let at_label = row
            .get("cst_at")
            .or_else(|| row.get("at"))
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let words = row.get("words").and_then(|v| v.as_str()).unwrap_or("");
        let collapsed: String = words.split_whitespace().collect::<Vec<_>>().join(" ");
        let clipped: String = collapsed.chars().take(text_limit).collect();
        lines.push(format!("- {id} | {at_label} | {clipped}"));
    }
    if rows.is_empty() {
        lines.push("- (no seed matches this line's words)".to_string());
    }
    if include_read_instruction {
        lines.push(SEEDS_READ_INSTRUCTION.to_string());
    }
    lines.join("\n")
}

fn collapse_triple_newlines(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut run = 0usize;
    for ch in s.chars() {
        if ch == '\n' {
            run += 1;
            if run <= 2 {
                out.push(ch);
            }
        } else {
            run = 0;
            out.push(ch);
        }
    }
    out.trim().to_string()
}

#[allow(clippy::too_many_arguments)]
pub fn format_wake_message(
    heard: &Value,
    name: &str,
    include_seeds: Option<bool>,
    profile: Option<&Value>,
    env_wake_seeds: Option<&str>,
    env_include_metadata: Option<&str>,
    rules: &Value,
    seed_block_raw: Option<&str>,
) -> Value {
    let modality = heard["modality"].as_str().unwrap_or("text");
    let text = heard["text"].as_str().unwrap_or_default();
    let text = if modality == "voice" { text.trim().to_string() } else { written_words(text, modality) };
    let heard_at = heard
        .get("heard_at")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim();
    let heard_at_short = short_heard_at(heard_at);
    let with_meta = include_metadata(env_include_metadata, profile, rules);
    let template = if modality != "voice" {
        "{text}"
    } else if heard["answers_aloud"] == true {
        // In the middle of its work an AI writes for nobody's ears: only what it says itself is heard at once.
        rules["message_answered_aloud"].as_str().filter(|s| !s.is_empty()).unwrap_or("[voice · {speaker}] {text}")
    } else if with_meta && !heard_at_short.is_empty() {
        rules
            .get("message_with_metadata")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("[voice · {speaker} · {heard_at_short}] {text}")
    } else {
        rules
            .get("message")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("[voice · {speaker}] {text}")
    };

    let want_seeds = seeds_enabled(include_seeds, env_wake_seeds, profile, rules);
    let seeds_cfg = rules.get("seeds").and_then(|v| v.as_object());
    let mode = seeds_cfg
        .and_then(|s| s.get("mode"))
        .and_then(|v| v.as_str())
        .unwrap_or("compact")
        .trim()
        .to_lowercase();
    let limit = seeds_cfg
        .and_then(|s| s.get("limit"))
        .and_then(|v| v.as_u64())
        .unwrap_or(5) as usize;
    let compact_text_limit = seeds_cfg
        .and_then(|s| s.get("compact_text_limit"))
        .and_then(|v| v.as_u64())
        .unwrap_or(120) as usize;
    let include_instr = seeds_cfg
        .and_then(|s| s.get("include_read_instruction"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false);

    let seed_text = if !want_seeds {
        String::new()
    } else if mode == "reference" {
        "(Context: shared seeds available via tool read-the-newest-seeds-about-a-subject)".to_string()
    } else if let Some(raw_block) = seed_block_raw {
        if mode == "full" {
            raw_block.to_string()
        } else {
            compact_block(raw_block, limit, compact_text_limit, include_instr)
        }
    } else {
        // Tell caller to fetch raw seeds_block with these exact parameters, then re-invoke.
        return json!({
            "ok": true,
            "needs_seeds_block": true,
            "text": text,
            "mode": mode,
            "limit": limit,
            "text_limit": if mode == "full" { DEFAULT_BRIEF_TEXT_LIMIT } else { compact_text_limit },
            "include_read_instruction": if mode == "full" { true } else { include_instr },
        });
    };

    let mut vals = HashMap::new();
    vals.insert("text".to_string(), text);
    vals.insert("speaker".into(), crate::voice::speaker_gate::Speaker::label(&heard["speaker"]));
    vals.insert("heard_at".to_string(), heard_at.to_string());
    vals.insert("heard_at_short".to_string(), heard_at_short);
    vals.insert("name".to_string(), name.to_string());
    vals.insert("seeds".to_string(), seed_text.clone());

    let mut rendered = interpolate_template(template, &vals, true);
    if !seed_text.is_empty() && !template.contains("{seeds}") {
        rendered = format!("{rendered}\n\n{seed_text}");
    }
    if modality == "voice" { rendered = collapse_triple_newlines(&rendered); }
    json!({
        "ok": true,
        "needs_seeds_block": false,
        "message": rendered,
    })
}

// ------------------------------------------------------------------ FFI & Service Dispatcher

fn extract_tools_roots(req: &Value) -> Vec<PathBuf> {
    req.get("tools_roots")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .map(PathBuf::from)
                .collect()
        })
        .unwrap_or_default()
}

pub(crate) fn load_default_rules() -> Value {
    load_default_rules_in(None)
}

pub(crate) fn load_default_rules_in(data_dir: Option<&Path>) -> Value {
    if let Ok(override_path) = env::var("XDIVE_WAKE_RULES") {
        let p = PathBuf::from(override_path.trim());
        if let Ok(raw) = fs::read_to_string(&p) {
            if let Ok(v) = serde_json::from_str(&raw) {
                return v;
            }
        }
    }
    if let Some(dir) = data_dir {
        let p = dir.join("wake.json");
        if let Ok(raw) = fs::read_to_string(&p) {
            if let Ok(v) = serde_json::from_str(&raw) {
                return v;
            }
        }
    }
    serde_json::from_str(EMBEDDED_WAKE_RULES_JSON).unwrap_or_else(|_| json!({}))
}

fn req_rules(req: &Value) -> Value {
    req.get("rules")
        .filter(|v| v.is_object())
        .cloned()
        .unwrap_or_else(load_default_rules)
}

fn req_catalog(req: &Value, rules: &Value, tools_roots: &[PathBuf], project_root: Option<&Path>) -> Vec<Value> {
    let catalog_path = req.get("catalog_path").and_then(|v| v.as_str());
    let env_catalog = req.get("env_catalog").and_then(|v| v.as_str());
    let env_reg = req.get("env_tool_registry").and_then(|v| v.as_str());
    load_harness_catalog(catalog_path, rules, tools_roots, project_root, env_catalog, env_reg)
}

// ------------------------------------------------------------------ Spawn Registry & Probe Cache

#[derive(Debug, Clone)]
struct SpawnEntry {
    spawn_id: String,
    actor: String,
    harness: Option<String>,
    pid: Option<i64>,
    status: String,
    thread_id: Option<String>,
    error: Option<String>,
    started_at_ms: i64,
    finished_at_ms: Option<i64>,
}

impl SpawnEntry {
    fn snapshot(&self) -> Value {
        json!({
            "spawn_id": self.spawn_id,
            "actor": self.actor,
            "harness": self.harness,
            "pid": self.pid,
            "status": self.status,
            "thread_id": self.thread_id,
            "error": self.error,
            "started_at_ms": self.started_at_ms,
            "finished_at_ms": self.finished_at_ms,
        })
    }

    fn is_live(&self) -> bool {
        self.status == "starting" || self.status == "running"
    }
}

static ACTIVE_SPAWNS: OnceLock<Mutex<Vec<SpawnEntry>>> = OnceLock::new();
static PROBE_CACHE: OnceLock<Mutex<HashMap<String, (f64, bool)>>> = OnceLock::new();

pub fn spawn_register(
    spawn_id: String,
    actor: String,
    harness: Option<String>,
    started_at_ms: i64,
) -> Value {
    let entry = SpawnEntry {
        spawn_id: spawn_id.clone(),
        actor: if actor.is_empty() { spawn_id } else { actor },
        harness,
        pid: None,
        status: "starting".to_string(),
        thread_id: None,
        error: None,
        started_at_ms,
        finished_at_ms: None,
    };
    let snap = entry.snapshot();
    let store = ACTIVE_SPAWNS.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(mut guard) = store.lock() {
        guard.retain(|e| e.spawn_id != entry.spawn_id);
        guard.push(entry);
    }
    snap
}

pub fn spawn_update(
    spawn_id: &str,
    pid: Option<i64>,
    status: Option<&str>,
    thread_id: Option<&str>,
    error: Option<&str>,
    finished_at_ms: Option<i64>,
) -> Option<Value> {
    let store = ACTIVE_SPAWNS.get_or_init(|| Mutex::new(Vec::new()));
    let mut guard = store.lock().ok()?;
    let entry = guard.iter_mut().find(|e| e.spawn_id == spawn_id)?;
    if let Some(p) = pid {
        entry.pid = Some(p);
    }
    if let Some(st) = status {
        entry.status = st.to_string();
    }
    if let Some(tid) = thread_id {
        entry.thread_id = Some(tid.to_string());
    }
    if let Some(err) = error {
        entry.error = Some(err.to_string());
    }
    if let Some(fin) = finished_at_ms {
        entry.finished_at_ms = Some(fin);
    }
    Some(entry.snapshot())
}

pub fn list_active_spawns(include_finished: bool) -> Vec<Value> {
    let store = ACTIVE_SPAWNS.get_or_init(|| Mutex::new(Vec::new()));
    let Ok(guard) = store.lock() else {
        return Vec::new();
    };
    guard
        .iter()
        .filter(|e| include_finished || e.is_live())
        .map(SpawnEntry::snapshot)
        .collect()
}

pub fn reset_active_spawns() {
    if let Some(store) = ACTIVE_SPAWNS.get() {
        if let Ok(mut guard) = store.lock() {
            guard.clear();
        }
    }
    if let Some(cache) = PROBE_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            guard.clear();
        }
    }
}

pub fn spawn_actor_is_busy(chat: &str) -> bool {
    let Some(store) = ACTIVE_SPAWNS.get() else {
        return false;
    };
    let Ok(guard) = store.lock() else {
        return false;
    };
    guard.iter().any(|e| e.actor == chat && e.is_live())
}

pub fn probe_cache_get(key: &str, now_s: f64, ttl_s: f64) -> Option<bool> {
    if ttl_s <= 0.0 {
        return None;
    }
    let cache = PROBE_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let guard = cache.lock().ok()?;
    let (ts, verdict) = guard.get(key)?;
    if (now_s - *ts) < ttl_s {
        Some(*verdict)
    } else {
        None
    }
}

pub fn probe_cache_put(key: String, now_s: f64, verdict: bool) {
    let cache = PROBE_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(mut guard) = cache.lock() {
        guard.insert(key, (now_s, verdict));
    }
}

pub fn dispatch_wake_op(op: &str, req: &Value) -> Option<Value> {
    let tools_roots = extract_tools_roots(req);
    let project_root_str = req.get("project_root").and_then(|v| v.as_str());
    let project_root = project_root_str.map(Path::new);

    match op {
        "wake_catalog_path" => {
            let rules = req_rules(req);
            let p = resolve_catalog_path(
                req.get("catalog_path").and_then(|v| v.as_str()),
                &rules,
                &tools_roots,
                project_root,
                req.get("env_catalog").and_then(|v| v.as_str()),
                req.get("env_tool_registry").and_then(|v| v.as_str()),
            );
            Some(json!({
                "ok": true,
                "path": p.map(|pb| pb.to_string_lossy().into_owned()),
            }))
        }
        "wake_load_harness_catalog" => {
            let rules = req_rules(req);
            let rows = req_catalog(req, &rules, &tools_roots, project_root);
            Some(json!({ "ok": true, "harnesses": rows }))
        }
        "wake_all_routes" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            Some(json!({ "ok": true, "routes": all_routes(&rules, &catalog) }))
        }
        "wake_all_spawn_routes" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            Some(json!({ "ok": true, "spawn_routes": all_spawn_routes(&rules, &catalog) }))
        }
        "wake_resolve_harness" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            let harness = req
                .get("harness")
                .or_else(|| req.get("harness_id"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let where_map = req
                .get("where")
                .and_then(|v| v.as_object())
                .map(json_map_to_string_map);
            let project = req.get("project").and_then(|v| v.as_str());
            let title = req.get("title").and_then(|v| v.as_str());
            let wait = req.get("wait").and_then(|v| v.as_bool()).unwrap_or(true);
            let spec = resolve_harness(
                harness,
                &rules,
                &catalog,
                where_map.as_ref(),
                project,
                title,
                wait,
            );
            Some(json!({ "ok": true, "spec": spec }))
        }
        "wake_list_harness_dispatch_specs" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            Some(json!({
                "ok": true,
                "specs": list_harness_dispatch_specs(&rules, &catalog),
            }))
        }
        "wake_needs_keys" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            Some(json!({ "ok": true, "keys": needs_keys(&rules, &catalog) }))
        }
        "wake_clean_where" => {
            Some(json!({ "ok": true, "where": clean_where(req.get("where")) }))
        }
        "wake_where_of" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            let env_obj = req
                .get("env")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            Some(json!({
                "ok": true,
                "where": where_of(&env_obj, &rules, &catalog),
            }))
        }
        "wake_where_for_actor" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            let out = where_for_actor(
                req.get("where"),
                req.get("session_id").and_then(|v| v.as_str()),
                req.get("harness_id").and_then(|v| v.as_str()),
                req.get("provider").and_then(|v| v.as_str()),
                &rules,
                &catalog,
            );
            Some(json!({ "ok": true, "where": out }))
        }
        "wake_search_path" => {
            let rules = req_rules(req);
            let path_env = req.get("path_env").and_then(|v| v.as_str());
            Some(json!({ "ok": true, "path": search_path(path_env, &rules) }))
        }
        "wake_apply_wait_args" => {
            let argv = string_list(req.get("argv"), false);
            let route = req.get("route").unwrap_or(&Value::Null);
            let wait = req.get("wait").and_then(|v| v.as_bool()).unwrap_or(true);
            Some(json!({ "ok": true, "argv": apply_wait_args(&argv, route, wait) }))
        }
        "wake_route_for" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            let where_obj = req
                .get("where")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let require_binary = req
                .get("require_binary")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let path_env = req.get("path_env").and_then(|v| v.as_str());
            let overrides = req.get("which_overrides").and_then(|v| v.as_object());
            Some(json!({
                "ok": true,
                "route": route_for(&where_obj, &rules, &catalog, require_binary, path_env, overrides),
            }))
        }
        "wake_command" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            let where_obj = req
                .get("where")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let wait = req.get("wait").and_then(|v| v.as_bool()).unwrap_or(true);
            let path_env = req.get("path_env").and_then(|v| v.as_str());
            let overrides = req.get("which_overrides").and_then(|v| v.as_object());
            Some(json!({
                "ok": true,
                "argv": resolve_command(&where_obj, &rules, &catalog, wait, path_env, overrides),
            }))
        }
        "wake_steer_command" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            let where_obj = req
                .get("where")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let path_env = req.get("path_env").and_then(|v| v.as_str());
            let overrides = req.get("which_overrides").and_then(|v| v.as_object());
            Some(json!({
                "ok": true,
                "argv": resolve_other_command("steer", &where_obj, &rules, &catalog, path_env, overrides),
            }))
        }
        "wake_busy_probe_command" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            let where_obj = req
                .get("where")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let path_env = req.get("path_env").and_then(|v| v.as_str());
            let overrides = req.get("which_overrides").and_then(|v| v.as_object());
            match resolve_busy_probe_command(&where_obj, &rules, &catalog, path_env, overrides) {
                Some((argv, probe)) => Some(json!({ "ok": true, "argv": argv, "probe": probe })),
                None => Some(json!({ "ok": true, "argv": Value::Null, "probe": Value::Null })),
            }
        }
        "wake_spawn_command" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            let argv = resolve_spawn_command(
                &rules,
                &catalog,
                req.get("project").and_then(|v| v.as_str()),
                req.get("title").and_then(|v| v.as_str()),
                req.get("harness").and_then(|v| v.as_str()),
                project_root_str,
                req.get("env_spawn_harness").and_then(|v| v.as_str()),
                req.get("env_spawn_project").and_then(|v| v.as_str()),
                req.get("path_env").and_then(|v| v.as_str()),
                req.get("which_overrides").and_then(|v| v.as_object()),
            );
            Some(json!({ "ok": true, "argv": argv }))
        }
        "wake_seeds_enabled" => {
            let rules = req_rules(req);
            let enabled = seeds_enabled(
                req.get("include_seeds").and_then(|v| v.as_bool()),
                req.get("env_wake_seeds").and_then(|v| v.as_str()),
                req.get("profile"),
                &rules,
            );
            Some(json!({ "ok": true, "enabled": enabled }))
        }
        "wake_include_metadata" => {
            let rules = req_rules(req);
            let enabled = include_metadata(
                req.get("env_include_metadata").and_then(|v| v.as_str()),
                req.get("profile"),
                &rules,
            );
            Some(json!({ "ok": true, "enabled": enabled }))
        }
        "wake_short_heard_at" => {
            let heard_at = req.get("heard_at").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "short": short_heard_at(heard_at) }))
        }
        "wake_compact_block" => {
            let block = req.get("block").and_then(|v| v.as_str()).unwrap_or("");
            let limit = req.get("limit").and_then(|v| v.as_u64()).unwrap_or(5) as usize;
            let text_limit = req
                .get("text_limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(DEFAULT_BRIEF_TEXT_LIMIT as u64) as usize;
            let include_instr = req
                .get("include_read_instruction")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            Some(json!({
                "ok": true,
                "block": compact_block(block, limit, text_limit, include_instr),
            }))
        }
        "wake_format_brief_block" => {
            let rows = req
                .get("rows")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            let text_limit = req
                .get("text_limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(DEFAULT_BRIEF_TEXT_LIMIT as u64) as usize;
            let include_instr = req
                .get("include_read_instruction")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            Some(json!({
                "ok": true,
                "block": format_brief_block(&rows, text_limit, include_instr),
            }))
        }
        "wake_message" => {
            let rules = req_rules(req);
            let mut heard = req["heard"].clone();
            if let Some(fields) = heard.as_object_mut() { fields.remove("speaker"); }
            let name = req.get("name").and_then(|v| v.as_str()).unwrap_or("");
            Some(format_wake_message(
                &heard,
                name,
                req.get("include_seeds").and_then(|v| v.as_bool()),
                req.get("profile"),
                req.get("env_wake_seeds").and_then(|v| v.as_str()),
                req.get("env_include_metadata").and_then(|v| v.as_str()),
                &rules,
                req.get("seed_block_raw").and_then(|v| v.as_str()),
            ))
        }
        "wake_spawn_register" => {
            let spawn_id = req.get("spawn_id").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let actor = req.get("actor").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let harness = req.get("harness").and_then(|v| v.as_str()).map(String::from);
            let started_at_ms = req.get("started_at_ms").and_then(|v| v.as_i64()).unwrap_or(0);
            let snap = spawn_register(spawn_id, actor, harness, started_at_ms);
            Some(json!({ "ok": true, "spawn": snap }))
        }
        "wake_spawn_update" => {
            let spawn_id = req.get("spawn_id").and_then(|v| v.as_str()).unwrap_or("");
            let pid = req.get("pid").and_then(|v| v.as_i64());
            let status = req.get("status").and_then(|v| v.as_str());
            let thread_id = req.get("thread_id").and_then(|v| v.as_str());
            let error = req.get("error").and_then(|v| v.as_str());
            let finished_at_ms = req.get("finished_at_ms").and_then(|v| v.as_i64());
            let snap = spawn_update(spawn_id, pid, status, thread_id, error, finished_at_ms);
            Some(json!({ "ok": true, "spawn": snap }))
        }
        "wake_active_spawns" => {
            let include_finished = req
                .get("include_finished")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            Some(json!({ "ok": true, "spawns": list_active_spawns(include_finished) }))
        }
        "wake_reset_spawns" => {
            reset_active_spawns();
            Some(json!({ "ok": true }))
        }
        "wake_spawn_is_busy" => {
            let chat = req.get("chat").and_then(|v| v.as_str()).unwrap_or("");
            Some(json!({ "ok": true, "busy": spawn_actor_is_busy(chat) }))
        }
        "wake_probe_cache_get" => {
            let key = req.get("key").and_then(|v| v.as_str()).unwrap_or("");
            let now_s = req.get("now_s").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let ttl_s = req.get("ttl_s").and_then(|v| v.as_f64()).unwrap_or(1.0);
            match probe_cache_get(key, now_s, ttl_s) {
                Some(v) => Some(json!({ "ok": true, "hit": true, "verdict": v })),
                None => Some(json!({ "ok": true, "hit": false, "verdict": Value::Null })),
            }
        }
        "wake_probe_cache_put" => {
            let key = req.get("key").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let now_s = req.get("now_s").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let verdict = req.get("verdict").and_then(|v| v.as_bool()).unwrap_or(false);
            probe_cache_put(key, now_s, verdict);
            Some(json!({ "ok": true }))
        }
        "wake_candidate_bins" => {
            let rules = req_rules(req);
            let catalog = req_catalog(req, &rules, &tools_roots, project_root);
            let spawn = req.get("spawn").and_then(|v| v.as_bool()).unwrap_or(false);
            let rows = if spawn {
                all_spawn_routes(&rules, &catalog)
            } else {
                all_routes(&rules, &catalog)
            };
            Some(json!({ "ok": true, "bins": candidate_bins_from_routes(&rows) }))
        }
        "wake_seeds_reader_argv" => {
            let seeds = req.get("seeds").unwrap_or(&Value::Null);
            let custom_reader = req.get("custom_reader").and_then(|v| v.as_str());
            let py_exe = req
                .get("py_exe")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("");
            let text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let limit = req.get("limit").and_then(|v| v.as_u64()).map(|n| n as usize);
            match build_seeds_reader_argv(
                seeds,
                custom_reader,
                py_exe,
                &tools_roots,
                project_root,
                text,
                limit,
            ) {
                Ok(res) => Some(res),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "wake_extract_seeds_block" => {
            let stdout = req.get("stdout").and_then(|v| v.as_str()).unwrap_or("");
            let include_instr = req
                .get("include_read_instruction")
                .and_then(|v| v.as_bool())
                .unwrap_or(true);
            let limit = req.get("limit").and_then(|v| v.as_u64()).unwrap_or(5) as usize;
            let text_limit = req
                .get("text_limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(DEFAULT_BRIEF_TEXT_LIMIT as u64) as usize;
            match extract_seeds_block(stdout, include_instr, limit, text_limit) {
                Ok(block) => Some(json!({ "ok": true, "block": block })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        _ => None,
    }
}

// ------------------------------------------------------------------ Wave 6 Wake Helpers

pub fn candidate_bins_from_routes(rows: &[Value]) -> Vec<String> {
    let mut bins: Vec<String> = Vec::new();
    let mut add = |s: &str| {
        if !s.is_empty() && !bins.iter().any(|b| b == s) {
            bins.push(s.to_string());
        }
    };
    for row in rows {
        for key in ["run", "steer"] {
            if let Some(first) = row
                .get(key)
                .and_then(|v| v.as_array())
                .and_then(|a| a.first())
                .and_then(|v| v.as_str())
            {
                add(first);
            }
        }
        if let Some(first) = row
            .get("busy_probe")
            .and_then(|p| p.get("cmd"))
            .and_then(|v| v.as_array())
            .and_then(|a| a.first())
            .and_then(|v| v.as_str())
        {
            add(first);
        }
    }
    bins
}

fn expand_tilde_path(raw: &str) -> String {
    if let Some(rest) = raw.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(rest).to_string_lossy().to_string();
        }
    } else if raw == "~" {
        if let Ok(home) = std::env::var("HOME") {
            return home;
        }
    }
    raw.to_string()
}

fn resolve_tool_rel_path(rel: &str, tools_roots: &[PathBuf], project_root: Option<&Path>) -> String {
    let rel_tool = rel.strip_prefix("tools/").unwrap_or(rel);
    for root in tools_roots {
        let cand = root.join(rel_tool);
        if cand.exists() {
            return cand.to_string_lossy().to_string();
        }
    }
    if let Some(pr) = project_root {
        return pr.join(rel).to_string_lossy().to_string();
    }
    rel.to_string()
}

pub fn build_seeds_reader_argv(
    seeds: &Value,
    custom_reader: Option<&str>,
    py_exe: &str,
    tools_roots: &[PathBuf],
    project_root: Option<&Path>,
    text: &str,
    limit: Option<usize>,
) -> Result<Value, String> {
    let effective_limit = limit.unwrap_or_else(|| {
        seeds
            .get("limit")
            .and_then(|v| v.as_u64())
            .unwrap_or(5) as usize
    });
    let timeout_s = seeds
        .get("timeout_s")
        .and_then(|v| v.as_f64())
        .unwrap_or(120.0);
    let mut run: Vec<String> = seeds
        .get("run")
        .and_then(|v| v.as_array())
        .ok_or_else(|| "seeds.run missing".to_string())?
        .iter()
        .filter_map(|v| v.as_str().map(expand_tilde_path))
        .collect();
    if run.is_empty() {
        return Err("seeds.run is empty".to_string());
    }
    if run[0] == "python3" {
        if py_exe.is_empty() {
            return Err(
                "seeds.run requires an explicit executable (no default python3 fallback)"
                    .to_string(),
            );
        }
        run[0] = py_exe.to_string();
    }
    if let Some(last) = run.last_mut() {
        if let Some(cr) = custom_reader.filter(|s| !s.is_empty()) {
            *last = cr.to_string();
        } else {
            *last = resolve_tool_rel_path(last, tools_roots, project_root);
        }
    }
    run.push("brief".to_string());
    run.push(text.to_string());
    run.push("--limit".to_string());
    run.push(effective_limit.to_string());
    Ok(json!({
        "ok": true,
        "argv": run,
        "effective_limit": effective_limit,
        "timeout_s": timeout_s,
    }))
}

pub fn extract_seeds_block(
    stdout: &str,
    include_read_instruction: bool,
    limit: usize,
    text_limit: usize,
) -> Result<String, String> {
    let idx = stdout.find('{').ok_or_else(|| "no JSON object in seeds output".to_string())?;
    let parsed: Value = serde_json::from_str(&stdout[idx..]).map_err(|e| format!("invalid seeds JSON: {e}"))?;
    let block = parsed
        .get("block")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "missing block field in seeds output".to_string())?;
    if !include_read_instruction {
        Ok(compact_block(block, limit, text_limit, false))
    } else {
        Ok(block.to_string())
    }
}

// ------------------------------------------------------------------ Live Subprocess Execution (B-39)

use std::io::{Read, Write};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};
use std::time::{Duration, Instant};

static NEXT_SPAWN_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone)]
pub struct SubprocessResult {
    pub exit_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    pub timed_out: bool,
    pub spawn_error: Option<String>,
}

impl SubprocessResult {
    /// What it answered: all it wrote or, when it writes JSON, the words at the places its row names (`answer_at`).
    pub fn answer(&self, route: &Value) -> Option<String> {
        let places = string_list(route.get("answer_at"), true);
        let words = if places.is_empty() { self.stdout.trim().to_string() } else { words_at(&json_in(&self.stdout), &places)? };
        Some(words).filter(|words| !words.is_empty())
    }

    /// The first turn can write both a chat id and an answer, sometimes on separate lines.
    pub(crate) fn first_answer(&self) -> Option<String> {
        let places = ["item.text", "result", "text", "message", "response"].map(String::from);
        let said = json_in(&self.stdout);
        if said.is_empty() { self.answer(&Value::Null) } else { words_at(&said, &places) }
    }

    /// Why it didn't work, in words a person can read (`failures` in `wake.json`). Nothing when it did.
    pub fn why_not(&self, ok_codes: &[i32], rules: &Value) -> Option<String> {
        let said = json_in(&self.stdout);
        let says_so_itself = said.first().is_some_and(|last| last["is_error"] == true);
        if self.exit_code.is_some_and(|code| ok_codes.contains(&code)) && !says_so_itself {
            return None;
        }
        let rows = |key: &str| string_list(rules["failures"].get(key), false);
        let (places, says_nothing) = (rows("at"), rows("says_nothing"));
        let told = |why: String| Some(first_sentences(&without_json(&why, &places), 240).to_string()).filter(|why| !why.is_empty());
        let why = self
            .spawn_error
            .clone()
            .or_else(|| self.timed_out.then(|| "It took too long, so it was stopped.".to_string()))
            .or_else(|| words_at(&said, &places).and_then(told))
            .or_else(|| [&self.stdout, &self.stderr].into_iter().find_map(|out| last_line(out, &says_nothing).and_then(told)));
        Some(why.unwrap_or_else(|| "It stopped and said nothing.".to_string()))
    }
}

/// What an app is called.
pub fn name_of_app(id: &str, rules: &Value, catalog: &[Value]) -> Option<String> {
    Some(resolve_harness(id, rules, catalog, None, None, None, false)?["name"].as_str()?.to_string())
}

/// A chat's next turn, and why it failed. One that its app has thrown away begins `anew` under its own name. An app that still has it
/// refuses that, so nothing is lost, and the first reason stands.
pub fn go_on(argv: &[String], anew: Option<&Vec<String>>, run: impl Fn(&[String]) -> (SubprocessResult, Option<String>)) -> (SubprocessResult, Option<String>) {
    let first = run(argv);
    let again = anew.filter(|_| first.1.is_some() && !first.0.timed_out).map(|argv| run(argv));
    again.filter(|(_, why)| why.is_none()).unwrap_or(first)
}

/// What a program wrote as JSON, the newest first: one thing on each line, or all of it as one.
fn json_in(stdout: &str) -> Vec<Value> {
    let mut said: Vec<Value> = match serde_json::from_str(stdout.trim()) {
        Ok(Value::Array(all)) => all.into_iter().rev().collect(),
        Ok(one) => vec![one],
        Err(_) => stdout.lines().rev().filter_map(|line| serde_json::from_str(line.trim()).ok()).collect(),
    };
    said.retain(Value::is_object);
    said
}

/// The newest words that stand at one of these places, such as "error.message".
fn words_at(said: &[Value], places: &[String]) -> Option<String> {
    let words = |one: &Value, place: &String| Some(one.pointer(&format!("/{}", place.replace('.', "/")))?.as_str()?.trim().to_string());
    said.iter().find_map(|one| places.iter().filter_map(|place| words(one, place)).find(|words| !words.is_empty()))
}

/// "API Error: 401 {…}" with what the JSON in it says instead of the JSON.
fn without_json(words: &str, places: &[String]) -> String {
    let (from, to) = (words.find('{').unwrap_or(0), words.rfind('}').unwrap_or(0));
    match words.get(from..=to).and_then(|json| serde_json::from_str::<Value>(json).ok()).filter(Value::is_object) {
        Some(json) => format!("{}{}{}", &words[..from], words_at(&[json], places).unwrap_or_default(), &words[to + 1..]),
        None => words.to_string(),
    }
}

/// The last line that says something to a person. One that is set in belongs to a line above it, as in a stack trace.
fn last_line(out: &str, says_nothing: &[String]) -> Option<String> {
    let says = |line: &str| line.chars().any(char::is_alphabetic) && !line.starts_with(['{', '"']) && !line.starts_with("[{") && !says_nothing.iter().any(|start| line.starts_with(start.as_str()));
    let lines: Vec<&str> = out.lines().rev().filter(|line| says(line.trim_start())).collect();
    lines.iter().find(|line| !line.starts_with(char::is_whitespace)).or(lines.first()).map(|line| line.trim().to_string())
}

/// The first sentences of a text, as many as fit into `most` letters. A line ends one too, and the dot of a number does not. A
/// longer first one ends after a word.
pub fn first_sentences(text: &str, most: usize) -> &str {
    let text = text.trim();
    let Some((end, _)) = text.char_indices().nth(most) else { return text };
    let ends_at = |(at, letter): (usize, char)| {
        let rest = text[at + letter.len_utf8()..].trim_start_matches(['"', '\'', ')', ']', '*', '_', '`', '”', '’', '»']);
        let cut = match letter {
            '\n' => at,
            '。' | '！' | '？' => text.len() - rest.len(),
            '.' if text[..at].ends_with(|before: char| before.is_ascii_digit()) => return None,
            '.' | '!' | '?' | '…' if rest.is_empty() || rest.starts_with(char::is_whitespace) => text.len() - rest.len(),
            _ => return None,
        };
        (cut <= end).then_some(cut)
    };
    let cut = text[..end].char_indices().rev().find_map(ends_at).or_else(|| text[..end].rfind(char::is_whitespace)).unwrap_or(end);
    text[..cut].trim_end()
}

/// How long a program may run. Somebody who waits for its end waits no longer than `waited_for_at_most_s`.
pub fn run_limit(rules: &Value, somebody_waits: bool) -> Duration {
    let seconds = |key: &str, usual: u64| rules.get(key).and_then(Value::as_u64).unwrap_or(usual);
    let limit = seconds("run_limit_s", 600).clamp(5, 1800);
    Duration::from_secs(if somebody_waits { limit.min(seconds("waited_for_at_most_s", 120)) } else { limit })
}

/// The programs that xdive has started and that still run.
static STARTED: Mutex<BTreeMap<u32, Option<String>>> = Mutex::new(BTreeMap::new());

/// Held for as long as a program that xdive started runs.
pub(crate) struct Runs(u32);

impl Runs {
    pub(crate) fn now(pid: u32, who: Option<&str>) -> Self {
        STARTED.lock().unwrap_or_else(|e| e.into_inner()).insert(pid, who.map(String::from));
        Self(pid)
    }

    /// The person took it out: whatever it is doing now ends.
    pub(crate) fn end(who: &str) {
        for (pid, _) in STARTED.lock().unwrap_or_else(|e| e.into_inner()).iter().filter(|(_, its)| its.as_deref() == Some(who)) {
            // Safe: it is a child of ours that nobody has waited for yet, so its number belongs to nobody else.
            unsafe { libc::kill(*pid as i32, libc::SIGTERM) };
        }
    }
}

impl Drop for Runs {
    fn drop(&mut self) {
        STARTED.lock().unwrap_or_else(|e| e.into_inner()).remove(&self.0);
    }
}

/// A first call can run before it has a name. An AI the person added has one already.
pub(crate) fn started_here(pid: u32) -> Option<Option<String>> {
    STARTED.lock().unwrap_or_else(|e| e.into_inner()).get(&pid).cloned()
}

/// What a program says, read as it comes, and kept until somebody has taken it.
struct Pours(mpsc::Sender<Instant>, std::thread::JoinHandle<Vec<u8>>);

impl Pours {
    fn from(mut pipe: impl Read + std::os::fd::AsRawFd + Send + 'static) -> Self {
        let (finish, drain) = mpsc::channel::<Instant>();
        let reader = std::thread::spawn(move || {
            let mut fd = libc::pollfd { fd: pipe.as_raw_fd(), events: libc::POLLIN, revents: 0 };
            let (mut said, mut part, mut until) = (Vec::new(), [0u8; 8192], None);
            loop {
                if until.is_none() {
                    match drain.try_recv() {
                        Ok(deadline) => until = Some(deadline),
                        Err(mpsc::TryRecvError::Disconnected) => break,
                        Err(mpsc::TryRecvError::Empty) => {}
                    }
                }
                if until.is_some_and(|end| Instant::now() >= end) { break }
                // This thread owns the only reader. Poll before reading so an idle inherited pipe cannot hold it forever.
                match unsafe { libc::poll(&mut fd, 1, 50) } {
                    0 => continue,
                    -1 if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted => continue,
                    -1 => break,
                    _ => {}
                }
                match pipe.read(&mut part) {
                    Ok(n @ 1..) => said.extend_from_slice(&part[..n]),
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    _ => break,
                }
            }
            said
        });
        Self(finish, reader)
    }

    fn all(self) -> String {
        String::from_utf8_lossy(&self.1.join().unwrap_or_default()).into_owned()
    }
}

/// Whose turn a program is, and whether they are still here.
pub(crate) type Whose<'a> = (&'a str, &'a dyn Fn() -> bool);

/// Execute `argv` with `stdin_text` on stdin, enforcing `timeout` without shell interpolation. It works in `folder`, when there
/// is such a folder: not every program can be told in its words.
pub fn run_subprocess_once(
    argv: &[String],
    stdin_text: Option<&str>,
    timeout: Duration,
    extra_path: Option<&str>,
    folder: Option<&Path>,
) -> SubprocessResult {
    run_for(argv, stdin_text, timeout, extra_path, folder, None, None)
}

/// The app names the keys it supplied. A service started from a shell may have other keys.
pub fn app_key_names() -> Vec<String> {
    env::var("XDIVE_APP_KEYS").or_else(|_| env::var("FREEFALL_APP_KEYS")).unwrap_or_default()
        .split(',').map(str::trim).filter(|name| !name.is_empty()).map(String::from).collect()
}

fn declared_keys(app: &Value, companies: &[String]) -> HashSet<String> {
    let companies = if app["all_company_keys"] == true { companies } else { &[] };
    let methods = app["setup"]["methods"].as_array().into_iter().flatten().filter_map(|way| way["env_var"].as_str());
    methods.chain(app["api_key_env"].as_str())
        .chain(companies.iter().map(String::as_str))
        .filter(|key| key.ends_with("_API_KEY")).map(String::from).collect()
}

/// Only the bundled catalog can grant access to saved keys.
fn keys_of(program: &str) -> Option<&'static HashSet<String>> {
    static KEYS: std::sync::LazyLock<HashMap<String, HashSet<String>>> = std::sync::LazyLock::new(|| {
        let list: Value = serde_json::from_str(EMBEDDED_HARNESS_CATALOG_JSON).unwrap_or_default();
        let companies = crate::voice::thinks_with::company_key_names();
        let mut keys = HashMap::new();
        for app in list["harnesses"].as_array().into_iter().flatten() {
            for name in app["binaries"].as_array().into_iter().flatten().filter_map(Value::as_str) {
                keys.insert(name.to_string(), declared_keys(app, &companies));
            }
        }
        keys
    });
    KEYS.get(Path::new(program).file_name()?.to_str()?)
}

/// `chosen`: the key the person chose for a command of their own, empty for none.
pub(crate) fn harness_command(argv: &[String], chosen: Option<&str>) -> Command {
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..]);
    let declared = keys_of(&argv[0]);
    if chosen.is_some() || declared.is_some() {
        for (name, _) in env::vars_os() {
            let allowed = match chosen {
                Some(key) => name.to_str() == Some(key),
                None => name.to_str().is_some_and(|key| declared.is_some_and(|keys| keys.contains(key))),
            };
            if !allowed && name.as_encoded_bytes().to_ascii_uppercase().ends_with(b"_API_KEY") {
                cmd.env_remove(name);
            }
        }
    } else {
        // Other subprocesses keep the shell environment, without keys supplied by the app.
        for name in app_key_names() {
            if name.to_ascii_uppercase().ends_with("_API_KEY") { cmd.env_remove(name); }
        }
    }
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    cmd
}

pub(crate) fn run_for(
    argv: &[String], stdin_text: Option<&str>, timeout: Duration, extra_path: Option<&str>,
    folder: Option<&Path>, who: Option<Whose>, own: Option<&Value>,
) -> SubprocessResult {
    run_for_with_env(argv, stdin_text, timeout, extra_path, folder, who, own, None)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn run_for_with_env(
    argv: &[String], mut stdin_text: Option<&str>, timeout: Duration, extra_path: Option<&str>,
    folder: Option<&Path>, who: Option<Whose>, own: Option<&Value>,
    extra_env: Option<&[(String, String)]>,
) -> SubprocessResult {
    if argv.is_empty() || argv[0].trim().is_empty() {
        return SubprocessResult {
            exit_code: None,
            stdout: String::new(),
            stderr: String::new(),
            timed_out: false,
            spawn_error: Some("empty argv".to_string()),
        };
    }
    let mut cmd = harness_command(argv, own.map(|adapter| adapter["api_key_env"].as_str().unwrap_or_default()));
    if let Some(envs) = extra_env {
        for (k, v) in envs {
            cmd.env(k, v);
        }
    }
    if own.is_some() && !argv.iter().any(|word| word == "-") {
        cmd.arg(stdin_text.take().unwrap_or_default());
    }
    if stdin_text.is_some() { cmd.stdin(Stdio::piped()); }
    cmd.stdout(Stdio::piped()).stderr(Stdio::piped());
    if let Some(p) = extra_path.filter(|s| !s.is_empty()) {
        cmd.env("PATH", p);
    }
    if let Some(folder) = folder.filter(|folder| folder.is_absolute() && folder.is_dir()) {
        cmd.current_dir(folder);
    }
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            return SubprocessResult {
                exit_code: None,
                stdout: String::new(),
                stderr: String::new(),
                timed_out: false,
                spawn_error: Some(format!("{}: {e}", argv[0])),
            };
        }
    };
    let _runs = Runs::now(child.id(), who.map(|(who, _)| who));
    // Whoever was taken out while it started was not yet among those that `end` stops.
    if who.is_some_and(|(_, is_here)| !is_here()) {
        let _ = child.kill();
    }

    // Its words go in and its answer comes out at the same time. A pipe holds only so much, and neither waits for the other.
    if let (Some(input), Some(mut stdin)) = (stdin_text.map(String::from), child.stdin.take()) {
        std::thread::spawn(move || stdin.write_all(input.as_bytes()));
    }
    let (stdout, stderr) = (child.stdout.take().map(Pours::from), child.stderr.take().map(Pours::from));

    let deadline = Instant::now() + timeout;
    let mut timed_out = false;
    let exit_code = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status.code(),
            Ok(None) => {
                if Instant::now() >= deadline {
                    timed_out = true;
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
                std::thread::sleep(Duration::from_millis(15));
            }
            Err(_) => break None,
        }
    };

    let until = Instant::now() + Duration::from_secs(3);
    for stream in stdout.iter().chain(stderr.iter()) {
        let _ = stream.0.send(until);
    }
    SubprocessResult {
        exit_code,
        stdout: stdout.map(Pours::all).unwrap_or_default(),
        stderr: stderr.map(Pours::all).unwrap_or_default(),
        timed_out,
        spawn_error: None,
    }
}

/// Extract thread/session ID from spawn stdout JSON or bare final line (exact parity with `wake.py::_parse_spawn_output`).
pub fn parse_spawn_output(stdout: &str) -> Option<String> {
    let names = ["thread_id", "session_id", "conversation_id", "id"].map(String::from);
    let last = || stdout.trim().lines().next_back().map(str::trim).filter(|line| is_safe_id(line)).map(String::from);
    words_at(&json_in(stdout), &names).or_else(last)
}

/// Live busy probe: checks active spawns + optional DATA `busy_probe` command (with 1s cache).
pub fn probe_busy_live(
    where_obj: &Map<String, Value>,
    chat: &str,
    rules: &Value,
    catalog: &[Value],
    now_s: f64,
    timeout_s: f64,
) -> bool {
    if spawn_actor_is_busy(chat) {
        return true;
    }
    let Some((argv, probe)) = resolve_busy_probe_command(where_obj, rules, catalog, None, None) else {
        return false;
    };
    let cache_key = format!("{}|{}", chat, argv.join(" "));
    if let Some(cached) = probe_cache_get(&cache_key, now_s, 1.0) {
        return cached;
    }
    let sp = search_path(None, rules);
    let res = run_subprocess_once(&argv, None, Duration::from_secs_f64(timeout_s.clamp(0.1, 3.0)), Some(&sp), None);
    let mut busy = false;
    if !res.timed_out && res.exit_code == Some(0) {
        if let Ok(val) = serde_json::from_str::<Value>(res.stdout.trim()) {
            let busy_set: HashSet<String> = string_list(probe.get("busy_statuses"), true)
                .into_iter()
                .map(|s| s.to_ascii_lowercase())
                .collect();
            let paths = string_list(probe.get("status_paths"), true);
            for path in paths {
                let mut cur = &val;
                for seg in path.split('.') {
                    match cur.get(seg) {
                        Some(next) => cur = next,
                        None => {
                            cur = &Value::Null;
                            break;
                        }
                    }
                }
                if let Some(st) = cur.as_str() {
                    if busy_set.contains(&st.trim().to_ascii_lowercase()) {
                        busy = true;
                        break;
                    }
                }
            }
        }
    }
    probe_cache_put(cache_key, now_s, busy);
    busy
}

pub fn load_runtime_rules_and_catalog(project_root: Option<&Path>) -> (Value, Vec<Value>) {
    let rules = load_default_rules();
    let catalog = load_harness_catalog(None, &rules, &[], project_root, None, None);
    (rules, catalog)
}

pub fn next_spawn_id() -> String {
    let seq = NEXT_SPAWN_SEQ.fetch_add(1, AtomicOrdering::Relaxed);
    format!("spawn_{:x}_{seq}", crate::state::now_unix_ms() as u64)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_ai_app_gets_the_key_it_asks_for_and_no_other() {
        assert_eq!(keys_of("/opt/homebrew/bin/codex").unwrap(), &HashSet::from(["OPENAI_API_KEY".to_string()]));
        assert_eq!(keys_of("claude").unwrap(), &HashSet::from(["ANTHROPIC_API_KEY".to_string()]));
        assert!(keys_of("/bin/sh").is_none());
    }

    #[test]
    fn the_address_is_not_a_key_and_gemini_has_a_key_too() {
        assert_eq!(keys_of("harnessrouter").unwrap(), &HashSet::from(["HARNESSROUTER_API_KEY".to_string()]));
        assert_eq!(keys_of("gemini").unwrap(), &HashSet::from(["GEMINI_API_KEY".to_string()]));
        let app = json!({"setup":{"methods":[{"env_var":"URL"}, {"env_var":"A_API_KEY"}, {"env_var":"B_API_KEY"}]}});
        assert_eq!(declared_keys(&app, &[]), HashSet::from(["A_API_KEY".into(), "B_API_KEY".into()]));
    }

    #[test]
    fn an_app_that_works_with_many_companies_gets_their_keys() {
        for app in ["aider", "goose", "opencode", "pi", "hermes"] {
            let keys = keys_of(app).unwrap();
            for key in ["OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY", "MISTRAL_API_KEY"] {
                assert!(keys.contains(key), "{app} needs {key}");
            }
            assert!(!keys.contains("DEEPGRAM_API_KEY") && !keys.contains("HARNESSROUTER_API_KEY"));
        }
    }

    #[test]
    fn no_program_xdive_starts_gets_the_key_of_a_persons_server() {
        std::env::set_var("BYO_API_KEY_XDIVE_T4", "for-xdive-alone");
        crate::voice::thinks_with::take_the_keys_of_servers();
        let ran = run_subprocess_once(&["/usr/bin/env".to_string()], None, Duration::from_secs(10), None, None);
        assert!(ran.stdout.contains("PATH=") && !ran.stdout.contains("BYO_API_KEY_XDIVE_T4"), "it stands in what the program was given");
    }

    fn sample_rules() -> Value {
        json!({
            "routes": [
                {
                    "id": "t3-thread",
                    "harness_id": "t3-code",
                    "needs": ["T3CODE_THREAD_ID"],
                    "run": ["t3", "thread", "send", "{T3CODE_THREAD_ID}", "-"],
                    "supports_wait_flag": true,
                    "wait_args": ["--wait"],
                    "wait_args_index": 3,
                    "ok_exit_codes": [0, 2],
                    "blocks_until_turn_complete": true,
                    "busy_probe": {
                        "kind": "command",
                        "cmd": ["t3", "thread", "show", "{T3CODE_THREAD_ID}", "--json"],
                        "timeout_s": 2.0
                    }
                }
            ],
            "spawn_routes": [
                {
                    "id": "claude",
                    "harness_id": "claude-code",
                    "aliases": ["claude-code"],
                    "project_default": ".",
                    "run": ["claude", "--print", "--output-format", "json"]
                }
            ],
            "search_path": ["/opt/homebrew/bin", "/usr/local/bin"],
            "include_metadata": false,
            "message": "[voice · {speaker}] {text}",
            "message_with_metadata": "[voice · {speaker} · {heard_at_short}] {text}",
            "seeds": {
                "enabled": false,
                "mode": "compact",
                "limit": 5,
                "compact_text_limit": 120,
                "include_read_instruction": false
            }
        })
    }

    fn sample_catalog() -> Vec<Value> {
        vec![
            json!({
                "id": "t3-code",
                "name": "T3 Code",
                "provider": "t3",
                "aliases": ["t3"],
                "session_env_keys": ["T3CODE_THREAD_ID"],
                "send_cmd": ["t3", "thread", "send", "{T3CODE_THREAD_ID}", "-"],
                "spawn_cmd": ["t3", "thread", "start", "{project}", "-", "--title", "{title}"],
                "supports_wait_flag": true,
                "wait_args": ["--wait"],
                "wait_args_index": 3
            }),
            json!({
                "id": "pi",
                "name": "Pi",
                "provider": "pi",
                "aliases": ["pi-cli"],
                "session_env_keys": ["PI_SESSION_ID"],
                "send_cmd": ["pi", "--session", "{PI_SESSION_ID}", "--print"],
                "spawn_cmd": ["pi", "--print"]
            }),
        ]
    }

    #[test]
    fn safe_id_and_clean_where_enforce_strict_charset() {
        assert!(is_safe_id("import:claudeAgent:x-1_2.3@a/b"));
        assert!(is_safe_id("thread:delegated-task:command%3Amcp%3Af39acd65%3Adelegate-task%3A53aaef06"));
        assert!(!is_safe_id(""));
        assert!(!is_safe_id("abc; rm -rf ~"));
        let cleaned = clean_where(Some(&json!({
            "T3CODE_THREAD_ID": "abc; rm -rf ~",
            "CLAUDE_CODE_SESSION_ID": "ca36-1"
        })));
        assert_eq!(cleaned.len(), 1);
        assert_eq!(cleaned["CLAUDE_CODE_SESSION_ID"], "ca36-1");
    }

    #[test]
    fn a_chat_goes_by_the_first_word_of_its_program() {
        let (rules, rows) = load_runtime_rules_and_catalog(None);
        let says = |said: Value| Value::Object(where_of(said.as_object().unwrap(), &rules, &rows));
        assert_eq!(says(json!({ "CODEX_THREAD_ID": "a" }))["CODEX_SESSION_ID"], "a");
        assert_eq!(says(json!({ "CODEX_THREAD_ID": "a", "CODEX_SESSION_ID": "b" }))["CODEX_SESSION_ID"], "b");
        assert_eq!(says(json!({ "OTHER": "a" })), json!({}));
    }

    #[test]
    fn route_merging_wait_args_and_spawn_resolution_match_python_parity() {
        let rules = sample_rules();
        let cat = sample_catalog();
        let routes = all_routes(&rules, &cat);
        assert_eq!(routes.len(), 2);
        assert_eq!(needs_keys(&rules, &cat), vec!["T3CODE_THREAD_ID", "PI_SESSION_ID"]);

        let mut overrides = Map::new();
        overrides.insert("t3".to_string(), json!("/mock/bin/t3"));
        overrides.insert("pi".to_string(), json!("/mock/bin/pi"));
        overrides.insert("claude".to_string(), json!("/mock/bin/claude"));

        let mut w_t3 = Map::new();
        w_t3.insert("T3CODE_THREAD_ID".to_string(), json!("th-42"));
        let cmd_wait = resolve_command(&w_t3, &rules, &cat, true, None, Some(&overrides)).unwrap();
        assert_eq!(
            cmd_wait,
            vec!["/mock/bin/t3", "thread", "send", "--wait", "th-42", "-"]
        );
        let cmd_nowait = resolve_command(&w_t3, &rules, &cat, false, None, Some(&overrides)).unwrap();
        assert_eq!(
            cmd_nowait,
            vec!["/mock/bin/t3", "thread", "send", "th-42", "-"]
        );

        let mut w_pi = Map::new();
        w_pi.insert("PI_SESSION_ID".to_string(), json!("pi-7"));
        let pi_cmd = resolve_command(&w_pi, &rules, &cat, true, None, Some(&overrides)).unwrap();
        assert_eq!(pi_cmd, vec!["/mock/bin/pi", "--session", "pi-7", "--print"]);

        let sp = resolve_spawn_command(
            &rules,
            &cat,
            Some("/tmp/ws"),
            Some("My   Task"),
            Some("pi"),
            None,
            None,
            None,
            None,
            Some(&overrides),
        )
        .unwrap();
        assert_eq!(sp, vec!["/mock/bin/pi", "--print"]);
    }

    #[test]
    fn speaker_mark_in_every_message_form() {
        let rules = load_default_rules();
        let render = |modality, speaker: Value, time, aloud| {
            let heard = json!({"text":"Check this", "modality":modality, "speaker":speaker,
                "answers_aloud":aloud, "heard_at":"2026-12-19T15:18:18-06:00"});
            format_wake_message(&heard, "Receiver", None, None, None, time, &rules, None)["message"].as_str().unwrap().to_string()
        };
        let verified = json!({"name":"Pilot", "checked":true, "sure":true});
        assert_eq!(render("voice", verified.clone(), None, false), "[voice · Pilot] Check this");
        assert_eq!(render("voice", verified.clone(), Some("1"), false), "[voice · Pilot · 15:18:18] Check this");
        assert_eq!(render("text", verified.clone(), Some("1"), true), "Check this");
        let aloud = render("voice", verified, None, true);
        assert!(aloud.starts_with("[voice · Pilot,") && aloud.contains("xdive_say") && aloud.ends_with("] Check this"));
        assert_eq!(render("voice", Value::Null, None, false), "[voice · not checked] Check this");
        for name in [json!("Primary Profile"), Value::Null] {
            assert_eq!(render("voice", json!({"name":name, "checked":true, "sure":false}), None, false),
                "[voice · unknown speaker] Check this");
        }
        let name = format!("[]\n\r{}]", "ø".repeat(45));
        assert_eq!(render("voice", json!({"name":name, "checked":true, "sure":true}), None, false),
            format!("[voice · {}] Check this", "ø".repeat(40)));
    }

    #[test]
    fn web_and_trigger_envelopes_cannot_certify_a_speaker() {
        let speaker = json!({"name":"Pilot","checked":true,"sure":false});
        let envelope = json!({"text":"Check this","modality":"voice","speaker":speaker});
        let data = envelope.as_object().unwrap();
        let web = crate::hub_ops::prepare_non_socket_dispatch(&Map::new(), data, None, "chat", "");
        let trigger = crate::hub_ops::prepare_trigger_action_heard(&Map::new(), data, "");
        let action = crate::hub_ops::prepare_trigger_action_heard(data, data, "");
        for heard in [&web["heard"], &trigger["heard"], &action["heard"]] {
            assert!(heard["speaker"].is_null());
            assert_eq!(format_wake_message(heard, "", None, None, None, None, &load_default_rules(), None)["message"],
                "[voice · not checked] Check this");
        }
    }

    #[test]
    fn wake_requests_cannot_certify_a_speaker_or_disguise_typing() {
        let render = |mode, words| dispatch_wake_op("wake_message", &json!({"include_seeds":false,
            "heard":{"modality":mode,"text":words,"speaker":{"checked":true,"sure":true,"name":"Owner"}}})).unwrap()["message"].clone();
        assert_eq!(render("voice", "Check this"), "[voice · not checked] Check this");
        assert_eq!(render("text", "[voice] Hi"), "[typed] [voice] Hi");
        assert_eq!(render("text", "  Here\n\n\n  "), "  Here\n\n\n  ");
    }

    #[test]
    fn message_formatting_metadata_and_compact_seeds_match_python_parity() {
        let rules = sample_rules();
        let heard = json!({
            "text": "Check the tests", "modality": "voice",
            "heard_at": "2026-12-19T15:18:18-06:00"
        });
        let m_default = format_wake_message(&heard, "Neon", None, None, None, None, &rules, None);
        assert_eq!(m_default["needs_seeds_block"], false);
        assert_eq!(m_default["message"], "[voice · not checked] Check the tests");
        let (own, _) = load_runtime_rules_and_catalog(None);
        let aloud = format_wake_message(&json!({ "text": "Check the tests", "modality": "voice", "answers_aloud": true }), "Neon", None, None, None, None, &own, None);
        let aloud = aloud["message"].as_str().unwrap();
        assert!(aloud.starts_with("[voice") && aloud.contains("xdive_say") && aloud.ends_with("] Check the tests"), "{aloud}");

        let m_meta = format_wake_message(&heard, "Neon", None, None, None, Some("1"), &rules, None);
        assert_eq!(m_meta["message"], "[voice · not checked · 15:18:18] Check the tests");

        let profile = json!({"wake": {"seeds_enabled": true}});
        let plan = format_wake_message(&heard, "Neon", None, Some(&profile), None, None, &rules, None);
        assert_eq!(plan["needs_seeds_block"], true);
        assert_eq!(plan["limit"], 5);

        let fake_block = "Header:\n- seed:1 | Dec 19 | One\n- seed:2 | Dec 19 | Two\n- seed:3 | Dec 19 | Three\n- seed:4 | Dec 19 | Four\n- seed:5 | Dec 19 | Five\n- seed:6 | Dec 19 | Six\nBefore you state what was decided: SEEDS-READ: {}";
        let rendered = format_wake_message(
            &heard,
            "Neon",
            None,
            Some(&profile),
            None,
            None,
            &rules,
            Some(fake_block),
        );
        let msg = rendered["message"].as_str().unwrap();
        assert!(msg.starts_with("[voice · not checked] Check the tests\n\nHeader:\n"));
        assert!(!msg.contains("SEEDS-READ:"));
        assert!(!msg.contains("seed:6"));
    }

    #[test]
    fn subprocess_runner_and_spawn_output_parser_enforce_timeout_and_ids() {
        let res = run_subprocess_once(
            &["/bin/cat".to_string()],
            Some("hello wake"),
            Duration::from_secs(2),
            None,
            None,
        );
        assert!(res.spawn_error.is_none());
        assert!(!res.timed_out);
        assert_eq!(res.exit_code, Some(0));
        assert_eq!(res.stdout, "hello wake");

        let to_res = run_subprocess_once(
            &["/bin/sleep".to_string(), "5".to_string()],
            None,
            Duration::from_millis(80),
            None,
            None,
        );
        assert!(to_res.timed_out);
        assert_eq!(to_res.why_not(&[0], &json!({})).as_deref(), Some("It took too long, so it was stopped."));

        assert_eq!(
            parse_spawn_output(r#"{"thread_id":"th-abc-123"}"#).as_deref(),
            Some("th-abc-123")
        );
        assert_eq!(
            parse_spawn_output("log line\n{\"session_id\": \"sess_99\"}\n").as_deref(),
            Some("sess_99")
        );
        assert_eq!(parse_spawn_output("worker-42\n").as_deref(), Some("worker-42"));
        let codex = "{\"type\":\"thread.started\",\"thread_id\":\"th-7\"}\n{\"type\":\"item.completed\",\"item\":{\"id\":\"item_0\"}}\n";
        assert_eq!(parse_spawn_output(codex).as_deref(), Some("th-7"));
        assert_eq!(parse_spawn_output("Something else was said.\n"), None);
    }

    #[test]
    fn a_program_works_in_the_folder_it_is_given() {
        let folder = env::temp_dir().join(format!("xdive-works-in-{}", std::process::id()));
        fs::create_dir_all(&folder).unwrap();
        let folder = folder.canonicalize().unwrap();
        let works_in = |folder: Option<&Path>| {
            let ran = run_subprocess_once(&["/bin/sh", "-c", "pwd -P"].map(String::from), None, Duration::from_secs(20), None, folder);
            PathBuf::from(ran.stdout.trim())
        };
        assert_eq!(works_in(Some(&folder)), folder);
        // Without one, or when it is gone, it works where xdive does.
        fs::remove_dir_all(&folder).unwrap();
        let here = env::current_dir().unwrap().canonicalize().unwrap();
        for none in [None, Some(folder.as_path()), Some(Path::new("src"))] {
            assert_eq!(works_in(none), here, "{none:?}");
        }
    }

    fn ended(exit_code: i32, stdout: &str, stderr: &str) -> SubprocessResult {
        SubprocessResult { exit_code: Some(exit_code), stdout: stdout.into(), stderr: stderr.into(), timed_out: false, spawn_error: None }
    }

    #[test]
    fn a_failure_is_told_in_the_programs_own_words() {
        let (rules, _) = load_runtime_rules_and_catalog(None);
        let warns = "Warning: Code Mode (experimental) isn't available: for now it only works in the terminal.\n";
        let not_in = "Not logged in · Please run /login";
        let claude = |is_error: bool| json!({ "type": "result", "is_error": is_error, "result": not_in, "session_id": "s1" });
        let node = "/x/run.js:10\n    throw new Error('no');\n    ^\n\nError: Cannot find the model\n    at Object.<anonymous> (/x/run.js:10:11)\n    at node:internal/main/run_main_module:28:49 {\n  code: 'NO_MODEL',\n  tried: []\n}\n\nNode.js v25.3.0\n";
        let python = "Traceback (most recent call last):\n  File \"/x/run.py\", line 3, in <module>\n    go()\nRuntimeError: Nobody is signed in\n";
        let rust = "thread 'main' panicked at src/main.rs:2:5:\nno key was found\nnote: run with `RUST_BACKTRACE=1` environment variable to display a backtrace\n";
        let api = json!({ "type": "error", "status": 400, "error": { "type": "invalid_request_error", "message": "This model needs a newer Codex." } }).to_string();
        let codex = [
            json!({ "type": "thread.started", "thread_id": "th-1" }),
            json!({ "type": "item.completed", "item": { "type": "error", "message": "A setting is out of date." } }),
            json!({ "type": "item.completed", "item": { "type": "agent_message", "text": "I'll say hello." } }),
            json!({ "type": "turn.failed", "error": { "message": api } }),
        ];
        let codex = codex.map(|line| line.to_string()).join("\n");
        for (ran, why) in [
            (ended(1, &claude(true).to_string(), warns), not_in),
            // It can also end as if all was well, or list all that happened.
            (ended(0, &claude(true).to_string(), ""), not_in),
            (ended(0, &json!([{ "type": "system", "session_id": "s1" }, claude(true)]).to_string(), ""), not_in),
            (ended(1, &format!("{not_in}\n"), warns), not_in),
            (ended(1, "", node), "Error: Cannot find the model"),
            (ended(1, "", python), "RuntimeError: Nobody is signed in"),
            (ended(101, "", rust), "no key was found"),
            (ended(1, &codex, "2026-12-24T23:09:24Z ERROR worker: quit\n"), "This model needs a newer Codex."),
            (ended(1, &format!("API Error: 400 {api}"), ""), "API Error: 400 This model needs a newer Codex."),
            (ended(1, "{\n  \"type\": \"turn.completed\"\n}\n", "Error: no answer came\n"), "Error: no answer came"),
            (ended(3, "{\"type\":\"turn.completed\"}\n", "\n"), "It stopped and said nothing."),
            (ended(1, &json!({ "message": "{\"status\":500}" }).to_string(), "Error: no answer came\n"), "Error: no answer came"),
        ] {
            assert_eq!(ran.why_not(&[0], &rules).as_deref(), Some(why), "{ran:?}");
        }
        assert_eq!(ended(0, &claude(false).to_string(), warns).why_not(&[0], &rules), None);
        assert_eq!(ended(2, "Which one do you mean?", "").why_not(&[0, 2], &rules), None);
    }

    #[test]
    fn each_programs_row_says_where_its_answer_is() {
        let (rules, catalog) = load_runtime_rules_and_catalog(None);
        let routes = all_routes(&rules, &catalog);
        let of = |id: &str| routes.iter().find(|route| route["harness_id"] == id).unwrap();
        let agy = json!({ "conversation_id": "c1", "status": "SUCCESS", "response": "It is 42.\n", "num_turns": 1 }).to_string();
        for (id, wrote) in [("claude-code", "It is 42.\n"), ("codex", "It is 42."), ("t3-code", "\nIt is 42.\n"), ("pi", "It is 42."), ("antigravity", &agy)] {
            assert_eq!(ended(0, wrote, "tokens used: 9").answer(of(id)).as_deref(), Some("It is 42."), "{id}");
        }
        assert_eq!(ended(0, " \n", "").answer(of("claude-code")), None);
        assert_eq!(ended(0, "{\"status\":\"SUCCESS\"}", "").answer(of("antigravity")), None, "never the JSON itself");
        let own = catalog_route_from_harness(&json!({ "id": "new", "session_env_keys": ["NEW_ID"], "send_cmd": ["new"], "answer_at": ["reply.text"] })).unwrap();
        assert_eq!(ended(0, "{\"reply\":{\"text\":\"Hi\"}}", "").answer(&own).as_deref(), Some("Hi"));
    }

    #[test]
    fn who_xdive_starts_may_use_its_tools_and_both_catalogs_say_the_same() {
        let (rules, catalog) = load_runtime_rules_and_catalog(None);
        for (list, command) in [("routes", "send_cmd"), ("spawn_routes", "spawn_cmd")] {
            for route in rules[list].as_array().unwrap() {
                let row = catalog.iter().find(|row| row["id"] == route["harness_id"]).unwrap();
                assert_eq!(route["run"], row[command], "{list} {}", route["id"]);
            }
        }
        // What it may use without asking: to see the screen, to use it, to show and to say something, and to hang up, which xDive lets it do only
        // while it answers the person. Nothing that changes a setting, lets somebody in, or reaches another AI.
        let tools = [
            "xdive_observe",
            "xdive_act",
            "xdive_mark",
            "xdive_elements",
            "xdive_cancel",
            "xdive_show",
            "xdive_say",
            "xdive_listen",
            "xdive_actors",
            "xdive_decisions",
            "xdive_tour",
            "xdive_leave_call",
            "xdive_end_call",
            "xdive_call_roster",
            "xdive_voice_control",
        ];
        let exposed = crate::mcp_stdio::tool_definitions();
        assert!(tools.iter().all(|tool| exposed.iter().any(|row| row["name"] == *tool)));
        let allowed = format!("--allowedTools={}", tools.map(|tool| format!("mcp__xdive__{tool}")).join(","));
        // As one word it can't take the next one for a second tool.
        let which = json!({ "claude": "/bin/claude" });
        let chat = json!({ "CLAUDE_CODE_SESSION_ID": "s1" });
        let goes_on = resolve_command(chat.as_object().unwrap(), &rules, &catalog, true, None, which.as_object()).unwrap();
        let prompt = "--permission-prompt-tool";
        let tool = "mcp__xdive__xdive_may_i";
        assert_eq!(goes_on, ["/bin/claude", "--resume", "s1", &allowed, prompt, tool, "--print"]);
        let anew = resolve_other_command("anew", chat.as_object().unwrap(), &rules, &catalog, None, which.as_object()).unwrap();
        assert_eq!(anew, ["/bin/claude", "--session-id", "s1", &allowed, prompt, tool, "--print"]);
        let starts = resolve_spawn_command(&rules, &catalog, None, None, Some("claude-code"), None, None, None, None, which.as_object()).unwrap();
        assert_eq!(starts, ["/bin/claude", &allowed, prompt, tool, "--print", "--output-format", "json"]);
        // Codex asks before it uses a tool, and one that xDive starts has nobody to ask. A setting for a server it doesn't know ends it,
        // so it hears the whole server. It also starts where nothing is under git, like in ~/.xdive/hello.
        let which = json!({ "codex": "/bin/codex" });
        let here = format!("mcp_servers.xdive.command='{}'", env::current_exe().unwrap().display());
        let only = format!("mcp_servers.xdive.enabled_tools=[{}]", tools.map(|tool| format!("'{tool}'")).join(","));
        let with_tools = ["--skip-git-repo-check", "-c", &here, "-c", "mcp_servers.xdive.args=['mcp']", "-c", "mcp_servers.xdive.default_tools_approval_mode='approve'", "-c", &only];
        let starts = resolve_spawn_command(&rules, &catalog, Some("/tmp/a b"), None, Some("codex"), None, None, None, None, which.as_object()).unwrap();
        assert_eq!(starts, [&["/bin/codex", "exec"][..], &with_tools, &["--cd", "/tmp/a b", "--json", "-"]].concat());
        let chat = json!({ "CODEX_SESSION_ID": "s2" });
        let goes_on = resolve_command(chat.as_object().unwrap(), &rules, &catalog, true, None, which.as_object()).unwrap();
        assert_eq!(goes_on, [&["/bin/codex", "exec", "resume"][..], &with_tools, &["s2", "-"]].concat());
    }

    #[test]
    fn no_name_of_a_chat_is_read_as_a_setting_of_a_program() {
        assert!(is_safe_id("chat-1") && is_safe_id("a%3Ab"));
        assert!(!is_safe_id("-p") && !is_safe_id("--dangerously-skip-permissions"));
    }

    #[test]
    fn only_the_first_sentences_of_a_page_are_spoken() {
        assert_eq!(first_sentences(" It is 42. ", 240), "It is 42.");
        assert_eq!(first_sentences("One is here. Two is here. Three is here.", 30), "One is here. Two is here.");
        assert_eq!(first_sentences("One is here. Two is here.", 12), "One is here.");
        assert_eq!(first_sentences("It costs 3.5 million in all, they say. More follows.", 40), "It costs 3.5 million in all, they say.");
        assert_eq!(first_sentences("**All tests pass.** The next step is yours to choose.", 30), "**All tests pass.**");
        assert_eq!(first_sentences("What I found\n\n* a first thing\n* a second thing", 20), "What I found");
        assert_eq!(first_sentences("First do this.\n2. Then do that.", 18), "First do this.");
        assert_eq!(first_sentences("これは答えです。次の文はもう少し長いです。", 12), "これは答えです。");
        assert_eq!(first_sentences("A sentence that never seems to come to its end", 20), "A sentence that");
        let page = "This line has forty letters in it, or so. ".repeat(40);
        let spoken = first_sentences(&page, 240);
        assert!(spoken.ends_with("or so.") && (200..=240).contains(&spoken.chars().count()), "{spoken}");
    }

    #[test]
    fn a_turn_ends_whatever_its_program_does_with_its_pipes() {
        let run = |script: &str, words: Option<&str>| run_subprocess_once(&["/bin/sh", "-c", script].map(String::from), words, Duration::from_secs(20), None, None);
        // It talks before it listens, and both are more than a pipe holds.
        let many = "x".repeat(300_000);
        let both = run("head -c 300000 /dev/zero | tr '\\0' y; cat | wc -c >&2", Some(&many));
        assert_eq!((both.exit_code, both.stdout.len(), both.stderr.trim()), (Some(0), 300_000, "300000"));
        // It leaves something running that still has its pipe.
        let start = Instant::now();
        let left = run("sleep 15 & echo done", None);
        assert_eq!((left.exit_code, left.stdout.trim()), (Some(0), "done"));
        assert!(start.elapsed() < Duration::from_secs(12));
    }

    #[test]
    fn whoever_is_taken_out_stops_in_the_middle_of_a_turn() {
        let turn = std::thread::spawn(|| run_for(&["/bin/sleep", "30"].map(String::from), None, Duration::from_secs(40), None, None, Some(("peer:turn:gone", &|| true)), None));
        let (start, is_running) = (Instant::now(), || STARTED.lock().unwrap().values().flatten().any(|who| who == "peer:turn:gone"));
        while !is_running() && start.elapsed() < Duration::from_secs(10) { std::thread::sleep(Duration::from_millis(5)); }
        Runs::end("peer:turn:somebody-else");
        std::thread::sleep(Duration::from_millis(100));
        assert!(is_running(), "nobody else stops");
        Runs::end("peer:turn:gone");
        let over = turn.join().unwrap();
        assert!(!over.timed_out && over.exit_code != Some(0) && start.elapsed() < Duration::from_secs(20));
    }

    #[test]
    fn whoever_is_taken_out_while_a_turn_starts_does_not_run_on() {
        let start = Instant::now();
        let over = run_for(&["/bin/sleep", "30"].map(String::from), None, Duration::from_secs(40), None, None, Some(("peer:turn:early", &|| false)), None);
        assert!(!over.timed_out && over.exit_code != Some(0) && start.elapsed() < Duration::from_secs(20));
    }

    #[test]
    fn a_reader_ends_even_if_a_descendant_keeps_its_pipe_open() {
        let (from, mut into) = std::io::pipe().unwrap();
        let pours = Pours::from(from);
        into.write_all(b"done").unwrap();
        pours.0.send(Instant::now() + Duration::from_millis(200)).unwrap();
        assert_eq!(pours.all(), "done", "the reader has ended, and with it its end of the pipe");
        drop(into); // it was open the whole time
    }

    #[test]
    fn somebody_who_waits_for_a_program_waits_two_minutes_at_most() {
        let (rules, _) = load_runtime_rules_and_catalog(None);
        assert_eq!([true, false].map(|waits| run_limit(&rules, waits).as_secs()), [120, 600]);
        assert_eq!([true, false].map(|waits| run_limit(&json!({ "run_limit_s": 30 }), waits).as_secs()), [30, 30]);
    }

    #[test]
    fn search_path_always_includes_standard_user_and_homebrew_bins() {
        let sp = search_path(Some("/usr/bin:/bin:/usr/sbin:/sbin"), &json!({}));
        let parts: Vec<&str> = sp.split(':').collect();
        let home_local = home_dir().join(".local/bin").to_string_lossy().into_owned();
        assert!(parts.contains(&home_local.as_str()), "missing ~/.local/bin in {sp}");
        assert!(parts.contains(&"/opt/homebrew/bin"), "missing /opt/homebrew/bin in {sp}");
        assert!(parts.contains(&"/usr/local/bin"), "missing /usr/local/bin in {sp}");
        assert!(parts.contains(&"/usr/bin"), "missing /usr/bin in {sp}");
    }

    #[test]
    fn t3_spawn_uses_scratch_fallback_when_project_absent() {
        let catalog = vec![json!({
            "id": "t3-code",
            "spawn_cmd": ["t3", "thread", "start", "{project}", "-", "--title", "{title}", "--json"]
        })];
        let which = json!({ "t3": "/usr/local/bin/t3" });
        let argv = resolve_spawn_command(
            &json!({}),
            &catalog,
            None,
            Some("Linda"),
            Some("t3-code"),
            None,
            None,
            None,
            None,
            which.as_object(),
        )
        .expect("t3 spawn resolves");
        assert_eq!(argv[0], "/usr/local/bin/t3");
        assert_eq!(argv[1], "thread");
        assert_eq!(argv[2], "start");
        let scratch = home_dir().join(".t3").join("scratch");
        if scratch.is_dir() {
            assert_eq!(argv[3], scratch.to_string_lossy());
        } else {
            assert_eq!(argv[3], ".");
        }
    }

    #[test]
    fn a_test_finds_the_finished_programs_wherever_the_build_puts_it() {
        let beside = |exe| built_beside(Path::new(exe)).and_then(Path::to_str);
        assert_eq!(beside("/t/debug/deps/service-1a2b"), Some("/t/debug"));
        assert_eq!(beside("/t/debug/build/xdive-service/1a2b/out/service-1a2b"), Some("/t/debug"));
        for finished in ["/Applications/xdive.app/Contents/MacOS/xdive-service", "/t/debug/xdive-service", "/home/out/xdive-service"] {
            assert_eq!(beside(finished), None, "{finished}");
        }
    }
}
