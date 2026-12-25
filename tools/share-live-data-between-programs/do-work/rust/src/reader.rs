//! A program that reads. It can only read: the system refuses anything else. Reading asks the writer for nothing, so
//! twenty readers cost the writer exactly what one does.

use crate::bell;
use crate::memory::{self, Map};
use crate::moves::Moves;
use crate::shape::{hot, Head, Places, Shape, COPY_BITS, COPY_MASK, HEAD_NOTE_LEN, LAYOUT, MAGIC, RECORD_HEAD};
use std::io;
use std::os::fd::{AsFd, BorrowedFd};
use std::sync::atomic::{fence, AtomicU32, AtomicU64, Ordering};
use std::time::{Duration, Instant};

/// Reads what one writer shares.
pub struct Reader {
    map: Map,
    shape: Shape,
    places: Places,
}

/// What came of waiting.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Waited {
    /// There is a newer look, with this number.
    New(u64),
    /// Nothing changed in that time.
    Quiet,
    /// The writer has ended it. Nothing new will ever come.
    Ended,
}

/// What came of reading.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Got<T> {
    /// The answer, true for the whole look with this number.
    Whole(u64, T),
    /// Nothing was written yet.
    Nothing,
    /// Every try took longer than the writer could leave the memory alone.
    TooSlow,
    /// The writer has ended it.
    Ended,
}

impl<T> Got<T> {
    pub fn whole(self) -> Option<(u64, T)> {
        if let Got::Whole(number, t) = self { Some((number, t)) } else { None }
    }
}

impl Reader {
    /// Opens the handle a writer gave away.
    pub fn open(fd: BorrowedFd<'_>) -> io::Result<Reader> {
        let wrong = |why: &str| io::Error::new(io::ErrorKind::InvalidData, why.to_string());
        let holds = memory::length(fd)?;
        if holds < size_of::<Head>() {
            return Err(wrong("this isn't live data: it is too short"));
        }
        // SAFETY: just checked to be long enough, and any bytes are a valid head.
        let head = unsafe { Map::new(fd, size_of::<Head>(), false)?.at(0, size_of::<Head>()).cast::<Head>().read() };
        if head.magic != MAGIC {
            return Err(wrong("this isn't live data"));
        }
        if head.layout != LAYOUT {
            return Err(wrong("the program that writes this lays it out differently. Update both"));
        }
        let shape = Shape { cells: head.cells, cell_bytes: head.cell_bytes, spare: head.spare, looks: head.looks, note_bytes: head.note_bytes };
        let places = shape.places()?;
        if holds < places.total {
            return Err(wrong("the memory is shorter than its shape says"));
        }
        Ok(Reader { map: Map::new(fd.as_fd(), places.total, false)?, shape, places })
    }

    pub fn shape(&self) -> Shape {
        self.shape
    }

    #[inline]
    fn word(&self, at: usize) -> &AtomicU64 {
        // SAFETY: inside the mapping, aligned, and only ever loaded.
        unsafe { AtomicU64::from_ptr(self.map.at(at, 8).cast()) }
    }

    #[inline]
    fn small_word(&self, at: usize) -> &AtomicU32 {
        // SAFETY: as above.
        unsafe { AtomicU32::from_ptr(self.map.at(at, 4).cast()) }
    }

    /// The number of the newest look, or 0 before the first. One load from memory.
    #[inline]
    pub fn newest(&self) -> u64 {
        self.word(hot::NEWEST).load(Ordering::Acquire)
    }

    /// When the writer last knew the newest look to be right, on the writer's own clock.
    #[inline]
    pub fn true_at(&self) -> u64 {
        self.word(hot::TRUE_AT).load(Ordering::Acquire)
    }

    /// Whether the writer has ended it for good.
    #[inline]
    pub fn ended(&self) -> bool {
        self.small_word(hot::ENDED).load(Ordering::Acquire) != 0
    }

