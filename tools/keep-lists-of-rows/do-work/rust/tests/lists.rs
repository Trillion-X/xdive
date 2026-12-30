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
    assert_eq!(here.lists.pinned().into_iter().collect::<Vec<_>>(), ["ai:c"]);
    here.call("pin", json!({ "row": "ai:c", "pinned": false }));
    assert_eq!(here.reads(), ["a", "b", "c"]);
    assert!(here.lists.pinned().is_empty());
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

impl Here {
    fn shown(&self) -> Vec<Value> {
        self.lists.show("ais", &self.present, &unchanged)
    }

    fn places(&self, key: &str) -> Vec<Value> {
        self.shown().into_iter().filter(|row| row["key"] == key).collect()
    }

    fn check_places(&self) {
        let rows = self.shown();
        let mut own = std::collections::HashSet::new();
        let mut places = std::collections::HashSet::new();
        let mut ids = std::collections::HashSet::new();
        for row in &rows {
            assert!(ids.insert(row["id"].as_str().unwrap()));
            if let Some(key) = row["key"].as_str() {
                assert!(places.insert((key, row["parent"].as_str())), "{rows:?}");
                if row["also"] == true {
                    assert!(row["parent"].is_string() && row["order"].is_string());
                    assert!(rows.iter().any(|group| group["id"] == row["parent"] && group["key"].is_null()));
                } else {
                    assert!(row.get("also").is_none() && own.insert(key), "{rows:?}");
                }
            }
        }
        for key in &self.present {
            assert!(own.contains(key.as_str()), "{rows:?}");
        }
    }
}

#[test]
fn also_keeps_the_top_place_and_is_read_again() {
    let mut here = Here::new("again", &["a", "b", "c"]);
    let group = here.call("group", json!({"name":"Films","rows":["ai:b"]})).made.remove(0);
    let before = here.shown();
    let args = json!({"rows":["ai:a","ai:c"],"into":group});
    let done = here.call("also", args.clone());
    assert_eq!(done.says, "You put 2 AIs also into “Films”");
    assert_eq!(here.reads(), ["a", "Films", "  b", "  a", "  c", "c"]);
    assert!(here.call("also", args).is_empty());
    let shown = here.shown();
    here.reopen();
    here.check_places();
    assert_eq!(here.shown(), shown);
    let kept = here.lists.as_trillion("ais").unwrap();
    assert!(kept["list"]["fields"].as_array().unwrap().iter().any(|f| f["id"] == "also" && f["kind"] == "number"));
    assert_eq!(kept["rows"].as_array().unwrap().iter().filter(|row| row["values"]["also"] == 1).count(), 2);
    here.undo();
    assert_eq!(here.shown(), before);
}

#[test]
fn only_a_key_can_stand_also_in_a_group() {
    let mut here = Here::new("only", &["a", "b"]);
    let group = here.call("add", json!({"name":"Films"})).made.remove(0);
    for (row, into) in [(&group[..], &group[..]), ("ai:a", ""), ("ai:a", "ai:b")] {
        assert!(here.try_by("You", "also", json!({"row":row, "into":into})).is_err());
    }
    here.call("also", json!({"row":"ai:a","into":group}));
    let also = here.places("ai:a").into_iter().find(|row| row["also"] == true).unwrap();
    assert!(here.try_by("You", "move", json!({"row":"ai:b","into":also["id"]})).is_err());
    here.call("move", json!({"row":also["id"],"into":""}));
    assert_eq!(here.places("ai:a").len(), 1);
    here.check_places();
}

#[test]
fn keys_mean_their_own_place_even_when_another_reads_first() {
    let mut here = Here::new("own", &["a", "b"]);
    let group = here.call("add", json!({"name":"Films"})).made.remove(0);
    here.call("also", json!({"row":"ai:a","into":group}));
    for (verb, args) in [("name", json!({"row":"ai:a","name":"Ada"})), ("add", json!({"key":"ai:a"})), ("pin", json!({"row":"ai:a"}))] {
        here.call(verb, args);
    }
    assert_eq!(here.reads(), ["Ada*", "Films", "  a", "b"]);
    let before = here.shown();
    here.call("move", json!({"row":"ai:a","into":group}));
    assert_eq!(here.reads(), ["Films", "  Ada", "b"]);
    here.check_places();
    here.undo();
    assert_eq!(here.shown(), before);
}

