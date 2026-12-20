//! Native arm64 Rust Universal Agent Harnesses & BYO Models/Providers engine (V80-7).
//!
//! Single authority mirroring `tools/route-model-calls/do-work/harnesses-and-byo.mjs`, reading
//! DATA directly from `read-data/agent-harnesses.json` and `read-data/byo-providers.json` with
//! zero Node subprocess spawns (eliminates a Node boot every 2s in `LiveActorRegistry.refresh()`)
//! and zero extra Cargo dependencies.

use crate::profiles::slugify;
use crate::state::now_iso_utc;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::UNIX_EPOCH;

static CATALOG_CACHE: OnceLock<Mutex<HashMap<PathBuf, (u128, Value)>>> = OnceLock::new();

fn load_cached_json(path: &Path) -> Option<Value> {
    let meta = fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let mtime_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let cache = CATALOG_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(guard) = cache.lock() {
        if let Some((cached, val)) = guard.get(path) {
            if *cached == mtime_ns {
                return Some(val.clone());
            }
        }
    }
    let raw = fs::read_to_string(path).ok()?;
    let parsed: Value = serde_json::from_str(&raw).ok()?;
    if let Ok(mut guard) = cache.lock() {
        guard.insert(path.to_path_buf(), (mtime_ns, parsed.clone()));
    }
    Some(parsed)
}

