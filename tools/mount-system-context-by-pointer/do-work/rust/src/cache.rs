//! Decide-Once System-Context Cache (`(dev, ino, size, mtime_sec, mtime_nsec, ctime_sec, ctime_nsec)`
//! inequality + `blake3:<64-hex>` Multihash), `@include` cycle detection, L101 deterministic
//! `ContextLineageReceipt`, and zero-disk-read hot-path `Arc<CompiledPrefix>` compilation.

use crate::discovery::{
    discover_sources, extract_include_directives, first_description_line, parse_frontmatter,
    ContextSourcesCatalog, DiscoveredCandidate, EnvOverrides, UserMountSpec,
};
use crate::index::{extract_headings, ContextIndex, HeadingOffset, IndexedDocumentInput};
use crate::paths::{
    blake3_multihash, read_regular_file_bounded, resolve_symlink_checked, stat_regular_file,
    truncate_utf8_bytes, DenyGlobMatcher, RootTokens, SafeReadError, StatTuple,
};
use crate::trust::{
    frame_untrusted_context, is_owner_trusted, redact_secrets, taint_source_for_mount,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, RwLock};
use std::time::Instant;

/// L101 deterministic lineage row for a single discovered or included context file.
/// Strictly body-free so receipts stay small and never leak raw file bytes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LineageEntry {
    pub mount_id: String,
    pub source_id: String,
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub canonical_path: Option<String>,
    pub kind: String,
    pub trust_tier: String,
    pub disposition: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub multihash: Option<String>,
    pub raw_bytes: u64,
    pub mounted_bytes: usize,
    pub redaction_count: usize,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub headings: Vec<HeadingOffset>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// Byte and count accounting for the compiled Tier-0 prefix.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BudgetSummary {
    pub tier0_inline_used_bytes: usize,
    pub tier0_inline_budget_bytes: usize,
    pub tier0_index_used_bytes: usize,
    pub tier0_index_budget_bytes: usize,
    pub total_sources_seen: usize,
    pub total_mounted: usize,
    pub total_excluded: usize,
}

/// L101 Deterministic `ContextLineageReceipt` emitted on every compile.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextLineageReceipt {
    pub schema: String,
    pub generation: u64,
    pub prefix_multihash: String,
    pub entries: Vec<LineageEntry>,
    pub budget_summary: BudgetSummary,
    pub taint_sources: Vec<String>,
}

/// Frozen, byte-identical Zone-0 prompt prefix served from memory in `<1 µs`
/// with ZERO disk reads on hot turns.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CompiledPrefix {
    pub generation: u64,
    pub prefix_multihash: String,
    pub inline_standing_rules: String,
    pub pointer_index_text: String,
    pub compiled_system_block: String,
    pub taint_sources: Vec<String>,
    pub lineage: ContextLineageReceipt,
    pub compiled_elapsed_us: u64,
}

/// Instrumentation counters proving Decide-Once / Gate G4 zero hot-path disk reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CacheMetricsSnapshot {
    pub disk_open_count: u64,
    pub disk_read_count: u64,
    pub stat_check_count: u64,
    pub rehash_count: u64,
    pub prefix_compile_count: u64,
    pub hot_prefix_reads: u64,
    pub current_generation: u64,
}

#[derive(Debug, Clone)]
struct CachedFileEntry {
    stat: StatTuple,
    multihash: String,
    raw_bytes: u64,
    redacted_text: String,
    redaction_count: usize,
    title: String,
    description: String,
    headings: Vec<HeadingOffset>,
    include_targets: Vec<PathBuf>,
}

/// Thread-safe Decide-Once cache holding `Arc<CompiledPrefix>` and `Arc<ContextIndex>`.
pub struct ContextCache {
    catalog: ContextSourcesCatalog,
    tokens: RootTokens,
    user_mounts: RwLock<Vec<UserMountSpec>>,
    env: EnvOverrides,
    file_entries: RwLock<HashMap<PathBuf, CachedFileEntry>>,
    compiled: RwLock<Arc<CompiledPrefix>>,
    index: RwLock<Arc<ContextIndex>>,
    last_parent_dirs: RwLock<Vec<PathBuf>>,
    last_direct_files: RwLock<HashMap<PathBuf, Option<StatTuple>>>,
    last_dynamic_dirs: RwLock<HashSet<PathBuf>>,
    last_resolved_count: AtomicUsize,
    last_semantic_fingerprint: RwLock<String>,
    generation: AtomicU64,
    disk_open_count: AtomicU64,
    disk_read_count: AtomicU64,
    stat_check_count: AtomicU64,
    rehash_count: AtomicU64,
    prefix_compile_count: AtomicU64,
    hot_prefix_reads: AtomicU64,
}

