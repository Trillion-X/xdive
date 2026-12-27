//! One stage: what plays on it, step by step, and what the player is told. Time comes in, commands and a frame go out.
//! Everything happens at its own moment in time, so it makes no difference how the time is cut into steps.

mod boxes;
mod change;
mod hear;
mod keep;
mod place;
mod steps;
mod things;
mod voice;

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::Arc;

use serde_json::{json, Value};

use crate::check;
use crate::data::{Data, Row, ME};
use crate::fill;
use crate::fit::Grown;
use crate::forces::World;
use boxes::Count;
use hear::{Event, UNUSED};
use things::Thing;

/// Time inside the stage: millionths of a second, so sums come out the same on every computer.
type Us = u64;
/// The world's own steps in a second.
const TICKS: Us = 120;
const A_MINUTE: Us = 60_000_000;

fn us(ms: f64) -> Us {
    if ms.is_finite() { (ms.clamp(0.0, 1e12) * 1000.0).round() as Us } else { 0 }
}

fn ms(us: Us) -> f64 {
    us as f64 / 1000.0
}

/// What set a list of steps off, and who and what it is about.
#[derive(Clone, Debug, Default)]
struct About {
    facts: Row,
    /// The one person it is about. None: everybody.
    who: Option<String>,
    /// Which one of how many, when a step is done once for everybody.
    among: Option<(usize, usize)>,
    things: [Option<u32>; 2],
    /// Where those two were when it happened. They may be gone by now.
    spots: [Option<Spot>; 2],
    round: u32,
    cause: u64,
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Spot {
    at: [f32; 2],
    size: [f32; 2],
}

struct Run {
    row: Arc<Value>,
    id: String,
    parent: Option<u32>,
    /// What a moment inside another one is called there.
    name: String,
    deep: usize,
    event: Row,
    event_id: Option<String>,
    people: Vec<String>,
    together: bool,
    /// Also for somebody who wants no motion: they play it themselves.
    may_move: bool,
    blanks: Row,
    facts: Row,
    boxes: BTreeMap<String, Count>,
    /// Words of events it listens to.
    listens: BTreeSet<String>,
    /// How often each trigger was met, and the last total.
    met: BTreeMap<(u8, usize, usize), (u64, f64)>,
    /// What the last event said, of those that come again with a higher number.
    grown: Grown,
    /// When somebody last played with it. The outermost run counts for all that is in it.
    touched: Us,
    test: bool,
    /// Somebody else sent it, so its own words are cleaned too.
    outside: bool,
    /// Who started or sent it.
    from: Option<String>,
    sentence: String,
    dice: Dice,
    /// When the time that somebody's yes gave it is up.
    until: Option<Us>,
    /// Why it is ending. What has a length still finishes.
    ending: Option<&'static str>,
    /// Since when it shows nothing.
    quiet: Option<u64>,
    /// It has something at the window in front.
    front_window: bool,
    /// Things of the app it has changed.
    app: BTreeSet<String>,
    born: Us,
    /// How many things set each other off, one after the other, until this began.
    round: u32,
}

/// Something that happens later.
#[derive(Clone)]
enum What {
    Step { run: u32, step: Arc<Row>, about: Arc<About>, again: Option<Again> },
    /// The choice of a `pick` was shown. Now it happens.
    Chosen { run: u32, steps: Arc<Value>, about: Arc<About> },
    Over { piece: u32 },
    Unset { serial: u64 },
    End { run: u32 },
    /// The time of the yes is up. `gone`: the goodbye had its time too.
    TimeIsUp { run: u32, gone: bool },
    Quiet { run: u32, serial: u64 },
    /// A look, once a minute, whether anybody still plays with it.
    Unused { run: u32 },
    Hear(Event),
}

#[derive(Clone)]
struct Again {
    name: String,
    every: Us,
    until: Option<Us>,
}

struct Setting {
    serial: u64,
    run: u32,
    name: String,
    value: Value,
    since: Us,
}

#[derive(Clone, Default)]
struct Pointer {
    at: [f32; 2],
    down: bool,
}

/// What `start` may bring along.
#[derive(Default)]
pub struct Start {
    pub event: Row,
    pub blanks: Row,
    pub people: Vec<String>,
    pub facts: Row,
    pub boxes: Row,
    pub test: bool,
    pub by: Option<String>,
    /// The person set it off with their own hand, key or voice.
    pub own: bool,
    /// How many things set each other off until this. The app leaves it at 0.
    pub round: u32,
    /// The same number makes the same choices on every stage: a wheel shown in two places stops at the same name.
    pub seed: Option<u64>,
    /// How long it may be there, whatever it says about itself: the time that a yes to somebody else's moment gives.
    pub most_ms: Option<f64>,
    /// Moments that play inside this one and are the person's own, by their id.
    pub inside: Row,
}

pub struct Open {
    pub wide: f32,
    pub tall: f32,
    pub seed: u64,
    pub calm: bool,
    pub me: String,
}

pub struct Stage {
    data: Arc<Data>,
    wide: f32,
    tall: f32,
    seed: u64,
    calm: bool,
    me: String,
    world: World,
    /// Something was put into the world or moved in it, so it must be asked again.
    stir: bool,
    ticks: Us,
    ticks_from: Us,
    now: Us,
    runs: BTreeMap<u32, Run>,
    things: BTreeMap<u32, Thing>,
    later: BTreeMap<(Us, u64), What>,
    settings: Vec<Setting>,
    pointers: BTreeMap<String, Pointer>,
    /// When a pointer moved or a key was down last.
    hands: Us,
    /// Boxes on the screen the app knows by name, such as `front-window`.
    boxes: BTreeMap<String, Value>,
    /// The window in front is wanted, and the app has not said where it is.
    unseen: bool,
    /// What was said last about pointers and boxes that are needed.
    wants: (BTreeSet<String>, bool),
    queue: VecDeque<Event>,
    heard: VecDeque<String>,
    /// When two kinds of things that belong to different moments last met.
    met: BTreeMap<(String, String), Us>,
    last_run: u32,
    last_piece: u32,
    serial: u64,
    cause: u64,
    /// What was done in this second.
    work: (Us, usize),
    /// Something may be over.
    unsettled: bool,
    /// What is shown now was there before a restart.
    coming_back: bool,
    out: Vec<Value>,
    frame: Vec<f32>,
}

impl Stage {
    pub fn open(data: Arc<Data>, open: Open) -> Stage {
        let (wide, tall) = (side(open.wide, 1440.0), side(open.tall, 900.0));
        let forces: Row = data.table("forces").into_iter().flatten().map(|(id, row)| (id.clone(), row.clone())).collect();
        Stage {
            world: World::new(wide, tall, open.seed, &forces.into()),
            wide,
            tall,
            seed: open.seed,
            calm: open.calm,
            me: if open.me.is_empty() { ME.into() } else { open.me },
            stir: false,
            ticks: 0,
            ticks_from: 0,
            now: 0,
            runs: BTreeMap::new(),
            things: BTreeMap::new(),
            later: BTreeMap::new(),
            settings: Vec::new(),
            pointers: BTreeMap::new(),
            hands: 0,
            boxes: BTreeMap::new(),
            unseen: false,
            wants: (BTreeSet::new(), false),
            queue: VecDeque::new(),
            heard: VecDeque::new(),
            met: BTreeMap::new(),
            last_run: 0,
            last_piece: 0,
            serial: 0,
            cause: 0,
            work: (0, 0),
            unsettled: false,
            coming_back: false,
            out: Vec::new(),
            frame: Vec::new(),
            data,
        }
    }

