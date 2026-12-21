//! Open-DATA Text-to-Speech (TTS) client trait + concrete `HttpTtsBackend`, voice tier policy (V25),
//! DATA-driven LocalVQE `EchoSuppressionPolicy`, `ReplyPlayback` multi-device attention handoff (V22),
//! `LineClock` timing rows (V11.1), and FIFO hold/release/attention Speaker state machine.
//!
//! Full Rust port of `speak.py` + `reply_playback.py` upgraded to Pattern 81 (Enum Dissolution — zero
//! hardcoded TTS vendor enums; backends register by open string key in `TtsBackendRegistry`).

use crate::error::LiveAudioError;
use crate::output_device::{self, OutputRouteInfo};
use crate::stt::{loopback_url, safe_timeout_duration, StdHttpTransport};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

pub const ECHO_TAIL_S: f64 = 5.0;

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct VoiceTiersPolicy {
    pub paid_prefixes: Vec<String>,
    pub default_local_fallback: String,
    pub refusal_message: String,
}

impl Default for VoiceTiersPolicy {
    fn default() -> Self {
        Self {
            paid_prefixes: vec![
                "record:voice:elevenlabs-".to_string(),
                "elevenlabs:".to_string(),
                "openai:".to_string(),
                "cartesia:".to_string(),
                "deepgram:".to_string(),
                "playht:".to_string(),
                "paid:".to_string(),
            ],
            default_local_fallback: "record:voice:kokoro-af_alloy".to_string(),
            refusal_message: "Paid voice '{voice}' is only allowed when explicitly picked by the person; falling back to local voice '{fallback}'.".to_string(),
        }
    }
}

