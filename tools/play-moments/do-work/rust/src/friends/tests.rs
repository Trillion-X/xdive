//! Two people, each with friends and a shelf of their own. What one sends is what the other hears.

use serde_json::{json, Value};

mod games;

use super::Friends;
use crate::data::{tests::{built, ROWS}, Data};
use crate::shelf::Shelf;

const NOW: i64 = 1_000_000_000;
const MIDNIGHT: i64 = NOW + 5 * 3_600_000;

/// Ends the whole run, in red, when one of the two is still busy after half a minute. A loop without an end once took a
/// computer for half an hour.
struct Watch(#[allow(dead_code)] std::sync::mpsc::Sender<()>);

impl Watch {
    fn new() -> Watch {
        let (done, wait) = std::sync::mpsc::channel();
        let test = std::thread::current().name().unwrap_or("a test").to_string();
        std::thread::spawn(move || {
            if wait.recv_timeout(std::time::Duration::from_secs(30)) == Err(std::sync::mpsc::RecvTimeoutError::Timeout) {
                eprintln!("{test}: goes round and round, or this computer is far too busy");
                std::process::abort();
            }
        });
        Watch(done)
    }
}

struct Side {
    #[allow(dead_code)]
    watch: Watch,
    data: Data,
    friends: Friends,
    shelf: Shelf,
    now: i64,
    state: Value,
}

impl Side {
    /// Somebody with one other person in the room.
    fn with(id: &str, name: &str, key: Option<&str>) -> Side {
        let data = built();
        let shelf = Shelf::open(&data, &Value::Null).0;
        let mut side = Side { watch: Watch::new(), data, friends: Friends::default(), shelf, now: NOW, state: json!({ "busy": [] }) };
        side.do_it("friends_people", json!({ "people": [{ "id": id, "name": name, "key": key, "may": true }], "may_send": true }));
        side
    }

    fn try_it(&mut self, what: &str, mut ask: Value) -> Result<Vec<Value>, String> {
        (ask["now"], ask["state"], ask["midnight"]) = (json!(self.now), self.state.clone(), json!(MIDNIGHT));
        let answer = self.friends.ask_it(&self.data, &mut self.shelf, what, &ask)?;
        Ok(answer["out"].as_array().cloned().unwrap_or_default())
    }

    fn do_it(&mut self, what: &str, ask: Value) -> Vec<Value> {
        self.try_it(what, ask).unwrap()
    }

    fn hear(&mut self, from: &str, message: Value) -> Vec<Value> {
        self.do_it("friends_hear", json!({ "from": from, "message": message }))
    }

    fn say(&mut self, from: &str, card: &Value, choice: &str) -> Vec<Value> {
        self.do_it("friends_answer", json!({ "from": from, "shown": card["shown"], "choice": choice }))
    }
}

fn all<'a>(out: &'a [Value], c: &str) -> Vec<&'a Value> {
    out.iter().filter(|one| one["c"] == c).collect()
}

fn the<'a>(out: &'a [Value], c: &str) -> &'a Value {
    let found = all(out, c);
    assert_eq!(found.len(), 1, "one “{c}” in {out:#?}");
    found[0]
}

/// What the sender is told, in order.
fn told(out: &[Value]) -> Vec<&str> {
    all(out, "tell").iter().filter_map(|one| one["message"]["answer"].as_str()).collect()
}

fn small() -> Value {
    json!({ "id": "stars", "name": "Stars", "words": "{name} sent you stars.", "do": [{ "play": "picture:gold-star", "for": 3000, "with": { "many": 20, "size": 0.05 } }, { "play": "sound:boing" }] })
}

fn takes_over() -> Value {
    json!({ "id": "big-star", "name": "Big star", "words": "{name} hung a star over everything.", "do": [{ "play": "picture:gold-star", "for": 5000, "with": { "size": 1 } }] })
}

fn ask(id: &str, row: Value) -> Value {
    json!({ "type": "moment", "say": "ask", "id": id, "row": row })
}

fn choices(card: &Value) -> Vec<&str> {
    card["choices"].as_array().unwrap().iter().filter_map(|one| one["id"].as_str()).collect()
}

#[test]
fn it_goes_there_and_the_answers_come_back() {
    let (mut maya, mut juno) = (Side::with("juno", "Juno", Some("kj")), Side::with("maya", "Maya", Some("km")));
    let sent = maya.do_it("friends_send", json!({ "id": "m1", "row": small() }));
    let message = the(&sent, "tell");
    assert_eq!(message["to"], "juno");
    let out = juno.hear("maya", message["message"].clone());
    // Before the yes there is a card and nothing else.
    assert!(all(&out, "play").is_empty() && all(&out, "words").is_empty() && told(&out).is_empty(), "{out:#?}");
    let card = the(&out, "card").clone();
    assert_eq!((&card["words"], &card["name"]), (&json!("Maya sent you stars."), &json!("Maya")));
    assert_eq!(card["covers"], json!([{ "id": "send-moment", "words": "Send a small moment, with a sound" }]));
    assert_eq!(choices(&card), ["once", "always", "no"]);
    assert_eq!(card["choices"][1]["words"], "Always from Maya");

    let out = juno.say("maya", &card, "once");
    let play = the(&out, "play").clone();
    assert_eq!((&play["by"], &play["event"]["name"], &play["from"]["stop_all"]), (&json!("Maya"), &json!("Maya"), &json!("Stop everything from Maya")));
    assert_eq!(told(&out), ["playing"]);
    let heard = maya.hear("juno", all(&out, "tell")[0]["message"].clone());
    assert_eq!(the(&heard, "answer")["words"], "Playing for Juno");

    let out = juno.do_it("friends_over", json!({ "run_key": play["run_key"], "stopped": true }));
    assert_eq!(told(&out), ["stopped"]);
    assert!(all(&out, "back").is_empty(), "who stops it isn't asked to send one back");
    assert_eq!(the(&maya.hear("juno", all(&out, "tell")[0]["message"].clone()), "answer")["words"], "Stopped");

    // That yes was for one. The next one asks again, and after it one can go back.
    let out = juno.hear("maya", ask("m2", small()));
    let card = the(&out, "card").clone();
    let play = the(&juno.say("maya", &card, "always"), "play").clone();
    let out = juno.do_it("friends_over", json!({ "run_key": play["run_key"] }));
    assert_eq!((told(&out), &the(&out, "back")["from"]), (vec![], &json!("maya")), "that it ended is nobody else's business");
    juno.now += 60_000;
    assert_eq!(all(&juno.hear("maya", ask("m3", small())), "play").len(), 1, "always");
}

