//! Leak-free held-out evaluation harness & adapter loop
//! (`held_out_eval_harness.py` 100% parity).
//!
//! Partitions benchmark fixtures into disjoint `tune` and `held_out` sets using
//! content-hash overlap detection. Fails closed if any tuning step touches a
//! `held_out` case, scores candidate loadouts strictly on untouched `held_out` cases,
//! and persists tamper-evident evaluation receipts atomically.

use crate::audit_ledger::{canonical_json_ascii, sha256_hex};
use crate::errors::{StepLogError, StepLogErrorCode, StepLogResult};
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

pub const DEFAULT_EVAL_HARNESS_JSON: &str =
    include_str!("../../../read-data/held-out-eval-harness-policy.json");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SeedEvalCase {
    pub case_id: String,
    pub split: String,
    pub prompt_summary: String,
    pub expected_label: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EvalHarnessPolicy {
    #[serde(default = "default_one")]
    pub schema_version: u32,
    #[serde(default)]
    pub policy_id: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub allowed_splits: Vec<String>,
    #[serde(default)]
    pub default_dataset_id: String,
    #[serde(default = "default_min_held")]
    pub min_held_out_cases: usize,
    #[serde(default)]
    pub max_regression_tolerance: f64,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
    #[serde(default)]
    pub seed_cases: Vec<SeedEvalCase>,
}

fn default_one() -> u32 {
    1
}
fn default_min_held() -> usize {
    3
}

impl EvalHarnessPolicy {
    pub fn validate(&self) -> StepLogResult<()> {
        if self.allowed_splits.is_empty() || self.min_held_out_cases == 0 {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_eval_policy",
                "allowed_splits must be non-empty and min_held_out_cases >= 1",
            ));
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| format!("eval harness error: {key}"))
    }
}

pub fn default_eval_harness_policy() -> &'static EvalHarnessPolicy {
    static POL: OnceLock<EvalHarnessPolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<EvalHarnessPolicy>(DEFAULT_EVAL_HARNESS_JSON)
            .expect("shipped read-data/held-out-eval-harness-policy.json must parse")
    })
}

