//! Sees, presses and types on this computer, behind xDive's door. The hands are Cua's driver, unchanged.
//!
//! What can be done is what the driver says it can do. What is refused, and what the owner is asked about first, are
//! rows in `read-data/screen.json`.

mod driver;
mod line;
mod look;
mod rows;
mod typing;

use base64::{engine::general_purpose::STANDARD, Engine};
use cua_driver_sdk::{CuaDriverSession, ToolResult};
use driver::Driver;
use line::Line;
use look::{blank_passwords, number, paint_over, part, steady, window_of, Look, Passwords, Thing, Window};
use rows::{misfit, Rows};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};
use typing::{Away, Undo};
use xdive_hands::{Ask, Can, Hand, Left, Out, Touches, Work, PIECE};

pub use line::Place;

/// The driver forgets a session after five quiet minutes, so a new one is made a little sooner.
const QUIET: Duration = Duration::from_secs(240);
/// How long a busy app gets to tell what is in its window. By itself the driver gives up after one second, and what it
/// has by then looks like a window where things are gone.
const READ: u64 = 15_000;
/// What a person looked at last, so that a press can be compared with it. As many again are kept for asks that wait for
/// the owner, and more of those as long as there are no more things in them than this.
const LOOKS: usize = 16;
const KEPT: usize = 50_000;
/// So long after their last ask they are remembered.
const HOUR: Duration = Duration::from_secs(3_600);
/// The most things of a window that are read.
const THINGS: u64 = 5_000;

fn lock<T>(of: &Mutex<T>) -> MutexGuard<'_, T> {
    of.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct Screen {
    driver: Arc<Driver>,
    rows: Rows,
    can: Vec<Can>,
    /// Actions that only look, so they wait for nobody.
    looks: BTreeSet<String>,
    line: Line,
    people: Mutex<BTreeMap<String, Arc<Person>>>,
    undo: Mutex<Undo>,
    passwords: Mutex<Passwords>,
    done: Mutex<Done>,
    away: Arc<Mutex<Option<Away>>>,
}

/// How many things were done here, looks not counted: by a friend and those they brought, and in an app by anybody.
#[derive(Default)]
struct Done {
    by: BTreeMap<String, u64>,
    inside: BTreeMap<i64, u64>,
}

impl Done {
    fn before(&self, friend: &str, app: Option<i64>) -> u64 {
        self.by.get(friend).unwrap_or(&0) + app.and_then(|app| self.inside.get(&app)).unwrap_or(&0)
    }

    fn one_more(&mut self, friend: &str, app: Option<i64>) {
        *self.by.entry(friend.into()).or_default() += 1;
        app.into_iter().for_each(|app| *self.inside.entry(app).or_default() += 1);
    }
}

/// One session of the driver for each person, whatever page they ask from.
struct Person {
    key: String,
    session: Mutex<(Arc<CuaDriverSession>, Instant)>,
    /// The newest last, and whether an ask that waits for the owner needs it.
    looks: Mutex<VecDeque<(Arc<Look>, bool)>>,
}

impl Person {
    fn remember(&self, look: Arc<Look>, needed: bool) {
        let mut looks = lock(&self.looks);
        match looks.iter_mut().find(|(one, _)| Arc::ptr_eq(one, &look)) {
            Some(one) => one.1 |= needed,
            None => looks.push_back((look, needed)),
        }
        let of = |looks: &VecDeque<(Arc<Look>, bool)>| {
            let kept = looks.iter().filter(|one| one.1 == needed);
            (kept.clone().count(), kept.map(|(look, _)| look.things.len()).sum::<usize>())
        };
        while matches!(of(&looks), (count, things) if count > LOOKS && (!needed || things > KEPT)) {
            let oldest = looks.iter().position(|one| one.1 == needed);
            looks.remove(oldest.expect("it was counted just now"));
        }
    }

    /// The newest look that this is true of.
    fn saw(&self, is: impl Fn(&Look) -> bool) -> Option<Arc<Look>> {
        lock(&self.looks).iter().rev().find(|(look, _)| is(look)).map(|(look, _)| look.clone())
    }
}

