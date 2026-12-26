//! A game with friends: asked, begun, and ended. Every rule of the asking has its test here.

use serde_json::{json, Value};

use super::{all, ask, small, the, told, Side};

/// Somebody with these others in the room, each `(id, name, may play)`.
fn in_room(people: &[(&str, &str, bool)]) -> Side {
    let mut side = Side::with("x", "X", None);
    room(&mut side, people);
    side
}

fn room(side: &mut Side, people: &[(&str, &str, bool)]) -> Vec<Value> {
    let people: Vec<Value> = people.iter().map(|(id, name, may)| json!({ "id": id, "name": name, "key": format!("k{id}"), "may": may })).collect();
    side.do_it("friends_people", json!({ "people": people, "may_send": true }))
}

fn row(side: &Side, id: &str) -> Value {
    side.data.row("moments", id).unwrap().clone()
}

/// `me` starts the game `id` of the shipped row `game`, with everybody in the room.
fn start(side: &mut Side, me: &str, id: &str, game: &str) -> Vec<Value> {
    let row = row(side, game);
    side.do_it("friends_send", json!({ "id": id, "row": row, "me": me }))
}

/// The message of `out` that goes to `to`.
fn to<'a>(out: &'a [Value], to: &str) -> &'a Value {
    let found: Vec<&Value> = out.iter().filter(|one| one["c"] == "tell" && one["to"] == to).map(|one| &one["message"]).collect();
    assert_eq!(found.len(), 1, "one message to {to} in {out:#?}");
    found[0]
}

/// The friend presses Play.
fn play(side: &mut Side, from: &str, out: &[Value]) -> Vec<Value> {
    let card = the(out, "card").clone();
    side.say(from, &card, "once")
}

/// Maya asks Juno to sea pong, and Juno says yes.
fn a_game_of_two() -> (Side, Side, Vec<Value>, Vec<Value>) {
    let (mut maya, mut juno) = (Side::with("juno", "Juno", Some("kj")), Side::with("maya", "Maya", Some("km")));
    let asked = start(&mut maya, "Maya", "g1", "sea-pong");
    let card = juno.hear("maya", to(&asked, "juno").clone());
    let yes = play(&mut juno, "maya", &card);
    let begun = maya.hear("juno", to(&yes, "maya").clone());
    let joined = juno.hear("maya", to(&begun, "juno").clone());
    (maya, juno, begun, joined)
}

#[test]
fn a_game_is_asked_for_and_begins_on_both() {
    let (mut maya, mut juno) = (Side::with("juno", "Juno", Some("kj")), Side::with("maya", "Maya", Some("km")));
    // Even somebody whose moments from Maya always play is asked: a game takes the pointer.
    let card = the(&juno.hear("maya", ask("m1", small())), "card").clone();
    juno.say("maya", &card, "always");
    assert_eq!(all(&juno.hear("maya", ask("m2", small())), "play").len(), 1);

    let asked = start(&mut maya, "Maya", "g1", "sea-pong");
    assert!(all(&asked, "game").is_empty(), "nothing starts before a yes");
    let letter = to(&asked, "juno").clone();
    assert_eq!((&letter["game"], &letter["people"], &letter["you"]), (&json!(1), &json!(["Maya", "Juno"]), &json!("Juno")));

    let out = juno.hear("maya", letter);
    assert!(all(&out, "game").is_empty() && all(&out, "play").is_empty(), "{out:#?}");
    let card = the(&out, "card").clone();
    assert_eq!((&card["words"], &card["game"], &card["covers"]), (&json!("Maya wants to play Sea pong"), &json!("g1"), &json!([])));
    let choices: Vec<(&str, &str)> = card["choices"].as_array().unwrap().iter().map(|one| (one["id"].as_str().unwrap(), one["words"].as_str().unwrap())).collect();
    assert_eq!(choices, [("once", "Play"), ("no", "Not now")]);

    let yes = juno.say("maya", &card, "once");
    assert!(all(&yes, "game").is_empty(), "the starter says when it begins");
    assert_eq!((told(&yes), &to(&yes, "maya")["game"]), (vec!["yes"], &json!(1)));

    let out = maya.hear("juno", to(&yes, "maya").clone());
    assert_eq!(the(&out, "answer")["words"], "Juno is in");
    let mine = the(&out, "game");
    assert_eq!((&mine["id"], &mine["me"], &mine["from"], &mine["people"], &mine["players"]), (&json!("g1"), &json!("Maya"), &json!("Maya"), &json!(["Maya", "Juno"]), &json!({ "juno": "Juno" })));

    let out = juno.hear("maya", to(&out, "juno").clone());
    let theirs = the(&out, "game");
    assert_eq!((&theirs["id"], &theirs["me"], &theirs["from"], &theirs["players"]), (&json!("g1"), &json!("Juno"), &json!("Maya"), &json!({ "maya": "Maya" })));
    assert_eq!((juno.friends.playing_together(), maya.friends.playing_together()), (Some("g1"), Some("g1")));
}

