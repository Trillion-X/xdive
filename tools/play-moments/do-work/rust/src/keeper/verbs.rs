//! The verbs, the same for the app, the command line and AIs. None of them says yes for the person.

use serde_json::{json, Map, Value};

use super::{make, with_blanks, Keeper, Mine, Now, Out, Store, PIECES};
use crate::check::{self, as_id, Checked};
use crate::{data::ME, fill, fit, say, shelf::Press};

/// How many that an AI wrote are remembered until the person keeps one.
const MADE: usize = 50;

/// Why a verb did nothing, in words for whoever asked.
#[derive(Debug)]
pub enum Wrong {
    /// It was asked in a way that means nothing.
    Asked(String),
    /// There is no such thing.
    Nothing(String),
    /// It is not theirs to do.
    Forbidden(String),
    /// It could not be written.
    Broken(String),
}

impl Wrong {
    pub fn words(&self) -> &str {
        match self {
            Wrong::Asked(words) | Wrong::Nothing(words) | Wrong::Forbidden(words) | Wrong::Broken(words) => words,
        }
    }

    /// One word for a program.
    pub fn kind(&self) -> &'static str {
        match self {
            Wrong::Asked(_) => "asked",
            Wrong::Nothing(_) => "nothing",
            Wrong::Forbidden(_) => "forbidden",
            Wrong::Broken(_) => "broken",
        }
    }
}

pub(super) type Answer = Result<Value, Wrong>;

pub(super) fn wrong<T>(words: impl Into<String>) -> Result<T, Wrong> {
    Err(Wrong::Asked(words.into()))
}

/// An AI that asks. It is known by the lasting key of its chat, and its rows carry its name.
#[derive(Clone, Debug)]
pub struct Asker {
    pub key: String,
    pub name: String,
}

fn whole(checked: Checked) -> Result<Value, Wrong> {
    if checked.is_whole() {
        return Ok(checked.row);
    }
    let words: Vec<String> = checked.problems.iter().map(|problem| if problem.at.is_empty() { problem.words.clone() } else { format!("{}: {}", problem.at, problem.words) }).collect();
    wrong(words.join(" "))
}

/// The word itself, or with the first number behind it that nobody has. An id has at most 64 letters, so there is room for it.
fn first_free(wanted: &str, is_free: impl Fn(&str) -> bool) -> String {
    let start: String = wanted.chars().take(58).collect();
    std::iter::once(wanted.to_string()).chain((2..).map(|n| format!("{start}-{n}"))).find(|id| is_free(id)).unwrap_or_default()
}

fn has_blank(row: &Value, name: &str) -> Result<(), Wrong> {
    if row["blanks"][name].is_null() { wrong(format!("“{}” has no blank called “{name}”.", row["name"].as_str().unwrap_or("It"))) } else { Ok(()) }
}

fn name_of(row: &Value) -> &str {
    row["name"].as_str().or(row["id"].as_str()).unwrap_or("It")
}

/// Where a row stands is the person's own. It is kept beside the row, so what came with the app stays as it came.
fn take_group(row: &mut Value) -> Option<String> {
    row.as_object_mut()?.remove("group")?.as_str().map(str::to_string)
}

impl<S: Store> Keeper<S> {
    /// What the app says (`moment:…`) and what everybody may ask (`moments_…`). `ai`: who asks, when it isn't the person.
    pub fn op(&mut self, op: &str, ask: &Value, ai: Option<&Asker>, now: Now, out: &mut Out) -> Answer {
        self.now = now;
        if op.starts_with("moment:") && ai.is_some() {
            return Err(Wrong::Forbidden("Only the app says what happens on the screen. Use moments_play.".into()));
        }
        if ai.is_some() && op != "moments_send" && (self.private(ask) || ask["id"].as_str().is_some_and(|id| self.private_id(id))) {
            return Err(Wrong::Forbidden("Only the person can use their recordings.".into()));
        }
        match op {
            // ---- from the app
            "moment:ready" => Ok(json!({ "ok": true, "play": self.app_came(out) })),
            "moment:state" => {
                self.state = ask["state"].clone();
                let answers = self.shelf.due(&self.data, now.ms as f64, &self.state);
                self.take_answers(answers, out);
                let todo = self.friends.due(&self.data, &mut self.shelf, now.ms, &self.state);
                self.carry(todo, out);
                Ok(json!({ "ok": true }))
            }
            "moment:told" => {
                let Some(event) = ask["event"].as_object().filter(|event| event.get("on").is_some_and(Value::is_string)) else {
                    return wrong("Say what happened: {\"event\": {\"on\": \"saved\"}}.");
                };
                let answers = self.hear(event.clone(), ask["own"] == true, now, out);
                Ok(json!({ "ok": true, "answers": answers }))
            }
            "moment:typed" => Ok(self.typed(ask, out)),
            "moment:count" => self.counted(ask),
            "moment:ended" => {
                let Some(run_key) = ask["run_key"].as_str() else { return wrong("Say which run is over, with its run_key.") };
                // A game with friends is no run of the service's own: it is known by its id.
                if self.friends.playing_together() == Some(run_key) {
                    self.friend_is_over(run_key, ask["stopped"] == true, out);
                }
                self.ended(run_key, out);
                Ok(json!({ "ok": true }))
            }
            "moment:keep" => self.keep_as_it_stands(ask),
            "moment:piece" => self.take_piece(ask),
            // ---- for everybody
            "moments_find" => match ask["choices"].as_str() {
                Some(kind) => self.choices(kind, ask["words"].as_str().unwrap_or_default(), ask["at"].as_str().unwrap_or_default(), ai.is_some()).map_or_else(|| wrong(format!("There are no choices for “{kind}”.")), Ok),
                None => Ok(self.find(ask, ai.is_some())),
            },
            "moments_read" => Ok(self.read(&self.meant(ask)?, ask["lang"].as_str().unwrap_or("en"))),
            "moments_make" if ask["row"].is_object() => self.keep_new(&ask["row"], ask["making"].as_str(), ai, out),
            "moments_make" => wrong("Give the row, or say what should happen in up to 1,000 letters."),
            "moments_change" if ask["keep"] == false => self.tried(ask),
            "moments_change" => self.change(ask, ai, out),
            "moments_play" => self.press(ask, ai, out),
            "moments_stop" => self.stop(ask, out),
            "moments_tell" => self.tell(ask, out),
            "moments_forget" => self.forget(ask, ai, out),
            "moment:people" | "moment:heard" | "moment:answer" | "moment:stop-from" | "moments_people" | "moments_send" | "moments_unsend" => self.friends_op(op, ask, ai, out),
            _ => wrong(format!("unknown op: {op}")),
        }
    }

