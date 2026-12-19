//! Native Rust DSP core for `capture-and-play-live-audio`:
//! 1. Anti-aliased polyphase windowed-sinc PCM16 resampling (arbitrary src -> dst rate).
//! 2. Mic-agnostic acoustic preconditioning (DC removal, 1st-order RC high-pass, clamped RMS normalization).
//! 3. Provenance-guarded speaker-mic adaptation check & poisoned-vector scrubber.

use std::f64::consts::PI;

pub const DEFAULT_ADAPT_GUARD_FLOOR: f64 = 0.50;
pub const DEFAULT_ADAPT_OTHER_REJECT: f64 = 0.72;
pub const DEFAULT_ADAPT_DUPLICATE: f64 = 0.94;
pub const DEFAULT_ADAPT_SURE_BY: f64 = 0.05;
pub const ALLOWED_PROVENANCES: &[&str] = &["live_mic", "push_to_talk", "that_was_me"];

#[inline]
fn gcd_u64(mut a: u64, mut b: u64) -> u64 {
    while b != 0 {
        let t = a % b;
        a = b;
        b = t;
    }
    a
}

#[inline]
fn sinc(x: f64) -> f64 {
    if x.abs() < 1e-12 {
        1.0
    } else {
        let px = PI * x;
        px.sin() / px
    }
}

#[inline]
fn blackman_window(u: f64) -> f64 {
    if u.abs() >= 1.0 {
        return 0.0;
    }
    // Symmetric Blackman window over u in [-1, 1], peak 1.0 at u = 0.
    let angle = PI * (u + 1.0);
    0.42 - 0.5 * angle.cos() + 0.08 * (2.0 * angle).cos()
}

/// Output sample count matching floor(in_len * dst_rate / src_rate).
#[inline]
pub fn resampled_len(in_len: usize, src_rate: u32, dst_rate: u32) -> usize {
    if src_rate == 0 || dst_rate == 0 || in_len == 0 {
        return 0;
    }
    if src_rate == dst_rate {
        return in_len;
    }
    ((in_len as u128 * dst_rate as u128) / src_rate as u128) as usize
}

/// Anti-aliased polyphase windowed-sinc FIR resampler for mono PCM16.
///
/// Uses a Blackman-windowed sinc low-pass filter tuned below the lower Nyquist
/// rate (0.94 * min(1, dst/src)), eliminating aliasing distortion that degrades
/// WeSpeaker voice embeddings while preserving speech formants and DC gain.
pub fn resample_pcm16(input: &[i16], src_rate: u32, dst_rate: u32) -> Vec<i16> {
    let out_len = resampled_len(input.len(), src_rate, dst_rate);
    if out_len == 0 {
        return Vec::new();
    }
    if src_rate == dst_rate {
        return input.to_vec();
    }

    let mut out = vec![0i16; out_len];
    resample_pcm16_into(input, src_rate, dst_rate, &mut out);
    out
}

