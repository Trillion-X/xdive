//! Real keys and signatures: who may ask, and who came with whom.
mod common;

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use common::*;
use ring::rand::SystemRandom;
use ring::signature::{EcdsaKeyPair, KeyPair, ECDSA_P256_SHA256_FIXED_SIGNING};
use serde_json::{json, Value};
use std::sync::Arc;
use xdive_hands::*;

struct Person {
    pair: EcdsaKeyPair,
    key: String,
}

impl Person {
    fn new() -> Self {
        let (kind, chance) = (&ECDSA_P256_SHA256_FIXED_SIGNING, SystemRandom::new());
        let saved = EcdsaKeyPair::generate_pkcs8(kind, &chance).unwrap();
        let pair = EcdsaKeyPair::from_pkcs8(kind, saved.as_ref(), &chance).unwrap();
        let key = URL_SAFE_NO_PAD.encode(pair.public_key().as_ref());
        Self { pair, key }
    }

    /// Written here once more on purpose, from the form's own words, so that the crate's is checked and not repeated.
    fn sign(&self, purpose: &str, about: &[&str]) -> String {
        let mut text = Vec::new();
        for part in [&["xdive-person-v1", purpose], about].concat() {
            text.extend([0, 0, (part.len() >> 8) as u8, part.len() as u8]);
            text.extend(part.as_bytes());
        }
        URL_SAFE_NO_PAD.encode(self.pair.sign(&SystemRandom::new(), &text).unwrap())
    }

    fn ask(&self, name: &str, number: u64, action: &str, body: &Value) -> Signed {
        let body = body.to_string();
        let signature = self.sign("ask", &[name, &number.to_string(), action, &body]);
        Signed { guest: self.key.clone(), name: name.into(), number, action: action.into(), body, signature }
    }
}

struct Room {
    home: Home,
    sam: Person,
    ai: Person,
    /// The number of Sam's yes, and Sam's page.
    yes: u64,
    page: String,
}

impl Room {
    fn new() -> Self {
        let place = Place::new();
        let hands: Vec<Arc<dyn Hand>> = vec![Arc::new(programs(&[], place.0.clone())), Arc::new(Files::new(place.0.join("kept"), KEPT, vec![]).unwrap())];
        let home = Home::of(place, Checks { proof: Box::new(person_signed), rules: Box::new(|_, _| Rule::Go) }, hands);
        let (sam, ai) = (Person::new(), Person::new());
        let yes = home.owner.yes(Yes { and_theirs: true, ..anything(&sam.key) });
        let page = home.door.name(yes, &sam.key).unwrap();
        Self { home, sam, ai, yes, page }
    }

    fn vouch(&self, purpose: &str, page: &str, key: &str) -> Result<(), Out> {
        let signature = self.sam.sign(purpose, &[page, key]);
        match purpose {
            "brings" => self.home.door.brings(&self.sam.key, page, key, &signature).map(drop),
            _ => self.home.door.leaves(&self.sam.key, page, key, &signature).map(drop),
        }
    }

    fn list(&self, who: &Person, page: &str, number: u64) -> Out {
        end(self.home.door.ask(who.ask(page, number, "list", &json!({"path": self.home.place.0}))))
    }

    fn ai_page(&self) -> Result<String, Out> {
        self.home.door.name(self.yes, &self.ai.key)
    }
}

const STRANGER: Result<String, Out> = Err(Out::NoYes);

#[test]
fn a_page_and_a_mac_sign_what_this_checks() {
    let samples: Vec<Value> = serde_json::from_str(include_str!("person-signatures.json")).unwrap();
    let mut made_by = std::collections::BTreeSet::new();
    for sample in &samples {
        let text = |key: &str| sample[key].as_str().unwrap();
        let about: Vec<&str> = sample["about"].as_array().unwrap().iter().map(|part| part.as_str().unwrap()).collect();
        let (key, purpose, signature) = (text("public_key"), text("purpose"), text("signature"));
        made_by.insert(text("made_by"));
        assert!(person_signed(key, purpose, &about, signature));

        assert!(!person_signed(key, "another", &about, signature));
        for at in 0..about.len() {
            let mut other = about.clone();
            let changed = format!("{}x", about[at]);
            other[at] = &changed;
            assert!(!person_signed(key, purpose, &other, signature), "part {at} changed");
        }
        let mut swapped = about.clone();
        swapped.swap(0, 1);
        assert!(!person_signed(key, purpose, &swapped, signature));
        // The last letter of one part moved to the start of the next, and the first part moved into the purpose.
        let cut = about[0].len() - 1;
        let grown = format!("{}{}", &about[0][cut..], about[1]);
        assert!(!person_signed(key, purpose, &[&[&about[0][..cut], &grown], &about[2..]].concat(), signature));
        assert!(!person_signed(key, &format!("{purpose}{}", about[0]), &about[1..], signature));
        assert!(!person_signed(key, purpose, &[&about[..], &[""]].concat(), signature));
        assert!(!person_signed(key, purpose, &about[..about.len() - 1], signature));

        for other in samples.iter().filter(|other| other["public_key"] != sample["public_key"]) {
            assert!(!person_signed(other["public_key"].as_str().unwrap(), purpose, &about, signature));
        }
        // One key has one spelling. Two bits at its end say nothing, and other readers let them pass.
        let last = key.chars().last().unwrap();
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
        let next = letters.chars().nth(letters.find(last).unwrap() + 1).unwrap();
        let spelled = format!("{}{next}", &key[..key.len() - 1]);
        assert!(!person_signed(&spelled, purpose, &about, signature));
        for bad in ["", "AAAA", "not base64!", &format!("{key}="), &key[1..]] {
            assert!(!person_signed(bad, purpose, &about, signature) && !person_signed(key, purpose, &about, bad));
        }
    }
    assert_eq!(made_by.len(), 2);
}

