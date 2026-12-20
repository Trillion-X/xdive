//! Decide-Once compiled auto-approve policy gate (`<1 µs` deterministic evaluation across 1,000 rules).
//!
//! Canonical owner: `tools/check-an-action-before-an-ai-takes-it` (`action-gate`, `libaction_gate.dylib`).
//!
//! ZERO hardcoded rules or closed enums:
//! - Rules compile once from open JSON DATA (`auto-approve-rules.json` or any open rule list).
//! - Pre-indexes exact `(tool, action_kind, pattern)` rules in an O(1) HashMap and pre-compiles
//!   pattern/glob/regex rules sorted by `(priority DESC, specificity DESC, order ASC)`.
//! - Evaluates any open `ActionDescriptor` deterministically into `auto_execute` vs `needs_person`
//!   (or any open rule verdict string) with full rule citation and sub-microsecond latency.

use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

fn default_true() -> bool {
    true
}

fn default_match_kind() -> String {
    "exact".to_string()
}

fn default_verdict() -> String {
    "auto_execute".to_string()
}

/// Open DATA auto-approve rule row (100% compatible with `~/.xdive/auto-approve-rules.json`
/// plus optional open matching extensions like `match_kind`, `priority`, `expires_at_ms`,
/// `min_confidence`, `allowed_modalities`, `require_attributes`, and open `verdict`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PolicyRule {
    pub rule_id: String,
    #[serde(default)]
    pub pattern: String,
    #[serde(default = "default_match_kind")]
    pub match_kind: String,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default)]
    pub tool: String,
    #[serde(default)]
    pub action_kind: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub source_decision_id: Option<String>,
    #[serde(default)]
    pub approved_by: Option<String>,
    /// Provenance modality when the person approved the rule (not an action filter unless
    /// `require_modality` or `allowed_modalities` is set).
    #[serde(default)]
    pub modality: Option<String>,
    #[serde(default)]
    pub require_modality: Option<String>,
    #[serde(default)]
    pub allowed_modalities: Vec<String>,
    #[serde(default = "default_verdict")]
    pub verdict: String,
    #[serde(default)]
    pub priority: i32,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub expires_at_ms: Option<u64>,
    #[serde(default)]
    pub min_confidence: Option<f64>,
    #[serde(default)]
    pub require_attributes: HashMap<String, Value>,
    #[serde(default)]
    pub reason: Option<String>,
    #[serde(default)]
    pub created_at: Option<String>,
}

/// Wrapper supporting either a bare array `[PolicyRule, ...]` or `{"version": 1, "rules": [...]}`.
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum RulesDocument {
    List(Vec<PolicyRule>),
    Wrapped {
        #[serde(default)]
        rules: Vec<PolicyRule>,
    },
}

impl RulesDocument {
    pub fn into_rules(self) -> Vec<PolicyRule> {
        match self {
            RulesDocument::List(v) => v,
            RulesDocument::Wrapped { rules } => rules,
        }
    }
}

/// Open DATA action descriptor evaluated against a `CompiledPolicy`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ActionDescriptor {
    #[serde(default)]
    pub tool: String,
    #[serde(default, alias = "kind")]
    pub action_kind: String,
    #[serde(default, alias = "rule_pattern")]
    pub pattern: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub target: String,
    #[serde(default, alias = "made_by")]
    pub actor: String,
    #[serde(default)]
    pub modality: String,
    #[serde(default)]
    pub confidence: Option<f64>,
    #[serde(default)]
    pub now_ms: Option<u64>,
    #[serde(default)]
    pub attributes: HashMap<String, Value>,
}

/// Deterministic verdict returned by `evaluate_action`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PolicyVerdict {
    pub verdict: String,
    pub auto_execute: bool,
    pub needs_person: bool,
    pub matched: bool,
    pub rule_id: Option<String>,
    pub rule_title: Option<String>,
    pub approved_by: Option<String>,
    pub reason: String,
    pub policy_id: String,
    pub compiled_rules: usize,
    pub elapsed_us: u64,
    pub elapsed_ns: u64,
}

#[derive(Debug, Clone)]
enum CompiledMatcher {
    Any,
    Exact(String),
    Prefix(String),
    Contains(String),
    Regex(Regex),
}

