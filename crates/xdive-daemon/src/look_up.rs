//! Finds the thing on the screen that someone means by its words, and says things on the screen in words.
//!
//! A thing's own name comes first, the words around it only help to choose. The first way of matching that finds anything
//! decides: the name as it is written; the same letters; the name without "the" and "button"; the words inside a name; the
//! words in any order; "Reply near Anna"; a slip of the pen. Equally good things stay several, and nothing is nothing,
//! with the closest names. It never guesses. What things are called is in the lookup's policy (`kinds`), not here.

use crate::element_store::{AxElementRecord, AxSnapshotTable};
use crate::target_resolver::{Kind, TargetResolverPolicy};
use std::cmp::Reverse;

/// What xDive is called where AIs read the names of programs.
pub const XDIVE: &str = "xDive";
/// Longest part of a name an answer repeats.
const NAME_SHOWN: usize = 60;
/// How many things one answer lists.
const LISTED: usize = 8;
const CLOSEST: usize = 5;
/// Only a phrase counts inside a text longer than this many words: in a long text any few words turn up somewhere.
const LONG_TEXT: usize = 12;
/// Things this much farther from `near` than the nearest one, in pixels, count as equally near.
const AS_NEAR: f64 = 8.0;

/// What the words found.
#[derive(Debug, Clone)]
pub enum Found<'a> {
    One(Hit<'a>),
    /// All equally good, in reading order.
    Several(Vec<&'a AxElementRecord>),
    /// The closest names, best first.
    Nothing(Vec<&'a AxElementRecord>),
}

impl<'a> Found<'a> {
    /// The things a question names. None of them when one thing was found.
    pub fn choices(&self) -> &[&'a AxElementRecord] {
        match self {
            Found::One(_) => &[],
            Found::Several(things) | Found::Nothing(things) => things,
        }
    }

    /// The same question about these things, in the same order.
    pub fn about<'b>(&self, things: Vec<&'b AxElementRecord>) -> Found<'b> {
        if matches!(self, Found::Nothing(_)) { Found::Nothing(things) } else { Found::Several(things) }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Hit<'a> {
    pub thing: &'a AxElementRecord,
    /// False when the words fit only with a slip of the pen.
    pub sure: bool,
    /// The words are only some of what its text says, like two words in a paragraph.
    pub part: bool,
}

/// What the thing is wanted for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum For {
    /// To press it or type in it: never a window, and a word on a button means the button.
    Action,
    /// To go there: something is let go on it, or, with `areas_first`, one looks at it or scrolls in it. A list or a window counts too.
    Place { areas_first: bool },
    /// To mark it. `words_first`: a text with that name goes before a button with it.
    Mark { words_first: bool },
}

pub fn look_up<'a>(words: &str, near: Option<&str>, want: For, table: &'a AxSnapshotTable, policy: &'a TargetResolverPolicy) -> Found<'a> {
    let screen = Screen::new(want, table, policy);
    let near = near.and_then(|words| screen.near(words));
    let found = screen.find(words, near.as_ref(), near.is_none());
    match (want, found) {
        (For::Action, Found::One(hit)) => Found::One(Hit { thing: screen.control_around(hit.thing), ..hit }),
        (_, found) => found,
    }
}

/// They look the same: kind, name, place in the app.
fn is_twin(one: &AxElementRecord, other: &AxElementRecord) -> bool {
    one.stable_key == other.stable_key && one.inside == other.inside && one.app == other.app
}

/// Nothing else in the list looks like it.
pub fn is_alone(el: &AxElementRecord, table: &AxSnapshotTable) -> bool {
    table.elements.iter().filter(|other| is_twin(other, el)).nth(1).is_none()
}

/// The thing `then` was, on the screen as it is now: the same kind and name in the same place of the app. None when it is gone,
/// or when it moved and cannot be told from its twins, those there are now and those `known` from before.
pub fn same_thing<'a>(then: &AxElementRecord, known: &[AxElementRecord], table: &'a AxSnapshotTable) -> Option<&'a AxElementRecord> {
    let mut twins: Vec<_> = table.elements.iter().filter(|now| is_twin(now, then)).collect();
    if twins.len() > 1 && twins.iter().any(|now| now.value == then.value) {
        twins.retain(|now| now.value == then.value);
    }
    if twins.len() > 1 || known.iter().filter(|el| is_twin(el, then)).nth(1).is_some() {
        twins.retain(|now| gap(now, then) == 0.0 && (now.x - then.x).abs() <= then.w / 2 && (now.y - then.y).abs() <= then.h / 2);
    }
    // A browser lists a choice of a page's drop-down twice in one place. A press there is the same for both.
    let place = |el: &AxElementRecord| (el.x, el.y, el.w, el.h);
    if twins.iter().all(|now| place(now) == place(twins[0])) { twins.first().copied() } else { None }
}

/// What a click at a place lands on: the smallest thing there, and a button before the text or picture on it. That it is
/// somewhere in a window says nothing.
pub fn thing_at<'a>(place: (f64, f64), table: &'a AxSnapshotTable, policy: &TargetResolverPolicy) -> Option<&'a AxElementRecord> {
    things_at(place, table, policy).first().copied()
}

/// Everything that lies at a place, in that order.
pub fn things_at<'a>((x, y): (f64, f64), table: &'a AxSnapshotTable, policy: &TargetResolverPolicy) -> Vec<&'a AxElementRecord> {
    let within = |at: f64, from: i32, size: i32| at >= f64::from(from) && at < f64::from(from + size);
    let is = |el: &AxElementRecord, test: fn(&Kind) -> bool| kind_of(el, policy).is_some_and(test);
    let mut here: Vec<_> = table.elements.iter().filter(|el| within(x, el.x, el.w) && within(y, el.y, el.h) && !is(el, |kind| kind.area)).collect();
    here.sort_by_key(|el| (is(el, |kind| kind.plain), i64::from(el.w) * i64::from(el.h)));
    here
}

/// It does something, and nobody can tell what: a button, a link or a switch without a name of its own.
pub fn is_nameless(el: &AxElementRecord, policy: &TargetResolverPolicy) -> bool {
    let names = [&el.title, &el.label, &el.placeholder, &el.help, &el.ax_id];
    !kind_of(el, policy).is_some_and(|kind| kind.plain || kind.writes || kind.holds || kind.area)
        && names.into_iter().flatten().all(|name| name.trim().is_empty())
}

/// A key presses it: a button, a link, a switch.
pub fn takes_a_press(el: &AxElementRecord, policy: &TargetResolverPolicy) -> bool {
    kind_of(el, policy).is_some_and(|kind| !(kind.plain || kind.writes || kind.holds || kind.area))
}

/// One writes in it.
pub fn is_written_in(el: &AxElementRecord, policy: &TargetResolverPolicy) -> bool {
    kind_of(el, policy).is_some_and(|kind| kind.writes)
}

