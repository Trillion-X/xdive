//! `xdive_organize`: the lists for an AI. It says names and reads words, never keys, and one call is one step: all of it or
//! nothing, with one sentence, and one undo takes it back.

use super::{kept_up, room_in_use, room_list, same_ai, tell, there, who, whose, There, ALL};
use crate::state::{ServiceError, ServiceState};
use keep_lists_of_rows::{Ask, Step};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};

const INPUTS: [&str; 7] = ["pin", "unpin", "order", "groups", "ungroup", "room", "undo"];
const NO_CHANGE: &str = "Nothing changed: it is already so.";

struct Group {
    name: String,
    of: Vec<String>,
    also: Vec<String>,
    remove: Vec<String>,
    colour: Option<String>,
    icon: Option<String>,
    says: Option<String>,
    place: Option<String>,
    /// Whether new chats stay out of it.
    closed: Option<bool>,
    /// The group this one goes inside; "" is the top of the list.
    into: Option<String>,
}

#[derive(Default)]
struct Wanted {
    pin: Vec<String>,
    unpin: Vec<String>,
    order: Vec<String>,
    ungroup: Vec<String>,
    groups: Vec<Group>,
    room: Option<String>,
    undo: bool,
}

impl Wanted {
    fn changes(&self) -> bool {
        !(self.pin.is_empty() && self.unpin.is_empty() && self.order.is_empty() && self.ungroup.is_empty() && self.groups.is_empty())
    }
}

fn names(value: &Value, field: &str) -> Result<Vec<String>, String> {
    let wrong = || format!("`{field}` takes names, like [\"Juno\"].");
    let one = |value: &Value| value.as_str().map(str::trim).filter(|name| !name.is_empty()).map(String::from).ok_or_else(wrong);
    match value {
        Value::Null => Ok(Vec::new()),
        Value::Array(all) => all.iter().map(one).collect(),
        other => one(other).map(|name| vec![name]),
    }
}

fn group_of(spec: &Value) -> Result<Group, String> {
    let fields = spec.as_object().ok_or("Each of `groups` is like {\"name\": \"Writers\", \"of\": [\"Juno\"]}.")?;
    if let Some(other) = fields.keys().find(|field| !["name", "of", "also", "remove", "colour", "icon", "says", "place", "closed", "into"].contains(&field.as_str())) {
        return Err(format!("A group has no `{other}`. It takes name, of, also, remove, colour, icon, says, place, closed and into."));
    }
    let text = |field: &str| spec[field].as_str().map(|text| text.trim().to_string());
    let name = text("name").filter(|name| !name.is_empty()).ok_or("Each of `groups` needs a name.")?;
    let colour = text("colour");
    let hex = |colour: &str| colour.is_empty() || colour.strip_prefix('#').is_some_and(|hex| matches!(hex.len(), 3 | 6) && hex.bytes().all(|b| b.is_ascii_hexdigit()));
    if colour.as_deref().is_some_and(|colour| !hex(colour)) {
        return Err("A colour is written like #ff8800.".to_string());
    }
    let closed = match &spec["closed"] {
        Value::Null => None,
        said => Some(said.as_bool().ok_or("`closed` is true or false.")?),
    };
    Ok(Group { name, closed, of: names(&spec["of"], "of")?, also: names(&spec["also"], "also")?,
        remove: names(&spec["remove"], "remove")?, colour, icon: text("icon"), says: text("says"), place: text("place"), into: text("into") })
}

fn wanted(req: &Map<String, Value>) -> Result<Wanted, String> {
    if let Some(other) = req.keys().find(|field| field.as_str() != "op" && !INPUTS.contains(&field.as_str())) {
        return Err(format!("xdive_organize has no `{other}`. It takes pin, unpin, order, groups, ungroup, room and undo. Names and faces are not part of it."));
    }
    let field = |name: &str| req.get(name).unwrap_or(&Value::Null);
    let groups = match field("groups") {
        Value::Null => Vec::new(),
        Value::Array(all) => all.iter().map(group_of).collect::<Result<_, _>>()?,
        one => vec![group_of(one)?],
    };
    let wanted = Wanted {
        pin: names(field("pin"), "pin")?,
        unpin: names(field("unpin"), "unpin")?,
        order: names(field("order"), "order")?,
        ungroup: names(field("ungroup"), "ungroup")?,
        groups,
        room: field("room").as_str().map(str::trim).filter(|room| !room.is_empty()).map(String::from),
        undo: field("undo") == &json!(true),
    };
    if wanted.undo && wanted.changes() {
        return Err("Send undo alone.".to_string());
    }
    Ok(wanted)
}

/// Which list, and how it is called in words.
struct View {
    list: String,
    /// The room's id; none for the view of all rooms.
    room: Option<String>,
}

struct Rooms {
    /// Each room's id and name.
    all: Vec<(String, String)>,
    in_use: String,
}

impl Rooms {
    fn of(state: &ServiceState) -> Rooms {
        let listed = state.list_rooms_payload();
        let text = |room: &Value, field: &str| room[field].as_str().unwrap_or("").to_string();
        let all = listed["rooms"].as_array().into_iter().flatten().map(|room| (text(room, "id"), text(room, "name"))).collect();
        Rooms { all, in_use: room_in_use(state) }
    }

    fn name<'a>(&'a self, id: &'a str) -> &'a str {
        self.all.iter().find(|room| room.0 == id).map_or(id, |room| room.1.as_str())
    }

    fn view(&self, said: Option<&str>) -> Result<View, String> {
        let room = |id: &str| View { list: room_list(id), room: Some(id.to_string()) };
        let Some(said) = said else { return Ok(room(&self.in_use)) };
        if said.eq_ignore_ascii_case("all") {
            return Ok(View { list: ALL.to_string(), room: None });
        }
        let same = |text: &str| text.to_lowercase() == said.to_lowercase();
        self.all.iter().find(|(id, name)| same(name) || same(id)).map(|(id, _)| room(id)).ok_or_else(|| {
            let names: Vec<&str> = self.all.iter().map(|room| room.1.as_str()).collect();
            format!("There is no room “{said}”. The rooms are {}, and \"all\" is all of them at once.", names.join(", "))
        })
    }

    /// The view a list is, when it is one of AIs.
    fn view_of(&self, list: &str) -> Option<View> {
        if list == ALL {
            return Some(View { list: ALL.to_string(), room: None });
        }
        self.all.iter().find(|(id, _)| room_list(id) == list).map(|(id, _)| View { list: list.to_string(), room: Some(id.clone()) })
    }
}

