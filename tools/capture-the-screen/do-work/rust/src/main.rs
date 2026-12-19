//! CLI & benchmark runner for `frame-diff-engine`:
//!   frame-diff-engine bench
//!   frame-diff-engine select-resolution  (JSON stdin -> JSON stdout)
//!   frame-diff-engine coords             (JSON stdin -> JSON stdout)
//!   frame-diff-engine click-retry        (JSON stdin -> JSON stdout)

use frame_diff_engine::{
    decide_click_retry, eval_coords, measure_change_bytes, select_resolution, ClickRetryRequest,
    CoordsRequest, DisplayInput, SelectResolutionRequest,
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
    let w = 96usize;
    let h = 60usize;
    let prev = vec![28u8; w * h];
    let mut curr = prev.clone();
    for y in 20..36 {
        for x in 40..64 {
            curr[y * w + x] = 235;
        }
    }

    // Warmup
    for _ in 0..200 {
        black_box(measure_change_bytes(
            Some(&prev),
            &curr,
            w,
            h,
            1.5,
            18.0,
            0.0005,
            0.0,
            1000.0,
        ));
    }

    let iters = 10_000usize;
    let mut diff_us = Vec::with_capacity(iters);
    for _ in 0..iters {
        let t0 = Instant::now();
        let r = measure_change_bytes(
            Some(&prev),
            &curr,
            w,
            h,
            1.5,
            18.0,
            0.0005,
            0.0,
            1000.0,
        );
        black_box(r);
        diff_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    diff_us.sort_by(|a, b| a.total_cmp(b));

    let coord_req = CoordsRequest {
        op: "frame_pixels_to_display_points".into(),
        norm_min: 0.0,
        norm_max: 1000.0,
        clamp: true,
        clamp_inside_bounds: true,
        x: 480.0,
        y: 500.0,
        x1: 0.0,
        y1: 0.0,
        x2: 0.0,
        y2: 0.0,
        frame_width: 1280,
        frame_height: 800,
        display: Some(DisplayInput {
            x: -1920.0,
            y: 100.0,
            width_pt: 1920.0,
            height_pt: 1200.0,
        }),
    };

    let mut coord_us = Vec::with_capacity(iters);
    for _ in 0..iters {
        let t0 = Instant::now();
        let r = eval_coords(&coord_req).unwrap();
        black_box(r);
        coord_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    coord_us.sort_by(|a, b| a.total_cmp(b));

    println!(
        "{{\"ok\":true,\"crate\":\"frame-diff-engine\",\"iters\":{iters},\"thumb_size\":[{w},{h}],\"frame_diff_p50_us\":{:.3},\"frame_diff_p95_us\":{:.3},\"frame_diff_p99_us\":{:.3},\"coords_p50_us\":{:.3},\"coords_p95_us\":{:.3},\"coords_p99_us\":{:.3}}}",
        percentile(&diff_us, 0.50),
        percentile(&diff_us, 0.95),
        percentile(&diff_us, 0.99),
        percentile(&coord_us, 0.50),
        percentile(&coord_us, 0.95),
        percentile(&coord_us, 0.99),
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("bench") => {
            run_bench();
            ExitCode::SUCCESS
        }
        Some("select-resolution") => match read_stdin().and_then(|raw| {
            let req: SelectResolutionRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let spec = select_resolution(&req)?;
            serde_json::to_string(&spec).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("frame-diff-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("coords") => match read_stdin().and_then(|raw| {
            let req: CoordsRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let res = eval_coords(&req)?;
            serde_json::to_string(&res).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("frame-diff-engine: {e}");
                ExitCode::from(2)
            }
        },
        Some("click-retry") => match read_stdin().and_then(|raw| {
            let req: ClickRetryRequest =
                serde_json::from_str(&raw).map_err(|e| format!("invalid request: {e}"))?;
            let res = decide_click_retry(&req)?;
            serde_json::to_string(&res).map_err(|e| e.to_string())
        }) {
            Ok(out) => {
                println!("{out}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("frame-diff-engine: {e}");
                ExitCode::from(2)
            }
        },
        _ => {
            eprintln!("usage: frame-diff-engine <bench|select-resolution|coords|click-retry>");
            ExitCode::from(2)
        }
    }
}
