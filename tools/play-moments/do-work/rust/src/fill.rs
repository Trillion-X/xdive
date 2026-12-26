//! Names in curly brackets become what they stand for, and words from strangers are cleaned.

use serde_json::Value;

/// What a name stands for, if anybody knows.
pub type Look<'a> = &'a dyn Fn(&str) -> Option<Value>;

/// Fills every name in a value, however deep. A field that is only `{amount}` becomes what it stands for, a number too.
/// The word a field stands under is filled as well: `{"cursor.size": {"{one}": 2}}` is about whoever was picked.
pub fn fill(value: &Value, look: Look) -> Value {
    match value {
        Value::String(text) => match only_a_name(text) {
            Some(name) => look(name).map_or(Value::Null, |known| if known.is_array() { Value::String(in_words(&known)) } else { known }),
            None => Value::String(fill_text(text, &|name, _| look(name).map(|known| in_words(&known)))),
        },
        Value::Array(list) => list.iter().map(|one| fill(one, look)).collect(),
        Value::Object(fields) => fields.iter().map(|(name, value)| (fill_text(name, &|name, _| look(name).map(|known| in_words(&known))), fill(value, look))).collect(),
        plain => plain.clone(),
    }
}

/// Fills the names in a text. `look` also hears whether the name starts a sentence. One nobody knows becomes nothing, and
/// leaves no hole behind.
pub fn fill_text(text: &str, look: &dyn Fn(&str, bool) -> Option<String>) -> String {
    let (mut out, mut rest, mut hole) = (String::new(), text, false);
    while let Some((before, after)) = rest.split_once('{') {
        out.push_str(before);
        let Some((name, after)) = after.split_once('}') else {
            out.push('{');
            rest = after;
            continue;
        };
        let so_far = out.trim_end();
        let words = look(name.trim(), so_far.is_empty() || so_far.ends_with(['.', '!', '?'])).unwrap_or_default();
        hole |= words.is_empty();
        out.push_str(&words);
        rest = after;
    }
    out.push_str(rest);
    if hole { without_holes(&out) } else { out }
}

/// The first letter there is as a capital: "‹their names›" starts with its t.
pub fn capital(words: &str) -> String {
    let Some((at, first)) = words.char_indices().find(|(_, c)| c.is_alphanumeric()) else { return words.into() };
    format!("{}{}{}", &words[..at], first.to_uppercase(), &words[at + first.len_utf8()..])
}

fn only_a_name(text: &str) -> Option<&str> {
    let name = text.strip_prefix('{')?.strip_suffix('}')?;
    (!name.contains(['{', '}'])).then(|| name.trim())
}

fn without_holes(text: &str) -> String {
    let mut out = String::new();
    for word in text.split(' ').filter(|word| !word.is_empty()) {
        if !out.is_empty() && !word.starts_with(['.', ',', '!', '?', ':', ';']) {
            out.push(' ');
        }
        out.push_str(word);
    }
    out
}

/// How a value reads: 12, 12.5, Juno, "Juno, Pax and 18 more".
pub fn in_words(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::String(words) => words.clone(),
        Value::Number(number) => {
            let number = number.as_f64().unwrap_or_default();
            if number.fract() == 0.0 { format!("{number:.0}") } else { format!("{number:.2}").trim_end_matches('0').to_string() }
        }
        Value::Array(list) => names_in_words(&list.iter().map(in_words).collect::<Vec<_>>(), "and", "more"),
        other => other.to_string(),
    }
}

/// "Juno, Pax and 18 more", with the two words of the person's own language.
pub fn names_in_words(names: &[String], and: &str, more: &str) -> String {
    let names: Vec<&String> = names.iter().filter(|name| !name.is_empty()).collect();
    match names.as_slice() {
        [] => String::new(),
        [one] => one.to_string(),
        [one, two] => format!("{one} {and} {two}"),
        [one, two, three] => format!("{one}, {two} {and} {three}"),
        [one, two, others @ ..] => format!("{one}, {two} {and} {} {more}", others.len()),
    }
}

/// Words from outside: no links, mail addresses, phone numbers or hidden characters, none of the blocked words, and short.
pub fn clean(text: &str, most: usize, blocked: &[String]) -> String {
    let seen: String = text.chars().map(|c| if c.is_whitespace() { ' ' } else { c }).filter(|c| !is_hidden(*c)).collect();
    let mut kept: Vec<&str> = Vec::new();
    for word in seen.split(' ').filter(|word| !word.is_empty()) {
        if !is_link(word) && !is_blocked(word, blocked) {
            kept.push(word);
        }
    }
    let kept = without_phone_numbers(&kept).join(" ");
    if kept.chars().count() <= most {
        return kept;
    }
    let short: String = kept.chars().take(most.saturating_sub(1)).collect();
    format!("{}…", short.trim_end())
}

/// Characters that turn text around, hide in it or stack on it without end.
fn is_hidden(c: char) -> bool {
    c.is_control() || matches!(c, '\u{200B}'..='\u{200C}' | '\u{200E}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{206F}' | '\u{FEFF}' | '\u{0300}'..='\u{036F}')
}

