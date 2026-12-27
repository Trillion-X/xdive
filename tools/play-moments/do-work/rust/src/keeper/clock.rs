//! Times of the day where the person is, and birthdays. It says when the next one is due, so nobody has to look every second.

use std::collections::BTreeSet;

use serde_json::{json, Map, Value};

use super::Now;
use crate::fill::in_words;
use crate::times::{self, DAYS};

pub const AN_HOUR: i64 = 3_600_000;
const A_MINUTE: i64 = 60_000;
const A_DAY: i64 = 24 * AN_HOUR;
/// A sleeping computer stops the count of a sleeping thread too, so with a time to wait for it looks this often.
const LOOKS_AGAIN: i64 = A_MINUTE;
/// After this long, a time of the day is over.
const LATE: i64 = 15 * A_MINUTE;
pub const BIRTHDAY: &str = "birthday";
/// A trigger that names only a day means the morning.
const MORNING: &str = "09:00";

pub struct Clock {
    /// Until when everything that was due has been told.
    pub looked: i64,
    /// Hour and minute.
    times: BTreeSet<(i64, i64)>,
    /// The date, hour and minute, and whose it is.
    birthdays: BTreeSet<(String, (i64, i64), String)>,
}

/// Does the clock bring this?
pub fn brings(trigger: &Value) -> bool {
    trigger["on"] == "time" || trigger["on"] == BIRTHDAY
}

/// Blanks were just filled in, so its time and day are read once more. One with no time of its own gets one.
pub fn settle(trigger: &mut Value) {
    if !trigger["if"].is_object() {
        trigger["if"] = json!({});
    }
    if trigger["if"]["at"].is_null() && trigger["on"] == "time" {
        trigger["if"]["at"] = json!(MORNING);
    }
    for (fact, kind) in [("at", "time"), ("day", "day"), ("date", "date")] {
        if let Some(said) = trigger["if"].get_mut(fact).filter(|said| !said.is_null()) {
            *said = times::kept(kind, said).0;
        }
    }
}

impl Clock {
    pub fn new(looked: i64) -> Clock {
        Clock { looked, times: BTreeSet::new(), birthdays: BTreeSet::new() }
    }

    pub fn set<'a>(&mut self, triggers: impl Iterator<Item = &'a Value>) {
        self.times.clear();
        self.birthdays.clear();
        for trigger in triggers {
            let mut trigger = trigger.clone();
            settle(&mut trigger);
            let each = |fact: &str| -> Vec<String> {
                let want = &trigger["if"][fact];
                want.as_array().map_or_else(|| vec![in_words(want)], |several| several.iter().map(in_words).collect())
            };
            let times = each("at").into_iter().filter_map(|at| times::time(&at));
            if trigger["on"] == "time" {
                self.times.extend(times);
                continue;
            }
            let Some(at) = times.min().or_else(|| times::time(MORNING)) else { continue };
            for date in each("date").into_iter().filter(|date| !date.is_empty()) {
                self.birthdays.extend(each("name").into_iter().map(|name| (date.clone(), at, name)));
            }
        }
    }

    /// The events since the last look, oldest first, and whether each is long over.
    pub fn due(&mut self, now: Now) -> Vec<(Map<String, Value>, bool)> {
        // Of a long absence only the last day counts. A clock that was set back starts from here.
        let from = if self.looked > now.ms { now.ms } else { self.looked.max(now.ms - A_DAY) };
        self.looked = now.ms;
        let mut due: Vec<(i64, Map<String, Value>, bool)> = Vec::new();
        for days in [-1, 0] {
            let mut happens = |on: &str, (hour, minute): (i64, i64), birthday: Option<(&String, &String)>| {
                let at = on_day(now, days, hour, minute);
                let day = day_of(Now { ms: at, ..now });
                if !(from < at && at <= now.ms) || birthday.is_some_and(|(date, _)| !is_on(date, day)) {
                    return;
                }
                let mut event = facts(Now { ms: at, ..now });
                let at_words = format!("{hour:02}:{minute:02}");
                // When the clocks go back, half past one comes twice and counts once.
                let mut id = format!("{on}:{}-{}:{at_words}", date_of(day).0, in_words(&event["date"]));
                if let Some((date, name)) = birthday {
                    event.insert("date".into(), json!(date));
                    if !name.is_empty() {
                        event.insert("name".into(), json!(name));
                        id = format!("{id}:{name}");
                    }
                }
                event.extend([("on", json!(on)), ("at", json!(at_words)), ("id", json!(id))].map(|(name, value)| (name.to_string(), value)));
                // A birthday lasts all day.
                let late = if birthday.is_some() { day_of(now) != day } else { now.ms - at > LATE };
                due.push((at, event, late));
            };
            self.times.iter().for_each(|time| happens("time", *time, None));
            self.birthdays.iter().for_each(|(date, time, name)| happens(BIRTHDAY, *time, Some((date, name))));
        }
        due.sort_by_key(|(at, ..)| *at);
        due.into_iter().map(|(_, event, late)| (event, late)).collect()
    }

    pub fn next(&self, now: Now) -> Option<i64> {
        let times = self.times.iter().chain(self.birthdays.iter().map(|(_, time, _)| time));
        let next = times.flat_map(|&(hour, minute)| [0, 1].map(|day| on_day(now, day, hour, minute))).filter(|&at| at > now.ms).min()?;
        Some(next.min(now.ms + LOOKS_AGAIN))
    }
}

