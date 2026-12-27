//! Moments to and from friends, for somebody who has a keeper. Every rule is in `crate::friends`, the same one a page in a
//! browser uses. Here it gets its memory, the person's own moments, and its way to the app.
//!
//! From the app: `moment:people` (who is in the room, from the connections it checked), `moment:heard` (a message that came,
//! and whose connection brought it), `moment:answer` (the card), `moment:stop-from`.
//! To the app: `moment:tell` (a message for somebody, which the app seals and sends), `moment:card`, `moment:card-gone`,
//! `moment:answer`, `moment:back`, and `moment:play` with `from`. Its `pieces` are the pictures that came along, as bytes.
//! For everybody: `moments_people`, `moments_send`, `moments_unsend`.

use super::verbs::{wrong, Answer};
use super::{Asker, Keeper, Out, Running, Store, Wrong, PIECES};
use crate::{check, fill, friends::{self, Friends}};
use serde_json::{json, Map, Value};
use std::collections::BTreeMap;

/// Under this name the store keeps what friends may.
pub(super) const KEPT: &str = "friends";

/// Every word somewhere in it.
pub(super) fn strings<'a>(value: &'a Value, found: &mut Vec<&'a str>) {
    match value {
        Value::String(text) => found.push(text),
        Value::Array(list) => list.iter().for_each(|one| strings(one, found)),
        Value::Object(fields) => fields.values().for_each(|one| strings(one, found)),
        _ => {}
    }
}

impl<S: Store> Keeper<S> {
    pub(super) fn friends_op(&mut self, op: &str, ask: &Value, ai: Option<&Asker>, out: &mut Out) -> Answer {
        let text = |name: &str| ask[name].as_str().unwrap_or_default();
        let (now, midnight) = (self.now.ms, self.now.midnight());
        let todo = match op {
            "moment:people" => return self.people_are(ask, out),
            "moment:heard" => self.friends.hear(&self.data, &mut self.shelf, text("from"), &ask["message"], now, &self.state),
            "moment:answer" => self.friends.answer(&self.data, &mut self.shelf, text("from"), ask["shown"].as_u64().unwrap_or(0), text("choice"), now, midnight, &self.state),
            "moment:stop-from" => self.friends.stop_from(&self.data, &mut self.shelf, text("from")),
            "moments_unsend" => self.friends.unsend(text("id")),
            "moments_send" => return self.send(ask, ai, out),
            _ => {
                let mut list = self.friends.list(&self.data);
                list["ok"] = json!(true);
                return Ok(list);
            }
        };
        self.carry(todo, out);
        Ok(json!({ "ok": true }))
    }

    /// Who is in the room now. `people` is null when the person is in none, and empty when they are alone in one. Whoever
    /// comes or goes from the second list on is something that happens.
    fn people_are(&mut self, ask: &Value, out: &mut Out) -> Answer {
        let before = self.friends.faces();
        let todo = self.friends.people(&self.data, &mut self.shelf, &ask["people"], ask["may_send"] == true, self.now.ms, &self.state);
        self.carry(todo, out);
        let was_here = std::mem::replace(&mut self.in_a_room, ask["people"].is_array());
        if was_here && self.in_a_room {
            let now = self.friends.faces();
            let news = |some: &BTreeMap<String, String>, others: &BTreeMap<String, String>, on: &str| -> Vec<Value> {
                some.iter().filter(|(whose, _)| !others.contains_key(*whose)).map(|(_, name)| json!({ "on": on, "name": name })).collect()
            };
            for event in news(&now, &before, "room.joined").into_iter().chain(news(&before, &now, "room.left")) {
                self.hear(event.as_object().cloned().unwrap_or_default(), false, self.now, out);
            }
        }
        Ok(json!({ "ok": true }))
    }

