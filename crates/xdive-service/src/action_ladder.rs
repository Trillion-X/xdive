//! Pure-Rust `V68` Open-DATA Action Execution Ladder (`action_ladder.rs`).
//!
//! Resolves structured interfaces (`cli -> mcp -> app_api -> os_ax`, plus any custom DATA rungs
//! like `"cdp"` or `"dbus"`) strictly BEFORE `screen_pixel` fallback (Pattern 81), enforces
//! Pattern 110 attempt/cost/time budgets, includes the cheap `os_ax` bounding-box center-click
//! micro-fallback before escalating to VLM grounding, and returns Pattern 113 `LandedOutcome`
//! with typed `AttemptReceipt[]` proof.

use crate::target_resolver::AttemptReceipt;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Instant, SystemTime};

pub const ACTION_LADDER_REL_PATH: &str =
    "tools/route-model-calls/read-data/action-execution-ladder.json";
pub const BUNDLE_ACTION_LADDER_REL_PATH: &str =
    "Contents/Resources/brain/tools/route-model-calls/read-data/action-execution-ladder.json";

pub const DEFAULT_ACTION_LADDER_JSON: &str = r#"{
  "version": "1.1.0",
  "policy": {
    "structured_first": true,
    "screen_only_on_fallback": true,
    "fallback_on_structured_failure": true,
    "screen_rung_id": "screen_pixel",
    "require_landed_proof": true,
    "os_ax_center_click_micro_fallback": true,
    "budget": {
      "max_attempts": 5,
      "max_cost_usd": 0.05,
      "max_total_ms": 15000
    }
  },
  "default_ladder": ["cli", "mcp", "app_api", "os_ax", "screen_pixel"],
  "rungs": {
    "cli": { "label": "Command Line / Shell", "structured": true, "is_screen_fallback": false, "default_rank": 10, "typical_latency_ms": 5, "timeout_ms": 10000, "cost_usd": 0.0, "valid_if": "exit_code_zero_and_readback_ok" },
    "mcp": { "label": "MCP / Registered Tool", "structured": true, "is_screen_fallback": false, "default_rank": 20, "typical_latency_ms": 25, "timeout_ms": 10000, "cost_usd": 0.0, "valid_if": "tool_ok_and_postcondition_ok" },
    "app_api": { "label": "Native App API / AppleScript / IPC / URL Scheme", "structured": true, "is_screen_fallback": false, "default_rank": 30, "typical_latency_ms": 35, "timeout_ms": 8000, "cost_usd": 0.0, "valid_if": "ipc_ok_and_state_readback_ok" },
    "os_ax": { "label": "OS Accessibility / Keyboard Shortcut", "structured": true, "is_screen_fallback": false, "default_rank": 40, "typical_latency_ms": 4, "timeout_ms": 2000, "cost_usd": 0.0, "valid_if": "ax_delta_or_focus_or_value_changed", "micro_fallback": "ax_bbox_center_click_before_vlm" },
    "screen_pixel": { "label": "Screen / Pixel Vision Control (Fallback Only)", "structured": false, "is_screen_fallback": true, "default_rank": 100, "typical_latency_ms": 550, "timeout_ms": 8000, "cost_usd": 0.005, "valid_if": "post_action_frame_or_ax_delta_or_check_verifier" }
  },
  "domains": {
    "filesystem": {
      "keywords": ["rename", "move", "mv", "copy", "cp", "delete", "rm", "mkdir", "chmod", "tar", "zip", "unzip", "rsync", "symlink", "organize", "sort"],
      "context_keywords": ["file", "files", "folder", "folders", "dir", "directory", "directories", "downloads", "desktop", "documents"],
      "ladder": ["cli", "mcp", "app_api", "os_ax", "screen_pixel"],
      "preferred_tools": ["mv", "python3", "find", "rsync", "tool:your-files"]
    },
    "git_and_code": {
      "keywords": ["git", "commit", "rebase", "cherry-pick", "checkout", "branch", "merge", "pull request", "pytest", "cargo", "npm", "pnpm", "swift build", "ripgrep", "grep", "diff"],
      "ladder": ["cli", "mcp", "app_api", "os_ax", "screen_pixel"],
      "preferred_tools": ["git", "rg", "pytest", "cargo", "gh"]
    },
    "database_and_data": {
      "keywords": ["sql", "postgres", "psql", "sqlite", "query", "database", "schema", "migration", "csv", "json", "jq"],
      "ladder": ["mcp", "cli", "app_api", "os_ax", "screen_pixel"],
      "preferred_tools": ["tool:run-sql-in-my-database", "psql", "jq", "python3"]
    },
    "browser_and_web": {
      "keywords": ["url", "website", "webpage", "http://", "https://", "browser", "tab", "tabs", "bookmark", "dom", "fetch", "api endpoint"],
      "ladder": ["mcp", "app_api", "cli", "os_ax", "screen_pixel"],
      "preferred_tools": ["tool:read-a-page-in-a-browser", "open"]
    },
    "macos_apps": {
      "keywords": ["finder", "mail", "notes", "calendar", "reminders", "safari", "messages", "music", "spotify", "xcode", "system settings", "applescript", "osascript"],
      "ladder": ["app_api", "cli", "mcp", "os_ax", "screen_pixel"],
      "preferred_tools": ["osascript", "open", "defaults", "shortcuts"]
    },
    "canvas_and_drawing": {
      "keywords": ["draw", "sketch", "paint", "brush", "freehand", "whiteboard", "canvas", "lasso", "bezier"],
      "ladder": ["app_api", "os_ax", "screen_pixel"],
      "preferred_tools": ["os_ax", "screen_pixel"]
    },
    "general": {
      "keywords": [],
      "ladder": ["cli", "mcp", "app_api", "os_ax", "screen_pixel"],
      "preferred_tools": []
    }
  },
  "apps": {
    "com.apple.finder": { "aliases": ["finder", "Finder"], "domain": "filesystem", "ladder": ["cli", "app_api", "os_ax", "screen_pixel"] },
    "com.apple.safari": { "aliases": ["safari", "Safari"], "domain": "browser_and_web", "ladder": ["mcp", "app_api", "cli", "os_ax", "screen_pixel"] },
    "company.thebrowser.dia": { "aliases": ["dia", "Dia"], "domain": "browser_and_web", "ladder": ["mcp", "app_api", "cli", "os_ax", "screen_pixel"] },
    "com.apple.terminal": { "aliases": ["terminal", "Terminal", "iterm", "iTerm2", "ghostty", "Ghostty"], "domain": "git_and_code", "ladder": ["cli", "mcp", "app_api", "os_ax", "screen_pixel"] },
    "com.apple.mail": { "aliases": ["mail", "Mail"], "domain": "macos_apps", "ladder": ["mcp", "app_api", "os_ax", "screen_pixel"] },
    "com.apple.notes": { "aliases": ["notes", "Notes"], "domain": "macos_apps", "ladder": ["app_api", "mcp", "os_ax", "screen_pixel"] },
    "com.tinyspeck.slackmacgap": { "aliases": ["slack", "Slack"], "domain": "macos_apps", "ladder": ["mcp", "app_api", "os_ax", "screen_pixel"] },
    "com.figma.desktop": { "aliases": ["figma", "Figma"], "domain": "canvas_and_drawing", "ladder": ["mcp", "app_api", "os_ax", "screen_pixel"] }
  },
  "planner_guidance": {
    "header": "Action Execution Ladder (structured interfaces BEFORE screen pixels):",
    "structured_rule": "Prefer {selected_label} ({selected_id}) first; ordered ladder: {ordered_ids}. Use screen pixel coordinates ONLY if no structured interface exists or the structured call fails.",
    "fallback_rule": "No structured interface is available for this action ({fallback_summary}); screen fallback ({selected_id}) is authorized."
  }
}"#;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LadderBudget {
    #[serde(default = "default_max_attempts")]
    pub max_attempts: usize,
    #[serde(default = "default_max_cost_usd")]
    pub max_cost_usd: f64,
    #[serde(default = "default_max_total_ms")]
    pub max_total_ms: u64,
}

