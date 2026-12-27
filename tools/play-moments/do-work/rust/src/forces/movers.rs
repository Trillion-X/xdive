//! Everything that moves by a plain formula: after the pointer, round a place, in a line, in a crowd, on the wind.

use std::collections::{BTreeMap, VecDeque};

use super::bounce::bounds;
use super::num::{as_long, atan2, cos, keep, long, minus, sin, Dice, PI, TAU};
use super::{path, Goal, Ground, Happened, How, Piece, Shape, World, DT, EDGE, WINDOW};

/// What a moving thing may look at, taken once before anything moves.
pub(super) struct Around {
    /// Things of one name, by the square of the screen they are in.
    crowd: BTreeMap<(u32, i32, i32), Vec<(u32, [f32; 2], [f32; 2])>>,
    square: BTreeMap<u32, f32>,
    pub solid: Vec<Solid>,
}

pub(super) struct Solid {
    pub id: u32,
    pub kind: u32,
    pub at: [f32; 2],
    pub size: [f32; 2],
    pub shape: Shape,
    pub guard: bool,
    /// It can be knocked about.
    pub loose: bool,
    /// Only just put down, or riding on these: they are not to bounce off it.
    pub fresh: bool,
    pub riding: Vec<u32>,
}

impl Around {
    pub fn look(world: &World) -> Around {
        let mut around = Around { crowd: BTreeMap::new(), square: BTreeMap::new(), solid: Vec::new() };
        let any = |how: How| world.pieces.values().any(|p| p.row.how == how && !p.gone);
        let (bouncing, flocking) = (any(How::Bounce), any(How::Crowd) || world.pieces.values().any(|p| p.row.pull > 0.0));
        for (&id, p) in world.pieces.iter().filter(|(_, p)| !p.gone) {
            let [w, h] = p.body.size;
            if flocking && (p.row.how == How::Crowd || p.row.pull > 0.0) {
                let square = *around.square.entry(p.kind).or_insert((w.max(h) * p.row.sight.max(p.row.apart)).max(16.0));
                let cell = |v: f32| (v / square).floor() as i32;
                around.crowd.entry((p.kind, cell(p.at[0]), cell(p.at[1]))).or_default().push((id, p.at, p.vel));
            }
            if bouncing && p.row.solid > 0.0 {
                let guard = p.row.guard > 0.0 && edge_of(p).is_some();
                around.solid.push(Solid { id, kind: p.kind, at: p.at, size: p.body.size, shape: p.body.shape, guard, loose: p.handle.is_some(), fresh: p.fresh, riding: p.sat_on.clone() });
            }
        }
        around
    }

    fn near(&self, p: &Piece, mut each: impl FnMut([f32; 2], [f32; 2])) {
        let Some(&square) = self.square.get(&p.kind) else { return };
        let (x, y) = ((p.at[0] / square).floor() as i32, (p.at[1] / square).floor() as i32);
        let mut left = 24;
        for i in x - 1..=x + 1 {
            for j in y - 1..=y + 1 {
                for &(id, at, vel) in self.crowd.get(&(p.kind, i, j)).into_iter().flatten() {
                    // Looking at a couple of dozen is enough, however thick the crowd is.
                    if id != p.body.piece && long(minus(at, p.at)) < square && left > 0 {
                        left -= 1;
                        each(at, vel);
                    }
                }
            }
        }
    }
}

/// The edge a paddle was put at: 0 left, 1 right, 2 top, 3 bottom.
fn edge_of(p: &Piece) -> Option<usize> {
    (p.row.how == How::Chase && p.angle >= 1.0).then(|| p.angle as usize - 1)
}

pub(super) fn big(p: &Piece) -> f32 {
    p.body.size[0].max(p.body.size[1])
}

/// Where the thing it is after is now.
pub(super) fn goal(world: &World, p: &Piece) -> Option<[f32; 2]> {
    let pointer = |who: &str| world.pointers.get(who).or_else(|| world.pointers.values().next()).map(|o| o.at);
    match &p.body.goal {
        Some(Goal::Pointer(who)) => pointer(who),
        Some(Goal::Piece(id)) => world.pieces.get(id).filter(|o| !o.gone).map(|o| o.at),
        Some(Goal::Point(at)) => Some(*at),
        None => None,
    }
}

