//! Tells what just changed from what moves all the time: a cursor that blinks, a film, a clock with seconds.

use std::time::Duration;

/// A cell left alone for this long is at rest. One that changes again sooner has been moving all along.
pub const REST: Duration = Duration::from_millis(1500);

/// How a cell has been moving. Milliseconds on the writer's own clock, which begin again after 49 days.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Moves {
    since: u32,
    last: u32,
}

fn from_to(from: u32, to: u32) -> Duration {
    let ms = to.wrapping_sub(from);
    // More than half the way round is a time before it: two clocks never read in quite the same moment.
    Duration::from_millis(if ms > u32::MAX / 2 { 0 } else { ms.into() })
}

fn round(ns: u64) -> u32 {
    (ns / 1_000_000) as u32
}

impl Moves {
    pub(crate) fn of(word: u64) -> Moves {
        Moves { since: (word >> 32) as u32, last: word as u32 }
    }

    pub(crate) fn word(self) -> u64 {
        u64::from(self.since) << 32 | u64::from(self.last)
    }

    /// It changed again at `at`.
    pub(crate) fn again(self, at: u64) -> Moves {
        let last = round(at);
        Moves { since: if self.word() == 0 || from_to(self.last, last) >= REST { last } else { self.since }, last }
    }

    /// How long it went on changing without a rest, up to its last change. Nothing when it changed only once.
    pub fn lasted(self) -> Duration {
        from_to(self.since, self.last)
    }

    /// How long it has been left alone at `now`, in nanoseconds on the writer's own clock.
    pub fn left_alone(self, now: u64) -> Duration {
        from_to(self.last, round(now))
    }
}
