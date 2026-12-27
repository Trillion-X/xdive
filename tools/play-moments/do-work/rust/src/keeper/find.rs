//! Finding a moment, or what a word of its sentence can be changed to.

use std::collections::BTreeSet;

use serde_json::{json, Value};

use super::{Keeper, Store};
use crate::check::{check, empty_blank, first_picture, names_in};
use crate::data::{choices, ME};
use crate::fill;
use crate::people::Reader;
use crate::say;

/// Which table holds the choices of a kind, and what stands in front of the id in a row: `picture:gold-coin`.
const KINDS: [(&str, &str, &str); 16] = [
    ("picture", "pictures", "picture:"),
    ("video", "videos", "video:"),
    ("live", "lives", "live:"),
    ("sound", "sounds", "sound:"),
    ("song", "songs", "song:"),
    ("effect", "effects", "effect:"),
    ("moment", "moments", "moment:"),
    ("material", "materials", ""),
    ("style", "styles", ""),
    ("force", "forces", ""),
    ("move", "motions", ""),
    ("look", "looks", ""),
    ("light", "lights", ""),
    ("theme", "themes", ""),
    ("place", "places", ""),
    ("event", "events", ""),
];

/// From here on one is close to a wish: a word in its sentence that no other has (4), or one in its name that some others have.
const CLOSE: f64 = 3.8;

/// Whether it is offered: not a row that others are made of (`inside`), and nothing that nobody sends or gives here (`waits`).
fn happens(row: &Value) -> bool {
    row["inside"] != true && row["waits"].is_null()
}

/// "gold-coin" as people say it.
fn plain(id: &str) -> String {
    id.replace(['-', '.', '_'], " ")
}

fn words_in(text: &str) -> Vec<String> {
    crate::fit::bare(text).split(|c: char| !c.is_alphanumeric()).filter(|word| !word.is_empty()).map(String::from).collect()
}

/// Whether a word is the wanted one (2), the wanted one is its beginning, or only their endings differ, as in "cracks" (1).
fn near(word: &str, wanted: &str) -> u32 {
    let ending = |rest: &str| matches!(rest, "s" | "es" | "d" | "ed" | "r" | "er" | "y" | "ly" | "ing");
    match (word.strip_prefix(wanted), wanted.strip_prefix(word)) {
        (Some(""), _) => 2,
        (Some(_), _) if wanted.chars().count() > 2 => 1,
        (_, Some(rest)) if word.chars().count() > 2 && ending(rest) => 1,
        _ => 0,
    }
}

/// How well each wanted word fits, where it fits best. `places` are texts with what a word in them is worth.
fn fit(wanted: &[String], places: &[(String, u32)]) -> Vec<u32> {
    let places: Vec<(Vec<String>, u32)> = places.iter().map(|(text, worth)| (words_in(text), *worth)).collect();
    wanted.iter().map(|wanted| places.iter().map(|(words, worth)| words.iter().map(|word| near(word, wanted)).max().unwrap_or(0) * worth).max().unwrap_or(0)).collect()
}

/// How well each of many fits. A word that only one of them has counts whole, one that many have counts little.
fn weighed<T>(many: Vec<(T, Vec<u32>)>) -> Vec<(f64, T)> {
    let words = many.first().map_or(0, |(_, fits)| fits.len());
    let have = |at: usize| many.iter().filter(|(_, fits)| fits[at] > 0).count().max(1) as f64;
    let all = many.len() as f64;
    let rare: Vec<f64> = (0..words).map(|at| (1.0 + all / have(at)).ln() / (1.0 + all).ln()).collect();
    let mut found: Vec<(f64, T)> = many.into_iter().map(|(one, fits)| (fits.iter().zip(&rare).map(|(fit, rare)| f64::from(*fit) * rare).sum(), one)).filter(|(worth, _)| *worth > 0.0).collect();
    // The same worth: in the order they stand.
    found.sort_by(|(a, _), (b, _)| b.total_cmp(a));
    found
}

