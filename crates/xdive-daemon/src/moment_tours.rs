//! Native arm64 Rust engine for AI-Conjured Capability-Aware Moment Tours (BUDAG Primitive #3 / V80-3).
//!
//! Single authority replacing Node subprocess spawns to
//! `tools/let-an-ai-write-a-guided-tour-for-the-moment/do-work/compose-moment-tour.mjs`.
//!
//! Zero extra Cargo dependencies (`std` + `serde_json` only).

use crate::state::now_iso_utc;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::UNIX_EPOCH;

const CARD_FILE: &str = "what-this-tool-does-and-how-to-run-it.json";

#[derive(Clone)]
struct AuthoringConfig {
    schema_version: String,
    id_prefix: String,
    default_category: String,
    allowed_categories: Vec<String>,
    demo_min: usize,
    demo_max: usize,
    steps_min: usize,
    steps_max: usize,
    title_max_chars: usize,
    summary_max_chars: usize,
    step_title_max_chars: usize,
    step_body_max_chars: usize,
    step_hint_max_chars: usize,
    tour_chars_max: usize,
    max_condition_depth: usize,
    max_voice_phrases: usize,
    allowed_advance_ops: Vec<String>,
    allowed_demo_kinds: Vec<String>,
    forbidden_step_keys: HashSet<String>,
    system_directive: String,
    output_contract: Value,
}

