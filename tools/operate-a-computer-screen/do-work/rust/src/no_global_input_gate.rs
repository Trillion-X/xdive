//! Fail-closed no-global-input policy gate & candidate rejection ledger.
//!
//! Full Rust parity + L101 hardening for `do-work/no_global_input_gate.py`.
//! Patterns applied:
//! - Pattern 1: Structured error taxonomy (`ScreenOpsError`)
//! - Pattern 5: DATA `NoGlobalInputPolicy` + `validate()`
//! - Pattern 12: Canonical SHA-256 digest & integrity verification on load
//! - Pattern 81: Enum dissolution — zero closed isolation-mode or mechanism enums

use crate::errors::{Result, ScreenOpsError, ScreenOpsErrorCode};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static NOGLOB_TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Embedded canonical default matching `read-data/no-global-input-policy.json`.
pub const DEFAULT_NO_GLOBAL_INPUT_POLICY_JSON: &str = r#"{
  "schema_version": 1,
  "policy_id": "v72-no-global-input-enforcement",
  "description": "Enforces the standing no-global-input rule on desktop automation actions and candidate benchmarks. Global HID/keyboard/mouse injection fails closed; only window-scoped, accessibility-element, or isolated virtual-display paths are permitted.",
  "forbidden_input_mechanisms": [
    "global_hid_keyboard",
    "global_hid_mouse",
    "global_cursor_warp",
    "system_wide_accessibility_injection",
    "global_event_tap_hijack"
  ],
  "allowed_isolation_modes": [
    "window_scoped_ax_action",
    "headless_browser_cdp",
    "virtual_display_sandbox",
    "paper_comparison_only"
  ],
  "reason_codes": {
    "global_input_forbidden": "Standing rule bans global keyboard/mouse input events on the host computer.",
    "unknown_isolation_mode": "Declared isolation_mode is not in allowed_isolation_modes.",
    "unknown_candidate": "Automation candidate is not registered in the no-global-input ledger.",
    "candidate_rejected_global_input": "Candidate requires global keyboard/mouse input and is formally rejected for host execution (paper comparison only)."
  },
  "recorded_candidates": [
    {
      "candidate_id": "anydive",
      "repository": "jd-opensource/AnyDive",
      "spdx_licence": "Apache-2.0",
      "required_mechanisms": [
        "global_hid_keyboard",
        "global_hid_mouse",
        "system_wide_accessibility_injection"
      ],
      "decision": "rejected_paper_comparison_only",
      "host_execution_allowed": false,
      "isolation_mode": "paper_comparison_only",
      "recorded_at": "2026-12-20T16:45:00Z",
      "rationale": "README requires global Accessibility keyboard and mouse control; rejected for live host fixture timing under standing no-global-input rule. Keep paper-comparison notes only unless run inside an isolated VM/virtual display."
    },
    {
      "candidate_id": "window-scoped-ax-runner",
      "repository": "local/operate-a-computer-screen",
      "spdx_licence": "MIT",
      "required_mechanisms": [],
      "decision": "approved_scoped_execution",
      "host_execution_allowed": true,
      "isolation_mode": "window_scoped_ax_action",
      "recorded_at": "2026-12-20T16:45:00Z",
      "rationale": "Targets explicit window/element handles without hijacking host keyboard or mouse focus."
    }
  ]
}"#;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CandidateVerdict {
    pub candidate_id: String,
    pub repository: String,
    pub spdx_licence: String,
    pub required_mechanisms: Vec<String>,
    pub decision: String,
    pub host_execution_allowed: bool,
    pub isolation_mode: String,
    pub recorded_at: String,
    pub rationale: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NoGlobalInputPolicy {
    pub schema_version: u32,
    pub policy_id: String,
    #[serde(default)]
    pub description: String,
    pub forbidden_input_mechanisms: Vec<String>,
    pub allowed_isolation_modes: Vec<String>,
    pub reason_codes: BTreeMap<String, String>,
    #[serde(default)]
    pub recorded_candidates: Vec<CandidateVerdict>,
}

