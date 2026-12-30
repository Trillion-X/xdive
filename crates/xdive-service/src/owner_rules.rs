//! The owner's own rules (Settings > Auto-approve & tool rules), checked before each click or key press.
//!
//! Auto adds nothing: xdive's check on risky clicks still runs. Ask always asks. Off never happens.

use std::path::Path;
use std::sync::OnceLock;

use serde_json::{json, Value};

use crate::state::ServiceState;

pub const RULES_FILE: &str = "action-gate-rules.json";

fn data() -> &'static Value {
    static DATA: OnceLock<Value> = OnceLock::new();
    DATA.get_or_init(|| {
        serde_json::from_str(include_str!("../read-data/action-rules.json")).expect("action-rules.json parses")
    })
}

pub(crate) fn starter_rules() -> Vec<Value> {
    data()["starter"]["rules"].as_array().expect("starter rules").clone()
}

/// No file means the starter rules. A file that can't be read asks about everything.
pub fn load_rules(file: &Path) -> Vec<Value> {
    load(file)
}

/// No file means the starter rules. A file that can't be read asks about everything.
fn load(file: &Path) -> Vec<Value> {
    let saved = match std::fs::read_to_string(file) {
        Ok(raw) => serde_json::from_str::<Value>(&raw).ok().and_then(|v| v["rules"].as_array().cloned()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(starter_rules()),
        Err(_) => None,
    };
    saved.unwrap_or_else(|| vec![json!({ "label": "Your saved rules can't be read", "decision": "ask" })])
}

/// Whole words only, so "Pay now" is a purchase and "Payload" is not.
fn says(label: &str, phrase: &str) -> bool {
    let words = |s: &str| {
        let joined: Vec<String> =
            s.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).map(str::to_lowercase).collect();
        format!(" {} ", joined.join(" "))
    };
    words(label).contains(&words(phrase))
}

/// Whether Return sends what stands in a field that is called this.
pub fn return_sends(field: &str, with_cmd: bool) -> bool {
    let is = |row: &str| data()["return_sends"][row].as_array().into_iter().flatten().filter_map(Value::as_str).any(|words| says(field, words));
    !is("never") && if with_cmd { is("alone") || is("with_cmd") } else { is("alone") && !is("with_cmd") }
}

/// A button that sends a message and pays nothing. Return in a chat presses it all the time.
pub fn only_sends(label: &str) -> bool {
    matches_kind(label, "message_send") && !matches_kind(label, "payments")
}

pub(crate) fn matches_kind(label: &str, kind: &str) -> bool {
    data()["kinds"][kind].as_array().into_iter().flatten().filter_map(Value::as_str).any(|word| says(label, word))
}

fn is_all(typed: &str) -> bool {
    let typed = typed.trim();
    typed.is_empty() || typed == "*" || typed.eq_ignore_ascii_case("all")
}

