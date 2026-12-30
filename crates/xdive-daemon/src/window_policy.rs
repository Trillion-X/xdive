//! Generic DATA-driven protected apps & windows policy (`~/.xdive/window-policy.json`).
//!
//! Replaces hardcoded app/window blocks with ONE user-configurable list controlling
//! `see` (`allow` | `hide`) and `act` (`allow` | `ask` | `block`) for ANY app, bundle,
//! window title, window ID, or category (such as `password_managers`), scoped by
//! `actor_scope` (`*`, `owner_ai`, `guest`, `share`, or a specific AI/client name).

use crate::state::{DaemonError, DaemonState};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

static POLICY_MUTEX: Mutex<()> = Mutex::new(());
static NEXT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

pub const WINDOW_POLICY_FILE: &str = "window-policy.json";
pub const WINDOW_POLICY_ENV: &str = "XDIVE_WINDOW_POLICY_PATH";

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct WindowMatch {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bundle_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_id: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowPolicyRule {
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(rename = "match", default)]
    pub target: WindowMatch,
    #[serde(default = "default_actor_scope")]
    pub actor_scope: String,
    #[serde(default = "default_see")]
    pub see: String,
    #[serde(default = "default_act")]
    pub act: String,
}

fn default_actor_scope() -> String {
    "*".to_string()
}
fn default_see() -> String {
    "allow".to_string()
}
fn default_act() -> String {
    "allow".to_string()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowPolicyDocument {
    #[serde(default = "default_version")]
    pub version: u32,
    #[serde(default)]
    pub rules: Vec<WindowPolicyRule>,
}

fn default_version() -> u32 {
    1
}

#[derive(Debug, Clone, Default)]
pub struct WindowTarget<'a> {
    pub bundle_id: Option<&'a str>,
    pub app: Option<&'a str>,
    pub window_title: Option<&'a str>,
    pub window_id: Option<u64>,
    pub categories: &'a [&'a str],
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PolicyDecision {
    pub see: String,
    pub act: String,
    pub rule_id: Option<String>,
    pub rule_label: Option<String>,
}

pub fn starter() -> &'static WindowPolicyDocument {
    static STARTER: OnceLock<WindowPolicyDocument> = OnceLock::new();
    STARTER.get_or_init(|| {
        serde_json::from_str(include_str!("../read-data/window-policy.json"))
            .expect("window-policy.json parses")
    })
}

pub fn policy_path_for(state: &DaemonState) -> PathBuf {
    if let Some(custom) = std::env::var_os(WINDOW_POLICY_ENV).filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    state
        .config()
        .auto_approve_rules_path
        .with_file_name(WINDOW_POLICY_FILE)
}

pub fn default_policy_path() -> PathBuf {
    if let Some(custom) = std::env::var_os(WINDOW_POLICY_ENV).filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    home.join(".xdive").join(WINDOW_POLICY_FILE)
}

pub fn load(path: &Path) -> WindowPolicyDocument {
    match std::fs::read_to_string(path) {
        Ok(raw) => serde_json::from_str::<WindowPolicyDocument>(&raw).unwrap_or_else(|_| starter().clone()),
        Err(_) => starter().clone(),
    }
}

pub fn save_atomic(path: &Path, doc: &WindowPolicyDocument) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("create dir: {e}"))?;
    }
    let raw = serde_json::to_string_pretty(doc).map_err(|e| format!("encode policy: {e}"))?;
    let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.tmp.{}.{seq}", std::process::id()));
    std::fs::write(&tmp, format!("{raw}\n")).map_err(|e| format!("write tmp: {e}"))?;
    std::fs::rename(&tmp, path).map_err(|e| format!("rename tmp: {e}"))?;
    Ok(())
}

fn norm(s: &str) -> String {
    s.trim().to_lowercase()
}

fn is_wildcard(s: &str) -> bool {
    let t = s.trim();
    t.is_empty() || t == "*" || t.eq_ignore_ascii_case("all")
}

