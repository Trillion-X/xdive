//! What falls, piles and rolls: Rapier, plus the air, which Rapier knows nothing about.

use std::collections::{BTreeMap, BTreeSet};

use rapier2d::prelude::*;

use super::num::{cos, keep, sin, TAU};
use super::{Ground, Happened, Piece, Shape, Window, DT};

const THINGS: Group = Group::GROUP_1;
const FLOOR: Group = Group::GROUP_2;
const WALLS: Group = Group::GROUP_3;
const TOPS: Group = Group::GROUP_4;

/// What a collider is, kept in its `user_data`.
const PIECE: u128 = 1 << 96;
const WINDOW_TOP: u128 = 2 << 96;
const SCREEN: u128 = 3 << 96;

/// Deep enough that nothing gets through it in one step.
const THICK: f32 = 30.0;
pub(super) const FASTEST: f32 = 3000.0;

/// A window holds what is on top of it and lets through what comes from below, so that nothing is ever
/// squeezed out of a window that opens around it.
struct OnlyFromAbove;

impl PhysicsHooks for OnlyFromAbove {
    fn modify_solver_contacts(&self, context: &mut ContactModificationContext) {
        let (a, b) = (&context.colliders[context.collider1], &context.colliders[context.collider2]);
        let (top, thing) = if a.user_data >> 96 == 2 { (a, b) } else { (b, a) };
        if thing.translation().y > f32::from_bits((top.user_data >> 32) as u32) {
            if let ModifiableContacts::Rigid(contacts) = &mut context.contacts {
                contacts.solver_contacts.clear();
            }
        }
    }
}

pub(super) struct Phys {
    world: PhysicsWorld,
    screen: [ColliderHandle; 3],
    tops: BTreeMap<u32, ColliderHandle>,
    wide: f32,
    tall: f32,
    still_for: u32,
    /// Something was in it since it was new.
    used: bool,
}

fn places(wide: f32, tall: f32) -> [(Vector, Vector); 3] {
    [
        (Vector::new(wide / 2.0 + 4000.0, 200.0), Vector::new(wide / 2.0, tall + 200.0)),
        (Vector::new(200.0, 20000.0), Vector::new(-200.0, tall - 19600.0)),
        (Vector::new(200.0, 20000.0), Vector::new(wide + 200.0, tall - 19600.0)),
    ]
}

impl Phys {
    pub fn new(wide: f32, tall: f32) -> Phys {
        let mut world = PhysicsWorld::new();
        // Gravity is one point a second each second, and each thing scales it by its row.
        world.gravity = Vector::new(0.0, 1.0);
        world.integration_parameters.dt = DT;
        world.integration_parameters.length_unit = 60.0;
        let mut screen = [ColliderHandle::invalid(); 3];
        for (i, (half, at)) in places(wide, tall).into_iter().enumerate() {
            let group = if i == 0 { FLOOR } else { WALLS };
            let collider = ColliderBuilder::cuboid(half.x, half.y)
                .translation(at)
                .friction(0.8)
                .user_data(SCREEN)
                .collision_groups(InteractionGroups::new(group, THINGS, InteractionTestMode::And));
            screen[i] = world.insert_collider(collider, None);
        }
        Phys { world, screen, tops: BTreeMap::new(), wide, tall, still_for: 0, used: false }
    }

    /// Rapier keeps room for the biggest heap it ever held, and the places of all that came before. With nothing left in it
    /// it begins anew: the memory comes back, and what falls next falls the same whatever fell before.
    pub fn begin_anew_when_empty(&mut self, windows: &[Window]) {
        if self.used && self.world.bodies.is_empty() {
            *self = Phys::new(self.wide, self.tall);
            self.windows(windows);
        }
    }

    pub fn size(&mut self, wide: f32, tall: f32) {
        (self.wide, self.tall) = (wide, tall);
        for (handle, (half, at)) in self.screen.iter().zip(places(wide, tall)) {
            let collider = &mut self.world.colliders[*handle];
            collider.set_shape(SharedShape::cuboid(half.x, half.y));
            collider.set_translation(at);
        }
    }

