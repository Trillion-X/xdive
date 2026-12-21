//! Silent words: silently mouthed tasks read from headphone/IMU motion templates.
//!
//! Full Rust port of `silent_words.py` upgraded with native cosine-similarity motion
//! template scoring AND strict acceptance-threshold enforcement (never acts on an
//! unaccepted reading).

use crate::error::LiveAudioError;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::Path;

pub const SETUP_HINT: &str = "npm ci --prefix tools/content-identity";

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SilentWordsReading {
    pub accepted: bool,
    pub label: Option<String>,
    pub words: Option<String>,
    pub confidence: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SilentWordsAnswer {
    pub error: Option<String>,
    pub reading: Option<SilentWordsReading>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MotionTemplate {
    pub label: String,
    pub words: String,
    pub centroid: Vec<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SilentWordsModel {
    #[serde(default = "default_threshold")]
    pub threshold: f64,
    #[serde(default)]
    pub templates: Vec<MotionTemplate>,
}

fn default_threshold() -> f64 {
    0.82
}

/// Evaluate a JSON answer from any silent-words recorder (Node bridge or native IMU)
/// enforcing the exact fail-closed acceptance rule from `silent_words.py`.
pub fn evaluate_silent_answer(answer: &SilentWordsAnswer) -> Result<String, LiveAudioError> {
    if let Some(ref err) = answer.error {
        let mut why = err.clone();
        if why.contains("@noble/hashes") {
            why.push_str(&format!(" (run once: {SETUP_HINT})"));
        }
        return Err(LiveAudioError::SilentWordsRejected { message: why });
    }
    let Some(ref reading) = answer.reading else {
        return Err(LiveAudioError::SilentWordsRejected {
            message: "no words sure enough to act on (best match 'nothing' at 0.00)".to_string(),
        });
    };
    if !reading.accepted {
        let heard = reading.label.as_deref().unwrap_or("nothing");
        return Err(LiveAudioError::SilentWordsRejected {
            message: format!(
                "no words sure enough to act on (best match '{}' at {:.2})",
                heard, reading.confidence
            ),
        });
    }
    let words = reading
        .words
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| LiveAudioError::SilentWordsRejected {
            message: "accepted silent-words reading missing words".to_string(),
        })?;
    Ok(words.to_string())
}

fn cosine(a: &[f64], b: &[f64]) -> f64 {
    if a.is_empty() || a.len() != b.len() {
        return 0.0;
    }
    let mut dot = 0.0;
    let mut na = 0.0;
    let mut nb = 0.0;
    for (&x, &y) in a.iter().zip(b.iter()) {
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    let denom = (na * nb).sqrt();
    if denom <= 1e-12 {
        0.0
    } else {
        (dot / denom).clamp(-1.0, 1.0)
    }
}

/// Classify a motion feature vector directly in pure Rust against a trained `SilentWordsModel`.
pub fn classify_motion_take(features: &[f64], model: &SilentWordsModel) -> SilentWordsReading {
    if features.is_empty() || model.templates.is_empty() {
        return SilentWordsReading {
            accepted: false,
            label: None,
            words: None,
            confidence: 0.0,
        };
    }
    let mut best_score = -1.0f64;
    let mut best_tpl: Option<&MotionTemplate> = None;
    for tpl in &model.templates {
        let score = cosine(features, &tpl.centroid);
        if score > best_score {
            best_score = score;
            best_tpl = Some(tpl);
        }
    }
    let Some(tpl) = best_tpl else {
        return SilentWordsReading {
            accepted: false,
            label: None,
            words: None,
            confidence: 0.0,
        };
    };
    let accepted = best_score >= model.threshold;
    SilentWordsReading {
        accepted,
        label: Some(tpl.label.clone()),
        words: if accepted { Some(tpl.words.clone()) } else { None },
        confidence: (best_score * 10_000.0).round() / 10_000.0,
    }
}

pub fn load_model(path: impl AsRef<Path>) -> Result<SilentWordsModel, LiveAudioError> {
    let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| LiveAudioError::SilentWordsRejected {
        message: format!(
            "could not read the silent-words model {}: {e}",
            path.as_ref().display()
        ),
    })?;
    serde_json::from_str(&raw).map_err(|e| LiveAudioError::SilentWordsRejected {
        message: format!(
            "could not parse the silent-words model {}: {e}",
            path.as_ref().display()
        ),
    })
}

pub fn evaluate_answer_value(val: &Value) -> Result<String, LiveAudioError> {
    let ans: SilentWordsAnswer =
        serde_json::from_value(val.clone()).map_err(|e| LiveAudioError::InvalidJson {
            message: e.to_string(),
        })?;
    evaluate_silent_answer(&ans)
}

/// Bridge trait for attaching a live IMU / headphone motion recorder (`silent_words.py` parity).
/// Never fakes success: when no runner is attached, `read_silent_words` fails closed.
pub trait SilentWordsRunner: Send + Sync {
    fn record_and_classify(
        &self,
        model_path: &Path,
        seconds: f64,
    ) -> Result<SilentWordsAnswer, LiveAudioError>;
}

/// Record a silently mouthed take through an attached `SilentWordsRunner` and enforce
/// fail-closed threshold acceptance. Fails closed if no runner is attached or `seconds` is invalid.
pub fn read_silent_words(
    model_path: impl AsRef<Path>,
    seconds: f64,
    runner: Option<&dyn SilentWordsRunner>,
) -> Result<String, LiveAudioError> {
    if !seconds.is_finite() || seconds <= 0.0 || seconds > 30.0 {
        return Err(LiveAudioError::SilentWordsRejected {
            message: format!("invalid silent-words recording duration: {seconds}"),
        });
    }
    let Some(r) = runner else {
        return Err(LiveAudioError::SilentWordsRejected {
            message: "silent-words IMU runner is not attached (fail closed)".to_string(),
        });
    };
    let answer = r.record_and_classify(model_path.as_ref(), seconds)?;
    evaluate_silent_answer(&answer)
}
