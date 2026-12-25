//! The same steps as `src/writer.rs` and `src/reader.rs`, with nothing else around them, run through every order that
//! the memory rules allow. Two cells, one spare copy each, two looks: the smallest board on which memory is used again.
//!
//! Every step has the line of the real code it stands for. Change one there, change it here.
#![cfg(test)]

use loom::sync::atomic::{fence, AtomicU64, Ordering::*};
use loom::sync::Arc;
use loom::thread;

const CELLS: usize = 1;
const COPIES: usize = 2;
const LOOKS: u64 = 2;

struct Board {
    newest: AtomicU64,
    whole_from: AtomicU64,
    /// Which look each record holds, and its one entry: the number that changed the cell, times 10, plus the copy.
    record: [AtomicU64; LOOKS as usize],
    entry: [AtomicU64; LOOKS as usize],
    /// Two words in each copy, so half a write can show.
    copy: [[AtomicU64; 2]; COPIES],
}

fn board() -> Board {
    let n = || AtomicU64::new(0);
    Board { newest: n(), whole_from: n(), record: [n(), n()], entry: [n(), n()], copy: [[n(), n()], [n(), n()]] }
}

/// `writes` looks, each changing the one cell. `say_first` is the rule being checked: raise `whole_from` before memory is
/// used again.
fn write(b: &Board, writes: u64, say_first: bool) {
    let raise = |to: u64, now: &mut u64| {
        if to > *now {
            *now = to;
            if say_first {
                b.whole_from.store(to, Relaxed); // Writer::whole_from
                fence(Release);
            }
        }
    };
    let mut whole_from = 0;
    let mut free: Vec<(usize, u64)> = (0..COPIES).rev().map(|c| (c, 0)).collect();
    let mut holds = None;
    for number in 1..=writes {
        let (copy, since) = free.remove(0); // Writer::take, the longest free one
        raise(since, &mut whole_from);
        for w in &b.copy[copy] {
            w.store(number, Relaxed); // Write::replace, the new content
        }
        if let Some(before) = holds.replace(copy) {
            free.push((before, number)); // Write::publish, the copy no later look points at
        }
        raise((number + 1).saturating_sub(LOOKS), &mut whole_from);
        let r = (number % LOOKS) as usize;
        b.record[r].store(number, Relaxed);
        b.entry[r].store(number * 10 + copy as u64, Relaxed);
        b.newest.store(number, Release);
    }
}

/// One look, read as `Reader::read` does. Answers with what it saw if the look was whole.
fn read(b: &Board) -> Option<(u64, u64, [u64; 2], u64)> {
    let number = b.newest.load(Acquire); // Reader::look
    if number == 0 {
        return None;
    }
    let r = (number % LOOKS) as usize;
    let (record, entry) = (b.record[r].load(Relaxed), b.entry[r].load(Relaxed));
    let copy = &b.copy[(entry % 10) as usize % COPIES];
    let has = [copy[0].load(Relaxed), copy[1].load(Relaxed)];
    fence(Acquire); // Look::is_whole
    (b.whole_from.load(Relaxed) <= number).then_some((number, record, has, entry / 10))
}

fn check(say_first: bool) {
    loom::model(move || {
        assert_eq!(CELLS, 1);
        let b = Arc::new(board());
        let w = {
            let b = b.clone();
            thread::spawn(move || write(&b, 3, say_first))
        };
        if let Some((number, record, has, changed_at)) = read(&b) {
            assert_eq!(record, number, "the record was another look's");
            assert_eq!(changed_at, number);
            assert_eq!(has, [number, number], "half of another write was in look {number}");
        }
        w.join().unwrap();
        let (number, _, has, _) = read(&b).expect("the last look is always whole");
        assert_eq!((number, has), (3, [3, 3]));
    });
}

#[test]
fn a_whole_look_is_whole_in_every_order() {
    check(true);
}

/// If the checker couldn't find the fault when the rule is broken, its silence above would mean nothing.
#[test]
#[should_panic]
fn without_the_rule_the_checker_finds_the_fault() {
    check(false);
}
