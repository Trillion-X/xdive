//! Events: from outside, from things that meet, land and leave, and from boxes that change.

use serde_json::{json, Value};

use super::boxes::For;
use super::place::Along;
use super::things::Thing;
use super::{About, Spot, Stage, What};
use crate::check::names_in;
use crate::data::Row;
use crate::fill::fill;
use crate::fit;
use crate::forces::{Edge, Happened, EDGE, WINDOW};

/// Nobody plays with it. The stage says so itself.
pub(super) const UNUSED: &str = "unused";

/// Something happened.
#[derive(Clone, Debug, Default)]
pub(super) struct Event {
    pub on: String,
    pub facts: Row,
    pub id: Option<String>,
    pub who: Option<String>,
    pub things: [Option<u32>; 2],
    pub spots: [Option<Spot>; 2],
    /// Boxes that changed.
    pub boxes: Vec<String>,
    /// The runs that may hear it. None: all.
    pub scope: Option<Vec<u32>>,
    pub round: u32,
    pub cause: u64,
}

impl Stage {
    /// An event from outside, or from the player about one of its pieces.
    pub fn hear(&mut self, mut facts: Row) {
        let Some(on) = what_happened(&mut facts) else { return };
        let id = facts.remove("id").map(|id| crate::fill::in_words(&id)).filter(|id| !id.is_empty());
        if let Some(id) = &id {
            // The same event counts once.
            if self.heard.contains(id) {
                return;
            }
            self.heard.push_back(id.clone());
            while self.heard.len() > self.most("stage-ids") {
                self.heard.pop_front();
            }
        }
        let Some(mut event) = self.event(on, facts) else { return };
        event.id = id;
        // An event about one piece is heard by its family only, itself first.
        let piece = event.things[0].filter(|_| event.scope.is_some());
        if let Some(run) = event.scope.as_ref().and_then(|family| family.first().copied()).filter(|_| self.is_by_hand(&event.on)) {
            self.is_played_with(run);
        }
        if self.data.is_one_of("taps", &event.on) {
            // While a beat is set nobody can be off.
            if let Some(beat) = self.next_beat(self.now).filter(|beat| *beat > self.now) {
                self.wait(beat, What::Hear(event));
                return;
            }
        }
        self.cause += 1;
        event.cause = self.cause;
        let flicked = piece.zip(event.facts.get("way").and_then(|way| Some([way[0].as_f64()? as f32, way[1].as_f64()? as f32])));
        let over = piece.filter(|_| matches!(event.on.as_str(), "finished" | "close"));
        self.queue.push_back(event);
        self.drain();
        if let Some((piece, way)) = flicked {
            // Something with weight flies the way it was flicked, by itself.
            self.world.push(piece, way);
            self.stir = true;
        }
        if let Some(piece) = over {
            self.came_to_its_end(piece);
        }
        self.settle();
    }

    /// What would come of it if somebody did this now: the boxes it counts in, or nothing when nobody listens. Nothing
    /// happens yet. A film asks this, so that its hand plays the way somebody does who knows the game.
    pub fn would(&self, mut facts: Row) -> Option<Row> {
        let event = self.event(what_happened(&mut facts)?, facts)?;
        let mut counts = None;
        for id in event.scope.clone().unwrap_or_else(|| self.runs.keys().copied().collect()) {
            let Some(run) = self.runs.get(&id).filter(|run| run.ending.is_none() && run.listens.contains(&event.on)) else { continue };
            for listens in run.row["while"].as_array().into_iter().flatten() {
                let fits = |trigger: &Value| waits_for(trigger, &event) && self.fits(id, trigger, &event).is_some();
                if listens["when"].as_array().into_iter().flatten().any(fits) {
                    let boxes = listens["do"].as_array().into_iter().flatten().filter_map(|step| step["count"].as_object());
                    counts.get_or_insert_with(Row::new).extend(boxes.flatten().map(|(name, by)| (name.clone(), by.clone())));
                }
            }
        }
        counts
    }

