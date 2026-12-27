//! Where moving things are. `run.rs` uses only what `HOW-THE-PARTS-TALK.md` lists. Things that touch and pile are
//! Rapier's work, everything else is plain arithmetic. No force is known by its name: a row of `forces.json` says
//! `how` it moves and gives the numbers.

mod bodies;
mod bounce;
mod ground;
mod hands;
#[cfg(any(test, feature = "look"))]
pub mod look;
mod meet;
mod movers;
mod num;
mod path;
mod row;
mod start;
mod upright;
mod walk;

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use num::{cos, keep, sin, Dice, PI};
use rapier2d::prelude::RigidBodyHandle;
use row::{How, Row, Start};
pub use upright::Looks;

/// A screen edge a thing went past.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Edge {
    Left,
    Right,
    Top,
    Bottom,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shape {
    Round,
    Box,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ground {
    Edge,
    Windows,
    None,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Goal {
    Pointer(String),
    Piece(u32),
    Point([f32; 2]),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Happened {
    Touch(u32, u32),
    Lands(u32),
    Leaves(u32, Edge),
    Arrives(u32),
}

/// The second number of a `Touch` when a thing ran into a window, and into the edge of the screen.
pub const WINDOW: u32 = u32::MAX;
pub const EDGE: u32 = u32::MAX - 1;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Pose {
    pub at: [f32; 2],
    pub turn: f32,
    pub speed: [f32; 2],
    pub awake: bool,
    pub standing: bool,
    /// Draw it as in a mirror.
    pub flip: bool,
}

#[derive(Clone, Debug)]
pub struct Body {
    pub piece: u32,
    pub thing: String,
    pub force: String,
    pub at: [f32; 2],
    pub size: [f32; 2],
    pub shape: Shape,
    pub speed: f32,
    pub place: [f32; 4],
    pub ground: Ground,
    pub leader: Option<u32>,
    pub goal: Option<Goal>,
    pub who: String,
    pub front: u32,
    pub weight: f32,
    pub bounce: f32,
    /// Edges a bouncing thing flies out through.
    pub open: Vec<Edge>,
    /// Safe playable area `[left, top, right, bottom]` for things a player must reach.
    pub keep: Option<[f32; 4]>,
}

#[derive(Clone, Debug, Default)]
pub struct Change {
    pub force: Option<String>,
    pub at: Option<[f32; 2]>,
    pub size: Option<[f32; 2]>,
    pub speed: Option<f32>,
    /// Somewhere else to head for, from where it is.
    pub goal: Option<Goal>,
    /// Milliseconds a crossing is to take.
    pub takes: Option<f32>,
}

/// One 120th of a second.
const DT: f32 = 1.0 / 120.0;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
enum Mode {
    #[default]
    Going,
    Falling,
    Climbing,
    Waiting,
}

/// One thing. The fields after `lift` mean what its kind of motion makes of them.
#[derive(Clone, Debug)]
struct Piece {
    body: Body,
    row: Row,
    dice: Dice,
    kind: u32,
    slot: u32,
    at: [f32; 2],
    vel: [f32; 2],
    turn: f32,
    awake: bool,
    standing: bool,
    gone: bool,
    entered: bool,
    arrived: bool,
    /// Only just put there: what it already lies on is not a touch.
    fresh: bool,
    /// Put somewhere else without moving by itself.
    moved: bool,
    /// Where a hand that carries it had it a step ago, and when it last moved it.
    carried: Option<[f32; 2]>,
    carried_at: u64,
    /// What it was put down on. It rides there and does not hit it until they have parted.
    sat_on: Vec<u32>,
    /// Seconds a crossing is to take, or 0 for its own pace.
    takes: f32,
    handle: Option<RigidBodyHandle>,
    /// What the picture is raised by while the thing itself stays on the ground.
    lift: f32,
    mode: Mode,
    on: Option<u32>,
    dir: f32,
    angle: f32,
    rate: f32,
    clock: f32,
    from: [f32; 2],
    to: [f32; 2],
    trail: VecDeque<[f32; 2]>,
    /// Which way the picture looks, and what `upright.rs` makes of that while it moves.
    looks: Looks,
    leftward: bool,
    lean: f32,
    nose: Option<f32>,
}

#[derive(Clone, Debug)]
struct Pointer {
    at: [f32; 2],
    keys: Vec<String>,
}

#[derive(Clone, Copy, Debug)]
struct Window {
    id: u32,
    rect: [f32; 4],
}

pub struct World {
    wide: f32,
    tall: f32,
    seed: u64,
    rows: BTreeMap<String, Row>,
    pieces: BTreeMap<u32, Piece>,
    pointers: BTreeMap<String, Pointer>,
    windows: Vec<Window>,
    windows_made: u32,
    kinds: BTreeMap<String, u32>,
    /// Who the one before was, for those taken out of a line.
    closed: BTreeMap<u32, Option<u32>>,
    touching: BTreeSet<(u32, u32)>,
    happened: Vec<Happened>,
    phys: bodies::Phys,
    ticks: u64,
    dirty: bool,
    tip: f32,
}

fn finite(v: f32, left_out: f32) -> f32 {
    if v.is_finite() { v.clamp(-1e5, 1e5) } else { left_out }
}

fn tidy(mut body: Body, middle: [f32; 2]) -> Body {
    body.at = [finite(body.at[0], middle[0]), finite(body.at[1], middle[1])];
    body.size = [finite(body.size[0], 32.0).max(2.0), finite(body.size[1], 32.0).max(2.0)];
    body.place = body.place.map(|v| finite(v, 0.0));
    body.speed = finite(body.speed, 1.0).clamp(0.0, 4.0);
    body.weight = if body.weight > 0.0 { finite(body.weight, 1.0).clamp(0.02, 20.0) } else { 1.0 };
    body.bounce = finite(body.bounce, 0.0).clamp(0.0, 1.0);
    body
}

impl World {
    /// `rows`: `forces.json`, whole or only its rows.
    pub fn new(wide: f32, tall: f32, seed: u64, rows: &serde_json::Value) -> World {
        let (wide, tall) = (finite(wide, 1440.0).max(1.0), finite(tall, 900.0).max(1.0));
        let rows = rows.get("rows").unwrap_or(rows);
        let rows = rows.as_object().map(|rows| rows.iter().map(|(id, row)| (id.clone(), Row::read(row))).collect());
        World {
            wide,
            tall,
            seed,
            rows: rows.unwrap_or_default(),
            pieces: BTreeMap::new(),
            pointers: BTreeMap::new(),
            windows: Vec::new(),
            windows_made: 0,
            kinds: BTreeMap::new(),
            closed: BTreeMap::new(),
            touching: BTreeSet::new(),
            happened: Vec::new(),
            phys: bodies::Phys::new(wide, tall),
            ticks: 0,
            dirty: false,
            tip: 0.0,
        }
    }

    pub fn window_rects(&self) -> impl Iterator<Item = [f32; 4]> + '_ {
        self.windows.iter().map(|w| w.rect)
    }

    pub fn add(&mut self, piece: Body) {
        let body = tidy(piece, [self.wide / 2.0, self.tall / 2.0]);
        let id = body.piece;
        self.remove(id);
        self.closed.remove(&id);
        let row = self.rows.get(&body.force).copied().unwrap_or_default();
        let count = self.kinds.len() as u32;
        let kind = *self.kinds.entry(body.thing.clone()).or_insert(count);
        let same = |p: &&Piece| p.kind == kind && p.body.force == body.force;
        let slot = if row.start == Start::Rows {
            let taken: BTreeSet<u32> = self.pieces.values().filter(same).map(|p| p.slot).collect();
            (0..).find(|n| !taken.contains(n)).unwrap_or(0)
        } else {
            self.pieces.values().filter(|p| same(p) && p.body.at == body.at).count() as u32
        };
        let mut p = Piece {
            dice: Dice::new(self.seed, id),
            kind,
            slot,
            at: body.at,
            vel: [0.0; 2],
            turn: 0.0,
            awake: false,
            standing: false,
            gone: false,
            entered: false,
            arrived: false,
            fresh: true,
            moved: false,
            carried: None,
            carried_at: 0,
            sat_on: Vec::new(),
            takes: 0.0,
            handle: None,
            lift: 0.0,
            mode: Mode::Going,
            on: None,
            dir: 1.0,
            angle: 0.0,
            rate: 0.0,
            clock: 0.0,
            from: body.at,
            to: body.at,
            trail: VecDeque::new(),
            looks: Looks::Front,
            leftward: false,
            lean: 0.0,
            nose: None,
            row,
            body,
        };
        p.at = if row.start == Start::Rows {
            start::brick(&p, slot, [self.wide, self.tall])
        } else {
            start::spot(&p, slot, [self.wide, self.tall])
        };
        self.begin(&mut p, true);
        self.pieces.insert(id, p);
        self.dirty = true;
    }

    /// Gets a thing ready for the way it moves from now on. `new`: it was not there before.
    fn begin(&mut self, p: &mut Piece, new: bool) {
        p.mode = Mode::Going;
        p.on = None;
        p.lift = 0.0;
        p.clock = 0.0;
        p.arrived = false;
        p.standing = false;
        p.awake = p.row.how != How::Fixed && p.body.speed > 0.0;
        match p.row.how {
            How::Fixed => {
                p.vel = [0.0; 2];
                p.turn = 0.0;
            }
            How::Body => {
                if p.row.tilt > 0.0 && !self.pieces.values().any(|o| o.row.tilt > 0.0) {
                    let (sum, n) = self.pieces.values().filter(|o| o.handle.is_some() && !o.gone).fold((p.at[0], 1.0), |(s, n), o| (s + o.at[0], n + 1.0));
                    self.tip = if sum / n > self.wide / 2.0 { 1.0 } else { -1.0 };
                }
                if let Some([l, t, r, b]) = p.body.keep {
                    p.at[0] = keep(p.at[0], l + p.body.size[0] / 2.0, (r - p.body.size[0] / 2.0).max(l + p.body.size[0] / 2.0));
                    p.at[1] = keep(p.at[1], t + p.body.size[1] / 2.0, (b - p.body.size[1] / 2.0).max(t + p.body.size[1] / 2.0));
                } else {
                    if p.row.walls > 0.0 {
                        p.at[0] = keep(p.at[0], p.body.size[0] / 2.0, self.wide - p.body.size[0] / 2.0);
                    }
                    if p.row.floor > 0.0 && p.body.ground != Ground::None {
                        p.at[1] = p.at[1].min(self.tall - p.body.size[1] / 2.0);
                    }
                }
                let kick = p.row.kick * p.body.speed;
                if p.row.start == Start::Burst {
                    // Mostly upwards, so that a burst has somewhere to fall from.
                    let angle = -PI / 2.0 + (p.dice.throw(11) - 0.5) * PI * 1.5;
                    // Evenly over the whole fan, none left out of the middle.
                    let force = kick * p.dice.between(12, 0.04, 1.0).sqrt();
                    p.vel = [cos(angle) * force, sin(angle) * force];
                } else if new {
                    // What rains in from above has been falling for a while already.
                    let fall = if p.at[1] < 0.0 { bodies::terminal_of(p) * 0.5 } else { 0.0 };
                    p.vel = [kick * p.dice.side(11) * p.dice.between(12, 0.5, 1.0), fall];
                }
                let spin = p.row.spin * p.dice.side(13) * p.dice.between(14, 0.4, 1.0) * p.body.speed;
                if new && p.body.shape == Shape::Box {
                    p.turn = p.dice.between(15, -8.0, 8.0) * if p.row.spin > 0.0 { 1.0 } else { 0.0 };
                }
                self.phys.add(p, spin);
            }
            How::Walk => walk::begin(self, p, new),
            How::Bounce => bounce::begin(self, p),
            _ => movers::begin(self, p),
        }
        upright::begin(p);
    }

    /// The word of the picture's row: which way it looks. Said when it is put there, or turns into another one.
    pub fn looks(&mut self, piece: u32, word: &str) {
        let Some(p) = self.pieces.get_mut(&piece) else { return };
        let looks = Looks::read(word);
        if p.looks != looks {
            p.looks = looks;
            p.leftward = looks == Looks::Left;
            p.nose = None;
            upright::face(p);
        }
    }

    pub fn change(&mut self, piece: u32, change: Change) {
        let Some(mut p) = self.pieces.remove(&piece) else { return };
        let mut again = false;
        if let Some(force) = change.force {
            if force != p.body.force {
                p.row = self.rows.get(&force).copied().unwrap_or_default();
                p.body.force = force;
                again = true;
            }
        }
        if let Some(at) = change.at {
            p.body.at = [finite(at[0], p.body.at[0]), finite(at[1], p.body.at[1])];
            p.at = p.body.at;
            p.vel = [0.0; 2];
            p.gone = false;
            p.entered = false;
            p.fresh = true;
            p.trail.clear();
            self.touching.retain(|&(a, b)| a != piece && b != piece);
            again = true;
        }
        if let Some(size) = change.size {
            p.body.size = [finite(size[0], p.body.size[0]).max(2.0), finite(size[1], p.body.size[1]).max(2.0)];
            again |= p.handle.is_some();
        }
        if let Some(goal) = change.goal {
            p.body.goal = Some(goal);
            p.arrived = false;
            p.mode = Mode::Going;
            p.from = p.at;
            p.clock = 0.0;
            p.awake = p.body.speed > 0.0 && p.row.how != How::Fixed;
        }
        if let Some(takes) = change.takes {
            p.takes = finite(takes, 0.0).max(0.0) / 1000.0;
        }
        if let Some(speed) = change.speed {
            let speed = finite(speed, p.body.speed).clamp(0.0, 4.0);
            let was = p.body.speed;
            p.body.speed = speed;
            if let Some(handle) = p.handle {
                self.phys.speed(handle, &p, was);
            } else if was > 0.0 {
                p.vel = [p.vel[0] * speed / was, p.vel[1] * speed / was];
            }
            again |= was == 0.0 && speed > 0.0 && p.handle.is_none();
            p.awake = speed > 0.0 && p.row.how != How::Fixed;
        }
        if again {
            if let Some(handle) = p.handle.take() {
                self.phys.remove(handle);
            }
            if p.row.how == How::Fixed {
                p.turn = 0.0;
            }
            if !p.gone {
                self.begin(&mut p, false);
            }
        }
        self.pieces.insert(piece, p);
        self.dirty = true;
    }

    pub fn remove(&mut self, piece: u32) {
        let Some(p) = self.pieces.remove(&piece) else { return };
        if let Some(handle) = p.handle {
            self.phys.remove(handle);
        }
        // The line closes up behind one that is taken out of it, and opens again if it is put back.
        if self.pieces.values().any(|o| o.row.how == How::Train && o.body.leader == Some(piece)) {
            self.closed.insert(piece, p.body.leader);
        } else if !self.pieces.values().any(|o| o.row.how == How::Train) {
            self.closed.clear();
        }
        self.touching.retain(|&(a, b)| a != piece && b != piece);
        self.phys.begin_anew_when_empty(&self.windows);
        self.dirty = true;
    }

    /// Whoever this is points nowhere any more.
    pub fn forget(&mut self, who: &str) {
        self.dirty |= self.pointers.remove(who).is_some();
    }

    pub fn pointer(&mut self, who: &str, at: [f32; 2], keys: &[String]) {
        if !(at[0].is_finite() && at[1].is_finite()) {
            return;
        }
        let next = Pointer { at, keys: keys.to_vec() };
        let same = self.pointers.get(who).is_some_and(|p| p.at == next.at && p.keys == next.keys);
        self.pointers.insert(who.to_string(), next);
        let minds = |p: &Piece| !p.gone && (matches!(p.row.how, How::Chase | How::Steer) || p.row.fear > 0.0);
        self.dirty |= !same && self.pieces.values().any(minds);
    }

    /// One 120th of a second.
    pub fn step(&mut self) {
        self.ticks += 1;
        if !self.dirty && !self.moving() {
            return;
        }
        self.dirty = false;
        let ids: Vec<u32> = self.pieces.iter().filter(|(_, p)| p.handle.is_none() && !p.gone && p.row.how != How::Fixed && p.body.speed > 0.0).map(|(id, _)| *id).collect();
        if !ids.is_empty() {
            let around = movers::Around::look(self);
            for id in ids {
                let Some(mut p) = self.pieces.remove(&id) else { continue };
                let before = p.at;
                match p.row.how {
                    How::Walk => walk::step(self, &mut p),
                    How::Bounce => bounce::step(self, &mut p, &around),
                    _ => movers::step(self, &mut p, &around),
                }
                if !(p.at[0].is_finite() && p.at[1].is_finite() && p.vel[0].is_finite() && p.vel[1].is_finite()) {
                    p.at = p.body.at;
                    p.vel = [0.0; 2];
                    p.angle = 0.0;
                    p.rate = 0.0;
                }
                upright::after(&mut p, before);
                // These three keep their own speed: the spring and the walker are steered by it.
                if !matches!(p.row.how, How::Walk | How::Bounce | How::Chase) {
                    p.vel = [(p.at[0] - before[0]) / DT, (p.at[1] - before[1]) / DT];
                    p.awake = p.at != before || movers::busy(&p);
                }
                self.pieces.insert(id, p);
            }
        }
        self.phys.step(&mut self.pieces, &self.windows, self.tip, self.ticks, &mut self.happened);
        self.trails();
        self.leaves();
        self.hits();
        self.touches();
    }

    /// The one before in a line, past those that were taken out of it.
    fn leader(&self, mut next: Option<u32>) -> Option<u32> {
        for _ in 0..=self.closed.len() {
            match next {
                Some(id) if !self.pieces.contains_key(&id) => next = self.closed.get(&id).copied().flatten(),
                other => return other,
            }
        }
        None
    }

    /// Those that are followed remember the way they came.
    fn trails(&mut self) {
        let mut needed: BTreeMap<u32, f32> = BTreeMap::new();
        for p in self.pieces.values() {
            if let (How::Train, Some(leader)) = (p.row.how, self.leader(p.body.leader)) {
                let far = p.row.gap * p.body.size[0].max(p.body.size[1]);
                let most = needed.entry(leader).or_insert(0.0);
                *most = most.max(far);
            }
        }
        for (leader, far) in needed {
            let Some(p) = self.pieces.get_mut(&leader) else { continue };
            movers::remember(&mut p.trail, p.at, far);
        }
    }

    pub fn happened(&mut self) -> Vec<Happened> {
        std::mem::take(&mut self.happened)
    }

    pub fn pose(&self, piece: u32) -> Option<Pose> {
        let p = self.pieces.get(&piece)?;
        let awake = p.awake && !p.gone;
        Some(Pose {
            at: [p.at[0], p.at[1] - p.lift],
            turn: upright::turn(p),
            speed: if awake { p.vel } else { [0.0; 2] },
            awake,
            standing: p.standing,
            flip: upright::flip(p),
        })
    }

    /// Does it go where somebody's pointer or keys send it? One that goes after another thing does not.
    pub fn follows_a_hand(&self, piece: u32) -> bool {
        self.pieces.get(&piece).is_some_and(|p| match p.row.how {
            How::Steer => true,
            How::Chase => !matches!(p.body.goal, Some(Goal::Piece(_) | Goal::Point(_))),
            _ => false,
        })
    }

    pub fn under(&self, at: [f32; 2]) -> Option<u32> {
        let holds = |p: &&Piece| {
            let (dx, dy) = (at[0] - p.at[0], at[1] - (p.at[1] - p.lift));
            let [w, h] = p.body.size;
            if p.body.shape == Shape::Round {
                let (x, y) = (dx / w, dy / h);
                return x * x + y * y <= 0.25;
            }
            let angle = -upright::turn(p).to_radians();
            let (c, s) = (cos(angle), sin(angle));
            (dx * c - dy * s).abs() <= w / 2.0 && (dx * s + dy * c).abs() <= h / 2.0
        };
        let front = self.pieces.values().filter(|p| !p.gone).filter(holds).max_by_key(|p| (p.body.front, p.body.piece));
        front.map(|p| p.body.piece)
    }

    pub fn moving(&self) -> bool {
        self.pieces.values().any(|p| p.awake && !p.gone)
    }

    fn time(&self) -> f32 {
        self.ticks as f32 * DT
    }
}

#[cfg(test)]
mod tests;
