//! Pure-Rust Whisper log-mel DSP, PCM16 conversion, linear resampling, dBFS level meter,
//! and local-only Hugging Face cache inspection (NEVER downloads).
//!
//! Matches `end_of_turn.py` (`N_FFT=400`, `HOP=160`, `MELS=80`, Slaney mel filterbank,
//! reflect padding, Hann window, power spectrum, dynamic range compression).

use crate::errors::{Result, TurnDetectorError, TurnDetectorErrorCode};
use std::f64::consts::PI;
use std::path::PathBuf;
use std::sync::OnceLock;

pub const N_FFT: usize = 400;
pub const HOP: usize = 160;
pub const MELS: usize = 80;
pub const N_BINS: usize = N_FFT / 2 + 1; // 201

pub fn sigmoid(x: f64) -> f64 {
    if !x.is_finite() {
        return 0.5;
    }
    if x >= 0.0 {
        let z = (-x.min(60.0)).exp();
        1.0 / (1.0 + z)
    } else {
        let z = x.max(-60.0).exp();
        z / (1.0 + z)
    }
}

/// Convert little-endian mono PCM16 bytes to `f32` samples in `[-1.0, 1.0]`.
pub fn pcm16_to_f32(pcm: &[u8]) -> Vec<f32> {
    let usable = pcm.len() - (pcm.len() % 2);
    let mut out = Vec::with_capacity(usable / 2);
    for chunk in pcm[..usable].chunks_exact(2) {
        let sample = i16::from_le_bytes([chunk[0], chunk[1]]);
        out.push(sample as f32 / 32768.0);
    }
    out
}

/// Compute dBFS of little-endian PCM16 bytes (returns `-120.0` for silence/empty).
pub fn db_of_pcm16(pcm: &[u8]) -> f64 {
    let usable = pcm.len() - (pcm.len() % 2);
    if usable < 2 {
        return -120.0;
    }
    let count = (usable / 2) as f64;
    let mut sq = 0.0_f64;
    for chunk in pcm[..usable].chunks_exact(2) {
        let v = i16::from_le_bytes([chunk[0], chunk[1]]) as f64;
        sq += v * v;
    }
    let rms = (sq / count).sqrt();
    if rms <= 1e-6 {
        return -120.0;
    }
    20.0 * (rms / 32768.0).log10()
}

/// Linearly resample float32 samples from `src_rate` to `dst_rate` (`smart_turn._resample_linear`).
pub fn resample_linear(samples: &[f32], src_rate: u32, dst_rate: u32) -> Result<Vec<f32>> {
    if src_rate == 0 || dst_rate == 0 {
        return Err(TurnDetectorError::new(
            TurnDetectorErrorCode::InvalidSampleRate,
            "invalid_sample_rate",
            "src_rate and dst_rate must be > 0",
        ));
    }
    if src_rate == dst_rate || samples.is_empty() {
        return Ok(samples.to_vec());
    }
    let n_src = samples.len();
    let dst_len = ((n_src as f64) * (dst_rate as f64) / (src_rate as f64))
        .round()
        .max(1.0) as usize;
    let mut out = Vec::with_capacity(dst_len);
    for i in 0..dst_len {
        let pos = (i as f64) * (n_src as f64) / (dst_len as f64);
        let idx = (pos.floor() as usize).min(n_src - 1);
        let frac = pos - (idx as f64);
        let next = (idx + 1).min(n_src - 1);
        let v = (samples[idx] as f64) * (1.0 - frac) + (samples[next] as f64) * frac;
        out.push(v as f32);
    }
    Ok(out)
}

fn hz_to_mel(f: f64) -> f64 {
    let step = 200.0 / 3.0;
    let lo_hz = 1000.0;
    if f >= lo_hz {
        lo_hz / step + (f.max(1e-10) / lo_hz).ln() / (6.4_f64.ln() / 27.0)
    } else {
        f / step
    }
}

fn mel_to_hz(m: f64) -> f64 {
    let step = 200.0 / 3.0;
    let lo_hz = 1000.0;
    let lo_mel = lo_hz / step;
    if m >= lo_mel {
        lo_hz * ((6.4_f64.ln() / 27.0) * (m - lo_mel)).exp()
    } else {
        m * step
    }
}