#[test]
fn repeated_groups_are_siblings_and_the_first_remaining_place_becomes_its_own() {
    let mut here = Here::new("first", &["a"]);
    let groups = here.call("group", json!({"groups":[
        {"name":"One","rows":["ai:a"]},{"name":"Two","rows":["ai:a"]},{"name":"Three","rows":["ai:a"]}
    ]})).made;
    assert_eq!(here.reads(), ["One", "  a", "Two", "  a", "Three", "  a"]);
    here.call("move", json!({"row":groups[2],"before":groups[0]}));
    assert_eq!(here.reads(), ["Three", "  a", "One", "  a", "Two", "  a"]);
    let before = here.shown();
    here.call("remove", json!({"row":"ai:a"}));
    here.check_places();
    assert_eq!(here.places("ai:a")[0]["id"], before[1]["id"]);
    assert!(here.places("ai:a")[0].get("also").is_none());
    here.undo();
    assert_eq!(here.shown(), before);
}

#[test]
fn a_name_and_a_colour_stay_when_the_first_place_goes() {
    let mut here = Here::new("stays", &["a"]);
    let groups = here.call("group", json!({"groups":[{"name":"One","rows":["ai:a"]},{"name":"Two","rows":["ai:a"]}]})).made;
    here.call("name", json!({"row":"ai:a","name":"Ada"}));
    here.call("colour", json!({"row":"ai:a","colour":"blue"}));
    let before = here.shown();
    let own = here.places("ai:a").into_iter().find(|row| row.get("also").is_none()).unwrap();
    assert_eq!(own["parent"], groups[0]);
    here.call("remove", json!({"row":own["id"]}));
    let left = here.places("ai:a").remove(0);
    assert_eq!((&left["parent"], &left["name"], &left["colour"]), (&json!(groups[1]), &json!("Ada"), &json!("blue")), "{left}");
    here.undo();
    assert_eq!(here.shown(), before);
}

#[test]
fn taking_a_group_apart_drops_clashes_and_extra_top_places() {
    let mut here = Here::new("apart", &["a", "b"]);
    let outer = here.call("group", json!({"rows":["ai:a"],"name":"Outer"})).made.remove(0);
    let inner = here.call("add", json!({"name":"Inner","into":outer})).made.remove(0);
    here.call("also", json!({"rows":["ai:a","ai:b"],"into":inner}));
    let before = here.shown();
    here.call("ungroup", json!({"row":inner}));
    assert_eq!(here.reads(), ["Outer", "  a", "  b", "b"]);
    here.call("ungroup", json!({"row":outer}));
    assert_eq!(here.reads(), ["a", "b"]);
    here.undo();
    here.undo();
    assert_eq!(here.shown(), before);
}

#[test]
fn rekey_keeps_the_other_groups_once() {
    let mut here = Here::new("both", &["a", "b"]);
    let one = here.call("group", json!({"rows":["ai:a"],"name":"One"})).made.remove(0);
    let two = here.call("group", json!({"rows":["ai:b"],"name":"Two"})).made.remove(0);
    let three = here.call("add", json!({"name":"Three"})).made.remove(0);
    here.call("also", json!({"rows":["ai:a","ai:b"],"into":three}));
    here.call("also", json!({"row":"ai:a","into":two}));
    here.call("also", json!({"row":"ai:b","into":one}));
    here.lists.rekey(None, &|key| (key == "ai:a").then(|| "ai:b".to_string())).unwrap();
    here.present = ais(&["b"]);
    here.check_places();
    assert_eq!(here.places("ai:b").len(), 3);
    assert!(here.places("ai:a").is_empty());
    assert_eq!(here.places("ai:b").iter().find(|row| row["also"] != true).unwrap()["parent"], two);
}