    pub fn learn(&mut self, data: Arc<Data>) {
        self.data = data;
    }

    // ---- moments begin and end

    /// Starts a row. `Err`: why it can't, in the words of the check.
    pub fn start(&mut self, row: &Value, start: Start) -> Result<u32, String> {
        if !start.inside.is_empty() {
            Arc::make_mut(&mut self.data).add(&json!({ "moments": start.inside }));
        }
        let row = match row.as_str() {
            Some(id) => self.data.row("moments", id).ok_or_else(|| format!("There is no moment “{id}”."))?.clone(),
            None => row.clone(),
        };
        let checked = check::check(&self.data, &row);
        if !checked.is_whole() {
            let words: Vec<String> = checked.problems.iter().filter(|p| p.weight == check::Weight::Stops).map(|p| p.words.clone()).collect();
            return Err(words.join(" "));
        }
        self.cause += 1;
        let row = checked.row;
        let id = row["id"].as_str().unwrap_or_default();
        let running = self.runs.iter().rev().find(|(_, run)| run.id == id && run.parent.is_none() && run.ending.is_none()).map(|(at, _)| *at);
        if let Some(running) = running {
            match row["how"]["again"].as_str().unwrap_or("join") {
                "again" => {}
                "ignore" => return Ok(running),
                "restart" => self.clear(running, "stopped"),
                _ => {
                    self.join(running, start);
                    self.settle();
                    return Ok(running);
                }
            }
        }
        if self.runs.len() >= self.most("runs") {
            return Err(format!("{} moments play already. That is as many as fit on one screen.", self.runs.len()));
        }
        let most_ms = start.most_ms;
        let run = self.begin(row, start, None);
        self.give_time(run, most_ms);
        self.drain();
        self.settle();
        Ok(run)
    }