#[derive(Debug, Clone)]
struct CompiledRule {
    rule_id: String,
    title: Option<String>,
    approved_by: Option<String>,
    reason: Option<String>,
    verdict: String,
    priority: i32,
    specificity: u8,
    order: usize,
    case_sensitive: bool,
    tool_filter: Option<String>,
    action_kind_filter: Option<String>,
    allowed_modalities: Vec<String>,
    expires_at_ms: Option<u64>,
    min_confidence: Option<f64>,
    require_attributes: Vec<(String, Value)>,
    matcher: CompiledMatcher,
}

/// Decide-Once compiled policy artifact: zero parsing or regex compilation on evaluation reads.
#[derive(Debug, Clone)]
pub struct CompiledPolicy {
    pub policy_id: String,
    pub total_input_rules: usize,
    pub compiled_rules: usize,
    pub disabled_rules: usize,
    pub invalid_rules: usize,
    pub compile_us: u64,
    exact_index: HashMap<(String, String, String), Vec<usize>>,
    rules: Vec<CompiledRule>,
    scan_order: Vec<usize>,
}

fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

fn norm_filter(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "*" {
        None
    } else {
        Some(trimmed.to_lowercase())
    }
}

fn glob_to_regex(glob: &str, case_sensitive: bool) -> Result<Regex, regex::Error> {
    let mut out = String::with_capacity(glob.len() * 2 + 8);
    if !case_sensitive {
        out.push_str("(?i)");
    }
    out.push('^');
    for ch in glob.chars() {
        match ch {
            '*' => out.push_str(".*"),
            '?' => out.push('.'),
            other => out.push_str(&regex::escape(&other.to_string())),
        }
    }
    out.push('$');
    Regex::new(&out)
}

fn compile_matcher(rule: &PolicyRule) -> Result<(CompiledMatcher, u8), String> {
    let pat = rule.pattern.trim();
    let kind = rule.match_kind.trim().to_lowercase();
    if kind == "any" || pat.is_empty() || pat == "*" {
        return Ok((CompiledMatcher::Any, 0));
    }
    match kind.as_str() {
        "" | "exact" => {
            let key = if rule.case_sensitive {
                pat.to_string()
            } else {
                pat.to_lowercase()
            };
            Ok((CompiledMatcher::Exact(key), 4))
        }
        "prefix" => {
            let key = if rule.case_sensitive {
                pat.to_string()
            } else {
                pat.to_lowercase()
            };
            Ok((CompiledMatcher::Prefix(key), 3))
        }
        "contains" => {
            let key = if rule.case_sensitive {
                pat.to_string()
            } else {
                pat.to_lowercase()
            };
            Ok((CompiledMatcher::Contains(key), 2))
        }
        "glob" => {
            let re = glob_to_regex(pat, rule.case_sensitive).map_err(|e| e.to_string())?;
            Ok((CompiledMatcher::Regex(re), 2))
        }
        "regex" => {
            let expr = if rule.case_sensitive {
                pat.to_string()
            } else {
                format!("(?i){pat}")
            };
            let re = Regex::new(&expr).map_err(|e| e.to_string())?;
            Ok((CompiledMatcher::Regex(re), 1))
        }
        other => Err(format!("unsupported match_kind: {other}")),
    }
}

