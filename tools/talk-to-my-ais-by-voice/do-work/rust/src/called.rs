//! Who is called in a line that somebody said out loud, and who is only talked about in it.
//! It knows no words of any language. It knows how the names sound that are here right now, how the ears wrote each of them when a voice of xDive
//! said it, and where the recognizer heard a break: "Emma, how far are you?" calls Emma, and "What did Emma say?" doesn't.

use crate::ActorEntry;

/// How much a word has to sound like a name: with a break on both sides or in a row of names, after one or two words ("Hey Kero, …"), and anywhere else.
/// Measured on December 26, 2026 with 324 sentences, twelve voices and 29 names: 280 reached the right one, 38 whoever they were talking with, and 6
/// somebody else. In 345 lines of real speech in which nobody was called, one woke somebody.
const ALONE: f64 = 0.7;
const GREETED: f64 = 0.82;
const ELSEWHERE: f64 = 0.8;
/// It is written right, or the way the ears wrote it before.
const RIGHT: f64 = 0.99;
/// And how much more than the name of anybody else.
const AHEAD: f64 = 0.08;

#[derive(Debug, Default)]
pub struct Called<'a> {
    pub called: Vec<&'a ActorEntry>,
    /// "Emma can you see it?" asks her, or asks somebody else about her. She knows at once whether she is meant. "Emma can see it." is about her.
    pub unclear: Vec<&'a ActorEntry>,
    pub talked_about: Vec<&'a ActorEntry>,
    /// The line, with the names of those who are called the way they are written.
    pub line: String,
}

struct Word<'t> {
    text: &'t str,
    from: usize,
    /// A break comes before it, or after it.
    opens: bool,
    closes: bool,
    /// A question ends with it.
    asks: bool,
}

struct Name<'a> {
    who: &'a ActorEntry,
    /// Agent 2 is not Agent 3, however alike they sound.
    number: String,
    written: Vec<String>,
    heard: Vec<String>,
    sounds: Vec<Vec<u8>>,
}

struct Found<'a> {
    from: usize,
    to: usize,
    who: &'a ActorEntry,
    like: f64,
    ahead: f64,
}

fn letters(text: &str) -> String {
    text.chars().filter(|c| c.is_alphanumeric()).flat_map(char::to_lowercase).collect()
}

fn number(letters: &str) -> String {
    letters.chars().filter(|c| c.is_numeric()).collect()
}

/// Letters that sound the same become the same.
fn sound(letters: &str) -> Vec<u8> {
    let mut w: String = letters.chars().filter(char::is_ascii_lowercase).collect();
    for (a, b) in [
        ("ph", "f"), ("gh", "g"), ("rh", "r"), ("wh", "w"), ("ck", "k"), ("sch", "S"), ("sh", "S"), ("ch", "C"), ("tch", "C"), ("th", "T"), ("qu", "kw"),
        ("x", "ks"), ("ce", "se"), ("ci", "si"), ("c", "k"), ("z", "s"), ("ee", "i"), ("ea", "i"), ("ie", "i"), ("ey", "i"), ("y", "i"), ("oo", "u"),
        ("ou", "u"), ("ow", "o"), ("ai", "e"), ("ay", "e"), ("ah", "a"), ("oh", "o"), ("j", "J"), ("dg", "J"),
    ] {
        if w.contains(a) { w = w.replace(a, b); }
    }
    if ["er", "or", "ar"].iter().any(|end| w.len() > 3 && w.ends_with(end)) { w.replace_range(w.len() - 2.., "a"); }
    let mut sounds = w.into_bytes();
    sounds.dedup();
    if sounds.len() > 3 && sounds.last() == Some(&b'e') { sounds.pop(); }
    sounds
}

fn like(a: &[u8], b: &[u8]) -> f64 {
    let longer = a.len().max(b.len());
    if a.len().min(b.len()) < 3 || a.len().abs_diff(b.len()) > longer / 3 { return 0.0; }
    let near = [b"bp", b"dt", b"gk", b"vf", b"mn", b"SC", b"Ss", b"Tt", b"Tf", b"JC", b"lr"];
    let mut row: Vec<f64> = (0..=b.len()).map(|n| n as f64).collect();
    for (i, x) in a.iter().enumerate() {
        let mut last = std::mem::replace(&mut row[0], (i + 1) as f64);
        for (j, y) in b.iter().enumerate() {
            let cost = if x == y { 0.0 } else if b"aeiou".contains(x) && b"aeiou".contains(y) { 0.5 }
                else if near.iter().any(|pair| pair.contains(x) && pair.contains(y)) { 0.6 } else { 1.0 };
            let next = (row[j + 1].min(row[j]) + 1.0).min(last + cost);
            last = std::mem::replace(&mut row[j + 1], next);
        }
    }
    1.0 - row[b.len()] / longer as f64
}

