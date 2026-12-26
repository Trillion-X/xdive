//! Asks nobody would write, with ones among them that are nearly or fully right.
mod common;

use common::*;
use proptest::prelude::*;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use xdive_hands::{Out, Signed};

/// Every action with its fields, and two that do not exist.
const ACTIONS: [(&str, &[&str]); 12] = [
    ("run", &["program", "args", "folder", "input"]),
    ("terminal", &["program", "args", "folder", "rows", "columns"]),
    ("type", &["ask", "text", "end"]),
    ("resize", &["ask", "rows", "columns"]),
    ("read", &["path", "from", "bytes"]),
    ("write", &["path", "text"]),
    ("write", &["path", "bytes", "sha256"]),
    ("change", &["path", "old", "new"]),
    ("list", &["path"]),
    ("undo", &["undo"]),
    ("Run", &["program"]),
    ("sudo", &["path"]),
];

/// Text that can lead only into the test's own folder, or nowhere.
fn text(place: String) -> impl Strategy<Value = Value> {
    let sep = std::path::MAIN_SEPARATOR;
    let inside = vec!["", "", "file", "new", "folder", "kept", "lost", "a\u{0}b", "ü𝕏"];
    prop_oneof![
        prop::sample::select(inside).prop_map(move |end| if end.is_empty() { json!(place) } else { json!(format!("{place}{sep}{end}")) }),
        "[^/\\\\]{0,12}".prop_map(|text| json!(text)),
        Just(json!("x".repeat(70_000))),
    ]
}

fn anything(place: String) -> impl Strategy<Value = Value> {
    let number = prop_oneof![any::<u64>().prop_map(|n| json!(n)), (0u64..300).prop_map(|n| json!(n)), any::<i64>().prop_map(|n| json!(n)), any::<f64>().prop_map(|n| json!(n))];
    let leaf = prop_oneof![Just(Value::Null), any::<bool>().prop_map(|b| json!(b)), number, text(place)];
    leaf.prop_recursive(3, 16, 4, |inner| {
        prop_oneof![
            prop::collection::vec(inner.clone(), 0..4).prop_map(|list| json!(list)),
            prop::collection::btree_map(".{0,6}", inner, 0..5).prop_map(|map| json!(map)),
        ]
    })
}

fn fitting(field: &str, place: String) -> BoxedStrategy<Value> {
    let sep = std::path::MAIN_SEPARATOR;
    match field {
        "path" | "folder" => prop::sample::select(vec!["file", "new", "folder"]).prop_map(move |end| json!(format!("{place}{sep}{end}"))).boxed(),
        "old" | "text" | "new" | "program" | "sha256" => prop::sample::select(vec!["old", "new", "o", ""]).prop_map(|text| json!(text)).boxed(),
        "input" | "end" => any::<bool>().prop_map(|b| json!(b)).boxed(),
        "args" => Just(json!(["-l"])).boxed(),
        _ => (0u64..300).prop_map(|n| json!(n)).boxed(),
    }
}

fn body(fields: &'static [&'static str], place: String) -> BoxedStrategy<Value> {
    let each: Vec<_> = fields
        .iter()
        .map(|field| prop_oneof![20 => fitting(field, place.clone()).prop_map(Some), 1 => anything(place.clone()).prop_map(Some), 1 => Just(None)])
        .collect();
    let named = each.prop_map(move |values| json!(fields.iter().zip(values).filter_map(|(field, value)| Some((field.to_string(), value?))).collect::<std::collections::BTreeMap<_, _>>()));
    let extra = (named.clone(), ".{0,6}", anything(place.clone())).prop_map(|(mut named, key, value)| { named[key] = value; named });
    prop_oneof![6 => named, 1 => extra, 2 => anything(place)].boxed()
}

#[test]
fn ten_thousand_made_up_asks_break_nothing() {
    // No program can be found by name here.
    let home = Home::with(&[("PATH", "/no/such/folder")], KEPT);
    home.place.put("file", "old");
    std::fs::create_dir(home.place.at("folder")).unwrap();
    let place = home.place.0.to_str().unwrap().to_string();
    let known = prop::sample::select(ACTIONS.to_vec()).prop_flat_map({
        let place = place.clone();
        move |(name, fields)| (Just(name.to_string()), body(fields, place.clone()).prop_map(|body| body.to_string()))
    });
    let odd = (".{0,20}", prop_oneof![anything(place).prop_map(|body| body.to_string()), ".{0,40}", "[\\[{\"]{0,300}"]);
    // Most count up as a page does. The rest is one that was used before.
    let number = prop_oneof![97 => Just(None), 2 => (0u64..2_000).prop_map(Some), 1 => Just(Some(5))];
    let (count, did) = (AtomicU64::new(0), AtomicU64::new(0));
    let mut runner = proptest::test_runner::TestRunner::new(ProptestConfig { cases: 10_000, failure_persistence: None, ..ProptestConfig::default() });
    runner
        .run(&(prop_oneof![9 => known, 1 => odd], number, prop_oneof![9 => Just("sam"), 1 => Just("kim")]), |((name, body), number, guest)| {
            count.fetch_add(1, SeqCst);
            let answer = home.door.ask(Signed { number: number.unwrap_or_else(|| 10_000 + home.next()), body, ..home.signed(guest, 0, &name, Value::Null) });
            // A write may wait for its bytes, and gets the wrong ones. Not for ever, because some promise far too many.
            let fed = (0..10).take_while(|_| home.door.feed(&home.page(guest), answer.number, vec![0; 100]).is_ok()).count();
            if fed == 10 {
                return Ok(());
            }
            match end(answer) {
                Out::Done(_) => { did.fetch_add(1, SeqCst); }
                Out::NoName => prop_assert_eq!(guest, "kim"),
                Out::Refused(why) | Out::Failed(why) => prop_assert!(!why.is_empty() && !why.contains("fault in xDive"), "{why}"),
                other => prop_assert!(false, "{other:?}"),
            }
            Ok(())
        })
        .unwrap();
    println!("{} asks, of which {} could really be done", count.load(SeqCst), did.load(SeqCst));
    assert!(did.load(SeqCst) > 100);
    assert_eq!(home.door.left(), []);
    home.yes("sam");
    done(home.ask("list", json!({"path": home.place.0})));
}