/// What an ask comes down to, found out right now.
#[derive(Default)]
struct Aim {
    /// For the owner's rules. The same words again right before it is done, or it is refused.
    touches: Value,
    args: Map<String, Value>,
    window: Option<Window>,
    /// The app it is done in, where that is known.
    pid: Option<i64>,
    /// The field or button it names, and how it was seen.
    thing: Option<(Arc<Look>, Thing)>,
    /// What the guest saw, which this was compared with.
    seen: Option<Arc<Look>>,
    /// The part of the screen where it leaves the mouse, when it moves it.
    mouse: Option<[f64; 4]>,
}

/// How a guest asked to see something.
#[derive(Default)]
struct See {
    /// Of which app. None: it can be all of the screen.
    of: Option<i64>,
    /// A password's letters could be read right before.
    shown: bool,
    /// Where the password boxes were right before, each with its window and with where that was.
    boxes: Vec<(Window, [f64; 4], [f64; 4])>,
    /// The window it zooms in on, where that was, and the part of the screen it shows.
    zoom: Option<(Window, [f64; 4], [f64; 4])>,
    query: Option<String>,
    most: Option<usize>,
}

impl Screen {
    /// Fails where the driver can't start, such as on Windows with nobody signed in.
    pub fn open() -> Result<Self, String> {
        let (driver, rows) = (Arc::new(Driver::new()?), Rows::new());
        let tools = driver.tools()?;
        let mut can: Vec<_> = tools.iter().filter_map(|tool| rows.offer(tool)).collect();
        let looks = tools.iter().filter(|tool| tool["annotations"]["readOnlyHint"] == true).filter_map(|tool| tool["name"].as_str());
        let looks = looks.map(str::to_owned).collect();
        can.extend(rows.own.clone());
        Ok(Self { driver, rows, can, looks, line: Line::default(), people: Mutex::default(), undo: Mutex::default(), passwords: Mutex::default(), done: Mutex::default(), away: Arc::default() })
    }

    /// Who has the hands now, and who waits for them, in the order they get them.
    pub fn line(&self) -> Vec<Place> {
        self.line.see()
    }

    fn person(&self, work: &Work) -> Result<Arc<Person>, Out> {
        let key = work.from.as_ref().map_or("", |guest| &guest.key);
        let mut people = lock(&self.people);
        people.retain(|_, person| Arc::strong_count(person) > 1 || lock(&person.session).1.elapsed() < HOUR);
        if let Some(person) = people.get(key) {
            return Ok(person.clone());
        }
        let person = Arc::new(Person { key: key.into(), session: Mutex::new((self.driver.session()?, Instant::now())), looks: Mutex::default() });
        people.insert(key.into(), person.clone());
        Ok(person)
    }

    fn session(&self, person: &Person) -> Result<Arc<CuaDriverSession>, Out> {
        let mut session = lock(&person.session);
        if session.1.elapsed() > QUIET {
            session.0 = self.driver.session()?;
        }
        session.1 = Instant::now();
        Ok(session.0.clone())
    }

    fn call(&self, person: &Person, action: &str, args: Value, work: &Work) -> Result<ToolResult, Out> {
        let is = self.driver.call(&*self.session(person)?, action, args, work);
        lock(&person.session).1 = Instant::now();
        is
    }

    /// Reads the whole window, to know what is there right now. `like` is how big the picture was that a spot is in: on
    /// Linux and Windows the driver forgets a picture when it reads without one, so it then takes one just as big.
    fn look(&self, person: &Person, pid: i64, window: u64, like: Option<(u64, u64)>, work: &Work) -> Result<Look, Out> {
        let mut args = json!({"pid": pid, "window_id": window, "include_screenshot": like.is_some(), "tree_format": "elements", "max_elements": THINGS, "timeout_ms": READ});
        if let Some((wide, high)) = like {
            args["max_image_dimension"] = json!(wide.max(high));
        }
        let is = self.call(person, "get_window_state", args, work)?;
        let look = Look::read(&self.words(person, &is, work)?, &self.rows).filter(|look| !is.is_error && look.at() == (pid, window));
        let mut look = look.ok_or_else(|| Out::Refused(format!("That window can't be read: {}", is.text)))?;
        lock(&self.passwords).mark(&mut look);
        Ok(look)
    }

