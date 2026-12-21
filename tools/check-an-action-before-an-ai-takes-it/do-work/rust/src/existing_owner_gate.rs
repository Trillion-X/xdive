//! V46-tl744: Hooks-independent gate requiring a verified search over existing workflows,
//! skills, and tools before authoring new code (`existing_owner_gate.py` 100% parity).
//!
//! All thresholds, required scopes, stop words, and failure codes come from open BUDAG DATA in
//! `read-data/existing-owner-gate.json`. Caches tokenized catalog indices on catalog revision
//! (decide once on change, never re-scan per check).

use crate::errors::{SafetyError, SafetyErrorCode, SafetyResult};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;
use std::sync::OnceLock;

pub const DEFAULT_EXISTING_OWNER_JSON: &str =
    include_str!("../../../read-data/existing-owner-gate.json");

fn token_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[a-z0-9]+").unwrap())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExistingOwnerPolicy {
    #[serde(default = "default_schema_v")]
    pub schema_version: String,
    #[serde(default = "default_true")]
    pub actor_symmetry: bool,
    #[serde(default = "default_true")]
    pub hooks_independent: bool,
    #[serde(default = "default_ttl")]
    pub search_receipt_ttl_seconds: f64,
    #[serde(default = "default_one")]
    pub min_queries_required: usize,
    #[serde(default = "default_scopes")]
    pub min_catalog_scopes_required: Vec<String>,
    #[serde(default = "default_overlap")]
    pub duplicate_overlap_threshold: f64,
    #[serde(default = "default_min_tok_len")]
    pub min_token_length: usize,
    #[serde(default)]
    pub stop_words: Vec<String>,
    #[serde(default)]
    pub write_target_extensions: Vec<String>,
    #[serde(default)]
    pub allowed_override_fields: Vec<String>,
    #[serde(default)]
    pub fail_closed_reason_codes: BTreeMap<String, String>,
}

fn default_schema_v() -> String {
    "1.0.0".to_string()
}
fn default_true() -> bool {
    true
}
fn default_ttl() -> f64 {
    900.0
}
fn default_one() -> usize {
    1
}
fn default_scopes() -> Vec<String> {
    vec![
        "tools".to_string(),
        "skills".to_string(),
        "workflows".to_string(),
    ]
}
fn default_overlap() -> f64 {
    0.55
}
fn default_min_tok_len() -> usize {
    3
}

impl ExistingOwnerPolicy {
    pub fn validate(&self) -> SafetyResult<()> {
        if !self.duplicate_overlap_threshold.is_finite()
            || !(0.0..=1.0).contains(&self.duplicate_overlap_threshold)
        {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_overlap_threshold",
                format!(
                    "duplicate_overlap_threshold must be finite in [0.0, 1.0], got {}",
                    self.duplicate_overlap_threshold
                ),
            ));
        }
        if !self.search_receipt_ttl_seconds.is_finite() || self.search_receipt_ttl_seconds <= 0.0 {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "invalid_receipt_ttl",
                "search_receipt_ttl_seconds must be finite and > 0",
            ));
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.fail_closed_reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| format!("existing owner gate refused: {key}"))
    }
}

pub fn default_existing_owner_policy() -> &'static ExistingOwnerPolicy {
    static POL: OnceLock<ExistingOwnerPolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<ExistingOwnerPolicy>(DEFAULT_EXISTING_OWNER_JSON)
            .expect("shipped read-data/existing-owner-gate.json must parse")
    })
}

