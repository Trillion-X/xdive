//! The forces, with the real rows.

mod hands;
mod upright;

use super::*;
use serde_json::Value;

const WIDE: f32 = 1440.0;
const TALL: f32 = 900.0;

fn rows() -> Value {
    serde_json::from_str(include_str!("../../../../read-data/forces.json")).unwrap()
}

fn world() -> World {
    World::new(WIDE, TALL, 7, &rows())
}

fn thing(piece: u32, force: &str, at: [f32; 2]) -> Body {
    Body {
        piece,
        thing: force.to_string(),
        force: force.to_string(),
        at,
        size: [30.0, 30.0],
        shape: Shape::Round,
        speed: 1.0,
        place: [0.0, 0.0, WIDE, TALL],
        ground: Ground::Edge,
        leader: None,
        goal: None,
        who: "me".to_string(),
        front: piece,
        weight: 1.0,
        bounce: 0.3,
        open: Vec::new(),
        keep: None,
    }
}

const MIDDLE: [f32; 2] = [WIDE / 2.0, TALL / 2.0];

fn many(world: &mut World, force: &str, count: u32, from: u32, change: impl Fn(&mut Body)) {
    for i in 0..count {
        let mut body = thing(from + i, force, MIDDLE);
        if force == "train" && i > 0 {
            body.leader = Some(from + i - 1);
        }
        change(&mut body);
        world.add(body);
    }
}

fn run(world: &mut World, seconds: f32) -> Vec<Happened> {
    let mut happened = Vec::new();
    for _ in 0..(seconds * 120.0) as u32 {
        world.step();
        happened.extend(world.happened());
    }
    happened
}

fn pose(world: &World, piece: u32) -> Pose {
    world.pose(piece).unwrap()
}

#[test]
fn every_row_says_how() {
    for (name, row) in rows()["rows"].as_object().unwrap() {
        let how = row["how"].as_str().unwrap_or_else(|| panic!("{name} has no how"));
        assert!(how == "fixed" || row::Row::read(row).how != row::How::Fixed, "{name}: no code for {how}");
    }
}

#[test]
fn the_same_inputs_give_the_same_bytes() {
    let one = look::scene(&rows(), 6.0);
    assert_eq!(one, look::scene(&rows(), 6.0));
    // The WebAssembly of `test/forces.html` must print this same sum.
    println!("scene {one}");
}

#[test]
fn four_hundred_of_anything_at_speed_four_stay_sane() {
    for (name, row) in rows()["rows"].as_object().unwrap() {
        let mut world = world();
        many(&mut world, name, 400, 0, |b| b.speed = 4.0);
        world.pointer("me", [700.0, 850.0], &[]);
        let happened = run(&mut world, 6.0);
        let holds = row["floor"].as_f64() == Some(1.0);
        for i in 0..400 {
            let p = pose(&world, i);
            assert!(p.at[0].is_finite() && p.at[1].is_finite() && p.turn.is_finite(), "{name} {i}: not a number");
            let left = happened.iter().any(|h| matches!(h, Happened::Leaves(piece, _) if *piece == i));
            if holds && !left {
                assert!(p.at[1] <= TALL, "{name} {i} is through the floor at {}", p.at[1]);
            }
            // Things that rain start above the screen and are still on their way in.
            let coming = p.at[1] < 0.0 && row["how"] == "body";
            let outside = p.at[0] < -40.0 || p.at[0] > WIDE + 40.0 || p.at[1] > TALL + 40.0 || (p.at[1] < -40.0 && !coming);
            let crossing = matches!(row["how"].as_str(), Some("path" | "blow"));
            assert!(!outside || left || crossing, "{name} {i} is gone to {:?} and nobody was told", p.at);
        }
    }
}

#[test]
fn a_heap_of_coins_comes_to_rest_and_then_costs_nothing() {
    let mut world = world();
    many(&mut world, "pile", 400, 0, |b| {
        b.at = [120.0, TALL - 40.0];
        b.place = [0.0, TALL * 0.7, WIDE, TALL * 0.3];
        b.size = [28.0, 28.0];
    });
    let mut lasted = 0.0;
    while world.moving() && lasted < 30.0 {
        run(&mut world, 0.5);
        lasted += 0.5;
    }
    assert!(!world.moving(), "still moving after {lasted} seconds");
    let poses: Vec<Pose> = (0..400).map(|i| pose(&world, i)).collect();
    assert!(poses.iter().all(|p| !p.awake && p.at[1] < TALL && p.at[0] > 0.0));
    let top = poses.iter().map(|p| p.at[1]).fold(TALL, f32::min);
    assert!(TALL - top > 150.0, "a heap, not a carpet: {} high", TALL - top);
    let by_the_wall = poses.iter().filter(|p| p.at[0] < WIDE / 3.0).count();
    let far_off = poses.iter().filter(|p| p.at[0] > WIDE * 2.0 / 3.0).count();
    assert!(by_the_wall > 200 && far_off < 40, "it leans into its corner: {by_the_wall} by the wall, {far_off} far off");
    println!("rest after {lasted} s, {} high", TALL - top);
}

