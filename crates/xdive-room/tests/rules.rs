//! The rules, one by one. Those that also held in the old room name the old test they carry on.
mod common;
use common::*;
use serde_json::json;
use xdive_room::{Keep, May, Message, Told, Words};

const HOUR: u64 = 3_600_000;

/// surface: "signed capability tokens ..." (the signature itself is the caller's to check)
#[test]
fn an_invite_lets_in_only_who_it_names_and_only_until_it_runs_out() {
    let mut room = room(None);
    let invite = |id: &str, who: &str, until| json!({ "id": id, "who": who, "with": null, "see": true, "until": until });
    done(op(&mut room, "host-mac", "invite", invite("a", "ana", 100), 0));
    refused(room.join("d", "ben", Words::default(), Some("a"), 1), "not for");
    refused(room.join("d", "ana", Words::default(), Some("made-up"), 1), "run out or was closed");
    refused(room.join("d", "ana", Words::default(), None, 1), "need an invite");
    refused(room.join("d", "ana", Words::default(), Some("a"), 100), "run out");
    assert!(!room.has_ended(), "the room stays");

    done(op(&mut room, "host-mac", "invite", invite("b", "ana", 200), 100));
    done(room.join("d", "ana", Words::default(), Some("b"), 199));
    done(room.tick(500));
    assert!(room.here().contains("ana"), "whoever is inside stays inside");
    done(room.join("d2", "ana", Words::default(), None, 500));
    refused(room.join("d3", "newcomer", Words::default(), Some("b"), 500), "run out");
}

#[test]
fn a_closed_link_stops_newcomers_and_nobody_else() {
    let mut room = room(None);
    done(op(&mut room, "host-mac", "invite", json!({ "id": "link", "who": null, "with": null, "see": true, "until": null }), 0));
    done(room.join("d1", "guest-1", Words::default(), Some("link"), 0));
    done(room.join("d2", "guest-2", Words::default(), Some("link"), 0));
    done(room.leave("d1", 1));
    done(room.join("d1", "guest-1", Words::default(), None, 2));
    assert_eq!(room.view("host").unwrap().invites[0].came, ["guest-1", "guest-2"], "so the host knows which link to close");
    assert!(room.view("guest-1").unwrap().invites.is_empty());
    done(op(&mut room, "host-mac", "remove", json!({ "invite": "link" }), 3));
    refused(room.join("d3", "guest-3", Words::default(), Some("link"), 4), "closed");
    assert_eq!(room.here().len(), 3);
    // The Wi-Fi of someone inside drops: they are back, though their link is closed.
    done(room.leave("d2", 5));
    done(restored(&room).join("d2-again", "guest-2", Words::default(), None, 6));
}

fn invite_with(id: &str, who: Option<&str>, with: Option<&str>) -> serde_json::Value {
    json!({ "id": id, "who": who, "with": with, "see": true, "say": true, "until": null })
}

#[test]
fn whoever_came_with_someone_is_removed_with_them() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    bring(&mut room, "ben", "draw");
    done(op(&mut room, "host-mac", "yes", json!({ "who": "ana", "about": null, "may": { "ask": "invite" }, "until": null }), 0));
    // Ana brings her AI by an open link; the host lets a friend come with that AI, and one more with the friend.
    done(op(&mut room, "ana", "invite", invite_with("anas", None, Some("ana")), 0));
    done(room.join("ai", "ai", Words::default(), Some("anas"), 0));
    bring_with(&mut room, "friend", "draw", Some("ai"));
    bring_with(&mut room, "last", "draw", Some("friend"));
    done(op(&mut room, "host-mac", "invite", invite_with("not-yet", Some("soon"), Some("last")), 0));
    offer(&mut room, "host-mac", "screen", true, true);
    offer(&mut room, "friend", "friends", true, true);
    done(yes(&mut room, "host-mac", "ai", "screen", "run", None, 1));
    done(room.hear("ai", ask(Some("screen"), "run", json!(1)), 1));
    let view = room.view("host").unwrap();
    let with = |who: &str| view.people.iter().find(|person| person.id == who).unwrap().with.clone();
    assert_eq!((with("ai"), with("friend"), with("ben")), (Some("ana".into()), Some("ai".into()), None));
    assert!(view.invites.iter().any(|invite| invite.id == "anas" && invite.with.as_deref() == Some("ana") && invite.came == ["ai"]));

    let out = done(op(&mut room, "host-mac", "remove", json!({ "who": "ana" }), 2));
    assert_eq!(out.new_key, Some(1), "one new key for all of them");
    assert_eq!(out.close.iter().collect::<std::collections::BTreeSet<_>>().len(), 4);
    for who in ["ana", "ai", "friend", "last"] {
        assert!(told(&out, "ben").contains(&&Told::Removed { who: who.into() }));
        refused(room.join("x", who, Words::default(), None, 3), "removed");
    }
    assert!(told(&out, "ben").contains(&&Told::Gone { thing: "friends".into() }));
    assert!(told(&out, "host-mac").iter().any(|what| matches!(what, Told::Stop { who, .. } if who == "ai")));
    refused(room.join("x", "soon", Words::default(), Some("not-yet"), 3), "closed");
    refused(room.join("x", "another-ai", Words::default(), Some("anas"), 3), "closed");
    assert_eq!(room.here().into_iter().collect::<Vec<_>>(), ["ben", "host"]);
    assert!(room.view("host").unwrap().asks.is_empty());
}

