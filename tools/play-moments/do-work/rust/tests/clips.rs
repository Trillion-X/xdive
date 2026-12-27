//! A part of a video or a sound, and a video that is heard.
#![cfg(feature = "stage")]

use std::path::PathBuf;

use play_moments::call::Core;
use serde_json::{json, Value};

fn read(path: &str) -> Value {
    let tool = std::env::var("MOMENTS_TOOL").map_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."), PathBuf::from);
    let path = tool.join(path);
    serde_json::from_str(&std::fs::read_to_string(&path).unwrap_or_else(|why| panic!("{path:?}: {why}"))).unwrap()
}

/// A stage with a sound of five seconds, a video of 30 that has its sound beside it, and one that has none.
struct Play {
    core: Core,
    stage: u64,
    said: Vec<Value>,
}

impl Play {
    fn new() -> Play {
        let mut data = json!({});
        for name in ["actions", "effects", "events", "facts", "forces", "lights", "limits", "looks", "materials", "motions", "places", "sentences", "settings", "styles", "pieces/pictures", "pieces/sounds", "pieces/songs", "pieces/lives"] {
            data[name.rsplit('/').next().unwrap()] = read(&format!("read-data/{name}.json"))["rows"].clone();
        }
        data["sounds"]["bell"] = json!({"words": "A bell", "takes": [{"file": "bell.m4a", "ms": 5000}]});
        data["videos"] = json!({
            "laugh": {"words": "The laugh", "file": "own/a.mp4", "own": true, "ms": 30000, "takes": [{"file": "own/a.wav", "ms": 30000}]},
            "quiet": {"words": "No sound", "file": "own/b.mp4", "own": true, "ms": 30000},
        });
        let mut core = Core::new();
        core.ask(&json!({"do": "data", "data": data})).unwrap();
        let answer = core.ask(&json!({"do": "open", "wide": 1440, "tall": 900, "seed": 7, "me": "Me"})).unwrap();
        Play { core, stage: answer["stage"].as_u64().unwrap(), said: Vec::new() }
    }

    fn ask(&mut self, what: &str, more: Value) -> Value {
        let mut ask = json!({"do": what, "stage": self.stage});
        ask.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        let answer = self.core.ask(&ask).unwrap_or_else(|why| panic!("{what}: {why}"));
        self.said.extend(answer["out"].as_array().cloned().unwrap_or_default());
        answer
    }

    fn start(&mut self, steps: Value) -> Value {
        self.ask("start", json!({"row": {"id": "one", "words": "One.", "do": steps}}))
    }

    fn wait(&mut self, ms: u64) {
        for _ in 0..ms / 10 {
            self.ask("step", json!({"ms": 10}));
        }
    }

    fn all(&self, c: &str) -> Vec<&Value> {
        self.said.iter().filter(|said| said["c"] == c).collect()
    }
}

fn check(row: Value) -> Value {
    let mut play = Play::new();
    play.core.ask(&json!({"do": "check", "row": row})).unwrap()
}

fn one(steps: Value) -> Value {
    json!({"id": "one", "words": "One.", "do": steps})
}

#[test]
fn a_part_is_kept_and_nonsense_is_said() {
    let kept = |cut: Value| {
        let checked = check(one(json!([{"play": "video:laugh", "with": {"cut": cut}}])));
        (checked["row"]["do"][0]["with"]["cut"].clone(), checked["problems"].as_array().unwrap().len())
    };
    assert_eq!(kept(json!([8000, 21000])), (json!([8000, 21000]), 0));
    assert_eq!(kept(json!([8000, null])), (json!([8000, null]), 0));
    assert_eq!(kept(json!(["8000", "21000"])), (json!([8000, 21000]), 0));
    for nonsense in [json!([21000, 8000]), json!([8000, 8000]), json!(8000), json!([1, 2, 3]), json!("from the start")] {
        let (cut, problems) = kept(nonsense.clone());
        assert!(cut.is_null() && problems > 0, "{nonsense}: {cut}");
    }
}

#[test]
fn a_step_is_as_long_as_its_part() {
    let lasts = |step: Value| check(one(json!([step])))["lasts"].as_f64();
    assert_eq!(lasts(json!({"play": "video:laugh", "with": {"cut": [8000, 21000]}})), Some(13000.0));
    assert_eq!(lasts(json!({"play": "video:laugh", "with": {"cut": [8000, null]}})), Some(22000.0));
    assert_eq!(lasts(json!({"play": "video:laugh", "with": {"cut": [8000, 90000]}})), Some(22000.0), "no longer than the file");
    assert_eq!(lasts(json!({"play": "video:laugh", "with": {"cut": [8000, 21000], "speed": 2}})), Some(6500.0));
    assert_eq!(lasts(json!({"play": "sound:bell", "with": {"cut": [1000, 2500]}})), Some(1500.0));
    assert_eq!(lasts(json!({"play": "sound:bell"})), Some(5000.0));
    assert_eq!(lasts(json!({"play": "picture:gold-coin", "with": {"cut": [1000, 2500]}})), Some(4000.0), "a picture has no time of its own");
}