impl ContextCache {
    pub fn new(
        catalog: ContextSourcesCatalog,
        tokens: RootTokens,
        user_mounts: Vec<UserMountSpec>,
        env: EnvOverrides,
    ) -> Self {
        let empty_prefix = Arc::new(CompiledPrefix {
            generation: 0,
            prefix_multihash: blake3_multihash(b""),
            inline_standing_rules: String::new(),
            pointer_index_text: String::new(),
            compiled_system_block: String::new(),
            taint_sources: Vec::new(),
            lineage: ContextLineageReceipt {
                schema: "trillion.context-lineage-receipt.v1".to_string(),
                generation: 0,
                prefix_multihash: blake3_multihash(b""),
                entries: Vec::new(),
                budget_summary: BudgetSummary {
                    tier0_inline_used_bytes: 0,
                    tier0_inline_budget_bytes: catalog.budgets.tier0_inline_budget_bytes,
                    tier0_index_used_bytes: 0,
                    tier0_index_budget_bytes: catalog.budgets.tier0_index_budget_bytes,
                    total_sources_seen: 0,
                    total_mounted: 0,
                    total_excluded: 0,
                },
                taint_sources: Vec::new(),
            },
            compiled_elapsed_us: 0,
        });

        let cache = Self {
            catalog,
            tokens,
            user_mounts: RwLock::new(user_mounts),
            env,
            file_entries: RwLock::new(HashMap::new()),
            compiled: RwLock::new(empty_prefix),
            index: RwLock::new(Arc::new(ContextIndex::new())),
            last_parent_dirs: RwLock::new(Vec::new()),
            last_direct_files: RwLock::new(HashMap::new()),
            last_dynamic_dirs: RwLock::new(HashSet::new()),
            last_resolved_count: AtomicUsize::new(0),
            last_semantic_fingerprint: RwLock::new(String::new()),
            generation: AtomicU64::new(0),
            disk_open_count: AtomicU64::new(0),
            disk_read_count: AtomicU64::new(0),
            stat_check_count: AtomicU64::new(0),
            rehash_count: AtomicU64::new(0),
            prefix_compile_count: AtomicU64::new(0),
            hot_prefix_reads: AtomicU64::new(0),
        };

        let _ = cache.refresh();
        cache
    }

    /// Hot-path prompt-assembly read: returns the cached `Arc<CompiledPrefix>` directly
    /// from memory with **ZERO disk opens, ZERO disk reads, and ZERO `stat` syscalls**.
    pub fn compiled_prefix(&self) -> Arc<CompiledPrefix> {
        self.hot_prefix_reads.fetch_add(1, Ordering::Relaxed);
        Arc::clone(&self.compiled.read().expect("compiled lock"))
    }

    /// Hot-path on-demand retrieval index (zero disk reads).
    pub fn index(&self) -> Arc<ContextIndex> {
        Arc::clone(&self.index.read().expect("index lock"))
    }

    /// Snapshot of exact syscall / rehash / compile counters (used to verify Gate G4).
    pub fn metrics(&self) -> CacheMetricsSnapshot {
        CacheMetricsSnapshot {
            disk_open_count: self.disk_open_count.load(Ordering::Acquire),
            disk_read_count: self.disk_read_count.load(Ordering::Acquire),
            stat_check_count: self.stat_check_count.load(Ordering::Acquire),
            rehash_count: self.rehash_count.load(Ordering::Acquire),
            prefix_compile_count: self.prefix_compile_count.load(Ordering::Acquire),
            hot_prefix_reads: self.hot_prefix_reads.load(Ordering::Acquire),
            current_generation: self.generation.load(Ordering::Acquire),
        }
    }

    /// Parent directories discovered on the latest scan (for `ParentDirWatcher`).
    pub fn watched_parent_dirs(&self) -> Vec<PathBuf> {
        self.last_parent_dirs
            .read()
            .expect("parent_dirs lock")
            .clone()
    }

