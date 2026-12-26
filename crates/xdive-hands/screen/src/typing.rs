use crate::driver::{active, mouse, put_mouse, Driver, Switches};
use crate::look::{Look, Thing, Window};
use crate::{front_of, lock, structured, windows_in, Aim, Person, Screen, See, PASSWORD};
use cua_driver_sdk::{CuaDriverSession, ToolResult};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::thread::{self, ThreadId};
use std::time::{Duration, Instant};
use xdive_hands::{Ask, Out, Work};

/// The most letters that are sent before the next look at the stop.
const LETTERS: usize = 16;
/// How long an app gets to take in a piece when nothing says that it did.
const TAKES: Duration = Duration::from_millis(60);
/// The driver reads no more of a field than this, so of a longer one the old text is not known.
const READS: usize = 4_096;
const KEPT: usize = 64;
/// How long it tries to give the owner their window back, and how long one try is.
const TIDY: Duration = Duration::from_secs(10);
const TRY: Duration = Duration::from_millis(500);
/// How long a menu stays open for a guest who asks for nothing more.
const MENU: Duration = Duration::from_secs(10);
/// How long one text can keep somebody else waiting.
const TURN: Duration = Duration::from_secs(60);
/// How often it looks again for a password box, when no field was named.
const AGAIN: Duration = Duration::from_secs(1);

/// How many pieces go to a field on a web page before it is named again. The driver goes through the whole page to find it,
/// 1 to 2.5 seconds for a small one in a busy Chrome. That also waits until the page has taken in what was sent, so this is
/// all that can still appear after a stop.
const PIECES: usize = 4;

/// What fields held before something was set in them.
#[derive(Default)]
pub(crate) struct Undo {
    count: u64,
    kept: BTreeMap<u64, Arc<Was>>,
}

struct Was {
    /// Only who set it may put it back, and the owner.
    key: String,
    look: Arc<Look>,
    thing: Thing,
    old: String,
    new: String,
}

/// How a call went.
enum Went {
    /// The driver read it back from the app.
    Seen,
    Sent,
    /// Nothing happened.
    No(String),
    /// Something may have.
    Broke(String),
}

fn went(is: &ToolResult) -> Went {
    let words = structured(is);
    let effect = words["effect"].as_str().unwrap_or_default();
    match (is.is_error, effect) {
        (false, "confirmed") => Went::Seen,
        (false, _) => Went::Sent,
        (true, "none" | "refused") => Went::No(is.text.clone()),
        (true, _) if words["status"] == "refused" || words["code"] == "background_unavailable" => Went::No(is.text.clone()),
        (true, _) => Went::Broke(is.text.clone()),
    }
}

/// What became of the rest of a text.
enum Rest {
    Set { undo: Option<u64>, seen: bool },
    /// It has to be typed. This is the field's number now, because every look gives new ones.
    Type(String),
}

/// The next piece: at most `LETTERS`, and a Tab, a new line or anything else that is a key by itself, because that can leave
/// the field or send it all.
fn piece(rest: &str) -> &str {
    let end = rest.char_indices().nth(LETTERS).map_or(rest.len(), |(at, _)| at);
    let key = rest.find(char::is_control).map_or(end, |at| at.max(1));
    &rest[..end.min(key)]
}

/// What is in a field, when all of it is known. An app says nothing about an empty one.
fn known(thing: &Thing) -> Option<&str> {
    let empty = Some("").filter(|_| thing.field && !thing.web);
    thing.value.as_deref().or(empty).filter(|value| readable(value))
}

fn readable(text: &str) -> bool {
    text.chars().count() < READS
}

fn with_undo(mut words: Value, undo: Option<u64>) -> Value {
    words["undo"] = json!(undo);
    if undo.is_none() {
        words["no_undo"] = json!("What was there or what is there now can't be read again, or is too long for that.");
    }
    words
}

/// Whoever asked must not read more into it than is known.
fn sure(seen: bool) -> Value {
    if seen { json!(true) } else { json!("sent, can't confirm") }
}