    /// The driver's words. What it leaves out about the window itself comes from the list of windows, such as on a Mac,
    /// where only a picture comes with the place of the window.
    fn words(&self, person: &Person, is: &ToolResult, work: &Work) -> Result<Value, Out> {
        let mut words = structured(is);
        let (pid, window) = (words["pid"].as_i64(), number(&words["window_id"]));
        let missing: Vec<_> = [("app_name", "app_name"), ("window_title", "title"), ("window_bounds", "bounds")].into_iter().filter(|(name, _)| words[*name].is_null()).collect();
        if words["elements"].is_array() && !missing.is_empty() {
            let windows = self.windows(person, work)?;
            let one = windows.iter().find(|one| one["pid"].as_i64() == pid && number(&one["window_id"]) == window);
            missing.into_iter().for_each(|(name, of)| words[name] = one.map_or(Value::Null, |one| one[of].clone()));
        }
        Ok(words)
    }

    /// Where the password boxes are right now, in this app or anywhere, or nothing when the letters of one can be seen. A
    /// window that can't be read counts as one where they can.
    fn password_boxes(&self, person: &Person, of: Option<i64>, work: &Work) -> Result<Option<Vec<(Window, [f64; 4], [f64; 4])>>, Out> {
        let (seen, mut boxes) = (lock(&self.passwords).windows(of), Vec::new());
        if seen.is_empty() {
            return Ok(Some(boxes));
        }
        let there: BTreeSet<_> = self.windows(person, work)?.iter().filter_map(at).collect();
        for window in seen {
            // With a picture as big as theirs, or the driver would forget it, and there would be nothing to zoom in on.
            let like = person.saw(|look| look.at() == window && look.picture.is_some()).and_then(|look| look.picture);
            if !there.contains(&window) {
                lock(&self.passwords).forget(window);
                continue;
            }
            let look = self.look(person, window.0, window.1, like, work);
            work.go_on()?;
            match look {
                Ok(look) if !look.shown => boxes.extend(look.boxes()),
                _ => return Ok(None),
            }
        }
        Ok(Some(boxes))
    }

    fn windows(&self, person: &Person, work: &Work) -> Result<Vec<Value>, Out> {
        Ok(windows_in(&self.call(person, "list_windows", json!({}), work)?))
    }

    /// The names of an app and its window. Empty when the system lists neither, as with an open menu.
    fn window(&self, person: &Person, pid: Option<i64>, window: Option<u64>, work: &Work) -> Result<(String, String), Out> {
        let windows = self.windows(person, work)?;
        let is = |one: &&Value| pid.is_none_or(|pid| one["pid"] == pid) && window.is_none_or(|window| number(&one["window_id"]) == Some(window));
        let name = |one: Option<&Value>, of: &str| one.and_then(|one| one[of].as_str()).unwrap_or_default().to_owned();
        let app = windows.iter().find(is).or_else(|| windows.iter().find(|one| pid.is_some() && one["pid"].as_i64() == pid));
        Ok((name(app, "app_name"), name(windows.iter().find(is).filter(|_| window.is_some()), "title")))
    }

    /// The app the system lists under this name.
    fn app(&self, person: &Person, args: &Map<String, Value>, work: &Work) -> Result<Value, Out> {
        let apps = structured(&self.call(person, "list_apps", json!({}), work)?);
        let by: Vec<_> = ["name", "bundle_id"].into_iter().filter(|by| args.contains_key(*by)).collect();
        let is = |app: &&Value| !by.is_empty() && app["launch_path"].is_string() && by.iter().all(|by| args[*by] == app[*by]);
        let app = apps["apps"].as_array().into_iter().flatten().find(is).cloned();
        app.ok_or_else(|| Out::Refused("No app here is called that. Take a name that list_apps shows.".into()))
    }