fn inside(world: &World, p: &Piece, at: [f32; 2]) -> [f32; 2] {
    let [w, h] = [p.body.size[0] / 2.0, p.body.size[1] / 2.0];
    let [l, t, r, b] = p.body.keep.unwrap_or([0.0, 0.0, world.wide, world.tall]);
    [keep(at[0], l + w, (r - w).max(l + w)), keep(at[1], t + h, (b - h).max(t + h))]
}

/// Which way the wind blows in this world.
fn wind(world: &World) -> f32 {
    Dice::new(world.seed, 0).side(1)
}

/// Still on its way although it did not move this step.
pub(super) fn busy(p: &Piece) -> bool {
    match p.row.how {
        How::Drift | How::Orbit | How::Crowd | How::Blow | How::Steer => true,
        How::Swing => p.angle != 0.0 || p.rate != 0.0,
        How::Path => p.row.round > 0.0 || !p.arrived,
        _ => false,
    }
}

pub(super) fn begin(world: &mut World, p: &mut Piece) {
    let w = p.body.size[0];
    // Asked for no point across the screen, only perhaps a height: what crosses comes in from a side.
    let centred = (p.body.at[0] - p.body.place[0] - p.body.place[2] / 2.0).abs() < 1.5;
    let middle = centred && (p.body.at[1] - p.body.place[1] - p.body.place[3] / 2.0).abs() < 1.5;
    p.angle = 0.0;
    p.rate = 0.0;
    p.from = p.at;
    match p.row.how {
        How::Chase => {
            let at = p.body.at;
            let [l, t, r, b] = p.body.keep.unwrap_or([0.0, 0.0, world.wide, world.tall]);
            let far = [at[0] - l, r - at[0], at[1] - t, b - at[1]];
            let near = (0..4).min_by(|&a, &b| far[a].total_cmp(&far[b])).unwrap_or(3);
            // One put on the pointer is to go wherever that goes, even if the pointer happens to be at an edge.
            let held = world.pointers.values().any(|o| long(minus(o.at, at)) <= big(p));
            if p.row.guard > 0.0 && far[near] <= big(p) * 0.75 && !held {
                p.angle = near as f32 + 1.0;
            }
            p.at = inside(world, p, p.at);
            p.from = p.at;
        }
        How::Steer => {
            let to = minus([world.wide / 2.0, world.tall / 2.0], p.at);
            p.angle = if long(to) > 40.0 { atan2(to[1], to[0]) } else { p.dice.throw(21) * TAU };
            p.dir = 0.0;
        }
        How::Orbit => {
            let centre = goal(world, p).unwrap_or(p.body.at);
            p.angle = p.slot as f32 * 2.399_963 + p.dice.throw(31) * 0.6;
            p.rate = (p.row.radius * big(p)).max(p.row.least) * p.dice.between(32, 0.8, 1.25);
            p.from = centre;
            p.at = [centre[0] + cos(p.angle) * p.rate, centre[1] + sin(p.angle) * p.rate * p.row.flat];
        }
        How::Crowd => {
            let angle = p.dice.throw(41) * TAU;
            let pace = p.row.pace * p.body.speed;
            p.vel = [cos(angle) * pace, sin(angle) * pace];
            p.at = inside(world, p, p.at);
        }
        How::Blow if centred => {
            // It comes in from where the wind comes from, one after another.
            let side = if wind(world) > 0.0 { -w / 2.0 } else { world.wide + w / 2.0 };
            let [_, y, _, tall] = p.body.place;
            let high = if middle { y + tall * p.dice.between(52, 0.15, 0.8) } else { p.at[1] };
            p.at = [side - wind(world) * p.slot as f32 * w * (0.6 + p.dice.throw(51)), high];
        }
        How::Path => path::begin(world, p, middle, centred),
        How::Swing => {
            let mut length = p.row.length * big(p);
            let mut far = p.row.swing.to_radians();
            if p.row.hangs > 0.0 {
                // From the top edge, low enough to be seen whole, and on a long string not so far out to the side.
                length = p.at[1].max(big(p) * 1.2);
                far = far.min(big(p) * 1.4 / length);
                p.at[1] = length;
            }
            // Each has its own string: put together they hang side by side.
            p.from = [p.at[0], p.at[1] - length];
            p.clock = length;
            p.angle = far * p.dice.side(61) * p.dice.between(62, 0.7, 1.0);
            p.at = [p.from[0] + sin(p.angle) * length, p.from[1] + cos(p.angle) * length];
            p.turn = -p.angle.to_degrees();
        }
        _ => {}
    }
}