fn validate_rule(rule: &mut WindowPolicyRule) -> Result<(), String> {
    rule.id = rule.id.trim().to_string();
    if rule.id.is_empty() {
        return Err("rule.id must be non-empty".to_string());
    }
    if rule.label.trim().is_empty() {
        rule.label = rule
            .target
            .app
            .clone()
            .or_else(|| rule.target.bundle_id.clone())
            .or_else(|| rule.target.category.clone())
            .unwrap_or_else(|| rule.id.clone());
    }
    rule.actor_scope = if rule.actor_scope.trim().is_empty() {
        "*".to_string()
    } else {
        rule.actor_scope.trim().to_string()
    };
    rule.see = norm(&rule.see);
    rule.act = norm(&rule.act);
    if !matches!(rule.see.as_str(), "allow" | "hide") {
        return Err(format!("invalid see policy '{}' (expected allow or hide)", rule.see));
    }
    if !matches!(rule.act.as_str(), "allow" | "ask" | "block") {
        return Err(format!(
            "invalid act policy '{}' (expected allow, ask, or block)",
            rule.act
        ));
    }
    Ok(())
}

fn actor_specificity(scope: &str, actor_scope: &str) -> Option<u8> {
    if is_wildcard(scope) {
        return Some(1);
    }
    let s = norm(scope);
    let a = norm(actor_scope);
    if s == a {
        return Some(3);
    }
    if !a.is_empty() && a.contains(&s) {
        return Some(2);
    }
    None
}

fn match_specificity(spec: &WindowMatch, target: &WindowTarget<'_>) -> Option<u8> {
    let has_any = spec.window_id.is_some()
        || spec.window_title.as_deref().is_some_and(|s| !s.trim().is_empty())
        || spec.bundle_id.as_deref().is_some_and(|s| !s.trim().is_empty())
        || spec.app.as_deref().is_some_and(|s| !s.trim().is_empty())
        || spec.category.as_deref().is_some_and(|s| !s.trim().is_empty());
    if !has_any {
        return Some(1);
    }
    if let Some(wid) = spec.window_id {
        if target.window_id != Some(wid) {
            return None;
        }
    }
    if let Some(title) = spec.window_title.as_deref().filter(|s| !s.trim().is_empty()) {
        let needle = norm(title);
        let actual = target.window_title.map(norm).unwrap_or_default();
        if !actual.contains(&needle) {
            return None;
        }
    }
    // If both bundle_id and app are set on a rule, either matching identifies the app
    // (e.g. dev builds or localized app names).
    let has_bundle = spec.bundle_id.as_deref().is_some_and(|s| !s.trim().is_empty());
    let has_app = spec.app.as_deref().is_some_and(|s| !s.trim().is_empty());
    let bundle_ok = spec.bundle_id.as_deref().is_some_and(|b| {
        target
            .bundle_id
            .is_some_and(|tb| norm(tb) == norm(b))
    });
    let app_ok = spec.app.as_deref().is_some_and(|a| {
        target.app.is_some_and(|ta| norm(ta) == norm(a))
    });
    if has_bundle || has_app {
        if !(bundle_ok || app_ok) {
            return None;
        }
    }
    if let Some(cat) = spec.category.as_deref().filter(|s| !s.trim().is_empty()) {
        let needle = norm(cat);
        if !target.categories.iter().any(|c| norm(c) == needle) {
            return None;
        }
    }
    let rank = if spec.window_id.is_some() {
        6
    } else if spec.window_title.as_deref().is_some_and(|s| !s.trim().is_empty()) {
        5
    } else if has_bundle {
        4
    } else if has_app {
        3
    } else {
        2 // category
    };
    Some(rank)
}

/// Evaluates the most specific matching rule for `target` and `actor_scope`.
/// Specific bundle/app/window rules always override broader category rules (such as
/// `password_managers`), and specific actor scopes override `*`.
pub fn evaluate(
    doc: &WindowPolicyDocument,
    target: &WindowTarget<'_>,
    actor_scope: &str,
) -> PolicyDecision {
    let best = doc
        .rules
        .iter()
        .enumerate()
        .filter_map(|(idx, rule)| {
            let m_rank = match_specificity(&rule.target, target)?;
            let a_rank = actor_specificity(&rule.actor_scope, actor_scope)?;
            Some(((m_rank, a_rank, idx), rule))
        })
        .max_by_key(|(rank, _)| *rank)
        .map(|(_, rule)| rule);

    match best {
        Some(rule) => PolicyDecision {
            see: rule.see.clone(),
            act: rule.act.clone(),
            rule_id: Some(rule.id.clone()),
            rule_label: Some(rule.label.clone()),
        },
        None => PolicyDecision {
            see: "allow".to_string(),
            act: "allow".to_string(),
            rule_id: None,
            rule_label: None,
        },
    }
}

