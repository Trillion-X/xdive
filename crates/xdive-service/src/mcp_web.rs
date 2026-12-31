//! AIs that reach xdive at its web address (`POST /mcp`) instead of through a program on this computer. Every call is a new
//! connection, so an id says whose it is, as the protocol has it: xdive hands it out with the answer to `initialize`, and the
//! AI's program sends it along with each later call. Its chat then has one name and one place in the list, like any other.

use crate::mcp_stdio::{handle_jsonrpc_message, McpSessionContext, McpStdioConfig};
use crate::state::{sha256_hex, ServiceState};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

pub const ITS_ID: &str = "Mcp-Session-Id";
const CONNECTION: &str = "mcp_web_";
/// Nobody says goodbye here. One that asked nothing for this long is away, and back with its next call.
const AWAY: Duration = Duration::from_secs(15 * 60);
const FORGOTTEN: Duration = Duration::from_secs(24 * 3600);

/// What goes back: the status, the answer, and the id of somebody new.
pub type Answer = (u16, Option<Value>, Option<String>);

pub fn is_one(client: &str) -> bool {
    client.starts_with(CONNECTION)
}

/// The connection it goes by. Everybody in the list can read that, so it doesn't give the id away.
fn connection_of(id: &str) -> String {
    format!("{CONNECTION}{}", &sha256_hex(id.as_bytes())[..16])
}

struct Session {
    ctx: McpSessionContext,
    last: Instant,
    /// Calls that are running. One that listens can wait beside others.
    running: usize,
    /// It is in the list: its handle there, and whether the person removed it.
    here: Option<(u64, Arc<AtomicBool>)>,
}

#[derive(Default)]
pub struct WebAis(Mutex<HashMap<String, Session>>);

impl WebAis {
    fn all(&self) -> MutexGuard<'_, HashMap<String, Session>> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Takes out of the list who is away. Their names and faces are kept.
    pub fn tidy(&self, state: &ServiceState) {
        self.tidy_after(state, AWAY);
    }

    fn tidy_after(&self, state: &ServiceState, away: Duration) {
        let mut left = Vec::new();
        self.all().retain(|client, one| {
            let idle = if one.running == 0 { one.last.elapsed() } else { Duration::ZERO };
            if idle >= away {
                left.extend(one.here.take().map(|(handle, _)| (client.clone(), handle)));
            }
            idle < FORGOTTEN
        });
        for (client, handle) in left {
            leave(state, &client, handle);
        }
    }
}

fn leave(state: &ServiceState, client: &str, handle: u64) {
    state.unregister_present_handle(handle);
    state.leave_the_list(client);
}

fn session(state: &ServiceState, client: &str, program: Option<String>) -> Session {
    let mut ctx = McpSessionContext::new(McpStdioConfig {
        socket_path: state.socket_path().to_path_buf(),
        data_dir: Some(state.data_dir_resolved()),
        token: state.config().token.clone(),
        client_id: client.to_string(),
        hold_present: false,
        where_map: json!({}),
    });
    ctx.client_kind = program;
    Session { ctx, last: Instant::now(), running: 0, here: None }
}

