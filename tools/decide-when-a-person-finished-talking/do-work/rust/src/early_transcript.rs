//! Pause-window speculative early-transcript scheduler (`early_transcript.py` full parity).
//!
//! Runtime-agnostic deterministic state machine:
//! - Classifies 30 ms PCM16 windows into `"voice"`, `"sound"`, or `"quiet"` with EMA room noise floor
//! - After voice is heard, any sound above `after_min_db` or `noise_db + after_margin_db` discards
//!   the speculative transcript (protecting soft final words)
//! - Queries pluggable `SmartTurnScorer` at DATA `ask_after_ms` checkpoints
//! - Integrates optional `EarlybirdStream` for zero-wait predictive early commits
//! - Emits explicit `EarlyTranscriptDirective` actions so sync or async callers drive STT cleanly

use crate::dsp::db_of_pcm16;
use crate::earlybird::EarlybirdStream;
use crate::errors::{Result, TurnDetectorError, TurnDetectorErrorCode};
use crate::smart_turn::TurnScorer;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::time::Instant;

pub const WINDOW_MS: u32 = 30;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct EarlyStats {
    pub started: u64,
    pub used: u64,
    pub discarded: u64,
    pub wait_ms: f64,
    pub turn_triggers: u64,
    pub early_commits: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum EarlyTranscriptDirective {
    None,
    /// Speculative pause/turn trigger fired: caller should dispatch async/sync STT on `pcm_len` bytes.
    StartSpeculative { pcm_len: usize },
    /// Earlybird predictive stream committed early above confidence threshold.
    CommittedEarly { text: String },
    /// Speaker resumed talking; previously valid speculative/stream transcript was discarded.
    Discarded,
}

#[derive(Debug, Clone)]
pub struct EarlyTranscriberConfig {
    pub rate: u32,
    pub after_min_db: f64,
    pub pause_ms: u32,
    pub margin_db: f64,
    pub min_db: f64,
    pub after_margin_db: f64,
    pub noise_db: f64,
    pub require_turn_finished: bool,
}

impl Default for EarlyTranscriberConfig {
    fn default() -> Self {
        Self {
            rate: 16_000,
            after_min_db: -55.0,
            pause_ms: 250,
            margin_db: 12.0,
            min_db: -45.0,
            after_margin_db: 6.0,
            noise_db: -60.0,
            require_turn_finished: false,
        }
    }
}

pub struct EarlyTranscriber {
    pub config: EarlyTranscriberConfig,
    pub noise_db: f64,
    pub stats: EarlyStats,
    turn_detector: Option<Box<dyn TurnScorer>>,
    stream_stt: Option<EarlybirdStream>,
    heard: bool,
    silent_samples: usize,
    snap_len: Option<usize>,
    valid: bool,
    in_flight: bool,
    pending_text: Option<String>,
    rest: Vec<u8>,
    asked_quiet_ms: BTreeSet<u32>,
    stream_text: Option<String>,
    stream_valid: bool,
    stream_reported_text: Option<String>,
    turn_finished_for_pause: bool,
    take_wait_started_at: Option<Instant>,
}

impl EarlyTranscriber {
    pub fn new(
        config: EarlyTranscriberConfig,
        turn_detector: Option<Box<dyn TurnScorer>>,
        stream_stt: Option<EarlybirdStream>,
    ) -> Result<Self> {
        if config.rate == 0 {
            return Err(TurnDetectorError::new(
                TurnDetectorErrorCode::InvalidSampleRate,
                "invalid_sample_rate",
                "EarlyTranscriber rate must be > 0",
            ));
        }
        let noise_db = config.noise_db;
        Ok(Self {
            config,
            noise_db,
            stats: EarlyStats::default(),
            turn_detector,
            stream_stt,
            heard: false,
            silent_samples: 0,
            snap_len: None,
            valid: false,
            in_flight: false,
            pending_text: None,
            rest: Vec::new(),
            asked_quiet_ms: BTreeSet::new(),
            stream_text: None,
            stream_valid: false,
            stream_reported_text: None,
            turn_finished_for_pause: false,
            take_wait_started_at: None,
        })
    }

    fn window_bytes(&self) -> usize {
        (((self.config.rate as usize) * (WINDOW_MS as usize) / 1000) * 2).max(2)
    }

    fn classify_window(&mut self, window: &[u8]) -> &'static str {
        let db = db_of_pcm16(window);
        if db > self.config.min_db.max(self.noise_db + self.config.margin_db) {
            return "voice";
        }
        let sound = db > self.config.after_min_db.max(self.noise_db + self.config.after_margin_db);
        if !self.heard || !sound {
            self.noise_db = 0.95 * self.noise_db + 0.05 * db;
        }
        if sound { "sound" } else { "quiet" }
    }

    fn emit_stream_commit(&mut self) -> Option<String> {
        if !(self.stream_valid && self.stream_text.is_some()) {
            return None;
        }
        let text = self.stream_text.clone()?;
        if self.stream_reported_text.as_deref() != Some(text.as_str()) {
            self.stream_reported_text = Some(text.clone());
            self.stats.early_commits += 1;
        }
        Some(text)
    }

    /// Feed a new PCM16 `chunk` alongside `full_audio` (recording accumulated so far).
    pub fn feed(&mut self, chunk: &[u8], full_audio: &[u8]) -> Result<EarlyTranscriptDirective> {
        let mut saw_stream_commit = false;

        if let Some(stream) = self.stream_stt.as_mut() {
            if !chunk.is_empty() {
                let updates = stream.feed_pcm16(chunk, Some(self.config.rate))?;
                for upd in updates {
                    if upd.committed {
                        if let Some(ct) = upd.committed_text {
                            self.stream_text = Some(ct);
                            self.stream_valid = true;
                            saw_stream_commit = true;
                        }
                    } else if !upd.text.trim().is_empty()
                        && self.stream_text.as_deref() != Some(upd.text.trim())
                    {
                        // Subsequent uncommitted hypothesis invalidates earlier commit in this chunk
                        self.stream_valid = false;
                        saw_stream_commit = false;
                    }
                }
            }
        }

        let mut data = std::mem::take(&mut self.rest);
        data.extend_from_slice(chunk);
        let step = self.window_bytes();
        let whole = data.len() - (data.len() % step);
        self.rest = data[whole..].to_vec();

        let mut discarded_now = false;
        for w in data[..whole].chunks_exact(step) {
            let level = self.classify_window(w);
            if level == "quiet" || (level == "sound" && !self.heard) {
                self.silent_samples += step / 2;
                continue;
            }
            if level == "voice" {
                self.heard = true;
            }
            self.silent_samples = 0;
            self.asked_quiet_ms.clear();
            self.turn_finished_for_pause = false;
            saw_stream_commit = false;
            if self.snap_len.is_some() && self.valid {
                self.valid = false;
                self.pending_text = None;
                self.stats.discarded += 1;
                discarded_now = true;
            }
            if self.stream_valid && self.stream_reported_text.is_some() {
                self.stream_valid = false;
                self.stats.discarded += 1;
                discarded_now = true;
            }
        }

        // P1 fix: NEVER return CommittedEarly if this chunk triggered a discard or invalidated stream_valid!
        if discarded_now {
            return Ok(EarlyTranscriptDirective::Discarded);
        }
        if saw_stream_commit && self.turn_finished_for_pause && self.stream_valid {
            if let Some(text) = self.emit_stream_commit() {
                return Ok(EarlyTranscriptDirective::CommittedEarly { text });
            }
        }

        if !self.heard || self.valid || self.in_flight {
            return Ok(EarlyTranscriptDirective::None);
        }

        let quiet_ms = (self.silent_samples as f64) * 1000.0 / (self.config.rate as f64);
        let mut triggered = false;

        if !self.turn_finished_for_pause {
            let rate = self.config.rate;
            if let Some(det) = self.turn_detector.as_mut() {
                let ask_points: Vec<u32> = det.ask_after_ms().to_vec();
                for point_ms in ask_points {
                    if quiet_ms >= (point_ms as f64) && !self.asked_quiet_ms.contains(&point_ms) {
                        self.asked_quiet_ms.insert(point_ms);
                        if det.finished_pcm16(full_audio, rate)? {
                            self.turn_finished_for_pause = true;
                            self.stats.turn_triggers += 1;
                            triggered = true;
                            break;
                        }
                    }
                }
            }
        }

        if !triggered
            && !self.config.require_turn_finished
            && (self.silent_samples as u64) * 1000
                >= (self.config.pause_ms as u64) * (self.config.rate as u64)
        {
            triggered = true;
        }

        if triggered {
            if let Some(text) = self.emit_stream_commit() {
                self.valid = true;
                self.snap_len = Some(full_audio.len());
                return Ok(EarlyTranscriptDirective::CommittedEarly { text });
            }
            self.snap_len = Some(full_audio.len());
            self.valid = true;
            self.in_flight = true;
            self.take_wait_started_at = Some(Instant::now());
            self.stats.started += 1;
            return Ok(EarlyTranscriptDirective::StartSpeculative {
                pcm_len: full_audio.len(),
            });
        }

        Ok(EarlyTranscriptDirective::None)
    }

    /// Deliver the completed text of an in-flight speculative STT call.
    /// Returns `Some(text)` only if the speculative run is still valid (speaker did not resume).
    pub fn complete_speculative(&mut self, text: String) -> Option<String> {
        self.in_flight = false;
        if !self.valid {
            return None;
        }
        self.pending_text = Some(text.clone());
        Some(text)
    }

    /// Notify that an in-flight speculative STT call failed.
    pub fn fail_speculative(&mut self) {
        self.in_flight = false;
        self.pending_text = None;
        self.valid = false;
    }

    /// Take the final valid early transcript when recording stops, or `None` if caller must run full STT.
    pub fn take(&mut self) -> Result<Option<String>> {
        let t0 = Instant::now();
        let valid = self.valid;
        let pending = self.pending_text.take();
        let stream_text = self.stream_text.take();
        let stream_valid = self.stream_valid;
        let heard = self.heard;
        self.take_wait_started_at = None;

        self.valid = false;
        self.in_flight = false;
        self.snap_len = None;
        self.stream_valid = false;
        self.stream_reported_text = None;
        self.asked_quiet_ms.clear();
        self.turn_finished_for_pause = false;

        if let Some(stream) = self.stream_stt.as_mut() {
            if heard {
                let final_upd = stream.finish()?;
                let chosen = if final_upd.committed && final_upd.committed_text.is_some() {
                    final_upd.committed_text
                } else if stream_valid {
                    stream_text
                } else {
                    None
                };
                if let Some(c) = chosen.filter(|s| !s.trim().is_empty()) {
                    self.stats.used += 1;
                    if self.stats.early_commits == 0 {
                        self.stats.early_commits += 1;
                    }
                    self.stats.wait_ms = t0.elapsed().as_secs_f64() * 1000.0;
                    return Ok(Some(c.trim().to_string()));
                }
            }
        }

        if !valid {
            return Ok(None);
        }
        match pending.filter(|s| !s.trim().is_empty()) {
            Some(t) => {
                self.stats.used += 1;
                self.stats.wait_ms = t0.elapsed().as_secs_f64() * 1000.0;
                Ok(Some(t))
            }
            None => Ok(None),
        }
    }

    /// Cancel any in-flight speculative run and reset stream state.
    pub fn cancel(&mut self) {
        self.valid = false;
        self.in_flight = false;
        self.snap_len = None;
        self.pending_text = None;
        self.stream_text = None;
        self.stream_valid = false;
        self.stream_reported_text = None;
        self.asked_quiet_ms.clear();
        self.turn_finished_for_pause = false;
        if let Some(stream) = self.stream_stt.as_mut() {
            stream.reset();
        }
    }
}
