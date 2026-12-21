//! V18: Open-DATA talk-mode selector and mic-gate state machine (Pattern 2 + Pattern 5 + Pattern 81).
//!
//! Full Rust port of `talk_mode_state_machine.py`:
//! - Open DATA modes from `read-data/talk-mode-selector.json` (`press_once`, `hold_to_talk`,
//!   `per_press`, or any future DATA mode — zero closed mode enums!).
//! - Menu-bar choice projection, immediate next-press mode switching, quoted-words default recording,
//!   and atomic `fsync` + `rename` JSON persistence.

use crate::error::VoiceDeskError;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

pub const DEFAULT_TALK_MODE_JSON: &str =
    include_str!("../../../read-data/talk-mode-selector.json");

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct TalkModeSpec {
    pub mode_id: String,
    pub menu_label: String,
    pub description: String,
    pub closes_on_release: bool,
    pub closes_on_end_of_speech: bool,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct TalkModePolicy {
    pub schema_version: u32,
    pub policy_id: String,
    pub default_mode_id: String,
    #[serde(default)]
    pub default_quoted_source_confirmed: bool,
    #[serde(default)]
    pub default_quoted_words: String,
    #[serde(default)]
    pub modes: Vec<TalkModeSpec>,
    #[serde(default)]
    pub allowed_events: Vec<String>,
    #[serde(default)]
    pub reason_codes: HashMap<String, String>,
}

impl TalkModePolicy {
    pub fn load_default() -> Result<Self, VoiceDeskError> {
        let p: Self = serde_json::from_str(DEFAULT_TALK_MODE_JSON).map_err(|e| {
            VoiceDeskError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        p.validate()?;
        Ok(p)
    }

    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, VoiceDeskError> {
        let raw = fs::read_to_string(path.as_ref()).map_err(|e| VoiceDeskError::Io {
            message: format!("failed to read {}: {e}", path.as_ref().display()),
        })?;
        let p: Self = serde_json::from_str(&raw).map_err(|e| VoiceDeskError::InvalidJson {
            message: e.to_string(),
        })?;
        p.validate()?;
        Ok(p)
    }

    pub fn validate(&self) -> Result<(), VoiceDeskError> {
        if self.modes.is_empty() {
            return Err(VoiceDeskError::InvalidConfig {
                field: "modes".to_string(),
                reason: "must declare at least one talk mode".to_string(),
            });
        }
        if !self.modes.iter().any(|m| m.mode_id == self.default_mode_id) {
            return Err(VoiceDeskError::InvalidConfig {
                field: "default_mode_id".to_string(),
                reason: format!("'{}' is not present in modes", self.default_mode_id),
            });
        }
        if self.allowed_events.is_empty() {
            return Err(VoiceDeskError::InvalidConfig {
                field: "allowed_events".to_string(),
                reason: "must declare allowed_events".to_string(),
            });
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MenuBarChoice {
    pub mode_id: String,
    pub menu_label: String,
    pub description: String,
    pub selected: bool,
    pub is_default: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DefaultModeRow {
    pub default_mode_id: String,
    pub quoted_words: String,
    pub quoted_source_ref: String,
    pub confirmed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TalkModeEventOutcome {
    pub mode_id: String,
    pub event: String,
    pub mic_open: bool,
    pub action: String,
    pub turn_seq: u64,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(default)]
struct PersistedTalkMode {
    active_mode: String,
    default_mode: String,
    quoted_words: String,
    quoted_source_ref: String,
}

#[derive(Debug)]
pub struct TalkModeStateMachine {
    pub policy: TalkModePolicy,
    modes_by_id: HashMap<String, TalkModeSpec>,
    allowed_events: HashSet<String>,
    pub state_path: Option<PathBuf>,
    active_mode: String,
    default_mode: String,
    quoted_words: String,
    quoted_source_ref: String,
    mic_open: bool,
    turn_seq: u64,
}

impl TalkModeStateMachine {
    pub fn new(
        state_path: Option<PathBuf>,
        policy: Option<TalkModePolicy>,
    ) -> Result<Self, VoiceDeskError> {
        let pol = match policy {
            Some(p) => {
                p.validate()?;
                p
            }
            None => TalkModePolicy::load_default()?,
        };
        let modes_by_id: HashMap<String, TalkModeSpec> = pol
            .modes
            .iter()
            .map(|m| (m.mode_id.clone(), m.clone()))
            .collect();
        let allowed_events: HashSet<String> = pol.allowed_events.iter().cloned().collect();
        let active = pol.default_mode_id.clone();
        let quoted = pol.default_quoted_words.clone();

        let mut sm = Self {
            policy: pol,
            modes_by_id,
            allowed_events,
            state_path,
            active_mode: active.clone(),
            default_mode: active,
            quoted_words: quoted,
            quoted_source_ref: String::new(),
            mic_open: false,
            turn_seq: 0,
        };
        if let Some(ref p) = sm.state_path {
            if p.exists() {
                sm.load()?;
            }
        }
        Ok(sm)
    }

    pub fn active_mode(&self) -> &str {
        &self.active_mode
    }

    pub fn mic_open(&self) -> bool {
        self.mic_open
    }

    pub fn allowed_operations(&self) -> Vec<&'static str> {
        if self.mic_open {
            vec!["button_down", "button_up", "end_of_speech", "cancel", "select_mode"]
        } else {
            vec!["button_down", "cancel", "select_mode", "record_default_with_quote"]
        }
    }

    pub fn menu_bar_choices(&self) -> Vec<MenuBarChoice> {
        self.policy
            .modes
            .iter()
            .map(|m| MenuBarChoice {
                mode_id: m.mode_id.clone(),
                menu_label: m.menu_label.clone(),
                description: m.description.clone(),
                selected: m.mode_id == self.active_mode,
                is_default: m.mode_id == self.default_mode,
            })
            .collect()
    }

    pub fn select_mode(
        &mut self,
        mode_id: &str,
        persist: bool,
    ) -> Result<serde_json::Value, VoiceDeskError> {
        let mid = mode_id.trim().to_lowercase();
        if !self.modes_by_id.contains_key(&mid) {
            return Err(VoiceDeskError::UnknownTalkMode {
                mode_id: mid,
                allowed: self.policy.modes.iter().map(|m| m.mode_id.clone()).collect(),
            });
        }
        self.active_mode = mid;
        self.mic_open = false;
        if persist && self.state_path.is_some() {
            self.save()?;
        }
        Ok(json!({
            "active_mode": self.active_mode,
            "mic_open": self.mic_open,
            "menu_bar_choices": self.menu_bar_choices(),
        }))
    }

    pub fn record_default_with_quote(
        &mut self,
        mode_id: &str,
        quoted_words: &str,
        source_ref: &str,
        persist: bool,
    ) -> Result<DefaultModeRow, VoiceDeskError> {
        let mid = mode_id.trim().to_lowercase();
        if !self.modes_by_id.contains_key(&mid) {
            return Err(VoiceDeskError::UnknownTalkMode {
                mode_id: mid,
                allowed: self.policy.modes.iter().map(|m| m.mode_id.clone()).collect(),
            });
        }
        let quote = quoted_words.trim();
        let src = source_ref.trim();
        if quote.is_empty() || src.is_empty() {
            return Err(VoiceDeskError::MissingQuotedWords { mode_id: mid });
        }
        self.default_mode = mid.clone();
        self.active_mode = mid;
        self.quoted_words = quote.to_string();
        self.quoted_source_ref = src.to_string();
        if persist && self.state_path.is_some() {
            self.save()?;
        }
        Ok(self.read_default_row())
    }

    pub fn read_default_row(&self) -> DefaultModeRow {
        DefaultModeRow {
            default_mode_id: self.default_mode.clone(),
            quoted_words: self.quoted_words.clone(),
            quoted_source_ref: self.quoted_source_ref.clone(),
            confirmed: !self.quoted_words.is_empty() && !self.quoted_source_ref.is_empty(),
        }
    }

    pub fn handle_event(&mut self, event: &str) -> Result<TalkModeEventOutcome, VoiceDeskError> {
        let ev = event.trim().to_lowercase();
        if !self.allowed_events.contains(&ev) {
            return Err(VoiceDeskError::UnknownTalkEvent { event: ev });
        }
        let spec = self.modes_by_id.get(&self.active_mode).expect("valid active mode");
        let mut action = "noop";
        match ev.as_str() {
            "cancel" => {
                if self.mic_open {
                    self.mic_open = false;
                    action = "cancel_close";
                }
            }
            "button_down" => {
                if !self.mic_open {
                    self.mic_open = true;
                    self.turn_seq += 1;
                    action = "open_mic";
                } else if !spec.closes_on_release && !spec.closes_on_end_of_speech {
                    self.mic_open = false;
                    action = "close_and_commit";
                }
            }
            "button_up" => {
                if self.mic_open && spec.closes_on_release {
                    self.mic_open = false;
                    action = "close_and_commit";
                }
            }
            "end_of_speech" => {
                if self.mic_open && spec.closes_on_end_of_speech {
                    self.mic_open = false;
                    action = "close_and_commit";
                }
            }
            _ => {}
        }

        Ok(TalkModeEventOutcome {
            mode_id: self.active_mode.clone(),
            event: ev,
            mic_open: self.mic_open,
            action: action.to_string(),
            turn_seq: self.turn_seq,
        })
    }

    pub fn save(&self) -> Result<(), VoiceDeskError> {
        let Some(ref path) = self.state_path else {
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|e| VoiceDeskError::Io {
                message: format!("failed to create directory {}: {e}", parent.display()),
            })?;
        }
        let payload = serde_json::to_string_pretty(&PersistedTalkMode {
            active_mode: self.active_mode.clone(),
            default_mode: self.default_mode.clone(),
            quoted_words: self.quoted_words.clone(),
            quoted_source_ref: self.quoted_source_ref.clone(),
        })
        .map_err(|e| VoiceDeskError::Io {
            message: e.to_string(),
        })?;

        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let parent = path.parent().unwrap_or_else(|| Path::new("."));
        let tmp = parent.join(format!("talk-mode.{}.{nanos}.tmp", std::process::id()));
        let res = (|| -> std::io::Result<()> {
            let mut f = OpenOptions::new().create_new(true).write(true).open(&tmp)?;
            f.write_all(payload.as_bytes())?;
            f.sync_all()?;
            fs::rename(&tmp, path)?;
            Ok(())
        })();
        if let Err(e) = res {
            let _ = fs::remove_file(&tmp);
            return Err(VoiceDeskError::Io {
                message: format!("atomic save to {} failed: {e}", path.display()),
            });
        }
        Ok(())
    }

    pub fn load(&mut self) -> Result<(), VoiceDeskError> {
        let Some(ref path) = self.state_path else {
            return Ok(());
        };
        let raw = fs::read_to_string(path).map_err(|e| VoiceDeskError::Io {
            message: format!("failed to read {}: {e}", path.display()),
        })?;
        let data: PersistedTalkMode =
            serde_json::from_str(&raw).map_err(|e| VoiceDeskError::InvalidJson {
                message: e.to_string(),
            })?;
        let active = data.active_mode.trim().to_lowercase();
        let default = data.default_mode.trim().to_lowercase();
        if self.modes_by_id.contains_key(&active) {
            self.active_mode = active;
        }
        if self.modes_by_id.contains_key(&default) {
            self.default_mode = default;
        }
        self.quoted_words = data.quoted_words;
        self.quoted_source_ref = data.quoted_source_ref;
        Ok(())
    }
}
