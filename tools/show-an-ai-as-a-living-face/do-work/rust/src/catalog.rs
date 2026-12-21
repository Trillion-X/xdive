//! Open living-avatar driver catalog, BYO asset importer, preset indexer, and creation recipe builder.
//!
//! Full parity with `avatar_catalog.py` plus Pattern 12 (path traversal & size bounds),
//! Pattern 81 (open DATA registries, zero closed enums), and Pattern 106 (provenance/fallback trace).

use crate::config::AvatarCatalogConfig;
use crate::error::AvatarError;
use percent_encoding::percent_decode_str;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Component, Path, PathBuf};
use url::Url;

fn clean_text(val: Option<&Value>) -> String {
    val.and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("")
        .to_string()
}

pub fn assert_no_forbidden_keys(
    value: &Value,
    path: &str,
    config: &AvatarCatalogConfig,
) -> Result<(), AvatarError> {
    let forbidden = config.forbidden_key_set();
    assert_no_forbidden_keys_inner(value, path, 0, config.max_nesting_depth, &forbidden)
}

fn assert_no_forbidden_keys_inner(
    value: &Value,
    path: &str,
    depth: usize,
    max_depth: usize,
    forbidden: &HashSet<String>,
) -> Result<(), AvatarError> {
    if depth > max_depth {
        return Err(AvatarError::invalid_input(format!(
            "maximum nesting depth ({max_depth}) exceeded at {path}"
        )));
    }
    match value {
        Value::Object(map) => {
            for (k, v) in map {
                if forbidden.contains(k) {
                    return Err(AvatarError::forbidden_key(k, path));
                }
                if v.is_object() || v.is_array() {
                    let next = format!("{path}.{k}");
                    assert_no_forbidden_keys_inner(v, &next, depth + 1, max_depth, forbidden)?;
                }
            }
        }
        Value::Array(arr) => {
            for (idx, item) in arr.iter().enumerate() {
                if item.is_object() || item.is_array() {
                    let next = format!("{path}[{idx}]");
                    assert_no_forbidden_keys_inner(item, &next, depth + 1, max_depth, forbidden)?;
                }
            }
        }
        _ => {}
    }
    Ok(())
}

