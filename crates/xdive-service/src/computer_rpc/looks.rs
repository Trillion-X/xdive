//! `observe`: what an AI sees. The app on this computer shows the screen in memory both can look at
//! ([`crate::live_pictures`]), so the newest picture is always there, an AI gets only what changed since it last looked, and
//! one place as sharp as the screen itself. An app on another computer sends a picture a few times a second instead.
//! Whatever else needs a picture gets it here too.

use super::marks::{part, part_of};
use super::things::Asking;
use super::{line::on, text, who, yes, base64_encode, ComputerRpcHub, COMES_BACK_WITHIN, NO_PICTURE_YET};
use crate::check_verifier::{diff_frame_bytes, FrameDiff};
use crate::live_pictures::{Image, Known, Part, Since, Wait, Whole, WAKES_WITHIN};
use crate::look_up::{said, For};
use crate::state::{now_unix_ms, ServiceError, ServiceState};
use crate::target_resolver::load_target_resolver_policy;
use serde_json::{json, Map, Value};
use std::path::Path;
use std::sync::Arc;
use std::{fs, thread};
use std::time::{Duration, Instant};

/// How long an AI waits for the first picture, and for a change, when it doesn't say. And how long at most.
/// The first one of a new desktop came after 0.7 to 3.4 s on a busy Mac (Dec 24 2026).
const FIRST: Duration = Duration::from_secs(8);
const CHANGE: Duration = Duration::from_secs(10);
const LONGEST: Duration = Duration::from_secs(60);
/// A thing is shown with this much around it, in pixels of the whole picture.
const AROUND: f64 = 12.0;

/// Where the app keeps what the person gave their AIs: photos, what they circled, what they drew. Under their home folder.
pub(crate) const GIVEN: &str = ".xdive/dropped-photos/";

/// The largest picture an AI's program takes, in bytes.
const LARGEST: u64 = 3_700_000;

/// A picture the person gave an AI, like what they circled: `observe` with `{picture}`, the name of its file in `folder`. The AI's own
/// program may open no file outside of its folder, and some have no files at all. Nobody hears what else lies there, and nothing
/// beside it is opened, also not by a link.
pub(crate) fn given(folder: &Path, name: &str) -> Result<Value, ServiceError> {
    let none = || ServiceError::NotFound("There is no such picture. Its name stands in what they wrote to you.".to_string());
    let name = Path::new(name).file_name().ok_or_else(none)?;
    let path = folder.join(name);
    fs::symlink_metadata(&path).ok().filter(fs::Metadata::is_file).ok_or_else(none)?;
    let as_it_is = not_too_large(&path).and_then(|bytes| Some((kind_of(&bytes)?, bytes)));
    let Some((kind, bytes)) = as_it_is.or_else(|| Some(("image/jpeg", smaller(&path)?))) else {
        return Err(ServiceError::BadRequest(format!("This one can't be shown here. It lies in {}.", path.display())));
    };
    Ok(json!({ "ok": true, "words": "They gave you this picture.", "parts": [{ "said": name.to_string_lossy(), "type": kind, "data": base64_encode(&bytes) }] }))
}

/// The kinds of picture that every AI's program takes, known by how they begin.
fn kind_of(bytes: &[u8]) -> Option<&'static str> {
    match bytes {
        [0xFF, 0xD8, 0xFF, ..] => Some("image/jpeg"),
        [0x89, b'P', b'N', b'G', ..] => Some("image/png"),
        [b'G', b'I', b'F', b'8', ..] => Some("image/gif"),
        [b'R', b'I', b'F', b'F', _, _, _, _, b'W', b'E', b'B', b'P', ..] => Some("image/webp"),
        _ => None,
    }
}

/// A photo that is too large for them, or of another kind, made into one they take. macOS does that itself.
fn smaller(path: &Path) -> Option<Vec<u8>> {
    let made = std::env::temp_dir().join(format!("xdive-given-{}-{:?}.jpg", std::process::id(), thread::current().id()));
    let ask = ["/usr/bin/sips", "-s", "format", "jpeg", "-Z", "2000", path.to_str()?, "--out", made.to_str()?].map(str::to_string);
    let done = crate::wake::run_subprocess_once(&ask, None, Duration::from_secs(20), None, None);
    let bytes = if done.exit_code == Some(0) { not_too_large(&made) } else { None };
    let _ = fs::remove_file(&made);
    bytes
}

