//! What happens, as events. Which message is which event is written in `what-happens.json`; here it is only read.

use crate::state::ServiceState;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

/// An AI that is missing from the list for this long is gone. Its program can be slow to write down that it works.
const GONE_MS: i64 = 60_000;
/// A name a friend may see is one or two short words.
const NAME_LETTERS: usize = 24;

pub fn file() -> &'static Value {
    static FILE: OnceLock<Value> = OnceLock::new();
    FILE.get_or_init(|| serde_json::from_str(include_str!("../../read-data/what-happens.json")).expect("what-happens.json"))
}

/// The rows of `what-happens.json`: for each message, the events it can be.
fn table() -> &'static HashMap<String, Vec<Value>> {
    static TABLE: OnceLock<HashMap<String, Vec<Value>>> = OnceLock::new();
    TABLE.get_or_init(|| {
        file()["rows"].as_object().into_iter().flatten().map(|(kind, rules)| (kind.clone(), rules.as_array().cloned().unwrap_or_default())).collect()
    })
}

/// Every word a rule can tell. A rule with `compare` has one for each change.
fn words(rule: &Value) -> impl Iterator<Item = &str> {
    let compared = rule.get("compare").map(|_| ["working", "step", "finished", "failed", "needs-you"].iter().filter_map(move |name| rule[*name].as_str()));
    [&rule["on"], &rule["long"]["on"]].into_iter().filter_map(Value::as_str).chain(compared.into_iter().flatten())
}

fn listed(list: &str) -> impl Iterator<Item = &'static str> {
    file()[list].as_array().into_iter().flatten().filter_map(Value::as_str)
}

/// The words the app listens for only while a moment waits for them.
pub fn for_the_app(awaited: &HashSet<String>) -> Vec<&'static str> {
    listed("app").filter(|word| awaited.contains(*word)).collect()
}

/// The events that nothing on this computer says by itself: those somebody can tell, and those that wait for a part of xDive.
/// `events`: the table of the tool.
pub fn not_by_themselves(events: &Map<String, Value>) -> Map<String, Value> {
    let said: HashSet<&str> = table().values().flatten().flat_map(words).chain(listed("sends")).collect();
    let quiet = events.iter().filter(|(on, event)| event["inside"] != true && !said.contains(on.as_str()));
    quiet.map(|(on, event)| {
        let mut event = event.clone();
        if listed("told").any(|word| word == on) {
            event["told"] = json!(true);
            event.as_object_mut().map(|event| event.remove("waits"));
        } else if event["waits"].is_null() {
            event["waits"] = json!("the part of xDive that says it");
        }
        (on.clone(), event)
    }).collect()
}

/// The pictures of right now that nothing here gives yet. `lives`: the table of the tool.
pub fn not_shown(lives: &Map<String, Value>) -> Map<String, Value> {
    let missing = lives.iter().filter(|(name, _)| !listed("shows").any(|shown| shown == name.as_str()));
    missing.map(|(name, live)| {
        let mut live = live.clone();
        live["waits"] = json!("the part of xDive that gives it");
        (name.clone(), live)
    }).collect()
}

/// Does anybody wait for an event that this message can bring?
pub fn is_awaited(kind: &str, awaited: &HashSet<String>) -> bool {
    table().get(kind).into_iter().flatten().flat_map(words).any(|word| awaited.contains(word))
}

/// What a message brings: events whose names are still ids, and a list to compare with the last one.
pub enum Brings {
    Event { event: Map<String, Value>, own: bool },
    List(&'static Value, Value),
}

pub fn read(message: &Value) -> Vec<Brings> {
    let rules = message["type"].as_str().and_then(|kind| table().get(kind));
    rules.into_iter().flatten().filter_map(|rule| {
        if let Some(path) = rule["compare"].as_str() {
            return Some(Brings::List(rule, at(message, path).clone()));
        }
        let fits = |(path, want): (&String, &Value)| {
            let is = at(message, path);
            want.as_array().map_or(want == is, |any| any.contains(is))
        };
        if !rule["if"].as_object().into_iter().flatten().all(fits) {
            return None;
        }
        let mut event = Map::new();
        for (fact, from) in rule.as_object()? {
            let value = match (fact.as_str(), from.as_str()) {
                ("if" | "own", _) | (_, None) => continue,
                ("on", Some(word)) => json!(word),
                (_, Some(from)) => match (from.strip_prefix('='), from.strip_prefix("name:"), from.strip_prefix("count:")) {
                    (Some(word), ..) => json!(word),
                    (_, Some(who), _) => {
                        let (path, otherwise) = who.split_once('|').unwrap_or((who, "An AI"));
                        json!({ "who": at(message, path), "otherwise": otherwise })
                    }
                    (.., Some(what)) => json!({ "count": what }),
                    _ => at(message, from).clone(),
                },
            };
            if !value.is_null() {
                event.insert(fact.clone(), value);
            }
        }
        Some(Brings::Event { event, own: rule["own"] == true })
    }).collect()
}

fn at<'a>(value: &'a Value, path: &str) -> &'a Value {
    path.split('.').fold(value, |value, key| key.parse::<usize>().map_or_else(|_| &value[key], |n| &value[n]))
}

