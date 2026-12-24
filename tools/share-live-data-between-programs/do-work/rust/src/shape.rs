//! How the shared memory is laid out. Every program works the places out from the same few numbers, so nothing in the
//! memory ever has to be trusted to say where something is.
//!
//! ```text
//! page 0   what this is: the shape, written once
//! page 1   the few words that change on every write, each alone on its own cache line
//! then     the moves: one entry per cell, since when it has been changing
//! then     the looks: a ring of records, each with the writer's note and one entry per cell
//! then     the copies: a fixed number of cell-sized pieces of memory
//! ```

use std::io;

/// Apple silicon moves memory between cores 128 bytes at a time, and x86 fetches 64-byte lines in pairs. Two words that
/// different cores use never share one of these.
pub const LINE: usize = 128;
/// The largest page of the systems this runs on. A cell of 16,384 bytes is then exactly one page.
pub const PAGE: usize = 16384;

pub(crate) const MAGIC: u64 = u64::from_le_bytes(*b"livedata");
/// Changes whenever the layout does: a program built for another layout refuses to read this one.
pub(crate) const LAYOUT: u32 = 2;

/// An entry says which copy a cell is in (low 24 bits) and which look changed it last (high 40 bits).
pub(crate) const COPY_BITS: u32 = 24;
pub(crate) const COPY_MASK: u64 = (1 << COPY_BITS) - 1;

pub(crate) const HEAD_NOTE_LEN: usize = 8;
pub(crate) const RECORD_HEAD: usize = LINE;

/// The size of everything, chosen once by the writer. The memory it can ever use is fixed by these numbers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Shape {
    /// How many places there are to write to. For a screen, how many square pieces it is cut into.
    pub cells: u32,
    /// How many bytes each place holds.
    pub cell_bytes: u32,
    /// How many older copies may exist beside the newest ones. They are what lets a reader keep looking at one whole
    /// picture while the writer goes on. At least `cells`, so one write may change everything. Memory is taken only
    /// when a copy is first used.
    pub spare: u32,
    /// How many looks back can still be read at most, 2 or more.
    pub looks: u32,
    /// Room for the writer's own words about each look.
    pub note_bytes: u32,
}

/// Where everything is, worked out from a [`Shape`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Places {
    pub copies: u32,
    pub record_stride: usize,
    pub table_at: usize,
    pub moves_at: usize,
    pub records_at: usize,
    pub copy_stride: usize,
    pub copies_at: usize,
    pub total: usize,
}

fn up(n: usize, to: usize) -> Option<usize> {
    n.checked_add(to - 1).map(|n| n / to * to)
}

impl Shape {
    /// Works out where everything is, or says why the shape can't be used.
    pub(crate) fn places(&self) -> io::Result<Places> {
        let bad = |why: &str| io::Error::new(io::ErrorKind::InvalidInput, why.to_string());
        if self.cells == 0 || self.cell_bytes == 0 {
            return Err(bad("there must be at least one cell with at least one byte"));
        }
        if self.looks < 2 {
            return Err(bad("at least two looks are needed, so the newest one is whole while the next is written"));
        }
        if self.spare < self.cells {
            return Err(bad("spare must be at least the number of cells, so one write can change them all"));
        }
        let copies = self.cells.checked_add(self.spare).filter(|&c| u64::from(c) <= COPY_MASK).ok_or_else(|| bad("too many copies"))?;
        (|| {
            let table_at = up(RECORD_HEAD.checked_add(self.note_bytes as usize)?, 8)?;
            let record_stride = up(table_at.checked_add((self.cells as usize).checked_mul(8)?)?, LINE)?;
            let moves_at = 2 * PAGE;
            let records_at = up(moves_at.checked_add((self.cells as usize).checked_mul(8)?)?, LINE)?;
            let copy_stride = up(self.cell_bytes as usize, LINE)?;
            let copies_at = up(records_at.checked_add(record_stride.checked_mul(self.looks as usize)?)?, PAGE)?;
            let total = up(copies_at.checked_add(copy_stride.checked_mul(copies as usize)?)?, PAGE)?;
            (total <= isize::MAX as usize).then_some(Places { copies, record_stride, table_at, moves_at, records_at, copy_stride, copies_at, total })
        })()
        .ok_or_else(|| bad("the shape is too large"))
    }

    /// The most memory this can ever take, in bytes.
    pub fn most_memory(&self) -> io::Result<usize> {
        self.places().map(|p| p.total)
    }
}

/// The first page. It is written once, before anybody else can see the memory.
#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct Head {
    pub magic: u64,
    pub layout: u32,
    pub cells: u32,
    pub cell_bytes: u32,
    pub spare: u32,
    pub looks: u32,
    pub note_bytes: u32,
}

/// The words that change on every write. Only the writer ever writes them.
pub(crate) mod hot {
    use super::{LINE, PAGE};
    /// The number of the newest look. 0 means nothing was written yet.
    pub const NEWEST: usize = PAGE;
    /// Every look from this number on is still whole. The writer raises it before it writes over older memory.
    pub const WHOLE_FROM: usize = PAGE + LINE;
    /// What a sleeping reader sleeps on: the low half of the newest number.
    pub const BELL: usize = PAGE + 2 * LINE;
    /// 1 once the writer has finished for good.
    pub const ENDED: usize = PAGE + 3 * LINE;
    /// When the writer last knew the newest look to be right, on its own clock. It moves even when nothing changed.
    pub const TRUE_AT: usize = PAGE + 4 * LINE;
}
