//! CLI & benchmark runner for `step-log-engine`:
//!   step-log-engine bench
//!   step-log-engine append-step      (JSON stdin -> JSON stdout)
//!   step-log-engine read-day         (JSON stdin -> JSON stdout)
//!   step-log-engine event-append     (JSON stdin -> JSON stdout)
//!   step-log-engine event-load       (JSON stdin -> JSON stdout)
//!   step-log-engine reduce-presence  (JSON stdin -> JSON stdout)

use serde_json::{json, Map, Value};
use std::env;
use std::hint::black_box;
use std::io::{self, Read};
use std::process::ExitCode;
use std::time::Instant;
use step_log_engine::{
    append_event, append_ndjson_value, load_events, read_step_day, reduce_presence,
    AppendStepRequest, EventAppendRequest, EventLoadRequest, PresencePolicy,
    PresenceReduceRequest, ReadDayRequest,
};

fn read_stdin() -> Result<String, String> {
    let mut raw = String::new();
    io::stdin()
        .read_to_string(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    Ok(raw)
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn run_bench() {
    let policy: PresencePolicy =
        serde_json::from_str(include_str!("../../../read-data/presence-policy.json"))
            .expect("presence-policy.json parses");

    // 1. Presence reducer bench (200 actors: active + dissolving + stale + anonymous)
    let mut existing: Vec<Map<String, Value>> = Vec::with_capacity(150);
    let mut incoming: Vec<Map<String, Value>> = Vec::with_capacity(80);
    for i in 0..150 {
        let ts = if i % 10 == 0 {
            700.0
        } else if i % 7 == 0 {
            870.0
        } else {
            980.0
        };
        existing.push(
            json!({
                "id": format!("present:actor-{i:03}"),
                "name": format!("Actor{i}"),
                "voice": "af_nova",
                "provider": "claude",
                "source": "socket",
                "updated_at": ts
            })
            .as_object()
            .unwrap()
            .clone(),
        );
    }
    for i in 0..80 {
        let name = if i % 8 == 0 {
            format!("mcp_{i:08x}")
        } else {
            format!("Actor{i}")
        };
        incoming.push(
            json!({
                "id": format!("present:actor-{i:03}"),
                "name": name,
                "working_on": "hot-loop",
                "updated_at": 999.0
            })
            .as_object()
            .unwrap()
            .clone(),
        );
    }

    let req = PresenceReduceRequest {
        now: 1000.0,
        policy,
        existing,
        incoming,
    };

    for _ in 0..50 {
        black_box(reduce_presence(&req));
    }

    let pres_iters = 2_000usize;
    let mut pres_us = Vec::with_capacity(pres_iters);
    for _ in 0..pres_iters {
        let t0 = Instant::now();
        black_box(reduce_presence(&req));
        pres_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    pres_us.sort_by(|a, b| a.total_cmp(b));

    // 2. NDJSON step-log append & 500-row read bench in a temp file
    let tmp = std::env::temp_dir().join(format!("step-log-bench-{}.jsonl", std::process::id()));
    let tmp_str = tmp.to_string_lossy().to_string();
    let _ = std::fs::remove_file(&tmp);

    let mut append_us = Vec::with_capacity(500);
    for i in 0..500 {
        let row = json!({
            "at": "2026-12-19T12:00:00.000-06:00",
            "day": "2026-12-19",
            "agent": "Neon",
            "step": format!("click {i} 200"),
            "point": [i, 200],
            "outcome": "done",
            "error": "",
            "reason": "bench"
        });
        let t0 = Instant::now();
        black_box(append_ndjson_value(&tmp_str, &row).unwrap());
        append_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    append_us.sort_by(|a, b| a.total_cmp(b));

    let read_req = ReadDayRequest {
        path: tmp_str.clone(),
        day: "2026-12-19".into(),
        default_outcome: "done".into(),
    };
    let read_iters = 200usize;
    let mut read_us = Vec::with_capacity(read_iters);
    for _ in 0..read_iters {
        let t0 = Instant::now();
        let r = read_step_day(&read_req).unwrap();
        black_box(r.rows.len());
        read_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    read_us.sort_by(|a, b| a.total_cmp(b));
    let _ = std::fs::remove_file(&tmp);

    println!(
        "{{\"ok\":true,\"crate\":\"step-log-engine\",\"presence_actors\":150,\"presence_p50_us\":{:.3},\"presence_p95_us\":{:.3},\"presence_p99_us\":{:.3},\"ndjson_append_p50_us\":{:.3},\"ndjson_append_p95_us\":{:.3},\"ndjson_read500_p50_us\":{:.3},\"ndjson_read500_p95_us\":{:.3}}}",
        percentile(&pres_us, 0.50),
        percentile(&pres_us, 0.95),
        percentile(&pres_us, 0.99),
        percentile(&append_us, 0.50),
        percentile(&append_us, 0.95),
        percentile(&read_us, 0.50),
        percentile(&read_us, 0.95),
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("bench") => {
            run_bench();
            ExitCode::SUCCESS
        }
        Some("append-step") => match read_stdin().and_then(|raw| {
            let req: AppendStepRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let bytes_written = append_ndjson_value(&req.path, &req.row)?;
            serde_json::to_string(&json!({"ok": true, "bytes_written": bytes_written}))
                .map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("step-log-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("read-day") => match read_stdin().and_then(|raw| {
            let req: ReadDayRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&read_step_day(&req)?).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("step-log-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("event-append") => match read_stdin().and_then(|raw| {
            let req: EventAppendRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&append_event(&req)?).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("step-log-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("event-load") => match read_stdin().and_then(|raw| {
            let req: EventLoadRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&load_events(&req)?).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("step-log-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("reduce-presence") => match read_stdin().and_then(|raw| {
            let req: PresenceReduceRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&reduce_presence(&req)).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("step-log-engine: {e}");
                ExitCode::from(2)
            }
        },
        _ => {
            eprintln!("usage: step-log-engine <bench|append-step|read-day|event-append|event-load|reduce-presence>");
            ExitCode::from(2)
        }
    }
}
