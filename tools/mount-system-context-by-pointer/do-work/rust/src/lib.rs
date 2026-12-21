//! `mount-system-context-by-pointer` — Pure-Rust Pointer-First System-Context Mount Tool (`Apache-2.0`).
//!
//! Replaces orphaned Python `stack_instructions.py`, repeated disk reads per turn, UTF-8
//! byte-slice panics, and closed harness enums with one open-DATA pure-Rust crate:
//! - Declarative `read-data/context-sources.json` (`trillion.context-sources.v1`) using portable
//!   root tokens (`{home}`, `{workspace}`, `{xdg_config}`, `{app_support}`, `{data_dir}`).
//! - Decide-Once `(dev, ino, size, mtime_sec, mtime_nsec, ctime_sec, ctime_nsec)` + BLAKE3 cache
//!   serving `Arc<CompiledPrefix>` with **0 hot-path disk reads**.
//! - Hostile safety guards: non-blocking `O_NONBLOCK` + `fstat` regular-file check, hard
//!   `max_source_bytes` cap, binary NUL rejection, symlink & `@include` cycle detection,
//!   `deny_globs`, secret redaction, and `quote-untrusted-words` + `ToolPolicyGate` tainting.
//! - L101 deterministic body-free `ContextLineageReceipt`.
//! - Incremental BM25 search (`context__search`), bounded `context__read_span`, and
//!   `context__list_mounts`.
//! - Opt-in transactional harness unification (`unify_plan`, `unify_apply`, `unify_rollback`)
//!   with `fsync`ed `BackupReceipt` and all-or-nothing rollback on partial failure.

pub mod cache;
pub mod codecs;
pub mod discovery;
pub mod index;
pub mod paths;
pub mod trust;
pub mod unify;
pub mod watcher;

pub use cache::{
    BudgetSummary, CacheMetricsSnapshot, CompiledPrefix, ContextCache, ContextLineageReceipt,
    LineageEntry,
};
pub use codecs::{
    apply_include_directive, apply_markdown_fence, patch_json_path, upsert_toml_table,
    MarkdownFenceSpec, ProjectionCodecsCatalog, DEFAULT_PROJECTION_CODECS_JSON,
};
pub use discovery::{
    discover_sources, extract_include_directives, first_description_line, parse_frontmatter,
    parse_path_list, ContextSourceSpec, ContextSourcesCatalog, DiscoveredCandidate,
    DiscoveryBudgets, DiscoveryReport, EnvOverrides, LegacyCompatConfig, UserMountSpec,
    DEFAULT_CONTEXT_SOURCES_JSON,
};
pub use index::{
    extract_headings, ContextIndex, ContextSearchHit, ContextSpanResult, HeadingOffset,
    IndexedDocument, IndexedDocumentInput, MountSummary,
};
pub use paths::{
    blake3_multihash, floor_utf8_boundary, glob_match, normalize_lexical,
    open_regular_file_nonblocking, read_regular_file_bounded, resolve_symlink_checked,
    stat_regular_file, truncate_utf8_bytes, truncate_utf8_chars, DenyGlobMatcher, RootTokens,
    SafeFileRead, SafeReadError, StatTuple,
};
pub use trust::{
    evaluate_tainted_tool_policy, frame_untrusted_context, is_owner_trusted,
    quote_untrusted_words, redact_secrets, taint_source_for_mount, RedactionOutcome,
    TaintPolicyVerdict, REDACT_MARK, TRUST_OWNER, TRUST_WORKSPACE_UNTRUSTED,
};
pub use unify::{
    load_backup_receipt, unify_apply, unify_plan, unify_rollback, BackupReceipt,
    BackupTargetRecord, TargetClassification, UnifyApplyOutcome, UnifyError, UnifyPlan,
    UnifyRollbackOutcome, UnifyStrategy, UnifyTargetPlan, UnifyTargetSpec,
};
pub use watcher::{ParentDirWatcher, DEFAULT_RENAME_SETTLE_MS};

use std::path::Path;
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

/// Default cooldown between OS watcher-triggered refreshes so bursts of filesystem writes
/// coalesce cleanly instead of thrashing Zone 0 / KV cache.
pub const DEFAULT_WATCHER_REFRESH_DEBOUNCE: Duration = Duration::from_secs(1);

/// High-level runtime facade combining Decide-Once `ContextCache`, `ParentDirWatcher`,
/// on-demand retrieval (`context__search` / `context__read_span` / `context__list_mounts`),
/// and opt-in transactional unification.
pub struct ContextMountManager {
    cache: ContextCache,
    codecs: ProjectionCodecsCatalog,
    watcher: RwLock<Option<ParentDirWatcher>>,
    watcher_refresh_debounce: RwLock<Duration>,
    last_watcher_refresh: Mutex<Option<Instant>>,
}

impl ContextMountManager {
    /// Construct a manager from open-DATA catalog, portable `RootTokens`, optional user mounts,
    /// and isolated/process env overrides.
    pub fn new(
        catalog: ContextSourcesCatalog,
        tokens: RootTokens,
        user_mounts: Vec<UserMountSpec>,
        env: EnvOverrides,
    ) -> Self {
        let cache = ContextCache::new(catalog, tokens, user_mounts, env);
        let codecs = ProjectionCodecsCatalog::from_embedded_default();
        Self {
            cache,
            codecs,
            watcher: RwLock::new(None),
            watcher_refresh_debounce: RwLock::new(DEFAULT_WATCHER_REFRESH_DEBOUNCE),
            last_watcher_refresh: Mutex::new(None),
        }
    }

