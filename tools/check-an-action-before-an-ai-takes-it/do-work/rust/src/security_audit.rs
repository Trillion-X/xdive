//! Multi-phase security audit methodology comparator & deterministic static scanner
//! (`security_audit_phase_comparator.py` 100% parity).
//!
//! Compares named security audit phase sets defined in open DATA JSON in O(1)
//! via decide-once BTreeSets, runs compiled static rule detectors on target source files,
//! and atomically persists comparison reports with fsync + rename.

use crate::decisions::canonical_json_ascii;
use crate::errors::{SafetyError, SafetyErrorCode, SafetyResult};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

pub const DEFAULT_SECURITY_AUDIT_JSON: &str =
    include_str!("../../../read-data/security-audit-phase-comparison.json");

const ALLOWED_SEVERITIES: &[&str] = &["critical", "high", "medium", "low"];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditMethodSpec {
    #[serde(default)]
    pub source_repository: String,
    #[serde(default)]
    pub spdx_licence: String,
    #[serde(default)]
    pub phases: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StaticDetectorSpec {
    pub rule_id: String,
    pub phase: String,
    pub severity: String,
    pub pattern: String,
    #[serde(default)]
    pub description: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SecurityAuditPolicy {
    #[serde(default = "default_one")]
    pub schema_version: u32,
    #[serde(default)]
    pub policy_id: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
    #[serde(default)]
    pub methods: BTreeMap<String, AuditMethodSpec>,
    #[serde(default)]
    pub static_detectors: Vec<StaticDetectorSpec>,
}

fn default_one() -> u32 {
    1
}

impl SecurityAuditPolicy {
    pub fn validate(&self) -> SafetyResult<()> {
        for det in &self.static_detectors {
            if !ALLOWED_SEVERITIES.contains(&det.severity.to_lowercase().as_str()) {
                return Err(SafetyError::new(
                    SafetyErrorCode::AuditUnrecognizedSeverity,
                    "unrecognized_severity",
                    self.reason("unrecognized_severity"),
                ));
            }
            Regex::new(&det.pattern).map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::ConfigInvalid,
                    "invalid_detector_regex",
                    format!("invalid regex for '{}': {e}", det.rule_id),
                )
            })?;
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| format!("security audit error: {key}"))
    }
}

