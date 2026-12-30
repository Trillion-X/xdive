//! A chat that comes new goes into the group it belongs to by itself.
//!
//! A small model says which one, by what the groups say they are for (`says`) and what the chat is called. It is the model of
//! the company the chat talks to anyway (`ask` of its row in `agent-harnesses.json`): what a chat is about goes to nobody else.
//! The groups' names and what they say they are for go along with the question.
//! It asks nobody before the person said so (`SORTED_BY`): with `true` each company about its own chats, or the one program
//! they name about all. The chat itself hears nothing of it.
//!
//! What the person arranged stays. Only an AI without a place goes anywhere, and only into a group that was there before it
//! came and isn't closed. A helper goes where the AI that started it was, also into a closed one: it belongs to that AI.
//! The same question is asked once, also after a restart (`ANSWERED`), so nothing moves while somebody is arranging.

use super::{kept_up, opened, room_list, same_ai, tell, there, There, ALL, FILE};
use crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME;
use crate::state::ServiceState;
use crate::wake;
use keep_lists_of_rows::{Ask, Lists};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap};
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const EVERY: Duration = Duration::from_secs(2);
const PATIENCE: Duration = Duration::from_secs(60);
/// When no answer came: after the first time, and after each later one.
const AGAIN: [Duration; 2] = [Duration::from_secs(60), Duration::from_secs(600)];
const IN_ONE_QUESTION: usize = 20;
const TITLE_CHARS: usize = 200;
/// How long the chat that started a helper has to be away until it counts as gone.
const GONE: Duration = Duration::from_secs(90);
/// The questions that were answered, as hashes, the newest last. No title is in it.
const ANSWERED: &str = "lists-answered.json";
const ANSWERED_KEPT: usize = 2000;
/// The setting of this computer that lets new chats be sorted: `true`, or the one program that is asked about every new chat, by
/// its id or an alias. Without it, or with `false`, nobody is asked. Only the person sets it (`capabilities_set_preferences`).
pub(crate) const SORTED_BY: &str = "new_ais_are_sorted_by";

#[derive(Clone, Debug, PartialEq)]
struct Group {
    id: String,
    name: String,
    inside: Option<String>,
    says: String,
    made_ms: Option<i64>,
    closed: bool,
}

impl Group {
    fn called(&self) -> String {
        self.inside.as_ref().map_or_else(|| self.name.clone(), |parent| format!("{} (inside {parent})", self.name))
    }
}

/// An AI that has no place yet.
#[derive(Clone, Debug)]
struct New {
    list: String,
    key: String,
    title: String,
    program: String,
    provider: String,
    /// Who runs the model, when its program can be used with several (`only_for`).
    model_provider: String,
    /// The groups it can go into.
    groups: Vec<Group>,
}

/// An AI that goes into a group.
#[derive(Debug, PartialEq)]
struct Goes {
    list: String,
    key: String,
    group: String,
}

#[derive(Default)]
struct Memory {
    answered: Vec<String>,
    /// How often no answer came, and when to ask again.
    failed: HashMap<String, (usize, Instant)>,
    /// Since when the chat that started a helper is away.
    away: HashMap<(String, String), Instant>,
}

impl Memory {
    fn read(state: &ServiceState) -> Memory {
        let said = std::fs::read_to_string(state.data_dir_resolved().join(ANSWERED)).ok();
        Memory { answered: said.and_then(|said| serde_json::from_str(&said).ok()).unwrap_or_default(), ..Memory::default() }
    }

    fn is_due(&self, question: &String) -> bool {
        !self.answered.contains(question) && self.failed.get(question).is_none_or(|(_, again)| *again <= Instant::now())
    }

    fn was_answered(&mut self, state: &ServiceState, questions: Vec<String>) {
        self.failed.retain(|question, _| !questions.contains(question));
        self.answered.extend(questions);
        let old = self.answered.len().saturating_sub(ANSWERED_KEPT);
        self.answered.drain(..old);
        let written = serde_json::to_string(&self.answered).map(|all| std::fs::write(state.data_dir_resolved().join(ANSWERED), all));
        if !matches!(written, Ok(Ok(()))) {
            eprintln!("xdive-service: what was answered about new chats couldn't be saved.");
        }
    }

    fn has_failed(&mut self, question: String) {
        let times = self.failed.get(&question).map_or(0, |(times, _)| *times);
        self.failed.insert(question, (times + 1, Instant::now() + AGAIN[times.min(AGAIN.len() - 1)]));
    }
}

