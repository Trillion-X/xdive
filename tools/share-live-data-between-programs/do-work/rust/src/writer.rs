//! The one program that writes.
//!
//! A write never touches what readers may be looking at. Each changed cell goes into a copy nobody needs any more, and
//! the new look appears all at once when its number is stored. The writer never waits for a reader and never knows how
//! many there are.
//!
//! **The one rule that keeps readers right:** before the writer reuses memory that an older look still points at, it
//! first says so by raising `whole_from`. A reader checks that one word after reading. If its look is older than that,
//! it may have read half-new memory, so it throws the answer away and looks again.

use crate::memory::{self, Map};
use crate::moves::Moves;
use crate::shape::{hot, Head, Places, Shape, COPY_BITS, HEAD_NOTE_LEN, LAYOUT, MAGIC};
use std::collections::VecDeque;
use std::io;
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::sync::atomic::{fence, AtomicU32, AtomicU64, Ordering};
use std::time::{Duration, Instant};

/// A copy no look from `since` on points at.
struct Free {
    copy: u32,
    since: u64,
    /// When it became free, or `None` if no reader ever saw it.
    when: Option<Instant>,
}

fn word(map: &Map, at: usize) -> &AtomicU64 {
    // SAFETY: inside the mapping, aligned, and only ever used as an atomic word.
    unsafe { AtomicU64::from_ptr(map.at(at, 8).cast()) }
}

/// Writes for everybody who reads. There is only ever one of these for one piece of shared memory.
pub struct Writer {
    map: Map,
    read_only: OwnedFd,
    shape: Shape,
    places: Places,
    /// The entries of the newest look. Kept here too, so the writer never reads back what it shared.
    table: Box<[u64]>,
    newest: u64,
    whole_from: u64,
    /// Copies that can be used again, the longest unused first.
    free: VecDeque<Free>,
    /// Copies from this one on were never used, so they take no memory yet.
    unused: u32,
    keep: Duration,
    /// The cells changed by the write that is going on, with the entry each had before.
    changed: Vec<(u32, u64)>,
}

impl Writer {
    /// Makes the shared memory. Nothing in it takes real memory until it is used.
    pub fn new(shape: Shape) -> io::Result<Writer> {
        Writer::after(shape, 0)
    }

    /// The same, with looks numbered from `last` + 1. A board that takes another one's place goes on counting where that
    /// one stopped, so a reader's "since I looked" never means the wrong board.
    pub fn after(shape: Shape, last: u64) -> io::Result<Writer> {
        if last >> (64 - COPY_BITS) != 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "the number to go on from is too large"));
        }
        let places = shape.places()?;
        let new = memory::new(places.total)?;
        let map = Map::new(new.write.as_fd(), places.total, true)?;
        let head = Head { magic: MAGIC, layout: LAYOUT, cells: shape.cells, cell_bytes: shape.cell_bytes, spare: shape.spare, looks: shape.looks, note_bytes: shape.note_bytes };
        // SAFETY: the first page is ours alone until `read_only` is given away.
        unsafe { map.at(0, size_of::<Head>()).cast::<Head>().write(head) };
        Ok(Writer {
            map,
            read_only: new.read_only,
            shape,
            places,
            table: vec![0; shape.cells as usize].into_boxed_slice(),
            newest: last,
            whole_from: 0,
            free: VecDeque::with_capacity(places.copies as usize),
            unused: 0,
            keep: Duration::from_millis(100),
            changed: Vec::with_capacity(shape.cells as usize),
        })
    }

    /// How long an older look should stay whole while there is memory for it. A tenth of a second unless changed.
    pub fn keep_looks_for(&mut self, keep: Duration) {
        self.keep = keep;
    }

    pub fn shape(&self) -> Shape {
        self.shape
    }

    /// The handle to give to a program that may read. It can't be used to write.
    pub fn read_only(&self) -> BorrowedFd<'_> {
        self.read_only.as_fd()
    }

    /// The number of the newest look, or the number this board goes on from.
    pub fn newest(&self) -> u64 {
        self.newest
    }

    /// Which look changed this cell last, or 0 if it was never written.
    pub fn changed_at(&self, cell: u32) -> u64 {
        self.table[cell as usize] >> COPY_BITS
    }

    /// How much memory the copies take now, in bytes. It never passes [`Shape::most_memory`].
    pub fn memory_used(&self) -> usize {
        self.places.copies_at + self.unused as usize * self.places.copy_stride
    }

    fn word(&self, at: usize) -> &AtomicU64 {
        word(&self.map, at)
    }

    fn small_word(&self, at: usize) -> &AtomicU32 {
        // SAFETY: as above.
        unsafe { AtomicU32::from_ptr(self.map.at(at, 4).cast()) }
    }

    fn copy_at(&self, copy: u32) -> *mut u8 {
        self.map.at(self.places.copies_at + copy as usize * self.places.copy_stride, self.shape.cell_bytes as usize)
    }

    /// Says that every look before `number` may stop being whole. It must be seen before anything written after it.
    fn whole_from(&mut self, number: u64) {
        if number > self.whole_from {
            self.whole_from = number;
            self.word(hot::WHOLE_FROM).store(number, Ordering::Relaxed);
            fence(Ordering::Release);
        }
    }

    /// Finds a copy to write into: one that was free for long enough, else one never used, else the longest free one.
    fn take(&mut self, now: Instant) -> u32 {
        let rested = self.free.front().is_some_and(|f| f.when.is_none_or(|when| now.saturating_duration_since(when) >= self.keep));
        if !rested && self.unused < self.places.copies {
            self.unused += 1;
            return self.unused - 1;
        }
        let f = self.free.pop_front().expect("spare is at least the number of cells, so one write always finds enough copies");
        self.whole_from(f.since);
        f.copy
    }

    /// Starts a write. Readers see nothing of it until [`Write::publish`].
    pub fn write(&mut self) -> Write<'_> {
        self.changed.clear();
        Write { now: Instant::now(), done: false, w: self }
    }

    /// Says the newest look is still right at `when`, though nothing changed. `when` is on the writer's own clock.
    pub fn still_true(&mut self, when: u64) {
        self.word(hot::TRUE_AT).store(when, Ordering::Release);
    }

    /// Ends it for good: tells every reader, then wipes what they could still see. Dropping the writer does the same.
    pub fn end(self) {}
}

