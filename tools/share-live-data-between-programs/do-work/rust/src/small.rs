//! What readers mostly want from a big picture: the few areas that changed, and a smaller copy of the whole. The small
//! copy is kept, and only the part of it that changed is worked out again.

use crate::colour::Flat;
use crate::picture::{lay_out, Area, Cut, Plane, COLOUR, LIGHT, SIDE};
use crate::reader::{Got, Look, Reader};

/// The pieces that changed after look `seen`, as at most `most` areas.
pub fn changed_areas(look: &Look<'_>, cut: Cut, seen: u64, most: usize) -> Vec<Area> {
    areas_of(cut, look.changed_since(seen), most)
}

/// Some pieces as at most `most` areas that together hold all of them. Areas lie on whole pieces, cut off at the edge of the
/// picture. Pieces near each other come as one area.
pub fn areas_of(cut: Cut, pieces: impl IntoIterator<Item = u32>, most: usize) -> Vec<Area> {
    let (across, down) = (cut.across as usize, cut.down as usize);
    let mut marked = vec![false; across * down];
    let mut any = false;
    for p in pieces.into_iter().filter(|&p| p < cut.pieces()) {
        marked[p as usize] = true;
        any = true;
    }
    if !any {
        return Vec::new();
    }
    // Rows of marked pieces next to each other, joined with the same run in the row above. Too many: look again at twice
    // the size.
    let mut step = 1;
    let mut areas = loop {
        let mut done: Vec<Area> = Vec::new();
        let mut open: Vec<Area> = Vec::new();
        for y in (0..down).step_by(step) {
            let mut runs: Vec<Area> = Vec::new();
            for x in (0..across).step_by(step) {
                let hit = (y..(y + step).min(down)).any(|y| marked[y * across + x..y * across + (x + step).min(across)].contains(&true));
                match runs.last_mut() {
                    Some(r) if hit && r.x + r.w == x as i32 => r.w += step as i32,
                    _ if hit => runs.push(Area::new(x as i32, y as i32, step as i32, step as i32)),
                    _ => {}
                }
            }
            open.retain_mut(|o| {
                if let Some(i) = runs.iter().position(|r| r.x == o.x && r.w == o.w) {
                    runs.swap_remove(i);
                    o.h += step as i32;
                    true
                } else {
                    done.push(*o);
                    false
                }
            });
            open.append(&mut runs);
        }
        done.append(&mut open);
        if done.len() <= 48 || step >= across.max(down) {
            break done;
        }
        step *= 2;
    };
    let size = |a: Area| i64::from(a.w) * i64::from(a.h);
    let both = |a: Area, b: Area| {
        let (x, y) = (a.x.min(b.x), a.y.min(b.y));
        Area::new(x, y, (a.x + a.w).max(b.x + b.w) - x, (a.y + a.h).max(b.y + b.h) - y)
    };
    // Join the two that waste the least, while there are too many or joining them wastes little.
    while areas.len() > 1 {
        let mut best = (i64::MAX, 0, 0);
        for i in 0..areas.len() {
            for j in i + 1..areas.len() {
                let waste = size(both(areas[i], areas[j])) - size(areas[i]) - size(areas[j]);
                if waste < best.0 {
                    best = (waste, i, j);
                }
            }
        }
        let (waste, i, j) = best;
        if areas.len() <= most.max(1) && waste * 4 > size(areas[i]) + size(areas[j]) {
            break;
        }
        areas[i] = both(areas[i], areas[j]);
        areas.swap_remove(j);
    }
    let side = SIDE as i32;
    areas.iter().map(|a| Area::new(a.x * side, a.y * side, a.w * side, a.h * side).within(cut.whole())).collect()
}

/// For one row or column of the small picture: the first of the big one it covers, and how much each counts. The weights
/// add up to 256.
struct Share {
    first: usize,
    weights: Vec<u16>,
}

fn shares(big: i32, small: i32) -> Vec<Share> {
    let (big, small) = (big as usize, small as usize);
    (0..small)
        .map(|i| {
            let (from, to) = (i as f64 * big as f64 / small as f64, (i + 1) as f64 * big as f64 / small as f64);
            let first = from as usize;
            let last = (to.ceil() as usize).min(big);
            let mut weights: Vec<u16> = (first..last).map(|p| (((p as f64 + 1.0).min(to) - (p as f64).max(from)) / (to - from) * 256.0).round() as u16).collect();
            // Rounding may leave the sum one or two off. The largest takes the difference.
            let sum: i32 = weights.iter().map(|&w| i32::from(w)).sum();
            let largest = (0..weights.len()).max_by_key(|&k| weights[k]).unwrap_or(0);
            weights[largest] = (i32::from(weights[largest]) + 256 - sum) as u16;
            Share { first, weights }
        })
        .collect()
}

