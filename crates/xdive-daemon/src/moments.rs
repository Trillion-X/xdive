//! Moments in the service: it is always on, so what a person has of their own lives here, and the app only draws.
//! What a row is: `tools/play-moments/THE-FORMAT.md`. What is on, what plays when and every verb: the keeper of that tool.
//! Here are its file, its clock, what happens on this computer, and the person's own AI.
//!
//! The words between the app and here are in that tool's `HOW-THE-PARTS-TALK.md`. Two are xDive's own: `moment:made`
//! (an AI wrote a row, with its `making`) and `moments_piece` (a file of the person's becomes a piece).

mod clip;
mod files;
mod happens;
mod store;
#[cfg(test)]
mod tests;
mod to_an_ai;
mod write;

use crate::chats::LEFT;
use crate::state::{now_epoch_ms, DaemonError, DaemonState};
use crate::surfaces_party::is_an_ai;
use happens::{Brings, Work};
use play_moments::data::Data;
use play_moments::keeper::{Asker, Keeper, Now, Out, Wrong};
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, RwLock, Weak};
use std::thread;
use std::time::Duration;
use store::Store;

/// The rows of the tool, joined into one file by its own build. In here, so the service and its rows always fit.
const ROWS: &str = include_str!("../../../tools/play-moments/built-stored-bytes/data.json");
/// More than this waiting at once is a flood, and the rest of it is not heard.
const MOST_WAITING: usize = 4096;

pub(crate) struct Moments {
    inner: OnceLock<Mutex<Inner>>,
    // Until there is something to play, only the last room and app state matter.
    initial: Mutex<Map<String, Value>>,
    has_saved_work: OnceLock<bool>,
    /// The words somebody waits for now, so a message that nobody waits for costs a look into a table.
    awaited: RwLock<HashSet<String>>,
    tell: SyncSender<Told>,
    told: Mutex<Option<Receiver<Told>>>,
    /// For what takes longer than one call.
    service: OnceLock<Weak<DaemonState>>,
    folder: PathBuf,
    /// A clip is being made.
    clipping: AtomicBool,
}

struct Inner {
    keeper: Keeper<Store>,
    work: Option<Work>,
    laid: files::FromFriends,
}

enum Told {
    Brought(Brings),
    /// Something changed: look again at when the next thing is due.
    Look,
}

fn now() -> Now {
    at(now_epoch_ms())
}

fn at(ms: i64) -> Now {
    let seconds = ms.div_euclid(1000) as libc::time_t;
    // Safe: an all-zero `tm` is valid, and the call only writes into it.
    let ahead = unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        libc::localtime_r(&seconds, &mut tm);
        tm.tm_gmtoff
    };
    Now { ms, ahead: ahead / 60 }
}

/// What the clock on the person's wall showed then, like 17:05.
pub(crate) fn clock_at(ms: i64) -> String {
    let then = at(ms);
    let minutes = (then.ms.div_euclid(60_000) + i64::from(then.ahead)).rem_euclid(24 * 60);
    format!("{:02}:{:02}", minutes / 60, minutes % 60)
}

