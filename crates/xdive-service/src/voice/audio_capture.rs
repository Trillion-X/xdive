//! Binary MediaFrame codec + PCM16 audio capture + `liblive_audio_dsp.dylib` + Silero VAD (`ort`)
//! + barge-in detection for the native Rust `/v1/session` voice hot path.

use crate::state::ServiceState;
use crate::voice::own_voice_echo::TtsEchoTracker;
use crate::voice::own_voice_level::OwnVoiceLevel;
use crate::voice::clause_fsm::{DEFAULT_HANGOVER_MS, DEFAULT_SILENCE_FLOOR_MS};
use crate::voice::ring_buffer::{AudioRingBuffer, PRE_ROLL_300MS_SAMPLES};
use ort::session::Session;
use ort::value::Tensor;
use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

pub const SILERO_RATE: u32 = 16_000;
pub const SILERO_WINDOW: usize = 512;
pub const SILERO_CONTEXT: usize = 64;
pub const MEDIA_HEADER_SIZE: usize = 13;
/// The mode for every name without a row of its own.
const LIVE_DUPLEX: &str = "live_duplex";

/// How a mode listens: its row under `capture_modes` in `modality-routing-policy.json`.
#[derive(Debug, Clone, Copy, serde::Deserialize)]
struct CaptureMode {
    vad_auto_endpoint: bool,
    early_pause_speculation: bool,
    max_utterance_s: f64,
    thinks_ahead_after_ms: Option<u64>,
    /// How long before the thought is over whoever answers begins to think, if that is later.
    #[serde(default)]
    thinks_ahead_by_ms: u64,
    heard_after_ms: Option<u64>,
    asked_after_ms: Option<u64>,
    over_after_ms: Option<u64>,
    unsure_after_ms: Option<u64>,
    incomplete_hold_ms: Option<u64>,
    #[serde(default)]
    route_only_to_live_stream_capable: bool,
}

fn capture_modes(policy: &serde_json::Value) -> Option<HashMap<String, CaptureMode>> {
    let modes: HashMap<String, CaptureMode> = serde_json::from_value(policy.get("capture_modes")?.clone()).ok()?;
    modes.contains_key(LIVE_DUPLEX).then_some(modes)
}

fn shipped_capture_modes() -> HashMap<String, CaptureMode> {
    serde_json::from_str(include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/modality-routing-policy.json"))
        .ok()
        .and_then(|policy| capture_modes(&policy))
        .expect("the shipped table has a row for live_duplex")
}

/// Binary WebSocket frame kind matching `app/Sources/XdiveCore/MediaFrame.swift`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum MediaKind {
    Jpeg = 0x01,
    Pcm16 = 0x02,
    Voice = 0x03,
}

impl MediaKind {
    pub fn from_byte(b: u8) -> Option<Self> {
        match b {
            0x01 => Some(Self::Jpeg),
            0x02 => Some(Self::Pcm16),
            0x03 => Some(Self::Voice),
            _ => None,
        }
    }
}

/// Decoded binary media frame: `[1B kind][8B f64 BE ts][4B u32 BE seq][payload]`.
#[derive(Debug, Clone)]
pub struct MediaFrame {
    pub kind: MediaKind,
    pub ts: f64,
    pub seq: u32,
    pub payload: Vec<u8>,
}

impl MediaFrame {
    pub fn decode(data: &[u8]) -> Result<Self, &'static str> {
        if data.len() < MEDIA_HEADER_SIZE {
            return Err("media frame shorter than 13-byte header");
        }
        let kind = MediaKind::from_byte(data[0]).ok_or("unknown media frame kind")?;
        let ts = f64::from_be_bytes([
            data[1], data[2], data[3], data[4], data[5], data[6], data[7], data[8],
        ]);
        let seq = u32::from_be_bytes([data[9], data[10], data[11], data[12]]);
        Ok(Self {
            kind,
            ts,
            seq,
            payload: data[MEDIA_HEADER_SIZE..].to_vec(),
        })
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(MEDIA_HEADER_SIZE + self.payload.len());
        out.push(self.kind as u8);
        out.extend_from_slice(&self.ts.to_be_bytes());
        out.extend_from_slice(&self.seq.to_be_bytes());
        out.extend_from_slice(&self.payload);
        out
    }
}

/// Convert raw little-endian PCM16 bytes to `Vec<i16>`.
pub fn bytes_to_pcm16_le(bytes: &[u8]) -> Vec<i16> {
    let n = bytes.len() / 2;
    let mut out = Vec::with_capacity(n);
    for chunk in bytes[..n * 2].chunks_exact(2) {
        out.push(i16::from_le_bytes([chunk[0], chunk[1]]));
    }
    out
}

/// Convert `i16` PCM samples into normalized `f32` in `[-1.0, 1.0]`.
pub fn pcm16_to_f32(samples: &[i16]) -> Vec<f32> {
    samples.iter().map(|&s| (s as f32) / 32768.0).collect()
}

/// Linear RMS in `[0.0, 1.0]` for `i16` PCM samples.
pub fn rms_linear_i16(samples: &[i16]) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    let acc: f64 = samples
        .iter()
        .map(|&x| {
            let v = (x as f64) / 32768.0;
            v * v
        })
        .sum::<f64>()
        / (samples.len() as f64);
    acc.sqrt()
}

/// RMS level in dBFS for `i16` PCM samples (matching `vad.py::rms_dbfs`).
pub fn rms_dbfs_i16(samples: &[i16]) -> f64 {
    let lin = rms_linear_i16(samples);
    if lin <= 0.0 {
        return -120.0;
    }
    20.0 * lin.log10()
}

/// Shared ONNX Runtime handle for Silero VAD (CPU EP, `< 0.3 ms` per 32 ms window).
pub struct SileroVadModel {
    session: Mutex<Session>,
    pub model_path: String,
}

impl SileroVadModel {
    pub fn load(path: &Path) -> Result<Self, String> {
        let session = Session::builder()
            .map_err(|e| format!("silero builder: {e}"))?
            .with_intra_threads(1)
            .map_err(|e| format!("silero threads: {e}"))?
            .commit_from_file(path)
            .map_err(|e| format!("silero load {}: {e}", path.display()))?;
        Ok(Self {
            session: Mutex::new(session),
            model_path: path.display().to_string(),
        })
    }

    /// Run one 512-sample (32 ms @ 16 kHz) window with 64-sample context and `[2, 1, 128]` LSTM state.
    pub fn infer_window(
        &self,
        context_64: &[f32; SILERO_CONTEXT],
        window_512: &[f32; SILERO_WINDOW],
        state: &mut [f32; 256],
    ) -> Result<f32, String> {
        let mut input = Vec::with_capacity(SILERO_CONTEXT + SILERO_WINDOW);
        input.extend_from_slice(context_64);
        input.extend_from_slice(window_512);

        let input_tensor = Tensor::<f32>::from_array(([1usize, SILERO_CONTEXT + SILERO_WINDOW], input))
            .map_err(|e| format!("silero input tensor: {e}"))?;
        let state_tensor = Tensor::<f32>::from_array(([2usize, 1usize, 128usize], state.to_vec()))
            .map_err(|e| format!("silero state tensor: {e}"))?;
        let sr_tensor = Tensor::<i64>::from_array((Vec::<usize>::new(), vec![SILERO_RATE as i64]))
            .map_err(|e| format!("silero sr tensor: {e}"))?;

        let mut sess = self.session.lock().map_err(|_| "silero mutex poisoned".to_string())?;
        let outputs = sess
            .run(ort::inputs! {
                "input" => input_tensor,
                "state" => state_tensor,
                "sr" => sr_tensor,
            })
            .map_err(|e| format!("silero run: {e}"))?;

        let (_, prob_slice) = outputs["output"]
            .try_extract_tensor::<f32>()
            .map_err(|e| format!("silero output extract: {e}"))?;
        let prob = prob_slice.first().copied().unwrap_or(0.0);

        let (_, next_state) = outputs["stateN"]
            .try_extract_tensor::<f32>()
            .map_err(|e| format!("silero stateN extract: {e}"))?;
        if next_state.len() == state.len() {
            state.copy_from_slice(next_state);
        }
        Ok(prob)
    }
}

/// Per-session Silero VAD iterator matching `vad.py::SileroGate` (snakers4/silero-vad).
pub struct SileroSessionState {
    model: Arc<SileroVadModel>,
    threshold: f32,
    neg_threshold: f32,
    min_silence_samples: usize,
    lstm_state: [f32; 256],
    context: [f32; SILERO_CONTEXT],
    pending: Vec<f32>,
    triggered: bool,
    temp_end: usize,
    current: usize,
    last_prob: f32,
}

impl SileroSessionState {
    pub fn new(model: Arc<SileroVadModel>, threshold: f32) -> Self {
        Self {
            model,
            threshold,
            neg_threshold: (threshold - 0.15).max(0.01),
            min_silence_samples: (SILERO_RATE as usize) * 100 / 1000,
            lstm_state: [0.0; 256],
            context: [0.0; SILERO_CONTEXT],
            pending: Vec::with_capacity(SILERO_WINDOW * 2),
            triggered: false,
            temp_end: 0,
            current: 0,
            last_prob: 0.0,
        }
    }

    pub fn reset(&mut self) {
        self.lstm_state = [0.0; 256];
        self.context = [0.0; SILERO_CONTEXT];
        self.pending.clear();
        self.triggered = false;
        self.temp_end = 0;
        self.current = 0;
        self.last_prob = 0.0;
    }

    pub fn last_probability(&self) -> f32 {
        self.last_prob
    }

    pub fn update_16k(&mut self, samples_f32: &[f32]) -> bool {
        self.pending.extend_from_slice(samples_f32);
        while self.pending.len() >= SILERO_WINDOW {
            let mut win = [0.0_f32; SILERO_WINDOW];
            win.copy_from_slice(&self.pending[..SILERO_WINDOW]);
            self.pending.drain(..SILERO_WINDOW);
            if let Ok(p) = self.model.infer_window(&self.context, &win, &mut self.lstm_state) {
                self.last_prob = p;
                self.context
                    .copy_from_slice(&win[SILERO_WINDOW - SILERO_CONTEXT..]);
                self.current += SILERO_WINDOW;
                if p >= self.threshold && self.temp_end > 0 {
                    self.temp_end = 0;
                }
                if p >= self.threshold && !self.triggered {
                    self.triggered = true;
                }
                if p < self.neg_threshold && self.triggered {
                    if self.temp_end == 0 {
                        self.temp_end = self.current;
                    }
                    if self.current.saturating_sub(self.temp_end) >= self.min_silence_samples {
                        self.temp_end = 0;
                        self.triggered = false;
                    }
                }
            }
        }
        self.triggered
    }
}

