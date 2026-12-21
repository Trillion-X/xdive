//! Pure-Rust radix-2 FFT + Mel filterbanks for on-device speech models:
//! - 80-bin Kaldi log-mel filterbank (WeSpeaker ResNet34-LM speaker verification)
//! - 128-bin NeMo log-mel spectrogram (Parakeet TDT 0.6B v3 ONNX STT)
//!
//! Zero external FFT crate dependencies (100% deterministic, zero build-path leaks).

use std::f64::consts::PI;

#[derive(Debug, Clone, Copy)]
struct Complex {
    re: f64,
    im: f64,
}

impl Complex {
    #[inline]
    fn new(re: f64, im: f64) -> Self {
        Self { re, im }
    }

    #[inline]
    fn norm_sq(self) -> f64 {
        self.re * self.re + self.im * self.im
    }
}

/// In-place iterative Cooley-Tukey radix-2 FFT. `buf.len()` MUST be a power of 2.
fn fft_in_place(buf: &mut [Complex]) {
    let n = buf.len();
    debug_assert!(n.is_power_of_two());
    if n <= 1 {
        return;
    }

    // Bit-reversal permutation
    let mut j = 0usize;
    for i in 1..n {
        let mut bit = n >> 1;
        while (j & bit) != 0 {
            j ^= bit;
            bit >>= 1;
        }
        j ^= bit;
        if i < j {
            buf.swap(i, j);
        }
    }

    // Danielson-Lanczos butterfly stages
    let mut len = 2usize;
    while len <= n {
        let half = len >> 1;
        let angle = -2.0 * PI / (len as f64);
        let wlen = Complex::new(angle.cos(), angle.sin());
        let mut i = 0usize;
        while i < n {
            let mut w = Complex::new(1.0, 0.0);
            for k in 0..half {
                let u = buf[i + k];
                let t = buf[i + k + half];
                let v = Complex::new(w.re * t.re - w.im * t.im, w.re * t.im + w.im * t.re);
                buf[i + k] = Complex::new(u.re + v.re, u.im + v.im);
                buf[i + k + half] = Complex::new(u.re - v.re, u.im - v.im);
                w = Complex::new(w.re * wlen.re - w.im * wlen.im, w.re * wlen.im + w.im * wlen.re);
            }
            i += len;
        }
        len <<= 1;
    }
}

/// Power spectrum (`|X[k]|^2`) for `0..=(n_fft / 2)` of a real-valued frame of length `<= n_fft`.
pub fn real_power_spectrum(frame: &[f32], n_fft: usize) -> Vec<f64> {
    assert!(n_fft.is_power_of_two() && n_fft >= 2);
    let mut buf = vec![Complex::new(0.0, 0.0); n_fft];
    let copy_len = frame.len().min(n_fft);
    for i in 0..copy_len {
        buf[i].re = frame[i] as f64;
    }
    fft_in_place(&mut buf);
    let bins = n_fft / 2 + 1;
    let mut power = Vec::with_capacity(bins);
    for b in &buf[..bins] {
        power.push(b.norm_sq());
    }
    power
}

#[inline]
fn hz_to_mel_htk(hz: f64) -> f64 {
    2595.0 * (1.0 + hz / 700.0).log10()
}

#[inline]
fn mel_to_hz_htk(mel: f64) -> f64 {
    700.0 * (10.0_f64.powf(mel / 2595.0) - 1.0)
}

#[inline]
fn hz_to_mel_slaney(hz: f64) -> f64 {
    const F_SP: f64 = 200.0 / 3.0;
    const MIN_LOG_HZ: f64 = 1000.0;
    const MIN_LOG_MEL: f64 = MIN_LOG_HZ / F_SP;
    let logstep = (6.4_f64).ln() / 27.0;
    if hz >= MIN_LOG_HZ {
        MIN_LOG_MEL + (hz / MIN_LOG_HZ).ln() / logstep
    } else {
        hz / F_SP
    }
}

#[inline]
fn mel_to_hz_slaney(mel: f64) -> f64 {
    const F_SP: f64 = 200.0 / 3.0;
    const MIN_LOG_HZ: f64 = 1000.0;
    const MIN_LOG_MEL: f64 = MIN_LOG_HZ / F_SP;
    let logstep = (6.4_f64).ln() / 27.0;
    if mel >= MIN_LOG_MEL {
        MIN_LOG_HZ * (logstep * (mel - MIN_LOG_MEL)).exp()
    } else {
        mel * F_SP
    }
}

