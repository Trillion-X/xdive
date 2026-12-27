//! Steps that change, move or stop what is already there.

use std::sync::Arc;

use serde_json::{json, Value};

use super::boxes::number;
use super::place::{heads_for, moves, Put};
use super::things::{rounded, New, Way};
use super::{ms, us, About, Stage, What};
use crate::check::as_number;
use crate::data::Row;
use crate::forces::{Change, Goal};
use crate::needs;

impl Stage {
    pub(super) fn change(&mut self, id: u32, name: &str, filled: &Row, about: &Arc<About>, repeats: bool) {
        if self.is_the_apps(name) {
            self.app(id, name, filled, about, false);
            return;
        }
        let pieces = self.named(id, about, name);
        let mut with = filled.get("with").and_then(Value::as_object).cloned().unwrap_or_default();
        if let Some(many) = with.remove("many") {
            self.change_many(&pieces, &many);
        }
        self.works(pieces.len());
        let motion = filled.get("move").and_then(Value::as_str);
        // How long the change takes. With `every`, `for` says how long to go on, so each one takes its own time.
        let takes = filled.get("for").filter(|_| !repeats).and_then(Value::as_f64);
        let takes = takes.or_else(|| self.motion_ms(motion?));
        for piece in pieces.into_iter().filter(|piece| self.things.contains_key(piece)).collect::<Vec<_>>() {
            if !with.is_empty() || filled.contains_key("where") {
                self.change_with(piece, &with, about, filled.get("where"), takes);
            }
            if let Some(into) = filled.get("into").and_then(Value::as_str) {
                self.turn_into(piece, into, takes);
            }
            // “Stay” is the one thing that is about the thing itself: what would have left stays.
            if filled.get("for").is_some_and(|stay| stay == "stay") && !repeats {
                self.over_at(piece, None);
            }
            if let Some(motion) = motion.filter(|_| self.things.get(&piece).is_some_and(|thing| thing.is_drawn())) {
                self.out.push(json!({"c": "move", "piece": piece, "move": motion, "ms": takes}));
            }
        }
    }

    fn motion_ms(&self, motion: &str) -> Option<f64> {
        self.data.row("motions", motion)?["ms"].as_f64()
    }

    /// More or fewer of the same: "+1", "-1" or how many there should be.
    fn change_many(&mut self, pieces: &[u32], many: &Value) {
        let (Some(last), Some(by)) = (pieces.last().copied(), number(many)) else { return };
        let adds = many.as_str().is_some_and(|many| many.trim().starts_with(['+', '-']));
        let there = pieces.len() as f64;
        let wanted = if adds { there + by } else { by }.clamp(0.0, self.data.most("with.many")).round() as usize;
        if wanted > pieces.len() {
            let Some(thing) = self.things.get(&last) else { return };
            let lasts = thing.over.map(|(at, _)| at.saturating_sub(self.now));
            let mut filled = (*thing.filled).clone();
            // They come as the others are now, not as the first one came long ago.
            filled.insert("with".into(), Value::Object((*thing.with).clone()));
            let (kind, what) = thing.plays.split_once(':').map_or((thing.kind.clone(), thing.words.clone()), |(kind, what)| (kind.into(), what.into()));
            let new = New { run: thing.run, kind, what, name: thing.name.clone(), step: thing.step.clone(), filled: Arc::new(filled), about: thing.about.clone(), lasts, due: self.now };
            self.show(&new, wanted - pieces.len(), Some(last), &[]);
        }
        for piece in pieces.iter().skip(wanted).rev() {
            self.leave(*piece, None);
        }
    }

