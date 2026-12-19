//! CLI entrypoint for `seat-assigner`:
//!   seat-assigner <assign | reconcile | generate-name | avatar-seed | bench>

use indexmap::IndexMap;
use seat_assigner::{
    assign_seat, avatar_seed_for, generate_call_name, reconcile_seats, AssignRequest, NameFavorite,
    VoiceSpec,
};
use serde_json::{Map, Value};
use std::collections::HashSet;
use std::env;
use std::io::{self, Read};
use std::process::ExitCode;
use std::time::Instant;

fn read_stdin() -> Result<String, String> {
    let mut raw = String::new();
    io::stdin()
        .read_to_string(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    Ok(raw)
}

fn run_bench() {
    let voices = vec![
        VoiceSpec { id: "v1".into(), sex: Some("female".into()) },
        VoiceSpec { id: "v2".into(), sex: Some("female".into()) },
        VoiceSpec { id: "v3".into(), sex: Some("male".into()) },
        VoiceSpec { id: "v4".into(), sex: Some("male".into()) },
    ];
    let favorites = vec![
        NameFavorite { name: "Lisa".into(), sex: Some("female".into()) },
        NameFavorite { name: "Robbie".into(), sex: Some("male".into()) },
    ];

    let runs = 500usize;
    let t0 = Instant::now();
    let mut taken: HashSet<String> = HashSet::new();
    for i in 0..runs {
        let key = format!("session:bench-{i:04}");
        let name = generate_call_name(&key, &taken, "agent session 15bit");
        let _seed = avatar_seed_for(&key);
        taken.insert(name.to_lowercase());
    }
    let gen_avg_ms = (t0.elapsed().as_secs_f64() * 1000.0) / (runs as f64);

    let mut seats: IndexMap<String, Map<String, Value>> = IndexMap::new();
    let t1 = Instant::now();
    for i in 0..200 {
        let res = assign_seat(AssignRequest {
            key: format!("session:seat-{i:04}"),
            seats: seats.clone(),
            names: favorites.clone(),
            voices: voices.clone(),
            live: vec![],
            provider: "antigravity".into(),
            ..AssignRequest::default()
        });
        seats.insert(res.canonical_key, res.seat);
    }
    let assign_avg_ms = (t1.elapsed().as_secs_f64() * 1000.0) / 200.0;
    println!(
        "{{\"ok\":true,\"gen_runs\":{runs},\"gen_avg_ms\":{gen_avg_ms:.5},\"assign_runs\":200,\"assign_avg_ms\":{assign_avg_ms:.5}}}"
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("assign") => match read_stdin().and_then(|raw| {
            let req: AssignRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid AssignRequest: {e}"))?;
            serde_json::to_string(&assign_seat(req)).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("seat-assigner: {e}");
                ExitCode::from(2)
            }
        },
        Some("reconcile") => match read_stdin().and_then(|raw| {
            let seats: IndexMap<String, Map<String, Value>> =
                serde_json::from_str(&raw).map_err(|e| format!("invalid seats map: {e}"))?;
            let (out_seats, changed) = reconcile_seats(seats);
            serde_json::to_string(&serde_json::json!({ "seats": out_seats, "changed": changed }))
                .map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("seat-assigner: {e}");
                ExitCode::from(2)
            }
        },
        Some("avatar-seed") => {
            let key = args.get(1).cloned().unwrap_or_default();
            println!("{{\"avatar_seed\":\"{}\"}}", avatar_seed_for(&key));
            ExitCode::SUCCESS
        }
        Some("bench") => {
            run_bench();
            ExitCode::SUCCESS
        }
        _ => {
            eprintln!("Usage: seat-assigner <assign | reconcile | avatar-seed KEY | bench>");
            ExitCode::from(2)
        }
    }
}
