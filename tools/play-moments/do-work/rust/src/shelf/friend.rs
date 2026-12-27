//! A friend sends a row. It only gets what there is a yes for, not too often, not too big and not too loud.

use std::collections::VecDeque;

use serde_json::{json, Map, Value};

use super::hear::{answer, Mode};
use super::row::{self, every_moment_deep, every_step_deep, played_by, Quiet, Row};
use super::{why, After, Busy, Held, Moment, Shelf};
use crate::check::every_step;
use crate::data::Data;
use crate::fill;
use crate::needs::{self, Does};

/// What is remembered about one friend.
#[derive(Clone, Default)]
pub(super) struct Friend {
    /// Their presses of the last minute.
    pub presses: VecDeque<i64>,
    /// How many of their moments played here: a new sender is quieter.
    pub plays: u64,
    /// When they last had the whole screen.
    pub screen: Option<i64>,
    pub seen: i64,
}

impl Friend {
    pub fn shift(&mut self, by: i64) {
        self.presses.iter_mut().chain(&mut self.screen).chain([&mut self.seen]).for_each(|at| *at = at.saturating_add(by));
    }
}

/// The friend hears one of three things and never why.
fn told(mut answer: Value) -> Value {
    let word = match answer["answer"].as_str() {
        Some("later") => "waiting",
        Some("no") => "not now",
        _ => "landed",
    };
    answer["friend"] = json!(word);
    answer
}

impl Busy {
    fn asks(&self) -> Asks {
        match self.surprises.as_deref() {
            Some("skip") => Asks::Never,
            None | Some("words") if !self.quiet && !self.wait => Asks::Now,
            _ => Asks::Later,
        }
    }
}

impl Shelf {
    /// May a question of a friend be seen now? It is as quiet as a moment nobody asked for.
    pub fn may_ask(&mut self, now: f64, state: &Value) -> Asks {
        self.tick(now, state);
        self.busy.asks()
    }

    /// May a game with friends start while things are as in `state`? `pressed`: the person pressed for it just now, so only
    /// what holds back everything counts.
    pub fn may_play(&self, state: &Value, pressed: bool) -> Asks {
        let busy = self.read_state(state);
        if pressed && !busy.wait { Asks::Now } else { busy.asks() }
    }

    /// Something with these yeses is over. If it had the whole screen, that is free now, also before its time.
    pub fn screen_is_free_of(&mut self, needs: &[String]) {
        if needs.contains(&self.screen_yes) {
            self.screen_until = self.now;
        }
    }

    pub fn may(&mut self, data: &Data, theirs: &Value, from: &str, allowed: &[String], press: Press, now: f64, state: &Value) -> Value {
        self.tick(now, state);
        let id = theirs["id"].as_str().unwrap_or("moment").to_string();
        if from.is_empty() {
            return told(answer("no", &id, why::NO_YES));
        }
        // Counted first, so sending rubbish or what there is no yes for is not free.
        let (last_minute, in_burst, burst_opened) = self.press(from);
        let (sent, cleaned) = self.clean_row(theirs);
        let fitted = match self.fit_to(data, &sent, allowed) {
            Ok(fitted) => fitted,
            Err(words) => return told(answer("no", &id, words)),
        };
        let moment = Moment { on: "sent".into(), times: 1, own: press != Press::No, ..Moment::default() };
        // Kept as fitted now, so what waited can be let go without looking at the yeses or the words again.
        let waiting = Held { row: fitted.row.id.clone(), from: Some(from.into()), theirs: Some(fitted.value.clone()), allowed: allowed.to_vec(), after: After::Quiet, moment, seq: 0 };
        if press == Press::Now {
            return told(self.gate(data, waiting, fitted, cleaned));
        }
        if last_minute > self.limits.sender_minute {
            return told(self.hold_friend(waiting, After::Time(self.now + self.limits.sender_wait_ms), why::A_LOT));
        }
        if in_burst > self.limits.sender_burst {
            return told(self.hold_friend(waiting, After::Time(burst_opened + self.limits.sender_burst_ms), why::JOINED));
        }
        told(self.gate(data, waiting, fitted, cleaned))
    }