/// What the owner's rules say about one action: `("auto" | "ask" | "off", the rule's name)`, or `None` when no rule is about it.
///
/// An action can be several things at once (sending a message, in Mail). For each one the most
/// specific rule counts, so "all AIs: Off" and "Claude: Auto" lets only Claude through. Then the
/// strictest of those answers wins.
pub fn check(state: &ServiceState, who: &str, apps: &[String], verb: &str, label: &str) -> Option<(String, String)> {
    let rules = load(&state.config().auto_approve_rules_path.with_file_name(RULES_FILE));
    let text = |rule: &Value, key: &str| rule[key].as_str().unwrap_or("").trim().to_lowercase();
    let any = |list: &Value, test: &dyn Fn(&str) -> bool| {
        list.as_array().is_some_and(|l| l.iter().filter_map(Value::as_str).any(test))
    };
    let kinds = &data()["kinds"];
    let who = who.to_lowercase();
    // With no app known, the rules for every app still count.
    let apps: Vec<String> = if apps.is_empty() { vec![String::new()] } else { apps.iter().map(|app| app.to_lowercase()).collect() };

    let mut tools: Vec<&str> = apps.iter().map(String::as_str).collect();
    if any(&data()["press_verbs"], &|v| v == verb) {
        let pressed = kinds.as_object().into_iter().flatten();
        tools.extend(pressed.filter(|(_, words)| any(words, &|w| says(label, w))).map(|(kind, _)| kind.as_str()));
    }

    // Anything that isn't Auto or Off asks.
    let strictness = |rule: &Value| match text(rule, "decision").as_str() {
        "auto" => 0,
        "off" => 2,
        _ => 1,
    };
    tools
        .into_iter()
        .filter_map(|tool| {
            rules
                .iter()
                .filter_map(|rule| {
                    let (scope, wants) = (text(rule, "actor_scope"), text(rule, "tool_id"));
                    let any_tool = is_all(&wants);
                    let fits = any_tool || wants == tool || (kinds.get(&wants).is_none() && tool.contains(&wants));
                    (fits && (is_all(&scope) || who.contains(&scope)))
                        .then(|| ((!is_all(&scope), !any_tool, strictness(rule)), rule))
                })
                .max_by_key(|(rank, _)| *rank)
        })
        .map(|((_, _, strict), rule)| (strict, rule))
        .max_by_key(|(strict, _)| *strict)
        .map(|(strict, rule)| (["auto", "ask", "off"][strict].to_string(), rule["label"].as_str().unwrap_or("").to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;

    fn state_with(rules: Option<&str>) -> (ServiceState, std::path::PathBuf) {
        static N: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
        let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("xdive-owner-rules-{}-{n}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        if let Some(raw) = rules {
            std::fs::write(dir.join(RULES_FILE), raw).unwrap();
        }
        let cfg = ServiceConfig {
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines: false,
            ..ServiceConfig::default()
        };
        (ServiceState::new(cfg), dir)
    }

    fn decision(state: &ServiceState, who: &str, app: &str, verb: &str, label: &str) -> String {
        check(state, who, &[app.to_string()], verb, label).map_or("auto".to_string(), |(d, _)| d)
    }

    #[test]
    fn until_the_owner_saves_rules_only_purchases_ask() {
        let (state, dir) = state_with(None);
        assert_eq!(decision(&state, "claude", "Safari", "press", "Buy now"), "ask");
        assert_eq!(decision(&state, "claude", "Safari", "click", "Place your order"), "ask");
        assert_eq!(decision(&state, "claude", "Mail", "press", "Send"), "auto");
        assert_eq!(decision(&state, "claude", "Xcode", "press", "Payload inspector"), "auto");
        assert_eq!(decision(&state, "claude", "Notes", "type", "buy milk"), "auto");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn rules_go_by_app_and_by_ai_and_the_strictest_wins() {
        let (state, dir) = state_with(Some(
            r#"{"rules":[
                {"id":"a","actor_scope":"*","tool_id":"Terminal","label":"No Terminal","decision":"off"},
                {"id":"b","actor_scope":"Codex","tool_id":"message_send","label":"Codex asks","decision":"ask"},
                {"id":"c","actor_scope":"*","tool_id":"Mail","label":"No Mail","decision":"off"}]}"#,
        ));
        assert_eq!(decision(&state, "claude-code", "Terminal", "type", ""), "off");
        assert_eq!(decision(&state, "codex-cli", "Slack", "press", "Send"), "ask");
        assert_eq!(decision(&state, "claude-code", "Slack", "press", "Send"), "auto");
        assert_eq!(check(&state, "codex-cli", &["Mail".into()], "press", "Send"), Some(("off".into(), "No Mail".into())));
        assert_eq!(check(&state, "claude-code", &["Notes".into(), "Mail".into()], "type", ""), Some(("off".into(), "No Mail".into())));
        assert_eq!(decision(&state, "claude-code", "Safari", "press", "Buy now"), "auto");
        let _ = std::fs::remove_dir_all(dir);

        let (state, dir) = state_with(Some(
            r#"{"rules":[
                {"actor_scope":"all","tool_id":"payments","label":"Nobody buys","decision":"off"},
                {"actor_scope":"Claude","tool_id":"payments","label":"Claude may","decision":"auto"}]}"#,
        ));
        assert_eq!(decision(&state, "claude-code", "Safari", "press", "Buy now"), "auto");
        assert_eq!(decision(&state, "codex-cli", "Safari", "press", "Buy now"), "off");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_broken_rules_file_asks() {
        let (state, dir) = state_with(Some("{not json"));
        assert_eq!(decision(&state, "claude", "Notes", "press", "Done"), "ask");
        let _ = std::fs::remove_dir_all(dir);
    }
}
