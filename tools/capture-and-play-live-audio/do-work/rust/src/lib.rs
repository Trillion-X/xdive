//! Native Rust DSP core for `capture-and-play-live-audio`:
//! 1. Anti-aliased polyphase windowed-sinc PCM16 resampling (arbitrary src -> dst rate).
//! 2. Mic-agnostic acoustic preconditioning (DC removal, 1st-order RC high-pass, clamped RMS normalization).
//! 3. Provenance-guarded speaker-mic adaptation check & poisoned-vector scrubber.
//! 4. Procedural 24kHz/48kHz chimes, botless dual-stream recorder, CoreAudio output route latency,
//!    open-DATA STT/TTS registries, early transcription, speech-speed grammar, and silent words.

pub mod botless_recorder;
pub mod chimes;
pub mod early;
pub mod error;
pub mod ffi_ops;
pub mod output_device;
pub mod silent_words;
pub mod speak;
pub mod stt;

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

// ------------------------------------------------------------------ Acoustic / Sound Gesture DSP

pub const ACOUSTIC_SAMPLE_RATE: u32 = 16_000;
pub const ACOUSTIC_FFT_SIZE: usize = 256;
pub const ACOUSTIC_FFT_BINS: usize = ACOUSTIC_FFT_SIZE / 2 + 1;
pub const ACOUSTIC_MEL_BANDS: usize = 12;
pub const ACOUSTIC_MAX_TEMPLATES: usize = 64;
pub const ACOUSTIC_MAX_PULSES: usize = 16;
/// Claps, knocks and snaps count only as one group on its own: this long without another hit after it...
const SETTLE_MS: u64 = 460;
/// ...and this long without one before it.
const QUIET_BEFORE_MS: u64 = 700;
/// A hit that stays loud for longer (in 20 ms frames) is a voice or music.
const MAX_LOUD_FRAMES: u16 = 5;

/// Open-DATA acoustic gesture template.
///
/// Unified schema for BOTH built-in sound gestures (`single_snap`, `double_snap`,
/// `triple_clap`, `desk_knock`, `whistle_up`, `shhh`) and user-recorded 3-take custom
/// sounds — zero closed enums!
#[derive(Debug, Clone, PartialEq)]
pub struct AcousticGestureTemplate {
    pub id: String,
    pub label: String,
    pub kind: String, // "builtin" | "recorded"
    pub pulse_count: u8, // 0 = sustained (whistle/shhh/hum), 1..=8 = impulsive pulses
    pub min_gap_ms: u32,
    pub max_gap_ms: u32,
    pub min_centroid_hz: f32,
    pub max_centroid_hz: f32,
    pub min_crest: f32,
    pub min_duration_ms: u32,
    pub min_tonality: f32,
    pub max_tonality: f32, // <= 0.0 means unconstrained
    pub min_pitch_delta_hz: f32,
    pub min_zcr: f32,
    pub mel_embedding: [f32; ACOUSTIC_MEL_BANDS],
    pub has_mel_embedding: bool,
    pub min_mel_cosine: f32,
    pub cooldown_ms: u32,
}

impl Default for AcousticGestureTemplate {
    fn default() -> Self {
        Self {
            id: String::new(),
            label: String::new(),
            kind: "builtin".to_string(),
            pulse_count: 1,
            min_gap_ms: 0,
            max_gap_ms: 0,
            min_centroid_hz: 150.0,
            max_centroid_hz: 7500.0,
            min_crest: 3.0,
            min_duration_ms: 0,
            min_tonality: 0.0,
            max_tonality: 0.0,
            min_pitch_delta_hz: 0.0,
            min_zcr: 0.0,
            mel_embedding: [0.0; ACOUSTIC_MEL_BANDS],
            has_mel_embedding: false,
            min_mel_cosine: 0.80,
            cooldown_ms: 500,
        }
    }
}

/// Canonical built-in acoustic gesture templates JSON loaded at compile time
/// from `read-data/sound-gestures.json` (single source of truth).
pub const BUILTIN_SOUND_GESTURES_JSON: &str =
    include_str!("../../../read-data/sound-gestures.json");

/// Default built-in acoustic gesture templates loaded from canonical `read-data/sound-gestures.json`.
pub fn builtin_sound_gesture_templates() -> Vec<AcousticGestureTemplate> {
    parse_templates_json(BUILTIN_SOUND_GESTURES_JSON)
}

/// Zero-allocation stack-only per-frame acoustic features.
#[derive(Debug, Clone, Copy, Default)]
pub struct AcousticFrameFeatures {
    pub rms: f32,
    pub peak: f32,
    pub crest: f32,
    pub zcr: f32,
    pub centroid_hz: f32,
    pub flux: f32,
    pub tonality: f32,
    pub peak_freq_hz: f32,
    pub mel_12: [f32; ACOUSTIC_MEL_BANDS],
}

#[derive(Debug, Clone, Copy, Default)]
struct PulseEvent {
    ts_ms: u64,
    rms: f32,
    peak: f32,
    crest: f32,
    centroid_hz: f32,
    mel_12: [f32; ACOUSTIC_MEL_BANDS],
    /// Frames that stayed loud after the hit. A clap or knock dies away at once; a spoken syllable does not.
    loud_frames: u16,
}

/// Zero-allocation match emitted from `AcousticGestureDetector::process_frame`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AcousticMatch {
    pub template_index: usize,
    pub confidence: f32,
    pub pulses: u8,
    pub centroid_hz: f32,
    pub crest: f32,
    pub mel_cosine: f32,
    pub latency_us: u32,
}

#[inline]
fn hz_to_mel(hz: f32) -> f32 {
    2595.0 * (1.0 + hz / 700.0).log10()
}

#[inline]
fn mel_to_hz(mel: f32) -> f32 {
    700.0 * (10.0f32.powf(mel / 2595.0) - 1.0)
}

#[inline]
pub fn mel_cosine_12(a: &[f32; ACOUSTIC_MEL_BANDS], b: &[f32; ACOUSTIC_MEL_BANDS]) -> f32 {
    let mut dot_p = 0.0f32;
    let mut na = 0.0f32;
    let mut nb = 0.0f32;
    for i in 0..ACOUSTIC_MEL_BANDS {
        dot_p += a[i] * b[i];
        na += a[i] * a[i];
        nb += b[i] * b[i];
    }
    let denom = (na * nb).sqrt();
    if denom <= 1e-8 {
        0.0
    } else {
        (dot_p / denom).clamp(-1.0, 1.0)
    }
}

#[inline]
fn l2_normalize_12(v: &mut [f32; ACOUSTIC_MEL_BANDS]) {
    let mut sq = 0.0f32;
    for &x in v.iter() {
        sq += x * x;
    }
    let n = sq.sqrt();
    if n > 1e-8 {
        let inv = 1.0 / n;
        for x in v.iter_mut() {
            *x *= inv;
        }
    }
}

/// Precomputed fixed-buffer acoustic DSP tables (zero heap allocations in hot loop).
struct AcousticDspTables {
    hann: [f32; ACOUSTIC_FFT_SIZE],
    bit_rev: [u8; ACOUSTIC_FFT_SIZE],
    twiddle_cos: [f32; ACOUSTIC_FFT_SIZE / 2],
    twiddle_sin: [f32; ACOUSTIC_FFT_SIZE / 2],
    mel_filters: [[f32; ACOUSTIC_FFT_BINS]; ACOUSTIC_MEL_BANDS],
}

impl AcousticDspTables {
    fn new() -> Self {
        let mut hann = [0.0f32; ACOUSTIC_FFT_SIZE];
        for i in 0..ACOUSTIC_FFT_SIZE {
            let phase = (2.0 * PI * i as f64) / ((ACOUSTIC_FFT_SIZE - 1) as f64);
            hann[i] = (0.5 * (1.0 - phase.cos())) as f32;
        }

        let mut bit_rev = [0u8; ACOUSTIC_FFT_SIZE];
        for i in 0..ACOUSTIC_FFT_SIZE {
            let mut x = i;
            let mut r = 0usize;
            for _ in 0..8 {
                r = (r << 1) | (x & 1);
                x >>= 1;
            }
            bit_rev[i] = r as u8;
        }

        let mut twiddle_cos = [0.0f32; ACOUSTIC_FFT_SIZE / 2];
        let mut twiddle_sin = [0.0f32; ACOUSTIC_FFT_SIZE / 2];
        for k in 0..(ACOUSTIC_FFT_SIZE / 2) {
            let angle = -2.0 * PI * (k as f64) / (ACOUSTIC_FFT_SIZE as f64);
            twiddle_cos[k] = angle.cos() as f32;
            twiddle_sin[k] = angle.sin() as f32;
        }

        let mel_low = hz_to_mel(125.0);
        let mel_high = hz_to_mel(7800.0);
        let mut edges_hz = [0.0f32; ACOUSTIC_MEL_BANDS + 2];
        for i in 0..(ACOUSTIC_MEL_BANDS + 2) {
            let frac = i as f32 / (ACOUSTIC_MEL_BANDS + 1) as f32;
            edges_hz[i] = mel_to_hz(mel_low + frac * (mel_high - mel_low));
        }

        let bin_hz = ACOUSTIC_SAMPLE_RATE as f32 / ACOUSTIC_FFT_SIZE as f32; // 62.5 Hz
        let mut mel_filters = [[0.0f32; ACOUSTIC_FFT_BINS]; ACOUSTIC_MEL_BANDS];
        for b in 0..ACOUSTIC_MEL_BANDS {
            let f_l = edges_hz[b];
            let f_c = edges_hz[b + 1];
            let f_r = edges_hz[b + 2];
            let mut sum = 0.0f32;
            for k in 1..ACOUSTIC_FFT_BINS {
                let f = k as f32 * bin_hz;
                let w = if f > f_l && f <= f_c {
                    (f - f_l) / (f_c - f_l).max(1e-3)
                } else if f > f_c && f < f_r {
                    (f_r - f) / (f_r - f_c).max(1e-3)
                } else {
                    0.0
                };
                mel_filters[b][k] = w;
                sum += w;
            }
            if sum <= 1e-6 {
                let nearest = ((f_c / bin_hz).round() as usize).clamp(1, ACOUSTIC_FFT_BINS - 1);
                mel_filters[b][nearest] = 1.0;
                sum = 1.0;
            }
            let inv = 1.0 / sum;
            for k in 1..ACOUSTIC_FFT_BINS {
                mel_filters[b][k] *= inv;
            }
        }

        Self {
            hann,
            bit_rev,
            twiddle_cos,
            twiddle_sin,
            mel_filters,
        }
    }