#[test]
fn someone_long_gone_is_forgotten_unless_something_depends_on_them() {
    let day = rows()["limits"]["forget_after_ms"].as_u64().unwrap();
    let mut room = room(None);
    offer(&mut room, "host-mac", "screen", true, true);
    done(op(&mut room, "host-mac", "invite", invite_with("link", None, None), 0));
    let all = ["plain", "owner", "drew", "given", "refused", "muted", "brought", "vouched", "inside", "back"];
    for who in all {
        done(room.join(who, who, Words::default(), Some("link"), 0));
    }
    done(op(&mut room, "host-mac", "yes", json!({ "who": "owner", "about": null, "may": { "ask": "offer" }, "until": null }), 0));
    offer(&mut room, "owner", "theirs", true, true);
    done(op(&mut room, "host-mac", "withdraw", json!({ "who": "owner", "about": null, "may": { "ask": "offer" } }), 0));
    done(room.hear("drew", Message { keep: Some(Keep::As("k".into())), ..message(Some("screen"), "stroke", json!(1)) }, 0));
    done(yes(&mut room, "host-mac", "given", "screen", "run", None, 0));
    done(yes(&mut room, "host-mac", "plain", "screen", "run", Some(5), 0));
    done(op(&mut room, "host-mac", "withdraw", json!({ "who": "refused", "about": "screen", "may": "say" }), 0));
    done(op(&mut room, "host-mac", "withdraw", json!({ "who": "muted", "about": null, "may": "say" }), 0));
    bring_with(&mut room, "ai", "draw", Some("brought"));
    // Only the AI itself still points to them now, not its invite.
    done(op(&mut room, "host-mac", "remove", json!({ "invite": "for-ai" }), 0));
    done(op(&mut room, "host-mac", "invite", invite_with("not-yet", Some("soon"), Some("vouched")), 0));
    for who in all.iter().filter(|who| **who != "inside") {
        done(room.leave(who, 10));
    }
    done(room.join("back", "back", Words::default(), None, 9 + day));
    assert!(room.view("plain").is_some(), "not yet");
    done(room.join("one-more", "one-more", Words::default(), Some("link"), 10 + day));
    assert!(room.view("plain").is_none());
    for who in &all[1..] {
        assert!(room.view(who).is_some(), "{who} stays known");
    }
    assert!(!room.view("host").unwrap().people.iter().any(|person| person.id == "plain"));
    refused(room.join("x", "plain", Words::default(), None, 10 + day), "need an invite");
    // Long gone, the person can still be removed, and their AI with them.
    assert!(room.here().contains("ai"));
    done(op(&mut room, "host-mac", "remove", json!({ "who": "brought" }), 10 + day));
    assert!(!room.here().contains("ai"));
}

#[test]
fn what_one_person_keeps_has_a_total() {
    let mut room = room_with(None, json!({ "kept_bytes": 1000 }));
    bring(&mut room, "ana", "draw");
    bring(&mut room, "ben", "draw");
    let keep = |thing: Option<&str>, key: &str, size: usize| Message { keep: Some(Keep::As(key.into())), ..message(thing, "stroke", json!("x".repeat(size))) };
    for thing in ["a", "b"] {
        offer(&mut room, "host-mac", thing, true, true);
    }
    done(room.hear("ben", keep(Some("a"), "bens", 300), 1));
    done(room.hear("ana", keep(Some("a"), "1", 300), 1));
    done(room.hear("ana", keep(None, "2", 300), 1));
    let keys = |room: &xdive_room::Room| {
        let view = room.view("host").unwrap();
        let on_things = view.things.into_iter().flat_map(|thing| thing.said.unwrap());
        on_things.chain(view.said).map(|said| match said.message.keep { Some(Keep::As(key)) => key, _ => panic!() }).collect::<Vec<_>>()
    };
    assert_eq!(keys(&room), ["bens", "1", "2"]);
    done(room.hear("ana", keep(Some("b"), "3", 400), 1));
    assert_eq!(keys(&room), ["bens", "3", "2"], "her oldest goes, wherever it was, and nobody else's");
    // What is replaced, forgotten or gone with its thing no longer counts.
    for i in 0..9 {
        done(room.hear("ana", keep(Some("b"), "3", 400 + i), 2));
    }
    done(op(&mut room, "host-mac", "remove", json!({ "thing": "b" }), 2));
    done(room.hear("ana", keep(Some("a"), "4", 400), 2));
    assert_eq!(keys(&room), ["bens", "4", "2"]);
}