pub(crate) fn start(state: Arc<ServiceState>, shutdown: Arc<AtomicBool>) -> io::Result<JoinHandle<()>> {
    thread::Builder::new().name("xdive-ais-arrive".into()).spawn(move || {
        let mut memory = Memory::read(&state);
        while !shutdown.load(Ordering::Acquire) {
            thread::sleep(EVERY);
            if state.ws_subscriber_count() == 0 || !state.data_dir_resolved().join(FILE).exists() || !has_groups(&state) {
                continue;
            }
            let here = there(&state.list_actors(None)["actors"]);
            let came = |key: &str| state.identities().get_identity(key).map(|who| who.created_at_ms);
            round(&state, &here, &came, &ask, &mut memory);
        }
    })
}

fn is_of_ais(list: &str) -> bool {
    list == ALL || list.starts_with("ais-")
}

fn has_groups(state: &ServiceState) -> bool {
    let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
    opened(state, &mut held).is_ok_and(|open| {
        let of_ais = open.lists.lists().into_iter().filter_map(|list| list["id"].as_str().filter(|id| is_of_ais(id)).map(String::from));
        of_ais.into_iter().any(|id| open.lists.show(&id, &[], &|_| None).iter().any(|row| row["key"].is_null()))
    })
}

fn in_list<'a>(here: &'a [There], list: &'a str) -> impl Iterator<Item = &'a There> {
    here.iter().filter(move |there| list == ALL || there.row["room_id"].as_str().is_some_and(|room| room_list(room) == list))
}

fn keys(here: &[There], list: &str) -> Vec<String> {
    in_list(here, list).map(|there| there.key.clone()).collect()
}

/// A group's id holds the microsecond it was made in.
fn made_ms(id: &str) -> Option<i64> {
    i64::from_str_radix(id.strip_prefix('g')?.split('-').next()?, 16).ok().map(|micros| micros / 1000)
}

fn groups(rows: &[Value]) -> Vec<Group> {
    let text = |row: &Value, field: &str| row[field].as_str().unwrap_or("").to_string();
    let called = |id: &Value| rows.iter().find(|row| row["id"] == *id && row["key"].is_null()).map(|row| text(row, "name")).filter(|name| !name.is_empty());
    let mut all: Vec<Group> = rows.iter().filter(|row| row["key"].is_null() && row["name"].is_string()).map(|row| {
        let id = text(row, "id");
        Group { made_ms: made_ms(&id), name: text(row, "name"), inside: called(&row["parent"]), says: text(row, "says"), closed: row["closed"] == true, id }
    }).collect();
    // The same order however the person arranges them: a new order is no new question.
    all.sort_by(|a, b| a.id.cmp(&b.id));
    all
}

/// Who has no place in the lists yet: those that go where the chat that started them is, and those to ask about.
fn without_a_place(lists: &Lists, here: &[There], came: &dyn Fn(&str) -> Option<i64>, same: &dyn Fn(&str) -> Option<String>) -> (Vec<Goes>, Vec<New>) {
    let (mut goes, mut new) = (Vec::new(), Vec::new());
    for list in lists.lists().iter().filter_map(|list| list["id"].as_str()).filter(|id| is_of_ais(id)) {
        let present = keys(here, list);
        let rows = lists.show(list, &present, same);
        let groups = groups(&rows);
        if groups.is_empty() {
            continue;
        }
        let row_of = |key: &str| rows.iter().find(|row| row["key"] == key && row["also"] != true);
        for There { key, row } in in_list(here, list) {
            let is_also_somewhere = rows.iter().any(|row| row["key"] == key.as_str() && row["also"] == true);
            let has_a_place = is_also_somewhere || row_of(key).is_none_or(|row| row["order"].is_string() || row["pinned"] == true);
            // One that only helps for a moment is gone again before anybody looks for it.
            if has_a_place || row["ephemeral"] == true {
                continue;
            }
            if let Some(starter) = row["parent"].as_str().map(|starter| format!("ai:{starter}")) {
                // While its starter is here it stands with it.
                let group = row_of(&starter).filter(|_| !present.contains(&starter)).and_then(|row| row["parent"].as_str());
                if let Some(group) = group.filter(|id| groups.iter().any(|group| group.id == *id)) {
                    goes.push(Goes { list: list.to_string(), key: key.clone(), group: group.to_string() });
                }
                continue;
            }
            let title: String = row["session_title"].as_str().unwrap_or("").split_whitespace().collect::<Vec<_>>().join(" ").chars().take(TITLE_CHARS).collect();
            let Some(came) = came(key.trim_start_matches("ai:")).filter(|_| !title.is_empty()) else { continue };
            let groups: Vec<Group> = groups.iter().filter(|group| !group.closed && group.made_ms.is_none_or(|made| made < came)).cloned().collect();
            if !groups.is_empty() {
                let text = |field: &str| row[field].as_str().unwrap_or("").to_string();
                new.push(New { list: list.to_string(), key: key.clone(), title, program: text("program"), provider: text("provider"), model_provider: text("model_provider"), groups });
            }
        }
    }
    (goes, new)
}