impl<S: Store> Keeper<S> {
    fn pack_of(&self, id: &str) -> Option<(&String, &Value)> {
        self.data.table("packs")?.iter().find(|(_, pack)| pack["moments"].as_array().is_some_and(|ids| ids.iter().any(|one| one == id)))
    }

    /// Every id there is and nobody forgot, the person's own first.
    fn ids(&self) -> impl Iterator<Item = &String> {
        let own = self.mine.iter().filter(|(_, mine)| mine.row.is_some()).map(|(id, _)| id);
        let ready = self.ready_made.keys().filter(move |id| self.mine.get(*id).is_none_or(|mine| mine.row.is_none()));
        own.chain(ready).filter(move |id| self.row(id).is_some())
    }

    fn item(&self, id: &str, whole: bool) -> Value {
        let Some(row) = self.row(id) else { return Value::Null };
        let mine = self.mine.get(id);
        let mut item = json!({
            "id": id, "name": row["name"].as_str().map_or_else(|| plain(id), String::from), "words": self.reads(row),
            "on": self.is_on(id), "loved": self.loved(id).is_some(), "yours": mine.is_some_and(|mine| mine.row.is_some() && mine.maker.is_empty()),
            "by_hand": self.by_hand(row), "colour": row["colour"],
        });
        item["icon"] = Some(&row["icon"]).filter(|icon| !icon.is_null()).cloned().or_else(|| row.as_object().map(first_picture)).unwrap_or_default();
        item["when"] = row["when"].as_array().into_iter().flatten().map(|trigger| trigger["on"].clone()).collect();
        item["by"] = row["from"]["by"].clone();
        if whole {
            let theirs = json!(self.as_theirs(id));
            // Pressed, it asks this first: whose cursor, which clip.
            if let Some(name) = empty_blank(&theirs, "do") {
                item["asks"] = json!(format!("blanks.{name}.start"));
            }
            item["comes"] = json!(say::comes(&self.data, &theirs, "en"));
            item["value"] = theirs;
            item["blanks"] = json!(self.blanks_of(id));
        }
        item
    }

    /// The sentence of a moment that doesn't play now: with what the person filled in, how far their numbers are, and what
    /// such an event usually brings. Whoever it will be is somebody.
    pub(super) fn reads(&self, row: &Value) -> String {
        let id = row["id"].as_str().unwrap_or_default();
        let (blanks, boxes) = (self.blanks_of(id), self.store.boxes(id));
        let events = row["when"].as_array().into_iter().flatten().filter_map(|trigger| self.data.row("events", trigger["on"].as_str()?));
        let usual: Vec<&Value> = events.map(|event| &event["try"]).collect();
        let look = |name: &str| {
            let blank = |name: &str| blanks.get(name).or_else(|| row["blanks"][name].get("start")).filter(|value| !value.is_null()).cloned();
            let counted = || {
                let start = row["count"].get(name)?.get("start").map(|start| fill::fill(start, &blank));
                boxes.get(name).cloned().or(start).filter(|value| !value.is_null() && !value.is_object()).or(Some(json!(0)))
            };
            // “A cake for Maya” when it waits for Maya's birthday.
            let asked = || {
                let [trigger] = row["when"].as_array()?.as_slice() else { return None };
                let value = fill::fill(trigger["if"].get(name)?, &blank);
                let known = value.as_str().is_some_and(|value| names_in(value).is_empty());
                known.then(|| if value == ME { json!(self.data.word("you")) } else { value })
            };
            let person = matches!(name, "name" | "names" | "others" | "from");
            blank(name).or_else(counted).or_else(asked).or_else(|| usual.iter().filter(|_| !person).find_map(|usual| usual.get(name)).cloned())
        };
        Reader { data: &self.data, row, my_name: None, lines: false }.read(row["words"].as_str().unwrap_or_default(), &look)
    }

    /// Whether it plays when the person does something: a tap, a key, a phrase. The others wait for something to happen.
    pub(super) fn by_hand(&self, row: &Value) -> bool {
        let hand = |trigger: &Value| self.data.row("events", trigger["on"].as_str().unwrap_or_default()).is_some_and(|event| event["hand"] == true);
        row["when"].as_array().into_iter().flatten().all(hand)
    }

