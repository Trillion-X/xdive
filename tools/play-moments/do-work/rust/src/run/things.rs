//! Everything that is on the stage or can be heard: how it comes, where it is, how it goes.

use std::sync::Arc;

use serde_json::{json, Value};

use super::place::{moves, Along, Put};
use super::{ms, us, About, Pointer, Spot, Stage, Us, What};
use crate::data::Row;
use crate::fit::{plain, same_words};
use crate::forces::{Body, Change, Shape};
use crate::needs;

pub(super) struct Thing {
    pub piece: u32,
    pub run: u32,
    /// What others call it.
    pub name: String,
    /// `picture:gold-coin`. For words: `words`.
    pub plays: String,
    pub kind: String,
    /// The step it came from, before and after its names were filled in.
    pub step: Arc<Row>,
    pub filled: Arc<Row>,
    pub about: Arc<About>,
    /// Its settings now, with every change since.
    pub with: Arc<Row>,
    pub words: String,
    pub at: [f32; 2],
    pub size: [f32; 2],
    pub front: u32,
    pub along: Option<Along>,
    /// The first piece of the same step.
    pub group: u32,
    /// Until the moment ends.
    pub stays: bool,
    /// Nobody said how long, and only the player knows when a video is over.
    pub open_end: bool,
    /// The sound of a video, which stops with it (voice.rs).
    pub voice: Option<u32>,
    pub over: Option<(Us, u64)>,
    /// On its way to another place.
    pub way: Option<Way>,
    /// It just went past an edge.
    pub past: bool,
    /// The player draws it as in a mirror.
    pub flip: bool,
    /// What the frame said last.
    pub drawn_at: Option<[f32; 3]>,
}

impl Thing {
    pub fn is_heard(&self) -> bool {
        matches!(self.kind.as_str(), "sound" | "song")
    }

    pub fn is_drawn(&self) -> bool {
        !self.is_heard()
    }

    /// What is behind everything touches nothing.
    pub fn is_scenery(&self) -> bool {
        self.with.get("depth").and_then(Value::as_f64).is_some_and(|depth| depth < 0.0)
    }

    pub fn force(&self) -> &str {
        self.with.get("force").and_then(Value::as_str).unwrap_or("still")
    }
}

#[derive(Clone, Copy, Debug)]
pub(super) struct Way {
    pub from: [f32; 2],
    pub to: [f32; 2],
    pub began: Us,
    pub takes: Us,
}

impl Way {
    /// Sets off softly and arrives softly.
    fn at(&self, now: Us) -> [f32; 2] {
        let part = (now.saturating_sub(self.began) as f32 / self.takes.max(1) as f32).min(1.0);
        let part = part * part * (3.0 - 2.0 * part);
        [0, 1].map(|side| self.from[side] + (self.to[side] - self.from[side]) * part)
    }
}

/// A thing that is about to be made.
pub(super) struct New {
    pub run: u32,
    pub kind: String,
    pub what: String,
    pub name: String,
    pub step: Arc<Row>,
    pub filled: Arc<Row>,
    pub about: Arc<About>,
    /// None: it stays.
    pub lasts: Option<Us>,
    pub due: Us,
}

impl Stage {
    pub(super) fn next_piece(&mut self) -> u32 {
        self.last_piece += 1;
        self.last_piece
    }

