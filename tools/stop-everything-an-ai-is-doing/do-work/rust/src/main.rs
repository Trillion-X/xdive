//! CLI runner for `stop-ai-engine`:
//!   stop-ai-engine kill-switch < stdin.json
//!   stop-ai-engine hub-batch   < stdin.json

use std::env;
use std::io::{self, Read};
use std::process::ExitCode;
use stop_ai_engine::{
    eval_hub_batch, eval_kill_switch_batch, HubBatchRequest, KillSwitchEvalRequest,
};

fn read_stdin() -> Result<String, String> {
    let mut buf = String::new();
    io::stdin()
        .read_to_string(&mut buf)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    Ok(buf)
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("kill-switch") => match read_stdin().and_then(|raw| {
            let req: KillSwitchEvalRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            eval_kill_switch_batch(&req)
                .map(|v| v.to_string())
                .map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("stop-ai-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("hub-batch") => match read_stdin().and_then(|raw| {
            let req: HubBatchRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            eval_hub_batch(&req)
                .map(|v| v.to_string())
                .map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("stop-ai-engine: {e}");
                ExitCode::from(2)
            }
        },
        _ => {
            eprintln!("usage: stop-ai-engine <kill-switch|hub-batch>");
            ExitCode::from(2)
        }
    }
}