    /// The window that has the keyboard.
    fn front(&self, person: &Person, work: &Work) -> Result<Option<Window>, Out> {
        Ok(front_of(&self.windows(person, work)?))
    }

    /// Only what is offered goes to the driver, spelled as it is offered, so nothing reaches it that nobody looked at here.
    fn asked<'a>(&self, ask: &'a Ask) -> Result<&'a Map<String, Value>, Out> {
        let body = ask.body.as_object().ok_or_else(|| Out::Refused("This takes a JSON object.".into()))?;
        let can = self.can.iter().find(|can| can.name == ask.action);
        let takes = can.and_then(|can| can.takes["properties"].as_object()).ok_or_else(|| Out::Refused("That is not offered.".into()))?;
        for (name, value) in body {
            let Some(takes) = takes.get(name) else { return Err(Out::Refused(format!("\"{}\" takes no \"{name}\" here.", ask.action))) };
            // The driver writes the number of a window as text when it is a long one.
            let wants = misfit(value, takes).filter(|_| name != "window_id" || number(value).is_none());
            if let Some(wants) = wants {
                return Err(Out::Refused(format!("\"{name}\" can't be {value} here. It has to be {wants}.")));
            }
        }
        self.rows.no_such_key(std::env::consts::OS, body).map_or(Ok(body), |why| Err(Out::Refused(why)))
    }

    /// What this ask will really touch, by the names a person sees.
    fn aim(&self, person: &Person, ask: &Ask, work: &Work) -> Result<Aim, Out> {
        let refuse = |why: &str| Err(Out::Refused(why.into()));
        let mut args = self.asked(ask)?.clone();
        let mut touches = json!({"does": ask.action});
        // What the app itself can do with a thing, such as "Delete" on a Mac.
        if let Some(action) = args.get("action") {
            touches["action"] = action.clone();
        }
        if self.rows.own.iter().any(|own| own.name == ask.action) {
            return self.aim_back(person, ask, work);
        }
        if self.rows.opens_an_app(&ask.action) {
            let app = self.app(person, &args, work)?;
            touches["app"] = app["name"].clone();
            // Elsewhere the driver tries a name as a command first. This is what the system itself starts for that app.
            if !cfg!(target_os = "macos") {
                args.retain(|name, _| name != "name" && name != "bundle_id");
                args.insert("launch_path".into(), app["launch_path"].clone());
            }
            return Ok(Aim { touches, args, ..Aim::default() });
        }
        let (mut pid, mut window) = window_of(&args);
        let token = args.get("element_token").and_then(Value::as_str).map(str::to_owned);
        let mut then = None;
        if let Some(token) = &token {
            let Some(look) = person.saw(|look| look.by_token(token).is_some()) else { return refuse("Nobody here has seen that thing lately. Look at the window again.") };
            if pid.is_some_and(|pid| pid != look.pid) || window.is_some_and(|window| window != look.window) {
                return refuse("That thing is in another window.");
            }
            (pid, window) = (Some(look.pid), Some(look.window));
            then = Some(look);
        }
        if self.looks.contains(&ask.action) {
            if pid.is_some() || window.is_some() {
                let (app, title) = self.window(person, pid, window, work)?;
                (touches["app"], touches["window"]) = (json!(app), json!(title));
            }
            return Ok(Aim { touches, args, ..Aim::default() });
        }
        let (sends_keys, front) = (self.rows.sends_keys(&args), in_front(&args));
        let spots = self.rows.spots(&ask.action, &args);
        let (Some(pid), Some(window)) = (pid, window) else {
            let half = pid.is_some() != window.is_some() && !self.rows.while_shown(&ask.action, &args) && !self.rows.asks(&ask.action);
            if sends_keys || !spots.is_empty() || half {
                return refuse("Say which window: give the pid and window_id that list_windows shows.");
            }
            if pid.is_some() || window.is_some() {
                touches["app"] = json!(self.window(person, pid, window, work)?.0);
            }
            if touches["app"] == "" && self.rows.asks(&ask.action) {
                touches["program"] = self.program(person, pid, work)?;
            }
            return Ok(Aim { touches, args, pid, ..Aim::default() });
        };
        // Only a look with a picture says which of its pixels is where.
        let seen = Some(()).filter(|_| !spots.is_empty()).and_then(|_| person.saw(|look| look.picture.is_some() && look.at() == (pid, window)));
        if seen.is_none() && !spots.is_empty() {
            return refuse("Look at the window first. A spot is a place in its picture.");
        }
        let now = Arc::new(self.look(person, pid, window, seen.as_ref().and_then(|seen| seen.picture), work)?);
        if self.rows.system_box(&now.app) {
            return refuse("That is one of this computer's own permission or sign-in boxes. Only the owner answers those.");
        }
        if now.shown && !self.rows.while_shown(&ask.action, &args) {
            return refuse("A password can be read in that window right now. Until it is hidden, press things there by their element_token only.");
        }
        (touches["app"], touches["window"]) = (json!(now.app), json!(now.title));
        if let Some(name) = self.rows.menu(&args) {
            touches["thing"] = json!({"name": name, "kind": "menu"});
        }
        let mut thing = None;
        if let (Some(then), Some(token)) = (&then, &token) {
            let is = then.by_token(token).and_then(|was| now.same(then, was));
            let Some(is) = is else {
                return refuse(if !now.cut { "That changed since you looked. Look at the window again." } else { "That window can't be read whole right now, so nobody can say whether it is still the same. Try again." });
            };
            args.insert("element_token".into(), json!(is.token));
            if is.password {
                return refuse(PASSWORD);
            }
            // In front the driver presses the middle of it with the mouse.
            let mouse = front && !sends_keys;
            touches["thing"] = if mouse { now.say_pressed(is, None) } else { now.say(is) };
            if mouse && now.is_covered(None, Some(is)) {
                touches["spot_not_known"] = json!(true);
            }
            thing = Some((now.clone(), is.clone()));
        }
        if args.contains_key("text") && thing.is_none() && spots.is_empty() && !front {
            // The driver would look for any field of that app, also in another window.
            return refuse("Name the field with its element_token, or give a spot in it, or type with delivery_mode foreground.");
        }
        let mut pressed = Vec::new();
        for [x, y, called] in spots {
            let (Some(at_x), Some(at_y)) = (args.get(x).and_then(Value::as_f64), args.get(y).and_then(Value::as_f64)) else {
                return refuse("A spot has an x and a y.");
            };
            let Some(seen) = seen.as_ref().filter(|seen| seen.picture == now.picture) else {
                return refuse("The window has another size since you looked. Look at it again.");
            };
            // What is there is told, and it has to be what the guest saw there.
            touches[called] = match (seen.under(at_x, at_y), now.under(at_x, at_y)) {
                // Nothing there has a name, such as in a drawing.
                (None, None) => Value::Null,
                (Some(was), Some(is)) if now.same(seen, was).is_some_and(|same| same.index == is.index) => {
                    if is.password {
                        return refuse(PASSWORD);
                    }
                    if args.get("text").and_then(Value::as_str).is_some_and(|text| text.contains(|one: char| one.is_control() && one != '\n')) {
                        return refuse("A Tab or another such key leaves the field at that spot. Name the field with its element_token.");
                    }
                    now.say_pressed(is, Some([at_x, at_y]))
                }
                _ => return refuse("What was at that spot changed since you looked. Look at the window again."),
            };
            if seen.cut || now.cut || now.is_covered(Some([at_x, at_y]), now.under(at_x, at_y)) {
                touches["spot_not_known"] = json!(true);
            }
            pressed.push([at_x, at_y]);
            touches[format!("{called}_at")] = json!([at_x, at_y]);
        }
        if sends_keys {
            match &thing {
                Some(_) => {}
                None if now.has_password() => return refuse("There is a password box in that window. Name the field that gets the keys."),
                // Nobody can say whether a password box gets the keys. The owner's rules may want to know.
                None if !now.whole() => touches["not_all_seen"] = json!(true),
                None => {}
            }
        }
        // Typing itself doesn't move the mouse.
        let mouse = if sends_keys && pressed.is_empty() { None } else { now.around(&pressed, thing.as_ref().map(|(_, thing)| thing)) };
        Ok(Aim { touches, args, window: Some((pid, window)), pid: Some(pid), thing, seen: then.or(seen), mouse })
    }

    /// What a program without a window is called.
    fn program(&self, person: &Person, pid: Option<i64>, work: &Work) -> Result<Value, Out> {
        let apps = structured(&self.call(person, "list_apps", json!({}), work)?);
        let is = |app: &&Value| pid.is_some() && app["pid"].as_i64() == pid;
        let name = apps["apps"].as_array().into_iter().flatten().find(is).map(|app| app["name"].clone());
        // Linux also says it of those that are no app.
        let own = || Some(json!(std::fs::read_to_string(format!("/proc/{}/comm", pid?)).ok()?.trim()));
        Ok(name.or_else(own).unwrap_or_default())
    }

    /// Something the owner is asked about also says how much their friend has done here so far, and anybody in that app. So
    /// their yes ends with whatever else that friend does, and with whatever somebody else changes there.
    fn told(&self, ask: &Ask, aim: &Aim, work: &Work) -> Touches {
        let (ask_first, mut what) = (self.rows.ask_first(ask, &aim.touches), aim.touches.clone());
        if ask_first.is_some() {
            // The door compares every word when it is asked again, and by then a title can have counted on.
            if let Some(title) = aim.touches["window"].as_str() {
                what["window"] = json!(steady(title));
            }
            what["done_before"] = json!(lock(&self.done).before(friend(work), aim.pid));
        }
        Touches { what, ask_first }
    }

    /// Whatever a guest wants to see of a window, all of it is read, and they get their part afterwards.
    fn sees(&self, person: &Person, ask: &Ask, work: &Work) -> Result<Value, Out> {
        let mut args = self.asked(ask)?.clone();
        let (pid, window) = window_of(&args);
        let mut see = See { of: pid, ..See::default() };
        if ask.action == "get_window_state" {
            see.query = args.remove("query").and_then(|query| query.as_str().map(str::to_owned));
            see.most = args.remove("max_elements").and_then(|most| most.as_u64()).map(|most| most as usize);
            args.extend([("tree_format".into(), json!("both")), ("max_elements".into(), json!(THINGS)), ("timeout_ms".into(), json!(READ))]);
        }
        let picture = self.rows.takes_pictures(&ask.action) && args.get("include_screenshot") != Some(&json!(false));
        // Where there is a password box, nobody presses anything while it is looked at before and after the picture.
        let boxes = picture && !lock(&self.passwords).windows(see.of).is_empty();
        let _turn = if boxes { Some(self.line.take(work, &ask.action)?) } else { None };
        if boxes {
            let there = self.password_boxes(person, see.of, work)?;
            (see.shown, see.boxes) = (there.is_none(), there.unwrap_or_default());
            let corners = ["x1", "y1", "x2", "y2"].map(|side| args.get(side).and_then(Value::as_f64));
            if corners.iter().all(Option::is_some) {
                let look = person.saw(|look| Some(look.window) == window && look.picture.is_some());
                see.zoom = look.and_then(|look| Some((look.at(), look.part(None)?, look.part(Some(corners.map(Option::unwrap_or_default)))?)));
            }
        }
        let is = self.call(person, &ask.action, Value::Object(args), work)?;
        self.answer(is, person, see, work)
    }

    /// The driver's words, as an answer to a guest.
    fn answer(&self, is: ToolResult, person: &Person, see: See, work: &Work) -> Result<Value, Out> {
        let mut words = self.words(person, &is, work)?;
        if is.is_error {
            let nothing = words["status"] == "refused" || words["effect"] == "refused" || words["effect"] == "none";
            return Err(if nothing { Out::Refused(is.text) } else { Out::Failed(is.text) });
        }
        let mut look = words.get("elements").and_then(|_| Look::read(&words, &self.rows));
        if let Some(look) = &mut look {
            lock(&self.passwords).mark(look);
        }
        let picture = !is.images.is_empty();
        let after = if picture && !see.shown && !look.as_ref().is_some_and(|look| look.shown) { self.password_boxes(person, see.of, work)? } else { None };
        let mut shown = picture && after.is_none();
        let boxes: Vec<_> = see.boxes.into_iter().chain(after.into_iter().flatten()).chain(look.iter().flat_map(Look::boxes)).collect();
        // What the picture shows, and of which window.
        let screen = || Some([0.0, 0.0, words["screen_width"].as_f64()?, words["screen_height"].as_f64()?]);
        let own = see.zoom.map(|(at, bounds, _)| (at, bounds)).or_else(|| look.as_ref().and_then(|look| Some((look.at(), look.part(None)?))));
        let shows = see.zoom.map(|(_, _, part)| part).or(own.map(|(_, bounds)| bounds)).or_else(screen);
        // A window can have moved since, and its boxes with it.
        let places = boxes.into_iter().map(|(window, was, [x, y, w, h])| {
            let at = own.filter(|own| own.0 == window).map_or(was, |own| own.1);
            [at[0] + x, at[1] + y, w, h]
        });
        let places: Vec<_> = places.collect();
        let mut pictures = Vec::new();
        for image in is.images.into_iter().filter(|_| !shown) {
            let picture = STANDARD.decode(image.data_base64).map_err(|e| Out::Failed(format!("The picture is broken: {e}")))?;
            pictures.push(if places.is_empty() { Some(picture) } else { shows.and_then(|part| paint_over(picture, part, &places)) });
        }
        shown |= pictures.iter().any(Option::is_none);
        let passwords = look.as_ref().map(Look::passwords).unwrap_or_default();
        if let Some(mut look) = look {
            // Nobody can name a spot in a picture they didn't get.
            look.picture = look.picture.filter(|_| picture && !shown);
            person.remember(Arc::new(look), false);
        }
        blank_passwords(&mut words, &self.rows, &passwords);
        self.rows.untold(&mut words);
        if words["elements"].is_array() {
            part(&mut words, see.query.as_deref(), see.most);
        }
        if shown {
            words["no_picture"] = json!("A password can be read on the screen right now.");
        } else {
            pictures.iter().flatten().try_for_each(|picture| in_pieces(work, "picture", picture))?;
        }
        // Words that are too long for one message go as bytes.
        let text = words.to_string();
        if text.len() > PIECE {
            in_pieces(work, "json", text.as_bytes())?;
            return Ok(json!({"in": "json", "bytes": text.len()}));
        }
        Ok(words)
    }

    fn does(&self, ask: &Ask, touches: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        let person = self.person(work)?;
        if self.looks.contains(&ask.action) {
            return self.sees(&person, ask, work);
        }
        let _turn = self.line.take(work, &ask.action)?;
        let aim = self.aim(&person, ask, work)?;
        let still = |mut told: Value| {
            if let Some(title) = told.get("window").and_then(Value::as_str).map(steady) {
                told["window"] = json!(title);
            }
            told
        };
        if still(self.told(ask, &aim, work).what) != still(touches.clone()) {
            return Err(Out::Refused("It changed just now, so nothing was done. Look at the window again.".into()));
        }
        lock(&self.done).one_more(friend(work), aim.pid);
        let Some(to) = aim.window.filter(|_| in_front(&aim.args)) else { return self.acts(&person, ask, aim, None, work) };
        let typed = aim.args.contains_key("text");
        let is = self.raise(&person, to, aim.mouse, work).and_then(|front| self.acts(&person, ask, aim, front, work));
        if typed || self.owner_went() || !self.menu_is_open(&person, to, work) {
            self.give_back(&person);
        } else {
            self.leaves_open(&person, work);
        }
        is
    }

    /// `front` is the window that has the keyboard now, for what works in front.
    fn acts(&self, person: &Person, ask: &Ask, aim: Aim, front: Option<Window>, work: &Work) -> Result<Value, Out> {
        if self.rows.own.iter().any(|own| own.name == ask.action) {
            return self.put_back(person, ask, &aim, work);
        }
        if aim.args.get("text").is_some_and(Value::is_string) {
            return self.types(person, &ask.action, aim, front, work);
        }
        let new = aim.args.get("value").and_then(Value::as_str).map(str::to_owned);
        if let (Some((look, thing)), Some(new)) = (&aim.thing, new) {
            return self.sets(person, look, thing, &new, aim.args.clone(), work);
        }
        let is = work.step(|| self.call(person, &ask.action, Value::Object(aim.args), work))?;
        match self.answer(is, person, See::default(), work) {
            // It says so when no window came up in time, and the app can still be starting.
            Err(Out::Refused(why)) if self.rows.opens_an_app(&ask.action) => Err(Out::Failed(why)),
            end => end,
        }
    }
}

