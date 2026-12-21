//! Open-DATA discovery of rules, standing instructions, skill roots, legacy
//! `~/.xdive/stack-instructions.json` + env vars, user-added arbitrary pointer paths,
//! bounded directory walks with `(dev, ino)` cycle guards, and `@include` DAG resolution.

use crate::paths::{
    glob_match, normalize_lexical, resolve_symlink_checked, truncate_utf8_chars, DenyGlobMatcher,
    RootTokens, SafeReadError,
};
use crate::trust::{TRUST_OWNER, TRUST_WORKSPACE_UNTRUSTED};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

#[cfg(unix)]
use std::os::unix::fs::MetadataExt;

pub const DEFAULT_CONTEXT_SOURCES_JSON: &str =
    include_str!("../../../read-data/context-sources.json");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveryBudgets {
    #[serde(default = "default_max_discovery_ms")]
    pub max_discovery_ms: u64,
    #[serde(default = "default_max_files_scanned")]
    pub max_files_scanned: usize,
    #[serde(default = "default_max_dir_depth")]
    pub max_dir_depth: usize,
    #[serde(default = "default_max_source_bytes")]
    pub max_source_bytes: usize,
    #[serde(default = "default_max_include_depth")]
    pub max_include_depth: usize,
    #[serde(default = "default_tier0_inline_budget_bytes")]
    pub tier0_inline_budget_bytes: usize,
    #[serde(default = "default_tier0_index_budget_bytes")]
    pub tier0_index_budget_bytes: usize,
    #[serde(default = "default_max_skills_in_index")]
    pub max_skills_in_index: usize,
    #[serde(default = "default_description_max_chars")]
    pub description_max_chars: usize,
}

fn default_max_discovery_ms() -> u64 {
    80
}
fn default_max_files_scanned() -> usize {
    2000
}
fn default_max_dir_depth() -> usize {
    4
}
fn default_max_source_bytes() -> usize {
    262_144
}
fn default_max_include_depth() -> usize {
    6
}
fn default_tier0_inline_budget_bytes() -> usize {
    4096
}
fn default_tier0_index_budget_bytes() -> usize {
    3072
}
fn default_max_skills_in_index() -> usize {
    80
}
fn default_description_max_chars() -> usize {
    160
}

