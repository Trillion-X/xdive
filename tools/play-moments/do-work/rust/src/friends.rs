//! Moments that go to a friend and come from one: who is asked, what a yes covers and for how long, what waits, what plays,
//! and what the one who sent it hears. The same rules for xDive's service and for a page in a browser.
//!
//! A host tells who is in the room (`people`), from the connections it has checked, and hands over what arrives with the
//! person it came from. A name or a sender inside a message changes nothing. What is to be done comes back as a list, `c`
//! says what: `tell` (send `message` to `to`), `card` and `card-gone`, `play`, `stop`, `words`, `answer`, `back`.
//!
//! A game with friends is asked for here too, in `friends/games.rs`.
//!
//! On the way a moment is one small message: `{"type":"moment","say":"ask","id":…,"row":…,"by":…,"pieces":…}`, then
//! `{"say":"answer","id":…,"answer":…}`, and `{"say":"stop","id":…}` when the sender takes it back.

use std::collections::{BTreeMap, HashSet, VecDeque};

use serde_json::{json, Map, Value};

use crate::check::{self, Checked, Weight};
use crate::data::{Data, ME};
use crate::fill;
use crate::fit;
use crate::needs;
use crate::people::Reader;
use crate::shelf::{Asks, Press, Shelf};

mod games;
use games::{Game, Invite};

/// Somebody in the room, as the host's own list has them.
#[derive(Clone, Debug)]
struct Person {
    name: String,
    /// What their yeses are kept under: the lasting key they proved, or this one visit.
    whose: String,
    lasting: bool,
    may_send: bool,
    /// They are in this person's own room, and see what is shared there.
    watches: bool,
}

/// One moment that came, however often it was sent.
#[derive(Clone, Debug)]
struct Got {
    from: String,
    whose: String,
    /// The name it carries: "Juno", or "Juno’s Nova".
    by: String,
    ids: Vec<String>,
    row: Value,
    /// What the first thing it waits for would have brought.
    event: Value,
    pieces: Value,
    needs: Vec<String>,
    /// A yes from before let it in, so that yes has to hold when it plays.
    standing: bool,
}

/// What is asked about one friend. More of theirs joins it.
struct Card {
    from: String,
    /// Changes with everything new on it. A yes is for what was shown.
    shown: u64,
    many: usize,
    /// Since when it is seen. None: it waits until the person has time for a question.
    at: Option<i64>,
    /// With the number the card had when it came.
    got: Vec<(u64, Got)>,
}

struct Sent {
    id: String,
    to: String,
    at: i64,
    heard: Vec<String>,
    /// How long it plays at most. Whoever gets it never says that it ended: a moment can end because of something that
    /// happened there.
    lasts: Option<i64>,
    until: Option<i64>,
}

type Out = Vec<Value>;

impl Sent {
    /// The line its sender reads about this answer of `name`.
    fn answer(&self, data: &Data, name: &str, answer: &str) -> Option<Value> {
        let words = words_of(data, "answers", answer, &[("name", json!(name))]);
        Some(json!({ "c": "answer", "id": self.id, "to": self.to, "name": name, "answer": answer, "words": words, "last": data.row("answers", answer).is_some_and(|row| row["last"] == true) }))
    }
}

#[derive(Default)]
pub struct Friends {
    here: BTreeMap<String, Person>,
    may_send: bool,
    /// Whose, which action, until when. None: until it is taken back.
    yeses: BTreeMap<String, BTreeMap<String, Option<i64>>>,
    cards: Vec<Card>,
    waiting: Vec<Got>,
    playing: BTreeMap<String, Got>,
    sent: Vec<Sent>,
    seen: VecDeque<(String, String)>,
    presses: BTreeMap<String, VecDeque<i64>>,
    count: u64,
    /// Invitations to a game that aren't answered, and the one game this person is in.
    invites: Vec<Invite>,
    game: Option<Game>,
}

fn words_of(data: &Data, table: &str, id: &str, known: &[(&str, Value)]) -> String {
    let look = |name: &str, _| known.iter().find(|(known, _)| *known == name).map(|(_, value)| fill::in_words(value));
    fill::fill_text(data.row(table, id).and_then(|row| row["words"].as_str()).unwrap_or_default(), &look)
}

/// One sentence about sending, from `sending.json`.
pub fn sentence(data: &Data, id: &str, name: &str) -> String {
    words_of(data, "sending", id, &[("name", json!(name))])
}

/// A limit. One that is missing is no limit, but still a number that something can be added to: a page may hold an older
/// table than its core.
fn number(data: &Data, limit: &str) -> i64 {
    data.most(limit).clamp(0.0, 1e15) as i64
}

/// What the first thing a row waits for would bring. A friend's moment always plays with this.
fn usual_event(data: &Data, row: &Value) -> Value {
    row["when"][0]["on"].as_str().and_then(|on| data.row("events", on)).map(|event| event["try"].clone()).unwrap_or_default()
}

/// Takes out choices for a number that never comes: "from 100 dollars", when it is always 25. A yes needn't cover them.
fn without_what_never_comes(within: &mut Value, usual: &Value) {
    let Some(steps) = within.get_mut("do").and_then(Value::as_array_mut) else { return };
    let never = |one: &Value| {
        let wanted = one["if"].as_object();
        wanted.into_iter().flatten().any(|(fact, wanted)| usual[fact].is_number() && !fit::fits(Some(&json!({ fact.as_str(): wanted })), &Map::from_iter([(fact.clone(), usual[fact].clone())])))
    };
    steps.retain_mut(|step| {
        without_what_never_comes(step, usual);
        let Some(pick) = step.get_mut("pick").and_then(Value::as_array_mut) else { return true };
        pick.retain(|one| !never(one));
        pick.iter_mut().for_each(|one| without_what_never_comes(one, usual));
        !pick.is_empty()
    });
}