#[test]
fn what_the_starter_filled_in_stays_with_them() {
    let (mut maya, mut juno) = (Side::with("juno", "Juno", Some("kj")), Side::with("maya", "Maya", Some("km")));
    // As a service hands it over: what was filled in before is what the row starts with, and what is new is beside it.
    let mut row = row(&maya, "draw-and-guess");
    row["blanks"]["word"]["start"] = json!("xylophone");
    let asked = maya.do_it("friends_send", json!({ "id": "g1", "row": row, "blanks": { "hint": "rhymes with quartz" }, "me": "Maya" }));
    let letter = to(&asked, "juno").clone();
    let text = letter.to_string();
    assert!(!text.contains("xylophone") && !text.contains("quartz"), "{text}");
    assert_eq!(letter["row"]["blanks"]["word"]["start"], "cat", "the word the row shipped with");

    let out = juno.hear("maya", letter);
    let yes = play(&mut juno, "maya", &out);
    let out = maya.hear("juno", to(&yes, "maya").clone());
    let mine = the(&out, "game");
    assert_eq!((&mine["row"]["blanks"]["word"]["start"], &mine["blanks"]["hint"]), (&json!("xylophone"), &json!("rhymes with quartz")));
    assert!(!to(&out, "juno").to_string().contains("xylophone"));
}

#[test]
fn a_go_without_a_yes_starts_nothing() {
    let mut juno = in_room(&[("maya", "Maya", true), ("pax", "Pax", true)]);
    let go = |id: &str, people: Value| json!({ "type": "moment", "say": "go", "id": id, "people": people });
    assert!(juno.hear("maya", go("g1", json!(["Maya", "Juno"]))).is_empty(), "never asked");

    let mut maya = Side::with("juno", "Juno", None);
    let asked = start(&mut maya, "Maya", "g1", "sea-pong");
    let out = juno.hear("maya", to(&asked, "juno").clone());
    assert!(juno.hear("maya", go("g1", json!(["Maya", "Juno"]))).is_empty(), "asked, not answered");
    play(&mut juno, "maya", &out);
    assert!(juno.hear("pax", go("g1", json!(["Maya", "Juno"]))).is_empty(), "somebody else");
    assert!(juno.hear("maya", go("g2", json!(["Maya", "Juno"]))).is_empty(), "another game");
    assert!(juno.hear("maya", go("g1", json!(["Maya", "Juno", "Mallory"]))).is_empty(), "somebody who wasn't asked");
    assert!(juno.hear("maya", go("g1", json!(["Juno", "Maya"]))).is_empty(), "another starter");
    assert!(juno.hear("maya", go("g1", json!(["Maya"]))).is_empty(), "without the person");
    assert_eq!(all(&juno.hear("maya", go("g1", json!(["Maya", "Juno"]))), "game").len(), 1);
    assert!(juno.hear("maya", go("g1", json!(["Maya", "Juno"]))).is_empty(), "once");
}