/// Where the owner was before something was done in front, and what was brought there.
pub(crate) struct Away {
    before: Option<Window>,
    /// Not always the one that was meant: some windows stay above all others.
    ours: Option<Window>,
    mouse: Option<(f64, f64)>,
    /// Where the mouse is left. Anywhere else, the owner has it.
    left: Option<[f64; 4]>,
    switches: Switches,
    /// Ours has come to the front. Until then news of the window from before can still be on its way.
    here: bool,
    /// Where the owner went since. The driver brings our window back after that when it types there, so nothing else tells.
    went: Option<Window>,
    /// A menu was left open there, and this thread waits to close it.
    waits: Option<ThreadId>,
}

/// A Mac tells which app it is, and not always which window.
fn same(a: Window, b: Window) -> bool {
    if a.1 == 0 || b.1 == 0 { a.0 == b.0 } else { a.1 == b.1 }
}

impl Away {
    /// Hears where the owner went. `given` is what was brought to the front for them just now.
    fn hear(&mut self, given: Option<Window>) -> bool {
        let mut new = false;
        for one in self.switches.next() {
            if self.ours.is_some_and(|ours| same(one, ours)) {
                self.here = true;
            } else if !given.or(self.before.filter(|_| !self.here)).is_some_and(|known| same(one, known)) {
                (self.went, new) = (Some(one), true);
            }
        }
        new
    }

    /// Ours was brought to the front, and `now` is there. False: the owner went elsewhere in just that moment. `sure`: the
    /// system itself says which window that is.
    fn arrives(&mut self, to: Window, now: Option<Window>, sure: bool) -> bool {
        self.hear(None);
        // A dialog of that app can take the keyboard from its window. Any other window there is where the owner is.
        let elsewhere = now.filter(|now| sure && now.0 != to.0);
        self.went = self.went.filter(|one| one.0 != to.0).or(elsewhere);
        if self.went.is_none() {
            self.ours = now;
        }
        self.went.is_none()
    }

    fn has_mouse(&self, mouse: Option<(f64, f64)>) -> bool {
        self.left.zip(mouse).is_some_and(|([left, top, right, bottom], (x, y))| x >= left && x <= right && y >= top && y <= bottom)
    }
}

impl Screen {
    /// In pieces, and as soon as the field shows that they land there, all the rest in one go.
    pub(crate) fn types(&self, person: &Person, action: &str, aim: Aim, front: Option<Window>, work: &Work) -> Result<Value, Out> {
        let to = aim.window.ok_or_else(|| Out::Refused("Say which window.".into()))?;
        let text = aim.args["text"].as_str().unwrap_or_default();
        let (mut done, mut all_seen, mut looked) = (0, true, Instant::now());
        let count = |done: usize| text[..done].chars().count();
        let mut args = aim.args.clone();
        let mut token = args.get("element_token").cloned();
        // In between, the keys go where they went, in the window that is still in front. Never next to a password box.
        let quick = front.is_some() && aim.thing.as_ref().is_some_and(|(look, thing)| thing.web && !look.has_password());
        // The next piece names the field again.
        let mut name = 0;
        args.extend([("pid".into(), json!(to.0)), ("window_id".into(), json!(to.1))]);
        // Spelled as it is. Otherwise the driver drops what looks like the end of an AI's message.
        let takes = self.can.iter().find(|can| can.name == action).map(|can| &can.takes["properties"]);
        if takes.is_some_and(|takes| takes.get("literal").is_some()) {
            args.insert("literal".into(), json!(true));
        }
        let elsewhere = |done: usize| Err(Out::Failed(format!("Another window came to the front, so it stopped after {} letters.", count(done))));
        while done < text.len() {
            if self.is_elsewhere(person, front, work)? {
                return elsewhere(done);
            }
            if aim.thing.is_none() && looked.elapsed() > AGAIN {
                if self.look(person, to.0, to.1, None, work)?.has_password() {
                    return Err(Out::Failed(format!("A password box came up, so it stopped after {} letters.", count(done))));
                }
                looked = Instant::now();
            }
            if self.line.is_held(TURN) {
                return Err(Out::Failed(format!("Somebody else waits, and this took a minute, so it stopped after {} letters. Ask again with the rest.", count(done))));
            }
            let next = piece(&text[done..]);
            args.insert("text".into(), json!(next));
            match token.clone().filter(|_| !quick || name == 0) {
                Some(token) => drop(args.insert("element_token".into(), token)),
                None => drop(args.remove("element_token")),
            }
            match went(&work.step(|| self.call(person, action, Value::Object(args.clone()), work))?) {
                Went::Seen => {}
                Went::Sent => {
                    all_seen = false;
                    self.driver.pause(TAKES, work)?;
                }
                // A part of this piece can have landed.
                Went::No(_) | Went::Broke(_) if self.is_elsewhere(person, front, work)? => return elsewhere(done),
                Went::No(why) if done == 0 => return Err(Out::Refused(why)),
                Went::No(why) | Went::Broke(why) => return Err(Out::Failed(format!("After {} letters: {why}", count(done)))),
            }
            // A click that chose the field is needed once.
            ["x", "y"].iter().for_each(|spot| drop(args.remove(*spot)));
            name = if next.contains(char::is_control) { 0 } else { (name + 1) % PIECES };
            let first = done == 0;
            done += next.len();
            if let Some((look, thing)) = aim.thing.as_ref().filter(|_| first && text[done..].chars().count() > LETTERS) {
                match self.rest_at_once(person, look, thing, next, &text[done..], front, work)? {
                    Rest::Set { undo, seen } => return Ok(with_undo(json!({"letters": count(text.len()), "in_the_field": sure(seen)}), undo)),
                    Rest::Type(is) => token = Some(json!(is)),
                }
            }
        }
        Ok(json!({"letters": count(done), "in_the_field": sure(all_seen)}))
    }

