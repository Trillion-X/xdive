//! Declarative projection and config-patching codecs loaded from
//! `read-data/projection-codecs.json`. Zero hardcoded format switches.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::Path;

pub const DEFAULT_PROJECTION_CODECS_JSON: &str =
    include_str!("../../../read-data/projection-codecs.json");

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProjectionCodecsCatalog {
    pub schema: String,
    pub codecs: BTreeMap<String, Value>,
}

impl ProjectionCodecsCatalog {
    pub fn from_embedded_default() -> Self {
        serde_json::from_str(DEFAULT_PROJECTION_CODECS_JSON)
            .expect("embedded projection-codecs.json must be valid JSON")
    }

    pub fn from_json_str(raw: &str) -> Result<Self, String> {
        let parsed: Self = serde_json::from_str(raw)
            .map_err(|e| format!("parse projection-codecs.json: {e}"))?;
        if parsed.schema != "trillion.projection-codecs.v1" {
            return Err(format!(
                "unsupported projection-codecs schema: {}",
                parsed.schema
            ));
        }
        Ok(parsed)
    }

    pub fn markdown_fence_spec(&self) -> MarkdownFenceSpec {
        self.codecs
            .get("markdown_fence")
            .and_then(|v| serde_json::from_value(v.clone()).ok())
            .unwrap_or_default()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MarkdownFenceSpec {
    #[serde(default = "default_start_marker")]
    pub start_marker: String,
    #[serde(default = "default_end_marker")]
    pub end_marker: String,
    #[serde(default = "default_include_template")]
    pub include_template: String,
    #[serde(default = "default_note_template")]
    pub note_template: String,
}

fn default_start_marker() -> String {
    "<!-- xdive:pointer-v1:start -->".to_string()
}

fn default_end_marker() -> String {
    "<!-- xdive:pointer-v1:end -->".to_string()
}

fn default_include_template() -> String {
    "@{canonical_path}".to_string()
}

fn default_note_template() -> String {
    "Pointer managed by mount-system-context-by-pointer (canonical: {canonical_path})".to_string()
}

impl Default for MarkdownFenceSpec {
    fn default() -> Self {
        Self {
            start_marker: default_start_marker(),
            end_marker: default_end_marker(),
            include_template: default_include_template(),
            note_template: default_note_template(),
        }
    }
}

/// Idempotently project a non-destructive marked fence pointing at `canonical_path`
/// while preserving all existing user content outside the fence.
pub fn apply_markdown_fence(
    existing: &str,
    canonical_path: &Path,
    spec: &MarkdownFenceSpec,
) -> String {
    let canon_str = canonical_path.to_string_lossy();
    let include_line = spec
        .include_template
        .replace("{canonical_path}", &canon_str);
    let note_line = spec.note_template.replace("{canonical_path}", &canon_str);
    let block = format!(
        "{}\n<!-- {} -->\n{}\n{}",
        spec.start_marker, note_line, include_line, spec.end_marker
    );

    if let (Some(start), Some(end_rel)) = (
        existing.find(&spec.start_marker),
        existing.find(&spec.end_marker),
    ) {
        if end_rel >= start {
            let after_end = end_rel + spec.end_marker.len();
            let mut out = String::with_capacity(existing.len() + block.len());
            out.push_str(&existing[..start]);
            out.push_str(&block);
            out.push_str(&existing[after_end..]);
            if !out.ends_with('\n') {
                out.push('\n');
            }
            return out;
        }
    }

    let trimmed = existing.trim_start_matches('\n');
    if trimmed.is_empty() {
        format!("{block}\n")
    } else {
        let mut out = format!("{block}\n\n{trimmed}");
        if !out.ends_with('\n') {
            out.push('\n');
        }
        out
    }
}

/// Idempotently prepend an `@<canonical_path>` include directive without altering existing lines.
pub fn apply_include_directive(existing: &str, canonical_path: &Path) -> String {
    let directive = format!("@{}", canonical_path.to_string_lossy());
    if existing.lines().any(|l| l.trim() == directive) {
        let mut out = existing.to_string();
        if !out.is_empty() && !out.ends_with('\n') {
            out.push('\n');
        }
        return out;
    }
    let trimmed = existing.trim_start_matches('\n');
    if trimmed.is_empty() {
        format!("{directive}\n")
    } else {
        let mut out = format!("{directive}\n\n{trimmed}");
        if !out.ends_with('\n') {
            out.push('\n');
        }
        out
    }
}

/// Deterministic JSON object patcher preserving unrelated sibling keys.
pub fn patch_json_path(
    existing_json: &str,
    key_path: &[&str],
    value: Value,
) -> Result<String, String> {
    let mut root: Value = if existing_json.trim().is_empty() {
        Value::Object(serde_json::Map::new())
    } else {
        serde_json::from_str(existing_json).map_err(|e| format!("parse existing JSON: {e}"))?
    };
    if !root.is_object() {
        return Err("existing JSON root must be an object".to_string());
    }
    if key_path.is_empty() {
        return Err("json_patch requires non-empty key_path".to_string());
    }

    let mut cur = &mut root;
    for &segment in &key_path[..key_path.len() - 1] {
        let obj = cur
            .as_object_mut()
            .ok_or_else(|| format!("non-object encountered at segment '{segment}'"))?;
        cur = obj
            .entry(segment.to_string())
            .or_insert_with(|| Value::Object(serde_json::Map::new()));
        if !cur.is_object() {
            *cur = Value::Object(serde_json::Map::new());
        }
    }
    let leaf = key_path[key_path.len() - 1];
    let obj = cur
        .as_object_mut()
        .ok_or_else(|| format!("non-object parent for leaf '{leaf}'"))?;
    obj.insert(leaf.to_string(), value);

    let mut formatted =
        serde_json::to_string_pretty(&root).map_err(|e| format!("serialize JSON: {e}"))?;
    formatted.push('\n');
    Ok(formatted)
}

/// Deterministic TOML table upserter preserving comments and unrelated tables.
pub fn upsert_toml_table(
    existing_toml: &str,
    table_header: &str,
    entries: &[(String, String)],
) -> String {
    let header_line = format!("[{table_header}]");
    let mut new_section = vec![header_line.clone()];
    for (k, v) in entries {
        new_section.push(format!("{k} = {v}"));
    }

    let lines: Vec<&str> = existing_toml.lines().collect();
    let mut start_idx = None;
    let mut end_idx = lines.len();

    for (idx, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if start_idx.is_none() {
            if trimmed == header_line {
                start_idx = Some(idx);
            }
        } else if trimmed.starts_with('[') && trimmed.ends_with(']') {
            end_idx = idx;
            break;
        }
    }

    let mut out: Vec<String> = Vec::new();
    if let Some(s) = start_idx {
        out.extend(lines[..s].iter().map(|l| (*l).to_string()));
        out.extend(new_section);
        if end_idx < lines.len() {
            if !out.last().map(|l| l.is_empty()).unwrap_or(true) {
                out.push(String::new());
            }
            out.extend(lines[end_idx..].iter().map(|l| (*l).to_string()));
        }
    } else {
        out.extend(lines.iter().map(|l| (*l).to_string()));
        if !out.is_empty() && !out.last().map(|l| l.is_empty()).unwrap_or(true) {
            out.push(String::new());
        }
        out.extend(new_section);
    }

    let mut rendered = out.join("\n");
    if !rendered.ends_with('\n') {
        rendered.push('\n');
    }
    rendered
}
