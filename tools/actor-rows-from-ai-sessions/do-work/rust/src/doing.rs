//! What each AI on this computer is doing right now, read from the trace its own program leaves. No AI has to say anything.
//!
//! Where a program writes is a row in `read-data/chat-stores.json`; which words fit a step is a row in
//! `read-data/what-an-ai-is-doing.json`. Nothing here names a program, a tool or a command.
//!
//! The words people read always come from that second file, so nothing out of an AI's work can reach a screen. The one
//! exception, `about_one`, answers for a single AI when its owner asks.

use crate::{collapse_ws, record, slice_chars, store};
use regex::{Regex, RegexBuilder};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::cell::LazyCell;
use std::collections::hash_map::RandomState;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::hash::BuildHasher;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const WORDS: &str = include_str!("../../../read-data/what-an-ai-is-doing.json");
const STORES: &str = include_str!("../../../read-data/chat-stores.json");

/// A step that ended this long ago, in a turn that goes on, means the AI is thinking about the next one.
const THINKING_AFTER_MS: u64 = 3_000;
/// A turn nobody wrote to for this long is not at work: its program stopped, or the computer slept.
const STALE_AFTER_MS: u64 = 45 * 60_000;
/// Logs changed within this time belong to sessions that may be at work. A session somebody knows to be open may be
/// silent for as long as a turn may: a long step writes nothing.
const LOG_FRESH: Duration = Duration::from_secs(120);
const LOG_SCAN_EVERY: Duration = Duration::from_secs(3);
/// A log nobody wrote to for this long is only looked at again now and then.
const LOG_OLD: Duration = Duration::from_secs(24 * 3600);
const OLD_LOGS_EVERY: Duration = Duration::from_secs(60);
const LOG_TAILS: [u64; 3] = [64 * 1024, 256 * 1024, 1024 * 1024];

// ------------------------------------------------------------------ One step, and the word for it

#[derive(Debug, Default, Clone, Deserialize)]
#[serde(default)]
pub struct Step {
    pub kind: String,
    pub tool: String,
    pub command: String,
    pub file: String,
    /// The AI's own sentence about this step, when its program keeps one. Only `about_one` reads it.
    pub about: String,
}

#[derive(Deserialize)]
struct WordRows {
    states: HashMap<String, String>,
    words: HashMap<String, String>,
    asks_the_person: Vec<String>,
    tools: Vec<RuleRow>,
    skip_commands: String,
    commands: Vec<RuleRow>,
    files: Vec<RuleRow>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct RuleRow {
    server: Option<String>,
    tool: Option<String>,
    command: Option<String>,
    of: Option<String>,
    file: Option<String>,
    kind: String,
}

struct Rule {
    server: Option<Regex>,
    text: Option<Regex>,
    of: String,
    kind: String,
}

pub struct Words {
    states: HashMap<String, String>,
    words: HashMap<String, String>,
    asks: HashSet<String>,
    tools: Vec<Rule>,
    skip: Regex,
    commands: Vec<Rule>,
    files: Vec<Rule>,
}

pub(crate) fn pattern(text: &str) -> Result<Regex, String> {
    RegexBuilder::new(text).case_insensitive(true).build().map_err(|e| format!("pattern \"{text}\": {e}"))
}

impl Words {
    pub fn parse(json: &str) -> Result<Self, String> {
        let rows: WordRows = serde_json::from_str(json).map_err(|e| e.to_string())?;
        let rules = |list: Vec<RuleRow>, text: fn(&RuleRow) -> Option<&String>| -> Result<Vec<Rule>, String> {
            list.iter()
                .map(|r| {
                    Ok(Rule {
                        server: r.server.as_deref().map(pattern).transpose()?,
                        text: text(r).map(|t| pattern(t)).transpose()?,
                        of: r.of.clone().unwrap_or_default(),
                        kind: r.kind.clone(),
                    })
                })
                .collect()
        };
        Ok(Self {
            tools: rules(rows.tools, |r| r.tool.as_ref())?,
            commands: rules(rows.commands, |r| r.command.as_ref())?,
            files: rules(rows.files, |r| r.file.as_ref())?,
            skip: pattern(&rows.skip_commands)?,
            asks: rows.asks_the_person.into_iter().collect(),
            states: rows.states,
            words: rows.words,
        })
    }

    pub fn shipped() -> &'static Self {
        static SHIPPED: OnceLock<Words> = OnceLock::new();
        SHIPPED.get_or_init(|| Self::parse(WORDS).expect("read-data/what-an-ai-is-doing.json is wrong"))
    }

    /// The kind of a step, always one that has words (or asks the person).
    pub fn kind(&self, step: &Step) -> String {
        let mut kind = step.kind.trim().to_lowercase();
        if kind == "tool" || kind.is_empty() {
            let (server, tool) = split_tool(&step.tool);
            kind = self
                .tools
                .iter()
                .find(|r| {
                    r.server.as_ref().map_or(true, |p| p.is_match(&server)) && r.text.as_ref().map_or(true, |p| p.is_match(&tool))
                })
                .map(|r| r.kind.clone())
                .unwrap_or_default();
        }
        if kind == "command" {
            let simple = simple_commands(&step.command, &self.skip);
            if let Some(rule) = self.commands.iter().find(|r| simple.iter().any(|c| r.text.as_ref().is_some_and(|p| p.is_match(c)))) {
                kind = rule.kind.clone();
            }
        }
        if let Some(rule) = self.files.iter().find(|r| r.of == kind && r.text.as_ref().is_some_and(|p| p.is_match(step.file.trim()))) {
            kind = rule.kind.clone();
        }
        if self.words.contains_key(&kind) || self.asks.contains(&kind) {
            kind
        } else {
            "work".into()
        }
    }

    fn say(&self, state: &str, kind: &str) -> String {
        self.states.get(state).or_else(|| self.words.get(kind)).or_else(|| self.words.get("work")).cloned().unwrap_or_default()
    }

    /// What people read while an AI is at this step.
    pub fn reads(&self, step: &Step) -> String {
        self.say("working", &self.kind(step))
    }

    /// Every sentence a person can read here.
    pub fn sentences(&self) -> HashSet<&str> {
        self.words.values().chain(self.states.values()).map(String::as_str).collect()
    }
}

/// `mcp__server__tool` and `server.tool` in their two parts; any other name is a tool with no server.
fn split_tool(name: &str) -> (String, String) {
    let name = name.trim();
    match name.strip_prefix("mcp__").map_or_else(|| name.split_once('.'), |rest| rest.split_once("__")) {
        Some((server, tool)) => (server.into(), tool.into()),
        None => (String::new(), name.into()),
    }
}

/// The simple commands of a shell line, each starting with its program's bare name. What a quote or a heredoc holds is
/// not a command. `sh -c '…'` and the wrappers people put in front are looked through.
fn simple_commands(line: &str, skip: &Regex) -> Vec<String> {
    let mut out = Vec::new();
    // Some programs keep the whole line as a JSON text.
    let plain = serde_json::from_str::<String>(line.trim()).ok();
    collect_commands(plain.as_deref().unwrap_or(line), skip, 0, &mut out);
    out
}