    /// Cheap Decide-Once filter for OS parent-directory events:
    /// - If a dirty directory is a dynamic glob/skill directory, returns `true` (needs full refresh).
    /// - Otherwise checks `StatTuple` ONLY for tracked direct context files living in those dirty
    ///   directories (ignoring noisy sibling files like `wal-checkpoint.json`, `coordinator-turns.jsonl`,
    ///   and SQLite WAL files in `{data_dir}`!).
    pub fn has_change_in_dirs(&self, dirty_dirs: &[PathBuf]) -> bool {
        if dirty_dirs.is_empty() {
            return true;
        }
        let dirty_set: HashSet<&Path> = dirty_dirs.iter().map(PathBuf::as_path).collect();
        if let Ok(dyn_dirs) = self.last_dynamic_dirs.read() {
            for dd in &dirty_set {
                if dyn_dirs.contains(*dd) {
                    return true;
                }
            }
        }
        let tracked: Vec<(PathBuf, Option<StatTuple>)> = self
            .last_direct_files
            .read()
            .map(|m| {
                m.iter()
                    .filter(|(p, _)| p.parent().map(|par| dirty_set.contains(par)).unwrap_or(false))
                    .map(|(p, st)| (p.clone(), *st))
                    .collect()
            })
            .unwrap_or_default();
        if tracked.is_empty() {
            return false;
        }
        for (path, prev_stat) in tracked {
            self.stat_check_count.fetch_add(1, Ordering::AcqRel);
            let cur_stat = stat_regular_file(&path).ok();
            if cur_stat != prev_stat {
                return true;
            }
        }
        false
    }

    /// Add an arbitrary user pointer mount (e.g., `how-our-stack-works.md`) and re-compile.
    pub fn add_user_mount(&self, mount: UserMountSpec) -> Arc<CompiledPrefix> {
        {
            let mut g = self.user_mounts.write().expect("user_mounts lock");
            g.retain(|m| m.id != mount.id);
            g.push(mount);
        }
        self.refresh()
    }

    /// Remove a user mount by id and re-compile.
    pub fn remove_user_mount(&self, mount_id: &str) -> Arc<CompiledPrefix> {
        {
            let mut g = self.user_mounts.write().expect("user_mounts lock");
            g.retain(|m| m.id != mount_id);
        }
        self.refresh()
    }