    /// Changes the settings of one piece. "+0.05" adds, "-1" takes away.
    pub(super) fn change_with(&mut self, piece: u32, with: &Row, about: &Arc<About>, place: Option<&Value>, takes: Option<f64>) {
        // Faster, slower or louder, the sound of a video would no longer be what the picture is.
        if ["speed", "loud", "cut"].iter().any(|name| with.contains_key(*name)) {
            let voice = self.things.get_mut(&piece).and_then(|thing| thing.voice.take());
            self.hush_voice(voice);
        }
        let Some(thing) = self.things.get(&piece) else { return };
        let (run, group, drawn, effect) = (thing.run, thing.group, thing.is_drawn(), thing.kind == "effect");
        if let Some(many) = with.get("many") {
            let all: Vec<u32> = self.things.values().filter(|thing| thing.group == group).map(|thing| thing.piece).collect();
            self.change_many(&all, many);
        }
        let Some(thing) = self.things.get(&piece) else { return };
        let may_move = self.runs.get(&run).is_some_and(|run| run.may_move);
        let mut now = (*thing.with).clone();
        let mut new = Row::new();
        for (name, value) in with.iter().filter(|(name, _)| *name != "many") {
            if name == "force" && self.calm && !may_move {
                continue;
            }
            let limit = format!("with.{name}");
            let adds = value.as_str().filter(|value| value.trim().starts_with(['+', '-'])).and_then(|_| number(value));
            let value = match adds {
                Some(by) => {
                    let is = if name == "size" { Some(f64::from(thing.size[0] / self.across())) } else { now.get(name).and_then(Value::as_f64) };
                    let (least, most) = self.data.range(&limit);
                    // Sums of small numbers must not end in a tail of nines.
                    let sum = ((is.or(self.data.start(&limit).as_f64()).unwrap_or(0.0) + by) * 1e6).round() / 1e6;
                    as_number(sum.clamp(least, most))
                }
                None => value.clone(),
            };
            now.insert(name.clone(), value.clone());
            new.insert(name.clone(), value);
        }
        if new.is_empty() && place.is_none() {
            return;
        }
        let mut told = json!({"c": "change", "piece": piece});
        if !drawn {
            if let Some(thing) = self.things.get_mut(&piece) {
                thing.with = Arc::new(now);
            }
            told["with"] = Value::Object(new);
            self.out.push(told);
            return;
        }

        let was_moving = moves(self.data.row("forces", thing.force()).unwrap_or(&Value::Null));
        let mut step = (*thing.filled).clone();
        step.insert("with".into(), Value::Object(now.clone()));
        if let Some(place) = place {
            step.insert("where".into(), place.clone());
        }
        let mut change = Change::default();
        let mut size = thing.size;
        if new.contains_key("size") {
            let wide = self.share(needs::size(&self.data, &step));
            size = [wide, size[1] * wide / size[0].max(0.001)];
            change.size = Some(size);
            told["size"] = if thing.kind == "words" { json!([size[0], null]) } else { json!(rounded(&size)) };
        }
        change.force = new.get("force").and_then(Value::as_str).map(str::to_string);
        change.speed = new.get("speed").and_then(Value::as_f64).map(|speed| speed as f32);
        let moving = moves(now.get("force").and_then(Value::as_str).and_then(|force| self.data.row("forces", force)).unwrap_or(&Value::Null));
        let elsewhere = place.is_some() || new.contains_key("place") || new.contains_key("beside");
        let mut put = (elsewhere || (moving && !was_moving)).then(|| self.put(run, about, &step, if effect { [0.0; 2] } else { size }, None));
        let force = now.get("force").and_then(Value::as_str).and_then(|force| self.data.row("forces", force)).unwrap_or(&Value::Null);
        // “Now follow that one”: it turns there from where it is.
        let mut way = None;
        let turns = elsewhere && was_moving && heads_for(force);
        if let (true, Some(put), Some(spot)) = (turns, put.as_mut(), self.spot(piece)) {
            put.goal = put.goal.take().or(Some(Goal::Point(put.at)));
            put.at = spot.at;
        } else if let (Some(put), false, Some(ms)) = (put.as_mut().filter(|_| elsewhere), moving, takes.filter(|ms| *ms > 0.0)) {
            // It has time to get there. The frame says where it is on its way.
            let from = self.spot(piece).map_or(put.at, |spot| spot.at);
            way = Some(Way { from, to: put.at, began: self.now, takes: us(ms) });
            told["goes"] = json!(true);
            put.at = from;
        } else if let Some(put) = put.as_ref().filter(|_| elsewhere) {
            change.at = Some(put.at);
            told["at"] = json!(rounded(&put.at));
            if place.is_some() && effect && put.place[2] >= 1.0 && put.place[3] >= 1.0 {
                size = [put.place[2], put.place[3]];
                told["box"] = json!(rounded(&put.place));
            }
        }
        if let Some(takes) = takes {
            told["ms"] = json!(takes);
        }
        if moving != was_moving {
            told["moves"] = json!(moving);
        }
        let Some(thing) = self.things.get_mut(&piece) else { return };
        thing.with = Arc::new(now);
        thing.size = size;
        if let Some(put) = put.as_ref().filter(|_| elsewhere) {
            thing.at = put.at;
            thing.along.clone_from(&put.along);
            if let Some(place) = place {
                Arc::make_mut(&mut thing.filled).insert("where".into(), place.clone());
            }
            thing.past = false;
            thing.way = way;
        }
        if moving {
            thing.along = None;
        }
        if turns {
            if let Some(put) = &put {
                self.world.remove(piece);
                self.enter_world(piece, put, None);
            }
        } else if self.world.pose(piece).is_some() {
            self.world.change(piece, change);
        } else if let Some(put) = put.filter(|_| moving) {
            // Words and lights stand outside the world until something moves them.
            let at = thing.at;
            self.enter_world(piece, &Put { at, ..put }, None);
        }
        self.stir = true;
        let quiet = ["size", "place", "beside"];
        let settings: Row = new.into_iter().filter(|(name, _)| !quiet.contains(&name.as_str())).collect();
        if !settings.is_empty() {
            told["with"] = Value::Object(settings);
        }
        self.out.push(told);
    }

