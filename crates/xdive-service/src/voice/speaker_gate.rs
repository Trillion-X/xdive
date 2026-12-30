//! WeSpeaker speaker verification & `libspeaker_attribution.dylib` voice gate.
//!
//! Pipeline:
//! 1. Precondition 16 kHz mono audio via `liblive_audio_dsp.dylib` (`live_audio_precondition_f32`).
//! 2. Extract 80-bin Kaldi log-mel filterbank via `kaldi_fbank::compute_kaldi_fbank_80`.
//! 3. Run WeSpeaker ResNet34-LM ONNX (`~/.xdive/models/wespeaker_resnet34.onnx`) via `ort` to
//!    produce a 256-dim L2-normalized speaker embedding.
//! 4. Attribute against enrolled prints (`~/.local/share/people-prints/voice-print.json`) via
//!    `libspeaker_attribution.dylib` (`speaker_attribution_attribute_json`).

use crate::state::{ServiceError, ServiceState};
use crate::voice::audio_capture::{pcm16_to_f32, SILERO_RATE};
use crate::voice::kaldi_fbank::compute_kaldi_fbank_80;
use ort::session::Session;
use ort::value::Tensor;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Instant;

const VOICE_RULES: &str = include_str!("../../../../tools/know-who-is-in-this/read-data/voice-rules.json");
/// One change to the saved voices at a time.
static PRINTS_FILE: Mutex<()> = Mutex::new(());