#[test]
fn tipping_pours_a_heap_off_the_screen() {
    let mut world = world();
    many(&mut world, "pile", 150, 0, |_| {});
    run(&mut world, 8.0);
    for i in 0..150 {
        world.change(i, Change { force: Some("tip".to_string()), ..Change::default() });
    }
    let happened = run(&mut world, 8.0);
    let gone = happened.iter().filter(|h| matches!(h, Happened::Leaves(..))).count();
    assert!(gone >= 148, "only {gone} left");
    assert!(!world.moving());
}

#[test]
fn what_stands_on_a_window_goes_where_it_goes() {
    let mut world = world();
    let window = [500.0, 500.0, 500.0, 250.0];
    world.ground(&[window]);
    let mut coin = thing(1, "pile", [750.0, 420.0]);
    coin.ground = Ground::Windows;
    world.add(coin);
    let mut cat = thing(2, "walk", [700.0, 450.0]);
    cat.ground = Ground::Windows;
    world.add(cat);
    run(&mut world, 2.0);
    let coin_y = pose(&world, 1).at[1];
    assert!((coin_y - 485.0).abs() < 3.0, "coin on the window, {coin_y}");
    assert!((pose(&world, 2).at[1] - 485.0).abs() < 3.0, "cat on the window");
    let before = pose(&world, 1).at;
    world.ground(&[[560.0, 540.0, 500.0, 250.0]]);
    world.step();
    let after = pose(&world, 1).at;
    assert!((after[0] - before[0] - 60.0).abs() < 2.0 && (after[1] - before[1] - 40.0).abs() < 2.0, "{before:?} {after:?}");
    world.ground(&[]);
    run(&mut world, 2.0);
    assert!(pose(&world, 1).at[1] > TALL - 20.0, "coin on the floor");
    assert!(pose(&world, 2).at[1] > TALL - 20.0, "cat on the floor");
}

#[test]
fn a_window_that_opens_round_a_thing_does_not_throw_it() {
    let mut world = world();
    many(&mut world, "pile", 30, 0, |b| b.ground = Ground::Windows);
    run(&mut world, 6.0);
    world.ground(&[[0.0, 0.0, WIDE, TALL]]);
    run(&mut world, 1.0);
    assert!((0..30).all(|i| pose(&world, i).at[1] > TALL - 200.0));
}

#[test]
fn following_is_quick_and_never_far_past() {
    let mut world = world();
    let mut body = thing(1, "follow", MIDDLE);
    body.goal = Some(Goal::Pointer("me".to_string()));
    world.add(body);
    world.pointer("me", [1200.0, 450.0], &[]);
    let mut furthest = 0.0f32;
    for i in 0..240 {
        world.step();
        furthest = furthest.max(pose(&world, 1).at[0]);
        if i == 48 {
            assert!(pose(&world, 1).at[0] > 1100.0, "slow: {:?}", pose(&world, 1).at);
        }
    }
    assert!(furthest < 1230.0, "went past to {furthest}");
    assert!(!world.moving(), "at rest when it has arrived");
}

#[test]
fn a_ball_keeps_its_speed_and_never_sticks() {
    let mut world = world();
    world.add(thing(1, "bounce", [20.0, 20.0]));
    many(&mut world, "grid", 40, 10, |b| {
        b.size = [86.0, 30.0];
        b.shape = Shape::Box;
        b.at = [WIDE / 2.0, 80.0];
        b.thing = "brick".to_string();
    });
    let mut last = pose(&world, 1).at;
    let mut hits = 0;
    for second in 0..40 {
        hits += run(&mut world, 1.0).iter().filter(|h| matches!(h, Happened::Touch(1, other) if *other >= 10 && *other < 100)).count();
        let now = pose(&world, 1);
        assert!((num::long(now.speed) - 520.0).abs() < 1.0, "speed {}", num::long(now.speed));
        assert!(num::long(num::minus(now.at, last)) > 5.0, "stuck at {:?} in second {second}", now.at);
        assert!(now.speed[0].abs() > 100.0 && now.speed[1].abs() > 100.0, "too flat: {:?}", now.speed);
        last = now.at;
    }
    assert!(hits > 0, "it never found a brick");
    world.change(1, Change { speed: Some(1.5), ..Change::default() });
    world.step();
    assert!((num::long(pose(&world, 1).speed) - 780.0).abs() < 1.0);
}

