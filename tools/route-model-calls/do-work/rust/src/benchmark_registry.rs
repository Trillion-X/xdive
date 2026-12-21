//! Generic one-pass action model benchmark registry & route eligibility gate.
//!
//! Full Rust parity for `do-work/one_pass_act_benchmark_registry.py`:
//! - Pattern 5: DATA `ActBenchmarkPolicy` + `validate()`
//! - Pattern 12: Positive finite metric guards + canonical SHA-256 digest verification
//! - Pattern 81: Open-DATA candidate statuses (zero closed enums)

use crate::errors::{canonical_json_bytes, Result, RouterError, RouterErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static ACTBENCH_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

pub const DEFAULT_ACT_BENCHMARK_POLICY_JSON: &str = r#"{
  "schema_version": 1,
  "policy_id": "one-pass-act-candidates-v53-v61",
  "target_plan_step": "V53",
  "allowed_statuses": [
    "eligible_local",
    "eligible_cloud_fallback",
    "reference_only_no_public_weights",
    "rejected_over_budget"
  ],
  "max_local_latency_ms": 250.0,
  "min_action_hz": 4.0,
  "reason_codes": {
    "missing_public_weights": "Candidate has no verified public weights and cannot be promoted to an executable local route.",
    "unknown_candidate": "Candidate identifier is not registered in the one-pass act benchmark ledger.",
    "duplicate_candidate": "Candidate identifier already exists in the benchmark ledger.",
    "invalid_status": "Candidate status is not permitted by policy.",
    "invalid_metrics": "Latency must be positive and action frequency must be positive.",
    "over_latency_budget": "Candidate latency exceeds the local interactive action budget.",
    "below_cadence_floor": "Candidate action cadence is below the minimum Hz floor."
  },
  "candidates": [
    {
      "candidate_id": "v61-skysurf-astra-ref",
      "display_name": "Skysurf / Astra one-pass act model",
      "source_step": "V61",
      "source_reference": "Voice plan V61 numbers appended to V53 (Dec 18 2026)",
      "latency_ms": 136.0,
      "action_hz": 10.0,
      "hardware_class": "datacenter_a100_80gb",
      "weights_public": false,
      "measured_locally": false,
      "status": "reference_only_no_public_weights",
      "notes": "Appended V61 numbers (136 ms on A100, ~10 Hz) to V53; held as reference-only until public weights exist for local measurement."
    },
    {
      "candidate_id": "v53-local-baseline-act",
      "display_name": "Local baseline one-pass act policy",
      "source_step": "V53",
      "source_reference": "V53 local route baseline",
      "latency_ms": 185.0,
      "action_hz": 5.4,
      "hardware_class": "unified_memory_workstation",
      "weights_public": true,
      "measured_locally": true,
      "status": "eligible_local",
      "notes": "Executable local baseline route within 250 ms latency ceiling and >= 4.0 Hz floor."
    }
  ]
}"#;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ActCandidate {
    pub candidate_id: String,
    #[serde(default)]
    pub display_name: String,
    #[serde(default)]
    pub source_step: String,
    #[serde(default)]
    pub source_reference: String,
    pub latency_ms: f64,
    pub action_hz: f64,
    #[serde(default = "default_unknown")]
    pub hardware_class: String,
    pub weights_public: bool,
    pub measured_locally: bool,
    pub status: String,
    #[serde(default)]
    pub notes: String,
}