/// It is that kind of thing: `button`, `search field`, `AXCheckBox`.
pub fn is_a(el: &AxElementRecord, word: &str, policy: &TargetResolverPolicy) -> bool {
    let word = word.trim().to_lowercase();
    let role = el.role.to_lowercase();
    kind_of(el, policy).is_some_and(|kind| kind.word.to_lowercase() == word || kind.also.contains(&word))
        || role.trim_start_matches("ax").contains(word.trim_start_matches("ax"))
}

/// The words are somewhere in what it is called or holds.
pub fn says(el: &AxElementRecord, words: &str) -> bool {
    let words = Said::new(words).letters;
    [&el.title, &el.label, &el.placeholder, &el.value, &el.help].into_iter().flatten().any(|text| Said::new(text).letters.contains(&words))
}

// ------------------------------------------------------------------ Text as it is compared

/// Small letters, cut into words. Dots, quotes, dashes, arrows and pictures say nothing here; + and € do.
#[derive(Debug, Clone, Default)]
struct Said {
    written: String,
    letters: String,
    words: Vec<String>,
}

impl Said {
    fn new(text: &str) -> Self {
        let written = text.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
        let mut words: Vec<String> = Vec::new();
        let mut grows = false;
        for c in written.chars().filter(|c| !matches!(c, '\'' | '’')) {
            let alone = is_a_word_alone(c);
            if c.is_alphanumeric() && !alone && grows {
                words.last_mut().expect("a word that grows").push(c);
            } else if c.is_alphanumeric() || alone {
                words.push(c.to_string());
            }
            grows = c.is_alphanumeric() && !alone;
        }
        Self { written, letters: words.concat(), words }
    }

    fn of(words: &[String]) -> Self {
        Self::new(&words.join(" "))
    }

    /// The same letters, however they are spaced and dotted: "Wi-Fi…" is "wifi".
    fn same_letters(&self, other: &Said) -> bool {
        !self.letters.is_empty() && self.letters == other.letters
    }

    /// `phrase` stands in this text, in one piece, from the start of a word to the end of one.
    fn holds(&self, phrase: &Said) -> bool {
        let mut edges = vec![0];
        for word in &self.words {
            edges.push(edges[edges.len() - 1] + word.len());
        }
        !phrase.letters.is_empty()
            && edges.iter().any(|&at| self.letters[at..].starts_with(&phrase.letters) && edges.binary_search(&(at + phrase.letters.len())).is_ok())
    }

    fn has(&self, word: &str) -> bool {
        self.words.iter().any(|w| w == word)
    }
}

/// Signs that mean something by themselves, and the letters of writing that puts no spaces between words.
fn is_a_word_alone(c: char) -> bool {
    matches!(c, '+' | '#' | '$' | '%' | '@' | '=' | '€' | '£' | '¥' | '₹' | '₩' | '₽' | '°')
        || matches!(c, '\u{0E00}'..='\u{0EFF}' | '\u{1000}'..='\u{109F}' | '\u{1780}'..='\u{17FF}' | '\u{3040}'..='\u{30FF}'
            | '\u{3400}'..='\u{4DBF}' | '\u{4E00}'..='\u{9FFF}' | '\u{F900}'..='\u{FAFF}' | '\u{20000}'..='\u{3FFFF}')
            && c.is_alphanumeric()
}

/// A long word with one letter missing, added, wrong or swapped, or a short one with two swapped. Never the first letter
/// alone, and never an ending: "Deleted" is not "Delete" with a slip.
fn is_slip(asked: &str, word: &str) -> bool {
    if !asked.chars().chain(word.chars()).all(char::is_alphabetic) || asked.starts_with(word) || word.starts_with(asked) {
        return false;
    }
    let sorted = |s: &str| {
        let mut letters: Vec<char> = s.chars().collect();
        letters.sort_unstable();
        letters
    };
    let slips = strsim::damerau_levenshtein(asked, word);
    let swapped = slips == 1 && sorted(asked) == sorted(word);
    let same_start = asked.chars().next() == word.chars().next();
    match asked.chars().count().max(word.chars().count()) {
        0..=3 => false,
        4..=5 => swapped,
        6..=9 => slips == 1 && (same_start || swapped),
        _ => slips <= 2 && same_start,
    }
}

// ------------------------------------------------------------------ The screen

struct Name {
    said: Said,
    /// It is what the thing says or what was written in it, not a title: a few words of it can be marked by themselves.
    text: bool,
}

struct Thing<'a> {
    el: &'a AxElementRecord,
    kind: Option<&'a Kind>,
    /// What it is called, best first.
    names: Vec<Name>,
    /// Its tooltip and its id, when it has a better name too.
    hints: Vec<Said>,
    /// The words of where it is.
    around: Vec<String>,
}

impl<'a> Thing<'a> {
    fn new(el: &'a AxElementRecord, policy: &'a TargetResolverPolicy) -> Self {
        let kind = kind_of(el, policy);
        let value = if kind.is_some_and(|k| k.states.is_some()) || el.is_secure(&policy.redact_secure_roles) { None } else { el.value.as_deref() };
        let text = |words: &Option<String>| words.as_deref().map(Said::new).filter(|said| !said.written.is_empty());
        let mut names: Vec<Name> = [text(&el.title), text(&el.label)].into_iter().flatten().map(|said| Name { said, text: false }).collect();
        names.extend(value.map(|value| Name { said: Said::new(value), text: kind.is_some_and(|k| k.plain || k.writes) }));
        names.extend(text(&el.placeholder).map(|said| Name { said, text: false }));
        let mut hints: Vec<Said> = text(&el.help).into_iter().chain(el.ax_id.as_deref().map(|id| Said::new(&words_of_an_id(id)))).collect();
        if names.is_empty() {
            names = std::mem::take(&mut hints).into_iter().map(|said| Name { said, text: false }).collect();
        }
        let around = [&el.inside, &el.ancestor, &el.dialog, &el.layer, &el.app].into_iter().filter_map(text).flat_map(|said| said.words).collect();
        Self { el, kind, names, hints, around }
    }

    fn is(&self, test: impl Fn(&Kind) -> bool) -> bool {
        self.kind.is_some_and(test)
    }

    /// Everything it can be called when the whole name is said.
    fn every_name(&self) -> impl Iterator<Item = &Said> {
        self.names.iter().map(|name| &name.said).chain(&self.hints)
    }

    /// The words are in what was written in it, and not in its title.
    fn only_written(&self, core: &Said) -> bool {
        self.is(|k| k.writes) && !self.names.iter().any(|name| !name.text && name.said.holds(core)) && self.names.iter().any(|name| name.text && name.said.holds(core))
    }

    /// Controls first, then rows, then texts and pictures, then windows and their parts.
    fn rank(&self, want: For, core: &Said) -> u8 {
        let text = self.is(|k| k.plain) || self.only_written(core);
        let rank = if self.is(|k| k.area) { 4 } else if text { 3 } else if self.is(|k| k.holds) { 2 } else { 1 };
        match (want, rank) {
            (For::Mark { words_first: true }, 3) | (For::Place { areas_first: true }, 4) => 0,
            _ => rank,
        }
    }

    fn has(&self, word: &str) -> bool {
        self.names.iter().any(|name| name.said.words.len() <= LONG_TEXT && name.said.has(word))
    }
}