#[test]
fn a_ball_flies_out_through_an_open_edge_past_the_paddle() {
    let mut world = world();
    let mut paddle = thing(2, "follow", [WIDE / 2.0, TALL - 20.0]);
    paddle.size = [170.0, 24.0];
    paddle.shape = Shape::Box;
    paddle.goal = Some(Goal::Pointer("me".to_string()));
    world.add(paddle);
    world.pointer("me", [100.0, 100.0], &[]);
    let mut ball = thing(1, "bounce", [900.0, 300.0]);
    ball.open = vec![Edge::Bottom];
    world.add(ball);
    let happened = run(&mut world, 12.0);
    assert!(happened.contains(&Happened::Leaves(1, Edge::Bottom)), "{happened:?}");
    assert!((pose(&world, 2).at[1] - (TALL - 20.0)).abs() < 0.5, "the paddle keeps to its edge");
}

#[test]
fn a_line_goes_the_way_its_head_went() {
    let mut world = world();
    let mut head = thing(1, "steer", [300.0, 450.0]);
    head.thing = "head".to_string();
    world.add(head);
    many(&mut world, "train", 5, 2, |b| {
        b.at = [300.0, 450.0];
        b.leader = Some(b.piece - 1);
    });
    let mut way = Vec::new();
    for tick in 0..720 {
        let key = ["right", "up", "left", "down"][tick / 180];
        world.pointer("me", [0.0, 0.0], &[key.to_string()]);
        world.step();
        way.push(pose(&world, 1).at);
        for h in world.happened() {
            assert!(!matches!(h, Happened::Touch(a, b) if a < 10 && b < 10), "the line bit itself: {h:?}");
        }
    }
    let last = pose(&world, 6).at;
    let off = way.iter().map(|at| num::long(num::minus(*at, last))).fold(f32::MAX, f32::min);
    assert!(off < 6.0, "the last is {off} beside the way");
    let apart = num::long(num::minus(pose(&world, 5).at, last));
    assert!(apart > 20.0 && apart < 32.0, "{apart} apart");
}

#[test]
fn a_troop_with_no_place_named_starts_on_its_feet() {
    let mut world = world();
    world.ground(&[[300.0, 600.0, 350.0, 280.0]]);
    many(&mut world, "walk", 9, 0, |b| b.ground = Ground::Windows);
    for i in 0..9 {
        let y = pose(&world, i).at[1];
        assert!((y - (TALL - 15.0)).abs() < 1.0 || (y - 585.0).abs() < 1.0, "{i} starts in the air at {y}");
    }
}

#[test]
fn walkers_stay_on_their_feet() {
    let mut world = world();
    let windows = [[300.0, 600.0, 350.0, 280.0], [800.0, 420.0, 400.0, 200.0]];
    world.ground(&windows);
    many(&mut world, "walk", 12, 0, |b| {
        b.ground = Ground::Windows;
        b.size = [40.0, 40.0];
    });
    let mut highest = TALL;
    let mut climbed = false;
    for _ in 0..90 * 120 {
        world.step();
        for i in 0..12 {
            let p = pose(&world, i);
            assert!(p.at[0] >= 19.0 && p.at[0] <= WIDE - 19.0 && p.at[1] <= TALL, "{:?}", p.at);
            highest = highest.min(p.at[1]);
            climbed |= p.turn.abs() > 80.0;
        }
    }
    assert!(highest < 410.0, "nobody got up, {highest}");
    assert!(climbed, "nobody climbed");
}

#[test]
fn fear_runs_away() {
    let mut world = world();
    world.add(thing(1, "flee", [700.0, TALL - 15.0]));
    run(&mut world, 1.0);
    let x = pose(&world, 1).at[0];
    world.pointer("me", [x - 40.0, TALL - 20.0], &[]);
    run(&mut world, 0.5);
    assert!(pose(&world, 1).at[0] > x + 90.0, "{x} to {}", pose(&world, 1).at[0]);
}

