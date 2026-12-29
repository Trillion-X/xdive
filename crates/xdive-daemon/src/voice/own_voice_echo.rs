//! Daemon-wide TTS playback window & lexical/acoustic own-voice echo suppression.
//!
//! 100% DATA-driven from `tools/tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json`
//! (both dev repo path and staged bundle `Contents/Resources/brain/tools/tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json`).
//! Zero hardcoded thresholds or closed backend enums.

use crate::state::now_epoch_ms;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use crate::voice::speaker_gate::STICKY_OWNER_CACHE_SCORE;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant};

const EMBEDDED_ECHO_SUPPRESSION_JSON: &str = include_str!(
    "../../../../tools/tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json"
);

/// Room echo and sound still on its way to the speakers, after a line should be over.
const SURELY_SILENT_AFTER_MS: i64 = 1_000;
const RECENT_SPOKEN_WINDOW_MS: i64 = 15_000;
const RECENT_SPOKEN_MAX_ENTRIES: usize = 64;

const STOPWORDS: &[&str] = &[
    "a", "an", "and", "are", "as", "at", "be", "but", "by", "do", "for", "from", "had", "has",
    "have", "he", "her", "his", "i", "if", "in", "is", "it", "its", "me", "my", "no", "not", "of",
    "on", "or", "our", "she", "so", "that", "the", "their", "them", "there", "they", "this", "to",
    "up", "us", "was", "we", "were", "what", "when", "who", "will", "with", "you", "your",
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EchoBackendSpec {
    pub engine: String,
    pub capture_mechanism: String,
    pub platform: String,
    #[serde(default)]
    pub min_os_major: Option<u32>,
    #[serde(default)]
    pub min_os_minor: Option<u32>,
    #[serde(default)]
    pub reference_tap_mode: Option<String>,
    pub supports_full_duplex_barge_in: bool,
    #[serde(default)]
    pub erle_trusted_db: Option<f64>,
    #[serde(default)]
    pub aec_converged_min_ms: Option<u64>,
}

fn default_vqe_barge_in_confirm_ms() -> u64 {
    180
}
fn default_software_barge_in_confirm_ms() -> u64 {
    320
}
fn default_vqe_barge_in_margin_db() -> f64 {
    2.0
}
fn default_software_barge_in_margin_db() -> f64 {
    6.0
}
fn default_barge_in_dip_grace_ms() -> u64 {
    64
}
fn default_barge_in_word_gap_ms() -> u64 {
    600
}
fn default_barge_in_recheck_interval_ms() -> u64 {
    180
}
fn default_barge_in_min_owner_score() -> f64 {
    0.32
}
fn default_barge_in_is_theirs_at() -> f64 {
    0.36
}
fn default_barge_in_anybody_ms() -> u64 {
    400
}
fn default_own_voice_louder_by_db() -> f64 {
    10.0
}
fn default_own_voice_learn_ms() -> u64 {
    800
}
fn default_own_voice_follow() -> f64 {
    0.02
}
fn default_own_voice_unknown_db() -> f64 {
    -30.0
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EchoThresholds {
    pub speaker_active_rms_min: f64,
    pub speaker_ducking_ratio_suppress_max: f64,
    pub speaker_ducking_ratio_barge_in_min: f64,
    pub lexical_share_strict_when_vqe_active: f64,
    pub vqe_residual_suppression_db_min: f64,
    pub playback_overlap_grace_ms: u64,
    #[serde(default = "default_vqe_barge_in_confirm_ms")]
    pub vqe_barge_in_confirm_ms: u64,
    #[serde(default = "default_software_barge_in_confirm_ms")]
    pub software_barge_in_confirm_ms: u64,
    #[serde(default = "default_vqe_barge_in_margin_db")]
    pub vqe_barge_in_margin_db: f64,
    #[serde(default = "default_software_barge_in_margin_db")]
    pub software_barge_in_margin_db: f64,
    #[serde(default = "default_barge_in_dip_grace_ms")]
    pub barge_in_dip_grace_ms: u64,
    /// So long may the pause between two words be when the voice of the person is known.
    #[serde(default = "default_barge_in_word_gap_ms")]
    pub barge_in_word_gap_ms: u64,
    #[serde(default = "default_barge_in_recheck_interval_ms")]
    pub barge_in_recheck_interval_ms: u64,
    #[serde(default = "default_barge_in_min_owner_score")]
    pub barge_in_min_owner_score: f64,
    /// A second of somebody talking over xdive is a short sample, so the owner's voice counts from this close on. No stranger came closer than 0.352.
    #[serde(default = "default_barge_in_is_theirs_at")]
    pub barge_in_is_theirs_at: f64,
    /// Whoever talks clearly louder than xdive's own voice for this long silences it, whether their voice is known or not.
    #[serde(default = "default_barge_in_anybody_ms")]
    pub barge_in_anybody_ms: u64,
    /// Without a saved voice, how much louder than what is left of xdive's own voice a person has to be.
    #[serde(default = "default_own_voice_louder_by_db")]
    pub own_voice_louder_by_db: f64,
    /// How much of its own voice it has to hear in a reply to know how loud that is.
    #[serde(default = "default_own_voice_learn_ms")]
    pub own_voice_learn_ms: u64,
    /// How quickly that follows afterwards, for every 32 ms.
    #[serde(default = "default_own_voice_follow")]
    pub own_voice_follow: f64,
    /// Until it knows, a person has to be at least this loud.
    #[serde(default = "default_own_voice_unknown_db")]
    pub own_voice_unknown_db: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EchoDecisionSpec {
    pub is_echo: bool,
    pub action: String,
    pub allow_barge_in: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EchoSuppressionPolicy {
    pub schema_version: String,
    pub default_backend: String,
    pub backends: HashMap<String, EchoBackendSpec>,
    pub thresholds: EchoThresholds,
    pub decisions: HashMap<String, EchoDecisionSpec>,
    pub reasons: HashMap<String, String>,
    #[serde(skip)]
    pub loaded_from: Option<String>,
}

impl EchoSuppressionPolicy {
    /// Load `echo-suppression.json` from env override, staged app bundle, or dev repo roots,
    /// falling back to the exact compiled DATA JSON file so zero thresholds are ever hardcoded in Rust.
    pub fn load_from_roots(roots: &[PathBuf]) -> Self {
        let mut candidates: Vec<PathBuf> = Vec::new();
        if let Ok(env_path) = std::env::var("XDIVE_ECHO_SUPPRESSION_PATH") {
            let trimmed = env_path.trim();
            if !trimmed.is_empty() {
                candidates.push(PathBuf::from(trimmed));
            }
        }
        if let Ok(exe) = std::env::current_exe() {
            if let Some(macos_dir) = exe.parent() {
                if let Some(contents_dir) = macos_dir.parent() {
                    candidates.push(
                        contents_dir
                            .join("Resources/brain/tools/tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json"),
                    );
                }
            }
        }
        for root in roots {
            candidates.push(
                root.join("Contents/Resources/brain/tools/tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json"),
            );
            candidates.push(
                root.join("tools/tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json"),
            );
        }

        for path in candidates {
            if path.is_file() {
                if let Ok(raw) = fs::read_to_string(&path) {
                    if let Ok(mut parsed) = serde_json::from_str::<EchoSuppressionPolicy>(&raw) {
                        parsed.loaded_from = Some(path.display().to_string());
                        return parsed;
                    }
                }
            }
        }

        Self::load_from_json_str(EMBEDDED_ECHO_SUPPRESSION_JSON, "embedded:echo-suppression.json")
            .expect("embedded echo-suppression.json must be valid JSON")
    }

    pub fn load_from_path(path: &Path) -> Result<Self, String> {
        let raw = fs::read_to_string(path)
            .map_err(|e| format!("read {}: {e}", path.display()))?;
        Self::load_from_json_str(&raw, &path.display().to_string())
    }

    pub fn load_from_json_str(raw: &str, source: &str) -> Result<Self, String> {
        let mut parsed = serde_json::from_str::<EchoSuppressionPolicy>(raw)
            .map_err(|e| format!("parse {source}: {e}"))?;
        parsed.loaded_from = Some(source.to_string());
        Ok(parsed)
    }

    pub fn backend_spec(&self, backend_id: &str) -> Option<&EchoBackendSpec> {
        self.backends.get(backend_id)
    }

    pub fn decision_or_default(&self, key: &str) -> EchoDecisionSpec {
        if let Some(d) = self.decisions.get(key) {
            return d.clone();
        }
        if let Some(d) = self.decisions.get("accept_user_speech") {
            return d.clone();
        }
        EchoDecisionSpec {
            is_echo: key == "suppress_as_echo" || key == "flag_uncertain_residual",
            action: "accept_user_speech".to_string(),
            allow_barge_in: false,
        }
    }

    pub fn reason_or_key(&self, key: &str) -> String {
        self.reasons
            .get(key)
            .cloned()
            .unwrap_or_else(|| key.to_string())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpokenUtterance {
    pub started_ms: i64,
    pub ended_ms: i64,
    pub raw_text: String,
    pub tokens: Vec<String>,
    pub content_tokens: Vec<String>,
    /// Spoken in a copy of the owner's voice, which their voiceprint also matches.
    #[serde(default)]
    pub in_owners_voice: bool,
    local: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LexicalEchoMatch {
    pub rule: String,
    pub share: f64,
    pub matched_words: Vec<String>,
    pub source_text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EchoEvaluation {
    pub is_echo: bool,
    pub action: String,
    pub allow_barge_in: bool,
    pub reason: String,
    pub backend: String,
    pub supports_full_duplex_barge_in: bool,
    pub speaker_active: bool,
    pub lexical_match: Option<LexicalEchoMatch>,
}

struct TtsEchoInner {
    tts_started_ms: i64,
    tts_active_until_ms: i64,
    tts_last_ended_ms: i64,
    remote_until_ms: i64,
    active_vqe_backend: String,
    recent_spoken: VecDeque<SpokenUtterance>,
    /// Lines asked for and not yet reported done. How long a line lasts is a guess, and it can start late.
    lines_playing: usize,
    /// Until when the app plays what it has of a live voice.
    live_until_ms: i64,
    /// How often one of us began to talk after it was quiet, or after somebody had stopped us.
    began: u64,
    /// How loud a clip was that turned out to be xdive's own words, until the microphone was told.
    own_words_rms: Option<f64>,
}

/// Shared daemon-wide tracker of active Kokoro/TTS playback windows and recent spoken text.
/// Used across `voice/speaks_with.rs`, which says every line,
/// `audio_capture.rs`, and `session_ws.rs` so there is zero split-brain between TTS writers and mic readers.
pub struct TtsEchoTracker {
    policy: EchoSuppressionPolicy,
    inner: Mutex<TtsEchoInner>,
    /// When a person was last heard in the middle of a thought.
    a_person_talked: Mutex<Option<Instant>>,
    /// The same, and it stays when they have stopped.
    last_talked: Mutex<Option<Instant>>,
    /// When sound last came from the microphone.
    microphone_heard: Mutex<Option<Instant>>,
    /// Whoever has it speaks.
    mouth: Mutex<()>,
    waiting: std::sync::atomic::AtomicUsize,
}

impl TtsEchoTracker {
    /// With every piece of sound from the microphone: whether a person is in the middle of a thought.
    pub fn a_person_talks(&self, talks: bool) {
        *self.microphone_heard.lock().unwrap_or_else(|e| e.into_inner()) = Some(Instant::now());
        *self.a_person_talked.lock().unwrap_or_else(|e| e.into_inner()) = talks.then(Instant::now);
        if talks { *self.last_talked.lock().unwrap_or_else(|e| e.into_inner()) = Some(Instant::now()); }
    }

    /// One voice at a time: whoever has something to say waits for the line before it. Two at once, and when the first was over, talking
    /// over the second didn't stop it.
    pub fn takes_its_turn(&self) -> MutexGuard<'_, ()> {
        self.playback_turn().0
    }

    pub fn queued_lines(&self) -> usize {
        self.waiting.load(std::sync::atomic::Ordering::Acquire)
    }

    pub(crate) fn playback_turn(&self) -> (MutexGuard<'_, ()>, bool) {
        let (turn, waited) = match self.mouth.try_lock() {
            Ok(turn) => (turn, false),
            Err(_) => {
                use std::sync::atomic::Ordering;
                self.waiting.fetch_add(1, Ordering::Release);
                let turn = self.mouth.lock().unwrap_or_else(|e| e.into_inner());
                self.waiting.fetch_sub(1, Ordering::Release);
                (turn, true)
            }
        };
        let waited = waited || self.somebody_talks();
        self.wait_until_nobody_talks();
        (turn, waited)
    }

    /// Nobody talks over a person: whoever has something to say waits until their thought is over.
    pub fn wait_until_nobody_talks(&self) {
        let until = Instant::now() + Duration::from_secs(300);
        while self.somebody_talks() && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    /// Whoever had to wait while a person talked waits for their words as well. They come a moment after the thought is over and may make old
    /// what is still to be said. It ends when `they_are_there`, and at the latest two seconds after the person stopped: a cough brings no words.
    pub fn waits_for_their_words(&self, since: Instant, they_are_there: impl Fn() -> bool) {
        let talked = || *self.last_talked.lock().unwrap_or_else(|e| e.into_inner());
        while !they_are_there() && talked().is_some_and(|at| at > since && at.elapsed() < Duration::from_secs(2)) {
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// What was heard last brought no words, so nobody waits for them any longer.
    pub fn no_words_came(&self) {
        *self.last_talked.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    /// While a microphone is open through its echo filter, macOS turns down whatever other programs play, and our voices come from one.
    /// Without the filter, as with AirPods, it turns nobody down.
    pub fn macos_turns_us_down(&self) -> bool {
        let is_open = self.microphone_heard.lock().unwrap_or_else(|e| e.into_inner()).is_some_and(|at| at.elapsed() < Duration::from_secs(1));
        is_open && self.vqe_backend() == "voice-processing-io"
    }

    /// Whether a person is in the middle of a thought.
    pub fn somebody_talks(&self) -> bool {
        self.a_person_talked.lock().unwrap_or_else(|e| e.into_inner()).is_some_and(|at| at.elapsed() < Duration::from_millis(500))
    }

    pub fn from_roots(roots: &[PathBuf]) -> Self {
        Self::with_policy(EchoSuppressionPolicy::load_from_roots(roots))
    }

    pub fn with_policy(policy: EchoSuppressionPolicy) -> Self {
        // Default safely to a non-full-duplex fallback backend from the DATA table until
        // the client reports active hardware VPIO/LocalVQE in `session.create` or `client.state`.
        let initial_backend = policy
            .backends
            .iter()
            .find(|(_, spec)| !spec.supports_full_duplex_barge_in)
            .map(|(k, _)| k.clone())
            .unwrap_or_else(|| policy.default_backend.clone());
        Self {
            policy,
            a_person_talked: Mutex::default(),
            last_talked: Mutex::default(),
            microphone_heard: Mutex::default(),
            mouth: Mutex::default(),
            waiting: Default::default(),
            inner: Mutex::new(TtsEchoInner {
                tts_started_ms: 0,
                tts_active_until_ms: 0,
                tts_last_ended_ms: 0,
                remote_until_ms: 0,
                active_vqe_backend: initial_backend,
                recent_spoken: VecDeque::with_capacity(RECENT_SPOKEN_MAX_ENTRIES),
                lines_playing: 0,
                live_until_ms: 0,
                began: 0,
                own_words_rms: None,
            }),
        }
    }

    pub fn policy(&self) -> &EchoSuppressionPolicy {
        &self.policy
    }

    pub fn set_vqe_backend(&self, backend: &str) {
        let trimmed = backend.trim();
        if trimmed.is_empty() {
            return;
        }
        if let Ok(mut g) = self.inner.lock() {
            g.active_vqe_backend = trimmed.to_string();
        }
    }

    pub fn vqe_backend(&self) -> String {
        self.inner
            .lock()
            .map(|g| g.active_vqe_backend.clone())
            .unwrap_or_else(|_| self.policy.default_backend.clone())
    }

    pub fn backend_supports_full_duplex_barge_in(&self) -> bool {
        let backend = self.vqe_backend();
        self.policy
            .backend_spec(&backend)
            .map(|spec| spec.supports_full_duplex_barge_in)
            .unwrap_or(false)
    }

    /// Estimate natural Kokoro/TTS spoken playback duration in milliseconds from text + speech rate.
    pub fn estimate_duration_ms(text: &str, rate: Option<f64>) -> u64 {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return 0;
        }
        let speed = rate
            .filter(|r| r.is_finite() && *r > 0.25 && *r <= 2.5)
            .unwrap_or(1.0);
        let word_count = trimmed.split_whitespace().count();
        let char_count = trimmed.chars().count();
        let by_chars = ((char_count as f64) * 72.0 / speed) as u64;
        let by_words = ((word_count as f64) * 380.0 / speed) as u64;
        // Include 320 ms audio queue/speaker startup tail so playback never outruns the guard window.
        by_chars.max(by_words).max(750) + 320
    }

    /// Register that TTS playback started (or queued another clause) right now.
    pub fn mark_tts_started(&self, text: &str, est_duration_ms: u64) {
        self.mark_tts_started_at(now_epoch_ms(), text, est_duration_ms);
    }

    /// The same, for a line whose voice is known.
    pub fn mark_tts_started_in_voice(&self, voice: &str, text: &str, est_duration_ms: u64) {
        self.mark_started(now_epoch_ms(), text, est_duration_ms, is_owners_voice(voice), true);
    }

    pub fn mark_tts_started_at(&self, now_ms: i64, text: &str, est_duration_ms: u64) {
        self.mark_started(now_ms, text, est_duration_ms, false, true);
    }

    pub(crate) fn mark_remote_tts(&self, voice: &str, text: &str) {
        self.mark_started(now_epoch_ms(), text, Self::estimate_duration_ms(text, None), is_owners_voice(voice), false);
    }

    fn mark_started(&self, now_ms: i64, text: &str, est_duration_ms: u64, in_owners_voice: bool, local: bool) {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return;
        }
        let tokens = words_of(trimmed);
        let content_tokens = content_words_of(trimmed);
        let dur_ms = est_duration_ms.max(400) as i64;
        if let Ok(mut g) = self.inner.lock() {
            let ended_ms = if local {
                let end = now_ms.max(g.tts_active_until_ms) + dur_ms;
                if g.tts_active_until_ms <= now_ms {
                    g.tts_started_ms = now_ms;
                    g.began += 1;
                }
                g.tts_active_until_ms = end;
                g.tts_last_ended_ms = end;
                g.lines_playing += 1;
                end
            } else {
                let end = now_ms + dur_ms;
                g.remote_until_ms = g.remote_until_ms.max(end);
                end
            };
            prune_old_spoken(&mut g, now_ms);
            if g.recent_spoken.len() >= RECENT_SPOKEN_MAX_ENTRIES {
                g.recent_spoken.pop_front();
            }
            g.recent_spoken.push_back(SpokenUtterance {
                started_ms: now_ms,
                ended_ms,
                raw_text: trimmed.to_string(),
                tokens,
                content_tokens,
                in_owners_voice,
                local,
            });
        }
    }

    /// Mark active TTS playback stopped immediately (retaining recent spoken text for lexical tail echo).
    pub fn mark_tts_stopped(&self) {
        self.mark_tts_stopped_at(now_epoch_ms());
    }

    pub fn mark_tts_stopped_at(&self, now_ms: i64) {
        if let Ok(mut g) = self.inner.lock() {
            if g.tts_active_until_ms > now_ms {
                g.tts_active_until_ms = now_ms;
            }
            g.tts_last_ended_ms = now_ms;
            let playing = g.lines_playing;
            for line in g.recent_spoken.iter_mut().rev().filter(|line| line.local).take(playing) {
                line.ended_ms = line.ended_ms.max(now_ms);
            }
            g.lines_playing = playing.saturating_sub(1);
        }
    }

    /// Sound of a live voice is on its way to the app, which plays it after what it already has.
    pub fn a_live_voice_sounds(&self, ms: u64) {
        if let Ok(mut g) = self.inner.lock() {
            let now_ms = now_epoch_ms();
            g.began += u64::from(g.live_until_ms <= now_ms);
            g.live_until_ms = g.live_until_ms.max(now_ms) + ms as i64;
        }
    }

    /// Tells one answer from the next, also when there's no quiet between them.
    pub fn began(&self) -> u64 {
        self.inner.lock().map_or(0, |g| g.began)
    }

    /// The app has thrown away what it still had of the live voices.
    pub fn the_live_voices_stopped(&self) {
        if let Ok(mut g) = self.inner.lock() {
            g.live_until_ms = g.live_until_ms.min(now_epoch_ms());
        }
    }

    /// Whether anything of ours can be heard: a line that is read out, or a live voice.
    pub fn is_playing_or_grace(&self) -> bool {
        let grace = self.policy.thresholds.playback_overlap_grace_ms as i64;
        self.says_a_line_or_grace() || self.inner.lock().is_ok_and(|g| now_epoch_ms() <= g.live_until_ms + grace)
    }

    /// True while a line is read out or within `playback_overlap_grace_ms` from `echo-suppression.json`.
    pub fn says_a_line_or_grace(&self) -> bool {
        // "3,776" is four letters and takes two seconds, so a line can last longer than its letters say.
        self.inner.lock().is_ok_and(|g| g.lines_playing > 0) || self.is_playing_or_grace_at(now_epoch_ms())
    }

    pub fn is_playing_or_grace_at(&self, now_ms: i64) -> bool {
        let grace = self.policy.thresholds.playback_overlap_grace_ms as i64;
        self.inner
            .lock()
            .map(|g| {
                let until = g.tts_active_until_ms.max(g.remote_until_ms);
                until > 0 && now_ms <= until + grace
            })
            .unwrap_or(false)
    }

    /// True if TTS finished recently enough (within 15s) to still have acoustic/STT tail echo.
    pub fn has_recent_spoken(&self) -> bool {
        self.has_recent_spoken_at(now_epoch_ms())
    }

    pub fn has_recent_spoken_at(&self, now_ms: i64) -> bool {
        self.inner
            .lock()
            .map(|g| {
                g.recent_spoken
                    .iter()
                    .any(|u| u.ended_ms + RECENT_SPOKEN_WINDOW_MS >= now_ms)
            })
            .unwrap_or(false)
    }

    /// A clip as loud as `rms` had xdive's own words in it. The next reply starts with that, so a mistake isn't made twice.
    pub fn heard_own_words(&self, rms: f64) {
        if let Ok(mut g) = self.inner.lock() {
            g.own_words_rms = Some(rms);
        }
    }

    /// How loud they were, said once. From then on every reply can show that it's different now.
    pub fn take_own_words(&self) -> Option<f64> {
        self.inner.lock().ok()?.own_words_rms.take()
    }

    /// Whether a clip is the owner speaking, so its words are theirs even when the last reply used the same ones.
    /// Not when a recent line was spoken in a copy of their voice: then its echo matches the voiceprint too.
    pub fn is_owner_speaking(&self, voiceprint_matched: bool, score: Option<f64>) -> bool {
        voiceprint_matched
            && score.is_some_and(|s| s >= STICKY_OWNER_CACHE_SCORE)
            && !self.spoke_in_owners_voice_at(now_epoch_ms())
    }

    /// Whether a clip that is `clip_ms` long and ended just now began after xdive had surely finished speaking.
    /// An echo cannot begin that late, so its words are a person's even when xdive said the same ones.
    /// Uses the longest each line could have lasted, not when it was reported done, so xdive never answers itself.
    pub fn began_after_speaking(&self, clip_ms: u64) -> bool {
        self.began_after_speaking_at(now_epoch_ms(), clip_ms)
    }

    fn began_after_speaking_at(&self, now_ms: i64, clip_ms: u64) -> bool {
        let began = now_ms - clip_ms as i64;
        self.inner
            .lock()
            .map(|g| g.lines_playing == 0 && g.recent_spoken.iter().all(|u| began > u.ended_ms + SURELY_SILENT_AFTER_MS))
            .unwrap_or(false)
    }

    /// Whether what comes back out of the loudspeaker can sound like the owner.
    pub fn spoke_in_owners_voice(&self) -> bool {
        self.spoke_in_owners_voice_at(now_epoch_ms())
    }

    fn spoke_in_owners_voice_at(&self, now_ms: i64) -> bool {
        self.inner
            .lock()
            .map(|g| {
                g.recent_spoken
                    .iter()
                    .any(|u| u.in_owners_voice && u.ended_ms + RECENT_SPOKEN_WINDOW_MS >= now_ms)
            })
            .unwrap_or(true)
    }

    /// Check if `transcript` lexically echoes anything spoken by TTS in the last 15s.
    /// Includes contiguous word runs, content-word overlap, and short 1–3 word prefixes when
    /// captured during or within `playback_overlap_grace_ms` of TTS playback.
    pub fn is_lexical_echo(
        &self,
        transcript: &str,
        captured_during_tts: bool,
    ) -> Option<LexicalEchoMatch> {
        self.is_lexical_echo_at(now_epoch_ms(), transcript, captured_during_tts)
    }

    pub fn is_lexical_echo_at(
        &self,
        now_ms: i64,
        transcript: &str,
        captured_during_tts: bool,
    ) -> Option<LexicalEchoMatch> {
        let heard = words_of(transcript);
        if heard.is_empty() {
            return None;
        }

        let grace = self.policy.thresholds.playback_overlap_grace_ms as i64;
        let (recent, within_grace_or_tail): (Vec<SpokenUtterance>, bool) = {
            let mut g = self.inner.lock().ok()?;
            prune_old_spoken(&mut g, now_ms);
            let until = g.tts_active_until_ms.max(g.remote_until_ms);
            let active = until > 0 && now_ms <= until + grace;
            // Allow a small STT pipeline latency margin (1500 ms) after TTS end when matching short fragments.
            let last = g.tts_last_ended_ms.max(g.remote_until_ms);
            let near_tail = last > 0 && now_ms <= last + grace + 1500;
            (
                g.recent_spoken.iter().cloned().collect(),
                captured_during_tts || active || near_tail,
            )
        };

        if recent.is_empty() {
            return None;
        }

        // Rule 1: Short 1–3 word fragment captured during or immediately after TTS playback
        // (catches cut-off Kokoro echoes like "Checking", "Hey your", "Got it").
        if within_grace_or_tail && heard.len() <= 3 {
            if heard.len() == 1 {
                let w = &heard[0];
                for u in recent.iter().rev() {
                    let in_prefix = u.tokens.iter().take(4).any(|t| t == w);
                    let in_content = w.chars().count() >= 3 && u.content_tokens.iter().any(|t| t == w);
                    if in_prefix || in_content {
                        return Some(LexicalEchoMatch {
                            rule: "short_tts_prefix".to_string(),
                            share: 1.0,
                            matched_words: vec![w.clone()],
                            source_text: u.raw_text.clone(),
                        });
                    }
                }
            } else {
                // 2–3 word fragment: match against union of recent spoken tokens or prefix/bigram of any recent utterance.
                let mut union_tokens: HashSet<&str> = HashSet::new();
                let mut union_bigrams: HashSet<String> = HashSet::new();
                for u in &recent {
                    for t in &u.tokens {
                        union_tokens.insert(t.as_str());
                    }
                    for pair in u.tokens.windows(2) {
                        union_bigrams.insert(format!("{} {}", pair[0], pair[1]));
                    }
                }
                let matched: Vec<String> = heard
                    .iter()
                    .filter(|w| union_tokens.contains(w.as_str()))
                    .cloned()
                    .collect();
                let share = (matched.len() as f64) / (heard.len() as f64);
                let has_bigram = heard
                    .windows(2)
                    .any(|p| union_bigrams.contains(&format!("{} {}", p[0], p[1])));
                let has_prefix_match = recent
                    .iter()
                    .rev()
                    .any(|u| u.tokens.first() == heard.first());
                let has_content_match = matched
                    .iter()
                    .any(|w| w.chars().count() >= 4 && !is_stopword(w));

                if share >= 0.66 || has_bigram || (share >= 0.5 && (has_prefix_match || has_content_match)) {
                    let source_text = recent
                        .iter()
                        .rev()
                        .find(|u| matched.iter().any(|m| u.tokens.contains(m)))
                        .map(|u| u.raw_text.clone())
                        .unwrap_or_else(|| recent.back_or_last_text());
                    return Some(LexicalEchoMatch {
                        rule: if has_bigram {
                            "runs".to_string()
                        } else {
                            "short_tts_prefix".to_string()
                        },
                        share,
                        matched_words: matched,
                        source_text,
                    });
                }
            }
        }

        // Rule 2: Contiguous word runs (`runs`, matching `heard-echo.mjs::runsEcho`) over the union of recent spoken utterances.
        let min_words_for_runs = if within_grace_or_tail { 2 } else { 3 };
        if heard.len() >= min_words_for_runs {
            let gram = 2usize;
            let heard_runs: Vec<String> = heard
                .windows(gram)
                .map(|w| format!("{} {}", w[0], w[1]))
                .collect();
            if !heard_runs.is_empty() {
                let mut owners: HashMap<String, Vec<usize>> = HashMap::new();
                for (idx, u) in recent.iter().enumerate() {
                    for w in u.tokens.windows(gram) {
                        owners
                            .entry(format!("{} {}", w[0], w[1]))
                            .or_default()
                            .push(idx);
                    }
                }
                let mut matched_places: Vec<usize> = Vec::new();
                let mut credit: HashMap<usize, usize> = HashMap::new();
                for (place, run) in heard_runs.iter().enumerate() {
                    if let Some(indices) = owners.get(run) {
                        matched_places.push(place);
                        for &idx in indices {
                            *credit.entry(idx).or_insert(0) += 1;
                        }
                    }
                }
                let share = (matched_places.len() as f64) / (heard_runs.len() as f64);
                let run_threshold = if within_grace_or_tail { 0.45 } else { 0.55 };
                if !matched_places.is_empty() && share >= run_threshold {
                    let best_idx = credit
                        .into_iter()
                        .max_by_key(|&(_, count)| count)
                        .map(|(idx, _)| idx)
                        .unwrap_or(recent.len() - 1);
                    let mut in_run = HashSet::new();
                    for place in matched_places {
                        for step in 0..gram {
                            in_run.insert(place + step);
                        }
                    }
                    let matched_words: Vec<String> = heard
                        .iter()
                        .enumerate()
                        .filter(|(i, _)| in_run.contains(i))
                        .map(|(_, w)| w.clone())
                        .collect();
                    return Some(LexicalEchoMatch {
                        rule: "runs".to_string(),
                        share,
                        matched_words,
                        source_text: recent[best_idx].raw_text.clone(),
                    });
                }
            }
        }

        // Rule 3: Content-word overlap (`words`, matching `heard-echo.mjs::wordsEcho`) against a single recent spoken utterance.
        let heard_content = content_words_of(transcript);
        let min_content = if within_grace_or_tail { 1 } else { 2 };
        if heard_content.len() >= min_content {
            let mut best: Option<(usize, Vec<String>)> = None;
            for (idx, u) in recent.iter().enumerate() {
                let have: HashSet<&str> = u.content_tokens.iter().map(String::as_str).collect();
                let found: Vec<String> = heard_content
                    .iter()
                    .filter(|w| have.contains(w.as_str()))
                    .cloned()
                    .collect();
                if best
                    .as_ref()
                    .map(|(_, prev)| found.len() > prev.len())
                    .unwrap_or(true)
                {
                    best = Some((idx, found));
                }
            }
            if let Some((best_idx, found)) = best {
                let min_found = if within_grace_or_tail { 1 } else { 2 };
                let share = (found.len() as f64) / (heard_content.len() as f64);
                let word_share_min = if within_grace_or_tail { 0.50 } else { 0.65 };
                if found.len() >= min_found && share >= word_share_min {
                    return Some(LexicalEchoMatch {
                        rule: "words".to_string(),
                        share,
                        matched_words: found,
                        source_text: recent[best_idx].raw_text.clone(),
                    });
                }
            }
        }

        None
    }

    /// Evaluate combined lexical + acoustic echo suppression strictly from `echo-suppression.json`.
    pub fn evaluate_transcript(
        &self,
        transcript: &str,
        captured_during_tts: bool,
        mic_rms: Option<f64>,
        speaker_rms: Option<f64>,
    ) -> EchoEvaluation {
        self.evaluate_transcript_at(
            now_epoch_ms(),
            transcript,
            captured_during_tts,
            mic_rms,
            speaker_rms,
        )
    }

    pub fn evaluate_transcript_at(
        &self,
        now_ms: i64,
        transcript: &str,
        captured_during_tts: bool,
        mic_rms: Option<f64>,
        speaker_rms: Option<f64>,
    ) -> EchoEvaluation {
        let backend = self.vqe_backend();
        let backend_spec = self.policy.backend_spec(&backend);
        let strong_vqe = backend_spec
            .map(|b| b.supports_full_duplex_barge_in)
            .unwrap_or(false);
        let thresholds = &self.policy.thresholds;

        let speaker_active = captured_during_tts
            || self.is_playing_or_grace_at(now_ms)
            || speaker_rms
                .map(|r| r >= thresholds.speaker_active_rms_min)
                .unwrap_or(false);

        let ducking_ratio = match (mic_rms, speaker_rms) {
            (Some(m), Some(s)) if m.is_finite() && s.is_finite() && s > 0.0 => Some(m / s),
            _ => None,
        };
        let barge_in_ratio_met = ducking_ratio
            .map(|r| r >= thresholds.speaker_ducking_ratio_barge_in_min)
            .unwrap_or(false);
        let echo_ratio_met = ducking_ratio
            .map(|r| r <= thresholds.speaker_ducking_ratio_suppress_max)
            .unwrap_or(false);

        let lexical = self.is_lexical_echo_at(now_ms, transcript, captured_during_tts);

        let (decision_key, reason_key) = if let Some(ref lex) = lexical {
            let vqe_clear_mic_energy = ducking_ratio.is_none()
                && mic_rms
                    .map(|m| m.is_finite() && m >= thresholds.speaker_active_rms_min)
                    .unwrap_or(false);
            if strong_vqe
                && (barge_in_ratio_met || vqe_clear_mic_energy)
                && lex.share < thresholds.lexical_share_strict_when_vqe_active
            {
                (
                    "allow_human_barge_in",
                    "lexical_suppressed_by_high_energy_barge_in",
                )
            } else if strong_vqe {
                ("suppress_as_echo", "lexical_match_through_vqe_residual")
            } else if speaker_active {
                ("suppress_as_echo", "lexical_match_with_active_speaker")
            } else {
                ("suppress_as_echo", "lexical_match_confirmed")
            }
        } else if speaker_active {
            if strong_vqe {
                (
                    "allow_human_barge_in",
                    "acoustic_vqe_active_human_barge_in",
                )
            } else if barge_in_ratio_met {
                (
                    "allow_human_barge_in",
                    "acoustic_barge_in_above_ducking_ratio",
                )
            } else if echo_ratio_met {
                (
                    "flag_uncertain_residual",
                    "acoustic_speaker_dominated_no_vqe",
                )
            } else {
                ("accept_user_speech", "no_echo_detected")
            }
        } else {
            ("accept_user_speech", "no_echo_detected")
        };

        let dec = self.policy.decision_or_default(decision_key);
        let reason = self.policy.reason_or_key(reason_key);

        EchoEvaluation {
            is_echo: dec.is_echo,
            action: dec.action,
            allow_barge_in: dec.allow_barge_in,
            reason,
            backend,
            supports_full_duplex_barge_in: strong_vqe,
            speaker_active,
            lexical_match: lexical,
        }
    }

    pub fn diagnostics_json(&self) -> Value {
        let now_ms = now_epoch_ms();
        let backend = self.vqe_backend();
        let recent_count = self
            .inner
            .lock()
            .map(|g| {
                g.recent_spoken
                    .iter()
                    .filter(|u| u.ended_ms + RECENT_SPOKEN_WINDOW_MS >= now_ms)
                    .count()
            })
            .unwrap_or(0);
        json!({
            "schema_version": self.policy.schema_version,
            "loaded_from": self.policy.loaded_from,
            "vqe_backend": backend,
            "supports_full_duplex_barge_in": self.backend_supports_full_duplex_barge_in(),
            "tts_playing_or_grace": self.is_playing_or_grace_at(now_ms),
            "recent_spoken_count": recent_count,
            "playback_overlap_grace_ms": self.policy.thresholds.playback_overlap_grace_ms,
            "speaker_ducking_ratio_barge_in_min": self.policy.thresholds.speaker_ducking_ratio_barge_in_min,
            "lexical_share_strict_when_vqe_active": self.policy.thresholds.lexical_share_strict_when_vqe_active,
            "vqe_barge_in_confirm_ms": self.policy.thresholds.vqe_barge_in_confirm_ms,
            "vqe_barge_in_margin_db": self.policy.thresholds.vqe_barge_in_margin_db,
            "barge_in_min_owner_score": self.policy.thresholds.barge_in_min_owner_score,
        })
    }
}

trait LastTextExt {
    fn back_or_last_text(&self) -> String;
}

impl LastTextExt for Vec<SpokenUtterance> {
    fn back_or_last_text(&self) -> String {
        self.last()
            .map(|u| u.raw_text.clone())
            .unwrap_or_default()
    }
}

fn prune_old_spoken(spoken: &mut TtsEchoInner, now_ms: i64) {
    let is_old = |line: &SpokenUtterance| line.ended_ms + RECENT_SPOKEN_WINDOW_MS < now_ms;
    while spoken.lines_playing == 0 && spoken.recent_spoken.front().is_some_and(is_old) {
        spoken.recent_spoken.pop_front();
    }
}

fn is_stopword(word: &str) -> bool {
    STOPWORDS.binary_search(&word).is_ok()
}

/// Tokenize text matching `heard-echo.mjs::wordsOf`:
/// lowercase Unicode alphanumeric runs, omitting any token containing an ASCII digit.
/// `generate-speech` names a copy of the owner's own voice `record:voice:own-…`.
fn is_owners_voice(voice: &str) -> bool {
    voice.trim().starts_with("record:voice:own-")
}

pub fn words_of(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in text.chars() {
        if ch.is_alphanumeric() {
            for lc in ch.to_lowercase() {
                cur.push(lc);
            }
        } else if !cur.is_empty() {
            if !cur.chars().any(|c| c.is_ascii_digit()) {
                out.push(std::mem::take(&mut cur));
            } else {
                cur.clear();
            }
        }
    }
    if !cur.is_empty() && !cur.chars().any(|c| c.is_ascii_digit()) {
        out.push(cur);
    }
    out
}

/// Unique content words (length >= 3, not a stopword, no digits).
pub fn content_words_of(text: &str) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for w in words_of(text) {
        if w.chars().count() >= 3 && !is_stopword(&w) && seen.insert(w.clone()) {
            out.push(w);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn repo_roots() -> Vec<PathBuf> {
        let root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .unwrap()
            .parent()
            .unwrap()
            .to_path_buf();
        vec![root]
    }

    #[test]
    fn loads_echo_suppression_json_as_data_with_zero_hardcoded_thresholds() {
        let policy = EchoSuppressionPolicy::load_from_roots(&repo_roots());
        assert_eq!(policy.schema_version, "1.0.0");
        assert!(
            policy
                .loaded_from
                .as_deref()
                .unwrap_or("")
                .ends_with("echo-suppression.json"),
            "expected disk load of echo-suppression.json, got {:?}",
            policy.loaded_from
        );
        assert_eq!(policy.thresholds.playback_overlap_grace_ms, 250);
        assert!((policy.thresholds.speaker_ducking_ratio_barge_in_min - 1.35).abs() < 1e-9);
        assert!((policy.thresholds.lexical_share_strict_when_vqe_active - 0.85).abs() < 1e-9);
        assert!(policy
            .backend_spec("voice-processing-io")
            .unwrap()
            .supports_full_duplex_barge_in);
        assert!(!policy
            .backend_spec("software-ducking-only")
            .unwrap()
            .supports_full_duplex_barge_in);
        // Custom override JSON proves zero hardcoded thresholds or closed backend enums:
        let custom_json = r#"{
            "schema_version": "2.0.0",
            "default_backend": "custom-future-aec",
            "backends": {
                "custom-future-aec": {
                    "engine": "CustomAEC",
                    "capture_mechanism": "future-tap",
                    "platform": "any",
                    "supports_full_duplex_barge_in": true
                }
            },
            "thresholds": {
                "speaker_active_rms_min": 0.02,
                "speaker_ducking_ratio_suppress_max": 0.4,
                "speaker_ducking_ratio_barge_in_min": 1.8,
                "lexical_share_strict_when_vqe_active": 0.9,
                "vqe_residual_suppression_db_min": 15.0,
                "playback_overlap_grace_ms": 600
            },
            "decisions": {
                "suppress_as_echo": { "is_echo": true, "action": "retain_as_generated_context", "allow_barge_in": false },
                "accept_user_speech": { "is_echo": false, "action": "accept_user_speech", "allow_barge_in": false }
            },
            "reasons": {
                "lexical_match_through_vqe_residual": "custom-reason"
            }
        }"#;
        let custom = EchoSuppressionPolicy::load_from_json_str(custom_json, "test").unwrap();
        let tracker = TtsEchoTracker::with_policy(custom);
        tracker.set_vqe_backend("custom-future-aec");
        assert!(tracker.backend_supports_full_duplex_barge_in());
        assert_eq!(tracker.policy().thresholds.playback_overlap_grace_ms, 600);
        tracker.mark_tts_started_at(10_000, "Testing custom backend", 1_000);
        assert!(tracker.is_playing_or_grace_at(11_550)); // within 600ms custom grace
        assert!(!tracker.is_playing_or_grace_at(11_650)); // past 600ms custom grace
    }

    #[test]
    fn short_kokoro_echo_during_tts_is_rejected_while_genuine_user_speech_passes() {
        let tracker = TtsEchoTracker::from_roots(&repo_roots());
        tracker.set_vqe_backend("software-ducking-only");
        tracker.mark_tts_started_at(
            100_000,
            "Checking on your idle teammates right now.",
            2_500,
        );
        assert!(tracker.is_playing_or_grace_at(100_400));
        assert!(tracker.is_playing_or_grace_at(102_700)); // within 250ms grace
        assert!(!tracker.is_playing_or_grace_at(102_800));

        // 1-word cut-off Kokoro echo: "Checking"
        let eval1 = tracker.evaluate_transcript_at(100_600, "Checking", true, Some(0.03), Some(0.05));
        assert!(eval1.is_echo, "expected 'Checking' during TTS to be echo: {eval1:?}");
        assert_eq!(eval1.action, "retain_as_generated_context");

        // 2-word cut-off Kokoro echo: "Hey your"
        tracker.mark_tts_started_at(103_000, "Hey, your build is green and deployed.", 2_200);
        let eval2 = tracker.evaluate_transcript_at(103_500, "Hey your", true, Some(0.02), Some(0.05));
        assert!(eval2.is_echo, "expected 'Hey your' during TTS to be echo: {eval2:?}");

        // Genuine unrelated user speech outside TTS window passes cleanly!
        let eval_user = tracker.evaluate_transcript_at(
            106_500,
            "Open my calendar and show tomorrow's meetings",
            false,
            Some(0.08),
            None,
        );
        assert!(!eval_user.is_echo, "genuine user speech must NOT be flagged as echo: {eval_user:?}");
        assert_eq!(eval_user.action, "accept_as_user_speech");

        // Under hardware VPIO AEC (`voice-processing-io`), owner barge-in with normal speaking RMS
        // and incidental word overlap (< 0.85) is admitted, while exact Kokoro self-echo (>= 0.85) is still blocked!
        tracker.set_vqe_backend("voice-processing-io");
        tracker.mark_tts_started_at(
            200_000,
            "Your calendar shows three meetings this afternoon starting with design review.",
            4_000,
        );
        let vqe_echo = tracker.evaluate_transcript_at(
            200_600,
            "Your calendar shows three meetings",
            true,
            Some(0.04),
            None,
        );
        assert!(vqe_echo.is_echo, "exact Kokoro echo under VPIO must remain suppressed: {vqe_echo:?}");

        let vqe_barge_in = tracker.evaluate_transcript_at(
            200_800,
            "Wait stop, cancel the calendar review and open Slack",
            true,
            Some(0.05),
            None,
        );
        assert!(
            !vqe_barge_in.is_echo && vqe_barge_in.allow_barge_in,
            "genuine owner interruption under VPIO with incidental word overlap must be admitted: {vqe_barge_in:?}"
        );
    }

    #[test]
    fn words_that_begin_well_after_xdive_spoke_are_not_its_echo() {
        let t = TtsEchoTracker::from_roots(&[]);
        t.mark_tts_started_at(10_000, "Can you read the screen?", 2_000); // over by 12 s at the latest
        t.mark_tts_stopped_at(11_000); // reported done early: not trusted
        assert!(!t.began_after_speaking_at(13_500, 1_500), "began at 12 s");
        assert!(!t.began_after_speaking_at(14_000, 3_000), "began while it spoke");
        assert!(t.began_after_speaking_at(15_000, 1_500), "began at 13.5 s");
        t.mark_tts_started_at(15_200, "Yes.", 700);
        assert!(!t.began_after_speaking_at(15_300, 1_500), "it has begun another line");
    }

    /// The voice can start late: its first line on a new computer waits for the voice to load.
    #[test]
    fn macos_turns_us_down_while_it_hears_through_its_echo_filter() {
        let t = TtsEchoTracker::from_roots(&[]);
        t.set_vqe_backend("voice-processing-io");
        assert!(!t.macos_turns_us_down(), "nothing is heard yet");
        t.a_person_talks(false);
        assert!(t.macos_turns_us_down() && !t.somebody_talks());
        t.set_vqe_backend("software-ducking-only");
        assert!(!t.macos_turns_us_down(), "heard without the filter");
    }

    #[test]
    fn a_line_that_starts_late_is_still_its_own_echo() {
        let t = TtsEchoTracker::from_roots(&[]);
        t.mark_tts_started_at(10_000, "Sure. Can you read the screen?", 2_000); // over by 12 s, if it began at once
        assert!(!t.began_after_speaking_at(20_000, 2_000), "it is still speaking");
        assert!(t.is_lexical_echo_at(29_000, "Can you read the screen?", false).is_some(), "it forgot what it is saying");
        t.mark_tts_stopped_at(30_000);
        assert!(!t.began_after_speaking_at(30_400, 1_500), "began while it spoke");
        assert!(t.is_lexical_echo_at(30_400, "Can you read the screen?", false).is_some());
        assert!(t.began_after_speaking_at(33_000, 1_500), "began after it was done");

        // Two lines in a row: the first one's end is not the end of both.
        t.mark_tts_started_at(40_000, "One moment.", 800);
        t.mark_tts_started_at(40_100, "Here it is.", 800);
        t.mark_tts_stopped_at(45_000);
        assert!(!t.began_after_speaking_at(48_000, 1_000), "the second line is still to come");
        t.mark_tts_stopped_at(49_000);
        assert!(t.began_after_speaking_at(52_000, 1_000));
    }

    #[test]
    fn a_repeated_question_is_the_owners_unless_xdive_spoke_in_their_voice() {
        let line = "Yes, I can see the screen. Tell me what to read first.";
        let other = TtsEchoTracker::from_roots(&[]);
        other.mark_tts_started_in_voice("record:voice:clive", line, 2_000);
        assert!(other.is_owner_speaking(true, Some(0.92)));
        assert!(!other.is_owner_speaking(true, None), "let through without a voiceprint check");
        assert!(!other.is_owner_speaking(true, Some(0.30)), "a weak match");
        assert!(!other.is_owner_speaking(false, Some(0.92)));

        let copy = TtsEchoTracker::from_roots(&[]);
        copy.mark_tts_started_in_voice("record:voice:own-abc123", line, 2_000);
        assert!(!copy.is_owner_speaking(true, Some(0.92)), "its own echo would match");
    }
}