pub(crate) fn kind_of<'a>(el: &AxElementRecord, policy: &'a TargetResolverPolicy) -> Option<&'a Kind> {
    policy.kinds.iter().find(|kind| kind.role.eq_ignore_ascii_case(&el.role))
}

/// "saveButton_2" as words.
fn words_of_an_id(id: &str) -> String {
    let mut out = String::with_capacity(id.len() + 8);
    let mut small = false;
    for c in id.chars() {
        if small && c.is_uppercase() {
            out.push(' ');
        }
        small = c.is_lowercase();
        out.push(if c == '_' { ' ' } else { c });
    }
    out
}

/// How far apart two things are, in pixels. 0 when they touch.
fn gap(a: &AxElementRecord, b: &AxElementRecord) -> f64 {
    let apart = |a: i32, a_size: i32, b: i32, b_size: i32| f64::from((a - (b + b_size)).max(b - (a + a_size)).max(0));
    apart(a.x, a.w, b.x, b.w).hypot(apart(a.y, a.h, b.y, b.h))
}

fn lies_in(inner: &AxElementRecord, outer: &AxElementRecord) -> bool {
    inner.x >= outer.x - 2 && inner.y >= outer.y - 2 && inner.x + inner.w <= outer.x + outer.w + 2 && inner.y + inner.h <= outer.y + outer.h + 2
}

/// One way to read the words: "the second Open link" is the second link named Open. `roles`: the kind that was said.
struct Reading<'a> {
    core: Said,
    roles: Vec<&'a str>,
    nth: Option<i32>,
    /// Nothing but a kind was said: "the search field".
    only_a_kind: bool,
}

/// A place given in words: an area some things are in, and the things that are called so.
struct Near<'a> {
    words: Vec<String>,
    things: Vec<&'a AxElementRecord>,
}

struct Screen<'a> {
    want: For,
    policy: &'a TargetResolverPolicy,
    things: Vec<Thing<'a>>,
}

impl<'a> Screen<'a> {
    fn new(want: For, table: &'a AxSnapshotTable, policy: &'a TargetResolverPolicy) -> Self {
        let things = table.elements.iter().filter(|el| el.w > 0 && el.h > 0).map(|el| Thing::new(el, policy));
        Self { want, policy, things: things.filter(|thing| want != For::Action || !thing.is(|k| k.area)).collect() }
    }