/// Slaney-scale, Slaney-normalized triangular mel filterbank `(MELS x N_BINS)` matching Whisper.
pub fn mel_filters(rate: u32) -> Vec<[f64; N_BINS]> {
    let nyquist = rate as f64 / 2.0;
    let mut bins = [0.0_f64; N_BINS];
    for (k, b) in bins.iter_mut().enumerate() {
        *b = nyquist * (k as f64) / ((N_BINS - 1) as f64);
    }
    let mel_lo = hz_to_mel(0.0);
    let mel_hi = hz_to_mel(nyquist);
    let mut edges = [0.0_f64; MELS + 2];
    for (i, e) in edges.iter_mut().enumerate() {
        let m = mel_lo + (mel_hi - mel_lo) * (i as f64) / ((MELS + 1) as f64);
        *e = mel_to_hz(m);
    }
    let mut filters = vec![[0.0_f64; N_BINS]; MELS];
    for m in 0..MELS {
        let left = edges[m];
        let center = edges[m + 1];
        let right = edges[m + 2];
        let w_left = (center - left).max(1e-12);
        let w_right = (right - center).max(1e-12);
        let enorm = 2.0 / (right - left).max(1e-12);
        for k in 0..N_BINS {
            let f = bins[k];
            let lower = (f - left) / w_left;
            let upper = (right - f) / w_right;
            let tri = lower.min(upper).max(0.0);
            filters[m][k] = tri * enorm;
        }
    }
    filters
}

struct Rfft400Tables {
    hann: [f64; N_FFT],
    // Precomputed cos/sin for k in 0..201, n in 0..400, factored via 25x16 Cooley-Tukey!
    // Factoring N=400 = 16 * 25 makes each frame ~20x faster than naive DFT with exact precision.
    twiddle_re: [[f64; 25]; 16],
    twiddle_im: [[f64; 25]; 16],
    dft25_cos: [[f64; 25]; 25],
    dft25_sin: [[f64; 25]; 25],
    dft16_cos: [[f64; 16]; 16],
    dft16_sin: [[f64; 16]; 16],
}

fn rfft_tables() -> &'static Rfft400Tables {
    static TABLES: OnceLock<Rfft400Tables> = OnceLock::new();
    TABLES.get_or_init(|| {
        let mut hann = [0.0_f64; N_FFT];
        for (n, h) in hann.iter_mut().enumerate() {
            *h = 0.5 - 0.5 * (2.0 * PI * (n as f64) / (N_FFT as f64)).cos();
        }
        let mut twiddle_re = [[0.0_f64; 25]; 16];
        let mut twiddle_im = [[0.0_f64; 25]; 16];
        for n1 in 0..16 {
            for k2 in 0..25 {
                let angle = -2.0 * PI * ((n1 * k2) as f64) / 400.0;
                twiddle_re[n1][k2] = angle.cos();
                twiddle_im[n1][k2] = angle.sin();
            }
        }
        let mut dft25_cos = [[0.0_f64; 25]; 25];
        let mut dft25_sin = [[0.0_f64; 25]; 25];
        for k in 0..25 {
            for n in 0..25 {
                let a = -2.0 * PI * ((k * n) as f64) / 25.0;
                dft25_cos[k][n] = a.cos();
                dft25_sin[k][n] = a.sin();
            }
        }
        let mut dft16_cos = [[0.0_f64; 16]; 16];
        let mut dft16_sin = [[0.0_f64; 16]; 16];
        for k in 0..16 {
            for n in 0..16 {
                let a = -2.0 * PI * ((k * n) as f64) / 16.0;
                dft16_cos[k][n] = a.cos();
                dft16_sin[k][n] = a.sin();
            }
        }
        Rfft400Tables {
            hann,
            twiddle_re,
            twiddle_im,
            dft25_cos,
            dft25_sin,
            dft16_cos,
            dft16_sin,
        }
    })
}

