//! One line of an AI, and what it asks for. An AI may say it as it comes to mind (`click Send`, `type "hello" into Search`,
//! `drag notes.txt to Trash`) and in every spelling the app takes (`hotkey cmd+q`, `click(10, 20)`, `- tap 5 5`). What is
//! judged and what is sent are both made from what was read here, never from the line itself, so nothing gets past the check
//! by being spelled another way. The words are rows of `read-data/act-words.json`.

use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::sync::OnceLock;

const NOT_A_LINE: &str = "that begins with nothing xDive can do. Begin with click, type, press, scroll, drag, open or wait";
const ONE_KEY: &str = "press takes one key, or some held together, like cmd+s. Write one line for each";
const WHICH_WAY: &str = "say which way, like scroll down, or scroll down in \"Messages\"";
const FROM_WHERE: &str = "say from where to where, like drag \"notes.txt\" to \"Trash\"";
const LONGEST_WAIT: f64 = 10_000.0;
/// A small number after a way to scroll counts lines, a bigger one pixels.
const LINES_BELOW: f64 = 50.0;
const A_LINE: f64 = 40.0;

#[derive(Deserialize)]
struct Words {
    does: Vec<String>,
    draws: Vec<String>,
    words: Vec<String>,
    also: BTreeMap<String, String>,
    keys: BTreeMap<String, String>,
    key_names: Vec<String>,
    directions: BTreeMap<String, (f64, f64)>,
    errors: BTreeMap<String, String>,
}

fn words() -> &'static Words {
    static WORDS: OnceLock<Words> = OnceLock::new();
    WORDS.get_or_init(|| serde_json::from_str(include_str!("../../read-data/act-words.json")).expect("act-words.json parses"))
}

/// What an answer of the app means: its own explanation, else ours for that code.
pub(super) fn error(answer: &str) -> &str {
    match answer.split_once(": ") {
        Some((code, why)) if !code.contains(' ') => why,
        _ => words().errors.get(answer).map_or(answer, String::as_str),
    }
}

/// What a line touches.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum On {
    /// `@"Send"`, `Send`, `the Send button`.
    Name(String),
    /// `#7`, a number this AI was given.
    Number(u32),
    /// `#e4:12`, a row of one certain list.
    Row(String, u32),
    /// `@t7`, what a find gave.
    Found(String),
    Place(f64, f64),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct Line {
    pub verb: String,
    /// One thing or place, two for a drag, none for a key.
    pub on: Vec<On>,
    /// What is typed, opened, said or shown.
    pub text: Option<String>,
    pub keys: Vec<String>,
    /// What else was said, as the app takes it: `right`, `x2`, how far to scroll.
    pub more: String,
}

pub(super) fn read(line: &str) -> Result<Line, String> {
    let plain = plain(line).ok_or(NOT_A_LINE)?;
    let (verb, rest) = plain.split_once(' ').unwrap_or((&plain, ""));
    let line = |on: Vec<On>, text: Option<String>, more: &str| Line { verb: verb.to_string(), on, text, more: more.trim().to_string(), ..Line::default() };
    Ok(match verb {
        "type" => {
            let (on, text) = typed(rest);
            line(on.into_iter().collect(), Some(text), "")
        }
        "say" | "open" | "done" | "note" => line(Vec::new(), Some(unquoted(rest)), rest),
        "hold" | "release" => Line { keys: keys(rest), ..line(Vec::new(), None, rest) },
        "press" if is_keys(rest) => {
            let combo = unquoted(rest);
            let held = keys(&combo);
            if held.len() > 1 && !combo.contains('+') && !["cmd", "shift", "option", "control", "fn"].contains(&held[0].as_str()) {
                return Err(ONE_KEY.to_string());
            }
            let combo = if combo.contains('+') { combo } else { combo.split_whitespace().collect::<Vec<_>>().join("+") };
            Line { keys: held, ..line(Vec::new(), None, &combo) }
        }
        "press" | "click" | "double" | "right_click" | "move" | "focus" | "point" => {
            let (on, more) = match at(rest) {
                Some((On::Name(name), more)) if verb != "point" && !are_options(more) => (On::Name(format!("{name}{more}")), ""),
                Some(found) => found,
                None => named(rest).ok_or_else(|| format!("say what, like {verb} \"Send\""))?,
            };
            let label = (verb == "point" && !more.trim().is_empty()).then(|| unquoted(more));
            line(vec![on], label, if verb != "point" && are_options(more) { more } else { "" })
        }
        "drag" => {
            let (from, to) = at(rest).or_else(|| rest.find(" to ").map(|end| (On::Name(rest[..end].trim().to_string()), &rest[end..]))).ok_or(FROM_WHERE)?;
            let to = without_first(to.trim_start_matches([' ', ',']), &["to ", "onto ", "into ", "-> ", "→ "]);
            let to = at(to).map(|(on, _)| on).or_else(|| named(to).map(|(on, _)| on)).ok_or(FROM_WHERE)?;
            line(vec![from, to], None, "")
        }
        "scroll" => {
            let (on, way) = scrolled(rest)?;
            line(on.into_iter().collect(), None, &way)
        }
        "wait" => {
            let end = rest.find(|c: char| !c.is_ascii_digit() && c != '.').unwrap_or(rest.len());
            let unit = if rest[end..].trim_start().starts_with('s') { 1000.0 } else { 1.0 };
            let time = rest[..end].parse::<f64>().map_err(|_| "say how long, like wait 500".to_string())?;
            line(Vec::new(), None, &format!("{:.0}", (time * unit).min(LONGEST_WAIT)))
        }
        _ => line(Vec::new(), None, rest),
    })
}