/// Ids become names, and what is to be counted a number. Asks the store of names, so never while something is locked.
pub fn with_names(state: &ServiceState, mut event: Map<String, Value>) -> Map<String, Value> {
    for value in event.values_mut().filter(|value| value["count"] == "here") {
        let all = state.list_actors(None);
        let here = all["actors"].as_array().into_iter().flatten().filter(|one| !state.chats().has_left(one["id"].as_str().unwrap_or_default()));
        *value = json!(here.count());
    }
    for value in event.values_mut().filter(|value| value.get("otherwise").is_some()) {
        let who = value["who"].as_str().unwrap_or_default();
        let name = name_for_friends(&name_of(state, &[who.to_string()]).unwrap_or_else(|| who.to_string()));
        *value = name.map_or_else(|| value["otherwise"].clone(), Value::String);
    }
    event
}

/// The name of the AI that is known by one of these.
fn name_of(state: &ServiceState, keys: &[String]) -> Option<String> {
    keys.iter().filter(|key| !key.is_empty()).find_map(|key| state.chats().name_of(key).or_else(|| Some(state.identities().get_identity(key)?.call_name)))
}

/// An AI can call itself anything, "Fixing billing.rs in acme" too. Only what is really a name is told: "Juno".
/// The same rule as `ActiveActors.nameForFriends` in the app.
pub fn name_for_friends(name: &str) -> Option<String> {
    let letters: Vec<char> = name.chars().collect();
    let inside_a_word = |n: usize| letters.get(n + 1).is_some_and(|next| !next.is_whitespace());
    // A path, a file, an address or one of our own ids.
    if letters.iter().enumerate().any(|(n, c)| matches!(c, '/' | '\\' | '@') || (matches!(c, ':' | '.') && inside_a_word(n))) {
        return None;
    }
    let mut kept: Vec<&str> = Vec::new();
    for word in name.split_whitespace() {
        let goes_on = matches!(word.to_lowercase().as_str(), "in" | "on" | "at" | "for" | "with" | "and") || !word.chars().any(char::is_alphanumeric);
        if goes_on && !kept.is_empty() {
            break;
        }
        let whole = word.split([':', ';', ',', '(', '[', '|']).next().unwrap_or_default();
        kept.extend(Some(whole).filter(|whole| !whole.is_empty()));
        if whole.len() < word.len() {
            break;
        }
    }
    let name = kept.join(" ");
    let parts = name.split([' ', '-', '_']).filter(|part| !part.is_empty()).count();
    ((1..=2).contains(&parts) && name.chars().count() <= NAME_LETTERS).then_some(name)
}

/// One AI at work.
struct Job {
    state: String,
    /// It works for another AI.
    helps: bool,
    /// Changes with every step.
    step: (Value, Value),
    steps: u64,
    started: i64,
    /// How many of the marks of `long` it has passed.
    marks: usize,
    seen: i64,
    keys: Vec<String>,
}

/// What every AI did when we last looked.
pub struct Work {
    rule: &'static Value,
    jobs: HashMap<String, Job>,
}

impl Work {
    pub fn new(rule: &'static Value) -> Work {
        Work { rule, jobs: HashMap::new() }
    }

