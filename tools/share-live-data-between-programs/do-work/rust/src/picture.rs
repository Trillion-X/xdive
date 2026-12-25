//! A picture on the board: cut into square pieces, one piece to a cell. Only the pieces that really changed are written,
//! so a still screen costs nothing and a blinking cursor costs one piece.
//!
//! Pixels are kept the way a screen capture gives them and a video encoder takes them: one byte of brightness for each,
//! and two bytes of colour for every two by two (NV12, Rec. 709, video range). That is well under half the memory of
//! plain red, green and blue, and well under half the work to compare. [`crate::colour`] turns them into those.

use crate::reader::Look;
use crate::writer::Writer;

/// Pixels along each side of a piece.
pub const SIDE: usize = 64;
/// Bytes in a piece: the brightness of 64 by 64 pixels, then 32 by 32 pairs of colour.
pub const PIECE: usize = SIDE * SIDE * 3 / 2;
/// Bytes in one row of a piece, in either plane.
const ROW: usize = SIDE;
/// Black, in brightness and in colour.
const BLACK: [u8; 2] = [16, 128];

/// An area in pixels, from the top left.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Area {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl Area {
    pub const fn new(x: i32, y: i32, w: i32, h: i32) -> Area {
        Area { x, y, w, h }
    }

    /// The part of this area that is also in `other`.
    pub fn within(&self, other: Area) -> Area {
        let (x0, y0) = (self.x.max(other.x), self.y.max(other.y));
        let x1 = self.x.saturating_add(self.w.max(0)).min(other.x.saturating_add(other.w.max(0)));
        let y1 = self.y.saturating_add(self.h.max(0)).min(other.y.saturating_add(other.h.max(0)));
        Area { x: x0, y: y0, w: (x1 - x0).max(0), h: (y1 - y0).max(0) }
    }

    pub fn is_empty(&self) -> bool {
        self.w <= 0 || self.h <= 0
    }

    /// The same area, grown until it begins and ends between two pairs of pixels, where colour does.
    pub fn even(&self) -> Area {
        let (x, y) = (self.x & !1, self.y & !1);
        let end = |from: i32, long: i32| from.saturating_add(long.max(0)).saturating_add(1) & !1;
        Area { x, y, w: end(self.x, self.w) - x, h: end(self.y, self.h) - y }
    }
}

/// What every reader is told about a picture, apart from its pixels. `LivePictureNote` in the C header.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct About {
    /// When the screen showed it, in nanoseconds on the computer's own clock. Sound uses the same one.
    pub shown_at: u64,
    /// Where its top left corner is on the desktop, in points.
    pub left: f64,
    pub top: f64,
    /// How many pixels one point is.
    pub scale: f64,
    /// Which display or window it is.
    pub source: u64,
    /// The number of the list of what was left out when this very picture was made.
    pub left_out: u64,
    pub width: u32,
    pub height: u32,
    /// How many pictures were lost since the one before.
    pub missed: u32,
    /// 0. There is room here for one more number.
    pub rest: u32,
}

impl About {
    pub const BYTES: usize = size_of::<About>();

    pub fn bytes(&self) -> [u8; About::BYTES] {
        // SAFETY: plain numbers with no gap between them, so every byte is set.
        unsafe { std::mem::transmute(*self) }
    }

    /// What the writer said about this look. `None` if its note is something else.
    pub fn of(look: &Look<'_>) -> Option<About> {
        let mut b = [0u8; About::BYTES];
        // SAFETY: any bytes are valid numbers.
        (look.note(&mut b) == About::BYTES).then(|| unsafe { std::mem::transmute(b) })
    }
}

/// One of the two halves a picture is kept in. Each has samples of its own: one byte for each pixel, or two bytes for
/// every two by two pixels.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Plane {
    /// How many pixels a sample is wide and high.
    pub per: u32,
    /// How many bytes a sample has.
    pub bytes: usize,
    /// Where it begins in a cell.
    start: usize,
}