    pub fn windows(&mut self, windows: &[Window]) {
        let gone: Vec<u32> = self.tops.keys().filter(|id| !windows.iter().any(|w| w.id == **id)).copied().collect();
        for id in gone {
            if let Some(handle) = self.tops.remove(&id) {
                self.world.remove_collider(handle);
            }
        }
        for window in windows {
            let [x, y, wide, _] = window.rect;
            let at = Vector::new(x + wide / 2.0, y + THICK / 2.0);
            let data = WINDOW_TOP | (u128::from(y.to_bits()) << 32) | u128::from(window.id);
            match self.tops.get(&window.id) {
                Some(handle) => {
                    let collider = &mut self.world.colliders[*handle];
                    if collider.user_data != data || collider.translation() != at {
                        collider.set_shape(SharedShape::cuboid(wide / 2.0, THICK / 2.0));
                        collider.set_translation(at);
                        collider.user_data = data;
                    }
                }
                None => {
                    let collider = ColliderBuilder::cuboid(wide / 2.0, THICK / 2.0)
                        .translation(at)
                        .friction(0.7)
                        .user_data(data)
                        .active_hooks(ActiveHooks::MODIFY_SOLVER_CONTACTS)
                        .collision_groups(InteractionGroups::new(TOPS, THINGS, InteractionTestMode::And));
                    let handle = self.world.insert_collider(collider, None);
                    self.tops.insert(window.id, handle);
                }
            }
        }
    }

    pub fn add(&mut self, p: &mut Piece, spin: f32) {
        let row = p.row;
        let [w, h] = p.body.size;
        let mut holds = Group::NONE;
        if row.pieces > 0.0 {
            holds |= THINGS;
        }
        if p.body.ground != Ground::None {
            if row.floor > 0.0 {
                holds |= FLOOR;
            }
            if row.walls > 0.0 {
                holds |= WALLS;
            }
        }
        if p.body.ground == Ground::Windows {
            holds |= TOPS;
        }
        let collider = match p.body.shape {
            Shape::Box => {
                let edge = w.min(h) * 0.15;
                ColliderBuilder::round_cuboid(w / 2.0 - edge, h / 2.0 - edge, edge)
            }
            Shape::Round => {
                // A little smaller than the picture, so that a heap looks packed. Flat sides keep it a heap.
                let radius = (w + h) / 4.0 * 0.91;
                let sides = row.corners as u32;
                let points: Vec<Vector> = (0..sides).map(|i| i as f32 / sides as f32 * TAU).map(|a| Vector::new(cos(a) * radius, sin(a) * radius)).collect();
                let many_sided = if sides >= 3 { ColliderBuilder::convex_hull(&points) } else { None };
                many_sided.unwrap_or_else(|| ColliderBuilder::ball(radius))
            }
        };
        let collider = collider
            .mass(p.body.weight)
            .friction(row.friction)
            .restitution((p.body.bounce * row.springy).clamp(0.0, 0.9))
            .user_data(PIECE | u128::from(p.body.piece))
            .collision_groups(InteractionGroups::new(THINGS, holds, InteractionTestMode::And));
        let body = RigidBodyBuilder::dynamic()
            .translation(Vector::new(p.at[0], p.at[1]))
            .rotation(p.turn.to_radians())
            .linvel(Vector::new(p.vel[0], p.vel[1]))
            .angvel(spin)
            .gravity_scale(pull_of(p))
            .angular_damping(row.roll_drag * 0.2);
        let (handle, _) = self.world.insert(body, collider);
        self.used = true;
        p.handle = Some(handle);
        p.awake = p.body.speed > 0.0;
        self.still_for = 0;
    }

    fn neighbours(&self, handle: RigidBodyHandle) -> Vec<RigidBodyHandle> {
        let Some(body) = self.world.bodies.get(handle) else { return Vec::new() };
        let mut near = Vec::new();
        for &collider in body.colliders() {
            for pair in self.world.narrow_phase.contact_pairs_with(collider) {
                let other = if pair.collider1 == collider { pair.collider2 } else { pair.collider1 };
                near.extend(self.world.colliders.get(other).and_then(Collider::parent));
            }
        }
        near
    }

