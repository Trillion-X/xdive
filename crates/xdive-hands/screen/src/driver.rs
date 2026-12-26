use crate::lock;
use crate::look::Window;
use cua_driver_sdk::{
    ConfiguredDriverOptions, CuaDriver, CuaDriverSession, DriverError, RuntimeAuthorizationOptions, SessionPermissionMode, ToolResult,
    TrustedSessionOptions,
};
use cua_driver_core::desktop_state::{desktop, DesktopWatch, Event};
use cua_driver_core::pointer_shape::pointer_shape_backend;
#[cfg(target_os = "linux")]
use platform_linux as platform;
#[cfg(target_os = "macos")]
use platform_macos as platform;
#[cfg(target_os = "windows")]
use platform_windows as platform;
use serde_json::Value;
use std::future::Future;
use std::pin::pin;
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Wake};
use std::thread::{self, Thread};
use std::time::{Duration, Instant};
use xdive_hands::{Out, Work};

/// Normal work without asking, and nothing that answers the system's own permission and password boxes.
const MODE: SessionPermissionMode = SessionPermissionMode::Standard;
const A_DAY: u64 = 86_400;

/// Cua's driver in this very process: no program of theirs, no socket, no cursor of its own.
pub(crate) struct Driver {
    cua: Arc<CuaDriver>,
    /// Threads that wait for the driver, or for an app. A stop wakes them all, and each looks whether it was meant.
    waiting: Mutex<Vec<(u64, Thread)>>,
    count: AtomicU64,
}

/// The window that has the keyboard, where the system can say.
pub(crate) fn active() -> Option<u64> {
    #[cfg(target_os = "linux")]
    return if platform::wayland::is_wayland() { None } else { platform::x11::active_window() };
    #[cfg(target_os = "windows")]
    return platform::input::mouse::foreground_window().ok();
    #[cfg(target_os = "macos")]
    None
}

/// Every window that got the keyboard since, also one that is gone again by the next look. The system tells the driver of
/// each, on all three systems.
pub(crate) struct Switches(DesktopWatch<'static>);

impl Switches {
    pub fn new() -> Self {
        Self(desktop().subscribe())
    }

    /// Those that are new, in order. (0, 0) when there was one and the driver no longer knows which.
    pub fn next(&mut self) -> Vec<Window> {
        let before = self.0.snapshot();
        let mut context = Context::from_waker(std::task::Waker::noop());
        let Poll::Ready(new) = pin!(self.0.changed()).poll(&mut context) else { return Vec::new() };
        let Some(changes) = new.changes else {
            return if new.snapshot.focus_epoch == before.focus_epoch { Vec::new() } else { vec![(0, 0)] };
        };
        let got = |event| match event {
            Event::Focus(window) if window != Default::default() => Some((window.pid.into(), window.id)),
            _ => None,
        };
        changes.into_iter().filter_map(got).collect()
    }
}

pub(crate) fn mouse() -> Option<(f64, f64)> {
    pointer_shape_backend()?.pointer_position()
}

pub(crate) fn put_mouse((x, y): (f64, f64)) {
    if let Some(backend) = pointer_shape_backend() {
        backend.warp_pointer(x, y);
    }
}

struct Unpark(Thread);

impl Wake for Unpark {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
}

impl Driver {
    pub fn new() -> Result<Self, String> {
        let authorization = RuntimeAuthorizationOptions {
            allowed_modes: vec![MODE],
            compatibility_mode: MODE,
            compatibility_capability_manifest_path: None,
            unrestricted_acknowledged: false,
            max_session_ttl_seconds: A_DAY,
            max_idle_ttl_seconds: A_DAY,
        };
        let cua = CuaDriver::create_configured(ConfiguredDriverOptions { authorization }).map_err(|e| e.to_string())?;
        // It knows where the mouse is, and can put it back. The driver does this only in its own program.
        platform::install_pointer_shape_backend();
        Ok(Self { cua, waiting: Mutex::default(), count: AtomicU64::new(1) })
    }

    /// Everything the driver says it can do.
    pub fn tools(&self) -> Result<Vec<Value>, String> {
        let words = wait(self.cua.list_tools_json(), None, || Ok(())).map_err(|_| "stopped")?.map_err(|e| e.to_string())?;
        let mut words: Value = serde_json::from_str(&words).map_err(|e| e.to_string())?;
        Ok(words["tools"].as_array_mut().map(std::mem::take).unwrap_or_default())
    }

    pub fn session(&self) -> Result<Arc<CuaDriverSession>, Out> {
        let public_session = format!("person-{}", self.count.fetch_add(1, SeqCst));
        let options = TrustedSessionOptions { public_session, mode: MODE, ttl_seconds: A_DAY, idle_ttl_seconds: A_DAY, capability_manifest_path: None };
        self.cua.create_trusted_session(options).map_err(failed)
    }

    /// One call. A stop drops it, and the driver then sends nothing more of it, except to let go of what it held.
    pub fn call(&self, session: &CuaDriverSession, action: &str, args: Value, work: &Work) -> Result<ToolResult, Out> {
        let _here = self.here();
        wait(session.call_tool(action.into(), args.to_string()), None, || work.go_on())?.map_err(failed)
    }

    /// Puts something of the owner's back, also after a stop.
    pub fn tidy(&self, session: &CuaDriverSession, action: &str, args: Value, time: Duration) -> Option<ToolResult> {
        let until = Instant::now() + time;
        let in_time = || if Instant::now() < until { Ok(()) } else { Err(Out::Stopped) };
        wait(session.call_tool(action.into(), args.to_string()), Some(until), in_time).ok()?.ok()
    }

    /// Gives an app time to take in what was sent. Never longer than a stop.
    pub fn pause(&self, time: Duration, work: &Work) -> Result<(), Out> {
        let _here = self.here();
        let until = Instant::now() + time;
        while let Some(left) = until.checked_duration_since(Instant::now()).filter(|left| !left.is_zero()) {
            work.go_on()?;
            thread::park_timeout(left);
        }
        work.go_on()
    }

    pub fn wake(&self) {
        lock(&self.waiting).iter().for_each(|(_, thread)| thread.unpark());
    }

    /// As long as this is kept, `wake` wakes this thread.
    pub fn here(&self) -> Here<'_> {
        let ticket = self.count.fetch_add(1, SeqCst);
        lock(&self.waiting).push((ticket, thread::current()));
        Here { driver: self, ticket }
    }
}

pub(crate) struct Here<'a> {
    driver: &'a Driver,
    ticket: u64,
}

impl Drop for Here<'_> {
    fn drop(&mut self) {
        lock(&self.driver.waiting).retain(|(ticket, _)| *ticket != self.ticket);
    }
}

/// Waits on this thread. `go_on` is asked every time somebody wakes it, and its no drops what it waited for.
fn wait<T>(what: impl Future<Output = T>, until: Option<Instant>, go_on: impl Fn() -> Result<(), Out>) -> Result<T, Out> {
    let mut what = pin!(what);
    let waker = Arc::new(Unpark(thread::current())).into();
    let mut context = Context::from_waker(&waker);
    loop {
        go_on()?;
        match what.as_mut().poll(&mut context) {
            Poll::Ready(is) => return Ok(is),
            Poll::Pending => match until {
                Some(until) => thread::park_timeout(until.saturating_duration_since(Instant::now())),
                None => thread::park(),
            },
        }
    }
}

fn failed(why: DriverError) -> Out {
    match why {
        DriverError::InvalidArguments { reason, .. } => Out::Refused(reason),
        other => Out::Failed(other.to_string()),
    }
}