fn default_unknown() -> String {
    "unknown".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActBenchmarkPolicy {
    pub schema_version: u32,
    pub policy_id: String,
    #[serde(default)]
    pub target_plan_step: String,
    pub allowed_statuses: Vec<String>,
    pub max_local_latency_ms: f64,
    pub min_action_hz: f64,
    pub reason_codes: BTreeMap<String, String>,
    #[serde(default)]
    pub candidates: Vec<ActCandidate>,
}

impl ActBenchmarkPolicy {
    pub fn default_policy() -> Result<Self> {
        let pol: Self = serde_json::from_str(DEFAULT_ACT_BENCHMARK_POLICY_JSON).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigParseError,
                "config_parse_error",
                format!("failed to parse embedded one-pass-act policy: {e}"),
            )
        })?;
        pol.validate()?;
        Ok(pol)
    }

    pub fn from_file(path: impl AsRef<Path>) -> Result<Self> {
        let p = path.as_ref();
        let raw = fs::read_to_string(p).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigIoError,
                "config_io_error",
                format!("failed to read {}: {e}", p.display()),
            )
        })?;
        let pol: Self = serde_json::from_str(&raw).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigParseError,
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
        if let Some(relative) = crate::resolve_read_data_file("one-pass-act-candidates.json") {
            return Self::from_file(&relative);
        }
        Self::default_policy()
    }

    pub fn validate(&self) -> Result<()> {
        if self.schema_version == 0 || self.policy_id.trim().is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "invalid_policy_header",
                "schema_version must be >= 1 and policy_id non-empty",
            ));
        }
        if !self.max_local_latency_ms.is_finite() || self.max_local_latency_ms <= 0.0 {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "invalid_latency_budget",
                "max_local_latency_ms must be finite and > 0",
            ));
        }
        if !self.min_action_hz.is_finite() || self.min_action_hz <= 0.0 {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "invalid_cadence_floor",
                "min_action_hz must be finite and > 0",
            ));
        }
        if self.allowed_statuses.is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::ConfigValidationError,
                "empty_allowed_statuses",
                "allowed_statuses must not be empty",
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
pub struct PromotionCheckResult {
    pub admitted: bool,
    pub candidate_id: String,
    pub latency_ms: f64,
    pub action_hz: f64,
    pub is_best_local: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ActiveLocalRoute {
    pub selected: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub latency_ms: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub action_hz: Option<f64>,
    pub eligible_count: usize,
    pub reference_only_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BenchmarkSummary {
    pub total_candidates: usize,
    pub ranked_ids: Vec<String>,
    pub eligible_local_ids: Vec<String>,
    pub reference_only_ids: Vec<String>,
    pub best_local_id: Option<String>,
    pub digest: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedRegistry {
    schema_version: u32,
    candidates: Vec<ActCandidate>,
    digest: String,
}

fn compute_registry_digest(rows: &[ActCandidate]) -> String {
    let val = serde_json::to_value(rows).unwrap_or(Value::Array(vec![]));
    let bytes = canonical_json_bytes(&val);
    let mut hasher = Sha256::new();
    hasher.update(&bytes);
    format!("{:x}", hasher.finalize())
}

#[derive(Debug, Clone)]
pub struct OnePassActBenchmarkRegistry {
    policy: ActBenchmarkPolicy,
    allowed_statuses: BTreeSet<String>,
    store_path: Option<PathBuf>,
    candidates: BTreeMap<String, ActCandidate>,
    ranked_all: Vec<String>,
    eligible_local: Vec<String>,
    reference_only: BTreeSet<String>,
    best_local_id: Option<String>,
    digest: String,
}

impl OnePassActBenchmarkRegistry {
    pub fn new(store_path: Option<PathBuf>, policy_path: Option<&Path>) -> Result<Self> {
        let policy = ActBenchmarkPolicy::load_default_or_path(policy_path)?;
        Self::from_policy(policy, store_path)
    }

    pub fn from_policy(policy: ActBenchmarkPolicy, store_path: Option<PathBuf>) -> Result<Self> {
        policy.validate()?;
        let allowed_statuses: BTreeSet<String> = policy.allowed_statuses.iter().cloned().collect();
        let initial = policy.candidates.clone();
        let mut reg = Self {
            policy,
            allowed_statuses,
            store_path,
            candidates: BTreeMap::new(),
            ranked_all: Vec::new(),
            eligible_local: Vec::new(),
            reference_only: BTreeSet::new(),
            best_local_id: None,
            digest: String::new(),
        };
        if reg.store_path.as_ref().is_some_and(|p| p.exists()) {
            reg.load()?;
        } else {
            for row in initial {
                reg.store_row(row, false)?;
            }
            reg.rebuild_indexes();
        }
        Ok(reg)
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    fn validate_row(&self, mut row: ActCandidate) -> Result<ActCandidate> {
        row.candidate_id = row.candidate_id.trim().to_string();
        if row.candidate_id.is_empty()
            || !row.latency_ms.is_finite()
            || !row.action_hz.is_finite()
            || row.latency_ms <= 0.0
            || row.action_hz <= 0.0
        {
            return Err(RouterError::new(
                RouterErrorCode::InvalidMetrics,
                "invalid_metrics",
                self.policy.reason("invalid_metrics"),
            )
            .with_context(json!({
                "candidate_id": row.candidate_id,
                "latency_ms": row.latency_ms,
                "action_hz": row.action_hz,
            })));
        }
        if !self.allowed_statuses.contains(&row.status) {
            return Err(RouterError::new(
                RouterErrorCode::InvalidStatus,
                "invalid_status",
                self.policy.reason("invalid_status"),
            )
            .with_context(json!({ "candidate_id": row.candidate_id, "status": row.status })));
        }
        if row.status == "eligible_local" && !row.weights_public {
            return Err(RouterError::new(
                RouterErrorCode::MissingPublicWeights,
                "missing_public_weights",
                self.policy.reason("missing_public_weights"),
            )
            .with_context(json!({ "candidate_id": row.candidate_id })));
        }
        if row.status == "eligible_local" && row.latency_ms > self.policy.max_local_latency_ms {
            return Err(RouterError::new(
                RouterErrorCode::OverLatencyBudget,
                "over_latency_budget",
                self.policy.reason("over_latency_budget"),
            )
            .with_context(json!({
                "candidate_id": row.candidate_id,
                "latency_ms": row.latency_ms,
                "max_ms": self.policy.max_local_latency_ms,
            })));
        }
        if row.status == "eligible_local" && row.action_hz < self.policy.min_action_hz {
            return Err(RouterError::new(
                RouterErrorCode::BelowCadenceFloor,
                "below_cadence_floor",
                self.policy.reason("below_cadence_floor"),
            )
            .with_context(json!({
                "candidate_id": row.candidate_id,
                "action_hz": row.action_hz,
                "min_hz": self.policy.min_action_hz,
            })));
        }
        if row.display_name.trim().is_empty() {
            row.display_name = row.candidate_id.clone();
        }
        Ok(row)
    }

    fn store_row(&mut self, row: ActCandidate, allow_replace: bool) -> Result<ActCandidate> {
        let clean = self.validate_row(row)?;
        if !allow_replace && self.candidates.contains_key(&clean.candidate_id) {
            return Err(RouterError::new(
                RouterErrorCode::DuplicateCandidate,
                "duplicate_candidate",
                self.policy.reason("duplicate_candidate"),
            )
            .with_context(json!({ "candidate_id": clean.candidate_id })));
        }
        self.candidates
            .insert(clean.candidate_id.clone(), clean.clone());
        Ok(clean)
    }

    fn rebuild_indexes(&mut self) {
        let mut ordered: Vec<&ActCandidate> = self.candidates.values().collect();
        ordered.sort_by(|a, b| {
            a.latency_ms
                .total_cmp(&b.latency_ms)
                .then_with(|| b.action_hz.total_cmp(&a.action_hz))
                .then_with(|| a.candidate_id.cmp(&b.candidate_id))
        });
        self.ranked_all = ordered.iter().map(|r| r.candidate_id.clone()).collect();
        self.eligible_local = ordered
            .iter()
            .filter(|r| r.status == "eligible_local" && r.weights_public && r.measured_locally)
            .map(|r| r.candidate_id.clone())
            .collect();
        self.reference_only = ordered
            .iter()
            .filter(|r| r.status == "reference_only_no_public_weights")
            .map(|r| r.candidate_id.clone())
            .collect();
        self.best_local_id = self.eligible_local.first().cloned();
        let sorted_rows: Vec<ActCandidate> = self.candidates.values().cloned().collect();
        self.digest = compute_registry_digest(&sorted_rows);
    }

    pub fn append_candidate(&mut self, row: ActCandidate, persist: bool) -> Result<ActCandidate> {
        let clean = self.store_row(row, false)?;
        self.rebuild_indexes();
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(clean)
    }

    pub fn get_candidate(&self, candidate_id: &str) -> Result<&ActCandidate> {
        self.candidates.get(candidate_id).ok_or_else(|| {
            RouterError::new(
                RouterErrorCode::UnknownCandidate,
                "unknown_candidate",
                self.policy.reason("unknown_candidate"),
            )
            .with_context(json!({ "candidate_id": candidate_id }))
        })
    }

    pub fn check_route_promotion(&self, candidate_id: &str) -> Result<PromotionCheckResult> {
        let rec = self.get_candidate(candidate_id)?;
        if !rec.weights_public || self.reference_only.contains(candidate_id) {
            return Err(RouterError::new(
                RouterErrorCode::MissingPublicWeights,
                "missing_public_weights",
                self.policy.reason("missing_public_weights"),
            )
            .with_context(json!({ "candidate_id": candidate_id, "status": rec.status })));
        }
        if rec.latency_ms > self.policy.max_local_latency_ms {
            return Err(RouterError::new(
                RouterErrorCode::OverLatencyBudget,
                "over_latency_budget",
                self.policy.reason("over_latency_budget"),
            )
            .with_context(json!({ "candidate_id": candidate_id, "latency_ms": rec.latency_ms })));
        }
        if rec.action_hz < self.policy.min_action_hz {
            return Err(RouterError::new(
                RouterErrorCode::BelowCadenceFloor,
                "below_cadence_floor",
                self.policy.reason("below_cadence_floor"),
            )
            .with_context(json!({ "candidate_id": candidate_id, "action_hz": rec.action_hz })));
        }
        Ok(PromotionCheckResult {
            admitted: true,
            candidate_id: candidate_id.to_string(),
            latency_ms: rec.latency_ms,
            action_hz: rec.action_hz,
            is_best_local: self.best_local_id.as_deref() == Some(candidate_id),
        })
    }

    pub fn select_active_local_route(&self) -> ActiveLocalRoute {
        match &self.best_local_id {
            None => ActiveLocalRoute {
                selected: None,
                latency_ms: None,
                action_hz: None,
                eligible_count: 0,
                reference_only_count: self.reference_only.len(),
            },
            Some(best_id) => {
                let rec = &self.candidates[best_id];
                ActiveLocalRoute {
                    selected: Some(rec.candidate_id.clone()),
                    latency_ms: Some(rec.latency_ms),
                    action_hz: Some(rec.action_hz),
                    eligible_count: self.eligible_local.len(),
                    reference_only_count: self.reference_only.len(),
                }
            }
        }
    }

    pub fn summary(&self) -> BenchmarkSummary {
        BenchmarkSummary {
            total_candidates: self.candidates.len(),
            ranked_ids: self.ranked_all.clone(),
            eligible_local_ids: self.eligible_local.clone(),
            reference_only_ids: self.reference_only.iter().cloned().collect(),
            best_local_id: self.best_local_id.clone(),
            digest: self.digest.clone(),
        }
    }

    pub fn save(&self) -> Result<()> {
        let Some(store_path) = &self.store_path else {
            return Ok(());
        };
        if let Some(parent) = store_path.parent() {
            fs::create_dir_all(parent).map_err(|e| {
                RouterError::new(
                    RouterErrorCode::StoreIoError,
                    "store_io_error",
                    format!("failed to create dir {}: {e}", parent.display()),
                )
            })?;
        }
        let payload = PersistedRegistry {
            schema_version: 1,
            candidates: self.candidates.values().cloned().collect(),
            digest: self.digest.clone(),
        };
        let raw = serde_json::to_string_pretty(&payload).map_err(|e| {
            RouterError::new(
                RouterErrorCode::StoreIoError,
                "store_serialize_error",
                format!("failed to serialize benchmark registry: {e}"),
            )
        })?;
        let parent = store_path.parent().unwrap_or_else(|| Path::new("."));
        let seq = ACTBENCH_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = parent.join(format!(".actbench-{}-{}.tmp", std::process::id(), seq));
        let res = (|| -> std::io::Result<()> {
            let mut f = fs::File::create(&tmp)?;
            f.write_all(raw.as_bytes())?;
            f.sync_all()?;
            fs::rename(&tmp, store_path)?;
            Ok(())
        })();
        if let Err(e) = res {
            let _ = fs::remove_file(&tmp);
            return Err(RouterError::new(
                RouterErrorCode::StoreIoError,
                "store_io_error",
                format!("failed atomic save to {}: {e}", store_path.display()),
            ));
        }
        Ok(())
    }

    pub fn load(&mut self) -> Result<()> {
        let Some(store_path) = &self.store_path else {
            return Ok(());
        };
        if !store_path.exists() {
            return Ok(());
        }
        let raw = fs::read_to_string(store_path).map_err(|e| {
            RouterError::new(
                RouterErrorCode::StoreIoError,
                "store_io_error",
                format!("failed to read {}: {e}", store_path.display()),
            )
        })?;
        let parsed: PersistedRegistry = serde_json::from_str(&raw).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigParseError,
                "store_parse_error",
                format!("invalid registry JSON in {}: {e}", store_path.display()),
            )
        })?;
        let mut next = BTreeMap::new();
        for row in parsed.candidates {
            let clean = self.validate_row(row)?;
            if next.contains_key(&clean.candidate_id) {
                return Err(RouterError::new(
                    RouterErrorCode::DuplicateCandidate,
                    "duplicate_candidate",
                    self.policy.reason("duplicate_candidate"),
                )
                .with_context(json!({ "candidate_id": clean.candidate_id })));
            }
            next.insert(clean.candidate_id.clone(), clean);
        }
        let ordered: Vec<ActCandidate> = next.values().cloned().collect();
        let computed = compute_registry_digest(&ordered);
        if parsed.digest.trim().is_empty() || parsed.digest != computed {
            return Err(RouterError::new(
                RouterErrorCode::DigestMismatch,
                "digest_mismatch",
                "persisted one-pass act benchmark digest is empty or does not match contents",
            )
            .with_context(json!({
                "expected_digest": parsed.digest,
                "computed_digest": computed,
            })));
        }
        self.candidates = next;
        self.rebuild_indexes();
        Ok(())
    }
}
