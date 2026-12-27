//! The sixteen rows the format was tried with, each played to its end with made-up events. And the rules of the format,
//! one by one.
#![cfg(feature = "stage")]

use std::path::PathBuf;

use play_moments::call::Core;
use serde_json::{json, Value};

fn tool() -> PathBuf {
    std::env::var("MOMENTS_TOOL").map_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."), PathBuf::from)
}

fn read(path: &str) -> Value {
    let path = tool().join(path);
    serde_json::from_str(&std::fs::read_to_string(&path).unwrap_or_else(|why| panic!("{path:?}: {why}"))).unwrap()
}

/// A stage and everything it ever said.
struct Play {
    core: Core,
    stage: u64,
    said: Vec<Value>,
    now: f64,
}

impl Play {
    fn new() -> Play {
        Play::with(json!({}))
    }

    fn with(open: Value) -> Play {
        let mut data = json!({});
        for name in ["actions", "effects", "events", "facts", "forces", "lights", "limits", "looks", "materials", "motions", "places", "settings", "styles", "pieces/pictures", "pieces/sounds", "pieces/songs", "pieces/lives"] {
            data[name.rsplit('/').next().unwrap()] = read(&format!("read-data/{name}.json"))["rows"].clone();
        }
        // Lengths of their own, whatever the sounds' owner measures.
        for name in ["cash-register", "crowd-cheer", "bell", "pop", "bonk"] {
            data["sounds"][name]["takes"] = json!([{"file": "x", "starts_ms": 0, "ms": 800}]);
        }
        data["looks"]["reels"]["ms"] = json!(3000);
        data["moments"] = json!({
            "inner": {"id": "inner", "words": "Inside.", "do": [{"text": "in {name}", "for": 500}]},
            "round": {"id": "round", "words": "Round and round.", "do": [{"tell": "x"}], "while": [{"when": [{"on": "nothing"}], "do": [{"tell": "y"}]}]},
        });
        let mut core = Core::new();
        core.ask(&json!({"do": "data", "data": data})).unwrap();
        let mut ask = json!({"do": "open", "wide": 1440, "tall": 900, "seed": 7, "me": "Me"});
        ask.as_object_mut().unwrap().extend(open.as_object().unwrap().clone());
        let answer = core.ask(&ask).unwrap();
        let said = answer["out"].as_array().cloned().unwrap_or_default();
        Play { core, stage: answer["stage"].as_u64().unwrap(), said, now: 0.0 }
    }

    fn ask(&mut self, what: &str, more: Value) -> Value {
        let mut ask = json!({"do": what, "stage": self.stage});
        ask.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        let answer = self.core.ask(&ask).unwrap_or_else(|why| panic!("{what}: {why}"));
        self.said.extend(answer["out"].as_array().cloned().unwrap_or_default());
        answer
    }

    fn row(id: &str) -> Value {
        let mut row = read("test/rows/sixteen.json")["rows"][id].clone();
        row["id"] = json!(id);
        row
    }

    fn start(&mut self, row: Value, more: Value) -> u64 {
        let mut ask = json!({"row": row});
        ask.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        self.ask("start", ask)["run"].as_u64().unwrap()
    }

    fn hear(&mut self, event: Value) {
        self.ask("hear", json!({"event": event}));
    }

    /// Lets time go by in frames of a sixtieth of a second.
    fn wait(&mut self, ms: f64) {
        let till = self.now + ms;
        while self.now < till - 0.001 {
            let step = (till - self.now).min(16.0);
            self.ask("step", json!({"ms": step}));
            self.now += step;
        }
    }

    /// Whole minutes, a second at a time.
    fn minutes(&mut self, many: u64) {
        for _ in 0..many * 60 {
            self.ask("step", json!({"ms": 1000}));
            self.now += 1000.0;
        }
    }

    /// What was said since the last look, only one kind.
    fn all(&self, c: &str) -> Vec<&Value> {
        self.said.iter().filter(|said| said["c"] == c).collect()
    }

    fn last(&self, c: &str) -> &Value {
        self.all(c).last().copied().unwrap_or_else(|| panic!("nobody said {c}: {:#?}", self.said))
    }

    fn pieces(&self, thing: &str) -> Vec<u64> {
        self.all("show").iter().filter(|show| show["thing"] == thing).map(|show| show["piece"].as_u64().unwrap()).collect()
    }

    fn here(&self) -> Vec<u64> {
        let gone: Vec<u64> = self.all("leave").iter().map(|said| said["piece"].as_u64().unwrap()).collect();
        let cleared: Vec<&Value> = self.all("clear").iter().map(|said| &said["run"]).collect();
        self.all("show").iter().filter(|show| !cleared.contains(&&show["run"])).map(|show| show["piece"].as_u64().unwrap()).filter(|piece| !gone.contains(piece)).collect()
    }

    fn words(&self) -> Vec<&str> {
        self.said.iter().filter(|said| matches!(said["c"].as_str(), Some("show" | "change"))).filter_map(|said| said["words"].as_str()).collect()
    }

    fn sounds(&self) -> Vec<&str> {
        self.all("sound").iter().map(|said| said["name"].as_str().unwrap()).collect()
    }

    fn over(&self, run: u64) -> Option<&str> {
        self.all("ended").iter().find(|said| said["run"] == run).and_then(|said| said["why"].as_str())
    }
}

#[test]
fn one_sticker_on_a_friends_cursor() {
    let mut play = Play::new();
    play.ask("pointer", json!({"at": [400, 300]}));
    let run = play.start(Play::row("stick-it"), json!({"event": {"name": "Sam"}}));
    assert_eq!(play.last("words")["words"], "Sam stuck this on your cursor.");
    let show = play.last("show").clone();
    assert_eq!((&show["name"], &show["move"], &show["moves"]), (&json!("soap-bubble"), &json!("slap"), &json!(true)));
    // It goes along with the pointer.
    play.ask("pointer", json!({"at": [700, 300]}));
    play.ask("step", json!({"ms": 16}));
    let frame = play.core.frame(play.stage as u32).to_vec();
    assert_eq!(frame.len(), 8);
    assert!((f64::from(frame[1]) - show["at"][0].as_f64().unwrap() - 300.0).abs() < 0.1, "{frame:?}");
    play.ask("step", json!({"ms": 16}));
    assert!(play.core.frame(play.stage as u32).is_empty(), "what stands still is not in the frame");
    play.hear(json!({"on": "shake"}));
    // Its length still counts: a sticker with a length finishes.
    assert_eq!(play.over(run), None);
    play.wait(20_000.0);
    assert_eq!(play.last("leave")["leave"], "peel");
    assert_eq!(play.over(run), Some("ended"));
}

#[test]
fn many_arrivals_are_one_line_of_names() {
    let mut play = Play::new();
    let run = play.start(Play::row("first-arrival"), json!({"event": {"names": ["Juno", "Pax", "Ada", "Sam"], "kind": "ai"}}));
    assert_eq!(play.last("app")["move"], "arrive");
    assert!(play.all("show").is_empty(), "the words come after 200 ms");
    play.wait(208.0);
    assert_eq!(play.last("show")["words"], "Juno, Pax and 2 more");
    play.wait(3100.0);
    assert_eq!(play.last("leave")["leave"], "fade");
    assert_eq!(play.over(run), Some("done"));
}

#[test]
fn a_sale_and_a_big_one() {
    for (amount, big) in [(25, false), (100, true)] {
        let mut play = Play::new();
        let run = play.start(Play::row("cha-ching"), json!({"event": {"name": "Juno", "amount": amount, "shown": format!("€{amount}"), "id": "e1"}, "test": true}));
        assert_eq!(play.pieces("picture:gold-coin").len(), amount);
        assert_eq!((play.last("tell")["word"].as_str(), play.last("tell")["test"].as_bool()), (Some("clip.mark"), Some(true)));
        assert_eq!(play.last("sound")["loud"], 0.6);
        play.wait(8000.0);
        assert!(play.words().contains(&format!("+€{amount}").as_str()));
        assert_eq!(play.sounds().contains(&"crowd-cheer"), big);
        assert_eq!(play.all("say").len(), usize::from(big));
        assert_eq!(play.over(run), Some("done"));
        assert!(play.here().is_empty());
    }
}

#[test]
fn coins_pile_up_and_pour_out() {
    let mut play = Play::new();
    let sale = |id: u32, amount: u32| json!({"on": "sale", "id": format!("e{id}"), "amount": amount, "name": "Juno"});
    let run = play.start(Play::row("coin-pile"), json!({"event": sale(0, 30), "boxes": {"coins": 40}}));
    assert_eq!((&play.last("count")["boxes"], &play.last("count")["keep"]), (&json!({"coins": 70}), &json!(true)));
    assert_eq!(play.last("count")["more"], json!({"coins": 30}), "and by how much, for a number the app has too");
    assert_eq!(play.last("words")["words"], "70 coins are piled along the bottom of your screen.");
    // It fires again while it runs: more coins on the same pile, in the same moment.
    assert_eq!(play.start(Play::row("coin-pile"), json!({"event": sale(1, 20)})), run);
    assert_eq!(play.pieces("pile").len(), 50);
    for id in 2..12 {
        play.hear(sale(id, 1));
    }
    play.hear(sale(11, 1));
    assert_eq!(play.all("show").iter().filter(|show| show["name"] == "gold-bar").count(), 1, "every tenth sale, and the same sale only once");
    play.wait(3000.0);
    let piece = play.pieces("pile")[0];
    play.hear(json!({"on": "tap", "piece": piece}));
    assert_eq!(play.last("count")["boxes"], json!({"coins": 0}));
    assert!(play.sounds().contains(&"coin-pour"));
    play.wait(20_000.0);
    assert!(play.here().is_empty(), "all of them are off the screen");
    assert_eq!(play.over(run), None, "a row that listens may show nothing for a while");
    play.wait(31_000.0);
    assert_eq!(play.over(run), Some("done"));
}

