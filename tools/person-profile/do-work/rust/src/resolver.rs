//! Open 10-facet ActorProfile inheritance resolver, provenance tracker (Pattern 106),
//! portable export/import with canonical SHA-256 integrity verification, and cold-start policy.

use crate::config::{AvailabilityPolicy, ProfileConfig, FACET_NAMES};
use crate::error::ProfileError;
use crate::schedules::evaluate_availability;
use chrono::Utc;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{OnceLock, RwLock};
use std::time::SystemTime;

static FILE_CACHE: OnceLock<RwLock<HashMap<PathBuf, (SystemTime, Value)>>> = OnceLock::new();

fn file_cache() -> &'static RwLock<HashMap<PathBuf, (SystemTime, Value)>> {
    FILE_CACHE.get_or_init(|| RwLock::new(HashMap::new()))
}

/// Mtime-cached JSON loader (zero redundant disk reads when unchanged).
pub fn load_json_cached(path: &Path) -> Result<Value, ProfileError> {
    let resolved = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let mtime = fs::metadata(&resolved)?.modified()?;
    if let Ok(guard) = file_cache().read() {
        if let Some((cached_mtime, val)) = guard.get(&resolved) {
            if *cached_mtime == mtime {
                return Ok(val.clone());
            }
        }
    }
    let text = fs::read_to_string(&resolved)?;
    let parsed: Value = serde_json::from_str(&text)?;
    if let Ok(mut guard) = file_cache().write() {
        guard.insert(resolved, (mtime, parsed.clone()));
    }
    Ok(parsed)
}

pub fn load_schema(path: &Path) -> Result<Value, ProfileError> {
    load_json_cached(path)
}

pub fn load_starter_packs(path: &Path) -> Result<Value, ProfileError> {
    load_json_cached(path)
}

/// Pattern 12: Fail-closed check against prototype/code-execution keys and max nesting depth.
pub fn assert_no_forbidden_keys(
    value: &Value,
    label: &str,
    config: &ProfileConfig,
) -> Result<(), ProfileError> {
    let forbidden = config.forbidden_key_set();
    assert_no_forbidden_keys_inner(value, label, 0, config.max_nesting_depth, &forbidden)
}

fn assert_no_forbidden_keys_inner(
    value: &Value,
    label: &str,
    depth: usize,
    max_depth: usize,
    forbidden: &HashSet<String>,
) -> Result<(), ProfileError> {
    if depth > max_depth {
        return Err(ProfileError::MaxDepthExceeded {
            limit: max_depth,
            path: label.to_string(),
        });
    }
    match value {
        Value::Object(map) => {
            for (k, v) in map {
                if forbidden.contains(k) {
                    return Err(ProfileError::ForbiddenKey {
                        key: k.clone(),
                        path: label.to_string(),
                    });
                }
                if v.is_object() || v.is_array() {
                    let next = format!("{label}.{k}");
                    assert_no_forbidden_keys_inner(v, &next, depth + 1, max_depth, forbidden)?;
                }
            }
        }
        Value::Array(arr) => {
            for (idx, item) in arr.iter().enumerate() {
                if item.is_object() || item.is_array() {
                    let next = format!("{label}[{idx}]");
                    assert_no_forbidden_keys_inner(item, &next, depth + 1, max_depth, forbidden)?;
                }
            }
        }
        _ => {}
    }
    Ok(())
}

fn chime_row_key(row: &Map<String, Value>) -> Option<String> {
    if let Some(id) = row.get("id").and_then(Value::as_str) {
        let t = id.trim();
        if !t.is_empty() {
            return Some(format!("id:{t}"));
        }
    }
    if let (Some(actor), Some(event)) = (row.get("actor"), row.get("event")) {
        if !actor.is_null() && !event.is_null() {
            let a = actor
                .as_str()
                .map(str::to_string)
                .unwrap_or_else(|| actor.to_string());
            let e = event
                .as_str()
                .map(str::to_string)
                .unwrap_or_else(|| event.to_string());
            return Some(format!("ae:{a}|{e}"));
        }
    }
    None
}

fn id_key(row: &Map<String, Value>) -> Option<String> {
    row.get("id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn is_truthy(val: Option<&Value>) -> bool {
    match val {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_f64().is_some_and(|f| f != 0.0),
        Some(Value::String(s)) => !s.is_empty(),
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::Object(m)) => !m.is_empty(),
    }
}