/// Is it this date? Who was born on February 29 has their day on the 28th in the years without one.
fn is_on(date: &str, day: i64) -> bool {
    let named = |day: i64| {
        let (_, month, date) = date_of(day);
        format!("{month:02}-{date:02}")
    };
    named(day) == date || (date == "02-29" && named(day) == "02-28" && named(day + 1) == "03-01")
}

/// What is true of everything that happens now: the hour, from 0 to 23, the day of the week and the date.
pub fn facts(now: Now) -> Map<String, Value> {
    let day = day_of(now);
    let (_, month, date) = date_of(day);
    let hour = (now.ms + now.ahead * A_MINUTE).rem_euclid(A_DAY) / AN_HOUR;
    // The first of January 1970 was a Thursday.
    let weekday = DAYS[(day + 4).rem_euclid(7) as usize];
    [("hour", json!(hour)), ("day", json!(weekday)), ("date", json!(format!("{month:02}-{date:02}")))].map(|(name, value)| (name.to_string(), value)).into_iter().collect()
}

/// Which day it is where the person is, counted from the first of January 1970.
fn day_of(now: Now) -> i64 {
    (now.ms + now.ahead * A_MINUTE).div_euclid(A_DAY)
}

/// This time of the day, so many days from today, in milliseconds since 1970. When the clocks change in between, the next
/// look has the new `ahead`, and it looks every minute.
fn on_day(now: Now, days: i64, hour: i64, minute: i64) -> i64 {
    (day_of(now) + days) * A_DAY + hour * AN_HOUR + (minute - now.ahead) * A_MINUTE
}

