//! V46-tl527: Built History timeline view locator and decide-once chronological index
//! (`history_timeline_view.py` 100% parity).
//!
//! Pre-indexes chronological entries by day bucket, actor, and kind on write (decide-once)
//! so `render_timeline` serves paginated filtered slices in O(1)/O(k) without sorting on read,
//! and refuses disallowed embedded widgets (such as progress checklists) fail-closed.

use crate::audit_ledger::{canonical_json_ascii, sha256_hex};
use crate::errors::{StepLogError, StepLogErrorCode, StepLogResult};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

pub const DEFAULT_HISTORY_POLICY_JSON: &str =
    include_str!("../../../read-data/history-timeline-view-policy.json");

fn iso_day_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^(\d{4}-\d{2}-\d{2})T\d{2}:\d{2}:\d{2}").unwrap())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HistoryTimelinePolicy {
    #[serde(default = "default_one")]
    pub schema_version: u32,
    pub view_id: String,
    pub tab_id: String,
    #[serde(default = "default_sort")]
    pub sort_order: String,
    #[serde(default = "default_page")]
    pub default_page_size: usize,
    #[serde(default = "default_max_page")]
    pub max_page_size: usize,
    #[serde(default = "default_true")]
    pub require_actor_id: bool,
    #[serde(default = "default_true")]
    pub require_iso_timestamp: bool,
    #[serde(default = "default_true")]
    pub require_day_bucket: bool,
    #[serde(default)]
    pub allowed_actor_kinds: Vec<String>,
    #[serde(default)]
    pub allowed_entry_kinds: Vec<String>,
    #[serde(default)]
    pub disallowed_embedded_widgets: Vec<String>,
    #[serde(default)]
    pub reason_codes: BTreeMap<String, String>,
}

fn default_one() -> u32 {
    1
}
fn default_sort() -> String {
    "newest_first".to_string()
}
fn default_page() -> usize {
    50
}
fn default_max_page() -> usize {
    100
}
fn default_true() -> bool {
    true
}

impl HistoryTimelinePolicy {
    pub fn validate(&self) -> StepLogResult<()> {
        if self.default_page_size == 0 || self.default_page_size > self.max_page_size {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "invalid_page_config",
                "default_page_size must be in 1..=max_page_size",
            ));
        }
        Ok(())
    }

    fn reason(&self, key: &str) -> String {
        self.reason_codes
            .get(key)
            .cloned()
            .unwrap_or_else(|| format!("history timeline error: {key}"))
    }
}