/// Resample mono PCM16 into caller-supplied output slice `out` (returns samples written).
pub fn resample_pcm16_into(input: &[i16], src_rate: u32, dst_rate: u32, out: &mut [i16]) -> usize {
    let out_len = resampled_len(input.len(), src_rate, dst_rate).min(out.len());
    if out_len == 0 {
        return 0;
    }
    if src_rate == dst_rate {
        out[..out_len].copy_from_slice(&input[..out_len]);
        return out_len;
    }

    let in_len = input.len();
    let ratio = dst_rate as f64 / src_rate as f64;
    let inv_ratio = src_rate as f64 / dst_rate as f64;
    let cutoff = if ratio < 1.0 { ratio * 0.94 } else { 0.94 };
    let half_taps: isize = if ratio < 1.0 {
        ((16.0 / ratio).ceil() as isize).clamp(16, 64)
    } else {
        16
    };
    let half_taps_f = half_taps as f64;
    let g = gcd_u64(src_rate as u64, dst_rate as u64);
    let p_up = (dst_rate as u64 / g) as usize;
    let q_down = (src_rate as u64 / g) as usize;

    // Fast path: precompute exact polyphase FIR tables when phase count is small (e.g. 24k->16k = 2 phases,
    // 48k->16k = 1 phase, 44.1k->16k = 160 phases). Zero sin/cos inside the inner audio loop!
    if p_up <= 256 {
        let taps_per_phase = (2 * half_taps + 1) as usize;
        let mut tables = vec![0.0f64; p_up * taps_per_phase];
        let mut phase_sums = vec![0.0f64; p_up];
        for phase in 0..p_up {
            // Output index i with i % p_up == phase has fractional input offset:
            // frac = ((phase * q_down) % p_up) / p_up
            let frac = ((phase * q_down) % p_up) as f64 / p_up as f64;
            let base = phase * taps_per_phase;
            let mut wsum = 0.0f64;
            for k in -half_taps..=half_taps {
                let dx = k as f64 - frac;
                let w = blackman_window(dx / half_taps_f) * sinc(cutoff * dx) * cutoff;
                tables[base + (k + half_taps) as usize] = w;
                wsum += w;
            }
            if wsum.abs() > 1e-12 {
                for t in 0..taps_per_phase {
                    tables[base + t] /= wsum;
                }
            }
            phase_sums[phase] = wsum;
        }

        let in_len_i = in_len as isize;
        for i in 0..out_len {
            let phase = i % p_up;
            let center = ((i as u128 * q_down as u128) / p_up as u128) as isize;
            let kernel = &tables[phase * taps_per_phase..(phase + 1) * taps_per_phase];

            let acc = if center >= half_taps && center + half_taps < in_len_i {
                // Interior fast path: zero bounds checks!
                let start = (center - half_taps) as usize;
                let slice = &input[start..start + taps_per_phase];
                let mut s = 0.0f64;
                for (sample, &coeff) in slice.iter().zip(kernel.iter()) {
                    s += (*sample as f64) * coeff;
                }
                s
            } else {
                // Edge clamp preserves DC without boundary dip.
                let mut s = 0.0f64;
                for (t, &coeff) in kernel.iter().enumerate() {
                    let idx = (center + t as isize - half_taps).clamp(0, in_len_i - 1) as usize;
                    s += (input[idx] as f64) * coeff;
                }
                s
            };
            out[i] = acc.round().clamp(-32768.0, 32767.0) as i16;
        }
        return out_len;
    }

    // General arbitrary-rate fallback (e.g. non-standard clock drift rates)
    let in_len_i = in_len as isize;
    for i in 0..out_len {
        let pos = (i as f64) * inv_ratio;
        let center = pos.floor() as isize;
        let frac = pos - (center as f64);
        let mut acc = 0.0f64;
        let mut wsum = 0.0f64;
        for k in -half_taps..=half_taps {
            let dx = k as f64 - frac;
            let w = blackman_window(dx / half_taps_f) * sinc(cutoff * dx) * cutoff;
            let idx = (center + k).clamp(0, in_len_i - 1) as usize;
            acc += (input[idx] as f64) * w;
            wsum += w;
        }
        let val = if wsum.abs() > 1e-12 { acc / wsum } else { 0.0 };
        out[i] = val.round().clamp(-32768.0, 32767.0) as i16;
    }
    out_len
}

/// Remove DC offset and apply exact O(N) causal 1st-order RC high-pass filter.
pub fn dc_remove_and_highpass(samples: &[f32], sample_rate: u32, highpass_hz: f32) -> Vec<f32> {
    if samples.is_empty() {
        return Vec::new();
    }
    let mean = samples.iter().map(|&s| s as f64).sum::<f64>() / (samples.len() as f64);
    let mut out = vec![0.0f32; samples.len()];
    if samples.len() == 1 || highpass_hz <= 0.0 || sample_rate == 0 {
        for (o, &s) in out.iter_mut().zip(samples.iter()) {
            *o = (s as f64 - mean) as f32;
        }
        return out;
    }
    let rc = 1.0 / (2.0 * PI * (highpass_hz as f64));
    let dt = 1.0 / (sample_rate as f64);
    let alpha = rc / (rc + dt);

    let mut prev_x = samples[0] as f64 - mean;
    let mut prev_y = alpha * prev_x;
    out[0] = prev_y as f32;
    for i in 1..samples.len() {
        let x = samples[i] as f64 - mean;
        let y = alpha * (prev_y + x - prev_x);
        out[i] = y as f32;
        prev_x = x;
        prev_y = y;
    }
    out
}