    /// From now on it has this long. The stage counts it, so a row that lies about its length ends too.
    fn give_time(&mut self, id: u32, most_ms: Option<f64>) {
        let Some(most) = most_ms.filter(|ms| ms.is_finite()) else { return };
        let until = self.now + us(most.clamp(0.0, 1e12));
        if let Some(run) = self.runs.get_mut(&id) {
            run.until = Some(until);
            self.wait(until, What::TimeIsUp { run: id, gone: false });
        }
    }

    /// The time of the yes is up. It ends as its row wants it, but nothing of it finishes first: everything leaves, and it
    /// says goodbye. When that has had its time too, nothing of it is left.
    fn time_is_up(&mut self, id: u32, gone: bool) {
        let Some(run) = self.runs.get(&id) else { return };
        let is_ending = run.ending.is_some();
        if gone || !is_ending {
            let family: Vec<u32> = self.runs.keys().copied().filter(|run| self.family(*run).contains(&id)).collect();
            if gone {
                self.later.retain(|_, what| !matches!(what, What::Step { run, .. } | What::Chosen { run, .. } if family.contains(run)));
            }
            let all: Vec<u32> = self.things.values().filter(|thing| family.contains(&thing.run)).map(|thing| thing.piece).collect();
            for piece in all {
                self.leave(piece, None);
            }
            self.end(id, "ended");
        }
        if !gone {
            let goodbye = us(self.data.limit("friend-goodbye-ms")["value"].as_f64().unwrap_or(5000.0));
            self.wait(self.now + goodbye, What::TimeIsUp { run: id, gone: true });
        }
        self.unsettled = true;
    }

    /// Puts a run on the stage and does its first steps.
    fn begin(&mut self, row: Value, start: Start, parent: Option<(u32, String)>) -> u32 {
        let id = self.enter(row, start, parent);
        let run = &self.runs[&id];
        let (row, event) = (run.row.clone(), run.event.clone());
        let about = self.about_start(id, event);
        self.do_list(id, &row["do"], about);
        id
    }