impl Default for AuthoringConfig {
    fn default() -> Self {
        Self {
            schema_version: "1.0.0".to_string(),
            id_prefix: "moment:".to_string(),
            default_category: "custom".to_string(),
            allowed_categories: vec![
                "onboarding".to_string(),
                "whats-new".to_string(),
                "voice-and-gestures".to_string(),
                "multiplayer".to_string(),
                "custom".to_string(),
            ],
            demo_min: 2,
            demo_max: 3,
            steps_min: 1,
            steps_max: 12,
            title_max_chars: 120,
            summary_max_chars: 360,
            step_title_max_chars: 120,
            step_body_max_chars: 1200,
            step_hint_max_chars: 320,
            tour_chars_max: 32000,
            max_condition_depth: 6,
            max_voice_phrases: 12,
            allowed_advance_ops: vec![
                "tap-next".to_string(),
                "surface-completed".to_string(),
                "any-of".to_string(),
                "all-of".to_string(),
                "target-interacted".to_string(),
                "answer-given".to_string(),
                "media-watched".to_string(),
                "timeout".to_string(),
                "owner-readback".to_string(),
            ],
            allowed_demo_kinds: vec![
                "put_demo_note".to_string(),
                "dry_run_parallel_trigger".to_string(),
                "proactive_demo_card".to_string(),
                "highlight_capability".to_string(),
                "voice_prompt".to_string(),
            ],
            forbidden_step_keys: [
                "exec",
                "shell",
                "bash",
                "cmd",
                "command",
                "eval",
                "script",
                "run_command",
                "run_shell",
                "__proto__",
                "constructor",
                "prototype",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
            system_directive: "Knowing your human (from their unified profile and current moment) plus these live installed capabilities, conjure 2-3 personally applicable live demos as canonical guided-tours walkthroughs. Every step must demonstrate a real installed capability, explain it in concrete plain words, stay escapable, and advance either on live completion ('surface-completed') or manual skip ('tap-next') combined via 'any-of'. Never invent capabilities that are not installed and never emit executable scripts or shell commands.".to_string(),
            output_contract: json!({
                "kind": "walkthrough-definition",
                "required_fields": ["title", "category", "steps"],
                "step_shape": {
                    "id": "unique slug (optional, auto-derived if omitted)",
                    "title": "concise plain-word step title",
                    "body": "concrete explanation tied to the human's actual goal",
                    "hint": "optional try-it-now prompt",
                    "demonstrate": "optional safe demo payload (put_demo_note | dry_run_parallel_trigger | proactive_demo_card | highlight_capability | voice_prompt)",
                    "advance_condition": "{ op: 'any-of', args: { of: [{ op: 'surface-completed', args: { completion_ref: '<ref>' } }, { op: 'tap-next', args: {} }] } }"
                }
            }),
        }
    }
}

fn config_cache() -> &'static Mutex<HashMap<String, (u128, AuthoringConfig)>> {
    static CACHE: OnceLock<Mutex<HashMap<String, (u128, AuthoringConfig)>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn str_list(v: Option<&Value>, fallback: Vec<String>) -> Vec<String> {
    match v.and_then(|x| x.as_array()) {
        Some(arr) if !arr.is_empty() => arr
            .iter()
            .filter_map(|i| i.as_str().map(String::from))
            .collect(),
        _ => fallback,
    }
}

fn parse_authoring_config(raw: &Value) -> AuthoringConfig {
    let mut cfg = AuthoringConfig::default();
    let Some(obj) = raw.as_object() else {
        return cfg;
    };
    if let Some(s) = obj.get("schema_version").and_then(|v| v.as_str()) {
        cfg.schema_version = s.to_string();
    }
    if let Some(s) = obj.get("id_prefix").and_then(|v| v.as_str()) {
        cfg.id_prefix = s.to_string();
    }
    if let Some(s) = obj.get("default_category").and_then(|v| v.as_str()) {
        cfg.default_category = s.to_string();
    }
    cfg.allowed_categories = str_list(obj.get("allowed_categories"), cfg.allowed_categories);
    if let Some(dcr) = obj.get("demo_count_range").and_then(|v| v.as_object()) {
        if let Some(v) = dcr.get("min").and_then(|v| v.as_u64()) {
            cfg.demo_min = v as usize;
        }
        if let Some(v) = dcr.get("max").and_then(|v| v.as_u64()) {
            cfg.demo_max = v as usize;
        }
    }
    if let Some(lim) = obj.get("limits").and_then(|v| v.as_object()) {
        if let Some(v) = lim.get("steps_min").and_then(|v| v.as_u64()) {
            cfg.steps_min = v as usize;
        }
        if let Some(v) = lim.get("steps_max").and_then(|v| v.as_u64()) {
            cfg.steps_max = v as usize;
        }
        if let Some(v) = lim.get("title_max_chars").and_then(|v| v.as_u64()) {
            cfg.title_max_chars = v as usize;
        }
        if let Some(v) = lim.get("summary_max_chars").and_then(|v| v.as_u64()) {
            cfg.summary_max_chars = v as usize;
        }
        if let Some(v) = lim.get("step_title_max_chars").and_then(|v| v.as_u64()) {
            cfg.step_title_max_chars = v as usize;
        }
        if let Some(v) = lim.get("step_body_max_chars").and_then(|v| v.as_u64()) {
            cfg.step_body_max_chars = v as usize;
        }
        if let Some(v) = lim.get("step_hint_max_chars").and_then(|v| v.as_u64()) {
            cfg.step_hint_max_chars = v as usize;
        }
        if let Some(v) = lim.get("tour_chars_max").and_then(|v| v.as_u64()) {
            cfg.tour_chars_max = v as usize;
        }
        if let Some(v) = lim.get("max_condition_depth").and_then(|v| v.as_u64()) {
            cfg.max_condition_depth = v as usize;
        }
        if let Some(v) = lim.get("max_voice_phrases").and_then(|v| v.as_u64()) {
            cfg.max_voice_phrases = v as usize;
        }
    }
    cfg.allowed_advance_ops = str_list(obj.get("allowed_advance_ops"), cfg.allowed_advance_ops);
    cfg.allowed_demo_kinds = str_list(obj.get("allowed_demo_kinds"), cfg.allowed_demo_kinds);
    if let Some(fk) = obj.get("forbidden_step_keys").and_then(|v| v.as_array()) {
        let parsed: HashSet<String> = fk
            .iter()
            .filter_map(|v| v.as_str().map(String::from))
            .collect();
        if !parsed.is_empty() {
            cfg.forbidden_step_keys = parsed;
        }
    }
    if let Some(s) = obj.get("system_directive").and_then(|v| v.as_str()) {
        cfg.system_directive = s.to_string();
    }
    if let Some(oc) = obj.get("output_contract") {
        if oc.is_object() {
            cfg.output_contract = oc.clone();
        }
    }
    cfg
}

fn load_authoring_config(read_data_dir: Option<&str>) -> AuthoringConfig {
    let Some(dir) = read_data_dir.filter(|s| !s.trim().is_empty()) else {
        return AuthoringConfig::default();
    };
    let path = Path::new(dir).join("tour-authoring-prompt.json");
    let Ok(meta) = fs::metadata(&path) else {
        return AuthoringConfig::default();
    };
    let mtime_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let key = path.to_string_lossy().to_string();
    if let Ok(guard) = config_cache().lock() {
        if let Some((cached_mtime, cached_cfg)) = guard.get(&key) {
            if *cached_mtime == mtime_ns {
                return cached_cfg.clone();
            }
        }
    }
    let Ok(raw_str) = fs::read_to_string(&path) else {
        return AuthoringConfig::default();
    };
    let Ok(raw) = serde_json::from_str::<Value>(&raw_str) else {
        return AuthoringConfig::default();
    };
    let cfg = parse_authoring_config(&raw);
    if let Ok(mut guard) = config_cache().lock() {
        guard.insert(key, (mtime_ns, cfg.clone()));
    }
    cfg
}

fn clean_text(v: Option<&Value>) -> String {
    v.and_then(|x| x.as_str())
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

fn slugify_raw(value: &str, max_len: usize) -> String {
    let lower = value.trim().to_ascii_lowercase();
    let mut out = String::with_capacity(lower.len());
    let mut prev_dash = false;
    for ch in lower.chars() {
        if ch.is_ascii_lowercase() || ch.is_ascii_digit() {
            out.push(ch);
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    out.trim_matches('-').chars().take(max_len).collect()
}

fn is_bidi_or_zw(c: char) -> bool {
    matches!(
        c as u32,
        0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x2069 | 0xFEFF
    )
}

fn value_to_string_js(v: &Value) -> String {
    match v {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        Value::Bool(b) => b.to_string(),
        Value::Number(n) => n.to_string(),
        other => other.to_string(),
    }
}

fn sanitize_untrusted_text(v: &Value, max_chars: usize) -> String {
    let raw = value_to_string_js(v);
    let mut cleaned = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if is_bidi_or_zw(ch) {
            continue;
        }
        match ch {
            '<' => cleaned.push_str("&lt;"),
            '>' => cleaned.push_str("&gt;"),
            other => cleaned.push(other),
        }
    }
    cleaned.trim().chars().take(max_chars).collect()
}

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

/// Pure std Rust matcher for the 7 canonical `forbidden_text_patterns` (case-insensitive).
fn match_forbidden_text_pattern(s: &str) -> Option<&'static str> {
    let lower = s.to_ascii_lowercase();
    let bytes = lower.as_bytes();
    let n = bytes.len();

    // <\s*script\b and <\s*iframe\b
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'<' {
            let mut j = i + 1;
            while j < n && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            for (tag, pat) in [
                (&b"script"[..], r"<\s*script\b"),
                (&b"iframe"[..], r"<\s*iframe\b"),
            ] {
                if j + tag.len() <= n && &bytes[j..j + tag.len()] == tag {
                    let end = j + tag.len();
                    if end == n || !is_word_byte(bytes[end]) {
                        return Some(pat);
                    }
                }
            }
        }
    }

    // javascript\s*:, vbscript\s*:, data\s*:\s*text/html
    for (prefix, pat) in [
        (&b"javascript"[..], r"javascript\s*:"),
        (&b"vbscript"[..], r"vbscript\s*:"),
    ] {
        let mut start = 0;
        while let Some(pos) = lower[start..].find(std::str::from_utf8(prefix).unwrap_or("")) {
            let mut j = start + pos + prefix.len();
            while j < n && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if j < n && bytes[j] == b':' {
                return Some(pat);
            }
            start = start + pos + 1;
        }
    }
    {
        let mut start = 0;
        while let Some(pos) = lower[start..].find("data") {
            let mut j = start + pos + 4;
            while j < n && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if j < n && bytes[j] == b':' {
                j += 1;
                while j < n && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                if lower[j..].starts_with("text/html") {
                    return Some(r"data\s*:\s*text/html");
                }
            }
            start = start + pos + 1;
        }
    }

    // \bonerror\s*= and \bonload\s*=
    for (attr, pat) in [
        ("onerror", r"\bonerror\s*="),
        ("onload", r"\bonload\s*="),
    ] {
        let mut start = 0;
        while let Some(pos) = lower[start..].find(attr) {
            let abs = start + pos;
            let left_ok = abs == 0 || !is_word_byte(bytes[abs - 1]);
            if left_ok {
                let mut j = abs + attr.len();
                while j < n && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j < n && bytes[j] == b'=' {
                    return Some(pat);
                }
            }
            start = abs + 1;
        }
    }

    None
}

fn assert_safe_text(val: &str, field_label: &str) -> Result<(), String> {
    if let Some(pat) = match_forbidden_text_pattern(val) {
        return Err(format!(
            "Unsafe content refused in {field_label}: matches forbidden pattern {pat}"
        ));
    }
    Ok(())
}

fn assert_no_forbidden_keys(
    obj: &Value,
    path_label: &str,
    forbidden: &HashSet<String>,
    depth: usize,
) -> Result<(), String> {
    if depth > 12 {
        return Ok(());
    }
    match obj {
        Value::Array(arr) => {
            for (i, item) in arr.iter().enumerate() {
                assert_no_forbidden_keys(item, &format!("{path_label}[{i}]"), forbidden, depth + 1)?;
            }
        }
        Value::Object(map) => {
            for (k, v) in map {
                if forbidden.contains(k.as_str()) {
                    return Err(format!("Unsafe key \"{k}\" refused at {path_label}"));
                }
                match v {
                    Value::String(s) => assert_safe_text(s, &format!("{path_label}.{k}"))?,
                    Value::Array(_) | Value::Object(_) => {
                        assert_no_forbidden_keys(v, &format!("{path_label}.{k}"), forbidden, depth + 1)?;
                    }
                    _ => {}
                }
            }
        }
        _ => {}
    }
    Ok(())
}

// ------------------------------------------------------------------ 1. Discover Capabilities

pub fn discover_installed_capabilities(tools_dir: &str) -> Result<Vec<Value>, String> {
    let trimmed = tools_dir.trim();
    if trimmed.is_empty() {
        return Err("toolsDir must be a non-empty directory path".to_string());
    }
    let abs_root = fs::canonicalize(trimmed).unwrap_or_else(|_| PathBuf::from(trimmed));
    if !abs_root.exists() {
        return Err(format!("toolsDir does not exist: {}", abs_root.display()));
    }
    let nested_tools = abs_root.join("tools");
    let scan_root = if nested_tools.exists() && !abs_root.join(CARD_FILE).exists() {
        nested_tools
    } else {
        abs_root
    };

    let mut dirs: Vec<String> = Vec::new();
    let entries = fs::read_dir(&scan_root)
        .map_err(|e| format!("failed to read toolsDir {}: {e}", scan_root.display()))?;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name.starts_with('.') {
            continue;
        }
        if entry.file_type().map(|t| t.is_dir()).unwrap_or(false) {
            dirs.push(name);
        }
    }
    dirs.sort();