/// Compile open DATA rules once into a deterministic `CompiledPolicy` (`<1 µs` eval path).
pub fn compile_rules(rules: &[PolicyRule]) -> CompiledPolicy {
    let t0 = Instant::now();
    let mut compiled: Vec<CompiledRule> = Vec::with_capacity(rules.len());
    let mut disabled = 0usize;
    let mut invalid = 0usize;
    let mut hash_buf = String::with_capacity(rules.len() * 24);

    for (idx, rule) in rules.iter().enumerate() {
        if !rule.enabled {
            disabled += 1;
            continue;
        }
        let rule_id = rule.rule_id.trim();
        if rule_id.is_empty() {
            invalid += 1;
            continue;
        }
        let (matcher, pat_spec) = match compile_matcher(rule) {
            Ok(m) => m,
            Err(_) => {
                invalid += 1;
                continue;
            }
        };
        let tool_filter = norm_filter(&rule.tool);
        let action_kind_filter = norm_filter(&rule.action_kind);
        let mut allowed_modalities: Vec<String> = rule
            .allowed_modalities
            .iter()
            .filter_map(|m| norm_filter(m))
            .collect();
        if let Some(req_mod) = rule.require_modality.as_deref().and_then(norm_filter) {
            if !allowed_modalities.contains(&req_mod) {
                allowed_modalities.push(req_mod);
            }
        }
        let mut specificity = pat_spec;
        if tool_filter.is_some() {
            specificity = specificity.saturating_add(4);
        }
        if action_kind_filter.is_some() {
            specificity = specificity.saturating_add(4);
        }
        if !allowed_modalities.is_empty() {
            specificity = specificity.saturating_add(2);
        }
        if !rule.require_attributes.is_empty() {
            specificity = specificity.saturating_add(2);
        }

        let verdict = {
            let v = rule.verdict.trim();
            if v.is_empty() {
                "auto_execute".to_string()
            } else {
                v.to_string()
            }
        };

        hash_buf.push_str(rule_id);
        hash_buf.push('|');
        hash_buf.push_str(&verdict);
        hash_buf.push('|');
        hash_buf.push_str(&rule.pattern);
        hash_buf.push('\n');

        let mut attrs: Vec<(String, Value)> = rule
            .require_attributes
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        attrs.sort_by(|a, b| a.0.cmp(&b.0));

        compiled.push(CompiledRule {
            rule_id: rule_id.to_string(),
            title: rule.title.clone(),
            approved_by: rule.approved_by.clone(),
            reason: rule.reason.clone(),
            verdict,
            priority: rule.priority,
            specificity,
            order: idx,
            case_sensitive: rule.case_sensitive,
            tool_filter,
            action_kind_filter,
            allowed_modalities,
            expires_at_ms: rule.expires_at_ms,
            min_confidence: rule.min_confidence,
            require_attributes: attrs,
            matcher,
        });
    }

    // Deterministic priority ordering: highest priority -> highest specificity -> original order.
    compiled.sort_by(|a, b| {
        b.priority
            .cmp(&a.priority)
            .then_with(|| b.specificity.cmp(&a.specificity))
            .then_with(|| a.order.cmp(&b.order))
    });

    let mut exact_index: HashMap<(String, String, String), Vec<usize>> = HashMap::new();
    let mut scan_order: Vec<usize> = Vec::new();
    for (i, cr) in compiled.iter().enumerate() {
        let is_fast_exact = matches!(&cr.matcher, CompiledMatcher::Exact(_))
            && !cr.case_sensitive
            && cr.tool_filter.is_some()
            && cr.action_kind_filter.is_some();
        if is_fast_exact {
            if let (Some(tool), Some(kind), CompiledMatcher::Exact(pat)) =
                (&cr.tool_filter, &cr.action_kind_filter, &cr.matcher)
            {
                exact_index
                    .entry((tool.clone(), kind.clone(), pat.clone()))
                    .or_default()
                    .push(i);
                continue;
            }
        }
        scan_order.push(i);
    }

    let policy_id = format!("policy:{:016x}", fnv1a64(hash_buf.as_bytes()));
    let compiled_len = compiled.len();
    CompiledPolicy {
        policy_id,
        total_input_rules: rules.len(),
        compiled_rules: compiled_len,
        disabled_rules: disabled,
        invalid_rules: invalid,
        compile_us: t0.elapsed().as_micros() as u64,
        exact_index,
        rules: compiled,
        scan_order,
    }
}

fn candidate_texts<'a>(action: &'a ActionDescriptor) -> [&'a str; 3] {
    [
        action.pattern.trim(),
        action.title.trim(),
        action.target.trim(),
    ]
}

fn rule_matches_metadata(
    cr: &CompiledRule,
    action_tool_lc: &str,
    action_actor_lc: &str,
    action_kind_lc: &str,
    action_mod_lc: &str,
    action: &ActionDescriptor,
) -> Result<(), &'static str> {
    if let Some(exp) = cr.expires_at_ms {
        if let Some(now) = action.now_ms {
            if now > exp {
                return Err("expired");
            }
        }
    }
    if let Some(req_tool) = &cr.tool_filter {
        if action_tool_lc != req_tool && action_actor_lc != req_tool {
            return Err("tool_mismatch");
        }
    }
    if let Some(req_kind) = &cr.action_kind_filter {
        if action_kind_lc != req_kind {
            return Err("kind_mismatch");
        }
    }
    if !cr.allowed_modalities.is_empty() && !cr.allowed_modalities.iter().any(|m| m == action_mod_lc)
    {
        return Err("modality_mismatch");
    }
    if let Some(min_conf) = cr.min_confidence {
        match action.confidence {
            Some(c) if c >= min_conf => {}
            _ => return Err("confidence_below_threshold"),
        }
    }
    for (k, expected) in &cr.require_attributes {
        match action.attributes.get(k) {
            Some(actual) if actual == expected => {}
            _ => return Err("attribute_mismatch"),
        }
    }
    Ok(())
}

