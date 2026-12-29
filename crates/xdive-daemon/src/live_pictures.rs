//! The screen, live. The app shows it in memory that both programs look at (`tools/share-live-data-between-programs`),
//! and this hands it to every AI. Nothing is made before somebody asks, everything is made once for all who ask, and a
//! picture is made only from what changed.
//!
//! Every place on the screen is said in the pixels of the whole picture an AI gets ([`WHOLE_EDGE`] along its longer
//! side), so a place found in a sharper part can be clicked as it is.

use crate::hub_ops::verify_owner_proof;
use crate::state::DaemonState;
use serde_json::{json, Map, Value};
use share_live_data::colour::Flat;
use share_live_data::picture::{About, Area, Cut};
use share_live_data::small::{areas_of, part, Shrink, Small};
use share_live_data::{pass, Got, Look, Reader, Waited, REST};
use std::collections::HashSet;
use std::io::{self, Read, Write};
use std::os::fd::{AsFd, AsRawFd};
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// The longer side of the whole picture. `CaptureOptions.maxEdge` in the app is the same number.
pub const WHOLE_EDGE: u32 = 1280;

/// All parts of one answer together have at most about as many pixels as the whole picture.
const PARTS_PIXELS: u32 = 1_000_000;
/// More parts than this are joined.
const PARTS: usize = 4;
/// When more of the screen than this changed, the whole picture says it better.
const MOSTLY: f64 = 0.4;
/// A part drawn exactly, without loss, up to this many bytes. Photos and films are larger that way, and go as JPEG.
const EXACT_BYTES: usize = 200_000;
const TRIES: u32 = 20;

/// What goes on changing for longer than this without a rest moves by itself: a cursor that blinks, a film, a clock. That is
/// no news. What it came to is, once it is at rest.
const BY_ITSELF: Duration = Duration::from_secs(2);
/// A change is over when nothing of it moved for this long.
const OVER: Duration = Duration::from_millis(300);

/// Pictures a second while an AI looks, and while one did a moment ago or a voice is on. When nobody has for longer, none:
/// the app captures nothing then. It never shows more than its screen does.
const LOOKING: u32 = 120;
const GLANCING: u32 = 4;
const LOOKS_FOR: Duration = Duration::from_secs(5);
const GLANCES_FOR: Duration = Duration::from_secs(30);
/// How long the app may take to begin again after that.
pub const WAKES_WITHIN: Duration = Duration::from_secs(5);
/// How long a look after a while waits for a picture from after it was asked for.
const AWAKE_WITHIN: Duration = Duration::from_millis(150);
/// How often it looks whether the app is still there.
const TICK: Duration = Duration::from_millis(500);
/// For how many AIs and places it is kept which look they were given last.
const REMEMBERED: usize = 64;

/// One picture file.
#[derive(Clone, Debug)]
pub struct Image {
    pub width: u32,
    pub height: u32,
    /// `image/jpeg` or `image/png`.
    pub kind: &'static str,
    pub bytes: Arc<[u8]>,
}

/// The whole screen.
#[derive(Clone, Debug)]
pub struct Whole {
    pub number: u64,
    /// How long ago the screen was last known to look like this.
    pub age_ms: u64,
    pub about: About,
    pub image: Image,
}

/// The whole screen as a live voice sees it, with the person's pointer in it.
#[derive(Clone, Debug)]
pub struct Seen {
    pub number: u64,
    /// Where the pointer is, in the picture's pixels, when it is on this screen.
    pub pointer: Option<[u32; 2]>,
    pub image: Image,
}

/// One area that changed, as sharp as the screen itself where that fits.
#[derive(Clone, Debug)]
pub struct Part {
    /// Where it is, in the whole picture's pixels: from the left, from the top, width, height.
    pub place: [u32; 4],
    pub image: Image,
}

/// What an AI knows of a screen: a look, and which pieces it was not told about then, because they moved by themselves.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Known {
    pub number: u64,
    left_out: Vec<u32>,
}

impl From<u64> for Known {
    /// It saw all of that look.
    fn from(number: u64) -> Known {
        Known { number, left_out: Vec::new() }
    }
}

/// What an AI waits for.
#[derive(Clone, Debug, Default)]
pub struct Wait {
    pub known: Known,
    /// Only here, in the whole picture's pixels.
    pub place: Option<[f64; 4]>,
    /// Once a change is over, not while it goes on.
    pub over: bool,
    pub most: Duration,
}

/// What came of asking what changed.
#[derive(Clone, Debug)]
pub enum Since {
    Told {
        knows: Known,
        age_ms: u64,
        /// None when nothing changed for as long as was asked.
        parts: Vec<Part>,
        /// Where something moves by itself, which is not in the parts.
        moves: Vec<[u32; 4]>,
    },
    /// So much did that this is the whole screen, or whoever asks has never seen it.
    Whole(Whole),
    /// Nobody shows this screen now.
    Gone,
}

/// One screen: the person's, or an AI's own desktop.
#[derive(Default)]
pub struct LivePicture {
    /// There while the app shows it. When nobody looks, it takes it away.
    now: Mutex<Option<Arc<Board>>>,
    came: Condvar,
    /// An app is there that shows it to whoever looks.
    can_show: AtomicBool,
    /// Counts who showed it. Only the last one that began still does.
    turn: AtomicU64,
    /// How large the whole picture was last.
    size: Mutex<Option<(u32, u32)>>,
    looks: Mutex<Looks>,
    /// What each AI was given last, of all of the screen or of one place.
    given: Mutex<Vec<(String, Known)>>,
    /// Wakes the thread that talks with the app.
    waker: Mutex<Option<UnixStream>>,
}

/// Who looks. The app shows as many pictures as that needs.
#[derive(Default)]
struct Looks {
    waiting: usize,
    last: Option<Instant>,
    /// Somebody content with a few pictures a second.
    glance: Option<Instant>,
}

impl Looks {
    fn pace(&self) -> u32 {
        let within = |last: Option<Instant>, most: Duration| last.is_some_and(|t| t.elapsed() < most);
        if self.waiting > 0 || within(self.last, LOOKS_FOR) {
            LOOKING
        } else if within(self.last, GLANCES_FOR) || within(self.glance, LOOKS_FOR) {
            GLANCING
        } else {
            0
        }
    }
}

struct Board {
    view: Reader,
    made: Mutex<Made>,
    /// Whose turn it was when it came.
    turn: u64,
}

/// What was made for the newest look somebody asked about.
#[derive(Default)]
struct Made {
    small: Option<Small>,
    whole: Option<(u64, About, Image)>,
    parts: Vec<(Area, Image)>,
    parts_of: u64,
}

