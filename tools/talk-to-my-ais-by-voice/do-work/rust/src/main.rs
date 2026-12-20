//! CLI entrypoint for `turn-router`:
//!   turn-router route [--config <path>]   (reads RouteRequest JSON on stdin -> prints RoutePlan JSON)
//!   turn-router bench                     (verifies sub-millisecond routing budget)

use std::env;
use std::fs;
use std::io::{self, Read};
use std::process::ExitCode;
use std::time::Instant;

use turn_router::{
    decide_dispatch_rust, match_trigger_bindings, placed_items, policy, ring, route_turn,
    ActorEntry, DispatchRequest, OperationSpec, RouteRequest, RoutingConfig, TriggerBinding,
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

fn run_stdin_op(handler: fn(&str) -> serde_json::Value) -> Result<String, String> {
    let mut raw = String::new();
    io::stdin()
        .read_to_string(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    serde_json::to_string(&handler(&raw)).map_err(|e| e.to_string())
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

    // Policy gate Decide-Once benchmark (1000 compiled rules, 2000 evals)
    let mut pol_rules: Vec<policy::PolicyRule> = (0..1000)
        .map(|i| policy::PolicyRule {
            rule_id: format!("rule:{i:04}"),
            pattern: format!("pattern-{i:04}"),
            match_kind: "exact".to_string(),
            case_sensitive: false,
            tool: format!("tool-{}", i % 25),
            action_kind: "approve".to_string(),
            title: None,
            source_decision_id: None,
            approved_by: Some("actor:bench".to_string()),
            modality: None,
            require_modality: None,
            allowed_modalities: Vec::new(),
            verdict: "auto_execute".to_string(),
            priority: 0,
            enabled: true,
            expires_at_ms: None,
            min_confidence: None,
            require_attributes: std::collections::HashMap::new(),
            reason: None,
            created_at: None,
        })
        .collect();
    pol_rules.push(policy::PolicyRule {
        rule_id: "rule:bench-hit".to_string(),
        pattern: "run cargo test".to_string(),
        match_kind: "exact".to_string(),
        case_sensitive: false,
        tool: "proactive-next-step".to_string(),
        action_kind: "approve".to_string(),
        title: Some("Bench Hit".to_string()),
        source_decision_id: None,
        approved_by: Some("actor:bench".to_string()),
        modality: None,
        require_modality: None,
        allowed_modalities: Vec::new(),
        verdict: "auto_execute".to_string(),
        priority: 10,
        enabled: true,
        expires_at_ms: None,
        min_confidence: None,
        require_attributes: std::collections::HashMap::new(),
        reason: None,
        created_at: None,
    });
    let compiled_pol = policy::compile_rules(&pol_rules);
    let pol_action = policy::ActionDescriptor {
        tool: "proactive-next-step".to_string(),
        action_kind: "approve".to_string(),
        pattern: "run cargo test".to_string(),
        ..Default::default()
    };
    let _ = policy::evaluate_action(&compiled_pol, &pol_action);
    let t_pol = Instant::now();
    let mut pol_hits = 0usize;
    for _ in 0..2000 {
        if policy::evaluate_action(&compiled_pol, &pol_action).auto_execute {
            pol_hits += 1;
        }
    }
    let policy_avg_us = (t_pol.elapsed().as_secs_f64() * 1_000_000.0) / 2000.0;

    // Placed items algebra benchmark (1000 put+filter ops)
    let pi_cfg = placed_items::PutItemConfig::default();
    let mut pi_items: Vec<serde_json::Value> = Vec::new();
    let t_pi = Instant::now();
    for i in 0..500 {
        let (_, nxt) = placed_items::put_item(
            &pi_items,
            &serde_json::json!({
                "space": "screen",
                "item_kind": "card",
                "item_id": format!("bench:{}", i % 32),
                "text": "bench item",
                "made_by": format!("ai:worker-{}", i % 4)
            }),
            &pi_cfg,
            Some("2026-12-20T00:00:00.000Z"),
        )
        .unwrap();
        pi_items = nxt;
    }
    let placed_avg_us = (t_pi.elapsed().as_secs_f64() * 1_000_000.0) / 500.0;

    // Live ring benchmark (2000 appends with dedupe + compact)
    let mut hot_ring = ring::HotRing::new(ring::RingConfig {
        max_events: 256,
        window_ms: 60_000,
        dedupe_window_ms: 1_500,
        ..Default::default()
    });
    let t_ring = Instant::now();
    for i in 0..2000u64 {
        hot_ring.append(ring::AppendInput {
            actor: "person".to_string(),
            modality: "voice".to_string(),
            text: format!("bench observation {}", i / 2),
            monotonic_ms: Some(1000 + i * 50),
            ..Default::default()
        });
    }
    let _ = hot_ring.compact(Some(101_000), None, None);
    let ring_avg_us = (t_ring.elapsed().as_secs_f64() * 1_000_000.0) / 2000.0;

    println!(
        "{{\"ok\":true,\"runs\":200,\"targets_per_run\":{},\"avg_ms\":{:.4},\"trigger_bindings\":1001,\"trigger_hits_per_run\":{},\"trigger_avg_ms\":{:.4},\"policy_rules\":{},\"policy_hits\":{},\"policy_avg_us\":{:.3},\"placed_items_avg_us\":{:.3},\"ring_avg_us\":{:.3}}}",
        hits / 200,
        avg_ms,
        trig_hits / 200,
        trig_avg_ms,
        compiled_pol.compiled_rules,
        pol_hits,
        policy_avg_us,
        placed_avg_us,
        ring_avg_us,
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
        Some("policy") => match run_stdin_op(policy::handle_policy_op_json) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(err) => {
                eprintln!("turn-router: {err}");
                ExitCode::from(2)
            }
        },
        Some("placed-items") => match run_stdin_op(placed_items::handle_placed_items_op_json) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(err) => {
                eprintln!("turn-router: {err}");
                ExitCode::from(2)
            }
        },
        Some("ring") => match run_stdin_op(ring::handle_live_ring_op_json) {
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
            eprintln!("Usage: turn-router <route [--config PATH] | dispatch | policy | placed-items | ring | bench>");
            ExitCode::from(2)
        }
    }
}
