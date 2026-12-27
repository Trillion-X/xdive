//! Which yeses a row needs. Worked out from everything it could do, never from what it says about itself.

use std::collections::BTreeMap;

use serde_json::Value;

use crate::check::names_in;
use crate::data::{Data, Row};

/// Everything a row could do, at its worst.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Does {
    pub draws: bool,
    /// The widest thing, as a share of the screen's width.
    pub size: f64,
    /// The same before anybody taps it.
    pub size_untapped: f64,
    /// Things on the screen at once.
    pub moving: f64,
    /// How long something is seen. None: it stays.
    pub shown_ms: Option<f64>,
    pub sounds: bool,
    /// The longest sound. None: it stays.
    pub sound_ms: Option<f64>,
    /// It makes a sound before anybody taps it.
    pub sounds_untapped: bool,
    /// It shows a card or a video.
    pub card: bool,
    /// It shows something that is neither a card nor words.
    pub pictures: bool,
    pub together: bool,
    /// When its own steps are over, if nobody does anything. None: something stays.
    pub lasts: Option<f64>,
}

/// How long a step's thing is there by itself. None: until the moment ends.
pub fn length(data: &Data, step: &Row) -> Option<f64> {
    match step.get("for") {
        Some(Value::Number(ms)) => return ms.as_f64(),
        Some(_) => return None,
        None if step.contains_key("set") => return None,
        None => {}
    }
    let usual = data.start("for").as_f64().unwrap_or(4000.0);
    let play = step.get("play").and_then(Value::as_str).unwrap_or_default();
    let Some((kind, name)) = play.split_once(':') else { return Some(usual) };
    let own = own_length(data, kind, name);
    let own = if crate::part::KINDS.contains(&kind) { crate::part::length(step.get("with"), own) } else { own };
    match own {
        Some(ms) => {
            let speed = step.get("with").and_then(|with| with["speed"].as_f64()).filter(|speed| *speed > 0.0).unwrap_or(1.0);
            Some(ms / speed)
        }
        // Nobody here knows how long a video is. The player says when it is over.
        None if kind == "video" => None,
        None => Some(usual),
    }
}

/// The length a sound, a song or an effect has of its own. With several takes, the longest.
pub fn own_length(data: &Data, kind: &str, name: &str) -> Option<f64> {
    let row = data.row_of(kind, name.trim())?;
    let takes = row["takes"].as_array().into_iter().flatten().filter_map(|take| take["ms"].as_f64());
    takes.reduce(f64::max).or_else(|| row["ms"].as_f64()).filter(|ms| *ms > 0.0)
}

/// How wide a step's thing is, as a share of the screen's width: what the step says, or the size its look has by itself.
pub fn size(data: &Data, step: &Row) -> f64 {
    let with = step.get("with").unwrap_or(&Value::Null);
    // Words always have a look, and a look has a size of its own.
    let worn = if step.contains_key("text") { data.start("with.look").as_str() } else { None };
    let look = with["look"].as_str().or(worn).and_then(|look| data.row_of("look", look)).and_then(|look| look["size"].as_f64());
    let usual = data.start("with.size").as_f64();
    match &with["size"] {
        // A name in curly brackets may become the most there is.
        Value::String(text) if !names_in(text).is_empty() => data.most("with.size"),
        size => size.as_f64().or(look).or(usual).unwrap_or(0.1),
    }
}

pub fn does(data: &Data, row: &Value) -> Does {
    Looker { data, known: BTreeMap::new() }.row(row, 1)
}

struct Looker<'a> {
    data: &'a Data,
    /// Moments that were looked at already, by name and by how deep they play.
    known: BTreeMap<(String, usize), Does>,
}