#[test]
fn a_room_begins_when_enough_are_there_and_waits_ten_seconds_for_the_rest() {
    let mut maya = in_room(&[("a", "Juno", true), ("b", "Juno", true), ("c", "Pax", true)]);
    let asked = start(&mut maya, "Maya", "g1", "tug");
    let letter = to(&asked, "b");
    assert_eq!((&letter["people"], &letter["you"]), (&json!(["Maya", "Juno", "Juno 2", "Pax"]), &json!("Juno 2")), "each name once");

    let yes = |answer: &str| json!({ "type": "moment", "say": "answer", "game": 1, "id": "g1", "answer": answer });
    let out = maya.hear("a", yes("yes"));
    assert!(all(&out, "game").is_empty(), "two are still thinking: {out:#?}");
    maya.now += 9_999;
    assert!(all(&maya.do_it("friends_due", json!({})), "game").is_empty());
    maya.now += 1;
    let out = maya.do_it("friends_due", json!({}));
    assert_eq!(the(&out, "game")["people"], json!(["Maya", "Juno"]));
    assert_eq!(to(&out, "a")["say"], "go");

    // Who says yes later is told that it has begun.
    let out = maya.hear("b", yes("yes"));
    assert_eq!(to(&out, "b")["say"], "late");
    assert!(all(&out, "game").is_empty() && all(&out, "answer").is_empty());

    let mut late = Side::with("maya", "Maya", None);
    let mut other = Side::with("late", "Juno", None);
    let asked = start(&mut other, "Maya", "g1", "tug");
    let card = late.hear("maya", to(&asked, "late").clone());
    play(&mut late, "maya", &card);
    let out = late.hear("maya", json!({ "type": "moment", "say": "late", "id": "g1" }));
    assert_eq!(the(&out, "words")["words"], "Maya’s game has already begun");
    assert_eq!(late.friends.playing_together(), None);
}

#[test]
fn a_yes_counts_once_and_only_from_who_was_asked() {
    let mut maya = in_room(&[("a", "Juno", true), ("b", "Kim", true)]);
    start(&mut maya, "Maya", "g1", "tug");
    let answer = |answer: &str| json!({ "type": "moment", "say": "answer", "game": 1, "id": "g1", "answer": answer });
    maya.hear("a", answer("yes"));
    assert!(maya.hear("a", answer("yes")).is_empty(), "twice");
    // Pax came into the room after the asking.
    room(&mut maya, &[("a", "Juno", true), ("b", "Kim", true), ("c", "Pax", true)]);
    assert!(maya.hear("c", answer("yes")).is_empty(), "never asked");
    assert_eq!(the(&maya.hear("b", answer("not-now")), "game")["people"], json!(["Maya", "Juno"]));
}

#[test]
fn a_room_begins_at_once_when_nobody_is_still_thinking() {
    let mut maya = in_room(&[("a", "Juno", true), ("b", "Kim", true)]);
    start(&mut maya, "Maya", "g1", "tug");
    let answer = |answer: &str| json!({ "type": "moment", "say": "answer", "game": 1, "id": "g1", "answer": answer });
    maya.hear("a", answer("yes"));
    let out = maya.hear("b", answer("not-now"));
    assert_eq!((the(&out, "game")["people"].clone(), the(&out, "answer")["words"].clone()), (json!(["Maya", "Juno"]), json!("Not now")));
}

#[test]
fn nobody_who_may_only_watch_plays_or_asks() {
    let mut maya = in_room(&[("a", "Juno", false)]);
    let shipped = row(&maya, "sea-pong");
    assert_eq!(maya.try_it("friends_send", json!({ "id": "g1", "row": shipped, "me": "Maya" })), Err("Juno can only watch here".into()));
    room(&mut maya, &[("a", "Juno", false), ("b", "Kim", true)]);
    let asked = start(&mut maya, "Maya", "g1", "sea-pong");
    assert!(all(&asked, "tell").iter().all(|one| one["to"] == "b"), "{asked:#?}");
    let out = maya.hear("a", json!({ "type": "moment", "say": "answer", "game": 1, "id": "g1", "answer": "yes" }));
    assert!(out.is_empty(), "a yes of somebody who watches: {out:#?}");

    // Their invitation is not even shown.
    let mut juno = in_room(&[("a", "Maya", false)]);
    let mut other = Side::with("juno", "Juno", None);
    let asked = start(&mut other, "Maya", "g2", "sea-pong");
    assert!(juno.hear("a", to(&asked, "juno").clone()).is_empty());

    // Whoever may only watch here can't join.
    let mut juno = Side::with("maya", "Maya", None);
    juno.do_it("friends_people", json!({ "people": [{ "id": "maya", "name": "Maya", "may": true }], "may_send": false }));
    let out = juno.hear("maya", to(&asked, "juno").clone());
    assert!(all(&out, "card").is_empty());
    assert_eq!(told(&out), ["not-now"]);
}