fn in_words(groups: &[Group]) -> String {
    groups.iter().map(|group| {
        let says = if group.says.is_empty() { String::new() } else { format!(": {}", group.says) };
        format!("- {}{says}\n", group.called())
    }).collect()
}

fn question(groups: &str, titles: &[&str]) -> String {
    let titles: String = titles.iter().enumerate().map(|(n, title)| format!("{}. “{title}”\n", n + 1)).collect();
    format!(
        "A person keeps their AI chats in folders. Each folder says what belongs in it:\n{groups}\n\
         For each chat: in which folder would the person look for it? Decide each one on its own, by what it is about. \
         When none fits, \"none\".\n\n{titles}\n\
         Answer only with JSON: {{\"1\": \"Folder\", ...}}"
    )
}

/// The answers by number. Nothing when it isn't one.
fn answers(said: &str) -> Option<Value> {
    serde_json::from_str::<Value>(said.get(said.find('{')?..=said.rfind('}')?)?).ok().filter(Value::is_object)
}

/// The one group that is meant.
fn meant<'a>(said: &str, groups: &'a [Group]) -> Option<&'a Group> {
    let said = said.trim().to_lowercase();
    let only = |is: &dyn Fn(&Group) -> bool| {
        let mut found = groups.iter().filter(|group| is(group));
        found.next().filter(|_| found.next().is_none())
    };
    // It may write the whole line, sentence and all.
    let line = |group: &Group| format!("{}: {}", group.called(), group.says).to_lowercase();
    only(&|group| group.called().to_lowercase() == said || line(group) == said).or_else(|| only(&|group| group.name.to_lowercase() == said))
}

/// Who may be asked about new chats.
enum Sorts {
    Nobody,
    EachItsOwn,
    Only(String),
}

/// Whom the person lets sort new chats. None when the settings can't be read just now, while another program writes them:
/// they may name somebody, so nobody else is asked meanwhile.
fn who_sorts(state: &ServiceState) -> Option<Sorts> {
    let settings = match std::fs::read_to_string(state.data_dir_resolved().join(DEFAULT_CAPABILITIES_SETTINGS_FILENAME)) {
        Ok(settings) => serde_json::from_str::<Value>(&settings).ok()?,
        Err(problem) if problem.kind() == io::ErrorKind::NotFound => Value::Null,
        Err(_) => return None,
    };
    match &settings[SORTED_BY] {
        Value::Null | Value::Bool(false) => Some(Sorts::Nobody),
        Value::Bool(true) => Some(Sorts::EachItsOwn),
        named => named.as_str().map(|named| if named.trim().is_empty() { Sorts::Nobody } else { Sorts::Only(named.trim().to_string()) }),
    }
}

/// The row whose model is asked about a chat: the one the person named, and then never another. Without one, its own
/// program's, or another one of the same company. Nobody's, when that program can talk to several companies and it isn't
/// known that this chat talks to the one that would be asked.
fn who_answers<'a>(programs: &'a [Value], named: &str, New { program, provider, model_provider, .. }: &New) -> Option<&'a Value> {
    if !named.is_empty() {
        let row = programs.iter().find(|row| row["id"] == named)
            .or_else(|| programs.iter().find(|row| row["aliases"].as_array().is_some_and(|all| all.iter().any(|alias| alias == named))));
        return row.filter(|row| row["ask"]["cmd"].is_array());
    }
    let can = |row: &&Value| {
        row["ask"]["cmd"].is_array() && row["ask"]["only_for"].as_array().is_none_or(|only| only.iter().any(|one| one == model_provider.as_str()))
    };
    programs.iter().filter(can).find(|row| row["id"] == program.as_str())
        .or_else(|| programs.iter().filter(can).find(|row| !provider.is_empty() && row["provider"] == provider.as_str()))
}

