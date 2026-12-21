//! Owner-parity feature comparison matrix & explicit gap tracker
//! (`owner_parity_matrix.py` 100% parity).
//!
//! Maps external product capabilities row-by-row against registered local tool owners
//! from open DATA JSON. Fails closed if a row claims `covered`/`partial` without a
//! registered owner tool ID, or if a `gap_unowned` row omits its tracking `gap_task_id`.

use crate::audit_ledger::{canonical_json_ascii, sha256_hex};
use crate::errors::{StepLogError, StepLogErrorCode, StepLogResult};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

pub const DEFAULT_PARITY_MATRIX_JSON: &str =
    include_str!("../../../read-data/competitor-owner-parity-matrix.json");

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParityRow {
    pub feature_id: String,
    pub subject_product: String,
    pub capability: String,
    pub coverage_state: String,
    #[serde(default)]
    pub owner_tool_id: String,
    #[serde(default)]
    pub gap_task_id: String,
    #[serde(default = "default_vmode")]
    pub verification_mode: String,
    #[serde(default)]
    pub notes: String,
}

fn default_vmode() -> String {
    "owner_registry_checked".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ParityMatrixPolicy {
    #[serde(default = "default_one")]
    pub schema_version: u32,
    #[serde(default)]
    pub policy_id: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub allowed_coverage_states: Vec<String>,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
    #[serde(default)]
    pub known_owners: Vec<String>,
    #[serde(default)]
    pub seed_rows: Vec<ParityRow>,
}

fn default_one() -> u32 {
    1
}

impl ParityMatrixPolicy {
    pub fn validate(&self) -> StepLogResult<()> {
        if self.allowed_coverage_states.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_parity_policy",
                "allowed_coverage_states must be non-empty",
            ));
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| format!("parity matrix error: {key}"))
    }
}

pub fn default_parity_matrix_policy() -> &'static ParityMatrixPolicy {
    static POL: OnceLock<ParityMatrixPolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<ParityMatrixPolicy>(DEFAULT_PARITY_MATRIX_JSON)
            .expect("shipped read-data/competitor-owner-parity-matrix.json must parse")
    })
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedParityMatrix {
    schema_version: u32,
    revision: u64,
    digest: String,
    known_owners: Vec<String>,
    rows: Vec<ParityRow>,
}

#[derive(Debug)]
pub struct OwnerParityMatrix {
    pub policy: ParityMatrixPolicy,
    pub store_path: Option<PathBuf>,
    allowed_states: BTreeSet<String>,
    known_owners: BTreeSet<String>,
    rows: BTreeMap<String, ParityRow>,
    by_product: BTreeMap<String, BTreeSet<String>>,
    by_state: BTreeMap<String, BTreeSet<String>>,
    by_owner: BTreeMap<String, BTreeSet<String>>,
    product_summaries: BTreeMap<String, BTreeMap<String, usize>>,
    revision: u64,
    digest: String,
}

