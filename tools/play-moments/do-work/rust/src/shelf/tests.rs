//! Plays `test/shelf-cases.json` against the shelf, the same file a page plays in WebAssembly. Then the storm.

use std::path::Path;
use std::time::Instant;

use serde_json::{json, Map, Value};

use super::Shelf;
use crate::data::{tests::written, Data};

const CASES: &str = include_str!("../../../../test/shelf-cases.json");

struct Table {
    data: Data,
    shelf: Shelf,
    /// What was put on the shelf, to give again after a restart as an app does.
    put: Vec<Value>,
}

impl Table {
    fn new(more: &Value) -> Table {
        let mut data = written();
        data.add(more);
        let shelf = Shelf::open(&data, &Value::Null).0;
        Table { data, shelf, put: Vec::new() }
    }

    fn ask(&mut self, what: &str, ask: Value) -> Value {
        self.shelf.ask(&self.data, what, &ask)
    }

    fn put(&mut self, row: &Value, on: Option<bool>) -> Value {
        self.put.push(row.clone());
        self.ask("shelf_put", json!({"row": row, "on": on}))
    }

    /// The app closes and opens again: the kept text comes back and the rows are put again, without a switch.
    fn restart(&mut self, kept: Option<Value>) -> Vec<Value> {
        let kept = kept.unwrap_or_else(|| serde_json::from_str(&self.shelf.keep().to_string()).unwrap());
        let (shelf, problems) = Shelf::open(&self.data, &kept);
        self.shelf = shelf;
        for row in self.put.clone() {
            self.ask("shelf_put", json!({"row": row}));
        }
        problems
    }
}

/// Every field named in `wanted` must be so. A list must be as long as said. `null` means not there.
fn like(wanted: &Value, got: &Value) -> bool {
    match (wanted, got) {
        (Value::Object(wanted), Value::Object(got)) => wanted.iter().all(|(name, wanted)| like(wanted, got.get(name).unwrap_or(&Value::Null))),
        (Value::Array(wanted), Value::Array(got)) => wanted.len() == got.len() && wanted.iter().zip(got).all(|(wanted, got)| like(wanted, got)),
        (Value::Number(wanted), Value::Number(got)) => (wanted.as_f64().unwrap() - got.as_f64().unwrap()).abs() < 1e-9,
        (wanted, got) => wanted == got,
    }
}

#[test]
fn the_cases() {
    let file: Value = serde_json::from_str(CASES).expect("shelf-cases.json is JSON");
    let named = |row: &Value| match row.as_str() {
        Some(id) => {
            let mut row = file["rows"][id].clone();
            assert!(row.is_object(), "there is no row called {id}");
            row["id"] = json!(id);
            row
        }
        None => row.clone(),
    };
    let mut failed = Vec::new();
    for case in file["cases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let mut table = Table::new(&case["data"]);
        let mut now = 0.0;
        for row in case["rows"].as_array().into_iter().flatten() {
            table.put(&named(row), None);
        }
        for (step, one) in case["steps"].as_array().unwrap().iter().enumerate() {
            now = one["now"].as_f64().unwrap_or(now);
            let state = one.get("state").cloned().unwrap_or(Value::Null);
            for _ in 1..one["times"].as_u64().unwrap_or(1) {
                table.ask("shelf_hear", json!({"event": one["hear"], "own": one["own"], "now": now, "state": state}));
            }
            let mut got = if let Some(row) = one.get("put") {
                table.put(&named(row), one["on"].as_bool())["problems"].clone()
            } else if let Some(event) = one.get("hear") {
                table.ask("shelf_hear", json!({"event": event, "own": one["own"], "now": now, "state": state}))
            } else if one.get("due").is_some() {
                table.ask("shelf_due", json!({"now": now, "state": state}))
            } else if let Some(id) = one.get("done") {
                table.ask("shelf_done", json!({"id": id, "now": now, "state": state}))
            } else if let Some(row) = one.get("may") {
                table.ask("shelf_may", json!({"row": named(row), "from": one["from"], "allowed": one["allowed"], "now": now, "state": state}))
            } else if let Some(gone) = one.get("drop") {
                table.ask("shelf_drop", gone.clone())
            } else if one.get("restart").is_some() {
                json!(table.restart(one.get("kept").cloned()))
            } else {
                panic!("{name}, step {}: nothing to do", step + 1)
            };
            let Some(wanted) = one.get("expect") else { continue };
            // A list asks about the answers, anything else about the whole reply.
            if wanted.is_array() {
                if let Some(answers) = got.get("answers") {
                    got = answers.clone();
                }
            }
            if !like(wanted, &got) {
                failed.push(format!("{name}, step {}:\n   wanted {wanted}\n   got    {got}", step + 1));
                break;
            }
        }
    }
    assert!(failed.is_empty(), "{} of the cases:\n{}", failed.len(), failed.join("\n"));
}