fn default_max_attempts() -> usize { 5 }
fn default_max_cost_usd() -> f64 { 0.05 }
fn default_max_total_ms() -> u64 { 15_000 }

impl Default for LadderBudget {
    fn default() -> Self {
        Self {
            max_attempts: default_max_attempts(),
            max_cost_usd: default_max_cost_usd(),
            max_total_ms: default_max_total_ms(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LadderPolicy {
    #[serde(default = "default_true")]
    pub structured_first: bool,
    #[serde(default = "default_true")]
    pub screen_only_on_fallback: bool,
    #[serde(default = "default_true")]
    pub fallback_on_structured_failure: bool,
    #[serde(default = "default_screen_rung_id")]
    pub screen_rung_id: String,
    #[serde(default = "default_true")]
    pub require_landed_proof: bool,
    #[serde(default = "default_true")]
    pub os_ax_center_click_micro_fallback: bool,
    #[serde(default)]
    pub budget: LadderBudget,
}

fn default_true() -> bool { true }
fn default_screen_rung_id() -> String { "screen_pixel".to_string() }

impl Default for LadderPolicy {
    fn default() -> Self {
        Self {
            structured_first: true,
            screen_only_on_fallback: true,
            fallback_on_structured_failure: true,
            screen_rung_id: default_screen_rung_id(),
            require_landed_proof: true,
            os_ax_center_click_micro_fallback: true,
            budget: LadderBudget::default(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RungDescriptor {
    #[serde(default)]
    pub label: String,
    #[serde(default = "default_true")]
    pub structured: bool,
    #[serde(default)]
    pub is_screen_fallback: bool,
    #[serde(default = "default_rank")]
    pub default_rank: i32,
    #[serde(default)]
    pub typical_latency_ms: u64,
    #[serde(default = "default_timeout_ms")]
    pub timeout_ms: u64,
    #[serde(default)]
    pub cost_usd: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub valid_if: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub micro_fallback: Option<String>,
    #[serde(default)]
    pub capabilities: Vec<String>,
}

fn default_rank() -> i32 { 50 }
fn default_timeout_ms() -> u64 { 8000 }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DomainDescriptor {
    #[serde(default)]
    pub patterns: Vec<String>,
    #[serde(default)]
    pub keywords: Vec<String>,
    #[serde(default)]
    pub context_keywords: Vec<String>,
    #[serde(default)]
    pub ladder: Vec<String>,
    #[serde(default)]
    pub preferred_tools: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rationale: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppDescriptor {
    #[serde(default)]
    pub aliases: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub domain: Option<String>,
    #[serde(default)]
    pub ladder: Vec<String>,
    #[serde(default)]
    pub interfaces: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct PlannerGuidance {
    #[serde(default)]
    pub header: String,
    #[serde(default)]
    pub structured_rule: String,
    #[serde(default)]
    pub fallback_rule: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LadderConfig {
    #[serde(default = "default_version")]
    pub version: String,
    #[serde(default)]
    pub policy: LadderPolicy,
    #[serde(default)]
    pub default_ladder: Vec<String>,
    #[serde(default)]
    pub rungs: BTreeMap<String, RungDescriptor>,
    #[serde(default)]
    pub domains: BTreeMap<String, DomainDescriptor>,
    #[serde(default)]
    pub apps: BTreeMap<String, AppDescriptor>,
    #[serde(default)]
    pub planner_guidance: PlannerGuidance,
}

fn default_version() -> String { "1.1.0".to_string() }

impl Default for LadderConfig {
    fn default() -> Self {
        serde_json::from_str(DEFAULT_ACTION_LADDER_JSON).expect("embedded default ladder JSON valid")
    }
}

struct CachedLadder {
    path: Option<PathBuf>,
    mtime: Option<SystemTime>,
    cfg: LadderConfig,
}

fn ladder_cache() -> &'static Mutex<Option<CachedLadder>> {
    static CACHE: OnceLock<Mutex<Option<CachedLadder>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn find_ladder_path() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("XDIVE_ACTION_LADDER_JSON") {
        let pb = PathBuf::from(p.trim());
        if pb.is_file() {
            return Some(pb);
        }
    }
    let mut roots = Vec::new();
    if let Ok(r) = std::env::var("XDIVE_REPO_ROOT") {
        if !r.trim().is_empty() {
            roots.push(PathBuf::from(r.trim()));
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        roots.push(cwd.clone());
        for a in cwd.ancestors().skip(1).take(4) {
            roots.push(a.to_path_buf());
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        for a in exe.ancestors().skip(1).take(5) {
            roots.push(a.to_path_buf());
        }
    }
    for root in roots {
        for rel in [ACTION_LADDER_REL_PATH, BUNDLE_ACTION_LADDER_REL_PATH] {
            let cand = root.join(rel);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    None
}

pub fn load_ladder_config() -> LadderConfig {
    let found = find_ladder_path();
    let mtime = found
        .as_ref()
        .and_then(|p| fs::metadata(p).ok().and_then(|m| m.modified().ok()));
    if let Ok(mut guard) = ladder_cache().lock() {
        if let Some(ref cached) = *guard {
            if cached.path == found && cached.mtime == mtime {
                return cached.cfg.clone();
            }
        }
        let cfg = found
            .as_deref()
            .and_then(load_ladder_config_from)
            .unwrap_or_default();
        *guard = Some(CachedLadder {
            path: found,
            mtime,
            cfg: cfg.clone(),
        });
        return cfg;
    }
    found
        .as_deref()
        .and_then(load_ladder_config_from)
        .unwrap_or_default()
}

pub fn load_ladder_config_from(path: &Path) -> Option<LadderConfig> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<LadderConfig>(&raw).ok()
}

// ---------------------------------------------------------------------------
// Resolution & Pattern 113 Outcome Types
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FallbackReason {
    pub rung_id: String,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LadderResolution {
    pub selected_rung_id: Option<String>,
    pub ordered_rungs: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub matched_domain: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub matched_app: Option<String>,
    pub used_fallback_to_screen: bool,
    pub preferred_tools: Vec<String>,
    pub guidance: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LandedOutcome {
    pub ok: bool,
    pub landed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub executed_rung_id: Option<String>,
    pub used_fallback_to_screen: bool,
    pub fallback_reasons: Vec<FallbackReason>,
    pub evidence: Value,
    pub attempts: Vec<AttemptReceipt>,
    pub total_ms: f64,
}

#[derive(Debug, Clone)]
pub struct RungExecResult {
    pub ok: bool,
    pub landed: bool,
    pub cost_usd: f64,
    pub evidence: Value,
    pub reason: Option<String>,
}

/// Pure-Rust zero-dependency pattern matcher for `action-execution-ladder.json`
/// domain patterns (`\b(?:a|b|c)\b.{0,80}\b(?:x|y)\b`) plus simple keywords.
fn matches_domain_pattern(pattern: &str, text_lc: &str) -> bool {
    let pat_lc = pattern.to_ascii_lowercase();
    // Split on `.{0,N}` wildcard segments so each literal/alternation group is checked in order.
    let mut groups: Vec<(Option<usize>, Vec<String>)> = Vec::new();
    let mut rest = pat_lc.as_str();
    let mut max_gap: Option<usize> = None;

    loop {
        if let Some(dot_pos) = rest.find(".{0,") {
            let before = &rest[..dot_pos];
            let alts = extract_group_alternatives(before);
            if !alts.is_empty() {
                groups.push((max_gap, alts));
            }
            let after_open = &rest[dot_pos + 4..];
            if let Some(close_pos) = after_open.find('}') {
                max_gap = after_open[..close_pos].parse::<usize>().ok();
                rest = &after_open[close_pos + 1..];
                continue;
            }
            break;
        } else {
            let alts = extract_group_alternatives(rest);
            if !alts.is_empty() {
                groups.push((max_gap, alts));
            }
            break;
        }
    }

    if groups.is_empty() {
        return false;
    }

    let mut search_from = 0usize;
    for (gap_opt, alts) in &groups {
        let mut window_end = match gap_opt {
            Some(g) => search_from.saturating_add(*g).saturating_add(48).min(text_lc.len()),
            None => text_lc.len(),
        };
        while window_end < text_lc.len() && !text_lc.is_char_boundary(window_end) {
            window_end += 1;
        }
        let slice = &text_lc[search_from..window_end];
        let mut matched_end: Option<usize> = None;
        for alt in alts {
            if let Some(pos) = find_word_boundary(slice, alt) {
                let end = search_from + pos + alt.len();
                matched_end = Some(matched_end.map_or(end, |prev| prev.min(end)));
            }
        }
        match matched_end {
            Some(e) => search_from = e,
            None => return false,
        }
    }
    true
}

fn extract_group_alternatives(chunk: &str) -> Vec<String> {
    let mut s = chunk.replace("\\b", "");
    s = s.replace("\\s+", " ");
    s = s.replace("\\s*", " ");
    // Strip outer `(?:...)`
    let mut out = Vec::new();
    let mut rem = s.as_str();
    while let Some(start) = rem.find("(?:") {
        let inner = &rem[start + 3..];
        let mut depth = 1usize;
        let mut end = inner.len();
        for (i, ch) in inner.char_indices() {
            if ch == '(' {
                depth += 1;
            } else if ch == ')' {
                depth -= 1;
                if depth == 0 {
                    end = i;
                    break;
                }
            }
        }
        let body = &inner[..end];
        for alt in body.split('|') {
            let cleaned = alt
                .replace("(?:of)?", "")
                .replace("(?:the)?", "")
                .replace('?', "")
                .replace('(', "")
                .replace(')', "")
                .trim()
                .to_string();
            if !cleaned.is_empty() {
                out.push(cleaned);
            }
        }
        if end < inner.len() {
            rem = &inner[end + 1..];
        } else {
            break;
        }
    }
    if out.is_empty() {
        let cleaned = s
            .replace('(', "")
            .replace(')', "")
            .replace('?', "")
            .trim()
            .to_string();
        if !cleaned.is_empty() {
            out.push(cleaned);
        }
    }
    out
}

fn find_word_boundary(haystack: &str, needle: &str) -> Option<usize> {
    if needle.is_empty() {
        return None;
    }
    let mut start = 0usize;
    while let Some(rel) = haystack[start..].find(needle) {
        let pos = start + rel;
        let end = pos + needle.len();
        let left_ok = pos == 0
            || !haystack[..pos]
                .chars()
                .next_back()
                .map(|c| c.is_alphanumeric() || c == '_')
                .unwrap_or(false);
        let right_ok = end == haystack.len()
            || !haystack[end..]
                .chars()
                .next()
                .map(|c| c.is_alphanumeric() || c == '_')
                .unwrap_or(false);
        if left_ok && right_ok {
            return Some(pos);
        }
        start = pos + needle.chars().next().map(|c| c.len_utf8()).unwrap_or(1);
    }
    None
}

fn rung_is_screen(config: &LadderConfig, rung_id: &str) -> bool {
    if rung_id == config.policy.screen_rung_id {
        return true;
    }
    config
        .rungs
        .get(rung_id)
        .map(|r| r.is_screen_fallback || !r.structured)
        .unwrap_or(false)
}

/// Resolve the ordered `V68` action execution ladder for `(task, app, domain, available, extra_rungs)`.
pub fn resolve_ladder(
    config: &LadderConfig,
    task: &str,
    app: Option<&str>,
    explicit_domain: Option<&str>,
    available_interfaces: Option<&[String]>,
    extra_rungs: &[String],
) -> LadderResolution {
    let task_lc = task.to_ascii_lowercase();
    let app_lc = app.map(|s| s.trim().to_ascii_lowercase()).filter(|s| !s.is_empty());

    // 1. Match app override by bundle ID or alias
    let matched_app_entry = app_lc.as_deref().and_then(|q| {
        config.apps.iter().find(|(bundle_id, desc)| {
            bundle_id.eq_ignore_ascii_case(q)
                || desc.aliases.iter().any(|a| a.eq_ignore_ascii_case(q))
        })
    });

    // 2. Determine domain (explicit -> app -> pattern/keyword score -> "general")
    let matched_domain_id = explicit_domain
        .map(|s| s.trim().to_string())
        .filter(|s| config.domains.contains_key(s))
        .or_else(|| {
            matched_app_entry
                .and_then(|(_, desc)| desc.domain.clone())
                .filter(|d| config.domains.contains_key(d))
        })
        .or_else(|| {
            let mut best: Option<(String, usize)> = None;
            for (dom_id, desc) in &config.domains {
                if dom_id == "general" {
                    continue;
                }
                let mut score = 0usize;
                for pat in &desc.patterns {
                    if matches_domain_pattern(pat, &task_lc) {
                        score += 2;
                    }
                }
                if !desc.keywords.is_empty() {
                    let kw_hits = desc
                        .keywords
                        .iter()
                        .filter(|kw| find_word_boundary(&task_lc, &kw.to_ascii_lowercase()).is_some())
                        .count();
                    let ctx_ok = desc.context_keywords.is_empty()
                        || desc.context_keywords.iter().any(|ck| {
                            find_word_boundary(&task_lc, &ck.to_ascii_lowercase()).is_some()
                        });
                    if kw_hits > 0 && ctx_ok {
                        score += kw_hits;
                    }
                }
                if score > 0 && best.as_ref().map(|(_, b)| score > *b).unwrap_or(true) {
                    best = Some((dom_id.clone(), score));
                }
            }
            best.map(|(id, _)| id)
        })
        .unwrap_or_else(|| "general".to_string());

    // 3. Base ladder order: app override -> domain -> default_ladder
    let mut ladder: Vec<String> = if let Some((_, app_desc)) = matched_app_entry {
        if !app_desc.ladder.is_empty() {
            app_desc.ladder.clone()
        } else {
            config
                .domains
                .get(&matched_domain_id)
                .map(|d| d.ladder.clone())
                .filter(|l| !l.is_empty())
                .unwrap_or_else(|| config.default_ladder.clone())
        }
    } else {
        config
            .domains
            .get(&matched_domain_id)
            .map(|d| d.ladder.clone())
            .filter(|l| !l.is_empty())
            .unwrap_or_else(|| config.default_ladder.clone())
    };

    // 4. Inject extra/custom open-DATA rungs (e.g. "cdp") before screen_pixel!
    let mut seen: HashSet<String> = ladder.iter().cloned().collect();
    for extra in extra_rungs {
        let trimmed = extra.trim();
        if trimmed.is_empty() || seen.contains(trimmed) {
            continue;
        }
        seen.insert(trimmed.to_string());
        if let Some(screen_pos) = ladder
            .iter()
            .position(|id| rung_is_screen(config, id))
        {
            ladder.insert(screen_pos, trimmed.to_string());
        } else {
            ladder.push(trimmed.to_string());
        }
    }

    // 5. Enforce structured_first invariant: sort `(is_screen_fallback as u8, original_index)`
    if config.policy.structured_first {
        let mut indexed: Vec<(usize, String)> = ladder.into_iter().enumerate().collect();
        indexed.sort_by_key(|(idx, id)| (rung_is_screen(config, id) as u8, *idx));
        ladder = indexed.into_iter().map(|(_, id)| id).collect();
    }

    // 6. Filter by available_interfaces if caller declared them
    if let Some(avail) = available_interfaces {
        let allow: HashSet<String> = avail.iter().map(|s| s.trim().to_ascii_lowercase()).collect();
        ladder.retain(|id| allow.contains(&id.to_ascii_lowercase()));
    }

    let selected = ladder.first().cloned();
    let used_fallback_to_screen = selected
        .as_deref()
        .map(|s| rung_is_screen(config, s))
        .unwrap_or(false);
    let preferred_tools = config
        .domains
        .get(&matched_domain_id)
        .map(|d| d.preferred_tools.clone())
        .unwrap_or_default();

    let ordered_ids = ladder.join(" -> ");
    let selected_id = selected.as_deref().unwrap_or("none");
    let selected_label = config
        .rungs
        .get(selected_id)
        .map(|r| r.label.as_str())
        .unwrap_or(selected_id);
    let guidance = if used_fallback_to_screen {
        config
            .planner_guidance
            .fallback_rule
            .replace("{selected_id}", selected_id)
            .replace("{fallback_summary}", "no structured rung available")
    } else {
        config
            .planner_guidance
            .structured_rule
            .replace("{selected_label}", selected_label)
            .replace("{selected_id}", selected_id)
            .replace("{ordered_ids}", &ordered_ids)
    };

    LadderResolution {
        selected_rung_id: selected,
        ordered_rungs: ladder,
        matched_domain: Some(matched_domain_id),
        matched_app: matched_app_entry.map(|(id, _)| id.clone()),
        used_fallback_to_screen,
        preferred_tools,
        guidance,
    }
}

/// Pattern 110 + Pattern 113 waterfall execution over a resolved `V68` ladder.
pub fn execute_with_ladder<F>(
    resolution: &LadderResolution,
    config: &LadderConfig,
    mut run_rung: F,
) -> LandedOutcome
where
    F: FnMut(&str) -> RungExecResult,
{
    let start = Instant::now();
    let mut attempts: Vec<AttemptReceipt> = Vec::new();
    let mut fallback_reasons: Vec<FallbackReason> = Vec::new();
    let mut spent_cost = 0.0f64;

    for rung_id in &resolution.ordered_rungs {
        if attempts.len() >= config.policy.budget.max_attempts {
            fallback_reasons.push(FallbackReason {
                rung_id: rung_id.clone(),
                reason: "budget_max_attempts_exceeded".to_string(),
            });
            break;
        }
        if spent_cost >= config.policy.budget.max_cost_usd {
            fallback_reasons.push(FallbackReason {
                rung_id: rung_id.clone(),
                reason: "budget_max_cost_exceeded".to_string(),
            });
            break;
        }
        if start.elapsed().as_millis() as u64 >= config.policy.budget.max_total_ms {
            fallback_reasons.push(FallbackReason {
                rung_id: rung_id.clone(),
                reason: "budget_max_total_ms_exceeded".to_string(),
            });
            break;
        }

        let is_screen = rung_is_screen(config, rung_id);
        let t0 = Instant::now();
        let res = run_rung(rung_id);
        let dur_ms = t0.elapsed().as_secs_f64() * 1000.0;
        spent_cost += res.cost_usd;

        let effective_landed = if config.policy.require_landed_proof {
            res.ok && res.landed
        } else {
            res.ok
        };

        attempts.push(AttemptReceipt {
            tier_or_rung: rung_id.clone(),
            structured: !is_screen,
            ok: effective_landed,
            duration_ms: dur_ms,
            cost_usd: res.cost_usd,
            reason: if effective_landed {
                None
            } else {
                res.reason.clone().or_else(|| Some("not_landed".to_string()))
            },
        });

        if effective_landed {
            return LandedOutcome {
                ok: true,
                landed: true,
                executed_rung_id: Some(rung_id.clone()),
                used_fallback_to_screen: is_screen,
                fallback_reasons,
                evidence: res.evidence,
                attempts,
                total_ms: start.elapsed().as_secs_f64() * 1000.0,
            };
        }

        let reason = res
            .reason
            .unwrap_or_else(|| "rung_did_not_land".to_string());
        fallback_reasons.push(FallbackReason {
            rung_id: rung_id.clone(),
            reason,
        });

        if !config.policy.fallback_on_structured_failure {
            break;
        }
    }

    LandedOutcome {
        ok: false,
        landed: false,
        executed_rung_id: None,
        used_fallback_to_screen: resolution.used_fallback_to_screen,
        fallback_reasons,
        evidence: json!({ "source": "ladder_exhausted" }),
        attempts,
        total_ms: start.elapsed().as_secs_f64() * 1000.0,
    }
}

/// Cheap `os_ax` bounding-box center-click micro-fallback before escalating to a VLM grounder.
pub fn try_os_ax_with_center_click_fallback<P, C>(
    ax_bbox: Option<(i32, i32, i32, i32)>,
    allow_micro_fallback: bool,
    mut run_ax_press: P,
    mut run_center_click: C,
) -> RungExecResult
where
    P: FnMut() -> RungExecResult,
    C: FnMut(i32, i32) -> RungExecResult,
{
    let ax_res = run_ax_press();
    if ax_res.ok && ax_res.landed {
        return ax_res;
    }
    if allow_micro_fallback {
        if let Some((x, y, w, h)) = ax_bbox {
            if w > 0 && h > 0 {
                let cx = x + w / 2;
                let cy = y + h / 2;
                let mut click_res = run_center_click(cx, cy);
                if click_res.evidence.is_object() {
                    click_res.evidence["micro_fallback"] = json!("ax_bbox_center_click");
                    click_res.evidence["center"] = json!([cx, cy]);
                }
                return click_res;
            }
        }
    }
    ax_res
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test14_open_data_v68_ladder_custom_cdp_and_budget_cap() {
        let mut cfg = LadderConfig::default();
        // Inject custom rung "cdp" in DATA without Rust code change
        cfg.rungs.insert(
            "cdp".to_string(),
            RungDescriptor {
                label: "Chrome DevTools Protocol".to_string(),
                structured: true,
                is_screen_fallback: false,
                default_rank: 25,
                typical_latency_ms: 10,
                timeout_ms: 5000,
                cost_usd: 0.0,
                valid_if: Some("dom_node_updated".to_string()),
                micro_fallback: None,
                capabilities: vec!["dom_click".to_string()],
            },
        );

        let res = resolve_ladder(
            &cfg,
            "open tab in browser",
            Some("Safari"),
            None,
            None,
            &["cdp".to_string()],
        );
        let cdp_idx = res.ordered_rungs.iter().position(|r| r == "cdp").unwrap();
        let screen_idx = res.ordered_rungs.iter().position(|r| r == "screen_pixel").unwrap();
        assert!(cdp_idx < screen_idx, "structured_first must keep cdp ahead of screen_pixel");

        // File task resolves to cli first, never screen_pixel
        let fs_res = resolve_ladder(&cfg, "rename 20 files in folder", None, None, None, &[]);
        assert_eq!(fs_res.selected_rung_id.as_deref(), Some("cli"));
        assert!(!fs_res.used_fallback_to_screen);

        // Simulate cli timeout + mcp landed:false + os_ax landed:true
        let sim_res = resolve_ladder(
            &cfg,
            "run action",
            None,
            Some("general"),
            Some(&["cli".into(), "mcp".into(), "os_ax".into(), "screen_pixel".into()]),
            &[],
        );
        let out = execute_with_ladder(&sim_res, &cfg, |rung| match rung {
            "cli" => RungExecResult {
                ok: false,
                landed: false,
                cost_usd: 0.0,
                evidence: json!({}),
                reason: Some("timeout".to_string()),
            },
            "mcp" => RungExecResult {
                ok: true,
                landed: false,
                cost_usd: 0.0,
                evidence: json!({}),
                reason: Some("postcondition_failed".to_string()),
            },
            "os_ax" => RungExecResult {
                ok: true,
                landed: true,
                cost_usd: 0.0,
                evidence: json!({ "source": "ax_delta" }),
                reason: None,
            },
            _ => panic!("screen_pixel must not run after os_ax landed"),
        });
        assert!(out.ok && out.landed);
        assert_eq!(out.executed_rung_id.as_deref(), Some("os_ax"));
        assert!(!out.used_fallback_to_screen);
        assert_eq!(out.attempts.len(), 3);
        assert_eq!(out.fallback_reasons.len(), 2);

        // Budget max_attempts: 2 stops BEFORE os_ax
        let mut capped_cfg = cfg.clone();
        capped_cfg.policy.budget.max_attempts = 2;
        let capped_out = execute_with_ladder(&sim_res, &capped_cfg, |rung| match rung {
            "cli" | "mcp" => RungExecResult {
                ok: false,
                landed: false,
                cost_usd: 0.0,
                evidence: json!({}),
                reason: Some("failed".to_string()),
            },
            "os_ax" => panic!("budget max_attempts=2 must stop before os_ax"),
            _ => unreachable!(),
        });
        assert!(!capped_out.landed);
        assert_eq!(capped_out.attempts.len(), 2);
    }

    #[test]
    fn test17_pattern_113_false_done_prevention_and_center_click_micro_fallback() {
        let cfg = LadderConfig::default();
        let res = resolve_ladder(&cfg, "click button", None, None, Some(&["os_ax".into()]), &[]);
        // AXPress returns ok:true with landed:false -> MUST NOT report landed:true!
        let out = execute_with_ladder(&res, &cfg, |_| RungExecResult {
            ok: true,
            landed: false,
            cost_usd: 0.0,
            evidence: json!({ "source": "ax_press", "ax_delta_empty": true }),
            reason: Some("expected_text missing: Published".to_string()),
        });
        assert!(!out.ok);
        assert!(!out.landed);
        assert!(out.executed_rung_id.is_none());

        // os_ax micro-fallback clicks bbox center before escalating to VLM
        let micro = try_os_ax_with_center_click_fallback(
            Some((100, 200, 80, 40)),
            true,
            || RungExecResult {
                ok: true,
                landed: false,
                cost_usd: 0.0,
                evidence: json!({}),
                reason: Some("ax_press_ignored".to_string()),
            },
            |cx, cy| {
                assert_eq!((cx, cy), (140, 220));
                RungExecResult {
                    ok: true,
                    landed: true,
                    cost_usd: 0.0,
                    evidence: json!({ "source": "frame_diff" }),
                    reason: None,
                }
            },
        );
        assert!(micro.landed);
        assert_eq!(micro.evidence["micro_fallback"], "ax_bbox_center_click");
    }

    #[test]
    fn hostile_multibyte_utf8_in_pattern_window_never_panics() {
        let text = format!("prefix {} 🚀🚀🚀 ———— {} suffix", "αβγδεζηθικλμνξοπ", "🎯🔥✨🎉🎊");
        // Gap=20 places window_end directly inside multi-byte UTF-8 sequence; must NOT panic.
        assert!(!matches_domain_pattern(r"(?:prefix).{0,20}(?:suffix)", &text));
        assert!(matches_domain_pattern(r"(?:prefix).{0,60}(?:suffix)", &text));
        let cfg = load_ladder_config();
        let res = resolve_ladder(&cfg, &text, None, None, None, &[]);
        assert!(!res.ordered_rungs.is_empty());
    }
}