    #[inline]
    fn fft_256(&self, re: &mut [f32; ACOUSTIC_FFT_SIZE], im: &mut [f32; ACOUSTIC_FFT_SIZE]) {
        // Bit-reversal swap
        for i in 0..ACOUSTIC_FFT_SIZE {
            let j = self.bit_rev[i] as usize;
            if i < j {
                re.swap(i, j);
                im.swap(i, j);
            }
        }
        // Iterative Cooley-Tukey stages
        let mut len = 2usize;
        while len <= ACOUSTIC_FFT_SIZE {
            let half = len >> 1;
            let step = ACOUSTIC_FFT_SIZE / len;
            let mut i = 0usize;
            while i < ACOUSTIC_FFT_SIZE {
                for j in 0..half {
                    let tw = j * step;
                    let wr = self.twiddle_cos[tw];
                    let wi = self.twiddle_sin[tw];
                    let idx_a = i + j;
                    let idx_b = idx_a + half;
                    let u_re = re[idx_a];
                    let u_im = im[idx_a];
                    let b_re = re[idx_b];
                    let b_im = im[idx_b];
                    let v_re = b_re * wr - b_im * wi;
                    let v_im = b_re * wi + b_im * wr;
                    re[idx_a] = u_re + v_re;
                    im[idx_a] = u_im + v_im;
                    re[idx_b] = u_re - v_re;
                    im[idx_b] = u_im - v_im;
                }
                i += len;
            }
            len <<= 1;
        }
    }
}

/// Real-time sub-1ms acoustic gesture detector with fixed ring buffers and
/// zero heap allocations in `process_frame`.
pub struct AcousticGestureDetector {
    tables: AcousticDspTables,
    templates: Vec<AcousticGestureTemplate>,
    // Fixed scratch buffers for zero-alloc hot path
    fft_re: [f32; ACOUSTIC_FFT_SIZE],
    fft_im: [f32; ACOUSTIC_FFT_SIZE],
    mag: [f32; ACOUSTIC_FFT_BINS],
    prev_mag: [f32; ACOUSTIC_FFT_BINS],
    // Fixed pulse ring buffer
    pulses: [PulseEvent; ACOUSTIC_MAX_PULSES],
    pulse_len: usize,
    // Per-template runtime state (capped at ACOUSTIC_MAX_TEMPLATES)
    last_fired_ms: [u64; ACOUSTIC_MAX_TEMPLATES],
    has_fired: [bool; ACOUSTIC_MAX_TEMPLATES],
    sustained_frames: [u16; ACOUSTIC_MAX_TEMPLATES],
    sustained_start_ms: [u64; ACOUSTIC_MAX_TEMPLATES],
    sustained_start_freq: [f32; ACOUSTIC_MAX_TEMPLATES],
    sustained_mel_acc: [[f32; ACOUSTIC_MEL_BANDS]; ACOUSTIC_MAX_TEMPLATES],
    // Envelope state
    noise_floor_rms: f32,
    prev_rms: f32,
    in_pulse: bool,
    last_pulse_ts_ms: u64,
    last_pulse_rms: f32,
    last_features: AcousticFrameFeatures,
}

impl AcousticGestureDetector {
    pub fn new(mut templates: Vec<AcousticGestureTemplate>) -> Self {
        templates.truncate(ACOUSTIC_MAX_TEMPLATES);
        Self {
            tables: AcousticDspTables::new(),
            templates,
            fft_re: [0.0; ACOUSTIC_FFT_SIZE],
            fft_im: [0.0; ACOUSTIC_FFT_SIZE],
            mag: [0.0; ACOUSTIC_FFT_BINS],
            prev_mag: [0.0; ACOUSTIC_FFT_BINS],
            pulses: [PulseEvent::default(); ACOUSTIC_MAX_PULSES],
            pulse_len: 0,
            last_fired_ms: [0; ACOUSTIC_MAX_TEMPLATES],
            has_fired: [false; ACOUSTIC_MAX_TEMPLATES],
            sustained_frames: [0; ACOUSTIC_MAX_TEMPLATES],
            sustained_start_ms: [0; ACOUSTIC_MAX_TEMPLATES],
            sustained_start_freq: [0.0; ACOUSTIC_MAX_TEMPLATES],
            sustained_mel_acc: [[0.0; ACOUSTIC_MEL_BANDS]; ACOUSTIC_MAX_TEMPLATES],
            noise_floor_rms: 0.008,
            prev_rms: 0.0,
            in_pulse: false,
            last_pulse_ts_ms: 0,
            last_pulse_rms: 0.0,
            last_features: AcousticFrameFeatures::default(),
        }
    }

    pub fn with_builtins() -> Self {
        Self::new(builtin_sound_gesture_templates())
    }

    pub fn templates(&self) -> &[AcousticGestureTemplate] {
        &self.templates
    }

    pub fn template(&self, idx: usize) -> Option<&AcousticGestureTemplate> {
        self.templates.get(idx)
    }

    pub fn last_features(&self) -> AcousticFrameFeatures {
        self.last_features
    }

    pub fn reset(&mut self) {
        self.prev_mag = [0.0; ACOUSTIC_FFT_BINS];
        self.pulse_len = 0;
        self.has_fired = [false; ACOUSTIC_MAX_TEMPLATES];
        self.sustained_frames = [0; ACOUSTIC_MAX_TEMPLATES];
        self.sustained_mel_acc = [[0.0; ACOUSTIC_MEL_BANDS]; ACOUSTIC_MAX_TEMPLATES];
        self.noise_floor_rms = 0.008;
        self.prev_rms = 0.0;
        self.in_pulse = false;
        self.last_pulse_ts_ms = 0;
        self.last_pulse_rms = 0.0;
        self.last_features = AcousticFrameFeatures::default();
    }

    /// Zero-allocation feature extraction over a 16 kHz mono PCM16 frame (typically 320 samples = 20 ms).
    pub fn extract_features(&mut self, pcm16: &[i16]) -> AcousticFrameFeatures {
        let n = pcm16.len();
        if n == 0 {
            return AcousticFrameFeatures::default();
        }
        let inv_scale = 1.0f32 / 32768.0f32;
        let mut sum = 0.0f32;
        for &s in pcm16 {
            sum += s as f32 * inv_scale;
        }
        let mean = sum / (n as f32);

        let mut sum_sq = 0.0f32;
        let mut peak = 0.0f32;
        let mut peak_idx = 0usize;
        let mut crossings = 0usize;
        let mut prev_x = pcm16[0] as f32 * inv_scale - mean;
        for (i, &s) in pcm16.iter().enumerate() {
            let x = s as f32 * inv_scale - mean;
            sum_sq += x * x;
            let ax = x.abs();
            if ax > peak {
                peak = ax;
                peak_idx = i;
            }
            if i > 0 && ((x >= 0.0 && prev_x < 0.0) || (x < 0.0 && prev_x >= 0.0)) {
                crossings += 1;
            }
            prev_x = x;
        }

        let rms = (sum_sq / (n as f32)).sqrt();
        let crest = if rms > 1e-6 { peak / rms } else { 0.0 };
        let zcr = if n > 1 {
            crossings as f32 / ((n - 1) as f32)
        } else {
            0.0
        };

        // Window 256 samples centered on the frame peak so short transients never fall in the Hann taper.
        self.fft_im.fill(0.0);
        if n <= ACOUSTIC_FFT_SIZE {
            for i in 0..n {
                let x = pcm16[i] as f32 * inv_scale - mean;
                self.fft_re[i] = x * self.tables.hann[i];
            }
            for i in n..ACOUSTIC_FFT_SIZE {
                self.fft_re[i] = 0.0;
            }
        } else {
            let start = peak_idx
                .saturating_sub(ACOUSTIC_FFT_SIZE / 2)
                .min(n - ACOUSTIC_FFT_SIZE);
            for i in 0..ACOUSTIC_FFT_SIZE {
                let x = pcm16[start + i] as f32 * inv_scale - mean;
                self.fft_re[i] = x * self.tables.hann[i];
            }
        }

        self.tables.fft_256(&mut self.fft_re, &mut self.fft_im);

        let inv_fft = 1.0f32 / (ACOUSTIC_FFT_SIZE as f32 * 0.5);
        for k in 0..ACOUSTIC_FFT_BINS {
            let r = self.fft_re[k];
            let im = self.fft_im[k];
            self.mag[k] = (r * r + im * im).sqrt() * inv_fft;
        }

        let bin_hz = ACOUSTIC_SAMPLE_RATE as f32 / ACOUSTIC_FFT_SIZE as f32;
        let mut weighted_hz = 0.0f32;
        let mut mag_sum = 0.0f32;
        let mut flux = 0.0f32;
        for k in 2..ACOUSTIC_FFT_BINS {
            let m = self.mag[k];
            weighted_hz += (k as f32 * bin_hz) * m;
            mag_sum += m;
            let diff = m - self.prev_mag[k];
            if diff > 0.0 {
                flux += diff;
            }
        }
        let centroid_hz = if mag_sum > 1e-7 {
            weighted_hz / mag_sum
        } else {
            0.0
        };

        // Tonality & dominant peak frequency over 250..7500 Hz (bins 4..120)
        let mut peak_mag = 0.0f32;
        let mut peak_bin = 4usize;
        let mut tonal_sum = 0.0f32;
        let tonal_count = 116.0f32;
        for k in 4..120 {
            let m = self.mag[k];
            tonal_sum += m;
            if m > peak_mag {
                peak_mag = m;
                peak_bin = k;
            }
        }
        let mean_tonal = tonal_sum / tonal_count;
        let tonality = if mean_tonal > 1e-7 {
            peak_mag / mean_tonal
        } else {
            0.0
        };
        let peak_freq_hz = peak_bin as f32 * bin_hz;

        // 12-band log-mel spectral envelope
        let mut mel_12 = [0.0f32; ACOUSTIC_MEL_BANDS];
        for b in 0..ACOUSTIC_MEL_BANDS {
            let mut e = 0.0f32;
            let filt = &self.tables.mel_filters[b];
            for k in 1..ACOUSTIC_FFT_BINS {
                e += filt[k] * self.mag[k];
            }
            mel_12[b] = (1.0 + 120.0 * e).ln();
        }
        l2_normalize_12(&mut mel_12);

        self.prev_mag.copy_from_slice(&self.mag);

        let feats = AcousticFrameFeatures {
            rms,
            peak,
            crest,
            zcr,
            centroid_hz,
            flux,
            tonality,
            peak_freq_hz,
            mel_12,
        };
        self.last_features = feats;
        feats
    }

