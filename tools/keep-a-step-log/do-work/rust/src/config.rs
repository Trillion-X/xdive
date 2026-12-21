//! Pattern 5: Single validated `StepLogSuiteConfig` loaded from `read-data/*.json`.

use crate::audit_ledger::{default_audit_policy, AuditTablePolicy};
use crate::claim_verifier::{default_claim_rules, ClaimEvidenceRules};
use crate::disk_budget::{default_disk_budget_policy, DiskBudgetPolicy};
use crate::errors::{StepLogError, StepLogErrorCode, StepLogResult};
use crate::eval_harness::{default_eval_harness_policy, EvalHarnessPolicy};
use crate::history_timeline::{default_history_policy, HistoryTimelinePolicy};
use crate::owner_parity::{default_parity_matrix_policy, ParityMatrixPolicy};
use crate::progress_tab::{default_progress_tab_policy, ProgressTabPolicy};
use crate::step_check_view::{default_step_check_policy, StepCheckPolicy};
use crate::watch::{default_step_log_data, StepLogDataConfig};
use crate::PresencePolicy;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;

pub const DEFAULT_PRESENCE_POLICY_JSON: &str =
    include_str!("../../../read-data/presence-policy.json");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StepLogSuiteConfig {
    pub step_log: StepLogDataConfig,
    pub presence: PresencePolicy,
    pub audit_table: AuditTablePolicy,
    pub claim_evidence: ClaimEvidenceRules,
    pub disk_budget: DiskBudgetPolicy,
    pub eval_harness: EvalHarnessPolicy,
    pub history_timeline: HistoryTimelinePolicy,
    pub owner_parity: ParityMatrixPolicy,
    pub progress_tab: ProgressTabPolicy,
    pub step_check_view: StepCheckPolicy,
}

impl Default for StepLogSuiteConfig {
    fn default() -> Self {
        Self::from_embedded_defaults()
    }
}

impl StepLogSuiteConfig {
    pub fn from_embedded_defaults() -> Self {
        let presence: PresencePolicy = serde_json::from_str(DEFAULT_PRESENCE_POLICY_JSON)
            .expect("shipped read-data/presence-policy.json must parse");
        Self {
            step_log: default_step_log_data().clone(),
            presence,
            audit_table: default_audit_policy().clone(),
            claim_evidence: default_claim_rules().clone(),
            disk_budget: default_disk_budget_policy().clone(),
            eval_harness: default_eval_harness_policy().clone(),
            history_timeline: default_history_policy().clone(),
            owner_parity: default_parity_matrix_policy().clone(),
            progress_tab: default_progress_tab_policy().clone(),
            step_check_view: default_step_check_policy().clone(),
        }
    }

    pub fn load_from_dir(read_data_dir: impl AsRef<Path>) -> StepLogResult<Self> {
        let dir = read_data_dir.as_ref();
        let mut cfg = Self::from_embedded_defaults();

        fn load_opt<T: for<'de> Deserialize<'de>>(path: &Path) -> StepLogResult<Option<T>> {
            if !path.is_file() {
                return Ok(None);
            }
            let raw = fs::read_to_string(path).map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::ConfigLoadFailed,
                    "config_read_failed",
                    format!("failed reading {}: {e}", path.display()),
                )
            })?;
            let parsed = serde_json::from_str::<T>(&raw).map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::ConfigLoadFailed,
                    "config_parse_failed",
                    format!("failed parsing {}: {e}", path.display()),
                )
            })?;
            Ok(Some(parsed))
        }

        if let Some(v) = load_opt(&dir.join("step-log.json"))? {
            cfg.step_log = v;
        }
        if let Some(v) = load_opt(&dir.join("presence-policy.json"))? {
            cfg.presence = v;
        }
        if let Some(v) = load_opt(&dir.join("action-audit-table-policy.json"))? {
            cfg.audit_table = v;
        }
        if let Some(v) = load_opt(&dir.join("claim-evidence-rules.json"))? {
            cfg.claim_evidence = v;
        }
        if let Some(v) = load_opt(&dir.join("disk-growth-budget-policy.json"))? {
            cfg.disk_budget = v;
        }
        if let Some(v) = load_opt(&dir.join("held-out-eval-harness-policy.json"))? {
            cfg.eval_harness = v;
        }
        if let Some(v) = load_opt(&dir.join("history-timeline-view-policy.json"))? {
            cfg.history_timeline = v;
        }
        if let Some(v) = load_opt(&dir.join("competitor-owner-parity-matrix.json"))? {
            cfg.owner_parity = v;
        }
        if let Some(v) = load_opt(&dir.join("progress-checklist-tab-policy.json"))? {
            cfg.progress_tab = v;
        }
        if let Some(v) = load_opt(&dir.join("step-check-view.json"))? {
            cfg.step_check_view = v;
        }

        cfg.validate()?;
        Ok(cfg)
    }

    pub fn validate(&self) -> StepLogResult<()> {
        if !self.presence.stale_after_s.is_finite()
            || self.presence.stale_after_s <= 0.0
            || !self.presence.dissolving_after_s.is_finite()
            || self.presence.dissolving_after_s <= 0.0
        {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_presence_policy",
                "presence stale_after_s and dissolving_after_s must be finite and > 0",
            ));
        }
        self.audit_table.validate()?;
        self.claim_evidence.validate()?;
        self.disk_budget.validate()?;
        self.eval_harness.validate()?;
        self.history_timeline.validate()?;
        self.owner_parity.validate()?;
        self.progress_tab.validate()?;
        self.step_check_view.validate()?;
        Ok(())
    }
}
