//! Open-DATA N-strike & stall escalation policy engine (`read-data/escalation-policy.json`).
//!
//! Tracks post-action AX verification failures and stalls, retains a bounded ring buffer
//! of failed steps, emits overlay + pause-auto-clicks directives on escalation, and
//! supports automatic reset on verified success.

use crate::errors::{Result, ScreenOpsError, ScreenOpsErrorCode};
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::fs;
use std::path::Path;

pub const DEFAULT_ESCALATION_POLICY_JSON: &str = r#"{
  "schema": "xdive.escalation-policy.v1",
  "description": "Open-DATA policy governing post-action AX verification timeouts and automatic N-strike / stall escalation to the active Coordinator or deep Brain.",
  "strike_limit": 2,
  "stall_timeout_ms": 10000,
  "verify_timeout_ms": 1500,
  "escalate_target": "coordinator",
  "emit_overlay_on_escalate": true,
  "overlay_label": "Needs review",
  "pause_auto_clicks_on_escalate": true,
  "max_failed_steps_retained": 2,
  "ax_snapshot_max_elements": 40,
  "reset_on_verified_success": true
}"#;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EscalationPolicy {
    pub schema: String,
    #[serde(default)]
    pub description: String,
    pub strike_limit: u32,
    pub stall_timeout_ms: u64,
    pub verify_timeout_ms: u64,
    /// Open-DATA escalation target string (Pattern 81 — zero closed enum).
    pub escalate_target: String,
    pub emit_overlay_on_escalate: bool,
    pub overlay_label: String,
    pub pause_auto_clicks_on_escalate: bool,
    pub max_failed_steps_retained: usize,
    pub ax_snapshot_max_elements: usize,
    pub reset_on_verified_success: bool,
}