    /// A recording can include everything on the screen, even inside another moment.
    pub(super) fn private(&self, value: &Value) -> bool {
        let mut words = Vec::new();
        strings(value, &mut words);
        let mut seen = std::collections::HashSet::new();
        while let Some(word) = words.pop() {
            if matches!(word, "clip.wanted" | "clip-the-last" | "moment:clip-the-last") { return true; }
            if let Some(id) = word.strip_prefix("video:") {
                if self.data.row("videos", id).is_some_and(|row| row["own"] == true) { return true; }
            }
            if let Some(id) = word.strip_prefix("moment:").filter(|id| seen.insert(id.to_string())) {
                if let Some(row) = self.row(id) { strings(row, &mut words); }
                if let Some(mine) = self.mine.get(id) { mine.blanks.values().for_each(|v| strings(v, &mut words)); }
            }
        }
        false
    }

    pub(super) fn private_id(&self, id: &str) -> bool {
        self.private(&Value::String(format!("moment:{id}")))
    }

    /// What `moments_send` would send: only an app's own screen may give a whole row, and only the person sends a video of
    /// theirs, because it can show everything that was on their screen.
    fn letter_to_a_friend(&self, ask: &Value, ai: Option<&Asker>) -> Result<(Value, Map<String, Value>), Wrong> {
        let row = if ai.is_none() { self.meant(ask)? } else { self.wanted(ask)?.1 };
        let blanks = ask["blanks"].as_object().cloned().unwrap_or_default();
        if ai.is_some() && (self.private(&row) || self.private(ask)) {
            return Err(Wrong::Forbidden("A video of theirs can show everything that was on their screen, so only the person sends it.".into()));
        }
        Ok((row, blanks))
    }

    /// Pictures of the person's own that are in what they send, `{"picture:my-dog": its row}`. The friend has no other way to
    /// them, so the app reads their files and gives them to `moments_send` as `pieces`, in base64.
    pub fn goes_along(&self, ask: &Value, ai: Option<&Asker>) -> Result<Map<String, Value>, Wrong> {
        let (row, blanks) = self.letter_to_a_friend(ask, ai)?;
        let mut words = Vec::new();
        strings(&row, &mut words);
        blanks.values().for_each(|value| strings(value, &mut words));
        let (own, mut along) = (self.store.kept(PIECES), Map::new());
        for word in words {
            let Some((kind, id)) = word.split_once(':') else { continue };
            let piece = &own[format!("{kind}s")][id];
            if piece.is_null() {
                continue;
            }
            if kind != "picture" {
                return wrong(format!("“{}” is a {kind} of your own, and only pictures go along so far.", piece["words"].as_str().unwrap_or(id)));
            }
            along.insert(word.to_string(), piece.clone());
        }
        Ok(along)
    }

    /// To some, by their name or their id, or to everybody in the room. An AI sends under its person's name and its own.
    fn send(&mut self, ask: &Value, ai: Option<&Asker>, out: &mut Out) -> Answer {
        let (row, blanks) = self.letter_to_a_friend(ask, ai)?;
        let here = self.friends.list(&self.data)["people"].as_array().cloned().unwrap_or_default();
        let to = match &ask["to"] {
            Value::Null => None,
            to => {
                let wanted: Vec<&str> = to.as_array().map_or_else(|| to.as_str().into_iter().collect(), |all| all.iter().filter_map(Value::as_str).collect());
                let is = |person: &Value, who: &str| person["id"] == who || person["name"].as_str().is_some_and(|name| name.eq_ignore_ascii_case(who));
                if let Some(who) = wanted.iter().find(|who| here.iter().filter(|person| is(person, who)).count() != 1) {
                    let names: Vec<&str> = here.iter().filter_map(|person| person["name"].as_str()).collect();
                    return wrong(if names.is_empty() { friends::sentence(&self.data, "nobody", "") } else { format!("Which one is “{who}”? In the room now: {}.", names.join(", ")) });
                }
                let ids = wanted.iter().filter_map(|who| here.iter().find(|person| is(person, who)));
                Some(ids.map(|person| person["id"].clone()).collect::<Vec<Value>>())
            }
        };
        if !self.inside(&row, &blanks).is_empty() {
            return wrong(format!("“{}” plays another moment of yours in it, and that one can’t go along yet.", row["name"].as_str().unwrap_or("It")));
        }
        self.count += 1;
        let id = format!("{:x}-{:x}", self.now.ms, self.count);
        let letter = json!({ "id": id, "row": row, "blanks": blanks, "to": to, "by": ai.map(|ai| ai.name.clone()), "pieces": ask["pieces"], "me": ask["me"] });
        let todo = self.friends.send(&self.data, &mut self.shelf, &letter, self.now.ms, &self.state).map_err(Wrong::Asked)?;
        let to: Vec<Value> = todo.iter().map(|one| one["to"].clone()).collect();
        let names: Vec<String> = here.iter().filter(|person| to.contains(&person["id"])).filter_map(|person| Some(person["name"].as_str()?.to_string())).collect();
        self.carry(todo, out);
        let words = format!("“{}” is on its way to {}. They are asked first.", row["name"].as_str().unwrap_or("It"), fill::names_in_words(&names, self.data.word("and"), self.data.word("more")));
        Ok(json!({ "ok": true, "id": id, "to": to, "words": words }))
    }

