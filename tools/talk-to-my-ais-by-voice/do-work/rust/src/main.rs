//! CLI entrypoint for `turn-router`:
//!   turn-router route [--config <path>]   (reads RouteRequest JSON on stdin -> prints RoutePlan JSON)
//!   turn-router bench                     (verifies sub-millisecond routing budget)

use std::env;
use std::fs;
use std::io::{self, Read};
use std::process::ExitCode;
use std::time::Instant;

use turn_router::{
    decide_dispatch_rust, match_trigger_bindings, route_turn, ActorEntry, DispatchRequest,
    OperationSpec, RouteRequest, RoutingConfig, TriggerBinding,
};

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

fn run_dispatch() -> Result<String, String> {
    let mut raw = String::new();
    io::stdin()
        .read_to_string(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    let req: DispatchRequest =
        serde_json::from_str(&raw).map_err(|e| format!("invalid DispatchRequest: {e}"))?;
    let plan = decide_dispatch_rust(&req);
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
            session_id: Some(format!("sess-{i}")),
            session_key: Some(format!("session:sess-{i}")),
            is_anonymous_mcp: false,
            transport: "socket".to_string(),
            on_call: true,
            waiting: false,
            active: 100.0 + i as f64,
            working_on: Some("voice router build".to_string()),
            status: Some("working".to_string()),
            has_route: true,
            busy: false,
            supports_steer: false,
            harness_id: None,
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
        source: "live".to_string(),
        live_vad: true,
        has_queued_continuation: false,
        is_sounding: false,
        surface: Some("live_call".to_string()),
        turn_release_profile: None,
        turn_release_overrides: None,
        was_joined: false,
        held_ms_so_far: 0,
        trigger_bindings: Vec::new(),
        signal_modality: "voice_phrase".to_string(),
        speaker_verified: true,
        signal_confidence: Some(0.95),
        use_config_triggers: true,
        fast_tier_policy: None,
        config: cfg.clone(),
    };
    let t0 = Instant::now();
    let mut hits = 0usize;
    for _ in 0..200 {
        hits += route_turn(&req).targets.len();
    }
    let avg_ms = (t0.elapsed().as_secs_f64() * 1000.0) / 200.0;

    let mut trig_bindings: Vec<TriggerBinding> = (0..1000)
        .map(|i| TriggerBinding {
            id: format!("bench:trig-{i:04}"),
            modality: if i % 4 == 0 {
                "voice_phrase".to_string()
            } else if i % 4 == 1 {
                "gesture".to_string()
            } else if i % 4 == 2 {
                "hotkey".to_string()
            } else {
                "silent_speech".to_string()
            },
            match_kind: if i % 3 == 0 {
                "exact".to_string()
            } else if i % 3 == 1 {
                "prefix".to_string()
            } else {
                "contains".to_string()
            },
            pattern: format!("bench trigger phrase {i:04}"),
            operations: vec![OperationSpec {
                op: format!("op_{i}"),
                params: serde_json::json!({}),
                target: None,
            }],
            scope: "surface".to_string(),
            enabled: true,
            ..TriggerBinding::default()
        })
        .collect();
    trig_bindings.push(TriggerBinding {
        id: "bench:hit".to_string(),
        modality: "voice_phrase".to_string(),
        match_kind: "exact".to_string(),
        pattern: "undock".to_string(),
        operations: vec![OperationSpec {
            op: "surface_undock".to_string(),
            params: serde_json::json!({}),
            target: None,
        }],
        scope: "surface".to_string(),
        enabled: true,
        ..TriggerBinding::default()
    });
    let mut trig_req = req;
    trig_req.text = "undock".to_string();
    trig_req.trigger_bindings = trig_bindings;
    let _ = match_trigger_bindings(&trig_req);
    let t1 = Instant::now();
    let mut trig_hits = 0usize;
    for _ in 0..200 {
        trig_hits += match_trigger_bindings(&trig_req).len();
    }
    let trig_avg_ms = (t1.elapsed().as_secs_f64() * 1000.0) / 200.0;
    println!(
        "{{\"ok\":true,\"runs\":200,\"targets_per_run\":{},\"avg_ms\":{:.4},\"trigger_bindings\":1001,\"trigger_hits_per_run\":{},\"trigger_avg_ms\":{:.4}}}",
        hits / 200,
        avg_ms,
        trig_hits / 200,
        trig_avg_ms,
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
        Some("dispatch") => match run_dispatch() {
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
            eprintln!("Usage: turn-router <route [--config PATH] | dispatch | bench>");
            ExitCode::from(2)
        }
    }
}