    pub fn remove(&mut self, handle: RigidBodyHandle) {
        let near = self.neighbours(handle);
        self.world.remove_body_with_colliders(handle, true);
        for other in near {
            self.world.wake_up(other, true);
        }
        self.still_for = 0;
    }

    pub fn wake(&mut self, p: &Piece) {
        if let Some(handle) = p.handle {
            self.world.wake_up(handle, true);
            self.still_for = 0;
        }
    }

    /// Moves a thing with whatever it stands on.
    pub fn carry(&mut self, p: &mut Piece, by: [f32; 2]) {
        let Some(handle) = p.handle else { return };
        p.at = [p.at[0] + by[0], p.at[1] + by[1]];
        p.awake = p.body.speed > 0.0;
        self.world.bodies[handle].set_translation(Vector::new(p.at[0], p.at[1]), true);
        self.wake(p);
    }

    /// Sends a thing off, tumbling the way it is thrown.
    pub fn throw(&mut self, p: &Piece, way: [f32; 2]) {
        let Some(handle) = p.handle else { return };
        let body = &mut self.world.bodies[handle];
        body.set_linvel(Vector::new(way[0], way[1]), true);
        body.set_angvel(way[0] / p.body.size[0].max(8.0) * 0.4, true);
        self.wake(p);
    }

    /// Puts a thing where a hand has it.
    pub fn place(&mut self, p: &Piece) {
        let Some(handle) = p.handle else { return };
        let body = &mut self.world.bodies[handle];
        body.set_translation(Vector::new(p.at[0], p.at[1]), true);
        body.set_linvel(Vector::new(p.vel[0], p.vel[1]), true);
        self.wake(p);
    }

    pub fn speed(&mut self, handle: RigidBodyHandle, p: &Piece, was: f32) {
        let body = &mut self.world.bodies[handle];
        body.set_gravity_scale(pull_of(p), true);
        let by = if was > 0.0 { p.body.speed / was } else { 0.0 };
        body.set_linvel(body.linvel() * by, true);
        body.set_angvel(body.angvel() * by, true);
        self.wake(p);
    }

    pub fn nudge(&mut self, p: &Piece, by: [f32; 2]) {
        let Some(handle) = p.handle else { return };
        let body = &mut self.world.bodies[handle];
        let speed = body.linvel() + Vector::new(by[0], by[1]);
        body.set_linvel(speed, true);
        self.wake(p);
    }

    /// Every pair that touches, as (what is below, what is on it).
    fn holding(&self) -> Vec<(u128, u128)> {
        let mut pairs = Vec::new();
        for pair in self.world.narrow_phase.contact_pairs() {
            let Some(manifold) = pair.solver_manifolds().iter().find(|m| !m.data.solver_contacts.is_empty()) else { continue };
            // A thing taken away since the last step is still listed here.
            let (Some(a), Some(b)) = (self.world.colliders.get(pair.collider1), self.world.colliders.get(pair.collider2)) else { continue };
            let (a, b) = (a.user_data, b.user_data);
            // The normal goes from the first to the second, and down is positive.
            if manifold.data.normal.y > 0.5 {
                pairs.push((b, a));
            } else if manifold.data.normal.y < -0.5 {
                pairs.push((a, b));
            }
        }
        pairs
    }

    /// What stands on a window, directly or on top of others.
    pub fn riders(&self, window: u32) -> Vec<u32> {
        let holding = self.holding();
        let is_top = |data: u128| data >> 96 == 2 && data as u32 == window;
        let mut up: BTreeSet<u32> = holding.iter().filter(|(below, above)| is_top(*below) && above >> 96 == 1).map(|(_, above)| *above as u32).collect();
        loop {
            let more: Vec<u32> = holding
                .iter()
                .filter(|(below, above)| below >> 96 == 1 && above >> 96 == 1 && up.contains(&(*below as u32)) && !up.contains(&(*above as u32)))
                .map(|(_, above)| *above as u32)
                .collect();
            if more.is_empty() {
                return up.into_iter().collect();
            }
            up.extend(more);
        }
    }

