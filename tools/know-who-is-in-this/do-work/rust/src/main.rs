//! CLI entrypoint for `speaker-attribution`:
//!   speaker-attribution attribute        (JSON AttributeRequest on stdin -> AttributionReceipt on stdout)
//!   speaker-attribution scrub            (JSON ScrubRequest on stdin -> ScrubReceipt on stdout)
//!   speaker-attribution scrub-file <path> [--floor 0.50] [--dry-run]
//!   speaker-attribution adapt-guard      (JSON AdaptGuardRequest on stdin -> AdaptGuardReceipt on stdout)

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io::{self, Read};
use std::path::Path;
use std::process::ExitCode;

use serde_json::Value;
use speaker_attribution::{
    attribute, check_adapt_guard, scrub_adapted, AdaptGuardRequest, AttributeRequest, ScrubRequest,
};

fn read_stdin() -> Result<String, String> {
    let mut buf = String::new();
    io::stdin()
        .read_to_string(&mut buf)
        .map_err(|e| format!("failed to read stdin: {e}"))?;
    Ok(buf)
}

fn run_scrub_file(args: &[String]) -> Result<String, String> {
    let path_str = args
        .first()
        .ok_or_else(|| "missing prints path argument".to_string())?;
    let mut floor = 0.50f64;
    let mut dry_run = false;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--floor" => {
                i += 1;
                floor = args
                    .get(i)
                    .and_then(|s| s.parse::<f64>().ok())
                    .ok_or_else(|| "invalid --floor".to_string())?;
            }
            "--dry-run" => dry_run = true,
            other => return Err(format!("unknown flag: {other}")),
        }
        i += 1;
    }

    let path = Path::new(path_str);
    let raw = fs::read_to_string(path).map_err(|e| format!("read failed: {e}"))?;
    let mut map: BTreeMap<String, Value> =
        serde_json::from_str(&raw).map_err(|e| format!("invalid json: {e}"))?;

    let mut report = serde_json::Map::new();
    let mut any_changed = false;

    for (person_id, entry) in map.iter_mut() {
        let Some(obj) = entry.as_object_mut() else {
            continue;
        };
        let Some(ec) = obj.get("enrolled_samples_count").and_then(|v| v.as_u64()) else {
            continue;
        };
        let Some(samples_val) = obj.get("samples").and_then(|v| v.as_array()) else {
            continue;
        };
        let samples: Vec<Vec<f64>> = samples_val
            .iter()
            .filter_map(|row| {
                row.as_array()
                    .map(|arr| arr.iter().filter_map(|n| n.as_f64()).collect())
            })
            .collect();
        if samples.len() <= ec as usize {
            continue;
        }
        let receipt = scrub_adapted(&ScrubRequest {
            samples,
            enrolled_samples_count: ec as usize,
            adapt_guard_floor: floor,
        });
        if receipt.changed {
            any_changed = true;
            obj.insert(
                "samples".to_string(),
                serde_json::to_value(&receipt.kept_samples).map_err(|e| e.to_string())?,
            );
            report.insert(
                person_id.clone(),
                serde_json::json!({
                    "enrolled_samples_count": receipt.enrolled_samples_count,
                    "kept_count": receipt.kept_count,
                    "removed_indices": receipt.removed_indices,
                    "removed_scores": receipt.removed_scores,
                }),
            );
        }
    }

    if any_changed && !dry_run {
        let parent = path.parent().unwrap_or_else(|| Path::new("."));
        let tmp = parent.join(format!(".voice-print-scrub-{}.tmp", std::process::id()));
        let serialized = serde_json::to_string(&map).map_err(|e| e.to_string())?;
        fs::write(&tmp, serialized).map_err(|e| format!("write tmp failed: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
        }
        fs::rename(&tmp, path).map_err(|e| format!("atomic rename failed: {e}"))?;
    }

    serde_json::to_string(&serde_json::json!({
        "ok": true,
        "changed": any_changed,
        "dry_run": dry_run,
        "floor": floor,
        "scrubbed": report,
    }))
    .map_err(|e| e.to_string())
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    let res: Result<String, String> = match args.first().map(|s| s.as_str()) {
        Some("attribute") => read_stdin().and_then(|s| {
            let req: AttributeRequest =
                serde_json::from_str(&s).map_err(|e| format!("invalid AttributeRequest: {e}"))?;
            serde_json::to_string(&attribute(&req)).map_err(|e| e.to_string())
        }),
        Some("scrub") => read_stdin().and_then(|s| {
            let req: ScrubRequest =
                serde_json::from_str(&s).map_err(|e| format!("invalid ScrubRequest: {e}"))?;
            serde_json::to_string(&scrub_adapted(&req)).map_err(|e| e.to_string())
        }),
        Some("scrub-file") => run_scrub_file(&args[1..]),
        Some("adapt-guard") => read_stdin().and_then(|s| {
            let req: AdaptGuardRequest =
                serde_json::from_str(&s).map_err(|e| format!("invalid AdaptGuardRequest: {e}"))?;
            serde_json::to_string(&check_adapt_guard(&req)).map_err(|e| e.to_string())
        }),
        _ => Err("Usage: speaker-attribution <attribute | scrub | scrub-file PATH | adapt-guard>".to_string()),
    };

    match res {
        Ok(out) => {
            println!("{out}");
            ExitCode::SUCCESS
        }
        Err(err) => {
            eprintln!("speaker-attribution: {err}");
            ExitCode::from(2)
        }
    }
}