    fn pulse_matches_template(&self, p: &PulseEvent, t: &AcousticGestureTemplate) -> (bool, f32) {
        if p.centroid_hz < t.min_centroid_hz || p.centroid_hz > t.max_centroid_hz {
            return (false, 0.0);
        }
        if p.crest < t.min_crest {
            return (false, 0.0);
        }
        if t.has_mel_embedding {
            let c = mel_cosine_12(&p.mel_12, &t.mel_embedding);
            if c < (t.min_mel_cosine - 0.06) {
                return (false, c);
            }
            (true, c)
        } else {
            (true, 1.0)
        }
    }

    fn template_in_cooldown(&self, idx: usize, ts_ms: u64) -> bool {
        self.has_fired[idx]
            && ts_ms.saturating_sub(self.last_fired_ms[idx]) < self.templates[idx].cooldown_ms as u64
    }

    /// Process one 16 kHz PCM16 frame (typically 320 samples = 20 ms).
    /// Zero heap allocations; runs in `< 1.0 ms` (typically `15–60 µs` on arm64).
    pub fn process_frame(
        &mut self,
        pcm16: &[i16],
        timestamp_ms: u64,
        speech_active: bool,
    ) -> Option<AcousticMatch> {
        let t0 = std::time::Instant::now();
        let f = self.extract_features(pcm16);

        // Update slow background noise floor during quiet frames
        if f.rms < self.noise_floor_rms * 2.5 {
            self.noise_floor_rms = (0.96 * self.noise_floor_rms + 0.04 * f.rms).max(0.003);
        }

        // A person talking is never a gesture: the sounds of words look like claps and knocks.
        if speech_active {
            self.pulse_len = 0;
            self.in_pulse = false;
            self.sustained_frames = [0; ACOUSTIC_MAX_TEMPLATES];
            self.prev_rms = f.rms;
            return None;
        }

        // Evict stale pulses older than 3 s
        let mut keep_start = 0usize;
        while keep_start < self.pulse_len
            && timestamp_ms.saturating_sub(self.pulses[keep_start].ts_ms) > 3000
        {
            keep_start += 1;
        }
        if keep_start > 0 {
            let remaining = self.pulse_len - keep_start;
            for i in 0..remaining {
                self.pulses[i] = self.pulses[keep_start + i];
            }
            self.pulse_len = remaining;
        }

        // Impulsive transient onset detection
        let energy_gate = (self.noise_floor_rms * 3.0).max(0.022);
        let is_transient = f.rms >= energy_gate && f.peak >= 0.11 && f.crest >= 2.35;
        if is_transient {
            let since_last = timestamp_ms.saturating_sub(self.last_pulse_ts_ms);
            let is_new_onset = (!self.in_pulse || f.rms >= self.prev_rms * 1.45 || f.flux >= 0.07)
                && (self.pulse_len == 0 || since_last >= 55);
            if is_new_onset {
                let ev = PulseEvent {
                    ts_ms: timestamp_ms,
                    rms: f.rms,
                    peak: f.peak,
                    crest: f.crest,
                    centroid_hz: f.centroid_hz,
                    mel_12: f.mel_12,
                    loud_frames: 0,
                };
                if self.pulse_len == ACOUSTIC_MAX_PULSES {
                    for i in 1..ACOUSTIC_MAX_PULSES {
                        self.pulses[i - 1] = self.pulses[i];
                    }
                    self.pulses[ACOUSTIC_MAX_PULSES - 1] = ev;
                } else {
                    self.pulses[self.pulse_len] = ev;
                    self.pulse_len += 1;
                }
                self.in_pulse = true;
                self.last_pulse_ts_ms = timestamp_ms;
                self.last_pulse_rms = f.rms;
            } else if self.pulse_len > 0 && since_last < 55 {
                // Same transient straddling two adjacent frames: keep stronger peak features
                let last = &mut self.pulses[self.pulse_len - 1];
                if f.peak > last.peak {
                    last.peak = f.peak;
                    last.rms = f.rms;
                    last.crest = f.crest;
                    last.centroid_hz = f.centroid_hz;
                    last.mel_12 = f.mel_12;
                }
            }
        } else if f.rms < self.last_pulse_rms * 0.45 || f.rms < energy_gate {
            self.in_pulse = false;
        }
        if let Some(last) = self.pulses[..self.pulse_len].last_mut() {
            if f.rms >= last.rms * 0.35 {
                last.loud_frames = last.loud_frames.saturating_add(1);
            }
        }
        self.prev_rms = f.rms;

        // 1. Evaluate impulsive templates (pulse_count >= 1)
        let mut best_match: Option<(usize, f32, u8, f32, f32, f32, bool)> = None;
        let settled = self.pulse_len > 0
            && timestamp_ms.saturating_sub(self.pulses[self.pulse_len - 1].ts_ms) >= SETTLE_MS;
        if settled {
            let n_templates = self.templates.len();
            for idx in 0..n_templates {
                let t = &self.templates[idx];
                if t.pulse_count == 0 {
                    continue;
                }
                if self.template_in_cooldown(idx, timestamp_ms) {
                    continue;
                }
                let need = t.pulse_count as usize;
                if self.pulse_len < need {
                    continue;
                }
                let start_p = self.pulse_len - need;
                if start_p > 0
                    && self.pulses[start_p].ts_ms - self.pulses[start_p - 1].ts_ms < QUIET_BEFORE_MS
                {
                    continue; // part of a longer run: typing, music, a burst of claps
                }
                let mut all_ok = true;
                let mut centroid_acc = 0.0f32;
                let mut crest_acc = 0.0f32;
                let mut mel_acc = [0.0f32; ACOUSTIC_MEL_BANDS];
                for p_i in start_p..self.pulse_len {
                    let p = &self.pulses[p_i];
                    let (ok, _) = self.pulse_matches_template(p, t);
                    if !ok || p.loud_frames > MAX_LOUD_FRAMES {
                        all_ok = false;
                        break;
                    }
                    centroid_acc += p.centroid_hz;
                    crest_acc += p.crest;
                    for b in 0..ACOUSTIC_MEL_BANDS {
                        mel_acc[b] += p.mel_12[b];
                    }
                    if p_i > start_p {
                        let gap = p.ts_ms.saturating_sub(self.pulses[p_i - 1].ts_ms) as u32;
                        if gap < t.min_gap_ms || gap > t.max_gap_ms {
                            all_ok = false;
                            break;
                        }
                    }
                }
                if !all_ok {
                    continue;
                }

                l2_normalize_12(&mut mel_acc);
                let mel_cos = if t.has_mel_embedding {
                    let c = mel_cosine_12(&mel_acc, &t.mel_embedding);
                    if c < t.min_mel_cosine {
                        continue;
                    }
                    c
                } else {
                    1.0
                };

                let mean_centroid = centroid_acc / (need as f32);
                let mean_crest = crest_acc / (need as f32);
                let crest_bonus = ((mean_crest - t.min_crest) / 6.0).clamp(0.0, 0.15);
                let conf = if t.has_mel_embedding {
                    (0.75 * mel_cos + 0.15 + crest_bonus).clamp(0.5, 0.99)
                } else {
                    (0.78 + crest_bonus).clamp(0.5, 0.99)
                };

                let replace = match best_match {
                    None => true,
                    Some((_, b_conf, b_pulses, _, _, _, b_has_mel)) => {
                        t.pulse_count > b_pulses
                            || (t.pulse_count == b_pulses
                                && ((t.has_mel_embedding && !b_has_mel)
                                    || (t.has_mel_embedding == b_has_mel && conf > b_conf)))
                    }
                };
                if replace {
                    best_match = Some((
                        idx,
                        conf,
                        t.pulse_count,
                        mean_centroid,
                        mean_crest,
                        mel_cos,
                        t.has_mel_embedding,
                    ));
                }
            }
        }

        if let Some((idx, conf, pulses, centroid_hz, crest, mel_cos, _)) = best_match {
            self.last_fired_ms[idx] = timestamp_ms;
            self.has_fired[idx] = true;
            self.pulse_len = 0;
            let latency_us = t0.elapsed().as_micros().min(u32::MAX as u128) as u32;
            return Some(AcousticMatch {
                template_index: idx,
                confidence: conf,
                pulses,
                centroid_hz,
                crest,
                mel_cosine: mel_cos,
                latency_us,
            });
        }

        // 2. Evaluate sustained templates (pulse_count == 0: whistle_up, shhh, sustained custom)
        let n_templates = self.templates.len();
        for idx in 0..n_templates {
            let t = &self.templates[idx];
            if t.pulse_count != 0 {
                continue;
            }
            if self.template_in_cooldown(idx, timestamp_ms) {
                self.sustained_frames[idx] = 0;
                continue;
            }
            let frame_ok = f.rms >= 0.018
                && f.centroid_hz >= t.min_centroid_hz
                && f.centroid_hz <= t.max_centroid_hz
                && f.crest >= t.min_crest
                && f.tonality >= t.min_tonality
                && (t.max_tonality <= 0.0 || f.tonality <= t.max_tonality)
                && f.zcr >= t.min_zcr
                && (!t.has_mel_embedding
                    || mel_cosine_12(&f.mel_12, &t.mel_embedding) >= (t.min_mel_cosine - 0.08));

            if frame_ok {
                if self.sustained_frames[idx] == 0 {
                    self.sustained_start_ms[idx] = timestamp_ms;
                    self.sustained_start_freq[idx] = f.peak_freq_hz;
                    self.sustained_mel_acc[idx] = [0.0; ACOUSTIC_MEL_BANDS];
                }
                self.sustained_frames[idx] = self.sustained_frames[idx].saturating_add(1);
                for b in 0..ACOUSTIC_MEL_BANDS {
                    self.sustained_mel_acc[idx][b] += f.mel_12[b];
                }
                let dur_ms = self.sustained_frames[idx] as u32 * 20;
                let need_ms = t.min_duration_ms.max(100);
                if dur_ms >= need_ms {
                    let pitch_delta = f.peak_freq_hz - self.sustained_start_freq[idx];
                    if t.min_pitch_delta_hz > 0.0 && pitch_delta < t.min_pitch_delta_hz {
                        continue;
                    }
                    if t.min_pitch_delta_hz < 0.0 && pitch_delta > t.min_pitch_delta_hz {
                        continue;
                    }
                    let mut mean_mel = self.sustained_mel_acc[idx];
                    l2_normalize_12(&mut mean_mel);
                    let mel_cos = if t.has_mel_embedding {
                        let c = mel_cosine_12(&mean_mel, &t.mel_embedding);
                        if c < t.min_mel_cosine {
                            continue;
                        }
                        c
                    } else {
                        1.0
                    };
                    self.sustained_frames[idx] = 0;
                    self.last_fired_ms[idx] = timestamp_ms;
                    self.has_fired[idx] = true;
                    let conf = if t.has_mel_embedding {
                        (0.8 * mel_cos + 0.15).clamp(0.55, 0.99)
                    } else {
                        0.88
                    };
                    let latency_us = t0.elapsed().as_micros().min(u32::MAX as u128) as u32;
                    return Some(AcousticMatch {
                        template_index: idx,
                        confidence: conf,
                        pulses: 0,
                        centroid_hz: f.centroid_hz,
                        crest: f.crest,
                        mel_cosine: mel_cos,
                        latency_us,
                    });
                }
            } else {
                self.sustained_frames[idx] = self.sustained_frames[idx].saturating_sub(1);
            }
        }

        None
    }
}