    /// `places`: "Reply near Anna" may be read as a name and a place.
    fn find(&self, words: &str, near: Option<&Near<'a>>, places: bool) -> Found<'a> {
        let asked = Said::new(words);
        let plain = Reading { core: asked.clone(), roles: Vec::new(), nth: None, only_a_kind: false };
        let as_written = |name: &Said| !name.written.is_empty() && name.written == asked.written;
        let same_letters = |name: &Said| name.same_letters(&asked);
        for same in [&as_written as &dyn Fn(&Said) -> bool, &same_letters] {
            let hits = self.that(|thing| thing.every_name().any(same));
            if let Some(found) = self.choose(hits, &plain, near, true) {
                return found;
            }
        }
        if asked.words.is_empty() {
            return Found::Nothing(Vec::new());
        }

        if let Some(found) = self.counted(&asked, near) {
            return found;
        }
        let readings = self.readings(&asked.words);
        let named = |reading: &Reading<'a>| {
            let hits = self.that(|thing| thing.every_name().any(|name| name.same_letters(&reading.core)));
            self.choose(hits, reading, near, true)
        };
        // The kind of thing is a wish when the name is right, and a must when only a part of the name is.
        let is_wanted = |thing: &Thing, reading: &Reading| reading.roles.is_empty() || reading.roles.iter().any(|role| role.eq_ignore_ascii_case(&thing.el.role));
        // What somebody wrote in a field does not name the field, so it cannot be pressed by it.
        let inside = |reading: &Reading<'a>| {
            let hits = self.that(|thing| {
                is_wanted(thing, reading)
                    && thing.names.iter().any(|name| name.said.holds(&reading.core))
                    && !(self.want == For::Action && thing.only_written(&reading.core))
            });
            self.choose(hits, reading, near, true)
        };
        let scattered = |reading: &Reading<'a>| {
            let mut need = self.words_that_count(&reading.core.words);
            need.sort_unstable();
            need.dedup();
            if need.len() < 2 {
                return None;
            }
            let own = |thing: &Thing| need.iter().filter(|word| thing.has(word)).count();
            let hits = self.that(|thing| is_wanted(thing, reading) && own(thing) > 0 && need.iter().all(|word| thing.has(word) || thing.around.contains(word)));
            let most = hits.iter().map(|thing| own(thing)).max()?;
            self.choose(hits.into_iter().filter(|thing| own(thing) == most).collect(), reading, near, true)
        };
        // "The sidebar" may be a list of that kind or a button with that word on it, so both are asked about. Of many
        // of a kind nobody means one without saying more.
        let of_a_kind = |reading: &Reading<'a>| {
            let kinds = self.that(|thing| reading.only_a_kind && is_wanted(thing, reading));
            let mut hits = self.that(|thing| reading.only_a_kind && !is_wanted(thing, reading) && !thing.is(|k| k.plain) && thing.names.iter().any(|name| !name.text && name.said.holds(&reading.core)));
            if hits.is_empty() || kinds.is_empty() {
                return self.choose(kinds, reading, near, true);
            }
            if kinds.len() <= 3 {
                hits.extend(kinds);
            }
            Some(self.one_or_several(hits, reading, true))
        };
        let slipped = |reading: &Reading<'a>| {
            let asked = &reading.core.words;
            let fits = |name: &Said| name.words.len() == asked.len() && !asked.is_empty() && name.words.iter().zip(asked).all(|(word, asked)| word == asked || is_slip(asked, word));
            let hits = self.that(|thing| thing.names.iter().any(|name| fits(&name.said)));
            self.choose(hits, reading, near, false)
        };
        let try_all = |way: &dyn Fn(&Reading<'a>) -> Option<Found<'a>>| readings.iter().find_map(way);
        try_all(&named)
            .or_else(|| try_all(&of_a_kind))
            .or_else(|| try_all(&inside))
            .or_else(|| try_all(&scattered))
            .or_else(|| if places { self.beside(&asked.words) } else { None })
            .or_else(|| try_all(&slipped))
            .unwrap_or_else(|| Found::Nothing(self.closest(&[&readings[0], &plain])))
    }

    fn that(&self, test: impl Fn(&Thing<'a>) -> bool) -> Vec<&Thing<'a>> {
        self.things.iter().filter(|thing| test(thing)).collect()
    }

    /// Without the small words, when at least two others are left: "Log in" stays two words, so it is never "Log out".
    fn words_that_count(&self, words: &[String]) -> Vec<String> {
        let big: Vec<String> = words.iter().filter(|word| !self.policy.stop_words.contains(word)).cloned().collect();
        if big.len() >= 2 { big } else { words.to_vec() }
    }

    fn readings(&self, words: &[String]) -> Vec<Reading<'a>> {
        fn without_first<'w>(mut words: &'w [String], small: &[String]) -> &'w [String] {
            while words.len() > 1 && small.contains(&words[0]) {
                words = &words[1..];
            }
            words
        }
        let policy = self.policy;
        let roles = |words: &[String]| -> Vec<&'a str> {
            let called = words.join(" ");
            policy.kinds.iter().filter(|kind| kind.word.eq_ignore_ascii_case(&called) || kind.also.contains(&called)).map(|kind| kind.role.as_str()).collect()
        };
        let words = without_first(words, &policy.skip_first);
        let nth = policy.ordinals.get(&words[0]).filter(|_| words.len() > 1).map(|nth| (without_first(&words[1..], &policy.skip_first), Some(*nth)));
        std::iter::once((words, None))
            .chain(nth)
            .flat_map(|(words, nth)| {
                // The kind comes last ("Save button") or first ("button named Save"), the longest name of a kind first.
                let lengths = || (1..words.len().min(4)).rev();
                let last = lengths().map(|n| words.split_at(words.len() - n)).map(|(rest, kind)| (rest, roles(kind)));
                let first = lengths().map(|n| words.split_at(n)).map(|(kind, rest)| (without_first(rest, &policy.skip_after_kind), roles(kind)));
                let with_a_kind = last.chain(first).map(|(core, roles)| (core, roles, false)).chain([(words, roles(words), true)]).filter(|(_, roles, _)| !roles.is_empty());
                let ways = with_a_kind.chain([(words, Vec::new(), false)]);
                ways.map(|(core, roles, only_a_kind)| Reading { core: Said::of(core), roles, nth, only_a_kind }).collect::<Vec<_>>()
            })
            .collect()
    }

    /// "Field 3" when no name says that and no field is called just "3": the third field from the top.
    fn counted(&self, asked: &Said, near: Option<&Near<'a>>) -> Option<Found<'a>> {
        let (number, kind) = asked.words.split_last()?;
        let nth = number.parse().ok().filter(|nth| (1..100).contains(nth))?;
        let kind = kind.strip_suffix(&["number".to_string()]).or_else(|| kind.strip_suffix(&["#".to_string()])).unwrap_or(kind);
        let reading = Some(kind).filter(|kind| !kind.is_empty()).and_then(|kind| self.readings(kind).into_iter().find(|it| it.only_a_kind && it.nth.is_none()))?;
        let number = Said::new(number);
        let is_one = |thing: &Thing| reading.roles.iter().any(|role| role.eq_ignore_ascii_case(&thing.el.role));
        let says_it = |thing: &Thing| thing.names.iter().any(|name| !name.text && (name.said.holds(asked) || is_one(thing) && name.said.same_letters(&number)));
        if self.things.iter().any(says_it) {
            return None;
        }
        self.choose(self.that(is_one), &Reading { nth: Some(nth), ..reading }, near, true)
    }

    /// "Reply next to Anna", "Save in the toolbar": the first part names the thing, the last says where.
    fn beside(&self, words: &[String]) -> Option<Found<'a>> {
        let small = |word: &String| self.policy.stop_words.contains(word);
        (1..words.len().saturating_sub(1)).filter(|&at| small(&words[at]) && !small(&words[at - 1])).find_map(|at| {
            let place: Vec<String> = words[at..].iter().skip_while(|word| small(word)).cloned().collect();
            let near = self.near(&place.join(" "))?;
            match self.find(&words[..at].join(" "), Some(&near), false) {
                Found::Nothing(_) => None,
                found => Some(found),
            }
        })
    }

    fn near(&self, words: &str) -> Option<Near<'a>> {
        let asked = Said::new(words).words;
        let things = match self.find(words, None, false) {
            Found::One(hit) => vec![hit.thing],
            Found::Several(things) => things,
            Found::Nothing(_) => Vec::new(),
        };
        // The place may be said with its kind ("the Settings window") or without it.
        let small = |word: &String| self.policy.stop_words.contains(word) || self.policy.skip_first.contains(word);
        let places = std::iter::once(asked.clone()).chain((!asked.is_empty()).then(|| self.readings(&asked)).into_iter().flatten().map(|reading| reading.core.words));
        let place = places
            .map(|words| words.into_iter().filter(|word| !small(word)).collect::<Vec<_>>())
            .find(|words| !words.is_empty() && self.things.iter().any(|thing| words.iter().all(|word| thing.around.contains(word))));
        (place.is_some() || !things.is_empty()).then(|| Near { words: place.unwrap_or_default(), things })
    }

    /// The one thing meant among things that fit equally well by their words. Nil when none fits, or when "second" was
    /// said and there is no second.
    fn choose(&self, mut hits: Vec<&Thing<'a>>, reading: &Reading, near: Option<&Near<'a>>, sure: bool) -> Option<Found<'a>> {
        fn keep_if_any<T>(hits: &mut Vec<T>, test: impl Fn(&T) -> bool) {
            if hits.iter().any(&test) {
                hits.retain(test);
            }
        }
        let wanted = |thing: &&Thing| reading.roles.iter().any(|role| role.eq_ignore_ascii_case(&thing.el.role));
        let kind_fits = hits.iter().any(wanted);
        keep_if_any(&mut hits, wanted);
        if let Some(near) = near {
            let is_there = |thing: &&Thing| !near.words.is_empty() && near.words.iter().all(|word| thing.around.contains(word));
            if hits.iter().any(is_there) {
                hits.retain(is_there);
            } else {
                let far = |thing: &Thing| near.things.iter().map(|there| gap(there, thing.el)).fold(f64::INFINITY, f64::min);
                let least = hits.iter().map(|thing| far(thing)).fold(f64::INFINITY, f64::min);
                keep_if_any(&mut hits, |thing| far(thing) <= least + AS_NEAR);
            }
        }
        let rank = |thing: &Thing| thing.rank(self.want, &reading.core);
        // A button and the text on it are one thing.
        let all = hits.clone();
        hits.retain(|thing| {
            let mine = (rank(thing), i64::from(thing.el.w) * i64::from(thing.el.h), thing.el.n);
            !all.iter().any(|other| {
                let theirs = (rank(other), i64::from(other.el.w) * i64::from(other.el.h), other.el.n);
                theirs < mine && (lies_in(thing.el, other.el) || lies_in(other.el, thing.el))
            })
        });
        let first = hits.iter().map(|thing| rank(thing)).min()?;
        hits.retain(|thing| rank(thing) == first);
        // What lies on top is what is meant.
        let layer = |thing: &Thing| self.policy.layers.iter().position(|layer| thing.el.layer.as_deref().is_some_and(|l| l.eq_ignore_ascii_case(layer))).unwrap_or(usize::MAX);
        let top = hits.iter().map(|thing| layer(thing)).min()?;
        hits.retain(|thing| layer(thing) == top);
        if self.want == For::Action {
            keep_if_any(&mut hits, |thing| thing.el.enabled);
        }
        hits.sort_by_key(|thing| (thing.el.y / 8, thing.el.x, thing.el.n));
        if let Some(nth) = reading.nth {
            let at = if nth < 0 { hits.len().checked_sub(nth.unsigned_abs() as usize) } else { Some(nth as usize - 1) };
            match at.and_then(|at| hits.get(at)) {
                // "First name" is a name, not the first of one thing.
                _ if hits.len() < 2 && !kind_fits => return None,
                Some(thing) => hits = vec![*thing],
                None if hits.len() < 2 => return None,
                None => {}
            }
        }
        Some(self.one_or_several(hits, reading, sure))
    }

    fn one_or_several(&self, mut hits: Vec<&Thing<'a>>, reading: &Reading, sure: bool) -> Found<'a> {
        if let [thing] = hits[..] {
            let part = thing.names.iter().any(|name| name.text && name.said.holds(&reading.core))
                && !thing.names.iter().any(|name| name.said.same_letters(&reading.core));
            return Found::One(Hit { thing: thing.el, sure, part });
        }
        hits.truncate(self.policy.max_disambiguate_choices.max(2));
        Found::Several(hits.into_iter().map(|thing| thing.el).collect())
    }

    /// The button a text stands on, or the thing itself.
    fn control_around(&self, thing: &'a AxElementRecord) -> &'a AxElementRecord {
        if !kind_of(thing, self.policy).is_some_and(|kind| kind.plain) {
            return thing;
        }
        self.things
            .iter()
            .filter(|other| other.rank(self.want, &Said::default()) == 1 && lies_in(thing, other.el))
            .min_by_key(|other| i64::from(other.el.w) * i64::from(other.el.h))
            .map_or(thing, |other| other.el)
    }

    /// The names that come closest, best first, each name once.
    fn closest(&self, readings: &[&Reading]) -> Vec<&'a AxElementRecord> {
        let means_the_same = |a: &str, b: &str| self.policy.same_meaning.iter().any(|group| group.iter().any(|w| w == a) && group.iter().any(|w| w == b));
        let likeness = |asked: &Said, name: &Said| -> f64 {
            if name.words.is_empty() || asked.words.is_empty() {
                return 0.0;
            }
            let long = name.words.len() > LONG_TEXT;
            let like = |word: &str| {
                name.words.iter().take(40).map(|w| match w.as_str() {
                    w if w == word => 1.0,
                    _ if long => 0.0,
                    w if means_the_same(word, w) => 0.85,
                    w if is_slip(word, w) || (word.len() > 2 && w.starts_with(word)) || (w.len() > 2 && word.starts_with(w)) => 0.7,
                    _ => 0.0,
                }).fold(0.0, f64::max)
            };
            let words = self.words_that_count(&asked.words);
            let share = words.iter().map(|word| like(word)).sum::<f64>() / words.len() as f64;
            let short = (words.len() as f64 / name.words.len() as f64).min(1.0);
            let same = means_the_same(&asked.words.join(" "), &name.words.join(" "));
            let letters = if asked.letters.len().max(name.letters.len()) <= 40 { strsim::normalized_damerau_levenshtein(&asked.letters, &name.letters) } else { 0.0 };
            (share * (0.75 + 0.25 * short)).max(if same { 0.8 } else { 0.0 }).max(letters)
        };
        let mut close: Vec<(f64, &Thing<'a>)> = self
            .things
            .iter()
            .map(|thing| {
                let best = readings.iter().flat_map(|reading| {
                    let kind = if reading.roles.iter().any(|role| role.eq_ignore_ascii_case(&thing.el.role)) { 0.1 } else { 0.0 };
                    thing.every_name().map(move |name| (likeness(&reading.core, name), kind))
                });
                (best.map(|(like, kind)| if like > 0.0 { like + kind } else { 0.0 }).fold(0.0, f64::max), thing)
            })
            .filter(|(like, _)| *like >= 0.5)
            .collect();
        close.sort_by_key(|(like, thing)| (Reverse((like * 20.0) as i64), thing.rank(self.want, &Said::default()), thing.el.y / 8, thing.el.x));
        let mut out: Vec<&AxElementRecord> = Vec::new();
        for (_, thing) in close {
            if out.len() < CLOSEST && !out.iter().any(|el| el.display_name() == thing.el.display_name()) {
                out.push(thing.el);
            }
        }
        out
    }
}

// ------------------------------------------------------------------ Things in words

pub fn quoted(name: &str) -> String {
    let name = name.split_whitespace().collect::<Vec<_>>().join(" ").replace('"', "'");
    if name.chars().count() <= NAME_SHOWN {
        return format!("\"{name}\"");
    }
    format!("\"{}…\"", name.chars().take(NAME_SHOWN).collect::<String>().trim_end())
}

fn word_for(el: &AxElementRecord, policy: &TargetResolverPolicy) -> String {
    kind_of(el, policy).map_or_else(|| el.role.trim_start_matches("AX").to_lowercase(), |kind| kind.word.clone())
}

/// `a button`
fn a_word_for(el: &AxElementRecord, policy: &TargetResolverPolicy) -> String {
    let word = word_for(el, policy);
    match kind_of(el, policy).and_then(|kind| kind.said.clone()) {
        Some(said) => said,
        None if word.starts_with(['a', 'e', 'i', 'o', 'u']) => format!("an {word}"),
        None => format!("a {word}"),
    }
}

/// `"Send", a button in the dialog`
pub fn said(el: &AxElementRecord, policy: &TargetResolverPolicy) -> String {
    let kind = a_word_for(el, policy);
    let place = el.layer.as_ref().filter(|layer| policy.layers.contains(layer)).map(|layer| format!(" in the {layer}"));
    match el.display_name() {
        "" => format!("{kind} without a name{}", place.unwrap_or_default()),
        name => format!("{}, {kind}{}", quoted(name), place.unwrap_or_default()),
    }
}

/// `#12 button "Send"`, with what it is set to and where it is.
pub fn line(el: &AxElementRecord, policy: &TargetResolverPolicy) -> String {
    let kind = kind_of(el, policy);
    let mut out = format!("#{} {}", el.n, word_for(el, policy));
    if !el.display_name().is_empty() {
        out += &format!(" {}", quoted(el.display_name()));
    }
    if let Some(value) = el.value.as_deref().filter(|value| *value != el.display_name() && !el.is_secure(&policy.redact_secure_roles)) {
        match kind.and_then(|kind| kind.states.as_ref()) {
            Some(states) => out += &format!(", {}", states.get(value).map_or(value, String::as_str)),
            None => out += &format!(", holds {}", quoted(value)),
        }
    }
    if !el.enabled {
        out += ", dimmed";
    }
    if let Some(place) = el.layer.as_ref().filter(|layer| policy.layers.contains(layer)) {
        out += &format!(", in the {place}");
    } else if let Some(place) = el.inside.as_deref().filter(|place| *place != el.display_name()) {
        out += &format!(", in {}", quoted(place));
    }
    // What xDive says about its own buttons. Other programs mostly say the name again.
    if let Some(help) = el.help.as_deref().filter(|_| el.app.as_deref() == Some(XDIVE)) {
        out += &format!(": {help}");
    }
    out
}

/// `top left`, `middle`: where on the picture it is.
fn where_on(el: &AxElementRecord, table: &AxSnapshotTable) -> String {
    let third = |at: i32, size: u32| if size == 0 { 1 } else { (i64::from(at) * 3 / i64::from(size)).clamp(0, 2) as usize };
    let (x, y) = el.center();
    match (["top", "", "bottom"][third(y, table.height)], ["left", "", "right"][third(x, table.width)]) {
        ("", "") => "middle".to_string(),
        (up, side) => format!("{up} {side}").trim().to_string(),
    }
}

fn listed(things: &[&AxElementRecord], table: &AxSnapshotTable, policy: &TargetResolverPolicy) -> String {
    let mut out: Vec<String> = things.iter().take(LISTED).map(|el| {
        let place = match &el.inside {
            Some(place) if place != el.display_name() => format!("in {}", quoted(place)),
            _ => where_on(el, table),
        };
        format!("#{} {} ({}, {place})", el.n, quoted(el.display_name()), word_for(el, policy))
    }).collect();
    if things.len() > LISTED {
        out.push(format!("and {} more", things.len() - LISTED));
    }
    out.join(", ")
}

/// Why the words name no one thing: `3 things are named "Open", from the top: #3 …`. None when they do.
pub fn unclear(words: &str, found: &Found, table: &AxSnapshotTable, policy: &TargetResolverPolicy) -> Option<String> {
    let asked = quoted(words);
    match found {
        Found::One(_) => None,
        Found::Several(things) => {
            let named = things.iter().all(|el| Said::new(el.display_name()).same_letters(&Said::new(words)));
            let how = if named { "are named" } else { "fit" };
            Some(format!("{} things {how} {asked}, from the top: {}.", things.len(), listed(things, table, policy)))
        }
        Found::Nothing(close) => {
            // A list or a window has that name: it's there, but nobody can press all of it.
            let is_it = |el: &&AxElementRecord| kind_of(el, policy).is_some_and(|kind| kind.area) && Said::new(el.display_name()).same_letters(&Said::new(words));
            let why = match table.elements.iter().find(is_it) {
                Some(area) => format!("{asked} is {}. Name the thing in it that you mean.", a_word_for(area, policy)),
                None => format!("Nothing on the screen is named {asked}."),
            };
            Some(if close.is_empty() { why } else { format!("{why} The closest: {}.", listed(close, table, policy)) })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::element_store::ElementTableStore;
    use serde_json::{json, Value};

    /// role, name, and what else is known; the places are given out row by row unless a rect is given.
    fn screen(rows: &[(&str, &str, Value)]) -> AxSnapshotTable {
        let elements: Vec<Value> = rows.iter().enumerate().map(|(i, (role, name, more))| {
            let mut row = json!({ "n": i + 1, "role": role, "title": name, "x": 100, "y": 10 + 40 * i, "w": 80, "h": 24 });
            if matches!(*role, "AXStaticText") {
                row["value"] = row["title"].take();
            }
            for (key, value) in more.as_object().into_iter().flatten() {
                row[key] = value.clone();
            }
            row
        }).collect();
        let mut store = ElementTableStore::new(1);
        store.ingest_ax_payload(&json!({ "table": "t", "frame": [1200, 900], "elements": elements }), 0, &[]);
        store.latest().unwrap().clone()
    }

    /// "4" one thing for sure, "4~" some of its text, "4?" with a slip, "4 5" several, "none 4 5" the closest.
    fn found(words: &str, near: &str, want: For, table: &AxSnapshotTable) -> String {
        let policy = TargetResolverPolicy::default();
        let numbers = |things: &[&AxElementRecord]| things.iter().map(|el| el.n.to_string()).collect::<Vec<_>>().join(" ");
        match look_up(words, Some(near).filter(|near| !near.is_empty()), want, table, &policy) {
            Found::One(hit) => format!("{}{}{}", hit.thing.n, if hit.part { "~" } else { "" }, if hit.sure { "" } else { "?" }),
            Found::Several(things) => numbers(&things),
            Found::Nothing(close) => format!("none {}", numbers(&close)).trim().to_string(),
        }
    }

    const MARK: For = For::Mark { words_first: false };
    const WORDS: For = For::Mark { words_first: true };
    const DROP: For = For::Place { areas_first: false };
    const SCROLL: For = For::Place { areas_first: true };

    fn check(table: &AxSnapshotTable, cases: &[(&str, &str, For, &str)]) {
        let wrong: Vec<String> = cases
            .iter()
            .map(|(words, near, want, right)| (words, near, want, right, found(words, near, *want, table)))
            .filter(|(.., right, got)| *right != got)
            .map(|(words, near, want, right, got)| format!("{words:?} near {near:?} for {want:?}: {got:?}, not {right:?}"))
            .collect();
        assert!(wrong.is_empty(), "\n{}", wrong.join("\n"));
    }

    #[test]
    fn a_name_finds_its_thing() {
        let table = screen(&[
            ("AXButton", "Send", json!({})),                                                     // 1
            ("AXButton", "Send later…", json!({})),                                              // 2
            ("AXButton", "Cancel", json!({ "dialog": "Save changes to Letter?", "layer": "dialog" })), // 3
            ("AXButton", "Save As…", json!({})),                                                 // 4
            ("AXTextField", "To", json!({ "value": "send it to anna@example.com today please, all of it, before noon" })), // 5
            ("AXCheckBox", "Wi-Fi", json!({ "value": "1" })),                                    // 6
            ("AXLink", "Log out", json!({})),                                                    // 7
            ("AXStaticText", "Your total is $45.00, and refunds take five days after we get it back", json!({})), // 8
            ("AXButton", "", json!({ "help": "Attach files" })),                                 // 9
            ("AXButton", "", json!({ "id": "newFolderButton_2" })),                              // 10
            ("AXButton", "+", json!({})),                                                        // 11
            ("AXTab", "Tab", json!({})),                                                         // 12
            ("AXSearchField", "", json!({ "placeholder": "Find a song" })),                      // 13
            ("AXButton", "保存する", json!({})),                                                  // 14
            ("AXWindow", "Letter", json!({ "x": 0, "y": 0, "w": 900, "h": 700 })),               // 15
            ("AXPopUpButton", "Size", json!({ "value": "Medium" })),                             // 16
            ("AXButton", "Settings", json!({ "enabled": false })),                               // 17
            ("AXButton", "Don’t save", json!({})),                                               // 18
        ]);
        check(&table, &[
            // As written, or with the same letters.
            ("Send", "", MARK, "1"),
            ("send", "", For::Action, "1"),
            ("  SEND  ", "", MARK, "1"),
            ("\"Send\"", "", MARK, "1"),
            ("Send later", "", MARK, "2"),
            ("Send later...", "", MARK, "2"),
            ("wifi", "", MARK, "6"),
            ("Wi-Fi", "", MARK, "6"),
            ("dont save", "", MARK, "18"),
            ("+", "", MARK, "11"),
            ("Medium", "", For::Action, "16"),
            // With the small words and the kind.
            ("the Send button", "", MARK, "1"),
            ("button named Send", "", MARK, "1"),
            ("the button called \"Send\"", "", MARK, "1"),
            ("Send link", "", MARK, "1"),
            ("Wi-Fi switch", "", MARK, "6"),
            ("Tab", "", MARK, "12"),
            ("search field", "", MARK, "13"),
            ("the search box", "", For::Action, "13"),
            ("size dropdown", "", MARK, "16"),
            // Some of a name. A button goes before a text, and a name before what somebody wrote.
            ("Save", "", MARK, "4 18"),
            ("Save As", "", MARK, "4"),
            ("Attach", "", MARK, "9"),
            ("New folder", "", MARK, "10"),
            ("保存", "", MARK, "14"),
            ("refunds take five days", "", WORDS, "8~"),
            ("$45.00", "", WORDS, "8~"),
            ("anna@example.com", "", WORDS, "5~"),
            ("anna@example.com", "", For::Action, "none 5"),
            // Never the wrong one.
            ("Log in", "", MARK, "none 7"),
            ("Saved", "", MARK, "none 4 18"),
            ("Tend", "", MARK, "none 1"),
            ("Letter", "", For::Action, "none"),
            ("Letter", "", MARK, "15"),
            ("the Letter window", "", MARK, "15"),
            // In any order, or with its place.
            ("later send", "", MARK, "2"),
            ("Cancel in the dialog", "", MARK, "3"),
            ("the cancel button of the save changes dialog", "", MARK, "3"),
            // A slip is not sure of itself.
            ("Setings", "", MARK, "17?"),
            ("Sned", "", MARK, "1?"),
            ("Cnacel button", "", For::Action, "3?"),
            // Words that mean the same only help to say what is close.
            ("Submit", "", MARK, "none 1 2"),
            ("Preferences", "", MARK, "none 17"),
            // Nothing, and far too much.
            ("", "", MARK, "none"),
            ("   ", "", MARK, "none"),
            ("…", "", MARK, "none"),
            ("🔥", "", MARK, "none"),
            ("the", "", MARK, "none"),
            // While a dialog is open, its button is the one meant.
            ("button", "", MARK, "3"),
            ("first name", "", MARK, "none"),
        ]);
        assert!(found(&"Send ".repeat(20_000), "", MARK, &table).starts_with("none 1"));
    }

    #[test]
    fn several_with_one_name_are_told_apart_by_their_place() {
        let at = |x: i32, y: i32, w: i32, h: i32| json!({ "x": x, "y": y, "w": w, "h": h });
        let mut rows = Vec::new();
        for (i, who) in ["Anna: lunch on Friday?", "Ben: the new plan", "Cleo: photos"].into_iter().enumerate() {
            let y = 100 + 80 * i as i32;
            rows.push(("AXCell", who, at(0, y, 600, 78)));           // 1 5 9
            rows.push(("AXStaticText", who, at(10, y + 10, 300, 20))); // 2 6 10
            rows.push(("AXButton", "Reply", at(500, y + 10, 40, 20))); // 3 7 11
            rows.push(("AXButton", "Delete", at(550, y + 10, 40, 20))); // 4 8 12
        }
        let mut menu = at(300, 300, 200, 24);
        menu["layer"] = json!("menu");
        rows.push(("AXMenuItem", "Delete", menu)); // 13
        rows.push(("AXButton", "Open", json!({ "x": 700, "y": 40, "inside": "Toolbar" }))); // 14
        rows.push(("AXButton", "Open", json!({ "x": 700, "y": 640, "inside": "Files", "app": "Finder" }))); // 15
        let table = screen(&rows);
        check(&table, &[
            ("Reply", "", MARK, "3 7 11"),
            ("Reply", "Ben", MARK, "7"),
            ("Reply", "the new plan", For::Action, "7"),
            ("Reply next to Cleo", "", MARK, "11"),
            ("the Reply button for Anna", "", MARK, "3"),
            ("the second Reply", "", MARK, "7"),
            ("last reply button", "", For::Action, "11"),
            ("fourth Reply", "", MARK, "3 7 11"),
            ("second Open in Files", "", MARK, "none"),
            ("Reply", "nobody", MARK, "3 7 11"),
            // What lies on top is what is meant, unless a place is said.
            ("Delete", "", MARK, "13"),
            ("Delete", "Ben", MARK, "8"),
            // The place it is in.
            ("Open", "", MARK, "14 15"),
            ("Open", "toolbar", MARK, "14"),
            ("Open in the toolbar", "", MARK, "14"),
            ("Open", "Finder", MARK, "15"),
            ("Open in Files", "", For::Action, "15"),
            // A row and the text on it are one thing; to press the text means the row's own button, if it stands on one.
            ("Ben: the new plan", "", MARK, "5"),
            ("Ben: the new plan", "", WORDS, "6"),
        ]);
    }

    /// "Field 3": what is called so, else the third one from the top. Never a field with a 3 typed in it, or the only one there is.
    #[test]
    fn a_kind_and_a_number_is_a_name_first_and_then_a_place() {
        let field = |name: &'static str, y: i32, value: &str| ("AXTextField", name, json!({ "x": 50, "y": y, "value": value }));
        let form = screen(&[field("Name", 100, "3"), field("City", 300, ""), field("Street", 200, ""), ("AXButton", "3", json!({ "y": 400 })), ("AXButton", "4", json!({ "y": 500 }))]);
        check(&form, &[
            ("Field 3", "", For::Action, "2"),
            ("the field number 2", "", For::Action, "3"),
            ("field #1", "", MARK, "1"),
            ("Field 4", "", For::Action, "1 3 2"),
            // A key of a calculator.
            ("button 3", "", For::Action, "4"),
        ]);
        let odd = screen(&[field("Field 3", 100, ""), field("Field 1", 200, ""), field("City", 300, ""), field("Field 2 (optional)", 400, "")]);
        check(&odd, &[("field 3", "", For::Action, "1"), ("Field 1", "", For::Action, "2"), ("Field 2", "", For::Action, "4")]);
        check(&screen(&[field("Name", 100, "")]), &[("Field 3", "", For::Action, "none")]);
    }

    #[test]
    fn a_part_of_a_window_is_found_by_what_it_is() {
        let table = screen(&[
            ("AXOutline", "", json!({ "x": 0, "y": 60, "w": 200, "h": 700 })),       // 1
            ("AXButton", "Toggle sidebar", json!({ "x": 210, "y": 10 })),            // 2
            ("AXToolbar", "", json!({ "x": 0, "y": 0, "w": 1200, "h": 50 })),        // 3
            ("AXSearchField", "Songs", json!({ "x": 900, "y": 10 })),                // 4
            ("AXStaticText", "Use the search field or the toolbar above", json!({})), // 5
            ("AXMenuButton", "Main menu", json!({ "x": 1100, "y": 10 })),            // 6
            ("AXPopUpButton", "Sort", json!({ "x": 300, "y": 100 })),                // 7
            ("AXTable", "Songs", json!({ "x": 210, "y": 140, "w": 900, "h": 600 })), // 8
            ("AXGroup", "Now playing", json!({ "x": 210, "y": 760, "w": 900, "h": 80 })), // 9
        ]);
        check(&table, &[
            ("the toolbar", "", MARK, "3"),
            ("sidebar", "", MARK, "2 1"),
            ("sidebar", "", For::Action, "2"),
            ("search field", "", MARK, "4"),
            ("search bar", "", MARK, "4"),
            ("menu", "", MARK, "6 7"),
            ("main menu", "", MARK, "6"),
            ("the window", "", MARK, "none"),
            // One presses a thing in a list, never the list. One scrolls in the list, and lets go on either.
            ("Songs", "", For::Action, "4"),
            ("Songs", "", DROP, "4"),
            ("Songs", "", SCROLL, "8"),
            ("Now playing", "", For::Action, "none"),
            ("Now playing", "", DROP, "9"),
        ]);
        let policy = TargetResolverPolicy::default();
        let why = |words: &str| unclear(words, &look_up(words, None, For::Action, &table, &policy), &table, &policy);
        assert_eq!(why("Now playing").unwrap(), "\"Now playing\" is a group. Name the thing in it that you mean.");
    }

    #[test]
    fn an_answer_says_what_it_found_and_what_to_do_with_it() {
        let table = screen(&[
            ("AXButton", "Send", json!({ "layer": "dialog" })),
            ("AXCheckBox", "Wi-Fi", json!({ "value": "1", "inside": "Network" })),
            ("AXStaticText", "Total\n  due \"today\"", json!({ "x": 1000, "y": 850 })),
            ("AXButton", "", json!({})),
            ("AXTextField", "Name", json!({ "value": "Ada", "enabled": false })),
            ("AXOddThing", "Knob", json!({ "x": 560, "y": 440 })),
        ]);
        let policy = TargetResolverPolicy::default();
        let els = &table.elements;
        let sentences: Vec<String> = els.iter().map(|el| said(el, &policy)).collect();
        assert_eq!(sentences, ["\"Send\", a button in the dialog", "\"Wi-Fi\", a checkbox", "\"Total due 'today'\", text", "a button without a name", "\"Name\", a field", "\"Knob\", an oddthing"]);
        let lines: Vec<String> = els.iter().map(|el| line(el, &policy)).collect();
        assert_eq!(lines, [
            "#1 button \"Send\", in the dialog", "#2 checkbox \"Wi-Fi\", on, in \"Network\"", "#3 text \"Total due 'today'\"",
            "#4 button", "#5 field \"Name\", holds \"Ada\", dimmed", "#6 oddthing \"Knob\"",
        ]);
        let why = |words: &str| unclear(words, &look_up(words, None, MARK, &table, &policy), &table, &policy);
        assert_eq!(why("Send"), None);
        assert_eq!(why("Sent").unwrap(), "Nothing on the screen is named \"Sent\". The closest: #1 \"Send\" (button, top left).");
        assert_eq!(why("Zebra").unwrap(), "Nothing on the screen is named \"Zebra\".");
        assert_eq!(why("Total due").unwrap_or_default(), "");
        let twice = screen(&[("AXButton", "Save As…", json!({ "inside": "Toolbar" })), ("AXButton", "Save a copy", json!({ "x": 1100, "y": 800 }))]);
        let both = unclear("Save", &look_up("Save", None, MARK, &twice, &policy), &twice, &policy);
        assert_eq!(both.unwrap(), "2 things fit \"Save\", from the top: #1 \"Save As…\" (button, in \"Toolbar\"), #2 \"Save a copy\" (button, bottom right).");
    }

    #[test]
    fn a_thing_is_found_again_after_the_screen_changed() {
        let row = |name: &str, y: i32| ("AXButton", name.to_string(), json!({ "x": 10, "y": y }));
        let table = |rows: Vec<(&str, String, Value)>| screen(&rows.iter().map(|(role, name, more)| (*role, name.as_str(), more.clone())).collect::<Vec<_>>());
        let before = table(vec![row("Send", 100), row("Reply", 200), row("Reply", 300)]);
        let after = table(vec![row("New", 50), row("Send", 400), row("Reply", 204), row("Reply", 304)]);
        let again = |n: usize, now: &AxSnapshotTable| same_thing(&before.elements[n - 1], &before.elements, now).map(|el| el.n);
        assert_eq!((again(1, &after), again(2, &after), again(3, &after)), (Some(2), Some(3), Some(4)));
        // A list that moved a whole row: the one that now stands there is another one, and nobody can tell which.
        let moved = table(vec![row("Reply", 250), row("Reply", 350)]);
        assert_eq!((again(1, &moved), again(2, &moved)), (None, None));
        // Only one is left. It is the one that stands where it stood, and the other is gone.
        let one_left = table(vec![row("Send", 10), row("Reply", 200)]);
        assert_eq!((again(1, &one_left), again(2, &one_left), again(3, &one_left)), (Some(1), Some(2), None));
    }

    #[test]
    fn a_place_is_known_by_what_lies_there() {
        let policy = TargetResolverPolicy::default();
        let at = |x: i32, y: i32, w: i32, h: i32| json!({ "x": x, "y": y, "w": w, "h": h });
        let table = screen(&[
            ("AXWindow", "Mail", at(0, 0, 900, 700)),
            ("AXRow", "Anna", at(0, 100, 600, 40)),
            ("AXStaticText", "Anna", at(10, 110, 100, 20)),
            ("AXButton", "", at(560, 105, 30, 30)),
            ("AXButton", "Send", at(700, 600, 80, 30)),
            ("AXImage", "", at(705, 605, 20, 20)),
        ]);
        let here = |x: f64, y: f64| thing_at((x, y), &table, &policy).map(|el| el.n);
        assert_eq!([here(20.0, 115.0), here(570.0, 115.0), here(710.0, 610.0), here(400.0, 400.0)], [Some(2), Some(4), Some(5), None]);
        assert_eq!(table.elements.iter().map(|el| is_nameless(el, &policy)).collect::<Vec<_>>(), [false, false, false, true, false, false]);
        assert!(is_a(&table.elements[4], "Button", &policy) && is_a(&table.elements[4], "AXButton", &policy) && !is_a(&table.elements[1], "button", &policy));
        assert!(says(&table.elements[4], "sen") && !says(&table.elements[4], "Anna"));
    }

    #[test]
    fn a_full_screen_is_searched_in_no_time() {
        let rows: Vec<(&str, String)> = (0..1500).map(|i| (["AXButton", "AXStaticText", "AXLink"][i % 3], format!("Thing number {i} of the long list on this page"))).collect();
        let table = screen(&rows.iter().map(|(role, name)| (*role, name.as_str(), json!({}))).collect::<Vec<_>>());
        let start = std::time::Instant::now();
        assert_eq!(found("thing number 700 of the long list on this page", "", MARK, &table), "701");
        assert_eq!(found("thing 700", "", MARK, &table), "701");
        assert!(found("nothing like it anywhere", "", MARK, &table).starts_with("none"));
        // Far more than it needs, also on a busy computer. Comparing every thing with every other takes minutes.
        assert!(start.elapsed().as_secs() < 20, "{:?}", start.elapsed());
    }
}