/// Serialize a JSON value with sorted keys and compact separators (no whitespace).
pub fn canonical_json(value: &Value) -> Result<String, AvatarError> {
    Ok(serde_json::to_string(value)?)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ContentHash {
    pub sha256: String,
    pub blake3: String,
    pub bytes: usize,
}

/// Compute SHA-256 and BLAKE3 (`1f:<hex>`) content hashes for raw bytes.
pub fn hash_bytes(data: &[u8]) -> ContentHash {
    let mut sha = Sha256::new();
    sha.update(data);
    let sha256 = format!("{:x}", sha.finalize());
    let b3 = blake3::hash(data);
    let blake3 = format!("1f:{}", b3.to_hex());
    ContentHash {
        sha256,
        blake3,
        bytes: data.len(),
    }
}

/// Compute canonical SHA-256 and BLAKE3 for a JSON value.
pub fn hash_json(value: &Value) -> Result<Value, AvatarError> {
    let encoded = canonical_json(value)?;
    let h = hash_bytes(encoded.as_bytes());
    Ok(json!({
        "sha256": h.sha256,
        "blake3": h.blake3,
    }))
}

/// Load open avatar driver catalog from DATA JSON, optionally overlaying custom drivers.
pub fn load_driver_catalog(
    catalog_path: &Path,
    extra_drivers: Option<&[Value]>,
    config: &AvatarCatalogConfig,
) -> Result<Value, AvatarError> {
    config.validate()?;
    let raw = fs::read_to_string(catalog_path)?;
    let mut data: Value = serde_json::from_str(&raw)?;
    assert_no_forbidden_keys(&data, "catalog", config)?;

    if let Some(extras) = extra_drivers {
        let extras_val = Value::Array(extras.to_vec());
        assert_no_forbidden_keys(&extras_val, "extra_drivers", config)?;
        let mut merged: Vec<Value> = data
            .get("drivers")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let mut index_by_id: HashMap<String, usize> = HashMap::new();
        for (idx, row) in merged.iter().enumerate() {
            if let Some(id) = row.get("id").and_then(Value::as_str) {
                index_by_id.insert(id.to_string(), idx);
            }
        }
        for row in extras {
            let Some(obj) = row.as_object() else {
                return Err(AvatarError::invalid_input(
                    "each extra driver row must be a dict with a non-empty 'id'",
                ));
            };
            let row_id = clean_text(obj.get("id"));
            if row_id.is_empty() {
                return Err(AvatarError::invalid_input(
                    "each extra driver row must be a dict with a non-empty 'id'",
                ));
            }
            let mut row_copy = obj.clone();
            row_copy.insert("id".to_string(), json!(row_id));
            let val = Value::Object(row_copy);
            if let Some(&pos) = index_by_id.get(&row_id) {
                merged[pos] = val;
            } else {
                index_by_id.insert(row_id, merged.len());
                merged.push(val);
            }
        }
        if let Some(m) = data.as_object_mut() {
            m.insert("drivers".to_string(), Value::Array(merged));
        }
    }
    Ok(data)
}

/// Normalize a platform string using DATA aliases; unknown strings pass through unchanged.
pub fn normalize_platform(platform: Option<&str>, catalog: &Value) -> String {
    let raw = platform.unwrap_or("").trim().to_ascii_lowercase();
    if raw.is_empty() {
        return "unknown".to_string();
    }
    if let Some(alias) = catalog
        .get("platform_aliases")
        .and_then(Value::as_object)
        .and_then(|m| m.get(&raw))
        .and_then(Value::as_str)
    {
        return alias.trim().to_ascii_lowercase();
    }
    raw
}

fn driver_compatibility(
    driver: &Map<String, Value>,
    asset_kind: &str,
    norm_platform: &str,
    ram_gb: f64,
    local_only: bool,
    catalog: &Value,
    available_drivers: Option<&HashSet<String>>,
) -> (bool, Vec<String>, bool, bool) {
    let mut reasons = Vec::new();
    let driver_id = clean_text(driver.get("id"));

    if let Some(avail) = available_drivers {
        if !avail.contains(&driver_id) {
            reasons.push("weights_unavailable".to_string());
        }
    }

    if local_only && !driver.get("local_capable").and_then(Value::as_bool).unwrap_or(false) {
        reasons.push("not_local_capable".to_string());
    }

    let min_ram = driver
        .get("min_ram_gb")
        .and_then(Value::as_f64)
        .filter(|v| v.is_finite())
        .unwrap_or(0.0);
    if ram_gb < min_ram {
        reasons.push(format!("insufficient_ram:{ram_gb}<{min_ram}"));
    }

    let mut norm_platforms: HashSet<String> = HashSet::new();
    if let Some(arr) = driver.get("platforms").and_then(Value::as_array) {
        for p in arr {
            let s = clean_text(Some(p)).to_ascii_lowercase();
            if s.is_empty() {
                continue;
            }
            if s == "*" {
                norm_platforms.insert("*".to_string());
            } else {
                norm_platforms.insert(normalize_platform(Some(&s), catalog));
            }
        }
    }
    let exact_platform = norm_platforms.contains(norm_platform);
    if !exact_platform && !norm_platforms.contains("*") {
        reasons.push(format!("unsupported_platform:{norm_platform}"));
    }

    let mut input_kinds: HashSet<String> = HashSet::new();
    if let Some(arr) = driver.get("input_asset_kinds").and_then(Value::as_array) {
        for k in arr {
            let s = clean_text(Some(k)).to_ascii_lowercase();
            if !s.is_empty() {
                input_kinds.insert(s);
            }
        }
    }
    let exact_asset = input_kinds.contains(asset_kind);
    if !exact_asset && !input_kinds.contains("*") {
        reasons.push(format!("unsupported_asset_kind:{asset_kind}"));
    }

    (reasons.is_empty(), reasons, exact_asset, exact_platform)
}

#[derive(Debug, Clone)]
struct DriverScore {
    effective_priority: f64,
    exact_asset: i32,
    audio_driven: i32,
    exact_platform: i32,
    realtime_fps: f64,
    neg_min_ram: f64,
    driver_id: String,
}

impl DriverScore {
    fn compute(driver: &Map<String, Value>, exact_asset: bool, exact_platform: bool) -> Self {
        let effective_priority = driver
            .get("priority")
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite())
            .unwrap_or(if exact_asset { 50.0 } else { 20.0 });
        let audio_driven = if driver.get("audio_driven").and_then(Value::as_bool).unwrap_or(false) {
            1
        } else {
            0
        };
        let realtime_fps = driver
            .get("realtime_fps")
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite())
            .unwrap_or(0.0);
        let min_ram = driver
            .get("min_ram_gb")
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite())
            .unwrap_or(0.0);
        Self {
            effective_priority,
            exact_asset: if exact_asset { 1 } else { 0 },
            audio_driven,
            exact_platform: if exact_platform { 1 } else { 0 },
            realtime_fps,
            neg_min_ram: -min_ram,
            driver_id: clean_text(driver.get("id")),
        }
    }

    fn cmp_desc(&self, other: &Self) -> Ordering {
        other
            .effective_priority
            .total_cmp(&self.effective_priority)
            .then_with(|| other.exact_asset.cmp(&self.exact_asset))
            .then_with(|| other.audio_driven.cmp(&self.audio_driven))
            .then_with(|| other.exact_platform.cmp(&self.exact_platform))
            .then_with(|| other.realtime_fps.total_cmp(&self.realtime_fps))
            .then_with(|| other.neg_min_ram.total_cmp(&self.neg_min_ram))
            .then_with(|| other.driver_id.cmp(&self.driver_id))
    }
}

