//! Pure-Rust native engine for `tools/act-on-what-any-device-sees`:
//! - `camera_bus`: OBS-safe single-session refcounted `SharedCameraBus` with zero-copy `Arc` fan-out
//! - `gaze_calibrator`: 34-feature binocular gaze extractor + Cholesky/Gaussian JSON-only Ridge LOGO-CV
//! - `flows`: deliberate hand+eye gesture gate (`gestures.py`), look-and-say-that-one affine fusion,
//!   voice/head stream steering, pure-Rust CIE Lab perspective-warped teaching, CLIP zero-shot scorer,
//!   and BLAKE3 model integrity verifier.

pub mod camera_bus;
pub mod error;
pub mod flows;
pub mod gaze_calibrator;

use camera_bus::{select_safe_camera, CameraBusRootConfig, CameraDevice};
use error::VisionEngineError;
use flows::{
    decide_that_one, score_clip_embeddings, AffineGazeFit, CalibrationMark, ClipClassification,
    DeliberateGestureEngine, DetectedHandGesture, DisplayRect, EyeSampleBuffer, GestureSettings,
    ScreenElement, SimpleGazeReading, SteerCommandRule, SteerDeviceSpec, StreamSteerController,
    TeachSession, TeachSettings,
};
use gaze_calibrator::{
    extract_34_features, select_ridge_model, CalibrationDataset, Landmark3D, RidgeGazeModel,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};