fn collect_commands(line: &str, skip: &Regex, depth: usize, out: &mut Vec<String>) {
    for words in split_commands(line) {
        let mut words = words.as_slice();
        while let Some(first) = words.first() {
            let program = first.text.rsplit('/').next().unwrap_or("");
            let assigns = first.text.split_once('=').is_some_and(|(n, _)| !n.is_empty() && n.chars().all(|c| c.is_ascii_alphanumeric() || c == '_'));
            let wraps = matches!(program, "sudo" | "time" | "nice" | "nohup" | "exec" | "command" | "env" | "caffeinate" | "arch" | "stdbuf");
            if !(assigns || wraps || matches!(program, "(" | "{" | "!" | "do" | "then" | "else" | "if" | "while" | "until")) || words.len() == 1 {
                break;
            }
            words = &words[1..];
            while wraps && words.len() > 1 && words[0].text.starts_with('-') {
                words = &words[1..];
            }
        }
        let Some(first) = words.first() else { continue };
        let program = first.text.rsplit('/').next().unwrap_or("").to_string();
        // A shell given a script as text, wherever it stands: `sh -c '…'`, `lockf file sh -c '…'`.
        let script = words.iter().position(|w| !w.quoted && w.text.starts_with('-') && w.text.ends_with('c') && w.text.len() < 5);
        if let Some(at) = script.filter(|_| depth < 3 && words[..].iter().any(|w| matches!(w.text.rsplit('/').next(), Some("sh" | "bash" | "zsh" | "dash")))) {
            if let Some(inner) = words.get(at + 1).filter(|w| w.quoted) {
                collect_commands(&inner.text, skip, depth + 1, out);
                continue;
            }
        }
        let mut text = program;
        for word in &words[1..] {
            // What is quoted is data (a pattern, a message), so it cannot make the step look like something else.
            text.push(' ');
            text.push_str(if word.quoted { "\"\"" } else { &word.text });
        }
        if !text.trim().is_empty() && !skip.is_match(&text) && out.len() < 40 {
            out.push(text);
        }
    }
}

#[derive(Debug, Default, Clone, PartialEq)]
struct Word {
    text: String,
    quoted: bool,
}

fn split_commands(line: &str) -> Vec<Vec<Word>> {
    let (mut all, mut now, mut word) = (Vec::new(), Vec::new(), Word::default());
    let mut heredocs: Vec<String> = Vec::new();
    let mut chars = line.chars().peekable();
    fn end_word(word: &mut Word, now: &mut Vec<Word>) {
        if !word.text.is_empty() || word.quoted {
            now.push(std::mem::take(word));
        }
    }
    while let Some(c) = chars.next() {
        match c {
            '\'' | '"' | '`' => {
                // A word that begins with a quote is quoted; `a"b"c` stays one plain word.
                if word.text.is_empty() {
                    word.quoted = true;
                }
                while let Some(q) = chars.next() {
                    if q == c {
                        break;
                    }
                    if q == '\\' && c != '\'' {
                        if let Some(next) = chars.next() {
                            word.text.push(next);
                        }
                    } else {
                        word.text.push(q);
                    }
                }
            }
            '\\' => {
                if let Some(next) = chars.next().filter(|n| *n != '\n') {
                    word.text.push(next);
                }
            }
            '#' if word.text.is_empty() && !word.quoted => while chars.next_if(|n| *n != '\n').is_some() {},
            '<' if chars.peek() == Some(&'<') => {
                chars.next();
                if chars.next_if(|n| *n == '<').is_none() {
                    chars.next_if(|n| *n == '-');
                    while chars.next_if(|n| *n == ' ').is_some() {}
                    let mut tag = String::new();
                    while let Some(n) = chars.next_if(|n| !n.is_whitespace() && !matches!(n, ';' | '|' | '&' | ')')) {
                        if !matches!(n, '\'' | '"' | '\\') {
                            tag.push(n);
                        }
                    }
                    if !tag.is_empty() {
                        heredocs.push(tag);
                    }
                }
                end_word(&mut word, &mut now);
            }
            '\n' | ';' | '|' | '&' => {
                // `2>&1` and `&>` are not the end of a command.
                if c == '&' && (word.text.ends_with('>') || chars.peek() == Some(&'>')) {
                    word.text.push(c);
                    continue;
                }
                end_word(&mut word, &mut now);
                all.push(std::mem::take(&mut now));
                if c == '\n' {
                    for tag in heredocs.drain(..) {
                        loop {
                            let mut body = String::new();
                            while let Some(n) = chars.next_if(|n| *n != '\n') {
                                body.push(n);
                            }
                            if chars.next().is_none() || body.trim() == tag {
                                break;
                            }
                        }
                    }
                }
            }
            c if c.is_whitespace() => end_word(&mut word, &mut now),
            c => word.text.push(c),
        }
    }
    end_word(&mut word, &mut now);
    all.push(now);
    all.retain(|words| !words.is_empty());
    all
}

// ------------------------------------------------------------------ Where programs write

#[derive(Clone, Deserialize)]
pub struct Places {
    #[serde(default)]
    pub(crate) stores: Vec<StoreRow>,
    #[serde(default)]
    pub(crate) logs: Vec<LogRow>,
    #[serde(default)]
    pub(crate) record: record::Words,
}

#[derive(Clone, Deserialize)]
pub(crate) struct StoreRow {
    id: String,
    id_is: String,
    pub(crate) file: String,
    #[serde(default)]
    doing: Vec<String>,
    #[serde(default)]
    kinds: HashMap<String, String>,
    #[serde(default)]
    windows: Vec<String>,
    pub(crate) record: Option<record::InStore>,
}

#[derive(Clone, Deserialize)]
pub(crate) struct LogRow {
    pub(crate) id: String,
    id_is: String,
    provider: String,
    pub(crate) files: String,
    pub(crate) entries: String,
    #[serde(rename = "type")]
    pub(crate) kind: String,
    pub(crate) at: String,
    step: String,
    step_id: String,
    tool: String,
    #[serde(default)]
    arguments: Option<String>,
    command: Vec<String>,
    file: Vec<String>,
    about: Vec<String>,
    done: String,
    done_id: String,
    think: String,
    answer: String,
    asked: Mark,
    finished: Mark,
    pub(crate) record: Option<record::InLog>,
    #[serde(skip)]
    patterns: OnceLock<[Option<Regex>; 6]>,
}

#[derive(Clone, Deserialize)]
struct Mark {
    at: String,
    is: String,
}

/// What an entry of a log is.
#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Entry {
    Step,
    Done,
    Think,
    Answer,
    Other,
}

impl LogRow {
    fn patterns(&self) -> &[Option<Regex>; 6] {
        self.patterns.get_or_init(|| [&self.step, &self.done, &self.think, &self.answer, &self.asked.is, &self.finished.is].map(|p| pattern(p).ok()))
    }

    pub(crate) fn entry(&self, kind: &str) -> Entry {
        let kinds = [Entry::Step, Entry::Done, Entry::Think, Entry::Answer];
        kinds.into_iter().zip(self.patterns()).find(|(_, p)| fits(p, kind)).map_or(Entry::Other, |(is, _)| is)
    }

    /// The step an entry holds, once `with_arguments` has opened it.
    pub(crate) fn step_of(&self, entry: &Value) -> Step {
        let first = |paths: &[String]| paths.iter().map(|p| text_at(entry, p)).find(|t| !t.is_empty()).unwrap_or_default();
        Step { kind: "tool".into(), tool: text_at(entry, &self.tool), command: first(&self.command), file: first(&self.file), about: first(&self.about) }
    }

    pub(crate) fn opened(&self, entry: &Value) -> Value {
        with_arguments(entry, self.arguments.as_deref())
    }
}

fn fits(pattern: &Option<Regex>, text: &str) -> bool {
    pattern.as_ref().is_some_and(|p| !text.is_empty() && p.is_match(text))
}

impl Places {
    pub fn shipped() -> &'static Self {
        static SHIPPED: OnceLock<Places> = OnceLock::new();
        SHIPPED.get_or_init(|| serde_json::from_str(STORES).expect("read-data/chat-stores.json is wrong"))
    }
}

