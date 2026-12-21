//! Pure-Rust engine for `tools/share-live-screens-and-surfaces`.
//!
//! Exports both clean Rust library APIs and C-ABI JSON-in/JSON-out functions
//! (`libsurface_bridge_engine.dylib`).

pub mod capture_bridge;
pub mod config;
pub mod errors;
pub mod invite_link;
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

/// C-ABI JSON-in/JSON-out: Feed raw SSE chunks through `BridgeSessionStateMachine`.
#[no_mangle]
pub unsafe extern "C" fn surface_bridge_sse_feed_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        #[derive(Deserialize)]
        struct SseReq {
            room_id: String,
            chunks: Vec<String>,
            #[serde(default)]
            now_ms: Option<f64>,
        }
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return json_err(&e),
        };
        let req: SseReq = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => return json_err(&format!("invalid request: {e}")),
        };
        let mut sm = match capture_bridge::BridgeSessionStateMachine::new(
            req.room_id,
            config::SurfaceBridgeConfig::default(),
        ) {
            Ok(s) => s,
            Err(e) => return into_c_string(e.to_json_value().to_string()),
        };
        let mut all_outputs = Vec::new();
        for ch in &req.chunks {
            match sm.feed_sse_chunk(ch, req.now_ms) {
                Ok(mut outs) => all_outputs.append(&mut outs),
                Err(e) => return into_c_string(e.to_json_value().to_string()),
            }
        }
        into_c_string(
            json!({
                "ok": true,
                "state": sm.state,
                "events_processed": sm.events_processed,
                "outputs": all_outputs,
            })
            .to_string(),
        )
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

    #[test]
    fn sse_state_machine_and_real_unix_socket_dispatch() {
        let mut sm = BridgeSessionStateMachine::new("room-e2e", SurfaceBridgeConfig::default()).unwrap();
        assert_eq!(sm.state, BridgeLifecycleState::Connecting);

        let sse = concat!(
            ": keepalive comment\n",
            "event: room.snapshot\n",
            "data: {\"surfaces\":[{\"surface_id\":\"surf-1\",\"kind\":\"display\",\"width\":2560,\"height\":1440,\"acl_mode\":\"draw\"}]}\n\n",
            "event: overlay.event\n",
            "data: {\"surface_id\":\"surf-1\",\"actor_id\":\"guest\",\"kind\":\"circle\",\"u\":0.5,\"v\":0.4,\"radius_norm\":0.05,\"item_id\":\"e1\"}\n\n",
            "event: room.revoked\n",
            "data: {}\n\n"
        );
        // Feed in split chunks to prove incremental framing
        let mut outs = sm.feed_sse_chunk(&sse[..40], Some(1000.0)).unwrap();
        outs.extend(sm.feed_sse_chunk(&sse[40..], Some(1000.0)).unwrap());
        assert_eq!(outs.len(), 3);
        assert_eq!(outs[0].state, BridgeLifecycleState::Connected);
        let translated = outs[1].translated.as_ref().unwrap();
        assert_eq!(translated.draw_lines, vec!["circle 1280 576 72 color=#00E5FF @e1"]);
        assert!(outs[2].revoked);
        assert_eq!(sm.state, BridgeLifecycleState::Revoked);

        // Real Unix domain socket round-trip test
        #[cfg(unix)]
        {
            use std::io::{BufRead, BufReader, Write};
            use std::os::unix::net::UnixListener;
            let dir = tempfile::tempdir().unwrap();
            let sock_path = dir.path().join("control-8765.sock");
            let listener = UnixListener::bind(&sock_path).unwrap();
            let handle = std::thread::spawn(move || {
                let mut seen = Vec::new();
                for _ in 0..2 {
                    let (mut conn, _) = listener.accept().unwrap();
                    let mut reader = BufReader::new(conn.try_clone().unwrap());
                    let mut line = String::new();
                    reader.read_line(&mut line).unwrap();
                    let v: Value = serde_json::from_str(line.trim()).unwrap();
                    let op = v["op"].as_str().unwrap_or("").to_string();
                    seen.push(v);
                    let reply = format!("{{\"value\":\"ok\",\"op\":\"{op}\"}}\n");
                    conn.write_all(reply.as_bytes()).unwrap();
                }
                seen
            });

            let client = XdiveOverlaySocketClient::new(Some(sock_path), 2000);
            let res = client.dispatch_translated(translated).unwrap();
            assert_eq!(res.len(), 2);
            assert_eq!(res[0]["op"], "act");
            assert_eq!(res[1]["op"], "space_layer_publish");

            let seen = handle.join().unwrap();
            assert_eq!(seen.len(), 2);
            assert_eq!(seen[0]["lines"][0], "circle 1280 576 72 color=#00E5FF @e1");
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

        // 4. Accumulated SSE data overflow guard
        let mut small_cfg = SurfaceBridgeConfig::default();
        small_cfg.max_sse_line_bytes = 256;
        let mut sm = BridgeSessionStateMachine::new("room-cap", small_cfg).unwrap();
        let big_data = format!("data: {}\ndata: {}\n", "a".repeat(180), "b".repeat(180));
        assert_eq!(
            sm.feed_sse_chunk(&big_data, None).unwrap_err().code,
            SurfaceBridgeErrorCode::FrameBufferOverflow
        );

        // 5. Real pure-std HTTP/1.1 JSON + streaming SSE round-trip over loopback TcpListener
        use std::io::Write;
        use std::net::TcpListener;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = std::thread::spawn(move || {
            // Serve 1 JSON request + 1 SSE stream
            for _ in 0..2 {
                let (mut sock, _) = listener.accept().unwrap();
                let mut req_buf = [0u8; 2048];
                let n = std::io::Read::read(&mut sock, &mut req_buf).unwrap_or(0);
                let req_str = String::from_utf8_lossy(&req_buf[..n]);
                if req_str.starts_with("GET /events ") {
                    let body = "event: room.snapshot\ndata: {\"surfaces\":[]}\n\n";
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes());
                } else {
                    let body = "{\"ok\":true,\"echo\":42}";
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = sock.write_all(resp.as_bytes());
                }
            }
        });

        let j = http_json(&format!("http://127.0.0.1:{port}/ping"), "GET", None, Some("tok123")).unwrap();
        assert_eq!(j["echo"], 42);

        let mut seen = Vec::new();
        let cnt = stream_sse_events(
            &format!("http://127.0.0.1:{port}/events"),
            Some("tok123"),
            Some(1),
            |ev, data| {
                seen.push((ev.to_string(), data.clone()));
                true
            },
        )
        .unwrap();
        srv.join().unwrap();
        assert_eq!(cnt, 1);
        assert_eq!(seen[0].0, "room.snapshot");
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
}