/// The samples of a small row or column that any of some big ones counts for.
fn span(shares: &[Share], from: i32, long: i32) -> (i32, i32) {
    let (from, to) = (from as usize, (from + long) as usize);
    let first = shares.partition_point(|s| s.first + s.weights.len() <= from);
    let last = shares.partition_point(|s| s.first < to);
    (first as i32, (last - first) as i32)
}

/// How one plane of a picture is shrunk.
struct Layer {
    plane: Plane,
    columns: Vec<Share>,
    rows: Vec<Share>,
}

/// Shrinks a picture to one size. Every small sample is the exact average of the area it stands for.
pub struct Shrink {
    cut: Cut,
    pub width: u32,
    pub height: u32,
    layers: [Layer; 2],
    big: Vec<u8>,
    sums: Vec<u16>,
}

impl Shrink {
    /// To a picture whose longer side is at most `edge` pixels. One already that small keeps its size.
    pub fn to_edge(cut: Cut, edge: u32) -> Shrink {
        let long = cut.width.max(cut.height).max(1);
        // In this order, and rounded like this, because other programs work the same size out for themselves.
        let by = if long > edge { f64::from(edge) / f64::from(long) } else { 1.0 };
        let to = |n: u32| ((f64::from(n) * by).round() as u32).max(1);
        Shrink::to_size(cut, to(cut.width), to(cut.height))
    }

    /// To exactly this size, no larger than the picture.
    pub fn to_size(cut: Cut, width: u32, height: u32) -> Shrink {
        let (width, height) = (width.clamp(1, cut.width), height.clamp(1, cut.height));
        let layers = [LIGHT, COLOUR].map(|plane| {
            let (big, small) = (plane.samples(cut.whole()), plane.samples(Area::new(0, 0, width as i32, height as i32)));
            Layer { plane, columns: shares(big.w, small.w), rows: shares(big.h, small.h) }
        });
        Shrink { cut, width, height, layers, big: Vec::new(), sums: Vec::new() }
    }

    fn whole(&self) -> Area {
        Area::new(0, 0, self.width as i32, self.height as i32)
    }

    /// The small pixels that any pixel of a big area counts for, from one pair of pixels to another.
    pub fn touched_by(&self, big: Area) -> Area {
        let [a, b] = self.layers.each_ref().map(|layer| {
            let (big, per) = (layer.plane.samples(big), layer.plane.per as i32);
            let ((x, w), (y, h)) = (span(&layer.columns, big.x, big.w), span(&layer.rows, big.y, big.h));
            Area::new(x * per, y * per, w * per, h * per)
        });
        let (x, y) = (a.x.min(b.x), a.y.min(b.y));
        Area::new(x, y, (a.x + a.w).max(b.x + b.w) - x, (a.y + a.h).max(b.y + b.h) - y).even().within(self.whole())
    }

    /// Draws one area of the small picture into `to`, whose first pixel is the small picture's pixel at `corner`. Both
    /// begin between two pairs of pixels. As with every reading, it counts only if the look says it was whole afterwards.
    pub fn draw(&mut self, look: &Look<'_>, area: Area, to: &mut Flat, corner: (i32, i32)) {
        let area = area.within(self.whole());
        if area.is_empty() {
            return;
        }
        let Shrink { cut, layers, big, sums, .. } = self;
        for (layer, (to, wide)) in layers.iter().zip([(&mut to.light, to.width as usize), (&mut to.colour, to.width.div_ceil(2) as usize * 2)]) {
            layer.draw(look, *cut, area, to, wide, corner, big, sums);
        }
    }
}