#[test]
fn undo_keeps_later_places_and_a_later_move() {
    let mut here = Here::new("keep", &["a"]);
    let one = here.call("group", json!({"rows":["ai:a"],"name":"One"})).made.remove(0);
    let two = here.call("add", json!({"name":"Two"})).made.remove(0);
    let three = here.call("add", json!({"name":"Three"})).made.remove(0);
    let moved = here.call("move", json!({"row":"ai:a","into":two}));
    here.call("also", json!({"row":"ai:a","into":one}));
    here.lists.undo(moved.step, None, "You").unwrap();
    here.check_places();
    assert_eq!(here.places("ai:a").len(), 1);
    let added = here.call("also", json!({"row":"ai:a","into":two}));
    here.call("move", json!({"row":added.made[0],"into":three}));
    let now = here.shown();
    here.lists.undo(added.step, None, "You").unwrap();
    assert_eq!(here.shown(), now);
}

#[test]
fn two_hundred_random_changes_and_the_way_back() {
    let mut here = Here::new("random", &["a", "b", "c", "d"]);
    let mut seed = 327u64;
    let mut pick = |n: usize| {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        (seed >> 32) as usize % n
    };
    // At most fifty steps stay on disk. Check every one in each batch.
    for _ in 0..4 {
        let mut past = Vec::new();
        for n in 0..50 {
            let before = here.shown();
            let row = &before[pick(before.len())]["id"];
            let ai = &here.present[pick(here.present.len())];
            let groups: Vec<_> = before.iter().filter(|row| row["key"].is_null()).map(|row| &row["id"]).collect();
            let group = groups.get(pick(groups.len().max(1))).copied().cloned().unwrap_or(json!(""));
            let (verb, args) = match pick(13) {
                0 => ("add", json!({"name":format!("G{n}")})),
                1 => ("name", json!({"row":row,"name":"New"})),
                2 => ("colour", json!({"row":row,"colour":"#fff"})),
                3 => ("icon", json!({"row":row,"icon":"leaf"})),
                4 => ("fold", json!({"row":row})),
                5 => ("pin", json!({"row":row,"pinned":pick(2)==1})),
                6 => ("ungroup", json!({"row":group})),
                7 => ("remove", json!({"row":row})),
                8 => ("group", json!({"groups":[{"rows":[ai]},{"rows":[ai]}]})),
                9 => ("group", json!({"rows":[row,ai]})),
                10 => ("move", json!({"row":row,"into":group})),
                11 => ("move", json!({"row":row,"before":ai})),
                _ => ("also", json!({"row":ai,"into":group})),
            };
            if let Ok(done) = here.try_by("Ada", verb, args.clone()) {
                if let Some(step) = done.step { past.push((step, before, here.shown(), verb, args)); }
            }
            here.check_places();
        }
        // All the way back, all the way forward again, and back once more.
        for _ in 0..2 {
            for (_, before, _, verb, args) in past.iter().rev() {
                here.undo();
                here.check_places();
                assert_eq!(&here.shown(), before, "{verb} {args}");
            }
            for (step, _, after, verb, args) in &past {
                assert_eq!(here.lists.redo(*step, "You").unwrap().step, Some(*step));
                here.check_places();
                assert_eq!(&here.shown(), after, "again: {verb} {args}");
            }
        }
        while !here.lists.steps().is_empty() {
            here.undo();
        }
        assert!(here.lists.lists().is_empty());
    }
}