#[test]
fn rubbish_does_no_harm() {
    let mut world = World::new(f32::NAN, -4.0, 0, &Value::Null);
    let mut bad = thing(1, "no-such-force", [f32::NAN, f32::INFINITY]);
    bad.size = [-1.0, f32::NAN];
    bad.speed = 1e9;
    bad.weight = -3.0;
    world.add(bad);
    world.add(thing(1, "pile", MIDDLE));
    world.ground(&[[f32::NAN, 0.0, 1.0, 1.0], [0.0, 0.0, -1.0, 4.0]]);
    world.pointer("me", [f32::NAN, 0.0], &[]);
    world.change(9, Change::default());
    world.change(1, Change { speed: Some(f32::NAN), size: Some([f32::NAN, 0.0]), ..Change::default() });
    world.size(0.0, 0.0);
    world.remove(9);
    run(&mut world, 1.0);
    let p = pose(&world, 1);
    assert!(p.at[0].is_finite() && p.at[1].is_finite());
    assert!(world.under([f32::NAN, 0.0]).is_none());
}

#[test]
fn paper_swoops_and_stays_near_where_it_was_dropped() {
    let mut world = world();
    many(&mut world, "fall", 8, 0, |b| {
        b.at = [700.0, 100.0];
        b.weight = 0.15;
        b.shape = Shape::Box;
    });
    many(&mut world, "fall", 1, 8, |b| {
        b.at = [700.0, 100.0];
        b.weight = 1.5;
        b.thing = "coin".to_string();
    });
    let (mut turns, mut way, mut coin_gone) = (0, [0.0f32; 8], 0.0);
    for tick in 0..1200 {
        world.step();
        if coin_gone == 0.0 && world.happened().iter().any(|h| matches!(h, Happened::Leaves(8, _))) {
            coin_gone = tick as f32 / 120.0;
        }
        for i in 0..8 {
            let p = pose(&world, i);
            if !p.awake {
                continue;
            }
            assert!(p.at[0] > 300.0 && p.at[0] < 1100.0, "paper drifted to {}", p.at[0]);
            if p.speed[0].abs() > 20.0 {
                turns += u32::from(way[i as usize] * p.speed[0] < 0.0);
                way[i as usize] = p.speed[0];
            }
        }
    }
    assert!(turns >= 16, "it turned back only {turns} times");
    assert!(coin_gone > 0.3 && coin_gone < 1.6, "a coin takes {coin_gone} s");
}

#[test]
fn taking_things_away_between_steps_breaks_nothing() {
    let mut world = world();
    world.ground(&[[500.0, 500.0, 400.0, 250.0]]);
    many(&mut world, "pile", 40, 0, |b| {
        b.at = [700.0, 300.0];
        b.ground = Ground::Windows;
    });
    run(&mut world, 2.0);
    for i in 0..40 {
        // Removed, and the windows asked about at once, before any step.
        if i % 2 == 0 {
            world.remove(i);
        } else {
            world.change(i, Change { force: Some("still".to_string()), ..Change::default() });
        }
        world.ground(&[[500.0 + i as f32, 500.0, 400.0, 250.0]]);
    }
    run(&mut world, 1.0);
}

#[test]
fn round_the_edge_goes_along_all_four_and_takes_the_time_given() {
    let mut world = world();
    many(&mut world, "round-the-edge", 3, 0, |_| {});
    for i in 0..3 {
        world.change(i, Change { takes: Some(8000.0), ..Change::default() });
    }
    let mut seen = [false; 4];
    let start = pose(&world, 0).at;
    let mut arrived = 0.0;
    for tick in 1..=1200 {
        world.step();
        let p = pose(&world, 0);
        seen[0] |= p.at[1] < 16.0 && p.at[0] > 200.0;
        seen[1] |= p.at[0] > WIDE - 16.0 && p.at[1] > 200.0;
        seen[2] |= p.at[1] > TALL - 16.0;
        seen[3] |= p.at[0] < 16.0 && p.at[1] < TALL - 200.0;
        for h in world.happened() {
            assert!(!matches!(h, Happened::Leaves(..)));
            if h == Happened::Arrives(0) {
                arrived = tick as f32 / 120.0;
                assert!(num::long(num::minus(p.at, start)) < 5.0, "back where it began, {:?} {start:?}", p.at);
            }
        }
    }
    assert_eq!(seen, [true; 4]);
    assert!((arrived - 8.0).abs() < 0.05, "{arrived}");
}