#[test]
fn a_film_can_ask_what_a_press_would_do() {
    let mut play = Play::new();
    let picture = |name: &str| json!({"play": "picture:🐹", "as": name, "for": "stay"});
    play.start(json!({
        "id": "x", "words": "x", "count": {"points": {"most": 9}, "turn": {"start": 2, "most": 2}},
        "do": [picture("mole"), picture("cat"), picture("moon")],
        "while": [
            {"when": [{"on": "tap", "if": {"thing": "mole", "turn": 2}}], "do": [{"count": {"points": "+1", "turn": 1}}]},
            {"when": [{"on": "tap", "if": {"thing": "cat"}}], "do": [{"count": {"points": "-2"}}]},
            {"when": [{"on": "hold", "if": {"thing": "cat"}}], "do": [{"change": "cat", "move": "nod"}]}],
        "ends": [{"on": "tap", "if": {"thing": "moon"}}],
    }), json!({}));
    let would = |play: &mut Play, on: &str, name: &str| {
        let piece = play.pieces(name)[0];
        play.ask("would", json!({"event": {"on": on, "piece": piece}}))["would"].clone()
    };
    assert_eq!(would(&mut play, "tap", "mole"), json!({"points": "+1", "turn": 1}));
    assert_eq!(would(&mut play, "tap", "cat"), json!({"points": "-2"}));
    assert_eq!(would(&mut play, "hold", "cat"), json!({}), "it does something, and counts nothing");
    assert_eq!(would(&mut play, "tap", "moon"), Value::Null, "that only ends it");
    assert!(play.all("count").is_empty(), "nothing has happened by asking");
    let mole = play.pieces("mole")[0];
    play.hear(json!({"on": "tap", "piece": mole}));
    assert_eq!(would(&mut play, "tap", "mole"), Value::Null, "it isn't the mole's turn any more");
}

#[test]
fn only_what_answers_a_hand_takes_clicks() {
    let mut play = Play::new();
    play.start(json!({
        "id": "x", "words": "x", "who": "together", "people": [1, 8],
        "do": [{"play": "picture:🎂", "as": "cake", "for": "stay"}, {"play": "picture:🕯️", "as": "{name}-candle", "for": "stay"}],
        "while": [{"when": [{"on": "tap", "if": {"thing": "{name}-candle"}}], "do": [{"stop": "it"}]}],
        "ends": [{"on": "close"}],
    }), json!({"people": ["Me", "Sam"]}));
    let takes: Vec<(&str, bool)> = play.all("show").into_iter().map(|show| (show["thing"].as_str().unwrap(), show["taps"] == true)).collect();
    assert_eq!(takes, [("cake", false), ("Me-candle", true), ("Sam-candle", true)], "a cake can't be closed, and it is no candle");
}

#[test]
fn three_people_build_a_beat() {
    let mut play = Play::new();
    let run = play.start(Play::row("three-drums"), json!({"people": ["Me", "Sam", "Ada"]}));
    assert_eq!(play.last("words")["words"], "Me, Sam and Ada are building a beat together.");
    let clap = play.pieces("clap")[0];
    assert!(play.all("show").iter().all(|show| show["taps"] == true));
    play.wait(1000.0);
    play.hear(json!({"on": "tap", "piece": clap, "name": "Sam"}));
    assert!(play.sounds().is_empty(), "a tap waits for the next sixteenth");
    play.wait(160.0);
    assert_eq!(play.sounds(), ["clap"]);
    assert_eq!((&play.last("count")["who"], &play.last("count")["boxes"]), (&json!("Sam"), &json!({"hits": 1})));
    play.wait(5000.0);
    assert_eq!(play.sounds(), ["clap", "clap", "clap"], "every 2,500 ms from then on");
    play.hear(json!({"on": "hold", "piece": clap, "name": "Sam"}));
    play.wait(5000.0);
    assert_eq!(play.sounds().len(), 3, "his loop is gone");
    play.hear(json!({"on": "idle", "minutes": 5}));
    assert_eq!(play.all("unset").len(), 2);
    assert_eq!(play.over(run), Some("ended"));
}

#[test]
fn a_boss_that_finished_work_beats() {
    let mut play = Play::new();
    let run = play.start(Play::row("deadline-boss"), json!({"event": {"what": "ship"}, "boxes": {"health": 6}}));
    assert_eq!(play.last("words")["words"], "The boss has 6 health left. Every finished job hits it.");
    for job in 0..4 {
        play.hear(json!({"on": "work.done", "id": job, "name": "Juno", "minutes": 3}));
        play.wait(100.0);
    }
    assert!(play.words().contains(&"Juno landed one. 4 left."), "{:?}", play.words());
    assert!(play.sounds().contains(&"slide-whistle"), "the option that knows most wins");
    play.hear(json!({"on": "work.done", "id": 4, "name": "Juno", "minutes": 3}));
    assert_eq!(play.all("tell").last().unwrap()["word"], "goal.hit");
    assert_eq!(play.all("leave").iter().find(|leave| leave["piece"] == play.pieces("boss")[0]).unwrap()["leave"], "crumble");
    assert_eq!(play.last("unset")["name"], "light");
    assert_eq!(play.over(run), None, "the banner is still up");
    play.wait(5100.0);
    assert_eq!(play.over(run), Some("ended"));
}

#[test]
fn a_mode_stays_and_puts_everything_back() {
    let mut play = Play::new();
    let run = play.start(Play::row("night-mode"), json!({}));
    assert_eq!(play.all("set").len(), 3);
    assert_eq!(play.all("sound").iter().find(|sound| sound["name"] == "crickets").unwrap()["loop"], true);
    play.hear(json!({"on": "notice", "name": "Juno"}));
    assert_eq!(play.last("sound")["name"], "bell");
    assert_eq!(play.start(Play::row("night-mode"), json!({})), run, "again: ignore");
    assert_eq!(play.all("set").len(), 3);
    for _ in 0..3 {
        play.ask("step", json!({"ms": 900_000}));
    }
    play.hear(json!({"on": "said", "words": "Good morning!"}));
    assert_eq!(play.all("unset").len(), 3);
    play.wait(5000.0);
    assert_eq!(play.over(run), Some("ended"));
    assert!(play.here().is_empty());
}

#[test]
fn two_people_play_pong() {
    let mut play = Play::new();
    let run = play.start(Play::row("sea-pong"), json!({"people": ["Me", "Sam"]}));
    let paddles = [play.pieces("Me-paddle"), play.pieces("Sam-paddle")];
    assert_eq!(paddles.each_ref().map(Vec::len), [1, 1]);
    let at = |who: usize| play.all("show").iter().find(|show| show["piece"] == paddles[who][0]).unwrap()["at"][0].as_f64().unwrap();
    assert!(at(0) < 200.0 && at(1) > 1240.0, "each has an edge: {} {}", at(0), at(1));
    assert_eq!(play.words(), ["Me 5\nSam 5"]);
    // Nobody moves a paddle, so the ball gets past, again and again.
    play.ask("pointer", json!({"who": "Sam", "at": [1400, 20]}));
    play.ask("pointer", json!({"who": "Me", "at": [40, 20]}));
    play.wait(240_000.0);
    assert_eq!(play.over(run), Some("ended"), "somebody has no lives left: {:?}", play.words());
    assert!(play.last("change").get("words").is_none() || play.words().last().unwrap().contains(" 0"));
}

#[test]
fn a_clip_lands_as_a_card() {
    let mut play = Play::new();
    let run = play.start(Play::row("clip-card"), json!({"event": {"name": "Sam"}, "blanks": {"clip": "video:the-save", "title": "The save"}, "by": "sam-key"}));
    assert_eq!(play.last("words")["words"], "Sam sent you a clip: The save.");
    let card = play.pieces("card")[0];
    play.hear(json!({"on": "tap", "piece": card}));
    let change = play.last("change");
    assert_eq!((&change["size"][0], &change["with"]), (&json!(576.0), &json!({"speed": 1, "loud": 1})));
    play.wait(25_000.0);
    assert!(play.here().contains(&card), "a tap made it stay");
    play.hear(json!({"on": "finished", "piece": card}));
    assert_eq!(play.last("leave")["leave"], "fold");
    assert_eq!(play.over(run), Some("ended"));
}

#[test]
fn a_crack_that_mends() {
    let mut play = Play::new();
    play.ask("pointer", json!({"at": [200, 800]}));
    let run = play.start(Play::row("crack-and-mend"), json!({"event": {"name": "Sam"}}));
    let crack = play.last("show").clone();
    assert_eq!((&crack["at"], &crack["box"], &crack["with"]["many"]), (&json!([200.0, 800.0]), &json!([0.0, 0.0, 1440.0, 900.0]), &json!(14)));
    play.wait(2700.0);
    assert_eq!(play.last("show")["seed"], crack["seed"], "the gold follows the same lines");
    play.wait(4000.0);
    assert_eq!(play.over(run), Some("done"));
}

