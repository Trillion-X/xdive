//! xDive's tools from a shell: `xdive-service say "Hi" --wait_s 60`, and `xdive-service tools` for all of them.
//!
//! A chat gets its tools when it starts (`mcp_stdio.rs`). One that runs already can use them at once with a command: the same
//! rows, the same connection and the same rules of the person. What is connected is the AI's own program, not the command that
//! ends right away, so the AI is the same one with every command, and later with the tools.

use crate::mcp_stdio::{dispatch_tool_call, manifest, tools_for, ServiceToolEntry, McpSessionContext, McpStdioConfig};
use crate::mcp_ops::unwrap_control_response;
use crate::voice::session_ws::realtime::ws_client::base64_decode;
use serde_json::{json, Map, Value};
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;

const ALL: &str = "tools";

/// A tool by its name, with or without the "xdive_" in front.
fn tool(name: &str) -> Option<&'static ServiceToolEntry> {
    tools_for(false).find(|tool| tool.id == name || short(tool) == name)
}

fn short(tool: &ServiceToolEntry) -> &str {
    tool.id.strip_prefix("xdive_").unwrap_or(&tool.id)
}

pub fn knows(command: &str) -> bool {
    command == ALL || tool(command).is_some()
}

/// Does what the words after the program's name say. The answer is the program's exit code.
pub fn run(words: &[String]) -> i32 {
    match did(words) {
        Ok(said) => {
            let _ = writeln!(std::io::stdout(), "{said}"); // whoever reads may have enough
            0
        }
        Err(why) => {
            eprintln!("{why}");
            1
        }
    }
}

fn did(words: &[String]) -> Result<String, String> {
    let (command, words) = words.split_first().map_or((ALL, words), |(command, words)| (command.as_str(), words));
    let Some(tool) = tool(command) else { return Ok(all()) };
    if words.iter().any(|word| word == "--help" || word == "-h") {
        return Ok(help(tool));
    }
    let ask = asked(tool, words)?;
    let ctx = McpSessionContext::new(McpStdioConfig::of_the_ai_around());
    ctx.called.store(true, Ordering::Release);
    // It is here for as long as this is open.
    let here = ctx.come()?;
    let mut answer = String::new();
    let _ = BufReader::new(&here).read_line(&mut answer);
    unwrap_control_response(&answer, false)?;

    let answer = dispatch_tool_call(&ctx, &tool.id, &ask);
    let mut pictures = Pictures::of(&ctx.config.client_id);
    let parts = answer["content"].as_array().into_iter().flatten();
    let mut said: Vec<String> = parts.map(|part| part["text"].as_str().map_or_else(|| pictures.keep(part), |text| Ok(text.to_string()))).collect::<Result<_, _>>()?;
    if answer["isError"] == true {
        return Err(said.join("\n"));
    }
    said.extend(tool.by_hand.as_ref().map(|then| then.replace("{xdive}", &program())));
    Ok(said.join("\n"))
}

/// This program, as the AI calls it.
pub(crate) fn program() -> String {
    let path = std::env::current_exe().map_or_else(|_| "xdive-service".to_string(), |path| path.display().to_string());
    if path.contains(' ') { format!("\"{path}\"") } else { path }
}

// MARK: What it asks for

fn takes(field: &Value, kind: &str) -> bool {
    let is = |field: &Value| field["type"] == kind || field["type"].as_array().is_some_and(|kinds| kinds.iter().any(|one| one == kind));
    is(field) || field["anyOf"].as_array().is_some_and(|kinds| kinds.iter().any(is))
}

/// A word as the field takes it: `true`, `12` and `["a"]` are what they look like only where that is asked for.
fn value(field: &Value, word: &str) -> Value {
    let kind = |read: &Value| match read {
        Value::Null => Some("null"),
        Value::Bool(_) => Some("boolean"),
        Value::Number(_) if takes(field, "integer") => Some("integer"),
        Value::Number(_) => Some("number"),
        Value::Array(_) => Some("array"),
        Value::Object(_) => Some("object"),
        _ => None,
    };
    let is_anything = field["type"].is_null() && field["anyOf"].is_null();
    let read = serde_json::from_str::<Value>(word).ok().filter(|read| is_anything || kind(read).is_some_and(|kind| takes(field, kind)));
    read.unwrap_or_else(|| json!(word))
}

