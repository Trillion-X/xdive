//! ask <words> [somebody-was-in]: shows the box and prints the answer. For trying it on a real computer, never on somebody's.
use xdive_real_hand::{ask, control, Ask};

fn main() {
    let mut args = std::env::args().skip(1);
    let words = args.next().unwrap_or_else(|| control("Sam"));
    println!("{:?}", ask(&Ask { words: &words, window: 0, somebody_was_in: args.next().is_some() }));
}
