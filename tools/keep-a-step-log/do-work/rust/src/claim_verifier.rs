//! V46-tl751: Deterministic, hooks-independent claim evidence verifier
//! (`claim_verifier.py` 100% parity).
//!
//! Ensures every factual claim cites its concrete file path + line number, database row ID,
//! and timestamp, and contains zero banned vague nouns (exempting backtick code spans).

use crate::errors::{StepLogError, StepLogErrorCode, StepLogResult};
use fancy_regex::Regex as FancyRegex;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::BTreeMap;
use std::sync::OnceLock;

pub const DEFAULT_CLAIM_RULES_JSON: &str =
    include_str!("../../../read-data/claim-evidence-rules.json");

fn backtick_span_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"`[^`]+`").unwrap())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClaimEvidenceRules {
    #[serde(default = "default_schema_v")]
    pub schema_version: String,
    #[serde(default = "default_true")]
    pub hooks_independent: bool,
    #[serde(default = "default_true")]
    pub exempt_backtick_code_spans: bool,
    #[serde(default)]
    pub banned_vague_terms: Vec<String>,
    #[serde(default)]
    pub required_citations: Vec<String>,
    #[serde(default)]
    pub patterns: BTreeMap<String, String>,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
}

fn default_schema_v() -> String {
    "1.0.0".to_string()
}
fn default_true() -> bool {
    true
}

impl ClaimEvidenceRules {
    pub fn validate(&self) -> StepLogResult<()> {
        for (name, pat) in &self.patterns {
            Regex::new(pat).map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::ConfigInvalid,
                    "invalid_citation_regex",
                    format!("invalid citation pattern '{name}': {e}"),
                )
            })?;
        }
        Ok(())
    }
}

pub fn default_claim_rules() -> &'static ClaimEvidenceRules {
    static RULES: OnceLock<ClaimEvidenceRules> = OnceLock::new();
    RULES.get_or_init(|| {
        serde_json::from_str::<ClaimEvidenceRules>(DEFAULT_CLAIM_RULES_JSON)
            .expect("shipped read-data/claim-evidence-rules.json must parse")
    })
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClaimViolationRecord {
    pub code: String,
    pub term: String,
    pub matched: String,
    pub span: Option<[usize; 2]>,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClaimVerifyResult {
    pub passed: bool,
    pub violations: Vec<ClaimViolationRecord>,
    pub citations: BTreeMap<String, Vec<String>>,
}

pub struct ClaimEvidenceVerifier {
    pub rules: ClaimEvidenceRules,
    banned: Vec<(String, FancyRegex)>,
    citations: BTreeMap<String, Regex>,
}

impl ClaimEvidenceVerifier {
    pub fn new(rules: Option<ClaimEvidenceRules>) -> StepLogResult<Self> {
        let cfg = rules.unwrap_or_else(|| default_claim_rules().clone());
        let mut banned = Vec::with_capacity(cfg.banned_vague_terms.len());
        for term in &cfg.banned_vague_terms {
            let pat = format!(
                r"(?i)(?<![A-Za-z0-9_-]){}(?![A-Za-z0-9_-])",
                regex::escape(term)
            );
            let re = FancyRegex::new(&pat).map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::ConfigInvalid,
                    "invalid_banned_term_regex",
                    format!("failed compiling banned term '{term}': {e}"),
                )
            })?;
            banned.push((term.clone(), re));
        }
        let mut citations = BTreeMap::new();
        for (name, pat) in &cfg.patterns {
            let re = Regex::new(pat).map_err(|e| {
                StepLogError::new(
                    StepLogErrorCode::ConfigInvalid,
                    "invalid_citation_regex",
                    format!("invalid citation pattern '{name}': {e}"),
                )
            })?;
            citations.insert(name.clone(), re);
        }
        Ok(Self {
            rules: cfg,
            banned,
            citations,
        })
    }

    fn strip_exempt_spans(&self, text: &str) -> String {
        if !self.rules.exempt_backtick_code_spans {
            return text.to_string();
        }
        backtick_span_re()
            .replace_all(text, |caps: &regex::Captures| " ".repeat(caps[0].len()))
            .into_owned()
    }

    pub fn verify(
        &self,
        text: &str,
        required_citations: Option<&[String]>,
    ) -> ClaimVerifyResult {
        let req: Vec<String> = match required_citations {
            Some(r) => r.to_vec(),
            None => self.rules.required_citations.clone(),
        };
        let prose = self.strip_exempt_spans(text);
        let mut violations = Vec::new();
        let vague_detail = self
            .rules
            .reason_codes
            .get("vague_term_used")
            .cloned()
            .unwrap_or_else(|| {
                "Claim used a banned vague noun instead of naming the concrete file, tool, or model.".to_string()
            });

        for (term, re) in &self.banned {
            let mut pos = 0usize;
            while pos <= prose.len() {
                match re.find_from_pos(&prose, pos) {
                    Ok(Some(m)) => {
                        violations.push(ClaimViolationRecord {
                            code: "vague_term_used".to_string(),
                            term: term.clone(),
                            matched: m.as_str().to_string(),
                            span: Some([m.start(), m.end()]),
                            detail: vague_detail.clone(),
                        });
                        pos = if m.end() == pos || m.start() == m.end() {
                            prose[m.end()..]
                                .chars()
                                .next()
                                .map(|c| m.end() + c.len_utf8())
                                .unwrap_or(prose.len() + 1)
                        } else {
                            m.end()
                        };
                    }
                    _ => break,
                }
            }
        }

        let mut found_citations = BTreeMap::new();
        for kind in &req {
            let matches: Vec<String> = match self.citations.get(kind) {
                Some(re) => re.find_iter(text).map(|m| m.as_str().to_string()).collect(),
                None => Vec::new(),
            };
            if matches.is_empty() {
                let code = format!("missing_{kind}");
                let detail = self
                    .rules
                    .reason_codes
                    .get(&code)
                    .cloned()
                    .unwrap_or_else(|| format!("Missing {kind} citation."));
                violations.push(ClaimViolationRecord {
                    code,
                    term: kind.clone(),
                    matched: String::new(),
                    span: None,
                    detail,
                });
            }
            found_citations.insert(kind.clone(), matches);
        }

        ClaimVerifyResult {
            passed: violations.is_empty(),
            violations,
            citations: found_citations,
        }
    }

    pub fn enforce(
        &self,
        text: &str,
        required_citations: Option<&[String]>,
    ) -> StepLogResult<ClaimVerifyResult> {
        let verdict = self.verify(text, required_citations);
        if !verdict.passed {
            let summary = verdict
                .violations
                .iter()
                .map(|v| format!("{}({})", v.code, v.term))
                .collect::<Vec<_>>()
                .join("; ");
            return Err(StepLogError::new(
                StepLogErrorCode::UngroundedClaim,
                "ungrounded_claim",
                format!("Claim failed evidence check: {summary}"),
            )
            .with_context(json!(verdict)));
        }
        Ok(verdict)
    }
}

