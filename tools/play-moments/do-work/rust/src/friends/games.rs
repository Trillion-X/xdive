//! A game with friends: who is asked, who is in, and when it begins. Only the asking lives here. The game itself goes from
//! stage to stage (show/far.mjs), and the room learns what is in neither.
//!
//! On the way: `{"say":"ask","game":1,"id":…,"row":…,"people":[…],"you":…,"pieces":…}`, then `{"say":"answer","game":1,
//! "answer":"yes"}`, then `{"say":"go","id":…,"people":[…]}` from the starter, or `late`, or `stop`. A game always asks,
//! whatever a person said yes to before, because it takes the pointer. What the starter filled in stays with them.
//!
//! What is to be done comes back as for moments, with three of its own: `game` (begin it), `game-left` and `game-stop`.

use std::collections::{BTreeMap, BTreeSet};

use serde_json::{json, Value};

use super::{number, sentence, words_of, with_pieces, without_nulls, Friends, Got, Out, Person, Sent};
use crate::check;
use crate::data::Data;
use crate::fill;
use crate::shelf::{Asks, Shelf};

/// No row asks for more people than this, and nothing longer is read.
const MOST_PEOPLE: usize = 16;

/// Somebody else's invitation that this person hasn't said yes or no to.
pub(super) struct Invite {
    id: String,
    got: Got,
    /// Everybody asked, the starter first. The same list on every computer.
    people: Vec<String>,
    me: String,
    shown: u64,
    /// Since when it is seen. None: it waits until the person has time for a question.
    at: Option<i64>,
    since: i64,
}

/// The one game this person is in, from the asking to its end.
pub(super) struct Game {
    id: String,
    /// The connection of whoever started it. None: this person.
    host: Option<String>,
    row: Value,
    /// What the starter filled in. It never leaves their computer.
    blanks: Value,
    pieces: Value,
    people: Vec<String>,
    me: String,
    /// Connection → the name in `people`. Somebody who joined knows only the starter's.
    names: BTreeMap<String, String>,
    /// The starter's: asked and not answered.
    asked: BTreeSet<String>,
    /// The starter's: said yes, in that order. Once it has begun: who plays.
    yes: Vec<String>,
    since: i64,
    /// Since when enough are there.
    enough: Option<i64>,
    begun: bool,
    /// The person themselves pressed for it, and not an AI of theirs.
    pressed: bool,
}

/// How many it needs, and how many it takes. A game with friends is never for one.
fn sizes(row: &Value) -> (usize, usize) {
    let of = |at: usize| row["people"][at].as_u64().map_or(2, |many| (many as usize).min(MOST_PEOPLE));
    let fewest = of(0).max(2);
    (fewest, of(1).max(fewest))
}

/// The row as everybody gets it: a blank starts with what the row shipped with, or with nothing. Whoever filled it in, the
/// word to guess among them, keeps that.
fn without_what_was_filled_in(data: &Data, row: &mut Value) {
    let shipped = row["id"].as_str().and_then(|id| data.row("moments", id)).map(|row| row["blanks"].clone()).unwrap_or_default();
    let Some(blanks) = row.get_mut("blanks").and_then(Value::as_object_mut) else { return };
    for (name, blank) in blanks {
        let Some(blank) = blank.as_object_mut() else { continue };
        match shipped[name.as_str()].get("start") {
            Some(start) => blank.insert("start".into(), start.clone()),
            None => blank.remove("start"),
        };
    }
}

/// Who the person plays with, for the line that says so and stops it: the connection of one of them, and their names.
fn with(data: &Data, id: &str, names: &str) -> Value {
    json!({ "id": id, "by": names, "stop": sentence(data, "stop", ""), "stop_all": sentence(data, "stop-all", names) })
}

fn message(to: &str, message: Value) -> Value {
    json!({ "c": "tell", "to": to, "message": message })
}

fn reply(to: &str, id: &str, answer: &str) -> Value {
    message(to, json!({ "type": "moment", "say": "answer", "game": 1, "id": id, "answer": answer }))
}

fn stop(to: &str, id: &str) -> Value {
    message(to, json!({ "type": "moment", "say": "stop", "id": id }))
}