fn find_read_data_dir(explicit: Option<&str>) -> Option<PathBuf> {
    if let Some(p) = explicit.filter(|s| !s.trim().is_empty()) {
        let pb = PathBuf::from(p);
        if pb.is_dir() {
            return Some(pb);
        }
    }
    if let Ok(reg) = std::env::var("XDIVE_TOOL_REGISTRY") {
        let p = PathBuf::from(reg).join("tools/route-model-calls/read-data");
        if p.is_dir() {
            return Some(p);
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        for anc in cwd.ancestors().take(5) {
            let p = anc.join("tools/route-model-calls/read-data");
            if p.is_dir() {
                return Some(p);
            }
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        let p = PathBuf::from(home).join("dev/tool-registry/tools/route-model-calls/read-data");
        if p.is_dir() {
            return Some(p);
        }
    }
    None
}

fn load_harnesses_catalog(read_data_dir: Option<&str>) -> Value {
    find_read_data_dir(read_data_dir)
        .and_then(|d| load_cached_json(&d.join("agent-harnesses.json")))
        .unwrap_or_else(|| json!({ "categories": ["cli", "ide", "orchestrator", "protocol"], "protocols": ["mcp", "acp", "unix-socket", "openai-compat"], "harnesses": [] }))
}

fn load_byo_providers_catalog(read_data_dir: Option<&str>) -> Value {
    find_read_data_dir(read_data_dir)
        .and_then(|d| load_cached_json(&d.join("byo-providers.json")))
        .unwrap_or_else(|| json!({ "api_styles": ["openai-compatible", "anthropic", "gemini"], "providers": [] }))
}

fn clean_text(v: Option<&Value>) -> String {
    v.and_then(|x| x.as_str()).map(str::trim).unwrap_or("").to_string()
}

fn is_ipv4_loopback(host: &str) -> bool {
    let parts: Vec<&str> = host.split('.').collect();
    if parts.len() != 4 {
        return false;
    }
    let mut nums = [0u8; 4];
    for (i, p) in parts.iter().enumerate() {
        if p.is_empty() || p.len() > 3 || !p.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
        let Ok(n) = p.parse::<u8>() else {
            return false;
        };
        nums[i] = n;
    }
    nums[0] == 127
}

pub fn is_loopback_host(hostname: &str) -> bool {
    let mut host = hostname.trim().to_lowercase();
    if host.is_empty() {
        return false;
    }
    if host.starts_with('[') && host.ends_with(']') {
        host = host[1..host.len() - 1].to_string();
    }
    while host.ends_with('.') {
        host.pop();
    }
    if host == "localhost" || host == "::1" {
        return true;
    }
    if let Some(mapped) = host.strip_prefix("::ffff:") {
        return is_ipv4_loopback(mapped);
    }
    is_ipv4_loopback(&host)
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

fn parse_path_dirs(path_env: &str) -> Vec<PathBuf> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for raw in std::env::split_paths(path_env) {
        if raw.as_os_str().is_empty() || !raw.is_absolute() {
            continue;
        }
        if seen.insert(raw.clone()) {
            out.push(raw);
        }
    }
    out
}

fn parse_apps_dirs(apps_dir: Option<&Value>) -> Vec<PathBuf> {
    match apps_dir {
        Some(Value::Null) | Some(Value::Bool(false)) => return Vec::new(),
        _ => {}
    }
    let raw_list: Vec<String> = match apps_dir {
        Some(Value::Array(arr)) => arr.iter().map(|v| clean_text(Some(v))).collect(),
        Some(Value::String(s)) if !s.trim().is_empty() => vec![s.trim().to_string()],
        _ => {
            let mut defaults = vec!["/Applications".to_string()];
            if let Ok(h) = std::env::var("HOME") {
                defaults.push(PathBuf::from(h).join("Applications").to_string_lossy().to_string());
            }
            defaults
        }
    };
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for entry in raw_list {
        let p = PathBuf::from(entry.trim());
        if p.as_os_str().is_empty() || !p.is_absolute() {
            continue;
        }
        if seen.insert(p.clone()) {
            out.push(p);
        }
    }
    out
}

fn normalize_harness_row(
    raw: &Value,
    valid_categories: &HashSet<String>,
    valid_protocols: &HashSet<String>,
) -> Option<Map<String, Value>> {
    let obj = raw.as_object()?;
    let id_src = clean_text(obj.get("id"));
    let name_src = clean_text(obj.get("name"));
    let id = slugify(if !id_src.is_empty() { &id_src } else { &name_src }, 64);
    let name = if !name_src.is_empty() { name_src } else { id.clone() };
    if id.is_empty() || name.is_empty() {
        return None;
    }
    let cat_raw = clean_text(obj.get("category"));
    let category = if valid_categories.contains(&cat_raw) {
        cat_raw
    } else {
        "protocol".to_string()
    };
    let binaries: Vec<Value> = obj
        .get("binaries")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .map(|x| clean_text(Some(x)))
                .filter(|b| !b.is_empty() && !b.contains('/') && !b.contains('\\'))
                .map(Value::String)
                .collect()
        })
        .unwrap_or_default();
    let app_bundles: Vec<Value> = obj
        .get("app_bundles")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .map(|x| clean_text(Some(x)))
                .filter(|a| !a.is_empty() && !a.contains('/') && !a.contains('\\'))
                .map(Value::String)
                .collect()
        })
        .unwrap_or_default();
    let mut protocols: Vec<Value> = obj
        .get("protocols")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .map(|x| clean_text(Some(x)))
                .filter(|p| valid_protocols.contains(p))
                .map(Value::String)
                .collect()
        })
        .unwrap_or_default();
    if protocols.is_empty() {
        protocols.push(Value::String("mcp".to_string()));
    }
    let status_args: Vec<Value> = obj
        .get("status_args")
        .and_then(|v| v.as_array())
        .map(|arr| {
            arr.iter()
                .map(|a| {
                    Value::String(match a {
                        Value::String(s) => s.clone(),
                        other => other.to_string(),
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    let connect_hint = clean_text(obj.get("connect_hint"));
    let default_socket_env = {
        let s = clean_text(obj.get("default_socket_env"));
        if s.is_empty() { Value::Null } else { Value::String(s) }
    };

    let mut out = Map::new();
    out.insert("id".to_string(), Value::String(id));
    out.insert("name".to_string(), Value::String(name));
    out.insert("category".to_string(), Value::String(category));
    out.insert("binaries".to_string(), Value::Array(binaries));
    out.insert("app_bundles".to_string(), Value::Array(app_bundles));
    out.insert("protocols".to_string(), Value::Array(protocols));
    out.insert("status_args".to_string(), Value::Array(status_args));
    out.insert("connect_hint".to_string(), Value::String(connect_hint));
    out.insert("default_socket_env".to_string(), default_socket_env);
    Some(out)
}

/// Non-invasive harness probe mirroring `listHarnesses` in `harnesses-and-byo.mjs`.
pub fn list_harnesses(req: &Value) -> Value {
    let read_data_dir = req.get("read_data_dir").and_then(|v| v.as_str());
    let catalog = load_harnesses_catalog(read_data_dir);

    let valid_categories: HashSet<String> = catalog
        .get("categories")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
        .unwrap_or_else(|| {
            ["cli", "ide", "orchestrator", "protocol"]
                .into_iter()
                .map(String::from)
                .collect()
        });
    let valid_protocols: HashSet<String> = catalog
        .get("protocols")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
        .unwrap_or_else(|| {
            ["mcp", "acp", "unix-socket", "openai-compat"]
                .into_iter()
                .map(String::from)
                .collect()
        });

    let path_env = match req.get("path_env") {
        Some(Value::String(s)) => s.clone(),
        _ => std::env::var("PATH").unwrap_or_default(),
    };
    let path_dirs = parse_path_dirs(&path_env);
    let app_dirs = parse_apps_dirs(req.get("apps_dir"));
    let env_map: HashMap<String, String> = match req.get("env").and_then(|v| v.as_object()) {
        Some(obj) => obj
            .iter()
            .filter_map(|(k, v)| v.as_str().map(|s| (k.clone(), s.to_string())))
            .collect(),
        None => std::env::vars().collect(),
    };

    let mut order: Vec<String> = Vec::new();
    let mut merged: HashMap<String, Map<String, Value>> = HashMap::new();
    if let Some(arr) = catalog.get("harnesses").and_then(|v| v.as_array()) {
        for row in arr {
            if let Some(norm) = normalize_harness_row(row, &valid_categories, &valid_protocols) {
                let id = norm["id"].as_str().unwrap().to_string();
                if !merged.contains_key(&id) {
                    order.push(id.clone());
                }
                merged.insert(id, norm);
            }
        }
    }
    if let Some(arr) = req.get("extra_harnesses").and_then(|v| v.as_array()) {
        for row in arr {
            if let Some(norm) = normalize_harness_row(row, &valid_categories, &valid_protocols) {
                let id = norm["id"].as_str().unwrap().to_string();
                if !merged.contains_key(&id) {
                    order.push(id.clone());
                }
                merged.insert(id, norm);
            }
        }
    }

    let mut results = Vec::with_capacity(order.len());
    let mut installed_count = 0usize;
    for id in order {
        let Some(mut row) = merged.remove(&id) else {
            continue;
        };
        let mut detected_binary: Option<String> = None;
        if let Some(bins) = row.get("binaries").and_then(|v| v.as_array()) {
            'outer_bin: for b in bins {
                let Some(bname) = b.as_str() else { continue };
                for dir in &path_dirs {
                    let cand = dir.join(bname);
                    if is_executable_file(&cand) {
                        detected_binary = Some(cand.to_string_lossy().to_string());
                        break 'outer_bin;
                    }
                }
            }
        }
        let mut detected_app: Option<String> = None;
        if let Some(bundles) = row.get("app_bundles").and_then(|v| v.as_array()) {
            'outer_app: for a in bundles {
                let Some(aname) = a.as_str() else { continue };
                for dir in &app_dirs {
                    let cand = dir.join(aname);
                    if cand.is_dir() {
                        detected_app = Some(cand.to_string_lossy().to_string());
                        break 'outer_app;
                    }
                }
            }
        }
        let socket_configured = row
            .get("default_socket_env")
            .and_then(|v| v.as_str())
            .and_then(|k| env_map.get(k))
            .map(|v| !v.trim().is_empty())
            .unwrap_or(false);

        let installed = detected_binary.is_some() || detected_app.is_some() || socket_configured;
        if installed {
            installed_count += 1;
        }
        let first_proto = row
            .get("protocols")
            .and_then(|v| v.as_array())
            .and_then(|a| a.first())
            .and_then(|v| v.as_str())
            .unwrap_or("mcp")
            .to_string();
        let category = row
            .get("category")
            .and_then(|v| v.as_str())
            .unwrap_or("protocol");
        let connect_mode = if socket_configured {
            "unix-socket".to_string()
        } else if installed || category == "protocol" {
            first_proto
        } else {
            "not-installed".to_string()
        };

        row.insert("installed".to_string(), Value::Bool(installed));
        row.insert("connect_mode".to_string(), Value::String(connect_mode));
        row.insert(
            "detected_binary".to_string(),
            detected_binary.map(Value::String).unwrap_or(Value::Null),
        );
        row.insert(
            "detected_app".to_string(),
            detected_app.map(Value::String).unwrap_or(Value::Null),
        );
        row.insert("socket_configured".to_string(), Value::Bool(socket_configured));
        results.push(Value::Object(row));
    }

    let total_count = results.len();
    json!({
        "harnesses": results,
        "total_count": total_count,
        "installed_count": installed_count,
    })
}

const FORBIDDEN_SECRET_KEYS: &[&str] = &[
    "api_key",
    "apikey",
    "secret",
    "secret_key",
    "secretkey",
    "token",
    "access_token",
    "accesstoken",
    "password",
    "authorization",
    "bearer",
];

fn is_safe_id(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > 96 {
        return false;
    }
    let first = bytes[0];
    if !(first.is_ascii_lowercase() || first.is_ascii_digit()) {
        return false;
    }
    bytes
        .iter()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'_' | b'-'))
}

fn is_safe_key_ref(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.is_empty() || bytes.len() > 128 {
        return false;
    }
    if !bytes[0].is_ascii_alphanumeric() {
        return false;
    }
    bytes
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'-'))
}