/// An AI as this tool knows it: its key, its name, and the words that tell it from others.
struct Ai {
    key: String,
    name: String,
    program: String,
    chat: String,
    room: String,
}

/// The AIs that are here, and the one that asks.
struct People {
    rows: Vec<Value>,
    ais: Vec<Ai>,
    me: String,
}

impl People {
    fn of(here: &[There], me: &str) -> People {
        let (_, programs) = crate::wake::load_runtime_rules_and_catalog(None);
        let ais = here.iter().filter_map(|there| {
            let name = there.row["name"].as_str().filter(|name| !name.is_empty())?.to_string();
            let (program, chat) = crate::chats::program_and_chat(&there.row, &programs);
            let room = there.row["room_id"].as_str().unwrap_or("").to_string();
            Some(Ai { key: there.key.clone(), name, program, chat, room })
        }).collect();
        People { rows: here.iter().map(|there| there.row.clone()).collect(), ais, me: format!("ai:{me}") }
    }

    fn get(&self, key: &str) -> Option<&Ai> {
        self.ais.iter().find(|ai| ai.key == key)
    }

    fn here_in(&self, view: &View) -> impl Iterator<Item = &Ai> {
        let room = view.room.clone();
        self.ais.iter().filter(move |ai| room.as_deref().is_none_or(|room| ai.room == room))
    }

    /// How to write this one so that no other is meant: its name, and its program or chat when somebody shares the name.
    fn written(&self, ai: &Ai, view: &View) -> String {
        let twins: Vec<&Ai> = self.here_in(view).filter(|other| other.key != ai.key && other.name.to_lowercase() == ai.name.to_lowercase()).collect();
        if twins.is_empty() {
            return ai.name.clone();
        }
        let apart = |own: &str, theirs: fn(&Ai) -> &str| !own.is_empty() && twins.iter().all(|other| !theirs(other).eq_ignore_ascii_case(own));
        match () {
            _ if apart(&ai.program, |other| &other.program) => format!("{} ({})", ai.name, ai.program),
            _ if apart(&ai.chat, |other| &other.chat) => format!("{} ({})", ai.name, ai.chat),
            _ => ai.name.clone(),
        }
    }

    fn told(ai: &Ai) -> String {
        crate::chats::introduced(&ai.name, &ai.program, &ai.chat)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum Thing {
    Ai(String),
    /// By its name in small letters.
    Group(String),
}

/// Who and what a name can mean in one view.
struct Names<'a> {
    state: &'a ServiceState,
    people: &'a People,
    view: &'a View,
    rooms: &'a Rooms,
    /// The groups there are, and the ones this call makes, by name in small letters: how often, and as written.
    groups: HashMap<String, (usize, String)>,
    /// The keys of rows whose AI isn't here now.
    away: Vec<String>,
}

impl Names<'_> {
    fn bare<'a>(&self, said: &'a str) -> &'a str {
        if let Some((name, room)) = said.rsplit_once(", in ") {
            if self.view.room.is_none() && self.rooms.all.iter().any(|(_, called)| called == room) { return name }
        }
        said
    }

    fn find(&self, said: &str) -> Result<Thing, String> {
        // What the list itself writes after a name.
        let said = self.bare(said).trim_end_matches(" (also here)").trim_end_matches(" (pinned)");
        if let Some(name) = said.strip_suffix(" (you)") {
            if self.people.here_in(self.view).any(|ai| ai.key == self.people.me && self.people.written(ai, self.view) == name) {
                return Ok(Thing::Ai(self.people.me.clone()));
            }
        }
        if let Some(found) = self.named(said, None)? {
            return Ok(found);
        }
        // A key or a connection.
        if let Some(row) = crate::chats::who_is(&self.people.rows, said) {
            let key = row["canonical_key"].as_str().or_else(|| row["id"].as_str()).map(|key| format!("ai:{key}"));
            if let Some(ai) = key.and_then(|key| self.people.here_in(self.view).find(|ai| ai.key == key)) {
                return Ok(Thing::Ai(ai.key.clone()));
            }
        }
        if let Some((name, which)) = said.strip_suffix(')').and_then(|said| said.rsplit_once(" (")) {
            if let Some(found) = self.named(name.trim(), Some(which.trim()))? {
                return Ok(found);
            }
        }
        // It may be away just now: its row keeps its place, and it keeps its name.
        if let Some(key) = self.away.iter().find(|key| self.called(key).to_lowercase() == said.to_lowercase()) {
            return Ok(Thing::Ai(key.clone()));
        }
        Err(self.nobody(said))
    }

    /// The name of an AI, also of one that isn't here now.
    fn called(&self, key: &str) -> String {
        let kept = || self.state.identities().get_identity(key.strip_prefix("ai:")?).map(|who| who.call_name);
        self.people.get(key).map(|ai| ai.name.clone()).or_else(kept).unwrap_or_else(|| "an AI".to_string())
    }

    /// The group or AI with this name, told apart by `which` when somebody said it.
    fn named(&self, name: &str, which: Option<&str>) -> Result<Option<Thing>, String> {
        let low = name.to_lowercase();
        let which = which.map(str::to_lowercase);
        let fits = |ai: &&Ai| which.as_deref().is_none_or(|which| {
            (which == "you" && ai.key == self.people.me) || ai.program.to_lowercase() == which || ai.chat.to_lowercase().contains(which)
        });
        let ais: Vec<&Ai> = self.people.here_in(self.view).filter(|ai| ai.name.to_lowercase() == low).filter(fits).collect();
        let groups = self.groups.get(&low).map_or(0, |group| if which.as_deref().is_none_or(|which| which == "group") { group.0 } else { 0 });
        match (ais.as_slice(), groups) {
            ([], 0) => Ok(None),
            ([ai], 0) => Ok(Some(Thing::Ai(ai.key.clone()))),
            ([], 1) => Ok(Some(Thing::Group(low))),
            ([], _) => Err(format!("Two groups are called “{name}”. The person can rename one.")),
            (ais, groups) => {
                let mut all: Vec<String> = ais.iter().map(|ai| People::told(ai)).collect();
                let mut write: Vec<String> = ais.iter().map(|ai| {
                    let written = self.people.written(ai, self.view);
                    // A group has the same name, so the AI needs its program or chat also when no other AI has it.
                    let which = if ai.program.is_empty() { &ai.chat } else { &ai.program };
                    if groups > 0 && written == ai.name && !which.is_empty() { format!("{written} ({which})") } else { written }
                }).collect();
                if groups > 0 {
                    all.push(format!("the group “{name}”"));
                    write.push(format!("{name} (group)"));
                }
                let all = all.join("; ");
                if write.iter().any(|one| one.to_lowercase() == low) || write.iter().collect::<HashSet<_>>().len() < write.len() {
                    return Err(format!("Two are called {name}: {all}. Nothing tells them apart: the person can rename one."));
                }
                Err(format!("Two are called {name}: {all}. Ask the person which, then write \"{}\".", write.join("\" or \"")))
            }
        }
    }

    fn nobody(&self, said: &str) -> String {
        let low = said.to_lowercase();
        if let Some(ai) = self.people.ais.iter().find(|ai| ai.name.to_lowercase() == low) {
            let (there, here) = (self.rooms.name(&ai.room), self.view.room.as_deref().map_or("all", |room| self.rooms.name(room)));
            return format!("{} is in {there}, not in {here}. Send room \"{there}\" or \"all\".", ai.name);
        }
        let closest = self.people.here_in(self.view).map(|ai| ai.name.as_str())
            .chain(self.groups.values().map(|group| group.1.as_str()))
            .max_by(|a, b| {
                let near = |name: &str| strsim::jaro_winkler(&name.to_lowercase(), &low);
                near(a).total_cmp(&near(b)).then_with(|| b.cmp(a))
            });
        match closest {
            Some(closest) => format!("Nobody here is called “{said}”. The closest name is {closest}."),
            None => format!("Nobody here is called “{said}”."),
        }
    }
}

