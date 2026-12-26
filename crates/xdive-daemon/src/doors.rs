//! The program accepts the person's line and tells us what the chat answers.
use crate::voice::session_ws::realtime::{
    connect_ws, read_server_ws_frame, write_client_ws_frame, ClientWsStream, WsMessage,
};
use crate::{endpoint_cfg, state::now_epoch_ms, wake};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, VecDeque};
use std::net::TcpStream;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

#[cfg(test)]
mod tests;

pub struct Answer {
    pub text: String,
    pub woken_ms: i64,
}

const MINUTE: Duration = Duration::from_secs(60);

/// Getting a key takes seconds on a busy computer. So that nobody waits for it, it is fetched as soon as somebody opens the microphone.
pub fn prepare() {
    if cfg!(test) {
        return; // a test never asks the programs of the computer it runs on
    }
    let _ = std::thread::Builder::new().name("xdive-door-key".into()).spawn(|| {
        let rules = wake::load_default_rules();
        for door in rules["routes"].as_array().into_iter().flatten().filter_map(|row| row.get("door")) {
            get_ready(door);
        }
    });
}

fn get_ready(door: &Value) {
    if address(door).is_some() {
        let _ = key(door, None);
    }
}

fn address(door: &Value) -> Option<String> {
    let source = &door["address"];
    let file = wake::expand_tilde(source["file"].as_str()?);
    let runtime: Value = serde_json::from_slice(&std::fs::read(file).ok()?).ok()?;
    let origin = runtime[source["at"].as_str()?]
        .as_str()?
        .strip_prefix("http://")?
        .trim_end_matches('/');
    let (host, port) = origin.rsplit_once(':')?;
    let host = match host {
        "localhost" | "127.0.0.1" => "127.0.0.1",
        "[::1]" => "[::1]",
        _ => return None,
    };
    Some(format!("{host}:{}", port.parse::<u16>().ok()?))
}

#[derive(Default)]
struct Key {
    value: Option<Arc<str>>,
    refreshed: Option<Instant>,
}

fn key(door: &Value, refused: Option<&Arc<str>>) -> Option<Arc<str>> {
    type Keys = HashMap<String, Arc<Mutex<Key>>>;
    static KEYS: OnceLock<Mutex<Keys>> = OnceLock::new();
    let entry = KEYS
        .get_or_init(Default::default)
        .lock()
        .ok()?
        .entry(door.to_string())
        .or_default()
        .clone();
    let mut cached = entry.lock().ok()?;
    if let Some(old) = refused {
        if cached.value.as_ref().is_some_and(|k| !Arc::ptr_eq(k, old)) {
            return cached.value.clone();
        }
        if cached.refreshed.is_some_and(|at| at.elapsed() < MINUTE) {
            return None;
        }
        cached.refreshed = Some(Instant::now());
        cached.value = None;
    } else if cached.value.is_some() || cached.refreshed.is_some_and(|at| at.elapsed() < MINUTE) {
        return cached.value.clone();
    }
    let argv = wake::string_list(door.get("key"), false);
    let path = wake::search_path(None, &wake::load_default_rules());
    let issued = wake::run_subprocess_once(&argv, None, Duration::from_secs(15), Some(&path), None);
    if issued.exit_code != Some(0) || issued.timed_out {
        return None;
    }
    let token = issued.stdout.trim().lines().last()?.trim();
    if token.is_empty() || token.contains(char::is_control) {
        return None;
    }
    cached.value = Some(Arc::from(token));
    cached.value.clone()
}

fn open(door: &Value) -> Option<TcpStream> {
    let addr = address(door)?;
    let mut bearer = key(door, None)?;
    let timeout = Duration::from_secs(4);
    for attempt in 0..2 {
        let (status, body) = endpoint_cfg::simple_json_request(
            &format!("http://{addr}/api/auth/websocket-ticket"),
            "POST",
            "{}",
            &[("Authorization", &format!("Bearer {bearer}"))],
            timeout,
        )
        .ok()?;
        if status == 200 {
            let reply: Value = serde_json::from_str(&body).ok()?;
            let ticket = crate::device_sync::percent_encode(reply["ticket"].as_str()?);
            let url = format!("ws://{addr}/ws?wsTicket={ticket}&orchestrationProtocol=2");
            match connect_ws(&url, &[], timeout) {
                Ok(ClientWsStream::Plain { reader, .. }) => {
                    reader.set_read_timeout(Some(Duration::from_secs(30))).ok()?;
                    return Some(reader);
                }
                Err(e) if matches!(e.code.as_str(), "E_AUTH_401" | "E_AUTH_403") => (),
                _ => return None,
            }
        } else if !matches!(status, 401 | 403) {
            return None;
        }
        if attempt == 0 {
            bearer = key(door, Some(&bearer))?;
        }
    }
    None
}

