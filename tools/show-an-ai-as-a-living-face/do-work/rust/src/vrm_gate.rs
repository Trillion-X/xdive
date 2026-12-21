//! Generic avatar export-format ledger & VRM/GLB binary + JSON manifest intake gate.
//!
//! Full parity with `avatar_export_format_gate.py` PLUS binary GLB/VRM container validation:
//! - Magic bytes check (`0x46546C67` = `"glTF"`), glTF v2 header, exact container length,
//! - JSON chunk header check (`0x4E4F534A` = `"JSON"`), chunk bounds & size caps,
//! - Forbidden-key guard, `VRMC_vrm` (1.0) / `VRM` (0.x) extension & required humanoid skeleton bone verification.

use crate::catalog::assert_no_forbidden_keys;
use crate::config::AvatarCatalogConfig;
use crate::error::AvatarError;
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Component, Path, PathBuf};
use std::sync::{OnceLock, RwLock};
use std::time::SystemTime;

pub const GLB_MAGIC: u32 = 0x4654_6C67; // "glTF" little-endian
pub const GLB_VERSION_2: u32 = 2;
pub const GLB_CHUNK_JSON: u32 = 0x4E4F_534A; // "JSON" little-endian

static POLICY_CACHE: OnceLock<RwLock<HashMap<PathBuf, (SystemTime, Value)>>> = OnceLock::new();

fn policy_cache() -> &'static RwLock<HashMap<PathBuf, (SystemTime, Value)>> {
    POLICY_CACHE.get_or_init(|| RwLock::new(HashMap::new()))
}

pub fn load_avatar_format_policy(path: &Path) -> Result<Value, AvatarError> {
    let resolved = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let mtime = fs::metadata(&resolved)?.modified()?;
    if let Ok(guard) = policy_cache().read() {
        if let Some((cached_mtime, val)) = guard.get(&resolved) {
            if *cached_mtime == mtime {
                return Ok(val.clone());
            }
        }
    }
    let raw = fs::read_to_string(&resolved)?;
    let parsed: Value = serde_json::from_str(&raw)?;
    if let Ok(mut guard) = policy_cache().write() {
        guard.insert(resolved, (mtime, parsed.clone()));
    }
    Ok(parsed)
}

fn string_set_field(policy: &Value, key: &str) -> HashSet<String> {
    policy
        .get(key)
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default()
}

/// Decide-once generator VRM readiness ledger & glTF/VRM binary + manifest validator.
#[derive(Debug, Clone)]
pub struct AvatarExportFormatGate {
    policy: Value,
    reasons: HashMap<String, String>,
    vrm_extensions: HashSet<String>,
    required_bones: HashSet<String>,
    direct_formats: HashSet<String>,
    convertible_formats: HashSet<String>,
    rejected_formats: HashSet<String>,
    store_path: Option<PathBuf>,
    generators: BTreeMap<String, Value>,
    direct_ready_ids: HashSet<String>,
    needs_conversion_ids: HashSet<String>,
    digest: String,
}

impl AvatarExportFormatGate {
    pub fn from_policy_file(
        policy_path: &Path,
        store_path: Option<PathBuf>,
    ) -> Result<Self, AvatarError> {
        let policy = load_avatar_format_policy(policy_path)?;
        Self::from_policy(policy, store_path)
    }