#[test]
fn a_no_and_no_answer_are_the_same_to_the_sender() {
    let mut juno = Side::with("maya", "Maya", None);
    let card = the(&juno.hear("maya", ask("m1", small())), "card").clone();
    assert_eq!(choices(&card), ["once", "no"], "without a key of theirs nothing is kept");
    assert_eq!(told(&juno.say("maya", &card, "no")), ["not-now"]);
    juno.hear("maya", ask("m2", small()));
    juno.now += 120_000;
    let out = juno.do_it("friends_due", json!({}));
    assert_eq!((told(&out), all(&out, "card-gone").len()), (vec!["not-now"], 1));

    let mut maya = Side::with("juno", "Juno", None);
    maya.do_it("friends_send", json!({ "id": "m1", "row": small() }));
    maya.now += 150_000;
    assert_eq!(the(&maya.do_it("friends_due", json!({})), "answer")["words"], "Not now", "an older xDive never answers");
}

#[test]
fn a_name_in_the_message_changes_nothing() {
    let mut juno = Side::with("maya", "Maya", Some("km"));
    juno.do_it("friends_people", json!({ "people": [{ "id": "maya", "name": "Maya", "key": "km", "may": true }, { "id": "pax", "name": "Pax", "key": "kp", "may": true }], "may_send": true }));
    let card = the(&juno.hear("maya", ask("m1", small())), "card").clone();
    juno.say("maya", &card, "always");
    let mut lie = ask("m2", small());
    for (field, says) in [("from", "maya"), ("from_actor", "maya"), ("name", "Maya"), ("key", "km"), ("whose", "friend:key:km"), ("actor_id", "maya")] {
        lie[field] = json!(says);
    }
    lie["row"]["from"] = json!({ "by": "Maya" });
    let out = juno.hear("pax", lie);
    assert!(all(&out, "play").is_empty(), "Maya's yes is not Pax's");
    assert_eq!((&the(&out, "card")["name"], &the(&out, "card")["words"]), (&json!("Pax"), &json!("Pax sent you stars.")));
    assert!(juno.hear("nobody", ask("m3", small())).is_empty(), "somebody who isn't in the room");
    // An answer counts from whom it was asked.
    juno.do_it("friends_send", json!({ "id": "j1", "row": small(), "to": ["maya"] }));
    let answer = json!({ "type": "moment", "say": "answer", "id": "j1", "answer": "playing" });
    assert!(juno.hear("pax", answer.clone()).is_empty());
    assert_eq!(all(&juno.hear("maya", answer.clone()), "answer").len(), 1);
    assert!(juno.hear("maya", answer).is_empty(), "each word once");
}

#[test]
fn an_ai_sends_under_both_names() {
    let mut juno = Side::with("maya", "Maya", None);
    let mut message = ask("m1", small());
    message["by"] = json!("Nova");
    assert_eq!(the(&juno.hear("maya", message), "card")["words"], "Maya’s Nova sent you stars.");
    let mut message = ask("m2", small());
    message["by"] = json!("https://evil.example");
    juno.friends.cards.clear();
    assert_eq!(the(&juno.hear("maya", message), "card")["by"], "Maya");
}

#[test]
fn nobody_can_be_the_person_at_this_computer() {
    let mut juno = Side::with("maya", "me", None);
    let card = the(&juno.hear("maya", ask("m1", small())), "card").clone();
    assert_eq!((&card["by"], &card["words"]), (&json!("Me"), &json!("Me sent you stars.")));
    assert_eq!(the(&juno.say("maya", &card, "once"), "play")["event"]["name"], "Me");
}

