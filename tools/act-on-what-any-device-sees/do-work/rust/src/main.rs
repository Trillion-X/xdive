//! CLI runner for `device-vision-engine`:
//!   device-vision-engine select-camera < req.json
//!   device-vision-engine extract-34 < req.json
//!   device-vision-engine fit-ridge < req.json
//!   device-vision-engine predict-ridge < req.json
//!   device-vision-engine score-clip < req.json

use device_vision_engine::camera_bus::select_safe_camera;
use device_vision_engine::gaze_calibrator::{extract_34_features, select_ridge_model, RidgeGazeModel};
use device_vision_engine::{
    eval_score_clip, Extract34Request, FitRidgeRequest, PredictRidgeRequest, ScoreClipRequest,
    SelectSafeCameraRequest,
};
use serde_json::json;
use std::env;
use std::io::{self, Read};
use std::process::ExitCode;

fn read_stdin() -> Result<String, String> {
    let mut buf = String::new();
    io::stdin()
        .read_to_string(&mut buf)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    Ok(buf)
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    let res: Result<String, String> = match args.first().map(|s| s.as_str()) {
        Some("select-camera") => read_stdin().and_then(|raw| {
            let req: SelectSafeCameraRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            req.config.camera_bus.validate().map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "camera": select_safe_camera(&req.devices, &req.config) }).to_string())
        }),
        Some("extract-34") => read_stdin().and_then(|raw| {
            let req: Extract34Request =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let meas = extract_34_features(
                &req.landmarks,
                &req.blendshapes,
                &req.transform_matrix,
                req.frame_width,
                req.frame_height,
                req.timestamp_ms,
                req.luma,
            )
            .map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "measurement": meas }).to_string())
        }),
        Some("fit-ridge") => read_stdin().and_then(|raw| {
            let req: FitRidgeRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let (model, err_px) = select_ridge_model(&req.dataset, req.screen_size, &req.alphas)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "cv_error_px": err_px, "model": model.to_json_value() }).to_string())
        }),
        Some("predict-ridge") => read_stdin().and_then(|raw| {
            let req: PredictRidgeRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let model = RidgeGazeModel::from_json_value(&req.model).map_err(|e| e.to_string())?;
            let [x, y] = model.predict(&req.feature_row).map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "x": x, "y": y }).to_string())
        }),
        Some("score-clip") => read_stdin().and_then(|raw| {
            let req: ScoreClipRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let cls = eval_score_clip(&req).map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "classification": cls }).to_string())
        }),
        _ => Err("usage: device-vision-engine <select-camera|extract-34|fit-ridge|predict-ridge|score-clip>".into()),
    };
    match res {
        Ok(out) => {
            println!("{out}");
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("device-vision-engine: {e}");
            ExitCode::from(2)
        }
    }
}
