//! Flies on at the same speed and bounces off the screen, the windows and whatever is solid, and flies out through
//! the edges its row leaves open.

use super::movers::Around;
use super::num::{as_long, cos, keep, long, sin, PI};
use super::{Edge, Ground, Happened, Piece, Shape, World, DT, EDGE, WINDOW};

/// Left, top, right, bottom.
pub(super) fn bounds(world: &World, p: &Piece) -> [f32; 4] {
    if p.row.how != super::How::Steer {
        if let Some(area) = p.body.keep {
            return area;
        }
    }
    let [x, y, w, h] = p.body.place;
    if p.body.ground == Ground::None && w > p.body.size[0] && h > p.body.size[1] && (w < world.wide || h < world.tall) {
        [x, y, x + w, y + h]
    } else {
        [0.0, 0.0, world.wide, world.tall]
    }
}

fn radius(p: &Piece) -> f32 {
    (p.body.size[0] + p.body.size[1]) / 4.0
}

fn set_off(world: &World, p: &mut Piece) {
    let angle = p.dice.between(81, 32.0, 58.0).to_radians();
    let across = p.dice.side(82);
    // From the lower half it sets off upwards, away from whoever has to catch it.
    let down = if p.at[1] > world.tall * 0.5 { -1.0 } else { p.dice.side(83) };
    let speed = p.row.pace * p.body.speed;
    p.vel = [cos(angle) * speed * across, sin(angle) * speed * down];
}

pub(super) fn begin(world: &mut World, p: &mut Piece) {
    let [l, t, r, b] = bounds(world, p);
    let size = radius(p);
    p.at = [keep(p.at[0], l + size, r - size), keep(p.at[1], t + size, b - size)];
    p.from = p.at;
    set_off(world, p);
}

/// Flies where it was hit to, as fast as it was hit, up to a limit.
pub(super) fn hit(p: &mut Piece, way: [f32; 2]) {
    let pace = p.row.pace * p.body.speed;
    if pace <= 0.0 || long(way) < 1.0 {
        return;
    }
    p.rate = keep(long(way) / pace - 1.0, 0.0, 1.5);
    p.vel = as_long(way, pace * (1.0 + p.rate));
}

/// The way out of a box for a circle: which way, and how far.
fn out_of_box(at: [f32; 2], round: f32, middle: [f32; 2], half: [f32; 2]) -> Option<([f32; 2], f32)> {
    let d = [at[0] - middle[0], at[1] - middle[1]];
    let near = [keep(d[0], -half[0], half[0]), keep(d[1], -half[1], half[1])];
    let off = [d[0] - near[0], d[1] - near[1]];
    let far = long(off);
    if far > 0.0 {
        return (far < round).then(|| ([off[0] / far, off[1] / far], round - far));
    }
    let (x, y) = (half[0] - d[0].abs(), half[1] - d[1].abs());
    Some(if x < y { ([d[0].signum(), 0.0], x + round) } else { ([0.0, d[1].signum()], y + round) })
}

fn turned_back(p: &mut Piece, n: [f32; 2], deep: f32) {
    p.at = [p.at[0] + n[0] * deep, p.at[1] + n[1] * deep];
    let towards = p.vel[0] * n[0] + p.vel[1] * n[1];
    if towards < 0.0 {
        p.vel = [p.vel[0] - 2.0 * towards * n[0], p.vel[1] - 2.0 * towards * n[1]];
    }
}

