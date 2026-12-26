//! What happens when something does not work a few times in a row. xDive's own workers are paused until somebody has looked;
//! any other AI is told to look itself, and is never left paused.

use super::{make_rpc_envelope, ComputerRpcHub, ComputerRpcInner};
use crate::state::now_epoch_ms;
use crate::target_resolver::load_target_resolver_policy;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};

const ESCALATION_POLICY_REL_PATH: &str =
    "tools/operate-a-computer-screen/read-data/escalation-policy.json";
const BUNDLE_ESCALATION_POLICY_REL_PATH: &str =
    "Contents/Resources/brain/tools/operate-a-computer-screen/read-data/escalation-policy.json";

/// When xDive's own workers are paused: rows of `tools/operate-a-computer-screen/read-data/escalation-policy.json`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EscalationPolicy {
    #[serde(default = "default_strike_limit")]
    pub strike_limit: u32,
    #[serde(default = "default_stall_timeout_ms")]
    pub stall_timeout_ms: u64,
    #[serde(default = "default_verify_timeout_ms")]
    pub verify_timeout_ms: u64,
    #[serde(default = "default_escalate_target")]
    pub escalate_target: String,
    #[serde(default = "default_true")]
    pub emit_overlay_on_escalate: bool,
    #[serde(default = "default_overlay_label")]
    pub overlay_label: String,
    #[serde(default = "default_true")]
    pub pause_auto_clicks_on_escalate: bool,
    #[serde(default = "default_max_failed_steps")]
    pub max_failed_steps_retained: usize,
    #[serde(default = "default_ax_snapshot_max")]
    pub ax_snapshot_max_elements: usize,
    #[serde(default = "default_true")]
    pub reset_on_verified_success: bool,
}

fn default_strike_limit() -> u32 {
    2
}
fn default_stall_timeout_ms() -> u64 {
    10_000
}
fn default_verify_timeout_ms() -> u64 {
    1_500
}
fn default_escalate_target() -> String {
    "coordinator".to_string()
}
fn default_overlay_label() -> String {
    "Needs review".to_string()
}
fn default_max_failed_steps() -> usize {
    2
}
fn default_ax_snapshot_max() -> usize {
    40
}
fn default_true() -> bool {
    true
}

impl Default for EscalationPolicy {
    fn default() -> Self {
        Self {
            strike_limit: default_strike_limit(),
            stall_timeout_ms: default_stall_timeout_ms(),
            verify_timeout_ms: default_verify_timeout_ms(),
            escalate_target: default_escalate_target(),
            emit_overlay_on_escalate: true,
            overlay_label: default_overlay_label(),
            pause_auto_clicks_on_escalate: true,
            max_failed_steps_retained: default_max_failed_steps(),
            ax_snapshot_max_elements: default_ax_snapshot_max(),
            reset_on_verified_success: true,
        }
    }
}

/// From `XDIVE_ESCALATION_POLICY_JSON`, else the tool's own file.
pub fn load_escalation_policy() -> EscalationPolicy {
    if let Ok(env_p) = std::env::var("XDIVE_ESCALATION_POLICY_JSON") {
        let p = PathBuf::from(env_p.trim());
        if let Some(pol) = load_escalation_policy_from(&p) {
            return pol;
        }
    }
    let mut roots: Vec<PathBuf> = Vec::new();
    if let Ok(r) = std::env::var("XDIVE_REPO_ROOT") {
        let trimmed = r.trim();
        if !trimmed.is_empty() {
            roots.push(PathBuf::from(trimmed));
        }
    }
    if let Ok(cwd) = std::env::current_dir() {
        roots.push(cwd.clone());
        for anc in cwd.ancestors().skip(1).take(4) {
            roots.push(anc.to_path_buf());
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        for anc in exe.ancestors().skip(1).take(5) {
            roots.push(anc.to_path_buf());
        }
    }
    for root in roots {
        for rel in [ESCALATION_POLICY_REL_PATH, BUNDLE_ESCALATION_POLICY_REL_PATH] {
            let p = root.join(rel);
            if let Some(pol) = load_escalation_policy_from(&p) {
                return pol;
            }
        }
    }
    EscalationPolicy::default()
}

pub fn load_escalation_policy_from(path: &Path) -> Option<EscalationPolicy> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<EscalationPolicy>(&raw).ok()
}

/// A step that did not work.
#[derive(Debug, Clone, Serialize)]
pub struct FailedStep {
    /// The same for the same step tried again.
    pub step_signature: String,
    pub line: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_role: Option<String>,
    #[serde(skip_serializing_if = "Value::is_null")]
    pub verified: Value,
    #[serde(skip_serializing_if = "Value::is_null")]
    pub matched_text: Value,
    pub reason: String,
    pub ts_ms: i64,
}