impl Drop for Writer {
    fn drop(&mut self) {
        self.small_word(hot::ENDED).store(1, Ordering::Release);
        self.whole_from(u64::MAX);
        self.small_word(hot::BELL).fetch_add(1, Ordering::Release);
        crate::bell::ring(self.small_word(hot::BELL));
        // Whoever still holds the memory finds nothing in it.
        let used = self.memory_used().min(self.places.total) - self.places.moves_at;
        // SAFETY: inside the mapping. Every look was just declared not whole, so no reader can count on it.
        unsafe { std::ptr::write_bytes(self.map.at(self.places.moves_at, used), 0, used) };
    }
}

/// A write that is going on.
pub struct Write<'w> {
    w: &'w mut Writer,
    now: Instant,
    done: bool,
}

impl Write<'_> {
    /// What a cell holds now, this write's own changes included. `None` if it was never written.
    #[inline]
    pub fn holds(&self, cell: u32) -> Option<&[u8]> {
        let e = self.w.table[cell as usize];
        // SAFETY: only this writer writes copies, and it is borrowed for as long as the slice lives.
        (e != 0).then(|| unsafe { std::slice::from_raw_parts(self.w.copy_at((e & crate::shape::COPY_MASK) as u32), self.w.shape.cell_bytes as usize) })
    }

    /// Where to write a cell's new content. It holds old bytes of some other cell, so write all of it.
    pub fn replace(&mut self, cell: u32) -> &mut [u8] {
        let number = self.w.newest + 1;
        let e = self.w.table[cell as usize];
        let copy = if e >> COPY_BITS == number {
            (e & crate::shape::COPY_MASK) as u32
        } else {
            let copy = self.w.take(self.now);
            self.w.changed.push((cell, e));
            self.w.table[cell as usize] = number << COPY_BITS | u64::from(copy);
            copy
        };
        // SAFETY: no look that is still whole points at this copy, and the writer is borrowed mutably.
        unsafe { std::slice::from_raw_parts_mut(self.w.copy_at(copy), self.w.shape.cell_bytes as usize) }
    }

    /// How many cells this write changed so far.
    pub fn changed(&self) -> usize {
        self.w.changed.len()
    }

    /// Shows the write to everybody, all at once, with the writer's own words about it. `true_at` is when it was true, in
    /// nanoseconds on the writer's own clock. Answers with the look's number.
    pub fn publish(mut self, note: &[u8], true_at: u64) -> u64 {
        assert!(note.len() <= self.w.shape.note_bytes as usize, "the note is longer than the shape has room for");
        self.done = true;
        let w = &mut *self.w;
        let number = w.newest + 1;
        for &(cell, before) in &w.changed {
            if before != 0 {
                w.free.push_back(Free { copy: (before & crate::shape::COPY_MASK) as u32, since: number, when: Some(self.now) });
            }
            let moves = self::word(&w.map, w.places.moves_at + cell as usize * 8);
            moves.store(Moves::of(moves.load(Ordering::Relaxed)).again(true_at).word(), Ordering::Relaxed);
        }
        // This record's place still holds the look from `looks` writes ago.
        w.whole_from((number + 1).saturating_sub(u64::from(w.shape.looks)));
        let record = w.places.records_at + (number % u64::from(w.shape.looks)) as usize * w.places.record_stride;
        // SAFETY: inside the mapping, and no look that is still whole is in this record.
        unsafe {
            w.map.at(record, 8).cast::<u64>().write(number);
            w.map.at(record + HEAD_NOTE_LEN, 8).cast::<u64>().write(note.len() as u64);
            std::ptr::copy_nonoverlapping(note.as_ptr(), w.map.at(record + crate::shape::RECORD_HEAD, note.len()), note.len());
            std::ptr::copy_nonoverlapping(w.table.as_ptr(), w.map.at(record + w.places.table_at, w.table.len() * 8).cast(), w.table.len());
        }
        w.newest = number;
        w.word(hot::TRUE_AT).store(true_at, Ordering::Relaxed);
        w.word(hot::NEWEST).store(number, Ordering::Release);
        w.small_word(hot::BELL).store(number as u32, Ordering::Release);
        crate::bell::ring(w.small_word(hot::BELL));
        number
    }
}

impl Drop for Write<'_> {
    /// A write that is dropped without being published never happened.
    fn drop(&mut self) {
        if self.done {
            return;
        }
        while let Some((cell, before)) = self.w.changed.pop() {
            let mine = std::mem::replace(&mut self.w.table[cell as usize], before);
            self.w.free.push_front(Free { copy: (mine & crate::shape::COPY_MASK) as u32, since: 0, when: None });
        }
    }
}