    /// Shows `many` pieces of one step. `after`: they join pieces that are there already. `back`: where they were before.
    pub(super) fn show(&mut self, new: &New, many: usize, after: Option<u32>, back: &[[f32; 2]]) {
        let filled = &new.filled;
        let mut with = filled.get("with").and_then(Value::as_object).cloned().unwrap_or_default();
        let effect = new.kind == "effect";
        let forces = with.get("force").and_then(Value::as_str).and_then(|force| self.data.row("forces", force)).cloned().unwrap_or(Value::Null);
        let words = new.kind == "words";
        let may_move = self.runs.get(&new.run).is_some_and(|run| run.may_move);
        let mut many = many;
        if self.calm && moves(&forces) && !may_move {
            // For someone who wants no motion one thing stands still. What they play themselves may move.
            with.remove("force");
            with.remove("many");
            many = 1;
        }
        let moving = with.contains_key("force") && moves(&forces) && !effect;
        let drawn = self.things.values().filter(|thing| thing.is_drawn()).count();
        many = many.min(self.most("things").saturating_sub(drawn));
        let depth = with.get("depth").and_then(Value::as_f64).unwrap_or(0.0);
        let group = after.and_then(|piece| self.things.get(&piece)).map(|thing| thing.group);
        let mut before = after;
        let mut first = group;
        let calmed = {
            let mut step = (**filled).clone();
            step.insert("with".into(), Value::Object(with.clone()));
            step
        };
        for nth in 0..many {
            let piece = self.next_piece();
            let mut size = self.size_of(filled, &new.kind, &new.what);
            // Light and damage may reach over the edge: their place is a point.
            let mut put = self.put(new.run, &new.about, &calmed, if effect { [0.0; 2] } else { size }, before);
            if let Some(at) = back.get(nth).filter(|_| !moving && put.along.is_none()) {
                put.at = *at;
            }
            if effect {
                size = if put.place[2] >= 1.0 && put.place[3] >= 1.0 { [put.place[2], put.place[3]] } else { [size[0], size[0]] };
            }
            let thing = Thing {
                piece,
                run: new.run,
                name: new.name.clone(),
                plays: if words { new.kind.clone() } else { format!("{}:{}", new.kind, new.what) },
                kind: new.kind.clone(),
                step: new.step.clone(),
                filled: new.filled.clone(),
                about: new.about.clone(),
                with: Arc::new(with.clone()),
                words: if words { new.what.clone() } else { String::new() },
                at: put.at,
                size,
                // Near things cover far ones, and new ones cover old ones.
                front: ((depth.clamp(-1.0, 1.0) + 1.0) * 1000.0) as u32 * 1_000_000 + piece % 1_000_000,
                along: put.along.clone(),
                group: *first.get_or_insert(piece),
                stays: new.lasts.is_none(),
                open_end: new.lasts.is_none() && !filled.contains_key("for"),
                voice: None,
                over: None,
                way: None,
                past: false,
                flip: false,
                drawn_at: None,
            };
            self.things.insert(piece, thing);
            // What stands behind everything is scenery: nothing bounces off it.
            if !words && !effect && depth >= 0.0 || moving {
                self.enter_world(piece, &put, before);
            }
            if let Some(lasts) = new.lasts {
                self.over_at(piece, Some(new.due + lasts));
            }
            let at = self.spot(piece).map_or(put.at, |spot| spot.at);
            if let Some(thing) = self.things.get_mut(&piece) {
                thing.at = at;
            }
            self.tell_show(new, piece, at, moving || put.along.is_some(), &put);
            // Ten of the same video are heard once.
            let voice = if nth == 0 { self.voice(new, piece) } else { None };
            if let Some(thing) = self.things.get_mut(&piece) {
                thing.voice = voice;
            }
            before = Some(piece);
        }
        self.unsettled = true;
    }

    /// The word for the part of the screen it is in.
    pub(super) fn place_of<'a>(&'a self, thing: &'a Thing) -> &'a str {
        let usual = self.runs.get(&thing.run).and_then(|run| run.row["where"].as_str());
        thing.filled.get("where").and_then(Value::as_str).or(usual).unwrap_or_default()
    }