fn row(id: String, how: Value) -> Value {
    json!({"id": id, "words": "Something lands.", "when": [{"on": "sale"}], "do": [{"play": "picture:🌮"}, {"play": "sound:pop"}], "how": how})
}

/// Every row of every pack goes on the shelf, every event is tried as its row says, and a friend sends each row.
#[test]
fn every_row_of_every_pack() {
    let mut table = Table::new(&Value::Null);
    let folder = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../read-data/packs");
    let mut rows = Vec::new();
    for file in std::fs::read_dir(folder).unwrap().flatten() {
        let pack: Value = serde_json::from_str(&std::fs::read_to_string(file.path()).unwrap()).unwrap_or_else(|why| panic!("{}: {why}", file.path().display()));
        for (id, row) in pack["rows"].as_object().into_iter().flatten() {
            let mut row = row.clone();
            row["id"] = json!(id);
            rows.push(row);
        }
    }
    let mut moments = Map::new();
    for row in &rows {
        moments.insert(row["id"].as_str().unwrap().into(), row.clone());
    }
    table.data.add(&json!({"moments": moments}));
    let refused: Vec<String> = rows.iter().filter(|row| {
        let answer = table.ask("shelf_put", json!({"row": row, "on": true}));
        answer["problems"].as_array().unwrap().iter().any(|problem| problem["stops"] == true)
    }).map(|row| row["id"].to_string()).collect();
    let events = table.data.table("events").cloned().unwrap();
    let (mut heard, mut kinds) = (0, Map::new());
    for (at, (word, event)) in events.iter().enumerate() {
        let Some(mut tried) = event.get("try").cloned() else { continue };
        tried["on"] = json!(word);
        for answer in table.ask("shelf_hear", json!({"event": tried, "now": at as f64 * 100_000.0}))["answers"].as_array().unwrap() {
            heard += 1;
            let kind = answer["answer"].as_str().unwrap().to_string();
            let so_far = kinds.get(&kind).and_then(Value::as_u64).unwrap_or(0);
            kinds.insert(kind, json!(so_far + 1));
        }
    }
    let yeses: Vec<String> = table.data.table("actions").unwrap().keys().cloned().collect();
    println!("{} rows in the packs, {} can't be saved {refused:?}; every event tried: {heard} answers {kinds:?}", rows.len(), refused.len());
    let mut now = 1e9;
    for allowed in yeses.iter().map(|yes| vec![yes.clone()]).chain([yeses.clone()]) {
        let (mut play, mut smaller, mut no, mut later) = (0, 0, 0, 0);
        for (at, row) in rows.iter().enumerate() {
            now += 700_000.0;
            let answer = table.ask("shelf_may", json!({"row": row, "from": format!("f{at}"), "allowed": allowed, "now": now}));
            match answer["answer"].as_str().unwrap() {
                "play" => play += 1,
                "smaller" | "words" => smaller += 1,
                "later" => later += 1,
                _ => no += 1,
            }
        }
        let with = if allowed.len() == 1 { allowed[0].clone() } else { "every yes".into() };
        println!("  a friend with {with}: {play} as they are, {smaller} made to fit, {later} later, {no} not at all");
    }
    assert!(refused.is_empty(), "{refused:?}");
}

