//! DATA-driven policy configuration and accessibility-element helpers for `action-gate`.

use crate::tool_policy::{ToolPolicyRequest, ToolPolicyResponse};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::OnceLock;

pub const DEFAULT_POLICY_JSON: &str = include_str!("../../../read-data/gate-policy.json");

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct GatePolicy {
    #[serde(default)]
    pub require_known_focus: bool,
    #[serde(default = "default_threshold")]
    pub threshold: f64,
    #[serde(default = "default_levels")]
    pub levels: i32,
    #[serde(default = "default_true")]
    pub fast_path: bool,
    #[serde(default = "default_true")]
    pub confirmations: bool,
    #[serde(default = "default_typed_line_cap")]
    pub typed_line_cap: usize,
    #[serde(default = "default_typed_line_note")]
    pub typed_line_note: String,
    #[serde(default = "default_close_reason")]
    pub close_reason: String,
    #[serde(default = "default_system_reason")]
    pub system_reason: String,
    #[serde(default = "default_defender_reason")]
    pub defender_reason: String,
    #[serde(default = "default_escaped_reason")]
    pub escaped_reason: String,
    #[serde(default)]
    pub confirm_combos: Vec<Vec<String>>,
    #[serde(default = "default_biometric_confirm_reasons")]
    pub biometric_confirm_reasons: Vec<String>,
    #[serde(default)]
    pub windows_confirm_combos: Vec<Vec<String>>,
    #[serde(default)]
    pub close_combos: Vec<Vec<String>>,
    #[serde(default)]
    pub windows_close_combos: Vec<Vec<String>>,
    #[serde(default)]
    pub windows_system_combos: Vec<Vec<String>>,
    #[serde(default)]
    pub send_combos: Vec<Vec<String>>,
    #[serde(default)]
    pub windows_send_combos: Vec<Vec<String>>,
    #[serde(default)]
    pub return_chords: Vec<Vec<String>>,
    #[serde(default)]
    pub focus_keys: Vec<String>,
    #[serde(default)]
    pub safe_keys: Vec<String>,
    #[serde(default)]
    pub safe_combos: Vec<Vec<String>>,
    #[serde(default)]
    pub windows_safe_combos: Vec<Vec<String>>,
    #[serde(default)]
    pub text_input_roles: Vec<String>,
    #[serde(default)]
    pub single_line_roles: Vec<String>,
    #[serde(default)]
    pub multiline_roles: Vec<String>,
    #[serde(default)]
    pub fast_input_roles: Vec<String>,
    #[serde(default)]
    pub address_bar_ids: Vec<String>,
    #[serde(default)]
    pub address_bar_names: Vec<String>,
    #[serde(default)]
    pub document_apps: Vec<String>,
    #[serde(default)]
    pub code_editor_apps: Vec<String>,
}

fn default_typed_line_cap() -> usize {
    4000
}
fn default_typed_line_note() -> String {
    " (the whole typed line)".to_string()
}
fn default_close_reason() -> String {
    "quits or closes".to_string()
}
fn default_system_reason() -> String {
    "opens Run or locks the PC".to_string()
}
fn default_defender_reason() -> String {
    "changes Microsoft Defender's protection".to_string()
}
fn default_escaped_reason() -> String {
    "types text spelled in escape codes".to_string()
}
fn default_biometric_confirm_reasons() -> Vec<String> {
    vec![
        "deletes".to_string(),
        "delete".to_string(),
        "sends".to_string(),
        "send".to_string(),
        "pays".to_string(),
        "pay".to_string(),
        "transfers".to_string(),
        "transfer".to_string(),
        "wire".to_string(),
        "passwords".to_string(),
        "password".to_string(),
        "system_security".to_string(),
    ]
}

impl Default for GatePolicy {
    fn default() -> Self {
        default_policy().clone()
    }
}

pub fn default_policy() -> &'static GatePolicy {
    static POLICY: OnceLock<GatePolicy> = OnceLock::new();
    POLICY.get_or_init(|| {
        serde_json::from_str::<GatePolicy>(DEFAULT_POLICY_JSON)
            .expect("shipped read-data/gate-policy.json must parse")
    })
}