/// Deterministically pick the best matching avatar driver from open DATA and walk fallbacks cleanly.
#[allow(clippy::too_many_arguments)]
pub fn select_driver(
    asset_kind: &str,
    platform: &str,
    ram_gb: f64,
    preferred_driver_id: Option<&str>,
    local_only: bool,
    catalog: &Value,
    available_drivers: Option<&[String]>,
    config: &AvatarCatalogConfig,
) -> Result<Value, AvatarError> {
    assert_no_forbidden_keys(catalog, "catalog", config)?;

    let mut drivers: Vec<&Map<String, Value>> = Vec::new();
    let mut by_id: HashMap<String, &Map<String, Value>> = HashMap::new();
    if let Some(arr) = catalog.get("drivers").and_then(Value::as_array) {
        for row in arr {
            if let Some(obj) = row.as_object() {
                let id = clean_text(obj.get("id"));
                if !id.is_empty() {
                    drivers.push(obj);
                    by_id.insert(id, obj);
                }
            }
        }
    }

    let norm_asset = {
        let s = asset_kind.trim().to_ascii_lowercase();
        if s.is_empty() {
            "*".to_string()
        } else {
            s
        }
    };
    let norm_platform = normalize_platform(Some(platform), catalog);
    let ram_value = if ram_gb.is_finite() && ram_gb >= 0.0 {
        ram_gb
    } else {
        0.0
    };

    let avail_set: Option<HashSet<String>> = available_drivers.map(|list| {
        list.iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect()
    });

    let mut fallback_trace: Vec<Value> = Vec::new();

    let pref = preferred_driver_id.unwrap_or("").trim();
    if !pref.is_empty() && !pref.eq_ignore_ascii_case("auto") {
        let mut visited: HashSet<String> = HashSet::new();
        let mut curr_id: Option<String> = Some(pref.to_string());
        while let Some(cid) = curr_id {
            if visited.contains(&cid) {
                fallback_trace.push(json!({
                    "driver_id": cid,
                    "skipped_reason": "fallback_cycle"
                }));
                break;
            }
            visited.insert(cid.clone());
            let Some(&candidate) = by_id.get(&cid) else {
                fallback_trace.push(json!({
                    "driver_id": cid,
                    "skipped_reason": "unknown_driver"
                }));
                break;
            };
            let (ok, reasons, _, _) = driver_compatibility(
                candidate,
                &norm_asset,
                &norm_platform,
                ram_value,
                local_only,
                catalog,
                avail_set.as_ref(),
            );
            if ok {
                let chosen_id = clean_text(candidate.get("id"));
                let selected_via = if cid == pref {
                    "preferred"
                } else {
                    "fallback_chain"
                };
                return Ok(json!({
                    "driver_id": chosen_id,
                    "driver": Value::Object(candidate.clone()),
                    "selected_via": selected_via,
                    "normalized_platform": norm_platform,
                    "asset_kind": norm_asset,
                    "ram_gb": ram_value,
                    "local_only": local_only,
                    "fallback_trace": fallback_trace,
                }));
            }
            fallback_trace.push(json!({
                "driver_id": cid,
                "skipped_reason": reasons.join(",")
            }));
            let next_id = clean_text(candidate.get("fallback_driver_id"));
            curr_id = if next_id.is_empty() {
                None
            } else {
                Some(next_id)
            };
        }
    }

    let mut compatible: Vec<(DriverScore, &Map<String, Value>)> = Vec::new();
    let mut skipped_relevant: Vec<(f64, String, String)> = Vec::new();

    for row in &drivers {
        let (ok, reasons, exact_asset, exact_platform) = driver_compatibility(
            row,
            &norm_asset,
            &norm_platform,
            ram_value,
            local_only,
            catalog,
            avail_set.as_ref(),
        );
        if ok {
            compatible.push((DriverScore::compute(row, exact_asset, exact_platform), *row));
        } else {
            let has_star_platform = row
                .get("platforms")
                .and_then(Value::as_array)
                .is_some_and(|a| a.iter().any(|p| p.as_str().map(str::trim) == Some("*")));
            if exact_asset && (exact_platform || has_star_platform) {
                let prio = row
                    .get("priority")
                    .and_then(Value::as_f64)
                    .filter(|v| v.is_finite())
                    .unwrap_or(0.0);
                skipped_relevant.push((prio, clean_text(row.get("id")), reasons.join(",")));
            }
        }
    }

    skipped_relevant.sort_by(|a, b| b.0.total_cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    let mut seen_trace: HashSet<String> = fallback_trace
        .iter()
        .filter_map(|v| v.get("driver_id").and_then(Value::as_str).map(str::to_string))
        .collect();
    for (_, drv_id, reason) in skipped_relevant {
        if !seen_trace.contains(&drv_id) {
            seen_trace.insert(drv_id.clone());
            fallback_trace.push(json!({
                "driver_id": drv_id,
                "skipped_reason": reason,
            }));
        }
    }

    if compatible.is_empty() {
        return Ok(json!({
            "driver_id": Value::Null,
            "driver": Value::Null,
            "selected_via": "none",
            "normalized_platform": norm_platform,
            "asset_kind": norm_asset,
            "ram_gb": ram_value,
            "local_only": local_only,
            "fallback_trace": fallback_trace,
        }));
    }

    compatible.sort_by(|a, b| a.0.cmp_desc(&b.0));
    let winner = compatible[0].1;
    let selected_via = if pref.is_empty() || pref.eq_ignore_ascii_case("auto") {
        "auto"
    } else {
        "fallback_auto"
    };
    Ok(json!({
        "driver_id": clean_text(winner.get("id")),
        "driver": Value::Object(winner.clone()),
        "selected_via": selected_via,
        "normalized_platform": norm_platform,
        "asset_kind": norm_asset,
        "ram_gb": ram_value,
        "local_only": local_only,
        "fallback_trace": fallback_trace,
    }))
}

/// List open avatar presets from `styles.json` and `catalog.extra_presets`.
pub fn list_presets(
    asset_kind: Option<&str>,
    styles_path: Option<&Path>,
    catalog: &Value,
) -> Result<Vec<Value>, AvatarError> {
    let mut presets: Vec<Value> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();

    if let Some(s_path) = styles_path {
        if s_path.is_file() {
            let kind_defaults = catalog
                .get("preset_kind_default_drivers")
                .and_then(Value::as_object);
            let raw = fs::read_to_string(s_path)?;
            let style_rows: Value = serde_json::from_str(&raw)?;
            if let Some(arr) = style_rows.as_array() {
                for row in arr {
                    let Some(obj) = row.as_object() else {
                        continue;
                    };
                    let preset_id = clean_text(obj.get("id"));
                    if preset_id.is_empty() {
                        continue;
                    }
                    let raw_kind = {
                        let k = clean_text(obj.get("kind")).to_ascii_lowercase();
                        if k.is_empty() {
                            "procedural".to_string()
                        } else {
                            k
                        }
                    };
                    let license_name = match obj.get("licence") {
                        Some(Value::Object(lm)) => lm.get("name").cloned().unwrap_or(Value::Null),
                        Some(other) => other.clone(),
                        None => Value::Null,
                    };
                    let rec_driver = kind_defaults
                        .and_then(|m| m.get(&raw_kind))
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("auto");
                    let name = {
                        let n = clean_text(obj.get("name"));
                        if n.is_empty() {
                            preset_id.clone()
                        } else {
                            n
                        }
                    };
                    presets.push(json!({
                        "preset_id": preset_id,
                        "name": name,
                        "asset_kind": raw_kind,
                        "source_ref": format!("read-data/styles.json#{preset_id}"),
                        "source": obj.get("source").cloned().unwrap_or(Value::Null),
                        "recommended_driver_id": rec_driver,
                        "license": license_name,
                        "local_only_ready": true,
                    }));
                    seen_ids.insert(preset_id);
                }
            }
        }
    }

    if let Some(extra) = catalog.get("extra_presets").and_then(Value::as_array) {
        for row in extra {
            let Some(obj) = row.as_object() else {
                continue;
            };
            let preset_id = clean_text(obj.get("id"));
            if preset_id.is_empty() || seen_ids.contains(&preset_id) {
                continue;
            }
            let name = {
                let n = clean_text(obj.get("name"));
                if n.is_empty() {
                    preset_id.clone()
                } else {
                    n
                }
            };
            let ak = {
                let k = clean_text(obj.get("asset_kind")).to_ascii_lowercase();
                if k.is_empty() {
                    "procedural".to_string()
                } else {
                    k
                }
            };
            let source_ref = {
                let r = clean_text(obj.get("source_ref"));
                if r.is_empty() {
                    format!("preset:{preset_id}")
                } else {
                    r
                }
            };
            let rec_driver = {
                let d = clean_text(obj.get("recommended_driver_id"));
                if d.is_empty() {
                    "auto".to_string()
                } else {
                    d
                }
            };
            presets.push(json!({
                "preset_id": preset_id,
                "name": name,
                "asset_kind": ak,
                "description": clean_text(obj.get("description")),
                "source_ref": source_ref,
                "source": Value::Null,
                "recommended_driver_id": rec_driver,
                "license": "original",
                "local_only_ready": obj.get("local_only_ready").and_then(Value::as_bool).unwrap_or(true),
            }));
            seen_ids.insert(preset_id);
        }
    }

    if let Some(wanted_raw) = asset_kind {
        let wanted = wanted_raw.trim().to_ascii_lowercase();
        presets.retain(|p| p.get("asset_kind").and_then(Value::as_str) == Some(wanted.as_str()));
    }
    Ok(presets)
}

#[derive(Debug, Clone)]
pub struct ChoosePresetOptions<'a> {
    pub actor_kind: Option<&'a str>,
    pub label: Option<&'a str>,
    pub preferred_driver_id: Option<&'a str>,
    pub platform: Option<&'a str>,
    pub ram_gb: Option<f64>,
    pub local_only: bool,
    pub made_by: Option<&'a str>,
    pub metadata: Option<&'a Value>,
    pub styles_path: Option<&'a Path>,
}