#[test]
fn a_sound_plays_its_part_and_goes_round_inside_it() {
    let mut play = Play::new();
    play.start(json!([{"play": "sound:bell", "with": {"cut": [1000, 2500]}}]));
    let sound = play.all("sound")[0];
    assert_eq!((&sound["cut"], &sound["loop"]), (&json!([1000, 2500]), &json!(false)));

    let mut play = Play::new();
    play.start(json!([{"play": "sound:bell", "for": 4000, "with": {"cut": [1000, 2500]}}]));
    assert_eq!(play.all("sound")[0]["loop"], true);
    play.wait(4100);
    assert_eq!(play.all("hush").len(), 1, "a round is cut short, so it is told");

    let mut play = Play::new();
    play.start(json!([{"play": "sound:bell"}]));
    assert!(play.all("sound")[0].get("cut").is_none(), "as before");
}

#[test]
fn the_sentence_says_which_part() {
    let mut play = Play::new();
    let mut words = |step: Value| {
        let read = play.core.ask(&json!({"do": "read", "row": one(json!([step]))})).unwrap();
        let parts = read["parts"].as_array().unwrap().clone();
        let tap = parts.iter().find(|part| part["kind"] == "part").cloned().unwrap_or_default();
        (tap["words"].as_str().unwrap_or_default().to_string(), tap["at"].clone(), tap["value"].clone())
    };
    assert_eq!(words(json!({"play": "video:laugh", "with": {"cut": [8000, 21000]}})), ("from 0:08 to 0:21".into(), json!("do.0.with.cut"), json!([8000, 21000])));
    assert_eq!(words(json!({"play": "video:laugh", "with": {"cut": [65500, null]}})).0, "from 1:05.5");
}

#[test]
fn a_video_is_called_what_they_call_it() {
    let mut play = Play::new();
    let said = play.core.ask(&json!({"do": "read", "row": one(json!([{"play": "video:laugh"}]))})).unwrap().to_string();
    assert!(said.contains("the video “The laugh”"), "{said}");
}

#[test]
fn a_clip_that_is_cut_is_as_long_as_its_part_and_never_goes_round() {
    let mut play = Play::new();
    play.start(json!([{"play": "video:laugh", "with": {"size": 0.5, "cut": [8000, 21000]}}]));
    assert_eq!((play.all("show")[0]["for"].as_f64(), &play.all("sound")[0]["loop"]), (Some(13000.0), &json!(false)));
}

#[test]
fn a_video_with_its_sound_beside_it_is_heard() {
    let mut play = Play::new();
    let run = play.start(json!([{"play": "video:laugh", "with": {"cut": [8000, 21000], "speed": 1.5, "loud": 0.5}}]))["run"].clone();
    let (show, sound) = (play.all("show")[0].clone(), play.all("sound")[0].clone());
    assert_eq!((&show["for"], &show["with"]["cut"]), (&json!(8666.667), &json!([8000, 21000])));
    assert_eq!((&sound["kind"], &sound["name"], &sound["of"], &sound["run"]), (&json!("video"), &json!("laugh"), &show["piece"], &run));
    assert_eq!((&sound["cut"], &sound["speed"], &sound["loud"], &sound["loop"]), (&json!([8000, 21000]), &json!(1.5), &json!(0.3), &json!(false)));
    play.wait(9000);
    let hushed: Vec<&Value> = play.all("hush").iter().map(|hush| &hush["piece"]).collect();
    assert_eq!(hushed, [&sound["piece"]], "it ends with its picture");
}

#[test]
fn a_stop_and_a_change_take_the_sound_of_a_video_along() {
    let mut play = Play::new();
    play.start(json!([{"play": "video:laugh", "for": "stay"}]));
    assert_eq!(play.all("sound")[0]["loop"], true);
    play.ask("stop", json!({}));
    assert_eq!((play.all("clear").len(), play.all("hush").len()), (1, 1));

    let mut play = Play::new();
    play.start(json!([{"play": "video:laugh", "as": "laughing", "for": 5000}, {"change": "laughing", "at": 100, "with": {"speed": 2}}]));
    play.wait(200);
    assert_eq!(play.all("hush").len(), 1, "it would be out of step");
}

#[test]
fn a_video_nobody_would_hear_asks_for_no_sound() {
    for step in [json!({"play": "video:quiet"}), json!({"play": "video:laugh", "with": {"loud": 0}}), json!({"play": "video:laugh", "with": {"speed": 0}})] {
        let mut play = Play::new();
        play.start(json!([step]));
        assert!(play.all("sound").is_empty(), "{step}");
    }
}

#[test]
fn ten_of_one_video_are_heard_once() {
    let mut play = Play::new();
    play.start(json!([{"play": "video:laugh", "with": {"many": 10}}]));
    assert_eq!((play.all("show").len(), play.all("sound").len()), (10, 1));
}