    fn enter(&mut self, row: Value, start: Start, parent: Option<(u32, String)>) -> u32 {
        self.last_run += 1;
        let id = self.last_run;
        let mut event = start.event;
        let event_id = event.remove("id").map(|id| fill::in_words(&id));
        event.remove("on");
        let test = start.test || event.remove("test") == Some(Value::Bool(true));
        let event = self.clean_facts(None, event);
        let together = row["who"] == "together";
        let mut people = start.people;
        if together && people.is_empty() {
            people.push(self.me.clone());
        }
        let most = row["people"][1].as_u64().unwrap_or(self.most("people") as u64) as usize;
        people.truncate(most.max(1));
        let above = parent.as_ref().and_then(|(parent, _)| self.runs.get(parent));
        let front_window = uses_front_window(&row);
        let mine = start.own || start.by.as_ref().map_or(event.get("name") == Some(&json!(self.me)), |by| *by == self.me);
        let listens = ["while", "ends"].iter().flat_map(|list| row[*list].as_array().into_iter().flatten());
        let listens = listens.flat_map(|one| one["when"].as_array().cloned().unwrap_or_else(|| vec![one.clone()]));
        let listens = listens.filter_map(|trigger| trigger["on"].as_str().map(str::to_lowercase)).collect::<BTreeSet<String>>();
        let may_move = together || above.is_some_and(|run| run.may_move) || (mine && self.is_played(&row, &listens));
        let deep = parent.as_ref().and_then(|(parent, _)| self.runs.get(parent)).map_or(1, |run| run.deep + 1);
        let from = above.map_or_else(|| event.get("name").and_then(Value::as_str).map(str::to_string), |run| run.from.clone());
        let outside = start.by.is_some_and(|by| by != self.me) || parent.as_ref().and_then(|(parent, _)| self.runs.get(parent)).is_some_and(|run| run.outside);
        let (parent, name) = parent.map_or((None, String::new()), |(run, name)| (Some(run), name));
        let dice = start.seed.map_or_else(|| Dice::new(self.seed, u64::from(id)), |seed| Dice::new(seed, 0));
        let run = Run {
            id: row["id"].as_str().unwrap_or_default().to_string(),
            parent,
            name,
            deep,
            event,
            event_id,
            people,
            together,
            may_move,
            blanks: start.blanks,
            facts: start.facts,
            boxes: BTreeMap::new(),
            listens,
            met: BTreeMap::new(),
            grown: Grown::default(),
            touched: self.now,
            test,
            outside,
            from,
            sentence: String::new(),
            dice,
            until: None,
            ending: None,
            quiet: None,
            front_window,
            app: BTreeSet::new(),
            born: self.now,
            round: start.round,
            row: Arc::new(row),
        };
        if run.listens.contains(UNUSED) {
            self.wait(self.now + A_MINUTE, What::Unused { run: id });
        }
        self.runs.insert(id, run);
        self.open_boxes(id, &start.boxes);
        self.say_sentence(id);
        // Before the first thing goes to the window in front, the app should look where it is.
        self.say_wants();
        self.unsettled = true;
        id
    }

    /// It fires again while it runs: `do` once more, inside the same moment.
    fn join(&mut self, id: u32, start: Start) {
        let mut event = start.event;
        event.remove("id");
        event.remove("on");
        event.remove("test");
        let event = self.clean_facts(None, event);
        let Some(run) = self.runs.get_mut(&id) else { return };
        let row = run.row.clone();
        if let Some(seed) = start.seed {
            run.dice = Dice::new(seed, 0);
        }
        run.facts.extend(start.facts);
        let most = row["people"][1].as_u64().unwrap_or(u64::MAX) as usize;
        let new: Vec<String> = start.people.into_iter().filter(|who| !run.people.contains(who)).take(most.saturating_sub(run.people.len())).collect();
        run.people.extend(new.iter().cloned());
        let together = run.together;
        self.pin_blanks(id, start.blanks);
        if together && !new.is_empty() {
            // Someone came along. What the others have stays as it is, and the new one gets their own things.
            for who in new {
                let mut about = self.about_start(id, event.clone());
                about.facts.insert("name".into(), json!(who));
                about.who = Some(who);
                let own = |step: &&Value| step["as"].as_str().is_some_and(|name| check::names_in(name).contains(&"name"));
                let steps: Vec<Value> = row["do"].as_array().into_iter().flatten().filter(own).cloned().collect();
                self.do_list(id, &Value::Array(steps), about);
            }
            self.refresh(id, &["names".to_string()]);
        } else {
            let about = self.about_start(id, event);
            self.do_list(id, &row["do"], about);
        }
        self.drain();
    }

    /// Does it listen for hands or keys, or does something in it follow the pointer?
    fn is_played(&self, row: &Value, listens: &BTreeSet<String>) -> bool {
        let mut played = listens.iter().any(|on| on == "key" || self.data.is_one_of("taps", on));
        if let Some(row) = row.as_object() {
            check::every_step(row, &mut |step| {
                let force = step.get("with").and_then(|with| with["force"].as_str()).and_then(|force| self.data.row("forces", force));
                played |= force.is_some_and(place::needs_a_hand);
            });
        }
        played
    }

    fn about_start(&self, id: u32, facts: Row) -> About {
        let run = &self.runs[&id];
        let who = if run.together { None } else { facts.get("name").and_then(Value::as_str).map(str::to_string) };
        let spot = |name: &str| facts.get(name).and_then(|value| self.spot_of(value));
        let thing = |name: &str| facts.get(name).and_then(Value::as_u64).map(|piece| piece as u32).filter(|piece| self.things.contains_key(piece));
        let round = run.round;
        About { who, among: None, things: [thing("it"), thing("other")], spots: [spot("it"), spot("other")], round, cause: self.cause, facts }
    }