impl Default for ChoosePresetOptions<'_> {
    fn default() -> Self {
        Self {
            actor_kind: None,
            label: None,
            preferred_driver_id: None,
            platform: None,
            ram_gb: None,
            local_only: true,
            made_by: None,
            metadata: None,
            styles_path: None,
        }
    }
}

/// Bind any preset avatar to any actor (human, friend, coworker, AI, service, or any other actor).
pub fn choose_preset_avatar(
    actor_id: &str,
    preset_id: &str,
    catalog: &Value,
    opts: &ChoosePresetOptions<'_>,
    config: &AvatarCatalogConfig,
) -> Result<Value, AvatarError> {
    config.validate()?;
    let clean_actor = actor_id.trim();
    if clean_actor.is_empty() {
        return Err(AvatarError::invalid_input("actor_id must be a non-empty string"));
    }
    let clean_preset = preset_id.trim();
    if clean_preset.is_empty() {
        return Err(AvatarError::invalid_input("preset_id must be a non-empty string"));
    }
    if let Some(meta) = opts.metadata {
        assert_no_forbidden_keys(meta, "metadata", config)?;
    }

    let presets = list_presets(None, opts.styles_path, catalog)?;
    let chosen = presets
        .into_iter()
        .find(|p| p.get("preset_id").and_then(Value::as_str) == Some(clean_preset))
        .ok_or_else(|| AvatarError::unknown_preset(clean_preset))?;

    let chosen_kind = clean_text(chosen.get("asset_kind"));
    let chosen_ref = clean_text(chosen.get("source_ref"));
    let chosen_name = clean_text(chosen.get("name"));
    let pref_driver = opts
        .preferred_driver_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| {
            let rec = clean_text(chosen.get("recommended_driver_id"));
            if rec.is_empty() {
                "auto".to_string()
            } else {
                rec
            }
        });

    let resolved_driver = match opts.platform {
        Some(plat) => Some(select_driver(
            &chosen_kind,
            plat,
            opts.ram_gb.unwrap_or(16.0),
            Some(&pref_driver),
            opts.local_only,
            catalog,
            None,
            config,
        )?),
        None => None,
    };

    let identity_payload = json!({
        "origin": "preset",
        "preset_id": clean_preset,
        "asset_kind": chosen_kind,
        "source_ref": chosen_ref,
    });
    let digest = hash_json(&identity_payload)?;
    let sha12 = &digest["sha256"].as_str().unwrap_or("")[..12];
    let clean_actor_kind = opts
        .actor_kind
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("unspecified");
    let final_label = opts
        .label
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&chosen_name);
    let final_made_by = opts
        .made_by
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(clean_actor);

    Ok(json!({
        "schema_version": "1.0.0",
        "format": "avatar-asset-portable",
        "asset_id": format!("avatar:{clean_actor}:{sha12}"),
        "actor_id": clean_actor,
        "actor_kind": clean_actor_kind,
        "origin": "preset",
        "preset_id": clean_preset,
        "asset_kind": chosen_kind,
        "label": final_label,
        "source": {
            "uri": chosen_ref,
            "source_kind": "preset",
            "extension": "",
        },
        "content_identity": {
            "sha256": digest["sha256"],
            "blake3": digest["blake3"],
            "bytes": Value::Null,
            "verified_bytes": false,
        },
        "preferred_driver_id": pref_driver,
        "resolved_driver": resolved_driver,
        "made_by": final_made_by,
        "profile_attachment_path": "identity.avatar_asset",
        "metadata": opts.metadata.cloned().unwrap_or_else(|| json!({})),
    }))
}