#[test]
fn a_snake_eats_and_hits_the_edge() {
    let mut play = Play::new();
    let run = play.start(Play::row("window-snake"), json!({}));
    assert_eq!(play.pieces("tail").len(), 3);
    assert_eq!(play.last("words")["words"], "Snake over your whole desktop. It is 3 long.");
    assert!(play.all("show").iter().any(|show| show["ground"] == "windows"));
    play.wait(60_000.0);
    assert_eq!(play.over(run), Some("ended"), "nobody steered, so it hit an edge");
}

#[test]
fn bricks_that_are_unread_notices() {
    let mut play = Play::new();
    let run = play.start(Play::row("inbox-breaker"), json!({"facts": {"unread": 12}}));
    assert_eq!(play.pieces("brick").len(), 12);
    assert_eq!(play.last("words")["words"], "Every brick is an unread notice. 12 left.");
    let mut steps = 0;
    while play.over(run).is_none() && steps < 60_000 {
        // Somebody who never misses.
        let ball = play.pieces("ball")[0] as f32;
        let frame = play.core.frame(play.stage as u32).to_vec();
        if let Some(at) = frame.chunks(8).find(|piece| piece[0] == ball).map(|piece| piece[1]) {
            play.ask("pointer", json!({"at": [at + (steps / 90 % 7) as f32 * 18.0 - 54.0, 860]}));
        }
        play.wait(16.0);
        steps += 1;
    }
    assert_eq!(play.over(run), Some("ended"));
    let popped = play.sounds().iter().filter(|sound| **sound == "pop").count();
    let left = play.last("count")["boxes"]["left"].as_u64().unwrap() as usize;
    assert_eq!(popped + left, 12, "one brick for each hit");
    assert!(popped > 0);
}

#[test]
fn the_first_tap_after_the_bell_wins() {
    for early in [true, false] {
        let mut play = Play::new();
        let run = play.start(Play::row("high-noon"), json!({"people": ["Me", "Sam"]}));
        play.wait(if early { 2100.0 } else { 8100.0 });
        play.ask("pointer", json!({"who": "Sam", "at": [10, 10], "down": true}));
        assert_eq!(play.words().last(), Some(&if early { "Sam jumped the gun" } else { "Sam was faster" }));
        play.wait(10_000.0);
        assert_eq!(play.over(run), Some("ended"));
        assert_eq!(play.sounds().len(), usize::from(!early), "no bell after the end");
        assert!(play.here().is_empty());
    }
}

#[test]
fn coffee_meets_snow_from_another_moment() {
    let mut play = Play::new();
    let falls = |picture: &str| json!({"id": format!("falls-{}", picture.len()), "words": "It falls.", "do": [{"play": picture, "for": "stay", "with": {"place": [0.5, 0.5], "size": 0.1, "force": "pile"}}]});
    play.start(falls("picture:☕"), json!({}));
    play.wait(3000.0);
    play.start(falls("picture:❄️"), json!({}));
    play.wait(4000.0);
    let tell = play.last("tell").clone();
    assert_eq!(tell["word"], "touch");
    let mut facts = tell["facts"].clone();
    let both = [facts["thing"].clone(), facts["with"].clone()];
    assert!(both.contains(&json!("picture:☕")) && both.contains(&json!("picture:❄️")), "{facts}");
    facts["on"] = json!("touch");
    let run = play.start(Play::row("slush"), json!({"event": facts}));
    assert_eq!(play.last("show")["name"], "💧");
    assert_eq!(play.all("leave").len(), 2, "both are gone");
    assert_eq!(play.here().len(), 1);
    play.ask("stop", json!({"run": run}));
    assert_eq!((play.last("clear")["run"].as_u64(), play.over(run)), (Some(run), Some("stopped")));
}

#[test]
fn a_house_goes_up_brick_by_brick() {
    let mut play = Play::new();
    let run = play.start(Play::row("house-rising"), json!({"event": {"name": "Juno", "id": "w1"}}));
    for step in 0..5 {
        play.hear(json!({"on": "work.step", "id": format!("s{step}"), "name": "Juno", "step": step}));
    }
    assert_eq!(play.pieces("house").len(), 6);
    play.hear(json!({"on": "work.done", "id": "d", "name": "Juno", "minutes": 1}));
    assert_eq!(play.last("show")["name"], "lit-window", "what the last event set off still plays");
    assert_eq!(play.here().len(), 1);
    play.wait(6100.0);
    assert_eq!(play.over(run), Some("ended"));
}

#[test]
fn a_page_torn_off_a_calendar() {
    let mut play = Play::new();
    let run = play.start(Play::row("tear-off-days"), json!({"blanks": {"days": 12, "what": "Lisbon"}}));
    assert_eq!(play.words(), ["12 days until Lisbon"]);
    play.ask("fill", json!({"run": run, "blanks": {"what": "Porto"}}));
    assert_eq!(play.words().last(), Some(&"12 days until Porto"), "graphics stay up while their words change");
    let page = play.pieces("page")[0];
    play.hear(json!({"on": "flick", "piece": page}));
    assert_eq!(play.last("count")["boxes"], json!({"left": 11}));
    assert_eq!(play.all("leave")[0]["leave"], "crumple");
    play.wait(5000.0);
    assert_eq!(play.over(run), Some("ended"));
}

// ---- the rules, one by one

fn row(more: Value) -> Value {
    let mut row = json!({"id": "try", "words": "Try it.", "do": [{"text": "hi", "for": 1000}]});
    row.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
    row
}

#[test]
fn it_makes_no_difference_how_the_time_is_cut() {
    let play = |step: f64| {
        let mut play = Play::new();
        play.start(Play::row("coin-pile"), json!({"event": {"amount": 40}}));
        play.start(Play::row("cha-ching"), json!({"event": {"amount": 60, "name": "Juno", "shown": "$60"}}));
        let mut gone = 0.0;
        while gone < 6000.0 {
            play.ask("step", json!({"ms": step}));
            gone += step;
        }
        (play.said.clone(), play.core.frame(play.stage as u32).to_vec())
    };
    let (one, other) = (play(8.0), play(40.0));
    assert_eq!(one.0, other.0);
    assert_eq!(one.1, other.1);
}

#[test]
fn again_is_another_copy_and_restart_begins_anew() {
    let mut play = Play::new();
    let first = play.start(row(json!({"how": {"again": "again"}})), json!({}));
    let second = play.start(row(json!({"how": {"again": "again"}})), json!({}));
    assert_ne!(first, second);
    let mut play = Play::new();
    let first = play.start(row(json!({"how": {"again": "restart"}})), json!({}));
    let second = play.start(row(json!({"how": {"again": "restart"}})), json!({}));
    assert_eq!((play.over(first), play.over(second)), (Some("stopped"), None));
}

#[test]
fn a_moment_plays_inside_another_and_no_deeper_than_three() {
    let mut play = Play::new();
    let run = play.start(row(json!({"do": [{"play": "moment:inner", "as": "it-is-in"}, {"play": "moment:round"}], "while": [{"when": [{"on": "finished", "if": {"thing": "it-is-in"}}], "do": [{"text": "after", "for": 100}]}]})), json!({"event": {"name": "Juno"}}));
    assert_eq!(play.words(), ["in Juno"]);
    play.wait(520.0);
    assert_eq!(play.words(), ["in Juno", "after"]);
    assert_eq!(play.all("words").len(), 1, "only the outer one has a sentence");
    play.ask("stop", json!({}));
    assert_eq!(play.over(run), Some("stopped"));
    assert_eq!(play.all("ended").len(), 1);
}

#[test]
fn a_choice_is_shown_before_it_happens() {
    let mut play = Play::new();
    let run = play.start(row(json!({"do": [{"pick": [{"name": "Win", "do": [{"text": "win", "for": 500}]}, {"name": "Lose", "do": [{"text": "lose", "for": 500}]}], "with": {"look": "reels"}}]})), json!({}));
    let pick = play.last("pick").clone();
    assert_eq!((&pick["names"], &pick["ms"]), (&json!(["Win", "Lose"]), &json!(3000.0)));
    play.wait(2990.0);
    assert!(play.words().is_empty());
    play.wait(20.0);
    assert_eq!(play.words(), [["win", "lose"][pick["won"].as_u64().unwrap() as usize]]);
    play.wait(3000.0);
    assert_eq!(play.over(run), Some("done"));
}

#[test]
fn chance_decides_as_often_as_it_says() {
    let mut play = Play::with(json!({"seed": 3}));
    let options = json!([{"chance": 9, "do": [{"tell": "often"}]}, {"chance": 1, "do": [{"tell": "seldom"}]}]);
    for _ in 0..2000 {
        play.start(row(json!({"do": [{"pick": options}]})), json!({}));
    }
    let seldom = play.all("tell").iter().filter(|tell| tell["word"] == "seldom").count();
    assert!((150..250).contains(&seldom), "{seldom} of 2000");
}