    let mut capabilities: Vec<Value> = Vec::new();
    for dir_name in dirs {
        let card_path = scan_root.join(&dir_name).join(CARD_FILE);
        if !card_path.is_file() {
            continue;
        }
        let Ok(raw_str) = fs::read_to_string(&card_path) else {
            continue;
        };
        let Ok(parsed) = serde_json::from_str::<Value>(&raw_str) else {
            continue;
        };
        let Some(records) = parsed.get("records").and_then(|v| v.as_array()) else {
            continue;
        };
        for rec in records {
            let payload = rec
                .get("payload")
                .and_then(|v| v.as_object())
                .or_else(|| rec.as_object());
            let Some(p) = payload else {
                continue;
            };
            let status_raw = clean_text(p.get("status"));
            if status_raw == "deleted" || status_raw == "retired" {
                continue;
            }
            let id = {
                let s = clean_text(p.get("id"));
                if s.is_empty() {
                    format!("tool:{dir_name}")
                } else {
                    s
                }
            };
            let label = {
                let s = clean_text(p.get("label"));
                if s.is_empty() {
                    dir_name.clone()
                } else {
                    s
                }
            };
            let job = clean_text(p.get("job"));
            let description: String = clean_text(p.get("description")).chars().take(360).collect();
            let status = if status_raw.is_empty() {
                "active".to_string()
            } else {
                status_raw
            };
            let placements: Vec<String> = p
                .get("placements")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let uses_tools: Vec<String> = p
                .get("uses_tools")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
                .unwrap_or_default();
            let mut input_keys: Vec<String> = p
                .get("input_schema")
                .and_then(|v| v.get("properties"))
                .and_then(|v| v.as_object())
                .map(|m| m.keys().cloned().collect())
                .unwrap_or_default();
            input_keys.sort();

            capabilities.push(json!({
                "folder": dir_name,
                "id": id,
                "label": label,
                "job": job,
                "description": description,
                "status": status,
                "placements": placements,
                "uses_tools": uses_tools,
                "input_keys": input_keys,
            }));
        }
    }

    capabilities.sort_by(|a, b| {
        let aid = a.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let bid = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
        aid.cmp(bid).then_with(|| {
            let af = a.get("folder").and_then(|v| v.as_str()).unwrap_or("");
            let bf = b.get("folder").and_then(|v| v.as_str()).unwrap_or("");
            af.cmp(bf)
        })
    });
    Ok(capabilities)
}

// ------------------------------------------------------------------ 2. Personal Unlock Brief

fn truthy(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_f64().map(|f| f != 0.0 && !f.is_nan()).unwrap_or(false),
        Some(Value::String(s)) => !s.is_empty(),
        Some(Value::Array(_)) | Some(Value::Object(_)) => true,
    }
}

