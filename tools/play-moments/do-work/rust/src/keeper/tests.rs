use super::*;
use crate::call::Core;
use crate::data::tests::{built as rows, ROWS};

const START: i64 = 1_798_000_000_000;

/// An app with its keeper: it takes what comes out, and its clock only goes when it is told to.
struct App {
    keeper: Keeper<Held>,
    data: Data,
    now: Now,
    out: Out,
}

impl App {
    fn open(data: Data, kept: &Value) -> App {
        let now = Now { ms: START, ahead: -360 };
        let (keeper, troubles) = Keeper::open(data.clone(), Held::read(kept), now);
        assert!(troubles.is_empty(), "{troubles:?}");
        App { keeper, data, now, out: Out::new() }
    }

    fn new() -> App {
        App::open(rows(), &Value::Null)
    }

    /// With somebody there who draws.
    fn ready() -> App {
        let mut app = App::new();
        app.ask("moment:ready", json!({}));
        app
    }

    fn try_it(&mut self, op: &str, ask: Value, ai: Option<&Asker>) -> Result<Value, Wrong> {
        self.now.ms += 1;
        let answer = self.keeper.op(op, &ask, ai, self.now, &mut self.out);
        self.keeper.settle();
        answer
    }

    fn ask(&mut self, op: &str, ask: Value) -> Value {
        self.try_it(op, ask.clone(), None).unwrap_or_else(|why| panic!("{op} {ask}: {}", why.words()))
    }

    /// Why a call was refused.
    fn refused(&mut self, op: &str, ask: Value) -> String {
        self.try_it(op, ask.clone(), None).expect_err(&format!("{op} {ask}")).words().to_string()
    }

    fn told(&mut self, event: Value) {
        self.ask("moment:told", json!({ "event": event }));
    }

    fn said(&mut self, words: &str) {
        self.ask("moment:told", json!({ "event": { "on": "said", "words": words }, "own": true }));
    }

    /// The messages of one kind since the last look.
    fn sent(&mut self, kind: &str) -> Vec<Value> {
        self.out.drain(..).filter(|message| message["type"] == kind).collect()
    }

