//! C-ABI JSON-in / JSON-out FFI exports for `living_face_catalog` (`cdylib`).

use crate::catalog::{
    build_avatar_creation_recipe, choose_preset_avatar, import_avatar_asset, list_presets,
    select_driver, ChoosePresetOptions, CreationRecipeOptions, ImportAssetOptions,
};
use crate::config::AvatarCatalogConfig;
use crate::error::AvatarError;
use crate::vrm_gate::AvatarExportFormatGate;
use serde::Deserialize;
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::PathBuf;

fn to_c_string(val: &Value) -> *mut c_char {
    let text = serde_json::to_string(val)
        .unwrap_or_else(|_| r#"{"ok":false,"error":"serialize"}"#.into());
    CString::new(text)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul_byte"}"#).unwrap())
        .into_raw()
}

fn err_json(err: &AvatarError) -> Value {
    json!({
        "ok": false,
        "code": err.code_string(),
        "error": err.message,
        "details": err.details,
        "retryable": err.is_retryable(),
        "fatal": err.is_fatal(),
        "remediation": err.remediation(),
    })
}

fn read_input(ptr: *const c_char) -> Result<String, AvatarError> {
    if ptr.is_null() {
        return Err(AvatarError::invalid_input("null input pointer"));
    }
    let cstr = unsafe { CStr::from_ptr(ptr) };
    cstr.to_str()
        .map(str::to_string)
        .map_err(|e| AvatarError::invalid_input(format!("invalid utf-8: {e}")))
}

fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
struct SelectDriverReq {
    asset_kind: String,
    platform: String,
    ram_gb: f64,
    preferred_driver_id: Option<String>,
    #[serde(default = "default_true")]
    local_only: bool,
    catalog: Value,
    available_drivers: Option<Vec<String>>,
    config: Option<AvatarCatalogConfig>,
}

#[no_mangle]
pub extern "C" fn living_face_select_driver_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, AvatarError> {
        let raw = read_input(input_json)?;
        let req: SelectDriverReq = serde_json::from_str(&raw)?;
        let cfg = req.config.unwrap_or_default();
        let out = select_driver(
            &req.asset_kind,
            &req.platform,
            req.ram_gb,
            req.preferred_driver_id.as_deref(),
            req.local_only,
            &req.catalog,
            req.available_drivers.as_deref(),
            &cfg,
        )?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ListPresetsReq {
    asset_kind: Option<String>,
    styles_path: Option<String>,
    catalog: Value,
}

#[no_mangle]
pub extern "C" fn living_face_list_presets_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, AvatarError> {
        let raw = read_input(input_json)?;
        let req: ListPresetsReq = serde_json::from_str(&raw)?;
        let sp = req.styles_path.map(PathBuf::from);
        let out = list_presets(req.asset_kind.as_deref(), sp.as_deref(), &req.catalog)?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ChoosePresetReq {
    actor_id: String,
    preset_id: String,
    catalog: Value,
    actor_kind: Option<String>,
    label: Option<String>,
    preferred_driver_id: Option<String>,
    platform: Option<String>,
    ram_gb: Option<f64>,
    #[serde(default = "default_true")]
    local_only: bool,
    made_by: Option<String>,
    metadata: Option<Value>,
    styles_path: Option<String>,
    config: Option<AvatarCatalogConfig>,
}

#[no_mangle]
pub extern "C" fn living_face_choose_preset_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, AvatarError> {
        let raw = read_input(input_json)?;
        let req: ChoosePresetReq = serde_json::from_str(&raw)?;
        let cfg = req.config.unwrap_or_default();
        let sp = req.styles_path.map(PathBuf::from);
        let out = choose_preset_avatar(
            &req.actor_id,
            &req.preset_id,
            &req.catalog,
            &ChoosePresetOptions {
                actor_kind: req.actor_kind.as_deref(),
                label: req.label.as_deref(),
                preferred_driver_id: req.preferred_driver_id.as_deref(),
                platform: req.platform.as_deref(),
                ram_gb: req.ram_gb,
                local_only: req.local_only,
                made_by: req.made_by.as_deref(),
                metadata: req.metadata.as_ref(),
                styles_path: sp.as_deref(),
            },
            &cfg,
        )?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ImportAssetReq {
    actor_id: String,
    source_path_or_url: String,
    asset_kind: String,
    catalog: Value,
    label: Option<String>,
    actor_kind: Option<String>,
    preferred_driver_id: Option<String>,
    made_by: Option<String>,
    metadata: Option<Value>,
    platform: Option<String>,
    ram_gb: Option<f64>,
    #[serde(default = "default_true")]
    local_only: bool,
    config: Option<AvatarCatalogConfig>,
}

#[no_mangle]
pub extern "C" fn living_face_import_asset_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, AvatarError> {
        let raw = read_input(input_json)?;
        let req: ImportAssetReq = serde_json::from_str(&raw)?;
        let cfg = req.config.unwrap_or_default();
        let out = import_avatar_asset(
            &req.actor_id,
            &req.source_path_or_url,
            &req.asset_kind,
            &req.catalog,
            &ImportAssetOptions {
                label: req.label.as_deref(),
                actor_kind: req.actor_kind.as_deref(),
                preferred_driver_id: req.preferred_driver_id.as_deref(),
                made_by: req.made_by.as_deref(),
                metadata: req.metadata.as_ref(),
                platform: req.platform.as_deref(),
                ram_gb: req.ram_gb,
                local_only: req.local_only,
            },
            &cfg,
        )?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct BuildRecipeReq {
    actor_id: String,
    description: String,
    catalog: Value,
    style_ref: Option<String>,
    generator_id: Option<String>,
    #[serde(default = "default_auto")]
    driver_id: String,
    actor_kind: Option<String>,
    #[serde(default = "default_photo")]
    asset_kind: String,
    label: Option<String>,
    platform: Option<String>,
    ram_gb: Option<f64>,
    #[serde(default = "default_true")]
    local_only: bool,
    #[serde(default = "default_ratio")]
    aspect_ratio: String,
    #[serde(default = "default_framing")]
    framing: String,
    made_by: Option<String>,
    metadata: Option<Value>,
    config: Option<AvatarCatalogConfig>,
}

fn default_auto() -> String {
    "auto".to_string()
}
fn default_photo() -> String {
    "photo".to_string()
}
fn default_ratio() -> String {
    "1:1".to_string()
}
fn default_framing() -> String {
    "head-and-shoulders".to_string()
}

#[no_mangle]
pub extern "C" fn living_face_build_recipe_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, AvatarError> {
        let raw = read_input(input_json)?;
        let req: BuildRecipeReq = serde_json::from_str(&raw)?;
        let cfg = req.config.unwrap_or_default();
        let out = build_avatar_creation_recipe(
            &req.actor_id,
            &req.description,
            &req.catalog,
            &CreationRecipeOptions {
                style_ref: req.style_ref.as_deref(),
                generator_id: req.generator_id.as_deref(),
                driver_id: &req.driver_id,
                actor_kind: req.actor_kind.as_deref(),
                asset_kind: &req.asset_kind,
                label: req.label.as_deref(),
                platform: req.platform.as_deref(),
                ram_gb: req.ram_gb,
                local_only: req.local_only,
                aspect_ratio: &req.aspect_ratio,
                framing: &req.framing,
                made_by: req.made_by.as_deref(),
                metadata: req.metadata.as_ref(),
            },
            &cfg,
        )?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct CheckGeneratorReq {
    policy: Value,
    generator_id: String,
}

#[no_mangle]
pub extern "C" fn living_face_check_generator_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, AvatarError> {
        let raw = read_input(input_json)?;
        let req: CheckGeneratorReq = serde_json::from_str(&raw)?;
        let gate = AvatarExportFormatGate::from_policy(req.policy, None)?;
        let out = gate.check_generator_direct_intake(&req.generator_id)?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ValidateVrmManifestReq {
    policy: Value,
    manifest: Value,
}

#[no_mangle]
pub extern "C" fn living_face_validate_vrm_manifest_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, AvatarError> {
        let raw = read_input(input_json)?;
        let req: ValidateVrmManifestReq = serde_json::from_str(&raw)?;
        let gate = AvatarExportFormatGate::from_policy(req.policy, None)?;
        let out = gate.validate_gltf_vrm_manifest(&req.manifest)?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ValidateGlbFileReq {
    policy: Value,
    file_path: String,
    config: Option<AvatarCatalogConfig>,
}

#[no_mangle]
pub extern "C" fn living_face_validate_glb_file_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, AvatarError> {
        let raw = read_input(input_json)?;
        let req: ValidateGlbFileReq = serde_json::from_str(&raw)?;
        let cfg = req.config.unwrap_or_default();
        let gate = AvatarExportFormatGate::from_policy(req.policy, None)?;
        let out = gate.validate_glb_vrm_file(&PathBuf::from(req.file_path), &cfg)?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[no_mangle]
pub extern "C" fn living_face_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}
