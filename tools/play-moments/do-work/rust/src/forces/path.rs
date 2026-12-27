//! Across from one side to the other, to a point, or round and round the edges of the screen.

use super::movers::{arrive, big, goal};
use super::num::{keep, minus, long, sin, Dice, PI};
use super::{Mode, Piece, World, DT};

/// Puts a thing at the start of its way.
pub(super) fn begin(world: &mut World, p: &mut Piece, middle: bool, centred: bool) {
    let [w, h] = p.body.size;
    if p.row.round > 0.0 {
        // Starts where it was asked for, or in the bottom left corner, and the next ones follow behind.
        let [l, t, r, b] = frame(world, p);
        let [x, y] = if middle { [l, b] } else { [keep(p.body.at[0], l, r), keep(p.body.at[1], t, b)] };
        let (across, down) = (r - l, b - t);
        let near = [(y - t, x - l), (r - x, across + y - t), (b - y, across + down + r - x), (x - l, 2.0 * across + down + b - y)];
        let start = near.into_iter().min_by(|a, b| a.0.total_cmp(&b.0)).map_or(0.0, |(_, along)| along);
        p.clock = (start - p.slot as f32 * big(p) * 1.3) / around_edge(world, p);
        p.rate = p.clock;
        let (at, turn) = on_edge(world, p, p.clock);
        p.at = at;
        p.turn = turn;
        return;
    }
    if let Some(to) = goal(world, p) {
        p.from = p.at;
        p.to = to;
    } else {
        let way = if centred { Dice::new(world.seed, p.kind).side(2) } else if p.body.at[0] <= world.wide / 2.0 { 1.0 } else { -1.0 };
        let start = if way > 0.0 { -w / 2.0 } else { world.wide + w / 2.0 };
        let y = keep(p.body.at[1] + (p.slot as f32 * 0.618_034).fract() * h * 3.0, h / 2.0, world.tall - h / 2.0);
        p.from = [if centred { start } else { p.body.at[0] } - way * p.slot as f32 * w * 1.4, y];
        // Ends a hair inside the edge: it arrives, and only then is gone.
        p.to = [if way > 0.0 { world.wide + w / 2.0 - 1.0 } else { -w / 2.0 + 1.0 }, y];
        // On its swooping line from the first moment. Set on the straight one it would leap across in one step, and a
        // friend's screen, which guesses ahead from the speed, would throw it on past.
        p.at = [p.from[0], p.from[1] + way * p.row.swoop * world.tall * p.dice.noise(63, 0.0)];
    }
}

pub(super) fn step(world: &mut World, p: &mut Piece) {
    if p.row.round > 0.0 {
        return round(world, p);
    }
    let bound = p.body.goal.is_some();
    if let Some(to) = goal(world, p) {
        p.to = to;
    }
    let line = minus(p.to, p.from);
    let length = long(line).max(1.0);
    // It slows down only when there is somewhere to stop.
    let slow = if bound { keep((1.0 - p.clock) * 4.0, 0.12, 1.0) } else { 1.0 };
    p.clock += if p.takes > 0.0 { DT / p.takes } else { p.row.pace * p.body.speed * slow * DT / length };
    if bound {
        p.clock = p.clock.min(1.0);
    }
    // With a time given it arrives softly by itself.
    let s = if bound && p.takes > 0.0 { p.clock * p.clock * (3.0 - 2.0 * p.clock) } else { p.clock };
    let off = p.row.swoop * world.tall * p.dice.noise(63, s * 2.6) * if bound { sin(keep(s, 0.0, 1.0) * PI) } else { 1.0 };
    let side = [-line[1] / length, line[0] / length];
    let before = p.at;
    p.at = [p.from[0] + line[0] * s + side[0] * off, p.from[1] + line[1] * s + side[1] * off];
    let went = minus(p.at, before);
    p.turn += (keep(went[1] / went[0].abs().max(0.001), -1.0, 1.0) * 24.0 * went[0].signum() - p.turn) * 5.0 * DT;
    let over = p.clock >= 1.0;
    arrive(world, p, over);
    if p.arrived && bound {
        p.mode = Mode::Waiting;
        p.turn = 0.0;
    }
}

/// The line round the screen on which a thing's middle runs, its feet on the edge: left, top, right, bottom.
fn frame(world: &World, p: &Piece) -> [f32; 4] {
    let half = p.body.size[1] / 2.0;
    [half, half, (world.wide - half).max(half + 1.0), (world.tall - half).max(half + 1.0)]
}

fn around_edge(world: &World, p: &Piece) -> f32 {
    let [l, t, r, b] = frame(world, p);
    2.0 * (r - l + b - t)
}

/// Where `laps` times round is, going right along the top first, and how a thing stands there.
fn on_edge(world: &World, p: &Piece, laps: f32) -> ([f32; 2], f32) {
    let [l, t, r, b] = frame(world, p);
    let (across, down) = (r - l, b - t);
    let along = (laps - laps.floor()) * around_edge(world, p);
    if along < across {
        ([l + along, t], 180.0)
    } else if along < across + down {
        ([r, t + along - across], 270.0)
    } else if along < 2.0 * across + down {
        ([r - (along - across - down), b], 0.0)
    } else {
        ([l, b - (along - 2.0 * across - down)], 90.0)
    }
}

/// Round and round the four edges, turning at the corners.
fn round(world: &mut World, p: &mut Piece) {
    let by = if p.takes > 0.0 { DT / p.takes } else { p.row.pace * p.body.speed * DT / around_edge(world, p) };
    p.clock += by;
    let (at, turn) = on_edge(world, p, p.clock);
    p.at = at;
    let off = turn - p.turn;
    p.turn += (off - (off / 360.0).round() * 360.0) * 12.0 * DT;
    if p.clock - p.rate >= 1.0 {
        arrive(world, p, true);
    }
}
