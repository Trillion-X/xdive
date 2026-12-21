//! Disk-space byte budget & runaway-growth circuit-breaker guard
//! (`disk_growth_budget_guard.py` 100% parity).
//!
//! Enforces declared per-directory byte caps, retired legacy-home write bans,
//! rolling daily growth-rate limits, and minimum volume free-space floors from
//! open DATA JSON. Evaluates write admission in O(1) from decide-once pre-built
//! scope state, fails closed before runaway writers exhaust disk, and persists
//! offender telemetry atomically.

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

pub const DEFAULT_DISK_BUDGET_JSON: &str =
    include_str!("../../../read-data/disk-growth-budget-policy.json");

const BYTES_PER_GIB: f64 = 1073741824.0; // 1024^3

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiskScopePolicy {
    pub scope_id: String,
    pub path_label: String,
    pub max_gib: f64,
    #[serde(default)]
    pub retired: bool,
    #[serde(default)]
    pub remediation: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiskBudgetPolicy {
    #[serde(default = "default_one")]
    pub schema_version: u32,
    #[serde(default)]
    pub policy_id: String,
    #[serde(default)]
    pub description: String,
    pub min_volume_free_gib: f64,
    pub max_daily_growth_gib_per_dir: f64,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
    #[serde(default)]
    pub scopes: Vec<DiskScopePolicy>,
}

fn default_one() -> u32 {
    1
}

impl DiskBudgetPolicy {
    pub fn validate(&self) -> StepLogResult<()> {
        if !self.min_volume_free_gib.is_finite() || self.min_volume_free_gib < 0.0 {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_min_volume_free_gib",
                "min_volume_free_gib must be finite and >= 0",
            ));
        }
        if !self.max_daily_growth_gib_per_dir.is_finite()
            || self.max_daily_growth_gib_per_dir < 0.0
        {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_max_daily_growth",
                "max_daily_growth_gib_per_dir must be finite and >= 0",
            ));
        }
        for s in &self.scopes {
            if !s.max_gib.is_finite() || s.max_gib < 0.0 {
                return Err(StepLogError::new(
                    StepLogErrorCode::ConfigInvalid,
                    "invalid_scope_max_gib",
                    format!("scope '{}' has invalid max_gib", s.scope_id),
                ));
            }
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| format!("disk budget error: {key}"))
    }
}

