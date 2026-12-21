//! Utterance stitching (`line_join.py` full parity).
//!
//! Holds an incomplete utterance when the end-of-turn model predicts the speaker
//! will continue, joining subsequent words & PCM bytes if they arrive within `window_s`.

use crate::errors::{Result, TurnDetectorError, TurnDetectorErrorCode};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LineJoin {
    window_s: f64,
    text: String,
    pcm: Vec<u8>,
    due: Option<f64>,
}

impl LineJoin {
    pub fn new(window_s: f64) -> Result<Self> {
        if !window_s.is_finite() || window_s < 0.0 {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::InvalidWindowParameter,
                "invalid_line_join_window",
                "LineJoin window_s must be finite and >= 0.0",
            ));
        }
        Ok(Self {
            window_s,
            text: String::new(),
            pcm: Vec::new(),
            due: None,
        })
    }

    pub fn window_s(&self) -> f64 {
        self.window_s
    }

    pub fn is_held(&self) -> bool {
        self.due.is_some()
    }

    /// Prepend any held words and PCM audio to the new segment, clearing the hold.
    pub fn join(&mut self, text: &str, pcm: &[u8]) -> (String, Vec<u8>) {
        if self.due.is_none() {
            return (text.to_string(), pcm.to_vec());
        }
        let (held_text, mut held_pcm) = self.take();
        let joined_text = format!("{held_text} {text}").trim().to_string();
        held_pcm.extend_from_slice(pcm);
        (joined_text, held_pcm)
    }

    /// Hold an unfinished segment until `now + window_s`.
    pub fn hold(&mut self, text: impl Into<String>, pcm: Vec<u8>, now: f64) {
        self.text = text.into();
        self.pcm = pcm;
        self.due = Some(now + self.window_s);
    }

    /// Seconds until the hold is due (`0.0` when due), or `None` when nothing is held.
    pub fn wait_s(&self, now: f64) -> Option<f64> {
        self.due.map(|d| (d - now).max(0.0))
    }

    /// Release and return any held `(text, pcm)`, leaving the hold empty.
    pub fn take(&mut self) -> (String, Vec<u8>) {
        let text = std::mem::take(&mut self.text);
        let pcm = std::mem::take(&mut self.pcm);
        self.due = None;
        (text, pcm)
    }
}