pub const PRECOND_HIGHPASS_HZ: f32 = 80.0;
pub const PRECOND_TARGET_DBFS: f32 = -20.0;
pub const PRECOND_MIN_ACTIVE_RMS: f32 = 1e-3;
pub const PRECOND_MIN_GAIN: f32 = 0.1;
pub const PRECOND_MAX_GAIN: f32 = 10.0;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnrolledVoicePrint {
    pub person: String,
    pub name: String,
    #[serde(default)]
    pub me: bool,
    #[serde(default)]
    pub samples: Vec<Vec<f64>>,
    #[serde(default)]
    pub enrolled_samples_count: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpeakerGateDecision {
    pub admitted: bool,
    pub decision: String,
    pub speaker_id: Option<String>,
    pub speaker_name: Option<String>,
    pub is_me: bool,
    pub score: Option<f64>,
    pub reason: String,
    pub latency_ms: f64,
    pub engine: String,
}

/// Only what can go with a line of speech. Never a guest's name or a voice print.
#[derive(Debug, Default, Serialize)]
pub struct Speaker {
    name: Option<String>,
    sure: bool,
    checked: bool,
}

impl Speaker {
    pub(crate) fn from_gate(gate: Option<&SpeakerGateDecision>, name: Option<&str>) -> Self {
        let Some(g) = gate.filter(|g| g.score.is_some()) else { return Self::default() };
        if !g.is_me {
            let known = g.speaker_id.is_some() && matches!(g.decision.as_str(), "other" | "enrolled");
            let other = known.then(|| Self::clean_name(g.speaker_name.as_deref())).flatten();
            return Self { sure: other.is_some(), name: other, checked: true };
        }
        Self { name: Self::clean_name(name), sure: g.decision == "me" && g.admitted, checked: true }
    }

    pub(super) fn is_verified_owner(&self) -> bool {
        self.checked && self.sure
    }

    fn clean_name(name: Option<&str>) -> Option<String> {
        let cleaned = name?.replace(['[', ']'], " ").split_whitespace().collect::<Vec<_>>().join(" ");
        let cleaned: String = cleaned.chars().filter(|c| !c.is_control()).take(40).collect();
        let name = cleaned.trim();
        (!name.is_empty() && name != "Primary Profile").then(|| name.to_string())
    }

    pub(crate) fn label(speaker: &Value) -> String {
        if speaker["checked"] != true { return "not checked".into(); }
        let Some(name) = Self::clean_name(speaker["name"].as_str()) else {
            return if speaker["sure"] == true { "the owner of this Mac" } else { "unknown speaker" }.into();
        };
        if speaker["sure"] == true { name } else { format!("probably {name}") }
    }
}

impl SpeakerGateDecision {
    pub(super) fn pressed_to_talk(&mut self) {
        if !self.admitted {
            self.admitted = true;
            self.reason = "pressed_to_talk".into();
        }
    }

    pub fn allow_open(reason: &str, latency_ms: f64, engine: &str) -> Self {
        Self {
            admitted: true,
            decision: "admitted".to_string(),
            speaker_id: None,
            speaker_name: None,
            is_me: true,
            score: None,
            reason: reason.to_string(),
            latency_ms,
            engine: engine.to_string(),
        }
    }

    pub fn reject(
        decision: &str,
        reason: &str,
        score: Option<f64>,
        latency_ms: f64,
        engine: &str,
    ) -> Self {
        Self {
            admitted: false,
            decision: decision.to_string(),
            speaker_id: None,
            speaker_name: None,
            is_me: false,
            score,
            reason: reason.to_string(),
            latency_ms,
            engine: engine.to_string(),
        }
    }
}

/// Minimum score required to cache sticky owner verification across an `utterance_number`.
pub const STICKY_OWNER_CACHE_SCORE: f64 = 0.45;
/// How close to the owner's saved voice is close enough, where the way they are heard doesn't say so itself.
pub(super) const THEIRS_AT: f64 = 0.44;

pub struct SpeakerGateEngine {
    wespeaker_session: Option<Mutex<Session>>,
    pub wespeaker_path: Option<PathBuf>,
    pub prints_path: PathBuf,
    prints_cache: Mutex<Vec<EnrolledVoicePrint>>,
    /// Sticky per-`utterance_number` owner verification cache (`score >= 0.45`), making
    /// subsequent 350 / 500 / 700 ms early-pause ticks cost 0 ms.
    utterance_owner_cache: Mutex<Option<(u64, SpeakerGateDecision)>>,
}

impl SpeakerGateEngine {
    pub fn discover() -> Self {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp"));

        let prints_path = std::env::var("XDIVE_VOICE_PRINTS_PATH")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                home.join(".local")
                    .join("share")
                    .join("people-prints")
                    .join("voice-print.json")
            });

        let wespeaker_path = discover_wespeaker_onnx(&home);
        let wespeaker_session = wespeaker_path.as_ref().and_then(|p| {
            Session::builder()
                .ok()?
                .with_intra_threads(2)
                .ok()?
                .commit_from_file(p)
                .ok()
                .map(Mutex::new)
        });

        let prints = load_enrolled_prints(&prints_path);
        Self {
            wespeaker_session,
            wespeaker_path,
            prints_path,
            prints_cache: Mutex::new(prints),
            utterance_owner_cache: Mutex::new(None),
        }
    }

    /// Clear sticky owner cache (called on `VadEvent::End` or `BargeIn` utterance reset).
    pub fn clear_utterance_owner_cache(&self, utterance_number: Option<u64>) {
        if let Ok(mut g) = self.utterance_owner_cache.lock() {
            match utterance_number {
                None => *g = None,
                Some(ep) => {
                    if g.as_ref()
                        .map(|(cached_ep, _)| *cached_ep == ep)
                        .unwrap_or(false)
                    {
                        *g = None;
                    }
                }
            }
        }
    }

    /// Look up sticky owner verification for `utterance_number` (returns `Some` in 0 ms on cache hit).
    pub fn cached_utterance_owner(&self, utterance_number: u64) -> Option<SpeakerGateDecision> {
        self.utterance_owner_cache.lock().ok().and_then(|g| {
            g.as_ref()
                .filter(|(ep, _)| *ep == utterance_number)
                .map(|(_, d)| d.clone())
        })
    }

    /// Early-clause owner verification (`>= 180 ms` = 2,880 samples) with sticky per-`utterance_number`
    /// caching once verified at `score >= 0.45`, preserving `<250 ms` owner barge-in speed.
    pub fn verify_early_clause_owner_16k(
        &self,
        state: &ServiceState,
        utterance_number: u64,
        pcm_16k: &[i16],
    ) -> Option<SpeakerGateDecision> {
        if let Some(cached) = self.cached_utterance_owner(utterance_number) {
            return Some(cached);
        }
        let dec = self.verify_barge_in_owner_16k(state, pcm_16k)?;
        if dec.admitted && dec.is_me && dec.score.unwrap_or(0.0) >= STICKY_OWNER_CACHE_SCORE {
            if let Ok(mut g) = self.utterance_owner_cache.lock() {
                *g = Some((utterance_number, dec.clone()));
            }
        }
        Some(dec)
    }

    pub fn has_wespeaker_onnx(&self) -> bool {
        self.wespeaker_session.is_some()
    }

    pub fn enrolled_count(&self) -> usize {
        self.prints_cache.lock().map(|g| g.len()).unwrap_or(0)
    }

    /// Whether a saved voice can tell who talks. Without one, xdive goes by how loud somebody is.
    pub fn knows_a_voice(&self) -> bool {
        self.has_wespeaker_onnx() && self.enrolled_count() > 0
    }

    pub fn reload_prints(&self) -> usize {
        let fresh = load_enrolled_prints(&self.prints_path);
        let n = fresh.len();
        if let Ok(mut g) = self.prints_cache.lock() {
            *g = fresh;
        }
        n
    }

    /// Compute 256-dim L2-normalized speaker embedding from 16 kHz PCM16 audio via
    /// `liblive_audio_dsp.dylib` + 80-bin Kaldi Fbank + WeSpeaker ResNet34-LM ONNX.
    pub fn embed_16k(&self, state: &ServiceState, pcm_16k: &[i16]) -> Result<Vec<f64>, String> {
        let Some(ref sess_lock) = self.wespeaker_session else {
            return Err("wespeaker_resnet34.onnx not present on disk".to_string());
        };
        if pcm_16k.len() < 2880 {
            return Err("utterance shorter than 180ms".to_string());
        }
        let raw_f32 = pcm16_to_f32(pcm_16k);
        // Feed raw [-1, 1] float32 samples directly into Kaldi 80-bin fbank to match
        // `tools/know-who-is-in-this/do-work/measure.py` (which enrolled `voice-print.json`).
        let _ = state;
        let (n_frames, fbank_data) = compute_kaldi_fbank_80(&raw_f32);
        if n_frames == 0 {
            return Err("empty fbank features".to_string());
        }

        let input_tensor = Tensor::<f32>::from_array(([1usize, n_frames, 80usize], fbank_data))
            .map_err(|e| format!("wespeaker tensor: {e}"))?;

        let mut sess = sess_lock
            .lock()
            .map_err(|_| "wespeaker session lock poisoned".to_string())?;
        let in_name = sess
            .inputs
            .first()
            .map(|i| i.name.clone())
            .unwrap_or_else(|| "feats".to_string());
        let outputs = sess
            .run(ort::inputs! { in_name.as_str() => input_tensor })
            .map_err(|e| format!("wespeaker run: {e}"))?;

        let (_, emb_slice) = outputs[0]
            .try_extract_tensor::<f32>()
            .map_err(|e| format!("wespeaker output extract: {e}"))?;
        if emb_slice.is_empty() {
            return Err("wespeaker returned empty embedding".to_string());
        }
        let norm: f64 = emb_slice
            .iter()
            .map(|&x| (x as f64) * (x as f64))
            .sum::<f64>()
            .sqrt();
        let inv = if norm > 1e-12 { 1.0 / norm } else { 1.0 };
        Ok(emb_slice.iter().map(|&x| (x as f64) * inv).collect())
    }

    /// Attribute a 256-dim speaker embedding directly via `libspeaker_attribution.dylib`.
    pub fn attribute_vector(
        &self,
        state: &ServiceState,
        vector: &[f64],
        room_policy: &str,
        prints_override: Option<&[EnrolledVoicePrint]>,
    ) -> SpeakerGateDecision {
        let t0 = Instant::now();
        let owned_prints;
        let prints: &[EnrolledVoicePrint] = match prints_override {
            Some(p) => p,
            None => {
                owned_prints = self
                    .prints_cache
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or_default();
                &owned_prints
            }
        };

        let req = json!({
            "vector": vector,
            "prints": prints,
            "rules": {
                "room_policy": room_policy,
                "open_when_empty": true,
            }
        });

        match state.attribute_speaker(&req) {
            Ok(resp) => {
                let admitted = resp
                    .get("admitted")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let decision = resp
                    .get("decision")
                    .and_then(|v| v.as_str())
                    .unwrap_or("admitted")
                    .to_string();
                let speaker_id = resp
                    .get("speaker_id")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let speaker_name = resp
                    .get("speaker_name")
                    .and_then(|v| v.as_str())
                    .map(String::from);
                let is_me = resp
                    .get("is_me")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let score = resp.get("score").and_then(|v| v.as_f64());
                let reason = resp
                    .get("reason")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let engine = resp
                    .get("engine")
                    .and_then(|v| v.as_str())
                    .unwrap_or("libspeaker_attribution")
                    .to_string();
                SpeakerGateDecision {
                    admitted,
                    decision,
                    speaker_id,
                    speaker_name,
                    is_me,
                    score,
                    reason,
                    latency_ms: t0.elapsed().as_secs_f64() * 1000.0,
                    engine,
                }
            }
            Err(err) => SpeakerGateDecision::allow_open(
                &format!("speaker_attribution_error: {err}"),
                t0.elapsed().as_secs_f64() * 1000.0,
                "fallback",
            ),
        }
    }

    /// Verify a candidate barge-in PCM buffer (>= 180 ms) against enrolled owner voiceprints
    /// before allowing it to interrupt active TTS playback.
    /// Returns `None` if WeSpeaker ONNX or enrolled prints are unavailable.
    pub fn verify_barge_in_owner_16k(
        &self,
        state: &ServiceState,
        pcm_16k: &[i16],
    ) -> Option<SpeakerGateDecision> {
        let t0 = Instant::now();
        if !self.knows_a_voice() {
            return None;
        }
        if pcm_16k.len() < 2880 {
            return Some(SpeakerGateDecision::reject(
                "rejected_barge_in_too_short",
                "barge_in_clip_under_180ms",
                None,
                t0.elapsed().as_secs_f64() * 1000.0,
                "wespeaker_barge_in",
            ));
        }
        let min_owner_score = state.tts_echo().policy().thresholds.barge_in_min_owner_score;
        let owner_ids: Vec<String> = self
            .prints_cache
            .lock()
            .map(|g| {
                g.iter()
                    .filter(|p| p.me)
                    .map(|p| p.person.clone())
                    .collect()
            })
            .unwrap_or_default();
        match self.embed_16k(state, pcm_16k) {
            Ok(vec) => {
                let dec = self.attribute_vector(state, &vec, "owner_only", None);
                let dec = evaluate_barge_in_owner_decision(dec, min_owner_score, &owner_ids);
                Some(self.close_enough_to_stop_it(dec, &vec, state.tts_echo()))
            }
            Err(err) => Some(SpeakerGateDecision::reject(
                "rejected_barge_in_embed_err",
                &format!("barge_in_embed_failed: {err}"),
                None,
                t0.elapsed().as_secs_f64() * 1000.0,
                "wespeaker_barge_in",
            )),
        }
    }

    /// Gate a 16 kHz utterance outside TTS overlap. Respects `voice_gate_enabled` on `ServiceState`.
    pub fn gate_utterance_16k(&self, state: &ServiceState, pcm_16k: &[i16]) -> SpeakerGateDecision {
        self.gate_utterance_16k_ex(state, pcm_16k, false, None)
    }

    /// Gate a 16 kHz utterance with explicit awareness of whether the clip overlapped TTS playback.
    ///
    /// - NEVER blindly allows `< 1.4s` clips as `short_bypass(is_me: true)` when `captured_during_tts` is true!
    /// - Runs WeSpeaker down to `0.3s` (`4800` samples) on TTS-overlapping clips and down to `0.5s` (`8000` samples)
    ///   outside TTS whenever `enrolled_count() > 0` and `wespeaker_resnet34.onnx` is loaded.
    /// - `theirs_at` is how close is close enough here, where the way they are heard says so itself (`voice_is_theirs_at`).
    pub fn gate_utterance_16k_ex(
        &self,
        state: &ServiceState,
        pcm_16k: &[i16],
        captured_during_tts: bool,
        theirs_at: Option<f64>,
    ) -> SpeakerGateDecision {
        let t0 = Instant::now();
        let enabled = state
            .get_voice_gate()
            .get("voice_gate_enabled")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        if !enabled {
            return SpeakerGateDecision::allow_open(
                "voice_gate_disabled",
                t0.elapsed().as_secs_f64() * 1000.0,
                "bypass",
            );
        }

        let duration_s = (pcm_16k.len() as f64) / (SILERO_RATE as f64);
        let has_enrolled_and_model = self.enrolled_count() > 0 && self.has_wespeaker_onnx();

        if captured_during_tts {
            if !has_enrolled_and_model {
                return SpeakerGateDecision::allow_open(
                    if self.enrolled_count() == 0 {
                        "no_enrolled_voiceprints_during_tts"
                    } else {
                        "wespeaker_onnx_not_exported_yet"
                    },
                    t0.elapsed().as_secs_f64() * 1000.0,
                    "gate_unavailable",
                );
            }
            if pcm_16k.len() < 4800 {
                return SpeakerGateDecision::reject(
                    "rejected_tts_overlap_too_short",
                    "tts_overlap_clip_under_300ms_cannot_verify_owner",
                    None,
                    t0.elapsed().as_secs_f64() * 1000.0,
                    "tts_overlap_gate",
                );
            }
            return match self.embed_16k(state, pcm_16k) {
                Ok(vec) => {
                    let mut dec = self.attribute_vector(state, &vec, "owner_only", None);
                    let score = dec.score.unwrap_or(0.0);
                    if dec.admitted && dec.is_me && score >= 0.35 {
                        dec
                    } else if dec.decision == "unsure" && dec.is_me && score >= 0.44 {
                        dec.admitted = true;
                        dec.is_me = true;
                        dec.reason = "matched_owner_during_tts".to_string();
                        dec
                    } else {
                        dec.admitted = false;
                        dec.is_me = false;
                        if dec.decision == "admitted" || dec.decision == "unsure" {
                            dec.decision = "rejected_tts_overlap_not_owner".to_string();
                        }
                        if dec.reason.is_empty() {
                            dec.reason = "tts_overlap_failed_owner_voiceprint".to_string();
                        }
                        dec
                    }
                }
                Err(err) => SpeakerGateDecision::reject(
                    "rejected_tts_overlap_embed_err",
                    &format!("tts_overlap_embed_failed: {err}"),
                    None,
                    t0.elapsed().as_secs_f64() * 1000.0,
                    "tts_overlap_gate",
                ),
            };
        }

        // Outside TTS playback: only allow short_bypass below 0.5s (8000 samples);
        // run WeSpeaker down to 0.5s whenever an owner voiceprint + ONNX model are loaded!
        if duration_s < 0.5 && has_enrolled_and_model {
            return SpeakerGateDecision::allow_open(
                "utterance_under_500ms_short_bypass",
                t0.elapsed().as_secs_f64() * 1000.0,
                "short_bypass",
            );
        }
        if !self.has_wespeaker_onnx() {
            return SpeakerGateDecision::allow_open(
                "wespeaker_onnx_not_exported_yet",
                t0.elapsed().as_secs_f64() * 1000.0,
                "gate_unavailable",
            );
        }
        if self.enrolled_count() == 0 {
            return SpeakerGateDecision::allow_open(
                "no_enrolled_voiceprints",
                t0.elapsed().as_secs_f64() * 1000.0,
                "open_no_prints",
            );
        }
        match self.embed_16k(state, pcm_16k) {
            Ok(vec) => {
                let dec = self.attribute_vector(state, &vec, "owner_only", None);
                self.on_this_microphone(dec, &vec, theirs_at)
            }
            Err(err) => SpeakerGateDecision::allow_open(
                &format!("embed_skipped: {err}"),
                t0.elapsed().as_secs_f64() * 1000.0,
                "gate_unavailable",
            ),
        }
    }

    /// The library calls everything below 0.45 "other", which is right for whole sentences. The first moments of one come out lower, also the owner's.
    /// While xdive talks in the owner's own voice, its echo is that close too, so then only the strict answer counts.
    fn close_enough_to_stop_it(&self, dec: SpeakerGateDecision, voice: &[f64], echo: &crate::voice::own_voice_echo::TtsEchoTracker) -> SpeakerGateDecision {
        if echo.spoke_in_owners_voice() { return dec; }
        self.on_this_microphone(dec, voice, Some(echo.policy().thresholds.barge_in_is_theirs_at))
    }

    // A new microphone can lower the score. Keep the original decision for the speaker mark.
    fn on_this_microphone(&self, mut dec: SpeakerGateDecision, voice: &[f64], theirs_at: Option<f64>) -> SpeakerGateDecision {
        if !dec.admitted && self.is_the_owners(voice, theirs_at.unwrap_or(THEIRS_AT)) {
            dec.admitted = true;
            dec.is_me = true;
            dec.reason = "matched_owner_on_a_new_microphone".to_string();
        }
        dec
    }

    /// Whether it is that close to the owner's, and clearly closer to it than to anyone else's.
    fn is_the_owners(&self, voice: &[f64], close_enough: f64) -> bool {
        let (mine, others) = self.closest(voice);
        mine >= close_enough && mine - others >= 0.05
    }

    /// How close this is to the owner's saved voice. 0 when somebody else's is as close, or when it can't be told.
    pub(super) fn how_close(&self, state: &ServiceState, pcm_16k: &[i16]) -> f64 {
        let (mine, others) = self.embed_16k(state, pcm_16k).map_or((0.0, 0.0), |voice| self.closest(&voice));
        if mine - others >= 0.05 { mine } else { 0.0 }
    }

    /// Whether the owner goes on in `new`, after `before`, their last words. For a word or two no comparison tells that by itself, so three are added up:
    /// how alike `new` is to `before` and to the saved voice, and whether it draws both together closer to that one or away from it. `usual`: how close
    /// the owner is in this room, by how close they usually are. Measured with forty people: `who-goes-on-talking.py`.
    pub(super) fn goes_on(&self, state: &ServiceState, before: &[i16], new: &[i16], usual: f64) -> (f64, f64) {
        let [new, both, before] = [new, &[before, new].concat(), before].map(|pcm| self.embed_16k(state, pcm).ok().map(|voice| (self.closest(&voice), voice)));
        let Some(((mine, others), voice)) = new else { return (0.0, 0.0) };
        let close = if mine - others >= 0.05 { mine } else { 0.0 };
        let (Some(((together, _), _)), Some(((earlier, _), last))) = (both, before) else { return (2.0 * close / usual, close) };
        (cosine_similarity(&voice, &last) + close / usual + 3.0 * (together - earlier), close)
    }

    /// How close this voice is to the owner's saved samples, and to anyone else's.
    fn closest(&self, voice: &[f64]) -> (f64, f64) {
        let mut best = (-1.0f64, -1.0f64);
        for p in self.prints_cache.lock().map(|g| g.clone()).unwrap_or_default() {
            let near = p.samples.iter().map(|s| cosine_similarity(voice, s)).fold(-1.0, f64::max);
            if p.me { best.0 = best.0.max(near) } else { best.1 = best.1.max(near) }
        }
        best
    }

    /// Learns the microphone and room the owner is in from what they just said, so nobody records their voice
    /// again for a new place or headset. Keeps the sample only when it is surely theirs, clear, and unlike what is
    /// saved already; the samples they recorded are never replaced. True when it learned something.
    pub fn learn_from_speech(&self, state: &ServiceState, pcm_16k: &[i16], heard_through: &str) -> bool {
        if pcm_16k.len() < SILERO_RATE as usize * 6 / 5 || !is_clear_speech(pcm_16k) {
            return false;
        }
        let Ok(voice) = self.embed_16k(state, pcm_16k) else { return false };
        let rules: Value = serde_json::from_str(VOICE_RULES).unwrap_or_default();
        let keep = rules["adapt_max_rolling"].as_u64().unwrap_or(12) as usize;
        let learned = change_prints(&self.prints_path, |saved| {
            let others: Vec<Value> = saved.values().filter(|p| p["me"] != true)
                .flat_map(|p| p["samples"].as_array().cloned().unwrap_or_default()).collect();
            let Some(owner) = saved.values_mut().find(|p| p["me"] == true) else { return Ok(None) };
            let all = owner["samples"].as_array().cloned().unwrap_or_default();
            let recorded = owner["enrolled_samples_count"].as_u64().map_or(all.len(), |n| (n as usize).min(all.len()));
            if !state.may_learn_voice(&json!({
                "candidate": voice, "enrolled_samples": all[..recorded], "all_owner_samples": all,
                "other_samples": others, "provenance": heard_through, "rules": rules,
            })) {
                return Ok(None);
            }
            let mut learned = all[recorded..].to_vec();
            learned.push(json!(voice));
            learned.drain(..learned.len().saturating_sub(keep));
            let count = learned.len();
            owner["samples"] = json!([&all[..recorded], &learned[..]].concat());
            owner["enrolled_samples_count"] = json!(recorded);
            Ok(Some(count))
        });
        let Ok(Some(count)) = learned else { return false };
        self.reload_prints();
        eprintln!("[voice] learned this microphone from normal speech ({count} learned, {heard_through})");
        true
    }

    /// Native Rust `profile_voice_enroll` control op:
    /// Validates explicit consent, decodes base64 PCM16 (or `pcm16` i16 array), computes a
    /// 256-dim L2-normalized WeSpeaker ResNet34-LM ONNX embedding via `ort`, appends it to
    /// `~/.local/share/people-prints/voice-print.json` (preserving prior samples, mode 0600),
    /// and immediately reloads the in-memory speaker gate cache.
    pub fn enroll_voice_sample(
        &self,
        state: &ServiceState,
        req: &Map<String, Value>,
    ) -> Result<Value, ServiceError> {
        let consent = req
            .get("consent")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        if !consent {
            return Err(ServiceError::BadRequest(
                "profile_voice_enroll requires explicit consent=true".to_string(),
            ));
        }

        let display_name = req
            .get("name")
            .or_else(|| req.get("display_name"))
            .or_else(|| req.get("person"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("owner")
            .to_string();
        let person = req
            .get("person")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(slugify_person)
            .unwrap_or_else(|| slugify_person(&display_name));
        let me = req.get("me").and_then(|v| v.as_bool()).unwrap_or(true);
        let mut sample_rate = req
            .get("sample_rate")
            .and_then(|v| v.as_u64())
            .unwrap_or(SILERO_RATE as u64) as u32;

        // A WAV file (`wav_b64`, what the app records), base64 PCM16 or a raw `pcm16` array.
        let pcm_raw: Vec<i16> = if let Some(b64) = req.get("wav_b64").and_then(|v| v.as_str()) {
            let file = base64_decode(b64.trim()).map_err(|e| ServiceError::BadRequest(format!("invalid base64 audio payload: {e}")))?;
            let (rate, pcm) = read_wav_pcm16(&file).map_err(|e| ServiceError::BadRequest(e.to_string()))?;
            sample_rate = rate;
            pcm
        } else if let Some(b64) = req
            .get("audio_b64")
            .or_else(|| req.get("pcm_b64"))
            .or_else(|| req.get("audio"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            let bytes = base64_decode(b64).map_err(|e| {
                ServiceError::BadRequest(format!("invalid base64 audio payload: {e}"))
            })?;
            if bytes.len() < 2 {
                return Err(ServiceError::BadRequest(
                    "audio payload too short for PCM16".to_string(),
                ));
            }
            bytes
                .chunks_exact(2)
                .map(|c| i16::from_le_bytes([c[0], c[1]]))
                .collect()
        } else if let Some(arr) = req.get("pcm16").and_then(|v| v.as_array()) {
            arr.iter()
                .filter_map(|x| x.as_i64().map(|n| n.clamp(-32768, 32767) as i16))
                .collect()
        } else {
            return Err(ServiceError::BadRequest(
                "profile_voice_enroll requires wav_b64, audio_b64, pcm_b64, audio, or pcm16".to_string(),
            ));
        };

        let pcm_16k = if sample_rate != SILERO_RATE && sample_rate > 0 {
            state.resample_pcm16(&pcm_raw, sample_rate, SILERO_RATE)
        } else {
            pcm_raw
        };

        let embedding = self
            .embed_16k(state, &pcm_16k)
            .map_err(ServiceError::BadRequest)?;
        let emb_dim = embedding.len();

        let target_path = req
            .get("prints_path")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| self.prints_path.clone());

        let (samples_count, prior_samples_count, match_score) = change_prints(&target_path, |saved| {
            let entry = saved.entry(person.clone()).or_insert_with(|| json!({}));
            let mut samples = entry["samples"].as_array().cloned().unwrap_or_default();
            let prior = samples.len();
            let match_score = samples.iter()
                .map(|s| cosine_similarity(&embedding, &s.as_array().into_iter().flatten().filter_map(Value::as_f64).collect::<Vec<_>>()))
                .reduce(f64::max);
            // Recorded samples come first; what was learned from normal speech follows them.
            let recorded = entry["enrolled_samples_count"].as_u64().map_or(prior, |n| (n as usize).min(prior));
            samples.insert(recorded, json!(embedding));
            entry["person"] = json!(person);
            entry["name"] = json!(display_name);
            entry["me"] = json!(me);
            entry["consent"] = json!(true);
            entry["enrolled_samples_count"] = json!(recorded + 1);
            entry["samples"] = json!(samples);
            Ok(Some((samples.len(), prior, match_score)))
        })?
        .unwrap_or_default();

        if target_path == self.prints_path {
            self.reload_prints();
        } else {
            // Also refresh in-memory cache with target_path if caller explicitly enrolled there
            let fresh = load_enrolled_prints(&target_path);
            if let Ok(mut g) = self.prints_cache.lock() {
                *g = fresh;
            }
        }

        let reloaded_sessions = state.voice_runtime().active_session_count();
        Ok(json!({
            "ok": true,
            "person": person,
            "name": display_name,
            "me": me,
            "samples_count": samples_count,
            "prior_samples_count": prior_samples_count,
            "match_score": match_score,
            "embedding_dim": emb_dim,
            "reloaded_sessions": reloaded_sessions,
            "prints_path": target_path.display().to_string(),
            "engine": "rust:wespeaker_resnet34_onnx",
        }))
    }
}

/// Changes the saved voices in one step that cannot leave half a file. Only the owner can read it.
fn change_prints<T>(
    path: &Path,
    change: impl FnOnce(&mut Map<String, Value>) -> Result<Option<T>, ServiceError>,
) -> Result<Option<T>, ServiceError> {
    let failed = |what: &str, e: String| ServiceError::Internal(format!("{what} the saved voices failed: {e}"));
    let _one = PRINTS_FILE.lock().unwrap_or_else(|e| e.into_inner());
    let mut saved = match fs::read_to_string(path) {
        Ok(text) => serde_json::from_str(&text).map_err(|e| failed("reading", e.to_string()))?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Map::new(),
        Err(e) => return Err(failed("reading", e.to_string())),
    };
    let Some(done) = change(&mut saved)? else { return Ok(None) };
    let write = || -> std::io::Result<()> {
        if let Some(folder) = path.parent() {
            fs::create_dir_all(folder)?;
        }
        let new = path.with_extension(format!("json.{}.tmp", crate::state::now_unix_ms()));
        fs::write(&new, "")?;
        fs::set_permissions(&new, fs::Permissions::from_mode(0o600))?;
        fs::write(&new, serde_json::to_string_pretty(&saved)? + "\n")
            .and_then(|()| fs::rename(&new, path))
            .inspect_err(|_| { let _ = fs::remove_file(&new); })
    };
    write().map_err(|e| failed("writing", e.to_string()))?;
    Ok(Some(done))
}

/// Loud enough, and well above the room: the loud 20 ms pieces are at least 10 dB over the quiet ones.
fn is_clear_speech(pcm_16k: &[i16]) -> bool {
    let mut pieces: Vec<f64> = pcm_16k.chunks_exact(320).map(crate::voice::audio_capture::rms_linear_i16).collect();
    if pieces.is_empty() || crate::voice::audio_capture::rms_linear_i16(pcm_16k) < 0.012 {
        return false;
    }
    pieces.sort_by(f64::total_cmp);
    let at = |share: usize| pieces[(pieces.len() - 1) * share / 100].max(1e-5);
    at(90) / at(10) >= 3.16
}

/// The speed and samples of a one-channel, 16-bit WAV file.
pub(super) fn read_wav_pcm16(file: &[u8]) -> Result<(u32, Vec<i16>), &'static str> {
    const BAD: &str = "the recording is not a one-channel, 16-bit WAV file";
    if file.get(..4) != Some(b"RIFF") || file.get(8..12) != Some(b"WAVE") {
        return Err(BAD);
    }
    let mut rate = None;
    let mut at = 12;
    while let Some(head) = file.get(at..at + 8) {
        let size = u32::from_le_bytes([head[4], head[5], head[6], head[7]]) as usize;
        let body = file.get(at + 8..at.saturating_add(8).saturating_add(size)).ok_or(BAD)?;
        match &head[..4] {
            b"fmt " if size >= 16 && body[..4] == [1, 0, 1, 0] && body[14..16] == [16, 0] => {
                rate = Some(u32::from_le_bytes([body[4], body[5], body[6], body[7]])).filter(|r| *r > 0);
            }
            b"data" => {
                let pcm = body.chunks_exact(2).map(|c| i16::from_le_bytes([c[0], c[1]])).collect();
                return Ok((rate.ok_or(BAD)?, pcm));
            }
            _ => {}
        }
        at += 8 + size + size % 2;
    }
    Err(BAD)
}