/// The row as it goes to a friend: without what would be taken out of it there. None: no yes covers what is left, there is
/// nothing left to see because all it did was change this computer, or it plays something that is on the friend's own.
fn as_it_goes(data: &Data, shelf: &Shelf, row: &Value) -> Option<Checked> {
    if data.row("sending", "stays").and_then(|stays| stays["ids"].as_array()).is_some_and(|ids| ids.contains(&row["id"])) {
        return None;
    }
    let mut row = row.clone();
    let mut changes = false;
    check::every_step(row.as_object()?, &mut |step| changes |= step.contains_key("set"));
    let usual = usual_event(data, &row);
    without_what_never_comes(&mut row, &usual);
    Shelf::without_reach(data, &mut row);
    if Shelf::uses_this_computer(data, &row) || (changes && !needs::does(data, &row).draws) {
        return None;
    }
    Some(check::check(data, &row)).filter(|checked| checked.is_whole() && shelf.can_fit(data, &checked.row, &checked.needs))
}

/// The fields that are sentences. They were cleaned of links already.
const SENTENCES: [&str; 6] = ["words", "name", "label", "text", "choices", "by"];

/// Something a page or a program could take for an address or a file. No name of a picture, a sound or an event looks like that.
fn has_an_address(field: &str, value: &Value) -> bool {
    match value {
        Value::String(text) => !SENTENCES.contains(&field) && (text.contains(['/', '\\']) || text.contains("data:")),
        Value::Array(list) => list.iter().any(|one| has_an_address(field, one)),
        Value::Object(fields) => fields.iter().any(|(name, value)| has_an_address(name, value)),
        _ => false,
    }
}

/// A short, always-the-same mark (FNV-1a).
fn mark(text: &str) -> u32 {
    text.bytes().fold(0x811c_9dc5, |mark, byte| (mark ^ u32::from(byte)).wrapping_mul(0x0100_0193))
}

/// Pictures travel as bytes, and only the kinds that hold nothing but a picture. An SVG can hold a link.
fn picture_kind(bytes: &str) -> Option<&'static str> {
    [("iVBORw0KGgo", "png"), ("/9j/", "jpeg"), ("R0lGOD", "gif"), ("UklGR", "webp")].into_iter().find(|(start, _)| bytes.starts_with(start)).map(|(_, kind)| kind)
}

impl Friends {
    /// `kept` is what `keep` gave last time.
    pub fn open(kept: &Value) -> Friends {
        let read = |yeses: &Value| yeses.as_object().into_iter().flatten().map(|(action, until)| (action.clone(), until.as_i64())).collect();
        let yeses = kept["yeses"].as_object().into_iter().flatten().map(|(whose, yeses)| (whose.clone(), read(yeses))).collect();
        Friends { yeses, ..Friends::default() }
    }

    /// The yeses that go on. Those of somebody without a lasting key end with the visit.
    pub fn keep(&self) -> Value {
        let lasting = self.yeses.iter().filter(|(whose, _)| whose.starts_with("friend:key:"));
        json!({ "yeses": lasting.collect::<BTreeMap<_, _>>() })
    }

    /// Who is in the room now, without the person themselves: `[{id, name, key, may, watches}]`. `may_send`: the person may do more
    /// than watch there.
    pub fn people(&mut self, data: &Data, shelf: &mut Shelf, people: &Value, may_send: bool, now: i64, state: &Value) -> Out {
        let read = |one: &Value| {
            let id = one["id"].as_str().filter(|id| !id.is_empty())?;
            let name = fill::clean(one["name"].as_str().unwrap_or_default(), data.most("name") as usize, &[]);
            let key = one["key"].as_str().filter(|key| !key.is_empty());
            let whose = key.map_or_else(|| format!("friend:here:{id}"), |key| format!("friend:key:{key}"));
            // Only the person at this computer is `me`.
            let name = if name.is_empty() { sentence(data, "guest", "") } else if name == ME { fill::capital(ME) } else { name };
            Some((id.to_string(), Person { name, whose, lasting: key.is_some(), may_send: one["may"] == true, watches: one["watches"] != false }))
        };
        let before = std::mem::replace(&mut self.here, people.as_array().into_iter().flatten().filter_map(read).collect());
        self.may_send = may_send;
        let here: HashSet<String> = self.here.values().map(|person| person.whose.clone()).collect();
        self.presses.retain(|whose, _| here.contains(whose));
        let mut out = Out::new();
        for (id, person) in before {
            // Somebody else under the same id is somebody else.
            if self.here.get(&id).is_some_and(|now| now.whose == person.whose) {
                continue;
            }
            self.forget_what_waits(shelf, &id, &person.whose, &mut out);
            if !person.lasting {
                self.yeses.remove(&person.whose);
            }
            for sent in self.take_sent(|sent| sent.to == id) {
                out.extend(sent.answer(data, &person.name, "not-now"));
            }
            self.left_the_game(data, shelf, &id, now, state, &mut out);
        }
        let watching: Vec<String> = self.here.iter().filter(|(_, person)| !person.may_send).map(|(id, _)| id.clone()).collect();
        for id in watching {
            self.left_the_game(data, shelf, &id, now, state, &mut out);
        }
        if !may_send {
            self.stop_games(None, &mut out);
        }
        out
    }

