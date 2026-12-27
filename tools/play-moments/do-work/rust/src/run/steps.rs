//! Lists of steps, and what each step does.

use std::sync::Arc;

use serde_json::{json, Value};

use super::boxes::{number, For};
use super::things::{New, Thing};
use super::{ms, us, About, Again, Setting, Stage, Start, Us, What};
use crate::check::{names_in, thing_of, Checker};
use crate::data::Row;
use crate::fill::fill;
use crate::fit;
use crate::needs;

impl Stage {
    /// Starts a list. Its times count from now.
    pub(super) fn do_list(&mut self, run: u32, steps: &Value, about: About) {
        let later = Arc::new(About { round: 0, ..about.clone() });
        let about = Arc::new(about);
        for step in steps.as_array().into_iter().flatten().filter_map(Value::as_object) {
            let step = Arc::new(step.clone());
            let at = self.now + us(step.get("at").and_then(Value::as_f64).unwrap_or(0.0));
            let again = step.get("every").and_then(Value::as_f64).map(|every| Again {
                name: self.filled(run, &step, &about).map_or_else(String::new, |step| thing_of(&step)),
                every: us(every).max(1000),
                until: step.get("for").and_then(Value::as_f64).map(|ms| at + us(ms)),
            });
            let at = if again.is_some() { self.next_beat(at).unwrap_or(at) } else { at };
            if at <= self.now {
                self.happens(What::Step { run, step, about: about.clone(), again }, at);
            } else if self.has_room_to_wait(run) {
                self.wait(at, What::Step { run, step, about: later.clone(), again });
            }
        }
    }

    fn has_room_to_wait(&self, id: u32) -> bool {
        let most = self.most("waiting");
        self.later.len() < most || self.later.values().filter(|what| matches!(what, What::Step { run, .. } if *run == id)).count() < most
    }

    pub(super) fn once_more(&mut self, id: u32, step: Arc<Row>, about: Arc<About>, again: Again, due: Us) {
        if self.runs.get(&id).is_none_or(|run| run.ending.is_some()) {
            return;
        }
        let mut next = due + again.every;
        if next <= self.now {
            // After a pause it goes on in its own rhythm, and what it missed stays missed.
            next = due + ((self.now - due) / again.every + 1) * again.every;
        }
        let next = self.nearest_beat(next, due);
        if again.until.is_none_or(|until| next < until) && self.has_room_to_wait(id) {
            let about = if about.round == 0 { about } else { Arc::new(About { round: 0, ..(*about).clone() }) };
            self.wait(next, What::Step { run: id, step, about, again: Some(again) });
        }
    }

    // ---- the beat

    /// When the beat began, and how long a sixteenth is.
    fn beat(&self) -> Option<(Us, f64)> {
        let setting = self.settings.iter().rev().find(|setting| setting.name == "beat")?;
        let beats = number(&setting.value).filter(|beats| *beats >= 1.0)?;
        Some((setting.since, 15_000_000.0 / beats))
    }

    /// The next sixteenth from here on. None: no beat is set.
    pub(super) fn next_beat(&self, at: Us) -> Option<Us> {
        let (since, long) = self.beat()?;
        let on = |nth: f64| since + (nth * long).round() as Us;
        let mut nth = (at.saturating_sub(since) as f64 / long).floor();
        while on(nth) < at {
            nth += 1.0;
        }
        Some(on(nth))
    }

    fn nearest_beat(&self, at: Us, after: Us) -> Us {
        let Some((since, long)) = self.beat() else { return at };
        let on = |nth: f64| since + (nth * long).round() as Us;
        let nth = (at.saturating_sub(since) as f64 / long).round();
        if on(nth) > after { on(nth) } else { on(nth + 1.0) }
    }

    // ---- one step