fn rule_matches_pattern(cr: &CompiledRule, texts: &[&str; 3], texts_lc: &[String; 3]) -> bool {
    match &cr.matcher {
        CompiledMatcher::Any => true,
        CompiledMatcher::Exact(pat) => {
            if cr.case_sensitive {
                texts.iter().any(|t| !t.is_empty() && *t == pat)
            } else {
                texts_lc.iter().any(|t| !t.is_empty() && t == pat)
            }
        }
        CompiledMatcher::Prefix(pat) => {
            if cr.case_sensitive {
                texts.iter().any(|t| !t.is_empty() && t.starts_with(pat))
            } else {
                texts_lc.iter().any(|t| !t.is_empty() && t.starts_with(pat))
            }
        }
        CompiledMatcher::Contains(pat) => {
            if cr.case_sensitive {
                texts.iter().any(|t| !t.is_empty() && t.contains(pat))
            } else {
                texts_lc.iter().any(|t| !t.is_empty() && t.contains(pat))
            }
        }
        CompiledMatcher::Regex(re) => texts.iter().any(|t| !t.is_empty() && re.is_match(t)),
    }
}

/// Fail-closed taint guard (SPEC 01): untrusted data without verified owner speaker-auth
/// can NEVER trigger `auto_execute`.
fn is_untrusted_without_verified_speaker(action: &ActionDescriptor) -> bool {
    let untrusted_tag = action
        .attributes
        .get("taint")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().eq_ignore_ascii_case("untrusted_data"))
        .unwrap_or(false);
    let has_taint_sources = action
        .attributes
        .get("taint_sources")
        .and_then(|v| v.as_array())
        .map(|arr| !arr.is_empty())
        .unwrap_or(false);
    if !untrusted_tag && !has_taint_sources {
        return false;
    }
    let speaker_verified = action
        .attributes
        .get("speaker_verified")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    !speaker_verified
}