/// Summary extracted from one recorded user take.
#[derive(Debug, Clone)]
pub struct RecordedTakeSummary {
    pub pulse_count: u8,
    pub mean_gap_ms: f32,
    pub min_gap_ms: f32,
    pub max_gap_ms: f32,
    pub centroid_hz: f32,
    pub crest: f32,
    pub tonality: f32,
    pub zcr: f32,
    pub duration_ms: u32,
    pub pitch_delta_hz: f32,
    pub mel_12: [f32; ACOUSTIC_MEL_BANDS],
}

/// Built custom template + quality / self-consistency metrics from 3 takes.
#[derive(Debug, Clone)]
pub struct BuiltSoundTemplate {
    pub template: AcousticGestureTemplate,
    pub self_consistency: f32,
    pub take_count: usize,
}

/// 3-take custom sound gesture recorder extracting mean 12-band log-mel spectral
/// envelope, pulse count, inter-onset gap ms, crest factor, and self-consistency score.
pub struct AcousticTemplateRecorder {
    id: String,
    label: String,
    takes: Vec<RecordedTakeSummary>,
}

impl AcousticTemplateRecorder {
    pub fn new(id: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            label: label.into(),
            takes: Vec::new(),
        }
    }

    pub fn take_count(&self) -> usize {
        self.takes.len()
    }

    pub fn push_take(&mut self, pcm16: &[i16], sample_rate: u32) -> Result<RecordedTakeSummary, &'static str> {
        if pcm16.is_empty() || sample_rate == 0 {
            return Err("empty_take");
        }
        let resampled_owned: Vec<i16>;
        let audio: &[i16] = if sample_rate == ACOUSTIC_SAMPLE_RATE {
            pcm16
        } else {
            resampled_owned = resample_pcm16(pcm16, sample_rate, ACOUSTIC_SAMPLE_RATE);
            &resampled_owned
        };
        if audio.len() < 160 {
            return Err("take_too_short");
        }

        let mut det = AcousticGestureDetector::new(Vec::new());
        let frame_len = 320usize; // 20 ms at 16 kHz
        let mut active_frames = 0u32;
        let mut impulse_pulses: Vec<PulseEvent> = Vec::new();
        let mut in_pulse = false;
        let mut last_pulse_ts = 0u64;
        let mut last_pulse_rms = 0.0f32;
        let mut prev_rms = 0.0f32;

        let mut active_mel = [0.0f32; ACOUSTIC_MEL_BANDS];
        let mut active_centroid = 0.0f32;
        let mut active_crest = 0.0f32;
        let mut active_tonality = 0.0f32;
        let mut active_zcr = 0.0f32;
        let mut first_active_freq: Option<f32> = None;
        let mut last_active_freq = 0.0f32;

        let mut offset = 0usize;
        let mut ts_ms = 0u64;
        while offset < audio.len() {
            let end = (offset + frame_len).min(audio.len());
            if end - offset < 80 {
                break;
            }
            let f = det.extract_features(&audio[offset..end]);
            if f.rms >= 0.018 {
                active_frames += 1;
                active_centroid += f.centroid_hz;
                active_crest += f.crest;
                active_tonality += f.tonality;
                active_zcr += f.zcr;
                if first_active_freq.is_none() {
                    first_active_freq = Some(f.peak_freq_hz);
                }
                last_active_freq = f.peak_freq_hz;
                for b in 0..ACOUSTIC_MEL_BANDS {
                    active_mel[b] += f.mel_12[b];
                }
            }
            let is_transient = f.rms >= 0.022 && f.peak >= 0.11 && f.crest >= 2.4;
            if is_transient {
                let since_last = ts_ms.saturating_sub(last_pulse_ts);
                let new_onset = (!in_pulse || f.rms >= prev_rms * 1.45 || f.flux >= 0.07)
                    && (impulse_pulses.is_empty() || since_last >= 55);
                if new_onset {
                    impulse_pulses.push(PulseEvent {
                        ts_ms,
                        rms: f.rms,
                        peak: f.peak,
                        crest: f.crest,
                        centroid_hz: f.centroid_hz,
                        mel_12: f.mel_12,
                        loud_frames: 0,
                    });
                    in_pulse = true;
                    last_pulse_ts = ts_ms;
                    last_pulse_rms = f.rms;
                } else if !impulse_pulses.is_empty() && since_last < 55 {
                    let last = impulse_pulses.last_mut().unwrap();
                    if f.peak > last.peak {
                        last.peak = f.peak;
                        last.rms = f.rms;
                        last.crest = f.crest;
                        last.centroid_hz = f.centroid_hz;
                        last.mel_12 = f.mel_12;
                    }
                }
            } else if f.rms < last_pulse_rms * 0.45 || f.rms < 0.022 {
                in_pulse = false;
            }
            prev_rms = f.rms;
            offset += frame_len;
            ts_ms += 20;
        }

        if active_frames == 0 && impulse_pulses.is_empty() {
            return Err("take_silent");
        }

        // Decide whether this take is impulsive (pulses) or sustained (tonal/fricative)
        let max_pulse_crest = impulse_pulses
            .iter()
            .map(|p| p.crest)
            .fold(0.0f32, f32::max);
        let is_impulsive = !impulse_pulses.is_empty()
            && max_pulse_crest >= 2.5
            && (impulse_pulses.len() as u32 * 4 >= active_frames.min(12));

        let summary = if is_impulsive {
            let n = impulse_pulses.len();
            let mut mel = [0.0f32; ACOUSTIC_MEL_BANDS];
            let mut c_sum = 0.0f32;
            let mut cr_sum = 0.0f32;
            for p in &impulse_pulses {
                c_sum += p.centroid_hz;
                cr_sum += p.crest;
                for b in 0..ACOUSTIC_MEL_BANDS {
                    mel[b] += p.mel_12[b];
                }
            }
            l2_normalize_12(&mut mel);
            let mut gap_sum = 0.0f32;
            let mut min_g = f32::MAX;
            let mut max_g = 0.0f32;
            if n >= 2 {
                for i in 1..n {
                    let g = impulse_pulses[i].ts_ms.saturating_sub(impulse_pulses[i - 1].ts_ms) as f32;
                    gap_sum += g;
                    min_g = min_g.min(g);
                    max_g = max_g.max(g);
                }
                gap_sum /= (n - 1) as f32;
            } else {
                min_g = 0.0;
                max_g = 0.0;
            }
            RecordedTakeSummary {
                pulse_count: n.min(8) as u8,
                mean_gap_ms: gap_sum,
                min_gap_ms: min_g,
                max_gap_ms: max_g,
                centroid_hz: c_sum / (n as f32),
                crest: cr_sum / (n as f32),
                tonality: if active_frames > 0 { active_tonality / active_frames as f32 } else { 0.0 },
                zcr: if active_frames > 0 { active_zcr / active_frames as f32 } else { 0.0 },
                duration_ms: active_frames * 20,
                pitch_delta_hz: 0.0,
                mel_12: mel,
            }
        } else {
            l2_normalize_12(&mut active_mel);
            let af = active_frames.max(1) as f32;
            RecordedTakeSummary {
                pulse_count: 0,
                mean_gap_ms: 0.0,
                min_gap_ms: 0.0,
                max_gap_ms: 0.0,
                centroid_hz: active_centroid / af,
                crest: active_crest / af,
                tonality: active_tonality / af,
                zcr: active_zcr / af,
                duration_ms: active_frames * 20,
                pitch_delta_hz: last_active_freq - first_active_freq.unwrap_or(last_active_freq),
                mel_12: active_mel,
            }
        };

        self.takes.push(summary.clone());
        Ok(summary)
    }

    pub fn build(&self) -> Result<BuiltSoundTemplate, &'static str> {
        if self.takes.is_empty() {
            return Err("no_takes");
        }
        let n = self.takes.len();

        // Mean 12-band log-mel spectral envelope
        let mut mean_mel = [0.0f32; ACOUSTIC_MEL_BANDS];
        for t in &self.takes {
            for b in 0..ACOUSTIC_MEL_BANDS {
                mean_mel[b] += t.mel_12[b];
            }
        }
        l2_normalize_12(&mut mean_mel);

        // Pairwise mel cosine self-consistency
        let mut pair_sum = 0.0f32;
        let mut pair_min = 1.0f32;
        let mut pairs = 0usize;
        for i in 0..n {
            for j in (i + 1)..n {
                let c = mel_cosine_12(&self.takes[i].mel_12, &self.takes[j].mel_12);
                pair_sum += c;
                pair_min = pair_min.min(c);
                pairs += 1;
            }
        }
        let mean_pair_cos = if pairs > 0 { pair_sum / pairs as f32 } else { 1.0 };

        // Mode pulse count across takes
        let mut counts = [0usize; 9];
        for t in &self.takes {
            let idx = (t.pulse_count as usize).min(8);
            counts[idx] += 1;
        }
        let mut best_pc = 0u8;
        let mut best_pc_cnt = 0usize;
        for (pc, &cnt) in counts.iter().enumerate() {
            if cnt > best_pc_cnt {
                best_pc_cnt = cnt;
                best_pc = pc as u8;
            }
        }
        let pulse_consistency = best_pc_cnt as f32 / n as f32;
        let self_consistency = (0.75 * mean_pair_cos + 0.25 * pulse_consistency).clamp(0.0, 1.0);

        let min_centroid = self
            .takes
            .iter()
            .map(|t| t.centroid_hz)
            .fold(f32::MAX, f32::min);
        let max_centroid = self
            .takes
            .iter()
            .map(|t| t.centroid_hz)
            .fold(0.0f32, f32::max);
        let min_crest_obs = self
            .takes
            .iter()
            .map(|t| t.crest)
            .fold(f32::MAX, f32::min);

        let (min_gap_ms, max_gap_ms) = if best_pc >= 2 {
            let obs_min = self
                .takes
                .iter()
                .filter(|t| t.pulse_count >= 2 && t.min_gap_ms > 0.0)
                .map(|t| t.min_gap_ms)
                .fold(f32::MAX, f32::min);
            let obs_max = self
                .takes
                .iter()
                .filter(|t| t.pulse_count >= 2 && t.max_gap_ms > 0.0)
                .map(|t| t.max_gap_ms)
                .fold(0.0f32, f32::max);
            if obs_min < f32::MAX && obs_max > 0.0 {
                let lo = ((obs_min * 0.55) as u32).max(55);
                let hi = ((obs_max * 1.65) as u32).max(lo + 140).min(1000);
                (lo, hi)
            } else {
                (70, 480)
            }
        } else {
            (0, 0)
        };

        let min_duration_ms = if best_pc == 0 {
            let obs_dur = self
                .takes
                .iter()
                .map(|t| t.duration_ms)
                .min()
                .unwrap_or(160);
            ((obs_dur as f32 * 0.6) as u32).clamp(100, 600)
        } else {
            0
        };

        let min_tonality = if best_pc == 0 {
            let obs_t = self
                .takes
                .iter()
                .map(|t| t.tonality)
                .fold(f32::MAX, f32::min);
            if obs_t >= 6.0 {
                (obs_t * 0.65).max(5.0)
            } else {
                0.0
            }
        } else {
            0.0
        };

        let min_pitch_delta_hz = if best_pc == 0 {
            let obs_pd = self
                .takes
                .iter()
                .map(|t| t.pitch_delta_hz)
                .fold(f32::MAX, f32::min);
            if obs_pd >= 120.0 {
                obs_pd * 0.55
            } else {
                0.0
            }
        } else {
            0.0
        };

        let min_crest = if best_pc > 0 {
            (min_crest_obs * 0.72).clamp(2.35, 6.0)
        } else {
            (min_crest_obs * 0.7).clamp(1.1, 3.0)
        };

        let min_mel_cosine = (pair_min * 0.88).clamp(0.76, 0.93);

        let template = AcousticGestureTemplate {
            id: self.id.clone(),
            label: if self.label.is_empty() {
                self.id.clone()
            } else {
                self.label.clone()
            },
            kind: "recorded".to_string(),
            pulse_count: best_pc,
            min_gap_ms,
            max_gap_ms,
            min_centroid_hz: (min_centroid * 0.65).max(80.0),
            max_centroid_hz: (max_centroid * 1.45).min(7800.0),
            min_crest,
            min_duration_ms,
            min_tonality,
            max_tonality: 0.0,
            min_pitch_delta_hz,
            min_zcr: 0.0,
            mel_embedding: mean_mel,
            has_mel_embedding: true,
            min_mel_cosine,
            cooldown_ms: 600,
        };

        Ok(BuiltSoundTemplate {
            template,
            self_consistency,
            take_count: n,
        })
    }
}