fn expand_tilde(raw: &str) -> PathBuf {
    if raw == "~" {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home);
        }
    } else if let Some(rest) = raw.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            return PathBuf::from(home).join(rest);
        }
    }
    PathBuf::from(raw)
}

fn extension_lower(path: &Path) -> String {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|s| format!(".{}", s.to_ascii_lowercase()))
        .unwrap_or_default()
}

fn check_local_path_safety(
    local_path: &Path,
    config: &AvatarCatalogConfig,
) -> Result<PathBuf, AvatarError> {
    if config.reject_parent_traversal {
        for comp in local_path.components() {
            if matches!(comp, Component::ParentDir) {
                return Err(AvatarError::path_traversal(
                    &local_path.display().to_string(),
                    "parent directory traversal ('..') is forbidden",
                ));
            }
        }
    }
    if !local_path.exists() || !local_path.is_file() {
        return Err(AvatarError::file_not_found(
            &local_path.display().to_string(),
        ));
    }
    let canonical = fs::canonicalize(local_path)?;
    if let Some(roots) = &config.allowed_import_roots {
        let mut inside = false;
        for root in roots {
            if let Ok(canon_root) = fs::canonicalize(root) {
                if canonical.starts_with(&canon_root) {
                    inside = true;
                    break;
                }
            }
        }
        if !inside {
            return Err(AvatarError::path_traversal(
                &canonical.display().to_string(),
                "path resolves outside configured allowed_import_roots",
            ));
        }
    }
    Ok(canonical)
}