fn bye(to: &str, id: &str) -> Value {
    message(to, json!({ "type": "moment", "say": "game", "id": id, "k": "bye" }))
}

fn card_gone(invite: &Invite) -> Value {
    json!({ "c": "card-gone", "from": invite.got.from, "game": invite.id })
}

impl Friends {
    /// May it start now? A share of this person's own room holds nothing back while everybody who watches it `plays` along.
    fn may_play(&self, data: &Data, shelf: &Shelf, state: &Value, pressed: bool, plays: impl Fn(&str) -> bool) -> Asks {
        let mut state = state.clone();
        if self.here.iter().filter(|(_, person)| person.watches).all(|(id, _)| plays(id)) {
            let own = data.limit("busy-own-room")["value"].as_array();
            if let Some(busy) = state.get_mut("busy").and_then(Value::as_array_mut) {
                busy.retain(|word| own.is_none_or(|own| !own.contains(word)));
            }
        }
        shelf.may_play(&state, pressed)
    }

    /// The same for whoever is asked. They know the starter's connection, and the others only by name: one that two people
    /// here have, or this person, says nothing.
    fn may_join(&self, data: &Data, shelf: &Shelf, state: &Value, from: &str, people: &[String], me: &str) -> Asks {
        let named = |name: &str| self.here.values().filter(|person| person.watches && person.name == name).count();
        self.may_play(data, shelf, state, false, |id| id == from || self.here.get(id).is_some_and(|person| person.name != me && people.contains(&person.name) && named(&person.name) == 1))
    }

    /// The person starts a game with these, or with everybody who may play. `me` is their own name.
    pub(super) fn invite(&mut self, data: &Data, shelf: &mut Shelf, ask: &Value, to: Vec<String>, now: i64, state: &Value) -> Result<Out, String> {
        if self.game.is_some() {
            return Err(sentence(data, "finish-first", ""));
        }
        let pressed = ask["by"].is_null();
        if self.may_play(data, shelf, state, pressed, |id| to.iter().any(|to| to == id)) != Asks::Now {
            return Err(sentence(data, if pressed { "not-over-a-password" } else { "not-while-busy" }, ""));
        }
        let name = |id: &String| self.name_of(id);
        if let Some(invite) = self.invites.iter().find(|invite| to.contains(&invite.got.from)) {
            return Err(sentence(data, "already-asked", &name(&invite.got.from)));
        }
        let may_play = |id: &&String| self.here.get(*id).is_some_and(|person| person.may_send);
        let players: Vec<String> = to.iter().filter(may_play).cloned().collect();
        if players.is_empty() {
            return Err(sentence(data, "only-watches", &to.first().map(name).unwrap_or_default()));
        }
        let mut row = ask["row"].clone();
        let too_much = words_of(data, "answers", "too-much", &[]);
        without_what_was_filled_in(data, &mut row);
        Shelf::without_reach(data, &mut row);
        let known = with_pieces(data, &ask["pieces"]);
        let known = known.as_ref().unwrap_or(data);
        let checked = check::check(known, &row);
        if let Some(problem) = checked.problems.iter().find(|problem| problem.weight == check::Weight::Stops) {
            return Err(problem.words.clone());
        }
        if !checked.is_whole() || Shelf::uses_this_computer(data, &checked.row) || !shelf.can_fit(known, &checked.row, &checked.needs) {
            return Err(too_much);
        }
        let (fewest, _) = sizes(&checked.row);
        if players.len() + 1 < fewest {
            return Err(words_of(data, "sending", "needs-more", &[("many", json!(fewest))]));
        }

        // The same names in the same order everywhere, each only once.
        let me = Some(fill::clean(ask["me"].as_str().unwrap_or_default(), data.most("name") as usize, &[])).filter(|me| !me.is_empty()).unwrap_or_else(|| sentence(data, "guest", ""));
        let mut people = vec![me.clone()];
        let mut names = BTreeMap::new();
        for id in players.iter().take(MOST_PEOPLE - 1) {
            let first = name(id);
            let free = (1..).map(|nth| if nth == 1 { first.clone() } else { format!("{first} {nth}") }).find(|free| !people.contains(free)).unwrap_or_default();
            people.push(free.clone());
            names.insert(id.clone(), free);
        }

        let id = ask["id"].as_str().unwrap_or_default().to_string();
        let row = without_nulls(checked.row);
        let mut out = Out::new();
        for (to, you) in &names {
            let mut letter = json!({ "type": "moment", "say": "ask", "game": 1, "id": id, "row": row, "people": people, "you": you });
            for name in ["by", "pieces"] {
                if !ask[name].is_null() {
                    letter[name] = ask[name].clone();
                }
            }
            if letter.to_string().len() as i64 > number(data, "friend-files-bytes") {
                return Err(sentence(data, "too-big", ""));
            }
            out.push(message(to, letter));
        }
        // Their own screen shows what they filled in.
        self.game = Some(Game { id, host: None, row: ask["row"].clone(), blanks: ask["blanks"].clone(), pieces: ask["pieces"].clone(), people, me, asked: names.keys().cloned().collect(), names, yes: Vec::new(), since: now, enough: None, begun: false, pressed });
        Ok(out)
    }