// ------------------------------------------------------------------ The answer

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
pub struct DoingRequest {
    /// Chats somebody knows to be open, each by the names its program gives it (`{"CLAUDE_CODE_SESSION_ID": "…"}`), so one
    /// that is in the middle of a long step still counts as at work.
    pub sessions: Vec<HashMap<String, String>>,
    /// A turn that ended this long ago is still told, as finished or failed.
    pub recent_ms: Option<u64>,
    pub now_ms: Option<u64>,
    pub home: Option<String>,
    /// For another set of rows than the shipped ones.
    pub places: Option<Value>,
}

impl DoingRequest {
    pub(crate) fn home(&self) -> String {
        self.home.clone().or_else(|| std::env::var("HOME").ok()).unwrap_or_default()
    }
}

/// One AI. `say` is always one of our own sentences.
#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Doing {
    pub id: String,
    pub source: String,
    /// The name its program gives this id: `{"T3CODE_THREAD_ID": "…"}`. With it, a message can be sent to the chat.
    pub known_as: HashMap<String, String>,
    pub session: Option<String>,
    pub parent: Option<String>,
    pub provider: Option<String>,
    pub title: Option<String>,
    pub state: String,
    pub kind: String,
    pub say: String,
    pub since_ms: u64,
    /// The same for two AIs changing the same file, and different every time this program starts, so it tells nobody which.
    pub same: Option<String>,
    pub windows: Vec<String>,
}

#[derive(Debug, Default, Serialize)]
pub struct DoingAnswer {
    pub rows: Vec<Doing>,
    pub failed: Vec<Failed>,
}

#[derive(Debug, Serialize)]
pub struct Failed {
    pub source: String,
    pub why: String,
}

/// One request as JSON, one answer as JSON: everybody at work, or with `about` exactly what one AI is doing.
pub fn answer(request: &str) -> String {
    #[derive(Deserialize)]
    struct Asked {
        #[serde(default)]
        about: Option<String>,
        /// Whose record is wanted, at most so many `letters`, or only what is new in it `since` a mark.
        #[serde(default)]
        record: Option<String>,
        #[serde(default)]
        letters: usize,
        #[serde(default)]
        since: Option<String>,
        #[serde(flatten)]
        rest: DoingRequest,
    }
    let answer = serde_json::from_str::<Asked>(request).map(|asked| match (&asked.record, &asked.about) {
        (Some(id), _) => serde_json::to_value(record::record(&asked.rest, id, asked.letters, asked.since.as_deref())).unwrap_or(Value::Null),
        (None, Some(id)) => about_one(&asked.rest, id).unwrap_or(Value::Null),
        (None, None) => serde_json::to_value(doing(&asked.rest)).unwrap_or(Value::Null),
    });
    match answer {
        Ok(value) => value.to_string(),
        Err(e) => serde_json::json!({ "error": e.to_string() }).to_string(),
    }
}

struct Seen {
    row: Doing,
    step: Step,
}

/// Every AI at work, or that ended a moment ago.
pub fn doing(req: &DoingRequest) -> DoingAnswer {
    let (seen, failed) = look(req);
    DoingAnswer { rows: seen.into_iter().map(|s| s.row).collect(), failed }
}

/// What exactly one AI is doing, in the words of its own work: the file, or its own sentence. For its owner only.
pub fn about_one(req: &DoingRequest, id: &str) -> Option<Value> {
    let (seen, _) = look(req);
    let found = seen.into_iter().find(|s| s.row.id == id || s.row.session.as_deref() == Some(id))?;
    let mut what = found.step.about.clone();
    if what.is_empty() && found.step.file.is_empty() {
        // A store that keeps no sentence: the AI's own log may.
        if let Some(session) = &found.row.session {
            what = own_sentence(req, session).unwrap_or_default();
        }
    }
    if what.is_empty() {
        what = found.step.file.rsplit('/').next().unwrap_or("").to_string();
    }
    let what = collapse_ws(&what);
    let mut answer = serde_json::to_value(&found.row).ok()?;
    if !what.is_empty() {
        answer["what"] = Value::String(slice_chars(&what, 140).to_string());
    }
    Some(answer)
}

fn look(req: &DoingRequest) -> (Vec<Seen>, Vec<Failed>) {
    let words = Words::shipped();
    let own_places = req.places.clone().map(serde_json::from_value::<Places>);
    let mut failed = Vec::new();
    let places = match &own_places {
        None => Places::shipped(),
        Some(Ok(p)) => p,
        Some(Err(e)) => return (Vec::new(), vec![Failed { source: "places".into(), why: e.to_string() }]),
    };
    let now = req.now_ms.unwrap_or_else(now_ms);
    let home = req.home();
    let recent = req.recent_ms.unwrap_or(15_000);
    let mut seen: Vec<Seen> = Vec::new();

    for place in places.stores.iter().filter(|s| !s.doing.is_empty()) {
        let file = PathBuf::from(place.file.replacen('~', &home, 1));
        if !file.is_file() {
            continue;
        }
        match ask_store(&file, &place.doing.join("\n"), &iso_ms(now.saturating_sub(recent))) {
            Ok(rows) => {
                for mut row in rows {
                    let mut take = |key: &str| row.remove(key).filter(|v| !v.trim().is_empty());
                    let Some(id) = take("id") else { continue };
                    let kind = take("kind").unwrap_or_else(|| "think".into());
                    let step = Step {
                        kind: place.kinds.get(&kind).cloned().unwrap_or(kind),
                        tool: take("tool").unwrap_or_default(),
                        command: take("command").unwrap_or_default(),
                        file: take("file").unwrap_or_default(),
                        about: String::new(),
                    };
                    let open = take("step").is_some_and(|s| matches!(s.as_str(), "running" | "pending" | "waiting"));
                    let at = take("at").as_deref().and_then(ms_of_iso).unwrap_or(now);
                    let state = take("state").unwrap_or_else(|| "working".into());
                    let who = Who { id, id_is: place.id_is.clone(), source: place.id.clone(), session: take("session"), parent: take("parent"), provider: take("provider"), title: take("title"), windows: place.windows.clone() };
                    seen.extend(row_of(words, who, step, open, &state, at, now, recent));
                }
            }
            Err(why) => failed.push(Failed { source: place.id.clone(), why }),
        }
    }

    let told: HashSet<String> = seen.iter().filter_map(|s| s.row.session.clone()).collect();
    for log in &places.logs {
        for (session, file) in fresh_logs(log, &home, &req.sessions) {
            if told.contains(&session) {
                continue;
            }
            let Some((step, open, state, at)) = read_log(log, &file) else { continue };
            let who = Who { id: session.clone(), id_is: log.id_is.clone(), source: log.id.clone(), session: Some(session), parent: None, provider: Some(log.provider.clone()), title: None, windows: Vec::new() };
            seen.extend(row_of(words, who, step, open, state, at, now, recent));
        }
    }

    // A thread can have a turn that just ended and one that runs. The one at work speaks, then the newest.
    let rank = |s: &Seen| (matches!(s.row.state.as_str(), "needs-you"), s.row.state == "working", s.row.since_ms);
    let mut best: HashMap<String, Seen> = HashMap::new();
    for one in seen {
        match best.get(&one.row.id) {
            Some(kept) if rank(kept) >= rank(&one) => {}
            _ => {
                best.insert(one.row.id.clone(), one);
            }
        }
    }
    let mut seen: Vec<Seen> = best.into_values().collect();
    seen.sort_by(|a, b| b.row.since_ms.cmp(&a.row.since_ms).then_with(|| a.row.id.cmp(&b.row.id)));
    (seen, failed)
}

struct Who {
    id: String,
    id_is: String,
    source: String,
    session: Option<String>,
    parent: Option<String>,
    provider: Option<String>,
    title: Option<String>,
    windows: Vec<String>,
}