pub const LIGHT: Plane = Plane { per: 1, bytes: 1, start: 0 };
pub const COLOUR: Plane = Plane { per: 2, bytes: 2, start: SIDE * SIDE };

impl Plane {
    /// Samples along each side of a piece.
    const fn side(self) -> usize {
        SIDE / self.per as usize
    }

    /// The samples an area of pixels touches.
    pub fn samples(self, a: Area) -> Area {
        let per = self.per as i32;
        let (x, y) = (a.x.div_euclid(per), a.y.div_euclid(per));
        Area { x, y, w: (a.x + a.w + per - 1).div_euclid(per) - x, h: (a.y + a.h + per - 1).div_euclid(per) - y }
    }
}

/// How a picture of some size is cut.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cut {
    pub width: u32,
    pub height: u32,
    pub across: u32,
    pub down: u32,
}

impl Cut {
    pub fn new(width: u32, height: u32) -> Cut {
        Cut { width, height, across: width.div_ceil(SIDE as u32), down: height.div_ceil(SIDE as u32) }
    }

    pub fn pieces(&self) -> u32 {
        self.across * self.down
    }

    pub fn whole(&self) -> Area {
        Area::new(0, 0, self.width as i32, self.height as i32)
    }

    /// Where a piece is in the picture. Pieces at the right and bottom may be smaller.
    pub fn area_of(&self, piece: u32) -> Area {
        let (x, y) = ((piece % self.across) as i32 * SIDE as i32, (piece / self.across) as i32 * SIDE as i32);
        Area::new(x, y, SIDE as i32, SIDE as i32).within(self.whole())
    }

    /// The pieces an area touches.
    pub fn pieces_in(&self, area: Area) -> impl Iterator<Item = u32> {
        let a = area.within(self.whole());
        let side = SIDE as i32;
        let (columns, rows) = if a.is_empty() { (0..0, 0..0) } else { (a.x / side..(a.x + a.w - 1) / side + 1, a.y / side..(a.y + a.h - 1) / side + 1) };
        let across = self.across;
        rows.flat_map(move |r| columns.clone().map(move |c| r as u32 * across + c as u32))
    }
}

/// A picture in memory: rows one after the other, each perhaps longer than the picture is wide.
#[derive(Clone, Copy)]
pub struct Pixels<'a> {
    light: (&'a [u8], usize),
    colour: (&'a [u8], usize),
    cut: Cut,
}

impl<'a> Pixels<'a> {
    /// Each plane as its bytes and how many bytes a row takes. `None` when they don't hold a picture of that size.
    pub fn new(light: (&'a [u8], usize), colour: (&'a [u8], usize), width: u32, height: u32) -> Option<Pixels<'a>> {
        let cut = Cut::new(width, height);
        let holds = |(bytes, row): (&[u8], usize), plane: Plane| {
            let a = plane.samples(cut.whole());
            let wide = a.w as usize * plane.bytes;
            let needed = row.checked_mul((a.h as usize).checked_sub(1)?)?.checked_add(wide)?;
            (wide > 0 && wide <= row && needed <= bytes.len()).then_some(())
        };
        holds(light, LIGHT)?;
        holds(colour, COLOUR)?;
        Some(Pixels { light, colour, cut })
    }

    /// The rows of one plane of a piece, each with its place in the cell.
    #[inline]
    fn rows(&self, plane: Plane, area: Area) -> impl Iterator<Item = (usize, &'a [u8])> + 'a {
        let (bytes, row) = if plane == LIGHT { self.light } else { self.colour };
        let a = plane.samples(area);
        let (from, wide) = (a.y as usize * row + a.x as usize * plane.bytes, a.w as usize * plane.bytes);
        (0..a.h as usize).map(move |r| (plane.start + r * ROW, &bytes[from + r * row..from + r * row + wide]))
    }
}

/// One picture to show.
#[derive(Clone, Copy)]
pub struct Picture<'a> {
    pub pixels: Pixels<'a>,
    /// Where it may differ from the picture before.
    pub changed: &'a [Area],
    /// What must be black before any reader can see it.
    pub cover: &'a [Area],
    /// The writer's own words about it.
    pub note: &'a [u8],
    /// When it was shown, on the writer's clock.
    pub true_at: u64,
    /// Make a new look even if no pixel changed, because the note says something new.
    pub note_is_news: bool,
}

