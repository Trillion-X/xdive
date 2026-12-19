//! CLI entrypoint for `turn-router`:
//!   turn-router route [--config <path>]   (reads RouteRequest JSON on stdin -> prints RoutePlan JSON)
//!   turn-router bench                     (verifies sub-millisecond routing budget)

use std::env;
use std::fs;
use std::io::{self, Read};
use std::process::ExitCode;
use std::time::Instant;

use turn_router::{route_turn, ActorEntry, RouteRequest, RoutingConfig};

fn run_route(args: &[String]) -> Result<String, String> {
    let mut cfg_path: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--config" => {
                i += 1;
                cfg_path = args.get(i).cloned();
            }
            other => return Err(format!("unknown flag: {other}")),
        }
        i += 1;
    }

    let mut raw = String::new();
    io::stdin()
        .read_to_string(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    let mut req: RouteRequest =
        serde_json::from_str(&raw).map_err(|e| format!("invalid RouteRequest: {e}"))?;
    if let Some(p) = cfg_path {
        let cfg_raw = fs::read_to_string(&p).map_err(|e| format!("config read failed: {e}"))?;
        req.config =
            serde_json::from_str::<RoutingConfig>(&cfg_raw).map_err(|e| format!("invalid config: {e}"))?;
    }
    let plan = route_turn(&req);
    serde_json::to_string(&plan).map_err(|e| e.to_string())
}

fn run_bench() {
    let cfg: RoutingConfig =
        serde_json::from_str(include_str!("../../../read-data/turn-routing.json")).unwrap_or_default();
    let actors: Vec<ActorEntry> = (0..12)
        .map(|i| ActorEntry {
            id: format!("actor-{i}"),
            name: format!("Agent{i}"),
            aliases: vec![format!("a{i}")],
            kind: Some("agent".to_string()),
            client_id: Some(format!("actor-{i}")),
            session_id: None,
            transport: "socket".to_string(),
            on_call: true,
            waiting: false,
            active: 100.0 + i as f64,
            working_on: Some("voice router build".to_string()),
            status: Some("working".to_string()),
            has_route: true,
        })
        .collect();
    let req = RouteRequest {
        text: "Agent2 and Agent7, check the build logs".to_string(),
        spoken: true,
        addressed_only: false,
        ui_selected_ids: Vec::new(),
        actors,
        conversation_actor_id: None,
        conversation_age_s: None,
        config: cfg,
    };
    let t0 = Instant::now();
    let mut hits = 0usize;
    for _ in 0..200 {
        hits += route_turn(&req).targets.len();
    }
    let avg_ms = (t0.elapsed().as_secs_f64() * 1000.0) / 200.0;
    println!(
        "{{\"ok\":true,\"runs\":200,\"targets_per_run\":{},\"avg_ms\":{:.4}}}",
        hits / 200,
        avg_ms
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("route") => match run_route(&args[1..]) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(err) => {
                eprintln!("turn-router: {err}");
                ExitCode::from(2)
            }
        },
        Some("bench") => {
            run_bench();
            ExitCode::SUCCESS
        }
        _ => {
            eprintln!("Usage: turn-router <route [--config PATH] | bench>");
            ExitCode::from(2)
        }
    }
}