impl Default for DiscoveryBudgets {
    fn default() -> Self {
        Self {
            max_discovery_ms: default_max_discovery_ms(),
            max_files_scanned: default_max_files_scanned(),
            max_dir_depth: default_max_dir_depth(),
            max_source_bytes: default_max_source_bytes(),
            max_include_depth: default_max_include_depth(),
            tier0_inline_budget_bytes: default_tier0_inline_budget_bytes(),
            tier0_index_budget_bytes: default_tier0_index_budget_bytes(),
            max_skills_in_index: default_max_skills_in_index(),
            description_max_chars: default_description_max_chars(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LegacyCompatConfig {
    #[serde(default = "default_stack_cfg_path")]
    pub stack_instructions_config_path: String,
    #[serde(default = "default_user_mounts_path")]
    pub user_mounts_config_path: String,
    #[serde(default = "default_stack_env")]
    pub stack_instructions_env: String,
    #[serde(default = "default_inst_env")]
    pub instruction_files_env: String,
    #[serde(default = "default_skill_env")]
    pub skill_roots_env: String,
    #[serde(default = "default_discover_ws_env")]
    pub discover_workspace_env: String,
}

fn default_stack_cfg_path() -> String {
    "{data_dir}/stack-instructions.json".to_string()
}
fn default_user_mounts_path() -> String {
    "{data_dir}/context-mounts.json".to_string()
}
fn default_stack_env() -> String {
    "XDIVE_STACK_INSTRUCTIONS_CONFIG".to_string()
}
fn default_inst_env() -> String {
    "XDIVE_INSTRUCTION_FILES".to_string()
}
fn default_skill_env() -> String {
    "XDIVE_SKILL_ROOTS".to_string()
}
fn default_discover_ws_env() -> String {
    "XDIVE_DISCOVER_WORKSPACE_INSTRUCTIONS".to_string()
}

impl Default for LegacyCompatConfig {
    fn default() -> Self {
        Self {
            stack_instructions_config_path: default_stack_cfg_path(),
            user_mounts_config_path: default_user_mounts_path(),
            stack_instructions_env: default_stack_env(),
            instruction_files_env: default_inst_env(),
            skill_roots_env: default_skill_env(),
            discover_workspace_env: default_discover_ws_env(),
        }
    }
}

/// Single open-DATA source descriptor in `context-sources.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContextSourceSpec {
    pub id: String,
    pub kind: String,
    pub path_template: String,
    #[serde(default = "default_untrusted")]
    pub trust_tier: String,
    #[serde(default = "default_indexed")]
    pub disposition_preference: String,
    #[serde(default = "default_priority")]
    pub priority: u32,
    #[serde(default)]
    pub harness_hint: String,
    #[serde(default)]
    pub description: String,
}

fn default_untrusted() -> String {
    TRUST_WORKSPACE_UNTRUSTED.to_string()
}
fn default_indexed() -> String {
    "indexed_pointer".to_string()
}
fn default_priority() -> u32 {
    100
}

/// Full open-DATA discovery catalog (`schema: "trillion.context-sources.v1"`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContextSourcesCatalog {
    pub schema: String,
    #[serde(default)]
    pub root_tokens: Vec<String>,
    #[serde(default)]
    pub budgets: DiscoveryBudgets,
    #[serde(default)]
    pub deny_globs: Vec<String>,
    #[serde(default)]
    pub legacy_compat: LegacyCompatConfig,
    #[serde(default)]
    pub sources: Vec<ContextSourceSpec>,
}

impl ContextSourcesCatalog {
    pub fn from_embedded_default() -> Self {
        serde_json::from_str(DEFAULT_CONTEXT_SOURCES_JSON)
            .expect("embedded context-sources.json must be valid JSON")
    }

    pub fn from_json_str(raw: &str) -> Result<Self, String> {
        let parsed: Self = serde_json::from_str(raw)
            .map_err(|e| format!("parse context-sources.json: {e}"))?;
        if parsed.schema != "trillion.context-sources.v1" {
            return Err(format!(
                "unsupported context-sources schema: {}",
                parsed.schema
            ));
        }
        Ok(parsed)
    }
}

/// Arbitrary user-added pointer mount (persisted in `{data_dir}/context-mounts.json`
/// or passed directly at runtime — e.g. `how-our-stack-works`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UserMountSpec {
    pub id: String,
    pub path: String,
    #[serde(default = "default_kind_instruction")]
    pub kind: String,
    #[serde(default = "default_owner_trusted")]
    pub trust_tier: String,
    #[serde(default = "default_indexed")]
    pub disposition_preference: String,
    #[serde(default = "default_user_priority")]
    pub priority: u32,
    #[serde(default)]
    pub description: String,
}

fn default_kind_instruction() -> String {
    "instruction_file".to_string()
}
fn default_owner_trusted() -> String {
    TRUST_OWNER.to_string()
}
fn default_user_priority() -> u32 {
    25
}

/// Optional process-env overrides (makes tests deterministic without mutating global env).
#[derive(Debug, Clone, Default)]
pub struct EnvOverrides {
    pub read_process_env: bool,
    pub vars: BTreeMap<String, String>,
}

impl EnvOverrides {
    pub fn process_env() -> Self {
        Self {
            read_process_env: true,
            vars: BTreeMap::new(),
        }
    }

    pub fn isolated() -> Self {
        Self {
            read_process_env: false,
            vars: BTreeMap::new(),
        }
    }

    pub fn get(&self, key: &str) -> Option<String> {
        if let Some(v) = self.vars.get(key) {
            return Some(v.clone());
        }
        if self.read_process_env {
            return std::env::var(key).ok();
        }
        None
    }
}

/// A discovered file candidate ready for Decide-Once caching & safety checks.
#[derive(Debug, Clone)]
pub struct DiscoveredCandidate {
    pub mount_id: String,
    pub source_id: String,
    pub path: PathBuf,
    pub canonical_path: Option<PathBuf>,
    pub kind: String,
    pub trust_tier: String,
    pub disposition_preference: String,
    pub priority: u32,
    pub fallback_title: String,
    pub pre_error: Option<SafeReadError>,
}

/// Bounded discovery output.
#[derive(Debug, Clone)]
pub struct DiscoveryReport {
    pub candidates: Vec<DiscoveredCandidate>,
    pub parent_dirs: Vec<PathBuf>,
    pub files_scanned: usize,
    pub elapsed_us: u64,
    pub truncated_by_budget: bool,
}

/// Parse a path list from JSON array, JSON string, comma-separated, or PATH-separated string
/// (100% compatible with legacy `stack_instructions.py::_parse_path_list`).
pub fn parse_path_list(raw: &str) -> Vec<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    if trimmed.starts_with('[') {
        if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(trimmed) {
            return arr
                .into_iter()
                .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
                .filter(|s| !s.is_empty())
                .collect();
        }
    }
    let sep = if trimmed.contains(',') {
        ','
    } else if cfg!(windows) {
        ';'
    } else {
        ':'
    };
    trimmed
        .split(sep)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect()
}