    /// Decide-Once refresh:
    /// 1. Re-discovers configured sources within `max_discovery_ms`.
    /// 2. Checks `StatTuple` strict inequality (`!=`) for every file. Unchanged stat tuple =>
    ///    **0 `open()`, 0 `read()`, 0 hashes**.
    /// 3. Changed stat tuple => non-blocking `open` + `fstat` regular check + bounded BLAKE3 read.
    ///    If `multihash` equals the previous hash, updates `StatTuple` ONLY (0 Tier-0 rebuilds!).
    /// 4. Resolves `@include` DAG with cycle detection (`excluded_cycle`).
    /// 5. Rebuilds `CompiledPrefix` + `ContextIndex` + `ContextLineageReceipt` ONLY when
    ///    the semantic fingerprint changes, bumping `generation + 1` monotonically.
    pub fn refresh(&self) -> Arc<CompiledPrefix> {
        let started = Instant::now();
        let mounts_snapshot = self.user_mounts.read().expect("user_mounts lock").clone();
        let discovery = discover_sources(&self.catalog, &self.tokens, &mounts_snapshot, &self.env);

        {
            let mut pdirs = self.last_parent_dirs.write().expect("parent_dirs lock");
            *pdirs = discovery.parent_dirs.clone();
        }

        let deny = DenyGlobMatcher::new(self.catalog.deny_globs.clone());
        let mut resolved_docs: Vec<(DiscoveredCandidate, Option<CachedFileEntry>, Option<SafeReadError>)> =
            Vec::new();
        let mut include_seen: HashSet<PathBuf> = HashSet::new();

        for cand in discovery.candidates {
            if let Some(ref canon) = cand.canonical_path {
                include_seen.insert(canon.clone());
            }
            if let Some(err) = cand.pre_error.clone() {
                resolved_docs.push((cand, None, Some(err)));
                continue;
            }
            let target_path = cand
                .canonical_path
                .clone()
                .unwrap_or_else(|| cand.path.clone());
            match self.load_or_reuse_file(&target_path, &cand.fallback_title) {
                Ok(entry) => {
                    let includes = entry.include_targets.clone();
                    let parent_trust = cand.trust_tier.clone();
                    let parent_priority = cand.priority;
                    let parent_id = cand.mount_id.clone();
                    resolved_docs.push((cand, Some(entry), None));

                    // Recursively resolve `@include` directives with explicit stack cycle check!
                    if !includes.is_empty() {
                        let mut stack: Vec<PathBuf> = vec![target_path.clone()];
                        self.resolve_includes_recursive(
                            &parent_id,
                            &parent_trust,
                            parent_priority,
                            &includes,
                            1,
                            &deny,
                            &mut stack,
                            &mut include_seen,
                            &mut resolved_docs,
                        );
                    }
                }
                Err(err) => {
                    resolved_docs.push((cand, None, Some(err)));
                }
            }
        }

        // Decide-Once guard against wall-clock budget jitter: if `max_discovery_ms` truncated this
        // refresh and produced fewer resolved documents than the previous complete compile, keep the
        // existing compiled prefix instead of thrashing Zone 0 / KV cache!
        let cur_gen = self.generation.load(Ordering::Acquire);
        let prev_count = self.last_resolved_count.load(Ordering::Acquire);
        if discovery.truncated_by_budget && cur_gen > 0 && resolved_docs.len() < prev_count {
            return Arc::clone(&self.compiled.read().expect("compiled lock"));
        }

        // Update targeted stat tracking for ParentDirWatcher filtering so unrelated writes in
        // `{data_dir}` (WAL, SQLite, checkpoints) never trigger a full 736-file discovery scan.
        let mut next_direct: HashMap<PathBuf, Option<StatTuple>> = HashMap::new();
        let mut next_dynamic: HashSet<PathBuf> = HashSet::new();
        for (cand, entry_opt, _) in &resolved_docs {
            let target = cand
                .canonical_path
                .as_ref()
                .unwrap_or(&cand.path);
            if cand.kind == "skill" || cand.kind == "rules_glob" {
                if let Some(p) = target.parent() {
                    next_dynamic.insert(p.to_path_buf());
                }
            } else {
                let st = entry_opt.as_ref().map(|e| e.stat);
                next_direct.insert(target.to_path_buf(), st);
                if target != &cand.path {
                    next_direct.insert(cand.path.clone(), st);
                }
            }
        }
        // Also track absent single-file default sources so creating one later is detected,
        // and track resolved `skill_root` directories themselves so dropping a brand-new
        // skill folder triggers refresh cleanly.
        for spec in &self.catalog.sources {
            if spec.kind == "skill_root" {
                if let Some(expanded) = self.tokens.expand(&spec.path_template) {
                    if let Ok(canon) = resolve_symlink_checked(&expanded, 32) {
                        if canon.is_dir() {
                            next_dynamic.insert(canon.clone());
                            if canon != expanded {
                                next_dynamic.insert(expanded);
                            }
                        }
                    } else if expanded.is_dir() {
                        next_dynamic.insert(expanded);
                    }
                }
            } else if spec.kind != "rules_glob" {
                if let Some(expanded) = self.tokens.expand(&spec.path_template) {
                    next_direct.entry(expanded).or_insert(None);
                }
            }
        }
        if let Ok(mut g) = self.last_direct_files.write() {
            *g = next_direct;
        }
        if let Ok(mut g) = self.last_dynamic_dirs.write() {
            *g = next_dynamic;
        }
        if !discovery.truncated_by_budget {
            self.last_resolved_count
                .store(resolved_docs.len(), Ordering::Release);
        }

        // Compute deterministic semantic fingerprint over all resolved entries.
        let mut fp_parts: Vec<String> = Vec::with_capacity(resolved_docs.len());
        for (cand, entry_opt, err_opt) in &resolved_docs {
            match (entry_opt, err_opt) {
                (Some(entry), None) => {
                    fp_parts.push(format!(
                        "{}|{}|{}|{}|{}",
                        cand.mount_id,
                        cand.kind,
                        cand.trust_tier,
                        cand.disposition_preference,
                        entry.multihash
                    ));
                }
                (_, Some(err)) => {
                    fp_parts.push(format!(
                        "{}|{}|ERR:{}",
                        cand.mount_id,
                        cand.path.display(),
                        err.disposition()
                    ));
                }
                _ => {}
            }
        }
        let semantic_fp = blake3_multihash(fp_parts.join("\n").as_bytes());

        // Decide-Once short-circuit: if semantic fingerprint is unchanged and we already compiled
        // at least once, return existing `Arc<CompiledPrefix>` with ZERO rebuilds!
        {
            let prev_fp = self
                .last_semantic_fingerprint
                .read()
                .expect("semantic_fp lock");
            let cur_gen = self.generation.load(Ordering::Acquire);
            if cur_gen > 0 && *prev_fp == semantic_fp {
                return Arc::clone(&self.compiled.read().expect("compiled lock"));
            }
        }

        let new_gen = self.generation.fetch_add(1, Ordering::AcqRel) + 1;
        self.prefix_compile_count.fetch_add(1, Ordering::AcqRel);

        let (compiled_prefix, new_index) =
            self.compile_snapshot(new_gen, resolved_docs, started);

        let arc_prefix = Arc::new(compiled_prefix);
        let arc_index = Arc::new(new_index);

        {
            let mut prev_fp = self
                .last_semantic_fingerprint
                .write()
                .expect("semantic_fp lock");
            *prev_fp = semantic_fp;
        }
        {
            let mut c = self.compiled.write().expect("compiled lock");
            *c = Arc::clone(&arc_prefix);
        }
        {
            let mut idx = self.index.write().expect("index lock");
            *idx = arc_index;
        }

        arc_prefix
    }