#[derive(Debug, Clone)]
pub enum VadEvent {
    Start {
        t_s: f64,
        during_tts: bool,
    },
    BargeIn {
        t_s: f64,
        rms_db: f64,
        pcm_16k: Vec<i16>,
        full_duplex_aec: bool,
        ducking_ratio: Option<f64>,
        /// For how long in this burst it was clearly louder than xdive's own voice.
        louder_ms: u64,
        /// The sample at which the burst began. Whether it was somebody is known a moment later, and there may have been a breath since.
        from: u64,
    },
    End {
        pcm_16k: Vec<i16>,
        t_s: f64,
        duration_ms: u64,
        vad_end_ms: u64,
        /// How long nobody had said a word at its end, in samples.
        quiet: usize,
        captured_during_tts: bool,
        clip_rms: f64,
        /// The words, when the look at the pause it ended in has them already.
        words: Option<String>,
        /// They know already that this was heard.
        told: bool,
    },
    /// The first finished sentence of a thought that may still go on.
    Heard { words: String },
    /// Everything up to a pause, for whoever thinks ahead: at once where the thought seems over, else just in time for its end. Once for each pause.
    SoFar { words: String },
}

/// What a pause says about the thought before it, once the recognizer and the sentence model were asked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PauseVerdict {
    /// Over, and it was a question. Whoever asks waits for the answer.
    Asked,
    /// Both say it is over.
    Over,
    /// Only one of them says so.
    Unsure,
    /// Neither does: the person is thinking.
    GoesOn,
}

/// The answer about one pause. It counts for that pause only: once the person speaks again, it is worth nothing.
#[derive(Debug, Clone)]
pub struct PauseAnswer {
    pub pause: u64,
    pub verdict: PauseVerdict,
    /// What the sentence model said, so the later looks at the same pause need not ask it again. It may still be thinking.
    pub sentence_prob: Option<f32>,
    pub words: String,
    /// Whether the words are all of this thought until now, and not only its end.
    pub is_all: bool,
    /// Up to which sample they go.
    pub until: u64,
}

impl PauseAnswer {
    /// From now on this is what is known about its pause. Whoever thinks ahead may have found a wish in it meanwhile, and it stays one.
    pub fn counts(mut self, known: &Mutex<Option<PauseAnswer>>) {
        let Ok(mut known) = known.lock() else { return };
        if known.as_ref().is_some_and(|known| known.pause == self.pause && known.verdict == PauseVerdict::Asked) { self.verdict = PauseVerdict::Asked; }
        *known = Some(self);
    }
}

/// How much quiet ends a thought, in milliseconds, for each verdict, where the mode's row doesn't say it.
#[derive(Debug, Clone, Copy)]
pub struct QuietNeeded {
    pub over: u64,
    pub unsure: u64,
    pub goes_on: u64,
}

/// Mid-utterance pause tick emitted cleanly for the dual-clock `ClauseBoundaryFsm`
/// (`[200, 350, 500, 700] ms` quiet thresholds). Kept separate from `VadEvent` so callers
/// with exhaustive `match VadEvent` arms remain compile-clean until wired in `session_ws.rs`.
#[derive(Debug, Clone)]
pub struct EarlyPauseTick {
    /// Which pause this is, for its `PauseAnswer`.
    pub pause: u64,
    /// Whether something may be done with the words before the thought is over.
    pub speculation: bool,
    pub quiet_ms: u64,
    pub speech_ms: u64,
    /// The words of the finished sentences before `utterance_start`, which nobody has to listen to again.
    pub words_before: String,
    pub utterance_start: u64,
    pub current_sample: u64,
    pub captured_during_tts: bool,
    pub clip_rms: f64,
    pub after_db: f64,
    pub frozen_noise_db: f64,
}

/// Streaming PCM16 audio capture + zero-copy `AudioRingBuffer` + energy/Silero VAD + verified barge-in detector.
pub struct AudioCapturePipeline {
    input_rate: u32,
    margin_db: f64,
    min_db: f64,
    start_ms: u64,
    hangover_ms: u64,
    quiet_needed: QuietNeeded,
    /// The person's own setting: a thought never ends after less quiet than this.
    end_on_silence_ms: u64,
    modes: HashMap<String, CaptureMode>,
    capture_mode: String,
    /// The open thought from 300 ms before its first word, in every mode. Empty when none is open.
    thought_pcm: Vec<i16>,
    /// xdive has been talking since the open thought began, so its own sound may come before the person's.
    only_over_tts: bool,
    noise_db: f64,
    frozen_noise_db: f64,
    voiced_samples: usize,
    silent_samples: usize,
    barge_in_samples: usize,
    barge_in_dip_samples: usize,
    barge_in_louder_samples: usize,
    barge_in_last_check_samples: usize,
    barge_in_confirm_ms: u64,
    barge_in_start_sample: Option<u64>,
    barge_in_accepted_for_utterance: bool,
    /// Which of our answers it was that somebody talked over.
    talked_over: u64,
    last_end_was_barge_in: bool,
    tts_bleed_rms: f64,
    tts_bleed_samples: usize,
    own_voice: OwnVoiceLevel,
    /// A saved voice decides who talks over xdive. Without one, only somebody clearly louder than its own voice does.
    knows_a_voice: bool,
    utterance_overlapped_tts: bool,
    active: bool,
    barge_in_fired: bool,
    ring: AudioRingBuffer,
    early_pause_ticks_ms: Vec<u64>,
    emitted_ticks_mask: u64,
    pending_early_pause_ticks: Vec<EarlyPauseTick>,
    total_samples_16k: usize,
    silero: Option<SileroSessionState>,
    tts_playing: Arc<AtomicBool>,
    barge_in_cancel: Arc<AtomicBool>,
    tts_echo: Option<Arc<TtsEchoTracker>>,
    /// Counts up whenever a pause ends, so an answer about an earlier one is known as such.
    pause: u64,
    /// The count when the open thought began.
    first_pause: u64,
    pause_answer: Arc<Mutex<Option<PauseAnswer>>>,
    /// The open thought up to its last finished sentence that is behind the person already.
    settled: Option<PauseAnswer>,
    /// The pause in which the person was told that the open thought is heard.
    told: Option<u64>,
    /// The last pause whose words were given to whoever thinks ahead.
    so_far: Option<u64>,
    /// Somebody is looking at a pause, this one or the one before.
    is_looked_at: Arc<AtomicBool>,
}

impl AudioCapturePipeline {
    pub fn new(
        input_rate: u32,
        hangover_ms: u64,
        silero_model: Option<Arc<SileroVadModel>>,
        tts_playing: Arc<AtomicBool>,
        barge_in_cancel: Arc<AtomicBool>,
    ) -> Self {
        Self {
            input_rate: if input_rate == 0 { SILERO_RATE } else { input_rate },
            margin_db: 5.5,
            min_db: -62.0,
            start_ms: 90,
            hangover_ms: hangover_ms.clamp(160, 4500),
            quiet_needed: QuietNeeded { over: DEFAULT_SILENCE_FLOOR_MS, unsure: DEFAULT_HANGOVER_MS, goes_on: 1_600 },
            end_on_silence_ms: 0,
            modes: shipped_capture_modes(),
            capture_mode: LIVE_DUPLEX.to_string(),
            thought_pcm: Vec::new(),
            only_over_tts: false,
            noise_db: -60.0,
            frozen_noise_db: -60.0,
            voiced_samples: 0,
            silent_samples: 0,
            barge_in_samples: 0,
            barge_in_dip_samples: 0,
            barge_in_louder_samples: 0,
            barge_in_last_check_samples: 0,
            barge_in_confirm_ms: 180,
            barge_in_start_sample: None,
            barge_in_accepted_for_utterance: false,
            talked_over: 0,
            last_end_was_barge_in: false,
            tts_bleed_rms: 0.0,
            tts_bleed_samples: 0,
            own_voice: OwnVoiceLevel::default(),
            knows_a_voice: false,
            utterance_overlapped_tts: false,
            active: false,
            barge_in_fired: false,
            ring: AudioRingBuffer::new(),
            early_pause_ticks_ms: vec![200, 350, 500, 700],
            emitted_ticks_mask: 0,
            pending_early_pause_ticks: Vec::with_capacity(4),
            total_samples_16k: 0,
            silero: silero_model.map(|m| SileroSessionState::new(m, 0.5)),
            tts_playing,
            barge_in_cancel,
            tts_echo: None,
            pause: 0,
            first_pause: 0,
            pause_answer: Arc::default(),
            settled: None,
            told: None,
            so_far: None,
            is_looked_at: Arc::default(),
        }
    }

    pub fn set_quiet_needed(&mut self, quiet: QuietNeeded) {
        self.quiet_needed = quiet;
    }

    /// Where whoever was asked about a pause leaves the answer.
    pub fn pause_answer(&self) -> Arc<Mutex<Option<PauseAnswer>>> {
        Arc::clone(&self.pause_answer)
    }

    /// For whoever looks at pauses, one after the other.
    pub fn is_looked_at(&self) -> Arc<AtomicBool> {
        Arc::clone(&self.is_looked_at)
    }