fn parse_json_path_list(val: Option<&Value>) -> Vec<String> {
    match val {
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
            .filter(|s| !s.is_empty())
            .collect(),
        Some(Value::String(s)) => parse_path_list(s),
        _ => Vec::new(),
    }
}

/// Run bounded discovery across `context-sources.json`, legacy `stack-instructions.json` +
/// env vars, `{data_dir}/context-mounts.json`, and explicit runtime `user_mounts`.
pub fn discover_sources(
    catalog: &ContextSourcesCatalog,
    tokens: &RootTokens,
    user_mounts: &[UserMountSpec],
    env: &EnvOverrides,
) -> DiscoveryReport {
    let started = Instant::now();
    let deadline = Duration::from_millis(catalog.budgets.max_discovery_ms.max(1));
    let deny = DenyGlobMatcher::new(catalog.deny_globs.clone());

    // Refuse filesystem root `/` as a workspace (macOS LaunchServices launches `.app` bundles with cwd = `/`).
    let sanitized_tokens = if tokens.workspace.as_deref() == Some(Path::new("/")) {
        let mut t = tokens.clone();
        t.workspace = None;
        t
    } else {
        tokens.clone()
    };
    let tokens = &sanitized_tokens;

    let mut all_specs: Vec<ContextSourceSpec> = catalog.sources.clone();

    // 1. User mounts from runtime API
    for um in user_mounts {
        all_specs.push(ContextSourceSpec {
            id: um.id.clone(),
            kind: um.kind.clone(),
            path_template: um.path.clone(),
            trust_tier: um.trust_tier.clone(),
            disposition_preference: um.disposition_preference.clone(),
            priority: um.priority,
            harness_hint: "user-mount".to_string(),
            description: um.description.clone(),
        });
    }

    // 2. Persisted `{data_dir}/context-mounts.json` (if present)
    if let Some(mounts_path) = tokens.expand(&catalog.legacy_compat.user_mounts_config_path) {
        if let Ok(raw) = fs::read_to_string(&mounts_path) {
            if let Ok(val) = serde_json::from_str::<Value>(&raw) {
                let arr = val
                    .get("mounts")
                    .and_then(|v| v.as_array())
                    .or_else(|| val.as_array());
                if let Some(items) = arr {
                    for item in items {
                        if let Ok(um) = serde_json::from_value::<UserMountSpec>(item.clone()) {
                            all_specs.push(ContextSourceSpec {
                                id: um.id,
                                kind: um.kind,
                                path_template: um.path,
                                trust_tier: um.trust_tier,
                                disposition_preference: um.disposition_preference,
                                priority: um.priority,
                                harness_hint: "user-mount".to_string(),
                                description: um.description,
                            });
                        }
                    }
                }
            }
        }
    }

    // 3. Backwards-compatible legacy `{data_dir}/stack-instructions.json` + env vars
    let legacy_cfg_path = env
        .get(&catalog.legacy_compat.stack_instructions_env)
        .filter(|s| !s.trim().is_empty())
        .and_then(|s| tokens.expand(&s))
        .or_else(|| tokens.expand(&catalog.legacy_compat.stack_instructions_config_path));

    let mut legacy_inst: Vec<String> = Vec::new();
    let mut legacy_roots: Vec<String> = Vec::new();
    if let Some(ref p) = legacy_cfg_path {
        if let Ok(raw) = fs::read_to_string(p) {
            if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&raw) {
                legacy_inst.extend(parse_json_path_list(map.get("instruction_files")));
                legacy_roots.extend(parse_json_path_list(map.get("skill_roots")));
            }
        }
    }
    if let Some(env_inst) = env.get(&catalog.legacy_compat.instruction_files_env) {
        legacy_inst.extend(parse_path_list(&env_inst));
    }
    if let Some(env_roots) = env.get(&catalog.legacy_compat.skill_roots_env) {
        legacy_roots.extend(parse_path_list(&env_roots));
    }

    for (idx, p) in legacy_inst.into_iter().enumerate() {
        all_specs.push(ContextSourceSpec {
            id: format!("legacy-instruction-{idx}"),
            kind: "instruction_file".to_string(),
            path_template: p,
            trust_tier: TRUST_OWNER.to_string(),
            disposition_preference: "indexed_pointer".to_string(),
            priority: 26,
            harness_hint: "legacy-stack-instructions".to_string(),
            description: "Configured via stack-instructions.json or XDIVE_INSTRUCTION_FILES."
                .to_string(),
        });
    }
    for (idx, p) in legacy_roots.into_iter().enumerate() {
        all_specs.push(ContextSourceSpec {
            id: format!("legacy-skill-root-{idx}"),
            kind: "skill_root".to_string(),
            path_template: p,
            trust_tier: TRUST_OWNER.to_string(),
            disposition_preference: "indexed_pointer".to_string(),
            priority: 44,
            harness_hint: "legacy-stack-instructions".to_string(),
            description: "Configured via stack-instructions.json or XDIVE_SKILL_ROOTS.".to_string(),
        });
    }

    // Deterministic order by (priority, id)
    all_specs.sort_by(|a, b| a.priority.cmp(&b.priority).then_with(|| a.id.cmp(&b.id)));

    let mut candidates: Vec<DiscoveredCandidate> = Vec::new();
    let mut seen_canonical: HashSet<PathBuf> = HashSet::new();
    let mut parent_dir_set: HashSet<PathBuf> = HashSet::new();
    let mut files_scanned = 0usize;
    let mut truncated_by_budget = false;

    for spec in &all_specs {
        if started.elapsed() >= deadline || files_scanned >= catalog.budgets.max_files_scanned {
            truncated_by_budget = true;
            break;
        }
        let Some(expanded) = tokens.expand(&spec.path_template) else {
            continue;
        };

        if let Some(parent) = expanded.parent() {
            if parent.is_dir() {
                parent_dir_set.insert(parent.to_path_buf());
            }
        }

        match spec.kind.as_str() {
            "skill_root" => {
                discover_skill_root(
                    spec,
                    &expanded,
                    &deny,
                    &catalog.budgets,
                    started,
                    deadline,
                    &mut files_scanned,
                    &mut truncated_by_budget,
                    &mut seen_canonical,
                    &mut parent_dir_set,
                    &mut candidates,
                );
            }
            "rules_glob" => {
                discover_rules_glob(
                    spec,
                    &expanded,
                    &deny,
                    &catalog.budgets,
                    started,
                    deadline,
                    &mut files_scanned,
                    &mut truncated_by_budget,
                    &mut seen_canonical,
                    &mut parent_dir_set,
                    &mut candidates,
                );
            }
            _ => {
                files_scanned += 1;
                if let Some(pat) = deny.matched_pattern(&expanded) {
                    candidates.push(DiscoveredCandidate {
                        mount_id: spec.id.clone(),
                        source_id: spec.id.clone(),
                        path: expanded.clone(),
                        canonical_path: None,
                        kind: spec.kind.clone(),
                        trust_tier: spec.trust_tier.clone(),
                        disposition_preference: spec.disposition_preference.clone(),
                        priority: spec.priority,
                        fallback_title: file_title(&expanded),
                        pre_error: Some(SafeReadError::DeniedGlob(format!(
                            "matched deny_glob '{pat}'"
                        ))),
                    });
                    continue;
                }

                // Check existence/symlink cycle cleanly without skipping explicit user/hostile mounts.
                match fs::symlink_metadata(&expanded) {
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                        // Absent optional default source: skip silently unless user-mounted.
                        if spec.harness_hint == "user-mount" {
                            candidates.push(DiscoveredCandidate {
                                mount_id: spec.id.clone(),
                                source_id: spec.id.clone(),
                                path: expanded.clone(),
                                canonical_path: None,
                                kind: spec.kind.clone(),
                                trust_tier: spec.trust_tier.clone(),
                                disposition_preference: spec.disposition_preference.clone(),
                                priority: spec.priority,
                                fallback_title: file_title(&expanded),
                                pre_error: Some(SafeReadError::Missing(format!(
                                    "not found: {}",
                                    expanded.display()
                                ))),
                            });
                        }
                        continue;
                    }
                    Err(e) => {
                        candidates.push(DiscoveredCandidate {
                            mount_id: spec.id.clone(),
                            source_id: spec.id.clone(),
                            path: expanded.clone(),
                            canonical_path: None,
                            kind: spec.kind.clone(),
                            trust_tier: spec.trust_tier.clone(),
                            disposition_preference: spec.disposition_preference.clone(),
                            priority: spec.priority,
                            fallback_title: file_title(&expanded),
                            pre_error: Some(SafeReadError::Io(format!(
                                "lstat {}: {e}",
                                expanded.display()
                            ))),
                        });
                        continue;
                    }
                    Ok(_) => {}
                }

                match resolve_symlink_checked(&expanded, 32) {
                    Ok(canon) => {
                        if let Some(pat) = deny.matched_pattern(&canon) {
                            candidates.push(DiscoveredCandidate {
                                mount_id: spec.id.clone(),
                                source_id: spec.id.clone(),
                                path: expanded.clone(),
                                canonical_path: Some(canon),
                                kind: spec.kind.clone(),
                                trust_tier: spec.trust_tier.clone(),
                                disposition_preference: spec.disposition_preference.clone(),
                                priority: spec.priority,
                                fallback_title: file_title(&expanded),
                                pre_error: Some(SafeReadError::DeniedGlob(format!(
                                    "canonical target matched deny_glob '{pat}'"
                                ))),
                            });
                            continue;
                        }
                        if !seen_canonical.insert(canon.clone()) {
                            continue;
                        }
                        if let Some(p) = canon.parent() {
                            parent_dir_set.insert(p.to_path_buf());
                        }
                        candidates.push(DiscoveredCandidate {
                            mount_id: spec.id.clone(),
                            source_id: spec.id.clone(),
                            path: expanded.clone(),
                            canonical_path: Some(canon),
                            kind: spec.kind.clone(),
                            trust_tier: spec.trust_tier.clone(),
                            disposition_preference: spec.disposition_preference.clone(),
                            priority: spec.priority,
                            fallback_title: file_title(&expanded),
                            pre_error: None,
                        });
                    }
                    Err(err) => {
                        candidates.push(DiscoveredCandidate {
                            mount_id: spec.id.clone(),
                            source_id: spec.id.clone(),
                            path: expanded.clone(),
                            canonical_path: None,
                            kind: spec.kind.clone(),
                            trust_tier: spec.trust_tier.clone(),
                            disposition_preference: spec.disposition_preference.clone(),
                            priority: spec.priority,
                            fallback_title: file_title(&expanded),
                            pre_error: Some(err),
                        });
                    }
                }
            }
        }
    }

    let mut parent_dirs: Vec<PathBuf> = parent_dir_set.into_iter().collect();
    parent_dirs.sort();

    DiscoveryReport {
        candidates,
        parent_dirs,
        files_scanned,
        elapsed_us: started.elapsed().as_micros() as u64,
        truncated_by_budget,
    }
}