    #[allow(clippy::too_many_arguments)]
    fn resolve_includes_recursive(
        &self,
        parent_mount_id: &str,
        trust_tier: &str,
        priority: u32,
        targets: &[PathBuf],
        depth: usize,
        deny: &DenyGlobMatcher,
        active_stack: &mut Vec<PathBuf>,
        seen: &mut HashSet<PathBuf>,
        out: &mut Vec<(DiscoveredCandidate, Option<CachedFileEntry>, Option<SafeReadError>)>,
    ) {
        for raw_target in targets {
            let title = raw_target
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("include")
                .to_string();
            let mount_id = format!("{parent_mount_id}@include:{title}");

            if depth > self.catalog.budgets.max_include_depth {
                out.push((
                    DiscoveredCandidate {
                        mount_id,
                        source_id: parent_mount_id.to_string(),
                        path: raw_target.clone(),
                        canonical_path: None,
                        kind: "include".to_string(),
                        trust_tier: trust_tier.to_string(),
                        disposition_preference: "indexed_pointer".to_string(),
                        priority: priority.saturating_add(1),
                        fallback_title: title,
                        pre_error: None,
                    },
                    None,
                    Some(SafeReadError::SymlinkCycle(format!(
                        "@include depth exceeded max_include_depth ({})",
                        self.catalog.budgets.max_include_depth
                    ))),
                ));
                continue;
            }

            if let Some(pat) = deny.matched_pattern(raw_target) {
                out.push((
                    DiscoveredCandidate {
                        mount_id,
                        source_id: parent_mount_id.to_string(),
                        path: raw_target.clone(),
                        canonical_path: None,
                        kind: "include".to_string(),
                        trust_tier: trust_tier.to_string(),
                        disposition_preference: "indexed_pointer".to_string(),
                        priority: priority.saturating_add(1),
                        fallback_title: title,
                        pre_error: None,
                    },
                    None,
                    Some(SafeReadError::DeniedGlob(format!(
                        "@include matched deny_glob '{pat}'"
                    ))),
                ));
                continue;
            }

            let canon = match resolve_symlink_checked(raw_target, 32) {
                Ok(c) => c,
                Err(err) => {
                    out.push((
                        DiscoveredCandidate {
                            mount_id,
                            source_id: parent_mount_id.to_string(),
                            path: raw_target.clone(),
                            canonical_path: None,
                            kind: "include".to_string(),
                            trust_tier: trust_tier.to_string(),
                            disposition_preference: "indexed_pointer".to_string(),
                            priority: priority.saturating_add(1),
                            fallback_title: title,
                            pre_error: None,
                        },
                        None,
                        Some(err),
                    ));
                    continue;
                }
            };

            if active_stack.contains(&canon) {
                out.push((
                    DiscoveredCandidate {
                        mount_id,
                        source_id: parent_mount_id.to_string(),
                        path: raw_target.clone(),
                        canonical_path: Some(canon),
                        kind: "include".to_string(),
                        trust_tier: trust_tier.to_string(),
                        disposition_preference: "indexed_pointer".to_string(),
                        priority: priority.saturating_add(1),
                        fallback_title: title,
                        pre_error: None,
                    },
                    None,
                    Some(SafeReadError::SymlinkCycle(format!(
                        "@include cycle detected targeting {}",
                        raw_target.display()
                    ))),
                ));
                continue;
            }

            if !seen.insert(canon.clone()) {
                continue;
            }

            let cand = DiscoveredCandidate {
                mount_id: mount_id.clone(),
                source_id: parent_mount_id.to_string(),
                path: raw_target.clone(),
                canonical_path: Some(canon.clone()),
                kind: "include".to_string(),
                trust_tier: trust_tier.to_string(),
                disposition_preference: "indexed_pointer".to_string(),
                priority: priority.saturating_add(1),
                fallback_title: title.clone(),
                pre_error: None,
            };

            match self.load_or_reuse_file(&canon, &title) {
                Ok(entry) => {
                    let next_includes = entry.include_targets.clone();
                    out.push((cand, Some(entry), None));
                    if !next_includes.is_empty() {
                        active_stack.push(canon);
                        self.resolve_includes_recursive(
                            &mount_id,
                            trust_tier,
                            priority.saturating_add(1),
                            &next_includes,
                            depth + 1,
                            deny,
                            active_stack,
                            seen,
                            out,
                        );
                        active_stack.pop();
                    }
                }
                Err(err) => {
                    out.push((cand, None, Some(err)));
                }
            }
        }
    }

