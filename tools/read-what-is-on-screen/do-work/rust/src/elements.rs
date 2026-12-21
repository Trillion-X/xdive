//! Accessibility element tables for structured screen reading (full parity with `elements.py`
//! + Pattern 108 Snapshot With References & Incremental Diff).
//!
//! Covers both `tool-registry` and `xdive` superset:
//! - Validation, Unicode Cf stripping, off-screen centre dropping, MAX_ELEMENTS (150) / MAX_WIRE_ELEMENTS (300).
//! - Compact prompt lines (`pixels` and `norm1000`), `state_text`, `save_full_table`, V76-18b `filtered_lines` & `filtered_read`.
//! - Pattern 108 stable reference assignment & snapshot diff (`diff_tables`).
//! - Thread-safe `ElementStore` with `put`, `receive` (`unchanged: true`), `clear`, `for_frame`, `next_table`, `wait_for`.

use crate::app_notes::is_char_printable;
use crate::error::ScreenReadError;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

pub const MAX_ELEMENTS: usize = 150;
pub const MAX_WIRE_ELEMENTS: usize = 300;
pub const MAX_TEXT: usize = 200;
pub const PROMPT_VALUE_CHARS: usize = 60;

pub const NAME_KEYS: &[&str] = &["title", "label", "placeholder", "help", "id"];
pub const TEXT_KEYS: &[&str] = &[
    "title",
    "label",
    "placeholder",
    "id",
    "value",
    "help",
    "ancestor",
    "dialog",
];
pub const LAYERS: &[&str] = &["menu", "popover", "sheet", "dialog"];
pub const ACTIONABLE: &[&str] = &[
    "AXButton",
    "AXCheckBox",
    "AXRadioButton",
    "AXMenuItem",
    "AXMenuButton",
    "AXPopUpButton",
    "AXLink",
    "AXDisclosureTriangle",
    "AXTab",
    "AXTextField",
    "AXTextArea",
    "AXSearchField",
    "AXComboBox",
    "AXCell",
    "AXRow",
    "AXSlider",
    "AXIncrementor",
    "AXColorWell",
];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AxElement {
    pub role: String,
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub help: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ancestor: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dialog: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub layer: Option<String>,
    /// Pattern 108 stable reference tag assigned across frames (e.g. `ref:e1`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stable_ref: Option<String>,
}

impl AxElement {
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

    pub fn is_actionable(&self) -> bool {
        ACTIONABLE.iter().any(|&r| r == self.role)
    }

    /// Structural fingerprint used by Pattern 108 stable-ref matching across frames.
    pub fn structural_key(&self) -> String {
        format!(
            "{}|{}|{}|{}|{}",
            self.role,
            element_name(self),
            self.id.as_deref().unwrap_or(""),
            self.ancestor.as_deref().unwrap_or(""),
            self.layer.as_deref().unwrap_or("")
        )
    }
}

/// Double-quoted string with backslash, quote, newline, and tab escapes.
pub fn quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            other => out.push(other),
        }
    }
    out.push('"');
    out
}

fn truncate_chars(s: &str, max_chars: usize) -> &str {
    match s.char_indices().nth(max_chars) {
        Some((idx, _)) => &s[..idx],
        None => s,
    }
}