#[test]
fn a_path_with_a_time_takes_that_long() {
    let mut world = world();
    world.add(thing(1, "path", [WIDE / 2.0, 300.0]));
    world.change(1, Change { takes: Some(2000.0), ..Change::default() });
    let happened = run(&mut world, 1.9);
    assert!(happened.is_empty(), "{happened:?}");
    let happened = run(&mut world, 0.2);
    assert!(happened.contains(&Happened::Arrives(1)) && happened.iter().any(|h| matches!(h, Happened::Leaves(1, _))), "{happened:?}");
    let mut card = thing(2, "path", [100.0, 800.0]);
    card.goal = Some(Goal::Point([1200.0, 500.0]));
    world.add(card);
    world.change(2, Change { takes: Some(3000.0), ..Change::default() });
    assert!(run(&mut world, 2.9).is_empty());
    assert!(run(&mut world, 0.2).contains(&Happened::Arrives(2)));
    assert!(num::long(num::minus(pose(&world, 2).at, [1200.0, 500.0])) < 2.0);
    world.change(2, Change { goal: Some(Goal::Point([200.0, 100.0])), takes: Some(1000.0), ..Change::default() });
    run(&mut world, 1.2);
    assert!(num::long(num::minus(pose(&world, 2).at, [200.0, 100.0])) < 2.0, "{:?}", pose(&world, 2).at);
}

const THREE_WINDOWS: [[f32; 4]; 3] = [[120.0, 250.0, 420.0, 300.0], [640.0, 480.0, 380.0, 260.0], [1080.0, 330.0, 280.0, 320.0]];

#[test]
fn snow_lies_on_the_windows_and_comes_off_one_that_moves() {
    let mut world = world();
    world.ground(&THREE_WINDOWS);
    many(&mut world, "settle", 300, 0, |b| {
        b.size = [17.0, 17.0];
        b.weight = 0.6;
        b.ground = Ground::Windows;
        b.speed = 0.6;
    });
    let mut lasted = 0.0;
    while world.moving() && lasted < 40.0 {
        run(&mut world, 0.5);
        lasted += 0.5;
    }
    assert!(!world.moving(), "snow still moving after {lasted} s");
    let on = |world: &World, window: [f32; 4]| {
        let top = |p: Pose| p.at[0] >= window[0] - 9.0 && p.at[0] <= window[0] + window[2] + 9.0 && p.at[1] < window[1] && p.at[1] > window[1] - 60.0;
        (0..300).filter(|i| top(pose(world, *i))).count()
    };
    let lying: Vec<usize> = THREE_WINDOWS.iter().map(|w| on(&world, *w)).collect();
    println!("snow rests after {lasted} s, on the windows: {lying:?}");
    assert!(lying.iter().all(|n| *n > 25), "{lying:?}");
    let mut moved = THREE_WINDOWS;
    moved[0] = [180.0, 290.0, 420.0, 300.0];
    world.ground(&moved);
    run(&mut world, 0.3);
    assert!((0..300).filter(|i| pose(&world, *i).awake).count() >= lying[0] / 2, "it comes off");
    assert_eq!(on(&world, THREE_WINDOWS[1]), lying[1], "the others lie still");
}

/// Not a test of right or wrong: `cargo test --release forces -- --ignored --nocapture` prints what a step costs.
#[test]
#[ignore]
fn what_a_step_costs() {
    let time = |name: &str, world: &mut World, steps: u32| {
        let start = std::time::Instant::now();
        let mut worst = 0.0f64;
        for _ in 0..steps {
            let one = std::time::Instant::now();
            world.step();
            worst = worst.max(one.elapsed().as_secs_f64() * 1000.0);
        }
        println!("{name}: {:.3} ms a step, worst {worst:.3} ms", start.elapsed().as_secs_f64() * 1000.0 / f64::from(steps));
    };
    let mut falling = world();
    many(&mut falling, "pile", 400, 0, |_| {});
    time("400 coins falling and piling", &mut falling, 360);
    for _ in 0..40 {
        run(&mut falling, 0.5);
    }
    println!("still moving: {}", falling.moving());
    time("400 coins at rest", &mut falling, 1200);
    let mut flock = world();
    many(&mut flock, "flock", 400, 0, |_| {});
    run(&mut flock, 2.0);
    time("400 in a flock", &mut flock, 600);
}