    fn load_or_reuse_file(
        &self,
        canonical_path: &Path,
        fallback_title: &str,
    ) -> Result<CachedFileEntry, SafeReadError> {
        self.stat_check_count.fetch_add(1, Ordering::AcqRel);
        let current_stat = stat_regular_file(canonical_path)?;

        // Fast Decide-Once check: exact StatTuple match => 0 open(), 0 read(), 0 hash!
        if let Some(cached) = self
            .file_entries
            .read()
            .expect("file_entries lock")
            .get(canonical_path)
            .cloned()
        {
            if cached.stat == current_stat {
                return Ok(cached);
            }
        }

        // StatTuple changed (or cold cache): open non-blocking + fstat + bounded stream + BLAKE3.
        self.disk_open_count.fetch_add(1, Ordering::AcqRel);
        self.disk_read_count.fetch_add(1, Ordering::AcqRel);
        self.rehash_count.fetch_add(1, Ordering::AcqRel);

        let read =
            read_regular_file_bounded(canonical_path, self.catalog.budgets.max_source_bytes)?;

        // If content Multihash is identical despite stat touch/rename, update StatTuple only!
        {
            let mut map = self.file_entries.write().expect("file_entries lock");
            if let Some(prev) = map.get_mut(canonical_path) {
                if prev.multihash == read.multihash {
                    prev.stat = read.stat;
                    return Ok(prev.clone());
                }
            }
        }

        // Content changed: scrub secrets BEFORE indexing or parsing headings/includes!
        let redacted = redact_secrets(&read.text);
        let (frontmatter, body) = parse_frontmatter(&redacted.text);
        let title = frontmatter
            .get("name")
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or(fallback_title)
            .to_string();
        let desc_source = frontmatter
            .get("description")
            .map(|s| s.as_str())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(body);
        let description =
            first_description_line(desc_source, self.catalog.budgets.description_max_chars);
        let headings = extract_headings(&redacted.text, 12);
        let base_dir = canonical_path.parent().unwrap_or_else(|| Path::new("."));
        let include_targets = extract_include_directives(&redacted.text, base_dir);

        let entry = CachedFileEntry {
            stat: read.stat,
            multihash: read.multihash,
            raw_bytes: read.raw_bytes,
            redacted_text: redacted.text,
            redaction_count: redacted.redaction_count,
            title,
            description,
            headings,
            include_targets,
        };

        self.file_entries
            .write()
            .expect("file_entries lock")
            .insert(canonical_path.to_path_buf(), entry.clone());

        Ok(entry)
    }