    /// Written, read back as text, and opened again.
    fn restart(mut self) -> App {
        self.keeper.save().unwrap();
        let kept = serde_json::from_str(&self.keeper.store.to_value().to_string()).unwrap();
        App::open(self.data, &kept)
    }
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

#[test]
fn a_restart_keeps_rows_numbers_and_what_stays() {
    let mut app = App::new();
    app.ask("moments_make", json!({ "row": coins() }));
    app.ask("moments_make", json!({ "row": night() }));
    for (id, amount) in [("s1", 25), ("s2", 10), ("s2", 10)] {
        app.told(json!({ "on": "sale", "id": id, "name": "Juno", "amount": amount, "shown": "$25" }));
    }
    app.told(json!({ "on": "sale", "amount": 99, "test": true }));
    app.said("Night mode.");
    assert!(app.sent("moment:play").is_empty(), "with no app there, nothing is sent");

    let mut app = app.restart();
    assert_eq!(app.ask("moments_read", json!({ "id": "coins" }))["boxes"], json!({ "coins": 35 }), "the same sale counts once, a test never");
    app.told(json!({ "on": "sale", "id": "s2", "amount": 10 }));
    assert_eq!(app.ask("moments_read", json!({ "id": "coins" }))["boxes"], json!({ "coins": 35 }), "also after a restart");
    let play = app.ask("moment:ready", json!({}))["play"].clone();
    assert_eq!((play.as_array().unwrap().len(), &play[0]["row"]["id"]), (1, &json!("night")), "the night goes on");
    let stands = json!({ "row": night(), "settings": [{ "name": "light", "value": "dusk" }] });
    app.ask("moment:keep", json!({ "run_key": play[0]["run_key"], "kept": stands }));
    assert!(app.refused("moment:keep", json!({ "run_key": "nope" })).contains("Nothing"));
    // Its end can come while no app is there.
    let mut app = app.restart();
    assert_eq!(app.keeper.running.values().next().unwrap().kept, stands, "as it stood");
    app.said("good morning");
    assert_eq!(app.ask("moment:ready", json!({}))["play"], json!([]));
}

#[test]
fn the_app_plays_counts_and_says_when_it_is_over() {
    let mut app = App::ready();
    app.ask("moments_make", json!({ "row": coins() }));
    app.ask("moments_make", json!({ "row": night() }));
    app.said("night mode");
    let run_key = app.sent("moment:play")[0]["run_key"].clone();
    app.said("good morning");
    let hears = app.sent("moment:hear");
    assert_eq!((hears.len(), &hears[0]["run_keys"]), (1, &json!([run_key])), "the app does the listening of what it plays");
    app.ask("moment:ended", json!({ "run_key": run_key, "row": "night", "why": "ended" }));
    app.said("good morning");
    assert!(app.sent("moment:hear").is_empty());

    // Switched off while it plays, it says goodbye.
    app.said("night mode");
    let run_key = app.sent("moment:play")[0]["run_key"].clone();
    app.ask("moments_change", json!({ "id": "night", "on": false }));
    assert_eq!(app.sent("moment:end")[0]["run_key"], run_key);

    let mut count = |more: Value| {
        let mut said = json!({ "row": "coins", "boxes": { "coins": 7 }, "who": null, "keep": true, "test": false });
        said.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        app.ask("moment:count", said)["kept"].clone()
    };
    assert_eq!((count(json!({})), count(json!({ "test": true, "boxes": { "coins": 50 } })), count(json!({ "boxes": { "made-up": 5 } }))), (json!(1), json!(0), json!(0)));
    assert_eq!(app.ask("moments_read", json!({ "id": "coins" }))["boxes"], json!({ "coins": 7 }));
    // What ran before is what the next run starts with.
    app.told(json!({ "on": "sale", "amount": 1 }));
    assert_eq!(app.sent("moment:play")[0]["boxes"], json!({ "coins": 7 }));
}

#[test]
fn what_plays_hears_the_same_event_once() {
    let mut app = App::ready();
    let mut night = night();
    night["while"] = json!([{ "when": [{ "on": "sale" }], "do": [{ "play": "sound:ding" }] }]);
    app.ask("moments_make", json!({ "row": night }));
    app.said("night mode");
    for id in ["s1", "s1", "s2"] {
        app.told(json!({ "on": "sale", "id": id }));
    }
    assert_eq!(app.sent("moment:hear").len(), 2);
    let mut app = app.restart();
    app.ask("moment:ready", json!({}));
    app.told(json!({ "on": "sale", "id": "s2" }));
    assert!(app.sent("moment:hear").is_empty(), "also after a restart");
}

#[test]
fn only_one_of_a_line_plays_and_nobody_blocks_it() {
    let mut app = App::ready();
    for id in ["first", "second", "third"] {
        app.ask("moments_make", json!({ "row": { "id": id, "words": "One at a time.", "when": [{ "on": "sale" }], "do": [{ "text": "hi", "for": 60000 }], "how": { "line": 1, "rest": 0 } } }));
    }
    app.told(json!({ "on": "sale", "amount": 1 }));
    let playing = app.sent("moment:play");
    assert_eq!(playing.len(), 1);
    app.ask("moment:ended", json!({ "run_key": playing[0]["run_key"] }));
    assert_eq!(app.sent("moment:play").len(), 1, "then the next one");
    app.ask("moments_stop", json!({}));
    assert!(app.sent("moment:play").is_empty(), "everything is everything, the ones that wait too");
    // The app is gone while one plays.
    app.told(json!({ "on": "sale", "amount": 1 }));
    app.keeper.app_left(app.now, &mut app.out);
    app.told(json!({ "on": "sale", "amount": 1 }));
    assert!(app.keeper.running.is_empty());
}

#[test]
fn a_wish_finds_what_comes_close_and_nothing_else() {
    let app = App::new();
    let closest = |words: &str| app.keeper.letter("moments_make", &json!({ "words": words }), "", None).unwrap().1;
    for (wish, first) in [
        ("when an AI needs me, somebody knocks and I see who it is", "needs-you"),
        ("a little snail that crawls along the bottom of my screen all day", "snail-mail"),
        ("at eleven at night the moon comes up and my screen gets a bit darker", "night-mode"),
        ("I want a lap of honour for my AI", "victory-lap"),
        ("a campfire while I work", "campfire-crackle"),
        ("happy birthday maya", "birthday-candles"),
    ] {
        assert_eq!(closest(wish).first().map(String::as_str), Some(first), "{wish}");
    }
    assert_eq!(closest("throw a tomato at my friend"), Vec::<String>::new(), "words that many have make nothing close");
}

#[test]
fn every_verb_works_and_says_what_is_wrong() {
    let mut app = App::ready();

    // make
    let made = app.ask("moments_make", json!({ "row": coins() }));
    assert_eq!((&made["id"], &made["on"], &made["yours"]), (&json!("coins"), &json!(true), &json!(true)));
    assert_eq!(app.ask("moments_make", json!({ "row": coins() }))["id"], "coins-2", "nothing is written over");
    assert!(app.refused("moments_make", json!({ "row": { "name": "x" } })).contains("sentence"));
    assert!(app.refused("moments_make", json!({})).contains("say what should happen"));

    // find
    let light = app.ask("moments_find", json!({ "whole": false }));
    let items: Vec<&Value> = light["groups"].as_array().unwrap().iter().flat_map(|group| group["items"].as_array().unwrap()).collect();
    assert_eq!(json!(items.len()), light["found"], "an app gets all of them");
    let coins_item = items.iter().find(|item| item["id"] == "coins").unwrap();
    assert_eq!((&coins_item["when"], coins_item.get("value")), (&json!(["sale"]), None));
    let found = app.ask("moments_find", json!({ "words": "coins" }));
    assert_eq!((&found["groups"][0]["items"][0]["id"], &found["groups"][0]["items"][0]["value"]["id"]), (&json!("coins"), &json!("coins")));
    assert_eq!(app.ask("moments_find", json!({ "words": "zzzz" }))["found"], 0);
    let places = app.ask("moments_find", json!({ "choices": "place" }));
    assert!(places["groups"][0]["items"][0]["box"].is_array() && !places["groups"][0]["items"][0]["name"].as_str().unwrap().contains('-'), "{places}");
    for kind in ["picture", "icon", "sound", "song", "effect", "material", "style", "force", "move", "look", "light", "event", "who", "step", "group"] {
        assert!(app.ask("moments_find", json!({ "choices": kind }))["found"].as_u64().unwrap() > 0, "{kind}");
    }
    assert!(app.refused("moments_find", json!({ "choices": "weather" })).contains("weather"));
    let nobody_sends = app.data.table("events").unwrap().iter().find(|(_, event)| !event["waits"].is_null()).unwrap().0.clone();
    let events = app.ask("moments_find", json!({ "choices": "event" }))["groups"][0]["items"].clone();
    assert!(events.as_array().unwrap().iter().all(|event| event["id"] != json!(nobody_sends)), "what never happens is not offered");
    let waits = app.ask("moments_find", json!({ "waits": true }));
    let ready = app.ask("moments_find", json!({ "waits": false }))["found"].as_u64().unwrap();
    assert_eq!(waits["found"].as_u64().unwrap() + ready, app.ask("moments_find", json!({}))["found"].as_u64().unwrap());

    // A picture of right now is offered where the app gives it. A moment that shows one nobody gives waits for that part.
    let lives = |app: &mut App| -> Vec<String> { app.ask("moments_find", json!({ "choices": "live" }))["groups"][0]["items"].as_array().unwrap().iter().map(|item| item["value"].as_str().unwrap().to_string()).collect() };
    assert_eq!(lives(&mut app), ["live:screen-still", "live:camera", "live:show"]);
    let mut camera = app.data.row("lives", "camera").unwrap().clone();
    camera["waits"] = json!("the part that gives it");
    app.keeper.data.add(&json!({ "lives": { "camera": camera } }));
    assert_eq!(lives(&mut app), ["live:screen-still", "live:show"]);
    let peek = |what: &str| json!({ "row": { "name": "Peek", "words": "It peeks.", "do": [{ "play": what, "for": 2000 }] } });
    let what_waits = |app: &mut App, what: &str| app.ask("moments_make", peek(what))["waits"].clone();
    assert_eq!([what_waits(&mut app, "live:camera"), what_waits(&mut app, "live:screen-still")], [json!(["live:camera"]), json!([])]);

    // read
    let read = app.ask("moments_read", json!({ "id": "coins" }));
    assert!(read["sentence"]["words"].as_str().is_some_and(|words| !words.is_empty()) && read["says_to_a_friend"].is_string());
    assert!(app.refused("moments_read", json!({ "id": "nope" })).contains("nope"));

    // change, and back
    let changed = app.ask("moments_change", json!({ "id": "coins", "add": { "after": "do", "step": { "play": "tap:light" } } }));
    assert_eq!(changed["row"]["do"].as_array().unwrap().len(), 3);
    assert_eq!(app.ask("moments_change", json!({ "id": "coins", "drop": "do.2" }))["row"]["do"].as_array().unwrap().len(), 2);
    assert_eq!(app.ask("moments_change", json!({ "id": "coins", "undo": true }))["row"]["do"].as_array().unwrap().len(), 3);
    assert_eq!(app.ask("moments_change", json!({ "id": "coins", "put": { "at": "do.1.for", "value": 2000 } }))["row"]["do"][1]["for"], 2000);
    assert_eq!(app.ask("moments_change", json!({ "id": "coins", "on": false }))["on"], false);
    assert!(app.refused("moments_change", json!({ "id": "coins", "blanks": { "nope": 1 } })).contains("no blank"));
    assert!(!app.refused("moments_change", json!({ "id": "coins", "put": { "at": "do.77.for", "value": 1 } })).is_empty());

    // change one that isn't kept: it comes back changed, and that is all
    let tried = app.ask("moments_change", json!({ "row": hooray(), "keep": false, "put": { "at": "do.0.for", "value": 5000 } }));
    assert_eq!((&tried["row"]["do"][0]["for"], &tried["row"]["id"]), (&json!(5000), &json!("hooray")));
    let mut asks = hooray();
    asks["blanks"] = json!({ "how": { "label": "How?", "kind": "words", "start": "well" } });
    let tried = app.ask("moments_change", json!({ "row": asks, "keep": false, "blanks": { "how": "at last" } }));
    assert_eq!(tried["row"]["blanks"]["how"]["start"], "at last");
    assert!(app.refused("moments_change", json!({ "row": asks, "keep": false, "blanks": { "nope": 1 } })).contains("no blank"));
    assert!(app.refused("moments_read", json!({ "id": "hooray" })).contains("hooray"));

    // play: also one that is off, because a person pressed it
    let played = app.ask("moments_play", json!({ "id": "coins" }));
    assert_eq!(played["answer"], "play");
    assert_eq!(app.sent("moment:play")[0]["run_key"], played["run_key"]);
    assert!(app.refused("moments_play", json!({ "id": "nope" })).contains("nope"));

    // stop
    assert_eq!(app.ask("moments_stop", json!({ "id": "coins" }))["stopped"], 1);
    assert_eq!(app.sent("moment:stop")[0]["run_key"], played["run_key"]);
    assert!(app.refused("moments_stop", json!({ "id": "coins" })).contains("right now"));

    // forget, and back
    app.ask("moments_forget", json!({ "id": "coins" }));
    assert!(app.refused("moments_read", json!({ "id": "coins" })).contains("coins"));
    assert_eq!(app.ask("moments_forget", json!({ "id": "coins", "undo": true }))["row"]["do"][1]["for"], 2000);
    assert!(app.refused("moments_forget", json!({ "id": "nope", "undo": true })).contains("nothing to undo"));
    assert!(app.refused("moments_dance", json!({})).contains("unknown op"));
}

/// Data with one more ready-made one, in a pack that belongs to the app or not.
fn with_coins(home: bool) -> Data {
    let mut data = rows();
    let mut row = coins();
    row["from"] = json!({ "by": "xDive", "licence": "ours" });
    let hello = json!({ "id": "hello", "name": "Hello", "words": "It says hello.", "do": [{ "text": "Hello" }], "from": { "by": "xDive", "licence": "ours" } });
    data.add(&json!({ "moments": { "coins": row, "hello": hello }, "packs": { "house": { "name": "On the show", "what": "What this app brings", "home": home, "moments": ["coins", "hello"] } } }));
    data
}

#[test]
fn it_says_what_a_moment_waits_for_and_what_forgetting_it_does() {
    let mut app = App::open(with_coins(false), &Value::Null);
    let read = |app: &mut App, id: &str| app.ask("moments_read", json!({ "id": id }));
    let coins = read(&mut app, "coins");
    assert_eq!((&coins["comes"], &coins["on"], &coins["forget"]), (&json!("When somebody buys something"), &json!(false), &Value::Null));
    assert_eq!(read(&mut app, "hello")["comes"], Value::Null, "only a click starts it, so there is nothing to switch on");
    // A click on it is not something it waits for.
    let wave = json!({ "id": "wave", "name": "Wave", "words": "I wave.", "when": [{ "on": "tap" }, { "on": "said", "if": { "words": "hello there" } }], "do": [{ "play": "picture:👋" }] });
    assert_eq!(app.ask("moments_read", json!({ "row": wave }))["comes"], "When I say “hello there”", "also of one that isn't kept");
    let mut often = coins["row"].clone();
    often["when"][0]["nth"] = json!(10);
    let often = app.ask("moments_read", json!({ "row": often }))["comes"].as_str().unwrap().to_string();
    assert_eq!(often, "Every tenth time somebody buys something");

    let list = app.ask("moments_find", json!({ "pack": "house" }));
    let comes: Vec<&Value> = list["groups"][0]["items"].as_array().unwrap().iter().map(|item| &item["comes"]).collect();
    assert_eq!(comes, [&json!("When somebody buys something"), &Value::Null]);

    assert_eq!(app.ask("moments_change", json!({ "id": "coins", "put": { "at": "do.1.for", "value": 3000 } }))["forget"], "as-it-came");
    app.ask("moments_forget", json!({ "id": "coins" }));
    assert_eq!(read(&mut app, "coins")["forget"], Value::Null, "there is nothing of theirs any more");
    assert_eq!(app.ask("moments_make", json!({ "row": wave }))["forget"], "gone");
}

#[test]
fn what_an_ai_wrote_takes_nobodys_place() {
    let mut app = App::open(with_coins(false), &Value::Null);
    let made = app.keeper.wrote("making-1", coins(), "Codex", None);
    assert_eq!((&made["id"], &made["row"]["id"]), (&json!("coins-2"), &json!("coins-2")));
    let mut nameless = coins();
    nameless.as_object_mut().unwrap().remove("id");
    assert_eq!(app.keeper.wrote("making-2", nameless, "Codex", None)["id"], "coins-2", "its name says it when the AI doesn't");
    assert_eq!(app.keeper.wrote("making-3", coins(), "Codex", Some("coins"))["id"], "coins", "a changed one stays the same one");
    assert_eq!(app.ask("moments_make", json!({ "row": made["row"], "making": "making-1" }))["id"], "coins-2");
    assert_eq!(app.ask("moments_read", json!({ "id": "coins" }))["yours"], false, "the ready-made one is as it was");
}

#[test]
fn a_changed_ready_made_one_is_the_persons_own_and_can_be_as_it_came() {
    let mut app = App::open(with_coins(false), &Value::Null);
    assert_eq!(app.ask("moments_read", json!({ "id": "coins" }))["on"], false, "ready-made ones wait for a yes");
    app.ask("moments_change", json!({ "id": "coins", "on": true }));
    let changed = app.ask("moments_change", json!({ "id": "coins", "put": { "at": "do.1.for", "value": 3000 } }));
    assert_eq!((&changed["row"]["from"]["based_on"], &changed["row"]["from"]["by"], &changed["on"], &changed["yours"]), (&json!(["coins"]), &Value::Null, &json!(true), &json!(true)));
    app.ask("moments_forget", json!({ "id": "coins" }));
    let again = app.ask("moments_read", json!({ "id": "coins" }));
    assert_eq!((&again["row"]["do"][1]["for"], &again["on"], &again["yours"]), (&json!(1000), &json!(false), &json!(false)));
}

#[test]
fn what_comes_with_the_app_is_on_keeps_its_place_and_can_be_put_in_a_group() {
    let mut app = App::open(with_coins(true), &Value::Null);
    app.ask("moment:ready", json!({}));
    let groups = |app: &mut App| -> Vec<(String, Vec<String>)> {
        let found = app.ask("moments_find", json!({}));
        let words = |value: &Value| value.as_str().unwrap().to_string();
        found["groups"].as_array().unwrap().iter().map(|group| (words(&group["name"]), group["items"].as_array().unwrap().iter().map(|item| words(&item["id"])).collect())).collect()
    };
    let house = |ids: &[&str]| ("On the show".to_string(), ids.iter().map(|id| id.to_string()).collect::<Vec<_>>());
    assert_eq!(groups(&mut app)[0], house(&["coins", "hello"]), "it stands first");
    app.told(json!({ "on": "sale", "amount": 5 }));
    assert_eq!(app.sent("moment:play").len(), 1, "nobody had to switch it on");

    app.ask("moments_change", json!({ "id": "coins", "put": { "at": "do.1.for", "value": 3000 } }));
    assert_eq!(groups(&mut app)[0], house(&["coins", "hello"]), "a changed one stays where it was");
    app.ask("moments_change", json!({ "id": "coins", "on": false }));
    let mut app = app.restart();
    app.ask("moment:ready", json!({}));
    app.told(json!({ "on": "sale", "amount": 5 }));
    assert!(app.sent("moment:play").is_empty(), "off is off, also after a restart");

    let put_in = |group: Value| json!({ "id": "coins", "put": { "at": "group", "value": group } });
    let moved = app.ask("moments_change", put_in(json!("  Money ")));
    assert_eq!((&moved["group"], moved["row"].get("group")), (&json!("Money"), None), "it stands beside the row");
    assert_eq!(groups(&mut app)[..2], [house(&["hello"]), ("Money".into(), vec!["coins".into()])]);
    let choices = |app: &mut App, words: &str| app.ask("moments_find", json!({ "choices": "group", "words": words }))["groups"][0]["items"].clone();
    assert_eq!((choices(&mut app, "money").as_array().unwrap().len(), &choices(&mut app, "Loud ones")[0]["id"]), (1, &json!("new")), "a new name makes a group");
    // The name of a group that is there already means that one, whatever its capitals.
    app.ask("moments_change", put_in(json!("on the SHOW")));
    assert_eq!(groups(&mut app)[0], house(&["coins", "hello"]));
    app.ask("moments_change", put_in(json!("Money")));
    app.ask("moments_change", put_in(Value::Null));
    assert_eq!(groups(&mut app)[0], house(&["coins", "hello"]), "and back to where it came");
    app.ask("moments_change", json!({ "id": "coins", "undo": true }));
    let read = app.ask("moments_read", json!({ "id": "coins" }));
    let head: Vec<(&Value, &Value)> = read["sentence"]["head"].as_array().unwrap().iter().filter(|part| part["at"].is_string()).map(|part| (&part["at"], &part["value"])).collect();
    assert_eq!(head[1..], [(&json!("name"), &json!("Coins")), (&json!("group"), &json!("Money")), (&json!("colour"), &Value::Null)]);
    // A whole row says where it goes, or stays where it stands. A friend's group is not mine.
    let mut whole = read["row"].clone();
    assert_eq!(app.ask("moments_change", json!({ "id": "coins", "row": whole }))["group"], "Money");
    whole["group"] = json!("Loud ones");
    assert_eq!(app.ask("moments_change", json!({ "id": "coins", "row": whole }))["group"], "Loud ones");
    assert_eq!(app.ask("moments_make", json!({ "row": whole }))["group"], "Loud ones");
    whole["from"] = json!({ "by": "Pax" });
    assert_eq!(app.ask("moments_make", json!({ "row": whole }))["group"], "Yours");

    // As it came is switched on.
    app.ask("moments_forget", json!({ "id": "coins" }));
    let again = app.ask("moments_read", json!({ "id": "coins" }));
    assert_eq!((&again["row"]["do"][1]["for"], &again["on"], &again["yours"]), (&json!(1000), &json!(true), &json!(false)));
    // One that wasn't changed goes out of sight, and comes back.
    app.ask("moments_forget", json!({ "id": "hello" }));
    assert!(groups(&mut app).iter().all(|(_, ids)| !ids.contains(&"hello".to_string())));
    app.ask("moments_forget", json!({ "id": "hello", "undo": true }));
    assert!(groups(&mut app).iter().any(|(_, ids)| ids.contains(&"hello".to_string())));
}

fn an_ai() -> Asker {
    Asker { key: "t3:one".into(), name: "Codex".into() }
}

#[test]
fn a_picture_or_sound_of_their_own_is_a_word_like_any_other() {
    let mut app = App::ready();
    let dog = app.ask("moment:piece", json!({ "kind": "picture", "name": "My dog", "file": "own/ab12.png" }));
    assert_eq!((&dog["value"], &dog["name"]), (&json!("picture:my-dog"), &json!("My dog")));
    assert_eq!(app.ask("moment:piece", json!({ "kind": "picture", "name": "Something else", "file": "own/ab12.png" }))["value"], "picture:my-dog", "the same file");
    assert_eq!(app.ask("moment:piece", json!({ "kind": "picture", "name": "My dog", "file": "own/cd34.png" }))["value"], "picture:my-dog-2");
    let song = app.ask("moment:piece", json!({ "kind": "sound", "name": "My entrance", "file": "own/ef56.mp3", "ms": 9000 }));
    let row = json!({ "id": "walk-on", "words": "I walk on.", "do": [{ "play": song["value"] }, { "play": "picture:my-dog" }], "how": { "rest": 0 } });
    let made = app.ask("moments_make", json!({ "row": row }));
    assert_eq!((&made["problems"], made["lasts"].as_f64()), (&json!([]), Some(9000.0)), "it lasts as long as its sound");
    let mut app = app.restart();
    for (kind, first) in [("picture", "My dog"), ("sound", "My entrance")] {
        assert_eq!(app.ask("moments_find", json!({ "choices": kind }))["groups"][0]["items"][0]["name"], first, "their own come first");
    }
    assert_eq!(app.ask("moments_find", json!({ "choices": "video" }))["found"], 0);
    assert_eq!(app.ask("moments_read", json!({ "id": "walk-on" }))["problems"], json!([]));
    assert_eq!(app.keeper.pieces()["sounds"]["my-entrance"]["takes"][0]["file"], "own/ef56.mp3");
    assert!(app.refused("moment:piece", json!({ "kind": "model", "name": "x", "file": "x" })).contains("picture, sound or video"));
    // Forgotten, it is out of sight, and what uses it still has it.
    let first = |app: &mut App| app.ask("moments_find", json!({ "choices": "picture" }))["groups"][0]["items"][0]["id"].clone();
    app.ask("moments_forget", json!({ "id": "picture:my-dog" }));
    assert_eq!(first(&mut app), "my-dog-2");
    assert_eq!(app.ask("moments_read", json!({ "id": "walk-on" }))["problems"], json!([]));
    app.ask("moments_forget", json!({ "id": "picture:my-dog", "undo": true }));
    assert_eq!(first(&mut app), "my-dog");
    app.ask("moments_forget", json!({ "id": "picture:my-dog" }));
    app.ask("moment:piece", json!({ "kind": "picture", "name": "My dog", "file": "own/ab12.png" }));
    assert_eq!(first(&mut app), "my-dog", "brought once more, it is there again");
    assert!(app.refused("moments_forget", json!({ "id": "picture:gold-coin" })).contains("of their own"));
    assert!(app.try_it("moments_forget", json!({ "id": "picture:my-dog" }), Some(&an_ai())).is_err_and(|why| why.kind() == "forbidden"));
}

#[test]
fn a_heart_is_the_persons_own_and_stands_in_its_order() {
    let mut data = with_coins(true);
    data.add(&json!({ "packs": { "house": { "name": "On the show", "home": true, "moments": ["coins", "hello"], "loved": ["hello", "coins"] } } }));
    let mut app = App::open(data, &Value::Null);
    app.ask("moments_make", json!({ "row": night() }));
    let loved = |app: &mut App| -> Vec<String> {
        let found = app.ask("moments_find", json!({ "loved": true, "whole": false }));
        found["groups"].as_array().unwrap().iter().flat_map(|group| group["items"].as_array().unwrap()).map(|item| item["id"].as_str().unwrap().to_string()).collect()
    };
    assert_eq!(loved(&mut app), ["hello", "coins"], "as it came");
    assert_eq!(app.ask("moments_change", json!({ "id": "night", "loved": true }))["loved"], true);
    app.ask("moments_change", json!({ "id": "hello", "loved": false }));
    assert_eq!(loved(&mut app), ["coins", "night"]);
    app.ask("moments_change", json!({ "id": "hello", "loved": true }));
    let mut app = app.restart();
    assert_eq!(loved(&mut app), ["coins", "night", "hello"]);
    let ai = an_ai();
    assert!(app.try_it("moments_change", json!({ "id": "coins", "loved": false }), Some(&ai)).is_err_and(|why| why.kind() == "forbidden"));
}

#[test]
fn what_plays_inside_another_comes_along_when_it_is_the_persons_own() {
    let mut app = App::ready();
    let party = |inner: &str| json!({ "id": "party", "name": "Party", "words": "A party.", "do": [{ "play": inner }], "blanks": { "next": { "label": "What comes next?", "kind": "moment", "start": "moment:hooray" } } });
    let ships = app.data.table("moments").unwrap().keys().next().unwrap().clone();
    let mut hooray = hooray();
    hooray["blanks"] = json!({ "how": { "label": "How?", "kind": "words", "start": "well" } });
    app.ask("moments_make", json!({ "row": hooray }));
    app.ask("moments_make", json!({ "row": party("{next}") }));
    app.ask("moments_change", json!({ "id": "hooray", "blanks": { "how": "at last" } }));
    let inside = |app: &mut App, ask: Value| { app.ask("moments_play", ask); app.sent("moment:play").remove(0)["inside"].clone() };
    assert_eq!(inside(&mut app, json!({ "id": "party" }))["hooray"]["blanks"]["how"]["start"], json!("at last"), "with what they filled in");
    let as_it_came = json!({ "id": "party", "blanks": { "next": format!("moment:{ships}") } });
    assert!(inside(&mut app, as_it_came).get(&ships).is_none(), "the app has what came with it");
}

#[test]
fn a_kept_one_comes_back_as_it_is_kept_and_kept_again_it_stays_as_it_came() {
    let mut app = App::ready();
    let ships = app.data.table("moments").unwrap().iter().find(|(_, row)| row["blanks"].as_object().is_some_and(|blanks| blanks.values().any(|blank| blank["kind"] == "words"))).map(|(id, _)| id.clone()).unwrap();
    let as_found = |app: &mut App| {
        let found = app.ask("moments_find", json!({}));
        found["groups"].as_array().unwrap().iter().flat_map(|group| group["items"].as_array().unwrap()).find(|item| item["id"] == ships.as_str()).unwrap().clone()
    };
    let row = as_found(&mut app)["value"].clone();
    assert_eq!(app.ask("moments_read", json!({ "id": ships }))["row"], row);
    for same in [row.clone(), app.ask("moments_read", json!({ "row": row }))["row"].clone(), check::check(&app.data, &row).row] {
        let kept = app.ask("moments_change", json!({ "id": ships, "row": same }));
        assert_eq!((&kept["yours"], &kept["row"]), (&json!(false), &row), "nothing was changed");
    }

    let (blank, _) = row["blanks"].as_object().unwrap().iter().find(|(_, blank)| blank["kind"] == "words").unwrap();
    app.ask("moments_change", json!({ "id": ships, "blanks": { (blank.as_str()): "My words" } }));
    let theirs = as_found(&mut app);
    assert_eq!((&theirs["value"]["blanks"][blank]["start"], &theirs["yours"]), (&json!("My words"), &json!(false)), "it shows what the person filled in");
    let name = app.ask("moments_change", json!({ "id": ships, "put": { "at": "name", "value": "My own" } }));
    assert_eq!((&name["row"]["name"], &name["row"]["blanks"][blank]["start"], &name["yours"]), (&json!("My own"), &json!("My words"), &json!(true)));
    let words = app.ask("moments_change", json!({ "id": ships, "put": { "at": format!("blanks.{blank}.start"), "value": "Other words" } }));
    assert_eq!(words["row"]["blanks"][blank]["start"], "Other words", "the last ones count: {words}");
}

#[test]
fn a_test_shows_what_such_an_event_would_bring() {
    let mut app = App::ready();
    let mut press = |ask: Value| {
        app.ask("moments_play", ask);
        app.sent("moment:play")[0]["event"].clone()
    };
    let mut row = coins();
    row["when"][0]["if"] = json!({ "amount": ["{least}", null], "place": ["twitch", "x"] });
    row["blanks"] = json!({ "least": { "label": "From", "kind": "number", "start": 100 } });
    let as_the_app_sends_it = json!({ "on": "tap", "amount": 25, "shown": "$25", "place": "x", "it": [0.4, 0.6] });
    let event = press(json!({ "row": row, "event": as_the_app_sends_it }));
    assert_eq!((&event["amount"], &event["shown"], &event["place"], &event["it"]), (&json!(100), &json!("$100"), &json!("x"), &json!([0.4, 0.6])), "only what doesn't fit is changed");
    assert_eq!((&event["test"], &event["name"]), (&json!(true), &json!("Juno")), "no name in it stays empty");
    let mut small = row.clone();
    small["when"][0]["if"] = json!({ "amount": [null, 5] });
    assert_eq!(press(json!({ "row": small }))["shown"], "$5");

    app.ask("moments_make", json!({ "row": row }));
    let mut press = |ask: Value| {
        app.ask("moments_play", ask);
        app.sent("moment:play")[0]["event"].clone()
    };
    let event = press(json!({ "id": "coins", "event": { "it": [0.4, 0.6] } }));
    assert_eq!((&event["amount"], &event["place"]), (&json!(100), &json!("twitch")));
    assert_eq!(press(json!({ "id": "coins", "test": true, "blanks": { "least": 10 } }))["amount"], 25, "the usual one, when it fits");
    let event = press(json!({ "id": "coins", "event": { "name": "Ada" } }));
    assert_eq!((event.get("test"), event.get("amount")), (None, None), "who says what happened gets nothing made up");
    let wave = json!({ "id": "wave", "name": "Wave", "words": "I wave.", "when": [{ "on": "tap" }, { "on": "said", "if": { "words": ["hello there"] } }], "do": [{ "play": "picture:👋", "for": 1000 }] });
    app.ask("moments_make", json!({ "row": wave }));
    app.ask("moments_play", json!({ "id": "wave" }));
    assert!(app.sent("moment:play")[0]["event"].get("test").is_none(), "what the person sets off is real");
    let found = app.ask("moments_find", json!({}))["groups"][0]["items"].clone();
    let item = |id: &str| found.as_array().unwrap().iter().find(|item| item["id"] == id).unwrap().clone();
    assert_eq!((&item("wave")["by_hand"], &item("wave")["icon"]), (&json!(true), &json!("picture:👋")), "its first picture stands for it");
    assert_eq!(item("coins")["by_hand"], false);
    app.ask("moments_change", json!({ "id": "coins", "blanks": { "least": 200 } }));
    app.ask("moments_play", json!({ "id": "coins", "test": true }));
    assert_eq!(app.sent("moment:play")[0]["event"]["shown"], "$200", "with what the person filled in");
}

#[test]
fn a_press_that_plays_nothing_says_why_in_a_sentence() {
    let mut app = App::ready();
    let row = |id: &str| json!({ "id": id, "name": id, "words": "One at a time.", "do": [{ "text": "hi", "for": 60000 }], "how": { "line": 1, "rest": 0 } });
    for id in ["First", "Second"] {
        app.ask("moments_make", json!({ "row": row(id) }));
    }
    assert_eq!(app.ask("moments_play", json!({ "id": "first" }))["words"], Value::Null);
    assert_eq!(app.ask("moments_play", json!({ "id": "second" }))["words"], "“Second” waits its turn.");
    app.ask("moment:state", json!({ "state": { "busy": ["call"] } }));
    let mut quiet = row("Third");
    quiet["how"] = json!({ "quiet": "skip" });
    app.ask("moments_make", json!({ "row": quiet }));
    let by_ai = app.try_it("moments_play", json!({ "id": "third" }), Some(&an_ai())).unwrap();
    assert_eq!((&by_ai["answer"], &by_ai["words"]), (&json!("no"), &json!("“Third” doesn’t play now: you are busy, so it was skipped.")));
}

#[test]
fn what_an_ai_wrote_for_the_person_is_theirs_and_carries_its_name() {
    let mut app = App::new();
    let made = app.keeper.wrote("making-1", hooray(), "Codex", None);
    assert_eq!((&made["making"], &made["row"]["from"]["by"], &made["yours"]), (&json!("making-1"), &json!("Codex"), &json!(false)), "not kept yet");
    let mut row = hooray();
    row["from"] = json!({ "by": "Somebody" });
    let kept = app.ask("moments_make", json!({ "row": row, "making": "making-1" }));
    assert_eq!((&kept["on"], &kept["yours"], &kept["row"]["from"]["by"]), (&json!(true), &json!(true), &json!("Codex")));
    let changed = app.ask("moments_change", json!({ "id": "hooray", "put": { "at": "do.0.for", "value": 3000 } }));
    assert_eq!((&changed["on"], &changed["row"]["from"]["by"]), (&json!(true), &json!("Codex")));
    // Without it, a row with a name on it is somebody else's.
    let theirs = app.ask("moments_make", json!({ "row": row, "making": "making-2" }));
    assert_eq!((&theirs["on"], &theirs["yours"], &theirs["row"]["from"]["by"]), (&json!(false), &json!(false), &json!("Somebody")));
}

#[test]
fn an_ai_never_says_yes_for_the_person() {
    let mut app = App::ready();
    app.ask("moments_make", json!({ "row": night() }));
    let ai = an_ai();
    let by_ai = |app: &mut App, op: &str, ask: Value| app.try_it(op, ask, Some(&ai)).map_err(|why| why.words().to_string());

    let made = by_ai(&mut app, "moments_make", json!({ "row": hooray() })).unwrap();
    assert_eq!((&made["on"], &made["row"]["from"]["by"], &made["yours"]), (&json!(false), &json!("Codex"), &json!(false)));
    let mut mended = hooray();
    mended["do"][0]["for"] = json!(3000);
    let mended = by_ai(&mut app, "moments_make", json!({ "row": mended })).unwrap();
    assert_eq!((&mended["id"], &mended["row"]["do"][0]["for"], &mended["on"]), (&json!("hooray"), &json!(3000), &json!(false)), "its own once more is the same one, mended");
    let coins = json!({ "words": "coins when I sell something" });
    let (letter, _) = app.keeper.letter("moments_make", &coins, "THE FORMAT", Some(&an_ai())).unwrap();
    assert!(letter.starts_with("These come close") && letter.contains("\ncoin-pile: ") && letter.contains("THE FORMAT"), "it may take one that is there: {}", &letter[..600]);
    assert!(letter.contains("moments_make") && letter.contains("picture:") && letter.contains("coins when I sell something"));
    assert!(app.keeper.letter("moments_make", &coins, "THE FORMAT", None).unwrap().0.starts_with("THE FORMAT"), "an app shows them itself");
    assert!(letter.contains("setting surprises: What happens to moments nobody tapped (play, later, words, skip)") && letter.contains("setting loud: How loud everything is (0 to 1)") && letter.contains("(a word of lights)"));
    let wrong = by_ai(&mut app, "moments_read", json!({ "row": { "words": "x", "do": [{ "set": { "surprises": "off" } }] } })).unwrap();
    assert!(wrong["problems"][0]["words"].as_str().unwrap().ends_with("It can be “play”, “later”, “words”, “skip”."), "{}", wrong["problems"]);
    assert!(by_ai(&mut app, "moments_change", json!({ "id": "hooray", "on": true })).unwrap_err().contains("Only the person"));
    app.told(json!({ "on": "work.done", "name": "Juno" }));
    assert!(app.sent("moment:play").is_empty(), "off until the person says so");

    // What isn't its own stays as it is, and where it is.
    let copy = by_ai(&mut app, "moments_change", json!({ "id": "night", "put": { "at": "do.0.set.light", "value": "golden" } })).unwrap();
    assert_eq!((&copy["id"], &copy["on"], &copy["row"]["from"]["based_on"]), (&json!("night-2"), &json!(false), &json!(["night"])));
    assert_eq!(app.ask("moments_read", json!({ "id": "night" }))["row"]["do"][0]["set"]["light"], "dusk");
    assert_eq!(copy["instead_of"], "night");
    app.ask("moments_change", json!({ "id": "night-2", "on": true }));
    let on = |app: &mut App, id: &str| app.ask("moments_read", json!({ "id": id }))["on"].clone();
    assert_eq!((on(&mut app, "night"), on(&mut app, "night-2")), (json!(false), json!(true)), "the person's yes to the changed one puts it in its place");
    app.ask("moments_change", json!({ "id": "night-2", "on": false }));
    app.ask("moments_change", json!({ "id": "night", "on": true }));
    assert!(by_ai(&mut app, "moments_change", json!({ "id": "night", "group": "Mine now" })).unwrap_err().contains("Say what to change"));
    assert!(by_ai(&mut app, "moments_forget", json!({ "id": "night" })).is_err() && by_ai(&mut app, "moments_forget", json!({ "id": "night-2" })).is_ok());
    for op in ["moment:ready", "moment:told", "moment:ended", "moment:count", "moment:state"] {
        assert!(by_ai(&mut app, op, json!({ "event": { "on": "sale" } })).unwrap_err().contains("Only the app"), "{op}");
    }
    assert!(by_ai(&mut app, "moments_find", json!({})).unwrap()["groups"][0]["items"][0].get("value").is_none(), "a short list for an AI");

    // The person's yes to one moment is a yes to playing it.
    app.ask("moments_change", json!({ "id": "hooray", "on": true }));
    assert!(matches!(by_ai(&mut app, "moments_play", json!({ "id": "hooray" })).unwrap()["answer"].as_str(), Some("play" | "smaller")));
    assert_eq!(app.sent("moment:play").len(), 1);
}

#[test]
fn a_phrase_for_a_moment_is_no_question() {
    let mut app = App::ready();
    let said = |words: &str| json!({ "on": "said", "words": words }).as_object().unwrap().clone();
    assert!(!app.keeper.is_awaited(&said("night mode"), app.now));
    app.ask("moments_make", json!({ "row": night() }));
    let mut any = hooray();
    any["when"] = json!([{ "on": "said" }]);
    app.ask("moments_make", json!({ "row": any }));
    assert!(app.keeper.is_awaited(&said("Night mode."), app.now));
    assert!(!app.keeper.is_awaited(&said("what is the time"), app.now), "one that takes any words must not swallow a question");
}

#[test]
fn a_time_can_be_a_blank_and_comes_where_the_person_is() {
    let mut app = App::ready();
    app.ask("moments_make", json!({ "row": { "id": "alarm", "words": "Good morning.", "when": [{ "on": "time", "if": { "at": "{alarm}" } }], "do": [{ "text": "Up!" }],
        "blanks": { "alarm": { "label": "When?", "kind": "time", "start": "7:30" } } } }));
    let waits = |app: &App| app.keeper.waiting().map(|row| row["when"][0]["if"]["at"].clone()).collect::<Vec<_>>();
    assert_eq!(waits(&app), ["07:30"]);
    app.ask("moments_change", json!({ "id": "alarm", "blanks": { "alarm": "6:15" } }));
    assert_eq!(waits(&app), ["06:15"]);
    let mut minutes = 0;
    while app.sent("moment:play").is_empty() {
        let sleeps = app.keeper.sleeps(app.now);
        assert!((1..=60_000).contains(&sleeps), "{sleeps}");
        app.now.ms += sleeps;
        app.keeper.due(app.now, &mut app.out);
        minutes += 1;
        assert!(minutes < 1_500, "a day went by");
    }
    // 6:15 in the morning, six hours behind UTC.
    assert_eq!(app.now.ms.rem_euclid(86_400_000) / 60_000, 12 * 60 + 15);
}

#[test]
fn problems_of_a_written_row_go_back_twice_and_no_more() {
    let data = rows();
    let good = r#"Here you are: {"name":"Hi","words":"It says hi.","do":[{"text":"Hi"}]} Have fun!"#;
    let wrong = r#"{"name":"Hi","words":"It says hi.","do":[{"play":"sound:no-such-sound-at-all"}]}"#;
    let mut one = Writing::new("make it".into());
    assert_eq!(one.ask(), "make it");
    assert!(one.answered(&data, Some(("I can't do that {yet}.", "Codex"))).is_none());
    assert!(one.ask().contains("no JSON object"));
    assert!(one.answered(&data, Some((wrong, "Codex"))).is_none());
    assert!(one.ask().contains("no-such-sound-at-all"), "{}", one.ask());
    let (row, by) = one.answered(&data, Some((good, "Codex"))).unwrap().unwrap();
    assert_eq!((&row["name"], by.as_str()), (&json!("Hi"), "Codex"));

    let mut one = Writing::new("make it".into());
    let answers: Vec<_> = (0..3).map(|_| one.answered(&data, Some(("{}", "Codex")))).collect();
    assert_eq!(answers, [None, None, Some(Err(NO_AI.to_string()))]);
    assert_eq!(Writing::new("make it".into()).answered(&data, None), Some(Err(NO_AI.to_string())));
}

#[test]
fn what_could_not_be_read_is_never_written_over() {
    for (kept, says) in [(json!({ "shape": 99, "mine": {} }), "newer version"), (json!("nonsense"), "could not be read"), (json!({ "mine": [] }), "could not be read")] {
        let mut app = App::open(rows(), &kept);
        assert!(app.ask("moments_find", json!({}))["problem"].as_str().is_some_and(|words| words.contains(says)), "{kept}");
        app.ask("moments_make", json!({ "row": coins() }));
        assert!(!app.keeper.store.take_changed(), "there is nothing to write");
    }
    let mut app = App::new();
    assert!(!app.keeper.store.take_changed());
    app.ask("moments_make", json!({ "row": coins() }));
    assert!(app.keeper.store.take_changed() && !app.keeper.store.take_changed(), "once for each change");
}

#[test]
fn a_page_or_a_program_uses_it_through_one_door() {
    let mut core = Core::new();
    let mut call = |asked: Value| -> Value { serde_json::from_str(&core.call(&asked.to_string())).unwrap() };
    assert_eq!(call(json!({ "do": "data", "data": serde_json::from_str::<Value>(ROWS).unwrap() }))["ok"], true);
    let at = |ms: i64, mut asked: Value| {
        asked["now"] = json!(START + ms);
        asked["ahead"] = json!(-360);
        asked
    };
    let keeper = call(at(0, json!({ "do": "keeper_open" })))["keeper"].clone();
    assert!(call(at(0, json!({ "do": "keeper_ask", "keeper": 77, "op": "moments_find" })))["words"].as_str().unwrap().contains("no such keeper"));
    call(at(1, json!({ "do": "keeper_ask", "keeper": keeper, "op": "moment:ready", "ask": {} })));
    let made = call(at(2, json!({ "do": "keeper_ask", "keeper": keeper, "op": "moments_make", "ask": { "row": coins() } })));
    assert_eq!((&made["ok"], &made["answer"]["id"], &made["changed"], &made["out"][0]["type"]), (&json!(true), &json!("coins"), &json!(true), &json!("moments:changed")));
    assert!(made["next"].as_i64().is_some_and(|next| next <= 2_000), "the shelf wants to be written: {made}");
    let refused = call(at(3, json!({ "do": "keeper_ask", "keeper": keeper, "op": "moments_read", "ask": { "id": "nope" } })));
    assert_eq!((&refused["ok"], &refused["answer"]["ok"], &refused["answer"]["kind"]), (&json!(true), &json!(false), &json!("nothing")));
    let heard = call(at(4, json!({ "do": "keeper_hear", "keeper": keeper, "event": { "on": "sale", "id": "s1", "amount": 25 } })));
    assert_eq!((&heard["answers"][0]["answer"], &heard["out"][0]["type"], &heard["out"][0]["row"]["id"]), (&json!("play"), &json!("moment:play"), &json!("coins")));

    let ask = call(at(5, json!({ "do": "keeper_write", "keeper": keeper, "op": "moments_make", "making": "m1", "format": "THE FORMAT", "ask": { "words": "say hi" } })));
    assert!(ask["ask"].as_str().unwrap().contains("say hi"));
    let again = call(at(6, json!({ "do": "keeper_wrote", "keeper": keeper, "making": "m1", "answer": "no", "by": "Codex" })));
    assert!(again["ask"].as_str().unwrap().contains("no JSON object") && again["made"].is_null());
    let done = call(at(7, json!({ "do": "keeper_wrote", "keeper": keeper, "making": "m1", "answer": hooray().to_string(), "by": "Codex" })));
    assert_eq!((&done["made"]["making"], &done["made"]["row"]["from"]["by"]), (&json!("m1"), &json!("Codex")));
    assert!(call(at(8, json!({ "do": "keeper_wrote", "keeper": keeper, "making": "m1", "answer": null })))["words"].as_str().unwrap().contains("Nobody"));

    let kept = call(at(9, json!({ "do": "keeper_keep", "keeper": keeper })))["kept"].clone();
    call(json!({ "do": "keeper_close", "keeper": keeper }));
    let again = call(at(10, json!({ "do": "keeper_open", "kept": kept })))["keeper"].clone();
    let heard = call(at(11, json!({ "do": "keeper_hear", "keeper": again, "event": { "on": "sale", "id": "s1", "amount": 25 } })));
    assert_eq!(heard["answers"].as_array().map(Vec::len), Some(0), "the same sale, after a restart: {heard}");
}

#[test]
fn a_moment_knows_who_set_it_off() {
    let mut app = App::ready();
    let plane = json!({ "id": "plane", "name": "Plane", "words": "{name} folded a plane.", "when": [{ "on": "said", "if": { "words": "fly" } }, { "on": "sale" }], "do": [{ "text": "{name}", "for": 100 }], "how": { "rest": 0 } });
    app.ask("moments_make", json!({ "row": plane }));
    let who = |app: &mut App| app.sent("moment:play").iter().map(|play| play["event"]["name"].clone()).collect::<Vec<_>>();
    app.ask("moments_play", json!({ "id": "plane" }));
    app.said("fly");
    app.ask("moments_play", json!({ "row": { "words": "Not kept.", "do": [{ "text": "hi", "for": 100 }] } }));
    app.ask("moments_play", json!({ "id": "plane", "event": { "name": "Ada" } }));
    app.try_it("moments_play", json!({ "id": "plane" }), Some(&an_ai())).unwrap();
    assert_eq!(who(&mut app), ["me", "me", "me", "Ada", "Codex"], "their own hand and voice, what they say it was, and an AI");
    app.told(json!({ "on": "sale", "name": "me", "amount": 5 }));
    app.told(json!({ "on": "sale", "amount": 5 }));
    assert_eq!(who(&mut app), [json!("Me"), Value::Null], "a stranger can't be the person here, and nobody is made up");
}

#[test]
fn what_people_read_in_the_list_has_no_hole() {
    let mut app = App::new();
    app.ask("moments_make", json!({ "row": coins() }));
    app.told(json!({ "on": "sale", "amount": 12 }));
    let words = |app: &mut App, id: &str| app.ask("moments_read", json!({ "id": id }))["words"].clone();
    assert_eq!(words(&mut app, "coins"), "12 coins.", "as many as there are");
    let found = app.ask("moments_find", json!({}));
    let items: Vec<&Value> = found["groups"].as_array().unwrap().iter().flat_map(|group| group["items"].as_array().unwrap()).collect();
    assert!(items.len() > 190, "{}", items.len());
    for item in items {
        let words = item["words"].as_str().unwrap_or_default();
        let starts_well = words.starts_with(|first: char| !first.is_lowercase());
        assert!(starts_well && !words.contains(['{', '}']) && !words.contains("  ") && !words.contains(" .") && !words.contains("picture:"), "{}: {words}", item["id"]);
    }
}

#[test]
fn a_moment_is_sent_and_one_that_needs_more_of_mine_says_so() {
    let mut app = App::ready();
    let refused = app.refused("moments_send", json!({ "id": "coins" }));
    assert!(refused.contains("Nobody") || refused.contains("There is no"), "{refused}");
    app.ask("moment:people", json!({ "people": [{ "id": "r/juno", "name": "Juno", "key": null, "may": true }], "may_send": true }));
    assert_eq!(app.ask("moments_people", json!({}))["people"][0]["name"], "Juno");
    app.ask("moments_make", json!({ "row": { "id": "small", "name": "Small", "words": "One line.", "do": [{ "text": "Hello", "for": 1000 }] } }));
    app.ask("moments_make", json!({ "row": { "id": "big", "name": "Big", "words": "Two in one.", "do": [{ "play": "moment:small" }] } }));
    assert!(app.refused("moments_send", json!({ "id": "big" })).contains("another moment of yours"));
    app.out.clear();
    app.ask("moments_send", json!({ "id": "small", "to": "juno" }));
    let letter = app.out.iter().find(|one| one["type"] == "moment:tell").expect("it goes out");
    assert_eq!((&letter["to"], &letter["message"]["say"]), (&json!("r/juno"), &json!("ask")));
    // The clock on the wall is six hours behind, so "today" ends at six in the morning, UTC.
    assert_eq!((Now { ms: START, ahead: -360 }.midnight() - 6 * 3_600_000) % 86_400_000, 0);
}

#[test]
fn an_ai_never_sends_a_video_of_theirs() {
    let mut app = App::ready();
    app.ask("moment:people", json!({ "people": [{ "id": "r/juno", "name": "Juno", "key": null, "may": true }], "may_send": true }));
    let clip = app.ask("moment:piece", json!({ "kind": "video", "name": "The save", "file": "own/ab12.mp4", "ms": 30000 }))["value"].clone();
    let shows = |id: &str, play: Value| json!({ "id": id, "name": id, "words": "It plays.", "do": [{ "play": play, "for": 1000 }] });
    app.ask("moments_make", json!({ "row": shows("clip", clip.clone()) }));
    app.ask("moments_make", json!({ "row": shows("around", json!("moment:clip")) }));
    let mut blank = shows("blank", json!("{what}"));
    blank["blanks"] = json!({ "what": { "label": "Which?", "kind": "video", "start": "video:the-save" } });
    app.ask("moments_make", json!({ "row": blank }));
    app.ask("moments_make", json!({ "row": shows("coin", json!("picture:gold-coin")) }));
    app.out.clear();
    for ask in [json!({ "id": "clip" }), json!({ "id": "clip", "to": ["Juno"] }), json!({ "id": "around" }), json!({ "id": "blank" }), json!({ "id": "coin", "blanks": { "what": clip } })] {
        let why = app.try_it("moments_send", ask.clone(), Some(&an_ai())).expect_err(&ask.to_string());
        assert_eq!((why.kind(), why.words().contains("only the person sends it")), ("forbidden", true), "{ask}: {}", why.words());
        assert!(app.keeper.goes_along(&ask, Some(&an_ai())).is_err_and(|why| why.kind() == "forbidden"), "{ask}: no file is read either");
    }
    assert!(app.sent("moment:tell").is_empty(), "nothing went out");
    assert!(app.try_it("moments_send", json!({ "id": "coin" }), Some(&an_ai())).is_ok(), "what holds nothing of theirs goes, as before");
}

#[test]
fn clip_that_is_said_and_a_clip_is_wanted_at_once() {
    let mut app = App::ready();
    app.said("Clip that.");
    assert!(app.sent("moment:play").is_empty(), "it is off until the person switches it on");
    app.ask("moments_change", json!({ "id": "clip-the-last", "on": true }));
    app.said("Clip that!");
    let played = app.sent("moment:play");
    assert_eq!((played.len(), &played[0]["row"]["id"], &played[0]["row"]["how"]["quiet"]), (1, &json!("clip-the-last"), &json!("play")), "now, also in the middle of a show");
    assert!(played[0]["row"]["do"].as_array().unwrap().iter().any(|step| step["tell"] == "clip.wanted"));
}

#[test]
fn what_is_offered_to_send_back_can_go() {
    let app = App::ready();
    let rows = app.keeper.to_send_back();
    let ids: Vec<&str> = rows.as_array().unwrap().iter().filter_map(|row| row["id"].as_str()).collect();
    assert_eq!(ids.len(), 8);
    assert!(!ids.contains(&"coin-pile"), "it stays on the screen, so it can’t go: {ids:?}");
}

/// A row that shows a word when this happens.
fn when(id: &str, trigger: Value) -> Value {
    json!({ "id": id, "name": id, "words": "It says so.", "when": [trigger], "do": [{ "text": "yes", "for": 100 }], "how": { "rest": 0, "most": { "times": 60, "per": "hour" } } })
}

impl App {
    /// The ids of what played since the last look.
    fn played(&mut self) -> Vec<String> {
        self.sent("moment:play").iter().map(|play| play["row"]["id"].as_str().unwrap().to_string()).collect()
    }