fn ask(program: &Value, question: &str) -> Result<String, String> {
    let (rules, _) = wake::load_runtime_rules_and_catalog(None);
    let path = wake::search_path(None, &rules);
    let mut argv = wake::string_list(program["ask"].get("cmd"), false);
    let name = argv.first().cloned().unwrap_or_default();
    argv[0] = wake::which_program(&name, &path, None).ok_or_else(|| format!("{name} isn't on this computer."))?;
    // In a folder of nobody's project, so that no project's instructions come along.
    let done = wake::run_subprocess_once(&argv, Some(question), PATIENCE, Some(&path), Some(&std::env::temp_dir()));
    match done.why_not(&[0], &rules) {
        Some(why) => Err(why),
        None => done.answer(&program["ask"]).ok_or_else(|| "It answered nothing.".to_string()),
    }
}

/// Looks once who came, asks where they belong, and lets them in.
fn round(state: &ServiceState, here: &[There], came: &dyn Fn(&str) -> Option<i64>, ask: &dyn Fn(&Value, &str) -> Result<String, String>, memory: &mut Memory) {
    let (goes, new) = {
        let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
        let Ok(open) = opened(state, &mut held) else { return };
        without_a_place(&open.lists, here, came, &same_ai(state))
    };
    // A chat that comes back after a moment never left, and its helpers stay with it.
    memory.away.retain(|(list, key), _| goes.iter().any(|goes| goes.list == *list && goes.key == *key));
    let goes: Vec<Goes> = goes.into_iter().filter(|goes| {
        memory.away.entry((goes.list.clone(), goes.key.clone())).or_insert_with(Instant::now).elapsed() >= GONE
    }).collect();
    let_in(state, here, &goes);

    let asks = |new: &New| crate::state::sha256_hex(format!("{}\n{}\n{}\n{}", new.list, new.key, new.title, in_words(&new.groups)).as_bytes());
    let due: Vec<New> = new.into_iter().filter(|new| memory.is_due(&asks(new))).collect();
    if due.is_empty() {
        return;
    }
    let named = match who_sorts(state) {
        Some(Sorts::Nobody) => return,
        Some(Sorts::EachItsOwn) => String::new(),
        Some(Sorts::Only(named)) => named,
        None => return due.iter().for_each(|new| memory.has_failed(asks(new))),
    };
    let (_, programs) = wake::load_runtime_rules_and_catalog(None);
    let mut questions: BTreeMap<(String, String, String), (&Value, Vec<New>)> = BTreeMap::new();
    for new in due {
        let Some(program) = who_answers(&programs, &named, &new) else {
            if !named.is_empty() {
                eprintln!("xdive-service: “{named}” is set to sort new chats, but it can't be asked. Nobody else is.");
            }
            // Its program may still write down who it talks to.
            memory.has_failed(asks(&new));
            continue;
        };
        let which = (new.list.clone(), program["id"].as_str().unwrap_or("").to_string(), in_words(&new.groups));
        questions.entry(which).or_insert_with(|| (program, Vec::new())).1.push(new);
    }
    for ((list, _, groups), (program, all)) in questions {
        for some in all.chunks(IN_ONE_QUESTION) {
            let titles: Vec<&str> = some.iter().map(|new| new.title.as_str()).collect();
            // The lists are free meanwhile: whoever got a place by then keeps it.
            let said = ask(program, &question(&groups, &titles)).and_then(|said| answers(&said).ok_or_else(|| "It didn't answer the question.".to_string()));
            if let Err(why) = &said {
                eprintln!("xdive-service: {} didn't say where {} new belong: {why}", program["name"].as_str().unwrap_or("The model"), some.len());
            }
            let asked: Vec<String> = some.iter().map(asks).collect();
            if said.is_err() {
                asked.into_iter().for_each(|question| memory.has_failed(question));
            } else {
                memory.was_answered(state, asked);
            }
            let Ok(said) = said else { continue };
            let goes: Vec<Goes> = some.iter().enumerate().filter_map(|(n, new)| {
                let group = meant(said[(n + 1).to_string()].as_str()?, &new.groups)?;
                // The person may have closed it while the model thought.
                (!is_closed(state, &list, &group.id)).then(|| Goes { list: list.clone(), key: new.key.clone(), group: group.id.clone() })
            }).collect();
            let_in(state, here, &goes);
        }
    }
}

fn is_closed(state: &ServiceState, list: &str, group: &str) -> bool {
    let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
    opened(state, &mut held).is_ok_and(|open| open.lists.show(list, &[], &|_| None).iter().any(|row| row["id"] == group && row["closed"] == true))
}