fn merge_keyed_list<F>(base_items: &[Value], overlay_items: &[Value], key_fn: F) -> Vec<Value>
where
    F: Fn(&Map<String, Value>) -> Option<String>,
{
    let mut ordered_keys: Vec<String> = Vec::new();
    let mut by_key: HashMap<String, Value> = HashMap::new();
    let mut unkeyed: Vec<Value> = Vec::new();

    for item in base_items {
        if let Some(obj) = item.as_object() {
            if let Some(k) = key_fn(obj) {
                if !by_key.contains_key(&k) {
                    ordered_keys.push(k.clone());
                }
                by_key.insert(k, item.clone());
                continue;
            }
        }
        unkeyed.push(item.clone());
    }

    for item in overlay_items {
        if let Some(obj) = item.as_object() {
            if let Some(k) = key_fn(obj) {
                if is_truthy(obj.get("$delete")) || is_truthy(obj.get("$remove")) {
                    by_key.remove(&k);
                    if let Some(pos) = ordered_keys.iter().position(|x| x == &k) {
                        ordered_keys.remove(pos);
                    }
                    continue;
                }
                if let Some(existing) = by_key.get(&k) {
                    if existing.is_object() && !is_truthy(obj.get("$replace")) {
                        let mut merged = deep_merge(existing, item, &[]);
                        if let Some(m) = merged.as_object_mut() {
                            m.remove("$replace");
                        }
                        by_key.insert(k, merged);
                        continue;
                    }
                }
                let mut clean = item.clone();
                if let Some(m) = clean.as_object_mut() {
                    m.remove("$replace");
                }
                if !by_key.contains_key(&k) {
                    ordered_keys.push(k.clone());
                }
                by_key.insert(k, clean);
                continue;
            }
        }
        unkeyed.push(item.clone());
    }

    let mut out = Vec::with_capacity(ordered_keys.len() + unkeyed.len());
    for k in ordered_keys {
        if let Some(v) = by_key.remove(&k) {
            out.push(v);
        }
    }
    out.extend(unkeyed);
    out
}

/// Deterministic facet-aware deep merge (never mutates inputs).
pub fn deep_merge(base: &Value, overlay: &Value, path: &[&str]) -> Value {
    if overlay.is_null() {
        return base.clone();
    }
    if let Some(ov_map) = overlay.as_object() {
        if ov_map.get("$replace").and_then(Value::as_bool) == Some(true) {
            let mut replaced = ov_map.clone();
            replaced.remove("$replace");
            return Value::Object(replaced);
        }
        let Some(base_map) = base.as_object() else {
            return overlay.clone();
        };
        let mut result = base_map.clone();
        for (k, v) in ov_map {
            if k == "$replace" {
                continue;
            }
            if let Some(v_map) = v.as_object() {
                if is_truthy(v_map.get("$delete")) || is_truthy(v_map.get("$remove")) {
                    result.remove(k);
                    continue;
                }
            }
            let mut child_path: Vec<&str> = Vec::with_capacity(path.len() + 1);
            child_path.extend_from_slice(path);
            child_path.push(k.as_str());
            if let Some(existing) = result.get(k) {
                let merged = deep_merge(existing, v, &child_path);
                result.insert(k.clone(), merged);
            } else {
                result.insert(k.clone(), v.clone());
            }
        }
        return Value::Object(result);
    }

    if let (Some(base_arr), Some(ov_arr)) = (base.as_array(), overlay.as_array()) {
        if path == ["trigger_bindings"] || path == ["schedules"] {
            return Value::Array(merge_keyed_list(base_arr, ov_arr, id_key));
        }
        if path == ["chimes_and_audio", "matrix"] {
            return Value::Array(merge_keyed_list(base_arr, ov_arr, chime_row_key));
        }
    }

    overlay.clone()
}

/// Pattern 106: Provenance record showing which layer last set each facet and at what precedence.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct FacetProvenance {
    pub facet: String,
    pub source_layer: String,
    pub layer_kind: String,
    pub precedence_order: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum LayerRef {
    Id(String),
    Inline(Value),
}