#[test]
fn a_group_dropped_into_another_goes_back_and_in_again() {
    let mut here = Here::new("redo", &["a", "b", "c", "d"]);
    let desk = here.call("group", json!({ "rows": ["ai:a", "ai:b"], "name": "Desk" })).made.remove(0);
    let room = here.call("group", json!({ "rows": ["ai:c"], "name": "Room" })).made.remove(0);
    let before = here.reads();
    let team = here.call("move", json!({ "row": desk, "into": room })).step.unwrap();
    let one = here.call("move", json!({ "row": "ai:d", "into": room })).step.unwrap();
    let after = here.reads();
    assert_eq!(after, ["Room", "  c", "  Desk", "    a", "    b", "  d"]);
    here.lists.undo(Some(one), None, "You").unwrap();
    here.lists.undo(Some(team), None, "You").unwrap();
    assert_eq!(here.reads(), before);
    // Closed and opened in between.
    here.reopen();
    assert_eq!(here.lists.redo(team, "You").unwrap().says, "You moved “Desk” into “Room”");
    here.lists.redo(one, "You").unwrap();
    assert_eq!(here.reads(), after);
    assert_eq!(here.lists.steps().len(), 4, "they are the steps they were");
    assert_eq!(here.lists.redo(one, "You").unwrap_err(), "That step can't be done again.");
    // What somebody changed since stays as they left it.
    here.lists.undo(Some(one), None, "You").unwrap();
    here.call("move", json!({ "row": "ai:d", "into": desk }));
    let theirs = here.reads();
    here.lists.redo(one, "You").unwrap();
    assert_eq!(here.reads(), theirs);
}

#[test]
fn undo_does_not_take_away_a_top_place_needed_since() {
    let mut here = Here::new("top", &["a"]);
    let one = here.call("add", json!({"name":"One"})).made.remove(0);
    let two = here.call("add", json!({"name":"Two"})).made.remove(0);
    let added = here.call("also", json!({"row":"ai:a","into":one}));
    here.call("also", json!({"row":"ai:a","into":two}));
    here.lists.undo(added.step, None, "You").unwrap();
    assert_eq!(here.reads(), ["One","Two","  a","a"]);
    here.check_places();
}

#[test]
fn undo_keeps_a_promoted_row_moved_to_the_top_later() {
    let mut here = Here::new("later-top", &["a"]);
    here.call("group", json!({"groups":[{"rows":["ai:a"]},{"rows":["ai:a"]}]}));
    let taken = here.call("remove", json!({"row":"ai:a"}));
    here.call("move", json!({"row":"ai:a","into":""}));
    let now = here.shown();
    here.lists.undo(taken.step, None, "You").unwrap();
    assert_eq!(here.shown(), now);
}

#[test]
fn who_comes_by_itself_walks_in_and_nobody_did_it() {
    let mut here = Here::new("arrive", &["A", "B", "C"]);
    here.call("group", json!({ "rows": ["ai:A"], "name": "Films", "says": "Everything that moves", "place": "A film set with one lamp on", "picture": "film-set", "folded": true }));
    let films = here.group("Films");
    let arrives = |here: &mut Here, key: &str, group: &str| {
        let ask = Ask { list: "ais", by: "", whose: "", present: &here.present, same: &unchanged, label: "AIs", room: None };
        here.lists.arrive(key, group, &ask).unwrap()
    };
    let steps = here.lists.steps().len();
    let changed = arrives(&mut here, "ai:B", &films);
    assert!(changed.step.is_none() && changed.says.is_empty() && changed.rows.len() == 1);
    assert_eq!(here.reads(), ["Films", "  B", "  A", "C"]);
    assert_eq!(here.lists.steps().len(), steps, "nobody did it, so nobody can take it back");
    // Where somebody put one, also outside every group, it stays.
    here.call("move", json!({ "row": "ai:B", "into": "" }));
    assert!(arrives(&mut here, "ai:B", &films).is_empty());
    here.call("pin", json!({ "row": "ai:C" }));
    assert!(arrives(&mut here, "ai:C", &films).is_empty());
    // Only a group is a place to go into.
    here.call("pin", json!({ "row": "ai:C", "pinned": false }));
    assert!(arrives(&mut here, "ai:C", "ai:A").is_empty() && arrives(&mut here, "ai:C", "gone").is_empty());
    assert!(!arrives(&mut here, "ai:C", &films).is_empty());
    here.reopen();
    assert_eq!(here.reads(), ["Films", "  C", "  A", "B"]);
    // Also into a group is a place somebody gave it, too.
    here.present.push("ai:D".into());
    here.call("also", json!({ "rows": ["ai:D"], "into": films }));
    assert!(arrives(&mut here, "ai:D", &films).is_empty());
    // The group goes back out of the world, and who came into it since stays.
    while here.lists.steps().len() > 0 {
        here.undo();
    }
    assert_eq!(here.reads().len(), 4, "{:?}", here.reads());
}