    /// A step with its names filled in and its numbers inside the limits. None: it does not play.
    pub(super) fn filled(&self, id: u32, step: &Row, about: &About) -> Option<Row> {
        let run = self.runs.get(&id)?;
        // On a board every one of a list has its own line.
        let worn = step.get("with").and_then(|with| with["look"].as_str()).and_then(|look| self.data.row("looks", look));
        let lines = worn.is_some_and(|look| look["lines"] == true);
        let mut out = Row::new();
        for (name, value) in step {
            out.insert(name.clone(), match value.as_str().filter(|_| name == "text") {
                Some(text) => Some(self.read(id, about, text, lines)).filter(|words| !words.is_empty()).into(),
                // The options of a pick are filled in when they play.
                None if name == "pick" => value.clone(),
                None => fill(value, &|name| self.known(id, about, name, For::Name)),
            });
        }
        if let Some(many) = out.get("with").and_then(|with| number(&with["many"])) {
            // No unread notices, no bricks.
            if many <= 0.0 && !out.contains_key("change") {
                return None;
            }
        }
        let mut checker = Checker::new(&self.data);
        checker.boxes = run.boxes.keys().cloned().collect();
        let mut out = checker.step("", &Value::Object(out), false)?;
        if !checker.plays() {
            return None;
        }
        if let Some(words) = out.get("text").and_then(Value::as_str) {
            let words = self.cleaned(id, words, "text");
            out.insert("text".into(), json!(words));
        }
        Some(out)
    }

    pub(super) fn do_step(&mut self, id: u32, step: &Arc<Row>, about: &Arc<About>, due: Us, repeats: bool) {
        let Some(run) = self.runs.get(&id) else { return };
        let own = step.get("as").and_then(Value::as_str).is_some_and(|name| names_in(name).contains(&"name"));
        if run.together && own && about.who.is_none() {
            let people = run.people.clone();
            let all = people.len();
            for (nth, who) in people.into_iter().enumerate() {
                let mut one = (**about).clone();
                one.facts.insert("name".into(), json!(who));
                one.who = Some(who);
                one.among = Some((nth, all));
                self.do_step(id, step, &Arc::new(one), due, repeats);
            }
            return;
        }
        // A step may be for one place in the game alone. 1 is whoever started it, and everybody counts the same way.
        let seat = step.get("seat").and_then(Value::as_u64);
        if seat.zip(about.who.as_ref()).is_some_and(|(seat, who)| run.people.iter().position(|one| one == who).map(|at| at as u64 + 1) != Some(seat)) {
            return;
        }
        // A friend's row turns none of your switches and sets off none of your moments. The gate takes these out too.
        if run.outside && (step.contains_key("set") || step.contains_key("tell")) {
            return;
        }
        let ending = run.ending.is_some();
        self.works(1);
        let Some(mut filled) = self.filled(id, step, about) else { return };
        self.side_by_side(id, about, step, &mut filled);
        let text = |name: &str| filled.get(name).and_then(Value::as_str).map(str::to_string);

        if let Some(play) = text("play") {
            let (kind, what) = play.split_once(':').unwrap_or((&play, ""));
            let what = what.trim().to_string();
            match kind {
                "tap" => self.out.push(json!({"c": "tap", "run": self.told(id), "name": what})),
                "moment" => self.play_inside(id, &what, &filled, about),
                "sound" | "song" => {
                    if let Some(beat) = self.next_beat(self.now).filter(|beat| *beat > self.now) {
                        self.wait(beat, What::Step { run: id, step: step.clone(), about: about.clone(), again: None });
                        return;
                    }
                    if let Some(new) = self.new_thing(id, kind, what, step, filled, about, due, repeats) {
                        self.sound(&new);
                    }
                }
                _ => {
                    if let Some(new) = self.new_thing(id, kind, what, step, filled, about, due, repeats) {
                        let many = if kind == "effect" { 1 } else { new.filled.get("with").and_then(|with| with["many"].as_u64()).unwrap_or(1) };
                        self.show(&new, many as usize, None, &[]);
                    }
                }
            }
        } else if let Some(words) = text("text") {
            let voice = filled.get("with").map(|with| with["voice"].clone()).filter(|voice| !voice.is_null());
            let loud = self.loud(id, &filled);
            if let Some(new) = self.new_thing(id, "words", words.clone(), step, filled, about, due, repeats) {
                if words.trim().is_empty() {
                    return;
                }
                let many = new.filled.get("with").and_then(|with| with["many"].as_u64()).unwrap_or(1);
                self.show(&new, many as usize, None, &[]);
                if let Some(voice) = voice {
                    let words = self.cleaned(id, &words, "say");
                    self.out.push(json!({"c": "say", "run": self.told(id), "words": words, "voice": voice, "loud": loud}));
                }
            }
        } else if let Some(name) = text("change") {
            self.change(id, &name, &filled, about, repeats);
        } else if let Some(name) = text("stop") {
            self.stop_thing(id, &name, &filled, about);
        } else if let Some(boxes) = filled.get("count").and_then(Value::as_object) {
            self.count(id, about, &boxes.clone());
        } else if let Some(settings) = filled.get("set").and_then(Value::as_object) {
            let lasts = filled.get("for").and_then(Value::as_f64).map(us);
            // What only stays has no meaning once the moment ends.
            if !ending || lasts.is_some() {
                for (name, value) in settings {
                    self.set(id, name, value, lasts.map(|lasts| due + lasts));
                }
            }
        } else if let Some(word) = text("tell") {
            let mut facts = about.facts.clone();
            facts.remove("it");
            facts.remove("other");
            if let Some(who) = &about.who {
                facts.insert("name".into(), json!(who));
            }
            let run = &self.runs[&id];
            self.out.push(json!({"c": "tell", "run": self.told(id), "row": run.id, "word": word, "facts": facts, "test": run.test}));
        } else if filled.contains_key("pick") {
            self.pick(id, step, filled, about, due, repeats);
        }
    }