    /// Lets the clock go on to this time of the day, where the person is.
    fn at(&mut self, hour: i64, minute: i64) {
        let day = 24 * 3_600_000;
        let now = (self.now.ms + self.now.ahead * 60_000).rem_euclid(day);
        self.now.ms += ((hour * 60 + minute) * 60_000 - now).rem_euclid(day);
    }
}

#[test]
fn an_if_may_ask_for_the_hour_and_the_day() {
    let mut app = App::ready();
    app.ask("moments_make", json!({ "row": when("night-shift", json!({ "on": "work.done", "if": { "hour": [22, 6] } })) }));
    app.ask("moments_make", json!({ "row": when("office", json!({ "on": "work.done", "if": { "hour": [9, 17] } })) }));
    for (hour, plays) in [(21, vec![]), (22, vec!["night-shift"]), (3, vec!["night-shift"]), (6, vec!["night-shift"]), (8, vec![]), (17, vec!["office"])] {
        app.at(hour, 30);
        app.told(json!({ "on": "work.done", "name": "Juno" }));
        assert_eq!(app.played(), plays, "at half past {hour}");
    }
    let today = clock::facts(app.now)["day"].clone();
    app.ask("moments_make", json!({ "row": when("today", json!({ "on": "sale", "if": { "day": today } })) }));
    app.told(json!({ "on": "sale" }));
    assert_eq!(app.played(), ["today"]);
    app.now.ms += 24 * 3_600_000;
    app.told(json!({ "on": "sale" }));
    assert!(app.played().is_empty(), "tomorrow is another day");
    // What the event is about stays what it was told with.
    app.at(23, 0);
    app.told(json!({ "on": "work.done", "name": "Juno" }));
    assert_eq!(app.sent("moment:play")[0]["event"], json!({ "on": "work.done", "name": "Juno" }));
}

#[test]
fn what_plays_for_hours_knows_what_time_it_is_now() {
    let mut app = App::ready();
    let mut row = night();
    row["while"] = json!([{ "when": [{ "on": "work.done", "if": { "hour": [22, 6] } }], "do": [{ "text": "Go to bed", "for": 100 }] }]);
    app.ask("moments_make", json!({ "row": row }));
    app.at(20, 0);
    app.said("night mode");
    app.at(23, 15);
    app.told(json!({ "on": "work.done", "name": "Juno" }));
    let hear = app.sent("moment:hear").remove(0);
    assert_eq!((&hear["event"]["hour"], &hear["event"]["name"]), (&json!(23), &json!("Juno")));
}

#[test]
fn nobody_there_plays_once_for_each_time_away() {
    let mut app = App::ready();
    app.ask("moments_make", json!({ "row": when("sheep", json!({ "on": "idle" })) }));
    app.ask("moments_make", json!({ "row": when("late", json!({ "on": "idle", "if": { "minutes": [5, null], "hour": [22, 6] } })) }));
    assert_eq!(app.ask("moments_read", json!({ "id": "sheep" }))["row"]["when"][0]["if"], json!({ "minutes": [5, null] }), "five minutes, when nothing is said");
    app.at(12, 0);
    let mut away = |minutes: std::ops::RangeInclusive<u64>| -> Vec<(u64, String)> {
        minutes.flat_map(|minute| {
            app.now.ms += 60_000;
            app.told(json!({ "on": "idle", "minutes": minute }));
            app.played().into_iter().map(move |id| (minute, id)).collect::<Vec<_>>()
        }).collect()
    };
    assert_eq!(away(1..=30), [(5, "sheep".to_string())]);
    assert_eq!(away(1..=4), []);
    assert_eq!(away(1..=700), [(5, "sheep".to_string()), (566, "late".to_string())], "at ten in the evening, long after they left");
}

#[test]
fn a_sale_is_told_and_what_is_seen_here_is_not() {
    let mut data = rows();
    let mut sale = data.row("events", "sale").unwrap().clone();
    sale["told"] = json!(true);
    data.add(&json!({ "events": { "sale": sale } }));
    let mut app = App::open(data, &Value::Null);
    app.ask("moment:ready", json!({}));
    assert_eq!(app.ask("moments_make", json!({ "row": coins() }))["told"], json!(["sale"]));
    let ai = an_ai();
    let mut tell = |event: Value| app.try_it("moments_tell", json!({ "event": event }), Some(&ai)).map_err(|why| why.words().to_string());
    let said = tell(json!({ "on": "sale", "name": "Juno", "amount": 25, "id": "order-17", "row": "night", "test": true })).unwrap();
    assert_eq!((&said["plays"][0]["id"], &said["plays"][0]["answer"], &said["words"]), (&json!("coins"), &json!("play"), &json!("“Coins” plays.")));
    assert!(tell(json!({ "on": "sale", "amount": 25, "id": "order-17" })).unwrap()["words"].as_str().unwrap().contains("told already"));
    for seen in ["work.done", "Joined", "tap", "said"] {
        assert!(tell(json!({ "on": seen, "name": "Juno" })).unwrap_err().contains("by itself"), "{seen}");
    }
    assert!(tell(json!({ "amount": 3 })).unwrap_err().contains("Say what happened"));
    assert_eq!(tell(json!({ "on": "the oven is hot" })).unwrap()["words"], "No moment that is on waits for “the oven is hot”.");
    // Its own word, once the person said yes to the moment that waits for it.
    app.try_it("moments_make", json!({ "row": when("Pizza", json!({ "on": "the oven is hot" })) }), Some(&ai)).unwrap();
    let mut tell = |event: Value| app.try_it("moments_tell", json!({ "event": event }), Some(&ai)).unwrap()["words"].as_str().unwrap().to_string();
    assert!(tell(json!({ "on": "the oven is hot" })).ends_with("Off, until the person switches it on: Pizza."));
    app.ask("moments_change", json!({ "id": "pizza", "on": true }));
    let mut tell = |event: Value| app.try_it("moments_tell", json!({ "event": event }), Some(&ai)).unwrap()["words"].as_str().unwrap().to_string();
    assert_eq!(tell(json!({ "on": "The oven is hot" })), "“Pizza” plays.");
    let played = app.sent("moment:play");
    assert_eq!((played[0]["event"]["amount"].clone(), played[0]["test"].clone(), played.len()), (json!(25), json!(false), 2), "a real one, and never a test");
    assert!(app.keeper.known_words().contains("event sale: Someone buys something, when somebody tells it with moments_tell ("));
    assert!(app.keeper.known_words().contains("event count, only in while and ends: "));
}

#[test]
fn typed_words_that_a_moment_waits_for_ask_nobody() {
    let mut app = App::ready();
    app.ask("moments_make", json!({ "row": when("party", json!({ "on": "typed", "if": { "words": "party time" } })) }));
    app.ask("moments_make", json!({ "row": night() }));
    let mut typed = |words: &str| (app.ask("moment:typed", json!({ "words": words }))["taken"].clone(), app.played());
    assert_eq!(typed(" Party time! "), (json!(true), vec!["party".to_string()]));
    assert_eq!(typed("night mode"), (json!(true), vec!["night".to_string()]), "what it wants said may be typed");
    assert_eq!(typed("is it party time yet?"), (json!(false), vec![]), "a question goes to the AIs");
}

#[test]
fn a_friend_comes_into_the_room_and_leaves_it() {
    let mut app = App::ready();
    app.ask("moments_make", json!({ "row": when("hello", json!({ "on": "room.joined" })) }));
    app.ask("moments_make", json!({ "row": when("bye", json!({ "on": "room.left" })) }));
    let person = |id: &str, name: &str| json!({ "id": id, "name": name, "key": name, "may": true });
    let mut room = |people: Value| {
        app.ask("moment:people", json!({ "people": people, "may_send": true }));
        app.sent("moment:play").iter().map(|play| format!("{} {}", play["row"]["id"].as_str().unwrap(), play["event"]["name"].as_str().unwrap())).collect::<Vec<_>>()
    };
    let none: Vec<String> = Vec::new();
    assert_eq!(room(json!([person("a", "Juno")])), none, "who was there already didn't come");
    assert_eq!(room(json!([person("a", "Juno"), person("b", "Sam")])), ["hello Sam"]);
    assert_eq!(room(json!([person("c", "Juno"), person("b", "Sam")])), none, "the same friend with a new connection");
    assert_eq!(room(json!([person("b", "Sam")])), ["bye Juno"]);
    assert_eq!(room(json!([])), ["bye Sam"], "alone in the room");
    assert_eq!(room(json!([person("d", "Ada")])), ["hello Ada"]);
    assert_eq!(room(Value::Null), none, "the person left, not the friend");
    assert_eq!(room(json!([person("a", "Juno")])), none);
}

#[test]
fn the_player_hears_a_shake_by_itself() {
    let mut app = App::ready();
    let mut row = night();
    row["ends"] = json!([{ "on": "shake" }]);
    app.ask("moments_make", json!({ "row": row }));
    app.said("night mode");
    app.out.clear();
    assert!(!app.keeper.awaited().contains("shake"), "nobody else has to look for it");
    app.told(json!({ "on": "shake" }));
    assert!(app.sent("moment:hear").is_empty(), "it would come twice");
    app.ask("moments_make", json!({ "row": when("wake-up", json!({ "on": "shake" })) }));
    assert!(app.keeper.awaited().contains("shake"));
    app.told(json!({ "on": "shake" }));
    assert_eq!(app.played(), ["wake-up"]);
}

/// The sentence as somebody reads it.
fn said_in(read: &Value) -> String {
    let parts = read["sentence"]["parts"].as_array().unwrap_or_else(|| panic!("{read}"));
    parts.iter().filter_map(|part| part["words"].as_str()).collect()
}

#[test]
fn a_time_is_understood_however_somebody_writes_it() {
    let mut app = App::ready();
    app.ask("moments_make", json!({ "row": when("tea", json!({ "on": "time", "if": { "at": "4 pm", "day": "weekdays" } })) }));
    let row = app.ask("moments_change", json!({ "id": "tea", "put": { "at": "when.0.if.at", "value": "5:30 pm" } }))["row"].clone();
    assert_eq!(row["when"][0]["if"], json!({ "at": "17:30", "day": ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday"] }));
    // What is typed into a blank is kept as it was typed, and means the same.
    let mut late = when("late", json!({ "on": "time", "if": { "at": "{alarm}" } }));
    late["blanks"] = json!({ "alarm": { "label": "When?", "kind": "time" } });
    app.ask("moments_make", json!({ "row": late }));
    app.ask("moments_change", json!({ "id": "late", "blanks": { "alarm": "11 pm" } }));
    let said = said_in(&app.ask("moments_read", json!({ "id": "late" })));
    assert!(said.contains("11 pm"), "{said}");
    // A whole week, looked at every ten minutes. What is a quarter of an hour late doesn't come any more.
    let mut played = Vec::new();
    for _ in 0..7 * 24 * 6 {
        app.now.ms += 600_000;
        app.keeper.due(app.now, &mut app.out);
        let day = clock::facts(app.now)["day"].as_str().unwrap().to_string();
        played.extend(app.played().into_iter().map(|id| format!("{day} {id}")));
    }
    let (teas, lates): (Vec<_>, Vec<_>) = played.into_iter().partition(|one| one.ends_with("tea"));
    assert!(teas.len() == 5 && lates.len() == 7 && !teas.iter().any(|one| one.starts_with('S')), "{teas:?} {lates:?}");
}

#[test]
fn a_birthday_comes_by_itself() {
    let mut app = App::ready();
    let a_year = |app: &mut App| {
        let mut played = Vec::new();
        // Four looks a day: one that is over the day after is over.
        for _ in 0..366 * 4 {
            app.now.ms += 21_600_000;
            app.keeper.due(app.now, &mut app.out);
            played.extend(app.sent("moment:play").into_iter().filter(|play| play["row"]["id"] == "birthday-candles"));
        }
        played
    };
    assert!(a_year(&mut app).is_empty(), "nobody said whose and when");
    app.ask("moments_change", json!({ "id": "birthday-candles", "blanks": { "whose": "Maya", "birthday": "April 17" } }));
    let read = app.ask("moments_read", json!({ "id": "birthday-candles" }));
    assert!(read["on"] == true && said_in(&read).contains("Maya’s birthday on April 17"), "who says when wants it to come: {}", said_in(&read));
    let line = |app: &mut App| app.ask("moments_find", json!({ "words": "birthday candles" }))["groups"][0]["items"][0]["words"].clone();
    assert_eq!(line(&mut app), "A birthday cake for Maya. Blow out your candle.");
    let played = a_year(&mut app);
    assert_eq!((played.len(), &played[0]["event"]["name"], &played[0]["event"]["date"]), (1, &json!("Maya"), &json!("04-17")));
    // One's own is no stranger's. An AI can't say it is somebody's.
    let mut app = App::ready();
    app.ask("moments_change", json!({ "id": "birthday-candles", "blanks": { "whose": "me", "birthday": "1/9" } }));
    assert_eq!(a_year(&mut app)[0]["event"]["name"], "me");
    assert_eq!(line(&mut app), "A birthday cake for you. Blow out your candle.");
    let mine = said_in(&app.ask("moments_read", json!({ "id": "birthday-candles" })));
    assert!(mine.contains("when it is my birthday on January 9"), "{mine}");
    let ai = Asker { key: "mcp_7".into(), name: "Juno".into() };
    assert!(app.try_it("moments_tell", json!({ "event": { "on": "birthday", "name": "Sam" } }), Some(&ai)).is_err());
    let theirs = app.try_it("moments_change", json!({ "id": "birthday-candles", "blanks": { "birthday": "May 2" } }), Some(&ai)).unwrap();
    assert_eq!((&theirs["on"], &app.ask("moments_read", json!({ "id": "birthday-candles" }))["on"]), (&json!(false), &json!(true)), "an AI fills in a copy, and that is off");
    let copy = app.ask("moments_read", json!({ "id": theirs["id"] }));
    assert!(theirs["id"] == "birthday-candles-2" && copy["row"]["from"]["based_on"] == json!(["birthday-candles"]) && said_in(&copy).contains("my birthday on May 2"), "{copy}");
    // What doesn't say when leaves the switch as it is.
    app.ask("moments_change", json!({ "id": "birthday-candles", "on": false }));
    app.ask("moments_change", json!({ "id": "birthday-candles", "blanks": { "birthday": null } }));
    assert_eq!(app.ask("moments_read", json!({ "id": "birthday-candles" }))["on"], false);
    // A press shows it with somebody's name, also while nobody filled it in.
    let mut fresh = App::ready();
    fresh.ask("moments_play", json!({ "id": "birthday-candles" }));
    assert_eq!(fresh.sent("moment:play")[0]["event"]["name"], "Juno");
}

#[test]
fn what_ends_a_moment_can_be_picked() {
    let mut app = App::ready();
    let mut ids = |ask: Value| app.ask("moments_find", ask)["groups"][0]["items"].as_array().unwrap().iter().map(|item| item["id"].as_str().unwrap().to_string()).collect::<Vec<_>>();
    let (starts, ends) = (ids(json!({ "choices": "event", "at": "when.0" })), ids(json!({ "choices": "event", "at": "ends.0" })));
    assert!(!starts.contains(&"unused".to_string()) && ends.contains(&"unused".to_string()) && ends.contains(&"sale".to_string()));
    assert!(ends.iter().position(|id| id == "lands") < ends.iter().position(|id| id == "sale"), "its own things come first");
    assert_eq!(ids(json!({ "choices": "event", "at": "while.0.when.0", "words": "nobody plays" }))[0], "unused");
    // A person can be anybody.
    assert_eq!(ids(json!({ "choices": "person" })), ["me"]);
    app.ask("moment:people", json!({ "people": [{ "id": "r/juno", "name": "Juno", "key": null, "may": true }], "may_send": true }));
    let people = |app: &mut App, words: &str| app.ask("moments_find", json!({ "choices": "person", "words": words }))["groups"][0]["items"].clone();
    assert_eq!(people(&mut app, "")[1]["value"], "Juno");
    assert_eq!((people(&mut app, "Maya")[0]["value"].clone(), people(&mut app, "juno").as_array().unwrap().len()), (json!("Maya"), 1));
}

#[test]
fn a_start_that_can_never_come_is_said() {
    let app = App::new();
    let says = |trigger: Value, how: Value| {
        let mut row = when("x", trigger);
        row["count"] = json!({ "ais": { "start": 0 } });
        row["how"] = how;
        check::check(&app.data, &row).problems.into_iter().map(|problem| problem.words).collect::<Vec<_>>().join(" ")
    };
    for (trigger, how, wrong) in [
        (json!({ "on": "count", "if": { "ais": 3 } }), json!({}), "never starts one. Put it in “while” or “ends”. For every third time"),
        (json!({ "on": "unused" }), json!({}), "never starts one"),
        (json!({ "on": "joined", "if": { "ais": 3 } }), json!({}), "“ais” is only known while the moment plays"),
        (json!({ "on": "joined", "if": { "streak": 3 } }), json!({}), "“streak” is only known while the moment plays"),
        (json!({ "on": "joined", "if": { "many": [3, null] } }), json!({}), "write “gather”"),
        (json!({ "on": "joined", "if": { "colour": 3 } }), json!({}), "Nobody says “colour” here"),
        (json!({ "on": "joined", "if": { "here": [9, 3] } }), json!({}), "is empty"),
        (json!({ "on": "birthday", "if": { "name": "Juno" } }), json!({}), "never comes by itself without its date"),
        (json!({ "on": "birthday", "if": { "date": "someday" } }), json!({}), "“someday” is no date, so this never fits. Write it like “04-17”."),
        (json!({ "on": "time", "if": { "at": "quarter past" } }), json!({}), "“quarter past” is no time"),
        (json!({ "on": "joined", "if": { "day": ["Mon", "Blursday"] } }), json!({}), "“Blursday” is no day"),
        (json!({ "on": "birthday", "if": { "date": "April 17", "at": "8 am" } }), json!({}), ""),
        (json!({ "on": "joined", "if": { "many": [3, null] } }), json!({ "gather": 2000 }), ""),
        (json!({ "on": "joined", "if": { "hour": [22, 6], "day": "Friday", "kind": "ai" } }), json!({}), ""),
        (json!({ "on": "touch", "if": { "hour": 3 } }), json!({}), ""),
        (json!({ "on": "the oven is hot", "if": { "grade": 200 } }), json!({}), ""),
    ] {
        let said = says(trigger.clone(), how);
        assert!(if wrong.is_empty() { said.is_empty() } else { said.contains(wrong) }, "{trigger}: {said}");
    }
}