pub const MODIFIER_KEYS: &[&str] = &["cmd", "control", "option", "shift", "fn"];
pub const CHORD_MODIFIERS: &[&str] = &["cmd", "control", "option"];
pub const CHECK_VERBS: &[&str] = &["click", "double", "drag", "type", "press", "el_press", "el_type", "open"];
pub const TEXT_VERBS: &[&str] = &["type", "el_type"];
pub const FAST_VERBS: &[&str] = &["el_press", "el_type"];
pub const NAME_KEYS: &[&str] = &["title", "label", "placeholder", "help", "id"];

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct ElementInfo {
    #[serde(default)]
    pub role: Option<String>,
    #[serde(default)]
    pub subrole: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub placeholder: Option<String>,
    #[serde(default)]
    pub help: Option<String>,
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub ancestor: Option<String>,
    #[serde(default)]
    pub dialog: Option<String>,
    #[serde(default)]
    pub layer: Option<String>,
    #[serde(default)]
    pub context: Option<String>,
}

impl ElementInfo {
    pub fn from_json_value(v: &serde_json::Value) -> Option<Self> {
        let obj = v.as_object()?;
        let get_str = |k: &str| -> Option<String> {
            obj.get(k).and_then(|val| val.as_str()).map(|s| s.to_string())
        };
        let get_role = |k: &str| -> Option<String> {
            match obj.get(k) {
                Some(serde_json::Value::String(s)) => Some(s.clone()),
                Some(serde_json::Value::Null) | None => None,
                Some(other) => Some(other.to_string()),
            }
        };
        Some(ElementInfo {
            role: get_role("role"),
            subrole: get_role("subrole"),
            title: get_str("title"),
            label: get_str("label"),
            placeholder: get_str("placeholder"),
            help: get_str("help"),
            id: get_str("id"),
            ancestor: get_str("ancestor"),
            dialog: get_str("dialog"),
            layer: get_str("layer"),
            context: get_str("context"),
        })
    }

