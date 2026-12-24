//! A picture on the board is the picture, whatever changed and in whatever order. The small copy that is only ever
//! patched is the same as one made new.

use share_live_data::colour::Flat;
use share_live_data::picture::{lay_out, About, Area, Cut, Cutter, Picture, Pixels, Shown, COLOUR, LIGHT, PIECE, SIDE};
use share_live_data::small::{changed_areas, part, Shrink, Small};
use share_live_data::{Reader, Shape, Writer};
use std::time::Duration;

struct Random(u64);
impl Random {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}

struct Screen {
    /// Each plane, and how long its rows are.
    light: (Vec<u8>, usize),
    colour: (Vec<u8>, usize),
    cut: Cut,
}

impl Screen {
    /// Rows are longer than the picture, as a screen's rows are.
    fn new(width: u32, height: u32, random: &mut Random) -> Screen {
        let row = (width as usize).div_ceil(64) * 64 + 64;
        let mut s = Screen { light: (vec![0; row * height as usize], row), colour: (vec![0; row * height.div_ceil(2) as usize], row), cut: Cut::new(width, height) };
        s.draw(s.cut.whole(), random);
        s
    }
    fn draw(&mut self, area: Area, random: &mut Random) {
        for (plane, (bytes, row)) in [(LIGHT, &mut self.light), (COLOUR, &mut self.colour)] {
            let a = plane.samples(area);
            for y in a.y..a.y + a.h {
                for byte in &mut bytes[y as usize * *row + a.x as usize * plane.bytes..][..a.w as usize * plane.bytes] {
                    *byte = random.next() as u8;
                }
            }
        }
    }
    fn pixels(&self) -> Pixels<'_> {
        Pixels::new((&self.light.0, self.light.1), (&self.colour.0, self.colour.1), self.cut.width, self.cut.height).unwrap()
    }
    /// The picture as a reader should see it: ordinary rows, with `cover` black.
    fn seen(&self, cover: &[Area]) -> Flat {
        let mut out = Flat::new(self.cut.width, self.cut.height);
        for (plane, (bytes, row), to, black) in [(LIGHT, &self.light, &mut out.light, 16), (COLOUR, &self.colour, &mut out.colour, 128)] {
            let whole = plane.samples(self.cut.whole());
            let wide = whole.w as usize * plane.bytes;
            for (to, from) in to.chunks_exact_mut(wide).zip(bytes.chunks(*row)) {
                to.copy_from_slice(&from[..wide]);
            }
            for c in cover {
                let c = plane.samples(c.even()).within(whole);
                for y in c.y..c.y + c.h {
                    to[y as usize * wide + c.x as usize * plane.bytes..][..c.w as usize * plane.bytes].fill(black);
                }
            }
        }
        out
    }
    fn any_area(&self, random: &mut Random) -> Area {
        let (w, h) = (u64::from(self.cut.width), u64::from(self.cut.height));
        let (x, y) = (random.below(w), random.below(h));
        let most = if random.below(8) == 0 { 400 } else { 40 };
        Area::new(x as i32, y as i32, (1 + random.below(most)) as i32, (1 + random.below(most)) as i32).within(self.cut.whole())
    }
}

/// Part of a picture. It begins between two pairs of pixels.
fn crop(all: &Flat, a: Area) -> Flat {
    let mut out = Flat::new(a.w as u32, a.h as u32);
    let whole = Area::new(0, 0, all.width as i32, all.height as i32);
    for (plane, from, to) in [(LIGHT, &all.light, &mut out.light), (COLOUR, &all.colour, &mut out.colour)] {
        let (a, wide) = (plane.samples(a), plane.samples(whole).w as usize * plane.bytes);
        for (r, to) in to.chunks_exact_mut(a.w as usize * plane.bytes).enumerate() {
            to.copy_from_slice(&from[(a.y as usize + r) * wide + a.x as usize * plane.bytes..][..to.len()]);
        }
    }
    out
}