    /// Somebody switches it off. It ends as its row wants it, goodbye and all.
    pub fn switch_off(&mut self, run: u32) {
        self.cause += 1;
        self.end(run, "ended");
        self.drain();
        self.settle();
    }

    /// The end of a moment, as its row wants it: what has a length finishes, what stays leaves, settings go back.
    fn end(&mut self, id: u32, why: &'static str) {
        let Some(run) = self.runs.get_mut(&id) else { return };
        if run.ending.is_some() {
            return;
        }
        run.ending = Some(why);
        let cause = self.cause;
        self.later.retain(|_, what| match what {
            // What the last event set off plays to its end. Everything else that waited is dropped.
            What::Step { run, about, again, .. } => *run != id || (again.is_none() && about.cause == cause),
            What::Chosen { run, about, .. } => *run != id || about.cause == cause,
            _ => true,
        });
        let staying: Vec<u32> = self.things.values().filter(|thing| thing.run == id && thing.stays).map(|thing| thing.piece).collect();
        for piece in staying {
            self.leave(piece, None);
        }
        let children: Vec<u32> = self.runs.iter().filter(|(_, run)| run.parent == Some(id)).map(|(id, _)| *id).collect();
        for child in children {
            self.end(child, why);
        }
        self.unset_all(id);
        self.app_back(id);
        self.unsettled = true;
        let Some(run) = self.runs.get(&id) else { return };
        let row = run.row.clone();
        let about = self.about_start(id, run.event.clone());
        self.do_list(id, &row["goodbye"], about);
    }

    /// Stop: nothing finishes, it is gone at once. No run: everything.
    pub fn stop(&mut self, run: Option<u32>) {
        let all: Vec<u32> = match run {
            Some(run) => vec![run],
            None => self.runs.iter().filter(|(_, run)| run.parent.is_none()).map(|(id, _)| *id).collect(),
        };
        for id in all {
            self.clear(id, "stopped");
        }
        if self.runs.is_empty() {
            // A tap that waited for the beat finds nobody any more.
            self.later.clear();
        }
        self.settle();
    }

    fn clear(&mut self, id: u32, why: &'static str) {
        if !self.runs.contains_key(&id) {
            return;
        }
        let children: Vec<u32> = self.runs.iter().filter(|(_, run)| run.parent == Some(id)).map(|(id, _)| *id).collect();
        for child in children {
            self.clear(child, why);
        }
        let own: Vec<u32> = self.things.values().filter(|thing| thing.run == id).map(|thing| thing.piece).collect();
        for piece in own {
            if let Some(thing) = self.things.remove(&piece) {
                self.hush_voice(thing.voice.or(thing.is_heard().then_some(piece)));
            }
            self.world.remove(piece);
        }
        self.stir = true;
        // What plays inside goes with the one the player knows.
        if self.runs[&id].parent.is_none() {
            self.out.push(json!({"c": "clear", "run": id}));
        }
        self.close(id, why);
    }

    /// Takes a run off the books.
    fn close(&mut self, id: u32, why: &'static str) {
        self.unset_all(id);
        self.app_back(id);
        let Some(run) = self.runs.remove(&id) else { return };
        let (things, settings) = (&self.things, &self.settings);
        self.later.retain(|_, what| match what {
            What::Step { run, .. } | What::Chosen { run, .. } | What::End { run } | What::TimeIsUp { run, .. } | What::Quiet { run, .. } | What::Unused { run } => *run != id,
            What::Over { piece } => things.contains_key(piece),
            What::Unset { serial } => settings.iter().any(|setting| setting.serial == *serial),
            What::Hear(_) => true,
        });
        self.unsettled = true;
        match run.parent {
            None => self.out.push(json!({"c": "ended", "run": id, "row": run.id, "why": why})),
            Some(parent) if why != "stopped" => {
                // One that takes no time and starts itself again when it is over would never let go.
                let round = if self.now > run.born { 0 } else { run.round + 1 };
                if round <= self.most("rounds") as u32 {
                    let mut facts = Row::new();
                    facts.insert("thing".into(), json!(run.name));
                    self.queue.push_back(Event { on: "finished".into(), facts, scope: Some(self.family(parent)), round, cause: self.cause, ..Event::default() });
                }
            }
            Some(_) => {}
        }
    }