/// Mic-agnostic acoustic preconditioning: DC removal + RC high-pass + clamped RMS normalization.
pub fn precondition_f32(
    samples: &[f32],
    sample_rate: u32,
    highpass_hz: f32,
    target_dbfs: f32,
    min_active_rms: f32,
    min_gain: f32,
    max_gain: f32,
) -> Vec<f32> {
    let mut y = dc_remove_and_highpass(samples, sample_rate, highpass_hz);
    if y.is_empty() {
        return y;
    }
    let mean_sq = y.iter().map(|&v| (v as f64) * (v as f64)).sum::<f64>() / (y.len() as f64);
    let rms = mean_sq.sqrt();
    if rms < (min_active_rms as f64) {
        return y;
    }
    let target_rms = 10.0f64.powf((target_dbfs as f64) / 20.0);
    let gain = (target_rms / rms).clamp(min_gain as f64, max_gain as f64);
    for v in &mut y {
        *v = ((*v as f64) * gain).clamp(-1.0, 1.0) as f32;
    }
    y
}

#[inline]
pub fn dot(a: &[f64], b: &[f64]) -> f64 {
    a.iter().zip(b.iter()).map(|(&x, &y)| x * y).sum()
}

pub fn unit_centroid(vectors: &[Vec<f64>]) -> Option<Vec<f64>> {
    if vectors.is_empty() || vectors[0].is_empty() {
        return None;
    }
    let dim = vectors[0].len();
    let mut acc = vec![0.0f64; dim];
    let mut count = 0usize;
    for v in vectors {
        if v.len() != dim {
            continue;
        }
        for (a, &x) in acc.iter_mut().zip(v.iter()) {
            *a += x;
        }
        count += 1;
    }
    if count == 0 {
        return None;
    }
    let norm = acc.iter().map(|&x| x * x).sum::<f64>().sqrt();
    if !norm.is_finite() || norm <= 1e-12 {
        return None;
    }
    for a in &mut acc {
        *a /= norm;
    }
    Some(acc)
}

#[derive(Debug, Clone, PartialEq)]
pub struct AdaptGuardDecision {
    pub allowed: bool,
    pub reason: &'static str,
    pub owner_score: f64,
    pub enrolled_score: f64,
    pub other_score: f64,
}

