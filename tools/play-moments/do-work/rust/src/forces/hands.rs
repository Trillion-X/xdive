//! What a person does to things: flicks them, or swings one of them at the others.

use super::meet::{overlap, sweep};
use super::{bodies, bounce, movers, num, How, Mode, Piece, Shape, World, DT};

impl World {
    /// Throws a thing that has weight, `way` in points a second. One without, or that follows something, stays.
    pub fn push(&mut self, piece: u32, way: [f32; 2]) {
        if !(way[0].is_finite() && way[1].is_finite()) {
            return;
        }
        let way = if num::long(way) > bodies::FASTEST { num::as_long(way, bodies::FASTEST) } else { way };
        let Some(p) = self.pieces.get_mut(&piece) else { return };
        if p.gone || p.body.speed <= 0.0 {
            return;
        }
        match p.row.how {
            How::Body => self.phys.throw(p, way),
            How::Walk => {
                p.mode = Mode::Falling;
                p.on = None;
                p.vel = way;
            }
            How::Swing => movers::knock(p, way),
            How::Bounce => bounce::hit(p, way),
            _ => return,
        }
        p.standing = false;
        p.arrived = false;
        p.awake = true;
        self.dirty = true;
    }

    /// Moves a thing that sits in a hand or on another thing. What it meets on the way, it has hit.
    pub fn carry(&mut self, piece: u32, at: [f32; 2]) {
        let ticks = self.ticks;
        let Some(p) = self.pieces.get_mut(&piece) else { return };
        if !(at[0].is_finite() && at[1].is_finite()) || at == p.at {
            return;
        }
        // A hand reports less often than the world steps, so its speed is over the time since it last did.
        let fresh = ticks.saturating_sub(p.carried_at) > 12;
        let since = ticks.saturating_sub(p.carried_at).clamp(1, 12) as f32 * DT;
        let speed = num::minus(at, p.at).map(|v| v / since);
        p.vel = if fresh { speed } else { [(p.vel[0] + speed[0]) / 2.0, (p.vel[1] + speed[1]) / 2.0] };
        p.carried = p.carried.or(Some(p.at));
        p.carried_at = ticks;
        p.at = at;
        p.body.at = at;
        p.from = at;
        p.moved = true;
        p.gone = false;
        if p.handle.is_some() {
            self.phys.place(p);
        }
        self.dirty = true;
    }

    /// What a swung thing meets is thrown the way the hand goes.
    pub(super) fn hits(&mut self) {
        let hands: Vec<u32> = self.pieces.iter().filter(|(_, p)| p.carried.is_some() && !p.gone).map(|(id, _)| *id).collect();
        for id in hands {
            let hand = &self.pieces[&id];
            let fast = num::long(hand.vel);
            if fast < 150.0 || hand.fresh {
                continue;
            }
            let thrown: Vec<(u32, [f32; 2])> = self
                .pieces
                .iter()
                .filter(|(other, o)| **other != id && !hand.sat_on.contains(other) && !o.gone && o.carried.is_none() && matches!(o.row.how, How::Body | How::Walk | How::Bounce | How::Swing))
                .filter_map(|(other, o)| {
                    let at = sweep(hand).find(|at| overlap(hand, *at, o, o.at))?;
                    let away = away_from(hand, at, o.at);
                    // Only what the hand is still catching up with: once it flies ahead it is not hit again.
                    let closing = (hand.vel[0] - o.vel[0]) * away[0] + (hand.vel[1] - o.vel[1]) * away[1] > 100.0;
                    closing.then(|| (*other, [hand.vel[0] * 1.1 + away[0] * fast * 0.35, hand.vel[1] * 1.1 + away[1] * fast * 0.35]))
                })
                .collect();
            for (other, way) in thrown {
                self.push(other, way);
            }
        }
    }
}

/// Which way a blow sends something: straight out of the face of a box that is nearest, or out from the middle.
/// From the middle alone, a swing with the end of a long bat would push sideways only.
fn away_from(hand: &Piece, at: [f32; 2], other: [f32; 2]) -> [f32; 2] {
    let off = num::minus(other, at);
    if hand.body.shape == Shape::Box {
        let [w, h] = [hand.body.size[0] / 2.0, hand.body.size[1] / 2.0];
        let out = [off[0] - num::keep(off[0], -w, w), off[1] - num::keep(off[1], -h, h)];
        if num::long(out) > 0.5 {
            return num::as_long(out, 1.0);
        }
    }
    num::as_long(off, 1.0)
}
