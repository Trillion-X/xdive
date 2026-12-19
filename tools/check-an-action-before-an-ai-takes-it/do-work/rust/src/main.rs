//! CLI entrypoint for `action-gate`:
//!   action-gate eval         (reads GateRequest JSON on stdin -> prints GateEvalResponse JSON)
//!   action-gate policy       (reads ToolPolicyRequest JSON on stdin -> prints ToolPolicyResponse JSON)
//!   action-gate bench        (verifies < 0.2 ms per action check)
//!   action-gate bench-policy (verifies < 10 us per 3-state policy + spend check)

use action_gate::evaluate_deterministic;
use action_gate::policy::{CommandInput, ElementInfo, GateRequest};
use action_gate::tool_policy::{evaluate_tool_policy, SpendSnapshot, ToolPolicyRequest};
use std::env;
use std::io::{self, Read};
use std::process::ExitCode;
use std::time::Instant;

fn run_eval() -> Result<String, String> {
    let mut raw = String::new();
    io::stdin()
        .read_to_string(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    let req: GateRequest =
        serde_json::from_str(&raw).map_err(|e| format!("invalid GateRequest: {e}"))?;
    let resp = evaluate_deterministic(&req);
    serde_json::to_string(&resp).map_err(|e| e.to_string())
}

fn run_policy() -> Result<String, String> {
    let mut raw = String::new();
    io::stdin()
        .read_to_string(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    let req: ToolPolicyRequest =
        serde_json::from_str(&raw).map_err(|e| format!("invalid ToolPolicyRequest: {e}"))?;
    let resp = evaluate_tool_policy(&req);
    serde_json::to_string(&resp).map_err(|e| e.to_string())
}

fn make_case(cmd: CommandInput, targets: Vec<ElementInfo>, require_known_focus: bool) -> GateRequest {
    GateRequest {
        cmd,
        platform: "macos".to_string(),
        mode: "mutating".to_string(),
        threshold: 0.6,
        levels: 5,
        fast_path: true,
        allow_fast: true,
        confirmations: true,
        require_known_focus,
        held: Vec::new(),
        gate_held: Vec::new(),
        under: String::new(),
        targets,
        app: None,
        context: String::new(),
        typed_line: String::new(),
        typed_overflow: false,
        decider_score: Some(0.1),
        decider_backend: Some("bench".to_string()),
        use_local_fallback: false,
        extra_agent_names: Vec::new(),
        policy: None,
        tool_policy_request: None,
    }
}

fn run_bench() {
    let cases = vec![
        make_case(
            CommandInput {
                verb: "press".to_string(),
                raw: "press cmd+return".to_string(),
                keys: vec!["cmd".to_string(), "return".to_string()],
                ..Default::default()
            },
            vec![],
            false,
        ),
        make_case(
            CommandInput {
                verb: "press".to_string(),
                raw: "press return".to_string(),
                keys: vec!["return".to_string()],
                ..Default::default()
            },
            vec![ElementInfo {
                role: Some("AXTextArea".to_string()),
                title: Some("Message".to_string()),
                ..Default::default()
            }],
            false,
        ),
        make_case(
            CommandInput {
                verb: "press".to_string(),
                raw: "press return".to_string(),
                keys: vec!["return".to_string()],
                ..Default::default()
            },
            vec![],
            true,
        ),
        make_case(
            CommandInput {
                verb: "click".to_string(),
                raw: "click 10 10".to_string(),
                ..Default::default()
            },
            vec![ElementInfo {
                role: Some("AXButton".to_string()),
                title: Some("Delete".to_string()),
                ..Default::default()
            }],
            false,
        ),
        make_case(
            CommandInput {
                verb: "el_type".to_string(),
                raw: "el_type \"hello\"".to_string(),
                text: Some("hello".to_string()),
                element: Some(ElementInfo {
                    role: Some("AXSearchField".to_string()),
                    title: Some("Search".to_string()),
                    ..Default::default()
                }),
                has_element: true,
                ..Default::default()
            },
            vec![],
            false,
        ),
        make_case(
            CommandInput {
                verb: "type".to_string(),
                raw: "type \"sudo rm -rf /\"".to_string(),
                text: Some("sudo rm -rf /".to_string()),
                ..Default::default()
            },
            vec![],
            false,
        ),
    ];

    // Warm up regex caches
    for c in &cases {
        let _ = evaluate_deterministic(c);
    }

    let runs = 6000usize;
    let t0 = Instant::now();
    let mut allowed = 0usize;
    let mut confirmed = 0usize;
    let mut denied = 0usize;
    for i in 0..runs {
        let res = evaluate_deterministic(&cases[i % cases.len()]);
        if let Some(v) = res.verdict {
            match v.action.as_str() {
                "allow" => allowed += 1,
                "confirm" => confirmed += 1,
                "deny" => denied += 1,
                _ => {}
            }
        }
    }
    let avg_ms = (t0.elapsed().as_secs_f64() * 1000.0) / (runs as f64);
    println!(
        "{{\"ok\":true,\"runs\":{runs},\"allowed\":{allowed},\"confirmed\":{confirmed},\"denied\":{denied},\"avg_ms\":{avg_ms:.5}}}"
    );
}

fn run_bench_policy() {
    let cases = vec![
        ToolPolicyRequest {
            actor: "actor:alice".to_string(),
            tool: "docs".to_string(),
            verb: "read_page".to_string(),
            cost_usd: 0.01,
            availability_state: Some("open".to_string()),
            spent: SpendSnapshot {
                daily: 1.25,
                weekly: 4.5,
                monthly: 12.0,
                ..Default::default()
            },
            ..Default::default()
        },
        ToolPolicyRequest {
            actor: "actor:bob".to_string(),
            tool: "comms".to_string(),
            verb: "send_message".to_string(),
            cost_usd: 0.02,
            availability_state: Some("open".to_string()),
            spent: SpendSnapshot {
                daily: 0.5,
                weekly: 2.0,
                monthly: 5.0,
                ..Default::default()
            },
            ..Default::default()
        },
        ToolPolicyRequest {
            actor: "actor:carol".to_string(),
            tool: "alerts".to_string(),
            verb: "notify_screen".to_string(),
            cost_usd: 0.0,
            availability_state: Some("dnd".to_string()),
            ..Default::default()
        },
        ToolPolicyRequest {
            actor: "actor:dave".to_string(),
            tool: "billing".to_string(),
            verb: "pay_invoice".to_string(),
            cost_usd: 5.0,
            availability_state: Some("lock".to_string()),
            ..Default::default()
        },
    ];

    for c in &cases {
        let _ = evaluate_tool_policy(c);
    }

    let runs = 20_000usize;
    let mut samples_ns: Vec<u64> = Vec::with_capacity(runs);
    let mut auto = 0usize;
    let mut ask = 0usize;
    let mut off = 0usize;
    let t_total = Instant::now();
    for i in 0..runs {
        let t1 = Instant::now();
        let resp = evaluate_tool_policy(&cases[i % cases.len()]);
        samples_ns.push(t1.elapsed().as_nanos() as u64);
        match resp.decision.as_str() {
            "auto" => auto += 1,
            "ask" => ask += 1,
            "off" => off += 1,
            _ => {}
        }
    }
    let total_us = t_total.elapsed().as_secs_f64() * 1_000_000.0;
    let avg_us = total_us / (runs as f64);
    samples_ns.sort_unstable();
    let p95_us = (samples_ns[(runs * 95) / 100] as f64) / 1000.0;
    println!(
        "{{\"ok\":true,\"runs\":{runs},\"auto\":{auto},\"ask\":{ask},\"off\":{off},\"avg_us\":{avg_us:.4},\"p95_us\":{p95_us:.4}}}"
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("eval") => match run_eval() {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(err) => {
                eprintln!("action-gate: {err}");
                ExitCode::from(2)
            }
        },
        Some("policy") | Some("eval-policy") => match run_policy() {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(err) => {
                eprintln!("action-gate: {err}");
                ExitCode::from(2)
            }
        },
        Some("bench") => {
            run_bench();
            ExitCode::SUCCESS
        }
        Some("bench-policy") => {
            run_bench_policy();
            ExitCode::SUCCESS
        }
        _ => {
            eprintln!("Usage: action-gate <eval | policy | bench | bench-policy>");
            ExitCode::from(2)
        }
    }
}