pub(super) fn step(world: &mut World, p: &mut Piece, around: &Around) {
    match p.row.how {
        How::Chase if p.row.pull > 0.0 => pulled(world, p, around),
        How::Chase => follow(world, p),
        How::Steer => steer(world, p),
        How::Train => train(world, p),
        How::Orbit => orbit(world, p),
        How::Drift => drift(world, p),
        How::Crowd => crowd(world, p, around),
        How::Blow => blow(world, p),
        How::Path => path::step(world, p),
        How::Swing => swing(world, p),
        How::Fixed | How::Body | How::Walk | How::Bounce => {}
    }
}

pub(super) fn arrive(world: &mut World, p: &mut Piece, there: bool) {
    if there && !p.arrived {
        world.happened.push(Happened::Arrives(p.body.piece));
    }
    p.arrived = there;
}

/// A spring that is quick and soft, and never goes past by more than the thing is big.
fn follow(world: &mut World, p: &mut Piece) {
    let before = p.at;
    let Some(mut to) = goal(world, p).or_else(|| world.pointers.get(&p.body.who).or_else(|| world.pointers.values().next()).map(|o| o.at)) else {
        p.vel = [0.0; 2];
        p.awake = false;
        return;
    };
    let size = big(p);
    if p.slot > 0 {
        let (angle, far) = (p.slot as f32 * 2.399_963, (p.slot as f32).sqrt() * size * 0.7);
        to = [to[0] + cos(angle) * far, to[1] + sin(angle) * far];
    }
    match edge_of(p) {
        Some(0 | 1) => to[0] = p.from[0],
        Some(_) => to[1] = p.from[1],
        None => {}
    }
    let to = inside(world, p, to);
    let quick = p.row.spring * p.body.speed * (1.0 - 0.04 * p.slot.min(10) as f32);
    let off = minus(to, p.at);
    for axis in 0..2 {
        p.vel[axis] += (quick * quick * off[axis] - 2.0 * p.row.damp * quick * p.vel[axis]) * DT;
    }
    let most = quick * (long(off) + size);
    if long(p.vel) > most {
        p.vel = as_long(p.vel, most);
    }
    p.at = [p.at[0] + p.vel[0] * DT, p.at[1] + p.vel[1] * DT];
    if long(minus(to, p.at)) < 0.4 && long(p.vel) < 8.0 {
        p.at = to;
        p.vel = [0.0; 2];
    }
    // It leans into its way, but a paddle on an edge stays flat.
    p.turn = if edge_of(p).is_some() { 0.0 } else { keep(p.vel[0] * 0.012, -14.0, 14.0) };
    p.awake = p.at != before;
    let there = long(minus(to, p.at)) < size / 2.0;
    if matches!(p.body.goal, Some(Goal::Piece(_) | Goal::Point(_))) {
        arrive(world, p, there);
    }
}

/// Drawn to the goal harder the nearer it comes, and crowding round it.
fn pulled(world: &mut World, p: &mut Piece, around: &Around) {
    let before = p.at;
    let to = goal(world, p).or_else(|| world.pointers.values().next().map(|o| o.at));
    let size = big(p);
    let mut push = [0.0, 0.0];
    around.near(p, |at, _| {
        let off = minus(p.at, at);
        let far = long(off);
        if far < size * p.row.apart {
            let away = as_long(off, (1.0 - far / (size * p.row.apart)) * p.row.pull * 1.4);
            push = [push[0] + away[0], push[1] + away[1]];
        }
    });
    if let Some(to) = to {
        let off = minus(to, p.at);
        let far = long(off);
        let strong = p.row.pull * p.body.speed * keep(size * 4.0 / far.max(1.0), 0.35, 1.0) * keep(far / size, 0.0, 1.0);
        let pull = as_long(off, strong);
        push = [push[0] + pull[0], push[1] + pull[1]];
        arrive(world, p, far < size);
    }
    let slow = 1.0 / (1.0 + p.row.damp * DT);
    p.vel = [(p.vel[0] + push[0] * DT) * slow, (p.vel[1] + push[1] * DT) * slow];
    if long(p.vel) < 5.0 && long(push) < p.row.pull * 0.45 {
        p.vel = [0.0; 2];
    }
    p.at = inside(world, p, [p.at[0] + p.vel[0] * DT, p.at[1] + p.vel[1] * DT]);
    p.turn = keep(p.vel[0] * 0.02, -25.0, 25.0);
    p.awake = p.at != before;
}