impl Layer {
    #[allow(clippy::too_many_arguments)]
    fn draw(&self, look: &Look<'_>, cut: Cut, area: Area, to: &mut [u8], wide: usize, corner: (i32, i32), big: &mut Vec<u8>, sums: &mut Vec<u16>) {
        let (Layer { plane, columns, rows }, n) = (self, self.plane.bytes);
        let (area, corner) = (plane.samples(area), (corner.0 as usize / plane.per as usize, corner.1 as usize / plane.per as usize));
        let (x0, x1) = (area.x as usize, (area.x + area.w) as usize);
        let left = columns[x0].first;
        let right = columns[x1 - 1].first + columns[x1 - 1].weights.len();
        let row = (right - left) * n;
        // A few rows at a time, so the work stays in the processor's own memory however large the area is.
        let mut y = area.y as usize;
        let end = (area.y + area.h) as usize;
        while y < end {
            let top = rows[y].first;
            let mut stop = y + 1;
            while stop < end && rows[stop].first + rows[stop].weights.len() - top <= 2 * SIDE {
                stop += 1;
            }
            let bottom = rows[stop - 1].first + rows[stop - 1].weights.len();
            big.resize(row * (bottom - top), 0);
            lay_out(look, cut, *plane, Area::new(left as i32, top as i32, (right - left) as i32, (bottom - top) as i32), big);
            for (r, share) in rows[y..stop].iter().enumerate() {
                sums.clear();
                sums.resize(row, 0);
                for (k, &w) in share.weights.iter().enumerate() {
                    let at = (share.first - top + k) * row;
                    for (sum, &p) in sums.iter_mut().zip(&big[at..at + row]) {
                        *sum = sum.wrapping_add(u16::from(p) * w);
                    }
                }
                let start = (y + r - corner.1) * wide + (x0 - corner.0) * n;
                for (sample, column) in to[start..start + (x1 - x0) * n].chunks_exact_mut(n).zip(&columns[x0..x1]) {
                    let at = (column.first - left) * n;
                    for (c, byte) in sample.iter_mut().enumerate() {
                        let mut t = 1u32 << 15;
                        for (k, &w) in column.weights.iter().enumerate() {
                            t += u32::from(sums[at + k * n + c]) * u32::from(w);
                        }
                        *byte = (t >> 16) as u8;
                    }
                }
            }
            y = stop;
        }
    }
}

/// A smaller copy of the whole picture, kept right by redoing only what changed.
pub struct Small {
    shrink: Shrink,
    pub picture: Flat,
    /// The look it shows.
    pub number: u64,
}

impl Small {
    pub fn new(shrink: Shrink) -> Small {
        Small { picture: Flat::new(shrink.width, shrink.height), shrink, number: 0 }
    }

    pub fn cut(&self) -> Cut {
        self.shrink.cut
    }

    /// Brings it up to the newest look. Answers with that look's number and the areas of the small picture that were
    /// redone. After anything but [`Got::Whole`] its pixels may be mixed, and the next call puts them right.
    pub fn refresh(&mut self, from: &Reader, tries: u32) -> Got<Vec<Area>> {
        match self.refresh_and(from, tries, |_| ()) {
            Got::Whole(number, (areas, ())) => Got::Whole(number, areas),
            Got::Nothing => Got::Nothing,
            Got::TooSlow => Got::TooSlow,
            Got::Ended => Got::Ended,
        }
    }

    /// The same, and reads something more from that very look.
    pub fn refresh_and<T>(&mut self, from: &Reader, tries: u32, mut also: impl FnMut(&Look<'_>) -> T) -> Got<(Vec<Area>, T)> {
        let Small { shrink, picture, number: seen } = self;
        let got = from.read(tries, |look| {
            let more = also(look);
            if look.number() == *seen {
                return (Vec::new(), more);
            }
            let areas: Vec<Area> = changed_areas(look, shrink.cut, *seen, 16).into_iter().map(|a| shrink.touched_by(a)).collect();
            for a in &areas {
                shrink.draw(look, *a, picture, (0, 0));
            }
            (areas, more)
        });
        if let Got::Whole(number, _) = &got {
            *seen = *number;
        }
        got
    }
}

/// Part of a picture at full sharpness, or as sharp as fits in `most` pixels. Colours belong to pairs of pixels, so it
/// begins and ends between two pairs. Answers with where it really is, and the picture.
pub fn part(look: &Look<'_>, cut: Cut, area: Area, most: u32) -> (Area, Flat) {
    let area = area.even().within(cut.whole());
    let size = f64::from(area.w) * f64::from(area.h);
    if size <= f64::from(most.max(1)) {
        let mut out = Flat::new(area.w as u32, area.h as u32);
        lay_out(look, cut, LIGHT, LIGHT.samples(area), &mut out.light);
        lay_out(look, cut, COLOUR, COLOUR.samples(area), &mut out.colour);
        return (area, out);
    }
    let by = (f64::from(most.max(1)) / size).sqrt();
    let to = |n: u32| (f64::from(n) * by).floor().max(1.0) as u32;
    let mut shrink = Shrink::to_size(cut, to(cut.width), to(cut.height));
    let small = shrink.touched_by(area);
    let mut out = Flat::new(small.w as u32, small.h as u32);
    shrink.draw(look, small, &mut out, (small.x, small.y));
    (area, out)
}