fn board(cut: Cut) -> Writer {
    Writer::new(Shape { cells: cut.pieces(), cell_bytes: PIECE as u32, spare: cut.pieces(), looks: 8, note_bytes: About::BYTES as u32 }).unwrap()
}

fn show(c: &mut Cutter, w: &mut Writer, s: &Screen, changed: &[Area], cover: &[Area], at: u64) -> Shown {
    let about = About { shown_at: at, width: s.cut.width, height: s.cut.height, scale: 2.0, ..About::default() };
    c.show(w, &Picture { pixels: s.pixels(), changed, cover, note: &about.bytes(), true_at: at, note_is_news: false })
}

fn whole(r: &Reader, cut: Cut) -> Flat {
    let mut out = Flat::new(cut.width, cut.height);
    let read = r.read(1, |l| {
        lay_out(l, cut, LIGHT, LIGHT.samples(cut.whole()), &mut out.light);
        lay_out(l, cut, COLOUR, COLOUR.samples(cut.whole()), &mut out.colour);
    });
    assert!(read.whole().is_some());
    out
}

#[test]
fn what_a_reader_sees_is_the_picture() {
    let mut random = Random(0xD1CE);
    for (w, h) in [(1, 1), (64, 64), (65, 63), (300, 200), (513, 130)] {
        let mut s = Screen::new(w, h, &mut random);
        let mut b = board(s.cut);
        b.keep_looks_for(Duration::ZERO);
        let r = Reader::open(b.read_only()).unwrap();
        let mut c = Cutter::new(w, h);
        let mut small = Small::new(Shrink::to_edge(s.cut, 100));
        let first = show(&mut c, &mut b, &s, &[], &[], 1);
        assert_eq!((first.number, first.changed), (1, s.cut.pieces()), "the first picture shows everything, whatever it says changed");
        let mut cover: Vec<Area> = vec![];
        let mut seen = 0;
        for n in 2..400u64 {
            let mut changed = vec![];
            for _ in 0..random.below(4) {
                let a = s.any_area(&mut random);
                if !a.is_empty() {
                    s.draw(a, &mut random);
                    changed.push(a);
                }
            }
            match random.below(10) {
                0 => cover = vec![s.any_area(&mut random)],
                1 => cover.clear(),
                2 => cover.push(s.any_area(&mut random)),
                _ => {}
            }
            let before = r.newest();
            let shown = show(&mut c, &mut b, &s, &changed, &cover, n);
            assert!(shown.number == before + u64::from(shown.changed > 0));
            assert!(whole(&r, s.cut) == s.seen(&cover), "{w}x{h}, picture {n}");
            assert_eq!(r.true_at(), n);
            if random.below(3) == 0 {
                // A reader that looks only now and then, and patches what it has.
                let look = r.look().unwrap();
                let areas = changed_areas(&look, s.cut, seen, 4);
                for p in look.changed_since(seen) {
                    let a = s.cut.area_of(p);
                    assert!(areas.iter().any(|b| a.within(*b) == a), "piece {p} changed but no area holds it: {areas:?}");
                }
                assert!(areas.len() <= 4);
                seen = look.number();
                small.refresh(&r, 1).whole().unwrap();
                let mut new = Small::new(Shrink::to_edge(s.cut, 100));
                new.refresh(&r, 1).whole().unwrap();
                assert!(small.number == new.number && small.picture == new.picture, "{w}x{h}: the patched copy differs from a new one at picture {n}");
                // A part at full sharpness is exactly those pixels, and a shrunk part is about as large as was asked.
                let a = s.any_area(&mut random);
                let (at, sharp) = part(&look, s.cut, a, u32::MAX);
                assert!(at == a.even().within(s.cut.whole()) && sharp == crop(&s.seen(&cover), at));
                let (at, less) = part(&look, s.cut, a, 200);
                let (pw, ph) = (less.width, less.height);
                assert!(at == a.even().within(s.cut.whole()) && pw * ph <= 200 + 4 * (pw + ph) + 16, "{pw}x{ph}");
            }
        }
    }
}