/// Provenance-guarded owner mic adaptation gate:
/// - Requires live-mic provenance (`live_mic`, `push_to_talk`, `that_was_me`) — never synthetic/test WAVs.
/// - Rejects if strongly matching another enrolled person (`other_score >= other_reject`).
/// - Rejects if candidate similarity to consented enrolled samples/centroid is below `adapt_guard_floor` (`>= 0.50`).
/// - Rejects if margin over best other enrolled person is below `sure_by` (`0.05`).
/// - Skips redundant write if already closely covered (`best_all_owner >= duplicate_threshold`).
#[allow(clippy::too_many_arguments)]
pub fn check_adapt_guard(
    candidate: &[f64],
    enrolled_samples: &[Vec<f64>],
    all_owner_samples: &[Vec<f64>],
    other_samples: &[Vec<f64>],
    provenance: &str,
    adapt_guard_floor: f64,
    other_reject: f64,
    duplicate_threshold: f64,
    sure_by: f64,
) -> AdaptGuardDecision {
    let prov_norm = provenance.trim().to_ascii_lowercase();
    if !ALLOWED_PROVENANCES.iter().any(|&p| p == prov_norm) {
        return AdaptGuardDecision {
            allowed: false,
            reason: "invalid_provenance",
            owner_score: -1.0,
            enrolled_score: -1.0,
            other_score: -1.0,
        };
    }

    let max_other = other_samples
        .iter()
        .map(|s| dot(candidate, s))
        .fold(-1.0f64, f64::max);

    let max_enrolled = enrolled_samples
        .iter()
        .map(|s| dot(candidate, s))
        .fold(-1.0f64, f64::max);
    let centroid_score = unit_centroid(enrolled_samples)
        .map(|c| dot(candidate, &c))
        .unwrap_or(-1.0);
    let enrolled_score = max_enrolled.max(centroid_score);

    let best_all_owner = all_owner_samples
        .iter()
        .map(|s| dot(candidate, s))
        .fold(-1.0f64, f64::max)
        .max(enrolled_score);

    if max_other >= other_reject {
        return AdaptGuardDecision {
            allowed: false,
            reason: "matches_other_person",
            owner_score: best_all_owner,
            enrolled_score,
            other_score: max_other,
        };
    }
    if enrolled_samples.is_empty() || enrolled_score < adapt_guard_floor {
        return AdaptGuardDecision {
            allowed: false,
            reason: "below_owner_floor",
            owner_score: best_all_owner,
            enrolled_score,
            other_score: max_other,
        };
    }
    if !other_samples.is_empty() && (enrolled_score - max_other) < sure_by {
        return AdaptGuardDecision {
            allowed: false,
            reason: "ambiguous_with_other",
            owner_score: best_all_owner,
            enrolled_score,
            other_score: max_other,
        };
    }
    if best_all_owner >= duplicate_threshold {
        return AdaptGuardDecision {
            allowed: false,
            reason: "already_covered",
            owner_score: best_all_owner,
            enrolled_score,
            other_score: max_other,
        };
    }

    AdaptGuardDecision {
        allowed: true,
        reason: "ok",
        owner_score: best_all_owner,
        enrolled_score,
        other_score: max_other,
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct ScrubResult {
    pub kept_adapted_indices: Vec<usize>,
    pub removed_adapted_indices: Vec<usize>,
    pub removed_scores: Vec<f64>,
}

/// Inspect rolling adapted vectors `samples[enrolled_count..]` against consented
/// enrolled vectors `samples[..enrolled_count]` and identify any poisoned vectors
/// whose similarity to the enrolled centroid/samples falls below `floor`.
pub fn scrub_poisoned_adapted(
    samples: &[Vec<f64>],
    enrolled_count: usize,
    floor: f64,
) -> ScrubResult {
    let ec = enrolled_count.min(samples.len());
    if ec == 0 || ec >= samples.len() {
        return ScrubResult {
            kept_adapted_indices: Vec::new(),
            removed_adapted_indices: Vec::new(),
            removed_scores: Vec::new(),
        };
    }
    let enrolled = &samples[..ec];
    let centroid = unit_centroid(enrolled);
    let mut kept = Vec::new();
    let mut removed = Vec::new();
    let mut removed_scores = Vec::new();

    for (offset, vec) in samples[ec..].iter().enumerate() {
        let max_sim = enrolled.iter().map(|e| dot(vec, e)).fold(-1.0f64, f64::max);
        let c_sim = centroid.as_ref().map(|c| dot(vec, c)).unwrap_or(-1.0);
        let best = max_sim.max(c_sim);
        if best >= floor {
            kept.push(ec + offset);
        } else {
            removed.push(ec + offset);
            removed_scores.push((best * 10000.0).round() / 10000.0);
        }
    }

    ScrubResult {
        kept_adapted_indices: kept,
        removed_adapted_indices: removed,
        removed_scores,
    }
}

// ------------------------------------------------------------------ C ABI FFI

/// C ABI entry point for zero-overhead PCM16 resampling via `ctypes`.
/// Returns number of output samples written (or required output length when `out_ptr` is null).
///
/// # Safety
/// `in_ptr` must point to `in_len` valid `i16` values (unless `in_len == 0`).
/// If `out_ptr` is non-null, it must point to at least `out_cap` writable `i16` values.
#[no_mangle]
pub unsafe extern "C" fn live_audio_resample_pcm16(
    in_ptr: *const i16,
    in_len: usize,
    src_rate: u32,
    dst_rate: u32,
    out_ptr: *mut i16,
    out_cap: usize,
) -> usize {
    let needed = resampled_len(in_len, src_rate, dst_rate);
    if out_ptr.is_null() || needed == 0 {
        return needed;
    }
    if in_ptr.is_null() {
        return 0;
    }
    let input = std::slice::from_raw_parts(in_ptr, in_len);
    let out = std::slice::from_raw_parts_mut(out_ptr, out_cap);
    resample_pcm16_into(input, src_rate, dst_rate, out)
}

/// C ABI entry point for acoustic preconditioning (DC removal + RC highpass + clamped RMS norm).
///
/// # Safety
/// `in_ptr` and `out_ptr` must each point to `len` valid `f32` values (when `len > 0`).
#[no_mangle]
pub unsafe extern "C" fn live_audio_precondition_f32(
    in_ptr: *const f32,
    len: usize,
    sample_rate: u32,
    highpass_hz: f32,
    target_dbfs: f32,
    min_active_rms: f32,
    min_gain: f32,
    max_gain: f32,
    out_ptr: *mut f32,
) -> usize {
    if len == 0 || in_ptr.is_null() || out_ptr.is_null() {
        return 0;
    }
    let input = std::slice::from_raw_parts(in_ptr, len);
    let conditioned = precondition_f32(
        input,
        sample_rate,
        highpass_hz,
        target_dbfs,
        min_active_rms,
        min_gain,
        max_gain,
    );
    let out = std::slice::from_raw_parts_mut(out_ptr, len);
    out.copy_from_slice(&conditioned);
    len
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sine_i16(freq_hz: f64, rate: u32, secs: f64, amp: f64) -> Vec<i16> {
        let n = (rate as f64 * secs).round() as usize;
        (0..n)
            .map(|i| {
                let t = i as f64 / rate as f64;
                ((2.0 * PI * freq_hz * t).sin() * amp * 32767.0)
                    .round()
                    .clamp(-32768.0, 32767.0) as i16
            })
            .collect()
    }

    fn rms_i16(samples: &[i16]) -> f64 {
        if samples.is_empty() {
            return 0.0;
        }
        let s: f64 = samples
            .iter()
            .map(|&x| {
                let f = x as f64 / 32768.0;
                f * f
            })
            .sum();
        (s / samples.len() as f64).sqrt()
    }

    #[test]
    fn resampler_attenuates_above_nyquist_aliasing_by_over_40db() {
        // A 10 kHz tone at 24 kHz is above 16 kHz Nyquist (8 kHz).
        // Naive linear decimation folds it down to 6 kHz at huge amplitude;
        // our anti-aliased windowed-sinc filter must crush it by > 40 dB!
        let high_tone = sine_i16(10_000.0, 24_000, 0.5, 0.8);
        let down = resample_pcm16(&high_tone, 24_000, 16_000);
        assert_eq!(down.len(), 8_000);
        // Trim edges (25 ms) to inspect steady-state stopband attenuation.
        let steady = &down[400..down.len() - 400];
        let in_rms = rms_i16(&high_tone);
        let out_rms = rms_i16(steady);
        let atten_db = 20.0 * (in_rms / out_rms.max(1e-9)).log10();
        assert!(atten_db > 40.0, "expected >40 dB stopband attenuation, got {atten_db:.2} dB");
    }

    #[test]
    fn resampler_preserves_speech_formant_band_faithfully() {
        let speech_tone = sine_i16(1_000.0, 24_000, 0.5, 0.6);
        let down = resample_pcm16(&speech_tone, 24_000, 16_000);
        assert_eq!(down.len(), 8_000);
        let in_rms = rms_i16(&speech_tone[600..speech_tone.len() - 600]);
        let out_rms = rms_i16(&down[400..down.len() - 400]);
        let diff_pct = ((out_rms - in_rms) / in_rms).abs() * 100.0;
        assert!(diff_pct < 0.5, "speech tone amplitude drifted by {diff_pct:.3}%");
    }

    #[test]
    fn resampler_handles_all_common_and_edge_rates() {
        let s = sine_i16(440.0, 48_000, 0.1, 0.5);
        assert_eq!(resample_pcm16(&s, 48_000, 16_000).len(), 1_600);
        assert_eq!(resample_pcm16(&s, 48_000, 24_000).len(), 2_400);
        assert_eq!(resample_pcm16(&s, 48_000, 48_000), s);
        assert_eq!(resample_pcm16(&[], 24_000, 16_000), Vec::<i16>::new());
        // Arbitrary rate fallback (prime rate > 256)
        assert_eq!(resample_pcm16(&s, 44_100, 16_000).len(), resampled_len(s.len(), 44_100, 16_000));
        assert_eq!(resample_pcm16(&s, 48_000, 16_007).len(), resampled_len(s.len(), 48_000, 16_007));
    }

    #[test]
    fn precondition_removes_dc_highpasses_rumble_and_clamps_silence() {
        let sr = 16_000u32;
        let n = 32_000usize;
        let quiet: Vec<f32> = (0..n)
            .map(|i| {
                let t = i as f32 / sr as f32;
                0.02 * (2.0 * std::f32::consts::PI * 300.0 * t).sin()
                    + 0.15
                    + 0.04 * (2.0 * std::f32::consts::PI * 20.0 * t).sin()
            })
            .collect();
        let c = precondition_f32(&quiet, sr, 80.0, -20.0, 1e-3, 0.1, 10.0);
        let mean: f32 = c.iter().sum::<f32>() / c.len() as f32;
        assert!(mean.abs() < 1e-3, "DC not removed: {mean}");
        let rms = (c.iter().map(|&v| (v as f64) * (v as f64)).sum::<f64>() / c.len() as f64).sqrt();
        assert!((rms - 0.1).abs() < 0.015, "RMS not normalized near 0.1: {rms}");

        let silence: Vec<f32> = (0..16_000)
            .map(|i| 1e-4 * (2.0 * std::f32::consts::PI * 300.0 * i as f32 / sr as f32).sin())
            .collect();
        let c_sil = precondition_f32(&silence, sr, 80.0, -20.0, 1e-3, 0.1, 10.0);
        let sil_rms = (c_sil.iter().map(|&v| (v as f64) * (v as f64)).sum::<f64>() / c_sil.len() as f64).sqrt();
        assert!(sil_rms < 1e-3, "silence was amplified: {sil_rms}");
    }

    fn unit_axis_mix(pairs: &[(usize, f64)]) -> Vec<f64> {
        let mut v = vec![0.0; 256];
        for &(idx, val) in pairs {
            v[idx] = val;
        }
        let norm = v.iter().map(|x| x * x).sum::<f64>().sqrt();
        for x in &mut v {
            *x /= norm;
        }
        v
    }

    #[test]
    fn adapt_guard_blocks_synthetic_and_low_similarity_poisoning_while_allowing_shifted_mic() {
        let enrolled = vec![unit_axis_mix(&[(0, 1.0)])];
        let other = vec![unit_axis_mix(&[(1, 1.0)])];

        // 1. Shifted live AirPods mic (cosine 0.56 with owner, 0.0 with other) -> ALLOWED
        let shifted = unit_axis_mix(&[(0, 0.56), (2, 0.8285)]);
        let ok = check_adapt_guard(
            &shifted,
            &enrolled,
            &enrolled,
            &other,
            "push_to_talk",
            DEFAULT_ADAPT_GUARD_FLOOR,
            DEFAULT_ADAPT_OTHER_REJECT,
            DEFAULT_ADAPT_DUPLICATE,
            DEFAULT_ADAPT_SURE_BY,
        );
        assert!(ok.allowed, "{ok:?}");

        // 2. Synthetic voice-bench clip (cosine 0.19 with owner) -> REFUSED!
        let poison = unit_axis_mix(&[(0, 0.19), (3, 0.9818)]);
        let bad = check_adapt_guard(
            &poison,
            &enrolled,
            &enrolled,
            &other,
            "push_to_talk",
            DEFAULT_ADAPT_GUARD_FLOOR,
            DEFAULT_ADAPT_OTHER_REJECT,
            DEFAULT_ADAPT_DUPLICATE,
            DEFAULT_ADAPT_SURE_BY,
        );
        assert!(!bad.allowed);
        assert_eq!(bad.reason, "below_owner_floor");

        // 3. Synthetic/test provenance even with high similarity -> REFUSED!
        let bad_prov = check_adapt_guard(
            &shifted,
            &enrolled,
            &enrolled,
            &other,
            "synthetic",
            DEFAULT_ADAPT_GUARD_FLOOR,
            DEFAULT_ADAPT_OTHER_REJECT,
            DEFAULT_ADAPT_DUPLICATE,
            DEFAULT_ADAPT_SURE_BY,
        );
        assert!(!bad_prov.allowed);
        assert_eq!(bad_prov.reason, "invalid_provenance");

        // 4. Other enrolled speaker -> REFUSED!
        let colleague = unit_axis_mix(&[(1, 0.85), (2, 0.5268)]);
        let bad_other = check_adapt_guard(
            &colleague,
            &enrolled,
            &enrolled,
            &other,
            "live_mic",
            DEFAULT_ADAPT_GUARD_FLOOR,
            DEFAULT_ADAPT_OTHER_REJECT,
            DEFAULT_ADAPT_DUPLICATE,
            DEFAULT_ADAPT_SURE_BY,
        );
        assert!(!bad_other.allowed);
        assert_eq!(bad_other.reason, "matches_other_person");
    }

    #[test]
    fn scrub_poisoned_adapted_removes_corrupted_vectors_and_keeps_valid_ones() {
        let e0 = unit_axis_mix(&[(0, 1.0)]);
        let good_adapted = unit_axis_mix(&[(0, 0.65), (2, 0.76)]);
        let poison_bench = unit_axis_mix(&[(0, 0.19), (3, 0.98)]);
        let samples = vec![e0, poison_bench, good_adapted];
        let res = scrub_poisoned_adapted(&samples, 1, 0.50);
        assert_eq!(res.removed_adapted_indices, vec![1]);
        assert_eq!(res.kept_adapted_indices, vec![2]);
        assert_eq!(res.removed_scores.len(), 1);
        assert!(res.removed_scores[0] < 0.25);
    }
}