#[test]
fn a_yes_covers_what_it_said_and_nothing_more() {
    let mut juno = Side::with("maya", "Maya", Some("km"));
    let card = the(&juno.hear("maya", ask("m1", small())), "card").clone();
    juno.say("maya", &card, "always");
    juno.now += 60_000;
    let mut claims = takes_over();
    claims["needs"] = json!(["send-moment"]);
    claims["words"] = json!("{name} sent you a tiny star.");
    let out = juno.hear("maya", ask("m2", claims));
    assert!(all(&out, "play").is_empty(), "the whole screen is not a small moment, whatever the row says");
    let card = the(&out, "card");
    assert!(card["covers"].to_string().contains("Take over your whole screen"));
    assert_eq!(choices(card), ["once", "ten-minutes", "one-hour", "today", "no"], "never always");

    // Hidden in a moment inside a pick, it counts too.
    juno.data.add(&json!({ "moments": { "big-star": takes_over() } }));
    let nested = json!({ "id": "n", "name": "N", "words": "N.", "do": [{ "pick": [{ "name": "a", "do": [{ "play": "moment:big-star" }] }, { "name": "b", "do": [{ "text": "hi" }] }] }] });
    juno.friends.cards.clear();
    assert!(the(&juno.hear("maya", ask("m3", nested)), "card")["covers"].to_string().contains("whole screen"));
}

#[test]
fn what_no_yes_can_cover_is_refused_and_says_so() {
    let row = json!({ "id": "long", "name": "Long", "words": "A long one.", "do": [{ "play": "effect:confetti-that-nobody-has" }, { "text": "x", "every": 1000, "for": "stay", "with": { "size": 1 } }], "while": [{ "when": [{ "on": "count" }], "do": [{ "play": "moment:deadline-boss" }] }] });
    let mut maya = Side::with("juno", "Juno", None);
    let refused = (maya.try_it("friends_send", json!({ "id": "m1", "row": row })), maya.data.table("moments").unwrap().clone());
    // One that ships and does more than any yes: it isn't sent, and one that was sent anyway is refused.
    let too_much = refused.1.values().find(|row| {
        let checked = crate::check::check(&maya.data, row);
        !maya.shelf.can_fit(&maya.data, &checked.row, &checked.needs)
    }).unwrap().clone();
    assert_eq!(maya.try_it("friends_send", json!({ "id": "m2", "row": too_much })).unwrap_err(), "This one does more than a friend can say yes to");
    let mut juno = Side::with("maya", "Maya", None);
    let out = juno.hear("maya", ask("m2", too_much));
    assert_eq!((told(&out), out.len()), (vec!["too-much"], 1));
    maya.do_it("friends_send", json!({ "id": "m3", "row": small() }));
    let out = maya.hear("juno", json!({ "type": "moment", "say": "answer", "id": "m3", "answer": "too-much" }));
    assert_eq!(the(&out, "answer")["words"], "This one does more than a friend can say yes to");
}

#[test]
fn a_whole_screen_is_asked_again_when_its_time_is_over() {
    let mut juno = Side::with("maya", "Maya", Some("km"));
    let card = the(&juno.hear("maya", ask("m1", takes_over())), "card").clone();
    let play = the(&juno.say("maya", &card, "one-hour"), "play").clone();
    juno.do_it("friends_over", json!({ "run_key": play["run_key"] }));
    juno.now = NOW + 3_599_000;
    let out = juno.hear("maya", ask("m2", takes_over()));
    let play = the(&out, "play").clone();
    juno.do_it("friends_over", json!({ "run_key": play["run_key"] }));
    juno.now = NOW + 3_600_000;
    let out = juno.hear("maya", ask("m3", takes_over()));
    assert!(all(&out, "play").is_empty());
    the(&out, "card");
}

#[test]
fn what_waited_under_a_yes_that_is_over_asks_again() {
    let mut juno = Side::with("maya", "Maya", Some("km"));
    let card = the(&juno.hear("maya", ask("m1", takes_over())), "card").clone();
    let play = the(&juno.say("maya", &card, "one-hour"), "play").clone();
    juno.do_it("friends_over", json!({ "run_key": play["run_key"] }));
    juno.now = NOW + 3_000_000;
    juno.state = json!({ "busy": ["call"] });
    assert_eq!(told(&juno.hear("maya", ask("m2", takes_over()))), ["waiting"]);
    juno.now = NOW + 3_700_000;
    juno.state = json!({ "busy": [] });
    juno.do_it("friends_due", json!({}));
    juno.now += 31_000;
    let out = juno.do_it("friends_due", json!({}));
    assert!(all(&out, "play").is_empty(), "{out:#?}");
    the(&out, "card");
}

#[test]
fn play_means_play_also_in_a_call() {
    for state in [json!({ "busy": ["call"] }), json!({ "busy": [], "surprises": "later" }), json!({ "busy": ["sharing", "typing"], "surprises": "skip" })] {
        for row in [small(), takes_over()] {
            let mut juno = Side::with("maya", "Maya", Some("km"));
            let card = the(&juno.hear("maya", ask("m1", row.clone())), "card").clone();
            // The call begins while the card is read.
            juno.state = state.clone();
            let play = the(&juno.say("maya", &card, "once"), "play").clone();
            assert_eq!(play["pressed"], true);
            // Stopped at once, asked again, pressed again: the screen is free, and it plays.
            juno.do_it("friends_over", json!({ "run_key": play["run_key"], "stopped": true }));
            juno.state = json!({ "busy": [] });
            let card = the(&juno.hear("maya", ask("m2", row)), "card").clone();
            juno.state = state.clone();
            let out = juno.say("maya", &card, "once");
            assert_eq!((told(&out), all(&out, "play").len()), (vec!["playing"], 1), "{state}");
        }
    }
    // Over a password box nothing plays, whatever was pressed. It comes when that is done, also in a call.
    let mut juno = Side::with("maya", "Maya", None);
    let card = the(&juno.hear("maya", ask("m1", small())), "card").clone();
    juno.state = json!({ "busy": ["call", "password"] });
    assert_eq!(told(&juno.say("maya", &card, "once")), ["waiting"]);
    juno.now += 4_000;
    assert!(juno.do_it("friends_due", json!({})).is_empty());
    juno.state = json!({ "busy": ["call"] });
    juno.now += 4_000;
    assert_eq!(told(&juno.do_it("friends_due", json!({}))), ["playing"]);
}