    /// Everybody in the room: whose connection it is, and their name.
    pub fn faces(&self) -> BTreeMap<String, String> {
        self.here.values().map(|person| (person.whose.clone(), person.name.clone())).collect()
    }

    pub fn list(&self, data: &Data) -> Value {
        let person = |(id, person): (&String, &Person)| json!({ "id": id, "name": person.name, "says": sentence(data, "asks", &person.name) });
        json!({ "people": self.here.iter().map(person).collect::<Vec<_>>(), "may_send": self.may_send })
    }

    // ---- sending

    /// Sends a row to these, or to everybody. `id` is new and random, the host makes it. `by`: the person's AI that does it.
    /// `pieces` are pictures of their own in it: `{"picture:my-dog": bytes in base64}`.
    pub fn send(&mut self, data: &Data, shelf: &mut Shelf, ask: &Value, now: i64, state: &Value) -> Result<Out, String> {
        if !self.may_send && !self.here.is_empty() {
            return Err(sentence(data, "only-watching", ""));
        }
        let to: Vec<String> = match ask["to"].as_array() {
            Some(to) => to.iter().filter_map(Value::as_str).filter(|id| self.here.contains_key(*id)).map(str::to_string).collect(),
            None => self.here.keys().cloned().collect(),
        };
        if to.is_empty() {
            return Err(sentence(data, if self.here.is_empty() { "nobody" } else { "gone" }, ""));
        }
        if ask["row"]["who"] == "together" {
            return self.invite(data, shelf, ask, to, now, state);
        }
        let mut row = ask["row"].clone();
        let mut refused = words_of(data, "answers", "too-much", &[]);
        // What they filled in goes along as what is there from the start, so whoever gets it sees everything it does.
        for (name, value) in ask["blanks"].as_object().into_iter().flatten().filter(|(_, value)| !value.is_null()) {
            if let Some(blank) = row["blanks"].get_mut(name).and_then(Value::as_object_mut) {
                blank.insert("start".into(), value.clone());
            }
        }
        let known = with_pieces(data, &ask["pieces"]);
        let known = known.as_ref().unwrap_or(data);
        if let Some(problem) = check::check(known, &row).problems.into_iter().find(|problem| problem.weight == Weight::Stops) {
            refused = problem.words;
        }
        let Some(checked) = as_it_goes(known, shelf, &row) else { return Err(refused) };
        let mut message = json!({ "type": "moment", "say": "ask", "id": ask["id"], "row": without_nulls(checked.row) });
        for name in ["by", "pieces"] {
            if !ask[name].is_null() {
                message[name] = ask[name].clone();
            }
        }
        if message.to_string().len() as i64 > number(data, "friend-files-bytes") {
            return Err(sentence(data, "too-big", ""));
        }
        let id = ask["id"].as_str().unwrap_or_default().to_string();
        // As long as the row says, and never longer than what a yes to it covers. None: until they close it.
        let covers = |need: &String| data.row("actions", need).and_then(|action| [&action["ms"], &action["sound_ms"]].into_iter().filter_map(Value::as_f64).reduce(f64::max));
        let covered = checked.needs.iter().map(covers).reduce(|one, other| Some(one?.max(other?))).flatten();
        let lasts = checked.lasts.into_iter().chain(covered).reduce(f64::min).map(|ms| ms as i64);
        self.sent.extend(to.iter().map(|to| Sent { id: id.clone(), to: to.clone(), at: now, heard: Vec::new(), lasts, until: None }));
        Ok(to.iter().map(|to| json!({ "c": "tell", "to": to, "message": message })).collect())
    }

    /// Could this go to a friend?
    pub fn may_go(data: &Data, shelf: &Shelf, row: &Value) -> bool {
        as_it_goes(data, shelf, row).is_some()
    }

    /// The person takes back what they sent.
    pub fn unsend(&mut self, id: &str) -> Out {
        if self.playing_together() == Some(id) {
            let mut out = Out::new();
            self.end_game(true, &mut out);
            out.push(json!({ "c": "game-stop", "id": id }));
            return out;
        }
        let taken = self.take_sent(|sent| sent.id == id);
        taken.iter().map(|sent| json!({ "c": "tell", "to": sent.to, "message": { "type": "moment", "say": "stop", "id": id } })).collect()
    }

    fn take_sent(&mut self, which: impl Fn(&Sent) -> bool) -> Vec<Sent> {
        let (taken, left) = std::mem::take(&mut self.sent).into_iter().partition(which);
        self.sent = left;
        taken
    }

    // ---- what arrives

    /// A message from the person `from`, whose connection the host has checked.
    pub fn hear(&mut self, data: &Data, shelf: &mut Shelf, from: &str, message: &Value, now: i64, state: &Value) -> Out {
        let mut out = Out::new();
        let Some(person) = self.here.get(from).cloned() else { return out };
        let Some(id) = message["id"].as_str().filter(|id| (1..=64).contains(&id.len())) else { return out };
        if self.hear_game(data, shelf, from, &person, id, message, now, state, &mut out) {
            return out;
        }
        match message["say"].as_str() {
            Some("answer") => {
                let answer = message["answer"].as_str().unwrap_or_default();
                let Some(row) = data.row("answers", answer).filter(|row| row["by_clock"] != true) else { return out };
                let Some(at) = self.sent.iter().position(|sent| sent.id == id && sent.to == from) else { return out };
                if self.sent[at].heard.iter().any(|heard| heard == answer) {
                    return out;
                }
                self.sent[at].heard.push(answer.to_string());
                if answer == "playing" {
                    self.sent[at].until = self.sent[at].lasts.map(|lasts| now + lasts);
                }
                out.extend(self.sent[at].answer(data, &person.name, answer));
                if row["last"] == true {
                    self.sent.remove(at);
                }
            }
            Some("stop") => self.taken_back(data, shelf, from, id, &mut out),
            Some("ask") if person.may_send => self.asked(data, shelf, from, &person, id, message, now, state, &mut out),
            _ => {}
        }
        out
    }

