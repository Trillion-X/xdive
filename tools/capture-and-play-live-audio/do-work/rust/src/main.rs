//! CLI entrypoint for `live-audio-dsp`:
//!   live-audio-dsp resample --src <Hz> --dst <Hz>   (stdin PCM16LE -> stdout PCM16LE)
//!   live-audio-dsp bench                            (measures 24k->16k polyphase speed)

use std::env;
use std::io::{self, Read, Write};
use std::process::ExitCode;
use std::time::Instant;

use live_audio_dsp::resample_pcm16;

fn run_resample(args: &[String]) -> Result<(), String> {
    let mut src_rate: Option<u32> = None;
    let mut dst_rate: Option<u32> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--src" => {
                i += 1;
                src_rate = args.get(i).and_then(|s| s.parse::<u32>().ok());
            }
            "--dst" => {
                i += 1;
                dst_rate = args.get(i).and_then(|s| s.parse::<u32>().ok());
            }
            other => return Err(format!("unknown argument: {other}")),
        }
        i += 1;
    }
    let src = src_rate.ok_or_else(|| "missing valid --src <Hz>".to_string())?;
    let dst = dst_rate.ok_or_else(|| "missing valid --dst <Hz>".to_string())?;
    if src == 0 || dst == 0 {
        return Err("sample rates must be positive".to_string());
    }

    let mut raw = Vec::new();
    io::stdin()
        .read_to_end(&mut raw)
        .map_err(|e| format!("stdin read failed: {e}"))?;
    if raw.len() % 2 != 0 {
        return Err("incomplete PCM16 sample (odd byte count)".to_string());
    }
    let samples: Vec<i16> = raw
        .chunks_exact(2)
        .map(|c| i16::from_le_bytes([c[0], c[1]]))
        .collect();
    let resampled = resample_pcm16(&samples, src, dst);
    let mut out_bytes = Vec::with_capacity(resampled.len() * 2);
    for s in resampled {
        out_bytes.extend_from_slice(&s.to_le_bytes());
    }
    io::stdout()
        .write_all(&out_bytes)
        .map_err(|e| format!("stdout write failed: {e}"))?;
    Ok(())
}

fn run_bench() {
    let input = vec![1000i16; 24_000];
    let t0 = Instant::now();
    let mut total = 0usize;
    for _ in 0..100 {
        total += resample_pcm16(&input, 24_000, 16_000).len();
    }
    let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
    println!(
        "{{\"ok\":true,\"runs\":100,\"samples_per_run\":24000,\"out_samples\":{},\"avg_ms_per_1s_audio\":{:.4}}}",
        total / 100,
        elapsed_ms / 100.0
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.first().map(|s| s.as_str()) {
        Some("resample") => match run_resample(&args[1..]) {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                eprintln!("live-audio-dsp: {err}");
                ExitCode::from(2)
            }
        },
        Some("bench") => {
            run_bench();
            ExitCode::SUCCESS
        }
        _ => {
            eprintln!("Usage: live-audio-dsp <resample --src HZ --dst HZ | bench>");
            ExitCode::from(2)
        }
    }
}