impl NoGlobalInputPolicy {
    pub fn default_policy() -> Result<Self> {
        let pol: Self = serde_json::from_str(DEFAULT_NO_GLOBAL_INPUT_POLICY_JSON).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigParseError,
                "config_parse_error",
                format!("failed to parse embedded no-global-input policy: {e}"),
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
                format!("failed to read policy at {}: {e}", p.display()),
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

    /// Load from explicit path, else tool's `read-data/no-global-input-policy.json` if present,
    /// else embedded canonical policy.
    pub fn load_default_or_path(path: Option<&Path>) -> Result<Self> {
        if let Some(p) = path {
            return Self::from_file(p);
        }
        if let Some(relative) = crate::resolve_read_data_file("no-global-input-policy.json") {
            return Self::from_file(&relative);
        }
        Self::default_policy()
    }

    /// Pattern 5: validate policy invariants at boot.
    pub fn validate(&self) -> Result<()> {
        if self.schema_version == 0 {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "invalid_schema_version",
                "schema_version must be >= 1",
            ));
        }
        if self.policy_id.trim().is_empty() {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "empty_policy_id",
                "policy_id must not be empty",
            ));
        }
        if self.forbidden_input_mechanisms.is_empty() {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "empty_forbidden_mechanisms",
                "forbidden_input_mechanisms must contain at least one forbidden mechanism",
            ));
        }
        if self.allowed_isolation_modes.is_empty() {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::ConfigValidationError,
                "empty_isolation_modes",
                "allowed_isolation_modes must contain at least one isolation mode",
            ));
        }
        for key in [
            "global_input_forbidden",
            "unknown_isolation_mode",
            "unknown_candidate",
            "candidate_rejected_global_input",
        ] {
            if !self.reason_codes.contains_key(key) {
                return Err(ScreenOpsError::new(
                    ScreenOpsErrorCode::ConfigValidationError,
                    "missing_reason_code",
                    format!("reason_codes missing required key '{key}'"),
                ));
            }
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
pub struct ActionCheckResult {
    pub allowed: bool,
    pub isolation_mode: String,
    pub mechanisms_checked: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CandidateHostRunResult {
    pub allowed: bool,
    pub candidate_id: String,
    pub isolation_mode: String,
    pub decision: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecordCandidateInput {
    pub candidate_id: String,
    pub repository: String,
    pub spdx_licence: String,
    pub required_mechanisms: Vec<String>,
    pub isolation_mode: String,
    pub recorded_at: String,
    pub rationale: String,
    #[serde(default = "default_true")]
    pub persist: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedLedger {
    schema_version: u32,
    revision: u64,
    digest: String,
    recorded_candidates: Vec<CandidateVerdict>,
}

/// Produce canonical sorted-key compact JSON string matching Python `json.dumps(..., sort_keys=True, separators=(",", ":"))`.
pub fn canonical_json_bytes(value: &Value) -> Vec<u8> {
    let mut out = String::new();
    write_canonical(value, &mut out);
    out.into_bytes()
}

fn write_canonical(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => out.push_str(&n.to_string()),
        Value::String(s) => {
            out.push_str(&serde_json::to_string(s).unwrap_or_else(|_| "\"\"".to_string()));
        }
        Value::Array(arr) => {
            out.push('[');
            for (i, item) in arr.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_canonical(item, out);
            }
            out.push(']');
        }
        Value::Object(map) => {
            out.push('{');
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            for (i, k) in keys.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&serde_json::to_string(k).unwrap_or_else(|_| "\"\"".to_string()));
                out.push(':');
                if let Some(v) = map.get(*k) {
                    write_canonical(v, out);
                }
            }
            out.push('}');
        }
    }
}

pub fn compute_candidates_digest(rows: &[CandidateVerdict]) -> String {
    let val = serde_json::to_value(rows).unwrap_or(Value::Array(vec![]));
    let bytes = canonical_json_bytes(&val);
    let mut hasher = Sha256::new();
    hasher.update(&bytes);
    format!("{:x}", hasher.finalize())
}

/// Decide-once O(1) fail-closed gate blocking global host keyboard/mouse injection.
#[derive(Debug, Clone)]
pub struct NoGlobalInputGate {
    policy: NoGlobalInputPolicy,
    forbidden: BTreeSet<String>,
    allowed_modes: BTreeSet<String>,
    store_path: Option<PathBuf>,
    candidates: BTreeMap<String, CandidateVerdict>,
    candidate_forbidden_hits: BTreeMap<String, Vec<String>>,
    revision: u64,
    digest: String,
}

impl NoGlobalInputGate {
    pub fn new(store_path: Option<PathBuf>, policy_path: Option<&Path>) -> Result<Self> {
        let policy = NoGlobalInputPolicy::load_default_or_path(policy_path)?;
        Self::from_policy(policy, store_path)
    }