#[test]
fn what_one_person_offers_and_watches_has_a_total() {
    let mut room = room_with(None, json!({ "things_bytes": 300, "watch_bytes": 30, "invite_bytes": 60 }));
    bring(&mut room, "ana", "draw");
    bring(&mut room, "ben", "draw");
    let thing = |id: &str, size: usize| json!({ "id": id, "words": "x".repeat(size), "open": { "see": true } });
    done(op(&mut room, "ana", "offer", thing("a", 100), 1));
    done(op(&mut room, "ana", "offer", thing("b", 100), 1));
    refused(op(&mut room, "ana", "offer", thing("c", 100), 1), "Your things here would take 378 bytes together. The most is 300. Nothing was changed.");
    refused(op(&mut room, "ana", "offer", thing("b", 200), 1), "Nothing was changed");
    assert_eq!(room.view("ana").unwrap().things.len(), 2, "what is there stays");
    assert_eq!(room.view("ana").unwrap().things[1].words.text().len(), 102);
    done(op(&mut room, "ana", "offer", thing("b", 140), 1));
    done(op(&mut room, "ben", "offer", thing("c", 200), 1));
    done(op(&mut room, "ana", "remove", json!({ "thing": "a" }), 1));
    done(op(&mut room, "ana", "offer", thing("d", 60), 1));

    // The names of the actions she says yes to count too: 252 bytes are taken.
    let name = |size: usize| "n".repeat(size);
    refused(yes(&mut room, "ana", "ben", "b", &name(46), None, 1), "The most is 300");
    done(yes(&mut room, "ana", "ben", "b", &name(45), None, 1));
    done(yes(&mut room, "ana", "ben", "b", &name(45), Some(99), 1));
    refused(yes(&mut room, "ana", "ben", "d", "x", None, 1), "The most is 300");
    refused(op(&mut room, "ana", "offer", thing("b", 141), 1), "The most is 300");
    done(op(&mut room, "ana", "withdraw", json!({ "who": "ben", "about": "b", "may": { "ask": name(45) } }), 1));
    done(yes(&mut room, "ana", "ben", "d", "x", None, 1));

    // Both guests' invites are still open: 15 bytes each.
    refused(op(&mut room, "host-mac", "invite", invite_with(&name(31), None, None), 1), "Your open invites would take 61 bytes");
    done(op(&mut room, "host-mac", "invite", invite_with(&name(30), None, None), 1));
    done(op(&mut room, "host-mac", "remove", json!({ "invite": name(30) }), 1));
    done(op(&mut room, "host-mac", "invite", invite_with(&name(29), None, None), 1));

    done(room.join("ben-2", "ben", Words::default(), None, 1));
    done(op(&mut room, "ben", "watch", json!({ "b": "0123456789" }), 1));
    done(op(&mut room, "ben-2", "watch", json!({ "b": "0123456789" }), 1));
    refused(op(&mut room, "ben-2", "watch", json!({ "b": "01234567890123456789" }), 1), "too much about what they watch");
    done(op(&mut room, "ben", "watch", json!({}), 1));
    done(op(&mut room, "ben-2", "watch", json!({ "b": "01234567890123456789" }), 1));
}

#[test]
fn a_private_answer_is_for_the_asker_alone() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    bring(&mut room, "ben", "draw");
    done(room.join("ana-phone", "ana", Words::default(), None, 0));
    done(room.join("host-phone", "host", Words::default(), None, 0));
    offer(&mut room, "host-mac", "tool", true, true);
    let copy = |private| Message { private, ..ask(Some("tool"), "copy", json!(1)) };
    // Either side may choose it, and the other cannot undo it.
    for (asked, answered) in [(true, false), (false, true), (true, true)] {
        let held = done(room.hear("ana", copy(asked), 1));
        assert!(told(&held, "host-phone").iter().any(|what| matches!(what, Told::Wants(wants) if wants.message.private == asked)));
        assert_eq!(room.view("host").unwrap().asks[0].message.private, asked);
        assert!(room.view("ben").unwrap().asks.is_empty());
        let started = done(op(&mut room, "host-mac", "yes", json!({ "ask": number(&held) }), 1));
        let out = done(room.hear("host-mac", Message { private: answered, ..answer("tool", number(&held), json!("files")) }, 1));
        assert!([&held, &started, &out].iter().all(|out| told(out, "ben").is_empty()));
        assert_eq!(out.tell.len(), 1);
        assert_eq!(out.tell[0].to, ["ana", "ana-phone"]);
        assert!(matches!(&out.tell[0].what, Told::Answered { message, .. } if message.private));
    }
    let held = done(room.hear("ana", copy(false), 1));
    done(op(&mut room, "host-mac", "yes", json!({ "ask": number(&held) }), 1));
    let out = done(room.hear("host-mac", answer("tool", number(&held), json!("for all")), 1));
    assert!(!told(&out, "ben").is_empty());

    refused(room.hear("ana", Message { private: true, ..message(Some("tool"), "note", json!(1)) }, 2), "can be private");
    refused(room.hear("ana", Message { private: true, answers: Some(xdive_room::Answers::Message("m".into())), ..message(None, "reply", json!(1)) }, 2), "can be private");
    let both = Some(xdive_room::Answers::Ask(1));
    refused(room.hear("host-mac", Message { private: true, answers: both, ..ask(None, "offer", json!({ "id": "x" })) }, 2), "can be private");
}