/// The rows of a list by what they are to this tool.
struct Picture<'a> {
    rows: &'a [Value],
}

fn text<'a>(row: &'a Value, field: &str) -> &'a str {
    row[field].as_str().unwrap_or("")
}

fn is_group(row: &Value) -> bool {
    row["key"].is_null()
}

/// An AI's rows are known by key, a group's by id: an id can be given to a row only when it gets one.
fn mark(row: &Value) -> &str {
    if row["also"] == true { text(row, "id") } else { row["key"].as_str().unwrap_or_else(|| text(row, "id")) }
}

impl<'a> Picture<'a> {
    fn row(&self, id: &str) -> Option<&'a Value> {
        self.rows.iter().find(|row| row["id"] == id)
    }

    fn by_mark(&self, wanted: &str) -> Option<&'a Value> {
        self.rows.iter().find(|row| mark(row) == wanted)
    }

    fn groups(&self) -> impl Iterator<Item = &'a Value> {
        self.rows.iter().filter(|row| is_group(row))
    }

    fn inside(&self, id: &str) -> impl Iterator<Item = &'a Value> {
        let id = id.to_string();
        self.rows.iter().filter(move |row| row["parent"] == id.as_str())
    }
}

/// "Juno", "Juno and Colin", "Juno, Colin and Ann".
fn and(words: &[String]) -> String {
    match words {
        [] => String::new(),
        [one] => one.clone(),
        [rest @ .., last] => format!("{} and {last}", rest.join(", ")),
    }
}

fn some(names: &[String], noun: &str) -> String {
    if names.len() <= 3 {
        and(names)
    } else {
        format!("{} {noun}", names.len())
    }
}

/// What one call did, from how the list read before and after. `apart` are the groups it was asked to take apart.
fn sentence(before: &Picture, after: &Picture, apart: &HashSet<String>, names: &Names) -> Vec<String> {
    let called = |row: &Value| match row["key"].as_str() {
        Some(key) => names.called(key),
        None => format!("“{}”", text(row, "name")),
    };
    let mut parts = Vec::new();
    for (verb, is) in [("pinned", true), ("unpinned", false)] {
        let changed: Vec<String> = after.rows.iter()
            .filter(|row| row["pinned"] == is && before.by_mark(mark(row)).map_or(is, |was| was["pinned"] != is))
            .map(called).collect();
        if !changed.is_empty() {
            parts.push(format!("{verb} {}", some(&changed, "of them")));
        }
    }
    let mut moved: Vec<(String, String)> = Vec::new();
    let mut only_ais = true;
    let mut moved_keys = HashSet::new();
    let mut out: Vec<_> = before.rows.iter().filter(|row| !is_group(row) && after.row(text(row, "id")).is_none()
        && row["parent"].as_str().is_some_and(|id| !apart.contains(id))).map(called).collect();
    for row in after.rows {
        let was = before.row(text(row, "id"));
        let old = was.and_then(|was| was["parent"].as_str());
        let new = row["parent"].as_str();
        // What moved up because its group was taken apart is said by saying that.
        if old == new || old.is_some_and(|id| apart.contains(id)) {
            continue;
        }
        match new.and_then(|id| after.row(id)) {
            Some(group) => {
                only_ais &= !is_group(row);
                moved_keys.insert(text(row, "key"));
                moved.push((called(row), called(group)));
            }
            None if old.is_some() => out.push(called(row)),
            None => {}
        }
    }
    let targets: Vec<&String> = moved.iter().map(|(_, group)| group).collect::<std::collections::BTreeSet<_>>().into_iter().collect();
    if !moved.is_empty() {
        let who: Vec<String> = moved.iter().map(|(who, _)| who.clone()).collect();
        let noun = if only_ais { "AIs" } else { "of them" };
        parts.push(match targets.as_slice() {
            [one] => format!("put {} into {one}", some(&who, noun)),
            many if only_ais && moved_keys.len() == 1 => format!("put {} into {} groups", who[0], many.len()),
            many => format!("put {} {noun} into {} groups", if only_ais { moved_keys.len() } else { who.len() }, many.len()),
        });
    }
    if !out.is_empty() {
        parts.push(format!("took {} out of their group", some(&out, "of them")));
    }
    let empty: Vec<String> = after.groups().filter(|group| before.row(text(group, "id")).is_none() && !targets.contains(&&called(group))).map(called).collect();
    if !empty.is_empty() {
        parts.push(format!("made {}", some(&empty, "groups")));
    }
    let looks: Vec<String> = after.groups()
        .filter(|group| before.row(text(group, "id")).is_some_and(|was| was["colour"] != group["colour"] || was["icon"] != group["icon"]))
        .map(called).collect();
    if !looks.is_empty() {
        parts.push(format!("changed how {} looks", some(&looks, "groups")));
    }
    let words: Vec<String> = after.groups()
        .filter(|group| before.row(text(group, "id")).is_some_and(|was| was["says"] != group["says"] || was["place"] != group["place"]))
        .map(called).collect();
    if !words.is_empty() {
        parts.push(format!("changed what {} is for", some(&words, "groups")));
    }
    let is_closed = |group: &Value| group["closed"] == true;
    for (verb, is) in [("closed", true), ("opened", false)] {
        let changed: Vec<String> = after.groups()
            .filter(|group| is_closed(group) == is && before.row(text(group, "id")).map_or(is, |was| is_closed(was) != is))
            .map(called).collect();
        if !changed.is_empty() {
            parts.push(format!("{verb} {} to newcomers", some(&changed, "groups")));
        }
    }
    let gone = |asked: bool| -> Vec<String> {
        before.groups().filter(|group| after.row(text(group, "id")).is_none() && apart.contains(text(group, "id")) == asked).map(called).collect()
    };
    if !gone(true).is_empty() {
        parts.push(format!("took {} apart", some(&gone(true), "groups")));
    }
    if !gone(false).is_empty() {
        parts.push(format!("removed {}, which was left empty", some(&gone(false), "groups")));
    }
    // A new order is worth saying only for what didn't move for another reason.
    let stayed = |picture: &Picture, other: &Picture| -> Vec<String> {
        picture.rows.iter().filter(|row| other.by_mark(mark(row)).is_some_and(|there| there["parent"] == row["parent"] && there["pinned"] == row["pinned"]))
            .map(|row| mark(row).to_string()).collect()
    };
    if stayed(before, after) != stayed(after, before) {
        parts.push("changed the order".to_string());
    }
    parts
}