fn not_too_large(path: &Path) -> Option<Vec<u8>> {
    if fs::metadata(path).ok()?.len() <= LARGEST { fs::read(path).ok() } else { None }
}

/// One picture of all of the screen.
#[derive(Debug, Clone)]
pub struct FrameSnapshot {
    /// The number of the look it shows. The app counts the same.
    pub seq: u32,
    pub jpeg_bytes: Arc<[u8]>,
    pub width: u32,
    pub height: u32,
    pub ts_ms: i64,
}

impl From<Whole> for FrameSnapshot {
    fn from(now: Whole) -> Self {
        Self { seq: now.number as u32, jpeg_bytes: now.image.bytes, width: now.image.width, height: now.image.height, ts_ms: now_unix_ms() - now.age_ms as i64 }
    }
}

/// An app without a live board sends a JPEG already. Let the Mac read it in memory, never through a file.
#[cfg(target_os = "macos")]
fn smaller_jpeg(bytes: &[u8], width: u32, height: u32, edge: u32) -> Option<Arc<[u8]>> {
    use std::ffi::c_void;
    use std::ptr::null;
    type Object = *const c_void;
    #[repr(C)]
    struct Rect { x: f64, y: f64, width: f64, height: f64 }
    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGDataProviderCreateWithCFData(data: Object) -> Object;
        fn CGImageCreateWithJPEGDataProvider(data: Object, decode: *const f64, interpolate: bool, intent: i32) -> Object;
        fn CGColorSpaceCreateDeviceRGB() -> Object;
        fn CGBitmapContextCreate(data: *mut u8, width: usize, height: usize, bits: usize, stride: usize, space: Object, info: u32) -> Object;
        fn CGContextDrawImage(context: Object, rect: Rect, image: Object);
    }
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFDataCreate(allocator: Object, bytes: *const u8, size: isize) -> Object;
        fn CFRelease(object: Object);
    }
    struct Owned(Object);
    impl Drop for Owned {
        fn drop(&mut self) {
            // SAFETY: each object came from a Create function and is released exactly once.
            unsafe { CFRelease(self.0) }
        }
    }
    let take = |object: Object| (!object.is_null()).then(|| Owned(object));
    let w = edge as usize;
    let h = (height as usize * w / width as usize).max(1);
    if h > 4096 { return None }
    let mut pixels = vec![0; w * h * 4];
    // SAFETY: the data is copied, and the RGBA buffer outlives its context. 1 is premultiplied alpha last.
    unsafe {
        let data = take(CFDataCreate(null(), bytes.as_ptr(), bytes.len() as isize))?;
        let provider = take(CGDataProviderCreateWithCFData(data.0))?;
        let image = take(CGImageCreateWithJPEGDataProvider(provider.0, null(), true, 0))?;
        let space = take(CGColorSpaceCreateDeviceRGB())?;
        let context = take(CGBitmapContextCreate(pixels.as_mut_ptr(), w, h, 8, w * 4, space.0, 1))?;
        CGContextDrawImage(context.0, Rect { x: 0., y: 0., width: w as f64, height: h as f64 }, image.0);
    }
    let mut bytes = Vec::new();
    jpeg_encoder::Encoder::new(&mut bytes, 70).encode(&pixels, w as u16, h as u16, jpeg_encoder::ColorType::Rgba).ok()?;
    Some(bytes.into())
}

/// How the screen was before an AI last did something on it.
#[derive(Clone)]
pub(super) enum Before {
    Look(u64),
    Sent(Arc<[u8]>),
}

/// A place somebody asked for, in pixels of the whole picture, and what the answer calls it.
struct Place {
    at: [f64; 4],
    called: String,
}