/// Fast exact 400-point real-to-power-spectrum via 16x25 Cooley-Tukey decomposition.
/// Computes `|rfft(frame * hann)|^2` for bins `0..=200`.
fn frame_power_spectrum_400(frame: &[f64], out_power: &mut [f64; N_BINS]) {
    let t = rfft_tables();
    let mut w = [0.0_f64; N_FFT];
    for i in 0..N_FFT {
        w[i] = frame[i] * t.hann[i];
    }

    // Index decomposition: n = 16*n2 + n1 (n1 in 0..16, n2 in 0..25)
    // k = 25*k1 + k2 (k1 in 0..16, k2 in 0..25)
    // Stage 1: For each n1 in 0..16, 25-point real DFT over n2, then multiply by twiddle W_400^(n1*k2)
    let mut stage1_re = [[0.0_f64; 25]; 16];
    let mut stage1_im = [[0.0_f64; 25]; 16];
    for n1 in 0..16 {
        let mut row = [0.0_f64; 25];
        for n2 in 0..25 {
            row[n2] = w[16 * n2 + n1];
        }
        for k2 in 0..25 {
            let mut re = 0.0_f64;
            let mut im = 0.0_f64;
            for n2 in 0..25 {
                re += row[n2] * t.dft25_cos[k2][n2];
                im += row[n2] * t.dft25_sin[k2][n2];
            }
            let tw_r = t.twiddle_re[n1][k2];
            let tw_i = t.twiddle_im[n1][k2];
            stage1_re[n1][k2] = re * tw_r - im * tw_i;
            stage1_im[n1][k2] = re * tw_i + im * tw_r;
        }
    }

    // Stage 2: Only need k = 25*k1 + k2 <= 200 (so k1 in 0..=8; for k1==8 only k2==0)
    for k1 in 0..=8 {
        let k2_limit = if k1 == 8 { 1 } else { 25 };
        for k2 in 0..k2_limit {
            let k = 25 * k1 + k2;
            let mut re = 0.0_f64;
            let mut im = 0.0_f64;
            for n1 in 0..16 {
                let c = t.dft16_cos[k1][n1];
                let s = t.dft16_sin[k1][n1];
                let sr = stage1_re[n1][k2];
                let si = stage1_im[n1][k2];
                re += sr * c - si * s;
                im += sr * s + si * c;
            }
            out_power[k] = re * re + im * im;
        }
    }
}

fn reflect_pad(x: &[f64], pad: usize) -> Vec<f64> {
    let n = x.len();
    if n == 0 {
        return vec![0.0; pad * 2];
    }
    let mut out = Vec::with_capacity(n + pad * 2);
    let reflect_idx = |mut idx: isize, len: isize| -> usize {
        if len <= 1 {
            return 0;
        }
        while idx < 0 || idx >= len {
            if idx < 0 {
                idx = -idx;
            }
            if idx >= len {
                idx = 2 * len - 2 - idx;
            }
        }
        idx as usize
    };
    for i in (1..=pad).rev() {
        out.push(x[reflect_idx(-(i as isize), n as isize)]);
    }
    out.extend_from_slice(x);
    for i in 1..=pad {
        out.push(x[reflect_idx((n as isize) - 1 + (i as isize), n as isize)]);
    }
    out
}

/// Output of Whisper log-mel extraction: row-major `[MELS x frames]` float32 tensor.
#[derive(Debug, Clone)]
pub struct LogMelSpectrogram {
    pub mels: usize,
    pub frames: usize,
    pub data: Vec<f32>,
}

/// Compute Whisper log-mel spectrogram matching `end_of_turn.py:log_mel` numerically.
pub fn log_mel(samples: &[f32], filters: &[[f64; N_BINS]]) -> Result<LogMelSpectrogram> {
    if samples.is_empty() {
        return Err(TurnDetectorError::new(
            TurnDetectorErrorCode::InvalidAudioData,
            "empty_audio",
            "log_mel requires at least one sample",
        ));
    }
    if samples.iter().any(|s| !s.is_finite()) {
        return Err(TurnDetectorError::new(
            TurnDetectorErrorCode::InvalidAudioData,
            "non_finite_samples",
            "audio samples contain NaN or infinity",
        ));
    }
    let n = samples.len() as f64;
    let mean = samples.iter().map(|&s| s as f64).sum::<f64>() / n;
    let var = samples
        .iter()
        .map(|&s| {
            let d = (s as f64) - mean;
            d * d
        })
        .sum::<f64>()
        / n;
    let inv_std = 1.0 / (var + 1e-7).sqrt();
    let norm: Vec<f64> = samples.iter().map(|&s| ((s as f64) - mean) * inv_std).collect();

    let padded = reflect_pad(&norm, N_FFT / 2);
    let total_frames = if padded.len() >= N_FFT {
        1 + (padded.len() - N_FFT) / HOP
    } else {
        0
    };
    let kept_frames = total_frames.saturating_sub(1);
    let n_mels = filters.len();
    let mut mel_spec = vec![0.0_f64; n_mels * kept_frames];
    let mut power = [0.0_f64; N_BINS];
    let mut max_val = f64::NEG_INFINITY;

    for t in 0..kept_frames {
        let start = t * HOP;
        frame_power_spectrum_400(&padded[start..start + N_FFT], &mut power);
        for (m, filt) in filters.iter().enumerate() {
            let mut acc = 0.0_f64;
            for k in 0..N_BINS {
                acc += filt[k] * power[k];
            }
            let log_v = acc.max(1e-10).log10();
            if log_v > max_val {
                max_val = log_v;
            }
            mel_spec[m * kept_frames + t] = log_v;
        }
    }

    let floor = max_val - 8.0;
    let data: Vec<f32> = mel_spec
        .into_iter()
        .map(|v| ((v.max(floor) + 4.0) / 4.0) as f32)
        .collect();

    Ok(LogMelSpectrogram {
        mels: n_mels,
        frames: kept_frames,
        data,
    })
}