/// What came of showing a picture.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Shown {
    /// The number of the newest look. It stays the same when nothing really changed.
    pub number: u64,
    /// How many pieces were compared, and how many of them had really changed.
    pub looked_at: u32,
    pub changed: u32,
}

/// Cuts pictures of one size onto a board, one after the other.
pub struct Cutter {
    cut: Cut,
    /// The pieces to compare this time, one bit each.
    marked: Box<[u64]>,
    covered: Vec<Area>,
    everywhere: bool,
}

impl Cutter {
    pub fn new(width: u32, height: u32) -> Cutter {
        let cut = Cut::new(width, height);
        Cutter { cut, marked: vec![0; (cut.pieces() as usize).div_ceil(64)].into(), covered: Vec::new(), everywhere: true }
    }

    pub fn cut(&self) -> Cut {
        self.cut
    }

    /// Compares every piece next time. Call it whenever a picture was missed, because what changed in it isn't known.
    pub fn look_everywhere(&mut self) {
        self.everywhere = true;
    }

    /// Whether anything in an area changed after look `seen`.
    pub fn changed_after(&self, board: &Writer, area: Area, seen: u64) -> bool {
        self.cut.pieces_in(area).any(|p| board.changed_at(p) > seen)
    }

    /// Puts a picture on the board. Only the pieces that really changed are written.
    pub fn show(&mut self, board: &mut Writer, picture: &Picture<'_>) -> Shown {
        let Picture { pixels, changed, cover, note, true_at, note_is_news } = *picture;
        assert!(pixels.cut == self.cut && board.shape().cells >= self.cut.pieces() && board.shape().cell_bytes as usize == PIECE, "the board was made for pictures of another size");
        // A pair of colours belongs to two by two pixels, so what is covered ends between two pairs.
        let cover: Vec<Area> = cover.iter().map(Area::even).collect();
        if std::mem::take(&mut self.everywhere) {
            for (i, m) in self.marked.iter_mut().enumerate() {
                let left = self.cut.pieces() as usize - i * 64;
                *m = if left >= 64 { u64::MAX } else { (1 << left) - 1 };
            }
        } else {
            self.marked.fill(0);
            // Where something was covered before, or is now, the picture looks different though the screen didn't change.
            let (before, now): (&[Area], &[Area]) = if self.covered == cover { (&[], &[]) } else { (&self.covered, &cover) };
            for area in changed.iter().chain(before).chain(now) {
                for p in self.cut.pieces_in(*area) {
                    self.marked[p as usize / 64] |= 1 << (p % 64);
                }
            }
        }
        self.covered = cover;

        let mut looked_at = 0;
        let mut write = board.write();
        for (i, m) in self.marked.iter().enumerate() {
            let mut m = *m;
            while m != 0 {
                let piece = (i * 64) as u32 + m.trailing_zeros();
                m &= m - 1;
                looked_at += 1;
                let area = self.cut.area_of(piece);
                if self.covered.iter().any(|c| !c.within(area).is_empty()) {
                    let mut painted = [0u8; PIECE];
                    lay(&mut painted, pixels, area);
                    for c in &self.covered {
                        paint_black(&mut painted, c.within(area), area);
                    }
                    if write.holds(piece) != Some(&painted[..]) {
                        write.replace(piece).copy_from_slice(&painted);
                    }
                } else if !write.holds(piece).is_some_and(|now| same(now, pixels, area)) {
                    let to = write.replace(piece);
                    if area.w as usize != SIDE || area.h as usize != SIDE {
                        to.fill(0);
                    }
                    lay(to, pixels, area);
                }
            }
        }
        let changed = write.changed() as u32;
        let number = if changed == 0 && !note_is_news {
            drop(write);
            board.still_true(true_at);
            board.newest()
        } else {
            write.publish(note, true_at)
        };
        Shown { number, looked_at, changed }
    }
}