/// Evaluate one open `ActionDescriptor` against a Decide-Once `CompiledPolicy`.
pub fn evaluate_action(policy: &CompiledPolicy, action: &ActionDescriptor) -> PolicyVerdict {
    let t0 = Instant::now();
    if is_untrusted_without_verified_speaker(action) {
        let elapsed = t0.elapsed();
        return PolicyVerdict {
            verdict: "needs_person".to_string(),
            auto_execute: false,
            needs_person: true,
            matched: false,
            rule_id: None,
            rule_title: None,
            approved_by: None,
            reason: "taint_firewall:untrusted_data_cannot_auto_execute".to_string(),
            policy_id: policy.policy_id.clone(),
            compiled_rules: policy.compiled_rules,
            elapsed_us: elapsed.as_micros() as u64,
            elapsed_ns: elapsed.as_nanos() as u64,
        };
    }
    let action_tool_lc = action.tool.trim().to_lowercase();
    let action_actor_lc = action.actor.trim().to_lowercase();
    let action_kind_lc = action.action_kind.trim().to_lowercase();
    let action_mod_lc = action.modality.trim().to_lowercase();
    let texts = candidate_texts(action);
    let texts_lc = [
        texts[0].to_lowercase(),
        texts[1].to_lowercase(),
        texts[2].to_lowercase(),
    ];

    let mut best_idx: Option<usize> = None;
    let mut skipped_reason: Option<String> = None;

    // 1. O(1) exact index probe across tool/actor x candidate pattern strings.
    if !policy.exact_index.is_empty() && !action_kind_lc.is_empty() {
        let tool_probes = [action_tool_lc.as_str(), action_actor_lc.as_str()];
        for tool_key in tool_probes {
            if tool_key.is_empty() {
                continue;
            }
            for pat_key in &texts_lc {
                if pat_key.is_empty() {
                    continue;
                }
                if let Some(bucket) = policy.exact_index.get(&(
                    tool_key.to_string(),
                    action_kind_lc.clone(),
                    pat_key.clone(),
                )) {
                    for &idx in bucket {
                        if best_idx.map_or(false, |b| idx >= b) {
                            break;
                        }
                        let cr = &policy.rules[idx];
                        match rule_matches_metadata(
                            cr,
                            &action_tool_lc,
                            &action_actor_lc,
                            &action_kind_lc,
                            &action_mod_lc,
                            action,
                        ) {
                            Ok(()) => {
                                best_idx = Some(idx);
                                break;
                            }
                            Err(why) if why == "expired" || why == "confidence_below_threshold" => {
                                skipped_reason = Some(format!("{why}:{}", cr.rule_id));
                            }
                            Err(_) => {}
                        }
                    }
                }
            }
        }
    }

    // 2. Scan non-exact / wildcard compiled rules only up to `best_idx` (already sorted by priority).
    for &idx in &policy.scan_order {
        if best_idx.map_or(false, |b| idx >= b) {
            break;
        }
        let cr = &policy.rules[idx];
        if !rule_matches_pattern(cr, &texts, &texts_lc) {
            continue;
        }
        match rule_matches_metadata(
            cr,
            &action_tool_lc,
            &action_actor_lc,
            &action_kind_lc,
            &action_mod_lc,
            action,
        ) {
            Ok(()) => {
                best_idx = Some(idx);
                break;
            }
            Err(why) if why == "expired" || why == "confidence_below_threshold" => {
                skipped_reason = Some(format!("{why}:{}", cr.rule_id));
            }
            Err(_) => {}
        }
    }

    let elapsed = t0.elapsed();
    let elapsed_ns = elapsed.as_nanos() as u64;
    let elapsed_us = elapsed.as_micros() as u64;

    if let Some(idx) = best_idx {
        let cr = &policy.rules[idx];
        let auto_execute = cr.verdict == "auto_execute";
        PolicyVerdict {
            verdict: cr.verdict.clone(),
            auto_execute,
            needs_person: !auto_execute,
            matched: true,
            rule_id: Some(cr.rule_id.clone()),
            rule_title: cr.title.clone(),
            approved_by: cr.approved_by.clone(),
            reason: cr
                .reason
                .clone()
                .unwrap_or_else(|| format!("matched_rule:{}", cr.rule_id)),
            policy_id: policy.policy_id.clone(),
            compiled_rules: policy.compiled_rules,
            elapsed_us,
            elapsed_ns,
        }
    } else {
        PolicyVerdict {
            verdict: "needs_person".to_string(),
            auto_execute: false,
            needs_person: true,
            matched: false,
            rule_id: None,
            rule_title: None,
            approved_by: None,
            reason: skipped_reason.unwrap_or_else(|| "no_matching_rule".to_string()),
            policy_id: policy.policy_id.clone(),
            compiled_rules: policy.compiled_rules,
            elapsed_us,
            elapsed_ns,
        }
    }
}

// ------------------------------------------------------------------ Decide-Once In-Process Cache

fn policy_store() -> &'static Mutex<HashMap<String, Arc<CompiledPolicy>>> {
    static STORE: OnceLock<Mutex<HashMap<String, Arc<CompiledPolicy>>>> = OnceLock::new();
    STORE.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn store_compiled(policy: CompiledPolicy) -> Arc<CompiledPolicy> {
    let id = policy.policy_id.clone();
    let arc = Arc::new(policy);
    if let Ok(mut guard) = policy_store().lock() {
        if guard.len() > 256 {
            guard.clear();
        }
        guard.insert(id, Arc::clone(&arc));
    }
    arc
}

pub fn get_compiled(policy_id: &str) -> Option<Arc<CompiledPolicy>> {
    policy_store()
        .lock()
        .ok()
        .and_then(|g| g.get(policy_id).cloned())
}

pub fn drop_compiled(policy_id: &str) -> bool {
    policy_store()
        .lock()
        .ok()
        .map(|mut g| g.remove(policy_id).is_some())
        .unwrap_or(false)
}

// ------------------------------------------------------------------ JSON Command Dispatcher

#[derive(Debug, Deserialize)]
struct PolicyEvalRequest {
    #[serde(default)]
    policy_id: Option<String>,
    #[serde(default)]
    rules: Option<RulesDocument>,
    action: ActionDescriptor,
}

