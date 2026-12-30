//! V72-8 SFX hearing detector beside the turn gate + edit-recipe SFX cues + hand-mark benchmark.
//!
//! Full Rust parity for `do-work/sfx_detector.py`:
//! - Zero GPU load, sub-millisecond per-frame deterministic DSP transient classifier
//! - Open-DATA `classes` (Pattern 81: `bonk`, `thud`, `clap`, `chime`, or any custom class like
//!   `cough`, `snap`, `keyboard` defined in `read-data/sfx-hearing.json`!)
//! - Pure-Rust 16-bit PCM WAV reader (`read_wav_mono_float`)
//! - Canonical edit-recipe SFX cue emission + `.made-from.json` SHA-256 provenance
//! - Ground-truth hand-mark scorer (`score_against_hand_marks`)

use crate::config::SfxHearingConfig;
use crate::errors::{Result, TurnDetectorError, TurnDetectorErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SfxHearingRow {
    pub row_kind: String,
    pub sfx_kind: String,
    pub at_ms: f64,
    pub rms: f64,
    pub zcr: f64,
    pub crest: f64,
    pub confidence: f64,
    pub route_id: String,
    pub detect_ms: f64,
}

fn round_n(v: f64, digits: i32) -> f64 {
    let f = 10_f64.powi(digits);
    (v * f).round() / f
}

/// Streaming frame-level SFX detector running beside `end_of_turn` at `< 1 ms` per frame.
#[derive(Debug, Clone)]
pub struct SfxFrameDetector {
    pub config: SfxHearingConfig,
    baseline_rms: f64,
    last_fire_ms: f64,
}

impl SfxFrameDetector {
    pub fn new(config: SfxHearingConfig) -> Result<Self> {
        config.validate()?;
        Ok(Self {
            config,
            baseline_rms: 0.01,
            last_fire_ms: -1e9,
        })
    }

    pub fn from_default_or_path(path: Option<&Path>) -> Result<Self> {
        let cfg = SfxHearingConfig::load_default_or_path(path)?;
        Self::new(cfg)
    }

    pub fn reset(&mut self) {
        self.baseline_rms = 0.01;
        self.last_fire_ms = -1e9;
    }

    fn classify(&self, zcr: f64, crest: f64) -> String {
        for spec in &self.config.classes {
            if zcr >= spec.zcr_min && zcr <= spec.zcr_max && crest >= spec.peak_crest_min {
                return spec.kind.clone();
            }
        }
        self.config.classes[0].kind.clone()
    }

    /// Process one mono float audio frame at timestamp `at_ms`.
    pub fn process_frame(&mut self, samples: &[f32], at_ms: f64) -> Option<SfxHearingRow> {
        let t0 = Instant::now();
        let n = samples.len();
        if n == 0 || !at_ms.is_finite() {
            return None;
        }
        let mut sq = 0.0_f64;
        let mut peak = 0.0_f64;
        let mut crossings = 0usize;
        let mut prev = if samples[0].is_finite() {
            samples[0] as f64
        } else {
            0.0
        };
        for &s in samples {
            let x = if s.is_finite() { s as f64 } else { 0.0 };
            sq += x * x;
            let ax = x.abs();
            if ax > peak {
                peak = ax;
            }
            if (x >= 0.0) != (prev >= 0.0) {
                crossings += 1;
            }
            prev = x;
        }
        let rms = (sq / (n as f64)).sqrt();
        let zcr = (crossings as f64) / (n as f64);
        let crest = if rms > 1e-9 { peak / rms } else { 0.0 };

        let ratio = rms / self.baseline_rms.max(1e-4);
        let aud = &self.config.audio;
        if rms >= aud.onset_rms_floor
            && ratio >= aud.onset_ratio_over_baseline
            && (at_ms - self.last_fire_ms) >= aud.min_event_gap_ms
        {
            let kind = self.classify(zcr, crest);
            let conf = round_n(0.55 + 0.08 * ratio.min(5.5), 4).min(0.99);
            let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
            self.last_fire_ms = at_ms;
            Some(SfxHearingRow {
                row_kind: "hearing_sfx".to_string(),
                sfx_kind: kind,
                at_ms: round_n(at_ms, 2),
                rms: round_n(rms, 4),
                zcr: round_n(zcr, 4),
                crest: round_n(crest, 4),
                confidence: conf,
                route_id: self.config.model_route.route_id.clone(),
                detect_ms: round_n(elapsed_ms, 6),
            })
        } else {
            self.baseline_rms = 0.92 * self.baseline_rms + 0.08 * rms;
            None
        }
    }
}

/// Pure-Rust 16-bit PCM RIFF WAV reader (downmixes multi-channel to mono `f32`).
pub fn read_wav_mono_float(path: impl AsRef<Path>) -> Result<(Vec<f32>, u32)> {
    let p = path.as_ref();
    let bytes = fs::read(p).map_err(|e| {
        TurnDetectorError::new(
            TurnDetectorErrorCode::WavIoError,
            "wav_io_error",
            format!("failed to read WAV {}: {e}", p.display()),
        )
    })?;
    if bytes.len() < 44 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err(TurnDetectorError::new(
            TurnDetectorErrorCode::WavFormatUnsupported,
            "invalid_wav_header",
            "file is not a valid RIFF WAVE file",
        ));
    }
    let mut offset = 12usize;
    let mut channels: u16 = 0;
    let mut sample_rate: u32 = 0;
    let mut bits_per_sample: u16 = 0;
    let mut audio_format: u16 = 0;
    let mut data_slice: Option<&[u8]> = None;

    while offset + 8 <= bytes.len() {
        let chunk_id = &bytes[offset..offset + 4];
        let chunk_size = u32::from_le_bytes([
            bytes[offset + 4],
            bytes[offset + 5],
            bytes[offset + 6],
            bytes[offset + 7],
        ]) as usize;
        offset += 8;
        if offset + chunk_size > bytes.len() {
            break;
        }
        let chunk = &bytes[offset..offset + chunk_size];
        if chunk_id == b"fmt " && chunk.len() >= 16 {
            audio_format = u16::from_le_bytes([chunk[0], chunk[1]]);
            channels = u16::from_le_bytes([chunk[2], chunk[3]]);
            sample_rate = u32::from_le_bytes([chunk[4], chunk[5], chunk[6], chunk[7]]);
            bits_per_sample = u16::from_le_bytes([chunk[14], chunk[15]]);
        } else if chunk_id == b"data" {
            data_slice = Some(chunk);
        }
        offset += chunk_size + (chunk_size % 2);
    }

    if audio_format != 1 || bits_per_sample != 16 || channels == 0 || sample_rate == 0 {
        return Err(TurnDetectorError::new(
            TurnDetectorErrorCode::WavFormatUnsupported,
            "unsupported_wav_format",
            format!(
                "Expected 16-bit PCM WAV, got format={audio_format}, bits={bits_per_sample}, ch={channels}, sr={sample_rate}"
            ),
        ));
    }
    let raw = data_slice.ok_or_else(|| {
        TurnDetectorError::new(
            TurnDetectorErrorCode::WavFormatUnsupported,
            "missing_wav_data_chunk",
            "WAV file missing data chunk",
        )
    })?;

    let frame_bytes = (channels as usize) * 2;
    let n_frames = raw.len() / frame_bytes;
    let mut out = Vec::with_capacity(n_frames);
    let ch = channels as usize;
    for f in 0..n_frames {
        let mut sum = 0.0_f64;
        for c in 0..ch {
            let idx = (f * ch + c) * 2;
            let sample = i16::from_le_bytes([raw[idx], raw[idx + 1]]) as f64;
            sum += sample;
        }
        out.push((sum / (32768.0 * (ch as f64))) as f32);
    }
    Ok((out, sample_rate))
}

