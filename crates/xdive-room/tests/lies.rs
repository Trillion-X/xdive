//! One test for each lie a changed client could tell, and what it gains: nothing.
mod common;
use common::*;
use serde_json::json;
use xdive_room::{Answers, May, Message, Room, Told, Words};

/// Host with a screen open to all; ana and ben may draw.
fn setup() -> Room {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    bring(&mut room, "ben", "draw");
    offer(&mut room, "host-mac", "screen", true, true);
    room
}

#[test]
fn it_is_from_someone_else() {
    let lie = Message::read(r#"{"id":"1","from":"host","name":"end","ask":true}"#).unwrap_err();
    assert!(lie.contains("unknown field `from`"), "{lie}");
    let mut room = setup();
    let out = done(room.hear("ana", message(None, "hi", json!({ "from": "host" })), 1));
    assert!(told(&out, "ben").iter().any(|what| matches!(what, Told::Said(said) if said.from == "ana")));
    refused(room.hear("a-device-nobody-checked", message(None, "hi", json!(1)), 1), "not in the room");
}

#[test]
fn it_is_only_something_said_when_it_wants_something_done() {
    let mut room = setup();
    let out = done(room.hear("ana", message(Some("screen"), "delete_everything", json!({ "do": true, "ask": true, "approved_by": "host" })), 1));
    assert!(acts(&out).is_empty());
    assert!(told(&out, "host-mac").iter().all(|what| matches!(what, Told::Said(_))));
    // Not even when it borrows the names the room itself uses.
    for name in ["do", "yes", "end", "remove", "stop", "answered"] {
        let out = done(room.hear("ana", message(None, name, json!({ "who": "ben" })), 1));
        assert!(out.tell.iter().all(|tell| matches!(tell.what, Told::Said(_))) && out.close.is_empty());
    }
}

#[test]
fn it_is_an_ask_when_it_is_only_something_said() {
    let mut room = setup();
    let out = done(room.hear("ana", ask(Some("screen"), "draw_circle", json!(1)), 1));
    assert!(acts(&out).is_empty());
    assert!(told(&out, "ben").is_empty(), "it reaches fewer people, not more");
}

#[test]
fn it_says_something_about_the_room_to_get_around_a_thing() {
    let mut room = setup();
    offer(&mut room, "host-mac", "quiet", true, false);
    let out = done(room.hear("ana", message(None, "stroke", json!({ "about": "quiet" })), 1));
    let Told::Said(said) = told(&out, "ben")[0] else { panic!() };
    assert_eq!(said.message.about, None, "it can only show as said about the room");
}

#[test]
fn it_already_has_a_yes() {
    let mut room = setup();
    refused(yes(&mut room, "ana", "ana", "screen", "run", None, 1), "Only the owner");
    refused(yes(&mut room, "ana", "ben", "screen", "run", None, 1), "Only the owner");
    let held = number(&done(room.hear("ana", ask(Some("screen"), "run", json!(1)), 1)));
    refused(op(&mut room, "ana", "yes", json!({ "ask": held }), 1), "for you to decide");
    // Deciding cannot be handed on, even by a host who tries.
    for name in ["yes", "withdraw"] {
        done(op(&mut room, "host-mac", "yes", json!({ "who": "ana", "about": null, "may": { "ask": name }, "until": null }), 1));
    }
    refused(yes(&mut room, "ana", "ana", "screen", "run", None, 1), "Only the owner");
}

#[test]
fn it_swaps_an_ask_after_the_owner_saw_it() {
    let mut room = setup();
    let nice = Message { id: "same".into(), ..ask(Some("screen"), "run", json!("nice")) };
    let nasty = Message { body: json!("nasty").into(), ..nice.clone() };
    let shown = number(&done(room.hear("ana", nice, 1)));
    done(op(&mut room, "ana", "withdraw", json!({ "ask": shown }), 2));
    done(room.hear("ana", nasty, 2));
    refused(op(&mut room, "host-mac", "yes", json!({ "ask": shown }), 3), "no waiting ask");
}

#[test]
fn it_answers_for_the_owner() {
    let mut room = setup();
    done(yes(&mut room, "host-mac", "ana", "screen", "run", None, 1));
    let n = number(&done(room.hear("ana", ask(Some("screen"), "run", json!(1)), 1)));
    refused(room.hear("ben", answer("screen", n, json!("fake")), 2), "no running ask");
    let out = done(room.hear("ben", Message { answers: Some(Answers::Message("m".into())), ..message(Some("screen"), "answer", json!("fake")) }, 2));
    assert!(told(&out, "ana").iter().all(|what| matches!(what, Told::Said(_))), "never as an answer");
    done(room.hear("host-mac", answer("screen", n, json!("real")), 3));
    refused(room.hear("host-mac", answer("screen", n, json!("again")), 3), "no running ask");
}

#[test]
fn it_wants_a_private_answer_that_is_not_its_own() {
    let mut room = setup();
    done(yes(&mut room, "host-mac", "ana", "screen", "run", None, 1));
    let private = |message: Message| Message { private: true, ..message };
    refused(room.hear("ana", private(Message { show: Some("screen".into()), ..ask(Some("screen"), "run", json!(1)) }), 1), "cannot also show");
    let asked = done(room.hear("ana", private(ask(Some("screen"), "run", json!(1))), 1));
    let n = number(&asked);
    assert!(told(&asked, "ben").is_empty());
    // The same words as for a number that never was.
    let try_it = |room: &mut Room, n| room.hear("ben", private(answer("screen", n, json!("fake"))), 1);
    let (real, made_up) = (try_it(&mut room, n), try_it(&mut room, 99));
    assert!(real.refused.is_some() && real == made_up);
    refused(op(&mut room, "ben", "withdraw", json!({ "ask": n }), 1), "no open ask");
    let out = done(room.hear("host-mac", answer("screen", n, json!("hers")), 1));
    assert!(told(&out, "ben").is_empty());
}

#[test]
fn it_types_into_what_someone_else_is_running() {
    let mut room = setup();
    offer(&mut room, "host-mac", "other", true, true);
    done(yes(&mut room, "host-mac", "ana", "screen", "run", None, 1));
    done(yes(&mut room, "host-mac", "ben", "screen", "run", None, 1));
    let n = number(&done(room.hear("ana", ask(Some("screen"), "run", json!(1)), 1)));
    let into = |thing: &str, n| Message { into: Some(n), ..ask(Some(thing), "run", json!("rm")) };
    let (real, made_up) = (room.hear("ben", into("screen", n), 1), room.hear("ben", into("screen", 99), 1));
    refused(real.clone(), "no running ask of yours");
    assert_eq!(real, made_up, "no hint that it exists");
    // Not even the thing's owner, and the asker only on the same thing.
    refused(room.hear("host-mac", into("screen", n), 1), "no running ask of yours");
    refused(room.hear("ana", into("other", n), 1), "no running ask of yours");
    // Its output goes where the first ask said, so it cannot claim otherwise.
    refused(room.hear("ana", Message { private: true, ..into("screen", n) }, 1), "chosen with the first");
    refused(room.hear("ana", Message { into: Some(n), ..message(Some("screen"), "note", json!(1)) }, 1), "Only an ask");
}

#[test]
fn it_comes_in_as_someone_else() {
    let mut room = setup();
    done(op(&mut room, "host-mac", "invite", json!({ "id": "link", "who": null, "with": null, "see": true, "until": null }), 1));
    refused(room.join("x", "ben", Words::default(), Some("link"), 1), "already known");
    refused(room.join("x", "host", Words::default(), Some("link"), 1), "already known");
    refused(room.join("x", "stranger", Words::default(), None, 1), "need an invite");
    done(op(&mut room, "host-mac", "invite", json!({ "id": "for-cy", "who": "cy", "with": null, "see": true, "until": null }), 1));
    refused(room.join("x", "cy", Words::default(), Some("link"), 1), "not for");
    refused(room.join("x", "stranger", Words::default(), Some("for-cy"), 1), "not for");
    refused(room.join("ana", "cy", Words::default(), Some("for-cy"), 1), "already here as someone else");
}

#[test]
fn it_holds_the_invite_of_someone_already_known() {
    let mut room = setup();
    for inside in [true, false] {
        if !inside {
            done(room.leave("ana", 1));
        }
        refused(room.join("x", "ana", Words::default(), Some("for-ana"), 1), "does not prove you are them");
        refused(op(&mut room, "host-mac", "invite", json!({ "id": "n", "who": "ana", "with": null, "see": true, "until": null }), 1), "needs no invite");
    }
    refused(room.join("x", "host", Words::default(), Some("for-ana"), 1), "does not prove");
    done(room.join("ana", "ana", Words::default(), None, 1));
}

#[test]
fn it_hides_whom_it_came_with_or_blames_someone_else() {
    let mut room = setup();
    done(op(&mut room, "host-mac", "yes", json!({ "who": "ana", "about": null, "may": { "ask": "invite" }, "until": null }), 1));
    let invite = |with: serde_json::Value| json!({ "id": "1", "who": null, "with": with, "see": true, "until": null });
    refused(op(&mut room, "ana", "invite", invite(json!(null)), 1), "comes with you");
    refused(op(&mut room, "ana", "invite", invite(json!("ben")), 1), "comes with you");
    refused(op(&mut room, "ana", "invite", json!({ "id": "1", "who": null, "see": true, "until": null }), 1), "missing field `with`");
    refused(op(&mut room, "host-mac", "invite", invite(json!("nobody")), 1), "not known here");
    done(op(&mut room, "ana", "invite", invite(json!("ana")), 1));
    done(room.join("x", "ai", json!({ "with": "ben" }).into(), Some("1"), 1));
    assert_eq!(room.view("host").unwrap().people[0].with.as_deref(), Some("ana"), "its own words change nothing");
}

#[test]
fn it_comes_in_on_the_device_an_owner_left() {
    let mut room = setup();
    offer(&mut room, "ana", "hers", true, true);
    done(yes(&mut room, "ana", "host", "hers", "run", None, 1));
    done(room.leave("ana", 2));
    done(room.join("ana", "ben", Words::default(), None, 2));
    refused(room.hear("host-mac", ask(Some("hers"), "run", json!("private")), 3), "not here now");
}

#[test]
fn it_calls_itself_the_host() {
    let mut room = setup();
    done(room.join("ana", "ana", json!({ "host": true, "owner_of": "screen", "belongs_to": "host" }).into(), None, 1));
    refused(op(&mut room, "ana", "end", json!(null), 1), "yes to \"end\"");
    assert!(!room.may("ana", Some("screen"), &may_ask("run")));
}

#[test]
fn it_uses_a_right_to_invite_to_become_someone_or_get_more() {
    let mut room = setup();
    bring(&mut room, "vera", "view");
    for who in ["ana", "vera"] {
        done(op(&mut room, "host-mac", "yes", json!({ "who": who, "about": null, "may": { "ask": "invite" }, "until": null }), 1));
    }
    let invite = |id: &str, who: &str, with: Option<&str>, say: bool, may: &[&str]| json!({ "id": id, "who": who, "with": with, "see": true, "say": say, "room": may, "until": null });
    refused(op(&mut room, "ana", "invite", invite("1", "ben", Some("ana"), true, &[]), 1), "already known");
    refused(op(&mut room, "ana", "invite", invite("1", "host", Some("ana"), true, &[]), 1), "needs no invite");
    refused(op(&mut room, "ana", "invite", invite("1", "new", Some("ana"), true, &["remove"]), 1), "more than you may");
    refused(op(&mut room, "vera", "invite", invite("1", "new", Some("vera"), true, &[]), 1), "more than you may");
    // Ana takes a name first; the host then invites the real person, and Ana's copy stops working.
    done(op(&mut room, "ana", "invite", invite("anas", "zoe", Some("ana"), true, &[]), 1));
    done(op(&mut room, "host-mac", "invite", invite("real", "zoe", None, true, &[]), 1));
    refused(op(&mut room, "ana", "invite", invite("2", "zoe", Some("ana"), true, &[]), 1), "Only host can invite zoe");
    refused(room.join("x", "zoe", Words::default(), Some("anas"), 1), "closed");
}

#[test]
fn it_takes_over_a_thing_or_its_old_yes() {
    let mut room = setup();
    refused(op(&mut room, "ana", "offer", json!({ "id": "screen" }), 1), "used by someone else");
    done(yes(&mut room, "host-mac", "ben", "screen", "run", None, 1));
    done(op(&mut room, "host-mac", "remove", json!({ "thing": "screen" }), 2));
    offer(&mut room, "ana", "screen", true, true);
    assert!(!room.may("ben", Some("screen"), &may_ask("run")));
    assert!(!room.may("host", Some("screen"), &may_ask("run")), "the host has no yes on other people's things either");
}

#[test]
fn it_looks_for_or_watches_what_it_may_not_see() {
    let mut room = setup();
    offer(&mut room, "host-mac", "hidden", false, false);
    let why = |out: xdive_room::Outcome| out.refused.unwrap().replace("hidden", "?").replace("absent", "?");
    for asks in [true, false] {
        let try_it = |room: &mut Room, thing| why(room.hear("ana", Message { ask: asks, ..message(Some(thing), "x", json!(1)) }, 1));
        assert_eq!(try_it(&mut room, "hidden"), try_it(&mut room, "absent"), "no hint that it exists");
    }
    let out = done(op(&mut room, "ana", "watch", json!({ "hidden": null }), 1));
    assert!(told(&out, "host-mac").is_empty());
}

#[test]
fn it_comes_back_to_get_a_right_it_lost() {
    let mut room = setup();
    for may in [json!("see"), json!("say"), json!({ "ask": "offer" })] {
        done(op(&mut room, "host-mac", "withdraw", json!({ "who": "ana", "about": null, "may": may }), 1));
    }
    done(room.leave("ana", 2));
    // Even long after: were she forgotten, her old invite would give it all back.
    let later = 3 + rows()["limits"]["forget_after_ms"].as_u64().unwrap();
    done(room.join("ben", "ben", Words::default(), None, later));
    refused(room.join("ana", "ana", Words::default(), Some("for-ana"), later), "does not prove");
    done(room.join("ana", "ana", Words::default(), None, later));
    refused(op(&mut room, "ana", "offer", json!({ "id": "x" }), 3), "yes to \"offer\"");
    assert!(!room.may("ana", None, &May::Say) && !room.may("ana", Some("screen"), &May::See));
}

#[test]
fn it_turns_the_clock_back() {
    let mut room = setup();
    done(yes(&mut room, "host-mac", "ana", "screen", "run", Some(10), 1));
    done(room.tick(10));
    assert!(acts(&done(room.hear("ana", ask(Some("screen"), "run", json!(1)), 5))).is_empty());
}

#[test]
fn a_yes_that_is_not_understood_is_no_yes() {
    let mut room = setup();
    for body in [
        json!({ "who": "ana", "about": "screen", "may": { "ask": "run" } }),
        json!({ "who": "ana", "about": "screen", "may": { "ask": "run" }, "until": null, "only_if": "I am home" }),
        json!({ "who": "ana", "may": "see", "until": null }),
        json!({ "who": "ana", "about": "screen", "may": "everything", "until": null }),
    ] {
        refused(op(&mut room, "host-mac", "yes", body, 1), "could not read");
    }
    refused(op(&mut room, "host-mac", "approve", json!({}), 1), "cannot \"approve\"");
}