pub fn case_content_hash(prompt_summary: &str, expected_label: &str) -> String {
    let norm = format!(
        "{}|{}",
        prompt_summary.trim().to_lowercase(),
        expected_label.trim().to_lowercase()
    );
    sha256_hex(&norm)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EvalCaseRecord {
    pub case_id: String,
    pub split: String,
    pub prompt_summary: String,
    pub expected_label: String,
    pub content_hash: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CaseEvalOutcome {
    pub case_id: String,
    pub expected: String,
    pub predicted: String,
    pub passed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EvalRunReceipt {
    pub loadout_id: String,
    pub split: String,
    pub total_cases: usize,
    pub passed_cases: usize,
    pub pass_rate: f64,
    pub results: Vec<CaseEvalOutcome>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedEvalHarness {
    schema_version: u32,
    revision: u64,
    digest: String,
    cases: Vec<EvalCaseRecord>,
    runs: Vec<EvalRunReceipt>,
}

#[derive(Debug)]
pub struct HeldOutEvalHarness {
    pub policy: EvalHarnessPolicy,
    pub store_path: Option<PathBuf>,
    allowed_splits: BTreeSet<String>,
    cases: BTreeMap<String, EvalCaseRecord>,
    tune_ids: BTreeSet<String>,
    held_out_ids: BTreeSet<String>,
    tune_hashes: BTreeSet<String>,
    held_out_hashes: BTreeSet<String>,
    runs: Vec<EvalRunReceipt>,
    revision: u64,
    digest: String,
}

impl HeldOutEvalHarness {
    pub fn new(
        store_path: Option<PathBuf>,
        policy: Option<EvalHarnessPolicy>,
    ) -> StepLogResult<Self> {
        let pol = policy.unwrap_or_else(|| default_eval_harness_policy().clone());
        pol.validate()?;
        let allowed_splits: BTreeSet<String> = pol.allowed_splits.iter().cloned().collect();
        let mut h = Self {
            policy: pol,
            store_path,
            allowed_splits,
            cases: BTreeMap::new(),
            tune_ids: BTreeSet::new(),
            held_out_ids: BTreeSet::new(),
            tune_hashes: BTreeSet::new(),
            held_out_hashes: BTreeSet::new(),
            runs: Vec::new(),
            revision: 0,
            digest: String::new(),
        };
        if h.store_path.as_ref().map(|p| p.exists()).unwrap_or(false) {
            h.load()?;
        } else {
            let seeds = h.policy.seed_cases.clone();
            for s in seeds {
                h.insert_case(&s.case_id, &s.split, &s.prompt_summary, &s.expected_label)?;
            }
            h.rebuild_indexes()?;
        }
        Ok(h)
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    pub fn tune_ids(&self) -> &BTreeSet<String> {
        &self.tune_ids
    }

    pub fn held_out_ids(&self) -> &BTreeSet<String> {
        &self.held_out_ids
    }

    fn insert_case(
        &mut self,
        case_id: &str,
        split: &str,
        prompt_summary: &str,
        expected_label: &str,
    ) -> StepLogResult<EvalCaseRecord> {
        if !self.allowed_splits.contains(split) {
            return Err(StepLogError::new(
                StepLogErrorCode::EvalInvalidSplit,
                "invalid_split",
                self.policy.reason("invalid_split"),
            )
            .with_context(json!({ "case_id": case_id, "split": split })));
        }
        if self.cases.contains_key(case_id) {
            return Err(StepLogError::new(
                StepLogErrorCode::EvalDuplicateCaseId,
                "duplicate_case_id",
                self.policy.reason("duplicate_case_id"),
            )
            .with_context(json!({ "case_id": case_id })));
        }
        let chash = case_content_hash(prompt_summary, expected_label);
        if (split == "held_out" && self.tune_hashes.contains(&chash))
            || (split == "tune" && self.held_out_hashes.contains(&chash))
        {
            return Err(StepLogError::new(
                StepLogErrorCode::EvalContentHashOverlap,
                "content_hash_overlap",
                self.policy.reason("content_hash_overlap"),
            )
            .with_context(json!({ "case_id": case_id, "content_hash": chash })));
        }
        let rec = EvalCaseRecord {
            case_id: case_id.to_string(),
            split: split.to_string(),
            prompt_summary: prompt_summary.to_string(),
            expected_label: expected_label.to_string(),
            content_hash: chash,
        };
        self.cases.insert(case_id.to_string(), rec.clone());
        Ok(rec)
    }

    fn rebuild_indexes(&mut self) -> StepLogResult<()> {
        let mut tune_ids = BTreeSet::new();
        let mut held_ids = BTreeSet::new();
        let mut tune_hashes = BTreeSet::new();
        let mut held_hashes = BTreeSet::new();

        for (cid, rec) in &self.cases {
            if rec.split == "tune" {
                tune_ids.insert(cid.clone());
                tune_hashes.insert(rec.content_hash.clone());
            } else {
                held_ids.insert(cid.clone());
                held_hashes.insert(rec.content_hash.clone());
            }
        }
        let overlap_count = tune_hashes.intersection(&held_hashes).count();
        if overlap_count > 0 {
            return Err(StepLogError::new(
                StepLogErrorCode::EvalContentHashOverlap,
                "content_hash_overlap",
                self.policy.reason("content_hash_overlap"),
            )
            .with_context(json!({ "overlap_count": overlap_count })));
        }
        self.tune_ids = tune_ids;
        self.held_out_ids = held_ids;
        self.tune_hashes = tune_hashes;
        self.held_out_hashes = held_hashes;
        self.recompute_digest();
        Ok(())
    }

    fn recompute_digest(&mut self) {
        let mut hasher = Sha256::new();
        let cases_vec: Vec<&EvalCaseRecord> = self.cases.values().collect();
        let cases_json = canonical_json_ascii(&json!(cases_vec));
        hasher.update(cases_json.as_bytes());
        for run in &self.runs {
            hasher.update(b"\n");
            hasher.update(canonical_json_ascii(&json!(run)).as_bytes());
        }
        self.digest = hex::encode(hasher.finalize());
    }

    pub fn register_case(
        &mut self,
        case_id: &str,
        split: &str,
        prompt_summary: &str,
        expected_label: &str,
        persist: bool,
    ) -> StepLogResult<EvalCaseRecord> {
        let rec = self.insert_case(case_id, split, prompt_summary, expected_label)?;
        self.revision += 1;
        self.rebuild_indexes()?;
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(rec)
    }

    /// O(k) fail-closed guard ensuring a tuning step never sees a held_out case.
    pub fn authorize_tuning_access(&self, case_ids: &[String]) -> StepLogResult<serde_json::Value> {
        for cid in case_ids {
            if self.held_out_ids.contains(cid) {
                return Err(StepLogError::new(
                    StepLogErrorCode::EvalHeldOutLeakageBlocked,
                    "held_out_leakage_blocked",
                    self.policy.reason("held_out_leakage_blocked"),
                )
                .with_context(json!({ "case_id": cid })));
            }
            if !self.tune_ids.contains(cid) {
                return Err(StepLogError::new(
                    StepLogErrorCode::EvalUnknownCase,
                    "unknown_case",
                    self.policy.reason("unknown_case"),
                )
                .with_context(json!({ "case_id": cid })));
            }
        }
        Ok(json!({ "allowed": true, "split": "tune", "case_count": case_ids.len() }))
    }

    /// Evaluate a candidate loadout exclusively on untouched `held_out` fixtures.
    pub fn evaluate_held_out<F>(
        &mut self,
        loadout_id: &str,
        mut predictor: F,
        case_ids: Option<&[String]>,
        persist: bool,
    ) -> StepLogResult<EvalRunReceipt>
    where
        F: FnMut(&EvalCaseRecord) -> String,
    {
        let target_ids: Vec<String> = match case_ids {
            Some(ids) => ids.to_vec(),
            None => self.held_out_ids.iter().cloned().collect(),
        };
        for cid in &target_ids {
            if self.tune_ids.contains(cid) {
                return Err(StepLogError::new(
                    StepLogErrorCode::EvalNonHeldOutInFinalEval,
                    "non_held_out_in_final_eval",
                    self.policy.reason("non_held_out_in_final_eval"),
                )
                .with_context(json!({ "case_id": cid })));
            }
            if !self.held_out_ids.contains(cid) {
                return Err(StepLogError::new(
                    StepLogErrorCode::EvalUnknownCase,
                    "unknown_case",
                    self.policy.reason("unknown_case"),
                )
                .with_context(json!({ "case_id": cid })));
            }
        }
        if target_ids.len() < self.policy.min_held_out_cases {
            return Err(StepLogError::new(
                StepLogErrorCode::EvalInsufficientHeldOutCases,
                "insufficient_held_out_cases",
                self.policy.reason("insufficient_held_out_cases"),
            )
            .with_context(json!({
                "provided": target_ids.len(),
                "required": self.policy.min_held_out_cases,
            })));
        }

        let mut passed = 0usize;
        let mut results = Vec::with_capacity(target_ids.len());
        for cid in &target_ids {
            let case = &self.cases[cid];
            let pred = predictor(case);
            let ok = pred == case.expected_label;
            if ok {
                passed += 1;
            }
            results.push(CaseEvalOutcome {
                case_id: cid.clone(),
                expected: case.expected_label.clone(),
                predicted: pred,
                passed: ok,
            });
        }
        let pass_rate = ((passed as f64 / target_ids.len() as f64) * 1_000_000.0).round() / 1_000_000.0;
        let receipt = EvalRunReceipt {
            loadout_id: loadout_id.to_string(),
            split: "held_out".to_string(),
            total_cases: target_ids.len(),
            passed_cases: passed,
            pass_rate,
            results,
        };
        self.runs.push(receipt.clone());
        self.revision += 1;
        self.recompute_digest();
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(receipt)
    }

    pub fn save(&self) -> StepLogResult<()> {
        let Some(ref path) = self.store_path else {
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent).map_err(|e| {
                    StepLogError::new(StepLogErrorCode::IoError, "mkdir_failed", e.to_string())
                })?;
            }
        }
        let payload = PersistedEvalHarness {
            schema_version: 1,
            revision: self.revision,
            digest: self.digest.clone(),
            cases: self.cases.values().cloned().collect(),
            runs: self.runs.clone(),
        };
        let mut raw = serde_json::to_string_pretty(&payload).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "serialize_failed", e.to_string())
        })?;
        raw.push('\n');
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = path.with_extension(format!("evalhar.{}.{}.tmp", std::process::id(), seq));
        let mut f = File::create(&tmp).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "tmp_create_failed", e.to_string())
        })?;
        f.write_all(raw.as_bytes()).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "tmp_write_failed", e.to_string())
        })?;
        f.sync_all().map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "tmp_fsync_failed", e.to_string())
        })?;
        drop(f);
        fs::rename(&tmp, path).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            StepLogError::new(StepLogErrorCode::IoError, "rename_failed", e.to_string())
        })?;
        Ok(())
    }

    pub fn load(&mut self) -> StepLogResult<()> {
        let Some(ref path) = self.store_path else {
            return Ok(());
        };
        let raw = fs::read_to_string(path).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "read_failed", e.to_string())
        })?;
        let data: PersistedEvalHarness = serde_json::from_str(&raw).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "parse_failed", e.to_string())
        })?;
        let persisted_digest = data.digest.trim().to_string();
        if persisted_digest.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "persisted_digest_missing",
                "Persisted eval harness store is missing its integrity digest",
            ));
        }
        self.revision = data.revision;
        self.cases.clear();
        self.tune_hashes.clear();
        self.held_out_hashes.clear();
        for c in data.cases {
            self.insert_case(&c.case_id, &c.split, &c.prompt_summary, &c.expected_label)?;
        }
        self.runs = data.runs;
        self.rebuild_indexes()?;
        if persisted_digest != self.digest {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "persisted_digest_mismatch",
                "Persisted eval harness digest does not match recomputed state",
            )
            .with_context(json!({
                "persisted_digest": persisted_digest,
                "computed_digest": self.digest,
            })));
        }
        Ok(())
    }
}