    /// One more press. Gives how many in the last minute, how many in the last burst window, and when that one opened.
    fn press(&mut self, from: &str) -> (usize, usize, i64) {
        let now = self.now;
        if !self.friends.contains_key(from) && self.friends.len() >= self.limits.friends_kept {
            let oldest = self.friends.iter().min_by_key(|(_, friend)| friend.seen).map(|(key, _)| key.clone());
            oldest.and_then(|key| self.friends.remove(&key));
        }
        let friend = self.friends.entry(from.to_string()).or_default();
        friend.seen = now;
        friend.presses.push_back(now);
        while friend.presses.front().is_some_and(|&then| now - then >= 60_000) || friend.presses.len() > self.limits.sender_minute + 1 {
            friend.presses.pop_front();
        }
        let burst: Vec<i64> = friend.presses.iter().copied().filter(|then| now - then < self.limits.sender_burst_ms).collect();
        (friend.presses.len(), burst.len(), burst.first().copied().unwrap_or(now))
    }

    /// The presses of one friend for one row that wait become one.
    fn hold_friend(&mut self, mut held: Held, after: After, words: &str) -> Value {
        let id = held.row.clone();
        held.after = after;
        let found = self.held.iter().position(|one| one.from == held.from && one.row == held.row);
        if let Some(waiting) = found.map(|at| &mut self.held[at]) {
            waiting.moment.times += 1;
            waiting.theirs = held.theirs;
            waiting.allowed = held.allowed;
            // Pressing again never pushes a wait back, or they could push it back for ever. Only sending a lot makes a
            // short wait into the long one, once.
            let short = matches!(waiting.after, After::Time(at) if at <= self.now + self.limits.sender_burst_ms);
            if !matches!(waiting.after, After::Time(_)) || (words == why::A_LOT && short) {
                waiting.after = held.after;
            }
        } else if self.held.iter().filter(|one| one.from.is_some()).count() >= self.limits.friend_waits {
            return answer("no", &id, why::TOO_MUCH);
        } else {
            held.seq = self.next_seq();
            self.held.push(held);
        }
        answer("later", &id, words)
    }

    /// What waited for a friend is looked at again, without counting a press.
    pub(super) fn let_a_friend_go(&mut self, data: &Data, held: Held) -> Value {
        let (from, times, sent) = (held.from.clone(), held.moment.times, held.theirs.clone().unwrap_or(Value::Null));
        let mut answer = match self.fit_to(data, &sent, &held.allowed) {
            Ok(fitted) => self.gate(data, held, fitted, None),
            Err(words) => answer("no", &held.row, words),
        };
        if answer["answer"] == json!("play") || answer["answer"] == json!("smaller") {
            answer["moment"] = if answer["answer"] == json!("smaller") { answer["row"].clone() } else { sent };
        }
        answer["from"] = json!(from);
        answer["times"] = json!(times);
        told(answer)
    }