/// Visible name: title, label, placeholder, help (tooltip), then id.
pub fn element_name(el: &AxElement) -> String {
    for &k in NAME_KEYS {
        if let Some(v) = el.field_str(k) {
            let trimmed = v.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    String::new()
}

/// `AXButton` -> `button`, `AXTextField` -> `textfield`.
pub fn element_role(el: &AxElement) -> String {
    let r = el.role.as_str();
    let stripped = r.strip_prefix("AX").unwrap_or(r).to_lowercase();
    if stripped.is_empty() {
        "element".to_string()
    } else {
        stripped
    }
}

/// Describe an element safely (name capped at 80 chars).
pub fn element_describe(el: &AxElement) -> String {
    let name = element_name(el);
    if !name.is_empty() {
        return format!("{} {}", element_role(el), quote(truncate_chars(&name, 80)));
    }
    if let Some(anc) = el.ancestor.as_deref() {
        let trimmed = anc.trim();
        if !trimmed.is_empty() {
            return format!(
                "{} in {}",
                element_role(el),
                quote(truncate_chars(trimmed, 80))
            );
        }
    }
    element_role(el)
}

/// Every name the element goes by, plus nearest named ancestor when unnamed.
pub fn element_names(el: &AxElement) -> Vec<String> {
    let mut out = Vec::new();
    for &k in NAME_KEYS {
        if let Some(v) = el.field_str(k) {
            let trimmed = v.trim();
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
        }
    }
    if out.is_empty() {
        if let Some(anc) = el.ancestor.as_deref() {
            let trimmed = anc.trim();
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
        }
    }
    out
}

/// Title and text of the dialog, sheet, or alert around the element, or empty string.
pub fn element_dialog(el: &AxElement) -> String {
    el.dialog
        .as_deref()
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

fn is_unicode_format_cf(c: char) -> bool {
    matches!(
        c,
        '\u{00AD}'
            | '\u{061C}'
            | '\u{180E}'
            | '\u{200B}'..='\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{206F}'
            | '\u{FEFF}'
            | '\u{FFF9}'..='\u{FFFB}'
    )
}

/// One line of printable text, capped at `MAX_TEXT`; drops invisible format characters (Cf).
pub fn clean_text(v: Option<&Value>) -> Option<String> {
    let raw = v?.as_str()?;
    let mut cleaned = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if is_char_printable(ch) {
            cleaned.push(ch);
        } else if !is_unicode_format_cf(ch) {
            cleaned.push(' ');
        }
    }
    let collapsed: String = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return None;
    }
    Some(truncate_chars(&collapsed, MAX_TEXT).to_string())
}

fn extract_i32(v: Option<&Value>) -> Option<i32> {
    let val = v?;
    if val.is_boolean() {
        return None;
    }
    let n = val.as_i64()?;
    if n >= -(1i64 << 31) && n < (1i64 << 31) {
        Some(n as i32)
    } else {
        None
    }
}

/// Python-compatible floor division by 2 (`x // 2`).
#[inline]
fn floor_div2(v: i32) -> i32 {
    v.div_euclid(2)
}

/// Python-compatible banker's rounding (`round(x)`).
#[inline]
fn round_half_even(x: f64) -> i64 {
    let f = x.floor();
    let frac = x - f;
    if (frac - 0.5).abs() < 1e-12 {
        let fi = f as i64;
        if fi % 2 == 0 {
            fi
        } else {
            fi + 1
        }
    } else {
        x.round() as i64
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FilteredReadResult {
    pub query: String,
    pub lines: Vec<String>,
    pub matched_ids: Vec<i32>,
    pub total_elements: usize,
    pub saved_full_path: Option<String>,
}

impl FilteredReadResult {
    pub fn format_output(&self) -> String {
        let header = format!(
            "[filtered elements: {}/{} matched {:?}]",
            self.lines.len(),
            self.total_elements,
            self.query
        );
        let mut parts = vec![header];
        if !self.lines.is_empty() {
            parts.push(self.lines.join("\n"));
        }
        if let Some(ref p) = self.saved_full_path {
            parts.push(format!("[full table saved: {p}]"));
        }
        parts.join("\n")
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ElementDiffEntry {
    pub n: i32,
    pub stable_ref: Option<String>,
    pub line: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ElementTableDiff {
    pub table: String,
    pub from_frame_seq: i32,
    pub to_frame_seq: i32,
    pub added: Vec<ElementDiffEntry>,
    pub removed: Vec<ElementDiffEntry>,
    pub changed: Vec<ElementDiffEntry>,
    pub unchanged_count: usize,
}

#[derive(Debug, Clone)]
pub struct ElementTable {
    pub table: String,
    pub frame_seq: i32,
    pub width: i32,
    pub height: i32,
    /// Capped insertion-ordered elements (up to `MAX_ELEMENTS`).
    pub elements: Vec<(i32, AxElement)>,
    /// Complete untruncated elements (up to `MAX_WIRE_ELEMENTS`).
    pub full_elements: Vec<(i32, AxElement)>,
    pub truncated: bool,
    pub created_at: Instant,
    index: HashMap<i32, usize>,
    full_index: HashMap<i32, usize>,
}

impl ElementTable {
    pub fn new(
        table: String,
        frame_seq: i32,
        width: i32,
        height: i32,
        elements: Vec<(i32, AxElement)>,
        full_elements: Vec<(i32, AxElement)>,
        truncated: bool,
    ) -> Self {
        let index = elements
            .iter()
            .enumerate()
            .map(|(i, (n, _))| (*n, i))
            .collect();
        let full_index = full_elements
            .iter()
            .enumerate()
            .map(|(i, (n, _))| (*n, i))
            .collect();
        Self {
            table,
            frame_seq,
            width,
            height,
            elements,
            full_elements,
            truncated,
            created_at: Instant::now(),
            index,
            full_index,
        }
    }

    pub fn get(&self, n: i32) -> Option<&AxElement> {
        self.index.get(&n).map(|&i| &self.elements[i].1)
    }

    pub fn get_any(&self, n: i32) -> Option<&AxElement> {
        self.full_index.get(&n).map(|&i| &self.full_elements[i].1)
    }

    pub fn len(&self) -> usize {
        self.elements.len()
    }

    pub fn is_empty(&self) -> bool {
        self.elements.is_empty()
    }

    pub fn fits(&self, width: i32, height: i32) -> bool {
        self.width == width && self.height == height
    }

    pub fn format_line(&self, n: i32, el: &AxElement, space: &str) -> String {
        let mut cx = (el.x + floor_div2(el.w)) as i64;
        let mut cy = (el.y + floor_div2(el.h)) as i64;
        if space == "norm1000" {
            cx = round_half_even((cx as f64) * 1000.0 / (self.width.max(1) as f64));
            cy = round_half_even((cy as f64) * 1000.0 / (self.height.max(1) as f64));
        }
        let name = element_name(el);
        let mut line = format!("#{n} {}", element_role(el));
        if !name.is_empty() {
            line.push(' ');
            line.push_str(&quote(truncate_chars(&name, PROMPT_VALUE_CHARS)));
        }
        if let Some(ref value) = el.value {
            if !value.is_empty() && value != &name {
                line.push_str(" = ");
                line.push_str(&quote(truncate_chars(value, PROMPT_VALUE_CHARS)));
            }
        }
        if el.enabled == Some(false) {
            line.push_str(" (disabled)");
        }
        if let Some(ref layer) = el.layer {
            if !layer.is_empty() {
                line.push_str(&format!(" (in open {layer})"));
            }
        }
        format!("{line} @{cx},{cy}")
    }

    /// Compact prompt lines: `#2 button "Search" @734,144`.
    pub fn lines(&self, space: &str, limit: usize) -> Vec<String> {
        self.elements
            .iter()
            .take(limit)
            .map(|(n, el)| self.format_line(*n, el, space))
            .collect()
    }

    /// Names and values for a decision question.
    pub fn state_text(&self, limit: usize) -> String {
        let mut parts = Vec::new();
        for (_, el) in self.elements.iter().take(limit) {
            let name = element_name(el);
            let value = el.value.as_deref().unwrap_or("");
            if name.is_empty() && value.is_empty() {
                continue;
            }
            let mut s = if !name.is_empty() {
                format!("{} {}", element_role(el), quote(truncate_chars(&name, 40)))
            } else {
                element_role(el)
            };
            if !value.is_empty() && value != name {
                s.push_str(&format!(
                    " = {}",
                    quote(truncate_chars(value, PROMPT_VALUE_CHARS))
                ));
            }
            parts.push(s);
        }
        parts.join("; ")
    }

    /// Atomically save the complete untruncated element table (JSON + formatted lines) to `path`.
    pub fn save_full_table(&self, path: impl AsRef<Path>, space: &str) -> Result<PathBuf, ScreenReadError> {
        let dest = path.as_ref().to_path_buf();
        if let Some(parent) = dest.parent() {
            fs::create_dir_all(parent).map_err(|e| ScreenReadError::StorageIo {
                message: format!("failed to create directory {}: {e}", parent.display()),
            })?;
        }

        let lines: Vec<String> = self
            .full_elements
            .iter()
            .map(|(n, el)| self.format_line(*n, el, space))
            .collect();
        let elements_json: Vec<Value> = self
            .full_elements
            .iter()
            .map(|(n, el)| {
                let mut map = match serde_json::to_value(el) {
                    Ok(Value::Object(m)) => m,
                    _ => Map::new(),
                };
                map.insert("n".to_string(), Value::from(*n));
                Value::Object(map)
            })
            .collect();

        let payload = serde_json::json!({
            "table": self.table,
            "frame_seq": self.frame_seq,
            "frame": [self.width, self.height],
            "total_elements": self.full_elements.len(),
            "truncated": self.truncated,
            "lines": lines,
            "elements": elements_json,
        });

        let mut tmp_os = dest.as_os_str().to_os_string();
        tmp_os.push(format!(".{}.tmp", std::process::id()));
        let tmp = PathBuf::from(tmp_os);

        let body = format!(
            "{}\n",
            serde_json::to_string_pretty(&payload).map_err(|e| ScreenReadError::StorageIo {
                message: e.to_string(),
            })?
        );
        fs::write(&tmp, body).map_err(|e| ScreenReadError::StorageIo {
            message: format!("failed to write {}: {e}", tmp.display()),
        })?;
        fs::rename(&tmp, &dest).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            ScreenReadError::StorageIo {
                message: format!("failed to rename {} -> {}: {e}", tmp.display(), dest.display()),
            }
        })?;
        Ok(dest)
    }

    /// V76-18b: Filter accessibility elements by substring(s) and optionally save the full table.
    pub fn filtered_lines(
        &self,
        queries: &[String],
        space: &str,
        limit: usize,
        save_full_to: Option<&Path>,
    ) -> Result<FilteredReadResult, ScreenReadError> {
        let saved_path = match save_full_to {
            Some(p) => Some(self.save_full_table(p, space)?.display().to_string()),
            None => None,
        };
        let terms: Vec<String> = queries
            .iter()
            .map(|q| q.trim().to_lowercase())
            .filter(|q| !q.is_empty())
            .collect();
        let query_label = if queries.len() == 1 {
            queries[0].trim().to_string()
        } else {
            terms.join(" | ")
        };

        let mut matched_lines = Vec::new();
        let mut matched_ids = Vec::new();
        for (n, el) in &self.full_elements {
            let line = self.format_line(*n, el, space);
            if !terms.is_empty() {
                let mut hay = String::new();
                hay.push_str(&line);
                hay.push(' ');
                hay.push_str(&el.role);
                for &k in TEXT_KEYS {
                    if let Some(v) = el.field_str(k) {
                        hay.push(' ');
                        hay.push_str(v);
                    }
                }
                let hay_low = hay.to_lowercase();
                if !terms.iter().any(|t| hay_low.contains(t)) {
                    continue;
                }
            }
            matched_ids.push(*n);
            matched_lines.push(line);
            if matched_lines.len() >= limit {
                break;
            }
        }

        Ok(FilteredReadResult {
            query: query_label,
            lines: matched_lines,
            matched_ids,
            total_elements: self.full_elements.len(),
            saved_full_path: saved_path,
        })
    }

    /// Pattern 108: Assign stable reference tags (`ref:e1`, `ref:e2`, ...) reusing previous frame's refs
    /// for elements with matching structural keys.
    pub fn assign_stable_refs(&mut self, previous: Option<&ElementTable>, next_counter: &mut u64) {
        let mut prev_by_key: HashMap<String, Vec<String>> = HashMap::new();
        if let Some(prev) = previous {
            for (_, el) in &prev.full_elements {
                if let Some(ref r) = el.stable_ref {
                    prev_by_key
                        .entry(el.structural_key())
                        .or_default()
                        .push(r.clone());
                }
            }
        }
        let mut used_offsets: HashMap<String, usize> = HashMap::new();
        let mut assigned_by_n: HashMap<i32, String> = HashMap::new();

        for (n, el) in &mut self.full_elements {
            let key = el.structural_key();
            let offset = used_offsets.entry(key.clone()).or_insert(0);
            let assigned = if let Some(list) = prev_by_key.get(&key) {
                if *offset < list.len() {
                    let r = list[*offset].clone();
                    *offset += 1;
                    r
                } else {
                    *next_counter += 1;
                    format!("ref:e{}", *next_counter)
                }
            } else {
                *next_counter += 1;
                format!("ref:e{}", *next_counter)
            };
            el.stable_ref = Some(assigned.clone());
            assigned_by_n.insert(*n, assigned);
        }
        for (n, el) in &mut self.elements {
            if let Some(r) = assigned_by_n.get(n) {
                el.stable_ref = Some(r.clone());
            }
        }
    }

    /// Pattern 108: Compute incremental diff between previous snapshot and this snapshot.
    pub fn diff_from(&self, prev: &ElementTable, space: &str) -> ElementTableDiff {
        let mut prev_map: HashMap<String, (i32, &AxElement, String)> = HashMap::new();
        for (n, el) in &prev.full_elements {
            let key = el
                .stable_ref
                .clone()
                .unwrap_or_else(|| format!("{}#{}", el.structural_key(), n));
            prev_map.insert(key, (*n, el, prev.format_line(*n, el, space)));
        }

        let mut added = Vec::new();
        let mut changed = Vec::new();
        let mut unchanged_count = 0usize;
        let mut seen = HashSet::new();

        for (n, el) in &self.full_elements {
            let key = el
                .stable_ref
                .clone()
                .unwrap_or_else(|| format!("{}#{}", el.structural_key(), n));
            let line = self.format_line(*n, el, space);
            seen.insert(key.clone());
            match prev_map.get(&key) {
                None => added.push(ElementDiffEntry {
                    n: *n,
                    stable_ref: el.stable_ref.clone(),
                    line,
                }),
                Some((_, old_el, _)) => {
                    if *old_el == el {
                        unchanged_count += 1;
                    } else {
                        changed.push(ElementDiffEntry {
                            n: *n,
                            stable_ref: el.stable_ref.clone(),
                            line,
                        });
                    }
                }
            }
        }

        let mut removed = Vec::new();
        for (n, el) in &prev.full_elements {
            let key = el
                .stable_ref
                .clone()
                .unwrap_or_else(|| format!("{}#{}", el.structural_key(), n));
            if !seen.contains(&key) {
                removed.push(ElementDiffEntry {
                    n: *n,
                    stable_ref: el.stable_ref.clone(),
                    line: prev.format_line(*n, el, space),
                });
            }
        }

        ElementTableDiff {
            table: self.table.clone(),
            from_frame_seq: prev.frame_seq,
            to_frame_seq: self.frame_seq,
            added,
            removed,
            changed,
            unchanged_count,
        }
    }
}

/// Validate and parse an accessibility element table JSON payload.
pub fn parse_table(data: &Value) -> Result<ElementTable, ScreenReadError> {
    let obj = data
        .as_object()
        .ok_or_else(|| ScreenReadError::InvalidElementTable {
            field: "root".to_string(),
            reason: "expected JSON object".to_string(),
        })?;

    let table = obj
        .get("table")
        .and_then(|v| v.as_str())
        .ok_or_else(|| ScreenReadError::InvalidElementTable {
            field: "table".to_string(),
            reason: "invalid element table id".to_string(),
        })?;
    if table.is_empty()
        || table.chars().count() > 64
        || !crate::app_notes::is_str_printable(table)
    {
        return Err(ScreenReadError::InvalidElementTable {
            field: "table".to_string(),
            reason: "invalid element table id".to_string(),
        });
    }

    let seq = extract_i32(obj.get("frame_seq")).ok_or_else(|| ScreenReadError::InvalidElementTable {
        field: "frame_seq".to_string(),
        reason: "invalid element table frame_seq".to_string(),
    })?;
    if seq < 0 {
        return Err(ScreenReadError::InvalidElementTable {
            field: "frame_seq".to_string(),
            reason: "invalid element table frame_seq".to_string(),
        });
    }

    let frame = obj
        .get("frame")
        .and_then(|v| v.as_array())
        .ok_or_else(|| ScreenReadError::InvalidElementTable {
            field: "frame".to_string(),
            reason: "invalid element table frame size".to_string(),
        })?;
    if frame.len() != 2 {
        return Err(ScreenReadError::InvalidElementTable {
            field: "frame".to_string(),
            reason: "invalid element table frame size".to_string(),
        });
    }
    let w = extract_i32(frame.first()).unwrap_or(0);
    let h = extract_i32(frame.get(1)).unwrap_or(0);
    if w <= 0 || h <= 0 {
        return Err(ScreenReadError::InvalidElementTable {
            field: "frame".to_string(),
            reason: "invalid element table frame size".to_string(),
        });
    }

    let els = obj
        .get("elements")
        .and_then(|v| v.as_array())
        .ok_or_else(|| ScreenReadError::InvalidElementTable {
            field: "elements".to_string(),
            reason: "invalid or oversized element list".to_string(),
        })?;
    if els.len() > MAX_WIRE_ELEMENTS {
        return Err(ScreenReadError::InvalidElementTable {
            field: "elements".to_string(),
            reason: "invalid or oversized element list".to_string(),
        });
    }

    let mut out = Vec::new();
    let mut full_out = Vec::new();
    let mut seen = HashSet::new();

    for e in els {
        let eobj = e.as_object().ok_or_else(|| ScreenReadError::InvalidElement {
            reason: "expected object".to_string(),
        })?;
        let n = extract_i32(eobj.get("n"));
        let role = clean_text(eobj.get("role"));
        let x = extract_i32(eobj.get("x"));
        let y = extract_i32(eobj.get("y"));
        let ew = extract_i32(eobj.get("w"));
        let eh = extract_i32(eobj.get("h"));

        let (Some(n), Some(role), Some(x), Some(y), Some(ew), Some(eh)) = (n, role, x, y, ew, eh)
        else {
            return Err(ScreenReadError::InvalidElement {
                reason: "missing or malformed required fields".to_string(),
            });
        };
        if n < 1 || !seen.insert(n) {
            return Err(ScreenReadError::InvalidElement {
                reason: "invalid or duplicate element id".to_string(),
            });
        }

        let cx = x.saturating_add(floor_div2(ew));
        let cy = y.saturating_add(floor_div2(eh));
        if ew <= 0 || eh <= 0 || cx < 0 || cx >= w || cy < 0 || cy >= h {
            continue;
        }

        let layer = eobj
            .get("layer")
            .and_then(|v| v.as_str())
            .filter(|l| LAYERS.contains(l))
            .map(String::from);
        let enabled = match eobj.get("enabled") {
            Some(Value::Bool(false)) => Some(false),
            _ => None,
        };

        let el = AxElement {
            role: truncate_chars(&role, 64).to_string(),
            x,
            y,
            w: ew,
            h: eh,
            title: clean_text(eobj.get("title")),
            label: clean_text(eobj.get("label")),
            placeholder: clean_text(eobj.get("placeholder")),
            id: clean_text(eobj.get("id")),
            value: clean_text(eobj.get("value")),
            help: clean_text(eobj.get("help")),
            ancestor: clean_text(eobj.get("ancestor")),
            dialog: clean_text(eobj.get("dialog")),
            enabled,
            layer,
            stable_ref: eobj
                .get("stable_ref")
                .and_then(|v| v.as_str())
                .map(String::from),
        };

        if out.len() < MAX_ELEMENTS {
            out.push((n, el.clone()));
        }
        full_out.push((n, el));
    }

    let capped = full_out.len() > MAX_ELEMENTS;
    let truncated = obj.get("truncated") == Some(&Value::Bool(true)) || capped;
    Ok(ElementTable::new(
        table.to_string(),
        seq,
        w,
        h,
        out,
        full_out,
        truncated,
    ))
}

pub fn filtered_read(
    data: &Value,
    queries: &[String],
    space: &str,
    limit: usize,
    save_full_to: Option<&Path>,
) -> Result<FilteredReadResult, ScreenReadError> {
    let table = parse_table(data)?;
    table.filtered_lines(queries, space, limit, save_full_to)
}

/// Maximum wait timeout honored by `ElementStore::wait_for` and `ElementStore::next_table` (60 seconds).
pub const MAX_WAIT_TIMEOUT_MS: u64 = 60_000;

#[derive(Default)]
struct StoreInner {
    latest: Option<ElementTable>,
    received: u64,
    replace_gen: u64,
    ref_counter: u64,
}

/// Thread-safe holder for the newest accessibility element table with bounded `wait_for`,
/// `next_table` replacement notifications, and Pattern 108 ref assignment.
#[derive(Default)]
pub struct ElementStore {
    inner: Mutex<StoreInner>,
    changed: Condvar,
}

impl ElementStore {
    pub fn new() -> Self {
        Self::default()
    }

    fn lock_inner(&self) -> std::sync::MutexGuard<'_, StoreInner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn clamp_timeout(timeout: Duration) -> Duration {
        timeout.min(Duration::from_millis(MAX_WAIT_TIMEOUT_MS))
    }

    pub fn put(&self, mut table: ElementTable) -> Option<ElementTableDiff> {
        let mut g = self.lock_inner();
        let prev = g.latest.clone();
        let mut counter = g.ref_counter;
        table.assign_stable_refs(prev.as_ref(), &mut counter);
        g.ref_counter = counter;
        let diff = prev.as_ref().map(|p| table.diff_from(p, "pixels"));
        g.latest = Some(table);
        g.received = g.received.saturating_add(1);
        g.replace_gen = g.replace_gen.saturating_add(1);
        self.changed.notify_all();
        diff
    }

    pub fn receive(&self, data: &Value) -> Result<Option<ElementTableDiff>, ScreenReadError> {
        if data.get("unchanged") == Some(&Value::Bool(true)) {
            let mut g = self.lock_inner();
            let seq = extract_i32(data.get("frame_seq"));
            let table_id = data.get("table").and_then(|v| v.as_str());
            let frame = data.get("frame").and_then(|v| v.as_array());
            let frame_dims = frame.and_then(|arr| {
                if arr.len() == 2 {
                    Some((extract_i32(arr.first())?, extract_i32(arr.get(1))?))
                } else {
                    None
                }
            });
            if let (Some(ref mut latest), Some(seq), Some(tid), Some((fw, fh))) =
                (&mut g.latest, seq, table_id, frame_dims)
            {
                if latest.table == tid && latest.width == fw && latest.height == fh {
                    latest.frame_seq = latest.frame_seq.max(seq);
                    g.received = g.received.saturating_add(1);
                    self.changed.notify_all();
                }
            }
            return Ok(None);
        }
        let table = parse_table(data)?;
        Ok(self.put(table))
    }

    pub fn clear(&self) {
        let mut g = self.lock_inner();
        g.latest = None;
        self.changed.notify_all();
    }

    pub fn latest(&self) -> Option<ElementTable> {
        self.lock_inner().latest.clone()
    }

    pub fn received_count(&self) -> u64 {
        self.lock_inner().received
    }

    pub fn replace_gen(&self) -> u64 {
        self.lock_inner().replace_gen
    }

    pub fn for_frame(&self, width: i32, height: i32) -> Option<ElementTable> {
        let g = self.lock_inner();
        g.latest
            .as_ref()
            .filter(|t| t.fits(width, height))
            .cloned()
    }

    /// Wait for new table contents (`unchanged` updates only advance `frame_seq` and do NOT
    /// increment `replace_gen`, matching `elements.py:395-400`).
    ///
    /// Returns `Some((new_replace_gen, table))` once `replace_gen > previous_replace_gen`
    /// and a table is present, or `None` when the bounded timeout elapses.
    pub fn next_table(
        &self,
        previous_replace_gen: u64,
        timeout: Duration,
    ) -> Option<(u64, ElementTable)> {
        let clamped = Self::clamp_timeout(timeout);
        let deadline = match Instant::now().checked_add(clamped) {
            Some(d) => d,
            None => return None,
        };
        let mut g = self.lock_inner();
        loop {
            if g.replace_gen > previous_replace_gen {
                if let Some(ref t) = g.latest {
                    return Some((g.replace_gen, t.clone()));
                }
            }
            let now = Instant::now();
            if now >= deadline {
                return None;
            }
            let remaining = deadline.saturating_duration_since(now);
            let (guard, wait_res) = self
                .changed
                .wait_timeout(g, remaining)
                .unwrap_or_else(|e| e.into_inner());
            g = guard;
            if wait_res.timed_out() {
                if g.replace_gen > previous_replace_gen {
                    if let Some(ref t) = g.latest {
                        return Some((g.replace_gen, t.clone()));
                    }
                }
                return None;
            }
        }
    }

    pub fn wait_for(
        &self,
        seq: i32,
        width: i32,
        height: i32,
        timeout: Duration,
    ) -> Option<ElementTable> {
        let clamped = Self::clamp_timeout(timeout);
        let deadline = Instant::now().checked_add(clamped);
        let mut g = self.lock_inner();
        loop {
            if let Some(ref t) = g.latest {
                if t.frame_seq >= seq {
                    break;
                }
            }
            if g.received == 0 {
                break;
            }
            let Some(end) = deadline else {
                break;
            };
            let now = Instant::now();
            if now >= end {
                break;
            }
            let remaining = end.saturating_duration_since(now);
            let (guard, wait_res) = self
                .changed
                .wait_timeout(g, remaining)
                .unwrap_or_else(|e| e.into_inner());
            g = guard;
            if wait_res.timed_out() {
                break;
            }
        }
        g.latest
            .as_ref()
            .filter(|t| t.fits(width, height))
            .cloned()
    }
}
