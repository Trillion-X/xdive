//! Pictures of the screen. The app takes them only while somebody wants one: taking them all the time, and blacking out the
//! password fields in each, kept a Mac busy with nobody looking.

use super::{make_rpc_envelope, ComputerRpcHub, ComputerRpcInner, FrameSnapshot};
use serde_json::json;
use std::time::{Duration, Instant};

/// How long the app goes on after it was asked. An AI that works looks again before that, so it need not wait each time.
const APP_GOES_ON_S: u64 = 60;
/// How long this side counts on it: less, so the app never rests while somebody here believes it doesn't.
const COUNTED_ON: Duration = Duration::from_secs(50);
/// The app begins with this many seconds by itself, which shows that it may see the screen.
const FROM_THE_START: Duration = Duration::from_secs(8);
/// How long a picture may take after the app has rested.
pub(super) const MAY_TAKE: Duration = Duration::from_millis(1_500);

#[derive(Default)]
pub(super) struct Pictures {
    until: Option<Instant>,
    /// The app was asked to go on and has not sent one yet, so the last one is from before it rested.
    are_awaited: bool,
}

impl ComputerRpcInner {
    pub(super) fn pictures_begin(&mut self) {
        self.pictures = Pictures { until: Some(Instant::now() + FROM_THE_START), are_awaited: false };
    }

    pub(super) fn picture_came(&mut self) {
        if std::mem::take(&mut self.pictures.are_awaited) {
            self.prev_frame = None; // from before the rest: anything may have happened since
        }
    }

    fn want_screen(&mut self, now: Instant) {
        let Some(app) = &self.active_session else { return };
        let left = self.pictures.until.map_or(Duration::ZERO, |until| until.saturating_duration_since(now));
        if left > COUNTED_ON / 2 {
            return;
        }
        let ask = make_rpc_envelope("session.configure", Some(&app.session_id), json!({ "screen_for_s": APP_GOES_ON_S }));
        if app.outbound_tx.send(ask).is_ok() {
            self.pictures = Pictures { until: Some(now + COUNTED_ON), are_awaited: self.pictures.are_awaited || left.is_zero() };
        }
    }

    /// The last picture, when it shows the screen as it is. The app sends one only when something changed.
    pub(super) fn picture_now(&self) -> Option<&FrameSnapshot> {
        let rests = self.active_session.is_some() && self.pictures.until.is_some_and(|until| until <= Instant::now());
        self.latest_frame.as_ref().filter(|_| !rests && !self.pictures.are_awaited)
    }
}

impl ComputerRpcHub {
    /// Somebody looks at the screen from now on. Costs nothing when the app is taking pictures already.
    pub fn want_screen(&self) {
        self.lock().want_screen(Instant::now());
    }

    /// The screen as it is now, or None when the app sent no picture in time.
    pub(super) fn picture(&self, may_take: Duration) -> Option<FrameSnapshot> {
        let mut g = self.lock();
        g.want_screen(Instant::now());
        let (g, _) = self
            .frame_cv
            .wait_timeout_while(g, may_take, |g| g.picture_now().is_none() && g.active_session.is_some())
            .unwrap_or_else(|e| e.into_inner());
        g.picture_now().cloned()
    }

    /// The same, but it waits only for an app that has rested, never for one that has not shown it can send any.
    pub(super) fn picture_if_it_rested(&self) -> Option<FrameSnapshot> {
        let rested = { let g = self.lock(); g.latest_frame.is_some() && g.picture_now().is_none() };
        rested.then(|| self.picture(MAY_TAKE)).flatten()
    }

    #[cfg(test)]
    pub(super) fn has_rested(&self) {
        self.lock().pictures.until = Some(Instant::now());
    }
}