impl Made {
    /// The small copy of the whole screen, brought up to the newest look.
    fn small(&mut self, view: &Reader) -> Option<(u64, About, &Flat)> {
        let small = match &mut self.small {
            Some(small) => small,
            none => {
                let cut = view.read(TRIES, cut_of).whole()?.1?;
                none.insert(Small::new(Shrink::to_edge(cut, WHOLE_EDGE)))
            }
        };
        let Got::Whole(number, (_, Some(about))) = small.refresh_and(view, TRIES, About::of) else { return None };
        Some((number, about, &small.picture))
    }
}

/// Somebody waits for what this thread does. On a busy Mac a thread that doesn't say so can wait for its turn longer than
/// several pictures last.
pub(crate) fn somebody_waits() {
    #[cfg(target_os = "macos")]
    // SAFETY: it only says how urgent this thread is.
    unsafe {
        libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE, 0);
    }
}

/// Somebody waits for what this thread does now, and it is done within a moment. macOS gives a thread that computes less and less, so on a busy
/// Mac 50 ms of it take a second and more. This is the promise music programs ask for: its time comes at once.
pub(crate) fn somebody_waits_a_moment() {
    #[cfg(target_os = "macos")]
    // SAFETY: it only says how urgent this thread is, and `policy` lives until the call is over.
    unsafe {
        let mut base = std::mem::zeroed::<libc::mach_timebase_info>();
        libc::mach_timebase_info(&mut base);
        let ms = |ms: u64| (ms * 1_000_000 * u64::from(base.denom) / u64::from(base.numer.max(1))) as u32;
        let mut policy = libc::thread_time_constraint_policy { period: ms(100), computation: ms(50), constraint: ms(100), preemptible: 1 };
        let (words, count) = (std::ptr::addr_of_mut!(policy).cast(), (std::mem::size_of_val(&policy) / std::mem::size_of::<libc::integer_t>()) as u32);
        if libc::thread_policy_set(libc::pthread_mach_thread_np(libc::pthread_self()), libc::THREAD_TIME_CONSTRAINT_POLICY as u32, words, count) != 0 { somebody_waits(); }
    }
}

/// Room for a picture on its way to an AI. macOS gives a connection 8 KB, and a picture would go in many steps that each
/// wait until the other side woke up.
pub(crate) fn give_room(stream: &UnixStream) {
    let room: libc::c_int = 1 << 20;
    // SAFETY: the socket is open, and `room` is what this setting takes.
    unsafe {
        libc::setsockopt(stream.as_raw_fd(), libc::SOL_SOCKET, libc::SO_SNDBUF, (&raw const room).cast(), size_of_val(&room) as libc::socklen_t);
    }
}

fn locked<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Nanoseconds on the computer's own clock, the one the app's times are on.
fn now() -> u64 {
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    #[cfg(target_vendor = "apple")]
    let clock = libc::CLOCK_UPTIME_RAW;
    #[cfg(not(target_vendor = "apple"))]
    let clock = libc::CLOCK_MONOTONIC;
    // SAFETY: it only fills in the time.
    unsafe { libc::clock_gettime(clock, &mut t) };
    t.tv_sec as u64 * 1_000_000_000 + t.tv_nsec as u64
}

impl LivePicture {
    /// From now on this is another screen, for whoever gets this turn to show. Nobody gets any of what was shown until now,
    /// and whoever showed it stops.
    pub fn anew(&self) -> u64 {
        let mut now = locked(&self.now);
        let turn = self.turn.fetch_add(1, Ordering::AcqRel) + 1;
        (*now, *locked(&self.size), *locked(&self.given)) = (None, None, Vec::new());
        self.can_show.store(false, Ordering::Release);
        self.wake();
        turn
    }

    /// Changes what is shown here, unless it is somebody else's turn by now.
    fn during<T>(&self, turn: u64, change: impl FnOnce(&mut Option<Arc<Board>>) -> T) -> Option<T> {
        let mut now = locked(&self.now);
        self.is_turn(turn).then(|| change(&mut now))
    }

    fn is_turn(&self, turn: u64) -> bool {
        self.turn.load(Ordering::Acquire) == turn
    }

    fn wake(&self) {
        if let Some(waker) = &*locked(&self.waker) {
            let _ = (&*waker).write(&[1]);
        }
    }