    /// Since when it has a heart. The ones a pack brings with a heart (`loved`) stand first, in its order.
    pub(super) fn loved(&self, id: &str) -> Option<i64> {
        let brought = || self.data.table("packs").into_iter().flatten().flat_map(|(_, pack)| pack["loved"].as_array().into_iter().flatten()).position(|one| one == id);
        match self.mine.get(id).and_then(|mine| mine.loved) {
            Some(since) => (since > 0).then_some(since),
            None => brought().map(|place| place as i64),
        }
    }

    /// The words that say what a wish is about: each once, without the small ones that stand in every sentence.
    fn telling(&self, text: &str) -> Vec<String> {
        let mut all = words_in(text);
        let mut seen = BTreeSet::new();
        all.retain(|word| seen.insert(word.clone()));
        let small = self.data.row("sentences", "en").and_then(|english| english["small_words"].as_str()).unwrap_or_default();
        let telling: Vec<String> = all.iter().filter(|word| !small.split(' ').any(|small| small == *word)).cloned().collect();
        if telling.is_empty() { all } else { telling }
    }

    /// The ready-made and own ones that fit the words, the best first, each with how well.
    fn fitting(&self, words: &str) -> Vec<(f64, &String)> {
        let wanted = self.telling(words);
        weighed(self.ids().filter_map(|id| {
            let row = self.row(id)?;
            let text = |row: &Value, field: &str| row[field].as_str().unwrap_or_default().to_string();
            let when = |say: &dyn Fn(&Value, &Value) -> String| -> String {
                let events = row["when"].as_array().into_iter().flatten().filter_map(|trigger| Some((trigger, self.data.row("events", trigger["on"].as_str()?)?)));
                events.map(|(trigger, event)| say(trigger, event) + " ").collect()
            };
            let (said, also) = (when(&|trigger, event| format!("{} {}", text(event, "words"), trigger["if"])), when(&|_, event| text(event, "also")));
            Some((id, fit(&wanted, &[(text(row, "name"), 5), (plain(id), 4), (said, 3), (text(row, "words"), 2), (also, 2), (self.group_of(id).1, 1)])))
        }).collect())
    }

    /// The few that come close to a wish. One that only shares a word many of them have doesn't.
    pub(super) fn closest(&self, words: &str, most: usize) -> Vec<String> {
        self.fitting(words).into_iter().filter(|(_, id)| !self.private_id(id)).take_while(|(worth, _)| *worth >= CLOSE).take(most).map(|(_, id)| id.clone()).collect()
    }

    /// The events a moment starts or ends with that nothing sends yet.
    fn waits(&self, id: &str) -> Vec<String> {
        self.row(id).map(|row| check(&self.data, row).waits).unwrap_or_default()
    }

    /// The group a moment stands in, as its key and its name: the one the person put it in, or the one it came in. What
    /// they made, or made of a ready-made one, is under "Yours". One that came with this app stays where it was.
    pub(super) fn group_of(&self, id: &str) -> (String, String) {
        let mine = self.mine.get(id);
        if let Some(name) = mine.and_then(|mine| mine.group.as_deref()) {
            // Their own name for a group that is there already means that one.
            let known = self.data.table("packs").into_iter().flatten().find(|(_, pack)| pack["name"].as_str().is_some_and(|known| known.to_lowercase() == name.to_lowercase()));
            return known.map_or_else(|| (format!("own:{}", name.to_lowercase()), name.to_string()), |(key, pack)| (key.clone(), pack["name"].as_str().unwrap_or(name).to_string()));
        }
        if mine.is_some_and(|mine| mine.row.is_some()) && !self.home.contains(id) {
            return ("yours".into(), "Yours".into());
        }
        self.pack_of(id).map_or_else(|| ("yours".into(), "Yours".into()), |(key, pack)| (key.clone(), pack["name"].as_str().unwrap_or(key).to_string()))
    }