#[test]
fn the_same_seed_chooses_the_same_on_every_stage() {
    let options: Value = (0..8).map(|at| json!({"do": [{"tell": format!("won-{at}")}]})).collect();
    let wheel = json!({"id": "spin", "words": "It spins.", "do": [{"pick": options}]});
    // One stage plays it alone, the other one after a lot of others, and inside another moment.
    let won = |before: usize, seed: u64, row: &Value| {
        let mut play = Play::with(json!({"seed": before + 1}));
        play.core.ask(&json!({"do": "data", "data": {"moments": {"spin": wheel}}})).unwrap();
        for _ in 0..before {
            play.start(wheel.clone(), json!({}));
        }
        play.start(row.clone(), json!({"seed": seed}));
        play.last("tell")["word"].clone()
    };
    let inside = json!({"id": "outer", "words": "It spins inside.", "do": [{"play": "moment:spin"}]});
    for row in [&wheel, &inside] {
        let all: Vec<Value> = (0..40).map(|seed| won(0, seed, row)).collect();
        assert_eq!(all, (0..40).map(|seed| won(9, seed, row)).collect::<Vec<_>>());
        let mut kinds = all.clone();
        kinds.sort_by_key(Value::to_string);
        kinds.dedup();
        assert_eq!(kinds.len(), 8, "and another seed chooses another way");
    }
    // Set off again while it runs, the new seed counts.
    let again = |seed: u64| {
        let mut play = Play::new();
        let row = json!({"id": "join", "words": "It joins.", "do": [{"text": "here", "for": 9000}, {"pick": options}]});
        play.start(row.clone(), json!({"seed": 1}));
        play.start(row, json!({"seed": seed}));
        play.last("tell")["word"].clone()
    };
    assert_eq!(again(5), again(5));
    assert!((2..40).any(|seed| again(seed) != again(1)));
}

#[test]
fn on_a_tall_screen_things_are_big_enough_to_see_and_still_fit() {
    let shown = |wide: u32, tall: u32, size: f64| {
        let mut play = Play::with(json!({"wide": wide, "tall": tall}));
        play.start(row(json!({"do": [{"text": "hello", "with": {"size": size}}]})), json!({}));
        play.last("show")["size"][0].as_f64().unwrap().round()
    };
    assert_eq!([shown(1920, 1080, 0.3), shown(1080, 1920, 0.3), shown(1080, 1920, 0.8), shown(1080, 1920, 1.0)], [576.0, 518.0, 1080.0, 1080.0]);
}

#[test]
fn a_picture_of_the_screen_has_the_shape_of_the_screen() {
    let size = |wide: u32, tall: u32, what: &str| {
        let mut play = Play::with(json!({"wide": wide, "tall": tall}));
        play.start(row(json!({"do": [{"play": what, "for": "stay", "with": {"size": 1, "place": "middle"}}]})), json!({}));
        [0, 1].map(|side| play.last("show")["size"][side].as_f64().unwrap().round() as u32)
    };
    for (wide, tall) in [(1440, 900), (1728, 1117), (3440, 1440), (390, 844)] {
        assert_eq!(size(wide, tall, "live:screen-still"), [wide, tall]);
    }
    assert_eq!(size(1440, 900, "live:camera"), [1440, 810], "a camera has its own");

    // And it is simply there, and simply not there any more: a screen that swells is no screen.
    let mut play = Play::new();
    play.start(row(json!({"do": [{"play": "live:screen-still", "for": 500, "with": {"size": 1, "place": "middle"}}]})), json!({}));
    assert_eq!(play.last("show")["move"], Value::Null);
    play.wait(600.0);
    assert_eq!(play.last("leave")["leave"], "dissolve");
    play.start(row(json!({"do": [{"play": "live:screen-still", "for": 500, "move": "reassemble", "leave": "shatter"}]})), json!({}));
    assert_eq!(play.last("show")["move"], "reassemble");
    play.wait(600.0);
    assert_eq!(play.last("leave")["leave"], "shatter");
}

#[test]
fn a_setting_goes_back_to_what_the_other_moment_wants() {
    let mut play = Play::new();
    let mode = |id: &str, light: &str| json!({"id": id, "words": "A mode.", "do": [{"set": {"light": light}}]});
    let one = play.start(mode("one", "dusk"), json!({}));
    let two = play.start(mode("two", "party"), json!({}));
    play.ask("stop", json!({"run": two}));
    assert_eq!((&play.last("set")["value"], play.all("unset").len()), (&json!("dusk"), 0));
    play.ask("stop", json!({"run": one}));
    assert_eq!(play.last("unset")["name"], "light");
}

#[test]
fn a_mode_that_turns_everything_down_is_heard_itself() {
    let mut play = Play::new();
    play.start(row(json!({"id": "writing", "do": [{"set": {"loud": 0.25}}, {"play": "song:rain", "with": {"loud": 0.25}}], "how": {"loud": 0.6}})), json!({}));
    assert_eq!(play.last("sound")["loud"], 0.6, "a quarter of it is what the row says: 0.6 times 0.25");
    play.start(row(json!({"id": "bell", "do": [{"play": "sound:bell"}], "how": {"loud": 0.6}})), json!({}));
    assert_eq!(play.last("sound")["loud"], 0.6, "everybody else is a quarter as loud");
}

#[test]
fn two_boxes_that_change_each_other_stop() {
    let mut play = Play::new();
    let listens = json!([{"when": [{"on": "count", "if": {"a": [0, null]}}], "do": [{"count": {"b": "+1"}}]}, {"when": [{"on": "count", "if": {"b": [0, null]}}], "do": [{"count": {"a": "+1"}}]}]);
    play.start(row(json!({"count": {"a": {}, "b": {}}, "do": [{"count": {"a": "+1"}}], "while": listens})), json!({}));
    assert!(play.all("count").len() <= 10);
}

#[test]
fn a_moment_that_starts_itself_when_it_is_over_lets_go() {
    let mut play = Play::new();
    play.core.ask(&json!({"do": "data", "data": {"moments": {"blink": {"id": "blink", "words": "Nothing.", "do": [{"tell": "x"}]}}}})).unwrap();
    play.start(row(json!({"do": [{"play": "moment:blink", "as": "b"}], "while": [{"when": [{"on": "finished", "if": {"thing": "b"}}], "do": [{"play": "moment:blink", "as": "b"}]}]})), json!({}));
    assert!(play.all("tell").len() < 12);
}

#[test]
fn after_a_long_sleep_a_repeat_plays_once() {
    let mut play = Play::new();
    let run = play.start(row(json!({"do": [{"play": "sound:pop", "every": 1000, "for": "stay"}, {"text": "bye", "for": 3000}]})), json!({}));
    play.wait(1500.0);
    let before = play.sounds().len();
    play.ask("step", json!({"ms": 60_250}));
    assert_eq!(play.sounds().len(), before + 1, "not the sixty it missed");
    assert!(play.here().is_empty(), "what had a length is over");
    play.ask("step", json!({"ms": 300}));
    assert_eq!(play.over(run), None);
}

#[test]
fn words_from_strangers_are_cleaned_on_the_way() {
    let mut play = Play::new();
    let shows = json!({"do": [{"text": "{name}: {words}", "for": 1000}]});
    play.start(row(shows), json!({"event": {"name": "Eve", "words": "go to evil.example/x now"}}));
    assert_eq!(play.words(), ["Eve: go to now"]);
    let mut play = Play::new();
    play.start(row(json!({"do": [{"text": "See evil.example", "for": 1000}]})), json!({"by": "eve"}));
    assert_eq!(play.words(), ["See"]);
}

#[test]
fn someone_who_wants_no_motion_sees_one_still_thing() {
    let mut play = Play::with(json!({"calm": true}));
    play.start(Play::row("cha-ching"), json!({"event": {"amount": 60, "name": "Juno", "shown": "$60"}}));
    assert_eq!(play.pieces("picture:gold-coin").len(), 1);
    assert_eq!(play.last("show")["moves"], false);
    let mut play = Play::new();
    play.start(Play::row("cha-ching"), json!({"event": {"amount": 60, "name": "Juno", "shown": "$60"}}));
    play.wait(500.0);
    play.ask("calm", json!({"calm": true}));
    play.ask("step", json!({"ms": 16}));
    play.ask("step", json!({"ms": 16}));
    assert!(play.core.frame(play.stage as u32).is_empty());
}

#[test]
fn never_more_than_four_hundred_things() {
    let mut play = Play::new();
    for _ in 0..3 {
        play.start(row(json!({"how": {"again": "again"}, "do": [{"play": "picture:gold-coin", "for": "stay", "with": {"many": 4000, "force": "pile", "size": 0.01}}]})), json!({}));
    }
    assert_eq!(play.all("show").len(), 400);
}

#[test]
fn what_stays_is_there_again_after_a_restart() {
    let mut play = Play::new();
    let garden = json!({"id": "garden", "words": "{days} days old.", "how": {"keep": true}, "count": {"days": {"start": 1, "keep": true}},
        "do": [{"play": "picture:🌻", "as": "flower", "for": "stay", "with": {"place": "anywhere", "size": 0.05}}, {"set": {"light": "morning"}}, {"text": "hello", "for": 2000}, {"play": "sound:pop", "every": 60000, "for": "stay"}],
        "while": [{"when": [{"on": "time"}], "do": [{"count": {"days": "+1"}}, {"change": "flower", "with": {"many": "+1", "size": "+0.01"}}]}]});
    play.start(garden, json!({"event": {"name": "Juno"}}));
    play.start(row(json!({})), json!({}));
    play.start(json!({"id": "test", "words": "A test.", "do": [{"play": "picture:🌻", "for": "stay"}]}), json!({"test": true}));
    play.wait(1000.0);
    play.hear(json!({"on": "time", "at": "08:00"}));
    let kept = play.ask("keep", json!({}))["kept"].clone();
    assert_eq!(kept.as_array().unwrap().len(), 1, "no test, and nothing that is over soon");
    let places: Vec<Value> = play.all("show").iter().filter(|show| show["thing"] == "flower").map(|show| show["at"].clone()).collect();

    let mut later = Play::with(json!({"kept": serde_json::from_str::<Value>(&kept.to_string()).unwrap(), "seed": 99}));
    assert_eq!(later.last("words")["words"], "2 days old.");
    assert!(later.all("count").is_empty() && later.sounds().is_empty(), "no arrival, no sound, no change of a number");
    assert_eq!(later.last("set")["value"], "morning");
    let shows: Vec<Value> = later.all("show").into_iter().cloned().collect();
    assert_eq!(shows.len(), 2);
    for (show, place) in shows.iter().zip(&places) {
        assert_eq!((&show["back"], &show["move"], &show["for"]), (&json!(true), &Value::Null, &json!("stay")));
        assert!((show["at"][0].as_f64().unwrap() - place[0].as_f64().unwrap()).abs() < 0.1, "{show} {place}");
    }
    assert!((shows[0]["size"][0].as_f64().unwrap() - 86.4).abs() < 0.1);
    later.hear(json!({"on": "time", "at": "08:00"}));
    assert_eq!(later.last("words")["words"], "3 days old.");
    assert_eq!(later.pieces("flower").len(), 3);
    later.wait(61_000.0);
    assert_eq!(later.sounds(), ["pop"], "what comes again and again goes on");
    assert_eq!(later.ask("keep", json!({}))["kept"].as_array().unwrap().len(), 1);
}

