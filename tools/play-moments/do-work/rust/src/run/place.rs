//! Where things go: a place on the screen, a spot in it, somebody's own edge, a thing, a pointer.

use serde_json::{json, Value};

use super::boxes::number;
use super::things::{fits_a_name, Thing};
use super::{About, Spot, Stage};
use crate::check::names_in;
use crate::data::Row;
use crate::forces::{Edge, Goal, Ground};
use crate::needs;

/// What a thing goes along with, and how far from it.
#[derive(Clone, Debug, PartialEq)]
pub(super) enum Along {
    Pointer(String, [f32; 2]),
    Piece(u32, [f32; 2]),
}

/// Where a thing is put.
#[derive(Clone, Debug)]
pub(super) struct Put {
    pub at: [f32; 2],
    /// Left, top, wide, tall of its place.
    pub place: [f32; 4],
    pub ground: Ground,
    pub goal: Option<Goal>,
    pub leader: Option<u32>,
    pub along: Option<Along>,
    /// Safe playable area `[left, top, right, bottom]` for things a player must reach.
    pub keep: Option<[f32; 4]>,
}

/// A place of `places.json`, in points.
struct Room {
    place: [f32; 4],
    ground: Ground,
    /// It is a point and not a part of the screen: a cursor, an icon, the thing it is about.
    spot: bool,
    /// How far things stand beside that point, so they don't cover it.
    beside: Option<[f32; 2]>,
    pointer: Option<String>,
}

impl Stage {
    fn room(&self, id: u32, about: &About, step: &Row) -> Room {
        let run = self.runs.get(&id);
        let usual = run.map_or(&Value::Null, |run| &run.row["where"]);
        // `cursor:Juno` is the place `cursor` of Juno.
        let (place, somebody) = self.somebodys(step.get("where").unwrap_or(usual).as_str().unwrap_or_default());
        let row = self.data.row("places", place).unwrap_or(&Value::Null);
        let ground = match row["ground"].as_str() {
            Some("edge") => Ground::Edge,
            Some("windows") => Ground::Windows,
            _ => Ground::None,
        };
        let shares = |value: &Value| -> Vec<f32> { value.as_array().into_iter().flatten().filter_map(Value::as_f64).map(|share| share as f32).collect() };
        let here = |spot: Spot| [spot.at[0] - spot.size[0] / 2.0, spot.at[1] - spot.size[1] / 2.0, spot.size[0], spot.size[1]];
        // Nobody has said where the pointer, the icon or the thing is: then the middle, or what the row says.
        let missing = match shares(&row["else"]).as_slice() {
            [x, y] => Spot { at: [x * self.wide, y * self.tall], size: [0.0; 2] },
            _ => Spot { at: [self.wide / 2.0, self.tall / 2.0], size: [0.0; 2] },
        };
        let beside = if let [x, y] = shares(&row["beside"]).as_slice() { Some([*x, *y]) } else { None };
        let named = |name: &str| self.boxes.get(name).or_else(|| about.facts.get(name)).or_else(|| run?.event.get(name)).or_else(|| run?.facts.get(name)).and_then(|value| self.spot_of(value));
        match row["at"].as_str() {
            Some("pointer") => {
                let who = somebody.map_or_else(|| self.hand_of(about), str::to_string);
                let spot = self.pointers.get(&who).map_or(missing, |pointer| Spot { at: pointer.at, size: [0.0; 2] });
                Room { place: here(spot), ground, spot: true, beside, pointer: Some(who) }
            }
            Some("it") => Room { place: here(about.spots[0].or_else(|| named("it")).unwrap_or(missing)), ground, spot: true, beside, pointer: None },
            Some(name) => Room { place: here(named(name).unwrap_or(missing)), ground, spot: true, beside, pointer: None },
            None => {
                let whole = [0.0, 0.0, self.wide, self.tall];
                let place = if let [x, y, wide, tall] = shares(&row["box"]).as_slice() { [x * self.wide, y * self.tall, wide * self.wide, tall * self.tall] } else { whole };
                Room { place, ground, spot: false, beside: None, pointer: None }
            }
        }
    }