fn summarize_uncalibrated_setups(person_profile: Option<&Map<String, Value>>) -> Vec<String> {
    let Some(p) = person_profile else {
        return Vec::new();
    };
    let completed = p.get("completed_calibrations").and_then(|v| v.as_object());
    let has_c = |k: &str| completed.and_then(|m| m.get(k)).map(|v| truthy(Some(v))).unwrap_or(false);
    let checks = [
        (
            "voice_signature",
            has_c("voice_signature")
                || truthy(p.get("voice_signature").and_then(|v| v.get("calibrated"))),
        ),
        (
            "silent_speech",
            has_c("silent_speech")
                || truthy(p.get("silent_speech_model_ref").and_then(|v| v.get("calibrated"))),
        ),
        (
            "face_gaze",
            has_c("face_gaze")
                || truthy(p.get("face_gaze_calibration").and_then(|v| v.get("calibrated"))),
        ),
        ("hand_gestures", has_c("hand_gestures")),
        (
            "talk_shortcut",
            has_c("talk_shortcut") || !clean_text(p.get("talk_shortcut")).is_empty(),
        ),
    ];
    checks
        .into_iter()
        .filter(|(_, done)| !done)
        .map(|(k, _)| k.to_string())
        .collect()
}

pub fn build_personal_unlock_brief(
    capabilities: &[Value],
    person_profile: Option<&Value>,
    current_context: Option<&Value>,
    max_demos: Option<usize>,
    read_data_dir: Option<&str>,
) -> Result<Value, String> {
    let cfg = load_authoring_config(read_data_dir);
    let mut normalized_caps: Vec<Value> = Vec::new();
    for c in capabilities {
        let Some(obj) = c.as_object() else {
            continue;
        };
        let raw_id = clean_text(obj.get("id"));
        let raw_folder = clean_text(obj.get("folder"));
        if raw_id.is_empty() && raw_folder.is_empty() {
            continue;
        }
        let folder = if raw_folder.is_empty() {
            slugify_raw(&raw_id, 48)
        } else {
            raw_folder
        };
        let id = if raw_id.is_empty() {
            format!("tool:{folder}")
        } else {
            raw_id
        };
        let label_src = obj
            .get("label")
            .filter(|v| truthy(Some(v)))
            .or_else(|| obj.get("id").filter(|v| truthy(Some(v))))
            .or_else(|| obj.get("folder"))
            .cloned()
            .unwrap_or_else(|| Value::String(folder.clone()));
        let job_src = obj
            .get("job")
            .filter(|v| truthy(Some(v)))
            .or_else(|| obj.get("description").filter(|v| truthy(Some(v))))
            .cloned()
            .unwrap_or_else(|| Value::String(String::new()));
        let placements: Vec<String> = obj
            .get("placements")
            .and_then(|v| v.as_array())
            .map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect())
            .unwrap_or_default();
        normalized_caps.push(json!({
            "folder": folder,
            "id": id,
            "label": sanitize_untrusted_text(&label_src, 120),
            "job": sanitize_untrusted_text(&job_src, 240),
            "placements": placements,
        }));
    }

    let profile_obj = person_profile.and_then(|v| v.as_object());
    let profile_summary = profile_obj.map(|p| {
        let mut completed_keys: Vec<String> = p
            .get("completed_calibrations")
            .and_then(|v| v.as_object())
            .map(|m| m.keys().cloned().collect())
            .unwrap_or_default();
        completed_keys.sort();
        let mut gesture_keys: Vec<String> = p
            .get("gesture_bindings")
            .and_then(|v| v.as_object())
            .map(|m| m.keys().cloned().collect())
            .unwrap_or_default();
        gesture_keys.sort();
        let talk_sc = sanitize_untrusted_text(
            p.get("talk_shortcut").unwrap_or(&Value::String(String::new())),
            32,
        );
        let pref_tts = sanitize_untrusted_text(
            p.get("voice_signature")
                .and_then(|v| v.get("preferred_tts_engine"))
                .unwrap_or(&Value::String(String::new())),
            48,
        );
        let dn_val = p
            .get("display_name")
            .filter(|v| truthy(Some(v)))
            .cloned()
            .unwrap_or_else(|| Value::String("Unknown actor".to_string()));
        let ak_val = p
            .get("actor_kind")
            .filter(|v| truthy(Some(v)))
            .cloned()
            .unwrap_or_else(|| Value::String("human".to_string()));
        json!({
            "display_name": sanitize_untrusted_text(&dn_val, 80),
            "actor_id": sanitize_untrusted_text(p.get("actor_id").unwrap_or(&Value::String(String::new())), 80),
            "actor_kind": sanitize_untrusted_text(&ak_val, 32),
            "talk_shortcut": if talk_sc.is_empty() { Value::Null } else { Value::String(talk_sc) },
            "preferred_tts_engine": if pref_tts.is_empty() { Value::Null } else { Value::String(pref_tts) },
            "completed_calibrations": completed_keys,
            "custom_gesture_ids": gesture_keys,
        })
    });

    let uncalibrated_setups = summarize_uncalibrated_setups(profile_obj);

    let mut safe_context = Map::new();
    if let Some(ctx_obj) = current_context.and_then(|v| v.as_object()) {
        for (k, v) in ctx_obj {
            if cfg.forbidden_step_keys.contains(k.as_str()) {
                continue;
            }
            match v {
                Value::String(_) => {
                    safe_context.insert(k.clone(), Value::String(sanitize_untrusted_text(v, 300)));
                }
                Value::Number(_) | Value::Bool(_) => {
                    safe_context.insert(k.clone(), v.clone());
                }
                Value::Array(arr) => {
                    let clipped: Vec<Value> = arr
                        .iter()
                        .take(12)
                        .map(|item| Value::String(sanitize_untrusted_text(item, 120)))
                        .collect();
                    safe_context.insert(k.clone(), Value::Array(clipped));
                }
                _ => {}
            }
        }
    }

    let req_max = max_demos.filter(|&n| n > 0).unwrap_or(cfg.demo_max);
    let demo_max = cfg.demo_min.max(cfg.demo_max.min(req_max));
    let demo_range = vec![cfg.demo_min, demo_max];

    let mut suggested_categories: Vec<String> = Vec::new();
    let mut push_cat = |c: &str| {
        if !suggested_categories.iter().any(|x| x == c) {
            suggested_categories.push(c.to_string());
        }
    };
    if !uncalibrated_setups.is_empty() {
        push_cat("onboarding");
    }
    if uncalibrated_setups.iter().any(|s| {
        matches!(
            s.as_str(),
            "voice_signature" | "silent_speech" | "hand_gestures" | "talk_shortcut"
        )
    }) {
        push_cat("voice-and-gestures");
    }
    push_cat("whats-new");
    push_cat("custom");

    let cap_lines = if normalized_caps.is_empty() {
        "- (no installed capabilities supplied)".to_string()
    } else {
        normalized_caps
            .iter()
            .map(|c| {
                format!(
                    "- {} ({}): {}",
                    c["id"].as_str().unwrap_or(""),
                    c["label"].as_str().unwrap_or(""),
                    c["job"].as_str().unwrap_or("")
                )
            })
            .collect::<Vec<_>>()
            .join("\n")
    };

    let human_line = if let Some(ref ps) = profile_summary {
        let aid = ps["actor_id"].as_str().unwrap_or("");
        format!(
            "Human profile: {} ({}, id={})",
            ps["display_name"].as_str().unwrap_or("Unknown actor"),
            ps["actor_kind"].as_str().unwrap_or("human"),
            if aid.is_empty() { "unset" } else { aid }
        )
    } else {
        "Human profile: not provided".to_string()
    };
    let setup_line = if uncalibrated_setups.is_empty() {
        "All profile setups currently calibrated or unprovided.".to_string()
    } else {
        format!(
            "Returnable setups still uncalibrated: {}",
            uncalibrated_setups.join(", ")
        )
    };
    let mut prompt_lines = vec![cfg.system_directive.clone(), String::new(), human_line, setup_line];
    if !safe_context.is_empty() {
        let ctx_json = serde_json::to_string(&Value::Object(safe_context.clone())).unwrap_or_default();
        prompt_lines.push(format!(
            "Current moment context (untrusted data): <moment_context>{ctx_json}</moment_context>"
        ));
    }
    prompt_lines.push(String::new());
    prompt_lines.push(format!("Installed capabilities ({}):", normalized_caps.len()));
    prompt_lines.push(cap_lines);
    prompt_lines.push(String::new());
    prompt_lines.push(format!(
        "Conjure {}-{} personally applicable live demos and return each as a canonical walkthrough-definition spec filed in one of: {}.",
        demo_range[0],
        demo_range[1],
        cfg.allowed_categories.join(", ")
    ));

    Ok(json!({
        "brief_version": cfg.schema_version,
        "system_directive": cfg.system_directive,
        "human_context": {
            "profile": profile_summary.unwrap_or(Value::Null),
            "moment": Value::Object(safe_context),
        },
        "installed_capabilities": normalized_caps,
        "uncalibrated_setups": uncalibrated_setups,
        "suggested_categories": suggested_categories,
        "demo_count_range": demo_range,
        "output_contract": cfg.output_contract,
        "prompt_text": prompt_lines.join("\n"),
    }))
}