fn slugify_person(raw: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = false;
    for ch in raw.trim().chars() {
        let lc = ch.to_ascii_lowercase();
        if lc.is_ascii_alphanumeric() {
            out.push(lc);
            prev_dash = false;
        } else if !prev_dash && !out.is_empty() {
            out.push('-');
            prev_dash = true;
        }
    }
    let trimmed = out.trim_end_matches('-');
    if trimmed.is_empty() {
        "owner".to_string()
    } else {
        trimmed.to_string()
    }
}

fn cosine_similarity(a: &[f64], b: &[f64]) -> f64 {
    if a.len() != b.len() || a.is_empty() {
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
    let denom = na.sqrt() * nb.sqrt();
    if denom > 1e-12 {
        dot / denom
    } else {
        0.0
    }
}

fn base64_decode(input: &str) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity((input.len() * 3) / 4);
    let mut buf: u32 = 0;
    let mut bits: u32 = 0;
    for &b in input.as_bytes() {
        if b.is_ascii_whitespace() {
            continue;
        }
        if b == b'=' {
            break;
        }
        let val = match b {
            b'A'..=b'Z' => (b - b'A') as u32,
            b'a'..=b'z' => (b - b'a' + 26) as u32,
            b'0'..=b'9' => (b - b'0' + 52) as u32,
            b'+' | b'-' => 62,
            b'/' | b'_' => 63,
            _ => return Err(format!("invalid base64 byte: 0x{b:02x}")),
        };
        buf = (buf << 6) | val;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buf >> bits) & 0xFF) as u8);
        }
    }
    Ok(out)
}

