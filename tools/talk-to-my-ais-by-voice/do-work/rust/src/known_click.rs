//! Zero-model known-click AX element cache/lookup & V75-C AX ref press.
//!
//! Full Rust port of `server/known_click.py` + `read-data/known-click.json`:
//! - Resolves a unique enabled element by label (`click "Send" button`) or `#id` / `ref:<id>`.
//! - Strictly excludes global coordinate clicks fail-closed (`GlobalCoordinateClickExcluded`).

use crate::error::VoiceDeskError;
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;
use std::sync::OnceLock;
use std::time::Instant;

pub const DEFAULT_KNOWN_CLICK_JSON: &str = include_str!("../../../read-data/known-click.json");

pub const ELEMENT_TEXT_KEYS: &[&str] = &[
    "title",
    "label",
    "placeholder",
    "id",
    "value",
    "help",
    "ancestor",
    "dialog",
];

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct KnownClickPolicy {
    #[serde(default = "default_version")]
    pub version: u32,
    #[serde(default = "default_method")]
    pub method: String,
    #[serde(default)]
    pub allow_global_coordinate_click: bool,
    #[serde(default = "default_budget_ms")]
    pub v12_known_click_budget_ms: f64,
    #[serde(default)]
    pub pressable_roles: Vec<String>,
    #[serde(default)]
    pub refusal_reasons: HashMap<String, String>,
}

fn default_version() -> u32 { 1 }
fn default_method() -> String { "ax_ref_press".to_string() }
fn default_budget_ms() -> f64 { 16.0 }

impl KnownClickPolicy {
    pub fn load_default() -> Result<Self, VoiceDeskError> {
        let p: Self = serde_json::from_str(DEFAULT_KNOWN_CLICK_JSON).map_err(|e| {
            VoiceDeskError::InvalidJson {
                message: e.to_string(),
            }
        })?;
        Ok(p)
    }

