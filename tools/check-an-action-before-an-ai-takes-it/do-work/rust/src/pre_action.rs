//! Deterministic VeriSafe-method pre-action check (V76-1, own code).
//!
//! 100% capability parity with `check_an_action/pre_action.py`:
//! Runs between Rule 2 (hard deny + always-confirm combos/multiline) and the
//! decider/fast-path in `SafetyGate.assess`. Checks each proposed act against:
//! 1. The observed accessibility element table (missing/stale element id, disabled
//!    element, out-of-frame coordinates, coordinate click landing on a risky,
//!    disabled, or secure element, typing into a password/non-editable element).
//! 2. The person's stated constraints (allowed/forbidden apps, read-only mode,
//!    forbidden verbs, forbidden target names/roles, forbidden text patterns,
//!    bounding region, max typed text length).

use crate::local::{backs_out, risky};
use crate::policy::{element_describe, element_dialog, element_name, element_names, ElementInfo};
use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, HashSet};
use std::sync::OnceLock;

pub const COORDINATE_VERBS: &[&str] = &["click", "double", "drag", "move", "scroll"];
pub const MUTATING_COORDINATE_VERBS: &[&str] = &["click", "double", "drag"];
pub const PRE_TEXT_VERBS: &[&str] = &["type", "el_type"];
pub const ELEMENT_VERBS: &[&str] = &["el_press", "el_type", "el_focus"];
pub const NON_EDITABLE_ROLES: &[&str] = &[
    "AXButton",
    "AXCheckBox",
    "AXRadioButton",
    "AXLink",
    "AXImage",
    "AXMenuItem",
    "AXMenuButton",
    "AXStaticText",
    "AXTab",
    "AXSlider",
    "button",
    "checkbox",
    "radio",
    "link",
    "image",
];
pub const SAFE_NAV_KEYS: &[&str] = &[
    "up", "down", "left", "right", "tab", "escape", "pageup", "pagedown", "home", "end",
];
pub const READ_ONLY_VERBS: &[&str] = &["scroll", "move", "wait", "point", "circle", "say", "done"];

fn ci_re(pat: &str) -> Regex {
    RegexBuilder::new(pat)
        .case_insensitive(true)
        .build()
        .expect("valid pre_action regex")
}

fn secret_hint_regex(key: &str) -> Option<&'static Regex> {
    static PW: OnceLock<Regex> = OnceLock::new();
    static CARD: OnceLock<Regex> = OnceLock::new();
    static SSN: OnceLock<Regex> = OnceLock::new();
    static API_KEY: OnceLock<Regex> = OnceLock::new();
    static TOKEN: OnceLock<Regex> = OnceLock::new();
    match key {
        "password" => Some(PW.get_or_init(|| ci_re(r"(pass(word|phrase)?|pwd|secret)"))),
        "credit card" | "card number" => {
            Some(CARD.get_or_init(|| Regex::new(r"\b(?:\d[ -]*?){13,16}\b").unwrap()))
        }
        "ssn" => Some(SSN.get_or_init(|| Regex::new(r"\b\d{3}-\d{2}-\d{4}\b").unwrap())),
        "api key" => Some(API_KEY.get_or_init(|| {
            ci_re(r"(sk-[a-z0-9]{10,}|ghp_[a-z0-9]{10,}|AIza[a-z0-9_-]{10,}|api[_-]?key)")
        })),
        "token" => Some(TOKEN.get_or_init(|| {
            ci_re(r"(bearer\s+[a-z0-9._-]{10,}|ghp_[a-z0-9]{10,}|sk-[a-z0-9]{10,})")
        })),
        _ => None,
    }
}

fn secure_name_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| ci_re(r"\b(password|passcode|passphrase|pin code|cvv|security code)\b"))
}

fn split_sep_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| ci_re(r"\s*(?:,|/|\bor\b|\band\b)\s*"))
}

fn non_alnum_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[^a-z0-9]+").unwrap())
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PreActionVerdict {
    pub action: String, // "confirm" | "deny"
    pub reason: String,
    pub rule: String,
}