    fn tell_show(&mut self, new: &New, piece: u32, at: [f32; 2], moving: bool, put: &Put) {
        let thing = &self.things[&piece];
        let words = thing.kind == "words";
        let force = self.data.row("forces", thing.force()).unwrap_or(&Value::Null);
        let place = self.place_of(thing).to_string();
        let own = self.data.row_of(&thing.kind, &new.what).filter(|_| !words).and_then(|row| row.get("move"));
        let mut show = json!({
            "c": "show", "piece": piece, "run": self.told(new.run), "thing": thing.name, "kind": thing.kind,
            "at": rounded(&at), "size": if words { json!([thing.size[0], null]) } else { json!(rounded(&thing.size)) },
            "front": thing.front, "move": new.filled.get("move").or(own).unwrap_or(self.data.start("move")),
            "with": *thing.with, "moves": moving, "taps": self.takes_clicks(thing),
            "who": self.hand_of(&new.about), "where": place,
            "for": new.lasts.map_or(json!("stay"), |lasts| json!(ms(lasts))),
            // One for the whole moment: a crack and the gold that fills it follow the same lines.
            "seed": (self.seed ^ u64::from(new.run).wrapping_mul(0x9E37_79B9)) & 0xFFFF_FFFF,
        });
        if let Some(more) = show.as_object_mut() {
            if words {
                more.insert("words".into(), json!(thing.words));
            } else {
                more.insert("name".into(), json!(new.what));
            }
            if thing.kind == "effect" {
                // On a point, such as where something was dropped, it has the whole screen around that point.
                let place = if put.place[2] >= 1.0 && put.place[3] >= 1.0 { put.place } else { [0.0, 0.0, self.wide, self.tall] };
                more.insert("box".into(), json!(rounded(&place)));
            }
            if put.ground == crate::forces::Ground::Windows {
                more.insert("ground".into(), json!("windows"));
            }
            if self.coming_back {
                more.insert("back".into(), json!(true));
                more.insert("move".into(), Value::Null);
            }
            if force["keys"] == true || self.family(new.run).iter().any(|run| self.runs[run].listens.contains("key")) {
                more.insert("keys".into(), json!(true));
            }
        }
        self.out.push(show);
    }

    /// How big, in points. Words are as tall as they need, so theirs is only a guess to place them by.
    pub(super) fn size_of(&self, filled: &Row, kind: &str, what: &str) -> [f32; 2] {
        let wide = self.share(needs::size(&self.data, filled));
        if kind == "words" {
            return [wide, wide * 0.3];
        }
        [wide, wide / self.wide_by_tall(kind, what)]
    }

    fn wide_by_tall(&self, kind: &str, what: &str) -> f32 {
        let own = self.data.row_of(kind, what).map(|row| &row["wide_by_tall"]).filter(|shape| !shape.is_null());
        let shape = own.unwrap_or(&self.data.limit("wide-by-tall")["value"][kind]);
        // A picture of the screen has the shape of the screen it stands on.
        if shape == "screen" {
            return self.wide / self.tall;
        }
        let shape = shape.as_f64().or_else(|| Some(shape[0].as_f64()? / shape[1].as_f64()?)).unwrap_or(1.0) as f32;
        if shape.is_finite() && shape > 0.01 { shape.min(100.0) } else { 1.0 }
    }

    pub(super) fn enter_world(&mut self, piece: u32, put: &Put, before: Option<u32>) {
        let Some(thing) = self.things.get(&piece) else { return };
        let what = thing.plays.split_once(':').map_or("", |(_, what)| what);
        let row = self.data.row_of(&thing.kind, what).unwrap_or(&Value::Null);
        let material = thing.with.get("material").and_then(Value::as_str).and_then(|material| self.data.row("materials", material)).unwrap_or(&Value::Null);
        let number = |name: &str, left_out: f64| material[name].as_f64().or(row[name].as_f64()).unwrap_or(left_out) as f32;
        let body = Body {
            piece,
            thing: thing.name.clone(),
            force: thing.force().to_string(),
            at: put.at,
            size: thing.size,
            // Most emoji are round enough to roll.
            shape: if row["shape"] == "box" { Shape::Box } else { Shape::Round },
            speed: thing.with.get("speed").and_then(Value::as_f64).unwrap_or(1.0) as f32,
            place: put.place,
            ground: put.ground,
            leader: before.or(put.leader),
            goal: put.goal.clone(),
            who: self.hand_of(&thing.about),
            front: thing.front,
            weight: number("weight", 1.0),
            bounce: number("bounce", 0.3),
            open: self.open_edges(thing),
            keep: put.keep,
        };
        self.world.add(body);
        let looks = self.looks_of(&thing.kind, what).to_string();
        self.world.looks(piece, &looks);
        self.stir = true;
    }