fn discover_wespeaker_onnx(home: &Path) -> Option<PathBuf> {
    if let Ok(env_p) = std::env::var("XDIVE_WESPEAKER_ONNX") {
        let p = PathBuf::from(env_p.trim());
        if p.is_file() {
            return Some(p);
        }
    }
    let candidates = [
        home.join(".xdive").join("models").join("wespeaker_resnet34.onnx"),
        home.join(".xdive").join("models").join("wespeaker-voxceleb-resnet34-LM.onnx"),
        home.join("Library")
            .join("Application Support")
            .join("xdive")
            .join("models")
            .join("wespeaker-resnet34-onnx")
            .join("voxceleb_resnet34_LM.onnx"),
    ];
    for c in candidates {
        if c.is_file() {
            return Some(c);
        }
    }
    None
}

pub fn load_enrolled_prints(path: &Path) -> Vec<EnrolledVoicePrint> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return Vec::new();
    };
    let Some(map) = val.as_object() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for (k, v) in map {
        let Some(obj) = v.as_object() else {
            continue;
        };
        let person = obj
            .get("person")
            .and_then(|x| x.as_str())
            .unwrap_or(k)
            .to_string();
        let name = obj
            .get("name")
            .and_then(|x| x.as_str())
            .unwrap_or(&person)
            .to_string();
        let me = obj.get("me").and_then(|x| x.as_bool()).unwrap_or(false);
        let enrolled_samples_count = obj
            .get("enrolled_samples_count")
            .and_then(|x| x.as_u64())
            .map(|n| n as usize);
        let samples: Vec<Vec<f64>> = obj
            .get("samples")
            .and_then(|x| x.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|s| {
                        s.as_array().map(|nums| {
                            nums.iter().filter_map(|n| n.as_f64()).collect::<Vec<f64>>()
                        })
                    })
                    .filter(|v| !v.is_empty())
                    .collect()
            })
            .unwrap_or_default();
        if !samples.is_empty() {
            out.push(EnrolledVoicePrint {
                person,
                name,
                me,
                samples,
                enrolled_samples_count,
            });
        }
    }
    out
}

