//! A small door of its own for `test/forces.html`, which draws the forces as circles and boxes, and the one busy
//! scene that must come out the same, byte for byte, natively and in WebAssembly. Not part of the core.

use std::cell::RefCell;

use serde_json::Value;

use super::*;

fn pair(v: &Value, left_out: [f32; 2]) -> [f32; 2] {
    let at = |i: usize| v.get(i).and_then(Value::as_f64).map_or(left_out[i], |v| v as f32);
    [at(0), at(1)]
}

fn number(v: &Value, name: &str, left_out: f32) -> f32 {
    v.get(name).and_then(Value::as_f64).map_or(left_out, |v| v as f32)
}

fn four(v: &Value, left_out: [f32; 4]) -> [f32; 4] {
    std::array::from_fn(|i| v.get(i).and_then(Value::as_f64).map_or(left_out[i], |v| v as f32))
}

fn goal_of(v: &Value) -> Option<Goal> {
    if let Some(who) = v.get("pointer").and_then(Value::as_str) {
        Some(Goal::Pointer(who.to_string()))
    } else if let Some(piece) = v.get("piece").and_then(Value::as_u64) {
        Some(Goal::Piece(piece as u32))
    } else {
        v.get("point").map(|p| Goal::Point(pair(p, [0.0, 0.0])))
    }
}

fn keys(v: &Value) -> Vec<String> {
    v.as_array().into_iter().flatten().filter_map(Value::as_str).map(str::to_string).collect()
}

fn body(world: &World, v: &Value) -> Body {
    let word = |name: &str| v.get(name).and_then(Value::as_str).unwrap_or("");
    let piece = number(v, "piece", 0.0) as u32;
    Body {
        piece,
        thing: if word("thing").is_empty() { word("force").to_string() } else { word("thing").to_string() },
        force: word("force").to_string(),
        at: pair(&v["at"], [world.wide / 2.0, world.tall / 2.0]),
        size: pair(&v["size"], [30.0, 30.0]),
        shape: if word("shape") == "box" { Shape::Box } else { Shape::Round },
        speed: number(v, "speed", 1.0),
        place: four(&v["place"], [0.0, 0.0, world.wide, world.tall]),
        ground: match word("ground") {
            "windows" => Ground::Windows,
            "none" => Ground::None,
            _ => Ground::Edge,
        },
        leader: v.get("leader").and_then(Value::as_u64).map(|v| v as u32),
        goal: goal_of(&v["goal"]),
        who: "me".to_string(),
        front: piece,
        weight: number(v, "weight", 1.0),
        bounce: number(v, "bounce", 0.3),
        open: v["open"].as_array().into_iter().flatten().filter_map(|edge| match edge.as_str()? {
            "left" => Some(Edge::Left),
            "right" => Some(Edge::Right),
            "top" => Some(Edge::Top),
            "bottom" => Some(Edge::Bottom),
            _ => None,
        }).collect(),
        keep: None,
    }
}

/// One instruction of the page.
fn tell(world: &mut World, v: &Value) {
    let piece = number(v, "piece", 0.0) as u32;
    let boxes = || v["boxes"].as_array().into_iter().flatten().map(|b| four(b, [0.0; 4])).collect::<Vec<_>>();
    match v["do"].as_str().unwrap_or("") {
        "add" => {
            let body = body(world, v);
            world.add(body);
            world.looks(piece, v["looks"].as_str().unwrap_or(""));
        }
        "change" => world.change(
            piece,
            Change {
                force: v.get("force").and_then(Value::as_str).map(str::to_string),
                at: v.get("at").map(|at| pair(at, [0.0, 0.0])),
                size: v.get("size").map(|size| pair(size, [30.0, 30.0])),
                speed: v.get("speed").and_then(Value::as_f64).map(|v| v as f32),
                goal: goal_of(&v["goal"]),
                takes: v.get("takes").and_then(Value::as_f64).map(|v| v as f32),
            },
        ),
        "remove" => world.remove(piece),
        "push" => world.push(piece, pair(&v["way"], [0.0, 0.0])),
        "carry" => world.carry(piece, pair(&v["at"], [0.0, 0.0])),
        "pointer" => world.pointer(v["who"].as_str().unwrap_or("me"), pair(&v["at"], [0.0, 0.0]), &keys(&v["keys"])),
        "ground" => world.ground(&boxes()),
        _ => {}
    }
}

fn mix(hash: &mut u64, word: u32) {
    for byte in word.to_le_bytes() {
        *hash = (*hash ^ u64::from(byte)).wrapping_mul(0x100_0000_01b3);
    }
}