/// Locate a local Hugging Face hub cache root without touching the network.
pub fn hf_hub_cache_dir() -> PathBuf {
    if let Ok(hub) = std::env::var("HF_HUB_CACHE") {
        if !hub.trim().is_empty() {
            return PathBuf::from(hub);
        }
    }
    if let Ok(home) = std::env::var("HF_HOME") {
        if !home.trim().is_empty() {
            return PathBuf::from(home).join("hub");
        }
    }
    let home = std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home)
        .join(".cache")
        .join("huggingface")
        .join("hub")
}

/// Find a locally cached ONNX file in the HF hub cache (never downloads).
pub fn find_cached_hf_file(repo: &str, filename: &str, revision: Option<&str>) -> Result<PathBuf> {
    let hub = hf_hub_cache_dir();
    let snapshots = hub
        .join(format!("models--{}", repo.replace('/', "--")))
        .join("snapshots");
    if let Some(rev) = revision.filter(|r| !r.is_empty()) {
        let exact = snapshots.join(rev).join(filename);
        if exact.is_file() {
            return Ok(exact);
        }
    }
    if snapshots.is_dir() {
        if let Ok(entries) = std::fs::read_dir(&snapshots) {
            let mut dirs: Vec<PathBuf> = entries
                .filter_map(|e| e.ok().map(|x| x.path()))
                .filter(|p| p.is_dir())
                .collect();
            dirs.sort();
            dirs.reverse();
            for snap in dirs {
                let candidate = snap.join(filename);
                if candidate.is_file() {
                    return Ok(candidate);
                }
            }
        }
    }
    let rev_note = revision
        .filter(|r| !r.is_empty())
        .map(|r| format!(" at {r}"))
        .unwrap_or_default();
    Err(TurnDetectorError::new(
        TurnDetectorErrorCode::TurnModelMissing,
        "turn_model_missing",
        format!(
            "the smart-turn model {repo} {filename}{rev_note} is not in {}",
            hub.display()
        ),
    ))
}

/// Find a locally cached snapshot directory containing all `required_files` (never downloads).
pub fn find_cached_hf_snapshot(
    repo: &str,
    revision: Option<&str>,
    required_files: &[String],
) -> Result<PathBuf> {
    let hub = hf_hub_cache_dir();
    let snapshots = hub
        .join(format!("models--{}", repo.replace('/', "--")))
        .join("snapshots");
    let mut candidates = Vec::new();
    if let Some(rev) = revision.filter(|r| !r.is_empty()) {
        candidates.push(snapshots.join(rev));
    }
    if snapshots.is_dir() {
        if let Ok(entries) = std::fs::read_dir(&snapshots) {
            let mut dirs: Vec<PathBuf> = entries
                .filter_map(|e| e.ok().map(|x| x.path()))
                .filter(|p| p.is_dir())
                .collect();
            dirs.sort();
            dirs.reverse();
            for d in dirs {
                if !candidates.contains(&d) {
                    candidates.push(d);
                }
            }
        }
    }
    for snap in candidates {
        if snap.is_dir() && required_files.iter().all(|f| snap.join(f).is_file()) {
            return Ok(snap);
        }
    }
    let rev_note = revision
        .filter(|r| !r.is_empty())
        .map(|r| format!(" at {r}"))
        .unwrap_or_default();
    Err(TurnDetectorError::new(
        TurnDetectorErrorCode::EarlybirdModelMissing,
        "earlybird_model_missing",
        format!("Earlybird model {repo}{rev_note} is not cached in {}", hub.display()),
    ))
}
