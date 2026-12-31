//! One chat, however many times it connects: who it is, what it is called and where it runs.
//!
//! The programs a connection runs inside say which names they give its chat (`T3CODE_THREAD_ID`, `CLAUDE_CODE_SESSION_ID`,
//! …), or the program puts one in every call. Which names there are, and whose, are rows in `agent-harnesses.json`.
//! `identities.rs` keeps who each chat is, so it has the same name after it reconnects, after xdive starts again and after
//! the computer does.

use crate::identities::{FavoriteName, ItsVoice, PeerIdentity, ResolveIdentityReq};
use crate::voice::speaks_with::{best, named, Speaker};
use crate::programs::{self, Program};
use crate::state::{now_unix_ms, ServiceState, SERVICE_NAME};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

pub const JOINED: &str = "actor:joined";
pub const LEFT: &str = "actor:left";
/// A chat that comes back within this time never left, and nobody is told it joined.
const NEVER_LEFT: Duration = Duration::from_secs(90);
/// Right after xdive starts, everybody connects again. They were here already.
const EVERYBODY_COMES_BACK: Duration = Duration::from_secs(20);
/// One that has been gone this long is forgotten here. `identities.rs` still knows who it was.
const FORGOTTEN: Duration = Duration::from_secs(600);
/// xdive can see a new chat on this computer a little before it connects.
const NEW_FOR_MS: i64 = 120_000;

/// Where a chat runs: what its connection says, and what this computer says about the programs around it.
#[derive(Clone, Debug, Default, PartialEq)]
struct Place {
    /// The names its programs give its chat: `{"T3CODE_THREAD_ID": "…"}`.
    names: HashMap<String, String>,
    /// What its program calls itself: "claude-code", "codex-mcp-client".
    program: Option<String>,
    folder: Option<String>,
    /// The programs it runs inside, nearest first.
    inside: Vec<Program>,
}

impl Place {
    /// `kind` is what its program calls itself. `mcp-stdio` is our own, before it knows whose it is.
    fn said(kind: Option<&str>, names: Option<&Map<String, Value>>) -> Self {
        let names = names.into_iter().flatten().filter_map(|(word, name)| Some((word.clone(), name.as_str()?.to_string())));
        Self { names: names.collect(), program: kind.filter(|kind| *kind != "mcp-stdio").map(String::from), ..Self::default() }
    }

    /// Adds what this computer says. The names nearest to the chat count.
    fn look(mut self, client: &str, rows: &[Value]) -> Self {
        let words: Vec<&str> = rows.iter().flat_map(|row| texts(&row["session_env_keys"])).collect();
        let Some((folder, family)) = around(client, &words) else { return self };
        for (word, name) in family.iter().flat_map(|program| program.says.clone()) {
            self.names.entry(word).or_insert(name);
        }
        self.folder = folder;
        self.inside = family.into_iter().skip_while(is_ours).collect();
        self
    }

    /// The app its window is in.
    fn app(&self, rows: &[Value]) -> Option<&str> {
        self.inside.iter().rev().find_map(|program| app_of(program, rows))
    }

    /// Did xdive start this AI itself? One that such an AI started for its own work is not meant.
    fn started_here(&self, rows: &[Value]) -> (bool, Option<String>) {
        let running = self.inside.iter().enumerate().find_map(|(at, program)| Some((at, crate::wake::started_here(program.pid)?)));
        let Some((at, who)) = running else { return (false, None) };
        let mut ais: Vec<Option<&str>> = self.inside[..=at].iter().map(|program| ai_of(program, rows)?["id"].as_str()).collect();
        ais.dedup();
        if ais.into_iter().flatten().count() < 2 { (true, who) } else { (false, None) }
    }

    /// Is this app still around it? Where nobody can tell, it is.
    fn is_in(&self, row: &Value, rows: &[Value]) -> bool {
        self.inside.is_empty() || self.inside.iter().any(|program| is_program(program, row) || is_app(program, row, rows))
    }
}

/// Is this the program that connects an AI?
fn is_ours(program: &Program) -> bool {
    program.names[1] == SERVICE_NAME
        || program.names[1] == "xdive-daemon" // OP-W5 compatibility for running MCP clients.
}

/// The folder a connection works in, and its programs: our own, the one that started it, and so on up. An AI that calls from its
/// shell holds its connection itself (`by_hand.rs`).
fn around(client: &str, words: &[&str]) -> Option<(Option<String>, Vec<Program>)> {
    #[cfg(test)]
    if let Some(told) = held(&tests::TOLD).get(client) {
        return Some(told.clone());
    }
    let family = programs::family(crate::at_work::pid_of_client(client)?, words);
    // Another program can have the number of one that ended.
    let holder = family.first().filter(|holder| is_ours(holder) || still_runs(client))?;
    Some((programs::folder(holder.pid), family))
}

/// The AI that runs a command: the nearest program around it that has a row, else the nearest that is no shell.
pub(crate) fn ai_around(command: u32) -> Option<Program> {
    let (_, rows) = crate::wake::load_runtime_rules_and_catalog(None);
    let around: Vec<Program> = programs::family(command, &[]).into_iter().skip(1).collect();
    let has_a_row = around.iter().position(|program| known(program, &rows).is_some());
    let at = has_a_row.or_else(|| around.iter().position(|program| !programs::is_shell(program)))?;
    around.into_iter().nth(at)
}

/// The connection of the AI that runs this command. Its own program holds it, so it is the same with every command of its chat,
/// and there is one for each chat of a program that holds many.
pub(crate) fn connection_of_the_ai_around(command: u32, chat: &Value) -> Option<String> {
    let ai = ai_around(command)?;
    let chat = &crate::state::sha256_hex(chat.to_string().as_bytes())[..8];
    Some(format!("mcp_rust_{:x}_{chat}_{}", programs::started_at(ai.pid)?, ai.pid))
}

/// An app that keeps the chats of other programs, such as T3 Code.
fn is_host(row: &Value) -> bool {
    row["keeps_chats_of_other_programs"] == true
}

fn texts(list: &Value) -> impl Iterator<Item = &str> {
    list.as_array().into_iter().flatten().filter_map(Value::as_str)
}

fn key_in(row: &Value, name: &str) -> String {
    format!("{}:{name}", row["chat_key"].as_str().unwrap_or("session"))
}

/// The lasting name of a chat of this app.
pub(crate) fn name_of_chat(app: &str, chat: &str, rows: &[Value]) -> String {
    key_in(row_of(app, rows).unwrap_or(&Value::Null), chat)
}

/// The row of a program by what it calls itself. "codex-mcp-client" is Codex and "Visual Studio Code" is VS Code: the longest
/// name in a row that it starts with wins, so "claude-ai" is not taken for Claude Code. "claude" fits two rows: the one that
/// is called that wins over the one whose app has that name.
fn row_of<'a>(name: &str, rows: &'a [Value]) -> Option<&'a Value> {
    let plain = |s: &str| s.trim_end_matches(".app").to_lowercase().replace([' ', '_'], "-");
    let name = plain(name);
    let fits = |known: &str| {
        let known = plain(known);
        let rest = name.strip_prefix(known.as_str())?;
        (!known.is_empty() && (rest.is_empty() || rest.starts_with('-'))).then_some(known.len())
    };
    let best = |row: &Value| {
        let single = [&row["id"], &row["name"]].into_iter().filter_map(Value::as_str);
        let called = single.chain(["aliases", "calls_itself"].into_iter().flat_map(|list| texts(&row[list]))).map(|name| (name, true));
        called.chain(texts(&row["app_bundles"]).map(|app| (app, false))).filter_map(|(name, is_called)| Some((fits(name)?, is_called))).max()
    };
    rows.iter().filter_map(|row| Some((best(row)?, row))).max_by_key(|(fit, _)| *fit).map(|(_, row)| row)
}

/// Is this the program of that row, by its file?
fn is_program(program: &Program, row: &Value) -> bool {
    texts(&row["binaries"]).any(|name| program.names.iter().any(|n| n == name))
}

/// The row of an AI by the program that runs, not by the app around it.
fn ai_of<'a>(program: &Program, rows: &'a [Value]) -> Option<&'a Value> {
    rows.iter().find(|row| !is_host(row) && is_program(program, row))
}

fn is_named(app: &str, row: &Value) -> bool {
    app.rsplit('/').next().is_some_and(|app| texts(&row["app_bundles"]).any(|name| name == app))
}

/// The app a program is. An AI that an app only brings along ("claude" inside T3 Code) is not that app.
fn app_of<'a>(program: &'a Program, rows: &[Value]) -> Option<&'a str> {
    let app = program.app.as_deref()?;
    ai_of(program, rows).is_none_or(|row| is_named(app, row)).then_some(app)
}

fn is_app(program: &Program, row: &Value, rows: &[Value]) -> bool {
    app_of(program, rows).is_some_and(|app| is_named(app, row))
}

/// The row of the AI that this program is, by its file or by its app.
fn known<'a>(program: &Program, rows: &'a [Value]) -> Option<&'a Value> {
    ai_of(program, rows).or_else(|| rows.iter().find(|row| !is_host(row) && is_app(program, row, rows)))
}

/// The row of the AI that talks here: the program that holds the connection, by its file, by what it calls itself or by its
/// app. One with a name that no row knows is none of the AIs around it. One that hasn't said its name yet is the nearest.
fn program_of<'a>(place: &Place, rows: &'a [Value]) -> Option<&'a Value> {
    let holder = place.inside.first();
    let named = place.program.as_deref();
    holder
        .and_then(|program| ai_of(program, rows))
        .or_else(|| row_of(named?, rows).filter(|row| !is_host(row)))
        .or_else(|| place.inside.iter().take(if named.is_some() { 1 } else { usize::MAX }).find_map(|program| known(program, rows)))
}

/// The lasting names of one chat, the one that lasts longest first, and the chat that started it, if one did.
#[derive(Debug, Default, PartialEq)]
struct Names {
    own: Vec<String>,
    started_in: Option<String>,
}

/// `chat_of(session)` is the chat that a host app keeps a program's session in, from the app's own store.
fn names_of_chat(place: &Place, rows: &[Value], chat_of: &dyn Fn(&str) -> Option<String>) -> Names {
    let said = |row: &Value| texts(&row["session_env_keys"]).find_map(|word| place.names.get(word));
    let host = rows.iter().filter(|row| is_host(row)).find_map(|row| Some((row, key_in(row, said(row)?))));
    let sessions: Vec<(&Value, &String)> = rows.iter().filter(|row| !is_host(row)).filter_map(|row| Some((row, said(row)?))).collect();
    let program = program_of(place, rows);
    // A session of another program was only handed down by the one that started this one.
    let ours = match program {
        Some(row) => sessions.iter().find(|(r, _)| r["id"] == row["id"]),
        None => sessions.first().filter(|_| sessions.len() == 1 && place.program.is_none()),
    };
    let session = ours.map(|(row, name)| key_in(row, name));
    if let Some(chat) = ours.and_then(|(_, name)| chat_of(name)) {
        return Names { own: std::iter::once(chat).chain(session).collect(), started_in: None };
    }
    // The AIs around it, the nearest first, each run of the same one once. The first can be itself. Any other one started it.
    let mut around: Vec<Option<&str>> = place.inside.iter().map(|program| ai_of(program, rows)?["id"].as_str()).collect();
    around.dedup();
    let mut around = around.into_iter().flatten().peekable();
    around.next_if_eq(&program.and_then(|row| row["id"].as_str()).unwrap_or(""));
    let an_ai_started_it = around.next().is_some();
    // An app's name for its chat goes along to everything that is started in there, also to what stays when the chat is closed.
    let app_is_gone = host.as_ref().is_some_and(|(row, _)| !place.is_in(row, rows));
    let host = host.map(|(_, name)| name);
    if an_ai_started_it || app_is_gone {
        let outer = sessions.iter().find(|(r, _)| ours.is_none_or(|(o, _)| o["id"] != r["id"])).map(|(row, name)| key_in(row, name));
        // A person's own app that was once opened from a chat is not that chat's helper.
        let started_in = host.or(outer).filter(|_| an_ai_started_it || place.app(rows).is_none());
        return Names { own: session.into_iter().collect(), started_in };
    }
    Names { own: host.into_iter().chain(session).collect(), started_in: None }
}

/// The names of a chat that is only seen at work: the one its host app gives it first, as for one that is connected.
pub(crate) fn names_of_seen(id: &str, session: Option<&str>, source: &str, thread: Option<&str>) -> Vec<String> {
    // The work row of a host already names its thread, even before the first run has a session.
    let own = id.strip_prefix("session:").filter(|_| source == "t3-code");
    let mut names: Vec<String> = own.or(thread).map(|id| format!("t3:{id}")).into_iter().collect();
    let session = session.map(|id| format!("session:{id}"));
    let actor = Some(id.to_string());
    let order = if source == "antigravity" { [actor, session] } else { [session, actor] };
    for name in order.into_iter().flatten() {
        if !names.contains(&name) {
            names.push(name);
        }
    }
    names
}

/// The identity a connection's chat got, and what it was made from.
#[derive(Clone)]
struct Seat {
    who: PeerIdentity,
    /// The lasting names of its chat.
    own: Vec<String>,
    said: Place,
    /// The program that started the connection.
    holder: Option<u32>,
    /// What the rows of the list show of it.
    shows: Map<String, Value>,
    /// Its first call will say which chat it is. Until then it is nobody's chat, and in no list.
    waits: bool,
    left: Option<Instant>,
    /// xdive started its program. That one ends after each turn, and is started again when the person writes.
    we_run_it: bool,
    /// When it last said something out loud itself.
    spoke_ms: i64,
    /// Whoever asks was told that it left.
    is_told: bool,
}

impl Seat {
    fn is_here(&self) -> bool {
        self.left.is_none_or(|at| at.elapsed() < if self.we_run_it { FORGOTTEN } else { NEVER_LEFT })
    }
}

/// The names the person likes best for AIs, and what the people here are called.
pub type NamesHere = (Vec<FavoriteName>, Vec<String>);

pub struct Chats {
    seats: Mutex<HashMap<String, Seat>>,
    /// Connections that are being looked up for the first time, and whether they called meanwhile. Nobody sees them before they
    /// have a name.
    coming: Mutex<HashMap<String, bool>>,
    /// Held while a chat without a name gets its seat, or two that come at once would share one.
    choosing: Mutex<()>,
    quiet_until: Mutex<Instant>,
    names_here: Mutex<Option<(Instant, Arc<NamesHere>)>>,
    /// The voices of each engine, and when it was asked last.
    voices: Mutex<HashMap<String, (Option<Instant>, Arc<Vec<Value>>)>>,
}

pub struct Coming<'a> {
    chats: &'a Chats,
    client: String,
}

impl Coming<'_> {
    /// Did it call since it began to connect?
    pub fn called(&self) -> bool {
        held(&self.chats.coming).get(&self.client) == Some(&true)
    }
}

impl Drop for Coming<'_> {
    fn drop(&mut self) {
        held(&self.chats.coming).remove(&self.client);
    }
}

fn held<T>(lock: &Mutex<T>) -> MutexGuard<'_, T> {
    lock.lock().unwrap_or_else(|e| e.into_inner())
}

fn connection(client: &str) -> &str {
    client.split('#').next().unwrap_or(client)
}

/// Another program can have the number of one that ended, so when it started counts too: just before it named its connection.
fn still_runs(client: &str) -> bool {
    let named_at = || i64::from_str_radix(client.strip_prefix("mcp_rust_")?.split('_').next()?, 16).ok();
    let started = crate::at_work::pid_of_client(client).and_then(programs::started_at);
    started.zip(named_at()).is_some_and(|(started, named)| (-1_000..120_000).contains(&(named - started)))
}

/// Is this the connection of an AI that calls from its shell (`connection_of_the_ai_around`), and does its program still run?
pub(crate) fn holds_itself(client: &str) -> bool {
    client.strip_prefix("mcp_rust_").is_some_and(|parts| parts.split('_').count() == 3) && still_runs(client)
}

fn text<'a>(row: &'a Value, key: &str) -> &'a str {
    row[key].as_str().unwrap_or("")
}

/// The program an AI is in and the title of its chat, as words; empty when nobody knows.
pub(crate) fn program_and_chat(row: &Value, programs: &[Value]) -> (String, String) {
    let program = row_of(text(row, "harness_id"), programs).map(|row| text(row, "name").to_string()).unwrap_or_default();
    let title: String = text(row, "session_title").split_whitespace().collect::<Vec<_>>().join(" ").chars().take(80).collect();
    (program, title)
}

/// "Juno, in T3 Code, in the chat “Fix the menu”": enough to tell one AI from every other.
pub(crate) fn introduced(name: &str, program: &str, chat: &str) -> String {
    let program = if program.is_empty() { String::new() } else { format!(", in {program}") };
    let chat = if chat.is_empty() { String::new() } else { format!(", in the chat “{chat}”") };
    format!("{name}{program}{chat}")
}

/// What stands on a line for a name that nobody has yet. An AI may call itself what it likes, also like another's lasting key.
pub fn only_a_name(name: &str) -> String {
    format!("name:{name}")
}

/// The AI somebody means: by a connection or its lasting key, and only then by its name. When two have that name it is the one
/// that is connected, and then the one that was used last.
pub fn who_is<'a>(rows: &'a [Value], who: &str) -> Option<&'a Value> {
    let same = |value: &Value| value.as_str().is_some_and(|value| value.eq_ignore_ascii_case(who));
    let by_key = |row: &&Value| ["id", "client", "canonical_key"].iter().any(|key| same(&row[*key])) || row["connections"].as_array().is_some_and(|all| all.iter().any(same));
    let idle = |row: &Value| row["idle_s"].as_f64().unwrap_or(f64::MAX);
    let nearer = |a: &&Value, b: &&Value| (a["only_seen"] == true).cmp(&(b["only_seen"] == true)).then(idle(a).total_cmp(&idle(b)));
    rows.iter().find(by_key).or_else(|| rows.iter().filter(|row| same(&row["name"])).min_by(nearer))
}

/// Does it hear words that are said to it now? One that was only seen at work here gets them when its program can take them.
pub fn hears(row: &Value) -> bool {
    row["only_seen"] != true && row["can_hear"] != false
}

