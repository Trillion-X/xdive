//! Pattern 5: Single validated `SafetyConfig` loaded from `read-data/*.json`.
//!
//! Centralizes all tunable safety policies, thresholds, ranges, and boot-time validation
//! (`validate()`) across every guard and decider in `action-gate`.

use crate::acting_lock::{default_acting_lock_policy, ActingLockPolicy};
use crate::decisions::{default_decision_providers_config, DecisionProvidersConfig};
use crate::errors::{SafetyError, SafetyErrorCode, SafetyResult};
use crate::existing_owner_gate::{default_existing_owner_policy, ExistingOwnerPolicy};
use crate::invented_approval_guard::{default_approval_authorities_policy, ApprovalAuthoritiesPolicy};
use crate::policy::{default_policy, GatePolicy};
use crate::rlcd::{default_rlcd_config, RlcdConfig};
use crate::security_audit::{default_security_audit_policy, SecurityAuditPolicy};
use crate::splinter_workflow_guard::{
    default_canonical_workflow_policy, CanonicalWorkflowRegistryPolicy,
};
use crate::tool_policy::{default_tool_policy, ToolPolicyTable};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SafetyConfig {
    pub gate_policy: GatePolicy,
    pub tool_policies: ToolPolicyTable,
    pub rlcd: RlcdConfig,
    pub decision_providers: DecisionProvidersConfig,
    pub existing_owner: ExistingOwnerPolicy,
    pub approval_authorities: ApprovalAuthoritiesPolicy,
    pub canonical_workflows: CanonicalWorkflowRegistryPolicy,
    pub security_audit: SecurityAuditPolicy,
    pub acting_lock: ActingLockPolicy,
}

impl Default for SafetyConfig {
    fn default() -> Self {
        Self::from_embedded_defaults()
    }
}

impl SafetyConfig {
    /// Load all policies from shipped embedded `read-data/*.json` defaults and validate them.
    pub fn from_embedded_defaults() -> Self {
        Self {
            gate_policy: default_policy().clone(),
            tool_policies: default_tool_policy().clone(),
            rlcd: default_rlcd_config().clone(),
            decision_providers: default_decision_providers_config().clone(),
            existing_owner: default_existing_owner_policy().clone(),
            approval_authorities: default_approval_authorities_policy().clone(),
            canonical_workflows: default_canonical_workflow_policy().clone(),
            security_audit: default_security_audit_policy().clone(),
            acting_lock: default_acting_lock_policy().clone(),
        }
    }

    /// Load policies from a `read-data/` directory, falling back to embedded defaults for any absent file,
    /// and enforce `validate()` at boot.
    pub fn load_from_dir(read_data_dir: impl AsRef<Path>) -> SafetyResult<Self> {
        let dir = read_data_dir.as_ref();
        let mut cfg = Self::from_embedded_defaults();

        fn load_opt<T: for<'de> Deserialize<'de>>(path: &Path) -> SafetyResult<Option<T>> {
            if !path.is_file() {
                return Ok(None);
            }
            let raw = fs::read_to_string(path).map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::ConfigLoadFailed,
                    "config_read_failed",
                    format!("failed reading {}: {e}", path.display()),
                )
            })?;
            let parsed = serde_json::from_str::<T>(&raw).map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::ConfigLoadFailed,
                    "config_parse_failed",
                    format!("failed parsing {}: {e}", path.display()),
                )
            })?;
            Ok(Some(parsed))
        }

        if let Some(v) = load_opt(&dir.join("gate-policy.json"))? {
            cfg.gate_policy = v;
        }
        if let Some(v) = load_opt(&dir.join("tool-policies.json"))? {
            cfg.tool_policies = v;
        }
        if let Some(v) = load_opt(&dir.join("rlcd-decision.json"))? {
            cfg.rlcd = v;
        }
        if let Some(v) = load_opt(&dir.join("decision-providers.json"))? {
            cfg.decision_providers = v;
        }
        if let Some(v) = load_opt(&dir.join("existing-owner-gate.json"))? {
            cfg.existing_owner = v;
        }
        if let Some(v) = load_opt(&dir.join("approval-authorities.json"))? {
            cfg.approval_authorities = v;
        }
        if let Some(v) = load_opt(&dir.join("canonical-workflow-registry.json"))? {
            cfg.canonical_workflows = v;
        }
        if let Some(v) = load_opt(&dir.join("security-audit-phase-comparison.json"))? {
            cfg.security_audit = v;
        }
        if let Some(v) = load_opt(&dir.join("acting-lock.json"))? {
            cfg.acting_lock = v;
        }

        cfg.validate()?;
        Ok(cfg)
    }

    /// Pattern 5 & Pattern 12: Validate every threshold, numeric bound, marker, and regex at boot.
    pub fn validate(&self) -> SafetyResult<()> {
        if !self.gate_policy.threshold.is_finite()
            || !(0.0..=1.0).contains(&self.gate_policy.threshold)
        {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_gate_threshold",
                format!(
                    "gate_policy.threshold must be finite in [0.0, 1.0], got {}",
                    self.gate_policy.threshold
                ),
            ));
        }
        if !(2..=10).contains(&self.gate_policy.levels) {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_gate_levels",
                format!("gate_policy.levels must be in 2..=10, got {}", self.gate_policy.levels),
            ));
        }
        if self.gate_policy.typed_line_cap == 0 {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_typed_line_cap",
                "gate_policy.typed_line_cap must be > 0",
            ));
        }

        self.rlcd.validate()?;
        self.decision_providers.validate()?;
        self.existing_owner.validate()?;
        self.approval_authorities.validate()?;
        self.canonical_workflows.validate()?;
        self.security_audit.validate()?;
        self.acting_lock.validate()?;
        Ok(())
    }
}
