//! Moments. `THE-FORMAT.md` says what a row is, `HOW-THE-PARTS-TALK.md` says what goes in and out.
//! No clock, files, network or screen in here: the same inputs give the same answers on every computer.

pub mod call;
pub mod check;
pub mod data;
pub mod fill;
pub mod fit;
pub mod friends;
pub mod keeper;
pub mod needs;
pub mod part;
mod people;
pub mod say;
pub mod shelf;
mod times;
#[cfg(feature = "stage")]
pub mod forces;
#[cfg(feature = "stage")]
pub mod run;