    /// Override the debounce window for OS watcher-triggered refreshes (explicit `refresh()`
    /// always bypasses this cooldown).
    pub fn set_watcher_refresh_debounce(&self, debounce: Duration) {
        if let Ok(mut g) = self.watcher_refresh_debounce.write() {
            *g = debounce;
        }
    }

    /// Start native OS parent-directory watching (`kqueue` on macOS/BSD) with 25 ms rename settle.
    pub fn start_watcher(&self) {
        let dirs = self.cache.watched_parent_dirs();
        let watcher = ParentDirWatcher::start(dirs, DEFAULT_RENAME_SETTLE_MS);
        let mut g = self.watcher.write().expect("watcher lock");
        *g = Some(watcher);
    }

    /// Hot-path read for prompt assembly:
    /// - If no OS watcher event fired, performs **0 syscalls and 0 disk reads**, returning the
    ///   frozen `Arc<CompiledPrefix>` immediately.
    /// - If the watcher flagged a parent-dir mutation:
    ///   1. Honors `watcher_refresh_debounce` (leaving dirty pending until cooldown expires).
    ///   2. Filters via `ContextCache::has_change_in_dirs` so unrelated writes in `{data_dir}`
    ///      (e.g., `wal-checkpoint.json`, `coordinator-turns.jsonl`, SQLite WAL) NEVER trigger
    ///      a full discovery scan or Zone-0 recompile!
    ///   3. Only when a tracked source actually changed does it run Decide-Once `refresh()`.
    pub fn compiled_prefix(&self) -> Arc<CompiledPrefix> {
        let is_dirty = self
            .watcher
            .read()
            .expect("watcher lock")
            .as_ref()
            .map(|w| w.is_dirty())
            .unwrap_or(false);
        if !is_dirty {
            return self.cache.compiled_prefix();
        }
        let debounce = self
            .watcher_refresh_debounce
            .read()
            .map(|d| *d)
            .unwrap_or(DEFAULT_WATCHER_REFRESH_DEBOUNCE);
        if let Ok(last) = self.last_watcher_refresh.lock() {
            if let Some(prev) = *last {
                if prev.elapsed() < debounce {
                    return self.cache.compiled_prefix();
                }
            }
        }
        let dirty_dirs = self
            .watcher
            .read()
            .expect("watcher lock")
            .as_ref()
            .and_then(|w| w.take_dirty_dirs());
        let Some(dirs) = dirty_dirs else {
            return self.cache.compiled_prefix();
        };
        if !self.cache.has_change_in_dirs(&dirs) {
            if let Ok(mut last) = self.last_watcher_refresh.lock() {
                *last = Some(Instant::now());
            }
            return self.cache.compiled_prefix();
        }
        if let Ok(mut last) = self.last_watcher_refresh.lock() {
            *last = Some(Instant::now());
        }
        self.cache.refresh()
    }

    /// Explicitly trigger Decide-Once stat-tuple + BLAKE3 refresh (e.g., on user click or test).
    pub fn refresh(&self) -> Arc<CompiledPrefix> {
        self.cache.refresh()
    }

    /// Add an arbitrary user pointer mount (e.g., `how-our-stack-works`) and update compiled prefix.
    pub fn mount_pointer(&self, mount: UserMountSpec) -> Arc<CompiledPrefix> {
        self.cache.add_user_mount(mount)
    }

    /// Remove a user pointer mount by id.
    pub fn unmount_pointer(&self, mount_id: &str) -> Arc<CompiledPrefix> {
        self.cache.remove_user_mount(mount_id)
    }

    /// On-demand BM25 search across mounted redacted context (`context__search`).
    pub fn search(&self, query: &str, limit: usize) -> Vec<ContextSearchHit> {
        self.cache.index().search(query, limit)
    }

    /// On-demand bounded redacted line-span read (`context__read_span`).
    pub fn read_span(
        &self,
        mount_id_or_path: &str,
        start_line: usize,
        max_lines: usize,
        max_bytes: usize,
    ) -> ContextSpanResult {
        self.cache
            .index()
            .read_span(mount_id_or_path, start_line, max_lines, max_bytes)
    }

    /// Backwards-compatible skill reader (`read_skill`).
    pub fn read_skill(&self, name: &str, max_bytes: usize) -> ContextSpanResult {
        self.cache.index().read_skill(name, max_bytes)
    }

    /// List active mounts (`context__list_mounts`).
    pub fn list_mounts(&self) -> Vec<MountSummary> {
        self.cache.index().list_mounts()
    }

    /// Current Decide-Once cache syscall/rehash/compile metrics.
    pub fn metrics(&self) -> CacheMetricsSnapshot {
        self.cache.metrics()
    }

    /// Plan an opt-in transactional unification across multiple harness files.
    pub fn unify_plan(
        &self,
        canonical_source: &Path,
        targets: &[UnifyTargetSpec],
    ) -> Result<UnifyPlan, UnifyError> {
        unify_plan(canonical_source, targets, &self.codecs.markdown_fence_spec())
    }

    /// Execute a verified unification plan with `fsync`ed backup receipt and atomic rollback.
    pub fn unify_apply(
        &self,
        plan: &UnifyPlan,
        expected_plan_multihash: &str,
        backup_root: &Path,
    ) -> Result<UnifyApplyOutcome, UnifyError> {
        unify_apply(plan, expected_plan_multihash, backup_root)
    }

    /// Roll back an applied unification transaction (refusing to overwrite later manual edits unless `force`).
    pub fn unify_rollback(
        &self,
        receipt: &BackupReceipt,
        force: bool,
    ) -> Result<UnifyRollbackOutcome, UnifyError> {
        unify_rollback(receipt, force)
    }
}