#[test]
fn an_undo_keeps_a_row_that_still_holds_something() {
    let mut here = Here::new("holds", &["X", "Y", "Z"]);
    here.call("colour", json!({ "row": "ai:X", "colour": "#f80" }));
    let moved = here.call("move", json!({ "row": "ai:Y", "into": "ai:X" })).step;
    here.call("move", json!({ "row": "ai:Z", "into": "ai:X" }));
    here.call("colour", json!({ "row": "ai:X", "colour": "" }));
    here.lists.undo(moved, None, "You").unwrap();
    assert_eq!(here.reads().len(), 3, "{:?}", here.reads());
}

#[test]
fn a_group_says_what_it_is_for_and_what_you_see_there() {
    let mut here = Here::new("says", &["A", "B"]);
    here.call("group", json!({ "rows": ["ai:A"], "name": "Films", "says": "Everything that moves", "place": "A film set with one lamp on", "folded": true }));
    let films = here.group("Films");
    let row = |here: &Here| here.lists.show("ais", &here.present, &unchanged).into_iter().find(|row| row["id"] == films.as_str()).unwrap();
    assert_eq!((row(&here)["says"].as_str(), row(&here)["place"].as_str(), &row(&here)["folded"]), (Some("Everything that moves"), Some("A film set with one lamp on"), &json!(true)));
    assert_eq!(here.call("says", json!({ "row": films, "says": "Films and songs" })).says, "You said what “Films” is for");
    assert_eq!(here.call("picture", json!({ "row": films, "picture": "film-set" })).says, "You changed the picture of “Films”");
    assert_eq!(here.call("place", json!({ "row": films, "place": "" })).says, "You changed the place of “Films”");
    here.reopen();
    assert_eq!((row(&here)["says"].as_str(), row(&here)["picture"].as_str(), row(&here).get("place")), (Some("Films and songs"), Some("film-set"), None));
    for _ in 0..3 { here.undo(); }
    assert_eq!((row(&here)["says"].as_str(), row(&here).get("picture")), (Some("Everything that moves"), None));
    let long = "a".repeat(301);
    assert_eq!(here.try_by("You", "says", json!({ "row": films, "says": long })).unwrap_err(), "The says is longer than 300 characters.");
    // An undo leaves no row behind that says nothing.
    here.call("name", json!({ "row": "ai:B", "name": "Bea" }));
    here.call("colour", json!({ "row": "ai:B", "colour": "#f80" }));
    here.lists.undo(Some(here.lists.steps()[1]["step"].as_i64().unwrap()), None, "You").unwrap();
    here.undo();
    assert_eq!(here.lists.as_trillion("ais").unwrap()["rows"].as_array().unwrap().iter().filter(|row| row["values"]["key"] == "ai:B").count(), 0);
}

#[test]
fn a_group_is_closed_to_newcomers_and_opened_again() {
    let mut here = Here::new("closed", &["A", "B"]);
    here.call("group", json!({ "rows": ["ai:A"], "name": "Studio" }));
    let studio = here.group("Studio");
    let closed = |here: &Here| here.shown().into_iter().find(|row| row["id"] == studio.as_str()).unwrap().get("closed").cloned();
    assert_eq!(closed(&here), None);
    assert_eq!(here.call("close", json!({ "row": studio, "closed": true })).says, "You closed “Studio” to newcomers");
    assert!(here.call("close", json!({ "row": studio, "closed": true })).is_empty());
    here.reopen();
    assert_eq!(closed(&here), Some(json!(true)));
    assert_eq!(here.call("close", json!({ "row": studio, "closed": false })).says, "You opened “Studio” to newcomers");
    assert_eq!(closed(&here), None);
    here.undo();
    assert_eq!(closed(&here), Some(json!(true)));
    // What else somebody did to it since stays when that is taken back.
    here.call("colour", json!({ "row": studio, "colour": "#f80" }));
    let step = here.lists.steps()[1]["step"].as_i64();
    here.lists.undo(step, None, "You").unwrap();
    assert_eq!((closed(&here), here.shown().iter().any(|row| row["colour"] == "#f80")), (None, true));
    assert_eq!(here.try_by("You", "close", json!({ "row": "ai:A", "closed": true })).unwrap_err(), "Choose a group.");
}