    #[allow(clippy::too_many_arguments)]
    fn asked(&mut self, data: &Data, shelf: &mut Shelf, from: &str, person: &Person, id: &str, message: &Value, now: i64, state: &Value, out: &mut Out) {
        let this = (from.to_string(), id.to_string());
        if self.seen.contains(&this) {
            return;
        }
        self.seen.push_back(this);
        if self.seen.len() as i64 > number(data, "friend-ids") {
            self.seen.pop_front();
        }
        let presses = self.presses.entry(person.whose.clone()).or_default();
        presses.push_back(now);
        let storm = number(data, "friend-storm");
        // Each round takes one away, so it ends whatever the table says.
        while let Some(&then) = presses.front() {
            if now - then < 60_000 && presses.len() as i64 <= storm + 1 {
                break;
            }
            presses.pop_front();
        }
        // A storm, or a card that is full already: only counted, so it costs nothing.
        let is_storm = presses.len() as i64 > storm;
        let full = |card: &Card| card.from == from && card.got.len() as i64 >= number(data, "friend-rows");
        if is_storm || self.cards.iter().any(full) {
            if let Some(card) = self.cards.iter_mut().find(|card| card.from == from) {
                card.many += 1;
                self.show(data, from, out);
            }
            return tell(out, from, &[id.to_string()], "not-now");
        }
        if message["game"] == 1 {
            return self.invited(data, shelf, from, person, id, message, now, state, out);
        }
        let got = match self.read(data, shelf, from, person, id, message, false) {
            Ok(got) => got,
            Err(answer) => return tell(out, from, &[id.to_string()], answer),
        };
        if self.stands(&got, now) {
            return self.go(data, shelf, Got { standing: true, ..got }, Press::No, now, state, out);
        }
        self.ask(data, shelf, got, now, state, out);
    }