    /// What somebody says happened, as an event. Nothing when it is about a piece that is just gone.
    fn event(&self, on: String, mut facts: Row) -> Option<Event> {
        for name in ["id", "test", "run"] {
            facts.remove(name);
        }
        let piece = facts.remove("piece").and_then(|piece| piece.as_u64()).map(|piece| piece as u32);
        let mut facts = self.clean_facts(Some(&on), facts);
        let mut event = Event::default();
        if let Some(piece) = piece {
            let thing = self.things.get(&piece)?;
            facts.insert("thing".into(), json!(thing.name));
            event.things[0] = Some(piece);
            event.spots[0] = self.spot(piece);
            event.scope = Some(self.family(thing.run));
        } else {
            event.spots = ["it", "other"].map(|name| facts.get(name).and_then(|value| self.spot_of(value)));
            event.things = ["it", "other"].map(|name| facts.get(name).and_then(Value::as_u64).map(|piece| piece as u32).filter(|piece| self.things.contains_key(piece)));
        }
        if self.data.is_one_of("taps", &on) && facts.get("name").is_none_or(Value::is_null) {
            facts.insert("name".into(), json!(self.me));
        }
        event.who = facts.get("name").and_then(Value::as_str).map(str::to_string);
        event.facts = facts;
        event.on = on;
        Some(event)
    }

    /// Does the person do it, with a hand, a key or their voice?
    fn is_by_hand(&self, on: &str) -> bool {
        self.data.is_one_of("taps", on) || self.data.row("events", on).is_some_and(|event| event["hand"] == true)
    }

    /// Everybody hears what is waiting to be heard.
    pub(super) fn drain(&mut self) {
        while let Some(mut event) = self.queue.pop_front() {
            if event.cause == 0 {
                event.cause = self.cause;
            }
            let runs = event.scope.take().unwrap_or_else(|| self.runs.keys().copied().collect());
            for run in runs {
                self.run_hears(run, &event);
            }
        }
    }

    fn run_hears(&mut self, id: u32, event: &Event) {
        let Some(run) = self.runs.get(&id).filter(|run| run.ending.is_none() && run.listens.contains(&event.on)) else { return };
        let row = run.row.clone();
        // The event that started a moment can't end it.
        let may_end = event.id.is_none() || event.id != run.event_id;
        let tired = self.works(1);
        let grows = self.data.row("events", &event.on);
        let before = self.runs.get_mut(&id).and_then(|run| run.grown.before(grows, &event.on, &event.facts)).map(|facts| Event { facts, ..event.clone() });
        // First see what fits, then do it: one list must not change what the next one sees.
        let mut lists = Vec::new();
        for (at, listens) in row["while"].as_array().into_iter().flatten().enumerate() {
            let about = self.first_that_fits(id, (0, at), &listens["when"], event, before.as_ref());
            lists.extend(about.map(|about| (&listens["do"], about)));
        }
        let ends = may_end && self.first_that_fits(id, (1, 0), &row["ends"], event, before.as_ref()).is_some();
        if (ends || !lists.is_empty()) && self.is_by_hand(&event.on) {
            self.is_played_with(id);
        }
        for (steps, about) in lists.into_iter().filter(|_| !tired) {
            self.do_list(id, steps, about);
        }
        if ends {
            let cause = std::mem::replace(&mut self.cause, event.cause);
            self.end(id, "ended");
            self.cause = cause;
        }
    }

    /// `before`: the same event as it was the last time, when it grows. What fitted then has had its turn.
    fn first_that_fits(&mut self, id: u32, list: (u8, usize), triggers: &Value, event: &Event, before: Option<&Event>) -> Option<About> {
        let mut found = None;
        for (at, trigger) in triggers.as_array().into_iter().flatten().enumerate() {
            let had_its_turn = |before| self.fits(id, trigger, before).is_some();
            if waits_for(trigger, event) && !before.is_some_and(had_its_turn) {
                let about = self.fits(id, trigger, event).and_then(|about| self.at_its_turn(id, (list.0, list.1, at), trigger, about));
                found = found.or(about);
            }
        }
        found
    }