#[derive(Debug, Deserialize)]
struct PolicyOpRequest {
    op: String,
    #[serde(default)]
    policy_id: Option<String>,
    #[serde(default)]
    rules: Option<RulesDocument>,
    #[serde(default)]
    action: Option<ActionDescriptor>,
}

/// Compile rules JSON (bare list or `{"version":1,"rules":[...]}`) and cache under `policy_id`.
pub fn compile_rules_json_str(raw: &str) -> Value {
    match serde_json::from_str::<RulesDocument>(raw) {
        Ok(doc) => {
            let compiled = compile_rules(&doc.into_rules());
            let arc = store_compiled(compiled);
            serde_json::json!({
                "ok": true,
                "policy_id": arc.policy_id,
                "total_input_rules": arc.total_input_rules,
                "compiled_rules": arc.compiled_rules,
                "disabled_rules": arc.disabled_rules,
                "invalid_rules": arc.invalid_rules,
                "compile_us": arc.compile_us,
            })
        }
        Err(e) => serde_json::json!({ "ok": false, "error": format!("invalid rules JSON: {e}") }),
    }
}

/// Evaluate an action using either a cached `policy_id` (Decide-Once fast path) or inline `rules`.
pub fn evaluate_action_json_str(raw: &str) -> Value {
    let req: PolicyEvalRequest = match serde_json::from_str(raw) {
        Ok(r) => r,
        Err(e) => {
            return serde_json::json!({ "ok": false, "error": format!("invalid eval request: {e}") })
        }
    };
    let policy_arc = if let Some(pid) = req.policy_id.as_deref().filter(|s| !s.trim().is_empty()) {
        match get_compiled(pid) {
            Some(p) => p,
            None => {
                if let Some(doc) = req.rules {
                    store_compiled(compile_rules(&doc.into_rules()))
                } else {
                    return serde_json::json!({
                        "ok": false,
                        "error": format!("unknown policy_id: {pid}")
                    });
                }
            }
        }
    } else if let Some(doc) = req.rules {
        Arc::new(compile_rules(&doc.into_rules()))
    } else {
        Arc::new(compile_rules(&[]))
    };
    let verdict = evaluate_action(&policy_arc, &req.action);
    serde_json::json!({
        "ok": true,
        "verdict": verdict.verdict,
        "auto_execute": verdict.auto_execute,
        "needs_person": verdict.needs_person,
        "matched": verdict.matched,
        "rule_id": verdict.rule_id,
        "rule_title": verdict.rule_title,
        "approved_by": verdict.approved_by,
        "reason": verdict.reason,
        "policy_id": verdict.policy_id,
        "compiled_rules": verdict.compiled_rules,
        "elapsed_us": verdict.elapsed_us,
        "elapsed_ns": verdict.elapsed_ns,
    })
}