#[test]
fn an_ask_is_done_only_as_it_was_signed() {
    let room = Room::new();
    let file = room.home.place.at("file");
    let good = room.sam.ask(&room.page, 1, "write", &json!({"path": file, "text": "good"}));
    let ways = [
        Signed { number: 2, ..good.clone() },
        Signed { action: "change".into(), ..good.clone() },
        Signed { body: good.body.replace("good", "evil"), ..good.clone() },
        // The same to a reader of JSON, and still not what was signed.
        Signed { body: format!("{} ", good.body), ..good.clone() },
        Signed { name: room.home.door.name(room.yes, &room.sam.key).unwrap(), ..good.clone() },
        Signed { guest: room.ai.key.clone(), ..good.clone() },
        Signed { signature: room.ai.sign("ask", &[&room.page, "1", "write", &good.body]), ..good.clone() },
        Signed { signature: room.sam.sign("brings", &[&room.page, "1", "write", &good.body]), ..good.clone() },
    ];
    for way in ways {
        assert_eq!(why(room.home.door.ask(way)), "This is not signed by them.");
    }
    assert!(!there(&file));
    done(room.home.door.ask(good));
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "good");
}

#[test]
fn nobody_comes_with_a_friend_who_did_not_say_so() {
    let room = Room::new();
    let (door, sam, ai) = (&room.home.door, &room.sam, &room.ai);
    assert_eq!(room.ai_page(), STRANGER);
    let brings = |guest: &str, page: &str, key: &str, signature: &str| door.brings(guest, page, key, signature);
    let not_signed = Err(Out::Refused("This is not signed by them.".into()));

    // Made up, by themselves, for somebody else, and for another purpose.
    assert_eq!(brings(&sam.key, &room.page, &ai.key, "AAAA"), not_signed);
    assert_eq!(brings(&sam.key, &room.page, &ai.key, &ai.sign("brings", &[&room.page, &ai.key])), not_signed);
    let kim = Person::new();
    assert_eq!(brings(&sam.key, &room.page, &ai.key, &sam.sign("brings", &[&room.page, &kim.key])), not_signed);
    assert_eq!(brings(&sam.key, &room.page, &ai.key, &sam.sign("ask", &[&room.page, &ai.key])), not_signed);
    assert_eq!(brings(&sam.key, &room.page, &ai.key, &sam.sign("leaves", &[&room.page, &ai.key])), not_signed);
    // With a dead name, and with the name of another guest.
    let dead = door.name(room.yes, &sam.key).unwrap();
    door.gone(&dead);
    assert_eq!(room.vouch("brings", &dead, &ai.key), Err(Out::NoName));
    let kims = door.name(room.home.owner.yes(Yes { and_theirs: true, ..anything(&kim.key) }), &kim.key).unwrap();
    assert_eq!(room.vouch("brings", &kims, &ai.key), Err(Out::NoName));
    // Under a yes that is for one alone.
    let alone = door.name(room.home.owner.yes(anything(&sam.key)), &sam.key).unwrap();
    assert_eq!(room.vouch("brings", &alone, &ai.key), Err(Out::NoYes));
    assert_eq!(room.ai_page(), STRANGER);

    // The real thing. They sign their own asks, and are told apart.
    assert_eq!(door.brings(&sam.key, &room.page, &ai.key, &sam.sign("brings", &[&room.page, &ai.key])), Ok(room.yes));
    let page = room.ai_page().unwrap();
    assert!(matches!(room.list(ai, &page, 1), Out::Done(_)));
    assert_eq!(room.list(sam, &page, 2), Out::NoName);
    // A chain of two.
    let chain = door.brings(&ai.key, &page, &kim.key, &ai.sign("brings", &[&page, &kim.key]));
    assert!(matches!(chain, Err(Out::Refused(_))));
    assert_eq!(door.name(room.yes, &kim.key), STRANGER);
    assert!(matches!(door.leaves(&ai.key, &page, &sam.key, &ai.sign("leaves", &[&page, &sam.key])), Err(Out::Refused(_))));
    assert!(matches!(room.list(sam, &room.page, 3), Out::Done(_)));
}