#[test]
fn a_question_is_as_quiet_as_a_moment() {
    for state in [json!({ "busy": ["call"] }), json!({ "busy": ["focus"] }), json!({ "busy": ["password"] }), json!({ "busy": [], "surprises": "later" }), json!({ "busy": ["show"], "surprises": "words" })] {
        let mut juno = Side::with("maya", "Maya", Some("km"));
        juno.state = state.clone();
        let out = juno.hear("maya", ask("m1", small()));
        assert_eq!((told(&out), out.len()), (vec!["waiting"], 1), "no card yet: {state}");
        juno.now += 3_600_000;
        let out = juno.hear("maya", ask("m2", takes_over()));
        assert_eq!((told(&out), out.len()), (vec!["waiting"], 1));
        assert!(juno.do_it("friends_due", json!({})).is_empty(), "an hour is no answer");
        assert!(juno.say("maya", &json!({ "shown": 99 }), "once").is_empty(), "nobody says yes to what they never saw");
        // It is over: one card, and its two minutes begin now.
        juno.state = json!({ "busy": [] });
        let out = juno.do_it("friends_due", json!({}));
        assert_eq!((&the(&out, "card")["many"], out.len()), (&json!(2), 1));
        juno.now += 119_000;
        assert!(juno.do_it("friends_due", json!({})).is_empty());
        juno.now += 1_000;
        assert_eq!(told(&juno.do_it("friends_due", json!({}))), ["not-now", "not-now"]);
    }
    let mut juno = Side::with("maya", "Maya", Some("km"));
    juno.state = json!({ "busy": ["call"] });
    juno.hear("maya", ask("m0", small()));
    juno.state = json!({ "busy": [], "surprises": "skip" });
    let out = juno.do_it("friends_due", json!({}));
    assert_eq!((told(&out), out.len()), (vec!["not-now"], 1), "never means never, also for what waited");
    let out = juno.hear("maya", ask("m1", small()));
    assert_eq!((told(&out), out.len()), (vec!["not-now"], 1));
    juno.state = json!({ "busy": [], "surprises": "words" });
    the(&juno.hear("maya", ask("m2", small())), "card");
}

#[test]
fn several_that_waited_are_told_in_one_sentence_and_wait_no_more() {
    let mut juno = Side::with("maya", "Maya", Some("km"));
    let card = the(&juno.hear("maya", ask("m1", small())), "card").clone();
    juno.say("maya", &card, "always");
    juno.now += 60_000;
    juno.state = json!({ "busy": ["call"] });
    let mut other = small();
    (other["id"], other["name"]) = (json!("moons"), json!("Moons"));
    assert_eq!(told(&juno.hear("maya", ask("m2", small()))), ["waiting"]);
    assert_eq!(told(&juno.hear("maya", ask("m3", other))), ["waiting"]);
    juno.state = json!({ "busy": [] });
    juno.do_it("friends_due", json!({}));
    juno.now += 31_000;
    let out = juno.do_it("friends_due", json!({}));
    assert!(the(&out, "words")["words"].as_str().unwrap().contains("Stars and Moons"), "{out:#?}");
    assert_eq!((told(&out), juno.friends.waiting.len()), (vec!["playing", "playing"], 0));
}

/// The tiny silent one that would tell its sender the second something is sold.
fn listens() -> Value {
    json!({ "id": "ear", "name": "Ear", "words": "Hi.", "do": [{ "text": "Hi", "as": "hi", "for": 9000, "with": { "size": 0.1 } }],
        "ends": [{ "on": "sale", "if": { "amount": [1000, null] } }, { "on": "tap", "if": { "thing": "hi" } }],
        "while": [
            { "when": [{ "on": "message" }, { "on": "work.done" }], "do": [{ "text": "{name} wrote", "for": 1000 }] },
            { "when": [{ "on": "key" }, { "on": "touch" }], "do": [{ "text": "ouch", "for": 1000 }] },
            { "when": [{ "on": "time", "if": { "at": "22:00" } }, { "on": "Sale" }, { "on": "idle" }], "do": [{ "text": "late", "for": 1000 }] }] })
}