    pub fn step(&mut self, pieces: &mut BTreeMap<u32, Piece>, windows: &[Window], tip: f32, ticks: u64, happened: &mut Vec<Happened>) {
        let t = ticks as f32 * DT;
        let mut awake = false;
        for p in pieces.values_mut() {
            let Some(handle) = p.handle else { continue };
            let body = &mut self.world.bodies[handle];
            if body.is_sleeping() || p.body.speed <= 0.0 {
                continue;
            }
            awake = true;
            let row = p.row;
            let mut v = body.linvel();
            let mut spin = body.angvel();
            let light = (1.0 - p.body.weight).clamp(0.0, 1.0);
            if !p.standing {
                let mut terminal = terminal_of(p);
                let drifts = p.dice.noise(21, t * 0.8);
                if light > 0.0 && row.flutter > 0.0 {
                    // Paper slides one way, stalls, tips and slides back, never twice in the same time.
                    let beat = p.dice.between(24, 0.5, 1.0) * (1.0 + 0.4 * p.dice.noise(25, t * 0.7)) * p.body.speed;
                    p.rate += TAU * beat * DT;
                    let swing = sin(p.rate + p.dice.throw(26) * TAU);
                    let far = row.flutter * light * 0.26 * (0.8 + 0.4 * p.dice.noise(27, t * 0.5));
                    // What was flung out keeps flying for a while before the air has it.
                    let hold = if v.x.abs() > far * 2.0 { 1.0 } else { light * 6.0 };
                    v.x += (far * swing + drifts * row.flutter * 0.05 - v.x) * hold * DT;
                    let lean = super::num::atan2(body.rotation().im, body.rotation().re);
                    spin += ((swing * light * 0.8 - lean) * 9.0 - spin) * light * 7.0 * DT;
                    terminal *= 1.0 - light * 0.55 * swing * swing;
                } else {
                    v.x += drifts * row.flutter * 0.12 * DT;
                }
                if v.y > terminal {
                    v.y -= (v.y - terminal) * (8.0 * DT);
                }
            }
            v *= 1.0 / (1.0 + row.drag * p.body.speed * (1.0 + light * 2.0) * DT);
            v.x += row.tilt * row.gravity * tip * DT;
            if let Some(window) = p.on.filter(|_| p.standing && row.slide > 0.0).and_then(|id| windows.iter().find(|w| w.id == id)) {
                let off = if p.at[0] < window.rect[0] + window.rect[2] / 2.0 { -1.0 } else { 1.0 };
                v.x += off * row.slide * p.body.speed * DT;
                spin += off * row.slide / p.body.size[0].max(8.0) * DT;
            }
            let fast = (v.x * v.x + v.y * v.y).sqrt();
            if fast > FASTEST {
                v *= FASTEST / fast;
            }
            // What lies almost still is calmed, or a big heap trembles for ever.
            let calm = if p.standing && fast < 30.0 && row.tilt == 0.0 { 5.0 } else { 0.0 };
            body.set_linear_damping(calm);
            body.set_angular_damping(row.roll_drag * if p.standing { 1.0 } else { 0.1 } + calm);
            body.set_linvel(v, false);
            body.set_angvel(spin, false);
        }
        self.world.step_with_events(&OnlyFromAbove, &());
        if !awake && self.world.islands.active_bodies().next().is_none() {
            return;
        }
        let holding = self.holding();
        let mut stands: BTreeMap<u32, Option<u32>> = BTreeMap::new();
        for (below, above) in holding {
            if above >> 96 == 1 {
                let on = stands.entry(above as u32).or_insert(None);
                if below >> 96 == 2 {
                    *on = Some(below as u32);
                }
            }
        }
        let mut quiet = true;
        for (id, p) in pieces.iter_mut() {
            let Some(handle) = p.handle else { continue };
            let body = &mut self.world.bodies[handle];
            let mut at = body.translation();
            let [w, h] = p.body.size;
            // Whatever a player has to reach stays clear of the menu bar, the Dock and the edges.
            let mut rested_on_safe = false;
            if let Some([l, t, r, b]) = p.body.keep {
                let (lo_x, hi_x) = (l + w / 2.0, (r - w / 2.0).max(l + w / 2.0));
                let (lo_y, hi_y) = (t + h / 2.0, (b - h / 2.0).max(t + h / 2.0));
                let mut v = body.linvel();
                let mut clamped = false;
                if at.x < lo_x { at.x = lo_x; if v.x < 0.0 { v.x = 0.0; } clamped = true; }
                else if at.x > hi_x { at.x = hi_x; if v.x > 0.0 { v.x = 0.0; } clamped = true; }
                if at.y < lo_y { at.y = lo_y; if v.y < 0.0 { v.y = 0.0; } clamped = true; }
                else if at.y > hi_y {
                    at.y = hi_y;
                    if v.y > 0.0 { v.y = 0.0; v.x *= 0.85; }
                    clamped = true;
                    rested_on_safe = true;
                }
                if clamped {
                    body.set_translation(at, true);
                    body.set_linvel(v, true);
                }
            } else if p.row.floor > 0.0 && p.body.ground != Ground::None && at.y > self.tall {
                at = Vector::new(if p.row.walls > 0.0 { keep(at.x, w / 2.0, self.wide - w / 2.0) } else { at.x }, self.tall - h / 2.0);
                body.set_translation(at, true);
                body.set_linvel(Vector::new(body.linvel().x, 0.0), true);
            }
            let v = body.linvel();
            if !(at.x.is_finite() && at.y.is_finite() && v.x.is_finite() && v.y.is_finite()) {
                at = Vector::new(p.body.at[0], p.body.at[1].min(self.tall - h / 2.0));
                body.set_translation(at, true);
                body.set_linvel(Vector::new(0.0, 0.0), true);
                body.set_angvel(0.0, true);
                continue;
            }
            let rotation = body.rotation();
            let turn = super::num::atan2(rotation.im, rotation.re).to_degrees();
            p.turn += turn - p.turn - ((turn - p.turn) / 360.0).round() * 360.0;
            p.at = [at.x, at.y];
            p.vel = [v.x, v.y];
            let asleep = body.is_sleeping();
            let was_awake = p.awake;
            p.awake = !asleep && p.body.speed > 0.0;
            if p.awake || was_awake {
                let rest = stands.get(id);
                p.standing = rest.is_some() || rested_on_safe || (asleep && p.standing);
                p.on = rest.copied().flatten().or(if asleep { p.on } else { None });
            }
            let fast = (v.x * v.x + v.y * v.y).sqrt();
            if p.awake && (!p.standing || fast > 14.0 || body.angvel().abs() * w > 30.0) {
                quiet = false;
            }
            if p.standing && fast < 40.0 && !p.arrived {
                p.arrived = true;
                happened.push(Happened::Lands(*id));
            } else if fast > 350.0 {
                p.arrived = false;
            }
        }
        // A heap of hundreds trembles by a hair long after it looks still. Then it is told to sleep.
        self.still_for = if quiet { self.still_for + 1 } else { 0 };
        if self.still_for > 90 {
            for p in pieces.values_mut() {
                if let Some(handle) = p.handle.filter(|_| p.awake) {
                    self.world.bodies[handle].sleep();
                    p.awake = false;
                    p.vel = [0.0; 2];
                }
            }
        }
    }
}

/// The fastest this thing falls through the air.
pub(super) fn terminal_of(p: &Piece) -> f32 {
    p.row.terminal * p.body.weight.clamp(0.12, 1.5) * p.body.speed.min(2.0) * p.dice.between(23, 0.85, 1.15)
}

/// How hard a thing is pulled down. Twice the speed falls faster, but not four times as fast, or it would jump
/// through the floor.
fn pull_of(p: &Piece) -> f32 {
    let pull = p.row.gravity * (p.body.speed * p.body.speed.sqrt()).min(4.0);
    // However slow, not so faint that a thing is taken to be at rest in mid-air.
    if pull > 0.0 { pull.max(60.0) } else { 0.0 }
}