/// The way the arrow keys (or W, A, S, D) that are held down point.
fn keyed(keys: &[String]) -> [f32; 2] {
    let mut way = [0.0, 0.0];
    for key in keys {
        let key = key.to_ascii_lowercase();
        match key.strip_prefix("arrow").unwrap_or(&key) {
            "left" | "a" => way[0] -= 1.0,
            "right" | "d" => way[0] += 1.0,
            "up" | "w" => way[1] -= 1.0,
            "down" | "s" => way[1] += 1.0,
            _ => {}
        }
    }
    way
}

/// Keeps going. Keys turn it, or else the pointer, or else its own mind.
fn steer(world: &mut World, p: &mut Piece) {
    let id = p.body.piece;
    let t = world.time();
    let held = world.pointers.get(&p.body.who).or_else(|| world.pointers.values().next()).map(|o| (keyed(&o.keys), o.at));
    let turn = p.row.turn.to_radians() * p.body.speed;
    let mut want = None;
    // Once somebody has used the keys, the pointer is left alone.
    match held {
        Some((keys, _)) if keys != [0.0, 0.0] => {
            p.clock = 1.0;
            want = Some(atan2(keys[1], keys[0]));
        }
        Some((_, at)) if p.clock == 0.0 && p.row.how == How::Steer => {
            let off = minus(at, p.at);
            if long(off) > big(p) * p.row.near {
                want = Some(atan2(off[1], off[0]));
            }
        }
        _ => {}
    }
    match want {
        Some(want) => {
            let mut off = want - p.angle;
            off -= (off / TAU).round() * TAU;
            p.angle += keep(off, -turn * DT, turn * DT);
        }
        None if p.clock == 0.0 => p.angle += p.dice.noise(22, t * p.row.rate) * turn * 0.5 * DT,
        None => {}
    }
    travel(world, p, id);
}

/// Goes where it is heading and turns back from edges and windows.
fn travel(world: &mut World, p: &mut Piece, id: u32) {
    let pace = p.row.pace * p.body.speed;
    let before = p.at;
    p.at = [p.at[0] + cos(p.angle) * pace * DT, p.at[1] + sin(p.angle) * pace * DT];
    let [l, t, r, b] = bounds(world, p);
    let [w, h] = [p.body.size[0] / 2.0, p.body.size[1] / 2.0];
    let mut hit = None;
    if (p.at[0] < l + w && cos(p.angle) < 0.0) || (p.at[0] > r - w && cos(p.angle) > 0.0) {
        p.angle = PI - p.angle;
        hit = Some(EDGE);
    }
    if (p.at[1] < t + h && sin(p.angle) < 0.0) || (p.at[1] > b - h && sin(p.angle) > 0.0) {
        p.angle = -p.angle;
        hit = Some(EDGE);
    }
    p.at = [keep(p.at[0], l + w, r - w), keep(p.at[1], t + h, b - h)];
    if p.body.ground == Ground::Windows {
        let within = |at: [f32; 2], o: [f32; 4]| at[0] > o[0] && at[0] < o[0] + o[2] && at[1] > o[1] && at[1] < o[1] + o[3];
        if let Some(window) = world.windows.iter().find(|o| within(p.at, o.rect) && !within(before, o.rect)) {
            if before[0] <= window.rect[0] || before[0] >= window.rect[0] + window.rect[2] {
                p.angle = PI - p.angle;
            } else {
                p.angle = -p.angle;
            }
            p.at = before;
            hit = Some(WINDOW);
        }
    }
    p.angle -= (p.angle / TAU).round() * TAU;
    if let Some(what) = hit {
        // Once for each time it runs into something.
        if p.dir == 0.0 {
            world.happened.push(Happened::Touch(id, what));
        }
        p.dir = 0.25;
    } else {
        p.dir = (p.dir - DT).max(0.0);
    }
    if p.row.face > 0.0 {
        p.turn = p.angle.to_degrees();
    }
}