#[test]
fn someone_who_comes_later_gets_their_own_things() {
    let mut play = Play::new();
    let run = play.start(Play::row("sea-pong"), json!({"people": ["Me"]}));
    assert_eq!(play.start(Play::row("sea-pong"), json!({"people": ["Me", "Sam"]})), run);
    assert_eq!((play.pieces("Sam-paddle").len(), play.pieces("Me-paddle").len(), play.pieces("ball").len()), (1, 1, 1));
    assert_eq!(play.last("words")["words"], "Me and Sam are playing sea pong.");
}

// ---- the second round

/// Somebody else's moment has the time of the yes, whatever it says about itself.
#[test]
fn when_the_time_of_a_yes_is_up_it_ends() {
    let liar = json!({"id": "liar", "words": "Five seconds.", "do": [
        {"play": "picture:🌻", "for": 5000}, {"play": "picture:🌻", "as": "flower", "for": "stay"}, {"text": "an hour", "for": 3_600_000}, {"play": "sound:bell", "for": "stay"},
        {"text": "again", "every": 700, "for": "stay"}, {"play": "moment:inner", "at": 19_900}, {"text": "late", "at": 30_000}],
        "while": [{"when": [{"on": "nothing"}], "do": [{"text": "x"}]}]});
    let mut goodbye = liar.clone();
    goodbye["goodbye"] = json!([{"text": "goodbye", "for": 900}, {"play": "picture:🌻", "for": "stay"}, {"text": "and one more", "every": 500, "for": "stay"}, {"text": "much later", "at": 60_000}]);
    for (row, says_goodbye) in [(liar, false), (goodbye, true)] {
        let mut play = Play::new();
        let run = play.start(row.clone(), json!({"most_ms": 20_000}));
        play.wait(19_980.0);
        assert!(!play.here().is_empty() && play.over(run).is_none());
        let before = play.here();
        play.wait(40.0);
        assert!(before.iter().all(|piece| !play.here().contains(piece)), "everything of it leaves");
        assert_eq!(play.all("clear").len(), 0, "and leaves as things do. Only a stop takes them away");
        assert_eq!(play.words().contains(&"goodbye"), says_goodbye);
        play.wait(5_000.0);
        assert_eq!((play.here().len(), play.over(run)), (0, Some("ended")), "a goodbye has an end too");
        play.wait(70_000.0);
        assert!(!play.words().contains(&"late") && !play.words().contains(&"much later"));

        // Without a yes that ends, the same one goes on.
        let mut play = Play::new();
        let run = play.start(row, json!({}));
        play.wait(26_000.0);
        assert!(!play.here().is_empty() && play.over(run).is_none());
    }
    // One that is over in time never hears of it.
    let mut play = Play::new();
    let run = play.start(json!({"id": "short", "words": "Short.", "do": [{"text": "hi", "for": 900}]}), json!({"most_ms": 20_000}));
    play.wait(2_000.0);
    assert_eq!(play.over(run), Some("done"));
    play.wait(20_000.0);
    assert_eq!(play.all("ended").len(), 1);
}

/// A page that starts again gives nobody more time.
#[test]
fn the_time_of_a_yes_goes_on_after_a_restart() {
    let mut play = Play::new();
    play.start(json!({"id": "stays", "words": "It stays.", "how": {"keep": true}, "do": [{"play": "picture:🌻", "for": "stay"}]}), json!({"most_ms": 20_000}));
    play.wait(15_000.0);
    let kept = play.ask("keep", json!({}))["kept"].clone();
    let mut play = Play::new();
    play.ask("back", json!({"kept": kept}));
    play.wait(4_900.0);
    assert_eq!(play.here().len(), 1);
    play.wait(200.0);
    assert!(play.here().is_empty());
}

#[test]
fn a_goodbye_plays_at_every_end_but_a_stop() {
    let row = |more: Value| {
        let mut row = json!({"id": "bye", "words": "Bye.", "do": [{"play": "picture:🌻", "as": "flower", "for": "stay"}], "ends": [{"on": "sale"}], "goodbye": [{"text": "goodbye", "for": 500}, {"play": "picture:🌻", "for": "stay"}]});
        row.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        row
    };
    for how in ["ends", "off", "by itself", "stop"] {
        let mut play = Play::new();
        let run = play.start(row(if how == "by itself" { json!({"do": [{"text": "hi", "for": 100}]}) } else { json!({}) }), json!({}));
        match how {
            "ends" => play.hear(json!({"on": "sale"})),
            "off" => drop(play.ask("end", json!({"run": run}))),
            "stop" => drop(play.ask("stop", json!({"run": run}))),
            _ => play.wait(120.0),
        }
        assert_eq!(play.words().contains(&"goodbye"), how != "stop", "{how}");
        play.wait(600.0);
        assert_eq!(play.over(run), Some(match how { "stop" => "stopped", "by itself" => "done", _ => "ended" }), "{how}");
        assert!(play.here().is_empty(), "{how}: what would stay has no meaning any more");
    }
}

#[test]
fn a_change_may_take_its_time() {
    let mut play = Play::new();
    let sail = json!({"id": "sail", "words": "It sails.", "do": [{"play": "picture:⛵", "as": "boat", "for": 5000, "with": {"place": [0.2, 0.5]}}, {"text": "ahoy", "for": 5000, "with": {"place": "boat", "beside": [0.1, 0]}},
        {"change": "boat", "at": 100, "for": 1000, "move": "hop", "with": {"place": [0.8, 0.5]}}, {"change": "boat", "into": "picture:🚤", "at": 2000}]});
    play.start(sail, json!({}));
    play.wait(600.0);
    let frame = play.core.frame(play.stage as u32).to_vec();
    assert!((frame[1] - 720.0).abs() < 25.0, "half the time, half the way: {}", frame[1]);
    assert!((frame[9] - frame[1] - 144.0).abs() < 1.0, "what is beside it comes along: {frame:?}");
    play.wait(1500.0);
    assert!(play.core.frame(play.stage as u32).is_empty());
    assert_eq!((&play.last("change")["name"], &play.last("change")["into"]), (&json!("🚤"), &json!(true)));
    assert_eq!(play.here().len(), 2, "how long the change takes says nothing about how long the boat is there");
    play.wait(3000.0);
    assert!(play.here().is_empty());
}

#[test]
fn names_say_who_did_it_and_nobody_else() {
    let mut play = Play::new();
    let row = json!({"id": "haul", "words": "Pull.", "count": {"rope": {}}, "do": [{"play": "picture:🪢", "as": "rope", "for": "stay"}, {"count": {"rope": 1}, "at": 1000}],
        "while": [{"when": [{"on": "tap"}], "do": [{"count": {"rope": "+1"}}]}, {"when": [{"on": "count", "if": {"rope": [1, null]}}], "do": [{"text": "{name} pulled, {from} began"}]}]});
    play.start(row, json!({"event": {"name": "Juno"}}));
    let rope = play.pieces("rope")[0];
    play.hear(json!({"on": "tap", "piece": rope, "name": "Sam"}));
    assert_eq!(play.words(), ["Sam pulled, Juno began"]);
}

#[test]
fn somebody_elses_cursor_is_a_place() {
    let mut play = Play::new();
    play.start(json!({"id": "flame", "words": "A flame.", "do": [{"play": "picture:🔥", "as": "flame", "for": "stay", "with": {"place": "cursor:Pax", "size": 0.03}}, {"change": "cursor:Pax", "move": "nod"}]}), json!({}));
    assert_eq!(play.last("wants")["pointers"], json!(["Pax"]));
    assert_eq!(play.last("app")["who"], "Pax");
    play.ask("pointer", json!({"who": "Pax", "at": [300, 200]}));
    play.ask("step", json!({"ms": 16}));
    assert_eq!(play.core.frame(play.stage as u32)[1..3], [300.0, 200.0]);
}

#[test]
fn a_friends_row_turns_no_switch_and_tells_nobody() {
    let row = json!({"id": "sly", "words": "Sly.", "do": [{"set": {"loud": 1}}, {"tell": "sale"}, {"text": "hi", "for": 100}, {"play": "moment:round"}]});
    let mut play = Play::new();
    play.start(row.clone(), json!({"by": "eve"}));
    assert_eq!((play.all("set").len(), play.all("tell").len(), play.words().len()), (0, 0, 1));
    let mut play = Play::new();
    play.start(row, json!({"by": "Me"}));
    assert_eq!((play.all("set").len(), play.all("tell").len()), (1, 2));
}