/// Does what was asked, in one step. Gives the groups it took apart.
fn arrange(step: &mut Step, wanted: &Wanted, names: &Names) -> Result<HashSet<String>, String> {
    let before = step.show();
    let before = Picture { rows: &before };
    // Every name first, so that all that is wrong is said at once and nothing is done.
    let mut wrong = Vec::new();
    let mut find = |said: &String| names.find(said).map_err(|why| wrong.push(why)).ok();
    let mut all = |said: &[String]| said.iter().filter_map(&mut find).collect::<Vec<Thing>>();
    let pin = all(&wanted.pin);
    let unpin = all(&wanted.unpin);
    let order = all(&wanted.order);
    let ungroup = all(&wanted.ungroup);
    let mut groups = Vec::new();
    let mut taken = HashSet::new();
    for group in &wanted.groups {
        let mut of = all(&group.of);
        let mut seen = HashSet::new();
        let into = group.into.as_ref().filter(|into| !into.is_empty()).map(|into| all(std::slice::from_ref(into)));
        let mut also = Vec::new();
        for (thing, said) in of.iter().zip(&group.of) {
            if !seen.insert(thing.clone()) { continue }
            if names.bare(said).ends_with(" (also here)") || !taken.insert(thing.clone()) {
                also.push(thing.clone());
            }
        }
        of.retain(|thing| seen.remove(thing));
        groups.push((group, of, into.and_then(|things| things.into_iter().next()), also, all(&group.remove), all(&group.also)));
    }
    for (group, ..) in &groups {
        if names.groups.get(&group.name.to_lowercase()).is_some_and(|there| there.0 > 1) {
            wrong.push(format!("Two groups are called “{}”. The person can rename one.", group.name));
        }
    }
    for thing in ungroup.iter().chain(groups.iter().filter_map(|group| group.2.as_ref())) {
        if let Thing::Ai(key) = thing {
            wrong.push(format!("{} is not a group.", names.called(key)));
        }
    }
    for (_, _, _, also, remove, add) in &groups {
        for thing in also.iter().chain(remove).chain(add) {
            if let Thing::Group(low) = thing {
                wrong.push(format!("{} is a group, so choose an AI instead.", names.groups[low].1));
            }
        }
    }
    if pin.iter().any(|thing| unpin.contains(thing)) {
        wrong.push("Something is in both pin and unpin.".to_string());
    }
    if !wrong.is_empty() {
        wrong.dedup();
        return Err(wrong.join(" "));
    }

    let mut ids: HashMap<String, String> = before.groups().map(|group| (text(group, "name").to_lowercase(), text(group, "id").to_string())).collect();
    let mut apart = HashSet::new();
    for thing in &ungroup {
        if let Thing::Group(low) = thing {
            if let Some(id) = ids.remove(low) {
                step.run("ungroup", &json!({ "row": id }))?;
                apart.insert(id);
            }
        }
    }
    for (group, ..) in &groups {
        let low = group.name.to_lowercase();
        match ids.get(&low).cloned() {
            Some(id) => {
                for (verb, value) in [("colour", &group.colour), ("icon", &group.icon), ("says", &group.says), ("place", &group.place)] {
                    if let Some(value) = value {
                        step.run(verb, &json!({ "row": id, verb: value }))?;
                    }
                }
            }
            None if !group.remove.is_empty() => return Err(format!("There is no group “{}”.", group.name)),
            None => {
                let made = step.run("add", &json!({ "name": group.name, "colour": group.colour, "icon": group.icon, "says": group.says, "place": group.place }))?.1;
                ids.extend(made.into_iter().next().map(|id| (low.clone(), id)));
            }
        }
        if let Some(closed) = group.closed {
            step.run("close", &json!({ "row": ids[&low], "closed": closed }))?;
        }
    }
    let handle = |thing: &Thing, ids: &HashMap<String, String>| match thing {
        Thing::Ai(key) => Ok(key.clone()),
        Thing::Group(low) => ids.get(low).cloned().ok_or_else(|| format!("The group “{low}” is taken apart in this call.")),
    };
    let handles = |things: &[Thing], ids: &HashMap<String, String>| things.iter().map(|thing| handle(thing, ids)).collect::<Result<Vec<_>, _>>();
    let group_id = |name: &str, ids: &HashMap<String, String>| ids.get(&name.to_lowercase()).cloned().ok_or_else(|| format!("There is no group “{name}”."));

    for (group, of, _, also, remove, _) in &groups {
        let id = group_id(&group.name, &ids)?;
        for key in handles(remove, &ids)? {
            let now = step.show();
            let mut places = now.iter().filter(|row| row["key"] == key);
            let several = places.clone().count() > 1;
            if let Some(row) = places.find(|row| row["parent"] == id) {
                step.run(if several { "remove" } else { "move" }, &json!({ "row": row["id"], "into": "" }))?;
            }
        }
        let extra = handles(also, &ids)?;
        if !extra.is_empty() {
            step.run("also", &json!({ "rows": extra, "into": id }))?;
        }
        if of.is_empty() { continue }
        let now = step.show();
        let now = Picture { rows: &now };
        let mut of = handles(of, &ids)?;
        for key in &mut of {
            if extra.contains(key) {
                if let Some(row) = now.inside(&id).find(|row| row["key"] == key.as_str()) { *key = mark(row).to_string(); }
            }
        }
        // Those it names come first; who is in it already stays below them.
        let first = now.inside(&id).find(|row| row["pinned"] == false && !of.iter().any(|one| one == mark(row)));
        match first {
            Some(first) => step.run("move", &json!({ "rows": of, "before": text(first, "id") }))?,
            None => step.run("move", &json!({ "rows": of, "into": id }))?,
        };
    }
    for (group, _, into, ..) in &groups {
        if group.into.is_none() {
            continue;
        }
        let id = group_id(&group.name, &ids)?;
        let parent = into.as_ref().map(|thing| handle(thing, &ids)).transpose()?;
        let now = step.show();
        let moves = Picture { rows: &now }.row(&id).is_some_and(|row| row["parent"].as_str() != parent.as_deref());
        if moves {
            step.run("move", &json!({ "rows": [id], "into": parent.unwrap_or_default() }))?;
        }
    }
    let order = handles(&order, &ids)?;
    if !order.is_empty() {
        let now = step.show();
        let named = |row: &Value| order.iter().any(|one| one == mark(row) || row["id"] == one.as_str());
        let first = now.iter().find(|row| row["depth"] == 0 && row["pinned"] == false && !named(row));
        match first {
            Some(first) => step.run("move", &json!({ "rows": order, "before": text(first, "id") }))?,
            None => step.run("move", &json!({ "rows": order, "into": "" }))?,
        };
    }
    // Explicit extra places come after moves, even when the AI started in that group.
    for (group, .., add) in &groups {
        if !add.is_empty() {
            step.run("also", &json!({ "rows": handles(add, &ids)?, "into": group_id(&group.name, &ids)? }))?;
        }
    }
    // A group that this call emptied goes.
    let named: HashSet<String> = groups.iter().map(|group| group.0.name.to_lowercase()).collect();
    loop {
        let now = step.show();
        let now = Picture { rows: &now };
        let emptied: Vec<String> = now.groups()
            .filter(|group| !named.contains(&text(group, "name").to_lowercase()))
            .filter(|group| before.inside(text(group, "id")).next().is_some() && now.inside(text(group, "id")).next().is_none())
            .map(|group| text(group, "id").to_string()).collect();
        if emptied.is_empty() {
            break;
        }
        step.run("remove", &json!({ "rows": emptied }))?;
    }
    // Moving a row takes its pin off; who was pinned stays so.
    let unpin = handles(&unpin, &ids)?;
    let now = step.show();
    let now = Picture { rows: &now };
    let lost: Vec<&str> = before.rows.iter().filter(|row| row["pinned"] == true)
        .filter_map(|row| now.by_mark(mark(row))).filter(|row| row["pinned"] == false).map(|row| text(row, "id"))
        .collect();
    let mut pinned: Vec<String> = lost.into_iter().map(String::from).collect();
    pinned.extend(handles(&pin, &ids)?);
    if !pinned.is_empty() {
        step.run("pin", &json!({ "rows": pinned }))?;
    }
    if !unpin.is_empty() {
        step.run("pin", &json!({ "rows": unpin, "pinned": false }))?;
    }
    Ok(apart)
}

