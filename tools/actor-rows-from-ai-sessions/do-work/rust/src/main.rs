//! CLI entrypoint for `actor-discovery`:
//!   actor-discovery discover-agy  (reads DiscoverAgyRequest JSON on stdin -> prints JSON)
//!   actor-discovery filter-procs  (reads FilterProcsRequest JSON on stdin -> prints JSON)
//!   actor-discovery doing         (what every AI is doing now; {"about": "<id>"} on stdin for exactly one)
//!   actor-discovery say           (steps as JSON lines on stdin: {"kind","tool","command","file"} -> the words people read)
//!   actor-discovery record <id> [letters]  (how much stands in one chat's own record and how long it took; never its words)
//!   actor-discovery bench         (benchmarks live or synthetic full scan against < 5 ms budget)

use actor_discovery::doing::{answer, DoingRequest, Step, Words};
use actor_discovery::record::record;
use actor_discovery::{
    discover_antigravity_actors, filter_process_actors, DiscoverAgyRequest, FilterProcsRequest,
};
use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io::{self, Read};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Instant;

fn read_stdin() -> Result<String, String> {
    let mut raw = String::new();
    io::stdin()
        .read_to_string(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    Ok(raw)
}

fn run_bench(root_arg: Option<&str>) {
    let root = if let Some(p) = root_arg {
        PathBuf::from(p)
    } else if let Ok(home) = env::var("HOME") {
        PathBuf::from(home)
            .join(".t3")
            .join("userdata")
            .join("providers")
            .join("antigravity")
    } else {
        PathBuf::from("/tmp")
    };

    let req = DiscoverAgyRequest {
        roots: vec![root.to_string_lossy().to_string()],
        wall_now: None,
        mono_now: None,
        active_window_s: 180.0,
        working_window_s: 90.0,
        idle_inline_window_s: None,
        idle_drawer_window_s: None,
        parent_tail_bytes: 1_048_576,
    };

    // Warm up OS dentry cache once, then measure 20 full scans
    let first = discover_antigravity_actors(&req);
    let runs = 20usize;
    let t0 = Instant::now();
    let mut last_count = 0usize;
    let mut scanned = 0usize;
    for _ in 0..runs {
        let r = discover_antigravity_actors(&req);
        last_count = r.actors.len();
        scanned = r.scanned_conversations;
    }
    let avg_ms = (t0.elapsed().as_secs_f64() * 1000.0) / (runs as f64);
    let t1 = Instant::now();
    for _ in 0..runs {
        answer("{}");
    }
    let doing_ms = (t1.elapsed().as_secs_f64() * 1000.0) / (runs as f64);
    println!(
        "{{\"ok\":true,\"doing_avg_ms\":{doing_ms:.3},\"root\":{},\"root_exists\":{},\"runs\":{runs},\"scanned_conversations\":{scanned},\"active_actors\":{last_count},\"cold_ms\":{:.4},\"warm_avg_ms\":{avg_ms:.4}}}",
        serde_json::to_string(&root.to_string_lossy()).unwrap_or_else(|_| "\"\"".into()),
        fs::metadata(&root).is_ok(),
        (first.elapsed_us as f64) / 1000.0,
    );
}

/// Asks three times: from nothing, once more, and for what is new since. Counts and times only: the words are private.
fn run_record(id: &str, letters: usize) -> Option<serde_json::Value> {
    let req = DoingRequest::default();
    let timed = |since: Option<&str>| {
        let began = Instant::now();
        let found = record(&req, id, letters, since);
        found.map(|found| (found, began.elapsed().as_secs_f64() * 1000.0))
    };
    let (first, first_ms) = timed(None)?;
    let (_, again_ms) = timed(None)?;
    let (since, since_ms) = timed(Some(&first.mark))?;
    let mut lines = BTreeMap::new();
    for line in &first.lines {
        *lines.entry(line.whose.as_str()).or_insert(0) += 1;
    }
    let taken: usize = first.lines.iter().map(|line| line.text.chars().count()).sum();
    Some(serde_json::json!({ "program": first.program, "lines": lines, "letters": taken, "cut": first.cut, "first_ms": first_ms, "again_ms": again_ms, "since_ms": since_ms, "new_since": since.lines.len(), "anew": since.anew }))
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("discover-agy") => match read_stdin().and_then(|raw| {
            let req: DiscoverAgyRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&discover_antigravity_actors(&req)).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("actor-discovery: {e}");
                ExitCode::from(2)
            }
        },
        Some("filter-procs") => match read_stdin().and_then(|raw| {
            let req: FilterProcsRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let actors = filter_process_actors(&req);
            let active_strip: Vec<_> = actors
                .iter()
                .filter(|a| a.active_strip && !a.is_idle_zombie)
                .collect();
            serde_json::to_string(&serde_json::json!({
                "actors": actors,
                "active_strip": active_strip,
            }))
            .map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("actor-discovery: {e}");
                ExitCode::from(2)
            }
        },
        Some("doing") => {
            let raw = read_stdin().unwrap_or_default();
            println!("{}", answer(if raw.trim().is_empty() { "{}" } else { &raw }));
            ExitCode::SUCCESS
        }
        Some("say") => {
            let words = Words::shipped();
            for line in read_stdin().unwrap_or_default().lines() {
                match serde_json::from_str::<Step>(line) {
                    Ok(step) => println!("{}", words.reads(&step)),
                    Err(e) => eprintln!("actor-discovery: {e}"),
                }
            }
            ExitCode::SUCCESS
        }
        Some("record") => match args.get(1).and_then(|id| run_record(id, args.get(2).and_then(|n| n.parse().ok()).unwrap_or(54_000))) {
            Some(counts) => {
                println!("{counts}");
                ExitCode::SUCCESS
            }
            None => {
                eprintln!("actor-discovery: no such record");
                ExitCode::from(1)
            }
        },
        Some("bench") => {
            run_bench(args.get(1).map(|s| s.as_str()));
            ExitCode::SUCCESS
        }
        _ => {
            eprintln!("Usage: actor-discovery <doing | say | record ID [LETTERS] | discover-agy | filter-procs | bench [ROOT]>");
            ExitCode::from(2)
        }
    }
}
