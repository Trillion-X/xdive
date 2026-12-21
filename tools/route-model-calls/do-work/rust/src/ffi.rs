//! C-ABI JSON-in / JSON-out FFI surface for `model-router`.

use crate::action_ladder::{
    planner_ladder_hint, resolve_ladder, InterfaceAvailability, LadderConfig, ResolveOptions,
};
use crate::benchmark_registry::OnePassActBenchmarkRegistry;
use crate::catalog::{CatalogParserRegistry, VendorRegistry};
use crate::instant::{match_instant, plan_instant, InstantMatchContext};
use crate::licence_gate::{LicenceEvalRequest, VideoModelLicenceGate};
use crate::redact::{redact_pii, SecretVaultBoundary};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"nul_byte"}"#).unwrap())
        .into_raw()
}

fn ffi_catch<F: FnOnce() -> *mut c_char>(f: F) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(f))
        .unwrap_or_else(|_| to_c_string(r#"{"ok":false,"error":"internal_panic"}"#.to_string()))
}

fn ffi_catch_void<F: FnOnce()>(f: F) {
    let _ = catch_unwind(AssertUnwindSafe(f));
}

unsafe fn parse_c_json<T: for<'de> Deserialize<'de>>(ptr: *const c_char) -> Result<T, String> {
    if ptr.is_null() {
        return Err("null_input".to_string());
    }
    let raw = CStr::from_ptr(ptr)
        .to_str()
        .map_err(|_| "invalid_utf8".to_string())?;
    serde_json::from_str(raw).map_err(|e| format!("invalid_json: {e}"))
}

#[derive(Deserialize)]
struct ResolveLadderReq {
    task: String,
    #[serde(default)]
    domain: Option<String>,
    #[serde(default)]
    app: Option<String>,
    #[serde(default)]
    available_map: Option<BTreeMap<String, bool>>,
    #[serde(default)]
    available_list: Option<Vec<String>>,
    #[serde(default)]
    failed_rungs: Vec<String>,
    #[serde(default)]
    extra_rungs: Vec<Map<String, Value>>,
    #[serde(default)]
    config_path: Option<PathBuf>,
}

fn build_opts(req: &ResolveLadderReq) -> ResolveOptions {
    let available_interfaces = if let Some(map) = &req.available_map {
        Some(InterfaceAvailability::ExplicitMap(map.clone()))
    } else {
        req.available_list.as_ref().map(|list| {
            InterfaceAvailability::AllowSet(list.iter().cloned().collect::<BTreeSet<_>>())
        })
    };
    ResolveOptions {
        domain: req.domain.clone(),
        app: req.app.clone(),
        available_interfaces,
        failed_rungs: req.failed_rungs.clone(),
        extra_rungs: req.extra_rungs.clone(),
    }
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `model_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn model_router_resolve_ladder_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: ResolveLadderReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let cfg = match LadderConfig::load_default_or_path(req.config_path.as_deref()) {
            Ok(c) => c,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let opts = build_opts(&req);
        let res = resolve_ladder(&req.task, &opts, &cfg);
        to_c_string(json!({ "ok": true, "resolution": res }).to_string())
    })
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `model_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn model_router_planner_hint_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: ResolveLadderReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let cfg = match LadderConfig::load_default_or_path(req.config_path.as_deref()) {
            Ok(c) => c,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let opts = build_opts(&req);
        let hint = planner_ladder_hint(&req.task, &opts, &cfg);
        to_c_string(json!({ "ok": true, "hint": hint }).to_string())
    })
}

#[derive(Deserialize)]
struct ParseCatalogReq {
    vendor: String,
    body: Value,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `model_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn model_router_parse_catalog_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: ParseCatalogReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let reg = CatalogParserRegistry::default();
        match reg.parse(&req.vendor, &req.body) {
            Ok(models) => to_c_string(json!({ "ok": true, "models": models }).to_string()),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct RedactReq {
    text: String,
    #[serde(default)]
    extra: Vec<String>,
    #[serde(default)]
    provider_mode: bool,
    #[serde(default)]
    scrub_pii: bool,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `model_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn model_router_redact_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: RedactReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let mut vault = SecretVaultBoundary::new();
        if let Ok(vendors) = VendorRegistry::load_default_or_path(None) {
            vault.set_key_envs(vendors.key_env_table());
        }
        vault.load_from_env();
        let extra_refs: Vec<&str> = req.extra.iter().map(String::as_str).collect();
        let mut out = if req.provider_mode {
            vault.redact_provider_text(&req.text, &extra_refs)
        } else {
            vault.redact(&req.text, &extra_refs)
        };
        if req.scrub_pii {
            out = redact_pii(&out);
        }
        to_c_string(json!({ "ok": true, "redacted": out }).to_string())
    })
}