#[link(name = "sqlite3")]
extern "C" {
    fn sqlite3_open(name: *const std::ffi::c_char, db: *mut *mut std::ffi::c_void) -> i32;
    fn sqlite3_exec(db: *mut std::ffi::c_void, sql: *const std::ffi::c_char, each: *const std::ffi::c_void, with: *const std::ffi::c_void, problem: *const std::ffi::c_void) -> i32;
    fn sqlite3_close(db: *mut std::ffi::c_void) -> i32;
}

#[test]
fn a_database_from_before_groups_could_be_closed_opens_and_learns_it() {
    let file = file("before-closed");
    let sql = r#"
        CREATE TABLE lists (id TEXT PRIMARY KEY, record TEXT NOT NULL);
        CREATE TABLE rows (list TEXT NOT NULL, id TEXT NOT NULL, record TEXT NOT NULL, PRIMARY KEY (list, id)) WITHOUT ROWID;
        CREATE TABLE steps (n INTEGER PRIMARY KEY AUTOINCREMENT, who TEXT NOT NULL, whose TEXT NOT NULL, says TEXT NOT NULL, at_ms INTEGER NOT NULL, lists TEXT NOT NULL, changes TEXT NOT NULL);
        PRAGMA user_version = 1;
        INSERT INTO lists VALUES ('ais', '{"label":"AIs","row_type":"ais","title_field":"name","fields":[{"id":"name","label":"Name","kind":"text"}]}');
        INSERT INTO rows VALUES ('ais', 'g1-0', '{"name":"Studio","order":"V","folded":1}'), ('ais', 'ai:A', '{"key":"ai:A","parent":["g1-0"],"order":"V"}');
    "#;
    let (name, sql) = (std::ffi::CString::new(file.to_str().unwrap()).unwrap(), std::ffi::CString::new(sql).unwrap());
    let mut db = std::ptr::null_mut();
    unsafe {
        assert_eq!(sqlite3_open(name.as_ptr(), &mut db), 0);
        assert_eq!(sqlite3_exec(db, sql.as_ptr(), std::ptr::null(), std::ptr::null(), std::ptr::null()), 0);
        sqlite3_close(db);
    }
    let mut here = Here { lists: Lists::open(&file).unwrap(), file: file.clone(), present: ais(&["A"]) };
    assert_eq!((here.lists.problem(), here.reads()), (None, vec!["Studio".to_string(), "  A".into()]));
    assert!(here.shown().iter().all(|row| row.get("closed").is_none()));
    here.call("close", json!({ "row": "g1-0" }));
    here.reopen();
    assert_eq!((&here.shown()[0]["closed"], &here.shown()[0]["folded"]), (&json!(true), &json!(true)));
    drop(here);
    // The list's own record names the new field now, for whoever reads the list by it.
    let kept = std::fs::read(&file).unwrap();
    assert!(String::from_utf8_lossy(&kept).contains("Closed to newcomers"));
}

