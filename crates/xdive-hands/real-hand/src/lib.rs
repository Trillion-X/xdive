//! One call, three answers. The system's own box shows our words, and it takes whatever the owner logs in with to say
//! yes. A face can do that by itself, so first show the same words in your own window and wait for a press.
//!
//! What a yes is worth against a program that already runs as the owner is in the README. It is less.

use std::sync::{Mutex, TryLockError};
use std::time::Duration;

#[cfg_attr(target_os = "linux", path = "linux.rs")]
#[cfg_attr(windows, path = "windows.rs")]
#[cfg_attr(not(any(target_os = "linux", windows)), path = "other.rs")]
mod system;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Answer {
    Approved,
    /// The owner said no, or nobody said yes. Why, in words for the owner.
    Refused(String),
    /// This computer has no way to ask. Nobody said no: ask on the owner's phone.
    NoWay(String),
}

pub struct Ask<'a> {
    /// What the owner says yes to, at most `MOST` bytes. `control` makes the ones for a friend.
    pub words: &'a str,
    /// Windows: the window the box belongs to (its HWND). Without one there is no box. Linux has no use for it.
    pub window: isize,
    /// Did anybody but the owner ever have control of this computer? A restart doesn't undo what they left. If you can't
    /// tell, say yes. The owner then says yes on their phone.
    pub somebody_was_in: bool,
}

/// Linux cuts a longer line in the middle: 80 bytes, less the program's name.
pub const MOST: usize = 70;
/// How long the box stays open.
pub const PATIENCE: Duration = Duration::from_secs(120);

/// The words for giving a friend control. A friend picks their own name, so it is cleaned, and cut where it doesn't fit.
/// When it was cut, or somebody else's looks the same, your own window has to show who it is.
pub fn control(who: &str) -> String {
    let words = |who: &str| format!("{who} and their AIs can do what you can do on this computer");
    let who = clean(who);
    let who = if who.is_empty() { "Somebody" } else { &who };
    if words(who).len() <= MOST {
        return words(who);
    }
    let short = (0..who.len()).rev().filter(|&at| who.is_char_boundary(at)).map(|at| format!("{}…", who[..at].trim_end()));
    short.map(|who| words(&who)).find(|words| words.len() <= MOST).unwrap_or_default()
}

/// Shows the box and waits for the answer, on this thread, for at most `PATIENCE`. Never call it from the thread of your
/// own window, which would stand still meanwhile.
pub fn ask(ask: &Ask) -> Answer {
    static ONE: Mutex<()> = Mutex::new(());
    // A second box right after the first looks like a wrong password, and gets it typed again, for somebody else.
    let _one = match ONE.try_lock() {
        Err(TryLockError::WouldBlock) => return Answer::Refused("Another question is open.".into()),
        Ok(one) => one,
        Err(TryLockError::Poisoned(one)) => one.into_inner(),
    };
    if ask.words.is_empty() || ask.words.len() > MOST || clean(ask.words) != ask.words {
        return Answer::NoWay("The system's box can't show these words as they are.".into());
    }
    // Whoever ran programs as the owner may have changed what draws the box, or left something that reads the keys.
    if ask.somebody_was_in {
        let why = "Somebody else had control of this computer, so what they left could read or change your answer.";
        return Answer::NoWay(why.into());
    }
    system::ask(ask)
}

/// Letters that show as nothing.
const UNSEEN: &str = "\u{115f}\u{1160}\u{3164}\u{ffa0}";

/// Letters, digits, and the little that names and sentences need. The rest could break out of the box's sentence.
fn clean(words: &str) -> String {
    let fine = |c: char| c.is_alphanumeric() && !UNSEEN.contains(c) || "-.,'’…".contains(c);
    let kept: String = words.chars().map(|c| if fine(c) { c } else { ' ' }).collect();
    kept.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_words_always_fit_and_never_break_out() {
        assert_eq!(control("Sam"), "Sam and their AIs can do what you can do on this computer");
        assert_eq!(control(" \u{3164}\u{115f}\u{1160}\u{ffa0} "), "Somebody and their AIs can do what you can do on this computer");
        assert_eq!(control("Christopher Bell"), "Christopher Bell and their AIs can do what you can do on this computer");
        assert_eq!(control("Christopher Bella"), "Christopher B… and their AIs can do what you can do on this computer");
        for name in ["Александра", "प्रिया", "李小龍李小龍", "O'Neil", "a' as user root", "$(user)<b>x</b>\n\u{202e}`", &"x".repeat(9999), "🦊", "…………"] {
            let words = control(name);
            assert!(!words.is_empty() && words.len() <= MOST, "{words}");
            assert_eq!(clean(&words), words);
            assert!(words.ends_with(" can do what you can do on this computer"), "{words}");
        }
    }

    #[test]
    fn words_that_would_be_changed_are_not_shown() {
        for words in ["", "one\ntwo", "\u{3164}", "`", "$(user)", &"x".repeat(MOST + 1)] {
            assert!(matches!(ask(&Ask { words, window: 0, somebody_was_in: false }), Answer::NoWay(_)));
        }
    }
}