#[derive(Deserialize)]
struct InstantReq {
    text: String,
    #[serde(default)]
    last_scroll: Option<(f64, i32, i32)>,
    #[serde(default)]
    now_s: Option<f64>,
    #[serde(default)]
    platform: Option<String>,
    #[serde(default)]
    app: Option<String>,
    #[serde(default)]
    width: Option<i32>,
    #[serde(default)]
    height: Option<i32>,
    #[serde(default)]
    pointer: Option<(i32, i32)>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `model_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn model_router_match_instant_json(req_json: *const c_char) -> *mut c_char {
    ffi_catch(|| {
        let req: InstantReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let ctx = InstantMatchContext {
            last_scroll: req.last_scroll,
            now_s: req.now_s,
            platform: req.platform.as_deref(),
            app: req.app.as_deref(),
        };
        let matched = match match_instant(&req.text, &ctx) {
            Ok(m) => m,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let Some(intent) = matched else {
            return to_c_string(
                json!({ "ok": true, "matched": false, "intent": null, "commands": [] }).to_string(),
            );
        };
        let commands = match (req.width, req.height) {
            (Some(w), Some(h)) => match plan_instant(&intent, w, h, req.pointer) {
                Ok(cmds) => cmds,
                Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
            },
            _ => vec![],
        };
        to_c_string(
            json!({
                "ok": true,
                "matched": true,
                "intent": intent,
                "commands": commands,
            })
            .to_string(),
        )
    })
}

#[derive(Deserialize)]
struct CheckPromotionReq {
    candidate_id: String,
    #[serde(default)]
    policy_path: Option<PathBuf>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `model_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn model_router_check_act_promotion_json(
    req_json: *const c_char,
) -> *mut c_char {
    ffi_catch(|| {
        let req: CheckPromotionReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let reg = match OnePassActBenchmarkRegistry::new(None, req.policy_path.as_deref()) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        match reg.check_route_promotion(&req.candidate_id) {
            Ok(res) => to_c_string(json!({ "ok": true, "result": res }).to_string()),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

#[derive(Deserialize)]
struct EvalLicenceReq {
    #[serde(flatten)]
    eval: LicenceEvalRequest,
    #[serde(default)]
    catalogue_path: Option<PathBuf>,
}

/// # Safety
/// `req_json` must be a valid NUL-terminated UTF-8 C string. Caller frees result with `model_router_free_string`.
#[no_mangle]
pub unsafe extern "C" fn model_router_evaluate_licence_json(
    req_json: *const c_char,
) -> *mut c_char {
    ffi_catch(|| {
        let req: EvalLicenceReq = match parse_c_json(req_json) {
            Ok(r) => r,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        let gate = match VideoModelLicenceGate::new(req.catalogue_path.as_deref()) {
            Ok(g) => g,
            Err(e) => return to_c_string(json!({ "ok": false, "error": e }).to_string()),
        };
        match gate.evaluate_candidate(&req.eval) {
            Ok(res) => to_c_string(json!({ "ok": true, "result": res }).to_string()),
            Err(e) => to_c_string(json!({ "ok": false, "error": e }).to_string()),
        }
    })
}

/// # Safety
/// `ptr` must have been returned by one of `model_router_*_json` functions in this library.
#[no_mangle]
pub unsafe extern "C" fn model_router_free_string(ptr: *mut c_char) {
    ffi_catch_void(|| {
        if !ptr.is_null() {
            drop(CString::from_raw(ptr));
        }
    });
}

#[cfg(test)]
mod ffi_panic_tests {
    use super::*;

    #[test]
    fn ffi_catch_traps_panic_and_returns_structured_json() {
        let ptr = ffi_catch(|| panic!("boom"));
        let resp = unsafe { CStr::from_ptr(ptr).to_str().unwrap().to_string() };
        unsafe { model_router_free_string(ptr) };
        assert_eq!(resp, r#"{"ok":false,"error":"internal_panic"}"#);
    }
}
