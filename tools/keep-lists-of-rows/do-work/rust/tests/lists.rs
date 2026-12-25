use keep_lists_of_rows::{order, Ask, Changed, Lists};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::time::Instant;

struct Here {
    lists: Lists,
    file: PathBuf,
    present: Vec<String>,
}

fn file(name: &str) -> PathBuf {
    let folder = std::env::temp_dir().join(format!("keep-lists-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&folder);
    std::fs::create_dir_all(&folder).unwrap();
    folder.join("lists.sqlite")
}

fn unchanged(_: &str) -> Option<String> {
    None
}

fn ais(names: &[&str]) -> Vec<String> {
    names.iter().map(|name| format!("ai:{name}")).collect()
}

impl Here {
    fn new(name: &str, present: &[&str]) -> Here {
        let file = file(name);
        Here { lists: Lists::open(&file).unwrap(), file, present: ais(present) }
    }

    fn try_by(&mut self, by: &str, verb: &str, args: Value) -> Result<Changed, String> {
        let ask = Ask { list: "ais", by, whose: by, present: &self.present, same: &unchanged, label: "AIs", room: None };
        self.lists.change(verb, &args, &ask)
    }

    fn call(&mut self, verb: &str, args: Value) -> Changed {
        self.try_by("You", verb, args).unwrap()
    }

    fn undo(&mut self) -> Changed {
        self.lists.undo(None, None, "You").unwrap()
    }

    /// The list as it reads: `group`, `  A`, with `*` for pinned.
    fn reads(&self) -> Vec<String> {
        self.lists.show("ais", &self.present, &unchanged).iter().map(|row| {
            let name = row["name"].as_str().or_else(|| row["key"].as_str().map(|key| &key[3..])).unwrap_or("group");
            let pin = if row["pinned"] == true { "*" } else { "" };
            format!("{}{name}{pin}", "  ".repeat(row["depth"].as_u64().unwrap() as usize))
        }).collect()
    }

    fn reopen(&mut self) {
        self.lists = Lists::open(&self.file).unwrap();
    }

    fn group(&self, name: &str) -> String {
        let rows = self.lists.show("ais", &self.present, &unchanged);
        rows.iter().find(|row| row["name"] == name).unwrap()["id"].as_str().unwrap().to_string()
    }
}

#[test]
fn order_is_trillions() {
    let cases: Vec<(Option<String>, Option<String>, String)> = serde_json::from_str(include_str!("order-as-trillion.json")).unwrap();
    assert_eq!(cases.len(), 600);
    for (a, b, key) in cases {
        assert_eq!(order::between(a.as_deref(), b.as_deref()).as_deref(), Some(key.as_str()), "between {a:?} and {b:?}");
    }
    let keys = order::many(None, None, 5000).unwrap();
    assert!(keys.windows(2).all(|two| two[0] < two[1]) && keys.iter().all(|key| order::is_key(key)));
    assert!(keys.iter().map(String::len).max().unwrap() <= 4);
    assert_eq!(order::between(Some("V"), Some("V")), None);
}

#[test]
fn who_nobody_placed_reads_after_the_placed_ones_as_before() {
    let mut here = Here::new("unplaced", &["a", "b", "c", "d"]);
    assert_eq!(here.reads(), ["a", "b", "c", "d"]);
    assert!(here.lists.lists().is_empty(), "looking makes nothing");

    // A colour moves nobody.
    here.call("colour", json!({ "row": "ai:c", "colour": "#f00" }));
    assert_eq!(here.reads(), ["a", "b", "c", "d"]);

    let done = here.call("move", json!({ "row": "ai:d", "into": "" }));
    assert_eq!((here.reads(), done.says.as_str()), (vec!["d".to_string(), "a".into(), "b".into(), "c".into()], "You moved 1 AI to the top level"));
    assert_eq!(done.rows.len(), 1, "only the moved one was written");

    // Before and after someone nobody placed: those above get the place they had.
    here.call("move", json!({ "row": "ai:c", "before": "ai:b" }));
    assert_eq!(here.reads(), ["d", "a", "c", "b"]);
    here.call("move", json!({ "row": "ai:d", "after": "ai:b" }));
    assert_eq!(here.reads(), ["a", "c", "b", "d"]);

    // Someone new comes last.
    here.present.insert(0, "ai:e".into());
    assert_eq!(here.reads(), ["a", "c", "b", "d", "e"]);
}

#[test]
fn a_month_away_changes_nothing() {
    let mut here = Here::new("away", &["a", "b", "c"]);
    here.call("group", json!({ "rows": ["ai:c", "ai:a"], "name": "Research" }));
    assert_eq!(here.reads(), ["b", "Research", "  c", "  a"]);
    let row = |here: &Here| here.lists.show("ais", &here.present, &unchanged).into_iter().find(|row| row["key"] == "ai:c").unwrap();
    let before = row(&here);
    here.present = ais(&["b"]);
    here.call("colour", json!({ "row": "ai:b", "colour": "#000" }));
    here.reopen();
    here.present = ais(&["x", "c", "b", "a"]);
    assert_eq!(here.reads(), ["b", "Research", "  c", "  a", "x"]);
    assert_eq!(row(&here), before);
}

#[test]
fn groups_nest_come_apart_and_nothing_goes_round() {
    let mut here = Here::new("groups", &["a", "b", "c", "d"]);
    here.call("group", json!({ "rows": ["ai:b", "ai:c"], "name": "Inner" }));
    assert_eq!(here.reads(), ["a", "Inner", "  b", "  c", "d"]);
    let inner = here.group("Inner");
    here.call("group", json!({ "rows": [inner, "ai:d"], "name": "Outer" }));
    assert_eq!(here.reads(), ["a", "Outer", "  Inner", "    b", "    c", "  d"]);
    let outer = here.group("Outer");

    for wrong in [json!({ "row": outer, "into": inner }), json!({ "row": outer, "into": outer }), json!({ "row": outer, "before": "ai:b" })] {
        assert_eq!(here.try_by("Ada", "move", wrong).unwrap_err(), "A group can't go inside itself.");
    }
    assert_eq!(here.reads(), ["a", "Outer", "  Inner", "    b", "    c", "  d"]);

    // A row with a key can be a parent too.
    here.call("move", json!({ "row": "ai:a", "into": "ai:d" }));
    assert_eq!(here.reads(), ["Outer", "  Inner", "    b", "    c", "  d", "    a"]);

    let apart = here.call("ungroup", json!({ "row": inner }));
    assert_eq!((here.reads(), apart.says.as_str()), (["Outer", "  b", "  c", "  d", "    a"].map(String::from).to_vec(), "You took “Inner” apart"));
    assert_eq!(apart.gone.len(), 1);

    let removed = here.call("remove", json!({ "row": outer }));
    assert_eq!((here.reads(), removed.says.as_str()), (["b", "c", "d", "  a"].map(String::from).to_vec(), "You removed “Outer”"));
    here.undo();
    assert_eq!(here.reads(), ["Outer", "  b", "  c", "  d", "    a"]);
}

#[test]
fn one_call_is_one_step_and_fifty_are_kept() {
    let present: Vec<String> = (0..14).map(|n| format!("a{n}")).collect();
    let mut here = Here::new("steps", &present.iter().map(String::as_str).collect::<Vec<_>>());
    let before = here.reads();
    let keys = ais(&present.iter().map(String::as_str).collect::<Vec<_>>());
    let groups: Vec<Value> = [&keys[0..4], &keys[4..8], &keys[8..11], &keys[11..14]].iter().enumerate()
        .map(|(n, rows)| json!({ "rows": rows, "name": format!("G{n}") })).collect();
    let done = here.try_by("Ada", "group", json!({ "groups": groups })).unwrap();
    assert_eq!(done.says, "Ada put 14 AIs into 4 groups");
    assert_eq!((done.made.len(), here.lists.steps().len(), here.reads().len()), (4, 1, 18));

    // All or nothing.
    assert!(here.try_by("Ada", "group", json!({ "groups": [{ "rows": ["ai:a0"] }, { "rows": ["ai:nobody"] }] })).is_err());
    assert_eq!(here.reads().len(), 18);

    here.reopen();
    assert_eq!(here.reads().len(), 18, "still so after a restart");
    let back = here.undo();
    assert_eq!((here.reads(), back.says.as_str()), (before, "You undid: Ada put 14 AIs into 4 groups"));
    assert!(here.lists.steps().is_empty() && here.lists.lists().is_empty());
    assert_eq!(here.lists.undo(None, None, "You").unwrap_err(), "There is nothing to undo.");

    for n in 0..60 {
        here.call("colour", json!({ "row": "ai:a0", "colour": format!("#{n}") }));
    }
    assert_eq!(here.lists.steps().len(), 50);
}

#[test]
fn several_things_at_once_are_one_step_and_all_or_nothing() {
    let mut here = Here::new("together", &["a", "b", "c", "d"]);
    let present = here.present.clone();
    let mine = Ask { list: "ais", by: "Juno", whose: "chat:juno", present: &present, same: &unchanged, label: "AIs", room: None };
    let arrange = |step: &mut keep_lists_of_rows::Step, last: fn(&str) -> Value| {
        let group = step.run("add", &json!({ "name": "Research" }))?.1.remove(0);
        step.run("move", &json!({ "rows": ["ai:c", "ai:b"], "into": group }))?;
        step.run("pin", &json!({ "row": "ai:d" }))?;
        step.run("move", &last(&group))?;
        Ok((format!("arranged {} rows", step.show().len()), group))
    };

    let refused = here.lists.together(&mine, |step| arrange(step, |_| json!({ "row": "ai:nobody", "into": "" })));
    assert!(refused.is_err());
    assert_eq!(here.reads(), ["a", "b", "c", "d"], "none of it");
    assert!(here.lists.lists().is_empty() && here.lists.steps().is_empty());

    let (done, group) = here.lists.together(&mine, |step| arrange(step, |group| json!({ "row": "ai:a", "into": group }))).unwrap();
    assert_eq!(done.says, "Juno arranged 5 rows");
    assert_eq!(here.reads(), ["d*", "Research", "  c", "  b", "  a"]);
    assert_eq!(here.lists.steps().len(), 1);
    assert!(!group.is_empty());

    here.call("colour", json!({ "row": "ai:a", "colour": "#111" }));
    assert_eq!(here.lists.newest_by("chat:juno", None), done.step, "somebody else did something since");
    assert_eq!(here.lists.newest_by("chat:juno", Some("moments")), None);
    here.lists.undo(done.step, None, "Juno").unwrap();
    assert_eq!(here.reads(), ["a", "b", "c", "d"]);
    assert_eq!(here.lists.newest_by("chat:juno", None), None);
}

#[test]
fn what_changes_nothing_writes_nothing() {
    let mut here = Here::new("nothing", &["a", "b", "c"]);
    for (verb, args) in [
        ("move", json!({ "row": "ai:a", "before": "ai:b" })),
        ("move", json!({ "row": "ai:c", "after": "ai:b" })),
        ("pin", json!({ "row": "ai:a", "pinned": false })),
        ("name", json!({ "row": "ai:a", "name": "" })),
        ("fold", json!({ "row": "ai:a", "folded": false })),
        ("remove", json!({})),
    ] {
        assert!(here.call(verb, args.clone()).is_empty(), "{verb} {args}");
    }
    assert!(here.lists.lists().is_empty() && here.lists.steps().is_empty());

    here.call("group", json!({ "rows": ["ai:a", "ai:b"], "name": "Two" }));
    let group = here.group("Two");
    let other = written(&here.file);
    for (verb, args) in [
        ("move", json!({ "row": "ai:b", "into": group })),
        ("move", json!({ "row": "ai:a", "before": "ai:b" })),
        ("name", json!({ "row": group, "name": "Two" })),
        ("add", json!({ "key": "ai:a" })),
    ] {
        assert!(here.call(verb, args.clone()).is_empty(), "{verb} {args}");
    }
    assert_eq!(written(&here.file), other, "no file was touched");
}

/// The size and time of the database and its log: a write changes one of them.
fn written(file: &std::path::Path) -> Vec<(u64, std::time::SystemTime)> {
    ["", "-wal"].iter().filter_map(|end| std::fs::metadata(format!("{}{end}", file.display())).ok()).map(|m| (m.len(), m.modified().unwrap())).collect()
}

#[test]
fn pins_come_first_and_go_back() {
    let mut here = Here::new("pins", &["a", "b", "c"]);
    here.call("pin", json!({ "row": "ai:c" }));
    assert_eq!(here.reads(), ["c*", "a", "b"]);
    // Dropped next to a pinned row, it is pinned; dropped elsewhere, it isn't.
    here.call("move", json!({ "row": "ai:b", "before": "ai:c" }));
    assert_eq!(here.reads(), ["b*", "c*", "a"]);
    here.call("move", json!({ "row": "ai:b", "after": "ai:a" }));
    assert_eq!(here.reads(), ["c*", "a", "b"]);
    here.call("pin", json!({ "row": "ai:c", "pinned": false }));
    assert_eq!(here.reads(), ["a", "b", "c"]);
}

#[test]
fn two_that_turned_out_to_be_one_are_one_row_in_the_same_place() {
    let mut here = Here::new("merge", &["old", "b", "new", "c"]);
    here.call("group", json!({ "rows": ["ai:old", "ai:b"], "name": "Team" }));
    here.call("colour", json!({ "row": "ai:new", "colour": "#0f0" }));
    here.call("move", json!({ "row": "ai:c", "into": "ai:new" }));
    let same = |key: &str| (key == "ai:old").then(|| "ai:new".to_string());
    here.present = ais(&["b", "new", "c"]);

    let changed = here.lists.rekey(None, &same).unwrap();
    assert!(!changed.is_empty() && changed.step.is_none());
    let reads: Vec<String> = here.reads();
    assert_eq!(reads.iter().filter(|line| line.trim() == "new").count(), 1, "{reads:?}");
    // Both had a row: the one that already had the key stays, with what was inside it.
    assert_eq!(reads, ["Team", "  b", "new", "  c"]);
    assert!(here.lists.rekey(None, &same).unwrap().is_empty());

    // Only the old one had a row: it stays where it is.
    let mut here = Here::new("merge-one", &["old", "b", "c"]);
    here.call("move", json!({ "row": "ai:old", "after": "ai:b" }));
    here.present = ais(&["b", "c", "new"]);
    here.lists.rekey(None, &same).unwrap();
    assert_eq!(here.reads(), ["b", "new", "c"]);
    // A step from before still says the old key: the same row is taken back, never a second one.
    here.undo();
    here.lists.rekey(None, &same).unwrap();
    assert_eq!(here.reads(), ["b", "c", "new"]);
}

#[test]
fn many_move_at_once_and_nothing_is_lost() {
    let names: Vec<String> = (0..30).map(|n| format!("a{n}")).collect();
    let mut here = Here::new("many", &names.iter().map(String::as_str).collect::<Vec<_>>());
    let made = here.call("group", json!({ "groups": [{ "rows": ["ai:a0"] }, { "rows": ["ai:a1"] }, { "rows": ["ai:a2"] }] })).made;
    let mut seed = 12345u64;
    let mut random = |n: usize| {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (seed >> 33) as usize % n
    };
    let lists = std::sync::Mutex::new(here);
    let calls: Vec<(usize, String, Value)> = (0..600).map(|n| {
        let pick = |random: &mut dyn FnMut(usize) -> usize| if random(8) == 0 { made[random(3)].clone() } else { format!("ai:a{}", random(30)) };
        let (row, other) = (pick(&mut random), pick(&mut random));
        let (verb, args) = match random(8) {
            0 => ("move", json!({ "row": row, "before": other })),
            1 => ("move", json!({ "row": row, "after": other })),
            2 | 3 => ("move", json!({ "row": row, "into": other })),
            4 => ("move", json!({ "row": row, "into": "" })),
            5 => ("group", json!({ "rows": [row, other] })),
            6 => ("pin", json!({ "row": row, "pinned": random(2) == 0 })),
            _ => ("ungroup", json!({ "row": row })),
        };
        (n % 3, verb.to_string(), args)
    }).collect();
    std::thread::scope(|scope| {
        for who in 0..3 {
            let (lists, calls) = (&lists, &calls);
            scope.spawn(move || {
                for (_, verb, args) in calls.iter().filter(|call| call.0 == who) {
                    // Refused is fine: a circle, or a group that is gone by now.
                    let _ = lists.lock().unwrap().try_by(["Ada", "Bo", "Cy"][who], verb, args.clone());
                }
            });
        }
    });
    let mut here = lists.into_inner().unwrap();
    let all_there = |here: &Here| {
        let rows = here.lists.show("ais", &here.present, &unchanged);
        let mut keys: Vec<&str> = rows.iter().filter_map(|row| row["key"].as_str()).collect();
        keys.sort();
        let mut wanted: Vec<&str> = here.present.iter().map(String::as_str).collect();
        wanted.sort();
        assert_eq!(keys, wanted, "everybody is there exactly once, none inside a circle");
    };
    all_there(&here);
    let reads = here.reads();
    here.reopen();
    assert_eq!(here.reads(), reads);
    // Every kept step can be taken back, the oldest first too.
    let steps: Vec<i64> = here.lists.steps().iter().map(|step| step["step"].as_i64().unwrap()).collect();
    for step in steps.iter().rev().take(10) {
        here.lists.undo(Some(*step), None, "You").unwrap();
        all_there(&here);
    }
    while here.lists.undo(None, None, "You").is_ok() {
        all_there(&here);
    }
}

#[test]
fn undo_leaves_what_somebody_changed_since() {
    let mut here = Here::new("later", &["a", "b", "c", "d"]);
    let first = here.try_by("Ada", "group", json!({ "rows": ["ai:a", "ai:b"], "name": "Ada's" })).unwrap();
    let group = first.made[0].clone();
    here.call("move", json!({ "row": "ai:d", "into": group }));
    here.call("colour", json!({ "row": "ai:a", "colour": "#f00" }));
    here.call("name", json!({ "row": "ai:b", "name": "Bea" }));
    here.lists.undo(first.step, None, "You").unwrap();
    let rows = here.lists.show("ais", &here.present, &unchanged);
    assert_eq!(rows.iter().find(|row| row["key"] == "ai:a").unwrap()["colour"], "#f00", "a later colour stays");
    // The group is gone and nobody with it. "d" went in after, so it moves up to where the group was.
    assert_eq!(here.reads(), ["d", "a", "Bea", "c"]);
}

#[test]
fn lists_have_names_colours_and_an_order() {
    let mut here = Here::new("lists", &[]);
    let call = |here: &mut Here, list: &str, verb: &str, args: Value| {
        let ask = Ask { list, by: "You", whose: "you", present: &[], same: &unchanged, label: list, room: None };
        here.lists.change(verb, &args, &ask).unwrap()
    };
    for wrong in ["Favourite Moments", "-x", ""] {
        let ask = Ask { list: wrong, by: "You", whose: "you", present: &[], same: &unchanged, label: "x", room: None };
        assert!(here.lists.change("add", &json!({}), &ask).is_err(), "{wrong:?}");
    }
    assert!(here.lists.lists().is_empty());
    assert_eq!(call(&mut here, "moments", "add", json!({ "label": "Favourite moments" })).says, "You made the list “Favourite moments”");
    call(&mut here, "friends", "add", json!({ "rows": ["friend:1", "friend:2"] }));
    call(&mut here, "friends", "name", json!({ "name": "Friends" }));
    call(&mut here, "friends", "colour", json!({ "colour": "#abc" }));
    call(&mut here, "friends", "move", json!({ "before": "moments" }));
    let lists = here.lists.lists();
    assert_eq!(lists.iter().map(|list| (list["label"].as_str().unwrap(), list["rows"].as_u64().unwrap())).collect::<Vec<_>>(), [("Friends", 2), ("Favourite moments", 0)]);
    assert_eq!(lists[0]["colour"], "#abc");
    let gone = call(&mut here, "friends", "remove", json!({}));
    assert_eq!((gone.gone_lists.len(), gone.gone.len()), (1, 2));
    here.lists.undo(None, None, "You").unwrap();
    assert_eq!(here.lists.lists()[0]["rows"], 2);
    here.reopen();
    assert_eq!(here.lists.lists()[0]["label"], "Friends");
}

#[test]
fn a_newer_or_damaged_file_is_left_as_it_is() {
    for (name, contents) in [("damaged", None), ("newer", Some(9))] {
        let file = file(name);
        match contents {
            None => std::fs::write(&file, b"this was never a database, but it is somebody's").unwrap(),
            Some(version) => {
                drop(Lists::open(&file).unwrap());
                // SQLite keeps `user_version` in 4 bytes at 60.
                let mut bytes = std::fs::read(&file).unwrap();
                bytes[60..64].copy_from_slice(&u32::to_be_bytes(version));
                std::fs::write(&file, bytes).unwrap();
            }
        }
        let before = std::fs::read(&file).unwrap();
        let mut here = Here { lists: Lists::open(&file).unwrap(), file: file.clone(), present: ais(&["a", "b"]) };
        let problem = here.lists.problem().unwrap().to_string();
        assert!(problem.contains("left as it is") && problem.contains("beside-1"), "{problem}");
        assert!(here.lists.lists().is_empty());
        here.call("pin", json!({ "row": "ai:b" }));
        here.reopen();
        assert_eq!(here.reads(), ["b*", "a"], "what was done beside it is kept");
        assert_eq!(std::fs::read(&file).unwrap(), before, "{name}: the file was written over");
    }
}

#[test]
fn one_move_among_5000_rows_20_deep() {
    let mut here = Here::new("big", &[]);
    let keys: Vec<String> = (0..5000).map(|n| format!("ai:a{n}")).collect();
    here.call("add", json!({ "rows": keys }));
    // A chain of 20, each inside the one before, and the rest spread over them.
    for n in 1..20 {
        here.call("move", json!({ "row": keys[n], "into": keys[n - 1] }));
    }
    for level in 0..20 {
        let inside: Vec<&String> = keys.iter().skip(20).skip(level).step_by(20).collect();
        here.call("move", json!({ "rows": inside, "into": keys[level] }));
    }
    let rows = here.lists.show("ais", &[], &unchanged);
    assert_eq!((rows.len(), rows.iter().map(|row| row["depth"].as_u64().unwrap()).max().unwrap()), (5000, 20));
    let longest = rows.iter().map(|row| row["order"].as_str().unwrap().len()).max().unwrap();

    // SQLite copies its log into the database every so often, in the commit that fills it: that one move pays for it.
    let copied = |file: &std::path::Path| std::fs::metadata(file).unwrap().modified().unwrap();
    let mut times = Vec::new();
    let mut slow = Vec::new();
    for n in 0..50 {
        let from = &keys[100 + n * 37];
        let to = &keys[2000 + n * 41];
        let database = copied(&here.file);
        let start = Instant::now();
        let done = here.call("move", json!({ "row": from, "before": to }));
        times.push(start.elapsed());
        if start.elapsed().as_secs_f64() >= 0.005 {
            slow.push((start.elapsed(), if copied(&here.file) == database { "" } else { "copied the log" }));
        }
        assert_eq!(done.rows.len(), 1);
    }
    times.sort();
    let start = Instant::now();
    assert!(here.call("move", json!({ "row": keys[100], "before": keys[2000] })).is_empty());
    let nothing = start.elapsed();
    let start = Instant::now();
    here.lists.show("ais", &[], &unchanged);
    println!("MEASURED 5000 rows, 20 deep: one move median {:?}, worst {:?}; a move that changes nothing {nothing:?}; show {:?}; longest order key {longest}",
        times[25], times[49], start.elapsed());
    println!("MEASURED of 50 moves, {} took 5 ms or more: {slow:?}", slow.len());
    assert!(times[25].as_secs_f64() < 0.005, "{:?}", times[25]);
}

#[test]
fn trillion_can_read_a_list_as_it_is() {
    let mut here = Here::new("trillion", &["t3:abc", "b", "c"]);
    here.call("group", json!({ "rows": ["ai:t3:abc", "ai:b"], "name": "Research", "colour": "#f80", "icon": "Star" }));
    here.call("pin", json!({ "row": "ai:t3:abc" }));
    let kept = here.lists.as_trillion("ais").unwrap();
    assert_eq!(kept["list"]["row_type"], "ais");
    assert_eq!(kept["rows"].as_array().unwrap().len(), 3);
    if let Ok(into) = std::env::var("LISTS_AS_TRILLION") {
        std::fs::write(into, kept.to_string()).unwrap();
    }
}