fn sentences(line: &str) -> Vec<Vec<Word<'_>>> {
    let (mut all, mut words, mut from, mut opens) = (Vec::new(), Vec::<Word>::new(), None, true);
    for (at, c) in line.char_indices().chain([(line.len(), '\n')]) {
        if c.is_alphanumeric() || (from.is_some() && matches!(c, '\'' | '’')) {
            from.get_or_insert(at);
            continue;
        }
        if let Some(from) = from.take() {
            words.push(Word { text: &line[from..at], from, opens: std::mem::take(&mut opens), closes: false, asks: false });
        }
        let ends = matches!(c, '!' | '?' | '…' | '\n' | '。' | '！' | '？' | '؟') || (c == '.' && line[at + 1..].chars().next().is_none_or(char::is_whitespace));
        if ends || matches!(c, ',' | ';' | ':' | '—' | '–' | '、' | '，' | '،') {
            opens = true;
            if let Some(word) = words.last_mut() { (word.closes, word.asks) = (true, matches!(c, '?' | '？' | '؟')); }
        }
        if ends && !words.is_empty() { all.push(std::mem::take(&mut words)); }
    }
    all
}

/// How many words come before this one since the last break.
fn since(words: &[Word], at: usize) -> usize {
    words[..=at].iter().rev().take_while(|word| !word.opens).count()
}

/// What stands there is said to them: at the beginning or after a word or two, and with a break behind it.
pub fn stands_like_a_call(line: &str, from: usize, to: usize) -> bool {
    sentences(line).iter().any(|words| {
        let inside: Vec<usize> = (0..words.len()).filter(|at| (from..to).contains(&words[*at].from)).collect();
        inside.first().is_some_and(|first| since(words, *first) <= 2 && words[inside[inside.len() - 1]].closes)
    })
}

/// The names that stand in a sentence, one for each place.
fn names_in<'a>(words: &[Word], names: &[Name<'a>]) -> Vec<Found<'a>> {
    let mut all = Vec::new();
    let longest = names.iter().map(|name| name.who.name.split(|c: char| !c.is_alphanumeric()).filter(|word| !word.is_empty()).count()).fold(3, usize::max);
    for from in 0..words.len() {
        for to in from + 1..=words.len().min(from + longest) {
            if words[from + 1..to].iter().any(|word| word.opens) { break; }
            let written = letters(&words[from..to].iter().map(|word| word.text).collect::<String>());
            let heard = sound(&written);
            for name in names {
                let like = if name.written.contains(&written) { 1.0 } else if name.heard.contains(&written) { 0.99 } else {
                    // In a short name only one vowel may differ: "fun" is not Finn, and "line" is not Lena.
                    if number(&written) != name.number { continue; }
                    let near = |sound: &Vec<u8>| Some(like(sound, &heard)).filter(|like| sound.len().max(heard.len()) > 4 || (1.0 - like) * sound.len().max(heard.len()) as f64 <= 0.5);
                    // A longer name that sounds exactly the same is as good as written right. In a short one it can be a word: "fine" and Finn.
                    let at_most = if heard.len() > 4 && name.sounds.contains(&heard) { RIGHT } else { 0.98 };
                    name.sounds.iter().filter_map(near).fold(0.0, f64::max).min(at_most) - 0.06 * (to - from - 1) as f64
                };
                if like >= 0.6 { all.push(Found { from, to, who: name.who, like, ahead: 1.0 }); }
            }
        }
    }
    all.sort_by(|a, b| b.like.total_cmp(&a.like).then(a.from.cmp(&b.from)).then(b.to.cmp(&a.to)));
    let mut best: Vec<Found> = Vec::new();
    for one in all.iter().take_while(|one| one.like >= ALONE) {
        if best.iter().any(|other| one.from < other.to && other.from < one.to) { continue; }
        let rival = all.iter().filter(|other| other.who.id != one.who.id && one.from < other.to && other.from < one.to).map(|other| other.like).fold(0.0, f64::max);
        best.push(Found { ahead: one.like - rival, ..*one });
    }
    best.sort_by_key(|one| one.from);
    best
}