/// Unified auto-approve policy op JSON dispatcher (`compile` | `evaluate` | `drop` | `list`).
pub fn handle_auto_approve_op_json(raw: &str) -> Value {
    let req: PolicyOpRequest = match serde_json::from_str(raw) {
        Ok(r) => r,
        Err(e) => {
            return serde_json::json!({ "ok": false, "error": format!("invalid policy op: {e}") })
        }
    };
    match req.op.as_str() {
        "compile" => {
            let rules = req.rules.map(RulesDocument::into_rules).unwrap_or_default();
            let arc = store_compiled(compile_rules(&rules));
            serde_json::json!({
                "ok": true,
                "policy_id": arc.policy_id,
                "total_input_rules": arc.total_input_rules,
                "compiled_rules": arc.compiled_rules,
                "disabled_rules": arc.disabled_rules,
                "invalid_rules": arc.invalid_rules,
                "compile_us": arc.compile_us,
            })
        }
        "evaluate" => {
            let action = match req.action {
                Some(a) => a,
                None => return serde_json::json!({ "ok": false, "error": "missing action" }),
            };
            let policy_arc =
                if let Some(pid) = req.policy_id.as_deref().filter(|s| !s.trim().is_empty()) {
                    match get_compiled(pid) {
                        Some(p) => p,
                        None => match req.rules {
                            Some(doc) => store_compiled(compile_rules(&doc.into_rules())),
                            None => {
                                return serde_json::json!({
                                    "ok": false,
                                    "error": format!("unknown policy_id: {pid}")
                                })
                            }
                        },
                    }
                } else if let Some(doc) = req.rules {
                    Arc::new(compile_rules(&doc.into_rules()))
                } else {
                    Arc::new(compile_rules(&[]))
                };
            let verdict = evaluate_action(&policy_arc, &action);
            serde_json::to_value(verdict)
                .map(|mut v| {
                    if let Some(obj) = v.as_object_mut() {
                        obj.insert("ok".to_string(), Value::Bool(true));
                    }
                    v
                })
                .unwrap_or_else(|e| serde_json::json!({ "ok": false, "error": e.to_string() }))
        }
        "drop" => {
            let pid = req.policy_id.unwrap_or_default();
            serde_json::json!({ "ok": true, "dropped": drop_compiled(&pid) })
        }
        "list" => {
            let ids: Vec<String> = policy_store()
                .lock()
                .map(|g| g.keys().cloned().collect())
                .unwrap_or_default();
            serde_json::json!({ "ok": true, "policy_ids": ids })
        }
        other => serde_json::json!({ "ok": false, "error": format!("unknown policy op: {other}") }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_rule(id: &str, tool: &str, kind: &str, pat: &str) -> PolicyRule {
        PolicyRule {
            rule_id: id.to_string(),
            pattern: pat.to_string(),
            match_kind: "exact".to_string(),
            case_sensitive: false,
            tool: tool.to_string(),
            action_kind: kind.to_string(),
            title: Some(format!("Rule {id}")),
            source_decision_id: None,
            approved_by: Some("actor:brian".to_string()),
            modality: Some("click".to_string()),
            require_modality: None,
            allowed_modalities: Vec::new(),
            verdict: "auto_execute".to_string(),
            priority: 0,
            enabled: true,
            expires_at_ms: None,
            min_confidence: None,
            require_attributes: HashMap::new(),
            reason: None,
            created_at: None,
        }
    }

    #[test]
    fn exact_auto_approve_and_fail_closed_needs_person() {
        let rules = vec![
            sample_rule("rule:pr9", "proactive-next-step", "approve", "Run PR #9 checks"),
            PolicyRule {
                enabled: false,
                ..sample_rule("rule:disabled", "shell", "exec", "rm -rf /")
            },
        ];
        let compiled = compile_rules(&rules);
        assert_eq!(compiled.compiled_rules, 1);
        assert_eq!(compiled.disabled_rules, 1);

        let hit = evaluate_action(
            &compiled,
            &ActionDescriptor {
                tool: "proactive-next-step".to_string(),
                action_kind: "approve".to_string(),
                pattern: "run pr #9 checks".to_string(),
                modality: "voice".to_string(),
                ..Default::default()
            },
        );
        assert!(hit.auto_execute);
        assert!(!hit.needs_person);
        assert_eq!(hit.verdict, "auto_execute");
        assert_eq!(hit.rule_id.as_deref(), Some("rule:pr9"));
        assert_eq!(hit.approved_by.as_deref(), Some("actor:brian"));

        let miss = evaluate_action(
            &compiled,
            &ActionDescriptor {
                tool: "shell".to_string(),
                action_kind: "exec".to_string(),
                pattern: "rm -rf /".to_string(),
                ..Default::default()
            },
        );
        assert!(!miss.auto_execute);
        assert!(miss.needs_person);
        assert_eq!(miss.verdict, "needs_person");
        assert!(miss.rule_id.is_none());
    }

    #[test]
    fn priority_override_expiry_confidence_and_open_attributes() {
        let mut deny_prod = sample_rule("rule:guard-prod", "*", "deploy", "prod-*");
        deny_prod.match_kind = "glob".to_string();
        deny_prod.verdict = "needs_person".to_string();
        deny_prod.priority = 100;
        deny_prod.reason = Some("production_requires_human".to_string());

        let mut allow_deploy = sample_rule("rule:allow-deploy", "deployer", "deploy", "prod-web");
        allow_deploy.priority = 10;

        let mut exp_rule = sample_rule("rule:temp", "git", "push", "feature/*");
        exp_rule.match_kind = "glob".to_string();
        exp_rule.expires_at_ms = Some(10_000);
        exp_rule.min_confidence = Some(0.8);
        exp_rule
            .require_attributes
            .insert("branch_protected".to_string(), serde_json::json!(false));

        let compiled = compile_rules(&[allow_deploy, deny_prod, exp_rule]);

        let v_prod = evaluate_action(
            &compiled,
            &ActionDescriptor {
                tool: "deployer".to_string(),
                action_kind: "deploy".to_string(),
                pattern: "prod-web".to_string(),
                ..Default::default()
            },
        );
        assert!(!v_prod.auto_execute);
        assert!(v_prod.needs_person);
        assert!(v_prod.matched);
        assert_eq!(v_prod.rule_id.as_deref(), Some("rule:guard-prod"));
        assert_eq!(v_prod.reason, "production_requires_human");

        let mut attrs = HashMap::new();
        attrs.insert("branch_protected".to_string(), serde_json::json!(false));
        let v_ok = evaluate_action(
            &compiled,
            &ActionDescriptor {
                tool: "git".to_string(),
                action_kind: "push".to_string(),
                pattern: "feature/wave2c".to_string(),
                confidence: Some(0.92),
                now_ms: Some(9_000),
                attributes: attrs.clone(),
                ..Default::default()
            },
        );
        assert!(v_ok.auto_execute);
        assert_eq!(v_ok.rule_id.as_deref(), Some("rule:temp"));

        let v_exp = evaluate_action(
            &compiled,
            &ActionDescriptor {
                tool: "git".to_string(),
                action_kind: "push".to_string(),
                pattern: "feature/wave2c".to_string(),
                confidence: Some(0.92),
                now_ms: Some(12_000),
                attributes: attrs,
                ..Default::default()
            },
        );
        assert!(!v_exp.auto_execute);
        assert!(v_exp.reason.starts_with("expired:rule:temp"));
    }

    #[test]
    fn sub_100us_latency_on_1000_compiled_rules() {
        let mut rules: Vec<PolicyRule> = (0..1000)
            .map(|i| {
                sample_rule(
                    &format!("rule:{i:04}"),
                    &format!("tool-{}", i % 20),
                    "approve",
                    &format!("action-pattern-{i:04}"),
                )
            })
            .collect();
        rules.push(sample_rule(
            "rule:target",
            "proactive-next-step",
            "approve",
            "Run cargo test --release",
        ));
        let compiled = compile_rules(&rules);
        let action = ActionDescriptor {
            tool: "proactive-next-step".to_string(),
            action_kind: "approve".to_string(),
            pattern: "Run cargo test --release".to_string(),
            ..Default::default()
        };
        assert!(evaluate_action(&compiled, &action).auto_execute);
        let t0 = Instant::now();
        for _ in 0..1000 {
            let v = evaluate_action(&compiled, &action);
            assert!(v.auto_execute);
        }
        let avg_us = t0.elapsed().as_secs_f64() * 1_000_000.0 / 1000.0;
        assert!(avg_us < 100.0, "expected <100us avg, got {avg_us:.2}us");
    }

    #[test]
    fn untrusted_taint_without_speaker_auth_short_circuits_auto_execute() {
        let compiled = compile_rules(&[sample_rule(
            "rule:send-ok",
            "mailer",
            "send",
            "Send daily summary",
        )]);

        let untrusted = ActionDescriptor {
            tool: "mailer".to_string(),
            action_kind: "send".to_string(),
            pattern: "Send daily summary".to_string(),
            attributes: HashMap::from([
                ("taint".to_string(), Value::String("untrusted_data".to_string())),
                ("speaker_verified".to_string(), Value::Bool(false)),
            ]),
            ..Default::default()
        };
        let blocked = evaluate_action(&compiled, &untrusted);
        assert_eq!(blocked.verdict, "needs_person");
        assert!(!blocked.auto_execute);
        assert!(blocked.needs_person);
        assert_eq!(blocked.reason, "taint_firewall:untrusted_data_cannot_auto_execute");

        let verified = ActionDescriptor {
            tool: "mailer".to_string(),
            action_kind: "send".to_string(),
            pattern: "Send daily summary".to_string(),
            attributes: HashMap::from([
                ("taint".to_string(), Value::String("untrusted_data".to_string())),
                ("speaker_verified".to_string(), Value::Bool(true)),
            ]),
            ..Default::default()
        };
        let allowed = evaluate_action(&compiled, &verified);
        assert!(allowed.auto_execute);
        assert_eq!(allowed.rule_id.as_deref(), Some("rule:send-ok"));
    }
}
