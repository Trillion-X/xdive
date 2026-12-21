//! Bounded fault-to-patch RL oracle loop with budget, convergence, and rollback guards.
//!
//! Full Rust parity + L101 upgrade for `do-work/fault_to_patch_oracle_loop.py`.
//! Patterns applied:
//! - Pattern 1: Structured error taxonomy (`ScreenOpsError`)
//! - Pattern 5: DATA `FaultToPatchPolicy` + `validate()`
//! - Pattern 12: NaN/Inf/<=0 guards + O(1) incremental SHA-256 hash chain + verification on load
//! - Pattern 81: Open-DATA fault classes & adoption decisions (zero closed enums)

use crate::errors::{Result, ScreenOpsError, ScreenOpsErrorCode};
use crate::no_global_input_gate::canonical_json_bytes;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static F2P_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Embedded canonical default matching `read-data/fault-to-patch-oracle-policy.json`.
pub const DEFAULT_FAULT_PATCH_POLICY_JSON: &str = r#"{
  "schema_version": 1,
  "policy_id": "v71-fault-to-patch-and-live-oracle-rl-v53",
  "target_plan_step": "V53",
  "source_provenance": {
    "source_step": "V71",
    "reference_repo": "alesha-pro/llm.asm",
    "reference_commit": "3aa1d9f",
    "licence": "MIT",
    "adoption_decision": "ideas_carried_no_code_adoption",
    "claimed_footprint_kb": 113,
    "measured_footprint_kb": 1638,
    "footprint_claim_confirmed": false,
    "carried_ideas": [
      "bounded_fault_to_patch_loop",
      "live_oracle_deterministic_reward_scoring"
    ]
  },
  "max_patch_attempts": 3,
  "max_footprint_ratio_tolerance": 1.25,
  "reward_weights": {
    "oracle_pass": 1.0,
    "regression_penalty": -2.0,
    "attempt_step_penalty": -0.1
  },
  "allowed_fault_classes": [
    "selector_miss",
    "timing_race",
    "focus_drift",
    "bounds_clip",
    "schema_mismatch"
  ],
  "reason_codes": {
    "code_adoption_forbidden": "Reference source is marked ideas_carried_no_code_adoption; direct code copy is refused.",
    "unconfirmed_footprint_claim": "Claimed binary/bundle footprint diverges from measured footprint beyond tolerance.",
    "unknown_fault_class": "Fault class is not declared in the fault-to-patch policy.",
    "patch_attempt_budget_exhausted": "Bounded fault-to-patch attempt limit exceeded; halting loop fail-closed.",
    "missing_oracle_verdict": "Every patch attempt must be scored against a live deterministic oracle verdict."
  }
}"#;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SourceProvenance {
    pub source_step: String,
    pub reference_repo: String,
    pub reference_commit: String,
    pub licence: String,
    pub adoption_decision: String,
    pub claimed_footprint_kb: f64,
    pub measured_footprint_kb: f64,
    pub footprint_claim_confirmed: bool,
    #[serde(default)]
    pub carried_ideas: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RewardWeights {
    pub oracle_pass: f64,
    pub regression_penalty: f64,
    pub attempt_step_penalty: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FaultToPatchPolicy {
    pub schema_version: u32,
    pub policy_id: String,
    #[serde(default)]
    pub target_plan_step: String,
    pub source_provenance: SourceProvenance,
    pub max_patch_attempts: usize,
    pub max_footprint_ratio_tolerance: f64,
    pub reward_weights: RewardWeights,
    pub allowed_fault_classes: Vec<String>,
    pub reason_codes: BTreeMap<String, String>,
}

impl FaultToPatchPolicy {
    pub fn default_policy() -> Result<Self> {
        let pol: Self = serde_json::from_str(DEFAULT_FAULT_PATCH_POLICY_JSON).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigParseError,
                "config_parse_error",
                format!("failed to parse embedded fault-to-patch policy: {e}"),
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
                format!("failed to read policy {}: {e}", p.display()),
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
        if let Some(relative) = crate::resolve_read_data_file("fault-to-patch-oracle-policy.json") {
            return Self::from_file(&relative);
        }
        Self::default_policy()
    }

    /// Pattern 5 & Pattern 12: Validate all bounds and finite weights at boot.
    pub fn validate(&self) -> Result<()> {
        if self.schema_version == 0 || self.policy_id.trim().is_empty() {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "invalid_policy_header",
                "schema_version must be >= 1 and policy_id must be non-empty",
            ));
        }
        if self.max_patch_attempts == 0 || self.max_patch_attempts > 100 {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "invalid_max_patch_attempts",
                "max_patch_attempts must be in 1..=100",
            ));
        }
        if !self.max_footprint_ratio_tolerance.is_finite()
            || self.max_footprint_ratio_tolerance < 1.0
        {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "invalid_footprint_tolerance",
                "max_footprint_ratio_tolerance must be finite and >= 1.0",
            ));
        }
        let w = &self.reward_weights;
        if !w.oracle_pass.is_finite()
            || !w.regression_penalty.is_finite()
            || !w.attempt_step_penalty.is_finite()
        {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "non_finite_reward_weights",
                "all reward_weights must be finite numbers",
            ));
        }
        if self.allowed_fault_classes.is_empty() {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "empty_fault_classes",
                "allowed_fault_classes must not be empty",
            ));
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| key.to_string())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AdoptionBoundaryCheck {
    pub allowed: bool,
    pub action: String,
    pub adoption_decision: String,
    pub carried_ideas: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FootprintCheck {
    pub confirmed: bool,
    pub ratio: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PatchAttemptRequest {
    pub episode_id: String,
    pub fault_class: String,
    pub patch_id: String,
    pub oracle_passed: Option<bool>,
    #[serde(default)]
    pub introduced_regression: bool,
    #[serde(default = "default_true")]
    pub persist: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PatchAttemptStep {
    #[serde(default)]
    pub sequence: u64,
    pub episode_id: String,
    pub attempt: usize,
    pub fault_class: String,
    pub patch_id: String,
    pub oracle_passed: bool,
    pub introduced_regression: bool,
    pub reward: f64,
    pub status: String,
    #[serde(default)]
    pub rollback_required: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rollback_to_attempt: Option<usize>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EpisodeSummary {
    pub episode_id: String,
    pub attempts: usize,
    pub cumulative_attempts_used: usize,
    pub resolved: bool,
    pub converged: bool,
    pub needs_rollback: bool,
    pub last_clean_attempt: Option<usize>,
    pub total_reward: f64,
    pub remaining_budget: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RollbackReceipt {
    pub episode_id: String,
    pub rolled_back_from_attempt: usize,
    pub restored_to_attempt: usize,
    pub discarded_attempts: usize,
    pub cumulative_attempts_used: usize,
    pub remaining_budget: usize,
    pub digest: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedTrajectories {
    schema_version: u32,
    episodes: BTreeMap<String, Vec<PatchAttemptStep>>,
    #[serde(default)]
    attempts_used: BTreeMap<String, usize>,
    digest: String,
}

fn genesis_chain_hash() -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"fault-to-patch-genesis");
    format!("{:x}", hasher.finalize())
}

fn step_chain_update(prev_hash: &str, step: &PatchAttemptStep) -> String {
    let val = serde_json::to_value(step).unwrap_or(serde_json::Value::Null);
    let raw = canonical_json_bytes(&val);
    let mut hasher = Sha256::new();
    hasher.update(prev_hash.as_bytes());
    hasher.update(b"|");
    hasher.update(&raw);
    format!("{:x}", hasher.finalize())
}

fn recompute_chain_hash(episodes: &BTreeMap<String, Vec<PatchAttemptStep>>) -> String {
    let mut all_steps: Vec<&PatchAttemptStep> = episodes
        .values()
        .flat_map(|v| v.iter())
        .collect();
    all_steps.sort_by(|a, b| {
        a.sequence
            .cmp(&b.sequence)
            .then_with(|| a.episode_id.cmp(&b.episode_id))
            .then_with(|| a.attempt.cmp(&b.attempt))
    });
    let mut h = genesis_chain_hash();
    for st in all_steps {
        h = step_chain_update(&h, st);
    }
    h
}

fn round_n(v: f64, digits: i32) -> f64 {
    let factor = 10_f64.powi(digits);
    (v * factor).round() / factor
}

/// Bounded fault-to-patch controller with O(1) incremental trajectory digesting,
/// convergence tracking, and explicit rollback guards.
#[derive(Debug, Clone)]
pub struct FaultToPatchOracleLoop {
    policy: FaultToPatchPolicy,
    allowed_faults: BTreeSet<String>,
    store_path: Option<PathBuf>,
    episodes: BTreeMap<String, Vec<PatchAttemptStep>>,
    /// Cumulative attempts consumed per episode — monotonically increases even across rollbacks
    /// so rolling back can NEVER bypass `max_patch_attempts`.
    attempts_used: BTreeMap<String, usize>,
    next_sequence: u64,
    chain_hash: String,
}

impl FaultToPatchOracleLoop {
    pub fn new(store_path: Option<PathBuf>, policy_path: Option<&Path>) -> Result<Self> {
        let policy = FaultToPatchPolicy::load_default_or_path(policy_path)?;
        Self::from_policy(policy, store_path)
    }

    pub fn from_policy(policy: FaultToPatchPolicy, store_path: Option<PathBuf>) -> Result<Self> {
        policy.validate()?;
        let allowed_faults: BTreeSet<String> = policy.allowed_fault_classes.iter().cloned().collect();
        let mut controller = Self {
            policy,
            allowed_faults,
            store_path,
            episodes: BTreeMap::new(),
            attempts_used: BTreeMap::new(),
            next_sequence: 1,
            chain_hash: genesis_chain_hash(),
        };
        if controller.store_path.as_ref().is_some_and(|p| p.exists()) {
            controller.load()?;
        }
        Ok(controller)
    }

    pub fn policy(&self) -> &FaultToPatchPolicy {
        &self.policy
    }

    pub fn digest(&self) -> &str {
        &self.chain_hash
    }

    /// Fail closed if code adoption is attempted on an ideas-only provenance record.
    pub fn verify_adoption_boundary(&self, action: &str) -> Result<AdoptionBoundaryCheck> {
        let decision = &self.policy.source_provenance.adoption_decision;
        if action == "copy_code" && decision == "ideas_carried_no_code_adoption" {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::CodeAdoptionForbidden,
                "code_adoption_forbidden",
                self.policy.reason("code_adoption_forbidden"),
            )
            .with_context(json!({ "adoption_decision": decision })));
        }
        Ok(AdoptionBoundaryCheck {
            allowed: true,
            action: action.to_string(),
            adoption_decision: decision.clone(),
            carried_ideas: self.policy.source_provenance.carried_ideas.clone(),
        })
    }

    /// Fail closed when claimed footprint diverges from measured footprint beyond tolerance
    /// or when inputs are non-finite / non-positive (Pattern 12).
    pub fn verify_footprint_claim(&self, claimed_kb: f64, measured_kb: f64) -> Result<FootprintCheck> {
        if !claimed_kb.is_finite() || !measured_kb.is_finite() || claimed_kb <= 0.0 || measured_kb <= 0.0 {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::UnconfirmedFootprintClaim,
                "unconfirmed_footprint_claim",
                self.policy.reason("unconfirmed_footprint_claim"),
            )
            .with_context(json!({
                "claimed_kb": claimed_kb,
                "measured_kb": measured_kb,
            })));
        }
        let ratio = measured_kb / claimed_kb;
        let rounded = round_n(ratio, 3);
        if ratio > self.policy.max_footprint_ratio_tolerance {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::UnconfirmedFootprintClaim,
                "unconfirmed_footprint_claim",
                self.policy.reason("unconfirmed_footprint_claim"),
            )
            .with_context(json!({
                "claimed_kb": claimed_kb,
                "measured_kb": measured_kb,
                "ratio": rounded,
            })));
        }
        Ok(FootprintCheck {
            confirmed: true,
            ratio: rounded,
        })
    }

    /// Apply one bounded fault->patch->oracle step, enforcing:
    /// - deterministic oracle verdict required (`oracle_passed` is `Some(_)`)
    /// - known fault class from open DATA
    /// - bounded attempt budget (`<= max_patch_attempts`)
    /// - regression rollback tagging & O(1) incremental SHA-256 chain update
    pub fn record_patch_attempt(&mut self, req: PatchAttemptRequest) -> Result<PatchAttemptStep> {
        if req.episode_id.trim().is_empty() || req.patch_id.trim().is_empty() {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::InvalidInputData,
                "invalid_attempt_ids",
                "episode_id and patch_id must be non-empty",
            ));
        }
        let oracle_passed = req.oracle_passed.ok_or_else(|| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::MissingOracleVerdict,
                "missing_oracle_verdict",
                self.policy.reason("missing_oracle_verdict"),
            )
            .with_context(json!({ "episode_id": req.episode_id, "patch_id": req.patch_id }))
        })?;
        if !self.allowed_faults.contains(&req.fault_class) {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::UnknownFaultClass,
                "unknown_fault_class",
                self.policy.reason("unknown_fault_class"),
            )
            .with_context(json!({ "fault_class": req.fault_class })));
        }

        let cumulative = self
            .attempts_used
            .get(&req.episode_id)
            .copied()
            .unwrap_or_else(|| self.episodes.get(&req.episode_id).map(|v| v.len()).unwrap_or(0));
        let attempt_num = cumulative + 1;
        if attempt_num > self.policy.max_patch_attempts {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::PatchAttemptBudgetExhausted,
                "patch_attempt_budget_exhausted",
                self.policy.reason("patch_attempt_budget_exhausted"),
            )
            .with_context(json!({
                "episode_id": req.episode_id,
                "max_attempts": self.policy.max_patch_attempts,
                "cumulative_attempts_used": cumulative,
            })));
        }

        let w = &self.policy.reward_weights;
        let mut reward = 0.0_f64;
        if oracle_passed {
            reward += w.oracle_pass;
        }
        if req.introduced_regression {
            reward += w.regression_penalty;
        }
        reward += w.attempt_step_penalty * (attempt_num.saturating_sub(1) as f64);
        reward = round_n(reward, 6);

        let last_clean = self.episodes.get(&req.episode_id).and_then(|steps| {
            steps
                .iter()
                .rev()
                .find(|s| !s.introduced_regression)
                .map(|s| s.attempt)
        });
        let rollback_required = req.introduced_regression;
        let rollback_to_attempt = if rollback_required {
            Some(last_clean.unwrap_or(0))
        } else {
            None
        };

        let status = if oracle_passed && !req.introduced_regression {
            "resolved".to_string()
        } else {
            "retry_or_halt".to_string()
        };

        let seq = self.next_sequence;
        self.next_sequence = self.next_sequence.saturating_add(1);

        let step = PatchAttemptStep {
            sequence: seq,
            episode_id: req.episode_id.clone(),
            attempt: attempt_num,
            fault_class: req.fault_class,
            patch_id: req.patch_id,
            oracle_passed,
            introduced_regression: req.introduced_regression,
            reward,
            status,
            rollback_required,
            rollback_to_attempt,
        };

        self.attempts_used.insert(req.episode_id.clone(), attempt_num);
        self.episodes
            .entry(req.episode_id)
            .or_default()
            .push(step.clone());
        self.chain_hash = step_chain_update(&self.chain_hash, &step);

        if req.persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(step)
    }

    /// Roll back regressed tail attempts in an episode to the LAST clean checkpoint (matching
    /// `rollback_to_attempt`), without ever resetting cumulative `attempts_used` budget.
    pub fn rollback_regressed_tail(&mut self, episode_id: &str, persist: bool) -> Result<RollbackReceipt> {
        let steps = self.episodes.get_mut(episode_id).ok_or_else(|| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::RollbackNotAvailable,
                "rollback_not_available",
                format!("episode '{episode_id}' has no recorded attempts"),
            )
        })?;
        let last_attempt = steps.last().map(|s| s.attempt).unwrap_or(0);
        if !steps.last().is_some_and(|s| s.introduced_regression) {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::RollbackNotAvailable,
                "no_regression_to_rollback",
                format!("episode '{episode_id}' tail is not regressed"),
            ));
        }
        let keep_count = steps
            .iter()
            .rposition(|s| !s.introduced_regression)
            .map(|idx| idx + 1)
            .unwrap_or(0);
        let discarded = steps.len().saturating_sub(keep_count);
        let restored_to_attempt = if keep_count > 0 {
            steps[keep_count - 1].attempt
        } else {
            0
        };
        steps.truncate(keep_count);

        self.chain_hash = recompute_chain_hash(&self.episodes);
        let used = self
            .attempts_used
            .get(episode_id)
            .copied()
            .unwrap_or(last_attempt);
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(RollbackReceipt {
            episode_id: episode_id.to_string(),
            rolled_back_from_attempt: last_attempt,
            restored_to_attempt,
            discarded_attempts: discarded,
            cumulative_attempts_used: used,
            remaining_budget: self.policy.max_patch_attempts.saturating_sub(used),
            digest: self.chain_hash.clone(),
        })
    }

    pub fn episode_summary(&self, episode_id: &str) -> EpisodeSummary {
        let steps = self
            .episodes
            .get(episode_id)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let used = self
            .attempts_used
            .get(episode_id)
            .copied()
            .unwrap_or(steps.len());
        let total_reward = round_n(steps.iter().map(|s| s.reward).sum::<f64>(), 6);
        let resolved = steps.iter().any(|s| s.status == "resolved");
        let last_clean_attempt = steps
            .iter()
            .rev()
            .find(|s| !s.introduced_regression)
            .map(|s| s.attempt);
        let needs_rollback = steps.last().is_some_and(|s| s.introduced_regression);
        let converged = resolved && !needs_rollback;
        EpisodeSummary {
            episode_id: episode_id.to_string(),
            attempts: steps.len(),
            cumulative_attempts_used: used,
            resolved,
            converged,
            needs_rollback,
            last_clean_attempt,
            total_reward,
            remaining_budget: self.policy.max_patch_attempts.saturating_sub(used),
        }
    }

    pub fn save(&self) -> Result<()> {
        let Some(store_path) = &self.store_path else {
            return Ok(());
        };
        if let Some(parent) = store_path.parent() {
            fs::create_dir_all(parent).map_err(|e| {
                ScreenOpsError::new(
                    ScreenOpsErrorCode::StoreIoError,
                    "store_io_error",
                    format!("failed to create directory {}: {e}", parent.display()),
                )
            })?;
        }
        let payload = PersistedTrajectories {
            schema_version: 1,
            episodes: self.episodes.clone(),
            attempts_used: self.attempts_used.clone(),
            digest: self.chain_hash.clone(),
        };
        let serialized = serde_json::to_string_pretty(&payload).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::StoreIoError,
                "store_serialize_error",
                format!("failed to serialize trajectories: {e}"),
            )
        })?;
        let parent = store_path.parent().unwrap_or_else(|| Path::new("."));
        let seq = F2P_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp_path = parent.join(format!(".f2p-{}-{}.tmp", std::process::id(), seq));
        let write_result = (|| -> std::io::Result<()> {
            let mut file = fs::File::create(&tmp_path)?;
            file.write_all(serialized.as_bytes())?;
            file.sync_all()?;
            fs::rename(&tmp_path, store_path)?;
            Ok(())
        })();
        if let Err(e) = write_result {
            let _ = fs::remove_file(&tmp_path);
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::StoreIoError,
                "store_io_error",
                format!("failed atomic save to {}: {e}", store_path.display()),
            ));
        }
        Ok(())
    }

    /// Load trajectories and verify full SHA-256 chain hash integrity (Pattern 12).
    pub fn load(&mut self) -> Result<()> {
        let Some(store_path) = &self.store_path else {
            return Ok(());
        };
        if !store_path.exists() {
            return Ok(());
        }
        let raw = fs::read_to_string(store_path).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::StoreIoError,
                "store_io_error",
                format!("failed to read {}: {e}", store_path.display()),
            )
        })?;
        let parsed: PersistedTrajectories = serde_json::from_str(&raw).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::StoreCorruptionError,
                "store_corruption",
                format!("corrupt trajectory JSON in {}: {e}", store_path.display()),
            )
        })?;
        let recomputed = recompute_chain_hash(&parsed.episodes);
        if parsed.digest.trim().is_empty() || parsed.digest != recomputed {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::DigestMismatch,
                "digest_mismatch",
                "persisted trajectory digest is empty or does not match recomputed SHA-256 chain",
            )
            .with_context(json!({
                "expected_digest": parsed.digest,
                "recomputed_digest": recomputed,
            })));
        }
        let max_seq = parsed
            .episodes
            .values()
            .flat_map(|v| v.iter())
            .map(|s| s.sequence)
            .max()
            .unwrap_or(0);
        let mut used = parsed.attempts_used;
        for (ep, steps) in &parsed.episodes {
            let min_used = steps.iter().map(|s| s.attempt).max().unwrap_or(steps.len());
            let entry = used.entry(ep.clone()).or_insert(min_used);
            if *entry < min_used {
                *entry = min_used;
            }
        }
        self.episodes = parsed.episodes;
        self.attempts_used = used;
        self.next_sequence = max_seq.saturating_add(1);
        self.chain_hash = recomputed;
        Ok(())
    }
}
