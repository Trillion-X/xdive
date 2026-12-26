use crate::lock;
use serde::Serialize;
use std::collections::BTreeMap;
use std::sync::Mutex;
use std::thread::{self, Thread};
use std::time::{Duration, Instant};
use xdive_hands::{Guest, Out, Work};

/// A computer has one keyboard and one pointer, so whatever acts goes one at a time. Next is whoever's last turn was
/// longest ago, so somebody with ten asks holds up nobody by more than one of them.
#[derive(Default)]
pub(crate) struct Line(Mutex<State>);

#[derive(Default)]
struct State {
    tickets: u64,
    now: Option<Waiting>,
    waiting: Vec<Waiting>,
    /// The ticket of each person's last turn, for as long as anybody waits.
    last: BTreeMap<String, u64>,
}

struct Waiting {
    ticket: u64,
    place: Place,
    thread: Thread,
    since: Instant,
}

/// Somebody who has the hands, or waits for them.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Place {
    /// None: the owner's own side.
    pub from: Option<Guest>,
    pub number: u64,
    pub action: String,
    pub has_them: bool,
    pub for_ms: u64,
}

fn person(from: &Option<Guest>) -> &str {
    from.as_ref().map_or("", |guest| &guest.key)
}

impl State {
    fn next(&self) -> Option<&Waiting> {
        let turn = |one: &&Waiting| (self.last.get(person(&one.place.from)).copied().unwrap_or(0), one.ticket);
        self.waiting.iter().min_by_key(turn)
    }

    fn wake_next(&mut self) {
        if self.waiting.is_empty() {
            self.last.clear();
        }
        if self.now.is_none() {
            if let Some(next) = self.next() {
                next.thread.unpark();
            }
        }
    }
}

/// The hands are yours until this is dropped.
pub(crate) struct Turn<'a> {
    line: &'a Line,
    ticket: u64,
}

impl Line {
    pub fn take(&self, work: &Work, action: &str) -> Result<Turn<'_>, Out> {
        let turn = {
            let mut state = lock(&self.0);
            state.tickets += 1;
            let ticket = state.tickets;
            let place = Place { from: work.from.clone(), number: work.number, action: action.into(), has_them: false, for_ms: 0 };
            state.waiting.push(Waiting { ticket, place, thread: thread::current(), since: Instant::now() });
            Turn { line: self, ticket }
        };
        loop {
            // Dropping the turn also leaves the line.
            work.go_on()?;
            {
                let mut state = lock(&self.0);
                if state.now.is_none() && state.next().is_some_and(|next| next.ticket == turn.ticket) {
                    let at = state.waiting.iter().position(|one| one.ticket == turn.ticket);
                    let mut mine = state.waiting.remove(at.expect("it was found just now"));
                    mine.since = Instant::now();
                    state.last.insert(person(&mine.place.from).into(), mine.ticket);
                    state.now = Some(mine);
                    return Ok(turn);
                }
            }
            thread::park();
        }
    }

    /// Whoever has the hands is first.
    pub fn see(&self) -> Vec<Place> {
        let state = lock(&self.0);
        let mut waiting: Vec<_> = state.waiting.iter().collect();
        waiting.sort_by_key(|one| (state.last.get(person(&one.place.from)).copied().unwrap_or(0), one.ticket));
        let say = |one: &Waiting, has_them| Place { has_them, for_ms: one.since.elapsed().as_millis() as u64, ..one.place.clone() };
        state.now.iter().map(|one| say(one, true)).chain(waiting.into_iter().map(|one| say(one, false))).collect()
    }

    /// Whether whoever has the hands had them for so long while somebody else waits.
    pub fn is_held(&self, for_: Duration) -> bool {
        let state = lock(&self.0);
        let others = |now: &Waiting| state.waiting.iter().any(|one| person(&one.place.from) != person(&now.place.from));
        state.now.as_ref().is_some_and(|now| now.since.elapsed() >= for_ && others(now))
    }

    /// Everybody who waits looks again whether they were stopped.
    pub fn wake(&self) {
        lock(&self.0).waiting.iter().for_each(|one| one.thread.unpark());
    }
}

impl Drop for Turn<'_> {
    fn drop(&mut self) {
        let mut state = lock(&self.line.0);
        if state.now.as_ref().is_some_and(|now| now.ticket == self.ticket) {
            state.now = None;
        }
        state.waiting.retain(|one| one.ticket != self.ticket);
        state.wake_next();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_turn_is_long_only_when_somebody_else_waits() {
        let one = |key: &str| {
            let from = Some(Guest { key: key.into(), under: key.into(), name: key.into() });
            Waiting { ticket: 1, place: Place { from, number: 1, action: "type_text".into(), has_them: false, for_ms: 0 }, thread: thread::current(), since: Instant::now() }
        };
        let line = Line::default();
        let held = || line.is_held(Duration::ZERO);
        assert!(!held());
        lock(&line.0).now = Some(one("sam"));
        assert!(!held());
        lock(&line.0).waiting.push(one("sam"));
        assert!(!held(), "they only hold up themselves");
        lock(&line.0).waiting.push(one("kim"));
        assert!(held() && !line.is_held(Duration::from_secs(60)));
    }
}