#[test]
fn an_answer_can_come_in_pieces_until_it_ends_or_is_stopped() {
    // One open ask is all she may have: pieces do not count.
    let mut room = room_with(None, json!({ "open_asks": 1 }));
    bring(&mut room, "ana", "draw");
    bring(&mut room, "ben", "draw");
    offer(&mut room, "host-mac", "mac", true, true);
    done(yes(&mut room, "host-mac", "ana", "mac", "run", None, 0));
    let run = || ask(Some("mac"), "run", json!("count to 60"));
    let piece = |n: u64, i: u64| Message { more: i < 60, ..answer("mac", n, json!(i)) };
    let got = |out: &xdive_room::Outcome, device: &str| {
        told(out, device).iter().filter_map(|what| if let Told::Answered { message, .. } = what { Some(message.body.text().to_string()) } else { None }).collect::<Vec<_>>()
    };
    let n = number(&done(room.hear("ana", run(), 1)));
    refused(room.hear("ana", run(), 1), "still open");
    let mut arrived = Vec::new();
    for i in 1..=60 {
        let out = done(room.hear("host-mac", piece(n, i), i * 1000));
        assert_eq!(got(&out, "ana"), got(&out, "ben"));
        arrived.extend(got(&out, "ana"));
        room = restored(&room);
    }
    assert_eq!(arrived, (1..=60).map(|i| i.to_string()).collect::<Vec<_>>());
    refused(room.hear("host-mac", piece(n, 1), 61_000), "ended or been stopped");

    let n = number(&done(room.hear("ana", run(), 62_000)));
    for i in 1..=30 {
        done(room.hear("host-mac", piece(n, i), 62_000));
    }
    let out = done(op(&mut room, "host-mac", "withdraw", json!({ "ask": n }), 62_000));
    assert!(told(&out, "host-mac").iter().any(|what| matches!(what, Told::Stop { number: Some(stop), .. } if *stop == n)));
    assert!(told(&out, "ana").iter().any(|what| matches!(what, Told::Stopped { number, .. } if *number == n)));
    refused(room.hear("host-mac", piece(n, 31), 62_000), "ended or been stopped");
    done(room.hear("ana", run(), 62_000));

    // On anything else it is only carried.
    let out = done(room.hear("ben", Message { more: true, ..message(None, "chat", json!(1)) }, 62_000));
    assert!(matches!(told(&out, "ana")[0], Told::Said(said) if said.message.more));
}

#[test]
fn every_piece_is_checked_like_the_first() {
    let mut room = room(None);
    for who in ["ana", "ben", "cy"] {
        bring(&mut room, who, "draw");
    }
    offer(&mut room, "host-mac", "mac", true, true);
    offer(&mut room, "ben", "wall", true, true);
    done(yes(&mut room, "host-mac", "ana", "mac", "run", None, 1));
    let piece = |n, private| Message { more: true, private, ..answer("mac", n, json!(1)) };
    let to = |out: &xdive_room::Outcome| out.tell[0].to.clone();
    let n = number(&done(room.hear("ana", Message { show: Some("wall".into()), ..ask(Some("mac"), "run", json!(1)) }, 1)));
    assert_eq!(to(&done(room.hear("host-mac", piece(n, false), 1))), ["ana", "ben", "cy"]);
    done(op(&mut room, "ben", "withdraw", json!({ "who": "ana", "about": "wall", "may": "say" }), 1));
    assert_eq!(to(&done(room.hear("host-mac", piece(n, false), 1))), ["ana"]);
    done(op(&mut room, "ben", "yes", json!({ "who": "ana", "about": "wall", "may": "say", "until": null }), 1));
    assert_eq!(to(&done(room.hear("host-mac", piece(n, false), 1))), ["ana", "ben", "cy"]);
    for private in [true, false, false] {
        assert_eq!(to(&done(room.hear("host-mac", piece(n, private), 1))), ["ana"], "private once is private from then on");
    }
}

#[test]
fn typing_goes_into_what_the_asker_has_running() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    offer(&mut room, "host-mac", "mac", true, true);
    let held = number(&done(room.hear("ana", ask(Some("mac"), "terminal", json!(1)), 1)));
    let keys = |n| Message { into: Some(n), ..ask(Some("mac"), "keys", json!("ls\n")) };
    refused(room.hear("ana", keys(held), 1), "no running ask of yours");
    done(op(&mut room, "host-mac", "yes", json!({ "ask": held }), 1));
    let out = done(room.hear("ana", keys(held), 1));
    assert_eq!(out.tell.len(), 1);
    assert_eq!(out.tell[0].to, ["host-mac"]);
    assert!(matches!(&out.tell[0].what, Told::Into { number, from, message } if *number == held && from == "ana" && *message == keys(held)));
    assert!(acts(&out).is_empty(), "it starts nothing");
    done(room.hear("host-mac", answer("mac", held, json!("bye")), 1));
    refused(room.hear("ana", keys(held), 1), "no running ask of yours");
}

#[test]
fn news_about_a_thing_does_not_repeat_what_was_kept_on_it() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    offer(&mut room, "host-mac", "screen", true, true);
    done(room.hear("ana", Message { keep: Some(Keep::As("k".into())), ..message(Some("screen"), "stroke", json!(1)) }, 1));
    let said = |out: &xdive_room::Outcome| {
        told(out, "ana").into_iter().find_map(|what| if let Told::Thing(thing) = what { Some(thing.said.clone()) } else { None })
    };
    let words = |open| json!({ "id": "screen", "words": "a new title", "open": { "see": open } });
    assert_eq!(said(&done(op(&mut room, "host-mac", "offer", words(true), 2))), Some(None));
    assert_eq!(said(&done(yes(&mut room, "host-mac", "ana", "screen", "run", None, 2))), Some(None), "nor is she sent the whole room");
    done(op(&mut room, "host-mac", "offer", words(false), 2));
    assert_eq!(said(&done(op(&mut room, "host-mac", "offer", words(true), 2))).unwrap().unwrap().len(), 1, "seeing it again, she gets it again");
    let same = done(yes(&mut room, "host-mac", "ana", "screen", "run", None, 3));
    assert!(same.tell.is_empty(), "the same yes twice is no news");
}