#[allow(clippy::too_many_arguments)]
fn row_of(words: &Words, who: Who, step: Step, open: bool, state: &str, at: u64, now: u64, recent: u64) -> Option<Seen> {
    let quiet = now.saturating_sub(at);
    if quiet > STALE_AFTER_MS || state == "idle" || matches!(state, "finished" | "failed") && quiet > recent {
        return None;
    }
    let mut kind = words.kind(&step);
    let mut state = state.to_string();
    if words.asks.contains(&kind) {
        if open && state == "working" {
            state = "needs-you".into();
        }
        kind = "think".into();
    } else if state == "working" && !open && quiet >= THINKING_AFTER_MS {
        kind = "think".into();
    }
    let same = (step_changes_a_file(words, &step) && state == "working").then(|| scrambled(step.file.trim()));
    Some(Seen {
        row: Doing {
            say: words.say(&state, &kind),
            known_as: HashMap::from([(who.id_is, who.id.clone())]),
            id: who.id,
            source: who.source,
            session: who.session,
            parent: who.parent,
            provider: who.provider,
            title: who.title,
            state,
            kind,
            since_ms: at,
            same,
            windows: who.windows,
        },
        step,
    })
}

fn step_changes_a_file(words: &Words, step: &Step) -> bool {
    let bare = Step { file: String::new(), ..step.clone() };
    !step.file.trim().is_empty() && words.kind(&bare) == "change"
}

fn scrambled(path: &str) -> String {
    static SALT: OnceLock<RandomState> = OnceLock::new();
    format!("{:016x}", SALT.get_or_init(RandomState::new).hash_one(path))
}

/// The rows of a store's question. While nothing was written to the store, its last answer still holds.
fn ask_store(file: &Path, sql: &str, recent: &str) -> Result<Vec<HashMap<String, String>>, String> {
    type Kept = HashMap<(PathBuf, String), (Vec<Option<(u64, SystemTime)>>, Vec<HashMap<String, String>>)>;
    static KEPT: OnceLock<Mutex<Kept>> = OnceLock::new();
    let mark = |file: &Path| fs::metadata(file).ok().and_then(|m| Some((m.len(), m.modified().ok()?)));
    let mut side = file.as_os_str().to_owned();
    side.push("-wal");
    // Read before the question, so what is written meanwhile is asked for next time.
    let marks = vec![mark(file), mark(Path::new(&side))];
    let key = (file.to_path_buf(), sql.to_string());
    let kept = KEPT.get_or_init(Default::default);
    if let Some((before, rows)) = kept.lock().ok().and_then(|kept| kept.get(&key).cloned()) {
        if before == marks {
            return Ok(rows);
        }
    }
    let rows = store::ask(file, sql, &[(":recent", recent)])?;
    if let Ok(mut kept) = kept.lock() {
        kept.insert(key, (marks, rows.clone()));
    }
    Ok(rows)
}

// ------------------------------------------------------------------ Logs: one line for each step

type LogState = (Step, bool, &'static str, u64);

/// How far one session's log is read, and what its newest step was there.
#[derive(Default)]
struct LogRead {
    mark: Option<(u64, SystemTime)>,
    /// Where the first line that was not whole yet begins.
    upto: u64,
    /// The step, whether it goes on, and its id.
    last: Option<(Step, bool, String)>,
    state: &'static str,
    at: u64,
}

/// The newest step of one session's log, and whether its turn goes on. The first time only the end of the file is read,
/// more of it while a long line hides the last step. After that, only what was added.
fn read_log(log: &LogRow, file: &Path) -> Option<LogState> {
    static KEPT: OnceLock<Mutex<HashMap<PathBuf, LogRead>>> = OnceLock::new();
    let meta = fs::metadata(file).ok()?;
    let mark = (meta.len(), meta.modified().ok()?);
    let mut kept = KEPT.get_or_init(Default::default).lock().ok()?;
    if kept.len() > 400 {
        kept.clear();
    }
    let read = kept.entry(file.to_path_buf()).or_default();
    if read.mark != Some(mark) {
        let changed_at = mark.1.duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0);
        if read.mark.is_some() && (read.upto..=read.upto + LOG_TAILS[2]).contains(&mark.0) {
            read.add(log, file, read.upto, true, changed_at);
        } else {
            for tail in LOG_TAILS {
                let from = mark.0.saturating_sub(tail);
                *read = LogRead { state: "working", at: changed_at, ..LogRead::default() };
                read.add(log, file, from, from == 0, changed_at);
                if read.last.is_some() || from == 0 {
                    break;
                }
            }
        }
        read.mark = Some(mark);
    }
    let (step, open, _) = read.last.clone()?;
    Some((step, open, read.state, read.at))
}

impl LogRead {
    /// Takes in every line from `from` on. `whole`: a line begins there. What stands after the last line break may be half
    /// a line: it counts if it can be read, and is read again with what follows.
    fn add(&mut self, log: &LogRow, file: &Path, from: u64, whole: bool, changed_at: u64) {
        let mut bytes = Vec::new();
        let read = fs::File::open(file).and_then(|mut file| file.seek(SeekFrom::Start(from)).and_then(|_| file.read_to_end(&mut bytes)));
        if read.is_err() {
            return;
        }
        let begin = if whole { 0 } else { memchr::memchr(b'\n', &bytes).map_or(bytes.len(), |at| at + 1) };
        self.upto = from + memchr::memrchr(b'\n', &bytes).map_or(begin, |at| at + 1) as u64;
        for line in bytes[begin..].split(|byte| *byte == b'\n').filter(|line| !line.is_empty()) {
            if let Ok(line @ Value::Object(_)) = serde_json::from_str(&String::from_utf8_lossy(line)) {
                self.take(log, &line, changed_at);
            }
        }
    }

    fn take(&mut self, log: &LogRow, line: &Value, changed_at: u64) {
        let entries: Vec<Value> = match dig(line, &log.entries) {
            Some(Value::Array(list)) => list.clone(),
            Some(one @ Value::Object(_)) => vec![one.clone()],
            _ => Vec::new(),
        };
        let mut told = false;
        let mut answered = false;
        for entry in &entries {
            let is = log.entry(&text_at(entry, &log.kind));
            if is == Entry::Step {
                let entry = log.opened(entry);
                self.last = Some((log.step_of(&entry), true, text_at(&entry, &log.step_id)));
                (told, self.state) = (true, "working");
            } else if is == Entry::Done {
                answered = true;
                if let Some((_, open, id)) = self.last.as_mut() {
                    if *id == text_at(entry, &log.done_id) {
                        *open = false;
                        told = true;
                    }
                }
            } else if is != Entry::Other {
                let kind = if is == Entry::Think { "think" } else { "answer" };
                self.last = Some((Step { kind: kind.into(), ..Step::default() }, false, String::new()));
                (told, self.state) = (true, "working");
            }
        }
        let [.., asked, finished] = log.patterns();
        if fits(finished, &text_at(line, &log.finished.at)) {
            (told, self.state) = (true, "finished");
        } else if !answered && fits(asked, &text_at(line, &log.asked.at)) {
            self.last = Some((Step { kind: "think".into(), ..Step::default() }, false, String::new()));
            (told, self.state) = (true, "working");
        }
        if told {
            self.at = ms_of_iso(&text_at(line, &log.at)).unwrap_or(changed_at);
        }
    }
}

/// Codex keeps a step's arguments as JSON in a text.
fn with_arguments(entry: &Value, key: Option<&str>) -> Value {
    let mut entry = entry.clone();
    if let Some(key) = key {
        if let Some(inner) = entry.get(key).and_then(Value::as_str).and_then(|t| serde_json::from_str::<Value>(t).ok()) {
            entry[key] = inner;
        }
    }
    entry
}

pub(crate) fn dig<'a>(value: &'a Value, path: &str) -> Option<&'a Value> {
    path.split('.').try_fold(value, |v, key| v.get(key))
}

