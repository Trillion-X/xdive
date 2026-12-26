use crate::door::Inner;
use crate::queue::{NoRoom, Queue};
use crate::yes::Page;
use crate::{lock, Guest, Left, Out, PIECE};
use serde_json::Value;
use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak};
use std::time::{Duration, Instant};

/// One ask that is being done. It lives as long as the yes it was started under, and no longer.
pub struct Work {
    /// None: the owner's own side.
    pub from: Option<Guest>,
    pub number: u64,
    page: Arc<Page>,
    door: Weak<Inner>,
    /// Whether `Door::feed` may give it bytes.
    pub(crate) fed: bool,
    /// Only this ask was stopped.
    alone: AtomicBool,
    /// What it touches, once the rules have let it through.
    touches: OnceLock<Value>,
    /// Whether a step is being done now.
    step: Mutex<bool>,
    stepped: Condvar,
    coming: Queue<Vec<u8>>,
    going: Queue<Out>,
}

impl Work {
    pub(crate) fn new(from: Option<Guest>, number: u64, page: Arc<Page>, door: Weak<Inner>, fed: bool) -> Self {
        Self {
            from,
            number,
            page,
            door,
            fed,
            alone: AtomicBool::new(false),
            touches: OnceLock::new(),
            step: Mutex::new(false),
            stepped: Condvar::new(),
            coming: Queue::new(),
            going: Queue::new(),
        }
    }

    pub fn over(&self) -> bool {
        self.alone.load(SeqCst) || !self.page.live()
    }

    pub(crate) fn left_of_yes(&self) -> Option<Duration> {
        self.page.given.left()
    }

    /// Ask this between pieces.
    pub fn go_on(&self) -> Result<(), Out> {
        if self.over() {
            return Err(Out::Stopped);
        }
        Ok(())
    }

    /// For what lands at one moment: a program's start, a file taking another's place. It is done whole or, once
    /// stopped, not at all. `Door::stop` waits about a second for one that had begun, and tells the hand to stop
    /// again after it, however late that is. Never wait for a guest in one.
    pub fn step<T>(&self, land: impl FnOnce() -> Result<T, Out>) -> Result<T, Out> {
        struct Done<'a>(&'a Work);
        impl Drop for Done<'_> {
            fn drop(&mut self) {
                *lock(&self.0.step) = false;
                self.0.stepped.notify_all();
            }
        }
        let mut step = self.stepped.wait_while(lock(&self.step), |step| *step).unwrap_or_else(|e| e.into_inner());
        self.go_on()?;
        *step = true;
        let _done = Done(self);
        drop(step);
        land()
    }

    /// Hand over a piece. Waits while the reader is behind.
    pub fn say(&self, piece: Out) -> Result<(), Out> {
        self.go_on()?;
        let bytes = match &piece {
            Out::Bytes(_, bytes) => bytes.len(),
            // Words are counted as a full piece: few, and never far from that at most.
            _ => PIECE,
        };
        self.going.push(piece, bytes, true).map_err(|_| Out::Stopped)
    }

    /// The next bytes this is given. None: that was all.
    pub fn next(&self) -> Result<Option<Vec<u8>>, Out> {
        let next = self.coming.pop();
        self.go_on()?;
        if next.is_none() && self.ended() {
            return Err(Out::Stopped);
        }
        Ok(next)
    }

    pub fn takes_nothing(&self) {
        self.coming.close(None);
    }

    /// Another ask of the same page that is running, by its number. Nobody reaches anyone else's.
    pub fn other(&self, number: u64) -> Result<Arc<Work>, Out> {
        let other = self.door.upgrade().and_then(|door| door.running(&self.page.guest.name, number));
        other.ok_or_else(|| Out::Refused(format!("Nothing of yours is running with number {number}.")))
    }

    /// Null until the rules have let it through.
    pub fn touches(&self) -> &Value {
        self.touches.get().unwrap_or(&Value::Null)
    }

    pub(crate) fn started(&self, touches: Value) {
        let _ = self.touches.set(touches);
    }

    pub(crate) fn is_started(&self) -> bool {
        self.touches.get().is_some()
    }

    /// Gives it bytes to read. `wait`: until there is room, instead of failing.
    pub fn feed(&self, bytes: Vec<u8>, wait: bool) -> Result<(), String> {
        let size = bytes.len();
        if size > PIECE * 4 {
            return Err(format!("One piece holds at most {} bytes.", PIECE * 4));
        }
        self.coming.push(bytes, size, wait).map_err(|why| match why {
            NoRoom::Full => "It isn't reading what it was given. Try again in a moment.".into(),
            NoRoom::Closed => "It takes nothing more.".into(),
        })
    }

    pub(crate) fn stop_alone(&self) {
        self.alone.store(true, SeqCst);
    }

    /// Wakes whoever waits in here, so they see that it is over.
    pub(crate) fn wake(&self) {
        self.coming.close(None);
        self.going.shut();
    }

    /// Waits for a step that had begun, but not past `until`. False: it is still being done.
    pub(crate) fn step_is_over(&self, until: Instant) -> bool {
        let wait = until.saturating_duration_since(Instant::now());
        let (step, _) = self.stepped.wait_timeout_while(lock(&self.step), wait, |step| *step).unwrap_or_else(|e| e.into_inner());
        !*step
    }

    /// Only the first end counts. A step that can't be undone calls this itself, so that a stop right after it
    /// can't say it never happened.
    pub fn finish(&self, end: Out) {
        self.going.close(Some(end));
        self.coming.close(None);
    }

    pub fn done(&self, words: Value) -> Value {
        self.finish(Out::Done(words.clone()));
        words
    }

    pub(crate) fn ended(&self) -> bool {
        self.going.closed()
    }

    /// The next piece, and at last the end. Then none.
    pub(crate) fn hear(&self) -> Option<Out> {
        self.going.pop()
    }

    pub(crate) fn left(&self, what: Value) -> Left {
        Left { from: self.from.clone(), number: self.number, what }
    }
}