#[test]
fn step_arrive_and_keep_if_nonempty_round_trip_through_undo_and_redo() {
    let mut here = Here::new("keep-if-nonempty", &["a", "b", "c"]);
    here.call("pin", json!({ "row": "ai:c" }));
    let present = here.present.clone();
    let ask = Ask { list: "ais", by: "xDive", whose: "xdive", present: &present, same: &unchanged, label: "AIs", room: None };
    let (done, folder_id) = here.lists.together(&ask, |step| {
        let folder = step.run("add", &json!({ "name": "Holding" }))?.1.remove(0);
        step.keep_if_nonempty(&folder);
        assert!(step.arrive("ai:a", &folder)?);
        assert!(step.arrive("ai:b", &folder)?);
        assert!(!step.arrive("ai:c", &folder)?, "pinned row must not move");
        Ok(("sorted 2 chats".to_string(), folder))
    }).unwrap();
    assert_eq!(done.says, "xDive sorted 2 chats");
    assert_eq!(done.whose, "xdive");
    assert_eq!(here.reads(), ["c*", "Holding", "  b", "  a"]);

    // Undo when empty removes both arrived rows and the holding folder, leaving the person's pin step.
    let undone = here.lists.undo(done.step, None, "You").unwrap();
    assert_eq!(undone.whose, "xdive");
    let mut keys: Vec<&str> = undone.touched_keys.iter().map(|(_, k)| k.as_str()).collect();
    keys.sort();
    assert_eq!(keys, ["ai:a", "ai:b"]);
    assert_eq!(here.reads(), ["c*", "a", "b"]);
    assert_eq!(here.lists.steps().len(), 1);

    // Redo restores the holding folder and both rows.
    let redone = here.lists.redo(done.step.unwrap(), "You").unwrap();
    assert_eq!(redone.whose, "xdive");
    assert_eq!(here.reads(), ["c*", "Holding", "  b", "  a"]);

    // If the person moves another row into the holding folder, undo leaves the holding folder and that row intact.
    here.call("move", json!({ "row": "ai:b", "into": "" }));
    here.call("move", json!({ "row": "ai:b", "into": folder_id }));
    let undone_again = here.lists.undo(done.step, None, "You").unwrap();
    assert_eq!(undone_again.touched_keys, [("ais".to_string(), "ai:a".to_string())]);
    assert_eq!(here.reads(), ["c*", "Holding", "  b", "a"]);
}

#[test]
fn arrive_following_joins_undoable_step_and_keeps_person_changes() {
    let mut here = Here::new("arrive-following", &["a", "h1", "h2", "p", "hp"]);
    here.call("add", json!({ "name": "Films" }));
    let films = here.lists.show("ais", &here.present, &unchanged)[0]["id"].as_str().unwrap().to_string();
    here.call("move", json!({ "row": "ai:p", "into": films }));

    let present = here.present.clone();
    let ask = Ask { list: "ais", by: "xDive", whose: "xdive", present: &present, same: &unchanged, label: "AIs", room: None };
    let (done, ()) = here.lists.together(&ask, |step| {
        assert!(step.arrive("ai:a", &films)?);
        Ok(("sorted 1 chat".to_string(), ()))
    }).unwrap();
    let sort_step = done.step.unwrap();
    let steps_before = here.lists.steps().len();

    let quiet = Ask { list: "ais", by: "", whose: "", present: &present, same: &unchanged, label: "AIs", room: None };
    let c1 = here.lists.arrive_following("ai:h1", &films, "ai:a", "xdive", &quiet).unwrap();
    let c2 = here.lists.arrive_following("ai:h2", &films, "ai:a", "xdive", &quiet).unwrap();
    let cp = here.lists.arrive_following("ai:hp", &films, "ai:p", "xdive", &quiet).unwrap();
    assert!(!c1.is_empty() && c1.step.is_none());
    assert!(!c2.is_empty() && c2.step.is_none());
    assert!(!cp.is_empty() && cp.step.is_none());
    assert_eq!(here.lists.steps().len(), steps_before);
    assert_eq!(here.lists.steps()[0]["says"], "xDive sorted 1 chat");

    // Person pins h2 so undo leaves h2 where the person put it.
    here.call("pin", json!({ "row": "ai:h2" }));
    let undone = here.lists.undo(Some(sort_step), None, "You").unwrap();
    let mut keys: Vec<&str> = undone.touched_keys.iter().map(|(_, k)| k.as_str()).collect();
    keys.sort();
    assert_eq!(keys, ["ai:a", "ai:h1"]);
    assert_eq!(here.reads(), ["Films", "  h2*", "  hp", "  p", "a", "h1"]);

    // Redo restores a and h1 while keeping h2 pinned and hp/p untouched (hp arrived at index 0 after h2).
    here.lists.redo(sort_step, "You").unwrap();
    assert_eq!(here.reads(), ["Films", "  h2*", "  hp", "  h1", "  a", "  p"]);
}