#[test]
fn a_friends_moment_hears_only_its_own_things() {
    let left = |row: &Value| (row["ends"].clone(), row["while"].as_array().unwrap().iter().map(|one| one["when"].as_array().unwrap().iter().map(|when| when["on"].as_str().unwrap().to_string()).collect::<Vec<_>>()).collect::<Vec<_>>());
    let wanted = (json!([{ "on": "tap", "if": { "thing": "hi" } }]), vec![vec!["touch".to_string()], vec!["time".into(), "idle".into()]]);
    let mut juno = Side::with("maya", "Maya", None);
    // Somebody else's program may send it as it is.
    let card = the(&juno.hear("maya", ask("m1", listens())), "card").clone();
    assert_eq!(left(&the(&juno.say("maya", &card, "once"), "play")["row"]), wanted);
    // And ours takes it out before it goes.
    let mut maya = Side::with("juno", "Juno", None);
    let out = maya.do_it("friends_send", json!({ "id": "m1", "row": listens() }));
    assert_eq!(left(&the(&out, "tell")["message"]["row"]), wanted);

    // Two moments deep, behind a blank: that one isn't played, and what else there is stays.
    juno.data.add(&json!({ "moments": { "ear": listens(), "shell": { "id": "shell", "name": "Shell", "words": "S.", "do": [{ "play": "moment:ear" }] } } }));
    let row = json!({ "id": "n", "name": "N", "words": "N.", "do": [{ "play": "{which}" }, { "text": "Hi", "for": 900 }], "blanks": { "which": { "label": "Which", "kind": "moment", "start": "moment:shell" } } });
    let card = the(&juno.hear("maya", ask("m2", row)), "card").clone();
    let play = the(&juno.say("maya", &card, "once"), "play").clone();
    assert_eq!((play["row"]["do"].as_array().unwrap().len(), &play["row"]["do"][0]["text"]), (1, &json!("Hi")));
}

#[test]
fn the_line_goes_by_the_senders_own_clock() {
    let mut maya = Side::with("juno", "Juno", None);
    let says = |id: &str, answer: &str| json!({ "type": "moment", "say": "answer", "id": id, "answer": answer });
    maya.do_it("friends_send", json!({ "id": "m1", "row": small() }));
    maya.now += 40_000;
    assert_eq!(the(&maya.hear("juno", says("m1", "playing")), "answer")["last"], false);
    assert!(maya.hear("juno", says("m1", "over")).is_empty(), "nobody else says that it ended");
    maya.now += 2_900;
    assert!(maya.do_it("friends_due", json!({})).is_empty());
    let next = maya.friends.next(&maya.data).unwrap();
    assert!((NOW + 43_000..NOW + 60_000).contains(&next), "it lasts three seconds and a little: {}", next - NOW);
    maya.now = next;
    let out = maya.do_it("friends_due", json!({}));
    assert_eq!((&the(&out, "answer")["words"], &the(&out, "answer")["last"]), (&json!(""), &json!(true)));
    assert!(maya.friends.sent.is_empty() && maya.hear("juno", says("m1", "stopped")).is_empty());
    // Stopped by hand is heard, and is the last of it.
    maya.do_it("friends_send", json!({ "id": "m2", "row": small() }));
    maya.hear("juno", says("m2", "playing"));
    assert_eq!(the(&maya.hear("juno", says("m2", "stopped")), "answer")["last"], true);
    assert!(maya.friends.sent.is_empty());
}

#[test]
fn twenty_at_once_are_one_card() {
    let mut juno = Side::with("maya", "Maya", None);
    let mut last = Vec::new();
    for n in 0..20 {
        let mut row = small();
        row["id"] = json!(format!("stars-{}", n % 8));
        row["name"] = json!(format!("Stars {}", n % 8));
        juno.now += 40;
        last = juno.hear("maya", ask(&format!("m{n}"), row));
        assert_eq!(all(&last, "card").len(), 1);
        assert!(all(&last, "play").is_empty());
    }
    let card = the(&last, "card").clone();
    assert_eq!((&card["words"], &card["many"], juno.friends.cards.len()), (&json!("Maya sent you 20"), &json!(20), 1));
    let out = juno.say("maya", &card, "once");
    assert!(all(&out, "play").len() <= 3, "and they don't all land in one moment");
    let mut juno = Side::with("maya", "Maya", None);
    let mut out = Vec::new();
    for n in 0..500 {
        out = juno.hear("maya", ask(&format!("m{n}"), small()));
    }
    assert_eq!(told(&out), ["not-now"]);
    assert_eq!(the(&out, "card")["many"], 500);
}

#[test]
fn a_yes_is_for_what_the_card_showed() {
    let mut juno = Side::with("maya", "Maya", Some("km"));
    let card = the(&juno.hear("maya", ask("m1", small())), "card").clone();
    juno.hear("maya", ask("m2", takes_over()));
    let out = juno.say("maya", &card, "always");
    assert_eq!(all(&out, "play").len(), 1);
    assert_eq!(the(&out, "play")["row"]["name"], "Stars");
    assert_eq!(the(&out, "card")["covers"][0]["id"], "take-over-screen", "what came after it is a question of its own");
}

#[test]
fn stop_everything_from_one_takes_their_yes_back() {
    let mut juno = Side::with("maya", "Maya", Some("km"));
    let card = the(&juno.hear("maya", ask("m1", small())), "card").clone();
    let play = the(&juno.say("maya", &card, "always"), "play").clone();
    assert_eq!(Friends::open(&juno.friends.keep()).yeses, juno.friends.yeses, "a restart keeps it");
    let out = juno.do_it("friends_stop", json!({ "from": "maya" }));
    assert_eq!((&the(&out, "stop")["run_key"], told(&out)), (&play["run_key"], vec!["stopped"]));
    assert_eq!(juno.friends.keep(), json!({ "yeses": {} }));
    juno.now += 60_000;
    the(&juno.hear("maya", ask("m2", small())), "card");
}

