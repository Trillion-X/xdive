//! Nothing that moves along its way is upside down or goes backwards.

use super::*;

const FORCES: [&str; 14] = ["walk", "flee", "path", "round-the-edge", "follow", "magnet", "steer", "train", "orbit", "float", "flock", "bounce", "blow", "tip"];

/// Ten seconds of one force with a few pictures that look `word`, a pointer going round and keys held now and then.
fn watch(force: &str, word: &str, mut each: impl FnMut(Pose, [f32; 2], bool)) {
    let mut world = world();
    world.ground(&[[300.0, 500.0, 400.0, 250.0], [900.0, 330.0, 300.0, 200.0]]);
    for piece in 0..5 {
        let mut body = thing(piece, force, [200.0 + piece as f32 * 230.0, 200.0 + piece as f32 * 90.0]);
        body.ground = Ground::Windows;
        body.size = [60.0, 40.0];
        body.leader = (force == "train" && piece > 0).then(|| piece - 1);
        world.add(body);
        world.looks(piece, word);
    }
    let mut was = [None::<[f32; 2]>; 5];
    for tick in 0..1200u32 {
        let t = tick as f32 / 120.0;
        let keys = if (4.0..6.0).contains(&t) { vec!["ArrowLeft".to_string(), "ArrowUp".to_string()] } else { Vec::new() };
        world.pointer("me", [WIDE / 2.0 + (t * 1.7).cos() * 500.0, TALL / 2.0 + (t * 2.3).sin() * 300.0], &keys);
        world.step();
        for piece in 0..5 {
            let Some(pose) = world.pose(piece) else { continue };
            let p = &world.pieces[&piece];
            let on_edge = p.row.round > 0.0 || p.mode == Mode::Climbing;
            if let Some(before) = was[piece as usize].filter(|_| !p.gone && tick > 2) {
                each(pose, [(p.at[0] - before[0]) * 120.0, (p.at[1] - before[1]) * 120.0], on_edge);
            }
            was[piece as usize] = Some(p.at);
        }
    }
}

fn wrapped(degrees: f32) -> f32 {
    degrees - (degrees / 360.0).round() * 360.0
}

#[test]
fn a_side_view_is_never_upside_down_and_never_goes_backwards() {
    // Falling after a climb or a hop, a walker is still coming upright: that is not going backwards.
    for force in FORCES.into_iter().filter(|force| *force != "tip") {
        for (word, native) in [("right", 1.0f32), ("left", -1.0)] {
            let mut flips = [false; 2];
            watch(force, word, |pose, way, on_edge| {
                let turn = wrapped(pose.turn);
                assert!(on_edge || turn.abs() <= 90.0, "{force}: {word} is {turn} degrees from upright");
                flips[usize::from(pose.flip)] = true;
                let side = if pose.flip { -native } else { native };
                // On an edge, the way it looks runs along the edge. On the level, a lean is not a direction.
                let ahead = if on_edge { [turn.to_radians().cos(), turn.to_radians().sin()] } else { [1.0, 0.0] };
                let against = -side * (way[0] * ahead[0] + way[1] * ahead[1]);
                let speed = way[0].hypot(way[1]);
                let falls = force == "walk" || force == "flee";
                assert!(falls || against <= (speed * 0.12).max(8.0), "{force}: {word} goes backwards at {against} of {speed}, turned {turn}");
            });
            assert!(flips[0] || flips[1], "{force}: nothing was seen");
        }
    }
}

#[test]
fn a_walker_on_the_level_looks_where_it_goes() {
    for force in ["walk", "flee"] {
        let mut wrong = 0;
        let mut seen = 0;
        watch(force, "right", |pose, way, _| {
            if way[0].abs() > 30.0 && way[1].abs() < 1.0 && wrapped(pose.turn).abs() < 20.0 {
                seen += 1;
                wrong += u32::from((way[0] < 0.0) != pose.flip);
            }
        });
        assert!(seen > 200 && wrong == 0, "{force}: {wrong} of {seen}");
    }
}

#[test]
fn a_face_only_leans_and_is_never_mirrored() {
    for force in FORCES.into_iter().filter(|force| !matches!(*force, "tip" | "walk" | "flee" | "round-the-edge")) {
        watch(force, "front", |pose, _, _| {
            assert!(!pose.flip && wrapped(pose.turn).abs() <= 35.01, "{force}: {}", pose.turn);
        });
    }
}

#[test]
fn a_nose_leads() {
    for force in ["path", "round-the-edge", "steer", "train", "bounce", "orbit"] {
        let (mut off, mut seen) = (0, 0);
        watch(force, "up-right", |pose, way, _| {
            let speed = way[0].hypot(way[1]);
            if speed > 40.0 {
                seen += 1;
                let nose = (pose.turn - 45.0).to_radians();
                off += u32::from((way[0] * nose.cos() + way[1] * nose.sin()) / speed < 0.7);
            }
        });
        assert!(seen > 500 && off * 20 < seen, "{force}: {off} of {seen}");
    }
}

#[test]
fn a_hanging_thing_hangs_from_the_top_and_is_seen_whole() {
    let mut world = world();
    let mut body = thing(1, "swing", [700.0, 20.0]);
    body.size = [100.0, 100.0];
    world.add(body);
    for _ in 0..1200 {
        world.step();
        let pose = pose(&world, 1);
        assert!(pose.at[1] > 50.0, "{}", pose.at[1]);
        // The string runs up its own middle to the top edge, where it is tied.
        let up = pose.turn.to_radians();
        let tied = pose.at[0] + up.sin() * pose.at[1] / up.cos();
        assert!((tied - 700.0).abs() < 2.0, "tied at {tied}");
    }
}

#[test]
fn a_path_starts_on_its_line_and_already_looking_where_it_goes() {
    for (x, word) in [(30.0, "left"), (WIDE - 30.0, "right")] {
        let mut world = world();
        world.add(thing(1, "path", [x, 700.0]));
        world.looks(1, word);
        let born = pose(&world, 1);
        assert!(born.flip, "{word}: it should be mirrored from the first picture");
        world.step();
        let after = pose(&world, 1);
        let leap = (after.at[0] - born.at[0]).hypot(after.at[1] - born.at[1]);
        assert!(after.flip && leap < 4.0, "{word}: {leap} in one step");
    }
}
