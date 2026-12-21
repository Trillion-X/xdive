//! CLI & benchmark runner for `space-layer-engine`:
//!   space-layer-engine bench
//!   space-layer-engine member-now
//!   space-layer-engine filter-layers
//!   space-layer-engine merge-lww
//!   space-layer-engine cursor-algebra
//!   space-layer-engine layer-algebra

use serde_json::{json, Map, Value};
use space_layer_engine::{
    compute_identity, eval_cursor_algebra, eval_filter_layers, eval_layer_algebra,
    eval_member_now, merge_verified_snapshot, CursorAlgebraRequest, CursorRowInput,
    FilterLayersRequest, LayerAlgebraRequest, LayerNode, LwwMergeRequest, MemberNowRequest,
    SpaceLayerPolicy,
};
use std::env;
use std::hint::black_box;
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

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() as f64 - 1.0) * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn run_bench() {
    let policy: SpaceLayerPolicy =
        serde_json::from_str(include_str!("../../../read-data/space-layer-policy.json"))
            .expect("space-layer-policy.json parses");

    // 1. 1,000-item lens filter bench
    let mut items: Vec<Map<String, Value>> = Vec::with_capacity(1000);
    for i in 0..1000 {
        let mut row = Map::new();
        row.insert("item_id".into(), json!(format!("item-{i:04}")));
        row.insert("space_id".into(), json!("space:live"));
        row.insert("layer_id".into(), json!(format!("layer:actor-{}", i % 20)));
        row.insert("actor_id".into(), json!(format!("actor-{}", i % 20)));
        row.insert("made_by".into(), json!(format!("actor-{}", i % 20)));
        row.insert("kind".into(), json!(if i % 2 == 0 { "cursor" } else { "card" }));
        row.insert("hidden".into(), json!(i % 15 == 0));
        row.insert("deleted".into(), json!(i % 25 == 0));
        row.insert(
            "expires_at".into(),
            if i % 12 == 0 { Value::from(90.0) } else { Value::Null },
        );
        items.push(row);
    }
    let filter_req = FilterLayersRequest {
        items,
        actor_ids: Some(vec!["actor-1".into(), "actor-2".into(), "actor-3".into()]),
        space_ids: Some(vec!["space:live".into()]),
        layer_ids: None,
        kinds: Some(vec!["cursor".into()]),
        include_hidden: false,
        include_expired: false,
        include_deleted: false,
        created_after: None,
        created_before: None,
        now: 100.0,
    };

    for _ in 0..50 {
        black_box(eval_filter_layers(&filter_req));
    }
    let iters = 2_000usize;
    let mut filter_us = Vec::with_capacity(iters);
    for _ in 0..iters {
        let t0 = Instant::now();
        black_box(eval_filter_layers(&filter_req));
        filter_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    filter_us.sort_by(|a, b| a.total_cmp(b));

    // 2. BLAKE3 64KB payload identity + 50-cursor algebra bench
    let payload_blob = vec![b'a'; 64 * 1024];
    let mut hash_us = Vec::with_capacity(iters);
    for _ in 0..iters {
        let t0 = Instant::now();
        black_box(compute_identity(&payload_blob, &policy.identity_prefix));
        hash_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    hash_us.sort_by(|a, b| a.total_cmp(b));

    let cursor_req = CursorAlgebraRequest {
        policy,
        now: 100.0,
        local_computer: "mac-local".into(),
        colour_key: Some("Neon".into()),
        rows: (0..50)
            .map(|i| CursorRowInput {
                id: format!("c-{i}"),
                actor: format!("actor-{i}"),
                actor_kind: if i % 3 == 0 { "ai".into() } else { "person".into() },
                computer: "mac-local".into(),
                x: Some((i * 20) as f64),
                y: Some((i * 15) as f64),
                held_by: None,
                updated_at: if i % 5 == 0 { 90.0 } else { 99.6 },
            })
            .collect(),
    };
    let mut cursor_us = Vec::with_capacity(iters);
    for _ in 0..iters {
        let t0 = Instant::now();
        black_box(eval_cursor_algebra(&cursor_req));
        cursor_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    cursor_us.sort_by(|a, b| a.total_cmp(b));

    let algebra_req = LayerAlgebraRequest {
        op: "view_all".into(),
        layers: (0..25)
            .map(|i| LayerNode {
                id: format!("layer-{i}"),
                space_id: "space:live".into(),
                title: format!("Layer {i}"),
                parent_id: None,
                visible: i % 2 == 0,
                opacity: 0.25 + (i as f64 % 4.0) * 0.2,
                blend_mode: "normal".into(),
                locked: false,
                selected: i % 3 == 0,
                order: i,
                look_ref: None,
                actor_id: None,
                made_by: None,
                is_group: false,
                solo: i == 0,
                merged_from_layers: vec![],
                archived: false,
                metadata: Map::new(),
            })
            .collect(),
        items: vec![],
        space_id: Some("space:live".into()),
        layer_id: None,
        layer_ids: vec![],
        source_layer_ids: vec![],
        target_layer_id: None,
        ordered_layer_ids: vec![],
        opacity: None,
        mode: None,
        preserve_provenance: true,
        group_title: None,
        group_id: None,
        new_title: None,
        new_layer_id: None,
        look_ref: None,
        now: Some(100.0),
    };
    let mut algebra_us = Vec::with_capacity(iters);
    for _ in 0..iters {
        let t0 = Instant::now();
        if let Ok(res) = eval_layer_algebra(&algebra_req) {
            black_box(res);
        }
        algebra_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    algebra_us.sort_by(|a, b| a.total_cmp(b));

    println!(
        "{{\"ok\":true,\"crate\":\"space-layer-engine\",\"filter1000_p50_us\":{:.3},\"filter1000_p95_us\":{:.3},\"blake3_64k_p50_us\":{:.3},\"blake3_64k_p95_us\":{:.3},\"cursor50_p50_us\":{:.3},\"cursor50_p95_us\":{:.3},\"layer_algebra_p50_us\":{:.3},\"layer_algebra_p95_us\":{:.3}}}",
        percentile(&filter_us, 0.50),
        percentile(&filter_us, 0.95),
        percentile(&hash_us, 0.50),
        percentile(&hash_us, 0.95),
        percentile(&cursor_us, 0.50),
        percentile(&cursor_us, 0.95),
        percentile(&algebra_us, 0.50),
        percentile(&algebra_us, 0.95),
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("bench") => {
            run_bench();
            ExitCode::SUCCESS
        }
        Some("member-now") => match read_stdin().and_then(|raw| {
            let req: MemberNowRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&eval_member_now(&req)).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("space-layer-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("filter-layers") => match read_stdin().and_then(|raw| {
            let req: FilterLayersRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&eval_filter_layers(&req)).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("space-layer-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("merge-lww") => match read_stdin().and_then(|raw| {
            let req: LwwMergeRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&merge_verified_snapshot(&req)?).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("space-layer-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("cursor-algebra") => match read_stdin().and_then(|raw| {
            let req: CursorAlgebraRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&eval_cursor_algebra(&req)).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("space-layer-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("layer-algebra") => match read_stdin().and_then(|raw| {
            let req: LayerAlgebraRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            serde_json::to_string(&eval_layer_algebra(&req)?).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("space-layer-engine: {e}");
                ExitCode::from(2)
            }
        },
        _ => {
            eprintln!("usage: space-layer-engine <bench|member-now|filter-layers|merge-lww|cursor-algebra|layer-algebra>");
            ExitCode::from(2)
        }
    }
}
