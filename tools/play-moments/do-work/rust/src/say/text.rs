//! A sentence in pieces: plain words, and words that can be tapped.

use serde_json::{json, Value};

use crate::fill::capital;

/// What a tap on some words would change.
#[derive(Clone)]
pub(super) struct Tap {
    pub at: String,
    pub kind: String,
    pub value: Value,
    /// `least`, `most`, `choices` or `shows`, where they help.
    pub more: Vec<(&'static str, Value)>,
}

impl Tap {
    pub fn new(at: impl Into<String>, kind: impl Into<String>, value: impl Into<Value>) -> Tap {
        Tap { at: at.into(), kind: kind.into(), value: value.into(), more: Vec::new() }
    }

    pub fn and(mut self, name: &'static str, value: Value) -> Tap {
        self.more.push((name, value));
        self
    }
}

#[derive(Clone, Default)]
pub(super) struct Text(pub Vec<Value>);

impl Text {
    pub fn of(words: &str) -> Text {
        let mut text = Text::default();
        text.plain(words);
        text
    }

    pub fn tapped(words: &str, tap: Tap) -> Text {
        let mut text = Text::default();
        text.tap(words, tap);
        text
    }

    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn plain(&mut self, words: &str) {
        if words.is_empty() {
            return;
        }
        if let Some(last) = self.0.last_mut().filter(|last| last.get("at").is_none()) {
            let joined = format!("{}{words}", last["words"].as_str().unwrap_or_default());
            last["words"] = json!(joined);
            return;
        }
        self.0.push(json!({"words": words}));
    }

    /// The spaces around the words stay plain, so the line under a word is as wide as the word.
    pub fn tap(&mut self, words: &str, tap: Tap) {
        let inner = words.trim();
        if inner.is_empty() {
            return self.plain(words);
        }
        let start = words.find(inner).unwrap_or(0);
        self.plain(&words[..start]);
        let mut part = json!({"words": inner, "at": tap.at, "kind": tap.kind, "value": tap.value});
        for (name, value) in tap.more {
            part[name] = value;
        }
        self.0.push(part);
        self.plain(&words[start + inner.len()..]);
    }

    pub fn push(&mut self, other: Text) {
        for part in other.0 {
            match part.get("at") {
                Some(_) => self.0.push(part),
                None => self.plain(part["words"].as_str().unwrap_or_default()),
            }
        }
    }

    /// Adds another piece behind a comma or a space, if there is anything to add.
    pub fn add(&mut self, between: &str, other: Text) {
        if other.is_empty() {
            return;
        }
        if !self.is_empty() {
            self.plain(between);
        }
        self.push(other);
    }

    /// Nothing comes behind it: the comma that waits for more goes.
    pub fn end_at_the_comma(&mut self) {
        let Some(last) = self.0.last_mut().filter(|last| last.get("at").is_none()) else { return };
        let words = last["words"].as_str().unwrap_or_default().trim_end_matches([',', ' ']).to_string();
        if words.is_empty() {
            self.0.pop();
        } else {
            last["words"] = json!(words);
        }
    }

    pub fn joined(list: Vec<Text>, between: &str, last: &str) -> Text {
        let count = list.len();
        let mut out = Text::default();
        for (at, one) in list.into_iter().enumerate() {
            out.add(if at + 1 == count { last } else { between }, one);
        }
        out
    }

    /// The first letter of a sentence is a capital.
    pub fn capital(mut self) -> Text {
        if let Some(first) = self.0.first_mut() {
            let words = capital(first["words"].as_str().unwrap_or_default());
            first["words"] = json!(words);
        }
        self
    }

    pub fn words(&self) -> String {
        self.0.iter().filter_map(|part| part["words"].as_str()).collect()
    }
}

/// A template with slots. `{it}` is filled by `slot`; when nothing comes, the words after a `|` stand there.
/// With `own`, the template's own words can be tapped too: they are the verb or the event.
pub(super) fn phrase(template: &str, own: Option<&Tap>, slot: &mut dyn FnMut(&str) -> Option<Text>) -> Text {
    asking(template, own, slot, None)
}

/// As `phrase`. With `{words=a phrase}` the words after the `=` can be tapped, to fill in what is missing.
pub(super) fn asking(template: &str, own: Option<&Tap>, slot: &mut dyn FnMut(&str) -> Option<Text>, ask: Option<&dyn Fn(&str) -> Tap>) -> Text {
    let (mut out, mut literal, mut rest) = (Text::default(), String::new(), template);
    let flush = |out: &mut Text, literal: &mut String| {
        match own {
            Some(tap) => out.tap(literal, tap.clone()),
            None => out.plain(literal),
        }
        literal.clear();
    };
    while let Some((before, after)) = rest.split_once('{') {
        let Some((inside, after)) = after.split_once('}') else { break };
        literal.push_str(before);
        rest = after;
        let missing = ask.filter(|_| inside.contains('='));
        let (names, fallback) = inside.split_once(['|', '=']).unwrap_or((inside, ""));
        match names.split(',').find_map(&mut *slot) {
            Some(filled) => {
                flush(&mut out, &mut literal);
                out.push(filled);
            }
            None => match missing {
                Some(tap) => {
                    flush(&mut out, &mut literal);
                    out.tap(fallback, tap(names));
                }
                None => literal.push_str(fallback),
            },
        }
    }
    literal.push_str(rest);
    flush(&mut out, &mut literal);
    out
}