/// Pure, DATA-thresholded owner barge-in verifier:
/// - Admits genuine enrolled owner bursts (180–600 ms) at `score >= min_owner_score` (DATA `0.32`),
///   including `"unsure"` attributions when the top candidate is the owner (never another enrolled person).
/// - Rejects Kokoro TTS bleed, strangers, and enrolled non-owner speakers!
pub fn evaluate_barge_in_owner_decision(
    mut dec: SpeakerGateDecision,
    min_owner_score: f64,
    owner_ids: &[String],
) -> SpeakerGateDecision {
    let score = dec.score.unwrap_or(0.0);
    let unsure_min = (min_owner_score + 0.06).clamp(0.34, 0.42);
    let candidate_matches_owner = match dec.speaker_id.as_deref() {
        None => true,
        Some(sid) => dec.is_me || owner_ids.iter().any(|id| id == sid),
    };
    if dec.is_me && (dec.admitted || score >= min_owner_score) {
        dec.admitted = true;
        dec.is_me = true;
    } else if dec.decision == "unsure" && candidate_matches_owner && score >= unsure_min {
        dec.admitted = true;
        dec.is_me = true;
        dec.reason = "matched_owner_barge_in".to_string();
    } else {
        dec.admitted = false;
        dec.is_me = false;
        if dec.reason.is_empty() {
            dec.reason = "barge_in_not_enrolled_owner".to_string();
        }
    }
    dec
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn barge_in_owner_decision_admits_owner_and_blocks_kokoro_and_non_owners() {
        let owners = vec!["jibran".to_string()];
        // Normal owner speaking burst (180-250ms) matching owner at 0.34 >= 0.32
        let owner_burst = SpeakerGateDecision {
            admitted: false,
            decision: "unsure".to_string(),
            speaker_id: Some("jibran".to_string()),
            speaker_name: Some("Jibran".to_string()),
            is_me: true,
            score: Some(0.34),
            reason: String::new(),
            latency_ms: 8.0,
            engine: "libspeaker_attribution".to_string(),
        };
        let r1 = evaluate_barge_in_owner_decision(owner_burst, 0.32, &owners);
        assert!(r1.admitted && r1.is_me);

        // Short owner burst returning unsure with no speaker_id at 0.39 >= 0.38
        let owner_unsure = SpeakerGateDecision {
            admitted: false,
            decision: "unsure".to_string(),
            speaker_id: None,
            speaker_name: None,
            is_me: false,
            score: Some(0.39),
            reason: String::new(),
            latency_ms: 8.0,
            engine: "libspeaker_attribution".to_string(),
        };
        let r2 = evaluate_barge_in_owner_decision(owner_unsure, 0.32, &owners);
        assert!(r2.admitted && r2.is_me);

        // Kokoro TTS / stranger low score (0.21) is strictly rejected
        let kokoro = SpeakerGateDecision {
            admitted: false,
            decision: "unsure".to_string(),
            speaker_id: None,
            speaker_name: None,
            is_me: false,
            score: Some(0.21),
            reason: String::new(),
            latency_ms: 8.0,
            engine: "libspeaker_attribution".to_string(),
        };
        let r3 = evaluate_barge_in_owner_decision(kokoro, 0.32, &owners);
        assert!(!r3.admitted && !r3.is_me);

        // Enrolled non-owner speaker ("guest") is strictly rejected even with high score
        let guest = SpeakerGateDecision {
            admitted: false,
            decision: "unsure".to_string(),
            speaker_id: Some("guest".to_string()),
            speaker_name: Some("Guest".to_string()),
            is_me: false,
            score: Some(0.58),
            reason: String::new(),
            latency_ms: 8.0,
            engine: "libspeaker_attribution".to_string(),
        };
        let r4 = evaluate_barge_in_owner_decision(guest, 0.32, &owners);
        assert!(!r4.admitted && !r4.is_me);
    }

    #[test]
    fn somebody_else_who_is_known_is_never_taken_for_the_owner() {
        let rows: Value = serde_json::from_str(include_str!("../../../../tools/talk-to-my-ais-by-voice/read-data/modality-routing-policy.json")).unwrap();
        let theirs_at = |mode: &str| rows["capture_modes"][mode]["voice_is_theirs_at"].as_f64();
        let saved = |person: &str, me: bool, sample: [f64; 3]| EnrolledVoicePrint {
            person: person.into(), name: person.into(), me, samples: vec![sample.to_vec()], enrolled_samples_count: None,
        };
        let engine = SpeakerGateEngine {
            wespeaker_session: None,
            wespeaker_path: None,
            prints_path: PathBuf::from("/nonexistent"),
            prints_cache: Mutex::new(vec![saved("owner", true, [1.0, 0.0, 0.0]), saved("guest", false, [0.0, 1.0, 0.0])]),
            utterance_owner_cache: Mutex::new(None),
        };
        // A voice this close to the owner's, and this close to the guest's.
        let is_the_owners = |mine: f64, guests: f64| {
            engine.is_the_owners(&[mine, guests, (1.0 - mine * mine - guests * guests).sqrt()], theirs_at("turn_talk").unwrap())
        };
        assert_eq!([0.35, 0.361, 0.44].map(|mine| is_the_owners(mine, 0.1)), [false, true, true], "a stranger was never closer than 0.352");
        assert!(!is_the_owners(0.4, 0.8), "the guest");
        assert!(!is_the_owners(0.4, 0.38), "either of them");
        let check = |score: f64| {
            let sample = [score, 0.0, (1.0 - score * score).sqrt()];
            let mut result = SpeakerGateDecision::reject("other", "test", Some(score), 0.0, "test");
            if score >= 0.54 {
                result.admitted = true;
                result.is_me = true;
                result.decision = "me".into();
            }
            engine.on_this_microphone(result, &sample, theirs_at("turn_talk"))
        };
        for score in [0.82, 0.43, 0.40] {
            let gate = check(score);
            assert!(gate.admitted);
            assert_eq!(json!(Speaker::from_gate(Some(&gate), Some("Pilot"))),
                json!({"name":"Pilot", "sure":score == 0.82, "checked":true}));
        }
        let mut guest = check(0.24);
        assert!(!guest.admitted);
        guest.pressed_to_talk();
        assert!(guest.admitted);
        assert_eq!(json!(Speaker::from_gate(Some(&guest), None)), json!({"name":null,"sure":false,"checked":true}));
        guest.speaker_id = Some("guest".into());
        guest.speaker_name = Some("Guest".into());
        assert_eq!(json!(Speaker::from_gate(Some(&guest), Some("Pilot"))), json!({"name":"Guest","sure":true,"checked":true}));
        assert!(!guest.is_me);
        for engine in ["short_bypass", "open_no_prints", "gate_unavailable", "fallback", "bypass"] {
            let open = SpeakerGateDecision::allow_open("test", 0.0, engine);
            let speaker = Speaker::from_gate(Some(&open), Some("Primary Profile"));
            assert_eq!(json!(speaker), json!({"name":null, "sure":false, "checked":false}));
        }
        let short = SpeakerGateDecision::reject("rejected_tts_overlap_too_short", "test", None, 0.0, "test");
        assert_eq!(Speaker::label(&json!(Speaker::from_gate(Some(&short), Some("Owner")))), "not checked");
        assert_eq!(json!(Speaker::from_gate(None, Some("Pilot"))), json!({"name":null, "sure":false, "checked":false}));
        assert_eq!(theirs_at("live_duplex"), None, "what listens all the time stays as strict as it was");
    }

    /// The scores were measured on December 28, while the owner talked over an AI: each was refused, and the whole sentence scored 0.72.
    #[test]
    fn the_first_moments_of_the_owners_voice_are_enough_to_stop_it() {
        use crate::voice::own_voice_echo::TtsEchoTracker;
        let saved = |person: &str, me: bool, sample: [f64; 3]| EnrolledVoicePrint {
            person: person.into(), name: person.into(), me, samples: vec![sample.to_vec()], enrolled_samples_count: None,
        };
        let engine = SpeakerGateEngine {
            wespeaker_session: None,
            wespeaker_path: None,
            prints_path: PathBuf::from("/nonexistent"),
            prints_cache: Mutex::new(vec![saved("owner", true, [1.0, 0.0, 0.0]), saved("guest", false, [0.0, 1.0, 0.0])]),
            utterance_owner_cache: Mutex::new(None),
        };
        let echo = TtsEchoTracker::from_roots(&[Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")]);
        let stops = |mine: f64, guests: f64| {
            let heard = SpeakerGateDecision::reject("other", "nobody_close", Some(mine.max(guests)), 0.0, "test");
            let strict = evaluate_barge_in_owner_decision(heard, 0.32, &["owner".to_string()]);
            assert!(!strict.admitted, "the library's own answer");
            let voice = [mine, guests, (1.0 - mine * mine - guests * guests).sqrt()];
            engine.close_enough_to_stop_it(strict, &voice, &echo).admitted
        };
        for score in [0.4056, 0.4062, 0.4222, 0.4496] {
            assert!(stops(score, 0.1), "{score}");
        }
        assert!(!stops(0.35, 0.1), "a stranger, or what is left of the AI's own voice");
        assert!(!stops(0.41, 0.8) && !stops(0.41, 0.39), "a guest who is known");
        echo.mark_tts_started_in_voice("record:voice:own-1", "I talk like you.", 5_000);
        assert!(!stops(0.41, 0.1), "the AI's voice is the owner's, so its echo is that close, too");
    }

    #[test]
    fn sticky_utterance_owner_cache_and_isolation() {
        let engine = SpeakerGateEngine {
            wespeaker_session: None,
            wespeaker_path: None,
            prints_path: PathBuf::from("/nonexistent"),
            prints_cache: Mutex::new(Vec::new()),
            utterance_owner_cache: Mutex::new(None),
        };
        assert!(engine.cached_utterance_owner(7).is_none());
        let verified_owner = SpeakerGateDecision {
            admitted: true,
            decision: "admitted".to_string(),
            speaker_id: Some("jibran".to_string()),
            speaker_name: Some("Jibran".to_string()),
            is_me: true,
            score: Some(0.52),
            reason: "matched_owner".to_string(),
            latency_ms: 9.0,
            engine: "wespeaker_barge_in".to_string(),
        };
        *engine.utterance_owner_cache.lock().unwrap() = Some((7, verified_owner));
        // The same utterance hits sticky cache immediately.
        assert!(engine.cached_utterance_owner(7).unwrap().is_me);
        // A different utterance does NOT leak cached owner identity!
        assert!(engine.cached_utterance_owner(8).is_none());
        // Clear removes utterance 7 cleanly.
        engine.clear_utterance_owner_cache(Some(7));
        assert!(engine.cached_utterance_owner(7).is_none());
    }
}
