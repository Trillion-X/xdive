#![allow(dead_code)]
use serde_json::{json, Value};
use xdive_room::{Answers, May, Message, Opening, Outcome, Room, Told, Words};

pub fn rows() -> Value {
    serde_json::from_str(include_str!("../../read-data/starting-rows.json")).unwrap()
}

pub fn room(ends: Option<u64>) -> Room {
    room_with(ends, json!({}))
}

/// The usual limits, but for those named here.
pub fn room_with(ends: Option<u64>, other: Value) -> Room {
    let mut limits = rows()["limits"].clone();
    limits.as_object_mut().unwrap().extend(other.as_object().unwrap().clone());
    let limits = serde_json::from_value(limits).unwrap();
    let mut room = Room::open(Opening { id: "r".into(), host: "host".into(), ends, limits }, 0);
    done(room.join("host-mac", "host", Words::default(), None, 0));
    room
}

pub fn done(out: Outcome) -> Outcome {
    assert_eq!(out.refused, None);
    out
}

pub fn refused(out: Outcome, why: &str) {
    let said = out.refused.expect("this should be refused");
    assert!(said.contains(why), "refused with: {said}");
    assert!(!out.tell.iter().any(|tell| matches!(tell.what, Told::Do { .. } | Told::Into { .. } | Told::Said(_) | Told::Answered { .. })), "a refusal reaches nobody");
}

pub fn message(about: Option<&str>, name: &str, body: Value) -> Message {
    Message {
        id: "m".into(),
        about: about.map(Into::into),
        name: name.into(),
        ask: false,
        no_answer: false,
        answers: None,
        show: None,
        private: false,
        more: false,
        into: None,
        keep: None,
        body: body.into(),
    }
}

pub fn ask(about: Option<&str>, name: &str, body: Value) -> Message {
    Message { ask: true, ..message(about, name, body) }
}

pub fn answer(about: &str, number: u64, body: Value) -> Message {
    Message { answers: Some(Answers::Ask(number)), ..message(Some(about), "answer", body) }
}

/// One of the room's own operations.
pub fn op(room: &mut Room, device: &str, name: &str, body: Value, now: u64) -> Outcome {
    room.hear(device, ask(None, name, body), now)
}

/// Invites by a row of read-data/starting-rows.json and brings them in on a device named like them.
pub fn bring(room: &mut Room, who: &str, row: &str) {
    bring_with(room, who, row, None);
}

pub fn bring_with(room: &mut Room, who: &str, row: &str, with: Option<&str>) {
    let mut invite = rows()["invites"][row].clone();
    invite.as_object_mut().unwrap().remove("yes_lasts_ms").unwrap();
    invite["id"] = json!(format!("for-{who}"));
    invite["who"] = json!(who);
    invite["with"] = json!(with);
    invite["until"] = Value::Null;
    done(op(room, "host-mac", "invite", invite, 0));
    done(room.join(who, who, json!({ "name": who }).into(), Some(&format!("for-{who}")), 0));
}

pub fn offer(room: &mut Room, device: &str, id: &str, see: bool, say: bool) -> Outcome {
    done(op(room, device, "offer", json!({ "id": id, "words": { "gives": "anything" }, "open": { "see": see, "say": say } }), 0))
}

pub fn yes(room: &mut Room, device: &str, who: &str, about: &str, name: &str, until: Option<u64>, now: u64) -> Outcome {
    op(room, device, "yes", json!({ "who": who, "about": about, "may": { "ask": name }, "until": until }), now)
}

pub fn may_ask(name: &str) -> May {
    May::Ask(name.into())
}

/// What one device was told.
pub fn told<'a>(out: &'a Outcome, device: &str) -> Vec<&'a Told> {
    out.tell.iter().filter(|tell| tell.to.iter().any(|to| to == device)).map(|tell| &tell.what).collect()
}

pub fn heard(out: &Outcome, device: &str) -> bool {
    told(out, device).iter().any(|what| matches!(what, Told::Said(_)))
}

pub fn acts(out: &Outcome) -> Vec<(&str, &Message)> {
    out.tell.iter().filter_map(|tell| if let Told::Do { message, .. } = &tell.what { Some((tell.to[0].as_str(), message)) } else { None }).collect()
}

pub fn number(out: &Outcome) -> u64 {
    out.tell.iter().find_map(|tell| if let Told::Asked { number, .. } = &tell.what { Some(*number) } else { None }).expect("an ask got a number")
}

pub fn saved(room: &Room) -> String {
    serde_json::to_string(room).unwrap()
}

pub fn restored(room: &Room) -> Room {
    serde_json::from_str(&saved(room)).unwrap()
}