/// Lays one piece of the picture into a cell.
fn lay(cell: &mut [u8], picture: Pixels<'_>, area: Area) {
    for plane in [LIGHT, COLOUR] {
        for (at, from) in picture.rows(plane, area) {
            cell[at..at + from.len()].copy_from_slice(from);
        }
    }
}

/// Whether a cell already holds this piece of the picture.
fn same(cell: &[u8], picture: Pixels<'_>, area: Area) -> bool {
    [LIGHT, COLOUR].into_iter().all(|plane| {
        if area.w as usize != SIDE {
            return picture.rows(plane, area).all(|(at, from)| cell[at..at + from.len()] == *from);
        }
        // Rows of a length the compiler knows are compared a few instructions each, sixteen rows between two questions.
        let mut rows = picture.rows(plane, area);
        loop {
            let (mut differs, mut some) = (0u8, false);
            for (at, from) in rows.by_ref().take(16) {
                let (has, from): (&[u8; ROW], &[u8; ROW]) = (cell[at..at + ROW].try_into().expect("a whole row"), from.try_into().expect("a whole row"));
                differs |= has.iter().zip(from).fold(0, |d, (a, b)| d | (a ^ b));
                some = true;
            }
            if differs != 0 || !some {
                break differs == 0;
            }
        }
    })
}

fn paint_black(cell: &mut [u8], black: Area, area: Area) {
    if black.is_empty() {
        return;
    }
    let inside = Area::new(black.x - area.x, black.y - area.y, black.w, black.h);
    for (plane, value) in [LIGHT, COLOUR].into_iter().zip(BLACK) {
        let a = plane.samples(inside);
        for r in 0..a.h as usize {
            let at = plane.start + (a.y as usize + r) * ROW + a.x as usize * plane.bytes;
            cell[at..at + a.w as usize * plane.bytes].fill(value);
        }
    }
}

/// Lays part of one plane of a look out as ordinary rows. `area` is in that plane's own samples, and `into` holds exactly
/// that many. Nothing in it may be used before [`Look::is_whole`] is asked.
pub fn lay_out(look: &Look<'_>, cut: Cut, plane: Plane, area: Area, into: &mut [u8]) {
    let (row, side) = (area.w as usize * plane.bytes, plane.side() as i32);
    let whole = plane.samples(cut.whole());
    assert!(area == area.within(whole) && into.len() >= row * area.h as usize, "the area is not inside the picture");
    if area.is_empty() {
        return;
    }
    for down in area.y / side..=(area.y + area.h - 1) / side {
        for across in area.x / side..=(area.x + area.w - 1) / side {
            let Some(cell) = look.cell(down as u32 * cut.across + across as u32) else { continue };
            let of = Area::new(across * side, down * side, side, side);
            let part = of.within(area);
            for r in 0..part.h as usize {
                let from = plane.start + ((part.y - of.y) as usize + r) * ROW + (part.x - of.x) as usize * plane.bytes;
                let to = ((part.y - area.y) as usize + r) * row + (part.x - area.x) as usize * plane.bytes;
                let bytes = part.w as usize * plane.bytes;
                // SAFETY: `from` is inside the cell, which holds a whole piece, and the bytes land inside `into`. They may
                // be changing: that is why nothing here depends on what they are.
                unsafe { std::ptr::copy_nonoverlapping(cell.cast::<u8>().add(from), into[to..to + bytes].as_mut_ptr(), bytes) };
            }
        }
    }
}
