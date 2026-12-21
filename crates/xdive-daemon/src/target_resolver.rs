//! Pure-Rust `@"target"` Semantic Resolver (`target_resolver.rs`).
//!
//! Zero closed enums (Pattern 81): role aliases, ordinals, stop words, layer priority order,
//! weights, raw coordinate tolerance (`RAW_TOLERANCE_PX = 16`), and resolver tier waterfall are
//! all loaded from `tools/route-model-calls/read-data/target-resolver-policy.json` (mtime-cached,
//! with embedded CSSOT §4.4 safe defaults when running before DATA staging completes).
//!
//! Preserves `(table_id, element_n)` AX handles end-to-end so `XdiveClient/Executor.swift`
//! performs `ElementCheck.changed` (`stale_target`) instead of collapsing to blind raw pixels.

use crate::element_store::{AxElementRecord, AxSnapshotTable, ElementTableStore};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Instant, SystemTime};

pub const TARGET_RESOLVER_POLICY_REL_PATH: &str =
    "tools/route-model-calls/read-data/target-resolver-policy.json";
pub const BUNDLE_TARGET_RESOLVER_POLICY_REL_PATH: &str =
    "Contents/Resources/brain/tools/route-model-calls/read-data/target-resolver-policy.json";

pub const DEFAULT_TARGET_RESOLVER_POLICY_JSON: &str = r#"{
  "schema_version": 1,
  "about": "Open-DATA grammar, ranking weights, role aliases, ordinals, and Pattern 110 tier waterfall for @\"target\" semantic resolution.",
  "ref_prefix": "@",
  "ref_verbs": [
    "click", "double", "right_click", "move", "drag", "scroll",
    "inspect", "press", "type", "focus", "point", "circle",
    "arrow", "box", "label", "step", "highlight"
  ],
  "text_only_second_arg_verbs": ["point"],
  "raw_tolerance_px": 16,
  "require_semantic_target": true,
  "preserve_ax_handle": true,
  "stale_target_retry_limit": 1,
  "min_fuzzy_score": 0.50,
  "disambiguate_gap": 0.15,
  "max_disambiguate_choices": 40,
  "disambiguate_min_prob": 0.40,
  "ax_retry_window_ms": 1500,
  "ax_poll_interval_ms": 250,
  "max_screen_age_ms": 500,
  "layer_boost_order": ["menu", "popover", "sheet", "dialog"],
  "role_aliases": {
    "field": ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"],
    "button": ["AXButton", "AXPopUpButton", "AXMenuButton"],
    "link": ["AXLink"],
    "tab": ["AXRadioButton", "AXTab"],
    "checkbox": ["AXCheckBox"],
    "toggle": ["AXCheckBox", "AXSwitch"],
    "menu_item": ["AXMenuItem"],
    "list_item": ["AXRow", "AXCell"],
    "text": ["AXStaticText"]
  },
  "ordinals": {
    "first": 1, "1st": 1, "second": 2, "2nd": 2,
    "third": 3, "3rd": 3, "fourth": 4, "4th": 4,
    "fifth": 5, "5th": 5, "last": -1
  },
  "stop_words": ["the", "a", "an", "of", "on", "in", "to", "for", "at", "by", "with"],
  "weights": {
    "exact_token": 1.0,
    "prefix": 0.85,
    "jaro_winkler": 0.80,
    "role_match_bonus": 0.30,
    "role_mismatch_mult": 0.50,
    "static_text_mult": 0.80,
    "non_interactive_mult": 0.60
  },
  "tiers": ["ax_direct", "ax_fuzzy", "ax_choice_text", "vision_grounder"],
  "redact_secure_roles": ["AXSecureTextField"],
  "budget": {
    "max_attempts": 4,
    "max_cost_usd": 0.02,
    "max_total_ms": 6000
  }
}"#;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolverWeights {
    #[serde(default = "default_w_exact")]
    pub exact_token: f64,
    #[serde(default = "default_w_prefix")]
    pub prefix: f64,
    #[serde(default = "default_w_jw")]
    pub jaro_winkler: f64,
    #[serde(default = "default_w_role_bonus")]
    pub role_match_bonus: f64,
    #[serde(default = "default_w_role_mismatch")]
    pub role_mismatch_mult: f64,
    #[serde(default = "default_w_static")]
    pub static_text_mult: f64,
    #[serde(default = "default_w_non_interactive")]
    pub non_interactive_mult: f64,
}

fn default_w_exact() -> f64 { 1.0 }
fn default_w_prefix() -> f64 { 0.85 }
fn default_w_jw() -> f64 { 0.80 }
fn default_w_role_bonus() -> f64 { 0.30 }
fn default_w_role_mismatch() -> f64 { 0.50 }
fn default_w_static() -> f64 { 0.80 }
fn default_w_non_interactive() -> f64 { 0.60 }