    fn compile_snapshot(
        &self,
        generation: u64,
        resolved: Vec<(DiscoveredCandidate, Option<CachedFileEntry>, Option<SafeReadError>)>,
        started: Instant,
    ) -> (CompiledPrefix, ContextIndex) {
        let inline_budget = self.catalog.budgets.tier0_inline_budget_bytes;
        let index_budget = self.catalog.budgets.tier0_index_budget_bytes;
        let max_skills = self.catalog.budgets.max_skills_in_index;

        let mut inline_blocks: Vec<String> = Vec::new();
        let mut inline_used = 0usize;

        let mut index_lines: Vec<String> = Vec::new();
        let mut index_used = 0usize;
        let mut skills_in_index = 0usize;

        let mut taint_set: BTreeMap<String, ()> = BTreeMap::new();
        let mut lineage_entries: Vec<LineageEntry> = Vec::new();
        let mut index_inputs: Vec<IndexedDocumentInput> = Vec::new();

        let mut total_mounted = 0usize;
        let mut total_excluded = 0usize;

        for (cand, entry_opt, err_opt) in resolved {
            if let Some(err) = err_opt {
                total_excluded += 1;
                lineage_entries.push(LineageEntry {
                    mount_id: cand.mount_id,
                    source_id: cand.source_id,
                    path: cand.path.display().to_string(),
                    canonical_path: cand.canonical_path.map(|p| p.display().to_string()),
                    kind: cand.kind,
                    trust_tier: cand.trust_tier,
                    disposition: err.disposition().to_string(),
                    multihash: None,
                    raw_bytes: 0,
                    mounted_bytes: 0,
                    redaction_count: 0,
                    headings: Vec::new(),
                    reason: Some(err.message()),
                });
                continue;
            }

            let Some(entry) = entry_opt else {
                continue;
            };

            let owner_trusted = is_owner_trusted(&cand.trust_tier);
            if !owner_trusted {
                taint_set.insert(taint_source_for_mount(&cand.mount_id), ());
            }

            let canon_path = cand
                .canonical_path
                .clone()
                .unwrap_or_else(|| cand.path.clone());

            // Always add valid redacted mount to on-demand index (`context__search` / `context__read_span`).
            index_inputs.push(IndexedDocumentInput {
                mount_id: cand.mount_id.clone(),
                source_id: cand.source_id.clone(),
                title: entry.title.clone(),
                description: entry.description.clone(),
                path: cand.path.clone(),
                canonical_path: canon_path.clone(),
                kind: cand.kind.clone(),
                trust_tier: cand.trust_tier.clone(),
                multihash: entry.multihash.clone(),
                raw_bytes: entry.raw_bytes,
                redaction_count: entry.redaction_count,
                headings: entry.headings.clone(),
                redacted_text: entry.redacted_text.clone(),
            });

            // Determine Tier-0 placement: `inline_standing` (owner-trusted standing rules) vs `indexed_pointer`.
            if cand.disposition_preference == "inline_standing" && owner_trusted {
                let remaining = inline_budget.saturating_sub(inline_used);
                if remaining >= 64 {
                    let header = format!(
                        "### {} ({} | {})\n",
                        entry.title,
                        cand.mount_id,
                        short_hash(&entry.multihash)
                    );
                    let body_room = remaining.saturating_sub(header.len());
                    let clipped = truncate_utf8_bytes(&entry.redacted_text, body_room, "\n…");
                    let block = format!("{header}{clipped}");
                    let block_bytes = block.len();
                    inline_used = inline_used.saturating_add(block_bytes + 2);
                    inline_blocks.push(block);
                    total_mounted += 1;

                    lineage_entries.push(LineageEntry {
                        mount_id: cand.mount_id,
                        source_id: cand.source_id,
                        path: cand.path.display().to_string(),
                        canonical_path: Some(canon_path.display().to_string()),
                        kind: cand.kind,
                        trust_tier: cand.trust_tier,
                        disposition: "inline_standing".to_string(),
                        multihash: Some(entry.multihash),
                        raw_bytes: entry.raw_bytes,
                        mounted_bytes: block_bytes,
                        redaction_count: entry.redaction_count,
                        headings: entry.headings,
                        reason: None,
                    });
                    continue;
                }
            }

            // Compact pointer-index entry (NEVER inline 50 KB AGENTS.md or 400 skills!).
            if cand.kind == "skill" && skills_in_index >= max_skills {
                total_excluded += 1;
                lineage_entries.push(LineageEntry {
                    mount_id: cand.mount_id,
                    source_id: cand.source_id,
                    path: cand.path.display().to_string(),
                    canonical_path: Some(canon_path.display().to_string()),
                    kind: cand.kind,
                    trust_tier: cand.trust_tier,
                    disposition: "excluded_budget".to_string(),
                    multihash: Some(entry.multihash),
                    raw_bytes: entry.raw_bytes,
                    mounted_bytes: 0,
                    redaction_count: entry.redaction_count,
                    headings: entry.headings,
                    reason: Some(format!("exceeded max_skills_in_index ({max_skills})")),
                });
                continue;
            }

            let heading_preview: String = entry
                .headings
                .iter()
                .take(4)
                .map(|h| format!("{}@L{}", h.title, h.line))
                .collect::<Vec<_>>()
                .join(", ");
            let mut line = format!(
                "- [{}] {} ({}) | {} | trust={}",
                cand.mount_id,
                entry.title,
                cand.kind,
                short_hash(&entry.multihash),
                cand.trust_tier
            );
            if !entry.description.is_empty() {
                line.push_str(" — ");
                line.push_str(&entry.description);
            }
            if !heading_preview.is_empty() {
                line.push_str(" [sections: ");
                line.push_str(&heading_preview);
                line.push(']');
            }
            let safe_line = if owner_trusted {
                line
            } else {
                // Untrusted titles/descriptions/headings are sanitized before entering Zone 0!
                frame_untrusted_context(&cand.mount_id, &cand.path.display().to_string(), &line, 240)
            };

            let needed = safe_line.len() + 1;
            if index_used.saturating_add(needed) <= index_budget {
                index_used += needed;
                if cand.kind == "skill" {
                    skills_in_index += 1;
                }
                index_lines.push(safe_line);
                total_mounted += 1;
                lineage_entries.push(LineageEntry {
                    mount_id: cand.mount_id,
                    source_id: cand.source_id,
                    path: cand.path.display().to_string(),
                    canonical_path: Some(canon_path.display().to_string()),
                    kind: cand.kind,
                    trust_tier: cand.trust_tier,
                    disposition: "indexed_pointer".to_string(),
                    multihash: Some(entry.multihash),
                    raw_bytes: entry.raw_bytes,
                    mounted_bytes: needed,
                    redaction_count: entry.redaction_count,
                    headings: entry.headings,
                    reason: None,
                });
            } else {
                total_excluded += 1;
                lineage_entries.push(LineageEntry {
                    mount_id: cand.mount_id,
                    source_id: cand.source_id,
                    path: cand.path.display().to_string(),
                    canonical_path: Some(canon_path.display().to_string()),
                    kind: cand.kind,
                    trust_tier: cand.trust_tier,
                    disposition: "excluded_budget".to_string(),
                    multihash: Some(entry.multihash),
                    raw_bytes: entry.raw_bytes,
                    mounted_bytes: 0,
                    redaction_count: entry.redaction_count,
                    headings: entry.headings,
                    reason: Some(format!(
                        "tier0_index_budget_bytes ({index_budget}) reached; still queryable via context__search/context__read_span"
                    )),
                });
            }
        }

        let inline_standing_rules = inline_blocks.join("\n\n");
        let pointer_index_text = if index_lines.is_empty() {
            String::new()
        } else {
            format!(
                "Mounted system context pointers (call context__search or context__read_span on demand):\n{}",
                index_lines.join("\n")
            )
        };

        let mut system_parts: Vec<String> = Vec::new();
        if !inline_standing_rules.is_empty() {
            system_parts.push(format!(
                "## Owner Standing Rules (Read-Only Live Pointer)\n{inline_standing_rules}"
            ));
        }
        if !pointer_index_text.is_empty() {
            system_parts.push(format!("## Mounted Context Index\n{pointer_index_text}"));
        }
        let compiled_system_block = system_parts.join("\n\n");
        let prefix_multihash = blake3_multihash(compiled_system_block.as_bytes());
        let taint_sources: Vec<String> = taint_set.into_keys().collect();

        let lineage = ContextLineageReceipt {
            schema: "trillion.context-lineage-receipt.v1".to_string(),
            generation,
            prefix_multihash: prefix_multihash.clone(),
            budget_summary: BudgetSummary {
                tier0_inline_used_bytes: inline_standing_rules.len(),
                tier0_inline_budget_bytes: inline_budget,
                tier0_index_used_bytes: pointer_index_text.len(),
                tier0_index_budget_bytes: index_budget,
                total_sources_seen: lineage_entries.len(),
                total_mounted,
                total_excluded,
            },
            entries: lineage_entries,
            taint_sources: taint_sources.clone(),
        };

        let compiled = CompiledPrefix {
            generation,
            prefix_multihash,
            inline_standing_rules,
            pointer_index_text,
            compiled_system_block,
            taint_sources,
            lineage,
            compiled_elapsed_us: started.elapsed().as_micros() as u64,
        };

        let index = ContextIndex::build(index_inputs);
        (compiled, index)
    }
}

fn short_hash(multihash: &str) -> &str {
    let hex = multihash.strip_prefix("blake3:").unwrap_or(multihash);
    if hex.len() >= 12 {
        &hex[..12]
    } else {
        hex
    }
}