fn id(prefix: &str) -> String {
    let bytes = crate::surfaces_party::random_hex(16);
    let variant = b"89ab"[(bytes.as_bytes()[16] & 3) as usize] as char;
    format!(
        "{prefix}:{}-{}-4{}-{variant}{}-{}",
        &bytes[..8],
        &bytes[8..12],
        &bytes[13..16],
        &bytes[17..20],
        &bytes[20..]
    )
}

#[derive(Default)]
struct Turn {
    run: Option<String>,
    own_run: Option<bool>,
    pending: bool,
    after: i64,
    woken_ms: i64,
    sequence: Option<u64>,
    first: Option<String>,
    last: Option<(String, String)>,
}

fn millis(at: &Value) -> Option<i64> {
    let text = at.as_str().filter(|text| text.is_ascii())?;
    crate::app_status::parse_iso_timestamp(text).map(|s| (s * 1000.).round() as i64)
}

impl Turn {
    fn handed(&mut self, id: &str, text: &str, thread: &str, answer: &mut impl FnMut(Answer)) {
        // Two subscriptions can see the same reply to consecutive lines.
        static SEEN: Mutex<VecDeque<(String, String)>> = Mutex::new(VecDeque::new());
        let mut seen = SEEN.lock().unwrap_or_else(|e| e.into_inner());
        if seen.iter().any(|(t, m)| t == thread && m == id) {
            return;
        }
        if seen.len() == 1024 {
            seen.pop_front();
        }
        seen.push_back((thread.into(), id.into()));
        drop(seen);
        answer(Answer {
            text: text.into(),
            woken_ms: self.woken_ms,
        });
        self.woken_ms = now_epoch_ms();
    }

    fn input(&mut self, p: &Value) {
        if let Some(run) = p["runId"].as_str() {
            self.run = Some(run.into());
        }
        if let Some(at) = millis(&p["startedAt"]).or_else(|| millis(&p["createdAt"])) {
            if self.first.is_none() {
                self.woken_ms = at;
            }
            self.after = self.after.max(at);
        }
        if p["type"] == "user_message" {
            self.pending = p["status"] != "completed";
            self.own_run = Some(!matches!(
                p["inputIntent"].as_str(),
                Some("steer" | "promoted_queued_to_steer")
            ));
            if let Some(at) = millis(&p["completedAt"]) {
                // It can note the answer as begun a moment before it notes that the words were taken in.
                self.after = self.after.max(at - 1000);
            }
        }
    }

    fn message(&mut self, p: &Value, thread: &str, answer: &mut impl FnMut(Answer)) -> bool {
        let (Some(id), Some(text), Some(run)) = (p["id"].as_str(), p["text"].as_str(), p["runId"].as_str()) else {
            return false;
        };
        if self.pending
            || p["role"] != "assistant"
            || p["streaming"] != false
            || text.trim().is_empty()
            || self.run.as_deref().is_some_and(|r| r != run)
            || millis(&p["createdAt"]).is_none_or(|at| at <= self.after)
        {
            return false;
        }
        self.run.get_or_insert_with(|| run.into());
        if self.first.is_none() {
            self.first = Some(id.into());
            self.handed(id, text, thread, answer);
            return self.own_run == Some(false);
        }
        if self.first.as_deref() != Some(id) {
            self.last = Some((id.into(), text.into()));
        }
        false
    }

    fn run(&mut self, p: &Value, mine: &str) -> bool {
        let Some(id) = p["id"].as_str() else { return false };
        if p["userMessageId"] == mine {
            self.run = Some(id.into());
            self.own_run = Some(true);
        } else if self.run.as_deref().is_some_and(|r| r != id) {
            return false;
        } else if self.run.is_none() && p["status"] != "running" {
            return false;
        } else {
            self.run = Some(id.into());
            self.own_run = Some(false);
        }
        matches!(
            p["status"].as_str(),
            Some("completed" | "failed" | "interrupted" | "cancelled" | "rolled_back")
        )
    }