    /// With nothing on the screen, can anything still happen? Not when it only listens to its own things. And one that stands
    /// in the line lets the next one go.
    fn waits_in_vain(&self, id: u32) -> bool {
        let row = &self.runs[&id].row;
        let mut around = std::iter::successors(Some(id), |id| self.runs.get(id).and_then(|run| run.parent));
        if around.any(|id| self.runs.get(&id).is_some_and(|run| !run.row["how"]["line"].is_null())) {
            return true;
        }
        let mut whens = row["while"].as_array().into_iter().flatten().flat_map(|one| one["when"].as_array().into_iter().flatten());
        let its_own = |when: &Value| match &when["if"]["thing"] {
            Value::String(name) => !self.is_the_apps(name),
            Value::Array(names) => !names.is_empty() && names.iter().all(|name| name.as_str().is_some_and(|name| !self.is_the_apps(name))),
            _ => false,
        };
        // Whoever comes back within the wait finds their boxes as they were.
        row.get("while").is_none() || (row.get("count").is_none() && whens.all(its_own))
    }

    /// A moment is over when nothing is left of it: no thing, no sound, no setting, no step that waits.
    fn settle(&mut self) {
        while std::mem::take(&mut self.unsettled) {
            let spent: BTreeSet<u32> = self.runs.keys().copied().filter(|id| self.waits_in_vain(*id)).collect();
            let mut alive: BTreeSet<u32> = self.things.values().map(|thing| thing.run).collect();
            alive.extend(self.settings.iter().map(|setting| setting.run));
            alive.extend(self.runs.values().filter_map(|run| run.parent));
            alive.extend(self.later.values().filter_map(|what| match what {
                What::Step { run, .. } | What::Chosen { run, .. } => Some(*run),
                _ => None,
            }));
            let mut over = Vec::new();
            let mut quiet = Vec::new();
            for (id, run) in &mut self.runs {
                if alive.contains(id) {
                    run.quiet = None;
                } else if let Some(why) = run.ending {
                    over.push((*id, why));
                } else if spent.contains(id) {
                    over.push((*id, "done"));
                } else if run.quiet.is_none() {
                    quiet.push(*id);
                }
            }
            for id in quiet {
                let wait = us(self.data.limit("while-waits-ms")["value"].as_f64().unwrap_or(30_000.0));
                let serial = self.wait(self.now + wait, What::Quiet { run: id, serial: self.serial + 1 });
                if let Some(run) = self.runs.get_mut(&id) {
                    run.quiet = Some(serial);
                }
            }
            for (id, why) in over {
                let run = &self.runs[&id];
                if run.ending.is_none() && run.row.get("goodbye").is_some() {
                    self.end(id, why);
                } else {
                    self.close(id, why);
                }
            }
            self.drain();
        }
    }

    // ---- time

    /// `ms` have gone by.
    pub fn step(&mut self, ms: f64) {
        let long = self.data.limit("long-step-ms")["value"].as_f64().unwrap_or(1000.0);
        let till = self.now + us(ms.min(1e9));
        if ms > long {
            // The page slept. Clocks went on, the world stood still.
            let slept = us(ms - long);
            self.now += slept;
            self.ticks_from += slept;
        }
        loop {
            let tick = self.tick_at(self.ticks + 1);
            let due = self.later.first_key_value().map(|((at, _), _)| *at);
            if let Some(at) = due.filter(|at| *at <= till && *at <= tick) {
                self.now = self.now.max(at);
                if let Some(((at, _), what)) = self.later.pop_first() {
                    self.cause += 1;
                    self.happens(what, at);
                    self.drain();
                    self.settle();
                }
            } else if tick > till {
                break;
            } else if self.stir || self.world.moving() || self.anything_goes() {
                self.now = self.now.max(tick);
                self.ticks += 1;
                self.tick();
            } else {
                // Nothing moves: the ticks up to the next thing that happens are nothing but numbers.
                let until = due.map_or(till, |at| at.min(till));
                self.ticks += 1;
                while self.tick_at(self.ticks + 1) <= until {
                    self.ticks += ((until - self.tick_at(self.ticks)) * TICKS / 1_000_000).max(1);
                }
            }
        }
        self.now = till;
        self.draw_frame();
    }

    fn tick_at(&self, tick: Us) -> Us {
        self.ticks_from + tick * 1_000_000 / TICKS
    }