    /// Words instead of a row, for `moments_make` and `moments_change`: what to ask an AI, and the ready-made ones that come
    /// closest. `format` is `THE-FORMAT.md`. An AI that asks for itself gets the letter and writes the row.
    pub fn letter(&self, op: &str, ask: &Value, format: &str, ai: Option<&Asker>) -> Result<(String, Vec<String>), Wrong> {
        let words = ask["words"].as_str().unwrap_or_default().trim();
        if words.is_empty() || words.chars().count() > 1_000 {
            return wrong("Give the row, or say what should happen in up to 1,000 letters.");
        }
        let from = if op == "moments_change" { Some(self.meant(ask)?) } else { None };
        if self.private(ask) || from.as_ref().is_some_and(|row| self.private(row)) {
            return Err(Wrong::Forbidden("Only the person can use their recordings.".into()));
        }
        let closest = self.closest(words, 3);
        // Two rows that work say more about the format than any rule.
        let like: Vec<Value> = closest.iter().filter_map(|id| self.row(id)).chain(self.ready_made.values().filter(|row| !self.private(row))).take(2).cloned().collect();
        // An app shows them beside the new one. An AI says so when one of them is all the person wants.
        let there: Vec<String> = closest.iter().filter(|_| ai.is_some() && from.is_none()).filter_map(|id| Some(format!("{id}: {}\n", self.reads(self.row(id)?)))).collect();
        Ok((make::letter(format, words, &self.known_words(), &like, from.as_ref(), ai.map(|_| op), &there.concat()), closest))
    }

    /// An AI wrote a row from the person's words. It isn't kept until they say so, with this `making`.
    pub fn wrote(&mut self, making: &str, mut row: Value, by: &str, id: Option<&str>) -> Value {
        // Who made it is written by us, not by the AI.
        row["from"] = json!({ "by": by });
        // A new one is a new one, whatever the AI called it. Kept, it takes nobody's place.
        let new = || self.free_id(check::check(&self.data, &row).row["id"].as_str().unwrap_or("moment"));
        row["id"] = json!(id.map_or_else(new, String::from));
        if self.made.len() >= MADE {
            self.made.remove(0);
        }
        self.made.push((making.to_string(), by.to_string()));
        let mut made = self.read(&row, "en");
        made["making"] = json!(making);
        made
    }

    /// The moment somebody means by its id.
    pub(super) fn wanted(&self, ask: &Value) -> Result<(String, Value), Wrong> {
        let id = ask["id"].as_str().unwrap_or_default();
        self.as_theirs(id).map(|row| (id.to_string(), row)).ok_or_else(|| Wrong::Nothing(format!("There is no moment “{id}”. moments_find lists them.")))
    }

    /// The row they give, which needn't be kept, or the moment they mean by its id.
    pub(super) fn meant(&self, ask: &Value) -> Result<Value, Wrong> {
        if ask["row"].is_object() { Ok(ask["row"].clone()) } else { self.wanted(ask).map(|(_, row)| row) }
    }

    fn read(&self, row: &Value, lang: &str) -> Value {
        let checked = check::check(&self.data, row);
        let id = checked.row["id"].as_str().unwrap_or_default().to_string();
        let friend = self.says_to_a_friend(&checked.needs);
        let mine = self.mine.get(&id);
        let mut named = checked.row.clone();
        if named.is_object() && named["group"].is_null() {
            named["group"] = json!(self.group_of(&id).1);
        }
        let mut said = checked.to_value();
        let first = ["when", "do"].iter().find_map(|part| check::empty_blank(&checked.row, part));
        let more = json!({
            "ok": true, "id": id, "words": self.reads(&checked.row), "sentence": say::read(&self.data, &named, lang),
            "on": self.is_on(&id), "loved": self.loved(&id).is_some(), "blanks": self.blanks_of(&id), "boxes": self.store.boxes(&id),
            "yours": mine.is_some_and(|mine| mine.row.is_some() && mine.maker.is_empty()), "group": named["group"], "instead_of": self.instead_of(&id),
            "says_to_a_friend": friend, "comes": say::comes(&self.data, &checked.row, lang), "forget": self.forgets(&id),
            "asks": first.map(|name| format!("blanks.{name}.start")),
        });
        if let (Some(said), Value::Object(more)) = (said.as_object_mut(), more) {
            said.extend(more);
        }
        // What is kept comes back as it is kept, so whoever asked can tell it from what was changed.
        if self.as_theirs(&id).as_ref() == Some(row) {
            said["row"] = row.clone();
        }
        said
    }