// ------------------------------------------------------------------ Zero-dep JSON codecs for C ABI

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

pub fn template_to_json(t: &AcousticGestureTemplate) -> String {
    let mel_items: Vec<String> = t.mel_embedding.iter().map(|v| format!("{v:.6}")).collect();
    format!(
        concat!(
            "{{",
            "\"id\":{},\"label\":{},\"kind\":{},",
            "\"pulse_count\":{},\"min_gap_ms\":{},\"max_gap_ms\":{},",
            "\"min_centroid_hz\":{:.2},\"max_centroid_hz\":{:.2},\"min_crest\":{:.3},",
            "\"min_duration_ms\":{},\"min_tonality\":{:.3},\"max_tonality\":{:.3},",
            "\"min_pitch_delta_hz\":{:.2},\"min_zcr\":{:.3},",
            "\"mel_embedding\":[{}],\"has_mel_embedding\":{},\"min_mel_cosine\":{:.4},",
            "\"cooldown_ms\":{}",
            "}}"
        ),
        json_escape(&t.id),
        json_escape(&t.label),
        json_escape(&t.kind),
        t.pulse_count,
        t.min_gap_ms,
        t.max_gap_ms,
        t.min_centroid_hz,
        t.max_centroid_hz,
        t.min_crest,
        t.min_duration_ms,
        t.min_tonality,
        t.max_tonality,
        t.min_pitch_delta_hz,
        t.min_zcr,
        mel_items.join(","),
        t.has_mel_embedding,
        t.min_mel_cosine,
        t.cooldown_ms,
    )
}

fn extract_json_str_field(obj: &str, key: &str) -> Option<String> {
    let needle = format!("\"{key}\"");
    let pos = obj.find(&needle)?;
    let rest = &obj[pos + needle.len()..];
    let colon = rest.find(':')?;
    let val = rest[colon + 1..].trim_start();
    if !val.starts_with('"') {
        return None;
    }
    let mut out = String::new();
    let mut chars = val[1..].chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            if let Some(esc) = chars.next() {
                match esc {
                    '"' => out.push('"'),
                    '\\' => out.push('\\'),
                    'n' => out.push('\n'),
                    'r' => out.push('\r'),
                    't' => out.push('\t'),
                    other => out.push(other),
                }
            }
        } else if c == '"' {
            return Some(out);
        } else {
            out.push(c);
        }
    }
    None
}

fn extract_json_num_field(obj: &str, key: &str) -> Option<f64> {
    let needle = format!("\"{key}\"");
    let pos = obj.find(&needle)?;
    let rest = &obj[pos + needle.len()..];
    let colon = rest.find(':')?;
    let val = rest[colon + 1..].trim_start();
    let end = val
        .find(|c: char| !c.is_ascii_digit() && c != '.' && c != '-' && c != '+' && c != 'e' && c != 'E')
        .unwrap_or(val.len());
    val[..end].parse::<f64>().ok()
}

fn extract_json_bool_field(obj: &str, key: &str) -> Option<bool> {
    let needle = format!("\"{key}\"");
    let pos = obj.find(&needle)?;
    let rest = &obj[pos + needle.len()..];
    let colon = rest.find(':')?;
    let val = rest[colon + 1..].trim_start();
    if val.starts_with("true") {
        Some(true)
    } else if val.starts_with("false") {
        Some(false)
    } else {
        None
    }
}

fn extract_json_mel12_field(obj: &str, key: &str) -> Option<[f32; ACOUSTIC_MEL_BANDS]> {
    let needle = format!("\"{key}\"");
    let pos = obj.find(&needle)?;
    let rest = &obj[pos + needle.len()..];
    let open = rest.find('[')?;
    let close = rest[open + 1..].find(']')?;
    let inner = &rest[open + 1..open + 1 + close];
    let mut arr = [0.0f32; ACOUSTIC_MEL_BANDS];
    let mut count = 0usize;
    for part in inner.split(',') {
        let trimmed = part.trim();
        if trimmed.is_empty() {
            continue;
        }
        if count < ACOUSTIC_MEL_BANDS {
            arr[count] = trimmed.parse::<f32>().ok()?;
            count += 1;
        }
    }
    if count == ACOUSTIC_MEL_BANDS {
        Some(arr)
    } else {
        None
    }
}