/// A key that does more than write.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(super) enum Key {
    /// With cmd or control held, or alone.
    Return { with_cmd: bool },
    Space,
}

impl Line {
    /// The key it presses, when that key may do something. A text can end with Return too.
    pub(super) fn return_or_space(&self) -> Option<Key> {
        if self.verb == "type" {
            return self.text.as_ref().filter(|text| text.contains('\n')).map(|_| Key::Return { with_cmd: false });
        }
        let (key, held) = self.keys.split_last().filter(|_| self.verb == "press" && self.on.is_empty())?;
        match (key.as_str(), held) {
            ("return", []) => Some(Key::Return { with_cmd: false }),
            ("return", [held]) if held == "cmd" || held == "control" => Some(Key::Return { with_cmd: true }),
            ("space", []) => Some(Key::Space),
            _ => None,
        }
    }

    /// It shows or says something and touches nothing.
    pub(super) fn is_harmless(&self) -> bool {
        self.verb == "say" || words().draws.contains(&self.verb)
    }

    /// It is really done in Preview too: shown, said, noted or waited for.
    pub(super) fn touches_nothing(&self) -> bool {
        self.is_harmless() || self.is(&["wait", "inspect", "point", "done", "note", "task"])
    }

    /// It only shows something on the screen.
    pub(super) fn is_a_mark(&self) -> bool {
        self.verb == "point" || words().draws.contains(&self.verb)
    }

    pub(super) fn is(&self, verbs: &[&str]) -> bool {
        verbs.contains(&self.verb.as_str())
    }

    /// The app can do it to the thing itself, wherever that stands by then.
    pub(super) fn takes_a_thing(&self) -> bool {
        self.on.len() == 1 && self.more.is_empty() && self.is(&["press", "click", "type", "focus", "point"])
    }

    /// As the app takes it, for the thing with this number in the app's own list.
    pub(super) fn for_thing(&self, n: u32) -> (String, &'static str) {
        let words = self.text.as_deref().map(|text| format!(" {}", quote(text))).unwrap_or_default();
        match self.verb.as_str() {
            "type" => (format!("type #{n}{words}"), "el_type"),
            "focus" => (format!("focus #{n}"), "el_focus"),
            "point" => (format!("point #{n}{words}"), "el_point"),
            _ => (format!("press #{n}"), "el_press"),
        }
    }

    /// As the app takes it, for the places its things stand at.
    pub(super) fn for_places(&self, places: &[(i32, i32)]) -> String {
        let places: String = places.iter().map(|(x, y)| format!(" {x} {y}")).collect();
        let text = self.text.as_deref().map(|text| format!(" {}", quote(text))).unwrap_or_default();
        let verb = match self.verb.as_str() {
            "press" | "focus" if self.keys.is_empty() => "click",
            verb => verb,
        };
        match verb {
            "type" => format!("type{text}"),
            "point" => format!("point{places}{text}"),
            verb => format!("{verb}{places} {}", self.more).trim_end().to_string(),
        }
    }

    /// As the check on risky actions reads it.
    pub(super) fn for_the_check(&self, wire: &str) -> Value {
        let holds = self.is(&["hold", "release"]);
        let key = self.keys.first().filter(|_| holds);
        json!({
            "verb": self.verb,
            "raw": wire,
            "keys": if holds { &[] } else { self.keys.as_slice() },
            "key": key,
            "text": self.text,
            "modifier": key.is_some_and(|key| ["cmd", "control", "option", "shift", "fn"].contains(&key.as_str())),
            "element": null,
            "has_element": false,
        })
    }
}