/// The list as lines, the way the person sees it: top first, what is in a group under it. `present` are the AIs of this
/// view that are here.
fn lines(rows: &[Value], view: &View, people: &People, rooms: &Rooms, present: usize) -> String {
    let mut out = vec![match &view.room {
        Some(room) => format!("The AIs in {}, top first:", rooms.name(room)),
        None => "The AIs of all rooms, top first:".to_string(),
    }];
    let here: HashSet<&str> = people.here_in(view).map(|ai| ai.key.as_str()).collect();
    let shows = |row: &Value| is_group(row) || here.contains(text(row, "key"));
    let picture = Picture { rows };
    for row in rows {
        let depth = row["depth"].as_u64().unwrap_or(0) as usize;
        let mut after = Vec::new();
        let line = if is_group(row) {
            after.extend([row["colour"].as_str(), row["icon"].as_str()].into_iter().flatten().map(String::from));
            after.extend((row["pinned"] == true).then(|| "pinned".to_string()));
            after.extend((row["closed"] == true).then(|| "closed to newcomers".to_string()));
            let away = picture.inside(text(row, "id")).filter(|row| !shows(row)).count();
            let none = picture.inside(text(row, "id")).next().is_none();
            let rest = match away {
                0 if none => " empty".to_string(),
                0 => String::new(),
                1 => " and 1 that is not here now".to_string(),
                n => format!(" and {n} that are not here now"),
            };
            let looks = if after.is_empty() { String::new() } else { format!(" ({})", after.join(", ")) };
            let says = row["says"].as_str().map(|says| format!(", for “{says}”")).unwrap_or_default();
            format!("Group “{}”{looks}{says}:{rest}", text(row, "name"))
        } else if let Some(ai) = people.get(text(row, "key")).filter(|_| shows(row)) {
            after.extend((ai.key == people.me).then(|| "you".to_string()));
            after.extend((row["pinned"] == true).then(|| "pinned".to_string()));
            after.extend((row["also"] == true).then(|| "also here".to_string()));
            let marks: String = after.iter().map(|word| format!(" ({word})")).collect();
            let room = view.room.is_none().then(|| format!(", in {}", rooms.name(&ai.room))).unwrap_or_default();
            format!("{}{marks}{room}", people.written(ai, view))
        } else {
            continue;
        };
        out.push(format!("{}{line}", "  ".repeat(depth)));
    }
    if out.len() == 1 {
        out.push("Nobody is in it now.".to_string());
    }
    let nameless = present.saturating_sub(here.len());
    if nameless > 0 {
        out.push(format!("{nameless} more without a name yet."));
    }
    if rooms.all.len() > 1 {
        let names: Vec<&str> = rooms.all.iter().map(|room| room.1.as_str()).collect();
        out.push(format!("Rooms: {}. In use: {}. room \"all\" is all of them at once.", names.join(", "), rooms.name(&rooms.in_use)));
    }
    out.join("\n")
}

