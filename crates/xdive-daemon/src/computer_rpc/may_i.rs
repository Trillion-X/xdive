//! Claude Code asks before one tool call. Only the person's answer can let it through.
use super::{text, ComputerRpcHub};
use serde_json::{json, Map, Value};
use std::cell::Cell;
use std::path::Path;
use std::sync::LazyLock;
use std::time::Duration;

impl ComputerRpcHub {
    /// `early`: tells the app while it has no session yet, and whether anybody heard.
    pub(crate) fn may_i(&self, client: &str, name: &str, req: &Map<String, Value>, wait: Duration, early: &dyn Fn(Value) -> bool) -> Value {
        let deny = |message: &str| json!({ "behavior": "deny", "message": message });
        let (Some(tool), Some(input), Some(id)) = (text(req, "tool_name"), req.get("input").filter(|v| v.is_object()), text(req, "tool_use_id")) else {
            return deny("I need the tool's name, input and call ID to ask the person.");
        };
        let Some(question) = summary(tool, input) else {
            return deny("I can't show the person what this tool would do.");
        };
        let is_heard = Cell::new(true);
        let early = |say: Value| { is_heard.set(early(say)); is_heard.get() };
        match self.ask_the_person((client, Some(name)), id, &question, "standard", wait, Some(&early)) {
            Some(true) => json!({ "behavior": "allow", "updatedInput": input }),
            Some(false) => deny("They said no. Don't try it another way. Say what you can do without it, or ask them what they'd like instead."),
            None if !is_heard.get() => deny("xDive isn't open, so nobody can be asked. Say what you need for it, and that you can do it once xDive is open."),
            None => deny("Nobody answered. Tell them in one sentence what you need, and stop there."),
        }
    }
}

/// Longer than anybody reads before a yes. What is cut off is said.
const AT_MOST: usize = 4000;