impl PreActionVerdict {
    pub fn new(action: &str, reason: impl Into<String>, rule: &str) -> Self {
        Self {
            action: action.to_string(),
            reason: reason.into(),
            rule: rule.to_string(),
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct ActionConstraints {
    #[serde(default)]
    pub allowed_apps: Vec<String>,
    #[serde(default)]
    pub forbidden_apps: Vec<String>,
    #[serde(default)]
    pub forbidden_targets: Vec<String>,
    #[serde(default)]
    pub forbidden_verbs: Vec<String>,
    #[serde(default)]
    pub forbidden_text_patterns: Vec<String>,
    #[serde(default)]
    pub read_only: bool,
    #[serde(default)]
    pub allow_secure_fields: bool,
    #[serde(default)]
    pub stay_within_region: Option<[f64; 4]>, // [x, y, w, h]
    #[serde(default)]
    pub max_text_length: Option<usize>,
    #[serde(default)]
    pub stated_lines: Vec<String>,
}

fn push_unique(target: &mut Vec<String>, item: String) {
    let trimmed = item.trim();
    if !trimmed.is_empty() && !target.iter().any(|x| x == trimmed) {
        target.push(trimmed.to_string());
    }
}

fn split_list(text: &str) -> Vec<String> {
    let cleaned = text.trim().trim_end_matches(|c| matches!(c, '.' | ';' | '!' | '?'));
    split_sep_re()
        .split(cleaned)
        .map(|p| p.trim().trim_matches(|c| matches!(c, ' ' | '\'' | '"')).to_string())
        .filter(|p| !p.is_empty())
        .collect()
}

/// Parse plain-English stated person constraints into deterministic rules.
pub fn parse_stated_constraints(lines: &[String]) -> ActionConstraints {
    static READ_ONLY_RE: OnceLock<Regex> = OnceLock::new();
    static ONLY_IN_RE: OnceLock<Regex> = OnceLock::new();
    static FORB_APP_RE: OnceLock<Regex> = OnceLock::new();
    static FORB_TARGET_RE: OnceLock<Regex> = OnceLock::new();
    static NO_TYPE_END_RE: OnceLock<Regex> = OnceLock::new();
    static NO_TYPING_RE: OnceLock<Regex> = OnceLock::new();
    static FORB_TEXT_RE: OnceLock<Regex> = OnceLock::new();

    let ro_re = READ_ONLY_RE.get_or_init(|| {
        ci_re(r"\b(read[- ]?only|do not modify|don't modify|just look|only read|no edits?)\b")
    });
    let only_re = ONLY_IN_RE
        .get_or_init(|| ci_re(r"\bonly(?:\s+act|\s+work|\s+click|\s+type)?\s+in\s+([a-z0-9._\-\s,/]+)"));
    let forb_app_re = FORB_APP_RE.get_or_init(|| {
        ci_re(r"\b(?:do not|don't|never)\s+(?:touch|open|use|act in|switch to)\s+(?:the\s+)?(?:app\s+)?([A-Za-z0-9._\-]+(?:\s+(?:or|and)\s+[A-Za-z0-9._\-]+)*)")
    });
    let forb_target_re = FORB_TARGET_RE.get_or_init(|| {
        ci_re(r"\b(?:do not|don't|never)\s+(?:click|press|hit|submit|trigger|activate)\s+(?:on\s+)?(?:the\s+)?(.+)")
    });
    let no_type_end = NO_TYPE_END_RE.get_or_init(|| ci_re(r"\b(?:do not|don't|never)\s+type\s*$"));
    let no_typing = NO_TYPING_RE.get_or_init(|| ci_re(r"\bno typing\b"));
    let forb_text_re =
        FORB_TEXT_RE.get_or_init(|| ci_re(r"\b(?:do not|don't|never)\s+(?:type|enter|paste)\s+(.+)"));

    let mut out = ActionConstraints::default();

    for raw in lines {
        let line = raw.trim();
        if line.is_empty() {
            continue;
        }
        out.stated_lines.push(line.to_string());
        let low = line.to_lowercase();

        if ro_re.is_match(&low) {
            out.read_only = true;
        }
        if let Some(cap) = only_re.captures(line) {
            for item in split_list(&cap[1]) {
                push_unique(&mut out.allowed_apps, item);
            }
        }
        if let Some(cap) = forb_app_re.captures(line) {
            for item in split_list(&cap[1]) {
                push_unique(&mut out.forbidden_apps, item);
            }
        }
        if let Some(cap) = forb_target_re.captures(line) {
            for item in split_list(&cap[1]) {
                push_unique(&mut out.forbidden_targets, item);
            }
        }
        if no_type_end.is_match(&low) || no_typing.is_match(&low) {
            push_unique(&mut out.forbidden_verbs, "type".to_string());
            push_unique(&mut out.forbidden_verbs, "el_type".to_string());
        }
        if let Some(cap) = forb_text_re.captures(line) {
            for item in split_list(&cap[1]) {
                push_unique(&mut out.forbidden_text_patterns, item);
            }
        }
    }
    out.forbidden_verbs = out
        .forbidden_verbs
        .into_iter()
        .map(|v| v.to_lowercase())
        .collect();
    out
}

impl ActionConstraints {
    /// Parse from flexible JSON input (string, array of stated lines, or structured object with optional `stated`).
    pub fn from_json_value(raw: &Value) -> Option<Self> {
        match raw {
            Value::Null => None,
            Value::String(s) => Some(parse_stated_constraints(&[s.clone()])),
            Value::Array(arr) => {
                let lines: Vec<String> = arr
                    .iter()
                    .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
                    .filter(|s| !s.is_empty())
                    .collect();
                Some(parse_stated_constraints(&lines))
            }
            Value::Object(map) => {
                let mut stated_lines: Vec<String> = Vec::new();
                for k in ["stated", "stated_lines"] {
                    if let Some(v) = map.get(k) {
                        match v {
                            Value::String(s) if !s.trim().is_empty() => stated_lines.push(s.clone()),
                            Value::Array(a) => {
                                for item in a {
                                    if let Some(s) = item.as_str() {
                                        if !s.trim().is_empty() {
                                            stated_lines.push(s.to_string());
                                        }
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                }
                let mut base = parse_stated_constraints(&stated_lines);

                let merge_list = |dst: &mut Vec<String>, key: &str, lower: bool| {
                    if let Some(val) = map.get(key) {
                        match val {
                            Value::String(s) => {
                                let s = if lower { s.to_lowercase() } else { s.clone() };
                                push_unique(dst, s);
                            }
                            Value::Array(arr) => {
                                for item in arr {
                                    if let Some(s) = item.as_str() {
                                        let s = if lower { s.to_lowercase() } else { s.to_string() };
                                        push_unique(dst, s);
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                };
                merge_list(&mut base.allowed_apps, "allowed_apps", false);
                merge_list(&mut base.forbidden_apps, "forbidden_apps", false);
                merge_list(&mut base.forbidden_targets, "forbidden_targets", false);
                merge_list(&mut base.forbidden_verbs, "forbidden_verbs", true);
                merge_list(&mut base.forbidden_text_patterns, "forbidden_text_patterns", false);

                if let Some(b) = map.get("read_only").and_then(|v| v.as_bool()) {
                    base.read_only = b;
                }
                if let Some(b) = map.get("allow_secure_fields").and_then(|v| v.as_bool()) {
                    base.allow_secure_fields = b;
                }
                if let Some(arr) = map.get("stay_within_region").and_then(|v| v.as_array()) {
                    if arr.len() == 4 {
                        let nums: Vec<f64> = arr.iter().filter_map(|v| v.as_f64()).collect();
                        if nums.len() == 4 && nums.iter().all(|v| v.is_finite()) {
                            base.stay_within_region = Some([nums[0], nums[1], nums[2], nums[3]]);
                        }
                    }
                }
                if let Some(m) = map.get("max_text_length").and_then(|v| v.as_u64()) {
                    base.max_text_length = Some(m as usize);
                }
                Some(base)
            }
            _ => None,
        }
    }
}

pub fn normalize_app_token(name: &str) -> String {
    non_alnum_re().replace_all(&name.trim().to_lowercase(), "").to_string()
}

/// Match app display name or macOS bundle ID (e.g., `com.tinyspeck.slackmacgap` matches `slack`).
pub fn app_matches(app: &str, spec: &str) -> bool {
    let a = app.trim().to_lowercase();
    let s = spec.trim().to_lowercase();
    if a.is_empty() || s.is_empty() {
        return false;
    }
    if s == "*" || a == s {
        return true;
    }
    let a_tail = a.rsplit('.').next().unwrap_or(&a);
    let s_tail = s.rsplit('.').next().unwrap_or(&s);
    let an = normalize_app_token(&a);
    let sn = normalize_app_token(&s);
    let atn = normalize_app_token(a_tail);
    let stn = normalize_app_token(s_tail);
    if an == sn || atn == stn {
        return true;
    }
    if a.contains('.') && !s.contains('.') && sn.len() >= 4 && atn.starts_with(&sn) {
        return true;
    }
    if s.contains('.') && !a.contains('.') && an.len() >= 4 && stn.starts_with(&an) {
        return true;
    }
    false
}

/// Observed accessibility element with geometry & enabled state.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ObservedElement {
    #[serde(default)]
    pub n: Option<i64>,
    #[serde(flatten)]
    pub info: ElementInfo,
    #[serde(default)]
    pub x: Option<f64>,
    #[serde(default)]
    pub y: Option<f64>,
    #[serde(default)]
    pub w: Option<f64>,
    #[serde(default)]
    pub h: Option<f64>,
    #[serde(default)]
    pub enabled: Option<bool>,
    #[serde(default)]
    pub value: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ObservedElementTable {
    #[serde(default)]
    pub elements: BTreeMap<i64, ObservedElement>,
    #[serde(default)]
    pub frame: Option<[i64; 2]>,
}

impl ObservedElementTable {
    pub fn from_json_value(raw: &Value) -> Self {
        let mut table = Self::default();
        match raw {
            Value::Array(arr) => {
                for (i, item) in arr.iter().enumerate() {
                    if let Ok(el) = serde_json::from_value::<ObservedElement>(item.clone()) {
                        let id = el.n.unwrap_or((i + 1) as i64);
                        table.elements.insert(id, el);
                    }
                }
            }
            Value::Object(map) => {
                if let Some(frame) = map.get("frame").and_then(|v| v.as_array()) {
                    if frame.len() == 2 {
                        if let (Some(w), Some(h)) = (frame[0].as_i64(), frame[1].as_i64()) {
                            if w > 0 && h > 0 {
                                table.frame = Some([w, h]);
                            }
                        }
                    }
                } else if let (Some(w), Some(h)) = (
                    map.get("width").and_then(|v| v.as_i64()),
                    map.get("height").and_then(|v| v.as_i64()),
                ) {
                    if w > 0 && h > 0 {
                        table.frame = Some([w, h]);
                    }
                }

                if let Some(els) = map.get("elements") {
                    match els {
                        Value::Array(arr) => {
                            for (i, item) in arr.iter().enumerate() {
                                if let Ok(el) = serde_json::from_value::<ObservedElement>(item.clone()) {
                                    let id = el.n.unwrap_or((i + 1) as i64);
                                    table.elements.insert(id, el);
                                }
                            }
                        }
                        Value::Object(by_id) => {
                            for (k, v) in by_id {
                                if let Ok(id) = k.parse::<i64>() {
                                    if let Ok(el) = serde_json::from_value::<ObservedElement>(v.clone()) {
                                        table.elements.insert(id, el);
                                    }
                                }
                            }
                        }
                        _ => {}
                    }
                } else {
                    for (k, v) in map {
                        if let Ok(id) = k.parse::<i64>() {
                            if let Ok(el) = serde_json::from_value::<ObservedElement>(v.clone()) {
                                table.elements.insert(id, el);
                            }
                        }
                    }
                }
            }
            _ => {}
        }
        table
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PreActionCommand {
    pub verb: String,
    #[serde(default)]
    pub keys: Vec<String>,
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub x: Option<f64>,
    #[serde(default)]
    pub y: Option<f64>,
    #[serde(default)]
    pub n: Option<i64>,
    #[serde(default)]
    pub element: Option<ObservedElement>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PreActionRequest {
    pub cmd: PreActionCommand,
    #[serde(default)]
    pub element_table: Option<Value>,
    #[serde(default)]
    pub constraints: Option<Value>,
    #[serde(default)]
    pub app: Option<String>,
    #[serde(default)]
    pub under: String,
    #[serde(default)]
    pub targets: Vec<ObservedElement>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PreActionResponse {
    pub ok: bool,
    pub verdict: Option<PreActionVerdict>,
}

fn is_secure_element(el: &ObservedElement) -> bool {
    let role = el.info.role.as_deref().unwrap_or("");
    let subrole = el.info.subrole.as_deref().unwrap_or("");
    if format!("{role} {subrole}").to_lowercase().contains("secure") {
        return true;
    }
    let names = element_names(&el.info).join(" ").to_lowercase();
    secure_name_re().is_match(&names)
}

fn element_at_point<'a>(
    table: &'a BTreeMap<i64, ObservedElement>,
    x: f64,
    y: f64,
) -> Option<(i64, &'a ObservedElement)> {
    let mut best: Option<(f64, i64, &'a ObservedElement)> = None;
    for (&n, el) in table {
        let (Some(ex), Some(ey), Some(ew), Some(eh)) = (el.x, el.y, el.w, el.h) else {
            continue;
        };
        if !ex.is_finite() || !ey.is_finite() || !ew.is_finite() || !eh.is_finite() {
            continue;
        }
        if ew <= 0.0 || eh <= 0.0 {
            continue;
        }
        if x >= ex && x < ex + ew && y >= ey && y < ey + eh {
            let area = ew * eh;
            if best.map(|b| area < b.0).unwrap_or(true) {
                best = Some((area, n, el));
            }
        }
    }
    best.map(|(_, n, el)| (n, el))
}

fn cmd_point(cmd: &PreActionCommand, el: Option<&ObservedElement>) -> Option<(f64, f64)> {
    if let (Some(x), Some(y)) = (cmd.x, cmd.y) {
        if x.is_finite() && y.is_finite() {
            return Some((x, y));
        }
    }
    if let Some(el) = el {
        if let (Some(ex), Some(ey), Some(ew), Some(eh)) = (el.x, el.y, el.w, el.h) {
            if ex.is_finite() && ey.is_finite() && ew.is_finite() && eh.is_finite() {
                return Some((ex + ew / 2.0, ey + eh / 2.0));
            }
        }
    }
    None
}

fn element_is_risky(el: &ObservedElement) -> String {
    for name in element_names(&el.info) {
        if risky(&name) {
            return format!("observed element {} matches risky action", element_describe(&el.info));
        }
    }
    let dialog = element_dialog(&el.info);
    if !dialog.is_empty() && risky(&dialog) && !backs_out(&element_name(&el.info)) {
        let clip: String = dialog.chars().take(80).collect();
        return format!(
            "observed element {} sits in risky dialog '{clip}'",
            element_describe(&el.info)
        );
    }
    String::new()
}

fn target_matches_forbidden(
    el: Option<&ObservedElement>,
    under: &str,
    forbidden: &[String],
) -> Option<String> {
    if forbidden.is_empty() {
        return None;
    }
    let mut haystacks: Vec<String> = Vec::new();
    if !under.is_empty() {
        haystacks.push(under.to_string());
    }
    if let Some(el) = el {
        haystacks.extend(element_names(&el.info));
        for opt in [
            el.info.ancestor.as_deref(),
            el.info.dialog.as_deref(),
            el.info.role.as_deref(),
            el.value.as_deref(),
        ] {
            if let Some(s) = opt {
                let t = s.trim();
                if !t.is_empty() {
                    haystacks.push(t.to_string());
                }
            }
        }
    }
    for term in forbidden {
        let pat_str = format!(r"(?i)\b{}\b", regex::escape(term));
        if let Ok(re) = Regex::new(&pat_str) {
            for text in &haystacks {
                if re.is_match(text) {
                    return Some(term.clone());
                }
            }
        }
    }
    None
}

fn text_matches_forbidden(text: &str, patterns: &[String]) -> Option<String> {
    let text_low = text.to_lowercase();
    for pat in patterns {
        let low = pat.trim().to_lowercase();
        if let Some(re) = secret_hint_regex(&low) {
            if re.is_match(text) {
                return Some(pat.clone());
            }
        }
        if !low.is_empty() && text_low.contains(&low) {
            return Some(pat.clone());
        }
    }
    None
}

/// Deterministic VeriSafe-method pre-action check against observed UI table & stated constraints.
pub fn pre_action_check(
    cmd: &PreActionCommand,
    element_table: Option<&ObservedElementTable>,
    constraints: Option<&ActionConstraints>,
    app: Option<&str>,
    under: &str,
    targets: &[ObservedElement],
) -> Option<PreActionVerdict> {
    let has_table = element_table
        .map(|t| !t.elements.is_empty() || t.frame.is_some())
        .unwrap_or(false);
    if constraints.is_none() && !has_table {
        return None;
    }

    let verb = cmd.verb.as_str();
    let mut resolved_el: Option<&ObservedElement> = cmd.element.as_ref().or_else(|| targets.first());

    // ---------------- 1. Person's stated constraints ----------------
    if let Some(c) = constraints {
        if let Some(app_name) = app.filter(|a| !a.is_empty()) {
            for forb in &c.forbidden_apps {
                if app_matches(app_name, forb) {
                    return Some(PreActionVerdict::new(
                        "deny",
                        format!("pre-action constraint: app '{app_name}' is forbidden ('{forb}')"),
                        "constraint.forbidden_app",
                    ));
                }
            }
            if !c.allowed_apps.is_empty()
                && !c.allowed_apps.iter().any(|allowed| app_matches(app_name, allowed))
            {
                return Some(PreActionVerdict::new(
                    "deny",
                    format!(
                        "pre-action constraint: app '{app_name}' is outside allowed apps ({})",
                        c.allowed_apps.join(", ")
                    ),
                    "constraint.allowed_apps",
                ));
            }
        }

        if c.read_only {
            let safe_nav: HashSet<&str> = SAFE_NAV_KEYS.iter().copied().collect();
            let is_nav_press = verb == "press"
                && !cmd.keys.is_empty()
                && cmd.keys.iter().all(|k| safe_nav.contains(k.as_str()));
            if !READ_ONLY_VERBS.contains(&verb) && !is_nav_press {
                return Some(PreActionVerdict::new(
                    "deny",
                    format!("pre-action constraint: read-only mode blocks mutating act '{verb}'"),
                    "constraint.read_only",
                ));
            }
        }

        if c.forbidden_verbs.iter().any(|fv| fv == &verb.to_lowercase()) {
            return Some(PreActionVerdict::new(
                "deny",
                format!("pre-action constraint: verb '{verb}' is forbidden"),
                "constraint.forbidden_verb",
            ));
        }

        if PRE_TEXT_VERBS.contains(&verb) {
            let text = cmd.text.as_deref().unwrap_or("");
            if let Some(max_len) = c.max_text_length {
                let char_len = text.chars().count();
                if char_len > max_len {
                    return Some(PreActionVerdict::new(
                        "deny",
                        format!(
                            "pre-action constraint: text length {char_len} exceeds max {max_len}"
                        ),
                        "constraint.max_text_length",
                    ));
                }
            }
            if let Some(hit) = text_matches_forbidden(text, &c.forbidden_text_patterns) {
                return Some(PreActionVerdict::new(
                    "deny",
                    format!(
                        "pre-action constraint: typed text matches forbidden pattern '{hit}'"
                    ),
                    "constraint.forbidden_text",
                ));
            }
        }
    }

    // ---------------- 2. Observed element table checks ----------------
    if let Some(tbl) = element_table {
        if !tbl.elements.is_empty() || tbl.frame.is_some() {
            // E1: Element command referencing an id missing from observed table
            if ELEMENT_VERBS.contains(&verb) {
                let ref_id = cmd.n.or_else(|| cmd.element.as_ref().and_then(|e| e.n));
                if let Some(id) = ref_id {
                    if !tbl.elements.is_empty() {
                        match tbl.elements.get(&id) {
                            None => {
                                return Some(PreActionVerdict::new(
                                    "confirm",
                                    format!(
                                        "pre-action: element #{id} is not in the observed element table"
                                    ),
                                    "table.missing_element",
                                ));
                            }
                            Some(found) => {
                                resolved_el = Some(found);
                            }
                        }
                    }
                }
            }

            // E2: Coordinate bounds + hit-test against observed element table
            if COORDINATE_VERBS.contains(&verb) {
                if let (Some(px), Some(py)) = (cmd.x, cmd.y) {
                    if !px.is_finite() || !py.is_finite() {
                        return Some(PreActionVerdict::new(
                            "confirm",
                            "pre-action: non-finite coordinates",
                            "table.out_of_bounds",
                        ));
                    }
                    if let Some([fw, fh]) = tbl.frame {
                        if px < 0.0 || px >= fw as f64 || py < 0.0 || py >= fh as f64 {
                            return Some(PreActionVerdict::new(
                                "confirm",
                                format!(
                                    "pre-action: coordinates ({px:.0}, {py:.0}) outside observed frame {fw}x{fh}"
                                ),
                                "table.out_of_bounds",
                            ));
                        }
                    }
                    if !tbl.elements.is_empty() && MUTATING_COORDINATE_VERBS.contains(&verb) {
                        if let Some((_hit_id, hit_el)) = element_at_point(&tbl.elements, px, py) {
                            if resolved_el.is_none() {
                                resolved_el = Some(hit_el);
                            }
                            if hit_el.enabled == Some(false) {
                                return Some(PreActionVerdict::new(
                                    "confirm",
                                    format!(
                                        "pre-action: {verb} at ({px:.0}, {py:.0}) lands on disabled {}",
                                        element_describe(&hit_el.info)
                                    ),
                                    "table.disabled_target",
                                ));
                            }
                            if is_secure_element(hit_el)
                                && !constraints.map(|c| c.allow_secure_fields).unwrap_or(false)
                            {
                                return Some(PreActionVerdict::new(
                                    "confirm",
                                    format!(
                                        "pre-action: {verb} lands on secure/password field {}",
                                        element_describe(&hit_el.info)
                                    ),
                                    "table.secure_field",
                                ));
                            }
                            let risk_why = element_is_risky(hit_el);
                            if !risk_why.is_empty() {
                                return Some(PreActionVerdict::new(
                                    "confirm",
                                    format!(
                                        "pre-action: {verb} at ({px:.0}, {py:.0}) hits {risk_why}"
                                    ),
                                    "table.risky_coord_target",
                                ));
                            }
                        }
                    }
                }
            }

            // E3: Disabled element target on el_* / mutating coordinate commands
            if let Some(el) = resolved_el {
                if (ELEMENT_VERBS.contains(&verb) || MUTATING_COORDINATE_VERBS.contains(&verb))
                    && el.enabled == Some(false)
                {
                    return Some(PreActionVerdict::new(
                        "confirm",
                        format!("pre-action: target {} is disabled", element_describe(&el.info)),
                        "table.disabled_target",
                    ));
                }
            }

            // E4: Typing into secure field or non-editable control
            if PRE_TEXT_VERBS.contains(&verb) {
                if let Some(el) = resolved_el {
                    if is_secure_element(el)
                        && !constraints.map(|c| c.allow_secure_fields).unwrap_or(false)
                    {
                        return Some(PreActionVerdict::new(
                            "confirm",
                            format!(
                                "pre-action: refusing unconfirmed type into secure/password field {}",
                                element_describe(&el.info)
                            ),
                            "table.secure_field",
                        ));
                    }
                    let role = el.info.role.as_deref().unwrap_or("");
                    if NON_EDITABLE_ROLES.contains(&role) {
                        return Some(PreActionVerdict::new(
                            "confirm",
                            format!(
                                "pre-action: cannot type into non-editable {}",
                                element_describe(&el.info)
                            ),
                            "table.non_editable_target",
                        ));
                    }
                }
            }
        }
    }

    // ---------------- 3. Constraint checks needing resolved element / point ----------------
    if let Some(c) = constraints {
        if !c.forbidden_targets.is_empty() {
            if let Some(forb_hit) =
                target_matches_forbidden(resolved_el, under, &c.forbidden_targets)
            {
                let desc = resolved_el
                    .map(|e| element_describe(&e.info))
                    .unwrap_or_else(|| {
                        if under.is_empty() {
                            verb.to_string()
                        } else {
                            under.to_string()
                        }
                    });
                return Some(PreActionVerdict::new(
                    "deny",
                    format!(
                        "pre-action constraint: target {desc} matches forbidden target '{forb_hit}'"
                    ),
                    "constraint.forbidden_target",
                ));
            }
        }

        if let Some([rx, ry, rw, rh]) = c.stay_within_region {
            if let Some((px, py)) = cmd_point(cmd, resolved_el) {
                if px < rx || px > rx + rw || py < ry || py > ry + rh {
                    return Some(PreActionVerdict::new(
                        "deny",
                        format!(
                            "pre-action constraint: point ({px:.0}, {py:.0}) outside allowed region ({rx:.0},{ry:.0},{rw:.0}x{rh:.0})"
                        ),
                        "constraint.region_bounds",
                    ));
                }
            }
        }
    }

    None
}

pub fn evaluate_pre_action_request(req: &PreActionRequest) -> PreActionResponse {
    let table = req
        .element_table
        .as_ref()
        .map(ObservedElementTable::from_json_value);
    let constraints = req
        .constraints
        .as_ref()
        .and_then(ActionConstraints::from_json_value);
    let verdict = pre_action_check(
        &req.cmd,
        table.as_ref(),
        constraints.as_ref(),
        req.app.as_deref(),
        &req.under,
        &req.targets,
    );
    PreActionResponse { ok: true, verdict }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn stated_constraints_parse_and_enforce() {
        let c = parse_stated_constraints(&[
            "Only act in Notes or Safari.".to_string(),
            "Do not touch Terminal".to_string(),
            "Never click Delete or Submit".to_string(),
            "Never type password or ssn".to_string(),
        ]);
        assert!(c.allowed_apps.contains(&"Notes".to_string()));
        assert!(c.forbidden_apps.contains(&"Terminal".to_string()));
        assert!(c.forbidden_targets.contains(&"Delete".to_string()));

        // Allowed bundle ID match
        let click = PreActionCommand {
            verb: "click".into(),
            x: Some(10.0),
            y: Some(10.0),
            ..Default::default()
        };
        assert!(pre_action_check(&click, None, Some(&c), Some("com.apple.Notes"), "", &[]).is_none());

        // Forbidden app denied
        let v_forb = pre_action_check(&click, None, Some(&c), Some("com.apple.Terminal"), "", &[]).unwrap();
        assert_eq!(v_forb.action, "deny");
        assert_eq!(v_forb.rule, "constraint.forbidden_app");

        // Outside allowed apps denied
        let v_out = pre_action_check(&click, None, Some(&c), Some("com.tinyspeck.slackmacgap"), "", &[]).unwrap();
        assert_eq!(v_out.action, "deny");
        assert_eq!(v_out.rule, "constraint.allowed_apps");

        // Secret hint SSN denied
        let type_ssn = PreActionCommand {
            verb: "type".into(),
            text: Some("my ssn is 123-45-6789".into()),
            ..Default::default()
        };
        let v_ssn = pre_action_check(&type_ssn, None, Some(&c), Some("Notes"), "", &[]).unwrap();
        assert_eq!(v_ssn.action, "deny");
        assert_eq!(v_ssn.rule, "constraint.forbidden_text");
    }

    #[test]
    fn observed_element_table_e1_to_e4_checks() {
        let tbl = ObservedElementTable::from_json_value(&json!({
            "frame": [1000, 800],
            "elements": [
                {"n": 1, "role": "AXButton", "title": "Delete", "x": 100, "y": 100, "w": 80, "h": 30, "enabled": true},
                {"n": 2, "role": "AXButton", "title": "Save", "x": 200, "y": 100, "w": 80, "h": 30, "enabled": false},
                {"n": 3, "role": "AXSecureTextField", "title": "Password", "x": 300, "y": 100, "w": 200, "h": 30, "enabled": true}
            ]
        }));

        // E1 missing element id
        let missing = PreActionCommand { verb: "el_press".into(), n: Some(99), ..Default::default() };
        assert_eq!(pre_action_check(&missing, Some(&tbl), None, None, "", &[]).unwrap().rule, "table.missing_element");

        // E2 out of bounds
        let oob = PreActionCommand { verb: "click".into(), x: Some(1500.0), y: Some(10.0), ..Default::default() };
        assert_eq!(pre_action_check(&oob, Some(&tbl), None, None, "", &[]).unwrap().rule, "table.out_of_bounds");

        // E2 risky hit test
        let hit_del = PreActionCommand { verb: "click".into(), x: Some(120.0), y: Some(115.0), ..Default::default() };
        assert_eq!(pre_action_check(&hit_del, Some(&tbl), None, None, "", &[]).unwrap().rule, "table.risky_coord_target");

        // E2 disabled hit test
        let hit_dis = PreActionCommand { verb: "click".into(), x: Some(220.0), y: Some(115.0), ..Default::default() };
        assert_eq!(pre_action_check(&hit_dis, Some(&tbl), None, None, "", &[]).unwrap().rule, "table.disabled_target");

        // E4 typing into secure field
        let type_pw = PreActionCommand { verb: "el_type".into(), n: Some(3), text: Some("secret".into()), ..Default::default() };
        assert_eq!(pre_action_check(&type_pw, Some(&tbl), None, None, "", &[]).unwrap().rule, "table.secure_field");

        // E4 typing into non-editable button
        let type_btn = PreActionCommand { verb: "el_type".into(), n: Some(1), text: Some("hi".into()), ..Default::default() };
        assert_eq!(pre_action_check(&type_btn, Some(&tbl), None, None, "", &[]).unwrap().rule, "table.non_editable_target");
    }
}