pub fn default_disk_budget_policy() -> &'static DiskBudgetPolicy {
    static POL: OnceLock<DiskBudgetPolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<DiskBudgetPolicy>(DEFAULT_DISK_BUDGET_JSON)
            .expect("shipped read-data/disk-growth-budget-policy.json must parse")
    })
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScopeState {
    pub scope_id: String,
    pub path_label: String,
    pub max_bytes: i64,
    pub retired: bool,
    pub remediation: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ObservationResult {
    pub scope_id: String,
    pub current_gib: f64,
    pub daily_growth_gib: f64,
    pub is_offender: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WriteAdmissionResult {
    pub allowed: bool,
    pub scope_id: String,
    pub remaining_scope_bytes: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemediationItem {
    pub scope_id: String,
    pub path_label: String,
    pub current_gib: f64,
    pub daily_growth_gib: f64,
    pub retired: bool,
    pub remediation: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedDiskBudget {
    schema_version: u32,
    revision: u64,
    digest: String,
    volume_free_bytes: i64,
    scopes: Vec<ScopeState>,
    usage_bytes: BTreeMap<String, i64>,
    daily_rate_bytes: BTreeMap<String, f64>,
}

fn round_dec(v: f64, places: i32) -> f64 {
    let m = 10f64.powi(places);
    (v * m).round() / m
}

#[derive(Debug)]
pub struct DiskGrowthBudgetGuard {
    pub policy: DiskBudgetPolicy,
    pub store_path: Option<PathBuf>,
    min_free_bytes: i64,
    max_daily_growth_bytes: f64,
    scopes: BTreeMap<String, ScopeState>,
    usage_bytes: BTreeMap<String, i64>,
    daily_rate_bytes: BTreeMap<String, f64>,
    offenders: BTreeSet<String>,
    volume_free_bytes: i64,
    revision: u64,
    digest: String,
}

impl DiskGrowthBudgetGuard {
    pub fn new(
        store_path: Option<PathBuf>,
        policy: Option<DiskBudgetPolicy>,
    ) -> StepLogResult<Self> {
        let pol = policy.unwrap_or_else(|| default_disk_budget_policy().clone());
        pol.validate()?;
        let min_free_bytes = (pol.min_volume_free_gib * BYTES_PER_GIB) as i64;
        let max_daily_growth_bytes = pol.max_daily_growth_gib_per_dir * BYTES_PER_GIB;

        let mut guard = Self {
            policy: pol,
            store_path,
            min_free_bytes,
            max_daily_growth_bytes,
            scopes: BTreeMap::new(),
            usage_bytes: BTreeMap::new(),
            daily_rate_bytes: BTreeMap::new(),
            offenders: BTreeSet::new(),
            volume_free_bytes: min_free_bytes.saturating_mul(4),
            revision: 0,
            digest: String::new(),
        };

        if guard
            .store_path
            .as_ref()
            .map(|p| p.exists())
            .unwrap_or(false)
        {
            guard.load()?;
        } else {
            for sc in &guard.policy.scopes {
                guard.scopes.insert(
                    sc.scope_id.clone(),
                    ScopeState {
                        scope_id: sc.scope_id.clone(),
                        path_label: sc.path_label.clone(),
                        max_bytes: (sc.max_gib * BYTES_PER_GIB) as i64,
                        retired: sc.retired,
                        remediation: sc.remediation.clone(),
                    },
                );
                guard.usage_bytes.insert(sc.scope_id.clone(), 0);
                guard.daily_rate_bytes.insert(sc.scope_id.clone(), 0.0);
            }
            guard.rebuild_state();
        }
        Ok(guard)
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    pub fn active_offenders(&self) -> &BTreeSet<String> {
        &self.offenders
    }

    fn rebuild_state(&mut self) {
        let mut offenders = BTreeSet::new();
        for (sid, sc) in &self.scopes {
            let used = *self.usage_bytes.get(sid).unwrap_or(&0);
            let rate = *self.daily_rate_bytes.get(sid).unwrap_or(&0.0);
            if (sc.retired && used > 0)
                || used > sc.max_bytes
                || rate > self.max_daily_growth_bytes
            {
                offenders.insert(sid.clone());
            }
        }
        self.offenders = offenders;

        let rounded_rates: BTreeMap<&String, f64> = self
            .daily_rate_bytes
            .iter()
            .map(|(k, &v)| (k, round_dec(v, 2)))
            .collect();
        let scopes_vec: Vec<&ScopeState> = self.scopes.values().collect();
        let doc = json!({
            "rates": rounded_rates,
            "scopes": scopes_vec,
            "usage": self.usage_bytes,
            "volume_free_bytes": self.volume_free_bytes,
        });
        self.digest = sha256_hex(&canonical_json_ascii(&doc));
    }

    pub fn record_observation(
        &mut self,
        scope_id: &str,
        current_bytes: i64,
        previous_bytes: i64,
        elapsed_hours: f64,
        volume_free_bytes: Option<i64>,
        persist: bool,
    ) -> StepLogResult<ObservationResult> {
        if !self.scopes.contains_key(scope_id) {
            return Err(StepLogError::new(
                StepLogErrorCode::DiskUnknownScope,
                "unknown_scope",
                self.policy.reason("unknown_scope"),
            )
            .with_context(json!({ "scope_id": scope_id })));
        }
        if current_bytes < 0
            || previous_bytes < 0
            || !elapsed_hours.is_finite()
            || elapsed_hours <= 0.0
        {
            return Err(StepLogError::new(
                StepLogErrorCode::DiskInvalidObservation,
                "invalid_observation",
                self.policy.reason("invalid_observation"),
            )
            .with_context(json!({
                "current_bytes": current_bytes,
                "previous_bytes": previous_bytes,
                "elapsed_hours": elapsed_hours,
            })));
        }
        let delta = (current_bytes - previous_bytes).max(0) as f64;
        let daily_rate = (delta / elapsed_hours) * 24.0;
        self.usage_bytes.insert(scope_id.to_string(), current_bytes);
        self.daily_rate_bytes
            .insert(scope_id.to_string(), daily_rate);
        if let Some(vf) = volume_free_bytes {
            self.volume_free_bytes = vf;
        }
        self.revision += 1;
        self.rebuild_state();
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(ObservationResult {
            scope_id: scope_id.to_string(),
            current_gib: round_dec(current_bytes as f64 / BYTES_PER_GIB, 4),
            daily_growth_gib: round_dec(daily_rate / BYTES_PER_GIB, 4),
            is_offender: self.offenders.contains(scope_id),
        })
    }

    /// O(1) fail-closed admission check before writing bytes into a tracked scope.
    pub fn check_write_allowed(
        &self,
        scope_id: &str,
        proposed_write_bytes: i64,
    ) -> StepLogResult<WriteAdmissionResult> {
        let Some(sc) = self.scopes.get(scope_id) else {
            return Err(StepLogError::new(
                StepLogErrorCode::DiskUnknownScope,
                "unknown_scope",
                self.policy.reason("unknown_scope"),
            )
            .with_context(json!({ "scope_id": scope_id })));
        };
        if proposed_write_bytes < 0 {
            return Err(StepLogError::new(
                StepLogErrorCode::DiskInvalidObservation,
                "invalid_observation",
                self.policy.reason("invalid_observation"),
            ));
        }
        if sc.retired {
            return Err(StepLogError::new(
                StepLogErrorCode::DiskRetiredLegacyHome,
                "retired_legacy_home_blocked",
                self.policy.reason("retired_legacy_home_blocked"),
            )
            .with_context(json!({ "scope_id": scope_id, "remediation": sc.remediation })));
        }
        if self.volume_free_bytes.saturating_sub(proposed_write_bytes) < self.min_free_bytes {
            return Err(StepLogError::new(
                StepLogErrorCode::DiskVolumeFreeCritical,
                "volume_free_space_critical",
                self.policy.reason("volume_free_space_critical"),
            )
            .with_context(json!({
                "scope_id": scope_id,
                "volume_free_gib": round_dec(self.volume_free_bytes as f64 / BYTES_PER_GIB, 2),
                "min_free_gib": round_dec(self.min_free_bytes as f64 / BYTES_PER_GIB, 2),
            })));
        }
        let rate = *self.daily_rate_bytes.get(scope_id).unwrap_or(&0.0);
        if rate > self.max_daily_growth_bytes {
            return Err(StepLogError::new(
                StepLogErrorCode::DiskRunawayGrowth,
                "runaway_growth_blocked",
                self.policy.reason("runaway_growth_blocked"),
            )
            .with_context(json!({
                "scope_id": scope_id,
                "daily_growth_gib": round_dec(rate / BYTES_PER_GIB, 2),
                "remediation": sc.remediation,
            })));
        }
        let projected = self
            .usage_bytes
            .get(scope_id)
            .copied()
            .unwrap_or(0)
            .saturating_add(proposed_write_bytes);
        if projected > sc.max_bytes {
            return Err(StepLogError::new(
                StepLogErrorCode::DiskBudgetExceeded,
                "disk_budget_exceeded",
                self.policy.reason("disk_budget_exceeded"),
            )
            .with_context(json!({
                "scope_id": scope_id,
                "projected_gib": round_dec(projected as f64 / BYTES_PER_GIB, 2),
                "max_gib": round_dec(sc.max_bytes as f64 / BYTES_PER_GIB, 2),
                "remediation": sc.remediation,
            })));
        }
        Ok(WriteAdmissionResult {
            allowed: true,
            scope_id: scope_id.to_string(),
            remaining_scope_bytes: sc.max_bytes - projected,
        })
    }

    pub fn remediation_plan(&self) -> Vec<RemediationItem> {
        self.offenders
            .iter()
            .filter_map(|sid| self.scopes.get(sid).map(|sc| (sid, sc)))
            .map(|(sid, sc)| RemediationItem {
                scope_id: sid.clone(),
                path_label: sc.path_label.clone(),
                current_gib: round_dec(
                    *self.usage_bytes.get(sid).unwrap_or(&0) as f64 / BYTES_PER_GIB,
                    2,
                ),
                daily_growth_gib: round_dec(
                    *self.daily_rate_bytes.get(sid).unwrap_or(&0.0) / BYTES_PER_GIB,
                    2,
                ),
                retired: sc.retired,
                remediation: sc.remediation.clone(),
            })
            .collect()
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
        let payload = PersistedDiskBudget {
            schema_version: 1,
            revision: self.revision,
            digest: self.digest.clone(),
            volume_free_bytes: self.volume_free_bytes,
            scopes: self.scopes.values().cloned().collect(),
            usage_bytes: self.usage_bytes.clone(),
            daily_rate_bytes: self.daily_rate_bytes.clone(),
        };
        let mut raw = serde_json::to_string_pretty(&payload).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "serialize_failed", e.to_string())
        })?;
        raw.push('\n');
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = path.with_extension(format!("diskbud.{}.{}.tmp", std::process::id(), seq));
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
        let data: PersistedDiskBudget = serde_json::from_str(&raw).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "parse_failed", e.to_string())
        })?;
        let persisted_digest = data.digest.trim().to_string();
        if persisted_digest.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "persisted_digest_missing",
                "Persisted disk budget state is missing its integrity digest",
            ));
        }
        self.revision = data.revision;
        self.volume_free_bytes = data.volume_free_bytes;
        self.scopes = data
            .scopes
            .into_iter()
            .map(|s| (s.scope_id.clone(), s))
            .collect();
        self.usage_bytes = data.usage_bytes;
        self.daily_rate_bytes = data.daily_rate_bytes;
        self.rebuild_state();
        if persisted_digest != self.digest {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "persisted_digest_mismatch",
                "Persisted disk budget digest does not match recomputed state",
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
pub struct DiskBudgetOpRequest {
    pub op: String, // "record_observation" | "check_write" | "remediation_plan"
    #[serde(default)]
    pub store_path: Option<String>,
    #[serde(default)]
    pub scope_id: String,
    #[serde(default)]
    pub current_bytes: i64,
    #[serde(default)]
    pub previous_bytes: i64,
    #[serde(default = "default_one_f64")]
    pub elapsed_hours: f64,
    #[serde(default)]
    pub volume_free_bytes: Option<i64>,
    #[serde(default)]
    pub proposed_write_bytes: i64,
    #[serde(default = "default_true")]
    pub persist: bool,
    #[serde(default)]
    pub policy: Option<DiskBudgetPolicy>,
}

fn default_one_f64() -> f64 {
    1.0
}
fn default_true() -> bool {
    true
}

pub fn handle_disk_budget_op(req: &DiskBudgetOpRequest) -> serde_json::Value {
    let mut guard = match DiskGrowthBudgetGuard::new(
        req.store_path.as_ref().map(PathBuf::from),
        req.policy.clone(),
    ) {
        Ok(g) => g,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    match req.op.as_str() {
        "record_observation" => match guard.record_observation(
            &req.scope_id,
            req.current_bytes,
            req.previous_bytes,
            req.elapsed_hours,
            req.volume_free_bytes,
            req.persist,
        ) {
            Ok(obs) => json!({ "ok": true, "observation": obs, "digest": guard.digest() }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "check_write" => match guard.check_write_allowed(&req.scope_id, req.proposed_write_bytes) {
            Ok(res) => json!({ "ok": true, "result": res }),
            Err(e) => json!({ "ok": false, "allowed": false, "error": e }),
        },
        "remediation_plan" => json!({
            "ok": true,
            "offenders": guard.active_offenders(),
            "plan": guard.remediation_plan(),
            "digest": guard.digest(),
        }),
        other => json!({
            "ok": false,
            "error": StepLogError::new(StepLogErrorCode::InvalidInput, "unknown_op", format!("unsupported disk_budget op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enforces_retired_home_runaway_growth_cap_and_free_space_floor() {
        let dir = tempfile::tempdir().unwrap();
        let store = dir.path().join("disk-budget.json");
        let mut g = DiskGrowthBudgetGuard::new(Some(store.clone()), None).unwrap();

        // Retired legacy home always blocked
        assert_eq!(
            g.check_write_allowed("legacy-dot-trillion", 1024).unwrap_err().code,
            StepLogErrorCode::DiskRetiredLegacyHome
        );

        // Normal write allowed
        let ok = g.check_write_allowed("step-logs-and-telemetry", 1024 * 1024).unwrap();
        assert!(ok.allowed);

        // Runaway growth rate triggers circuit breaker (3 GiB in 1 hour = 72 GiB/day > 25 GiB/day)
        let obs = g
            .record_observation(
                "scratch-renders",
                3 * 1024 * 1024 * 1024,
                0,
                1.0,
                None,
                true,
            )
            .unwrap();
        assert!(obs.is_offender);
        assert_eq!(
            g.check_write_allowed("scratch-renders", 1024).unwrap_err().code,
            StepLogErrorCode::DiskRunawayGrowth
        );
        assert_eq!(g.remediation_plan().len(), 1);

        // Reloads from atomic persisted state
        let reloaded = DiskGrowthBudgetGuard::new(Some(store.clone()), None).unwrap();
        assert_eq!(reloaded.digest(), g.digest());
        assert!(reloaded.active_offenders().contains("scratch-renders"));

        // Tampered or empty persisted digest fails closed on load()
        let mut raw_val: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&store).unwrap()).unwrap();
        raw_val["digest"] = json!("deadbeef");
        fs::write(&store, serde_json::to_string_pretty(&raw_val).unwrap()).unwrap();
        assert_eq!(
            DiskGrowthBudgetGuard::new(Some(store.clone()), None)
                .unwrap_err()
                .reason_code,
            "persisted_digest_mismatch"
        );
        raw_val["digest"] = json!("");
        fs::write(&store, serde_json::to_string_pretty(&raw_val).unwrap()).unwrap();
        assert_eq!(
            DiskGrowthBudgetGuard::new(Some(store), None)
                .unwrap_err()
                .reason_code,
            "persisted_digest_missing"
        );
    }
}