/// The verb a word stands for: `tap` is `click`.
pub(super) fn verb_of(word: &str) -> Option<String> {
    let word = word.to_ascii_lowercase();
    let verb = words().also.get(&word).cloned().unwrap_or(word);
    (words().does.contains(&verb) || words().draws.contains(&verb)).then_some(verb)
}

/// The line in one spelling. None when it begins with nothing xDive can do.
fn plain(line: &str) -> Option<String> {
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
    let verb = verb_of(said).filter(|_| !rest.starts_with(char::is_alphanumeric))?;
    let in_brackets = rest.strip_prefix('(').and_then(|rest| rest.trim_end_matches([';', ' ']).strip_suffix(')'));
    let rest = in_brackets.unwrap_or(rest).trim();
    let rest = rest.strip_prefix(':').unwrap_or(rest).trim_start();
    if said.starts_with(char::is_uppercase) && words().words.contains(&verb) && !rest.starts_with(['"', '\'']) {
        return None; // "Type your name here" is a sentence
    }
    Some(format!("{verb} {rest}").trim_end().to_string())
}

/// The thing or place at the start of the words, and what stands behind it.
fn at(words: &str) -> Option<(On, &str)> {
    let words = words.trim_start();
    if let Some(name) = words.strip_prefix('@') {
        if name.starts_with(['"', '\'']) {
            let (name, rest) = quoted(name);
            return Some((On::Name(name), rest));
        }
        let (word, rest) = name.split_at(name.find(' ').unwrap_or(name.len()));
        if word.strip_prefix('t').is_some_and(|n| !n.is_empty() && n.chars().all(|c| c.is_ascii_digit())) {
            return Some((On::Found(word.to_string()), rest));
        }
        return named(name);
    }
    if let Some(row) = words.strip_prefix('#') {
        let (row, rest) = row.split_at(row.find(|c: char| !c.is_alphanumeric() && c != '_' && c != ':').unwrap_or(row.len()));
        let on = match row.split_once(':') {
            Some((list, n)) if !list.is_empty() => n.parse().ok().map(|n| On::Row(list.to_string(), n)),
            _ => row.trim_start_matches(':').parse().ok().map(On::Number),
        };
        return on.map(|on| (on, rest));
    }
    if words.starts_with(['"', '\'']) {
        let (name, rest) = quoted(words);
        return Some((On::Name(name), rest));
    }
    let (x, rest) = number(words)?;
    let (y, rest) = number(rest)?;
    Some((On::Place(x, y), rest))
}

/// What the words of a field name: a thing, its number, or a place.
pub(super) fn on(words: &str) -> On {
    match at(words) {
        Some((on, rest)) if rest.trim().is_empty() => on,
        Some((On::Name(name), more)) => On::Name(format!("{name}{more}")),
        _ => On::Name(words.trim().to_string()),
    }
}

/// A name without quotes: all of it, up to a text in quotes.
fn named(words: &str) -> Option<(On, &str)> {
    let (name, rest) = words.split_at(words.find(" \"").unwrap_or(words.len()));
    (!name.trim().is_empty()).then(|| (On::Name(name.trim().to_string()), rest))
}

/// The next number, read as the app reads it.
fn number(words: &str) -> Option<(f64, &str)> {
    let words = words.trim_start_matches([' ', ',', '\t']);
    let (word, rest) = words.split_at(words.find([' ', ',', '\t']).unwrap_or(words.len()));
    word.parse::<f64>().ok().filter(|n| n.is_finite()).map(|n| (n, rest))
}

/// `right`, `x2`: how a click is done, not what it is on.
fn are_options(words: &str) -> bool {
    words.split_whitespace().all(|word| ["left", "right", "middle", "x1", "x2", "x3"].contains(&word))
}

fn without_first<'a>(words: &'a str, small: &[&str]) -> &'a str {
    small.iter().find_map(|word| words.strip_prefix(word)).unwrap_or(words).trim_start()
}

/// `"hello"`, `#7 "hello"`, `"hello" into Search`: what is typed, and into what.
fn typed(rest: &str) -> (Option<On>, String) {
    if rest.starts_with(['@', '#']) {
        if let Some((on, text)) = at(rest).filter(|(_, text)| !text.trim().is_empty()) {
            return (Some(on), unquoted(text.trim_start_matches([' ', ':'])));
        }
    }
    if rest.starts_with(['"', '\'']) {
        let (text, after) = quoted(rest);
        let place = without_first(after.trim_start(), &["into ", "in ", "to "]);
        if !place.is_empty() && place.len() < after.trim_start().len() {
            let on = at(place).filter(|(_, more)| more.trim().is_empty()).map(|(on, _)| on);
            return (Some(on.unwrap_or_else(|| On::Name(place.to_string()))), text);
        }
    }
    (None, unquoted(rest))
}

