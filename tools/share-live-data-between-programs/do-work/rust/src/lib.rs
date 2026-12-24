//! **One program writes. Any number read, live, from the same memory.**
//!
//! The writer keeps a board of cells: the square pieces of a screen, where each cursor is, a list of who is here. It
//! changes some cells and publishes, and that is one *look*. A reader sees whole looks only, and always the newest one.
//! It can ask which cells changed since any earlier look, and reads those cells in place. It can also ask since when a cell
//! has been moving, to tell news from a cursor that blinks.
//!
//! - **Nobody waits for anybody.** The writer doesn't know its readers. A slow or stopped reader costs it nothing.
//! - **Nothing is copied for a reader.** Twenty readers look at the same bytes.
//! - **Nothing grows.** All memory is fixed by the [`Shape`], and taken only when first used.
//! - **Nothing is left behind.** The memory has no name and is no file. When the writer ends, it is wiped.
//! - **A reader can only read.** The system enforces it on the handle it gets.
//! - **It doesn't know what is in the cells.**
//!
//! What makes it fast: the bytes are found once and their address is kept, one number is checked after reading instead of
//! a lock taken before it, each word that changes is alone on its cache line, and the reader pays for finding out what is
//! new, never the writer.

#[cfg(unix)]
mod bell;
#[cfg(unix)]
mod c;
#[cfg(unix)]
pub mod colour;
#[cfg(unix)]
mod memory;
#[cfg(unix)]
mod moves;
#[cfg(unix)]
pub mod pass;
#[cfg(unix)]
pub mod picture;
#[cfg(unix)]
mod reader;
mod shape;
#[cfg(unix)]
pub mod small;
#[cfg(unix)]
mod writer;

#[cfg(unix)]
pub use moves::{Moves, REST};
#[cfg(unix)]
pub use reader::{Got, Look, Reader, Waited};
pub use shape::{Shape, LINE, PAGE};
#[cfg(unix)]
pub use writer::{Write, Writer};