pub fn default_history_policy() -> &'static HistoryTimelinePolicy {
    static POL: OnceLock<HistoryTimelinePolicy> = OnceLock::new();
    POL.get_or_init(|| {
        serde_json::from_str::<HistoryTimelinePolicy>(DEFAULT_HISTORY_POLICY_JSON)
            .expect("shipped read-data/history-timeline-view-policy.json must parse")
    })
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegisteredViewBinding {
    pub view_id: String,
    #[serde(default)]
    pub tab_id: String,
    #[serde(default)]
    pub entry_point: String,
    #[serde(default)]
    pub widgets: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TimelineEntryInput {
    pub entry_id: String,
    pub occurred_at: String,
    #[serde(default)]
    pub actor_id: String,
    pub actor_kind: String,
    pub kind: String,
    pub summary: String,
    #[serde(default)]
    pub ref_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TimelineEntry {
    pub entry_id: String,
    pub occurred_at: String,
    pub day: String,
    pub actor_id: String,
    pub actor_kind: String,
    pub kind: String,
    pub summary: String,
    pub ref_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RenderedTimelinePage {
    pub view_id: String,
    pub tab_id: String,
    pub total: usize,
    pub day_buckets: Vec<String>,
    pub items: Vec<TimelineEntry>,
    pub next_offset: Option<usize>,
    pub revision: u64,
    pub digest: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedHistoryStore {
    schema_version: u32,
    revision: u64,
    digest: String,
    entries: Vec<TimelineEntry>,
}

#[derive(Debug)]
pub struct HistoryTimelineView {
    pub policy: HistoryTimelinePolicy,
    pub store_path: Option<PathBuf>,
    allowed_actors: BTreeSet<String>,
    allowed_kinds: BTreeSet<String>,
    disallowed_widgets: BTreeSet<String>,
    entries_by_id: BTreeMap<String, TimelineEntry>,
    sorted_entries: Vec<TimelineEntry>,
    by_day: BTreeMap<String, Vec<usize>>,
    by_actor: BTreeMap<String, Vec<usize>>,
    by_kind: BTreeMap<String, Vec<usize>>,
    day_order: Vec<String>,
    digest: String,
    revision: u64,
}

impl HistoryTimelineView {
    pub fn new(
        store_path: Option<PathBuf>,
        policy: Option<HistoryTimelinePolicy>,
    ) -> StepLogResult<Self> {
        let pol = policy.unwrap_or_else(|| default_history_policy().clone());
        pol.validate()?;
        let allowed_actors = pol.allowed_actor_kinds.iter().cloned().collect();
        let allowed_kinds = pol.allowed_entry_kinds.iter().cloned().collect();
        let disallowed_widgets = pol.disallowed_embedded_widgets.iter().cloned().collect();
        let mut view = Self {
            policy: pol,
            store_path,
            allowed_actors,
            allowed_kinds,
            disallowed_widgets,
            entries_by_id: BTreeMap::new(),
            sorted_entries: Vec::new(),
            by_day: BTreeMap::new(),
            by_actor: BTreeMap::new(),
            by_kind: BTreeMap::new(),
            day_order: Vec::new(),
            digest: sha256_hex("[]"),
            revision: 0,
        };
        if view.store_path.as_ref().map(|p| p.exists()).unwrap_or(false) {
            view.load()?;
        }
        Ok(view)
    }

    pub fn digest(&self) -> &str {
        &self.digest
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    pub fn entry_count(&self) -> usize {
        self.sorted_entries.len()
    }

    pub fn validate_mounted_widgets(&self, widgets: &[String]) -> StepLogResult<serde_json::Value> {
        let forbidden: Vec<String> = widgets
            .iter()
            .filter(|w| self.disallowed_widgets.contains(*w))
            .cloned()
            .collect();
        if !forbidden.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::HistoryWidgetForbidden,
                "widget_forbidden_in_history",
                self.policy.reason("widget_forbidden_in_history"),
            )
            .with_context(json!({
                "tab_id": self.policy.tab_id,
                "forbidden_widgets": forbidden,
            })));
        }
        Ok(json!({ "ok": true, "tab_id": self.policy.tab_id, "widget_count": widgets.len() }))
    }

    pub fn locate_view_binding(
        &self,
        registered_views: &[RegisteredViewBinding],
    ) -> StepLogResult<serde_json::Value> {
        for v in registered_views {
            if v.view_id == self.policy.view_id {
                if v.tab_id != self.policy.tab_id {
                    return Err(StepLogError::new(
                        StepLogErrorCode::HistoryViewBindingWrongTab,
                        "view_binding_wrong_tab",
                        self.policy.reason("view_binding_wrong_tab"),
                    )
                    .with_context(json!({
                        "expected_tab": self.policy.tab_id,
                        "actual_tab": v.tab_id,
                    })));
                }
                self.validate_mounted_widgets(&v.widgets)?;
                return Ok(json!({
                    "found": true,
                    "view_id": self.policy.view_id,
                    "tab_id": self.policy.tab_id,
                    "entry_point": v.entry_point,
                    "widgets": v.widgets,
                }));
            }
        }
        Err(StepLogError::new(
            StepLogErrorCode::HistoryViewBindingMissing,
            "view_binding_missing",
            self.policy.reason("view_binding_missing"),
        )
        .with_context(json!({ "expected_view_id": self.policy.view_id })))
    }

    fn validate_entry(&self, entry: &TimelineEntryInput) -> StepLogResult<TimelineEntry> {
        let entry_id = entry.entry_id.trim();
        if entry_id.is_empty() || self.entries_by_id.contains_key(entry_id) {
            return Err(StepLogError::new(
                StepLogErrorCode::HistoryInvalidEntry,
                "duplicate_entry_id",
                self.policy.reason("duplicate_entry_id"),
            )
            .with_context(json!({ "entry_id": entry_id })));
        }
        if !self.allowed_actors.contains(&entry.actor_kind) {
            return Err(StepLogError::new(
                StepLogErrorCode::HistoryInvalidEntry,
                "unknown_actor_kind",
                self.policy.reason("unknown_actor_kind"),
            )
            .with_context(json!({ "actor_kind": entry.actor_kind })));
        }
        let actor_id = entry.actor_id.trim();
        if self.policy.require_actor_id && actor_id.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::HistoryInvalidEntry,
                "missing_actor_id",
                self.policy.reason("missing_actor_id"),
            ));
        }
        if !self.allowed_kinds.contains(&entry.kind) {
            return Err(StepLogError::new(
                StepLogErrorCode::HistoryInvalidEntry,
                "unknown_entry_kind",
                self.policy.reason("unknown_entry_kind"),
            )
            .with_context(json!({ "kind": entry.kind })));
        }
        let occurred_at = entry.occurred_at.trim();
        let Some(caps) = iso_day_re().captures(occurred_at) else {
            return Err(StepLogError::new(
                StepLogErrorCode::HistoryInvalidEntry,
                "invalid_timestamp",
                self.policy.reason("invalid_timestamp"),
            )
            .with_context(json!({ "occurred_at": occurred_at })));
        };
        let summary = entry.summary.trim();
        if summary.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::HistoryInvalidEntry,
                "empty_summary",
                self.policy.reason("empty_summary"),
            ));
        }
        Ok(TimelineEntry {
            entry_id: entry_id.to_string(),
            occurred_at: occurred_at.to_string(),
            day: caps[1].to_string(),
            actor_id: actor_id.to_string(),
            actor_kind: entry.actor_kind.clone(),
            kind: entry.kind.clone(),
            summary: summary.to_string(),
            ref_id: entry.ref_id.clone(),
        })
    }

    fn rebuild_index(&mut self) {
        let reverse = self.policy.sort_order == "newest_first";
        let mut ordered: Vec<TimelineEntry> = self.entries_by_id.values().cloned().collect();
        ordered.sort_by(|a, b| {
            let cmp = a
                .occurred_at
                .cmp(&b.occurred_at)
                .then_with(|| a.entry_id.cmp(&b.entry_id));
            if reverse {
                cmp.reverse()
            } else {
                cmp
            }
        });

        let mut by_day: BTreeMap<String, Vec<usize>> = BTreeMap::new();
        let mut by_actor: BTreeMap<String, Vec<usize>> = BTreeMap::new();
        let mut by_kind: BTreeMap<String, Vec<usize>> = BTreeMap::new();
        let mut day_order: Vec<String> = Vec::new();
        let mut seen_days: BTreeSet<String> = BTreeSet::new();

        for (idx, item) in ordered.iter().enumerate() {
            if seen_days.insert(item.day.clone()) {
                day_order.push(item.day.clone());
            }
            by_day.entry(item.day.clone()).or_default().push(idx);
            by_actor.entry(item.actor_id.clone()).or_default().push(idx);
            by_kind.entry(item.kind.clone()).or_default().push(idx);
        }
        self.digest = sha256_hex(&canonical_json_ascii(&json!(ordered)));
        self.sorted_entries = ordered;
        self.by_day = by_day;
        self.by_actor = by_actor;
        self.by_kind = by_kind;
        self.day_order = day_order;
    }

    pub fn record_entry(
        &mut self,
        entry: &TimelineEntryInput,
        persist: bool,
    ) -> StepLogResult<TimelineEntry> {
        let norm = self.validate_entry(entry)?;
        self.entries_by_id.insert(norm.entry_id.clone(), norm.clone());
        self.revision += 1;
        self.rebuild_index();
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(norm)
    }

    pub fn bulk_record(
        &mut self,
        entries: &[TimelineEntryInput],
        persist: bool,
    ) -> StepLogResult<usize> {
        let mut validated = Vec::with_capacity(entries.len());
        let mut seen_batch = BTreeSet::new();
        for entry in entries {
            let norm = self.validate_entry(entry)?;
            if !seen_batch.insert(norm.entry_id.clone()) {
                return Err(StepLogError::new(
                    StepLogErrorCode::HistoryInvalidEntry,
                    "duplicate_entry_id",
                    self.policy.reason("duplicate_entry_id"),
                )
                .with_context(json!({ "entry_id": norm.entry_id })));
            }
            validated.push(norm);
        }
        let n = validated.len();
        for norm in validated {
            self.entries_by_id.insert(norm.entry_id.clone(), norm);
        }
        self.revision += 1;
        self.rebuild_index();
        if persist && self.store_path.is_some() {
            self.save()?;
        }
        Ok(n)
    }

    /// Return pre-indexed timeline slice in O(1)/O(k) without sorting on read.
    pub fn render_timeline(
        &self,
        day: Option<&str>,
        actor_id: Option<&str>,
        kind: Option<&str>,
        offset: usize,
        limit: Option<usize>,
    ) -> StepLogResult<RenderedTimelinePage> {
        let page_size = limit.unwrap_or(self.policy.default_page_size);
        if page_size == 0 || page_size > self.policy.max_page_size {
            return Err(StepLogError::new(
                StepLogErrorCode::HistoryInvalidPageSize,
                "invalid_page_size",
                self.policy.reason("invalid_page_size"),
            )
            .with_context(json!({
                "offset": offset,
                "limit": page_size,
                "max_page_size": self.policy.max_page_size,
            })));
        }

        let mut lists: Vec<&[usize]> = Vec::new();
        if let Some(d) = day {
            lists.push(self.by_day.get(d).map(|v| v.as_slice()).unwrap_or(&[]));
        }
        if let Some(a) = actor_id {
            lists.push(self.by_actor.get(a).map(|v| v.as_slice()).unwrap_or(&[]));
        }
        if let Some(k) = kind {
            lists.push(self.by_kind.get(k).map(|v| v.as_slice()).unwrap_or(&[]));
        }

        let pool_indices: Vec<usize> = if lists.is_empty() {
            (0..self.sorted_entries.len()).collect()
        } else if lists.len() == 1 {
            lists[0].to_vec()
        } else {
            lists.sort_by_key(|l| l.len());
            lists[0]
                .iter()
                .copied()
                .filter(|&i| {
                    let item = &self.sorted_entries[i];
                    day.map(|d| item.day == d).unwrap_or(true)
                        && actor_id.map(|a| item.actor_id == a).unwrap_or(true)
                        && kind.map(|k| item.kind == k).unwrap_or(true)
                })
                .collect()
        };

        let total = pool_indices.len();
        let start = offset.min(total);
        let end = start.saturating_add(page_size).min(total);
        let slice = &pool_indices[start..end];
        let items: Vec<TimelineEntry> = slice
            .iter()
            .map(|&i| self.sorted_entries[i].clone())
            .collect();
        let next_pos = start.saturating_add(items.len());
        let next_offset = if next_pos < total {
            Some(next_pos)
        } else {
            None
        };
        Ok(RenderedTimelinePage {
            view_id: self.policy.view_id.clone(),
            tab_id: self.policy.tab_id.clone(),
            total,
            day_buckets: self.day_order.clone(),
            items,
            next_offset,
            revision: self.revision,
            digest: self.digest.clone(),
        })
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
        let payload = PersistedHistoryStore {
            schema_version: 1,
            revision: self.revision,
            digest: self.digest.clone(),
            entries: self.sorted_entries.clone(),
        };
        let mut raw = serde_json::to_string_pretty(&payload).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "serialize_failed", e.to_string())
        })?;
        raw.push('\n');
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = path.with_extension(format!("hist.{}.{}.tmp", std::process::id(), seq));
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
        let data: PersistedHistoryStore = serde_json::from_str(&raw).map_err(|e| {
            StepLogError::new(StepLogErrorCode::SerializationError, "parse_failed", e.to_string())
        })?;
        let persisted_digest = data.digest.trim().to_string();
        if persisted_digest.is_empty() {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "persisted_digest_missing",
                "Persisted history timeline store is missing its integrity digest",
            ));
        }
        self.entries_by_id.clear();
        self.revision = data.revision;
        for entry in data.entries {
            let input = TimelineEntryInput {
                entry_id: entry.entry_id,
                occurred_at: entry.occurred_at,
                actor_id: entry.actor_id,
                actor_kind: entry.actor_kind,
                kind: entry.kind,
                summary: entry.summary,
                ref_id: entry.ref_id,
            };
            let norm = self.validate_entry(&input)?;
            self.entries_by_id.insert(norm.entry_id.clone(), norm);
        }
        self.rebuild_index();
        if persisted_digest != self.digest {
            return Err(StepLogError::new(
                StepLogErrorCode::ConfigInvalid,
                "persisted_digest_mismatch",
                "Persisted history timeline digest does not match recomputed state",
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
pub struct HistoryTimelineOpRequest {
    pub op: String, // "locate_binding" | "validate_widgets" | "record" | "bulk_record" | "render"
    #[serde(default)]
    pub store_path: Option<String>,
    #[serde(default)]
    pub registered_views: Vec<RegisteredViewBinding>,
    #[serde(default)]
    pub widgets: Vec<String>,
    #[serde(default)]
    pub entry: Option<TimelineEntryInput>,
    #[serde(default)]
    pub entries: Vec<TimelineEntryInput>,
    #[serde(default)]
    pub day: Option<String>,
    #[serde(default)]
    pub actor_id: Option<String>,
    #[serde(default)]
    pub kind: Option<String>,
    #[serde(default)]
    pub offset: usize,
    #[serde(default)]
    pub limit: Option<usize>,
    #[serde(default = "default_true")]
    pub persist: bool,
    #[serde(default)]
    pub policy: Option<HistoryTimelinePolicy>,
}

pub fn handle_history_timeline_op(req: &HistoryTimelineOpRequest) -> serde_json::Value {
    let mut view = match HistoryTimelineView::new(
        req.store_path.as_ref().map(PathBuf::from),
        req.policy.clone(),
    ) {
        Ok(v) => v,
        Err(e) => return json!({ "ok": false, "error": e }),
    };
    match req.op.as_str() {
        "locate_binding" => match view.locate_view_binding(&req.registered_views) {
            Ok(b) => json!({ "ok": true, "binding": b }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "validate_widgets" => match view.validate_mounted_widgets(&req.widgets) {
            Ok(v) => json!({ "ok": true, "result": v }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "record" => match &req.entry {
            Some(ent) => match view.record_entry(ent, req.persist) {
                Ok(saved) => json!({ "ok": true, "entry": saved, "digest": view.digest() }),
                Err(e) => json!({ "ok": false, "error": e }),
            },
            None => json!({
                "ok": false,
                "error": StepLogError::new(StepLogErrorCode::InvalidInput, "missing_entry", "record requires entry")
            }),
        },
        "bulk_record" => match view.bulk_record(&req.entries, req.persist) {
            Ok(count) => json!({ "ok": true, "recorded": count, "digest": view.digest() }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        "render" => match view.render_timeline(
            req.day.as_deref(),
            req.actor_id.as_deref(),
            req.kind.as_deref(),
            req.offset,
            req.limit,
        ) {
            Ok(page) => json!({ "ok": true, "page": page }),
            Err(e) => json!({ "ok": false, "error": e }),
        },
        other => json!({
            "ok": false,
            "error": StepLogError::new(StepLogErrorCode::InvalidInput, "unknown_op", format!("unsupported history_timeline op: {other}"))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locates_binding_blocks_progress_widget_and_serves_preindexed_timeline() {
        let dir = tempfile::tempdir().unwrap();
        let store = dir.path().join("history.json");
        let mut h = HistoryTimelineView::new(Some(store.clone()), None).unwrap();

        // Rejects progress_checklist widget inside History
        assert_eq!(
            h.validate_mounted_widgets(&["progress_checklist".into()]).unwrap_err().code,
            StepLogErrorCode::HistoryWidgetForbidden
        );

        h.bulk_record(
            &[
                TimelineEntryInput {
                    entry_id: "e1".into(),
                    occurred_at: "2026-12-19T10:00:00Z".into(),
                    actor_id: "person:brian".into(),
                    actor_kind: "human".into(),
                    kind: "decision".into(),
                    summary: "Approved build".into(),
                    ref_id: "r1".into(),
                },
                TimelineEntryInput {
                    entry_id: "e2".into(),
                    occurred_at: "2026-12-20T09:00:00Z".into(),
                    actor_id: "agent:neon".into(),
                    actor_kind: "agent".into(),
                    kind: "action".into(),
                    summary: "Ran cargo test".into(),
                    ref_id: "r2".into(),
                },
            ],
            true,
        )
        .unwrap();

        let page = h.render_timeline(None, None, None, 0, Some(1)).unwrap();
        assert_eq!(page.total, 2);
        assert_eq!(page.items[0].entry_id, "e2"); // newest_first
        assert_eq!(page.next_offset, Some(1));
        assert_eq!(page.day_buckets, vec!["2026-12-20", "2026-12-19"]);

        let filtered = h
            .render_timeline(Some("2026-12-19"), Some("person:brian"), Some("decision"), 0, Some(10))
            .unwrap();
        assert_eq!(filtered.total, 1);
        assert_eq!(filtered.items[0].entry_id, "e1");

        let reloaded = HistoryTimelineView::new(Some(store.clone()), None).unwrap();
        assert_eq!(reloaded.digest(), h.digest());

        // Overflow-safe offset = usize::MAX returns empty slice cleanly
        let oob = reloaded
            .render_timeline(None, None, None, usize::MAX, Some(10))
            .unwrap();
        assert!(oob.items.is_empty());
        assert_eq!(oob.next_offset, None);

        // Tampered persisted digest fails closed on load()
        let mut raw_val: serde_json::Value =
            serde_json::from_str(&fs::read_to_string(&store).unwrap()).unwrap();
        raw_val["digest"] = json!("00000000000000000000000000000000");
        fs::write(&store, serde_json::to_string_pretty(&raw_val).unwrap()).unwrap();
        assert_eq!(
            HistoryTimelineView::new(Some(store.clone()), None).unwrap_err().reason_code,
            "persisted_digest_mismatch"
        );

        // Empty persisted digest fails closed on load()
        raw_val["digest"] = json!("");
        fs::write(&store, serde_json::to_string_pretty(&raw_val).unwrap()).unwrap();
        assert_eq!(
            HistoryTimelineView::new(Some(store), None).unwrap_err().reason_code,
            "persisted_digest_missing"
        );
    }
}