pub(crate) fn organize(state: &ServiceState, req: &Map<String, Value>, client: Option<&str>) -> Result<Value, ServiceError> {
    if state.is_kicked_request(client, req) {
        return Err(ServiceError::Forbidden(crate::hub_ops::KICKED_REFUSAL_ERROR.to_string()));
    }
    let refuse = ServiceError::BadRequest;
    let wanted = wanted(req).map_err(refuse)?;
    let rooms = Rooms::of(state);
    let mut view = rooms.view(wanted.room.as_deref()).map_err(refuse)?;
    let by = who(state, client, &Value::Null);
    let whose = whose(state, client);
    let actors = state.list_actors(None)["actors"].take();
    let present_now = there(&actors);
    let people = People::of(&present_now, &whose);

    let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
    let mut said = None;
    if wanted.undo {
        let lists = kept_up(state, &mut held, &view.list)?;
        let only = wanted.room.is_some().then_some(view.list.as_str());
        let Some(step) = lists.newest_by(&whose, only) else {
            return Ok(Value::String("There is nothing of yours to take back.".to_string()));
        };
        let changed = lists.undo(Some(step), None, &by).map_err(refuse)?;
        tell(state, &changed);
        tell(state, &lists.rekey(None, &same_ai(state)).map_err(refuse)?);
        // Show the list where it happened.
        let touched = changed.rows.iter().chain(&changed.gone).find_map(|row| rooms.view_of(row["list"].as_str()?));
        view = touched.filter(|_| wanted.room.is_none()).unwrap_or(view);
        said = Some(format!("{}.", changed.says));
    }
    let lists = kept_up(state, &mut held, &view.list)?;
    let same = same_ai(state);
    let present: Vec<String> = present_now.iter().filter(|there| view.room.as_deref().is_none_or(|room| there.row["room_id"] == room))
        .map(|there| there.key.clone()).collect();

    if wanted.changes() {
        let rows = lists.show(&view.list, &present, &same);
        let mut groups: HashMap<String, (usize, String)> = HashMap::new();
        for row in rows.iter().filter(|row| is_group(row) && !text(row, "name").is_empty()) {
            let group = groups.entry(text(row, "name").to_lowercase()).or_insert_with(|| (0, text(row, "name").to_string()));
            group.0 += 1;
        }
        for group in &wanted.groups {
            groups.entry(group.name.to_lowercase()).or_insert_with(|| (1, group.name.clone()));
        }
        let away = rows.iter().filter_map(|row| row["key"].as_str()).filter(|key| !present.iter().any(|here| here == key)).map(String::from).collect();
        let names = Names { state, people: &people, view: &view, rooms: &rooms, groups, away };
        let ask = Ask { list: &view.list, by: &by, whose: &whose, present: &present, same: &same, label: "AIs", room: view.room.as_deref() };
        let done = lists.together(&ask, |step| {
            let before = step.show();
            let apart = arrange(step, &wanted, &names)?;
            let after = step.show();
            let parts = sentence(&Picture { rows: &before }, &Picture { rows: &after }, &apart, &names);
            // Nothing a person would see: then nothing is written and there is no step.
            if parts.is_empty() {
                return Err(NO_CHANGE.to_string());
            }
            Ok((and(&parts), ()))
        });
        said = Some(match done {
            Ok((changed, ())) => {
                tell(state, &changed);
                format!("{}. undo: true takes it back.", changed.says)
            }
            Err(why) if why == NO_CHANGE => why,
            Err(why) => return Err(refuse(format!("Nothing changed. {why}"))),
        });
    }

    let rows = lists.show(&view.list, &present, &same);
    let list = lines(&rows, &view, &people, &rooms, present.len());
    Ok(Value::String(said.map_or_else(|| list.clone(), |said| format!("{said}\n\n{list}"))))
}

#[cfg(test)]
mod tests {
    use super::super::tests::{folder, peer, start};
    use crate::state::ServiceState;
    use serde_json::{json, Map, Value};

    /// An AI that connected under a name, in a chat of T3 Code.
    fn ai(state: &ServiceState, client: &str, name: &str) {
        let chat = json!({ "T3CODE_THREAD_ID": format!("thread-{client}"), "CLAUDE_CODE_SESSION_ID": format!("session-{client}") });
        state.register_present(client, json!({ "name": name, "kind": "claude-code", "where": chat }).as_object().unwrap()).unwrap();
    }

    fn four(state: &ServiceState) {
        for (n, name) in ["Juno", "Vupas", "Colin", "Ann"].iter().enumerate() {
            ai(state, &format!("mcp_{n}"), name);
        }
    }

    fn say(state: &ServiceState, client: &str, args: Value) -> Result<String, String> {
        crate::socket::dispatch_op(state, "organize", args.as_object().unwrap(), Some(client), None)
            .map(|said| said.as_str().unwrap().to_string())
            .map_err(|refused| refused.message().to_string())
    }

    /// The lines of the list, without the sentence above it and the rooms below.
    fn list(said: &str) -> Vec<&str> {
        said.lines().skip_while(|line| !line.ends_with("top first:")).skip(1).take_while(|line| !line.starts_with("Rooms: ")).collect()
    }

    fn steps(state: &ServiceState) -> usize {
        crate::socket::dispatch_op(state, "lists_show", &Map::new(), None, None).unwrap()["steps"].as_array().unwrap().len()
    }