impl FailedStep {
    /// `seen`: what the app saw afterwards, `{verified, matched_text}`.
    pub(super) fn new(line: &str, expected_text: Option<String>, expected_role: Option<String>, seen: &Value, reason: String) -> Self {
        let plain = |text: Option<&str>| text.unwrap_or("").split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
        let step_signature = format!("{}|exp={}|role={}", plain(Some(line)), plain(expected_text.as_deref()), plain(expected_role.as_deref()));
        let (verified, matched_text) = (seen["verified"].clone(), seen["matched_text"].clone());
        Self { step_signature, line: line.to_string(), expected_text, expected_role, verified, matched_text, reason, ts_ms: now_epoch_ms() }
    }
}

/// What did not work lately for one who acts.
#[derive(Debug, Default)]
pub(super) struct Strikes {
    count: u32,
    since: Option<i64>,
    steps: Vec<FailedStep>,
    /// Why it is paused, when it is.
    paused: Option<String>,
}

impl Strikes {
    /// The steps quote what stood on the screen. That it is paused stays.
    pub fn forget_the_screen(&mut self) {
        self.steps.clear();
    }
}

impl ComputerRpcInner {
    /// Everything somebody needs to look at it: the last steps, and what is on the screen.
    fn stuck(&self, who: &str, took_ms: i64, results: &[String]) -> Value {
        let (policy, none) = (&self.escalation_policy, Strikes::default());
        let strikes = self.strikes.get(who).unwrap_or(&none);
        let (most, secret) = (policy.ax_snapshot_max_elements, load_target_resolver_policy().redact_secure_roles);
        json!({
            "ok": false,
            "escalated": true,
            "paused": strikes.paused.is_some() && policy.pause_auto_clicks_on_escalate,
            "actor_id": who,
            "escalate_target": policy.escalate_target,
            "escalation_reason": strikes.paused,
            "strikes": strikes.count,
            "strike_limit": policy.strike_limit,
            "elapsed_ms": took_ms,
            "stall_timeout_ms": policy.stall_timeout_ms,
            "frontmost_app": self.frontmost_app,
            "target_app": self.target_app,
            "last_failed_steps": strikes.steps,
            "ax_snapshot": self.element_store.latest_elements_safe_json(most, &secret),
            "ax_delta": self.element_store.latest_delta().map(|delta| delta.to_compact_text(most, &secret)),
            "results": results,
        })
    }
}

impl ComputerRpcHub {
    pub fn escalation_policy(&self) -> EscalationPolicy {
        self.lock().escalation_policy.clone()
    }

    pub fn reset_actor_escalation(&self, who: &str) {
        self.lock().strikes.remove(who);
    }

    /// How often in a row it did not work, and how often it may.
    pub(super) fn strikes(&self, who: &str) -> (u32, u32) {
        let g = self.lock();
        (g.strikes.get(who).map_or(0, |strikes| strikes.count), g.escalation_policy.strike_limit)
    }

    /// The answer for one who is paused.
    pub(super) fn paused(&self, who: &str) -> Option<Value> {
        let g = self.lock();
        let is_paused = g.escalation_policy.pause_auto_clicks_on_escalate && g.strikes.get(who)?.paused.is_some();
        is_paused.then(|| g.stuck(who, 0, &[]))
    }

    /// Counts a step that did not work. Some when that was once too often, or took too long: with `has_a_boss` it is paused
    /// from now on and the answer says all there is to look at; without, it starts to count again.
    pub(super) fn strike(&self, who: &str, step: FailedStep, started: Option<i64>, has_a_boss: bool, results: &[String]) -> Option<Value> {
        let mut g = self.lock();
        let policy = g.escalation_policy.clone();
        let (now, reason) = (step.ts_ms, step.reason.clone());
        let strikes = g.strikes.entry(who.to_string()).or_default();
        strikes.count += 1;
        let since = *strikes.since.get_or_insert(started.unwrap_or(now));
        strikes.steps.push(step);
        let too_many = strikes.steps.len().saturating_sub(policy.max_failed_steps_retained.max(2));
        strikes.steps.drain(..too_many);
        let (count, limit) = (strikes.count, policy.strike_limit.max(1));
        let took_ms = (now - since.min(started.unwrap_or(now))).max(0);
        let is_stalled = has_a_boss && policy.stall_timeout_ms > 0 && took_ms as u64 >= policy.stall_timeout_ms;
        if count < limit && !is_stalled {
            return None;
        }
        if !has_a_boss {
            g.strikes.remove(who);
            return Some(Value::Null);
        }
        let how = if count >= limit { format!("strike_limit_reached ({count}/{limit})") } else { format!("stall_timeout_exceeded ({took_ms}ms)") };
        let why = format!("{how}: {reason}");
        strikes.paused = Some(why.clone());
        let stuck = g.stuck(who, took_ms, results);
        if let Some(session) = &g.active_session {
            let tell = |what: &str, data: Value| session.outbound_tx.send(make_rpc_envelope(what, Some(&session.session_id), data));
            let _ = tell("computer.escalated", stuck.clone());
            if policy.emit_overlay_on_escalate {
                let _ = tell("computer.label.updated", json!({ "label": policy.overlay_label, "detail": why, "by": who }));
            }
        }
        Some(stuck)
    }
}