fn parse_and_validate_url(raw: &str, errors: &mut Vec<String>) -> String {
    let Some((scheme_raw, rest)) = raw.split_once("://") else {
        errors.push("base_url must be a valid http(s) URL".to_string());
        return String::new();
    };
    let scheme = scheme_raw.to_lowercase();
    if scheme.is_empty() || !scheme.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.')) {
        errors.push("base_url must be a valid http(s) URL".to_string());
        return String::new();
    }
    let auth_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..auth_end];
    if authority.is_empty() {
        errors.push("base_url must be a valid http(s) URL".to_string());
        return String::new();
    }
    let host_port = if let Some((_userinfo, after_at)) = authority.rsplit_once('@') {
        errors.push("base_url must not embed credentials".to_string());
        after_at
    } else {
        authority
    };
    let hostname = if host_port.starts_with('[') {
        if let Some(close) = host_port.find(']') {
            &host_port[..=close]
        } else {
            errors.push("base_url must be a valid http(s) URL".to_string());
            return String::new();
        }
    } else {
        host_port.split(':').next().unwrap_or("")
    };
    if hostname.is_empty() {
        errors.push("base_url must be a valid http(s) URL".to_string());
        return String::new();
    }

    match scheme.as_str() {
        "https" => raw.trim_end_matches('/').to_string(),
        "http" => {
            if !is_loopback_host(hostname) {
                errors.push(
                    "http:// base_url is allowed only for loopback hosts (127.0.0.1, localhost, ::1); use https:// for remote endpoints"
                        .to_string(),
                );
                String::new()
            } else {
                raw.trim_end_matches('/').to_string()
            }
        }
        other => {
            errors.push(format!(
                "unsupported base_url scheme \"{other}:\"; use https:// (or http:// on loopback)"
            ));
            String::new()
        }
    }
}

