//! Pattern 5: DATA-driven configuration loaded from `read-data/rules.json` + `validate()`.

use crate::error::ScreenReadError;
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::Path;

pub const DEFAULT_RULES_JSON: &str = include_str!("../../../read-data/rules.json");

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct ScreenReadLimits {
    pub depth: usize,
    pub nodes: usize,
    pub characters: usize,
    pub poll_ms: u64,
}

impl Default for ScreenReadLimits {
    fn default() -> Self {
        Self {
            depth: 40,
            nodes: 4000,
            characters: 20_000,
            poll_ms: 1000,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(default)]
pub struct ScreenReadConfig {
    pub words: HashMap<String, String>,
    pub never_read_bundles: Vec<String>,
    pub never_read_title_words: Vec<String>,
    pub never_read_url_words: Vec<String>,
    pub secret_patterns: Vec<String>,
    pub text_roles: Vec<String>,
    pub text_attributes: Vec<String>,
    pub url_attributes: Vec<String>,
    pub wake_attributes: Vec<String>,
    pub limits: ScreenReadLimits,
}

impl Default for ScreenReadConfig {
    fn default() -> Self {
        Self {
            words: HashMap::new(),
            never_read_bundles: Vec::new(),
            never_read_title_words: Vec::new(),
            never_read_url_words: Vec::new(),
            secret_patterns: Vec::new(),
            text_roles: Vec::new(),
            text_attributes: Vec::new(),
            url_attributes: Vec::new(),
            wake_attributes: Vec::new(),
            limits: ScreenReadLimits::default(),
        }
    }
}

impl ScreenReadConfig {
    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, ScreenReadError> {
        let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| ScreenReadError::StorageIo {
            message: format!("failed to read rules config {}: {e}", path.as_ref().display()),
        })?;
        let cfg: Self = serde_json::from_str(&raw).map_err(|e| ScreenReadError::InvalidJson {
            message: e.to_string(),
        })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn load_default() -> Result<Self, ScreenReadError> {
        let cfg: Self =
            serde_json::from_str(DEFAULT_RULES_JSON).map_err(|e| ScreenReadError::InvalidJson {
                message: e.to_string(),
            })?;
        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> Result<(), ScreenReadError> {
        if self.limits.depth == 0 || self.limits.depth > 256 {
            return Err(ScreenReadError::ConfigValidation {
                field: "limits.depth".to_string(),
                reason: "must be in 1..=256".to_string(),
            });
        }
        if self.limits.nodes == 0 || self.limits.nodes > 100_000 {
            return Err(ScreenReadError::ConfigValidation {
                field: "limits.nodes".to_string(),
                reason: "must be in 1..=100000".to_string(),
            });
        }
        if self.limits.characters == 0 || self.limits.characters > 2_000_000 {
            return Err(ScreenReadError::ConfigValidation {
                field: "limits.characters".to_string(),
                reason: "must be in 1..=2000000".to_string(),
            });
        }
        if self.limits.poll_ms == 0 {
            return Err(ScreenReadError::ConfigValidation {
                field: "limits.poll_ms".to_string(),
                reason: "must be > 0".to_string(),
            });
        }
        for (i, pat) in self.secret_patterns.iter().enumerate() {
            if Regex::new(pat).is_err() {
                return Err(ScreenReadError::ConfigValidation {
                    field: format!("secret_patterns[{i}]"),
                    reason: format!("invalid regex: {pat}"),
                });
            }
        }
        Ok(())
    }

    pub fn should_skip_bundle(&self, bundle_id: &str) -> bool {
        let needle = bundle_id.trim();
        if needle.is_empty() {
            return false;
        }
        self.never_read_bundles
            .iter()
            .any(|b| b.eq_ignore_ascii_case(needle))
    }

    pub fn should_skip_title(&self, title: &str) -> bool {
        let low = title.to_lowercase();
        self.never_read_title_words
            .iter()
            .any(|w| !w.is_empty() && low.contains(&w.to_lowercase()))
    }

    pub fn should_skip_url(&self, url: &str) -> bool {
        let low = url.to_lowercase();
        self.never_read_url_words
            .iter()
            .any(|w| !w.is_empty() && low.contains(&w.to_lowercase()))
    }

    pub fn redact_secrets(&self, input: &str) -> String {
        let mut out = input.to_string();
        for pat in &self.secret_patterns {
            if let Ok(re) = Regex::new(pat) {
                out = re.replace_all(&out, "[removed]").into_owned();
            }
        }
        out
    }
}