    /// The board there is a picture on, waiting at most `most` for one.
    fn board(&self, most: Duration) -> Option<Arc<Board>> {
        let end = Instant::now() + most;
        let mut now = locked(&self.now);
        loop {
            if let Some(board) = now.as_ref().filter(|b| b.view.newest() > 0 && !b.view.ended()) {
                return Some(Arc::clone(board));
            }
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return None;
            }
            // A new board rings here. Its first picture may come a little later, so it looks again soon.
            let nap = if now.is_some() { left.min(Duration::from_millis(5)) } else { left };
            now = self.came.wait_timeout(now, nap).unwrap_or_else(|e| e.into_inner()).0;
        }
    }

    /// Whether there is a picture now.
    pub fn is_here(&self) -> bool {
        self.comes_within(Duration::ZERO)
    }

    /// Whether there is one, waiting at most `most` for the app to begin again.
    pub fn comes_within(&self, most: Duration) -> bool {
        self.board(most).is_some()
    }

    /// Whether the app shows this screen to whoever looks. There may be no picture yet: it takes one only then.
    pub fn can_show(&self) -> bool {
        self.can_show.load(Ordering::Acquire)
    }

    /// The number of the newest look, for telling later whether anything changed since. One read of memory.
    pub fn number(&self) -> Option<u64> {
        self.board(Duration::ZERO).map(|b| b.view.newest())
    }

    /// The size of the whole picture, without making it. When there is none now, how large it was last.
    pub fn size(&self) -> Option<(u32, u32)> {
        *locked(&self.size)
    }

    /// What `whom` was given last. Look 0: it knows nothing of this screen yet.
    pub fn given(&self, whom: &str) -> Known {
        locked(&self.given).iter().find(|(name, _)| name == whom).map(|(_, known)| known.clone()).unwrap_or_default()
    }

    /// From now on `whom` knows this much of the screen, unless that is gone already.
    pub fn gave(&self, whom: &str, known: Known) {
        let now = locked(&self.now);
        if now.is_none() {
            return;
        }
        let mut given = locked(&self.given);
        given.retain(|(name, _)| name != whom);
        if given.len() >= REMEMBERED {
            given.remove(0);
        }
        given.push((whom.to_string(), known));
    }

    /// An AI looks, or is about to: the app shows it every picture from now on. True when nobody did for a while.
    pub fn look(&self) -> bool {
        self.looks(|looks| looks.last = Some(Instant::now()))
    }

    #[cfg(test)]
    pub(crate) fn is_wanted(&self) -> bool {
        locked(&self.looks).pace() > 0
    }

    /// Somebody begins to look. The app hears it at once when it has to show more than until now.
    fn looks(&self, begins: impl FnOnce(&mut Looks)) -> bool {
        let more = {
            let mut looks = locked(&self.looks);
            let before = looks.pace();
            begins(&mut looks);
            looks.pace() > before
        };
        if more {
            self.wake();
        }
        more
    }

    /// The whole screen as it is now, waiting at most `most` for the app to show it.
    pub fn whole(&self, most: Duration) -> Option<Whole> {
        let (asked, rested) = (now(), self.look());
        let board = self.board(most)?;
        if rested {
            board.know_what_was_after(asked);
        }
        board.whole().filter(|_| self.is_turn(board.turn))
    }

    /// A single question needs a smaller picture than a live call. Shrink the original before encoding it.
    pub(crate) fn for_a_question(&self, edge: u32, age: Duration) -> Option<(Instant, Arc<[u8]>)> {
        let board = self.board(Duration::ZERO)?;
        // Even when nothing changes, the app tells us when it last checked.
        let checked = board.view.true_at();
        let until = Instant::now() + age.checked_sub(Duration::from_nanos(now().checked_sub(checked)?))?;
        let cut = board.view.read(TRIES, cut_of).whole()?.1?;
        let mut small = Small::new(Shrink::to_edge(cut, edge));
        small.refresh(&board.view, TRIES).whole()?;
        let image = jpeg(&small.picture, 70, true);
        Arc::ptr_eq(&board, &self.board(Duration::ZERO)?).then_some((until, image.bytes))
    }

    /// What a live voice sees now, when that is something else than the `last` it was given. It asks a few times a second.
    pub fn for_a_voice(&self, last: Option<(u64, Option<[u32; 2]>)>) -> Option<Seen> {
        self.looks(|looks| looks.glance = Some(Instant::now()));
        let board = self.board(Duration::ZERO)?;
        let pointer = board.pointer();
        if last == Some((board.view.newest(), pointer)) {
            return None;
        }
        let (number, mut picture) = locked(&board.made).small(&board.view).map(|(number, _, picture)| (number, picture.clone()))?;
        if let Some(at) = pointer {
            draw_the_pointer(&mut picture, at);
        }
        self.is_turn(board.turn).then(|| Seen { number, pointer, image: jpeg(&picture, 70, true) })
    }

    /// Where the person's pointer is, in the whole picture's pixels. `None`: not on this screen. No picture shows it: there it
    /// would be a change each time somebody moves it.
    pub fn pointer(&self) -> Option<[u32; 2]> {
        self.board(Duration::ZERO)?.pointer()
    }

    /// What is different from what somebody knows. When nothing is, it waits for that, at most as long as was asked.
    pub fn changed_since(&self, mut ask: Wait) -> Since {
        let (asked, end) = (now(), Instant::now() + ask.most);
        let (rested, mut turn) = (self.looks(|looks| looks.waiting += 1), self.turn.load(Ordering::Acquire));
        let found = loop {
            let left = end.saturating_duration_since(Instant::now());
            let Some(board) = self.board(left) else { break Since::Gone };
            if board.turn != std::mem::replace(&mut turn, board.turn) {
                ask.known = Known::default(); // that was another screen
            }
            // "Nothing changed" is only said of a picture from after somebody asked.
            if rested {
                board.know_what_was_after(asked);
            }
            // A number from before the app started again says nothing about the pictures now.
            if ask.known.number > board.view.newest() {
                ask.known = Known::default();
            }
            if let Some(found) = board.changed_since(&ask, end).filter(|_| self.is_turn(turn)) {
                break found;
            }
            // The app took the picture away, perhaps for the next one.
            if left.is_zero() {
                break Since::Gone;
            }
        };
        self.looks(|looks| {
            looks.waiting -= 1;
            looks.last = Some(Instant::now());
        });
        found
    }

    /// How much of the screen changed after look `seen`, from 0 to 1.
    pub fn share_changed_since(&self, seen: u64) -> Option<f64> {
        let board = self.board(Duration::ZERO)?;
        let share = |look: &Look<'_>| cut_of(look).map(|cut| look.changed_since(seen).count() as f64 / f64::from(cut.pieces()));
        board.view.read(TRIES, share).whole()?.1
    }

    /// One place on the screen, as sharp as the screen itself, with the number of the look and its age in milliseconds.
    /// `place` is in the whole picture's pixels.
    pub fn part(&self, place: [f64; 4], most: Duration) -> Option<(u64, u64, Part)> {
        let (asked, rested) = (now(), self.look());
        let board = self.board(most)?;
        if rested {
            board.know_what_was_after(asked);
        }
        let read = |look: &Look<'_>| {
            let cut = cut_of(look)?;
            let by = Shares::of(cut);
            let area = by.area(place, cut);
            (!area.is_empty()).then(|| {
                let (at, picture) = part(look, cut, area, PARTS_PIXELS);
                (by.place(at), picture)
            })
        };
        let (number, made) = board.view.read(TRIES, read).whole()?;
        let (place, picture) = made?;
        self.is_turn(board.turn).then(|| (number, board.age_ms(), Part { place, image: exact(&picture) }))
    }

    /// Talks with the app that shows this screen, until either of them goes or its `turn` is over: takes each board it hands
    /// over, and tells it how many pictures a second are wanted. `came` is called for each board before anybody sees it, and
    /// `tick` every now and then.
    pub fn keep(&self, app: UnixStream, turn: u64, over: &AtomicBool, came: impl Fn(), tick: impl Fn()) -> io::Result<()> {
        let (waker, woken) = UnixStream::pair()?;
        waker.set_nonblocking(true)?;
        woken.set_nonblocking(true)?;
        app.set_read_timeout(None)?;
        self.during(turn, |_| {
            *locked(&self.waker) = Some(waker);
            self.can_show.store(true, Ordering::Release);
        });
        let mut told: Option<u32> = None;
        let mut line = [0u8; 512];
        let mut talk = || -> io::Result<()> {
            while !over.load(Ordering::Acquire) && self.is_turn(turn) {
                let pace = locked(&self.looks).pace();
                if told != Some(pace) {
                    writeln!(&app, "{}", json!({ "value": { "pictures_a_second": pace } }))?;
                    told = Some(pace);
                }
                let mut on = [app.as_raw_fd(), woken.as_raw_fd()].map(|fd| libc::pollfd { fd, events: libc::POLLIN, revents: 0 });
                // SAFETY: both are open for as long as this function runs.
                unsafe { libc::poll(on.as_mut_ptr(), 2, TICK.as_millis() as i32) };
                while matches!((&woken).read(&mut line), Ok(n) if n > 0) {}
                if on[0].revents != 0 {
                    let (n, view) = pass::receive(app.as_fd(), &mut line)?;
                    if n == 0 {
                        return Ok(());
                    }
                    if let Some(view) = view.filter(|_| self.is_turn(turn)) {
                        let view = Reader::open(view.as_fd())?;
                        // One board has one size, and it comes with the first picture on it.
                        let cut = view.read(TRIES, cut_of).whole().and_then(|(_, cut)| cut);
                        // Whoever sees it may remember it at once, so what was known before goes first.
                        came();
                        self.during(turn, |now| {
                            if let Some(whole) = cut.map(|cut| Shrink::to_edge(cut, WHOLE_EDGE)) {
                                *locked(&self.size) = Some((whole.width, whole.height));
                            }
                            *now = Some(Arc::new(Board { view, made: Mutex::default(), turn }));
                        });
                        self.came.notify_all();
                    }
                }
                // The app took the picture away. Whoever still reads it does so for a moment, then its memory is free.
                self.during(turn, |now| drop(now.take_if(|board| board.view.ended())));
                tick();
            }
            Ok(())
        };
        let went = talk();
        self.during(turn, |now| {
            *now = None;
            self.can_show.store(false, Ordering::Release);
        });
        went
    }
}