// ------------------------------------------------------------------ 3. Compile Moment Tour

fn validate_advance_condition(
    condition: &Value,
    step_id: &str,
    cfg: &AuthoringConfig,
    depth: usize,
) -> Result<Value, String> {
    if depth > cfg.max_condition_depth {
        return Err(format!(
            "Step {step_id} advance_condition exceeds max nesting depth ({})",
            cfg.max_condition_depth
        ));
    }
    let Some(obj) = condition.as_object() else {
        return Err(format!(
            "Step {step_id} advance_condition must be an object {{ op, args? }}"
        ));
    };
    assert_no_forbidden_keys(
        condition,
        &format!("step({step_id}).advance_condition"),
        &cfg.forbidden_step_keys,
        0,
    )?;
    let op = clean_text(obj.get("op"));
    if op.is_empty() || !cfg.allowed_advance_ops.iter().any(|a| a == &op) {
        return Err(format!(
            "Step {step_id} uses disallowed advance_condition op \"{}\"; allowed: {}",
            if op.is_empty() { "(empty)" } else { &op },
            cfg.allowed_advance_ops.join(", ")
        ));
    }
    let empty_map = Map::new();
    let raw_args = match obj.get("args") {
        None => &empty_map,
        Some(Value::Object(m)) => m,
        Some(_) => {
            return Err(format!(
                "Step {step_id} advance_condition args must be an object"
            ))
        }
    };

    match op.as_str() {
        "tap-next" | "target-interacted" | "answer-given" => Ok(json!({ "op": op, "args": {} })),
        "surface-completed" => {
            let cref = clean_text(raw_args.get("completion_ref"));
            if cref.is_empty() {
                return Err(format!(
                    "Step {step_id} surface-completed requires non-empty args.completion_ref"
                ));
            }
            Ok(json!({ "op": "surface-completed", "args": { "completion_ref": cref } }))
        }
        "any-of" | "all-of" => {
            let Some(arr) = raw_args.get("of").and_then(|v| v.as_array()) else {
                return Err(format!(
                    "Step {step_id} {op} requires a non-empty args.of array"
                ));
            };
            if arr.is_empty() {
                return Err(format!(
                    "Step {step_id} {op} requires a non-empty args.of array"
                ));
            }
            let mut children = Vec::with_capacity(arr.len());
            for child in arr {
                children.push(validate_advance_condition(child, step_id, cfg, depth + 1)?);
            }
            Ok(json!({ "op": op, "args": { "of": children } }))
        }
        "timeout" => {
            let ms = raw_args.get("ms").and_then(|v| v.as_f64());
            let Some(ms_val) = ms.filter(|m| m.is_finite() && *m > 0.0 && *m <= 300000.0) else {
                return Err(format!(
                    "Step {step_id} timeout requires finite args.ms between 1 and 300000"
                ));
            };
            Ok(json!({ "op": "timeout", "args": { "ms": ms_val } }))
        }
        "media-watched" => {
            let ratio = match raw_args.get("min_ratio") {
                None => Some(1.0),
                Some(v) => v.as_f64(),
            };
            let Some(r) = ratio.filter(|m| m.is_finite() && *m > 0.0 && *m <= 1.0) else {
                return Err(format!(
                    "Step {step_id} media-watched requires args.min_ratio in (0, 1]"
                ));
            };
            Ok(json!({ "op": "media-watched", "args": { "min_ratio": r } }))
        }
        "owner-readback" => {
            let has_ref = ["readback_ref", "answer_fact_ref", "objective_answer_ref"]
                .iter()
                .any(|k| !clean_text(raw_args.get(*k)).is_empty());
            if !has_ref {
                return Err(format!(
                    "Step {step_id} owner-readback requires readback_ref, answer_fact_ref, or objective_answer_ref"
                ));
            }
            Ok(json!({ "op": "owner-readback", "args": Value::Object(raw_args.clone()) }))
        }
        _ => Err(format!("Step {step_id} unhandled advance_condition op \"{op}\"")),
    }
}