pub(crate) fn text_at(value: &Value, path: &str) -> String {
    match dig(value, path) {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(list)) => list.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "),
        Some(Value::Bool(true)) => "true".into(),
        _ => String::new(),
    }
}

/// One session's log, and when it was written to last.
struct Log {
    session: String,
    file: PathBuf,
    changed: SystemTime,
}

impl Log {
    fn quiet_for(&self) -> Duration {
        self.changed.elapsed().unwrap_or_default()
    }
}

/// Every log of one program, looked for again every few seconds.
fn all_logs(log: &LogRow, home: &str) -> Arc<Vec<Log>> {
    /// When it was looked for, when the old ones were looked at too, and what was there.
    type Kept = HashMap<String, (Instant, Instant, Arc<Vec<Log>>)>;
    static KEPT: OnceLock<Mutex<Kept>> = OnceLock::new();
    let pattern = log.files.replacen('~', home, 1);
    let Ok(mut kept) = KEPT.get_or_init(Default::default).lock() else { return Arc::default() };
    let before = kept.get(&pattern);
    if let Some((_, _, logs)) = before.filter(|(at, ..)| at.elapsed() < LOG_SCAN_EVERY) {
        return logs.clone();
    }
    let old_too = before.is_none_or(|(_, at, _)| at.elapsed() > OLD_LOGS_EVERY);
    let old: HashMap<&Path, SystemTime> = match before {
        Some((_, _, logs)) if !old_too => logs.iter().filter(|log| log.quiet_for() > LOG_OLD).map(|log| (log.file.as_path(), log.changed)).collect(),
        _ => HashMap::new(),
    };
    let changed = |file: &Path| old.get(file).copied().or_else(|| fs::metadata(file).ok().filter(|m| m.is_file())?.modified().ok());
    let logs = Arc::new(matching(&pattern).into_iter().filter_map(|(session, file)| Some(Log { changed: changed(&file)?, session, file })).collect::<Vec<_>>());
    let old_at = before.filter(|_| !old_too).map_or_else(Instant::now, |(_, at, _)| *at);
    kept.insert(pattern, (Instant::now(), old_at, logs.clone()));
    logs
}

/// The logs of sessions that may be at work: the ones written to lately, and for longer the ones of a session that is open.
fn fresh_logs(log: &LogRow, home: &str, open: &[HashMap<String, String>]) -> Vec<(String, PathBuf)> {
    let open: HashSet<&String> = open.iter().filter_map(|names| names.get(&log.id_is)).collect();
    all_logs(log, home)
        .iter()
        .filter(|log| log.quiet_for() < if open.contains(&log.session) { Duration::from_millis(STALE_AFTER_MS) } else { LOG_FRESH })
        .map(|log| (log.session.clone(), log.file.clone()))
        .collect()
}

/// The places a pattern names, each with what stood at `{session}`. `*` stands for anything inside one folder's name.
/// A folder that did not change since is not listed again.
pub(crate) fn matching(pattern: &str) -> Vec<(String, PathBuf)> {
    type Fits = Vec<(Option<String>, PathBuf)>;
    static KEPT: OnceLock<Mutex<HashMap<(PathBuf, String), (SystemTime, Fits)>>> = OnceLock::new();
    let Ok(mut kept) = KEPT.get_or_init(Default::default).lock() else { return Vec::new() };
    let mut found = vec![(String::new(), PathBuf::from("/"))];
    for part in pattern.split('/').filter(|p| !p.is_empty()) {
        if !part.contains('*') && !part.contains("{session}") {
            found.iter_mut().for_each(|(_, p)| p.push(part));
            continue;
        }
        let shape = LazyCell::new(|| Regex::new(&format!("^{}$", regex::escape(part).replace("\\*", ".*?").replace("\\{session\\}", "([0-9A-Za-z_-]{8,}?)"))));
        let list = |folder: &Path| -> Option<Fits> {
            let shape = shape.as_ref().ok()?;
            let fits = fs::read_dir(folder).ok()?.flatten().filter_map(|entry| {
                let name = entry.file_name().to_string_lossy().into_owned();
                let hit = shape.captures(&name)?;
                Some((hit.get(1).map(|m| m.as_str().to_string()), entry.path()))
            });
            Some(fits.collect())
        };
        let mut inside = Vec::new();
        for (session, folder) in found {
            let Ok(changed) = fs::metadata(&folder).and_then(|m| m.modified()) else { continue };
            let key = (folder, part.to_string());
            if kept.get(&key).is_none_or(|(at, _)| *at != changed) {
                let Some(fits) = list(&key.0) else { continue };
                kept.insert(key.clone(), (changed, fits));
            }
            inside.extend(kept[&key].1.iter().map(|(own, path)| (own.clone().unwrap_or_else(|| session.clone()), path.clone())));
        }
        found = inside;
    }
    found
}

/// The AI's own sentence about its step, from its log.
fn own_sentence(req: &DoingRequest, session: &str) -> Option<String> {
    let home = req.home.clone().or_else(|| std::env::var("HOME").ok())?;
    Places::shipped().logs.iter().find_map(|log| {
        let (step, open, ..) = all_logs(log, &home).iter().filter(|one| one.session == session).find_map(|one| read_log(log, &one.file))?;
        (open && !step.about.is_empty()).then_some(step.about)
    })
}

// ------------------------------------------------------------------ Time

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// Days since 1970-01-01 of a calendar day, and back (Howard Hinnant's civil-day sums).
fn days_of(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
}

fn iso_ms(ms: u64) -> String {
    let (days, rest) = ((ms / 86_400_000) as i64, ms % 86_400_000);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let (d, m) = (doy - (153 * mp + 2) / 5 + 1, if mp < 10 { mp + 3 } else { mp - 9 });
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}.{:03}Z", rest / 3_600_000, rest / 60_000 % 60, rest / 1000 % 60, rest % 1000)
}