/// Minimal zero-dependency parser for either a JSON array of `AcousticGestureTemplate`
/// objects (`[...]`) or a canonical wrapper object (`{"templates":[...]}`).
pub fn parse_templates_json(json_str: &str) -> Vec<AcousticGestureTemplate> {
    let trimmed = json_str.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let array_slice: &str = if trimmed.starts_with('{') {
        if let Some(pos) = trimmed.find("\"templates\"") {
            let after_key = &trimmed[pos + "\"templates\"".len()..];
            if let Some(open_rel) = after_key.find('[') {
                let arr_start = pos + "\"templates\"".len() + open_rel;
                let mut arr_depth = 0i32;
                let mut in_s = false;
                let mut esc = false;
                let mut end_idx = trimmed.len();
                for (off, ch) in trimmed[arr_start..].char_indices() {
                    if in_s {
                        if esc {
                            esc = false;
                        } else if ch == '\\' {
                            esc = true;
                        } else if ch == '"' {
                            in_s = false;
                        }
                        continue;
                    }
                    match ch {
                        '"' => in_s = true,
                        '[' => arr_depth += 1,
                        ']' => {
                            arr_depth -= 1;
                            if arr_depth == 0 {
                                end_idx = arr_start + off + 1;
                                break;
                            }
                        }
                        _ => {}
                    }
                }
                &trimmed[arr_start..end_idx]
            } else {
                return Vec::new();
            }
        } else {
            return Vec::new();
        }
    } else {
        trimmed
    };
    let mut out = Vec::new();
    let mut depth = 0i32;
    let mut in_str = false;
    let mut escape = false;
    let mut obj_start: Option<usize> = None;

    for (i, ch) in array_slice.char_indices() {
        if in_str {
            if escape {
                escape = false;
            } else if ch == '\\' {
                escape = true;
            } else if ch == '"' {
                in_str = false;
            }
            continue;
        }
        match ch {
            '"' => in_str = true,
            '{' => {
                if depth == 0 {
                    obj_start = Some(i);
                }
                depth += 1;
            }
            '}' => {
                depth -= 1;
                if depth == 0 {
                    if let Some(start) = obj_start.take() {
                        let slice = &array_slice[start..=i];
                        if let Some(id) = extract_json_str_field(slice, "id") {
                            let mut t = AcousticGestureTemplate::default();
                            t.id = id;
                            t.label = extract_json_str_field(slice, "label")
                                .unwrap_or_else(|| t.id.clone());
                            t.kind = extract_json_str_field(slice, "kind")
                                .unwrap_or_else(|| "builtin".to_string());
                            if let Some(v) = extract_json_num_field(slice, "pulse_count") {
                                t.pulse_count = v.clamp(0.0, 8.0) as u8;
                            }
                            if let Some(v) = extract_json_num_field(slice, "min_gap_ms") {
                                t.min_gap_ms = v.max(0.0) as u32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "max_gap_ms") {
                                t.max_gap_ms = v.max(0.0) as u32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "min_centroid_hz") {
                                t.min_centroid_hz = v as f32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "max_centroid_hz") {
                                t.max_centroid_hz = v as f32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "min_crest") {
                                t.min_crest = v as f32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "min_duration_ms") {
                                t.min_duration_ms = v.max(0.0) as u32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "min_tonality") {
                                t.min_tonality = v as f32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "max_tonality") {
                                t.max_tonality = v as f32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "min_pitch_delta_hz") {
                                t.min_pitch_delta_hz = v as f32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "min_zcr") {
                                t.min_zcr = v as f32;
                            }
                            if let Some(mel) = extract_json_mel12_field(slice, "mel_embedding") {
                                t.mel_embedding = mel;
                                t.has_mel_embedding = extract_json_bool_field(slice, "has_mel_embedding")
                                    .unwrap_or(mel.iter().any(|&x| x.abs() > 1e-6));
                            }
                            if let Some(v) = extract_json_num_field(slice, "min_mel_cosine") {
                                t.min_mel_cosine = v as f32;
                            }
                            if let Some(v) = extract_json_num_field(slice, "cooldown_ms") {
                                t.cooldown_ms = v.max(0.0) as u32;
                            }
                            out.push(t);
                        }
                    }
                }
            }
            _ => {}
        }
    }
    out
}

fn into_c_string_ptr(s: String) -> *mut std::os::raw::c_char {
    match std::ffi::CString::new(s) {
        Ok(cs) => cs.into_raw(),
        Err(_) => std::ffi::CString::new("{\"ok\":false,\"error\":\"interior_nul\"}")
            .unwrap()
            .into_raw(),
    }
}

/// Free a C string returned by `live_audio_dsp_*_json`.
///
/// # Safety
/// `ptr` must be null or a pointer previously returned by this library and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn live_audio_dsp_free_string(ptr: *mut std::os::raw::c_char) {
    if !ptr.is_null() {
        let _ = std::ffi::CString::from_raw(ptr);
    }
}

/// Create a stateful real-time `AcousticGestureDetector` handle for streaming 20 ms frames.
/// If `templates_json_ptr` is null or empty, loads built-in sound gesture templates.
///
/// # Safety
/// `templates_json_ptr` must be null or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn live_audio_dsp_detector_new(
    templates_json_ptr: *const std::os::raw::c_char,
) -> *mut AcousticGestureDetector {
    let templates = if templates_json_ptr.is_null() {
        builtin_sound_gesture_templates()
    } else {
        let raw = std::ffi::CStr::from_ptr(templates_json_ptr).to_string_lossy();
        let parsed = parse_templates_json(&raw);
        if parsed.is_empty() {
            builtin_sound_gesture_templates()
        } else {
            parsed
        }
    };
    Box::into_raw(Box::new(AcousticGestureDetector::new(templates)))
}

/// Destroy a stateful `AcousticGestureDetector` created by `live_audio_dsp_detector_new`.
///
/// # Safety
/// `det` must be null or a valid pointer returned by `live_audio_dsp_detector_new`.
#[no_mangle]
pub unsafe extern "C" fn live_audio_dsp_detector_free(det: *mut AcousticGestureDetector) {
    if !det.is_null() {
        let _ = Box::from_raw(det);
    }
}

/// Push one live PCM16 audio frame into a stateful detector and return JSON match result
/// (or null when no gesture matched on this frame, avoiding any CString alloc on idle frames!).
///
/// # Safety
/// `det` must be a valid pointer from `live_audio_dsp_detector_new`, and `pcm_ptr` must
/// point to `pcm_len` valid `i16` samples.
#[no_mangle]
pub unsafe extern "C" fn live_audio_dsp_detector_push_frame_json(
    det: *mut AcousticGestureDetector,
    pcm_ptr: *const i16,
    pcm_len: usize,
    sample_rate: u32,
    timestamp_ms: u64,
    speech_active: bool,
) -> *mut std::os::raw::c_char {
    if det.is_null() || pcm_ptr.is_null() || pcm_len == 0 || sample_rate == 0 {
        return std::ptr::null_mut();
    }
    let detector = &mut *det;
    let raw = std::slice::from_raw_parts(pcm_ptr, pcm_len);
    let resampled_owned: Vec<i16>;
    let frame: &[i16] = if sample_rate == ACOUSTIC_SAMPLE_RATE {
        raw
    } else {
        resampled_owned = resample_pcm16(raw, sample_rate, ACOUSTIC_SAMPLE_RATE);
        &resampled_owned
    };
    let Some(m) = detector.process_frame(frame, timestamp_ms, speech_active) else {
        return std::ptr::null_mut();
    };
    let Some(t) = detector.template(m.template_index) else {
        return std::ptr::null_mut();
    };
    let json = format!(
        "{{\"matched\":true,\"template_id\":{},\"label\":{},\"kind\":{},\"confidence\":{:.4},\"pulses\":{},\"centroid_hz\":{:.2},\"crest\":{:.3},\"mel_cosine\":{:.4},\"latency_us\":{}}}",
        json_escape(&t.id),
        json_escape(&t.label),
        json_escape(&t.kind),
        m.confidence,
        m.pulses,
        m.centroid_hz,
        m.crest,
        m.mel_cosine,
        m.latency_us,
    );
    into_c_string_ptr(json)
}

/// Stateless C ABI entry point: classify a PCM16 audio window against open-DATA JSON
/// templates (or built-ins if `templates_json_ptr` is null/empty) and return a JSON string
/// that must be freed with `live_audio_dsp_free_string`.
///
/// # Safety
/// `pcm_ptr` must point to `pcm_len` valid `i16` values (when `pcm_len > 0`).
/// `templates_json_ptr` must be null or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn live_audio_dsp_classify_sound_gesture_json(
    pcm_ptr: *const i16,
    pcm_len: usize,
    sample_rate: u32,
    speech_active: bool,
    templates_json_ptr: *const std::os::raw::c_char,
) -> *mut std::os::raw::c_char {
    if pcm_ptr.is_null() || pcm_len == 0 || sample_rate == 0 {
        return into_c_string_ptr("{\"matched\":false,\"error\":\"empty_audio\"}".to_string());
    }
    let raw = std::slice::from_raw_parts(pcm_ptr, pcm_len);
    let resampled_owned: Vec<i16>;
    let audio: &[i16] = if sample_rate == ACOUSTIC_SAMPLE_RATE {
        raw
    } else {
        resampled_owned = resample_pcm16(raw, sample_rate, ACOUSTIC_SAMPLE_RATE);
        &resampled_owned
    };

    let templates = if templates_json_ptr.is_null() {
        builtin_sound_gesture_templates()
    } else {
        let s = std::ffi::CStr::from_ptr(templates_json_ptr).to_string_lossy();
        let parsed = parse_templates_json(&s);
        if parsed.is_empty() {
            builtin_sound_gesture_templates()
        } else {
            parsed
        }
    };

    let mut det = AcousticGestureDetector::new(templates);
    let frame_len = 320usize;
    let mut ts_ms = 0u64;
    let mut offset = 0usize;
    let mut max_frame_us = 0u32;
    let mut matched: Option<AcousticMatch> = None;

    while offset < audio.len() {
        let end = (offset + frame_len).min(audio.len());
        if let Some(m) = det.process_frame(&audio[offset..end], ts_ms, speech_active) {
            max_frame_us = max_frame_us.max(m.latency_us);
            matched = Some(m);
            break;
        }
        offset += frame_len;
        ts_ms += 20;
    }

    // Flush disambiguation window with quiet frames so single-pulse clips resolve cleanly
    if matched.is_none() {
        let silence = [0i16; 320];
        for _ in 0..20 {
            if let Some(m) = det.process_frame(&silence, ts_ms, speech_active) {
                max_frame_us = max_frame_us.max(m.latency_us);
                matched = Some(m);
                break;
            }
            ts_ms += 20;
        }
    }

    if let Some(m) = matched {
        if let Some(t) = det.template(m.template_index) {
            let json = format!(
                "{{\"matched\":true,\"template_id\":{},\"label\":{},\"kind\":{},\"confidence\":{:.4},\"pulses\":{},\"centroid_hz\":{:.2},\"crest\":{:.3},\"mel_cosine\":{:.4},\"latency_us\":{}}}",
                json_escape(&t.id),
                json_escape(&t.label),
                json_escape(&t.kind),
                m.confidence,
                m.pulses,
                m.centroid_hz,
                m.crest,
                m.mel_cosine,
                m.latency_us,
            );
            return into_c_string_ptr(json);
        }
    }

    let last = det.last_features();
    into_c_string_ptr(format!(
        "{{\"matched\":false,\"centroid_hz\":{:.2},\"crest\":{:.3},\"rms\":{:.5},\"latency_us\":{}}}",
        last.centroid_hz, last.crest, last.rms, max_frame_us
    ))
}