impl Moments {
    pub fn open(folder: &Path) -> Moments {
        let (tell, told) = sync_channel(MOST_WAITING);
        Moments {
            inner: OnceLock::new(), initial: Mutex::default(), has_saved_work: OnceLock::new(), awaited: RwLock::default(),
            tell, told: Mutex::new(Some(told)), service: OnceLock::new(), folder: folder.to_path_buf(), clipping: AtomicBool::new(false),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.get_or_init(|| {
            let (mut keeper, troubles) = Keeper::open(known().clone(), Store::open(&self.folder), now());
            troubles.iter().for_each(|words| eprintln!("xdive-daemon: moments: {words}"));
            if keeper.explicitly_on(clip::SWITCH) {
                keeper.available(clip::SWITCH, clip::available(&self.folder));
            }
            let mut initial = self.initial.lock().unwrap_or_else(|e| e.into_inner());
            for op in ["moment:state", "moment:people", "moment:ready"] {
                if let Some(ask) = initial.remove(op) {
                    let _ = keeper.op(op, &ask, None, now(), &mut Out::new());
                }
            }
            initial.insert("started".into(), json!(true));
            *self.awaited.write().unwrap_or_else(|e| e.into_inner()) = keeper.settle().unwrap_or_default();
            Mutex::new(Inner { keeper, work: None, laid: files::FromFriends::open(&self.folder) })
        }).lock().unwrap_or_else(|e| e.into_inner())
    }

    fn idle(&self) -> bool {
        self.inner.get().is_none() && !*self.has_saved_work.get_or_init(|| Store::has_work(&self.folder))
    }

    fn initial(&self, op: &str, ask: &Value) -> Option<Value> {
        if !self.idle() { return None; }
        let mut initial = self.initial.lock().unwrap_or_else(|e| e.into_inner());
        if initial.contains_key("started") { return None; }
        match op {
            "moment:state" | "moment:people" | "moment:ready" => {
                initial.insert(op.into(), ask.clone());
                Some(json!({"ok":true, "play":[], "awaited":[], "idle":true}))
            }
            "moment:told" if ask["event"]["on"] != clip::WANTED => Some(json!({"ok":true, "answers":[]})),
            _ => None,
        }
    }

    /// Every message of the service comes through here. It locks nothing of the service and never waits.
    pub fn message(&self, message: &Value) {
        let Some(kind) = message["type"].as_str() else { return };
        if !self.waits_for(kind) {
            return;
        }
        for brought in happens::read(message) {
            let _ = self.tell.try_send(Told::Brought(brought));
        }
    }

    /// Does a moment that is on, or that plays now, wait for what this message can bring?
    pub fn waits_for(&self, kind: &str) -> bool {
        happens::is_awaited(kind, &self.awaited.read().unwrap_or_else(|e| e.into_inner()))
    }

    /// Is this a phrase or a shortcut that starts or ends a moment? Then it isn't a question for an AI.
    pub fn takes(&self, modality: &str, key: &str) -> Option<String> {
        if self.idle() { return None; }
        let message = json!({ "type": "sound_gesture:operation", "params": { "modality": modality, "key": key } });
        let inner = self.lock();
        let taken = happens::read(&message).into_iter().any(|brought| match brought {
            Brings::Event { event, .. } => inner.keeper.is_awaited(&event, now()),
            Brings::List(..) => false,
        });
        taken.then(|| "moment".to_string())
    }

    /// Does something with everything locked, then tells the app what came of it.
    fn work<T>(&self, state: &DaemonState, work: impl FnOnce(&mut Keeper<Store>, Now, &mut Out) -> T) -> T {
        let (mut out, now) = (Out::new(), now());
        let (answer, awaited) = {
            let inner = &mut *self.lock();
            let keeper = &mut inner.keeper;
            if state.ws_subscriber_count() == 0 {
                keeper.app_left(now, &mut out);
            }
            let answer = work(keeper, now, &mut out);
            // A game with friends brings pictures of the starter's as bytes too, on both computers.
            let plays = out.iter_mut().filter(|message| message["type"] == "moment:play" || message["type"] == "moment:game");
            let (theirs, own): (Vec<&mut Value>, Vec<&mut Value>) = plays.partition(|play| play["type"] == "moment:game" || play["from"].is_object());
            files::hand_over(&self.folder, keeper, own.into_iter());
            inner.laid.lay(keeper, theirs);
            (answer, keeper.settle())
        };
        if let Some(awaited) = awaited {
            let words = happens::for_the_app(&awaited);
            let before = std::mem::replace(&mut *self.awaited.write().unwrap_or_else(|e| e.into_inner()), awaited);
            if words != happens::for_the_app(&before) {
                out.push(json!({ "type": "moments:awaited", "words": words }));
            }
        }
        for message in &out {
            if message["type"] == "moments:trouble" {
                eprintln!("xdive-daemon: {}: {}", store::FILE, message["words"]);
            } else {
                state.broadcast_ws(message);
            }
        }
        answer
    }

    fn take(&self, state: &DaemonState, told: Told) {
        match told {
            Told::Look => {}
            Told::Brought(Brings::Event { event, own }) => {
                let event = happens::with_names(state, event);
                self.work(state, |keeper, now, out| keeper.hear(event, own, now, out));
            }
            Told::Brought(Brings::List(rule, rows)) => {
                let events = {
                    let mut inner = self.lock();
                    let first = inner.work.is_none();
                    inner.work.get_or_insert_with(|| Work::new(rule)).compare(&rows, first, now_epoch_ms())
                };
                self.hear_of_work(state, events);
            }
        }
    }

    fn hear_of_work(&self, state: &DaemonState, events: Vec<Map<String, Value>>) {
        for event in events {
            let event = happens::with_names_of_jobs(state, event);
            self.work(state, |keeper, now, out| keeper.hear(event, false, now, out));
        }
    }

    /// Something changed that this message will tell in a while, so the thread looks when that is.
    pub fn look(&self, kind: &str) {
        if self.waits_for(kind) {
            let _ = self.tell.try_send(Told::Look);
        }
    }

    /// Everything whose time has come. Says how long there is nothing to do.
    fn turn(&self, state: &DaemonState) -> Duration {
        if self.idle() { return Duration::from_secs(86400); }
        let (left, next_to_leave) = if self.waits_for(LEFT) { state.chats().who_left() } else { (Vec::new(), None) };
        for who in left.iter().filter(|who| !state.is_actor_kicked(who)) {
            state.broadcast_ws(&json!({ "type": LEFT, "actor_id": who }));
        }
        let long = self.lock().work.as_mut().map(|work| work.got_long(now_epoch_ms())).unwrap_or_default();
        self.hear_of_work(state, long);
        let next_job = self.lock().work.as_ref().and_then(Work::next);
        let ms = self.work(state, |keeper, now, out| {
            keeper.due(now, out);
            let next = [next_job.map(|at| at - now.ms), next_to_leave.map(|time| time.as_millis() as i64)];
            next.into_iter().flatten().fold(keeper.sleeps(now), i64::min)
        });
        Duration::from_millis(ms.max(1) as u64)
    }

    /// Writes what is not written yet, before the service ends.
    pub fn save(&self) {
        if self.inner.get().is_none() { return; }
        if let Err(why) = self.lock().keeper.save() {
            eprintln!("xdive-daemon: {}: {why}", store::FILE);
        }
    }

    #[cfg(test)]
    fn catch_up(&self, state: &DaemonState) {
        let told: Vec<Told> = self.told.lock().unwrap().as_ref().unwrap().try_iter().collect();
        told.into_iter().for_each(|told| self.take(state, told));
    }
}

/// One thread for everything that takes time. It sleeps until the next thing is due or something happens.
pub fn start(state: &Arc<DaemonState>, shutdown: Arc<AtomicBool>) -> std::io::Result<()> {
    let Some(told) = state.moments().told.lock().unwrap_or_else(|e| e.into_inner()).take() else { return Ok(()) };
    let _ = state.moments().service.set(Arc::downgrade(state));
    let state = Arc::downgrade(state);
    thread::Builder::new().name("xdive-moments".into()).spawn(move || {
        while !shutdown.load(Ordering::Acquire) {
            let Some(sleeps) = state.upgrade().map(|state| state.moments().turn(&state)) else { return };
            let first = match told.recv_timeout(sleeps) {
                Ok(first) => first,
                Err(RecvTimeoutError::Timeout) => continue,
                Err(RecvTimeoutError::Disconnected) => return,
            };
            let Some(state) = state.upgrade() else { return };
            for told in std::iter::once(first).chain(told.try_iter().take(MOST_WAITING)) {
                state.moments().take(&state, told);
            }
        }
    })?;
    Ok(())
}

/// The messages and calls of moments, from the app, the command line or an AI.
pub fn op(state: &DaemonState, op: &str, req: &Map<String, Value>, client: Option<&str>) -> Result<Value, DaemonError> {
    let (moments, ask, ai) = (state.moments(), Value::Object(req.clone()), asker(state, client));
    if ai.is_none() {
        if let Some(answer) = moments.initial(op, &ask) { return Ok(answer); }
    }
    let wanted = op == "moment:told" && ask["event"]["on"] == clip::WANTED;
    if wanted || op == "moments_clip" {
        if ai.is_some() || !moments.lock().keeper.explicitly_on(clip::SWITCH) {
            return Err(DaemonError::Forbidden("Only the app can keep a clip after you turn on Keep the last 30 seconds.".into()));
        }
        if !clip::available(&moments.folder) {
            return Err(DaemonError::BadRequest("Your recorder isn’t open.".into()));
        }
    }
    let answer = if write::is_in_words(op, &ask, ai.is_some()) {
        write::write(state, op, &ask, ai.as_ref())
    } else if op == "moments_clip" {
        clip::clip(state, &ask)
    } else if op == "moments_piece" {
        if ai.is_some() {
            return Err(DaemonError::Forbidden("Only the person brings their own pictures, sounds and videos.".into()));
        }
        files::take(&moments.folder, &ask).map_err(DaemonError::BadRequest).and_then(|piece| {
            let mut kept = moments.work(state, |keeper, now, out| keeper.op("moment:piece", &piece, None, now, out)).map_err(refused)?;
            kept["file"] = json!(moments.folder.join(kept["file"].as_str().unwrap_or_default()));
            Ok(kept)
        })
    } else {
        moments.work(state, |keeper, now, out| {
            let mut ask = ask;
            if ai.is_none() && (op == "moments_find" || ask["id"] == clip::SWITCH) {
                keeper.available(clip::SWITCH, clip::available(&moments.folder));
            }
            if op == "moments_send" {
                ask["pieces"] = files::along(&moments.folder, keeper.goes_along(&ask, ai.as_ref())?);
            }
            let before = out.len();
            let mut answer = keeper.op(op, &ask, ai.as_ref(), now, out)?;
            if op == "moments_play" && ai.is_none() && ask["pressed"] == true {
                for message in out[before..].iter_mut().filter(|m| m["type"] == "moment:play") {
                    message["pressed"] = json!(true);
                }
            }
            if let Some(file) = answer.as_object_mut().and_then(|fields| fields.remove("discard_recording")) {
                clip::discard(&moments.folder, &file).map_err(Wrong::Broken)?;
                if let Some(id) = answer["id"].as_str() {
                    keeper.store.forget_history(id).map_err(Wrong::Broken)?;
                }
            }
            files::hand_over(&moments.folder, keeper, answer.get_mut("play").and_then(Value::as_array_mut).into_iter().flatten());
            Ok(answer)
        }).map_err(refused)
    };
    let answer = answer.map(|mut answer| {
        if op == "moment:ready" {
            answer["awaited"] = json!(happens::for_the_app(&moments.awaited.read().unwrap_or_else(|e| e.into_inner())));
        }
        answer
    });
    // A moment that runs here may want the last seconds: "keep them when somebody tips" is such a row.
    if wanted && answer.is_ok() {
        if let Some(event) = req["event"].as_object() {
            clip::in_the_background(state, &clip::asked_by(event));
        }
    }
    // The one who called did something, so the thread looks again at when it has to wake up.
    let _ = moments.tell.try_send(Told::Look);
    answer.map(|answer| match &ai {
        Some(ai) => to_an_ai::in_words(op, answer, &ai.name),
        None => answer,
    })
}

fn refused(why: Wrong) -> DaemonError {
    match why {
        Wrong::Asked(words) => DaemonError::BadRequest(words),
        Wrong::Nothing(words) => DaemonError::NotFound(words),
        Wrong::Forbidden(words) => DaemonError::Forbidden(words),
        Wrong::Broken(words) => DaemonError::Internal(words),
    }
}

/// Assigned by the socket only after macOS identifies the peer.
pub(crate) const APP: &str = "xdive-app";

/// An AI that asks is known by the lasting key of its chat, and its rows carry its name.
fn asker(state: &DaemonState, client: Option<&str>) -> Option<Asker> {
    if client == Some(APP) { return None; }
    let client = client.filter(|_| is_an_ai(client)).unwrap_or("mcp_unknown");
    let key = state.chats().key_of(client).unwrap_or_else(|| client.split('#').next().unwrap_or(client).to_string());
    let name = state.chats().name_of(client).and_then(|name| happens::name_for_friends(&name)).unwrap_or_else(|| "An AI".to_string());
    Some(Asker { key, name })
}

/// The rows of the tool, read once, with the hearts the first ones have, which events nobody here sends, and which pictures nobody gives.
fn known() -> &'static Data {
    static ROWS_READ: OnceLock<Data> = OnceLock::new();
    ROWS_READ.get_or_init(|| {
        let mut data = Data::default();
        data.add_tables(serde_json::from_str(ROWS).expect("the joined rows of play-moments"));
        if let Some((id, mut pack)) = data.table("packs").and_then(|packs| packs.iter().next()).map(|(id, pack)| (id.clone(), pack.clone())) {
            pack["loved"] = happens::file()["loved"].clone();
            data.add(&json!({ "packs": { id: pack } }));
        }
        let table = |name: &str| data.table(name).into_iter().flatten().map(|(id, row)| (id.clone(), row.clone())).collect::<Map<_, _>>();
        let (quiet, missing) = (happens::not_by_themselves(&table("events")), happens::not_shown(&table("lives")));
        data.add(&json!({ "events": quiet, "lives": missing }));
        data
    })
}