    fn update(&mut self, v: &Value, thread: &str, mine: &str, answer: &mut impl FnMut(Answer)) -> bool {
        let ended = if v["kind"] == "snapshot" {
            let projection = &v["projection"];
            let messages = projection["messages"].as_array().map(Vec::as_slice).unwrap_or_default();
            if let Some(p) = messages.iter().find(|p| p["id"] == mine) {
                self.input(p);
            }
            if let Some(p) = projection["turnItems"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|p| p["messageId"] == mine)
            {
                self.input(p);
            }
            let runs = projection["runs"].as_array().map(Vec::as_slice).unwrap_or_default();
            let run = runs.iter().find(|r| r["userMessageId"] == mine).or_else(|| {
                runs.iter()
                    .find(|r| self.run.is_some() && r["id"].as_str() == self.run.as_deref())
            });
            let Some(run) = run else { return true };
            let ended = self.run(run, mine);
            for p in messages {
                if self.message(p, thread, answer) {
                    return true;
                }
            }
            ended
        } else {
            let event = &v["event"];
            let p = &event["payload"];
            match event["type"].as_str() {
                Some("thread.deleted") => return true,
                Some("run.updated" | "run.created") => self.run(p, mine),
                Some("turn-item.updated") if p["type"] == "user_message" && p["messageId"] == mine => {
                    self.input(p);
                    false
                }
                Some("message.updated") if p["id"] == mine => {
                    self.input(p);
                    false
                }
                Some("message.updated") => return self.message(p, thread, answer),
                _ => false,
            }
        };
        if ended && self.own_run == Some(true) {
            if let Some((id, text)) = self.last.take() {
                self.handed(&id, &text, thread, answer);
            }
        }
        ended || (self.own_run == Some(false) && self.first.is_some())
    }
}

fn write(s: &mut TcpStream, v: Value) -> Option<()> {
    write_client_ws_frame(s, 1, v.to_string().as_bytes()).ok()
}

fn read(s: &mut TcpStream) -> Option<Value> {
    if let Err(err) = s.peek(&mut [0]) {
        if !matches!(
            err.kind(),
            std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
        ) {
            return None;
        }
        write(s, json!({"_tag":"Ping"}))?;
    }
    let mut fragment = None;
    let mut bytes = vec![];
    loop {
        match read_server_ws_frame(s, 64 * 1024 * 1024, &mut fragment, &mut bytes).ok()?? {
            WsMessage::Text(t) => return serde_json::from_str(&t).ok(),
            WsMessage::Binary(b) => return serde_json::from_slice(&b).ok(),
            WsMessage::Ping(b) => write_client_ws_frame(s, 10, &b).ok()?,
            WsMessage::Pong(_) => (),
            WsMessage::Close(..) => return None,
        }
    }
}

fn request(id: &str, tag: &str, payload: Value) -> Value {
    json!({"_tag":"Request","id":id,"tag":tag,"payload":payload,"headers":[]})
}

/// Hands somebody's words to the program a chat runs in. An error means the program never said it has them, and they go the other way.
pub fn go_in(door: &Value, place: &Map<String, Value>, words: &str, answers: impl FnMut(Answer)) -> Result<(), String> {
    match door["speaks"].as_str() {
        Some("t3-orchestration-2") => {
            let thread = door["chat"]
                .as_str()
                .and_then(|name| place.get(name)?.as_str())
                .filter(|s| wake::is_safe_id(s))
                .ok_or("missing thread")?;
            orchestration(door, thread, words, answers)
        }
        _ => Err("unknown door protocol".into()),
    }
}