    /// The first piece landed at the end of a field that can be read whole, so the rest can be set behind it.
    #[allow(clippy::too_many_arguments)]
    fn rest_at_once(&self, person: &Person, look: &Arc<Look>, thing: &Thing, first: &str, rest: &str, front: Option<Window>, work: &Work) -> Result<Rest, Out> {
        // A web page can show a value that its own program never heard of.
        if thing.web {
            return Ok(Rest::Type(thing.token.clone()));
        }
        let now = Arc::new(self.look(person, look.pid, look.window, None, work)?);
        let is = now.same(look, thing).filter(|is| !is.password);
        let is = is.ok_or_else(|| Out::Failed(format!("The field can't be found again, so it stopped after {} letters.", first.chars().count())))?;
        let Some((value, old)) = known(is).and_then(|value| Some((value, value.strip_suffix(first)?))) else { return Ok(Rest::Type(is.token.clone())) };
        if self.is_elsewhere(person, front, work)? {
            // The next piece says so.
            return Ok(Rest::Type(is.token.clone()));
        }
        let (old, new) = (old.to_owned(), format!("{value}{rest}"));
        let args = Map::from_iter([("pid".into(), json!(now.pid)), ("element_token".into(), json!(is.token)), ("value".into(), json!(new))]);
        let how = went(&work.step(|| self.call(person, "set_value", Value::Object(args), work))?);
        match how {
            Went::Seen | Went::Sent => Ok(Rest::Set { undo: self.keep(person, &now, is, old, new), seen: matches!(how, Went::Seen) }),
            Went::No(_) => Ok(Rest::Type(is.token.clone())),
            Went::Broke(why) => Err(Out::Failed(why)),
        }
    }

    pub(crate) fn sets(&self, person: &Person, look: &Arc<Look>, thing: &Thing, new: &str, args: Map<String, Value>, work: &Work) -> Result<Value, Out> {
        let is = work.step(|| self.call(person, "set_value", Value::Object(args), work))?;
        let words = self.answer(is, person, See::default(), work)?;
        Ok(with_undo(words, known(thing).and_then(|old| self.keep(person, look, thing, old.into(), new.into()))))
    }

    /// Nothing is kept for a text that can't be read again: nobody could say whether the owner changed it since.
    fn keep(&self, person: &Person, look: &Arc<Look>, thing: &Thing, old: String, new: String) -> Option<u64> {
        if !readable(&new) {
            return None;
        }
        let mut undo = lock(&self.undo);
        undo.count += 1;
        let number = undo.count;
        undo.kept.insert(number, Arc::new(Was { key: person.key.clone(), look: look.clone(), thing: thing.clone(), old, new }));
        while undo.kept.len() > KEPT {
            undo.kept.pop_first();
        }
        Some(number)
    }