/// Every force at once, with a pointer moving, keys held, a window dragged about and a heap tipped out. The answer
/// is a sum of every byte of every pose along the way.
pub fn scene(rows: &Value, seconds: f32) -> u64 {
    let mut world = World::new(1440.0, 900.0, 7, rows);
    let names: Vec<String> = rows["rows"].as_object().into_iter().flatten().map(|(name, _)| name.clone()).collect();
    let mut id = 0u32;
    for name in &names {
        for i in 0..8u32 {
            let mut one = body(&world, &serde_json::json!({ "piece": id, "force": name, "ground": "windows" }));
            one.leader = (name == "train" && i > 0).then(|| id - 1);
            world.add(one);
            id += 1;
        }
    }
    let mut hash = 0xcbf2_9ce4_8422_2325u64;
    for tick in 0..(seconds * 120.0) as u32 {
        let t = tick as f32 / 120.0;
        if tick % 12 == 0 {
            let x = 300.0 + (t * 60.0) % 500.0;
            world.ground(&[[x, 500.0, 400.0, 250.0], [900.0, 330.0, 300.0, 200.0]]);
            let held = if t > 2.0 { vec!["ArrowUp".to_string()] } else { Vec::new() };
            world.pointer("me", [200.0 + t * 90.0, 600.0], &held);
        }
        if tick == 480 {
            for piece in 0..id {
                if world.pieces.get(&piece).is_some_and(|p| p.body.force == "pile") {
                    world.change(piece, Change { force: Some("tip".to_string()), ..Change::default() });
                }
            }
        }
        world.step();
        for happened in world.happened() {
            mix(&mut hash, match happened {
                Happened::Touch(a, b) => a.wrapping_mul(31) ^ b,
                Happened::Lands(a) => 1_000_000 + a,
                Happened::Leaves(a, edge) => 2_000_000 + a * 4 + edge as u32,
                Happened::Arrives(a) => 3_000_000 + a,
            });
        }
        if tick % 6 == 0 {
            for pose in (0..id).filter_map(|i| world.pose(i)) {
                for v in [pose.at[0], pose.at[1], pose.turn, pose.speed[0], pose.speed[1]] {
                    mix(&mut hash, v.to_bits());
                }
            }
        }
    }
    hash
}

struct Door {
    world: Option<World>,
    rows: Value,
    text: Vec<u8>,
    frame: Vec<f32>,
}

thread_local! {
    static DOOR: RefCell<Door> = const { RefCell::new(Door { world: None, rows: Value::Null, text: Vec::new(), frame: Vec::new() }) };
}

/// Room for `length` bytes of text from the page.
#[no_mangle]
pub extern "C" fn look_room(length: usize) -> *mut u8 {
    DOOR.with_borrow_mut(|door| {
        door.text = vec![0; length];
        door.text.as_mut_ptr()
    })
}

#[no_mangle]
pub extern "C" fn look_open(wide: f32, tall: f32, seed: u32) {
    DOOR.with_borrow_mut(|door| {
        door.rows = serde_json::from_slice(&door.text).unwrap_or(Value::Null);
        door.world = Some(World::new(wide, tall, u64::from(seed), &door.rows));
    });
}

/// The text is a list of instructions.
#[no_mangle]
pub extern "C" fn look_tell() {
    DOOR.with_borrow_mut(|door| {
        let list: Value = serde_json::from_slice(&door.text).unwrap_or(Value::Null);
        if let Some(world) = door.world.as_mut() {
            list.as_array().into_iter().flatten().for_each(|v| tell(world, v));
        }
    });
}

#[no_mangle]
pub extern "C" fn look_step(steps: u32) {
    DOOR.with_borrow_mut(|door| {
        if let Some(world) = door.world.as_mut() {
            for _ in 0..steps {
                world.step();
                world.happened();
            }
        }
    });
}

/// Eight numbers for each thing: piece, x, y, turn, wide, tall, awake, box. Gives how many things.
#[no_mangle]
pub extern "C" fn look_count() -> usize {
    DOOR.with_borrow_mut(|door| {
        let Door { world, frame, .. } = door;
        frame.clear();
        for (&id, p) in world.iter().flat_map(|w| &w.pieces) {
            let flag = |yes: bool| if yes { 1.0 } else { 0.0 };
            // The last number: 1 for a box, and 2 more when the picture is to be mirrored.
            let shape = flag(p.body.shape == Shape::Box) + 2.0 * flag(upright::flip(p));
            frame.extend([id as f32, p.at[0], p.at[1] - p.lift, upright::turn(p), p.body.size[0], p.body.size[1], flag(p.awake && !p.gone), shape]);
        }
        frame.len() / 8
    })
}

#[no_mangle]
pub extern "C" fn look_frame() -> *const f32 {
    DOOR.with_borrow(|door| door.frame.as_ptr())
}

#[no_mangle]
pub extern "C" fn look_scene(seconds: f32) -> u64 {
    DOOR.with_borrow(|door| scene(&door.rows, seconds))
}