    pub fn from_policy(policy: Value, store_path: Option<PathBuf>) -> Result<Self, AvatarError> {
        let reasons = policy
            .get("reason_codes")
            .and_then(Value::as_object)
            .map(|m| {
                m.iter()
                    .map(|(k, v)| (k.clone(), v.as_str().unwrap_or("").to_string()))
                    .collect()
            })
            .unwrap_or_default();

        let mut gate = Self {
            vrm_extensions: string_set_field(&policy, "required_vrm_extensions"),
            required_bones: string_set_field(&policy, "required_humanoid_bones"),
            direct_formats: string_set_field(&policy, "allowed_direct_intake_formats"),
            convertible_formats: string_set_field(&policy, "convertible_intermediate_formats"),
            rejected_formats: string_set_field(&policy, "rejected_static_formats"),
            policy,
            reasons,
            store_path,
            generators: BTreeMap::new(),
            direct_ready_ids: HashSet::new(),
            needs_conversion_ids: HashSet::new(),
            digest: String::new(),
        };

        if gate
            .store_path
            .as_ref()
            .is_some_and(|p| p.exists() && p.is_file())
        {
            gate.load()?;
        } else {
            if let Some(items) = gate.policy.get("generators").and_then(Value::as_array) {
                for item in items {
                    if let Some(gid) = item.get("generator_id").and_then(Value::as_str) {
                        gate.generators.insert(gid.to_string(), item.clone());
                    }
                }
            }
            gate.rebuild_indexes()?;
        }

        Ok(gate)
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    pub fn rejected_formats(&self) -> &HashSet<String> {
        &self.rejected_formats
    }

    fn reason(&self, code: &str) -> String {
        self.reasons
            .get(code)
            .cloned()
            .unwrap_or_else(|| code.to_string())
    }

    fn rebuild_indexes(&mut self) -> Result<(), AvatarError> {
        let mut direct = HashSet::new();
        let mut convert = HashSet::new();

        for (gid, rec) in &self.generators {
            let fmts = string_set_field(rec, "native_export_formats");
            let exports_vrm = rec
                .get("exports_vrm_natively")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if exports_vrm && !fmts.is_disjoint(&self.direct_formats) {
                direct.insert(gid.clone());
            } else if !fmts.is_disjoint(&self.convertible_formats) {
                convert.insert(gid.clone());
            }
        }

        self.direct_ready_ids = direct;
        self.needs_conversion_ids = convert;

        let ordered: Vec<&Value> = self.generators.values().collect();
        let raw = serde_json::to_string(&ordered)?;
        let mut hasher = Sha256::new();
        hasher.update(raw.as_bytes());
        self.digest = format!("{:x}", hasher.finalize());
        Ok(())
    }

    pub fn register_generator(
        &mut self,
        record: &Value,
        persist: bool,
    ) -> Result<Value, AvatarError> {
        let Some(obj) = record.as_object() else {
            return Err(AvatarError::invalid_input(
                "generator record must be an object",
            ));
        };
        let gid = obj
            .get("generator_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| AvatarError::invalid_input("generator_id must be non-empty"))?
            .to_string();

        let fmts = string_set_field(record, "native_export_formats");
        let exports_vrm = obj
            .get("exports_vrm_natively")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let verdict = if exports_vrm && !fmts.is_disjoint(&self.direct_formats) {
            "direct_vrm_ready"
        } else if !fmts.is_disjoint(&self.convertible_formats) {
            "requires_glb_to_vrm_conversion"
        } else {
            "incompatible_static_only"
        };

        let mut stored = obj.clone();
        stored.insert("generator_id".to_string(), json!(gid));
        stored.insert("intake_verdict".to_string(), json!(verdict));
        let stored_val = Value::Object(stored);
        self.generators.insert(gid, stored_val.clone());
        self.rebuild_indexes()?;
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(stored_val)
    }

    /// O(1) fail-closed check before accepting a generator's native output directly.
    pub fn check_generator_direct_intake(&self, generator_id: &str) -> Result<Value, AvatarError> {
        let Some(rec) = self.generators.get(generator_id) else {
            return Err(AvatarError::gate_error(
                "unknown_generator",
                self.reason("unknown_generator"),
                json!({ "generator_id": generator_id }),
            ));
        };
        if self.direct_ready_ids.contains(generator_id) {
            return Ok(json!({
                "direct_intake_allowed": true,
                "generator_id": generator_id,
                "exports_vrm_natively": true,
                "intake_verdict": "direct_vrm_ready",
            }));
        }
        if self.needs_conversion_ids.contains(generator_id) {
            return Err(AvatarError::gate_error(
                "no_native_vrm_export",
                self.reason("no_native_vrm_export"),
                json!({
                    "generator_id": generator_id,
                    "native_export_formats": rec.get("native_export_formats").cloned().unwrap_or_else(|| json!([])),
                    "conversion_bridge": rec.get("conversion_bridge").and_then(Value::as_str).unwrap_or(""),
                }),
            ));
        }
        Err(AvatarError::gate_error(
            "unsupported_static_format",
            self.reason("unsupported_static_format"),
            json!({ "generator_id": generator_id }),
        ))
    }

    /// Validate a parsed glTF/VRM JSON manifest for `VRMC_vrm` / `VRM` extension + required humanoid bones.
    pub fn validate_gltf_vrm_manifest(&self, manifest: &Value) -> Result<Value, AvatarError> {
        let Some(obj) = manifest.as_object() else {
            return Err(AvatarError::invalid_glb(
                "glTF/VRM manifest must be a JSON object",
                json!({}),
            ));
        };
        let mut present_ext_keys: HashSet<String> = HashSet::new();
        if let Some(arr) = obj.get("extensionsUsed").and_then(Value::as_array) {
            for ext in arr {
                if let Some(s) = ext.as_str() {
                    present_ext_keys.insert(s.to_string());
                }
            }
        }
        let empty_ext = Map::new();
        let extensions_obj = obj
            .get("extensions")
            .and_then(Value::as_object)
            .unwrap_or(&empty_ext);
        for k in extensions_obj.keys() {
            present_ext_keys.insert(k.clone());
        }

        let matched_vrm: HashSet<String> = present_ext_keys
            .intersection(&self.vrm_extensions)
            .cloned()
            .collect();
        if matched_vrm.is_empty() {
            let mut present_sorted: Vec<String> = present_ext_keys.into_iter().collect();
            present_sorted.sort();
            return Err(AvatarError::gate_error(
                "missing_vrm_extension",
                self.reason("missing_vrm_extension"),
                json!({ "extensions_present": present_sorted }),
            ));
        }

        let vrm_version = if matched_vrm.contains("VRMC_vrm") {
            "vrm_1_0"
        } else {
            "vrm_0_x"
        };

        let present_bones: HashSet<String> = if vrm_version == "vrm_1_0" {
            extensions_obj
                .get("VRMC_vrm")
                .and_then(|v| v.get("humanoid"))
                .and_then(|h| h.get("humanBones"))
                .and_then(Value::as_object)
                .map(|m| m.keys().cloned().collect())
                .unwrap_or_default()
        } else {
            extensions_obj
                .get("VRM")
                .and_then(|v| v.get("humanoid"))
                .and_then(|h| h.get("humanBones"))
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(|b| b.get("bone").and_then(Value::as_str).map(str::to_string))
                        .collect()
                })
                .unwrap_or_default()
        };

        let mut missing_bones: Vec<String> = self
            .required_bones
            .difference(&present_bones)
            .cloned()
            .collect();
        missing_bones.sort();
        if !missing_bones.is_empty() {
            return Err(AvatarError::gate_error(
                "missing_humanoid_bones",
                self.reason("missing_humanoid_bones"),
                json!({
                    "vrm_version": vrm_version,
                    "missing_bones": missing_bones,
                }),
            ));
        }

        Ok(json!({
            "valid": true,
            "vrm_version": vrm_version,
            "bone_count": present_bones.len(),
        }))
    }