/// surface: "fail-closed ACL enforces view vs draw vs control ..."
#[test]
fn view_draw_and_control_are_rows() {
    let mut room = room(None);
    bring(&mut room, "vera", "view");
    bring(&mut room, "dan", "draw");
    bring(&mut room, "coco", "control");
    offer(&mut room, "host-mac", "screen", true, true);
    for who in ["vera", "dan", "coco"] {
        assert!(room.may(who, Some("screen"), &May::See));
        assert!(!room.may(who, Some("screen"), &may_ask("click")), "an invite alone never lets anyone act");
    }
    refused(room.hear("vera", message(Some("screen"), "cursor", json!([0.5, 0.5])), 1), "has not let you say");
    refused(op(&mut room, "vera", "offer", json!({ "id": "x" }), 1), "yes to \"offer\"");
    done(room.hear("dan", message(Some("screen"), "circle", json!([0.5, 0.5])), 1));

    let lasts = rows()["invites"]["control"]["yes_lasts_ms"].as_u64().unwrap();
    done(yes(&mut room, "host-mac", "coco", "screen", "click", Some(lasts), 1));
    assert_eq!(acts(&room.hear("coco", ask(Some("screen"), "click", json!(1)), lasts - 1)).len(), 1);
    let late = done(room.hear("coco", ask(Some("screen"), "click", json!(2)), lasts));
    assert!(acts(&late).is_empty(), "the yes ran out, so it waits for a new one");
    assert!(told(&late, "host-mac").iter().any(|what| matches!(what, Told::Wants(_))));
}

/// surface: "infinite multi-surface switching, per-surface layer isolation ..."
#[test]
fn what_is_said_stays_with_its_thing() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    bring(&mut room, "ai", "draw");
    offer(&mut room, "host-mac", "one", true, true);
    offer(&mut room, "host-mac", "two", true, true);
    offer(&mut room, "host-mac", "camera", true, false);
    let drawn = |thing: &str, key: &str| Message { keep: Some(Keep::As(key.into())), ..message(Some(thing), "stroke", json!(key)) };
    done(room.hear("ana", drawn("one", "a1"), 1));
    done(room.hear("ai", drawn("two", "b1"), 1));
    refused(room.hear("ana", drawn("camera", "c1"), 1), "has not let you");
    let said = |room: &xdive_room::Room, thing: usize| room.view("host").unwrap().things[thing].said.clone().unwrap();
    let on = |id: &str| room.view("host").unwrap().things.iter().position(|thing| thing.id == id).unwrap();
    let (one, two) = (on("one"), on("two"));
    assert_eq!((said(&room, one).len(), said(&room, two).len()), (1, 1));
    assert_eq!(said(&room, one)[0].from, "ana");

    // Someone who comes later gets it; replacing and forgetting work by the sender's own key.
    bring(&mut room, "late", "view");
    assert_eq!(room.view("late").unwrap().things.iter().map(|thing| thing.said.as_ref().unwrap().len()).sum::<usize>(), 2);
    done(room.hear("ana", Message { body: json!("moved").into(), ..drawn("one", "a1") }, 2));
    assert_eq!(said(&room, one).len(), 1);
    done(room.hear("ai", Message { keep: Some(Keep::Forget("a1".into())), ..drawn("one", "a1") }, 2));
    assert_eq!(said(&room, one).len(), 1, "nobody forgets someone else's");
    done(room.hear("ana", Message { keep: Some(Keep::Forget("a1".into())), ..drawn("one", "a1") }, 2));
    assert_eq!(said(&room, one).len(), 0);
}

/// surface "... instant actor revocation"; e2ee "removing one person closes their stream ..."; lifetime "removing a
/// person ends their long-lived key ...", "a removed person gets nothing ...", "removing a person takes their screens ..."
#[test]
fn removal_takes_everything_with_it_and_lasts() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    bring(&mut room, "ben", "draw");
    done(room.join("ana-phone", "ana", Words::default(), None, 0));
    offer(&mut room, "ana", "ana-screen", true, true);
    offer(&mut room, "host-mac", "screen", true, true);
    done(room.hear("ana", Message { keep: Some(Keep::As("k".into())), ..message(Some("screen"), "stroke", json!(1)) }, 1));
    done(room.hear("ana", ask(Some("screen"), "waits", json!(1)), 1));
    done(yes(&mut room, "host-mac", "ana", "screen", "run", None, 1));
    done(room.hear("ana", ask(Some("screen"), "run", json!(1)), 1));
    done(room.hear("ben", ask(Some("ana-screen"), "peek", json!(1)), 1));

    let out = done(op(&mut room, "host-mac", "remove", json!({ "who": "ana" }), 2));
    assert_eq!(out.close, ["ana", "ana-phone"]);
    assert_eq!(out.new_key, Some(1));
    assert_eq!(room.key_round(), 1);
    assert!(told(&out, "ben").contains(&&Told::Gone { thing: "ana-screen".into() }));
    assert!(told(&out, "ben").iter().any(|what| matches!(what, Told::Stopped { .. })), "ben's ask on her screen is over");
    assert!(told(&out, "ben").contains(&&Told::Removed { who: "ana".into() }));
    assert!(told(&out, "host-mac").iter().any(|what| matches!(what, Told::Stop { who, name: None, .. } if who == "ana")));
    let view = room.view("host").unwrap();
    assert!(view.asks.is_empty());
    assert_eq!(view.things.len(), 1);
    assert_eq!(view.things[0].said, Some(vec![]));

    let next = done(room.hear("host-mac", message(Some("screen"), "hello", json!(1)), 3));
    assert!(heard(&next, "ben") && !heard(&next, "ana") && !heard(&next, "ana-phone"));
    refused(room.hear("ana", message(None, "hi", json!(1)), 3), "not in the room");
    refused(room.join("ana", "ana", Words::default(), Some("for-ana"), 3), "removed");
    refused(op(&mut room, "host-mac", "invite", json!({ "id": "n", "who": "ana", "with": null, "see": true, "until": null }), 3), "was removed");
    refused(op(&mut room, "host-mac", "yes", json!({ "who": "ana", "about": "screen", "may": "see", "until": null }), 3), "has joined");
    let mut again = restored(&room);
    refused(again.join("new", "ana", Words::default(), Some("for-ana"), 4), "removed");
}

