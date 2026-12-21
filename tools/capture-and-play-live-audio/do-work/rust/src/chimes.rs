//! Non-blocking N x N procedural micro-chimes, custom audio files, and DATA-driven sound-design playback.
//!
//! Full Rust port of `chimes.py` following Pattern 5 (Config + `validate()`) and Pattern 81
//! (Enum Dissolution — zero hardcoded chime/pack/engine enums; everything is open string DATA).

use crate::error::LiveAudioError;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::f64::consts::PI;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, SyncSender};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

pub const DEFAULT_CHIMES_CATALOG_JSON: &str = include_str!("../../../read-data/chimes.json");
pub const DEFAULT_SOUND_DESIGN_CATALOG_JSON: &str =
    include_str!("../../../read-data/sound-design-catalog.json");

pub const ALLOWED_AUDIO_EXTENSIONS: &[&str] = &[
    ".wav", ".mp3", ".m4a", ".aiff", ".aif", ".ogg", ".flac", ".caf",
];

/// Strict safety bounds for procedural chime synthesis before allocating PCM buffers.
pub const MIN_CHIME_SAMPLE_RATE: u32 = 8_000;
pub const MAX_CHIME_SAMPLE_RATE: u32 = 192_000;
pub const MAX_CHIME_DURATION_MS: f64 = 60_000.0;
pub const MAX_CHIME_NOTES: usize = 256;

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct HarmonicSpec {
    #[serde(default = "default_harmonic_ratio")]
    pub ratio: f64,
    #[serde(default = "default_harmonic_gain")]
    pub gain: f64,
}

