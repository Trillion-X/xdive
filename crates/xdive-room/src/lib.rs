//! The rules of an xDive room: who is in, and who may see, say or ask for what, on which thing, until when.
//!
//! No network, clock, files, threads or chance in here. The caller checks who a connection belongs to, passes
//! the time as a counter, and sends out what comes back. The same calls in the same order give the same results.
//!
//! There is no list of kinds. People, things, actions and answers are described in their own words, which are
//! carried as they came and never read. The only names the room knows are its own few operations (see `Room::hear`).

mod message;
mod room;
mod told;

pub use message::{Answers, Keep, May, Message, Words};
pub use room::{Limits, Opening, Room};
pub use told::{Asked, Invited, Outcome, Person, Said, Tell, ThingView, Told, View};

/// Runs the README's example with the tests.
#[cfg(doctest)]
#[doc = include_str!("../README.md")]
struct Readme;