fn orchestration(door: &Value, thread: &str, words: &str, mut answer: impl FnMut(Answer)) -> Result<(), String> {
    let mine = id("message");
    let dispatch = request(
        "1",
        "orchestration.dispatchCommand",
        json!({
            "type":"message.dispatch","commandId":id("command"),"threadId":thread,"messageId":mine,
            "text":words,"attachments":[],"createdBy":"user","creationSource":"web",
            "deliveryIntent":"auto","dispatchMode":{"type":"start_immediately"}
        }),
    );
    let mut socket = open(door).ok_or("door unavailable")?;
    let sent = now_epoch_ms();
    let mut turn = Turn {
        woken_ms: sent,
        after: sent,
        ..Turn::default()
    };
    let mut retrying = None;
    loop {
        let result = follow(&mut socket, &dispatch, &mut turn, &mut retrying, &mut answer);
        match result {
            Some(End::Refused) => return Err("command refused".into()), // it answers the same command the same way each time
            Some(End::Finished) => return Ok(()),
            None => (),
        }
        // A lost receipt can only be retried with the original command and message ids.
        drop(socket);
        let since = retrying.get_or_insert_with(Instant::now);
        loop {
            if since.elapsed() >= MINUTE * 10 {
                return turn.sequence.map(|_| ()).ok_or_else(|| "no receipt".into());
            }
            std::thread::sleep(Duration::from_millis(if since.elapsed().as_secs() < 2 {
                200
            } else {
                2000
            }));
            if let Some(next) = open(door) {
                socket = next;
                break;
            }
        }
    }
}

enum End {
    Refused,
    Finished,
}

/// A closed socket leaves the command in doubt until the same request gets a receipt.
fn follow(
    socket: &mut TcpStream,
    dispatch: &Value,
    turn: &mut Turn,
    retrying: &mut Option<Instant>,
    answer: &mut impl FnMut(Answer),
) -> Option<End> {
    let thread = dispatch["payload"]["threadId"].as_str()?;
    let mine = dispatch["payload"]["messageId"].as_str()?;
    let subscribe = |seq| {
        request(
            "2",
            "orchestration.subscribeThread",
            json!({"threadId":thread,"afterSequence":seq}),
        )
    };
    // The command's own turn item can precede the subscription cursor.
    let lookup = || {
        let item = format!("turn-item:message:{}", crate::device_sync::percent_encode(mine));
        request(
            "3",
            "orchestration.getTurnItem",
            json!({"threadId":thread,"itemId":item}),
        )
    };
    let first = match turn.sequence {
        None => dispatch.clone(),
        Some(_) if turn.run.is_none() => lookup(),
        Some(seq) => subscribe(seq),
    };
    write(socket, first)?;
    let asked = Instant::now();
    loop {
        let batch = read(socket)?;
        if turn.sequence.is_none() && asked.elapsed() > MINUTE {
            return None; // it is there, but it says nothing about these words
        }
        for packet in batch
            .as_array()
            .map(Vec::as_slice)
            .unwrap_or(std::slice::from_ref(&batch))
        {
            let exit = &packet["exit"];
            match (packet["_tag"].as_str()?, packet["requestId"].as_str()) {
                ("Ping", _) => write(socket, json!({"_tag":"Pong"}))?,
                ("Pong", _) if turn.sequence.is_some() => *retrying = None,
                ("Exit", Some("1")) if turn.sequence.is_none() => {
                    match exit["_tag"].as_str()? {
                        "Failure" => return Some(End::Refused),
                        "Success" => turn.sequence = Some(exit["value"]["sequence"].as_u64()?),
                        _ => return None,
                    }
                    *retrying = None;
                    write(socket, lookup())?;
                }
                ("Exit", Some("3")) => {
                    let item = &exit["value"]["item"];
                    if item["messageId"] == mine {
                        turn.input(item);
                    }
                    write(socket, subscribe(turn.sequence?))?;
                }
                ("Chunk", Some("2")) => {
                    write(socket, json!({"_tag":"Ack","requestId":"2"}))?;
                    *retrying = None;
                    for item in packet["values"].as_array()? {
                        let Some(seq) = item["sequence"].as_u64().or_else(|| item["snapshotSequence"].as_u64()) else {
                            continue;
                        };
                        if Some(seq) <= turn.sequence && item["kind"] != "snapshot" {
                            continue;
                        }
                        turn.sequence = Some(seq);
                        if turn.update(item, thread, mine, answer) {
                            return Some(End::Finished);
                        }
                    }
                }
                ("Exit", Some("2")) => return Some(End::Finished),
                ("Defect", _) => return None,
                _ => (),
            }
        }
    }
}