fn flatten_store(store: Option<&Value>) -> HashMap<String, Value> {
    let mut merged = HashMap::new();
    let loaded_file: Value;
    let raw = match store {
        Some(Value::Object(map)) => map,
        Some(Value::String(path_str)) => {
            let p = Path::new(path_str.trim());
            if !p.is_file() {
                return merged;
            }
            match load_json_cached(p) {
                Ok(v) => {
                    loaded_file = v;
                    match loaded_file.as_object() {
                        Some(map) => map,
                        None => return merged,
                    }
                }
                Err(_) => return merged,
            }
        }
        _ => return merged,
    };
    for section in ["bases", "profiles", "overlays"] {
        if let Some(sec) = raw.get(section).and_then(Value::as_object) {
            for (k, v) in sec {
                merged.insert(k.clone(), v.clone());
            }
        }
    }
    for (k, v) in raw {
        if !matches!(k.as_str(), "bases" | "profiles" | "overlays") && v.is_object() {
            merged.insert(k.clone(), v.clone());
        }
    }
    merged
}

fn lookup_layer<'a>(
    layer_id: &str,
    store_map: &'a HashMap<String, Value>,
    packs: &'a Value,
) -> Result<&'a Value, ProfileError> {
    if let Some(v) = store_map.get(layer_id) {
        return Ok(v);
    }
    if let Some(v) = packs
        .get("bases")
        .and_then(Value::as_object)
        .and_then(|m| m.get(layer_id))
    {
        return Ok(v);
    }
    if let Some(v) = packs
        .get("overlays")
        .and_then(Value::as_object)
        .and_then(|m| m.get(layer_id))
    {
        return Ok(v);
    }
    Err(ProfileError::LayerNotFound {
        layer_id: layer_id.to_string(),
    })
}

fn extract_extends(layer: &Value) -> Vec<String> {
    let ext = layer
        .get("inheritance")
        .and_then(Value::as_object)
        .and_then(|i| i.get("extends"))
        .filter(|v| !v.is_null())
        .or_else(|| layer.get("extends").filter(|v| !v.is_null()));
    match ext {
        Some(Value::String(s)) => {
            let t = s.trim();
            if t.is_empty() {
                Vec::new()
            } else {
                vec![t.to_string()]
            }
        }
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|v| match v {
                Value::String(s) => {
                    let t = s.trim();
                    if t.is_empty() {
                        None
                    } else {
                        Some(t.to_string())
                    }
                }
                _ => None,
            })
            .collect(),
        _ => Vec::new(),
    }
}

fn extract_overlay_order(layer: &Value) -> Vec<String> {
    layer
        .get("inheritance")
        .and_then(|i| i.get("overlay_order"))
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(str::trim).filter(|s| !s.is_empty()))
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

fn sync_identity_fields(profile: &mut Value) {
    let Some(obj) = profile.as_object_mut() else {
        return;
    };
    if !obj.get("identity").is_some_and(Value::is_object) {
        obj.insert("identity".to_string(), Value::Object(Map::new()));
    }
    for field in ["actor_id", "display_name", "actor_kind"] {
        let top = obj.get(field).cloned().filter(|v| is_truthy(Some(v)));
        let inner = obj
            .get("identity")
            .and_then(Value::as_object)
            .and_then(|m| m.get(field))
            .cloned()
            .filter(|v| is_truthy(Some(v)));
        match (top, inner) {
            (Some(t), None) => {
                if let Some(id_map) = obj.get_mut("identity").and_then(Value::as_object_mut) {
                    id_map.insert(field.to_string(), t);
                }
            }
            (_, Some(i)) => {
                obj.insert(field.to_string(), i);
            }
            _ => {}
        }
    }
}

fn record_layer_provenance(
    layer: &Value,
    source_layer: &str,
    layer_kind: &str,
    order: usize,
    provenance: &mut BTreeMap<String, FacetProvenance>,
) {
    let Some(map) = layer.as_object() else {
        return;
    };
    for key in map.keys() {
        if matches!(
            key.as_str(),
            "overlay_id" | "profile_id" | "schema_version" | "label" | "$replace" | "_resolved"
        ) {
            continue;
        }
        provenance.insert(
            key.clone(),
            FacetProvenance {
                facet: key.clone(),
                source_layer: source_layer.to_string(),
                layer_kind: layer_kind.to_string(),
                precedence_order: order,
            },
        );
    }
}