/// `2026-12-23T20:05:08.876Z`, with or without the part of a second. Every program here writes UTC.
pub(crate) fn ms_of_iso(text: &str) -> Option<u64> {
    let text = text.trim();
    let number = |from: usize, to: usize| text.get(from..to)?.parse::<i64>().ok();
    let (y, m, d) = (number(0, 4)?, number(5, 7)?, number(8, 10)?);
    let (h, min, s) = (number(11, 13)?, number(14, 16)?, number(17, 19)?);
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) || text.as_bytes().get(10).is_none_or(|b| *b != b'T' && *b != b' ') {
        return None;
    }
    let part: String = text.get(19..)?.strip_prefix('.').unwrap_or("").chars().take_while(char::is_ascii_digit).chain("000".chars()).take(3).collect();
    let seconds = days_of(y, m, d) * 86_400 + h * 3600 + min * 60 + s;
    u64::try_from(seconds * 1000 + part.parse::<i64>().ok()?).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn word(step: Step) -> String {
        Words::shipped().reads(&step)
    }
    fn ran(command: &str) -> String {
        word(Step { kind: "command".into(), command: command.into(), ..Step::default() })
    }
    fn used(tool: &str, file: &str) -> String {
        word(Step { kind: "tool".into(), tool: tool.into(), file: file.into(), ..Step::default() })
    }

    #[test]
    fn a_command_is_named_by_what_it_does() {
        for (command, says) in [
            ("cd /a/b && cargo test --lib doing", "Running tests"),
            ("npm run build", "Building"),
            ("npm ci && npm test", "Running tests"),
            ("git -C /a/b commit -m 'cargo test passes'", "Saving its work"),
            ("git push origin main", "Sending its work"),
            ("git status --short | head -40", "Checking changes"),
            ("grep -rn \"cargo test\" src | head", "Looking around"),
            ("rg 'git push' .", "Looking around"),
            ("sed -n '1,40p' a.rs", "Reading"),
            ("/opt/homebrew/bin/python3 -I - <<'EOF'\nimport os\ngit push\ncargo test\nEOF", "Running a script"),
            ("/bin/zsh -lc 'cd /x && swift build'", "Building"),
            ("lockf -k /tmp/x sh -c 'uptime; cargo test'", "Running tests"),
            ("FOO=1 sudo -E npx wrangler deploy", "Putting it live"),
            ("cat q.sql | psql service=x", "Checking the database"),
            ("echo hello", "Running a command"),
            ("", "Running a command"),
            ("some-tool-nobody-knows --flag", "Running a command"),
            ("sleep 5", "Waiting"),
            ("rm -rf build", "Tidying files"),
            ("curl -s http://127.0.0.1:1/health 2>&1 | jq .", "Opening a page"),
            (r#""cd /x\ncargo test""#, "Running tests"),
        ] {
            assert_eq!(ran(command), says, "{command}");
        }
    }

    #[test]
    fn a_tool_is_named_by_what_it_does() {
        for (tool, file, says) in [
            ("Read", "/a/b.rs", "Reading"),
            ("Read", "/a/b.PNG", "Looking at a picture"),
            ("Edit", "/a/b.swift", "Editing code"),
            ("mcp__random_name__amount_Edit", "/a/b.css", "Styling"),
            ("mcp__random_name__jaguar_Write", "/a/PLAN.md", "Writing"),
            ("apply_patch", "/a/b.json", "Editing data"),
            ("Write", "/a/b.unknown", "Editing a file"),
            ("WebSearch", "", "Searching the web"),
            ("mcp__t3-code__delegate_task", "", "Getting help"),
            ("mcp__t3-code__t3_thread_send", "", "Talking to another AI"),
            ("mcp__xdive__xdive_say", "", "Speaking"),
            ("mcp__xdive__xdive_act", "", "Using the screen"),
            ("mcp__mobbin__search_screens", "", "Looking for ideas"),
            ("t3-code.delegate_task", "", "Getting help"),
            ("Run send_message", "", "Talking to another AI"),
            ("mcp__nobody__does_this", "", "Working"),
            ("", "", "Working"),
        ] {
            assert_eq!(used(tool, file), says, "{tool} {file}");
        }
    }

    #[test]
    fn every_kind_a_row_names_has_words() {
        let words = Words::shipped();
        let rules = words.tools.iter().chain(&words.commands).chain(&words.files);
        for kind in rules.map(|r| &r.kind).chain(Places::shipped().stores.iter().flat_map(|s| s.kinds.values())) {
            assert!(words.words.contains_key(kind) || words.asks.contains(kind) || kind == "tool", "{kind} has no words");
        }
        for say in words.sentences() {
            assert!(say.chars().count() <= 24, "\"{say}\" is too long for a card");
        }
    }

    /// Whatever a step holds, what people read is one of our own sentences.
    #[test]
    fn nothing_from_the_work_reaches_the_words() {
        let words = Words::shipped();
        let ours = words.sentences();
        let bits = ["git", "push", "'", "\"", "`", "\\", "<<EOF", "\n", "EOF", "|", "&&", ";", "$(", ")", "SECRET-9f", "cargo", "test", "é", "🙂", "-c", "sh", "\0", "#", "&", ">", "2>&1", " "];
        let mut seed = 7u64;
        let mut roll = |n: usize| {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            (seed >> 33) as usize % n
        };
        for _ in 0..20_000 {
            let text: String = (0..roll(14)).map(|_| [bits[roll(bits.len())], " "][..1 + roll(2)].concat()).collect();
            let step = Step {
                kind: ["command", "tool", "change", "", "SECRET-9f"][roll(5)].into(),
                tool: text.clone(),
                command: text.clone(),
                file: text.clone(),
                about: text,
            };
            for state in ["working", "needs-you", "finished", "failed", "SECRET-9f"] {
                let say = words.say(state, &words.kind(&step));
                assert!(ours.contains(say.as_str()), "{say:?}");
            }
        }
    }

    #[test]
    fn time_goes_there_and_back() {
        for ms in [0, 951_782_400_123, 1_798_070_708_876, 4_102_444_799_999] {
            assert_eq!(ms_of_iso(&iso_ms(ms)), Some(ms));
        }
        assert_eq!(ms_of_iso("2026-12-24T02:05:08Z"), Some(1_798_077_908_000));
        assert_eq!(iso_ms(1_798_077_908_876), "2026-12-24T02:05:08.876Z");
        for wrong in ["", "yesterday", "2026-13-01T00:00:00Z", "2026-12-24", "é026-12-24T02:05:08Z"] {
            assert_eq!(ms_of_iso(wrong), None, "{wrong}");
        }
    }

    const NOW: u64 = 1_798_077_908_876;

    fn request(home: &Path, places: Value) -> DoingRequest {
        DoingRequest { home: Some(home.to_string_lossy().into()), now_ms: Some(NOW), places: Some(places), ..DoingRequest::default() }
    }

    fn one_store(home: &Path, values: &str) -> DoingRequest {
        store::make(&home.join("s.db"), &format!("CREATE TABLE t(id,title,session,parent,state,at,kind,step,tool,command,file); INSERT INTO t VALUES {values};"));
        request(home, json!({ "stores": [{ "id": "s", "id_is": "S_ID", "file": "~/s.db", "doing": ["SELECT * FROM t WHERE at > :recent OR state = 'working'"], "kinds": { "cmd": "command", "dyn": "tool" } }] }))
    }

    /// T3 Code keeps every run there ever was, 19,000 after a few weeks, and it is asked once a second.
    #[test]
    fn t3_code_is_asked_without_reading_every_run() {
        let home = tempfile::tempdir().unwrap();
        let (file, now, before) = (home.path().join("t3.db"), iso_ms(NOW - 500), iso_ms(NOW - 3_600_000));
        store::make(&file, &format!("
            CREATE TABLE orchestration_v2_projection_threads(thread_id TEXT PRIMARY KEY, project_id, title, default_provider, updated_at, archived_at, deleted_at, payload_json);
            CREATE INDEX threads_project_updated ON orchestration_v2_projection_threads(project_id, updated_at);
            CREATE TABLE orchestration_v2_projection_runs(run_id TEXT PRIMARY KEY, thread_id, ordinal, status, requested_at, completed_at);
            CREATE INDEX runs_thread_ordinal ON orchestration_v2_projection_runs(thread_id, ordinal);
            CREATE INDEX runs_recovery ON orchestration_v2_projection_runs(status, thread_id) WHERE status IN ('queued', 'preparing', 'starting', 'running', 'waiting');
            CREATE TABLE orchestration_v2_projection_turn_items(turn_item_id TEXT PRIMARY KEY, run_id, ordinal, type, status, updated_at, payload_json);
            CREATE INDEX items_run_ordinal ON orchestration_v2_projection_turn_items(run_id, ordinal);
            CREATE TABLE orchestration_v2_projection_provider_threads(provider_thread_id TEXT PRIMARY KEY, thread_id, last_run_ordinal, payload_json);
            CREATE INDEX provider_threads_thread ON orchestration_v2_projection_provider_threads(thread_id);
            CREATE TABLE orchestration_v2_projection_runtime_requests(request_id TEXT PRIMARY KEY, thread_id, status);
            CREATE INDEX requests_thread_status ON orchestration_v2_projection_runtime_requests(thread_id, status);
            INSERT INTO orchestration_v2_projection_threads VALUES ('works','p','','codex','{before}',NULL,NULL,'{{}}'), ('ended','p','','codex','{now}',NULL,NULL,'{{}}'),
              ('waits','p','','codex','{now}',NULL,NULL,'{{}}'), ('long-ago','q','','codex','{before}',NULL,NULL,'{{}}'), ('put-away','q','','codex','{now}','{now}',NULL,'{{}}');
            INSERT INTO orchestration_v2_projection_runs VALUES ('1','works',1,'running','{before}',NULL), ('2','ended',1,'completed','{before}','{before}'), ('3','ended',2,'completed','{before}','{now}'),
              ('4','waits',1,'queued','{now}',NULL), ('5','long-ago',1,'completed','{before}','{before}'), ('6','put-away',1,'running','{now}',NULL);"));
        let t3 = Places::shipped().stores.iter().find(|store| store.id == "t3-code").unwrap().doing.join("\n");
        let recent = iso_ms(NOW - 15_000);
        let rows = ask_store(&file, &t3, &recent).unwrap();
        let mut who: Vec<(&str, &str)> = rows.iter().map(|row| (row["id"].as_str(), row["state"].as_str())).collect();
        who.sort();
        assert_eq!(who, [("ended", "finished"), ("works", "working")]);
        let steps = store::ask(&file, &format!("EXPLAIN QUERY PLAN {t3}"), &[(":recent", &recent)]).unwrap();
        let whole: Vec<&String> = steps.iter().map(|step| &step["detail"]).filter(|step| step.starts_with("SCAN") && !step.contains("COVERING INDEX")).collect();
        assert!(whole.is_empty(), "read as a whole: {whole:?}");
    }

    #[test]
    fn a_store_says_who_is_at_work_and_on_what() {
        let home = tempfile::tempdir().unwrap();
        let just_now = iso_ms(NOW - 500);
        let while_ago = iso_ms(NOW - 9_000);
        let req = one_store(home.path(), &format!(
            "('a','First','sa',NULL,'working','{just_now}','dyn','running','Edit',NULL,'/x/same.rs'), \
             ('b','Second',NULL,'a','working','{just_now}','dyn','completed','Write',NULL,'/x/same.rs'), \
             ('c','Third',NULL,NULL,'working','{while_ago}','cmd','completed',NULL,'cargo test',NULL), \
             ('d','Fourth',NULL,NULL,'working','{while_ago}','cmd','running',NULL,'cargo test',NULL), \
             ('e','Fifth',NULL,NULL,'working','2025-01-01T00:00:00.000Z','cmd','running',NULL,'cargo test',NULL), \
             ('f','Sixth',NULL,NULL,'working','{just_now}','dyn','running','AskUserQuestion',NULL,NULL), \
             ('g','Seventh',NULL,NULL,'finished','{just_now}','cmd','completed',NULL,'ls',NULL), \
             ('g','Seventh',NULL,NULL,'working','{while_ago}','cmd','running',NULL,'rg x',NULL), \
             ('h','Eighth',NULL,NULL,'failed','{just_now}','cmd','failed',NULL,'ls',NULL)"
        ));
        let answer = doing(&req);
        assert!(answer.failed.is_empty(), "{:?}", answer.failed);
        let by: HashMap<&str, &Doing> = answer.rows.iter().map(|r| (r.id.as_str(), r)).collect();
        assert_eq!(by["a"].say, "Editing code");
        assert_eq!(by["b"].parent.as_deref(), Some("a"));
        assert_eq!(by["b"].known_as["S_ID"], "b");
        assert!(by["a"].same.is_some() && by["a"].same == by["b"].same, "two AIs on one file carry the same mark");
        assert!(!by["a"].same.as_deref().unwrap().contains("same.rs"));
        assert_eq!(by["c"].say, "Thinking", "its step ended a while ago and the turn goes on");
        assert_eq!(by["d"].say, "Running tests", "a long step is still that step");
        assert!(!by.contains_key("e"), "a year-old row does not claim to work");
        assert_eq!((by["f"].state.as_str(), by["f"].say.as_str()), ("needs-you", "Needs you"));
        assert_eq!(by["g"].say, "Looking around", "the turn at work speaks before the one that ended");
        assert_eq!(by["h"].say, "Got stuck");
        assert_eq!(answer.rows.len(), 7);
        assert_eq!(about_one(&req, "sa").unwrap()["what"], "same.rs");
        assert!(serde_json::to_string(&answer).unwrap().find("same.rs").is_none(), "only the owner's question tells the file");
        assert_eq!(about_one(&req, "nobody"), None);
    }

    #[test]
    fn a_wrong_or_missing_store_is_said_and_stops_nothing() {
        let home = tempfile::tempdir().unwrap();
        fs::write(home.path().join("junk.db"), b"not a database at all, just some bytes that go on for a while").unwrap();
        let answer = doing(&request(home.path(), json!({ "stores": [
            { "id": "gone", "id_is": "G", "file": "~/gone.db", "doing": ["SELECT 1"] },
            { "id": "junk", "id_is": "J", "file": "~/junk.db", "doing": ["SELECT 1 FROM t"] },
            { "id": "no-question", "id_is": "N", "file": "~/junk.db" }
        ] })));
        assert!(answer.rows.is_empty());
        assert_eq!(answer.failed.iter().map(|f| f.source.as_str()).collect::<Vec<_>>(), ["junk"]);
    }

    fn log_file(home: &Path, lines: &[Value]) {
        let folder = home.join(".claude/projects/p");
        fs::create_dir_all(&folder).unwrap();
        fs::write(folder.join("11111111-aaaa.jsonl"), lines.iter().map(|l| format!("{l}\n")).collect::<String>()).unwrap();
    }

    fn from_log(lines: &[Value]) -> (Option<Doing>, DoingRequest) {
        let home = tempfile::tempdir().unwrap();
        log_file(home.path(), lines);
        let mut places: Value = serde_json::from_str(STORES).unwrap();
        places["stores"] = json!([]);
        let req = request(home.path(), places);
        let row = doing(&req).rows.pop();
        std::mem::forget(home);
        (row, req)
    }

    fn used_line(id: &str, name: &str, input: Value) -> Value {
        json!({ "type": "assistant", "timestamp": iso_ms(NOW - 400), "message": { "stop_reason": "tool_use", "content": [{ "type": "tool_use", "id": id, "name": name, "input": input }] } })
    }

    #[test]
    fn a_log_says_it_too_with_no_store() {
        let asked = json!({ "type": "user", "timestamp": iso_ms(NOW - 9_000), "message": { "content": "do it" } });
        let done = json!({ "type": "user", "timestamp": iso_ms(NOW - 100), "message": { "content": [{ "type": "tool_result", "tool_use_id": "t1", "content": "ok" }] } });
        let end = json!({ "type": "assistant", "timestamp": iso_ms(NOW - 50), "message": { "stop_reason": "end_turn", "content": [{ "type": "text", "text": "All done." }] } });
        let step = used_line("t1", "Bash", json!({ "command": "cargo test", "description": "Run every test once" }));

        let (row, req) = from_log(&[asked.clone(), step.clone()]);
        let row = row.unwrap();
        assert_eq!((row.say.as_str(), row.provider.as_deref()), ("Running tests", Some("claude")));
        assert_eq!(row.known_as["CLAUDE_CODE_SESSION_ID"], "11111111-aaaa");
        assert_eq!(about_one(&req, "11111111-aaaa").unwrap()["what"], "Run every test once");
        assert_eq!(from_log(&[asked.clone(), step.clone(), done.clone()]).0.unwrap().say, "Running tests", "for a moment after it ends");
        assert_eq!(from_log(&[asked.clone(), step, done, end]).0.unwrap().say, "Done");
        assert_eq!(from_log(&[asked]).0.unwrap().say, "Thinking");
    }

    /// Codex writes the time before the id, and both have dashes in them.
    #[test]
    fn a_session_is_the_whole_id_in_its_file_name() {
        let home = tempfile::tempdir().unwrap();
        let id = "01a2abf4-e3c3-7043-b934-69dfea95a8e8";
        for (folder, name) in [(".claude/projects/p", format!("{id}.jsonl")), (".codex/sessions/2026/12/25", format!("rollout-2026-12-25T00-48-02-{id}.jsonl"))] {
            fs::create_dir_all(home.path().join(folder)).unwrap();
            fs::write(home.path().join(folder).join(name), "").unwrap();
        }
        for log in &Places::shipped().logs {
            let found = matching(&log.files.replacen('~', &home.path().to_string_lossy(), 1));
            assert_eq!(found.iter().map(|(session, _)| session.as_str()).collect::<Vec<_>>(), [id], "{}", log.id);
        }
    }

    /// A long step writes nothing for a long time. The session is at work as long as somebody knows it is open.
    #[test]
    fn a_long_step_counts_while_its_session_is_open() {
        let home = tempfile::tempdir().unwrap();
        let mut step = used_line("t1", "Bash", json!({ "command": "cargo test" }));
        step["timestamp"] = json!(iso_ms(NOW - 600_000));
        log_file(home.path(), &[step]);
        let log = fs::File::options().write(true).open(home.path().join(".claude/projects/p/11111111-aaaa.jsonl")).unwrap();
        log.set_modified(SystemTime::now() - Duration::from_secs(600)).unwrap();
        let mut places: Value = serde_json::from_str(STORES).unwrap();
        places["stores"] = json!([]);
        let mut req = request(home.path(), places);
        assert_eq!(doing(&req).rows, []);
        req.sessions = vec![HashMap::from([("CLAUDE_CODE_SESSION_ID".into(), "11111111-aaaa".into())])];
        assert_eq!(doing(&req).rows[0].say, "Running tests");
    }

    /// What did not change is not asked twice, and what did is seen at once.
    #[test]
    fn a_new_log_and_a_new_row_are_seen() {
        let home = tempfile::tempdir().unwrap();
        for folder in ["a", "b"] {
            fs::create_dir(home.path().join(folder)).unwrap();
        }
        let pattern = format!("{}/*/{{session}}.log", home.path().display());
        let seen = || {
            let mut all: Vec<String> = matching(&pattern).into_iter().map(|(session, _)| session).collect();
            all.sort();
            all
        };
        assert_eq!(seen(), [""; 0]);
        fs::write(home.path().join("a/11111111.log"), "").unwrap();
        fs::write(home.path().join("b/no-log-at-all"), "").unwrap();
        assert_eq!((seen(), seen()), (vec!["11111111".to_string()], vec!["11111111".to_string()]));
        fs::write(home.path().join("b/22222222.log"), "").unwrap();
        assert_eq!(seen(), ["11111111", "22222222"]);
        fs::remove_file(home.path().join("a/11111111.log")).unwrap();
        assert_eq!(seen(), ["22222222"]);

        let req = one_store(home.path(), &format!("('a','First',NULL,NULL,'working','{}','cmd','running',NULL,'cargo test',NULL)", iso_ms(NOW - 500)));
        assert_eq!((doing(&req).rows.len(), doing(&req).rows.len()), (1, 1));
        store::make(&home.path().join("s.db"), &format!("INSERT INTO t VALUES ('b','Second',NULL,NULL,'finished','{}','cmd','completed',NULL,'ls',NULL);", iso_ms(NOW - 500)));
        assert_eq!(doing(&req).rows.len(), 2);
        // Nothing was written since, but the one that ended is no longer news.
        assert_eq!(doing(&DoingRequest { now_ms: Some(NOW + 60_000), ..req }).rows.iter().map(|row| row.id.as_str()).collect::<Vec<_>>(), ["a"]);
    }

    /// A log that grows, half a line at a time too, says the same as one read from its start.
    #[test]
    fn a_log_that_grows_is_read_on_from_where_it_was() {
        let places: Places = serde_json::from_str(STORES).unwrap();
        let log = places.logs.iter().find(|log| log.id_is == "CLAUDE_CODE_SESSION_ID").unwrap();
        let ended = |id: &str| json!({ "type": "user", "timestamp": iso_ms(NOW - 100), "message": { "content": [{ "type": "tool_result", "tool_use_id": id, "content": "x".repeat(90_000) }] } });
        let lines = [
            json!({ "type": "user", "timestamp": iso_ms(NOW - 9_000), "message": { "content": "do it" } }),
            used_line("t1", "Bash", json!({ "command": "cargo test" })),
            ended("t1"),
            used_line("t2", "Read", json!({ "file_path": "/a.rs" })),
            ended("t1"),
            ended("t2"),
            json!({ "type": "assistant", "timestamp": iso_ms(NOW - 50), "message": { "stop_reason": "end_turn", "content": [{ "type": "text", "text": "Done é." }] } }),
        ];
        let folder = tempfile::tempdir().unwrap();
        let (grows, whole) = (folder.path().join("grows.jsonl"), folder.path().join("whole.jsonl"));
        let mut text = Vec::new();
        for (n, line) in lines.iter().enumerate() {
            let line = format!("{line}\n").into_bytes();
            for part in [&line[..line.len() / 2], &line[line.len() / 2..]] {
                text.extend_from_slice(part);
                fs::write(&grows, &text).unwrap();
                fs::write(&whole, &text).unwrap();
                let once = whole.with_file_name(format!("{n}-{}.jsonl", text.len()));
                fs::rename(&whole, &once).unwrap();
                let (grown, once) = (read_log(log, &grows), read_log(log, &once));
                let told = |state: &Option<LogState>| state.as_ref().map(|(step, open, state, at)| (step.tool.clone(), step.kind.clone(), *open, *state, *at));
                assert_eq!(told(&grown), told(&once), "after line {n}");
            }
        }
        // Written anew and shorter: it starts over.
        fs::write(&grows, format!("{}\n", lines[1])).unwrap();
        assert_eq!(read_log(log, &grows).unwrap().0.tool, "Bash");
    }

    #[test]
    fn a_broken_log_gives_a_row_or_nothing_and_never_stops() {
        assert_eq!(from_log(&[]).0, None);
        let home = tempfile::tempdir().unwrap();
        let folder = home.path().join(".claude/projects/p");
        fs::create_dir_all(&folder).unwrap();
        let good = used_line("t1", "Read", json!({ "file_path": "/a.rs" })).to_string();
        let long = format!("{}\n{good}\n", json!({ "type": "user", "x": "y".repeat(300_000) }));
        let cases: [Vec<u8>; 5] = [
            b"\xff\xfe\x00\x01 binary \x00\n".to_vec(),
            good.as_bytes()[..good.len() / 2].to_vec(),
            format!("{good}\n{{\"type\":").into_bytes(),
            long.into_bytes(),
            [vec![b'x'; 2_000_000], b"\n".to_vec(), good.clone().into_bytes()].concat(),
        ];
        let mut places: Value = serde_json::from_str(STORES).unwrap();
        places["stores"] = json!([]);
        let says: Vec<Option<String>> = cases
            .iter()
            .enumerate()
            .map(|(n, bytes)| {
                let file = folder.join(format!("2222222{n}-bbbb.jsonl"));
                fs::write(&file, bytes).unwrap();
                let home = tempfile::tempdir().unwrap();
                fs::create_dir_all(home.path().join(".claude/projects/p")).unwrap();
                fs::rename(&file, home.path().join(format!(".claude/projects/p/2222222{n}-bbbb.jsonl"))).unwrap();
                doing(&request(home.path(), places.clone())).rows.pop().map(|r| r.say)
            })
            .collect();
        assert_eq!(says, [None, None, Some("Reading".into()), Some("Reading".into()), Some("Reading".into())]);
    }
}