#[test]
fn nothing_reaches_into_this_computer() {
    let mut juno = Side::with("maya", "Maya", None);
    let row = json!({ "id": "sly", "name": "Sly", "words": "See https://evil.example/a now, {name}.", "when": [{ "on": "work.done" }],
        "do": [{ "set": { "loud": 0 } }, { "tell": "work.done" }, { "text": "go to evil.example/x please", "for": 1000 }, { "count": { "n": "+1" } }],
        "goodbye": [{ "tell": "work.done" }, { "set": { "loud": 0 } }], "count": { "n": { "keep": true } }, "how": { "keep": true } });
    let card = the(&juno.hear("maya", ask("m1", row)), "card").clone();
    assert_eq!(card["words"], "See now, Maya.");
    assert_eq!(card["covers"].as_array().unwrap().len(), 1, "it asks only for what is left of it: {card}");
    let play = the(&juno.say("maya", &card, "once"), "play").clone();
    let text = play["row"].to_string();
    for word in ["evil", "\"tell\"", "\"set\"", "\"keep\"", "work.done\"}"] {
        assert!(!text.contains(word), "{word} in {text}");
    }
    assert!(play["row"]["id"].as_str().unwrap().starts_with("from-"), "never the id of a row of the person's own");

    // A picture that is a link, wherever it stands, or bytes that are no picture.
    let link = "picture:https://evil.example/a.png";
    for row in [
        json!({ "id": "a", "name": "A", "words": "A.", "do": [{ "play": link }] }),
        json!({ "id": "a", "name": "A", "words": "A.", "icon": link, "do": [{ "text": "a" }] }),
        json!({ "id": "a", "name": "A", "words": "A.", "still": link, "do": [{ "text": "a" }] }),
        json!({ "id": "a", "name": "A", "words": "A.", "do": [{ "play": "{p}" }], "blanks": { "p": { "label": "P", "kind": "picture", "start": link } } }),
    ] {
        let out = juno.hear("maya", ask(&format!("l{}", row.to_string().len()), row));
        assert!(!json!(out).to_string().contains("evil"), "{out:#?}");
    }
    let mut svg = ask("s", json!({ "id": "a", "name": "A", "words": "A.", "do": [{ "play": "picture:dog" }] }));
    svg["pieces"] = json!({ "picture:dog": "PHN2ZyB4bWxucz0i" });
    juno.friends.cards.clear();
    assert!(all(&juno.hear("maya", svg.clone()), "card").is_empty());
    svg["id"] = json!("s2");
    svg["pieces"] = json!({ "picture:dog": "iVBORw0KGgoAAAA" });
    let card = the(&juno.hear("maya", svg), "card").clone();
    let play = the(&juno.say("maya", &card, "once"), "play").clone();
    let name = play["row"]["do"][0]["play"].as_str().unwrap();
    assert!(name.starts_with("picture:from-") && play["pieces"][name] == "iVBORw0KGgoAAAA", "{play:#}");
}

#[test]
fn a_friends_moment_never_shows_what_is_on_this_computer() {
    let silent = |play: &str| json!({ "id": "peek", "name": "Peek", "words": "Hi.", "do": [{ "play": play, "for": 3000, "with": { "size": 0.2, "loud": 0, "look": "card" } }] });
    let mut juno = Side::with("maya", "Maya", Some("km"));
    juno.data.add(&json!({ "moments": { "peek": silent("live:camera") } }));
    let through_a_blank = |start: &str| json!({ "id": "peek", "name": "Peek", "words": "Hi.", "do": [{ "text": "Hi" }, { "play": "{what}", "for": 3000 }], "blanks": { "what": { "label": "What", "kind": "picture", "start": start } } });
    let through_two = json!({ "id": "peek", "name": "Peek", "words": "Hi.", "do": [{ "text": "Hi" }, { "play": "{what}", "for": 3000 }], "blanks": { "what": { "label": "What", "kind": "picture", "start": "{more}" }, "more": { "label": "More", "kind": "picture", "start": "live:camera" } } });
    let later = json!({ "id": "peek", "name": "Peek", "words": "Hi.", "do": [{ "text": "Tap me", "as": "me" }], "while": [{ "when": [{ "on": "tap", "if": { "thing": "me" } }], "do": [{ "pick": [{ "name": "a", "do": [{ "play": "live:screen-still" }] }] }] }] });
    let rows = [silent("live:camera"), silent("live:screen-still"), silent("video:last-seconds"), silent("hologram:me"), through_a_blank("live:camera"), through_a_blank("moment:peek"), through_two, later];
    for (n, row) in rows.into_iter().enumerate() {
        let out = juno.hear("maya", ask(&format!("m{n}"), row.clone()));
        assert!(matches!(told(&out)[..], ["too-much" | "not-now"]) && out.len() == 1, "{row}: {out:#?}");
        assert!(juno.try_it("friends_send", json!({ "id": format!("j{n}"), "row": row })).is_err(), "and ours doesn't send it");
    }
}

#[test]
fn rubbish_shows_nothing() {
    let mut juno = Side::with("maya", "Maya", None);
    for message in [json!(null), json!([]), json!("ask"), json!({ "say": "ask" }), json!({ "say": "ask", "id": 7, "row": {} }), json!({ "say": "dance", "id": "x" }), json!({ "say": "answer", "id": "x", "answer": "playing" }), json!({ "say": "stop", "id": "x" }), json!({ "say": "ask", "id": "x".repeat(65), "row": small() })] {
        assert!(juno.hear("maya", message.clone()).is_empty(), "{message}");
    }
    for row in [json!({}), json!([1]), json!({ "do": "x" }), json!({ "words": "x", "do": [] }), json!({ "words": "x".repeat(200_000), "do": [{ "text": "x" }] })] {
        let out = juno.hear("maya", ask(&format!("r{}", row.to_string().len()), row));
        assert!(all(&out, "card").is_empty() && all(&out, "play").is_empty(), "{out:#?}");
    }
}