/// `down`, `down 3 in "Messages"`, `"Messages" down`, `640 400 0 300`: where, and how far.
fn scrolled(rest: &str) -> Result<(Option<On>, String), String> {
    let (mut on, way) = at(rest).map_or((None, rest), |(on, way)| (Some(on), way));
    if let Some((dx, dy)) = number(way).and_then(|(dx, rest)| Some((dx, number(rest)?.0))) {
        return Ok((on, format!("{dx:.0} {dy:.0}")));
    }
    let mut words: Vec<&str> = way.split_whitespace().collect();
    let turn = words.iter().position(|word| self::words().directions.contains_key(&word.to_lowercase())).ok_or(WHICH_WAY)?;
    let (mut dx, mut dy) = self::words().directions[&words.remove(turn).to_lowercase()];
    if let Some(far) = words.get(turn).and_then(|word| word.parse::<f64>().ok()).filter(|far| *far > 0.0) {
        words.remove(turn);
        let far = if far < LINES_BELOW { far * A_LINE } else { far };
        (dx, dy) = (dx.signum() * far * dx.abs().min(1.0), dy.signum() * far * dy.abs().min(1.0));
    }
    let left = words.join(" ");
    let left = without_first(&left, &["in ", "on ", "over ", "inside "]);
    on = on.or_else(|| at(left).or_else(|| named(left)).map(|(on, _)| on));
    Ok((on, format!("{dx:.0} {dy:.0}")))
}

/// `cmd+Enter` is `["cmd", "return"]`.
pub(super) fn keys(combo: &str) -> Vec<String> {
    let keys = combo.split(['+', ' ']).map(|key| key.trim().to_lowercase()).filter(|key| !key.is_empty());
    keys.map(|key| words().keys.get(&key).cloned().unwrap_or(key)).collect()
}

fn is_keys(words: &str) -> bool {
    let keys = keys(&unquoted(words));
    !keys.is_empty() && keys.iter().all(|key| key.chars().count() == 1 || self::words().key_names.contains(key))
}

/// The text in the quotes at the start of the words, and what stands behind it.
fn quoted(words: &str) -> (String, &str) {
    let mut chars = words.char_indices();
    let quote = chars.next().map(|(_, c)| c);
    let mut escaped = false;
    for (i, c) in chars {
        if !escaped && Some(c) == quote {
            return (unquoted(&words[..=i]), &words[i + 1..]);
        }
        escaped = !escaped && c == '\\';
    }
    (unquoted(words.trim_start_matches(['"', '\''])), "")
}