    /// Sleeps until there is a look newer than `seen`, at most `most` long.
    pub fn wait(&self, seen: u64, most: Duration) -> Waited {
        let end = Instant::now() + most;
        loop {
            // The bell is read first: whatever is written after this line changes it, so the sleep below can't miss it.
            let bell = self.small_word(hot::BELL);
            let rung = bell.load(Ordering::Acquire);
            if self.ended() {
                return Waited::Ended;
            }
            let newest = self.newest();
            if newest > seen {
                return Waited::New(newest);
            }
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Waited::Quiet;
            }
            bell::sleep(bell, rung, left);
        }
    }

    /// The newest look, to read in place. What was read counts only if [`Look::is_whole`] says so afterwards.
    /// [`Reader::read`] does both.
    #[inline]
    pub fn look(&self) -> Option<Look<'_>> {
        let number = self.newest();
        if number == 0 {
            return None;
        }
        Some(Look { from: self, number, record: self.places.records_at + (number % u64::from(self.shape.looks)) as usize * self.places.record_stride })
    }

    /// Reads the newest look. `read` runs again on the newest look if the writer reused memory while it was reading, at
    /// most `tries` times, so what it does must not matter until it is over.
    pub fn read<T>(&self, tries: u32, mut read: impl FnMut(&Look<'_>) -> T) -> Got<T> {
        for _ in 0..tries {
            let Some(look) = self.look() else {
                return if self.ended() { Got::Ended } else { Got::Nothing };
            };
            let t = read(&look);
            if look.is_whole() {
                return Got::Whole(look.number, t);
            }
            if self.ended() {
                return Got::Ended;
            }
        }
        Got::TooSlow
    }
}

/// One look: every cell as it was at one moment.
#[derive(Clone, Copy)]
pub struct Look<'r> {
    from: &'r Reader,
    number: u64,
    record: usize,
}

impl<'r> Look<'r> {
    pub fn number(&self) -> u64 {
        self.number
    }

    /// How many cells the board has.
    pub fn cells(&self) -> u32 {
        self.from.shape.cells
    }

    /// Whether everything read from this look until now was whole. Ask after reading, not before.
    #[inline]
    pub fn is_whole(&self) -> bool {
        fence(Ordering::Acquire);
        self.from.word(hot::WHOLE_FROM).load(Ordering::Relaxed) <= self.number
    }

    #[inline]
    fn entries(&self) -> &'r [AtomicU64] {
        let n = self.from.shape.cells as usize;
        // SAFETY: inside the mapping and aligned. The entries are only ever loaded one word at a time.
        unsafe { std::slice::from_raw_parts(self.from.map.at(self.record + self.from.places.table_at, n * 8).cast(), n) }
    }

    /// The writer's own words about this look, copied into `into`. Answers with how long they are.
    pub fn note(&self, into: &mut [u8]) -> usize {
        let len = self.from.word(self.record + HEAD_NOTE_LEN).load(Ordering::Relaxed).min(u64::from(self.from.shape.note_bytes)) as usize;
        let n = len.min(into.len());
        // SAFETY: both are long enough, and one is ours alone.
        unsafe { std::ptr::copy_nonoverlapping(self.from.map.at(self.record + RECORD_HEAD, n), into.as_mut_ptr(), n) };
        len
    }

    /// Which look changed this cell last, or 0 if it was never written.
    #[inline]
    pub fn changed_at(&self, cell: u32) -> u64 {
        self.entries()[cell as usize].load(Ordering::Relaxed) >> COPY_BITS
    }

    /// The cells that changed after look `seen`, in order. It works for any `seen`, however long ago: a reader that was
    /// away gets each cell once, as it is now. 0 gives every cell that was ever written.
    pub fn changed_since(&self, seen: u64) -> impl Iterator<Item = u32> + 'r {
        let after = (seen + 1) << COPY_BITS;
        self.entries().iter().enumerate().filter(move |(_, e)| e.load(Ordering::Relaxed) >= after).map(|(i, _)| i as u32)
    }

    /// Since when this cell has been moving, and when it changed last. It may already know of a newer look.
    #[inline]
    pub fn moves(&self, cell: u32) -> Moves {
        assert!(cell < self.cells(), "there is no such cell");
        Moves::of(self.from.word(self.from.places.moves_at + cell as usize * 8).load(Ordering::Relaxed))
    }

    /// Where this cell's bytes are, to be read in place without copying them. `None` if it was never written.
    ///
    /// The bytes may turn into another cell's while they are read. That is what [`Look::is_whole`] finds out, so nothing
    /// worked out from them may be used before asking it.
    #[inline]
    pub fn cell(&self, cell: u32) -> Option<*const [u8]> {
        let e = self.entries()[cell as usize].load(Ordering::Relaxed);
        let copy = (e & COPY_MASK) as u32;
        if e == 0 || copy >= self.from.places.copies {
            return None;
        }
        let n = self.from.shape.cell_bytes as usize;
        let at = self.from.map.at(self.from.places.copies_at + copy as usize * self.from.places.copy_stride, n);
        Some(std::ptr::slice_from_raw_parts(at, n))
    }
}
