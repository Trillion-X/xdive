//! What stands in one AI's own record: who said what, what it did, what it wrote and what it got to see.
//!
//! Where a record is and whose a line is stand in `read-data/chat-stores.json`, under `record`. For the chat's owner only:
//! these are the words themselves.

use crate::doing::{dig, matching, ms_of_iso, pattern, text_at, DoingRequest, Entry, LogRow, Places};
use crate::{collapse_ws, slice_chars, store};
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::fs::File;
use std::os::unix::fs::{FileExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::slice;

/// The first piece read from a log's end. Each one before it is twice as long, up to the longest.
const PIECE: u64 = 128 * 1024;
const LONGEST_PIECE: u64 = 4 * 1024 * 1024;
/// More of a log than this is never read for one question, however little was found in it.
const MOST: u64 = 16 * 1024 * 1024;

// ------------------------------------------------------------------ The rows in the data

#[derive(Clone, Deserialize)]
#[serde(try_from = "String")]
struct Pattern(Regex);

impl TryFrom<String> for Pattern {
    type Error = String;
    fn try_from(text: String) -> Result<Self, String> {
        pattern(&text).map(Self)
    }
}

impl Default for Pattern {
    fn default() -> Self {
        Self(Regex::new("").expect("an empty pattern"))
    }
}

/// `record` for every program.
#[derive(Clone, Default, Deserialize)]
#[serde(default)]
pub(crate) struct Words {
    limits: HashMap<String, usize>,
    instead: Vec<Instead>,
    whose: Vec<Whose>,
}

#[derive(Clone, Deserialize)]
struct Instead {
    is: Pattern,
    becomes: String,
}

#[derive(Clone, Default, Deserialize)]
#[serde(default)]
struct Whose {
    at: String,
    is: Pattern,
    whose: String,
    entries: Option<String>,
    letters: Option<usize>,
}

/// `record` of a program with a log.
#[derive(Clone, Deserialize)]
pub(crate) struct InLog {
    whose: Vec<Whose>,
    text: Vec<String>,
    did: Vec<String>,
    wrote: Vec<Whose>,
    saw: String,
    /// What else a line may say, by its name: where to look, and what counts there.
    #[serde(default)]
    keeps: HashMap<String, Whose>,
}

impl InLog {
    /// The row that says whose a line is. A line that is nobody's here, such as a helper's, has none.
    fn whose_is(&self, line: &Value) -> Option<&Whose> {
        self.whose.iter().find(|row| row.is.0.is_match(&text_at(line, &row.at))).filter(|row| !row.whose.is_empty())
    }
}

/// `record` of a program with a database.
#[derive(Clone, Deserialize)]
pub(crate) struct InStore {
    session: Vec<String>,
    said: Vec<String>,
}

// ------------------------------------------------------------------ The answer

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Line {
    pub ms: u64,
    /// `person`, `ai`, `did`, `saw`, `wrote` or `other`.
    pub whose: String,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Record {
    /// Whose record it is: the id of its program's row under `logs`. For messages a store keeps itself, the provider's name there.
    pub program: String,
    /// The session it was read from. A store's own messages may have none.
    pub session: Option<String>,
    /// The oldest first.
    pub lines: Vec<Line>,
    /// What else stands there last, such as the folder it works in.
    pub keeps: HashMap<String, String>,
    /// Given back with the next question, it brings only what is new since this one.
    pub mark: String,
    /// Something older was left out.
    pub cut: bool,
    /// These lines begin the record. With a mark: it did not hold any more (another session, a log written anew), so they
    /// take the place of the lines before.
    pub anew: bool,
}

/// What stands in the record of one chat, asked by its own id or its session's: the newest lines, as many as fit into
/// `letters`. `None` when there is no such record.
pub fn record(req: &DoingRequest, id: &str, letters: usize, since: Option<&str>) -> Option<Record> {
    let own_places = req.places.clone().map(serde_json::from_value::<Places>).transpose().ok()?;
    let places = own_places.as_ref().unwrap_or_else(|| Places::shipped());
    let home = req.home();
    let mut take = Take { words: &places.record, lines: Vec::new(), keeps: HashMap::new(), left: letters, cut: false };
    let thread = places.stores.iter().find_map(|store| {
        let (asks, file) = (store.record.as_ref()?, PathBuf::from(store.file.replacen('~', &home, 1)));
        let row = file.is_file().then(|| store::ask(&file, &asks.session.join("\n"), &[(":id", id)]).ok()?.pop())??;
        Some((asks, file, row))
    });
    let session = thread.as_ref().map_or(Some(id), |(.., row)| row.get("session").map(String::as_str));
    let log = places.logs.iter().find_map(|log| {
        let (session, file) = matching(&log.files.replacen('~', &home, 1)).into_iter().find(|(own, _)| Some(own.as_str()) == session)?;
        Some((log, log.record.as_ref()?, session, file))
    });
    let (program, session, (mark, anew)) = match (log, thread) {
        (Some((log, asks, session, file)), _) => {
            let read = take.from_log(log, asks, &file, &session, since)?;
            (log.id.clone(), Some(session), read)
        }
        (None, Some((asks, file, mut row))) => (row.remove("provider").unwrap_or_default(), row.remove("session"), take.from_store(asks, &file, id, since)?),
        (None, None) => return None,
    };
    take.lines.reverse();
    Some(Record { program, session, lines: take.lines, keeps: take.keeps, mark, cut: take.cut, anew })
}

/// The lines taken so far, the newest first, and how many letters are left for older ones.
struct Take<'a> {
    words: &'a Words,
    lines: Vec<Line>,
    keeps: HashMap<String, String>,
    left: usize,
    cut: bool,
}

impl Take<'_> {
    /// Takes one line. False: there is no room for it, nor for anything older.
    fn add(&mut self, line: Line) -> bool {
        let letters = line.text.chars().count();
        self.cut = letters > self.left;
        if !self.cut {
            self.left -= letters;
            self.lines.push(line);
        } else if self.lines.is_empty() && self.left > 0 {
            self.lines.push(Line { text: clip(&line.text, self.left), ..line });
        }
        !self.cut
    }

    /// A line somebody said, or nothing when none of it is anybody's words.
    fn said(&self, ms: u64, whose: &str, text: &str, letters: Option<usize>) -> Option<Line> {
        let (mut text, mut whose) = (text.trim().to_string(), whose);
        if whose == "person" {
            for row in &self.words.instead {
                if row.is.0.is_match(&text) {
                    text = row.is.0.replace_all(&text, row.becomes.as_str()).trim().to_string();
                }
            }
            whose = self.words.whose.iter().find(|row| row.is.0.is_match(&text)).map_or(whose, |row| &row.whose);
        }
        let limit = letters.or_else(|| self.words.limits.get(whose).copied()).unwrap_or(usize::MAX);
        (!text.is_empty()).then(|| Line { ms, whose: whose.into(), text: clip(&text, limit) })
    }

    /// Both ways give the mark for the next question, and whether the lines begin the record.
    fn from_store(&mut self, asks: &InStore, file: &Path, id: &str, since: Option<&str>) -> Option<(String, bool)> {
        let after = since.and_then(|mark| mark.strip_prefix(id)?.strip_prefix('|'));
        let rows = store::ask(file, &asks.said.join("\n"), &[(":id", id), (":after", after.unwrap_or(""))]).ok()?;
        let newest = rows.iter().filter_map(|row| row.get("changed")).max().map(String::as_str).or(after)?;
        let mark = format!("{id}|{newest}");
        let all = rows.first().and_then(|row| row.get("of")?.parse().ok()).unwrap_or(0);
        let whole = rows.iter().all(|row| {
            let of = |key: &str| row.get(key).map_or("", String::as_str);
            self.said(ms_of_iso(of("at")).unwrap_or(0), of("whose"), of("text"), None).is_none_or(|line| self.add(line))
        });
        self.cut = !whole || all > rows.len();
        Some((mark, after.is_none()))
    }

    fn from_log(&mut self, log: &LogRow, asks: &InLog, path: &Path, session: &str, since: Option<&str>) -> Option<(String, bool)> {
        let file = File::open(path).ok()?;
        let meta = file.metadata().ok()?;
        let changed_at = u64::try_from(meta.mtime() * 1000).unwrap_or(0);
        // A mark holds while it is the same file and a line still ends there.
        let own = format!("{session}|{}|", meta.ino());
        let after = since.and_then(|mark| mark.strip_prefix(&own)?.parse::<u64>().ok()).filter(|at| {
            let mut byte = [0];
            *at == 0 || *at <= meta.len() && file.read_exact_at(&mut byte, at - 1).is_ok() && byte[0] == b'\n'
        });
        let upto = self.back(&file, after.unwrap_or(0), meta.len(), |take, line| {
            let Ok(line) = serde_json::from_slice::<Value>(line) else { return true };
            if asks.whose_is(&line).is_some() {
                for (name, row) in &asks.keeps {
                    let says = text_at(&line, &row.at);
                    if !says.is_empty() && row.is.0.is_match(&says) && !take.keeps.contains_key(name) { take.keeps.insert(name.clone(), says); }
                }
            }
            let lines = take.lines_of(log, asks, &line, changed_at);
            lines.into_iter().rev().all(|line| take.add(line))
        });
        Some((format!("{own}{upto}"), after.is_none()))
    }

    /// Goes through the whole lines between two places of a file, the last one first, until `each` says no. Gives the place
    /// where the last whole line ends.
    fn back(&mut self, file: &File, floor: u64, end: u64, mut each: impl FnMut(&mut Self, &[u8]) -> bool) -> u64 {
        // `rest` is the end of a line whose beginning was not read yet.
        let (mut at, mut piece, mut rest, mut upto) = (end, PIECE, Vec::new(), None);
        while at > floor {
            if end - at >= MOST {
                self.cut = true;
                break;
            }
            let from = at.saturating_sub(piece).max(floor);
            let mut bytes = vec![0; (at - from) as usize];
            if file.read_exact_at(&mut bytes, from).is_err() {
                break;
            }
            bytes.append(&mut rest);
            if upto.is_none() {
                // What stands after the last line break is half a line: it is read when it is whole.
                let whole = memchr::memrchr(b'\n', &bytes).map(|last| last + 1);
                bytes.truncate(whole.unwrap_or(bytes.len()));
                upto = whole.map(|whole| from + whole as u64);
            }
            let begin = if from == floor { 0 } else { memchr::memchr(b'\n', &bytes).map_or(bytes.len(), |first| first + 1) };
            if upto.is_some() && !bytes[begin..].rsplit(|byte| *byte == b'\n').filter(|line| !line.is_empty()).all(|line| each(self, line)) {
                break;
            }
            bytes.truncate(begin);
            (rest, at, piece) = (bytes, from, (piece * 2).min(LONGEST_PIECE));
        }
        upto.unwrap_or(floor)
    }

    /// What one line of a log says, in its order.
    fn lines_of(&self, log: &LogRow, asks: &InLog, line: &Value, changed_at: u64) -> Vec<Line> {
        let Some(row) = asks.whose_is(line) else { return Vec::new() };
        let ms = ms_of_iso(&text_at(line, &log.at)).unwrap_or(changed_at);
        let entries = match dig(line, row.entries.as_ref().unwrap_or(&log.entries)) {
            Some(Value::Array(list)) => list.as_slice(),
            Some(one) => slice::from_ref(one),
            None => &[],
        };
        let mut lines = Vec::new();
        for entry in entries {
            let kind = text_at(entry, &log.kind);
            match log.entry(&kind) {
                Entry::Think => {}
                Entry::Step => {
                    let entry = log.opened(entry);
                    let step = log.step_of(&entry);
                    let tool = if step.tool.is_empty() { kind } else { step.tool };
                    let what = [step.about, step.command, step.file].into_iter().chain(asks.did.iter().map(|path| text_at(&entry, path))).find(|text| !text.is_empty()).unwrap_or_default();
                    lines.extend(self.said(ms, "did", &collapse_ws(&format!("{tool} {what}")), None));
                    let wrote = asks.wrote.iter().map(|row| (row, text_at(&entry, &row.at))).find(|(row, text)| !text.is_empty() && row.is.0.is_match(text));
                    lines.extend(wrote.and_then(|(_, text)| self.said(ms, "wrote", &text, None)));
                }
                Entry::Done => lines.extend(dig(entry, &asks.saw).and_then(|saw| self.said(ms, "saw", &words_of(saw), None))),
                Entry::Answer | Entry::Other => {
                    let text = if entry.is_string() { words_of(entry) } else { asks.text.iter().filter_map(|path| dig(entry, path)).map(words_of).find(|text| !text.is_empty()).unwrap_or_default() };
                    lines.extend(self.said(ms, &row.whose, &text, row.letters));
                }
            }
        }
        lines
    }
}