/// 10,000 events in a minute from 200 people.
#[test]
fn a_storm_stays_inside_the_limits() {
    let mut table = Table::new(&Value::Null);
    table.put(&row("plain".into(), json!({})), None);
    table.put(&row("often".into(), json!({"rest": 0, "most": {"times": 1000, "per": "hour"}})), None);
    table.put(&row("gathers".into(), json!({"gather": 5000, "rest": 0})), None);
    table.put(&row("lined".into(), json!({"line": 5, "rest": 0, "most": {"times": 1000, "per": "hour"}})), None);
    let (mut plays, mut noes, mut waits, mut names) = (Map::new(), 0usize, 0usize, 0usize);
    let mut count = |answers: Value, plays: &mut Map<String, Value>| {
        for answer in answers["answers"].as_array().unwrap() {
            match answer["answer"].as_str().unwrap() {
                "play" => {
                    let id = answer["row"].as_str().unwrap().to_string();
                    let so_far = plays.get(&id).and_then(Value::as_u64).unwrap_or(0);
                    plays.insert(id, json!(so_far + 1));
                    names = names.max(answer["event"]["name"].as_array().map_or(1, Vec::len));
                }
                "no" => noes += 1,
                _ => waits += 1,
            }
        }
    };
    let started = Instant::now();
    for at in 0..10_000u32 {
        let now = f64::from(at) * 6.0;
        let event = json!({"on": "sale", "id": format!("e{at}"), "name": format!("Person {}", at % 200), "amount": 1, "shown": "$1"});
        count(table.ask("shelf_hear", json!({"event": event, "now": now})), &mut plays);
        // Every moment from the line says it is done two seconds later.
        if at % 333 == 0 {
            count(table.ask("shelf_done", json!({"id": "lined", "now": now})), &mut plays);
        }
    }
    let took = started.elapsed();
    let total: u64 = plays.values().filter_map(Value::as_u64).sum();
    println!("storm: {total} plays {plays:?}, {noes} no, {waits} waiting, most names in one {names}, {:.1?} for 10,000 events", took);
    assert!(plays["plain"].as_u64().unwrap() <= 15, "rest holds a plain row to one in four seconds");
    assert!(plays["gathers"].as_u64().unwrap() <= 13, "a row that gathers five seconds starts once for each");
    assert!(plays["lined"].as_u64().unwrap() <= 32, "the line plays one at a time: one for each done it is told");
    // 20 starts in any ten seconds, plus what gathered and the line let go.
    assert!(total <= 150, "{total}");
    assert!(names >= 100, "a gathered one names many people: {names}");
}

/// 200 friends pressing 10,000 times in a minute.
#[test]
fn a_storm_of_friends_stays_inside_the_limits() {
    let mut table = Table::new(&Value::Null);
    let sent = json!({"id": "hello", "words": "Hello.", "do": [{"play": "picture:🌮", "with": {"size": 0.1}}, {"play": "sound:pop"}]});
    let (mut landed, mut joined, mut loud) = (0, 0, 0);
    let mut count = |answer: &Value| {
        if answer["friend"] == "landed" {
            landed += 1;
            joined += u64::from(answer["times"].as_u64().is_some());
            let row = if answer["answer"] == "smaller" { &answer["row"] } else { &answer["moment"] };
            loud += u32::from(row["how"]["loud"].as_f64().is_some_and(|loud| loud > 0.0));
        }
    };
    for at in 0..10_000u32 {
        let now = f64::from(at) * 6.0;
        count(&table.ask("shelf_may", json!({"row": sent, "from": format!("friend {}", at % 200), "allowed": ["send-moment"], "now": now})));
        if at % 100 == 0 {
            table.ask("shelf_due", json!({"now": now}))["answers"].as_array().unwrap().iter().for_each(&mut count);
        }
    }
    for step in 1..200u32 {
        table.ask("shelf_due", json!({"now": 60_000 + step * 1000}))["answers"].as_array().unwrap().iter().for_each(&mut count);
    }
    println!("friends: {landed} landed of 10,000 presses from 200, {joined} of them many in one, {loud} with sound");
    assert!(landed <= 200 * 3 + 100, "at most three from each, then they join: {landed}");
    assert!(loud <= 6 + 6, "six sounds nobody asked for in ten minutes: {loud}");
}

/// The time for one event with 1,000 rows switched on.
#[test]
fn a_thousand_rows() {
    let mut table = Table::new(&Value::Null);
    let started = Instant::now();
    for at in 0..1000 {
        let mut one = row(format!("row-{at}"), json!({}));
        // Most rows wait for something else, a few take the event.
        one["when"] = if at % 100 == 0 { json!([{"on": "sale", "if": {"amount": [1, null]}}]) } else { json!([{"on": format!("word-{}", at % 50)}]) };
        table.put(&one, None);
    }
    println!("1,000 rows put on the shelf in {:.1?}", started.elapsed());
    let time = |table: &mut Table, event: &str, each: f64| {
        let started = Instant::now();
        for at in 0..200u32 {
            let ask = json!({"event": {"on": event, "id": format!("{event}{at}"), "name": "Juno", "amount": 5}, "now": each + f64::from(at) * 20_000.0});
            table.ask("shelf_hear", ask);
        }
        started.elapsed() / 200
    };
    let nobody = time(&mut table, "nothing-listens", 0.0);
    let ten = time(&mut table, "sale", 5_000_000.0);
    let twenty = time(&mut table, "word-7", 20_000_000.0);
    let started = Instant::now();
    let kept = table.shelf.keep().to_string();
    println!("one event: {nobody:.1?} when nothing listens, {ten:.1?} when 10 rows take it, {twenty:.1?} when 20 do. keep: {} bytes in {:.1?}", kept.len(), started.elapsed());
}
