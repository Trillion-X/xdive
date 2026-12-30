//! Verify the speaker off the microphone thread, then hand the approved PCM
//! to the connection's verified inbox. An interruption alone never approves audio.

use super::audio_capture::AudioCapturePipeline;
use super::ring_buffer::RING_CAPACITY_SAMPLES;
use super::session_ws::{is_live_silent_here, the_owner_talks_here, VerifiedInput, VerifiedTarget, VerifiedTargets};
use super::speaker_gate::{SpeakerGateDecision, THEIRS_AT};
use crate::state::ServiceState;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::thread::{self, JoinHandle};

const FIRST_LOOK: usize = 800 * 16;
const LAST_MOMENTS: usize = 1_000 * 16;
// Measured with forty people who read aloud, alone and with somebody else going on right after them: `who-goes-on-talking.py`.
const NEXT_LOOK: usize = 1_200 * 16;
const A_PAUSE: usize = 200 * 16;
/// Nobody can be told for sure by less than this. What follows without a breath is the same person's.
const A_WORD: usize = 500 * 16;
/// From here on it's the owner who goes on, and below the other it's somebody else (`SpeakerGateEngine::goes_on`). In between, more words tell.
const THE_OWNER: f64 = 0.7;
const SOMEBODY_ELSE: f64 = 0.4;
/// This close is whoever sits in a quiet room to their own saved voice. In a loud one everybody is further away, so each sentence sets its own bar.
const USUALLY: f64 = 0.7;

enum Said {
    To(VerifiedTarget),
    /// `quiet` is how long nobody has said a word at its end.
    More { pcm: Vec<i16>, quiet: usize },
    OverUs(Vec<i16>),
    Apart(Vec<i16>),
    Theirs,
    Over { pcm: Vec<i16>, quiet: usize, overlapped: bool },
    Break,
    #[cfg(test)]
    CaughtUp(mpsc::Sender<()>),
}

pub(super) struct LiveSentence {
    says: mpsc::Sender<Said>,
    is_theirs: Arc<AtomicBool>,
    passes_on: Option<JoinHandle<()>>,
    targets: VerifiedTargets,
    seq: u64,
    first: usize,
    given: usize,
    waits: bool,
}

pub(super) struct Undecided {
    says: mpsc::Sender<Said>,
    pub(super) seq: u64,
}

impl Undecided {
    pub(super) fn is_theirs(self) {
        let _ = self.says.send(Said::Theirs);
    }
}

impl LiveSentence {
    pub(super) fn begins(state: Arc<ServiceState>, before: Option<JoinHandle<()>>, first: usize, seq: u64) -> Self {
        let (says, hears) = mpsc::channel();
        let is_theirs = Arc::new(AtomicBool::new(false));
        let known = Arc::clone(&is_theirs);
        let passes_on = thread::Builder::new().name("xdive-live-sentence".into())
            .spawn(move || pass_on(&state, &hears, &known, before, first != 0, seq)).ok();
        Self { says, is_theirs, passes_on, targets: VerifiedTargets::new(), seq, first, given: first, waits: false }
    }

    pub(super) fn tracks(&mut self, targets: VerifiedTargets) {
        for (peer, target) in targets {
            if !self.targets.contains_key(&peer) {
                // Rekeying the same connection must not replay the sentence.
                if !self.targets.values().any(|old| old.ptr_eq(&target)) {
                    let _ = self.says.send(Said::To(target.clone()));
                }
                self.targets.insert(peer, target);
            }
        }
    }

    #[cfg(test)]
    pub(super) fn wait_for_checks(&self) {
        let (done, checks) = mpsc::channel();
        assert!(self.says.send(Said::CaughtUp(done)).is_ok());
        checks.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
    }

    pub(super) fn is_theirs(&self) -> bool {
        self.is_theirs.load(Ordering::Acquire)
    }

    pub(super) fn goes_on(&mut self, heard: &AudioCapturePipeline, we_talk: bool) {
        let until = heard.buffered_samples();
        if heard.somebody_talks_over_us() {
            self.waits = false;
        } else if we_talk {
            self.waits = true;
            return;
        } else if self.waits {
            if self.is_theirs() && heard.is_in_a_pause() {
                return;
            }
            self.waits = false;
            if self.given == self.first {
                self.hands_over(heard, until.saturating_sub(LAST_MOMENTS), Said::Apart);
            } else {
                self.hands_over(heard, until, Said::OverUs);
            }
        }
        let quiet = heard.quiet_samples();
        self.hands_over(heard, until, |pcm| Said::More { pcm, quiet });
    }