    /// Milliseconds until something is due. None: nothing will happen by itself.
    pub fn next(&self) -> Option<f64> {
        if self.stir || self.world.moving() || self.anything_goes() {
            return Some(0.0);
        }
        self.later.first_key_value().map(|((at, _), _)| ms(at.saturating_sub(self.now)))
    }

    /// Puts something off. Its number is the answer.
    fn wait(&mut self, at: Us, what: What) -> u64 {
        self.serial += 1;
        self.later.insert((at, self.serial), what);
        self.serial
    }

    /// `due` is when it should have happened. After a pause that may be long ago.
    fn happens(&mut self, what: What, due: Us) {
        match what {
            What::Step { run, step, about, again } => {
                self.do_step(run, &step, &about, due, again.is_some());
                if let Some(again) = again {
                    self.once_more(run, step, about, again, due);
                }
                self.unsettled = true;
            }
            What::Chosen { run, steps, about } => {
                self.do_list(run, &steps, (*about).clone());
                self.unsettled = true;
            }
            What::Over { piece } => self.time_is_over(piece),
            What::Unset { serial } => self.unset(serial),
            What::End { run } => self.end(run, "ended"),
            What::TimeIsUp { run, gone } => self.time_is_up(run, gone),
            What::Quiet { run, serial } => {
                if self.runs.get(&run).is_some_and(|run| run.quiet == Some(serial)) {
                    self.end(run, "done");
                }
            }
            What::Unused { run } => self.nobody_plays(run),
            What::Hear(event) => self.queue.push_back(event),
        }
    }

    /// So many whole minutes nobody played with it. It hears that, whether anybody works at the computer or not.
    fn nobody_plays(&mut self, id: u32) {
        let Some(run) = self.runs.get(&id).filter(|run| run.ending.is_none()) else { return };
        let since = self.runs.get(&self.told(id)).map_or(run.born, |outer| outer.touched.max(run.born));
        let minutes = (self.now - since) / A_MINUTE;
        if minutes > 0 {
            let facts = [("minutes".to_string(), json!(minutes))].into_iter().collect();
            self.queue.push_back(Event { on: UNUSED.into(), facts, scope: Some(vec![id]), ..Event::default() });
        }
        self.wait(since + (minutes + 1) * A_MINUTE, What::Unused { run: id });
    }

    /// Somebody plays with it: a hand on one of its things, or on what it waits for.
    fn is_played_with(&mut self, run: u32) {
        let (outer, now) = (self.told(run), self.now);
        if let Some(outer) = self.runs.get_mut(&outer) {
            outer.touched = now;
        }
    }

    /// What a size is a share of: the width. A tall screen is a narrow one, and the same share of it would be too small to
    /// see, so there it is a part of the height.
    fn across(&self) -> f32 {
        self.wide.max(self.tall * self.data.limit("tall-screen")["value"].as_f64().unwrap_or(0.0) as f32)
    }

    /// How wide something with this size is. On a tall screen it is never wider than the screen because of `across`.
    fn share(&self, share: f64) -> f32 {
        let share = share as f32;
        (share * self.across()).min(self.wide.max(share * self.wide))
    }

    // ---- what the app tells

    pub fn size(&mut self, wide: f32, tall: f32) {
        let (wide, tall) = (side(wide, self.wide), side(tall, self.tall));
        let by = [wide / self.wide, tall / self.tall];
        if by == [1.0, 1.0] {
            return;
        }
        (self.wide, self.tall) = (wide, tall);
        self.world.size(wide, tall);
        self.stir = true;
        self.scale(by);
    }

    pub fn ground(&mut self, boxes: &[[f32; 4]]) {
        self.world.ground(boxes);
        self.stir = true;
    }

