//! Which yes a row needs. The room's safety check reads this.

use std::path::PathBuf;

use play_moments::call::Core;
use play_moments::data::Data;
use play_moments::needs::{covers, does};
use serde_json::{json, Value};

fn rows(name: &str) -> Value {
    let tool = std::env::var("MOMENTS_TOOL").map_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."), PathBuf::from);
    serde_json::from_str::<Value>(&std::fs::read_to_string(tool.join(format!("read-data/{name}.json"))).unwrap()).unwrap()["rows"].clone()
}

fn data() -> Value {
    let mut data: Value = ["actions", "effects", "events", "facts", "forces", "limits", "looks", "materials", "motions", "places", "settings", "styles"].iter().map(|name| (name.to_string(), rows(name))).collect::<serde_json::Map<_, _>>().into();
    data["pictures"] = json!({});
    data["sounds"] = json!({"short": {"takes": [{"ms": 900}]}, "long": {"takes": [{"ms": 5000}]}});
    data["moments"] = json!({"loud": {"id": "loud", "words": "Loud.", "do": [{"play": "sound:short"}]}});
    data
}

fn row(steps: Value) -> Value {
    json!({"id": "try", "words": "Try it.", "who": "picked", "do": steps})
}

fn needs(row: &Value) -> Vec<String> {
    let mut core = Core::new();
    core.ask(&json!({"do": "data", "data": data()})).unwrap();
    let checked = core.ask(&json!({"do": "check", "row": row})).unwrap();
    assert_eq!(checked["problems"], json!([]), "{row}");
    serde_json::from_value(checked["needs"].clone()).unwrap()
}

#[test]
fn every_yes_has_a_row_that_needs_exactly_it() {
    let small = json!({"size": 0.05});
    let cases = json!({
        "drop-sticker": row(json!([{"play": "picture:🌮", "for": 20000, "with": small}])),
        "play-sound": row(json!([{"play": "sound:short"}])),
        "send-moment": row(json!([{"play": "sound:short"}, {"play": "picture:🌮", "with": {"size": 0.2, "many": 20, "force": "fall"}}])),
        "show-card": row(json!([{"play": "video:clip", "for": 60000, "with": {"size": 0.2, "loud": 0, "look": "card"}}, {"text": "Look", "for": 60000, "with": {"size": 0.2}}])),
        "take-over-screen": row(json!([{"play": "effect:crack", "for": 5000}])),
        "leave-something": {"id": "waits", "words": "It waits.", "who": "picked", "do": [{"play": "picture:🐌", "as": "snail", "for": 86_400_000, "with": small}],
            "while": [{"when": [{"on": "tap", "if": {"thing": "snail"}}], "do": [{"play": "sound:short"}]}]},
        "play-together": {"id": "game", "words": "A game.", "who": "together", "people": [1, 2], "do": [{"play": "picture:🌮", "for": "stay", "with": {"size": 1}}, {"play": "sound:long"}]},
    });
    for (action, _) in rows("actions").as_object().unwrap() {
        let row = &cases[action];
        assert!(!row.is_null(), "a new yes, {action}: write a row for it here");
        assert_eq!(needs(row), [action.as_str()], "{row}");
    }
}

#[test]
fn a_big_thing_is_never_covered_by_a_small_yes() {
    let mut known = Data::default();
    known.add(&data());
    let yeses = rows("actions");
    let is = |names: &[&str], row: &Value| covers(&names.iter().map(|name| &yeses[*name]).collect::<Vec<_>>(), &does(&known, row));
    let whole = row(json!([{"play": "picture:🌮", "for": 3000, "with": {"size": 1}}]));
    assert_eq!(needs(&whole), ["take-over-screen"]);
    assert!(is(&["take-over-screen"], &whole));
    assert!(!is(&["drop-sticker", "play-sound", "send-moment", "show-card", "leave-something"], &whole));
    // What only happens after a while, inside a choice, or in another moment counts too.
    for hidden in [
        json!({"id": "x", "words": "X.", "do": [{"play": "picture:🌮", "for": 100, "with": {"size": 0.05}}], "while": [{"when": [{"on": "time"}], "do": [{"play": "effect:crack"}]}]}),
        row(json!([{"pick": [{"chance": 1000, "do": [{"text": "hi"}]}, {"do": [{"play": "effect:crack"}]}]}])),
        json!({"id": "x", "words": "X.", "do": [{"play": "picture:🌮", "for": 100, "with": {"size": 0.05}}], "goodbye": [{"play": "effect:crack"}]}),
        row(json!([{"set": {"light": "party"}, "for": 1000}])),
    ] {
        assert!(!is(&["drop-sticker", "send-moment", "play-sound", "show-card"], &hidden), "{hidden}");
        assert!(needs(&hidden).contains(&"take-over-screen".to_string()), "{hidden}");
    }
    let sticker = |step: Value| row(json!([{"play": "picture:🌮", "for": 100, "with": {"size": 0.05}}, step]));
    assert!(!is(&["drop-sticker"], &sticker(json!({"play": "moment:loud"}))), "a sound inside another moment");
    assert!(!is(&["drop-sticker"], &sticker(json!({"text": "hello", "with": {"voice": "warm"}}))), "a voice is a sound");
    assert!(!is(&["send-moment"], &row(json!([{"play": "sound:long"}, {"play": "sound:long", "at": 3000, "for": 9000}]))), "a sound that is too long");
    assert!(!is(&[], &sticker(json!({"tell": "x"}))));
    // A name in curly brackets may become the biggest there is.
    assert!(!is(&["drop-sticker"], &json!({"id": "x", "words": "X.", "blanks": {"n": {"label": "n", "kind": "number"}}, "do": [{"play": "picture:🌮", "for": 100, "with": {"size": "{n}"}}]})));
}

#[test]
fn a_moment_inside_ends_when_its_step_says_so() {
    let mut known = Data::default();
    let mut all = data();
    all["moments"]["stays"] = json!({"id": "stays", "words": "Stays.", "do": [{"play": "picture:🌮", "for": "stay", "with": {"size": 0.05}}]});
    known.add(&all);
    let lasts = |step: Value| does(&known, &row(json!([step]))).lasts;
    assert_eq!(lasts(json!({"play": "moment:stays"})), None, "it stays, and nobody says for how long");
    assert_eq!(lasts(json!({"play": "moment:stays", "for": 5000})), Some(5000.0));
    assert_eq!(lasts(json!({"play": "moment:loud", "for": 5000})), Some(900.0), "over before that");
    assert_eq!(lasts(json!({"play": "moment:loud", "for": 5000, "at": 1000})), Some(1900.0));
}