/// What stands between the quotes, or the words themselves.
fn unquoted(text: &str) -> String {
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

fn quote(text: &str) -> String {
    format!("\"{}\"", text.replace('\\', "\\\\").replace('"', "\\\"").replace('\n', "\\n").replace('\t', "\\t"))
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

    /// What the app gets: `on` shown as `<…>`, then the line without its things.
    fn seen(line: &str) -> String {
        match read(line) {
            Ok(line) => {
                let on: Vec<String> = line.on.iter().map(|on| match on {
                    On::Name(name) => format!("<{name}>"),
                    On::Number(n) => format!("<#{n}>"),
                    On::Row(list, n) => format!("<#{list}:{n}>"),
                    On::Found(id) => format!("<@{id}>"),
                    On::Place(x, y) => format!("<{x} {y}>"),
                }).collect();
                format!("{} {}", on.join(" "), line.for_places(&[])).trim().to_string()
            }
            Err(why) => format!("no: {why}"),
        }
    }

    #[test]
    fn a_line_means_what_an_ai_would_write_without_being_told_how() {
        let cases = [
            ("click @\"Send\"", "<Send> click"),
            ("click \"Send\"", "<Send> click"),
            ("click Send", "<Send> click"),
            ("click the Send button", "<the Send button> click"),
            ("click @Send", "<Send> click"),
            ("click \"Reply\" next to Anna", "<Reply next to Anna> click"),
            ("click \"Don't save\"", "<Don't save> click"),
            ("click \"Say \\\"hi\\\"\"", "<Say \"hi\"> click"),
            ("click #7", "<#7> click"),
            ("click #e4:12", "<#e4:12> click"),
            ("press #7", "<#7> click"),
            ("press @t3", "<@t3> click"),
            ("click 5", "<5> click"),
            ("click 640 400", "<640 400> click"),
            ("click 640, 400 right", "<640 400> click right"),
            ("click \"Send\" x2", "<Send> click x2"),
            ("double \"notes.txt\"", "<notes.txt> double"),
            ("right_click notes.txt", "<notes.txt> right_click"),
            ("focus Search", "<Search> click"),
            ("point @\"Save\" \"Click here\"", "<Save> point \"Click here\""),
            ("press cmd+s", "press cmd+s"),
            ("press Enter", "press Enter"),
            ("press \"cmd + shift + t\"", "press cmd + shift + t"),
            ("press cmd s", "press cmd+s"),
            ("press Send", "<Send> click"),
            ("press down down", "no: press takes one key, or some held together, like cmd+s. Write one line for each"),
            ("type \"hello\"", "type \"hello\""),
            ("type hello there", "type \"hello there\""),
            ("type #7 \"hello\"", "<#7> type \"hello\""),
            ("type @\"Search\" \"hello\"", "<Search> type \"hello\""),
            ("type \"hello\" into Search", "<Search> type \"hello\""),
            ("type \"hello\" in @\"Search\"", "<Search> type \"hello\""),
            ("type \"a\" and \"b\"", "type \"a\\\" and \\\"b\""),
            ("type @anna hello", "type \"@anna hello\""),
            ("type \"one\\ntwo\"", "type \"one\\ntwo\""),
            ("drag 1 2 3 4", "<1 2> <3 4> drag"),
            ("drag \"notes.txt\" to \"Trash\"", "<notes.txt> <Trash> drag"),
            ("drag notes.txt to Trash", "<notes.txt> <Trash> drag"),
            ("drag #3 onto #9", "<#3> <#9> drag"),
            ("drag \"notes.txt\"", "no: say from where to where, like drag \"notes.txt\" to \"Trash\""),
            ("scroll 640 400 0 300", "<640 400> scroll 0 300"),
            ("scroll down", "scroll 0 500"),
            ("scroll up 3", "scroll 0 -120"),
            ("scroll down 800 in \"Messages\"", "<Messages> scroll 0 800"),
            ("scroll \"Messages\" up", "<Messages> scroll 0 -500"),
            ("scroll 640 400 left", "<640 400> scroll -500 0"),
            ("scroll", "no: say which way, like scroll down, or scroll down in \"Messages\""),
            ("wait 500", "wait 500"),
            ("wait 2 seconds", "wait 2000"),
            ("wait 1000s", "wait 10000"),
            ("open \"Safari\"", "open \"Safari\""),
            ("click", "no: say what, like click \"Send\""),
            ("circle 400 300 40", "circle 400 300 40"),
            ("erase @m1", "erase @m1"),
        ];
        let wrong: Vec<String> = cases.iter().filter(|(line, right)| seen(line) != *right).map(|(line, right)| format!("{line}: {:?}, not {right:?}", seen(line))).collect();
        assert!(wrong.is_empty(), "\n{}", wrong.join("\n"));
    }

    #[test]
    fn the_app_is_told_which_thing_or_which_place() {
        let line = |line: &str| read(line).unwrap();
        assert_eq!(line("click Send").for_thing(7), ("press #7".to_string(), "el_press"));
        assert_eq!(line("type \"a \\\"b\\\"\" into To").for_thing(7), ("type #7 \"a \\\"b\\\"\"".to_string(), "el_type"));
        assert_eq!(line("point Save \"here\"").for_thing(7), ("point #7 \"here\"".to_string(), "el_point"));
        assert!(!line("click Send right").takes_a_thing() || line("click Send right").on == [On::Name("Send right".into())]);
        assert!(!line("double Send").takes_a_thing() && !line("click \"Send\" right").takes_a_thing());
        assert_eq!(line("press Send").for_places(&[(10, 20)]), "click 10 20");
        assert_eq!(line("drag a to b").for_places(&[(1, 2), (3, 4)]), "drag 1 2 3 4");
        let held = line("hold command").for_the_check("hold command");
        assert_eq!((&held["key"], &held["modifier"], &held["keys"]), (&json!("cmd"), &json!(true), &json!([])));
        assert_eq!(line("press ctrl+Enter").for_the_check("")["keys"], json!(["control", "return"]));
    }

    #[test]
    fn an_error_says_what_to_do_next() {
        assert!(error("stale_target").contains("Look again"));
        assert_eq!(error("draw_paused: the user turned drawing off"), "the user turned drawing off");
        assert_eq!(error("something else"), "something else");
    }
}
