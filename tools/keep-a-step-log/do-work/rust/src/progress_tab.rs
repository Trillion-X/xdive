//! V46-tl535: Dedicated Progress checklist tab router, O(1) decide-once ring counter,
//! and spoken progress speech switch (`progress_checklist_tab.py` + `progress_switch.py` 100% parity).

use crate::audit_ledger::sha256_hex;
use crate::errors::{StepLogError, StepLogErrorCode, StepLogResult};
use chrono::Utc;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::Write;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

pub const DEFAULT_PROGRESS_TAB_JSON: &str =
    include_str!("../../../read-data/progress-checklist-tab-policy.json");

pub const PROGRESS_ROW_NAME: &str = "progress.json";
pub const PROGRESS_OFF_PHRASES: &[&str] = &["stop progress", "turn progress off"];
pub const PROGRESS_ON_PHRASES: &[&str] = &["progress on", "start progress", "turn progress on"];

fn non_alpha_space_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[^a-z ]").unwrap())
}

// ------------------------------------------------------------------ Spoken Progress Switch (`progress_switch.py`)

fn progress_row_path(data_dir: impl AsRef<Path>) -> PathBuf {
    data_dir.as_ref().join("watch").join(PROGRESS_ROW_NAME)
}

pub fn progress_switch_is_on(data_dir: impl AsRef<Path>) -> bool {
    let row = progress_row_path(data_dir);
    if !row.exists() {
        return true;
    }
    fs::read_to_string(row)
        .ok()
        .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
        .and_then(|v| v.get("progress").and_then(|b| b.as_bool()))
        .unwrap_or(true)
}

pub fn progress_switch_set_on(
    data_dir: impl AsRef<Path>,
    on: bool,
    words: &str,
) -> StepLogResult<()> {
    let row = progress_row_path(data_dir);
    if let Some(parent) = row.parent() {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true).mode(0o700);
        builder.create(parent).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "mkdir_failed", e.to_string())
        })?;
    }
    let clipped: String = words.chars().take(200).collect();
    let payload = json!({
        "progress": on,
        "set_at": Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
        "by": clipped,
    });
    fs::write(
        &row,
        serde_json::to_string(&payload).unwrap_or_default().as_bytes(),
    )
    .map_err(|e| StepLogError::new(StepLogErrorCode::IoError, "write_failed", e.to_string()))?;
    Ok(())
}

/// True for `'progress on'`, False for `'stop progress'`, None for any other words.
pub fn progress_switch_in(text: &str) -> Option<bool> {
    let lower = text.to_lowercase();
    let replaced = non_alpha_space_re().replace_all(&lower, " ");
    let words: String = replaced.split_whitespace().collect::<Vec<_>>().join(" ");
    for tail in ["", " please", " now"] {
        if PROGRESS_OFF_PHRASES
            .iter()
            .any(|p| words == format!("{p}{tail}"))
        {
            return Some(false);
        }
        if PROGRESS_ON_PHRASES
            .iter()
            .any(|p| words == format!("{p}{tail}"))
        {
            return Some(true);
        }
    }
    None
}

// ------------------------------------------------------------------ Progress Checklist Tab Router

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProgressTabPolicy {
    #[serde(default = "default_one")]
    pub schema_version: u32,
    pub widget_id: String,
    pub dedicated_tab_id: String,
    pub dedicated_tab_label: String,
    #[serde(default = "default_true")]
    pub require_separate_tab: bool,
    #[serde(default)]
    pub forbidden_tabs: Vec<String>,
    #[serde(default)]
    pub allowed_step_statuses: Vec<String>,
    #[serde(default)]
    pub completed_statuses: Vec<String>,
    #[serde(default)]
    pub allowed_actor_kinds: Vec<String>,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
}

fn default_one() -> u32 {
    1
}
fn default_true() -> bool {
    true
}

impl ProgressTabPolicy {
    pub fn validate(&self) -> StepLogResult<()> {
        if self.widget_id.trim().is_empty() || self.dedicated_tab_id.trim().is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_progress_tab_policy",
                "widget_id and dedicated_tab_id must be non-empty",
            ));
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| format!("progress tab error: {key}"))
    }
}

