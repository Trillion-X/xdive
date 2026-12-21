//! Pattern 110 (Try In Order Until Valid) + Pattern 81 (Enum Dissolution):
//! DATA-driven V68 Gray Newfield Action Execution Ladder (`action_ladder.py` full parity).
//!
//! Resolves structured execution interfaces (`cli -> mcp -> app_api -> os_ax`) BEFORE
//! `screen_pixel` vision fallback. All rungs, domain matchers, app overrides, and planner
//! guidance come from `read-data/action-execution-ladder.json` or caller-supplied DATA.

use crate::errors::{Result, RouterError, RouterErrorCode};
use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::Path;
use std::time::Instant;

pub const DEFAULT_ACTION_LADDER_JSON: &str =
    include_str!("../../../read-data/action-execution-ladder.json");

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
}

impl Default for LadderPolicy {
    fn default() -> Self {
        Self {
            structured_first: true,
            screen_only_on_fallback: true,
            fallback_on_structured_failure: true,
            screen_rung_id: default_screen_rung_id(),
        }
    }
}

fn default_true() -> bool {
    true
}

fn default_screen_rung_id() -> String {
    "screen_pixel".to_string()
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PlannerGuidance {
    #[serde(default)]
    pub header: Option<String>,
    #[serde(default)]
    pub structured_rule: Option<String>,
    #[serde(default)]
    pub fallback_rule: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LadderConfig {
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub about: String,
    #[serde(default)]
    pub policy: LadderPolicy,
    #[serde(default)]
    pub default_ladder: Vec<String>,
    #[serde(default)]
    pub rungs: BTreeMap<String, Value>,
    #[serde(default)]
    pub domains: BTreeMap<String, Value>,
    #[serde(default)]
    pub apps: BTreeMap<String, Value>,
    #[serde(default)]
    pub planner_guidance: PlannerGuidance,
    /// Decide-Once precompiled domain regexes (never recompiled per `infer_domain` call).
    #[serde(skip)]
    compiled_domains: BTreeMap<String, Vec<(String, Regex)>>,
}

impl LadderConfig {
    pub fn default_config() -> Result<Self> {
        let mut cfg: Self = serde_json::from_str(DEFAULT_ACTION_LADDER_JSON).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigParseError,
                "ladder_parse_error",
                format!("failed to parse embedded action-execution-ladder.json: {e}"),
            )
        })?;
        cfg.validate_and_compile()?;
        Ok(cfg)
    }

    pub fn from_file(path: impl AsRef<Path>) -> Result<Self> {
        let p = path.as_ref();
        let raw = fs::read_to_string(p).map_err(|e| {
            RouterError::new(
                RouterErrorCode::ConfigIoError,
                "config_io_error",
                format!("failed to read ladder DATA {}: {e}", p.display()),
            )
        })?;
        let mut cfg: Self = serde_json::from_str(&raw).map_err(|e| {
            RouterError::new(
                RouterErrorCode::LadderConfigInvalid,
                "ladder_config_invalid",
                format!("invalid ladder JSON in {}: {e}", p.display()),
            )
        })?;
        cfg.validate_and_compile()?;
        Ok(cfg)
    }

    pub fn load_default_or_path(path: Option<&Path>) -> Result<Self> {
        if let Some(p) = path {
            return Self::from_file(p);
        }
        if let Some(relative) = crate::resolve_read_data_file("action-execution-ladder.json") {
            return Self::from_file(&relative);
        }
        Self::default_config()
    }

    /// Pattern 5 + Decide-Once: Validate ladder config invariants and precompile all domain regexes once at load.
    pub fn validate_and_compile(&mut self) -> Result<()> {
        if self.policy.screen_rung_id.trim().is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::LadderConfigInvalid,
                "empty_screen_rung_id",
                "policy.screen_rung_id must be non-empty",
            ));
        }
        if self.rungs.is_empty() && self.default_ladder.is_empty() {
            return Err(RouterError::new(
                RouterErrorCode::LadderConfigInvalid,
                "empty_ladder",
                "ladder DATA must declare rungs or default_ladder",
            ));
        }
        let mut compiled = BTreeMap::new();
        for (dom_id, dom_val) in &self.domains {
            let mut list = Vec::new();
            if let Some(pats) = dom_val.get("patterns").and_then(|v| v.as_array()) {
                for pat in pats.iter().filter_map(|v| v.as_str()) {
                    if pat.trim().is_empty() {
                        continue;
                    }
                    let re = RegexBuilder::new(pat)
                        .case_insensitive(true)
                        .build()
                        .map_err(|e| {
                            RouterError::new(
                                RouterErrorCode::LadderRegexInvalid,
                                "ladder_regex_invalid",
                                format!("invalid regex in domain '{dom_id}': {e}"),
                            )
                        })?;
                    list.push((pat.to_string(), re));
                }
            }
            compiled.insert(dom_id.clone(), list);
        }
        self.compiled_domains = compiled;
        Ok(())
    }

    /// Read-only validation check for externally constructed `LadderConfig`.
    pub fn validate(&self) -> Result<()> {
        let mut copy = self.clone();
        copy.validate_and_compile()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RungCandidate {
    pub rung_id: String,
    pub label: String,
    pub rank: usize,
    pub source: String,
    pub structured: bool,
    pub is_screen_fallback: bool,
    pub available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unavailable_reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interface_detail: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_hint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub typical_latency_ms: Option<f64>,
    #[serde(default)]
    pub metadata: Map<String, Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FallbackReason {
    pub rung_id: String,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LadderResolution {
    pub task: String,
    pub domain: String,
    pub app: Option<String>,
    pub matched_patterns: Vec<String>,
    pub selected: RungCandidate,
    pub selected_rung_id: String,
    pub structured_first: bool,
    pub ordered_rungs: Vec<RungCandidate>,
    pub used_fallback_to_screen: bool,
    pub fallback_reasons: Vec<FallbackReason>,
    pub rationale: String,
    pub resolve_ms: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecutionAttempt {
    pub rung_id: String,
    pub structured: bool,
    pub is_screen_fallback: bool,
    pub ok: bool,
    pub duration_ms: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExecutionOutcome {
    pub resolution: LadderResolution,
    pub executed_rung_id: Option<String>,
    pub used_fallback_to_screen: bool,
    pub ok: bool,
    pub output: Option<Value>,
    pub attempts: Vec<ExecutionAttempt>,
    pub total_ms: f64,
}

#[derive(Debug, Clone)]
pub enum InterfaceAvailability {
    AllAvailable,
    ExplicitMap(BTreeMap<String, bool>),
    AllowSet(BTreeSet<String>),
}

#[derive(Debug, Clone, Default)]
pub struct ResolveOptions {
    pub domain: Option<String>,
    pub app: Option<String>,
    pub available_interfaces: Option<InterfaceAvailability>,
    pub failed_rungs: Vec<String>,
    pub extra_rungs: Vec<Map<String, Value>>,
}

fn lookup_app_row<'a>(app: Option<&str>, cfg: &'a LadderConfig) -> (Option<String>, Option<&'a Map<String, Value>>) {
    let Some(raw_app) = app else {
        return (None, None);
    };
    let needle = raw_app.trim().to_lowercase();
    if needle.is_empty() {
        return (None, None);
    }
    for (key, val) in &cfg.apps {
        let Some(obj) = val.as_object() else {
            continue;
        };
        if key.to_lowercase() == needle {
            return (Some(key.clone()), Some(obj));
        }
        if let Some(aliases) = obj.get("aliases").and_then(|v| v.as_array()) {
            if aliases
                .iter()
                .filter_map(|v| v.as_str())
                .any(|a| a.to_lowercase() == needle)
            {
                return (Some(key.clone()), Some(obj));
            }
        }
    }
    (None, None)
}

/// Infer DATA domain id for `task` (and optional `app`), returning `(domain_id, matched_patterns)`.
pub fn infer_domain(task: &str, app: Option<&str>, cfg: &LadderConfig) -> (String, Vec<String>) {
    let text = task.trim();
    let mut best_domain: Option<String> = None;
    let mut best_hits: Vec<String> = Vec::new();

    if !text.is_empty() {
        if !cfg.compiled_domains.is_empty() {
            for (dom_id, regexes) in &cfg.compiled_domains {
                let mut hits = Vec::new();
                for (pat, re) in regexes {
                    if re.is_match(text) {
                        hits.push(pat.clone());
                    }
                }
                if hits.len() > best_hits.len() {
                    best_domain = Some(dom_id.clone());
                    best_hits = hits;
                }
            }
        } else {
            for (dom_id, dom_val) in &cfg.domains {
                let Some(obj) = dom_val.as_object() else {
                    continue;
                };
                let mut hits = Vec::new();
                if let Some(pats) = obj.get("patterns").and_then(|v| v.as_array()) {
                    for pat in pats.iter().filter_map(|v| v.as_str()) {
                        if pat.trim().is_empty() {
                            continue;
                        }
                        if let Ok(re) = RegexBuilder::new(pat).case_insensitive(true).build() {
                            if re.is_match(text) {
                                hits.push(pat.to_string());
                            }
                        }
                    }
                }
                if hits.len() > best_hits.len() {
                    best_domain = Some(dom_id.clone());
                    best_hits = hits;
                }
            }
        }
    }

    if let Some(dom) = best_domain {
        return (dom, best_hits);
    }
    let (_, app_row) = lookup_app_row(app, cfg);
    if let Some(dom) = app_row
        .and_then(|r| r.get("domain"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return (dom.to_string(), vec![]);
    }
    if cfg.domains.contains_key("general") {
        return ("general".to_string(), vec![]);
    }
    if let Some(first) = cfg.domains.keys().next() {
        return (first.clone(), vec![]);
    }
    ("general".to_string(), vec![])
}

/// Resolve the ordered V68 Action Execution Ladder from DATA.
pub fn resolve_ladder(task: &str, opts: &ResolveOptions, cfg: &LadderConfig) -> LadderResolution {
    let t0 = Instant::now();
    let screen_rung_id = if cfg.policy.screen_rung_id.is_empty() {
        "screen_pixel"
    } else {
        cfg.policy.screen_rung_id.as_str()
    };
    let structured_first_policy = cfg.policy.structured_first;

    let mut rungs_table: BTreeMap<String, Map<String, Value>> = BTreeMap::new();
    for (k, v) in &cfg.rungs {
        if let Some(obj) = v.as_object() {
            rungs_table.insert(k.clone(), obj.clone());
        }
    }

    let (app_key, app_row) = lookup_app_row(opts.app.as_deref(), cfg);
    let (resolved_domain, matched_patterns) = match opts.domain.as_deref().map(str::trim) {
        Some(d) if !d.is_empty() => (d.to_string(), vec![]),
        _ => infer_domain(task, opts.app.as_deref(), cfg),
    };
    let domain_row = cfg
        .domains
        .get(&resolved_domain)
        .and_then(|v| v.as_object());

    let (mut raw_order, source_tag): (Vec<String>, String) =
        if let Some(order) = app_row
            .and_then(|r| r.get("ladder"))
            .and_then(|v| v.as_array())
            .filter(|a| !a.is_empty())
        {
            (
                order
                    .iter()
                    .filter_map(|v| v.as_str().map(str::trim))
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .collect(),
                format!("app:{}", app_key.as_deref().unwrap_or("")),
            )
        } else if let Some(order) = domain_row
            .and_then(|r| r.get("ladder"))
            .and_then(|v| v.as_array())
            .filter(|a| !a.is_empty())
        {
            (
                order
                    .iter()
                    .filter_map(|v| v.as_str().map(str::trim))
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .collect(),
                format!("domain:{resolved_domain}"),
            )
        } else if !cfg.default_ladder.is_empty() {
            (
                cfg.default_ladder
                    .iter()
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect(),
                "default".to_string(),
            )
        } else {
            (rungs_table.keys().cloned().collect(), "default".to_string())
        };

    // Inject caller-supplied open DATA rungs (Pattern 81).
    let mut extra_ids = BTreeSet::new();
    for extra in &opts.extra_rungs {
        let rid = extra
            .get("rung_id")
            .or_else(|| extra.get("id"))
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("");
        if rid.is_empty() {
            continue;
        }
        let mut merged = rungs_table.get(rid).cloned().unwrap_or_default();
        for (k, v) in extra {
            merged.insert(k.clone(), v.clone());
        }
        let is_fb = merged
            .get("is_screen_fallback")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let insert_at = extra.get("insert_at").and_then(|v| v.as_u64());
        rungs_table.insert(rid.to_string(), merged);
        extra_ids.insert(rid.to_string());

        if !raw_order.iter().any(|existing| existing == rid) {
            if let Some(pos) = insert_at.filter(|&p| (p as usize) <= raw_order.len()) {
                raw_order.insert(pos as usize, rid.to_string());
            } else if is_fb {
                raw_order.push(rid.to_string());
            } else {
                let fallback_pos = raw_order
                    .iter()
                    .position(|existing| {
                        existing == screen_rung_id
                            || rungs_table
                                .get(existing)
                                .and_then(|m| m.get("is_screen_fallback"))
                                .and_then(|v| v.as_bool())
                                .unwrap_or(false)
                    })
                    .unwrap_or(raw_order.len());
                raw_order.insert(fallback_pos, rid.to_string());
            }
        }
    }

    if !raw_order.iter().any(|r| r == screen_rung_id) && rungs_table.contains_key(screen_rung_id) {
        raw_order.push(screen_rung_id.to_string());
    }

    // Deduplicate preserving order
    let mut dedup_order = Vec::with_capacity(raw_order.len());
    let mut seen = BTreeSet::new();
    for rid in raw_order {
        if seen.insert(rid.clone()) {
            dedup_order.push(rid);
        }
    }

    let failed_set: BTreeSet<&str> = opts.failed_rungs.iter().map(String::as_str).collect();
    let app_interfaces = app_row.and_then(|r| r.get("interfaces")).and_then(|v| v.as_object());

    let mut candidates = Vec::with_capacity(dedup_order.len());
    for (pos, rid) in dedup_order.into_iter().enumerate() {
        let meta = rungs_table.get(&rid).cloned().unwrap_or_default();
        let is_fallback = meta
            .get("is_screen_fallback")
            .and_then(|v| v.as_bool())
            .unwrap_or(rid == screen_rung_id);
        let is_structured = meta
            .get("structured")
            .and_then(|v| v.as_bool())
            .unwrap_or(!is_fallback);
        let rung_source = if extra_ids.contains(&rid) {
            "extra_data".to_string()
        } else {
            source_tag.clone()
        };

        let (available, unavailable_reason) = if failed_set.contains(rid.as_str()) {
            (
                false,
                Some(
                    if is_structured {
                        "structured_call_failed"
                    } else {
                        "rung_failed"
                    }
                    .to_string(),
                ),
            )
        } else {
            match opts.available_interfaces.as_ref() {
                None | Some(InterfaceAvailability::AllAvailable) => (true, None),
                Some(InterfaceAvailability::ExplicitMap(map)) => match map.get(&rid) {
                    Some(&false) => (false, Some("interface_unavailable".to_string())),
                    _ => (true, None),
                },
                Some(InterfaceAvailability::AllowSet(set)) => {
                    if set.contains(&rid) {
                        (true, None)
                    } else {
                        (false, Some("interface_not_declared_available".to_string()))
                    }
                }
            }
        };

        let interface_detail = app_interfaces
            .and_then(|m| m.get(&rid))
            .and_then(|v| v.as_str())
            .map(String::from)
            .or_else(|| {
                meta.get("interface_detail")
                    .and_then(|v| v.as_str())
                    .map(String::from)
            });

        let typical_latency_ms = meta.get("typical_latency_ms").and_then(|v| v.as_f64());
        let command_hint = meta
            .get("command_hint")
            .and_then(|v| v.as_str())
            .map(String::from);
        let label = meta
            .get("label")
            .and_then(|v| v.as_str())
            .unwrap_or(&rid)
            .to_string();

        let mut extra_meta = Map::new();
        for (k, v) in meta {
            if !matches!(
                k.as_str(),
                "label"
                    | "structured"
                    | "is_screen_fallback"
                    | "command_hint"
                    | "typical_latency_ms"
                    | "interface_detail"
            ) {
                extra_meta.insert(k, v);
            }
        }

        candidates.push(RungCandidate {
            rung_id: rid,
            label,
            rank: pos,
            source: rung_source,
            structured: is_structured,
            is_screen_fallback: is_fallback,
            available,
            unavailable_reason,
            interface_detail,
            command_hint,
            typical_latency_ms,
            metadata: extra_meta,
        });
    }

    if structured_first_policy {
        candidates.sort_by_key(|c| (usize::from(c.is_screen_fallback), c.rank));
    }

    let mut selected: Option<RungCandidate> = None;
    let mut fallback_reasons = Vec::new();
    for c in &candidates {
        if c.available {
            selected = Some(c.clone());
            break;
        }
        fallback_reasons.push(FallbackReason {
            rung_id: c.rung_id.clone(),
            reason: c
                .unavailable_reason
                .clone()
                .unwrap_or_else(|| "unavailable".to_string()),
        });
    }

    let selected = selected.unwrap_or_else(|| {
        let meta = rungs_table.get(screen_rung_id);
        RungCandidate {
            rung_id: screen_rung_id.to_string(),
            label: meta
                .and_then(|m| m.get("label"))
                .and_then(|v| v.as_str())
                .unwrap_or("Screen / Pixel Vision Control (Fallback Only)")
                .to_string(),
            rank: candidates.len(),
            source: "policy_fallback".to_string(),
            structured: false,
            is_screen_fallback: true,
            available: false,
            unavailable_reason: Some("all_rungs_unavailable".to_string()),
            interface_detail: None,
            command_hint: meta
                .and_then(|m| m.get("command_hint"))
                .and_then(|v| v.as_str())
                .map(String::from),
            typical_latency_ms: meta
                .and_then(|m| m.get("typical_latency_ms"))
                .and_then(|v| v.as_f64()),
            metadata: Map::new(),
        }
    });

    let rationale = app_row
        .and_then(|r| r.get("rationale"))
        .and_then(|v| v.as_str())
        .or_else(|| domain_row.and_then(|r| r.get("rationale")).and_then(|v| v.as_str()))
        .unwrap_or("Structured interfaces run before screen pixel control.")
        .to_string();

    let resolve_ms = (t0.elapsed().as_secs_f64() * 1000.0 * 10_000.0).round() / 10_000.0;
    let selected_rung_id = selected.rung_id.clone();
    let used_fallback_to_screen = selected.is_screen_fallback;
    let structured_first = selected.structured && !used_fallback_to_screen;

    LadderResolution {
        task: task.to_string(),
        domain: resolved_domain,
        app: app_key.or_else(|| {
            opts.app
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
        }),
        matched_patterns,
        selected,
        selected_rung_id,
        structured_first,
        ordered_rungs: candidates,
        used_fallback_to_screen,
        fallback_reasons,
        rationale,
        resolve_ms,
    }
}

/// Pattern 110: Try In Order Until Valid across ladder-ordered rung handlers.
pub fn execute_with_ladder<F>(
    task: &str,
    mut handlers: BTreeMap<String, F>,
    opts: &ResolveOptions,
    cfg: &LadderConfig,
) -> ExecutionOutcome
where
    F: FnMut(&str, &RungCandidate) -> std::result::Result<Value, String>,
{
    let t_total = Instant::now();
    let mut effective_opts = opts.clone();
    if effective_opts.available_interfaces.is_none() {
        effective_opts.available_interfaces =
            Some(InterfaceAvailability::AllowSet(handlers.keys().cloned().collect()));
    }
    let resolution = resolve_ladder(task, &effective_opts, cfg);
    let mut attempts = Vec::new();

    for candidate in &resolution.ordered_rungs {
        if !candidate.available {
            continue;
        }
        let Some(handler) = handlers.get_mut(&candidate.rung_id) else {
            attempts.push(ExecutionAttempt {
                rung_id: candidate.rung_id.clone(),
                structured: candidate.structured,
                is_screen_fallback: candidate.is_screen_fallback,
                ok: false,
                duration_ms: 0.0,
                output: None,
                error: Some("no_handler_registered".to_string()),
            });
            continue;
        };
        let t0 = Instant::now();
        let (ok, output, error) = match handler(task, candidate) {
            Ok(val) => {
                if let Some(flag) = val.get("ok").and_then(|v| v.as_bool()) {
                    let err = if flag {
                        None
                    } else {
                        Some(
                            val.get("error")
                                .and_then(|v| v.as_str())
                                .unwrap_or("handler_returned_not_ok")
                                .to_string(),
                        )
                    };
                    (flag, Some(val), err)
                } else {
                    (true, Some(val), None)
                }
            }
            Err(e) => (false, None, Some(e)),
        };
        let dur_ms = (t0.elapsed().as_secs_f64() * 1000.0 * 10_000.0).round() / 10_000.0;
        attempts.push(ExecutionAttempt {
            rung_id: candidate.rung_id.clone(),
            structured: candidate.structured,
            is_screen_fallback: candidate.is_screen_fallback,
            ok,
            duration_ms: dur_ms,
            output: output.clone(),
            error,
        });
        if ok {
            let total_ms =
                (t_total.elapsed().as_secs_f64() * 1000.0 * 10_000.0).round() / 10_000.0;
            let executed_id = candidate.rung_id.clone();
            let used_screen = candidate.is_screen_fallback;
            return ExecutionOutcome {
                resolution,
                executed_rung_id: Some(executed_id),
                used_fallback_to_screen: used_screen,
                ok: true,
                output,
                attempts,
                total_ms,
            };
        }
    }

    let total_ms = (t_total.elapsed().as_secs_f64() * 1000.0 * 10_000.0).round() / 10_000.0;
    let used_screen = attempts.iter().any(|a| a.is_screen_fallback);
    ExecutionOutcome {
        resolution,
        executed_rung_id: None,
        used_fallback_to_screen: used_screen,
        ok: false,
        output: None,
        attempts,
        total_ms,
    }
}

/// Format a concise KV-cache-friendly DATA hint for the planner prompt.
pub fn planner_ladder_hint(task: &str, opts: &ResolveOptions, cfg: &LadderConfig) -> String {
    let res = resolve_ladder(task, opts, cfg);
    let header = cfg
        .planner_guidance
        .header
        .as_deref()
        .unwrap_or("Action Execution Ladder (structured interfaces BEFORE screen pixels):");
    let ordered_ids = res
        .ordered_rungs
        .iter()
        .map(|r| r.rung_id.as_str())
        .collect::<Vec<_>>()
        .join(" -> ");

    let body = if res.used_fallback_to_screen {
        let fallback_summary = if res.fallback_reasons.is_empty() {
            "no structured interface declared".to_string()
        } else {
            res.fallback_reasons
                .iter()
                .map(|r| format!("{}={}", r.rung_id, r.reason))
                .collect::<Vec<_>>()
                .join(", ")
        };
        let tpl = cfg.planner_guidance.fallback_rule.as_deref().unwrap_or(
            "No structured interface is available ({fallback_summary}); screen fallback ({selected_id}) is authorized.",
        );
        tpl.replace("{selected_id}", &res.selected.rung_id)
            .replace("{selected_label}", &res.selected.label)
            .replace("{ordered_ids}", &ordered_ids)
            .replace("{fallback_summary}", &fallback_summary)
            .replace("{domain}", &res.domain)
    } else {
        let tpl = cfg.planner_guidance.structured_rule.as_deref().unwrap_or(
            "Prefer {selected_label} ({selected_id}) first; ordered ladder: {ordered_ids}.",
        );
        tpl.replace("{selected_id}", &res.selected.rung_id)
            .replace("{selected_label}", &res.selected.label)
            .replace("{ordered_ids}", &ordered_ids)
            .replace("{domain}", &res.domain)
    };
    format!("{header} {body}")
}