    /// Upgrade: Validate raw binary GLB/VRM bytes (magic `glTF`, v2 header, length bounds, JSON chunk,
    /// forbidden keys, and VRM extension + humanoid bones).
    pub fn validate_glb_vrm_bytes(
        &self,
        bytes: &[u8],
        config: &AvatarCatalogConfig,
    ) -> Result<Value, AvatarError> {
        config.validate()?;
        if bytes.is_empty() {
            return Err(AvatarError::invalid_glb(
                "GLB/VRM byte buffer is empty",
                json!({ "bytes": 0 }),
            ));
        }
        if (bytes.len() as u64) > config.max_import_bytes {
            return Err(AvatarError::asset_too_large(
                bytes.len() as u64,
                config.max_import_bytes,
            ));
        }
        // Allow standalone glTF JSON starting with '{' (after optional UTF-8 whitespace/BOM)
        let trimmed = bytes
            .strip_prefix(&[0xEF, 0xBB, 0xBF])
            .unwrap_or(bytes);
        if trimmed
            .iter()
            .find(|b| !b.is_ascii_whitespace())
            .copied()
            == Some(b'{')
        {
            if (trimmed.len() as u64) > config.max_glb_json_chunk_bytes {
                return Err(AvatarError::invalid_glb(
                    "glTF JSON manifest exceeds max_glb_json_chunk_bytes",
                    json!({ "bytes": trimmed.len(), "max": config.max_glb_json_chunk_bytes }),
                ));
            }
            let manifest: Value = serde_json::from_slice(trimmed)?;
            assert_no_forbidden_keys(&manifest, "gltf_manifest", config)?;
            let mut res = self.validate_gltf_vrm_manifest(&manifest)?;
            if let Some(m) = res.as_object_mut() {
                m.insert("container".to_string(), json!("gltf_json"));
                m.insert("bytes".to_string(), json!(bytes.len()));
            }
            return Ok(res);
        }

        // Binary glTF 2.0 container: 12-byte header + 8-byte first chunk header = min 20 bytes
        if bytes.len() < 20 {
            return Err(AvatarError::invalid_glb(
                "GLB/VRM container truncated (< 20 bytes)",
                json!({ "bytes": bytes.len() }),
            ));
        }
        let magic = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
        if magic != GLB_MAGIC {
            return Err(AvatarError::invalid_glb(
                format!("invalid GLB magic bytes: 0x{magic:08x} (expected 0x{GLB_MAGIC:08x} 'glTF')"),
                json!({ "magic_hex": format!("0x{magic:08x}") }),
            ));
        }
        let version = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
        if version != GLB_VERSION_2 {
            return Err(AvatarError::invalid_glb(
                format!("unsupported glTF binary version: {version} (expected 2)"),
                json!({ "version": version }),
            ));
        }
        let declared_len = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
        if declared_len > bytes.len() || declared_len < 20 {
            return Err(AvatarError::invalid_glb(
                format!(
                    "GLB declared length ({declared_len}) does not fit actual buffer ({})",
                    bytes.len()
                ),
                json!({ "declared_length": declared_len, "actual_bytes": bytes.len() }),
            ));
        }

        let chunk_len = u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]) as usize;
        let chunk_type = u32::from_le_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
        if chunk_type != GLB_CHUNK_JSON {
            return Err(AvatarError::invalid_glb(
                format!("first GLB chunk must be JSON (0x{GLB_CHUNK_JSON:08x}), got 0x{chunk_type:08x}"),
                json!({ "chunk_type_hex": format!("0x{chunk_type:08x}") }),
            ));
        }
        if (chunk_len as u64) > config.max_glb_json_chunk_bytes {
            return Err(AvatarError::invalid_glb(
                format!(
                    "GLB JSON chunk length ({chunk_len}) exceeds max_glb_json_chunk_bytes ({})",
                    config.max_glb_json_chunk_bytes
                ),
                json!({ "chunk_length": chunk_len, "max": config.max_glb_json_chunk_bytes }),
            ));
        }
        let chunk_end = 20usize.checked_add(chunk_len).ok_or_else(|| {
            AvatarError::invalid_glb("GLB JSON chunk length overflow", json!({}))
        })?;
        if chunk_end > declared_len || chunk_end > bytes.len() {
            return Err(AvatarError::invalid_glb(
                "GLB JSON chunk extends past container bounds",
                json!({ "chunk_end": chunk_end, "declared_length": declared_len }),
            ));
        }

        let json_slice = &bytes[20..chunk_end];
        let manifest: Value = serde_json::from_slice(json_slice).map_err(|e| {
            AvatarError::invalid_glb(
                format!("malformed GLB JSON chunk: {e}"),
                json!({ "chunk_length": chunk_len }),
            )
        })?;
        assert_no_forbidden_keys(&manifest, "glb_json_chunk", config)?;
        let mut res = self.validate_gltf_vrm_manifest(&manifest)?;
        if let Some(m) = res.as_object_mut() {
            m.insert("container".to_string(), json!("glb_v2"));
            m.insert("bytes".to_string(), json!(bytes.len()));
            m.insert("json_chunk_bytes".to_string(), json!(chunk_len));
        }
        Ok(res)
    }

    /// Validate a `.vrm`, `.glb`, or `.gltf` file on disk with path traversal & size bounds.
    pub fn validate_glb_vrm_file(
        &self,
        path: &Path,
        config: &AvatarCatalogConfig,
    ) -> Result<Value, AvatarError> {
        config.validate()?;
        if config.reject_parent_traversal {
            for comp in path.components() {
                if matches!(comp, Component::ParentDir) {
                    return Err(AvatarError::path_traversal(
                        &path.display().to_string(),
                        "parent directory traversal ('..') is forbidden",
                    ));
                }
            }
        }
        if !path.exists() || !path.is_file() {
            return Err(AvatarError::file_not_found(&path.display().to_string()));
        }
        let canonical = fs::canonicalize(path)?;
        if let Some(roots) = &config.allowed_import_roots {
            let inside = roots
                .iter()
                .filter_map(|r| fs::canonicalize(r).ok())
                .any(|cr| canonical.starts_with(&cr));
            if !inside {
                return Err(AvatarError::path_traversal(
                    &canonical.display().to_string(),
                    "path resolves outside configured allowed_import_roots",
                ));
            }
        }
        let meta = fs::metadata(&canonical)?;
        if meta.len() > config.max_import_bytes {
            return Err(AvatarError::asset_too_large(
                meta.len(),
                config.max_import_bytes,
            ));
        }
        let bytes = fs::read(&canonical)?;
        self.validate_glb_vrm_bytes(&bytes, config)
    }

    pub fn save(&self) -> Result<(), AvatarError> {
        let Some(store_path) = &self.store_path else {
            return Ok(());
        };
        if let Some(parent) = store_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let ordered: Vec<&Value> = self.generators.values().collect();
        let payload = json!({
            "schema_version": 1,
            "generators": ordered,
            "digest": self.digest,
        });
        let encoded = serde_json::to_string_pretty(&payload)?;
        let parent = store_path.parent().unwrap_or_else(|| Path::new("."));
        let pid = std::process::id();
        let ts = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let tmp_path = parent.join(format!(".vrm-gate-{pid}-{ts}.tmp"));
        let write_res = (|| -> std::io::Result<()> {
            let mut fh = OpenOptions::new()
                .create_new(true)
                .write(true)
                .open(&tmp_path)?;
            fh.write_all(encoded.as_bytes())?;
            fh.sync_all()?;
            fs::rename(&tmp_path, store_path)?;
            Ok(())
        })();
        if let Err(err) = write_res {
            let _ = fs::remove_file(&tmp_path);
            return Err(AvatarError::io(err));
        }
        Ok(())
    }

    pub fn load(&mut self) -> Result<(), AvatarError> {
        let Some(store_path) = &self.store_path else {
            return Ok(());
        };
        if !store_path.exists() {
            return Ok(());
        }
        let raw = fs::read_to_string(store_path)?;
        let parsed: Value = serde_json::from_str(&raw)?;
        let mut gens = BTreeMap::new();
        if let Some(arr) = parsed.get("generators").and_then(Value::as_array) {
            for r in arr {
                if let Some(gid) = r.get("generator_id").and_then(Value::as_str) {
                    gens.insert(gid.to_string(), r.clone());
                }
            }
        }
        self.generators = gens;
        self.rebuild_indexes()
    }
}