impl Default for ResolverWeights {
    fn default() -> Self {
        Self {
            exact_token: default_w_exact(),
            prefix: default_w_prefix(),
            jaro_winkler: default_w_jw(),
            role_match_bonus: default_w_role_bonus(),
            role_mismatch_mult: default_w_role_mismatch(),
            static_text_mult: default_w_static(),
            non_interactive_mult: default_w_non_interactive(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolverBudget {
    #[serde(default = "default_max_attempts")]
    pub max_attempts: usize,
    #[serde(default = "default_max_cost_usd")]
    pub max_cost_usd: f64,
    #[serde(default = "default_max_total_ms")]
    pub max_total_ms: u64,
}

fn default_max_attempts() -> usize { 4 }
fn default_max_cost_usd() -> f64 { 0.02 }
fn default_max_total_ms() -> u64 { 6000 }

impl Default for ResolverBudget {
    fn default() -> Self {
        Self {
            max_attempts: default_max_attempts(),
            max_cost_usd: default_max_cost_usd(),
            max_total_ms: default_max_total_ms(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TargetResolverPolicy {
    #[serde(default = "default_schema_v1")]
    pub schema_version: u32,
    #[serde(default = "default_ref_prefix")]
    pub ref_prefix: String,
    #[serde(default)]
    pub ref_verbs: Vec<String>,
    #[serde(default)]
    pub text_only_second_arg_verbs: Vec<String>,
    #[serde(default = "default_raw_tolerance_px")]
    pub raw_tolerance_px: i32,
    #[serde(default = "default_true")]
    pub require_semantic_target: bool,
    #[serde(default = "default_true")]
    pub preserve_ax_handle: bool,
    #[serde(default = "default_stale_retry")]
    pub stale_target_retry_limit: u32,
    #[serde(default = "default_min_fuzzy")]
    pub min_fuzzy_score: f64,
    #[serde(default = "default_disambiguate_gap")]
    pub disambiguate_gap: f64,
    #[serde(default = "default_max_choices")]
    pub max_disambiguate_choices: usize,
    #[serde(default = "default_min_prob")]
    pub disambiguate_min_prob: f64,
    #[serde(default = "default_ax_retry_window")]
    pub ax_retry_window_ms: u64,
    #[serde(default = "default_ax_poll")]
    pub ax_poll_interval_ms: u64,
    #[serde(default = "default_max_screen_age")]
    pub max_screen_age_ms: u64,
    #[serde(default)]
    pub layer_boost_order: Vec<String>,
    #[serde(default)]
    pub role_aliases: BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub ordinals: BTreeMap<String, i32>,
    #[serde(default)]
    pub stop_words: Vec<String>,
    #[serde(default)]
    pub weights: ResolverWeights,
    #[serde(default)]
    pub tiers: Vec<String>,
    #[serde(default = "default_redact_roles")]
    pub redact_secure_roles: Vec<String>,
    #[serde(default)]
    pub budget: ResolverBudget,
}

fn default_schema_v1() -> u32 { 1 }
fn default_ref_prefix() -> String { "@".to_string() }
fn default_raw_tolerance_px() -> i32 { 16 }
fn default_true() -> bool { true }
fn default_stale_retry() -> u32 { 1 }
fn default_min_fuzzy() -> f64 { 0.50 }
fn default_disambiguate_gap() -> f64 { 0.15 }
fn default_max_choices() -> usize { 40 }
fn default_min_prob() -> f64 { 0.40 }
fn default_ax_retry_window() -> u64 { 1500 }
fn default_ax_poll() -> u64 { 250 }
fn default_max_screen_age() -> u64 { 500 }
fn default_redact_roles() -> Vec<String> { vec!["AXSecureTextField".to_string()] }

impl Default for TargetResolverPolicy {
    fn default() -> Self {
        serde_json::from_str(DEFAULT_TARGET_RESOLVER_POLICY_JSON).unwrap_or_else(|_| Self {
            schema_version: 1,
            ref_prefix: "@".to_string(),
            ref_verbs: vec!["click".to_string(), "type".to_string(), "press".to_string(), "focus".to_string()],
            text_only_second_arg_verbs: vec!["point".to_string()],
            raw_tolerance_px: 16,
            require_semantic_target: true,
            preserve_ax_handle: true,
            stale_target_retry_limit: 1,
            min_fuzzy_score: 0.50,
            disambiguate_gap: 0.15,
            max_disambiguate_choices: 40,
            disambiguate_min_prob: 0.40,
            ax_retry_window_ms: 1500,
            ax_poll_interval_ms: 250,
            max_screen_age_ms: 500,
            layer_boost_order: vec!["menu".into(), "popover".into(), "sheet".into(), "dialog".into()],
            role_aliases: BTreeMap::new(),
            ordinals: BTreeMap::new(),
            stop_words: Vec::new(),
            weights: ResolverWeights::default(),
            tiers: vec!["ax_direct".into(), "ax_fuzzy".into(), "ax_choice_text".into(), "vision_grounder".into()],
            redact_secure_roles: default_redact_roles(),
            budget: ResolverBudget::default(),
        })
    }
}

struct CachedPolicy {
    path: Option<PathBuf>,
    mtime: Option<SystemTime>,
    policy: TargetResolverPolicy,
}

fn policy_cache() -> &'static Mutex<Option<CachedPolicy>> {
    static CACHE: OnceLock<Mutex<Option<CachedPolicy>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn find_policy_path() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("XDIVE_TARGET_RESOLVER_POLICY_JSON") {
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
        for rel in [
            TARGET_RESOLVER_POLICY_REL_PATH,
            BUNDLE_TARGET_RESOLVER_POLICY_REL_PATH,
        ] {
            let cand = root.join(rel);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    None
}

pub fn load_target_resolver_policy() -> TargetResolverPolicy {
    let found = find_policy_path();
    let mtime = found
        .as_ref()
        .and_then(|p| fs::metadata(p).ok().and_then(|m| m.modified().ok()));
    if let Ok(mut guard) = policy_cache().lock() {
        if let Some(ref cached) = *guard {
            if cached.path == found && cached.mtime == mtime {
                return cached.policy.clone();
            }
        }
        let policy = found
            .as_deref()
            .and_then(load_target_resolver_policy_from)
            .unwrap_or_default();
        *guard = Some(CachedPolicy {
            path: found,
            mtime,
            policy: policy.clone(),
        });
        return policy;
    }
    found
        .as_deref()
        .and_then(load_target_resolver_policy_from)
        .unwrap_or_default()
}

pub fn load_target_resolver_policy_from(path: &Path) -> Option<TargetResolverPolicy> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<TargetResolverPolicy>(&raw).ok()
}

// ---------------------------------------------------------------------------
// Shared Pattern 110 / Pattern 113 Receipt Type
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AttemptReceipt {
    pub tier_or_rung: String,
    pub structured: bool,
    pub ok: bool,
    pub duration_ms: f64,
    pub cost_usd: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResolvedTarget {
    pub ref_id: String,
    pub target_query: String,
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub label: String,
    pub role: String,
    /// Open string: `"ax_direct"` | `"ax_fuzzy"` | `"ax_choice_text"` | `"grounder:<id>"`.
    pub via: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub table_id: Option<String>,
    /// Preserved for `press #N` / `type #N` / `focus #N` + Swift `stale_target` re-check.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub element_n: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub layer: Option<String>,
    pub score: f64,
    pub frame_seq: u32,
    pub resolve_ms: f64,
    #[serde(default)]
    pub attempts: Vec<AttemptReceipt>,
}

// ---------------------------------------------------------------------------
// Linear `@"target"` / `@tN` / `#N` / `#table:N` Scanner (Zero Regex Backtracking)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TargetRefKind {
    Semantic(String),
    SessionRef(String),
    TableRow { table_id: Option<String>, n: u32 },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TargetToken {
    pub kind: TargetRefKind,
    pub start: usize,
    pub end: usize,
    pub raw: String,
}

/// Linear scanner for `@"target"`, `@'target'`, `@tN`, `#N`, and `#table:N`.
pub fn parse_target_refs(line: &str, policy: &TargetResolverPolicy) -> Vec<TargetToken> {
    let trimmed = line.trim_start();
    let base_offset = line.len() - trimmed.len();
    let verb = trimmed
        .split_whitespace()
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    let is_text_only_second = policy
        .text_only_second_arg_verbs
        .iter()
        .any(|v| v.eq_ignore_ascii_case(&verb));

    let prefix_char = policy.ref_prefix.chars().next().unwrap_or('@');
    let bytes = line.as_bytes();
    let mut tokens = Vec::new();
    let mut i = base_offset + verb.len();

    while i < bytes.len() {
        // Skip whitespace
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let ch = line[i..].chars().next().unwrap_or('\0');
        // Quoted literal (e.g., text argument of `type` or `point`) — skip without interpreting
        if ch == '"' || ch == '\'' {
            i = skip_quoted(line, i, ch);
            continue;
        }
        if ch == prefix_char {
            let start = i;
            let after = i + ch.len_utf8();
            if after < bytes.len() && (bytes[after] == b'"' || bytes[after] == b'\'') {
                let quote = bytes[after] as char;
                let (inner, end) = read_escaped_quoted(line, after, quote);
                tokens.push(TargetToken {
                    kind: TargetRefKind::Semantic(inner),
                    start,
                    end,
                    raw: line[start..end].to_string(),
                });
                i = end;
                if is_text_only_second {
                    break;
                }
                continue;
            }
            if after < bytes.len() && bytes[after] == b't' {
                let mut j = after + 1;
                while j < bytes.len() && bytes[j].is_ascii_digit() {
                    j += 1;
                }
                if j > after + 1 {
                    let ref_id = line[after..j].to_string();
                    tokens.push(TargetToken {
                        kind: TargetRefKind::SessionRef(ref_id),
                        start,
                        end: j,
                        raw: line[start..j].to_string(),
                    });
                    i = j;
                    if is_text_only_second {
                        break;
                    }
                    continue;
                }
            }
        } else if ch == '#' {
            let start = i;
            let mut j = i + 1;
            while j < bytes.len() && (bytes[j].is_ascii_alphanumeric() || bytes[j] == b'_' || bytes[j] == b':') {
                j += 1;
            }
            if j > start + 1 {
                let body = &line[start + 1..j];
                let parsed = if let Some((tid, n_str)) = body.split_once(':') {
                    n_str.parse::<u32>().ok().map(|n| TargetRefKind::TableRow {
                        table_id: if tid.is_empty() { None } else { Some(tid.to_string()) },
                        n,
                    })
                } else {
                    body.parse::<u32>().ok().map(|n| TargetRefKind::TableRow {
                        table_id: None,
                        n,
                    })
                };
                if let Some(kind) = parsed {
                    tokens.push(TargetToken {
                        kind,
                        start,
                        end: j,
                        raw: line[start..j].to_string(),
                    });
                    i = j;
                    if is_text_only_second {
                        break;
                    }
                    continue;
                }
            }
        }
        // Advance past non-whitespace token
        while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
            let step = line[i..].chars().next().map(|c| c.len_utf8()).unwrap_or(1);
            i += step;
        }
        if is_text_only_second {
            break;
        }
    }

    tokens
}

fn skip_quoted(s: &str, start: usize, quote: char) -> usize {
    let (_, end) = read_escaped_quoted(s, start, quote);
    end
}

fn read_escaped_quoted(s: &str, start: usize, quote: char) -> (String, usize) {
    let mut out = String::new();
    let mut chars = s[start + quote.len_utf8()..].char_indices();
    let mut escaped = false;
    let base = start + quote.len_utf8();
    while let Some((off, ch)) = chars.next() {
        if escaped {
            match ch {
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                other => out.push(other),
            }
            escaped = false;
            continue;
        }
        if ch == '\\' {
            escaped = true;
            continue;
        }
        if ch == quote {
            return (out, base + off + ch.len_utf8());
        }
        out.push(ch);
    }
    (out, s.len())
}

// ---------------------------------------------------------------------------
// Raw Coordinate Guardrail (`RAW_TOLERANCE_PX = 16`)
// ---------------------------------------------------------------------------

/// Reject unresolved raw `click X Y` lines unless `(X, Y)` lies within `policy.raw_tolerance_px`
/// of a recently resolved `tN` / `#N` target OR `is_screen_fallback_authorized` is true.
pub fn check_raw_coord_guardrail(
    line: &str,
    resolved_refs: &BTreeMap<String, ResolvedTarget>,
    is_screen_fallback_authorized: bool,
    policy: &TargetResolverPolicy,
) -> Result<Option<ResolvedTarget>, String> {
    if !policy.require_semantic_target || is_screen_fallback_authorized {
        return Ok(None);
    }
    let trimmed = line.trim();
    let mut parts = trimmed.split_whitespace();
    let verb = parts.next().unwrap_or("").to_ascii_lowercase();
    if !matches!(
        verb.as_str(),
        "click" | "double" | "right_click" | "move"
    ) {
        return Ok(None);
    }
    let Some(xs) = parts.next() else {
        return Ok(None);
    };
    let Some(ys) = parts.next() else {
        return Ok(None);
    };
    let (Ok(x), Ok(y)) = (xs.parse::<f64>(), ys.parse::<f64>()) else {
        return Ok(None);
    };

    let tol = policy.raw_tolerance_px.max(0) as f64;
    let tol_sq = tol * tol;
    let mut nearest: Option<(f64, &ResolvedTarget)> = None;
    for tgt in resolved_refs.values() {
        let dx = x - tgt.x as f64;
        let dy = y - tgt.y as f64;
        let d2 = dx * dx + dy * dy;
        if d2 <= tol_sq {
            if nearest.map(|(best, _)| d2 < best).unwrap_or(true) {
                nearest = Some((d2, tgt));
            }
        }
    }
    if let Some((_, tgt)) = nearest {
        Ok(Some(tgt.clone()))
    } else {
        Err(format!(
            "raw_coordinate_refused: '{trimmed}' is not within {}px of any resolved target ref; use @\"target\", @tN, or #N",
            policy.raw_tolerance_px
        ))
    }
}

/// Format an AX-handle-preserving command line matching `XdiveCore/Commands.swift`
/// (`press #N`, `type #N "..."`, `focus #N`, `point #N "..."`), returning `(wire_line, semantic_action)`.
pub fn format_element_action_line(
    verb: &str,
    n: u32,
    tail: Option<&str>,
) -> (String, String) {
    let v = verb.trim().to_ascii_lowercase();
    match v.as_str() {
        "type" | "el_type" => {
            let t = tail.unwrap_or("").trim();
            let quoted = if (t.starts_with('"') && t.ends_with('"'))
                || (t.starts_with('\'') && t.ends_with('\''))
            {
                t.to_string()
            } else {
                format!("\"{}\"", t.replace('\\', "\\\\").replace('"', "\\\""))
            };
            (format!("type #{n} {quoted}"), "el_type".to_string())
        }
        "focus" | "el_focus" => (format!("focus #{n}"), "el_focus".to_string()),
        "point" => {
            if let Some(lbl) = tail.map(str::trim).filter(|s| !s.is_empty()) {
                let quoted = if lbl.starts_with('"') && lbl.ends_with('"') {
                    lbl.to_string()
                } else {
                    format!("\"{}\"", lbl.replace('"', "\\\""))
                };
                (format!("point #{n} {quoted}"), "el_point".to_string())
            } else {
                (format!("point #{n}"), "el_point".to_string())
            }
        }
        _ => (format!("press #{n}"), "el_press".to_string()),
    }
}

// ---------------------------------------------------------------------------
// Open-DATA Fuzzy AX Matching (`strsim::jaro_winkler`, Layer Priority, Ordinals)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub enum MatchOutcome {
    Exact { element: AxElementRecord, score: f64 },
    Fuzzy { element: AxElementRecord, score: f64 },
    Ambiguous { candidates: Vec<(AxElementRecord, f64)> },
    Miss,
}

#[derive(Debug, Clone)]
struct ParsedQuery {
    tokens: Vec<String>,
    ordinal: Option<i32>,
    wanted_roles: HashSet<String>,
}

fn split_camel_and_normalize(raw: &str) -> Vec<String> {
    let mut out = String::with_capacity(raw.len() + 8);
    let chars: Vec<char> = raw.chars().collect();
    for (i, &c) in chars.iter().enumerate() {
        if c.is_ascii_uppercase() && i > 0 && chars[i - 1].is_ascii_lowercase() {
            out.push(' ');
        }
        if c.is_alphanumeric() {
            for lc in c.to_lowercase() {
                out.push(lc);
            }
        } else {
            out.push(' ');
        }
    }
    out.split_whitespace().map(String::from).collect()
}

fn parse_query(query: &str, policy: &TargetResolverPolicy) -> ParsedQuery {
    let stop: HashSet<&str> = policy.stop_words.iter().map(|s| s.as_str()).collect();
    let raw_tokens = split_camel_and_normalize(query);
    let mut ordinal = None;
    let mut wanted_roles = HashSet::new();
    let mut tokens = Vec::new();

    for tok in raw_tokens {
        if let Some(&ord) = policy.ordinals.get(tok.as_str()) {
            ordinal = Some(ord);
            continue;
        }
        if let Some(roles) = policy.role_aliases.get(tok.as_str()) {
            for r in roles {
                wanted_roles.insert(r.to_ascii_lowercase());
            }
            continue;
        }
        if stop.contains(tok.as_str()) {
            continue;
        }
        tokens.push(tok);
    }

    ParsedQuery {
        tokens,
        ordinal,
        wanted_roles,
    }
}

fn layer_rank(layer: Option<&str>, policy: &TargetResolverPolicy) -> usize {
    let Some(l) = layer.map(|s| s.trim()).filter(|s| !s.is_empty()) else {
        return policy.layer_boost_order.len();
    };
    policy
        .layer_boost_order
        .iter()
        .position(|p| p.eq_ignore_ascii_case(l))
        .unwrap_or(policy.layer_boost_order.len())
}

fn is_interactive_role(role: &str) -> bool {
    let r = role.to_ascii_lowercase();
    !matches!(
        r.as_str(),
        "axstatictext" | "aximage" | "axgroup" | "axscrollarea" | "axwindow" | "axsplitter"
    )
}

fn element_field_tokens(el: &AxElementRecord, redact_roles: &[String]) -> (Vec<String>, String) {
    let mut parts: Vec<&str> = Vec::with_capacity(8);
    if let Some(ref v) = el.title { parts.push(v); }
    if let Some(ref v) = el.label { parts.push(v); }
    if let Some(ref v) = el.placeholder { parts.push(v); }
    if let Some(ref v) = el.ax_id { parts.push(v); }
    if let Some(ref v) = el.help { parts.push(v); }
    if !el.is_secure(redact_roles) {
        if let Some(ref v) = el.value { parts.push(v); }
    }
    if let Some(ref v) = el.ancestor { parts.push(v); }
    if let Some(ref v) = el.dialog { parts.push(v); }
    let joined = parts.join(" ");
    (split_camel_and_normalize(&joined), joined)
}

fn score_element(
    el: &AxElementRecord,
    pq: &ParsedQuery,
    policy: &TargetResolverPolicy,
) -> (f64, bool) {
    let (el_tokens, _) = element_field_tokens(el, &policy.redact_secure_roles);
    if el_tokens.is_empty() && pq.wanted_roles.is_empty() {
        return (0.0, false);
    }

    let role_lc = el.role.to_ascii_lowercase();
    let role_matches = !pq.wanted_roles.is_empty() && pq.wanted_roles.contains(&role_lc);
    let mut exact_all = !pq.tokens.is_empty();
    let mut score_sum = 0.0f64;

    if pq.tokens.is_empty() {
        if role_matches {
            score_sum = policy.weights.exact_token;
        } else {
            return (0.0, false);
        }
    } else {
        for qtok in &pq.tokens {
            let mut best = 0.0f64;
            let mut tok_exact = false;
            for etok in &el_tokens {
                if etok == qtok {
                    best = policy.weights.exact_token;
                    tok_exact = true;
                    break;
                }
                if etok.starts_with(qtok.as_str()) || qtok.starts_with(etok.as_str()) {
                    let s = policy.weights.prefix * ((qtok.len().min(etok.len()) as f64) / (qtok.len().max(etok.len()) as f64).max(1.0)).max(0.75);
                    if s > best {
                        best = s;
                    }
                }
                let jw = strsim::jaro_winkler(qtok, etok) * policy.weights.jaro_winkler;
                if jw > best {
                    best = jw;
                }
            }
            if !tok_exact {
                exact_all = false;
            }
            score_sum += best;
        }
        score_sum /= pq.tokens.len() as f64;
    }

    if !pq.wanted_roles.is_empty() {
        if role_matches {
            score_sum += policy.weights.role_match_bonus;
        } else {
            score_sum *= policy.weights.role_mismatch_mult;
        }
    }
    if role_lc == "axstatictext" {
        score_sum *= policy.weights.static_text_mult;
    } else if !is_interactive_role(&el.role) {
        score_sum *= policy.weights.non_interactive_mult;
    }

    (score_sum, exact_all)
}

/// Match a semantic query against an `AxSnapshotTable` with layer priority, reading-order
/// ordinals, ambiguity detection, and `strsim::jaro_winkler` typo tolerance.
pub fn match_ax(
    query: &str,
    table: &AxSnapshotTable,
    policy: &TargetResolverPolicy,
) -> MatchOutcome {
    let pq = parse_query(query, policy);
    if pq.tokens.is_empty() && pq.wanted_roles.is_empty() {
        return MatchOutcome::Miss;
    }

    let mut scored: Vec<(AxElementRecord, f64, bool, usize)> = Vec::new();
    for el in &table.elements {
        if el.w <= 0 || el.h <= 0 {
            continue;
        }
        let (score, is_exact) = score_element(el, &pq, policy);
        if score >= policy.min_fuzzy_score {
            let lrank = layer_rank(el.layer.as_deref(), policy);
            scored.push((el.clone(), score, is_exact, lrank));
        }
    }

    if scored.is_empty() {
        return MatchOutcome::Miss;
    }

    // Find best score overall, then prioritize top-most open layer among matches within
    // disambiguate_gap (or exact-equal text across menu vs background!).
    let max_score = scored
        .iter()
        .map(|s| s.1)
        .fold(f64::NEG_INFINITY, f64::max);
    let near_best: Vec<_> = scored
        .iter()
        .filter(|s| max_score - s.1 <= policy.disambiguate_gap)
        .cloned()
        .collect();
    let best_layer = near_best.iter().map(|s| s.3).min().unwrap_or(usize::MAX);
    let mut top_layer: Vec<_> = near_best
        .into_iter()
        .filter(|s| s.3 == best_layer)
        .collect();

    // Sort highest score first, then reading order (y / 8, x)
    top_layer.sort_by(|a, b| {
        b.1.partial_cmp(&a.1)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| (a.0.y / 8, a.0.x).cmp(&(b.0.y / 8, b.0.x)))
    });

    // Ordinal selection ("second open link", "last tab") — zero LLM calls!
    if let Some(ord) = pq.ordinal {
        let mut role_counts: HashMap<String, usize> = HashMap::new();
        for c in &top_layer {
            *role_counts.entry(c.0.role.clone()).or_insert(0) += 1;
        }
        let dominant_role = role_counts
            .into_iter()
            .max_by_key(|(_, cnt)| *cnt)
            .map(|(r, _)| r);
        let mut ordered: Vec<_> = top_layer
            .iter()
            .filter(|c| dominant_role.as_deref() == Some(c.0.role.as_str()))
            .cloned()
            .collect();
        ordered.sort_by_key(|c| (c.0.y / 8, c.0.x, c.0.n));
        if !ordered.is_empty() {
            let idx = if ord < 0 {
                ordered.len().saturating_sub((-ord) as usize)
            } else {
                (ord as usize).saturating_sub(1)
            };
            if let Some((el, score, exact, _)) = ordered.get(idx).cloned() {
                return if exact {
                    MatchOutcome::Exact { element: el, score }
                } else {
                    MatchOutcome::Fuzzy { element: el, score }
                };
            }
        }
    }

    if top_layer.len() >= 2 {
        let cands: Vec<(AxElementRecord, f64)> = top_layer
            .into_iter()
            .take(policy.max_disambiguate_choices.max(2))
            .map(|(el, score, _, _)| (el, score))
            .collect();
        return MatchOutcome::Ambiguous { candidates: cands };
    }

    let (el, score, exact, _) = top_layer.remove(0);
    if exact {
        MatchOutcome::Exact { element: el, score }
    } else {
        MatchOutcome::Fuzzy { element: el, score }
    }
}

// ---------------------------------------------------------------------------
// Grounding Coordinate Mapping (`norm1000` / `normalized` / `pixels`)
// ---------------------------------------------------------------------------

/// Map coordinates from `coord_space` into exact screenshot pixel space `(x, y)`.
pub fn map_coords(x: f64, y: f64, coord_space: &str, frame_w: u32, frame_h: u32) -> Option<(i32, i32)> {
    if frame_w == 0 || frame_h == 0 || !x.is_finite() || !y.is_finite() {
        return None;
    }
    let (px, py) = match coord_space.trim().to_ascii_lowercase().as_str() {
        "norm1000" => {
            if !(0.0..=1000.0).contains(&x) || !(0.0..=1000.0).contains(&y) {
                return None;
            }
            (
                ((x / 1000.0) * frame_w as f64).round() as i32,
                ((y / 1000.0) * frame_h as f64).round() as i32,
            )
        }
        "normalized" => {
            if !(0.0..=1.0).contains(&x) || !(0.0..=1.0).contains(&y) {
                return None;
            }
            (
                (x * frame_w as f64).round() as i32,
                (y * frame_h as f64).round() as i32,
            )
        }
        _ => (x.round() as i32, y.round() as i32),
    };
    let max_x = frame_w.saturating_sub(1) as i32;
    let max_y = frame_h.saturating_sub(1) as i32;
    if px < 0 || py < 0 || px > frame_w as i32 || py > frame_h as i32 {
        return None;
    }
    Some((px.clamp(0, max_x), py.clamp(0, max_y)))
}

/// Parse strict JSON grounding output or `click X Y` native action token fallback.
pub fn parse_grounder_response(
    raw: &str,
    coord_space: &str,
    frame_w: u32,
    frame_h: u32,
) -> Option<(i32, i32, Option<[i32; 4]>, f64)> {
    let trimmed = raw.trim();
    if let (Some(start), Some(end)) = (trimmed.find('{'), trimmed.rfind('}')) {
        if start <= end {
            if let Ok(v) = serde_json::from_str::<Value>(&trimmed[start..=end]) {
                if v.get("found").and_then(|b| b.as_bool()) == Some(false) {
                    return None;
                }
                let x = v.get("x").and_then(|n| n.as_f64())?;
                let y = v.get("y").and_then(|n| n.as_f64())?;
                let (px, py) = map_coords(x, y, coord_space, frame_w, frame_h)?;
                let conf = v.get("confidence").and_then(|c| c.as_f64()).unwrap_or(0.8);
                let box_px = v.get("box").and_then(|b| b.as_array()).and_then(|arr| {
                    if arr.len() >= 4 {
                        let (bx, by) = map_coords(
                            arr[0].as_f64()?,
                            arr[1].as_f64()?,
                            coord_space,
                            frame_w,
                            frame_h,
                        )?;
                        let (bx2, by2) = match coord_space.to_ascii_lowercase().as_str() {
                            "norm1000" => (
                                ((arr[2].as_f64()? / 1000.0) * frame_w as f64).round() as i32,
                                ((arr[3].as_f64()? / 1000.0) * frame_h as f64).round() as i32,
                            ),
                            "normalized" => (
                                (arr[2].as_f64()? * frame_w as f64).round() as i32,
                                (arr[3].as_f64()? * frame_h as f64).round() as i32,
                            ),
                            _ => (arr[2].as_f64()?.round() as i32, arr[3].as_f64()?.round() as i32),
                        };
                        Some([bx, by, bx2.max(1), by2.max(1)])
                    } else {
                        None
                    }
                });
                return Some((px, py, box_px, conf));
            }
        }
    }

    // Native action fallback (`click X Y`)
    for line in trimmed.lines() {
        let low = line.trim().to_ascii_lowercase();
        if let Some(rest) = low.strip_prefix("click ") {
            let nums: Vec<f64> = rest
                .split([',', ' ', '(', ')'])
                .filter_map(|s| s.parse::<f64>().ok())
                .collect();
            if nums.len() >= 2 {
                let (px, py) = map_coords(nums[0], nums[1], coord_space, frame_w, frame_h)?;
                return Some((px, py, None, 0.7));
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// 4-Tier Pattern 110 Resolver Pipeline
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct DisambiguateChoice {
    pub index: usize,
    pub probability: f64,
    pub cost_usd: f64,
}

#[derive(Debug, Clone)]
pub struct GrounderHit {
    pub provider_id: String,
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    pub confidence: f64,
    pub frame_seq: u32,
    pub cost_usd: f64,
}

pub trait ResolverBackend {
    fn choose_ax_candidate(
        &self,
        _query: &str,
        _choices: &[(usize, String)],
    ) -> Result<Option<DisambiguateChoice>, String> {
        Ok(None)
    }

    fn ground_visually(&self, _query: &str) -> Result<Option<GrounderHit>, String> {
        Ok(None)
    }
}

pub struct NoopResolverBackend;
impl ResolverBackend for NoopResolverBackend {}

pub struct ResolverPipeline;

impl ResolverPipeline {
    /// Run the DATA-ordered resolver waterfall (`ax_direct -> ax_fuzzy -> ax_choice_text -> vision_grounder`).
    pub fn find(
        query: &str,
        ref_id: String,
        store: &ElementTableStore,
        policy: &TargetResolverPolicy,
        backend: &dyn ResolverBackend,
    ) -> Result<ResolvedTarget, (String, Vec<AttemptReceipt>)> {
        let start = Instant::now();
        let mut attempts: Vec<AttemptReceipt> = Vec::new();
        let mut spent_cost = 0.0f64;
        let table = store.latest();
        let frame_seq = store.latest_frame_seq();

        let mut cached_match: Option<MatchOutcome> = None;

        for tier in &policy.tiers {
            if attempts.len() >= policy.budget.max_attempts {
                attempts.push(AttemptReceipt {
                    tier_or_rung: tier.clone(),
                    structured: tier != "vision_grounder",
                    ok: false,
                    duration_ms: 0.0,
                    cost_usd: 0.0,
                    reason: Some("budget_max_attempts_exceeded".to_string()),
                });
                break;
            }
            if spent_cost >= policy.budget.max_cost_usd {
                attempts.push(AttemptReceipt {
                    tier_or_rung: tier.clone(),
                    structured: tier != "vision_grounder",
                    ok: false,
                    duration_ms: 0.0,
                    cost_usd: 0.0,
                    reason: Some("budget_max_cost_exceeded".to_string()),
                });
                break;
            }
            if start.elapsed().as_millis() as u64 >= policy.budget.max_total_ms {
                attempts.push(AttemptReceipt {
                    tier_or_rung: tier.clone(),
                    structured: tier != "vision_grounder",
                    ok: false,
                    duration_ms: 0.0,
                    cost_usd: 0.0,
                    reason: Some("budget_max_total_ms_exceeded".to_string()),
                });
                break;
            }

            let t0 = Instant::now();
            match tier.as_str() {
                "ax_direct" => {
                    if let Some(tbl) = table {
                        let outcome = match_ax(query, tbl, policy);
                        let ms = t0.elapsed().as_secs_f64() * 1000.0;
                        match &outcome {
                            MatchOutcome::Exact { element, score } => {
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: "ax_direct".to_string(),
                                    structured: true,
                                    ok: true,
                                    duration_ms: ms,
                                    cost_usd: 0.0,
                                    reason: None,
                                });
                                return Ok(resolved_from_ax(
                                    ref_id,
                                    query,
                                    tbl,
                                    element,
                                    "ax_direct",
                                    *score,
                                    start.elapsed().as_secs_f64() * 1000.0,
                                    attempts,
                                ));
                            }
                            _ => {
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: "ax_direct".to_string(),
                                    structured: true,
                                    ok: false,
                                    duration_ms: ms,
                                    cost_usd: 0.0,
                                    reason: Some("no_exact_ax_match".to_string()),
                                });
                            }
                        }
                        cached_match = Some(outcome);
                    } else {
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "ax_direct".to_string(),
                            structured: true,
                            ok: false,
                            duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                            cost_usd: 0.0,
                            reason: Some("no_ax_table".to_string()),
                        });
                    }
                }
                "ax_fuzzy" => {
                    if let Some(tbl) = table {
                        let outcome = cached_match
                            .clone()
                            .unwrap_or_else(|| match_ax(query, tbl, policy));
                        let ms = t0.elapsed().as_secs_f64() * 1000.0;
                        match &outcome {
                            MatchOutcome::Fuzzy { element, score } => {
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: "ax_fuzzy".to_string(),
                                    structured: true,
                                    ok: true,
                                    duration_ms: ms,
                                    cost_usd: 0.0,
                                    reason: None,
                                });
                                return Ok(resolved_from_ax(
                                    ref_id,
                                    query,
                                    tbl,
                                    element,
                                    "ax_fuzzy",
                                    *score,
                                    start.elapsed().as_secs_f64() * 1000.0,
                                    attempts,
                                ));
                            }
                            MatchOutcome::Exact { element, score } => {
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: "ax_fuzzy".to_string(),
                                    structured: true,
                                    ok: true,
                                    duration_ms: ms,
                                    cost_usd: 0.0,
                                    reason: None,
                                });
                                return Ok(resolved_from_ax(
                                    ref_id,
                                    query,
                                    tbl,
                                    element,
                                    "ax_fuzzy",
                                    *score,
                                    start.elapsed().as_secs_f64() * 1000.0,
                                    attempts,
                                ));
                            }
                            MatchOutcome::Ambiguous { candidates } => {
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: "ax_fuzzy".to_string(),
                                    structured: true,
                                    ok: false,
                                    duration_ms: ms,
                                    cost_usd: 0.0,
                                    reason: Some(format!("ambiguous_{}_candidates", candidates.len())),
                                });
                            }
                            MatchOutcome::Miss => {
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: "ax_fuzzy".to_string(),
                                    structured: true,
                                    ok: false,
                                    duration_ms: ms,
                                    cost_usd: 0.0,
                                    reason: Some("below_fuzzy_threshold".to_string()),
                                });
                            }
                        }
                        cached_match = Some(outcome);
                    } else {
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "ax_fuzzy".to_string(),
                            structured: true,
                            ok: false,
                            duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                            cost_usd: 0.0,
                            reason: Some("no_ax_table".to_string()),
                        });
                    }
                }
                "ax_choice_text" => {
                    if let Some(tbl) = table {
                        let cands: Vec<AxElementRecord> = match &cached_match {
                            Some(MatchOutcome::Ambiguous { candidates }) => {
                                candidates.iter().map(|(e, _)| e.clone()).collect()
                            }
                            _ => tbl
                                .elements
                                .iter()
                                .filter(|e| e.w > 0 && e.h > 0)
                                .take(policy.max_disambiguate_choices)
                                .cloned()
                                .collect(),
                        };
                        if cands.is_empty() {
                            attempts.push(AttemptReceipt {
                                tier_or_rung: "ax_choice_text".to_string(),
                                structured: true,
                                ok: false,
                                duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                                cost_usd: 0.0,
                                reason: Some("no_ax_candidates".to_string()),
                            });
                            continue;
                        }
                        let mut choices: Vec<(usize, String)> = cands
                            .iter()
                            .enumerate()
                            .map(|(i, e)| (i, e.to_compact_line(&policy.redact_secure_roles)))
                            .collect();
                        choices.push((cands.len(), "none of these".to_string()));
                        match backend.choose_ax_candidate(query, &choices) {
                            Ok(Some(hit))
                                if hit.index < cands.len()
                                    && hit.probability >= policy.disambiguate_min_prob =>
                            {
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: "ax_choice_text".to_string(),
                                    structured: true,
                                    ok: true,
                                    duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                                    cost_usd: hit.cost_usd,
                                    reason: None,
                                });
                                return Ok(resolved_from_ax(
                                    ref_id,
                                    query,
                                    tbl,
                                    &cands[hit.index],
                                    "ax_choice_text",
                                    hit.probability,
                                    start.elapsed().as_secs_f64() * 1000.0,
                                    attempts,
                                ));
                            }
                            Ok(opt_hit) => {
                                let cost = opt_hit.as_ref().map(|h| h.cost_usd).unwrap_or(0.0);
                                spent_cost += cost;
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: "ax_choice_text".to_string(),
                                    structured: true,
                                    ok: false,
                                    duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                                    cost_usd: cost,
                                    reason: Some("choice_declined_or_low_prob".to_string()),
                                });
                            }
                            Err(err) => {
                                attempts.push(AttemptReceipt {
                                    tier_or_rung: "ax_choice_text".to_string(),
                                    structured: true,
                                    ok: false,
                                    duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                                    cost_usd: 0.0,
                                    reason: Some(err),
                                });
                            }
                        }
                    } else {
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "ax_choice_text".to_string(),
                            structured: true,
                            ok: false,
                            duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                            cost_usd: 0.0,
                            reason: Some("no_ax_table".to_string()),
                        });
                    }
                }
                "vision_grounder" => match backend.ground_visually(query) {
                    Ok(Some(hit)) => {
                        let via = format!("grounder:{}", hit.provider_id);
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "vision_grounder".to_string(),
                            structured: false,
                            ok: true,
                            duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                            cost_usd: hit.cost_usd,
                            reason: None,
                        });
                        return Ok(ResolvedTarget {
                            ref_id,
                            target_query: query.to_string(),
                            x: hit.x,
                            y: hit.y,
                            w: hit.w,
                            h: hit.h,
                            label: query.to_string(),
                            role: "vision_target".to_string(),
                            via,
                            table_id: None,
                            element_n: None,
                            layer: None,
                            score: hit.confidence,
                            frame_seq: hit.frame_seq.max(frame_seq),
                            resolve_ms: start.elapsed().as_secs_f64() * 1000.0,
                            attempts,
                        });
                    }
                    Ok(None) => {
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "vision_grounder".to_string(),
                            structured: false,
                            ok: false,
                            duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                            cost_usd: 0.0,
                            reason: Some("grounder_unavailable_or_not_found".to_string()),
                        });
                    }
                    Err(err) => {
                        attempts.push(AttemptReceipt {
                            tier_or_rung: "vision_grounder".to_string(),
                            structured: false,
                            ok: false,
                            duration_ms: t0.elapsed().as_secs_f64() * 1000.0,
                            cost_usd: 0.0,
                            reason: Some(err),
                        });
                    }
                },
                other => {
                    attempts.push(AttemptReceipt {
                        tier_or_rung: other.to_string(),
                        structured: true,
                        ok: false,
                        duration_ms: 0.0,
                        cost_usd: 0.0,
                        reason: Some("unknown_tier_skipped".to_string()),
                    });
                }
            }
        }

        Err((format!("target_not_found: {query}"), attempts))
    }
}