/// `--at "Send" --text "Here"`, or one JSON object. A word without a name is what the tool can't do without: `say "Hi"`.
fn asked(tool: &ServiceToolEntry, words: &[String]) -> Result<Map<String, Value>, String> {
    if let [Ok(Value::Object(ask))] = words.iter().map(|word| serde_json::from_str(word)).collect::<Vec<_>>().as_slice() {
        return Ok(ask.clone());
    }
    let no = |why: String| format!("{why}\n\n{}", help(tool));
    let mut ask = Map::new();
    let mut plain: Vec<&str> = Vec::new();
    let mut words = words.iter().map(String::as_str).peekable();
    while let Some(word) = words.next() {
        let Some(name) = word.strip_prefix("--").filter(|name| !name.is_empty()) else {
            plain.push(word);
            continue;
        };
        let (name, given) = name.split_once('=').map_or((name, None), |(name, given)| (name, Some(given)));
        let name = name.replace('-', "_");
        let field = &tool.input_schema["properties"][&name];
        if field.is_null() {
            return Err(no(format!("{} has no --{name}.", short(tool))));
        }
        // `--keep` alone says yes. What else it takes comes after it.
        let is_switch = takes(field, "boolean");
        let next = |next: &&str| if takes(field, "string") || !is_switch { !next.starts_with("--") } else { matches!(*next, "true" | "false") };
        let given = given.or_else(|| words.next_if(next));
        let given = match given {
            Some(given) => value(field, given),
            None if is_switch => json!(true),
            None => return Err(no(format!("Nothing comes after --{name}."))),
        };
        if given.is_string() && !takes(field, "string") && !field["type"].is_null() && !takes(field, "array") {
            return Err(no(format!("--{name} takes a {}.", field["type"].as_str().unwrap_or("value"))));
        }
        put(&mut ask, &name, field, given);
    }
    if plain.is_empty() {
        return Ok(ask);
    }
    let needed: Vec<&str> = tool.input_schema["required"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
    let [name] = needed.as_slice() else {
        return Err(no(format!("Say what \"{}\" is for: put its name in front, like --{} \"{}\".", plain[0], first_field(tool), plain[0])));
    };
    let field = &tool.input_schema["properties"][name];
    if takes(field, "array") {
        plain.iter().for_each(|word| put(&mut ask, name, field, value(field, word)));
    } else {
        ask.insert(name.to_string(), json!(plain.join(" ")));
    }
    Ok(ask)
}

/// Given twice, it is a list, where the field takes one.
fn put(ask: &mut Map<String, Value>, name: &str, field: &Value, given: Value) {
    let given = if takes(field, "array") && !takes(field, "string") && !given.is_array() { json!([given]) } else { given };
    match (ask.get_mut(name), given) {
        (Some(Value::Array(all)), Value::Array(more)) => all.extend(more),
        (Some(Value::Array(all)), one) => all.push(one),
        (Some(before), one) if takes(field, "array") => *before = json!([before.take(), one]),
        (_, one) => {
            ask.insert(name.to_string(), one);
        }
    }
}

// MARK: What it is told

fn first_field(tool: &ServiceToolEntry) -> &str {
    tool.input_schema["properties"].as_object().and_then(|fields| fields.keys().next()).map_or("name", String::as_str)
}

fn help(tool: &ServiceToolEntry) -> String {
    let needs = tool.input_schema["required"].as_array().into_iter().flatten().filter_map(Value::as_str);
    let needs: String = needs.map(|name| format!(" --{name} …")).collect();
    let fields = tool.input_schema["properties"].as_object().into_iter().flatten();
    let fields: String = fields.map(|(name, field)| format!("\n  --{name}: {}", field["description"].as_str().unwrap_or(""))).collect();
    format!("{} {}{needs}\n{}{fields}", program(), short(tool), tool.description)
}

fn all() -> String {
    let first = |words: &'static str| words.split_inclusive(". ").next().unwrap_or(words).trim_end();
    let mut tools: Vec<String> = tools_for(false).map(|tool| format!("  {}: {}", short(tool), first(&tool.description))).collect();
    tools.sort();
    let how = format!("Each tool is a command here: {0} say \"Hi\". What xdive_say is called there, is say here. {0} say --help tells more about it.", program());
    format!("{}\n\n{how}\n\n{}", manifest().instructions.join("\n\n"), tools.join("\n"))
}

// MARK: Pictures

/// A shell shows no pictures, so they are files that only this person can read. The next ones take their place.
struct Pictures {
    folder: PathBuf,
    count: usize,
}

impl Pictures {
    fn of(client: &str) -> Self {
        Self { folder: std::env::temp_dir().join(format!("xdive-seen-{}", client.rsplit('_').next().unwrap_or(""))), count: 0 }
    }

    fn keep(&mut self, part: &Value) -> Result<String, String> {
        let no = |why: String| format!("The picture could not be kept: {why}");
        if self.count == 0 {
            let _ = fs::remove_dir_all(&self.folder);
            fs::DirBuilder::new().mode(0o700).create(&self.folder).map_err(|why| no(why.to_string()))?;
        }
        self.count += 1;
        let kind = part["mimeType"].as_str().and_then(|kind| kind.strip_prefix("image/")).unwrap_or("jpeg");
        let path = self.folder.join(format!("{}.{kind}", self.count));
        let bytes = base64_decode(part["data"].as_str().unwrap_or("")).map_err(no)?;
        write(&path, &bytes).map_err(|why| no(why.to_string()))?;
        Ok(format!("The picture is in {}. The next time you look, the new one takes its place.", path.display()))
    }
}

fn write(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(path)?.write_all(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(command: &str, words: &[&str]) -> Result<Value, String> {
        let words: Vec<String> = words.iter().map(|word| word.to_string()).collect();
        asked(tool(command).unwrap(), &words).map(Value::Object)
    }

    #[test]
    fn every_tool_except_the_permission_prompt_is_a_command() {
        assert!(!knows("may_i") && !all().contains("  may_i:"));
        for tool in tools_for(false) {
            assert!(knows(&tool.id) && knows(short(tool)), "{}", tool.id);
            assert!(help(tool).contains(&tool.description), "{}", tool.id);
            assert!(all().contains(&format!("  {}: ", short(tool))), "{}", tool.id);
        }
        assert!(knows("tools"));
        // What the program does besides that stays what it is.
        for other in ["mcp", "serve", "bootstrap", "speech-model", "--port", "--version", ""] {
            assert!(!knows(other), "{other}");
        }
    }

    #[test]
    fn the_words_become_what_the_tool_takes() {
        assert_eq!(read("say", &["Hi there"]).unwrap(), json!({ "text": "Hi there" }));
        assert_eq!(read("say", &["Hi", "there", "--wait-s", "60"]).unwrap(), json!({ "text": "Hi there", "wait_s": 60 }));
        assert_eq!(read("xdive_say", &["--text=Hi = hello"]).unwrap(), json!({ "text": "Hi = hello" }));
        assert_eq!(read("act", &["click \"Send\"", "press cmd+s"]).unwrap(), json!({ "lines": ["click \"Send\"", "press cmd+s"] }));
        assert_eq!(read("mark", &["--at", "Send", "--keep", "--text", "12"]).unwrap(), json!({ "at": "Send", "keep": true, "text": "12" }));
        assert_eq!(read("mark", &["--at", "Send", "--at", "Cancel", "--keep", "false"]).unwrap(), json!({ "at": ["Send", "Cancel"], "keep": false }));
        assert_eq!(read("mark", &["--clear"]).unwrap(), json!({ "clear": true }));
        assert_eq!(read("mark", &["--clear", "m3"]).unwrap(), json!({ "clear": "m3" }));
        assert_eq!(read("observe", &["--box", "[50, 0, 50, 100]", "--settled"]).unwrap(), json!({ "box": [50, 0, 50, 100], "settled": true }));
        assert_eq!(read("cursor", &["--who", "Juno", "--parts", "face", "--parts", "name"]).unwrap(), json!({ "who": "Juno", "parts": ["face", "name"] }));
        assert_eq!(read("decisions", &["{\"title\": \"Now?\", \"choices\": [\"Yes\", \"No\"]}"]).unwrap(), json!({ "title": "Now?", "choices": ["Yes", "No"] }));
        assert_eq!(read("actors", &[]).unwrap(), json!({}));
        assert_eq!(read("voice__list_stack", &[]).unwrap(), json!({}));
        let add_maker = read("voice__register_engine", &["--kind", "maker", "--id", "box", "--base_url", "https://10.0.0.4/v1"]).unwrap();
        assert_eq!(add_maker, json!({ "kind": "maker", "id": "box", "base_url": "https://10.0.0.4/v1" }));
        let remove_maker = read("voice__register_engine", &["--kind", "maker", "--id", "box", "--remove"]).unwrap();
        assert_eq!(remove_maker, json!({ "kind": "maker", "id": "box", "remove": true }));
        let add_live = read("voice__register_engine", &["--kind", "voice_engine", "--id", "live-box", "--base_url", "wss://10.0.0.4/live", "--wire_dialect", "openai_realtime_ws", "--select"]).unwrap();
        assert_eq!(add_live, json!({ "kind": "voice_engine", "id": "live-box", "base_url": "wss://10.0.0.4/live", "wire_dialect": "openai_realtime_ws", "select": true }));
        let clear_think = read("voice__configure_stack", &["--thinks_with", "null"]).unwrap();
        assert_eq!(clear_think, json!({ "thinks_with": null }));

        // The parsed CLI commands actually register, select and remove through VoiceRuntime.
        let dir = std::env::temp_dir().join(format!("xdive-by-hand-voice-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let echo = std::sync::Arc::new(crate::voice::own_voice_echo::TtsEchoTracker::from_roots(std::slice::from_ref(&dir)));
        let rt = crate::voice::VoiceRuntime::new_with_config_path(vec![dir.clone()], echo, dir.join("voice-config.json"));
        rt.register_custom_voice_engine(add_maker.as_object().unwrap(), Some("Emma")).unwrap();
        let live_status = rt.register_custom_voice_engine(add_live.as_object().unwrap(), Some("Emma")).unwrap();
        assert_eq!(live_status["active"]["voice_engine_id"], "live-box");
        let removed_status = rt.register_custom_voice_engine(remove_maker.as_object().unwrap(), Some("Emma")).unwrap();
        assert!(removed_status["changed_by_other"]["details"].to_string().contains("box"));
        rt.configure_voice_stack(clear_think.as_object().unwrap(), None).unwrap();
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn what_it_does_not_understand_is_said_with_what_there_is() {
        let why = |command, words: &[&str]| read(command, words).unwrap_err();
        assert!(why("say", &["Hi", "--loud"]).starts_with("say has no --loud.\n\n") && why("say", &["Hi", "--loud"]).contains("\n  --text: "));
        assert!(why("say", &["Hi", "--wait_s", "soon"]).starts_with("--wait_s takes a number."));
        assert!(why("say", &["--text"]).starts_with("Nothing comes after --text."));
        assert!(why("mark", &["Send"]).starts_with("Say what \"Send\" is for: put its name in front, like --at \"Send\"."), "{}", why("mark", &["Send"]));
    }

    #[test]
    fn a_picture_is_a_file_that_the_next_one_replaces() {
        use std::os::unix::fs::PermissionsExt;
        let client = format!("mcp_rust_1a_{}", std::process::id());
        let look = |count: usize| {
            let mut pictures = Pictures::of(&client);
            (0..count).for_each(|_| drop(pictures.keep(&json!({ "type": "image", "data": "aGk=", "mimeType": "image/png" })).unwrap()));
            let mut names: Vec<String> = fs::read_dir(&pictures.folder).unwrap().map(|file| file.unwrap().file_name().into_string().unwrap()).collect();
            names.sort();
            (pictures.folder, names)
        };
        assert_eq!(look(2).1, ["1.png", "2.png"]);
        let (folder, names) = look(1);
        assert_eq!((names, fs::read(folder.join("1.png")).unwrap()), (vec!["1.png".to_string()], b"hi".to_vec()));
        let mode = |path: &Path| fs::metadata(path).unwrap().permissions().mode() & 0o777;
        assert_eq!((mode(&folder), mode(&folder.join("1.png"))), (0o700, 0o600));
        fs::remove_dir_all(folder).unwrap();
    }
}