const PASSWORD: &str = "That is a password box. Only the owner uses it.";

fn structured(is: &ToolResult) -> Value {
    is.structured_json.as_deref().and_then(|words| serde_json::from_str(words).ok()).unwrap_or_else(|| json!({"text": is.text}))
}

fn windows_in(is: &ToolResult) -> Vec<Value> {
    structured(is)["windows"].as_array_mut().map(std::mem::take).unwrap_or_default()
}

/// A window in the list of windows.
fn at(one: &Value) -> Option<Window> {
    Some((one["pid"].as_i64()?, number(&one["window_id"])?))
}

/// The one the system calls active. Where it can't say, the highest that isn't always above the others.
fn front_of(windows: &[Value]) -> Option<Window> {
    if let Some(active) = driver::active() {
        return Some(windows.iter().filter_map(at).find(|one| one.1 == active).unwrap_or((0, active)));
    }
    let shown = windows.iter().filter(|one| one["is_on_screen"] == true && one["layer"].as_i64().unwrap_or_default() == 0);
    shown.filter(|one| one["z_index"].is_i64()).max_by_key(|one| one["z_index"].as_i64()).and_then(at)
}

fn in_front(args: &Map<String, Value>) -> bool {
    args.get("delivery_mode").and_then(Value::as_str) == Some("foreground")
}