    /// The names of the groups a moment can be put in: this app's own first, then the person's, then the others.
    pub(super) fn groups(&self) -> Vec<(String, String)> {
        let packs = |home: bool| self.data.table("packs").into_iter().flatten().filter(move |(_, pack)| (pack["home"] == true) == home).map(|(key, pack)| (key.clone(), pack["name"].as_str().unwrap_or(key).to_string()));
        let named: BTreeSet<(String, String)> = self.mine.iter().filter(|(id, mine)| mine.group.is_some() && self.row(id).is_some()).map(|(id, _)| self.group_of(id)).filter(|(key, _)| key.starts_with("own:")).collect();
        packs(true).chain(named).chain([("yours".into(), "Yours".into())]).chain(packs(false)).collect()
    }

    /// `{words, pack, on, loved, waits, most, whole}`: groups of moments, and what plays now. Those with a heart come in one
    /// group, in the order they got it. Each comes with its row, but not for an AI, which gets fewer too, and not when `whole`
    /// is false.
    pub(super) fn find(&self, ask: &Value, for_ai: bool) -> Value {
        let words = ask["words"].as_str().unwrap_or_default().trim();
        let most = ask["most"].as_u64().unwrap_or(match (for_ai, words.is_empty()) { (true, false) => 12, (true, true) => 40, _ => 1_000 }) as usize;
        let whole = !for_ai && ask["whole"] != false;
        let mut ids: Vec<String> = if words.is_empty() { self.ids().cloned().collect() } else { self.fitting(words).into_iter().map(|(_, id)| id.clone()).collect() };
        let by_heart = words.is_empty() && ask["loved"] == true;
        if by_heart {
            ids.sort_by_key(|id| self.loved(id));
        }
        let fits = |id: &&String| {
            (!for_ai || !self.private_id(id)) && ask["on"].as_bool().is_none_or(|on| self.is_on(id) == on)
                && ask["loved"].as_bool().is_none_or(|loved| self.loved(id).is_some() == loved)
                && ask["waits"].as_bool().is_none_or(|waits| self.waits(id).is_empty() != waits)
                && ask["pack"].as_str().is_none_or(|pack| self.pack_of(id).is_some_and(|(key, _)| key == pack))
        };
        let ids: Vec<&String> = ids.iter().filter(fits).collect();
        let found = ids.len();
        let item = |id: &&String| {
            let mut item = self.item(id, whole);
            // Only when asked: it means reading every row.
            if ask["waits"].is_boolean() {
                item["waits"] = json!(self.waits(id));
            }
            item
        };
        let shown = &ids[..found.min(most)];
        let groups: Vec<Value> = if words.is_empty() && !by_heart {
            let stands: Vec<(String, &&String)> = shown.iter().map(|id| (self.group_of(id).0, id)).collect();
            self.groups().into_iter().map(|(key, name)| {
                let mut inside: Vec<&&String> = stands.iter().filter(|(group, _)| *group == key).map(|(_, id)| *id).collect();
                let pack = self.data.row("packs", &key).cloned().unwrap_or_default();
                // In the order of its pack, also the ones the person changed. What was put there comes after.
                let place = |id: &str| pack["moments"].as_array().and_then(|ids| ids.iter().position(|one| one == id)).unwrap_or(usize::MAX);
                inside.sort_by_key(|id| place(id));
                json!({ "id": key, "name": name, "colour": pack["colour"], "words": pack["what"], "home": pack["home"] == true, "items": inside.into_iter().map(item).collect::<Vec<_>>() })
            }).filter(|group| group["items"].as_array().is_some_and(|items| !items.is_empty())).collect()
        } else {
            vec![json!({ "id": "found", "name": "Found", "items": shown.iter().map(item).collect::<Vec<_>>() })]
        };
        let running: Vec<Value> = self.running.iter().filter(|(_, run)| !for_ai || !self.private_id(run.id())).map(|(run_key, run)| json!({ "run_key": run_key, "id": run.id(), "name": run.row["name"], "icon": run.row["icon"], "stays": run.stays })).collect();
        json!({ "ok": true, "found": found, "groups": groups, "running": running, "problem": self.store.problem() })
    }

