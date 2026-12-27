//! What hours on a busy stage leave behind: nothing. Counted in bytes, because the memory of a page grows in big pieces and
//! never gets smaller, so it can't tell a busy minute from something that is never given back.
#![cfg(feature = "stage")]

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicIsize, Ordering::Relaxed};

use play_moments::call::Core;
use serde_json::{json, Value};

struct Counts;
static HELD: AtomicIsize = AtomicIsize::new(0);

// SAFETY: every call goes on to the system as it came.
unsafe impl GlobalAlloc for Counts {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        HELD.fetch_add(layout.size() as isize, Relaxed);
        System.alloc(layout)
    }

    unsafe fn dealloc(&self, at: *mut u8, layout: Layout) {
        HELD.fetch_sub(layout.size() as isize, Relaxed);
        System.dealloc(at, layout)
    }
}

#[global_allocator]
static COUNTS: Counts = Counts;

fn read(path: &str) -> String {
    std::fs::read_to_string(format!("{}/../../{path}", env!("CARGO_MANIFEST_DIR"))).unwrap_or_else(|why| panic!("{path}: {why}"))
}

#[test]
fn hours_on_a_busy_stage_leave_nothing_behind() {
    let sixteen: Value = serde_json::from_str(&read("test/rows/sixteen.json")).unwrap();
    let mut core = Core::new();
    assert!(core.call(&format!("{{\"do\":\"data\",\"data\":{}}}", read("built-stored-bytes/data.json"))).contains("true"));
    let mut call = |asked: Value| -> String { core.call(&asked.to_string()) };
    call(json!({"do": "open", "wide": 1440, "tall": 900, "seed": 5, "me": "Me"}));
    let pack = ["cha-ching", "coin-pile", "deadline-boss", "house-rising", "night-mode", "crack-and-mend", "first-arrival"];
    let mut held = Vec::new();
    for second in 0..2 * 3600 {
        if second % 5 == 0 {
            let id = pack[second / 5 % pack.len()];
            let mut row = sixteen["rows"][id].clone();
            row["id"] = json!(id);
            call(json!({"do": "start", "stage": 1, "row": row, "event": {"name": format!("Someone {second}"), "amount": 20 + second % 30, "shown": "$20"}}));
        }
        for word in ["sale", "work.done", "work.step", "notice"] {
            call(json!({"do": "hear", "stage": 1, "event": {"on": word, "id": format!("{word}{second}"), "name": "Pax", "amount": 1}}));
        }
        // Every one of them is somebody new.
        if second % 13 == 0 {
            call(json!({"do": "pointer", "stage": 1, "who": format!("Guest {second}"), "at": [second % 1440, 400], "down": true}));
        }
        for _ in 0..10 {
            call(json!({"do": "step", "stage": 1, "ms": 100}));
        }
        // Everything stops every ten minutes. What is held then is what was left behind.
        if second % 600 == 599 {
            call(json!({"do": "stop", "stage": 1}));
            call(json!({"do": "step", "stage": 1, "ms": 100}));
            held.push(HELD.load(Relaxed));
        }
    }
    println!("held after every ten minutes: {held:?}");
    // By the end of the first hour every list that keeps the last so many is full. The second hour adds nothing.
    let (first, second) = (held[5], held[11]);
    assert!((second - first).abs() < 8192, "{first} bytes after an hour, {second} after two");
}