/// What an AI gets.
enum Seen {
    All(FrameSnapshot),
    /// Some parts of the look it knows now, so many milliseconds old, and what is said about them.
    Only { knows: Known, age_ms: u64, parts: Vec<Part>, words: String },
}

impl ComputerRpcHub {
    /// How long an AI waits for the first picture when it doesn't say. With "One app", none coming mostly means that this app is
    /// closed. The AI can open it, so it hears that soon.
    fn first(&self) -> Duration {
        if self.lock().only_app.is_some() { COMES_BACK_WITHIN } else { FIRST }
    }

    /// Whether there is a picture of the screen an AI may see, waiting at most `most` for the first one.
    fn has_picture(&self, most: Duration) -> bool {
        if self.lock().may_see().is_err() {
            return false;
        }
        // The app takes no pictures while nobody looks. It begins again when somebody does.
        let is_away = !self.live.is_here();
        let wakes = is_away && self.live.can_show();
        if is_away {
            self.live.look();
        }
        let end = Instant::now() + if wakes { most.max(WAKES_WITHIN.min(self.first())) } else { most };
        loop {
            if self.live.is_here() {
                return true;
            }
            let g = self.lock();
            let left = end.saturating_duration_since(Instant::now());
            // When the app says why it holds the picture back, whoever asks hears that at once.
            if g.latest_frame.is_some() || g.may_see().is_err() || g.held_back.is_some() || left.is_zero() {
                return g.latest_frame.is_some();
            }
            // Either road wakes this. A live picture may begin a moment after the app says it will come.
            let nap = left.min(Duration::from_millis(20));
            if self.live.can_show() {
                drop(g);
                self.live.comes_within(nap);
            } else {
                drop(self.frame_cv.wait_timeout(g, nap));
            }
        }
    }

    /// Why there is none.
    pub(super) fn no_picture(&self) -> ServiceError {
        let g = self.lock();
        let held = |why: &String| format!("The picture of the screen is held back now: {why}. Try again in a moment, or ask the person to click somewhere else.");
        let closed = |only: &String| format!("There is no picture: the person lets AIs see only {only}, and {only} shows no window now. Open it with open \"{only}\", then try again.");
        let only = g.only_app.as_ref().filter(|_| g.active_session.is_some());
        let why = g.held_back.as_ref().map(held).or_else(|| only.map(closed));
        g.may_see().err().unwrap_or_else(|| ServiceError::BadRequest(why.unwrap_or_else(|| NO_PICTURE_YET.to_string())))
    }

    /// The newest picture of all of the screen, waiting at most `most` for the first one.
    pub(super) fn picture(&self, most: Duration) -> Option<FrameSnapshot> {
        self.has_picture(most).then(|| self.live.whole(Duration::ZERO).map(Into::into).or_else(|| self.lock().latest_frame.clone()))?
    }

    /// A turn belongs to one session. Neither the grace period between sessions nor a kept picture grants a look.
    pub(crate) fn voice_may_see(&self, session: &str) -> bool {
        let g = self.lock();
        g.active_session.as_ref().is_some_and(|slot| slot.session_id == session) && g.held_back.is_none()
            && g.may_see().is_ok() && g.may_look_at(g.target_app.as_deref().filter(|_| g.capture_mode == "app")).is_ok()
    }

    /// Unlike observe, a question cannot wait seconds for the app to wake, or use its last picture while it does.
    pub(crate) fn voice_picture(&self, session: &str, age: Duration) -> Option<(Instant, Arc<[u8]>)> {
        const EDGE: u32 = 1024;
        if !self.voice_may_see(session) { return None }
        if self.live.can_show() || self.live.is_here() {
            return self.live.for_a_question(EDGE, age);
        }
        let sent = self.lock().latest_frame.clone()?;
        let ms = now_unix_ms().checked_sub(sent.ts_ms)?;
        let until = Instant::now() + age.checked_sub(Duration::from_millis(ms.try_into().ok()?))?;
        let (width, height) = super::parse_jpeg_dimensions(&sent.jpeg_bytes)?;
        if width == 0 || height == 0 { return None }
        if width <= EDGE { return Some((until, sent.jpeg_bytes)) }
        #[cfg(target_os = "macos")]
        return Some((until, smaller_jpeg(&sent.jpeg_bytes, width, height, EDGE)?));
        #[cfg(not(target_os = "macos"))]
        None
    }