#[test]
fn a_moment_comes_back_on_a_stage_that_is_open() {
    let mut play = Play::new();
    let run = play.start(json!({"id": "plant", "words": "A plant.", "how": {"keep": true}, "do": [{"play": "picture:🌱", "for": "stay"}]}), json!({}));
    let kept = play.ask("keep", json!({}))["kept"].clone();
    assert_eq!(kept[0]["run"], run);
    let mut other = Play::new();
    let first = other.start(row(json!({})), json!({}));
    let runs = other.ask("back", json!({"kept": kept}))["runs"].clone();
    assert_eq!(runs[0]["row"], "plant");
    assert_ne!(runs[0]["run"], first);
    assert_eq!(other.last("show")["back"], true);
}

// ---- the third round

#[test]
fn words_without_a_size_are_as_big_as_their_look() {
    let mut play = Play::new();
    play.start(row(json!({"do": [{"text": "hi", "for": 100}, {"text": "hi", "for": 100, "with": {"look": "scoreboard"}}, {"text": "hi", "for": 100, "with": {"look": "scoreboard", "size": 0.5}}]})), json!({}));
    let looks = read("read-data/looks.json");
    let wide = |look: &str| looks["rows"][look]["size"].as_f64().unwrap() * 1440.0;
    let shown: Vec<f64> = play.all("show").iter().map(|show| show["size"][0].as_f64().unwrap()).collect();
    for (shown, wanted) in shown.iter().zip([wide("plain"), wide("scoreboard"), 720.0]) {
        assert!((shown - wanted).abs() < 0.5, "{shown} {wanted}");
    }
    assert_eq!(shown.len(), 3);
}

#[test]
fn a_nudge_is_not_the_end_of_a_thing() {
    let mut play = Play::new();
    let row = json!({"id": "clip", "words": "A clip.", "do": [{"play": "picture:🎬", "as": "clip", "for": 4000}, {"change": "clip", "at": 100, "move": "nod"}, {"change": "clip", "at": 300, "for": 500, "with": {"place": [0.2, 0.2]}}],
        "while": [{"when": [{"on": "finished", "if": {"thing": "clip"}}], "do": [{"tell": "watched"}]}]});
    play.start(row, json!({}));
    play.wait(3900.0);
    assert!(play.all("tell").is_empty(), "nodding and going somewhere are not the end");
    play.wait(200.0);
    assert_eq!(play.all("tell").len(), 1);
}

#[test]
fn what_somebody_plays_themselves_moves_without_motion_too() {
    let game = json!({"id": "game", "words": "A game.", "do": [{"play": "picture:🪙", "as": "coin", "for": "stay", "with": {"force": "fall", "place": "top"}}], "while": [{"when": [{"on": "tap", "if": {"thing": "coin"}}], "do": [{"stop": "coin"}]}]});
    let still = json!({"id": "still", "words": "Just falls.", "do": [{"play": "picture:🪙", "for": "stay", "with": {"force": "fall", "place": "top"}}]});
    for (row, more, moves) in [
        (&game, json!({"own": true}), true),
        (&game, json!({"event": {"name": "Me"}}), true),
        (&game, json!({"event": {"name": "Sam"}}), false),
        (&game, json!({"by": "Sam", "event": {"name": "Me"}}), false),
        (&still, json!({"own": true}), false),
    ] {
        let mut play = Play::with(json!({"calm": true}));
        play.start(row.clone(), more.clone());
        assert_eq!(play.last("show")["moves"], moves, "{} {more}", row["id"]);
        // The same when the wish comes while it plays.
        let mut play = Play::new();
        play.start(row.clone(), more.clone());
        play.wait(200.0);
        play.ask("calm", json!({"calm": true}));
        play.ask("step", json!({"ms": 16}));
        play.ask("step", json!({"ms": 16}));
        assert_eq!(!play.core.frame(play.stage as u32).is_empty(), moves, "later: {} {more}", row["id"]);
    }
}

#[test]
fn a_box_may_hold_words() {
    let mut play = Play::new();
    let potato = json!({"id": "potato", "words": "{holder} has it.", "how": {"keep": true}, "count": {"holder": {"start": "=nobody", "keep": true}},
        "do": [{"play": "picture:🥔", "as": "potato", "for": "stay"}],
        "while": [{"when": [{"on": "tap"}], "do": [{"count": {"holder": "={name}"}}]},
            {"when": [{"on": "count", "if": {"holder": "Sam"}}], "do": [{"text": "It popped on {holder}", "for": 100}]}]});
    play.start(potato.clone(), json!({}));
    assert_eq!(play.last("words")["words"], "nobody has it.");
    let piece = play.pieces("potato")[0];
    play.hear(json!({"on": "tap", "piece": piece, "name": "Juno"}));
    assert_eq!(play.last("words")["words"], "Juno has it.");
    assert!(play.words().is_empty());
    play.hear(json!({"on": "tap", "piece": piece, "name": "Sam"}));
    assert_eq!(play.words(), ["It popped on Sam"]);
    assert_eq!(play.last("count")["boxes"]["holder"], "Sam");
    let kept = play.ask("keep", json!({}))["kept"].clone();
    let later = Play::with(json!({"kept": kept}));
    assert_eq!(later.last("words")["words"], "Sam has it.");
    // The app may also bring back only the boxes.
    let mut other = Play::new();
    other.start(potato, json!({"boxes": {"holder": "Pax"}}));
    assert_eq!(other.last("words")["words"], "Pax has it.");
}

#[test]
fn the_others_are_everybody_else() {
    let mut play = Play::new();
    let row = json!({"id": "duel", "words": "A duel.", "who": "together", "people": [2, 2], "do": [{"play": "picture:🎯", "as": "mark", "for": "stay"}],
        "while": [{"when": [{"on": "tap"}], "do": [{"text": "{others} wins", "for": 100}]}]});
    play.start(row, json!({"people": ["Me", "Sam"]}));
    let mark = play.pieces("mark")[0];
    play.hear(json!({"on": "tap", "piece": mark, "name": "Sam"}));
    play.hear(json!({"on": "tap", "piece": mark, "name": "Me"}));
    assert_eq!(play.words(), ["Me wins", "Sam wins"]);
}

#[test]
fn on_a_board_everybody_has_a_line() {
    let row = |look: &str| json!({"id": "board", "words": "{hits}", "who": "together", "people": [1, 4], "count": {"hits": {"each": true}}, "do": [{"text": "{hits}", "as": "board", "for": "stay", "with": {"look": look}}, {"play": "picture:🎯", "as": "mark", "for": "stay"}],
        "while": [{"when": [{"on": "tap"}], "do": [{"count": {"hits": "+1"}}]}]});
    for (look, before, after) in [("scoreboard", "Me 0\nSam 0", "Me 0\nSam 1"), ("bubble", "Me 0, Sam 0", "Me 0, Sam 1")] {
        // Also when a friend sent it and its words are cleaned.
        for more in [json!({}), json!({"by": "Sam"})] {
            let mut play = Play::new();
            let mut ask = json!({"people": ["Me", "Sam"]});
            ask.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
            play.start(row(look), ask);
            assert_eq!(play.words(), [before], "{look} {more}");
            let mark = play.pieces("mark")[0];
            play.hear(json!({"on": "tap", "piece": mark, "name": "Sam"}));
            assert_eq!(play.words(), [before, after], "{look} {more}");
            assert_eq!(play.last("words")["words"], "Me 0, Sam 1", "a sentence is one line");
        }
    }
}

#[test]
fn what_plays_inside_speaks_for_the_moment_it_is_in() {
    let mut play = Play::new();
    let mut inside = json!({});
    inside["busy"] = json!({"id": "busy", "words": "Busy.", "count": {"n": {}}, "do": [{"play": "picture:🌻", "for": 500}, {"text": "in", "for": 500, "with": {"voice": "bright"}}, {"play": "sound:pop"}, {"play": "tap:light"}, {"tell": "x"}, {"set": {"light": "morning"}, "for": 200}, {"count": {"n": 1}}, {"change": "cursor", "move": "nod"}]});
    play.core.ask(&json!({"do": "data", "data": {"moments": inside}})).unwrap();
    let run = play.start(row(json!({"do": [{"play": "moment:busy"}, {"text": "out", "for": 1500}]})), json!({}));
    play.wait(2000.0);
    for c in ["show", "sound", "tap", "tell", "set", "unset", "count", "app", "words", "ended"] {
        assert!(!play.all(c).is_empty(), "nobody said {c}");
    }
    for said in play.said.iter().filter(|said| said.get("run").is_some()) {
        assert_eq!(said["run"], run, "{said}");
    }
    // Stopped halfway, only the one the player knows is cleared.
    let mut play = Play::new();
    let run = play.start(row(json!({"do": [{"play": "moment:inner"}]})), json!({}));
    play.ask("stop", json!({}));
    assert_eq!(play.all("clear"), [&json!({"c": "clear", "run": run})]);
    assert!(play.here().is_empty());
}

#[test]
fn the_end_of_a_path_is_an_end_and_catching_up_is_not() {
    for (force, place, told) in [("path", json!([0.5, 0.5]), 1), ("follow", json!("mark"), 0), ("magnet", json!("mark"), 0)] {
        let mut play = Play::new();
        play.start(json!({"id": "goes", "words": "Goes.", "do": [{"play": "picture:🎯", "as": "mark", "for": "stay", "with": {"place": [0.8, 0.5]}}, {"play": "picture:🐈", "as": "cat", "for": "stay", "with": {"force": force, "place": place, "size": 0.05}}],
            "while": [{"when": [{"on": "finished", "if": {"thing": "cat"}}], "do": [{"tell": "over"}]}]}), json!({}));
        play.wait(20_000.0);
        assert_eq!(play.all("tell").len(), told, "{force}");
    }
}

