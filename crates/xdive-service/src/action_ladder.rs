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

pub const DEFAULT_ACTION_LADDER_JSON: &str =
    include_str!("../../../tools/route-model-calls/read-data/action-execution-ladder.json");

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
    _task: &str,
    app: Option<&str>,
    explicit_domain: Option<&str>,
    available_interfaces: Option<&[String]>,
    extra_rungs: &[String],
) -> LadderResolution {
    let app_lc = app.map(|s| s.trim().to_ascii_lowercase()).filter(|s| !s.is_empty());

    // 1. Match app override by bundle ID or alias
    let matched_app_entry = app_lc.as_deref().and_then(|q| {
        config.apps.iter().find(|(bundle_id, desc)| {
            bundle_id.eq_ignore_ascii_case(q)
                || desc.aliases.iter().any(|a| a.eq_ignore_ascii_case(q))
        })
    });

    // Only explicit selections and configured app preferences inform a preview.
    let app = matched_app_entry.map(|(_, desc)| desc);
    let domain = explicit_domain.map(str::trim).filter(|id| config.domains.contains_key(*id));
    let matched_domain_id = domain
        .or_else(|| app.and_then(|d| d.domain.as_deref()).filter(|id| config.domains.contains_key(*id)))
        .unwrap_or("general").to_string();
    let mut ladder = app.filter(|_| domain.is_none())
        .map(|d| &d.ladder).filter(|order| !order.is_empty())
        .or_else(|| config.domains.get(&matched_domain_id).map(|d| &d.ladder).filter(|order| !order.is_empty()))
        .unwrap_or(&config.default_ladder).clone();

    // Inject extra/custom open-DATA rungs (e.g. "cdp") before screen_pixel!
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

    // Stable ordering preserves preferences within each group.
    if config.policy.structured_first {
        ladder.sort_by_key(|id| rung_is_screen(config, id));
    }

    // Filter by available_interfaces if caller declared them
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

    let guidance = if ladder.is_empty() {
        "No matching interface is available.".to_string()
    } else {
        format!("Available order of preference: {}. This preview grants no permission.", ladder.join(" -> "))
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

        // Explicit file preference takes precedence even in a browser.
        let fs_res = resolve_ladder(&cfg, "rename 20 files in folder", Some("Safari"), Some("filesystem"), None, &[]);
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
    fn text_is_neither_a_route_nor_permission() {
        let cfg = LadderConfig::default();
        for words in ["do not open a website", "draw a git branch", "🧑🏽‍💻 SQL", ""] {
            let res = resolve_ladder(&cfg, words, None, None, Some(&["mcp".into()]), &[]);
            assert_eq!(res.matched_domain.as_deref(), Some("general"));
            assert_eq!(res.ordered_rungs, ["mcp"]);
        }
        let none = resolve_ladder(&cfg, "rename files", None, None, Some(&[]), &[]);
        assert!(none.selected_rung_id.is_none());
    }
}