    /// The number of the newest picture, without making one.
    pub(super) fn picture_number(&self) -> Option<u32> {
        self.live.number().map(|n| n as u32).or_else(|| self.lock().latest_frame.as_ref().map(|sent| sent.seq))
    }

    /// The size of the picture an AI gets of all of the screen.
    pub fn latest_frame_dims(&self) -> (u32, u32) {
        let sent = || self.lock().latest_frame.as_ref().map(|sent| (sent.width, sent.height));
        self.live.size().or_else(sent).filter(|&(w, h)| w > 0 && h > 0).unwrap_or((1728, 1117))
    }

    /// The app shows this screen live from now on, so what it sent before is no picture of it any more.
    pub(crate) fn picture_came(&self) {
        let mut g = self.lock();
        (g.latest_frame, g.prev_frame, g.before_act) = (None, None, None);
        drop(g);
        self.frame_cv.notify_all();
    }

    /// Why the app shows no new picture now, when it can't tell whether a password shows in it.
    pub fn sync_held_back(&self, why: Option<&str>) {
        self.lock().held_back = why.map(|why| why.trim_start_matches("frame held: ").to_string());
    }

    /// Remembers how the screen is, for telling afterwards what an AI's step changed.
    pub(super) fn remember_before(&self) {
        let look = self.live.number().map(Before::Look);
        let mut g = self.lock();
        g.before_act = look.or_else(|| g.latest_frame.as_ref().map(|sent| Before::Sent(Arc::clone(&sent.jpeg_bytes))));
    }

    /// The number of the picture from right before a step. After a rest the app has only begun to take them again, so the step
    /// waits at most `most` for the first one. Not where there never was one: a step by name needs none.
    pub(super) fn picture_before_a_step(&self, most: Duration) -> Option<u32> {
        let was_here = self.live.can_show() && self.live.size().is_some();
        // It may have come since the step began, when there was none to remember.
        if was_here && self.live.comes_within(most) && self.lock().before_act.is_none() {
            self.remember_before();
        }
        self.picture_number()
    }

