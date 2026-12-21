//! Pattern 5: Single validated config structs for Frame Privacy Guard and Telemetry Logger.
//! Pattern 81: Open DATA redaction rules & privacy class definitions (zero closed enums).

use crate::errors::{PrivacyGateError, PrivacyGateErrorCode};
use serde::{Deserialize, Serialize};

pub const DEFAULT_LIT_THRESHOLD: u8 = 24;
pub const DEFAULT_MAX_LIT_OUTSIDE: f64 = 0.02;
pub const DEFAULT_GUARD_LIMIT: f64 = 0.005;
pub const DEFAULT_RECT_PAD: i32 = 6;
pub const DEFAULT_MAX_HELD_S: f64 = 2.0;
pub const DEFAULT_MAX_LOG_ENTRIES: usize = 64;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FramePrivacyConfig {
    #[serde(default = "default_lit")]
    pub lit_threshold: u8,
    #[serde(default = "default_guard_limit")]
    pub limit: f64,
    #[serde(default = "default_rect_pad")]
    pub rect_pad: i32,
    #[serde(default = "default_max_held_s")]
    pub max_held_s: f64,
    #[serde(default = "default_max_log_entries")]
    pub max_log_entries: usize,
}

fn default_lit() -> u8 { DEFAULT_LIT_THRESHOLD }
fn default_guard_limit() -> f64 { DEFAULT_GUARD_LIMIT }
fn default_rect_pad() -> i32 { DEFAULT_RECT_PAD }
fn default_max_held_s() -> f64 { DEFAULT_MAX_HELD_S }
fn default_max_log_entries() -> usize { DEFAULT_MAX_LOG_ENTRIES }

impl Default for FramePrivacyConfig {
    fn default() -> Self {
        Self {
            lit_threshold: default_lit(),
            limit: default_guard_limit(),
            rect_pad: default_rect_pad(),
            max_held_s: default_max_held_s(),
            max_log_entries: default_max_log_entries(),
        }
    }
}

impl FramePrivacyConfig {
    pub fn validate(&self) -> Result<(), PrivacyGateError> {
        if !self.limit.is_finite() || !(0.0..=1.0).contains(&self.limit) {
            return Err(PrivacyGateError::new(
                PrivacyGateErrorCode::InvalidConfig,
                format!("limit={} must be finite in [0.0, 1.0]", self.limit),
            ));
        }
        if !self.max_held_s.is_finite() || self.max_held_s < 0.0 {
            return Err(PrivacyGateError::new(
                PrivacyGateErrorCode::InvalidConfig,
                format!("max_held_s={} must be finite and >= 0", self.max_held_s),
            ));
        }
        if self.rect_pad < 0 || self.rect_pad > 512 {
            return Err(PrivacyGateError::new(
                PrivacyGateErrorCode::InvalidConfig,
                format!("rect_pad={} must be in [0..=512]", self.rect_pad),
            ));
        }
        if self.max_log_entries == 0 || self.max_log_entries > 65_536 {
            return Err(PrivacyGateError::new(
                PrivacyGateErrorCode::InvalidConfig,
                format!(
                    "max_log_entries={} must be in [1..=65536]",
                    self.max_log_entries
                ),
            ));
        }
        Ok(())
    }
}

/// Pattern 81: Open DATA secret/PII redaction rule.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RedactionRule {
    pub id: String,
    pub pattern: String,
    pub replacement: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TelemetryConfig {
    #[serde(default = "default_true")]
    pub enabled: bool,
    /// Maximum single JSONL file size in bytes before atomic size rotation (default 10 MiB).
    #[serde(default = "default_max_file_bytes")]
    pub max_file_bytes: u64,
    /// Maximum number of rotated archive files kept (`<session>.1.jsonl` .. `<session>.N.jsonl`).
    #[serde(default = "default_max_rotated_files")]
    pub max_rotated_files: usize,
    #[serde(default = "default_true")]
    pub redact_secrets: bool,
    #[serde(default = "default_sensitive_keys")]
    pub sensitive_key_substrings: Vec<String>,
    #[serde(default = "default_redaction_rules")]
    pub value_redaction_rules: Vec<RedactionRule>,
}

fn default_true() -> bool { true }
fn default_max_file_bytes() -> u64 { 10 * 1024 * 1024 }
fn default_max_rotated_files() -> usize { 5 }

fn default_sensitive_keys() -> Vec<String> {
    [
        "password",
        "passwd",
        "secret",
        "token",
        "api_key",
        "apikey",
        "authorization",
        "cookie",
        "private_key",
        "access_key",
        "refresh_key",
        "ssn",
        "credit_card",
        "card_number",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

fn default_redaction_rules() -> Vec<RedactionRule> {
    vec![
        RedactionRule {
            id: "bearer_token".into(),
            pattern: r"(?i)Bearer\s+[A-Za-z0-9\-._~+/]+=*".into(),
            replacement: "Bearer [REDACTED]".into(),
        },
        RedactionRule {
            id: "jwt".into(),
            pattern: r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b".into(),
            replacement: "[REDACTED_JWT]".into(),
        },
        RedactionRule {
            id: "openai_or_stripe_key".into(),
            pattern: r"\b(?:sk|pk|rk)_(?:live|test|proj|ant)?[A-Za-z0-9_-]{16,}\b|\bsk-[A-Za-z0-9_-]{20,}\b".into(),
            replacement: "[REDACTED_KEY]".into(),
        },
        RedactionRule {
            id: "github_token".into(),
            pattern: r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b".into(),
            replacement: "[REDACTED_GH_TOKEN]".into(),
        },
        RedactionRule {
            id: "aws_access_key".into(),
            pattern: r"\bAKIA[0-9A-Z]{16}\b".into(),
            replacement: "[REDACTED_AWS_KEY]".into(),
        },
        RedactionRule {
            id: "email_pii".into(),
            pattern: r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b".into(),
            replacement: "[REDACTED_EMAIL]".into(),
        },
        RedactionRule {
            id: "ssn_pii".into(),
            pattern: r"\b\d{3}-\d{2}-\d{4}\b".into(),
            replacement: "[REDACTED_SSN]".into(),
        },
    ]
}

impl Default for TelemetryConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            max_file_bytes: default_max_file_bytes(),
            max_rotated_files: default_max_rotated_files(),
            redact_secrets: true,
            sensitive_key_substrings: default_sensitive_keys(),
            value_redaction_rules: default_redaction_rules(),
        }
    }
}

impl TelemetryConfig {
    pub fn validate(&self) -> Result<(), PrivacyGateError> {
        if self.max_file_bytes < 128 {
            return Err(PrivacyGateError::new(
                PrivacyGateErrorCode::InvalidConfig,
                format!("max_file_bytes={} must be >= 128", self.max_file_bytes),
            ));
        }
        if self.max_rotated_files > 1000 {
            return Err(PrivacyGateError::new(
                PrivacyGateErrorCode::InvalidConfig,
                format!(
                    "max_rotated_files={} must be <= 1000",
                    self.max_rotated_files
                ),
            ));
        }
        for rule in &self.value_redaction_rules {
            regex::Regex::new(&rule.pattern).map_err(|e| {
                PrivacyGateError::new(
                    PrivacyGateErrorCode::InvalidRedactionPattern,
                    format!("invalid redaction rule '{}': {e}", rule.id),
                )
            })?;
        }
        Ok(())
    }
}