/// Who is here, as an AI reads it: itself, then a line for each one that has a name, those at work first. `doing` says what each
/// one is at (`at_work.rs`).
fn in_words(rows: &[Value], doing: &[Value], programs: &[Value], asks: Option<&str>) -> String {
    let is = |a: &Value, b: &Value| !a.is_null() && a == b;
    let at = |row: &Value| {
        let pids = texts(&row["connections"]).filter_map(crate::at_work::pid_of_client).map(|pid| json!(pid)).collect::<Vec<_>>();
        doing.iter().find(|ai| ["id", "session"].iter().any(|name| is(&ai[*name], &row["thread_id"]) || is(&ai[*name], &row["session_id"])) || pids.contains(&ai["pid"]))
    };
    let who = |row: &Value| {
        let (program, chat) = program_and_chat(row, programs);
        introduced(text(row, "name"), &program, &chat)
    };
    let me = asks.and_then(|client| who_is(rows, client)).filter(|row| !text(row, "name").is_empty());
    let mut others: Vec<(bool, bool, String)> = Vec::new();
    for row in rows.iter().filter(|row| !text(row, "name").is_empty() && me.is_none_or(|me| me["id"] != row["id"])) {
        let ai = at(row);
        let does = match ai.map(|ai| text(ai, "state")) {
            Some("working") => ai.map(|ai| text(ai, "say").to_string()),
            Some("needs-you") => Some("Waits for the person".to_string()),
            Some("failed") => Some("Got stuck".to_string()),
            _ => None,
        };
        let hears = hears(row);
        let line = format!("{}: {}.{}", who(row), does.as_deref().unwrap_or("Not at work now"), if hears { " Hears you now." } else { "" });
        others.push((does.is_none(), !hears, line));
    }
    others.sort();
    let me = me.map(|me| format!("You are {}.", who(me)));
    let nobody = others.is_empty().then(|| "Nobody else is here.".to_string());
    me.into_iter().chain(nobody).chain(others.into_iter().map(|(_, _, line)| line)).collect::<Vec<_>>().join("\n")
}

impl Chats {
    #[allow(clippy::new_without_default)]
    pub fn new() -> Self {
        Self {
            seats: Mutex::default(),
            coming: Mutex::default(),
            choosing: Mutex::default(),
            quiet_until: Mutex::new(Instant::now() + EVERYBODY_COMES_BACK),
            names_here: Mutex::default(),
            voices: Mutex::default(),
        }
    }

    fn seat(&self, client: &str) -> Option<Seat> {
        held(&self.seats).get(connection(client)).cloned()
    }

    /// The lasting key of a connection's chat.
    pub fn key_of(&self, client: &str) -> Option<String> {
        self.seat(client).map(|seat| seat.who.canonical_key)
    }

    /// The names its program and its app gave this chat itself, as they stand in their own records.
    pub(crate) fn own_names(&self, client: &str) -> Option<Vec<String>> {
        let bare = |name: String| name.split_once(':').filter(|(kind, _)| !matches!(*kind, "seat" | "client")).map(|(_, name)| name.to_string());
        self.seat(client).map(|seat| seat.own.into_iter().filter_map(bare).collect())
    }

    pub fn name_of(&self, client: &str) -> Option<String> {
        self.seat(client).map(|seat| seat.who.call_name)
    }

    /// Is this an AI that xdive runs, between two of its turns or in one? It hears what is said to it.
    pub fn is_here_between_turns(&self, client: &str) -> bool {
        self.seat(client).is_some_and(|seat| seat.we_run_it && seat.is_here())
    }

    /// Did xdive start the program of this connection? `None`: nobody knows whose program it is, as on a computer that doesn't say.
    pub(crate) fn is_ours(&self, client: &str) -> Option<bool> {
        let seat = self.seat(client)?;
        if seat.we_run_it { Some(true) } else { seat.holder.map(|_| false) }
    }

    /// A permission prompt belongs to a live turn, never to a chat between turns.
    pub(crate) fn running_name(&self, client: &str) -> Option<String> {
        self.seat(client).filter(|seat| (seat.we_run_it || crate::within::is_one(client)) && seat.left.is_none()).map(|seat| seat.who.call_name)
    }

    /// Called when a connection says something out loud.
    pub fn spoke(&self, client: &str) {
        if let Some(seat) = held(&self.seats).get_mut(connection(client)) {
            seat.spoke_ms = now_unix_ms();
        }
    }

    /// Has this chat said something out loud itself since then, over any of its connections?
    pub fn spoke_since(&self, key: &str, then_ms: i64) -> bool {
        held(&self.seats).values().any(|seat| seat.who.canonical_key == key && seat.spoke_ms >= then_ms)
    }

    /// Its name changed: every connection of that chat has it.
    pub fn changed(&self, who: &PeerIdentity) {
        held(&self.seats).values_mut().filter(|seat| seat.who.canonical_key == who.canonical_key).for_each(|seat| seat.who = who.clone());
    }

    /// The names a line for this connection can carry: the lasting ones of its chat and, for a line that was said before
    /// anybody had the name, what it is called.
    pub fn names_of_listener(&self, called: Option<&str>, client: Option<&str>) -> Vec<String> {
        match client.and_then(|client| self.seat(client)) {
            Some(seat) => [vec![seat.who.canonical_key, only_a_name(&seat.who.call_name)], client.map(only_a_name).into_iter().collect(), seat.own].concat(),
            None => called.into_iter().chain(client).flat_map(|name| [name.to_string(), only_a_name(name)]).collect(),
        }
    }

    /// Held while a connection is put in the list and gets its name.
    pub fn coming(&self, client: &str) -> Coming<'_> {
        let client = connection(client).to_string();
        held(&self.coming).insert(client.clone(), false);
        Coming { chats: self, client }
    }

    /// It called. Whoever puts it in the list right now looks at what it said once more.
    pub fn calls(&self, client: &str) {
        if let Some(called) = held(&self.coming).get_mut(connection(client)) {
            *called = true;
        }
    }

    /// Called when a connection says it is there.
    pub fn came(&self, client: &str) {
        if let Some(seat) = held(&self.seats).get_mut(connection(client)) {
            (seat.left, seat.is_told) = (None, false);
        }
    }

    /// Its chat was closed. It stays in the list a while longer, but it is not here.
    pub(crate) fn has_left(&self, client: &str) -> bool {
        held(&self.seats).get(connection(client)).is_some_and(|seat| !seat.is_here())
    }

    /// The chats that have left since the last look, each once, and how long until the next one has been gone long enough.
    pub(crate) fn who_left(&self) -> (Vec<String>, Option<Duration>) {
        let mut seats = held(&self.seats);
        let here: HashSet<String> = seats.values().filter(|seat| seat.is_here()).map(|seat| seat.who.canonical_key.clone()).collect();
        let mut left: Vec<String> = Vec::new();
        for seat in seats.values_mut().filter(|seat| !seat.is_here() && !seat.is_told) {
            seat.is_told = true;
            // Nobody asked for a long time: that one is no news any more.
            let is_news = seat.left.is_some_and(|at| at.elapsed() < NEVER_LEFT * 2);
            let key = &seat.who.canonical_key;
            if is_news && !seat.waits && !here.contains(key) && !left.contains(key) {
                left.push(key.clone());
            }
        }
        let next = seats.values().filter_map(|seat| NEVER_LEFT.checked_sub(seat.left?.elapsed())).min();
        (left, next)
    }

    #[cfg(test)]
    pub(crate) fn gone_for(&self, client: &str, ago: Duration) {
        if let Some(seat) = held(&self.seats).get_mut(connection(client)) {
            seat.left = Instant::now().checked_sub(ago);
        }
    }

    /// Called when a connection ends.
    pub fn left(&self, client: &str) {
        if let Some(seat) = held(&self.seats).get_mut(connection(client)) {
            seat.left = Some(Instant::now());
        }
    }

    /// `ask` looks them up. It is asked about twice a minute.
    pub fn names_here(&self, ask: impl FnOnce() -> NamesHere) -> Arc<NamesHere> {
        let mut kept = held(&self.names_here);
        if let Some((_, known)) = kept.as_ref().filter(|(asked, _)| asked.elapsed() < Duration::from_secs(30)) {
            return Arc::clone(known);
        }
        Arc::clone(&kept.insert((Instant::now(), Arc::new(ask()))).1)
    }

    /// The first free seat of its program in its folder, for a chat that has no name yet: so it is somebody again next time,
    /// and two at once are two. `seated` are the connections that ever had one. Those that still run keep theirs, also while
    /// xdive starts again. Some apps start us twice, so two connections of one program are one, unless `tells`: then its calls
    /// will say which chat each one is.
    fn free_seat(&self, client: &str, place: &Place, kind: &str, tells: bool, seated: &[(String, String)]) -> String {
        let holder = place.inside.first().map(|program| program.pid);
        let seats = held(&self.seats);
        let runs = |id: &str| seats.get(id).is_some_and(|seat| seat.left.is_none()) || still_runs(id);
        let others: Vec<(&str, &str)> = seated.iter().filter_map(|(id, seat)| Some((id.strip_prefix("client:")?, seat.as_str()))).filter(|(id, _)| *id != client && runs(id)).collect();
        let twice = others.iter().find(|(id, _)| !tells && holder.is_some() && seats.get(*id).is_some_and(|seat| seat.holder == holder));
        if let Some((_, seat)) = twice {
            return seat.to_string();
        }
        (1..).map(|n| format!("{kind}{n}")).find(|key| !others.iter().any(|(_, taken)| taken == key)).expect("there is always a next number")
    }
}

impl ServiceState {
    /// Gives a connection the lasting identity of its chat: when it connects, and when it says more about itself.
    pub(crate) fn seat_chat(&self, client: &str, kind: Option<&str>, names: Option<&Map<String, Value>>, chosen: Option<&str>) {
        let client = connection(client);
        let mut said = Place::said(kind, names);
        // Again when it said more in the meantime.
        while !self.seat_chat_once(client, &mut said, chosen) {}
    }

    fn seat_chat_once(&self, client: &str, said: &mut Place, chosen: Option<&str>) -> bool {
        let before = self.chats().seat(client);
        if let Some(seat) = &before {
            // What it said before still holds.
            said.program = said.program.take().or(seat.said.program.clone());
            for (word, name) in &seat.said.names {
                said.names.entry(word.clone()).or_insert_with(|| name.clone());
            }
            if seat.said == *said && !seat.waits && chosen.is_none_or(|name| name == seat.who.call_name) {
                return true;
            }
        }
        let (_, rows) = crate::wake::load_runtime_rules_and_catalog(None);
        let place = said.clone().look(client, &rows);
        self.seat_chat_at(client, before, said.clone(), place, &rows, chosen)
    }

    /// Nobody says goodbye over the web address, so somebody new can sit where this connection sat. Then it gets a seat of its own.
    pub(crate) fn leave_a_taken_seat(&self, client: &str) {
        let this = format!("client:{client}");
        let Some(seat) = self.identities().resolve_alias(&this).filter(|key| key.starts_with("seat:")) else { return };
        let mut seats = held(&self.chats().seats);
        if seats.iter().any(|(id, one)| id != client && one.left.is_none() && one.who.canonical_key == seat) {
            seats.remove(client);
            self.identities().forget_alias(&this);
        }
    }

    /// An app can write down after a chat connected that the chat is one of its own.
    pub(crate) fn find_the_apps_they_are_in(&self) {
        let titles = self.title_resolver();
        let not_in_one: Vec<(String, Seat)> = held(&self.chats().seats).iter().filter(|(_, seat)| seat.shows["thread_id"].is_null() && seat.is_here()).map(|(client, seat)| (client.clone(), seat.clone())).collect();
        let is_late = |seat: &Seat| seat.own.iter().any(|name| titles.t3_thread_id_for(name).is_some());
        let late: Vec<(String, Seat)> = not_in_one.into_iter().filter(|(_, seat)| is_late(seat)).collect();
        if late.is_empty() {
            return;
        }
        let (_, rows) = crate::wake::load_runtime_rules_and_catalog(None);
        for (client, seat) in late {
            let said = seat.said.clone();
            let place = said.clone().look(&client, &rows);
            self.seat_chat_at(&client, Some(seat), said, place, &rows, None);
        }
    }

    /// False when the connection said something else while this was looked up. Then nothing is kept.
    fn seat_chat_at(&self, client: &str, before: Option<Seat>, said: Place, place: Place, rows: &[Value], chosen: Option<&str>) -> bool {
        let titles = self.title_resolver();
        let chat_of = |session: &str| titles.t3_thread_id_for(session).map(|id| format!("t3:{id}"));
        let Names { mut own, started_in } = names_of_chat(&place, rows, &chat_of);
        let program = program_of(&place, rows);
        let id = |row: Option<&Value>| row.and_then(|row| row["id"].as_str()).map(String::from);
        let tells = program.is_some_and(|row| row["session_call_keys"].is_object());
        let (started, owner) = place.started_here(rows);
        if let Some(key) = owner {
            own.insert(0, key);
        }
        let choosing = own.is_empty().then(|| held(&self.chats().choosing));
        if own.is_empty() {
            let this = format!("client:{client}");
            // A connection lives on while xdive starts again, and is who it was.
            if let Some(key) = self.identities().resolve_alias(&this) {
                own.push(key);
            } else if crate::at_work::pid_of_client(client).is_some() || crate::mcp_web::is_one(client) {
                let name = id(program).or_else(|| place.program.clone()).unwrap_or_else(|| "ai".to_string());
                let kind = format!("seat:{name}:{}:", crate::identities::avatar_seed_for(place.folder.as_deref().unwrap_or("")));
                own.push(self.chats().free_seat(client, &place, &kind, tells, &self.identities().connections_at(&kind)));
            }
            if own.first() != Some(&this) {
                own.push(this);
            }
            // The app can know the chat by the name it had before.
            if let Some(chat) = own.iter().find_map(|name| chat_of(name)) {
                own.insert(0, chat);
            }
        }
        let waits = tells && before.is_none() && own[0].starts_with("seat:");
        let here: HashSet<String> = self.connected_chats().into_iter().map(|(id, _)| id).collect();
        let maker = program.and_then(|row| row["provider"].as_str()).map(String::from).or_else(|| place.program.clone());
        let known = self.names_here();
        let who = self.identities().identity_of_chat(
            &own,
            before.as_ref().map(|seat| seat.who.canonical_key.as_str()),
            ResolveIdentityReq {
                provider: maker.clone(),
                explicit_name: chosen.map(String::from),
                session_title: titles.lookup_title(None, None, Some(&place.names)).map(|title| title.title),
                favorites: known.0.clone(),
                people: known.1.clone(),
                live_keys: here.iter().filter_map(|id| self.chats().key_of(id)).chain(self.all_who_stay()).collect(),
                ..Default::default()
            },
        );
        let who = match who {
            Ok(who) => who,
            Err(problem) => {
                eprintln!("xdive-service: no name for {client}: {problem}");
                return true;
            }
        };
        let key = who.canonical_key.clone();
        let host = rows.iter().filter(|row| is_host(row)).find_map(|row| {
            let kept = key_in(row, "");
            own.iter().find_map(|name| Some((row, name.strip_prefix(&kept)?)))
        });
        let started_in = self.starter_of(&own, started_in, &key);
        let shows = Map::from_iter([
            ("harness_id".to_string(), json!(id(host.map(|(row, _)| row).or(program)))),
            ("program".to_string(), json!(id(program))),
            ("provider".to_string(), json!(maker)),
            ("app".to_string(), json!(place.app(rows))),
            ("cwd".to_string(), json!(place.folder)),
            ("thread_id".to_string(), json!(host.map(|(_, name)| name))),
            ("parent".to_string(), json!(started_in)),
        ]);
        let holder = place.inside.first().map(|program| program.pid);
        let we_run_it = started || before.as_ref().is_some_and(|seat| seat.we_run_it);
        let is_new_here = {
            let mut seats = held(&self.chats().seats);
            let now = seats.get(client);
            if now.map(|seat| &seat.said) != before.as_ref().map(|seat| &seat.said) {
                return false;
            }
            // It may have left by now, and may have been given a name since it was looked up.
            let (left, spoke_ms) = now.map_or((None, 0), |seat| (seat.left, seat.spoke_ms));
            let who = self.identities().get_identity(&key).unwrap_or_else(|| who.clone());
            // Two that were taken for two people can turn out to be this one.
            for seat in seats.values_mut().filter(|seat| seat.who.canonical_key != key) {
                if self.identities().resolve_alias(&seat.who.canonical_key).as_deref() == Some(key.as_str()) {
                    seat.who = who.clone();
                }
            }
            let was_nobody = before.as_ref().is_none_or(|seat| seat.waits);
            let is_new = was_nobody && !waits && here.contains(client) && !seats.values().any(|seat| seat.who.canonical_key == key && !seat.waits && seat.is_here());
            seats.retain(|_, seat| seat.left.is_none_or(|at| at.elapsed() < FORGOTTEN));
            seats.insert(client.to_string(), Seat { who: who.clone(), own, said, holder, shows, waits, left, we_run_it, spoke_ms, is_told: false });
            is_new
        };
        drop(choosing);
        if let Some(seat) = before.as_ref().map(|seat| &seat.who.canonical_key).filter(|was| was.starts_with("seat:") && **was != key) {
            self.lists_follow(seat, &key);
            self.tours_follow(seat, &key);
        }
        self.call_them_by_name();
        // One that stays never left.
        if is_new_here && Instant::now() > *held(&self.chats().quiet_until) && self.who_stays(&key).is_none() {
            let mut listed = self.list_actors(None);
            let actor = listed["actors"].as_array_mut().and_then(|rows| rows.iter_mut().find(|row| row["canonical_key"] == key.as_str()));
            if let Some(actor) = actor {
                let is_new = now_unix_ms() - who.created_at_ms < NEW_FOR_MS;
                self.broadcast_ws(&json!({ "type": JOINED, "actor": actor.take(), "first_time": is_new }));
            }
        }
        true
    }

    /// The voices an engine offers, as far as they're known. Now and then it's asked again on a thread of its own, so nobody waits for that
    /// before they speak. Only when nothing at all is known is it waited for.
    pub(crate) fn offered_by(&self, speaker: &Speaker, engine: &str) -> Arc<Vec<Value>> {
        let known = {
            let mut all = held(&self.chats().voices);
            let (asked, known) = all.entry(engine.to_string()).or_insert_with(|| (None, Arc::new(self.identities().voices_said(engine))));
            let again = Duration::from_secs(if known.is_empty() { 5 } else { 30 });
            if asked.is_some_and(|asked| asked.elapsed() < again) {
                return Arc::clone(known);
            }
            let is_first = asked.is_none() && known.is_empty();
            if !is_first {
                // Said before it's asked, so that it's asked once.
                *asked = Some(Instant::now());
            }
            Some(Arc::clone(known)).filter(|_| !is_first)
        };
        if let Some((known, state)) = known.zip(self.surfaces_party().owner()) {
            let (engine, before) = (engine.to_string(), Arc::clone(&known));
            let _ = std::thread::Builder::new().name("xdive-asks-for-voices".into()).spawn(move || {
                if state.ask_for_voices(&state.voice_runtime().speaker(), &engine) != before {
                    state.broadcast_ws(&json!({ "type": "actors:updated", "actors": state.list_actors(None)["actors"] }));
                }
            });
            return known;
        }
        self.ask_for_voices(speaker, engine)
    }