impl Looker<'_> {
    fn row(&mut self, row: &Value, deep: usize) -> Does {
        let place = row["where"].as_str().unwrap_or_default();
        let mut all = self.steps(&row["do"], place, deep, false);
        for listens in row["while"].as_array().into_iter().flatten() {
            // What only their own tap sets off, they asked for.
            let whens = listens["when"].as_array().map(Vec::as_slice).unwrap_or_default();
            let tapped = !whens.is_empty() && whens.iter().all(|when| when["on"].as_str().is_some_and(|on| self.data.is_one_of("taps", on)));
            let more = self.steps(&listens["do"], place, deep, tapped);
            let lasts = all.lasts;
            all = Does { lasts, ..both(all, more) };
        }
        let goodbye = self.steps(&row["goodbye"], place, deep, false);
        // It says goodbye after everything else.
        let lasts = all.lasts.zip(goodbye.lasts).map(|(all, goodbye)| all + goodbye);
        all = Does { lasts, ..both(all, goodbye) };
        all.together = row["who"] == "together";
        all
    }

    fn steps(&mut self, list: &Value, place: &str, deep: usize, tapped: bool) -> Does {
        let mut all = nothing();
        for step in list.as_array().into_iter().flatten().filter_map(Value::as_object) {
            let does = self.step(step, place, deep, tapped);
            all = both(all, does);
        }
        all
    }

    fn step(&mut self, step: &Row, place: &str, deep: usize, tapped: bool) -> Does {
        let place = step.get("where").and_then(Value::as_str).unwrap_or(place);
        let begins = step.get("at").and_then(Value::as_f64).unwrap_or(0.0);
        let mut ms = length(self.data, step);
        if step.contains_key("every") && !step.contains_key("for") {
            ms = None;
        }
        let ends = ms.map(|ms| begins + ms);
        let with = step.get("with").unwrap_or(&Value::Null);
        let many = match &with["many"] {
            Value::String(text) if !names_in(text).is_empty() => self.data.most("with.many"),
            many => many.as_f64().unwrap_or(1.0),
        };
        let size = size(self.data, step);
        let untapped = |size: f64| if tapped { 0.0 } else { size };
        let look = with["look"].as_str().and_then(|look| self.data.row_of("look", look)).map(|look| &look["kind"]);
        let drawn = Does { draws: true, pictures: true, size, size_untapped: untapped(size), moving: many, shown_ms: ends, lasts: ends, ..nothing() };
        let heard = Does { sounds: true, sounds_untapped: !tapped, sound_ms: ms, lasts: ends, ..nothing() };

        if let Some(play) = step.get("play").and_then(Value::as_str) {
            let (kind, name) = play.split_once(':').unwrap_or((play, ""));
            return match kind {
                "sound" | "song" => heard,
                "tap" => Does { lasts: Some(begins), ..nothing() },
                "moment" => {
                    let mut inside = self.moment(name, deep);
                    let most = step.get("for").and_then(Value::as_f64);
                    let ends = |own: Option<f64>| Some(begins + match own {
                        Some(own) => most.map_or(own, |most| own.min(most)),
                        None => most?,
                    });
                    (inside.shown_ms, inside.lasts) = (ends(inside.shown_ms), ends(inside.lasts));
                    inside.size_untapped = untapped(inside.size_untapped);
                    inside.sounds_untapped &= !tapped;
                    inside
                }
                // An effect covers its whole place.
                "effect" => {
                    let sides = self.data.row("places", place).map(|place| [2, 3].map(|side| place["box"][side].as_f64().unwrap_or(size)));
                    let share = sides.map_or(1.0, |[wide, tall]| wide.max(tall));
                    Does { size: share, size_untapped: untapped(share), moving: 1.0, ..drawn }
                }
                "video" | "live" => {
                    let loud = with["loud"].as_f64() != Some(0.0);
                    Does { card: true, pictures: false, sounds: loud, sounds_untapped: loud && !tapped, sound_ms: if loud { ms } else { Some(0.0) }, ..drawn }
                }
                _ => {
                    let card = look.is_some_and(|kind| kind == "card");
                    Does { card, pictures: !card, ..drawn }
                }
            };
        }
        if let Some(words) = step.get("text").and_then(Value::as_str) {
            // Fourteen letters a second is how fast a calm voice speaks.
            let letters = if names_in(words).is_empty() { words.chars().count() as f64 } else { self.data.most("say") };
            let spoken = !with["voice"].is_null();
            let sound_ms = Some(if spoken { letters / 14.0 * 1000.0 } else { 0.0 });
            return Does { pictures: false, sounds: spoken, sounds_untapped: spoken && !tapped, sound_ms, ..drawn };
        }
        if step.contains_key("change") {
            // Only a size that is named makes it bigger. How long it is there was said when it came.
            let size = if with["size"].is_null() { 0.0 } else { size };
            let loud = !tapped && with["loud"].as_f64().is_some_and(|loud| loud > 0.0);
            return Does { draws: true, size, size_untapped: untapped(size), sounds: loud, sounds_untapped: loud, lasts: ends.filter(|_| step.contains_key("for")).or(Some(begins)), ..nothing() };
        }
        if step.contains_key("set") {
            // It changes everything the person sees and hears.
            return Does { size: 1.0, size_untapped: 1.0, moving: 0.0, ..drawn };
        }
        if let Some(options) = step.get("pick").and_then(Value::as_array) {
            let mut worst = nothing();
            for option in options {
                worst = either(worst, self.steps(&option["do"], place, deep, tapped));
            }
            if step.contains_key("every") {
                return Does { lasts: ends, shown_ms: ends.filter(|_| worst.shown_ms.is_some()), ..worst };
            }
            worst.lasts = worst.lasts.map(|ms| begins + ms);
            worst.shown_ms = worst.shown_ms.map(|ms| if worst.draws { begins + ms } else { ms });
            return worst;
        }
        Does { lasts: Some(begins), ..nothing() }
    }

    fn moment(&mut self, name: &str, deep: usize) -> Does {
        if deep >= self.data.most("nest") as usize {
            return nothing();
        }
        let key = (name.to_string(), deep);
        if let Some(does) = self.known.get(&key) {
            return does.clone();
        }
        let does = self.data.row("moments", name).map_or_else(nothing, |row| self.row(&row.clone(), deep + 1));
        self.known.insert(key, does.clone());
        does
    }
}