    /// Busy, the whole screen and how loud: what stands between a press that is allowed and playing it now.
    fn gate(&mut self, data: &Data, held: Held, mut fitted: Fitted, mut reason: Option<&'static str>) -> Value {
        let from = held.from.clone().unwrap_or_default();
        let id = fitted.row.id.clone();
        // A friend's row can't say that it may break into a call or a show.
        if fitted.row.quiet == Quiet::Play {
            fitted.row.quiet = Quiet::Later;
        }
        // Whoever pressed Play wants to see it, also in a call. Only a password box or a sleeping screen still counts, and
        // it is looked at again soon.
        let pressed = held.moment.own;
        if pressed && self.busy.wait {
            let soon = After::Time(self.now + self.limits.typing_ms);
            return self.hold_friend(held, soon, why::BUSY);
        }
        let mode = if pressed { Mode::Play } else { self.mode(&fitted.row) };
        match mode {
            Mode::Play => {}
            Mode::Words => {
                let mut said = self.say(data, &fitted.row, &held.moment);
                said["from"] = json!(from);
                return said;
            }
            Mode::Skip => return answer("no", &id, why::SKIPPED),
            Mode::Hold => return self.hold_friend(held, After::Quiet, why::BUSY),
            Mode::Typing => return self.hold_friend(held, After::Typing, why::TYPING),
        }
        if fitted.row.covers_screen {
            if self.screen_until > self.now {
                return self.hold_friend(held, After::Time(self.screen_until), why::IN_LINE);
            }
            let lately = self.friends.get(&from).and_then(|friend| friend.screen);
            if !pressed && lately.is_some_and(|then| self.now - then < self.limits.takeover_rest_ms) {
                let without: Vec<String> = held.allowed.iter().filter(|yes| **yes != self.screen_yes).cloned().collect();
                match self.fit_to(data, &fitted.value, &without) {
                    Ok(smaller) if !smaller.row.covers_screen => (fitted, reason) = (smaller, Some(why::SCREEN)),
                    _ => return answer("no", &id, why::SCREEN),
                }
            } else {
                // One at a time, for as long as it shows. The yes holds that inside its own time.
                let shows = fitted.row.does.shown_ms.into_iter().chain(fitted.most_ms).reduce(f64::min).map_or(self.limits.takeover_ms, |ms| ms as i64);
                self.screen_until = self.now + shows;
                self.friends.entry(from.clone()).or_default().screen = Some(self.now);
            }
        }
        if fitted.row.does.sounds {
            reason = self.quieter(&from, &mut fitted, pressed).or(reason);
        }
        self.friends.entry(from.clone()).or_default().plays += 1;
        let changed = reason.or(fitted.smaller.then_some(why::SMALLER));
        match changed {
            Some(words) => json!({"answer": "smaller", "row": fitted.value, "words": words, "from": from, "most_ms": fitted.most_ms}),
            None => json!({"answer": "play", "row": id, "from": from, "event": {"on": "sent"}, "most_ms": fitted.most_ms}),
        }
    }

