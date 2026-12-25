//! One line of an AI, in the one spelling that is judged and sent. The app takes others too (`hotkey cmd+q`, `click(10, 20)`,
//! `- type "x"`): what the check does not understand must never reach it. The words are rows of `read-data/act-words.json`.

use serde::Deserialize;
use std::collections::BTreeMap;
use std::sync::OnceLock;

pub(super) const NOT_A_LINE: &str = "it begins with nothing xDive can do. Begin with click, type, press, scroll, drag, open or wait";

#[derive(Deserialize)]
struct Words {
    does: Vec<String>,
    draws: Vec<String>,
    words: Vec<String>,
    also: BTreeMap<String, String>,
    keys: BTreeMap<String, String>,
}

fn words() -> &'static Words {
    static WORDS: OnceLock<Words> = OnceLock::new();
    WORDS.get_or_init(|| serde_json::from_str(include_str!("../../read-data/act-words.json")).expect("act-words.json parses"))
}

/// None when it begins with nothing xDive can do.
pub(super) fn plain(line: &str) -> Option<String> {
    let line = line.replace(['“', '”', '„'], "\"").replace(['‘', '’'], "'");
    let mut line = line.trim().trim_end_matches('`').trim_end();
    loop {
        // A bullet, a number or backticks before it.
        let rest = line.trim_start_matches(['-', '*', '•', '>', '`']).trim_start();
        let after = rest.trim_start_matches(|c: char| c.is_ascii_digit());
        let rest = if after.len() < rest.len() { after.strip_prefix(['.', ')']).unwrap_or(rest).trim_start() } else { rest };
        if rest.len() == line.len() {
            break;
        }
        line = rest;
    }
    let (said, rest) = line.split_at(line.find(|c: char| !c.is_ascii_alphabetic() && c != '_').unwrap_or(line.len()));
    let verb = said.to_ascii_lowercase();
    let verb = words().also.get(&verb).unwrap_or(&verb);
    if !words().does.contains(verb) && !words().draws.contains(verb) || rest.starts_with(char::is_alphanumeric) {
        return None;
    }
    let in_brackets = rest.strip_prefix('(').and_then(|rest| rest.trim_end_matches([';', ' ']).strip_suffix(')'));
    let rest = in_brackets.unwrap_or(rest).trim();
    let rest = rest.strip_prefix(':').unwrap_or(rest).trim_start();
    if said.starts_with(char::is_uppercase) && words().words.contains(verb) && !rest.starts_with(['"', '\'']) {
        return None; // "Type your name here" is a sentence
    }
    Some(format!("{verb} {rest}").trim_end().to_string())
}

fn verb(line: &str) -> &str {
    line.split_whitespace().next().unwrap_or("")
}

/// It shows or says something and touches nothing.
pub(super) fn is_harmless(line: &str) -> bool {
    verb(line) == "say" || words().draws.iter().any(|draws| draws == verb(line))
}

/// It is really done in Preview too: shown, said, noted or waited for.
pub(super) fn touches_nothing(line: &str) -> bool {
    is_harmless(line) || ["wait", "inspect", "point", "done", "note", "task"].contains(&verb(line))
}

/// `cmd+Enter` is `["cmd", "return"]`.
pub(super) fn keys(combo: &str) -> Vec<String> {
    let keys = combo.split(['+', ' ']).map(|key| key.trim().to_lowercase()).filter(|key| !key.is_empty());
    keys.map(|key| words().keys.get(&key).cloned().unwrap_or(key)).collect()
}

/// The numbers a line begins with, read as the app reads them.
pub(super) fn numbers(rest: &str) -> Vec<f64> {
    rest.split([' ', ',', '\t']).filter(|word| !word.is_empty()).map_while(|word| word.parse().ok()).collect()
}

/// What stands between the quotes.
pub(super) fn unquoted(text: &str) -> String {
    let text = text.trim();
    let inner = ['"', '\''].iter().find_map(|quote| text.strip_prefix(*quote)?.strip_suffix(*quote));
    let Some(inner) = inner else { return text.to_string() };
    let mut out = String::with_capacity(inner.len());
    let mut chars = inner.chars();
    while let Some(c) = chars.next() {
        if c != '\\' {
            out.push(c);
            continue;
        }
        match chars.next() {
            Some('n') => out.push('\n'),
            Some('t') => out.push('\t'),
            Some(c @ ('"' | '\'' | '\\')) => out.push(c),
            other => out.extend(['\\'].into_iter().chain(other)),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_spelling_the_app_takes_is_brought_into_one() {
        let cases = [
            ("click 640 400", "click 640 400"),
            ("  Tap @\"Send\" ", "click @\"Send\""),
            ("click(640, 400);", "click 640, 400"),
            ("- `rightclick 640 400`", "right_click 640 400"),
            ("2) dblclick 640 400", "double 640 400"),
            ("hotkey cmd+q", "press cmd+q"),
            ("press(cmd+q)", "press cmd+q"),
            ("Write: “hello”", "type \"hello\""),
            ("type (a) b", "type (a) b"),
            ("type\"now\"", "type \"now\""),
            ("type \"use `ls`\"", "type \"use `ls`\""),
            ("rect 1 2 3 4", "box 1 2 3 4"),
            ("clear", "clear"),
        ];
        for (line, right) in cases {
            assert_eq!(plain(line).as_deref(), Some(right), "{line}");
            assert_eq!(plain(right).as_deref(), Some(right), "{right} changed when it was read again");
        }
        for line in ["", "the button", "click2 3", "- ", "42", "// click 1 2", "sudo rm -rf /", "Type your name here"] {
            assert_eq!(plain(line), None, "{line}");
        }
    }

    #[test]
    fn a_line_is_read_as_the_app_reads_it() {
        assert_eq!(keys("Ctrl + Enter"), ["control", "return"]);
        assert_eq!(keys("⌘+q"), ["cmd", "q"]);
        assert_eq!(numbers("640, 400 right"), [640.0, 400.0]);
        assert!(numbers("left 640 400").is_empty());
        assert_eq!([unquoted(r#""say \"hi\"\n""#), unquoted("'a b'"), unquoted("plain \\d")], ["say \"hi\"\n", "a b", "plain \\d"]);
        assert!(is_harmless("say \"hi\"") && is_harmless("circle 1 2 3") && !is_harmless("click 1 2"));
    }
}