#[test]
fn an_older_app_is_said_to_not_know_games() {
    let mut maya = Side::with("juno", "Juno", None);
    start(&mut maya, "Maya", "g1", "sea-pong");
    // It took the invitation for a moment and played it.
    let out = maya.hear("juno", json!({ "type": "moment", "say": "answer", "id": "g1", "answer": "playing" }));
    assert_eq!(the(&out, "answer")["words"], "Juno’s app doesn’t know games yet");
    assert_eq!(to(&out, "juno")["say"], "stop");
    assert!(all(&out, "game").is_empty());
    assert_eq!(maya.friends.playing_together(), None);
}

#[test]
fn two_who_ask_each_other_at_once_get_one_game() {
    for (first, second) in [("a1", "b1"), ("b1", "a1")] {
        let (mut maya, mut juno) = (Side::with("juno", "Juno", None), Side::with("maya", "Maya", None));
        let mayas = start(&mut maya, "Maya", first, "sea-pong");
        let junos = start(&mut juno, "Juno", second, "tug");
        let at_juno = juno.hear("maya", to(&mayas, "juno").clone());
        let at_maya = maya.hear("juno", to(&junos, "maya").clone());
        let (winner, loser, card, quiet) = if first < second { ("maya", &mut juno, at_juno, at_maya) } else { ("juno", &mut maya, at_maya, at_juno) };
        assert!(quiet.is_empty(), "the smaller id waits for its answer: {quiet:#?}");
        // The other takes its own back and is asked.
        assert_eq!(to(&card, winner)["say"], "stop", "{card:#?}");
        assert_eq!(all(&card, "card").len(), 1);
        assert_eq!(loser.friends.playing_together(), None);
        play(loser, winner, &card);
        assert_eq!(loser.friends.playing_together(), Some("a1"));
    }
}

#[test]
fn one_game_at_a_time() {
    let (mut maya, mut juno, ..) = a_game_of_two();
    let shipped = row(&maya, "tug");
    assert_eq!(maya.try_it("friends_send", json!({ "id": "g2", "row": shipped })), Err("Finish this game first".into()));

    let mut pax = Side::with("juno", "Juno", None);
    let asked = start(&mut pax, "Pax", "g3", "tug");
    room(&mut juno, &[("maya", "Maya", true), ("pax", "Pax", true)]);
    let out = juno.hear("pax", to(&asked, "juno").clone());
    assert!(all(&out, "card").is_empty());
    assert_eq!(told(&out), ["in-a-game"]);
    assert_eq!(the(&pax.hear("juno", to(&out, "pax").clone()), "answer")["words"], "Juno is in another game");

    // Somebody who has asked is answered first.
    let mut juno = Side::with("maya", "Maya", None);
    let mut other = Side::with("juno", "Juno", None);
    let asked = start(&mut other, "Maya", "g5", "tug");
    juno.hear("maya", to(&asked, "juno").clone());
    let shipped = row(&juno, "sea-pong");
    assert_eq!(juno.try_it("friends_send", json!({ "id": "g6", "row": shipped })), Err("Maya already asked you".into()));
}