    /// Waits until the screen has had `settle` to show what was done at `acted_ms`, at most `most` long.
    pub(super) fn let_it_show(&self, before: u32, acted_ms: i64, settle: Duration, most: Duration) {
        let (from, end) = (acted_ms + settle.as_millis() as i64, Instant::now() + most);
        if self.live.can_show() {
            // It is never more than a moment old, so only the time has to pass.
            thread::sleep(Duration::from_millis((from - now_unix_ms()).max(0) as u64).min(most));
            return;
        }
        let mut g = self.lock();
        while g.active_session.is_some() && !g.latest_frame.as_ref().is_some_and(|sent| sent.seq > before && sent.ts_ms >= from) {
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return;
            }
            g = self.frame_cv.wait_timeout(g, left).unwrap_or_else(|e| e.into_inner()).0;
        }
    }

    /// How much of the screen changed since an AI last did something, or since the picture before.
    pub(super) fn difference(&self) -> Option<FrameDiff> {
        let (before, last, sent) = {
            let g = self.lock();
            (g.before_act.clone(), g.prev_frame.clone(), g.latest_frame.clone())
        };
        if let Some(now) = self.live.number() {
            let Some(Before::Look(then)) = before else { return None };
            return Some(FrameDiff { pre_hash: then, post_hash: now, changed_fraction: self.live.share_changed_since(then)?, bbox: None });
        }
        let then = if let Some(Before::Sent(then)) = before { then } else { last?.jpeg_bytes };
        Some(diff_frame_bytes(&then, &sent?.jpeg_bytes))
    }

    /// `observe`: `{changed?, settled?, at?, box?, timeout_s?}`. With `in_words`, also said as an AI reads it.
    pub fn op_observe(&self, state: &ServiceState, req: &Map<String, Value>) -> Result<Value, ServiceError> {
        if yes(req, "layers") {
            let lines = self.layer_edit(state, req, &json!({"action": "read"}))?;
            let mut picture = self.seen(req, Seen::All(self.picture(FIRST).ok_or_else(|| self.no_picture())?));
            let words = picture["words"].as_str().unwrap_or_default();
            picture["words"] = json!(format!("{words} Visible layer objects in display points: {lines}"));
            picture["layers"] = lines;
            return Ok(picture);
        }
        let none = || self.no_picture();
        let seconds = req.get("timeout_ms").and_then(Value::as_f64).map(|ms| ms / 1000.0).or_else(|| req.get("timeout_s").and_then(Value::as_f64));
        let waits = |or: Duration| seconds.filter(|s| s.is_finite()).map_or(or, |s| Duration::from_secs_f64(s.clamp(0.0, LONGEST.as_secs_f64())));
        let settled = yes(req, "settled");
        let changed = yes(req, "changed") || settled;
        // The first picture may still be on its way. Everything else here is about one that is there.
        let first = self.first();
        if !self.has_picture(if changed { first } else { waits(first) }) {
            return Err(none());
        }
        let (who, place) = (who(req), self.place(state, req)?);
        if !self.live.is_here() || (!changed && place.is_none()) {
            let all = self.picture(FIRST).ok_or_else(none)?;
            self.live.gave(&who, u64::from(all.seq).into());
            return Ok(self.seen(req, Seen::All(all)));
        }

        let asks = place.as_ref().map_or_else(|| who.clone(), |place| format!("{who} {:.0?}", place.at));
        let (at, called) = place.map_or((None, None), |place| (Some(place.at), Some(place.called)));
        let seen = if changed {
            let most = waits(CHANGE);
            let known = [&who, &asks].map(|whom| self.live.given(whom)).into_iter().max_by_key(|known| known.number).unwrap_or_default();
            let of = called.map_or_else(|| "on the screen".to_string(), |called| format!("in {called}"));
            match self.live.changed_since(Wait { known, place: at, over: settled, most }) {
                Since::Gone => return Err(none()),
                Since::Whole(now) => Seen::All(now.into()),
                Since::Told { knows, age_ms, parts, moves } => {
                    let mut words = match parts.len() {
                        0 if most.is_zero() => format!("Nothing changed {of} since you last looked."),
                        0 => format!("Nothing changed {of} in the last {} seconds.", (most.as_secs_f64() * 10.0).round() / 10.0),
                        1 => format!("One place changed {of} since you last looked."),
                        count => format!("{count} places changed {of} since you last looked."),
                    };
                    if !moves.is_empty() {
                        let places: Vec<String> = moves.iter().map(|place| from_to(*place)).collect();
                        words += &format!(" Left out is what moves by itself, at {}.", places.join(" and at "));
                    }
                    Seen::Only { knows, age_ms, parts, words }
                }
            }
        } else {
            let (number, age_ms, part) = self.live.part(at.unwrap_or_default(), FIRST).ok_or_else(none)?;
            Seen::Only { knows: number.into(), age_ms, parts: vec![part], words: format!("This is {}, as sharp as the screen is.", called.unwrap_or_default()) }
        };
        self.live.gave(&asks, match &seen {
            Seen::All(all) => u64::from(all.seq).into(),
            Seen::Only { knows, .. } => knows.clone(),
        });
        Ok(self.seen(req, seen))
    }

    /// The place an AI asks for: a thing by its name or number, and with `box` only a part of that, or of the screen.
    fn place(&self, state: &ServiceState, req: &Map<String, Value>) -> Result<Option<Place>, ServiceError> {
        let share = req.get("box").filter(|share| !share.is_null()).map(part).transpose().map_err(ServiceError::BadRequest)?;
        let Some(words) = text(req, "at") else {
            let (w, h) = self.latest_frame_dims();
            return Ok(share.map(|share| Place { at: part_of([0.0, 0.0, w.into(), h.into()], share), called: "that part of the screen".to_string() }));
        };
        let (who, policy) = (who(req), load_target_resolver_policy());
        let want = For::Place { areas_first: true }; // one looks at a whole list, too
        let found = self.meant(Asking { state, who: &who, policy: &policy }, &on(words), want, None).map_err(|no| ServiceError::BadRequest(no.said))?;
        let (w, h) = (f64::from(found.w.max(1)), f64::from(found.h.max(1)));
        let mut at = [f64::from(found.x) - w / 2.0, f64::from(found.y) - h / 2.0, w, h];
        let mut called = found.thing.as_ref().map_or_else(|| format!("what looks like \"{}\"", found.target_query), |el| said(el, &policy));
        if let Some(share) = share {
            at = part_of(at, share);
            called = format!("that part of {called}");
        } else {
            at = [at[0] - AROUND, at[1] - AROUND, at[2] + 2.0 * AROUND, at[3] + 2.0 * AROUND];
        }
        Ok(Some(Place { at, called }))
    }

    /// The answer, with what else belongs to it.
    fn seen(&self, req: &Map<String, Value>, seen: Seen) -> Value {
        let (width, height) = if let Seen::All(all) = &seen { (all.width, all.height) } else { self.latest_frame_dims() };
        let (number, age_ms) = match &seen {
            Seen::All(all) => (all.seq, (now_unix_ms() - all.ts_ms).max(0)),
            Seen::Only { knows, age_ms, .. } => (knows.number as u32, *age_ms as i64),
        };
        let mut g = self.lock();
        if matches!(seen, Seen::All(_)) {
            g.observe(req, number, width, height);
        }
        let mut answer = json!({
            "seq": number,
            "width": width,
            "height": height,
            "ts_ms": now_unix_ms() - age_ms,
            "frame_age_ms": age_ms,
            "pointer": self.live.pointer(),
            "latest_table_id": g.element_store.latest_table_id(),
            "label": g.label,
            "mode": g.mode,
            "target_app": g.target_app,
            "session_id": g.active_session.as_ref().map(|session| &session.session_id),
        });
        let words = match seen {
            Seen::All(all) => {
                answer["jpeg"] = json!(base64_encode(&all.jpeg_bytes));
                in_words(&all, age_ms, &g.mode, g.target_app.as_deref().filter(|_| g.capture_mode == "app"), self.live.pointer())
            }
            Seen::Only { parts, words, .. } => {
                answer["parts"] = parts.iter().map(shown).collect();
                if parts.is_empty() { words } else { format!("{words} The numbers are pixels of the whole picture, {width} x {height}. xdive_act takes the same.") }
            }
        };
        if yes(req, "in_words") {
            answer["words"] = json!(words);
        }
        answer
    }
}