impl EscalationPolicy {
    pub fn default_policy() -> Result<Self> {
        let pol: Self = serde_json::from_str(DEFAULT_ESCALATION_POLICY_JSON).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigParseError,
                "config_parse_error",
                format!("failed to parse embedded escalation policy: {e}"),
            )
        })?;
        pol.validate()?;
        Ok(pol)
    }

    pub fn from_file(path: impl AsRef<Path>) -> Result<Self> {
        let p = path.as_ref();
        let raw = fs::read_to_string(p).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigIoError,
                "config_io_error",
                format!("failed to read {}: {e}", p.display()),
            )
        })?;
        let pol: Self = serde_json::from_str(&raw).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigParseError,
                "config_parse_error",
                format!("invalid JSON in {}: {e}", p.display()),
            )
        })?;
        pol.validate()?;
        Ok(pol)
    }

    pub fn load_default_or_path(path: Option<&Path>) -> Result<Self> {
        if let Some(p) = path {
            return Self::from_file(p);
        }
        if let Some(relative) = crate::resolve_read_data_file("escalation-policy.json") {
            return Self::from_file(&relative);
        }
        Self::default_policy()
    }

    /// Pattern 5: validate escalation bounds at boot.
    pub fn validate(&self) -> Result<()> {
        if self.strike_limit == 0 {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "invalid_strike_limit",
                "strike_limit must be >= 1",
            ));
        }
        if self.stall_timeout_ms == 0 || self.verify_timeout_ms == 0 {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "invalid_timeouts",
                "stall_timeout_ms and verify_timeout_ms must be > 0",
            ));
        }
        if self.escalate_target.trim().is_empty() {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "empty_escalate_target",
                "escalate_target must be non-empty",
            ));
        }
        if self.max_failed_steps_retained == 0 || self.ax_snapshot_max_elements == 0 {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "invalid_retention_bounds",
                "max_failed_steps_retained and ax_snapshot_max_elements must be >= 1",
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FailedStepRecord {
    pub step_id: String,
    pub summary: String,
    pub reason: String,
    pub elapsed_ms: u64,
    pub verify_timed_out: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EscalationDecision {
    pub escalated: bool,
    pub reason: Option<String>,
    pub strike_count: u32,
    pub strike_limit: u32,
    pub escalate_target: Option<String>,
    pub emit_overlay: bool,
    pub overlay_label: Option<String>,
    pub pause_auto_clicks: bool,
    pub retained_failed_steps: Vec<FailedStepRecord>,
}

/// Deterministic tracker for post-action verification strikes & stall timeouts.
#[derive(Debug, Clone)]
pub struct EscalationTracker {
    policy: EscalationPolicy,
    strikes: u32,
    escalated: bool,
    auto_clicks_paused: bool,
    failed_steps: VecDeque<FailedStepRecord>,
    last_progress_ms: Option<u64>,
}

impl EscalationTracker {
    pub fn new(policy: EscalationPolicy) -> Result<Self> {
        policy.validate()?;
        Ok(Self {
            policy,
            strikes: 0,
            escalated: false,
            auto_clicks_paused: false,
            failed_steps: VecDeque::new(),
            last_progress_ms: None,
        })
    }

    pub fn policy(&self) -> &EscalationPolicy {
        &self.policy
    }

    pub fn strike_count(&self) -> u32 {
        self.strikes
    }

    pub fn is_escalated(&self) -> bool {
        self.escalated
    }

    pub fn auto_clicks_paused(&self) -> bool {
        self.auto_clicks_paused
    }

    pub fn record_verified_success(&mut self, now_ms: u64) -> EscalationDecision {
        self.last_progress_ms = Some(now_ms);
        if self.policy.reset_on_verified_success {
            self.strikes = 0;
            self.escalated = false;
            self.auto_clicks_paused = false;
            self.failed_steps.clear();
        }
        self.snapshot(None)
    }

    pub fn record_failure(
        &mut self,
        step_id: impl Into<String>,
        summary: impl Into<String>,
        reason: impl Into<String>,
        verify_elapsed_ms: u64,
        now_ms: u64,
    ) -> EscalationDecision {
        let verify_timed_out = verify_elapsed_ms >= self.policy.verify_timeout_ms;
        self.strikes = self.strikes.saturating_add(1);
        let rec = FailedStepRecord {
            step_id: step_id.into(),
            summary: summary.into(),
            reason: reason.into(),
            elapsed_ms: verify_elapsed_ms,
            verify_timed_out,
        };
        if self.failed_steps.len() >= self.policy.max_failed_steps_retained {
            self.failed_steps.pop_front();
        }
        self.failed_steps.push_back(rec);

        if self.last_progress_ms.is_none() {
            self.last_progress_ms = Some(now_ms);
        }

        let stalled = self
            .last_progress_ms
            .is_some_and(|last| now_ms.saturating_sub(last) >= self.policy.stall_timeout_ms);

        let trigger_reason = if self.strikes >= self.policy.strike_limit {
            Some("strike_limit_reached".to_string())
        } else if stalled {
            Some("stall_timeout_exceeded".to_string())
        } else {
            None
        };

        if trigger_reason.is_some() {
            self.escalated = true;
            if self.policy.pause_auto_clicks_on_escalate {
                self.auto_clicks_paused = true;
            }
        }
        self.snapshot(trigger_reason)
    }

    pub fn check_stall(&mut self, now_ms: u64) -> EscalationDecision {
        if let Some(last) = self.last_progress_ms {
            if now_ms.saturating_sub(last) >= self.policy.stall_timeout_ms {
                self.escalated = true;
                if self.policy.pause_auto_clicks_on_escalate {
                    self.auto_clicks_paused = true;
                }
                return self.snapshot(Some("stall_timeout_exceeded".to_string()));
            }
        }
        self.snapshot(None)
    }

    fn snapshot(&self, reason: Option<String>) -> EscalationDecision {
        EscalationDecision {
            escalated: self.escalated,
            reason,
            strike_count: self.strikes,
            strike_limit: self.policy.strike_limit,
            escalate_target: if self.escalated {
                Some(self.policy.escalate_target.clone())
            } else {
                None
            },
            emit_overlay: self.escalated && self.policy.emit_overlay_on_escalate,
            overlay_label: if self.escalated && self.policy.emit_overlay_on_escalate {
                Some(self.policy.overlay_label.clone())
            } else {
                None
            },
            pause_auto_clicks: self.auto_clicks_paused,
            retained_failed_steps: self.failed_steps.iter().cloned().collect(),
        }
    }
}