/// Keeps the way somebody came, newest first, as far back as is needed.
pub(super) fn remember(trail: &mut VecDeque<[f32; 2]>, at: [f32; 2], needed: f32) {
    if trail.front().is_none_or(|last| long(minus(at, *last)) >= 3.0) {
        trail.push_front(at);
    }
    let mut far = 0.0;
    let mut from = at;
    let mut keep = 0;
    for &point in trail.iter() {
        keep += 1;
        far += long(minus(point, from));
        from = point;
        if far > needed + 8.0 {
            break;
        }
    }
    trail.truncate(keep);
}

/// The point `back` along the way, or the oldest there is.
fn back_along(head: [f32; 2], trail: &VecDeque<[f32; 2]>, back: f32) -> [f32; 2] {
    let mut left = back;
    let mut from = head;
    for &point in trail {
        let step = long(minus(point, from));
        if step >= left && step > 0.0 {
            return [from[0] + (point[0] - from[0]) * left / step, from[1] + (point[1] - from[1]) * left / step];
        }
        left -= step;
        from = point;
    }
    from
}

/// Goes the way the one before it went. The first of a line leads it.
fn train(world: &mut World, p: &mut Piece) {
    let Some(leader) = world.leader(p.body.leader).and_then(|id| world.pieces.get(&id)) else {
        return steer(world, p);
    };
    let back = p.row.gap * (big(p) + leader.body.size[0].max(leader.body.size[1])) / 2.0;
    let to = back_along(leader.at, &leader.trail, back);
    let off = minus(to, p.at);
    let most = long(leader.vel).max(p.row.pace * p.body.speed) * 1.7 * DT;
    if long(off) > 0.3 {
        // Should it ever lead the line itself, it goes on the way it was going.
        p.angle = atan2(off[1], off[0]);
        let go = as_long(off, long(off).min(most));
        p.at = [p.at[0] + go[0], p.at[1] + go[1]];
        if p.row.face > 0.0 && long(off) > 1.0 {
            p.turn = atan2(off[1], off[0]).to_degrees();
        }
    }
}

fn orbit(world: &mut World, p: &mut Piece) {
    let t = world.time();
    let centre = goal(world, p).unwrap_or(p.body.at);
    let ease = 5.0 * DT;
    p.from = [p.from[0] + (centre[0] - p.from[0]) * ease, p.from[1] + (centre[1] - p.from[1]) * ease];
    p.angle += TAU / p.row.period.max(0.2) * p.body.speed * (1.0 + 0.35 * p.dice.noise(33, t * p.row.rate)) * DT;
    let far = p.rate * (1.0 + 0.16 * p.dice.noise(34, t * p.row.rate * 1.3));
    p.at = [p.from[0] + cos(p.angle) * far, p.from[1] + sin(p.angle) * far * p.row.flat];
}

fn drift(world: &mut World, p: &mut Piece) {
    p.clock += DT * p.body.speed;
    let t = p.clock * p.row.rate;
    // It sets off gently from where it was put.
    let reach = p.row.reach * big(p) * keep(p.clock / 1.5, 0.0, 1.0);
    let x = p.from[0] + p.dice.noise(41, t) * reach;
    let y = p.from[1] + p.dice.noise(42, t * 1.31) * reach * 0.7 + p.dice.noise(43, p.clock * 0.9) * p.body.size[1] * 0.12 * keep(p.clock, 0.0, 1.0);
    p.at = inside(world, p, [x, y]);
    p.turn = p.dice.noise(44, t * 1.7) * p.row.sway;
}