/// Create a zero-setup turn-1 10-facet actor profile from starter packs.
pub fn default_profile(
    actor_id: &str,
    display_name: &str,
    actor_kind: &str,
    overrides: Option<&Value>,
    starter_packs: &Value,
    config: &ProfileConfig,
) -> Result<Value, ProfileError> {
    config.validate()?;
    let base_id = starter_packs
        .get("default_base_id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or(&config.default_base_id);
    let mut base = starter_packs
        .get("bases")
        .and_then(Value::as_object)
        .and_then(|m| m.get(base_id))
        .cloned()
        .ok_or_else(|| ProfileError::LayerNotFound {
            layer_id: base_id.to_string(),
        })?;

    if let Some(obj) = base.as_object_mut() {
        obj.insert("profile_id".to_string(), json!(actor_id));
        obj.insert("actor_id".to_string(), json!(actor_id));
        obj.insert("display_name".to_string(), json!(display_name));
        obj.insert("actor_kind".to_string(), json!(actor_kind));
        if !obj.get("identity").is_some_and(Value::is_object) {
            obj.insert("identity".to_string(), Value::Object(Map::new()));
        }
        if let Some(id_obj) = obj.get_mut("identity").and_then(Value::as_object_mut) {
            id_obj.insert("actor_id".to_string(), json!(actor_id));
            id_obj.insert("display_name".to_string(), json!(display_name));
            id_obj.insert("actor_kind".to_string(), json!(actor_kind));
        }
    }

    if let Some(ov) = overrides {
        assert_no_forbidden_keys(ov, "default_profile.overrides", config)?;
        base = deep_merge(&base, ov, &[]);
    }
    sync_identity_fields(&mut base);
    Ok(base)
}

pub struct ResolveOptions<'a> {
    pub overlays: &'a [LayerRef],
    pub context: Option<&'a Map<String, Value>>,
    pub store: Option<&'a Value>,
    pub now_dt: Option<&'a str>,
    pub starter_packs: &'a Value,
    pub schema: Option<&'a Value>,
    pub include_default_base: bool,
    pub config: &'a ProfileConfig,
}

fn extract_schema_priorities(schema: Option<&Value>, config: &ProfileConfig) -> BTreeMap<String, i64> {
    let mut out = config.availability_priority.clone();
    if let Some(obj) = schema
        .and_then(|s| s.get("availability_priority"))
        .and_then(Value::as_object)
    {
        for (k, v) in obj {
            if let Some(n) = v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)) {
                out.insert(k.clone(), n);
            }
        }
    }
    out
}

fn extract_schema_policies(
    schema: Option<&Value>,
    config: &ProfileConfig,
) -> BTreeMap<String, AvailabilityPolicy> {
    let mut out = config.availability_policies.clone();
    if let Some(obj) = schema
        .and_then(|s| s.get("availability_policies"))
        .and_then(Value::as_object)
    {
        for (k, v) in obj {
            if let Ok(pol) = serde_json::from_value::<AvailabilityPolicy>(v.clone()) {
                out.insert(k.clone(), pol);
            }
        }
    }
    out
}

