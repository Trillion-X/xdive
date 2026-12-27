//! Does an `if` fit the facts of an event?

use std::collections::BTreeMap;

use serde_json::{Map, Value};

pub type Facts = Map<String, Value>;

/// The one fact that goes round: from 22 to 6 is the night.
const HOUR: &str = "hour";

/// Every fact that is named must fit. No `if` always fits.
pub fn fits(wanted: Option<&Value>, facts: &Facts) -> bool {
    match wanted {
        None | Some(Value::Null) => true,
        Some(Value::Object(wanted)) => wanted.iter().all(|(name, want)| facts.get(name).is_some_and(|is| fits_one(want, is) || (name == HOUR && is_over_midnight(want, is)))),
        Some(_) => false,
    }
}

/// What the last event of each kind said, for those that come again and again with a higher number (`grows` in `events.json`),
/// such as the minutes nobody touched the computer.
#[derive(Default)]
pub struct Grown(BTreeMap<String, Facts>);

impl Grown {
    /// What was true the last time, when this event goes on from there. A trigger that fitted then has had its turn, so
    /// "for 5 minutes" plays once and not every minute from then on. A lower number begins anew.
    pub fn before(&mut self, event: Option<&Value>, on: &str, facts: &Facts) -> Option<Facts> {
        let number = |facts: &Facts| facts.get(event?["grows"].as_str()?)?.as_f64();
        let is = number(facts)?;
        self.0.insert(on.to_string(), facts.clone()).filter(|before| number(before).is_some_and(|was| was <= is))
    }
}

/// A running total went from `before` to `total`: the multiple of `nth` it came to, if it did.
pub fn multiple_reached(before: f64, total: f64, nth: u64) -> Option<f64> {
    let multiple = (total / nth as f64).floor() * nth as f64;
    (multiple > before.max(0.0)).then_some(multiple)
}

/// How many facts an `if` names: the option of a `pick` with the most wins.
pub fn facts_named(wanted: Option<&Value>) -> usize {
    wanted.and_then(Value::as_object).map_or(0, Map::len)
}

pub fn fits_one(want: &Value, is: &Value) -> bool {
    if let Value::Array(several) = is {
        return several.iter().any(|is| fits_one(want, is));
    }
    match want {
        Value::Array(want) if is_range(want) => is.as_f64().is_some_and(|is| {
            want[0].as_f64().is_none_or(|least| is >= least) && want[1].as_f64().is_none_or(|most| is <= most)
        }),
        Value::Array(any) => any.iter().any(|want| fits_one(want, is)),
        Value::Number(want) => is.as_f64() == want.as_f64(),
        Value::String(want) => is.as_str().is_some_and(|is| same_words(want, is)),
        want => want == is,
    }
}

fn is_over_midnight(want: &Value, is: &Value) -> bool {
    let ends: Vec<f64> = want.as_array().into_iter().flatten().filter_map(Value::as_f64).collect();
    matches!((ends.as_slice(), is.as_f64()), ([from, to], Some(is)) if from > to && (is >= *from || is <= *to))
}

/// Two numbers, or one number and an open side.
fn is_range(list: &[Value]) -> bool {
    list.len() == 2 && list.iter().all(|end| end.is_number() || end.is_null()) && list.iter().any(Value::is_number)
}

/// "Night mode." is "night mode". An emoji counts as a letter: `picture:🌮` is not `picture:🍕`.
pub fn same_words(one: &str, other: &str) -> bool {
    let (a, b) = (plain(one), plain(other));
    if a.is_empty() || b.is_empty() { one.trim() == other.trim() } else { a == b }
}

/// The marks a letter can carry, by the letter it is without them.
const MARKED: [(&str, char); 27] = [
    ("àáâãäåāăąạảấầẩẫậắằẳẵặ", 'a'), ("çćĉċč", 'c'), ("ďđ", 'd'), ("èéêëēĕėęěẹẻẽếềểễệ", 'e'), ("ĝğġģ", 'g'), ("ĥħ", 'h'), ("ìíîïĩīĭįıỉị", 'i'), ("ĵ", 'j'),
    ("ķ", 'k'), ("ĺļľŀł", 'l'), ("ñńņňŋ", 'n'), ("òóôõöøōŏőơọỏốồổỗộớờởỡợ", 'o'), ("ŕŗř", 'r'), ("śŝşšș", 's'), ("ţťŧț", 't'), ("ùúûüũūŭůűųưụủứừửữự", 'u'),
    ("ŵ", 'w'), ("ýÿŷỳỵỷỹ", 'y'), ("źżž", 'z'), ("ё", 'е'), ("й", 'и'), ("ά", 'α'), ("έ", 'ε'), ("ή", 'η'), ("ίϊΐ", 'ι'), ("ό", 'ο'), ("ύϋΰ", 'υ'),
];