    /// A friend asks to play.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn invited(&mut self, data: &Data, shelf: &mut Shelf, from: &str, person: &Person, id: &str, letter: &Value, now: i64, state: &Value, out: &mut Out) {
        // Who may only watch can't play. And an id is only ever letters, numbers and dashes: an app may name files after it.
        if !self.may_send || !id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
            return out.push(reply(from, id, "not-now"));
        }
        let got = match self.read(data, shelf, from, person, id, letter, true) {
            Ok(got) => got,
            Err(answer) => return out.push(reply(from, id, answer)),
        };
        let people: Vec<String> = letter["people"].as_array().into_iter().flatten().take(MOST_PEOPLE + 1).filter_map(Value::as_str).map(|name| fill::clean(name, data.most("name") as usize + 3, &[])).collect();
        let me = fill::clean(letter["you"].as_str().unwrap_or_default(), data.most("name") as usize + 3, &[]);
        let are_apart = people.iter().collect::<BTreeSet<_>>().len() == people.len();
        if got.row["who"] != "together" || people.len() < 2 || people.len() > MOST_PEOPLE || !are_apart || people.iter().any(String::is_empty) || !people.iter().skip(1).any(|name| *name == me) {
            return out.push(reply(from, id, "not-now"));
        }
        // Two who ask each other at once: the smaller id is the game, on both computers.
        let crossed = self.game.as_ref().filter(|game| game.host.is_none() && !game.begun && (game.asked.contains(from) || game.yes.iter().any(|yes| yes == from)));
        match crossed {
            Some(mine) if mine.id.as_str() < id => return,
            Some(_) => self.end_game(true, out),
            None if self.game.is_some() => return out.push(reply(from, id, "in-a-game")),
            None => {}
        }
        let may = self.may_join(data, shelf, state, from, &people, &me);
        if may == Asks::Never {
            return out.push(reply(from, id, "not-now"));
        }
        // One invitation of each friend: a new one takes the old one's place.
        self.drop_invites(|invite| invite.got.from == from, None, out);
        if self.invites.len() as i64 >= number(data, "friend-cards") {
            return out.push(reply(from, id, "not-now"));
        }
        self.count += 1;
        let invite = Invite { id: id.into(), got, people, me, shown: self.count, at: (may == Asks::Now).then_some(now), since: now };
        if may == Asks::Now {
            out.push(self.invite_card(data, &invite));
        } else {
            out.push(reply(from, id, "waiting"));
        }
        self.invites.push(invite);
    }

    /// The same card as for a moment, in the row's own words, with Play and Not now.
    fn invite_card(&self, data: &Data, invite: &Invite) -> Value {
        let got = &invite.got;
        let words = words_of(data, "sending", "wants-to-play", &[("name", json!(got.by)), ("game", got.row["name"].clone())]);
        let choice = |id: &str| data.row("yeses", id).map(|yes| json!({ "id": id, "words": words_of(data, "yeses", id, &[]), "main": yes["main"] == true, "no": yes["no"] == true }));
        json!({ "c": "card", "game": invite.id, "from": got.from, "name": self.name_of(&got.from), "by": got.by, "shown": invite.shown, "words": words, "many": 1, "covers": [], "choices": [choice("once"), choice("no")], "moment": got.row["name"], "icon": got.row["icon"] })
    }

    /// Is this about an invitation? Then it is done with.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn answer_invite(&mut self, data: &Data, shelf: &mut Shelf, from: &str, shown: u64, choice: &str, now: i64, state: &Value, out: &mut Out) -> bool {
        let Some(at) = self.invites.iter().position(|invite| invite.got.from == from && invite.shown == shown && invite.at.is_some()) else { return false };
        if !["once", "no"].contains(&choice) {
            return true;
        }
        let invite = &self.invites[at];
        if choice == "once" && self.may_join(data, shelf, state, from, &invite.people, &invite.me) != Asks::Now {
            // A call began while the card was up. It comes back when that is over.
            let invite = &mut self.invites[at];
            invite.at = None;
            out.push(card_gone(invite));
            out.push(reply(from, &invite.id, "waiting"));
            return true;
        }
        let invite = self.invites.remove(at);
        out.push(card_gone(&invite));
        if choice == "no" {
            out.push(reply(from, &invite.id, "not-now"));
        } else if self.game.is_some() {
            out.push(reply(from, &invite.id, "in-a-game"));
        } else {
            out.push(reply(from, &invite.id, "yes"));
            if invite.people.len() > 2 {
                out.push(json!({ "c": "words", "words": sentence(data, "waiting-others", ""), "from": from }));
            }
            let names = BTreeMap::from([(from.to_string(), invite.people[0].clone())]);
            self.game = Some(Game { id: invite.id, host: Some(from.into()), row: invite.got.row, blanks: Value::Null, pieces: invite.got.pieces, people: invite.people, me: invite.me, names, asked: BTreeSet::new(), yes: Vec::new(), since: now, enough: None, begun: false, pressed: true });
            // One game at a time.
            self.drop_invites(|_| true, Some("in-a-game"), out);
        }
        true
    }

    /// What a friend says about the game this person started, or about the one they joined. True when it was about that.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn hear_game(&mut self, data: &Data, shelf: &mut Shelf, from: &str, person: &Person, id: &str, letter: &Value, now: i64, state: &Value, out: &mut Out) -> bool {
        let say = letter["say"].as_str().unwrap_or_default();
        if say == "stop" {
            if self.invites.iter().any(|invite| invite.got.from == from && invite.id == id) {
                self.drop_invites(|invite| invite.got.from == from && invite.id == id, None, out);
                return true;
            }
        }
        let Some(game) = self.game.as_mut().filter(|game| game.id == id) else { return false };
        // Only the starter says when it begins or ends.
        let is_host = game.host.as_deref() == Some(from);
        match say {
            "stop" if is_host => {
                self.game = None;
                out.push(json!({ "c": "game-stop", "id": id }));
            }
            "late" if is_host && !game.begun => {
                let words = sentence(data, "begun", &game.people[0]);
                self.game = None;
                out.push(json!({ "c": "words", "words": words, "from": from }));
            }
            "go" if is_host && !game.begun => {
                let people: Vec<String> = letter["people"].as_array().into_iter().flatten().take(MOST_PEOPLE).filter_map(Value::as_str).map(str::to_string).collect();
                // Only those who were asked, the same starter, and this person among them.
                if people.first() != game.people.first() || !people.contains(&game.me) || people.iter().any(|name| !game.people.contains(name)) {
                    return true;
                }
                let me = game.me.clone();
                if self.may_join(data, shelf, state, from, &people, &me) != Asks::Now {
                    out.push(bye(from, id));
                    self.game = None;
                    return true;
                }
                let Some(game) = self.game.as_mut() else { return true };
                (game.begun, game.people) = (true, people);
                out.push(json!({ "c": "game", "id": id, "row": game.row, "people": game.people, "me": game.me, "from": game.people[0], "pieces": game.pieces, "players": game.names, "with": with(data, from, &game.people[0]) }));
            }
            "answer" if game.host.is_none() => {
                if !game.asked.contains(from) {
                    return true;
                }
                let answer = letter["answer"].as_str().unwrap_or_default();
                let name = self.name_of(from);
                let Some(game) = self.game.as_mut() else { return true };
                let told = |answer: &str| Sent { id: id.into(), to: from.into(), at: now, heard: Vec::new(), lasts: None, until: None }.answer(data, &name, answer);
                match (answer, letter["game"] == 1) {
                    ("yes", true) if person.may_send => {
                        game.asked.remove(from);
                        if game.begun || game.yes.len() + 1 >= sizes(&game.row).1 {
                            out.push(message(from, json!({ "type": "moment", "say": "late", "id": id })));
                        } else {
                            game.yes.push(from.into());
                            out.extend(told("yes"));
                        }
                    }
                    ("waiting", true) => out.extend(told("waiting")),
                    // An app from before games takes the invitation for a moment and plays it.
                    ("playing" | "waiting", false) => {
                        game.asked.remove(from);
                        out.push(stop(from, id));
                        out.push(json!({ "c": "answer", "id": id, "to": from, "name": name, "answer": "not-now", "words": sentence(data, "no-games", &name), "last": true }));
                    }
                    ("not-now" | "in-a-game" | "too-much" | "stopped", _) => {
                        game.asked.remove(from);
                        out.extend(told(answer));
                    }
                    _ => return true,
                }
                self.begin_if_ready(data, shelf, now, state, out);
            }
            _ => return false,
        }
        true
    }

    /// It begins when the fewest have said yes and nobody is still thinking, at the latest a while after the fewest were there.
    pub(super) fn begin_if_ready(&mut self, data: &Data, shelf: &mut Shelf, now: i64, state: &Value, out: &mut Out) {
        let is_free = self.game.as_ref().is_some_and(|game| self.may_play(data, shelf, state, game.pressed, |id| game.names.contains_key(id)) == Asks::Now);
        let Some(game) = self.game.as_mut().filter(|game| game.host.is_none() && !game.begun) else { return };
        let (fewest, most) = sizes(&game.row);
        if game.yes.len() + 1 < fewest {
            game.enough = None;
            if game.yes.len() + game.asked.len() + 1 < fewest {
                if !game.yes.is_empty() {
                    out.push(json!({ "c": "words", "words": sentence(data, "gave-up", "") }));
                }
                self.end_game(true, out);
            }
            return;
        }
        let enough = *game.enough.get_or_insert(now);
        if !game.asked.is_empty() && game.yes.len() + 1 < most && now - enough < number(data, "game-wait-ms") {
            return;
        }
        // Not over a password of the starter's own. It looks again in a while.
        if !is_free {
            game.enough = Some(now);
            return;
        }
        game.begun = true;
        let people: Vec<String> = std::iter::once(game.me.clone()).chain(game.yes.iter().filter_map(|id| game.names.get(id).cloned())).collect();
        for id in &game.yes {
            out.push(message(id, json!({ "type": "moment", "say": "go", "id": game.id, "people": people })));
        }
        let players: BTreeMap<&String, &String> = game.yes.iter().filter_map(|id| game.names.get_key_value(id)).collect();
        let first = game.yes.first().map(String::as_str).unwrap_or_default();
        out.push(json!({ "c": "game", "id": game.id, "row": game.row, "blanks": game.blanks, "people": people, "me": game.me, "from": game.me, "pieces": game.pieces, "players": players, "with": with(data, first, &fill::names_in_words(&people[1..], data.word("and"), data.word("more"))) }));
    }

    /// The game is over here. `stopped`: by the person's own hand, or because it could not go on, and then the others hear it.
    /// One that ran to its end ends by itself on every computer, and is not cut short there.
    pub(super) fn end_game(&mut self, stopped: bool, out: &mut Out) {
        let Some(game) = self.game.take() else { return };
        match &game.host {
            None => {
                let in_it = game.yes.iter().filter(|_| stopped || !game.begun);
                out.extend(game.asked.iter().chain(in_it).map(|to| stop(to, &game.id)));
            }
            Some(host) if !game.begun => out.push(reply(host, &game.id, "not-now")),
            Some(host) if stopped => out.push(bye(host, &game.id)),
            Some(_) => {}
        }
    }

    /// Takes away the invitations that are `which`, and says `answer` to whoever sent each.
    fn drop_invites(&mut self, which: impl Fn(&Invite) -> bool, answer: Option<&str>, out: &mut Out) {
        let (gone, left): (Vec<Invite>, Vec<Invite>) = std::mem::take(&mut self.invites).into_iter().partition(which);
        self.invites = left;
        for invite in gone {
            if invite.at.is_some() {
                out.push(card_gone(&invite));
            }
            out.extend(answer.map(|answer| reply(&invite.got.from, &invite.id, answer)));
        }
    }

    /// Somebody left the room, or may only watch now.
    pub(super) fn left_the_game(&mut self, data: &Data, shelf: &mut Shelf, id: &str, now: i64, state: &Value, out: &mut Out) {
        self.drop_invites(|invite| invite.got.from == id, None, out);
        let Some(game) = self.game.as_mut() else { return };
        match &game.host {
            Some(host) if host == id => {
                if game.begun {
                    out.push(json!({ "c": "game-left", "id": game.id, "name": game.people[0] }));
                } else {
                    self.game = None;
                }
            }
            Some(_) => {}
            None => {
                game.asked.remove(id);
                let was_in = game.yes.iter().any(|one| one == id);
                game.yes.retain(|one| one != id);
                if was_in && game.begun {
                    out.push(json!({ "c": "game-left", "id": game.id, "name": game.names.get(id) }));
                }
                self.begin_if_ready(data, shelf, now, state, out);
            }
        }
    }

    /// Everything about games with this friend, or with anybody. The person said stop.
    pub(super) fn stop_games(&mut self, from: Option<&str>, out: &mut Out) {
        self.drop_invites(|invite| from.is_none_or(|from| invite.got.from == from), Some("not-now"), out);
        let is_theirs = |game: &Game| from.is_none_or(|from| game.host.as_deref() == Some(from) || game.asked.contains(from) || game.yes.iter().any(|one| one == from));
        if let Some(id) = self.game.as_ref().filter(|game| is_theirs(game)).map(|game| game.id.clone()) {
            self.end_game(true, out);
            out.push(json!({ "c": "game-stop", "id": id }));
        }
    }

    /// An invitation that waited is seen when there is time for it, and nobody is waited for without end.
    pub(super) fn games_due(&mut self, data: &Data, shelf: &mut Shelf, now: i64, state: &Value, out: &mut Out) {
        let (long, wait) = (number(data, "friend-card-ms"), number(data, "game-wait-ms"));
        let never = shelf.may_play(state, false) == Asks::Never;
        self.drop_invites(|invite| now - invite.at.unwrap_or(invite.since) >= long || never, Some("not-now"), out);
        let mut invites = std::mem::take(&mut self.invites);
        for invite in invites.iter_mut().filter(|invite| invite.at.is_none()) {
            if self.may_join(data, shelf, state, &invite.got.from, &invite.people, &invite.me) == Asks::Now {
                invite.at = Some(now);
                out.push(self.invite_card(data, invite));
            }
        }
        self.invites = invites;
        let Some(game) = self.game.as_mut().filter(|game| !game.begun) else { return };
        if now - game.since >= long + wait {
            let id = game.id.clone();
            self.end_game(true, out);
            out.push(json!({ "c": "game-stop", "id": id }));
        } else if game.host.is_none() {
            if now - game.since >= long {
                out.extend(std::mem::take(&mut game.asked).iter().map(|to| stop(to, &game.id)));
            }
            self.begin_if_ready(data, shelf, now, state, out);
        }
    }

    pub(super) fn games_next(&self, data: &Data) -> Option<i64> {
        let (long, wait) = (number(data, "friend-card-ms"), number(data, "game-wait-ms"));
        let invites = self.invites.iter().map(|invite| invite.at.unwrap_or(invite.since) + long);
        let waiting = self.game.as_ref().filter(|game| !game.begun);
        let ends = waiting.map(|game| game.since + long + wait);
        let asked = waiting.filter(|game| game.host.is_none() && !game.asked.is_empty()).map(|game| game.since + long);
        let begins = waiting.and_then(|game| Some(game.enough? + wait));
        invites.chain(ends).chain(asked).chain(begins).min()
    }

    /// The id of the game this person is in, or has asked for. An app says so to whoever would interrupt it.
    pub fn playing_together(&self) -> Option<&str> {
        self.game.as_ref().map(|game| game.id.as_str())
    }
}