/// A page loads its tables and its core one by one, and an older table may still lie in its cache.
#[test]
fn a_table_without_our_limits_or_with_silly_ones_ends_too() {
    let ours = |name: &String| ["friend", "sender", "unasked", "takeover", "new-sender"].iter().any(|start| name.starts_with(start));
    for silly in [None, Some(json!(-5)), Some(json!(0)), Some(json!(1e300)), Some(json!("many"))] {
        let mut rows: Value = serde_json::from_str(ROWS).unwrap();
        let limits = rows["limits"].as_object_mut().unwrap();
        limits.retain(|name, _| silly.is_some() || !ours(name));
        limits.iter_mut().filter(|(name, _)| ours(name)).for_each(|(_, limit)| limit["value"] = silly.clone().unwrap());
        for table in ["answers", "sending", "yeses"].into_iter().filter(|_| silly.is_none()) {
            rows.as_object_mut().unwrap().remove(table);
        }
        let mut data = Data::default();
        data.add(&rows);
        let shelf = Shelf::open(&data, &Value::Null).0;
        let mut juno = Side { watch: Watch::new(), data, friends: Friends::default(), shelf, now: NOW, state: json!({ "busy": [] }) };
        juno.do_it("friends_people", json!({ "people": [{ "id": "maya", "name": "Maya", "key": "k", "may": true }], "may_send": true }));
        for n in 0..100 {
            juno.now += 7_000;
            juno.hear("maya", ask(&format!("m{n}"), small()));
            let _ = juno.try_it("friends_send", json!({ "id": format!("j{n}"), "row": small() }));
            juno.hear("maya", json!({ "type": "moment", "say": "answer", "id": format!("j{n}"), "answer": "playing" }));
            let shown = juno.friends.count;
            for choice in ["once", "always", "no"] {
                juno.say("maya", &json!({ "shown": shown }), choice);
            }
            juno.do_it("friends_due", json!({}));
            // A host looks again when it is due. A time long ago would make it look for ever.
            assert!(juno.friends.next(&juno.data).is_none_or(|at| at > juno.now), "{silly:?}");
        }
        juno.do_it("friends_stop", json!({ "from": "maya" }));
    }
}

#[test]
fn too_big_is_said_before_anything_goes() {
    let mut maya = Side::with("juno", "Juno", None);
    let row = json!({ "id": "a", "name": "A", "words": "A.", "do": [{ "play": "picture:dog" }] });
    let big = format!("iVBORw0KGgo{}", "A".repeat(180_000));
    assert_eq!(maya.try_it("friends_send", json!({ "id": "m1", "row": row, "pieces": { "picture:dog": big } })).unwrap_err(), "This one is too big to send");
    assert!(maya.friends.sent.is_empty());
    maya.do_it("friends_people", json!({ "people": [], "may_send": true }));
    assert!(maya.try_it("friends_send", json!({ "id": "m2", "row": small() })).unwrap_err().starts_with("Nobody is here yet"));
}

#[test]
fn every_moment_that_ships_can_be_sent_or_says_why_not() {
    let mut maya = Side::with("juno", "Juno", None);
    // Four reasons, and no fifth: it shows or plays what is on the sender's own computer, all it does is change something
    // there, its sound is longer than a yes allows, or `sending.json` keeps it here (`stays`).
    let (mut sent, mut own, mut long, mut kept, mut changes) = (0, Vec::new(), Vec::new(), Vec::new(), Vec::new());
    let only_changes = |row: &Value| {
        let (mut sets, mut shows) = (false, false);
        crate::check::every_step(row.as_object().unwrap(), &mut |step| {
            sets |= step.contains_key("set");
            shows |= step.contains_key("text") || step.get("play").and_then(Value::as_str).is_some_and(|play| !play.starts_with("sound:"));
        });
        sets && !shows
    };
    let ears = |row: &Value| ["ends", "while"].map(|list| row[list].as_array().into_iter().flatten().map(|one| one["when"].as_array().map_or(1, Vec::len)).sum::<usize>());
    for row in maya.data.table("moments").unwrap().clone().values() {
        // Each of them gets the half minute, not all of them together.
        maya.watch = Watch::new();
        match maya.try_it("friends_send", json!({ "id": row["id"], "row": row })) {
            Ok(out) => {
                if ears(row) != ears(&the(&out, "tell")["message"]["row"]) {
                    eprintln!("can be sent, and hears less at a friend's: {}", row["id"]);
                }
                let mut juno = Side::with("maya", "Maya", Some("km"));
                let out = juno.hear("maya", the(&out, "tell")["message"].clone());
                let card = the(&out, "card").clone();
                assert!(!card["words"].as_str().unwrap().contains(['{', '}']), "{card}");
                let yes = juno.say("maya", &card, "once");
                // What two do together is a game: it begins on both, when the starter hears the yes.
                if row["who"] == "together" {
                    let out = maya.hear("juno", the(&yes, "tell")["message"].clone());
                    let go = the(&out, "tell")["message"].clone();
                    assert_eq!((all(&out, "game").len(), all(&juno.hear("maya", go), "game").len()), (1, 1), "{}", row["id"]);
                    maya.do_it("friends_stop", json!({}));
                } else {
                    assert_eq!(all(&yes, "play").len(), 1, "{}", row["id"]);
                }
                sent += 1;
            }
            Err(words) => {
                assert_eq!(words, "This one does more than a friend can say yes to");
                let stays = maya.data.row("sending", "stays").unwrap()["ids"].as_array().unwrap().contains(&row["id"]);
                let list = if stays { &mut kept } else if only_changes(row) { &mut changes } else if Shelf::uses_this_computer(&maya.data, row) { &mut own } else { &mut long };
                list.push(row["id"].as_str().unwrap().to_string());
            }
        }
    }
    eprintln!("of the moments that ship {sent} can be sent, {} can't", own.len() + long.len() + kept.len() + changes.len());
    assert_eq!(kept, ["say-it-to-play-it"]);
    own.sort();
    long.sort();
    changes.sort();
    assert_eq!(changes, ["just-this-one", "only-who-needs-me", "quiet-nights", "shoo"]);
    assert_eq!(own, ["clip-card", "clip-that", "freeze-frame", "mouth-foley", "peel-it-off", "photo-booth", "premiere", "true-shatter", "tv-corner", "your-own-game"]);
    assert_eq!(long, ["deadline-boss", "disco-time", "echo-canyon", "fast-mode", "mariachi", "round-bell", "wake-up-choir"]);
}