#[test]
fn a_still_screen_costs_nothing_and_a_blinking_cursor_one_piece() {
    let mut random = Random(7);
    let mut s = Screen::new(3456, 2234, &mut random);
    let mut b = board(s.cut);
    let r = Reader::open(b.read_only()).unwrap();
    let mut c = Cutter::new(3456, 2234);
    assert_eq!(show(&mut c, &mut b, &s, &[], &[], 1).changed, 54 * 35);
    // The system says the whole screen may have changed, and nothing did.
    let all = [s.cut.whole()];
    assert_eq!(show(&mut c, &mut b, &s, &all, &[], 2), Shown { number: 1, looked_at: 54 * 35, changed: 0 });
    assert_eq!((r.newest(), r.true_at()), (1, 2));
    s.draw(Area::new(1000, 1000, 2, 30), &mut random);
    assert_eq!(show(&mut c, &mut b, &s, &all, &[], 3), Shown { number: 2, looked_at: 54 * 35, changed: 2 });
    assert_eq!(show(&mut c, &mut b, &s, &[Area::new(1000, 1000, 2, 30)], &[], 4), Shown { number: 2, looked_at: 2, changed: 0 });
}

#[test]
fn a_covered_place_is_never_on_the_board() {
    let mut random = Random(9);
    let s = Screen::new(200, 200, &mut random);
    let mut b = board(s.cut);
    b.keep_looks_for(Duration::ZERO);
    let r = Reader::open(b.read_only()).unwrap();
    let mut c = Cutter::new(200, 200);
    let secret = Area::new(50, 60, 80, 20);
    // Covered from the first picture on, though it isn't named as changed.
    show(&mut c, &mut b, &s, &[], &[secret], 1);
    let row = &s.light.0[70 * s.light.1 + 60..][..40];
    for look in 0..5 {
        show(&mut c, &mut b, &s, &[secret], &[secret], 2 + look);
        // Nowhere in the memory, old copies included, not only in the newest look.
        let look = r.look().unwrap();
        for p in 0..s.cut.pieces() {
            // SAFETY: the writer is on this thread, so nothing changes while this reads.
            let cell = unsafe { &*look.cell(p).unwrap() };
            assert!(!cell.windows(row.len()).any(|w| w == row), "piece {p} holds what was covered");
        }
    }
    // The cover goes away: what was under it shows, though the screen itself didn't change.
    show(&mut c, &mut b, &s, &[], &[], 9);
    assert!(whole(&r, s.cut) == s.seen(&[]));
}

#[test]
fn areas_near_each_other_come_as_one() {
    let mut random = Random(3);
    let mut s = Screen::new(64 * 40, 64 * 30, &mut random);
    let mut b = board(s.cut);
    let r = Reader::open(b.read_only()).unwrap();
    let mut c = Cutter::new(s.cut.width, s.cut.height);
    show(&mut c, &mut b, &s, &[], &[], 1);
    let side = SIDE as i32;
    let piece = |x: i32, y: i32, w: i32, h: i32| Area::new(x * side, y * side, w * side, h * side);
    let drawn = [piece(2, 2, 3, 1), piece(2, 3, 2, 1), piece(30, 20, 1, 1)];
    for a in drawn {
        s.draw(a, &mut random);
    }
    show(&mut c, &mut b, &s, &drawn, &[], 2);
    let mut got = changed_areas(&r.look().unwrap(), s.cut, 1, 4);
    got.sort_by_key(|a| a.x);
    assert_eq!(got, [piece(2, 2, 3, 2), piece(30, 20, 1, 1)]);
    assert_eq!(changed_areas(&r.look().unwrap(), s.cut, 1, 1), [piece(2, 2, 29, 19)]);
    assert_eq!(changed_areas(&r.look().unwrap(), s.cut, 0, 4), [s.cut.whole()]);
    assert!(changed_areas(&r.look().unwrap(), s.cut, 2, 4).is_empty());
}