#[derive(Debug)]
enum InspectedSource {
    LocalFile { path: PathBuf, ext: String },
    RemoteUrl { uri: String, ext: String, stem: String },
}

fn inspect_source(
    source_path_or_url: &str,
    config: &AvatarCatalogConfig,
) -> Result<InspectedSource, AvatarError> {
    let raw = source_path_or_url.trim();
    if raw.is_empty() {
        return Err(AvatarError::invalid_input(
            "source_path_or_url must be a non-empty string",
        ));
    }
    if raw.chars().any(|ch| (ch as u32) < 32) {
        return Err(AvatarError::invalid_input(
            "source_path_or_url contains control characters",
        ));
    }

    let blocked = config.blocked_scheme_set();
    if let Some(colon_idx) = raw.find(':') {
        let candidate_scheme = &raw[..colon_idx];
        let valid_scheme = !candidate_scheme.is_empty()
            && candidate_scheme
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'));
        if valid_scheme {
            let scheme = candidate_scheme.to_ascii_lowercase();
            if blocked.contains(&scheme) {
                return Err(AvatarError::blocked_uri_scheme(&scheme, "source_path_or_url"));
            }
            if scheme == "http" || scheme == "https" {
                let parsed = Url::parse(raw)
                    .map_err(|_| AvatarError::invalid_input("invalid remote URL"))?;
                if parsed.host_str().is_none() {
                    return Err(AvatarError::invalid_input(
                        "remote URL must include a hostname",
                    ));
                }
                let decoded_path = percent_decode_str(parsed.path()).decode_utf8_lossy();
                let p = Path::new(decoded_path.as_ref());
                let ext = extension_lower(p);
                let stem = p
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("Remote Avatar")
                    .to_string();
                return Ok(InspectedSource::RemoteUrl {
                    uri: raw.to_string(),
                    ext,
                    stem,
                });
            }
            if scheme == "file" {
                let parsed = Url::parse(raw)
                    .map_err(|_| AvatarError::invalid_input("invalid file:// URI"))?;
                let decoded_path = percent_decode_str(parsed.path()).decode_utf8_lossy();
                let local_path = expand_tilde(decoded_path.as_ref());
                let ext = extension_lower(&local_path);
                return Ok(InspectedSource::LocalFile {
                    path: local_path,
                    ext,
                });
            }
            if scheme.len() > 1 {
                return Err(AvatarError::unsupported_uri_scheme(&scheme));
            }
        }
    }

    let local_path = expand_tilde(raw);
    let ext = extension_lower(&local_path);
    Ok(InspectedSource::LocalFile {
        path: local_path,
        ext,
    })
}

#[derive(Debug, Clone)]
pub struct ImportAssetOptions<'a> {
    pub label: Option<&'a str>,
    pub actor_kind: Option<&'a str>,
    pub preferred_driver_id: Option<&'a str>,
    pub made_by: Option<&'a str>,
    pub metadata: Option<&'a Value>,
    pub platform: Option<&'a str>,
    pub ram_gb: Option<f64>,
    pub local_only: bool,
}

impl Default for ImportAssetOptions<'_> {
    fn default() -> Self {
        Self {
            label: None,
            actor_kind: None,
            preferred_driver_id: None,
            made_by: None,
            metadata: None,
            platform: None,
            ram_gb: None,
            local_only: true,
        }
    }
}