fn crowd(world: &mut World, p: &mut Piece, around: &Around) {
    let size = big(p);
    let t = world.time();
    let pace = p.row.pace * p.body.speed;
    let (mut away, mut with, mut middle, mut n) = ([0.0f32, 0.0f32], [0.0f32, 0.0f32], [0.0f32, 0.0f32], 0.0f32);
    around.near(p, |at, vel| {
        let off = minus(p.at, at);
        let far = long(off);
        if far < size * p.row.apart {
            let out = as_long(off, 1.0 - far / (size * p.row.apart));
            away = [away[0] + out[0], away[1] + out[1]];
        }
        with = [with[0] + vel[0], with[1] + vel[1]];
        middle = [middle[0] + at[0], middle[1] + at[1]];
        n += 1.0;
    });
    let mut push = [away[0] * pace * 9.0, away[1] * pace * 9.0];
    if n > 0.0 {
        let to = as_long(minus([middle[0] / n, middle[1] / n], p.at), pace * p.row.together);
        for axis in 0..2 {
            push[axis] += (with[axis] / n - p.vel[axis]) * p.row.align + to[axis];
        }
    }
    push[0] += p.dice.noise(45, t * p.row.rate) * pace * 3.0;
    push[1] += p.dice.noise(46, t * p.row.rate) * pace * 3.0;
    for pointer in world.pointers.values() {
        let off = minus(p.at, pointer.at);
        if long(off) < p.row.fear {
            let out = as_long(off, pace * 14.0 * (1.0 - long(off) / p.row.fear));
            push = [push[0] + out[0], push[1] + out[1]];
        }
    }
    // It turns away from the edges before it gets there.
    let [l, top, r, b] = bounds(world, p);
    let margin = (size * 3.0).min((r - l) / 4.0).max(1.0);
    for (axis, least, most) in [(0, l, r), (1, top, b)] {
        push[axis] += ((least + margin - p.at[axis]).max(0.0) - (p.at[axis] - (most - margin)).max(0.0)) / margin * pace * 6.0;
    }
    p.vel = [p.vel[0] + push[0] * DT, p.vel[1] + push[1] * DT];
    let now = long(p.vel);
    p.vel = if now < 1.0 { [pace * 0.6, 0.0] } else { as_long(p.vel, keep(now, pace * 0.6, pace * 1.5)) };
    let [w, h] = [p.body.size[0] / 2.0, p.body.size[1] / 2.0];
    p.at = [keep(p.at[0] + p.vel[0] * DT, l + w, r - w), keep(p.at[1] + p.vel[1] * DT, top + h, b - h)];
    p.turn += (keep(p.vel[1] / pace.max(1.0), -1.0, 1.0) * 18.0 * p.vel[0].signum() - p.turn) * 6.0 * DT;
}

fn blow(world: &mut World, p: &mut Piece) {
    let t = world.time();
    let heavy = keep(p.body.weight, 0.4, 2.5).sqrt();
    let across = wind(world) * p.row.pace * p.body.speed / heavy * (1.0 + p.row.gust * p.dice.noise(53, t * 0.5));
    let eddy = p.dice.noise(54, t * p.row.rate) + 0.5 * p.dice.noise(55, t * p.row.rate * 3.1);
    let h = p.body.size[1] / 2.0;
    let y = keep(p.at[1] + p.row.churn * p.body.speed * eddy * DT, h, world.tall - h);
    p.at = [p.at[0] + across * DT, y];
    p.turn += wind(world) * p.row.spin.to_degrees() * p.body.speed / heavy * (0.6 + p.dice.throw(56) + 0.6 * eddy) * DT;
}

/// A blow on a hanging thing sets it swinging the way it went.
pub(super) fn knock(p: &mut Piece, way: [f32; 2]) {
    let length = p.clock.max(1.0);
    p.rate += keep((way[0] * cos(p.angle) - way[1] * sin(p.angle)) / length, -12.0, 12.0);
}

/// A weight on a string that comes to rest.
fn swing(world: &mut World, p: &mut Piece) {
    let t = world.time();
    let length = p.clock.max(1.0);
    let by = DT * p.body.speed;
    let wide = keep(p.angle.abs() * 5.0 + p.rate.abs(), 0.0, 1.0);
    let breeze = p.dice.noise(64, t * 0.8) * p.row.breeze * wide;
    p.rate += (-p.row.gravity / length * sin(p.angle) - p.row.damp * p.rate + breeze) * by;
    p.angle += p.rate * by;
    if p.angle.abs() < 0.006 && p.rate.abs() < 0.03 {
        p.angle = 0.0;
        p.rate = 0.0;
    }
    p.at = [p.from[0] + sin(p.angle) * length, p.from[1] + cos(p.angle) * length];
    p.turn = -p.angle.to_degrees();
}