#[test]
fn an_invitation_that_is_broken_asks_nothing() {
    let mut maya = Side::with("juno", "Juno", None);
    let good = to(&start(&mut maya, "Maya", "g1", "sea-pong"), "juno").clone();
    let broken = |change: &dyn Fn(&mut Value)| {
        let mut letter = good.clone();
        change(&mut letter);
        let mut juno = Side::with("maya", "Maya", None);
        let out = juno.hear("maya", letter);
        assert!(all(&out, "card").is_empty() && all(&out, "game").is_empty(), "{out:#?}");
        assert_eq!(juno.friends.playing_together(), None);
    };
    broken(&|letter| letter["people"] = Value::Null);
    broken(&|letter| letter["people"] = json!(["Maya", "Pax"]));
    broken(&|letter| letter["people"] = json!(["Maya", "Juno", "Juno"]));
    broken(&|letter| letter["you"] = json!("Maya"));
    broken(&|letter| letter["row"] = json!("sea-pong"));
    broken(&|letter| letter["row"] = json!({ "id": "x" }));
    broken(&|letter| letter["row"] = small());
    broken(&|letter| letter["id"] = json!(7));
    broken(&|letter| letter["id"] = json!("../../launch"));
    broken(&|letter| letter["pieces"] = json!({ "sound:boo": "iVBORw0KGgo" }));
    broken(&|letter| letter["row"]["do"][0]["play"] = json!("https://evil.example/x"));

    // Words about a game with the id of something else change nothing.
    let (mut maya, mut juno, ..) = a_game_of_two();
    for say in ["stop", "late"] {
        assert!(juno.hear("maya", json!({ "type": "moment", "say": say, "id": "m1" })).is_empty());
    }
    assert!(maya.hear("juno", json!({ "type": "moment", "say": "stop", "id": "g1" })).is_empty(), "only the starter ends it by saying so");
    assert_eq!((juno.friends.playing_together(), maya.friends.playing_together()), (Some("g1"), Some("g1")));
}

#[test]
fn no_game_starts_over_a_call() {
    let (mut maya, mut juno) = (Side::with("juno", "Juno", None), Side::with("maya", "Maya", None));
    let asked = start(&mut maya, "Maya", "g1", "sea-pong");

    juno.state = json!({ "busy": ["call"] });
    let out = juno.hear("maya", to(&asked, "juno").clone());
    assert!(all(&out, "card").is_empty(), "{out:#?}");
    assert_eq!(told(&out), ["waiting"]);
    juno.state = json!({ "busy": [] });
    let out = juno.do_it("friends_due", json!({}));
    // A call that begins while the card is up takes the card away, and no game begins.
    juno.state = json!({ "busy": ["call"] });
    let card = the(&out, "card").clone();
    let out = juno.say("maya", &card, "once");
    assert_eq!((told(&out), all(&out, "card-gone").len()), (vec!["waiting"], 1));
    juno.state = json!({ "busy": [] });
    let out = juno.do_it("friends_due", json!({}));
    let yes = play(&mut juno, "maya", &out);

    // The starter's Mac asks for a password meanwhile: it waits for them.
    maya.state = json!({ "busy": ["password"] });
    let out = maya.hear("juno", to(&yes, "maya").clone());
    assert!(all(&out, "game").is_empty() && all(&out, "tell").is_empty(), "{out:#?}");
    maya.state = json!({ "busy": [] });
    maya.now += 10_000;
    let out = maya.do_it("friends_due", json!({}));
    assert_eq!(all(&out, "game").len(), 1);

    // And the friend went into one between the yes and the go.
    juno.state = json!({ "busy": ["call"] });
    let out = juno.hear("maya", to(&out, "juno").clone());
    assert!(all(&out, "game").is_empty());
    assert_eq!(to(&out, "maya")["k"], "bye");
}

/// Juno, asked by Maya to a game with `people`, on a computer that is busy like this, with these in the room.
fn asked_while(state: Value, here: Value, people: &[&str]) -> Vec<Value> {
    let mut maya = Side::with("juno", "Juno", None);
    let mut letter = to(&start(&mut maya, "Maya", "g1", "tug"), "juno").clone();
    letter["people"] = json!(people);
    let mut juno = Side::with("maya", "Maya", None);
    juno.do_it("friends_people", json!({ "people": here, "may_send": true }));
    juno.state = state;
    juno.hear("maya", letter)
}

