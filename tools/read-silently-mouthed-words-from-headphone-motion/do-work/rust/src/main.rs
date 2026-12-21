//! CLI runner for `silent-speech-engine`:
//!   silent-speech-engine train-prototype < req.json
//!   silent-speech-engine classify-prototype < req.json
//!   silent-speech-engine readback-table < req.json
//!   silent-speech-engine train-dtw < req.json
//!   silent-speech-engine classify-dtw < req.json

use serde_json::json;
use silent_speech_engine::{
    build_readback_table, train_dtw_knn, train_word_session, ClassifyDtwRequest,
    ClassifyPrototypeRequest, DtwKnnModel, ReadbackTableRequest, TrainDtwRequest,
    TrainPrototypeRequest,
};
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
        Some("train-prototype") => read_stdin().and_then(|raw| {
            let req: TrainPrototypeRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let model = train_word_session(&req.takes, &req.policy, &req.settings, req.enforce_minimums)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "model": model.to_json_value() }).to_string())
        }),
        Some("classify-prototype") => read_stdin().and_then(|raw| {
            let req: ClassifyPrototypeRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            req.model.validate().map_err(|e| e.to_string())?;
            let dec = req
                .model
                .read_take(&req.samples, &req.loc, &req.settings)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "decision": dec }).to_string())
        }),
        Some("readback-table") => read_stdin().and_then(|raw| {
            let req: ReadbackTableRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let tbl = build_readback_table(&req.model, &req.held_out_takes, &req.settings)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "readback": tbl }).to_string())
        }),
        Some("train-dtw") => read_stdin().and_then(|raw| {
            let req: TrainDtwRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let model = train_dtw_knn(&req.takes, req.options, req.words, req.settings)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "model": model.to_json_value() }).to_string())
        }),
        Some("classify-dtw") => read_stdin().and_then(|raw| {
            let req: ClassifyDtwRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let model =
                DtwKnnModel::from_json_value(&req.model, req.settings).map_err(|e| e.to_string())?;
            let res = model
                .read(&req.samples, &req.loc)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "ok": true, "classification": res }).to_string())
        }),
        _ => Err(
            "usage: silent-speech-engine <train-prototype|classify-prototype|readback-table|train-dtw|classify-dtw>"
                .into(),
        ),
    };
    match res {
        Ok(out) => {
            println!("{out}");
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("silent-speech-engine: {e}");
            ExitCode::from(2)
        }
    }
}