/// Resolve an actor profile through Base -> `extends` chain -> `overlays` -> schedule auto-overlays,
/// with cycle detection (Pattern 12) and facet-level provenance tracking (Pattern 106).
pub fn resolve_profile(
    profile: &LayerRef,
    opts: &ResolveOptions<'_>,
) -> Result<Value, ProfileError> {
    opts.config.validate()?;
    let store_map = flatten_store(opts.store);
    let default_base_id = opts
        .starter_packs
        .get("default_base_id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or(&opts.config.default_base_id);

    let mut visited: HashSet<String> = HashSet::new();
    let mut active_stack: Vec<String> = Vec::new();
    let mut ordered_layers: Vec<(String, String, Value)> = Vec::new();

    #[allow(clippy::too_many_arguments)]
    fn visit(
        layer_ref: &LayerRef,
        label_hint: Option<&str>,
        layer_kind: &str,
        store_map: &HashMap<String, Value>,
        packs: &Value,
        config: &ProfileConfig,
        visited: &mut HashSet<String>,
        active_stack: &mut Vec<String>,
        ordered_layers: &mut Vec<(String, String, Value)>,
    ) -> Result<(), ProfileError> {
        if active_stack.len() > config.max_extends_depth {
            return Err(ProfileError::MaxDepthExceeded {
                limit: config.max_extends_depth,
                path: active_stack.join(" -> "),
            });
        }
        match layer_ref {
            LayerRef::Inline(val) => {
                assert_no_forbidden_keys(val, label_hint.unwrap_or("inline_profile"), config)?;
                fn non_empty_str(v: Option<&Value>) -> Option<&str> {
                    v.and_then(Value::as_str).filter(|s| !s.trim().is_empty())
                }
                let lid = non_empty_str(val.get("profile_id"))
                    .or_else(|| non_empty_str(val.get("actor_id")))
                    .or_else(|| {
                        non_empty_str(
                            val.get("identity")
                                .and_then(Value::as_object)
                                .and_then(|i| i.get("actor_id")),
                        )
                    })
                    .or_else(|| label_hint.filter(|s| !s.trim().is_empty()))
                    .unwrap_or("<inline>")
                    .to_string();
                if active_stack.contains(&lid) {
                    let mut chain = active_stack.clone();
                    chain.push(lid);
                    return Err(ProfileError::CycleDetected { chain });
                }
                active_stack.push(lid.clone());
                for parent_id in extract_extends(val) {
                    visit(
                        &LayerRef::Id(parent_id),
                        None,
                        "extends",
                        store_map,
                        packs,
                        config,
                        visited,
                        active_stack,
                        ordered_layers,
                    )?;
                }
                active_stack.pop();
                ordered_layers.push((lid, layer_kind.to_string(), val.clone()));
                Ok(())
            }
            LayerRef::Id(raw_id) => {
                let lid = raw_id.trim().to_string();
                if active_stack.contains(&lid) {
                    let mut chain = active_stack.clone();
                    chain.push(lid);
                    return Err(ProfileError::CycleDetected { chain });
                }
                if visited.contains(&lid) {
                    return Ok(());
                }
                let layer_val = lookup_layer(&lid, store_map, packs)?;
                assert_no_forbidden_keys(layer_val, &format!("profile({lid})"), config)?;
                active_stack.push(lid.clone());
                for parent_id in extract_extends(layer_val) {
                    visit(
                        &LayerRef::Id(parent_id),
                        None,
                        "extends",
                        store_map,
                        packs,
                        config,
                        visited,
                        active_stack,
                        ordered_layers,
                    )?;
                }
                active_stack.pop();
                visited.insert(lid.clone());
                ordered_layers.push((lid, layer_kind.to_string(), layer_val.clone()));
                Ok(())
            }
        }
    }

    if opts.include_default_base
        && opts
            .starter_packs
            .get("bases")
            .and_then(Value::as_object)
            .is_some_and(|m| m.contains_key(default_base_id))
    {
        visit(
            &LayerRef::Id(default_base_id.to_string()),
            None,
            "base",
            &store_map,
            opts.starter_packs,
            opts.config,
            &mut visited,
            &mut active_stack,
            &mut ordered_layers,
        )?;
    }

    visit(
        profile,
        Some("target_profile"),
        "profile",
        &store_map,
        opts.starter_packs,
        opts.config,
        &mut visited,
        &mut active_stack,
        &mut ordered_layers,
    )?;

    let mut effective = Value::Object(Map::new());
    let mut source_chain: Vec<String> = Vec::new();
    let mut provenance: BTreeMap<String, FacetProvenance> = BTreeMap::new();
    let mut step_order: usize = 0;

    for (lid, kind, layer) in &ordered_layers {
        effective = deep_merge(&effective, layer, &[]);
        source_chain.push(lid.clone());
        step_order += 1;
        record_layer_provenance(layer, lid, kind, step_order, &mut provenance);
    }

    // 2. Apply declarative overlay_order + explicit caller overlays.
    let mut applied_overlays: Vec<String> = Vec::new();
    let mut combined_overlays: Vec<LayerRef> = extract_overlay_order(&effective)
        .into_iter()
        .map(LayerRef::Id)
        .collect();
    combined_overlays.extend(opts.overlays.iter().cloned());

    for (idx, ov) in combined_overlays.iter().enumerate() {
        match ov {
            LayerRef::Inline(val) => {
                assert_no_forbidden_keys(val, &format!("overlay[{idx}]"), opts.config)?;
                let ov_id = val
                    .get("overlay_id")
                    .and_then(Value::as_str)
                    .or_else(|| val.get("id").and_then(Value::as_str))
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("<inline-overlay-{idx}>"));
                effective = deep_merge(&effective, val, &[]);
                applied_overlays.push(ov_id.clone());
                step_order += 1;
                record_layer_provenance(val, &ov_id, "overlay", step_order, &mut provenance);
            }
            LayerRef::Id(raw) => {
                let ov_id = raw.trim();
                if ov_id.is_empty() {
                    continue;
                }
                let ov_val = lookup_layer(ov_id, &store_map, opts.starter_packs)?;
                assert_no_forbidden_keys(ov_val, &format!("overlay({ov_id})"), opts.config)?;
                effective = deep_merge(&effective, ov_val, &[]);
                applied_overlays.push(ov_id.to_string());
                step_order += 1;
                record_layer_provenance(ov_val, ov_id, "overlay", step_order, &mut provenance);
            }
        }
    }

    // 3. Evaluate schedules deterministically against now_dt + context.
    sync_identity_fields(&mut effective);
    let mut tz_ctx = opts.context.cloned().unwrap_or_default();
    if !tz_ctx.contains_key("timezone") {
        if let Some(id_tz) = effective
            .get("identity")
            .and_then(|i| i.get("timezone"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            tz_ctx.insert("timezone".to_string(), json!(id_tz));
        }
    }

    let default_state = effective
        .get("naming_and_presence")
        .and_then(|n| n.get("default_availability_state"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("open");

    let empty_sched: Vec<Value> = Vec::new();
    let schedules = effective
        .get("schedules")
        .and_then(Value::as_array)
        .unwrap_or(&empty_sched);

    let priorities = extract_schema_priorities(opts.schema, opts.config);
    let policies = extract_schema_policies(opts.schema, opts.config);

    let availability = evaluate_availability(
        schedules,
        opts.now_dt,
        Some(&tz_ctx),
        default_state,
        Some(&priorities),
        Some(&policies),
    )?;

    // 4. Auto-apply overlays activated by matched schedules (single pass, no recursion).
    let mut schedule_overlays: Vec<String> = Vec::new();
    for ov_id in &availability.active_overlays {
        if applied_overlays.contains(ov_id) {
            continue;
        }
        let Ok(ov_val) = lookup_layer(ov_id, &store_map, opts.starter_packs) else {
            // Unknown schedule overlay ID is skipped safely without crashing availability evaluation.
            continue;
        };
        assert_no_forbidden_keys(ov_val, &format!("schedule_overlay({ov_id})"), opts.config)?;
        effective = deep_merge(&effective, ov_val, &[]);
        applied_overlays.push(ov_id.clone());
        schedule_overlays.push(ov_id.clone());
        step_order += 1;
        record_layer_provenance(
            ov_val,
            ov_id,
            "schedule_overlay",
            step_order,
            &mut provenance,
        );
    }

    sync_identity_fields(&mut effective);
    let resolved_meta = json!({
        "source_chain": source_chain,
        "applied_overlays": applied_overlays,
        "schedule_overlays": schedule_overlays,
        "availability": availability,
        "resolved_at": availability.evaluated_at,
        "provenance": provenance,
    });
    if let Some(obj) = effective.as_object_mut() {
        obj.insert("_resolved".to_string(), resolved_meta);
    }
    Ok(effective)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ColdStartPolicy {
    pub should_dispatch: bool,
    pub active_actor_count: i64,
    pub on_zero_actors: String,
    pub preferred_harness: String,
    pub model_cascade: Vec<String>,
    pub default_target_scope: String,
    pub max_auto_spawn: i64,
}

/// Deterministic 0-actor cold-start dispatch policy evaluation.
pub fn resolve_cold_start_policy(
    resolved_profile: &Value,
    active_actor_count: i64,
) -> Result<ColdStartPolicy, ProfileError> {
    if active_actor_count < 0 {
        return Err(ProfileError::NegativeActorCount {
            count: active_actor_count,
        });
    }
    let cold = resolved_profile
        .get("cold_start_dispatch")
        .and_then(Value::as_object);

    let on_zero = cold
        .and_then(|c| c.get("on_zero_actors"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("spawn_default")
        .to_string();
    let should_dispatch = active_actor_count == 0
        && !matches!(on_zero.as_str(), "noop" | "none" | "off" | "disabled");

    let preferred_harness = cold
        .and_then(|c| c.get("preferred_harness"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("default")
        .to_string();

    let model_cascade = cold
        .and_then(|c| c.get("model_cascade"))
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();

    let default_target_scope = cold
        .and_then(|c| c.get("default_target_scope"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("workspace")
        .to_string();

    let max_auto_spawn = cold
        .and_then(|c| c.get("max_auto_spawn"))
        .and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)))
        .unwrap_or(1);

    Ok(ColdStartPolicy {
        should_dispatch,
        active_actor_count,
        on_zero_actors: on_zero,
        preferred_harness,
        model_cascade,
        default_target_scope,
        max_auto_spawn,
    })
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ValidationResult {
    pub valid: bool,
    pub errors: Vec<String>,
}

/// Fail-closed validation of an open 10-facet actor profile (zero closed enums).
pub fn validate_actor_profile(profile: &Value, config: &ProfileConfig) -> ValidationResult {
    let mut errors = Vec::new();
    let Some(obj) = profile.as_object() else {
        return ValidationResult {
            valid: false,
            errors: vec!["profile must be an object".to_string()],
        };
    };
    if let Err(err) = assert_no_forbidden_keys(profile, "profile", config) {
        errors.push(err.to_string());
    }

    match obj.get("identity") {
        Some(v) if !v.is_null() && !v.is_object() => {
            errors.push("identity must be an object".to_string());
        }
        opt => {
            let id_obj = opt.and_then(Value::as_object);
            fn non_empty_trimmed(v: Option<&Value>) -> Option<&str> {
                v.and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            }
            let actor_id = non_empty_trimmed(id_obj.and_then(|m| m.get("actor_id")))
                .or_else(|| non_empty_trimmed(obj.get("actor_id")))
                .unwrap_or("");
            let display_name = non_empty_trimmed(id_obj.and_then(|m| m.get("display_name")))
                .or_else(|| non_empty_trimmed(obj.get("display_name")))
                .unwrap_or("");
            if actor_id.is_empty() {
                errors.push("identity.actor_id (or actor_id) is required".to_string());
            }
            if display_name.is_empty() {
                errors.push("identity.display_name (or display_name) is required".to_string());
            }
        }
    }

    if let Some(triggers) = obj.get("trigger_bindings").filter(|v| !v.is_null()) {
        match triggers.as_array() {
            None => errors.push("trigger_bindings must be a list".to_string()),
            Some(arr) => {
                for (idx, trig) in arr.iter().enumerate() {
                    let Some(tobj) = trig.as_object() else {
                        errors.push(format!("trigger_bindings[{idx}] must be an object"));
                        continue;
                    };
                    let tid = tobj
                        .get("id")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or("");
                    if tid.is_empty() {
                        errors.push(format!("trigger_bindings[{idx}].id is required"));
                    }
                    let modality = tobj
                        .get("modality")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .unwrap_or("");
                    if modality.is_empty() {
                        errors.push(format!("trigger_bindings[{idx}].modality is required"));
                    }
                    let ops_ok = tobj
                        .get("operations")
                        .and_then(Value::as_array)
                        .is_some_and(|a| !a.is_empty());
                    if !ops_ok {
                        errors.push(format!(
                            "trigger_bindings[{idx}].operations must be a non-empty list"
                        ));
                    }
                }
            }
        }
    }

    if let Some(scheds) = obj.get("schedules").filter(|v| !v.is_null()) {
        if !scheds.is_array() {
            errors.push("schedules must be a list".to_string());
        }
    }

    if let Some(chimes) = obj.get("chimes_and_audio").filter(|v| !v.is_null()) {
        if !chimes.is_object() {
            errors.push("chimes_and_audio must be an object".to_string());
        }
    }

    ValidationResult {
        valid: errors.is_empty(),
        errors,
    }
}

/// Canonical sorted-key compact JSON SHA-256 digest (`sha256:<hex>`).
pub fn canonical_digest(payload: &Value) -> Result<String, ProfileError> {
    // serde_json uses BTreeMap for Map by default, so to_string produces sorted keys with compact separators.
    let encoded = serde_json::to_string(payload)?;
    let mut hasher = Sha256::new();
    hasher.update(encoded.as_bytes());
    let hex = format!("{:x}", hasher.finalize());
    Ok(format!("sha256:{hex}"))
}

/// Export a full profile or selected facet pack into a portable, integrity-checked JSON envelope.
pub fn export_portable(
    profile: &Value,
    facets: Option<&[String]>,
    exported_at: Option<&str>,
    config: &ProfileConfig,
) -> Result<Value, ProfileError> {
    assert_no_forbidden_keys(profile, "export_portable", config)?;
    let Some(obj) = profile.as_object() else {
        return Err(ProfileError::InvalidBundle {
            reason: "profile must be an object".to_string(),
        });
    };

    let mut selected_keys: Vec<String> = match facets {
        Some(list) => list.to_vec(),
        None => {
            let mut keys: Vec<String> = FACET_NAMES
                .iter()
                .filter(|k| obj.contains_key(**k))
                .map(|s| (*s).to_string())
                .collect();
            for k in obj.keys() {
                if !keys.contains(k)
                    && !matches!(
                        k.as_str(),
                        "_resolved"
                            | "schema_version"
                            | "profile_id"
                            | "actor_id"
                            | "display_name"
                            | "actor_kind"
                            | "created_at"
                            | "updated_at"
                    )
                {
                    keys.push(k.clone());
                }
            }
            keys
        }
    };
    // Deduplicate preserving order
    let mut seen = HashSet::new();
    selected_keys.retain(|k| seen.insert(k.clone()));

    let mut exported_facets = Map::new();
    for key in &selected_keys {
        if let Some(val) = obj.get(key) {
            exported_facets.insert(key.clone(), val.clone());
        }
    }

    let actor_id = obj
        .get("identity")
        .and_then(Value::as_object)
        .and_then(|i| i.get("actor_id"))
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            obj.get("actor_id")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
        })
        .unwrap_or("")
        .to_string();

    let ts = match exported_at {
        Some(s) if !s.trim().is_empty() => s.to_string(),
        _ => Utc::now().to_rfc3339(),
    };

    let mut facet_keys: Vec<String> = exported_facets.keys().cloned().collect();
    facet_keys.sort();

    let body = json!({
        "format": "actor-profile-portable",
        "version": "2.0.0",
        "exported_at": ts,
        "source_actor_id": actor_id,
        "facet_keys": facet_keys,
        "facets": Value::Object(exported_facets),
    });
    let digest = canonical_digest(&body)?;
    let mut envelope = body;
    if let Some(m) = envelope.as_object_mut() {
        m.insert("digest".to_string(), json!(digest));
    }
    Ok(envelope)
}

/// Import a portable profile/facet bundle onto `target_profile` or a fresh starter profile.
pub fn import_portable(
    bundle: &Value,
    target_profile: Option<&Value>,
    starter_packs: Option<&Value>,
    mode: &str,
    verify_digest: bool,
    config: &ProfileConfig,
) -> Result<Value, ProfileError> {
    let Some(obj) = bundle.as_object() else {
        return Err(ProfileError::InvalidBundle {
            reason: "portable bundle must be an object".to_string(),
        });
    };
    assert_no_forbidden_keys(bundle, "import_portable", config)?;

    let fmt = obj.get("format").and_then(Value::as_str).unwrap_or("");
    if fmt != "actor-profile-portable" {
        return Err(ProfileError::InvalidBundle {
            reason: format!("unsupported portable format: '{fmt}'"),
        });
    }
    let Some(facets_val) = obj.get("facets").filter(|v| v.is_object()) else {
        return Err(ProfileError::InvalidBundle {
            reason: "portable bundle missing 'facets' object".to_string(),
        });
    };

    if verify_digest {
        let provided = obj.get("digest").and_then(Value::as_str).unwrap_or("");
        let mut check_map = obj.clone();
        check_map.remove("digest");
        let expected = canonical_digest(&Value::Object(check_map))?;
        if provided.is_empty() || provided != expected {
            return Err(ProfileError::DigestMismatch {
                expected,
                actual: provided.to_string(),
            });
        }
    }

    let mut base = match target_profile {
        Some(tp) => tp.clone(),
        None => {
            let id_facet = facets_val.get("identity").and_then(Value::as_object);
            let actor_id = id_facet
                .and_then(|m| m.get("actor_id"))
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .or_else(|| {
                    obj.get("source_actor_id")
                        .and_then(Value::as_str)
                        .filter(|s| !s.trim().is_empty())
                })
                .unwrap_or("actor:imported");
            let display_name = id_facet
                .and_then(|m| m.get("display_name"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or("Imported Actor");
            let actor_kind = id_facet
                .and_then(|m| m.get("actor_kind"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or("human");
            if let Some(packs) = starter_packs {
                default_profile(actor_id, display_name, actor_kind, None, packs, config)?
            } else {
                json!({
                    "profile_id": actor_id,
                    "actor_id": actor_id,
                    "display_name": display_name,
                    "actor_kind": actor_kind,
                    "identity": {
                        "actor_id": actor_id,
                        "display_name": display_name,
                        "actor_kind": actor_kind,
                    }
                })
            }
        }
    };

    match mode {
        "replace" => {
            if let (Some(base_map), Some(facets_map)) =
                (base.as_object_mut(), facets_val.as_object())
            {
                for (k, v) in facets_map {
                    base_map.insert(k.clone(), v.clone());
                }
            }
        }
        "merge" => {
            base = deep_merge(&base, facets_val, &[]);
        }
        other => {
            return Err(ProfileError::UnsupportedImportMode {
                mode: other.to_string(),
            });
        }
    }

    sync_identity_fields(&mut base);
    Ok(base)
}
