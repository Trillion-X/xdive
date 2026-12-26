//! The one door on the owner's computer. An ask goes in, pieces of an answer come out, then an end.
//!
//! No network and no user interface in here. The door holds the owner's yeses in memory, checks every ask against
//! them and against the owner's rules, and ends everything a guest started when it is stopped. What can be done
//! is whatever hands are registered behind it; the door never reads what an ask is about.

#[cfg_attr(unix, path = "disk/unix.rs")]
#[cfg_attr(windows, path = "disk/windows.rs")]
mod disk;
mod door;
mod family;
mod files;
mod kept;
mod message;
mod person;
mod programs;
mod queue;
pub mod starts;
mod work;
mod yes;

pub use door::{Answer, Checks, Door, Owner, Proof, Rules, StopEveryone};
pub use files::Files;
pub use message::{Ask, Can, Guest, Hand, Left, Out, Rule, Signed, Touches};
pub use person::person_signed;
pub use programs::Programs;
pub use work::Work;
pub use yes::{May, Until, Yes};

/// The most bytes in one piece. As base64 it fits a room message of 262,144 bytes with room to spare.
pub const PIECE: usize = 65_536;

pub(crate) fn lock<T>(of: &std::sync::Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    of.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Runs the README's example with the tests.
#[cfg(doctest)]
#[doc = include_str!("../README.md")]
struct Readme;