fn nothing() -> Does {
    Does { shown_ms: Some(0.0), sound_ms: Some(0.0), lasts: Some(0.0), ..Does::default() }
}

fn longer(one: Option<f64>, other: Option<f64>) -> Option<f64> {
    Some(one?.max(other?))
}

/// Both happen.
fn both(one: Does, other: Does) -> Does {
    Does { moving: one.moving + other.moving, ..either(one, other) }
}

/// One of them happens, nobody knows which.
fn either(one: Does, other: Does) -> Does {
    Does {
        draws: one.draws || other.draws,
        size: one.size.max(other.size),
        size_untapped: one.size_untapped.max(other.size_untapped),
        moving: one.moving.max(other.moving),
        shown_ms: longer(one.shown_ms, other.shown_ms),
        sounds: one.sounds || other.sounds,
        sound_ms: longer(one.sound_ms, other.sound_ms),
        sounds_untapped: one.sounds_untapped || other.sounds_untapped,
        card: one.card || other.card,
        pictures: one.pictures || other.pictures,
        together: one.together || other.together,
        lasts: longer(one.lasts, other.lasts),
    }
}

/// How closely a yes must fit: only the kind, the kind and the size, everything but how long it is there, or everything.
const KIND: u8 = 0;
const SIZE: u8 = 1;
const ANY_TIME: u8 = 2;
const ALL: u8 = 3;

/// Do these yeses, rows of `actions.json`, cover everything a moment does?
pub fn covers(yeses: &[&Value], does: &Does) -> bool {
    covered(yeses, does, ALL)
}

fn numbers(action: &Value) -> bool {
    !action["size"].is_null() || !action["sound_ms"].is_null()
}

/// Do they cover it, however long it is there? The stage ends it when the time of the yes is up (`most_ms`).
pub fn covers_for_a_while(yeses: &[&Value], does: &Does) -> bool {
    covered(yeses, does, ANY_TIME)
}

/// How long these yeses let it be there. None: they say nothing about it.
pub fn most_ms(yeses: &[&Value], does: &Does) -> Option<f64> {
    let each = yeses.iter().filter(|action| does.draws && !does.together && draws(action, does, ANY_TIME)).map(|action| action["ms"].as_f64());
    each.reduce(|one, other| Some(one?.max(other?))).flatten()
}

fn within(action: &Value, field: &str, is: Option<f64>) -> bool {
    action[field].as_f64().is_none_or(|most| is.is_some_and(|is| is <= most))
}

fn quiet(action: &Value) -> bool {
    action["silent_until_tapped"] == true
}

/// A quiet one that says nothing about how many things is for a card, and a card is one thing.
fn fits_kind(action: &Value, does: &Does) -> bool {
    !quiet(action) || !action["moving"].is_null() || (does.card && !does.pictures)
}

/// Does this yes cover what is seen?
fn draws(action: &Value, does: &Does, strict: u8) -> bool {
    // After their own tap it may grow and make a sound.
    let size = if quiet(action) { does.size_untapped } else { does.size };
    action["draws"] != false && !action["size"].is_null() && fits_kind(action, does)
        && (strict < SIZE || within(action, "size", Some(size)))
        && (strict < ANY_TIME || within(action, "moving", Some(does.moving)))
        && (strict < ALL || within(action, "ms", does.shown_ms))
}

fn covered(yeses: &[&Value], does: &Does, strict: u8) -> bool {
    if does.together {
        // What people start together has one yes of its own: the action that names no numbers, because it covers them all.
        return yeses.iter().any(|action| !numbers(action));
    }
    let sounds = |action: &&Value| {
        let after_a_tap = quiet(action) && !does.sounds_untapped && fits_kind(action, does);
        after_a_tap || (!action["sound_ms"].is_null() && (strict < ANY_TIME || within(action, "sound_ms", does.sound_ms)))
    };
    (!does.draws || yeses.iter().any(|action| draws(action, does, strict))) && (!does.sounds || yeses.iter().any(|action| sounds(&action)))
}

/// The fewest yeses that cover all of it. When nothing covers it, the ones that come closest: the gate makes it smaller.
pub fn needs(data: &Data, does: &Does) -> Vec<String> {
    let actions: Vec<(&String, &Value)> = data.table("actions").into_iter().flatten().take(16).collect();
    for strict in [ALL, ANY_TIME, SIZE, KIND] {
        let mut best: Option<u32> = None;
        for set in 0u32..1 << actions.len() {
            let yeses: Vec<&Value> = actions.iter().enumerate().filter(|(at, _)| set & (1 << at) != 0).map(|(_, (_, action))| *action).collect();
            if best.is_none_or(|best| set.count_ones() < best.count_ones()) && covered(&yeses, does, strict) {
                best = Some(set);
            }
        }
        if let Some(best) = best {
            return actions.iter().enumerate().filter(|(at, _)| best & (1 << at) != 0).map(|(_, (name, _))| name.to_string()).collect();
        }
    }
    Vec::new()
}
