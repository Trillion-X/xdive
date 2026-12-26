//! What a person does to things with a hand: swings, flicks, a hat on a ball, a paddle.

use super::*;

#[test]
fn a_swung_thing_hits_what_it_passes_even_when_it_is_quick() {
    let mut world = world();
    let mut bat = thing(1, "still", [100.0, TALL - 40.0]);
    bat.thing = "bat".to_string();
    bat.size = [24.0, 90.0];
    bat.shape = Shape::Box;
    world.add(bat);
    let mut coin = thing(2, "pile", [700.0, TALL - 20.0]);
    coin.thing = "coin".to_string();
    world.add(coin);
    run(&mut world, 3.0);
    assert!(!world.moving());
    // From one side of the coin to the other in one go: it is never seen lying on it.
    world.carry(1, [1100.0, TALL - 40.0]);
    let happened = run(&mut world, 0.05);
    assert!(happened.iter().filter(|h| matches!(h, Happened::Touch(1, 2) | Happened::Touch(2, 1))).count() == 1, "{happened:?}");
    let p = pose(&world, 2);
    assert!(p.awake && p.speed[0] > 1500.0, "it took the speed of the hand: {:?}", p.speed);
    // The hand keeps still: nothing more is hit.
    assert!(run(&mut world, 0.02).iter().all(|h| !matches!(h, Happened::Touch(..))));
}

#[test]
fn a_ball_takes_the_speed_of_the_hand_and_then_its_own_again() {
    let mut world = world();
    let mut bat = thing(1, "still", [700.0, 700.0]);
    bat.thing = "bat".to_string();
    bat.size = [120.0, 24.0];
    bat.shape = Shape::Box;
    world.add(bat);
    let ball = thing(2, "bounce", [700.0, 450.0]);
    world.add(ball);
    run(&mut world, 0.1);
    let at = pose(&world, 2).at;
    world.carry(1, [at[0], at[1] + 150.0]);
    run(&mut world, 0.1);
    for i in 0..12 {
        world.carry(1, [at[0], at[1] + 150.0 - 25.0 * i as f32]);
        world.step();
        world.step();
    }
    let p = pose(&world, 2);
    assert!(p.speed[1] < 0.0, "sent upwards: {:?}", p.speed);
    assert!(num::long(p.speed) > 700.0, "faster: {}", num::long(p.speed));
    run(&mut world, 5.0);
    assert!((num::long(pose(&world, 2).speed) - 520.0).abs() < 10.0);
}

#[test]
fn what_rides_on_a_thing_never_hits_it() {
    let mut world = world();
    world.add(thing(1, "bounce", [300.0, 300.0]));
    let mut hat = thing(2, "still", [300.0, 290.0]);
    hat.thing = "hat".to_string();
    world.add(hat);
    world.step();
    for _ in 0..1200 {
        let ball = pose(&world, 1).at;
        world.carry(2, [ball[0], ball[1] - 10.0]);
        world.step();
        let speed = num::long(pose(&world, 1).speed);
        assert!((speed - 520.0).abs() < 1.0, "its own hat hit it: {speed}");
        assert!(world.happened().iter().all(|h| !matches!(h, Happened::Touch(1, 2) | Happened::Touch(2, 1))));
    }
}

#[test]
fn a_flick_throws_only_what_has_weight() {
    let mut world = world();
    world.add(thing(1, "pile", [700.0, TALL - 20.0]));
    world.add(thing(2, "grid", [300.0, 300.0]));
    world.add(thing(3, "walk", [900.0, TALL - 15.0]));
    run(&mut world, 3.0);
    let (coin, brick, cat) = (pose(&world, 1).at, pose(&world, 2).at, pose(&world, 3).at);
    for i in 1..4 {
        world.push(i, [-500.0, -900.0]);
    }
    run(&mut world, 0.25);
    assert!(pose(&world, 1).at[0] < coin[0] - 80.0 && pose(&world, 1).at[1] < coin[1] - 100.0);
    assert!(pose(&world, 3).at[1] < cat[1] - 100.0, "a walker can be thrown");
    assert_eq!(pose(&world, 2).at, brick);
    run(&mut world, 3.0);
    assert!((pose(&world, 3).at[1] - (TALL - 15.0)).abs() < 3.0, "and lands on its feet, {:?}", pose(&world, 3).at);
}

#[test]
fn where_a_ball_lands_on_the_paddle_is_where_it_goes() {
    let mut world = world();
    let mut paddle = thing(2, "follow", [WIDE / 2.0, TALL - 20.0]);
    paddle.size = [220.0, 24.0];
    paddle.shape = Shape::Box;
    paddle.goal = Some(Goal::Pointer("me".to_string()));
    world.add(paddle);
    world.pointer("me", [WIDE / 2.0, TALL - 20.0], &[]);
    world.add(thing(1, "bounce", [900.0, 300.0]));
    let (mut falling, mut left, mut right) = (false, 0, 0);
    for tick in 0..120 * 120 {
        // Somebody who never misses, and takes it now left, now right of the middle.
        let side = if tick / 600 % 2 == 0 { 70.0 } else { -70.0 };
        world.pointer("me", [pose(&world, 1).at[0] + side, TALL - 20.0], &[]);
        world.step();
        let p = pose(&world, 1);
        let off = p.at[0] - pose(&world, 2).at[0];
        if falling && p.speed[1] < 0.0 && p.at[1] > TALL - 70.0 && p.at[1] < TALL - 30.0 && off.abs() > 25.0 {
            assert_eq!(p.speed[0] > 0.0, off > 0.0, "landed {off} from the middle and left at {:?}", p.speed);
            left += u32::from(off < 0.0);
            right += u32::from(off > 0.0);
        }
        falling = p.speed[1] > 0.0;
    }
    assert!(left > 2 && right > 2, "{left} to the left, {right} to the right");
}