pub fn validate_custom_model_entry(entry: &Value, read_data_dir: Option<&str>) -> Value {
    let mut errors: Vec<String> = Vec::new();
    let Some(obj) = entry.as_object() else {
        return json!({ "valid": false, "errors": ["model entry must be a JSON object"] });
    };

    for key in obj.keys() {
        let lower = key.to_lowercase();
        if FORBIDDEN_SECRET_KEYS.contains(&lower.as_str()) {
            errors.push(format!(
                "raw secret field \"{key}\" is refused; store secrets in Keychain/vault and pass api_key_ref"
            ));
        }
    }

    let catalog = load_byo_providers_catalog(read_data_dir);
    let valid_styles: Vec<String> = catalog
        .get("api_styles")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
        .unwrap_or_else(|| {
            vec![
                "openai-compatible".to_string(),
                "anthropic".to_string(),
                "gemini".to_string(),
            ]
        });

    let provider_raw = clean_text(obj.get("provider_id"));
    let provider_id = slugify(
        if provider_raw.is_empty() {
            "custom-openai-compatible"
        } else {
            &provider_raw
        },
        64,
    );
    if provider_id.is_empty() {
        errors.push("provider_id must be a valid slug".to_string());
    }
    let template = catalog
        .get("providers")
        .and_then(|v| v.as_array())
        .and_then(|arr| {
            arr.iter()
                .find(|p| p.get("id").and_then(|v| v.as_str()) == Some(provider_id.as_str()))
        });

    let display_name = {
        let d = clean_text(obj.get("display_name"));
        if !d.is_empty() { d } else { clean_text(obj.get("name")) }
    };
    if display_name.is_empty() {
        errors.push("display_name is required".to_string());
    } else if display_name.chars().count() > 120 {
        errors.push("display_name must be at most 120 characters".to_string());
    }

    let model_id = clean_text(obj.get("model_id"));
    if model_id.is_empty() {
        errors.push("model_id is required".to_string());
    } else if model_id.chars().count() > 200 {
        errors.push("model_id must be at most 200 characters".to_string());
    } else if model_id.chars().any(|c| c.is_whitespace() || (c as u32) < 0x20) {
        errors.push("model_id must not contain whitespace or control characters".to_string());
    }

    let api_style = {
        let s = clean_text(obj.get("api_style"));
        if !s.is_empty() {
            s
        } else {
            template
                .and_then(|t| t.get("api_style").and_then(|v| v.as_str()))
                .unwrap_or("openai-compatible")
                .to_string()
        }
    };
    if !valid_styles.iter().any(|s| s == &api_style) {
        errors.push(format!(
            "invalid api_style \"{api_style}\"; allowed: {}",
            valid_styles.join(", ")
        ));
    }

    let base_url_raw = {
        let u = clean_text(obj.get("base_url"));
        if !u.is_empty() {
            u
        } else {
            template
                .and_then(|t| t.get("default_base_url").and_then(|v| v.as_str()))
                .unwrap_or("")
                .to_string()
        }
    };
    let normalized_url = if base_url_raw.is_empty() {
        errors.push("base_url is required".to_string());
        String::new()
    } else {
        parse_and_validate_url(&base_url_raw, &mut errors)
    };

    let mut api_key_ref: Option<String> = None;
    if let Some(raw_ref) = obj.get("api_key_ref") {
        if !raw_ref.is_null() && raw_ref.as_str() != Some("") {
            if let Some(s) = raw_ref.as_str() {
                let trimmed = s.trim();
                if !is_safe_key_ref(trimmed) {
                    errors.push(
                        "api_key_ref must match ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ (pass a Keychain/vault account ref, never a raw secret)"
                            .to_string(),
                    );
                } else {
                    api_key_ref = Some(trimmed.to_string());
                }
            } else {
                errors.push("api_key_ref must be a string identifier".to_string());
            }
        }
    }

    let explicit_id = clean_text(obj.get("id"));
    let id = if !explicit_id.is_empty() {
        if !is_safe_id(&explicit_id) {
            errors.push("id must match ^[a-z0-9][a-z0-9._-]{0,95}$".to_string());
        }
        explicit_id
    } else {
        let seed = format!(
            "{provider_id}-{}",
            if !model_id.is_empty() { &model_id } else { &display_name }
        );
        let s = slugify(&seed, 96);
        if s.is_empty() {
            "custom-model".to_string()
        } else {
            s
        }
    };

    let enabled = match obj.get("enabled") {
        None => true,
        Some(Value::Bool(b)) => *b,
        Some(Value::Null) => false,
        Some(Value::Number(n)) => n.as_f64().unwrap_or(0.0) != 0.0,
        Some(Value::String(s)) => !s.is_empty(),
        Some(_) => true,
    };

    if !errors.is_empty() {
        return json!({ "valid": false, "errors": errors });
    }

    json!({
        "valid": true,
        "errors": [],
        "normalized": {
            "id": id,
            "display_name": display_name,
            "provider_id": provider_id,
            "base_url": normalized_url,
            "model_id": model_id,
            "api_style": api_style,
            "api_key_ref": api_key_ref,
            "enabled": enabled,
        },
    })
}