    /// How loud a friend may be: never over a part of full, softer while they are new, and silent when they have just
    /// made enough noise.
    fn quieter(&mut self, from: &str, fitted: &mut Fitted, pressed: bool) -> Option<&'static str> {
        let mut loud = fitted.row.loud.min(self.limits.friend_loud);
        let mut reason = (loud < fitted.row.loud).then_some(why::SMALLER);
        if self.friends.get(from).map_or(0, |friend| friend.plays) < self.limits.new_sender_plays {
            loud *= self.limits.new_sender_loud;
            reason = Some(why::NEW_SENDER);
        }
        while self.friend_sounds.front().is_some_and(|&then| self.now - then >= self.limits.unasked_sounds_per_ms) {
            self.friend_sounds.pop_front();
        }
        let just_now = self.friend_sounds.back().is_some_and(|&then| self.now - then < self.limits.unasked_sound_apart_ms);
        if !pressed && (just_now || self.friend_sounds.len() >= self.limits.unasked_sounds) {
            (loud, reason) = (0.0, Some(why::TOO_MUCH));
        } else if loud > 0.0 && !pressed {
            self.friend_sounds.push_back(self.now);
        }
        if reason.is_some() {
            set(&mut fitted.value, "how", "loud", json!((loud * 1000.0).round() / 1000.0));
        }
        reason
    }

    /// Every word a friend's row would show or say is a stranger's word.
    pub(crate) fn clean_row(&self, row: &Value) -> (Value, Option<&'static str>) {
        let mut changed = false;
        let value = self.clean_words("", row, &mut changed);
        (value, changed.then_some(why::CLEANED))
    }

    fn clean_words(&self, field: &str, value: &Value, changed: &mut bool) -> Value {
        match value {
            Value::String(text) => {
                let most = match field {
                    "words" | "name" | "label" | "start" | "choices" | "by" => self.limits.sentence_letters,
                    "text" => self.limits.text_letters,
                    _ => return value.clone(),
                };
                let kept = fill::clean(text, most, &self.limits.blocked_words);
                // Spaces put right are not worth telling anybody about.
                *changed |= kept != text.split_whitespace().collect::<Vec<_>>().join(" ");
                Value::String(kept)
            }
            Value::Array(list) => list.iter().map(|one| self.clean_words(field, one, changed)).collect(),
            Value::Object(fields) => fields.iter().map(|(name, value)| (name.clone(), self.clean_words(name, value, changed))).collect(),
            plain => plain.clone(),
        }
    }

    /// Takes out of a friend's row what would reach into this computer, or hear what happens on it. True when there was
    /// something. Whoever sends it takes the same out, so both see the same.
    pub(crate) fn without_reach(data: &Data, row: &mut Value) -> bool {
        let blanks = row["blanks"].clone();
        let lists = ["do", "while", "goodbye"];
        let ears = without_ears(data, row);
        lists.into_iter().fold(ears, |taken, list| row.get_mut(list).is_some_and(|steps| without_reach(data, &blanks, steps)) || taken)
    }

    /// Does it play a kind of thing that must not come from a friend? The camera, the screen and the last seconds of a
    /// recording are this person's own. `friend-plays` names what may come, so a new kind is refused until it is written there.
    pub(crate) fn uses_this_computer(data: &Data, row: &Value) -> bool {
        let mut uses = false;
        let mut look = |row: &Value| {
            if let Some(fields) = row.as_object() {
                every_step(fields, &mut |step| uses |= kind_played(row, step).is_some_and(|kind| !data.is_one_of("friend-plays", kind)));
            }
        };
        look(row);
        every_moment_deep(data, row, 1, &mut look);
        uses
    }

    /// Would anything of this row be left with these yeses?
    pub fn can_fit(&self, data: &Data, row: &Value, yeses: &[String]) -> bool {
        self.fit_to(data, row, yeses).is_ok()
    }

    /// Makes a row fit inside the yeses, or says why it can't. How long it is there is no reason to say no: that much time
    /// goes along, and the stage ends it then.
    fn fit_to(&self, data: &Data, sent: &Value, allowed: &[String]) -> Result<Fitted, &'static str> {
        let read = |value: &Value| row::read(data, &self.limits, self.short_of_screen, value).0;
        let yeses: Vec<&Value> = allowed.iter().filter_map(|yes| self.actions.get(yes)).collect();
        if yeses.is_empty() {
            return Err(why::NO_YES);
        }
        // A friend's row never sets off the person's own rows and never turns their switches.
        let mut value = sent.clone();
        let smaller = Shelf::without_reach(data, &mut value);
        let Some(checked) = read(&value) else { return Err(why::UNREADABLE) };
        let most_ms = needs::most_ms(&yeses, &checked.does);
        if needs::covers_for_a_while(&yeses, &checked.does) {
            let smaller = smaller || !needs::covers(&yeses, &checked.does);
            return Ok(Fitted { row: checked, value, smaller, most_ms });
        }
        let card = checked.does.card && !checked.does.pictures;
        let mut drawing = 0;
        every_step(value.as_object().ok_or(why::UNREADABLE)?, &mut |step| drawing += i64::from(seen(step)));
        let room = Room { data, yeses: &yeses, card, drawing: drawing.max(1) };
        for list in ["do", "while"] {
            if let Some(steps) = value.get_mut(list) {
                room.shrink_list(steps);
            }
        }
        if value["do"].as_array().is_none_or(Vec::is_empty) {
            return Err(why::NO_YES);
        }
        match read(&value) {
            Some(row) if needs::covers_for_a_while(&yeses, &row.does) => {
                let most_ms = needs::most_ms(&yeses, &row.does);
                Ok(Fitted { row, value, smaller: true, most_ms })
            }
            _ => Err(why::NO_YES),
        }
    }
}

/// Is there a yes from before, or did the person press Play just now?
#[derive(Clone, Copy, PartialEq)]
pub enum Press {
    No,
    Now,
    /// It was on the same card as the one that plays now. They don't all land in one moment.
    Next,
}

/// When a question may be seen.
#[derive(Clone, Copy, PartialEq)]
pub enum Asks {
    Now,
    Later,
    Never,
}