    /// Everything about a new thing but its place. None: its time is over already, or its moment is ending and it would stay.
    #[allow(clippy::too_many_arguments)]
    fn new_thing(&mut self, id: u32, kind: &str, what: String, step: &Arc<Row>, filled: Row, about: &Arc<About>, due: Us, repeats: bool) -> Option<New> {
        let own = || {
            // With `every`, `for` says how long to go on. Each one of them has its own length.
            let mut one = filled.clone();
            one.remove("for");
            self.length(&one).or_else(|| self.data.start("for").as_f64().map(us))
        };
        let lasts = if repeats { own() } else { self.length(&filled) };
        let ending = self.runs.get(&id)?.ending.is_some();
        if (ending && lasts.is_none()) || lasts.is_some_and(|lasts| due + lasts <= self.now) {
            return None;
        }
        let mut name = thing_of(&filled);
        if !filled.contains_key("as") && kind != "words" {
            name = format!("{kind}:{what}");
        }
        Some(New { run: id, kind: kind.into(), what, name, step: step.clone(), filled: Arc::new(filled), about: about.clone(), lasts, due })
    }

    pub(super) fn loud(&self, id: u32, filled: &Row) -> f64 {
        let row = self.runs.get(&id).and_then(|run| run.row["how"]["loud"].as_f64()).unwrap_or(1.0);
        let part = filled.get("with").and_then(|with| with["loud"].as_f64()).unwrap_or(1.0);
        // Who turns everything down means everything else: the app makes this one quieter too, so it gets that back here.
        let set = self.settings.iter().rev().find(|setting| setting.name == "loud").filter(|setting| setting.run == id);
        let quiet = set.and_then(|setting| setting.value.as_f64()).filter(|quiet| *quiet > 0.0).unwrap_or(1.0);
        ((row * part / quiet).min(1.0) * 1000.0).round() / 1000.0
    }