/// A place as an AI says it: from its top left to its bottom right.
fn from_to([x, y, w, h]: [u32; 4]) -> String {
    format!("{x} {y} to {} {}", x + w, y + h)
}

fn shown(Part { place, image: Image { width, height, kind, bytes } }: &Part) -> Value {
    json!({ "place": place, "said": from_to(*place), "width": width, "height": height, "type": kind, "data": base64_encode(bytes) })
}

/// What an AI is told with a picture. The pointer is not in a live one.
fn in_words(frame: &FrameSnapshot, age_ms: i64, mode: &str, app: Option<&str>, pointer: Option<[u32; 2]>) -> String {
    let of = app.map_or_else(|| "the screen".to_string(), |app| format!("{app}, the app you work in"));
    let when = if age_ms < 2_000 { "is now".to_string() } else { format!("was {} seconds ago", age_ms / 1_000) };
    let how = match mode {
        "background" => "",
        "guide" => " You may only show, not touch (guide mode).",
        "dry-run" => " Nothing you do here happens for real (dry-run mode).",
        _ => " You move the person's own pointer (drive mode).",
    };
    let pointer = pointer.map(|[x, y]| format!(" The person's pointer is at {x} {y}.")).unwrap_or_default();
    format!("This is {of}, {} x {} pixels, as it {when}.{pointer} Name what you see in xdive_act or xdive_mark.{how}", frame.width, frame.height)
}
