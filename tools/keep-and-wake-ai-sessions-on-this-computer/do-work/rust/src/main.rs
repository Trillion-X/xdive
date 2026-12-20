//! CLI & micro-benchmark runner for `wake-hearing-engine`:
//!   wake-hearing-engine mailbox  (JSON stdin -> JSON stdout)
//!   wake-hearing-engine hearing  (JSON stdin -> JSON stdout)
//!   wake-hearing-engine bench    (sub-millisecond latency benchmark)

use serde_json::{json, Value};
use std::env;
use std::hint::black_box;
use std::io::{self, Read};
use std::process::ExitCode;
use std::time::Instant;
use wake_hearing_engine::hearing::{handle_hearing_op_in, RosterStore};
use wake_hearing_engine::mailbox::{handle_mailbox_op_in, MailboxRegistry};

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
    let iters = 5_000usize;
    let mut reg = MailboxRegistry::new();
    let mut mailbox_us = Vec::with_capacity(iters);
    for i in 0..iters {
        let req = json!({
            "op": "enqueue_or_dispatch",
            "chat": format!("worker-{}", i % 64),
            "words": "check build and tests",
            "argv": ["bin", "send"],
            "now_ms": (i as i64) * 10
        });
        let t0 = Instant::now();
        black_box(handle_mailbox_op_in(&mut reg, &req));
        mailbox_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    mailbox_us.sort_by(|a, b| a.total_cmp(b));

    let mut store = RosterStore::default();
    let listeners: Vec<Value> = (0..32)
        .map(|i| {
            json!({
                "client": format!("conn-{i}#worker-{i}"),
                "chosen": format!("Worker{i}"),
                "kind": "cli",
                "active": 1000.0 + (i as f64),
                "listens": true,
                "waiting": if i % 4 == 0 { 1 } else { 0 },
                "present": 1,
                "where": {"SESSION_ID": format!("sess-{i}")}
            })
        })
        .collect();
    let hearing_req = json!({
        "op": "select_targets_for_utterance",
        "text": "Worker17, run the integration suite",
        "now_s": 1050.0,
        "listeners": listeners,
        "multi_target": true,
        "dedupe_shared_threads": true
    });
    let mut hearing_us = Vec::with_capacity(iters);
    for _ in 0..iters {
        let t0 = Instant::now();
        black_box(handle_hearing_op_in(&mut store, &hearing_req));
        hearing_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    hearing_us.sort_by(|a, b| a.total_cmp(b));

    println!(
        "{}",
        json!({
            "ok": true,
            "crate": "wake-hearing-engine",
            "iterations": iters,
            "mailbox_p50_us": (percentile(&mailbox_us, 0.50) * 100.0).round() / 100.0,
            "mailbox_p95_us": (percentile(&mailbox_us, 0.95) * 100.0).round() / 100.0,
            "hearing_p50_us": (percentile(&hearing_us, 0.50) * 100.0).round() / 100.0,
            "hearing_p95_us": (percentile(&hearing_us, 0.95) * 100.0).round() / 100.0,
        })
    );
}

fn run_ops_stream<F>(raw: &str, mut exec: F) -> Result<String, String>
where
    F: FnMut(&Value) -> Value,
{
    let val: Value = serde_json::from_str(raw).map_err(|e| format!("invalid json: {e}"))?;
    let out = if let Some(arr) = val.as_array() {
        Value::Array(arr.iter().map(&mut exec).collect())
    } else {
        exec(&val)
    };
    serde_json::to_string(&out).map_err(|e| e.to_string())
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("bench") => {
            run_bench();
            ExitCode::SUCCESS
        }
        Some("mailbox") => {
            let mut reg = MailboxRegistry::new();
            match read_stdin().and_then(|raw| run_ops_stream(&raw, |req| handle_mailbox_op_in(&mut reg, req))) {
                Ok(out) => {
                    println!("{out}");
                    ExitCode::SUCCESS
                }
                Err(e) => {
                    eprintln!("wake-hearing-engine: {e}");
                    ExitCode::from(2)
                }
            }
        }
        Some("hearing") => {
            let mut store = RosterStore::default();
            match read_stdin().and_then(|raw| run_ops_stream(&raw, |req| handle_hearing_op_in(&mut store, req))) {
                Ok(out) => {
                    println!("{out}");
                    ExitCode::SUCCESS
                }
                Err(e) => {
                    eprintln!("wake-hearing-engine: {e}");
                    ExitCode::from(2)
                }
            }
        }
        _ => {
            eprintln!("usage: wake-hearing-engine <mailbox|hearing|bench>");
            ExitCode::from(2)
        }
    }
}