#[allow(clippy::too_many_arguments)]
fn discover_skill_root(
    spec: &ContextSourceSpec,
    root: &Path,
    deny: &DenyGlobMatcher,
    budgets: &DiscoveryBudgets,
    started: Instant,
    deadline: Duration,
    files_scanned: &mut usize,
    truncated_by_budget: &mut bool,
    seen_canonical: &mut HashSet<PathBuf>,
    parent_dir_set: &mut HashSet<PathBuf>,
    candidates: &mut Vec<DiscoveredCandidate>,
) {
    if !root.exists() {
        return;
    }
    let root_canon = match resolve_symlink_checked(root, 32) {
        Ok(c) => c,
        Err(err) => {
            candidates.push(DiscoveredCandidate {
                mount_id: spec.id.clone(),
                source_id: spec.id.clone(),
                path: root.to_path_buf(),
                canonical_path: None,
                kind: "skill".to_string(),
                trust_tier: spec.trust_tier.clone(),
                disposition_preference: "indexed_pointer".to_string(),
                priority: spec.priority,
                fallback_title: file_title(root),
                pre_error: Some(err),
            });
            return;
        }
    };
    if !root_canon.is_dir() {
        return;
    }
    parent_dir_set.insert(root_canon.clone());

    let mut visited_dirs: HashSet<(u64, u64)> = HashSet::new();
    if let Some(id) = dir_dev_ino(&root_canon) {
        visited_dirs.insert(id);
    }

    walk_skill_dir(
        spec,
        &root_canon,
        0,
        deny,
        budgets,
        started,
        deadline,
        &mut visited_dirs,
        files_scanned,
        truncated_by_budget,
        seen_canonical,
        parent_dir_set,
        candidates,
    );
}

