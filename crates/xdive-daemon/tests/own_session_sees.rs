//! xDive's own session asks the picked model with a picture of the screen and with the right instructions, and keeps only the words.

use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};

const PICTURE: &str = "data:image/jpeg;base64,/9j/AAAA";

/// A server that remembers every question. `how` gets the question and whether there's a picture in it.
fn server(how: impl Fn(bool) -> (u16, Value) + Send + 'static) -> (String, Arc<Mutex<Vec<Value>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = format!("http://{}/v1/chat/completions", listener.local_addr().unwrap());
    let asked = Arc::<Mutex<Vec<Value>>>::default();
    let kept = Arc::clone(&asked);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let (mut all, mut some) = (Vec::new(), [0; 4096]);
            let body = loop {
                let n = stream.read(&mut some).unwrap();
                all.extend_from_slice(&some[..n]);
                let text = String::from_utf8_lossy(&all).into_owned();
                let Some((head, body)) = text.split_once("\r\n\r\n") else { continue };
                let long = head.lines().find_map(|line| line.to_ascii_lowercase().strip_prefix("content-length:")?.trim().parse::<usize>().ok()).unwrap();
                if body.len() >= long || n == 0 { break body.to_string(); }
            };
            let (status, answer) = how(body.contains("image_url"));
            kept.lock().unwrap().push(serde_json::from_str(&body).unwrap());
            let answer = answer.to_string();
            let _ = write!(stream, "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}", answer.len());
        }
    });
    (address, asked)
}

fn says(words: &str) -> (u16, Value) {
    (200, json!({ "choices": [{ "message": { "role": "assistant", "content": words } }] }))
}

struct Session(PathBuf);

impl Session {
    fn new(called: &str) -> Self {
        let folder = std::env::temp_dir().join(format!("xdive-own-session-{called}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        Self(folder)
    }

    fn asks(&self, url: &str, input: &str, is_from_xdive: bool) -> (bool, Value) {
        let mut program = Command::new(env!("CARGO_BIN_EXE_xdive-local-session"));
        program.args(["--session", "s", "--sessions-dir", self.0.to_str().unwrap(), "-"]).env("XDIVE_LOCAL_LLM_URL", url).env("XDIVE_LOCAL_LLM_MODEL", "a");
        program.env_remove("XDIVE_LOCAL_SESSION_ASKS").env_remove("XDIVE_LOCAL_LLM_API_KEY");
        if is_from_xdive { program.env("XDIVE_LOCAL_SESSION_ASKS", "json"); }
        let mut child = program.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        child.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
        let out = child.wait_with_output().unwrap();
        (out.status.success(), serde_json::from_slice(&out.stdout).unwrap())
    }

    fn kept(&self) -> String {
        std::fs::read_to_string(self.0.join("s.jsonl")).unwrap_or_default()
    }
}

fn question(words: &str, picture: Value) -> String {
    json!({ "words": words, "how": "You see nothing.", "picture": picture }).to_string()
}

fn seen() -> Value {
    json!({ "url": PICTURE, "how": "You see the screen." })
}

#[test]
fn the_picture_goes_with_its_question_and_nothing_keeps_it() {
    let (url, asked) = server(|has_picture| says(if has_picture { "A lake." } else { "I said a lake." }));
    let session = Session::new("sees");
    assert_eq!(session.asks(&url, &question("What is here?", seen()), true).1["response"], "A lake.");
    assert_eq!(session.asks(&url, &question("What did you say?", Value::Null), true).1["response"], "I said a lake.");
    let asked = asked.lock().unwrap();
    assert_eq!(asked[0]["messages"], json!([
        { "role": "system", "content": "You see the screen." },
        { "role": "user", "content": [{ "type": "text", "text": "What is here?" }, { "type": "image_url", "image_url": { "url": PICTURE } }] },
    ]));
    assert_eq!(asked[1]["messages"], json!([
        { "role": "system", "content": "You see nothing." },
        { "role": "user", "content": "What is here?" }, { "role": "assistant", "content": "A lake." }, { "role": "user", "content": "What did you say?" },
    ]));
    assert!(session.kept().contains("What is here?") && !session.kept().contains("base64") && !session.kept().contains("You see"));
}

#[test]
fn a_model_that_takes_no_pictures_after_all_gets_the_words() {
    let (url, asked) = server(|has_picture| if has_picture { (400, json!({ "error": "this model does not support image input" })) } else { says("Hello.") });
    let (went_well, said) = Session::new("blind").asks(&url, &question("What is here?", seen()), true);
    assert!(went_well);
    assert_eq!((&said["response"], &said["refused_picture"]), (&json!("Hello."), &json!(true)));
    let asked = asked.lock().unwrap();
    assert_eq!(asked.len(), 2);
    assert_eq!(asked[1]["messages"], json!([{ "role": "system", "content": "You see nothing." }, { "role": "user", "content": "What is here?" }]));
}

#[test]
fn whoever_started_it_learns_why_there_is_no_answer() {
    let (url, asked) = server(|_| (401, json!({ "error": "wrong api key" })));
    let session = Session::new("refused");
    let (went_well, said) = session.asks(&url, &question("Hello?", seen()), true);
    assert!(!went_well);
    assert_eq!((&said["why"], &said["status"], &said["refused_picture"]), (&json!("refused"), &json!(401), &json!(false)));
    assert_eq!(asked.lock().unwrap().len(), 1, "that has nothing to do with the picture");
    assert_eq!(session.asks("", &question("Hello?", Value::Null), true).1["why"], "nobody");
    let nobody = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    assert_eq!(session.asks(&format!("http://{nobody}/v1/chat/completions"), &question("Hello?", Value::Null), true).1["why"], "not_there");
    assert_eq!(session.kept(), "");
}

/// Some servers say back what they were asked, some of them with a backslash before every slash.
#[test]
fn a_picture_never_comes_back_in_a_refusal() {
    for picture in [PICTURE.to_string(), PICTURE.replace('/', "\\/")] {
        let echo = format!("messages.1.image_url: bad input {{\"url\": \"{picture}\"}} in this image");
        let (url, asked) = server(move |_| (422, json!({ "error": echo })));
        let said = Session::new("echo").asks(&url, &question("What is here?", seen()), true).1;
        assert_eq!((&said["why"], &said["refused_picture"], &said["model"]), (&json!("refused"), &json!(true), &json!("a")));
        let message = said["message"].as_str().unwrap();
        assert!(message.contains("bad input") && message.contains("(the picture)") && message.contains("in this image") && !message.contains("9j"), "{message}");
        assert_eq!(asked.lock().unwrap().len(), 2);
    }
}

#[test]
fn anybody_else_only_sends_words() {
    let (url, asked) = server(|_| says("Hello."));
    let words = question("Hello?", seen());
    assert!(Session::new("words").asks(&url, &words, false).0);
    assert_eq!(asked.lock().unwrap()[0]["messages"], json!([{ "role": "user", "content": words }]));
}