pub fn apply_mutation(path: &Path, req: &Map<String, Value>) -> Result<(WindowPolicyDocument, bool), String> {
    let _guard = POLICY_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
    let action = req
        .get("action")
        .or_else(|| req.get("op"))
        .and_then(Value::as_str)
        .map(norm)
        .unwrap_or_else(|| "get".to_string());

    let mut doc = load(path);
    match action.as_str() {
        "get" | "list" => Ok((doc, false)),
        "reset" => {
            doc = starter().clone();
            save_atomic(path, &doc)?;
            Ok((doc, true))
        }
        "upsert" | "add" | "set" => {
            let rule_val = req
                .get("rule")
                .cloned()
                .unwrap_or_else(|| Value::Object(req.clone()));
            let mut rule: WindowPolicyRule =
                serde_json::from_value(rule_val).map_err(|e| format!("invalid rule: {e}"))?;
            validate_rule(&mut rule)?;
            if let Some(slot) = doc.rules.iter_mut().find(|r| r.id == rule.id) {
                *slot = rule;
            } else {
                doc.rules.push(rule);
            }
            save_atomic(path, &doc)?;
            Ok((doc, true))
        }
        "remove" | "delete" => {
            let id = req
                .get("id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| "id is required for remove".to_string())?;
            let before = doc.rules.len();
            doc.rules.retain(|r| r.id != id);
            if doc.rules.len() != before {
                save_atomic(path, &doc)?;
                Ok((doc, true))
            } else {
                Ok((doc, false))
            }
        }
        "replace" => {
            let rules_val = req
                .get("rules")
                .cloned()
                .ok_or_else(|| "rules array is required for replace".to_string())?;
            let mut rules: Vec<WindowPolicyRule> =
                serde_json::from_value(rules_val).map_err(|e| format!("invalid rules: {e}"))?;
            for r in &mut rules {
                validate_rule(r)?;
            }
            doc.rules = rules;
            save_atomic(path, &doc)?;
            Ok((doc, true))
        }
        other => Err(format!(
            "unknown window_policy action '{other}' (expected get, upsert, remove, replace, or reset)"
        )),
    }
}

pub fn op_window_policy(state: &DaemonState, req: &Map<String, Value>) -> Result<Value, DaemonError> {
    let path = policy_path_for(state);
    let (doc, changed) = apply_mutation(&path, req).map_err(DaemonError::BadRequest)?;
    let payload = json!({
        "ok": true,
        "changed": changed,
        "path": path.display().to_string(),
        "version": doc.version,
        "rules": doc.rules,
    });
    if changed {
        let data = json!({
            "version": doc.version,
            "rules": doc.rules,
        });
        let evt = json!({
            "type": "window_policy.updated",
            "data": data,
        });
        let _ = state.broadcast_ws(&evt);
        state.computer_rpc().tell_app("window_policy.updated", data);
    }
    Ok(payload)
}

/// Thin HTTP/CLI read & write for `~/.xdive/action-gate-rules.json` (`owner_rules.rs`).
pub fn op_action_rules(state: &DaemonState, req: &Map<String, Value>) -> Result<Value, DaemonError> {
    let _guard = POLICY_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
    let path = state
        .config()
        .auto_approve_rules_path
        .with_file_name(crate::owner_rules::RULES_FILE);
    let action = req
        .get("action")
        .or_else(|| req.get("op"))
        .and_then(Value::as_str)
        .map(norm)
        .unwrap_or_else(|| "get".to_string());
    if action == "get" || action == "list" {
        let rules = crate::owner_rules::load_rules(&path);
        return Ok(json!({ "ok": true, "path": path.display().to_string(), "rules": rules }));
    }
    let rules = req
        .get("rules")
        .and_then(Value::as_array)
        .cloned()
        .ok_or_else(|| DaemonError::BadRequest("rules array is required".to_string()))?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| DaemonError::Internal(e.to_string()))?;
    }
    let raw = serde_json::to_string_pretty(&json!({ "rules": rules }))
        .map_err(|e| DaemonError::Internal(e.to_string()))?;
    let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.tmp.{}.{seq}", std::process::id()));
    std::fs::write(&tmp, format!("{raw}\n")).map_err(|e| DaemonError::Internal(e.to_string()))?;
    std::fs::rename(&tmp, &path).map_err(|e| DaemonError::Internal(e.to_string()))?;
    Ok(json!({ "ok": true, "changed": true, "path": path.display().to_string(), "rules": rules }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_path(tag: &str) -> PathBuf {
        static N: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
        let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        std::env::temp_dir().join(format!("xdive-winpol-{tag}-{}-{n}.json", std::process::id()))
    }

    #[test]
    fn starter_policy_allows_owner_ai_in_xdive_and_blocks_guest_and_password_managers() {
        let doc = starter();
        let xdive = WindowTarget {
            bundle_id: Some("ai.xdive.app"),
            app: Some("xDive"),
            ..Default::default()
        };
        let owner = evaluate(doc, &xdive, "owner_ai");
        assert_eq!((owner.see.as_str(), owner.act.as_str()), ("allow", "allow"));
        let guest = evaluate(doc, &xdive, "guest");
        assert_eq!((guest.see.as_str(), guest.act.as_str()), ("hide", "block"));

        let onepass = WindowTarget {
            bundle_id: Some("com.1password.1password"),
            app: Some("1Password"),
            categories: &["password_managers"],
            ..Default::default()
        };
        let pm = evaluate(doc, &onepass, "owner_ai");
        assert_eq!((pm.see.as_str(), pm.act.as_str()), ("hide", "block"));

        let notes = WindowTarget {
            bundle_id: Some("com.apple.Notes"),
            app: Some("Notes"),
            ..Default::default()
        };
        let plain = evaluate(doc, &notes, "owner_ai");
        assert_eq!((plain.see.as_str(), plain.act.as_str()), ("allow", "allow"));
    }

    #[test]
    fn explicit_bundle_rule_overrides_category_and_persists_through_upsert_remove_reset() {
        let path = temp_path("crud");
        let _ = std::fs::remove_file(&path);

        // User explicitly allows 1Password to be seen, overriding the category rule.
        let req = json!({
            "action": "upsert",
            "rule": {
                "id": "allow-1password",
                "label": "1Password",
                "match": { "bundle_id": "com.1password.1password", "app": "1Password" },
                "actor_scope": "owner_ai",
                "see": "allow",
                "act": "ask"
            }
        });
        let (doc, changed) = apply_mutation(&path, req.as_object().unwrap()).unwrap();
        assert!(changed);
        let onepass = WindowTarget {
            bundle_id: Some("com.1password.1password"),
            app: Some("1Password"),
            categories: &["password_managers"],
            ..Default::default()
        };
        let d = evaluate(&doc, &onepass, "owner_ai");
        assert_eq!((d.see.as_str(), d.act.as_str()), ("allow", "ask"));

        // User can also protect any arbitrary app (e.g. Messages) or hide xDive again.
        let hide_xdive = json!({
            "action": "upsert",
            "rule": {
                "id": "owner-ai-xdive",
                "label": "xDive",
                "match": { "bundle_id": "ai.xdive.app", "app": "xDive" },
                "actor_scope": "owner_ai",
                "see": "hide",
                "act": "block"
            }
        });
        let (doc2, _) = apply_mutation(&path, hide_xdive.as_object().unwrap()).unwrap();
        let xdive = WindowTarget {
            bundle_id: Some("ai.xdive.app"),
            app: Some("xDive"),
            ..Default::default()
        };
        let dx = evaluate(&doc2, &xdive, "owner_ai");
        assert_eq!((dx.see.as_str(), dx.act.as_str()), ("hide", "block"));

        // Remove & reset round-trip cleanly.
        let (doc3, removed) = apply_mutation(
            &path,
            json!({ "action": "remove", "id": "allow-1password" }).as_object().unwrap(),
        )
        .unwrap();
        assert!(removed);
        assert_eq!(evaluate(&doc3, &onepass, "owner_ai").see, "hide");

        let (doc4, reset) =
            apply_mutation(&path, json!({ "action": "reset" }).as_object().unwrap()).unwrap();
        assert!(reset);
        assert_eq!(evaluate(&doc4, &xdive, "owner_ai").act, "allow");

        let _ = std::fs::remove_file(&path);
    }
}