    /// For whoever finds out that a finished sentence was a wish: this pause then ends the thought as early as one after a question.
    pub fn is_a_wish(&self) -> impl FnOnce() + Send + 'static {
        let (answer, pause) = (self.pause_answer(), self.pause);
        move || {
            if let Some(answer) = answer.lock().ok().as_deref_mut().and_then(Option::as_mut).filter(|answer| answer.pause == pause) {
                answer.verdict = PauseVerdict::Asked;
            }
        }
    }

    pub fn set_early_pause_ticks_ms(&mut self, ticks: Vec<u64>) {
        if !ticks.is_empty() {
            self.early_pause_ticks_ms = ticks;
        }
    }

    pub fn capture_mode(&self) -> &str {
        &self.capture_mode
    }

    pub fn is_turn_dictate(&self) -> bool {
        self.capture_mode == "turn_dictate"
    }

    /// Whether what is said is for AIs that listen all the time, so that a live connection may hear along.
    pub fn is_heard_live(&self) -> bool {
        self.rules().route_only_to_live_stream_capable
    }

    /// The table with a row for each mode. One without `live_duplex` changes nothing.
    pub fn set_modality_policy(&mut self, policy: &serde_json::Value) {
        if let Some(modes) = capture_modes(policy) {
            self.modes = modes;
            self.set_capture_mode(&self.capture_mode.clone());
        }
    }

    /// Try to switch to `mode`, returning `Err` if `mode` is not defined in the modality policy table.
    pub fn try_set_capture_mode(&mut self, mode: &str) -> Result<String, String> {
        let mode = mode.trim().to_ascii_lowercase();
        if !self.has_mode(&mode) {
            return Err(format!("unsupported capture mode: {mode}"));
        }
        self.capture_mode = mode.clone();
        if self.rules().vad_auto_endpoint && !self.active {
            self.thought_pcm.clear();
        }
        Ok(mode)
    }

    /// From now on the row of this mode counts. A thought that is open goes on whole.
    pub fn set_capture_mode(&mut self, mode: &str) {
        if self.try_set_capture_mode(mode).is_err() {
            self.capture_mode = LIVE_DUPLEX.to_string();
            if self.rules().vad_auto_endpoint && !self.active {
                self.thought_pcm.clear();
            }
        }
    }

    fn rules(&self) -> CaptureMode {
        self.modes[&self.capture_mode]
    }

    /// Discard any in-progress utterance without emitting `VadEvent::End`.
    pub fn cancel(&mut self) {
        self.close();
        self.thought_pcm.clear();
    }

    /// No thought is open any more.
    fn close(&mut self) {
        self.active = false;
        self.voiced_samples = 0;
        self.utterance_overlapped_tts = false;
        self.pending_early_pause_ticks.clear();
        self.told = None;
        self.pause_over();
    }

    /// The person speaks, or the thought is over: what is known about the pause before counts no longer.
    fn pause_over(&mut self) {
        self.pause += 1;
        self.silent_samples = 0;
        self.emitted_ticks_mask = 0;
    }

    /// From here on it is a new thought, and no answer about an earlier one counts.
    fn begin(&mut self) {
        self.active = true;
        self.pause_over();
        self.first_pause = self.pause;
        self.settled = None;
    }

    /// What a look has heard up to the end of a sentence stays as it is, so a long thought isn't listened to from its first word again and
    /// again. Where it heard nothing, there may have been a short word.
    fn settle(&mut self) {
        let behind = self.first_pause..self.pause;
        let is_settled = |answer: &PauseAnswer| behind.contains(&answer.pause) && answer.is_all && !answer.words.is_empty() && matches!(answer.verdict, PauseVerdict::Asked | PauseVerdict::Over);
        if let Some(answer) = self.pause_answer.lock().ok().and_then(|answer| answer.clone()).filter(is_settled) {
            self.settled = Some(answer);
        }
    }

    /// What is known about the current pause.
    fn answer(&self) -> Option<PauseAnswer> {
        self.pause_answer.lock().ok()?.clone().filter(|answer| answer.pause == self.pause)
    }

    /// How much quiet the current pause needs to end the thought.
    fn quiet_needed_ms(&self, verdict: Option<PauseVerdict>) -> u64 {
        let rules = self.rules();
        let needed = match verdict {
            Some(PauseVerdict::Asked) => rules.asked_after_ms.or(rules.over_after_ms).unwrap_or(self.quiet_needed.over),
            Some(PauseVerdict::Over) => rules.over_after_ms.unwrap_or(self.quiet_needed.over),
            Some(PauseVerdict::Unsure) => rules.unsure_after_ms.unwrap_or(self.quiet_needed.unsure),
            Some(PauseVerdict::GoesOn) => rules.incomplete_hold_ms.unwrap_or(self.quiet_needed.goes_on),
            // Somebody still writes down what was said before this pause. Whoever asked again now would wait for the same words twice.
            None if self.emitted_ticks_mask != 0 && self.is_looked_at.load(Ordering::Acquire) => rules.incomplete_hold_ms.unwrap_or(self.hangover_ms),
            None => rules.unsure_after_ms.unwrap_or(self.hangover_ms),
        };
        // A mode with numbers of its own has weighed them against each other. Only somebody who wants more quiet than its longer one gets more.
        if self.end_on_silence_ms > rules.unsure_after_ms.unwrap_or(0) { needed.max(self.end_on_silence_ms) } else { needed }
    }

    /// Whether a person has begun a thought that isn't over, to an AI that waits for its end.
    pub fn a_person_talks(&self) -> bool {
        self.active && !self.only_over_tts && !self.is_heard_live()
    }

    /// Whether the person has stopped for a moment, longer than between two sounds of a word.
    pub fn is_in_a_pause(&self) -> bool {
        self.silent_samples >= 120 * SILERO_RATE as usize / 1000
    }

    /// How long nobody has said a word.
    pub fn quiet_samples(&self) -> usize {
        self.silent_samples
    }

    /// What was said in the open thought from one sample to another.
    pub fn said_between(&self, from: u64, until: u64) -> Vec<i16> {
        let start = self.ring.write_cursor().saturating_sub(self.thought_pcm.len() as u64);
        let [from, until] = [from, until].map(|at| (at.saturating_sub(start) as usize).min(self.thought_pcm.len()));
        self.thought_pcm[from..until].to_vec()
    }

    /// What was said in the open thought from its sample `from` on.
    pub fn said_from(&self, from: usize) -> Vec<i16> {
        self.thought_pcm[from.min(self.thought_pcm.len())..].to_vec()
    }

    /// Whether it is known that somebody talks over what xdive says now, or said last.
    pub fn somebody_talks_over_us(&self) -> bool {
        self.barge_in_accepted_for_utterance && self.talked_over == self.which_answer()
    }

    fn which_answer(&self) -> u64 {
        self.tts_echo.as_ref().map_or(0, |echo| echo.began())
    }

    /// Where in the open thought a sample of the microphone is.
    pub fn place_of(&self, sample: u64) -> usize {
        sample.saturating_sub(self.ring.write_cursor().saturating_sub(self.thought_pcm.len() as u64)) as usize
    }

    /// Whether the table has a row for this mode.
    pub fn has_mode(&self, mode: &str) -> bool {
        self.modes.contains_key(&mode.trim().to_ascii_lowercase())
    }

    /// Non-destructive snapshot of the currently buffered utterance PCM (for `dictation.preview`).
    pub fn snapshot_utterance_pcm(&self) -> Vec<i16> {
        self.thought_pcm.clone()
    }

    pub fn ring_buffer(&self) -> &AudioRingBuffer {
        &self.ring
    }

    pub fn drain_early_pause_ticks(&mut self) -> Vec<EarlyPauseTick> {
        std::mem::take(&mut self.pending_early_pause_ticks)
    }

    /// Feed 16 kHz mono samples and return both `VadEvent`s and any newly fired `EarlyPauseTick`s.
    pub fn feed_16k_samples_with_ticks(
        &mut self,
        samples_16k: &[i16],
    ) -> (Vec<VadEvent>, Vec<EarlyPauseTick>) {
        let events = self.feed_16k_samples(samples_16k);
        let ticks = self.drain_early_pause_ticks();
        (events, ticks)
    }

    pub fn set_tts_echo(&mut self, tts_echo: Arc<TtsEchoTracker>) {
        self.tts_echo = Some(tts_echo);
    }

    pub fn set_end_on_silence_ms(&mut self, ms: u64) {
        self.end_on_silence_ms = ms.clamp(160, 4500);
        self.hangover_ms = self.end_on_silence_ms;
    }

    pub fn set_input_rate(&mut self, rate: u32) {
        if rate > 0 {
            self.input_rate = rate;
        }
    }

    pub fn is_active(&self) -> bool {
        self.active
    }

    pub fn buffered_samples(&self) -> usize {
        self.thought_pcm.len()
    }

    pub fn last_silero_prob(&self) -> Option<f32> {
        self.silero.as_ref().map(|s| s.last_probability())
    }

    pub fn reset(&mut self) {
        self.close();
        if self.rules().vad_auto_endpoint {
            self.thought_pcm.clear();
        }
        self.barge_in_samples = 0;
        self.barge_in_louder_samples = 0;
        self.barge_in_dip_samples = 0;
        self.barge_in_last_check_samples = 0;
        self.barge_in_fired = false;
        self.barge_in_start_sample = None;
        self.barge_in_accepted_for_utterance = false;
        self.last_end_was_barge_in = false;
        self.tts_bleed_rms = 0.0;
        self.tts_bleed_samples = 0;
        self.own_voice = OwnVoiceLevel::default(); // the microphone was off: it may hear other speakers now
        self.ring.reset();
        self.frozen_noise_db = self.noise_db;
        if let Some(ref mut s) = self.silero {
            s.reset();
        }
    }

    /// On a new Mac what tells speech from other sounds comes when somebody has the microphone open already.
    pub fn tells_speech_by(&mut self, model: Option<Arc<SileroVadModel>>) {
        if self.silero.is_none() {
            self.silero = model.map(|m| SileroSessionState::new(m, 0.5));
        }
    }

    /// Called by `session_ws` once owner verification confirms a `VadEvent::BargeIn`.
    /// Locks out further duplicate barge-in checks for this burst. If xdive was talking before the person was, the thought begins
    /// with the person's first word, which came at the sample `from`, without the echo before it. What they said before xdive began stays.
    pub fn accept_barge_in(&mut self, from: u64) {
        self.barge_in_fired = true;
        self.barge_in_accepted_for_utterance = true;
        self.talked_over = self.which_answer();
        if self.only_over_tts || !self.active {
            self.thought_pcm = self.ring.copy_range_vec(from, self.ring.write_cursor());
            self.begin();
            self.only_over_tts = false;
        }
        self.active = true;
        self.pause_over();
    }

    /// True if the most recently emitted `VadEvent::End` originated from an owner-verified barge-in.
    pub fn last_end_was_barge_in(&self) -> bool {
        self.last_end_was_barge_in
    }

    /// Feed raw PCM16-LE bytes (from binary `MediaFrame(Pcm16)`).
    /// Resamples to 16 kHz via `liblive_audio_dsp.dylib` if `input_rate != 16000`.
    pub fn feed_pcm16_bytes(&mut self, state: &ServiceState, raw_le: &[u8]) -> Vec<VadEvent> {
        if raw_le.len() < 2 {
            return Vec::new();
        }
        self.knows_a_voice = state.voice_runtime().speaker_gate().knows_a_voice();
        let samples_in = bytes_to_pcm16_le(raw_le);
        let samples_16k = if self.input_rate != SILERO_RATE {
            state.resample_pcm16(&samples_in, self.input_rate, SILERO_RATE)
        } else {
            samples_in
        };
        // What they said while the connection wasn't there yet comes in one piece. It is listened to like the rest, a moment at a time.
        samples_16k.chunks(SILERO_RATE as usize / 10).flat_map(|moment| self.feed_16k_samples(moment)).collect()
    }

    /// Feed 16 kHz mono `i16` samples directly through zero-copy `AudioRingBuffer` + energy/Silero VAD + barge-in.
    pub fn feed_16k_samples(&mut self, samples_16k: &[i16]) -> Vec<VadEvent> {
        if samples_16k.is_empty() {
            return Vec::new();
        }
        let n = samples_16k.len();
        let write_pos = self.ring.push(samples_16k);
        self.total_samples_16k += n;
        let t_s = (self.total_samples_16k as f64) / (SILERO_RATE as f64);

        let rms = rms_linear_i16(samples_16k);
        let db = if rms > 0.0 { 20.0 * rms.log10() } else { -120.0 };
        let energy_voiced = db > self.min_db.max(self.noise_db + self.margin_db);
        let silero_voiced = if let Some(ref mut silero) = self.silero {
            let f32_chunk = pcm16_to_f32(samples_16k);
            silero.update_16k(&f32_chunk)
        } else {
            true
        };
        let voiced = energy_voiced && silero_voiced;

        let tts_active = self.tts_playing.load(Ordering::Acquire)
            || self
                .tts_echo
                .as_ref()
                .map(|e| e.is_playing_or_grace())
                .unwrap_or(false);
        // A live voice may answer before the thought is over. In the quiet at its end that is no overlap.
        let overlaps = tts_active && (voiced || self.says_a_line());

        if !voiced && !self.active && !tts_active {
            self.noise_db = 0.95 * self.noise_db + 0.05 * db;
        }

        let mut events = Vec::new();

        // Verified barge-in detection while TTS is actively playing or within DATA grace window.
        if tts_active {
            // Somebody stopped the answer before. This is another one, and they may talk over it again.
            if self.barge_in_fired && self.talked_over != self.which_answer() {
                self.barge_in_fired = false;
                self.barge_in_samples = 0;
                self.barge_in_louder_samples = 0;
                self.barge_in_dip_samples = 0;
                self.barge_in_last_check_samples = 0;
                self.barge_in_start_sample = None;
            }
            let (
                full_duplex_aec,
                speaker_active_rms_min,
                barge_in_ratio_min,
                confirm_ms,
                extra_margin_db,
                dip_grace_ms,
                recheck_interval_ms,
            ) = if let Some(ref echo) = self.tts_echo {
                let th = &echo.policy().thresholds;
                let aec = echo.backend_supports_full_duplex_barge_in();
                (
                    aec,
                    th.speaker_active_rms_min,
                    th.speaker_ducking_ratio_barge_in_min,
                    if aec {
                        th.vqe_barge_in_confirm_ms
                    } else {
                        th.software_barge_in_confirm_ms
                    },
                    if aec {
                        th.vqe_barge_in_margin_db
                    } else {
                        th.software_barge_in_margin_db
                    },
                    // Only their own voice stops xdive then, so the pauses between their words may count in.
                    if self.knows_a_voice { th.barge_in_word_gap_ms } else { th.barge_in_dip_grace_ms },
                    th.barge_in_recheck_interval_ms,
                )
            } else {
                (false, 0.015, 1.35, self.barge_in_confirm_ms.max(320), 6.0, 64, 180)
            };

            let barge_in_energy =
                db > self.min_db.max(self.noise_db + self.margin_db + extra_margin_db);
            let clearly_louder = self.tts_echo.as_ref().is_none_or(|echo| {
                if let Some(rms) = echo.take_own_words() {
                    self.own_voice.had_own_words(rms);
                }
                self.own_voice.is_exceeded(rms, n, energy_voiced, &echo.policy().thresholds)
            });
            let ducking_ratio: Option<f64> = if full_duplex_aec {
                None
            } else {
                if self.tts_bleed_samples < 3200 || self.tts_bleed_rms <= 0.0 {
                    self.tts_bleed_rms = if self.tts_bleed_rms <= 0.0 {
                        rms.max(speaker_active_rms_min)
                    } else {
                        0.75 * self.tts_bleed_rms + 0.25 * rms.max(speaker_active_rms_min)
                    };
                    self.tts_bleed_samples += n;
                } else if rms < self.tts_bleed_rms * barge_in_ratio_min {
                    self.tts_bleed_rms =
                        0.92 * self.tts_bleed_rms + 0.08 * rms.max(speaker_active_rms_min);
                }
                let denom = self.tts_bleed_rms.max(speaker_active_rms_min);
                Some(rms / denom)
            };

            let barge_in_voiced = if full_duplex_aec {
                voiced && barge_in_energy && (self.knows_a_voice || clearly_louder)
            } else {
                voiced
                    && barge_in_energy
                    && self.tts_bleed_samples >= 2400
                    && ducking_ratio
                        .map(|r| r >= barge_in_ratio_min)
                        .unwrap_or(false)
            };

            // It is known by a second or two of it.
            let max_barge_pcm = if self.knows_a_voice { 2 * SILERO_RATE as u64 } else { SILERO_RATE as u64 };
            let dip_grace_samples = ((dip_grace_ms as usize) * (SILERO_RATE as usize)) / 1000;
            let confirm_samples = ((confirm_ms as usize) * (SILERO_RATE as usize)) / 1000;
            let recheck_samples =
                (((recheck_interval_ms.max(96)) as usize) * (SILERO_RATE as usize)) / 1000;

            if barge_in_voiced {
                self.barge_in_dip_samples = 0;
                self.barge_in_samples += n;
                if clearly_louder { self.barge_in_louder_samples += n; }
                let chunk_start = write_pos.saturating_sub(n as u64);
                // Loudness only notices a word once it is loud. Its soft beginning belongs to it.
                let before = if self.knows_a_voice { 0 } else { PRE_ROLL_300MS_SAMPLES as u64 };
                let start = *self.barge_in_start_sample.get_or_insert(chunk_start.saturating_sub(before));
                if write_pos.saturating_sub(start) > max_barge_pcm {
                    self.barge_in_start_sample = Some(write_pos.saturating_sub(max_barge_pcm));
                }
                let ready_first =
                    self.barge_in_last_check_samples == 0 && self.barge_in_samples >= confirm_samples;
                let ready_recheck = self.barge_in_last_check_samples > 0
                    && self
                        .barge_in_samples
                        .saturating_sub(self.barge_in_last_check_samples)
                        >= recheck_samples;
                if !self.barge_in_fired && (ready_first || ready_recheck) {
                    self.barge_in_last_check_samples = self.barge_in_samples;
                    let _ = &self.barge_in_cancel;
                    let b_start = self
                        .barge_in_start_sample
                        .unwrap_or(chunk_start)
                        .max(self.ring.oldest_available_sample());
                    let pcm_16k = self.ring.copy_range_vec(b_start, write_pos);
                    events.push(VadEvent::BargeIn {
                        t_s,
                        rms_db: db,
                        pcm_16k,
                        full_duplex_aec,
                        ducking_ratio,
                        louder_ms: self.barge_in_louder_samples as u64 * 1000 / SILERO_RATE as u64,
                        from: b_start,
                    });
                }
            } else if self.barge_in_samples > 0 && !self.barge_in_fired {
                self.barge_in_dip_samples += n;
                if self.barge_in_dip_samples <= dip_grace_samples {
                    if let Some(start) = self.barge_in_start_sample {
                        if write_pos.saturating_sub(start) > max_barge_pcm {
                            self.barge_in_start_sample =
                                Some(write_pos.saturating_sub(max_barge_pcm));
                        }
                    }
                } else {
                    self.barge_in_samples = 0;
                    self.barge_in_louder_samples = 0;
                    self.barge_in_dip_samples = 0;
                    self.barge_in_last_check_samples = 0;
                    self.barge_in_start_sample = None;
                }
            } else {
                self.barge_in_samples = 0;
                self.barge_in_louder_samples = 0;
                self.barge_in_dip_samples = 0;
                self.barge_in_last_check_samples = 0;
                self.barge_in_start_sample = None;
            }
        } else {
            self.barge_in_samples = 0;
            self.barge_in_louder_samples = 0;
            self.barge_in_dip_samples = 0;
            self.barge_in_last_check_samples = 0;
            self.barge_in_fired = false;
            self.barge_in_start_sample = None;
            self.tts_bleed_rms = 0.0;
            self.tts_bleed_samples = 0;
            if let Some(ref echo) = self.tts_echo {
                self.own_voice.reply_over(&echo.policy().thresholds);
            }
        }

        if !self.active {
            if voiced {
                self.voiced_samples += n;
            } else {
                self.voiced_samples = 0;
            }

            if (self.voiced_samples as u64) * 1000 >= self.start_ms * (SILERO_RATE as u64) {
                self.begin();
                self.utterance_overlapped_tts = tts_active;
                self.only_over_tts = tts_active;
                // Freeze noise floor at speech onset (Freefall `early.py` rule).
                self.frozen_noise_db = self.noise_db;
                let start = self.ring.rewind_preroll_300ms(write_pos);
                self.thought_pcm = self.ring.copy_range_vec(start, write_pos);
                events.push(VadEvent::Start {
                    t_s,
                    during_tts: tts_active,
                });
            }
            return events;
        }

        self.thought_pcm.extend_from_slice(samples_16k);
        self.utterance_overlapped_tts |= overlaps;
        self.only_over_tts &= tts_active;
        if voiced {
            self.pause_over();
        } else {
            self.silent_samples += n;
            if self.silent_samples == n {
                self.settle();
            }
        }

        let rules = self.rules();
        let silent_ms = (self.silent_samples as u64) * 1000 / (SILERO_RATE as u64);
        let answer = if voiced { None } else { self.answer() };
        let verdict = answer.as_ref().map(|answer| answer.verdict);
        let needed_ms = self.quiet_needed_ms(verdict);
        let quiet_is_enough = rules.vad_auto_endpoint && silent_ms >= needed_ms;
        if let Some(answer) = answer.filter(|answer| !quiet_is_enough && !answer.words.is_empty()) {
            let is_time = |after: Option<u64>| after.is_some_and(|after| silent_ms >= after);
            let ahead = rules.thinks_ahead_after_ms.map(|after| after.max(needed_ms.saturating_sub(rules.thinks_ahead_by_ms)));
            if self.so_far != Some(self.pause) && is_time(ahead) {
                self.so_far = Some(self.pause);
                events.push(VadEvent::SoFar { words: answer.words.clone() });
            }
            let is_through = matches!(answer.verdict, PauseVerdict::Over | PauseVerdict::Asked);
            if self.told.is_none() && is_through && is_time(rules.heard_after_ms) {
                self.told = Some(self.pause);
                events.push(VadEvent::Heard { words: answer.words });
            }
        }

        // Emit each EarlyPauseTick threshold once per pause window, in a mode that asks what a pause means.
        if (rules.vad_auto_endpoint || rules.early_pause_speculation) && !voiced && !quiet_is_enough {
            let utterance_start = write_pos.saturating_sub(self.thought_pcm.len() as u64);
            let speech_samples = self.thought_pcm.len().saturating_sub(self.silent_samples) as u64;
            let speech_ms = speech_samples * 1000 / (SILERO_RATE as u64);
            // Whoever still looks at the pause before gets this one right after that, and only as it is then.
            let due = self.early_pause_ticks_ms.iter().take(64).filter(|&&tick_ms| silent_ms >= tick_ms).count();
            let ticks = u64::MAX.checked_shr(64 - due as u32).unwrap_or(0);
            if ticks & !self.emitted_ticks_mask != 0 && !self.is_looked_at.load(Ordering::Acquire) {
                self.emitted_ticks_mask |= ticks;
                let clip_rms = self.ring.range_rms_linear(utterance_start, write_pos);
                let settled = self.settled.as_ref().filter(|_| !rules.early_pause_speculation);
                self.pending_early_pause_ticks.push(EarlyPauseTick {
                    pause: self.pause,
                    speculation: rules.early_pause_speculation,
                    quiet_ms: silent_ms,
                    speech_ms,
                    words_before: settled.map_or_else(String::new, |known| known.words.clone()),
                    utterance_start: settled.map_or(utterance_start, |known| known.until),
                    current_sample: write_pos,
                    captured_during_tts: self.utterance_overlapped_tts || overlaps,
                    clip_rms,
                    after_db: db,
                    frozen_noise_db: self.frozen_noise_db,
                });
            }
        }

        if quiet_is_enough || self.thought_pcm.len() as f64 >= rules.max_utterance_s * SILERO_RATE as f64 {
            let pcm = std::mem::take(&mut self.thought_pcm);
            events.push(self.end(pcm, silent_ms));
        }

        events
    }

    /// The open utterance is over, and `pcm_16k` is what was said.
    fn end(&mut self, pcm_16k: Vec<i16>, vad_end_ms: u64) -> VadEvent {
        let clip_rms = rms_linear_i16(&pcm_16k);
        let captured_during_tts = self.utterance_overlapped_tts || self.says_a_line();
        self.last_end_was_barge_in = self.barge_in_accepted_for_utterance;
        if !captured_during_tts || self.last_end_was_barge_in {
            self.own_voice.person_said(clip_rms);
        }
        self.barge_in_accepted_for_utterance = false;
        self.barge_in_fired = false; // what xdive says next, even right away, can be stopped again
        // Where nothing was heard at first, the whole of it is listened to once more.
        let words = self.answer().filter(|answer| answer.is_all && !answer.words.is_empty()).map(|answer| answer.words);
        let (told, quiet) = (self.told == Some(self.pause), self.silent_samples);
        self.close();
        VadEvent::End {
            t_s: (self.total_samples_16k as f64) / (SILERO_RATE as f64),
            duration_ms: ((pcm_16k.len() as u64) * 1000) / (SILERO_RATE as u64),
            pcm_16k,
            vad_end_ms,
            quiet,
            captured_during_tts,
            clip_rms,
            words,
            told,
        }
    }

    /// Force-flush the currently open utterance (e.g. on client `input.audio.end` push-to-talk release).
    pub fn flush(&mut self) -> Option<VadEvent> {
        let pcm = if self.thought_pcm.is_empty() && self.voiced_samples > 0 {
            let write_pos = self.ring.write_cursor();
            self.ring.copy_range_vec(write_pos.saturating_sub(PRE_ROLL_300MS_SAMPLES as u64), write_pos)
        } else {
            std::mem::take(&mut self.thought_pcm)
        };
        if pcm.is_empty() {
            return None;
        }
        Some(self.end(pcm, 0))
    }

    /// Whether a line is read out. A live voice doesn't count here.
    fn says_a_line(&self) -> bool {
        self.tts_playing.load(Ordering::Acquire) || self.tts_echo.as_ref().is_some_and(|echo| echo.says_a_line_or_grace())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_frame_roundtrip_matches_swift_wire_format() {
        let frame = MediaFrame {
            kind: MediaKind::Pcm16,
            ts: 1234.5,
            seq: 42,
            payload: vec![1, 2, 3, 4],
        };
        let encoded = frame.encode();
        assert_eq!(encoded.len(), 13 + 4);
        assert_eq!(encoded[0], 0x02);
        let decoded = MediaFrame::decode(&encoded).unwrap();
        assert_eq!(decoded.kind, MediaKind::Pcm16);
        assert!((decoded.ts - 1234.5).abs() < 1e-9);
        assert_eq!(decoded.seq, 42);
        assert_eq!(decoded.payload, vec![1, 2, 3, 4]);
    }

    #[test]
    fn energy_vad_suppresses_bleed_without_aec_and_requires_320ms_with_vpio_aec() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .to_path_buf();
        let echo = Arc::new(TtsEchoTracker::from_roots(&[root]));
        echo.set_vqe_backend("software-ducking-only");
        echo.mark_tts_started("Checking on your teammates right now.", 4_000);

        let tts_playing = Arc::new(AtomicBool::new(false));
        let cancel = Arc::new(AtomicBool::new(false));
        let mut cap = AudioCapturePipeline::new(
            16_000,
            280,
            None,
            Arc::clone(&tts_playing),
            Arc::clone(&cancel),
        );
        cap.set_tts_echo(Arc::clone(&echo));

        // Steady speaker bleed (~400ms at constant amplitude) in software-ducking-only mode
        // must NOT fire BargeIn or set cancel, and must tag Start(during_tts=true) + End(captured_during_tts=true)!
        let bleed: Vec<i16> = (0..6400)
            .map(|i| {
                ((2.0 * std::f64::consts::PI * 440.0 * (i as f64) / 16000.0).sin() * 4000.0) as i16
            })
            .collect();
        let mut saw_start_during_tts = false;
        let mut saw_barge_bleed = false;
        for chunk in bleed.chunks(512) {
            for ev in cap.feed_16k_samples(chunk) {
                match ev {
                    VadEvent::Start { during_tts, .. } => saw_start_during_tts = during_tts,
                    VadEvent::BargeIn { .. } => saw_barge_bleed = true,
                    _ => {}
                }
            }
        }
        assert!(saw_start_during_tts, "expected Start tagged with during_tts=true");
        assert!(!saw_barge_bleed, "speaker bleed under software-ducking-only must NOT fire BargeIn");
        assert!(!cancel.load(Ordering::Acquire), "cancel flag must stay false on bleed");

        // Silence closes the clip and tags captured_during_tts=true
        let silence = vec![0_i16; 5120];
        let mut ended_tts_flag = None;
        for chunk in silence.chunks(512) {
            for ev in cap.feed_16k_samples(chunk) {
                if let VadEvent::End {
                    captured_during_tts, ..
                } = ev
                {
                    ended_tts_flag = Some(captured_during_tts);
                }
            }
        }
        assert_eq!(ended_tts_flag, Some(true));

        // Now switch to hardware VPIO AEC (`voice-processing-io`): 150 ms short burst must NOT barge in,
        // while >= 320 ms sustained loud speech emits BargeIn with >= 4800 PCM samples for WeSpeaker check!
        echo.set_vqe_backend("voice-processing-io");
        cap.reset();
        let loud: Vec<i16> = (0..6400)
            .map(|i| {
                ((2.0 * std::f64::consts::PI * 440.0 * (i as f64) / 16000.0).sin() * 14000.0) as i16
            })
            .collect();
        let mut barge_pcm_len = 0usize;
        let mut barge_aec = false;
        for chunk in loud.chunks(512) {
            for ev in cap.feed_16k_samples(chunk) {
                if let VadEvent::BargeIn {
                    pcm_16k,
                    full_duplex_aec,
                    ..
                } = ev
                {
                    barge_pcm_len = pcm_16k.len();
                    barge_aec = full_duplex_aec;
                }
            }
        }
        assert!(barge_aec, "expected full_duplex_aec=true for voice-processing-io");
        assert!(
            barge_pcm_len >= 4800,
            "expected >= 300ms PCM attached to BargeIn for WeSpeaker verification, got {barge_pcm_len}"
        );
    }

    #[test]
    fn without_a_saved_voice_only_somebody_clearly_louder_than_its_own_voice_stops_it() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let echo = Arc::new(TtsEchoTracker::from_roots(&[root]));
        echo.set_vqe_backend("voice-processing-io");
        echo.mark_tts_started("A long answer.", 60_000);
        let mut cap = AudioCapturePipeline::new(16_000, 800, None, Arc::new(AtomicBool::new(true)), Arc::default());
        cap.set_tts_echo(echo);
        // Loud and soft syllables in turn, 160 ms each, in the pieces the app sends.
        let voice = |loudest: f64, seconds: usize| -> Vec<i16> {
            (0..seconds * 16_000)
                .map(|i| (i as f64 * 0.0864).sin() * if i / 2_560 % 2 == 0 { loudest } else { loudest / 2.0 })
                .map(|s| s as i16)
                .collect()
        };
        let mut stops = |sound: &[i16]| {
            sound.chunks(640).position(|piece| cap.feed_16k_samples(piece).iter().any(|e| matches!(e, VadEvent::BargeIn { .. })))
        };
        assert_eq!(stops(&voice(300.0, 8)), None, "its own voice stopped it");
        let pieces = stops(&voice(4_000.0, 1)).expect("a person didn't stop it") + 1;
        assert!(pieces * 40 <= 240, "it took {} ms", pieces * 40);
        cap.accept_barge_in(cap.barge_in_start_sample.unwrap());
        assert_eq!(cap.buffered_samples(), pieces * 640 + PRE_ROLL_300MS_SAMPLES, "the soft beginning of their word is lost");
    }

    /// Whose voice it is comes a moment later, and "Stop" may be followed by a breath.
    #[test]
    fn the_first_word_is_there_when_the_answer_comes_after_a_breath() {
        let echo = Arc::new(TtsEchoTracker::from_roots(&[Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")]));
        echo.set_vqe_backend("voice-processing-io");
        echo.mark_tts_started("A long answer.", 60_000);
        let mut cap = AudioCapturePipeline::new(16_000, 800, None, Arc::new(AtomicBool::new(true)), Arc::default());
        cap.set_tts_echo(echo);
        let stop: Vec<i16> = (0..4_800).map(|i| ((i as f64 * 0.0864).sin() * 4_000.0) as i16).collect();
        let began = |cap: &mut AudioCapturePipeline| {
            stop.chunks(640).flat_map(|piece| cap.feed_16k_samples(piece)).find_map(|e| match e { VadEvent::BargeIn { from, .. } => Some(from), _ => None })
        };
        cap.feed_16k_samples(&vec![0; 8_000]);
        let from = began(&mut cap).expect("nobody was asked about");
        cap.feed_16k_samples(&vec![0; 3_200]);
        began(&mut cap); // the next burst is asked about while the first answer is on its way
        cap.accept_barge_in(from);
        let said = cap.said_from(0);
        assert_eq!(said.len() as u64, cap.ring_buffer().write_cursor() - from);
        assert!(said.iter().filter(|s| **s != 0).count() >= 6_000, "the first word is lost");
    }

    /// The next answer, or the line of another AI, can begin before xdive was silent even once.
    #[test]
    fn what_it_says_right_after_you_stopped_it_can_be_stopped_too() {
        let echo = Arc::new(TtsEchoTracker::from_roots(&[Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")]));
        echo.set_vqe_backend("voice-processing-io");
        echo.mark_tts_started("One long answer right after the other.", 60_000);
        let mut cap = AudioCapturePipeline::new(16_000, 800, None, Arc::new(AtomicBool::new(true)), Arc::default());
        cap.set_tts_echo(echo);
        let person: Vec<i16> = (0..16_000).map(|i| ((i as f64 * 0.0864).sin() * 4_000.0) as i16).collect();
        for time in ["the first", "the second"] {
            let mut stops = 0;
            for piece in person.chunks(640) {
                if cap.feed_16k_samples(piece).iter().any(|e| matches!(e, VadEvent::BargeIn { .. })) {
                    stops += 1;
                    cap.accept_barge_in(cap.barge_in_start_sample.unwrap());
                }
            }
            assert_eq!(stops, 1, "{time} time");
            let ends = vec![0_i16; 16_000].chunks(640).flat_map(|piece| cap.feed_16k_samples(piece)).filter(|e| matches!(e, VadEvent::End { .. })).count();
            assert_eq!(ends, 1, "their sentence is over, {time} time");
        }
    }

    #[test]
    fn normal_speaking_volume_owner_barge_in_interrupts_under_250ms_and_cleans_transcript_buffer() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .to_path_buf();
        let echo = Arc::new(TtsEchoTracker::from_roots(&[root]));
        echo.set_vqe_backend("voice-processing-io");
        echo.mark_tts_started("Here is a three sentence paragraph explaining the architecture in full detail.", 6_000);

        let tts_playing = Arc::new(AtomicBool::new(true));
        let cancel = Arc::new(AtomicBool::new(false));
        let mut cap = AudioCapturePipeline::new(
            16_000,
            280,
            None,
            Arc::clone(&tts_playing),
            Arc::clone(&cancel),
        );
        cap.set_tts_echo(Arc::clone(&echo));

        cap.knows_a_voice = true;
        // Calibrate realistic room noise floor (~-44 dBFS) before speech starts:
        cap.noise_db = -44.0;

        // First inject 160 ms of low-level residual bleed (-37 dBFS, < +7.5 dB gate) that started buf_16k
        // to simulate pre-barge-in bleed; must NOT trigger BargeIn.
        let faint_bleed: Vec<i16> = (0..2560)
            .map(|i| ((2.0 * std::f64::consts::PI * 300.0 * (i as f64) / 16000.0).sin() * 600.0) as i16)
            .collect();
        for chunk in faint_bleed.chunks(512) {
            for ev in cap.feed_16k_samples(chunk) {
                assert!(!matches!(ev, VadEvent::BargeIn { .. }), "faint residual bleed must not trigger BargeIn");
            }
        }

        // Now owner speaks at normal conversational volume (~ -34 dBFS, only +10 dB above -44 dBFS noise floor —
        // well below the old +11.5 dB yelling threshold!) with a 32 ms consonant dip in the middle.
        let normal_voice_chunk: Vec<i16> = (0..512)
            .map(|i| ((2.0 * std::f64::consts::PI * 220.0 * (i as f64) / 16000.0).sin() * 900.0) as i16)
            .collect();
        let dip_chunk = vec![0_i16; 512]; // 32 ms consonant gap

        let mut first_barge_ms: Option<u64> = None;
        let mut elapsed_ms = 0u64;
        for step in 0..8 {
            let chunk = if step == 3 { &dip_chunk } else { &normal_voice_chunk };
            elapsed_ms += 32;
            for ev in cap.feed_16k_samples(chunk) {
                if let VadEvent::BargeIn { pcm_16k, full_duplex_aec, .. } = ev {
                    assert!(full_duplex_aec);
                    assert!(pcm_16k.len() >= 2880, "expected >= 180ms PCM for WeSpeaker, got {}", pcm_16k.len());
                    if first_barge_ms.is_none() {
                        first_barge_ms = Some(elapsed_ms);
                    }
                    // Simulate owner verification passing:
                    cap.accept_barge_in(cap.barge_in_start_sample.unwrap());
                    tts_playing.store(false, Ordering::Release);
                    echo.mark_tts_stopped();
                }
            }
            if first_barge_ms.is_some() {
                break;
            }
        }

        let latency = first_barge_ms.expect("normal speaking volume under VPIO AEC must trigger BargeIn");
        assert!(
            latency <= 250,
            "expected normal-volume owner barge-in in <= 250 ms, took {latency} ms"
        );
        // After accept_barge_in(), buf holds ONLY the clean owner speech (pre-barge-in bleed trimmed!).
        assert!(cap.buffered_samples() >= 2880 && cap.buffered_samples() <= 4096);
    }

    #[test]
    fn early_pause_ticks_emit_at_200_350_500_700ms_and_freeze_noise_floor() {
        let tts_playing = Arc::new(AtomicBool::new(false));
        let cancel = Arc::new(AtomicBool::new(false));
        let mut cap = AudioCapturePipeline::new(16_000, 950, None, tts_playing, cancel);

        // Calibrate room noise floor (~-55 dBFS).
        cap.noise_db = -55.0;

        // 320 ms of clear speech starts utterance and freezes noise floor.
        let speech: Vec<i16> = (0..5120)
            .map(|i| ((2.0 * std::f64::consts::PI * 220.0 * (i as f64) / 16000.0).sin() * 5000.0) as i16)
            .collect();
        let mut saw_start = false;
        for chunk in speech.chunks(512) {
            for ev in cap.feed_16k_samples(chunk) {
                if matches!(ev, VadEvent::Start { .. }) {
                    saw_start = true;
                }
            }
        }
        assert!(saw_start);

        // Stream 800 ms of quiet (25 × 32 ms chunks) and collect EarlyPauseTicks.
        let quiet = vec![0_i16; 512];
        let mut seen_ticks = Vec::new();
        for _ in 0..25 {
            let (_evs, ticks) = cap.feed_16k_samples_with_ticks(&quiet);
            seen_ticks.extend(ticks);
        }
        assert_eq!(seen_ticks.len(), 4, "expected 4 ticks at [200, 350, 500, 700] ms, got {seen_ticks:?}");
        assert!(seen_ticks[0].quiet_ms >= 200 && seen_ticks[0].quiet_ms < 250);
        assert!(seen_ticks[1].quiet_ms >= 350 && seen_ticks[1].quiet_ms < 400);
        assert!(seen_ticks[2].quiet_ms >= 500 && seen_ticks[2].quiet_ms < 550);
        assert!(seen_ticks[3].quiet_ms >= 700 && seen_ticks[3].quiet_ms < 750);
        assert!(seen_ticks.iter().all(|t| (t.frozen_noise_db - (-55.0)).abs() < 1e-6));
        assert!(seen_ticks.iter().all(|t| t.after_db < -80.0));
        assert!(seen_ticks.iter().all(|t| t.speech_ms >= 180));
    }

    #[test]
    fn turn_dictate_holds_across_3s_silence_flushes_once_and_cancel_discards() {
        let tts_playing = Arc::new(AtomicBool::new(false));
        let cancel = Arc::new(AtomicBool::new(false));
        let mut cap = AudioCapturePipeline::new(16_000, 950, None, tts_playing, cancel);
        cap.noise_db = -55.0;
        cap.set_capture_mode("turn_dictate");
        assert!(cap.is_turn_dictate());

        // 320 ms speech starts utterance
        let speech: Vec<i16> = (0..5120)
            .map(|i| ((2.0 * std::f64::consts::PI * 220.0 * (i as f64) / 16000.0).sin() * 5000.0) as i16)
            .collect();
        for chunk in speech.chunks(512) {
            let (evs, ticks) = cap.feed_16k_samples_with_ticks(chunk);
            assert!(ticks.is_empty(), "turn_dictate must emit 0 EarlyPauseTicks");
            assert!(!evs.iter().any(|e| matches!(e, VadEvent::End { .. })));
        }

        // Feed 3 full seconds of silence (94 x 32ms chunks) -> MUST NOT auto-endpoint!
        let quiet = vec![0_i16; 512];
        for _ in 0..94 {
            let (evs, ticks) = cap.feed_16k_samples_with_ticks(&quiet);
            assert!(ticks.is_empty(), "turn_dictate must emit 0 EarlyPauseTicks during 3s pause");
            assert!(
                !evs.iter().any(|e| matches!(e, VadEvent::End { .. })),
                "turn_dictate must NOT auto-commit during 3s thinking pause"
            );
        }

        // Explicit flush commits ONE complete buffer
        let flushed = cap.flush();
        assert!(matches!(flushed, Some(VadEvent::End { ref pcm_16k, .. }) if pcm_16k.len() > 40_000));

        // Words begun before the switch are kept, and a pause after it ends nothing.
        cap.set_capture_mode("live_duplex");
        for chunk in speech.chunks(512) {
            let _ = cap.feed_16k_samples(chunk);
        }
        cap.set_capture_mode("turn_dictate");
        for _ in 0..94 {
            assert!(!cap.feed_16k_samples(&quiet).iter().any(|e| matches!(e, VadEvent::End { .. })));
        }
        for chunk in speech.chunks(512) {
            let _ = cap.feed_16k_samples(chunk);
        }
        let all = 2 * speech.len() + 94 * 512;
        assert!(matches!(cap.flush(), Some(VadEvent::End { ref pcm_16k, .. }) if pcm_16k.len() >= all && pcm_16k.len() < all + 6400));

        // Second utterance cancelled cleanly -> flush returns None
        for chunk in speech.chunks(512) {
            let _ = cap.feed_16k_samples(chunk);
        }
        assert!(cap.is_active());
        cap.cancel();
        assert!(!cap.is_active());
        assert!(cap.flush().is_none());
    }

    /// A tone that rises, so no piece of it is like another.
    fn speech(ms: usize) -> Vec<i16> {
        (0..ms * 16).map(|i| { let t = i as f64 / 16_000.0; ((t * (900.0 + 40.0 * t)).sin() * 5_000.0) as i16 }).collect()
    }

    fn quiet(ms: usize) -> Vec<i16> {
        vec![0; ms * 16]
    }

    fn listening(mode: &str) -> AudioCapturePipeline {
        let mut cap = AudioCapturePipeline::new(16_000, 950, None, Arc::default(), Arc::default());
        cap.set_quiet_needed(QuietNeeded { over: 600, unsure: 950, goes_on: 1_600 });
        cap.set_capture_mode(mode);
        assert!(hear(&mut cap, &quiet(1_000), None).is_empty());
        cap
    }

    /// Every thought that ended: after how many milliseconds of this sound, and its own sound. Each pause gets the verdict at its first tick.
    fn hear(cap: &mut AudioCapturePipeline, sound: &[i16], verdict: Option<PauseVerdict>) -> Vec<(usize, Vec<i16>)> {
        let mut ended = Vec::new();
        for (n, piece) in sound.chunks(320).enumerate() {
            let (events, ticks) = cap.feed_16k_samples_with_ticks(piece);
            for event in events {
                if let VadEvent::End { pcm_16k, .. } = event {
                    ended.push(((n + 1) * 20, pcm_16k));
                }
            }
            if let (Some(verdict), Some(tick)) = (verdict, ticks.first()) {
                answer(cap, tick.pause, verdict);
            }
        }
        ended
    }

    fn answer(cap: &AudioCapturePipeline, pause: u64, verdict: PauseVerdict) {
        PauseAnswer { pause, verdict, sentence_prob: None, words: "Is it done?".into(), is_all: true, until: cap.total_samples_16k as u64 }.counts(&cap.pause_answer());
    }

    /// After how much quiet the open thought is over.
    fn over_after(cap: &mut AudioCapturePipeline, verdict: Option<PauseVerdict>) -> usize {
        hear(cap, &quiet(6_000), verdict).first().expect("it never ended").0
    }

    /// Whether these are the words from their first sample on, after at most half a second of what came before.
    fn begins_with(pcm: &[i16], words: &[i16]) -> bool {
        (0..8_000).any(|at| pcm[at..].starts_with(&words[..16_000]))
    }

    #[test]
    fn forty_seconds_with_pauses_are_one_thought_from_its_first_sample() {
        let mut cap = listening("turn_talk");
        let mut said = Vec::new();
        for _ in 0..16 {
            said.extend(speech(2_000));
            said.extend(quiet(500));
        }
        assert!(hear(&mut cap, &said, None).is_empty(), "it was cut in the middle");
        let thoughts = hear(&mut cap, &quiet(3_000), None);
        assert_eq!(thoughts.len(), 1);
        assert!(thoughts[0].1.len() >= said.len(), "{} s of 40 arrived", thoughts[0].1.len() / 16_000);
        assert!(begins_with(&thoughts[0].1, &said), "its first second is lost");
    }

    #[test]
    fn a_thought_that_goes_on_is_held_open_and_stays_one() {
        let mut cap = listening("turn_talk");
        let words = speech(2_000);
        assert!(hear(&mut cap, &words, None).is_empty());
        assert!(hear(&mut cap, &quiet(2_000), Some(PauseVerdict::GoesOn)).is_empty(), "somebody who thinks was cut off");
        assert!(hear(&mut cap, &words, None).is_empty());
        let thoughts = hear(&mut cap, &quiet(6_000), Some(PauseVerdict::GoesOn));
        assert_eq!(thoughts.len(), 1);
        assert_eq!(thoughts[0].0, 4_000);
        assert!(thoughts[0].1.len() >= 2 * words.len() + 2_000 * 16 && begins_with(&thoughts[0].1, &words));
    }

    #[test]
    fn the_verdict_and_the_row_of_the_mode_say_how_much_quiet_a_pause_needs() {
        let verdicts = [Some(PauseVerdict::Asked), Some(PauseVerdict::Over), Some(PauseVerdict::Unsure), Some(PauseVerdict::GoesOn), None];
        for (mode, needs) in [("turn_talk", [800, 2_000, 2_400, 4_000, 2_400]), ("live_duplex", [600, 600, 960, 2_200, 960]), ("idle", [600, 600, 960, 2_200, 960])] {
            for (verdict, needs) in verdicts.into_iter().zip(needs) {
                let mut cap = listening(mode);
                hear(&mut cap, &speech(1_000), None);
                assert_eq!(over_after(&mut cap, verdict), needs, "{mode}, {verdict:?}");
            }
        }
    }

    #[test]
    fn a_mode_follows_its_row_in_the_table() {
        let mut cap = listening("live_duplex");
        let thoughts = hear(&mut cap, &speech(21_000), None);
        assert_eq!(thoughts.len(), 1);
        assert!((19_500..=20_000).contains(&thoughts[0].0) && thoughts[0].1.len() >= 20 * 16_000, "{} ms", thoughts[0].0);

        let mut cap = listening("turn_talk");
        cap.set_modality_policy(&serde_json::json!({ "capture_modes": {} }));
        assert_eq!(cap.capture_mode(), "turn_talk");
        cap.set_modality_policy(&serde_json::json!({ "capture_modes": {
            "live_duplex": { "vad_auto_endpoint": true, "early_pause_speculation": true, "max_utterance_s": 20.0 },
            "turn_talk": { "vad_auto_endpoint": true, "early_pause_speculation": false, "max_utterance_s": 5.0, "over_after_ms": 300 }
        }}));
        hear(&mut cap, &speech(1_000), None);
        assert_eq!(over_after(&mut cap, Some(PauseVerdict::Over)), 300);
        assert!((4_500..=5_000).contains(&hear(&mut cap, &speech(5_500), None)[0].0));
    }

    #[test]
    fn a_thought_never_ends_before_the_persons_own_setting() {
        for (own, verdict, needs) in [(2_500, PauseVerdict::Over, 2_500), (2_500, PauseVerdict::Unsure, 2_500), (800, PauseVerdict::Over, 2_000), (800, PauseVerdict::GoesOn, 4_000)] {
            let mut cap = listening("turn_talk");
            cap.set_end_on_silence_ms(own);
            hear(&mut cap, &speech(1_000), None);
            assert_eq!(over_after(&mut cap, Some(verdict)), needs, "{own} ms, {verdict:?}");
        }
    }

    #[test]
    fn they_are_told_at_their_first_finished_sentence_and_at_the_end_when_they_went_on() {
        // What they are told while this is heard: the first finished sentence, and at the end whether they knew already.
        fn told(cap: &mut AudioCapturePipeline, sound: &[i16], verdict: PauseVerdict) -> Vec<String> {
            let mut told = Vec::new();
            for (n, piece) in sound.chunks(320).enumerate() {
                let (events, ticks) = cap.feed_16k_samples_with_ticks(piece);
                told.extend(events.into_iter().filter_map(|event| match event {
                    VadEvent::Heard { words } => Some(format!("{} {words}", (n + 1) * 20)),
                    VadEvent::End { words, told, .. } => Some(format!("{} over, {} {}", (n + 1) * 20, words.unwrap_or_default(), if told { "known" } else { "new" })),
                    _ => None,
                }));
                if let Some(tick) = ticks.first() {
                    answer(cap, tick.pause, verdict);
                }
            }
            told
        }
        let mut cap = listening("turn_talk");
        assert!(told(&mut cap, &speech(1_000), PauseVerdict::Over).is_empty());
        assert_eq!(told(&mut cap, &quiet(3_000), PauseVerdict::Over), ["800 Is it done?", "2000 over, Is it done? known"]);
        told(&mut cap, &speech(1_000), PauseVerdict::Over);
        assert_eq!(told(&mut cap, &quiet(3_000), PauseVerdict::Asked), ["800 over, Is it done? new"]);
        // Somebody who goes on is told once, and once more at the end.
        told(&mut cap, &speech(1_000), PauseVerdict::Over);
        assert_eq!(told(&mut cap, &quiet(1_500), PauseVerdict::Over), ["800 Is it done?"]);
        told(&mut cap, &speech(1_000), PauseVerdict::Over);
        assert!(told(&mut cap, &quiet(1_500), PauseVerdict::Over).is_empty());
        told(&mut cap, &speech(1_000), PauseVerdict::Over);
        assert_eq!(told(&mut cap, &quiet(3_000), PauseVerdict::Over), ["2000 over, Is it done? new"]);
        // In the middle of a sentence nobody is told anything.
        told(&mut cap, &speech(1_000), PauseVerdict::GoesOn);
        assert_eq!(told(&mut cap, &quiet(5_000), PauseVerdict::GoesOn), ["4000 over, Is it done? new"]);
    }

    #[test]
    fn whoever_thinks_ahead_gets_the_words_of_each_pause_early_enough() {
        // After how many milliseconds of this sound they have them.
        fn so_far(cap: &mut AudioCapturePipeline, sound: &[i16], verdict: PauseVerdict) -> Vec<usize> {
            let mut after = Vec::new();
            for (n, piece) in sound.chunks(320).enumerate() {
                let (events, ticks) = cap.feed_16k_samples_with_ticks(piece);
                after.extend(events.iter().filter(|event| matches!(event, VadEvent::SoFar { words } if words == "Is it done?")).map(|_| (n + 1) * 20));
                if let Some(tick) = ticks.first() { answer(cap, tick.pause, verdict); }
            }
            after
        }
        let mut cap = listening("turn_talk");
        for (verdict, lasts, after) in [(PauseVerdict::Over, 1_900, 300), (PauseVerdict::GoesOn, 3_900, 2_300), (PauseVerdict::Asked, 700, 300), (PauseVerdict::Unsure, 2_300, 700)] {
            assert!(so_far(&mut cap, &speech(1_000), verdict).is_empty());
            assert_eq!(so_far(&mut cap, &quiet(lasts), verdict), [after], "{verdict:?}");
        }
        let mut writes = listening("turn_dictate");
        assert!([speech(1_000), quiet(700)].iter().all(|sound| so_far(&mut writes, sound, PauseVerdict::Over).is_empty()));
    }

    #[test]
    fn a_pause_gets_its_look_as_soon_as_the_look_at_the_one_before_is_over() {
        fn looks(cap: &mut AudioCapturePipeline, sound: &[i16]) -> Vec<u64> {
            sound.chunks(320).flat_map(|piece| cap.feed_16k_samples_with_ticks(piece).1).map(|tick| tick.quiet_ms).collect()
        }
        let mut cap = listening("turn_talk");
        looks(&mut cap, &speech(1_000));
        cap.is_looked_at().store(true, Ordering::Release);
        assert!(looks(&mut cap, &quiet(600)).is_empty());
        cap.is_looked_at().store(false, Ordering::Release);
        assert_eq!(looks(&mut cap, &quiet(200)), [620, 700]);
    }

    #[test]
    fn nobody_asks_for_the_words_twice_while_they_are_still_written_down() {
        for (lasts, ends) in [(2_900, 2_920), (6_000, 4_000)] {
            let mut cap = listening("turn_talk");
            hear(&mut cap, &speech(1_000), None);
            assert!(hear(&mut cap, &quiet(300), None).is_empty());
            cap.is_looked_at().store(true, Ordering::Release);
            let early = hear(&mut cap, &quiet(lasts - 300), None);
            answer(&cap, cap.pause, PauseVerdict::Unsure);
            assert_eq!(300 + early.first().map_or_else(|| lasts - 300 + over_after(&mut cap, None), |(ended, _)| *ended), ends);
        }
        // One look that hears nothing isn't all of it.
        let mut cap = listening("turn_talk");
        hear(&mut cap, &speech(1_000), None);
        hear(&mut cap, &quiet(400), None);
        PauseAnswer { pause: cap.pause, verdict: PauseVerdict::Asked, sentence_prob: None, words: String::new(), is_all: true, until: 0 }.counts(&cap.pause_answer());
        let ended: Vec<VadEvent> = quiet(400).chunks(320).flat_map(|piece| cap.feed_16k_samples_with_ticks(piece).0).collect();
        assert!(matches!(&ended[..], [VadEvent::End { words: None, .. }]), "{ended:?}");
    }

    #[test]
    fn a_wish_ends_the_pause_it_was_said_in_and_no_other() {
        let mut cap = listening("turn_talk");
        hear(&mut cap, &speech(1_000), None);
        assert!(hear(&mut cap, &quiet(1_000), Some(PauseVerdict::Over)).is_empty(), "a story may go on");
        let wish = cap.is_a_wish();
        wish();
        // The sentence model has only made up its mind now.
        answer(&cap, cap.pause, PauseVerdict::GoesOn);
        assert_eq!(over_after(&mut cap, None), 20);
        // They go on after it: what was a wish then says nothing about the next pause.
        hear(&mut cap, &speech(1_000), None);
        hear(&mut cap, &quiet(400), Some(PauseVerdict::Over));
        let wish = cap.is_a_wish();
        hear(&mut cap, &speech(1_000), None);
        hear(&mut cap, &quiet(400), Some(PauseVerdict::Over));
        wish();
        assert_eq!(over_after(&mut cap, None), 1_600);
    }

    #[test]
    fn what_was_said_before_the_connection_was_there_is_heard_whole() {
        let state = ServiceState::new(crate::state::ServiceConfig { enable_native_engines: false, ..Default::default() });
        let mut cap = listening("turn_talk");
        // It comes in one piece, and it ends quiet, the way people do.
        let waited: Vec<u8> = [quiet(300), speech(3_000), quiet(400)].concat().iter().flat_map(|s| s.to_le_bytes()).collect();
        assert!(cap.feed_pcm16_bytes(&state, &waited).iter().any(|event| matches!(event, VadEvent::Start { .. })));
        assert!(matches!(cap.flush(), Some(VadEvent::End { ref pcm_16k, .. }) if pcm_16k.len() >= 3_000 * 16));
    }

    #[test]
    fn a_short_word_nobody_made_out_is_listened_to_again_with_the_rest() {
        let mut cap = listening("turn_talk");
        let last_look = |cap: &mut AudioCapturePipeline, sound: &[i16]| {
            sound.chunks(320).filter_map(|piece| cap.feed_16k_samples_with_ticks(piece).1.first().map(|look| (look.pause, look.utterance_start, look.current_sample, look.words_before.clone()))).last()
        };
        last_look(&mut cap, &speech(300));
        let (pause, start, until, _) = last_look(&mut cap, &quiet(400)).unwrap();
        PauseAnswer { pause, verdict: PauseVerdict::Asked, sentence_prob: Some(0.9), words: String::new(), is_all: true, until }.counts(&cap.pause_answer());
        last_look(&mut cap, &speech(1_000));
        let (_, from, _, before) = last_look(&mut cap, &quiet(400)).unwrap();
        assert_eq!((from, before.as_str()), (start, ""));
    }

    #[test]
    fn a_long_thought_is_only_listened_to_from_its_last_finished_sentence() {
        // From which sample each look listens, and the words it needn't listen to again.
        fn looks(cap: &mut AudioCapturePipeline, sound: &[i16], verdict: PauseVerdict) -> Vec<(u64, String)> {
            let mut looks = Vec::new();
            for piece in sound.chunks(320) {
                if let Some(tick) = cap.feed_16k_samples_with_ticks(piece).1.first() {
                    looks.push((tick.utterance_start, tick.words_before.clone()));
                    answer(cap, tick.pause, verdict);
                }
            }
            looks.dedup();
            looks
        }
        let mut cap = listening("turn_talk");
        let mut say = |verdict| {
            let mut looked = looks(&mut cap, &speech(1_000), verdict);
            looked.extend(looks(&mut cap, &quiet(1_000), verdict));
            looked
        };
        let first = say(PauseVerdict::Over);
        let [(start, before)] = &first[..] else { panic!("{first:?}") };
        assert_eq!(before, "");
        // The next one begins where the last look stopped, in the pause. In the middle of a sentence nothing is settled.
        let second = say(PauseVerdict::GoesOn);
        assert!(matches!(&second[..], [(from, before)] if *from > start + 1_000 * 16 && before == "Is it done?"), "{second:?}");
        assert_eq!(say(PauseVerdict::GoesOn), second);
        // A new thought is listened to from its beginning.
        looks(&mut cap, &quiet(5_000), PauseVerdict::Over);
        assert!(!cap.is_active());
        looks(&mut cap, &speech(1_000), PauseVerdict::Over);
        let new = looks(&mut cap, &quiet(1_000), PauseVerdict::Over);
        assert!(matches!(&new[..], [(from, before)] if *from > second[0].0 + 5_000 * 16 && before.is_empty()), "{new:?}");
    }

    #[test]
    fn a_verdict_about_an_earlier_pause_changes_nothing() {
        for late in [PauseVerdict::Over, PauseVerdict::GoesOn] {
            let mut cap = listening("turn_talk");
            hear(&mut cap, &speech(1_000), None);
            let mut pause = None;
            for piece in quiet(300).chunks(320) {
                pause = pause.or(cap.feed_16k_samples_with_ticks(piece).1.first().map(|tick| tick.pause));
            }
            answer(&cap, pause.expect("no early look at the pause"), late);
            hear(&mut cap, &speech(1_000), None);
            assert_eq!(over_after(&mut cap, None), 2_400, "{late:?} came too late");
            // The first pause of the next thought isn't that one either.
            hear(&mut cap, &speech(1_000), None);
            assert_eq!(over_after(&mut cap, Some(PauseVerdict::Over)), 2_000);
        }
    }

    #[test]
    fn changing_between_talking_and_mic_keeps_the_thought_whole_and_mic_never_ends_by_itself() {
        let words = speech(18_000);
        for verdict in [PauseVerdict::Over, PauseVerdict::Unsure, PauseVerdict::GoesOn] {
            let mut cap = listening("turn_talk");
            hear(&mut cap, &words, None);
            hear(&mut cap, &quiet(400), Some(verdict));
            cap.set_capture_mode("turn_dictate");
            assert!(hear(&mut cap, &quiet(5_000), Some(verdict)).is_empty(), "Mic mode ended by itself: {verdict:?}");
            assert!(begins_with(&cap.snapshot_utterance_pcm(), &words), "Talking to Mic lost the beginning");
            hear(&mut cap, &words, None);
            cap.set_capture_mode("turn_talk");
            assert!(hear(&mut cap, &speech(1_000), None).is_empty());
            let thoughts = hear(&mut cap, &quiet(3_000), None);
            assert_eq!(thoughts.len(), 1);
            assert!(begins_with(&thoughts[0].1, &words), "Mic to talking lost the beginning");
            assert!(thoughts[0].1.len() >= 2 * words.len() + 6_400 * 16);
        }
    }

    /// A voice is known by about a second of it. A few words with the pauses between them are one interruption, not one after the other.
    #[test]
    fn a_pause_between_two_words_doesnt_begin_the_interruption_again() {
        let echo = Arc::new(TtsEchoTracker::from_roots(&[Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")]));
        echo.set_vqe_backend("voice-processing-io");
        let mut longest = |knows_a_voice: bool, pause_ms: usize| {
            let mut cap = listening("live_duplex");
            cap.set_tts_echo(Arc::clone(&echo));
            echo.mark_tts_started("A long answer that goes on.", 60_000);
            cap.knows_a_voice = knows_a_voice;
            let word: Vec<i16> = (0..4_800).map(|i| ((i as f64 * 0.0864).sin() * 9_000.0) as i16).collect();
            let said: Vec<i16> = (0..5).flat_map(|_| word.iter().copied().chain(vec![0; pause_ms * 16])).collect();
            said.chunks(320)
                .flat_map(|piece| cap.feed_16k_samples(piece))
                .filter_map(|e| if let VadEvent::BargeIn { pcm_16k, .. } = e { Some(pcm_16k.len() / 16) } else { None })
                .max()
                .unwrap_or(0)
        };
        assert!(longest(true, 200) >= 1_200, "{} ms of their voice at most", longest(true, 200));
        assert!(longest(true, 1_500) <= 400, "two calls far apart aren't one");
        assert!(longest(false, 200) <= 700, "without a known voice single knocks don't add up");
    }

    #[test]
    fn talking_on_over_somebody_who_begins_to_speak_keeps_what_was_said_before() {
        let echo = Arc::new(TtsEchoTracker::from_roots(&[Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")]));
        echo.set_vqe_backend("voice-processing-io");
        let mut cap = listening("turn_talk");
        cap.set_tts_echo(Arc::clone(&echo));
        let words = speech(19_000);
        assert!(hear(&mut cap, &words, None).is_empty());
        echo.mark_tts_started("Another one has something to say.", 60_000);
        cap.knows_a_voice = true;
        let stopped = speech(2_000).chunks(320).any(|piece| {
            let stops = cap.feed_16k_samples(piece).iter().any(|e| matches!(e, VadEvent::BargeIn { .. }));
            if stops {
                cap.accept_barge_in(cap.barge_in_start_sample.unwrap());
            }
            stops
        });
        assert!(stopped, "the person didn't stop it");
        let Some(VadEvent::End { pcm_16k, .. }) = cap.flush() else { panic!("nothing was open") };
        assert!(begins_with(&pcm_16k, &words), "{} s of 19 are left", pcm_16k.len() / 16_000);
    }
}