    /// A place, and whose it is when its name says so.
    fn somebodys<'n>(&self, place: &'n str) -> (&'n str, Option<&'n str>) {
        match place.split_once(':') {
            Some((place, who)) if self.data.row("places", place).is_some_and(|row| row["at"] == "pointer") => (place, Some(who)),
            _ => (place, None),
        }
    }

    /// Whose pointer counts for this.
    pub(super) fn hand_of(&self, about: &About) -> String {
        about.who.clone().filter(|who| self.pointers.contains_key(who)).unwrap_or_else(|| self.me.clone())
    }

    /// Where a new thing of a step goes. `before`: the piece of the same step that came before it.
    pub(super) fn put(&mut self, id: u32, about: &About, step: &Row, size: [f32; 2], before: Option<u32>) -> Put {
        let room = self.room(id, about, step);
        let with = step.get("with").unwrap_or(&Value::Null);
        let force = with["force"].as_str().and_then(|force| self.data.row("forces", force)).unwrap_or(&Value::Null);
        let still = !moves(force);
        let reachable = self.is_reachable(id, step, force);
        let playable = reachable.then(|| self.playable());
        let word = if with["place"].is_null() { &force["place"] } else { &with["place"] };
        let [x, y, wide, tall] = room.place;
        let middle = [x + wide / 2.0, y + tall / 2.0];
        let mut put = Put { at: middle, place: room.place, ground: room.ground, goal: None, leader: before, along: None, keep: playable };
        match word {
            Value::Array(ends) => {
                let share = |at: usize| ends.get(at).and_then(number).unwrap_or(0.5) as f32;
                put.at = [x + wide * share(0), y + tall * share(1)];
            }
            Value::String(word) => match word.as_str() {
                "my-edge" => put.at = self.my_edge(id, about, room.place, size),
                "pointer" => {
                    let who = self.hand_of(about);
                    put.at = self.pointers.get(&who).map_or(middle, |pointer| pointer.at);
                    put.goal = Some(Goal::Pointer(who));
                }
                "anywhere" => {
                    let [bx, by, br, bb] = match playable {
                        Some([pl, pt, pr, pb]) => [x.max(pl), y.max(pt), (x + wide).min(pr), (y + tall).min(pb)],
                        None => [x, y, x + wide, y + tall],
                    };
                    let (bw, bh) = ((br - bx).max(0.0), (bb - by).max(0.0));
                    let (mx, my) = (bx + bw / 2.0, by + bh / 2.0);
                    let free = [(bw - size[0]).max(0.0), (bh - size[1]).max(0.0)];
                    let mut chosen = [mx, my];
                    let windows: Vec<[f32; 4]> = if reachable && room.ground == Ground::Windows { self.world.window_rects().collect() } else { Vec::new() };
                    let tries = if !windows.is_empty() { 12 } else { 1 };
                    for _ in 0..tries {
                        let (across, down) = (
                            self.runs.get_mut(&id).map_or(0.5, |run| run.dice.share()) as f32,
                            self.runs.get_mut(&id).map_or(0.5, |run| run.dice.share()) as f32,
                        );
                        chosen = [mx + (across - 0.5) * free[0], my + (down - 0.5) * free[1]];
                        let in_window = windows.iter().any(|w| {
                            chosen[0] + size[0] / 2.0 > w[0]
                                && chosen[0] - size[0] / 2.0 < w[0] + w[2]
                                && chosen[1] + size[1] / 2.0 > w[1]
                                && chosen[1] - size[1] / 2.0 < w[1] + w[3]
                        });
                        if !in_window {
                            break;
                        }
                    }
                    put.at = chosen;
                }
                word if self.somebodys(word).1.is_some() => {
                    let who = self.somebodys(word).1.unwrap_or_default().to_string();
                    put.at = self.pointers.get(&who).map_or(middle, |pointer| pointer.at);
                    put.goal = Some(Goal::Pointer(who.clone()));
                    if still {
                        put.along = Some(Along::Pointer(who, [0.0; 2]));
                    }
                }
                word if self.data.is_one_of("with.place", word) => put.at = self.spot_in(&room, word, size),
                thing => {
                    let side = ["it", "other"].iter().position(|name| *name == thing);
                    let pieces = match side {
                        Some(side) => about.things[side].into_iter().collect(),
                        None => self.named(id, about, thing),
                    };
                    let spots: Vec<[f32; 2]> = pieces.iter().filter_map(|piece| self.spot(*piece)).map(|spot| spot.at).collect();
                    let all = spots.len().max(1) as f32;
                    let place = spots.iter().fold([0.0; 2], |sum, at| [sum[0] + at[0] / all, sum[1] + at[1] / all]);
                    match (spots.is_empty(), side.and_then(|side| about.spots[side])) {
                        (_, Some(spot)) => put.at = spot.at,
                        (false, None) => put.at = place,
                        (true, None) => {}
                    }
                    if let Some(piece) = pieces.first().copied().filter(|piece| self.things.get(piece).is_some_and(|thing| thing.is_drawn())) {
                        put.goal = Some(Goal::Piece(piece));
                        put.leader = before.or(Some(piece));
                        // “On the ball” goes along with the ball. “Where it happened” stays there.
                        if side.is_none() && still {
                            put.along = Some(Along::Piece(piece, [0.0; 2]));
                        }
                    }
                }
            },
            _ => {}
        }
        if let Some([right, down]) = room.beside {
            put.at = [put.at[0] + right + size[0] / 2.0, put.at[1] + down + size[1] / 2.0];
        }
        if let Some([right, down]) = with["beside"].as_array().map(|by| [0, 1].map(|side| by.get(side).and_then(number).unwrap_or(0.0) as f32 * self.across())) {
            put.at = [put.at[0] + right, put.at[1] + down];
            if let Some(Along::Pointer(_, by) | Along::Piece(_, by)) = &mut put.along {
                *by = [by[0] + right, by[1] + down];
            }
        }
        // What a player has to reach stays clear of the menu bar, the Dock and the edges.
        // Anything else that stands still is never cut off by the edge of the screen.
        if let Some(area) = playable {
            put.at = self.keep_in(put.at, size, area);
        } else if still {
            put.at = self.inside(put.at, size);
        }
        if let Some(who) = room.pointer.filter(|_| still && put.along.is_none()) {
            let hand = self.pointers.get(&who).map_or(middle, |pointer| pointer.at);
            put.along = Some(Along::Pointer(who, [put.at[0] - hand[0], put.at[1] - hand[1]]));
        }
        put
    }

    /// What a moment does once for everybody stands side by side: in rows when they are many, smaller when even that is
    /// too much. Somebody's own edge, pointer or thing is a place of their own already.
    pub(super) fn side_by_side(&mut self, id: u32, about: &About, step: &Row, filled: &mut Row) {
        let Some((nth, all)) = about.among.filter(|(_, all)| *all > 1) else { return };
        let (kind, what) = match filled.get("play").and_then(Value::as_str) {
            Some(play) => play.split_once(':').unwrap_or((play, "")),
            None if filled.contains_key("text") => ("words", ""),
            None => return,
        };
        let with = filled.get("with").cloned().unwrap_or_default();
        let force = with["force"].as_str().and_then(|force| self.data.row("forces", force)).unwrap_or(&Value::Null);
        let place = &with["place"];
        let own = step.get("with").and_then(|with| with["place"].as_str()).is_some_and(|place| matches!(place, "my-edge" | "pointer" | "anywhere") || names_in(place).contains(&"name"));
        let room = self.room(id, about, filled);
        let seen = !matches!(kind, "sound" | "song" | "tap" | "moment" | "effect");
        if own || !seen || room.pointer.is_some() || !with["many"].is_null() || (place.is_null() && moves(force)) {
            return;
        }
        let rows_of_its_own = force["start"] == "rows";
        let [wide, tall] = self.size_of(filled, kind, what);
        // How tall words get is known only once they are drawn. A ticket is about this tall.
        let tall = if kind == "words" { wide * 0.65 } else { tall };
        let [wide, tall] = [wide * 1.06, tall * 1.1];
        let [across, down] = if room.spot { [self.wide, self.tall] } else { [room.place[2], room.place[3]] };
        let fits = |rows: usize| (across * 0.92 / (all.div_ceil(rows) as f32 * wide)).min(down * 0.8 / (rows as f32 * tall)).min(1.0);
        let rows = (2..=all).fold(1, |best, rows| if fits(rows) > fits(best) + 0.01 { rows } else { best });
        let (small, in_a_row) = (fits(rows), all.div_ceil(rows));
        let (wide, tall, rows) = (wide * small, tall * small, all.div_ceil(in_a_row));
        let (row, column) = (nth / in_a_row, nth % in_a_row);
        let here = if row + 1 == rows { all - row * in_a_row } else { in_a_row };
        let by = [(column as f32 - (here - 1) as f32 / 2.0) * wide, (row as f32 - (rows - 1) as f32 / 2.0) * tall];

        let size = needs::size(&self.data, filled) * f64::from(small);
        let on_a_part = !room.spot && (!place.is_string() || self.data.is_one_of("with.place", place.as_str().unwrap_or_default()));
        // The middle of all of them, so that none is cut off by the edge of the screen. What comes in from outside may.
        let whole = [wide * in_a_row as f32, tall * rows as f32];
        let mut middle = self.put(id, about, filled, whole, None).at;
        if (0.0..=self.wide).contains(&middle[0]) && (0.0..=self.tall).contains(&middle[1]) {
            middle = self.inside(middle, whole);
        }
        let point = self.put(id, about, filled, [0.0; 2], None).at;
        let beside = [0, 1].map(|side| number(&with["beside"][side]).unwrap_or(0.0) as f32 + (middle[side] - point[side] + by[side]) / self.across());
        let Some(with) = filled.entry("with").or_insert_with(|| json!({})).as_object_mut() else { return };
        if small < 1.0 {
            with.insert("size".into(), json!(size));
        }
        if rows_of_its_own {
            with.remove("force");
        }
        if on_a_part {
            let [x, y, wide, tall] = room.place;
            with.insert("place".into(), json!([(middle[0] + by[0] - x) / wide, (middle[1] + by[1] - y) / tall]));
            with.remove("beside");
        } else {
            with.insert("beside".into(), json!(beside));
        }
    }

    /// The part of the screen a player can reach on any Mac, clear of the menu bar, the Dock and the edges.
    pub(super) fn playable(&self) -> [f32; 4] {
        let side = (self.wide * 0.02).max(20.0).min(self.wide * 0.10);
        let top = (self.tall * 0.05).max(38.0).min(self.tall * 0.16);
        let bottom = (self.tall * 0.085).max(76.0).min(self.tall * 0.22);
        [side, top, (self.wide - side).max(side + 1.0), (self.tall - bottom).max(top + 1.0)]
    }

    /// Keeps the whole thing inside `[left, top, right, bottom]`.
    pub(super) fn keep_in(&self, at: [f32; 2], size: [f32; 2], area: [f32; 4]) -> [f32; 2] {
        let keep = |v: f32, own: f32, lo: f32, hi: f32| {
            let span = (hi - lo).max(0.0);
            if own >= span { lo + span / 2.0 } else { v.clamp(lo + own / 2.0, hi - own / 2.0) }
        };
        [keep(at[0], size[0], area[0], area[2]), keep(at[1], size[1], area[1], area[3])]
    }

    /// True when this step's thing is something a player must reach (tap, touch, or steer) in its moment.
    fn is_reachable(&self, id: u32, step: &Row, force: &Value) -> bool {
        let play = step.get("play").and_then(Value::as_str);
        if let Some(play) = play {
            let kind = play.split_once(':').map_or(play, |(k, _)| k);
            if !matches!(kind, "picture" | "face" | "video" | "live") {
                return false;
            }
        } else if step.contains_key("text") && !step.contains_key("change") {
            return false;
        }
        if needs_a_hand(force) {
            return true;
        }
        let name = step
            .get("as")
            .or_else(|| step.get("change"))
            .and_then(Value::as_str)
            .unwrap_or_default();
        let matches_name = |val: &Value| -> bool {
            let check = |s: &str| {
                !name.is_empty()
                    && (s == name
                        || (s.contains("{name}") && name.ends_with(s.trim_start_matches("{name}")))
                        || (name.contains("{name}") && s.ends_with(name.trim_start_matches("{name}"))))
            };
            match val {
                Value::String(s) => check(s),
                Value::Array(arr) => arr.iter().any(|v| v.as_str().is_some_and(check)),
                _ => false,
            }
        };
        self.family(id).iter().any(|run| {
            let row = &self.runs[run].row;
            let listens = row["while"].as_array().into_iter().flatten().flat_map(|w| w["when"].as_array().into_iter().flatten());
            listens.chain(row["ends"].as_array().into_iter().flatten()).any(|trigger| {
                let on = trigger["on"].as_str().unwrap_or_default();
                let cond = &trigger["if"];
                if self.data.is_one_of("taps", on) && on != "close" {
                    cond["thing"].is_null() || matches_name(&cond["thing"])
                } else if on == "touch" {
                    matches_name(&cond["thing"]) || matches_name(&cond["with"])
                } else {
                    false
                }
            })
        })
    }

    /// The whole thing stays on the screen.
    pub(super) fn inside(&self, at: [f32; 2], size: [f32; 2]) -> [f32; 2] {
        let keep = |at: f32, size: f32, side: f32| if size >= side { side / 2.0 } else { at.clamp(size / 2.0, side - size / 2.0) };
        [keep(at[0], size[0], self.wide), keep(at[1], size[1], self.tall)]
    }

    /// `top-left` and its sisters, a little way in from the edges.
    fn spot_in(&self, room: &Room, word: &str, size: [f32; 2]) -> [f32; 2] {
        let [x, y, wide, tall] = room.place;
        let margin = if room.spot { 0.0 } else { self.data.limit("margin")["value"].as_f64().unwrap_or(0.02) as f32 * self.wide };
        let along = |from: f32, long: f32, own: f32, first: &str, last: &str| {
            let half = if room.spot { 0.0 } else { (own / 2.0 + margin).min(long / 2.0) };
            if word.split('-').any(|part| part == first) {
                from + half
            } else if word.split('-').any(|part| part == last) {
                from + long - half
            } else {
                from + long / 2.0
            }
        };
        [along(x, wide, size[0], "left", "right"), along(y, tall, size[1], "top", "bottom")]
    }

    /// Everybody in a moment has an edge: left and right for two, then the bottom and the top. A moment for one has the bottom.
    fn edges(&self, id: u32) -> Vec<(String, Edge)> {
        let Some(run) = self.runs.get(&id) else { return Vec::new() };
        let alone = run.row["people"][1].as_u64().unwrap_or(1) <= 1;
        let order = if alone { [Edge::Bottom, Edge::Left, Edge::Right, Edge::Top] } else { [Edge::Left, Edge::Right, Edge::Bottom, Edge::Top] };
        run.people.iter().enumerate().map(|(at, who)| (who.clone(), order[at % 4])).collect()
    }

    /// Edges somebody waits for this thing to go past. It bounces off all others.
    pub(super) fn open_edges(&self, thing: &Thing) -> Vec<Edge> {
        let mut open = Vec::new();
        for id in self.family(thing.run) {
            let row = &self.runs[&id].row;
            let listens = row["while"].as_array().into_iter().flatten().flat_map(|listens| listens["when"].as_array().into_iter().flatten());
            for trigger in listens.chain(row["ends"].as_array().into_iter().flatten()).filter(|trigger| trigger["on"] == "leaves") {
                let wanted = &trigger["if"];
                if !wanted["thing"].is_null() && !fits_a_name(&wanted["thing"], thing) {
                    continue;
                }
                let past = wanted["past"].as_array().cloned().unwrap_or_else(|| vec![wanted["past"].clone()]);
                for past in &past {
                    match past.as_str() {
                        Some("left") => open.push(Edge::Left),
                        Some("right") => open.push(Edge::Right),
                        Some("top") => open.push(Edge::Top),
                        Some("bottom") => open.push(Edge::Bottom),
                        Some("my-edge") => open.extend(self.edges(id).into_iter().map(|(_, edge)| edge)),
                        _ => open.extend([Edge::Left, Edge::Right, Edge::Top, Edge::Bottom]),
                    }
                }
            }
        }
        open
    }

    /// The middle of somebody's own part of their edge.
    fn part(&self, id: u32, who: &str, place: [f32; 4]) -> Option<([f32; 2], Edge)> {
        let edges = self.edges(id);
        let (_, edge) = edges.iter().find(|(name, _)| name == who)?;
        let sharing: Vec<&String> = edges.iter().filter(|(_, other)| other == edge).map(|(name, _)| name).collect();
        let nth = sharing.iter().position(|name| *name == who)? as f32;
        let share = (nth + 0.5) / sharing.len() as f32;
        let [x, y, wide, tall] = place;
        let at = match edge {
            Edge::Left => [x, y + tall * share],
            Edge::Right => [x + wide, y + tall * share],
            Edge::Top => [x + wide * share, y],
            Edge::Bottom => [x + wide * share, y + tall],
        };
        Some((at, *edge))
    }

    fn my_edge(&self, id: u32, about: &About, place: [f32; 4], size: [f32; 2]) -> [f32; 2] {
        let who = about.who.clone().unwrap_or_else(|| self.me.clone());
        let run = self.family(id).into_iter().find(|run| self.edges(*run).iter().any(|(name, _)| *name == who)).unwrap_or(id);
        let (at, edge) = self.part(run, &who, place).unwrap_or(([place[0] + place[2] / 2.0, place[1] + place[3]], Edge::Bottom));
        let margin = self.data.limit("margin")["value"].as_f64().unwrap_or(0.02) as f32 * self.wide;
        match edge {
            Edge::Left => [at[0] + margin + size[0] / 2.0, at[1]],
            Edge::Right => [at[0] - margin - size[0] / 2.0, at[1]],
            Edge::Top => [at[0], at[1] + margin + size[1] / 2.0],
            Edge::Bottom => [at[0], at[1] - margin - size[1] / 2.0],
        }
    }

    /// Whose edge did it go past? When several share one, the closest.
    pub(super) fn owner_of(&self, id: u32, edge: Edge, at: [f32; 2]) -> Option<String> {
        let run = self.runs.get(&id).filter(|run| run.together)?;
        let far = |who: &str| self.part(id, who, [0.0, 0.0, self.wide, self.tall]).map_or(f32::MAX, |(part, _)| (part[0] - at[0]).abs() + (part[1] - at[1]).abs());
        let mut owners: Vec<&String> = run.people.iter().filter(|who| self.edges(id).iter().any(|(name, own)| name == *who && *own == edge)).collect();
        owners.sort_by(|a, b| far(a).total_cmp(&far(b)));
        owners.first().map(|who| who.to_string())
    }
}

/// Does this row of `forces.json` move anything?
pub(super) fn moves(force: &Value) -> bool {
    !matches!(force["how"].as_str(), None | Some("fixed"))
}

/// Does it go where somebody's pointer or keys send it?
pub(super) fn needs_a_hand(force: &Value) -> bool {
    matches!(force["how"].as_str(), Some("chase" | "steer"))
}

/// Does it head for somewhere, so that another place means “go there” and not “be there”?
pub(super) fn heads_for(force: &Value) -> bool {
    force["how"] == "chase"
}