/// Whose yes this is done under. Empty for the owner's own side.
fn friend(work: &Work) -> &str {
    work.from.as_ref().map_or("", |guest| &guest.under)
}

fn in_pieces(work: &Work, name: &'static str, bytes: &[u8]) -> Result<(), Out> {
    bytes.chunks(PIECE).try_for_each(|piece| work.say(Out::Bytes(name, piece.to_vec())))
}

impl Hand for Screen {
    fn can(&self) -> Vec<Can> {
        self.can.clone()
    }

    fn touches(&self, ask: &Ask, work: &Work) -> Result<Touches, Out> {
        let person = self.person(work)?;
        let aim = self.aim(&person, ask, work)?;
        let told = self.told(ask, &aim, work);
        if let Some(seen) = aim.seen.filter(|_| told.ask_first.is_some()) {
            person.remember(seen, true);
        }
        Ok(told)
    }

    fn act(&self, ask: &Ask, touches: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        self.does(ask, touches, work)
    }

    /// Wakes everybody who waits here. Whoever is over then drops their call, and that lets go of every key. Nothing of
    /// theirs outlives that, so there is never anything left to tell.
    fn stop(&self) -> Vec<Left> {
        self.driver.wake();
        self.line.wake();
        Vec::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_yes_ends_with_what_that_friend_does_and_with_what_anybody_does_in_that_app() {
        let mut done = Done::default();
        done.one_more("sam", Some(7));
        let before = done.before("sam", Some(7));
        // Friends who are busy elsewhere end nobody's yes.
        done.one_more("kim", Some(8));
        done.one_more("ann", None);
        assert_eq!(done.before("sam", Some(7)), before);
        done.one_more("kim", Some(7));
        let then = done.before("sam", Some(7));
        assert_ne!(then, before);
        done.one_more("sam", Some(9));
        assert_ne!(done.before("sam", Some(7)), then);
    }
}