fn build_mel_filterbank(
    sample_rate: usize,
    n_fft: usize,
    n_mels: usize,
    fmin: f64,
    fmax: f64,
    slaney: bool,
) -> Vec<Vec<(usize, f64)>> {
    let n_bins = n_fft / 2 + 1;
    let mel_min = if slaney { hz_to_mel_slaney(fmin) } else { hz_to_mel_htk(fmin) };
    let mel_max = if slaney { hz_to_mel_slaney(fmax) } else { hz_to_mel_htk(fmax) };
    let mut mel_pts = Vec::with_capacity(n_mels + 2);
    for i in 0..(n_mels + 2) {
        let m = mel_min + (mel_max - mel_min) * (i as f64) / ((n_mels + 1) as f64);
        let hz = if slaney { mel_to_hz_slaney(m) } else { mel_to_hz_htk(m) };
        mel_pts.push(hz);
    }

    let bin_freqs: Vec<f64> = (0..n_bins)
        .map(|k| (k as f64) * (sample_rate as f64) / (n_fft as f64))
        .collect();

    let mut bank = Vec::with_capacity(n_mels);
    for m in 0..n_mels {
        let f_left = mel_pts[m];
        let f_center = mel_pts[m + 1];
        let f_right = mel_pts[m + 2];
        let enorm = if slaney && f_right > f_left {
            2.0 / (f_right - f_left)
        } else {
            1.0
        };
        let mut weights = Vec::new();
        for (k, &f) in bin_freqs.iter().enumerate() {
            if f >= f_left && f <= f_right {
                let w = if f <= f_center {
                    if f_center > f_left {
                        (f - f_left) / (f_center - f_left)
                    } else {
                        0.0
                    }
                } else if f_right > f_center {
                    (f_right - f) / (f_right - f_center)
                } else {
                    0.0
                };
                if w > 0.0 {
                    weights.push((k, w * enorm));
                }
            }
        }
        bank.push(weights);
    }
    bank
}

#[inline]
fn hz_to_mel_kaldi(hz: f64) -> f64 {
    1127.0 * (1.0 + hz / 700.0).ln()
}

/// Build Kaldi's MelBanks triangular weights linearly in mel space over `0..(n_fft / 2)`.
/// Matches `tools/know-who-is-in-this/read-data/kaldi_fbank.py::mel_banks` bit-for-bit.
fn build_kaldi_mel_bank(
    sample_rate: usize,
    n_fft: usize,
    n_mels: usize,
    low_hz: f64,
    high_hz: f64,
) -> Vec<Vec<(usize, f64)>> {
    let n_bins = n_fft / 2;
    let bin_hz = (sample_rate as f64) / (n_fft as f64);
    let low = hz_to_mel_kaldi(low_hz);
    let high = hz_to_mel_kaldi(high_hz);
    let delta = (high - low) / ((n_mels + 1) as f64);
    let fft_mel: Vec<f64> = (0..n_bins)
        .map(|k| hz_to_mel_kaldi(bin_hz * (k as f64)))
        .collect();

    let mut bank = Vec::with_capacity(n_mels);
    for b in 0..n_mels {
        let left = low + (b as f64) * delta;
        let center = low + ((b + 1) as f64) * delta;
        let right = low + ((b + 2) as f64) * delta;
        let mut weights = Vec::new();
        for (k, &m) in fft_mel.iter().enumerate() {
            let up = (m - left) / (center - left);
            let down = (right - m) / (right - center);
            let w = up.min(down).max(0.0);
            if w > 0.0 {
                weights.push((k, w));
            }
        }
        bank.push(weights);
    }
    bank
}