    pub fn from_policy(policy: NoGlobalInputPolicy, store_path: Option<PathBuf>) -> Result<Self> {
        policy.validate()?;
        let forbidden: BTreeSet<String> = policy.forbidden_input_mechanisms.iter().cloned().collect();
        let allowed_modes: BTreeSet<String> = policy.allowed_isolation_modes.iter().cloned().collect();
        let mut gate = Self {
            policy,
            forbidden,
            allowed_modes,
            store_path,
            candidates: BTreeMap::new(),
            candidate_forbidden_hits: BTreeMap::new(),
            revision: 0,
            digest: String::new(),
        };
        if gate.store_path.as_ref().is_some_and(|p| p.exists()) {
            gate.load()?;
        } else {
            let initial = gate.policy.recorded_candidates.clone();
            for row in initial {
                gate.candidates.insert(row.candidate_id.clone(), row);
            }
            gate.rebuild_indexes();
        }
        Ok(gate)
    }

    pub fn policy(&self) -> &NoGlobalInputPolicy {
        &self.policy
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    fn rebuild_indexes(&mut self) {
        let mut hits = BTreeMap::new();
        for (cid, row) in &self.candidates {
            let mut bad: Vec<String> = row
                .required_mechanisms
                .iter()
                .filter(|m| self.forbidden.contains(*m))
                .cloned()
                .collect();
            bad.sort();
            bad.dedup();
            hits.insert(cid.clone(), bad);
        }
        self.candidate_forbidden_hits = hits;
        let ordered: Vec<CandidateVerdict> = self.candidates.values().cloned().collect();
        self.digest = compute_candidates_digest(&ordered);
    }

    /// O(1) fail-closed check on a live automation action before execution.
    pub fn check_action(&self, isolation_mode: &str, mechanisms: &[String]) -> Result<ActionCheckResult> {
        if !self.allowed_modes.contains(isolation_mode) {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::UnknownIsolationMode,
                "unknown_isolation_mode",
                self.policy.reason("unknown_isolation_mode"),
            )
            .with_context(json!({ "isolation_mode": isolation_mode })));
        }
        // Isolated virtual displays may run inside a sandboxed guest, never on the host.
        if isolation_mode != "virtual_display_sandbox" {
            for mech in mechanisms {
                if self.forbidden.contains(mech) {
                    return Err(ScreenOpsError::new(
                        ScreenOpsErrorCode::GlobalInputForbidden,
                        "global_input_forbidden",
                        self.policy.reason("global_input_forbidden"),
                    )
                    .with_context(json!({
                        "mechanism": mech,
                        "isolation_mode": isolation_mode,
                    })));
                }
            }
        }
        Ok(ActionCheckResult {
            allowed: true,
            isolation_mode: isolation_mode.to_string(),
            mechanisms_checked: mechanisms.len(),
        })
    }

    /// O(1) check whether a benchmark candidate may execute on the live host.
    pub fn check_candidate_for_host_run(&self, candidate_id: &str) -> Result<CandidateHostRunResult> {
        let row = self.candidates.get(candidate_id).ok_or_else(|| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::UnknownCandidate,
                "unknown_candidate",
                self.policy.reason("unknown_candidate"),
            )
            .with_context(json!({ "candidate_id": candidate_id }))
        })?;
        let bad = self
            .candidate_forbidden_hits
            .get(candidate_id)
            .cloned()
            .unwrap_or_default();
        if !bad.is_empty() || !row.host_execution_allowed {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::CandidateRejectedGlobalInput,
                "candidate_rejected_global_input",
                self.policy.reason("candidate_rejected_global_input"),
            )
            .with_context(json!({
                "candidate_id": candidate_id,
                "forbidden_mechanisms": bad,
                "decision": row.decision,
            })));
        }
        Ok(CandidateHostRunResult {
            allowed: true,
            candidate_id: candidate_id.to_string(),
            isolation_mode: row.isolation_mode.clone(),
            decision: row.decision.clone(),
        })
    }

    /// Record a candidate evaluation; global-input candidates are forced to `rejected_paper_comparison_only`.
    pub fn record_candidate_verdict(&mut self, input: RecordCandidateInput) -> Result<CandidateVerdict> {
        if input.candidate_id.trim().is_empty() {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::InvalidInputData,
                "empty_candidate_id",
                "candidate_id must not be empty",
            ));
        }
        if !self.allowed_modes.contains(&input.isolation_mode) {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::UnknownIsolationMode,
                "unknown_isolation_mode",
                self.policy.reason("unknown_isolation_mode"),
            )
            .with_context(json!({ "isolation_mode": input.isolation_mode })));
        }
        let has_forbidden = input
            .required_mechanisms
            .iter()
            .any(|m| self.forbidden.contains(m));
        let host_allowed = !has_forbidden && input.isolation_mode != "paper_comparison_only";
        let decision = if host_allowed {
            "approved_scoped_execution".to_string()
        } else {
            "rejected_paper_comparison_only".to_string()
        };
        let mut sorted_mechs = input.required_mechanisms;
        sorted_mechs.sort();
        let row = CandidateVerdict {
            candidate_id: input.candidate_id.clone(),
            repository: input.repository,
            spdx_licence: input.spdx_licence,
            required_mechanisms: sorted_mechs,
            decision,
            host_execution_allowed: host_allowed,
            isolation_mode: if host_allowed {
                input.isolation_mode
            } else {
                "paper_comparison_only".to_string()
            },
            recorded_at: input.recorded_at,
            rationale: input.rationale,
        };
        self.candidates.insert(row.candidate_id.clone(), row.clone());
        self.revision += 1;
        self.rebuild_indexes();
        if input.persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(row)
    }

    pub fn get_candidate(&self, candidate_id: &str) -> Result<CandidateVerdict> {
        self.candidates.get(candidate_id).cloned().ok_or_else(|| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::UnknownCandidate,
                "unknown_candidate",
                self.policy.reason("unknown_candidate"),
            )
            .with_context(json!({ "candidate_id": candidate_id }))
        })
    }

    pub fn list_candidates(&self) -> Vec<CandidateVerdict> {
        self.candidates.values().cloned().collect()
    }

    /// Atomic persistence with `sync_all()` + atomic rename.
    pub fn save(&self) -> Result<()> {
        let Some(store_path) = &self.store_path else {
            return Ok(());
        };
        if let Some(parent) = store_path.parent() {
            fs::create_dir_all(parent).map_err(|e| {
                ScreenOpsError::new(
                    ScreenOpsErrorCode::StoreIoError,
                    "store_io_error",
                    format!("failed to create store directory {}: {e}", parent.display()),
                )
            })?;
        }
        let payload = PersistedLedger {
            schema_version: 1,
            revision: self.revision,
            digest: self.digest.clone(),
            recorded_candidates: self.candidates.values().cloned().collect(),
        };
        let mut serialized = serde_json::to_string_pretty(&payload).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::StoreIoError,
                "store_serialize_error",
                format!("failed to serialize ledger: {e}"),
            )
        })?;
        serialized.push('\n');

        let parent = store_path.parent().unwrap_or_else(|| Path::new("."));
        let seq = NOGLOB_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp_path = parent.join(format!(
            ".noglob-{}-{}-{}.tmp",
            std::process::id(),
            self.revision,
            seq
        ));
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

    /// Load persisted ledger and verify SHA-256 digest integrity (Pattern 12).
    pub fn load(&mut self) -> Result<()> {
        let Some(store_path) = &self.store_path else {
            return Ok(());
        };
        let raw = fs::read_to_string(store_path).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::StoreIoError,
                "store_io_error",
                format!("failed to read store {}: {e}", store_path.display()),
            )
        })?;
        let parsed: PersistedLedger = serde_json::from_str(&raw).map_err(|e| {
            ScreenOpsError::new(
                ScreenOpsErrorCode::StoreCorruptionError,
                "store_corruption",
                format!("corrupt ledger JSON in {}: {e}", store_path.display()),
            )
        })?;
        let mut map = BTreeMap::new();
        for row in parsed.recorded_candidates {
            map.insert(row.candidate_id.clone(), row);
        }
        let ordered: Vec<CandidateVerdict> = map.values().cloned().collect();
        let computed = compute_candidates_digest(&ordered);
        if parsed.digest.trim().is_empty() || parsed.digest != computed {
            return Err(ScreenOpsError::new(
                ScreenOpsErrorCode::DigestMismatch,
                "digest_mismatch",
                "persisted no-global-input ledger digest is empty or does not match contents",
            )
            .with_context(json!({
                "expected_digest": parsed.digest,
                "computed_digest": computed,
            })));
        }
        self.revision = parsed.revision;
        self.candidates = map;
        self.rebuild_indexes();
        Ok(())
    }
}