/// The words of a text, or of a list of texts and parts that have one.
fn words_of(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Array(list) => list.iter().map(words_of).filter(|text| !text.is_empty()).collect::<Vec<_>>().join("\n"),
        part => text_at(part, "text"),
    }
}

fn clip(text: &str, limit: usize) -> String {
    let short = slice_chars(text, limit);
    if short.len() == text.len() { short.into() } else { format!("{}…", slice_chars(text, limit.saturating_sub(1))) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::fs;
    use std::io::Write;

    const CLAUDE: &str = "11111111-aaaa";
    const CODEX: &str = "01a2abf4-e3c3-7043-b934-69dfea95a8e8";
    const FROM_AN_AI: &str = "[T3 Code: the agent in T3 thread \"a [b] c\" sent this message, not the user.]\n\nLook at the door.";

    fn home() -> (tempfile::TempDir, DoingRequest) {
        let home = tempfile::tempdir().unwrap();
        let req = DoingRequest { home: Some(home.path().to_string_lossy().into()), ..DoingRequest::default() };
        (home, req)
    }

    fn claude_log(home: &Path) -> PathBuf {
        let folder = home.join(".claude/projects/p");
        fs::create_dir_all(&folder).unwrap();
        folder.join(format!("{CLAUDE}.jsonl"))
    }

    fn write(file: &Path, lines: &[Value]) {
        fs::write(file, lines.iter().map(|line| format!("{line}\n")).collect::<String>()).unwrap();
    }

    fn append(file: &Path, text: &str) {
        fs::File::options().append(true).open(file).unwrap().write_all(text.as_bytes()).unwrap();
    }

    fn said(kind: &str, content: Value) -> Value {
        json!({ "type": kind, "timestamp": "2026-12-28T10:00:00.000Z", "message": { "content": content } })
    }

    fn with(mut line: Value, more: Value) -> Value {
        line.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        line
    }

    fn told(record: &Record) -> Vec<(&str, &str)> {
        record.lines.iter().map(|line| (line.whose.as_str(), line.text.as_str())).collect()
    }

    #[test]
    fn where_it_works_what_it_may_do_and_which_model_it_has() {
        let (home, req) = home();
        let at = |folder: &str, line: Value| with(line, json!({ "cwd": folder }));
        let by = |model: &str| with(said("assistant", json!([{ "type": "text", "text": "Yes." }])), json!({ "message": { "model": model, "content": [{ "type": "text", "text": "Yes." }] } }));
        write(&claude_log(home.path()), &[
            at("/a", with(said("user", json!("Paint it")), json!({ "permissionMode": "acceptEdits" }))),
            at("/b", by("claude-opus-5-6")),
            at("/b", by("<synthetic>")),
            with(at("/helper", by("claude-haiku-5-5")), json!({ "isSidechain": true })),
        ]);
        let keeps = record(&req, CLAUDE, 9_000, None).unwrap().keeps;
        let of = |name: &str| keeps.get(name).map(String::as_str);
        assert_eq!((of("folder"), of("rights"), of("model")), (Some("/b"), Some("acceptEdits"), Some("claude-opus-5-6")));
    }

    #[test]
    fn whose_each_line_is_in_claude_code() {
        let (home, req) = home();
        let queued = |more: Value| json!({ "type": "attachment", "timestamp": "2026-12-28T10:00:00.000Z", "attachment": with(json!({ "type": "queued_command", "commandMode": "prompt" }), more) });
        write(&claude_log(home.path()), &[
            with(said("user", json!("What came before.")), json!({ "isCompactSummary": true })),
            said("user", json!("Paint it <system-reminder>be quick</system-reminder>blue")),
            said("user", json!("<system-reminder>only a program</system-reminder>")),
            said("user", json!(FROM_AN_AI)),
            with(said("user", json!("Another session asks.")), json!({ "isMeta": true, "origin": { "kind": "peer" } })),
            with(said("user", json!("a program's note")), json!({ "isMeta": true })),
            with(said("assistant", json!([{ "type": "text", "text": "a helper's words" }])), json!({ "isSidechain": true })),
            said("user", json!("<task-notification>it ended</task-notification>")),
            said("user", json!("<command-message>x</command-message><command-name>/paint</command-name> <command-args>the wall</command-args>")),
            said("assistant", json!([{ "type": "thinking", "thinking": "hm" }])),
            said("assistant", json!([{ "type": "text", "text": "I begin." }, { "type": "tool_use", "id": "t1", "name": "Write", "input": { "file_path": "/a/wall.txt", "content": "blue" } }])),
            said("user", json!([{ "type": "tool_result", "tool_use_id": "t1", "content": [{ "type": "text", "text": "written" }, { "type": "image", "source": {} }] }])),
            said("assistant", json!([{ "type": "tool_use", "id": "t2", "name": "Bash", "input": { "command": "ls", "description": "Look\naround" } }])),
            queued(json!({ "prompt": "Faster!" })),
            queued(json!({ "prompt": "not mine", "isMeta": true })),
            queued(json!({ "prompt": "A peer.", "isMeta": true, "origin": { "kind": "peer" } })),
            json!({ "type": "system", "content": "nothing" }),
        ]);
        let record = record(&req, CLAUDE, 9_000, None).unwrap();
        assert_eq!(told(&record), [
            ("ai", "What came before."),
            ("person", "Paint it blue"),
            ("other", FROM_AN_AI),
            ("other", "Another session asks."),
            ("saw", "<task-notification>it ended</task-notification>"),
            ("person", "/paint   the wall"),
            ("ai", "I begin."),
            ("did", "Write /a/wall.txt"),
            ("wrote", "blue"),
            ("saw", "written"),
            ("did", "Bash Look around"),
            ("person", "Faster!"),
            ("other", "A peer."),
        ]);
        assert_eq!((record.lines[0].ms, record.cut, record.anew), (1_798_452_000_000, false, true));
    }

    #[test]
    fn whose_each_line_is_in_codex() {
        let (home, req) = home();
        let folder = home.path().join(".codex/sessions/2026/12/28");
        fs::create_dir_all(&folder).unwrap();
        let line = |kind: &str, payload: Value| json!({ "type": kind, "timestamp": "2026-12-28T10:00:00.000Z", "payload": payload });
        let message = |role: &str, text: &str| line("response_item", json!({ "type": "message", "role": role, "content": [{ "type": "input_text", "text": text }] }));
        write(&folder.join(format!("rollout-2026-12-28T10-00-00-{CODEX}.jsonl")), &[
            line("session_meta", json!({ "id": CODEX })),
            message("developer", "rules"),
            message("user", "# AGENTS.md instructions for /a\n<INSTRUCTIONS>\nrules\n</INSTRUCTIONS>"),
            message("user", "<environment_context>here</environment_context>"),
            message("user", "<hook_prompt id=\"1\">go on</hook_prompt>"),
            message("user", "Paint it blue"),
            line("event_msg", json!({ "type": "user_message", "message": "Paint it blue" })),
            message("user", FROM_AN_AI),
            line("response_item", json!({ "type": "reasoning", "summary": [{ "type": "summary_text", "text": "hm" }] })),
            line("response_item", json!({ "type": "function_call", "name": "shell", "call_id": "1", "arguments": "{\"cmd\":\"ls /a\"}" })),
            line("response_item", json!({ "type": "function_call_output", "call_id": "1", "output": "wall.txt" })),
            line("response_item", json!({ "type": "custom_tool_call", "name": "apply_patch", "call_id": "2", "input": "*** Begin Patch\n+blue" })),
            line("response_item", json!({ "type": "custom_tool_call_output", "call_id": "2", "output": [{ "type": "input_text", "text": "done" }] })),
            line("response_item", json!({ "type": "agent_message", "author": "/root", "recipient": "/root/a", "content": [{ "type": "input_text", "text": "Help me." }, { "type": "encrypted_content", "encrypted_content": "x" }] })),
            line("event_msg", json!({ "type": "agent_message", "message": "It is blue." })),
            message("assistant", "It is blue."),
            line("compacted", json!({ "message": "So far: blue." })),
        ]);
        assert_eq!(told(&record(&req, CODEX, 9_000, None).unwrap()), [
            ("person", "Paint it blue"),
            ("other", FROM_AN_AI),
            ("did", "shell ls /a"),
            ("saw", "wall.txt"),
            ("did", "apply_patch *** Begin Patch +blue"),
            ("wrote", "*** Begin Patch\n+blue"),
            ("saw", "done"),
            ("other", "Help me."),
            ("ai", "It is blue."),
            ("ai", "So far: blue."),
        ]);
    }

    fn t3(home: &Path, sql: &str) {
        let folder = home.join(".t3/userdata");
        fs::create_dir_all(&folder).unwrap();
        store::make(&folder.join("statev2.sqlite"), sql);
    }

    const TABLES: &str = "CREATE TABLE orchestration_v2_projection_threads(thread_id, deleted_at, default_provider);
        CREATE TABLE orchestration_v2_projection_provider_threads(thread_id, last_run_ordinal, payload_json, provider);
        CREATE TABLE orchestration_v2_projection_messages(message_id, thread_id, role, streaming, created_at, updated_at, payload_json);";

    fn thread(id: &str, session: &str) -> String {
        format!("INSERT INTO orchestration_v2_projection_threads VALUES ('{id}', NULL, 'antigravity');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES ('{id}', 1, '{{\"nativeThreadRef\":{{\"nativeId\":\"{session}\"}}}}', 'antigravity');")
    }

    fn message(id: &str, thread: &str, role: &str, by: &str, streaming: u8, second: u8, text: &str) -> String {
        format!("INSERT INTO orchestration_v2_projection_messages VALUES ('{id}', '{thread}', '{role}', {streaming}, '2026-12-28T10:00:{second:02}.000Z', '2026-12-28T10:00:{second:02}.000Z', '{}');", json!({ "createdBy": by, "text": text }))
    }

    #[test]
    fn a_t3_thread_is_read_from_the_log_behind_it() {
        let (home, req) = home();
        t3(home.path(), &[TABLES, &thread("t-1", CLAUDE), &message("m1", "t-1", "user", "user", 0, 1, "out of the store")].concat());
        write(&claude_log(home.path()), &[said("user", json!("out of the log"))]);
        let first = record(&req, "t-1", 9_000, None).unwrap();
        assert_eq!(told(&first), [("person", "out of the log")]);
        assert_eq!((first.program.as_str(), first.session.as_deref()), ("claude-code", Some(CLAUDE)));
        assert_eq!(record(&req, CLAUDE, 9_000, None).unwrap(), first, "by its session too");
        // The program behind it began a new session: the old mark says nothing about that log.
        t3(home.path(), "UPDATE orchestration_v2_projection_provider_threads SET payload_json = '{\"nativeThreadRef\":{\"nativeId\":\"22222222-bbbb\"}}'");
        write(&claude_log(home.path()).with_file_name("22222222-bbbb.jsonl"), &[said("user", json!("a new one"))]);
        let next = record(&req, "t-1", 9_000, Some(&first.mark)).unwrap();
        assert_eq!((told(&next), next.anew), (vec![("person", "a new one")], true));
    }

    #[test]
    fn a_t3_thread_with_no_log_is_read_from_t3() {
        let (home, req) = home();
        t3(home.path(), &[
            TABLES,
            &thread("t-1", "no-log-here"),
            &message("m1", "t-1", "user", "user", 0, 1, "Paint it blue"),
            &message("m2", "t-1", "assistant", "agent", 0, 2, "It is blue."),
            &message("m3", "t-1", "user", "agent", 0, 3, "Another AI asks."),
            &message("m4", "t-1", "assistant", "agent", 1, 4, "I am still wri"),
            &message("m5", "t-1", "user", "user", 0, 5, "And the door"),
            &message("m6", "t-2", "user", "user", 0, 6, "another thread"),
        ].concat());
        let first = record(&req, "t-1", 9_000, None).unwrap();
        assert_eq!(told(&first), [("person", "Paint it blue"), ("ai", "It is blue."), ("other", "Another AI asks."), ("person", "And the door")]);
        assert_eq!((first.cut, first.anew, first.program.as_str(), first.session.as_deref()), (false, true, "antigravity", Some("no-log-here")));
        let nothing = record(&req, "t-1", 9_000, Some(&first.mark)).unwrap();
        assert_eq!((nothing.lines.len(), nothing.anew, &nothing.mark), (0, false, &first.mark));
        // Its answer began before the last question and is whole only now.
        t3(home.path(), "UPDATE orchestration_v2_projection_messages SET streaming = 0, updated_at = '2026-12-28T10:00:09.000Z' WHERE message_id = 'm4'");
        assert_eq!(told(&record(&req, "t-1", 9_000, Some(&first.mark)).unwrap()), [("ai", "I am still wri")]);
        let few = record(&req, "t-1", 30, None).unwrap();
        assert_eq!((told(&few), few.cut), (vec![("ai", "I am still wri"), ("person", "And the door")], true));
    }

    /// Nothing but messages: its program never told its own session. And one the person threw away.
    #[test]
    fn a_t3_thread_needs_no_session() {
        let (home, req) = home();
        t3(home.path(), &[TABLES, "INSERT INTO orchestration_v2_projection_threads VALUES ('t-1', NULL, 'codex'), ('t-2', '2026', 'codex');", &message("m1", "t-1", "user", "user", 0, 1, "Hello"), &message("m2", "t-2", "user", "user", 0, 1, "Hello")].concat());
        let found = record(&req, "t-1", 9_000, None).unwrap();
        assert_eq!((told(&found), found.program.as_str(), &found.session), (vec![("person", "Hello")], "codex", &None));
        assert_eq!(record(&req, "t-2", 9_000, None), None);
    }

    #[test]
    fn each_kind_has_its_limit_and_the_newest_lines_count_most() {
        let (home, req) = home();
        let long = "é".repeat(20_000);
        write(&claude_log(home.path()), &[
            with(said("user", json!(long)), json!({ "isCompactSummary": true })),
            said("user", json!(long)),
            said("assistant", json!([{ "type": "tool_use", "id": "t1", "name": "Write", "input": { "file_path": long, "content": long } }])),
            said("user", json!([{ "type": "tool_result", "tool_use_id": "t1", "content": long }])),
        ]);
        let of = |letters: usize| {
            let record = record(&req, CLAUDE, letters, None).unwrap();
            (record.lines.iter().map(|line| line.text.chars().count()).collect::<Vec<_>>(), record.cut)
        };
        assert_eq!(of(99_999), (vec![12_000, 2_500, 160, 2_500, 1_200], false));
        assert_eq!(of(18_360), (vec![12_000, 2_500, 160, 2_500, 1_200], false));
        assert_eq!(of(18_359), (vec![2_500, 160, 2_500, 1_200], true));
        assert_eq!(of(3_700), (vec![2_500, 1_200], true));
        assert_eq!(of(100), (vec![100], true), "the newest line is never missing");
        assert_eq!(of(0), (vec![], true));
    }

    #[test]
    fn a_mark_brings_only_what_is_new() {
        let (home, req) = home();
        let file = claude_log(home.path());
        let line = |n: usize| said("user", json!(format!("line {n} {}", "x".repeat(n % 7 * 9_000)))).to_string();
        fs::write(&file, (0..60).map(|n| line(n) + "\n").collect::<String>()).unwrap();
        let first = record(&req, CLAUDE, usize::MAX, None).unwrap();
        assert_eq!(first.lines.len(), 60, "over more than one piece of the file");
        assert!(first.lines.iter().enumerate().all(|(n, one)| one.text.starts_with(&format!("line {n}"))));
        let next = |mark: &str| record(&req, CLAUDE, usize::MAX, Some(mark)).unwrap();
        assert_eq!(next(&first.mark), Record { lines: vec![], cut: false, anew: false, ..first.clone() });

        // Half a line is told when it is whole, and once.
        let (half, rest) = (line(60)[..40].to_string(), line(60)[40..].to_string());
        append(&file, &half);
        assert_eq!(next(&first.mark), next(&next(&first.mark).mark));
        assert_eq!(next(&first.mark).lines.len(), 0);
        append(&file, &format!("{rest}\n{}\n", line(70)));
        let grown = next(&first.mark);
        assert_eq!((told(&grown), grown.anew), (vec![("person", grown.lines[0].text.as_str()), ("person", "line 70")], false));
        assert!(grown.lines[0].text.starts_with("line 60"));

        // The same log written anew and shorter, and another file in its place.
        fs::write(&file, line(1) + "\n").unwrap();
        let shorter = next(&grown.mark);
        assert_eq!((shorter.lines.len(), shorter.anew), (1, true));
        let other = file.with_extension("new");
        fs::write(&other, (0..9).map(|n| line(n) + "\n").collect::<String>()).unwrap();
        fs::rename(&other, &file).unwrap();
        assert_eq!((next(&shorter.mark).lines.len(), next(&shorter.mark).anew), (9, true));
        for wrong in ["", "|", "nonsense", "11111111-aaaa|x|y"] {
            assert_eq!(next(wrong).lines.len(), 9, "{wrong}");
        }
    }

    #[test]
    fn a_broken_line_is_passed_over_and_a_record_that_is_gone_gives_nothing() {
        let (home, req) = home();
        let file = claude_log(home.path());
        assert_eq!(record(&req, CLAUDE, 9_000, None), None);
        let good = |text: &str| said("user", json!(text)).to_string().into_bytes();
        fs::write(&file, [b"\xff\xfe\x00\n".to_vec(), good("one"), b"\n\n{\"type\":\"user\"\n[]\n7\n".to_vec(), good("two"), b"\n".to_vec()].concat()).unwrap();
        assert_eq!(told(&record(&req, CLAUDE, 9_000, None).unwrap()), [("person", "one"), ("person", "two")]);
        fs::write(&file, "").unwrap();
        assert_eq!(record(&req, CLAUDE, 9_000, None).unwrap().lines, []);
        fs::remove_file(&file).unwrap();
        assert_eq!(record(&req, CLAUDE, 9_000, None), None);
        for id in ["", "*", "../p/11111111-aaaa", "' OR 1=1"] {
            assert_eq!(record(&req, id, 9_000, None), None, "{id}");
        }
    }
}