/// Compute 80-bin Kaldi log-mel filterbank features for WeSpeaker ResNet34-LM.
///
/// Exact arithmetic match to `tools/know-who-is-in-this/read-data/kaldi_fbank.py`
/// (and `torchaudio.compliance.kaldi.fbank` as used by pyannote WeSpeaker ResNet34-LM):
/// - float32 input in `[-1, 1]` scaled by `32768.0` (`1 << 15`)
/// - 16 kHz, 25 ms (400) frames, 10 ms (160) shift, 512-point FFT
/// - per-frame DC offset removal, pre-emphasis `0.97` (`shifted[0] = x[0]`), Hamming window
/// - 80 mel bins from `20.0 Hz` to Nyquist (`8000.0 Hz`), linear in `1127 * ln(1 + f/700)` mel space
/// - log power energy floored at `f32::EPSILON` (`1.1920929e-7`), followed by per-utterance CMN.
/// Returns `(frames, data_row_major_frames_x_80)`.
pub fn compute_kaldi_fbank_80(samples_16k: &[f32]) -> (usize, Vec<f32>) {
    const SR: usize = 16_000;
    const WIN_LEN: usize = 400; // 25 ms
    const HOP_LEN: usize = 160; // 10 ms
    const N_FFT: usize = 512;
    const N_MELS: usize = 80;
    const PREEMPH: f64 = 0.97;
    const INT16_SCALE: f64 = 32768.0; // (1 << 15) — required by Kaldi/WeSpeaker!
    const EPSILON: f64 = f32::EPSILON as f64;

    if samples_16k.len() < WIN_LEN {
        return (0, Vec::new());
    }

    let n_frames = 1 + (samples_16k.len() - WIN_LEN) / HOP_LEN;
    let window: Vec<f64> = (0..WIN_LEN)
        .map(|n| 0.54 - 0.46 * (2.0 * PI * (n as f64) / ((WIN_LEN - 1) as f64)).cos())
        .collect();
    let bank = build_kaldi_mel_bank(SR, N_FFT, N_MELS, 20.0, (SR as f64) / 2.0);

    let mut out = vec![0.0_f64; n_frames * N_MELS];
    let mut fft_buf = vec![Complex::new(0.0, 0.0); N_FFT];

    for t in 0..n_frames {
        let start = t * HOP_LEN;
        let slice = &samples_16k[start..start + WIN_LEN];
        let mean: f64 = slice
            .iter()
            .map(|&x| (x as f64) * INT16_SCALE)
            .sum::<f64>()
            / (WIN_LEN as f64);

        for slot in &mut fft_buf {
            *slot = Complex::new(0.0, 0.0);
        }

        let mut prev = (slice[0] as f64) * INT16_SCALE - mean;
        fft_buf[0].re = (prev * (1.0 - PREEMPH)) * window[0];
        for i in 1..WIN_LEN {
            let cur = (slice[i] as f64) * INT16_SCALE - mean;
            let pre = cur - PREEMPH * prev;
            fft_buf[i].re = pre * window[i];
            prev = cur;
        }

        fft_in_place(&mut fft_buf);
        let row = &mut out[t * N_MELS..(t + 1) * N_MELS];
        for (m, weights) in bank.iter().enumerate() {
            let mut energy = 0.0_f64;
            for &(k, w) in weights {
                energy += fft_buf[k].norm_sq() * w;
            }
            row[m] = energy.max(EPSILON).ln();
        }
    }

    // Per-utterance Cepstral Mean Normalization (CMN) in f64, then cast to f32
    let mut out_f32 = vec![0.0_f32; n_frames * N_MELS];
    if n_frames > 0 {
        for m in 0..N_MELS {
            let mut sum = 0.0_f64;
            for t in 0..n_frames {
                sum += out[t * N_MELS + m];
            }
            let mean = sum / (n_frames as f64);
            for t in 0..n_frames {
                out_f32[t * N_MELS + m] = (out[t * N_MELS + m] - mean) as f32;
            }
        }
    }

    (n_frames, out_f32)
}

