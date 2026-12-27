//! What meets what, and what has gone past an edge.

use std::collections::BTreeMap;

use super::{num, Edge, Happened, How, Piece, Shape, World};

impl World {
    pub(super) fn leaves(&mut self) {
        let (wide, tall) = (self.wide, self.tall);
        for (id, p) in &mut self.pieces {
            if p.gone || !p.awake {
                continue;
            }
            let [w, h] = [p.body.size[0] / 2.0, p.body.size[1] / 2.0];
            let [x, y] = p.at;
            if x + w > 0.0 && x - w < wide && y + h > 0.0 && y - h < tall {
                p.entered = true;
                continue;
            }
            let gravity = matches!(p.row.how, How::Body | How::Walk | How::Swing);
            let edge = if y - h >= tall {
                Edge::Bottom
            } else if x + w <= 0.0 && (p.entered || p.vel[0] < 0.0) {
                Edge::Left
            } else if x - w >= wide && (p.entered || p.vel[0] > 0.0) {
                Edge::Right
            } else if y + h <= 0.0 && !gravity && (p.entered || p.vel[1] < 0.0) {
                Edge::Top
            } else {
                continue;
            };
            self.happened.push(Happened::Leaves(*id, edge));
            p.gone = true;
            p.awake = false;
            p.standing = false;
            if let Some(handle) = p.handle.take() {
                self.phys.remove(handle);
            }
        }
    }

    /// Two things of different names that begin to overlap. Heaps of one kind do not report themselves.
    pub(super) fn touches(&mut self) {
        let mut kinds: BTreeMap<u32, Vec<u32>> = BTreeMap::new();
        for (id, p) in self.pieces.iter().filter(|(_, p)| !p.gone) {
            kinds.entry(p.kind).or_default().push(*id);
        }
        let stirs = |p: &Piece| p.awake || p.fresh || p.moved;
        let mut touching = std::mem::take(&mut self.touching);
        let pieces = &self.pieces;
        touching.retain(|&(a, b)| match (pieces.get(&a), pieces.get(&b)) {
            (Some(a), Some(b)) => !a.gone && !b.gone && overlap(a, a.at, b, b.at),
            _ => false,
        });
        let mut new = Vec::new();
        if kinds.len() > 1 {
            for (&a, p) in pieces.iter().filter(|(_, p)| !p.gone && stirs(p)) {
                for (_, others) in kinds.iter().filter(|(kind, _)| **kind != p.kind) {
                    for &b in others {
                        let other = &pieces[&b];
                        // Seen from the other side already.
                        if (b < a && stirs(other)) || !meets(p, other) || self.linked(a, b) {
                            continue;
                        }
                        if !touching.contains(&(a.min(b), a.max(b))) {
                            new.push((a, b, p.fresh || other.fresh));
                        }
                    }
                }
            }
        }
        for (a, b, silent) in new {
            if touching.insert((a.min(b), a.max(b))) && !silent {
                self.happened.push(Happened::Touch(a, b));
            }
        }
        self.touching = touching;
        // Those only just put down remember what they lie on, for as long as they lie on it.
        let mut riding: Vec<(u32, u32)> = Vec::new();
        for (&id, p) in self.pieces.iter().filter(|(_, p)| !p.sat_on.is_empty() || p.fresh) {
            let lies_on = |other: &u32| self.pieces.get(other).is_some_and(|o| !o.gone && overlap(p, p.at, o, o.at));
            if p.fresh {
                let mine = self.touching.iter().filter_map(|&(a, b)| if a == id { Some(b) } else if b == id { Some(a) } else { None });
                riding.extend(mine.filter(lies_on).map(|other| (id, other)));
            } else {
                riding.extend(p.sat_on.iter().filter(|other| lies_on(other)).map(|&other| (id, other)));
            }
        }
        for p in self.pieces.values_mut() {
            p.sat_on.clear();
        }
        for (id, other) in riding {
            if let Some(p) = self.pieces.get_mut(&id) {
                p.sat_on.push(other);
            }
        }
        for p in self.pieces.values_mut() {
            p.fresh = false;
            p.moved = false;
            p.carried = None;
        }
    }

    /// The front of a line lies on the next few in it all the time. That is no touch.
    fn linked(&self, a: u32, b: u32) -> bool {
        let near = |mut from: u32, to: u32| {
            (0..3).any(|_| {
                let in_line = self.pieces.get(&from).filter(|p| p.row.how == How::Train);
                let next = in_line.and_then(|p| self.leader(p.body.leader));
                from = next.unwrap_or(from);
                next == Some(to)
            })
        };
        near(a, b) || near(b, a)
    }
}

/// The places a carried thing went through since the last step, close enough together that nothing fits between.
pub(super) fn sweep(p: &Piece) -> impl Iterator<Item = [f32; 2]> + '_ {
    let from = p.carried.unwrap_or(p.at);
    let way = num::minus(p.at, from);
    let parts = (num::long(way) / (p.body.size[0].min(p.body.size[1]) / 2.0).max(4.0)).ceil().clamp(1.0, 48.0) as u32;
    (0..=parts).map(move |i| [from[0] + way[0] * i as f32 / parts as f32, from[1] + way[1] * i as f32 / parts as f32])
}

fn meets(a: &Piece, b: &Piece) -> bool {
    match (a.carried, b.carried) {
        (Some(_), _) => sweep(a).any(|at| overlap(a, at, b, b.at)),
        (_, Some(_)) => sweep(b).any(|at| overlap(a, a.at, b, at)),
        _ => overlap(a, a.at, b, b.at),
    }
}

pub(super) fn overlap(a: &Piece, a_at: [f32; 2], b: &Piece, b_at: [f32; 2]) -> bool {
    const MARGIN: f32 = 2.0;
    let (dx, dy) = ((a_at[0] - b_at[0]).abs(), (a_at[1] - b_at[1]).abs());
    let half = |p: &Piece| [p.body.size[0] / 2.0, p.body.size[1] / 2.0];
    let ([aw, ah], [bw, bh]) = (half(a), half(b));
    if dx > aw + bw + MARGIN || dy > ah + bh + MARGIN {
        return false;
    }
    match (a.body.shape, b.body.shape) {
        (Shape::Box, Shape::Box) => true,
        (Shape::Round, Shape::Round) => {
            let far = (aw + ah) / 2.0 + (bw + bh) / 2.0 + MARGIN;
            dx * dx + dy * dy <= far * far
        }
        (shape, _) => {
            let (round, [w, h]) = if shape == Shape::Round { ((aw + ah) / 2.0, [bw, bh]) } else { ((bw + bh) / 2.0, [aw, ah]) };
            let (x, y) = ((dx - w).max(0.0), (dy - h).max(0.0));
            x * x + y * y <= (round + MARGIN) * (round + MARGIN)
        }
    }
}