pub(super) struct Fitted {
    pub row: Row,
    pub value: Value,
    pub smaller: bool,
    /// How long the yes lets it be there.
    pub most_ms: Option<f64>,
}

/// What a friend's moment may wait for: what happens to its own things, and the little in `friend-hears`. Anything else, such
/// as a sale, would happen on this computer, and the moment could show it to whoever looks at a shared screen.
fn may_hear(data: &Data, trigger: &Value) -> bool {
    let on = trigger["on"].as_str().unwrap_or_default();
    data.is_one_of("taps", on) || data.is_one_of("friend-hears", on) || data.row("events", on).is_some_and(|event| event["inside"] == true)
}

/// What kind of thing a step plays, such as `picture`. A blank nobody filled in plays nothing, so the kind it asks for counts.
fn kind_played<'a>(row: &'a Value, step: &'a Map<String, Value>) -> Option<&'a str> {
    let play = played_by(row, step)?;
    let empty = play.strip_prefix('{').and_then(|name| name.strip_suffix('}')).map(|name| &row["blanks"][name]).filter(|blank| blank["start"].is_null());
    empty.and_then(|blank| blank["kind"].as_str()).or_else(|| play.split(':').next())
}

/// Takes every other trigger out. What it would do then goes when nothing is left that starts it.
fn without_ears(data: &Data, row: &mut Value) -> bool {
    let Some(row) = row.as_object_mut() else { return false };
    let mut taken = false;
    let mut listens = |triggers: &mut Value| {
        let Some(triggers) = triggers.as_array_mut() else { return false };
        let before = triggers.len();
        triggers.retain(|trigger| may_hear(data, trigger));
        taken |= triggers.len() < before;
        !triggers.is_empty()
    };
    if row.get_mut("ends").is_some_and(|ends| !listens(ends)) {
        row.remove("ends");
    }
    if let Some(list) = row.get_mut("while").and_then(Value::as_array_mut) {
        list.retain_mut(|one| one.get_mut("when").is_some_and(&mut listens));
        if list.is_empty() {
            row.remove("while");
        }
    }
    taken
}

/// Takes out every `tell` and `set`, however deep, and every moment that has one inside, or that hears what happens on this
/// computer. True when there was one.
fn without_reach(data: &Data, blanks: &Value, list: &mut Value) -> bool {
    let Some(list) = list.as_array_mut() else { return false };
    let mut taken = false;
    list.retain_mut(|step| {
        for inside in ["do", "pick"] {
            if let Some(inside) = step.get_mut(inside) {
                taken |= without_reach(data, blanks, inside);
            }
        }
        let mut reaches = step.get("tell").is_some() || step.get("set").is_some();
        if step.get("play").is_some() {
            let alone = json!({"do": [step], "blanks": blanks});
            every_step_deep(data, &alone, 1, &mut |step, inside| {
                reaches |= inside && (step.contains_key("tell") || step.contains_key("set"));
            });
            every_moment_deep(data, &alone, 1, &mut |row| reaches |= without_ears(data, &mut row.clone()));
        }
        taken |= reaches;
        !reaches
    });
    taken
}

fn kind(step: &Map<String, Value>) -> Option<&str> {
    step.get("play").and_then(Value::as_str).map(|play| play.split(':').next().unwrap_or_default())
}

fn heard(step: &Map<String, Value>) -> bool {
    matches!(kind(step), Some("sound" | "song" | "tap"))
}

fn seen(step: &Map<String, Value>) -> bool {
    step.contains_key("text") || (step.contains_key("play") && !heard(step))
}

/// The most the yeses leave room for.
struct Room<'a> {
    data: &'a Data,
    yeses: &'a [&'a Value],
    card: bool,
    /// Steps that draw, so they can share how many things may move.
    drawing: i64,
}