#[test]
fn whoever_starts_it_pressed_just_now() {
    let shipped = row(&Side::with("juno", "Juno", None), "sea-pong");
    let start_while = |state: Value, by: Value| {
        let mut maya = Side::with("juno", "Juno", None);
        maya.state = state;
        maya.try_it("friends_send", json!({ "id": "g1", "row": shipped, "me": "Maya", "by": by }))
    };
    // A call, a show, a share and focus hold nothing back for them, from the press to the beginning.
    for state in [json!({ "busy": ["call"] }), json!({ "busy": ["show"] }), json!({ "busy": ["sharing"] }), json!({ "busy": ["own-room"] }), json!({ "busy": [], "surprises": "later" }), json!({ "busy": [], "surprises": "skip" })] {
        assert!(start_while(state.clone(), Value::Null).is_ok(), "{state}");
        let (mut maya, mut juno) = (Side::with("juno", "Juno", None), Side::with("maya", "Maya", None));
        maya.state = state.clone();
        let asked = start(&mut maya, "Maya", "g1", "sea-pong");
        let card = juno.hear("maya", to(&asked, "juno").clone());
        let yes = play(&mut juno, "maya", &card);
        assert_eq!(all(&maya.hear("juno", to(&yes, "maya").clone()), "game").len(), 1, "{state}");
    }
    for busy in ["password", "asleep"] {
        assert_eq!(start_while(json!({ "busy": [busy] }), Value::Null), Err("Not while a password is on the screen".into()), "{busy}");
    }
    // An AI of theirs pressed nothing.
    for busy in ["call", "show", "sharing"] {
        assert_eq!(start_while(json!({ "busy": [busy] }), json!("Nova")), Err("Not during a call, a show or screen sharing".into()), "{busy}");
    }
    assert!(start_while(json!({ "busy": ["own-room"] }), json!("Nova")).is_ok(), "only Juno watches, and Juno plays");
}

#[test]
fn a_share_only_the_players_watch_holds_no_game_back() {
    let person = |id: &str, name: &str| json!({ "id": id, "name": name, "key": format!("k{id}"), "may": true });
    let own = || json!({ "busy": ["own-room"] });
    let is_asked = |out: &[Value]| all(out, "card").len() == 1;
    let two = ["Maya", "Juno"];
    assert!(is_asked(&asked_while(own(), json!([person("maya", "Maya")]), &two)), "the only one who watches is the starter");
    assert!(is_asked(&asked_while(own(), json!([person("maya", "Maya"), person("kim", "Kim")]), &["Maya", "Juno", "Kim"])), "the third plays too");

    // Somebody else watches: also somebody who may do nothing else, or who took the name of a player.
    let watcher = json!({ "id": "pax", "name": "Pax", "key": "kpax", "may": false });
    for (out, why) in [
        (asked_while(own(), json!([person("maya", "Maya"), watcher]), &two), "somebody who only watches"),
        (asked_while(own(), json!([person("maya", "Maya"), person("kim", "Kim")]), &two), "somebody who doesn't play"),
        (asked_while(own(), json!([person("maya", "Maya"), person("x", "Juno")]), &two), "somebody called like the person"),
        (asked_while(own(), json!([person("maya", "Maya"), person("kim", "Kim"), person("x", "Kim")]), &["Maya", "Juno", "Kim"]), "two of one name"),
    ] {
        assert!(!is_asked(&out) && told(&out) == ["waiting"], "{why}: {out:#?}");
    }
    // Somebody in another room sees nothing of it.
    let elsewhere = json!({ "id": "pax", "name": "Pax", "key": "kpax", "may": true, "watches": false });
    assert!(is_asked(&asked_while(own(), json!([person("maya", "Maya"), elsewhere]), &two)));

    // Every other reason counts, whoever watches, and beside a share of the own room too.
    for state in [json!({ "busy": ["sharing"] }), json!({ "busy": ["own-room", "sharing"] }), json!({ "busy": ["own-room", "call"] }), json!({ "busy": ["show"] }), json!({ "busy": ["own-room"], "surprises": "later" })] {
        let out = asked_while(state.clone(), json!([person("maya", "Maya")]), &two);
        assert!(!is_asked(&out) && told(&out) == ["waiting"], "{state}: {out:#?}");
    }
}

