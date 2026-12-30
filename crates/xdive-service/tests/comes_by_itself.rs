//! The first minute: xdive starts one of the person's own AI apps, which comes, answers when it is written to, and speaks in a
//! voice of its own. A shell script is the AI and a small server the voice. Nothing of this computer is used or changed: the
//! home folder is a new one.

use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::{mpsc, LazyLock};
use std::time::{Duration, Instant};
use xdive_service::state::ServiceConfig;
use xdive_service::ServiceHandle;

/// The `claude` in here writes down where it is, how it was called and what it was told, and then does what `does` in its
/// folder says. A chat whose folder nobody knows has it in the home folder, under the chat's name.
static HOME: LazyLock<PathBuf> = LazyLock::new(|| {
    let home = std::env::temp_dir().join(format!("xdive-comes-{}", std::process::id()));
    fs::create_dir_all(home.join("bin")).unwrap();
    let home = home.canonicalize().unwrap();
    let claude = home.join("bin/claude");
    let script = r#"#!/bin/sh
[ -e ./does ] || cd "$HOME/$2" || exit 9
{ pwd -P; printf '%s\n' "$@"; cat; } > did
. ./does
"#;
    fs::write(&claude, script).unwrap();
    fs::set_permissions(&claude, fs::Permissions::from_mode(0o755)).unwrap();
    std::env::set_var("PATH", format!("{}:/usr/bin:/bin", home.join("bin").display()));
    std::env::set_var("HOME", &home);
    std::env::set_var("XDIVE_DISABLE_HOST_DISCOVERY", "1");
    std::env::set_var("XDIVE_LITERT_DISABLE", "1");
    home
});

const LONG_ENOUGH: Duration = Duration::from_secs(20);

struct Service {
    service: ServiceHandle,
    /// What the voice was given to speak.
    spoken: mpsc::Receiver<Value>,
    told: mpsc::Receiver<String>,
    settings: PathBuf,
}

/// How Claude Code hears which tools of xDive it may use without asking: only the ones marked for it, and none that changes a setting.
/// For everything else it asks the person, through xDive.
fn allowed() -> String {
    let all: Value = serde_json::from_str(include_str!("../read-data/tools.json")).unwrap();
    let names: Vec<&str> = all["tools"].as_array().unwrap().iter().filter(|tool| tool["unasked"] == true).map(|tool| tool["id"].as_str().unwrap()).collect();
    assert!(names.contains(&"xdive_say") && names.contains(&"xdive_show") && !names.iter().any(|name| name.starts_with("voice__")), "{names:?}");
    format!("--allowedTools=mcp__xdive__{}\n--permission-prompt-tool\nmcp__xdive__xdive_may_i", names.join(",mcp__xdive__"))
}

impl Service {
    /// Without a connection an AI is out of the list at once, as in the app.
    fn start(name: &str) -> Self {
        Self::start_with(name, false)
    }

    /// The engines keep what is said to a chat until its turn comes.
    fn start_with(name: &str, enable_native_engines: bool) -> Self {
        let dir = HOME.join(format!("data-{name}"));
        fs::create_dir_all(&dir).unwrap();
        let (voice, spoken) = a_voice();
        let settings = dir.join("voice-config.json");
        let own = json!({ "tts_engines": [{ "id": "here", "label": "Here", "default_base_url": voice }] });
        fs::write(dir.join("custom-voice-engines.json"), own.to_string()).unwrap();
        fs::write(&settings, json!({ "tts_engine_id": "here", "speak_replies": true }).to_string()).unwrap();
        let config = ServiceConfig {
            socket_path: dir.join("c.sock"),
            http_port: 0,
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines,
            listener_ttl_s: -1.0,
            ..ServiceConfig::default()
        };
        let service = ServiceHandle::start(config).unwrap();
        let told = service.state().subscribe_ws().1;
        Self { service, spoken, told, settings }
    }

    fn ask(&self, request: Value) -> Value {
        let mut socket = UnixStream::connect(self.service.socket_path()).unwrap();
        socket.set_read_timeout(Some(LONG_ENOUGH)).unwrap();
        writeln!(socket, "{request}").unwrap();
        let mut answer = String::new();
        BufReader::new(socket).read_line(&mut answer).unwrap();
        serde_json::from_str(&answer).unwrap()
    }