pub(super) fn step(world: &mut World, p: &mut Piece, around: &Around) {
    let id = p.body.piece;
    // What a hit gave it wears off, down to its own pace.
    p.rate /= 1.0 + 1.2 * DT;
    let speed = p.row.pace * p.body.speed * (1.0 + p.rate);
    if long(p.vel) < 1.0 {
        set_off(world, p);
    }
    let round = radius(p);
    let [l, t, r, b] = bounds(world, p);
    let parts = (speed * DT / (round * 0.4)).ceil().clamp(1.0, 24.0);
    for _ in 0..parts as u32 {
        p.vel = as_long(p.vel, speed);
        p.at = [p.at[0] + p.vel[0] * DT / parts, p.at[1] + p.vel[1] * DT / parts];
        let edges = [
            (Edge::Left, [1.0, 0.0], l + round - p.at[0]),
            (Edge::Right, [-1.0, 0.0], p.at[0] - (r - round)),
            (Edge::Top, [0.0, 1.0], t + round - p.at[1]),
            (Edge::Bottom, [0.0, -1.0], p.at[1] - (b - round)),
        ];
        for (edge, n, deep) in edges {
            if deep > 0.0 && !p.body.open.contains(&edge) {
                turned_back(p, n, deep);
                world.happened.push(Happened::Touch(id, EDGE));
            }
        }
        if p.body.ground == Ground::Windows {
            for window in &world.windows {
                let [x, y, w, h] = window.rect;
                // One that opens around the ball is flown through, not fought.
                let inside = p.at[0] > x + round && p.at[0] < x + w - round && p.at[1] > y + round && p.at[1] < y + h - round;
                if let Some((n, deep)) = out_of_box(p.at, round, [x + w / 2.0, y + h / 2.0], [w / 2.0, h / 2.0]).filter(|_| !inside) {
                    turned_back(p, n, deep);
                    world.happened.push(Happened::Touch(id, WINDOW));
                }
            }
        }
        for other in around.solid.iter().filter(|o| o.id != id && !o.fresh && !o.riding.contains(&id)) {
            let half = [other.size[0] / 2.0, other.size[1] / 2.0];
            let hit = if other.shape == Shape::Box {
                out_of_box(p.at, round, other.at, half)
            } else {
                let d = [p.at[0] - other.at[0], p.at[1] - other.at[1]];
                let (far, near) = (long(d), round + (half[0] + half[1]) / 2.0);
                (far < near && far > 0.0).then(|| ([d[0] / far, d[1] / far], near - far))
            };
            let Some((n, deep)) = hit else { continue };
            turned_back(p, n, deep);
            if other.guard {
                // Where it meets the paddle decides where it goes, so that a player can aim.
                let along = usize::from(n[0].abs() > n[1].abs());
                let off = keep((p.at[along] - other.at[along]) / (half[along] + round), -1.0, 1.0);
                let angle = off * PI / 3.0;
                p.vel = if along == 0 { [sin(angle) * speed, cos(angle) * speed * n[1].signum()] } else { [cos(angle) * speed * n[0].signum(), sin(angle) * speed] };
            }
            if other.kind != p.kind && world.touching.insert((id.min(other.id), id.max(other.id))) {
                world.happened.push(Happened::Touch(id, other.id));
            }
            if other.loose {
                if let Some(hit) = world.pieces.get(&other.id) {
                    world.phys.nudge(hit, [-n[0] * speed * 0.5, -n[1] * speed * 0.5]);
                }
            }
        }
    }
    // Never so flat that it runs along an edge for ever.
    let least = sin(p.row.steep.to_radians()) * speed;
    for axis in 0..2 {
        if p.vel[axis].abs() < least {
            let sign = if p.vel[axis] < 0.0 { -1.0 } else { 1.0 };
            p.vel[axis] = sign * least;
            p.vel[1 - axis] = p.vel[1 - axis].signum() * (speed * speed - least * least).max(0.0).sqrt();
        }
    }
    p.vel = as_long(p.vel, speed);
    // Caught between two things it would rattle for ever: a throw of the dice sends it somewhere else.
    p.clock += 1.0;
    if p.clock >= 60.0 {
        if long([p.at[0] - p.from[0], p.at[1] - p.from[1]]) < round.min(speed * 0.1) {
            p.dir += 1.0;
            let angle = p.dice.between(1000 + p.dir as u32, 0.7, 2.4);
            p.vel = [p.vel[0] * cos(angle) - p.vel[1] * sin(angle), p.vel[0] * sin(angle) + p.vel[1] * cos(angle)];
        }
        p.from = p.at;
        p.clock = 0.0;
    }
    p.turn += p.vel[0] * DT / round * 20.0;
    p.awake = speed > 0.0;
}