    /// What a friend sent, made safe: cleaned, with nothing that reaches into this computer, and a name of its own. Or the
    /// word they hear.
    #[allow(clippy::too_many_arguments)]
    fn read(&self, data: &Data, shelf: &Shelf, from: &str, person: &Person, id: &str, message: &Value, game: bool) -> Result<Got, &'static str> {
        const BROKEN: &str = "not-now";
        let size = message.to_string().len() as i64;
        let pieces = &message["pieces"];
        let bytes = |piece: &Value| piece.as_str().is_some_and(|bytes| picture_kind(bytes).is_some());
        let is_picture = |(name, piece): (&String, &Value)| name.starts_with("picture:") && bytes(piece);
        if size > number(data, "friend-files-bytes") || !message["row"].is_object() || !(pieces.is_null() || pieces.as_object().is_some_and(|all| all.iter().all(is_picture))) {
            return Err(BROKEN);
        }
        // Their dog and the person's own dog may have the same name. In a game the starter's computer names what is shown,
        // so there the names stay, and the pictures are that game's alone.
        let theirs = |name: &str| if game { name.to_string() } else { name.replacen("picture:", &format!("picture:from-{:x}-", mark(&person.whose)), 1) };
        let row = renamed(&message["row"], &|text| pieces.get(text).map(|_| theirs(text)));
        let pieces: Value = pieces.as_object().map_or(Value::Null, |all| all.iter().map(|(name, piece)| (theirs(name), piece.clone())).collect::<Map<_, _>>().into());
        let known = with_pieces(data, &pieces);
        let known = known.as_ref().unwrap_or(data);
        let first = check::check(known, &row);
        if !first.is_whole() {
            return Err(BROKEN);
        }
        if has_an_address("", &first.row) {
            return Err(BROKEN);
        }
        let mut row = without_nulls(shelf.clean_row(&first.row).0);
        Shelf::without_reach(known, &mut row);
        if let Some(fields) = row.as_object_mut() {
            // It starts now and only now, and nothing of it stays behind.
            fields.remove("when");
            fields.remove("from");
            if let Some(how) = fields.get_mut("how").and_then(Value::as_object_mut) {
                how.remove("keep");
            }
            for spec in fields.get_mut("count").and_then(Value::as_object_mut).into_iter().flat_map(Map::values_mut).filter_map(Value::as_object_mut) {
                spec.remove("keep");
            }
            // Its numbers and blanks are never mixed up with those of a row of the person's own.
            let own = format!("from-{:x}-{}", mark(&person.whose), first.row["id"].as_str().unwrap_or("moment"));
            fields.insert("id".into(), json!(own.chars().take(64).collect::<String>()));
        }
        let checked = check::check(known, &row);
        if !checked.is_whole() || checked.needs.is_empty() {
            return Err(BROKEN);
        }
        if Shelf::uses_this_computer(known, &checked.row) || !shelf.can_fit(known, &checked.row, &checked.needs) {
            return Err("too-much");
        }
        let by = match message["by"].as_str().map(|ai| fill::clean(ai, 24, &[])).filter(|ai| !ai.is_empty()) {
            Some(ai) => words_of(data, "sending", "with-an-ai", &[("name", json!(person.name)), ("ai", json!(ai))]),
            None => person.name.clone(),
        };
        // A sale without an amount says nothing, so it gets what such a thing usually brings, and is about whoever sent it.
        let mut event = Some(usual_event(data, &first.row)).filter(Value::is_object).unwrap_or_else(|| json!({}));
        (event["on"], event["name"], event["from"]) = (json!("sent"), json!(by), json!(by));
        Ok(Got { from: from.into(), whose: person.whose.clone(), by, ids: vec![id.into()], row: without_nulls(checked.row), event, pieces, needs: checked.needs, standing: false })
    }

    /// How the strictest thing it does is asked, in the words of `actions.json`.
    fn may_choose<'a>(data: &'a Data, needs: &[String], lasting: bool) -> Vec<(&'a String, &'a Value)> {
        let asked: Vec<&Value> = needs.iter().map(|need| data.row("actions", need).map_or(&Value::Null, |action| &action["yes"])).collect();
        let all = || data.table("yeses").into_iter().flatten();
        let fits = |yes: &Value, how: &Value| yes["fits"].as_array().is_some_and(|fits| fits.contains(how));
        // What no lasting yes fits is asked every time, and one that holds for a while is never stretched to always.
        let every_time = asked.iter().any(|how| !all().any(|(_, yes)| fits(yes, how)));
        let for_a_while = asked.iter().any(|how| all().any(|(_, yes)| yes["kept"] != true && fits(yes, how)));
        all().filter(|(_, yes)| yes["fits"].is_null() || (!every_time && for_a_while == (yes["kept"] != true) && (lasting || for_a_while))).collect()
    }

    /// Is there a yes for everything it does, now?
    fn stands(&self, got: &Got, now: i64) -> bool {
        let yeses = self.yeses.get(&got.whose);
        let holds = |need: &String| yeses.and_then(|yeses| yeses.get(need)).is_some_and(|until| until.is_none_or(|until| now < until));
        !got.needs.is_empty() && got.needs.iter().all(holds)
    }

    // ---- the card

    /// A question is as quiet as a moment: none in a call or a show, and none for somebody who wants no surprises.
    fn ask(&mut self, data: &Data, shelf: &mut Shelf, got: Got, now: i64, state: &Value, out: &mut Out) {
        let may = shelf.may_ask(now as f64, state);
        let is_seen = self.cards.iter().any(|card| card.from == got.from && card.at.is_some());
        if may == Asks::Never {
            return tell(out, &got.from, &got.ids, "not-now");
        }
        self.count += 1;
        let shown = self.count;
        let (from, ids) = (got.from.clone(), got.ids.clone());
        if let Some(card) = self.cards.iter_mut().find(|card| card.from == from) {
            card.many += got.ids.len();
            card.shown = shown;
            if may == Asks::Now {
                card.at.get_or_insert(now);
            }
            match card.got.iter_mut().find(|(_, one)| one.row == got.row && one.by == got.by && one.pieces == got.pieces) {
                Some((_, one)) => one.ids.extend(got.ids),
                None => card.got.push((shown, got)),
            }
        } else if self.cards.len() as i64 >= number(data, "friend-cards") {
            return tell(out, &from, &got.ids, "not-now");
        } else {
            self.cards.push(Card { from: from.clone(), shown, many: got.ids.len(), at: (may == Asks::Now).then_some(now), got: vec![(shown, got)] });
        }
        if may == Asks::Later && !is_seen {
            tell(out, &from, &ids, "waiting");
        }
        self.show(data, &from, out);
    }

    /// The card as it is now, when it may be seen.
    fn show(&self, data: &Data, from: &str, out: &mut Out) {
        if self.cards.iter().all(|card| card.from != from || card.at.is_some()) {
            out.push(self.card(data, from));
        }
    }

    fn card(&self, data: &Data, from: &str) -> Value {
        let Some(card) = self.cards.iter().find(|card| card.from == from) else { return json!({ "c": "card-gone", "from": from }) };
        let person = self.here.get(from);
        let name = person.map(|person| person.name.as_str()).unwrap_or_default();
        let (_, first) = &card.got[0];
        let words = if card.many > 1 {
            words_of(data, "sending", "several", &[("name", json!(first.by)), ("many", json!(card.many))])
        } else {
            let start = |name: &str| first.row["blanks"][name].get("start").cloned();
            let look = |name: &str| first.event.get(name).cloned().or_else(|| start(name));
            Reader { data, row: &first.row, my_name: None, lines: false }.read(first.row["words"].as_str().unwrap_or_default(), &look)
        };
        let needs = union(card.got.iter().map(|(_, got)| got));
        let covers: Vec<Value> = needs.iter().map(|need| json!({ "id": need, "words": data.row("actions", need).map(|action| action["words"].clone()) })).collect();
        let choice = |(id, yes): (&String, &Value)| json!({ "id": id, "words": words_of(data, "yeses", id, &[("name", json!(name))]), "main": yes["main"] == true, "no": yes["no"] == true });
        let choices: Vec<Value> = Self::may_choose(data, &needs, person.is_some_and(|person| person.lasting)).into_iter().map(choice).collect();
        json!({ "c": "card", "from": from, "name": name, "by": first.by, "shown": card.shown, "words": words, "many": card.many, "covers": covers, "choices": choices, "moment": first.row["name"], "icon": first.row["icon"] })
    }

    /// The person answered the card of `from` that had this number. `midnight`: when their day ends. A yes is for what that
    /// card showed. What came after it is asked again.
    #[allow(clippy::too_many_arguments)]
    pub fn answer(&mut self, data: &Data, shelf: &mut Shelf, from: &str, shown: u64, choice: &str, now: i64, midnight: i64, state: &Value) -> Out {
        let mut out = Out::new();
        if self.answer_invite(data, shelf, from, shown, choice, now, state, &mut out) {
            return out;
        }
        let Some(at) = self.cards.iter().position(|card| card.from == from && card.at.is_some()) else { return out };
        let lasting = self.here.get(from).is_some_and(|person| person.lasting);
        let (was_shown, is_new): (Vec<_>, Vec<_>) = std::mem::take(&mut self.cards[at].got).into_iter().partition(|(number, _)| *number <= shown);
        let needs = union(was_shown.iter().map(|(_, got)| got));
        let Some(yes) = Self::may_choose(data, &needs, lasting).into_iter().find(|(id, _)| *id == choice).map(|(_, yes)| yes.clone()).filter(|_| !was_shown.is_empty()) else {
            self.cards[at].got = was_shown.into_iter().chain(is_new).collect();
            return out;
        };
        self.cards.remove(at);
        out.push(json!({ "c": "card-gone", "from": from }));
        if yes["no"] == true {
            was_shown.iter().for_each(|(_, got)| tell(&mut out, from, &got.ids, "not-now"));
        } else {
            let until = if yes["kept"] == true { Some(None) } else if yes["until"] == "midnight" { Some(Some(midnight)) } else { yes["for_ms"].as_i64().filter(|ms| *ms > 0).map(|ms| Some(now + ms)) };
            if let (Some(until), Some((_, got))) = (until, was_shown.first()) {
                let yeses = self.yeses.entry(got.whose.clone()).or_default();
                for need in needs {
                    // A longer yes from before is not cut short by a new one.
                    let longer = yeses.get(&need).copied().map_or(until, |before| before.zip(until).map(|(one, other)| one.max(other)));
                    yeses.insert(need, longer);
                }
            }
            for (nth, (_, got)) in was_shown.into_iter().enumerate() {
                self.go(data, shelf, got, if nth == 0 { Press::Now } else { Press::Next }, now, state, &mut out);
            }
        }
        for (_, got) in is_new {
            self.ask(data, shelf, got, now, state, &mut out);
        }
        out
    }

    // ---- playing

    /// There is a yes. Whether it plays now, waits or not is the shelf's to say, as for everything else.
    #[allow(clippy::too_many_arguments)]
    fn go(&mut self, data: &Data, shelf: &mut Shelf, got: Got, press: Press, now: i64, state: &Value, out: &mut Out) {
        let known = with_pieces(data, &got.pieces);
        let answer = shelf.may(known.as_ref().unwrap_or(data), &got.row, &got.whose, &got.needs, press, now as f64, state);
        self.said(data, answer, got, out);
    }

    fn said(&mut self, data: &Data, answer: Value, mut got: Got, out: &mut Out) {
        match answer["answer"].as_str() {
            Some("play" | "smaller") => {
                if let Some(row) = [&answer["moment"], &answer["row"]].into_iter().find(|row| row.is_object()) {
                    got.row = row.clone();
                }
                self.count += 1;
                let run_key = format!("friend.{:x}.{:x}", mark(&got.ids[0]), self.count);
                out.push(json!({ "c": "play", "run_key": run_key, "row": got.row, "event": got.event, "by": got.by, "pieces": got.pieces, "pressed": !got.standing, "most_ms": answer["most_ms"],
                    "from": { "id": got.from, "name": self.name_of(&got.from), "by": got.by, "stop": sentence(data, "stop", ""), "stop_all": sentence(data, "stop-all", &self.name_of(&got.from)) } }));
                tell(out, &got.from, &got.ids, "playing");
                self.playing.insert(run_key, got);
            }
            Some("words") => {
                out.push(json!({ "c": "words", "words": answer["words"], "from": got.from }));
                tell(out, &got.from, &got.ids, "playing");
            }
            Some("later") => {
                tell(out, &got.from, &got.ids, "waiting");
                // The shelf makes one of several that are the same.
                match self.waiting.iter_mut().find(|one| one.whose == got.whose && one.row["id"] == got.row["id"]) {
                    Some(one) => {
                        got.ids.splice(..0, std::mem::take(&mut one.ids));
                        *one = got;
                    }
                    None => self.waiting.push(got),
                }
            }
            _ => tell(out, &got.from, &got.ids, "not-now"),
        }
    }

    fn name_of(&self, id: &str) -> String {
        self.here.get(id).map(|person| person.name.clone()).unwrap_or_default()
    }

    /// Is this answer of the shelf about a friend's moment that waited?
    pub fn is_about(answer: &Value) -> bool {
        answer["from"].as_str().is_some_and(|from| from.starts_with("friend:"))
    }

    /// What waited comes off the shelf. Whoever left meanwhile, or lost the yes that let it in, doesn't play.
    pub fn released(&mut self, data: &Data, shelf: &mut Shelf, answer: Value, now: i64, state: &Value) -> Out {
        let mut out = Out::new();
        let id = [&answer["moment"]["id"], &answer["row"]["id"], &answer["row"]].into_iter().find_map(Value::as_str).unwrap_or_default();
        let Some(at) = self.waiting.iter().position(|one| Some(one.whose.as_str()) == answer["from"].as_str() && one.row["id"] == id) else { return out };
        let got = self.waiting.remove(at);
        if answer["answer"] == "later" {
            // Still not. Whoever sent it knows that it waits.
            self.waiting.push(got);
        } else if got.standing && !self.stands(&got, now) {
            self.ask(data, shelf, Got { standing: false, ..got }, now, state, &mut out);
        } else {
            self.said(data, answer, got, &mut out);
        }
        out
    }

    /// After a call several that waited are told in one sentence, `waited` of the shelf's answer. Then they wait no more.
    pub fn told_together(&mut self, answer: &Value) -> Out {
        let mut out = Out::new();
        for one in answer["waited"].as_array().into_iter().flatten() {
            if let Some(at) = self.waiting.iter().position(|got| Some(got.whose.as_str()) == one["from"].as_str() && got.row["id"] == one["row"]) {
                let got = self.waiting.remove(at);
                tell(&mut out, &got.from, &got.ids, "playing");
            }
        }
        out
    }

    /// A moment is over: by itself, or because the person stopped it. Only that is told, it is their own hand. Gives nothing
    /// for one that isn't a friend's.
    pub fn over(&mut self, data: &Data, shelf: &mut Shelf, run_key: &str, stopped: bool) -> Out {
        let mut out = Out::new();
        // A game is known by its id.
        if self.playing_together() == Some(run_key) {
            self.end_game(stopped, &mut out);
            return out;
        }
        let Some(got) = self.playing.remove(run_key) else { return out };
        shelf.screen_is_free_of(&got.needs);
        if stopped {
            tell(&mut out, &got.from, &got.ids, "stopped");
        } else if self.may_send && self.here.contains_key(&got.from) {
            let name = self.name_of(&got.from);
            out.push(json!({ "c": "back", "from": got.from, "name": name, "words": sentence(data, "back", &name), "ms": number(data, "send-back-ms") }));
        }
        out
    }

    /// Everything from friends, at once. Their yeses stay.
    pub fn stop_everything(&mut self, data: &Data, shelf: &mut Shelf) -> Out {
        let mut out = Out::new();
        let runs: Vec<String> = self.playing.keys().cloned().collect();
        runs.iter().for_each(|run_key| out.extend(self.over(data, shelf, run_key, true)));
        let waiting: Vec<(String, String)> = self.waiting.iter().map(|got| (got.from.clone(), got.whose.clone())).chain(self.cards.iter().map(|card| (card.from.clone(), card.got[0].1.whose.clone()))).collect();
        waiting.iter().for_each(|(from, whose)| self.forget_what_waits(shelf, from, whose, &mut out));
        self.stop_games(None, &mut out);
        out
    }

    /// “Stop everything from Juno”: what plays, what waits, and every yes they had.
    pub fn stop_from(&mut self, data: &Data, shelf: &mut Shelf, from: &str) -> Out {
        let mut out = Out::new();
        self.stop_games(Some(from), &mut out);
        let theirs = self.playing.iter().filter(|(_, got)| got.from == from);
        let (runs, whose): (Vec<String>, Vec<String>) = theirs.map(|(run_key, got)| (run_key.clone(), got.whose.clone())).unzip();
        for run_key in runs {
            out.push(json!({ "c": "stop", "run_key": run_key }));
            out.extend(self.over(data, shelf, &run_key, true));
        }
        // They may have left while it played.
        for whose in self.here.get(from).map(|person| person.whose.clone()).into_iter().chain(whose) {
            self.yeses.remove(&whose);
            self.forget_what_waits(shelf, from, &whose, &mut out);
        }
        out
    }

    fn forget_what_waits(&mut self, shelf: &mut Shelf, from: &str, whose: &str, out: &mut Out) {
        shelf.drop_friend(whose);
        let (gone, left): (Vec<Got>, Vec<Got>) = std::mem::take(&mut self.waiting).into_iter().partition(|got| got.whose == whose);
        self.waiting = left;
        gone.iter().for_each(|got| tell(out, from, &got.ids, "not-now"));
        if let Some(at) = self.cards.iter().position(|card| card.from == from) {
            self.cards.remove(at).got.iter().for_each(|(_, got)| tell(out, from, &got.ids, "not-now"));
            out.push(json!({ "c": "card-gone", "from": from }));
        }
    }

    /// Whoever sent it wants it back.
    fn taken_back(&mut self, data: &Data, shelf: &mut Shelf, from: &str, id: &str, out: &mut Out) {
        let is_it = |got: &Got| got.from == from && got.ids.iter().any(|one| one == id);
        if let Some(run_key) = self.playing.iter().find(|(_, got)| is_it(got)).map(|(run_key, _)| run_key.clone()) {
            out.push(json!({ "c": "stop", "run_key": run_key }));
            if let Some(got) = self.playing.remove(&run_key) {
                shelf.screen_is_free_of(&got.needs);
            }
        }
        self.waiting.retain(|got| !is_it(got));
        let Some(at) = self.cards.iter().position(|card| card.from == from && card.got.iter().any(|(_, got)| is_it(got))) else { return };
        self.cards[at].got.iter_mut().for_each(|(_, got)| got.ids.retain(|one| one != id));
        self.cards[at].got.retain(|(_, got)| !got.ids.is_empty());
        self.cards[at].many = self.cards[at].many.saturating_sub(1).max(1);
        if self.cards[at].got.is_empty() {
            self.cards.remove(at);
        }
        self.show(data, from, out);
    }

    // ---- time

    /// A card that waited is seen as soon as the person has time for it. One nobody answers is a no, and whoever sent
    /// something hears that much.
    pub fn due(&mut self, data: &Data, shelf: &mut Shelf, now: i64, state: &Value) -> Out {
        let mut out = Out::new();
        let may = shelf.may_ask(now as f64, state);
        let waited: Vec<String> = self.cards.iter().filter(|card| card.at.is_none() && may != Asks::Later).map(|card| card.from.clone()).collect();
        for from in waited {
            if may == Asks::Never {
                self.cards.iter().filter(|card| card.from == from).flat_map(|card| &card.got).for_each(|(_, got)| tell(&mut out, &from, &got.ids, "not-now"));
                self.cards.retain(|card| card.from != from);
                continue;
            }
            self.cards.iter_mut().filter(|card| card.from == from).for_each(|card| card.at = Some(now));
            self.show(data, &from, &mut out);
        }
        while let Some(at) = self.cards.iter().position(|card| card.at.is_some_and(|at| now - at >= number(data, "friend-card-ms"))) {
            let card = self.cards.remove(at);
            card.got.iter().for_each(|(_, got)| tell(&mut out, &card.from, &got.ids, "not-now"));
            out.push(json!({ "c": "card-gone", "from": card.from }));
        }
        let silent = number(data, "friend-answer-ms");
        for sent in self.take_sent(|sent| sent.heard.is_empty() && now - sent.at >= silent) {
            out.extend(sent.answer(data, &self.name_of(&sent.to), "not-now"));
        }
        for sent in self.take_sent(|sent| sent.until.is_some_and(|until| now >= until)) {
            out.extend(sent.answer(data, &self.name_of(&sent.to), "over"));
        }
        self.games_due(data, shelf, now, state, &mut out);
        out
    }

    pub fn next(&self, data: &Data) -> Option<i64> {
        let cards = self.cards.iter().filter_map(|card| Some(card.at? + number(data, "friend-card-ms")));
        cards.chain(self.sent.iter().filter_map(|sent| sent.until)).chain(self.sent.iter().filter(|sent| sent.heard.is_empty()).map(|sent| sent.at + number(data, "friend-answer-ms"))).chain(self.games_next(data)).min()
    }

    /// Text in, list out, for every `friends_…` call of a page.
    pub fn ask_it(&mut self, data: &Data, shelf: &mut Shelf, what: &str, ask: &Value) -> Result<Value, String> {
        let now = ask["now"].as_i64().or_else(|| ask["now"].as_f64().map(|now| now as i64)).unwrap_or(0);
        let state = &ask["state"];
        let text = |name: &str| ask[name].as_str().unwrap_or_default();
        let mut out = match what {
            "friends_people" => self.people(data, shelf, &ask["people"], ask["may_send"] == true, now, state),
            "friends_send" => self.send(data, shelf, ask, now, state)?,
            "friends_unsend" => self.unsend(text("id")),
            "friends_hear" => self.hear(data, shelf, text("from"), &ask["message"], now, state),
            "friends_answer" => self.answer(data, shelf, text("from"), ask["shown"].as_u64().unwrap_or(0), text("choice"), now, ask["midnight"].as_f64().unwrap_or(0.0) as i64, state),
            "friends_over" => self.over(data, shelf, text("run_key"), ask["stopped"] == true),
            "friends_stop" if ask["from"].is_string() => self.stop_from(data, shelf, text("from")),
            "friends_stop" => self.stop_everything(data, shelf),
            "friends_due" => self.due(data, shelf, now, state),
            "friends_list" => return Ok(self.list(data)),
            _ => return Err(format!("Friends don’t know {what}.")),
        };
        for answer in shelf.due(data, now as f64, state) {
            if Friends::is_about(&answer) {
                out.extend(self.released(data, shelf, answer, now, state));
            } else {
                out.push(json!({ "c": "words", "words": answer["words"] }));
                out.extend(self.told_together(&answer));
            }
        }
        let next = [self.next(data), shelf.next()].into_iter().flatten().min();
        Ok(json!({ "out": out, "next": next, "kept": self.keep() }))
    }
}

