use marks_engine::{
    compute_attention_region, format_mark_line, normalize_operation_payload, parse_mark_command,
    to_frame_command, AttentionRegionRequest, FormatLineRequest, NormalizeOpRequest, ParseRequest,
    ToFrameRequest,
};
use serde_json::{json, Map};
use std::env;
use std::io::{self, Read};
use std::time::Instant;

fn percentile_us(samples: &mut [f64], p: f64) -> f64 {
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let idx = (((samples.len() as f64) * p).ceil() as usize)
        .saturating_sub(1)
        .min(samples.len().saturating_sub(1));
    (samples[idx] * 100.0).round() / 100.0
}

fn run_bench() {
    let iters = 10_000usize;
    let parse_req = ParseRequest {
        verb: "pen".into(),
        verb_word: "pen".into(),
        rest: r#"120 240 15 10 20 5 18 -12 22 8 "Trace path" @trace-1 keep"#.into(),
        raw: r#"pen 120 240 15 10 20 5 18 -12 22 8 "Trace path" @trace-1 keep"#.into(),
        index: 0,
        bounds_width: Some(1000),
        bounds_height: Some(1000),
        defer_bounds: false,
        has_elements: false,
    };

    let parsed = parse_mark_command(&parse_req);
    let frame_req = ToFrameRequest {
        verb: "pen".into(),
        args: parsed.args.clone().unwrap_or_default(),
        raw: parse_req.raw.clone(),
        width: 1280,
        height: 800,
    };
    let framed = to_frame_command(&frame_req);
    let fmt_args = framed.args.clone().unwrap_or_default();
    let norm_req = NormalizeOpRequest {
        verb: String::new(),
        args: Map::new(),
        raw_line: Some(parse_req.raw.clone()),
        made_by: "actor:bench".into(),
        layer_path: "/workspace/default".into(),
    };

    let mut parse_s = Vec::with_capacity(iters);
    let mut frame_s = Vec::with_capacity(iters);
    let mut fmt_s = Vec::with_capacity(iters);
    let mut norm_s = Vec::with_capacity(iters);

    for _ in 0..iters {
        let t0 = Instant::now();
        let _ = std::hint::black_box(parse_mark_command(&parse_req));
        parse_s.push(t0.elapsed().as_nanos() as f64 / 1000.0);

        let t1 = Instant::now();
        let _ = std::hint::black_box(to_frame_command(&frame_req));
        frame_s.push(t1.elapsed().as_nanos() as f64 / 1000.0);

        let t2 = Instant::now();
        let _ = std::hint::black_box(format_mark_line("pen", &fmt_args, ""));
        fmt_s.push(t2.elapsed().as_nanos() as f64 / 1000.0);

        let t3 = Instant::now();
        let _ = std::hint::black_box(normalize_operation_payload(&norm_req));
        norm_s.push(t3.elapsed().as_nanos() as f64 / 1000.0);
    }

    let out = json!({
        "ok": true,
        "iterations": iters,
        "parse_p50_us": percentile_us(&mut parse_s, 0.50),
        "parse_p95_us": percentile_us(&mut parse_s, 0.95),
        "to_frame_p50_us": percentile_us(&mut frame_s, 0.50),
        "to_frame_p95_us": percentile_us(&mut frame_s, 0.95),
        "format_line_p50_us": percentile_us(&mut fmt_s, 0.50),
        "format_line_p95_us": percentile_us(&mut fmt_s, 0.95),
        "normalize_op_p50_us": percentile_us(&mut norm_s, 0.50),
        "normalize_op_p95_us": percentile_us(&mut norm_s, 0.95),
    });
    println!("{}", serde_json::to_string(&out).unwrap());
}

fn read_stdin() -> String {
    let mut buf = String::new();
    let _ = io::stdin().read_to_string(&mut buf);
    buf
}

fn main() {
    let cmd = env::args().nth(1).unwrap_or_else(|| "bench".to_string());
    match cmd.as_str() {
        "bench" => run_bench(),
        "parse" => {
            let req: ParseRequest = serde_json::from_str(&read_stdin()).expect("invalid json");
            println!("{}", serde_json::to_string(&parse_mark_command(&req)).unwrap());
        }
        "to-frame" => {
            let req: ToFrameRequest = serde_json::from_str(&read_stdin()).expect("invalid json");
            println!("{}", serde_json::to_string(&to_frame_command(&req)).unwrap());
        }
        "format" => {
            let req: FormatLineRequest = serde_json::from_str(&read_stdin()).expect("invalid json");
            println!(
                "{}",
                serde_json::to_string(&json!({
                    "ok": true,
                    "line": format_mark_line(&req.verb, &req.args, &req.raw)
                }))
                .unwrap()
            );
        }
        "normalize-op" => {
            let req: NormalizeOpRequest = serde_json::from_str(&read_stdin()).expect("invalid json");
            println!(
                "{}",
                serde_json::to_string(&json!({
                    "ok": true,
                    "payload": normalize_operation_payload(&req)
                }))
                .unwrap()
            );
        }
        "attention-region" => {
            let req: AttentionRegionRequest =
                serde_json::from_str(&read_stdin()).expect("invalid json");
            println!(
                "{}",
                serde_json::to_string(&compute_attention_region(&req)).unwrap()
            );
        }
        other => {
            eprintln!("unknown subcommand: {other}");
            std::process::exit(2);
        }
    }
}