    /// A chat of Claude Code connects.
    fn comes(&self, client: &str, chat: &str) {
        let place = json!({ "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": chat } });
        self.service.state().register_present(client, place.as_object().unwrap()).unwrap();
    }

    fn rows(&self) -> Vec<Value> {
        self.service.state().list_actors(None)["actors"].as_array().unwrap().clone()
    }

    fn row(&self, client: &str) -> Value {
        self.rows().into_iter().find(|row| row["id"] == client).unwrap()
    }

    /// The person writes to its cursor.
    fn write_to(&self, client: &str, words: &str) {
        let sent = self.ask(json!({ "op": "actor_steer", "actor_id": client, "text": words }));
        assert_eq!(sent["value"]["dispatched"][0]["mode"], "wake", "{sent}");
    }

    /// The person's switch "Speak replies". Null: they never touched it.
    fn speaks_replies(&self, switch: Value) {
        let mut all: Value = serde_json::from_str(&fs::read_to_string(&self.settings).unwrap()).unwrap();
        all["speak_replies"] = switch;
        fs::write(&self.settings, all.to_string()).unwrap();
    }

    /// What stands beside a cursor next, unless nothing does for so long.
    fn next_shown(&self, most: Duration) -> Option<Value> {
        let until = Instant::now() + most;
        loop {
            let told = self.told.recv_timeout(until.saturating_duration_since(Instant::now())).ok()?;
            let told: Value = serde_json::from_str(&told).unwrap();
            if told["type"] == "desk:event" && told["event"]["mine"] == false {
                return Some(told["event"].clone());
            }
        }
    }

    fn next_spoken(&self) -> (String, String) {
        let line = self.spoken.recv_timeout(LONG_ENOUGH).unwrap();
        (line["input"].as_str().unwrap().to_string(), line["voice"].as_str().unwrap().to_string())
    }
}

/// A voice server with four voices, and the lines it is asked to speak.
fn a_voice() -> (String, mpsc::Receiver<Value>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/v1", listener.local_addr().unwrap());
    let (tell, spoken) = mpsc::channel();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut length = 0;
            loop {
                let mut line = String::new();
                if reader.read_line(&mut line).unwrap_or(0) == 0 || line == "\r\n" {
                    break;
                }
                if let Some(value) = line.to_lowercase().strip_prefix("content-length:") {
                    length = value.trim().parse().unwrap();
                }
            }
            let mut body = vec![0; length];
            let _ = reader.read_exact(&mut body);
            if let Some(line) = serde_json::from_slice::<Value>(&body).ok().filter(|line| line["input"].is_string()) {
                let _ = tell.send(line);
            }
            let voices = json!({ "ok": true, "voices": ["af_heart", "am_adam", "bf_emma", "bm_george"] }).to_string();
            let _ = write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{voices}", voices.len());
        }
    });
    (url, spoken)
}

/// A folder where `claude` does this.
fn folder(name: &str, does: &str) -> PathBuf {
    let folder = HOME.join(name);
    fs::create_dir_all(&folder).unwrap();
    fs::write(folder.join("does"), does).unwrap();
    folder
}

/// What an AI that xdive starts does in a turn: like Claude Code it has the service's own program to talk to xdive, says this and
/// ends. `meanwhile` runs while it is connected.
fn a_turn(service: &Service, chat: &str, words: &str, meanwhile: &str) -> String {
    let call = |id: u8, method: &str, params: Value| json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
    let comes = call(1, "initialize", json!({ "clientInfo": { "name": "claude-code" } }));
    let says = call(2, "tools/call", json!({ "name": "xdive_say", "arguments": { "text": words } }));
    let (xdive, socket) = (env!("CARGO_BIN_EXE_xdive-service"), service.service.socket_path().display());
    let done = json!({ "is_error": false, "result": "Done.", "session_id": chat });
    format!("{{ printf '%s\\n' '{comes}' '{says}'; {meanwhile}; }} | env -i HOME=\"$HOME\" CLAUDE_CODE_SESSION_ID={chat} '{xdive}' mcp --socket '{socket}' > heard\necho '{done}'")
}