    /// Asks an engine now what it offers. When it doesn't say, what it said before counts.
    pub(crate) fn ask_for_voices(&self, speaker: &Speaker, engine: &str) -> Arc<Vec<Value>> {
        let said = speaker.voices_of(engine);
        let mut all = held(&self.chats().voices);
        let (asked, known) = all.entry(engine.to_string()).or_default();
        *asked = Some(Instant::now());
        if !said.is_empty() && **known != said {
            self.identities().keep_voices_said(engine, &said);
            *known = Arc::new(said);
        }
        Arc::clone(known)
    }

    /// Something about the engines changed, so each one is asked again as soon as somebody needs its voices.
    pub(crate) fn asks_for_voices_again(&self) {
        held(&self.chats().voices).values_mut().for_each(|(asked, _)| *asked = None);
    }

    /// The voices these would speak with now.
    pub(crate) fn voices_now(&self, who: &[String]) -> HashMap<String, ItsVoice> {
        let speaker = self.voice_runtime().speaker();
        let Some(engine) = speaker.engine() else { return HashMap::new() };
        self.identities().voices_with(engine, &self.offered_by(&speaker, engine), speaker.language(), who).unwrap_or_else(|problem| {
            eprintln!("xdive-service: no voices with {engine}: {problem}");
            HashMap::new()
        })
    }

    /// Puts `voice` on every row of the list.
    pub(crate) fn give_voices(&self, rows: &mut [Value]) {
        let key = |row: &Value| row["canonical_key"].as_str().or(row["id"].as_str()).unwrap_or("").to_string();
        let voices = self.voices_now(&rows.iter().map(key).collect::<Vec<_>>());
        for row in rows {
            row["voice"] = json!(voices.get(&key(row)).map(|voice| &voice.id));
        }
    }

    /// The voice a line is said in by an engine: the one the person chose for who says it, else the one `asked` for, else its own, and
    /// the `usual` one for whoever has none. It's always one that the engine offers, as long as it's known what it offers.
    pub(crate) fn voice_of_line(&self, speaker: &Speaker, engine: &str, who: Option<&str>, asked: Option<&str>, usual: Option<&str>) -> Option<String> {
        let offered = self.offered_by(speaker, engine);
        let its = who.and_then(|who| {
            let its = self.identities().voice_to_speak(engine, &offered, speaker.language(), who);
            its.unwrap_or_else(|problem| {
                eprintln!("xdive-service: no voice for {who} with {engine}: {problem}");
                None
            })
        });
        let asked = asked.map(str::trim).filter(|asked| !asked.is_empty() && !its.as_ref().is_some_and(|its| its.by_person));
        let asked = asked.and_then(|asked| if offered.is_empty() { Some(asked.to_string()) } else { named(asked, &offered) });
        asked.or(its.map(|its| its.id)).or_else(|| best(&[usual], &offered)).or(usual.map(String::from))
    }

    pub(crate) fn who_is_here(&self, asks: Option<&str>) -> String {
        let (_, programs) = crate::wake::load_runtime_rules_and_catalog(None);
        let listed = self.list_actors(None);
        in_words(listed["actors"].as_array().map_or(&[], Vec::as_slice), &self.ais_at_work(), &programs, asks)
    }

    /// The chat that started this one, by the key it goes by now. An app can write it down after the chat came.
    fn starter_of(&self, own: &[String], started_in: Option<String>, key: &str) -> Option<String> {
        let name = started_in.or_else(|| own.iter().find_map(|name| self.title_resolver().started_in(name)))?;
        Some(self.identities().resolve_alias(&name).unwrap_or(name)).filter(|name| name != key)
    }

    /// One row for each chat, with the name and the face of its lasting identity, the app it runs in, the AI that
    /// started it and all its connections. `id` stays the connection to talk to: the one in use, or the newest.
    pub(crate) fn one_row_for_each_chat(&self, rows: Vec<Value>) -> Vec<Value> {
        let mut out: Vec<Value> = Vec::with_capacity(rows.len());
        let mut at: HashMap<String, usize> = HashMap::new();
        for mut row in rows {
            let id = text(&row, "id").to_string();
            let seat = self.chats().seat(&id);
            if seat.as_ref().map_or_else(|| held(&self.chats().coming).contains_key(connection(&id)), |seat| seat.waits) {
                continue;
            }
            let mut names: Vec<String> = ["canonical_key", "id", "session_id"].iter().map(|field| text(&row, field).to_string()).collect();
            if let Some(Seat { who, own, shows, .. }) = seat {
                let key = who.canonical_key.clone();
                is_who(&mut row, who);
                for (field, value) in shows.into_iter().filter(|(_, value)| !value.is_null()) {
                    row[field] = value;
                }
                if row["parent"].is_null() {
                    row["parent"] = json!(self.starter_of(&own, None, &key));
                }
                row["model_provider"] = json!(own.iter().find_map(|name| self.title_resolver().model_provider_of(name)));
                names = own;
            }
            // Said only when it is known: without the field, nobody can tell.
            if let Some(at_work) = names.iter().find_map(|name| self.title_resolver().at_work(name)) {
                row["at_work"] = json!(at_work);
            }
            row["connections"] = json!([id]);
            let key = Some(text(&row, "canonical_key")).filter(|key| !key.is_empty()).unwrap_or(&id).to_string();
            match at.get(&key) {
                None => {
                    at.insert(key, out.len());
                    out.push(row);
                }
                Some(&i) => out[i] = join(out[i].take(), row),
            }
        }
        // A pending question may still carry the previous connection, and what talks for a chat in here has one of its own. Keep it as an alias only,
        // never as a live recipient, and never across the reuse of an anonymous seat.
        for (id, seat) in held(&self.chats().seats).iter() {
            let key = &seat.who.canonical_key;
            let is_only_a_name = crate::within::is_one(id) || seat.left.is_some_and(|when| when.elapsed() < FORGOTTEN);
            if seat.waits || key.starts_with("seat:") || !is_only_a_name {
                continue;
            }
            if let Some(&i) = at.get(key) {
                if let Some(ids) = out[i]["connections"].as_array_mut() {
                    if !ids.iter().any(|existing| existing == id) {
                        ids.push(json!(id));
                    }
                }
            }
        }
        out
    }
}

/// What a row shows of who it is.
pub(crate) fn is_who(row: &mut Value, who: PeerIdentity) {
    row["name"] = json!(who.call_name);
    row["named_by_you"] = json!(who.name_source == "user_renamed");
    row["canonical_key"] = json!(who.canonical_key);
    row["avatar_seed"] = json!(who.avatar_seed);
    row["pinned"] = json!(who.pinned);
}