    pub fn load_from_path(path: impl AsRef<Path>) -> Result<Self, VoiceDeskError> {
        let raw = std::fs::read_to_string(path.as_ref()).map_err(|e| VoiceDeskError::Io {
            message: format!("failed to read {}: {e}", path.as_ref().display()),
        })?;
        serde_json::from_str(&raw).map_err(|e| VoiceDeskError::InvalidJson {
            message: e.to_string(),
        })
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct ClickElement {
    #[serde(default)]
    pub role: Option<String>,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub placeholder: Option<String>,
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub value: Option<String>,
    #[serde(default)]
    pub help: Option<String>,
    #[serde(default)]
    pub ancestor: Option<String>,
    #[serde(default)]
    pub dialog: Option<String>,
    #[serde(default)]
    pub enabled: Option<bool>,
    #[serde(rename = "ref", alias = "ax_ref", default)]
    pub ax_ref: Option<String>,
}

impl ClickElement {
    pub fn field_str(&self, key: &str) -> Option<&str> {
        match key {
            "title" => self.title.as_deref(),
            "label" => self.label.as_deref(),
            "placeholder" => self.placeholder.as_deref(),
            "id" => self.id.as_deref(),
            "value" => self.value.as_deref(),
            "help" => self.help.as_deref(),
            "ancestor" => self.ancestor.as_deref(),
            "dialog" => self.dialog.as_deref(),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
pub struct ClickElementTable {
    pub elements: BTreeMap<i32, ClickElement>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct KnownClickResult {
    pub pressed: bool,
    pub element_id: Option<i32>,
    pub label: String,
    pub method: String,
    pub elapsed_ms: f64,
    pub budget_ms: f64,
    pub within_budget: bool,
    pub reason: String,
    pub used_global_coords: bool,
}

fn norm(s: &str) -> String {
    s.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn ref_id_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i)^\s*(?:click|press|tap)\s+(?:#|ref:)(\d+)\s*$").unwrap())
}

fn click_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r#"(?i)^\s*(?:click|press|tap)\s+(?:the\s+)?(.+?)\s*(?:button)?\s*$"#).unwrap()
    })
}

fn strip_matching_quotes(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let first = trimmed.chars().next()?;
    let last = trimmed.chars().next_back()?;
    let quoted_start = first == '"' || first == '“';
    let quoted_end = last == '"' || last == '”';
    if quoted_start && quoted_end && trimmed.chars().count() >= 2 {
        let mut chars = trimmed.chars();
        chars.next();
        chars.next_back();
        Some(chars.as_str().to_string())
    } else if !quoted_start && !quoted_end {
        Some(trimmed.to_string())
    } else {
        None
    }
}

fn match_candidates(text: &str, table: &ClickElementTable) -> (Vec<i32>, Vec<i32>, String) {
    if let Some(caps) = ref_id_re().captures(text) {
        if let Ok(num) = caps[1].parse::<i32>() {
            let lbl = format!("#{num}");
            return match table.elements.get(&num) {
                None => (Vec::new(), Vec::new(), lbl),
                Some(el) if el.enabled == Some(false) => (Vec::new(), vec![num], lbl),
                Some(_) => (vec![num], Vec::new(), lbl),
            };
        }
    }

    let Some(caps) = click_re().captures(text) else {
        return (Vec::new(), Vec::new(), String::new());
    };
    let Some(label) = strip_matching_quotes(&caps[1]) else {
        return (Vec::new(), Vec::new(), String::new());
    };
    let want = norm(&label);
    let mut enabled_hits = Vec::new();
    let mut disabled_hits = Vec::new();

    for (&n, el) in &table.elements {
        let matched = ELEMENT_TEXT_KEYS
            .iter()
            .any(|&k| el.field_str(k).map(|v| norm(v) == want).unwrap_or(false));
        if matched {
            if el.enabled == Some(false) {
                disabled_hits.push(n);
            } else {
                enabled_hits.push(n);
            }
        }
    }
    (enabled_hits, disabled_hits, label)
}

/// Return the unique enabled element ID matching `text`, or `None` when missing/ambiguous/disabled.
pub fn known_element(text: &str, table: &ClickElementTable) -> Option<i32> {
    let (enabled_hits, _, _) = match_candidates(text, table);
    if enabled_hits.len() == 1 {
        Some(enabled_hits[0])
    } else {
        None
    }
}

/// V75-C ref press under V12 known-click path (global coordinate clicks strictly excluded).
pub fn known_ref_press<F>(
    text: &str,
    table: &ClickElementTable,
    policy: Option<&KnownClickPolicy>,
    allow_coordinate_fallback: bool,
    mut ax_press_fn: Option<F>,
) -> Result<KnownClickResult, VoiceDeskError>
where
    F: FnMut(&str) -> bool,
{
    let t0 = Instant::now();
    let default_pol = KnownClickPolicy::load_default()?;
    let cfg = policy.unwrap_or(&default_pol);
    let budget_ms = cfg.v12_known_click_budget_ms;
    let method = cfg.method.clone();

    if allow_coordinate_fallback || cfg.allow_global_coordinate_click {
        let msg = cfg
            .refusal_reasons
            .get("global_click_excluded")
            .cloned()
            .unwrap_or_else(|| {
                "Global coordinate clicks are excluded under the V75-C AX ref-press path.".to_string()
            });
        return Err(VoiceDeskError::GlobalCoordinateClickExcluded { message: msg });
    }

    let (enabled_hits, disabled_hits, label) = match_candidates(text, table);
    if enabled_hits.len() > 1 {
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
        return Ok(KnownClickResult {
            pressed: false,
            element_id: None,
            label,
            method,
            elapsed_ms,
            budget_ms,
            within_budget: elapsed_ms <= budget_ms,
            reason: "ambiguous".to_string(),
            used_global_coords: false,
        });
    }
    if enabled_hits.is_empty() {
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
        return Ok(KnownClickResult {
            pressed: false,
            element_id: if disabled_hits.len() == 1 {
                Some(disabled_hits[0])
            } else {
                None
            },
            label,
            method,
            elapsed_ms,
            budget_ms,
            within_budget: elapsed_ms <= budget_ms,
            reason: if !disabled_hits.is_empty() {
                "disabled".to_string()
            } else {
                "not_found".to_string()
            },
            used_global_coords: false,
        });
    }

    let eid = enabled_hits[0];
    let el = &table.elements[&eid];
    let pressable: HashSet<&str> = cfg.pressable_roles.iter().map(String::as_str).collect();
    if let Some(ref role) = el.role {
        if !pressable.is_empty() && !pressable.contains(role.as_str()) {
            let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
            return Ok(KnownClickResult {
                pressed: false,
                element_id: Some(eid),
                label,
                method,
                elapsed_ms,
                budget_ms,
                within_budget: elapsed_ms <= budget_ms,
                reason: "role_not_pressable".to_string(),
                used_global_coords: false,
            });
        }
    }

    let Some(ref ax_ref) = el.ax_ref.as_deref().map(str::trim).filter(|s| !s.is_empty()) else {
        let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
        return Ok(KnownClickResult {
            pressed: false,
            element_id: Some(eid),
            label,
            method,
            elapsed_ms,
            budget_ms,
            within_budget: elapsed_ms <= budget_ms,
            reason: "missing_ref".to_string(),
            used_global_coords: false,
        });
    };

    let (ok, reason) = match ax_press_fn.as_mut() {
        Some(f) => {
            let pressed = f(ax_ref);
            (pressed, if pressed { "ok" } else { "ax_press_failed" })
        }
        None => (false, "ax_backend_unattached"),
    };
    let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
    Ok(KnownClickResult {
        pressed: ok,
        element_id: Some(eid),
        label,
        method,
        elapsed_ms,
        budget_ms,
        within_budget: elapsed_ms <= budget_ms,
        reason: reason.to_string(),
        used_global_coords: false,
    })
}