#[allow(clippy::too_many_arguments)]
fn walk_skill_dir(
    spec: &ContextSourceSpec,
    dir: &Path,
    depth: usize,
    deny: &DenyGlobMatcher,
    budgets: &DiscoveryBudgets,
    started: Instant,
    deadline: Duration,
    visited_dirs: &mut HashSet<(u64, u64)>,
    files_scanned: &mut usize,
    truncated_by_budget: &mut bool,
    seen_canonical: &mut HashSet<PathBuf>,
    parent_dir_set: &mut HashSet<PathBuf>,
    candidates: &mut Vec<DiscoveredCandidate>,
) {
    if depth > budgets.max_dir_depth {
        return;
    }
    if started.elapsed() >= deadline || *files_scanned >= budgets.max_files_scanned {
        *truncated_by_budget = true;
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|x| x.path())).collect();
    entries.sort_by(|a, b| {
        a.file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase()
            .cmp(
                &b.file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("")
                    .to_ascii_lowercase(),
            )
    });

    for entry in entries {
        if started.elapsed() >= deadline || *files_scanned >= budgets.max_files_scanned {
            *truncated_by_budget = true;
            return;
        }
        let name = entry.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if name.starts_with('.') {
            continue;
        }
        *files_scanned += 1;

        if let Some(pat) = deny.matched_pattern(&entry) {
            candidates.push(DiscoveredCandidate {
                mount_id: format!("{}:{}", spec.id, name),
                source_id: spec.id.clone(),
                path: entry.clone(),
                canonical_path: None,
                kind: "skill".to_string(),
                trust_tier: spec.trust_tier.clone(),
                disposition_preference: "indexed_pointer".to_string(),
                priority: spec.priority,
                fallback_title: name.to_string(),
                pre_error: Some(SafeReadError::DeniedGlob(format!(
                    "matched deny_glob '{pat}'"
                ))),
            });
            continue;
        }

        let resolved = match resolve_symlink_checked(&entry, 32) {
            Ok(c) => c,
            Err(err) => {
                candidates.push(DiscoveredCandidate {
                    mount_id: format!("{}:{}", spec.id, name),
                    source_id: spec.id.clone(),
                    path: entry.clone(),
                    canonical_path: None,
                    kind: "skill".to_string(),
                    trust_tier: spec.trust_tier.clone(),
                    disposition_preference: "indexed_pointer".to_string(),
                    priority: spec.priority,
                    fallback_title: name.to_string(),
                    pre_error: Some(err),
                });
                continue;
            }
        };

        if resolved.is_dir() {
            if let Some(id) = dir_dev_ino(&resolved) {
                if !visited_dirs.insert(id) {
                    // Directory symlink loop (`dir/loop -> ..`)! Record explicit cycle receipt!
                    candidates.push(DiscoveredCandidate {
                        mount_id: format!("{}:{}", spec.id, name),
                        source_id: spec.id.clone(),
                        path: entry.clone(),
                        canonical_path: Some(resolved),
                        kind: "skill".to_string(),
                        trust_tier: spec.trust_tier.clone(),
                        disposition_preference: "indexed_pointer".to_string(),
                        priority: spec.priority,
                        fallback_title: name.to_string(),
                        pre_error: Some(SafeReadError::SymlinkCycle(format!(
                            "directory symlink cycle at {}",
                            entry.display()
                        ))),
                    });
                    continue;
                }
            }
            let skill_md = resolved.join("SKILL.md");
            if skill_md.exists() {
                match resolve_symlink_checked(&skill_md, 32) {
                    Ok(canon_skill) => {
                        if seen_canonical.insert(canon_skill.clone()) {
                            parent_dir_set.insert(resolved.clone());
                            candidates.push(DiscoveredCandidate {
                                mount_id: format!("skill:{}", name),
                                source_id: spec.id.clone(),
                                path: skill_md,
                                canonical_path: Some(canon_skill),
                                kind: "skill".to_string(),
                                trust_tier: spec.trust_tier.clone(),
                                disposition_preference: "indexed_pointer".to_string(),
                                priority: spec.priority,
                                fallback_title: name.to_string(),
                                pre_error: None,
                            });
                        }
                    }
                    Err(err) => {
                        candidates.push(DiscoveredCandidate {
                            mount_id: format!("skill:{}", name),
                            source_id: spec.id.clone(),
                            path: skill_md,
                            canonical_path: None,
                            kind: "skill".to_string(),
                            trust_tier: spec.trust_tier.clone(),
                            disposition_preference: "indexed_pointer".to_string(),
                            priority: spec.priority,
                            fallback_title: name.to_string(),
                            pre_error: Some(err),
                        });
                    }
                }
            } else if depth + 1 <= budgets.max_dir_depth {
                walk_skill_dir(
                    spec,
                    &resolved,
                    depth + 1,
                    deny,
                    budgets,
                    started,
                    deadline,
                    visited_dirs,
                    files_scanned,
                    truncated_by_budget,
                    seen_canonical,
                    parent_dir_set,
                    candidates,
                );
            }
        } else if entry
            .extension()
            .and_then(|s| s.to_str())
            .map(|e| e.eq_ignore_ascii_case("md"))
            .unwrap_or(false)
            && !name.eq_ignore_ascii_case("SKILL.md")
        {
            if seen_canonical.insert(resolved.clone()) {
                let stem = entry
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .unwrap_or(name)
                    .to_string();
                candidates.push(DiscoveredCandidate {
                    mount_id: format!("skill:{stem}"),
                    source_id: spec.id.clone(),
                    path: entry,
                    canonical_path: Some(resolved),
                    kind: "skill".to_string(),
                    trust_tier: spec.trust_tier.clone(),
                    disposition_preference: "indexed_pointer".to_string(),
                    priority: spec.priority,
                    fallback_title: stem,
                    pre_error: None,
                });
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn discover_rules_glob(
    spec: &ContextSourceSpec,
    pattern_path: &Path,
    deny: &DenyGlobMatcher,
    budgets: &DiscoveryBudgets,
    started: Instant,
    deadline: Duration,
    files_scanned: &mut usize,
    truncated_by_budget: &mut bool,
    seen_canonical: &mut HashSet<PathBuf>,
    parent_dir_set: &mut HashSet<PathBuf>,
    candidates: &mut Vec<DiscoveredCandidate>,
) {
    let Some(dir) = pattern_path.parent() else {
        return;
    };
    let Some(file_pat) = pattern_path.file_name().and_then(|s| s.to_str()) else {
        return;
    };
    if !dir.is_dir() {
        return;
    }
    parent_dir_set.insert(dir.to_path_buf());

    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|x| x.path())).collect();
    entries.sort();

    for entry in entries {
        if started.elapsed() >= deadline || *files_scanned >= budgets.max_files_scanned {
            *truncated_by_budget = true;
            return;
        }
        let name = entry
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_string();
        if !glob_match(&file_pat.to_ascii_lowercase(), &name.to_ascii_lowercase()) {
            continue;
        }
        *files_scanned += 1;
        if let Some(pat) = deny.matched_pattern(&entry) {
            candidates.push(DiscoveredCandidate {
                mount_id: format!("{}:{}", spec.id, name),
                source_id: spec.id.clone(),
                path: entry.clone(),
                canonical_path: None,
                kind: "instruction_file".to_string(),
                trust_tier: spec.trust_tier.clone(),
                disposition_preference: spec.disposition_preference.clone(),
                priority: spec.priority,
                fallback_title: name,
                pre_error: Some(SafeReadError::DeniedGlob(format!(
                    "matched deny_glob '{pat}'"
                ))),
            });
            continue;
        }
        match resolve_symlink_checked(&entry, 32) {
            Ok(canon) => {
                if seen_canonical.insert(canon.clone()) {
                    candidates.push(DiscoveredCandidate {
                        mount_id: format!("{}:{}", spec.id, name),
                        source_id: spec.id.clone(),
                        path: entry,
                        canonical_path: Some(canon),
                        kind: "instruction_file".to_string(),
                        trust_tier: spec.trust_tier.clone(),
                        disposition_preference: spec.disposition_preference.clone(),
                        priority: spec.priority,
                        fallback_title: name,
                        pre_error: None,
                    });
                }
            }
            Err(err) => {
                candidates.push(DiscoveredCandidate {
                    mount_id: format!("{}:{}", spec.id, name),
                    source_id: spec.id.clone(),
                    path: entry,
                    canonical_path: None,
                    kind: "instruction_file".to_string(),
                    trust_tier: spec.trust_tier.clone(),
                    disposition_preference: spec.disposition_preference.clone(),
                    priority: spec.priority,
                    fallback_title: name,
                    pre_error: Some(err),
                });
            }
        }
    }
}

#[cfg(unix)]
fn dir_dev_ino(path: &Path) -> Option<(u64, u64)> {
    fs::metadata(path).ok().map(|m| (m.dev(), m.ino()))
}

#[cfg(not(unix))]
fn dir_dev_ino(_path: &Path) -> Option<(u64, u64)> {
    None
}

fn file_title(path: &Path) -> String {
    path.file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("context")
        .to_string()
}

/// Extract `@path/to/file.md` or `@include path/to/file.md` directives outside fenced code blocks.
pub fn extract_include_directives(text: &str, base_dir: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let mut in_fence = false;
    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.starts_with("```") || line.starts_with("~~~") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence || line.is_empty() {
            continue;
        }
        let target_raw = if let Some(rest) = line.strip_prefix("@include ") {
            Some(rest.trim())
        } else if let Some(rest) = line.strip_prefix('@') {
            let tok = rest.split_whitespace().next().unwrap_or("");
            // Only treat `@token` as a file include if it looks like a path or markdown/rule file.
            if !tok.is_empty()
                && !tok.contains('@')
                && (tok.contains('/')
                    || tok.starts_with('.')
                    || tok.ends_with(".md")
                    || tok.ends_with(".mdc")
                    || tok.ends_with(".txt")
                    || tok.ends_with(".json"))
            {
                Some(tok)
            } else {
                None
            }
        } else {
            None
        };

        if let Some(raw_target) = target_raw {
            let clean = raw_target.trim_matches(|c| matches!(c, '"' | '\'' | '`' | '<' | '>'));
            if clean.is_empty() {
                continue;
            }
            let p = PathBuf::from(clean);
            let resolved = if p.is_absolute() {
                normalize_lexical(&p)
            } else {
                normalize_lexical(&base_dir.join(p))
            };
            out.push(resolved);
        }
    }
    out
}