/// lifetime: "a 24-hour room ...", "after 24 hours ...", "the app end times ..."
#[test]
fn a_room_with_an_end_ends_then_whether_or_not_anyone_speaks() {
    for hours in [1, 8, 24] {
        let mut quiet = room(Some(hours * HOUR));
        bring(&mut quiet, "ana", "draw");
        let mut busy = quiet.clone();
        done(op(&mut busy, "host-mac", "invite", json!({ "id": "last", "who": "x", "with": null, "until": null }), hours * HOUR - 1));
        refused(op(&mut busy, "host-mac", "invite", json!({ "id": "late", "who": "y", "with": null, "until": null }), hours * HOUR), "has ended");

        assert_eq!(quiet.wake_at(), Some(hours * HOUR));
        let out = quiet.tick(hours * HOUR);
        assert_eq!(out.close, ["ana", "host-mac"]);
        assert_eq!(told(&out, "ana"), [&Told::Ended]);
        assert!(quiet.has_ended());
        refused(quiet.join("ana", "ana", Words::default(), Some("for-ana"), hours * HOUR), "has ended");
    }
}

/// lifetime: "with no lifetime asked for ..."
#[test]
fn a_room_without_an_end_stays() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    done(room.tick(1000 * 24 * HOUR));
    assert_eq!(room.here().len(), 2);
    assert_eq!(room.wake_at(), None);
}

/// e2ee H7: "DELETE ..."; lifetime: "a 24-hour host key stops at once ..."
#[test]
fn only_the_host_ends_the_room_and_then_nothing_works() {
    let mut room = room(Some(HOUR));
    bring(&mut room, "ana", "draw");
    refused(op(&mut room, "ana", "end", json!(null), 1), "yes to \"end\"");
    let out = done(op(&mut room, "host-mac", "end", json!(null), 2));
    assert_eq!(out.close.len(), 2);
    refused(op(&mut room, "host-mac", "invite", json!({}), 3), "has ended");
    refused(room.join("host-mac", "host", Words::default(), None, 3), "has ended");
    refused(restored(&room).join("ana", "ana", Words::default(), Some("for-ana"), 3), "has ended");
}

/// lifetime: "a guest key is not a host key ..."
#[test]
fn a_guest_does_nothing_that_is_the_hosts() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    bring(&mut room, "ben", "draw");
    offer(&mut room, "host-mac", "screen", true, true);
    refused(op(&mut room, "ana", "invite", json!({ "id": "n", "who": "x", "with": null, "until": null }), 1), "yes to \"invite\"");
    refused(op(&mut room, "ana", "remove", json!({ "who": "ben" }), 1), "yes to \"remove\"");
    refused(op(&mut room, "ana", "remove", json!({ "thing": "screen" }), 1), "yes to \"remove\"");
    refused(op(&mut room, "ana", "remove", json!({ "invite": "for-ben" }), 1), "yes to \"remove\"");
    refused(yes(&mut room, "ana", "ana", "screen", "click", None, 1), "Only the owner");
    // The host can share any one of these, and take it back.
    done(op(&mut room, "host-mac", "yes", json!({ "who": "ana", "about": null, "may": { "ask": "remove" }, "until": null }), 1));
    done(op(&mut room, "ana", "remove", json!({ "thing": "screen" }), 1));
    refused(op(&mut room, "ana", "remove", json!({ "who": "host" }), 1), "cannot be removed");
}

/// lifetime: "inside now ..."
#[test]
fn one_person_on_two_devices_is_one_person() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    done(room.join("ana-phone", "ana", Words::default(), None, 0));
    assert_eq!(room.here().len(), 2);
    offer(&mut room, "host-mac", "screen", true, true);
    let out = done(room.hear("ana-phone", message(Some("screen"), "cursor", json!(1)), 1));
    assert!(heard(&out, "ana") && heard(&out, "host-mac") && !heard(&out, "ana-phone"), "her other device hears it too");

    // What is asked of a thing reaches only the device it is on.
    offer(&mut room, "ana-phone", "phone-camera", true, true);
    done(yes(&mut room, "ana", "host", "phone-camera", "flip", None, 1));
    let out = done(room.hear("host-mac", ask(Some("phone-camera"), "flip", json!(1)), 1));
    assert_eq!(acts(&out)[0].0, "ana-phone");
    done(room.leave("ana-phone", 2));
    assert!(room.here().contains("ana"));
    refused(room.hear("host-mac", ask(Some("phone-camera"), "flip", json!(1)), 2), "not here now");
    done(room.leave("ana", 3));
    assert_eq!(room.here().len(), 1);
}