    pub fn field_by_name(&self, k: &str) -> Option<&str> {
        match k {
            "title" => self.title.as_deref(),
            "label" => self.label.as_deref(),
            "placeholder" => self.placeholder.as_deref(),
            "help" => self.help.as_deref(),
            "id" => self.id.as_deref(),
            "ancestor" => self.ancestor.as_deref(),
            "dialog" => self.dialog.as_deref(),
            "layer" => self.layer.as_deref(),
            "context" => self.context.as_deref(),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct CommandInput {
    pub verb: String,
    #[serde(default)]
    pub raw: String,
    #[serde(default)]
    pub keys: Vec<String>,
    #[serde(default)]
    pub key: Option<String>,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub modifier: bool,
    #[serde(default)]
    pub element: Option<ElementInfo>,
    #[serde(default)]
    pub has_element: bool,
    #[serde(default)]
    pub x: Option<f64>,
    #[serde(default)]
    pub y: Option<f64>,
    #[serde(default)]
    pub n: Option<i64>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct GateRequest {
    pub cmd: CommandInput,
    #[serde(default = "default_platform")]
    pub platform: String,
    #[serde(default = "default_mode")]
    pub mode: String,
    #[serde(default = "default_threshold")]
    pub threshold: f64,
    #[serde(default = "default_levels")]
    pub levels: i32,
    #[serde(default = "default_true")]
    pub fast_path: bool,
    #[serde(default = "default_true")]
    pub allow_fast: bool,
    #[serde(default = "default_true")]
    pub confirmations: bool,
    #[serde(default)]
    pub require_known_focus: bool,
    #[serde(default)]
    pub held: Vec<String>,
    #[serde(default)]
    pub gate_held: Vec<String>,
    #[serde(default)]
    pub under: String,
    #[serde(default)]
    pub targets: Vec<ElementInfo>,
    #[serde(default)]
    pub app: Option<String>,
    #[serde(default)]
    pub context: String,
    #[serde(default)]
    pub typed_line: String,
    #[serde(default)]
    pub typed_overflow: bool,
    /// Optional pre-computed decider score (normalized 0..1) if a remote decider ran.
    #[serde(default)]
    pub decider_score: Option<f64>,
    #[serde(default)]
    pub decider_backend: Option<String>,
    /// If true, evaluate offline local decider when risk check is needed and no `decider_score` is given.
    #[serde(default)]
    pub use_local_fallback: bool,
    #[serde(default)]
    pub extra_agent_names: Vec<String>,
    #[serde(default)]
    pub policy: Option<GatePolicy>,
    #[serde(default)]
    pub tool_policy_request: Option<ToolPolicyRequest>,
    /// Optional VeriSafe-method observed accessibility element table (JSON).
    #[serde(default)]
    pub element_table: Option<serde_json::Value>,
    /// Optional VeriSafe-method stated constraints (string, list of strings, or ActionConstraints JSON).
    #[serde(default)]
    pub constraints: Option<serde_json::Value>,
    /// Enable deterministic pre-action check (default true).
    #[serde(default = "default_true")]
    pub pre_action_enabled: bool,
}

fn default_platform() -> String {
    "macos".to_string()
}
fn default_mode() -> String {
    "mutating".to_string()
}
fn default_threshold() -> f64 {
    0.6
}
fn default_levels() -> i32 {
    5
}
fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
pub struct Verdict {
    pub action: String, // "allow" | "confirm" | "deny"
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub risk: Option<f64>,
    #[serde(default)]
    pub decision_ms: Option<f64>,
    #[serde(default)]
    pub backend: String,
    #[serde(default)]
    pub fast: bool,
}

impl Verdict {
    pub fn new(action: &str, reason: impl Into<String>) -> Self {
        Self {
            action: action.to_string(),
            reason: reason.into(),
            risk: None,
            decision_ms: None,
            backend: String::new(),
            fast: false,
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct GateEvalResponse {
    pub rule_verdict: Option<Verdict>,
    pub needs_risk_check: bool,
    pub fast_allow_reason: Option<String>,
    pub floor: String,
    pub unknown_focus_floor: bool,
    pub return_may_send_floor: Option<String>,
    pub tab_then_press_floor: bool,
    pub effective_floor: String,
    pub local_risk: Option<f64>,
    pub line_verdict: Option<Verdict>,
    pub closes_reason: Option<String>,
    pub verdict: Option<Verdict>,
    #[serde(default = "default_confirmation_tier")]
    pub confirmation_tier: String, // "standard" | "touch_id"
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_policy: Option<ToolPolicyResponse>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pre_action_verdict: Option<crate::pre_action::PreActionVerdict>,
    pub elapsed_us: u64,
}

fn default_confirmation_tier() -> String {
    "standard".to_string()
}

// ------------------------------------------------------------------ Pure Element Helpers

pub fn quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

pub fn slice_chars(s: &str, max_chars: usize) -> &str {
    match s.char_indices().nth(max_chars) {
        Some((idx, _)) => &s[..idx],
        None => s,
    }
}

pub fn element_name(el: &ElementInfo) -> String {
    for k in NAME_KEYS {
        if let Some(v) = el.field_by_name(k) {
            let trimmed = v.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    String::new()
}

pub fn element_role(el: &ElementInfo) -> String {
    let r = el.role.as_deref().unwrap_or("");
    let stripped = r.strip_prefix("AX").unwrap_or(r);
    let low = stripped.to_lowercase();
    if low.is_empty() {
        "element".to_string()
    } else {
        low
    }
}

pub fn element_describe(el: &ElementInfo) -> String {
    let name = element_name(el);
    if !name.is_empty() {
        return format!("{} {}", element_role(el), quote(slice_chars(&name, 80)));
    }
    if let Some(anc) = el.ancestor.as_deref() {
        let trimmed = anc.trim();
        if !trimmed.is_empty() {
            return format!("{} in {}", element_role(el), quote(slice_chars(trimmed, 80)));
        }
    }
    element_role(el)
}

pub fn element_names(el: &ElementInfo) -> Vec<String> {
    let mut out = Vec::new();
    for k in NAME_KEYS {
        if let Some(v) = el.field_by_name(k) {
            let trimmed = v.trim();
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
        }
    }
    if out.is_empty() {
        if let Some(a) = el.ancestor.as_deref() {
            let trimmed = a.trim();
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
        }
    }
    out
}

pub fn element_dialog(el: &ElementInfo) -> String {
    el.dialog.as_deref().map(|d| d.trim().to_string()).unwrap_or_default()
}

pub fn element_surroundings(el: &ElementInfo) -> Vec<String> {
    let mut out = element_names(el);
    for k in ["ancestor", "dialog", "layer", "context"] {
        if let Some(v) = el.field_by_name(k) {
            let trimmed = v.trim();
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
        }
    }
    out
}

pub fn unside(k: &str) -> &str {
    if k != "right" {
        if let Some(rest) = k.strip_prefix("right") {
            return rest;
        }
    }
    k
}

pub fn typed_key(ch: char) -> String {
    if crate::shell::is_line_break(ch) {
        return "return".to_string();
    }
    match ch {
        ' ' => "space".to_string(),
        '\t' => "tab".to_string(),
        other => other.to_lowercase().to_string(),
    }
}

pub fn is_subset_combo(combo: &[String], keys: &BTreeSet<String>) -> bool {
    combo.iter().all(|c| keys.contains(c))
}

pub fn sets_equal_combo(combo: &[String], keys: &HashSet<String>) -> bool {
    combo.len() == keys.len() && combo.iter().all(|c| keys.contains(c))
}

#[allow(dead_code)]
pub fn _unused_map_marker(_: &HashMap<String, String>) {}
