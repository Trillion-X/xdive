//! Voice- and chat-editable standing instructions store (`~/.xdive/coordinator-instructions.md`).
//!
//! Responsibilities:
//! - Atomic reader/writer for `coordinator-instructions.md` using same-directory temp file + rename.
//! - Open-DATA natural-language standing-rule intent parser (`standing-rule-triggers.json`)
//!   supporting append (`"remember: ..."`, `"add to my instructions: ..."`, `"always ..."`,
//!   `"never ..."`), remove (`"forget the rule about ..."`, `"remove the instruction about ..."`),
//!   and clear directives.
//! - Case-insensitive deduplication so repeated spoken rules never clutter the file.
//! - Socket control-op handlers (`op_get`, `op_set`, `op_patch`) ready for Wave 3 `socket.rs` wiring.

use crate::state::{now_epoch_ms, DaemonError};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

pub const INSTRUCTIONS_FILENAME: &str = "coordinator-instructions.md";
const TRIGGERS_REL_PATH: &str = "tools/talk-to-my-ais-by-voice/read-data/standing-rule-triggers.json";
const BUNDLE_TRIGGERS_REL_PATH: &str =
    "Contents/Resources/brain/tools/talk-to-my-ais-by-voice/read-data/standing-rule-triggers.json";

static TMP_WRITE_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", content = "value", rename_all = "snake_case")]
pub enum RuleMutation {
    Append(String),
    RemoveMatching(String),
    Clear,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StandingRuleTriggers {
    #[serde(default = "default_lead_ins")]
    pub lead_ins: Vec<String>,
    #[serde(default = "default_append_prefixes")]
    pub append_prefixes: Vec<String>,
    #[serde(default = "default_preserve_prefixes")]
    pub preserve_prefixes: Vec<String>,
    #[serde(default = "default_remove_prefixes")]
    pub remove_prefixes: Vec<String>,
    #[serde(default = "default_clear_phrases")]
    pub clear_phrases: Vec<String>,
    #[serde(default = "default_min_preserve_words")]
    pub min_preserve_words: usize,
}

impl Default for StandingRuleTriggers {
    fn default() -> Self {
        Self {
            lead_ins: default_lead_ins(),
            append_prefixes: default_append_prefixes(),
            preserve_prefixes: default_preserve_prefixes(),
            remove_prefixes: default_remove_prefixes(),
            clear_phrases: default_clear_phrases(),
            min_preserve_words: default_min_preserve_words(),
        }
    }
}

fn default_min_preserve_words() -> usize {
    3
}

fn default_lead_ins() -> Vec<String> {
    [
        "hey coordinator",
        "hey xdive",
        "coordinator",
        "xdive",
        "please",
        "can you",
        "could you",
        "go ahead and",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

fn default_append_prefixes() -> Vec<String> {
    [
        "remember:",
        "remember,",
        "remember that",
        "remember to",
        "remember",
        "add to my instructions:",
        "add to my instructions",
        "add to instructions:",
        "add to instructions",
        "add an instruction:",
        "add an instruction",
        "add instruction:",
        "add instruction",
        "add a rule:",
        "add a rule",
        "add rule:",
        "add rule",
        "save to my instructions:",
        "save to my instructions",
        "save to instructions:",
        "save to instructions",
        "standing rule:",
        "new rule:",
        "from now on,",
        "from now on:",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

fn default_preserve_prefixes() -> Vec<String> {
    ["always", "never"].into_iter().map(String::from).collect()
}

fn default_remove_prefixes() -> Vec<String> {
    [
        "forget the rule about",
        "forget rule about",
        "forget the instruction about",
        "forget instruction about",
        "remove the instruction about",
        "remove instruction about",
        "remove the rule about",
        "remove rule about",
        "delete the instruction about",
        "delete instruction about",
        "delete the rule about",
        "delete rule about",
        "drop the rule about",
        "drop rule about",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

fn default_clear_phrases() -> Vec<String> {
    [
        "clear my instructions",
        "clear all my instructions",
        "clear all instructions",
        "clear standing instructions",
        "forget all my instructions",
        "forget all instructions",
        "reset my instructions",
        "wipe my instructions",
    ]
    .into_iter()
    .map(String::from)
    .collect()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InstructionsSnapshot {
    pub path: String,
    pub content: String,
    pub rules: Vec<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RuleApplyOutcome {
    pub action: String,
    pub changed: bool,
    pub rule: Option<String>,
    pub removed: Vec<String>,
    pub reply: String,
    pub snapshot: InstructionsSnapshot,
}

/// Resolve the canonical standing-instructions file path (`$XDIVE_DATA_DIR` or `~/.xdive`).
pub fn default_instructions_path() -> PathBuf {
    if let Ok(dir) = std::env::var("XDIVE_DATA_DIR") {
        let trimmed = dir.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed).join(INSTRUCTIONS_FILENAME);
        }
    }
    let home = std::env::var("HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("."));
    home.join(".xdive").join(INSTRUCTIONS_FILENAME)
}

pub fn instructions_path_in(data_dir: &Path) -> PathBuf {
    data_dir.join(INSTRUCTIONS_FILENAME)
}

/// Load open-DATA trigger configuration from `standing-rule-triggers.json` (or user override
/// in `~/.xdive/standing-rule-triggers.json`), falling back cleanly to built-in defaults.
pub fn load_triggers() -> StandingRuleTriggers {
    if let Ok(env_p) = std::env::var("XDIVE_STANDING_RULE_TRIGGERS_JSON") {
        let p = PathBuf::from(env_p.trim());
        if let Ok(raw) = fs::read_to_string(&p) {
            if let Ok(parsed) = serde_json::from_str::<StandingRuleTriggers>(&raw) {
                return parsed;
            }
        }
    }

    // User-level override in ~/.xdive/standing-rule-triggers.json
    if let Some(parent) = default_instructions_path().parent() {
        let user_override = parent.join("standing-rule-triggers.json");
        if let Ok(raw) = fs::read_to_string(&user_override) {
            if let Ok(parsed) = serde_json::from_str::<StandingRuleTriggers>(&raw) {
                return parsed;
            }
        }
    }

    for root in candidate_repo_roots() {
        for rel in [TRIGGERS_REL_PATH, BUNDLE_TRIGGERS_REL_PATH] {
            let p = root.join(rel);
            if let Ok(raw) = fs::read_to_string(&p) {
                if let Ok(parsed) = serde_json::from_str::<StandingRuleTriggers>(&raw) {
                    return parsed;
                }
            }
        }
    }

    StandingRuleTriggers::default()
}

fn candidate_repo_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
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
    roots
}

/// Read `~/.xdive/coordinator-instructions.md` (empty string if missing).
pub fn get_instructions() -> Result<String, DaemonError> {
    get_instructions_at(&default_instructions_path())
}

pub fn get_instructions_at(path: &Path) -> Result<String, DaemonError> {
    match fs::read_to_string(path) {
        Ok(s) => Ok(s),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(String::new()),
        Err(e) => Err(DaemonError::Internal(format!(
            "read instructions {}: {e}",
            path.display()
        ))),
    }
}

/// Atomically write full content to `~/.xdive/coordinator-instructions.md`.
pub fn set_instructions(content: &str) -> Result<InstructionsSnapshot, DaemonError> {
    set_instructions_at(&default_instructions_path(), content)
}

pub fn set_instructions_at(path: &Path, content: &str) -> Result<InstructionsSnapshot, DaemonError> {
    let normalized = normalize_document(content);
    atomic_write_text(path, &normalized)?;
    Ok(snapshot_from(path, normalized))
}

/// Append a single standing rule to `~/.xdive/coordinator-instructions.md` with case-insensitive dedup.
pub fn append_rule(rule: &str) -> Result<RuleApplyOutcome, DaemonError> {
    append_rule_at(&default_instructions_path(), rule)
}

pub fn append_rule_at(path: &Path, rule: &str) -> Result<RuleApplyOutcome, DaemonError> {
    let clean = clean_rule_text(rule);
    if clean.is_empty() {
        return Err(DaemonError::BadRequest(
            "standing rule must not be empty".to_string(),
        ));
    }

    let existing = get_instructions_at(path)?;
    let target_key = dedup_key(&clean);
    let existing_rules = extract_rules(&existing);
    if let Some(dup) = existing_rules.iter().find(|r| dedup_key(r) == target_key) {
        let snap = snapshot_from(path, existing);
        return Ok(RuleApplyOutcome {
            action: "append".to_string(),
            changed: false,
            rule: Some(dup.clone()),
            removed: Vec::new(),
            reply: format!("Already in your instructions: {dup}."),
            snapshot: snap,
        });
    }

    let mut next = existing.trim_end().to_string();
    if !next.is_empty() {
        next.push('\n');
    }
    next.push_str("- ");
    next.push_str(&clean);
    next.push('\n');

    let snap = set_instructions_at(path, &next)?;
    Ok(RuleApplyOutcome {
        action: "append".to_string(),
        changed: true,
        rule: Some(clean.clone()),
        removed: Vec::new(),
        reply: format!("Saved to your instructions: {clean}."),
        snapshot: snap,
    })
}

/// Remove any standing rules matching `query` (case-insensitive substring or all-token match).
pub fn remove_rule_matching(query: &str) -> Result<RuleApplyOutcome, DaemonError> {
    remove_rule_matching_at(&default_instructions_path(), query)
}

pub fn remove_rule_matching_at(path: &Path, query: &str) -> Result<RuleApplyOutcome, DaemonError> {
    let clean_query = clean_rule_text(query);
    if clean_query.is_empty() {
        return Err(DaemonError::BadRequest(
            "remove query must not be empty".to_string(),
        ));
    }

    let existing = get_instructions_at(path)?;
    let query_lc = clean_query.to_ascii_lowercase();
    let query_tokens: Vec<&str> = query_lc
        .split_whitespace()
        .filter(|t| t.len() >= 2)
        .collect();

    let mut kept_lines: Vec<String> = Vec::new();
    let mut removed: Vec<String> = Vec::new();

    for raw_line in existing.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            kept_lines.push(raw_line.to_string());
            continue;
        }
        let body = strip_bullet_prefix(trimmed);
        let body_lc = body.to_ascii_lowercase();
        let matched = body_lc.contains(&query_lc)
            || (!query_tokens.is_empty() && query_tokens.iter().all(|tok| body_lc.contains(tok)));
        if matched {
            removed.push(body.to_string());
        } else {
            kept_lines.push(raw_line.to_string());
        }
    }

    if removed.is_empty() {
        let snap = snapshot_from(path, existing);
        return Ok(RuleApplyOutcome {
            action: "remove".to_string(),
            changed: false,
            rule: None,
            removed,
            reply: format!("No saved instruction matched {clean_query}."),
            snapshot: snap,
        });
    }

    let next = kept_lines.join("\n");
    let snap = set_instructions_at(path, &next)?;
    let reply = if removed.len() == 1 {
        format!("Removed from your instructions: {}.", removed[0])
    } else {
        format!("Removed {} matching instructions.", removed.len())
    };
    Ok(RuleApplyOutcome {
        action: "remove".to_string(),
        changed: true,
        rule: removed.first().cloned(),
        removed,
        reply,
        snapshot: snap,
    })
}

/// Clear all standing instructions atomically.
pub fn clear_instructions() -> Result<RuleApplyOutcome, DaemonError> {
    clear_instructions_at(&default_instructions_path())
}

pub fn clear_instructions_at(path: &Path) -> Result<RuleApplyOutcome, DaemonError> {
    let existing = get_instructions_at(path)?;
    let prev_rules = extract_rules(&existing);
    let changed = !existing.trim().is_empty();
    let snap = set_instructions_at(path, "")?;
    let reply = if changed {
        "Cleared your standing instructions.".to_string()
    } else {
        "Your instructions are already clear.".to_string()
    };
    Ok(RuleApplyOutcome {
        action: "clear".to_string(),
        changed,
        rule: None,
        removed: prev_rules,
        reply,
        snapshot: snap,
    })
}

/// Apply a parsed `RuleMutation` against the given instructions file path.
pub fn apply_mutation_at(path: &Path, mutation: &RuleMutation) -> Result<RuleApplyOutcome, DaemonError> {
    match mutation {
        RuleMutation::Append(rule) => append_rule_at(path, rule),
        RuleMutation::RemoveMatching(query) => remove_rule_matching_at(path, query),
        RuleMutation::Clear => clear_instructions_at(path),
    }
}

/// Parse a natural spoken or typed utterance into a `RuleMutation` using open-DATA triggers.
pub fn parse_standing_rule_intent(utterance: &str) -> Option<RuleMutation> {
    let triggers = load_triggers();
    parse_standing_rule_intent_with(utterance, &triggers)
}

pub fn parse_standing_rule_intent_with(
    utterance: &str,
    triggers: &StandingRuleTriggers,
) -> Option<RuleMutation> {
    let mut text = utterance.trim();
    if text.is_empty() {
        return None;
    }

    // Strip optional conversational lead-ins ("hey coordinator, ...", "please ...")
    loop {
        let mut stripped_any = false;
        let mut sorted_leads: Vec<&str> = triggers.lead_ins.iter().map(String::as_str).collect();
        sorted_leads.sort_by(|a, b| b.len().cmp(&a.len()));
        for lead in sorted_leads {
            if let Some(rest) = strip_prefix_case_insensitive_boundary(text, lead) {
                let next = rest.trim_start_matches(|c: char| c.is_whitespace() || matches!(c, ',' | ':' | '-'));
                if !next.is_empty() {
                    text = next;
                    stripped_any = true;
                    break;
                }
            }
        }
        if !stripped_any {
            break;
        }
    }

    let trimmed_no_punct = text
        .trim()
        .trim_end_matches(|c: char| matches!(c, '.' | '!' | '?' | ';'));
    let lower_clean = trimmed_no_punct.to_ascii_lowercase();

    // 1. Clear directives (exact phrase match)
    if triggers
        .clear_phrases
        .iter()
        .any(|p| p.trim().eq_ignore_ascii_case(&lower_clean))
    {
        return Some(RuleMutation::Clear);
    }

    // 2. Remove directives (longest prefix first)
    let mut remove_prefixes: Vec<&str> = triggers.remove_prefixes.iter().map(String::as_str).collect();
    remove_prefixes.sort_by(|a, b| b.len().cmp(&a.len()));
    for prefix in remove_prefixes {
        if let Some(rest) = strip_prefix_case_insensitive_boundary(text, prefix) {
            let query = clean_rule_text(rest);
            if !query.is_empty() {
                return Some(RuleMutation::RemoveMatching(query));
            }
        }
    }

    // 3. Explicit append directives ("remember: ...", "add to my instructions: ...", etc.)
    let mut append_prefixes: Vec<&str> = triggers.append_prefixes.iter().map(String::as_str).collect();
    append_prefixes.sort_by(|a, b| b.len().cmp(&a.len()));
    for prefix in append_prefixes {
        if let Some(rest) = strip_prefix_case_insensitive_boundary(text, prefix) {
            let body = clean_rule_text(rest);
            if !body.is_empty() {
                return Some(RuleMutation::Append(body));
            }
        }
    }

    // 4. Direct imperative directives ("always ...", "never ...") preserving the keyword
    if !text.trim_end().ends_with('?') {
        let mut preserve_prefixes: Vec<&str> =
            triggers.preserve_prefixes.iter().map(String::as_str).collect();
        preserve_prefixes.sort_by(|a, b| b.len().cmp(&a.len()));
        for prefix in preserve_prefixes {
            if strip_prefix_case_insensitive_boundary(text, prefix).is_some() {
                let body = clean_rule_text(text);
                let word_count = body.split_whitespace().count();
                if word_count >= triggers.min_preserve_words.max(2) {
                    return Some(RuleMutation::Append(body));
                }
            }
        }
    }

    None
}

// ------------------------------------------------------------------ Control-Socket RPC Helpers

/// `coordinator_instructions_get`: Return current content & parsed bullet rules.
pub fn op_get(data_dir: &Path) -> Result<Value, DaemonError> {
    let path = instructions_path_in(data_dir);
    let content = get_instructions_at(&path)?;
    let snap = snapshot_from(&path, content);
    Ok(json!({
        "ok": true,
        "path": snap.path,
        "content": snap.content,
        "rules": snap.rules,
        "updated_at_ms": snap.updated_at_ms,
    }))
}

/// `coordinator_instructions_set`: Atomically replace full `coordinator-instructions.md` content.
pub fn op_set(data_dir: &Path, req: &Map<String, Value>) -> Result<Value, DaemonError> {
    let content = req
        .get("content")
        .or_else(|| req.get("text"))
        .and_then(|v| v.as_str())
        .ok_or_else(|| {
            DaemonError::BadRequest("coordinator_instructions_set requires content string".to_string())
        })?;
    let path = instructions_path_in(data_dir);
    let snap = set_instructions_at(&path, content)?;
    Ok(json!({
        "ok": true,
        "path": snap.path,
        "content": snap.content,
        "rules": snap.rules,
        "updated_at_ms": snap.updated_at_ms,
    }))
}

/// `coordinator_instructions_patch`: Apply an append, remove, clear, or natural-language utterance.
pub fn op_patch(data_dir: &Path, req: &Map<String, Value>) -> Result<Value, DaemonError> {
    let path = instructions_path_in(data_dir);

    if let Some(utt) = req
        .get("utterance")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let Some(mutation) = parse_standing_rule_intent(utt) else {
            return Ok(json!({
                "ok": true,
                "matched": false,
                "changed": false,
            }));
        };
        let outcome = apply_mutation_at(&path, &mutation)?;
        return Ok(json!({
            "ok": true,
            "matched": true,
            "action": outcome.action,
            "changed": outcome.changed,
            "rule": outcome.rule,
            "removed": outcome.removed,
            "reply": outcome.reply,
            "path": outcome.snapshot.path,
            "content": outcome.snapshot.content,
            "rules": outcome.snapshot.rules,
            "updated_at_ms": outcome.snapshot.updated_at_ms,
        }));
    }

    let action = req
        .get("action")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_ascii_lowercase());

    let outcome = match action.as_deref() {
        Some("append") | Some("add") => {
            let rule = req
                .get("rule")
                .or_else(|| req.get("text"))
                .or_else(|| req.get("append"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            append_rule_at(&path, rule)?
        }
        Some("remove") | Some("delete") | Some("forget") => {
            let query = req
                .get("query")
                .or_else(|| req.get("rule"))
                .or_else(|| req.get("remove"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            remove_rule_matching_at(&path, query)?
        }
        Some("clear") => clear_instructions_at(&path)?,
        None => {
            if let Some(rule) = req.get("append").and_then(|v| v.as_str()) {
                append_rule_at(&path, rule)?
            } else if let Some(query) = req.get("remove").and_then(|v| v.as_str()) {
                remove_rule_matching_at(&path, query)?
            } else if req.get("clear").and_then(|v| v.as_bool()) == Some(true) {
                clear_instructions_at(&path)?
            } else {
                return Err(DaemonError::BadRequest(
                    "coordinator_instructions_patch requires action (append|remove|clear), append, remove, clear, or utterance".to_string(),
                ));
            }
        }
        Some(other) => {
            return Err(DaemonError::BadRequest(format!(
                "unsupported patch action: {other} (expected append, remove, or clear)"
            )));
        }
    };

    Ok(json!({
        "ok": true,
        "matched": true,
        "action": outcome.action,
        "changed": outcome.changed,
        "rule": outcome.rule,
        "removed": outcome.removed,
        "reply": outcome.reply,
        "path": outcome.snapshot.path,
        "content": outcome.snapshot.content,
        "rules": outcome.snapshot.rules,
        "updated_at_ms": outcome.snapshot.updated_at_ms,
    }))
}

// ------------------------------------------------------------------ Helpers

fn atomic_write_text(path: &Path, content: &str) -> Result<(), DaemonError> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| {
                DaemonError::Internal(format!("create instructions dir {}: {e}", parent.display()))
            })?;
        }
    }
    let seq = TMP_WRITE_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(INSTRUCTIONS_FILENAME);
    let tmp_path = path.with_file_name(format!(".{file_name}.tmp.{pid}.{seq}"));

    let write_res = (|| -> std::io::Result<()> {
        let mut f = fs::File::create(&tmp_path)?;
        f.write_all(content.as_bytes())?;
        f.sync_all()?;
        Ok(())
    })();

    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(DaemonError::Internal(format!(
            "write temp instructions {}: {e}",
            tmp_path.display()
        )));
    }

    if let Err(e) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(DaemonError::Internal(format!(
            "atomic rename instructions {} -> {}: {e}",
            tmp_path.display(),
            path.display()
        )));
    }
    Ok(())
}

fn normalize_document(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let mut lines: Vec<&str> = Vec::new();
    let mut prev_blank = false;
    for line in trimmed.lines() {
        let is_blank = line.trim().is_empty();
        if is_blank && prev_blank {
            continue;
        }
        lines.push(line.trim_end());
        prev_blank = is_blank;
    }
    let mut out = lines.join("\n");
    out.push('\n');
    out
}

pub fn extract_rules(content: &str) -> Vec<String> {
    content
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .map(strip_bullet_prefix)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect()
}

fn strip_bullet_prefix(line: &str) -> &str {
    let t = line.trim();
    t.strip_prefix("- ")
        .or_else(|| t.strip_prefix("* "))
        .or_else(|| t.strip_prefix("• "))
        .unwrap_or(t)
}

fn clean_rule_text(raw: &str) -> String {
    let trimmed = raw
        .trim()
        .trim_start_matches(|c: char| matches!(c, ':' | ',' | '-' | '–' | '—') || c.is_whitespace())
        .trim()
        .trim_matches('"')
        .trim_matches('\'')
        .trim()
        .trim_end_matches(|c: char| matches!(c, '.' | '!' | ';'))
        .trim();
    trimmed.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn dedup_key(rule: &str) -> String {
    clean_rule_text(rule).to_ascii_lowercase()
}

fn strip_prefix_case_insensitive_boundary<'a>(text: &'a str, prefix: &str) -> Option<&'a str> {
    let p = prefix.trim();
    if p.is_empty() || text.len() < p.len() || !text.is_char_boundary(p.len()) {
        return None;
    }
    let head = &text[..p.len()];
    if !head.eq_ignore_ascii_case(p) {
        return None;
    }
    let rest = &text[p.len()..];
    let prefix_ends_with_punct = p
        .chars()
        .last()
        .map(|c| !c.is_alphanumeric())
        .unwrap_or(false);
    if prefix_ends_with_punct {
        return Some(rest);
    }
    match rest.chars().next() {
        None => Some(rest),
        Some(c) if c.is_whitespace() || matches!(c, ':' | ',' | '-' | ';' | '.' | '!') => Some(rest),
        _ => None,
    }
}