    /// Does this trigger fit, and about whom and what?
    fn fits(&self, id: u32, trigger: &Value, event: &Event) -> Option<About> {
        let run = self.runs.get(&id)?;
        let none = Row::new();
        let wanted = trigger["if"].as_object().unwrap_or(&none);
        let boxes = || wanted.keys().filter(|name| run.boxes.contains_key(*name));
        // “A box changed” with a box in its `if` is about that box.
        if !event.boxes.is_empty() && boxes().next().is_some() && !boxes().any(|name| event.boxes.contains(name)) {
            return None;
        }
        // A touch counts both ways.
        let sides: &[[usize; 2]] = if event.things[1].is_some() || event.facts.contains_key("with") { &[[0, 1], [1, 0]] } else { &[[0, 1]] };
        let named = wanted.values().any(asks_for_a_name);
        let whos: Vec<Option<String>> = match &event.who {
            Some(who) => vec![Some(who.clone())],
            // Which of them is it? The first whose name makes it fit.
            None if named => run.people.iter().cloned().map(Some).collect(),
            None => vec![None],
        };
        for side in sides {
            for who in &whos {
                let mut facts = event.facts.clone();
                if side[0] == 1 {
                    let (thing, with) = (facts.remove("thing"), facts.remove("with"));
                    facts.extend(with.map(|with| ("thing".into(), with)).into_iter().chain(thing.map(|thing| ("with".into(), thing))));
                }
                let about = About {
                    facts,
                    who: who.clone(),
                    among: None,
                    things: side.map(|side| event.things[side]),
                    spots: side.map(|side| event.spots[side]),
                    round: event.round,
                    cause: event.cause,
                };
                let is: Row = wanted.keys().filter_map(|name| Some((name.clone(), self.known(id, &about, name, For::Trigger)?))).collect();
                let want: Row = wanted.iter().map(|(name, want)| (name.clone(), fill(want, &|name| self.known(id, &about, name, For::Name)))).collect();
                if fit::fits(Some(&Value::Object(want)), &is) {
                    return Some(about);
                }
            }
        }
        None
    }

    /// Every nth time. With a running total: every multiple of it, and then `total` is that multiple.
    fn at_its_turn(&mut self, id: u32, key: (u8, usize, usize), trigger: &Value, mut about: About) -> Option<About> {
        let nth = trigger["nth"].as_u64().unwrap_or(1);
        let Some(run) = self.runs.get_mut(&id).filter(|_| nth > 1) else { return Some(about) };
        let total = about.facts.get("total").and_then(Value::as_f64);
        let (times, last) = run.met.entry(key).or_insert((0, total.unwrap_or(0.0) - 1.0));
        *times += 1;
        let Some(total) = total else { return (*times % nth == 0).then_some(about) };
        let multiple = fit::multiple_reached(std::mem::replace(last, total), total, nth)?;
        about.facts.insert("total".into(), json!(multiple));
        Some(about)
    }

    // ---- what the world says

    pub(super) fn tick(&mut self) {
        self.stir = false;
        self.world.step();
        for happened in self.world.happened() {
            self.cause += 1;
            match happened {
                Happened::Touch(a, b) => self.touched(a, b),
                Happened::Lands(piece) => self.about_a_thing("lands", piece, Row::new()),
                Happened::Arrives(piece) => {
                    // The end of a path. Who caught up with something isn't over.
                    let force = self.things.get(&piece).and_then(|thing| self.data.row("forces", thing.force()));
                    if force.is_some_and(|force| force["how"] == "path") {
                        self.about_a_thing("finished", piece, Row::new());
                    }
                }
                Happened::Leaves(piece, edge) => self.left(piece, edge),
            }
            self.drain();
            self.settle();
        }
        self.follow_all();
    }

    pub(super) fn about_a_thing(&mut self, on: &str, piece: u32, mut facts: Row) {
        let Some(thing) = self.things.get(&piece) else { return };
        let family = self.family(thing.run);
        if !family.iter().any(|run| self.runs[run].listens.contains(on)) {
            return;
        }
        facts.insert("thing".into(), json!(thing.name));
        let who = facts.get("name").and_then(Value::as_str).map(str::to_string);
        self.queue.push_back(Event { on: on.into(), facts, who, things: [Some(piece), None], spots: [self.spot(piece), None], scope: Some(family), ..Event::default() });
    }

