//! A sound talks over an AI, and only a moment later it's known whether words came with it. Until then the turn it interrupted waits here. Words or a
//! stop end it, and after a cough it goes on as if nothing had been.

use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use crate::state::ActiveUserTurnGrant;

/// The number of the sound, and the turn it interrupted.
type Interrupted = (u64, Option<ActiveUserTurnGrant>);

#[derive(Default)]
pub(crate) struct CutOff {
    now: Mutex<Option<Interrupted>>,
    /// The newest turn that words opened or a stop ended. A sound alone makes nothing old.
    newest: AtomicU64,
    /// So much of what was said is still being written down.
    clips: AtomicUsize,
}

/// Something was said, and nobody has written it down yet.
pub(crate) struct Clip(Arc<CutOff>);

impl Drop for Clip {
    fn drop(&mut self) {
        self.0.clips.fetch_sub(1, Ordering::AcqRel);
    }
}

impl CutOff {
    fn now(&self) -> MutexGuard<'_, Option<Interrupted>> {
        self.now.lock().unwrap_or_else(|held| held.into_inner())
    }

    pub(crate) fn a_clip_comes(self: &Arc<Self>) -> Clip {
        self.clips.fetch_add(1, Ordering::AcqRel);
        Clip(Arc::clone(self))
    }

    /// A second sound right after the first has cut off the same turn.
    pub(crate) fn by(&self, sound: u64, turn: Option<ActiveUserTurnGrant>) {
        let mut now = self.now();
        if turn.is_some() || now.is_none() { *now = Some((sound, turn)); }
    }

    /// Words came with the sound, or the person wanted quiet.
    pub(crate) fn was_meant(&self) {
        if let Some((sound, _)) = self.now().take() { self.newest.fetch_max(sound, Ordering::AcqRel); }
    }

    /// Words opened this turn, or a stop ended it.
    pub(crate) fn counts(&self, turn: u64) {
        self.was_meant();
        self.newest.fetch_max(turn, Ordering::AcqRel);
    }

    /// The newest turn that counts. As long as nobody knows what a sound was, it may have been words.
    pub(crate) fn newest(&self) -> u64 {
        let sound = self.now().as_ref().map_or(0, |(sound, _)| *sound);
        sound.max(self.newest.load(Ordering::Acquire))
    }

    pub(crate) fn is_open(&self) -> bool {
        self.now().is_some()
    }

    /// Something that was said is still being written down, and there may be words in it.
    pub(crate) fn is_unsure(&self) -> bool {
        self.clips.load(Ordering::Acquire) > 0
    }

    /// No words came with the sound: what it interrupted goes on.
    pub(crate) fn was_nothing(&self) -> Option<Interrupted> {
        self.now().take()
    }
}