    fn was(&self, person: &Person, ask: &Ask) -> Result<Arc<Was>, Out> {
        let was = ask.body["text"].as_u64().and_then(|number| lock(&self.undo).kept.get(&number).cloned());
        let was = was.filter(|was| person.key.is_empty() || was.key == person.key);
        was.ok_or_else(|| Out::Refused("Nothing of yours is kept under that number.".into()))
    }

    pub(crate) fn aim_back(&self, person: &Person, ask: &Ask, work: &Work) -> Result<Aim, Out> {
        let was = self.was(person, ask)?;
        let now = Arc::new(self.look(person, was.look.pid, was.look.window, None, work)?);
        let is = now.same(&was.look, &was.thing).cloned().ok_or_else(|| Out::Refused("That field is not there any more.".into()))?;
        if is.password || now.shown {
            return Err(Out::Refused(PASSWORD.into()));
        }
        if is.value.as_deref().unwrap_or_default() != was.new {
            return Err(Out::Refused("The field was changed since, so nothing was put back.".into()));
        }
        let touches = json!({"does": ask.action, "app": now.app, "window": now.title, "thing": now.say(&is)});
        Ok(Aim { touches, pid: Some(now.pid), thing: Some((now, is)), ..Aim::default() })
    }

    pub(crate) fn put_back(&self, person: &Person, ask: &Ask, aim: &Aim, work: &Work) -> Result<Value, Out> {
        let was = self.was(person, ask)?;
        let Some((look, thing)) = &aim.thing else { return Err(Out::Refused("That field is not there any more.".into())) };
        let args = Map::from_iter([("pid".into(), json!(look.pid)), ("element_token".into(), json!(thing.token)), ("value".into(), json!(was.old))]);
        let is = work.step(|| self.call(person, "set_value", Value::Object(args), work))?;
        let words = self.answer(is, person, See::default(), work)?;
        if let Some(number) = ask.body["text"].as_u64() {
            lock(&self.undo).kept.remove(&number);
        }
        Ok(words)
    }

    /// What works in front goes to the window in front. It is brought there once, and not again for every piece of a text.
    /// Gives the one that has the keyboard then.
    pub(crate) fn raise(&self, person: &Person, to: Window, left: Option<[f64; 4]>, work: &Work) -> Result<Option<Window>, Out> {
        let switches = Switches::new();
        let windows = self.windows(person, work)?;
        let (now, here) = (front_of(&windows), mouse());
        // From a menu that is still open. When they went elsewhere and came back since, they chose this window themselves.
        let kept = lock(&self.away).take().and_then(|mut away| (away.ours == now && !away.hear(None) && away.went.is_none()).then_some(Away { waits: None, ..away }));
        let mut away = kept.unwrap_or(Away { before: now, ours: now, mouse: here, left, switches, here: now == Some(to), went: None, waits: None });
        // Where the owner had it, unless they moved it since.
        if away.has_mouse(here) {
            away.left = left.or(away.left);
        } else {
            (away.mouse, away.left) = (here, left);
        }
        let there = now == Some(to) || !windows.iter().filter_map(crate::at).any(|one| one == to);
        away.ours = if there { now } else { Some(to) };
        *lock(&self.away) = Some(away);
        if there {
            return Ok(now);
        }
        let is = work.step(|| self.call(person, "bring_to_front", json!({"pid": to.0, "window_id": to.1}), work))?;
        if is.is_error {
            return Err(Out::Failed(is.text));
        }
        let now = self.front(person, work)?;
        if lock(&self.away).as_mut().is_some_and(|away| !away.arrives(to, now, active().is_some())) {
            return Err(Out::Refused("The owner went to another window just now, so nothing was done.".into()));
        }
        Ok(now)
    }

    /// Whether the owner took the keyboard elsewhere since our window came to the front, even when it is back there.
    pub(crate) fn owner_went(&self) -> bool {
        lock(&self.away).as_mut().is_some_and(|away| away.hear(None) || away.went.is_some())
    }