    /// What a word of a kind can be changed to, with the names people say. `value` is what `moments_change` puts there.
    /// `at`: where the word stands in the row. While a moment plays, what happens to its own things counts too, and first.
    pub(super) fn choices(&self, kind: &str, words: &str, at: &str, for_ai: bool) -> Option<Value> {
        let own_things = kind == "event" && (at.starts_with("ends") || at.starts_with("while"));
        let said = |table: &str, id: &str| {
            let own = self.data.row("sentences", "en").and_then(|english| english["words"][table][id].as_str());
            own.map(|own| own.split('|').next().unwrap_or(own).replace("{whose} ", "your ")).filter(|own| !own.contains('{'))
        };
        // A name that isn't there yet makes one.
        let new = |known: &[Value]| {
            let name = Some(words.trim()).filter(|name| !name.is_empty() && !known.iter().any(|known| known["name"].as_str().is_some_and(|known| known.to_lowercase() == name.to_lowercase())));
            name.map(|name| json!({ "id": "new", "name": name, "value": name, "symbol": "plus" }))
        };
        let mut items: Vec<Value> = match kind {
            "who" => ["me", "picked", "room", "stream", "together"].iter().zip(["Me", "Who I pick", "My room", "Everybody who watches", "Everybody who joins"]).map(|(id, name)| json!({ "id": id, "name": name, "value": id })).collect(),
            "group" => {
                let mut known: Vec<Value> = self.groups().into_iter().map(|(id, name)| json!({ "id": id, "name": name, "value": name })).collect();
                known.extend(new(&known));
                known
            }
            // The person, whoever is in the room, or anybody else by their name.
            "person" => {
                let me = json!({ "id": super::ME, "name": fill::capital(super::ME), "value": super::ME });
                let mut known: Vec<Value> = std::iter::once(me).chain(self.friends.faces().into_values().map(|name| json!({ "id": name, "name": name, "value": name }))).collect();
                known.extend(new(&known));
                known
            }
            "step" => self.steps(),
            kind => {
                // The picture on its button is any picture.
                let kind = if kind == "icon" { "picture" } else { kind };
                let (_, table, front) = KINDS.iter().find(|(known, ..)| *known == kind)?;
                let (own, rest): (Vec<_>, Vec<_>) = self.data.table(table).into_iter().flatten().filter(|(_, row)| happens(row) || (own_things && row["inside"] == true)).partition(|(_, row)| row["own"] == true || (own_things && row["inside"] == true));
                own.into_iter().chain(rest).map(|(id, row)| {
                    // An event is said by its own sentence: "An AI finishes a job".
                    let name = match *table {
                        "events" => row["words"].as_str().map(String::from),
                        "moments" => row["name"].as_str().map(String::from),
                        _ if row["own"] == true => row["words"].as_str().map(String::from),
                        table => said(table, id),
                    };
                    let mut item = json!({ "id": id, "name": name.unwrap_or_else(|| plain(id)), "words": row["words"], "value": format!("{front}{id}") });
                    if row["box"].is_array() {
                        item["box"] = row["box"].clone();
                    }
                    if row["own"] == true {
                        item["file"] = row["file"].clone();
                        // A video's sound lies in a file of its own.
                        if *table == "videos" && row["takes"].is_array() {
                            item["takes"] = row["takes"].clone();
                        }
                    }
                    if *table == "motions" {
                        item["for"] = row["for"].clone();
                    }
                    item
                }).collect()
            }
        };
        items.retain(|item| {
            let id = item["id"].as_str().unwrap_or_default();
            match kind {
                "moment" => self.row(id).is_some() && (!for_ai || !self.private_id(id)),
                "video" => !for_ai || !self.private(&item["value"]),
                "event" => id != "clip.wanted",
                _ => true,
            }
        });
        if !words.trim().is_empty() {
            let wanted = self.telling(words);
            let text = |row: &Value, field: &str| row[field].as_str().unwrap_or_default().to_string();
            let fits = |item: Value| {
                let also = self.data.row_of(kind, item["id"].as_str().unwrap_or_default()).map_or_else(String::new, |row| text(row, "also"));
                (fit(&wanted, &[(text(&item, "name"), 3), (plain(&text(&item, "id")), 3), (text(&item, "words"), 2), (also, 2)]), item)
            };
            items = weighed(items.into_iter().map(fits).map(|(fits, item)| (item, fits)).collect()).into_iter().map(|(_, item)| item).collect();
        }
        Some(json!({ "ok": true, "found": items.len(), "groups": [{ "id": kind, "items": items }] }))
    }