/// `live_picture`: the app shows the screen of one of its sessions for as long as this connection stays open. It proves
/// that it is the app this service belongs to, and hears the same back before it hands anything over.
pub fn take(mut app: UnixStream, state: &Arc<DaemonState>, over: &AtomicBool, client: Option<&str>, asked: &Map<String, Value>) {
    let said = |key: &str| asked.get(key).and_then(Value::as_str);
    let hub = said("session").and_then(|session| state.computer_rpc().shown_by(session));
    let nonce = said("owner_nonce").filter(|nonce| nonce.ends_with(FOR_THIS));
    let proof = verify_owner_proof(state.owner_token(), nonce, said("owner_proof"), &HashSet::new());
    let refused = match &hub {
        _ if crate::surfaces_party::is_an_ai(client) => Some("Only the xDive app shows the screen."),
        _ if state.owner_token().is_some() && proof.is_none() => Some("That is not the app this service belongs to."),
        None => Some("There is no such session."),
        Some(_) => None,
    };
    if let Some(why) = refused {
        let _ = writeln!(app, "{}", json!({ "error": why }));
        return;
    }
    let (Some(hub), Some(session)) = (hub, said("session")) else { return };
    let mut turn = None;
    hub.take_from(session, |hub| turn = Some(hub.live.anew()));
    let Some(turn) = turn else { return }; // the session ended this very moment
    if writeln!(app, "{}", json!({ "value": { "owner_proof": proof } })).is_err() {
        return;
    }
    if let Err(e) = hub.live.keep(app, turn, over, || hub.picture_came(), || state.computer_rpc().rest_desks()) {
        eprintln!("xdive-daemon: the live picture ended: {e}");
    }
}

/// Where the person's pointer is on the desktop, in points from the top left.
#[cfg(target_os = "macos")]
fn pointer() -> Option<[f64; 2]> {
    use std::ffi::c_void;
    #[repr(C)]
    struct Point {
        x: f64,
        y: f64,
    }
    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGEventCreate(source: *const c_void) -> *const c_void;
        fn CGEventGetLocation(event: *const c_void) -> Point;
    }
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(what: *const c_void);
    }
    // SAFETY: the event is ours until it is let go, and only where it is gets read. It takes no permission.
    unsafe {
        let event = CGEventCreate(std::ptr::null());
        if event.is_null() {
            return None;
        }
        let at = CGEventGetLocation(event);
        CFRelease(event);
        Some([at.x, at.y])
    }
}

#[cfg(not(target_os = "macos"))]
fn pointer() -> Option<[f64; 2]> {
    None
}

/// A point of the desktop in the whole picture's pixels, when it is on this screen.
fn on_the_picture(about: &About, [x, y]: [f64; 2]) -> Option<[u32; 2]> {
    let whole = Shares::of(Cut::new(about.width, about.height));
    let (x, y) = ((x - about.left) * about.scale / whole.x, (y - about.top) * about.scale / whole.y);
    ((0.0..f64::from(whole.width)).contains(&x) && (0.0..f64::from(whole.height)).contains(&y)).then_some([x as u32, y as u32])
}

/// The corners of an arrow whose tip is at the first one.
const ARROW: [[f32; 2]; 7] = [[0.0, 0.0], [0.0, 17.0], [3.9, 13.3], [6.4, 19.3], [9.2, 18.1], [6.7, 12.2], [12.0, 12.2]];

/// Draws a black arrow with a white edge, a little larger than a real pointer, so that a model sees it.
fn draw_the_pointer(picture: &mut Flat, [x, y]: [u32; 2]) {
    let corners = || ARROW.iter().zip(ARROW.iter().cycle().skip(1));
    for down in -2i32..=21 {
        for across in -2i32..=14 {
            let (px, py) = (x as i32 + across, y as i32 + down);
            if px < 0 || py < 0 || px >= picture.width as i32 || py >= picture.height as i32 {
                continue;
            }
            let (px, py, across, down) = (px as usize, py as usize, across as f32, down as f32);
            let is_in = corners().filter(|([ax, ay], [bx, by])| (*ay > down) != (*by > down) && across < (bx - ax) * (down - ay) / (by - ay) + ax).count() % 2 == 1;
            let to_the_edge = corners().map(|([ax, ay], [bx, by])| {
                let (wide, high) = (bx - ax, by - ay);
                let along = (((across - ax) * wide + (down - ay) * high) / (wide * wide + high * high)).clamp(0.0, 1.0);
                (across - ax - along * wide).hypot(down - ay - along * high)
            }).fold(f32::MAX, f32::min);
            let light = if to_the_edge <= 1.3 { 235 } else if is_in { 16 } else { continue };
            picture.light[py * picture.width as usize + px] = light;
            let pair = py / 2 * (picture.width.div_ceil(2) as usize * 2) + px / 2 * 2;
            picture.colour[pair..pair + 2].fill(128);
        }
    }
}

/// A number used once ends with this when it is for a live picture, so one from another connection proves nothing here.
const FOR_THIS: &str = "livepicture";

/// How many of the screen's own pixels one pixel of the whole picture stands for.
struct Shares {
    x: f64,
    y: f64,
    width: u32,
    height: u32,
}

impl Shares {
    fn of(cut: Cut) -> Shares {
        let whole = Shrink::to_edge(cut, WHOLE_EDGE);
        Shares { x: f64::from(cut.width) / f64::from(whole.width), y: f64::from(cut.height) / f64::from(whole.height), width: whole.width, height: whole.height }
    }

    /// An area of the screen in the whole picture's pixels, rounded outward.
    fn place(&self, a: Area) -> [u32; 4] {
        let (x, y) = ((f64::from(a.x) / self.x).floor() as u32, (f64::from(a.y) / self.y).floor() as u32);
        let right = ((f64::from(a.x + a.w) / self.x).ceil() as u32).min(self.width);
        let bottom = ((f64::from(a.y + a.h) / self.y).ceil() as u32).min(self.height);
        [x, y, right.saturating_sub(x).max(1), bottom.saturating_sub(y).max(1)]
    }