/// Year, month and day of a day counted from 1970. The years are counted from March, so a leap day comes last.
fn date_of(day: i64) -> (i64, i64, i64) {
    let day = day + 719_468;
    let of_era = day.rem_euclid(146_097);
    let year = (of_era - of_era / 1_460 + of_era / 36_524 - of_era / 146_096) / 365;
    let of_year = of_era - (365 * year + year / 4 - year / 100);
    let month = (5 * of_year + 2) / 153;
    let date = of_year - (153 * month + 2) / 5 + 1;
    let month = if month < 10 { month + 3 } else { month - 9 };
    (year + day.div_euclid(146_097) * 400 + i64::from(month <= 2), month, date)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Six hours behind UTC, as in Chicago in winter.
    const AHEAD: i64 = -360;

    fn at(ms: i64) -> Now {
        Now { ms, ahead: AHEAD }
    }

    #[test]
    fn a_time_comes_once_and_a_long_night_is_late() {
        let evening = on_day(at(1_798_000_000_000), 0, 21, 59);
        let mut clock = Clock::new(evening);
        clock.set([json!({ "on": "time", "if": { "at": "22:00" } }), json!({ "on": "time", "if": { "at": "7:00" } }), json!({ "on": "time", "if": { "at": "quarter past" } })].iter());
        assert_eq!(clock.next(at(evening)), Some(evening + 60_000));
        assert!(clock.due(at(evening + 59_000)).is_empty());
        let due = clock.due(at(evening + 61_000));
        assert_eq!((due.len(), due[0].0["at"].as_str(), due[0].1), (1, Some("22:00"), false));
        assert!(clock.due(at(evening + 62_000)).is_empty(), "once");
        assert_eq!(clock.next(at(evening + 62_000)), Some(evening + 62_000 + LOOKS_AGAIN), "it looks again, because the computer may sleep");
        // The computer slept until ten to nine.
        let due = clock.due(at(on_day(at(evening), 1, 8, 50)));
        assert_eq!((due.len(), due[0].0["at"].as_str(), due[0].1), (1, Some("07:00"), true));
        // A year later only the last day counts.
        assert_eq!(clock.due(at(on_day(at(evening), 365, 12, 0))).len(), 2);
    }

    #[test]
    fn a_day_has_its_name_and_date_where_the_person_is() {
        // 05:30 UTC on Friday, December 25, 2026 is still Thursday evening in Chicago and long Friday in Kolkata.
        let ms = 1_798_176_600_000;
        for (ahead, at, day, date) in [(-360, "23:30", "Thursday", "12-24"), (330, "11:00", "Friday", "12-25"), (0, "05:30", "Friday", "12-25")] {
            let mut clock = Clock::new(ms - 1);
            clock.set([json!({ "on": "time", "if": { "at": at } })].iter());
            let due = clock.due(Now { ms, ahead });
            assert_eq!((due.len(), &due[0].0["day"], &due[0].0["date"], &due[0].0["id"]), (1, &json!(day), &json!(date), &json!(format!("time:2026-{date}:{at}"))));
            let hour: i64 = at[..2].parse().unwrap();
            assert_eq!(Value::Object(facts(Now { ms, ahead })), json!({ "hour": hour, "day": day, "date": date }));
        }
        for (day, date) in [(0, (1970, 1, 1)), (-1, (1969, 12, 31)), (11_016, (2000, 2, 29)), (20_878, (2027, 3, 1)), (47_540, (2100, 2, 28)), (47_541, (2100, 3, 1))] {
            assert_eq!(date_of(day), date, "{day}");
        }
    }

    #[test]
    fn a_birthday_comes_once_a_year_and_lasts_all_day() {
        let birthday = |name: &str, date: &str| json!({ "on": "birthday", "if": { "name": name, "date": date } });
        let mut clock = Clock::new(0);
        // The first look of a day, at this time, after a night. The days are counted from 1970.
        let on = |day: i64, hour: i64| on_day(at(0), day - day_of(at(0)), hour, 0);
        let due = |clock: &mut Clock, day: i64, hour: i64| {
            clock.looked = on(day, 1);
            clock.due(at(on(day, hour)))
        };
        clock.set([birthday("Juno", "April 17"), birthday("Pax", "{day}"), json!({ "on": "birthday" })].iter());
        // April 17, 2027.
        let day = 20_925;
        assert_eq!(date_of(day), (2027, 4, 17));
        assert!(due(&mut clock, day, 8).is_empty() && due(&mut clock, day + 1, 10).is_empty());
        let events = due(&mut clock, day, 14);
        assert_eq!((events.len(), &events[0].0["on"], &events[0].0["name"], &events[0].0["date"], events[0].1), (1, &json!("birthday"), &json!("Juno"), &json!("04-17"), false));
        assert_eq!(events[0].0["id"], "birthday:2027-04-17:09:00:Juno");
        assert!(due(&mut clock, day + 365, 14).is_empty() && due(&mut clock, day + 366, 14).len() == 1, "2028 has one day more");
        // Whoever was born on a leap day isn't forgotten in the other years.
        clock.set([birthday("Leap", "02-29")].iter());
        let leap = |clock: &mut Clock, day: i64| due(clock, day, 9).first().map(|(event, _)| event["date"].clone());
        let (normal, long) = (20_878 - 1, 20_878 + 364);
        assert_eq!((date_of(normal), date_of(long)), ((2027, 2, 28), (2028, 2, 28)));
        assert_eq!([normal, long, long + 1].map(|day| leap(&mut clock, day)), [Some(json!("02-29")), None, Some(json!("02-29"))]);
    }

    #[test]
    fn a_trigger_with_only_a_day_means_the_morning() {
        let mut trigger = json!({ "on": "time", "if": { "date": "12-25" } });
        settle(&mut trigger);
        assert_eq!(trigger["if"], json!({ "date": "12-25", "at": "09:00" }));
        let mut trigger = json!({ "on": "time", "if": { "at": ["7:5", "19:30"] } });
        settle(&mut trigger);
        assert_eq!(trigger["if"]["at"], json!(["07:05", "19:30"]));
    }
}
