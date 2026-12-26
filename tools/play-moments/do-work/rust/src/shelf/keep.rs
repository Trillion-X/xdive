//! What the shelf remembers over a restart: switches, counts, heard ids, friends and what still waits.
//! Not the rows: the app gives those again.

use std::collections::VecDeque;

use serde_json::{json, Map, Value};

use super::friend::Friend;
use super::{After, Held, Memory, Moment, Shelf};

const SHAPE: u64 = 1;

impl Shelf {
    pub fn keep(&self) -> Value {
        let rows: Map<String, Value> = self.memory.iter().filter(|(_, row)| row.on.is_some() || row.last.is_some() || row.seen.iter().any(|&seen| seen > 0) || row.totals.iter().any(Option::is_some))
            .map(|(id, row)| (id.clone(), json!({"on": row.on, "by": row.by, "last": row.last, "plays": row.plays, "ever": row.ever, "seen": row.seen, "totals": row.totals})))
            .collect();
        let friends: Map<String, Value> = self.friends.iter()
            .map(|(key, friend)| (key.clone(), json!({"presses": friend.presses, "plays": friend.plays, "screen": friend.screen, "seen": friend.seen})))
            .collect();
        // As words: a page reads big numbers wrong.
        let heard: Vec<String> = self.heard.iter().map(|mark| format!("{mark:x}")).collect();
        let held: Vec<Value> = self.held.iter().map(keep_held).collect();
        json!({
            "shape": SHAPE,
            "now": (self.now != i64::MIN).then_some(self.now),
            "rows": rows,
            "heard": heard,
            "friends": friends,
            "friend_sounds": self.friend_sounds,
            "screen_until": (self.screen_until != i64::MIN).then_some(self.screen_until),
            "starts": self.starts,
            "held": held,
        })
    }

    /// False when there is something there that is not what `keep` writes. Then nothing of it is taken.
    pub(super) fn take_back(&mut self, kept: &Value) -> bool {
        if kept.is_null() {
            return true;
        }
        if kept["shape"].as_u64() != Some(SHAPE) || !kept["rows"].is_object() {
            return false;
        }
        self.now = kept["now"].as_i64().unwrap_or(i64::MIN);
        for (id, row) in kept["rows"].as_object().into_iter().flatten() {
            let memory = Memory {
                on: row["on"].as_bool(),
                by: row["by"].as_str().unwrap_or_default().into(),
                last: row["last"].as_i64(),
                plays: times(&row["plays"]),
                ever: row["ever"].as_u64().unwrap_or(0),
                seen: row["seen"].as_array().into_iter().flatten().map(|seen| seen.as_u64().unwrap_or(0)).collect(),
                totals: row["totals"].as_array().into_iter().flatten().map(Value::as_f64).collect(),
            };
            self.memory.insert(id.clone(), memory);
        }
        for mark in kept["heard"].as_array().into_iter().flatten().filter_map(|mark| u64::from_str_radix(mark.as_str()?, 16).ok()) {
            if self.heard_set.insert(mark) {
                self.heard.push_back(mark);
            }
        }
        for (key, friend) in kept["friends"].as_object().into_iter().flatten() {
            let friend = Friend { presses: times(&friend["presses"]), plays: friend["plays"].as_u64().unwrap_or(0), screen: friend["screen"].as_i64(), seen: friend["seen"].as_i64().unwrap_or(0) };
            self.friends.insert(key.clone(), friend);
        }
        self.friend_sounds = times(&kept["friend_sounds"]);
        self.screen_until = kept["screen_until"].as_i64().unwrap_or(i64::MIN);
        self.starts = times(&kept["starts"]);
        for held in kept["held"].as_array().into_iter().flatten() {
            if let Some(mut held) = read_held(held) {
                held.seq = self.next_seq();
                self.held.push(held);
            }
        }
        true
    }
}

fn times(list: &Value) -> VecDeque<i64> {
    list.as_array().into_iter().flatten().filter_map(Value::as_i64).collect()
}

fn words(list: &Value) -> Vec<String> {
    list.as_array().into_iter().flatten().filter_map(|word| word.as_str().map(str::to_string)).collect()
}

fn keep_held(held: &Held) -> Value {
    let (after, until) = match held.after {
        After::Gather(at) => ("gather", at),
        After::Time(at) => ("time", at),
        After::Line(size) => ("line", i64::from(size)),
        After::Quiet => ("quiet", 0),
        After::Typing => ("typing", 0),
    };
    let moment = &held.moment;
    json!({
        "row": held.row, "from": held.from, "theirs": held.theirs, "allowed": held.allowed, "after": after, "until": until,
        "on": moment.on, "id": moment.id, "own": moment.own, "facts": moment.facts, "chain": moment.chain,
        "times": moment.times, "names": moment.names, "differ": moment.differ, "many": moment.many,
    })
}

fn read_held(held: &Value) -> Option<Held> {
    let until = held["until"].as_i64().unwrap_or(0);
    let after = match held["after"].as_str()? {
        "gather" => After::Gather(until),
        "time" => After::Time(until),
        "line" => After::Line(until.clamp(1, 9) as u8),
        "quiet" => After::Quiet,
        "typing" => After::Typing,
        _ => return None,
    };
    let moment = Moment {
        on: held["on"].as_str()?.into(),
        id: held["id"].as_str().map(str::to_string),
        own: held["own"].as_bool().unwrap_or(false),
        facts: held["facts"].as_object().cloned().unwrap_or_default(),
        chain: words(&held["chain"]),
        times: held["times"].as_u64().unwrap_or(1) as u32,
        names: words(&held["names"]),
        differ: words(&held["differ"]),
        many: Some(held["many"].clone()).filter(|many| !many.is_null()),
        test: false,
    };
    let from = held["from"].as_str().map(str::to_string);
    let theirs = from.is_some().then(|| held["theirs"].clone());
    Some(Held { row: held["row"].as_str()?.into(), from, theirs, allowed: words(&held["allowed"]), after, moment, seq: 0 })
}
