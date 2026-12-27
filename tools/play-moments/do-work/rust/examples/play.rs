//! Plays a list of calls, one JSON text on each line, and says each answer and each frame. `test/core.test.mjs` plays
//! the same list in WebAssembly and compares them byte for byte. With `time`: how long the steps took.

use std::io::{BufRead, Write};
use std::time::Instant;

use play_moments::call::Core;

fn main() {
    let time = std::env::args().nth(1).is_some_and(|word| word == "time");
    let mut core = Core::new();
    let mut out = std::io::BufWriter::new(std::io::stdout().lock());
    let mut steps: Vec<f64> = Vec::new();
    for line in std::io::stdin().lock().lines() {
        let line = line.expect("a line of text");
        let step = time && line.contains("\"do\":\"step\"");
        let began = Instant::now();
        let answer = core.call(&line);
        if step {
            steps.push(began.elapsed().as_secs_f64() * 1000.0);
        }
        if !time {
            let frame: Vec<String> = core.frame(1).iter().map(|number| format!("{:08x}", number.to_bits())).collect();
            writeln!(out, "{answer}\n{}", frame.join("")).expect("room for the answer");
        }
    }
    if time {
        steps.sort_by(f64::total_cmp);
        let all: f64 = steps.iter().sum();
        writeln!(out, "{{\"steps\":{},\"mean\":{:.4},\"most\":{:.4},\"p95\":{:.4},\"p99\":{:.4}}}", steps.len(), all / steps.len() as f64, steps[steps.len() - 1], steps[steps.len() * 95 / 100], steps[steps.len() * 99 / 100]).expect("room");
    }
}