impl OwnerParityMatrix {
    pub fn new(
        store_path: Option<PathBuf>,
        policy: Option<ParityMatrixPolicy>,
    ) -> StepLogResult<Self> {
        let pol = policy.unwrap_or_else(|| default_parity_matrix_policy().clone());
        pol.validate()?;
        let allowed_states: BTreeSet<String> = pol.allowed_coverage_states.iter().cloned().collect();
        let known_owners: BTreeSet<String> = pol.known_owners.iter().cloned().collect();
        let mut m = Self {
            policy: pol,
            store_path,
            allowed_states,
            known_owners,
            rows: BTreeMap::new(),
            by_product: BTreeMap::new(),
            by_state: BTreeMap::new(),
            by_owner: BTreeMap::new(),
            product_summaries: BTreeMap::new(),
            revision: 0,
            digest: String::new(),
        };
        if m.store_path.as_ref().map(|p| p.exists()).unwrap_or(false) {
            m.load()?;
        } else {
            let seeds = m.policy.seed_rows.clone();
            for row in seeds {
                m.validate_row(&row)?;
                m.rows.insert(row.feature_id.clone(), row);
            }
            m.rebuild_indexes();
        }
        Ok(m)
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    pub fn register_owner(&mut self, owner_tool_id: &str) {
        self.known_owners.insert(owner_tool_id.to_string());
    }

    fn validate_row(&self, row: &ParityRow) -> StepLogResult<()> {
        if !self.allowed_states.contains(&row.coverage_state) {
            return Err(StepLogError::new(
                StepLogErrorCode::ParityInvalidCoverageState,
                "invalid_coverage_state",
                self.policy.reason("invalid_coverage_state"),
            )
            .with_context(json!({
                "feature_id": row.feature_id,
                "coverage_state": row.coverage_state,
            })));
        }
        if matches!(row.coverage_state.as_str(), "covered" | "partial")
            && !self.known_owners.contains(&row.owner_tool_id)
        {
            return Err(StepLogError::new(
                StepLogErrorCode::ParityCoveredRequiresOwner,
                "covered_requires_registered_owner",
                self.policy.reason("covered_requires_registered_owner"),
            )
            .with_context(json!({
                "feature_id": row.feature_id,
                "owner_tool_id": row.owner_tool_id,
            })));
        }
        if row.coverage_state == "gap_unowned" && row.gap_task_id.trim().is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ParityGapRequiresTaskId,
                "gap_cannot_claim_covered",
                self.policy.reason("gap_cannot_claim_covered"),
            )
            .with_context(json!({ "feature_id": row.feature_id })));
        }
        Ok(())
    }

    fn rebuild_indexes(&mut self) {
        let mut by_product: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
        let mut by_state: BTreeMap<String, BTreeSet<String>> = self
            .allowed_states
            .iter()
            .map(|s| (s.clone(), BTreeSet::new()))
            .collect();
        let mut by_owner: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
        let mut summaries: BTreeMap<String, BTreeMap<String, usize>> = BTreeMap::new();

        for (fid, row) in &self.rows {
            by_product
                .entry(row.subject_product.clone())
                .or_default()
                .insert(fid.clone());
            by_state
                .entry(row.coverage_state.clone())
                .or_default()
                .insert(fid.clone());
            if !row.owner_tool_id.is_empty() {
                by_owner
                    .entry(row.owner_tool_id.clone())
                    .or_default()
                    .insert(fid.clone());
            }
            let ps = summaries
                .entry(row.subject_product.clone())
                .or_insert_with(|| {
                    self.allowed_states
                        .iter()
                        .map(|s| (s.clone(), 0usize))
                        .collect()
                });
            *ps.entry(row.coverage_state.clone()).or_insert(0) += 1;
        }
        self.by_product = by_product;
        self.by_state = by_state;
        self.by_owner = by_owner;
        self.product_summaries = summaries;
        let ordered: Vec<&ParityRow> = self.rows.values().collect();
        self.digest = sha256_hex(&canonical_json_ascii(&json!(ordered)));
    }

    pub fn upsert_row(&mut self, row: ParityRow, persist: bool) -> StepLogResult<ParityRow> {
        self.validate_row(&row)?;
        self.rows.insert(row.feature_id.clone(), row.clone());
        self.revision += 1;
        self.rebuild_indexes();
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(row)
    }

    pub fn get_row(&self, feature_id: &str) -> StepLogResult<ParityRow> {
        self.rows.get(feature_id).cloned().ok_or_else(|| {
            StepLogError::new(
                StepLogErrorCode::ParityUnknownFeature,
                "unknown_feature",
                self.policy.reason("unknown_feature"),
            )
            .with_context(json!({ "feature_id": feature_id }))
        })
    }

    pub fn product_summary(&self, subject_product: &str) -> BTreeMap<String, usize> {
        self.product_summaries
            .get(subject_product)
            .cloned()
            .unwrap_or_else(|| {
                self.allowed_states
                    .iter()
                    .map(|s| (s.clone(), 0usize))
                    .collect()
            })
    }

    pub fn gaps_for_product(&self, subject_product: &str) -> BTreeSet<String> {
        let Some(prod_ids) = self.by_product.get(subject_product) else {
            return BTreeSet::new();
        };
        let mut gap_union = BTreeSet::new();
        if let Some(s) = self.by_state.get("gap_unowned") {
            gap_union.extend(s.iter().cloned());
        }
        if let Some(s) = self.by_state.get("partial") {
            gap_union.extend(s.iter().cloned());
        }
        prod_ids.intersection(&gap_union).cloned().collect()
    }

    pub fn features_by_owner(&self, owner_tool_id: &str) -> BTreeSet<String> {
        self.by_owner
            .get(owner_tool_id)
            .cloned()
            .unwrap_or_default()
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
        let payload = PersistedParityMatrix {
            schema_version: 1,
            revision: self.revision,
            digest: self.digest.clone(),
            known_owners: self.known_owners.iter().cloned().collect(),
            rows: self.rows.values().cloned().collect(),
        };
        let mut raw = serde_json::to_string_pretty(&payload).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "serialize_failed", e.to_string())
        })?;
        raw.push('\n');
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = path.with_extension(format!("parity.{}.{}.tmp", std::process::id(), seq));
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
        let data: PersistedParityMatrix = serde_json::from_str(&raw).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "parse_failed", e.to_string())
        })?;
        let persisted_digest = data.digest.trim().to_string();
        if persisted_digest.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "persisted_digest_missing",
                "Persisted owner parity matrix is missing its integrity digest",
            ));
        }
        self.revision = data.revision;
        self.known_owners = data.known_owners.into_iter().collect();
        self.rows.clear();
        for row in data.rows {
            self.validate_row(&row)?;
            self.rows.insert(row.feature_id.clone(), row);
        }
        self.rebuild_indexes();
        if persisted_digest != self.digest {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "persisted_digest_mismatch",
                "Persisted owner parity matrix digest does not match recomputed state",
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
pub struct OwnerParityOpRequest {
    pub op: String, // "upsert" | "get" | "product_summary" | "gaps_for_product" | "features_by_owner"
    #[serde(default)]
    pub store_path: Option<String>,
    #[serde(default)]
    pub register_owners: Vec<String>,
    #[serde(default)]
    pub row: Option<ParityRow>,
    #[serde(default)]
    pub feature_id: String,
    #[serde(default)]
    pub subject_product: String,
    #[serde(default)]
    pub owner_tool_id: String,
    #[serde(default = "default_true")]
    pub persist: bool,
    #[serde(default)]
    pub policy: Option<ParityMatrixPolicy>,
}

fn default_true() -> bool {
    true
}

pub fn handle_owner_parity_op(req: &OwnerParityOpRequest) -> serde_json::Value {
    let mut matrix = match OwnerParityMatrix::new(
        req.store_path.as_ref().map(PathBuf::from),
        req.policy.clone(),
    ) {
        Ok(m) => m,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    for owner in &req.register_owners {
        matrix.register_owner(owner);
    }
    match req.op.as_str() {
        "upsert" => match &req.row {
            Some(row) => match matrix.upsert_row(row.clone(), req.persist) {
                Ok(saved) => json!({ "ok": true, "row": saved, "digest": matrix.digest() }),
                Err(e) => json!({ "ok": false, "error": e }),
            },
            None => json!({
                "ok": false,
                "error": StepLogError::new(StepLogErrorCode::InvalidInput, "missing_row", "upsert requires row")
            }),
        },
        "get" => match matrix.get_row(&req.feature_id) {
            Ok(row) => json!({ "ok": true, "row": row }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "product_summary" => json!({
            "ok": true,
            "summary": matrix.product_summary(&req.subject_product),
            "digest": matrix.digest(),
        }),
        "gaps_for_product" => json!({
            "ok": true,
            "gaps": matrix.gaps_for_product(&req.subject_product),
        }),
        "features_by_owner" => json!({
            "ok": true,
            "features": matrix.features_by_owner(&req.owner_tool_id),
        }),
        other => json!({
            "ok": false,
            "error": StepLogError::new(StepLogErrorCode::InvalidInput, "unknown_op", format!("unsupported owner_parity op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enforces_registered_owner_and_gap_task_invariants_and_persists() {
        let dir = tempfile::tempdir().unwrap();
        let store = dir.path().join("parity.json");
        let mut m = OwnerParityMatrix::new(Some(store.clone()), None).unwrap();

        let summary = m.product_summary("littlebird-v2");
        assert_eq!(summary["covered"], 4);
        assert_eq!(summary["partial"], 2);
        assert_eq!(summary["gap_unowned"], 1);
        assert_eq!(m.gaps_for_product("littlebird-v2").len(), 3);

        // Unregistered owner fails closed
        let bad = ParityRow {
            feature_id: "x:1".into(),
            subject_product: "x".into(),
            capability: "magic".into(),
            coverage_state: "covered".into(),
            owner_tool_id: "tool:nonexistent".into(),
            gap_task_id: String::new(),
            verification_mode: "owner_registry_checked".into(),
            notes: String::new(),
        };
        assert_eq!(
            m.upsert_row(bad, false).unwrap_err().code,
            StepLogErrorCode::ParityCoveredRequiresOwner
        );

        // Gap without gap_task_id fails closed
        let bad_gap = ParityRow {
            feature_id: "x:2".into(),
            subject_product: "x".into(),
            capability: "missing".into(),
            coverage_state: "gap_unowned".into(),
            owner_tool_id: String::new(),
            gap_task_id: String::new(),
            verification_mode: "owner_registry_checked".into(),
            notes: String::new(),
        };
        assert_eq!(
            m.upsert_row(bad_gap, false).unwrap_err().code,
            StepLogErrorCode::ParityGapRequiresTaskId
        );

        m.register_owner("tool:keep-a-step-log");
        let good = ParityRow {
            feature_id: "x:3".into(),
            subject_product: "x".into(),
            capability: "audit trail".into(),
            coverage_state: "covered".into(),
            owner_tool_id: "tool:keep-a-step-log".into(),
            gap_task_id: String::new(),
            verification_mode: "owner_registry_checked".into(),
            notes: "ok".into(),
        };
        m.upsert_row(good, true).unwrap();

        let reloaded = OwnerParityMatrix::new(Some(store.clone()), None).unwrap();
        assert_eq!(reloaded.digest(), m.digest());
        assert!(reloaded.features_by_owner("tool:keep-a-step-log").contains("x:3"));

        // Tampered or empty persisted digest fails closed on load()
        let mut raw_val: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&store).unwrap()).unwrap();
        raw_val["digest"] = json!("bad-digest");
        fs::write(&store, serde_json::to_string_pretty(&raw_val).unwrap()).unwrap();
        assert_eq!(
            OwnerParityMatrix::new(Some(store.clone()), None)
                .unwrap_err()
                .reason_code,
            "persisted_digest_mismatch"
        );
        raw_val["digest"] = json!("");
        fs::write(&store, serde_json::to_string_pretty(&raw_val).unwrap()).unwrap();
        assert_eq!(
            OwnerParityMatrix::new(Some(store), None)
                .unwrap_err()
                .reason_code,
            "persisted_digest_missing"
        );
    }
}