    fn hands_over(&mut self, heard: &AudioCapturePipeline, until: usize, what: impl FnOnce(Vec<i16>) -> Said) {
        if until > self.given {
            let mut pcm = heard.said_from(self.given);
            pcm.truncate(until - self.given);
            let _ = self.says.send(what(pcm));
            self.given = until;
        }
    }

    pub(super) fn ends_as_they_talk_over_us(&mut self, heard: &AudioCapturePipeline, from: usize, is_the_owner: bool) -> Option<usize> {
        self.hands_over(heard, from.min(heard.buffered_samples()), Said::OverUs);
        let goes_on = is_the_owner && (self.is_theirs() || from < self.first + FIRST_LOOK);
        (!goes_on).then_some(self.given)
    }

    pub(super) fn is_over(self, pcm_16k: &[i16], quiet: usize) -> (Undecided, Option<JoinHandle<()>>) {
        let pcm = pcm_16k[self.given.min(pcm_16k.len())..].to_vec();
        let _ = self.says.send(Said::Over { pcm, quiet, overlapped: self.waits });
        (Undecided { says: self.says, seq: self.seq }, self.passes_on)
    }

    pub(super) fn breaks_off(self) -> Option<JoinHandle<()>> {
        let _ = self.says.send(Said::Break);
        self.passes_on
    }

    pub(super) fn abort(self) -> Option<JoinHandle<()>> {
        self.passes_on
    }
}

pub(super) fn verified_owner(voice: &SpeakerGateDecision) -> bool {
    voice.admitted && voice.is_me && voice.score.is_some_and(|score| score >= THEIRS_AT)
}

fn is_surely_the_owner(state: &ServiceState, pcm: &[i16]) -> bool {
    let pcm = &pcm[pcm.len().saturating_sub(RING_CAPACITY_SAMPLES)..];
    verified_owner(&state.voice_runtime().gate_speaker_16k_ex(state, pcm, false, None))
}

/// What came after the words that are surely the owner's. Somebody else may go on right after them, so each new piece is looked at too before it
/// goes out: while they speak on, and as soon as they pause, so that nobody waits for their last words. Only words are compared, never the quiet
/// between them.
#[derive(Default)]
struct Newest {
    pcm: Vec<i16>,
    words: Vec<i16>,
    /// The owner's last words before it.
    before: Vec<i16>,
    quiet: usize,
    look_at: usize,
    has_looked: bool,
    /// Whether the words right before it were the owner's, as long as nobody has taken a breath since.
    same: Option<bool>,
    closest: f64,
}

impl Newest {
    fn hears(&mut self, pcm: Vec<i16>, quiet: usize) {
        self.words.extend(&pcm[..pcm.len().saturating_sub(quiet)]);
        self.pcm.extend(pcm);
        self.quiet = quiet;
        self.has_looked &= quiet >= A_PAUSE;
    }

    fn goes_out(&mut self, said: &mut Vec<i16>) {
        self.same = if self.quiet >= A_PAUSE { None } else if self.words.is_empty() { self.same } else { Some(true) };
        said.append(&mut self.pcm);
        self.before.append(&mut self.words);
        self.before.drain(..self.before.len().saturating_sub(4 * NEXT_LOOK));
    }

    /// It goes along with what was `said`, or never goes out, or waits until it can be told.
    fn joins(&mut self, state: &ServiceState, said: &mut Vec<i16>, is_last: bool) {
        let (words, paused) = (self.words.len(), self.quiet >= A_PAUSE);
        if words > 0 && words < self.look_at && !is_last && (!paused || self.has_looked) { return; }
        let voices = state.voice_runtime();
        if self.closest == 0.0 && words > 0 { self.closest = voices.how_close_to_the_owner(state, &said[said.len().saturating_sub(RING_CAPACITY_SAMPLES)..]).max(THEIRS_AT); }
        let is_theirs = if words == 0 { Some(true) } else { self.same.filter(|_| words < A_WORD) }.or_else(|| {
            let before = &self.before[self.before.len().saturating_sub(words.max(NEXT_LOOK.saturating_sub(words)))..];
            let (goes_on, close) = voices.the_owner_goes_on(state, before, &self.words, (self.closest / USUALLY).min(1.0));
            // A word or two can't be as sure as a sentence.
            let long = words as f64 / 16_000.0;
            let is_theirs = goes_on >= THE_OWNER.min(long);
            if is_theirs && words >= A_WORD { self.closest = self.closest.max(close); }
            (is_theirs || is_last || goes_on < SOMEBODY_ELSE.min(long)).then_some(is_theirs)
        });
        match is_theirs {
            Some(true) => self.goes_out(said),
            Some(false) => {
                self.same = Some(false).filter(|_| !paused);
                self.pcm.clear();
                self.words.clear();
            }
            None => {
                self.has_looked = paused;
                if words >= self.look_at { self.look_at = words * 3 / 2; }
                return;
            }
        }
        (self.look_at, self.has_looked) = (NEXT_LOOK, false);
    }
}