fn tokenize(text: &str, min_len: usize, stop_words: &BTreeSet<String>) -> BTreeSet<String> {
    let lower = text.to_lowercase();
    token_re()
        .find_iter(&lower)
        .map(|m| m.as_str().to_string())
        .filter(|tok| tok.len() >= min_len && !stop_words.contains(tok))
        .collect()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OwnerCatalogEntry {
    pub owner_id: String,
    pub kind: String, // "tools" | "skills" | "workflows"
    pub name: String,
    pub summary: String,
    pub location: String,
    #[serde(default)]
    pub capabilities: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SearchBeforeWriteReceipt {
    pub receipt_id: String,
    pub actor_id: String,
    pub query: String,
    pub scopes_searched: Vec<String>,
    pub catalog_digest: String,
    pub searched_at: f64,
    #[serde(default)]
    pub matched_owner_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct OwnerCollisionMatch {
    pub owner_id: String,
    pub kind: String,
    pub name: String,
    pub location: String,
    pub overlap: f64,
    pub shared_tokens: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ExtensionJustification {
    pub owner_id: String,
    pub gap_reason: String,
    pub extends_existing: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VerifyBeforeWriteResult {
    pub allowed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skipped_non_code_ext: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receipt_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub extended_owner_id: Option<String>,
    pub collisions: Vec<OwnerCollisionMatch>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ExistingOwnerCatalog {
    #[serde(default)]
    pub entries: Vec<OwnerCatalogEntry>,
    #[serde(skip)]
    digest_cache: Option<String>,
}

impl ExistingOwnerCatalog {
    pub fn new(entries: Vec<OwnerCatalogEntry>) -> Self {
        Self {
            entries,
            digest_cache: None,
        }
    }

    pub fn add(&mut self, entry: OwnerCatalogEntry) {
        self.entries.push(entry);
        self.digest_cache = None;
    }

    pub fn load_tools_directory(&mut self, tools_dir: impl AsRef<Path>) -> usize {
        let root = tools_dir.as_ref();
        if !root.is_dir() {
            return 0;
        }
        let mut children: Vec<_> = match fs::read_dir(root) {
            Ok(rd) => rd.filter_map(|e| e.ok()).map(|e| e.path()).collect(),
            Err(_) => return 0,
        };
        children.sort();
        let mut added = 0usize;
        for child in children {
            if !child.is_dir() {
                continue;
            }
            let Some(name) = child.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if name.starts_with('.') {
                continue;
            }
            let manifest = child.join("what-this-tool-does-and-how-to-run-it.json");
            let mut summary = name.replace('-', " ");
            if manifest.is_file() {
                if let Ok(raw_text) = fs::read_to_string(&manifest) {
                    if let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw_text) {
                        if let Some(s) = val
                            .get("summary")
                            .or_else(|| val.get("description"))
                            .or_else(|| val.get("what"))
                            .and_then(|v| v.as_str())
                        {
                            if !s.trim().is_empty() {
                                summary = s.to_string();
                            }
                        }
                    }
                }
            }
            self.add(OwnerCatalogEntry {
                owner_id: format!("tool:{name}"),
                kind: "tools".to_string(),
                name: name.to_string(),
                summary,
                location: child.to_string_lossy().to_string(),
                capabilities: Vec::new(),
            });
            added += 1;
        }
        added
    }

    pub fn digest(&mut self) -> String {
        if let Some(ref cached) = self.digest_cache {
            return cached.clone();
        }
        let mut sorted: Vec<&OwnerCatalogEntry> = self.entries.iter().collect();
        sorted.sort_by(|a, b| a.kind.cmp(&b.kind).then_with(|| a.owner_id.cmp(&b.owner_id)));
        let mut h = Sha256::new();
        for e in sorted {
            let line = format!(
                "{}|{}|{}|{}|{}\n",
                e.kind,
                e.owner_id,
                e.name,
                e.summary,
                e.capabilities.join(" ")
            );
            h.update(line.as_bytes());
        }
        let hex_full = hex::encode(h.finalize());
        let short = hex_full[..16].to_string();
        self.digest_cache = Some(short.clone());
        short
    }
}

pub struct ExistingOwnerGate {
    pub catalog: ExistingOwnerCatalog,
    pub policy: ExistingOwnerPolicy,
    stop_words: BTreeSet<String>,
    required_scopes: BTreeSet<String>,
    write_exts: BTreeSet<String>,
    indexed_digest: Option<String>,
    token_index: Vec<(OwnerCatalogEntry, BTreeSet<String>)>,
}

impl ExistingOwnerGate {
    pub fn new(catalog: ExistingOwnerCatalog, policy: Option<ExistingOwnerPolicy>) -> Self {
        let pol = policy.unwrap_or_else(|| default_existing_owner_policy().clone());
        let stop_words: BTreeSet<String> = pol.stop_words.iter().map(|w| w.to_lowercase()).collect();
        let required_scopes: BTreeSet<String> = pol.min_catalog_scopes_required.iter().cloned().collect();
        let write_exts: BTreeSet<String> = pol
            .write_target_extensions
            .iter()
            .map(|e| e.to_lowercase())
            .collect();
        Self {
            catalog,
            policy: pol,
            stop_words,
            required_scopes,
            write_exts,
            indexed_digest: None,
            token_index: Vec::new(),
        }
    }

    fn ensure_index(&mut self) {
        let cur = self.catalog.digest();
        if self.indexed_digest.as_deref() != Some(cur.as_str()) {
            self.token_index = self
                .catalog
                .entries
                .iter()
                .map(|entry| {
                    let text = format!(
                        "{} {} {}",
                        entry.name,
                        entry.summary,
                        entry.capabilities.join(" ")
                    );
                    let toks = tokenize(&text, self.policy.min_token_length, &self.stop_words);
                    (entry.clone(), toks)
                })
                .collect();
            self.indexed_digest = Some(cur);
        }
    }

    fn score_tokens(
        &mut self,
        q_tokens: &BTreeSet<String>,
        allowed_scopes: Option<&BTreeSet<String>>,
    ) -> Vec<OwnerCollisionMatch> {
        if q_tokens.is_empty() {
            return Vec::new();
        }
        self.ensure_index();
        let mut hits: Vec<OwnerCollisionMatch> = Vec::new();
        for (entry, e_tokens) in &self.token_index {
            if let Some(scopes) = allowed_scopes {
                if !scopes.contains(&entry.kind) {
                    continue;
                }
            }
            if e_tokens.is_empty() {
                continue;
            }
            let shared: Vec<String> = q_tokens.intersection(e_tokens).cloned().collect();
            if shared.is_empty() {
                continue;
            }
            let denom = q_tokens.len().min(e_tokens.len()) as f64;
            let overlap = (shared.len() as f64) / denom;
            if overlap >= self.policy.duplicate_overlap_threshold {
                let rounded = (overlap * 10_000.0).round() / 10_000.0;
                hits.push(OwnerCollisionMatch {
                    owner_id: entry.owner_id.clone(),
                    kind: entry.kind.clone(),
                    name: entry.name.clone(),
                    location: entry.location.clone(),
                    overlap: rounded,
                    shared_tokens: shared,
                });
            }
        }
        hits.sort_by(|a, b| {
            b.overlap
                .total_cmp(&a.overlap)
                .then_with(|| a.owner_id.cmp(&b.owner_id))
        });
        hits
    }

    pub fn search_existing(
        &mut self,
        actor_id: &str,
        query: &str,
        scopes: Option<&[String]>,
        now_s: f64,
    ) -> (SearchBeforeWriteReceipt, Vec<OwnerCollisionMatch>) {
        let scope_set: BTreeSet<String> = match scopes {
            Some(s) if !s.is_empty() => s.iter().cloned().collect(),
            _ => self.required_scopes.clone(),
        };
        let q_tokens = tokenize(query, self.policy.min_token_length, &self.stop_words);
        let matches = self.score_tokens(&q_tokens, Some(&scope_set));
        let digest = self.catalog.digest();
        let mut h = Sha256::new();
        h.update(format!("{actor_id}|{query}|{digest}|{now_s}").as_bytes());
        let rid = &hex::encode(h.finalize())[..16];
        let receipt = SearchBeforeWriteReceipt {
            receipt_id: format!("owner-search:{rid}"),
            actor_id: actor_id.to_string(),
            query: query.to_string(),
            scopes_searched: scope_set.into_iter().collect(),
            catalog_digest: digest,
            searched_at: now_s,
            matched_owner_ids: matches.iter().map(|m| m.owner_id.clone()).collect(),
        };
        (receipt, matches)
    }

    pub fn verify_before_write(
        &mut self,
        actor_id: &str,
        target_path: &str,
        proposed_purpose: &str,
        receipt: Option<&SearchBeforeWriteReceipt>,
        extension_justification: Option<&ExtensionJustification>,
        now_s: f64,
    ) -> SafetyResult<VerifyBeforeWriteResult> {
        let p = Path::new(target_path);
        let ext = p
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| format!(".{}", e.to_lowercase()))
            .unwrap_or_default();
        if !self.write_exts.is_empty() && !ext.is_empty() && !self.write_exts.contains(&ext) {
            return Ok(VerifyBeforeWriteResult {
                allowed: true,
                skipped_non_code_ext: Some(ext),
                receipt_id: None,
                extended_owner_id: None,
                collisions: Vec::new(),
            });
        }

        let Some(rec) = receipt else {
            return Err(SafetyError::new(
                SafetyErrorCode::MissingSearchReceipt,
                "missing_search_receipt",
                self.policy.reason("missing_search_receipt"),
            ));
        };
        if rec.actor_id != actor_id {
            return Err(SafetyError::new(
                SafetyErrorCode::MissingSearchReceipt,
                "missing_search_receipt",
                self.policy.reason("missing_search_receipt"),
            ));
        }

        let cur_digest = self.catalog.digest();
        if !now_s.is_finite()
            || !rec.searched_at.is_finite()
            || (now_s - rec.searched_at) > self.policy.search_receipt_ttl_seconds
            || rec.catalog_digest != cur_digest
        {
            return Err(SafetyError::new(
                SafetyErrorCode::StaleSearchReceipt,
                "stale_search_receipt",
                self.policy.reason("stale_search_receipt"),
            ));
        }

        let searched_set: BTreeSet<String> = rec.scopes_searched.iter().cloned().collect();
        if !self.required_scopes.is_subset(&searched_set) {
            return Err(SafetyError::new(
                SafetyErrorCode::IncompleteSearchScope,
                "incomplete_search_scope",
                self.policy.reason("incomplete_search_scope"),
            ));
        }

        let stem = p.file_stem().and_then(|s| s.to_str()).unwrap_or("");
        let p_tokens = tokenize(
            &format!("{stem} {proposed_purpose}"),
            self.policy.min_token_length,
            &self.stop_words,
        );
        let collisions = self.score_tokens(&p_tokens, None);
        if !collisions.is_empty() {
            if let Some(just) = extension_justification {
                let cited = just.owner_id.trim();
                let gap = just.gap_reason.trim();
                let hits_cited = collisions.iter().any(|c| c.owner_id == cited);
                if just.extends_existing && hits_cited && gap.chars().count() >= 12 {
                    return Ok(VerifyBeforeWriteResult {
                        allowed: true,
                        skipped_non_code_ext: None,
                        receipt_id: Some(rec.receipt_id.clone()),
                        extended_owner_id: Some(cited.to_string()),
                        collisions,
                    });
                }
            }
            return Err(SafetyError::new(
                SafetyErrorCode::DuplicateExistingOwner,
                "duplicate_existing_owner",
                format!(
                    "{} Colliding owner: {}",
                    self.policy.reason("duplicate_existing_owner"),
                    collisions[0].owner_id
                ),
            )
            .with_context(json!({ "matches": collisions })));
        }

        Ok(VerifyBeforeWriteResult {
            allowed: true,
            skipped_non_code_ext: None,
            receipt_id: Some(rec.receipt_id.clone()),
            extended_owner_id: None,
            collisions: Vec::new(),
        })
    }
}

#[derive(Debug, Deserialize)]
pub struct ExistingOwnerOpRequest {
    pub op: String, // "search" | "verify"
    #[serde(default)]
    pub entries: Vec<OwnerCatalogEntry>,
    #[serde(default)]
    pub tools_dir: Option<String>,
    pub actor_id: String,
    #[serde(default)]
    pub query: String,
    #[serde(default)]
    pub scopes: Option<Vec<String>>,
    #[serde(default)]
    pub target_path: String,
    #[serde(default)]
    pub proposed_purpose: String,
    #[serde(default)]
    pub receipt: Option<SearchBeforeWriteReceipt>,
    #[serde(default)]
    pub extension_justification: Option<ExtensionJustification>,
    #[serde(default)]
    pub now_s: f64,
    #[serde(default)]
    pub policy: Option<ExistingOwnerPolicy>,
}

pub fn handle_existing_owner_op(req: &ExistingOwnerOpRequest) -> serde_json::Value {
    let mut catalog = ExistingOwnerCatalog::new(req.entries.clone());
    if let Some(dir) = req.tools_dir.as_deref() {
        catalog.load_tools_directory(dir);
    }
    let mut gate = ExistingOwnerGate::new(catalog, req.policy.clone());
    match req.op.as_str() {
        "search" => {
            let (receipt, matches) = gate.search_existing(
                &req.actor_id,
                &req.query,
                req.scopes.as_deref(),
                req.now_s,
            );
            json!({ "ok": true, "receipt": receipt, "matches": matches })
        }
        "verify" => match gate.verify_before_write(
            &req.actor_id,
            &req.target_path,
            &req.proposed_purpose,
            req.receipt.as_ref(),
            req.extension_justification.as_ref(),
            req.now_s,
        ) {
            Ok(verdict) => json!({ "ok": true, "verdict": verdict }),
            Err(err) => json!({ "ok": false, "error": err }),
        },
        other => json!({
            "ok": false,
            "error": SafetyError::new(SafetyErrorCode::InvalidInput, "unknown_op", format!("unsupported existing_owner op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_catalog() -> ExistingOwnerCatalog {
        ExistingOwnerCatalog::new(vec![OwnerCatalogEntry {
            owner_id: "tool:keep-a-step-log".into(),
            kind: "tools".into(),
            name: "keep-a-step-log".into(),
            summary: "hash chained audit ledger step log timeline".into(),
            location: "tools/keep-a-step-log".into(),
            capabilities: vec!["audit".into(), "timeline".into()],
        }])
    }

    #[test]
    fn enforces_search_receipt_ttl_scope_and_duplicate_owner_with_extension_override() {
        let mut gate = ExistingOwnerGate::new(sample_catalog(), None);

        // Missing receipt fails closed
        let err = gate
            .verify_before_write("actor:a", "src/new_thing.rs", "fresh capability", None, None, 100.0)
            .unwrap_err();
        assert_eq!(err.code, SafetyErrorCode::MissingSearchReceipt);

        // Non-code file skips
        let skip = gate
            .verify_before_write("actor:a", "docs/notes.md", "audit ledger", None, None, 100.0)
            .unwrap();
        assert!(skip.allowed);
        assert_eq!(skip.skipped_non_code_ext.as_deref(), Some(".md"));

        // Incomplete scope fails closed
        let (partial_rec, _) = gate.search_existing("actor:a", "audit ledger", Some(&["tools".into()]), 100.0);
        let inc = gate
            .verify_before_write("actor:a", "src/audit.rs", "brand new thing", Some(&partial_rec), None, 101.0)
            .unwrap_err();
        assert_eq!(inc.code, SafetyErrorCode::IncompleteSearchScope);

        // Full search receipt
        let (rec, matches) = gate.search_existing("actor:a", "hash chained audit ledger", None, 100.0);
        assert_eq!(matches.len(), 1);
        assert_eq!(matches[0].owner_id, "tool:keep-a-step-log");

        // Expired receipt fails closed
        let stale = gate
            .verify_before_write("actor:a", "src/novel.rs", "quantum simulator", Some(&rec), None, 2000.0)
            .unwrap_err();
        assert_eq!(stale.code, SafetyErrorCode::StaleSearchReceipt);

        // Duplicate existing owner fails closed without justification
        let dup = gate
            .verify_before_write(
                "actor:a",
                "src/step_log.rs",
                "hash chained audit ledger timeline",
                Some(&rec),
                None,
                150.0,
            )
            .unwrap_err();
        assert_eq!(dup.code, SafetyErrorCode::DuplicateExistingOwner);

        // Valid extension justification allows extending the existing owner
        let ext = ExtensionJustification {
            owner_id: "tool:keep-a-step-log".into(),
            gap_reason: "Extending canonical ledger with epoch compaction block support.".into(),
            extends_existing: true,
        };
        let ok = gate
            .verify_before_write(
                "actor:a",
                "src/step_log.rs",
                "hash chained audit ledger timeline",
                Some(&rec),
                Some(&ext),
                150.0,
            )
            .unwrap();
        assert!(ok.allowed);
        assert_eq!(ok.extended_owner_id.as_deref(), Some("tool:keep-a-step-log"));
    }
}
