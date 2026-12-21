//! C-ABI JSON-in / JSON-out FFI exports for `person_profile` (`cdylib`).

use crate::config::{AvailabilityPolicy, ProfileConfig};
use crate::error::ProfileError;
use crate::resolver::{
    export_portable, import_portable, resolve_cold_start_policy, resolve_profile,
    validate_actor_profile, LayerRef, ResolveOptions,
};
use crate::schedules::evaluate_availability;
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

fn to_c_string(val: &Value) -> *mut c_char {
    let text = serde_json::to_string(val).unwrap_or_else(|_| r#"{"ok":false,"error":"serialize"}"#.into());
    CString::new(text)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul_byte"}"#).unwrap())
        .into_raw()
}

fn err_json(err: &ProfileError) -> Value {
    json!({
        "ok": false,
        "code": err.code_string(),
        "error": err.to_string(),
        "retryable": err.is_retryable(),
        "fatal": err.is_fatal(),
        "remediation": err.remediation(),
    })
}

fn read_input(ptr: *const c_char) -> Result<String, ProfileError> {
    if ptr.is_null() {
        return Err(ProfileError::JsonError {
            message: "null input pointer".to_string(),
        });
    }
    let cstr = unsafe { CStr::from_ptr(ptr) };
    cstr.to_str()
        .map(str::to_string)
        .map_err(|e| ProfileError::JsonError {
            message: format!("invalid utf-8: {e}"),
        })
}

#[derive(Deserialize)]
struct EvalAvailabilityReq {
    #[serde(default)]
    schedules: Vec<Value>,
    now_dt: Option<String>,
    context: Option<Map<String, Value>>,
    #[serde(default = "default_open")]
    default_state: String,
    priority_order: Option<BTreeMap<String, i64>>,
    state_policies: Option<BTreeMap<String, AvailabilityPolicy>>,
}

fn default_open() -> String {
    "open".to_string()
}

#[no_mangle]
pub extern "C" fn person_profile_eval_availability_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, ProfileError> {
        let raw = read_input(input_json)?;
        let req: EvalAvailabilityReq = serde_json::from_str(&raw)?;
        let eval = evaluate_availability(
            &req.schedules,
            req.now_dt.as_deref(),
            req.context.as_ref(),
            &req.default_state,
            req.priority_order.as_ref(),
            req.state_policies.as_ref(),
        )?;
        Ok(json!({ "ok": true, "result": eval }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ResolveProfileReq {
    profile: Value,
    #[serde(default)]
    overlays: Vec<Value>,
    context: Option<Map<String, Value>>,
    store: Option<Value>,
    now_dt: Option<String>,
    #[serde(default)]
    starter_packs: Value,
    schema: Option<Value>,
    #[serde(default = "default_true")]
    include_default_base: bool,
    config: Option<ProfileConfig>,
}

fn default_true() -> bool {
    true
}

fn value_to_layer_ref(v: Value) -> LayerRef {
    match v {
        Value::String(s) => LayerRef::Id(s),
        other => LayerRef::Inline(other),
    }
}

#[no_mangle]
pub extern "C" fn person_profile_resolve_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, ProfileError> {
        let raw = read_input(input_json)?;
        let req: ResolveProfileReq = serde_json::from_str(&raw)?;
        let cfg = req.config.unwrap_or_default();
        let profile_ref = value_to_layer_ref(req.profile);
        let overlay_refs: Vec<LayerRef> = req.overlays.into_iter().map(value_to_layer_ref).collect();
        let out = resolve_profile(
            &profile_ref,
            &ResolveOptions {
                overlays: &overlay_refs,
                context: req.context.as_ref(),
                store: req.store.as_ref(),
                now_dt: req.now_dt.as_deref(),
                starter_packs: &req.starter_packs,
                schema: req.schema.as_ref(),
                include_default_base: req.include_default_base,
                config: &cfg,
            },
        )?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[no_mangle]
pub extern "C" fn person_profile_validate_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, ProfileError> {
        let raw = read_input(input_json)?;
        let val: Value = serde_json::from_str(&raw)?;
        let cfg = ProfileConfig::default();
        let out = validate_actor_profile(&val, &cfg);
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ColdStartReq {
    profile: Value,
    active_actor_count: i64,
}

#[no_mangle]
pub extern "C" fn person_profile_cold_start_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, ProfileError> {
        let raw = read_input(input_json)?;
        let req: ColdStartReq = serde_json::from_str(&raw)?;
        let out = resolve_cold_start_policy(&req.profile, req.active_actor_count)?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[derive(Deserialize)]
struct ExportReq {
    profile: Value,
    facets: Option<Vec<String>>,
    exported_at: Option<String>,
}

#[no_mangle]
pub extern "C" fn person_profile_export_portable_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, ProfileError> {
        let raw = read_input(input_json)?;
        let req: ExportReq = serde_json::from_str(&raw)?;
        let cfg = ProfileConfig::default();
        let out = export_portable(
            &req.profile,
            req.facets.as_deref(),
            req.exported_at.as_deref(),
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
struct ImportReq {
    bundle: Value,
    target_profile: Option<Value>,
    starter_packs: Option<Value>,
    #[serde(default = "default_merge")]
    mode: String,
    #[serde(default = "default_true")]
    verify_digest: bool,
}

fn default_merge() -> String {
    "merge".to_string()
}

#[no_mangle]
pub extern "C" fn person_profile_import_portable_json(input_json: *const c_char) -> *mut c_char {
    let res = (|| -> Result<Value, ProfileError> {
        let raw = read_input(input_json)?;
        let req: ImportReq = serde_json::from_str(&raw)?;
        let cfg = ProfileConfig::default();
        let out = import_portable(
            &req.bundle,
            req.target_profile.as_ref(),
            req.starter_packs.as_ref(),
            &req.mode,
            req.verify_digest,
            &cfg,
        )?;
        Ok(json!({ "ok": true, "result": out }))
    })();
    to_c_string(&match res {
        Ok(v) => v,
        Err(e) => err_json(&e),
    })
}

#[no_mangle]
pub extern "C" fn person_profile_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}