    /// A place in the whole picture as an area of the screen, rounded outward. Empty when it is off the screen.
    fn area(&self, [x, y, w, h]: [f64; 4], cut: Cut) -> Area {
        let (left, top) = ((x * self.x).floor(), (y * self.y).floor());
        Area::new(left as i32, top as i32, ((x + w) * self.x - left).ceil().max(1.0) as i32, ((y + h) * self.y - top).ceil().max(1.0) as i32).within(cut.whole())
    }
}

fn cut_of(look: &Look<'_>) -> Option<Cut> {
    let about = About::of(look)?;
    let cut = Cut::new(about.width, about.height);
    (cut.pieces() > 0 && cut.pieces() <= look.cells()).then_some(cut)
}

impl Board {
    fn age_ms(&self) -> u64 {
        now().saturating_sub(self.view.true_at()) / 1_000_000
    }

    /// Waits a moment until the app says how the screen was after `asked`.
    fn know_what_was_after(&self, asked: u64) {
        let end = Instant::now() + AWAKE_WITHIN;
        while self.view.true_at() < asked && Instant::now() < end {
            self.view.wait(self.view.newest(), Duration::from_millis(3));
        }
    }

    /// The newest look as a picture. Whoever asks while it is being made waits for that one, so it is made once.
    fn whole(&self) -> Option<Whole> {
        let mut made = locked(&self.made);
        if made.whole.as_ref().is_none_or(|(number, ..)| *number != self.view.newest()) {
            let (number, about, picture) = made.small(&self.view)?;
            let image = jpeg(picture, 70, true);
            made.whole = Some((number, about, image));
        }
        let (number, about, image) = made.whole.clone()?;
        Some(Whole { number, age_ms: self.age_ms(), about, image })
    }

    fn pointer(&self) -> Option<[u32; 2]> {
        on_the_picture(&self.view.read(TRIES, About::of).whole()?.1?, pointer()?)
    }

    /// `None` when the picture was taken away meanwhile.
    fn changed_since(&self, ask: &Wait, end: Instant) -> Option<Since> {
        let (mut seen, mut rests) = (ask.known.number, Instant::now()); // what it was not told about may be at rest by now
        loop {
            if self.view.wait(seen, rests.saturating_duration_since(Instant::now())) == Waited::Ended {
                return None;
            }
            let is_late = Instant::now() >= end;
            let (number, told) = self.view.read(TRIES, |look| Some((cut_of(look)?, Told::of(look, cut_of(look)?, ask, now())))).whole()?;
            let (cut, mut told) = told?;
            if is_late {
                told.news.append(&mut told.goes_on);
            }
            if is_late || (told.goes_on.is_empty() && !told.news.is_empty()) {
                return self.told(number, cut, told, ask);
            }
            (seen, rests) = (number, told.rests_in.map_or(end, |rests| end.min(Instant::now() + rests)));
        }
    }

    fn told(&self, number: u64, cut: Cut, told: Told, ask: &Wait) -> Option<Since> {
        let mut areas = areas_of(cut, told.news.iter().copied(), PARTS);
        if let Some(within) = ask.place.map(|place| Shares::of(cut).area(place, cut)) {
            // Nothing beside that place is shown.
            areas = areas.iter().map(|a| a.within(within)).filter(|a| !a.is_empty()).collect();
        }
        let pixels = |a: &Area| f64::from(a.w) * f64::from(a.h);
        let changed: f64 = areas.iter().map(pixels).sum();
        if ask.place.is_none() && changed > MOSTLY * pixels(&cut.whole()) {
            return self.whole().map(Since::Whole);
        }
        let by = Shares::of(cut);
        let mut made = locked(&self.made);
        if made.parts_of != number {
            made.parts.clear();
            made.parts_of = number;
        }
        let mut parts = Vec::with_capacity(areas.len());
        for a in areas {
            let image = if let Some((_, image)) = made.parts.iter().find(|(has, _)| *has == a) {
                image.clone()
            } else {
                // Each part gets its share of the pixels one answer may have.
                let most = (f64::from(PARTS_PIXELS) * (pixels(&a) / changed.max(1.0))) as u32;
                let (_, (_, picture)) = self.view.read(TRIES, |look| part(look, cut, a, most)).whole()?;
                let image = exact(&picture);
                made.parts.push((a, image.clone()));
                image
            };
            parts.push(Part { place: by.place(a), image });
        }
        let moves = areas_of(cut, told.moves.iter().copied(), 2).into_iter().map(|a| by.place(a)).collect();
        Some(Since::Told { knows: Known { number, left_out: told.moves }, age_ms: self.age_ms(), parts, moves })
    }
}

/// The pieces that are different from what somebody knows.
#[derive(Default)]
struct Told {
    news: Vec<u32>,
    /// Part of a change that is not over yet.
    goes_on: Vec<u32>,
    /// What moves by itself.
    moves: Vec<u32>,
    /// When the first of the last two may be at rest.
    rests_in: Option<Duration>,
}

impl Told {
    fn of(look: &Look<'_>, cut: Cut, ask: &Wait, now: u64) -> Told {
        let within = ask.place.map(|place| Shares::of(cut).area(place, cut));
        let is_there = |piece: &u32| *piece < cut.pieces() && within.is_none_or(|within| !cut.area_of(*piece).within(within).is_empty());
        let left_out = ask.known.left_out.iter().copied().filter(|piece| *piece < cut.pieces() && look.changed_at(*piece) <= ask.known.number);
        let mut told = Told::default();
        for piece in look.changed_since(ask.known.number).chain(left_out).filter(is_there) {
            let moves = look.moves(piece);
            let (to, needs) = if moves.lasted() > BY_ITSELF { (&mut told.moves, REST) } else { (&mut told.goes_on, if ask.over { OVER } else { Duration::ZERO }) };
            // Whoever knows nothing yet gets everything as it is now.
            let left = if ask.known.number == 0 { Duration::ZERO } else { needs.saturating_sub(moves.left_alone(now)) };
            if left.is_zero() {
                told.news.push(piece);
            } else {
                to.push(piece);
                told.rests_in = Some(told.rests_in.map_or(left, |other| other.min(left)));
            }
        }
        told
    }
}

/// Exactly these pixels where that stays small, else as a JPEG nobody can tell from them.
fn exact(picture: &Flat) -> Image {
    let mut bytes = Vec::new();
    let mut e = png::Encoder::new(&mut bytes, picture.width, picture.height);
    e.set_color(png::ColorType::Rgb);
    e.set_compression(png::Compression::Fast);
    let written = e.write_header().and_then(|mut w| w.write_image_data(&picture.rgb())).is_ok();
    if written && bytes.len() <= EXACT_BYTES {
        return Image { width: picture.width, height: picture.height, kind: "image/png", bytes: bytes.into() };
    }
    jpeg(picture, 88, false)
}