    fn touched(&mut self, a: u32, b: u32) {
        let Some(one) = self.things.get(&a) else { return };
        let other = self.things.get(&b);
        if one.is_scenery() || other.is_some_and(Thing::is_scenery) {
            return;
        }
        let with = match (other, b) {
            (Some(other), _) => other.name.clone(),
            (None, WINDOW) => "window".into(),
            (None, EDGE) => "edge".into(),
            _ => return,
        };
        let mut facts = Row::new();
        facts.insert("thing".into(), json!(one.name));
        facts.insert("with".into(), json!(with));
        let mut scope = self.family(one.run);
        let theirs = other.map(|other| self.family(other.run)).unwrap_or_default();
        let strangers = !theirs.is_empty() && scope.last() != theirs.last();
        // What stands where a hand left it can be hit for ever, and nobody plays.
        let moved = self.runs.get(&self.told(one.run)).is_some_and(|outer| self.hands > outer.touched);
        let played = other.is_some_and(|other| moved && !strangers && (self.is_in_a_hand(one) || self.is_in_a_hand(other))).then_some(one.run);
        if strangers {
            // Two moments met. Other rows may be waiting for just that, so the app is told, once a second at most.
            let kinds = (one.plays.clone(), other.map(|other| other.plays.clone()).unwrap_or_default());
            let kinds = if kinds.0 <= kinds.1 { kinds } else { (kinds.1, kinds.0) };
            if self.met.get(&kinds).is_none_or(|at| self.now >= at + 1_000_000) {
                let test = [one.run, other.map_or(one.run, |other| other.run)].iter().any(|run| self.runs.get(run).is_some_and(|run| run.test));
                let facts = json!({"thing": kinds.0, "with": kinds.1, "it": a, "other": b});
                let facts = if one.plays == kinds.0 { facts } else { json!({"thing": kinds.0, "with": kinds.1, "it": b, "other": a}) };
                self.out.push(json!({"c": "tell", "word": "touch", "facts": facts, "test": test}));
                let now = self.now;
                self.met.retain(|_, at| now < *at + 1_000_000);
                self.met.insert(kinds, now);
            }
        }
        scope.extend(theirs);
        scope.sort_unstable();
        scope.dedup();
        if scope.iter().any(|run| self.runs[run].listens.contains("touch")) {
            let pieces = [Some(a), other.map(|other| other.piece)];
            let spots = pieces.map(|piece| piece.and_then(|piece| self.spot(piece)));
            self.queue.push_back(Event { on: "touch".into(), facts, things: pieces, spots, scope: Some(scope), ..Event::default() });
        }
        if let Some(run) = played {
            self.is_played_with(run);
        }
    }

    /// Does it go where somebody's pointer or keys send it?
    fn is_in_a_hand(&self, thing: &Thing) -> bool {
        matches!(thing.along, Some(Along::Pointer(..))) || self.world.follows_a_hand(thing.piece)
    }

    /// A thing went past an edge. If nobody brings it back, it is gone.
    fn left(&mut self, piece: u32, edge: Edge) {
        let Some(thing) = self.things.get_mut(&piece) else { return };
        thing.past = true;
        let run = thing.run;
        let at = self.world.pose(piece).map_or([0.0; 2], |pose| pose.at);
        let owner = self.family(run).iter().find_map(|run| self.owner_of(*run, edge, at));
        let mut facts = Row::new();
        let side = match edge {
            Edge::Left => "left",
            Edge::Right => "right",
            Edge::Top => "top",
            Edge::Bottom => "bottom",
        };
        // Somebody's edge has two names.
        facts.insert("past".into(), if owner.is_some() { json!([side, "my-edge"]) } else { json!(side) });
        facts.extend(owner.map(|owner| ("name".into(), json!(owner))));
        self.about_a_thing("leaves", piece, facts);
        self.drain();
        if self.things.get(&piece).is_some_and(|thing| thing.past) {
            self.gone(piece);
        }
    }

    /// Where something is that an event names: a piece, or a box on the screen.
    pub(super) fn spot_of(&self, value: &Value) -> Option<Spot> {
        if let Some(piece) = value.as_u64() {
            return self.spot(piece as u32);
        }
        let ends: Vec<f32> = value.as_array()?.iter().filter_map(Value::as_f64).map(|end| end as f32).collect();
        match ends.as_slice() {
            [x, y] => Some(Spot { at: [*x, *y], size: [0.0; 2] }),
            [x, y, wide, tall] => Some(Spot { at: [x + wide / 2.0, y + tall / 2.0], size: [*wide, *tall] }),
            _ => None,
        }
    }
}

/// Takes the event's name out of what somebody says.
fn what_happened(facts: &mut Row) -> Option<String> {
    let on = facts.remove("on")?.as_str()?.trim().to_lowercase();
    (!on.is_empty()).then_some(on)
}

fn waits_for(trigger: &Value, event: &Event) -> bool {
    trigger["on"].as_str().is_some_and(|on| on.eq_ignore_ascii_case(&event.on))
}

fn asks_for_a_name(value: &Value) -> bool {
    match value {
        Value::String(text) => names_in(text).contains(&"name"),
        Value::Array(list) => list.iter().any(asks_for_a_name),
        _ => false,
    }
}