/// Small letters without their marks: whoever says or types "cafe" means "Café".
pub fn bare(words: &str) -> String {
    let letter = |c: char| if c.is_ascii() { c } else { MARKED.iter().find(|(marked, _)| marked.contains(c)).map_or(c, |(_, bare)| *bare) };
    words.chars().flat_map(char::to_lowercase).filter(|c| !('\u{300}'..='\u{36F}').contains(c)).map(letter).collect()
}

/// Only the letters, small, with one space where anything else stood.
pub fn plain(words: &str) -> String {
    let picture = |c: char| c >= '\u{2190}' && !matches!(c, '\u{3000}'..='\u{303F}' | '\u{FE00}'..='\u{FE0F}' | '\u{FF00}'..='\u{FF65}');
    let letters: String = bare(words).chars().map(|c| if c.is_alphanumeric() || picture(c) { c } else { ' ' }).collect();
    letters.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn try_it(wanted: Value, facts: Value) -> bool {
        fits(Some(&wanted), facts.as_object().unwrap())
    }

    #[test]
    fn one_value_a_range_and_a_list() {
        let sale = json!({"amount": 100, "kind": "Ball machine", "first": true, "places": ["court", "shop"]});
        for (wanted, fit) in [
            (json!({}), true),
            (json!({"amount": 100.0}), true),
            (json!({"amount": [100, null]}), true),
            (json!({"amount": [null, 99.99]}), false),
            (json!({"amount": [1, 100]}), true),
            (json!({"amount": [100, 200, 300]}), true),
            (json!({"kind": "ball machine"}), true),
            (json!({"kind": ["string", "ball machine"]}), true),
            (json!({"kind": "ball"}), false),
            (json!({"first": true, "amount": [1, 5]}), false),
            (json!({"first": "true"}), false),
            (json!({"places": "shop"}), true),
            (json!({"colour": "red"}), false),
            (json!({"amount": "100"}), false),
        ] {
            assert_eq!(try_it(wanted.clone(), sale.clone()), fit, "{wanted}");
        }
        assert!(fits(None, &Facts::new()));
        assert!(!fits(Some(&json!("amount")), &Facts::new()));
    }

    #[test]
    fn a_night_goes_over_midnight_and_nothing_else_does() {
        for (hour, night) in [(21, false), (22, true), (23, true), (0, true), (6, true), (7, false)] {
            assert_eq!(try_it(json!({"hour": [22, 6]}), json!({"hour": hour})), night, "{hour}");
        }
        assert!(try_it(json!({"hour": [9, 17]}), json!({"hour": 9})) && !try_it(json!({"hour": [9, 17]}), json!({"hour": 18})));
        assert!(!try_it(json!({"amount": [22, 6]}), json!({"amount": 23})));
    }

    #[test]
    fn what_grows_has_its_turn_once() {
        let (idle, wanted) = (json!({"grows": "minutes"}), json!({"minutes": [5, null]}));
        let mut grown = Grown::default();
        let mut turn = |minutes: u64| {
            let facts = json!({"minutes": minutes}).as_object().unwrap().clone();
            let before = grown.before(Some(&idle), "idle", &facts);
            fits(Some(&wanted), &facts) && !before.is_some_and(|before| fits(Some(&wanted), &before))
        };
        assert_eq!([1, 4, 5, 5, 6, 90, 1, 2, 7, 8].map(&mut turn), [false, false, true, false, false, false, false, false, true, false]);
        // One that doesn't grow is new every time.
        assert!(grown.before(Some(&json!({})), "sale", &Facts::new()).is_none() && grown.before(None, "mine", &Facts::new()).is_none());
    }

    #[test]
    fn a_total_that_jumps_reaches_the_last_multiple() {
        for (before, total, reached) in [(0.0, 99.0, None), (99.0, 105.0, Some(100.0)), (100.0, 105.0, None), (105.0, 990.0, Some(900.0)), (-1.0, 0.0, None), (299.0, 150.0, None)] {
            assert_eq!(multiple_reached(before, total, 100), reached, "{before} to {total}");
        }
    }

    #[test]
    fn a_letter_with_a_mark_is_the_same_letter() {
        for (said, meant) in [("cafe time", "Café time"), ("CAFE\u{301}", "café"), ("jalapeno", "Jalapeño"), ("smorrebrod", "Smørrebrød"), ("Istanbul", "İstanbul"), ("еще", "Ещё")] {
            assert!(same_words(said, meant), "{said}: {} and {}", plain(said), plain(meant));
        }
        assert!(!same_words("cafe", "cage"));
    }

    #[test]
    fn a_spoken_phrase_fits_whole_or_not_at_all() {
        assert!(same_words("night mode", " Night mode! "));
        assert!(!same_words("night mode", "night mode please"));
        assert!(same_words("🌮", "🌮") && !same_words("🌮", "🍕") && !same_words("🌮", "taco"));
        assert!(same_words("picture:❄️", "picture:❄") && !same_words("picture:🌮", "picture:🍕"));
    }
}