fn pass_on(state: &Arc<ServiceState>, hears: &mpsc::Receiver<Said>, known: &AtomicBool, mut before: Option<JoinHandle<()>>, split: bool, seq: u64) {
    crate::live_pictures::somebody_waits();
    let (mut said, mut apart, mut targets, mut look_at, mut over) = (Vec::new(), Vec::new(), Vec::new(), FIRST_LOOK, false);
    let mut newest = Newest { look_at: NEXT_LOOK, ..Default::default() };
    let theirs = || known.load(Ordering::Acquire);
    let mut has_come_back = false;
    while !(over && theirs()) {
        match hears.recv() {
            #[cfg(test)]
            Ok(Said::CaughtUp(done)) => { let _ = done.send(()); }
            Ok(Said::To(target)) => targets.push((target, 0)),
            Ok(Said::More { pcm, quiet }) => {
                newest.hears(pcm, quiet);
                if !theirs() { newest.goes_out(&mut said); }
            }
            Ok(Said::OverUs(pcm)) => {
                if theirs() { newest.joins(state, &mut said, true); }
                if !theirs() || is_surely_the_owner(state, &pcm) {
                    newest.hears(pcm, 0);
                    newest.goes_out(&mut said);
                }
            }
            Ok(Said::Apart(pcm)) => apart = pcm,
            Ok(Said::Theirs) => {
                if split && !is_surely_the_owner(state, &said) {
                    break;
                }
                if !apart.is_empty() && is_surely_the_owner(state, &apart) {
                    said.splice(0..0, std::mem::take(&mut apart));
                }
                known.store(true, Ordering::Release);
            }
            Ok(Said::Over { pcm, quiet, overlapped }) => {
                if theirs() && overlapped { newest.joins(state, &mut said, true); }
                if !theirs() || !overlapped || is_surely_the_owner(state, &pcm) { newest.hears(pcm, quiet); }
                if !theirs() || overlapped { newest.goes_out(&mut said); }
                over = true;
            }
            Ok(Said::Break) => {
                over = true;
                if !theirs() {
                    known.store(said.len() >= FIRST_LOOK && is_surely_the_owner(state, &said), Ordering::Release);
                }
            }
            Err(_) => break,
        }
        if !theirs() && !over && said.len() >= look_at {
            look_at = said.len() * 3 / 2;
            known.store(is_surely_the_owner(state, &said), Ordering::Release);
        }
        if theirs() {
            newest.joins(state, &mut said, over);
            if let Some(earlier) = before.take() {
                let _ = earlier.join();
            }
            if targets.is_empty() { continue; }
            // Before the live voice hears them, so that its answer finds the way back to this Mac.
            if !std::mem::replace(&mut has_come_back, true) { the_owner_talks_here(state); }
            if is_live_silent_here(state) { continue; }
            for (target, passed) in &mut targets {
                VerifiedInput::offer(target, state, &said, passed, over, seq);
            }
        }
    }
    if let Some(earlier) = before.take() {
        let _ = earlier.join();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_words_are_compared_and_a_breath_is_where_somebody_else_can_begin() {
        let (mut newest, mut said) = (Newest::default(), Vec::new());
        for (quiet, same) in [(0, Some(true)), (A_PAUSE / 2, Some(true)), (16_000, None), (0, Some(true))] {
            newest.hears(vec![7; 16_000 - quiet].into_iter().chain(vec![0; quiet]).collect(), quiet);
            newest.goes_out(&mut said);
            assert_eq!(newest.same, same, "{quiet}");
        }
        assert_eq!((said.len(), newest.before.len()), (64_000, 48_000 - A_PAUSE / 2));
        assert!(newest.before.iter().all(|sound| *sound == 7), "never the quiet between them");
    }
}
