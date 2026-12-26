//! Which way up a picture is, and which way it looks, while something moves it along. Every force comes through
//! here, so that nothing swims on its head or runs backwards. What tumbles by its own weight is left to Rapier.

use super::num::{atan2, cos, keep, long, sin};
use super::row::How;
use super::{Mode, Piece, DT};

/// The way a picture looks as it was drawn: one word in its row.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub enum Looks {
    /// It has an up and no side: a face, a cake. It stays upright and is never mirrored.
    #[default]
    Front,
    /// Seen from the side. It is mirrored when it goes the other way, and only leans with its path.
    Right,
    Left,
    /// It leads with a nose, at so many degrees clockwise from the right. It turns all the way round to do so.
    Nose(f32),
    /// No up and no side: a coin, a ball. It turns as the force says.
    Free,
}

impl Looks {
    pub fn read(word: &str) -> Looks {
        match word {
            "right" => Looks::Right,
            "left" => Looks::Left,
            "down-right" => Looks::Nose(45.0),
            "down" => Looks::Nose(90.0),
            "down-left" => Looks::Nose(135.0),
            "up-left" => Looks::Nose(225.0),
            "up" => Looks::Nose(270.0),
            "up-right" => Looks::Nose(315.0),
            "none" => Looks::Free,
            _ => Looks::Front,
        }
    }
}

/// The most a picture that has an up leans from the level, unless it stands on an edge.
const LEAN: f32 = 35.0;

fn wrap(degrees: f32) -> f32 {
    degrees - (degrees / 360.0).round() * 360.0
}

/// Is it something else than a hand, its own weight or a string that says how it stands?
fn carried_along(p: &Piece) -> bool {
    p.handle.is_none() && !matches!(p.row.how, How::Fixed | How::Body | How::Swing)
}

fn goes_round(p: &Piece) -> bool {
    p.row.how == How::Path && p.row.round > 0.0
}

/// After a force has set it on its way.
pub(super) fn begin(p: &mut Piece) {
    p.nose = None;
    p.lean = if p.row.how == How::Walk || goes_round(p) { p.turn } else { 0.0 };
    face(p);
}

/// The side it goes to, where that is known before its first step, so that its first picture is already right.
pub(super) fn face(p: &mut Piece) {
    if goes_round(p) {
        // Round the edges it always goes the same way over its own feet.
        p.leftward = true;
    } else if p.row.how == How::Path && (p.to[0] - p.from[0]).abs() > 1.0 {
        p.leftward = p.to[0] < p.from[0];
    }
}

/// After a force has moved it one step from `before`.
pub(super) fn after(p: &mut Piece, before: [f32; 2]) {
    let way = [(p.at[0] - before[0]) / DT, (p.at[1] - before[1]) / DT];
    let speed = long(way);
    // Slower than this it is as good as standing: it does not turn round for a tremble.
    let least = p.body.size[0].max(p.body.size[1]) * 0.1;
    if let Looks::Nose(_) = p.looks {
        if speed > least {
            let to = atan2(way[1], way[0]).to_degrees();
            p.nose = Some(match p.nose {
                // Turned right back, as off a wall, it is there at once.
                Some(was) if wrap(to - was).abs() < 100.0 => was + wrap(to - was) * (14.0 * DT),
                _ => to,
            });
        }
        return;
    }
    // What it stands on: the wall it climbs, the edge it goes round, or else the level.
    let floor = match p.row.how {
        How::Walk if p.mode == Mode::Climbing => -90.0 * p.dir,
        _ if goes_round(p) => p.turn,
        _ => 0.0,
    };
    let (c, s) = (cos(floor.to_radians()), sin(floor.to_radians()));
    let (along, down) = (way[0] * c + way[1] * s, way[1] * c - way[0] * s);
    let was = p.leftward;
    // Nearly straight up or down it keeps the side it has.
    if along.abs() > (speed * 0.08).max(least) {
        p.leftward = along < 0.0;
    }
    let side = if p.leftward { -1.0 } else { 1.0 };
    p.lean = if p.row.how == How::Walk || goes_round(p) {
        p.turn
    } else if matches!(p.row.how, How::Blow | How::Bounce) {
        // These spin what they carry. What has an up rocks instead.
        20.0 * sin(p.turn.to_radians())
    } else if p.row.face > 0.0 {
        let mirrored = if was == p.leftward { p.lean } else { -p.lean };
        let want = if speed > least { atan2(down, along.abs()).to_degrees() * side } else { mirrored };
        mirrored + (keep(want, -LEAN, LEAN) - mirrored) * (14.0 * DT)
    } else {
        keep(wrap(p.turn), -LEAN, LEAN)
    };
}

/// How it is turned on the screen.
pub(super) fn turn(p: &Piece) -> f32 {
    if !carried_along(p) {
        return p.turn;
    }
    match p.looks {
        Looks::Free => p.turn,
        Looks::Nose(at) => p.nose.map_or(0.0, |to| wrap(to - at)),
        _ => p.lean,
    }
}

/// Is it to be drawn as in a mirror?
pub(super) fn flip(p: &Piece) -> bool {
    match p.looks {
        Looks::Right => p.leftward,
        Looks::Left => !p.leftward,
        _ => false,
    }
}