fn snapshot_from(path: &Path, content: String) -> InstructionsSnapshot {
    let rules = extract_rules(&content);
    InstructionsSnapshot {
        path: path.display().to_string(),
        content,
        rules,
        updated_at_ms: now_epoch_ms(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_instructions_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "xdive-instructions-test-{}-{}-{}",
            tag,
            std::process::id(),
            TMP_WRITE_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::create_dir_all(&dir);
        dir.join(INSTRUCTIONS_FILENAME)
    }

    #[test]
    fn append_dedup_remove_and_clear_are_atomic_and_clean() {
        let path = temp_instructions_path("crud");

        // Initially empty
        assert_eq!(get_instructions_at(&path).unwrap(), "");

        // Append first rule
        let a1 = append_rule_at(&path, "always open apps via Raycast.").unwrap();
        assert!(a1.changed);
        assert_eq!(
            a1.reply,
            "Saved to your instructions: always open apps via Raycast."
        );
        assert_eq!(a1.snapshot.rules, vec!["always open apps via Raycast"]);

        // Dedup ignores case and trailing punctuation
        let a_dup = append_rule_at(&path, "ALWAYS open apps via Raycast!").unwrap();
        assert!(!a_dup.changed);
        assert_eq!(a_dup.snapshot.rules.len(), 1);

        // Append second rule
        let a2 = append_rule_at(&path, "never send Slack messages without asking").unwrap();
        assert!(a2.changed);
        assert_eq!(a2.snapshot.rules.len(), 2);

        // Remove matching rule
        let rem = remove_rule_matching_at(&path, "Raycast").unwrap();
        assert!(rem.changed);
        assert_eq!(rem.removed, vec!["always open apps via Raycast"]);
        assert_eq!(
            rem.snapshot.rules,
            vec!["never send Slack messages without asking"]
        );

        // Remove non-matching query leaves file untouched
        let miss = remove_rule_matching_at(&path, "nonexistent widget").unwrap();
        assert!(!miss.changed);
        assert!(miss.removed.is_empty());

        // Clear empties file cleanly
        let clr = clear_instructions_at(&path).unwrap();
        assert!(clr.changed);
        assert!(clr.snapshot.rules.is_empty());
        assert_eq!(get_instructions_at(&path).unwrap(), "");

        // Verify no leftover temp files in directory
        let leftovers: Vec<_> = fs::read_dir(path.parent().unwrap())
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().contains(".tmp."))
            .collect();
        assert!(leftovers.is_empty(), "leftover tmp files: {leftovers:?}");
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn natural_language_standing_rule_intent_extraction() {
        let triggers = StandingRuleTriggers::default();

        assert_eq!(
            parse_standing_rule_intent_with("Remember: always open apps via Raycast", &triggers),
            Some(RuleMutation::Append("always open apps via Raycast".to_string()))
        );
        assert_eq!(
            parse_standing_rule_intent_with(
                "Hey coordinator, add to my instructions: keep spoken replies under one sentence.",
                &triggers
            ),
            Some(RuleMutation::Append(
                "keep spoken replies under one sentence".to_string()
            ))
        );
        assert_eq!(
            parse_standing_rule_intent_with("Always open apps via Raycast", &triggers),
            Some(RuleMutation::Append("Always open apps via Raycast".to_string()))
        );
        assert_eq!(
            parse_standing_rule_intent_with("Never push directly to main", &triggers),
            Some(RuleMutation::Append("Never push directly to main".to_string()))
        );
        assert_eq!(
            parse_standing_rule_intent_with("Forget the rule about Raycast", &triggers),
            Some(RuleMutation::RemoveMatching("Raycast".to_string()))
        );
        assert_eq!(
            parse_standing_rule_intent_with(
                "Please remove the instruction about Slack messages.",
                &triggers
            ),
            Some(RuleMutation::RemoveMatching("Slack messages".to_string()))
        );
        assert_eq!(
            parse_standing_rule_intent_with("Clear my instructions", &triggers),
            Some(RuleMutation::Clear)
        );

        // Non-directives must not false-trigger
        assert_eq!(
            parse_standing_rule_intent_with("What is on my screen right now?", &triggers),
            None
        );
        assert_eq!(
            parse_standing_rule_intent_with("Always?", &triggers),
            None
        );
        assert_eq!(
            parse_standing_rule_intent_with("Never mind", &triggers),
            None
        );
    }

    #[test]
    fn socket_ops_get_set_patch_round_trip() {
        let path = temp_instructions_path("ops");
        let dir = path.parent().unwrap();

        let set_val = op_set(
            dir,
            json!({ "content": "# Standing Rules\n- Keep answers concise\n" })
                .as_object()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(set_val["ok"], true);
        assert_eq!(set_val["rules"], json!(["Keep answers concise"]));

        let patch_val = op_patch(
            dir,
            json!({ "utterance": "Remember: always open apps via Raycast" })
                .as_object()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(patch_val["matched"], true);
        assert_eq!(patch_val["changed"], true);
        assert_eq!(
            patch_val["reply"],
            "Saved to your instructions: always open apps via Raycast."
        );

        let got = op_get(dir).unwrap();
        assert_eq!(
            got["rules"],
            json!(["Keep answers concise", "always open apps via Raycast"])
        );

        let _ = fs::remove_dir_all(dir);
    }
}
