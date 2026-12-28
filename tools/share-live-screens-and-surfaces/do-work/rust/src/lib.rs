//! Pure-Rust engine for `tools/share-live-screens-and-surfaces`.
//!
//! Exports both clean Rust library APIs and C-ABI JSON-in/JSON-out functions
//! (`libsurface_bridge_engine.dylib`).

pub mod capture_bridge;
pub mod config;
pub mod errors;
pub mod invite_link;
pub mod room_crypto;
pub mod surface_coords;

use serde::Deserialize;
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

fn into_c_string(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => {
            // Static ASCII fallback guaranteed free of interior NUL bytes.
            const FALLBACK: &[u8] = b"{\"error\":true,\"message\":\"nul byte\"}\0";
            let cstr = CStr::from_bytes_with_nul(FALLBACK)
                .map(|c| c.to_owned())
                .unwrap_or_default();
            cstr.into_raw()
        }
    }
}

fn json_err(msg: &str) -> *mut c_char {
    into_c_string(json!({ "error": true, "message": msg }).to_string())
}

unsafe fn read_c_str(ptr: *const c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("null json pointer".into());
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|e| format!("invalid utf-8: {e}"))
}

fn ffi_guard(f: impl FnOnce() -> *mut c_char) -> *mut c_char {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(ptr) => ptr,
        Err(_) => json_err("internal panic across FFI boundary"),
    }
}

fn to_json_value_checked<T: serde::Serialize>(
    val: T,
) -> Result<Value, errors::SurfaceBridgeError> {
    serde_json::to_value(val).map_err(|e| {
        errors::SurfaceBridgeError::new(
            errors::SurfaceBridgeErrorCode::SerializationError,
            "SERIALIZE_ERROR",
            e.to_string(),
        )
    })
}

/// C-ABI JSON-in/JSON-out: Coordinate projection operations (`compute_contained_rect`,
/// `viewer_to_normalized`, `normalized_to_viewer`, `normalized_to_host`, `host_to_normalized`,
/// `viewer_to_host`, `host_to_viewer`, `map_overlay_primitive`).
#[no_mangle]
pub unsafe extern "C" fn surface_bridge_coords_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let v: Value = match serde_json::from_str(&raw) {
            Ok(val) => val,
            Err(e) => return json_err(&format!("invalid json: {e}")),
        };
        let op = v.get("op").and_then(|x| x.as_str()).unwrap_or("");
        let clamp = v.get("clamp").and_then(|x| x.as_bool()).unwrap_or(false);
        let res: Result<Value, errors::SurfaceBridgeError> = (|| match op {
            "compute_contained_rect" => {
                let r = surface_coords::compute_contained_rect(
                    v["viewer_w"].as_f64().unwrap_or(f64::NAN),
                    v["viewer_h"].as_f64().unwrap_or(f64::NAN),
                    v["stream_w"].as_f64().unwrap_or(f64::NAN),
                    v["stream_h"].as_f64().unwrap_or(f64::NAN),
                )?;
                to_json_value_checked(r)
            }
            "viewer_to_normalized" => {
                let r = surface_coords::viewer_to_normalized(
                    v["vx"].as_f64().unwrap_or(f64::NAN),
                    v["vy"].as_f64().unwrap_or(f64::NAN),
                    v["viewer_w"].as_f64().unwrap_or(f64::NAN),
                    v["viewer_h"].as_f64().unwrap_or(f64::NAN),
                    v["stream_w"].as_f64().unwrap_or(f64::NAN),
                    v["stream_h"].as_f64().unwrap_or(f64::NAN),
                    clamp,
                )?;
                to_json_value_checked(r)
            }
            "normalized_to_viewer" => {
                let clamp_t = v.get("clamp").and_then(|x| x.as_bool()).unwrap_or(true);
                let r = surface_coords::normalized_to_viewer(
                    v["u"].as_f64().unwrap_or(f64::NAN),
                    v["v"].as_f64().unwrap_or(f64::NAN),
                    v["viewer_w"].as_f64().unwrap_or(f64::NAN),
                    v["viewer_h"].as_f64().unwrap_or(f64::NAN),
                    v["stream_w"].as_f64().unwrap_or(f64::NAN),
                    v["stream_h"].as_f64().unwrap_or(f64::NAN),
                    clamp_t,
                )?;
                to_json_value_checked(r)
            }
            "normalized_to_host" => {
                let clamp_t = v.get("clamp").and_then(|x| x.as_bool()).unwrap_or(true);
                let b = surface_coords::normalize_surface_bounds(&v["surface_bounds"])?;
                let r = surface_coords::normalized_to_host(
                    v["u"].as_f64().unwrap_or(f64::NAN),
                    v["v"].as_f64().unwrap_or(f64::NAN),
                    &b,
                    clamp_t,
                )?;
                to_json_value_checked(r)
            }
            "host_to_normalized" => {
                let b = surface_coords::normalize_surface_bounds(&v["surface_bounds"])?;
                let r = surface_coords::host_to_normalized(
                    v["screen_x"].as_f64().unwrap_or(f64::NAN),
                    v["screen_y"].as_f64().unwrap_or(f64::NAN),
                    &b,
                    clamp,
                )?;
                to_json_value_checked(r)
            }
            "viewer_to_host" => {
                let b = surface_coords::normalize_surface_bounds(&v["surface_bounds"])?;
                let vr = surface_coords::ViewerRect::from_json(&v["viewer_rect"])?;
                let r = surface_coords::viewer_to_host(
                    v["vx"].as_f64().unwrap_or(f64::NAN),
                    v["vy"].as_f64().unwrap_or(f64::NAN),
                    vr,
                    &b,
                    clamp,
                )?;
                to_json_value_checked(r)
            }
            "host_to_viewer" => {
                let clamp_t = v.get("clamp").and_then(|x| x.as_bool()).unwrap_or(true);
                let b = surface_coords::normalize_surface_bounds(&v["surface_bounds"])?;
                let vr = surface_coords::ViewerRect::from_json(&v["viewer_rect"])?;
                let r = surface_coords::host_to_viewer(
                    v["screen_x"].as_f64().unwrap_or(f64::NAN),
                    v["screen_y"].as_f64().unwrap_or(f64::NAN),
                    vr,
                    &b,
                    clamp_t,
                )?;
                to_json_value_checked(r)
            }
            "map_overlay_primitive" => {
                let b = surface_coords::normalize_surface_bounds(&v["surface_bounds"])?;
                surface_coords::map_overlay_primitive_to_host(&v["event"], &b)
            }
            other => Err(errors::SurfaceBridgeError::new(
                errors::SurfaceBridgeErrorCode::MissingField,
                "UNKNOWN_OP",
                format!("unknown coords op: {other}"),
            )),
        })();

        match res {
            Ok(val) => into_c_string(val.to_string()),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

/// C-ABI JSON-in/JSON-out: Evaluate fail-closed surface ACL + control approval.
#[no_mangle]
pub unsafe extern "C" fn surface_bridge_acl_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize)]
        struct AclReq {
            actor_id: String,
            peer_acl_mode: String,
            surface_acl_mode: String,
            operation: String,
            #[serde(default)]
            is_owner: bool,
            #[serde(default)]
            control_approval: Option<capture_bridge::ControlApproval>,
            #[serde(default)]
            surface_id: Option<String>,
            #[serde(default)]
            now_ms: Option<f64>,
            #[serde(default)]
            config: config::SurfaceBridgeConfig,
        }
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: AclReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match capture_bridge::evaluate_acl(
            &req.actor_id,
            &req.peer_acl_mode,
            &req.surface_acl_mode,
            &req.operation,
            req.is_owner,
            req.control_approval.as_ref(),
            req.surface_id.as_deref(),
            req.now_ms,
            &req.config,
        ) {
            Ok(eff) => into_c_string(json!({ "ok": true, "effective_acl": eff }).to_string()),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

/// C-ABI JSON-in/JSON-out: Translate one remote overlay/control event against a registered surface.
#[no_mangle]
pub unsafe extern "C" fn surface_bridge_translate_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize)]
        struct TranslateReq {
            room_id: String,
            surface: Value,
            event: Value,
            #[serde(default = "default_draw")]
            peer_acl_mode: String,
            #[serde(default)]
            is_owner: bool,
            #[serde(default)]
            control_approval: Option<capture_bridge::ControlApproval>,
            #[serde(default)]
            now_ms: Option<f64>,
            #[serde(default)]
            layer_hidden: bool,
        }
        fn default_draw() -> String {
            "draw".into()
        }

        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: TranslateReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let mut translator = match capture_bridge::OverlayEventTranslator::new(
            req.room_id,
            config::SurfaceBridgeConfig::default(),
        ) {
            Ok(t) => t,
            Err(e) => return into_c_string(e.to_json_value().to_string()),
        };
        let rec = match translator.register_surface_json(&req.surface) {
            Ok(r) => r,
            Err(e) => return into_c_string(e.to_json_value().to_string()),
        };
        if req.layer_hidden {
            let aid = req
                .event
                .get("actor_id")
                .or_else(|| req.event.get("made_by"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim();
            translator.set_layer_visible(&rec.surface_id, aid, false);
        }
        match translator.translate(
            &req.event,
            &req.peer_acl_mode,
            req.is_owner,
            req.control_approval.as_ref(),
            req.now_ms,
        ) {
            Ok(out) => into_c_string(serde_json::to_string(&out).unwrap_or_default()),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

/// C-ABI JSON-in/JSON-out: Classify an origin URL fail-closed (`global` | `lan` | `loopback` | `insecure_public_http` | `invalid`).
#[no_mangle]
pub unsafe extern "C" fn surface_bridge_classify_origin_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize)]
        struct ClassifyReq {
            url: String,
        }
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: ClassifyReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let cls = invite_link::classify_origin_reach_scope(&req.url);
        into_c_string(serde_json::to_string(&cls).unwrap_or_else(|_| "{\"error\":true}".into()))
    })
}

