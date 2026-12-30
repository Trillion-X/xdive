use super::*;
use crate::identities::ResolveIdentityReq;
use crate::state::ServiceConfig;
use std::path::{Path, PathBuf};

const AN_AI: Option<&str> = Some("mcp_rust_1a_900501");

fn folder(tag: &str) -> PathBuf {
    let folder = std::env::temp_dir().join(format!("xdive-moments-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&folder);
    std::fs::create_dir_all(&folder).unwrap();
    folder
}

fn service(folder: &Path) -> Arc<ServiceState> {
    let config = ServiceConfig { socket_path: folder.join("c.sock"), auto_approve_rules_path: folder.join("auto-approve-rules.json"), enable_native_engines: false, ..ServiceConfig::default() };
    Arc::new(ServiceState::new(config))
}

fn ask(state: &ServiceState, op: &str, ask: Value) -> Value {
    super::op(state, op, ask.as_object().unwrap(), Some("xdive-app")).unwrap_or_else(|e| panic!("{op}: {}", e.message()))
}

/// Why a call was refused.
fn refused(state: &ServiceState, op: &str, ask: Value, client: Option<&str>) -> String {
    super::op(state, op, ask.as_object().unwrap(), client.or(Some("xdive-app"))).expect_err(&format!("{op} {ask}")).message().to_string()
}

/// The messages of one kind since the last look.
fn sent(heard: &Receiver<String>, kind: &str) -> Vec<Value> {
    heard.try_iter().filter_map(|text| serde_json::from_str::<Value>(&text).ok()).filter(|message| message["type"] == kind).collect()
}

fn tell(state: &ServiceState, message: Value) {
    state.broadcast_ws(&message);
    state.moments().catch_up(state);
}

fn hooray() -> Value {
    json!({ "id": "hooray", "name": "Hooray", "words": "{name} is done.", "when": [{ "on": "work.done" }], "do": [{ "text": "{name} is done", "for": 2000 }] })
}

fn coins() -> Value {
    json!({ "id": "coins", "name": "Coins", "words": "{coins} coins.", "when": [{ "on": "sale" }],
        "do": [{ "count": { "coins": "+{amount}" } }, { "text": "{coins}", "for": 1000 }],
        "count": { "coins": { "most": 400, "keep": true } }, "how": { "rest": 0 } })
}

fn night() -> Value {
    json!({ "id": "night", "name": "Night", "words": "Everything is softer.", "when": [{ "on": "said", "if": { "words": "night mode" } }],
        "do": [{ "set": { "light": "dusk" } }], "ends": [{ "on": "said", "if": { "words": "good morning" } }], "how": { "keep": true } })
}

/// What the service hashes as JSON text has to be the same whoever wrote it. One library that asks serde_json for
/// "preserve_order" switches it on for the whole service.
#[test]
fn the_fields_of_the_services_json_are_sorted() {
    let read: Value = serde_json::from_str(r#"{"b":1,"a":{"d":2,"c":3}}"#).unwrap();
    assert_eq!(read.to_string(), r#"{"a":{"c":3,"d":2},"b":1}"#);
}

#[test]
fn a_finished_job_plays_a_moment_once() {
    let folder = folder("job");
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    let who = ResolveIdentityReq { canonical_key: "t3:one".into(), explicit_name: Some("Juno".into()), ..Default::default() };
    state.identities().resolve_or_assign(who).unwrap();
    assert!(!state.moments().waits_for("ais:doing"), "nobody waits for a job yet");
    ask(&state, "moments_make", json!({ "row": hooray() }));
    assert!(state.moments().waits_for("ais:doing"));
    ask(&state, "moment:ready", json!({}));
    let doing = |id: &str, is: &str, at: i64| json!({ "id": id, "session": null, "parent": null, "title": "Fix billing.rs for acme", "state": is, "kind": "test", "say": "Running tests", "since_ms": at });
    let list = |rows: Vec<Value>| json!({ "type": "ais:doing", "rows": rows });

    // How things are when xDive starts is no news.
    tell(&state, list(vec![doing("one", "working", 1), doing("two", "finished", 1)]));
    assert!(sent(&heard, "moment:play").is_empty());
    tell(&state, list(vec![doing("one", "working", 2)]));
    tell(&state, list(vec![doing("one", "finished", 3)]));
    let played = sent(&heard, "moment:play");
    assert_eq!(played.len(), 1);
    assert_eq!((&played[0]["event"]["on"], &played[0]["event"]["name"], &played[0]["row"]["id"]), (&json!("work.done"), &json!("Juno"), &json!("hooray")));
    assert!(!played[0]["event"].to_string().contains("billing"), "{}", played[0]["event"]);
    for rows in [vec![doing("one", "finished", 3)], vec![], vec![doing("one", "finished", 3)]] {
        tell(&state, list(rows));
    }
    assert!(sent(&heard, "moment:play").is_empty(), "once");
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn the_steps_of_a_job_are_events() {
    let rule = &serde_json::from_str::<Value>(include_str!("../../read-data/what-happens.json")).unwrap()["rows"]["ais:doing"][0];
    let mut work = Work::new(Box::leak(Box::new(rule.clone())));
    let row = |is: &str, at: i64, parent: Value| json!([{ "id": "a", "state": is, "kind": "test", "since_ms": at, "parent": parent }]);
    let words = |events: Vec<Map<String, Value>>| events.iter().map(|event| event["on"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    assert!(words(work.compare(&json!([]), true, 0)).is_empty());
    let minute = 60_000;
    assert_eq!(words(work.compare(&row("working", 1, Value::Null), false, 0)), ["work.started"]);
    assert_eq!(words(work.compare(&row("working", 2, Value::Null), false, 1000)), ["work.step"]);
    assert!(words(work.compare(&row("working", 2, Value::Null), false, 2000)).is_empty());
    assert_eq!(words(work.compare(&row("needs-you", 3, Value::Null), false, 3000)), ["needs.you"]);
    assert_eq!(words(work.compare(&row("working", 4, Value::Null), false, 4000)), ["work.step"]);
    assert_eq!(work.next(), Some(2 * minute));
    let long = work.got_long(2 * minute);
    assert_eq!((long.len(), &long[0]["minutes"]), (1, &json!(2)));
    assert!(work.got_long(3 * minute).is_empty(), "once for each mark");
    let done = work.compare(&row("finished", 9, Value::Null), false, 3 * minute);
    assert_eq!((&done[0]["on"], &done[0]["minutes"]), (&json!("work.done"), &json!(3)));
    // Two that are done at once are one after the other: only the last one leaves nobody at work. A helper doesn't count.
    let three = |is: &str, at: i64| json!([{ "id": "a", "state": is, "since_ms": at }, { "id": "b", "state": is, "since_ms": at }, { "id": "c", "state": "working", "since_ms": 1, "parent": "a" }]);
    let at_work = |events: Vec<Map<String, Value>>| events.iter().map(|event| event["working"].as_u64().unwrap()).collect::<Vec<_>>();
    assert_eq!(at_work(work.compare(&three("working", 10), false, 4 * minute)), [1, 2]);
    assert_eq!(at_work(work.compare(&three("finished", 11), false, 5 * minute)), [1, 0]);
    // A helper of an AI does a part of a job.
    let mut work = Work::new(Box::leak(Box::new(rule.clone())));
    work.compare(&json!([]), true, 0);
    assert!(words(work.compare(&row("working", 1, json!("b")), false, 0)).is_empty());
    assert!(words(work.compare(&row("finished", 2, json!("b")), false, 1)).is_empty());
}

#[test]
fn a_restart_keeps_rows_numbers_and_what_stays() {
    let folder = folder("restart");
    {
        let state = service(&folder);
        let (_, heard) = state.subscribe_ws();
        ask(&state, "moments_make", json!({ "row": coins() }));
        ask(&state, "moments_make", json!({ "row": night() }));
        for (id, amount) in [("s1", 25), ("s2", 10), ("s2", 10)] {
            ask(&state, "moment:told", json!({ "event": { "on": "sale", "id": id, "name": "Juno", "amount": amount, "shown": "$25" } }));
        }
        ask(&state, "moment:told", json!({ "event": { "on": "sale", "amount": 99, "test": true } }));
        ask(&state, "moment:told", json!({ "event": { "on": "said", "words": "Night mode." }, "own": true }));
        assert!(sent(&heard, "moment:play").is_empty(), "with no app there, nothing is sent");
        let row = json!({ "id": "each", "words": "One for each.", "when": [{ "on": "tip" }], "do": [{ "count": { "tips": "+1" } }], "count": { "tips": { "each": true, "keep": true, "most": 9 } }, "how": { "rest": 0 } });
        ask(&state, "moments_make", json!({ "row": row }));
        ask(&state, "moments_change", json!({ "id": "each", "put": { "at": "words", "value": "Changed." } }));
        for name in ["Juno", "Pax", "Juno"] {
            ask(&state, "moment:told", json!({ "event": { "on": "tip", "name": name } }));
        }
        state.moments().save();
    }
    let state = service(&folder);
    assert_eq!(ask(&state, "moments_read", json!({ "id": "coins" }))["boxes"], json!({ "coins": 35 }), "the same sale counts once, a test never");
    assert_eq!(ask(&state, "moments_read", json!({ "id": "each" }))["boxes"], json!({ "tips": { "Juno": 2, "Pax": 1 } }));
    assert_eq!(ask(&state, "moments_change", json!({ "id": "each", "undo": true }))["row"]["words"], "One for each.", "one step back");
    assert_eq!(ask(&state, "moments_change", json!({ "id": "each", "undo": true }))["gone"], true, "and it wasn't there before");
    ask(&state, "moment:told", json!({ "event": { "on": "sale", "id": "s2", "amount": 10 } }));
    assert_eq!(ask(&state, "moments_read", json!({ "id": "coins" }))["boxes"], json!({ "coins": 35 }), "also after a restart");
    let play = ask(&state, "moment:ready", json!({}))["play"].clone();
    assert_eq!((play.as_array().unwrap().len(), &play[0]["row"]["id"]), (1, &json!("night")), "the night goes on");
    let stands = json!({ "row": night(), "settings": [{ "name": "light", "value": "dusk" }] });
    ask(&state, "moment:keep", json!({ "run_key": play[0]["run_key"], "kept": stands }));
    assert!(refused(&state, "moment:keep", json!({ "run_key": "nope" }), None).contains("Nothing"));
    // Its end can come while no app is there.
    drop(state);
    let state = service(&folder);
    assert_eq!(ask(&state, "moment:ready", json!({}))["play"][0]["kept"], stands, "as it stood");
    ask(&state, "moment:told", json!({ "event": { "on": "said", "words": "good morning" }, "own": true }));
    assert_eq!(ask(&state, "moment:ready", json!({}))["play"], json!([]));
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn an_app_that_is_gone_blocks_nobody() {
    let folder = folder("gone");
    let state = service(&folder);
    let (id, heard) = state.subscribe_ws();
    for id in ["first", "second"] {
        ask(&state, "moments_make", json!({ "row": { "id": id, "name": id, "words": "One at a time.", "do": [{ "text": "hi", "for": 60000 }], "how": { "line": 1, "rest": 0 } } }));
    }
    ask(&state, "moment:ready", json!({}));
    assert_eq!(ask(&state, "moments_play", json!({ "id": "first" }))["answer"], "play");
    assert_eq!(ask(&state, "moments_play", json!({ "id": "second" }))["words"], "“second” waits its turn.");
    assert_eq!(sent(&heard, "moment:play").len(), 1);
    state.unsubscribe_ws(id);
    assert_eq!(ask(&state, "moments_find", json!({}))["running"], json!([]));
    assert!(ask(&state, "moments_play", json!({ "id": "first" }))["words"].as_str().unwrap().contains("nobody saw it"));
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn an_ai_reads_words_and_never_says_yes_for_the_person() {
    let folder = folder("ai");
    let state = service(&folder);
    let by_ai = |op: &str, ask: Value| super::op(&state, op, ask.as_object().unwrap(), AN_AI).map(|said| said["words"].as_str().unwrap_or_default().to_string()).map_err(|why| why.message().to_string());

    let letter = by_ai("moments_make", json!({ "words": "coins when I sell something" })).unwrap();
    assert!(letter.contains("coin-pile: ") && letter.contains("coins when I sell something") && letter.contains("as `row`"));
    let made = by_ai("moments_make", json!({ "row": hooray() })).unwrap();
    assert!(made.starts_with("Hooray (id hooray): ") && made.contains("off until the person switches it on") && made.contains("your name here"), "{made}");
    let mut wrong = hooray();
    wrong["do"][0] = json!({ "play": "picture:no-such-picture" });
    let mended = by_ai("moments_make", json!({ "row": wrong })).unwrap();
    assert!(mended.contains("What is wrong") && mended.contains("no-such-picture”"), "{mended}");
    // What it does counts, whatever it says beside it.
    assert!(by_ai("moments_change", json!({ "id": "hooray", "words": "longer", "put": { "at": "name", "value": "Hurray" } })).unwrap().starts_with("Hurray"));
    assert!(by_ai("moments_change", json!({ "id": "hooray", "words": "longer" })).unwrap().contains("Change this moment"));
    let found = by_ai("moments_find", json!({ "words": "hurray" })).unwrap();
    assert!(found.contains("hooray: ") && found.ends_with("make it: call moments_make with their wish as `words`."), "{found}");
    assert!(by_ai("moments_find", json!({ "words": "zzzz" })).unwrap().starts_with("Nothing here is that yet. Make it: "));
    assert_eq!(by_ai("moments_find", json!({ "choices": "picture", "words": "zzzz" })).unwrap(), "Nothing found.");
    assert!(by_ai("moments_find", json!({ "choices": "picture", "words": "coin" })).unwrap().contains("picture:gold-coin: "));
    assert!(by_ai("moments_change", json!({ "id": "hooray", "on": true })).unwrap_err().contains("Only the person"));
    ask(&state, "moments_make", json!({ "row": coins() }));
    let copy = by_ai("moments_change", json!({ "id": "coins", "put": { "at": "do.1.for", "value": 2000 } })).unwrap();
    assert!(copy.contains("(id coins-2)") && copy.contains("changed copy of coins") && copy.contains("takes that one’s place"), "{copy}");
    for op in ["moment:ready", "moment:told", "moment:piece", "moments_piece"] {
        assert!(by_ai(op, json!({ "event": { "on": "sale" } })).unwrap_err().contains("Only the"), "{op}");
    }
    assert!(by_ai("moments_forget", json!({ "id": "hooray" })).unwrap().contains("undo"));
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn what_xdive_cant_see_is_told_with_a_command() {
    let folder = folder("tell");
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    ask(&state, "moment:ready", json!({}));
    let by_ai = |op: &str, ask: Value| super::op(&state, op, ask.as_object().unwrap(), AN_AI).map(|said| said["words"].as_str().unwrap_or_default().to_string()).map_err(|why| why.message().to_string());
    let made = by_ai("moments_make", json!({ "row": coins() })).unwrap();
    let command = made.lines().find_map(|line| line.strip_prefix("- Someone buys something: ")).unwrap_or_else(|| panic!("{made}"));
    let event: Value = serde_json::from_str(command.split_once(" moments '").unwrap().1.strip_suffix('\'').unwrap()).unwrap();
    assert_eq!((&event["do"], &event["event"]["on"], &event["event"]["amount"], &event["event"]["id"]), (&json!("tell"), &json!("sale"), &json!(25), &json!("17")), "{command}");
    assert!(event["event"]["shown"].is_null(), "that is made of the amount: {command}");
    let own = by_ai("moments_make", json!({ "row": { "id": "pizza", "words": "Pizza is ready.", "when": [{ "on": "the oven's hot" }], "do": [{ "play": "picture:🍕" }] } })).unwrap();
    assert!(own.contains(r#"- the oven's hot: "#) && own.contains(r#"{"on":"the oven'\''s hot","id":"17"}"#), "{own}");
    assert!(!by_ai("moments_make", json!({ "row": hooray() })).unwrap().contains("so whoever sees it"), "xDive sees that itself");

    let sale = json!({ "event": { "on": "sale", "name": "Juno", "amount": 25, "id": "order-17" } });
    assert!(by_ai("moments_tell", sale.clone()).unwrap().contains("Off, until the person switches it on: Coins"));
    assert!(sent(&heard, "moment:play").is_empty());
    ask(&state, "moments_change", json!({ "id": "coins", "on": true }));
    let mut next = sale.clone();
    next["event"]["id"] = json!("order-18");
    assert_eq!(by_ai("moments_tell", next.clone()).unwrap(), "“Coins” plays.");
    assert_eq!(sent(&heard, "moment:play").len(), 1);
    assert!(by_ai("moments_tell", next).unwrap().contains("told already"));
    assert!(by_ai("moments_tell", json!({ "event": { "on": "work.done", "name": "Juno" } })).unwrap_err().contains("by itself"));
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn one_that_comes_or_goes_is_counted() {
    let folder = folder("here");
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    ask(&state, "moment:ready", json!({}));
    for (id, on) in [("in", "joined"), ("out", "left")] {
        ask(&state, "moments_make", json!({ "row": { "id": id, "words": "Somebody.", "when": [{ "on": on }], "do": [{ "text": "{name}, {here}", "for": 1000 }], "how": { "rest": 0 } } }));
    }
    let comes = |client: &str, thread: &str| state.register_present(client, json!({ "kind": "claude-code", "where": { "T3CODE_THREAD_ID": thread } }).as_object().unwrap()).unwrap();
    comes("mcp_rust_1a_900501", "one");
    comes("mcp_rust_1b_900502", "two");
    let here = || json!(state.list_actors(None)["actors"].as_array().unwrap().len());
    assert_eq!(here(), 2);
    tell(&state, json!({ "type": "actor:joined", "actor": { "name": "Juno" }, "first_time": true }));
    let played = sent(&heard, "moment:play");
    assert_eq!((&played[0]["event"]["name"], &played[0]["event"]["here"], &played[0]["event"]["first"]), (&json!("Juno"), &json!(2), &json!(true)));
    state.release_present("mcp_rust_1b_900502");
    state.moments().turn(&state);
    state.moments().catch_up(&state);
    assert!(sent(&heard, "moment:play").is_empty(), "it may come straight back");
    state.chats().gone_for("mcp_rust_1b_900502", Duration::from_secs(90));
    state.moments().turn(&state);
    state.moments().catch_up(&state);
    let played = sent(&heard, "moment:play");
    assert_eq!((played.len(), &played[0]["row"]["id"], &played[0]["event"]["here"]), (1, &json!("out"), &json!(1)));
    state.moments().turn(&state);
    state.moments().catch_up(&state);
    assert!(sent(&heard, "moment:play").is_empty(), "once");
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn the_app_listens_only_for_what_is_awaited() {
    let folder = folder("awaited");
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    assert_eq!(ask(&state, "moment:ready", json!({}))["awaited"], json!([]));
    let told = || sent(&heard, "moments:awaited").iter().map(|message| message["words"].clone()).collect::<Vec<_>>();
    let row = json!({ "id": "nap", "words": "A nap.", "when": [{ "on": "idle", "if": { "minutes": [5, null] } }], "do": [{ "text": "z", "for": "stay" }], "ends": [{ "on": "back" }] });
    ask(&state, "moments_make", json!({ "row": row }));
    assert_eq!(told(), [json!(["idle"])]);
    ask(&state, "moments_make", json!({ "row": hooray() }));
    assert!(told().is_empty(), "nothing the app could see");
    ask(&state, "moment:told", json!({ "event": { "on": "idle", "minutes": 5 } }));
    assert_eq!(told(), [json!(["idle", "back"])], "and what ends it, only while it is there");
    assert_eq!(ask(&state, "moment:ready", json!({}))["awaited"], json!(["idle", "back"]));
    ask(&state, "moments_change", json!({ "id": "nap", "on": false }));
    ask(&state, "moments_stop", json!({}));
    assert_eq!(told().last(), Some(&json!([])));
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn without_an_ai_the_ready_made_ones_still_work() {
    let folder = folder("words");
    let state = service(&folder);
    let said = ask(&state, "moments_make", json!({ "words": "coins, please", "wait": true }));
    assert_eq!((&said["ok"], &said["words"]), (&json!(false), &json!(play_moments::keeper::NO_AI)));
    assert!(!said["closest"].as_array().unwrap().is_empty());
    let said = ask(&state, "moments_change", json!({ "row": hooray(), "words": "slower", "keep": false, "wait": true }));
    assert!(said["making"].is_string());
    assert!(refused(&state, "moments_make", json!({}), None).contains("say what should happen"));
    let _ = std::fs::remove_dir_all(&folder);
}

/// Without these two lines in the table, whatever a person types into the maker reaches nobody.
#[test]
fn what_a_person_types_reaches_an_ai_they_have() {
    let (_, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
    let programs: Vec<String> = write::that_answer_once(&catalog).into_iter().map(|(words, _)| words[0].clone()).collect();
    assert!(["claude", "codex"].iter().all(|program| programs.iter().any(|one| one == program)), "{programs:?}");
}

#[test]
fn eight_have_a_heart_from_the_start() {
    let folder = folder("hearts");
    let state = service(&folder);
    let loved = |state: &ServiceState| ask(state, "moments_find", json!({ "loved": true }))["groups"][0]["items"].as_array().unwrap().iter().map(|item| item["id"].clone()).collect::<Vec<_>>();
    assert_eq!(json!(loved(&state)), happens::file()["loved"]);
    ask(&state, "moments_change", json!({ "id": "cha-ching", "loved": false }));
    assert_eq!(loved(&service(&folder)).len(), 7, "it stays off");
    let _ = std::fs::remove_dir_all(&folder);
}

/// A sound file of so many seconds, with nothing to hear.
fn silence(seconds: u32) -> Vec<u8> {
    let bytes = seconds * 8000;
    let mut file = Vec::new();
    for part in [&b"RIFF"[..], &(36 + bytes).to_le_bytes(), b"WAVEfmt ", &16u32.to_le_bytes(), &1u16.to_le_bytes(), &1u16.to_le_bytes(), &8000u32.to_le_bytes(), &8000u32.to_le_bytes(), &1u16.to_le_bytes(), &8u16.to_le_bytes(), b"data", &bytes.to_le_bytes()] {
        file.extend_from_slice(part);
    }
    file.resize(file.len() + bytes as usize, 128);
    file
}

#[test]
fn a_file_of_theirs_is_a_piece_like_any_other() {
    let folder = folder("pieces");
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    ask(&state, "moment:ready", json!({}));
    let file = |name: &str, bytes: &[u8]| {
        std::fs::write(folder.join(name), bytes).unwrap();
        json!({ "file": folder.join(name) })
    };
    let dog = ask(&state, "moments_piece", file("my_dog-final.txt", b"\x89PNG\r\n\x1a\nand the rest"));
    assert_eq!((&dog["value"], &dog["name"]), (&json!("picture:my-dog-final"), &json!("My dog final")), "by what is in it");
    // Only macOS has avmediainfo to read the length of a sound.
    let song = file("My entrance.wav", &silence(2));
    let long = file("long.wav", &silence(61));
    let kept = if cfg!(target_os = "macos") {
        let song = ask(&state, "moments_piece", song);
        assert_eq!((&song["value"], &song["row"]["takes"][0]["ms"]), (&json!("sound:my-entrance"), &json!(2000)));
        assert!(refused(&state, "moments_piece", long, None).contains("61 seconds"));
        2
    } else {
        for sound in [song, long] {
            assert_eq!(refused(&state, "moments_piece", sound, None), "This Mac can’t play that sound.");
        }
        1
    };
    for (name, bytes, why) in [("note.png", &b"just words"[..], "no picture, sound or video"), ("broken.mp3", b"ID3 and nothing", "can’t play"), ("big.gif", &[b"GIF8".to_vec(), vec![0; 11 << 20]].concat(), "11 MB")] {
        let said = refused(&state, "moments_piece", file(name, bytes), None);
        assert!(said.contains(why), "{name}: {said}");
    }
    assert!(refused(&state, "moments_piece", json!({ "file": "my-dog.png" }), None).contains("no such file"));
    assert_eq!(std::fs::read_dir(folder.join("moments-files")).unwrap().count(), kept, "what isn't taken isn't kept");
    ask(&state, "moments_make", json!({ "row": { "id": "walk-on", "words": "I walk on.", "do": [{ "play": "picture:my-dog-final" }], "how": { "keep": true } } }));
    ask(&state, "moments_play", json!({ "id": "walk-on" }));
    let play = sent(&heard, "moment:play").remove(0);
    let pieces = play["pieces"].clone();
    assert_eq!(pieces, json!({ "picture:my-dog-final": dog["file"] }), "only what it uses");
    assert_eq!(play["data"], json!({ "pictures": { "my-dog-final": dog["row"] } }));
    assert!(Path::new(dog["file"].as_str().unwrap()).is_file());
    drop(state);
    let state = service(&folder);
    assert_eq!(ask(&state, "moment:ready", json!({}))["play"][0]["pieces"], pieces, "also when it stays over a restart");
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn a_phrase_for_a_moment_is_no_question() {
    let folder = folder("phrase");
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    ask(&state, "moment:ready", json!({}));
    assert_eq!(state.moments().takes("voice_phrase", "night mode"), None);
    ask(&state, "moments_make", json!({ "row": night() }));
    let mut any = hooray();
    any["when"] = json!([{ "on": "said" }]);
    ask(&state, "moments_make", json!({ "row": any }));
    assert!(state.moments().takes("voice_phrase", "Night mode.").is_some());
    assert_eq!(state.moments().takes("voice_phrase", "what is the time"), None, "one that takes any words must not swallow a question");
    let fire = |client: Option<&str>| crate::socket::dispatch_op(&state, "trigger_fire", json!({ "modality": "voice_phrase", "key": "night mode" }).as_object().unwrap(), client, None);
    assert!(fire(AN_AI).is_err());
    state.moments().catch_up(&state);
    assert!(sent(&heard, "moment:play").is_empty(), "an AI can't say the person's words");
    assert_eq!(fire(None).unwrap()["fired"], true);
    state.moments().catch_up(&state);
    assert!(sent(&heard, "moment:play").iter().any(|play| play["row"]["id"] == "night"));
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn what_an_ai_says_is_a_message_once() {
    let folder = folder("says");
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    ask(&state, "moment:ready", json!({}));
    ask(&state, "moments_make", json!({ "row": { "id": "psst", "words": "{name} says something.", "when": [{ "on": "message" }], "do": [{ "text": "{name}", "for": 1000 }], "how": { "rest": 0 } } }));
    let mut say = |line: Value| {
        state.append_or_update_desk_event(line.as_object().unwrap()).unwrap();
        state.moments().catch_up(&state);
        sent(&heard, "moment:play")
    };
    let half = |text: &str, partial: bool| json!({ "id": "a", "actor_id": "one", "speaker_name": "Juno", "mine": false, "modality": "voice", "text": text, "partial": partial });
    assert!(say(half("I am", true)).is_empty(), "it is still being said");
    let played = say(half("I am done.", false));
    assert_eq!((played.len(), &played[0]["event"]["name"]), (1, &json!("Juno")));
    assert!(say(half("I am done.", false)).is_empty(), "the same line again is no news");
    assert!(say(json!({ "id": "b", "mine": true, "text": "Thank you." })).is_empty(), "nor is what the person says");
    assert!(say(json!({ "id": "c", "actor_id": "one", "mine": false, "modality": "decision", "text": "Blue." })).is_empty(), "nor what they chose");
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn only_a_name_is_told() {
    for (said, told) in [
        ("Juno", Some("Juno")), ("Captain Cardigan", Some("Captain Cardigan")), ("Juno in acme-billing", Some("Juno")), ("Pax: fixing the login", Some("Pax")), ("Dr. Who", Some("Dr. Who")),
        ("fix billing.rs", None), (concat!("/", "Users/somebody/secret"), None), ("rm -rf everything now", None), ("mcp_rust_1a_900501", None), ("agy:7540c7ed", None), ("somebody@example.com", None), ("", None),
        ("Averyveryveryverylongnamethatneverends", None),
    ] {
        assert_eq!(happens::name_for_friends(said).as_deref(), told, "{said}");
    }
    let folder = folder("names");
    let state = service(&folder);
    let message = json!({ "type": "decision:updated", "decision": { "decision_id": "d1", "status": "pending", "made_by": "worker-9f3a77c1-build", "title": concat!("Delete /", "Users/somebody?"), "summary": "rm -rf" } });
    let mut events = happens::read(&message).into_iter().filter_map(|brought| match brought {
        Brings::Event { event, .. } => Some(happens::with_names(&state, event)),
        Brings::List(..) => None,
    });
    assert_eq!(events.next().map(Value::Object), Some(json!({ "on": "needs.you", "id": "d1", "name": "An AI" })), "never the question or the command");
    assert!(happens::read(&json!({ "type": "decision:updated", "decision": { "status": "resolved" } })).is_empty());
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn every_event_word_is_one_the_moments_know() {
    let file: Value = serde_json::from_str(include_str!("../../read-data/what-happens.json")).unwrap();
    let words: HashSet<String> = file["rows"].as_object().unwrap().values().flat_map(|rules| rules.as_array().unwrap()).flat_map(|rule| {
        let names = ["on", "working", "step", "finished", "failed", "needs-you"].iter().map(|name| &rule[*name]).chain([&rule["long"]["on"]]);
        names.filter_map(|word| word.as_str().map(String::from)).collect::<Vec<_>>()
    }).collect();
    let listed = |list: &str| file[list].as_array().unwrap().iter().map(|word| word.as_str().unwrap().to_string()).collect::<HashSet<String>>();
    let (sends, app, told) = (listed("sends"), listed("app"), listed("told"));
    let unknown: Vec<&String> = words.iter().chain(&sends).chain(&told).filter(|word| known().row("events", word).is_none()).collect();
    assert!(unknown.is_empty(), "{unknown:?}");
    assert!(app.iter().all(|on| sends.contains(on) || words.contains(on)), "the app looks for nothing that never comes");
    assert!(told.is_disjoint(&words) && told.is_disjoint(&sends), "said by one, and only by one");
    // Every other event waits for a part of xDive, so nobody is told that it comes.
    let quiet = |on: &str| known().row("events", on).is_some_and(|event| event["told"] != true && !event["waits"].is_null());
    assert!(!words.iter().chain(&sends).chain(&told).any(|on| quiet(on)));
    let waits: Vec<&String> = known().table("events").unwrap().keys().filter(|on| quiet(on)).collect();
    println!("nobody says these yet: {waits:?}");
    assert!(!waits.is_empty() && waits.iter().all(|on| !words.contains(*on)));
}

#[test]
fn a_moment_that_shows_what_nobody_gives_says_so() {
    let shows: Vec<String> = serde_json::from_value(happens::file()["shows"].clone()).unwrap();
    let lives = known().table("lives").unwrap();
    assert!(!shows.is_empty() && shows.iter().all(|name| lives.get(name).is_some_and(|live| live["waits"].is_null())));
    assert!(lives.iter().all(|(name, live)| shows.contains(name) != live["waits"].is_string()));
    let folder = folder("shows");
    let state = service(&folder);
    let waits = |id: &str| ask(&state, "moments_read", json!({ "id": id }))["waits"].clone();
    assert_eq!((waits("freeze-frame"), waits("true-shatter"), waits("photo-booth")), (json!([]), json!([]), json!(["live:camera"])));
    let _ = std::fs::remove_dir_all(&folder);
}

#[test]
fn a_file_from_later_or_a_broken_one_is_never_written_over() {
    let folder = folder("files");
    let path = folder.join(store::FILE);
    std::fs::write(&path, "this is no database, but somebody may want it back, so it is longer than one page of nothing").unwrap();
    let state = service(&folder);
    assert!(ask(&state, "moments_find", json!({}))["problem"].as_str().is_some_and(|words| words.contains("kept in")));
    ask(&state, "moments_make", json!({ "row": coins() }));
    drop(state);
    let aside = std::fs::read_dir(&folder).unwrap().flatten().find(|file| file.file_name().to_string_lossy().starts_with("moments-unreadable")).unwrap();
    assert!(std::fs::read_to_string(aside.path()).unwrap().starts_with("this is no database"));
    assert_eq!(ask(&service(&folder), "moments_read", json!({ "id": "coins" }))["yours"], true, "and a new one is kept");

    crate::memory_store::SqliteConn::open(Some(&path)).unwrap().exec_batch("PRAGMA user_version=99").unwrap();
    let state = service(&folder);
    assert!(ask(&state, "moments_find", json!({}))["problem"].as_str().is_some_and(|words| words.contains("newer xDive")));
    ask(&state, "moments_make", json!({ "row": night() }));
    drop(state);
    let kept = crate::memory_store::SqliteConn::open(Some(&path)).unwrap();
    assert_eq!((kept.query_i64("PRAGMA user_version").unwrap(), kept.query_i64("SELECT COUNT(*) FROM mine").unwrap()), (99, 1));
    let _ = std::fs::remove_dir_all(&folder);
}

/// What this thread used of the processor, in seconds. Other tests run beside this one.
fn used() -> f64 {
    let mut time = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // Safe: it only writes into `time`.
    unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut time) };
    time.tv_sec as f64 + time.tv_nsec as f64 / 1e9
}

#[test]
fn ten_thousand_messages_in_a_minute_cost_little() {
    let folder = folder("flood");
    let state = service(&folder);
    let (_, heard) = state.subscribe_ws();
    ask(&state, "moment:ready", json!({}));
    for n in 0..100 {
        let on = ["message", "work.done", "sale", "needs.you"][n % 4];
        ask(&state, "moments_make", json!({ "row": { "id": format!("row-{n}"), "words": "Something came.", "when": [{ "on": on }], "do": [{ "text": "{name}", "for": 1000 }] } }));
    }
    let mut costs = Vec::new();
    for kind in ["desk:event", "item:put"] {
        let from = used();
        for n in 0..10_000 {
            state.broadcast_ws(&json!({ "type": kind, "event": { "id": format!("{kind}-{n}"), "mine": false, "speaker_name": format!("Person{}", n % 200), "text": "hello" } }));
            if n % 100 == 99 {
                state.moments().catch_up(&state);
                heard.try_iter().for_each(drop);
            }
        }
        costs.push(used() - from);
    }
    println!("10,000 messages: {:.2} s of processor time when 25 rows wait for them, {:.2} s when none does", costs[0], costs[1]);
    // A slow core is slow at both, so the measure is what sending a message costs anyway: a row that waits may cost three times that.
    assert!(costs[0] < 25.0 * 3.0 * costs[1], "{costs:?}");
    let _ = std::fs::remove_dir_all(&folder);
}

// ---- to a friend and back

/// Two services, each with an app that carries: what one says for the other is handed over, with who brought it.
struct Two {
    maya: Arc<ServiceState>,
    juno: Arc<ServiceState>,
    of_maya: Receiver<String>,
    of_juno: Receiver<String>,
}

impl Two {
    fn new(tag: &str) -> Two {
        let (one, other) = (folder(&format!("{tag}-maya")), folder(&format!("{tag}-juno")));
        let (maya, juno) = (service(&one), service(&other));
        let (of_maya, of_juno) = (maya.subscribe_ws().1, juno.subscribe_ws().1);
        for (state, id, name) in [(&maya, "room/juno", "Juno"), (&juno, "room/maya", "Maya")] {
            ask(state, "moment:ready", json!({}));
            ask(state, "moment:people", json!({ "people": [{ "id": id, "name": name, "key": format!("key-of-{name}"), "may": true }], "may_send": true }));
        }
        Two { maya, juno, of_maya, of_juno }
    }

    /// Everything juno's app got, after maya's app carried what maya's service said.
    fn to_juno(&self) -> Vec<Value> {
        for letter in sent(&self.of_maya, "moment:tell") {
            assert_eq!(letter["to"], "room/juno");
            ask(&self.juno, "moment:heard", json!({ "from": "room/maya", "message": letter["message"] }));
        }
        self.of_juno.try_iter().map(|text| serde_json::from_str(&text).unwrap()).collect()
    }

    /// What maya reads in the place where she pressed Send.
    fn said_to_maya(&self, from_juno: &[Value]) -> Vec<String> {
        for letter in from_juno.iter().filter(|one| one["type"] == "moment:tell") {
            ask(&self.maya, "moment:heard", json!({ "from": "room/juno", "message": letter["message"] }));
        }
        sent(&self.of_maya, "moment:answer").iter().map(|one| one["words"].as_str().unwrap().to_string()).collect()
    }
}

fn of<'a>(all: &'a [Value], kind: &str) -> Vec<&'a Value> {
    all.iter().filter(|one| one["type"] == kind).collect()
}

#[test]
fn a_moment_goes_to_a_friend_and_is_stopped() {
    let two = Two::new("there");
    ask(&two.maya, "moments_make", json!({ "row": hooray() }));
    let answer = ask(&two.maya, "moments_send", json!({ "id": "hooray", "to": "juno" }));
    assert_eq!(answer["words"], "“Hooray” is on its way to Juno. They are asked first.");
    let got = two.to_juno();
    assert!(of(&got, "moment:play").is_empty() && of(&got, "moment:words").is_empty(), "nothing before the yes: {got:?}");
    let card = of(&got, "moment:card")[0].clone();
    assert_eq!((&card["words"], &card["name"]), (&json!("Maya is done."), &json!("Maya")));

    ask(&two.juno, "moment:answer", json!({ "from": card["from"], "shown": card["shown"], "choice": "once" }));
    let got = two.to_juno();
    let play = of(&got, "moment:play")[0].clone();
    assert_eq!((&play["by"], &play["from"]["name"], &play["event"]["name"]), (&json!("Maya"), &json!("Maya"), &json!("Maya")));
    assert_eq!(play["most_ms"], 20_000.0, "the stage gets the time of the yes");
    assert_eq!(two.said_to_maya(&got), ["Playing for Juno"]);

    // Escape.
    ask(&two.juno, "moments_stop", json!({}));
    let got = two.to_juno();
    assert_eq!(of(&got, "moment:stop").len(), 1);
    assert_eq!(two.said_to_maya(&got), ["Stopped"]);
    ask(&two.juno, "moment:ended", json!({ "run_key": play["run_key"] }));
    assert!(two.to_juno().is_empty(), "it was over already");
}

#[test]
fn an_always_outlives_a_restart_and_stop_from_ends_it() {
    let two = Two::new("always");
    ask(&two.maya, "moments_make", json!({ "row": hooray() }));
    let send = || ask(&two.maya, "moments_send", json!({ "id": "hooray" }));
    send();
    let got = two.to_juno();
    let card = of(&got, "moment:card")[0].clone();
    ask(&two.juno, "moment:answer", json!({ "from": card["from"], "shown": card["shown"], "choice": "always" }));
    let got = two.to_juno();
    let run_key = of(&got, "moment:play")[0]["run_key"].clone();
    ask(&two.juno, "moment:ended", json!({ "run_key": run_key }));
    let got = two.to_juno();
    assert_eq!(of(&got, "moment:back")[0]["from"], "room/maya");

    // Juno's xDive starts again.
    let folder = std::env::temp_dir().join(format!("xdive-moments-always-juno-{}", std::process::id()));
    let again = service(&folder);
    let (_, heard) = again.subscribe_ws();
    ask(&again, "moment:ready", json!({}));
    ask(&again, "moment:people", json!({ "people": [{ "id": "other-room/maya-2", "name": "Maya", "key": "key-of-Maya", "may": true }], "may_send": true }));
    send();
    let letter = sent(&two.of_maya, "moment:tell").pop().unwrap();
    ask(&again, "moment:heard", json!({ "from": "other-room/maya-2", "message": letter["message"] }));
    assert_eq!(sent(&heard, "moment:play").len(), 1, "her key is known, whatever she is called in this room");
    ask(&again, "moment:stop-from", json!({ "from": "other-room/maya-2" }));
    assert_eq!(sent(&heard, "moment:stop").len(), 1);
    send();
    let letter = sent(&two.of_maya, "moment:tell").pop().unwrap();
    ask(&again, "moment:heard", json!({ "from": "other-room/maya-2", "message": letter["message"] }));
    assert_eq!(sent(&heard, "moment:card").len(), 1, "asked again");
}

#[test]
fn a_friends_row_never_touches_the_persons_own() {
    let two = Two::new("own");
    ask(&two.juno, "moments_make", json!({ "row": coins() }));
    ask(&two.juno, "moment:told", json!({ "event": { "on": "sale", "id": "s1", "name": "Pax", "amount": 25, "shown": "$25" } }));
    let id = of(&two.to_juno(), "moment:play")[0]["run_key"].clone();
    ask(&two.juno, "moment:count", json!({ "row": "coins", "boxes": { "coins": 25 }, "keep": true }));
    ask(&two.juno, "moment:ended", json!({ "run_key": id }));
    ask(&two.maya, "moments_make", json!({ "row": coins() }));
    ask(&two.maya, "moments_send", json!({ "id": "coins" }));
    let card = of(&two.to_juno(), "moment:card")[0].clone();
    ask(&two.juno, "moment:answer", json!({ "from": card["from"], "shown": card["shown"], "choice": "once" }));
    let play = of(&two.to_juno(), "moment:play")[0].clone();
    assert!(play["boxes"].as_object().is_none_or(Map::is_empty), "hers never sees his numbers: {play}");
    let row = play["row"]["id"].clone();
    ask(&two.juno, "moment:count", json!({ "row": row, "boxes": { "coins": 400 }, "keep": true }));
    assert_eq!(ask(&two.juno, "moments_read", json!({ "id": "coins" }))["boxes"], json!({ "coins": 25 }));
}

#[test]
fn an_ai_sends_when_asked_and_never_answers() {
    let two = Two::new("ai");
    ask(&two.maya, "moments_make", json!({ "row": hooray() }));
    let hears = |op: &str, ask: Value| super::op(&two.maya, op, ask.as_object().unwrap(), AN_AI).unwrap()["words"].clone();
    assert_eq!(hears("moments_people", json!({})), "In the room now: Juno.");
    assert_eq!(hears("moments_send", json!({ "id": "hooray", "to": ["Juno"] })), "“Hooray” is on its way to Juno. They are asked first.");
    let card = of(&two.to_juno(), "moment:card")[0].clone();
    assert!(card["by"].as_str().unwrap().starts_with("Maya’s "), "{card}");
    for (op, ask) in [("moment:answer", json!({ "from": card["from"], "shown": card["shown"], "choice": "always" })), ("moment:people", json!({ "people": [] })), ("moment:heard", json!({}))] {
        assert!(refused(&two.juno, op, ask, AN_AI).contains("Only the app"));
    }
    assert!(refused(&two.maya, "moments_send", json!({ "id": "hooray", "to": "Sam" }), AN_AI).contains("In the room now: Juno"));
    ask(&two.maya, "moment:people", json!({ "people": [], "may_send": true }));
    assert_eq!(hears("moments_people", json!({})), "No friend is in the room now.");
    assert!(refused(&two.maya, "moments_send", json!({ "id": "hooray" }), None).starts_with("Nobody is here yet"));
}

/// A clip can show everything that was on the person's screen. Every road an AI has, with one on it.
#[test]
fn an_ai_has_no_road_on_which_a_clip_leaves() {
    let two = Two::new("ai-clip");
    let clip = ask(&two.maya, "moment:piece", json!({ "kind": "video", "name": "The save", "file": "moments-files/ab12.mp4", "ms": 30_000 }))["value"].clone();
    let plays = |id: &str, what: Value| json!({ "id": id, "name": id, "words": "It plays.", "do": [{ "play": what, "for": 1000 }] });
    for row in [plays("clip", clip.clone()), plays("around", json!("moment:clip")), plays("coin", json!("picture:gold-coin"))] {
        ask(&two.maya, "moments_make", json!({ "row": row }));
    }
    sent(&two.of_maya, "moment:tell");
    let only_theirs = "only the person sends it";
    let roads = [
        ("moments_send", json!({ "id": "clip" }), only_theirs),
        ("moments_send", json!({ "id": "clip", "to": ["Juno"] }), only_theirs),
        ("moments_send", json!({ "id": "around", "to": ["Juno"] }), only_theirs),
        ("moments_send", json!({ "id": "coin", "to": ["Juno"], "blanks": { "what": clip } }), only_theirs),
        ("moments_send", json!({ "row": plays("new", clip.clone()), "to": ["Juno"] }), ""),
        ("moments_piece", json!({ "file": "/etc/hosts" }), "Only the person"),
        ("moments_tell", json!({ "event": { "on": "clip.wanted" } }), ""),
        ("moment:told", json!({ "event": { "on": "clip.wanted" } }), "Only the app"),
        ("moment:tell", json!({ "to": "room/juno", "message": { "row": plays("new", clip.clone()) } }), "Only the app"),
        ("moment:answer", json!({ "from": "room/juno", "shown": 1, "choice": "always" }), "Only the app"),
    ];
    for (op, asked, why) in roads {
        let said = refused(&two.maya, op, asked.clone(), AN_AI);
        assert!(said.contains(why), "{op} {asked}: {said}");
        assert!(!two.maya.moments().clipping.load(Ordering::Acquire), "{op} {asked} made a clip");
    }
    // Even discovery must not expose the file.
    for (op, asked) in [("moments_change", json!({ "id": "clip", "put": { "at": "do.0.with.cut", "value": [2000, 5000] } })), ("moments_change", json!({ "id": "clip", "put": { "at": "who", "value": "room" } })), ("moments_play", json!({ "id": "clip" })), ("moments_read", json!({ "id": "clip" })), ("moments_find", json!({ "choices": "video" }))] {
        if let Ok(answer) = super::op(&two.maya, op, asked.as_object().unwrap(), AN_AI) {
            assert!(!answer.to_string().contains("ab12.mp4"), "{op} says where the file is: {answer}");
        }
    }
    assert!(sent(&two.of_maya, "moment:tell").is_empty(), "nothing went to anybody");
}

#[test]
fn a_picture_of_their_own_goes_along_and_leaves_no_file_behind() {
    let two = Two::new("picture");
    let png = std::env::temp_dir().join(format!("xdive-moments-dog-{}.png", std::process::id()));
    std::fs::write(&png, [&b"\x89PNG\r\n\x1a\n"[..], &[7; 500]].concat()).unwrap();
    let dog = ask(&two.maya, "moments_piece", json!({ "file": png, "name": "My dog" }))["value"].clone();
    ask(&two.maya, "moments_make", json!({ "row": { "id": "dog", "name": "Dog", "words": "My dog comes by.", "do": [{ "play": dog, "for": 2000 }] } }));
    ask(&two.maya, "moments_send", json!({ "id": "dog" }));
    let card = of(&two.to_juno(), "moment:card")[0].clone();
    ask(&two.juno, "moment:answer", json!({ "from": card["from"], "shown": card["shown"], "choice": "once" }));
    let play = of(&two.to_juno(), "moment:play")[0].clone();
    let (word, file) = play["pieces"].as_object().unwrap().iter().next().unwrap();
    let file = PathBuf::from(file.as_str().unwrap());
    assert_eq!(std::fs::read(&file).unwrap(), std::fs::read(&png).unwrap());
    assert!(play["row"].to_string().contains(word.as_str()) && !play["row"].to_string().contains("\"picture:my-dog\""), "it can’t be taken for one of his own: {play}");
    assert!(play["data"]["pictures"][word.trim_start_matches("picture:")].is_object());
    ask(&two.juno, "moments_stop", json!({}));
    assert!(!file.exists(), "gone with the moment");
    let _ = std::fs::remove_file(png);
}


#[test]
fn the_service_opens_no_moments_store_for_an_idle_app() {
    let folder = folder("cold");
    let state = service(&folder);
    let moments = state.moments();
    moments.turn(&state);
    ask(&state, "moment:state", json!({"state":{"surprises":"play"}}));
    ask(&state, "moment:people", json!({"people":[]}));
    assert_eq!(ask(&state, "moment:ready", json!({}))["play"], json!([]));
    moments.save();
    assert!(!folder.join(store::FILE).exists());
    let (_, heard) = state.subscribe_ws();
    ask(&state, "moments_make", json!({"row":hooray()}));
    assert!(folder.join(store::FILE).is_file());
    ask(&state, "moments_play", json!({"id":"hooray"}));
    assert_eq!(sent(&heard, "moment:play").len(), 1);
    let _ = std::fs::remove_dir_all(&folder);
}