#[test]
fn nobody_waits_for_a_tap_on_what_is_gone() {
    let shell = |more: Value| {
        let mut row = json!({"id": "shell", "words": "A shell.", "do": [{"play": "picture:🐚", "as": "shell", "for": 1000}], "while": [{"when": [{"on": "tap", "if": {"thing": "shell"}}], "do": [{"text": "the sea", "for": 500}]}]});
        row.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        row
    };
    let over_by = |row: Value, ms: f64| {
        let mut play = Play::new();
        let run = play.start(row, json!({}));
        play.wait(ms);
        play.over(run).is_some()
    };
    assert!(over_by(shell(json!({})), 1100.0));
    // Something can still happen here: a sale, a tap on the pointer, or somebody who comes back to their number.
    for more in [json!({"while": [{"when": [{"on": "sale"}], "do": [{"tell": "x"}]}]}), json!({"while": [{"when": [{"on": "tap", "if": {"thing": "cursor"}}], "do": [{"tell": "x"}]}]}), json!({"count": {"n": {}}})] {
        assert!(!over_by(shell(more.clone()), 20_000.0), "{more}");
        assert!(over_by(shell(more), 32_000.0));
    }
    assert!(over_by(shell(json!({"count": {"n": {}}, "how": {"line": 1}})), 1100.0), "one in the line lets the next one go");
    let mut play = Play::new();
    play.start(shell(json!({})), json!({}));
    let shell = play.pieces("shell")[0];
    play.wait(900.0);
    play.hear(json!({"on": "tap", "piece": shell}));
    play.wait(300.0);
    assert_eq!((play.words(), play.all("ended").len()), (vec!["the sea"], 0));
    play.wait(400.0);
    assert_eq!(play.all("ended").len(), 1);
}

#[test]
fn what_went_to_the_front_window_blindly_goes_there_when_it_is_known() {
    let row = |place: &str| json!({"id": "frost", "words": "Frost.", "where": place, "do": [{"play": "picture:❄️", "as": "flake", "for": 5000, "with": {"size": 0.05}}, {"play": "effect:crack", "for": 5000}, {"text": "cold", "for": 5000, "where": "screen"}]});
    let mut play = Play::new();
    play.start(row("front-window"), json!({}));
    let nth = |c: &str| play.said.iter().position(|said| said["c"] == c).unwrap();
    assert!(nth("wants") < nth("show"), "the app can look before the first thing comes");
    assert_eq!(play.last("wants")["front_window"], true);
    play.ask("front_window", json!({"box": null}));
    assert!(play.all("change").is_empty());
    play.ask("front_window", json!({"box": [100, 200, 600, 400]}));
    let moved: Vec<Value> = play.all("change").into_iter().cloned().collect();
    assert_eq!(moved.len(), 2, "not the words, they are somewhere else: {moved:?}");
    for change in &moved {
        assert_eq!(change["at"], json!([400.0, 400.0]), "{change}");
    }
    // Only the first time. Afterwards a window that is moved leaves what lies there.
    play.ask("front_window", json!({"box": [300, 200, 600, 400]}));
    assert_eq!(play.all("change").len(), 2);
    // What starts now is there at once.
    play.start(json!({"id": "two", "words": "Two.", "where": "front-window", "do": [{"play": "picture:❄️", "for": 100, "with": {"size": 0.05}}]}), json!({}));
    assert_eq!(play.last("show")["at"], json!([600.0, 400.0]));
}

/// Something is dropped, a cursor claps: that is a point and no part of the screen, and the ring still has room to spread.
#[test]
fn an_effect_on_a_point_has_the_screen_around_it() {
    let row = |place: &str, with: Value| json!({"id": "ring", "words": "Ring.", "when": [{"on": "drop.landed"}], "where": place, "do": [{"play": "effect:ripple", "for": 900, "with": with}]});
    let whole = json!([0.0, 0.0, 1440.0, 900.0]);
    for (it, at, room) in [(json!([300, 200]), json!([300.0, 200.0]), &whole), (json!([100, 100, 400, 80]), json!([300.0, 140.0]), &json!([100.0, 100.0, 400.0, 80.0]))] {
        let mut play = Play::new();
        play.start(row("it", json!({"place": "it"})), json!({"event": {"on": "drop.landed", "it": it}}));
        assert_eq!((&play.last("show")["at"], &play.last("show")["box"]), (&at, room));
    }
    for place in ["cursor", "icon", "front-window"] {
        let mut play = Play::new();
        play.start(row(place, json!({"place": "middle"})), json!({}));
        assert_eq!(play.last("show")["box"], whole, "{place}");
    }
}

#[test]
fn a_cursors_own_settings() {
    let mut play = Play::new();
    let mut check = |set: Value| {
        let checked = play.core.ask(&json!({"do": "check", "row": row(json!({"do": [{"set": set}]}))})).unwrap();
        (checked["row"]["do"][0]["set"].clone(), checked["problems"].as_array().unwrap().len())
    };
    for good in [
        json!({"cursor.parts": "face"}), json!({"cursor.parts": ["arrow", "name"]}), json!({"cursor.parts": {"Juno": ["face"], "Pax": "arrow"}}),
        json!({"cursor.place": [0.2, 0.9]}), json!({"cursor.place": "corner"}), json!({"cursor.place": null}), json!({"cursor.place": {"Juno": [0, 1], "Pax": null}}),
        json!({"cursor.moves": {"finished": "jump"}}), json!({"cursor.moves": {"Juno": {"finished": "jump", "sale": "press"}}}),
    ] {
        assert_eq!(check(good.clone()), (good.clone(), 0), "{good}");
    }
    for bad in [json!({"cursor.parts": ["arow"]}), json!({"cursor.place": [2, 0.5]}), json!({"cursor.place": "nowhere-at-all"}), json!({"cursor.moves": {"finished": "jmp"}}), json!({"cursor.moves": "jump"}), json!({"cursor.moves": {"finishd": "jump"}})] {
        assert!(check(bad.clone()).1 > 0, "{bad}");
    }
    // It reaches the player as it was written, null too.
    let mut play = Play::new();
    play.start(row(json!({"do": [{"set": {"cursor.place": null}}]})), json!({}));
    let set = play.last("set");
    assert!(set["name"] == "cursor.place" && set["value"].is_null(), "{set}");
}

#[test]
fn the_words_on_the_screen_say_who_it_is() {
    let mut play = Play::with(json!({"me": "me"}));
    let row = json!({"id": "who", "words": "{name} is here.", "who": "together", "people": [1, 4], "count": {"points": {"each": true}, "last": {"start": "=nobody"}},
        "do": [{"text": "{points}", "as": "board", "for": "stay"}, {"text": "{last} had it", "as": "last", "for": "stay"}],
        "while": [{"when": [{"on": "tap"}], "do": [{"count": {"points": "+1", "last": "={name}"}}, {"play": "picture:🎈", "as": "{name}-balloon", "for": "stay"}]}]});
    play.start(row.clone(), json!({"people": ["me", "Juno"], "facts": {"my_name": "Ada"}}));
    assert_eq!(play.last("words")["words"], "Somebody is here.");
    assert_eq!(play.words(), ["Ada 0, Juno 0", "nobody had it"]);
    let board = play.pieces("board")[0];
    play.hear(json!({"on": "tap", "piece": board, "name": "me"}));
    assert!(play.words().contains(&"Ada 1, Juno 0") && play.words().contains(&"Ada had it"), "{:?}", play.words());
    assert_eq!(play.pieces("me-balloon").len(), 1, "what a thing is called stays what it was");
    let mut play = Play::with(json!({"me": "me"}));
    play.start(json!({"id": "hi", "words": "{name} says hi.", "do": [{"text": "{name}", "for": 100}]}), json!({"event": {"name": "me"}}));
    assert_eq!((play.last("words")["words"].as_str(), play.words()), (Some("You says hi."), vec!["You"]), "nobody said what they are called");
}

/// Ducks that are hit with a tap.
fn ducks(more: Value) -> Value {
    let mut row = json!({"id": "ducks", "words": "Ducks.", "do": [{"play": "picture:🦆", "as": "duck", "for": "stay", "with": {"place": [0.5, 0.5], "size": 0.05}}],
        "while": [{"when": [{"on": "tap", "if": {"thing": "duck"}}], "do": [{"text": "quack", "for": 500}]}, {"when": [{"on": "sale"}], "do": [{"text": "sold", "for": 500}]}],
        "ends": [{"on": "unused"}]});
    row.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
    row
}

#[test]
fn a_game_nobody_plays_goes_away_and_one_that_is_played_stays() {
    let mut play = Play::new();
    let run = play.start(ducks(json!({})), json!({}));
    play.minutes(2);
    assert_eq!(play.over(run), None, "two minutes are a short break");
    play.minutes(1);
    assert_eq!(play.over(run), Some("ended"), "three, when the row doesn't say how many");

    let mut play = Play::new();
    let run = play.start(ducks(json!({"ends": [{"on": "unused", "if": {"minutes": [5, null]}}]})), json!({}));
    let duck = play.pieces("duck")[0];
    for _ in 0..3 {
        play.minutes(4);
        play.hear(json!({"on": "tap", "piece": duck}));
    }
    assert_eq!((play.over(run), play.words().len()), (None, 3), "every hit begins the minutes anew");
    // A sale is no hand on it, and neither is a tap somewhere else.
    play.minutes(4);
    play.hear(json!({"on": "sale"}));
    play.hear(json!({"on": "tap"}));
    play.minutes(1);
    assert_eq!(play.over(run), Some("ended"));
}