/// Two rows of one chat as one.
fn join(a: Value, b: Value) -> Value {
    let rank = |row: &Value| (row["only_seen"] != true, row["present"].as_u64().unwrap_or(0) > 0);
    let idle = |row: &Value| row["idle_s"].as_f64().unwrap_or(f64::MAX);
    // Both open within seconds of each other. After that, the one the AI calls is the one in use.
    let b_is_main = match rank(&b).cmp(&rank(&a)) {
        std::cmp::Ordering::Equal if (idle(&a) - idle(&b)).abs() > 5.0 => idle(&b) < idle(&a),
        std::cmp::Ordering::Equal => connection(text(&b, "id")) >= connection(text(&a, "id")) && !text(&b, "id").contains('#'),
        order => order.is_gt(),
    };
    let (mut main, mut other) = if b_is_main { (b, a) } else { (a, b) };
    // An added AI keeps its cursor id even while a connection is speaking for it.
    if text(&main, "canonical_key").starts_with("peer:") {
        main["id"] = main["canonical_key"].clone();
    }
    let more = other["connections"].take();
    if let (Some(all), Value::Array(more)) = (main["connections"].as_array_mut(), more) {
        all.extend(more);
    }
    for flag in ["on_call", "held", "speaking", "can_hear"] {
        main[flag] = json!(main[flag] == true || other[flag] == true);
    }
    if let Value::Object(other) = other {
        for (field, value) in other.into_iter().filter(|(field, _)| field != "only_seen") {
            if main[&field].is_null() {
                main[&field] = value;
            }
        }
    }
    main
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::ServiceConfig;
    use std::sync::LazyLock;

    /// What this computer says about the made-up connections of these tests.
    pub static TOLD: LazyLock<Mutex<HashMap<String, (Option<String>, Vec<Program>)>>> = LazyLock::new(Mutex::default);

    fn rows() -> Vec<Value> {
        crate::wake::load_runtime_rules_and_catalog(None).1
    }

    /// Programs nearest first, as "name" or "name in App.app".
    fn place(names: Value, kind: &str, inside: &[&str]) -> Place {
        let program = |(n, words): (usize, &&str)| {
            let (name, app) = words.split_once(" in ").map_or((*words, None), |(name, app)| (name, Some(format!("/Applications/{app}"))));
            Program { pid: 100 + n as u32, names: [name.to_string(), name.to_string()], app, ..Default::default() }
        };
        Place { inside: inside.iter().enumerate().map(program).collect(), ..Place::said(Some(kind), names.as_object()) }
    }

    fn own(place: &Place, store: &[(&str, &str)]) -> Names {
        names_of_chat(place, &rows(), &|session| store.iter().find(|(s, _)| *s == session).map(|(_, chat)| chat.to_string()))
    }

    const T3: &str = "T3 Code (Nightly) in T3 Code (Nightly).app";

    #[test]
    fn a_program_is_known_by_what_it_calls_itself_or_by_what_runs() {
        for (says, id) in [
            ("claude-code", "claude-code"),
            ("claude", "claude-code"),
            ("codex-mcp-client", "codex"),
            ("cursor-vscode", "cursor"),
            ("Visual Studio Code", "vscode"),
            ("claude-ai", "claude-desktop"),
            ("gemini-cli-mcp-client", "gemini-cli"),
            ("opencode", "opencode"),
        ] {
            assert_eq!(row_of(says, &rows()).map(|r| r["id"].clone()), Some(json!(id)), "{says}");
        }
        for says in ["", "codexy", "something-new"] {
            assert_eq!(row_of(says, &rows()), None, "{says}");
        }
        for (inside, id) in [
            (&["claude", "zsh", "login", "Terminal in Terminal.app"][..], Some("claude-code")),
            (&["Claude in Claude.app"], Some("claude-desktop")),
            (&["claude", "Claude in Claude.app"], Some("claude-code")),
            (&["Cursor Helper (Plugin) in Cursor.app", "Cursor in Cursor.app"], Some("cursor")),
            (&["agy", T3], Some("antigravity")),
            (&["zed in Zed.app"], Some("zed-acp")),
            (&["node", T3], None),
        ] {
            assert_eq!(program_of(&place(json!({}), "mcp-stdio", inside), &rows()).and_then(|r| r["id"].as_str()), id, "{inside:?}");
        }
    }

    #[test]
    fn a_chat_in_a_host_app_is_that_chat_whatever_session_it_runs() {
        let names = |session| place(json!({ "T3CODE_THREAD_ID": "thread-1", "CLAUDE_CODE_SESSION_ID": session }), "claude-code", &["claude", T3, T3]);
        assert_eq!(own(&names("s1"), &[]).own, ["t3:thread-1", "session:s1"]);
        assert_eq!(own(&names("s2"), &[]).own[0], "t3:thread-1");
        // Codex runs all its chats in one program, so only the app's own store says which chat a session is.
        let codex = place(json!({ "CODEX_SESSION_ID": "s3" }), "codex-mcp-client", &["codex", T3]);
        assert_eq!(own(&codex, &[("s3", "t3:thread-9")]).own, ["t3:thread-9", "session:s3"]);
    }

    #[test]
    fn an_ai_that_another_ai_started_is_somebody_else() {
        // Codex started by the Claude in a T3 chat: every name but its own was handed down.
        let names = json!({ "T3CODE_THREAD_ID": "thread-1", "CLAUDE_CODE_SESSION_ID": "s1" });
        let codex = place(names, "codex-mcp-client", &["codex", "zsh", "claude", T3]);
        assert_eq!(own(&codex, &[("s1", "t3:thread-1")]), Names { own: vec![], started_in: Some("t3:thread-1".into()) });
        // The same program inside itself replaces the session but keeps the app's name.
        let names = json!({ "T3CODE_THREAD_ID": "thread-1", "CLAUDE_CODE_SESSION_ID": "s2" });
        let claude = place(names, "claude-code", &["claude", "zsh", "claude", T3]);
        assert_eq!(own(&claude, &[("s1", "t3:thread-1")]), Names { own: vec!["session:s2".into()], started_in: Some("t3:thread-1".into()) });
        // One that the chat's AI runs and that no row knows, such as a script that calls itself "mcp".
        let names = json!({ "T3CODE_THREAD_ID": "thread-1", "CLAUDE_CODE_SESSION_ID": "s1" });
        for (kind, holder) in [("mcp", "python3"), ("kimi-cli", "kimi")] {
            let new = place(names.clone(), kind, &[holder, "zsh", "claude", T3]);
            assert_eq!(own(&new, &[("s1", "t3:thread-1")]), Names { own: vec![], started_in: Some("t3:thread-1".into()) }, "{kind}");
            let in_the_app = place(json!({ "T3CODE_THREAD_ID": "thread-2" }), kind, &[holder, T3]);
            assert_eq!(own(&in_the_app, &[]).own, ["t3:thread-2"], "{kind}");
        }
        // A program that starts itself again is still one.
        let twice = place(json!({ "CLAUDE_CODE_SESSION_ID": "s4" }), "claude-code", &["claude", "claude", "zsh"]);
        assert_eq!(own(&twice, &[]), Names { own: vec!["session:s4".into()], started_in: None });
    }

    #[test]
    fn an_ai_that_outlives_the_chat_it_was_started_in_is_somebody_else() {
        // `nohup claude -p … &`, or in tmux: the app is gone from around it, but its name for the chat was handed down.
        let names = json!({ "T3CODE_THREAD_ID": "thread-1", "CLAUDE_CODE_SESSION_ID": "s2" });
        let bundled = "claude in T3 Code (Nightly).app";
        for inside in [&["claude"][..], &["claude", "zsh", "tmux"], &[bundled]] {
            let alone = place(names.clone(), "claude-code", inside);
            assert_eq!(own(&alone, &[]), Names { own: vec!["session:s2".into()], started_in: Some("t3:thread-1".into()) }, "{inside:?}");
            assert_eq!(alone.app(&rows()), None, "the app that brings its program along is not around it");
        }
        let codex = place(names.clone(), "codex-mcp-client", &["codex"]);
        assert_eq!(own(&codex, &[]), Names { own: vec![], started_in: Some("t3:thread-1".into()) });
        // An app of the person's own, opened from a chat once, is nobody's helper.
        let cursor = place(names.clone(), "cursor-vscode", &["Cursor Helper (Plugin) in Cursor.app", "Cursor in Cursor.app"]);
        assert_eq!(own(&cursor, &[]), Names::default());
        // Where this computer says nothing about the programs, the names are all there is.
        assert_eq!(own(&place(names, "claude-code", &[]), &[]).own, ["t3:thread-1", "session:s2"]);
    }

    fn state(name: &str) -> ServiceState {
        let dir = std::env::temp_dir().join(format!("xdive-chats-{name}-{}-{}", std::process::id(), now_unix_ms()));
        std::fs::create_dir_all(&dir).unwrap();
        state_in(&dir)
    }

    fn state_in(dir: &std::path::Path) -> ServiceState {
        ServiceState::new(ServiceConfig { enable_native_engines: false, auto_approve_rules_path: dir.join("auto-approve-rules.json"), ..Default::default() })
    }

    fn connect(state: &ServiceState, client: &str, req: Value) {
        state.register_present(client, req.as_object().unwrap()).unwrap();
    }

    fn list(state: &ServiceState) -> Vec<Value> {
        state.list_actors(None)["actors"].as_array().unwrap().clone()
    }

    fn voice_of(state: &ServiceState, who: &str) -> String {
        let key = state.who(who).unwrap().canonical_key;
        state.voices_now(std::slice::from_ref(&key)).remove(&key).map(|voice| voice.id).unwrap_or_default()
    }

    fn t3(thread: &str, session: &str) -> Value {
        json!({ "kind": "claude-code", "where": { "T3CODE_THREAD_ID": thread, "CLAUDE_CODE_SESSION_ID": session } })
    }

    #[test]
    fn a_chat_reads_only_its_own_record() {
        let state = state("own-names");
        // Codex, started by the Claude in a T3 chat, brings the names of both along.
        let client = "mcp_rust_1f_900841";
        held(&TOLD).insert(client.to_string(), (Some("/a".into()), place(json!({}), "codex-mcp-client", &["codex", "claude", T3]).inside));
        connect(&state, client, json!({ "kind": "codex-mcp-client", "where": { "T3CODE_THREAD_ID": "thread-1", "CLAUDE_CODE_SESSION_ID": "s1", "CODEX_SESSION_ID": "s3" } }));
        assert_eq!(state.chats().own_names(client), Some(vec!["s3".to_string()]));
        assert_eq!(state.chats().own_names("nobody"), None);
    }

    #[test]
    fn a_chat_that_connects_twice_is_one_ai_with_a_name_and_its_app() {
        let state = state("twice");
        connect(&state, "mcp_rust_1a_900501", t3("thread-1", "s1"));
        connect(&state, "mcp_rust_1b_900502", t3("thread-1", "s1"));
        connect(&state, "mcp_rust_1c_900503", t3("thread-2", "s2"));
        let rows = list(&state);
        assert_eq!(rows.len(), 2, "{rows:?}");
        assert_eq!(rows[0]["connections"].as_array().unwrap().len(), 2);
        assert_eq!(rows[0]["id"], "mcp_rust_1b_900502");
        assert_eq!((&rows[0]["harness_id"], &rows[0]["program"], &rows[0]["provider"]), (&json!("t3-code"), &json!("claude-code"), &json!("claude")));
        assert_eq!(rows[0]["thread_id"], "thread-1");
        let names: HashSet<&str> = rows.iter().map(|r| text(r, "name")).collect();
        assert!(names.len() == 2 && names.iter().all(|n| !n.is_empty() && !n.contains('_')), "{names:?}");
        assert_eq!(state.whoami("mcp_rust_1a_900501")["name"], rows[0]["name"], "it can tell the person its own name");
        assert_eq!(state.resolve_actor_where("mcp_rust_1a_900501").0, "mcp_rust_1b_900502", "either connection finds it");
    }

    #[test]
    fn a_question_keeps_its_connection_when_the_chat_returns_on_another_one() {
        let state = state("old-question");
        let (old, new) = ("mcp_rust_1a_900591", "mcp_rust_1b_900592");
        connect(&state, old, t3("thread-1", "s1"));
        state.leave_the_list(old);
        assert!(list(&state).is_empty());
        connect(&state, new, t3("thread-1", "s1"));
        let rows = list(&state);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["id"], new);
        assert!(texts(&rows[0]["connections"]).any(|id| id == old));
    }

    #[test]
    fn an_ai_that_comes_is_not_called_like_the_person() {
        let first = |person: Option<&str>| {
            let state = state(person.unwrap_or("nobody-yet"));
            if let Some(name) = person {
                state.profile_stateful_op("create", json!({ "name": format!("{name} Rivera") }).as_object().unwrap(), Some("human")).unwrap();
            }
            connect(&state, "mcp_rust_1a_900501", t3("thread-1", "s1"));
            list(&state)[0]["name"].as_str().unwrap().to_string()
        };
        let name = first(None);
        assert_eq!(first(None), name, "a new computer gives the same chat the same name");
        assert_ne!(first(Some(&name)), name);
    }

    #[test]
    fn an_ai_reads_who_is_here_in_words() {
        let programs = [json!({ "id": "t3-code", "name": "T3 Code" })];
        let rows = [
            json!({ "id": "c1", "connections": ["c1", "c1b"], "name": "Juno", "harness_id": "t3-code", "session_title": "Fix\n the  menu", "can_hear": true }),
            json!({ "id": "c2", "connections": ["c2"], "name": "Colin", "harness_id": "one-nobody-knows", "only_seen": true }),
            json!({ "id": "c3", "connections": ["c3"], "name": null, "can_hear": true }),
            json!({ "id": "mcp_rust_1_77", "connections": ["mcp_rust_1_77"], "name": "Vupas", "harness_id": "t3-code", "can_hear": true }),
            json!({ "id": "c4", "connections": ["c4"], "name": "Beth", "session_id": "s4", "can_hear": false }),
        ];
        let doing = [json!({ "id": "t9", "pid": 77, "state": "working", "say": "Editing code" }), json!({ "id": "t4", "session": "s4", "pid": null, "state": "needs-you", "say": "Needs you" })];
        let juno = "You are Juno, in T3 Code, in the chat “Fix the menu”.";
        let others = "Vupas, in T3 Code: Editing code. Hears you now.\nBeth: Waits for the person.\nColin: Not at work now.";
        assert_eq!(in_words(&rows, &doing, &programs, Some("c1b")), format!("{juno}\n{others}"));
        assert_eq!(in_words(&rows[..1], &doing, &programs, Some("c1")), format!("{juno}\nNobody else is here."));
        assert_eq!(in_words(&[], &doing, &programs, Some("c1")), "Nobody else is here.");

        let state = state("words");
        connect(&state, "mcp_rust_1a_900501", t3("thread-1", "s1"));
        connect(&state, "mcp_rust_1c_900503", t3("thread-2", "s2"));
        let ask = |op: &str, ask: Value| crate::socket::dispatch_op(&state, op, ask.as_object().unwrap(), Some("mcp_rust_1a_900501"), None).unwrap();
        let other = list(&state).into_iter().find(|row| row["thread_id"] == "thread-2").unwrap();
        let (said, name) = (ask("actors", json!({ "in_words": true })), text(&other, "name"));
        assert!(said.as_str().is_some_and(|said| said.starts_with("You are ") && said.contains(&format!("\n{name}, in T3 Code"))), "{said}");
        assert!(ask("actors", json!({}))["actors"].is_array(), "a program still gets the whole list");
        ask("actor_steer", json!({ "text": "hello there", "targeted_actor_ids": [name], "invoke_bridge": false }));
        assert!(state.hear_line(None, Some("mcp_rust_1a_900501"), Duration::ZERO, || false).is_none(), "not for the one that said it");
        let heard = state.hear_line(None, Some("mcp_rust_1c_900503"), Duration::ZERO, || false);
        let heard = heard.expect("the name in the line is enough to reach it").text;
        assert!(heard.starts_with("[from ") && heard.contains("not from the person") && heard.ends_with("hello there"), "{heard}");
    }

    #[test]
    fn a_name_the_person_gave_survives_a_reconnect_and_a_restart() {
        let state = state("rename");
        let dir = state.data_dir_resolved();
        connect(&state, "mcp_rust_1a_900501", t3("thread-1", "s1"));
        connect(&state, "mcp_rust_1b_900502", t3("thread-1", "s1"));
        // The app sends the key it was shown. An older app sends the connection.
        let rename = |key: &str, name: &str| state.rename_peer_identity(key, json!({ "name": name }).as_object().unwrap()).unwrap();
        rename(text(&list(&state)[0], "canonical_key"), "Biscuit");
        assert_eq!(list(&state)[0]["name"], "Biscuit");
        rename("mcp_rust_1a_900501", "Waffle");
        assert_eq!((list(&state).len(), &list(&state)[0]["name"]), (1, &json!("Waffle")));
        state.release_present("mcp_rust_1a_900501");
        state.release_present("mcp_rust_1b_900502");
        connect(&state, "mcp_rust_2a_900777", t3("thread-1", "a-new-session"));
        let row = list(&state).into_iter().find(|row| row["present"] == 1).unwrap();
        assert_eq!((&row["name"], &row["named_by_you"]), (&json!("Waffle"), &json!(true)));
        drop(state);
        let state = state_in(&dir);
        connect(&state, "mcp_rust_3a_900888", t3("thread-1", "one-more"));
        assert_eq!(list(&state)[0]["name"], "Waffle");
    }

    #[test]
    fn three_ais_keep_their_own_character_over_a_reconnect_and_a_restart() {
        let state = state("characters");
        let dir = state.data_dir_resolved();
        let threads = ["thread-1", "thread-2", "thread-3"];
        let sets = ["emoji/🦊", "flat-cool-animals/fox", "dimensional-studio/lisa"];
        let come = |state: &ServiceState, round: u32| {
            for (n, thread) in threads.iter().enumerate() {
                connect(state, &format!("mcp_rust_{round}{n}_90{round}00{n}"), t3(thread, &format!("s{n}")));
            }
        };
        let give = |state: &ServiceState, key: &str, character: &str, by_person: bool| {
            state.rename_peer_identity(key, json!({ "character": character, "lock_as_user": by_person }).as_object().unwrap()).unwrap()
        };
        let worn = |state: &ServiceState| {
            let rows = list(state);
            threads.map(|thread| {
                let row = rows.iter().find(|row| row["thread_id"] == thread && row["present"] == 1).unwrap_or_else(|| panic!("{thread} in {rows:?}"));
                text(row, "character").to_string()
            })
        };
        come(&state, 1);
        assert!(list(&state).iter().all(|row| row.get("character").is_none()), "nobody has one until it is chosen");
        let before: HashMap<String, Value> = list(&state).iter().map(|row| (text(row, "thread_id").to_string(), row["name"].clone())).collect();
        for (thread, set) in threads.iter().zip(sets) {
            let rows = list(&state);
            let key = text(rows.iter().find(|row| row["thread_id"] == *thread).unwrap(), "canonical_key");
            assert_eq!(give(&state, key, set, true)["character"], set);
        }
        assert_eq!(worn(&state), sets);
        assert!(list(&state).iter().all(|row| before[text(row, "thread_id")] == row["name"] && row["named_by_you"] == false), "a face renames nobody");

        for (n, _) in threads.iter().enumerate() {
            state.release_present(&format!("mcp_rust_1{n}_90100{n}"));
        }
        come(&state, 2);
        assert_eq!(worn(&state), sets, "after a reconnect");
        drop(state);
        let state = state_in(&dir);
        come(&state, 3);
        assert_eq!(worn(&state), sets, "after a restart");

        // An AI gives itself one by its connection, and never over the person's choice.
        give(&state, "mcp_rust_30_903000", "pastel-vinyl-toys/sky-seal", false);
        assert_eq!(worn(&state), sets);
        give(&state, "mcp_rust_30_903000", "", true);
        assert_eq!(worn(&state)[0], "", "taken back");
        give(&state, "mcp_rust_30_903000", "pastel-vinyl-toys/sky-seal", false);
        assert_eq!(worn(&state)[0], "pastel-vinyl-toys/sky-seal");
        for bad in ["fox", "../x", "a/../b", "/etc/passwd", "set/"] {
            assert!(state.rename_peer_identity("mcp_rust_30_903000", json!({ "character": bad }).as_object().unwrap()).is_err(), "{bad}");
        }
    }

    #[test]
    fn a_merged_ai_keeps_the_character_the_person_chose() {
        let store = crate::identities::IdentityStore::open_in_memory().unwrap();
        let ai = |key: &str| store.resolve_or_assign(ResolveIdentityReq { canonical_key: key.into(), ..Default::default() }).unwrap();
        let older = ai("t3:one");
        std::thread::sleep(Duration::from_millis(2));
        ai("session:two");
        store.set_character("session:two", "bright-badge-animals/panda", true).unwrap();
        std::thread::sleep(Duration::from_millis(2));
        store.set_character(&older.canonical_key, "flat-cool-animals/cat", false).unwrap();
        let one = store.register_alias("t3:one", "session:two", "same_chat").unwrap();
        for key in [one.as_str(), "t3:one", "session:two"] {
            assert_eq!(store.character_of(key).as_deref(), Some("bright-badge-animals/panda"), "{key}");
        }
        // A face chosen for it while it only had a seat goes with it when it says who it is.
        ai("seat:codex:a:1");
        store.set_character("seat:codex:a:1", "emoji/🤖", true).unwrap();
        store.identity_of_chat(&["t3:three".to_string()], Some("seat:codex:a:1"), ResolveIdentityReq::default()).unwrap();
        assert_eq!(store.character_of("t3:three").as_deref(), Some("emoji/🤖"));
        assert_eq!(store.character_of("seat:codex:a:1"), None, "the seat is free again");
        // One it gave itself in its seat never takes the place of one the person chose.
        ai("seat:codex:b:1");
        store.set_character("seat:codex:b:1", "flat-cool-animals/dog", false).unwrap();
        store.identity_of_chat(&["t3:three".to_string()], Some("seat:codex:b:1"), ResolveIdentityReq::default()).unwrap();
        assert_eq!(store.character_of("t3:three").as_deref(), Some("emoji/🤖"));
        assert_eq!(store.character_of("seat:codex:b:1"), None);
        // One that was only seen at work has no name here, and can still be given a face.
        store.set_character("agy:only-seen", "flat-cool-animals/owl", true).unwrap();
        assert_eq!(store.character_of("agy:only-seen").as_deref(), Some("flat-cool-animals/owl"));
        assert!(store.get_identity("agy:only-seen").is_none());
    }

    #[test]
    fn removing_an_ai_removes_every_connection_of_its_chat() {
        let state = state("remove");
        connect(&state, "mcp_rust_1a_900501", t3("thread-1", "s1"));
        connect(&state, "mcp_rust_1b_900502", t3("thread-1", "s1"));
        connect(&state, "mcp_rust_1c_900503", t3("thread-2", "s2"));
        let ask = json!({ "actor_id": "mcp_rust_1b_900502" });
        state.kick_actor(ask.as_object().unwrap());
        let left = list(&state);
        assert_eq!((left.len(), &left[0]["thread_id"]), (1, &json!("thread-2")));
        state.unkick_actor(ask.as_object().unwrap());
        connect(&state, "mcp_rust_1d_900504", t3("thread-1", "s1"));
        assert_eq!(list(&state).len(), 2);
    }

    /// Connects a program that gives its chat no name. `holder` is the number of the program that started the connection.
    fn sit(state: &ServiceState, client: &str, kind: &str, holder: u32) {
        runs(client, kind, holder);
        connect(state, client, json!({ "kind": kind }));
    }

    fn runs(client: &str, kind: &str, holder: u32) {
        let mut inside = place(json!({}), kind, &[SERVICE_NAME, "something"]).inside;
        inside[1].pid = holder;
        held(&TOLD).insert(client.to_string(), (Some("/a".into()), inside));
    }

    #[test]
    fn may_i_is_only_for_a_program_xdive_started() {
        let state = state("may-i");
        let _turn = crate::wake::Runs::now(900831, None);
        let ask = json!({ "tool_name": "Read", "input": { "file_path": "/notes" }, "tool_use_id": "read" });
        let call = |client| crate::socket::dispatch_op(&state, "may_i", ask.as_object().unwrap(), Some(client), None).unwrap();
        sit(&state, "mcp_900832", "claude-code", 900831);
        sit(&state, "mcp_900834", "claude-code", 900833);
        let start = Instant::now();
        assert_eq!(call("mcp_900832"), json!({ "behavior": "deny", "message": "xDive isn't open, so nobody can be asked. Say what you need for it, and that you can do it once xDive is open." }));
        assert!(start.elapsed() < Duration::from_secs(1));
        // The app is open, and the person has agreed to nothing yet. This has nothing to do with their screen, so they're asked all the same.
        let (_, told) = state.subscribe_ws();
        std::thread::scope(|scope| {
            let answer = scope.spawn(|| call("mcp_900832"));
            let request = loop {
                let said: Value = serde_json::from_str(&told.recv_timeout(Duration::from_secs(5)).unwrap()).unwrap();
                if said["type"] == "confirm.request" { break said["data"].clone() }
            };
            assert_eq!((&request["summary"], &request["stays"]), (&json!("read notes.\n/notes"), &json!(true)));
            let reply = json!({ "confirm_id": request["confirm_id"], "approved": true });
            let answers = |client| crate::socket::dispatch_op(&state, "confirm_reply", reply.as_object().unwrap(), client, None);
            assert!(answers(Some("mcp_900832")).is_err(), "an AI answers no question, least of all its own");
            assert_eq!(answers(None).unwrap()["ok"], true);
            assert_eq!(answer.join().unwrap(), json!({ "behavior": "allow", "updatedInput": { "file_path": "/notes" } }));
        });
        let refused = json!({ "behavior": "deny", "message": "Only a program xDive started can ask this way." });
        assert_eq!(call("mcp_900834"), refused);
        state.release_present("mcp_900832");
        assert_eq!(call("mcp_900832"), refused);
    }

    /// Nobody can say whose program it is on every computer. Then nothing is claimed, and the tool stays on its list.
    #[test]
    fn whose_program_it_is_is_said_only_when_it_is_known() {
        let state = state("whose");
        let _turn = crate::wake::Runs::now(900841, None);
        sit(&state, "mcp_900842", "claude-code", 900841);
        sit(&state, "mcp_900844", "claude-code", 900843);
        assert_eq!(["mcp_900842", "mcp_900844", "mcp_900846"].map(|client| state.chats().is_ours(client)), [Some(true), Some(false), None]);
    }

    #[test]
    fn may_i_is_listed_only_for_our_program_and_its_answer_reaches_it_over_mcp() {
        use crate::mcp_stdio::{handle_jsonrpc_message, stay_present, McpSessionContext, McpStdioConfig};
        use std::sync::{atomic::{AtomicBool, Ordering}, mpsc};
        use std::thread;

        let state = Arc::new(state("may-i-mcp"));
        let socket_path = std::env::temp_dir().join(format!("xdive-may-i-{}.sock", std::process::id()));
        let server = crate::socket::SocketServer::bind(socket_path.clone()).unwrap();
        let stop = Arc::new(AtomicBool::new(false));
        let (service, done) = (Arc::clone(&state), Arc::clone(&stop));
        let serving = thread::spawn(move || server.run(service, done));
        let (tell, told) = mpsc::channel();
        state.computer_rpc().attach_session_owned("person", true, tell);
        let _turn = crate::wake::Runs::now(900835, None);
        for (ours, holder) in [(false, 900836), (true, 900835)] {
            let client = format!("mcp_rust_{holder}_{}", std::process::id());
            runs(&client, "claude-code", holder);
            let mut ctx = McpSessionContext::new(McpStdioConfig {
                socket_path: socket_path.clone(),
                data_dir: Some(state.data_dir_resolved()),
                client_id: client.clone(),
                token: None,
                hold_present: true,
                where_map: json!({}),
            });
            ctx.client_kind = Some("claude-code".into());
            let gone = Arc::new(AtomicBool::new(false));
            let here = stay_present(&ctx, &gone).unwrap();
            let list = handle_jsonrpc_message(&json!({ "id": 1, "method": "tools/list" }), &mut ctx).unwrap();
            assert_eq!(list["result"]["tools"].as_array().unwrap().iter().any(|tool| tool["name"] == "xdive_may_i"), ours);
            assert!(!ctx.called.load(Ordering::Acquire), "listing tools isn't a call");
            if ours {
                let input = json!({ "command": "pwd", "description": "Show the current folder" });
                let args = json!({ "tool_name": "Bash", "input": input, "tool_use_id": "one", "who": "Somebody else", "approved": true });
                let call = json!({ "id": 2, "method": "tools/call", "params": { "name": "xdive_may_i", "arguments": args } });
                thread::scope(|scope| {
                    let answer = scope.spawn(|| handle_jsonrpc_message(&call, &mut ctx).unwrap());
                    let request = loop {
                        let raw = told.recv_timeout(Duration::from_secs(3)).unwrap();
                        let said: Value = serde_json::from_str(&raw).unwrap();
                        if said["type"] == "confirm.request" { break said["data"].clone() }
                    };
                    state.computer_rpc().resolve_confirm_reply(request["confirm_id"].as_str().unwrap(), true);
                    assert_eq!(request["who"], state.chats().name_of(&client).unwrap());
                    let allowed = json!({ "behavior": "allow", "updatedInput": input });
                    assert_eq!(answer.join().unwrap()["result"], json!({ "content": [{ "type": "text", "text": allowed.to_string() }], "isError": false }));
                });
            }
            gone.store(true, Ordering::Release);
            here.join().unwrap();
        }
        stop.store(true, Ordering::Release);
        let _ = std::os::unix::net::UnixStream::connect(socket_path);
        serving.join().unwrap();
    }

    fn names(rows: &[Value]) -> HashSet<String> {
        rows.iter().filter(|r| r["present"] == 1).map(|r| text(r, "name").to_string()).collect()
    }

    #[test]
    fn a_program_that_gives_its_chats_no_name_gets_the_same_seat_back() {
        let state = state("seats");
        sit(&state, "mcp_rust_a1_900501", "cursor-vscode", 10);
        sit(&state, "mcp_rust_a2_900502", "cursor-vscode", 10);
        sit(&state, "mcp_rust_a3_900503", "cursor-vscode", 20);
        let first = names(&list(&state));
        assert_eq!(first.len(), 2, "one program is one, two programs are two: {first:?}");
        state.release_present("mcp_rust_a3_900503");
        sit(&state, "mcp_rust_a4_900504", "cursor-vscode", 30);
        assert_eq!(names(&list(&state)), first);
    }

    #[test]
    #[cfg_attr(not(target_os = "macos"), ignore = "only macOS tells the service which program a connection belongs to, see src/programs.rs")]
    fn two_windows_of_one_program_keep_their_own_names_when_xdive_starts_again() {
        let state = state("windows");
        let dir = state.data_dir_resolved();
        // Two programs that really run, so xdive can see that they are still there.
        let mut windows: Vec<std::process::Child> = (0..2).map(|_| std::process::Command::new("/bin/sleep").arg("3600").spawn().unwrap()).collect();
        let ids: Vec<String> = windows.iter().map(|window| format!("mcp_rust_{:x}_{}", now_unix_ms(), window.id())).collect();
        let name_of = |state: &ServiceState, id: &str| who_is(&list(state), id).map(|row| text(row, "name").to_string()).unwrap();
        for (n, id) in ids.iter().enumerate() {
            sit(&state, id, "cursor-vscode", 10 + n as u32);
        }
        let first: Vec<String> = ids.iter().map(|id| name_of(&state, id)).collect();
        assert_ne!(first[0], first[1]);
        drop(state);
        let state = state_in(&dir);
        // Somebody new is faster than the two, and they come back the other way round.
        sit(&state, "mcp_rust_a5_900505", "cursor-vscode", 30);
        for (n, id) in ids.iter().enumerate().rev() {
            sit(&state, id, "cursor-vscode", 10 + n as u32);
        }
        let now: Vec<String> = ids.iter().map(|id| name_of(&state, id)).collect();
        let all = names(&list(&state)).len();
        windows.iter_mut().for_each(|window| drop(window.kill().and_then(|()| window.wait())));
        assert_eq!((now, all), (first, 3));
    }

    #[test]
    fn those_that_come_at_the_same_moment_are_as_many_as_they_are() {
        let state = Arc::new(state("at-once"));
        let come = |n: u32| {
            let state = Arc::clone(&state);
            std::thread::spawn(move || sit(&state, &format!("mcp_rust_b{n}_90060{n}"), "cursor-vscode", 40 + n))
        };
        (0..8).map(come).collect::<Vec<_>>().into_iter().for_each(|one| one.join().unwrap());
        assert_eq!(names(&list(&state)).len(), 8);
    }

    #[test]
    fn removing_an_ai_that_has_only_a_seat_keeps_nobody_else_out() {
        let state = state("remove-seat");
        sit(&state, "mcp_rust_c1_900701", "cursor-vscode", 10);
        let key = text(&list(&state)[0], "canonical_key").to_string();
        assert!(key.starts_with("seat:"), "{key}");
        state.kick_actor(json!({ "actor_id": key }).as_object().unwrap());
        assert!(list(&state).is_empty());
        assert!(state.is_kicked_request(Some("mcp_rust_c1_900701"), &Map::new()), "it stays out itself");
        state.release_present("mcp_rust_c1_900701");
        sit(&state, "mcp_rust_c2_900702", "cursor-vscode", 20);
        let (_, is_out) = state.register_present_handle("mcp_rust_c2_900702", &Map::new(), None);
        assert!(!is_out.load(std::sync::atomic::Ordering::Acquire), "{}", state.list_kicked_actors());
        assert_eq!(list(&state).len(), 1);
    }

    #[test]
    fn a_chat_that_tells_its_name_later_keeps_the_one_it_was_given() {
        let state = state("later");
        let (_, heard) = state.subscribe_ws();
        let joined = || heard.try_iter().filter_map(|m| serde_json::from_str::<Value>(&m).ok()).filter(|m| m["type"] == JOINED).map(|m| text(&m["actor"], "canonical_key").to_string()).collect::<Vec<_>>();
        *held(&state.chats().quiet_until) = Instant::now();
        // One Codex program holds many chats, and each says which it is with its first call. Until then nobody can use it.
        sit(&state, "mcp_rust_d1_900801", "codex-mcp-client", 10);
        sit(&state, "mcp_rust_d2_900802", "codex-mcp-client", 10);
        assert!(list(&state).is_empty() && joined().is_empty());
        let given = state.chats().name_of("mcp_rust_d1_900801").unwrap();
        let tells = |client: &str, chat: &str| state.touch_client(client, Some("codex-mcp-client"), json!({ "CODEX_SESSION_ID": chat }).as_object());
        tells("mcp_rust_d1_900801", "chat-1");
        tells("mcp_rust_d2_900802", "chat-2");
        assert_eq!(names(&list(&state)).len(), 2);
        assert_eq!(joined(), ["session:chat-1", "session:chat-2"]);
        assert_eq!(state.identities().get_identity("session:chat-1").unwrap().call_name, given);
        // Its seat is free again, and the next chat there is somebody else. One that never says which chat it is, is here
        // from its first call on.
        state.release_present("mcp_rust_d1_900801");
        sit(&state, "mcp_rust_d3_900803", "codex-mcp-client", 10);
        state.touch_client("mcp_rust_d3_900803", None, None);
        let new = names(&list(&state));
        assert!(new.len() == 2 && !new.contains(&given), "{new:?}");
        // The first one comes back as itself.
        tells("mcp_rust_d3_900803", "chat-1");
        assert!(names(&list(&state)).contains(&given));
    }

    #[test]
    fn what_the_person_chose_goes_with_the_chat() {
        let store = crate::identities::IdentityStore::open_in_memory().unwrap();
        let come = |names: &[&str], before: Option<&str>| {
            std::thread::sleep(Duration::from_millis(2));
            store.identity_of_chat(&names.iter().map(|name| name.to_string()).collect::<Vec<_>>(), before, ResolveIdentityReq::default()).unwrap()
        };
        let choose = |key: &str, name: Option<&str>, voice: Option<&str>, by_person: bool| {
            store.rename_identity(key, name, by_person.then_some(true), None, by_person).unwrap();
            if let Some(voice) = voice { store.choose_voice(key, "one", voice, true).unwrap(); }
        };
        let voice = |who: &PeerIdentity| store.voices_with("one", &[], None, &[who.canonical_key.clone()]).unwrap().remove(&who.canonical_key).map(|voice| (voice.id, voice.by_person));
        let chosen = |id: &str| Some((id.to_string(), true));
        let seat = "seat:codex:a:1";
        // A voice chosen before the chat said that it was here before.
        let was = come(&["session:one"], None).call_name;
        come(&[seat, "client:mcp_rust_1_1"], None);
        choose(seat, None, Some("am_puck"), true);
        let is = come(&["session:one"], Some(seat));
        assert_eq!((voice(&is), is.call_name, is.pinned), (chosen("am_puck"), was, true));
        assert!(store.get_identity(seat).is_none(), "the seat is free again");
        assert!(!voice(&come(&[seat], None)).is_some_and(|(_, by_person)| by_person), "and nobody chose for the next one");
        // The same for a chat that is new.
        come(&[seat, "client:mcp_rust_1_2"], None);
        choose(seat, Some("Biscuit"), Some("bf_emma"), true);
        let is = come(&["session:two"], Some(seat));
        assert_eq!((is.call_name.as_str(), voice(&is), is.pinned), ("Biscuit", chosen("bf_emma"), true));
        assert_eq!(store.resolve_alias("client:mcp_rust_1_2").as_deref(), Some("session:two"), "its connection is found again");
        // A seat that nobody touched keeps its name for the next one.
        let next = come(&[seat], None).call_name;
        come(&["session:one"], Some(seat));
        assert_eq!(come(&[seat], None).call_name, next);
        // Two that turn out to be one: the person's name beats the one an older AI asked for, and the voice comes along.
        come(&["t3:x"], None);
        choose("t3:x", Some("Helper"), None, false);
        come(&["session:y"], None);
        choose("session:y", Some("Waffle"), None, true);
        come(&["session:z"], None);
        choose("session:z", None, Some("am_adam"), true);
        let one = come(&["t3:x", "session:y", "session:z"], None);
        assert_eq!((one.call_name.as_str(), voice(&one), one.pinned), ("Waffle", chosen("am_adam"), true));
    }

    #[test]
    fn who_spoke_before_it_was_known_goes_on_in_the_same_voice() {
        let store = crate::identities::IdentityStore::open_in_memory().unwrap();
        let come = |names: &[&str], before: Option<&str>| {
            store.identity_of_chat(&names.iter().map(|name| name.to_string()).collect::<Vec<_>>(), before, ResolveIdentityReq::default()).unwrap().canonical_key
        };
        let offered: Vec<Value> = ["af_bea", "af_cleo", "am_ed", "am_finn"].iter().map(|id| json!({ "id": id })).collect();
        let says = |who: &str| {
            let voice = store.voice_to_speak("one", &offered, None, who).unwrap().unwrap().id;
            store.was_heard(who, "one", &voice);
            voice
        };
        let seat = "seat:codex:a:1";
        come(&[seat, "client:mcp_rust_1_1"], None);
        let voice = says(seat);
        let chat = come(&["session:one"], Some(seat));
        assert_eq!(says(&chat), voice, "its own words from before don't take its voice away");
        // Also when it was here before. Then it has the voice it had then.
        come(&[seat, "client:mcp_rust_1_2"], None);
        says(seat);
        assert_eq!(says(&come(&["session:one"], Some(seat))), voice);
    }

    #[test]
    fn an_ai_has_its_name_and_voice_connected_seen_or_gone() {
        let state = state("who");
        let client = "mcp_rust_1a_900711";
        connect(&state, client, t3("thread-1", "s1"));
        let name = state.chats().name_of(client).unwrap();
        state.rename_peer_identity(client, json!({ "voice": "am_puck" }).as_object().unwrap()).unwrap();
        let who = |id: &str| state.who(id).map(|who| (who.call_name, voice_of(&state, &who.canonical_key)));
        let itself = Some((name, "am_puck".to_string()));
        for id in [client, "t3:thread-1", "session:s1"] {
            assert_eq!(who(id), itself, "{id}");
        }
        state.leave_the_list(client);
        assert_eq!(who(client), itself);
        assert_eq!(who("nobody"), None);
    }

    /// The app asks for the list all day long, also when nobody uses the computer.
    #[test]
    fn a_list_of_fifty_asks_the_identities_as_often_as_one_of_ten() {
        t3_is_installed();
        let state = state_in(&folder("fifty"));
        let (store, engine) = (state.identities(), state.voice_runtime().speaker().engine().unwrap().to_string());
        let voices = (0..300).map(|n| json!({ "id": format!("v{n}"), "sex": (["female", "male"][n % 2]) })).collect();
        held(&state.chats().voices).insert(engine.clone(), (Some(Instant::now()), Arc::new(voices)));
        for n in 0..300 {
            let key = format!("t3:thread-{n}");
            store.resolve_or_assign(ResolveIdentityReq { canonical_key: key.clone(), explicit_name: Some(format!("Ai{n}")), ..Default::default() }).unwrap();
            store.register_alias(&key, &format!("session:s{n}"), "same_chat").unwrap();
            store.set_character(&key, &format!("emoji/{n}"), true).unwrap();
            if n % 2 == 0 {
                store.choose_voice(&key, &engine, &format!("v{n}"), false).unwrap();
            }
        }
        state.add_custom_adapter(&json!({ "id": "custom-test", "harness_kind": "turn", "name": "Test", "command": "/bin/true" })).unwrap();
        // Half of them connect and are pinned, and the person added the others.
        let come = |some: std::ops::Range<usize>| {
            for n in some {
                connect(&state, &format!("mcp_rust_{:x}_{}", n + 16, 901_000 + n), t3(&format!("thread-{n}"), &format!("s{n}")));
                organize(&state, "lists_pin", json!({ "row": format!("ai:t3:thread-{n}") }));
                state.spawn_peer(json!({ "adapter_id": "custom-test", "harness_kind": "turn", "name": format!("Added{n}") }).as_object().unwrap()).unwrap();
            }
            list(&state);
            let before = store.times_asked();
            let rows = list(&state);
            (rows.len(), store.times_asked() - before)
        };
        let ((ten, asked), (fifty, again)) = (come(0..5), come(5..25));
        assert_eq!((ten, fifty), (10, 50));
        assert!(asked == again && again < 20, "{asked} times for ten, {again} for fifty");

        // What another program writes there is in the very next list.
        let row = |key: &str| row_of_key(&state, key).unwrap();
        for n in [4, 5] {
            let row = row(&format!("t3:thread-{n}"));
            assert_eq!((&row["name"], &row["character"]), (&json!(format!("Ai{n}")), &json!(format!("emoji/{n}"))));
        }
        assert_eq!(row("t3:thread-4")["voice"], "v4");
        let added = list(&state).iter().find(|row| row["name"] == "Added7").unwrap()["canonical_key"].as_str().unwrap().to_string();
        let other = crate::identities::IdentityStore::open(store.db_path().unwrap().parent().unwrap()).unwrap();
        for key in ["t3:thread-4", &added] {
            other.choose_voice(key, &engine, "v299", false).unwrap();
            other.set_character(key, "emoji/new", true).unwrap();
            assert_eq!((&row(key)["voice"], &row(key)["character"]), (&json!("v299"), &json!("emoji/new")), "{key}");
        }
        other.rename_identity(&added, Some("Renamed"), Some(true), None, true).unwrap();
        assert_eq!((&row(&added)["name"], &row(&added)["pinned"]), (&json!("Renamed"), &json!(true)));
    }

    /// Every open session looks by itself, all day long.
    #[test]
    fn who_looks_again_and_again_shares_one_list_and_who_asks_gets_a_new_one() {
        t3_is_installed();
        let state = state_in(&folder("one-list"));
        let come = |n: usize| connect(&state, &format!("mcp_rust_1f_{}", 902_000 + n), t3(&format!("thread-{n}"), &format!("s{n}")));
        let look = || state.who_is_there_lately(Duration::from_secs(3600))["actors"].as_array().unwrap().len();
        let asked = || state.identities().times_asked();
        come(1);
        list(&state);
        let before = asked();
        assert_eq!(list(&state).len(), 1);
        let once = asked() - before;
        for _ in 0..30 {
            assert_eq!(look(), 1);
        }
        assert_eq!((asked() - before) / once, 1, "lists worked out for one that asked and thirty that looked");

        // Whoever asks sees at once who came, and from then on so does everybody who looks.
        come(2);
        assert_eq!((list(&state).len(), look()), (2, 2));
        // A list that is too old is no longer good enough, and one of only some of them never counts as the list.
        come(3);
        assert_eq!(state.list_actors(json!({ "provider": "nobody" }).as_object())["count"], 0);
        assert_eq!(state.who_is_there_lately(Duration::ZERO)["count"], 3);
    }

    #[test]
    fn an_added_program_connects_as_itself_before_it_reports_its_chat() {
        let state = state("added");
        let dir = state.data_dir_resolved();
        let command = "/bin/sh -c 'echo $$ > pid; while [ ! -e go ]; do sleep 0.02; done'";
        state.add_custom_adapter(&json!({"id": "custom-test", "harness_kind": "turn", "name": "Test", "command": command})).unwrap();
        let added = state.spawn_peer(json!({"adapter_id": "custom-test", "harness_kind": "turn", "name": "Ada", "workdir": dir}).as_object().unwrap()).unwrap();
        let id = added["peer"]["id"].as_str().unwrap();
        let before = list(&state)[0].clone();
        state.dispatch_wake_or_steer(&[id.to_string()], "hello", "text");
        let until = Instant::now() + Duration::from_secs(10);
        let pid = loop {
            if let Some(pid) = std::fs::read_to_string(dir.join("pid")).ok().and_then(|s| s.trim().parse().ok()) {
                break pid;
            }
            assert!(Instant::now() < until, "the program never started");
            std::thread::sleep(Duration::from_millis(10));
        };
        let client = "mcp_rust_1a_900730";
        sit(&state, client, "claude-code", pid);
        let rows = list(&state);
        std::fs::write(dir.join("go"), "").unwrap();
        assert_eq!(rows.len(), 1, "{rows:?}");
        assert_eq!(state.chats().key_of(client).as_deref(), Some(id));
        for field in ["id", "canonical_key", "name", "avatar_seed", "voice"] {
            assert_eq!(rows[0][field], before[field], "{field}");
        }
        pick(&state, &[client]);
        state.stop_peer(id).unwrap();
        assert!(list(&state).is_empty(), "taken out, it doesn't come back as one that rests");
        assert_eq!(state.targeted_actor_ids_snapshot(), ["nobody"]);
    }

    fn pick(state: &ServiceState, who: &[&str]) -> Value {
        state.set_targeted_actors(json!({ "actor_ids": who }).as_object().unwrap()).unwrap()["targeted_actor_ids"].take()
    }

    fn organize(state: &ServiceState, op: &str, args: Value) -> Value {
        crate::socket::dispatch_op(state, op, args.as_object().unwrap(), None, None).unwrap_or_else(|e| panic!("{op}: {}", e.message()))
    }

    /// The program that wakes the chats of T3, also on a computer without it. Nothing here runs it.
    fn t3_is_installed() {
        static ONCE: std::sync::Once = std::sync::Once::new();
        ONCE.call_once(|| {
            use std::os::unix::fs::PermissionsExt;
            let dir = std::env::temp_dir().join(format!("xdive-chats-t3-{}", std::process::id()));
            std::fs::create_dir_all(&dir).unwrap();
            std::fs::write(dir.join("t3"), "#!/bin/sh\n").unwrap();
            std::fs::set_permissions(dir.join("t3"), std::fs::Permissions::from_mode(0o755)).unwrap();
            std::env::set_var("PATH", format!("{}:{}", std::env::var("PATH").unwrap_or_default(), dir.display()));
        });
    }

    #[test]
    fn a_picked_chat_is_still_picked_over_a_new_connection() {
        let state = state("picked-again");
        let [before, now, other] = ["mcp_rust_1a_900801", "mcp_rust_1b_900802", "mcp_rust_1c_900803"];
        connect(&state, before, t3("thread-1", "s1"));
        connect(&state, other, t3("thread-2", "s2"));
        assert_eq!(pick(&state, &[before]), json!([before]));
        let then = Instant::now();
        state.leave_the_list(before);
        // It has a new memory too.
        connect(&state, now, t3("thread-1", "s3"));
        assert_eq!(state.targeted_actor_ids_snapshot(), [now], "also before anybody looked at the list");
        assert_eq!(list(&state).len(), 2);
        assert_eq!((state.targeted_actor_ids_snapshot(), state.chosen_at(then)), (vec![now.to_string()], vec![now.to_string()]));
        state.enqueue_heard_line("How far are you?", &state.targeted_actor_ids_snapshot());
        let reads = |who: &str| state.voice_runtime().hear(&state.room_keys(&[who.to_string()]), Duration::ZERO, || false).map(|heard| heard.text);
        assert_eq!((reads(other), reads(now).as_deref()), (None, Some("How far are you?")));
    }

    #[test]
    fn a_picked_chat_that_rests_stays_in_the_list_and_is_woken() {
        t3_is_installed();
        let dir = std::env::temp_dir().join(format!("xdive-chats-rests-{}-{}", std::process::id(), now_unix_ms()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = state_in(&dir);
        let [picked, other, unknown] = ["mcp_rust_1a_900811", "mcp_rust_1b_900812", "mcp_rust_1c_900813"];
        connect(&state, picked, t3("thread-1", "s1"));
        connect(&state, other, t3("thread-2", "s2"));
        // Nothing says how to wake this one.
        connect(&state, unknown, json!({ "kind": "claude-code" }));
        let name = list(&state).iter().find(|row| row["id"] == picked).unwrap()["name"].clone();
        pick(&state, &[picked, unknown]);
        for client in [picked, other, unknown] {
            state.leave_the_list(client);
        }
        let rests = |state: &ServiceState| {
            let listed = state.list_actors(None);
            let rows = listed["actors"].as_array().unwrap();
            assert_eq!((rows.len(), &listed["on_call_count"]), (1, &json!(0)), "{rows:?}");
            for (field, is) in [("id", json!("t3:thread-1")), ("canonical_key", json!("t3:thread-1")), ("name", name.clone()), ("rests", json!(true)), ("can_hear", json!(false)), ("speaking", json!(false)), ("connections", json!([]))] {
                assert_eq!(rows[0][field], is, "{field}");
            }
            assert!(state.listening_actors(None).is_empty(), "what is said to everybody isn't for it");
            assert_eq!(state.targeted_actor_ids_snapshot()[0], "t3:thread-1");
        };
        rests(&state);
        let received = dir.join("received");
        let rules = json!({ "message": "{text}", "message_with_metadata": "{text}", "routes": [{ "id": "local", "needs": ["T3CODE_THREAD_ID"], "run": ["/bin/sh", "-c", "cat >> \"$0\"; echo \" $1\" >> \"$0\"", received, "{T3CODE_THREAD_ID}"] }] });
        let told = state.dispatch_with_rules(&state.targeted_actor_ids_snapshot()[..1], "the words", "voice", rules, vec![]);
        let until = Instant::now() + Duration::from_secs(20);
        let words = || std::fs::read_to_string(&received).unwrap_or_default();
        while !words().ends_with('\n') && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(words(), "the words thread-1\n", "{told:?}");
        // xdive starts again, and then the chat comes back.
        drop(state);
        let state = state_in(&dir);
        rests(&state);
        let again = "mcp_rust_1d_900814";
        connect(&state, again, t3("thread-1", "s1"));
        assert_eq!(state.targeted_actor_ids_snapshot()[0], again);
        let rows = list(&state);
        assert_eq!((rows.len(), &rows[0]["id"], &rows[0]["rests"]), (1, &json!(again), &Value::Null), "{rows:?}");
        state.leave_the_list(again);
        rests(&state);
        pick(&state, &[]);
        assert!(list(&state).is_empty(), "nobody picked it any more");
    }

    #[test]
    fn a_pinned_chat_that_rests_stays_in_the_list_while_they_talk_with_somebody_else() {
        t3_is_installed();
        let dir = std::env::temp_dir().join(format!("xdive-chats-pinned-{}-{}", std::process::id(), now_unix_ms()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = state_in(&dir);
        let [pinned, other] = ["mcp_rust_1a_900841", "mcp_rust_1b_900842"];
        connect(&state, pinned, t3("thread-1", "s1"));
        connect(&state, other, t3("thread-2", "s2"));
        pick(&state, &[other]);
        let row = |state: &ServiceState| list(state).into_iter().find(|row| row["canonical_key"] == "t3:thread-1");
        let name = row(&state).unwrap()["name"].clone();
        state.leave_the_list(pinned);
        assert_eq!(row(&state), None, "nobody counts on it");
        connect(&state, pinned, t3("thread-1", "s1"));
        organize(&state, "lists_pin", json!({ "row": "ai:t3:thread-1" }));
        list(&state);
        state.leave_the_list(pinned);
        let is = |state: &ServiceState, rests: bool| {
            let row = row(state).unwrap();
            assert_eq!((&row["name"], &row["rests"], &row["at_work"]), (&name, &json!(rests), &json!(!rests)), "{row}");
        };
        is(&state, true);
        assert_eq!(state.targeted_actor_ids_snapshot(), [other], "they still talk with the other one");
        assert_eq!(state.listening_actors(None).len(), 1, "what is said to everybody isn't for one that rests");
        // Its app says that it works before its program is here.
        state.title_resolver().says_at_work("thread-1", true);
        is(&state, false);
        state.title_resolver().says_at_work("thread-1", false);
        let state = state_in(&dir);
        state.title_resolver().says_at_work("thread-1", false);
        is(&state, true);
        organize(&state, "lists_pin", json!({ "row": "ai:t3:thread-1", "pinned": false }));
        assert_eq!(row(&state), None);
    }

    #[test]
    fn a_chat_that_took_the_name_of_a_picked_one_that_rests_is_picked() {
        let state = state("took-the-name");
        let (_, events) = state.subscribe_ws();
        let [handed, picked, older, helper, claims] = ["mcp_rust_1a_900821", "mcp_rust_1b_900822", "mcp_rust_1c_900823", "mcp_rust_1d_900824", "mcp_rust_1e_900825"];
        connect(&state, handed, t3("thread-1", "s1"));
        let name = list(&state)[0]["name"].clone();
        let called = |thread: &str, session: &str| {
            let mut chat = t3(thread, session);
            chat["name"] = name.clone();
            chat
        };
        // One that says its name is there with it and without it.
        let leaves = |client: &str| [client.to_string(), format!("{client}#{}", name.as_str().unwrap().to_lowercase())].iter().for_each(|id| state.leave_the_list(id));
        connect(&state, picked, called("thread-2", "s2"));
        connect(&state, older, called("thread-3", "s3"));
        for (key, at_ms) in [("t3:thread-3", 1_000), ("t3:thread-2", 2_000), ("t3:thread-1", 3_000)] {
            state.identities().began(key, at_ms);
        }
        assert_eq!(state.set_targeted_actors(json!({ "actor_ids": [picked] }).as_object().unwrap()).unwrap()["picked"], json!(["t3:thread-2"]));
        organize(&state, "lists_pin", json!({ "row": "ai:t3:thread-2" }));
        let moved = || events.try_iter().filter_map(|text| serde_json::from_str::<Value>(&text).ok()).filter(|event| event["type"] == "picked:changed").map(|event| event["picked"].clone()).collect::<Vec<_>>();
        leaves(picked);
        let is_here = |id: &str| list(&state).into_iter().find(|row| row["id"] == id && row["name"] == name).unwrap();
        is_here(handed);
        is_here(older);
        assert_eq!(state.targeted_actor_ids_snapshot(), ["t3:thread-2"], "one name was only handed out, and the other chat is older");
        held(&TOLD).insert(helper.to_string(), (None, place(json!({}), "claude-code", &[SERVICE_NAME, "claude", "zsh", "claude", T3]).inside));
        connect(&state, helper, called("thread-2", "s4"));
        assert_eq!(is_here(helper)["parent"], "t3:thread-2");
        assert_eq!(state.targeted_actor_ids_snapshot(), ["t3:thread-2"], "a helper is somebody else");
        assert!(moved().is_empty(), "the app knows what the person pressed there");
        connect(&state, claims, called("thread-5", "s5"));
        is_here(claims);
        assert_eq!(state.targeted_actor_ids_snapshot(), [claims]);
        assert_eq!((moved(), &state.get_targeted_actors()["picked"]), (vec![json!(["t3:thread-5"])], &json!(["t3:thread-5"])));
        let shown = organize(&state, "lists_show", json!({}))["rows"].take();
        let first = |key: &str| shown.as_array().unwrap().iter().filter(|row| row["key"] == key).map(|row| row["pinned"] == true).collect::<Vec<_>>();
        assert_eq!((&shown[0]["key"], first("ai:t3:thread-5")), (&json!("ai:t3:thread-5"), vec![true]), "it stands where the other one was pinned: {shown}");
        assert!(!first("ai:t3:thread-2").contains(&true));
        connect(&state, picked, called("thread-2", "s2"));
        is_here(picked);
        assert_eq!(state.targeted_actor_ids_snapshot(), [claims], "it stays with that one");
        leaves(claims);
        is_here(picked);
        assert_eq!(state.targeted_actor_ids_snapshot(), ["t3:thread-5"], "also while that one is away");
    }

    fn folder(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("xdive-chats-{name}-{}-{}", std::process::id(), now_unix_ms()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn row_of_key(state: &ServiceState, key: &str) -> Option<Value> {
        list(state).into_iter().find(|row| row["canonical_key"] == key)
    }

    #[test]
    fn a_new_chat_that_calls_itself_like_one_that_rests_is_picked_and_pinned() {
        t3_is_installed();
        let state = state_in(&folder("goes-on"));
        let [drew, new] = ["mcp_rust_1a_900851", "mcp_rust_1b_900852"];
        let names_itself = |client: &str| crate::socket::dispatch_op(&state, "change_ai", json!({ "name": "Drew" }).as_object().unwrap(), Some(client), None);
        connect(&state, drew, t3("thread-1", "s1"));
        names_itself(drew).unwrap();
        connect(&state, new, t3("thread-2", "s2"));
        state.identities().began("t3:thread-1", 1_000);
        pick(&state, &[drew]);
        organize(&state, "lists_pin", json!({ "row": "ai:t3:thread-1" }));
        assert!(names_itself(new).is_err(), "Drew is here");
        state.leave_the_list(drew);
        assert_eq!(row_of_key(&state, "t3:thread-1").unwrap()["rests"], true);
        names_itself(new).unwrap();
        let rows = list(&state);
        assert_eq!((rows.len(), &rows[0]["name"], state.targeted_actor_ids_snapshot()), (1, &json!("Drew"), vec![new.to_string()]), "{rows:?}");
        assert_eq!(state.pinned_in_lists().unwrap(), ["t3:thread-2"]);
    }

    #[test]
    fn a_pinned_chat_that_was_never_seen_here_rests_there() {
        t3_is_installed();
        let state = state_in(&folder("never-seen"));
        state.identities().resolve_or_assign(ResolveIdentityReq { canonical_key: "session:s1".into(), explicit_name: Some("Isla".into()), ..Default::default() }).unwrap();
        state.identities().register_alias("session:s1", "t3:thread-1", "chat").unwrap();
        organize(&state, "lists_pin", json!({ "row": "ai:session:s1", "present": ["ai:session:s1"] }));
        let rows = list(&state);
        assert_eq!((rows.len(), &rows[0]["name"], &rows[0]["rests"]), (1, &json!("Isla"), &json!(true)), "{rows:?}");
        assert_eq!(state.resolve_actor_where("session:s1").2["T3CODE_THREAD_ID"], "thread-1", "it can be woken");
    }

    #[test]
    fn nobody_else_gets_the_name_of_one_they_count_on() {
        t3_is_installed();
        let state = state_in(&folder("name-stays"));
        let [picked, pinned, other] = ["mcp_rust_1a_900861", "mcp_rust_1b_900862", "mcp_rust_1c_900863"];
        for (client, thread) in [(picked, "thread-1"), (pinned, "thread-2"), (other, "thread-3")] { connect(&state, client, t3(thread, thread)); }
        pick(&state, &[picked]);
        organize(&state, "lists_pin", json!({ "row": "ai:t3:thread-2" }));
        list(&state);
        for client in [picked, pinned, other] { state.leave_the_list(client); }
        let stays = state.all_who_stay();
        assert!(["t3:thread-1", "t3:thread-2"].iter().all(|key| stays.contains(&key.to_string())) && !stays.contains(&"t3:thread-3".to_string()), "{stays:?}");
        // Two weeks later a name is free again, and the one they like is hers.
        let isla = row_of_key(&state, "t3:thread-2").unwrap()["name"].clone();
        state.identities().was_seen("t3:thread-2", now_unix_ms() - 15 * 86_400_000);
        let new = |live_keys: Vec<String>, key: &str| state.identities().resolve_or_assign(ResolveIdentityReq { canonical_key: key.into(), favorites: vec![serde_json::from_value(json!({ "name": isla })).unwrap()], live_keys, ..Default::default() }).unwrap().call_name;
        assert_ne!(json!(new(stays, "t3:thread-4")), isla);
        assert_eq!(json!(new(Vec::new(), "t3:thread-5")), isla, "that is what kept it");
    }

    #[test]
    fn a_pinned_chat_that_was_taken_out_is_gone() {
        t3_is_installed();
        let dir = folder("taken-out");
        for (way, rests) in [("stop", true), ("stop", false), ("kick", true), ("kick", false)] {
            let dir = dir.join(format!("{way}-{rests}"));
            std::fs::create_dir_all(&dir).unwrap();
            let state = state_in(&dir);
            connect(&state, "mcp_rust_1a_900871", t3("thread-1", "s1"));
            organize(&state, "lists_pin", json!({ "row": "ai:t3:thread-1" }));
            list(&state);
            if rests { state.leave_the_list("mcp_rust_1a_900871"); }
            let id = list(&state)[0]["id"].as_str().unwrap().to_string();
            // In another room it was pinned under the name it had before, and nobody has looked there since.
            state.identities().register_alias("t3:thread-1", "session:before", "chat").unwrap();
            organize(&state, "lists_pin", json!({ "room": "design", "row": "ai:session:before", "present": ["ai:session:before"] }));
            let done = if way == "stop" { state.stop_peer(&id).unwrap() } else { state.kick_actor(json!({ "actor_id": id }).as_object().unwrap()) };
            assert_eq!((&done["removed"], list(&state).len(), state.pinned_in_lists()), (&json!(true), 0, Some(Vec::new())), "{way}, rests: {rests}");
        }
    }

    #[test]
    fn a_chat_that_ends_in_an_open_group_is_gone_and_not_woken() {
        t3_is_installed();
        let dir = folder("group");
        let state = state_in(&dir);
        let three = ["mcp_rust_1a_900881", "mcp_rust_1b_900882", "mcp_rust_1c_900883"];
        for (client, thread) in three.iter().zip(["thread-1", "thread-2", "thread-3"]) { connect(&state, client, t3(thread, thread)); }
        organize(&state, "lists_pin", json!({ "row": "ai:t3:thread-3" }));
        let told = organize(&state, "set_targeted_actors", json!({ "targeted_actor_ids": three, "group": true }));
        assert_eq!((&told["targeted_actor_ids"], &told["picked"]), (&json!(three), &json!([])));
        list(&state);
        state.leave_the_list(three[0]);
        assert_eq!((list(&state).len(), state.targeted_actor_ids_snapshot()), (2, vec![three[1].to_string(), three[2].to_string()]));
        state.leave_the_list(three[2]);
        assert_eq!(row_of_key(&state, "t3:thread-3").unwrap()["rests"], true, "who is pinned stays");
        assert_eq!(state.targeted_actor_ids_snapshot(), [three[1]], "but a line to the group doesn't wake it");
        state.leave_the_list(three[1]);
        list(&state);
        assert_eq!(state.targeted_actor_ids_snapshot(), ["nobody"], "never everybody");
        assert!(state_in(&dir).targeted_actor_ids_snapshot().is_empty(), "a group isn't kept");
    }

    #[test]
    fn of_two_quick_clicks_the_last_one_counts() {
        t3_is_installed();
        let state = state_in(&folder("quick"));
        let [drew, emma] = ["mcp_rust_1a_900891", "mcp_rust_1b_900892"];
        connect(&state, drew, t3("thread-1", "s1"));
        connect(&state, emma, t3("thread-2", "s2"));
        let first = std::time::Instant::now();
        let clicks = |who: &str, at| state.clicked(json!({ "targeted_actor_ids": [who] }).as_object().unwrap(), at).unwrap();
        clicks(emma, first + std::time::Duration::from_millis(100));
        assert_eq!(clicks(drew, first)["targeted_actor_ids"], json!([emma]), "it took longer to look up Drew");
        assert_eq!(state.targeted_actor_ids_snapshot(), [emma]);
    }

    #[test]
    fn a_picked_chat_that_was_kicked_is_gone_for_good() {
        t3_is_installed();
        let dir = std::env::temp_dir().join(format!("xdive-chats-kicked-{}-{}", std::process::id(), now_unix_ms()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = state_in(&dir);
        let [rests, here] = ["mcp_rust_1a_900831", "mcp_rust_1b_900832"];
        connect(&state, rests, t3("thread-1", "s1"));
        connect(&state, here, t3("thread-2", "s2"));
        pick(&state, &[rests, here]);
        state.leave_the_list(rests);
        assert_eq!(list(&state).len(), 2);
        let kick = |who: &str| state.kick_actor(json!({ "actor_id": who }).as_object().unwrap());
        assert_eq!(kick("t3:thread-1")["removed"], true);
        assert_eq!((list(&state).len(), state.targeted_actor_ids_snapshot()), (1, vec![here.to_string()]));
        kick(here);
        assert_eq!((list(&state).len(), state.targeted_actor_ids_snapshot()), (0, vec!["nobody".to_string()]), "never everybody");
        let state = state_in(&dir);
        assert_eq!((list(&state).len(), state.targeted_actor_ids_snapshot()), (0, vec!["nobody".to_string()]));
    }

    #[test]
    fn nobody_everybody_and_a_name_that_nobody_knows_stay_as_they_were_said() {
        let dir = std::env::temp_dir().join(format!("xdive-chats-as-said-{}-{}", std::process::id(), now_unix_ms()));
        std::fs::create_dir_all(&dir).unwrap();
        for (said, mode) in [(json!(["bot-one", "bot-two"]), "subset"), (json!(["nobody"]), "subset"), (json!([]), "all")] {
            let ids: Vec<&str> = texts(&said).collect();
            assert_eq!(pick(&state_in(&dir), &ids), said);
            let state = state_in(&dir);
            assert!(list(&state).is_empty());
            let is = state.get_targeted_actors();
            assert_eq!((&is["targeted_actor_ids"], &is["mode"]), (&said, &json!(mode)));
        }
    }

    #[test]
    fn an_ai_that_xdive_runs_is_here_between_its_turns() {
        // Nobody else stays in the list once the connection has ended.
        let dir = std::env::temp_dir().join(format!("xdive-chats-turns-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let state = ServiceState::new(ServiceConfig { enable_native_engines: false, listener_ttl_s: -1.0, auto_approve_rules_path: dir.join("auto-approve-rules.json"), ..Default::default() });
        let program = |(n, name): (u32, &str)| Program { pid: n, names: [name.to_string(), name.to_string()], ..Default::default() };
        let [ours, theirs, helper] = ["mcp_rust_1a_900721", "mcp_rust_1b_900722", "mcp_rust_1d_900727"];
        let turn = crate::wake::Runs::now(900723, None);
        // One that xdive started, one that the person runs, and one that the first started for its own work.
        for (client, session, inside) in [
            (ours, "s1", vec![(900723, "claude"), (900725, SERVICE_NAME)]),
            (theirs, "s2", vec![(900724, "claude"), (900725, SERVICE_NAME)]),
            (helper, "s3", vec![(900728, "claude"), (900729, "zsh"), (900723, "claude"), (900725, SERVICE_NAME)]),
        ] {
            held(&TOLD).insert(client.into(), (Some("/workspace/site".into()), inside.into_iter().map(program).collect()));
            connect(&state, client, json!({ "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": session } }));
        }
        assert_eq!(list(&state).len(), 3);
        drop(turn);
        for client in [ours, theirs, helper] {
            state.release_present(client);
        }
        let rows = list(&state);
        assert_eq!((rows.len(), &rows[0]["id"], &rows[0]["present"], hears(&rows[0])), (1, &json!(ours), &json!(0), true), "{rows:?}");
        let (id, _, place, folder) = state.resolve_actor_where(ours);
        assert_eq!((id.as_str(), &place["CLAUDE_CODE_SESSION_ID"], folder), (ours, &json!("s1"), Some("/workspace/site".into())), "it can be written to");
        // Two minutes later its next turn is a new connection of the same AI, and nobody hears that somebody joined.
        held(&state.chats().seats).get_mut(ours).unwrap().left = Instant::now().checked_sub(Duration::from_secs(120));
        *held(&state.chats().quiet_until) = Instant::now();
        let (_, heard) = state.subscribe_ws();
        let again = "mcp_rust_1c_900726";
        connect(&state, again, json!({ "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": "s1" } }));
        assert_eq!((list(&state).len(), &list(&state)[0]["name"]), (1, &rows[0]["name"]));
        assert!(heard.try_iter().all(|told| !told.contains(JOINED)));
        // The person takes it away.
        state.leave_the_list(ours);
        state.leave_the_list(again);
        assert!(list(&state).is_empty());
    }

    #[test]
    fn a_chat_that_said_it_out_loud_did_so_over_any_connection() {
        let state = state("spoke");
        connect(&state, "mcp_rust_1a_900701", t3("thread-1", "s1"));
        connect(&state, "mcp_rust_1c_900703", t3("thread-2", "s2"));
        let [key, other] = ["mcp_rust_1a_900701", "mcp_rust_1c_900703"].map(|client| state.chats().key_of(client).unwrap());
        // The program that goes on with a chat connects anew.
        let woken = now_unix_ms();
        let again = "mcp_rust_1b_900702";
        connect(&state, again, t3("thread-1", "s1"));
        assert!(!state.chats().spoke_since(&key, woken));
        state.chats().spoke(again);
        assert!(state.chats().spoke_since(&key, woken) && !state.chats().spoke_since(&other, woken));
        // It still did when it has said more about itself, and it did not in the next turn.
        state.touch_client(again, None, json!({ "cwd": "/somewhere" }).as_object());
        assert!(state.chats().spoke_since(&key, woken));
        assert!(!state.chats().spoke_since(&key, now_unix_ms() + 1));
    }

    #[test]
    fn a_thread_keeps_its_first_name_when_its_session_connects() {
        let store = crate::identities::IdentityStore::open_in_memory().unwrap();
        let come = |names: &[String]| store.identity_of_chat(names, None, ResolveIdentityReq::default()).unwrap();
        let id = "thread:delegated-task:one";
        let seen = names_of_seen(&format!("session:{id}"), Some(id), "t3-code", None);
        let first = come(&seen);
        let connected = place(json!({ "T3CODE_THREAD_ID": id, "CLAUDE_CODE_SESSION_ID": "run" }), "claude-code", &["claude", T3]);
        let next = come(&own(&connected, &[]).own);
        assert_eq!(first.call_name, next.call_name);
        assert_eq!(first.canonical_key, format!("t3:{id}"));
        assert_eq!(first.canonical_key, next.canonical_key);
        assert_eq!(store.resolve_alias("session:run"), Some(first.canonical_key.clone()));
        let other = come(&names_of_seen("session:launch:one", Some("launch:one"), "t3-code", None));
        let child = place(json!({ "T3CODE_THREAD_ID": id, "CLAUDE_CODE_SESSION_ID": "child" }), "claude-code", &["claude", "zsh", "claude", T3]);
        let helper = come(&own(&child, &[]).own);
        assert_eq!(other.canonical_key, "t3:launch:one");
        assert_eq!(helper.canonical_key, "session:child");
        assert_eq!(store.resolve_alias(&seen[1]), Some(first.canonical_key));
    }

    #[test]
    fn a_split_thread_keeps_its_place_under_either_name() {
        let dir = folder("split");
        let (thread, session) = ("t3:work:one", "session:work:one");
        let state = state_in(&dir);
        let meet = |key: &str| state.identities().resolve_or_assign(ResolveIdentityReq { canonical_key: key.into(), ..Default::default() }).unwrap();
        let first = meet(session);
        state.identities().began(session, 1);
        meet(thread);
        let present = json!(["ai:t3:work:one", "ai:session:work:one"]);
        organize(&state, "lists_group", json!({ "rows": ["ai:t3:work:one"], "name": "Work", "present": present }));
        organize(&state, "lists_pin", json!({ "row": "ai:t3:work:one", "present": present }));
        organize(&state, "lists_name", json!({ "row": "ai:session:work:one", "name": "Draft", "present": present }));
        state.identities().save_counted_on("picked", &[thread, session].map(|key| json!({ "key": key, "row": null })));
        drop(state);

        for _ in 0..2 {
            let state = state_in(&dir);
            assert_eq!(state.identities().get_identity(thread).unwrap().call_name, first.call_name);
            assert_eq!(state.targeted_actor_ids_snapshot(), [session]);
            let shown = organize(&state, "lists_show", json!({ "present": present }));
            let rows = shown["rows"].as_array().unwrap();
            assert_eq!(rows.len(), 2, "{rows:?}");
            assert_eq!(rows[0]["name"], "Work");
            assert_eq!(rows[1]["parent"], rows[0]["id"]);
            assert_eq!(rows[1]["key"], "ai:session:work:one");
            assert_eq!(rows[1]["name"], "Draft");
            assert_eq!(rows[1]["pinned"], true);
            assert_eq!(state.pinned_in_lists().unwrap(), [session]);
        }
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_chat_seen_at_work_is_the_one_its_app_keeps() {
        let names = names_of_seen("agy:c1", Some("c1"), "antigravity", Some("t1"));
        assert_eq!(names, ["t3:t1", "agy:c1", "session:c1"]);
        assert_eq!(names_of_seen("cli:claude:77", Some("s1"), "process", None), ["session:s1", "cli:claude:77"]);
        assert_eq!(names_of_seen("cli:claude:77", None, "process", None), ["cli:claude:77"]);
        // They were two people, whichever of them was here first.
        let store = crate::identities::IdentityStore::open_in_memory().unwrap();
        let come = |names: &[String]| store.identity_of_chat(names, None, ResolveIdentityReq::default()).unwrap();
        assert_ne!(come(&names[1..]).call_name, come(&names[..1]).call_name);
        let one = come(&names).canonical_key;
        assert!(names.iter().all(|name| store.resolve_alias(name).as_ref() == Some(&one)));
    }

    #[test]
    fn somebody_is_meant_by_their_connection_before_their_name() {
        let rows = [
            json!({ "id": "agy:1", "name": "Waffle", "only_seen": true, "idle_s": 0.0 }),
            json!({ "id": "mcp_a", "name": "mcp_b", "idle_s": 5.0 }),
            json!({ "id": "mcp_b", "name": "Waffle", "idle_s": 90.0, "connections": ["mcp_b", "mcp_c"] }),
            json!({ "id": "mcp_d", "name": "waffle", "idle_s": 3.0, "canonical_key": "t3:d" }),
        ];
        for (who, id) in [("mcp_b", "mcp_b"), ("MCP_C", "mcp_b"), ("t3:d", "mcp_d"), ("Waffle", "mcp_d"), ("agy:1", "agy:1")] {
            assert_eq!(who_is(&rows, who).map(|row| text(row, "id")), Some(id), "{who}");
        }
        assert_eq!(who_is(&rows, "nobody"), None);
    }

    #[test]
    fn what_was_only_seen_joins_the_chat_that_is_connected() {
        let state = state("seen");
        connect(&state, "mcp_rust_1a_900501", t3("thread-1", "s1"));
        let key = list(&state)[0]["canonical_key"].clone();
        let rows = state.one_row_for_each_chat(vec![
            json!({ "id": "agy:s1", "canonical_key": key, "only_seen": true, "status": "working", "source": "antigravity" }),
            json!({ "id": "mcp_rust_1a_900501", "canonical_key": key, "present": 1, "on_call": true, "source": null }),
        ]);
        assert_eq!((rows.len(), &rows[0]["id"], &rows[0]["source"]), (1, &json!("mcp_rust_1a_900501"), &json!("antigravity")));
        assert!(rows[0]["only_seen"].is_null());
        assert!(who_is(&rows, "agy:s1").is_some() && who_is(&rows, "agy:s2").is_none());
    }

    #[test]
    fn a_row_says_whether_its_ai_is_at_work_when_that_is_known() {
        let state = state("at-work");
        for (n, session) in ["s1", "s2", "s3"].iter().enumerate() {
            connect(&state, &format!("mcp_rust_1{n}_90050{n}"), t3(&format!("thread-{n}"), session));
        }
        state.title_resolver().says_at_work("s1", true);
        state.title_resolver().says_at_work("s2", false);
        let rows = list(&state);
        let said = |thread: &str| rows.iter().find(|row| row["canonical_key"] == thread).unwrap().get("at_work").cloned();
        assert_eq!((said("t3:thread-0"), said("t3:thread-1"), said("t3:thread-2")), (Some(json!(true)), Some(json!(false)), None));
        // Also one that was only seen.
        let seen = state.one_row_for_each_chat(vec![json!({ "id": "agy:s1", "only_seen": true }), json!({ "id": "agy:s9", "only_seen": true })]);
        assert_eq!((seen[0].get("at_work"), seen[1].get("at_work")), (Some(&json!(true)), None));
    }

    #[test]
    fn a_line_reaches_the_ai_that_was_meant_and_no_other() {
        let state = state("lines");
        let (one, two) = ("mcp_rust_1a_900501", "mcp_rust_1b_900502");
        connect(&state, one, t3("thread-1", "s1"));
        connect(&state, two, t3("thread-2", "s2"));
        let say = |to: &[&str]| state.enqueue_heard_line("hello", &to.iter().map(|who| who.to_string()).collect::<Vec<_>>());
        let hears = |client: &str| state.hear_line(None, Some(client), Duration::ZERO, || false).is_some();
        // By its connection, by its lasting key and by its name.
        let name = state.chats().name_of(one).unwrap();
        for who in [one, "t3:thread-1", &name] {
            say(&[who]);
            assert_eq!((hears(two), hears(one), hears(one)), (false, true, false), "{who}");
        }
        // To both, one of them named twice: each hears it once, on whichever connection asks first.
        connect(&state, "mcp_rust_1c_900503", t3("thread-1", "s1"));
        say(&[one, two, "mcp_rust_1c_900503"]);
        assert_eq!((hears("mcp_rust_1c_900503"), hears(one), hears(two), hears(two)), (true, false, true, false));
        // The other one calls itself like this one's connection, then like its lasting key.
        for name in [one, "t3:thread-1"] {
            let mut who = state.identities().get_identity("t3:thread-2").unwrap();
            who.call_name = name.to_string();
            state.chats().changed(&who);
            say(&[name]);
            assert_eq!((hears(two), hears(one)), (false, true), "called {name}");
        }
        // Said to a name before anybody has it: whoever comes with it hears it.
        say(&["Marmalade"]);
        assert_eq!((hears(one), hears(two)), (false, false));
        connect(&state, "mcp_rust_1d_900504", json!({ "name": "Marmalade", "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": "s4" } }));
        assert!(hears("mcp_rust_1d_900504"));
        // Said to a connection that was gone for a moment: its chat hears it.
        state.release_present(two);
        say(&[two]);
        connect(&state, "mcp_rust_1e_900505", t3("thread-2", "s2"));
        assert!(hears("mcp_rust_1e_900505"));
    }

    #[test]
    fn what_a_connection_says_while_it_is_looked_up_is_not_lost() {
        let state = state("meanwhile");
        let client = "mcp_rust_e1_900901";
        sit(&state, client, "codex-mcp-client", 10);
        let (before, (_, rows)) = (state.chats().seat(client), crate::wake::load_runtime_rules_and_catalog(None));
        state.touch_client(client, None, json!({ "CODEX_SESSION_ID": "chat-1" }).as_object());
        assert_eq!(state.chats().key_of(client).as_deref(), Some("session:chat-1"));
        // The slower of the two started before its chat was known.
        let said = before.clone().unwrap().said;
        assert!(!state.seat_chat_at(client, before, said.clone(), said.look(client, &rows), &rows, None));
        assert_eq!(state.chats().key_of(client).as_deref(), Some("session:chat-1"));
        // And one that finishes after the chat left doesn't bring it back.
        let before = state.chats().seat(client);
        state.release_present(client);
        let said = before.clone().unwrap().said;
        assert!(state.seat_chat_at(client, before, said.clone(), said.look(client, &rows), &rows, None));
        assert!(state.chats().seat(client).unwrap().left.is_some());
        connect(&state, client, json!({}));
        assert!(state.chats().seat(client).unwrap().left.is_none());
    }

    /// The voices were only being loaded when it came, and it kept the voice of everybody who has none.
    #[test]
    fn whoever_came_before_the_voices_has_its_own_once_it_speaks() {
        let state = state("before-the-voices");
        let client = "mcp_rust_f7_900970";
        let voices_are = |ids: &[&str]| {
            let voices = ids.iter().map(|id| json!({ "id": id })).collect();
            let engine = state.voice_runtime().speaker().engine().unwrap().to_string();
            held(&state.chats().voices).insert(engine, (Some(Instant::now()), Arc::new(voices)));
        };
        voices_are(&[]);
        connect(&state, client, json!({ "CLAUDE_CODE_SESSION_ID": "s1" }));
        assert_eq!(voice_of(&state, client), "");
        voices_are(&["bf_emma"]);
        let said = crate::socket::dispatch_op(&state, "say", json!({ "text": "Hello.", "synthesize_only": true }).as_object().unwrap(), Some(client), None);
        assert_eq!(said.unwrap()["voice"], "bf_emma");
        assert_eq!(voice_of(&state, client), "bf_emma");
    }

    /// Two engines that only this test knows. The second has fewer voices than there are AIs. Both say a voice they don't have with
    /// their usual one and tell nobody, the way many servers do.
    struct TwoEngines {
        dir: std::path::PathBuf,
        lists: [Vec<Value>; 2],
        asked: [crate::endpoint_cfg::stand_in::Asked; 2],
        is_busy: Arc<std::sync::atomic::AtomicBool>,
    }

    impl TwoEngines {
        fn new(name: &str) -> Self {
            let lists = [
                ["x-af_ada", "x-af_bea", "x-bf_cleo", "x-bf_dora", "x-am_ed", "x-am_finn", "x-bm_gus", "x-bm_hal"].map(|id| json!(id)).to_vec(),
                vec![json!({ "id": "v1", "name": "One", "gender": "Female" }), json!({ "id": "v2", "labels": { "gender": "male" } })],
            ];
            let is_busy = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let servers = lists.clone().map(|voices| {
                let is_busy = Arc::clone(&is_busy);
                crate::endpoint_cfg::stand_in::server_at("127.0.0.1", move |asked| match asked.what.as_str() {
                    "GET /v1/audio/voices" if !is_busy.load(std::sync::atomic::Ordering::Acquire) => (200, json!({ "voices": voices }).to_string().into_bytes()),
                    "POST /v1/audio/speech" => (200, b"RIFF and what follows".to_vec()),
                    "POST /v1/audio/say" => (200, b"{}".to_vec()),
                    _ => (404, Vec::new()),
                })
            });
            let dir = std::env::temp_dir().join(format!("xdive-two-engines-{name}-{}-{}", std::process::id(), now_unix_ms()));
            std::fs::create_dir_all(&dir).unwrap();
            let rows = [("one", &servers[0].0), ("two", &servers[1].0)].map(|(id, url)| json!({ "id": id, "default_base_url": url, "default_voice": "alloy" }));
            std::fs::write(dir.join("custom-voice-engines.json"), json!({ "tts_engines": rows }).to_string()).unwrap();
            std::fs::write(dir.join("voice-config.json"), json!({ "tts_engine_id": "one" }).to_string()).unwrap();
            Self { dir, lists, asked: servers.map(|(_, asked)| asked), is_busy }
        }

        fn pick(&self, state: &ServiceState, engine: &str) {
            state.configure_voice_stack(json!({ "tts_engine_id": engine }).as_object().unwrap(), None).unwrap();
        }

        /// The voices that were asked for in the lines since the last time. All are on the engine's own list.
        fn heard(&self, engine: usize) -> Vec<String> {
            let asked = std::mem::take(&mut *self.asked[engine].lock().unwrap());
            let voices: Vec<String> = asked.iter().filter(|it| it.what.starts_with("POST")).map(|it| text(&it.json(), "voice").to_string()).collect();
            let offered: Vec<&str> = self.lists[engine].iter().filter_map(|voice| voice.as_str().or(voice["id"].as_str())).collect();
            assert!(voices.iter().all(|voice| offered.contains(&voice.as_str())), "{voices:?} of {offered:?}");
            voices
        }
    }

    impl Drop for TwoEngines {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    fn say(state: &ServiceState, client: Option<&str>, voice: Option<&str>) -> String {
        let line = json!({ "text": "Hello.", "synthesize_only": true, "voice": voice });
        let said = crate::socket::dispatch_op(state, "say", line.as_object().unwrap(), client, None).unwrap();
        assert_eq!(said["ok"], true, "{said}");
        text(&said, "voice").to_string()
    }

    #[test]
    fn every_ai_keeps_its_voice_whatever_engine_speaks() {
        let engines = TwoEngines::new("keeps");
        let state = state_in(&engines.dir);
        let clients = ["mcp_rust_1a_900991", "mcp_rust_1b_900992", "mcp_rust_1c_900993"];
        for (client, name) in clients.iter().zip(["Emma", "Lisa", "Max"]) {
            connect(&state, client, json!({ "name": name, "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": name } }));
        }
        let say_all = |state: &ServiceState| clients.map(|client| say(state, Some(client), None));
        let shown = |state: &ServiceState| clients.map(|client| text(list(state).iter().find(|row| row["id"] == client).unwrap(), "voice").to_string());
        let first = say_all(&state);
        assert_eq!((engines.heard(0), shown(&state)), (first.to_vec(), first.clone()));
        assert!(first.iter().collect::<HashSet<_>>().len() == 3 && first[..2].iter().all(|voice| voice.contains("f_")) && first[2].contains("m_"), "{first:?}");

        let (_, heard) = state.subscribe_ws();
        engines.pick(&state, "two");
        let told: Vec<Value> = heard.try_iter().filter_map(|m| serde_json::from_str(&m).ok()).filter(|m: &Value| m["type"] == "actors:updated").collect();
        assert!(told.last().unwrap()["actors"].as_array().unwrap().iter().all(|row| ["v1", "v2"].contains(&text(row, "voice"))), "{told:?}");
        assert_eq!(shown(&state), ["v1", "v1", "v2"], "two women and a man, and there is one voice for each");
        assert_eq!((say_all(&state).to_vec(), engines.heard(1)), (shown(&state).to_vec(), shown(&state).to_vec()));

        engines.pick(&state, "one");
        assert_eq!((say_all(&state), shown(&state)), (first.clone(), first.clone()));
        drop(state);
        let state = state_in(&engines.dir);
        for (client, name) in clients.iter().zip(["Emma", "Lisa", "Max"]) {
            connect(&state, client, json!({ "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": name } }));
        }
        assert_eq!(say_all(&state), first, "xdive started again");
        engines.heard(0);
    }

    #[test]
    fn what_the_person_chose_is_there_again_with_its_engine() {
        let engines = TwoEngines::new("chose");
        let state = state_in(&engines.dir);
        let client = "mcp_rust_1a_900994";
        connect(&state, client, json!({ "name": "Emma", "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": "s1" } }));
        let choose = |voice: &str| state.rename_peer_identity(client, json!({ "voice": voice }).as_object().unwrap()).map(|done| done["identity"].clone());
        let is = choose("bm_gus").unwrap();
        assert_eq!((&is["voice_id"], &is["voice_locked"]), (&json!("x-bm_gus"), &json!(true)));
        assert!(choose("v1").is_err(), "that is another engine's");
        assert_eq!(say(&state, Some(client), Some("x-af_ada")), "x-bm_gus", "nobody asks for another one than that");
        engines.pick(&state, "two");
        assert_eq!(say(&state, Some(client), None), "v2", "a man's voice too");
        assert_eq!(say(&state, Some(client), Some("v1")), "v1", "with this one nobody chose");
        // The person saw the first one's list, and by now the second one speaks.
        let choose = |voice: &str, engine: &str| state.rename_peer_identity(client, json!({ "voice": voice, "engine": engine }).as_object().unwrap());
        choose("x-am_ed", "one").unwrap();
        assert!(choose("x-am_ed", "gone").is_err() && choose("v1", "one").is_err());
        assert_eq!(say(&state, Some(client), None), "v2");
        engines.pick(&state, "one");
        assert_eq!(say(&state, Some(client), None), "x-am_ed");
        engines.heard(0);
        engines.heard(1);
    }

    #[test]
    fn a_surface_gets_the_chosen_actor_voice_and_only_its_playback_ack_reports_substitution() {
        let engines = TwoEngines::new("remote-ack");
        let state = state_in(&engines.dir);
        let client = "mcp_fixture_voice_ack";
        connect(&state, client, json!({"name":"Fixture Agent", "kind":"claude-code","where":{"CLAUDE_CODE_SESSION_ID":"fixture"}}));
        state.rename_peer_identity(client, json!({"voice":"x-bm_gus"}).as_object().unwrap()).unwrap();
        let who = state.who(client).unwrap();
        let (app, notices) = std::sync::mpsc::channel();
        state.computer_rpc().attach_session("app", app);
        let (_, phone) = state.subscribe_ws_for_surface(Some("phone"));
        let store = state.device_sync();
        assert_eq!(store.output_op("sink_register", &json!({"sink_id":"phone","surface_id":"phone",
            "capabilities":["speech.text"], "transport":{"kind":"xdive_ws_surface"}})).0, 200);
        store.device_attention_set("phone").unwrap();
        let words = "The report is ready to review";
        let command = |op, request: Value| crate::socket::dispatch_op(&state, op, request.as_object().unwrap(),
            (op == "say").then_some(client), None).unwrap();
        command("say", json!({"text":words,"voice":"x-af_ada"}));
        let event: Value = phone.try_iter().map(|raw| serde_json::from_str::<Value>(&raw).unwrap())
            .find(|event| event["type"] == "output:dispatch").unwrap();
        let part = &event["part"];
        assert_eq!(part["actor"], who.canonical_key);
        assert_eq!(part["name"], "Fixture Agent");
        assert_eq!(part["engine"], "one");
        assert_eq!(part["voice"], "x-bm_gus");
        assert!(state.tts_echo().evaluate_transcript(words, false, None, None).is_echo);

        let substitutions = || notices.try_iter().map(|raw| serde_json::from_str::<Value>(&raw).unwrap())
            .filter(|notice| notice["type"] == "voice.substitution").collect::<Vec<_>>();
        let ack = |surface| command("reply_follow_op", json!({"action":"ack_part","reply_id":event["reply_id"],
            "surface_id":surface,"key":0,"attention_seq":event["attention_seq"],"played_voice":"x-af_ada"}));
        assert!(substitutions().is_empty());
        assert_eq!(ack("other")["ok"], false);
        assert!(substitutions().is_empty());
        assert_eq!(ack("phone")["ok"], true);
        assert_eq!(substitutions()[0]["data"]["active"], true);
        assert_eq!(ack("phone")["ok"], false);
        assert!(substitutions().is_empty());
    }

    #[test]
    fn the_person_reads_once_that_a_voice_they_chose_is_not_there() {
        let mut engines = TwoEngines::new("not-there");
        let list = json!({ "voices": engines.lists[0] }).to_string();
        // It still has the voice on its list and refuses it.
        let (url, asked) = crate::endpoint_cfg::stand_in::server_at("127.0.0.1", move |it| match it.what.as_str() {
            "GET /v1/audio/voices" => (200, list.clone().into_bytes()),
            "POST /v1/audio/say" if it.json()["voice"] != "x-bm_gus" => (200, b"{}".to_vec()),
            _ => (400, Vec::new()),
        });
        engines.asked[0] = asked;
        std::fs::write(engines.dir.join("custom-voice-engines.json"), json!({ "tts_engines": [{ "id": "one", "label": "ONE", "default_base_url": url, "default_voice": "x-af_ada" }] }).to_string()).unwrap();
        let state = state_in(&engines.dir);
        let client = "mcp_rust_1a_900999";
        connect(&state, client, json!({ "name": "Comet", "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": "s1" } }));
        let choose = |voice: &str| state.rename_peer_identity(client, json!({ "voice": voice }).as_object().unwrap()).unwrap();
        let speaks = || {
            let said = state.say_aloud("Hello.", None, Some(client), false);
            assert_eq!((said.ok, said.voice.as_deref()), (true, engines.heard(0).last().map(String::as_str)), "the one that was heard");
            said.voice.unwrap()
        };
        choose("x-bm_gus");
        assert_eq!(speaks(), "x-af_ada");
        let (app, shown) = std::sync::mpsc::channel();
        state.computer_rpc().attach_session("app", app);
        let read = || shown.try_iter().filter_map(|it: String| serde_json::from_str::<Value>(&it).ok())
            .filter(|it| it["type"] == "error" || it["type"] == "voice.substitution")
            .map(|it| (it["type"].clone(), it["data"].clone())).collect::<Vec<_>>();
        let key = state.who(client).unwrap().canonical_key;
        let missing = (json!("voice.substitution"), json!({ "key": key, "name": "Comet", "active": true }));
        let back = (json!("voice.substitution"), json!({ "key": key, "active": false }));
        speaks();
        speaks();
        assert_eq!(read(), [missing.clone()]);
        choose("x-bm_hal");
        assert_eq!(read(), [back.clone()], "another choice ends it before the next line");
        speaks();
        assert!(read().is_empty());
        // Its list is there, and the voice isn't on it.
        let offer = |id: &str| {
            held(&state.chats().voices).insert("one".into(), (Some(Instant::now()), Arc::new(vec![json!({ "id": id })])));
        };
        for _ in 0..2 {
            offer("x-am_ed");
            assert_eq!([speaks(), speaks()], ["x-am_ed"; 2]);
            assert_eq!(read(), [missing.clone()]);
            offer("x-bm_hal");
            assert_eq!([speaks(), speaks()], ["x-bm_hal"; 2]);
            assert_eq!(read(), [back.clone()]);
        }

        offer("x-am_ed");
        speaks();
        assert_eq!(read(), [missing.clone()]);
        state.computer_rpc().detach_session("app");
        offer("x-bm_hal");
        speaks();
        let (app, again) = std::sync::mpsc::channel();
        state.computer_rpc().attach_session("app", app);
        offer("x-am_ed");
        speaks();
        assert!(again.try_iter().any(|it| serde_json::from_str::<Value>(&it).unwrap()["data"] == missing.1), "it came back while the app was away");
    }

    #[test]
    fn an_engine_is_only_asked_for_voices_it_has() {
        let engines = TwoEngines::new("only");
        let state = state_in(&engines.dir);
        let client = "mcp_rust_1a_900995";
        connect(&state, client, json!({ "name": "Emma", "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": "s1" } }));
        let its = say(&state, Some(client), None);
        assert_eq!(say(&state, Some(client), Some("somebody")), its);
        assert_eq!(say(&state, Some(client), Some("am_ed")), "x-am_ed");
        // xdive itself, with a voice that was picked for another engine, and with none.
        assert_eq!([say(&state, None, None), say(&state, None, Some("v2"))], ["x-af_ada", "x-af_ada"]);
        std::fs::write(engines.dir.join("voice-config.json"), json!({ "tts_engine_id": "one", "tts_voice": "v2" }).to_string()).unwrap();
        assert_eq!(say(&state, None, None), "x-af_ada");
        assert_eq!(state.voice_runtime().voice_stack_status()["active"]["tts_voice"], "x-af_ada");
        engines.heard(0);
        // xdive starts again while the engine doesn't say what it has. What it said before counts.
        drop(state);
        engines.is_busy.store(true, std::sync::atomic::Ordering::Release);
        let state = state_in(&engines.dir);
        connect(&state, client, json!({ "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": "s1" } }));
        assert_eq!([say(&state, Some(client), Some("somebody")), say(&state, None, Some("somebody"))], [its, "x-af_ada".to_string()]);
        engines.heard(0);
    }

    #[test]
    fn two_that_are_heard_with_one_voice_have_two_until_an_hour_later() {
        let engines = TwoEngines::new("meet");
        let state = state_in(&engines.dir);
        let both = ["mcp_rust_1a_900996", "mcp_rust_1b_900997"];
        for (client, name) in both.iter().zip(["Emma", "Lisa"]) {
            connect(&state, client, json!({ "name": name, "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": name } }));
        }
        // Each came while there was only one voice.
        let offered = [json!({ "id": "x-af_bea", "sex": "female" })];
        for client in both {
            state.identities().voice_to_speak("one", &offered, None, &state.who(client).unwrap().canonical_key).unwrap();
        }
        assert_eq!(both.map(|client| say(&state, Some(client), None)), ["x-af_bea"; 2], "nobody heard these");
        let aloud = |client: &str| state.say_aloud("Hello.", None, Some(client), false).voice.unwrap();
        let said = both.map(aloud);
        assert!(said[0] == "x-af_bea" && said[1] != said[0] && said[1].contains("f_"), "{said:?}");
        assert_eq!((both.map(aloud), both.map(|client| voice_of(&state, client))), (said.clone(), said));
        state.identities().an_hour_goes_by();
        assert_eq!(both.map(|client| voice_of(&state, client)), ["x-af_bea"; 2]);
    }

    #[test]
    fn nobody_waits_for_a_list_that_is_known() {
        let engines = TwoEngines::new("waits");
        let state = Arc::new(state_in(&engines.dir));
        state.surfaces_party().attach_owner(Arc::downgrade(&state));
        let known = |ids: &[&str]| ids.iter().map(|id| json!({ "id": id, "label": id, "default": false, "sex": "female" })).collect::<Vec<_>>();
        let speaker = state.voice_runtime().speaker();
        assert_eq!(state.offered_by(&speaker, "one").len(), 8, "nothing was known, so this one is waited for");
        let asked = || engines.asked[0].lock().unwrap().iter().filter(|it| it.what.starts_with("GET")).count();
        for again in 1..3 {
            // As after a change in Settings, with a list from before.
            let old = known(&["x-old"]);
            held(&state.chats().voices).insert("one".into(), (Some(Instant::now()), Arc::new(old.clone())));
            state.asks_for_voices_again();
            let before = asked();
            let first = state.offered_by(&speaker, "one");
            assert_eq!(*first, old, "{again}");
            let until = Instant::now() + Duration::from_secs(10);
            while state.offered_by(&speaker, "one").len() != 8 {
                assert!(Instant::now() < until, "it was never asked");
                std::thread::sleep(Duration::from_millis(5));
            }
            assert_eq!(asked(), before + 1, "it was asked once");
        }
    }

    #[test]
    fn a_new_voice_is_looked_for_once_more_before_it_is_refused() {
        let engines = TwoEngines::new("new-voice");
        let state = state_in(&engines.dir);
        let client = "mcp_rust_1a_900998";
        connect(&state, client, json!({ "name": "Emma", "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": "s1" } }));
        held(&state.chats().voices).insert("one".into(), (Some(Instant::now()), Arc::new(vec![json!({ "id": "x-af_ada" })])));
        let choose = |voice: &str| state.rename_peer_identity(client, json!({ "voice": voice }).as_object().unwrap());
        assert_eq!(choose("x-bf_dora").unwrap()["identity"]["voice_id"], "x-bf_dora");
        assert!(choose("somebody").unwrap_err().message().contains("no voice called somebody"));
        assert_eq!(voice_of(&state, client), "x-bf_dora");
    }

    #[test]
    fn nobody_sees_one_that_has_no_name_yet() {
        let state = state("nameless");
        let row = json!({ "id": "mcp_rust_f9_900961#Zoe", "present": 1 });
        let coming = state.chats().coming("mcp_rust_f9_900961");
        assert!(state.one_row_for_each_chat(vec![row.clone()]).is_empty());
        drop(coming);
        assert_eq!(state.one_row_for_each_chat(vec![row]).len(), 1, "one that could not get a name is still shown");
    }

    #[test]
    fn a_new_voice_is_not_lost_to_a_slower_look_up() {
        let state = state("slower");
        let client = "mcp_rust_a1_900981";
        connect(&state, client, t3("thread-9", "s9"));
        for n in 0..200 {
            let voice = format!("am_voice{n}");
            std::thread::scope(|both| {
                both.spawn(|| state.touch_client(client, None, json!({ "CODEX_SESSION_ID": format!("chat-{n}") }).as_object()));
                both.spawn(|| state.rename_peer_identity(client, json!({ "voice": voice }).as_object().unwrap()).unwrap());
            });
            assert_eq!(list(&state)[0]["voice"], voice.as_str(), "after {n}");
        }
    }

    #[test]
    fn a_first_call_that_comes_while_it_connects_counts() {
        let state = state("meanwhile");
        for n in 0..200 {
            let client = format!("mcp_rust_e{n:x}_{}", 910_000 + n);
            runs(&client, "codex-mcp-client", 10);
            std::thread::scope(|both| {
                both.spawn(|| connect(&state, &client, json!({ "kind": "codex-mcp-client" })));
                both.spawn(|| state.touch_client(&client, Some("codex-mcp-client"), json!({ "CODEX_SESSION_ID": format!("chat-{n}") }).as_object()));
            });
            assert_eq!(state.chats().key_of(&client), Some(format!("session:chat-{n}")));
            assert!(list(&state).iter().any(|row| row["id"] == client.as_str()), "{n} is not in the list");
        }
    }

    #[test]
    fn one_that_has_called_is_listed_again_when_xdive_starts_anew() {
        let state = state("called");
        sit(&state, "mcp_rust_f1_900951", "codex-mcp-client", 10);
        assert!(list(&state).is_empty(), "its first call will say which chat it is");
        sit(&state, "mcp_rust_f2_900952", "codex-mcp-client", 10);
        connect(&state, "mcp_rust_f2_900952", json!({ "called": true }));
        assert_eq!(list(&state).len(), 1, "this one has called and said nothing about its chat");
    }

    #[test]
    fn everybody_hears_once_that_somebody_joined() {
        let state = state("joined");
        let (_, heard) = state.subscribe_ws();
        let joined = || heard.try_iter().filter_map(|m| serde_json::from_str::<Value>(&m).ok()).filter(|m| m["type"] == JOINED).collect::<Vec<_>>();
        connect(&state, "mcp_rust_1a_900501", t3("thread-1", "s1"));
        assert!(joined().is_empty(), "right after a start, nobody is new");
        *held(&state.chats().quiet_until) = Instant::now();
        connect(&state, "mcp_rust_1b_900502", t3("thread-1", "s1"));
        assert!(joined().is_empty(), "it was here already");
        connect(&state, "mcp_rust_1c_900503", t3("thread-2", "s2"));
        connect(&state, "mcp_rust_1d_900504", t3("thread-2", "s2"));
        let told = joined();
        assert_eq!((told.len(), &told[0]["actor"]["thread_id"], &told[0]["first_time"]), (1, &json!("thread-2"), &json!(true)));
        state.release_present("mcp_rust_1c_900503");
        state.release_present("mcp_rust_1d_900504");
        connect(&state, "mcp_rust_1e_900505", t3("thread-2", "s3"));
        assert!(joined().is_empty(), "it came straight back");
    }

    #[test]
    fn one_that_left_is_told_once_and_not_too_soon() {
        let state = state("left");
        for (client, thread) in [("mcp_rust_1a_900501", "thread-1"), ("mcp_rust_1b_900502", "thread-1"), ("mcp_rust_1c_900503", "thread-2")] {
            connect(&state, client, t3(thread, client));
        }
        let gone = |client: &str, ago: Duration| {
            state.release_present(client);
            state.chats().gone_for(client, ago);
        };
        let left = || state.chats().who_left().0;
        gone("mcp_rust_1a_900501", NEVER_LEFT);
        assert!(left().is_empty(), "its chat has another connection");
        gone("mcp_rust_1b_900502", NEVER_LEFT / 2);
        let (nobody, next) = state.chats().who_left();
        assert!(nobody.is_empty() && next.is_some_and(|next| next <= NEVER_LEFT / 2), "it may come back: {next:?}");
        gone("mcp_rust_1b_900502", NEVER_LEFT);
        gone("mcp_rust_1c_900503", NEVER_LEFT * 3);
        assert_eq!(left(), ["t3:thread-1"], "and what was long ago is no news");
        assert!(left().is_empty(), "once");
        connect(&state, "mcp_rust_1d_900504", t3("thread-1", "s4"));
        gone("mcp_rust_1d_900504", NEVER_LEFT);
        assert_eq!(left(), ["t3:thread-1"], "it was here again");
    }
}