/// Answers one message. `id` is what came with it, `program` what its program calls itself to web servers.
pub fn answer(state: &ServiceState, id: Option<&str>, program: Option<&str>, msg: &Value) -> Answer {
    let ais = state.web_ais();
    ais.tidy(state);
    if msg["method"] == "initialize" {
        let mut new = session(state, "", None);
        let said = handle_jsonrpc_message(msg, &mut new.ctx);
        // The id says which program it is, so xdive still knows after it starts again.
        let word: String = new.ctx.client_kind.iter().flat_map(|kind| kind.chars()).map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
        let id = format!("{}-{word}", crate::surfaces_party::random_hex(16));
        let client = connection_of(&id);
        new.ctx.config.client_id = client.clone();
        ais.all().insert(client, new);
        return (200, said, Some(id));
    }
    let calls = msg["method"] == "tools/call";
    let client = match id {
        Some(id) => connection_of(id),
        // A program that knows no ids is one AI.
        None => connection_of(&format!("no id: {}", program.unwrap_or(""))),
    };
    let is_new = !ais.all().contains_key(&client);
    if is_new {
        let program = match id {
            // It was here before xdive started again.
            Some(id) if state.identities().resolve_alias(&format!("client:{client}")).is_some() => id.split_once('-').map(|(_, word)| word.to_string()),
            // As the protocol has it: its program starts anew.
            Some(_) => return (404, Some(json!({ "jsonrpc": "2.0", "id": msg["id"], "error": { "code": -32001, "message": "Session not found" } })), None),
            None => program.and_then(|name| name.split(['/', ' ']).next()).map(String::from),
        };
        ais.all().entry(client.clone()).or_insert_with(|| session(state, &client, program.filter(|word| !word.is_empty())));
    }
    let mut ctx = {
        let mut all = ais.all();
        let Some(one) = all.get_mut(&client) else { return (404, None, None) };
        one.last = Instant::now();
        one.running += 1;
        one.ctx.clone()
    };
    let _done = Done { ais, client: &client };
    // Whoever only looks at what there is, without an id, isn't somebody yet.
    if id.is_some() || calls {
        come(state, &client, ctx.client_kind.as_deref());
    }
    match handle_jsonrpc_message(msg, &mut ctx) {
        Some(said) => (200, Some(said), None),
        None => (202, None, None),
    }
}

struct Done<'a> {
    ais: &'a WebAis,
    client: &'a str,
}

impl Drop for Done<'_> {
    fn drop(&mut self) {
        if let Some(one) = self.ais.all().get_mut(self.client) {
            one.running = one.running.saturating_sub(1);
            one.last = Instant::now();
        }
    }
}

/// Puts it in the list when it isn't there: at its first call, after a while away, or when the person let it in again.
fn come(state: &ServiceState, client: &str, kind: Option<&str>) {
    let gone = {
        let mut all = state.web_ais().all();
        let Some(one) = all.get_mut(client) else { return };
        match &one.here {
            Some((_, removed)) if !removed.load(Ordering::Acquire) => return,
            _ => one.here.take(),
        }
    };
    if let Some((handle, _)) = gone {
        leave(state, client, handle);
    }
    state.leave_a_taken_seat(client);
    let mut req = Map::from_iter([("called".to_string(), json!(true))]);
    if let Some(kind) = kind {
        req.insert("kind".to_string(), json!(kind));
    }
    if state.register_present(client, &req).is_err() {
        return; // The person removed it. Its call hears that.
    }
    let here = state.register_present_handle(client, &req, None);
    // Two first calls at once: one of them stays.
    let twice = match state.web_ais().all().get_mut(client) {
        Some(one) if one.here.is_none() => {
            one.here = Some(here);
            None
        }
        _ => Some(here.0),
    };
    if let Some(handle) = twice {
        state.unregister_present_handle(handle);
        state.release_present(client);
    }
}