fn normalize_store(store: Option<&Value>) -> (i64, Vec<Value>) {
    match store {
        Some(Value::Array(arr)) => (1, arr.clone()),
        Some(Value::Object(obj)) => {
            let ver = obj.get("schema_version").and_then(|v| v.as_i64()).unwrap_or(1);
            let models = obj
                .get("models")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            (if ver == 0 { 1 } else { ver }, models)
        }
        _ => (1, Vec::new()),
    }
}

pub fn upsert_custom_model(
    store: Option<&Value>,
    entry: &Value,
    read_data_dir: Option<&str>,
) -> Result<Value, String> {
    let check = validate_custom_model_entry(entry, read_data_dir);
    if check.get("valid").and_then(|v| v.as_bool()) != Some(true) {
        let errs: Vec<&str> = check
            .get("errors")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_str()).collect())
            .unwrap_or_default();
        return Err(format!("Invalid BYO model entry: {}", errs.join("; ")));
    }
    let (schema_version, mut models) = normalize_store(store);
    let now = now_iso_utc();
    let mut saved = check["normalized"].as_object().cloned().unwrap_or_default();
    let id = saved["id"].as_str().unwrap_or("").to_string();
    let existing_idx = models
        .iter()
        .position(|m| m.get("id").and_then(|v| v.as_str()) == Some(id.as_str()));
    let created_at = existing_idx
        .and_then(|idx| models[idx].get("created_at").and_then(|v| v.as_str()).map(String::from))
        .unwrap_or_else(|| now.clone());
    saved.insert("created_at".to_string(), Value::String(created_at));
    saved.insert("updated_at".to_string(), Value::String(now));
    let saved_val = Value::Object(saved);
    let created = match existing_idx {
        Some(idx) => {
            models[idx] = saved_val.clone();
            false
        }
        None => {
            models.push(saved_val.clone());
            true
        }
    };
    Ok(json!({
        "store": { "schema_version": schema_version, "models": models },
        "entry": saved_val,
        "created": created,
    }))
}