fn tell(out: &mut Out, to: &str, ids: &[String], answer: &str) {
    out.extend(ids.iter().map(|id| json!({ "c": "tell", "to": to, "message": { "type": "moment", "say": "answer", "id": id, "answer": answer } })));
}

fn union<'a>(all: impl Iterator<Item = &'a Got>) -> Vec<String> {
    let mut known = HashSet::new();
    all.flat_map(|got| got.needs.iter()).filter(|need| known.insert(*need)).cloned().collect()
}

/// The same row, with some of its words exchanged.
fn renamed(value: &Value, with: &dyn Fn(&str) -> Option<String>) -> Value {
    match value {
        Value::String(text) => json!(with(text).unwrap_or_else(|| text.clone())),
        Value::Array(list) => list.iter().map(|one| renamed(one, with)).collect(),
        Value::Object(fields) => fields.iter().map(|(name, value)| (name.clone(), renamed(value, with))).collect(),
        plain => plain.clone(),
    }
}

/// The tables with somebody's own pictures in them. None: there are none, so nothing is copied.
fn with_pieces(data: &Data, pieces: &Value) -> Option<Data> {
    let pieces = pieces.as_object().filter(|pieces| !pieces.is_empty())?;
    let rows: Map<String, Value> = pieces.keys().filter_map(|name| name.strip_prefix("picture:")).map(|name| (name.to_string(), json!({ "words": "A picture of their own", "wide_by_tall": 1, "own": true }))).collect();
    let mut known = data.clone();
    known.add(&json!({ "pictures": rows }));
    Some(known)
}

fn without_nulls(mut row: Value) -> Value {
    if let Some(fields) = row.as_object_mut() {
        fields.retain(|_, value| !value.is_null());
    }
    row
}

#[cfg(test)]
mod tests;
