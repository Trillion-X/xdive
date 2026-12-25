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
use xdive_daemon::state::DaemonConfig;
use xdive_daemon::DaemonHandle;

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
    daemon: DaemonHandle,
    /// What the voice was given to speak.
    spoken: mpsc::Receiver<Value>,
    told: mpsc::Receiver<String>,
    settings: PathBuf,
}

/// How Claude Code hears which tools of xDive it may use without asking: only the ones marked for it, and none that changes a setting.
fn allowed() -> String {
    let all: Value = serde_json::from_str(include_str!("../read-data/daemon-tools.json")).unwrap();
    let names: Vec<&str> = all["tools"].as_array().unwrap().iter().filter(|tool| tool["unasked"] == true).map(|tool| tool["id"].as_str().unwrap()).collect();
    assert!(names.contains(&"xdive_say") && !names.iter().any(|name| name.starts_with("voice__")), "{names:?}");
    format!("--allowedTools=mcp__xdive__{}", names.join(",mcp__xdive__"))
}

impl Service {
    /// Without a connection an AI is out of the list at once, as in the app.
    fn start(name: &str) -> Self {
        let dir = HOME.join(format!("data-{name}"));
        fs::create_dir_all(&dir).unwrap();
        let (voice, spoken) = a_voice();
        let settings = dir.join("voice-config.json");
        let own = json!({ "tts_engines": [{ "id": "here", "label": "Here", "default_base_url": voice }] });
        fs::write(dir.join("custom-voice-engines.json"), own.to_string()).unwrap();
        fs::write(&settings, json!({ "tts_engine_id": "here", "speak_replies": true }).to_string()).unwrap();
        let config = DaemonConfig {
            socket_path: dir.join("c.sock"),
            http_port: 0,
            auto_approve_rules_path: dir.join("auto-approve-rules.json"),
            enable_native_engines: false,
            listener_ttl_s: -1.0,
            ..DaemonConfig::default()
        };
        let daemon = DaemonHandle::start(config).unwrap();
        let told = daemon.state().subscribe_ws().1;
        Self { daemon, spoken, told, settings }
    }

    fn ask(&self, request: Value) -> Value {
        let mut socket = UnixStream::connect(self.daemon.socket_path()).unwrap();
        socket.set_read_timeout(Some(LONG_ENOUGH)).unwrap();
        writeln!(socket, "{request}").unwrap();
        let mut answer = String::new();
        BufReader::new(socket).read_line(&mut answer).unwrap();
        serde_json::from_str(&answer).unwrap()
    }

    /// A chat of Claude Code connects.
    fn comes(&self, client: &str, chat: &str) {
        let place = json!({ "kind": "claude-code", "where": { "CLAUDE_CODE_SESSION_ID": chat } });
        self.daemon.state().register_present(client, place.as_object().unwrap()).unwrap();
    }

    fn rows(&self) -> Vec<Value> {
        self.daemon.state().list_actors(None)["actors"].as_array().unwrap().clone()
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
    assert_eq!(did(&chat), format!("{}\n--resume\nchat-one\n{}\n--print\n[voice] What is seven times six?", chat.display(), allowed()));

    // One that failed has no answer. One that spoke itself has given it.
    folder("chat-one", "echo 'Not logged in · Please run /login'; touch failed; exit 1");
    service.write_to("one", "And now?");
    wait_for(&chat.join("failed"));
    folder("chat-one", "touch asks; while [ ! -e said ]; do sleep 0.02; done; echo 'I said it out loud.'; touch over");
    service.write_to("one", "Say it to me.");
    wait_for(&chat.join("asks"));
    let said = service.ask(json!({ "op": "say", "client": "one", "text": "Forty-two!" }));
    assert_eq!(said["value"]["spoken"], true, "{said}");
    fs::write(chat.join("said"), "").unwrap();
    wait_for(&chat.join("over"));
    folder("chat-one", "echo 'You are welcome.'");
    service.write_to("one", "Thanks.");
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
    assert!(told.ends_with(&format!("\n[from {two}, an AI here, not from the person] Delete the old one.")) && !told.contains("[voice]"), "{told}");
    send(json!({ "op": "actor_steer", "actor_id": "one", "text": "Keep it." }));
    assert_eq!(service.next_shown(LONG_ENOUGH).expect("the answer")["text"], "Fine.");
    assert!(did(&chat).ends_with("\n[voice] Keep it."), "the person's own words stay theirs");
}

#[test]
fn an_ai_that_xdive_started_says_hi_and_can_be_written_to() {
    let service = Service::start("first");
    // Like Claude Code it has the service's own program to talk to xdive, and ends after each turn.
    let call = |id: u8, method: &str, params: Value| json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
    let comes = call(1, "initialize", json!({ "clientInfo": { "name": "claude-code" } }));
    let says_hi = call(2, "tools/call", json!({ "name": "xdive_say", "arguments": { "text": "Hi Sam!" } }));
    let (xdive, socket) = (env!("CARGO_BIN_EXE_xdive-daemon"), service.daemon.socket_path().display());
    let turn = format!("printf '%s\\n' '{comes}' '{says_hi}' | env -i HOME=\"$HOME\" CLAUDE_CODE_SESSION_ID=chat-new '{xdive}' mcp --socket '{socket}' > heard");
    let works = folder("its-own", &format!("{turn}\necho '{}'", json!({ "is_error": false, "result": "Done.", "session_id": "chat-new" })));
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
    assert_eq!(say("one", Some("custom")), "custom");
    let chosen = service.ask(json!({ "op": "actor_rename", "actor_id": "one", "voice": "bm_george" }));
    let identity = &chosen["value"]["identity"];
    assert_eq!((&chosen["value"]["ok"], &identity["voice_id"], &identity["call_name"]), (&json!(true), &json!("bm_george"), &one["name"]), "{chosen}");
    assert_eq!([say("one", None), say("one", Some("custom"))], ["bm_george", "bm_george"]);
    assert_eq!(service.row("one")["voice"], "bm_george");
    assert_eq!(json!(say("two", None)), two["voice"]);
    assert_eq!(service.ask(json!({ "op": "actor_rename", "voice": "bm_george" })), json!({ "error": "peer id is required" }));
}
