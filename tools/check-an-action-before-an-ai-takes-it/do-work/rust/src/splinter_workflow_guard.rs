//! V46-tl777: Single-owner canonical workflow registry and splinter-copy detector/merger
//! (`splinter_workflow_guard.py` 100% parity).
//!
//! Reads similarity thresholds, stop-words, canonical job aliases, and fail-closed reason codes
//! from open DATA in `read-data/canonical-workflow-registry.json`.

use crate::decisions::canonical_json_ascii;
use crate::errors::{SafetyError, SafetyErrorCode, SafetyResult};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::OnceLock;

pub const DEFAULT_CANONICAL_WORKFLOW_JSON: &str =
    include_str!("../../../read-data/canonical-workflow-registry.json");

fn token_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[a-z0-9]+").unwrap())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CanonicalWorkflowRegistryPolicy {
    #[serde(default = "default_one")]
    pub schema_version: u32,
    #[serde(default)]
    pub owner_tool: String,
    #[serde(default = "default_intent_thresh")]
    pub intent_similarity_threshold: f64,
    #[serde(default = "default_step_thresh")]
    pub step_overlap_threshold: f64,
    #[serde(default)]
    pub stop_words: Vec<String>,
    #[serde(default)]
    pub canonical_job_aliases: BTreeMap<String, String>,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
}

fn default_one() -> u32 {
    1
}
fn default_intent_thresh() -> f64 {
    0.65
}
fn default_step_thresh() -> f64 {
    0.70
}

impl CanonicalWorkflowRegistryPolicy {
    pub fn validate(&self) -> SafetyResult<()> {
        if !self.intent_similarity_threshold.is_finite()
            || !(0.0..=1.0).contains(&self.intent_similarity_threshold)
        {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_intent_threshold",
                "intent_similarity_threshold must be finite in [0.0, 1.0]",
            ));
        }
        if !self.step_overlap_threshold.is_finite()
            || !(0.0..=1.0).contains(&self.step_overlap_threshold)
        {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_step_threshold",
                "step_overlap_threshold must be finite in [0.0, 1.0]",
            ));
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| format!("splinter workflow refused: {key}"))
    }
}

pub fn default_canonical_workflow_policy() -> &'static CanonicalWorkflowRegistryPolicy {
    static POL: OnceLock<CanonicalWorkflowRegistryPolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<CanonicalWorkflowRegistryPolicy>(DEFAULT_CANONICAL_WORKFLOW_JSON)
            .expect("shipped read-data/canonical-workflow-registry.json must parse")
    })
}

pub fn norm_slug(raw: &str) -> String {
    let lower = raw.to_lowercase();
    token_re()
        .find_iter(&lower)
        .map(|m| m.as_str())
        .collect::<Vec<_>>()
        .join("-")
}

fn tokenize(text: &str, stop_words: &BTreeSet<String>) -> BTreeSet<String> {
    let lower = text.to_lowercase();
    token_re()
        .find_iter(&lower)
        .map(|m| m.as_str().to_string())
        .filter(|tok| tok.len() > 1 && !stop_words.contains(tok))
        .collect()
}