impl Room<'_> {
    fn shrink_list(&self, list: &mut Value) {
        let Some(list) = list.as_array_mut() else { return };
        list.retain_mut(|step| self.shrink(step));
    }

    /// Yeses that let something be drawn.
    fn for_drawing(&self) -> impl Iterator<Item = &&Value> {
        // Asked about something with no size that is gone at once, `covers` answers for the kind alone.
        let any = Does { draws: true, card: self.card, pictures: !self.card, shown_ms: Some(0.0), ..Does::default() };
        self.yeses.iter().filter(move |yes| needs::covers(std::slice::from_ref(*yes), &any))
    }

    /// The most of one field among these yeses. A yes that does not name it sets no limit.
    fn most<'v>(yeses: impl Iterator<Item = &'v &'v Value>, field: &str) -> Option<f64> {
        let mut most: Option<f64> = None;
        for yes in yeses {
            let one = yes[field].as_f64()?;
            most = Some(most.map_or(one, |most| most.max(one)));
        }
        most
    }

    /// False: nothing of this step may happen.
    fn shrink(&self, step: &mut Value) -> bool {
        let Some(fields) = step.as_object_mut() else { return false };
        for list in ["do", "pick"] {
            if let Some(inside) = fields.get_mut(list) {
                self.shrink_list(inside);
                if inside.as_array().is_some_and(Vec::is_empty) {
                    return false;
                }
            }
        }
        let (heard, seen) = (heard(fields), seen(fields));
        let sound_ms = self.yeses.iter().filter_map(|yes| yes["sound_ms"].as_f64()).reduce(f64::max);
        if (heard && sound_ms.is_none()) || (seen && self.for_drawing().next().is_none()) {
            return false;
        }
        if sound_ms.is_none() {
            if let Some(with) = fields.get_mut("with").and_then(Value::as_object_mut) {
                with.remove("voice");
            }
        }
        if heard {
            // A sound whose length is not written down anywhere counts as long, so it is cut where the yes ends.
            if let Some(most) = sound_ms {
                let too_long = needs::length(self.data, fields).is_none_or(|lasts| lasts > most);
                cap_time(fields, most as i64, too_long);
            }
        }
        if !seen {
            return true;
        }
        let biggest = self.for_drawing().filter_map(|yes| yes["size"].as_f64()).fold(0.0, f64::max);
        let words = fields.contains_key("text");
        let with = fields.entry("with").or_insert_with(|| Value::Object(Map::new()));
        let mut size = biggest;
        if let Some(with) = with.as_object_mut() {
            let now = with.get("size").and_then(Value::as_f64);
            // Words are wider than a picture when nobody says, so their size is always written down.
            size = now.unwrap_or(if words { biggest } else { 0.1 }).min(biggest);
            with.insert("size".into(), json!(size));
        }
        let fitting = || self.for_drawing().filter(move |yes| yes["size"].as_f64().is_some_and(|most| most >= size));
        if let Some(moving) = Self::most(fitting(), "moving") {
            let each = (moving as i64 / self.drawing).max(1);
            if let Some(with) = with.as_object_mut() {
                if with.get("many").is_some_and(|many| many.as_i64().is_none_or(|many| many > each)) {
                    with.insert("many".into(), json!(each));
                }
            }
        }
        true
    }
}

/// A step is over by `most`: it starts in time, it is not there too long and it does not come again.
/// `write`: say how long even when the step does not, because left out would be longer.
fn cap_time(step: &mut Map<String, Value>, most: i64, write: bool) {
    let at = step.get("at").and_then(Value::as_i64).unwrap_or(0).clamp(0, (most - 50).max(0));
    if step.contains_key("at") {
        step.insert("at".into(), json!(at));
    }
    let lasts = step.get("for").map(|lasts| lasts.as_i64().unwrap_or(i64::MAX));
    if lasts.map_or(write, |lasts| at.saturating_add(lasts) > most) {
        step.insert("for".into(), json!(lasts.unwrap_or(4_000).min(most - at).max(50)));
    }
    step.remove("every");
}

/// Puts one field of one part of a row.
fn set(row: &mut Value, part: &str, field: &str, value: Value) {
    let Some(row) = row.as_object_mut() else { return };
    let part = row.entry(part).or_insert_with(|| Value::Object(Map::new()));
    if let Some(part) = part.as_object_mut() {
        part.insert(field.into(), value);
    }
}