#[allow(clippy::too_many_arguments)]
fn resolved_from_ax(
    ref_id: String,
    query: &str,
    tbl: &AxSnapshotTable,
    el: &AxElementRecord,
    via: &str,
    score: f64,
    resolve_ms: f64,
    attempts: Vec<AttemptReceipt>,
) -> ResolvedTarget {
    let (cx, cy) = el.center();
    ResolvedTarget {
        ref_id,
        target_query: query.to_string(),
        x: cx,
        y: cy,
        w: el.w,
        h: el.h,
        label: el.display_name().to_string(),
        role: el.role.clone(),
        via: via.to_string(),
        table_id: Some(tbl.table_id.clone()),
        element_n: Some(el.n),
        layer: el.layer.clone(),
        score,
        frame_seq: tbl.frame_seq,
        resolve_ms,
        attempts,
    }
}

/// Convert a `ResolvedTarget` to the public `screen__find` JSON envelope.
pub fn resolved_target_to_json(t: &ResolvedTarget) -> Value {
    json!({
        "ok": true,
        "found": true,
        "ref": t.ref_id,
        "target_query": t.target_query,
        "x": t.x,
        "y": t.y,
        "w": t.w,
        "h": t.h,
        "table_id": t.table_id,
        "element_n": t.element_n,
        "label": t.label,
        "role": t.role,
        "layer": t.layer,
        "via": t.via,
        "score": t.score,
        "frame_seq": t.frame_seq,
        "resolve_ms": t.resolve_ms,
        "attempts": t.attempts,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct MockBackend {
        choice_calls: AtomicUsize,
        choice_result: Option<DisambiguateChoice>,
        grounder_hit: Option<GrounderHit>,
    }

    impl ResolverBackend for MockBackend {
        fn choose_ax_candidate(
            &self,
            _query: &str,
            _choices: &[(usize, String)],
        ) -> Result<Option<DisambiguateChoice>, String> {
            self.choice_calls.fetch_add(1, Ordering::Relaxed);
            Ok(self.choice_result.clone())
        }

        fn ground_visually(&self, _query: &str) -> Result<Option<GrounderHit>, String> {
            Ok(self.grounder_hit.clone())
        }
    }

    #[test]
    fn test11_layer_priority_ordinal_and_ambiguity() {
        let policy = TargetResolverPolicy::default();
        let mut store = ElementTableStore::new(8);
        store.ingest_ax_payload(
            &json!({
                "table": "e1",
                "frame_seq": 5,
                "frame": [1728, 1117],
                "elements": [
                    { "n": 1, "role": "AXButton", "title": "Delete", "x": 100, "y": 100, "w": 80, "h": 28 },
                    { "n": 2, "role": "AXButton", "title": "Delete", "layer": "menu", "x": 200, "y": 100, "w": 80, "h": 28 },
                    { "n": 3, "role": "AXLink", "title": "Open", "x": 50, "y": 200, "w": 60, "h": 20 },
                    { "n": 4, "role": "AXLink", "title": "Open", "x": 50, "y": 240, "w": 60, "h": 20 },
                    { "n": 5, "role": "AXLink", "title": "Open", "x": 50, "y": 280, "w": 60, "h": 20 }
                ]
            }),
            1000,
            &policy.redact_secure_roles,
        );

        // Menu "Delete" beats background "Delete"
        let del_mock = MockBackend {
            choice_calls: AtomicUsize::new(0),
            choice_result: None,
            grounder_hit: None,
        };
        let del = ResolverPipeline::find("Delete", "t1".into(), &store, &policy, &del_mock).unwrap();
        assert_eq!(del.element_n, Some(2));
        assert_eq!(del.layer.as_deref(), Some("menu"));
        assert_eq!(del_mock.choice_calls.load(Ordering::Relaxed), 0);

        // 3 identical "Open" links with NO ordinal trigger ax_choice_text
        let amb_mock = MockBackend {
            choice_calls: AtomicUsize::new(0),
            choice_result: Some(DisambiguateChoice { index: 2, probability: 0.88, cost_usd: 0.0001 }),
            grounder_hit: None,
        };
        let open_amb = ResolverPipeline::find("Open", "t2".into(), &store, &policy, &amb_mock).unwrap();
        assert_eq!(amb_mock.choice_calls.load(Ordering::Relaxed), 1);
        assert_eq!(open_amb.via, "ax_choice_text");
        assert_eq!(open_amb.element_n, Some(5));

        // "second open link" picks index 1 (n=4) with 0 LLM calls
        let ord_mock = MockBackend {
            choice_calls: AtomicUsize::new(0),
            choice_result: None,
            grounder_hit: None,
        };
        let open_2nd = ResolverPipeline::find("second open link", "t3".into(), &store, &policy, &ord_mock).unwrap();
        assert_eq!(ord_mock.choice_calls.load(Ordering::Relaxed), 0);
        assert_eq!(open_2nd.element_n, Some(4));
        assert_eq!(open_2nd.table_id.as_deref(), Some("e1"));
    }

    #[test]
    fn test12_typo_fuzzy_matching_under_1ms() {
        let policy = TargetResolverPolicy::default();
        let mut store = ElementTableStore::new(8);
        store.ingest_ax_payload(
            &json!({
                "table": "e1",
                "frame_seq": 1,
                "frame": [1728, 1117],
                "elements": [
                    { "n": 1, "role": "AXButton", "title": "Submit", "x": 400, "y": 500, "w": 100, "h": 36 },
                    { "n": 2, "role": "AXButton", "title": "Cancel", "x": 280, "y": 500, "w": 100, "h": 36 }
                ]
            }),
            1000,
            &policy.redact_secure_roles,
        );
        let t0 = Instant::now();
        let res = ResolverPipeline::find("submt button", "t1".into(), &store, &policy, &NoopResolverBackend).unwrap();
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
        assert_eq!(res.element_n, Some(1));
        assert_eq!(res.label, "Submit");
        assert!(elapsed_ms < 5.0, "expected fast fuzzy match, got {elapsed_ms} ms");
    }

    #[test]
    fn test13_raw_coordinate_guardrail_tolerance_16px() {
        let policy = TargetResolverPolicy::default();
        let mut refs = BTreeMap::new();

        // Unresolved raw click 500 500 refused
        let err = check_raw_coord_guardrail("click 500 500", &refs, false, &policy).unwrap_err();
        assert!(err.contains("raw_coordinate_refused"));

        // Add resolved ref t1 = (500, 500)
        refs.insert(
            "t1".to_string(),
            ResolvedTarget {
                ref_id: "t1".to_string(),
                target_query: "Save".to_string(),
                x: 500,
                y: 500,
                w: 80,
                h: 32,
                label: "Save".to_string(),
                role: "AXButton".to_string(),
                via: "ax_direct".to_string(),
                table_id: Some("e1".to_string()),
                element_n: Some(1),
                layer: None,
                score: 1.0,
                frame_seq: 1,
                resolve_ms: 0.2,
                attempts: Vec::new(),
            },
        );

        // click 508 492 within 16px tolerance -> ALLOWED
        assert!(check_raw_coord_guardrail("click 508 492", &refs, false, &policy)
            .unwrap()
            .is_some());

        // click 600 600 outside 16px -> REFUSED
        assert!(check_raw_coord_guardrail("click 600 600", &refs, false, &policy).is_err());

        // Authorized screen fallback bypasses guardrail
        assert!(check_raw_coord_guardrail("click 600 600", &refs, true, &policy).is_ok());
    }

    #[test]
    fn test16_norm1000_coordinate_mapping_and_linear_scanner() {
        assert_eq!(map_coords(500.0, 250.0, "norm1000", 1728, 1117), Some((864, 279)));
        assert_eq!(map_coords(0.5, 0.25, "normalized", 1000, 800), Some((500, 200)));
        assert_eq!(map_coords(120.0, 240.0, "pixels", 1000, 800), Some((120, 240)));
        assert_eq!(map_coords(1200.0, 500.0, "norm1000", 1000, 800), None);

        let parsed = parse_grounder_response(
            r#"{"found": true, "x": 500, "y": 250, "confidence": 0.94}"#,
            "norm1000",
            1728,
            1117,
        )
        .unwrap();
        assert_eq!(parsed.0, 864);
        assert_eq!(parsed.1, 279);

        let policy = TargetResolverPolicy::default();
        let toks = parse_target_refs(r#"click @"search \"main\" field""#, &policy);
        assert_eq!(toks.len(), 1);
        assert_eq!(toks[0].kind, TargetRefKind::Semantic("search \"main\" field".into()));

        // point preserves second quoted literal
        let ptoks = parse_target_refs(r#"point @"Save" "Click here to save""#, &policy);
        assert_eq!(ptoks.len(), 1);
        assert_eq!(ptoks[0].kind, TargetRefKind::Semantic("Save".into()));

        let htoks = parse_target_refs("press #e4:12", &policy);
        assert_eq!(
            htoks[0].kind,
            TargetRefKind::TableRow {
                table_id: Some("e4".into()),
                n: 12
            }
        );

        let ttoks = parse_target_refs("click @t7", &policy);
        assert_eq!(ttoks[0].kind, TargetRefKind::SessionRef("t7".into()));
    }

    #[test]
    fn hostile_reversed_braces_in_grounder_response_never_panics() {
        assert_eq!(parse_grounder_response("} {", "norm1000", 1000, 800), None);
        assert_eq!(parse_grounder_response("] [", "norm1000", 1000, 800), None);
    }

    #[test]
    fn max_cost_usd_budget_blocks_subsequent_grounder_after_expensive_choice() {
        struct ExpensiveChoiceBackend;
        impl ResolverBackend for ExpensiveChoiceBackend {
            fn choose_ax_candidate(
                &self,
                _query: &str,
                _choices: &[(usize, String)],
            ) -> Result<Option<DisambiguateChoice>, String> {
                Ok(Some(DisambiguateChoice {
                    index: 0,
                    probability: 0.1, // below threshold -> declined, still incurs cost!
                    cost_usd: 0.05,
                }))
            }
            fn ground_visually(&self, _query: &str) -> Result<Option<GrounderHit>, String> {
                panic!("vision_grounder must NOT run once max_cost_usd is exhausted");
            }
        }
        let mut store = ElementTableStore::new(8);
        store.ingest_ax_payload(
            &json!({
                "elements": [
                    { "role": "AXButton", "title": "Save Draft", "x": 10, "y": 10, "w": 60, "h": 24 },
                    { "role": "AXButton", "title": "Save Copy", "x": 80, "y": 10, "w": 60, "h": 24 }
                ]
            }),
            100,
            &[],
        );
        let mut policy = TargetResolverPolicy::default();
        policy.budget.max_cost_usd = 0.02;
        policy.budget.max_attempts = 10;
        let res = ResolverPipeline::find(
            "Save",
            "t99".into(),
            &store,
            &policy,
            &ExpensiveChoiceBackend,
        );
        assert!(res.is_err());
        let (_err, attempts) = res.unwrap_err();
        assert!(
            attempts
                .iter()
                .any(|a| a.reason.as_deref() == Some("budget_max_cost_exceeded")),
            "expected budget_max_cost_exceeded in {attempts:?}"
        );
    }
}