#[test]
fn the_host_leaves_and_comes_back_to_the_same_room() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    offer(&mut room, "host-mac", "screen", true, true);
    let held = done(room.hear("ana", ask(Some("screen"), "run", json!(1)), 1));
    done(room.leave("host-mac", 2));
    refused(room.hear("ana", ask(Some("screen"), "run", json!(2)), 3), "not here now");
    done(room.hear("ana", message(Some("screen"), "note", json!("see you")), 3));
    let back = done(room.join("host-mac", "host", Words::default(), None, 4));
    let Some(Told::View(view)) = told(&back, "host-mac").into_iter().find(|what| matches!(what, Told::View(_))) else { panic!() };
    assert_eq!(view.asks.len(), 1, "what waited still waits");
    assert_eq!(acts(&done(op(&mut room, "host-mac", "yes", json!({ "ask": number(&held) }), 5))).len(), 1);
}

#[test]
fn a_yes_can_be_for_one_ask_until_a_time_or_until_withdrawn() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    offer(&mut room, "host-mac", "screen", true, true);
    let run = |body: u64| ask(Some("screen"), "run", json!(body));
    let first = done(room.hear("ana", run(1), 1));
    let second = done(room.hear("ana", run(2), 1));
    let out = done(op(&mut room, "host-mac", "yes", json!({ "ask": number(&first) }), 2));
    assert_eq!(acts(&out), [("host-mac", &run(1))]);
    refused(op(&mut room, "host-mac", "yes", json!({ "ask": number(&first) }), 2), "no waiting ask");
    let no = done(op(&mut room, "host-mac", "withdraw", json!({ "ask": number(&second) }), 2));
    assert!(told(&no, "ana").iter().any(|what| matches!(what, Told::Stopped { .. })));
    assert!(acts(&done(room.hear("ana", run(3), 3))).is_empty(), "one yes, one time");

    let out = done(yes(&mut room, "host-mac", "ana", "screen", "run", Some(100), 4));
    assert_eq!(acts(&out), [("host-mac", &run(3))], "what waited for this starts now");
    assert!(acts(&done(room.hear("ana", ask(Some("screen"), "Run", json!(1)), 5))).is_empty(), "names match exactly");
    let over = done(room.tick(100));
    assert!(told(&over, "host-mac").iter().any(|what| matches!(what, Told::Stop { .. })), "its time is over, running or not");

    done(yes(&mut room, "host-mac", "ana", "screen", "run", None, 101));
    assert_eq!(acts(&done(room.hear("ana", run(4), 9 * HOUR))).len(), 1);
    refused(op(&mut room, "host-mac", "yes", json!({ "who": "ana", "about": "screen", "may": { "ask": "run" } }), 9 * HOUR), "until");
}

#[test]
fn withdrawing_a_yes_stops_what_is_running() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    offer(&mut room, "host-mac", "screen", true, true);
    done(yes(&mut room, "host-mac", "ana", "screen", "hold", None, 1));
    let running = number(&done(room.hear("ana", ask(Some("screen"), "hold", json!(1)), 1)));
    done(room.hear("ana", Message { no_answer: true, ..ask(Some("screen"), "hold", json!(2)) }, 1));
    let out = done(op(&mut room, "host-mac", "withdraw", json!({ "who": "ana", "about": "screen", "may": { "ask": "hold" } }), 2));
    assert!(told(&out, "host-mac").contains(&&Told::Stop { thing: "screen".into(), who: "ana".into(), name: Some("hold".into()), number: None }));
    assert!(told(&out, "ana").iter().any(|what| matches!(what, Told::Stopped { .. })));
    refused(room.hear("host-mac", answer("screen", running, json!("late")), 3), "no running ask");
    refused(room.hear("ana", Message { no_answer: true, ..ask(Some("screen"), "hold", json!(3)) }, 3), "need host's yes");
}

#[test]
fn an_ask_ends_when_its_asker_leaves() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    offer(&mut room, "host-mac", "screen", true, true);
    let waiting = number(&done(room.hear("ana", ask(Some("screen"), "a", json!(1)), 1)));
    done(yes(&mut room, "host-mac", "ana", "screen", "b", None, 1));
    let running = number(&done(room.hear("ana", ask(Some("screen"), "b", json!(1)), 1)));
    let out = done(room.leave("ana", 2));
    assert!(told(&out, "host-mac").iter().any(|what| matches!(what, Told::Stop { name: None, .. })));
    refused(op(&mut room, "host-mac", "yes", json!({ "ask": waiting }), 3), "no waiting ask");
    refused(room.hear("host-mac", answer("screen", running, json!(1)), 3), "no running ask");
}