/// C ABI entry point: build a custom open-DATA sound gesture template from 3 user-recorded
/// PCM16 takes. Returns a JSON string that must be freed with `live_audio_dsp_free_string`.
///
/// # Safety
/// `id_ptr` and `label_ptr` must be valid NUL-terminated UTF-8 C strings (or null).
/// `takes_ptrs` and `takes_lens` must each point to `num_takes` valid entries.
#[no_mangle]
pub unsafe extern "C" fn live_audio_dsp_build_sound_template_json(
    id_ptr: *const std::os::raw::c_char,
    label_ptr: *const std::os::raw::c_char,
    takes_ptrs: *const *const i16,
    takes_lens: *const usize,
    num_takes: usize,
    sample_rate: u32,
) -> *mut std::os::raw::c_char {
    if takes_ptrs.is_null() || takes_lens.is_null() || num_takes == 0 || sample_rate == 0 {
        return into_c_string_ptr("{\"ok\":false,\"error\":\"invalid_takes\"}".to_string());
    }
    let id = if id_ptr.is_null() {
        "custom_sound".to_string()
    } else {
        std::ffi::CStr::from_ptr(id_ptr).to_string_lossy().into_owned()
    };
    let label = if label_ptr.is_null() {
        id.clone()
    } else {
        std::ffi::CStr::from_ptr(label_ptr).to_string_lossy().into_owned()
    };

    let ptrs = std::slice::from_raw_parts(takes_ptrs, num_takes);
    let lens = std::slice::from_raw_parts(takes_lens, num_takes);
    let mut rec = AcousticTemplateRecorder::new(id, label);
    for i in 0..num_takes {
        if ptrs[i].is_null() || lens[i] == 0 {
            continue;
        }
        let samples = std::slice::from_raw_parts(ptrs[i], lens[i]);
        if let Err(err) = rec.push_take(samples, sample_rate) {
            return into_c_string_ptr(format!(
                "{{\"ok\":false,\"error\":{},\"take_index\":{i}}}",
                json_escape(err)
            ));
        }
    }

    match rec.build() {
        Ok(built) => into_c_string_ptr(format!(
            "{{\"ok\":true,\"take_count\":{},\"self_consistency\":{:.4},\"template\":{}}}",
            built.take_count,
            built.self_consistency,
            template_to_json(&built.template),
        )),
        Err(err) => into_c_string_ptr(format!("{{\"ok\":false,\"error\":{}}}", json_escape(err))),
    }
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

    // ------------------------------------------------------------------ Acoustic Gesture DSP Tests

    fn make_impulse_burst(
        sr: u32,
        total_ms: usize,
        onsets_ms: &[usize],
        freqs_hz: &[f64],
        decay_ms: f64,
        amp: f64,
    ) -> Vec<i16> {
        let total_samples = (sr as usize * total_ms) / 1000;
        let mut buf = vec![0.0f64; total_samples];
        let decay_s = decay_ms / 1000.0;
        for &onset_ms in onsets_ms {
            let start = (sr as usize * onset_ms) / 1000;
            let dur = ((decay_s * 5.0) * sr as f64) as usize;
            for i in 0..dur {
                let idx = start + i;
                if idx >= total_samples {
                    break;
                }
                let t = i as f64 / sr as f64;
                let env = (-t / decay_s).exp();
                let mut sig = 0.0;
                for (k, &f) in freqs_hz.iter().enumerate() {
                    sig += (2.0 * PI * f * t + k as f64 * 0.7).sin();
                }
                sig /= freqs_hz.len().max(1) as f64;
                buf[idx] += env * sig * amp;
            }
        }
        buf.into_iter()
            .map(|v| (v.clamp(-1.0, 1.0) * 32767.0).round() as i16)
            .collect()
    }

    fn make_whistle_up(sr: u32, total_ms: usize, f_start: f64, f_end: f64, amp: f64) -> Vec<i16> {
        let n = (sr as usize * total_ms) / 1000;
        let dur_s = total_ms as f64 / 1000.0;
        let mut phase = 0.0f64;
        (0..n)
            .map(|i| {
                let frac = i as f64 / n.max(1) as f64;
                let freq = f_start + (f_end - f_start) * frac;
                phase += 2.0 * PI * freq / sr as f64;
                let fade = (frac * 12.0).min(1.0).min(((1.0 - frac) * 12.0).min(1.0));
                let _ = dur_s;
                ((phase.sin() * amp * fade) * 32767.0)
                    .round()
                    .clamp(-32768.0, 32767.0) as i16
            })
            .collect()
    }

    fn make_shhh(sr: u32, total_ms: usize, amp: f64) -> Vec<i16> {
        let n = (sr as usize * total_ms) / 1000;
        // Deterministic pseudo-random high-passed noise (>3 kHz) via 2nd-order difference
        let mut state: u64 = 0x5eed_cafe_1234_5678;
        let mut prev1 = 0.0f64;
        let mut prev2 = 0.0f64;
        (0..n)
            .map(|_| {
                state = state.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let white = ((((state >> 32) as i32) as f64) / (i32::MAX as f64)).clamp(-1.0, 1.0);
                let hp = 0.35 * (white - prev1) + 0.15 * (white - 2.0 * prev1 + prev2);
                prev2 = prev1;
                prev1 = white;
                (hp.clamp(-1.0, 1.0) * amp * 32767.0).round() as i16
            })
            .collect()
    }

    fn make_voiced_speech_burst(sr: u32, total_ms: usize) -> Vec<i16> {
        let n = (sr as usize * total_ms) / 1000;
        (0..n)
            .map(|i| {
                let t = i as f64 / sr as f64;
                let syll = 0.55 + 0.45 * (2.0 * PI * 3.8 * t).sin();
                let v = 0.45 * (2.0 * PI * 145.0 * t).sin()
                    + 0.30 * (2.0 * PI * 480.0 * t).sin()
                    + 0.18 * (2.0 * PI * 1120.0 * t).sin()
                    + 0.07 * (2.0 * PI * 2250.0 * t).sin();
                ((v * syll * 0.45) * 32767.0)
                    .round()
                    .clamp(-32768.0, 32767.0) as i16
            })
            .collect()
    }

    fn feed_clip_collect_matches(
        det: &mut AcousticGestureDetector,
        clip: &[i16],
        speech_active: bool,
    ) -> Vec<String> {
        let mut matches = Vec::new();
        let mut ts_ms = 0u64;
        for chunk in clip.chunks(320) {
            if let Some(m) = det.process_frame(chunk, ts_ms, speech_active) {
                if let Some(t) = det.template(m.template_index) {
                    matches.push(t.id.clone());
                }
            }
            ts_ms += 20;
        }
        // The quiet a gesture needs after it (600 ms)
        let silence = [0i16; 320];
        for _ in 0..30 {
            if let Some(m) = det.process_frame(&silence, ts_ms, speech_active) {
                if let Some(t) = det.template(m.template_index) {
                    matches.push(t.id.clone());
                }
            }
            ts_ms += 20;
        }
        matches
    }

    #[test]
    fn sound_gesture_classifies_all_builtin_patterns_accurately() {
        // 1. Single snap
        let mut det = AcousticGestureDetector::with_builtins();
        let single_snap = make_impulse_burst(16_000, 200, &[40], &[2600.0, 3900.0, 5100.0], 2.2, 0.85);
        assert_eq!(feed_clip_collect_matches(&mut det, &single_snap, false), vec!["single_snap"]);

        // 2. Double snap (180 ms apart) — must NOT also emit single_snap
        det.reset();
        let double_snap = make_impulse_burst(16_000, 500, &[40, 220], &[2500.0, 3800.0, 4900.0], 2.4, 0.85);
        assert_eq!(feed_clip_collect_matches(&mut det, &double_snap, false), vec!["double_snap"]);

        // 3. Triple clap (160 ms apart) — broadband 1100..3400 Hz
        det.reset();
        let triple_clap = make_impulse_burst(
            16_000,
            700,
            &[40, 200, 360],
            &[1150.0, 1650.0, 2400.0, 3400.0],
            3.2,
            0.85,
        );
        assert_eq!(feed_clip_collect_matches(&mut det, &triple_clap, false), vec!["triple_clap"]);

        // 4. Desk knock (2 low-frequency damped thuds 180 ms apart)
        det.reset();
        let desk_knock = make_impulse_burst(16_000, 500, &[40, 220], &[220.0, 380.0, 560.0], 3.5, 0.90);
        assert_eq!(feed_clip_collect_matches(&mut det, &desk_knock, false), vec!["desk_knock"]);

        // 5. Whistle up (rising narrowband sweep 1450 -> 2500 Hz)
        det.reset();
        let whistle = make_whistle_up(16_000, 500, 1450.0, 2500.0, 0.55);
        let wm = feed_clip_collect_matches(&mut det, &whistle, false);
        assert!(wm.contains(&"whistle_up".to_string()), "expected whistle_up, got {wm:?}");

        // 6. Shhh (sustained high-frequency broadband fricative)
        det.reset();
        let shhh = make_shhh(16_000, 800, 0.45);
        let sm = feed_clip_collect_matches(&mut det, &shhh, false);
        assert!(sm.contains(&"shhh".to_string()), "expected shhh, got {sm:?}");
    }

    #[test]
    fn sound_gesture_rejects_normal_sine_and_speech_and_enforces_speech_vad_guard() {
        let mut det = AcousticGestureDetector::with_builtins();

        // Steady 440 Hz sine wave -> 0 false triggers
        let sine440 = sine_i16(440.0, 16_000, 1.0, 0.5);
        assert!(
            feed_clip_collect_matches(&mut det, &sine440, false).is_empty(),
            "440 Hz sine should never trigger a sound gesture"
        );

        // Steady 2000 Hz sine wave -> 0 false triggers (no upward pitch glide)
        det.reset();
        let sine2k = sine_i16(2000.0, 16_000, 1.0, 0.5);
        assert!(
            feed_clip_collect_matches(&mut det, &sine2k, false).is_empty(),
            "flat 2000 Hz sine should never trigger whistle_up"
        );

        // Normal voiced speech burst -> 0 false triggers even with external_speech_active=false
        det.reset();
        let speech = make_voiced_speech_burst(16_000, 1200);
        assert!(
            feed_clip_collect_matches(&mut det, &speech, false).is_empty(),
            "voiced speech burst must not false-trigger"
        );

        // While a person talks nothing is a gesture, claps included: words sound like all of them.
        let snap = make_impulse_burst(16_000, 200, &[40], &[2600.0, 3900.0], 2.2, 0.85);
        let clap = make_impulse_burst(16_000, 700, &[40, 200, 360], &[1200.0, 1900.0, 3100.0], 3.0, 0.85);
        let knock = make_impulse_burst(16_000, 500, &[40, 220], &[220.0, 380.0, 560.0], 3.5, 0.90);
        for sound in [&snap, &clap, &knock] {
            det.reset();
            assert!(feed_clip_collect_matches(&mut det, sound, true).is_empty());
        }

        // Typing is a long run of hits, not a snap, a double snap or three claps.
        let keys: Vec<usize> = (0..24).map(|i| 40 + i * 150 + (i % 5) * 23).collect();
        for tones in [&[2600.0, 3900.0, 5100.0][..], &[1150.0, 1650.0, 2400.0, 3400.0], &[220.0, 380.0, 560.0]] {
            det.reset();
            let typing = make_impulse_burst(16_000, 4000, &keys, tones, 2.4, 0.85);
            assert_eq!(feed_clip_collect_matches(&mut det, &typing, false), Vec::<String>::new(), "{tones:?}");
        }

        // Two low syllables have a knock's rhythm but do not die away like one.
        det.reset();
        let syllables = make_impulse_burst(16_000, 900, &[40, 340], &[220.0, 380.0, 560.0], 60.0, 0.85);
        assert_eq!(feed_clip_collect_matches(&mut det, &syllables, false), Vec::<String>::new());
    }

    #[test]
    fn sound_gesture_3take_custom_recorder_matches_4th_take_and_rejects_mismatch() {
        let mut recorder = AcousticTemplateRecorder::new("pen_double_click", "Pen double click");
        // 3 user takes with natural timing & frequency variation
        let t1 = make_impulse_burst(16_000, 450, &[40, 180], &[3400.0, 5200.0], 1.8, 0.82);
        let t2 = make_impulse_burst(16_000, 450, &[40, 200], &[3500.0, 5100.0], 1.9, 0.78);
        let t3 = make_impulse_burst(16_000, 450, &[40, 165], &[3350.0, 5300.0], 1.7, 0.86);

        recorder.push_take(&t1, 16_000).expect("take 1");
        recorder.push_take(&t2, 16_000).expect("take 2");
        recorder.push_take(&t3, 16_000).expect("take 3");

        let built = recorder.build().expect("build custom template");
        assert_eq!(built.take_count, 3);
        assert_eq!(built.template.pulse_count, 2);
        assert!(built.template.has_mel_embedding);
        assert!(
            built.self_consistency >= 0.85,
            "expected high self-consistency across 3 takes, got {}",
            built.self_consistency
        );

        // 4th test take must match cleanly!
        let mut det = AcousticGestureDetector::new(vec![built.template.clone()]);
        let take4 = make_impulse_burst(16_000, 450, &[40, 190], &[3420.0, 5180.0], 1.8, 0.80);
        let matched = feed_clip_collect_matches(&mut det, &take4, false);
        assert_eq!(matched, vec!["pen_double_click"]);

        // Very different acoustic profile (low-frequency desk knock) must NOT match!
        det.reset();
        let knock = make_impulse_burst(16_000, 450, &[40, 190], &[220.0, 380.0], 3.5, 0.88);
        assert!(
            feed_clip_collect_matches(&mut det, &knock, false).is_empty(),
            "unrelated low-frequency desk knock must not match custom pen_double_click"
        );
    }

    #[test]
    fn sound_gesture_c_abi_build_and_classify_roundtrip() {
        let t1 = make_impulse_burst(16_000, 450, &[40, 190], &[3200.0, 4800.0], 2.0, 0.82);
        let t2 = make_impulse_burst(16_000, 450, &[40, 200], &[3250.0, 4750.0], 2.0, 0.80);
        let t3 = make_impulse_burst(16_000, 450, &[40, 180], &[3150.0, 4850.0], 2.0, 0.84);
        let take4 = make_impulse_burst(16_000, 450, &[40, 195], &[3210.0, 4810.0], 2.0, 0.82);

        let id_c = std::ffi::CString::new("tongue_pop").unwrap();
        let label_c = std::ffi::CString::new("Tongue pop").unwrap();
        let ptrs = [t1.as_ptr(), t2.as_ptr(), t3.as_ptr()];
        let lens = [t1.len(), t2.len(), t3.len()];

        unsafe {
            let built_ptr = live_audio_dsp_build_sound_template_json(
                id_c.as_ptr(),
                label_c.as_ptr(),
                ptrs.as_ptr(),
                lens.as_ptr(),
                3,
                16_000,
            );
            assert!(!built_ptr.is_null());
            let built_json = std::ffi::CStr::from_ptr(built_ptr).to_string_lossy().into_owned();
            live_audio_dsp_free_string(built_ptr);
            assert!(built_json.contains("\"ok\":true"), "build failed: {built_json}");
            assert!(built_json.contains("\"tongue_pop\""), "missing id: {built_json}");

            // Pass the built template JSON array into live_audio_dsp_classify_sound_gesture_json
            let templates_arr_c = std::ffi::CString::new(format!("[{built_json}]")).unwrap();
            let cls_ptr = live_audio_dsp_classify_sound_gesture_json(
                take4.as_ptr(),
                take4.len(),
                16_000,
                false,
                templates_arr_c.as_ptr(),
            );
            assert!(!cls_ptr.is_null());
            let cls_json = std::ffi::CStr::from_ptr(cls_ptr).to_string_lossy().into_owned();
            live_audio_dsp_free_string(cls_ptr);
            assert!(cls_json.contains("\"matched\":true"), "classify missed: {cls_json}");
            assert!(cls_json.contains("\"tongue_pop\""), "wrong template: {cls_json}");
        }
    }

    #[test]
    fn sound_gesture_per_frame_latency_is_sub_1ms() {
        let mut templates = builtin_sound_gesture_templates();
        // Add 2 extra mel-embedding custom templates to exercise the full hot path
        let mut rec = AcousticTemplateRecorder::new("custom_a", "Custom A");
        let s = make_impulse_burst(16_000, 400, &[40, 180], &[3000.0, 4500.0], 2.0, 0.8);
        rec.push_take(&s, 16_000).unwrap();
        rec.push_take(&s, 16_000).unwrap();
        rec.push_take(&s, 16_000).unwrap();
        templates.push(rec.build().unwrap().template);

        let mut det = AcousticGestureDetector::new(templates);
        let frame = make_impulse_burst(16_000, 20, &[5], &[2600.0, 3900.0], 2.2, 0.8);
        assert_eq!(frame.len(), 320);

        // Warmup
        for i in 0..50u64 {
            let _ = det.process_frame(&frame, i * 20, false);
        }

        const ITERS: usize = 1000;
        let mut samples_us = Vec::with_capacity(ITERS);
        let total_t0 = std::time::Instant::now();
        for i in 0..ITERS {
            let t0 = std::time::Instant::now();
            let _ = det.process_frame(&frame, (50 + i as u64) * 20, false);
            samples_us.push(t0.elapsed().as_nanos() as f64 / 1000.0);
        }
        let total_us = total_t0.elapsed().as_nanos() as f64 / 1000.0;
        let mean_us = total_us / ITERS as f64;
        samples_us.sort_by(|a, b| a.partial_cmp(b).unwrap());
        let p99_us = samples_us[(ITERS * 99) / 100];
        println!("ACOUSTIC_DSP_BENCH mean_us={mean_us:.2} p99_us={p99_us:.2} iters={ITERS}");
        assert!(
            mean_us < 1000.0,
            "per-frame mean latency exceeded 1.0 ms: {mean_us:.2} us"
        );
        assert!(
            p99_us < 1000.0,
            "per-frame p99 latency exceeded 1.0 ms: {p99_us:.2} us"
        );
    }

    #[test]
    fn signed_pitch_delta_distinguishes_whistle_up_from_whistle_down() {
        let make_chirp = |f0: f64, f1: f64, ms: usize| -> Vec<i16> {
            let sr = 16_000usize;
            let n = (sr * ms) / 1000;
            let mut phase = 0.0f64;
            (0..n)
                .map(|i| {
                    let frac = i as f64 / n.max(1) as f64;
                    let freq = f0 + (f1 - f0) * frac;
                    phase += 2.0 * PI * freq / sr as f64;
                    (phase.sin() * 0.72 * 32767.0).round() as i16
                })
                .collect()
        };

        let mut up = AcousticGestureTemplate::default();
        up.id = "whistle_up".to_string();
        up.label = "Whistle up".to_string();
        up.pulse_count = 0;
        up.min_centroid_hz = 1100.0;
        up.max_centroid_hz = 4800.0;
        up.min_crest = 1.1;
        up.min_duration_ms = 260;
        up.min_tonality = 8.5;
        up.min_pitch_delta_hz = 140.0;

        let mut down = up.clone();
        down.id = "whistle_down".to_string();
        down.label = "Whistle down".to_string();
        down.min_centroid_hz = 900.0;
        down.min_pitch_delta_hz = -140.0;

        let mut det = AcousticGestureDetector::new(vec![up, down]);
        let rising = make_chirp(1500.0, 2400.0, 420);
        let falling = make_chirp(2400.0, 1500.0, 420);

        let up_matches = feed_clip_collect_matches(&mut det, &rising, false);
        assert_eq!(up_matches, vec!["whistle_up"]);

        det.reset();
        let down_matches = feed_clip_collect_matches(&mut det, &falling, false);
        assert_eq!(down_matches, vec!["whistle_down"]);
    }
}