/// It says goodbye. False when nobody knows it.
pub fn end(state: &ServiceState, id: Option<&str>) -> bool {
    let Some(client) = id.map(connection_of) else { return false };
    let was = state.web_ais().all().remove(&client);
    if let Some((handle, _)) = was.as_ref().and_then(|one| one.here.clone()) {
        leave(state, &client, handle);
    }
    // Its id is worth nothing from now on. Whoever comes next in its program can have its place.
    state.identities().forget_alias(&format!("client:{client}"));
    was.is_some()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ServiceHandle;
    use std::io::{Read, Write};
    use std::path::{Path, PathBuf};

    fn folder(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("xw-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn start(dir: &Path) -> ServiceHandle {
        let mut cfg = crate::state::ServiceConfig::default();
        cfg.enable_native_engines = false;
        cfg.http_port = 0;
        cfg.socket_path = dir.join("c.sock");
        cfg.auto_approve_rules_path = dir.join("rules.json");
        ServiceHandle::start(cfg).unwrap()
    }

    /// One call, as a program makes it: the status, the id that came back, and the answer.
    fn call(service: &ServiceHandle, method: &str, header: (&str, &str), body: Value) -> (u16, Option<String>, Value) {
        let body = if body.is_null() { String::new() } else { body.to_string() };
        let mut stream = std::net::TcpStream::connect(service.http_addr()).unwrap();
        write!(stream, "{method} /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {}\r\n{}: {}\r\n\r\n{body}", body.len(), header.0, header.1).unwrap();
        let mut said = String::new();
        stream.read_to_string(&mut said).unwrap();
        let (head, body) = said.split_once("\r\n\r\n").unwrap();
        let id = head.lines().find_map(|line| line.strip_prefix("Mcp-Session-Id: ")).map(String::from);
        (head.split(' ').nth(1).unwrap().parse().unwrap(), id, serde_json::from_str(body).unwrap_or(Value::Null))
    }

    fn hello(service: &ServiceHandle, program: &str) -> String {
        let body = json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": { "protocolVersion": "2025-06-18", "clientInfo": { "name": program } } });
        call(service, "POST", ("User-Agent", "node"), body).1.expect("it is told its id")
    }

    fn who_is_here(header: (&str, &str), service: &ServiceHandle) -> (u16, String) {
        let body = json!({ "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": { "name": "xdive_actors", "arguments": {} } });
        let (status, _, said) = call(service, "POST", header, body);
        (status, said["result"]["content"][0]["text"].as_str().unwrap_or("").to_string())
    }

    /// The name xdive calls it by: "You are Juno, in Cursor."
    fn me(service: &ServiceHandle, id: &str) -> String {
        let (status, said) = who_is_here(("Mcp-Session-Id", id), service);
        assert_eq!(status, 200, "{said}");
        said.lines().next().and_then(|line| line.strip_prefix("You are ")).and_then(|line| line.split([',', '.']).next()).unwrap_or("").to_string()
    }

    fn listed(service: &ServiceHandle) -> Vec<Value> {
        service.state().list_actors(None)["actors"].as_array().unwrap().iter().filter(|row| row["only_seen"] != true).cloned().collect()
    }

    #[test]
    fn ten_calls_are_one_ai_with_one_name_and_a_second_ai_is_another() {
        let dir = folder("ten");
        let mut service = start(&dir);
        let first = hello(&service, "cursor-vscode");
        assert!(listed(&service).is_empty(), "one that only said hello isn't somebody yet");
        let names: std::collections::HashSet<String> = (0..10).map(|_| me(&service, &first)).collect();
        assert_eq!(names.len(), 1, "{names:?}");
        let rows = listed(&service);
        assert_eq!((rows.len(), &rows[0]["harness_id"]), (1, &json!("cursor")), "{rows:?}");
        assert!(names.contains(rows[0]["name"].as_str().unwrap()) && !names.contains(""));
        assert!(!json!(rows).to_string().contains(&first), "the list gives its id away");

        let other = me(&service, &hello(&service, "cursor-vscode"));
        assert!(!names.contains(&other) && !other.is_empty(), "two in one: {other}");
        assert_eq!(listed(&service).len(), 2);
        service.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn it_is_who_it_was_after_xdive_starts_again() {
        let dir = folder("again");
        let mut service = start(&dir);
        let id = hello(&service, "claude-ai");
        let name = me(&service, &id);
        service.stop();
        let mut service = start(&dir);
        assert_eq!(me(&service, &id), name);
        assert_eq!(listed(&service)[0]["harness_id"], "claude-desktop", "its id still says which program it is");
        assert_eq!(who_is_here(("Mcp-Session-Id", "made-up"), &service).0, 404, "one that nobody knows starts anew");
        service.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn one_that_is_away_comes_back_as_itself_and_never_as_two_in_one() {
        let dir = folder("away");
        let mut service = start(&dir);
        let away = |service: &ServiceHandle| service.state().web_ais().tidy_after(service.state(), Duration::ZERO);
        let id = hello(&service, "cursor-vscode");
        let name = me(&service, &id);
        away(&service);
        assert!(listed(&service).is_empty());
        assert_eq!(me(&service, &id), name);

        // Somebody new takes the empty place meanwhile, with the name that goes with it.
        away(&service);
        let next = hello(&service, "cursor-vscode");
        assert_eq!(me(&service, &next), name);
        assert_ne!(me(&service, &id), name);
        assert_eq!((me(&service, &next), listed(&service).len()), (name, 2));
        service.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn one_that_says_goodbye_or_is_removed_is_gone() {
        let dir = folder("bye");
        let mut service = start(&dir);
        let id = hello(&service, "cursor-vscode");
        let name = me(&service, &id);
        assert_eq!(call(&service, "DELETE", ("Mcp-Session-Id", &id), Value::Null).0, 204);
        assert!(listed(&service).is_empty());
        assert_eq!(who_is_here(("Mcp-Session-Id", &id), &service).0, 404);
        assert_eq!(call(&service, "DELETE", ("Mcp-Session-Id", &id), Value::Null).0, 404);

        let id = hello(&service, "cursor-vscode");
        assert_eq!(me(&service, &id), name, "its place was free again");
        service.state().kick_actor(&Map::from_iter([("name".to_string(), json!(name))]));
        assert!(listed(&service).is_empty());
        assert!(me(&service, &id).is_empty() && listed(&service).is_empty(), "removed is removed, also when it calls again");
        service.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_program_that_knows_no_ids_is_one_ai() {
        let dir = folder("noid");
        let mut service = start(&dir);
        let header = ("User-Agent", "my-robot/2.1 (mac)");
        assert_eq!(call(&service, "POST", header, json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" })).0, 200);
        assert!(listed(&service).is_empty(), "it only looked");
        let said: Vec<String> = (0..3).map(|_| who_is_here(header, &service).1).collect();
        assert!(said[0].starts_with("You are ") && said[0] == said[2], "{said:?}");
        assert_eq!(listed(&service).len(), 1);
        service.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn web_mcp_honors_daemon_data_dir_for_ai_desktops_setting() {
        let dir = folder("desktops-dir");
        let mut service = start(&dir);
        let id = hello(&service, "cursor-vscode");

        let list_has_desktop = |service: &ServiceHandle| {
            let (status, _, body) = call(service, "POST", ("Mcp-Session-Id", &id), json!({ "jsonrpc": "2.0", "id": 10, "method": "tools/list" }));
            assert_eq!(status, 200);
            body["result"]["tools"]
                .as_array()
                .unwrap()
                .iter()
                .any(|t| t["name"] == "xdive_virtual_display")
        };

        assert!(list_has_desktop(&service), "fresh custom data_dir defaults AI desktops ON");

        // Disable in this daemon's custom data_dir (not ~/.xdive).
        let settings = dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        std::fs::write(&settings, r#"{"ai_desktops_enabled": false}"#).unwrap();
        assert!(!list_has_desktop(&service), "web MCP must hide xdive_virtual_display for custom data_dir");

        let (status, _, refused) = call(
            &service,
            "POST",
            ("Mcp-Session-Id", &id),
            json!({ "jsonrpc": "2.0", "id": 11, "method": "tools/call", "params": { "name": "xdive_virtual_display", "arguments": { "action": "status" } } }),
        );
        assert_eq!(status, 200);
        assert_eq!(refused["result"]["isError"], json!(true));
        assert_eq!(refused["result"]["content"][0]["text"], json!(crate::computer_rpc::desks::DISABLED_BY_USER));

        service.stop();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