/// Scan a WAV clip frame-by-frame, returning detected `SfxHearingRow` events and per-frame latency in ms.
pub fn detect_sfx_in_wav(
    wav_path: impl AsRef<Path>,
    policy: Option<SfxHearingConfig>,
) -> Result<(Vec<SfxHearingRow>, Vec<f64>)> {
    let cfg = match policy {
        Some(c) => c,
        None => SfxHearingConfig::load_default_or_path(None)?,
    };
    let (samples, sr) = read_wav_mono_float(wav_path)?;
    let frame_len = (((sr as f64) * cfg.audio.frame_ms / 1000.0).round() as usize).max(1);
    let mut detector = SfxFrameDetector::new(cfg)?;
    let mut events = Vec::new();
    let mut latencies_ms = Vec::new();

    let mut idx = 0usize;
    while idx < samples.len() {
        let end = (idx + frame_len).min(samples.len());
        let chunk = &samples[idx..end];
        if chunk.len() < frame_len / 2 {
            break;
        }
        let at_ms = (idx as f64 / sr as f64) * 1000.0;
        let t0 = Instant::now();
        let hit = detector.process_frame(chunk, at_ms);
        latencies_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
        if let Some(ev) = hit {
            events.push(ev);
        }
        idx += frame_len;
    }
    Ok((events, latencies_ms))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EditRecipeSfxCue {
    pub cue_id: String,
    pub track: String,
    pub sfx_kind: String,
    pub at_ms: f64,
    pub duration_ms: u32,
    pub gain_db: f64,
    pub confidence: f64,
    pub route_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EditRecipeSfxDocument {
    pub schema_version: u32,
    pub kind: String,
    pub source_path: String,
    pub source_sha256: String,
    pub cue_count: usize,
    pub cues: Vec<EditRecipeSfxCue>,
}

fn sha256_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    format!("{:x}", h.finalize())
}

/// Pure-Rust UTC ISO-8601 formatter (`YYYY-MM-DDTHH:MM:SSZ`) from Unix epoch seconds.
pub fn format_utc_iso8601(unix_seconds: u64) -> String {
    let secs = unix_seconds as i64;
    let days = secs.div_euclid(86_400);
    let sod = secs.rem_euclid(86_400);
    let hour = sod / 3600;
    let minute = (sod % 3600) / 60;
    let second = sod % 60;

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{minute:02}:{second:02}Z")
}

/// Emit canonical edit-recipe SFX cues + `<recipe_path>.made-from.json` provenance.
pub fn build_edit_recipe_sfx_cues(
    events: &[SfxHearingRow],
    source_wav: impl AsRef<Path>,
    recipe_path: Option<&Path>,
    policy: Option<SfxHearingConfig>,
) -> Result<EditRecipeSfxDocument> {
    let cfg = match policy {
        Some(c) => c,
        None => SfxHearingConfig::load_default_or_path(None)?,
    };
    let gain_by_kind: BTreeMap<&str, f64> = cfg
        .classes
        .iter()
        .map(|c| (c.kind.as_str(), c.default_cue_gain_db))
        .collect();
    let src = source_wav.as_ref();
    let src_sha = if src.is_file() {
        fs::read(src).map(|b| sha256_hex(&b)).unwrap_or_default()
    } else {
        String::new()
    };

    let cues: Vec<EditRecipeSfxCue> = events
        .iter()
        .enumerate()
        .map(|(i, ev)| EditRecipeSfxCue {
            cue_id: format!("sfx-{:03}", i + 1),
            track: cfg.edit_recipe_cue.track.clone(),
            sfx_kind: ev.sfx_kind.clone(),
            at_ms: ev.at_ms,
            duration_ms: cfg.edit_recipe_cue.default_duration_ms,
            gain_db: *gain_by_kind.get(ev.sfx_kind.as_str()).unwrap_or(&-3.0),
            confidence: ev.confidence,
            route_id: ev.route_id.clone(),
        })
        .collect();

    let recipe = EditRecipeSfxDocument {
        schema_version: 1,
        kind: "edit_recipe_sfx_cues".to_string(),
        source_path: src.display().to_string(),
        source_sha256: src_sha.clone(),
        cue_count: cues.len(),
        cues,
    };

    if let Some(rp) = recipe_path {
        if let Some(parent) = rp.parent() {
            fs::create_dir_all(parent).map_err(|e| {
                TurnDetectorError::new(
                    TurnDetectorErrorCode::RecipeWriteError,
                    "recipe_dir_error",
                    format!("failed to create dir {}: {e}", parent.display()),
                )
            })?;
        }
        let mut recipe_txt = serde_json::to_string_pretty(&recipe).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::RecipeWriteError,
                "recipe_serialize_error",
                format!("failed to serialize recipe: {e}"),
            )
        })?;
        recipe_txt.push('\n');
        fs::write(rp, &recipe_txt).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::RecipeWriteError,
                "recipe_write_error",
                format!("failed to write recipe {}: {e}", rp.display()),
            )
        })?;
        let out_sha = sha256_hex(recipe_txt.as_bytes());
        let unix_seconds = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let provenance: Value = json!({
            "tool": cfg.edit_recipe_cue.provenance_tool,
            "made_at": format_utc_iso8601(unix_seconds),
            "output_path": rp.display().to_string(),
            "output_sha256": out_sha,
            "inputs": [{"path": src.display().to_string(), "sha256": src_sha}],
        });
        let mut prov_txt = serde_json::to_string_pretty(&provenance).unwrap_or_default();
        prov_txt.push('\n');
        let prov_path = format!("{}.made-from.json", rp.display());
        fs::write(&prov_path, prov_txt).map_err(|e| {
            TurnDetectorError::new(
                TurnDetectorErrorCode::RecipeWriteError,
                "provenance_write_error",
                format!("failed to write provenance {prov_path}: {e}"),
            )
        })?;
    }

    Ok(recipe)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandMark {
    pub at_ms: f64,
    #[serde(default)]
    pub sfx_kind: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandMarkScore {
    pub hand_marks: usize,
    pub detected: usize,
    pub matched: usize,
    pub kind_matched: usize,
    pub precision: f64,
    pub recall: f64,
    pub max_error_ms: f64,
    pub tolerance_ms: f64,
}

/// Compare detected SFX hearing rows against ground-truth hand marks (`score_against_hand_marks` parity).
/// Loads `hand_mark_tolerance_ms` from `read-data/sfx-hearing.json` when neither `tolerance_ms`
/// nor `policy` is explicitly passed (zero hardcoded threshold).
pub fn score_against_hand_marks(
    events: &[SfxHearingRow],
    hand_marks: &[HandMark],
    tolerance_ms: Option<f64>,
    policy: Option<&SfxHearingConfig>,
) -> Result<HandMarkScore> {
    let tol = match tolerance_ms {
        Some(t) if t.is_finite() && t >= 0.0 => t,
        Some(_) => {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::InvalidWindowParameter,
                "invalid_tolerance_ms",
                "tolerance_ms must be finite and >= 0.0",
            ));
        }
        None => match policy {
            Some(p) => p.audio.hand_mark_tolerance_ms,
            None => SfxHearingConfig::load_default_or_path(None)?.audio.hand_mark_tolerance_ms,
        },
    };
    let mut used = BTreeSet::new();
    let mut matched = 0usize;
    let mut kind_matched = 0usize;
    let mut max_err = 0.0_f64;

    for mark in hand_marks {
        let mut best_i: Option<usize> = None;
        let mut best_err = f64::INFINITY;
        for (i, ev) in events.iter().enumerate() {
            if used.contains(&i) {
                continue;
            }
            let err = (ev.at_ms - mark.at_ms).abs();
            if err <= tol && err < best_err {
                best_err = err;
                best_i = Some(i);
            }
        }
        if let Some(i) = best_i {
            used.insert(i);
            matched += 1;
            let rounded = round_n(best_err, 2);
            if rounded > max_err {
                max_err = rounded;
            }
            if mark.sfx_kind.is_empty() || events[i].sfx_kind == mark.sfx_kind {
                kind_matched += 1;
            }
        }
    }

    let precision = if events.is_empty() {
        0.0
    } else {
        matched as f64 / events.len() as f64
    };
    let recall = if hand_marks.is_empty() {
        0.0
    } else {
        matched as f64 / hand_marks.len() as f64
    };

    Ok(HandMarkScore {
        hand_marks: hand_marks.len(),
        detected: events.len(),
        matched,
        kind_matched,
        precision: round_n(precision, 4),
        recall: round_n(recall, 4),
        max_error_ms: max_err,
        tolerance_ms: tol,
    })
}
