//! How long one call takes in a small and a full room. Run it with: cargo test --release --test speed -- --ignored --nocapture
mod common;
use common::*;
use serde_json::json;
use std::time::{Duration, Instant};
use xdive_room::{Room, Words};

fn full(size: usize) -> Room {
    let mut room = room_with(None, json!({ "operations": 1_000_000 }));
    done(op(&mut room, "host-mac", "invite", json!({ "id": "link", "who": null, "with": null, "see": true, "say": true, "room": ["offer"], "until": null }), 0));
    for i in 1..size {
        let who = format!("p{i}");
        done(room.join(&who, &who, json!({ "name": who }).into(), Some("link"), 0));
    }
    for i in 0..size {
        let device = if i == 0 { "host-mac".into() } else { format!("p{i}") };
        offer(&mut room, &device, &format!("t{i}"), true, true);
    }
    room
}

/// The middle time and the longest of many tries, each on a room set up the same way.
fn time(room: &Room, tries: usize, mut call: impl FnMut(&mut Room)) -> (Duration, Duration) {
    let mut times: Vec<Duration> = (0..tries)
        .map(|_| {
            let mut room = room.clone();
            let start = Instant::now();
            call(&mut room);
            start.elapsed()
        })
        .collect();
    times.sort();
    (times[tries / 2], times[tries - 1])
}

#[test]
#[ignore = "a measurement, not a rule"]
fn how_long_one_call_takes() {
    for size in [10, 100, 1000] {
        let room = full(size);
        let cursor = time(&room, 50, |room| drop(done(room.hear("p1", message(Some("t0"), "cursor", json!([0.5, 0.5])), 5000))));
        let join = time(&room, 50, |room| drop(done(room.join("new", "new", Words::default(), Some("link"), 5000))));
        let yes = time(&room, 50, |room| drop(done(yes(room, "host-mac", "p1", "t0", "click", None, 5000))));
        println!("{size} people, {size} things: cursor {cursor:?}, join {join:?}, yes {yes:?}");
    }
}