// ---------------------------------------------------------------------------
// JSON FFI Request Types
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SelectSafeCameraRequest {
    pub devices: Vec<CameraDevice>,
    #[serde(default)]
    pub config: CameraBusRootConfig,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Extract34Request {
    pub landmarks: Vec<Landmark3D>,
    #[serde(default)]
    pub blendshapes: HashMap<String, f64>,
    pub transform_matrix: [[f64; 4]; 4],
    #[serde(default = "default_w")]
    pub frame_width: u32,
    #[serde(default = "default_h")]
    pub frame_height: u32,
    #[serde(default)]
    pub timestamp_ms: f64,
    #[serde(default = "default_luma")]
    pub luma: f64,
}

fn default_w() -> u32 {
    640
}
fn default_h() -> u32 {
    480
}
fn default_luma() -> f64 {
    128.0
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FitRidgeRequest {
    pub dataset: CalibrationDataset,
    #[serde(default = "default_screen")]
    pub screen_size: [f64; 2],
    #[serde(default)]
    pub alphas: Vec<f64>,
}

fn default_screen() -> [f64; 2] {
    [1728.0, 1117.0]
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PredictRidgeRequest {
    pub model: serde_json::Value,
    pub feature_row: Vec<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScoreClipRequest {
    pub image_embedding: Vec<f64>,
    pub text_embeddings: Vec<Vec<f64>>,
    pub labels: Vec<String>,
    #[serde(default = "default_logit_scale")]
    pub logit_scale: f64,
}

fn default_logit_scale() -> f64 {
    100.0
}

pub fn eval_score_clip(req: &ScoreClipRequest) -> Result<ClipClassification, VisionEngineError> {
    score_clip_embeddings(
        &req.image_embedding,
        &req.text_embeddings,
        &req.labels,
        req.logit_scale,
    )
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GestureFrameInput {
    pub device: String,
    pub taken_ms: i64,
    pub decided_ms: i64,
    #[serde(default)]
    pub app: String,
    #[serde(default = "default_true_ffi")]
    pub dry_run: bool,
    #[serde(default)]
    pub hands: Vec<DetectedHandGesture>,
    #[serde(default)]
    pub gaze: Option<SimpleGazeReading>,
}

fn default_true_ffi() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GesturesStepRequest {
    #[serde(default)]
    pub settings: GestureSettings,
    pub frames: Vec<GestureFrameInput>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LookAndSayRequest {
    pub heard: String,
    pub sound_ended_ms: f64,
    #[serde(default = "default_gaze_window_ms")]
    pub gaze_window_ms: f64,
    pub display: DisplayRect,
    #[serde(default)]
    pub fit: Option<AffineGazeFit>,
    #[serde(default)]
    pub marks: Vec<CalibrationMark>,
    #[serde(default)]
    pub samples: Vec<[f64; 3]>, // [ts_ms, gx, gy]
    #[serde(default)]
    pub elements: Vec<ScreenElement>,
    #[serde(default)]
    pub app_name: Option<String>,
}

fn default_gaze_window_ms() -> f64 {
    1500.0
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SteerInputEvent {
    Heard {
        text: String,
        sound_ended_s: f64,
        now_ms: f64,
    },
    HeadTurn {
        turn_deg: f64,
        seen_ms: f64,
        now_ms: f64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SteerStreamRequest {
    pub devices: Vec<SteerDeviceSpec>,
    pub commands: Vec<SteerCommandRule>,
    #[serde(default)]
    pub turns: HashMap<String, String>,
    #[serde(default = "default_turn_deg")]
    pub turn_degrees: f64,
    #[serde(default = "default_steer_hold")]
    pub hold_frames: usize,
    #[serde(default = "default_heard_s")]
    pub heard_seconds: f64,
    #[serde(default = "default_overlap_s")]
    pub overlap_seconds: f64,
    #[serde(default)]
    pub start_live: bool,
    #[serde(default = "default_to_template")]
    pub to_template: String,
    #[serde(default)]
    pub events: Vec<SteerInputEvent>,
}

fn default_turn_deg() -> f64 {
    20.0
}
fn default_steer_hold() -> usize {
    3
}
fn default_heard_s() -> f64 {
    1.5
}
fn default_overlap_s() -> f64 {
    0.75
}
fn default_to_template() -> String {
    "/tmp/stream-{part}.mp4".into()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TeachStepRequest {
    pub target_bgr: Vec<u8>,
    pub target_w: usize,
    pub target_h: usize,
    pub view_bgr: Vec<u8>,
    pub view_w: usize,
    pub view_h: usize,
    #[serde(default)]
    pub corners: Option<[[f64; 2]; 4]>,
    #[serde(default)]
    pub now_s: f64,
    #[serde(default)]
    pub settings: TeachSettings,
}

// ---------------------------------------------------------------------------
// C-ABI FFI Exports (ALL wrapped in catch_unwind, ZERO production .unwrap())
// ---------------------------------------------------------------------------

fn into_c_string(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => c"{\"ok\":false,\"code\":\"VISION_SERIALIZATION_ERROR\",\"error\":\"nul byte in response\"}"
            .to_owned()
            .into_raw(),
    }
}

fn ffi_guard<F: FnOnce() -> *mut c_char>(f: F) -> *mut c_char {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(ptr) => ptr,
        Err(_) => into_c_string(
            json!({
                "ok": false,
                "code": "VISION_INTERNAL_PANIC",
                "retryable": false,
                "fatal": true,
                "remediation": "Report unexpected panic at C-ABI boundary.",
                "error": "internal panic caught at FFI boundary",
            })
            .to_string(),
        ),
    }
}

fn err_to_c_json(err: &VisionEngineError) -> *mut c_char {
    into_c_string(
        json!({
            "ok": false,
            "code": err.code_string(),
            "retryable": err.is_retryable(),
            "fatal": err.is_fatal(),
            "remediation": err.remediation(),
            "error": err.to_string(),
        })
        .to_string(),
    )
}

unsafe fn read_c_str(ptr: *const c_char) -> Result<String, VisionEngineError> {
    if ptr.is_null() {
        return Err(VisionEngineError::InvalidInput {
            field: "json_ptr".into(),
            detail: "null pointer".into(),
        });
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|e| VisionEngineError::SerializationError {
            detail: format!("invalid utf-8: {e}"),
        })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_select_safe_camera_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: SelectSafeCameraRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&VisionEngineError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        if let Err(e) = req.config.camera_bus.validate() {
            return err_to_c_json(&e);
        }
        let chosen = select_safe_camera(&req.devices, &req.config);
        into_c_string(json!({ "ok": true, "camera": chosen }).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_extract_34_features_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: Extract34Request = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&VisionEngineError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match extract_34_features(
            &req.landmarks,
            &req.blendshapes,
            &req.transform_matrix,
            req.frame_width,
            req.frame_height,
            req.timestamp_ms,
            req.luma,
        ) {
            Ok(meas) => into_c_string(json!({ "ok": true, "measurement": meas }).to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_fit_ridge_gaze_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: FitRidgeRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&VisionEngineError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match select_ridge_model(&req.dataset, req.screen_size, &req.alphas) {
            Ok((model, err_px)) => into_c_string(
                json!({
                    "ok": true,
                    "cv_error_px": err_px,
                    "model": model.to_json_value(),
                })
                .to_string(),
            ),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_predict_ridge_gaze_json(
    req_ptr: *const c_char,
) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: PredictRidgeRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&VisionEngineError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match RidgeGazeModel::from_json_value(&req.model).and_then(|m| m.predict(&req.feature_row)) {
            Ok([x, y]) => into_c_string(json!({ "ok": true, "x": x, "y": y }).to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_score_clip_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: ScoreClipRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&VisionEngineError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        match eval_score_clip(&req) {
            Ok(cls) => into_c_string(json!({ "ok": true, "classification": cls }).to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_gestures_step_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: GesturesStepRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&VisionEngineError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        let mut engine = DeliberateGestureEngine::new(req.settings);
        let mut actions = Vec::new();
        for f in &req.frames {
            match engine.process_frame(
                &f.device,
                f.taken_ms,
                f.decided_ms,
                &f.app,
                f.dry_run,
                &f.hands,
                f.gaze.clone(),
            ) {
                Ok(Some(act)) => actions.push(act),
                Ok(None) => {}
                Err(e) => return err_to_c_json(&e),
            }
        }
        into_c_string(
            json!({
                "ok": true,
                "frames_seen": engine.frames_seen,
                "gestures_seen": engine.gestures_seen,
                "gaze_seen": engine.gaze_seen,
                "actions": actions,
            })
            .to_string(),
        )
    })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_look_and_say_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: LookAndSayRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&VisionEngineError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        let fit = match req.fit {
            Some(f) => f,
            None => match AffineGazeFit::fit(req.marks, req.display) {
                Ok(f) => f,
                Err(e) => return err_to_c_json(&e),
            },
        };
        let mut buf = EyeSampleBuffer::new(req.samples.len().clamp(1, 4096));
        for &[ts, gx, gy] in &req.samples {
            if let Err(e) = buf.push(ts, gx, gy) {
                return err_to_c_json(&e);
            }
        }
        let decision = decide_that_one(
            &req.heard,
            req.sound_ended_ms,
            &buf,
            &fit,
            &req.display,
            &req.elements,
            req.app_name,
            req.gaze_window_ms,
        );
        into_c_string(json!({ "ok": true, "fit": fit, "decision": decision }).to_string())
    })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_steer_stream_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: SteerStreamRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&VisionEngineError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        let mut ctrl = match StreamSteerController::new(
            req.devices,
            req.commands,
            req.turns,
            req.turn_degrees,
            req.hold_frames,
            req.heard_seconds,
            req.overlap_seconds,
            req.start_live,
            req.to_template,
        ) {
            Ok(c) => c,
            Err(e) => return err_to_c_json(&e),
        };
        let mut events = Vec::new();
        for ev in &req.events {
            let res = match ev {
                SteerInputEvent::Heard {
                    text,
                    sound_ended_s,
                    now_ms,
                } => ctrl.on_heard_text(text, *sound_ended_s, *now_ms),
                SteerInputEvent::HeadTurn {
                    turn_deg,
                    seen_ms,
                    now_ms,
                } => ctrl.on_head_turn_deg(*turn_deg, *seen_ms, *now_ms),
            };
            match res {
                Ok(Some(e)) => events.push(e),
                Ok(None) => {}
                Err(e) => return err_to_c_json(&e),
            }
        }
        into_c_string(
            json!({
                "ok": true,
                "showing": ctrl.showing,
                "live": ctrl.live,
                "parts": ctrl.parts,
                "events": events,
            })
            .to_string(),
        )
    })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_teach_step_json(req_ptr: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let raw = match read_c_str(req_ptr) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        let req: TeachStepRequest = match serde_json::from_str(&raw) {
            Ok(r) => r,
            Err(e) => {
                return err_to_c_json(&VisionEngineError::SerializationError {
                    detail: e.to_string(),
                });
            }
        };
        let mut session = match TeachSession::new(&req.target_bgr, req.target_w, req.target_h, req.settings) {
            Ok(s) => s,
            Err(e) => return err_to_c_json(&e),
        };
        match session.evaluate_frame(&req.view_bgr, req.view_w, req.view_h, req.corners, req.now_s) {
            Ok(out) => into_c_string(json!({ "ok": true, "step": out }).to_string()),
            Err(e) => err_to_c_json(&e),
        }
    })
}

#[no_mangle]
pub unsafe extern "C" fn device_vision_free_string(ptr: *mut c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !ptr.is_null() {
            let _ = CString::from_raw(ptr);
        }
    }));
}

// ---------------------------------------------------------------------------
// Comprehensive Unit Tests (full parity with test_camera_bus_and_ridge_gaze.py + all flows)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use crate::camera_bus::{is_device_excluded, FramePayload, SharedCameraBus};
    use crate::flows::{
        decide_that_one, gaze_of, head_turn_degrees, heard_all, percentiles, verify_model_blake3,
        AffineGazeFit, CalibrationMark, DeliberateGestureEngine, DetectedHandGesture, DisplayRect,
        EyeSampleBuffer, GestureSettings, ScreenElement, SteerCommandRule, SteerDeviceSpec,
        StreamSteerController, TeachSession, TeachSettings,
    };
    use crate::gaze_calibrator::{evaluate_frames, FEATURE_NAMES, NUM_FEATURES};
    use std::f64::consts::PI;
    use std::fs;
    use std::sync::{Arc, Mutex};
    use std::time::{SystemTime, UNIX_EPOCH};

    fn synthetic_landmarks(iris_shift_x: f64, iris_shift_y: f64, lid_open: f64) -> Vec<Landmark3D> {
        let mut pts = vec![
            Landmark3D {
                x: 0.5,
                y: 0.5,
                z: 0.0
            };
            478
        ];
        let specs: [(f64, f64, f64, [usize; 9], [usize; 9], usize, [usize; 4]); 2] = [
            (
                0.32,
                0.42,
                0.42,
                [33, 246, 161, 160, 159, 158, 157, 173, 133],
                [33, 7, 163, 144, 145, 153, 154, 155, 133],
                468,
                [469, 470, 471, 472],
            ),
            (
                0.58,
                0.68,
                0.42,
                [362, 398, 384, 385, 386, 387, 388, 466, 263],
                [362, 382, 381, 380, 374, 373, 390, 249, 263],
                473,
                [474, 475, 476, 477],
            ),
        ];
        for (x0, x1, cy, upper_arc, lower_arc, iris_idx, ring) in specs {
            let w = x1 - x0;
            for (i, &idx) in upper_arc.iter().enumerate() {
                let frac = i as f64 / (upper_arc.len() - 1) as f64;
                pts[idx] = Landmark3D {
                    x: x0 + frac * w,
                    y: cy - lid_open * (frac * PI).sin(),
                    z: 0.0,
                };
            }
            for (i, &idx) in lower_arc.iter().enumerate() {
                let frac = i as f64 / (lower_arc.len() - 1) as f64;
                pts[idx] = Landmark3D {
                    x: x0 + frac * w,
                    y: cy + lid_open * (frac * PI).sin(),
                    z: 0.0,
                };
            }
            let ix = (x0 + x1) * 0.5 + iris_shift_x * w;
            let iy = cy + iris_shift_y * w;
            pts[iris_idx] = Landmark3D {
                x: ix,
                y: iy,
                z: -0.005,
            };
            let r = 0.012;
            pts[ring[0]] = Landmark3D { x: ix + r, y: iy, z: -0.005 };
            pts[ring[1]] = Landmark3D { x: ix, y: iy + r, z: -0.005 };
            pts[ring[2]] = Landmark3D { x: ix - r, y: iy, z: -0.005 };
            pts[ring[3]] = Landmark3D { x: ix, y: iy - r, z: -0.005 };
        }
        pts
    }

    // Deterministic Box-Muller PRNG for reproducible tests without external `rand` crate
    struct Lcg(u64);
    impl Lcg {
        fn next_u01(&mut self) -> f64 {
            self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            ((self.0 >> 11) as f64) / ((1u64 << 53) as f64)
        }
        fn normal(&mut self, std: f64) -> f64 {
            let u1 = self.next_u01().max(1e-12);
            let u2 = self.next_u01();
            ((-2.0 * u1.ln()).sqrt() * (2.0 * PI * u2).cos()) * std
        }
    }

    fn synthetic_feature_row(tx: f64, ty: f64, yaw_deg: f64, pitch_deg: f64, rng: Option<&mut Lcg>) -> Vec<f64> {
        let mut row = vec![0.0_f64; NUM_FEATURES];
        let iris_x = (tx - 0.5) * 0.36 - yaw_deg * 0.006 + 0.02 * (tx - 0.5).powi(2);
        let iris_y = (ty - 0.5) * 0.24 - pitch_deg * 0.005 + 0.015 * (ty - 0.5).powi(2);
        let gaze_h = (tx - 0.5) * 0.85 - yaw_deg * 0.012;
        let gaze_v = (ty - 0.5) * 0.70 - pitch_deg * 0.010;
        row[0] = iris_x;
        row[1] = iris_y;
        row[2] = gaze_h;
        row[3] = gaze_v;
        row[4] = 0.26;
        row[5] = 0.5 + iris_y * 1.2;
        row[6] = yaw_deg;
        row[7] = pitch_deg;
        row[8] = 0.5;
        row[9] = 0.0;
        row[10] = 0.0;
        row[11] = -58.0;
        for base in [12, 22] {
            row[base] = iris_x;
            row[base + 1] = iris_y;
            row[base + 2] = 0.5 + iris_y * 1.2;
            row[base + 3] = 0.26;
            row[base + 4] = 0.22;
            row[base + 5] = 0.25;
            row[base + 6] = 0.25;
            row[base + 7] = -0.12;
            row[base + 8] = 0.14;
            row[base + 9] = -0.04;
        }
        row[32] = 0.002;
        row[33] = 0.001;
        if let Some(r) = rng {
            for v in row[0..6].iter_mut() {
                *v += r.normal(0.0025);
            }
            for v in row[6..9].iter_mut() {
                *v += r.normal(0.15);
            }
            for v in row[12..32].iter_mut() {
                *v += r.normal(0.002);
            }
        }
        row
    }

    #[test]
    fn camera_bus_excludes_obs_sony_elgato_zero_copy_fanout_and_fail_closed() {
        let mut cfg = CameraBusRootConfig::default();
        let devices = vec![
            CameraDevice {
                unique_id: "obs-uid".into(),
                name: "OBS Virtual Camera".into(),
                model_id: "OBS".into(),
                is_built_in: false,
                is_external: true,
            },
            CameraDevice {
                unique_id: "sony-uid".into(),
                name: "Sony A7S III".into(),
                model_id: "Cam Link 4K".into(),
                is_built_in: false,
                is_external: true,
            },
            CameraDevice {
                unique_id: "mac-uid".into(),
                name: "MacBook Pro Camera".into(),
                model_id: "Apple Built-In".into(),
                is_built_in: true,
                is_external: false,
            },
        ];
        assert!(is_device_excluded(&devices[0], &cfg.camera_bus.exclude_device_patterns));
        assert!(is_device_excluded(&devices[1], &cfg.camera_bus.exclude_device_patterns));
        assert!(!is_device_excluded(&devices[2], &cfg.camera_bus.exclude_device_patterns));

        cfg.camera_bus.preferred_device_uid = Some("sony-uid".into());
        let chosen = select_safe_camera(&devices, &cfg).unwrap();
        assert_eq!(chosen.unique_id, "mac-uid");

        let seen_ptrs = Arc::new(Mutex::new(Vec::<usize>::new()));
        let mut bus = SharedCameraBus::new(CameraBusRootConfig::default(), devices).unwrap();
        let make_cb = |store: Arc<Mutex<Vec<usize>>>| {
            Some(Arc::new(move |pkt: &camera_bus::FramePacket| {
                let ptr = Arc::as_ptr(&pkt.frame) as usize;
                store.lock().unwrap().push(ptr);
            }) as Arc<dyn Fn(&camera_bus::FramePacket) + Send + Sync>)
        };
        let t1 = bus.subscribe("hands", vec!["hand".into()], 1000.0, make_cb(Arc::clone(&seen_ptrs))).unwrap();
        let t2 = bus.subscribe("eyes", vec!["eye".into(), "head".into()], 1000.0, make_cb(Arc::clone(&seen_ptrs))).unwrap();
        let t3 = bus.subscribe("lip", vec!["lip".into()], 1000.0, make_cb(Arc::clone(&seen_ptrs))).unwrap();
        assert_eq!(bus.open_count(), 1);
        assert_eq!(bus.active_modalities().len(), 4);

        let shared = Arc::new(FramePayload {
            width: 640,
            height: 480,
            pixel_format: "420v".into(),
            bytes: vec![0u8; 64],
        });
        let expected_ptr = Arc::as_ptr(&shared) as usize;
        bus.publish_frame(shared, 1234.5).unwrap();
        let ptrs = seen_ptrs.lock().unwrap();
        assert_eq!(ptrs.len(), 3);
        assert!(ptrs.iter().all(|&p| p == expected_ptr)); // Zero-copy identical pointer!

        bus.note_activity(1000.0).unwrap();
        assert!(bus.evaluate_idle(12000.0).unwrap());
        assert_eq!(bus.current_fps(), 15.0);

        bus.unsubscribe(&t1);
        bus.unsubscribe(&t2);
        assert!(bus.is_running());
        bus.unsubscribe(&t3);
        assert!(!bus.is_running());
        assert_eq!(bus.close_count(), 1);

        // Only excluded cameras -> fail closed
        let mut bad_bus = SharedCameraBus::new(
            CameraBusRootConfig::default(),
            vec![CameraDevice {
                unique_id: "sony-1".into(),
                name: "Sony FX3".into(),
                model_id: "".into(),
                is_built_in: false,
                is_external: true,
            }],
        )
        .unwrap();
        let err = bad_bus.subscribe("eyes", vec!["eye".into()], 0.0, None).unwrap_err();
        assert_eq!(err.code_string(), "VISION_NO_SAFE_CAMERA");
        assert_eq!(bad_bus.open_count(), 0);
    }

    #[test]
    fn ridge_34_features_logo_cv_head_turns_and_json_only_pickle_ban() {
        let pts = synthetic_landmarks(0.15, -0.05, 0.025);
        let mut bs = HashMap::new();
        bs.insert("eyeBlinkLeft".into(), 0.08);
        bs.insert("eyeBlinkRight".into(), 0.09);
        bs.insert("eyeLookInLeft".into(), 0.35);
        bs.insert("eyeLookOutRight".into(), 0.32);
        let eye4 = [
            [1.0, 0.0, 0.0, 0.0],
            [0.0, 1.0, 0.0, 0.0],
            [0.0, 0.0, 1.0, 0.0],
            [0.0, 0.0, 0.0, 1.0],
        ];
        let meas = extract_34_features(&pts, &bs, &eye4, 640, 480, 500.0, 128.0)
            .unwrap()
            .expect("34-feature measurement");
        assert_eq!(meas.features.len(), 34);
        assert_eq!(FEATURE_NAMES.len(), 34);
        assert!(meas.quality > 0.0);

        let mut rng = Lcg(42);
        let mut ds = CalibrationDataset::new();
        let mut idx = 0usize;
        for ty in [0.12, 0.50, 0.88] {
            for tx in [0.12, 0.50, 0.88] {
                let samples: Vec<Vec<f64>> = (0..18)
                    .map(|_| synthetic_feature_row(tx, ty, 0.0, 0.0, Some(&mut rng)))
                    .collect();
                ds.add_static(format!("dot_{idx}"), [tx, ty], &samples).unwrap();
                idx += 1;
            }
        }
        for (m_idx, [mx, my]) in [[0.50, 0.50], [0.25, 0.50], [0.75, 0.50]].iter().enumerate() {
            let motion_rows: Vec<Vec<f64>> = (0..32)
                .map(|k| {
                    let ang = 2.0 * PI * (k as f64) / 32.0;
                    synthetic_feature_row(*mx, *my, 20.0 * ang.cos(), 12.0 * ang.sin(), Some(&mut rng))
                })
                .collect();
            ds.add_motion(format!("motion_{m_idx}"), [*mx, *my], &motion_rows).unwrap();
        }

        let (model, cv_err_px) = select_ridge_model(&ds, [1728.0, 1117.0], &[]).unwrap();
        assert!(cv_err_px < 75.0, "LOGO-CV error {cv_err_px:.2}px exceeded 75px gate");

        let held_targets = [[0.25, 0.25], [0.75, 0.25], [0.25, 0.75], [0.75, 0.75]];
        let held_poses = [(18.0, 8.0), (-18.0, 8.0), (15.0, -9.0), (-15.0, -9.0)];
        let held_frames: Vec<Vec<Vec<f64>>> = held_targets
            .iter()
            .zip(held_poses.iter())
            .map(|(&[tx, ty], &(yw, pt))| {
                (0..12)
                    .map(|_| synthetic_feature_row(tx, ty, yw, pt, Some(&mut rng)))
                    .collect()
            })
            .collect();
        let dot_errs = evaluate_frames(&model, &held_frames, &held_targets, [1728.0, 1117.0], 5).unwrap();
        let mean_held = dot_errs.iter().sum::<f64>() / dot_errs.len() as f64;
        assert!(mean_held < 75.0, "Held-out +/-18 deg head turn error {mean_held:.2}px >= 75px");

        // Strict JSON-only persistence roundtrip + pickle/binary ban
        let dir = std::env::temp_dir().join(format!(
            "device_vision_test_{}",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        let json_path = dir.join("gaze-calibration.json");
        model.save_json(&json_path).unwrap();
        let loaded = RidgeGazeModel::load_json(&json_path).unwrap();
        let probe = synthetic_feature_row(0.65, 0.35, 12.0, 0.0, None);
        let p1 = model.predict(&probe).unwrap();
        let p2 = loaded.predict(&probe).unwrap();
        assert!((p1[0] - p2[0]).abs() < 1e-6);
        assert!((p1[1] - p2[1]).abs() < 1e-6);

        // Pickle extension refused
        let pkl_err = model.save_json(dir.join("bad.pkl")).unwrap_err();
        assert_eq!(pkl_err.code_string(), "VISION_UNSAFE_PAYLOAD_REJECTED");

        // Poisoned pickle magic bytes in .json refused
        let poisoned = dir.join("poisoned.json");
        fs::write(&poisoned, b"\x80\x04\x95\x00\x00\x00\x00").unwrap();
        let bin_err = RidgeGazeModel::load_json(&poisoned).unwrap_err();
        assert_eq!(bin_err.code_string(), "VISION_UNSAFE_PAYLOAD_REJECTED");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn gestures_that_one_steer_teach_and_clip_flows_full_parity() {
        // 1. gestures.py: gaze_of + deliberate hold/disarm gate
        let gs = GestureSettings::default();
        let face = synthetic_landmarks(0.0, 0.0, 0.025);
        let gaze = gaze_of(&face, &gs).unwrap().unwrap();
        assert!(gaze.on_screen);
        let mut engine = DeliberateGestureEngine::new(gs);
        let hand = vec![DetectedHandGesture {
            category_name: "Pointing_Up".into(),
            score: 0.9,
            fingertip: [0.25, 0.5],
        }];
        for f in 1..4 {
            assert!(engine
                .process_frame("cam-1", f * 100, f * 100 + 5, "Safari", true, &hand, Some(gaze.clone()))
                .unwrap()
                .is_none());
        }
        let act = engine
            .process_frame("cam-1", 400, 405, "Safari", true, &hand, Some(gaze.clone()))
            .unwrap()
            .expect("4th held frame must trigger click");
        assert_eq!(act.action, "click");
        assert_eq!(act.target_x, (0.75 * 1728.0_f64).round() as i64); // mirrored!
        // Still holding -> disarmed, no repeat fire
        assert!(engine
            .process_frame("cam-1", 500, 505, "Safari", true, &hand, Some(gaze.clone()))
            .unwrap()
            .is_none());

        // 2. look-and-say-that-one.py: 5-pt affine fit + smallest element_under
        let display = DisplayRect { x: 0.0, y: 0.0, width: 1000.0, height: 600.0 };
        let marks = vec![
            CalibrationMark { name: "c".into(), gx: 0.5, gy: 0.5, sx: 500.0, sy: 300.0, samples: 10 },
            CalibrationMark { name: "tl".into(), gx: 0.1, gy: 0.1, sx: 100.0, sy: 60.0, samples: 10 },
            CalibrationMark { name: "tr".into(), gx: 0.9, gy: 0.1, sx: 900.0, sy: 60.0, samples: 10 },
            CalibrationMark { name: "bl".into(), gx: 0.1, gy: 0.9, sx: 100.0, sy: 540.0, samples: 10 },
            CalibrationMark { name: "br".into(), gx: 0.9, gy: 0.9, sx: 900.0, sy: 540.0, samples: 10 },
        ];
        let fit = AffineGazeFit::fit(marks, display).unwrap();
        assert!(fit.mean_error_points < 0.5);
        let mut buf = EyeSampleBuffer::new(400);
        buf.push(1000.0, 0.5, 0.5).unwrap();
        buf.push(1200.0, 0.5, 0.5).unwrap();
        let elems = vec![
            ScreenElement { source: None, role: Some("group".into()), label: Some("Big".into()), x: 500.0, y: 300.0, width: 400.0, height: 400.0 },
            ScreenElement { source: None, role: Some("button".into()), label: Some("Send".into()), x: 500.0, y: 300.0, width: 80.0, height: 32.0 },
        ];
        let dec = decide_that_one("that one", 1300.0, &buf, &fit, &display, &elems, Some("Mail".into()), 1500.0);
        assert_eq!(dec.target.unwrap().label.as_deref(), Some("Send"));

        // 3. steer-a-stream.py: voice + head turn steering
        let mut turns = HashMap::new();
        turns.insert("left".into(), "cam-desk".into());
        let mut steer = StreamSteerController::new(
            vec![
                SteerDeviceSpec { id: "cam-face".into(), words: vec!["face".into()] },
                SteerDeviceSpec { id: "cam-desk".into(), words: vec!["desk".into()] },
            ],
            vec![
                SteerCommandRule { words: vec!["start".into()], command: "start".into() },
                SteerCommandRule { words: vec!["switch".into()], command: "switch".into() },
                SteerCommandRule { words: vec!["stop".into()], command: "stop".into() },
            ],
            turns,
            20.0,
            2,
            1.5,
            0.75,
            false,
            "/tmp/stream-{part}.mp4".into(),
        )
        .unwrap();
        assert!(heard_all(&["please".into(), "that".into(), "one".into()], &["that one".into()]));
        let ev1 = steer.on_heard_text("start now", 10.0, 10050.0).unwrap().unwrap();
        assert!(ev1.live);
        assert!(steer.on_head_turn_deg(-25.0, 11000.0, 11010.0).unwrap().is_none());
        let ev2 = steer.on_head_turn_deg(-26.0, 11100.0, 11110.0).unwrap().unwrap();
        assert_eq!(ev2.showing, "cam-desk");
        let mut face_turn = vec![Landmark3D { x: 0.5, y: 0.5, z: 0.0 }; 460];
        face_turn[234].x = 0.2;
        face_turn[454].x = 0.8;
        face_turn[1].x = 0.35;
        assert!(head_turn_degrees(&face_turn).unwrap().unwrap() < -20.0);

        // 4. teach.py: CIE Lab diff & step wording
        let target = vec![240u8; 12 * 12 * 3]; // bright white
        let dark = vec![20u8; 12 * 12 * 3]; // dark gray
        let mut teach = TeachSession::new(&target, 12, 12, TeachSettings::default()).unwrap();
        let out = teach.evaluate_frame(&dark, 12, 12, None, 1.0).unwrap();
        assert!(out.should_speak);
        assert!(out.step.contains("lighter"));
        let done_out = teach.evaluate_frame(&target, 12, 12, None, 2.0).unwrap();
        assert_eq!(done_out.step, "That matches the picture.");

        // 5. classify.py + common.py: CLIP softmax + BLAKE3 + percentiles
        let cls = score_clip_embeddings(
            &[1.0, 0.0],
            &[vec![1.0, 0.0], vec![0.0, 1.0]],
            &["cat".into(), "dog".into()],
            100.0,
        )
        .unwrap();
        assert_eq!(cls.label, "cat");
        assert!(cls.score > 0.99);
        let h = blake3::hash(b"model-weights").to_hex().to_string();
        assert!(verify_model_blake3(b"model-weights", &h).is_ok());
        assert!(verify_model_blake3(b"tampered", &h).is_err());
        let p = percentiles(&[10.0, 20.0, 30.0, 40.0, 50.0]).unwrap();
        assert_eq!(p.p50, 30.0);
    }

    #[test]
    fn loads_real_read_data_camera_bus_and_settings_json() {
        let bus_raw = include_str!("../../../read-data/camera-bus.json");
        let bus_cfg = CameraBusRootConfig::from_json_str(bus_raw).unwrap();
        assert_eq!(bus_cfg.schema, "trillion.camera-bus.v1");
        assert!(bus_cfg
            .camera_bus
            .exclude_device_patterns
            .iter()
            .any(|p| p == "OBS Virtual"));
        assert!(bus_cfg.active_providers.contains_key("eye"));

        let settings_raw = include_str!("../../../read-data/settings.json");
        let v: serde_json::Value = serde_json::from_str(settings_raw).unwrap();
        let gs: GestureSettings = serde_json::from_value(v["gestures"].clone()).unwrap();
        assert_eq!(gs.hold_frames, 4);
        assert_eq!(gs.deliberate[0].gesture, "Pointing_Up");
        let ts: TeachSettings = serde_json::from_value(v["teach"].clone()).unwrap();
        assert_eq!(ts.grid, [6, 6]);
    }

    #[test]
    fn hostile_oob_oom_nan_hooks_cancellation_cache_bmp_and_ffi_guards() {
        use crate::flows::{
            cache_folder, decode_bmp_to_bgr, lab_cells, model_file_cached, peak_rss_mb,
            saved_calibration, straighten_bgr,
        };
        use crate::gaze_calibrator::select_ridge_model_cancellable;
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering as AtOrd};

        // 1. Mismatched CalibrationDataset lengths refused (no OOB panic!)
        let bad_ds = CalibrationDataset {
            features: vec![vec![0.1; 34]; 5],
            targets: vec![[0.5, 0.5]; 2],
            weights: vec![1.0; 5],
            groups: vec!["g1".into(), "g2".into(), "g3".into(), "g4".into(), "g5".into()],
        };
        assert!(select_ridge_model(&bad_ds, [1728.0, 1117.0], &[]).is_err());

        // 2. Cancellation callback aborts select_ridge_model cleanly
        let mut ds = CalibrationDataset::new();
        for (i, [tx, ty]) in [[0.1, 0.1], [0.9, 0.1], [0.1, 0.9], [0.9, 0.9]].iter().enumerate() {
            let rows = vec![synthetic_feature_row(*tx, *ty, 0.0, 0.0, None); 4];
            ds.add_static(format!("g{i}"), [*tx, *ty], &rows).unwrap();
        }
        let cancelled_err =
            select_ridge_model_cancellable(&ds, [1728.0, 1117.0], &[], Some(&|| true)).unwrap_err();
        assert_eq!(cancelled_err.code_string(), "VISION_CANCELLED");

        // 3. OOM / checked_mul guards on straighten_bgr & lab_cells
        assert!(straighten_bgr(&[0u8; 12], 1_000_000, 1_000_000, None, 10, 10).is_err());
        assert!(straighten_bgr(&[0u8; 12], 2, 2, None, 1_000_000, 1_000_000).is_err());
        assert!(lab_cells(&[0u8; 12], 1_000_000, 1_000_000, 6, 6).is_err());

        // 4. NaN rejection in DeliberateGestureEngine::process_frame
        let mut eng = DeliberateGestureEngine::new(GestureSettings::default());
        let nan_hand = vec![DetectedHandGesture {
            category_name: "Pointing_Up".into(),
            score: f64::NAN,
            fingertip: [0.5, 0.5],
        }];
        assert!(eng
            .process_frame("cam-1", 100, 105, "Safari", true, &nan_hand, None)
            .is_err());
        let nan_tip = vec![DetectedHandGesture {
            category_name: "Pointing_Up".into(),
            score: 0.95,
            fingertip: [f64::INFINITY, 0.5],
        }];
        assert!(eng
            .process_frame("cam-1", 100, 105, "Safari", true, &nan_tip, None)
            .is_err());

        // 5. SharedCameraBus hardware hooks + rollback on open_device_fn failure
        let closed = Arc::new(AtomicUsize::new(0));
        let should_fail = Arc::new(AtomicBool::new(true));
        let closed_c = Arc::clone(&closed);
        let fail_c = Arc::clone(&should_fail);
        let mut bus = SharedCameraBus::new(CameraBusRootConfig::default(), vec![])
            .unwrap()
            .with_hooks(
                Some(Arc::new(|| {
                    Ok(vec![CameraDevice {
                        unique_id: "built-in-1".into(),
                        name: "MacBook Pro Camera".into(),
                        model_id: "Apple".into(),
                        is_built_in: true,
                        is_external: false,
                    }])
                })),
                Some(Arc::new(move |_dev, _cfg| {
                    if fail_c.load(AtOrd::SeqCst) {
                        Err("permission denied".into())
                    } else {
                        Ok(())
                    }
                })),
                Some(Arc::new(move |_dev| {
                    closed_c.fetch_add(1, AtOrd::SeqCst);
                })),
            );
        assert_eq!(
            bus.subscribe("eye", vec!["eye".into()], 100.0, None)
                .unwrap_err()
                .code_string(),
            "VISION_DEVICE_HOOK_ERROR"
        );
        assert_eq!(bus.subscriber_count(), 0);
        assert!(!bus.is_running());

        should_fail.store(false, AtOrd::SeqCst);
        let tok = bus.subscribe("eye", vec!["eye".into()], 200.0, None).unwrap();
        assert!(bus.is_running());
        bus.unsubscribe(&tok);
        assert_eq!(closed.load(AtOrd::SeqCst), 1);

        // 6. Disk calibration save/load + BLAKE3 atomic cache + BMP decode + RSS
        let tmp = std::env::temp_dir().join(format!(
            "device_vision_hostile_{}",
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        let disp = DisplayRect { x: 0.0, y: 0.0, width: 1000.0, height: 600.0 };
        let fit = AffineGazeFit::fit(
            vec![
                CalibrationMark { name: "a".into(), gx: 0.1, gy: 0.1, sx: 100.0, sy: 60.0, samples: 5 },
                CalibrationMark { name: "b".into(), gx: 0.9, gy: 0.1, sx: 900.0, sy: 60.0, samples: 5 },
                CalibrationMark { name: "c".into(), gx: 0.5, gy: 0.9, sx: 500.0, sy: 540.0, samples: 5 },
            ],
            disp,
        )
        .unwrap();
        let cal_path = tmp.join("gaze-cal.json");
        fit.save_calibration(&cal_path).unwrap();
        assert!(saved_calibration(&cal_path, &disp).unwrap().is_some());
        let other_disp = DisplayRect { x: 0.0, y: 0.0, width: 1440.0, height: 900.0 };
        assert!(saved_calibration(&cal_path, &other_disp).unwrap().is_none());

        let payload = b"verified-model-bytes";
        let good_hash = blake3::hash(payload).to_hex().to_string();
        assert!(model_file_cached(&tmp, "../evil.bin", &good_hash, || Ok(payload.to_vec())).is_err());
        assert!(model_file_cached(&tmp, "bad.bin", "0000", || Ok(payload.to_vec())).is_err());
        assert!(!tmp.join("bad.bin.partial").exists());
        let cached = model_file_cached(&tmp, "ok.bin", &good_hash, || Ok(payload.to_vec())).unwrap();
        assert!(cached.exists());
        assert!(!cache_folder("act-on-what-any-device-sees").as_os_str().is_empty());
        assert!(peak_rss_mb() >= 0.0);

        // Minimal valid 2x2 24-bit uncompressed BMP (row stride = 8 bytes)
        let mut bmp = vec![0u8; 54 + 16];
        bmp[0..2].copy_from_slice(b"BM");
        bmp[10..14].copy_from_slice(&54u32.to_le_bytes());
        bmp[14..18].copy_from_slice(&40u32.to_le_bytes());
        bmp[18..22].copy_from_slice(&2i32.to_le_bytes());
        bmp[22..26].copy_from_slice(&2i32.to_le_bytes());
        bmp[26..28].copy_from_slice(&1u16.to_le_bytes());
        bmp[28..30].copy_from_slice(&24u16.to_le_bytes());
        bmp[54..60].copy_from_slice(&[10, 20, 30, 40, 50, 60]);
        bmp[62..68].copy_from_slice(&[70, 80, 90, 100, 110, 120]);
        let (bgr, w, h) = decode_bmp_to_bgr(&bmp).unwrap();
        assert_eq!((w, h, bgr.len()), (2, 2, 12));
        assert_eq!(&bgr[0..3], &[70, 80, 90]); // bottom-up flipped!

        // 7. New FFI exports + null pointer safety
        unsafe {
            let p_null = device_vision_gestures_step_json(std::ptr::null());
            let s = CStr::from_ptr(p_null).to_str().unwrap().to_string();
            device_vision_free_string(p_null);
            assert!(s.contains("\"ok\":false"));

            let req = CString::new(
                json!({
                    "target_bgr": vec![240u8; 12 * 12 * 3],
                    "target_w": 12,
                    "target_h": 12,
                    "view_bgr": vec![20u8; 12 * 12 * 3],
                    "view_w": 12,
                    "view_h": 12,
                    "now_s": 1.0
                })
                .to_string(),
            )
            .unwrap();
            let p_teach = device_vision_teach_step_json(req.as_ptr());
            let s_teach = CStr::from_ptr(p_teach).to_str().unwrap().to_string();
            device_vision_free_string(p_teach);
            assert!(s_teach.contains("\"ok\":true"));
        }

        let _ = fs::remove_dir_all(&tmp);
    }
}
