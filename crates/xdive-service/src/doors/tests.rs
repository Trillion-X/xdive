use super::{get_ready, go_in};
use crate::state::{ServiceConfig, ServiceState};
use crate::ws::{read_ws_frame_ex, write_ws_frame, ws_accept_key, WsFrameEx};
use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::mpsc::{channel, Receiver};
use std::thread;
use std::time::{Duration, Instant};

const WAIT: Duration = Duration::from_secs(5);
const OLD: &str = "2000-01-01T00:00:00.000Z";
const NEW: &str = "2099-01-01T00:00:00.000Z";
const LATER: &str = "2099-01-01T00:00:01.000Z";
const A_MOMENT_BEFORE_NEW: &str = "2098-12-31T23:59:59.984Z";

struct Server {
    listener: TcpListener,
    dir: PathBuf,
    door: Value,
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

impl Server {
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let dir = std::env::temp_dir().join(crate::wake::next_spawn_id());
        fs::create_dir(&dir).unwrap();
        let file = dir.join("address");
        fs::write(
            &file,
            json!({"origin":format!("http://{}",listener.local_addr().unwrap())}).to_string(),
        )
        .unwrap();
        let door = json!({"speaks":"t3-orchestration-2","chat":"T3CODE_THREAD_ID","address":{"file":file,"at":"origin"},
            "key":["/bin/sh","-c","echo issued >> \"$0\"; echo notice; echo mock-bearer",dir.join("calls")]});
        Self { listener, dir, door }
    }

    fn send(&self) -> Receiver<String> {
        let (tx, rx) = channel();
        let door = self.door.clone();
        let place = json!({"T3CODE_THREAD_ID": self.dir.file_name().unwrap().to_str().unwrap()});
        thread::spawn(move || {
            go_in(&door, place.as_object().unwrap(), "the words", |answer| {
                assert!(answer.woken_ms > 0);
                tx.send(answer.text).unwrap();
            })
            .unwrap();
            tx.send("done".into()).unwrap();
        });
        rx
    }

    fn request(&self) -> (TcpStream, String) {
        let until = Instant::now() + WAIT;
        let mut stream = loop {
            if let Ok((s, _)) = self.listener.accept() {
                break s;
            }
            assert!(Instant::now() < until, "no connection");
            thread::sleep(Duration::from_millis(5));
        };
        stream.set_nonblocking(false).unwrap(); // on a Mac it takes that over from the listener
        stream.set_read_timeout(Some(WAIT)).unwrap();
        let mut r = BufReader::new(&mut stream);
        let mut head = String::new();
        while !head.ends_with("\r\n\r\n") {
            assert_ne!(r.read_line(&mut head).unwrap(), 0);
        }
        if head.starts_with("POST ") {
            let mut body = [0; 2];
            r.read_exact(&mut body).unwrap();
            assert_eq!(&body, b"{}");
        }
        (stream, head)
    }