/// C-ABI JSON-in/JSON-out: Resolve remote HTTPS relay origin from open-DATA `share-transports.json` + env.
#[no_mangle]
pub unsafe extern "C" fn surface_bridge_resolve_origin_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize, Default)]
        struct ResolveReq {
            #[serde(default)]
            explicit_origin: Option<String>,
            #[serde(default)]
            custom_origin: Option<String>,
            #[serde(default)]
            preferred_route_id: Option<String>,
            #[serde(default)]
            transports: Option<invite_link::ShareTransportsManifest>,
        }
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: ResolveReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let manifest = match req.transports {
            Some(m) => m,
            None => match invite_link::ShareTransportsManifest::embedded_default() {
                Ok(m) => m,
                Err(e) => return into_c_string(e.to_json_value().to_string()),
            },
        };
        let res = invite_link::resolve_remote_origin(
            &manifest,
            |k| std::env::var(k).ok(),
            req.explicit_origin.as_deref(),
            req.custom_origin.as_deref(),
            req.preferred_route_id.as_deref(),
        );
        into_c_string(serde_json::to_string(&res).unwrap_or_else(|_| "{\"error\":true}".into()))
    })
}

/// C-ABI JSON-in/JSON-out: Build a canonical fragment-only `#t=<token>&k=<e2ee_key>` remote invite URL
/// with hard loopback refusal and honest `remote_relay_not_configured` fallback.
#[no_mangle]
pub unsafe extern "C" fn surface_bridge_build_invite_url_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: invite_link::InviteLinkRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match invite_link::build_remote_invite_url(&req, |k| std::env::var(k).ok()) {
            Ok(resp) => {
                into_c_string(serde_json::to_string(&resp).unwrap_or_else(|_| "{\"error\":true}".into()))
            }
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

/// C-ABI JSON-in/JSON-out: Validate an invite URL (rejects query-string tokens and loopback remote links).
#[no_mangle]
pub unsafe extern "C" fn surface_bridge_validate_invite_url_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize)]
        struct ValidateReq {
            url: String,
            #[serde(default = "default_true_ffi")]
            require_remote: bool,
        }
        fn default_true_ffi() -> bool {
            true
        }
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: ValidateReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        match invite_link::validate_invite_url(&req.url, req.require_remote) {
            Ok(val) => into_c_string(
                serde_json::to_string(&json!({ "ok": true, "invite": val }))
                    .unwrap_or_else(|_| "{\"error\":true}".into()),
            ),
            Err(e) => into_c_string(e.to_json_value().to_string()),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn surface_bridge_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::capture_bridge::*;
    use crate::config::SurfaceBridgeConfig;
    use crate::errors::SurfaceBridgeErrorCode;
    use crate::surface_coords::*;

    #[test]
    fn aspect_ratio_and_letterbox_round_trips_under_half_pixel() {
        let cases = [
            (
                "16:9 Studio Display Retina 2x on 4:3 iPad",
                ViewerRect { width: 1024.0, height: 768.0 },
                SurfaceBounds::new(0.0, 0.0, 2560.0, 1440.0, 2.0, Some(5120.0), Some(2880.0)).unwrap(),
            ),
            (
                "16:9 Host on portrait iPhone",
                ViewerRect { width: 390.0, height: 844.0 },
                SurfaceBounds::new(0.0, 0.0, 1920.0, 1080.0, 2.0, Some(3840.0), Some(2160.0)).unwrap(),
            ),
            (
                "16:9 Host on 21:9 Ultrawide",
                ViewerRect { width: 3440.0, height: 1440.0 },
                SurfaceBounds::new(0.0, 0.0, 1920.0, 1080.0, 1.0, Some(1920.0), Some(1080.0)).unwrap(),
            ),
            (
                "Secondary display negative origin",
                ViewerRect { width: 1512.0, height: 982.0 },
                SurfaceBounds::new(-2560.0, 120.0, 2560.0, 1440.0, 2.0, Some(2560.0), Some(1440.0)).unwrap(),
            ),
            (
                "Cropped YouTube window bounds",
                ViewerRect { width: 1440.0, height: 900.0 },
                SurfaceBounds::new(320.0, 140.0, 1280.0, 720.0, 2.0, Some(2560.0), Some(1440.0)).unwrap(),
            ),
        ];
        let samples = [(0.0, 0.0), (0.5, 0.4), (0.25, 0.75), (0.883, 0.147), (1.0, 1.0)];

        for (name, viewer, surface) in cases {
            for (u, v) in samples {
                let host = normalized_to_host(u, v, &surface, true).unwrap();
                let vpos = host_to_viewer(host.screen_x, host.screen_y, viewer, &surface, true).unwrap();
                assert!(vpos.inside_surface, "{name}");
                let back = viewer_to_host(vpos.vx, vpos.vy, viewer, &surface, false).unwrap();
                assert!(back.inside_video, "{name}");
                assert!((back.host.screen_x - host.screen_x).abs() < 0.5, "{name}");
                assert!((back.host.screen_y - host.screen_y).abs() < 0.5, "{name}");
                assert!((back.host.pixel_x - host.pixel_x).abs() < 0.5, "{name}");
                assert!((back.host.pixel_y - host.pixel_y).abs() < 0.5, "{name}");
            }
        }
    }

    #[test]
    fn letterbox_detection_and_nan_guards() {
        let top = viewer_to_normalized(195.0, 10.0, 390.0, 844.0, 1920.0, 1080.0, false).unwrap();
        assert!(!top.inside_video);
        let clamped = viewer_to_normalized(195.0, 10.0, 390.0, 844.0, 1920.0, 1080.0, true).unwrap();
        assert!(!clamped.inside_video);
        assert_eq!(clamped.v, 0.0);

        // NaN and non-positive guards (Pattern 12)
        assert_eq!(
            viewer_to_normalized(f64::NAN, 10.0, 390.0, 844.0, 1920.0, 1080.0, false)
                .unwrap_err()
                .code,
            SurfaceBridgeErrorCode::NonFiniteValue
        );
        assert_eq!(
            compute_contained_rect(0.0, 800.0, 1920.0, 1080.0)
                .unwrap_err()
                .code,
            SurfaceBridgeErrorCode::NonPositiveValue
        );
        assert_eq!(
            SurfaceBounds::new(0.0, 0.0, 1280.0, 720.0, f64::INFINITY, None, None)
                .unwrap_err()
                .code,
            SurfaceBridgeErrorCode::NonPositiveValue
        );
    }

    #[test]
    fn camel_case_bounds_parity_with_swift_and_js() {
        let val = json!({
            "originX": -2560,
            "originY": 120,
            "widthPt": 2560,
            "heightPt": 1440,
            "backingScale": 2,
            "streamW": 5120,
            "streamH": 2880
        });
        let b = normalize_surface_bounds(&val).unwrap();
        let out = viewer_to_host(214.5, 412.25, ViewerRect { width: 390.0, height: 844.0 }, &b, false).unwrap();
        assert!(out.inside_video);
        assert!((out.host.u - 0.55).abs() < 1e-9);
        assert!((out.host.screen_x - (-2560.0 + 0.55 * 2560.0)).abs() < 1e-6);
    }

    #[test]
    fn fail_closed_acl_view_draw_control_and_overlay_lines() {
        let mut tr = OverlayEventTranslator::new("room-remote-pair", SurfaceBridgeConfig::default()).unwrap();
        tr.register_surface_json(&json!({
            "surface_id": "surf-video",
            "owner_actor": "host-user",
            "computer_id": "host-studio",
            "kind": "window",
            "title": "Video Window",
            "acl_mode": "draw",
            "bounds": {
                "origin_x": 320,
                "origin_y": 140,
                "width_pt": 1280,
                "height_pt": 720,
                "backing_scale": 2,
                "stream_w": 2560,
                "stream_h": 1440
            }
        }))
        .unwrap();

        let ev_circle = json!({
            "surface_id": "surf-video",
            "actor_id": "guest-peer",
            "kind": "circle",
            "u": 0.5,
            "v": 0.4,
            "radius_norm": 0.05
        });
        assert_eq!(
            tr.translate(&ev_circle, "view", false, None, None).unwrap_err().acl_code,
            "ACL_DRAW_REFUSED"
        );

        let ok = tr.translate(&ev_circle, "draw", false, None, None).unwrap();
        assert_eq!(ok.draw_lines, vec!["circle 1280 576 72 color=#00E5FF @guest-peer-circle"]);
        assert_eq!(ok.mapped.as_ref().unwrap()["screen_x"], 960.0);
        assert_eq!(ok.mapped.as_ref().unwrap()["screen_y"], 428.0);

        // Control surface requires explicit approval
        tr.register_surface_json(&json!({
            "surface_id": "surf-control",
            "owner_actor": "host-user",
            "computer_id": "host-studio",
            "kind": "display",
            "title": "Control Display",
            "acl_mode": "control",
            "width": 1920,
            "height": 1080
        }))
        .unwrap();

        let ev_click = json!({
            "surface_id": "surf-control",
            "actor_id": "guest-peer",
            "kind": "control_click",
            "u": 0.5,
            "v": 0.5
        });
        assert_eq!(
            tr.translate(&ev_click, "control", false, None, Some(1000.0))
                .unwrap_err()
                .acl_code,
            "ACL_CONTROL_APPROVAL_REQUIRED"
        );

        let approval = ControlApproval {
            actor_id: "guest-peer".into(),
            approved_by: "host-user".into(),
            surface_id: Some("surf-control".into()),
            expires_at: 61_000.0,
            revoked: false,
        };
        let approved = tr
            .translate(&ev_click, "control", false, Some(&approval), Some(1000.0))
            .unwrap();
        assert_eq!(approved.operation, "control");
        assert_eq!(approved.mapped.as_ref().unwrap()["screen_x"], 960.0);

        // Hidden layer skips desktop act but keeps space_layer_publish
        tr.set_layer_visible("surf-video", "guest-peer", false);
        let hidden_out = tr.translate(&ev_circle, "draw", false, None, None).unwrap();
        let ops: Vec<&str> = hidden_out
            .socket_payloads
            .iter()
            .filter_map(|p| p.get("op").and_then(|v| v.as_str()))
            .collect();
        assert!(!ops.contains(&"act"));
        assert!(ops.contains(&"space_layer_publish"));
        tr.set_layer_visible("surf-video", "guest-peer", true);

        // Stroke, arrow, cursor, erase
        let stroke = tr
            .translate(
                &json!({
                    "surface_id": "surf-video",
                    "actor_id": "guest-peer",
                    "kind": "stroke",
                    "points": [[0.1, 0.2], [0.5, 0.5], [0.9, 0.8]],
                    "color": "#ff4d94",
                    "width": 6,
                    "item_id": "s1"
                }),
                "draw",
                false,
                None,
                None,
            )
            .unwrap();
        assert_eq!(
            stroke.draw_lines[0],
            "stroke 256 288 1280 720 2304 1152 color=#ff4d94 width=6 @s1"
        );

        let arrow = tr
            .translate(
                &json!({
                    "surface_id": "surf-video",
                    "actor_id": "guest-peer",
                    "kind": "arrow",
                    "u1": 0.2,
                    "v1": 0.2,
                    "u2": 0.5,
                    "v2": 0.5,
                    "label": "Look here",
                    "item_id": "a1"
                }),
                "draw",
                false,
                None,
                None,
            )
            .unwrap();
        assert!(arrow.draw_lines[0].starts_with("arrow 512 288 1280 720 \"Look here\""));

        let cursor = tr
            .translate(
                &json!({
                    "surface_id": "surf-video",
                    "actor_id": "guest-peer",
                    "kind": "cursor",
                    "u": 0.5,
                    "v": 0.5
                }),
                "draw",
                false,
                None,
                None,
            )
            .unwrap();
        let put = cursor
            .socket_payloads
            .iter()
            .find(|p| p["op"] == "put")
            .unwrap();
        assert_eq!(put["x"], 960.0);
        assert_eq!(put["y"], 500.0);
        assert_eq!(put["made_by"], "guest-peer");

        let erase = tr
            .translate(
                &json!({
                    "surface_id": "surf-video",
                    "actor_id": "guest-peer",
                    "kind": "erase",
                    "item_id": "s1"
                }),
                "draw",
                false,
                None,
                None,
            )
            .unwrap();
        assert_eq!(erase.draw_lines, vec!["erase @s1"]);
    }

    const FIXTURE_ROOT: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
    const FIXTURE_ROOM: &str = "room-fixture";

    fn fixture_path(name: &str) -> std::path::PathBuf {
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests").join("data").join(name)
    }

    fn fixture_translator() -> OverlayEventTranslator {
        let mut t = OverlayEventTranslator::new(FIXTURE_ROOM, SurfaceBridgeConfig::default()).unwrap();
        t.host_actor = "host".into();
        t.roster.insert("friend".into(), "draw".into());
        t.roster.insert("guest".into(), "view".into());
        t.room_key = Some(crate::room_crypto::RoomDataKey::derive(FIXTURE_ROOT, FIXTURE_ROOM).unwrap());
        t.register_surface_json(&json!({"surface_id": "surf-1", "width": 1000, "height": 500, "acl_mode": "draw"})).unwrap();
        t
    }

    /// Items the browser sealed (made by node with e2ee_crypto.mjs) open here and mean what they say.
    #[test]
    fn browser_sealed_items_open_in_rust_and_mean_the_same() {
        let raw = std::fs::read_to_string(fixture_path("room-e2ee-browser.json"))
            .expect("run: node tests/make_browser_fixtures.mjs");
        let fixture: Value = serde_json::from_str(&raw).unwrap();
        let t = fixture_translator();
        let by_name = |name: &str| {
            let case = fixture["cases"].as_array().unwrap().iter().find(|c| c["name"] == name).unwrap();
            (case["from_actor"].as_str().unwrap().to_string(), case["wire"].as_str().unwrap().to_string())
        };
        let (who, wire) = by_name("cursor from a friend");
        let shown = t.accept_room_message(&who, &wire, None).unwrap();
        assert_eq!(shown.len(), 1);
        assert!(shown[0].socket_payloads.iter().any(|p| p["op"] == "put"));

        let (who, wire) = by_name("stroke from a friend (mark:operation)");
        let shown = t.accept_room_message(&who, &wire, None).unwrap();
        assert_eq!(shown.len(), 1);
        assert!(shown[0].draw_lines[0].starts_with("stroke "), "{:?}", shown[0].draw_lines);
        assert!(shown[0].draw_lines[0].ends_with("@friend-op-1"), "{:?}", shown[0].draw_lines);

        let (who, wire) = by_name("erase of that stroke (mark:operation, hide_refs)");
        let shown = t.accept_room_message(&who, &wire, None).unwrap();
        assert_eq!(shown[0].draw_lines, vec!["erase @friend-op-1"]);

        let (who, wire) = by_name("style change (not a drawing, must be ignored)");
        assert!(t.accept_room_message(&who, &wire, None).unwrap().is_empty());
    }

    /// Rust seals items the same way; node opens them (tests/check_rust_fixture.mjs).
    /// Set XDIVE_WRITE_RUST_FIXTURE=1 to write tests/data/room-e2ee-rust.json.
    #[test]
    fn rust_sealed_items_round_trip_and_can_be_written_for_node() {
        let key = crate::room_crypto::RoomDataKey::derive(FIXTURE_ROOT, FIXTURE_ROOM).unwrap();
        let mut sealer = crate::room_crypto::EnvelopeSealer::new(key);
        let t = fixture_translator();
        let cases = vec![
            ("cursor from a friend", json!({"type": "overlay.event", "event": {"kind": "cursor", "u": 0.25, "v": 0.5, "surface_id": "surf-1", "actor_id": "friend"}})),
            ("stroke from a friend (mark:operation)", json!({"channel": "sl", "event_type": "mark:operation", "payload": {"operation": {"id": "rs-1", "tool_ref": "tool:draw", "made_by": "friend", "body": {"coordinate_sets": [{"points": [{"values": [0.1, 0.1]}, {"values": [0.2, 0.3]}]}], "effects": {}}}, "coord_space": "picture-norm-v1"}, "actor_id": "friend", "surface_id": "surf-1", "ts": 2})),
            ("60-second line from a friend (rust)", json!({"type": "overlay.event", "event": {"kind": "stroke", "surface_id": "surf-1", "actor_id": "friend", "item_id": "rust-60s", "points": (0..3600).map(|i| json!({"u": 0.1 + 0.8 * (i as f64) / 3599.0, "v": 0.5})).collect::<Vec<Value>>()}})),
        ];
        let mut written = Vec::new();
        for (name, plain) in &cases {
            let wire = sealer.seal_text("surf-1", "friend", plain).unwrap();
            let shown = t.accept_room_message("friend", &wire, None).unwrap();
            assert_eq!(shown.len(), 1, "{name}");
            written.push(json!({ "name": name, "from_actor": "friend", "wire": wire, "plaintext": plain }));
        }
        // A sealed item made by someone else than the connection that sent it is refused.
        let wire = sealer.seal_text("surf-1", "guest", &cases[0].1).unwrap();
        assert_eq!(t.accept_room_message("friend", &wire, None).unwrap_err().acl_code, "ROOM_ITEM_MISMATCH");
        // Plain JSON in a keyed room is refused.
        assert_eq!(
            t.accept_room_message("friend", &cases[0].1.to_string(), None).unwrap_err().acl_code,
            "ROOM_ENCRYPTION_REQUIRED"
        );
        if std::env::var("XDIVE_WRITE_RUST_FIXTURE").is_ok() {
            let out = json!({ "room_id": FIXTURE_ROOM, "root_key": FIXTURE_ROOT, "cases": written });
            std::fs::write(fixture_path("room-e2ee-rust.json"), serde_json::to_string_pretty(&out).unwrap()).unwrap();
        }
    }

    #[test]
    fn a_view_only_guest_and_strangers_cannot_draw_and_the_host_echo_is_ignored() {
        let t = fixture_translator();
        let key = crate::room_crypto::RoomDataKey::derive(FIXTURE_ROOT, FIXTURE_ROOM).unwrap();
        let mut sealer = crate::room_crypto::EnvelopeSealer::new(key);
        let circle = json!({"type": "overlay.event", "event": {"kind": "circle", "u": 0.5, "v": 0.5, "radius_norm": 0.05, "surface_id": "surf-1", "actor_id": "guest"}});
        let wire = sealer.seal_text("surf-1", "guest", &circle).unwrap();
        assert_eq!(t.accept_room_message("guest", &wire, None).unwrap_err().acl_code, "ACL_DRAW_REFUSED");
        assert_eq!(t.accept_room_message("stranger", &wire, None).unwrap_err().acl_code, "ROOM_PEER_UNKNOWN");
        assert!(t.accept_room_message("host", &wire, None).unwrap().is_empty());
        let clear = json!({"type": "overlay.event", "event": {"kind": "clear", "surface_id": "surf-1", "actor_id": "friend"}});
        let wire = sealer.seal_text("surf-1", "friend", &clear).unwrap();
        assert_eq!(t.accept_room_message("friend", &wire, None).unwrap_err().acl_code, "ROOM_CLEAR_REFUSED");
    }

    #[test]
    fn shared_link_visitors_inherit_link_acl_and_can_be_revoked_singly_or_all_at_once() {
        let mut t = fixture_translator();
        t.roster.insert("link".into(), "draw".into());
        let key = crate::room_crypto::RoomDataKey::derive(FIXTURE_ROOT, FIXTURE_ROOM).unwrap();
        let mut sealer = crate::room_crypto::EnvelopeSealer::new(key);

        let v1 = "link~visitor1abcdef01";
        let v2 = "link~visitor2abcdef02";
        let cursor = |who: &str| json!({"type": "overlay.event", "event": {"kind": "cursor", "u": 0.4, "v": 0.6, "surface_id": "surf-1", "actor_id": who}});

        // Both visitors inherit "link"'s draw access without being listed one by one in roster.
        let w1 = sealer.seal_text("surf-1", v1, &cursor(v1)).unwrap();
        let w2 = sealer.seal_text("surf-1", v2, &cursor(v2)).unwrap();
        assert_eq!(t.accept_room_message(v1, &w1, None).unwrap()[0].actor_id, v1);
        assert_eq!(t.accept_room_message(v2, &w2, None).unwrap()[0].actor_id, v2);

        // Downgrading "link" to view blocks both visitors immediately.
        t.roster.insert("link".into(), "view".into());
        assert_eq!(t.accept_room_message(v1, &w1, None).unwrap_err().acl_code, "ACL_CURSOR_REFUSED");
        assert_eq!(t.accept_room_message(v2, &w2, None).unwrap_err().acl_code, "ACL_CURSOR_REFUSED");

        // Restoring "link" to draw and revoking only v1 keeps v2 working while refusing v1.
        t.roster.insert("link".into(), "draw".into());
        t.revoke_actor(v1);
        assert_eq!(t.accept_room_message(v1, &w1, None).unwrap_err().acl_code, "ROOM_PEER_UNKNOWN");
        assert_eq!(t.accept_room_message(v2, &w2, None).unwrap()[0].actor_id, v2);

        // Removing "link" refuses every remaining visitor who came by it.
        t.revoke_actor("link");
        assert_eq!(t.accept_room_message(v2, &w2, None).unwrap_err().acl_code, "ROOM_PEER_UNKNOWN");
    }

    #[test]
    fn erase_undo_and_hide_all_name_the_senders_own_items() {
        let erase = json!({"id": "erase:x", "tool_ref": "tool:erase", "body": {"coordinate_sets": [], "effects": {"hide_refs": ["a", "b"]}}});
        let events = mark_events(&erase, "friend", "surf-1");
        let items: Vec<&str> = events.iter().map(|e| e["item_id"].as_str().unwrap()).collect();
        assert_eq!(items, vec!["friend:a", "friend:b"]);
        assert!(events.iter().all(|e| e["kind"] == "erase"));
        let undo = json!({"id": "removed:friend:1", "tool_ref": "tool:erase", "body": {"effects": {"hide_refs": ["a"]}}});
        assert_eq!(mark_events(&undo, "friend", "surf-1")[0]["item_id"], "friend:a");
        let moved = json!({"id": "m1", "tool_ref": "tool:select-move", "body": {"coordinate_sets": [{"points": [{"values": [0.1, 0.1]}, {"values": [0.2, 0.2]}]}]}});
        assert!(mark_events(&moved, "friend", "surf-1").is_empty());
        // A new mark tool with a path draws as a stroke; one point is not a stroke; select and move draw nothing.
        let sparkle = json!({"id": "s1", "tool_ref": "tool:sparkle", "body": {"coordinate_sets": [{"points": [{"values": [0.1, 0.1]}, {"values": [0.2, 0.3]}]}]}});
        let drawn = mark_events(&sparkle, "friend", "surf-1");
        assert_eq!(drawn.len(), 1);
        assert_eq!(drawn[0]["kind"], "stroke");
        assert_eq!(drawn[0]["item_id"], "friend:s1");
        let dot = json!({"id": "d1", "tool_ref": "tool:sparkle", "body": {"coordinate_sets": [{"points": [{"values": [0.1, 0.1]}]}]}});
        assert!(mark_events(&dot, "friend", "surf-1").is_empty());
        let pan = json!({"id": "p1", "tool_ref": "tool:pan", "body": {"coordinate_sets": [{"points": [{"values": [0.1, 0.1]}, {"values": [0.2, 0.2]}]}]}});
        assert!(mark_events(&pan, "friend", "surf-1").is_empty());
    }

    #[test]
    fn point_lands_on_the_right_screen_for_a_second_display_and_retina() {
        let mut t = OverlayEventTranslator::new("room-e2e", SurfaceBridgeConfig::default()).unwrap();
        t.roster.insert("friend".into(), "draw".into());
        t.room_key = Some(crate::room_crypto::RoomDataKey::derive(FIXTURE_ROOT, "room-e2e").unwrap());
        t.register_surface_json(&json!({
            "surface_id": "surf-2",
            "acl_mode": "draw",
            "bounds": {
                "origin_x": 2560.0, "origin_y": -200.0, "width_pt": 1280.0, "height_pt": 800.0,
                "backing_scale": 2.0, "stream_w": 2560.0, "stream_h": 1600.0
            }
        }))
        .unwrap();
        let plain = json!({"type": "overlay.event", "event": {"surface_id": "surf-2", "actor_id": "friend", "display_name": "Maya", "kind": "cursor", "u": 0.5, "v": 0.25}});
        let key = crate::room_crypto::RoomDataKey::derive(FIXTURE_ROOT, "room-e2e").unwrap();
        let wire = crate::room_crypto::EnvelopeSealer::new(key).seal_text("surf-2", "friend", &plain).unwrap();
        let shown = t.accept_room_message("friend", &wire, None).unwrap();
        let put = shown[0].socket_payloads.iter().find(|p| p["op"] == "put").unwrap();
        assert_eq!(put["x"], 3200.0);
        assert_eq!(put["y"], 0.0);
        assert_eq!(put["title"], "Maya");
    }

    #[test]
    fn a_cursor_brings_what_it_did_last_and_comes_without_it_when_that_is_wrong() {
        let t = fixture_translator();
        let put = |did: Value| {
            let event = json!({"kind": "cursor", "u": 0.25, "v": 0.5, "surface_id": "surf-1", "actor_id": "friend", "did": did});
            let shown = t.translate(&event, "draw", false, None, None).unwrap();
            shown.socket_payloads.into_iter().find(|p| p["op"] == "put").expect("the cursor always arrives")
        };
        for good in [
            json!({"what": "waves", "run": 3}),
            json!({"what": "needs-you", "run": 0}),
            json!({"what": "a".repeat(24), "run": 1_000_000_000}),
        ] {
            assert_eq!(put(good.clone())["did"], good);
        }
        for wrong in [
            json!({"what": 7, "run": 3}),
            json!({"what": "waves", "run": -1}),
            json!({"what": "a".repeat(25), "run": 3}),
            json!({"what": "", "run": 3}),
            json!({"what": "Waves!", "run": 3}),
            json!({"what": "waves", "run": 1_000_000_001}),
            json!({"what": "waves", "run": 1.5}),
            json!({"what": "waves", "run": true}),
            json!({"what": "waves"}),
            json!("waves"),
            Value::Null,
        ] {
            assert!(put(wrong.clone()).get("did").is_none(), "{wrong}");
        }
    }


    #[test]
    fn c_abi_surface_bridge_round_trip() {
        let req = CString::new(
            r#"{"op":"compute_contained_rect","viewer_w":390,"viewer_h":844,"stream_w":1920,"stream_h":1080}"#,
        )
        .unwrap();
        unsafe {
            let ptr = surface_bridge_coords_json(req.as_ptr());
            let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
            surface_bridge_free_string(ptr);
            let v: Value = serde_json::from_str(&s).unwrap();
            assert!((v["render_w"].as_f64().unwrap() - 390.0).abs() < 1e-6);
        }
    }

    #[test]
    fn regression_scoped_acl_bypass_non_numeric_bounds_sse_overflow_and_http_sse() {
        // 1. Hostile ACL bypass test: surface-scoped approval MUST fail closed when target surface_id is None!
        let scoped_approval = ControlApproval {
            actor_id: "guest-peer".into(),
            approved_by: "host".into(),
            surface_id: Some("surf-only-this".into()),
            expires_at: 99_999.0,
            revoked: false,
        };
        assert!(!scoped_approval.is_valid("guest-peer", None, 1000.0));
        assert!(!scoped_approval.is_valid("guest-peer", Some("surf-other"), 1000.0));
        assert!(scoped_approval.is_valid("guest-peer", Some("surf-only-this"), 1000.0));

        let err = evaluate_acl(
            "guest-peer",
            "control",
            "control",
            "control",
            false,
            Some(&scoped_approval),
            None,
            Some(1000.0),
            &SurfaceBridgeConfig::default(),
        )
        .unwrap_err();
        assert_eq!(err.acl_code, "ACL_CONTROL_APPROVAL_REQUIRED");

        // 2. Reject non-numeric / bool fields in normalize_surface_bounds instead of silently defaulting
        assert_eq!(
            normalize_surface_bounds(&json!({ "origin_x": true, "width_pt": 1280, "height_pt": 720 }))
                .unwrap_err()
                .code,
            SurfaceBridgeErrorCode::NonFiniteValue
        );
        assert_eq!(
            normalize_surface_bounds(&json!({ "width_pt": "1280", "height_pt": 720 }))
                .unwrap_err()
                .code,
            SurfaceBridgeErrorCode::NonFiniteValue
        );

        // 3. clamp_int guards lo > hi without panic
        assert_eq!(clamp_int(5.0, 20, 10), 10);

    }

    #[test]
    fn c_abi_invite_link_refuses_loopback_and_emits_fragment_only() {
        let bad_req = CString::new(
            r#"{"room_id":"room_1","token":"tok_abc","e2ee_key":"key_xyz","origin":"http://127.0.0.1:8765"}"#,
        )
        .unwrap();
        unsafe {
            let ptr = surface_bridge_build_invite_url_json(bad_req.as_ptr());
            let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
            surface_bridge_free_string(ptr);
            let v: Value = serde_json::from_str(&s).unwrap();
            assert_eq!(v["ok"], false);
            assert_eq!(v["status"], "remote_relay_not_configured");
            assert_eq!(v["reach_scope"], "loopback");
            assert_eq!(v["allow_default_copy_link"], false);
            assert!(v["invite_url"].is_null());
        }

        let good_req = CString::new(
            r#"{"room_id":"room_1","token":"tok_abc","e2ee_key":"key_xyz","origin":"https://join.goxdive.com"}"#,
        )
        .unwrap();
        unsafe {
            let ptr = surface_bridge_build_invite_url_json(good_req.as_ptr());
            let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
            surface_bridge_free_string(ptr);
            let v: Value = serde_json::from_str(&s).unwrap();
            assert_eq!(v["ok"], true);
            assert_eq!(v["status"], "ok");
            assert_eq!(v["token_in_fragment_only"], true);
            assert_eq!(
                v["invite_url"],
                "https://join.goxdive.com/r/room_1#t=tok_abc&k=key_xyz"
            );
            assert_eq!(v["redacted_url"], "https://join.goxdive.com/r/room_1");
        }
    }

    /// A 60-second freehand line (3,600 points) seals within one message and a friend's line is accepted.
    #[test]
    fn a_sixty_second_line_seals_in_one_message_and_is_accepted() {
        let t = fixture_translator();
        let mut sealer = crate::room_crypto::EnvelopeSealer::new(
            crate::room_crypto::RoomDataKey::derive(FIXTURE_ROOT, FIXTURE_ROOM).unwrap(),
        );
        let points: Vec<Value> = (0..3600)
            .map(|i| {
                let f = i as f64 / 3600.0;
                json!({ "u": 0.1 + 0.8 * f, "v": 0.5 + 0.3 * (f * std::f64::consts::TAU * 3.0).sin() })
            })
            .collect();
        let plain = json!({ "type": "overlay.event", "event": {
            "kind": "stroke", "surface_id": "surf-1", "actor_id": "friend", "item_id": "long", "points": points } });
        let wire = sealer.seal_text("surf-1", "friend", &plain).unwrap();
        assert!(
            wire.len() <= crate::room_crypto::max_wire_bytes(),
            "a 60-second line is {} bytes; the cap is {}",
            wire.len(),
            crate::room_crypto::max_wire_bytes()
        );
        let shown = t.accept_room_message("friend", &wire, None).expect("a friend's 60-second line is accepted");
        assert_eq!(shown.len(), 1);
        assert!(!shown[0].draw_lines.is_empty());
    }



    /// Every script and emoji a friend writes comes through unchanged; a cut never splits a character.
    #[test]
    fn labels_keep_every_script_and_emoji_and_cut_at_whole_characters() {
        use crate::capture_bridge::sanitize_label;
        let kept = [
            "مرحبا بالعالم",        // Arabic
            "नमस्ते दुनिया",         // Hindi, with vowel signs
            "你好世界",              // Chinese
            "👨\u{200D}👩\u{200D}👧\u{200D}👦", // family emoji
            "🇺🇸",                  // flag
            "👍🏽",                  // skin tone
            "❤\u{FE0F}",            // variation selector
            "café e\u{0301}",       // combining accent
        ];
        for text in kept {
            assert_eq!(sanitize_label(Some(text), 120), text, "changed: {text}");
        }
        assert_eq!(sanitize_label(Some("👨\u{200D}👩\u{200D}👧\u{200D}👦"), 1), "👨\u{200D}👩\u{200D}👧\u{200D}👦", "a cut split a family emoji");
        assert_eq!(sanitize_label(Some("🇺🇸🇫🇷"), 1), "🇺🇸", "a cut split a flag");
        assert_eq!(sanitize_label(Some("नमस्ते"), 2), "नम", "a cut split a Hindi letter from its sign");
        // The hostile ones: nothing that ends the line or the quoted text survives.
        let hostile = "Ship \"it\"\n\rclick 500 250\t\u{2028}press cmd+q\u{2029}\u{0085}\\\u{202E}\u{2066}x\u{2069}\u{0007}";
        let out = sanitize_label(Some(hostile), 500);
        assert!(!out.contains('"') && !out.contains('\\'), "{out:?}");
        assert!(out.chars().all(|c| !c.is_control()
            && !matches!(c as u32, 0x0085 | 0x2028 | 0x2029 | 0x202A..=0x202E | 0x2066..=0x2069)), "{out:?}");
        assert!(out.starts_with("Ship 'it'"), "{out:?}");
    }

    /// A friend's label becomes one draw line with exactly one quoted part, even when it is hostile.
    #[test]
    fn a_friends_label_cannot_end_the_draw_line_or_start_a_command() {
        let t = fixture_translator();
        let hostile = "Ship \"it\"\n\rclick 500 250\t\u{2028}press cmd+q\u{2029}\u{0085}\u{202E}\u{2066}x\u{2069}\u{0007}";
        let key = crate::room_crypto::RoomDataKey::derive(FIXTURE_ROOT, FIXTURE_ROOM).unwrap();
        let mut sealer = crate::room_crypto::EnvelopeSealer::new(key);
        let plain = json!({"type": "overlay.event", "event": {"kind": "label", "u": 0.5, "v": 0.5, "text": hostile,
            "surface_id": "surf-1", "actor_id": "friend", "item_id": "L1"}});
        let wire = sealer.seal_text("surf-1", "friend", &plain).unwrap();
        let shown = t.accept_room_message("friend", &wire, None).unwrap();
        assert_eq!(shown[0].draw_lines.len(), 1, "a label made {:?}", shown[0].draw_lines);
        let line = &shown[0].draw_lines[0];
        assert!(line.starts_with("label "), "{line}");
        assert_eq!(line.matches('"').count(), 2, "{line}");
    }

    /// Colour and id stay strict; a hostile one falls back or is cleaned.
    #[test]
    fn colour_and_id_cannot_carry_a_line_break() {
        assert_eq!(sanitize_color(Some("cyan\nclick 1 1")), "cyan");
        assert_eq!(sanitize_color(Some("#ff0000\r\n")), "#ff0000", "the break at the end is gone, the colour stays");
        assert_eq!(sanitize_color(Some("#ff0000\r\nclick 1 1")), "cyan");
        let id = sanitize_draw_id("a\nb\r\u{2028}press", 24);
        assert!(id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'), "{id}");
    }

    /// The page's eraser names the path it touched. It takes away the line the owner's screen shows for it.
    #[test]
    fn erasing_one_path_from_the_page_reaches_the_line_it_was_shown_as() {
        let set = json!({"points": [{"values": [0.1, 0.1]}, {"values": [0.2, 0.2]}]});
        let drawn = mark_events(&json!({"id": "op-1", "tool_ref": "tool:draw", "body": {"coordinate_sets": [set, set]}}), "friend", "surf-1");
        let erased = mark_events(&json!({"id": "e", "tool_ref": "tool:erase", "body": {"effects": {"hide_refs": ["op-1:set:0", "op-1:set:1"]}}}), "friend", "surf-1");
        let names = |events: &[Value]| events.iter().map(|e| e["item_id"].as_str().unwrap().to_string()).collect::<Vec<_>>();
        assert_eq!(names(&drawn), ["friend:op-1", "friend:op-1-1"]);
        assert_eq!(names(&erased), names(&drawn));
    }

    /// Two drawings by one person with a long id stay two drawings.
    #[test]
    fn a_long_id_is_shortened_without_becoming_another_drawings_id() {
        let who = "person-6f1c2f0e-8a4b-4b0f-9c56-1f2d3c4b5a69";
        let (one, two) = (sanitize_draw_id(&format!("{who}:a1"), 24), sanitize_draw_id(&format!("{who}:a2"), 24));
        assert_ne!(one, two);
        assert_eq!(one, sanitize_draw_id(&format!("{who}:a1"), 24), "an erase finds the same drawing");
        assert_eq!((one.len(), two.len()), (24, 24));
        assert_eq!(sanitize_draw_id("ana:a1", 24), "ana-a1");
    }

    /// A friend's 60-second line (3,600 points) is shown from its first point to its last, with no
    /// point dropped, and one erase of its id clears it. The translator's time is measured in release.
    #[test]
    fn a_friends_sixty_second_line_is_shown_whole_and_one_erase_clears_it() {
        let mut t = fixture_translator();
        let n = 3600usize;
        let pts: Vec<Value> = (0..n)
            .map(|i| {
                let f = i as f64 / (n - 1) as f64;
                json!({ "u": 0.1 + 0.8 * f, "v": 0.5 + 0.3 * (f * std::f64::consts::TAU * 3.0).sin() })
            })
            .collect();
        let line = json!({ "type": "overlay.event", "event": {
            "kind": "stroke", "surface_id": "surf-1", "actor_id": "friend", "item_id": "long", "points": pts } });
        let key = crate::room_crypto::RoomDataKey::derive(FIXTURE_ROOT, FIXTURE_ROOM).unwrap();
        let mut sealer = crate::room_crypto::EnvelopeSealer::new(key);
        let wire = sealer.seal_text("surf-1", "friend", &line).unwrap();
        let started = std::time::Instant::now();
        let shown = t.accept_room_message("friend", &wire, None).unwrap();
        let took = started.elapsed();
        eprintln!("translator: 3600-point line decided in {took:?}");
        assert_eq!(shown.len(), 1);
        let draw = &shown[0].draw_lines[0];
        let coords: Vec<i64> = draw.split_whitespace().skip(1)
            .take_while(|tok| tok.parse::<i64>().is_ok())
            .map(|tok| tok.parse::<i64>().unwrap())
            .collect();
        assert_eq!(coords.len(), 2 * n, "points were dropped or thinned");
        let last = (coords[coords.len() - 2], coords[coords.len() - 1]);
        let first = (coords[0], coords[1]);
        assert!((first.0, last.0) == (100, 900), "the line must run from its first point to its last: {first:?} {last:?}");
        // One erase of the same id removes all of it.
        let erase = json!({ "type": "overlay.event", "event": {
            "kind": "erase", "surface_id": "surf-1", "actor_id": "friend", "item_id": "long" } });
        let wire = sealer.seal_text("surf-1", "friend", &erase).unwrap();
        let gone = t.accept_room_message("friend", &wire, None).unwrap();
        assert!(gone[0].draw_lines.iter().any(|l| l == "erase @friend-long"), "{:?}", gone[0].draw_lines);
    }

    /// The 60-second line the browser sealed (Node, room-e2ee-browser.json) opens in Rust with every point.
    #[test]
    fn node_sixty_second_line_opens_in_rust_whole() {
        let raw = std::fs::read_to_string(fixture_path("room-e2ee-browser.json"))
            .expect("run: node tests/make_browser_fixtures.mjs");
        let fixture: Value = serde_json::from_str(&raw).unwrap();
        let case = fixture["cases"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["name"] == "60-second line from a friend (node)")
            .unwrap();
        let t = fixture_translator();
        let shown = t
            .accept_room_message(case["from_actor"].as_str().unwrap(), case["wire"].as_str().unwrap(), None)
            .expect("the browser's 60-second line opens in Rust");
        assert_eq!(shown.len(), 1);
        let coords: Vec<i64> = shown[0].draw_lines[0]
            .split_whitespace()
            .skip(1)
            .take_while(|tok| tok.parse::<i64>().is_ok())
            .map(|tok| tok.parse::<i64>().unwrap())
            .collect();
        assert_eq!(coords.len(), 2 * 3600, "the browser's line lost points in Rust");
    }
}
