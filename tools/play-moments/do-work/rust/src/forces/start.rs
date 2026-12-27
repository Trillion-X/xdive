//! Where a new thing begins, when many are put at one point.

use super::num::{cos, keep, sin, TAU};
use super::row::{How, Start};
use super::Piece;

/// `slot` is how many of the same are there already, `room` is the screen.
pub(super) fn spot(p: &Piece, slot: u32, room: [f32; 2]) -> [f32; 2] {
    let [w, h] = p.body.size;
    let [left, top, wide, tall] = p.body.place;
    let at = p.body.at;
    let centred = (at[0] - left - wide / 2.0).abs() < 1.5;
    let middle = centred && (at[1] - top - tall / 2.0).abs() < 1.5;
    let n = slot as f32;
    // Golden steps put neighbours in time far apart in space, so a rain looks even and never like a queue.
    let even = (n * 0.618_034 + p.dice.throw(1) * 0.2).fract() - 0.5;
    let big = w.max(h);
    let spread = p.row.spread;
    let sunflower = || {
        let (angle, far) = (n * 2.399_963, n.sqrt() * big * 0.8);
        [at[0] + cos(angle) * far, at[1] + sin(angle) * far]
    };
    match p.row.start {
        Start::Rain | Start::Heap => {
            // Asked for the middle or the top, rain comes from all across. Asked for a point, it pours there.
            let (x, y) = if centred && at[1] <= top + tall / 2.0 + 1.5 {
                // What falls slowly starts closer, so that it is as long in coming as what falls fast.
                let slow = keep(super::bodies::terminal_of(p) / 1400.0, 0.1, 1.2);
                (left + wide * (0.5 + spread * even), -h - (n * h * 0.22 + p.dice.throw(2) * (h * 2.0 + 260.0)) * slow)
            } else {
                let narrow = ((n + 1.0).sqrt() * big * 1.1).min(wide * spread);
                // By a wall the whole stream moves inwards. Pushed back one by one they would start inside each other.
                let middle = keep(at[0], narrow / 2.0 + w / 2.0, room[0] - narrow / 2.0 - w / 2.0);
                (middle + narrow * even, at[1] - n * h * 0.3 - if slot > 0 { p.dice.throw(2) * h } else { 0.0 })
            };
            [keep(x, w / 2.0, room[0] - w / 2.0), y]
        }
        Start::Burst => [at[0] + even * big * 0.6, at[1] + (p.dice.throw(2) - 0.5) * big * 0.6],
        Start::Rows => at,
        Start::Scatter => {
            if slot == 0 {
                at
            } else if middle && spread > 0.0 && wide > big * 3.0 {
                let angle = p.dice.throw(3) * TAU;
                let x = left + wide * (0.5 + spread * even) + cos(angle) * w * 0.3;
                let y = top + tall * (0.5 + spread * ((n * 0.754_877 + p.dice.throw(4) * 0.2).fract() - 0.5));
                [keep(x, w / 2.0, room[0] - w / 2.0), keep(y, h / 2.0, room[1] - h / 2.0)]
            } else if p.row.how == How::Train {
                at
            } else {
                sunflower()
            }
        }
    }
}

/// Bricks: rows that are centred on where they were asked for, and grow away from the nearer edge.
pub(super) fn brick(p: &Piece, slot: u32, room: [f32; 2]) -> [f32; 2] {
    let [w, h] = p.body.size;
    let [_, _, wide, _] = p.body.place;
    let step = [w * 1.08, h * 1.14];
    let across = ((wide.min(room[0]) * p.row.spread / step[0]).floor() as u32).max(1);
    let row = (slot / across) as f32;
    let span = step[0] * across as f32;
    let left = keep(p.body.at[0] - span / 2.0, 0.0, room[0] - span);
    let up = p.body.at[1] > room[1] * 0.55;
    let first = keep(p.body.at[1], h / 2.0, room[1] - h / 2.0);
    let y = if up { first - row * step[1] } else { first + row * step[1] };
    [left + step[0] * ((slot % across) as f32 + 0.5), y]
}