    #[test]
    fn one_ai_in_two_groups_stays_one_ai() {
        let folder = folder("organize-one");
        let state = start(&folder);
        four(&state);
        let ask = |args| say(&state, "mcp_0", args).unwrap();
        let first = ask(json!({"groups":[{"name":"A","of":["Ann"]},{"name":"B","of":["Ann"]}]}));
        assert!(first.starts_with("Juno put Ann into 2 groups."), "{first}");
        let switched = ask(json!({"groups":[{"name":"A","also":["Ann"]},{"name":"B","of":["Ann"]}]}));
        assert_eq!(&list(&switched)[..4], ["Group “A”:","  Ann (also here)","Group “B”:","  Ann"]);
        let same = ask(json!({"groups":[{"name":"A","of":["Ann (also here)"]},{"name":"B","of":["Ann"]}]}));
        assert!(same.starts_with("Nothing changed"), "{same}");
        assert_eq!(steps(&state), 2);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn also_here_is_a_place_not_another_ai() {
        let folder = folder("organize-also");
        let state = start(&folder);
        four(&state);
        let ask = |args| say(&state, "mcp_0", args).unwrap();
        let groups = json!({"groups":[{"name":"Media","of":["Ann","Colin"]},{"name":"Ethös","of":["Vupas","Ann"]}]});
        let first = ask(groups.clone());
        assert_eq!(list(&first), ["Group “Media”:","  Ann","  Colin","Group “Ethös”:","  Vupas","  Ann (also here)","Juno (you)"]);
        assert!(ask(groups).starts_with("Nothing changed"));
        let more = ask(json!({"groups":[{"name":"Media","also":["Juno"]}]}));
        assert!(list(&more).contains(&"  Juno (you) (also here)"));
        let back = ask(json!({"groups":[{"name":"Media","of":["Ann","Colin","Juno (you) (also here)"]},
                                          {"name":"Ethös","of":["Vupas","Ann (also here)"]}]}));
        assert!(back.starts_with("Nothing changed"), "{back}");
        assert_eq!(steps(&state), 2);
        let less = ask(json!({"groups":[{"name":"Media","remove":["Ann"]}]}));
        assert_eq!(list(&less), ["Group “Media”:","  Colin","  Juno (you) (also here)","Group “Ethös”:","  Vupas","  Ann","Juno (you)"]);
        let less = ask(json!({"groups":[{"name":"Media","remove":["Juno"]}]}));
        assert_eq!(list(&less), ["Group “Media”:","  Colin","Group “Ethös”:","  Vupas","  Ann","Juno (you)"]);
        ask(json!({"undo":true}));
        assert_eq!(list(&ask(json!({"undo":true}))), list(&more));
        assert!(say(&state, "mcp_0", json!({"groups":[{"name":"Media","also":["Ethös"]}]})).is_err());
        assert_eq!(steps(&state), 2);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn organize_this_for_me_is_one_step_in_names_and_one_undo_takes_it_back() {
        let folder = folder("organize");
        let state = start(&folder);
        four(&state);
        let before = say(&state, "mcp_0", json!({})).unwrap();
        assert!(before.starts_with("The AIs in Main, top first:\n"), "{before}");
        assert_eq!(list(&before), ["Juno (you)", "Vupas", "Colin", "Ann"]);

        let ask = json!({ "pin": ["Vupas"], "groups": [{ "name": "Research", "of": ["Colin", "Ann"], "colour": "#f80" }] });
        let done = say(&state, "mcp_0", ask.clone()).unwrap();
        assert_eq!(done.lines().next(), Some("Juno pinned Vupas and put Colin and Ann into “Research”. undo: true takes it back."));
        assert_eq!(list(&done), ["Vupas (pinned)", "Group “Research” (#f80):", "  Colin", "  Ann", "Juno (you)"]);
        assert_eq!(steps(&state), 1);

        let again = say(&state, "mcp_0", ask).unwrap();
        assert!(again.starts_with("Nothing changed: it is already so."), "{again}");
        assert_eq!(steps(&state), 1);

        // Somebody else has nothing of theirs to take back.
        assert_eq!(say(&state, "mcp_1", json!({ "undo": true })).unwrap(), "There is nothing of yours to take back.");
        let top = say(&state, "mcp_0", json!({ "order": ["Juno"] })).unwrap();
        assert!(top.starts_with("Juno changed the order."), "{top}");
        assert_eq!(list(&top), ["Vupas (pinned)", "Juno (you)", "Group “Research” (#f80):", "  Colin", "  Ann"]);

        let out = say(&state, "mcp_0", json!({ "order": ["Colin", "Ann"] })).unwrap();
        assert!(out.starts_with("Juno took Colin and Ann out of their group and removed “Research”, which was left empty."), "{out}");
        assert_eq!(list(&out), ["Vupas (pinned)", "Colin", "Ann", "Juno (you)"]);

        for said in ["Juno undid: Juno took", "Juno undid: Juno changed the order", "Juno undid: Juno pinned Vupas"] {
            let undone = say(&state, "mcp_0", json!({ "undo": true })).unwrap();
            assert!(undone.starts_with(said), "{undone}");
        }
        assert_eq!(list(&say(&state, "mcp_0", json!({})).unwrap()), list(&before));
        assert_eq!(say(&state, "mcp_0", json!({ "undo": true })).unwrap(), "There is nothing of yours to take back.");
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_group_says_what_belongs_in_it() {
        let folder = folder("organize-says");
        let state = start(&folder);
        four(&state);
        let ask = |args| say(&state, "mcp_0", args).unwrap();
        let made = ask(json!({ "groups": [{ "name": "Films", "of": ["Ann"], "says": "Everything that moves", "place": "A film set with one lamp on" }] }));
        assert_eq!(list(&made)[..2], ["Group “Films”, for “Everything that moves”:", "  Ann"]);
        let changed = ask(json!({ "groups": [{ "name": "Films", "says": "Films and songs" }] }));
        assert!(changed.starts_with("Juno changed what “Films” is for."), "{changed}");
        assert_eq!(list(&changed)[0], "Group “Films”, for “Films and songs”:");
        assert_eq!(steps(&state), 2);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_group_is_closed_to_newcomers_and_opened_again() {
        let folder = folder("organize-closed");
        let state = start(&folder);
        four(&state);
        let ask = |args| say(&state, "mcp_0", args).unwrap();
        let made = ask(json!({ "groups": [{ "name": "Studio", "of": ["Ann"], "closed": true }] }));
        assert!(made.starts_with("Juno put Ann into “Studio” and closed “Studio” to newcomers."), "{made}");
        assert_eq!(list(&made)[0], "Group “Studio” (closed to newcomers):");
        assert!(ask(json!({ "groups": [{ "name": "Studio", "closed": true }] })).starts_with("Nothing changed"));
        let opened = ask(json!({ "groups": [{ "name": "Studio", "closed": false }] }));
        assert!(opened.starts_with("Juno opened “Studio” to newcomers."), "{opened}");
        assert_eq!(list(&opened)[0], "Group “Studio”:");
        assert_eq!(list(&ask(json!({ "undo": true })))[0], "Group “Studio” (closed to newcomers):");
        let refused = say(&state, "mcp_0", json!({ "groups": [{ "name": "Studio", "closed": "yes" }] })).unwrap_err();
        assert!(refused.contains("`closed` is true or false."), "{refused}");
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn groups_nest_change_and_come_apart_by_name() {
        let folder = folder("organize-groups");
        let state = start(&folder);
        four(&state);
        let made = say(&state, "mcp_0", json!({ "groups": [{ "name": "Deep", "of": ["Ann"], "into": "Work" }, { "name": "Work", "of": ["Colin", "Vupas"] }] })).unwrap();
        assert_eq!(list(&made), ["Group “Work”:", "  Colin", "  Vupas", "  Group “Deep”:", "    Ann", "Juno (you)"]);

        let changed = say(&state, "mcp_0", json!({ "groups": [{ "name": "work", "colour": "#000000", "of": ["Juno"] }] })).unwrap();
        assert_eq!(list(&changed), ["Group “Work” (#000000):", "  Juno (you)", "  Colin", "  Vupas", "  Group “Deep”:", "    Ann"]);

        let round = say(&state, "mcp_0", json!({ "pin": ["Juno"], "groups": [{ "name": "Work", "into": "Deep" }] })).unwrap_err();
        assert_eq!(round, "Nothing changed. A group can't go inside itself.");
        assert_eq!(steps(&state), 2);

        let apart = say(&state, "mcp_0", json!({ "ungroup": ["Work"] })).unwrap();
        assert!(apart.starts_with("Juno took “Work” apart. undo"), "{apart}");
        assert_eq!(list(&apart), ["Juno (you)", "Colin", "Vupas", "Group “Deep”:", "  Ann"]);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn a_wrong_name_changes_nothing_and_two_alike_are_asked_about() {
        let folder = folder("organize-names");
        let state = start(&folder);
        four(&state);
        let refused = say(&state, "mcp_0", json!({ "pin": ["Vupus"], "ungroup": ["Colin"] })).unwrap_err();
        assert_eq!(refused, "Nothing changed. Nobody here is called “Vupus”. The closest name is Vupas. Colin is not a group.");
        assert_eq!(steps(&state), 0);
        for (args, said) in [
            (json!({ "rename": "x" }), "xdive_organize has no `rename`."),
            (json!({ "groups": [{ "name": "A", "colour": "orange" }] }), "A colour is written like #ff8800."),
            (json!({ "undo": true, "pin": ["Ann"] }), "Send undo alone."),
            (json!({ "room": "Attic" }), "There is no room “Attic”."),
            (json!({ "groups": [{ "name": "A", "of": ["C"] }, { "name": "B", "of": ["C"] }, { "name": "C" }] }), "C is a group, so choose an AI instead."),
        ] {
            let refused = say(&state, "mcp_0", args.clone()).unwrap_err();
            assert!(refused.contains(said), "{args}: {refused}");
        }

        // A second Juno, in another program.
        state.register_present("mcp_9", json!({ "name": "Juno", "kind": "codex-mcp-client", "where": { "CODEX_SESSION_ID": "c9" } }).as_object().unwrap()).unwrap();
        state.touch_client("mcp_9", None, None);
        let which = say(&state, "mcp_1", json!({ "pin": ["Juno"] })).unwrap_err();
        assert!(which.contains("Two are called Juno: Juno, in T3 Code") && which.contains("\"Juno (Codex)\""), "{which}");
        let done = say(&state, "mcp_1", json!({ "pin": ["Juno (Codex)"] })).unwrap();
        assert!(done.starts_with("Vupas pinned Juno."), "{done}");
        assert_eq!(list(&done)[0], "Juno (Codex) (pinned)", "{done}");
        // What the list writes can be sent back as it is.
        say(&state, "mcp_1", json!({ "unpin": ["Juno (Codex) (pinned)"] })).unwrap();

        state.kick_actor(json!({ "actor_id": "mcp_2" }).as_object().unwrap());
        assert_eq!(say(&state, "mcp_2", json!({})).unwrap_err(), crate::hub_ops::KICKED_REFUSAL_ERROR);
        let _ = std::fs::remove_dir_all(folder);
    }

    #[test]
    fn each_room_has_its_own_and_it_is_all_there_after_a_restart() {
        let folder = folder("organize-rooms");
        let state = start(&folder);
        four(&state);
        state.create_or_activate_room(json!({ "id": "studio", "name": "Studio", "activate": false }).as_object().unwrap()).unwrap();
        peer(&state, "Dee", "studio");
        peer(&state, "Eli", "studio");

        let wrong = say(&state, "mcp_0", json!({ "pin": ["Dee"] })).unwrap_err();
        assert_eq!(wrong, "Nothing changed. Dee is in Studio, not in Main. Send room \"Studio\" or \"all\".");
        say(&state, "mcp_0", json!({ "room": "studio", "groups": [{ "name": "Writers", "of": ["Eli"] }] })).unwrap();
        say(&state, "mcp_0", json!({ "pin": ["Ann"] })).unwrap();
        say(&state, "mcp_0", json!({ "room": "all", "groups": [{ "name": "Mine", "of": ["Eli", "Juno"] }] })).unwrap();

        let views = |state: &ServiceState| -> Vec<String> {
            [json!({}), json!({ "room": "Studio" }), json!({ "room": "all" })].into_iter()
                .map(|room| list(&say(state, "mcp_0", room).unwrap()).join("|")).collect()
        };
        let seen = views(&state);
        assert_eq!(seen[0], "Ann (pinned)|Juno (you)|Vupas|Colin");
        assert_eq!(seen[1], "Group “Writers”:|  Eli|Dee");
        assert!(seen[2].starts_with("Group “Mine”:|  Eli, in Studio|  Juno (you), in Main|"), "{}", seen[2]);

        // One that isn't here keeps its place and can still be named.
        say(&state, "mcp_0", json!({ "groups": [{ "name": "Later", "of": ["Colin"] }] })).unwrap();
        state.kick_actor(json!({ "actor_id": "mcp_2" }).as_object().unwrap());
        let away = list(&say(&state, "mcp_0", json!({})).unwrap()).join("|");
        assert!(away.contains("Group “Later”: and 1 that is not here now"), "{away}");
        let pinned = say(&state, "mcp_0", json!({ "pin": ["Colin"] })).unwrap();
        assert!(pinned.starts_with("Juno pinned Colin."), "{pinned}");
        crate::socket::dispatch_op(&state, "unkick", json!({ "actor_id": "mcp_2" }).as_object().unwrap(), None, None).unwrap();
        ai(&state, "mcp_2", "Colin");
        let back = list(&say(&state, "mcp_0", json!({})).unwrap()).join("|");
        assert!(back.contains("Group “Later”:|  Colin (pinned)"), "{back}");
        let seen = views(&state);
        drop(state);

        let state = start(&folder);
        four(&state);
        assert_eq!(views(&state), seen);
        let _ = std::fs::remove_dir_all(folder);
    }
}