/// A link or a mail address: something with a dot and then only letters, or an `@` in the middle.
fn is_link(word: &str) -> bool {
    let word = word.trim_matches(|c: char| !c.is_alphanumeric()).to_lowercase();
    if word.contains("://") || word.starts_with("www.") {
        return true;
    }
    let host = word.split(['/', '?', '#']).next().unwrap_or_default();
    if host.split_once('@').is_some_and(|(who, at)| !who.is_empty() && at.contains('.')) {
        return true;
    }
    let host = host.split(':').next().unwrap_or_default();
    host.rsplit_once('.').is_some_and(|(before, end)| {
        end.len() >= 2 && end.chars().all(|c| c.is_ascii_lowercase()) && !before.is_empty() && !before.ends_with('.')
    })
}

fn is_blocked(word: &str, blocked: &[String]) -> bool {
    let plain: String = word.chars().filter(|c| c.is_alphanumeric()).flat_map(char::to_lowercase).collect();
    !plain.is_empty() && blocked.iter().any(|blocked| blocked.to_lowercase() == plain)
}

/// Seven digits or more with nothing but spaces, dots, brackets and dashes between them.
fn without_phone_numbers<'a>(words: &[&'a str]) -> Vec<&'a str> {
    let digits = |word: &str| {
        let only = word.chars().all(|c| c.is_ascii_digit() || matches!(c, '+' | '-' | '.' | '(' | ')' | '/'));
        if only { word.chars().filter(char::is_ascii_digit).count() } else { 0 }
    };
    let (mut kept, mut at) = (Vec::new(), 0);
    while at < words.len() {
        let run = words[at..].iter().take_while(|word| digits(word) > 0).count();
        if words[at..at + run].iter().map(|word| digits(word)).sum::<usize>() < 7 {
            kept.extend(&words[at..at + run.max(1)]);
        }
        at += run.max(1);
    }
    kept
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn look(name: &str) -> Option<Value> {
        let known = json!({"name": "Juno", "amount": 25, "half": 0.5, "names": ["Juno", "Pax", "Sam", "Ada"], "coin": "picture:gold-coin"});
        known.get(name).cloned()
    }

    #[test]
    fn a_field_that_is_only_a_name_keeps_its_kind() {
        let row = json!({"play": "{coin}", "with": {"many": "{amount}", "size": 0.03, "place": ["{half}", 1]}, "text": "{names}", "other": "{nobody}"});
        assert_eq!(fill(&row, &look), json!({"play": "picture:gold-coin", "with": {"many": 25, "size": 0.03, "place": [0.5, 1]}, "text": "Juno, Pax and 2 more", "other": null}));
    }

    #[test]
    fn what_is_said_for_one_goes_to_whoever_the_name_stands_for() {
        assert_eq!(fill(&json!({"set": {"cursor.show": {"all": "none", "{name}": "all"}, "cursor.size": {"{name}": 2}}}), &look),
            json!({"set": {"cursor.show": {"all": "none", "Juno": "all"}, "cursor.size": {"Juno": 2}}}));
    }

    #[test]
    fn a_name_nobody_knows_leaves_no_hole() {
        let read = |text: &str| fill_text(text, &|name, _| look(name).map(|known| in_words(&known)));
        assert_eq!(read("{name} sent {amount} coins."), "Juno sent 25 coins.");
        assert_eq!(read("{who} sent {what} ."), "sent.");
        assert_eq!(read("Two  spaces stay, and so does {"), "Two  spaces stay, and so does {");
        assert_eq!(read("{ name } {amount"), "Juno {amount");
    }

    #[test]
    fn numbers_and_names_read_well() {
        for (value, words) in [(json!(12.0), "12"), (json!(12.5), "12.5"), (json!(0.1 + 0.2), "0.3"), (json!(-3), "-3"), (json!([]), ""), (json!(["A"]), "A"), (json!(["A", "B", "C"]), "A, B and C"), (json!(true), "true")] {
            assert_eq!(in_words(&value), words);
        }
    }

    #[test]
    fn words_from_strangers_are_cleaned() {
        let blocked = ["badword".to_string()];
        for (text, kept) in [
            ("love this", "love this"),
            ("go to https://x.example/a now", "go to now"),
            ("see evil.com/free?x=1 or www.evil", "see or"),
            ("mail me@example.com please", "mail please"),
            ("call +1 (212) 555-0199 ok", "call ok"),
            ("I scored 3 of 10 in 2026", "I scored 3 of 10 in 2026"),
            ("that BadWord! here", "that here"),
            ("wait... what. Ok", "wait... what. Ok"),
            ("a\u{202E}b\u{200B}c\nnew", "abc new"),
            ("Z\u{0301}\u{0301}\u{0301}algo", "Zalgo"),
        ] {
            assert_eq!(clean(text, 160, &blocked), kept, "{text}");
        }
        assert_eq!(clean("one two three", 8, &[]), "one two…");
        assert_eq!(clean("🎉🎉🎉", 2, &[]), "🎉…");
    }
}