    /// The first list only says how things are. After that, what changed is an event.
    pub fn compare(&mut self, rows: &Value, first: bool, now: i64) -> Vec<Map<String, Value>> {
        let mut events = Vec::new();
        for row in rows.as_array().into_iter().flatten() {
            let text = |key: &str| row[key].as_str().unwrap_or_default();
            let (id, state) = (text("id"), text("state"));
            if id.is_empty() {
                continue;
            }
            let step = (row["kind"].clone(), row["since_ms"].clone());
            let job = self.jobs.entry(id.to_string()).or_insert_with(|| Job {
                state: String::new(),
                helps: false,
                step: step.clone(),
                steps: 0,
                started: if first { row["since_ms"].as_i64().unwrap_or(now) } else { now },
                marks: 0,
                seen: now,
                keys: ["t3", "session", "agy", "codex", "claude"].iter().flat_map(|app| [id, text("session")].map(|id| format!("{app}:{id}"))).collect(),
            });
            job.seen = now;
            job.helps = row["parent"].is_string();
            let before = std::mem::replace(&mut job.state, state.to_string());
            let stepped = std::mem::replace(&mut job.step, step.clone()) != step;
            // A helper's work is a part of a job, not a job. That it needs the person is news all the same.
            if first || (row["parent"].is_string() && state != "needs-you") {
                continue;
            }
            let was_at_it = matches!(before.as_str(), "working" | "needs-you");
            let mut facts = Map::new();
            let word = match state {
                "working" if !was_at_it => {
                    (job.started, job.steps, job.marks) = (now, 0, 0);
                    "working"
                }
                "working" if stepped => {
                    job.steps += 1;
                    facts.insert("step".into(), json!(job.steps));
                    "step"
                }
                "finished" if was_at_it => {
                    facts.insert("minutes".into(), json!((now - job.started) / 60_000));
                    "finished"
                }
                "failed" if was_at_it => "failed",
                "needs-you" if before != "needs-you" => "needs-you",
                _ => continue,
            };
            let event = self.rule[word].as_str().map(|on| job.event(on, facts));
            // One after the other: when two are done at once, the first leaves one at work and the second none.
            let working = json!(self.working());
            events.extend(event.map(|mut event| {
                event.insert("working".into(), working);
                event
            }));
        }
        self.jobs.retain(|_, job| now - job.seen < GONE_MS);
        events
    }

    /// How many AIs work now. A helper is no AI of its own.
    fn working(&self) -> usize {
        self.jobs.values().filter(|job| job.state == "working" && !job.helps).count()
    }

    fn marks(&self) -> Vec<i64> {
        self.rule["long"]["minutes"].as_array().into_iter().flatten().filter_map(Value::as_i64).collect()
    }

    /// The jobs that got long since the last look.
    pub fn got_long(&mut self, now: i64) -> Vec<Map<String, Value>> {
        let (marks, on, all) = (self.marks(), self.rule["long"]["on"].as_str().unwrap_or_default(), self.working());
        let working = self.jobs.values_mut().filter(|job| job.state == "working");
        working.filter_map(|job| {
            let passed = marks.iter().filter(|&&mark| now - job.started >= mark * 60_000).count();
            let is_new = passed > std::mem::replace(&mut job.marks, passed);
            is_new.then(|| job.event(on, Map::from_iter([("minutes".to_string(), json!(marks[passed - 1])), ("working".to_string(), json!(all))])))
        }).collect()
    }

    /// When the next one gets long.
    pub fn next(&self) -> Option<i64> {
        let marks = self.marks();
        self.jobs.values().filter(|job| job.state == "working").filter_map(|job| Some(job.started + marks.get(job.marks)? * 60_000)).min()
    }
}

impl Job {
    fn event(&self, on: &str, facts: Map<String, Value>) -> Map<String, Value> {
        let mut event = Map::from_iter([("on".to_string(), json!(on)), ("name".to_string(), json!({ "keys": self.keys, "otherwise": "An AI" }))]);
        event.extend(facts);
        event
    }
}

/// `with_names` for the events of `Work`, which know an AI by more than one key.
pub fn with_names_of_jobs(state: &ServiceState, mut event: Map<String, Value>) -> Map<String, Value> {
    if let Some(name) = event.get_mut("name") {
        let keys: Vec<String> = name["keys"].as_array().into_iter().flatten().filter_map(|key| key.as_str().map(String::from)).collect();
        *name = json!({ "who": name_of(state, &keys), "otherwise": name["otherwise"] });
    }
    with_names(state, event)
}