fn jpeg(picture: &Flat, quality: u8, soft_colour: bool) -> Image {
    struct Rows<'a>(&'a Flat);
    impl jpeg_encoder::ImageBuffer for Rows<'_> {
        fn get_jpeg_color_type(&self) -> jpeg_encoder::JpegColorType {
            jpeg_encoder::JpegColorType::Ycbcr
        }
        fn width(&self) -> u16 {
            self.0.width as u16
        }
        fn height(&self) -> u16 {
            self.0.height as u16
        }
        fn fill_buffers(&self, y: u16, [light, blue, red, _]: &mut [Vec<u8>; 4]) {
            self.0.jpeg_row(u32::from(y), light, blue, red);
        }
    }
    let mut bytes = Vec::with_capacity(picture.light.len() / 6);
    let mut e = jpeg_encoder::Encoder::new(&mut bytes, quality);
    e.set_sampling_factor(if soft_colour { jpeg_encoder::SamplingFactor::F_2_2 } else { jpeg_encoder::SamplingFactor::F_1_1 });
    // It can fail only for a size no screen has, or when writing to memory fails.
    let _ = e.encode_image(Rows(picture));
    Image { width: picture.width, height: picture.height, kind: "image/jpeg", bytes: bytes.into() }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use share_live_data::picture::{Cutter, Picture, Pixels, PIECE};
    use share_live_data::{Shape, Writer};
    use std::io::{BufRead, BufReader};
    use std::thread;

    /// Stands in for the app: a gray screen that parts of can be painted another gray.
    pub(crate) struct App {
        board: Writer,
        cutter: Cutter,
        light: Vec<u8>,
        colour: Vec<u8>,
        size: (u32, u32),
    }

    impl App {
        pub(crate) fn new(width: u32, height: u32, after: u64) -> App {
            let cutter = Cutter::new(width, height);
            let cells = cutter.cut().pieces();
            let shape = Shape { cells, cell_bytes: PIECE as u32, spare: cells, looks: 32, note_bytes: About::BYTES as u32 };
            App { board: Writer::after(shape, after).unwrap(), cutter, light: vec![200; (width * height) as usize], colour: vec![128; (width * height / 2) as usize], size: (width, height) }
        }
        pub(crate) fn paint(&mut self, x: u32, y: u32, w: u32, h: u32, gray: u8) -> u64 {
            self.paint_at(now(), [x, y, w, h], gray)
        }
        fn paint_at(&mut self, shown_at: u64, [x, y, w, h]: [u32; 4], gray: u8) -> u64 {
            for r in y..y + h {
                self.light[(r * self.size.0 + x) as usize..][..w as usize].fill(gray);
            }
            let about = About { shown_at, scale: 2.0, width: self.size.0, height: self.size.1, ..About::default() };
            let row = self.size.0 as usize;
            let pixels = Pixels::new((&self.light, row), (&self.colour, row), self.size.0, self.size.1).unwrap();
            let changed = [Area::new(x as i32, y as i32, w as i32, h as i32)];
            self.cutter.show(&mut self.board, &Picture { pixels, changed: &changed, cover: &[], note: &about.bytes(), true_at: about.shown_at, note_is_news: false }).number
        }
        pub(crate) fn hand_over(&self, app: &UnixStream) {
            self.offer(app).unwrap();
        }
        /// The same, where the service may have closed the connection by now.
        pub(crate) fn offer(&self, app: &UnixStream) -> io::Result<()> {
            pass::send(app.as_fd(), b"{}\n", self.board.read_only()).map(drop)
        }
    }

    /// The app's end of a connection to a live picture.
    fn connected() -> (Arc<LivePicture>, UnixStream, Arc<AtomicBool>) {
        let (live, over) = (Arc::new(LivePicture::default()), Arc::new(AtomicBool::new(false)));
        let (app, service) = UnixStream::pair().unwrap();
        let (its, o) = (Arc::clone(&live), Arc::clone(&over));
        thread::spawn(move || its.keep(service, its.anew(), &o, || (), || ()));
        (live, app, over)
    }

    /// What changed after a look, waiting at most `most` for it.
    fn since(live: &LivePicture, seen: u64, place: Option<[f64; 4]>, most: Duration) -> Since {
        live.changed_since(Wait { known: seen.into(), place, over: false, most })
    }

    fn until(what: &str, mut is: impl FnMut() -> bool) {
        let end = Instant::now() + Duration::from_secs(20);
        while !is() {
            assert!(Instant::now() < end, "waited too long for: {what}");
            thread::sleep(Duration::from_millis(2));
        }
    }

    fn gray(image: &Image, x: usize, y: usize) -> u8 {
        assert_eq!(image.kind, "image/png");
        let mut r = png::Decoder::new(io::Cursor::new(&image.bytes[..])).read_info().unwrap();
        let mut all = vec![0; r.output_buffer_size().unwrap()];
        r.next_frame(&mut all).unwrap();
        all[(y * image.width as usize + x) * 3]
    }

    #[test]
    fn an_ai_gets_the_whole_screen_and_then_only_what_changed() {
        let (live, app, _over) = connected();
        let none = Duration::ZERO;
        assert!(live.whole(none).is_none() && matches!(since(&live, 0, None, none), Since::Gone));
        let mut screen = App::new(3456, 2234, 0);
        screen.paint(0, 0, 3456, 2234, 235);
        screen.hand_over(&app);
        let whole = live.whole(Duration::from_secs(20)).unwrap();
        assert_eq!((whole.number, whole.image.width, whole.image.height, whole.image.kind), (1, 1280, 827, "image/jpeg"));
        assert_eq!((live.size(), live.number(), live.is_here()), (Some((1280, 827)), Some(1), true));
        assert!(matches!(since(&live, 0, None, none), Since::Whole(w) if w.number == 1 && Arc::ptr_eq(&w.image.bytes, &whole.image.bytes)), "made once, given to everybody");
        assert!(matches!(since(&live, 1, None, Duration::from_millis(20)), Since::Told { knows, parts, .. } if knows == 1.into() && parts.is_empty()));

        // Somebody waits, and the screen changes.
        let waits = thread::spawn({
            let live = Arc::clone(&live);
            move || since(&live, 1, None, Duration::from_secs(20))
        });
        until("somebody waiting", || locked(&live.looks).waiting == 1);
        screen.paint(270, 540, 54, 27, 16);
        let Since::Told { knows, parts, .. } = waits.join().unwrap() else { panic!("one small change is one part") };
        assert_eq!((knows, parts.len()), (2.into(), 1));
        // The pieces that hold it, at the screen's own sharpness, and where they are in the whole picture.
        assert_eq!((parts[0].image.width, parts[0].image.height), (128, 64));
        assert_eq!(parts[0].place, [94, 189, 49, 25]);
        assert_eq!((gray(&parts[0].image, 270 - 256 + 5, 540 - 512 + 5), gray(&parts[0].image, 1, 1)), (0, 255));

        screen.paint(3300, 2200, 20, 20, 16);
        let Since::Told { knows, parts, .. } = since(&live, 1, None, none) else { panic!() };
        assert_eq!((knows, parts.len()), (3.into(), 2), "both changes since the first look, each once");
        let Since::Told { parts, .. } = since(&live, 2, None, none) else { panic!() };
        assert_eq!(parts.len(), 1);
        assert!((live.share_changed_since(2).unwrap() - 1.0 / 1890.0).abs() < 1e-9);
        assert_eq!(live.share_changed_since(3), Some(0.0));

        // Most of the screen changes: that is the whole picture again.
        screen.paint(0, 0, 3456, 1800, 60);
        assert!(matches!(since(&live, 3, None, none), Since::Whole(w) if w.number == 4));
        // A number from before the app started again.
        assert!(matches!(since(&live, 99_999, None, none), Since::Whole(_)));

        // One place, by where it is in the whole picture.
        screen.paint(1000, 1000, 100, 100, 235);
        let (number, _, one) = live.part([1010.0 / 2.7, 1010.0 / 2.7, 10.0, 10.0], none).unwrap();
        assert_eq!((number, gray(&one.image, 3, 3)), (5, 255));
        assert!((26..=30).contains(&one.image.width));
        assert!(live.part([5000.0, 0.0, 10.0, 10.0], none).is_none());

        // The app goes away: so does the picture, at once.
        drop(app);
        until("the picture to go", || !live.is_here());
        assert!(live.whole(none).is_none());
    }

    #[test]
    fn what_was_known_goes_before_anybody_sees_a_new_picture() {
        let (live, (told, heard)) = (Arc::new(LivePicture::default()), std::sync::mpsc::channel());
        let (app, service) = UnixStream::pair().unwrap();
        let its = Arc::clone(&live);
        thread::spawn(move || its.keep(service, its.anew(), &AtomicBool::new(false), || told.send(its.is_here()).unwrap(), || ()));
        let mut screen = App::new(640, 480, 0);
        screen.paint(0, 0, 640, 480, 235);
        screen.hand_over(&app);
        assert!(!heard.recv().unwrap(), "whoever sees it may remember it at once");
        assert!(live.comes_within(Duration::from_secs(20)));
    }

    #[test]
    fn whoever_watches_a_place_hears_only_of_that_place() {
        let (live, app, _over) = connected();
        let mut screen = App::new(1280, 800, 0);
        screen.paint(0, 0, 1280, 800, 235);
        screen.hand_over(&app);
        live.whole(Duration::from_secs(20)).unwrap();
        let waits = thread::spawn({
            let live = Arc::clone(&live);
            move || since(&live, 1, Some([600.0, 400.0, 50.0, 40.0]), Duration::from_secs(20))
        });
        until("somebody waiting", || locked(&live.looks).waiting == 1);
        for n in 0..20 {
            screen.paint(10 * n, 10, 8, 8, 16);
            thread::sleep(Duration::from_millis(1));
        }
        assert!(!waits.is_finished(), "changes elsewhere don't end it");
        screen.paint(610, 410, 8, 8, 16);
        let Since::Told { parts, .. } = waits.join().unwrap() else { panic!() };
        assert_eq!((parts.len(), parts[0].place), (1, [600, 400, 40, 40]), "what changed, and nothing outside the place");
        assert!(matches!(since(&live, 21, Some([0.0, 700.0, 50.0, 50.0]), Duration::from_millis(20)), Since::Told { parts, .. } if parts.is_empty()));
    }

    #[test]
    fn what_moves_by_itself_wakes_nobody_until_it_stops() {
        let (live, app, _over) = connected();
        let mut screen = App::new(1280, 800, 0);
        screen.paint_at(0, [0, 0, 1280, 800], 235);
        screen.hand_over(&app);
        until("the screen", || live.is_here());
        let ago = |ms: u64| now() - ms * 1_000_000;
        // A cursor has been blinking for five seconds, and blinks on.
        let mut last = 0;
        for n in 0..10u8 {
            last = screen.paint_at(ago(5_000 - 530 * u64::from(n)), [100, 100, 2, 20], if n % 2 == 0 { 16 } else { 235 });
        }
        let ask = |known: &Known, over: bool, ms: u64| live.changed_since(Wait { known: known.clone(), place: None, over, most: Duration::from_millis(ms) });
        let Since::Told { knows, parts, moves, .. } = ask(&1.into(), false, 50) else { panic!() };
        assert_eq!((parts.len(), moves, knows.number), (0, vec![[64, 64, 64, 64]], last), "it is said where, and nothing is shown");
        // Something else changes: that is told at once, without the cursor.
        screen.paint_at(now(), [650, 650, 9, 9], 16);
        let Since::Told { knows, parts, moves, .. } = ask(&knows, false, 5_000) else { panic!() };
        assert_eq!((parts.len(), parts[0].place, moves.len()), (1, [640, 640, 64, 64], 1));
        // The cursor went away for good. Nothing changes any more, and that is what is told.
        let began = Instant::now();
        let Since::Told { knows, parts, moves, .. } = ask(&knows, false, 5_000) else { panic!() };
        assert_eq!((parts.len(), parts[0].place, moves.len()), (1, [64, 64, 64, 64], 0));
        assert!(began.elapsed() < REST, "as soon as it had been at rest for long enough");
        assert_eq!(knows, Known::from(live.number().unwrap()));

        // A page loads for a moment. Whoever wants it finished waits, and gets all of it once.
        let loads = thread::spawn(move || {
            for n in 0..8 {
                screen.paint_at(now(), [128, 256 + 8 * n, 64, 8], 16);
                thread::sleep(Duration::from_millis(60));
            }
            (screen, app)
        });
        let Since::Told { knows, parts, .. } = ask(&knows, true, 10_000) else { panic!() };
        assert_eq!((parts.len(), knows.number), (1, live.number().unwrap()));
        let _screen = loads.join().unwrap();
        assert_eq!(gray(&parts[0].image, 5, 60), 0, "its last line is there too");
    }

    #[test]
    fn the_app_hears_how_many_pictures_are_wanted() {
        let (live, app, _over) = connected();
        app.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut lines = BufReader::new(app.try_clone().unwrap()).lines();
        let mut wanted = || serde_json::from_str::<Value>(&lines.next().unwrap().unwrap()).unwrap()["value"]["pictures_a_second"].as_u64().unwrap();
        assert_eq!(wanted(), 0, "nobody looks yet, so the app has nothing to do");
        assert!(live.can_show() && !live.is_here());
        assert!(live.for_a_voice(None).is_none());
        assert_eq!(wanted(), u64::from(GLANCING));
        let t = Instant::now();
        live.look();
        assert_eq!(wanted(), u64::from(LOOKING));
        println!("the app heard that somebody looks after {:?}", t.elapsed());
        assert_eq!(wanted(), u64::from(GLANCING), "nobody has looked for a moment");
        assert!(t.elapsed() >= LOOKS_FOR);

        // However long somebody waits, the app goes on for them.
        let begun = Instant::now();
        let looks = |last: u64, glance: u64, waiting| Looks { waiting, last: begun.checked_sub(Duration::from_secs(last)), glance: begun.checked_sub(Duration::from_secs(glance)) }.pace();
        assert_eq!((looks(4, 99, 0), looks(6, 99, 0), looks(31, 99, 0), looks(99, 99, 0)), (LOOKING, GLANCING, 0, 0));
        assert_eq!((looks(99, 3, 0), looks(99, 99, 1)), (GLANCING, LOOKING));
    }

    #[test]
    fn a_voice_sees_the_pointer_and_nothing_twice() {
        let (live, app, _over) = connected();
        let mut screen = App::new(640, 480, 0);
        screen.paint(0, 0, 640, 480, 100);
        screen.hand_over(&app);
        until("the screen", || live.is_here());
        let seen = live.for_a_voice(None).unwrap();
        assert_eq!((seen.number, seen.image.width, seen.image.height), (1, 640, 480));
        until("a pointer that rests", || live.for_a_voice(live.number().map(|number| (number, live.pointer()))).is_none());
        screen.paint(0, 0, 9, 9, 16);
        assert_eq!(live.for_a_voice(Some((1, live.pointer()))).unwrap().number, 2);
        assert!(live.for_a_voice(Some((2, Some([9_999, 0])))).is_some(), "the pointer went elsewhere");

        // A second screen to the left of the first, shown at half its size.
        let about = About { left: -1280.0, top: 100.0, scale: 2.0, width: 2560, height: 1440, ..About::default() };
        assert_eq!(on_the_picture(&about, [-1280.0, 100.0]), Some([0, 0]));
        assert_eq!(on_the_picture(&about, [-640.0, 460.0]), Some([640, 360]));
        assert!([[0.0, 460.0], [-1281.0, 460.0], [-640.0, 99.0], [-640.0, 820.0]].iter().all(|at| on_the_picture(&about, *at).is_none()));

        let mut picture = Flat::new(64, 48);
        picture.light.fill(200);
        draw_the_pointer(&mut picture, [20, 10]);
        let at = |x: usize, y: usize| picture.light[y * 64 + x];
        assert_eq!((at(20, 10), at(23, 20), at(40, 20), at(10, 10)), (235, 16, 200, 200), "its tip, its middle, and beside it");
        for corner in [[0, 0], [63, 47], [63, 0]] {
            draw_the_pointer(&mut picture, corner);
        }
    }

    #[test]
    fn a_picture_that_is_taken_away_leaves_only_its_size() {
        let (live, app, _over) = connected();
        let mut screen = App::new(640, 480, 0);
        screen.paint(0, 0, 640, 480, 100);
        screen.hand_over(&app);
        until("the screen", || live.is_here());
        live.whole(Duration::ZERO).unwrap();
        drop(screen);
        until("the memory to go", || locked(&live.now).is_none());
        assert_eq!((live.can_show(), live.is_here(), live.number(), live.size()), (true, false, None, Some((640, 480))));
        assert!(live.whole(Duration::ZERO).is_none(), "never an old one");
        // Somebody looks, and the app shows it again.
        let mut again = App::new(640, 480, 1);
        let comes = thread::spawn(move || {
            let mut lines = BufReader::new(app.try_clone().unwrap()).lines();
            while !lines.next().unwrap().unwrap().contains("120") {}
            again.paint(0, 0, 640, 480, 100);
            again.hand_over(&app);
            (again, app)
        });
        assert_eq!(live.whole(WAKES_WITHIN).unwrap().number, 2);
        let _app = comes.join().unwrap();
        drop(live);
    }

    #[test]
    fn the_first_look_after_a_rest_is_from_after_it_was_asked_for() {
        let (live, app, _over) = connected();
        let mut screen = App::new(640, 480, 0);
        screen.paint(0, 0, 640, 480, 100);
        screen.hand_over(&app);
        until("the screen", || live.is_here());
        // The app shows the next picture only when it hears that somebody looks.
        let shows = thread::spawn(move || {
            let mut lines = BufReader::new(app.try_clone().unwrap()).lines();
            while !lines.next().unwrap().unwrap().contains("120") {}
            thread::sleep(Duration::from_millis(30));
            screen.paint(0, 0, 10, 10, 16);
            (screen, app)
        });
        assert_eq!(live.whole(Duration::ZERO).unwrap().number, 2);
        let (_screen, _app) = shows.join().unwrap();
        let t = Instant::now();
        assert_eq!(live.whole(Duration::ZERO).unwrap().number, 2);
        assert!(t.elapsed() < AWAKE_WITHIN, "after that nobody waits");
    }

    #[test]
    fn nothing_changed_is_said_only_of_a_picture_from_after_it_was_asked() {
        let (live, app, _over) = connected();
        let mut screen = App::new(640, 480, 0);
        let first = screen.paint(0, 0, 640, 480, 100);
        screen.hand_over(&app);
        until("the screen", || live.is_here());
        let shows = thread::spawn(move || {
            let mut lines = BufReader::new(app.try_clone().unwrap()).lines();
            while !lines.next().unwrap().unwrap().contains("120") {}
            thread::sleep(Duration::from_millis(30));
            screen.paint(0, 0, 10, 10, 16);
            (screen, app)
        });
        // While nobody looked the app showed few pictures, and this changed since the last one.
        let Since::Told { parts, .. } = since(&live, first, None, Duration::ZERO) else { panic!() };
        assert_eq!(parts.len(), 1);
        let (_screen, _app) = shows.join().unwrap();
    }

    #[test]
    fn a_new_board_takes_the_place_of_the_one_before() {
        let (live, app, _over) = connected();
        let mut screen = App::new(640, 480, 0);
        let first = screen.paint(0, 0, 640, 480, 100);
        screen.hand_over(&app);
        until("the screen", || live.is_here());
        let waits: Vec<_> = (0..20)
            .map(|_| {
                let live = Arc::clone(&live);
                thread::spawn(move || since(&live, first, None, Duration::from_secs(20)))
            })
            .collect();
        until("everybody waiting", || locked(&live.looks).waiting == 20);
        // The person shares a window of another size. What was there before is wiped at once, for everybody.
        drop(screen);
        until("the picture to go", || !live.is_here());
        let mut other = App::new(320, 200, first);
        other.paint(0, 0, 320, 200, 50);
        other.hand_over(&app);
        for w in waits {
            assert!(matches!(w.join().unwrap(), Since::Whole(w) if w.number == first + 1 && w.image.width == 320));
        }
    }
}