pub fn who_is_called<'a>(actors: &[&'a ActorEntry], line: &str) -> Called<'a> {
    let names: Vec<Name> = actors.iter().map(|who| {
        let own = sound(&letters(&who.name));
        let heard: Vec<String> = who.heard_as.iter().map(|word| letters(word)).filter(|word| like(&sound(word), &own) >= 0.5).collect();
        let sounds = std::iter::once(letters(&who.name)).chain(heard.iter().cloned()).map(|word| sound(&word)).collect();
        Name { who, number: number(&letters(&who.name)), written: std::iter::once(&who.name).chain(&who.aliases).map(|word| letters(word)).filter(|word| word.len() > 1).collect(), heard, sounds }
    }).collect();
    let (mut result, mut right) = (Called::default(), Vec::new());
    for words in sentences(line) {
        let (found, asks) = (names_in(&words, &names), words.last().is_some_and(|word| word.asks));
        let mut rest = &found[..];
        // Behind the last name that was only talked about. "Emma asked Tony, but …": in the same breath nobody else is called either.
        let mut told: Option<usize> = None;
        while !rest.is_empty() {
            // "Emma, Tony and Kero": nothing but a break between two, or one short word without a break: "Emma asked Tony" is no row.
            let goes_on = |pair: &[Found]| {
                let breaks = words[pair[0].to..=pair[1].from].iter().any(|word| word.opens);
                match pair[1].from - pair[0].to { 0 => breaks, 1 => !breaks && words[pair[0].to].text.chars().count() < 4, _ => false }
            };
            let ends_at_a_break = |many: usize| words[rest[many - 1].to - 1].closes;
            let row = if since(&words, rest[0].from) > 2 { 1 } else { 1 + rest.windows(2).take_while(|pair| goes_on(pair)).count() };
            let many = (1..=row).rev().find(|many| ends_at_a_break(*many)).unwrap_or(row);
            let (before, closes) = (since(&words, rest[0].from), ends_at_a_break(many));
            let (row, later) = rest.split_at(many);
            rest = later;
            let ends = row[many - 1].to == words.len();
            // "Emma met Tony." looks like "Emma and Tony." When it's the whole sentence, it calls nobody.
            let is_told = ends && row.windows(2).any(|pair| pair[1].from > pair[0].to) && !words[1..=row[0].from].iter().any(|word| word.opens);
            let is_told = is_told || told.is_some_and(|to| !words[to..=row[0].from].iter().any(|word| word.opens));
            // "Come on, Emma." and "Hey Emma." call her. "I saw Emma." is about her.
            let is_called = before <= 2 && closes && !is_told && !(ends && before == 2);
            let least = if !is_called { ELSEWHERE } else if many > 1 || before == 0 { ALONE } else if ends { RIGHT } else { GREETED };
            for one in row.iter().filter(|one| one.like >= least && (one.like >= RIGHT || one.ahead >= AHEAD)) {
                let list = if is_called { &mut result.called } else if before == 0 && asks && !is_told && one.like >= RIGHT { &mut result.unclear } else { &mut result.talked_about };
                if !list.iter().any(|who| who.id == one.who.id) { list.push(one.who); }
                if is_called { right.push((words[one.from].from, words[one.to - 1].from + words[one.to - 1].text.len(), &one.who.name)); } else { told = Some(one.to); }
            }
        }
    }
    let mut at = 0;
    for (from, to, name) in right {
        result.line += &line[at..from];
        result.line += name;
        at = to;
    }
    result.line += &line[at..];
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    fn somebody(name: &str, heard_as: &[&str]) -> ActorEntry {
        serde_json::from_value(serde_json::json!({ "id": name.to_lowercase(), "name": name, "heard_as": heard_as })).unwrap()
    }

    /// Who is called, who may be, and who is only talked about.
    fn hears(line: &str) -> (String, String, String) {
        let here = [somebody("Emma", &[]), somebody("Tony", &[]), somebody("Kero", &["Hiro", "Cairo"]), somebody("Mosel", &["Muscle"]), somebody("Local voice", &[])];
        let result = who_is_called(&here.iter().collect::<Vec<_>>(), line);
        let names = |list: &[&ActorEntry]| list.iter().map(|who| who.name.as_str()).collect::<Vec<_>>().join(" ");
        (names(&result.called), names(&result.unclear), names(&result.talked_about))
    }

    #[test]
    fn whoever_is_called_by_name_is_found_wherever_the_name_stands() {
        for (line, who) in [
            ("Emma, how far are you?", "Emma"), ("Hey Emma, can you look at this?", "Emma"), ("What do you think, Tony?", "Tony"), ("Thanks, Tony.", "Tony"), ("Emma?", "Emma"),
            ("The thing I want is, Emma, can you make it shorter?", "Emma"), ("It keeps jumping around. Tony, can you look at it?", "Tony"), ("Good morning Emma, what's new?", "Emma"),
            ("Cairo, how far are you?", "Kero"), ("Ready? Hey Hiro!", "Kero"), ("Muscle, stop for a second.", "Mosel"), ("Local voice, are you there?", "Local voice"),
            ("Emma and Tony, what's up?", "Emma Tony"), ("Emma, Tony and Kero, is everybody good?", "Emma Tony Kero"), ("Emma, do the logo, and Tony, you do the sound.", "Emma Tony"),
            ("What do you two think, Emma and Tony?", "Emma Tony"), ("Emma, you take the first one. Tony, you take the second.", "Emma Tony"),
        ] {
            assert_eq!(hears(line).0, who, "{line}");
        }
    }

    #[test]
    fn whoever_is_only_talked_about_is_not_called() {
        for line in [
            "What did Emma say about it?", "I think Emma already fixed that.", "We should wait for Emma.", "Send it to Emma when you're done.", "Emma is working on the logo.", "You and Emma should split it.",
            "Emma hired Tony.", "Emma met Tony.", "Did Emma ask Kero?", "Emma asked Tony, but he didn't know.", "Emma told Kero, so he knows.",
            "That's a tune.", "Kiro said so.", "We visited Cairo on Tuesday.", "What time is it?", "The train is here.", "Please check the file.", "Thanks for the help.", "", "?!",
        ] {
            assert_eq!(hears(line).0, "", "{line}");
        }
        assert_eq!(hears("Tony, ask Emma if it's ready."), ("Tony".into(), "".into(), "Emma".into()));
        assert_eq!(hears("What did Emma say, Tony?").0, "Tony");
        assert_eq!(hears("Can you send it to Emma, Tony?").0, "Tony");
        assert_eq!(hears("Emma can you open the window?"), ("".into(), "Emma".into(), "".into()), "she knows whether she is asked");
        for line in ["Come on, Emma.", "Hey Emma.", "Okay so Emma, can you open it?"] {
            assert_eq!(hears(line), ("Emma".into(), "".into(), "".into()), "{line}");
        }
        for line in ["Emma is working on the logo.", "Emma already told me.", "Emma can open the window.", "Ready? Emma is.", "I saw Emma.", "This was Emma!"] {
            assert_eq!(hears(line), ("".into(), "".into(), "Emma".into()), "{line}");
        }
        assert_eq!(hears("Emma, can you open the window and look at it?").0, "Emma", "\"can\" sounds a little like Kero, and is no name in a row");
    }

    #[test]
    fn a_name_that_was_heard_a_little_wrong_is_written_right() {
        let here = [somebody("Prenor", &[]), somebody("Finn", &[])];
        let called = |words: &str| who_is_called(&here.iter().collect::<Vec<_>>(), words).called.len();
        assert_eq!([called("Come on, prenner."), called("That's fine.")], [1, 0]);
        let here = [somebody("Agent2", &["agent two"]), somebody("李", &[]), somebody("The one who paints it", &[])];
        let called = |words: &str| who_is_called(&here.iter().collect::<Vec<_>>(), words).called.iter().map(|who| who.name.clone()).collect::<Vec<_>>().join(" ");
        assert_eq!([called("Agent3, stop."), called("Agent two, stop."), called("李，停。"), called("The one who paints it, stop.")], ["", "Agent2", "李", "The one who paints it"]);
        let here = [somebody("Mosel", &["Muscle"]), somebody("Zoë", &[])];
        let line = |words: &str| who_is_called(&here.iter().collect::<Vec<_>>(), words).line;
        assert_eq!(line("Muscle, stop. Is that a muscle?"), "Mosel, stop. Is that a muscle?");
        assert_eq!(line("Hey zoë, komm mal."), "Hey Zoë, komm mal.");
        assert_eq!(line("Nobody is called here."), "Nobody is called here.");
    }

    #[test]
    fn everybody_is_called_like_a_name() {
        let calls = |line: &str| line.find("everybody").or(line.find("Everybody")).is_some_and(|at| stands_like_a_call(line, at, at + 9));
        for line in ["Everybody, stop.", "Good morning, everybody.", "Hey everybody, look at this.", "It's done. Everybody?"] { assert!(calls(line), "{line}"); }
        for line in ["Everybody knows that.", "Did you tell everybody about it?", "I want everybody to see it, Emma."] { assert!(!calls(line), "{line}"); }
    }
}