fn default_harmonic_ratio() -> f64 {
    2.0
}
fn default_harmonic_gain() -> f64 {
    0.15
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ChimeNoteSpec {
    #[serde(default = "default_freq_hz")]
    pub freq_hz: f64,
    #[serde(default)]
    pub freq_end_hz: Option<f64>,
    #[serde(default)]
    pub start_ms: f64,
    #[serde(default = "default_duration_ms")]
    pub duration_ms: f64,
    #[serde(default = "default_note_gain")]
    pub gain: f64,
    #[serde(default = "default_attack_ms")]
    pub attack_ms: f64,
    #[serde(default)]
    pub decay_ms: Option<f64>,
    #[serde(default)]
    pub harmonics: Vec<HarmonicSpec>,
}

fn default_freq_hz() -> f64 {
    523.25
}
fn default_duration_ms() -> f64 {
    80.0
}
fn default_note_gain() -> f64 {
    0.75
}
fn default_attack_ms() -> f64 {
    3.0
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ChimesCatalogConfig {
    #[serde(default = "default_sample_rate")]
    pub default_sample_rate_hz: u32,
    #[serde(default = "default_volume")]
    pub default_volume: f64,
    #[serde(default = "default_sound")]
    pub default_sound: String,
    #[serde(default)]
    pub presets: HashMap<String, Value>,
    #[serde(default)]
    pub generator_protocols: HashMap<String, Value>,
}

fn default_sample_rate() -> u32 {
    24_000
}
fn default_volume() -> f64 {
    0.55
}
fn default_sound() -> String {
    "chime:soft-marimba".to_string()
}

impl ChimesCatalogConfig {
    pub fn load_default() -> Result<Self, LiveAudioError> {
        let cfg: Self = serde_json::from_str(DEFAULT_CHIMES_CATALOG_JSON).map_err(|e| {
            LiveAudioError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, LiveAudioError> {
        let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| LiveAudioError::Io {
            message: format!("failed to read chimes catalog {}: {e}", path.as_ref().display()),
        })?;
        let cfg: Self = serde_json::from_str(&raw).map_err(|e| LiveAudioError::InvalidJson {
            message: e.to_string(),
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<(), LiveAudioError> {
        if self.default_sample_rate_hz == 0 || self.default_sample_rate_hz > 192_000 {
            return Err(LiveAudioError::ConfigValidation {
                field: "default_sample_rate_hz".to_string(),
                reason: "must be in 1..=192000".to_string(),
            });
        }
        if !(0.0..=1.0).contains(&self.default_volume) || !self.default_volume.is_finite() {
            return Err(LiveAudioError::ConfigValidation {
                field: "default_volume".to_string(),
                reason: "must be finite in [0.0, 1.0]".to_string(),
            });
        }
        Ok(())
    }

    pub fn to_value(&self) -> Value {
        serde_json::to_value(self).unwrap_or_else(|_| json!({}))
    }
}

pub fn load_chimes_catalog_value(path: Option<&Path>) -> Result<Value, LiveAudioError> {
    let raw = match path {
        Some(p) => std::fs::read_to_string(p).map_err(|e| LiveAudioError::Io {
            message: format!("failed to read {}: {e}", p.display()),
        })?,
        None => DEFAULT_CHIMES_CATALOG_JSON.to_string(),
    };
    serde_json::from_str(&raw).map_err(|e| LiveAudioError::InvalidJson {
        message: e.to_string(),
    })
}

pub fn load_sound_design_catalog_value(path: Option<&Path>) -> Result<Value, LiveAudioError> {
    let raw = match path {
        Some(p) => {
            if !p.is_file() {
                return Ok(json!({
                    "engines": {},
                    "sound_design_recipes": {},
                    "real_sound_policy": {}
                }));
            }
            std::fs::read_to_string(p).map_err(|e| LiveAudioError::Io {
                message: format!("failed to read {}: {e}", p.display()),
            })?
        }
        None => DEFAULT_SOUND_DESIGN_CATALOG_JSON.to_string(),
    };
    serde_json::from_str(&raw).map_err(|e| LiveAudioError::InvalidJson {
        message: e.to_string(),
    })
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SoundPolicy {
    pub mode: String,
    pub rule_id: Option<String>,
    pub disallow_procedural: bool,
    pub allow_neural_generation: bool,
    pub allow_recorded_files: bool,
}

pub fn list_sound_design_engines(
    catalog: &Value,
    capability: Option<&str>,
    compliant_only: bool,
) -> Vec<Value> {
    let Some(engines) = catalog.get("engines").and_then(|v| v.as_object()) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for (engine_id, row) in engines {
        let Some(map) = row.as_object() else {
            continue;
        };
        if let Some(cap) = capability {
            let has_cap = map
                .get("capabilities")
                .and_then(|v| v.as_array())
                .map(|arr| arr.iter().any(|c| c.as_str() == Some(cap)))
                .unwrap_or(false);
            if !has_cap {
                continue;
            }
        }
        if compliant_only
            && map.get("real_sound_rule_status").and_then(|v| v.as_str()) != Some("compliant")
        {
            continue;
        }
        let mut item = map.clone();
        item.insert("id".to_string(), Value::String(engine_id.clone()));
        out.push(Value::Object(item));
    }
    out
}

pub fn resolve_sound_policy(
    profile_chimes: Option<&Value>,
    sound_design_catalog: &Value,
) -> SoundPolicy {
    let policy_doc = sound_design_catalog
        .get("real_sound_policy")
        .and_then(|v| v.as_object());
    let modes = policy_doc
        .and_then(|p| p.get("modes"))
        .and_then(|v| v.as_object());
    let mut mode_name = policy_doc
        .and_then(|p| p.get("default_mode"))
        .and_then(|v| v.as_str())
        .unwrap_or("permissive_micro_chimes")
        .to_string();

    let mut override_obj: Option<&Map<String, Value>> = None;
    if let Some(raw_override) = profile_chimes.and_then(|c| c.get("sound_policy")) {
        if let Some(s) = raw_override.as_str() {
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                mode_name = trimmed.to_string();
            }
        } else if let Some(m) = raw_override.as_object() {
            if let Some(ms) = m.get("mode").and_then(|v| v.as_str()) {
                let trimmed = ms.trim();
                if !trimmed.is_empty() {
                    mode_name = trimmed.to_string();
                }
            }
            override_obj = Some(m);
        }
    }

    let base = modes
        .and_then(|m| m.get(&mode_name))
        .and_then(|v| v.as_object());

    let flag = |key: &str, default_val: bool| -> bool {
        if let Some(ov) = override_obj.and_then(|m| m.get(key)).and_then(|v| v.as_bool()) {
            return ov;
        }
        base.and_then(|m| m.get(key))
            .and_then(|v| v.as_bool())
            .unwrap_or(default_val)
    };

    SoundPolicy {
        mode: mode_name,
        rule_id: policy_doc
            .and_then(|p| p.get("rule_id"))
            .and_then(|v| v.as_str())
            .map(String::from),
        disallow_procedural: flag("disallow_procedural", false),
        allow_neural_generation: flag("allow_neural_generation", true),
        allow_recorded_files: flag("allow_recorded_files", true),
    }
}

pub fn resolve_sound_design_recipe(recipe_id: &str, sound_design_catalog: &Value) -> Option<Value> {
    let trimmed = recipe_id.trim();
    let recipes = sound_design_catalog
        .get("sound_design_recipes")
        .and_then(|v| v.as_object())?;
    let mut row = recipes.get(trimmed)?.as_object()?.clone();
    row.insert("id".to_string(), Value::String(trimmed.to_string()));
    if let Some(engine_id) = row
        .get("engine")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        if let Some(eng) = sound_design_catalog
            .get("engines")
            .and_then(|v| v.get(engine_id))
            .filter(|v| v.is_object())
        {
            row.insert("engine_spec".to_string(), eng.clone());
        }
    }
    Some(Value::Object(row))
}

/// Validate a local loopback HTTP endpoint (strictly refusing non-loopback hosts for SSRF protection).
pub fn validate_loopback_endpoint(endpoint: &str) -> Result<String, LiveAudioError> {
    let trimmed = endpoint.trim();
    if trimmed.is_empty() {
        return Err(LiveAudioError::InvalidEndpointUrl {
            url: endpoint.to_string(),
            reason: "empty endpoint".to_string(),
        });
    }
    let rest = if let Some(r) = trimmed.strip_prefix("http://") {
        r
    } else if let Some(r) = trimmed.strip_prefix("https://") {
        r
    } else {
        return Err(LiveAudioError::InvalidEndpointUrl {
            url: endpoint.to_string(),
            reason: "unsupported endpoint scheme (expected http or https)".to_string(),
        });
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    if authority.contains('@') {
        return Err(LiveAudioError::InvalidEndpointUrl {
            url: endpoint.to_string(),
            reason: "endpoint must not carry userinfo".to_string(),
        });
    }
    let host = if authority.starts_with('[') {
        authority
            .split(']')
            .next()
            .unwrap_or("")
            .trim_start_matches('[')
            .to_lowercase()
    } else {
        authority.split(':').next().unwrap_or("").to_lowercase()
    };

    let is_loopback = host == "localhost"
        || host
            .parse::<IpAddr>()
            .map(|ip| ip.is_loopback())
            .unwrap_or(false);
    if !is_loopback {
        return Err(LiveAudioError::NonLoopbackEndpoint {
            host: host.clone(),
            message: format!("refused non-loopback sound generator endpoint host: '{host}'"),
        });
    }
    Ok(trimmed.to_string())
}

fn clamp_f64(v: f64, lo: f64, hi: f64) -> f64 {
    if !v.is_finite() {
        lo
    } else {
        v.clamp(lo, hi)
    }
}

fn strip_file_uri(uri: &str) -> String {
    let raw = uri.strip_prefix("file://").unwrap_or(uri);
    // Basic percent-decoding for %20 etc.
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex_str) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex_str, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn has_allowed_audio_ext(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| format!(".{}", e.to_lowercase()))
        .map(|ext| ALLOWED_AUDIO_EXTENSIONS.contains(&ext.as_str()))
        .unwrap_or(false)
}

pub fn normalize_sound_entry(
    raw_sound: Option<&Value>,
    catalog: &Value,
    sound_design_catalog: &Value,
) -> (String, Option<String>, Option<Value>) {
    let presets = catalog.get("presets").and_then(|v| v.as_object());
    let sd_recipes = sound_design_catalog
        .get("sound_design_recipes")
        .and_then(|v| v.as_object());
    let sd_engines = sound_design_catalog
        .get("engines")
        .and_then(|v| v.as_object());
    let default_sound_id = catalog
        .get("default_sound")
        .and_then(|v| v.as_str())
        .unwrap_or("chime:soft-marimba");

    let Some(val) = raw_sound else {
        return ("silent".to_string(), None, None);
    };
    if val.is_null() {
        return ("silent".to_string(), None, None);
    }

    if let Some(s) = val.as_str() {
        let r = s.trim();
        if r.is_empty() || r.eq_ignore_ascii_case("silent") {
            return (
                "silent".to_string(),
                Some("silent".to_string()),
                Some(json!({"kind": "silent"})),
            );
        }
        if let Some(rec_val) = sd_recipes.and_then(|m| m.get(r)) {
            if let Some(rec_obj) = rec_val.as_object() {
                if let Some(real_uri) = rec_obj
                    .get("real_sound_uri")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    return normalize_sound_entry(
                        Some(&Value::String(real_uri.to_string())),
                        catalog,
                        sound_design_catalog,
                    );
                }
                let mut rec = rec_obj.clone();
                let engine_id = rec
                    .get("engine")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("custom")
                    .to_string();
                rec.insert("kind".to_string(), Value::String("generate".to_string()));
                rec.insert("engine".to_string(), Value::String(engine_id.clone()));
                if !rec.contains_key("protocol") {
                    if let Some(proto) = sd_engines
                        .and_then(|e| e.get(&engine_id))
                        .and_then(|v| v.get("protocol"))
                        .and_then(|v| v.as_str())
                    {
                        rec.insert("protocol".to_string(), Value::String(proto.to_string()));
                    }
                }
                rec.entry("fallback_sound".to_string())
                    .or_insert_with(|| Value::String(default_sound_id.to_string()));
                return (
                    "generate".to_string(),
                    Some(r.to_string()),
                    Some(Value::Object(rec)),
                );
            }
        }
        if let Some(preset) = presets.and_then(|m| m.get(r)) {
            let kind = preset
                .get("kind")
                .and_then(|v| v.as_str())
                .unwrap_or("procedural")
                .to_string();
            return (kind, Some(r.to_string()), Some(preset.clone()));
        }
        if r.starts_with("file://") {
            let file_path = strip_file_uri(r);
            return (
                "file".to_string(),
                Some(r.to_string()),
                Some(json!({"kind": "file", "path": file_path, "uri": r})),
            );
        }
        if let Some(rest) = r.strip_prefix("generate:") {
            let mut parts = rest.splitn(2, ':');
            let engine = parts
                .next()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("custom")
                .to_string();
            let prompt = parts.next().map(str::trim).unwrap_or("").to_string();
            let mut spec = Map::new();
            spec.insert("kind".to_string(), Value::String("generate".to_string()));
            spec.insert("engine".to_string(), Value::String(engine.clone()));
            spec.insert("prompt".to_string(), Value::String(prompt));
            spec.insert(
                "fallback_sound".to_string(),
                Value::String(default_sound_id.to_string()),
            );
            if let Some(proto) = sd_engines
                .and_then(|e| e.get(&engine))
                .and_then(|v| v.get("protocol"))
                .and_then(|v| v.as_str())
            {
                spec.insert("protocol".to_string(), Value::String(proto.to_string()));
            }
            return (
                "generate".to_string(),
                Some(r.to_string()),
                Some(Value::Object(spec)),
            );
        }
        let expanded = expand_tilde_path(Path::new(r));
        if has_allowed_audio_ext(&expanded) {
            let path_str = expanded.display().to_string();
            let uri = if expanded.is_absolute() {
                format!("file://{path_str}")
            } else {
                path_str.clone()
            };
            return (
                "file".to_string(),
                Some(path_str.clone()),
                Some(json!({"kind": "file", "path": path_str, "uri": uri})),
            );
        }
        if let Some(preset) = presets.and_then(|m| m.get(default_sound_id)) {
            let kind = preset
                .get("kind")
                .and_then(|v| v.as_str())
                .unwrap_or("procedural")
                .to_string();
            return (kind, Some(default_sound_id.to_string()), Some(preset.clone()));
        }
        return ("silent".to_string(), None, None);
    }

    if let Some(obj) = val.as_object() {
        let mut data = obj.clone();
        if let Some(gen_rec) = data.get("generate_recipe").and_then(|v| v.as_object()) {
            let mut recipe = gen_rec.clone();
            recipe
                .entry("kind".to_string())
                .or_insert_with(|| Value::String("generate".to_string()));
            recipe
                .entry("engine".to_string())
                .or_insert_with(|| Value::String("custom".to_string()));
            recipe
                .entry("fallback_sound".to_string())
                .or_insert_with(|| Value::String(default_sound_id.to_string()));
            let engine = recipe
                .get("engine")
                .and_then(|v| v.as_str())
                .unwrap_or("custom");
            return (
                "generate".to_string(),
                Some(format!("generate:{engine}")),
                Some(Value::Object(recipe)),
            );
        }
        let kind = data
            .get("kind")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_lowercase();
        if kind == "silent" || data.get("silent") == Some(&Value::Bool(true)) {
            return (
                "silent".to_string(),
                Some("silent".to_string()),
                Some(json!({"kind": "silent"})),
            );
        }
        if kind == "generate" || data.contains_key("prompt") || data.contains_key("engine") {
            data.insert("kind".to_string(), Value::String("generate".to_string()));
            data.entry("engine".to_string())
                .or_insert_with(|| Value::String("custom".to_string()));
            data.entry("fallback_sound".to_string())
                .or_insert_with(|| Value::String(default_sound_id.to_string()));
            let engine = data
                .get("engine")
                .and_then(|v| v.as_str())
                .unwrap_or("custom")
                .to_string();
            return (
                "generate".to_string(),
                Some(format!("generate:{engine}")),
                Some(Value::Object(data)),
            );
        }
        if kind == "file" || data.contains_key("path") || data.contains_key("uri") {
            let uri_val = data
                .get("uri")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let mut path_val = data
                .get("path")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if path_val.is_empty() && uri_val.starts_with("file://") {
                path_val = strip_file_uri(&uri_val);
            }
            data.insert("kind".to_string(), Value::String("file".to_string()));
            data.insert("path".to_string(), Value::String(path_val.clone()));
            let sref = if !uri_val.is_empty() { uri_val } else { path_val };
            return ("file".to_string(), Some(sref), Some(Value::Object(data)));
        }
        if data.contains_key("notes") {
            data.insert("kind".to_string(), Value::String("procedural".to_string()));
            let id = data
                .get("id")
                .and_then(|v| v.as_str())
                .unwrap_or("procedural:inline")
                .to_string();
            return ("procedural".to_string(), Some(id), Some(Value::Object(data)));
        }
        if let Some(inner_sound) = data.get("sound") {
            return normalize_sound_entry(Some(inner_sound), catalog, sound_design_catalog);
        }
    }

    ("silent".to_string(), None, None)
}

fn expand_tilde_path(p: &Path) -> PathBuf {
    if let Some(s) = p.to_str() {
        if let Some(rest) = s.strip_prefix("~/") {
            if let Ok(home) = std::env::var("HOME") {
                return PathBuf::from(home).join(rest);
            }
        }
    }
    p.to_path_buf()
}

fn iter_matrix_rules(matrix: Option<&Value>) -> Vec<(usize, Map<String, Value>)> {
    let mut rules = Vec::new();
    let Some(mat) = matrix else {
        return rules;
    };
    if let Some(arr) = mat.as_array() {
        for (idx, item) in arr.iter().enumerate() {
            if let Some(obj) = item.as_object() {
                rules.push((idx, obj.clone()));
            }
        }
    } else if let Some(obj) = mat.as_object() {
        let mut idx = 0usize;
        for (actor_key, events) in obj {
            let Some(ev_map) = events.as_object() else {
                continue;
            };
            for (event_key, spec) in ev_map {
                let mut row = if let Some(so) = spec.as_object() {
                    if so.contains_key("sound")
                        || so.contains_key("generate_recipe")
                        || so.contains_key("volume")
                        || so.contains_key("pan")
                    {
                        so.clone()
                    } else {
                        let mut m = Map::new();
                        m.insert("sound".to_string(), spec.clone());
                        m
                    }
                } else {
                    let mut m = Map::new();
                    m.insert("sound".to_string(), spec.clone());
                    m
                };
                row.insert("actor".to_string(), Value::String(actor_key.clone()));
                row.insert("event".to_string(), Value::String(event_key.clone()));
                rules.push((idx, row));
                idx += 1;
            }
        }
    }
    rules
}

fn match_specificity(
    rule: &Map<String, Value>,
    idx: usize,
    actor_id: &str,
    event_kind: &str,
    group_set: &HashSet<String>,
) -> Option<(i32, usize)> {
    if rule.get("enabled") == Some(&Value::Bool(false)) {
        return None;
    }
    let r_actor = rule
        .get("actor")
        .or_else(|| rule.get("actor_or_group"))
        .and_then(|v| v.as_str())
        .unwrap_or("*");
    let r_event = rule
        .get("event")
        .or_else(|| rule.get("event_kind"))
        .and_then(|v| v.as_str())
        .unwrap_or("*");

    let actor_score = if r_actor == actor_id {
        30
    } else if group_set.contains(r_actor) {
        20
    } else if r_actor == "*" {
        10
    } else {
        return None;
    };

    let event_score = if r_event == event_kind {
        3
    } else if r_event == "*" {
        1
    } else {
        return None;
    };

    let score = if event_score == 3 {
        100 + actor_score
    } else {
        actor_score
    };
    Some((score, idx))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChimeResolution {
    pub should_play: bool,
    pub reason: String,
    pub actor_id: String,
    pub event_kind: String,
    pub sound_kind: String,
    pub sound_ref: Option<String>,
    pub spec: Option<Value>,
    pub volume: f64,
    pub pan: f64,
    pub matched_rule: Option<Value>,
    pub availability_state: String,
    pub sound_policy: SoundPolicy,
}

#[allow(clippy::too_many_arguments)]
pub fn resolve_chime(
    actor_id: &str,
    event_kind: &str,
    profile_chimes: Option<&Value>,
    availability: Option<&Value>,
    actor_groups: &[String],
    pan: Option<f64>,
    catalog: &Value,
    sound_design_catalog: &Value,
) -> ChimeResolution {
    let policy = resolve_sound_policy(profile_chimes, sound_design_catalog);
    let default_vol = catalog
        .get("default_volume")
        .and_then(|v| v.as_f64())
        .unwrap_or(0.55);
    let master_volume = clamp_f64(
        profile_chimes
            .and_then(|c| c.get("master_volume"))
            .and_then(|v| v.as_f64())
            .unwrap_or(default_vol),
        0.0,
        1.0,
    );
    let spatial_enabled = profile_chimes
        .and_then(|c| c.get("spatial_pan_enabled"))
        .and_then(|v| v.as_bool())
        .unwrap_or(true);
    let respect_dnd = profile_chimes
        .and_then(|c| c.get("respect_availability_dnd"))
        .and_then(|v| v.as_bool())
        .unwrap_or(true);
    let availability_state = availability
        .and_then(|a| a.get("state"))
        .and_then(|v| v.as_str())
        .unwrap_or("open")
        .to_string();

    let mut out = ChimeResolution {
        should_play: false,
        reason: "silent".to_string(),
        actor_id: actor_id.to_string(),
        event_kind: event_kind.to_string(),
        sound_kind: "silent".to_string(),
        sound_ref: None,
        spec: None,
        volume: 0.0,
        pan: 0.0,
        matched_rule: None,
        availability_state,
        sound_policy: policy.clone(),
    };

    if profile_chimes
        .and_then(|c| c.get("enabled"))
        .and_then(|v| v.as_bool())
        == Some(false)
    {
        out.reason = "chimes_disabled".to_string();
        return out;
    }

    if respect_dnd
        && availability
            .and_then(|a| a.get("allow_chimes"))
            .and_then(|v| v.as_bool())
            == Some(false)
    {
        out.reason = "availability_suppressed".to_string();
        return out;
    }

    let group_set: HashSet<String> = actor_groups
        .iter()
        .filter(|g| !g.is_empty())
        .cloned()
        .collect();
    let mut best_score: Option<(i32, usize)> = None;
    let mut best_rule: Option<Map<String, Value>> = None;

    for (idx, rule) in iter_matrix_rules(profile_chimes.and_then(|c| c.get("matrix"))) {
        if let Some(m) = match_specificity(&rule, idx, actor_id, event_kind, &group_set) {
            let better = match best_score {
                None => true,
                Some((bs, bi)) => m.0 > bs || (m.0 == bs && m.1 >= bi),
            };
            if better {
                best_score = Some(m);
                best_rule = Some(rule);
            }
        }
    }

    let default_sound_val = profile_chimes
        .and_then(|c| c.get("default_sound"))
        .or_else(|| catalog.get("default_sound"));

    let mut rule_volume = 1.0f64;
    let mut rule_pan = 0.0f64;
    let raw_sound_owned: Option<Value> = if let Some(ref br) = best_rule {
        if let Some(v) = br.get("volume").and_then(|v| v.as_f64()) {
            rule_volume = clamp_f64(v, 0.0, 1.0);
        }
        if let Some(p) = br.get("pan").and_then(|v| v.as_f64()) {
            rule_pan = clamp_f64(p, -1.0, 1.0);
        }
        if let Some(gr) = br.get("generate_recipe") {
            Some(json!({ "generate_recipe": gr }))
        } else if let Some(s) = br.get("sound") {
            Some(s.clone())
        } else if let Some(sr) = br.get("sound_ref") {
            Some(sr.clone())
        } else {
            default_sound_val.cloned()
        }
    } else {
        default_sound_val.cloned()
    };

    let (sound_kind, sound_ref, spec) =
        normalize_sound_entry(raw_sound_owned.as_ref(), catalog, sound_design_catalog);
    let effective_volume = clamp_f64(master_volume * rule_volume, 0.0, 1.0);
    let effective_pan = if spatial_enabled {
        clamp_f64(pan.unwrap_or(rule_pan), -1.0, 1.0)
    } else {
        0.0
    };

    out.sound_kind = sound_kind.clone();
    out.sound_ref = sound_ref;
    out.spec = spec.clone();
    out.volume = (effective_volume * 10_000.0).round() / 10_000.0;
    out.pan = (effective_pan * 10_000.0).round() / 10_000.0;
    out.matched_rule = best_rule.map(Value::Object);

    if sound_kind == "silent" || spec.is_none() {
        out.reason = "silent".to_string();
        return out;
    }
    if sound_kind == "procedural" && policy.disallow_procedural {
        out.reason = "real_sound_policy_blocked_procedural".to_string();
        return out;
    }
    if sound_kind == "generate" && !policy.allow_neural_generation {
        out.reason = "real_sound_policy_blocked_generation".to_string();
        return out;
    }
    if sound_kind == "file" && !policy.allow_recorded_files {
        out.reason = "real_sound_policy_blocked_file".to_string();
        return out;
    }
    if effective_volume <= 0.0 {
        out.reason = "muted_volume".to_string();
        return out;
    }

    out.should_play = true;
    out.reason = "ok".to_string();
    out
}

/// Synthesize procedural micro-chime PCM16LE bytes (supports 24kHz, 48kHz, or any positive rate)
/// with frequency chirp, harmonics, anti-click cosine attack, exponential decay, release ramp,
/// peak normalization, tanh soft limiter, and equal-power stereo panning.
pub fn synthesize_chime_pcm(
    spec: &Value,
    sample_rate: u32,
    volume: f64,
    pan: f64,
    stereo: bool,
) -> Result<(Vec<u8>, u32, u16), LiveAudioError> {
    if !(MIN_CHIME_SAMPLE_RATE..=MAX_CHIME_SAMPLE_RATE).contains(&sample_rate) {
        return Err(LiveAudioError::InvalidSampleRate { rate: sample_rate });
    }
    if !volume.is_finite() || !pan.is_finite() {
        return Err(LiveAudioError::ConfigValidation {
            field: "volume/pan".to_string(),
            reason: "must be finite numbers".to_string(),
        });
    }
    let use_stereo = stereo || pan.abs() > 1e-6;
    let out_channels: u16 = if use_stereo { 2 } else { 1 };

    let notes_arr = spec
        .get("notes")
        .or_else(|| spec.get("procedural_notes"))
        .and_then(|v| v.as_array());
    let Some(notes_arr) = notes_arr else {
        return Ok((Vec::new(), sample_rate, out_channels));
    };
    if notes_arr.is_empty() {
        return Ok((Vec::new(), sample_rate, out_channels));
    }
    if notes_arr.len() > MAX_CHIME_NOTES {
        return Err(LiveAudioError::ConfigValidation {
            field: "notes".to_string(),
            reason: format!("too many chime notes ({} > {MAX_CHIME_NOTES})", notes_arr.len()),
        });
    }

    let mut notes: Vec<ChimeNoteSpec> = Vec::with_capacity(notes_arr.len());
    for nv in notes_arr {
        if let Ok(n) = serde_json::from_value::<ChimeNoteSpec>(nv.clone()) {
            if !n.start_ms.is_finite()
                || !n.duration_ms.is_finite()
                || !n.freq_hz.is_finite()
                || !n.gain.is_finite()
                || !n.attack_ms.is_finite()
                || n.freq_end_hz.is_some_and(|v| !v.is_finite())
                || n.decay_ms.is_some_and(|v| !v.is_finite())
            {
                return Err(LiveAudioError::ConfigValidation {
                    field: "notes".to_string(),
                    reason: "note parameters must be finite numbers".to_string(),
                });
            }
            notes.push(n);
        }
    }
    if notes.is_empty() {
        return Ok((Vec::new(), sample_rate, out_channels));
    }

    let mut total_ms = 0.0f64;
    for n in &notes {
        let end_ms = n.start_ms.max(0.0) + n.duration_ms.max(4.0);
        if !end_ms.is_finite() || end_ms > MAX_CHIME_DURATION_MS {
            return Err(LiveAudioError::ConfigValidation {
                field: "duration_ms".to_string(),
                reason: format!(
                    "chime duration {end_ms:.1} ms exceeds safety cap {MAX_CHIME_DURATION_MS:.0} ms"
                ),
            });
        }
        if end_ms > total_ms {
            total_ms = end_ms;
        }
    }
    let sr_f = sample_rate as f64;
    let total_samples = ((total_ms * sr_f / 1000.0).ceil() as usize).max(1);
    let max_samples = ((MAX_CHIME_DURATION_MS * sr_f / 1000.0).ceil() as usize).max(1);
    if total_samples > max_samples {
        return Err(LiveAudioError::ConfigValidation {
            field: "duration_ms".to_string(),
            reason: "chime sample allocation exceeds safety cap".to_string(),
        });
    }
    let mut mix = vec![0.0f64; total_samples];

    for n in &notes {
        let start_ms = n.start_ms.max(0.0);
        let dur_ms = n.duration_ms.max(4.0);
        let freq_start = n.freq_hz.max(20.0);
        let freq_end = n.freq_end_hz.unwrap_or(freq_start);
        let gain = clamp_f64(n.gain, 0.0, 1.0);
        let attack_ms = n.attack_ms.max(0.5);
        let decay_ms = n.decay_ms.unwrap_or(dur_ms * 0.65).max(4.0);

        let start_idx = (start_ms * sr_f / 1000.0).round() as usize;
        let n_samples = ((dur_ms * sr_f / 1000.0).round() as usize).max(1);
        let end_idx = total_samples.min(start_idx.saturating_add(n_samples));
        if end_idx <= start_idx {
            continue;
        }
        let actual_len = end_idx - start_idx;
        let dur_s = (actual_len as f64 / sr_f).max(1e-6);
        let slope = (freq_end - freq_start) / dur_s;
        let has_chirp = (freq_end - freq_start).abs() >= 1e-6;
        let decay_s = decay_ms / 1000.0;
        let attack_n = actual_len.min(((attack_ms * sr_f / 1000.0).round() as usize).max(1));
        let release_n = actual_len.min(((0.005 * sr_f).round() as usize).max(1));

        for i in 0..actual_len {
            let t = (i as f64) / sr_f;
            let phase = if has_chirp {
                2.0 * PI * (freq_start * t + 0.5 * slope * t * t)
            } else {
                2.0 * PI * freq_start * t
            };
            let mut sig = phase.sin();
            for h in &n.harmonics {
                if h.ratio > 0.0 && h.gain != 0.0 {
                    sig += h.gain * (phase * h.ratio).sin();
                }
            }

            let mut env = (-t / decay_s).exp();
            if attack_n > 1 && i < attack_n {
                env *= 0.5 * (1.0 - (PI * (i as f64) / (attack_n as f64)).cos());
            }
            if release_n > 1 && i >= actual_len - release_n {
                let rel_i = i - (actual_len - release_n);
                env *= 0.5 * (1.0 + (PI * (rel_i as f64) / (release_n as f64)).cos());
            }
            mix[start_idx + i] += gain * sig * env;
        }
    }

    let peak = mix.iter().fold(0.0f64, |acc, &x| acc.max(x.abs()));
    if peak > 1.0 {
        for v in &mut mix {
            *v /= peak;
        }
    }
    let vol_scale = clamp_f64(volume, 0.0, 1.0) * 0.9;

    if use_stereo {
        let p = clamp_f64(pan, -1.0, 1.0);
        let angle = (p + 1.0) * (PI / 4.0);
        let l_gain = angle.cos() * 32767.0;
        let r_gain = angle.sin() * 32767.0;
        let mut bytes = Vec::with_capacity(mix.len() * 4);
        for &m in &mix {
            let s = (m * vol_scale).tanh();
            let l = (s * l_gain).clamp(-32768.0, 32767.0) as i16;
            let r = (s * r_gain).clamp(-32768.0, 32767.0) as i16;
            bytes.extend_from_slice(&l.to_le_bytes());
            bytes.extend_from_slice(&r.to_le_bytes());
        }
        return Ok((bytes, sample_rate, 2));
    }

    let mut bytes = Vec::with_capacity(mix.len() * 2);
    for &m in &mix {
        let s = (m * vol_scale).tanh();
        let sample = (s * 32767.0).clamp(-32768.0, 32767.0) as i16;
        bytes.extend_from_slice(&sample.to_le_bytes());
    }
    Ok((bytes, sample_rate, 1))
}

/// Encode PCM16LE bytes into a standards-compliant RIFF/WAVE header + data buffer.
pub fn encode_wav_bytes(pcm: &[u8], sample_rate: u32, channels: u16) -> Vec<u8> {
    let ch = channels.max(1);
    let bits_per_sample: u16 = 16;
    let byte_rate = sample_rate.saturating_mul(ch as u32).saturating_mul(2);
    let block_align = ch.saturating_mul(2);
    let data_len = pcm.len() as u32;
    let riff_len = 36u32.saturating_add(data_len);

    let mut out = Vec::with_capacity(44 + pcm.len());
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&riff_len.to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&ch.to_le_bytes());
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&byte_rate.to_le_bytes());
    out.extend_from_slice(&block_align.to_le_bytes());
    out.extend_from_slice(&bits_per_sample.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    out.extend_from_slice(pcm);
    out
}

/// Decode 16-bit PCM WAV bytes into `(pcm16_bytes, sample_rate, channels)`.
pub fn decode_wav_bytes_to_pcm(wav: &[u8]) -> Result<(Vec<u8>, u32, u16), LiveAudioError> {
    if wav.len() < 44 || &wav[0..4] != b"RIFF" || &wav[8..12] != b"WAVE" {
        return Err(LiveAudioError::UnsupportedWavFormat {
            message: "not a RIFF/WAVE file".to_string(),
        });
    }
    let mut offset = 12usize;
    let mut channels = 0u16;
    let mut sample_rate = 0u32;
    let mut bits_per_sample = 0u16;
    let mut audio_format = 0u16;
    let mut data_slice: Option<&[u8]> = None;

    while offset + 8 <= wav.len() {
        let id = &wav[offset..offset + 4];
        let sz = u32::from_le_bytes([
            wav[offset + 4],
            wav[offset + 5],
            wav[offset + 6],
            wav[offset + 7],
        ]) as usize;
        let body_start = offset + 8;
        let body_end = body_start.saturating_add(sz).min(wav.len());
        if id == b"fmt " && body_end - body_start >= 16 {
            audio_format = u16::from_le_bytes([wav[body_start], wav[body_start + 1]]);
            channels = u16::from_le_bytes([wav[body_start + 2], wav[body_start + 3]]);
            sample_rate = u32::from_le_bytes([
                wav[body_start + 4],
                wav[body_start + 5],
                wav[body_start + 6],
                wav[body_start + 7],
            ]);
            bits_per_sample = u16::from_le_bytes([wav[body_start + 14], wav[body_start + 15]]);
        } else if id == b"data" {
            data_slice = Some(&wav[body_start..body_end]);
            break;
        }
        offset = body_start + sz + (sz & 1);
    }

    if audio_format != 1 || bits_per_sample != 16 || sample_rate == 0 || channels == 0 {
        return Err(LiveAudioError::UnsupportedWavFormat {
            message: format!(
                "unsupported WAV format (fmt={audio_format}, bits={bits_per_sample}, sr={sample_rate}, ch={channels}; expected 16-bit PCM)"
            ),
        });
    }
    let data = data_slice.ok_or_else(|| LiveAudioError::UnsupportedWavFormat {
        message: "WAV missing data chunk".to_string(),
    })?;
    Ok((data.to_vec(), sample_rate, channels))
}

/// Canonical deterministic 24-hex SHA-256 cache key for a sound generation recipe.
pub fn recipe_cache_key(recipe: &Value) -> String {
    fn canonicalize(v: &Value) -> Value {
        match v {
            Value::Object(map) => {
                let mut keys: Vec<&String> = map.keys().collect();
                keys.sort();
                let mut out = Map::new();
                for k in keys {
                    out.insert(k.clone(), canonicalize(&map[k]));
                }
                Value::Object(out)
            }
            Value::Array(arr) => Value::Array(arr.iter().map(canonicalize).collect()),
            other => other.clone(),
        }
    }
    let canon = serde_json::to_string(&canonicalize(recipe)).unwrap_or_default();
    let digest = Sha256::digest(canon.as_bytes());
    let mut hex = String::with_capacity(24);
    for b in &digest[..12] {
        hex.push_str(&format!("{b:02x}"));
    }
    hex
}

#[derive(Debug, Clone)]
pub struct MaterializedChime {
    pub sound_kind: String,
    pub sound_ref: Option<String>,
    pub pcm: Vec<u8>,
    pub sample_rate: u32,
    pub channels: u16,
    pub file_path: Option<String>,
    pub volume: f64,
    pub pan: f64,
    pub actor_id: String,
    pub event_kind: String,
    pub cache_hit: bool,
    pub fallback_from: Option<String>,
}

pub trait ChimePlaybackBackend: Send + Sync {
    fn play(&self, item: &MaterializedChime) -> Result<String, LiveAudioError>;
}

pub trait ChimeGenerator: Send + Sync {
    fn generate(&self, recipe: &Value) -> Result<MaterializedChime, LiveAudioError>;
}

/// Concrete loopback HTTP sound-design generator implementing `ChimeGenerator` (`chimes.py` parity).
/// Strictly enforces loopback SSRF validation via `validate_loopback_endpoint`, merges
/// `default_payload` + `payload_map`, and decodes `RIFF` WAV or JSON (`file_path`, `wav_base64`, `pcm_base64`).
pub struct LoopbackHttpChimeGenerator {
    pub default_endpoint: Option<String>,
    pub default_payload: Map<String, Value>,
    pub payload_map: HashMap<String, String>,
    pub timeout_s: f64,
    pub default_sample_rate: u32,
}

impl Default for LoopbackHttpChimeGenerator {
    fn default() -> Self {
        Self {
            default_endpoint: None,
            default_payload: Map::new(),
            payload_map: HashMap::new(),
            timeout_s: 10.0,
            default_sample_rate: 24_000,
        }
    }
}

impl LoopbackHttpChimeGenerator {
    pub fn new(endpoint: Option<String>, timeout_s: f64) -> Self {
        Self {
            default_endpoint: endpoint,
            timeout_s,
            ..Self::default()
        }
    }
}

impl ChimeGenerator for LoopbackHttpChimeGenerator {
    fn generate(&self, recipe: &Value) -> Result<MaterializedChime, LiveAudioError> {
        let raw_ep = recipe
            .get("endpoint")
            .and_then(|v| v.as_str())
            .or_else(|| {
                recipe
                    .get("engine_spec")
                    .and_then(|e| e.get("endpoint"))
                    .and_then(|v| v.as_str())
            })
            .or(self.default_endpoint.as_deref())
            .unwrap_or("");
        let endpoint = validate_loopback_endpoint(raw_ep)?;

        let mut payload = self.default_payload.clone();
        if let Some(dp) = recipe.get("default_payload").and_then(|v| v.as_object()) {
            for (k, v) in dp {
                payload.insert(k.clone(), v.clone());
            }
        }
        if let Some(rec_obj) = recipe.as_object() {
            for (src_k, dst_k) in &self.payload_map {
                if let Some(val) = rec_obj.get(src_k) {
                    payload.insert(dst_k.clone(), val.clone());
                }
            }
            for key in ["prompt", "duration_s", "duration_ms", "seed", "sample_rate"] {
                if let Some(val) = rec_obj.get(key) {
                    payload.entry(key.to_string()).or_insert_with(|| val.clone());
                }
            }
        }
        let body = serde_json::to_vec(&Value::Object(payload)).map_err(|e| {
            LiveAudioError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        let timeout = crate::stt::safe_timeout_duration(self.timeout_s);
        let (status, resp_bytes) = crate::stt::StdHttpTransport.request(
            "POST",
            &endpoint,
            &[],
            Some("application/json"),
            &body,
            timeout,
        )?;
        if status >= 400 || status == 0 {
            let preview =
                String::from_utf8_lossy(&resp_bytes[..resp_bytes.len().min(200)]).into_owned();
            return Err(LiveAudioError::Http {
                status,
                message: preview,
            });
        }
        if resp_bytes.len() > 16 * 1024 * 1024 {
            return Err(LiveAudioError::Http {
                status,
                message: "generated chime response exceeds 16 MiB safety limit".to_string(),
            });
        }

        // Case 1: raw RIFF/WAVE response bytes
        if resp_bytes.len() >= 12 && &resp_bytes[0..4] == b"RIFF" && &resp_bytes[8..12] == b"WAVE" {
            let (pcm, sr, ch) = decode_wav_bytes_to_pcm(&resp_bytes)?;
            return Ok(MaterializedChime {
                sound_kind: "generate".to_string(),
                sound_ref: None,
                pcm,
                sample_rate: sr,
                channels: ch,
                file_path: None,
                volume: 0.55,
                pan: 0.0,
                actor_id: String::new(),
                event_kind: String::new(),
                cache_hit: false,
                fallback_from: None,
            });
        }

        // Case 2: JSON response carrying file_path, wav_base64, or pcm_base64
        let parsed: Value =
            serde_json::from_slice(&resp_bytes).map_err(|e| LiveAudioError::InvalidJson {
                message: e.to_string(),
            })?;
        if let Some(fp) = parsed
            .get("file_path")
            .or_else(|| parsed.get("path"))
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
        {
            return Ok(MaterializedChime {
                sound_kind: "generate".to_string(),
                sound_ref: None,
                pcm: Vec::new(),
                sample_rate: self.default_sample_rate,
                channels: 1,
                file_path: Some(fp.trim().to_string()),
                volume: 0.55,
                pan: 0.0,
                actor_id: String::new(),
                event_kind: String::new(),
                cache_hit: false,
                fallback_from: None,
            });
        }
        if let Some(wav_b64) = parsed.get("wav_base64").and_then(|v| v.as_str()) {
            use base64::Engine as _;
            let wav = base64::engine::general_purpose::STANDARD
                .decode(wav_b64)
                .map_err(|e| LiveAudioError::InvalidJson {
                    message: format!("invalid wav_base64: {e}"),
                })?;
            let (pcm, sr, ch) = decode_wav_bytes_to_pcm(&wav)?;
            return Ok(MaterializedChime {
                sound_kind: "generate".to_string(),
                sound_ref: None,
                pcm,
                sample_rate: sr,
                channels: ch,
                file_path: None,
                volume: 0.55,
                pan: 0.0,
                actor_id: String::new(),
                event_kind: String::new(),
                cache_hit: false,
                fallback_from: None,
            });
        }
        if let Some(pcm_b64) = parsed.get("pcm_base64").and_then(|v| v.as_str()) {
            use base64::Engine as _;
            let pcm = base64::engine::general_purpose::STANDARD
                .decode(pcm_b64)
                .map_err(|e| LiveAudioError::InvalidJson {
                    message: format!("invalid pcm_base64: {e}"),
                })?;
            let sr = parsed
                .get("sample_rate")
                .and_then(|v| v.as_u64())
                .map(|v| v as u32)
                .unwrap_or(self.default_sample_rate);
            let ch = parsed
                .get("channels")
                .and_then(|v| v.as_u64())
                .map(|v| v as u16)
                .unwrap_or(1);
            return Ok(MaterializedChime {
                sound_kind: "generate".to_string(),
                sound_ref: None,
                pcm,
                sample_rate: sr,
                channels: ch,
                file_path: None,
                volume: 0.55,
                pan: 0.0,
                actor_id: String::new(),
                event_kind: String::new(),
                cache_hit: false,
                fallback_from: None,
            });
        }
        Err(LiveAudioError::UnsupportedWavFormat {
            message: "generator response contained neither WAV bytes nor file_path/wav_base64/pcm_base64".to_string(),
        })
    }
}

/// Default no-op/recording or system `afplay` backend.
pub struct SystemAfplayBackend;

impl ChimePlaybackBackend for SystemAfplayBackend {
    fn play(&self, item: &MaterializedChime) -> Result<String, LiveAudioError> {
        let mut tmp_file: Option<PathBuf> = None;
        let play_path = if let Some(ref fp) = item.file_path {
            let p = PathBuf::from(fp);
            if !p.is_file() {
                return Err(LiveAudioError::FileNotFound { path: fp.clone() });
            }
            p
        } else if !item.pcm.is_empty() {
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            let p = std::env::temp_dir().join(format!(
                "live-audio-chime-{}-{nanos}.wav",
                std::process::id()
            ));
            let wav = encode_wav_bytes(&item.pcm, item.sample_rate, item.channels);
            std::fs::write(&p, wav).map_err(|e| LiveAudioError::Io {
                message: e.to_string(),
            })?;
            tmp_file = Some(p.clone());
            p
        } else {
            return Ok("noop".to_string());
        };

        let mut backend = "unavailable".to_string();
        #[cfg(target_os = "macos")]
        {
            if Path::new("/usr/bin/afplay").is_file() {
                let mut cmd = std::process::Command::new("/usr/bin/afplay");
                if item.file_path.is_some() {
                    cmd.arg("-v").arg(format!("{:.3}", item.volume));
                }
                cmd.arg(&play_path)
                    .stdout(std::process::Stdio::null())
                    .stderr(std::process::Stdio::null());
                let _ = cmd.status();
                backend = "afplay".to_string();
            }
        }
        if let Some(tmp) = tmp_file {
            let _ = std::fs::remove_file(tmp);
        }
        Ok(backend)
    }
}

/// Recording playback backend for deterministic unit tests and headless runs.
#[derive(Default)]
pub struct RecordingPlaybackBackend {
    pub played: Mutex<Vec<MaterializedChime>>,
}

impl ChimePlaybackBackend for RecordingPlaybackBackend {
    fn play(&self, item: &MaterializedChime) -> Result<String, LiveAudioError> {
        self.played
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(item.clone());
        Ok("recording".to_string())
    }
}

/// Non-blocking asynchronous chime player with bounded worker queue, generator registry, and recipe cache.
pub struct ChimePlayer {
    catalog: Value,
    sound_design_catalog: Value,
    sample_rate: u32,
    generators: Mutex<HashMap<String, Arc<dyn ChimeGenerator>>>,
    generated_cache: Mutex<HashMap<String, MaterializedChime>>,
    tx: Mutex<Option<SyncSender<Option<MaterializedChime>>>>,
    pending: Arc<(Mutex<usize>, Condvar)>,
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl ChimePlayer {
    pub fn new(
        catalog: Option<Value>,
        sound_design_catalog: Option<Value>,
        backend: Arc<dyn ChimePlaybackBackend>,
        max_queue: usize,
        sample_rate: Option<u32>,
    ) -> Result<Self, LiveAudioError> {
        let cat = match catalog {
            Some(v) => v,
            None => load_chimes_catalog_value(None)?,
        };
        let sd_cat = match sound_design_catalog {
            Some(v) => v,
            None => load_sound_design_catalog_value(None)?,
        };
        let sr = sample_rate.unwrap_or_else(|| {
            cat.get("default_sample_rate_hz")
                .and_then(|v| v.as_u64())
                .unwrap_or(24_000) as u32
        });
        let (tx, rx) = mpsc::sync_channel::<Option<MaterializedChime>>(max_queue.max(1));
        let pending = Arc::new((Mutex::new(0usize), Condvar::new()));
        let pending_worker = Arc::clone(&pending);
        let handle = thread::Builder::new()
            .name("live-audio-chimes".to_string())
            .spawn(move || {
                while let Ok(msg) = rx.recv() {
                    let Some(item) = msg else {
                        break;
                    };
                    let _ = backend.play(&item);
                    let (lock, cvar) = &*pending_worker;
                    let mut count = lock.lock().unwrap_or_else(|e| e.into_inner());
                    *count = count.saturating_sub(1);
                    if *count == 0 {
                        cvar.notify_all();
                    }
                }
            })
            .map_err(|e| LiveAudioError::Io {
                message: format!("failed to spawn chime worker: {e}"),
            })?;

        Ok(Self {
            catalog: cat,
            sound_design_catalog: sd_cat,
            sample_rate: sr,
            generators: Mutex::new(HashMap::new()),
            generated_cache: Mutex::new(HashMap::new()),
            tx: Mutex::new(Some(tx)),
            pending,
            worker: Mutex::new(Some(handle)),
        })
    }

    pub fn register_generator(&self, engine_or_protocol: &str, gen: Arc<dyn ChimeGenerator>) {
        self.generators
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(engine_or_protocol.to_string(), gen);
    }

    fn materialize(&self, res: &ChimeResolution) -> Result<MaterializedChime, LiveAudioError> {
        let spec = res.spec.as_ref().cloned().unwrap_or_else(|| json!({}));
        match res.sound_kind.as_str() {
            "procedural" => {
                let (pcm, sr, ch) =
                    synthesize_chime_pcm(&spec, self.sample_rate, res.volume, res.pan, false)?;
                Ok(MaterializedChime {
                    sound_kind: "procedural".to_string(),
                    sound_ref: res.sound_ref.clone(),
                    pcm,
                    sample_rate: sr,
                    channels: ch,
                    file_path: None,
                    volume: res.volume,
                    pan: res.pan,
                    actor_id: res.actor_id.clone(),
                    event_kind: res.event_kind.clone(),
                    cache_hit: false,
                    fallback_from: None,
                })
            }
            "file" => {
                let raw_path = spec
                    .get("path")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .trim();
                let expanded = expand_tilde_path(Path::new(raw_path));
                if raw_path.is_empty() || !expanded.is_file() {
                    return Err(LiveAudioError::FileNotFound {
                        path: raw_path.to_string(),
                    });
                }
                if !has_allowed_audio_ext(&expanded) {
                    return Err(LiveAudioError::UnsupportedAudioExtension {
                        ext: expanded
                            .extension()
                            .and_then(|e| e.to_str())
                            .unwrap_or("")
                            .to_string(),
                    });
                }
                let canonical = expanded.canonicalize().unwrap_or(expanded);
                Ok(MaterializedChime {
                    sound_kind: "file".to_string(),
                    sound_ref: res.sound_ref.clone(),
                    pcm: Vec::new(),
                    sample_rate: self.sample_rate,
                    channels: 1,
                    file_path: Some(canonical.display().to_string()),
                    volume: res.volume,
                    pan: res.pan,
                    actor_id: res.actor_id.clone(),
                    event_kind: res.event_kind.clone(),
                    cache_hit: false,
                    fallback_from: None,
                })
            }
            "generate" => {
                let key = recipe_cache_key(&spec);
                if let Some(cached) = self
                    .generated_cache
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(&key)
                    .cloned()
                {
                    return Ok(MaterializedChime {
                        volume: res.volume,
                        pan: res.pan,
                        actor_id: res.actor_id.clone(),
                        event_kind: res.event_kind.clone(),
                        cache_hit: true,
                        ..cached
                    });
                }
                let engine = spec
                    .get("engine")
                    .and_then(|v| v.as_str())
                    .unwrap_or("custom");
                let protocol = spec
                    .get("protocol")
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let hook = {
                    let g = self.generators.lock().unwrap_or_else(|e| e.into_inner());
                    g.get(engine)
                        .or_else(|| if !protocol.is_empty() { g.get(protocol) } else { None })
                        .or_else(|| g.get("*"))
                        .cloned()
                };
                if let Some(gen) = hook {
                    let mut generated = gen.generate(&spec)?;
                    generated.sound_kind = "generate".to_string();
                    generated.sound_ref = res.sound_ref.clone();
                    generated.volume = res.volume;
                    generated.pan = res.pan;
                    generated.actor_id = res.actor_id.clone();
                    generated.event_kind = res.event_kind.clone();
                    generated.cache_hit = false;
                    self.generated_cache
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .insert(key, generated.clone());
                    return Ok(generated);
                }

                let fallback_id = spec
                    .get("fallback_sound")
                    .and_then(|v| v.as_str())
                    .or_else(|| self.catalog.get("default_sound").and_then(|v| v.as_str()))
                    .unwrap_or("chime:soft-marimba");
                let (fb_kind, fb_ref, fb_spec) = normalize_sound_entry(
                    Some(&Value::String(fallback_id.to_string())),
                    &self.catalog,
                    &self.sound_design_catalog,
                );
                if fb_kind == "procedural" && res.sound_policy.disallow_procedural {
                    return Ok(MaterializedChime {
                        sound_kind: "silent".to_string(),
                        sound_ref: None,
                        pcm: Vec::new(),
                        sample_rate: self.sample_rate,
                        channels: 1,
                        file_path: None,
                        volume: res.volume,
                        pan: res.pan,
                        actor_id: res.actor_id.clone(),
                        event_kind: res.event_kind.clone(),
                        cache_hit: false,
                        fallback_from: res.sound_ref.clone(),
                    });
                }
                if fb_kind == "procedural" {
                    if let Some(ref fbs) = fb_spec {
                        let (pcm, sr, ch) = synthesize_chime_pcm(
                            fbs,
                            self.sample_rate,
                            res.volume,
                            res.pan,
                            false,
                        )?;
                        return Ok(MaterializedChime {
                            sound_kind: "procedural".to_string(),
                            sound_ref: fb_ref,
                            pcm,
                            sample_rate: sr,
                            channels: ch,
                            file_path: None,
                            volume: res.volume,
                            pan: res.pan,
                            actor_id: res.actor_id.clone(),
                            event_kind: res.event_kind.clone(),
                            cache_hit: false,
                            fallback_from: res.sound_ref.clone(),
                        });
                    }
                }
                Ok(MaterializedChime {
                    sound_kind: "silent".to_string(),
                    sound_ref: None,
                    pcm: Vec::new(),
                    sample_rate: self.sample_rate,
                    channels: 1,
                    file_path: None,
                    volume: res.volume,
                    pan: res.pan,
                    actor_id: res.actor_id.clone(),
                    event_kind: res.event_kind.clone(),
                    cache_hit: false,
                    fallback_from: res.sound_ref.clone(),
                })
            }
            _ => Ok(MaterializedChime {
                sound_kind: "silent".to_string(),
                sound_ref: None,
                pcm: Vec::new(),
                sample_rate: self.sample_rate,
                channels: 1,
                file_path: None,
                volume: res.volume,
                pan: res.pan,
                actor_id: res.actor_id.clone(),
                event_kind: res.event_kind.clone(),
                cache_hit: false,
                fallback_from: None,
            }),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn play_for_event(
        &self,
        actor_id: &str,
        event_kind: &str,
        profile_chimes: Option<&Value>,
        availability: Option<&Value>,
        actor_groups: &[String],
        pan: Option<f64>,
        wait: bool,
    ) -> Result<Value, LiveAudioError> {
        if self.tx.lock().unwrap_or_else(|e| e.into_inner()).is_none() {
            return Err(LiveAudioError::PlayerClosed);
        }
        let res = resolve_chime(
            actor_id,
            event_kind,
            profile_chimes,
            availability,
            actor_groups,
            pan,
            &self.catalog,
            &self.sound_design_catalog,
        );
        let mut out = serde_json::to_value(&res).unwrap_or_else(|_| json!({}));
        if !res.should_play {
            out["queued"] = Value::Bool(false);
            return Ok(out);
        }

        let payload = self.materialize(&res)?;
        if payload.sound_kind == "silent" {
            out["should_play"] = Value::Bool(false);
            out["queued"] = Value::Bool(false);
            out["reason"] = Value::String("silent".to_string());
            return Ok(out);
        }

        let pcm_len = payload.pcm.len();
        let file_path = payload.file_path.clone();
        let cache_hit = payload.cache_hit;
        let fallback_from = payload.fallback_from.clone();
        let materialized_kind = payload.sound_kind.clone();

        let queued = {
            let tx_guard = self.tx.lock().unwrap_or_else(|e| e.into_inner());
            let Some(ref tx) = *tx_guard else {
                return Err(LiveAudioError::PlayerClosed);
            };
            let (lock, _) = &*self.pending;
            *lock.lock().unwrap_or_else(|e| e.into_inner()) += 1;
            match tx.try_send(Some(payload)) {
                Ok(()) => true,
                Err(_) => {
                    let mut c = lock.lock().unwrap_or_else(|e| e.into_inner());
                    *c = c.saturating_sub(1);
                    false
                }
            }
        };

        if wait && queued {
            self.wait_idle(Duration::from_secs(2));
        }

        out["queued"] = Value::Bool(queued);
        out["materialized_kind"] = Value::String(materialized_kind);
        out["pcm_bytes"] = Value::from(pcm_len);
        out["file_path"] = file_path.map(Value::String).unwrap_or(Value::Null);
        out["cache_hit"] = Value::Bool(cache_hit);
        out["fallback_from"] = fallback_from.map(Value::String).unwrap_or(Value::Null);
        Ok(out)
    }

    pub fn wait_idle(&self, timeout: Duration) -> bool {
        let (lock, cvar) = &*self.pending;
        let guard = lock.lock().unwrap_or_else(|e| e.into_inner());
        let (g, _) = cvar
            .wait_timeout_while(guard, timeout, |c| *c > 0)
            .unwrap_or_else(|e| e.into_inner());
        *g == 0
    }

    pub fn close(&self) {
        let tx_opt = self.tx.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(tx) = tx_opt {
            let _ = tx.try_send(None);
        }
        if let Some(handle) = self.worker.lock().unwrap_or_else(|e| e.into_inner()).take() {
            let _ = handle.join();
        }
    }
}

impl Drop for ChimePlayer {
    fn drop(&mut self) {
        self.close();
    }
}