/// Parse simple YAML frontmatter (`--- ... ---`) without external YAML crate dependencies,
/// preserving exact `stack_instructions.py` behavior (`name`, `description`, folded scalars).
pub fn parse_frontmatter(text: &str) -> (BTreeMap<String, String>, &str) {
    let mut meta = BTreeMap::new();
    let after_open = if let Some(r) = text.strip_prefix("---\n") {
        r
    } else if let Some(r) = text.strip_prefix("---\r\n") {
        r
    } else {
        return (meta, text);
    };

    let mut close_byte = None;
    let mut body_start = 0usize;
    let mut offset = 0usize;
    for raw_line in after_open.split_inclusive('\n') {
        let stripped = raw_line.trim_end_matches(&['\r', '\n'][..]).trim();
        if stripped == "---" {
            close_byte = Some(offset);
            body_start = offset + raw_line.len();
            break;
        }
        offset += raw_line.len();
    }

    let Some(end_idx) = close_byte else {
        return (meta, text);
    };

    let fm_block = &after_open[..end_idx];
    let body = &after_open[body_start..];
    let lines: Vec<&str> = fm_block.lines().collect();
    let mut i = 0usize;
    while i < lines.len() {
        let raw_line = lines[i];
        let trimmed = raw_line.trim();
        i += 1;
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let Some((k_raw, v_raw)) = raw_line.split_once(':') else {
            continue;
        };
        let key = k_raw.trim().to_ascii_lowercase();
        let mut val = v_raw.trim().to_string();
        if matches!(val.as_str(), ">" | "|" | ">-" | "|-") {
            let mut folded = Vec::new();
            while i < lines.len()
                && (lines[i].starts_with(' ')
                    || lines[i].starts_with('\t')
                    || lines[i].trim().is_empty())
            {
                let part = lines[i].trim();
                if !part.is_empty() {
                    folded.push(part.to_string());
                }
                i += 1;
            }
            val = folded.join(" ");
        } else {
            if val.len() >= 2
                && ((val.starts_with('"') && val.ends_with('"'))
                    || (val.starts_with('\'') && val.ends_with('\'')))
            {
                val = val[1..val.len() - 1].to_string();
            }
            while i < lines.len() && (lines[i].starts_with("  ") || lines[i].starts_with('\t')) {
                let cont = lines[i].trim();
                if cont.is_empty()
                    || cont
                        .split_once(' ')
                        .map(|(head, _)| head.contains(':'))
                        .unwrap_or(false)
                {
                    break;
                }
                if !val.is_empty() {
                    val.push(' ');
                }
                val.push_str(cont);
                i += 1;
            }
        }
        if !key.is_empty() {
            meta.insert(key, val);
        }
    }

    (meta, body)
}

/// Extract a concise single-line description from markdown body text (UTF-8 safe).
pub fn first_description_line(text: &str, max_chars: usize) -> String {
    for raw in text.lines() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with("<!--") || line.starts_with("---") {
            continue;
        }
        let no_hashes = line.trim_start_matches('#').trim();
        if no_hashes.is_empty() {
            continue;
        }
        let collapsed = no_hashes.split_whitespace().collect::<Vec<_>>().join(" ");
        return truncate_utf8_chars(&collapsed, max_chars, "…");
    }
    String::new()
}
