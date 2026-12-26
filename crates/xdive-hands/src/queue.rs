use crate::lock;
use std::collections::VecDeque;
use std::sync::{Condvar, Mutex};

/// What may wait in one line. A full line holds up whoever fills it, so nothing big ever sits in memory.
const WAITING: usize = 524_288;

/// What the smallest piece takes to hold, so that a million empty ones count too.
const EACH: usize = 64;

pub(crate) struct Queue<T> {
    line: Mutex<Line<T>>,
    moved: Condvar,
}

struct Line<T> {
    items: VecDeque<(T, usize)>,
    bytes: usize,
    /// Takes nothing more, but its last item may still come.
    shut: bool,
    closed: bool,
}

#[derive(Debug, PartialEq)]
pub(crate) enum NoRoom {
    Full,
    Closed,
}

impl<T> Queue<T> {
    pub fn new() -> Self {
        Self { line: Mutex::new(Line { items: VecDeque::new(), bytes: 0, shut: false, closed: false }), moved: Condvar::new() }
    }

    pub fn push(&self, item: T, bytes: usize, wait: bool) -> Result<(), NoRoom> {
        let bytes = bytes.max(EACH);
        let mut line = lock(&self.line);
        while !line.shut && !line.items.is_empty() && line.bytes + bytes > WAITING {
            if !wait {
                return Err(NoRoom::Full);
            }
            line = self.moved.wait(line).unwrap_or_else(|e| e.into_inner());
        }
        if line.shut {
            return Err(NoRoom::Closed);
        }
        line.items.push_back((item, bytes));
        line.bytes += bytes;
        self.moved.notify_all();
        Ok(())
    }

    /// Waits for the next one. None: closed, and nothing is left.
    pub fn pop(&self) -> Option<T> {
        let mut line = lock(&self.line);
        loop {
            if let Some((item, bytes)) = line.items.pop_front() {
                line.bytes -= bytes;
                self.moved.notify_all();
                return Some(item);
            }
            if line.closed {
                return None;
            }
            line = self.moved.wait(line).unwrap_or_else(|e| e.into_inner());
        }
    }

    pub fn shut(&self) {
        lock(&self.line).shut = true;
        self.moved.notify_all();
    }

    /// Only the first close counts, so only its last item does.
    pub fn close(&self, last: Option<T>) {
        let mut line = lock(&self.line);
        line.shut = true;
        if !line.closed {
            line.closed = true;
            line.items.extend(last.map(|item| (item, 0)));
        }
        self.moved.notify_all();
    }

    pub fn closed(&self) -> bool {
        lock(&self.line).closed
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_pieces_fill_a_line_too() {
        let line = Queue::new();
        let taken = (0..WAITING).take_while(|_| line.push((), 0, false).is_ok()).count();
        assert_eq!(taken, WAITING / EACH);
    }
}