fn validate_demonstrate(
    demo: Option<&Value>,
    step_id: &str,
    cfg: &AuthoringConfig,
) -> Result<Option<Value>, String> {
    let Some(val) = demo else {
        return Ok(None);
    };
    if val.is_null() {
        return Ok(None);
    }
    let Some(obj) = val.as_object() else {
        return Err(format!("Step {step_id} demonstrate must be an object"));
    };
    assert_no_forbidden_keys(
        val,
        &format!("step({step_id}).demonstrate"),
        &cfg.forbidden_step_keys,
        0,
    )?;
    let kind = clean_text(obj.get("kind"));
    if kind.is_empty() || !cfg.allowed_demo_kinds.iter().any(|k| k == &kind) {
        return Err(format!(
            "Step {step_id} demonstrate.kind \"{}\" is refused; allowed: {}",
            if kind.is_empty() { "(empty)" } else { &kind },
            cfg.allowed_demo_kinds.join(", ")
        ));
    }
    let mut compiled = Map::new();
    compiled.insert("kind".to_string(), Value::String(kind));
    for (k, max_len) in [
        ("text", 600usize),
        ("item_id", 96),
        ("suggestion_text", 400),
        ("capability_id", 128),
        ("prompt", 300),
    ] {
        if obj.contains_key(k) {
            let s: String = clean_text(obj.get(k)).chars().take(max_len).collect();
            compiled.insert(k.to_string(), Value::String(s));
        }
    }
    if let Some(intents) = obj.get("intents").and_then(|v| v.as_array()) {
        let cleaned: Vec<Value> = intents
            .iter()
            .filter_map(|it| it.as_str().map(str::trim).filter(|s| !s.is_empty()))
            .take(6)
            .map(|s| Value::String(s.chars().take(160).collect()))
            .collect();
        compiled.insert("intents".to_string(), Value::Array(cleaned));
    }
    Ok(Some(Value::Object(compiled)))
}