pub fn default_progress_tab_policy() -> &'static ProgressTabPolicy {
    static POL: OnceLock<ProgressTabPolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<ProgressTabPolicy>(DEFAULT_PROGRESS_TAB_JSON)
            .expect("shipped read-data/progress-checklist-tab-policy.json must parse")
    })
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChecklistStepRow {
    pub step_id: String,
    pub title: String,
    pub status: String,
    pub updated_by_kind: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProgressTabViewSummary {
    pub tab_id: String,
    pub tab_label: String,
    pub widget_id: String,
    pub completed_steps: usize,
    pub total_steps: usize,
    pub circle_label: String,
    pub completion_ratio: f64,
    pub completion_percent: f64,
    pub status_counts: BTreeMap<String, usize>,
    pub revision: u64,
    pub digest: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedProgressTab {
    schema_version: u32,
    revision: u64,
    steps: Vec<ChecklistStepRow>,
}

pub struct ProgressChecklistTabRouter {
    pub policy: ProgressTabPolicy,
    pub store_path: Option<PathBuf>,
    forbidden_tabs: BTreeSet<String>,
    allowed_statuses: BTreeSet<String>,
    completed_statuses: BTreeSet<String>,
    allowed_actors: BTreeSet<String>,
    steps: BTreeMap<String, ChecklistStepRow>,
    status_counts: BTreeMap<String, usize>,
    completed_count: usize,
    total_count: usize,
    revision: u64,
    cached_summary: ProgressTabViewSummary,
}

impl ProgressChecklistTabRouter {
    pub fn new(
        store_path: Option<PathBuf>,
        policy: Option<ProgressTabPolicy>,
    ) -> StepLogResult<Self> {
        let pol = policy.unwrap_or_else(|| default_progress_tab_policy().clone());
        pol.validate()?;
        let forbidden_tabs = pol.forbidden_tabs.iter().cloned().collect();
        let allowed_statuses: BTreeSet<String> = pol.allowed_step_statuses.iter().cloned().collect();
        let completed_statuses = pol.completed_statuses.iter().cloned().collect();
        let allowed_actors = pol.allowed_actor_kinds.iter().cloned().collect();
        let status_counts: BTreeMap<String, usize> =
            allowed_statuses.iter().map(|s| (s.clone(), 0)).collect();
        let dummy_summary = ProgressTabViewSummary {
            tab_id: pol.dedicated_tab_id.clone(),
            tab_label: pol.dedicated_tab_label.clone(),
            widget_id: pol.widget_id.clone(),
            completed_steps: 0,
            total_steps: 0,
            circle_label: "0 of 0 steps".to_string(),
            completion_ratio: 0.0,
            completion_percent: 0.0,
            status_counts: status_counts.clone(),
            revision: 0,
            digest: String::new(),
        };
        let mut router = Self {
            policy: pol,
            store_path,
            forbidden_tabs,
            allowed_statuses,
            completed_statuses,
            allowed_actors,
            steps: BTreeMap::new(),
            status_counts,
            completed_count: 0,
            total_count: 0,
            revision: 0,
            cached_summary: dummy_summary,
        };
        router.recompute_summary();
        if router
            .store_path
            .as_ref()
            .map(|p| p.exists())
            .unwrap_or(false)
        {
            router.load()?;
        }
        Ok(router)
    }

    pub fn validate_tab_placement(
        &self,
        tab_id: &str,
        widget_id: Option<&str>,
    ) -> StepLogResult<serde_json::Value> {
        let target_widget = widget_id.unwrap_or(&self.policy.widget_id);
        if self.forbidden_tabs.contains(tab_id) {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressForbiddenTabMount,
                "forbidden_tab_mount",
                self.policy.reason("forbidden_tab_mount"),
            )
            .with_context(json!({
                "tab_id": tab_id,
                "widget_id": target_widget,
                "required_tab": self.policy.dedicated_tab_id,
            })));
        }
        if tab_id != self.policy.dedicated_tab_id {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressWrongTabTarget,
                "wrong_tab_target",
                self.policy.reason("wrong_tab_target"),
            )
            .with_context(json!({
                "tab_id": tab_id,
                "required_tab": self.policy.dedicated_tab_id,
            })));
        }
        Ok(json!({
            "ok": true,
            "tab_id": self.policy.dedicated_tab_id,
            "tab_label": self.policy.dedicated_tab_label,
            "widget_id": target_widget,
        }))
    }

    pub fn validate_workspace_tabs(
        &self,
        tab_widgets: &BTreeMap<String, Vec<String>>,
    ) -> StepLogResult<serde_json::Value> {
        for (tab_id, widgets) in tab_widgets {
            if widgets.iter().any(|w| w == &self.policy.widget_id) {
                self.validate_tab_placement(tab_id, Some(&self.policy.widget_id))?;
            }
        }
        let in_dedicated = tab_widgets
            .get(&self.policy.dedicated_tab_id)
            .map(|ws| ws.iter().any(|w| w == &self.policy.widget_id))
            .unwrap_or(false);
        if !in_dedicated {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressWrongTabTarget,
                "wrong_tab_target",
                self.policy.reason("wrong_tab_target"),
            )
            .with_context(json!({
                "required_tab": self.policy.dedicated_tab_id,
                "widget_id": self.policy.widget_id,
            })));
        }
        Ok(json!({ "ok": true, "dedicated_tab_id": self.policy.dedicated_tab_id }))
    }

    fn recompute_summary(&mut self) {
        let total = self.total_count;
        let completed = self.completed_count;
        let ratio = if total > 0 {
            ((completed as f64 / total as f64) * 1_000_000.0).round() / 1_000_000.0
        } else {
            0.0
        };
        let percent = ((ratio * 100.0) * 100.0).round() / 100.0;
        let counts_str = self
            .status_counts
            .iter()
            .map(|(k, v)| format!("('{k}', {v})"))
            .collect::<Vec<_>>()
            .join(", ");
        let digest = sha256_hex(&format!(
            "{}:{}:{}:[{}]",
            self.revision, completed, total, counts_str
        ));
        self.cached_summary = ProgressTabViewSummary {
            tab_id: self.policy.dedicated_tab_id.clone(),
            tab_label: self.policy.dedicated_tab_label.clone(),
            widget_id: self.policy.widget_id.clone(),
            completed_steps: completed,
            total_steps: total,
            circle_label: format!("{completed} of {total} steps"),
            completion_ratio: ratio,
            completion_percent: percent,
            status_counts: self.status_counts.clone(),
            revision: self.revision,
            digest,
        };
    }

    pub fn add_step(
        &mut self,
        step_id: &str,
        title: &str,
        status: &str,
        actor_kind: &str,
        persist: bool,
    ) -> StepLogResult<ChecklistStepRow> {
        let sid = step_id.trim();
        if sid.is_empty() || self.steps.contains_key(sid) {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressInvalidStep,
                "duplicate_step_id",
                self.policy.reason("duplicate_step_id"),
            )
            .with_context(json!({ "step_id": sid })));
        }
        let clean_title = title.trim();
        if clean_title.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressInvalidStep,
                "empty_step_title",
                self.policy.reason("empty_step_title"),
            ));
        }
        if !self.allowed_statuses.contains(status) {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressInvalidStep,
                "unknown_step_status",
                self.policy.reason("unknown_step_status"),
            )
            .with_context(json!({ "status": status })));
        }
        if !self.allowed_actors.contains(actor_kind) {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressInvalidStep,
                "unknown_actor_kind",
                self.policy.reason("unknown_actor_kind"),
            )
            .with_context(json!({ "actor_kind": actor_kind })));
        }
        let row = ChecklistStepRow {
            step_id: sid.to_string(),
            title: clean_title.to_string(),
            status: status.to_string(),
            updated_by_kind: actor_kind.to_string(),
        };
        self.steps.insert(sid.to_string(), row.clone());
        self.total_count += 1;
        *self.status_counts.entry(status.to_string()).or_insert(0) += 1;
        if self.completed_statuses.contains(status) {
            self.completed_count += 1;
        }
        self.revision += 1;
        self.recompute_summary();
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(row)
    }

    pub fn set_step_status(
        &mut self,
        step_id: &str,
        status: &str,
        actor_kind: &str,
        persist: bool,
    ) -> StepLogResult<ChecklistStepRow> {
        if !self.steps.contains_key(step_id) {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressInvalidStep,
                "unknown_step_id",
                self.policy.reason("unknown_step_id"),
            )
            .with_context(json!({ "step_id": step_id })));
        }
        if !self.allowed_statuses.contains(status) {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressInvalidStep,
                "unknown_step_status",
                self.policy.reason("unknown_step_status"),
            )
            .with_context(json!({ "status": status })));
        }
        if !self.allowed_actors.contains(actor_kind) {
            return Err(StepLogError::new(
                StepLogErrorCode::ProgressInvalidStep,
                "unknown_actor_kind",
                self.policy.reason("unknown_actor_kind"),
            )
            .with_context(json!({ "actor_kind": actor_kind })));
        }
        let old_status = self.steps[step_id].status.clone();
        if old_status != status {
            if let Some(c) = self.status_counts.get_mut(&old_status) {
                *c = c.saturating_sub(1);
            }
            *self.status_counts.entry(status.to_string()).or_insert(0) += 1;
            let was_done = self.completed_statuses.contains(&old_status);
            let now_done = self.completed_statuses.contains(status);
            if now_done && !was_done {
                self.completed_count += 1;
            } else if was_done && !now_done {
                self.completed_count = self.completed_count.saturating_sub(1);
            }
            if let Some(row) = self.steps.get_mut(step_id) {
                row.status = status.to_string();
                row.updated_by_kind = actor_kind.to_string();
            }
            self.revision += 1;
            self.recompute_summary();
            if persist && self.store_path.is_some() {
                self.save()?;
            }
        }
        Ok(self.steps[step_id].clone())
    }

    pub fn get_progress_tab_view(&self) -> &ProgressTabViewSummary {
        &self.cached_summary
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
        let payload = PersistedProgressTab {
            schema_version: 1,
            revision: self.revision,
            steps: self.steps.values().cloned().collect(),
        };
        let mut raw = serde_json::to_string_pretty(&payload).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "serialize_failed", e.to_string())
        })?;
        raw.push('\n');
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = path.with_extension(format!("prog.{}.{}.tmp", std::process::id(), seq));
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
        if !path.exists() {
            return Ok(());
        }
        let raw = fs::read_to_string(path).map_err(|e| {
            StepLogError::new(StepLogErrorCode::IoError, "read_failed", e.to_string())
        })?;
        let data: PersistedProgressTab = serde_json::from_str(&raw).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "parse_failed", e.to_string())
        })?;
        self.steps.clear();
        self.status_counts = self
            .allowed_statuses
            .iter()
            .map(|s| (s.clone(), 0))
            .collect();
        self.completed_count = 0;
        self.total_count = 0;
        for row in data.steps {
            self.add_step(
                &row.step_id,
                &row.title,
                &row.status,
                &row.updated_by_kind,
                false,
            )?;
        }
        self.revision = data.revision;
        self.recompute_summary();
        Ok(())
    }
}