pub fn remove_custom_model(store: Option<&Value>, model_id: &str) -> Result<Value, String> {
    let target = model_id.trim();
    if target.is_empty() {
        return Err("id is required to remove a custom model".to_string());
    }
    let (schema_version, mut models) = normalize_store(store);
    let before = models.len();
    models.retain(|m| m.get("id").and_then(|v| v.as_str()) != Some(target));
    let removed = models.len() < before;
    Ok(json!({
        "store": { "schema_version": schema_version, "models": models },
        "removed": removed,
        "removed_id": target,
    }))
}

pub fn dispatch_byo_op(op: &str, req: &Value) -> Option<Value> {
    match op {
        "byo_list_harnesses" => Some(json!({ "ok": true, "result": list_harnesses(req) })),
        "byo_list_providers" => {
            let read_data_dir = req.get("read_data_dir").and_then(|v| v.as_str());
            let catalog = load_byo_providers_catalog(read_data_dir);
            let providers = catalog
                .get("providers")
                .and_then(|v| v.as_array())
                .cloned()
                .unwrap_or_default();
            Some(json!({ "ok": true, "providers": providers }))
        }
        "byo_validate_model" => {
            let entry = req.get("entry").unwrap_or(&Value::Null);
            let read_data_dir = req.get("read_data_dir").and_then(|v| v.as_str());
            Some(json!({ "ok": true, "result": validate_custom_model_entry(entry, read_data_dir) }))
        }
        "byo_upsert_model" => {
            let entry = req.get("entry").unwrap_or(&Value::Null);
            let read_data_dir = req.get("read_data_dir").and_then(|v| v.as_str());
            match upsert_custom_model(req.get("store"), entry, read_data_dir) {
                Ok(res) => Some(json!({ "ok": true, "result": res })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "byo_remove_model" => {
            let id = req.get("id").and_then(|v| v.as_str()).unwrap_or("");
            match remove_custom_model(req.get("store"), id) {
                Ok(res) => Some(json!({ "ok": true, "result": res })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_loopback_http_and_refuses_inline_secrets_and_remote_http() {
        let bad_http = validate_custom_model_entry(
            &json!({
                "display_name": "Remote",
                "provider_id": "custom-openai-compatible",
                "base_url": "http://api.example.com/v1",
                "model_id": "m1"
            }),
            None,
        );
        assert_eq!(bad_http["valid"], false);

        let bad_secret = validate_custom_model_entry(
            &json!({
                "display_name": "Leak",
                "provider_id": "openrouter",
                "base_url": "https://openrouter.ai/api/v1",
                "model_id": "gpt-5",
                "api_key": "sk-secret"
            }),
            None,
        );
        assert_eq!(bad_secret["valid"], false);

        let up = upsert_custom_model(
            None,
            &json!({
                "id": "local-qwen",
                "display_name": "Local Qwen",
                "provider_id": "ollama",
                "base_url": "http://127.0.0.1:11434/v1/",
                "model_id": "qwen3:8b"
            }),
            None,
        )
        .unwrap();
        assert_eq!(up["created"], true);
        assert_eq!(up["entry"]["base_url"], "http://127.0.0.1:11434/v1");

        let rm = remove_custom_model(Some(&up["store"]), "local-qwen").unwrap();
        assert_eq!(rm["removed"], true);
        assert_eq!(rm["store"]["models"].as_array().unwrap().len(), 0);
    }
}