    pub fn pointer(&mut self, who: Option<&str>, at: [f32; 2], down: bool, keys: &[String]) {
        if !at.iter().all(|side| side.is_finite()) {
            return;
        }
        let who = who.unwrap_or(&self.me).to_string();
        let before = self.pointers.insert(who.clone(), Pointer { at, down }).unwrap_or_default();
        if before.at != at || !keys.is_empty() {
            self.hands = self.now;
        }
        // Not everybody who ever pointed here is remembered.
        if self.pointers.len() > 2 * self.most("people") {
            if let Some(first) = self.pointers.keys().find(|name| **name != who && **name != self.me).cloned() {
                self.pointers.remove(&first);
                self.world.forget(&first);
            }
        }
        self.world.pointer(&who, at, keys);
        self.stir = true;
        self.follow_all();
        // My own taps come from the page, which knows what lies on top. A friend's hand is only known here.
        if down && !before.down && who != self.me {
            let mut event = Row::new();
            event.insert("on".into(), json!("tap"));
            event.insert("name".into(), json!(who));
            if let Some(piece) = self.world.under(at) {
                event.insert("piece".into(), json!(piece));
            }
            self.hear(event);
        }
    }

    /// Where something is that only the app can see, such as the window in front.
    pub fn place_is(&mut self, name: &str, at: Value) {
        let before = self.boxes.insert(name.into(), at.clone());
        if self.spot_of(&at).is_none() || !std::mem::take(&mut self.unseen) || before.as_ref() == Some(&at) {
            return;
        }
        // The app only looks once something wants to go there. What was put there blindly goes there now.
        let here: Vec<u32> = self.things.values().filter(|thing| thing.is_drawn() && thing.along.is_none() && self.place_of(thing) == name).map(|thing| thing.piece).collect();
        for piece in here {
            let about = self.things[&piece].about.clone();
            self.change_with(piece, &Row::new(), &about, Some(&json!(name)), None);
        }
    }

    /// Tells the app whose pointers it should send, and whether the window in front matters. Only when that changes.
    fn say_wants(&mut self) {
        let mut wants = (BTreeSet::new(), false);
        for thing in self.things.values().filter(|thing| thing.is_drawn()) {
            if let Some(place::Along::Pointer(who, _)) = &thing.along {
                wants.0.insert(who.clone());
            }
            if self.data.row("forces", thing.force()).is_some_and(place::needs_a_hand) {
                wants.0.extend(thing.about.who.clone());
            }
        }
        wants.0.remove(&self.me);
        wants.1 = self.runs.values().any(|run| run.front_window);
        if wants != self.wants {
            // Nobody told us about it for a while.
            self.unseen |= wants.1 && !self.wants.1;
            self.out.push(json!({"c": "wants", "pointers": wants.0, "front_window": wants.1}));
            self.wants = wants;
        }
    }

    // ---- what goes out

    /// The commands since the last time.
    pub fn out(&mut self) -> Vec<Value> {
        self.say_wants();
        std::mem::take(&mut self.out)
    }

    pub fn frame(&self) -> &[f32] {
        &self.frame
    }

    /// Notes some work, and says if there was too much of it in this second.
    fn works(&mut self, much: usize) -> bool {
        let second = self.now / 1_000_000;
        if self.work.0 != second {
            self.work = (second, 0);
        }
        self.work.1 += much;
        self.work.1 > self.most("work")
    }

    fn most(&self, limit: &str) -> usize {
        self.data.most(limit).clamp(0.0, 1e9) as usize
    }

    /// The run the player was told about: the outermost one.
    fn told(&self, run: u32) -> u32 {
        self.family(run).last().copied().unwrap_or(run)
    }

    /// A run and everything it plays inside of.
    fn family(&self, run: u32) -> Vec<u32> {
        let mut family = vec![run];
        while let Some(parent) = family.last().and_then(|run| self.runs.get(run)).and_then(|run| run.parent) {
            family.push(parent);
        }
        family
    }
}

fn uses_front_window(row: &Value) -> bool {
    const PLACE: &str = "front-window";
    let mut uses = row["where"] == PLACE;
    if let Some(row) = row.as_object() {
        check::every_step(row, &mut |step| uses |= step.get("where").is_some_and(|place| place == PLACE));
    }
    uses
}

fn side(points: f32, left_out: f32) -> f32 {
    if points.is_finite() && points >= 1.0 { points.min(100_000.0) } else { left_out }
}

/// Random numbers that are the same for the same seed.
struct Dice(u64);

impl Dice {
    fn new(seed: u64, of: u64) -> Dice {
        let mut dice = Dice(seed ^ of.wrapping_mul(0xA24B_AED4_963E_E407));
        dice.next();
        dice
    }

    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    /// From 0 up to 1, never 1 itself.
    fn share(&mut self) -> f64 {
        (self.next() >> 11) as f64 / (1u64 << 53) as f64
    }
}