#[derive(Debug, Deserialize)]
pub struct EvalHarnessOpRequest {
    pub op: String, // "register_case" | "authorize_tuning" | "evaluate_held_out"
    #[serde(default)]
    pub store_path: Option<String>,
    #[serde(default)]
    pub case_id: String,
    #[serde(default)]
    pub split: String,
    #[serde(default)]
    pub prompt_summary: String,
    #[serde(default)]
    pub expected_label: String,
    #[serde(default)]
    pub case_ids: Option<Vec<String>>,
    #[serde(default)]
    pub loadout_id: String,
    #[serde(default)]
    pub predictions: BTreeMap<String, String>,
    #[serde(default = "default_true")]
    pub persist: bool,
    #[serde(default)]
    pub policy: Option<EvalHarnessPolicy>,
}

fn default_true() -> bool {
    true
}

pub fn handle_eval_harness_op(req: &EvalHarnessOpRequest) -> serde_json::Value {
    let mut h = match HeldOutEvalHarness::new(
        req.store_path.as_ref().map(PathBuf::from),
        req.policy.clone(),
    ) {
        Ok(x) => x,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    match req.op.as_str() {
        "register_case" => match h.register_case(
            &req.case_id,
            &req.split,
            &req.prompt_summary,
            &req.expected_label,
            req.persist,
        ) {
            Ok(rec) => json!({ "ok": true, "case": rec, "digest": h.digest() }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "authorize_tuning" => {
            let ids = req.case_ids.clone().unwrap_or_default();
            match h.authorize_tuning_access(&ids) {
                Ok(v) => json!({ "ok": true, "verdict": v }),
                Err(e) => json!({ "ok": false, "allowed": false, "error": e }),
            }
        }
        "evaluate_held_out" => match h.evaluate_held_out(
            &req.loadout_id,
            |case| {
                req.predictions
                    .get(&case.case_id)
                    .cloned()
                    .unwrap_or_default()
            },
            req.case_ids.as_deref(),
            req.persist,
        ) {
            Ok(receipt) => json!({ "ok": true, "receipt": receipt, "digest": h.digest() }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        other => json!({
            "ok": false,
            "error": StepLogError::new(StepLogErrorCode::InvalidInput, "unknown_op", format!("unsupported eval_harness op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_leakage_content_overlap_and_scores_held_out_strictly() {
        let dir = tempfile::tempdir().unwrap();
        let store = dir.path().join("eval.json");
        let mut h = HeldOutEvalHarness::new(Some(store.clone()), None).unwrap();

        // Tuning access allowed on tune cases, blocked fail-closed on held_out cases
        assert!(h.authorize_tuning_access(&["pf-tune-01".into()]).is_ok());
        assert_eq!(
            h.authorize_tuning_access(&["pf-held-01".into()]).unwrap_err().code,
            StepLogErrorCode::EvalHeldOutLeakageBlocked
        );

        // Content hash overlap across splits blocked
        assert_eq!(
            h.register_case(
                "pf-leak-99",
                "held_out",
                "Route local dictation turn under 1 ms decision budget",
                "local_route",
                false
            )
            .unwrap_err()
            .code,
            StepLogErrorCode::EvalContentHashOverlap
        );

        // Final eval rejects tune case
        assert_eq!(
            h.evaluate_held_out("loadout-v1", |c| c.expected_label.clone(), Some(&["pf-tune-01".into()]), false)
                .unwrap_err()
                .code,
            StepLogErrorCode::EvalNonHeldOutInFinalEval
        );

        // Clean held_out evaluation passes and persists atomically
        let receipt = h
            .evaluate_held_out("loadout-v1", |c| c.expected_label.clone(), None, true)
            .unwrap();
        assert_eq!(receipt.total_cases, 4);
        assert_eq!(receipt.passed_cases, 4);
        assert!((receipt.pass_rate - 1.0).abs() < 1e-9);

        let reloaded = HeldOutEvalHarness::new(Some(store.clone()), None).unwrap();
        assert_eq!(reloaded.digest(), h.digest());

        // Tampered or empty persisted digest fails closed on load()
        let mut raw_val: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&store).unwrap()).unwrap();
        raw_val["digest"] = json!("tampered-digest");
        fs::write(&store, serde_json::to_string_pretty(&raw_val).unwrap()).unwrap();
        assert_eq!(
            HeldOutEvalHarness::new(Some(store.clone()), None)
                .unwrap_err()
                .reason_code,
            "persisted_digest_mismatch"
        );
        raw_val["digest"] = json!("");
        fs::write(&store, serde_json::to_string_pretty(&raw_val).unwrap()).unwrap();
        assert_eq!(
            HeldOutEvalHarness::new(Some(store), None)
                .unwrap_err()
                .reason_code,
            "persisted_digest_missing"
        );
    }
}