    fn is_elsewhere(&self, person: &Person, front: Option<Window>, work: &Work) -> Result<bool, Out> {
        Ok(front.is_some() && (self.front(person, work)? != front || self.owner_went()))
    }

    pub(crate) fn menu_is_open(&self, person: &Person, of: Window, work: &Work) -> bool {
        self.call(person, "get_window_state", menu_look(of), work).is_ok_and(|is| has_menu(&is))
    }

    /// The owner gets everything back now.
    pub(crate) fn give_back(&self, person: &Person) {
        // Kept locked until it is over, so nobody takes a window that is on its way back for the owner's.
        let mut held = lock(&self.away);
        if let (Some(away), Ok(session)) = (held.take(), self.session(person)) {
            away.back(&self.driver, &session);
        }
    }

    /// A menu that was opened stays, so that something in it can be pressed. The owner gets everything back when that guest
    /// is stopped, when their yes ends, or when they ask for nothing more. The door knows of this work for as long as it is
    /// kept here, and calls `stop` when it is over.
    pub(crate) fn leaves_open(&self, person: &Arc<Person>, work: &Arc<Work>) {
        let (driver, away, theirs, work) = (self.driver.clone(), self.away.clone(), person.clone(), work.clone());
        let waits = move || {
            let _here = driver.here();
            loop {
                let (session, last) = lock(&theirs.session).clone();
                let left = MENU.saturating_sub(last.elapsed());
                {
                    let mut held = lock(&away);
                    // Something else was done in front since, and that took it over.
                    if held.as_ref().is_none_or(|away| away.waits != Some(thread::current().id())) {
                        return;
                    }
                    if work.over() || left.is_zero() {
                        return held.take().into_iter().for_each(|away| away.back(&driver, &session));
                    }
                }
                thread::park_timeout(left);
            }
        };
        let mut held = lock(&self.away);
        let thread = thread::Builder::new().name("xdive-open-menu".into()).spawn(waits);
        if let (Ok(thread), Some(away)) = (&thread, held.as_mut()) {
            away.waits = Some(thread.thread().id());
        }
        drop(held);
        if thread.is_err() {
            self.give_back(person);
        }
    }
}

impl Away {
    /// The owner gets their window and their mouse back, also after a stop: the window where they went by themselves, or the
    /// one from before. The driver can still be busy with the call that was dropped, so this tries for a while.
    fn back(mut self, driver: &Driver, session: &CuaDriverSession) {
        let left = mouse();
        let mouse_is_ours = self.has_mouse(left) && left != self.mouse;
        self.hear(None);
        let (since, mut given) = (Instant::now(), None);
        // An open menu gets the owner's keys, whichever window is in front.
        while let Some((pid, window)) = self.ours.filter(|_| self.waits.is_some() && self.went.is_none() && since.elapsed() < TIDY) {
            let Some(is) = driver.tidy(session, "get_window_state", menu_look((pid, window)), TRY) else { continue };
            if !has_menu(&is) {
                break;
            }
            driver.tidy(session, "press_key", json!({"pid": pid, "window_id": window, "key": "escape", "delivery_mode": "foreground"}), TRY);
            self.hear(None);
        }
        if !mouse_is_ours && self.went.is_none() && (self.before.is_none() || self.before == self.ours) {
            return;
        }
        while since.elapsed() < TIDY {
            let Some(is) = driver.tidy(session, "list_windows", json!({}), TRY) else { continue };
            let windows = windows_in(&is);
            self.hear(given);
            let there = |one: Window| windows.iter().filter(|of| crate::at(of).is_some_and(|of| same(of, one))).max_by_key(|of| of["z_index"].as_i64()).and_then(crate::at);
            let Some(to) = self.went.and_then(there).or(self.before.and_then(there)) else { return };
            if front_of(&windows).is_some_and(|now| now != to && ![self.ours, given].contains(&Some(now))) {
                break;
            }
            given = Some(to);
            let back = driver.tidy(session, "bring_to_front", json!({"pid": to.0, "window_id": to.1}), TRY);
            // They can have gone elsewhere in just that moment. Then it is brought back there.
            if back.is_some() && !self.hear(given) {
                break;
            }
        }
        // Only now nothing of that call can move it any more, or let go of a button at the wrong place.
        if let Some(there) = self.mouse.filter(|_| mouse_is_ours && mouse() == left) {
            put_mouse(there);
        }
    }
}