#[derive(Debug, Deserialize)]
pub struct ClaimVerifyRequest {
    pub text: String,
    #[serde(default)]
    pub enforce: bool,
    #[serde(default)]
    pub required_citations: Option<Vec<String>>,
    #[serde(default)]
    pub rules: Option<ClaimEvidenceRules>,
}

pub fn handle_claim_verify(req: &ClaimVerifyRequest) -> serde_json::Value {
    let verifier = match ClaimEvidenceVerifier::new(req.rules.clone()) {
        Ok(v) => v,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    if req.enforce {
        match verifier.enforce(&req.text, req.required_citations.as_deref()) {
            Ok(v) => json!({ "ok": true, "verdict": v }),
            Err(e) => json!({ "ok": false, "error": e }),
        }
    } else {
        let v = verifier.verify(&req.text, req.required_citations.as_deref());
        json!({ "ok": true, "verdict": v })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verifies_grounded_claims_exempts_backticks_and_rejects_vague_terms() {
        let v = ClaimEvidenceVerifier::new(None).unwrap();

        let good = "Updated `step_log_engine` in src/audit_ledger.rs:42 for record:audit:101 at 2026-12-20T12:00:00Z.";
        let res = v.enforce(good, None).unwrap();
        assert!(res.passed);
        assert_eq!(res.citations["file_path_line"], vec!["src/audit_ledger.rs:42"]);
        assert_eq!(res.citations["database_row_id"], vec!["record:audit:101"]);

        // Vague term outside backticks fails closed
        let vague = "The worker updated src/audit_ledger.rs:42 for record:audit:101 at 2026-12-20T12:00:00Z.";
        let err = v.enforce(vague, None).unwrap_err();
        assert_eq!(err.code, StepLogErrorCode::UngroundedClaim);

        // Missing citations fails closed
        let missing = "All checks passed cleanly.";
        let res_missing = v.verify(missing, None);
        assert!(!res_missing.passed);
        assert_eq!(res_missing.violations.len(), 3);
    }

    #[test]
    fn zero_length_banned_term_over_multibyte_utf8_never_panics() {
        let mut rules = default_claim_rules().clone();
        rules.banned_vague_terms.push(String::new());
        let v = ClaimEvidenceVerifier::new(Some(rules)).unwrap();
        let text = "Проверка 🚀 日本語 src/lib.rs:10 record:audit:1 2026-12-20T12:00:00Z";
        let res = v.verify(text, None);
        assert!(!res.violations.is_empty());
    }
}