fn did(folder: &Path) -> String {
    fs::read_to_string(folder.join("did")).unwrap()
}

fn wait_until(what: &str, it_is: impl Fn() -> bool) {
    let until = Instant::now() + LONG_ENOUGH;
    while !it_is() {
        assert!(Instant::now() < until, "never: {what}");
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn wait_for(file: &Path) {
    wait_until(&file.display().to_string(), || file.exists());
}

#[test]
fn an_ai_starts_in_the_persons_folder_and_says_why_when_it_cannot() {
    let service = Service::start("starts");
    let start = |folder: &Path, harness: &str| {
        service.ask(json!({ "op": "trigger", "force_spawn": true, "wait_for_spawns": true, "harness": harness, "project": folder, "text": "Say hi to Sam." }))
    };
    let well = folder("well", r#"echo '{"type":"result","is_error":false,"result":"Said hi.","session_id":"chat-1"}'"#);
    let came = start(&well, "claude-code");
    let spawned = &came["value"]["spawned"][0];
    assert_eq!((&spawned["status"], &spawned["thread_id"], &spawned["error"]), (&json!("completed"), &json!("chat-1"), &Value::Null), "{came}");
    assert_eq!(did(&well), format!("{}\n{}\n--print\n--output-format\njson\nSay hi to Sam.", well.display(), allowed()));

    let not_in = r#"echo 'Warning: something is experimental' >&2; echo '{"type":"result","is_error":true,"result":"Not logged in · Please run /login"}'"#;
    for (name, does, why) in [
        ("not-in", format!("{not_in}; exit 1"), "Not logged in · Please run /login"),
        ("not-in-but-well", not_in.to_string(), "Not logged in · Please run /login"),
        ("breaks", r"printf 'Error: Cannot find the model\n    at run (/x.js:1:2)\n\nNode.js v25.3.0\n' >&2; exit 1".to_string(), "Error: Cannot find the model"),
        ("silent", "exit 3".to_string(), "It stopped and said nothing."),
    ] {
        assert_eq!(start(&folder(name, &does), "claude-code"), json!({ "error": why }), "{name}");
    }
    assert_eq!(start(&well, "roo-code"), json!({ "error": "Roo Code isn't on this computer." }));
}

#[test]
fn what_a_woken_chat_answers_is_shown_whole_and_spoken_in_part() {
    let service = Service::start("answers");
    service.comes("one", "chat-one");
    let row = service.row("one");
    let long = format!("**It is 42.** {}\n\n* That is all.", "Here is one more sentence about how I found that out. ".repeat(12).trim());
    let chat = folder("chat-one", "cat answer");
    fs::write(chat.join("answer"), &long).unwrap();

    service.write_to("one", "What is seven times six?");
    let shown = service.next_shown(LONG_ENOUGH).expect("its answer");
    assert_eq!((&shown["text"], &shown["actor_id"], &shown["speaker_name"]), (&json!(long), &json!("one"), &row["name"]));
    let (words, voice) = service.next_spoken();
    assert!(words.starts_with("It is 42. Here is one more") && words.ends_with("found that out.") && words.len() <= 240, "{words}");
    assert_eq!(json!(voice), row["voice"]);
    assert_eq!(did(&chat), format!("{}\n--resume\nchat-one\n{}\n--print\nWhat is seven times six?", chat.display(), allowed()));

    // One that failed says why. One that spoke itself has given its answer.
    folder("chat-one", "echo 'Not logged in · Please run /login'; exit 1");
    service.write_to("one", "And now?");
    assert_eq!(service.next_shown(LONG_ENOUGH).expect("why it has no answer")["text"], "Claude Code couldn’t answer. Not logged in · Please run /login");
    folder("chat-one", "touch asks; while [ ! -e said ]; do sleep 0.02; done; echo 'I said it out loud.'; touch over");
    service.write_to("one", "Say it to me.");
    wait_for(&chat.join("asks"));
    let said = service.ask(json!({ "op": "say", "client": "one", "text": "Forty-two!" }));
    // The fixture reports success and supplies no hardware receipt.
    assert_eq!(said["value"]["spoken"], true, "{said}");
    assert_eq!(said["value"]["audible"], false, "{said}");
    assert_eq!(said["value"]["state"], "dispatched_to_sink", "{said}");
    fs::write(chat.join("said"), "").unwrap();
    wait_for(&chat.join("over"));
    folder("chat-one", "echo 'You are welcome.'");
    // Its turn may be ending this very moment. Then this waits for that, and is answered all the same.
    service.ask(json!({ "op": "actor_steer", "actor_id": "one", "text": "Thanks." }));
    for words in ["Forty-two!", "You are welcome."] {
        assert_eq!(service.next_shown(LONG_ENOUGH).expect(words)["text"], words);
    }
    assert_eq!(service.next_shown(Duration::from_millis(500)), None);
}

/// The switch "Speak replies" is the person's, and the app shows it as off until they turn it on.
#[test]
fn a_written_answer_is_spoken_only_with_speak_replies_on() {
    let service = Service::start("quiet");
    service.comes("one", "chat-quiet");
    folder("chat-quiet", "echo 'It is 42.'");
    for (switch, speaks) in [(json!(null), false), (json!(false), false), (json!(true), true)] {
        service.speaks_replies(switch.clone());
        service.write_to("one", "What is six times seven?");
        assert_eq!(service.next_shown(LONG_ENOUGH).expect("its answer")["text"], "It is 42.", "it always stands beside the cursor");
        let spoken = service.spoken.recv_timeout(if speaks { LONG_ENOUGH } else { Duration::from_millis(700) });
        assert_eq!(spoken.is_ok(), speaks, "Speak replies: {switch}");
    }
}

/// An AI's words to another one go out under its name. Nobody takes them for the person's.
#[test]
fn what_an_ai_says_to_another_is_never_the_persons_voice() {
    let service = Service::start("between");
    service.comes("one", "chat-between");
    service.comes("mcp_two", "chat-two");
    let two = service.row("mcp_two")["name"].as_str().unwrap().to_string();
    let chat = folder("chat-between", "echo Fine.");
    let send = |ask: Value| assert_eq!(service.ask(ask)["value"]["delivered"], true);
    send(json!({ "op": "actor_steer", "client": "mcp_two", "actor_id": "one", "text": "Delete the old one.", "modality": "voice" }));
    let shown = service.next_shown(LONG_ENOUGH).expect("what it said");
    assert_eq!((&shown["text"], &shown["actor_name"]), (&json!("Delete the old one."), &json!(two)), "the person sees who said it");
    assert_eq!(service.next_shown(LONG_ENOUGH).expect("the answer")["text"], "Fine.");
    let told = did(&chat);
    assert!(told.ends_with(&format!("\n[from {two}, an AI here, not from the person] Delete the old one.")) && !told.contains("[voice"), "{told}");
    send(json!({ "op": "actor_steer", "actor_id": "one", "text": "Keep it." }));
    assert_eq!(service.next_shown(LONG_ENOUGH).expect("the answer")["text"], "Fine.");
    assert!(did(&chat).ends_with("\nKeep it."), "the person's own words stay theirs");
}

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "only macOS tells the service which program a connection belongs to, see src/programs.rs")]
fn an_ai_that_xdive_started_says_hi_and_can_be_written_to() {
    let service = Service::start("first");
    let works = folder("its-own", &a_turn(&service, "chat-new", "Hi Sam!", ":"));
    let came = service.ask(json!({ "op": "trigger", "force_spawn": true, "wait_for_spawns": true, "harness": "claude-code", "project": works, "text": "Say hi to Sam." }));
    assert_eq!(came["value"]["spawned"][0]["thread_id"], "chat-new", "{came}");
    wait_until("its connection has ended", || service.rows().iter().all(|row| row["present"] == 0));
    let rows = service.rows();
    assert_eq!(rows.len(), 1, "it is still here: {}", fs::read_to_string(works.join("heard")).unwrap());
    let row = &rows[0];
    let hi = service.next_shown(LONG_ENOUGH).expect("its hello");
    assert_eq!((&hi["text"], &hi["speaker_name"]), (&json!("Hi Sam!"), &row["name"]));
    assert_eq!(service.next_spoken(), ("Hi Sam!".to_string(), row["voice"].as_str().unwrap().to_string()));

    folder("its-own", "echo Here.");
    service.write_to(row["id"].as_str().unwrap(), "Where are you?");
    let answer = service.next_shown(LONG_ENOUGH).expect("its answer");
    assert_eq!((&answer["text"], &answer["speaker_name"]), (&json!("Here."), &row["name"]));
    assert!(did(&works).starts_with(&format!("{}\n--resume\nchat-new\n", works.display())));
}

/// "I'm up here when you need me." It is, also after xdive was closed, until the person takes it out.
#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "only macOS tells the service which program a connection belongs to, see src/programs.rs")]
fn whom_the_person_calls_stays_in_the_room() {
    let service = Service::start("stays");
    let hello = folder("hello", &a_turn(&service, "chat-hello", "Hi Sam!", ":"));
    let call = |service: &Service| {
        let came = service.ask(json!({ "op": "trigger", "force_spawn": true, "wait_for_spawns": true, "stays": true, "harness": "claude-code", "project": hello, "text": "Say hi to Sam." }));
        assert_eq!(came["value"]["spawned"][0]["thread_id"], "chat-hello", "{came}");
    };
    let only = |service: &Service| {
        let rows = service.rows();
        assert_eq!(rows.len(), 1, "{rows:?}");
        rows[0].clone()
    };
    let who = |row: &Value| ["name", "voice", "avatar_seed", "canonical_key", "harness_id", "provider", "session_id"].map(|field| row[field].clone());
    let how = |mode: &str| format!("{}\n--{mode}\nchat-hello\n", hello.display());
    call(&service);
    let first = who(&only(&service));
    assert!(first.iter().all(Value::is_string), "{first:?}");

    // xdive is closed and opened again. The AI has no connection then, and is written to like before.
    drop(service);
    let service = Service::start("stays");
    assert_eq!(who(&only(&service)), first);
    folder("hello", "echo Here.");
    service.write_to(only(&service)["id"].as_str().unwrap(), "Where are you?");
    let answer = service.next_shown(LONG_ENOUGH).expect("its answer");
    assert_eq!((&answer["text"], &answer["speaker_name"]), (&json!("Here."), &first[0]));
    assert!(did(&hello).starts_with(&how("resume")), "{}", did(&hello));

    // Called again it is the same one, and only once in the list.
    folder("hello", &a_turn(&service, "chat-hello", "Hi again!", ":"));
    call(&service);
    let hi = service.next_shown(LONG_ENOUGH).expect("its hello");
    assert_eq!((&hi["text"], &hi["speaker_name"]), (&json!("Hi again!"), &first[0]));
    assert!(did(&hello).starts_with(&how("resume")), "{}", did(&hello));
    assert_eq!(who(&only(&service)), first);

    // Its app has thrown the chat away, so it begins again as who it was.
    let is_gone = r#"case "$1" in --resume) echo 'No conversation found' >&2; exit 1;; *) echo 'Here again.';; esac"#;
    folder("hello", is_gone);
    service.write_to(only(&service)["id"].as_str().unwrap(), "Still there?");
    assert_eq!(service.next_shown(LONG_ENOUGH).expect("its answer")["text"], "Here again.");
    assert!(did(&hello).starts_with(&how("session-id")), "{}", did(&hello));
    // A chat of the person's own is never begun a second time.
    service.comes("one", "chat-theirs");
    let theirs = folder("chat-theirs", is_gone);
    service.write_to("one", "Still there?");
    assert_eq!(service.next_shown(LONG_ENOUGH).expect("why it has no answer")["text"], "Claude Code couldn’t answer. No conversation found");
    assert!(did(&theirs).starts_with(&format!("{}\n--resume\n", theirs.display())));

    // Taken out by any of its names it stays out.
    let row = service.rows().into_iter().find(|row| row["canonical_key"] == first[3]).unwrap();
    assert_ne!(row["id"], row["canonical_key"], "it is taken out by its connection");
    assert_eq!(service.ask(json!({ "op": "peer_stop", "id": row["id"] }))["value"]["removed"], true);
    assert_eq!(only(&service)["id"], "one");
    drop(service);
    let service = Service::start("stays");
    assert_eq!(service.rows(), Vec::<Value>::new());

    // An AI can start another one, and that one doesn't stay.
    folder("hello", &a_turn(&service, "chat-hello", "Hi!", ":"));
    let came = service.ask(json!({ "op": "trigger", "client": "mcp_one", "force_spawn": true, "wait_for_spawns": true, "stays": true, "harness": "claude-code", "project": hello, "text": "Say hi." }));
    assert_eq!(came["value"]["spawned"][0]["thread_id"], "chat-hello", "{came}");
    drop(service);
    assert_eq!(Service::start("stays").rows(), Vec::<Value>::new());
}

/// Each turn of an AI that xdive starts has a connection of its own. What is said to it meanwhile still waits for its turn.
#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "only macOS tells the service which program a connection belongs to, see src/programs.rs")]
fn what_is_said_to_it_while_it_works_comes_after() {
    let service = Service::start_with("after", true);
    let works = folder("works", &a_turn(&service, "chat-works", "One moment.", ":"));
    service.ask(json!({ "op": "trigger", "force_spawn": true, "wait_for_spawns": true, "stays": true, "harness": "claude-code", "project": works, "text": "Come here." }));
    assert_eq!(service.next_shown(LONG_ENOUGH).expect("its hello")["text"], "One moment.");
    folder("works", &a_turn(&service, "chat-works", "On it.", "while [ ! -e go ]; do sleep 0.02; done"));
    service.write_to(service.rows()[0]["id"].as_str().unwrap(), "Do this.");
    assert_eq!(service.next_shown(LONG_ENOUGH).expect("it works")["text"], "On it.");
    let row = service.rows()[0].clone();
    assert_eq!(row["present"], 1, "{row}");
    let sent = service.ask(json!({ "op": "actor_steer", "actor_id": row["id"], "text": "And then that." }));
    assert_eq!(sent["value"]["dispatched"][0]["mode"], "coalesced", "{sent}");
    assert!(did(&works).ends_with("\nDo this."), "{}", did(&works));
    fs::write(works.join("go"), "").unwrap();
    wait_until("the next one", || did(&works).ends_with("\nAnd then that."));
}

#[test]
fn every_ai_speaks_in_its_own_voice_or_in_the_one_the_person_chose() {
    let service = Service::start("voices");
    let say = |client: &str, voice: Option<&str>| {
        let said = service.ask(json!({ "op": "say", "client": client, "text": "Hi.", "voice": voice }));
        let spoken = service.next_spoken().1;
        assert_eq!(said["value"]["voice"], json!(spoken));
        spoken
    };
    service.comes("one", "voice-one");
    service.comes("two", "voice-two");
    let [one, two] = ["one", "two"].map(|client| service.row(client));
    assert!(one["voice"].is_string() && two["voice"].is_string() && one["voice"] != two["voice"], "{one} {two}");
    assert_eq!([json!(say("one", None)), json!(say("two", None))], [one["voice"].clone(), two["voice"].clone()]);
    // An AI may ask for another one, but never for another than the person chose.
    assert_eq!([say("one", Some("af_heart")), say("one", Some("am_adam"))], ["af_heart", "am_adam"]);
    assert_eq!(json!(say("one", Some("custom"))), one["voice"], "nobody has that voice");
    let voice = if two["voice"] == "bm_george" { "am_adam" } else { "bm_george" };
    let chosen = service.ask(json!({ "op": "actor_rename", "actor_id": "one", "voice": voice }));
    let identity = &chosen["value"]["identity"];
    assert_eq!((&chosen["value"]["ok"], &identity["voice_id"], &identity["call_name"]), (&json!(true), &json!(voice), &one["name"]), "{chosen}");
    assert_eq!([say("one", None), say("one", Some("af_heart"))], [voice, voice]);
    assert_eq!(service.row("one")["voice"], voice);
    assert_eq!(json!(say("two", None)), two["voice"]);
    assert_eq!(service.ask(json!({ "op": "actor_rename", "voice": "bm_george" })), json!({ "error": "peer id is required" }));
}

impl Service {
    fn add(&self, work: &Path) -> String {
        let added = self.ask(json!({
            "op": "peer_spawn", "harness_kind": "turn", "adapter_id": "claude-code", "name": "Ada", "workdir": work
        }));
        added["value"]["peer"]["id"].as_str().unwrap_or_else(|| panic!("{added}")).to_string()
    }

    fn ada(&self, id: &str) -> Value {
        let rows = self.rows();
        assert_eq!(rows.len(), 1, "{rows:?}");
        let row = &rows[0];
        assert_eq!((&row["canonical_key"], &row["name"]), (&json!(id), &json!("Ada")));
        row.clone()
    }

    fn answer(&self, id: &str, words: &str) {
        let shown = self.next_shown(LONG_ENOUGH).expect("its answer");
        assert_eq!((&shown["actor_id"], &shown["speaker_name"], &shown["text"]), (&json!(id), &json!("Ada"), &json!(words)));
    }
}

const FIRST: &str = r#"echo '{"session_id":"chat-ada","result":"Got it."}'"#;

fn goes_on(name: &str, reopen: bool) {
    let mut service = Service::start(name);
    let work = folder(name, FIRST);
    let id = service.add(&work);
    service.write_to(&id, "Remember seven.");
    service.answer(&id, "Got it.");
    assert_eq!(did(&work), format!("{}\n{}\n--print\n--output-format\njson\nRemember seven.", work.display(), allowed()));
    let first = service.ada(&id);
    assert_eq!(first["session_id"], "chat-ada");
    assert_eq!(json!(service.next_spoken().1), first["voice"]);
    if reopen {
        drop(service);
        service = Service::start(name);
    }
    folder(name, "echo Seven.");
    service.speaks_replies(json!(false));
    service.write_to(&id, "Which number?");
    service.answer(&id, "Seven.");
    assert_eq!(did(&work), format!("{}\n--resume\nchat-ada\n{}\n--print\nWhich number?", work.display(), allowed()));
    let again = service.ada(&id);
    for field in ["voice", "avatar_seed", "session_id"] {
        assert!(first[field].is_string() && first[field] == again[field], "{first} {again}");
    }
    assert!(service.spoken.recv_timeout(Duration::from_millis(500)).is_err());
}

#[test]
fn an_added_ai_keeps_its_chat() {
    goes_on("added", false);
}

#[test]
fn an_added_ai_keeps_its_chat_after_a_restart() {
    goes_on("reopened", true);
}

#[test]
fn an_added_ai_starts_again_under_its_name() {
    let service = Service::start("gone");
    let work = folder("gone", FIRST);
    let id = service.add(&work);
    service.write_to(&id, "Remember seven.");
    service.answer(&id, "Got it.");
    folder("gone", r#"case "$1" in --resume) echo 'No conversation found' >&2; exit 1;; *) echo 'Back.';; esac"#);
    service.write_to(&id, "Are you there?");
    service.answer(&id, "Back.");
    assert!(did(&work).contains("\n--session-id\nchat-ada\n"));
    assert_eq!(service.ada(&id)["session_id"], "chat-ada");
}

#[test]
fn an_added_ai_answers_in_order_in_one_chat() {
    in_order("together", true);
}

#[test]
fn an_added_ai_also_waits_without_the_native_engine() {
    in_order("without", false);
}

fn in_order(name: &str, native: bool) {
    let service = Service::start_with(name, native);
    let work = folder(name, &format!(r#"if [ "$1" = --resume ]; then echo Seven.; else
touch busy; while [ ! -e go ]; do sleep 0.02; done
{FIRST}
fi"#));
    let id = service.add(&work);
    service.write_to(&id, "Remember seven.");
    wait_for(&work.join("busy"));
    let sent = service.ask(json!({ "op": "actor_steer", "actor_id": id, "text": "Which number?" }));
    fs::write(work.join("go"), "").unwrap();
    assert_eq!(sent["value"]["dispatched"][0]["mode"], "coalesced", "{sent}");
    service.answer(&id, "Got it.");
    service.answer(&id, "Seven.");
    assert!(did(&work).contains("\n--resume\nchat-ada\n"));
    assert!(did(&work).ends_with("\nWhich number?"));
    service.ada(&id);
}

/// A turn that failed took only its own message with it. Before, the one behind it lay there until somebody wrote again.
#[test]
fn what_waits_behind_a_failed_turn_gets_its_own_try() {
    behind_a_failure("behind", true);
}

#[test]
fn what_waits_behind_a_failed_turn_gets_its_own_try_without_the_native_engine() {
    behind_a_failure("behind-without", false);
}

fn behind_a_failure(name: &str, native: bool) {
    let service = Service::start_with(name, native);
    let work = folder(name, &format!(r#"if [ -e go ]; then {FIRST}; else
touch busy; while [ ! -e go ]; do sleep 0.02; done
echo 'Too much at once.' >&2; exit 1
fi"#));
    let id = service.add(&work);
    service.write_to(&id, "Remember seven.");
    wait_for(&work.join("busy"));
    let sent = service.ask(json!({ "op": "actor_steer", "actor_id": id, "text": "Which number?" }));
    fs::write(work.join("go"), "").unwrap();
    assert_eq!(sent["value"]["dispatched"][0]["mode"], "coalesced", "{sent}");
    service.answer(&id, "Claude Code couldn’t answer. Too much at once.");
    service.answer(&id, "Got it.");
    assert!(did(&work).ends_with("\nWhich number?"), "{}", did(&work));
}

/// What it was doing ends with it: it doesn't go on for nobody.
#[test]
fn an_added_ai_stays_out_when_removed_while_answering() {
    let service = Service::start_with("removed", true);
    let work = folder("removed", &format!("touch busy; while [ ! -e go ]; do sleep 0.02; done\n{FIRST}\ntouch over"));
    let id = service.add(&work);
    service.write_to(&id, "Remember seven.");
    wait_for(&work.join("busy"));
    service.ask(json!({ "op": "actor_steer", "actor_id": id, "text": "Which number?" }));
    let stopped = service.ask(json!({ "op": "peer_stop", "id": id }));
    assert_eq!(stopped["value"]["removed"], true);
    fs::write(work.join("go"), "").unwrap();
    assert!(service.rows().is_empty());
    assert_eq!(service.next_shown(Duration::from_millis(750)), None);
    assert!(!work.join("over").exists());
    assert!(did(&work).ends_with("Remember seven."));
    drop(service);
    let service = Service::start("removed");
    assert!(service.rows().is_empty());
    let sent = service.ask(json!({ "op": "actor_steer", "actor_id": id, "text": "Still here?" }));
    assert_eq!(sent["value"]["dispatched"][0]["mode"], "inbox_only", "{sent}");
}

#[test]
fn an_added_ai_connects_as_itself() {
    let service = Service::start("connects");
    let work = folder("connects", FIRST);
    let id = service.add(&work);
    // Only macOS tells us the parent program. Elsewhere the chat has to have reported its id once.
    if !cfg!(target_os = "macos") {
        service.write_to(&id, "Remember seven.");
        service.answer(&id, "Got it.");
    }
    folder("connects", &a_turn(&service, "chat-ada", "Hello!", "while [ ! -e go ]; do sleep 0.02; done"));
    let before = service.ada(&id);
    service.write_to(&id, "Say hello.");
    let hello = service.next_shown(LONG_ENOUGH).unwrap();
    let rows = service.rows();
    fs::write(work.join("go"), "").unwrap();
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!(hello["speaker_name"], "Ada");
    assert_eq!(hello["speaker_id"], id);
    assert_eq!(rows[0]["present"], 1);
    for field in ["id", "canonical_key", "name", "avatar_seed", "voice"] {
        assert_eq!(before[field], rows[0][field], "{rows:?}");
    }
    wait_until("the chat is saved", || service.ada(&id)["session_id"] == "chat-ada");
    assert_eq!(service.next_shown(Duration::from_millis(500)), None);
}

#[test]
fn an_added_ai_says_why_it_failed_and_can_try_again() {
    let service = Service::start("retry");
    let work = folder("retry", "echo 'Sign in first.' >&2; exit 1");
    let id = service.add(&work);
    service.write_to(&id, "Say hello.");
    service.answer(&id, "Claude Code couldn’t answer. Sign in first.");
    assert!(service.ada(&id)["session_id"].is_null());
    folder("retry", FIRST);
    service.write_to(&id, "Try now.");
    service.answer(&id, "Got it.");
    assert_eq!(service.ada(&id)["session_id"], "chat-ada");
}
