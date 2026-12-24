//! 10,000 made-up kinds, actions and answers of random shape go through unchanged.
mod common;
use common::*;
use proptest::prelude::*;
use serde_json::{json, Value};
use xdive_room::{Told, Words};

fn any_json() -> impl Strategy<Value = Value> {
    let leaf = prop_oneof![
        Just(Value::Null),
        any::<bool>().prop_map(Value::from),
        any::<i64>().prop_map(Value::from),
        any::<f64>().prop_map(Value::from),
        any::<String>().prop_map(Value::from),
    ];
    leaf.prop_recursive(4, 24, 5, |inner| {
        prop_oneof![
            prop::collection::vec(inner.clone(), 0..5).prop_map(Value::from),
            prop::collection::btree_map(any::<String>(), inner, 0..5).prop_map(|map| Value::Object(map.into_iter().collect())),
        ]
    })
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 10_000, failure_persistence: None, ..ProptestConfig::default() })]

    #[test]
    fn whatever_it_is_it_arrives_as_it_was_sent(
        person in any_json(), thing in any_json(), id in any::<String>(),
        name in any::<String>(), said in any_json(), action in any::<String>(), wanted in any_json(), result in any_json(),
    ) {
        let mut room = room(None);
        bring(&mut room, "ana", "draw");
        done(room.join("ana", "ana", person.clone().into(), None, 0));
        done(op(&mut room, "host-mac", "offer", json!({ "id": id, "words": thing, "open": { "see": true, "say": true } }), 1));
        let view = room.view("ana").unwrap();
        prop_assert_eq!(&view.people[0].words, &Words::from(person));
        prop_assert_eq!(&view.things[0].words, &Words::from(thing));

        let sent = message(Some(&id), &name, said);
        let out = done(room.hear("ana", sent.clone(), 2));
        let arrived = matches!(told(&out, "host-mac")[0], Told::Said(said) if said.message == sent);
        prop_assert!(arrived);

        let sent = ask(Some(&id), &action, wanted);
        let held = done(room.hear("ana", sent.clone(), 3));
        prop_assert!(acts(&held).is_empty());
        let out = done(yes(&mut room, "host-mac", "ana", &id, &action, None, 4));
        prop_assert_eq!(acts(&out), vec![("host-mac", &sent)]);

        let sent = answer(&id, number(&held), result);
        let out = done(room.hear("host-mac", sent.clone(), 5));
        let arrived = matches!(told(&out, "ana")[0], Told::Answered { message, .. } if *message == sent);
        prop_assert!(arrived);
        prop_assert_eq!(saved(&restored(&room)), saved(&room));
    }
}

#[test]
fn even_text_that_most_programs_would_tidy_up_stays() {
    for text in ["1.0", "1e400", "123456789012345678901234567890", r#"{"b":1,"a":2,"b":3}"#, r#""A""#, "[1,  2]"] {
        let mut room = room(None);
        bring(&mut room, "ana", "draw");
        let wire = format!(r#"{{"id":"1","name":"n","keep":{{"as":"k"}},"body":{text}}}"#);
        let out = done(room.hear("ana", xdive_room::Message::read(&wire).unwrap(), 1));
        assert!(serde_json::to_string(&out).unwrap().contains(text));
        assert_eq!(restored(&room).view("host").unwrap().said[0].message.body.text(), text);
    }
}