/// Compute 128-bin NeMo log-mel spectrogram for `istupakov/parakeet-tdt-0.6b-v3-onnx`.
///
/// Matches NeMo `AudioToMelSpectrogramPreprocessor(sample_rate=16000, window_size=0.025,
/// window_stride=0.01, n_fft=512, features=128, preemph=0.97, normalize='per_feature')`.
/// Returns `(n_frames, data_channel_first_128_x_frames)` ready for shape `[1, 128, n_frames]`.
pub fn compute_nemo_mel_128(samples_16k: &[f32]) -> (usize, Vec<f32>) {
    const SR: usize = 16_000;
    const WIN_LEN: usize = 400; // 25 ms
    const HOP_LEN: usize = 160; // 10 ms
    const N_FFT: usize = 512;
    const N_MELS: usize = 128;
    const PREEMPH: f32 = 0.97;
    const LOG_GUARD: f64 = 5.960_464_477_539_063e-8; // 2^-24

    if samples_16k.is_empty() {
        return (0, Vec::new());
    }

    // Pre-emphasis over the full signal (NeMo exact: y[0] = x[0], y[n] = x[n] - 0.97 * x[n-1])
    let mut pre = Vec::with_capacity(samples_16k.len());
    pre.push(samples_16k[0]);
    for i in 1..samples_16k.len() {
        pre.push(samples_16k[i] - PREEMPH * samples_16k[i - 1]);
    }

    // Center-pad by n_fft / 2 = 256 samples on each side (matching torch.stft center=True)
    let pad = N_FFT / 2;
    let mut padded = vec![0.0_f32; pre.len() + 2 * pad];
    padded[pad..pad + pre.len()].copy_from_slice(&pre);

    // Periodic Hann window of length WIN_LEN centered inside N_FFT frame
    let window: Vec<f32> = (0..WIN_LEN)
        .map(|n| (0.5 * (1.0 - (2.0 * PI * (n as f64) / (WIN_LEN as f64)).cos())) as f32)
        .collect();
    let win_offset = (N_FFT - WIN_LEN) / 2;

    let n_frames = if padded.len() >= N_FFT {
        1 + (padded.len() - N_FFT) / HOP_LEN
    } else {
        1
    };

    let bank = build_mel_filterbank(SR, N_FFT, N_MELS, 0.0, (SR as f64) / 2.0, true);
    let mut out = vec![0.0_f32; N_MELS * n_frames];
    let mut frame_buf = vec![0.0_f32; N_FFT];

    for t in 0..n_frames {
        let start = t * HOP_LEN;
        frame_buf.fill(0.0);
        for i in 0..WIN_LEN {
            let idx = start + win_offset + i;
            if idx < padded.len() {
                frame_buf[win_offset + i] = padded[idx] * window[i];
            }
        }
        let power = real_power_spectrum(&frame_buf, N_FFT);
        for (m, weights) in bank.iter().enumerate() {
            let mut energy = 0.0_f64;
            for &(k, w) in weights {
                energy += power[k] * w;
            }
            out[m * n_frames + t] = (energy + LOG_GUARD).ln() as f32;
        }
    }

    // Per-feature mean/std normalization (NeMo `normalize='per_feature'`)
    if n_frames > 1 {
        let nf = n_frames as f64;
        for m in 0..N_MELS {
            let row = &mut out[m * n_frames..(m + 1) * n_frames];
            let mean: f64 = row.iter().map(|&v| v as f64).sum::<f64>() / nf;
            let var: f64 = row
                .iter()
                .map(|&v| {
                    let d = (v as f64) - mean;
                    d * d
                })
                .sum::<f64>()
                / ((n_frames - 1) as f64);
            let inv_std = 1.0 / (var.sqrt() + 1e-5);
            for v in row.iter_mut() {
                *v = (((*v as f64) - mean) * inv_std) as f32;
            }
        }
    }

    (n_frames, out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fft_detects_1000hz_sine_peak() {
        let sr = 16_000.0_f64;
        let n_fft = 512usize;
        let signal: Vec<f32> = (0..n_fft)
            .map(|i| (2.0 * PI * 1000.0 * (i as f64) / sr).sin() as f32)
            .collect();
        let power = real_power_spectrum(&signal, n_fft);
        // 1000 Hz * 512 / 16000 = bin 32
        let (peak_bin, _) = power
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.partial_cmp(b.1).unwrap())
            .unwrap();
        assert_eq!(peak_bin, 32);
    }

    #[test]
    fn kaldi_80_and_nemo_128_produce_finite_features() {
        let sr = 16_000usize;
        let samples: Vec<f32> = (0..sr)
            .map(|i| 0.25 * (2.0 * PI * 440.0 * (i as f64) / (sr as f64)).sin() as f32)
            .collect();

        let (k_frames, k_data) = compute_kaldi_fbank_80(&samples);
        assert!(k_frames >= 95 && k_frames <= 105);
        assert_eq!(k_data.len(), k_frames * 80);
        assert!(k_data.iter().all(|v| v.is_finite()));

        let (n_frames, n_data) = compute_nemo_mel_128(&samples);
        assert!(n_frames >= 95 && n_frames <= 105);
        assert_eq!(n_data.len(), n_frames * 128);
        assert!(n_data.iter().all(|v| v.is_finite()));
    }
}