/// The app puts the name and "wants to" in front. The line below shows what would actually run.
fn summary(tool: &str, input: &Value) -> Option<String> {
    static ROWS: LazyLock<Value> = LazyLock::new(|| serde_json::from_str(include_str!("../../read-data/may-i.json")).expect("valid may-i.json"));
    let row = &ROWS[tool];
    let field = row["show"].as_str().unwrap_or("");
    let mut detail = if field.is_empty() {
        if input.as_object()?.is_empty() { String::new() } else { input.to_string() }
    } else {
        input[field].as_str().filter(|s| !s.trim().is_empty())?.to_string()
    };
    let mut action = row["say"].as_str().map(String::from).unwrap_or_else(|| format!("use {tool}"));
    match field {
        "command" => {
            if let Some(words) = input["description"].as_str().map(str::trim).filter(|s| !s.is_empty()) {
                let mut letters = words.chars();
                action = letters.next().unwrap().to_lowercase().chain(letters).collect();
            }
        }
        "file_path" => {
            if let Ok(home) = std::env::var("HOME") {
                if let Some(rest) = detail.strip_prefix(&home).filter(|rest| rest.starts_with('/')) {
                    detail = format!("~{rest}");
                }
            }
            let path = Path::new(&detail);
            let file = path.file_name().and_then(|s| s.to_str()).unwrap_or(&detail);
            let folder = path.parent().and_then(Path::file_name).and_then(|s| s.to_str());
            let what = folder.map_or_else(|| file.to_string(), |folder| format!("{file} in {folder}"));
            action = action.replace("{}", &what);
        }
        "url" => {
            let address = detail.split_once("://").map_or(detail.as_str(), |(_, rest)| rest);
            let site = address.split(['/', '?', '#']).next().unwrap_or("").rsplit('@').next().unwrap_or("");
            action = action.replace("{}", site);
        }
        _ => {}
    }
    let mut words = action.split_whitespace().collect::<Vec<_>>().join(" ");
    if !words.ends_with(['.', '?', '!']) {
        words.push('.');
    }
    if !detail.is_empty() {
        words.push('\n');
        let mut letters = detail.chars();
        words.extend(letters.by_ref().take(AT_MOST));
        let more = letters.count();
        if more > 0 {
            words.push_str(&format!("... ({more} more characters)"));
        }
    }
    Some(words)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::thread;
    use std::time::Instant;

    fn app() -> (ComputerRpcHub, mpsc::Receiver<String>) {
        let hub = ComputerRpcHub::new();
        let (tell, told) = mpsc::channel();
        hub.attach_session_owned("person", true, tell);
        hub.sync_confirmations(false);
        (hub, told)
    }

    fn question(told: &mpsc::Receiver<String>) -> Value {
        loop {
            let line = told.recv_timeout(Duration::from_secs(2)).unwrap();
            let said: Value = serde_json::from_str(&line).unwrap();
            if said["type"] == "confirm.request" {
                return said["data"].clone();
            }
        }
    }

    fn ask(hub: &ComputerRpcHub, id: &str, tool: &str, input: &Value, wait: Duration) -> Value {
        let request = json!({ "tool_name": tool, "input": input, "tool_use_id": id });
        hub.may_i("mcp_juno", "Juno", request.as_object().unwrap(), wait, &|_| panic!("a session is open"))
    }

    #[test]
    fn the_person_reads_the_command_and_its_description_and_only_yes_keeps_the_input() {
        let (hub, told) = app();
        let input = json!({ "command": "ls ~/Downloads", "description": "List files in Downloads", "timeout": 9000 });
        for yes in [true, false] {
            thread::scope(|scope| {
                let reply = scope.spawn(|| ask(&hub, "list", "Bash", &input, Duration::from_secs(120)));
                let shown = question(&told);
                let id = shown["confirm_id"].as_str().unwrap();
                assert_eq!(shown, json!({ "confirm_id": id, "cmd_id": "list", "who": "Juno", "summary": "list files in Downloads.\nls ~/Downloads", "confirmation_tier": "standard", "countdown_s": 120.0, "stays": true }));
                assert!(hub.resolve_confirm_reply(id, yes));
                let expected = if yes { json!({ "behavior": "allow", "updatedInput": input }) } else {
                    json!({ "behavior": "deny", "message": "They said no. Don't try it another way. Say what you can do without it, or ask them what they'd like instead." })
                };
                assert_eq!(reply.join().unwrap(), expected);
            });
        }
    }

    #[test]
    fn the_question_names_the_file_and_folder_search_page_or_tool() {
        let (hub, told) = app();
        let file = json!({ "file_path": format!("{}/Downloads/notes.txt", std::env::var("HOME").unwrap()) });
        for (tool, input, expected) in [
            ("Read", file.clone(), "read notes.txt in Downloads.\n~/Downloads/notes.txt"),
            ("Write", file.clone(), "write to notes.txt in Downloads.\n~/Downloads/notes.txt"),
            ("Edit", file, "change notes.txt in Downloads.\n~/Downloads/notes.txt"),
            ("WebSearch", json!({ "query": "train times" }), "search the web.\ntrain times"),
            ("WebFetch", json!({ "url": "https://example.org/trains" }), "read a page on example.org.\nhttps://example.org/trains"),
            ("NewTool", json!({}), "use NewTool."),
            ("Bash", json!({ "command": "pwd" }), "run a command.\npwd"),
            ("Bash", json!({ "description": "List files.", "command": "mv a b" }), "list files.\nmv a b"),
        ] {
            thread::scope(|scope| {
                let reply = scope.spawn(|| ask(&hub, "1", tool, &input, Duration::from_secs(3)));
                let shown = question(&told);
                hub.resolve_confirm_reply(shown["confirm_id"].as_str().unwrap(), false);
                assert_eq!(shown["summary"], expected);
                assert_eq!(reply.join().unwrap()["behavior"], "deny");
            });
        }
    }

    #[test]
    fn a_description_alone_or_an_answer_from_the_ai_never_allows_a_call() {
        let (hub, told) = app();
        let input = json!({ "description": "List files", "approved": true });
        assert_eq!(ask(&hub, "1", "Bash", &input, Duration::ZERO)["behavior"], "deny");
        assert!(told.try_recv().is_err());
    }

    #[test]
    fn a_long_command_says_where_it_was_cut_and_silence_means_no() {
        let (hub, told) = app();
        let input = json!({ "command": "é".repeat(AT_MOST + 7), "description": "Run this" });
        let start = Instant::now();
        let wait = Duration::from_millis(50);
        let reply = ask(&hub, "1", "Bash", &input, wait);
        assert!(start.elapsed() >= wait);
        assert_eq!(question(&told)["summary"], format!("run this.\n{}... (7 more characters)", "é".repeat(AT_MOST)));
        assert_eq!(reply, json!({ "behavior": "deny", "message": "Nobody answered. Tell them in one sentence what you need, and stop there." }));
    }

    #[test]
    fn what_was_asked_before_there_was_a_session_still_stands_once_there_is_one() {
        let hub = ComputerRpcHub::new();
        let (early, asked) = mpsc::channel::<String>();
        let request = json!({ "tool_name": "WebSearch", "input": { "query": "train times" }, "tool_use_id": "1" });
        thread::scope(|scope| {
            let answer = scope.spawn(|| hub.may_i("mcp_juno", "Juno", request.as_object().unwrap(), Duration::from_secs(20), &|say| early.send(say.to_string()).is_ok()));
            let one = question(&asked);
            let (tell, _told) = mpsc::channel();
            hub.attach_session_owned("person", true, tell);
            thread::sleep(Duration::from_millis(50));
            assert!(hub.resolve_confirm_reply(one["confirm_id"].as_str().unwrap(), true), "it is still open");
            assert_eq!(answer.join().unwrap()["behavior"], "allow");
        });
    }

    #[test]
    fn the_second_question_gets_its_whole_time_after_the_first() {
        let (hub, told) = app();
        thread::scope(|scope| {
            let first = scope.spawn(|| ask(&hub, "1", "First", &json!({}), Duration::from_secs(3)));
            let one = question(&told);
            let second = scope.spawn(|| ask(&hub, "2", "Second", &json!({}), Duration::from_millis(150)));
            assert!(told.recv_timeout(Duration::from_millis(200)).is_err());
            hub.resolve_confirm_reply(one["confirm_id"].as_str().unwrap(), true);
            let two = question(&told);
            assert_eq!(two["cmd_id"], "2");
            assert!(!hub.resolve_confirm_reply(one["confirm_id"].as_str().unwrap(), false));
            hub.resolve_confirm_reply(two["confirm_id"].as_str().unwrap(), true);
            for reply in [first, second] {
                assert_eq!(reply.join().unwrap()["behavior"], "allow");
            }
        });
    }
}