    /// Does what the rules said is to be done.
    pub(super) fn carry(&mut self, todo: Vec<Value>, out: &mut Out) {
        for mut one in todo {
            let kind = one["c"].as_str().unwrap_or_default().to_string();
            let run_key = one["run_key"].as_str().unwrap_or_default().to_string();
            match kind.as_str() {
                "play" if !self.app_is_here => {
                    let over = self.friends.over(&self.data, &mut self.shelf, &run_key, true);
                    self.carry(over, out);
                    continue;
                }
                "play" => {
                    let run = Running { row: check::check(&self.data, &one["row"]).row, event: one["event"].clone(), blanks: Map::new(), kept: Value::Null, most_ms: one["most_ms"].clone(), stays: false, line: false, test: false };
                    self.running.insert(run_key, run);
                    self.stale = true;
                }
                "game" if !self.app_is_here => {
                    let over = self.friends.over(&self.data, &mut self.shelf, one["id"].as_str().unwrap_or_default(), true);
                    self.carry(over, out);
                    continue;
                }
                "back" => one["rows"] = self.to_send_back(),
                "stop" => {
                    self.running.remove(&run_key);
                    self.stale = true;
                }
                _ => {}
            }
            if let Some(fields) = one.as_object_mut() {
                fields.remove("c");
                fields.insert("type".into(), json!(format!("moment:{kind}")));
            }
            out.push(one);
        }
        let kept = self.friends.keep();
        if kept != self.friends_kept {
            let written = self.store.keep(KEPT, &kept);
            self.said(written, out);
            self.friends_kept = kept;
        }
    }

    /// Up to eight of theirs that can really go: those with a heart, then the ones that ship for this.
    pub(super) fn to_send_back(&self) -> Value {
        let mut ids: Vec<&String> = self.ready_made.keys().chain(self.mine.keys().filter(|id| !self.ready_made.contains_key(*id))).filter(|id| self.loved(id).is_some()).collect();
        ids.sort_by_key(|id| self.loved(id));
        let mut rows: Vec<Value> = Vec::new();
        let first = self.data.row("sending", "back").and_then(|back| back["first"].as_array()).into_iter().flatten().filter_map(Value::as_str);
        for id in ids.into_iter().map(String::as_str).chain(first) {
            let Some(row) = self.as_theirs(id).filter(|_| rows.len() < 8 && rows.iter().all(|row| row["id"] != id)) else { continue };
            if self.inside(&row, &Map::new()).is_empty() && Friends::may_go(&self.data, &self.shelf, &row) {
                rows.push(row);
            }
        }
        Value::Array(rows)
    }

    /// A friend's moment is over. Whoever sent it hears that only when the person stopped it.
    pub(super) fn friend_is_over(&mut self, run_key: &str, stopped: bool, out: &mut Out) {
        let todo = self.friends.over(&self.data, &mut self.shelf, run_key, stopped);
        self.carry(todo, out);
    }

    /// Does this run, or this game with friends, still play?
    pub fn plays(&self, run_key: &str) -> bool {
        self.running.contains_key(run_key) || self.friends.playing_together() == Some(run_key)
    }
}
