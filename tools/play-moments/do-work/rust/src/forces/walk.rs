//! Walks on the bottom of the screen and on the tops of windows, climbs, hops down, and runs when it is afraid.

use super::num::{keep, sin, PI};
use super::{Ground, Happened, Mode, Piece, Window, World, DT};

/// Left side, right side and floor of where it walks. With no ground at all it walks along its place.
fn room(world: &World, p: &Piece) -> [f32; 3] {
    if let Some([l, _, r, b]) = p.body.keep {
        return [l, r, b];
    }
    let [x, y, w, h] = p.body.place;
    if p.body.ground == Ground::None && w > p.body.size[0] && h > 0.0 {
        [x, x + w, y + h]
    } else {
        [0.0, world.wide, world.tall]
    }
}

pub(super) fn begin(world: &mut World, p: &mut Piece, new: bool) {
    let [w, h] = p.body.size;
    let [left, right, floor] = room(world, p);
    let [x, y, wide, tall] = p.body.place;
    p.dir = p.dice.side(91);
    p.vel = [0.0; 2];
    let anywhere = (p.body.at[0] - x - wide / 2.0).abs() < 1.5 && (p.body.at[1] - y - tall / 2.0).abs() < 1.5;
    if anywhere && new {
        // Nobody said where: it starts on its feet, on a window if there is one.
        let fit: Vec<Window> = world.windows.iter().filter(|o| p.body.ground == Ground::Windows && o.rect[1] >= h && o.rect[2] > w * 2.0).copied().collect();
        if !fit.is_empty() {
            let on = fit[(p.dice.throw(92) * fit.len() as f32) as usize % fit.len()];
            p.at = [on.rect[0] + w / 2.0 + p.dice.throw(93) * (on.rect[2] - w), on.rect[1] - h / 2.0];
            p.on = Some(on.id);
        } else {
            p.at = [left + (right - left) * p.dice.between(93, 0.2, 0.8), floor - h / 2.0];
        }
    }
    p.at = [keep(p.at[0], left + w / 2.0, right - w / 2.0), p.at[1].min(floor - h / 2.0)];
    // They set out at different times, so that a troop does not march in step.
    p.rate = p.dice.throw(95) * 2.0;
    if p.on.is_none() && p.at[1] < floor - h / 2.0 - 0.5 {
        p.mode = Mode::Falling;
    }
}

/// The next throw of the dice for a choice.
fn choose(p: &mut Piece) -> f32 {
    p.angle += 1.0;
    p.dice.throw(200 + p.angle as u32)
}

fn rest(p: &mut Piece, long: f32) {
    p.mode = Mode::Waiting;
    p.clock = long * (0.4 + choose(p));
}

fn leap(p: &mut Piece, across: f32, up: f32) {
    p.mode = Mode::Falling;
    p.on = None;
    p.vel = [across, -up];
}