pub fn default_security_audit_policy() -> &'static SecurityAuditPolicy {
    static POL: OnceLock<SecurityAuditPolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<SecurityAuditPolicy>(DEFAULT_SECURITY_AUDIT_JSON)
            .expect("shipped read-data/security-audit-phase-comparison.json must parse")
    })
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PhaseComparison {
    pub candidate_method_id: String,
    pub baseline_method_id: String,
    pub shared_phases: Vec<String>,
    pub candidate_only_phases: Vec<String>,
    pub baseline_only_phases: Vec<String>,
    pub jaccard_overlap: f64,
    pub candidate_phase_count: usize,
    pub baseline_phase_count: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StaticFinding {
    pub rule_id: String,
    pub phase: String,
    pub severity: String,
    pub file: String,
    pub line: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditReport {
    pub report_id: String,
    pub files_scanned: usize,
    pub phase_comparison: PhaseComparison,
    pub candidate_finding_count: usize,
    pub baseline_finding_count: usize,
    pub candidate_findings: Vec<StaticFinding>,
    pub baseline_findings: Vec<StaticFinding>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedAuditStore {
    schema_version: u32,
    revision: u64,
    digest: String,
    reports: Vec<AuditReport>,
}

pub struct SecurityAuditPhaseComparator {
    pub policy: SecurityAuditPolicy,
    pub store_path: Option<PathBuf>,
    phase_sets: BTreeMap<String, BTreeSet<String>>,
    detectors: Vec<(StaticDetectorSpec, Regex)>,
    reports: BTreeMap<String, AuditReport>,
    revision: u64,
    digest: String,
}

impl SecurityAuditPhaseComparator {
    pub fn new(
        store_path: Option<PathBuf>,
        policy: Option<SecurityAuditPolicy>,
    ) -> SafetyResult<Self> {
        let pol = policy.unwrap_or_else(|| default_security_audit_policy().clone());
        pol.validate()?;
        let mut phase_sets = BTreeMap::new();
        for (mid, spec) in &pol.methods {
            phase_sets.insert(mid.clone(), spec.phases.iter().cloned().collect());
        }
        let mut detectors = Vec::with_capacity(pol.static_detectors.len());
        for det in &pol.static_detectors {
            let re = Regex::new(&det.pattern).map_err(|e| {
                SafetyError::new(
                    SafetyErrorCode::ConfigInvalid,
                    "invalid_detector_regex",
                    format!("invalid regex '{}': {e}", det.rule_id),
                )
            })?;
            detectors.push((det.clone(), re));
        }

        let mut cmp = Self {
            policy: pol,
            store_path,
            phase_sets,
            detectors,
            reports: BTreeMap::new(),
            revision: 0,
            digest: String::new(),
        };
        if cmp
            .store_path
            .as_ref()
            .map(|p| p.exists())
            .unwrap_or(false)
        {
            cmp.load()?;
        } else {
            cmp.rebuild_digest();
        }
        Ok(cmp)
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    fn rebuild_digest(&mut self) {
        let methods_sorted: BTreeMap<&String, Vec<&String>> = self
            .phase_sets
            .iter()
            .map(|(k, v)| (k, v.iter().collect()))
            .collect();
        let reports_sorted: Vec<&AuditReport> = self.reports.values().collect();
        let payload = json!({ "methods": methods_sorted, "reports": reports_sorted });
        let raw = canonical_json_ascii(&payload);
        self.digest = hex::encode(Sha256::digest(raw.as_bytes()));
    }

    pub fn compare_phases(
        &self,
        candidate_method_id: &str,
        baseline_method_id: &str,
    ) -> SafetyResult<PhaseComparison> {
        let cand = self.phase_sets.get(candidate_method_id).ok_or_else(|| {
            SafetyError::new(
                SafetyErrorCode::AuditUnknownMethod,
                "unknown_method",
                self.policy.reason("unknown_method"),
            )
            .with_context(json!({ "method_id": candidate_method_id }))
        })?;
        let base = self.phase_sets.get(baseline_method_id).ok_or_else(|| {
            SafetyError::new(
                SafetyErrorCode::AuditUnknownMethod,
                "unknown_method",
                self.policy.reason("unknown_method"),
            )
            .with_context(json!({ "method_id": baseline_method_id }))
        })?;
        let shared: Vec<String> = cand.intersection(base).cloned().collect();
        let only_cand: Vec<String> = cand.difference(base).cloned().collect();
        let only_base: Vec<String> = base.difference(cand).cloned().collect();
        let union_len = cand.union(base).count();
        let jaccard = if union_len == 0 {
            1.0
        } else {
            ((shared.len() as f64 / union_len as f64) * 10_000.0).round() / 10_000.0
        };
        Ok(PhaseComparison {
            candidate_method_id: candidate_method_id.to_string(),
            baseline_method_id: baseline_method_id.to_string(),
            shared_phases: shared,
            candidate_only_phases: only_cand,
            baseline_only_phases: only_base,
            jaccard_overlap: jaccard,
            candidate_phase_count: cand.len(),
            baseline_phase_count: base.len(),
        })
    }

    pub fn scan_text(
        &self,
        text: &str,
        method_id: &str,
        file_label: &str,
    ) -> SafetyResult<Vec<StaticFinding>> {
        let covered = self.phase_sets.get(method_id).ok_or_else(|| {
            SafetyError::new(
                SafetyErrorCode::AuditUnknownMethod,
                "unknown_method",
                self.policy.reason("unknown_method"),
            )
            .with_context(json!({ "method_id": method_id }))
        })?;
        let mut findings = Vec::new();
        for (det, regex) in &self.detectors {
            if !covered.contains(&det.phase) {
                continue;
            }
            for m in regex.find_iter(text) {
                let line_no = text[..m.start()].bytes().filter(|&b| b == b'\n').count() + 1;
                findings.push(StaticFinding {
                    rule_id: det.rule_id.clone(),
                    phase: det.phase.clone(),
                    severity: det.severity.clone(),
                    file: file_label.to_string(),
                    line: line_no,
                });
            }
        }
        Ok(findings)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn audit_directory(
        &mut self,
        target_dir: impl AsRef<Path>,
        candidate_method_id: &str,
        baseline_method_id: &str,
        extensions: &[&str],
        max_files: usize,
        report_id: Option<&str>,
        persist: bool,
    ) -> SafetyResult<AuditReport> {
        let root = target_dir.as_ref();
        if !root.exists() || !root.is_dir() {
            return Err(SafetyError::new(
                SafetyErrorCode::AuditMissingTargetPath,
                "missing_target_path",
                self.policy.reason("missing_target_path"),
            )
            .with_context(json!({ "target_dir": root.to_string_lossy() })));
        }
        let phase_diff = self.compare_phases(candidate_method_id, baseline_method_id)?;
        let ext_set: BTreeSet<&str> = extensions.iter().copied().collect();

        let mut files = Vec::new();
        collect_audit_files(root, root, &mut files);

        let mut cand_findings = Vec::new();
        let mut base_findings = Vec::new();
        let mut scanned = 0usize;

        for path in files {
            if scanned >= max_files {
                break;
            }
            let ext = path
                .extension()
                .and_then(|e| e.to_str())
                .map(|e| format!(".{e}"))
                .unwrap_or_default();
            if !ext_set.contains(ext.as_str()) {
                continue;
            }
            scanned += 1;
            let rel = path
                .strip_prefix(root)
                .unwrap_or(&path)
                .to_string_lossy()
                .to_string();
            let Ok(bytes) = fs::read(&path) else {
                continue;
            };
            let content = String::from_utf8_lossy(&bytes);
            cand_findings.extend(self.scan_text(&content, candidate_method_id, &rel)?);
            base_findings.extend(self.scan_text(&content, baseline_method_id, &rel)?);
        }

        let rid = report_id
            .map(|s| s.to_string())
            .unwrap_or_else(|| format!("{candidate_method_id}__vs__{baseline_method_id}"));
        let report = AuditReport {
            report_id: rid.clone(),
            files_scanned: scanned,
            phase_comparison: phase_diff,
            candidate_finding_count: cand_findings.len(),
            baseline_finding_count: base_findings.len(),
            candidate_findings: cand_findings,
            baseline_findings: base_findings,
        };
        self.reports.insert(rid, report.clone());
        self.revision += 1;
        self.rebuild_digest();
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(report)
    }

    pub fn save(&self) -> SafetyResult<()> {
        let Some(ref path) = self.store_path else {
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent).map_err(|e| {
                    SafetyError::new(
                        SafetyErrorCode::IoError,
                        "mkdir_failed",
                        format!("failed creating dir {}: {e}", parent.display()),
                    )
                })?;
            }
        }
        let payload = PersistedAuditStore {
            schema_version: 1,
            revision: self.revision,
            digest: self.digest.clone(),
            reports: self.reports.values().cloned().collect(),
        };
        let mut raw = serde_json::to_string_pretty(&payload).map_err(|e| {
            SafetyError::new(
                SafetyErrorCode::SerializationError,
                "serialize_failed",
                e.to_string(),
            )
        })?;
        raw.push('\n');

        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = path.with_extension(format!("tmp.{}.{seq}", std::process::id()));
        let mut f = File::create(&tmp).map_err(|e| {
            SafetyError::new(SafetyErrorCode::IoError, "tmp_create_failed", e.to_string())
        })?;
        f.write_all(raw.as_bytes()).map_err(|e| {
            SafetyError::new(SafetyErrorCode::IoError, "tmp_write_failed", e.to_string())
        })?;
        f.sync_all().map_err(|e| {
            SafetyError::new(SafetyErrorCode::IoError, "tmp_fsync_failed", e.to_string())
        })?;
        drop(f);
        fs::rename(&tmp, path).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            SafetyError::new(SafetyErrorCode::IoError, "atomic_rename_failed", e.to_string())
        })?;
        Ok(())
    }

    pub fn load(&mut self) -> SafetyResult<()> {
        let Some(ref path) = self.store_path else {
            return Ok(());
        };
        let raw = fs::read_to_string(path).map_err(|e| {
            SafetyError::new(SafetyErrorCode::IoError, "store_read_failed", e.to_string())
        })?;
        let store: PersistedAuditStore = serde_json::from_str(&raw).map_err(|e| {
            SafetyError::new(
                SafetyErrorCode::SerializationError,
                "store_parse_failed",
                e.to_string(),
            )
        })?;
        let persisted_digest = store.digest.trim().to_string();
        self.revision = store.revision;
        self.reports = store
            .reports
            .into_iter()
            .map(|r| (r.report_id.clone(), r))
            .collect();
        self.rebuild_digest();
        if persisted_digest.is_empty() || persisted_digest != self.digest {
            return Err(SafetyError::new(
                SafetyErrorCode::ConfigInvalid,
                "persisted_digest_mismatch",
                "Persisted security audit store failed digest verification",
            )
            .with_context(json!({
                "expected": self.digest,
                "actual": persisted_digest,
            })));
        }
        Ok(())
    }
}

fn collect_audit_files(root: &Path, dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<PathBuf> = rd.filter_map(|e| e.ok()).map(|e| e.path()).collect();
    entries.sort();
    for path in entries {
        if let Ok(rel) = path.strip_prefix(root) {
            let skip = rel.components().any(|c| {
                let s = c.as_os_str().to_string_lossy();
                s.starts_with('.') || matches!(s.as_ref(), "node_modules" | "__pycache__" | "target")
            });
            if skip {
                continue;
            }
        }
        if path.is_dir() {
            collect_audit_files(root, &path, out);
        } else if path.is_file() {
            out.push(path);
        }
    }
}

#[derive(Debug, Deserialize)]
pub struct SecurityAuditOpRequest {
    pub op: String, // "compare_phases" | "scan_text" | "audit_directory"
    #[serde(default)]
    pub candidate_method_id: String,
    #[serde(default)]
    pub baseline_method_id: String,
    #[serde(default)]
    pub method_id: String,
    #[serde(default)]
    pub text: String,
    #[serde(default = "default_mem_label")]
    pub file_label: String,
    #[serde(default)]
    pub target_dir: Option<String>,
    #[serde(default)]
    pub store_path: Option<String>,
    #[serde(default)]
    pub extensions: Option<Vec<String>>,
    #[serde(default = "default_max_files")]
    pub max_files: usize,
    #[serde(default)]
    pub report_id: Option<String>,
    #[serde(default = "default_true")]
    pub persist: bool,
    #[serde(default)]
    pub policy: Option<SecurityAuditPolicy>,
}

fn default_mem_label() -> String {
    "<memory>".to_string()
}
fn default_max_files() -> usize {
    200
}
fn default_true() -> bool {
    true
}

pub fn handle_security_audit_op(req: &SecurityAuditOpRequest) -> serde_json::Value {
    let mut cmp = match SecurityAuditPhaseComparator::new(
        req.store_path.as_ref().map(PathBuf::from),
        req.policy.clone(),
    ) {
        Ok(c) => c,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    match req.op.as_str() {
        "compare_phases" => match cmp.compare_phases(&req.candidate_method_id, &req.baseline_method_id) {
            Ok(diff) => json!({ "ok": true, "comparison": diff }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "scan_text" => match cmp.scan_text(&req.text, &req.method_id, &req.file_label) {
            Ok(findings) => json!({ "ok": true, "findings": findings }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "audit_directory" => {
            let Some(dir) = req.target_dir.as_deref() else {
                return json!({
                    "ok": false,
                    "error": SafetyError::new(SafetyErrorCode::InvalidInput, "missing_target_dir", "audit_directory requires target_dir")
                });
            };
            let ext_owned = req
                .extensions
                .clone()
                .unwrap_or_else(|| vec![".py".into(), ".mjs".into(), ".ts".into(), ".js".into()]);
            let ext_refs: Vec<&str> = ext_owned.iter().map(|s| s.as_str()).collect();
            match cmp.audit_directory(
                dir,
                &req.candidate_method_id,
                &req.baseline_method_id,
                &ext_refs,
                req.max_files,
                req.report_id.as_deref(),
                req.persist,
            ) {
                Ok(report) => json!({ "ok": true, "report": report, "digest": cmp.digest() }),
                Err(e) => json!({ "ok": false, "error": e }),
            }
        }
        other => json!({
            "ok": false,
            "error": SafetyError::new(SafetyErrorCode::InvalidInput, "unknown_op", format!("unsupported security_audit op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compares_phases_scans_static_detectors_and_persists_atomically() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("app.py");
        fs::write(
            &src,
            "api_key = 'sk_live_0123456789abcdefghij'\nsubprocess.run(cmd, shell=True)\neval(user_input)\n",
        )
        .unwrap();
        let store_path = dir.path().join("audit-store.json");

        let mut cmp = SecurityAuditPhaseComparator::new(Some(store_path.clone()), None).unwrap();
        let diff = cmp
            .compare_phases("cloudflare-security-audit-skill", "skill:security")
            .unwrap();
        assert_eq!(diff.shared_phases.len(), 3);
        assert!(diff.candidate_only_phases.contains(&"runtime_isolation_and_sandboxing".to_string()));
        assert!(diff.baseline_only_phases.contains(&"data_scoping_and_ownership".to_string()));

        let report = cmp
            .audit_directory(
                dir.path(),
                "cloudflare-security-audit-skill",
                "skill:security",
                &[".py"],
                50,
                None,
                true,
            )
            .unwrap();
        // cloudflare covers runtime_isolation_and_sandboxing (eval), skill:security does not
        assert_eq!(report.candidate_finding_count, 3);
        assert_eq!(report.baseline_finding_count, 2);

        // Reload from persisted store
        let reloaded = SecurityAuditPhaseComparator::new(Some(store_path.clone()), None).unwrap();
        assert_eq!(reloaded.digest(), cmp.digest());
        assert_eq!(reloaded.revision(), 1);

        // Tampered persisted digest fails closed on load!
        let mut tampered: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&store_path).unwrap()).unwrap();
        tampered["digest"] = json!("0000bad");
        fs::write(&store_path, tampered.to_string()).unwrap();
        assert!(SecurityAuditPhaseComparator::new(Some(store_path.clone()), None).is_err());

        // Stripped empty digest fails closed on load!
        tampered["digest"] = json!("");
        fs::write(&store_path, tampered.to_string()).unwrap();
        assert!(SecurityAuditPhaseComparator::new(Some(store_path), None).is_err());
    }
}