    /// Which way the picture looks, as it was drawn: the word in its own row, or the list its emoji stands in.
    pub(super) fn looks_of<'a>(&'a self, kind: &str, what: &str) -> &'a str {
        if let Some(word) = self.data.row_of(kind, what).and_then(|row| row["looks"].as_str()) {
            return word;
        }
        // Who it is and what color it has makes no difference to which way it goes.
        let plain = |emoji: &str| emoji.replace(['\u{fe0f}', '\u{1f3fb}', '\u{1f3fc}', '\u{1f3fd}', '\u{1f3fe}', '\u{1f3ff}'], "").replace("\u{200d}\u{2642}", "").replace("\u{200d}\u{2640}", "");
        let what = plain(what);
        let lists = self.data.row("emoji", "looks").and_then(Value::as_object).into_iter().flatten();
        lists.filter(|(word, _)| *word != "words").find(|(_, emoji)| emoji.as_str().is_some_and(|emoji| emoji.split(' ').any(|one| plain(one) == what))).map_or("", |(word, _)| word.as_str())
    }

    /// Does anything in its moment listen for a hand on it?
    pub(super) fn takes_clicks(&self, thing: &Thing) -> bool {
        let about_it = |trigger: &Value| {
            let hand = trigger["on"].as_str().is_some_and(|on| self.data.is_one_of("taps", on));
            // Only what has a little cross can be closed. A click on anything else belongs to the window behind it.
            let there = trigger["on"] != "close" || matches!(thing.kind.as_str(), "card" | "video");
            hand && there && (trigger["if"]["thing"].is_null() || fits_a_name(&trigger["if"]["thing"], thing))
        };
        self.family(thing.run).iter().any(|run| {
            let row = &self.runs[run].row;
            let listens = row["while"].as_array().into_iter().flatten().flat_map(|listens| listens["when"].as_array().into_iter().flatten());
            listens.chain(row["ends"].as_array().into_iter().flatten()).any(about_it)
        })
    }

    /// Where a piece is right now.
    pub(super) fn spot(&self, piece: u32) -> Option<Spot> {
        let thing = self.things.get(&piece).filter(|thing| thing.is_drawn())?;
        Some(Spot { at: self.world.pose(piece).map_or(thing.at, |pose| pose.at), size: thing.size })
    }

    /// Pieces by name, in this moment, then in those it plays inside of. `picture:coffee` may be anywhere on the stage.
    pub(super) fn named(&self, id: u32, about: &About, name: &str) -> Vec<u32> {
        if let Some(side) = ["it", "other"].iter().position(|side| *side == name) {
            return about.things[side].filter(|piece| self.things.contains_key(piece)).into_iter().collect();
        }
        let is = |thing: &&Thing| thing.name == name || thing.plays == name;
        for run in self.family(id) {
            let own: Vec<u32> = self.things.values().filter(|thing| thing.run == run).filter(is).map(|thing| thing.piece).collect();
            if !own.is_empty() {
                return own;
            }
        }
        if name.contains(':') { self.things.values().filter(is).map(|thing| thing.piece).collect() } else { Vec::new() }
    }

    // ---- how it goes

    /// Sets, moves or takes away the end of a piece.
    pub(super) fn over_at(&mut self, piece: u32, at: Option<Us>) {
        let key = at.map(|at| (at, self.wait(at, What::Over { piece })));
        let Some(thing) = self.things.get_mut(&piece) else { return };
        thing.stays = at.is_none();
        thing.open_end &= at.is_none();
        if let Some(old) = std::mem::replace(&mut thing.over, key) {
            self.later.remove(&old);
        }
    }

    pub(super) fn time_is_over(&mut self, piece: u32) {
        self.finished(piece);
        self.drain();
        // Whoever heard it may have given it more time.
        if self.things.get(&piece).is_some_and(|thing| thing.over.is_some_and(|(at, _)| at <= self.now)) {
            self.leave(piece, None);
        }
    }

    pub(super) fn finished(&mut self, piece: u32) {
        self.about_a_thing("finished", piece, Row::new());
    }

    /// The player says a video is over, or the person closed a card.
    pub(super) fn came_to_its_end(&mut self, piece: u32) {
        if self.things.get(&piece).is_some_and(|thing| thing.open_end || thing.is_heard() || thing.kind != "video") {
            self.leave(piece, None);
        }
    }

    /// Sends a piece away, with the motion of the step, its own, its material's, or its row's.
    pub(super) fn leave(&mut self, piece: u32, motion: Option<&str>) {
        let Some(thing) = self.things.remove(&piece) else { return };
        if let Some(key) = thing.over {
            self.later.remove(&key);
        }
        self.unsettled = true;
        if thing.is_heard() {
            // Only a length of its own ends by itself. Cut short, it must be told.
            let cut = thing.filled.get("for").is_some_and(Value::is_number) && !thing.filled.contains_key("every");
            let ended = thing.over.is_some_and(|(at, _)| at <= self.now) && !cut;
            if !ended {
                self.out.push(json!({"c": "hush", "piece": piece}));
            }
            return;
        }
        let material = thing.with.get("material").and_then(Value::as_str).and_then(|material| self.data.row("materials", material));
        let row = thing.plays.split_once(':').and_then(|(_, what)| self.data.row_of(&thing.kind, what));
        let said = [thing.filled.get("leave"), material.map(|row| &row["leave"]), row.map(|row| &row["leave"])];
        let own = said.into_iter().flatten().find_map(Value::as_str);
        let motion = motion.or(own).or(self.data.start("leave").as_str()).unwrap_or("fade").to_string();
        self.hush_voice(thing.voice);
        self.out.push(json!({"c": "leave", "piece": piece, "leave": motion}));
        self.world.remove(piece);
        self.stir = true;
    }

    /// It is past the edge already. Nobody sees it go.
    pub(super) fn gone(&mut self, piece: u32) {
        let Some(thing) = self.things.remove(&piece) else { return };
        if let Some(key) = thing.over {
            self.later.remove(&key);
        }
        self.hush_voice(thing.voice);
        self.out.push(json!({"c": "leave", "piece": piece, "leave": null}));
        self.world.remove(piece);
        self.unsettled = true;
        self.stir = true;
    }

    // ---- where they are

    /// What is on its way goes on, and what was put on a pointer or a thing goes along with it.
    pub(super) fn follow_all(&mut self) {
        // One after the other, oldest first: a hat on a head on a cart is where the head is now.
        let some: Vec<u32> = self.things.values().filter(|thing| thing.way.is_some() || thing.along.is_some()).map(|thing| thing.piece).collect();
        for piece in some {
            let Some(thing) = self.things.get(&piece) else { continue };
            let to = match (&thing.way, &thing.along) {
                (Some(way), _) => Some(way.at(self.now)),
                (None, Some(Along::Pointer(who, by))) => self.pointers.get(who).map(|Pointer { at, .. }| self.inside([at[0] + by[0], at[1] + by[1]], thing.size)),
                (None, Some(Along::Piece(piece, by))) => self.spot(*piece).map(|spot| [spot.at[0] + by[0], spot.at[1] + by[1]]),
                (None, None) => None,
            };
            let now = self.now;
            let Some(thing) = self.things.get_mut(&piece) else { continue };
            if thing.way.is_some_and(|way| now >= way.began + way.takes) {
                thing.way = None;
            }
            if let Some(to) = to.filter(|to| *to != thing.at) {
                thing.at = to;
                self.world.carry(piece, to);
            }
        }
    }

    pub(super) fn scale(&mut self, by: [f32; 2]) {
        let all: Vec<u32> = self.things.values().filter(|thing| thing.is_drawn()).map(|thing| thing.piece).collect();
        for piece in all {
            let Some(thing) = self.things.get_mut(&piece) else { continue };
            thing.size = [thing.size[0] * by[0], thing.size[1] * if thing.kind == "effect" { by[1] } else { by[0] }];
            thing.at = [thing.at[0] * by[0], thing.at[1] * by[1]];
            if let Some(Along::Pointer(_, off) | Along::Piece(_, off)) = &mut thing.along {
                *off = [off[0] * by[0], off[1] * by[0]];
            }
            let (at, size, words) = (thing.at, thing.size, thing.kind == "words");
            let standing = !moves(self.data.row("forces", self.things[&piece].force()).unwrap_or(&Value::Null));
            self.world.change(piece, Change { size: Some(size), at: standing.then_some(at), ..Change::default() });
            let mut change = json!({"c": "change", "piece": piece, "size": if words { json!([size[0], null]) } else { json!(rounded(&size)) }});
            if standing {
                change["at"] = json!(rounded(&at));
            }
            self.out.push(change);
        }
    }

    /// Is anything on its way to another place?
    pub(super) fn anything_goes(&self) -> bool {
        self.things.values().any(|thing| thing.way.is_some())
    }

    pub(super) fn draw_frame(&mut self) {
        self.frame.clear();
        for thing in self.things.values_mut().filter(|thing| thing.is_drawn()) {
            let pose = self.world.pose(thing.piece);
            let (at, turn, speed) = pose.map_or((thing.at, 0.0, [0.0; 2]), |pose| (pose.at, pose.turn, pose.speed));
            let awake = pose.is_some_and(|pose| pose.awake);
            let flip = pose.is_some_and(|pose| pose.flip);
            if flip != thing.flip {
                thing.flip = flip;
                self.out.push(json!({"c": "change", "piece": thing.piece, "flip": flip}));
            }
            let here = Some([at[0], at[1], turn]);
            // One that has just come to rest is said once more, so the last place is the right one.
            if awake || (thing.drawn_at.is_some() || thing.along.is_some() || thing.way.is_some()) && thing.drawn_at != here {
                let yes = |yes: bool| if yes { 1.0 } else { 0.0 };
                self.frame.extend([thing.piece as f32, at[0], at[1], turn, speed[0], speed[1], yes(awake), yes(pose.is_some_and(|pose| pose.standing))]);
                thing.drawn_at = here;
            }
        }
    }

    /// Someone switches motion off or on while things play.
    pub fn calm(&mut self, calm: bool) {
        if std::mem::replace(&mut self.calm, calm) == calm || !calm {
            return;
        }
        let mut kept = Vec::new();
        let moving: Vec<(u32, u32)> = self.things.values()
            .filter(|thing| thing.is_drawn() && moves(self.data.row("forces", thing.force()).unwrap_or(&Value::Null)))
            .filter(|thing| self.runs.get(&thing.run).is_some_and(|run| !run.may_move))
            .map(|thing| (thing.piece, thing.group)).collect();
        for (piece, group) in moving {
            if kept.contains(&group) {
                self.gone(piece);
                continue;
            }
            kept.push(group);
            let at = self.spot(piece).map(|spot| self.inside(spot.at, spot.size));
            if let (Some(thing), Some(at)) = (self.things.get_mut(&piece), at) {
                Arc::make_mut(&mut thing.with).remove("force");
                thing.at = at;
                self.world.change(piece, Change { force: Some("still".into()), at: Some(at), ..Change::default() });
                self.out.push(json!({"c": "change", "piece": piece, "at": rounded(&at)}));
            }
        }
        self.stir = true;
        self.settle();
    }

    /// How long a step's thing is there. None: until the moment ends.
    pub(super) fn length(&self, filled: &Row) -> Option<Us> {
        needs::length(&self.data, filled).map(us)
    }
}

/// Is this thing one of those an `if` names?
pub(super) fn fits_a_name(wanted: &Value, thing: &Thing) -> bool {
    match wanted {
        Value::Array(several) => several.iter().any(|one| fits_a_name(one, thing)),
        one => one.as_str().is_some_and(|one| [&thing.name, &thing.plays].iter().any(|name| may_become(one, name))),
    }
}

/// `{name}-ball` may become `Juno-ball`, but never `flag`. Without curly brackets the words have to be the same.
fn may_become(words: &str, name: &str) -> bool {
    let Some((before, rest)) = words.split_once('{') else { return same_words(words, name) };
    let (before, after, name) = (plain(before), plain(rest.rsplit_once('}').map_or("", |(_, after)| after)), plain(name));
    name.len() >= before.len() + after.len() && name.starts_with(&before) && name.ends_with(&after)
}

/// Hundredths of a point are enough for a command.
pub(super) fn rounded(points: &[f32]) -> Vec<f64> {
    points.iter().map(|point| (f64::from(*point) * 100.0).round() / 100.0).collect()
}
