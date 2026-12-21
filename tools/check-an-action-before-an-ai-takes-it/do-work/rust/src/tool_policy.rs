//! Open 3-state (`auto | ask | off`) tool action policy, spend metering, and
//! availability/DND gating for `action-gate`.
//!
//! Pure universal DATA-driven evaluator:
//! - Open string patterns for `actor`, `tool`, `verb`, `availability_state`, and `budget_window`.
//! - Zero hardcoded tool names, zero closed domain enums, zero per-actor-kind branches.
//! - Monotonic fail-closed composition (`off > ask > auto`).
//! - Pure functional sub-10-microsecond evaluation in native Rust.

use chrono::{Datelike, DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

pub const DEFAULT_TOOL_POLICIES_JSON: &str = include_str!("../../../read-data/tool-policies.json");

const FLOAT_EPS: f64 = 1e-9;

/// Pattern 81 (Enum Dissolution): Open DATA mode descriptor replacing any closed mode enum.
/// New modes (e.g., `"biometric"`, `"quarantine"`) can be added purely via `read-data/tool-policies.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DecisionModeSpec {
    pub id: String,
    #[serde(default)]
    pub aliases: Vec<String>,
    pub rank: i32,
    #[serde(default)]
    pub deducts_budget: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedMode {
    pub id: String,
    pub rank: i32,
    pub deducts_budget: bool,
}

impl ResolvedMode {
    pub fn as_str(&self) -> &str {
        &self.id
    }

    pub fn combine(self, other: Self) -> Self {
        if self.rank >= other.rank {
            self
        } else {
            other
        }
    }
}

pub fn default_decision_modes() -> Vec<DecisionModeSpec> {
    vec![
        DecisionModeSpec {
            id: "auto".to_string(),
            aliases: vec!["allow_auto".to_string()],
            rank: 0,
            deducts_budget: true,
        },
        DecisionModeSpec {
            id: "ask".to_string(),
            aliases: vec!["ask_confirm".to_string()],
            rank: 1,
            deducts_budget: false,
        },
        DecisionModeSpec {
            id: "off".to_string(),
            aliases: vec!["deny_off".to_string()],
            rank: 2,
            deducts_budget: false,
        },
    ]
}

fn effective_modes(policy: &ToolPolicyTable) -> &[DecisionModeSpec] {
    static FALLBACK: OnceLock<Vec<DecisionModeSpec>> = OnceLock::new();
    if policy.modes.is_empty() {
        FALLBACK.get_or_init(default_decision_modes)
    } else {
        &policy.modes
    }
}

fn find_mode_spec<'a>(modes: &'a [DecisionModeSpec], raw: &str) -> Option<&'a DecisionModeSpec> {
    let key = raw.trim().to_ascii_lowercase();
    modes.iter().find(|m| {
        m.id.eq_ignore_ascii_case(&key)
            || m.aliases.iter().any(|a| a.eq_ignore_ascii_case(&key))
    })
}

fn mode_by_id(modes: &[DecisionModeSpec], id: &str, fallback_rank: i32) -> ResolvedMode {
    if let Some(m) = find_mode_spec(modes, id) {
        return ResolvedMode {
            id: m.id.clone(),
            rank: m.rank,
            deducts_budget: m.deducts_budget,
        };
    }
    ResolvedMode {
        id: id.to_string(),
        rank: fallback_rank,
        deducts_budget: false,
    }
}

fn parse_open_mode(modes: &[DecisionModeSpec], raw: &str, fallback_id: &str) -> (ResolvedMode, bool) {
    if let Some(m) = find_mode_spec(modes, raw) {
        return (
            ResolvedMode {
                id: m.id.clone(),
                rank: m.rank,
                deducts_budget: m.deducts_budget,
            },
            true,
        );
    }
    (mode_by_id(modes, fallback_id, 1), false)
}

fn strictest_mode(modes: &[DecisionModeSpec]) -> ResolvedMode {
    modes
        .iter()
        .max_by_key(|m| m.rank)
        .map(|m| ResolvedMode {
            id: m.id.clone(),
            rank: m.rank,
            deducts_budget: m.deducts_budget,
        })
        .unwrap_or_else(|| ResolvedMode {
            id: "off".to_string(),
            rank: 2,
            deducts_budget: false,
        })
}

fn default_wildcard() -> String {
    "*".to_string()
}

fn default_ask() -> String {
    "ask".to_string()
}

fn default_off() -> String {
    "off".to_string()
}

fn default_dnd_states() -> Vec<String> {
    vec!["dnd".to_string(), "lock".to_string()]
}