/// Validate and register ANY user-supplied avatar asset (photo, video, VRM/GLB, sprite, or custom kind).
pub fn import_avatar_asset(
    actor_id: &str,
    source_path_or_url: &str,
    asset_kind: &str,
    catalog: &Value,
    opts: &ImportAssetOptions<'_>,
    config: &AvatarCatalogConfig,
) -> Result<Value, AvatarError> {
    config.validate()?;
    let clean_actor = actor_id.trim();
    if clean_actor.is_empty() {
        return Err(AvatarError::invalid_input("actor_id must be a non-empty string"));
    }
    if let Some(meta) = opts.metadata {
        assert_no_forbidden_keys(meta, "metadata", config)?;
    }

    let inspected = inspect_source(source_path_or_url, config)?;
    let ext = match &inspected {
        InspectedSource::LocalFile { ext, .. } | InspectedSource::RemoteUrl { ext, .. } => {
            ext.clone()
        }
    };

    let mut clean_kind = asset_kind.trim().to_ascii_lowercase();
    if clean_kind.is_empty() {
        return Err(AvatarError::invalid_input(
            "asset_kind must be a non-empty string",
        ));
    }
    if clean_kind == "auto" {
        let inferred = catalog
            .get("extension_asset_kinds")
            .and_then(Value::as_object)
            .and_then(|m| m.get(&ext))
            .and_then(Value::as_str)
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                AvatarError::invalid_input(format!(
                    "cannot infer asset_kind from extension '{ext}'; supply an explicit asset_kind"
                ))
            })?;
        clean_kind = inferred;
    }

    let (source_kind, canonical_uri, content_identity, default_label, sha256_hex) = match inspected
    {
        InspectedSource::LocalFile { path, .. } => {
            let canonical = check_local_path_safety(&path, config)?;
            let meta = fs::metadata(&canonical)?;
            if meta.len() == 0 {
                return Err(AvatarError::empty_asset(&canonical.display().to_string()));
            }
            if meta.len() > config.max_import_bytes {
                return Err(AvatarError::asset_too_large(
                    meta.len(),
                    config.max_import_bytes,
                ));
            }
            let raw_bytes = fs::read(&canonical)?;
            if raw_bytes.is_empty() {
                return Err(AvatarError::empty_asset(&canonical.display().to_string()));
            }
            let h = hash_bytes(&raw_bytes);
            let default_lbl = canonical
                .file_stem()
                .or_else(|| canonical.file_name())
                .and_then(|s| s.to_str())
                .unwrap_or("avatar")
                .to_string();
            let sha = h.sha256.clone();
            let cid = json!({
                "sha256": h.sha256,
                "blake3": h.blake3,
                "bytes": h.bytes,
                "verified_bytes": true,
            });
            (
                "local_file",
                canonical.display().to_string(),
                cid,
                default_lbl,
                sha,
            )
        }
        InspectedSource::RemoteUrl { uri, stem, .. } => {
            let h = hash_bytes(uri.as_bytes());
            let sha = h.sha256.clone();
            let cid = json!({
                "sha256": h.sha256,
                "blake3": h.blake3,
                "bytes": Value::Null,
                "verified_bytes": false,
            });
            ("remote_url", uri, cid, stem, sha)
        }
    };

    let pref_driver = opts
        .preferred_driver_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("auto");
    let resolved_driver = match opts.platform {
        Some(plat) => Some(select_driver(
            &clean_kind,
            plat,
            opts.ram_gb.unwrap_or(16.0),
            Some(pref_driver),
            opts.local_only,
            catalog,
            None,
            config,
        )?),
        None => None,
    };

    let clean_actor_kind = opts
        .actor_kind
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("unspecified");
    let final_label = opts
        .label
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&default_label);
    let final_made_by = opts
        .made_by
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(clean_actor);

    Ok(json!({
        "schema_version": "1.0.0",
        "format": "avatar-asset-portable",
        "asset_id": format!("avatar:{clean_actor}:{}", &sha256_hex[..12]),
        "actor_id": clean_actor,
        "actor_kind": clean_actor_kind,
        "origin": "byo",
        "asset_kind": clean_kind,
        "label": final_label,
        "source": {
            "uri": canonical_uri,
            "source_kind": source_kind,
            "extension": ext,
        },
        "content_identity": content_identity,
        "preferred_driver_id": pref_driver,
        "resolved_driver": resolved_driver,
        "made_by": final_made_by,
        "profile_attachment_path": "identity.avatar_asset",
        "metadata": opts.metadata.cloned().unwrap_or_else(|| json!({})),
    }))
}

#[derive(Debug, Clone)]
pub struct CreationRecipeOptions<'a> {
    pub style_ref: Option<&'a str>,
    pub generator_id: Option<&'a str>,
    pub driver_id: &'a str,
    pub actor_kind: Option<&'a str>,
    pub asset_kind: &'a str,
    pub label: Option<&'a str>,
    pub platform: Option<&'a str>,
    pub ram_gb: Option<f64>,
    pub local_only: bool,
    pub aspect_ratio: &'a str,
    pub framing: &'a str,
    pub made_by: Option<&'a str>,
    pub metadata: Option<&'a Value>,
}

impl Default for CreationRecipeOptions<'_> {
    fn default() -> Self {
        Self {
            style_ref: None,
            generator_id: None,
            driver_id: "auto",
            actor_kind: None,
            asset_kind: "photo",
            label: None,
            platform: None,
            ram_gb: None,
            local_only: true,
            aspect_ratio: "1:1",
            framing: "head-and-shoulders",
            made_by: None,
            metadata: None,
        }
    }
}