    fn ticket(&self, status: u16) {
        let (mut s, head) = self.request();
        assert!(head.starts_with("POST /api/auth/websocket-ticket "));
        assert!(head.contains("Authorization: Bearer mock-bearer\r\n"));
        let body = if status == 200 {
            r#"{"ticket":"a+b"}"#
        } else {
            "mock-bearer"
        };
        write!(
            s,
            "HTTP/1.1 {status} result\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
    }

    fn open(&self) -> TcpStream {
        self.ticket(200);
        let (mut s, head) = self.request();
        assert!(head.starts_with("GET /ws?wsTicket=a%2Bb&orchestrationProtocol=2 "));
        let key = head
            .lines()
            .find_map(|l| l.strip_prefix("Sec-WebSocket-Key: "))
            .unwrap();
        write!(s,"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {}\r\n\r\n",ws_accept_key(key)).unwrap();
        s
    }

    fn dispatch(&self) -> (TcpStream, Value) {
        let mut s = self.open();
        let req = read(&mut s);
        assert_eq!(req["tag"], "orchestration.dispatchCommand");
        assert_eq!(req["_tag"], "Request");
        let p = &req["payload"];
        assert_eq!(p["threadId"], self.dir.file_name().unwrap().to_str().unwrap());
        assert_eq!(p["text"], "the words");
        assert_eq!(p["createdBy"], "user");
        assert_eq!(p["creationSource"], "web");
        assert_eq!(p["deliveryIntent"], "auto");
        assert_eq!(p["dispatchMode"]["type"], "start_immediately");
        assert_eq!(p["type"], "message.dispatch");
        (s, req)
    }

    fn accepted(&self) -> (TcpStream, Value) {
        let (mut s, req) = self.dispatch();
        write(
            &mut s,
            json!([{"_tag":"Ping"},{"_tag":"Exit","requestId":req["id"],"exit":{"_tag":"Success","value":{"sequence":8}}}]),
        );
        assert_eq!(read(&mut s)["_tag"], "Pong");
        subscribe(&mut s, 8);
        (s, req["payload"]["messageId"].clone())
    }

    fn via_state(&self, modality: &str) -> Value {
        let cfg = ServiceConfig {
            socket_path: self.dir.join("sock"),
            auto_approve_rules_path: self.dir.join("rules"),
            enable_native_engines: false,
            ..Default::default()
        };
        let state = ServiceState::new(cfg);
        state.see_actors(Vec::new());
        state
            .register_present(
                "receiver",
                json!({"name":"Receiver","where":{"T3CODE_THREAD_ID":"thread:test"}})
                    .as_object()
                    .unwrap(),
            )
            .unwrap();
        let rules = json!({"message":"{text}","message_with_metadata":"{text}","routes":[{"id":"local","needs":["T3CODE_THREAD_ID"],"door":self.door,
            "run":["/bin/sh","-c","cat >> \"$0\"", self.dir.join("received")]}]});
        let targets = ["receiver".to_string()];
        state.enqueue_heard_line("the words", &targets);
        state
            .dispatch_with_rules(&targets, "the words", modality, rules, vec![])
            .remove(0)
    }

    fn once_by_command(&self) {
        let until = Instant::now() + WAIT;
        let file = self.dir.join("received");
        while fs::read(&file).unwrap_or_default().is_empty() && Instant::now() < until {
            thread::sleep(Duration::from_millis(10));
        }
        thread::sleep(Duration::from_millis(60));
        assert_eq!(fs::read_to_string(file).unwrap(), "the words");
    }
}

fn read(s: &mut TcpStream) -> Value {
    let Some(WsFrameEx::Text(t)) = read_ws_frame_ex(s).unwrap() else {
        panic!("expected text")
    };
    serde_json::from_str(&t).unwrap()
}
fn write(s: &mut TcpStream, v: Value) {
    write_ws_frame(s, 1, v.to_string().as_bytes()).unwrap();
}
fn subscribe(s: &mut TcpStream, n: u64) {
    let mut r = read(s);
    if r["tag"] == "orchestration.getTurnItem" {
        write(
            s,
            json!({"_tag":"Exit","requestId":r["id"],"exit":{"_tag":"Success","value":{"item":null}}}),
        );
        r = read(s);
    }
    assert_eq!(r["tag"], "orchestration.subscribeThread");
    assert_eq!(r["payload"]["afterSequence"], n);
    assert_eq!(r["id"], "2");
}
fn event(n: u64, kind: &str, p: Value) -> Value {
    json!({"kind":"event","sequence":n,"event":{"type":kind,"payload":p}})
}
fn run(n: u64, id: &Value, status: &str) -> Value {
    event(n, "run.updated", json!({"id":"run","userMessageId":id,"status":status}))
}
fn message(n: u64, text: &str, at: &str) -> Value {
    event(
        n,
        "message.updated",
        json!({"id":text,"text":text,"role":"assistant","runId":"run","createdAt":at,"streaming":false}),
    )
}
fn chunk(s: &mut TcpStream, v: Value) {
    write(s, json!({"_tag":"Chunk","requestId":"2","values":v}));
    assert_eq!(read(s), json!({"_tag":"Ack","requestId":"2"}));
}
fn answers(rx: &Receiver<String>, expected: &[&str]) {
    for word in expected {
        assert_eq!(rx.recv_timeout(WAIT).unwrap(), *word);
    }
}

#[test]
fn the_first_finished_reply_arrives_inside_the_turn() {
    let server = Server::new();
    let rx = server.send();
    let (mut s, id) = server.accepted();
    let mut draft = message(10, "draft", NEW);
    draft["event"]["payload"]["streaming"] = json!(true);
    chunk(
        &mut s,
        json!([run(9, &json!("root"), "running"), draft, message(11, "first", NEW)]),
    );
    answers(&rx, &["first", "done"]);
    assert_ne!(id, Value::Null);
}

#[test]
fn a_reply_started_before_delivery_does_not_count() {
    a_busy_chat_replies(LATER);
}

/// A chat in the middle of its work answered in writing, and nobody heard it: by its program's clock the answer began 16 ms too early.
#[test]
fn a_reply_noted_a_moment_before_its_words_were_taken_in_is_the_answer() {
    a_busy_chat_replies(A_MOMENT_BEFORE_NEW);
}

fn a_busy_chat_replies(at: &str) {
    let server = Server::new();
    let rx = server.send();
    let (mut s, id) = server.accepted();
    let item = |n, status: &str| {
        event(
            n,
            "turn-item.updated",
            json!({"type":"user_message","inputIntent":"steer","messageId":id,"runId":"run","status":status,"completedAt":NEW}),
        )
    };
    chunk(
        &mut s,
        json!([
            item(9, "pending"),
            message(10, "thinking", NEW),
            item(11, "completed"),
            message(12, "old", OLD),
            message(13, "reply", at)
        ]),
    );
    answers(&rx, &["reply", "done"]);
}

#[test]
fn a_new_run_gives_its_first_and_last_once() {
    for many in [true, false] {
        let server = Server::new();
        let rx = server.send();
        let (mut s, id) = server.accepted();
        chunk(&mut s, json!([run(9, &id, "running"), message(10, "first", NEW)]));
        answers(&rx, &["first"]);
        if many {
            chunk(&mut s, json!([message(11, "middle", NEW), message(12, "last", LATER)]));
        }
        chunk(&mut s, json!([run(13, &id, "completed")]));
        if many {
            answers(&rx, &["last"]);
        }
        answers(&rx, &["done"]);
    }
}

#[test]
fn two_lines_share_one_answer() {
    let server = Server::new();
    let a = server.send();
    let (mut one, _) = server.accepted();
    let b = server.send();
    let (mut two, _) = server.accepted();
    let reply = json!([run(9, &json!("root"), "running"), message(10, "answer", NEW)]);
    chunk(&mut one, reply.clone());
    answers(&a, &["answer", "done"]);
    chunk(&mut two, reply);
    answers(&b, &["done"]);
}

#[test]
fn a_lost_receipt_replays_the_same_command() {
    let server = Server::new();
    let rx = server.send();
    let mut stored = std::collections::HashMap::new();
    let (s, req) = server.dispatch();
    stored.insert(req["payload"]["commandId"].clone(), req["payload"].clone());
    drop(s);
    let (mut s, again) = server.dispatch();
    let p = &again["payload"];
    let recorded = stored.entry(p["commandId"].clone()).or_insert_with(|| p.clone());
    assert_eq!(recorded, p);
    assert_eq!(stored.len(), 1);
    write(
        &mut s,
        json!({"_tag":"Exit","requestId":"1","exit":{"_tag":"Success","value":{"sequence":8}}}),
    );
    subscribe(&mut s, 8);
    chunk(
        &mut s,
        json!([run(9, &json!("root"), "running"), message(10, "answer", NEW)]),
    );
    answers(&rx, &["answer", "done"]);
}

#[test]
fn a_lost_stream_resumes_and_can_receive_a_snapshot() {
    let server = Server::new();
    let rx = server.send();
    let (mut s, id) = server.accepted();
    chunk(&mut s, json!([run(9, &id, "running"), message(10, "first", NEW)]));
    answers(&rx, &["first"]);
    drop(s);
    let mut s = server.open();
    subscribe(&mut s, 10);
    chunk(
        &mut s,
        json!([{"kind":"snapshot","snapshotSequence":400,"projection":{
        "runs":[run(11,&id,"completed")["event"]["payload"]],"messages":[
        {"id":id,"role":"user","runId":"run","createdAt":OLD},message(10,"first",NEW)["event"]["payload"],message(12,"last",LATER)["event"]["payload"]]}}]),
    );
    answers(&rx, &["last", "done"]);
}

#[test]
fn missing_file_and_closed_port_fall_back_once() {
    let server = Server::new();
    let file = server.dir.join("address");
    for missing in [true, false] {
        if missing {
            fs::remove_file(&file).unwrap();
        } else {
            let addr = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
            fs::write(&file, json!({"origin":format!("http://{addr}")}).to_string()).unwrap();
        }
        assert!(go_in(
            &server.door,
            json!({"T3CODE_THREAD_ID":"test"}).as_object().unwrap(),
            "words",
            |_| {}
        )
        .is_err());
        assert_eq!(server.via_state("voice")["mode"], "door");
        server.once_by_command();
        fs::remove_file(server.dir.join("received")).unwrap();
    }
}

#[test]
fn refused_keys_are_refreshed_once_and_stay_private() {
    let server = Server::new();
    get_ready(&server.door);
    let receipt = server.via_state("text");
    assert_eq!(receipt["mode"], "door");
    assert!(!receipt.to_string().contains("mock-bearer"));
    server.ticket(401);
    server.ticket(403);
    server.once_by_command();
    thread::scope(|scope| {
        let h = scope.spawn(|| {
            go_in(
                &server.door,
                json!({"T3CODE_THREAD_ID":"test"}).as_object().unwrap(),
                "words",
                |_| {},
            )
        });
        server.ticket(401);
        assert!(!h.join().unwrap().unwrap_err().contains("mock-bearer"));
    });
    assert_eq!(fs::read_to_string(server.dir.join("calls")).unwrap().lines().count(), 2);
}

#[test]
fn outside_addresses_never_get_a_key() {
    let server = Server::new();
    for host in [
        "example.org",
        "127.0.0.1@example.org",
        "[::1]@example.org",
        "127.0.0.1.other",
    ] {
        fs::write(
            server.dir.join("address"),
            json!({"origin":format!("http://{host}:1")}).to_string(),
        )
        .unwrap();
        assert!(go_in(
            &server.door,
            json!({"T3CODE_THREAD_ID":"test"}).as_object().unwrap(),
            "words",
            |_| {}
        )
        .is_err());
    }
    assert!(!server.dir.join("calls").exists());
}

#[test]
fn ai_words_bypass_the_persons_door() {
    let server = Server::new();
    assert_eq!(server.via_state(crate::wake::FROM_AN_AI)["mode"], "wake");
    server.once_by_command();
    assert!(!server.dir.join("calls").exists());
    let rules: Value = serde_json::from_str(include_str!("../../read-data/wake.json")).unwrap();
    assert_eq!(rules["routes"][0]["door"]["speaks"], "t3-orchestration-2");
}

#[test]
fn queued_words_wait_for_their_own_run_even_when_the_previous_one_answers() {
    let server = Server::new();
    let rx = server.send();
    let (mut s, req) = server.dispatch();
    let id = &req["payload"]["messageId"];
    write(
        &mut s,
        json!({"_tag":"Exit","requestId":"1","exit":{"_tag":"Success","value":{"sequence":8}}}),
    );
    let lookup = read(&mut s);
    assert_eq!(lookup["tag"], "orchestration.getTurnItem");
    let encoded = id.as_str().unwrap().replace(':', "%3A");
    assert_eq!(lookup["payload"]["itemId"], format!("turn-item:message:{encoded}"));
    let mut item =
        json!({"type":"user_message","messageId":id,"inputIntent":"queued_turn","runId":"run","status":"pending"});
    write(
        &mut s,
        json!({"_tag":"Exit","requestId":lookup["id"],"exit":{"_tag":"Success","value":{"item":item}}}),
    );
    subscribe(&mut s, 8);
    let mut other = message(9, "previous", NEW);
    other["event"]["payload"]["runId"] = json!("unrelated");
    item["status"] = json!("completed");
    item["completedAt"] = json!(NEW);
    chunk(
        &mut s,
        json!([
            other,
            event(10, "turn-item.updated", item),
            message(11, "answer", LATER),
            run(12, id, "completed")
        ]),
    );
    answers(&rx, &["answer", "done"]);
}