impl VoiceTiersPolicy {
    pub fn is_paid_voice_id(&self, voice_id: &str) -> bool {
        let vid = voice_id.trim().to_lowercase();
        if vid.is_empty() {
            return false;
        }
        self.paid_prefixes.iter().any(|p| {
            let lp = p.trim().to_lowercase();
            !lp.is_empty() && vid.starts_with(&lp)
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VoicePolicyEvent {
    pub requested_voice: String,
    pub effective_voice: String,
    pub allowed: bool,
    pub picked_by_user: bool,
    pub voice_tier: String,
    pub reason: Option<String>,
}

/// V25: Enforce paid-voice-only-when-picked using open DATA `VoiceTiersPolicy`.
pub fn enforce_voice_policy(
    requested_voice: &str,
    default_voice: &str,
    picked_by_user: bool,
    tiers: &VoiceTiersPolicy,
) -> (String, Option<VoicePolicyEvent>) {
    let req = requested_voice.trim();
    if req.is_empty() {
        return (String::new(), None);
    }
    let is_paid = tiers.is_paid_voice_id(req);
    if !is_paid || picked_by_user {
        let ev = VoicePolicyEvent {
            requested_voice: req.to_string(),
            effective_voice: req.to_string(),
            allowed: true,
            picked_by_user,
            voice_tier: if is_paid { "paid" } else { "free" }.to_string(),
            reason: None,
        };
        return (req.to_string(), Some(ev));
    }
    let fallback = if !default_voice.trim().is_empty() && !tiers.is_paid_voice_id(default_voice) {
        default_voice.trim().to_string()
    } else {
        tiers.default_local_fallback.clone()
    };
    let reason = tiers
        .refusal_message
        .replace("{voice}", req)
        .replace("{fallback}", &fallback);
    let ev = VoicePolicyEvent {
        requested_voice: req.to_string(),
        effective_voice: fallback.clone(),
        allowed: false,
        picked_by_user: false,
        voice_tier: "free".to_string(),
        reason: Some(reason),
    };
    (fallback, Some(ev))
}

/// DATA-driven LocalVQE / Core Audio Process Tap echo suppression policy
/// (`tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json`).
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct EchoSuppressionThresholds {
    pub speaker_active_rms_min: f64,
    pub speaker_ducking_ratio_suppress_max: f64,
    pub speaker_ducking_ratio_barge_in_min: f64,
    pub lexical_share_strict_when_vqe_active: f64,
    pub lexical_share_default: f64,
    pub vqe_residual_suppression_db_min: f64,
    pub playback_overlap_grace_ms: f64,
}

impl Default for EchoSuppressionThresholds {
    fn default() -> Self {
        Self {
            speaker_active_rms_min: 0.015,
            speaker_ducking_ratio_suppress_max: 0.35,
            speaker_ducking_ratio_barge_in_min: 1.35,
            lexical_share_strict_when_vqe_active: 0.85,
            lexical_share_default: 0.65,
            vqe_residual_suppression_db_min: 12.0,
            playback_overlap_grace_ms: 250.0,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct EchoSuppressionPolicy {
    pub policy_id: String,
    pub thresholds: EchoSuppressionThresholds,
    pub decisions: HashMap<String, String>,
    pub reasons: HashMap<String, String>,
}

impl Default for EchoSuppressionPolicy {
    fn default() -> Self {
        let mut decisions = HashMap::new();
        decisions.insert("suppress_echo".to_string(), "suppress_echo".to_string());
        decisions.insert("allow_barge_in".to_string(), "allow_barge_in".to_string());
        decisions.insert("pass_through".to_string(), "pass_through".to_string());

        let mut reasons = HashMap::new();
        reasons.insert(
            "local_vqe_suppressed_echo".to_string(),
            "LocalVQE attenuated speaker bleed below mic-to-speaker ducking threshold.".to_string(),
        );
        reasons.insert(
            "local_vqe_barge_in_override".to_string(),
            "User speech exceeded speaker bleed ducking threshold while audio played.".to_string(),
        );
        reasons.insert(
            "lexical_echo_match".to_string(),
            "Heard transcript matched recently spoken notice text.".to_string(),
        );
        reasons.insert(
            "no_echo_detected".to_string(),
            "Heard speech is distinct from system audio.".to_string(),
        );

        Self {
            policy_id: "echo-suppression-v1".to_string(),
            thresholds: EchoSuppressionThresholds::default(),
            decisions,
            reasons,
        }
    }
}

impl EchoSuppressionPolicy {
    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, LiveAudioError> {
        let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| LiveAudioError::Io {
            message: format!("failed to read echo suppression policy {}: {e}", path.as_ref().display()),
        })?;
        let policy: Self = serde_json::from_str(&raw).map_err(|e| LiveAudioError::InvalidJson {
            message: e.to_string(),
        })?;
        policy.validate()?;
        Ok(policy)
    }

    pub fn validate(&self) -> Result<(), LiveAudioError> {
        let t = &self.thresholds;
        for (name, val) in [
            ("speaker_active_rms_min", t.speaker_active_rms_min),
            ("speaker_ducking_ratio_suppress_max", t.speaker_ducking_ratio_suppress_max),
            ("speaker_ducking_ratio_barge_in_min", t.speaker_ducking_ratio_barge_in_min),
            ("lexical_share_strict_when_vqe_active", t.lexical_share_strict_when_vqe_active),
            ("lexical_share_default", t.lexical_share_default),
            ("vqe_residual_suppression_db_min", t.vqe_residual_suppression_db_min),
            ("playback_overlap_grace_ms", t.playback_overlap_grace_ms),
        ] {
            if !val.is_finite() || val < 0.0 {
                return Err(LiveAudioError::ConfigValidation {
                    field: name.to_string(),
                    reason: "must be finite and >= 0".to_string(),
                });
            }
        }
        Ok(())
    }

    /// Try loading canonical `tell-our-own-voice-from-what-was-heard/read-data/echo-suppression.json`
    /// from sibling tools directories, falling back to `Default::default()` when absent.
    pub fn load_from_tools_root(tools_root: Option<&Path>) -> Self {
        if let Some(root) = tools_root {
            let p = root
                .join("tell-our-own-voice-from-what-was-heard")
                .join("read-data")
                .join("echo-suppression.json");
            if let Ok(pol) = Self::load_from_path(&p) {
                return pol;
            }
        }
        Self::default()
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VoiceDescriptor {
    pub id: String,
    pub label: String,
    pub default: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SpokenAnswerRow {
    pub actor: Option<String>,
    pub requested_voice: Option<String>,
    pub voice: Option<String>,
    pub voice_picked_by_user: bool,
    pub spoken: bool,
    pub text_len: usize,
    pub detail: Option<String>,
}

/// V11.1 Spoken reply timing clock (`say_sent`, `say_headers`, `output_route`, `output_latency_ms`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LineClock {
    pub line_id: String,
    pub marks: HashMap<String, f64>,
    pub output_route: Option<OutputRouteInfo>,
    pub output_latency_ms: Option<f64>,
}

impl LineClock {
    pub fn new(line_id: impl Into<String>) -> Self {
        Self {
            line_id: line_id.into(),
            marks: HashMap::new(),
            output_route: None,
            output_latency_ms: None,
        }
    }

    pub fn mark(&mut self, name: &str) -> f64 {
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0);
        self.marks.insert(name.to_string(), ts);
        ts
    }

    pub fn has_mark(&self, name: &str) -> bool {
        self.marks.contains_key(name)
    }

    /// Append this clock row atomically into `{timing_dir}/timing/lines.jsonl`.
    pub fn keep_row(&self, timing_dir: impl AsRef<Path>) -> Result<PathBuf, LiveAudioError> {
        let dir = timing_dir.as_ref().join("timing");
        std::fs::create_dir_all(&dir).map_err(|e| LiveAudioError::Io {
            message: format!("create timing dir {}: {e}", dir.display()),
        })?;
        let path = dir.join("lines.jsonl");
        let line = serde_json::to_string(self).map_err(|e| LiveAudioError::InvalidJson {
            message: e.to_string(),
        })?;
        let mut f = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .map_err(|e| LiveAudioError::Io {
                message: format!("open timing file {}: {e}", path.display()),
            })?;
        writeln!(f, "{line}").map_err(|e| LiveAudioError::Io {
            message: format!("write timing row: {e}"),
        })?;
        Ok(path)
    }
}

/// V22 Keyed reply parts and multi-device attention handoff (`reply_playback.py` parity).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ReplyPart {
    pub key: u64,
    pub text: String,
    pub voice: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ReplyRow {
    pub parts: Vec<ReplyPart>,
    pub acked: u64,
    pub acked_by: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct ReplyPlaybackState {
    holder: Option<String>,
    touched_at: f64,
    replies: HashMap<String, ReplyRow>,
}

/// Thread-safe, atomically persisted multi-device reply playback coordinator (`reply-playback.json`).
pub struct ReplyPlayback {
    path: PathBuf,
    state: Mutex<ReplyPlaybackState>,
}

impl ReplyPlayback {
    pub fn in_data_dir(data_dir: impl AsRef<Path>) -> Self {
        let path = data_dir.as_ref().join("reply-playback.json");
        let loaded = std::fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<ReplyPlaybackState>(&s).ok())
            .unwrap_or_default();
        Self {
            path,
            state: Mutex::new(loaded),
        }
    }

    fn save_locked(&self, st: &ReplyPlaybackState) -> Result<(), LiveAudioError> {
        if let Some(parent) = self.path.parent() {
            std::fs::create_dir_all(parent).map_err(|e| LiveAudioError::Io {
                message: format!("create reply-playback dir {}: {e}", parent.display()),
            })?;
        }
        let tmp = self.path.with_extension("json.tmp");
        let bytes = serde_json::to_vec_pretty(st).map_err(|e| LiveAudioError::InvalidJson {
            message: e.to_string(),
        })?;
        std::fs::write(&tmp, bytes).map_err(|e| LiveAudioError::Io {
            message: format!("write {}: {e}", tmp.display()),
        })?;
        std::fs::rename(&tmp, &self.path).map_err(|e| LiveAudioError::Io {
            message: format!("rename {}: {e}", self.path.display()),
        })?;
        Ok(())
    }

    pub fn touch(&self, device: &str) -> Result<String, LiveAudioError> {
        let clean = device.trim().to_string();
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.holder = Some(clean.clone());
        st.touched_at = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0);
        self.save_locked(&st)?;
        Ok(clean)
    }

    pub fn holder(&self) -> Option<String> {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .holder
            .clone()
    }

    pub fn add_part(&self, reply: &str, text: &str, voice: &str) -> Result<u64, LiveAudioError> {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let row = st.replies.entry(reply.to_string()).or_default();
        let key = (row.parts.len() as u64) + 1;
        row.parts.push(ReplyPart {
            key,
            text: text.to_string(),
            voice: voice.to_string(),
        });
        self.save_locked(&st)?;
        Ok(key)
    }

    pub fn next_part(&self, reply: &str) -> Option<ReplyPart> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let row = st.replies.get(reply)?;
        let next_key = row.acked + 1;
        row.parts.iter().find(|p| p.key == next_key).cloned()
    }

    /// Strict in-order acknowledgment (`key == acked + 1` matching `reply_playback.py`).
    pub fn ack(&self, reply: &str, key: u64, device: &str) -> Result<bool, LiveAudioError> {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let Some(row) = st.replies.get_mut(reply) else {
            return Ok(false);
        };
        if key != row.acked + 1 {
            return Ok(false);
        }
        row.acked = key;
        row.acked_by = Some(device.to_string());
        self.save_locked(&st)?;
        Ok(true)
    }

    pub fn keep(&self, reply: &str, text: &str, voice: &str) -> Result<u64, LiveAudioError> {
        self.add_part(reply, text, voice)
    }

    pub fn deliver_on_wake(&self, device: &str) -> Vec<(String, ReplyPart)> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if st.holder.as_deref() != Some(device) {
            return Vec::new();
        }
        let mut due = Vec::new();
        for (reply_id, row) in &st.replies {
            let next_key = row.acked + 1;
            if let Some(p) = row.parts.iter().find(|p| p.key == next_key) {
                due.push((reply_id.clone(), p.clone()));
            }
        }
        due
    }
}

/// Pattern 81 Open TTS Backend trait (zero closed vendor enums).
pub trait TtsBackend: Send + Sync {
    fn id(&self) -> &str;
    fn say(
        &self,
        base_url: &str,
        text: &str,
        voice: Option<&str>,
    ) -> Result<(bool, String), LiveAudioError>;
    fn hold(&self, base_url: &str) -> Result<bool, LiveAudioError>;
    fn resume(&self, base_url: &str) -> Result<bool, LiveAudioError>;
    fn stop(&self, base_url: &str) -> Result<(), LiveAudioError>;
    fn voices(&self, base_url: &str) -> Result<Vec<VoiceDescriptor>, LiveAudioError>;
}

/// Concrete loopback HTTP/HTTPS TTS backend (`voice-local-server` parity: `/v1/audio/say`,
/// `/v1/audio/hold`, `/v1/audio/resume`, `/v1/audio/stop`, `/v1/audio/voices`).
pub struct HttpTtsBackend {
    pub timeout_s: f64,
}

impl Default for HttpTtsBackend {
    fn default() -> Self {
        Self { timeout_s: 30.0 }
    }
}

impl HttpTtsBackend {
    pub fn new(timeout_s: f64) -> Self {
        Self { timeout_s }
    }
}

impl TtsBackend for HttpTtsBackend {
    fn id(&self) -> &str {
        "http"
    }

    fn say(
        &self,
        base_url: &str,
        text: &str,
        voice: Option<&str>,
    ) -> Result<(bool, String), LiveAudioError> {
        let base = loopback_url(base_url)?;
        let mut payload = json!({ "text": text });
        if let Some(v) = voice {
            if !v.trim().is_empty() {
                payload["voice"] = Value::String(v.trim().to_string());
            }
        }
        let body = serde_json::to_vec(&payload).map_err(|e| LiveAudioError::InvalidJson {
            message: e.to_string(),
        })?;
        let timeout = safe_timeout_duration(self.timeout_s);
        let (status, resp) = StdHttpTransport.request(
            "POST",
            &format!("{base}/v1/audio/say"),
            &[],
            Some("application/json"),
            &body,
            timeout,
        )?;
        if status >= 400 || status == 0 {
            let detail = String::from_utf8_lossy(&resp[..resp.len().min(200)]).into_owned();
            return Ok((false, format!("HTTP {status}: {detail}")));
        }
        let parsed: Value = serde_json::from_slice(&resp).unwrap_or_else(|_| json!({}));
        let spoken = parsed
            .get("spoken")
            .or_else(|| parsed.get("ok"))
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let detail = parsed
            .get("detail")
            .or_else(|| parsed.get("error"))
            .and_then(|v| v.as_str())
            .unwrap_or("ok")
            .to_string();
        Ok((spoken, detail))
    }

    fn hold(&self, base_url: &str) -> Result<bool, LiveAudioError> {
        let base = loopback_url(base_url)?;
        let timeout = safe_timeout_duration(self.timeout_s.min(5.0));
        let (status, _) = StdHttpTransport.request(
            "POST",
            &format!("{base}/v1/audio/hold"),
            &[],
            Some("application/json"),
            b"{}",
            timeout,
        )?;
        Ok((200..300).contains(&status))
    }

    fn resume(&self, base_url: &str) -> Result<bool, LiveAudioError> {
        let base = loopback_url(base_url)?;
        let timeout = safe_timeout_duration(self.timeout_s.min(5.0));
        let (status, _) = StdHttpTransport.request(
            "POST",
            &format!("{base}/v1/audio/resume"),
            &[],
            Some("application/json"),
            b"{}",
            timeout,
        )?;
        Ok((200..300).contains(&status))
    }

    fn stop(&self, base_url: &str) -> Result<(), LiveAudioError> {
        let base = loopback_url(base_url)?;
        let timeout = safe_timeout_duration(self.timeout_s.min(5.0));
        let _ = StdHttpTransport.request(
            "POST",
            &format!("{base}/v1/audio/stop"),
            &[],
            Some("application/json"),
            b"{}",
            timeout,
        )?;
        Ok(())
    }

    fn voices(&self, base_url: &str) -> Result<Vec<VoiceDescriptor>, LiveAudioError> {
        let base = loopback_url(base_url)?;
        let timeout = safe_timeout_duration(self.timeout_s.min(5.0));
        let (status, resp) = StdHttpTransport.request(
            "GET",
            &format!("{base}/v1/audio/voices"),
            &[],
            None,
            &[],
            timeout,
        )?;
        if status >= 400 || status == 0 {
            return Err(LiveAudioError::Http {
                status,
                message: format!("voices endpoint returned HTTP {status}"),
            });
        }
        let parsed: Value =
            serde_json::from_slice(&resp).map_err(|e| LiveAudioError::InvalidJson {
                message: e.to_string(),
            })?;
        let arr = parsed
            .as_array()
            .or_else(|| parsed.get("voices").and_then(|v| v.as_array()))
            .cloned()
            .unwrap_or_default();
        let mut out = Vec::new();
        for item in arr {
            if let Some(id) = item.get("id").and_then(|v| v.as_str()) {
                let label = item
                    .get("label")
                    .or_else(|| item.get("name"))
                    .and_then(|v| v.as_str())
                    .unwrap_or(id)
                    .to_string();
                let default = item
                    .get("default")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                out.push(VoiceDescriptor {
                    id: id.to_string(),
                    label,
                    default,
                });
            }
        }
        Ok(out)
    }
}

/// Pattern 81 Open TTS Backend Registry.
#[derive(Default)]
pub struct TtsBackendRegistry {
    backends: HashMap<String, Arc<dyn TtsBackend>>,
}

impl TtsBackendRegistry {
    pub fn new() -> Self {
        let mut reg = Self::default();
        reg.register("http", Arc::new(HttpTtsBackend::default()));
        reg
    }

    pub fn register(&mut self, id: impl Into<String>, backend: Arc<dyn TtsBackend>) {
        self.backends.insert(id.into(), backend);
    }

    pub fn get(&self, id: &str) -> Option<Arc<dyn TtsBackend>> {
        self.backends.get(id).cloned()
    }

    pub fn list(&self) -> Vec<String> {
        let mut keys: Vec<String> = self.backends.keys().cloned().collect();
        keys.sort();
        keys
    }
}

/// Deterministic in-memory TTS backend for testing and local queue simulation.
#[derive(Default)]
pub struct RecordingTtsBackend {
    pub calls: Mutex<Vec<(String, Option<String>)>>,
    pub held: Mutex<bool>,
    pub stopped: Mutex<u64>,
    pub voices_list: Vec<VoiceDescriptor>,
}

impl TtsBackend for RecordingTtsBackend {
    fn id(&self) -> &str {
        "recording"
    }

    fn say(
        &self,
        _base_url: &str,
        text: &str,
        voice: Option<&str>,
    ) -> Result<(bool, String), LiveAudioError> {
        self.calls
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push((text.to_string(), voice.map(String::from)));
        Ok((true, "ok".to_string()))
    }

    fn hold(&self, _base_url: &str) -> Result<bool, LiveAudioError> {
        *self.held.lock().unwrap_or_else(|e| e.into_inner()) = true;
        Ok(true)
    }

    fn resume(&self, _base_url: &str) -> Result<bool, LiveAudioError> {
        *self.held.lock().unwrap_or_else(|e| e.into_inner()) = false;
        Ok(true)
    }

    fn stop(&self, _base_url: &str) -> Result<(), LiveAudioError> {
        *self.held.lock().unwrap_or_else(|e| e.into_inner()) = false;
        *self.stopped.lock().unwrap_or_else(|e| e.into_inner()) += 1;
        Ok(())
    }

    fn voices(&self, _base_url: &str) -> Result<Vec<VoiceDescriptor>, LiveAudioError> {
        Ok(self.voices_list.clone())
    }
}

#[derive(Debug, Clone)]
struct SpokenLineRecord {
    text: String,
    ended: Option<Instant>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EchoCheckResult {
    pub is_echo: bool,
    pub decision: String,
    pub overlap_ratio: f64,
    pub matched_line: Option<String>,
    pub reason: String,
}

fn word_set(s: &str) -> HashSet<String> {
    s.split(|c: char| !c.is_alphanumeric())
        .map(|w| w.to_lowercase())
        .filter(|w| w.len() >= 2)
        .collect()
}

/// Speaker controller with FIFO queue, hold/release/stop (preserving `voice_picked_by_user`),
/// multi-device `ReplyPlayback` attention handoff, `LineClock` timing rows, CoreAudio route
/// telemetry, and DATA-driven LocalVQE own-voice echo detection within `ECHO_TAIL_S`.
pub struct Speaker {
    pub base_url: String,
    pub voice: String,
    pub tiers: VoiceTiersPolicy,
    pub echo_policy: EchoSuppressionPolicy,
    backend: Arc<dyn TtsBackend>,
    pub held: bool,
    server_held: bool,
    /// `(text, requested_or_chosen_voice, actor, voice_picked_by_user)`
    kept: VecDeque<(String, String, Option<String>, bool)>,
    lines: Vec<SpokenLineRecord>,
    pub playback: Option<Arc<ReplyPlayback>>,
    pub timing_dir: Option<PathBuf>,
    replies: HashSet<String>,
    pub last_output_route: Option<OutputRouteInfo>,
    pub last_voice_policy_event: Option<VoicePolicyEvent>,
    pub last_echo_result: Option<EchoCheckResult>,
    pub spoken_answer_rows: Vec<SpokenAnswerRow>,
    pub acoustic_metadata: Option<Value>,
}

impl Speaker {
    pub fn new(
        base_url: &str,
        voice: impl Into<String>,
        backend: Arc<dyn TtsBackend>,
        tiers: Option<VoiceTiersPolicy>,
    ) -> Result<Self, LiveAudioError> {
        let verified_url = loopback_url(base_url)?;
        Ok(Self {
            base_url: verified_url,
            voice: voice.into(),
            tiers: tiers.unwrap_or_default(),
            echo_policy: EchoSuppressionPolicy::default(),
            backend,
            held: false,
            server_held: false,
            kept: VecDeque::new(),
            lines: Vec::new(),
            playback: None,
            timing_dir: None,
            replies: HashSet::new(),
            last_output_route: None,
            last_voice_policy_event: None,
            last_echo_result: None,
            spoken_answer_rows: Vec::new(),
            acoustic_metadata: None,
        })
    }

    pub fn with_playback(mut self, playback: Arc<ReplyPlayback>) -> Self {
        self.playback = Some(playback);
        self
    }

    pub fn with_timing_dir(mut self, dir: impl Into<PathBuf>) -> Self {
        self.timing_dir = Some(dir.into());
        self
    }

    pub fn with_echo_policy(mut self, policy: EchoSuppressionPolicy) -> Self {
        self.echo_policy = policy;
        self
    }

    pub fn set_acoustic_metadata(&mut self, meta: Option<Value>) {
        self.acoustic_metadata = meta;
    }

    /// True only while this Mac holds attention and `key` is the next unplayed part of `reply`.
    pub fn my_turn(&self, reply: &str, key: u64) -> bool {
        let Some(ref pb) = self.playback else {
            return false;
        };
        if self.held || pb.holder().as_deref() != Some("mac") {
            return false;
        }
        pb.next_part(reply).map(|p| p.key == key).unwrap_or(false)
    }

    /// Touch a device to claim multi-device attention (V22). When `"mac"` claims attention,
    /// drains any pending keyed parts for replies tracked by this `Speaker`.
    pub fn touch(&mut self, device: &str) -> Result<usize, LiveAudioError> {
        let Some(ref pb) = self.playback else {
            return Ok(0);
        };
        pb.touch(device)?;
        if device.trim() != "mac" || self.held {
            return Ok(0);
        }
        let reply_ids: Vec<String> = self.replies.iter().cloned().collect();
        let mut played = 0usize;
        for rid in reply_ids {
            played += self.drain_keyed_reply(&rid)?;
        }
        Ok(played)
    }

    fn drain_keyed_reply(&mut self, reply: &str) -> Result<usize, LiveAudioError> {
        let mut count = 0usize;
        loop {
            let next = match self.playback {
                Some(ref pb) if !self.held && pb.holder().as_deref() == Some("mac") => {
                    pb.next_part(reply)
                }
                _ => None,
            };
            let Some(part) = next else {
                break;
            };
            if !self.my_turn(reply, part.key) {
                break;
            }
            let voice = if part.voice.is_empty() {
                None
            } else {
                Some(part.voice.as_str())
            };
            let spoken = self.say_internal(&part.text, voice, false, None, None)?;
            if !spoken {
                break;
            }
            if let Some(ref pb) = self.playback {
                let _ = pb.ack(reply, part.key, "mac")?;
            }
            count += 1;
        }
        Ok(count)
    }

    pub fn say(
        &mut self,
        text: &str,
        voice: Option<&str>,
        voice_picked_by_user: bool,
        actor: Option<&str>,
    ) -> Result<bool, LiveAudioError> {
        self.say_with_options(text, voice, voice_picked_by_user, actor, None, None)
    }

    pub fn say_with_options(
        &mut self,
        text: &str,
        voice: Option<&str>,
        voice_picked_by_user: bool,
        actor: Option<&str>,
        reply: Option<&str>,
        clock: Option<&mut LineClock>,
    ) -> Result<bool, LiveAudioError> {
        let req_voice = voice.unwrap_or(&self.voice).to_string();
        let (chosen_voice, policy_ev) =
            enforce_voice_policy(&req_voice, &self.voice, voice_picked_by_user, &self.tiers);
        self.last_voice_policy_event = policy_ev;

        if let (Some(reply_id), Some(pb)) = (reply, self.playback.clone()) {
            pb.add_part(reply_id, text, &chosen_voice)?;
            self.replies.insert(reply_id.to_string());
            let played = self.drain_keyed_reply(reply_id)?;
            return Ok(played > 0);
        }

        if self.held {
            self.kept.push_back((
                text.to_string(),
                chosen_voice,
                actor.map(String::from),
                voice_picked_by_user,
            ));
            return Ok(false);
        }

        self.say_internal(text, Some(&req_voice), voice_picked_by_user, actor, clock)
    }

    fn say_internal(
        &mut self,
        text: &str,
        voice: Option<&str>,
        voice_picked_by_user: bool,
        actor: Option<&str>,
        mut clock: Option<&mut LineClock>,
    ) -> Result<bool, LiveAudioError> {
        let req_voice = voice.unwrap_or(&self.voice);
        let (chosen_voice, policy_ev) =
            enforce_voice_policy(req_voice, &self.voice, voice_picked_by_user, &self.tiers);
        self.last_voice_policy_event = policy_ev;

        let idx = self.lines.len();
        self.lines.push(SpokenLineRecord {
            text: text.to_string(),
            ended: None,
        });

        if let Some(ref mut clk) = clock {
            clk.mark("say_sent");
        }

        let route = output_device::output_route_info(None);
        self.last_output_route = route.clone();

        let voice_arg = if chosen_voice.is_empty() {
            None
        } else {
            Some(chosen_voice.as_str())
        };
        let (spoken, detail) = self.backend.say(&self.base_url, text, voice_arg)?;

        if let Some(ref mut clk) = clock {
            if !clk.has_mark("say_headers") {
                clk.mark("say_headers");
                if let Some(ref r) = route {
                    clk.output_route = Some(r.clone());
                    clk.output_latency_ms = Some(r.output_latency_ms);
                }
                if let Some(ref dir) = self.timing_dir {
                    let _ = clk.keep_row(dir);
                }
            }
        }

        if let Some(rec) = self.lines.get_mut(idx) {
            rec.ended = Some(Instant::now());
        }
        self.spoken_answer_rows.push(SpokenAnswerRow {
            actor: actor.map(String::from),
            requested_voice: if req_voice.is_empty() {
                None
            } else {
                Some(req_voice.to_string())
            },
            voice: if chosen_voice.is_empty() {
                None
            } else {
                Some(chosen_voice)
            },
            voice_picked_by_user,
            spoken,
            text_len: text.len(),
            detail: if spoken { None } else { Some(detail) },
        });
        Ok(spoken)
    }

    pub fn hold(&mut self) -> Result<(), LiveAudioError> {
        self.held = true;
        match self.backend.hold(&self.base_url) {
            Ok(true) => {
                self.server_held = true;
                Ok(())
            }
            _ => {
                self.server_held = false;
                let _ = self.backend.stop(&self.base_url);
                Ok(())
            }
        }
    }

    pub fn release(&mut self) -> Result<usize, LiveAudioError> {
        self.held = false;
        if self.server_held {
            self.server_held = false;
            let _ = self.backend.resume(&self.base_url);
        }
        let queued: Vec<_> = self.kept.drain(..).collect();
        let mut spoken_count = 0usize;
        for (text, voice, actor, picked_by_user) in queued {
            if self.say(&text, Some(&voice), picked_by_user, actor.as_deref())? {
                spoken_count += 1;
            }
        }
        let reply_ids: Vec<String> = self.replies.iter().cloned().collect();
        for rid in reply_ids {
            spoken_count += self.drain_keyed_reply(&rid)?;
        }
        Ok(spoken_count)
    }

    pub fn stop(&mut self) -> Result<(), LiveAudioError> {
        self.held = false;
        self.server_held = false;
        self.kept.clear();
        self.backend.stop(&self.base_url)
    }

    pub fn voices(&self) -> Result<Vec<VoiceDescriptor>, LiveAudioError> {
        self.backend.voices(&self.base_url)
    }

    /// Check if `heard_text` echoes a line currently playing or ended within `ECHO_TAIL_S`,
    /// governed entirely by DATA `EchoSuppressionPolicy` (`echo-suppression.json`, zero hardcoded thresholds).
    pub fn check_echo(&mut self, heard_text: &str, acoustic: Option<&Value>) -> EchoCheckResult {
        let now = Instant::now();
        self.lines.retain(|l| match l.ended {
            None => true,
            Some(t) => now.duration_since(t).as_secs_f64() < ECHO_TAIL_S,
        });

        let pol = self.echo_policy.clone();
        let thr = &pol.thresholds;
        let dec_suppress = pol
            .decisions
            .get("suppress_echo")
            .cloned()
            .unwrap_or_else(|| "suppress_echo".to_string());
        let dec_barge = pol
            .decisions
            .get("allow_barge_in")
            .cloned()
            .unwrap_or_else(|| "allow_barge_in".to_string());
        let dec_pass = pol
            .decisions
            .get("pass_through")
            .cloned()
            .unwrap_or_else(|| "pass_through".to_string());

        let eff_acoustic = acoustic.or(self.acoustic_metadata.as_ref());
        let mut vqe_active = false;
        if let Some(ac) = eff_acoustic {
            if ac.get("is_echo").and_then(|v| v.as_bool()) == Some(true) {
                let res = EchoCheckResult {
                    is_echo: true,
                    decision: dec_suppress,
                    overlap_ratio: 1.0,
                    matched_line: None,
                    reason: "local_vqe_suppressed_echo".to_string(),
                };
                self.last_echo_result = Some(res.clone());
                return res;
            }
            let speaker_rms = ac
                .get("speaker_rms")
                .and_then(|v| v.as_f64())
                .unwrap_or(0.0);
            let mic_rms = ac.get("mic_rms").and_then(|v| v.as_f64()).unwrap_or(0.0);
            let suppression_db = ac
                .get("vqe_residual_suppression_db")
                .and_then(|v| v.as_f64())
                .unwrap_or(0.0);
            vqe_active = ac
                .get("local_vqe_active")
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
                || suppression_db >= thr.vqe_residual_suppression_db_min;

            if speaker_rms >= thr.speaker_active_rms_min && speaker_rms > 0.0 {
                let ratio = mic_rms / speaker_rms;
                if ratio >= thr.speaker_ducking_ratio_barge_in_min {
                    let res = EchoCheckResult {
                        is_echo: false,
                        decision: dec_barge,
                        overlap_ratio: 0.0,
                        matched_line: None,
                        reason: "local_vqe_barge_in_override".to_string(),
                    };
                    self.last_echo_result = Some(res.clone());
                    return res;
                }
                if ratio <= thr.speaker_ducking_ratio_suppress_max && vqe_active {
                    let res = EchoCheckResult {
                        is_echo: true,
                        decision: dec_suppress,
                        overlap_ratio: 1.0,
                        matched_line: None,
                        reason: "local_vqe_suppressed_echo".to_string(),
                    };
                    self.last_echo_result = Some(res.clone());
                    return res;
                }
            }
        }

        let heard_words = word_set(heard_text);
        if heard_words.is_empty() || self.lines.is_empty() {
            let res = EchoCheckResult {
                is_echo: false,
                decision: dec_pass,
                overlap_ratio: 0.0,
                matched_line: None,
                reason: "no_echo_detected".to_string(),
            };
            self.last_echo_result = Some(res.clone());
            return res;
        }

        let mut best_ratio = 0.0f64;
        let mut best_line: Option<String> = None;
        for line in &self.lines {
            let lw = word_set(&line.text);
            if lw.is_empty() {
                continue;
            }
            let shared = heard_words.intersection(&lw).count();
            let ratio = (shared as f64) / (heard_words.len() as f64);
            if ratio > best_ratio {
                best_ratio = ratio;
                best_line = Some(line.text.clone());
            }
        }

        let lexical_threshold = if vqe_active {
            thr.lexical_share_strict_when_vqe_active
        } else {
            thr.lexical_share_default
        };
        let is_echo = best_ratio >= lexical_threshold;
        let res = EchoCheckResult {
            is_echo,
            decision: if is_echo { dec_suppress } else { dec_pass },
            overlap_ratio: (best_ratio * 10_000.0).round() / 10_000.0,
            matched_line: if is_echo { best_line } else { None },
            reason: if is_echo {
                "lexical_echo_match".to_string()
            } else {
                "no_echo_detected".to_string()
            },
        };
        self.last_echo_result = Some(res.clone());
        res
    }

    pub fn own_voice(&mut self, heard_text: &str, acoustic: Option<&Value>) -> bool {
        self.check_echo(heard_text, acoustic).is_echo
    }
}