/// With a tiny picture, which changes nothing of what the driver remembers.
fn menu_look((pid, window): Window) -> Value {
    json!({"pid": pid, "window_id": window, "include_accessibility_tree": false, "display_only": true, "max_image_dimension": 16})
}

fn has_menu(is: &ToolResult) -> bool {
    structured(is)["popups"].is_array()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_mouse_goes_back_only_from_where_it_was_left() {
        let mut away = Away { before: None, ours: None, mouse: Some((900.0, 5.0)), left: Some([10.0, 10.0, 30.0, 30.0]), switches: Switches::new(), here: false, went: None, waits: None };
        assert!(away.has_mouse(Some((20.0, 20.0))));
        assert!(!away.has_mouse(Some((20.0, 300.0))) && !away.has_mouse(None));
        away.left = None;
        assert!(!away.has_mouse(Some((20.0, 20.0))));
    }

    #[test]
    fn a_switch_is_heard_also_when_it_is_over() {
        use cua_driver_core::desktop_state::{desktop, Event, Window as Of};
        let (own, ours, other) = (Of { pid: 1, id: 10 }, Of { pid: 2, id: 20 }, Of { pid: 3, id: 30 });
        let got = |all: &[Of]| all.iter().for_each(|one| desktop().publish(Event::Focus(*one)));
        let mut away = Away { before: Some((1, 10)), ours: Some((2, 20)), mouse: None, left: None, switches: Switches::new(), here: false, went: None, waits: None };
        // They click while ours is brought to the front, and the driver's next try takes that back.
        got(&[ours, other, ours]);
        assert!(!away.arrives((2, 20), Some((3, 30)), true));
        assert_eq!((away.ours, away.went), (Some((2, 20)), Some((3, 30))));
        // The same before anybody was told of it. A dialog of the same app is ours.
        away.went = None;
        assert!(!away.arrives((2, 20), Some((3, 30)), true) && away.went == Some((3, 30)));
        away.went = None;
        got(&[Of { pid: 2, id: 21 }]);
        assert!(away.arrives((2, 20), Some((2, 21)), true) && away.ours == Some((2, 21)));
        (away.ours, away.here) = (Some((2, 20)), false);
        // Late news of the window from before, no window at all in between, and a Mac that only names the app.
        got(&[own, Of::default(), ours, Of { pid: 2, id: 0 }]);
        assert!(!away.hear(None) && away.went.is_none());
        got(&[other, ours]);
        assert!(away.hear(None) && away.went == Some((3, 30)));
        // Back where they were before is elsewhere too.
        got(&[own, ours]);
        assert!(away.hear(None) && away.went == Some((1, 10)));
        // What was given back to them is no news, but where they went just before it is.
        got(&[own]);
        assert!(!away.hear(Some((1, 10))));
        got(&[other, own]);
        assert!(away.hear(Some((1, 10))) && away.went == Some((3, 30)));
        // So many changes that nobody knows any more which.
        (0..200).for_each(|_| desktop().publish(Event::WindowList));
        assert!(!away.hear(None));
        got(&[other]);
        (0..200).for_each(|_| desktop().publish(Event::WindowList));
        assert!(away.hear(None) && away.went == Some((0, 0)));
    }

    #[test]
    fn a_piece_is_never_long_and_nothing_is_lost() {
        let text = "Hello, wörld! 👋🏽 One\ntwo\n\nsam\tpart\u{1b}\r\nand a line that is much longer than one piece";
        let (mut rest, mut all) = (text, String::new());
        while !rest.is_empty() {
            let next = piece(rest);
            assert!(!next.is_empty() && next.chars().count() <= LETTERS);
            // Any of these can leave the field, so what comes after it goes by itself, to the field by its name.
            assert!(next.chars().count() == 1 || !next.contains(char::is_control), "{next:?}");
            all.push_str(next);
            rest = &rest[next.len()..];
        }
        assert_eq!(all, text);
    }
}