pub(super) fn step(world: &mut World, p: &mut Piece) {
    let [w, h] = p.body.size;
    let [left, right, floor] = room(world, p);
    let row = p.row;
    let t = world.time();
    let before = p.at;
    let near = world.pointers.values().map(|o| (o.at[0] - p.at[0], o.at[1] - p.at[1])).map(|(dx, dy)| (dx * dx + dy * dy, dx)).min_by(|a, b| a.0.total_cmp(&b.0));
    let afraid = row.fear > 0.0 && near.is_some_and(|(far, _)| far < row.fear * row.fear);
    let mut pace = row.pace * p.body.speed;
    if afraid {
        let away = near.map_or(1.0, |(_, dx)| if dx > 0.0 { -1.0 } else { 1.0 });
        pace *= row.run;
        if p.mode == Mode::Waiting || p.mode == Mode::Going {
            p.dir = away;
            p.mode = Mode::Going;
        }
    }
    let on = p.on.and_then(|id| world.windows.iter().find(|o| o.id == id)).copied();
    if p.on.is_some() && on.is_none() {
        leap(p, 0.0, 0.0);
    }
    let mut upright = 0.0;
    let mut lift = 0.0;
    match p.mode {
        Mode::Waiting => {
            p.clock -= DT * p.body.speed;
            if p.clock <= 0.0 {
                p.mode = Mode::Going;
            }
        }
        Mode::Falling => {
            p.vel[1] = (p.vel[1] + row.gravity * p.body.speed * DT).min(row.terminal.max(1.0));
            let feet = p.at[1] + h / 2.0;
            p.at = [keep(p.at[0] + p.vel[0] * DT, left + w / 2.0, right - w / 2.0), p.at[1] + p.vel[1] * DT];
            let now = p.at[1] + h / 2.0;
            upright = keep(p.vel[0] * 0.03, -20.0, 20.0);
            if p.vel[1] > 0.0 {
                let top = world
                    .windows
                    .iter()
                    .filter(|o| p.body.ground == Ground::Windows && o.rect[1] >= feet - 0.5 && o.rect[1] <= now && p.at[0] >= o.rect[0] && p.at[0] <= o.rect[0] + o.rect[2])
                    .min_by(|a, b| a.rect[1].total_cmp(&b.rect[1]))
                    .map(|o| (Some(o.id), o.rect[1]));
                if let Some((id, y)) = top.or((now >= floor && p.body.ground != Ground::None).then_some((None, floor))) {
                    p.on = id;
                    p.at[1] = y - h / 2.0;
                    p.vel = [0.0; 2];
                    p.mode = Mode::Going;
                    world.happened.push(Happened::Lands(p.body.piece));
                }
            }
        }
        Mode::Climbing => {
            if let Some(wall) = on {
                let side = if p.dir > 0.0 { wall.rect[0] } else { wall.rect[0] + wall.rect[2] };
                p.at = [side - p.dir * h / 2.0, p.at[1] - row.climb * p.body.speed * DT];
                upright = -90.0 * p.dir;
                lift = 0.0;
                p.rate += row.climb * p.body.speed * DT / (w * 0.5);
                if p.at[1] <= wall.rect[1] - h / 2.0 {
                    p.at = [side + p.dir * w / 2.0, wall.rect[1] - h / 2.0];
                    p.mode = Mode::Going;
                }
            }
        }
        Mode::Going => {
            match on {
                Some(o) if p.at[0] >= o.rect[0] - w && p.at[0] <= o.rect[0] + o.rect[2] + w => p.at[1] = o.rect[1] - h / 2.0,
                Some(_) => leap(p, 0.0, 0.0),
                None if p.at[1] + h / 2.0 < floor - 1.0 => leap(p, 0.0, 0.0),
                None => p.at[1] = floor - h / 2.0,
            }
            // Now and then it stops and looks about.
            let stops = !afraid && p.dice.noise(94, t * 0.45) > 0.55;
            if p.mode == Mode::Going && !stops {
                let next = p.at[0] + p.dir * pace * DT;
                let feet = p.at[1] + h / 2.0;
                let wall = world.windows.iter().find(|o| {
                    let side = if p.dir > 0.0 { o.rect[0] } else { o.rect[0] + o.rect[2] };
                    let (front, ahead) = (p.at[0] + p.dir * w / 2.0, next + p.dir * w / 2.0);
                    let reaches = o.rect[1] < feet - h * 0.25 && o.rect[1] >= h && o.rect[1] + o.rect[3] >= feet - h * 0.75;
                    p.body.ground == Ground::Windows && row.climb > 0.0 && Some(o.id) != p.on && reaches && (front - side) * p.dir <= 0.0 && (ahead - side) * p.dir > 0.0
                });
                let wall = wall.map(|o| o.id);
                let off_end = on.is_some_and(|o| next < o.rect[0] || next > o.rect[0] + o.rect[2]);
                if next < left + w / 2.0 || next > right - w / 2.0 {
                    p.dir = -p.dir;
                    if afraid {
                        // Cornered: it jumps back over whatever chases it.
                        leap(p, p.dir * pace * 1.2, 560.0);
                    } else {
                        rest(p, row.pause);
                    }
                } else if let Some(id) = wall.filter(|_| afraid || choose(p) < row.climbs) {
                    p.on = Some(id);
                    p.mode = Mode::Climbing;
                } else if off_end {
                    let here = on.map_or(0.0, |o| o.rect[1]);
                    let beside = world.windows.iter().find(|o| Some(o.id) != p.on && (o.rect[1] - here).abs() <= h * 0.25 && next >= o.rect[0] && next <= o.rect[0] + o.rect[2]);
                    if let Some(o) = beside {
                        p.on = Some(o.id);
                        p.at = [next, o.rect[1] - h / 2.0];
                    } else if afraid || choose(p) < row.hops_off {
                        p.at[0] = next;
                        leap(p, p.dir * pace, 260.0);
                    } else {
                        p.dir = -p.dir;
                        rest(p, row.pause);
                    }
                } else {
                    p.at[0] = next;
                    p.rate += pace * DT / (w * 0.45);
                    let stride = sin(p.rate * PI);
                    lift = row.bob * h * stride.abs();
                    upright = row.lean * stride;
                }
            }
        }
    }
    p.lift = lift;
    p.turn += (upright - p.turn) * (14.0 * DT);
    if p.mode != Mode::Falling {
        p.vel = [(p.at[0] - before[0]) / DT, (p.at[1] - before[1]) / DT];
    }
    p.standing = matches!(p.mode, Mode::Going | Mode::Waiting);
    p.awake = p.body.speed > 0.0;
}
