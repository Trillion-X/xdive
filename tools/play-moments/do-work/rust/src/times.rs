//! A time of the day, a day of the week and a date, however somebody writes them. A row keeps "17:30", "Friday" and "04-17".

use serde_json::Value;

use crate::check::names_in;
use crate::fill::in_words;

pub const DAYS: [&str; 7] = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const MONTHS: [(&str, u32); 12] = [
    ("january", 31), ("february", 29), ("march", 31), ("april", 30), ("may", 31), ("june", 30),
    ("july", 31), ("august", 31), ("september", 30), ("october", 31), ("november", 30), ("december", 31),
];

/// The kinds of facts that are read here, each with one as a row keeps it.
pub const KINDS: [(&str, &str); 3] = [("time", "17:30"), ("day", "Friday"), ("date", "04-17")];

/// What an `if` or a blank asks for, as a row keeps it, and the words in it that nobody can read.
pub fn kept(kind: &str, want: &Value) -> (Value, Vec<String>) {
    let (mut out, mut unread) = (Vec::new(), Vec::new());
    for one in want.as_array().map_or(std::slice::from_ref(want), Vec::as_slice) {
        let words = in_words(one);
        match read(kind, &words) {
            Some(read) => out.extend(read.into_iter().map(Value::String)),
            None => {
                if !one.is_null() && names_in(&words).is_empty() {
                    unread.push(words);
                }
                out.push(one.clone());
            }
        }
    }
    (if out.len() == 1 { out.remove(0) } else { Value::Array(out) }, unread)
}

fn read(kind: &str, words: &str) -> Option<Vec<String>> {
    match kind {
        "time" => time(words).map(|(hour, minute)| vec![format!("{hour:02}:{minute:02}")]),
        "day" => days(words),
        "date" => date(words).map(|(month, day)| vec![format!("{month:02}-{day:02}")]),
        _ => None,
    }
}

/// Hour and minute of "17:30", "5:30 pm", "5pm", "17.30", "9" and "noon".
pub fn time(words: &str) -> Option<(i64, i64)> {
    let words: String = words.to_lowercase().split_whitespace().collect();
    match words.as_str() {
        "noon" | "midday" => return Some((12, 0)),
        "midnight" => return Some((0, 0)),
        _ => {}
    }
    let without = |ends: [&str; 3]| ends.iter().find_map(|end| words.strip_suffix(end));
    let (clock, half) = match (without(["am", "a.m.", "a.m"]), without(["pm", "p.m.", "p.m"])) {
        (Some(clock), _) => (clock, Some(0)),
        (_, Some(clock)) => (clock, Some(12)),
        _ => (words.as_str(), None),
    };
    let mut parts = clock.split([':', '.', 'h']);
    let hour: i64 = parts.next()?.parse().ok()?;
    let minute: i64 = match parts.next() {
        None | Some("") => 0,
        Some(minute) => minute.parse().ok()?,
    };
    let hour = match half {
        None => hour,
        Some(half) => (1..=12).contains(&hour).then_some(hour % 12 + half)?,
    };
    (parts.next().is_none() && (0..24).contains(&hour) && (0..60).contains(&minute)).then_some((hour, minute))
}

/// "fri" and "Fridays" are "Friday", "weekdays" are five days.
fn days(words: &str) -> Option<Vec<String>> {
    let word = words.trim().to_lowercase();
    let from = |first: usize, many: usize| Some((first..first + many).map(|day| DAYS[day % 7].to_string()).collect());
    match word.trim_end_matches(['s', '.']) {
        "weekday" | "workday" => from(1, 5),
        "weekend" => from(6, 2),
        word if word.chars().count() > 2 => from(DAYS.iter().position(|day| day.to_lowercase().starts_with(word))?, 1),
        _ => None,
    }
}

/// Month and day of "April 17", "17th of Apr", "4/17" and "2026-04-17". A year says nothing: a date comes every year.
fn date(words: &str) -> Option<(usize, u32)> {
    let words = words.to_lowercase();
    let (mut month, mut numbers) = (None, Vec::new());
    for part in words.split(|c: char| !c.is_alphanumeric()).filter(|part| !matches!(*part, "" | "of" | "the")) {
        match part.trim_end_matches(char::is_alphabetic).parse::<u32>() {
            Ok(number) => numbers.push(number),
            _ if part.chars().count() < 3 => return None,
            _ => month = Some(MONTHS.iter().position(|(name, _)| name.starts_with(part))? + 1),
        }
    }
    numbers.retain(|number| *number < 100);
    let (month, day) = match (month, numbers.as_slice()) {
        (Some(month), [day]) => (month, *day),
        // In numbers the month comes first, unless there is no such month.
        (None, [day, month]) if *day > 12 => (*month as usize, *day),
        (None, [month, day]) => (*month as usize, *day),
        _ => return None,
    };
    let (_, long) = MONTHS.get(month.checked_sub(1)?)?;
    (1..=*long).contains(&day).then_some((month, day))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_time_is_read_however_somebody_writes_it() {
        for (words, is) in [
            ("17:30", "17:30"), ("7:5", "07:05"), ("5:30 pm", "17:30"), ("5:30PM", "17:30"), ("5 p.m.", "17:00"), ("5pm", "17:00"), ("12 am", "00:00"), ("12:15 pm", "12:15"),
            ("17.30", "17:30"), ("17h", "17:00"), ("17h30", "17:30"), ("9", "09:00"), (" Noon ", "12:00"), ("midnight", "00:00"),
        ] {
            assert_eq!(kept("time", &json!(words)), (json!(is), vec![]), "{words}");
        }
        for words in ["quarter past", "25:00", "13 pm", "0 am", "9:75", "17:30:15", "home", ""] {
            assert_eq!(kept("time", &json!(words)), (json!(words), vec![words.to_string()]), "{words}");
        }
    }

    #[test]
    fn a_day_and_a_date_are_read_too() {
        for (words, is) in [("friday", json!("Friday")), ("Fri", json!("Friday")), ("Thurs.", json!("Thursday")), ("Tuesdays", json!("Tuesday")), ("weekend", json!(["Saturday", "Sunday"]))] {
            assert_eq!(kept("day", &json!(words)).0, is, "{words}");
        }
        assert_eq!(kept("day", &json!(["weekdays", "sat"])).0, json!(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]));
        for words in ["04-17", "April 17", "17 April", "Apr 17th", "the 17th of April", "4/17", "17.4.", "2026-04-17", "April 17, 1990"] {
            assert_eq!(kept("date", &json!(words)).0, "04-17", "{words}");
        }
        assert_eq!(kept("date", &json!("feb 29")).0, "02-29");
        for words in ["April", "17", "April 31", "13/13", "Mayday 1", "someday", "a 4 17"] {
            assert_eq!(kept("date", &json!(words)).1, [words], "{words}");
        }
        // A blank is filled in later, and a side that is open stays open.
        assert_eq!(kept("date", &json!("{day}")), (json!("{day}"), vec![]));
        assert_eq!(kept("time", &json!(["5 pm", null, "{alarm}"])), (json!(["17:00", null, "{alarm}"]), vec![]));
    }
}