fn jaccard(a: &BTreeSet<String>, b: &BTreeSet<String>) -> f64 {
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    let inter = a.intersection(b).count();
    if inter == 0 {
        return 0.0;
    }
    let union = a.union(b).count();
    (inter as f64) / (union as f64)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CanonicalWorkflowSpec {
    pub workflow_id: String,
    pub job_slug: String,
    #[serde(default)]
    pub intent: String,
    #[serde(default)]
    pub steps: Vec<String>,
    #[serde(default = "default_owner_scope")]
    pub owner_scope: String,
}

fn default_owner_scope() -> String {
    "shared".to_string()
}

impl CanonicalWorkflowSpec {
    pub fn step_tokens(&self) -> BTreeSet<String> {
        self.steps
            .iter()
            .filter(|s| !s.trim().is_empty())
            .map(|s| norm_slug(s))
            .collect()
    }

    pub fn fingerprint_sha256(&self) -> String {
        let norm_steps: Vec<String> = self.steps.iter().map(|s| norm_slug(s)).collect();
        let payload = json!({
            "job_slug": norm_slug(&self.job_slug),
            "steps": norm_steps,
            "workflow_id": self.workflow_id,
        });
        let compact = canonical_json_ascii(&payload);
        hex::encode(Sha256::digest(compact.as_bytes()))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorkflowRegistration {
    pub registered: bool,
    pub workflow_id: String,
    pub canonical_slug: String,
    pub fingerprint_sha256: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CandidateCheckVerdict {
    pub allowed: bool,
    pub code: String,
    pub canonical_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub canonical_slug: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub intent_similarity: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub step_overlap: Option<f64>,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SplinterMergeAction {
    pub splinter_id: String,
    pub merge_into_canonical_id: String,
    pub reason_code: String,
    pub splinter_fingerprint_sha256: String,
    pub action: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SplinterSweepPlan {
    pub canonical_count: usize,
    pub splinter_count: usize,
    pub canonical: Vec<WorkflowRegistration>,
    pub merges: Vec<SplinterMergeAction>,
    pub sweep_receipt_sha256: String,
}

pub struct SplinterWorkflowGuard {
    pub policy: CanonicalWorkflowRegistryPolicy,
    stop_words: BTreeSet<String>,
    aliases: BTreeMap<String, String>,
    canonical_by_slug: BTreeMap<String, CanonicalWorkflowSpec>,
    canonical_by_id: BTreeMap<String, CanonicalWorkflowSpec>,
    intent_index: BTreeMap<String, BTreeSet<String>>,
    step_index: BTreeMap<String, BTreeSet<String>>,
}

impl SplinterWorkflowGuard {
    pub fn new(policy: Option<CanonicalWorkflowRegistryPolicy>) -> Self {
        let pol = policy.unwrap_or_else(|| default_canonical_workflow_policy().clone());
        let stop_words: BTreeSet<String> = pol.stop_words.iter().cloned().collect();
        let aliases: BTreeMap<String, String> = pol
            .canonical_job_aliases
            .iter()
            .map(|(k, v)| (norm_slug(k), norm_slug(v)))
            .collect();
        Self {
            policy: pol,
            stop_words,
            aliases,
            canonical_by_slug: BTreeMap::new(),
            canonical_by_id: BTreeMap::new(),
            intent_index: BTreeMap::new(),
            step_index: BTreeMap::new(),
        }
    }

    pub fn resolve_slug(&self, job_slug: &str) -> String {
        let n = norm_slug(job_slug);
        self.aliases.get(&n).cloned().unwrap_or(n)
    }

    pub fn check_candidate(&self, candidate: &CanonicalWorkflowSpec) -> CandidateCheckVerdict {
        let raw_slug = norm_slug(&candidate.job_slug);
        let resolved = self.resolve_slug(&raw_slug);

        if self.canonical_by_id.contains_key(&candidate.workflow_id) {
            return CandidateCheckVerdict {
                allowed: true,
                code: "canonical_owner_update".to_string(),
                canonical_id: candidate.workflow_id.clone(),
                canonical_slug: None,
                candidate_id: None,
                intent_similarity: None,
                step_overlap: None,
                message: "Updating existing canonical workflow owner in place.".to_string(),
            };
        }

        if let Some(owner) = self.canonical_by_slug.get(&resolved) {
            let code = if resolved != raw_slug {
                "alias_job_collision"
            } else {
                "exact_job_collision"
            };
            return CandidateCheckVerdict {
                allowed: false,
                code: code.to_string(),
                canonical_id: owner.workflow_id.clone(),
                canonical_slug: Some(resolved),
                candidate_id: Some(candidate.workflow_id.clone()),
                intent_similarity: None,
                step_overlap: None,
                message: self.policy.reason(code),
            };
        }

        let cand_intent = tokenize(&candidate.intent, &self.stop_words);
        let cand_steps = candidate.step_tokens();

        for (owner_id, owner_spec) in &self.canonical_by_id {
            if let Some(owner_intent) = self.intent_index.get(owner_id) {
                let score = jaccard(&cand_intent, owner_intent);
                if score >= self.policy.intent_similarity_threshold {
                    return CandidateCheckVerdict {
                        allowed: false,
                        code: "intent_splinter_detected".to_string(),
                        canonical_id: owner_spec.workflow_id.clone(),
                        canonical_slug: None,
                        candidate_id: Some(candidate.workflow_id.clone()),
                        intent_similarity: Some((score * 10_000.0).round() / 10_000.0),
                        step_overlap: None,
                        message: self.policy.reason("intent_splinter_detected"),
                    };
                }
            }
            if let Some(owner_steps) = self.step_index.get(owner_id) {
                let score = jaccard(&cand_steps, owner_steps);
                if score >= self.policy.step_overlap_threshold {
                    return CandidateCheckVerdict {
                        allowed: false,
                        code: "step_fingerprint_splinter_detected".to_string(),
                        canonical_id: owner_spec.workflow_id.clone(),
                        canonical_slug: None,
                        candidate_id: Some(candidate.workflow_id.clone()),
                        intent_similarity: None,
                        step_overlap: Some((score * 10_000.0).round() / 10_000.0),
                        message: self.policy.reason("step_fingerprint_splinter_detected"),
                    };
                }
            }
        }

        CandidateCheckVerdict {
            allowed: true,
            code: "novel_canonical_job".to_string(),
            canonical_id: candidate.workflow_id.clone(),
            canonical_slug: None,
            candidate_id: None,
            intent_similarity: None,
            step_overlap: None,
            message: "Candidate introduces a distinct canonical job.".to_string(),
        }
    }

    pub fn register_canonical(
        &mut self,
        spec: CanonicalWorkflowSpec,
    ) -> SafetyResult<WorkflowRegistration> {
        if spec.workflow_id.trim().is_empty() || spec.job_slug.trim().is_empty() {
            return Err(SafetyError::new(
                SafetyErrorCode::MissingCanonicalId,
                "missing_canonical_id",
                self.policy.reason("missing_canonical_id"),
            ));
        }
        let verdict = self.check_candidate(&spec);
        if !verdict.allowed {
            return Err(SafetyError::new(
                SafetyErrorCode::SplinterWorkflowDetected,
                verdict.code.clone(),
                verdict.message.clone(),
            )
            .with_context(json!(verdict)));
        }
        let norm = self.resolve_slug(&spec.job_slug);
        let fp = spec.fingerprint_sha256();
        let wid = spec.workflow_id.clone();
        self.intent_index
            .insert(wid.clone(), tokenize(&spec.intent, &self.stop_words));
        self.step_index.insert(wid.clone(), spec.step_tokens());
        self.canonical_by_slug.insert(norm.clone(), spec.clone());
        self.canonical_by_id.insert(wid.clone(), spec);
        Ok(WorkflowRegistration {
            registered: true,
            workflow_id: wid,
            canonical_slug: norm,
            fingerprint_sha256: fp,
        })
    }

    pub fn plan_splinter_sweep(
        &mut self,
        workflows: &[CanonicalWorkflowSpec],
    ) -> SafetyResult<SplinterSweepPlan> {
        let mut canonical = Vec::new();
        let mut merges = Vec::new();
        for spec in workflows {
            let verdict = self.check_candidate(spec);
            if verdict.allowed {
                let reg = self.register_canonical(spec.clone())?;
                canonical.push(reg);
            } else {
                merges.push(SplinterMergeAction {
                    splinter_id: spec.workflow_id.clone(),
                    merge_into_canonical_id: verdict.canonical_id,
                    reason_code: verdict.code,
                    splinter_fingerprint_sha256: spec.fingerprint_sha256(),
                    action: "fold_unique_steps_then_retire_splinter".to_string(),
                });
            }
        }
        let body = json!({ "canonical": canonical, "merges": merges });
        let compact = canonical_json_ascii(&body);
        let receipt_sha = hex::encode(Sha256::digest(compact.as_bytes()));
        Ok(SplinterSweepPlan {
            canonical_count: canonical.len(),
            splinter_count: merges.len(),
            canonical,
            merges,
            sweep_receipt_sha256: receipt_sha,
        })
    }
}

#[derive(Debug, Deserialize)]
pub struct SplinterWorkflowOpRequest {
    pub op: String, // "check" | "plan_sweep" | "resolve_slug"
    #[serde(default)]
    pub existing: Vec<CanonicalWorkflowSpec>,
    #[serde(default)]
    pub candidate: Option<CanonicalWorkflowSpec>,
    #[serde(default)]
    pub workflows: Vec<CanonicalWorkflowSpec>,
    #[serde(default)]
    pub job_slug: String,
    #[serde(default)]
    pub policy: Option<CanonicalWorkflowRegistryPolicy>,
}

pub fn handle_splinter_workflow_op(req: &SplinterWorkflowOpRequest) -> serde_json::Value {
    let mut guard = SplinterWorkflowGuard::new(req.policy.clone());
    for spec in &req.existing {
        let _ = guard.register_canonical(spec.clone());
    }
    match req.op.as_str() {
        "resolve_slug" => json!({ "ok": true, "resolved_slug": guard.resolve_slug(&req.job_slug) }),
        "check" => match &req.candidate {
            Some(c) => json!({ "ok": true, "verdict": guard.check_candidate(c) }),
            None => json!({
                "ok": false,
                "error": SafetyError::new(SafetyErrorCode::InvalidInput, "missing_candidate", "check requires candidate")
            }),
        },
        "plan_sweep" => match guard.plan_splinter_sweep(&req.workflows) {
            Ok(plan) => json!({ "ok": true, "plan": plan }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        other => json!({
            "ok": false,
            "error": SafetyError::new(SafetyErrorCode::InvalidInput, "unknown_op", format!("unsupported splinter_workflow op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_alias_intent_and_step_splinters_and_plans_sweep() {
        let mut guard = SplinterWorkflowGuard::new(None);
        let canonical = CanonicalWorkflowSpec {
            workflow_id: "wf:keep-a-thing".into(),
            job_slug: "keep-a-thing".into(),
            intent: "ingest media bytes into files and record facts row".into(),
            steps: vec!["hash-bytes".into(), "upload-b2".into(), "write-row".into()],
            owner_scope: "shared".into(),
        };
        let alias_splinter = CanonicalWorkflowSpec {
            workflow_id: "wf:ingest-media-v2".into(),
            job_slug: "ingest-media".into(),
            intent: "completely different text".into(),
            steps: vec!["alpha".into()],
            owner_scope: "shared".into(),
        };
        let intent_splinter = CanonicalWorkflowSpec {
            workflow_id: "wf:media-keeper".into(),
            job_slug: "media-keeper".into(),
            intent: "ingest media bytes into files and record facts row".into(),
            steps: vec!["x".into()],
            owner_scope: "shared".into(),
        };
        let step_splinter = CanonicalWorkflowSpec {
            workflow_id: "wf:copy-steps".into(),
            job_slug: "totally-different-slug".into(),
            intent: "unrelated prose description".into(),
            steps: vec!["hash-bytes".into(), "upload-b2".into(), "write-row".into()],
            owner_scope: "shared".into(),
        };

        let plan = guard
            .plan_splinter_sweep(&[canonical, alias_splinter, intent_splinter, step_splinter])
            .unwrap();
        assert_eq!(plan.canonical_count, 1);
        assert_eq!(plan.splinter_count, 3);
        assert_eq!(plan.merges[0].reason_code, "alias_job_collision");
        assert_eq!(plan.merges[1].reason_code, "intent_splinter_detected");
        assert_eq!(plan.merges[2].reason_code, "step_fingerprint_splinter_detected");
        assert_eq!(plan.sweep_receipt_sha256.len(), 64);

        // Regression test: missing canonical ID inside sweep fails closed instead of silently dropping!
        let bad = CanonicalWorkflowSpec {
            workflow_id: String::new(),
            job_slug: "orphan".into(),
            intent: "bad".into(),
            steps: vec![],
            owner_scope: "shared".into(),
        };
        let err = guard.plan_splinter_sweep(&[bad]).unwrap_err();
        assert_eq!(err.code, SafetyErrorCode::MissingCanonicalId);
    }
}