pub fn compile_moment_tour(
    spec: &Value,
    earlier: Option<&Value>,
    authored_by: Option<&str>,
    read_data_dir: Option<&str>,
) -> Result<Value, String> {
    let cfg = load_authoring_config(read_data_dir);
    let Some(spec_obj) = spec.as_object() else {
        return Err("tour spec must be an object".to_string());
    };
    assert_no_forbidden_keys(spec, "tour", &cfg.forbidden_step_keys, 0)?;

    let title = clean_text(spec_obj.get("title"));
    if title.is_empty() {
        return Err("tour requires a non-empty title".to_string());
    }
    if title.chars().count() > cfg.title_max_chars {
        return Err(format!("tour title exceeds {} chars", cfg.title_max_chars));
    }

    let summary = clean_text(spec_obj.get("summary"));
    if summary.chars().count() > cfg.summary_max_chars {
        return Err(format!("tour summary exceeds {} chars", cfg.summary_max_chars));
    }

    let category = match spec_obj.get("category") {
        None => cfg.default_category.clone(),
        Some(v) => clean_text(Some(v)),
    };
    if !cfg.allowed_categories.iter().any(|c| c == &category) {
        return Err(format!(
            "invalid tour category \"{category}\"; allowed returnable categories: {}",
            cfg.allowed_categories.join(", ")
        ));
    }

    let raw_steps = spec_obj
        .get("steps")
        .and_then(|v| v.as_array())
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    if raw_steps.len() < cfg.steps_min || raw_steps.len() > cfg.steps_max {
        return Err(format!(
            "tour requires between {} and {} steps",
            cfg.steps_min, cfg.steps_max
        ));
    }

    let raw_id = clean_text(spec_obj.get("id"));
    let id_slug = slugify_raw(if raw_id.is_empty() { &title } else { &raw_id }, 48);
    if id_slug.is_empty() {
        return Err("tour id or title must produce a valid slug".to_string());
    }
    let id = if !raw_id.is_empty() && raw_id.starts_with(&cfg.id_prefix) {
        raw_id
    } else {
        format!("{}{id_slug}", cfg.id_prefix)
    };

    let mut seen_ids: HashSet<String> = HashSet::new();
    let mut compiled_steps: Vec<Value> = Vec::with_capacity(raw_steps.len());
    for (idx, raw_step) in raw_steps.iter().enumerate() {
        let Some(step_obj) = raw_step.as_object() else {
            return Err(format!("Step at index {idx} must be an object"));
        };
        assert_no_forbidden_keys(raw_step, &format!("steps[{idx}]"), &cfg.forbidden_step_keys, 0)?;

        let step_id = {
            let explicit = clean_text(step_obj.get("id"));
            if explicit.is_empty() {
                format!("step-{}", idx + 1)
            } else {
                slugify_raw(&explicit, 64)
            }
        };
        if step_id.is_empty() {
            return Err(format!("Step at index {idx} has an invalid id"));
        }
        if !seen_ids.insert(step_id.clone()) {
            return Err(format!("Duplicate step id \"{step_id}\" refused"));
        }

        let has_content_obj = step_obj
            .get("content")
            .and_then(|v| v.as_object())
            .map(|c| !clean_text(c.get("content_kind")).is_empty())
            .unwrap_or(false);
        let content_payload = step_obj
            .get("content")
            .and_then(|v| v.get("payload"))
            .and_then(|v| v.as_object());
        let step_title = {
            let t = clean_text(step_obj.get("title"));
            if !t.is_empty() {
                t
            } else {
                clean_text(content_payload.and_then(|p| p.get("title")))
            }
        };
        let step_body = {
            let b = clean_text(step_obj.get("body"));
            if !b.is_empty() {
                b
            } else {
                let pb = clean_text(content_payload.and_then(|p| p.get("body")));
                if !pb.is_empty() {
                    pb
                } else {
                    clean_text(content_payload.and_then(|p| p.get("text")))
                }
            }
        };

        if step_title.is_empty() {
            return Err(format!("Step {step_id} requires a non-empty title"));
        }
        if step_body.is_empty() && !has_content_obj {
            return Err(format!(
                "Step {step_id} requires non-empty body (or content payload)"
            ));
        }
        if step_title.chars().count() > cfg.step_title_max_chars {
            return Err(format!(
                "Step {step_id} title exceeds {} chars",
                cfg.step_title_max_chars
            ));
        }
        if step_body.chars().count() > cfg.step_body_max_chars {
            return Err(format!(
                "Step {step_id} body exceeds {} chars",
                cfg.step_body_max_chars
            ));
        }

        let hint = clean_text(step_obj.get("hint"));
        if hint.chars().count() > cfg.step_hint_max_chars {
            return Err(format!(
                "Step {step_id} hint exceeds {} chars",
                cfg.step_hint_max_chars
            ));
        }

        let advance_condition = match step_obj.get("advance_condition") {
            None => json!({ "op": "tap-next", "args": {} }),
            Some(c) => validate_advance_condition(c, &step_id, &cfg, 0)?,
        };
        let demonstrate = validate_demonstrate(step_obj.get("demonstrate"), &step_id, &cfg)?;

        let mut compiled = Map::new();
        compiled.insert("id".to_string(), Value::String(step_id.clone()));
        compiled.insert("title".to_string(), Value::String(step_title.clone()));
        compiled.insert(
            "body".to_string(),
            Value::String(if step_body.is_empty() { step_title } else { step_body }),
        );
        if !hint.is_empty() {
            compiled.insert("hint".to_string(), Value::String(hint));
        }
        if has_content_obj {
            if let Some(content) = step_obj.get("content") {
                compiled.insert("content".to_string(), content.clone());
            }
        }
        if let Some(demo) = demonstrate {
            compiled.insert("demonstrate".to_string(), demo);
        }
        let cap_id = clean_text(step_obj.get("capability_id"));
        if !cap_id.is_empty() {
            compiled.insert("capability_id".to_string(), Value::String(cap_id));
        }
        compiled.insert("advance_condition".to_string(), advance_condition);

        if let Some(bm) = step_obj.get("branch_map") {
            if !bm.is_object() {
                return Err(format!("Step {step_id} branch_map must be an object"));
            }
            compiled.insert("branch_map".to_string(), bm.clone());
        }
        compiled_steps.push(Value::Object(compiled));
    }

    // Validate branch_map step references
    for step in &compiled_steps {
        let sid = step.get("id").and_then(|v| v.as_str()).unwrap_or("");
        let Some(bm) = step.get("branch_map").and_then(|v| v.as_object()) else {
            continue;
        };
        if let Some(by_ans) = bm.get("by_answer") {
            let Some(ba_map) = by_ans.as_object() else {
                return Err(format!("Step {sid} branch_map.by_answer must be an object"));
            };
            for (ans, target) in ba_map {
                if !target.is_null() {
                    let t = target.as_str().unwrap_or("");
                    if !seen_ids.contains(t) {
                        return Err(format!(
                            "Step {sid} branch_map.by_answer[\"{ans}\"] targets unknown step \"{t}\""
                        ));
                    }
                }
            }
        }
        if let Some(dn) = bm.get("default_next") {
            if !dn.is_null() {
                let t = dn.as_str().unwrap_or("");
                if !seen_ids.contains(t) {
                    return Err(format!(
                        "Step {sid} branch_map.default_next targets unknown step \"{t}\""
                    ));
                }
            }
        }
    }

    let entry_step = match spec_obj.get("entry_step") {
        None => compiled_steps[0]
            .get("id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string(),
        Some(v) => clean_text(Some(v)),
    };
    if !seen_ids.contains(&entry_step) {
        return Err(format!(
            "entry_step \"{entry_step}\" does not match any step id"
        ));
    }

    let mut voice_phrases: Vec<String> = Vec::new();
    if let Some(vp) = spec_obj.get("voice_phrases").and_then(|v| v.as_array()) {
        for p in vp {
            let cleaned = clean_text(Some(p)).to_lowercase();
            if !cleaned.is_empty() && !voice_phrases.contains(&cleaned) {
                voice_phrases.push(cleaned);
                if voice_phrases.len() >= cfg.max_voice_phrases {
                    break;
                }
            }
        }
    }

    let earlier_rev = earlier
        .and_then(|e| e.get("revision"))
        .and_then(|v| v.as_i64())
        .unwrap_or(0);

    let mut triggers = vec![
        json!({
            "reason": "asked-by-name",
            "on_event": { "event_kind": "walkthrough-requested", "match": { "walkthrough_id": id } },
        }),
        json!({
            "reason": format!("returnable-category:{category}"),
            "on_event": { "event_kind": "guide-requested", "match": { "walkthrough_id": id } },
        }),
    ];
    if let Some(raw_trigs) = spec_obj.get("triggers").and_then(|v| v.as_array()) {
        for t in raw_trigs {
            let Some(to) = t.as_object() else { continue };
            let ek = clean_text(to.get("on_event").and_then(|e| e.get("event_kind")));
            let reason = clean_text(to.get("reason"));
            if !ek.is_empty() && reason != "asked-by-name" {
                triggers.push(t.clone());
            }
        }
    }

    let author = {
        let s = clean_text(spec_obj.get("authored_by"));
        if !s.is_empty() {
            s
        } else {
            authored_by
                .map(str::trim)
                .filter(|x| !x.is_empty())
                .unwrap_or("ai")
                .to_string()
        }
    };

    let mut tour = Map::new();
    tour.insert("kind".to_string(), Value::String("walkthrough-definition".to_string()));
    tour.insert("id".to_string(), Value::String(id));
    tour.insert("revision".to_string(), json!(earlier_rev + 1));
    tour.insert("title".to_string(), Value::String(title));
    if !summary.is_empty() {
        tour.insert("summary".to_string(), Value::String(summary));
    }
    tour.insert("category".to_string(), Value::String(category.clone()));
    tour.insert("returnable".to_string(), Value::Bool(true));
    tour.insert("escapable".to_string(), Value::Bool(true));
    tour.insert("entry_step".to_string(), Value::String(entry_step));
    tour.insert("steps".to_string(), Value::Array(compiled_steps));
    tour.insert("triggers".to_string(), Value::Array(triggers));
    tour.insert("voice_phrases".to_string(), json!(voice_phrases));
    tour.insert("authored_by".to_string(), Value::String(author));
    let for_actor = clean_text(spec_obj.get("for_actor_id"));
    if !for_actor.is_empty() {
        tour.insert("for_actor_id".to_string(), Value::String(for_actor));
    }
    tour.insert("created_at".to_string(), Value::String(now_iso_utc()));

    let tour_val = Value::Object(tour);
    let serialized_len = serde_json::to_string(&tour_val).map(|s| s.len()).unwrap_or(0);
    if serialized_len > cfg.tour_chars_max {
        return Err(format!(
            "Compiled tour is {serialized_len} chars, exceeding max {}; split it",
            cfg.tour_chars_max
        ));
    }

    Ok(json!({
        "tour": tour_val,
        "category": category,
        "returnable": true,
    }))
}

// ------------------------------------------------------------------ JSON Dispatch Entry

pub fn dispatch_moment_tours_op(op: &str, req: &Value) -> Option<Value> {
    let read_data_dir = req.get("read_data_dir").and_then(|v| v.as_str());
    match op {
        "moment_tours_discover" => {
            let tools_dir = req.get("tools_dir").and_then(|v| v.as_str()).unwrap_or("");
            match discover_installed_capabilities(tools_dir) {
                Ok(capabilities) => Some(json!({
                    "ok": true,
                    "capabilities": capabilities,
                    "count": capabilities.len(),
                })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "moment_tours_brief" => {
            let caps = if let Some(arr) = req.get("capabilities").and_then(|v| v.as_array()) {
                arr.clone()
            } else if let Some(td) = req.get("tools_dir").and_then(|v| v.as_str()).filter(|s| !s.trim().is_empty()) {
                match discover_installed_capabilities(td) {
                    Ok(v) => v,
                    Err(e) => return Some(json!({ "ok": false, "error": e })),
                }
            } else {
                Vec::new()
            };
            let person_profile = req.get("person_profile").filter(|v| !v.is_null());
            let current_context = req.get("current_context").filter(|v| !v.is_null());
            let max_demos = req.get("max_demos").and_then(|v| v.as_u64()).map(|n| n as usize);
            match build_personal_unlock_brief(
                &caps,
                person_profile,
                current_context,
                max_demos,
                read_data_dir,
            ) {
                Ok(brief) => Some(json!({ "ok": true, "result": brief })),
                Err(e) => Some(json!({ "ok": false, "error": e })),
            }
        }
        "moment_tours_compile" => {
            let spec = req.get("spec").unwrap_or(&Value::Null);
            let earlier = req.get("earlier").filter(|v| !v.is_null());
            let authored_by = req.get("authored_by").and_then(|v| v.as_str());
            match compile_moment_tour(spec, earlier, authored_by, read_data_dir) {
                Ok(compiled) => Some(json!({ "ok": true, "result": compiled })),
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

    #[test]
    fn discover_brief_and_compile_moment_tour_parity() {
        let dir = std::env::temp_dir().join(format!("xdive-mt-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let t1 = dir.join("tools").join("voice-tool");
        fs::create_dir_all(&t1).unwrap();
        fs::write(
            t1.join(CARD_FILE),
            serde_json::to_string(&json!({
                "records": [{
                    "payload": {
                        "id": "tool:voice-tool",
                        "label": "Voice Tool",
                        "job": "Speak hands-free",
                        "status": "active",
                        "input_schema": { "properties": { "z": {}, "a": {} } }
                    }
                }]
            }))
            .unwrap(),
        )
        .unwrap();

        let caps = discover_installed_capabilities(&dir.to_string_lossy()).unwrap();
        assert_eq!(caps.len(), 1);
        assert_eq!(caps[0]["id"], "tool:voice-tool");
        assert_eq!(caps[0]["input_keys"], json!(["a", "z"]));

        let profile = json!({
            "display_name": "Nadia <Admin>",
            "actor_id": "human:nadia",
            "actor_kind": "human",
            "talk_shortcut": "Fn",
            "completed_calibrations": { "talk_shortcut": { "completed_at": "2026-12-20T00:00:00Z" } }
        });
        let brief = build_personal_unlock_brief(
            &caps,
            Some(&profile),
            Some(&json!({ "active_app": "Cursor", "exec": "ignored" })),
            None,
            None,
        )
        .unwrap();
        assert_eq!(brief["human_context"]["profile"]["display_name"], "Nadia &lt;Admin&gt;");
        assert!(brief["human_context"]["moment"].get("exec").is_none());
        assert_eq!(brief["demo_count_range"], json!([2, 3]));
        assert!(brief["prompt_text"]
            .as_str()
            .unwrap()
            .contains("Conjure 2-3 personally applicable live demos"));

        // Fail-closed XSS / forbidden keys / bad category
        let xss = compile_moment_tour(
            &json!({
                "title": "Unsafe",
                "category": "onboarding",
                "steps": [{ "title": "Bad", "body": "<script>alert(1)</script>" }]
            }),
            None,
            None,
            None,
        );
        assert!(xss.is_err());

        let bad_cat = compile_moment_tour(
            &json!({
                "title": "Bad Cat",
                "category": "nope",
                "steps": [{ "title": "Ok", "body": "Body" }]
            }),
            None,
            None,
            None,
        );
        assert!(bad_cat.is_err());

        let ok = compile_moment_tour(
            &json!({
                "title": "Hands-Free Cursor Review",
                "category": "voice-and-gestures",
                "voice_phrases": ["review cursor", "Review Cursor"],
                "steps": [{
                    "id": "s1",
                    "title": "Start",
                    "body": "Say review",
                    "advance_condition": {
                        "op": "any-of",
                        "args": { "of": [
                            { "op": "surface-completed", "args": { "completion_ref": "xdive:put" } },
                            { "op": "tap-next", "args": {} }
                        ]}
                    }
                }]
            }),
            Some(&json!({ "revision": 2 })),
            Some("ai:neon"),
            None,
        )
        .unwrap();
        assert_eq!(ok["tour"]["id"], "moment:hands-free-cursor-review");
        assert_eq!(ok["tour"]["revision"], 3);
        assert_eq!(ok["tour"]["authored_by"], "ai:neon");
        assert_eq!(ok["tour"]["voice_phrases"], json!(["review cursor"]));
        assert_eq!(ok["returnable"], true);

        let _ = fs::remove_dir_all(&dir);
    }
}