    pub(super) fn sound(&mut self, new: &New) {
        let plays = format!("{}:{}", new.kind, new.what);
        let heard: Vec<(u32, bool, bool)> = self.things.values().filter(|thing| thing.is_heard()).map(|thing| (thing.piece, thing.stays, thing.plays == plays && thing.at == [ms(self.now) as f32, 0.0])).collect();
        // Forty coins that land in the same moment are one clink.
        if heard.iter().any(|(_, _, same)| *same) {
            return;
        }
        if heard.len() >= self.most("sounds-at-once") {
            // The oldest one makes room, but never the music.
            match heard.iter().find(|(_, stays, _)| !stays) {
                Some((oldest, ..)) => self.leave(*oldest, None),
                None => return,
            }
        }
        let piece = self.next_piece();
        let with = new.filled.get("with").and_then(Value::as_object).cloned().unwrap_or_default();
        let speed = with.get("speed").and_then(Value::as_f64).unwrap_or(1.0);
        let cut = new.filled.get("with").and_then(|with| with.get("cut")).filter(|_| crate::part::cut(new.filled.get("with")).is_some()).cloned();
        let own = crate::part::length(new.filled.get("with"), needs::own_length(&self.data, &new.kind, &new.what)).map(us);
        // A part that was cut goes round at once, a whole sound only when there is a second or more to fill.
        let slack = if cut.is_some() { us(40.0) } else { us(1000.0) };
        let long = new.lasts.is_none_or(|lasts| own.is_some_and(|own| lasts > (own as f64 / speed.max(0.01)) as Us + slack));
        let thing = Thing {
            piece,
            run: new.run,
            name: new.name.clone(),
            plays,
            kind: new.kind.clone(),
            step: new.step.clone(),
            filled: new.filled.clone(),
            about: new.about.clone(),
            with: Arc::new(with),
            words: String::new(),
            // A sound is nowhere, so this holds when it began.
            at: [ms(self.now) as f32, 0.0],
            size: [0.0; 2],
            front: 0,
            along: None,
            group: piece,
            stays: new.lasts.is_none(),
            open_end: false,
            voice: None,
            over: None,
            way: None,
            past: false,
            flip: false,
            drawn_at: None,
        };
        self.things.insert(piece, thing);
        if let Some(lasts) = new.lasts {
            self.over_at(piece, Some(new.due + lasts));
        }
        let mut sound = json!({"c": "sound", "piece": piece, "run": self.told(new.run), "thing": new.name, "kind": new.kind, "name": new.what,
            "loud": self.loud(new.run, &new.filled), "loop": long, "speed": speed});
        if let Some(cut) = cut {
            sound["cut"] = cut;
        }
        self.out.push(sound);
        self.unsettled = true;
    }

    /// A moment inside a moment.
    fn play_inside(&mut self, id: u32, what: &str, filled: &Row, about: &About) {
        let (nest, runs, rounds) = (self.most("nest"), self.most("runs"), self.most("rounds") as u32);
        if self.runs.get(&id).is_none_or(|run| run.deep >= nest) || self.runs.len() >= runs || about.round > rounds {
            return;
        }
        let Some(row) = self.data.row("moments", what) else { return };
        let checked = crate::check::check(&self.data, row);
        if !checked.is_whole() {
            return;
        }
        let Some(run) = self.runs.get_mut(&id) else { return };
        let start = Start { event: about.facts.clone(), people: run.people.clone(), facts: run.facts.clone(), test: run.test, round: about.round, seed: Some(run.dice.next()), ..Start::default() };
        let inside = self.begin(checked.row, start, Some((id, thing_of(filled))));
        if let Some(lasts) = filled.get("for").and_then(Value::as_f64) {
            self.wait(self.now + us(lasts), What::End { run: inside });
        }
    }

    // ---- choices