    /// Other words or another picture, after a box or a blank changed.
    pub(super) fn rename(&mut self, piece: u32, now: &Row) {
        let Some(thing) = self.things.get_mut(&piece) else { return };
        if let Some(words) = now.get("text").and_then(Value::as_str).filter(|words| *words != thing.words && thing.kind == "words") {
            thing.words = words.into();
            self.out.push(json!({"c": "change", "piece": piece, "words": words}));
        }
        let Some(play) = now.get("play").and_then(Value::as_str).filter(|play| *play != thing.plays) else { return };
        let Some((kind, name)) = play.split_once(':').filter(|(kind, _)| *kind == thing.kind) else { return };
        if thing.name == thing.plays {
            thing.name = play.into();
        }
        thing.plays = play.into();
        self.out.push(json!({"c": "change", "piece": piece, "kind": kind, "name": name.trim()}));
        self.look_as(piece, play);
    }

    /// A picture that turns into another one may look the other way.
    fn look_as(&mut self, piece: u32, play: &str) {
        let Some((kind, name)) = play.split_once(':') else { return };
        let word = self.looks_of(kind, name.trim()).to_string();
        self.world.looks(piece, &word);
    }

    /// The same thing, but another picture: clay that becomes a snail.
    fn turn_into(&mut self, piece: u32, play: &str, takes: Option<f64>) {
        let Some(thing) = self.things.get_mut(&piece) else { return };
        let Some((kind, name)) = play.split_once(':').filter(|(kind, _)| *kind == thing.kind && thing.kind != "words" && !thing.is_heard()) else { return };
        if thing.name == thing.plays {
            thing.name = play.into();
        }
        thing.plays = play.into();
        self.out.push(json!({"c": "change", "piece": piece, "kind": kind, "name": name.trim(), "into": true, "ms": takes}));
        self.look_as(piece, play);
    }

    // ---- stop

    pub(super) fn stop_thing(&mut self, id: u32, name: &str, filled: &Row, about: &Arc<About>) {
        if self.is_the_apps(name) {
            self.app(id, name, filled, about, true);
            return;
        }
        let motion = filled.get("leave").or(filled.get("move")).and_then(Value::as_str);
        for piece in self.named(id, about, name) {
            self.leave(piece, motion);
        }
        // What comes again and again under this name comes no more.
        let family = self.family(id);
        self.later.retain(|_, what| !matches!(what, What::Step { run, again: Some(again), .. } if again.name == name && family.contains(run)));
        let inside: Vec<u32> = self.runs.iter().filter(|(_, run)| run.parent == Some(id) && run.name == name).map(|(id, _)| *id).collect();
        for run in inside {
            self.end(run, "ended");
        }
        self.unsettled = true;
    }

    // ---- what belongs to the app

    pub(super) fn is_the_apps(&self, name: &str) -> bool {
        self.data.is_one_of("app-things", name.split_once(':').map_or(name, |(thing, _)| thing))
    }

    fn app(&mut self, id: u32, name: &str, filled: &Row, about: &Arc<About>, gone: bool) {
        let motion = filled.get("move").or(filled.get("leave").filter(|_| gone)).and_then(Value::as_str);
        let long = filled.get("for").and_then(Value::as_f64).or_else(|| self.motion_ms(motion?));
        // `cursor:Juno` is the cursor of Juno.
        let (thing, who) = self.whose(name, about.who.as_deref());
        self.out.push(json!({"c": "app", "run": self.told(id), "thing": thing, "who": who,
            "move": motion, "with": filled.get("with"), "for": long, "gone": gone}));
        if let Some(long) = long {
            // The moment is not over before this is.
            self.wait(self.now + us(long), What::Chosen { run: id, steps: Arc::new(Value::Null), about: about.clone() });
        }
        // A nod is over by itself. Everything else goes back at the end.
        if gone || filled.contains_key("with") {
            let name = about.who.as_ref().filter(|_| !name.contains(':')).map_or(name.to_string(), |who| format!("{name}:{who}"));
            if let Some(run) = self.runs.get_mut(&id) {
                run.app.insert(name);
            }
        }
    }

    pub(super) fn app_back(&mut self, id: u32) {
        let Some(run) = self.runs.get_mut(&id) else { return };
        for name in std::mem::take(&mut run.app) {
            let (thing, who) = self.whose(&name, None);
            self.out.push(json!({"c": "app", "run": self.told(id), "thing": thing, "who": who, "back": true}));
        }
    }

    fn whose(&self, name: &str, who: Option<&str>) -> (String, String) {
        match name.split_once(':') {
            Some((thing, who)) => (thing.into(), who.into()),
            None => (name.into(), who.unwrap_or(&self.me).into()),
        }
    }

    /// How long from now until everything of a run has left. None: something stays.
    pub fn lasts(&self, id: u32) -> Option<f64> {
        let own = |run: u32| self.family(run).contains(&id);
        if self.settings.iter().any(|setting| own(setting.run)) || self.things.values().any(|thing| thing.stays && own(thing.run)) {
            return None;
        }
        let ends = self.later.iter().filter(|(_, what)| match what {
            What::Over { piece } => self.things.get(piece).is_some_and(|thing| own(thing.run)),
            What::Step { run, .. } | What::Chosen { run, .. } => own(*run),
            _ => false,
        });
        ends.map(|((at, _), _)| ms(at.saturating_sub(self.now))).reduce(f64::max).or(Some(0.0))
    }
}