#[test]
fn somebody_who_begins_to_watch_holds_it_back_until_they_leave() {
    let (mut maya, mut juno) = (Side::with("juno", "Juno", None), Side::with("maya", "Maya", Some("kmaya")));
    juno.state = json!({ "busy": ["own-room"] });
    let asked = start(&mut maya, "Maya", "g1", "sea-pong");
    let card = juno.hear("maya", to(&asked, "juno").clone());
    let card = the(&card, "card").clone();
    room(&mut juno, &[("maya", "Maya", true), ("pax", "Pax", false)]);
    let out = juno.say("maya", &card, "once");
    assert_eq!((told(&out), all(&out, "card-gone").len()), (vec!["waiting"], 1), "{out:#?}");
    assert!(all(&juno.do_it("friends_due", json!({})), "card").is_empty());
    room(&mut juno, &[("maya", "Maya", true)]);
    let out = juno.do_it("friends_due", json!({}));
    let yes = play(&mut juno, "maya", &out);
    let begun = maya.hear("juno", to(&yes, "maya").clone());
    // And between the yes and the beginning.
    room(&mut juno, &[("maya", "Maya", true), ("pax", "Pax", false)]);
    let out = juno.hear("maya", to(&begun, "juno").clone());
    assert!(all(&out, "game").is_empty());
    assert_eq!(to(&out, "maya")["k"], "bye");
}

#[test]
fn nobody_is_waited_for_without_end() {
    let (mut maya, mut juno) = (Side::with("juno", "Juno", None), Side::with("maya", "Maya", None));
    let asked = start(&mut maya, "Maya", "g1", "sea-pong");
    juno.hear("maya", to(&asked, "juno").clone());
    juno.now += 120_000;
    let out = juno.do_it("friends_due", json!({}));
    assert_eq!((told(&out), all(&out, "card-gone").len()), (vec!["not-now"], 1));

    maya.now += 120_000;
    let out = maya.do_it("friends_due", json!({}));
    assert_eq!(to(&out, "juno")["say"], "stop");
    assert_eq!(maya.friends.playing_together(), None);
}

#[test]
fn who_leaves_is_out() {
    let (mut maya, mut juno, ..) = a_game_of_two();
    let out = room(&mut maya, &[]);
    assert_eq!((&the(&out, "game-left")["name"], &the(&out, "game-left")["id"]), (&json!("Juno"), &json!("g1")));
    let out = room(&mut juno, &[]);
    assert_eq!(the(&out, "game-left")["name"], "Maya");

    // Before it began: the starter leaves, and the card goes.
    let (mut maya, mut juno) = (Side::with("juno", "Juno", None), Side::with("maya", "Maya", None));
    let asked = start(&mut maya, "Maya", "g2", "sea-pong");
    juno.hear("maya", to(&asked, "juno").clone());
    assert_eq!(all(&room(&mut juno, &[]), "card-gone").len(), 1);
    assert_eq!(all(&room(&mut maya, &[]), "game").len(), 0);
    assert_eq!(maya.friends.playing_together(), None);

    // Somebody who may only watch now is out too.
    let (mut maya, ..) = a_game_of_two();
    let out = room(&mut maya, &[("juno", "Juno", false)]);
    assert_eq!(all(&out, "game-left").len(), 1);
}

#[test]
fn stopping_ends_it_for_the_others() {
    // The starter's own hand: everybody is told.
    let (mut maya, mut juno, ..) = a_game_of_two();
    let out = maya.do_it("friends_over", json!({ "run_key": "g1", "stopped": true }));
    assert_eq!(to(&out, "juno")["say"], "stop");
    assert_eq!(the(&juno.hear("maya", to(&out, "juno").clone()), "game-stop")["id"], "g1");
    assert_eq!(juno.friends.playing_together(), None);

    // A friend's own hand: they leave.
    let (_, mut juno, ..) = a_game_of_two();
    let out = juno.do_it("friends_over", json!({ "run_key": "g1", "stopped": true }));
    assert_eq!(to(&out, "maya")["k"], "bye");

    // A game that ran to its end ends by itself everywhere: nobody's is cut short.
    let (mut maya, mut juno, ..) = a_game_of_two();
    assert!(maya.do_it("friends_over", json!({ "run_key": "g1" })).is_empty());
    assert!(juno.do_it("friends_over", json!({ "run_key": "g1" })).is_empty());
    assert_eq!((juno.friends.playing_together(), maya.friends.playing_together()), (None, None));

    // Stop, everything; and stop everything from them.
    for ask in [json!({}), json!({ "from": "maya" })] {
        let (_, mut juno, ..) = a_game_of_two();
        let out = juno.do_it("friends_stop", ask);
        assert_eq!((to(&out, "maya")["k"].clone(), all(&out, "game-stop").len()), (json!("bye"), 1), "{out:#?}");
    }
}