    fn pick(&mut self, id: u32, step: &Arc<Row>, filled: Row, about: &Arc<About>, due: Us, repeats: bool) {
        let look = |name: &str| self.known(id, about, name, For::Name);
        let options: Vec<Value> = step.get("pick").and_then(Value::as_array).cloned().unwrap_or_default();
        let mut fitting: Vec<(usize, usize)> = Vec::new();
        for (at, option) in options.iter().enumerate() {
            let wanted = fill(&option["if"], &look);
            let facts: Row = wanted.as_object().into_iter().flatten().filter_map(|(name, _)| Some((name.clone(), self.known(id, about, name, For::Option)?))).collect();
            if fit::fits(Some(&wanted).filter(|wanted| !wanted.is_null()), &facts) {
                fitting.push((at, fit::facts_named(Some(&wanted))));
            }
        }
        // The option that knows most about what happened wins.
        let most = fitting.iter().map(|(_, facts)| *facts).max().unwrap_or(0);
        let left: Vec<usize> = fitting.into_iter().filter(|(_, facts)| *facts == most).map(|(at, _)| at).collect();
        if left.is_empty() {
            return;
        }
        let chance = |at: usize| number(&fill(&options[at]["chance"], &look)).unwrap_or(1.0).max(0.0);
        let all: f64 = left.iter().map(|at| chance(*at)).sum();
        let names: Vec<String> = left.iter().map(|at| match self.read(id, about, options[*at]["name"].as_str().unwrap_or_default(), false) {
            name if name.is_empty() => format!("{}", at + 1),
            name => self.cleaned(id, &name, "name"),
        }).collect();
        let chances: Vec<f64> = left.iter().map(|at| chance(*at)).collect();
        let Some(run) = self.runs.get_mut(&id) else { return };
        let mut roll = run.dice.share() * all;
        let mut won = left.len() - 1;
        for (at, chance) in chances.iter().enumerate() {
            if roll < *chance {
                won = at;
                break;
            }
            roll -= chance;
        }
        let steps = options[left[won]]["do"].clone();
        let shown = filled.get("with").and_then(|with| with["look"].as_str()).and_then(|look| Some((look.to_string(), self.data.row("looks", look)?))).filter(|(_, row)| row["kind"] == "pick");
        let Some((look, row)) = shown else {
            self.do_list(id, &steps, (**about).clone());
            return;
        };
        let turns = us(row["ms"].as_f64().or_else(|| self.data.start("for").as_f64()).unwrap_or(4000.0));
        let rests = us(self.data.limit("pick-rests-ms")["value"].as_f64().unwrap_or(1500.0));
        let lasts = filled.get("for").and_then(Value::as_f64).filter(|_| !repeats).map_or(turns + rests, |lasts| us(lasts).max(turns));
        let mut shape = filled.clone();
        shape.insert("for".into(), json!(ms(lasts)));
        if let Some(new) = self.new_thing(id, "pick", look.clone(), step, shape, about, due, false) {
            let new = New { name: filled.get("as").and_then(Value::as_str).unwrap_or("pick").into(), ..new };
            let size = self.share(needs::size(&self.data, &new.filled));
            self.show(&new, 1, None, &[]);
            // The player draws a choice from its own command, which says more than `show`.
            if let Some(Value::Object(show)) = self.out.pop() {
                let get = |name: &str| show.get(name).cloned().unwrap_or(Value::Null);
                self.out.push(json!({"c": "pick", "piece": get("piece"), "run": get("run"), "look": look, "names": names, "won": won, "ms": ms(turns),
                    "at": get("at"), "size": [size, null], "front": get("front"), "move": get("move"), "with": get("with"), "for": get("for"), "seed": get("seed")}));
            }
            self.wait(due + turns, What::Chosen { run: id, steps: Arc::new(steps), about: about.clone() });
        }
    }

    // ---- settings

    pub(super) fn set(&mut self, run: u32, name: &str, value: &Value, until: Option<Us>) {
        // The same moment that sets it again has changed its mind.
        self.settings.retain(|setting| setting.run != run || setting.name != name);
        self.serial += 1;
        let serial = self.serial;
        self.settings.push(Setting { serial, run, name: name.into(), value: value.clone(), since: self.now });
        self.out.push(json!({"c": "set", "run": self.told(run), "name": name, "value": value}));
        if let Some(until) = until {
            self.wait(until, What::Unset { serial });
        }
        self.unsettled = true;
    }

    pub(super) fn unset(&mut self, serial: u64) {
        if let Some(at) = self.settings.iter().position(|setting| setting.serial == serial) {
            self.take_back(at);
        }
    }

    pub(super) fn unset_all(&mut self, run: u32) {
        while let Some(at) = self.settings.iter().rposition(|setting| setting.run == run) {
            self.take_back(at);
        }
    }

    /// A setting goes back to what another moment wants, or to what it was.
    fn take_back(&mut self, at: usize) {
        let gone = self.settings.remove(at);
        self.unsettled = true;
        if self.settings.iter().skip(at).any(|setting| setting.name == gone.name) {
            return;
        }
        match self.settings.iter().rev().find(|setting| setting.name == gone.name) {
            Some(before) => self.out.push(json!({"c": "set", "run": self.told(before.run), "name": before.name, "value": before.value})),
            None => self.out.push(json!({"c": "unset", "run": self.told(gone.run), "name": gone.name})),
        }
    }
}
