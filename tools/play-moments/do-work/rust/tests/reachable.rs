//! Whatever a player has to reach in any game must lie where they can reach it, on the smallest Mac screen too,
//! clear of the menu bar, the Dock and the edges — and Window snake must be winnable (eat 3 apples and grow).

use std::collections::BTreeMap;
use std::path::PathBuf;

use play_moments::call::Core;
use serde_json::{json, Value};

fn tool_root() -> PathBuf {
    std::env::var("MOMENTS_TOOL").map_or_else(|_| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."), PathBuf::from)
}

fn load_data() -> Value {
    let text = std::fs::read_to_string(tool_root().join("built-stored-bytes/data.json")).unwrap();
    serde_json::from_str(&text).unwrap()
}

fn game_ids() -> Vec<String> {
    let text = std::fs::read_to_string(tool_root().join("read-data/packs/games.json")).unwrap();
    let v: Value = serde_json::from_str(&text).unwrap();
    v["rows"].as_object().unwrap().keys().cloned().collect()
}

/// Names of things a game asks the player to tap or touch (excluding words/effects/window/edge).
fn target_names(row: &Value) -> Vec<String> {
    let mut out = Vec::new();
    let triggers = row["while"].as_array().into_iter().flatten().flat_map(|w| w["when"].as_array().into_iter().flatten())
        .chain(row["ends"].as_array().into_iter().flatten());
    for trigger in triggers {
        let on = trigger["on"].as_str().unwrap_or_default();
        let cond = &trigger["if"];
        if matches!(on, "tap" | "hold" | "flick") {
            if let Some(t) = cond["thing"].as_str() {
                out.push(t.to_string());
            }
        } else if on == "touch" {
            for key in ["thing", "with"] {
                match &cond[key] {
                    Value::String(s) => out.push(s.clone()),
                    Value::Array(arr) => for v in arr { if let Some(s) = v.as_str() { out.push(s.to_string()); } }
                    _ => {}
                }
            }
        }
    }
    out.retain(|s| !matches!(s.as_str(), "window" | "edge" | "it" | "other"));
    out.sort();
    out.dedup();
    out
}

#[test]
fn every_reachable_target_in_all_23_games_clears_menu_bar_dock_and_edges() {
    let data = load_data();
    let games = game_ids();
    assert_eq!(games.len(), 23);

    for (wide, tall) in [(1280.0_f64, 720.0_f64), (1440.0, 900.0), (960.0, 600.0)] {
        for id in &games {
            let row = data["moments"][id].clone();
            let targets = target_names(&row);
            if targets.is_empty() {
                continue;
            }
            let mut core = Core::new();
            core.ask(&json!({"do": "data", "data": data})).unwrap();
            let opened = core.ask(&json!({"do": "open", "wide": wide, "tall": tall, "seed": 1, "me": "me"})).unwrap();
            let stage = opened["stage"].as_u64().unwrap();
            let people = if row["people"][0].as_u64().unwrap_or(1) >= 2 { json!(["me", "friend"]) } else { json!(["me"]) };
            let started = core.ask(&json!({"do": "start", "stage": stage, "row": id, "people": people})).unwrap();
            assert!(started["run"].is_u64(), "{id} failed to start: {started}");

            let mut tracked: BTreeMap<u64, (String, [f64; 2], [f64; 2])> = BTreeMap::new();
            let take_out = |out: &Value, tracked: &mut BTreeMap<u64, (String, [f64; 2], [f64; 2])>| {
                for cmd in out.as_array().into_iter().flatten() {
                    match cmd["c"].as_str() {
                        Some("show") => {
                            let kind = cmd["kind"].as_str().unwrap_or("");
                            let thing = cmd["thing"].as_str().unwrap_or("");
                            if kind != "picture" { continue; }
                            let is_target = cmd["taps"] == json!(true)
                                || targets.iter().any(|t| t == thing || t.ends_with(&format!("-{thing}")) || thing.ends_with(t.trim_start_matches("{name}")));
                            if !is_target { continue; }
                            if let (Some(p), Some(at), Some(sz)) = (cmd["piece"].as_u64(), cmd["at"].as_array(), cmd["size"].as_array()) {
                                let w = sz[0].as_f64().unwrap_or(0.0);
                                let h = sz.get(1).and_then(Value::as_f64).unwrap_or(w);
                                tracked.insert(p, (thing.to_string(), [at[0].as_f64().unwrap(), at[1].as_f64().unwrap()], [w, h]));
                            }
                        }
                        Some("leave") => {
                            if let Some(p) = cmd["piece"].as_u64() { tracked.remove(&p); }
                        }
                        Some("clear") => tracked.clear(),
                        _ => {}
                    }
                }
            };
            take_out(&started["out"], &mut tracked);

            let min_x = 20.0;
            let max_x = wide - 20.0;
            let min_y = 36.0;
            let max_y = tall - 72.0;
            let check_bounds = |tracked: &BTreeMap<u64, (String, [f64; 2], [f64; 2])>, at_spawn: bool| {
                for (piece, (name, [x, y], [w, h])) in tracked {
                    if !at_spawn && (name.ends_with("head") || name.ends_with("tail")) { continue; }
                    // Skip pieces that deliberately left via an open edge (e.g. a ball that scored).
                    if *x < -w || *x > wide + w || *y < -h || *y > tall + h { continue; }
                    let side_min = if name.contains("paddle") { 16.0 } else { min_x };
                    let side_max = if name.contains("paddle") { wide - 16.0 } else { max_x };
                    assert!(
                        x - w / 2.0 >= side_min - 1.0 && x + w / 2.0 <= side_max + 1.0 && y - h / 2.0 >= min_y - 1.0 && y + h / 2.0 <= max_y + 1.0,
                        "{id} on {wide}x{tall}: reachable target `{name}` (piece {piece}) at ({x:.1}, {y:.1}) size ({w:.1}x{h:.1}) is outside safe area [{side_min}..{side_max}] x [{min_y}..{max_y}]"
                    );
                }
            };
            check_bounds(&tracked, true);

            // Step 3 seconds (60 steps of 50 ms) and check settled positions.
            for _ in 0..60 {
                let step = core.ask(&json!({"do": "step", "stage": stage, "ms": 50})).unwrap();
                take_out(&step["out"], &mut tracked);
                let frame = core.frame(stage as u32);
                for chunk in frame.chunks_exact(8) {
                    let piece = chunk[0] as u64;
                    if let Some(entry) = tracked.get_mut(&piece) {
                        entry.1 = [f64::from(chunk[1]), f64::from(chunk[2])];
                    }
                }
            }
            check_bounds(&tracked, false);
        }
    }
}

#[test]
fn window_snake_can_eat_three_apples_and_grow_on_smallest_mac() {
    let data = load_data();
    let mut core = Core::new();
    core.ask(&json!({"do": "data", "data": data})).unwrap();
    let (wide, tall) = (1280.0_f64, 720.0_f64);
    let opened = core.ask(&json!({"do": "open", "wide": wide, "tall": tall, "seed": 1, "me": "me"})).unwrap();
    let stage = opened["stage"].as_u64().unwrap();
    let started = core.ask(&json!({"do": "start", "stage": stage, "row": "window-snake", "people": ["me"]})).unwrap();
    assert!(started["run"].is_u64(), "window-snake failed to start: {started}");

    let mut apple_piece = 0_u64;
    let mut apple_at = [wide / 2.0, tall / 2.0];
    let mut crunches = 0_u32;
    let mut tail_pieces = 0_usize;

    let process = |out: &Value, apple_piece: &mut u64, apple_at: &mut [f64; 2], crunches: &mut u32, tail_pieces: &mut usize| {
        for cmd in out.as_array().into_iter().flatten() {
            match cmd["c"].as_str() {
                Some("show") => {
                    if cmd["thing"] == "apple" {
                        *apple_piece = cmd["piece"].as_u64().unwrap_or(0);
                        if let Some(at) = cmd["at"].as_array() {
                            *apple_at = [at[0].as_f64().unwrap(), at[1].as_f64().unwrap()];
                        }
                    }
                    if cmd["thing"] == "tail" { *tail_pieces += 1; }
                }
                Some("change") => {
                    if cmd["piece"].as_u64() == Some(*apple_piece) {
                        if let Some(at) = cmd["at"].as_array() {
                            *apple_at = [at[0].as_f64().unwrap(), at[1].as_f64().unwrap()];
                        }
                    }
                }
                Some("sound") if cmd["name"] == "crunch" => *crunches += 1,
                _ => {}
            }
        }
    };
    process(&started["out"], &mut apple_piece, &mut apple_at, &mut crunches, &mut tail_pieces);
    assert_eq!(tail_pieces, 3);

    // Steer straight toward the current apple position for up to 25 seconds.
    for _ in 0..500 {
        core.ask(&json!({"do": "pointer", "stage": stage, "who": "me", "at": apple_at, "down": false, "keys": []})).unwrap();
        let step = core.ask(&json!({"do": "step", "stage": stage, "ms": 50})).unwrap();
        process(&step["out"], &mut apple_piece, &mut apple_at, &mut crunches, &mut tail_pieces);
        let frame = core.frame(stage as u32);
        for chunk in frame.chunks_exact(8) {
            if chunk[0] as u64 == apple_piece {
                apple_at = [f64::from(chunk[1]), f64::from(chunk[2])];
            }
        }
        if crunches >= 3 { break; }
    }

    assert!(crunches >= 3, "snake only ate {crunches} apples (last apple at {apple_at:?})");
    assert!(tail_pieces >= 6, "snake tail should grow from 3 to >= 6, got {tail_pieces}");
    assert!(apple_at[1] <= tall - 72.0, "apple sank into Dock area: {apple_at:?}");
}