/// Build a provider-agnostic describe-and-create avatar recipe with guided flow metadata.
pub fn build_avatar_creation_recipe(
    actor_id: &str,
    description: &str,
    catalog: &Value,
    opts: &CreationRecipeOptions<'_>,
    config: &AvatarCatalogConfig,
) -> Result<Value, AvatarError> {
    config.validate()?;
    let clean_actor = actor_id.trim();
    if clean_actor.is_empty() {
        return Err(AvatarError::invalid_input("actor_id must be a non-empty string"));
    }
    let clean_desc = description.trim();
    if clean_desc.is_empty() {
        return Err(AvatarError::invalid_input(
            "description must be a non-empty string",
        ));
    }
    let clean_asset_kind = opts.asset_kind.trim().to_ascii_lowercase();
    if clean_asset_kind.is_empty() {
        return Err(AvatarError::invalid_input(
            "asset_kind must be a non-empty string",
        ));
    }
    if let Some(meta) = opts.metadata {
        assert_no_forbidden_keys(meta, "metadata", config)?;
    }

    let blocked = config.blocked_scheme_set();
    let clean_style_ref: Option<String> = match opts.style_ref.map(str::trim) {
        Some(s) if !s.is_empty() => {
            if let Some(idx) = s.find(':') {
                let scheme = s[..idx].to_ascii_lowercase();
                if blocked.contains(&scheme) {
                    return Err(AvatarError::blocked_uri_scheme(&scheme, "style_ref"));
                }
            }
            Some(s.to_string())
        }
        _ => None,
    };

    let guided_flow = catalog
        .get("guided_creation_flow")
        .cloned()
        .unwrap_or_else(|| json!({}));

    let clean_generator = match opts.generator_id.map(str::trim) {
        Some(g) if !g.is_empty() && !g.eq_ignore_ascii_case("auto") => g.to_string(),
        _ => "configured-default".to_string(),
    };

    let clean_driver = {
        let d = opts.driver_id.trim();
        if d.is_empty() {
            "auto"
        } else {
            d
        }
    };
    let resolved_driver = match opts.platform {
        Some(plat) => Some(select_driver(
            &clean_asset_kind,
            plat,
            opts.ram_gb.unwrap_or(16.0),
            Some(clean_driver),
            opts.local_only,
            catalog,
            None,
            config,
        )?),
        None => None,
    };

    let clean_actor_kind = opts
        .actor_kind
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("unspecified");
    let framing = {
        let f = opts.framing.trim();
        if f.is_empty() {
            "head-and-shoulders"
        } else {
            f
        }
    };
    let aspect_ratio = {
        let a = opts.aspect_ratio.trim();
        if a.is_empty() {
            "1:1"
        } else {
            a
        }
    };
    let tips = guided_flow
        .get("lip_sync_framing_tips")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    let prompt_spec = json!({
        "description": clean_desc,
        "style_ref": clean_style_ref,
        "framing": framing,
        "aspect_ratio": aspect_ratio,
        "lip_sync_ready_guidance": tips,
    });

    let digest_input = json!({
        "actor_id": clean_actor,
        "actor_kind": clean_actor_kind,
        "target_asset_kind": clean_asset_kind,
        "generator_id": clean_generator,
        "prompt_spec": prompt_spec,
        "requested_driver_id": clean_driver,
    });
    let digest = hash_json(&digest_input)?;
    let sha12 = &digest["sha256"].as_str().unwrap_or("")[..12];

    let default_lbl: String = clean_desc.chars().take(64).collect();
    let final_label = opts
        .label
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&default_lbl);
    let final_made_by = opts
        .made_by
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(clean_actor);

    Ok(json!({
        "schema_version": "1.0.0",
        "format": "avatar-creation-recipe",
        "recipe_id": format!("avatar-recipe:{clean_actor}:{sha12}"),
        "actor_id": clean_actor,
        "actor_kind": clean_actor_kind,
        "origin": "describe_and_create",
        "label": final_label,
        "target_asset_kind": clean_asset_kind,
        "generator": {
            "generator_id": clean_generator,
            "provider_agnostic": true,
        },
        "prompt_spec": prompt_spec,
        "driver": {
            "requested_driver_id": clean_driver,
            "resolved": resolved_driver,
        },
        "guided_flow": guided_flow,
        "content_identity": digest,
        "made_by": final_made_by,
        "profile_attachment_path": "identity.avatar_asset",
        "metadata": opts.metadata.cloned().unwrap_or_else(|| json!({})),
    }))
}

/// Immutably attach a portable AvatarAsset record to a person-profile JSON object under `identity.avatar_asset`.
pub fn attach_avatar_to_profile_identity(
    profile: &Value,
    avatar_asset: &Value,
    config: &AvatarCatalogConfig,
) -> Result<Value, AvatarError> {
    if !profile.is_object() {
        return Err(AvatarError::invalid_input("profile must be an object"));
    }
    if !avatar_asset.is_object() {
        return Err(AvatarError::invalid_input("avatar_asset must be an object"));
    }
    assert_no_forbidden_keys(profile, "profile", config)?;
    assert_no_forbidden_keys(avatar_asset, "avatar_asset", config)?;

    let mut out = profile.clone();
    if let Some(obj) = out.as_object_mut() {
        if !obj.get("identity").is_some_and(Value::is_object) {
            obj.insert("identity".to_string(), Value::Object(Map::new()));
        }
        if let Some(id_obj) = obj.get_mut("identity").and_then(Value::as_object_mut) {
            id_obj.insert("avatar_asset".to_string(), avatar_asset.clone());
        }
    }
    Ok(out)
}