    /// One of each kind of step, for "And then…". The things in them are the first ones there are.
    fn steps(&self) -> Vec<Value> {
        let first = |table: &str| self.data.table(table).and_then(|rows| rows.keys().next()).cloned().unwrap_or_default();
        [
            ("picture", "Show a picture", json!({ "play": format!("picture:{}", first("pictures")) })),
            ("rain", "Let something fall", json!({ "play": format!("picture:{}", first("pictures")), "with": { "many": 40, "force": "fall", "size": 0.04 } })),
            ("sound", "Play a sound", json!({ "play": format!("sound:{}", first("sounds")) })),
            ("song", "Play a song", json!({ "play": format!("song:{}", first("songs")) })),
            ("effect", "Do something to the screen", json!({ "play": format!("effect:{}", first("effects")) })),
            ("text", "Show words", json!({ "text": "Hello" })),
            ("say", "Say words out loud", json!({ "text": "Hello", "with": { "voice": "warm" } })),
            ("light", "Change the light", json!({ "set": { "light": self.data.table("lights").and_then(|rows| rows.keys().nth(1)).cloned().unwrap_or_default() } })),
        ].into_iter().map(|(id, name, value)| json!({ "id": id, "name": name, "value": value })).collect()
    }

    /// Every word a row can use, for the AI that writes one.
    pub(super) fn known_words(&self) -> String {
        let mut said = String::new();
        for table in KINDS.iter().map(|(_, table, _)| *table).filter(|table| !matches!(*table, "moments" | "events")) {
            let ids: Vec<&str> = self.data.table(table).into_iter().flatten().filter(|(_, row)| row["waits"].is_null() && (table != "videos" || row["own"] != true)).map(|(id, _)| id.as_str()).collect();
            said.push_str(&format!("{table}: {}\n", ids.join(", ")));
        }
        for (id, setting) in self.data.table("settings").into_iter().flatten() {
            let can_be = match choices(setting).as_slice() {
                [] if setting["most"].is_number() => format!("{} to {}", setting["least"], setting["most"]),
                [] => format!("a word of {}s", setting["kind"].as_str().unwrap_or("choice").trim_end_matches('s')),
                some => some.join(", "),
            };
            said.push_str(&format!("setting {id}: {} ({can_be})\n", setting["words"].as_str().unwrap_or_default()));
        }
        for (id, event) in self.data.table("events").into_iter().flatten().filter(|(id, event)| id.as_str() != "clip.wanted" && happens(event)) {
            let facts: BTreeSet<&str> = event["facts"].as_object().into_iter().flatten().map(|(name, _)| name.as_str()).collect();
            let told = if event["told"] == true { ", when somebody tells it with moments_tell" } else { "" };
            said.push_str(&format!("event {id}: {}{told} ({})\n", event["words"].as_str().unwrap_or_default(), facts.into_iter().collect::<Vec<_>>().join(", ")));
        }
        for (id, event) in self.data.table("events").into_iter().flatten().filter(|(id, event)| id.as_str() != "clip.wanted" && event["inside"] == true && event["waits"].is_null()) {
            said.push_str(&format!("event {id}, only in while and ends: {}\n", event["words"].as_str().unwrap_or_default()));
        }
        said
    }
}