    /// An AI changed a copy of one that is on. When the person says yes to it, it takes that one's place.
    fn instead_of(&self, id: &str) -> Option<String> {
        let mine = self.mine.get(id).filter(|mine| !mine.maker.is_empty() && !mine.maker.starts_with("from:"))?;
        let before = mine.row.as_ref()?["from"]["based_on"].as_array()?.last()?.as_str()?;
        (before != id && self.is_on(before)).then(|| before.to_string())
    }

    /// What `moments_forget` does with it: it is `gone`, or a ready-made one they changed is `as-it-came`. None: there is
    /// nothing of theirs to forget.
    fn forgets(&self, id: &str) -> Option<&'static str> {
        self.mine.get(id).filter(|mine| mine.row.is_some() && !mine.forgotten)?;
        Some(if self.ready_made.contains_key(id) { "as-it-came" } else { "gone" })
    }

    /// What happens when it is sent to somebody, for the line under their face.
    fn says_to_a_friend(&self, needs: &[String]) -> &'static str {
        let yes = |need: &String| self.data.row("actions", need).and_then(|action| action["yes"].as_str()).unwrap_or("every time").to_string();
        let yeses: Vec<String> = needs.iter().map(yes).collect();
        if yeses.iter().any(|yes| yes == "every time") {
            "{name} is asked every time."
        } else if yeses.iter().any(|yes| yes.starts_with("once,")) {
            "{name} is asked, and says for how long."
        } else {
            "{name} is asked once."
        }
    }

    fn free_id(&self, wanted: &str) -> String {
        first_free(wanted, |id| !self.mine.contains_key(id) && !self.ready_made.contains_key(id))
    }

    /// A picture, sound or video of their own: `{kind, name, file}`, `ms` for a sound or a video, and `heard`, the file with
    /// the sound of a video. The app has the files. Here it gets a word that rows can use, and the same file is always the
    /// same word.
    fn take_piece(&mut self, ask: &Value) -> Answer {
        let text = |name: &str| ask[name].as_str().map(str::trim).filter(|text| !text.is_empty());
        let (Some(kind), Some(name), Some(file)) = (text("kind").filter(|kind| ["picture", "sound", "video"].contains(kind)), text("name"), text("file")) else {
            return wrong("Say what it is (picture, sound or video), its name and its file.");
        };
        let name: String = name.chars().take(self.data.most("name") as usize).collect();
        let table = format!("{kind}s");
        let known = |found: &mut dyn FnMut(&String, &Value) -> bool| self.data.table(&table).into_iter().flatten().find(|(id, row)| found(id, row)).map(|(id, row)| (id.clone(), row.clone()));
        let heard = if kind == "video" { text("heard") } else { None };
        let (id, mut row) = known(&mut |_, row| row["file"] == file).unwrap_or_else(|| {
            let id = first_free(&as_id(&name, 58), |id| self.data.row(&table, id).is_none());
            let mut row = json!({ "words": name, "file": file, "own": true });
            if kind == "sound" {
                row["takes"] = json!([{ "file": file, "ms": ask["ms"] }]);
            }
            (id, row)
        });
        // How long a video is, and the sound that lies beside it, also for one that was brought before videos were heard.
        if kind == "video" && !ask["ms"].is_null() {
            row["ms"] = ask["ms"].clone();
            if let Some(heard) = heard {
                row["takes"] = json!([{ "file": heard, "ms": ask["ms"] }]);
            }
        }
        // How big a video is and a small picture of it, so it can be asked about before it goes anywhere.
        for name in ["bytes", "still"] {
            if kind == "video" && !ask[name].is_null() {
                row[name] = ask[name].clone();
            }
        }
        if ask["recording"] == true { row["recording"] = json!(true); }
        // One they forgot is there again.
        row["inside"] = json!(false);
        self.put_piece(&table, &id, &row)?;
        Ok(json!({ "ok": true, "kind": kind, "id": id, "name": row["words"], "words": "", "value": format!("{kind}:{id}"), "file": file, "row": row }))
    }

    fn put_piece(&mut self, table: &str, id: &str, row: &Value) -> Result<(), Wrong> {
        let mut held = self.store.kept(PIECES);
        if !held.is_object() {
            held = json!({});
        }
        held[table][id] = row.clone();
        self.data.add(&held);
        self.store.keep(PIECES, &held).map_err(Wrong::Broken)
    }

    /// A piece of their own that they don't want to see any more. What uses it still has it.
    fn forget_piece(&mut self, kind: &str, id: &str, is_back: bool, ai: Option<&Asker>) -> Answer {
        let table = format!("{kind}s");
        let Some(mut row) = self.data.row(&table, id).filter(|row| row["own"] == true).cloned() else {
            return Err(Wrong::Nothing(format!("There is no {kind} of their own called “{id}”.")));
        };
        if ai.is_some() {
            return Err(Wrong::Forbidden("Only the person can forget what they brought themselves.".into()));
        }
        row["inside"] = json!(!is_back);
        self.put_piece(&table, id, &row)?;
        Ok(json!({ "ok": true, "id": format!("{kind}:{id}"), "name": row["words"], "undo": !is_back }))
    }

    /// The only place where something of the person's changes. How it was before can be brought back.
    fn put_mine(&mut self, id: &str, now: Mine, out: &mut Out) -> Result<(), Wrong> {
        if self.mine.get(id) != Some(&now) {
            self.store.keep_mine(id, self.mine.get(id), &now).map_err(Wrong::Broken)?;
            self.mine.insert(id.to_string(), now);
            self.changed(id, out);
        }
        Ok(())
    }

    fn changed(&mut self, id: &str, out: &mut Out) {
        self.shelve(id);
        out.push(json!({ "type": "moments:changed", "id": id }));
    }

    /// A new row. An AI's is off until the person switches it on, and says whose it is. What an AI wrote from the person's
    /// own words (`making`) is theirs and carries its name.
    fn keep_new(&mut self, row: &Value, making: Option<&str>, ai: Option<&Asker>, out: &mut Out) -> Answer {
        let mut row = whole(check::check(&self.data, row))?;
        // An AI that sends its own once more mends it.
        if ai.is_some_and(|ai| row["id"].as_str().and_then(|id| self.mine.get(id)).is_some_and(|mine| mine.maker == ai.key && !mine.forgotten)) {
            return self.change(&json!({ "id": row["id"], "row": row }), ai, out);
        }
        let id = self.free_id(row["id"].as_str().unwrap_or("moment"));
        row["id"] = json!(id);
        let group = take_group(&mut row);
        let wrote = making.filter(|_| ai.is_none()).and_then(|making| self.made.iter().find(|(key, _)| key == making)).map(|(_, by)| by.clone());
        // What a friend made keeps their name, and is off like everything somebody else made.
        let friend = row["from"]["by"].as_str().filter(|by| ai.is_none() && wrote.is_none() && !by.eq_ignore_ascii_case("you")).map(|by| format!("from:{by}"));
        if let Some(by) = wrote {
            row["from"] = json!({ "by": by });
        } else if friend.is_none() {
            sign(&mut row, ai, None);
        }
        // Where it stood on a friend's computer is theirs.
        let group = group.filter(|_| friend.is_none());
        let maker = ai.map(|ai| ai.key.clone()).or(friend).unwrap_or_default();
        self.put_mine(&id, Mine { row: Some(row.clone()), maker, group, ..Mine::default() }, out)?;
        Ok(self.read(&row, "en"))
    }

    /// What `put`, `add` and `drop` make of a row.
    fn stepped(&self, mut row: Value, ask: &Value) -> Answer {
        let steps: [(&str, fn(&Keeper<S>, &Value, &Value) -> Result<Checked, String>); 3] = [
            ("put", |inner, row, put| say::put(&inner.data, row, put["at"].as_str().unwrap_or_default(), &put["value"])),
            ("add", |inner, row, add| say::add(&inner.data, row, add["after"].as_str().unwrap_or("do"), &add["step"])),
            ("drop", |inner, row, at| say::drop(&inner.data, row, at.as_str().unwrap_or_default())),
        ];
        for (name, step) in steps {
            if !ask[name].is_null() {
                row = whole(step(self, &row, &ask[name]).map_err(Wrong::Asked)?)?;
            }
        }
        Ok(row)
    }

    /// While the person still tries things: the row comes back changed, and nothing is kept.
    fn tried(&self, ask: &Value) -> Answer {
        let row = self.stepped(self.meant(ask)?, ask)?;
        let blanks = ask["blanks"].as_object().cloned().unwrap_or_default();
        blanks.keys().try_for_each(|name| has_blank(&row, name))?;
        Ok(self.read(&with_blanks(row, &blanks), "en"))
    }

    fn change(&mut self, ask: &Value, ai: Option<&Asker>, out: &mut Out) -> Answer {
        if ask["undo"] == true {
            return self.undo(ask, ai, out);
        }
        let (mut id, before) = self.wanted(ask)?;
        if ai.is_some() && ask["on"] == true {
            return Err(Wrong::Forbidden("Only the person switches a moment on. Tell them its name, and that it is waiting.".into()));
        }
        if ai.is_some() && !ask["loved"].is_null() {
            return Err(Wrong::Forbidden("Only the person puts a heart on a moment.".into()));
        }
        let mut mine = self.mine.get(&id).cloned().unwrap_or_default();
        let is_whole = ask["row"].is_object();
        let mut row = if is_whole { whole(check::check(&self.data, &ask["row"]))? } else { before.clone() };
        if let Some(group) = mine.group.as_ref().filter(|_| !is_whole) {
            row["group"] = json!(group);
        }
        row = self.stepped(row, ask)?;
        let group = take_group(&mut row);
        // A whole row that names no group stays where it stands.
        let is_moved = group != mine.group && (group.is_some() || !is_whole);
        // The same with everything written out is nothing new.
        let mut is_new = row != before && (!is_whole || row != check::check(&self.data, &before).row);
        if let Some(ai) = ai.filter(|ai| mine.row.is_none() || mine.maker != ai.key) {
            // What isn't the AI's own stays as it is. It gets a copy, which is off.
            if !is_new && !is_moved && ask["blanks"].is_null() {
                if ask["on"] != false {
                    return wrong("Say what to change: put, add, drop, blanks or words.");
                }
            } else {
                (id, is_new) = (self.free_id(&id), true);
                mine = Mine { row: Some(row.clone()), blanks: mine.blanks, maker: ai.key.clone(), ..Mine::default() };
            }
        }
        if is_new {
            row["id"] = json!(id);
            // Who made it stays on it when the person changes something in their own.
            if ai.is_none() && mine.row.is_some() {
                if let Some(fields) = row.as_object_mut() {
                    fields.remove("from");
                    fields.extend(before.get("from").map(|from| ("from".to_string(), from.clone())));
                }
            } else {
                sign(&mut row, ai, before["id"].as_str().filter(|_| mine.row.is_none() || before["id"] != id.as_str()));
            }
            mine.row = Some(row.clone());
            // Their words are in the row now.
            mine.blanks.clear();
        }
        if let Some(blanks) = ask["blanks"].as_object() {
            for name in blanks.keys() {
                has_blank(&row, name)?;
            }
            mine.blanks.extend(blanks.clone());
            mine.blanks.retain(|_, value| !value.is_null());
            // It may run right now.
            for (run_key, run) in self.running.iter_mut().filter(|(_, run)| run.row["id"] == id.as_str()) {
                run.blanks.extend(blanks.clone());
                out.push(json!({ "type": "moment:fill", "run_key": run_key, "blanks": blanks }));
            }
        }
        // Whoever says when it should come wants it to come.
        let says_when = |(name, value): (&String, &Value)| !value.is_null() && row["when"].to_string().contains(&format!("{{{name}}}"));
        let is_told_when = ai.is_none() && ask["blanks"].as_object().is_some_and(|blanks| blanks.iter().any(says_when));
        let on = ask["on"].as_bool().or(is_told_when.then_some(true));
        let instead_of = self.instead_of(&id).filter(|_| on == Some(true));
        mine.on = on.or(mine.on);
        if let Some(loved) = ask["loved"].as_bool() {
            mine.loved = Some(if loved { self.now.ms } else { 0 });
        }
        if is_moved {
            mine.group = group;
        }
        self.put_mine(&id, mine, out)?;
        if ask["on"] == false {
            self.say_goodbye(&id, out);
        }
        if let Some(before) = instead_of {
            self.change(&json!({ "id": before, "on": false }), None, out)?;
        }
        let row = self.as_theirs(&id).unwrap_or(row);
        Ok(self.read(&row, "en"))
    }

    fn undo(&mut self, ask: &Value, ai: Option<&Asker>, out: &mut Out) -> Answer {
        let id = ask["id"].as_str().unwrap_or_default().to_string();
        if ai.is_some_and(|ai| self.mine.get(&id).is_none_or(|mine| mine.maker != ai.key)) {
            return Err(Wrong::Forbidden("You can only step back in what you made yourself.".into()));
        }
        match self.store.step_back(&id).map_err(Wrong::Broken)? {
            None => return wrong("There is nothing to undo."),
            Some(Some(before)) => _ = self.mine.insert(id.clone(), before),
            Some(None) => _ = self.mine.remove(&id),
        }
        self.changed(&id, out);
        match self.as_theirs(&id) {
            Some(row) => Ok(self.read(&row, "en")),
            None => Ok(json!({ "ok": true, "id": id, "gone": true })),
        }
    }

    /// Plays one now. The person's own press skips `rest` and `most`. On one that waits for something to happen it is a test,
    /// unless they say what happened. An AI's press is a visitor's: something the person switched on may play, and of the
    /// rest only what needs no yes.
    fn press(&mut self, ask: &Value, ai: Option<&Asker>, out: &mut Out) -> Answer {
        let (id, row) = if ask["row"].is_object() && ai.is_none() {
            let row = whole(check::check(&self.data, &ask["row"]))?;
            // Not kept yet, so it is only tried.
            let mut event = ask["event"].as_object().cloned().unwrap_or_default();
            event.insert("on".into(), json!("tap"));
            self.as_a_test(&row, &ask["blanks"].as_object().cloned().unwrap_or_default(), &mut event);
            event.entry("name").or_insert(json!(ME));
            let answer = json!({ "answer": "play", "row": row, "event": event, "blanks": ask["blanks"] });
            return Ok(self.pressed(vec![answer], &row, out));
        } else {
            self.wanted(ask)?
        };
        let mut event = ask["event"].as_object().cloned().unwrap_or_default();
        let says_what = event.keys().any(|fact| !matches!(fact.as_str(), "on" | "it"));
        event.entry("on").or_insert(json!("tap"));
        event.insert("row".into(), json!(id));
        if ask["test"].as_bool().unwrap_or(ai.is_none() && !says_what && !self.by_hand(&row)) {
            let mut blanks = self.blanks_of(&id);
            blanks.extend(ask["blanks"].as_object().cloned().unwrap_or_default());
            self.as_a_test(&row, &blanks, &mut event);
        }
        let answers = match ai {
            None => {
                event.entry("name").or_insert(json!(ME));
                // A press may be on one that isn't on: it has to be on the shelf for that moment.
                let is_on = self.is_on(&id);
                if !is_on {
                    self.shelf.put(&self.data, &row, Some(false));
                }
                let mut answers = self.shelf.hear(&self.data, &Value::Object(event), true, self.now.ms as f64, &self.state);
                for answer in answers.iter_mut().filter(|answer| answer["row"] == id.as_str()) {
                    answer["blanks"] = ask["blanks"].clone();
                }
                answers
            }
            Some(ai) => {
                let needs = check::check(&self.data, &row).needs;
                let lands_at_once = |need: &String| self.data.row("actions", need).is_some_and(|action| action["yes"] == "on for friends");
                let yeses: Vec<String> = if self.is_on(&id) { needs } else { needs.into_iter().filter(lands_at_once).collect() };
                let mut answer = self.shelf.may(&self.data, &row, &format!("ai:{}", ai.key), &yeses, Press::No, self.now.ms as f64, &self.state);
                if answer["answer"] == "play" {
                    answer["moment"] = row.clone();
                    answer["event"]["name"] = json!(ai.name);
                }
                vec![answer]
            }
        };
        Ok(self.pressed(answers, &row, out))
    }

    /// Words the person typed where they talk to their AIs. When a moment waits for exactly these, it plays, and no AI is
    /// asked (`taken`). What it wants said may be typed too.
    fn typed(&mut self, ask: &Value, out: &mut Out) -> Value {
        let words = ask["words"].as_str().unwrap_or_default().trim();
        let events = ["typed", "said"].map(|on| Map::from_iter([("on".to_string(), json!(on)), ("words".to_string(), json!(words))]));
        let Some(event) = events.into_iter().find(|event| self.is_awaited(event, self.now)) else { return json!({ "ok": true, "taken": false }) };
        let answers = self.hear(event, true, self.now, out);
        json!({ "ok": true, "taken": true, "answers": answers })
    }

    /// Something happened that this computer can't see by itself, such as a sale. Whoever knows it says so: an AI, or one line
    /// in the person's own shop. The same `id` counts once. What this computer sees by itself can't be told, so nobody can
    /// make up that an AI finished or that a friend came.
    fn tell(&mut self, ask: &Value, out: &mut Out) -> Answer {
        let mut event = ask["event"].as_object().cloned().unwrap_or_default();
        let on = event.get("on").and_then(Value::as_str).unwrap_or_default().trim().to_lowercase();
        if on.is_empty() {
            return wrong("Say what happened: {\"event\": {\"on\": \"sale\", \"name\": \"Juno\", \"amount\": 25, \"id\": \"order-17\"}}.");
        }
        if self.data.row("events", &on).is_some_and(|event| event["told"] != true) {
            return Err(Wrong::Forbidden(format!("“{on}” happens by itself, so nobody can say it did. Tell a word of your own, and let the moment wait for that.")));
        }
        // It is real, and it is for everybody who waits for it.
        event.remove("test");
        event.remove("row");
        if self.shelf.knows(&event) {
            return Ok(json!({ "ok": true, "plays": [], "words": "That was told already, so nothing plays twice." }));
        }
        event.insert("on".into(), json!(on));
        let heard = |row: &Value| row["when"].as_array().into_iter().flatten().any(|trigger| trigger["on"].as_str().is_some_and(|word| word.eq_ignore_ascii_case(&on)));
        let off: Vec<String> = self.mine.keys().filter(|id| !self.is_on(id)).filter_map(|id| self.row(id)).filter(|row| heard(row)).filter_map(|row| row["name"].as_str().map(str::to_string)).collect();
        let answers = self.hear(event, false, self.now, out);
        let plays: Vec<Value> = answers.iter().filter_map(|said| {
            let row = self.row(said["row"].as_str()?)?;
            let words = self.in_a_sentence(said, row).unwrap_or_else(|| format!("“{}” plays.", name_of(row)));
            Some(json!({ "id": said["row"], "name": name_of(row), "answer": said["answer"], "words": words }))
        }).collect();
        let mut words: Vec<String> = plays.iter().filter_map(|one| one["words"].as_str().map(str::to_string)).collect();
        if words.is_empty() {
            words.push(format!("No moment that is on waits for “{on}”."));
        }
        if !off.is_empty() {
            words.push(format!("Off, until the person switches it on: {}.", fill::names_in_words(&off, "and", "more")));
        }
        Ok(json!({ "ok": true, "plays": plays, "words": words.join(" ") }))
    }

    /// A test shows what the first thing the row waits for would bring: what is given with it, else the usual, and where that
    /// would never have played it, the nearest that would.
    fn as_a_test(&self, row: &Value, blanks: &Map<String, Value>, event: &mut Map<String, Value>) {
        event.insert("test".into(), json!(true));
        let trigger = &self.as_it_waits(row, blanks)["when"][0];
        let Some(such) = self.data.row("events", trigger["on"].as_str().unwrap_or_default()) else { return };
        for (name, usual) in such["try"].as_object().into_iter().flatten() {
            event.entry(name.as_str()).or_insert(usual.clone());
        }
        // A blank nobody filled in asks for nothing.
        for (name, wanted) in trigger["if"].as_object().into_iter().flatten().filter(|(_, wanted)| !wanted.is_null() && **wanted != "") {
            if fit::fits(Some(&json!({ (name.as_str()): wanted })), event) {
                continue;
            }
            let is = event.get(name).and_then(Value::as_f64).unwrap_or(f64::MIN);
            let nearest = |some: &Vec<Value>| {
                let above = some.iter().find(|one| one.as_f64().is_some_and(|one| one >= is));
                above.or_else(|| some.iter().rfind(|one| one.is_number())).or(some.first()).cloned()
            };
            let fitting = wanted.as_array().map_or_else(|| Some(wanted.clone()), nearest).unwrap_or_default();
            // "$25" is the amount in words, so it changes with it.
            for (words, rule) in such["facts"].as_object().into_iter().flatten().filter(|(_, rule)| rule["of"] == name.as_str()) {
                if let Some(shape) = rule["as"].as_str() {
                    event.insert(words.clone(), json!(shape.replace("{}", &fill::in_words(&fitting))));
                }
            }
            event.insert(name.clone(), fitting);
        }
    }

    fn pressed(&mut self, answers: Vec<Value>, row: &Value, out: &mut Out) -> Value {
        let said = self.take_answers(answers, out).into_iter().next().unwrap_or_default();
        let words = self.in_a_sentence(&said, row).map_or_else(|| said["words"].clone(), |words| json!(words));
        json!({ "ok": true, "answer": said["answer"], "run_key": said["run_key"], "words": words })
    }

    /// The shelf says why in a few words. Whoever asked reads a sentence. None: it plays, and that is all there is to say.
    fn in_a_sentence(&self, said: &Value, row: &Value) -> Option<String> {
        let (name, why) = (name_of(row), said["words"].as_str().unwrap_or("nothing in it can play"));
        match said["answer"].as_str() {
            Some("play") if !self.app_is_here => Some("Nothing is open that could show it, so nobody saw it.".into()),
            Some("play" | "words") => None,
            Some("smaller") => Some(format!("“{name}” plays, but smaller: {why}.")),
            _ => Some(why.strip_prefix("it ").map_or_else(|| format!("“{name}” doesn’t play now: {why}."), |why| format!("“{name}” {why}."))),
        }
    }

    /// One run, every run of one moment, or everything, also what waits in the line.
    fn stop(&mut self, ask: &Value, out: &mut Out) -> Answer {
        let (id, run_key) = (ask["id"].as_str(), ask["run_key"].as_str());
        if id.is_none() && run_key.is_none() {
            out.push(json!({ "type": "moment:stop" }));
            // Whoever sent something hears that it was stopped. What they may do stays as it is.
            let todo = self.friends.stop_everything(&self.data, &mut self.shelf);
            self.carry(todo, out);
            let all = std::mem::take(&mut self.running);
            for (run_key, _) in all.iter().filter(|(_, run)| run.stays) {
                let kept = self.store.stays(run_key, None);
                self.said(kept, out);
            }
            let mut waiting: Vec<String> = all.values().filter(|run| run.line).map(|run| run.id().to_string()).collect();
            while let Some(id) = waiting.pop() {
                let next = self.shelf.done(&self.data, &id, self.now.ms as f64, &self.state);
                waiting.extend(next.iter().filter(|answer| answer["line"] == true).filter_map(|answer| Some(answer["row"].as_str()?.to_string())));
            }
            self.stale = true;
            return Ok(json!({ "ok": true, "stopped": all.len() }));
        }
        let stopped = self.stop_these(|key, run| run_key == Some(key) || id == Some(run), out);
        if stopped == 0 {
            return Err(Wrong::Nothing("That doesn’t play right now.".into()));
        }
        Ok(json!({ "ok": true, "stopped": stopped }))
    }

    /// Switched off while it runs: it ends the way its row says, and the app tells when that is over. A stop is at once.
    fn say_goodbye(&mut self, id: &str, out: &mut Out) {
        let run_keys: Vec<String> = self.running.iter().filter(|(_, run)| run.id() == id).map(|(run_key, _)| run_key.clone()).collect();
        for run_key in run_keys {
            if self.app_is_here {
                out.push(json!({ "type": "moment:end", "run_key": run_key }));
            } else {
                self.ended(&run_key, out);
            }
        }
    }

    /// How a moment with `how.keep` stands now. After a restart the app gets it back and gives it to its core.
    fn keep_as_it_stands(&mut self, ask: &Value) -> Answer {
        let run_key = ask["run_key"].as_str().unwrap_or_default();
        let Some(run) = self.running.get_mut(run_key).filter(|run| run.stays) else {
            return Err(Wrong::Nothing("Nothing that stays has this run_key.".into()));
        };
        run.kept = ask["kept"].clone();
        self.store.stays(run_key, Some(&run.held())).map_err(Wrong::Broken)?;
        Ok(json!({ "ok": true }))
    }

    fn stop_these(&mut self, which: impl Fn(&str, &str) -> bool, out: &mut Out) -> usize {
        let run_keys: Vec<String> = self.running.iter().filter(|(run_key, run)| which(run_key, run.id())).map(|(run_key, _)| run_key.clone()).collect();
        for run_key in &run_keys {
            out.push(json!({ "type": "moment:stop", "run_key": run_key }));
            self.friend_is_over(run_key, true, out);
            self.ended(run_key, out);
        }
        run_keys.len()
    }

    /// A clip is erased for good. Keep a shared file until its last moment goes.
    fn erase_recording(&mut self, word: &str, answer: &mut Value) -> Result<(), Wrong> {
        let Some(id) = word.strip_prefix("video:") else { return Ok(()) };
        let Some(video) = self.data.row("videos", id).filter(|row| row["recording"] == true) else { return Ok(()) };
        if self.mine.values().filter(|mine| !mine.forgotten).any(|mine| {
            let mut used = Vec::new();
            for value in mine.row.iter().chain(mine.blanks.values()) {
                super::friends::strings(value, &mut used);
            }
            used.contains(&word)
        }) {
            return Ok(());
        }
        let file = video["file"].clone();
        let mut held = self.pieces();
        if let Some(videos) = held["videos"].as_object_mut() { videos.remove(id); }
        self.store.keep(PIECES, &held).map_err(Wrong::Broken)?;
        self.data.remove("videos", id);
        answer["discard_recording"] = file;
        answer["undo"] = json!(false);
        Ok(())
    }

    /// Takes one out of sight. A changed ready-made one becomes as it came.
    fn forget(&mut self, ask: &Value, ai: Option<&Asker>, out: &mut Out) -> Answer {
        if let Some((kind, id)) = ask["id"].as_str().and_then(|id| id.split_once(':')) {
            let mut answer = self.forget_piece(kind, id, ask["undo"] == true, ai)?;
            if ask["undo"] != true { self.erase_recording(ask["id"].as_str().unwrap_or_default(), &mut answer)?; }
            return Ok(answer);
        }
        if ask["undo"] == true {
            return self.undo(ask, ai, out);
        }
        let (id, row) = self.wanted(ask)?;
        let mut mine = self.mine.get(&id).cloned().unwrap_or_default();
        if ai.is_some_and(|ai| mine.row.is_none() || mine.maker != ai.key) {
            return Err(Wrong::Forbidden("You can only forget what you made yourself.".into()));
        }
        self.stop_these(|_, run| run == id, out);
        mine.on = Some(false);
        if mine.row.is_some() && self.ready_made.contains_key(&id) {
            (mine.row, mine.blanks) = (None, Map::new());
            // What came with this app came switched on.
            mine.on = Some(false).filter(|_| !self.home.contains(&id));
        } else {
            mine.forgotten = true;
        }
        self.put_mine(&id, mine, out)?;
        let mut answer = json!({ "ok": true, "id": id, "name": row["name"], "undo": true });
        if let Some(word) = row["do"][0]["play"].as_str() {
            self.erase_recording(word, &mut answer)?;
        }
        Ok(answer)
    }

    /// The app says that a box changed. Only a kept one is written, and never by a test.
    fn counted(&mut self, ask: &Value) -> Answer {
        let id = ask["row"].as_str().unwrap_or_default();
        let Some(boxes) = ask["boxes"].as_object() else { return wrong("Say which boxes changed.") };
        if ask["test"] == true || ask["keep"] != true {
            return Ok(json!({ "ok": true, "kept": 0 }));
        }
        let Some(row) = self.running.values().map(|run| &run.row).find(|row| row["id"] == id).or_else(|| self.row(id)) else {
            return Err(Wrong::Nothing(format!("There is no moment “{id}”.")));
        };
        let most = self.data.most("box");
        let kept: Vec<(&String, &str, f64)> = boxes.iter().filter_map(|(name, number)| {
            let spec = &row["count"][name.as_str()];
            let who = if spec["each"] == true { ask["who"].as_str().unwrap_or_default() } else { "" };
            let number = number.as_f64().filter(|_| spec["keep"] == true && (spec["each"] != true || !who.is_empty()))?;
            Some((name, who, number.clamp(0.0, spec["most"].as_f64().unwrap_or(most))))
        }).collect();
        for (name, who, number) in &kept {
            self.store.keep_box(id, name, who, *number).map_err(Wrong::Broken)?;
        }
        Ok(json!({ "ok": true, "kept": kept.len() }))
    }
}

/// Whose it is: an AI's row carries its name, the person's own carries none. `based_on` says what it was made from.
fn sign(row: &mut Value, ai: Option<&Asker>, based_on: Option<&str>) {
    let mut from = row["from"].as_object().cloned().unwrap_or_default();
    match ai {
        Some(ai) => _ = from.insert("by".into(), json!(ai.name)),
        None => _ = from.remove("by"),
    }
    if let Some(id) = based_on {
        let mut all: Vec<Value> = from.get("based_on").and_then(Value::as_array).cloned().unwrap_or_default();
        all.retain(|one| one != id);
        all.push(json!(id));
        from.insert("based_on".into(), json!(&all[all.len().saturating_sub(20)..]));
    }
    row["from"] = Value::Object(from);
}