#[test]
fn an_answer_shows_where_the_asker_chose() {
    let mut room = room(None);
    for who in ["ana", "ben", "cy"] {
        bring(&mut room, who, "draw");
    }
    offer(&mut room, "host-mac", "tool", true, true);
    offer(&mut room, "ben", "wall", false, false);
    for (who, may) in [("ana", "say"), ("cy", "see")] {
        done(op(&mut room, "ben", "yes", json!({ "who": who, "about": "wall", "may": may, "until": null }), 1));
    }
    done(yes(&mut room, "host-mac", "ana", "tool", "count", None, 1));
    let put = |show: &str| Message { show: Some(show.into()), ..ask(Some("tool"), "count", json!(1)) };
    let n = number(&done(room.hear("ana", put("wall"), 1)));
    let out = done(room.hear("host-mac", answer("tool", n, json!(42)), 2));
    let got = |device: &str| told(&out, device).iter().any(|what| matches!(what, Told::Answered { asked_by, show, .. } if asked_by == "ana" && show == "wall"));
    assert!(got("ana") && got("ben") && got("cy"));

    // Losing the right to put things there since asking: only the asker gets the answer.
    let n = number(&done(room.hear("ana", put("wall"), 3)));
    done(op(&mut room, "ben", "withdraw", json!({ "who": "ana", "about": "wall", "may": "say" }), 3));
    let out = done(room.hear("host-mac", answer("tool", n, json!(43)), 4));
    assert_eq!(out.tell.len(), 1);
    assert_eq!(out.tell[0].to, ["ana"]);
    refused(room.hear("ana", put("wall"), 5), "may not put an answer there");
}

#[test]
fn a_sender_knows_exactly_who_watches() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    offer(&mut room, "host-mac", "screen", true, true);
    let watched = |out: &xdive_room::Outcome| {
        told(out, "host-mac").iter().find_map(|what| if let Told::Watched { by, .. } = what { Some(by.keys().cloned().collect::<Vec<_>>()) } else { None })
    };
    let watch = json!({ "screen": { "width": 640 } });
    assert_eq!(watched(&done(op(&mut room, "ana", "watch", watch.clone(), 1))), Some(vec!["ana".to_string()]));
    assert_eq!(watched(&done(op(&mut room, "ana", "watch", json!({}), 1))), Some(vec![]));
    done(op(&mut room, "ana", "watch", watch.clone(), 1));
    assert_eq!(watched(&done(op(&mut room, "host-mac", "withdraw", json!({ "who": "ana", "about": "screen", "may": "see" }), 2))), Some(vec![]));
    done(op(&mut room, "host-mac", "yes", json!({ "who": "ana", "about": "screen", "may": "see", "until": 50 }), 3));
    done(op(&mut room, "ana", "watch", watch.clone(), 3));
    let over = done(room.tick(50));
    assert_eq!(watched(&over), Some(vec![]), "her time to see it is over");
    done(op(&mut room, "host-mac", "yes", json!({ "who": "ana", "about": "screen", "may": "see", "until": null }), 51));
    done(op(&mut room, "ana", "watch", watch, 51));
    done(room.leave("host-mac", 52));
    assert_eq!(watched(&done(room.join("host-mac", "host", Words::default(), None, 53))), Some(vec!["ana".to_string()]), "told again on coming back");
    assert_eq!(watched(&done(room.leave("ana", 54))), Some(vec![]));
}

#[test]
fn seeing_starts_and_stops_with_the_owners_word() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    let out = offer(&mut room, "host-mac", "private", false, false);
    assert!(told(&out, "ana").is_empty());
    assert!(room.view("ana").unwrap().things.is_empty());
    let out = offer(&mut room, "host-mac", "private", true, false);
    assert!(told(&out, "ana").iter().any(|what| matches!(what, Told::Thing(_))));
    let out = offer(&mut room, "host-mac", "private", false, false);
    assert!(told(&out, "ana").contains(&&Told::Gone { thing: "private".into() }));
}

#[test]
fn limits_are_per_person_and_never_block_taking_back() {
    let mut room = room(None);
    bring(&mut room, "ana", "draw");
    offer(&mut room, "host-mac", "screen", true, true);
    let limits = rows()["limits"].clone();
    let big = "x".repeat(limits["message_bytes"].as_u64().unwrap() as usize);
    refused(room.hear("ana", message(None, "big", json!(big)), 1000), "too big");
    done(room.join("ana-2", "ana", Words::default(), None, 1000));
    let most = limits["messages"].as_u64().unwrap();
    for i in 0..most {
        done(room.hear(if i % 2 == 0 { "ana" } else { "ana-2" }, message(Some("screen"), "cursor", json!(i)), 2000));
    }
    refused(room.hear("ana-2", message(Some("screen"), "cursor", json!(0)), 2000), "Too many");
    done(room.hear("host-mac", message(Some("screen"), "cursor", json!(0)), 2000));
    done(room.hear("ana", message(Some("screen"), "cursor", json!(0)), 3000));

    while room.hear("host-mac", message(None, "cursor", json!(0)), 3000).refused.is_none() {}
    done(op(&mut room, "host-mac", "yes", json!({ "who": "ana", "about": "screen", "may": "say", "until": null }), 3000));
    while op(&mut room, "host-mac", "offer", json!({ "id": "x" }), 3000).refused.is_none() {}
    done(op(&mut room, "host-mac", "withdraw", json!({ "who": "ana", "about": "screen", "may": "say" }), 3000));
    // Taking back has a budget of its own: a flood of it stops too.
    let no = |room: &mut xdive_room::Room, now| op(room, "ana", "withdraw", json!({ "ask": 99 }), now).refused.unwrap();
    for _ in 0..limits["take_backs"].as_u64().unwrap() {
        assert!(no(&mut room, 3000).contains("no open ask"));
    }
    assert!(no(&mut room, 3000).contains("Too many"));
    assert!(no(&mut room, 4000).contains("no open ask"));
}