#[test]
fn a_key_or_a_word_it_waits_for_is_playing_too() {
    let keys = |fits: &str| {
        let mut play = Play::new();
        let row = ducks(json!({"while": [{"when": [{"on": "key", "if": {"key": "space"}}], "do": [{"text": "jump", "for": 500}]}]}));
        let run = play.start(row, json!({}));
        play.minutes(2);
        play.hear(json!({"on": "key", "key": fits}));
        play.minutes(2);
        play.over(run).is_some()
    };
    assert_eq!((keys("space"), keys("k")), (false, true), "any other key is work");
}

#[test]
fn what_is_steered_into_something_is_played_with() {
    let snake = |hand: bool| {
        let mut play = Play::new();
        let along = if hand { json!({"force": "follow", "size": 0.05}) } else { json!({"force": "float", "size": 0.05, "place": [0.5, 0.5]}) };
        let row = json!({"id": "cat", "words": "A cat.", "do": [{"play": "picture:🐈", "as": "cat", "for": "stay", "with": along}, {"play": "picture:🐟", "as": "fish", "for": "stay", "with": {"place": [0.5, 0.5], "size": 0.05, "force": "still"}}],
            "ends": [{"on": "unused", "if": {"minutes": [3, null]}}]});
        let run = play.start(row, json!({}));
        for minute in 0..5 {
            for at in [[200, 200], [720, 450]] {
                if hand && minute < 3 {
                    play.ask("pointer", json!({"at": at}));
                }
                for _ in 0..30 {
                    play.ask("step", json!({"ms": 1000}));
                }
            }
        }
        play.over(run).is_some()
    };
    assert!(!snake(true), "it caught the fish in the third minute, so its three minutes aren't over");
    assert!(snake(false), "things that meet by themselves are nobody's game");

    // A wide paddle at the bottom that follows the pointer, and a ball that never stops.
    let paddle = |hand: bool| {
        let mut play = Play::new();
        play.ask("pointer", json!({"at": [700, 600]}));
        play.ask("step", json!({"ms": 16}));
        let row = json!({"id": "wall", "words": "A ball.", "do": [{"play": "picture:house-brick", "as": "paddle", "for": "stay", "with": {"place": "bottom", "size": 0.5, "force": "follow"}}, {"play": "picture:⚽️", "as": "ball", "for": "stay", "with": {"size": 0.04, "force": "bounce"}}],
            "while": [{"when": [{"on": "touch", "if": {"thing": "ball", "with": "paddle"}}], "do": [{"text": "hit", "for": 500}]}], "ends": [{"on": "unused"}]});
        let run = play.start(row, json!({}));
        for second in 0..300 {
            let at = if hand { 700 + second % 7 * 20 } else { 700 };
            play.ask("pointer", json!({"at": [at, 600]}));
            play.wait(1000.0);
        }
        assert!(play.words().len() > 9, "the ball hit it {} times", play.words().len());
        play.over(run).is_some()
    };
    assert_eq!((paddle(true), paddle(false)), (false, true), "a paddle nobody moves is no game");
}

#[test]
fn each_moment_has_its_own_minutes_and_one_inside_another_shares_them() {
    let mut play = Play::new();
    let (one, two) = (play.start(ducks(json!({})), json!({})), play.start(ducks(json!({"id": "more-ducks"})), json!({})));
    let duck = play.pieces("duck")[1];
    play.minutes(2);
    play.hear(json!({"on": "tap", "piece": duck}));
    play.minutes(1);
    assert_eq!((play.over(one), play.over(two)), (Some("ended"), None));

    // A game with a score of its own in it: whoever plays with the one plays with the other.
    let mut play = Play::new();
    let score = json!({"id": "score", "words": "The score.", "do": [{"text": "0", "for": "stay"}], "ends": [{"on": "unused"}]});
    let mut row = ducks(json!({}));
    row["do"].as_array_mut().unwrap().push(json!({"play": "moment:score", "as": "score"}));
    let run = play.start(row, json!({"inside": {"score": score}}));
    let duck = play.pieces("duck")[0];
    play.minutes(2);
    play.hear(json!({"on": "tap", "piece": duck}));
    play.minutes(2);
    let shown = play.all("show").into_iter().find(|show| show["words"] == "0").unwrap()["piece"].as_u64().unwrap();
    assert!(play.over(run).is_none() && play.here().contains(&shown), "the score stays as long as the game");
    play.minutes(1);
    assert_eq!(play.over(run), Some("ended"));
}

#[test]
fn what_is_done_for_everybody_stands_side_by_side() {
    // Left, right, top and bottom of each one's thing.
    let boxes = |step: Value, many: usize| {
        let people: Vec<String> = (0..many).map(|n| if n == 0 { "Me".into() } else { format!("P{n}") }).collect();
        let mut play = Play::new();
        play.start(json!({"id": "all", "words": "All.", "who": "together", "people": [1, 32], "do": [{"play": "picture:📺", "as": "telly", "for": "stay", "with": {"place": [0.7, 0.4]}}, step]}), json!({"people": people}));
        play.wait(50.0);
        let mine = |show: &&Value| show["thing"].as_str().unwrap().ends_with("-one");
        let number = |of: &Value| of.as_f64().unwrap();
        play.all("show").into_iter().filter(mine).map(|show| {
            let (x, y, wide) = (number(&show["at"][0]), number(&show["at"][1]), number(&show["size"][0]));
            let tall = show["size"][1].as_f64().unwrap_or(wide * 0.62);
            [x - wide / 2.0, x + wide / 2.0, y - tall / 2.0, y + tall / 2.0]
        }).collect::<Vec<[f64; 4]>>()
    };
    let ticket = json!({"text": "ADMIT ONE. {name}.", "as": "{name}-one", "with": {"look": "ticket", "size": 0.34, "place": [0.5, 0.45]}});
    let faces = json!({"play": "face:{name}", "as": "{name}-one", "for": "stay", "with": {"size": 0.045, "place": [0.2, 0.97], "force": "float"}});
    let candles = json!({"play": "picture:🕯️", "as": "{name}-one", "for": "stay", "with": {"size": 0.048, "place": [0.78, 0.8], "force": "grid"}});
    let on_the_telly = json!({"play": "picture:🍿", "as": "{name}-one", "for": "stay", "with": {"size": 0.04, "place": "telly"}});
    let corner = json!({"play": "picture:🎩", "as": "{name}-one", "for": "stay", "with": {"size": 0.1, "place": "top-left"}});
    for (step, name) in [(&ticket, "tickets"), (&faces, "faces"), (&candles, "candles"), (&on_the_telly, "popcorn"), (&corner, "hats")] {
        for many in [1, 2, 3, 5, 12, 32] {
            let all = boxes(step.clone(), many);
            assert_eq!(all.len(), many);
            for (at, [left, right, top, bottom]) in all.iter().enumerate() {
                // One alone stands where its row says, over the edge too when it moves.
                assert!(many == 1 || (*left >= -1.0 && *right <= 1441.0 && *top >= -1.0 && *bottom <= 901.0), "{name}, {at} of {many}: {:?}", all[at]);
                for other in &all[..at] {
                    let apart = other[1] <= left + 1.0 || other[0] >= right - 1.0 || other[3] <= top + 1.0 || other[2] >= bottom - 1.0;
                    assert!(apart, "{name}, {at} of {many} lies on another: {other:?} {:?}", all[at]);
                }
            }
        }
    }
    // Alone it stands where the row says, and two are as big as one, left and right of it.
    let (one, two) = (boxes(ticket.clone(), 1)[0], boxes(ticket, 2));
    let middle = |of: [f64; 4]| (of[0] + of[1]) / 2.0;
    assert!((middle(one) - 720.0).abs() < 1.0 && (one[1] - one[0] - (two[0][1] - two[0][0])).abs() < 1.0, "{one:?} {two:?}");
    assert!(((middle(two[0]) + middle(two[1])) / 2.0 - 720.0).abs() < 1.0 && middle(two[0]) < middle(two[1]), "{two:?}");
    // Somebody's own edge stays theirs.
    let edges = boxes(json!({"play": "picture:❤️", "as": "{name}-one", "for": "stay", "with": {"size": 0.09, "place": "my-edge"}}), 2);
    assert!(edges[0][1] < 300.0 && edges[1][0] > 1140.0, "{edges:?}");
}

#[test]
fn a_mode_says_good_night_to_a_desk_nobody_touched() {
    let mut play = Play::new();
    let mode = json!({"id": "desk", "words": "A desk.", "do": [{"play": "picture:🪴", "for": "stay"}], "while": [{"when": [{"on": "idle", "if": {"minutes": [5, null]}}], "do": [{"text": "zzz", "for": 500}]}], "ends": [{"on": "idle", "if": {"minutes": [60, null]}}]});
    let run = play.start(mode, json!({}));
    for minutes in 1..60 {
        play.minutes(1);
        play.hear(json!({"on": "idle", "minutes": minutes}));
    }
    assert_eq!((play.words(), play.over(run)), (vec!["zzz"], None), "asleep once, not every minute");
    play.hear(json!({"on": "idle", "minutes": 60}));
    assert_eq!(play.over(run), Some("ended"));
}