#[test]
#[cfg(unix)]
fn a_friend_reloads_while_their_ai_works_and_then_takes_it_back() {
    let room = Room::new();
    let (door, ai) = (&room.home.door, &room.ai);
    room.vouch("brings", &room.page, &ai.key).unwrap();
    let page = room.ai_page().unwrap();
    let mut answer = door.ask(ai.ask(&page, 1, "run", &json!({"program": "/bin/sh", "args": ["-c", "echo on; sleep 60"]})));
    assert_eq!(answer.next(), Some(Out::Bytes("output", b"on\n".to_vec())));
    door.gone(&room.page);
    let again = door.name(room.yes, &room.sam.key).unwrap();
    assert!(!door.left().is_empty());
    assert!(matches!(room.list(ai, &page, 2), Out::Done(_)));
    assert_eq!(door.left()[0].from.as_ref().unwrap().under, room.sam.key);

    room.vouch("leaves", &again, &ai.key).unwrap();
    assert_eq!(end(answer), Out::Stopped);
    assert_eq!(door.left(), []);
    assert_eq!(room.list(ai, &page, 3), Out::NoName);
    assert_eq!(room.ai_page(), STRANGER);
    assert!(matches!(room.list(&room.sam, &again, 4), Out::Done(_)));
}

/// Whoever carries the messages can keep a `brings`, and hand it in when it suits them.
#[test]
fn after_leaving_only_a_newer_page_brings_them_back() {
    let room = Room::new();
    let ai = &room.ai.key;
    let second = room.home.door.name(room.yes, &room.sam.key).unwrap();
    room.vouch("brings", &room.page, ai).unwrap();
    // While they are in, the same again changes nothing.
    let page = room.ai_page().unwrap();
    room.vouch("brings", &room.page, ai).unwrap();
    assert!(matches!(room.list(&room.ai, &page, 1), Out::Done(_)));

    room.vouch("leaves", &room.page, ai).unwrap();
    assert_eq!(room.vouch("brings", &room.page, ai), Err(Out::NoName), "a repeat");
    assert_eq!(room.vouch("brings", &second, ai), Err(Out::NoName), "one held back, from a second page");
    assert_eq!(room.ai_page(), STRANGER);
    // One number for everybody: whoever is still in stays, and to bring anybody else takes a new name too.
    assert_eq!(room.vouch("brings", &second, &Person::new().key), Err(Out::NoName));

    let third = room.home.door.name(room.yes, &room.sam.key).unwrap();
    room.vouch("brings", &third, ai).unwrap();
    assert!(room.ai_page().is_ok());
    // What they had open before stays dead.
    assert_eq!(room.list(&room.ai, &page, 2), Out::NoName);
}

#[test]
fn one_the_owner_stopped_stays_out_until_a_new_yes() {
    let room = Room::new();
    let (door, ai) = (&room.home.door, &room.ai.key);
    room.vouch("brings", &room.page, ai).unwrap();
    let page = room.ai_page().unwrap();
    door.stop(ai);
    assert_eq!(room.list(&room.ai, &page, 1), Out::NoName);
    assert_eq!(room.ai_page(), STRANGER);
    let newer = door.name(room.yes, &room.sam.key).unwrap();
    assert_eq!(room.vouch("brings", &room.page, ai), Err(Out::NoYes));
    assert_eq!(room.vouch("brings", &newer, ai), Err(Out::NoYes));
    // Taking them back and bringing them in again is no way around it.
    room.vouch("leaves", &newer, ai).unwrap();
    let newest = door.name(room.yes, &room.sam.key).unwrap();
    assert_eq!(room.vouch("brings", &newest, ai), Err(Out::NoYes));
    assert!(matches!(room.list(&room.sam, &room.page, 2), Out::Done(_)));

    let yes = room.home.owner.yes(Yes { and_theirs: true, ..anything(&room.sam.key) });
    let fresh = door.name(yes, &room.sam.key).unwrap();
    room.vouch("brings", &fresh, ai).unwrap();
    assert!(door.name(yes, ai).is_ok());
    // And when their friend is stopped, so are they.
    door.stop(&room.sam.key);
    assert_eq!(door.name(yes, ai), STRANGER);
}

#[test]
fn nobody_fills_the_memory_with_keys() {
    let room = Room::new();
    let keys: Vec<String> = (0..100).map(|n| format!("key {n}")).collect();
    let came = keys.iter().take_while(|key| room.vouch("brings", &room.page, key).is_ok()).count();
    assert!((8..50).contains(&came), "{came}");
    // Coming and going, over and over: older pages are then refused for everybody, which costs them one new name.
    for key in &keys {
        room.vouch("leaves", &room.page, key).unwrap();
    }
    assert_eq!(room.vouch("brings", &room.page, &keys[0]), Err(Out::NoName));
    for key in &keys {
        let page = room.home.door.name(room.yes, &room.sam.key).unwrap();
        room.vouch("brings", &page, key).unwrap();
        room.vouch("leaves", &page, key).unwrap();
        assert_eq!(room.vouch("brings", &page, key), Err(Out::NoName));
        room.home.door.gone(&page);
    }
}