#[derive(Debug, Deserialize)]
pub struct ProgressTabOpRequest {
    pub op: String, // "validate_placement" | "validate_workspace" | "add_step" | "set_status" | "view"
    #[serde(default)]
    pub store_path: Option<String>,
    #[serde(default)]
    pub tab_id: String,
    #[serde(default)]
    pub widget_id: Option<String>,
    #[serde(default)]
    pub tab_widgets: BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub step_id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default = "default_todo")]
    pub status: String,
    #[serde(default = "default_human")]
    pub actor_kind: String,
    #[serde(default = "default_true")]
    pub persist: bool,
    #[serde(default)]
    pub policy: Option<ProgressTabPolicy>,
}

fn default_todo() -> String {
    "todo".to_string()
}
fn default_human() -> String {
    "human".to_string()
}

pub fn handle_progress_tab_op(req: &ProgressTabOpRequest) -> serde_json::Value {
    let mut router = match ProgressChecklistTabRouter::new(
        req.store_path.as_ref().map(PathBuf::from),
        req.policy.clone(),
    ) {
        Ok(r) => r,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    match req.op.as_str() {
        "validate_placement" => match router.validate_tab_placement(&req.tab_id, req.widget_id.as_deref()) {
            Ok(v) => json!({ "ok": true, "result": v }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "validate_workspace" => match router.validate_workspace_tabs(&req.tab_widgets) {
            Ok(v) => json!({ "ok": true, "result": v }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "add_step" => match router.add_step(&req.step_id, &req.title, &req.status, &req.actor_kind, req.persist) {
            Ok(row) => json!({ "ok": true, "step": row, "view": router.get_progress_tab_view() }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "set_status" => match router.set_step_status(&req.step_id, &req.status, &req.actor_kind, req.persist) {
            Ok(row) => json!({ "ok": true, "step": row, "view": router.get_progress_tab_view() }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "view" => json!({ "ok": true, "view": router.get_progress_tab_view() }),
        other => json!({
            "ok": false,
            "error": StepLogError::new(StepLogErrorCode::InvalidInput, "unknown_op", format!("unsupported progress_tab op: {other}"))
        }),
    }
}

#[derive(Debug, Deserialize)]
pub struct ProgressSwitchOpRequest {
    pub op: String, // "is_on" | "set_on" | "switch_in"
    #[serde(default)]
    pub data_dir: Option<String>,
    #[serde(default)]
    pub on: bool,
    #[serde(default)]
    pub text: String,
}

pub fn handle_progress_switch_op(req: &ProgressSwitchOpRequest) -> serde_json::Value {
    match req.op.as_str() {
        "switch_in" => json!({ "ok": true, "toggle": progress_switch_in(&req.text) }),
        "is_on" => {
            let Some(dir) = req.data_dir.as_deref() else {
                return json!({ "ok": false, "error": "missing data_dir" });
            };
            json!({ "ok": true, "on": progress_switch_is_on(dir) })
        }
        "set_on" => {
            let Some(dir) = req.data_dir.as_deref() else {
                return json!({ "ok": false, "error": "missing data_dir" });
            };
            match progress_switch_set_on(dir, req.on, &req.text) {
                Ok(()) => json!({ "ok": true, "on": req.on }),
                Err(e) => json!({ "ok": false, "error": e }),
            }
        }
        other => json!({ "ok": false, "error": format!("unsupported progress_switch op: {other}") }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enforces_progress_tab_isolation_incremental_counts_and_spoken_switch() {
        let dir = tempfile::tempdir().unwrap();
        let store = dir.path().join("progress.json");
        let mut router = ProgressChecklistTabRouter::new(Some(store.clone()), None).unwrap();

        // Forbidden inside History
        assert_eq!(
            router.validate_tab_placement("history", None).unwrap_err().code,
            StepLogErrorCode::ProgressForbiddenTabMount
        );
        assert!(router.validate_tab_placement("progress", None).is_ok());

        router.add_step("s1", "Port Rust", "todo", "agent", true).unwrap();
        router.add_step("s2", "Run tests", "done", "human", true).unwrap();
        assert_eq!(router.get_progress_tab_view().circle_label, "1 of 2 steps");

        router.set_step_status("s1", "done", "agent", true).unwrap();
        assert_eq!(router.get_progress_tab_view().circle_label, "2 of 2 steps");
        assert!((router.get_progress_tab_view().completion_percent - 100.0).abs() < 1e-6);

        let reloaded = ProgressChecklistTabRouter::new(Some(store), None).unwrap();
        assert_eq!(reloaded.get_progress_tab_view().circle_label, "2 of 2 steps");

        // Spoken switch phrases
        assert_eq!(progress_switch_in("stop progress please!"), Some(false));
        assert_eq!(progress_switch_in("Turn progress on now"), Some(true));
        assert_eq!(progress_switch_in("let us check our progress today"), None);
        assert!(progress_switch_is_on(dir.path()));
        progress_switch_set_on(dir.path(), false, "stop progress").unwrap();
        assert!(!progress_switch_is_on(dir.path()));
    }
}