fn let_in(state: &ServiceState, here: &[There], goes: &[Goes]) {
    if goes.is_empty() {
        return;
    }
    let mut held = state.lists.lock().unwrap_or_else(|e| e.into_inner());
    let same = same_ai(state);
    for Goes { list, key, group } in goes {
        let present = keys(here, list);
        let ask = Ask { list, by: "", whose: "", present: &present, same: &same, label: "AIs", room: None };
        match kept_up(state, &mut held, list).and_then(|lists| lists.arrive(key, group, &ask).map_err(crate::state::ServiceError::Internal)) {
            Ok(changed) => tell(state, &changed),
            Err(problem) => eprintln!("xdive-service: {key} didn't get into its group: {}", problem.message()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::tests::{folder, start};
    use super::*;
    use serde_json::json;
    use std::cell::RefCell;

    const NOW: i64 = i64::MAX;

    fn chat(key: &str, title: &str) -> Value {
        json!({ "id": key, "canonical_key": key, "room_id": "main", "session_title": title, "program": "claude-code", "provider": "claude" })
    }

    fn call(state: &ServiceState, op: &str, args: Value) -> Value {
        crate::socket::dispatch_op(state, op, args.as_object().unwrap(), None, None).unwrap_or_else(|e| panic!("{op}: {}", e.message()))
    }

    /// Two groups, one inside the other, and what is in them.
    struct World {
        state: ServiceState,
        folder: std::path::PathBuf,
        here: Vec<There>,
        memory: Memory,
        asked: RefCell<Vec<(String, String)>>,
    }

    impl World {
        fn new(name: &str) -> World {
            let folder = folder(name);
            let state = start(&folder);
            let films = call(&state, "lists_add", json!({ "name": "Films", "says": "Everything that moves" }))["made"][0].clone();
            call(&state, "lists_add", json!({ "rows": [{ "name": "Live" }], "into": films }));
            let world = World { state, folder, here: Vec::new(), memory: Memory::default(), asked: RefCell::default() };
            world.sorted_by(json!(true));
            world
        }

        fn sorted_by(&self, who: Value) {
            call(&self.state, "capabilities_set_preferences", json!({ (SORTED_BY): who }));
        }

        fn come(&mut self, rows: &[Value]) {
            self.here = there(&json!(rows));
        }

        fn round(&mut self, came: i64, answer: Result<&str, &str>) {
            let ask = |program: &Value, question: &str| {
                self.asked.borrow_mut().push((program["id"].as_str().unwrap().to_string(), question.to_string()));
                answer.map(String::from).map_err(String::from)
            };
            round(&self.state, &self.here, &|_| Some(came), &ask, &mut self.memory);
        }

        fn asked(&self) -> usize {
            self.asked.borrow().len()
        }

        fn close(&self, group: &str, closed: bool) -> Value {
            let rows = call(&self.state, "lists_show", json!({}))["rows"].take();
            let id = &rows.as_array().unwrap().iter().find(|row| row["name"] == group).unwrap()["id"];
            call(&self.state, "lists_close", json!({ "row": id, "closed": closed }))
        }

        /// Each chat with the group it is in.
        fn places(&self) -> Vec<String> {
            let present = keys(&self.here, "ais-main");
            let rows = call(&self.state, "lists_show", json!({ "present": present }))["rows"].take();
            let rows = rows.as_array().unwrap();
            let name = |id: &Value| rows.iter().find(|row| row["id"] == *id).and_then(|row| row["name"].as_str()).unwrap_or("-").to_string();
            rows.iter().filter_map(|row| Some(format!("{} {}", row["key"].as_str()?.trim_start_matches("ai:"), name(&row["parent"])))).collect()
        }
    }

    impl Drop for World {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.folder);
        }
    }

    #[test]
    fn a_new_chat_goes_where_it_belongs_and_is_asked_about_once() {
        let mut world = World::new("arrive-new");
        world.come(&[chat("a", "Cut the\ntrailer"), chat("b", "Taxes"), chat("c", "Tonight's stream")]);
        let steps = call(&world.state, "lists_show", json!({}))["steps"].clone();
        let (_, heard) = world.state.subscribe_ws();
        world.round(NOW, Ok("Sure:\n```json\n{\"1\": \"films\", \"2\": \"none\", \"3\": \"Live (inside Films)\"}\n```"));
        assert_eq!(world.places(), ["a Films", "c Live", "b -"]);
        let (program, question) = world.asked.borrow()[0].clone();
        assert_eq!(program, "claude-code");
        assert!(question.contains("- Films: Everything that moves\n- Live (inside Films)\n"), "{question}");
        assert!(question.contains("1. “Cut the trailer”\n2. “Taxes”\n3. “Tonight's stream”\n"), "{question}");
        // The screens hear it, and it is nobody's step.
        assert_eq!(heard.try_iter().filter(|m| m.contains(super::super::CHANGED)).count(), 2);
        assert_eq!(call(&world.state, "lists_show", json!({}))["steps"], steps);
        // The one that fits nowhere is asked about again only when its title or the groups change.
        world.round(NOW, Ok("{}"));
        assert_eq!(world.asked(), 1);
        world.come(&[chat("a", "Cut the trailer"), chat("b", "A film about taxes"), chat("c", "Tonight's stream")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!((world.asked(), world.places()), (2, vec!["b Films".to_string(), "a Films".into(), "c Live".into()]));
    }

    #[test]
    fn what_the_person_arranged_stays() {
        let mut world = World::new("arrive-stays");
        world.come(&[chat("old", "A film")]);
        // It was here before the groups were.
        world.round(1, Ok("{\"1\": \"Films\"}"));
        assert_eq!((world.asked(), world.places()), (0, vec!["old -".to_string()]));
        // Put outside every group, or pinned, by hand.
        world.come(&[chat("out", "A film"), chat("pin", "A film")]);
        let present = json!(["ai:out", "ai:pin"]);
        call(&world.state, "lists_add", json!({ "rows": ["ai:out"], "into": "", "present": present }));
        call(&world.state, "lists_pin", json!({ "rows": ["ai:pin"], "present": present }));
        world.round(NOW, Ok("{\"1\": \"Films\", \"2\": \"Films\"}"));
        assert_eq!(world.asked(), 0);
        // A name that two groups have, and one that none has.
        let groups = |names: [&str; 2]| names.map(|name| Group { id: name.into(), name: name.into(), inside: None, says: String::new(), made_ms: None, closed: false });
        assert_eq!(meant("Films", &groups(["Films", "films"])), None);
        assert_eq!(meant("Books", &groups(["Films", "Live"])), None);
        assert_eq!(meant(" live ", &groups(["Films", "Live"])).map(|group| group.id.as_str()), Some("Live"));
        let says = [Group { says: "Food".into(), ..groups(["Kitchen", ""])[0].clone() }];
        assert!(meant("Kitchen: Food", &says).is_some());
    }

    #[test]
    fn the_same_is_not_asked_again_after_a_restart_an_undo_or_a_new_order() {
        let mut world = World::new("arrive-once");
        let taxes = [chat("b", "Taxes")];
        world.come(&taxes);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        world.memory = Memory::read(&world.state);
        world.come(&[]);
        world.round(NOW, Err("never asked"));
        world.come(&taxes);
        let books = call(&world.state, "lists_group", json!({ "rows": ["ai:b"], "name": "Mine", "present": ["ai:b"] }));
        call(&world.state, "lists_undo", json!({ "step": books["step"] }));
        let shown = call(&world.state, "lists_show", json!({}))["rows"].take();
        let films = shown.as_array().unwrap().iter().find(|row| row["name"] == "Films").unwrap()["id"].clone();
        let live = shown.as_array().unwrap().iter().find(|row| row["name"] == "Live").unwrap()["id"].clone();
        assert!(films.as_str() < live.as_str());
        call(&world.state, "lists_pin", json!({ "rows": [films] }));
        world.round(NOW, Err("never asked"));
        assert_eq!((world.asked(), world.places()), (1, vec!["b -".to_string()]));
        let kept = std::fs::read_to_string(world.state.data_dir_resolved().join(ANSWERED)).unwrap();
        assert!(!kept.contains("Taxes"), "{kept}");
    }

    #[test]
    fn a_helper_goes_where_its_starter_was() {
        let mut world = World::new("arrive-helper");
        let helper = json!({ "id": "h", "canonical_key": "h", "room_id": "main", "session_title": "Look for faults", "parent": "a", "provider": "openai" });
        let passing = json!({ "id": "p", "canonical_key": "p", "room_id": "main", "session_title": "Read a file", "ephemeral": true, "provider": "claude" });
        world.come(&[chat("a", "Cut the trailer")]);
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        world.come(&[chat("a", "Cut the trailer"), helper.clone(), passing.clone()]);
        world.round(NOW, Err("never asked"));
        assert_eq!(world.places(), ["a Films", "h -", "p -"]);
        // Its starter is only away for a moment, then for good.
        world.come(&[helper, passing]);
        world.round(NOW, Err("never asked"));
        assert_eq!(world.places(), ["a Films", "h -", "p -"]);
        for since in world.memory.away.values_mut() {
            *since = Instant::now().checked_sub(GONE).unwrap();
        }
        world.round(NOW, Err("never asked"));
        assert_eq!((world.asked(), world.places()), (1, vec!["h Films".to_string(), "a Films".into(), "p -".into()]));
    }

    #[test]
    fn a_closed_group_is_not_offered_and_only_a_helper_still_goes_in() {
        let mut world = World::new("arrive-closed");
        let films = Ok("{\"1\": \"Films\"}");
        world.come(&[chat("a", "Cut the trailer")]);
        world.round(NOW, films);
        let closed = world.close("Films", true);
        assert!(closed["says"].as_str().unwrap().ends_with("closed “Films” to newcomers"), "{closed}");
        assert!(call(&world.state, "lists_show", json!({}))["rows"].as_array().unwrap().iter().any(|row| row["name"] == "Films" && row["closed"] == true));
        world.come(&[chat("a", "Cut the trailer"), chat("b", "A film")]);
        world.round(NOW, films);
        assert_eq!((world.asked(), world.places()), (2, vec!["a Films".to_string(), "b -".into()]));
        let question = world.asked.borrow()[1].1.clone();
        assert!(question.contains("- Live (inside Films)\n") && !question.contains("- Films"), "{question}");
        // With all of them closed there is nothing to ask.
        world.close("Live", true);
        world.come(&[chat("b", "Another film")]);
        world.round(NOW, films);
        assert_eq!(world.asked(), 2);
        // A helper belongs to the AI that started it.
        let helper = json!({ "id": "h", "canonical_key": "h", "room_id": "main", "session_title": "Look for faults", "parent": "a", "provider": "claude" });
        world.come(&[helper, chat("b", "Another film")]);
        world.round(NOW, films);
        for since in world.memory.away.values_mut() {
            *since = Instant::now().checked_sub(GONE).unwrap();
        }
        world.round(NOW, films);
        assert_eq!((world.asked(), world.places()), (2, vec!["h Films".to_string(), "a Films".into(), "b -".into()]));
        // Opening one asks again, and only once.
        world.close("Films", false);
        world.round(NOW, Ok("{\"1\": \"none\"}"));
        world.close("Films", true);
        world.round(NOW, films);
        world.close("Films", false);
        world.round(NOW, films);
        assert_eq!(world.asked(), 3);
    }

    #[test]
    fn a_group_that_is_closed_while_the_model_thinks_stays_closed() {
        let mut world = World::new("arrive-closing");
        world.come(&[chat("a", "Cut the trailer")]);
        let ask = |_: &Value, _: &str| {
            world.close("Films", true);
            Ok("{\"1\": \"Films\"}".to_string())
        };
        let mut memory = Memory::default();
        round(&world.state, &world.here, &|_| Some(NOW), &ask, &mut memory);
        assert_eq!(world.places(), ["a -"]);
    }

    #[test]
    fn the_program_the_person_named_is_asked_about_every_chat_and_no_other_one_ever_is() {
        let mut world = World::new("arrive-named");
        let settings = world.state.data_dir_resolved().join(DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        std::fs::write(&settings, "{\"somebody_elses\": 1}").unwrap();
        let name = |world: &World, named: &str| drop(call(&world.state, "capabilities_set_preferences", json!({ (SORTED_BY): named })));
        let of_others = |title: &str| {
            let mut all = [chat("c", title), chat("d", title)];
            (all[0]["program"], all[0]["provider"], all[0]["model_provider"]) = (json!("codex"), json!("openai"), json!("openai"));
            (all[1]["program"], all[1]["provider"]) = (json!("cursor"), json!("cursor"));
            all
        };
        let who = |world: &World| world.asked.borrow().iter().map(|(program, _)| program.clone()).collect::<Vec<_>>();
        name(&world, "claude");
        world.come(&of_others("A film"));
        world.round(NOW, Ok("{\"1\": \"Films\", \"2\": \"none\"}"));
        assert_eq!((who(&world), world.places()), (vec!["claude-code".to_string()], vec!["c Films".to_string(), "d -".into()]));
        assert!(std::fs::read_to_string(&settings).unwrap().contains("somebody_elses"));
        // It doesn't answer, it has no `ask`, there is no such program, or the settings are just being written.
        world = World::new("arrive-named-2");
        let settings = world.state.data_dir_resolved().join(DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        name(&world, "claude-code");
        world.come(&of_others("A film"));
        world.round(NOW, Err("Not signed in"));
        assert_eq!(who(&world), ["claude-code"]);
        for (n, named) in ["cursor", "nobody-we-know"].iter().enumerate() {
            name(&world, named);
            world.come(&of_others(&format!("Film {n}")));
            world.round(NOW, Ok("{\"1\": \"Films\"}"));
        }
        std::fs::write(&settings, "{\"new_ais").unwrap();
        world.come(&of_others("Half a film"));
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!((world.asked(), world.places()), (1, vec!["c -".to_string(), "d -".into()]));
        // Nobody named: each company is asked about its own.
        std::fs::write(&settings, "{\"new_ais_are_sorted_by\": true}").unwrap();
        world.come(&of_others("A whole film"));
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!((who(&world), world.places()), (vec!["claude-code".to_string(), "codex".into()], vec!["c Films".to_string(), "d -".into()]));
    }

    #[test]
    fn nobody_is_asked_before_the_person_said_so() {
        let mut world = World::new("arrive-off");
        world.come(&[chat("a", "Cut the trailer")]);
        for off in [Value::Null, json!(false), json!("")] {
            world.sorted_by(off);
            world.round(NOW, Ok("{\"1\": \"Films\"}"));
            assert_eq!((world.asked(), world.memory.failed.len(), world.places()), (0, 0, vec!["a -".to_string()]));
        }
        world.sorted_by(json!(true));
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!((world.asked(), world.places()), (1, vec!["a Films".to_string()]));
    }

    #[test]
    fn no_ai_chooses_who_reads_the_titles() {
        let world = World::new("arrive-who-sets");
        let set = |client: Option<&str>, asked: Value| crate::socket::dispatch_op(&world.state, "capabilities_set_preferences", asked.as_object().unwrap(), client, None);
        assert!(matches!(set(Some("mcp_rust_1"), json!({ (SORTED_BY): "codex" })), Err(crate::state::ServiceError::Forbidden(_))));
        assert!(matches!(who_sorts(&world.state), Some(Sorts::EachItsOwn)));
        assert!(set(Some("mcp_rust_1"), json!({ "remember_quiet_turns": true })).is_ok());
        assert!(set(None, json!({ (SORTED_BY): "codex" })).is_ok());
        assert!(matches!(who_sorts(&world.state), Some(Sorts::Only(named)) if named == "codex"));
    }

    #[test]
    fn without_an_answer_it_waits_and_asks_again() {
        let mut world = World::new("arrive-fails");
        world.come(&[chat("a", "Cut the trailer")]);
        for answer in [Err("Not signed in"), Ok("I can't tell")] {
            world.round(NOW, answer);
            world.round(NOW, answer);
            let (_, again) = world.memory.failed.values_mut().next().unwrap();
            assert!(*again > Instant::now());
            *again = Instant::now();
        }
        assert_eq!((world.asked(), world.places()), (2, vec!["a -".to_string()]));
        world.round(NOW, Ok("{\"1\": \"Films\"}"));
        assert_eq!(world.places(), ["a Films"]);
    }

    #[test]
    fn only_the_company_a_chat_talks_to_is_asked() {
        let (_, programs) = wake::load_runtime_rules_and_catalog(None);
        let who = |program: &str, provider: &str, model_provider: &str| {
            let text = String::from;
            let new = New { list: text(""), key: text(""), title: text(""), program: text(program), provider: text(provider), model_provider: text(model_provider), groups: Vec::new() };
            who_answers(&programs, "", &new).map(|row| row["id"].as_str().unwrap().to_string())
        };
        assert_eq!(who("codex", "openai", "openai").as_deref(), Some("codex"));
        assert_eq!(who("claude-desktop", "claude", "").as_deref(), Some("claude-code"));
        // Codex can talk to others, and may not have said yet to whom.
        assert_eq!((who("codex", "openai", "somebody-else"), who("codex", "openai", "")), (None, None));
        assert_eq!((who("cursor", "cursor", ""), who("", "", "")), (None, None));
    }

    #[test]
    fn a_groups_id_says_when_it_was_made() {
        assert_eq!(made_ms(&format!("g{:x}-0", 1_700_000_000_123_456_i64)), Some(1_700_000_000_123));
        assert_eq!((made_ms("films"), made_ms("g-1"), made_ms("")), (None, None, None));
    }
}