fn default_min_speaker_similarity() -> f64 {
    0.72
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct TaintFirewallConfig {
    #[serde(default)]
    pub untrusted_sources: Vec<String>,
    #[serde(default)]
    pub audio_untrusted_sources: Vec<String>,
    #[serde(default)]
    pub privileged_verbs: Vec<String>,
    #[serde(default = "default_ask")]
    pub untrusted_privileged_mode: String,
    #[serde(default = "default_off")]
    pub untrusted_without_speaker_auth_mode: String,
    #[serde(default = "default_min_speaker_similarity")]
    pub min_speaker_similarity_for_privileged: f64,
    #[serde(default)]
    pub require_biometric_for_scopes: Vec<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ToolPolicyRule {
    #[serde(default)]
    pub id: String,
    #[serde(default = "default_wildcard")]
    pub actor_pattern: String,
    #[serde(default = "default_wildcard")]
    pub tool_pattern: String,
    #[serde(default = "default_wildcard")]
    pub verb_pattern: String,
    #[serde(default = "default_ask")]
    pub mode: String,
    #[serde(default)]
    pub max_cost_usd_per_call: Option<f64>,
    #[serde(default)]
    pub on_cost_exceed: Option<String>,
    #[serde(default)]
    pub require_not_dnd: bool,
    #[serde(default)]
    pub on_dnd: Option<String>,
    #[serde(default)]
    pub priority: i64,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct SpendBudget {
    #[serde(default)]
    pub id: String,
    #[serde(default = "default_wildcard")]
    pub actor_pattern: String,
    #[serde(default = "default_wildcard")]
    pub tool_pattern: String,
    #[serde(default)]
    pub daily_usd: Option<f64>,
    #[serde(default)]
    pub weekly_usd: Option<f64>,
    #[serde(default)]
    pub monthly_usd: Option<f64>,
    /// Optional open map of arbitrary `budget_window -> limit_usd` (e.g. `"hourly"`, `"session"`).
    #[serde(default)]
    pub window_limits: BTreeMap<String, f64>,
    #[serde(default = "default_ask")]
    pub on_exceed: String,
    /// Optional `"global"` or `"actor"` hint when both actor and global spend snapshots are provided.
    #[serde(default)]
    pub scope: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct PaymentApprovalConfig {
    #[serde(default = "default_payment_kind")]
    pub approval_kind: String,
    #[serde(default = "default_owner_roles")]
    pub required_grantor_roles: Vec<String>,
    #[serde(default = "default_true_bool")]
    pub forbid_self_grant: bool,
    #[serde(default = "default_max_ttl")]
    pub default_max_ttl_seconds: u64,
    #[serde(default)]
    pub purchase_tool_patterns: Vec<String>,
    #[serde(default)]
    pub purchase_verb_patterns: Vec<String>,
    #[serde(default)]
    pub refusal_reasons: BTreeMap<String, String>,
}

fn default_payment_kind() -> String {
    "payment".to_string()
}
fn default_owner_roles() -> Vec<String> {
    vec!["owner".to_string()]
}
fn default_true_bool() -> bool {
    true
}
fn default_max_ttl() -> u64 {
    300
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct ToolPolicyTable {
    #[serde(default = "default_ask")]
    pub default_policy: String,
    #[serde(default = "default_dnd_states")]
    pub dnd_states: Vec<String>,
    #[serde(default = "default_off")]
    pub on_dnd: String,
    #[serde(default)]
    pub modes: Vec<DecisionModeSpec>,
    #[serde(default)]
    pub rules: Vec<ToolPolicyRule>,
    #[serde(default)]
    pub budgets: Vec<SpendBudget>,
    #[serde(default)]
    pub taint_firewall: Option<TaintFirewallConfig>,
    #[serde(default)]
    pub payment_approval: Option<PaymentApprovalConfig>,
}

impl Default for ToolPolicyTable {
    fn default() -> Self {
        default_tool_policy().clone()
    }
}

pub fn default_tool_policy() -> &'static ToolPolicyTable {
    static TABLE: OnceLock<ToolPolicyTable> = OnceLock::new();
    TABLE.get_or_init(|| {
        serde_json::from_str::<ToolPolicyTable>(DEFAULT_TOOL_POLICIES_JSON)
            .expect("shipped read-data/tool-policies.json must parse")
    })
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct SpendSnapshot {
    #[serde(default)]
    pub daily: f64,
    #[serde(default)]
    pub weekly: f64,
    #[serde(default)]
    pub monthly: f64,
    /// Optional open map of arbitrary `budget_window -> spent_usd`.
    #[serde(default)]
    pub windows: BTreeMap<String, f64>,
}

impl SpendSnapshot {
    fn is_valid(&self) -> bool {
        let valid_num = |v: f64| v.is_finite() && v >= 0.0;
        valid_num(self.daily)
            && valid_num(self.weekly)
            && valid_num(self.monthly)
            && self.windows.values().all(|&v| valid_num(v))
    }

    fn spent_for_window(&self, window: &str) -> f64 {
        match window {
            "daily" => self.daily,
            "weekly" => self.weekly,
            "monthly" => self.monthly,
            other => self.windows.get(other).copied().unwrap_or(0.0),
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct ToolPolicyRequest {
    #[serde(default)]
    pub actor: String,
    #[serde(default)]
    pub tool: String,
    #[serde(default)]
    pub verb: String,
    #[serde(default)]
    pub cost_usd: f64,
    #[serde(default)]
    pub availability_state: Option<String>,
    #[serde(default)]
    pub spent: SpendSnapshot,
    #[serde(default)]
    pub global_spent: Option<SpendSnapshot>,
    #[serde(default)]
    pub policy: Option<ToolPolicyTable>,
    #[serde(default)]
    pub taint_sources: Vec<String>,
    #[serde(default)]
    pub speaker_verified: Option<bool>,
    #[serde(default)]
    pub speaker_similarity: Option<f64>,
    #[serde(default)]
    pub approval_grant_id: Option<String>,
    #[serde(default)]
    pub scope: Option<String>,
    #[serde(default)]
    pub payment_approval: Option<PaymentApprovalGrant>,
    #[serde(default)]
    pub enforce_payment_approval: bool,
    #[serde(default)]
    pub owner_actor_id: Option<String>,
    #[serde(default)]
    pub merchant: Option<String>,
    #[serde(default)]
    pub now: Option<f64>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize, Serialize)]
pub struct BudgetRemaining {
    pub daily: Option<f64>,
    pub weekly: Option<f64>,
    pub monthly: Option<f64>,
    #[serde(flatten, default, skip_serializing_if = "BTreeMap::is_empty")]
    pub windows: BTreeMap<String, f64>,
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
pub struct ToolPolicyResponse {
    pub decision: String,
    pub matched_rule_id: Option<String>,
    pub budget_remaining: BudgetRemaining,
    pub reason: String,
    pub elapsed_us: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approval_kind: Option<String>,
}

// ------------------------------------------------------------------ Iterative Glob Matcher

/// Case-insensitive glob matcher supporting `*` (0+ chars) and `?` (single char).
/// Iterative two-pointer implementation: linear typical time, zero allocations for ASCII,
/// and immune to catastrophic backtracking.
pub fn glob_match(pattern: &str, text: &str) -> bool {
    if pattern == "*" {
        return true;
    }
    if pattern.is_ascii() && text.is_ascii() {
        return glob_match_ascii(pattern.as_bytes(), text.as_bytes());
    }
    let pat: Vec<char> = pattern.chars().flat_map(|c| c.to_lowercase()).collect();
    let txt: Vec<char> = text.chars().flat_map(|c| c.to_lowercase()).collect();
    glob_match_chars(&pat, &txt)
}

fn glob_match_ascii(pat: &[u8], txt: &[u8]) -> bool {
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < txt.len() {
        if pi < pat.len() && (pat[pi] == b'?' || pat[pi].eq_ignore_ascii_case(&txt[ti])) {
            pi += 1;
            ti += 1;
        } else if pi < pat.len() && pat[pi] == b'*' {
            star_pi = Some(pi);
            pi += 1;
            star_ti = ti;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while pi < pat.len() && pat[pi] == b'*' {
        pi += 1;
    }
    pi == pat.len()
}

fn glob_match_chars(pat: &[char], txt: &[char]) -> bool {
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_pi: Option<usize> = None;
    let mut star_ti = 0usize;

    while ti < txt.len() {
        if pi < pat.len() && (pat[pi] == '?' || pat[pi] == txt[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < pat.len() && pat[pi] == '*' {
            star_pi = Some(pi);
            pi += 1;
            star_ti = ti;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while pi < pat.len() && pat[pi] == '*' {
        pi += 1;
    }
    pi == pat.len()
}

fn pattern_specificity(pat: &str) -> u32 {
    if pat == "*" {
        return 0;
    }
    let mut has_wildcard = false;
    let mut literals = 0u32;
    for ch in pat.chars() {
        if ch == '*' || ch == '?' {
            has_wildcard = true;
        } else {
            literals += 1;
        }
    }
    if !has_wildcard {
        10_000 + literals
    } else {
        literals * 10
    }
}

fn round_usd(v: f64) -> f64 {
    let clamped = if v <= 0.0 || !v.is_finite() { 0.0 } else { v };
    let rounded = (clamped * 1_000_000_000.0).round() / 1_000_000_000.0;
    if rounded == 0.0 {
        0.0
    } else {
        rounded
    }
}

fn push_reason(reasons: &mut Vec<String>, msg: impl Into<String>) {
    let s = msg.into();
    if !s.is_empty() {
        reasons.push(s);
    }
}

fn min_opt(slot: &mut Option<f64>, val: f64) {
    *slot = Some(match *slot {
        Some(prev) => prev.min(val),
        None => val,
    });
}

fn select_spend_snapshot<'a>(budget: &SpendBudget, req: &'a ToolPolicyRequest) -> &'a SpendSnapshot {
    let is_global = match budget.scope.as_deref().map(|s| s.trim().to_ascii_lowercase()) {
        Some(ref s) if s == "global" => true,
        Some(ref s) if s == "actor" => false,
        _ => budget.actor_pattern == "*",
    };
    if is_global {
        req.global_spent.as_ref().unwrap_or(&req.spent)
    } else {
        &req.spent
    }
}

// ------------------------------------------------------------------ Core Evaluator

pub fn evaluate_tool_policy(req: &ToolPolicyRequest) -> ToolPolicyResponse {
    let t0 = Instant::now();
    let policy = req.policy.as_ref().unwrap_or_else(|| default_tool_policy());
    let modes = effective_modes(policy);
    let mut reasons: Vec<String> = Vec::new();

    // 1. Validate numeric inputs (fail closed on NaN, infinity, or negative values).
    if !req.cost_usd.is_finite() || req.cost_usd < 0.0 {
        return ToolPolicyResponse {
            decision: strictest_mode(modes).id,
            matched_rule_id: None,
            budget_remaining: BudgetRemaining::default(),
            reason: "invalid cost_usd (must be finite and >= 0)".to_string(),
            elapsed_us: t0.elapsed().as_micros() as u64,
            approval_kind: None,
        };
    }
    if !req.spent.is_valid()
        || req
            .global_spent
            .as_ref()
            .map(|g| !g.is_valid())
            .unwrap_or(false)
    {
        return ToolPolicyResponse {
            decision: strictest_mode(modes).id,
            matched_rule_id: None,
            budget_remaining: BudgetRemaining::default(),
            reason: "invalid spend snapshot (values must be finite and >= 0)".to_string(),
            elapsed_us: t0.elapsed().as_micros() as u64,
            approval_kind: None,
        };
    }

    // 2. Match highest-priority, most-specific rule (tie-break: stricter mode rank, then earlier index).
    let mut best_idx: Option<usize> = None;
    let mut best_key: Option<(i64, u32, i32)> = None;
    for (idx, rule) in policy.rules.iter().enumerate() {
        if glob_match(&rule.actor_pattern, &req.actor)
            && glob_match(&rule.tool_pattern, &req.tool)
            && glob_match(&rule.verb_pattern, &req.verb)
        {
            let spec = pattern_specificity(&rule.actor_pattern)
                + pattern_specificity(&rule.tool_pattern)
                + pattern_specificity(&rule.verb_pattern);
            let (mode, _) = parse_open_mode(modes, &rule.mode, "ask");
            let key = (rule.priority, spec, mode.rank);
            if best_key.map(|bk| key > bk).unwrap_or(true) {
                best_key = Some(key);
                best_idx = Some(idx);
            }
        }
    }

    let (mut decision, matched_rule_id, matched_rule) = match best_idx {
        Some(idx) => {
            let rule = &policy.rules[idx];
            let rid = if rule.id.trim().is_empty() {
                format!("rule[{idx}]")
            } else {
                rule.id.clone()
            };
            let (mode, valid) = parse_open_mode(modes, &rule.mode, "ask");
            if !valid {
                push_reason(
                    &mut reasons,
                    format!("rule '{}' has unrecognized mode '{}'; defaulted to {}", rid, rule.mode, mode.as_str()),
                );
            } else {
                push_reason(&mut reasons, format!("matched rule '{}' ({})", rid, mode.as_str()));
            }
            (mode, Some(rid), Some(rule))
        }
        None => {
            let (mode, valid) = parse_open_mode(modes, &policy.default_policy, "ask");
            if !valid {
                push_reason(
                    &mut reasons,
                    format!(
                        "no rule matched; unrecognized default_policy '{}' defaulted to {}",
                        policy.default_policy,
                        mode.as_str()
                    ),
                );
            } else {
                push_reason(&mut reasons, format!("default policy ({})", mode.as_str()));
            }
            (mode, None, None)
        }
    };

    // 3. Enforce availability / DND gating when matched rule sets `require_not_dnd: true`.
    if let Some(rule) = matched_rule {
        if rule.require_not_dnd {
            if let Some(state_raw) = req.availability_state.as_deref() {
                let state = state_raw.trim();
                if !state.is_empty() && policy.dnd_states.iter().any(|pat| glob_match(pat, state)) {
                    let on_dnd_raw = rule.on_dnd.as_deref().unwrap_or(&policy.on_dnd);
                    let (dnd_mode, _) = parse_open_mode(modes, on_dnd_raw, "off");
                    let dnd_label = dnd_mode.id.clone();
                    decision = decision.combine(dnd_mode);
                    let rid = matched_rule_id.as_deref().unwrap_or("rule");
                    push_reason(
                        &mut reasons,
                        format!(
                            "availability state '{}' gates rule '{}' (require_not_dnd -> {})",
                            state, rid, dnd_label
                        ),
                    );
                }
            }
        }

        // 4. Enforce per-call cost limit if configured on the matched rule.
        if let Some(cap) = rule.max_cost_usd_per_call {
            if !cap.is_finite() || cap < 0.0 {
                decision = strictest_mode(modes);
                push_reason(&mut reasons, "invalid max_cost_usd_per_call in matched rule");
            } else if req.cost_usd > cap + FLOAT_EPS {
                let esc_raw = rule.on_cost_exceed.as_deref().unwrap_or("ask");
                let (esc, _) = parse_open_mode(modes, esc_raw, "ask");
                let esc_label = esc.id.clone();
                decision = decision.combine(esc);
                push_reason(
                    &mut reasons,
                    format!(
                        "call cost ${:.4} exceeds per-call limit ${:.4} (-> {})",
                        req.cost_usd, cap, esc_label
                    ),
                );
            }
        }
    }

    // 5. Enforce all matching spend budgets (per-actor and global simultaneously).
    let mut matching_budgets: Vec<&SpendBudget> = Vec::new();
    for budget in &policy.budgets {
        if glob_match(&budget.actor_pattern, &req.actor)
            && glob_match(&budget.tool_pattern, &req.tool)
        {
            matching_budgets.push(budget);
        }
    }

    for budget in &matching_budgets {
        let spend = select_spend_snapshot(budget, req);
        let (on_exceed, valid_exc) = parse_open_mode(modes, &budget.on_exceed, "ask");
        let bid = if budget.id.trim().is_empty() {
            budget.actor_pattern.as_str()
        } else {
            budget.id.as_str()
        };

        let mut check_window = |win_name: &str, limit_opt: Option<f64>| {
            let Some(limit) = limit_opt else {
                return;
            };
            if !limit.is_finite() || limit < 0.0 {
                decision = strictest_mode(modes);
                push_reason(&mut reasons, format!("budget '{}' has invalid {} limit", bid, win_name));
                return;
            }
            let cur = spend.spent_for_window(win_name);
            if cur + req.cost_usd > limit + FLOAT_EPS {
                let exc_label = on_exceed.id.clone();
                decision = decision.clone().combine(on_exceed.clone());
                let suffix = if valid_exc { "" } else { " (unrecognized on_exceed defaulted to ask)" };
                push_reason(
                    &mut reasons,
                    format!(
                        "{} budget '{}' exceeded: spent ${:.4} + cost ${:.4} > limit ${:.4} (-> {}){}",
                        win_name, bid, cur, req.cost_usd, limit, exc_label, suffix
                    ),
                );
            }
        };

        check_window("daily", budget.daily_usd);
        check_window("weekly", budget.weekly_usd);
        check_window("monthly", budget.monthly_usd);
        for (win_name, &limit) in &budget.window_limits {
            check_window(win_name, Some(limit));
        }
    }

    // 5b. Monotonic fail-closed taint firewall clamp (SPEC 01)
    if let Some(tf) = policy
        .taint_firewall
        .as_ref()
        .or_else(|| default_tool_policy().taint_firewall.as_ref())
    {
        let matched_untrusted: Vec<&str> = req
            .taint_sources
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty() && tf.untrusted_sources.iter().any(|pat| glob_match(pat, s)))
            .collect();
        let is_privileged = !req.verb.trim().is_empty()
            && tf
                .privileged_verbs
                .iter()
                .any(|pat| glob_match(pat, req.verb.trim()));

        if !matched_untrusted.is_empty() && is_privileged {
            let has_audio_taint = matched_untrusted.iter().any(|src| {
                if tf.audio_untrusted_sources.is_empty() {
                    *src == "ambient_audio" || *src == "call_audio"
                } else {
                    tf.audio_untrusted_sources
                        .iter()
                        .any(|pat| glob_match(pat, src))
                }
            });
            let min_sim = if tf.min_speaker_similarity_for_privileged.is_finite() {
                tf.min_speaker_similarity_for_privileged
            } else {
                0.72
            };
            let speaker_ok = req.speaker_verified == Some(true)
                && req
                    .speaker_similarity
                    .map(|s| s.is_finite() && s + FLOAT_EPS >= min_sim)
                    .unwrap_or(false);
            let has_grant = req
                .approval_grant_id
                .as_deref()
                .map(|g| !g.trim().is_empty())
                .unwrap_or(false);
            let scope_needs_biometric = req
                .scope
                .as_deref()
                .map(|sc| {
                    let trimmed = sc.trim();
                    !trimmed.is_empty()
                        && tf
                            .require_biometric_for_scopes
                            .iter()
                            .any(|pat| glob_match(pat, trimmed))
                })
                .unwrap_or(false);
            let (priv_mode, _) = parse_open_mode(modes, &tf.untrusted_privileged_mode, "ask");
            let (no_spk_mode, _) =
                parse_open_mode(modes, &tf.untrusted_without_speaker_auth_mode, "off");

            if has_grant && speaker_ok {
                if scope_needs_biometric {
                    decision = decision.combine(mode_by_id(modes, "ask", 1));
                    push_reason(
                        &mut reasons,
                        "taint_firewall:biometric_scope_requires_confirmation",
                    );
                } else {
                    let lbl = priv_mode.id.clone();
                    decision = decision.combine(priv_mode);
                    push_reason(
                        &mut reasons,
                        format!("taint_firewall:verified_speaker_with_grant_clamped (-> {lbl})"),
                    );
                }
            } else if has_audio_taint {
                let lbl = no_spk_mode.id.clone();
                decision = decision.combine(no_spk_mode);
                push_reason(
                    &mut reasons,
                    format!(
                        "taint_firewall:untrusted_data_cannot_invoke_privileged_action (sources=[{}], speaker_verified={:?} -> {})",
                        matched_untrusted.join(","),
                        req.speaker_verified,
                        lbl
                    ),
                );
            } else {
                let lbl = priv_mode.id.clone();
                decision = decision.combine(priv_mode);
                push_reason(
                    &mut reasons,
                    format!(
                        "taint_firewall:untrusted_data_cannot_invoke_privileged_action (sources=[{}] -> {})",
                        matched_untrusted.join(","),
                        lbl
                    ),
                );
            }
        }
    }

    // 5c. V72-2d payment approval integration (matching xdive ToolPolicyGate.evaluate)
    let mut approval_kind_out: Option<String> = None;
    if req.enforce_payment_approval || req.payment_approval.is_some() {
        let pay_res = check_payment_approval(&PaymentApprovalRequest {
            actor: req.actor.clone(),
            tool: req.tool.clone(),
            verb: req.verb.clone(),
            amount_usd: req.cost_usd,
            merchant: req.merchant.clone(),
            approval: req.payment_approval.clone(),
            owner_actor_id: req.owner_actor_id.clone(),
            now: req.now,
            policy: Some(policy.clone()),
        });
        if pay_res.is_purchase_action {
            approval_kind_out = Some(pay_res.approval_kind.clone());
            if !pay_res.allowed {
                decision = strictest_mode(modes);
                reasons.insert(0, pay_res.reason);
            } else if decision.as_str() == "ask" && req.payment_approval.is_some() {
                decision = mode_by_id(modes, "auto", 0);
                reasons.insert(0, pay_res.reason);
            }
        }
    }

    // 6. Compute tightest remaining budget across all matching budgets.
    let applied_cost = if decision.deducts_budget {
        req.cost_usd
    } else {
        0.0
    };
    let mut remaining = BudgetRemaining::default();

    for budget in &matching_budgets {
        let spend = select_spend_snapshot(budget, req);
        if let Some(limit) = budget.daily_usd {
            if limit.is_finite() && limit >= 0.0 {
                min_opt(&mut remaining.daily, round_usd(limit - (spend.daily + applied_cost)));
            }
        }
        if let Some(limit) = budget.weekly_usd {
            if limit.is_finite() && limit >= 0.0 {
                min_opt(&mut remaining.weekly, round_usd(limit - (spend.weekly + applied_cost)));
            }
        }
        if let Some(limit) = budget.monthly_usd {
            if limit.is_finite() && limit >= 0.0 {
                min_opt(&mut remaining.monthly, round_usd(limit - (spend.monthly + applied_cost)));
            }
        }
        for (win_name, &limit) in &budget.window_limits {
            if !limit.is_finite() || limit < 0.0 {
                continue;
            }
            let cur = spend.spent_for_window(win_name);
            let rem = round_usd(limit - (cur + applied_cost));
            match win_name.as_str() {
                "daily" => min_opt(&mut remaining.daily, rem),
                "weekly" => min_opt(&mut remaining.weekly, rem),
                "monthly" => min_opt(&mut remaining.monthly, rem),
                _ => {
                    remaining
                        .windows
                        .entry(win_name.clone())
                        .and_modify(|prev| *prev = prev.min(rem))
                        .or_insert(rem);
                }
            }
        }
    }

    ToolPolicyResponse {
        decision: decision.id,
        matched_rule_id,
        budget_remaining: remaining,
        reason: reasons.join("; "),
        elapsed_us: t0.elapsed().as_micros() as u64,
        approval_kind: approval_kind_out,
    }
}

// ------------------------------------------------------------------ V72-2d Payment Approval Gate

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PaymentApprovalGrant {
    pub approval_kind: String,
    pub granted_by: String,
    #[serde(default = "default_owner_role")]
    pub granted_by_role: String,
    #[serde(default)]
    pub grant_id: String,
    #[serde(default)]
    pub max_amount_usd: Option<f64>,
    #[serde(default = "default_wildcard")]
    pub allowed_tool_pattern: String,
    #[serde(default)]
    pub allowed_merchant: Option<String>,
    #[serde(default)]
    pub issued_at: Option<f64>,
    #[serde(default)]
    pub expires_at: Option<f64>,
    #[serde(default)]
    pub owner_actor_id: Option<String>,
}

fn default_owner_role() -> String {
    "owner".to_string()
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PaymentApprovalResult {
    pub allowed: bool,
    pub approval_kind: String,
    pub is_purchase_action: bool,
    pub reason: String,
    pub refusal_code: Option<String>,
    pub grant_id: Option<String>,
    pub elapsed_us: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PaymentApprovalRequest {
    pub actor: String,
    pub tool: String,
    pub verb: String,
    #[serde(default)]
    pub amount_usd: f64,
    #[serde(default)]
    pub merchant: Option<String>,
    #[serde(default)]
    pub approval: Option<PaymentApprovalGrant>,
    #[serde(default)]
    pub owner_actor_id: Option<String>,
    #[serde(default)]
    pub now: Option<f64>,
    #[serde(default)]
    pub policy: Option<ToolPolicyTable>,
}

pub fn is_purchase_action(tool: &str, verb: &str, policy: Option<&ToolPolicyTable>) -> bool {
    let pol = policy.unwrap_or_else(|| default_tool_policy());
    let Some(cfg) = pol
        .payment_approval
        .as_ref()
        .or_else(|| default_tool_policy().payment_approval.as_ref())
    else {
        return false;
    };
    cfg.purchase_tool_patterns.iter().any(|p| glob_match(p, tool))
        || cfg.purchase_verb_patterns.iter().any(|p| glob_match(p, verb))
}

fn current_unix_seconds() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

/// V72-2d: Enforce that every purchase/billing action by an AI/agent sits behind an explicit
/// owner-granted `approval_kind='payment'` grant.
pub fn check_payment_approval(req: &PaymentApprovalRequest) -> PaymentApprovalResult {
    let t0 = Instant::now();
    let pol = req.policy.as_ref().unwrap_or_else(|| default_tool_policy());
    let cfg = pol
        .payment_approval
        .as_ref()
        .or_else(|| default_tool_policy().payment_approval.as_ref());
    let required_kind = cfg
        .map(|c| c.approval_kind.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("payment")
        .to_string();

    if !is_purchase_action(&req.tool, &req.verb, Some(pol)) {
        return PaymentApprovalResult {
            allowed: true,
            approval_kind: required_kind,
            is_purchase_action: false,
            reason: "not a purchase action".to_string(),
            refusal_code: None,
            grant_id: None,
            elapsed_us: t0.elapsed().as_micros() as u64,
        };
    }

    let refuse = |code: &str, fallback: &str, grant_id: Option<String>| PaymentApprovalResult {
        allowed: false,
        approval_kind: required_kind.clone(),
        is_purchase_action: true,
        reason: cfg
            .and_then(|c| c.refusal_reasons.get(code).cloned())
            .unwrap_or_else(|| fallback.to_string()),
        refusal_code: Some(code.to_string()),
        grant_id,
        elapsed_us: t0.elapsed().as_micros() as u64,
    };

    if !req.amount_usd.is_finite() || req.amount_usd < 0.0 {
        return refuse("amount_exceeded", "Purchase refused: invalid purchase amount.", None);
    }

    let Some(grant) = req.approval.as_ref() else {
        return refuse(
            "missing_grant",
            "Purchase refused: requires owner payment approval grant.",
            None,
        );
    };
    let gid = if grant.grant_id.trim().is_empty() {
        None
    } else {
        Some(grant.grant_id.clone())
    };

    if grant.approval_kind.trim().to_ascii_lowercase() != required_kind.to_ascii_lowercase() {
        return refuse(
            "wrong_approval_kind",
            "Purchase refused: grant approval_kind does not match required 'payment'.",
            gid,
        );
    }

    let allowed_roles: Vec<String> = cfg
        .map(|c| {
            c.required_grantor_roles
                .iter()
                .map(|r| r.trim().to_ascii_lowercase())
                .collect()
        })
        .filter(|v: &Vec<String>| !v.is_empty())
        .unwrap_or_else(|| vec!["owner".to_string()]);
    let eff_owner = req
        .owner_actor_id
        .as_deref()
        .or(grant.owner_actor_id.as_deref());

    if grant.granted_by.trim().is_empty()
        || !allowed_roles.contains(&grant.granted_by_role.trim().to_ascii_lowercase())
    {
        return refuse(
            "unauthorized_grantor",
            "Purchase refused: only owner may grant payment approval.",
            gid,
        );
    }
    if let Some(owner) = eff_owner {
        if grant.granted_by.trim() != owner.trim() {
            return refuse(
                "unauthorized_grantor",
                "Purchase refused: grantor does not match owner identity.",
                gid,
            );
        }
    }

    if cfg.map(|c| c.forbid_self_grant).unwrap_or(true)
        && !req.actor.trim().is_empty()
        && grant.granted_by.trim() == req.actor.trim()
        && eff_owner.map(|o| req.actor.trim() != o.trim()).unwrap_or(true)
    {
        return refuse(
            "self_grant",
            "Purchase refused: actor cannot self-grant payment approval.",
            gid,
        );
    }

    let ts_now = req.now.unwrap_or_else(current_unix_seconds);
    if let Some(exp) = grant.expires_at {
        if !exp.is_finite() || !ts_now.is_finite() || ts_now > exp {
            return refuse(
                "expired_grant",
                "Purchase refused: payment approval grant expired.",
                gid,
            );
        }
    }

    if let Some(cap) = grant.max_amount_usd {
        if !cap.is_finite() || cap < 0.0 || req.amount_usd > cap + FLOAT_EPS {
            return refuse(
                "amount_exceeded",
                "Purchase refused: amount exceeds approved payment cap.",
                gid,
            );
        }
    }

    let tool_pat = if grant.allowed_tool_pattern.trim().is_empty() {
        "*"
    } else {
        grant.allowed_tool_pattern.as_str()
    };
    if !glob_match(tool_pat, &req.tool) {
        return refuse(
            "target_mismatch",
            "Purchase refused: tool not covered by payment grant.",
            gid,
        );
    }

    if let (Some(gm), Some(rm)) = (grant.allowed_merchant.as_deref(), req.merchant.as_deref()) {
        if gm.trim().to_ascii_lowercase() != rm.trim().to_ascii_lowercase() {
            return refuse(
                "target_mismatch",
                "Purchase refused: merchant not covered by payment grant.",
                gid,
            );
        }
    }

    PaymentApprovalResult {
        allowed: true,
        approval_kind: required_kind.clone(),
        is_purchase_action: true,
        reason: format!(
            "payment approved by owner '{}' (approval_kind='{}')",
            grant.granted_by, required_kind
        ),
        refusal_code: None,
        grant_id: gid,
        elapsed_us: t0.elapsed().as_micros() as u64,
    }
}

// ------------------------------------------------------------------ Monotonic SpendLedger

fn utc_window_keys(ts_secs: f64) -> (String, String, String) {
    let secs = ts_secs.trunc() as i64;
    let dt = DateTime::<Utc>::from_timestamp(secs, 0).unwrap_or_else(Utc::now);
    let iso = dt.iso_week();
    (
        dt.format("%Y-%m-%d").to_string(),
        format!("{:04}-W{:02}", iso.year(), iso.week()),
        dt.format("%Y-%m").to_string(),
    )
}

/// Monotonic spend ledger tracking per-actor and global spend across UTC daily/weekly/monthly
/// and arbitrary custom windows, with `(mtime_ns, size)` disk-change sync and optional JSONL persistence.
#[derive(Debug, Default)]
pub struct SpendLedger {
    pub path: Option<PathBuf>,
    actor_totals: BTreeMap<(String, String, String), f64>,
    global_totals: BTreeMap<(String, String), f64>,
    loaded_stat: Option<(i64, i64, u64)>,
}

fn file_stat_sig(path: &Path) -> Option<(i64, i64, u64)> {
    let md = fs::metadata(path).ok()?;
    Some((md.mtime(), md.mtime_nsec(), md.size()))
}

impl SpendLedger {
    pub fn new(path: Option<PathBuf>) -> Self {
        let mut ledger = Self {
            path,
            actor_totals: BTreeMap::new(),
            global_totals: BTreeMap::new(),
            loaded_stat: None,
        };
        if ledger.path.as_ref().map(|p| p.is_file()).unwrap_or(false) {
            let _ = ledger.reload_from_disk();
        }
        ledger
    }

    pub fn sync_from_disk(&mut self) {
        let Some(ref path) = self.path else {
            return;
        };
        if !path.is_file() {
            return;
        }
        let sig = file_stat_sig(path);
        if sig != self.loaded_stat {
            let _ = self.reload_from_disk();
        }
    }

    pub fn reload_from_disk(&mut self) -> Result<(), String> {
        let Some(ref path) = self.path else {
            return Ok(());
        };
        if !path.is_file() {
            return Ok(());
        }
        let sig = file_stat_sig(path);
        let raw = fs::read_to_string(path).map_err(|e| e.to_string())?;
        self.actor_totals.clear();
        self.global_totals.clear();
        for line in raw.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(row) = serde_json::from_str::<serde_json::Value>(trimmed) else {
                continue;
            };
            let Some(cost) = row.get("cost_usd").and_then(|v| v.as_f64()) else {
                continue;
            };
            if !cost.is_finite() || cost < 0.0 {
                continue;
            }
            let actor = row
                .get("actor")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if let Some(buckets) = row.get("buckets").and_then(|v| v.as_object()) {
                let bmap: BTreeMap<String, String> = buckets
                    .iter()
                    .map(|(k, v)| (k.clone(), v.as_str().unwrap_or("").to_string()))
                    .collect();
                self.apply_buckets(&actor, cost, &bmap);
            } else {
                let ts = row
                    .get("ts")
                    .and_then(|v| v.as_f64())
                    .unwrap_or_else(current_unix_seconds);
                let (d, w, m) = utc_window_keys(ts);
                let bmap = BTreeMap::from([
                    ("daily".to_string(), d),
                    ("weekly".to_string(), w),
                    ("monthly".to_string(), m),
                ]);
                self.apply_buckets(&actor, cost, &bmap);
            }
        }
        self.loaded_stat = sig;
        Ok(())
    }

    fn apply_buckets(&mut self, actor: &str, cost_usd: f64, buckets: &BTreeMap<String, String>) {
        for (win, bucket) in buckets {
            *self
                .actor_totals
                .entry((actor.to_string(), win.clone(), bucket.clone()))
                .or_insert(0.0) += cost_usd;
            *self
                .global_totals
                .entry((win.clone(), bucket.clone()))
                .or_insert(0.0) += cost_usd;
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn record(
        &mut self,
        actor: &str,
        tool: &str,
        verb: &str,
        cost_usd: f64,
        ts: Option<f64>,
        custom_windows: Option<&BTreeMap<String, String>>,
        decision: Option<&str>,
        matched_rule_id: Option<&str>,
    ) -> Result<SpendSnapshot, String> {
        self.sync_from_disk();
        if !cost_usd.is_finite() || cost_usd < 0.0 {
            return Err("cost_usd must be finite and >= 0".to_string());
        }
        let now = ts.unwrap_or_else(current_unix_seconds);
        let (d, w, m) = utc_window_keys(now);
        let mut buckets = BTreeMap::from([
            ("daily".to_string(), d),
            ("weekly".to_string(), w),
            ("monthly".to_string(), m),
        ]);
        if let Some(cw) = custom_windows {
            for (k, v) in cw {
                buckets.insert(k.clone(), v.clone());
            }
        }
        if let Some(ref path) = self.path {
            if let Some(parent) = path.parent() {
                if !parent.as_os_str().is_empty() {
                    fs::create_dir_all(parent).map_err(|e| e.to_string())?;
                }
            }
            let mut entry = serde_json::json!({
                "ts": now,
                "actor": actor,
                "tool": tool,
                "verb": verb,
                "cost_usd": cost_usd,
                "buckets": buckets,
            });
            if let Some(obj) = entry.as_object_mut() {
                if let Some(dec) = decision {
                    obj.insert("decision".to_string(), serde_json::json!(dec));
                }
                if let Some(rid) = matched_rule_id {
                    obj.insert("matched_rule_id".to_string(), serde_json::json!(rid));
                }
            }
            let mut f = OpenOptions::new()
                .create(true)
                .append(true)
                .open(path)
                .map_err(|e| e.to_string())?;
            writeln!(f, "{}", serde_json::to_string(&entry).unwrap_or_default())
                .map_err(|e| e.to_string())?;
            f.flush().map_err(|e| e.to_string())?;
            self.loaded_stat = file_stat_sig(path);
        }
        self.apply_buckets(actor, cost_usd, &buckets);
        Ok(self.actor_spent(actor, Some(now), custom_windows))
    }

    pub fn actor_spent(
        &mut self,
        actor: &str,
        ts: Option<f64>,
        custom_windows: Option<&BTreeMap<String, String>>,
    ) -> SpendSnapshot {
        self.sync_from_disk();
        let (d, w, m) = utc_window_keys(ts.unwrap_or_else(current_unix_seconds));
        let mut windows = BTreeMap::new();
        if let Some(cw) = custom_windows {
            for (k, b) in cw {
                let v = self
                    .actor_totals
                    .get(&(actor.to_string(), k.clone(), b.clone()))
                    .copied()
                    .unwrap_or(0.0);
                windows.insert(k.clone(), v);
            }
        }
        SpendSnapshot {
            daily: self
                .actor_totals
                .get(&(actor.to_string(), "daily".to_string(), d))
                .copied()
                .unwrap_or(0.0),
            weekly: self
                .actor_totals
                .get(&(actor.to_string(), "weekly".to_string(), w))
                .copied()
                .unwrap_or(0.0),
            monthly: self
                .actor_totals
                .get(&(actor.to_string(), "monthly".to_string(), m))
                .copied()
                .unwrap_or(0.0),
            windows,
        }
    }

    pub fn global_spent(
        &mut self,
        ts: Option<f64>,
        custom_windows: Option<&BTreeMap<String, String>>,
    ) -> SpendSnapshot {
        self.sync_from_disk();
        let (d, w, m) = utc_window_keys(ts.unwrap_or_else(current_unix_seconds));
        let mut windows = BTreeMap::new();
        if let Some(cw) = custom_windows {
            for (k, b) in cw {
                let v = self
                    .global_totals
                    .get(&(k.clone(), b.clone()))
                    .copied()
                    .unwrap_or(0.0);
                windows.insert(k.clone(), v);
            }
        }
        SpendSnapshot {
            daily: self
                .global_totals
                .get(&("daily".to_string(), d))
                .copied()
                .unwrap_or(0.0),
            weekly: self
                .global_totals
                .get(&("weekly".to_string(), w))
                .copied()
                .unwrap_or(0.0),
            monthly: self
                .global_totals
                .get(&("monthly".to_string(), m))
                .copied()
                .unwrap_or(0.0),
            windows,
        }
    }
}

#[allow(dead_code)]
fn _path_ref_marker(_: &Path) {}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_policy() -> ToolPolicyTable {
        ToolPolicyTable {
            default_policy: "ask".to_string(),
            dnd_states: vec!["dnd".to_string(), "lock".to_string()],
            on_dnd: "off".to_string(),
            modes: default_decision_modes(),
            rules: vec![
                ToolPolicyRule {
                    id: "read-auto".to_string(),
                    actor_pattern: "*".to_string(),
                    tool_pattern: "*".to_string(),
                    verb_pattern: "read*".to_string(),
                    mode: "auto".to_string(),
                    max_cost_usd_per_call: Some(0.10),
                    on_cost_exceed: None,
                    require_not_dnd: false,
                    on_dnd: None,
                    priority: 100,
                },
                ToolPolicyRule {
                    id: "notify-dnd-gated".to_string(),
                    actor_pattern: "*".to_string(),
                    tool_pattern: "notifier*".to_string(),
                    verb_pattern: "ping*".to_string(),
                    mode: "auto".to_string(),
                    max_cost_usd_per_call: Some(0.05),
                    on_cost_exceed: None,
                    require_not_dnd: true,
                    on_dnd: None,
                    priority: 200,
                },
                ToolPolicyRule {
                    id: "guest-no-write".to_string(),
                    actor_pattern: "guest:*".to_string(),
                    tool_pattern: "*".to_string(),
                    verb_pattern: "write*".to_string(),
                    mode: "off".to_string(),
                    max_cost_usd_per_call: None,
                    on_cost_exceed: None,
                    require_not_dnd: false,
                    on_dnd: None,
                    priority: 300,
                },
            ],
            budgets: vec![
                SpendBudget {
                    id: "global-cap".to_string(),
                    actor_pattern: "*".to_string(),
                    tool_pattern: "*".to_string(),
                    daily_usd: Some(10.0),
                    weekly_usd: Some(40.0),
                    monthly_usd: Some(100.0),
                    window_limits: BTreeMap::new(),
                    on_exceed: "ask".to_string(),
                    scope: Some("global".to_string()),
                },
                SpendBudget {
                    id: "guest-hard-cap".to_string(),
                    actor_pattern: "guest:*".to_string(),
                    tool_pattern: "*".to_string(),
                    daily_usd: Some(1.0),
                    weekly_usd: Some(3.0),
                    monthly_usd: Some(5.0),
                    window_limits: BTreeMap::from([("hourly".to_string(), 0.25)]),
                    on_exceed: "off".to_string(),
                    scope: Some("actor".to_string()),
                },
            ],
            taint_firewall: default_tool_policy().taint_firewall.clone(),
            payment_approval: default_tool_policy().payment_approval.clone(),
        }
    }

    #[test]
    fn default_shipped_tool_policies_parses_and_evaluates() {
        let pol = default_tool_policy();
        assert_eq!(pol.default_policy, "ask");
        assert!(!pol.rules.is_empty());
        assert!(!pol.budgets.is_empty());

        let resp = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:alice".to_string(),
            tool: "storage".to_string(),
            verb: "read_item".to_string(),
            cost_usd: 0.01,
            availability_state: Some("open".to_string()),
            ..Default::default()
        });
        assert_eq!(resp.decision, "auto");
        assert_eq!(resp.matched_rule_id.as_deref(), Some("safe-read-auto"));
        assert!((resp.budget_remaining.daily.unwrap() - 9.99).abs() < 1e-6);
    }

    #[test]
    fn glob_matcher_handles_wildcards_case_unicode_and_adversarial_inputs() {
        assert!(glob_match("*", ""));
        assert!(glob_match("*", "anything"));
        assert!(glob_match("read*", "READ_FILE"));
        assert!(glob_match("a?c", "AbC"));
        assert!(!glob_match("a?c", "ac"));
        assert!(glob_match("*mail*", "send_email_draft"));
        assert!(glob_match("héllo*", "HÉLLO_world"));
        // ReDoS-style adversarial input finishes instantaneously
        let long_a = "a".repeat(200);
        assert!(!glob_match("*a*a*a*a*a*a*a*a*b", &long_a));
    }

    #[test]
    fn dnd_and_lock_gating_blocks_require_not_dnd_rules() {
        let pol = sample_policy();
        // Open state -> auto
        let open = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:bob".to_string(),
            tool: "notifier_v2".to_string(),
            verb: "ping_screen".to_string(),
            cost_usd: 0.0,
            availability_state: Some("open".to_string()),
            policy: Some(pol.clone()),
            ..Default::default()
        });
        assert_eq!(open.decision, "auto");

        // DND and lock -> off
        for state in ["dnd", "DND", "lock", "LOCK"] {
            let gated = evaluate_tool_policy(&ToolPolicyRequest {
                actor: "actor:bob".to_string(),
                tool: "notifier_v2".to_string(),
                verb: "ping_screen".to_string(),
                cost_usd: 0.0,
                availability_state: Some(state.to_string()),
                policy: Some(pol.clone()),
                ..Default::default()
            });
            assert_eq!(gated.decision, "off", "state={state}");
            assert!(gated.reason.contains("require_not_dnd"));
        }

        // Rule without require_not_dnd still runs in DND
        let non_dnd = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:bob".to_string(),
            tool: "fs".to_string(),
            verb: "read_note".to_string(),
            cost_usd: 0.0,
            availability_state: Some("dnd".to_string()),
            policy: Some(pol),
            ..Default::default()
        });
        assert_eq!(non_dnd.decision, "auto");
    }

    #[test]
    fn spend_budgets_per_call_daily_weekly_monthly_and_open_custom_windows() {
        let pol = sample_policy();

        // Per-call cap exceeded ($0.20 > $0.10) escalates auto -> ask
        let over_call = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:alice".to_string(),
            tool: "fs".to_string(),
            verb: "read_blob".to_string(),
            cost_usd: 0.20,
            policy: Some(pol.clone()),
            ..Default::default()
        });
        assert_eq!(over_call.decision, "ask");
        assert!(over_call.reason.contains("per-call limit"));

        // Guest exceeds open custom "hourly" window ($0.20 + $0.08 > $0.25) -> off
        let over_hourly = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "guest:eve".to_string(),
            tool: "fs".to_string(),
            verb: "read_doc".to_string(),
            cost_usd: 0.08,
            spent: SpendSnapshot {
                daily: 0.20,
                weekly: 0.20,
                monthly: 0.20,
                windows: BTreeMap::from([("hourly".to_string(), 0.20)]),
            },
            global_spent: Some(SpendSnapshot {
                daily: 1.0,
                weekly: 2.0,
                monthly: 3.0,
                windows: BTreeMap::new(),
            }),
            policy: Some(pol.clone()),
            ..Default::default()
        });
        assert_eq!(over_hourly.decision, "off");
        assert!(over_hourly.reason.contains("hourly budget"));
        assert_eq!(over_hourly.budget_remaining.windows.get("hourly"), Some(&0.05));
        assert_eq!(over_hourly.budget_remaining.daily, Some(0.8));

        // Global budget exceeded even when actor spend is low -> escalates to ask
        let over_global = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:alice".to_string(),
            tool: "fs".to_string(),
            verb: "read_doc".to_string(),
            cost_usd: 0.05,
            spent: SpendSnapshot {
                daily: 0.50,
                weekly: 1.0,
                monthly: 2.0,
                windows: BTreeMap::new(),
            },
            global_spent: Some(SpendSnapshot {
                daily: 9.98,
                weekly: 15.0,
                monthly: 30.0,
                windows: BTreeMap::new(),
            }),
            policy: Some(pol),
            ..Default::default()
        });
        assert_eq!(over_global.decision, "ask");
        assert!(over_global.reason.contains("daily budget 'global-cap' exceeded"));
    }

    #[test]
    fn negative_or_nan_inputs_fail_closed_to_off() {
        let neg = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:a".to_string(),
            tool: "t".to_string(),
            verb: "read".to_string(),
            cost_usd: -1.0,
            ..Default::default()
        });
        assert_eq!(neg.decision, "off");

        let nan = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:a".to_string(),
            tool: "t".to_string(),
            verb: "read".to_string(),
            cost_usd: f64::NAN,
            ..Default::default()
        });
        assert_eq!(nan.decision, "off");
    }

    #[test]
    fn benchmark_tool_policy_under_10_microseconds() {
        let pol = sample_policy();
        let reqs = vec![
            ToolPolicyRequest {
                actor: "actor:alice".to_string(),
                tool: "docs".to_string(),
                verb: "read_page".to_string(),
                cost_usd: 0.01,
                availability_state: Some("open".to_string()),
                spent: SpendSnapshot { daily: 1.0, weekly: 5.0, monthly: 10.0, ..Default::default() },
                policy: Some(pol.clone()),
                ..Default::default()
            },
            ToolPolicyRequest {
                actor: "actor:bob".to_string(),
                tool: "notifier_desktop".to_string(),
                verb: "ping_user".to_string(),
                cost_usd: 0.0,
                availability_state: Some("dnd".to_string()),
                policy: Some(pol.clone()),
                ..Default::default()
            },
            ToolPolicyRequest {
                actor: "guest:charlie".to_string(),
                tool: "repo".to_string(),
                verb: "write_file".to_string(),
                cost_usd: 0.02,
                availability_state: Some("open".to_string()),
                policy: Some(pol),
                ..Default::default()
            },
        ];
        // Warm up
        for r in &reqs {
            let _ = evaluate_tool_policy(r);
        }
        let iters = 10_000usize;
        let t0 = Instant::now();
        for i in 0..iters {
            let resp = evaluate_tool_policy(&reqs[i % reqs.len()]);
            assert!(!resp.decision.is_empty());
        }
        let avg_us = (t0.elapsed().as_secs_f64() * 1_000_000.0) / (iters as f64);
        // Debug builds are ~5-10x slower than release; verify < 100 us in debug, < 10 us in release
        let budget_us = if cfg!(debug_assertions) { 100.0 } else { 10.0 };
        assert!(avg_us < budget_us, "evaluate_tool_policy avg {avg_us:.3} us exceeded {budget_us} us");
    }

    #[test]
    fn taint_firewall_blocks_unverified_ambient_and_call_audio_privileged_actions() {
        // Even if a custom rule explicitly sets `send*` to `auto`, unverified ambient/call audio
        // MUST monotonically fail closed to `off`.
        let mut pol = default_tool_policy().clone();
        pol.rules.push(ToolPolicyRule {
            id: "dangerous-send-auto".to_string(),
            actor_pattern: "*".to_string(),
            tool_pattern: "*".to_string(),
            verb_pattern: "send*".to_string(),
            mode: "auto".to_string(),
            max_cost_usd_per_call: None,
            on_cost_exceed: None,
            require_not_dnd: false,
            on_dnd: None,
            priority: 999,
        });

        for src in ["ambient_audio", "call_audio"] {
            let resp = evaluate_tool_policy(&ToolPolicyRequest {
                actor: "actor:agent".to_string(),
                tool: "mailer".to_string(),
                verb: "send_email".to_string(),
                taint_sources: vec![src.to_string()],
                speaker_verified: Some(false),
                speaker_similarity: Some(0.41),
                policy: Some(pol.clone()),
                ..Default::default()
            });
            assert_eq!(resp.decision, "off", "source={src}");
            assert!(
                resp.reason
                    .contains("taint_firewall:untrusted_data_cannot_invoke_privileged_action"),
                "reason={}",
                resp.reason
            );
        }

        // Untrusted web_dom trying privileged verb without grant clamps auto -> ask
        let web_resp = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:agent".to_string(),
            tool: "mailer".to_string(),
            verb: "send_email".to_string(),
            taint_sources: vec!["web_dom".to_string()],
            policy: Some(pol.clone()),
            ..Default::default()
        });
        assert_eq!(web_resp.decision, "ask");
        assert!(web_resp
            .reason
            .contains("taint_firewall:untrusted_data_cannot_invoke_privileged_action"));

        // Safe read verb under ambient audio stays auto (non-privileged)
        let read_resp = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:agent".to_string(),
            tool: "docs".to_string(),
            verb: "read_note".to_string(),
            taint_sources: vec!["ambient_audio".to_string()],
            speaker_verified: Some(false),
            policy: Some(pol.clone()),
            ..Default::default()
        });
        assert_eq!(read_resp.decision, "auto");

        // Verified owner speaker (sim >= 0.72) + explicit approval grant stays `ask` (not `off`)
        let verified_resp = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:owner".to_string(),
            tool: "payments".to_string(),
            verb: "wire_funds".to_string(),
            taint_sources: vec!["ambient_audio".to_string()],
            speaker_verified: Some(true),
            speaker_similarity: Some(0.84),
            approval_grant_id: Some("grant:123".to_string()),
            scope: Some("payment".to_string()),
            policy: Some(pol),
            ..Default::default()
        });
        assert_eq!(verified_resp.decision, "ask");
        assert!(verified_resp
            .reason
            .contains("taint_firewall:biometric_scope_requires_confirmation"));
    }

    #[test]
    fn payment_approval_v72_2d_and_spend_ledger_monotonic() {
        assert!(is_purchase_action("tool:checkout-cart", "submit", None));
        assert!(is_purchase_action("browser", "pay_invoice", None));
        assert!(!is_purchase_action("docs", "read_page", None));

        // Missing grant refuses
        let no_grant = check_payment_approval(&PaymentApprovalRequest {
            actor: "agent:buyer".into(),
            tool: "checkout".into(),
            verb: "pay_order".into(),
            amount_usd: 25.0,
            ..Default::default()
        });
        assert!(!no_grant.allowed);
        assert_eq!(no_grant.refusal_code.as_deref(), Some("missing_grant"));

        // Self-grant refused
        let self_grant = check_payment_approval(&PaymentApprovalRequest {
            actor: "agent:buyer".into(),
            tool: "checkout".into(),
            verb: "pay_order".into(),
            amount_usd: 25.0,
            approval: Some(PaymentApprovalGrant {
                approval_kind: "payment".into(),
                granted_by: "agent:buyer".into(),
                granted_by_role: "owner".into(),
                max_amount_usd: Some(50.0),
                allowed_tool_pattern: "*".into(),
                ..Default::default()
            }),
            ..Default::default()
        });
        assert!(!self_grant.allowed);
        assert_eq!(self_grant.refusal_code.as_deref(), Some("self_grant"));

        // Valid owner grant succeeds
        let ok = check_payment_approval(&PaymentApprovalRequest {
            actor: "agent:buyer".into(),
            tool: "checkout".into(),
            verb: "pay_order".into(),
            amount_usd: 25.0,
            merchant: Some("Acme".into()),
            now: Some(1000.0),
            approval: Some(PaymentApprovalGrant {
                approval_kind: "payment".into(),
                granted_by: "person:owner".into(),
                granted_by_role: "owner".into(),
                grant_id: "record:payment-approval:1".into(),
                max_amount_usd: Some(50.0),
                allowed_tool_pattern: "*checkout*".into(),
                allowed_merchant: Some("acme".into()),
                expires_at: Some(1300.0),
                ..Default::default()
            }),
            ..Default::default()
        });
        assert!(ok.allowed);

        // SpendLedger persists, syncs external writes via (mtime,size), and records decision/rule_id
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("spend.jsonl");
        let mut ledger1 = SpendLedger::new(Some(path.clone()));
        let mut ledger2 = SpendLedger::new(Some(path.clone()));
        ledger1
            .record("actor:a", "llm", "decide", 0.25, Some(1_700_000_000.0), None, Some("auto"), Some("r-1"))
            .unwrap();
        ledger1
            .record("actor:b", "llm", "decide", 0.75, Some(1_700_000_000.0), None, Some("auto"), Some("r-2"))
            .unwrap();
        // ledger2 detects external appends via (mtime_ns, size) sync_from_disk!
        assert!((ledger2.actor_spent("actor:a", Some(1_700_000_000.0), None).daily - 0.25).abs() < 1e-9);
        assert!((ledger2.global_spent(Some(1_700_000_000.0), None).daily - 1.0).abs() < 1e-9);
        let raw_jsonl = fs::read_to_string(&path).unwrap();
        assert!(raw_jsonl.contains("\"decision\":\"auto\""));
        assert!(raw_jsonl.contains("\"matched_rule_id\":\"r-1\""));

        // Integrated V72-2d payment approval inside evaluate_tool_policy
        let blocked_buy = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "agent:buyer".into(),
            tool: "checkout".into(),
            verb: "pay_order".into(),
            cost_usd: 25.0,
            enforce_payment_approval: true,
            ..Default::default()
        });
        assert_eq!(blocked_buy.decision, "off");
        assert_eq!(blocked_buy.approval_kind.as_deref(), Some("payment"));

        // Pattern 81 open DATA mode extension (custom mode `"biometric"` with rank 10, zero Rust enum changes!)
        let mut custom_pol = sample_policy();
        custom_pol.modes.push(DecisionModeSpec {
            id: "biometric".into(),
            aliases: vec!["touch_id".into()],
            rank: 10,
            deducts_budget: false,
        });
        custom_pol.rules.push(ToolPolicyRule {
            id: "vault-bio".into(),
            actor_pattern: "*".into(),
            tool_pattern: "vault".into(),
            verb_pattern: "export*".into(),
            mode: "touch_id".into(),
            max_cost_usd_per_call: None,
            on_cost_exceed: None,
            require_not_dnd: false,
            on_dnd: None,
            priority: 999,
        });
        let bio_resp = evaluate_tool_policy(&ToolPolicyRequest {
            actor: "actor:alice".into(),
            tool: "vault".into(),
            verb: "export_keys".into(),
            policy: Some(custom_pol),
            ..Default::default()
        });
        assert_eq!(bio_resp.decision, "biometric");
    }
}
