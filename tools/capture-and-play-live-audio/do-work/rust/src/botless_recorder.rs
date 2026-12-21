//! V72-2b: Consent-gated botless local dual-stream meeting recorder with SHA-256 provenance receipts.
//!
//! Full Rust port of `botless_meeting_recorder.py` + Pattern 5 Config from
//! `read-data/botless-meeting-recording.json`.

use crate::chimes::encode_wav_bytes;
use crate::error::LiveAudioError;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

pub const DEFAULT_BOTLESS_POLICY_JSON: &str =
    include_str!("../../../read-data/botless-meeting-recording.json");

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ChannelRoleSpec {
    pub channel_index: usize,
    pub default_speaker_role: String,
    #[serde(default = "default_gain")]
    pub gain: f64,
}

fn default_gain() -> f64 {
    1.0
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct BotlessRecordingPolicy {
    pub schema_version: u32,
    pub owner_tool: String,
    pub capture_mode: String,
    pub allow_meeting_bot_join: bool,
    pub require_explicit_consent: bool,
    pub sample_rate_hz: u32,
    pub sample_width_bytes: usize,
    pub channel_roles: HashMap<String, ChannelRoleSpec>,
    pub required_consent_fields: Vec<String>,
    pub allowed_consent_scopes: Vec<String>,
    pub reason_codes: HashMap<String, String>,
}

impl BotlessRecordingPolicy {
    pub fn load_default() -> Result<Self, LiveAudioError> {
        let p: Self = serde_json::from_str(DEFAULT_BOTLESS_POLICY_JSON).map_err(|e| {
            LiveAudioError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        p.validate()?;
        Ok(p)
    }

    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, LiveAudioError> {
        let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| LiveAudioError::Io {
            message: format!("failed to read {}: {e}", path.as_ref().display()),
        })?;
        let p: Self = serde_json::from_str(&raw).map_err(|e| LiveAudioError::InvalidJson {
            message: e.to_string(),
        })?;
        p.validate()?;
        Ok(p)
    }

    pub fn validate(&self) -> Result<(), LiveAudioError> {
        if self.sample_rate_hz == 0 {
            return Err(LiveAudioError::ConfigValidation {
                field: "sample_rate_hz".to_string(),
                reason: "must be > 0".to_string(),
            });
        }
        if self.sample_width_bytes != 2 {
            return Err(LiveAudioError::ConfigValidation {
                field: "sample_width_bytes".to_string(),
                reason: "must be 2 (16-bit PCM)".to_string(),
            });
        }
        if self.channel_roles.is_empty() {
            return Err(LiveAudioError::ConfigValidation {
                field: "channel_roles".to_string(),
                reason: "must declare at least one channel role".to_string(),
            });
        }
        Ok(())
    }

    fn reason(&self, key: &str, fallback: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| fallback.to_string())
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MeetingTurnRow {
    pub turn_id: String,
    pub session_id: String,
    pub channel_role: String,
    pub actor_id: String,
    pub start_ms: f64,
    pub end_ms: f64,
    pub text: String,
}

fn utc_iso_now() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    // Civil date from Unix epoch (Howard Hinnant algorithm)
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;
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
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{min:02}:{sec:02}Z")
}

#[derive(Debug)]
pub struct BotlessMeetingRecorder {
    pub policy: BotlessRecordingPolicy,
    pub session_id: String,
    pub meeting_title: String,
    pub consent_grant: Value,
    active: bool,
    buffers: HashMap<String, Vec<u8>>,
    frame_counts: HashMap<String, usize>,
    turns: Vec<MeetingTurnRow>,
    started_at: String,
}

impl BotlessMeetingRecorder {
    pub fn new(
        session_id: impl Into<String>,
        meeting_title: impl Into<String>,
        consent_grant: Option<Value>,
        join_meeting_bot: bool,
        policy: Option<BotlessRecordingPolicy>,
    ) -> Result<Self, LiveAudioError> {
        let policy = match policy {
            Some(p) => {
                p.validate()?;
                p
            }
            None => BotlessRecordingPolicy::load_default()?,
        };
        if join_meeting_bot && !policy.allow_meeting_bot_join {
            return Err(LiveAudioError::BotJoinForbidden {
                code: "bot_join_forbidden".to_string(),
                message: policy.reason(
                    "bot_join_forbidden",
                    "Botless capture policy forbids spawning or joining an external meeting bot.",
                ),
            });
        }
        Self::validate_consent(&policy, consent_grant.as_ref())?;

        let mut buffers = HashMap::new();
        let mut frame_counts = HashMap::new();
        for role in policy.channel_roles.keys() {
            buffers.insert(role.clone(), Vec::new());
            frame_counts.insert(role.clone(), 0usize);
        }

        Ok(Self {
            policy,
            session_id: session_id.into(),
            meeting_title: meeting_title.into(),
            consent_grant: consent_grant.unwrap_or_else(|| json!({})),
            active: true,
            buffers,
            frame_counts,
            turns: Vec::new(),
            started_at: utc_iso_now(),
        })
    }

    fn validate_consent(
        policy: &BotlessRecordingPolicy,
        consent_grant: Option<&Value>,
    ) -> Result<(), LiveAudioError> {
        if !policy.require_explicit_consent {
            return Ok(());
        }
        let base_msg = policy.reason(
            "consent_required",
            "Botless meeting recording requires an explicit consent grant before capturing any audio frame.",
        );
        let Some(obj) = consent_grant.and_then(|v| v.as_object()) else {
            return Err(LiveAudioError::ConsentRequired {
                code: "consent_required".to_string(),
                message: base_msg,
            });
        };
        let allowed_scopes: HashSet<&str> = policy
            .allowed_consent_scopes
            .iter()
            .map(String::as_str)
            .collect();
        for req in &policy.required_consent_fields {
            let val = obj
                .get(req)
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or("");
            if val.is_empty() {
                return Err(LiveAudioError::ConsentRequired {
                    code: "consent_required".to_string(),
                    message: format!("{base_msg} (missing {req})"),
                });
            }
        }
        let scope = obj
            .get("scope")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if !allowed_scopes.contains(scope) {
            return Err(LiveAudioError::ConsentRequired {
                code: "consent_required".to_string(),
                message: base_msg,
            });
        }
        Ok(())
    }

    pub fn is_active(&self) -> bool {
        self.active
    }

    pub fn ingest_pcm16_frame(
        &mut self,
        channel_role: &str,
        pcm16_bytes: &[u8],
    ) -> Result<Value, LiveAudioError> {
        if !self.active {
            return Err(LiveAudioError::SessionNotActive {
                message: self.policy.reason(
                    "session_not_active",
                    "Cannot ingest frames into a closed or unstarted recording session.",
                ),
            });
        }
        if !self.policy.channel_roles.contains_key(channel_role) {
            return Err(LiveAudioError::InvalidChannelRole {
                role: channel_role.to_string(),
                message: format!(
                    "{}: '{channel_role}'",
                    self.policy.reason(
                        "invalid_channel_role",
                        "Audio frame channel role must be declared in channel_roles."
                    )
                ),
            });
        }
        if pcm16_bytes.len() % self.policy.sample_width_bytes != 0 {
            return Err(LiveAudioError::InvalidPcmAlignment {
                bytes: pcm16_bytes.len(),
                width: self.policy.sample_width_bytes,
            });
        }
        let buf = self.buffers.get_mut(channel_role).expect("checked role");
        buf.extend_from_slice(pcm16_bytes);
        let sample_count = pcm16_bytes.len() / self.policy.sample_width_bytes;
        let total = self.frame_counts.entry(channel_role.to_string()).or_insert(0);
        *total += sample_count;
        Ok(json!({
            "session_id": self.session_id,
            "channel_role": channel_role,
            "ingested_samples": sample_count,
            "total_channel_samples": *total,
        }))
    }

    pub fn record_turn(
        &mut self,
        channel_role: &str,
        actor_id: &str,
        start_ms: f64,
        end_ms: f64,
        text: &str,
    ) -> Result<MeetingTurnRow, LiveAudioError> {
        if !self.policy.channel_roles.contains_key(channel_role) {
            return Err(LiveAudioError::InvalidChannelRole {
                role: channel_role.to_string(),
                message: format!(
                    "{}: '{channel_role}'",
                    self.policy.reason(
                        "invalid_channel_role",
                        "Audio frame channel role must be declared in channel_roles."
                    )
                ),
            });
        }
        let row = MeetingTurnRow {
            turn_id: format!("turn:{}:{}", self.session_id, self.turns.len() + 1),
            session_id: self.session_id.clone(),
            channel_role: channel_role.to_string(),
            actor_id: actor_id.to_string(),
            start_ms,
            end_ms,
            text: text.trim().to_string(),
        };
        self.turns.push(row.clone());
        Ok(row)
    }

    pub fn finalize_to_wav(&mut self, output_wav: impl AsRef<Path>) -> Result<Value, LiveAudioError> {
        self.active = false;
        let out_path = output_wav.as_ref();
        if let Some(parent) = out_path.parent() {
            std::fs::create_dir_all(parent).map_err(|e| LiveAudioError::Io {
                message: format!("failed to create directory {}: {e}", parent.display()),
            })?;
        }

        let mic_bytes = self
            .buffers
            .get("local_mic")
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let loop_bytes = self
            .buffers
            .get("system_loopback")
            .map(Vec::as_slice)
            .unwrap_or(&[]);

        let mic_n = mic_bytes.len() / 2;
        let loop_n = loop_bytes.len() / 2;
        let total_n = mic_n.max(loop_n);

        let mut interleaved = Vec::with_capacity(total_n * 4);
        for i in 0..total_n {
            let l = if i < mic_n {
                [mic_bytes[i * 2], mic_bytes[i * 2 + 1]]
            } else {
                [0u8, 0u8]
            };
            let r = if i < loop_n {
                [loop_bytes[i * 2], loop_bytes[i * 2 + 1]]
            } else {
                [0u8, 0u8]
            };
            interleaved.extend_from_slice(&l);
            interleaved.extend_from_slice(&r);
        }

        let wav_bytes = encode_wav_bytes(&interleaved, self.policy.sample_rate_hz, 2);
        std::fs::write(out_path, &wav_bytes).map_err(|e| LiveAudioError::Io {
            message: format!("failed to write WAV {}: {e}", out_path.display()),
        })?;

        let digest = Sha256::digest(&wav_bytes);
        let mut output_sha256 = String::with_capacity(64);
        for b in digest {
            output_sha256.push_str(&format!("{b:02x}"));
        }

        let duration_ms = ((total_n as f64 / self.policy.sample_rate_hz as f64) * 1000.0 * 100.0)
            .round()
            / 100.0;
        let prov_path_str = format!("{}.made-from.json", out_path.display());
        let provenance = json!({
            "tool": "capture-and-play-live-audio/botless_meeting_recorder",
            "capture_mode": self.policy.capture_mode,
            "bot_joined": false,
            "session_id": self.session_id,
            "meeting_title": self.meeting_title,
            "started_at": self.started_at,
            "finished_at": utc_iso_now(),
            "consent_grant_id": self.consent_grant.get("consent_grant_id").cloned().unwrap_or(Value::Null),
            "sample_rate_hz": self.policy.sample_rate_hz,
            "total_frames_per_channel": total_n,
            "duration_ms": duration_ms,
            "channel_samples": self.frame_counts,
            "turn_count": self.turns.len(),
            "output_path": out_path.display().to_string(),
            "output_sha256": output_sha256,
        });
        std::fs::write(
            &prov_path_str,
            serde_json::to_string_pretty(&provenance).unwrap_or_default(),
        )
        .map_err(|e| LiveAudioError::Io {
            message: format!("failed to write provenance {prov_path_str}: {e}"),
        })?;

        Ok(json!({
            "output_path": out_path.display().to_string(),
            "provenance_path": prov_path_str,
            "output_sha256": output_sha256,
            "bot_joined": false,
            "duration_ms": duration_ms,
            "turns": self.turns,
        }))
    }
}