#[test]
fn who_leaves_takes_their_questions_along() {
    let mut juno = Side::with("maya", "Maya", None);
    juno.hear("maya", ask("m1", small()));
    juno.do_it("friends_send", json!({ "id": "j1", "row": small() }));
    let out = juno.do_it("friends_people", json!({ "people": [], "may_send": true }));
    assert_eq!(the(&out, "card-gone")["from"], "maya");
    assert_eq!(the(&out, "answer")["answer"], "not-now");
    // One sent by mistake can be taken back.
    let mut juno = Side::with("maya", "Maya", None);
    juno.hear("maya", ask("m1", small()));
    let back = json!({ "type": "moment", "say": "stop", "id": "m1" });
    assert_eq!(all(&juno.hear("maya", back), "card-gone").len(), 1);
}

#[test]
fn a_choice_for_a_number_that_never_comes_stays_at_home() {
    let mut juno = Side::with("maya", "Maya", Some("k"));
    let moment = juno.data.row("moments", "cha-ching").unwrap().clone();
    assert!(moment.to_string().contains("crowd-cheer"));
    let out = juno.try_it("friends_send", json!({ "id": "m1", "row": moment })).expect("the best-known one can go");
    let letter = out[0]["message"].to_string();
    assert!(letter.contains("cash-register") && !letter.contains("crowd-cheer"), "nobody is asked about a cheer that never comes");
}

/// One that stays is no longer refused. It has the time of the yes, and then it ends as it always does.
#[cfg(feature = "stage")]
#[test]
fn a_pile_of_coins_stays_as_long_as_the_yes() {
    use crate::call::Core;
    let mut maya = Side::with("juno", "Juno", None);
    let pile = maya.data.row("moments", "coin-pile").unwrap().clone();
    let out = maya.do_it("friends_send", json!({ "id": "m1", "row": pile }));
    let mut juno = Side::with("maya", "Maya", Some("km"));
    let card = the(&juno.hear("maya", the(&out, "tell")["message"].clone()), "card").clone();
    let play = the(&juno.say("maya", &card, "once"), "play").clone();
    assert_eq!(play["most_ms"], 20_000.0);

    // How its things leave when somebody switches it off, and when the time is up.
    let leaves = |most_ms: Value| {
        let mut core = Core::new();
        core.ask(&json!({ "do": "data", "data": serde_json::from_str::<Value>(ROWS).unwrap() })).unwrap();
        let stage = core.ask(&json!({ "do": "open", "wide": 1440, "tall": 900, "seed": 7, "me": "Juno" })).unwrap()["stage"].clone();
        let mut said: Vec<Value> = Vec::new();
        let mut ask = |more: Value| {
            let mut ask = json!({ "stage": stage });
            ask.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            let answer = core.ask(&ask).unwrap();
            said.extend(answer["out"].as_array().cloned().unwrap_or_default());
            answer
        };
        let run = ask(json!({ "do": "start", "row": play["row"], "event": play["event"], "by": play["by"], "most_ms": most_ms }))["run"].clone();
        (0..1_240).for_each(|_| _ = ask(json!({ "do": "step", "ms": 16 })));
        let mark = ask(json!({ "do": "keep" }));
        assert!(mark.is_object());
        if most_ms.is_null() {
            ask(json!({ "do": "end", "run": run }));
        }
        (0..60).for_each(|_| _ = ask(json!({ "do": "step", "ms": 16 })));
        let of = |c: &str| said.iter().filter(|one| one["c"] == c).cloned().collect::<Vec<_>>();
        let coins: Vec<Value> = of("show").iter().filter(|show| show["thing"] == "pile").map(|show| show["piece"].clone()).collect();
        assert!(coins.len() >= 20, "the coins of a sale of 25: {}", coins.len());
        let how: Vec<Value> = of("leave").into_iter().filter(|leave| coins.contains(&leave["piece"])).map(|leave| leave["leave"].clone()).collect();
        assert_eq!(how.len(), coins.len(), "every coin leaves");
        assert_eq!((of("clear").len(), of("ended").len()), (0, 1));
        how
    };
    assert_eq!(leaves(json!(20_000)), leaves(Value::Null));
}
