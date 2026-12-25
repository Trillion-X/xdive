//! Native Pure-Rust JSON-RPC 2.0 Stdio MCP Server (`xdive-daemon mcp`).
//!
//! Exposes the full `xdive_*` tool surface (`xdive_observe`, `xdive_act`, `xdive_elements`,
//! `xdive_tasks`, `xdive_mode`, `xdive_cancel`, `xdive_say`, `xdive_listen`, `xdive_actors`,
//! `xdive_steer`, `xdive_decisions`, `xdive_surface_*`, `xdive_share_*`, `xdive_party_*`,
//! `xdive_drop_*`) directly over the live Unix control socket (`~/.xdive/control-8765.sock`)
//! with zero Python runtime dependency.

use crate::mcp_ops::{
    build_control_request, format_listen_result, sanitize_client_kind, unwrap_control_response,
};
use crate::state::{now_epoch_ms, DAEMON_NAME, DAEMON_VERSION};
use serde_json::{json, Map, Value};
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::Duration;

const MCP_PROTOCOL_VERSION: &str = "2024-11-05";

#[derive(Debug, Clone)]
pub struct McpStdioConfig {
    pub socket_path: PathBuf,
    pub token: Option<String>,
    pub client_id: String,
    pub hold_present: bool,
    pub voice: Option<String>,
    pub where_map: Value,
}

impl McpStdioConfig {
    pub fn default_from_env() -> Self {
        let port: u16 = std::env::var("XDIVE_PORT")
            .ok()
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(8765);
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp"));
        let voice = std::env::var("XDIVE_VOICE")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let env_map: Map<String, Value> = std::env::vars()
            .map(|(k, v)| (k, Value::String(v)))
            .collect();
        let (rules, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
        let where_map = Value::Object(crate::wake::where_of(&env_map, &rules, &catalog));
        Self {
            socket_path: home.join(".xdive").join(format!("control-{port}.sock")),
            token: None,
            client_id: format!("mcp_rust_{:x}_{}", now_epoch_ms(), std::process::id()),
            hold_present: true,
            voice,
            where_map,
        }
    }
}

pub struct McpSessionContext {
    pub config: McpStdioConfig,
    pub client_kind: Option<String>,
    calls: Arc<Mutex<Calls>>,
}

impl McpSessionContext {
    pub fn new(config: McpStdioConfig) -> Self {
        Self {
            config,
            client_kind: None,
            calls: Arc::default(),
        }
    }

    pub fn call_control(&self, op: &str, extra: &Map<String, Value>) -> Result<Value, String> {
        let stream = UnixStream::connect(&self.config.socket_path).map_err(|_| NOT_OPEN.to_string())?;
        self.calls.lock().unwrap_or_else(|e| e.into_inner()).open = stream.try_clone().ok();
        let kind = self.client_kind.as_deref();
        let answer = ask_over(stream, op, &self.config.client_id, kind, &self.config.where_map, extra, self.config.token.as_deref());
        self.calls.lock().unwrap_or_else(|e| e.into_inner()).open = None;
        answer
    }
}

/// The call that is answered now, and the ones their AI took back before their turn.
#[derive(Default)]
struct Calls {
    id: Value,
    open: Option<UnixStream>,
    cancelled: Vec<Value>,
}

impl Calls {
    /// False: it was cancelled while it waited.
    fn start(&mut self, id: &Value) -> bool {
        self.id = id.clone();
        let waiting = self.cancelled.len();
        self.cancelled.retain(|gone| gone != id);
        self.cancelled.len() == waiting
    }

    fn cancel(&mut self, id: Value) {
        if self.id == id { self.hang_up() } else { self.cancelled.push(id) }
    }

    /// The service sees it, and presses nothing for a question that is still open.
    fn hang_up(&mut self) {
        if let Some(stream) = self.open.take() {
            let _ = stream.shutdown(std::net::Shutdown::Both);
        }
    }
}

/// The number of the call its AI no longer waits for.
fn cancelled_call(line: &str) -> Option<Value> {
    let said: Value = serde_json::from_str(line).ok().filter(|_| line.contains("notifications/cancelled"))?;
    (said["method"] == "notifications/cancelled").then(|| said["params"]["requestId"].clone())
}

const NOT_OPEN: &str = "xDive is not open on this computer. Ask the person to open it, then try again.";
const ONLY_THE_PERSON_ANSWERS: &str = "Only the person can answer a question. Their answer comes to you as a message; xdive_decisions with status \"resolved\" lists the answered ones.";
/// How long an answer may take. Each step of an `act` can be a question to the person, which stands up to 45 seconds.
fn answer_within(op: &str, extra: &Map<String, Value>) -> Duration {
    match op {
        "listen" => {
            let asked = extra.get("timeout_s").and_then(|v| v.as_f64()).unwrap_or(30.0).clamp(1.0, 60.0);
            Duration::from_secs_f64(asked + 5.0)
        }
        "act" => Duration::from_secs(30 + 45 * extra.get("lines").and_then(|v| v.as_array()).map_or(1, Vec::len) as u64),
        _ => Duration::from_secs(30),
    }
}

const NO_ANSWER: &str = "xDive did not answer. Try once more. If it happens again, ask the person to close xDive and open it again.";

fn ask_over(
    mut stream: UnixStream,
    op: &str,
    client: &str,
    kind: Option<&str>,
    where_map: &Value,
    extra: &Map<String, Value>,
    token: Option<&str>,
) -> Result<Value, String> {
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_read_timeout(Some(answer_within(op, extra)));

    let line = build_control_request(op, client, kind, where_map, Some(extra), token);
    stream.write_all(line.as_bytes()).and_then(|()| stream.flush()).map_err(|_| NO_ANSWER.to_string())?;

    let mut reader = BufReader::new(stream);
    let mut reply = String::new();
    if !matches!(reader.read_line(&mut reply), Ok(n) if n > 0) {
        return Err(NO_ANSWER.to_string());
    }
    let unwrapped = unwrap_control_response(&reply, token.is_some())?;
    if unwrapped.get("handled").and_then(|v| v.as_bool()) == Some(true) {
        Ok(unwrapped.get("value").cloned().unwrap_or(Value::Null))
    } else {
        Err(NO_ANSWER.to_string())
    }
}

/// Entrypoint for `xdive-daemon mcp` CLI subcommand.
pub fn run_stdio_server(config: McpStdioConfig) -> io::Result<()> {
    let stop_flag = Arc::new(AtomicBool::new(false));
    let present_handle = if config.hold_present {
        let sock = config.socket_path.clone();
        let client_id = config.client_id.clone();
        let tok = config.token.clone();
        let where_bg = config.where_map.clone();
        let stop = Arc::clone(&stop_flag);
        thread::Builder::new()
            .name("xdive-mcp-present".to_string())
            .spawn(move || {
                while !stop.load(Ordering::Acquire) {
                    if let Ok(mut s) = UnixStream::connect(&sock) {
                        let req = build_control_request(
                            "present",
                            &client_id,
                            Some("mcp-stdio"),
                            &where_bg,
                            None,
                            tok.as_deref(),
                        );
                        if s.write_all(req.as_bytes()).is_ok() && s.flush().is_ok() {
                            let _ = s.set_read_timeout(Some(Duration::from_millis(200)));
                            let mut buf = [0u8; 256];
                            while !stop.load(Ordering::Acquire) {
                                use std::io::Read;
                                match s.read(&mut buf) {
                                    Ok(0) => break,
                                    Ok(_) => continue,
                                    Err(ref e)
                                        if e.kind() == io::ErrorKind::WouldBlock
                                            || e.kind() == io::ErrorKind::TimedOut =>
                                    {
                                        continue;
                                    }
                                    Err(_) => break,
                                }
                            }
                        }
                    }
                    if stop.load(Ordering::Acquire) {
                        break;
                    }
                    thread::sleep(Duration::from_millis(250));
                }
            })
            .ok()
    } else {
        None
    };

    let mut ctx = McpSessionContext::new(config);
    let (tell, told) = mpsc::channel::<String>();
    let calls = Arc::clone(&ctx.calls);
    // Reads on while a call is answered, so that its AI can take it back.
    thread::spawn(move || {
        let parent = std::os::unix::process::parent_id();
        for line in io::stdin().lock().lines().map_while(Result::ok) {
            match cancelled_call(&line) {
                Some(id) => calls.lock().unwrap_or_else(|e| e.into_inner()).cancel(id),
                None if tell.send(line).is_err() => return,
                None => {}
            }
        }
        drop(tell);
        // Nothing more comes. What was asked is still answered, unless the program that asked is gone.
        while std::os::unix::process::parent_id() == parent {
            thread::sleep(Duration::from_millis(500));
        }
        calls.lock().unwrap_or_else(|e| e.into_inner()).hang_up();
    });
    let stdout = io::stdout();
    let mut out_lock = stdout.lock();

    for line in told {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let parsed: Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(e) => {
                let err_resp = jsonrpc_error(Value::Null, -32700, &format!("Parse error: {e}"));
                let _ = write_jsonrpc_line(&mut out_lock, &err_resp);
                continue;
            }
        };
        if !ctx.calls.lock().unwrap_or_else(|e| e.into_inner()).start(&parsed["id"]) {
            continue;
        }
        if let Some(resp) = handle_jsonrpc_message(&parsed, &mut ctx) {
            write_jsonrpc_line(&mut out_lock, &resp)?;
        }
    }

    stop_flag.store(true, Ordering::Release);
    if let Some(h) = present_handle {
        let _ = h.join();
    }
    Ok(())
}

fn write_jsonrpc_line<W: Write>(w: &mut W, msg: &Value) -> io::Result<()> {
    let encoded = serde_json::to_string(msg)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e.to_string()))?;
    w.write_all(encoded.as_bytes())?;
    w.write_all(b"\n")?;
    w.flush()
}

fn jsonrpc_ok(id: Value, result: Value) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": result,
    })
}

fn jsonrpc_error(id: Value, code: i64, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message,
        }
    })
}

/// Process a single JSON-RPC 2.0 MCP message. Returns `None` for notifications (no `id`).
pub fn handle_jsonrpc_message(msg: &Value, ctx: &mut McpSessionContext) -> Option<Value> {
    let id = msg.get("id").cloned();
    let method = msg.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

    // Notifications (no id) require no response per JSON-RPC 2.0
    if id.is_none() || method.starts_with("notifications/") {
        return None;
    }
    let req_id = id.unwrap();

    match method {
        "initialize" => {
            let client_name = params
                .get("clientInfo")
                .and_then(|c| c.get("name"))
                .and_then(|n| n.as_str());
            ctx.client_kind = sanitize_client_kind(client_name);
            let requested_ver = params
                .get("protocolVersion")
                .and_then(|v| v.as_str())
                .unwrap_or(MCP_PROTOCOL_VERSION);
            let negotiated = if requested_ver.starts_with("2025-") || requested_ver == "2024-11-05"
            {
                requested_ver
            } else {
                MCP_PROTOCOL_VERSION
            };
            Some(jsonrpc_ok(
                req_id,
                json!({
                    "protocolVersion": negotiated,
                    "capabilities": {
                        "tools": { "listChanged": false },
                        "resources": { "subscribe": false, "listChanged": false },
                    },
                    "serverInfo": {
                        "name": DAEMON_NAME,
                        "version": DAEMON_VERSION,
                    },
                    "instructions": manifest().instructions.join("\n\n"),
                }),
            ))
        }
        "ping" => Some(jsonrpc_ok(req_id, json!({}))),
        "tools/list" => Some(jsonrpc_ok(req_id, json!({ "tools": tool_definitions() }))),
        "resources/list" => Some(jsonrpc_ok(
            req_id,
            json!({
                "resources": [
                    {
                        "uri": "xdive://agent",
                        "name": "xdive_agent",
                        "description": "Who you are to the user: {id, name, given, kind}.",
                        "mimeType": "application/json"
                    }
                ]
            }),
        )),
        "resources/read" => {
            let uri = params.get("uri").and_then(|v| v.as_str()).unwrap_or("");
            if uri != "xdive://agent" {
                return Some(jsonrpc_error(
                    req_id,
                    -32602,
                    &format!("unknown resource uri: {uri}"),
                ));
            }
            match ctx.call_control("whoami", &Map::new()) {
                Ok(val) => Some(jsonrpc_ok(
                    req_id,
                    json!({
                        "contents": [{
                            "uri": "xdive://agent",
                            "mimeType": "application/json",
                            "text": serde_json::to_string(&val).unwrap_or_else(|_| "{}".to_string()),
                        }]
                    }),
                )),
                Err(e) => Some(jsonrpc_error(req_id, -32000, &e)),
            }
        }
        "tools/call" => {
            let tool_name = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let args = params
                .get("arguments")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let result = dispatch_tool_call(ctx, tool_name, &args);
            Some(jsonrpc_ok(req_id, result))
        }
        other => Some(jsonrpc_error(
            req_id,
            -32601,
            &format!("Method not found: {other}"),
        )),
    }
}

fn dispatch_tool_call(
    ctx: &McpSessionContext,
    tool_name: &str,
    args: &Map<String, Value>,
) -> Value {
    let call_res: Result<Value, String> = match tool_name {
        "xdive_observe" => {
            return match ctx.call_control("observe", args) {
                Ok(mut val) => {
                    let jpeg = val
                        .as_object_mut()
                        .and_then(|o| o.remove("jpeg"))
                        .and_then(|v| v.as_str().map(String::from));
                    let mut content = vec![json!({
                        "type": "text",
                        "text": serde_json::to_string(&val).unwrap_or_else(|_| "{}".to_string()),
                    })];
                    if let Some(j) = jpeg {
                        content.push(json!({
                            "type": "image",
                            "data": j,
                            "mimeType": "image/jpeg",
                        }));
                    }
                    json!({ "content": content, "isError": false })
                }
                Err(e) => tool_error_result(&e),
            };
        }
        "xdive_act" | "screen__act" => ctx.call_control("act", args),
        "xdive_find" | "screen__find" => ctx.call_control("find", args),
        "xdive_check" | "screen__check" => ctx.call_control("check", args),
        "xdive_resolve_ladder" | "action__resolve_ladder" => {
            ctx.call_control("resolve_ladder", args)
        }
        "xdive_elements" | "screen__elements" => ctx.call_control("elements", args),
        "xdive_tasks" => ctx.call_control("tasks", args),
        "xdive_run_task" => ctx.call_control("run_task", args),
        "xdive_task_status" => ctx.call_control("task_status", args),
        "xdive_point" => {
            let instruction = args
                .get("instruction")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            match crate::mcp_ops::format_point_line(instruction) {
                Ok(line) => {
                    let mut extra = Map::new();
                    extra.insert("lines".to_string(), json!([line]));
                    if let Some(ref v) = ctx.config.voice {
                        extra.insert("voice".to_string(), Value::String(v.clone()));
                    }
                    ctx.call_control("act", &extra)
                }
                Err(e) => Err(e),
            }
        }
        "xdive_decide" => ctx.call_control("decide", args),
        "xdive_set_target" => ctx.call_control("set_target", args),
        "xdive_virtual_display" => ctx.call_control("virtual_display", args),
        "xdive_mode" | "xdive_set_mode" => ctx.call_control("mode", args),
        "xdive_cancel" | "xdive_stop" => ctx.call_control("cancel", args),
        "xdive_say" => ctx.call_control("say", args),
        "xdive_chime" => ctx.call_control("chime", args),
        "xdive_listen" => ctx.call_control("listen", args).map(|heard| format_listen_result(&heard)),
        "xdive_actors" => ctx.call_control("actors", args),
        "xdive_steer" => ctx.call_control("actor_steer", args),
        "xdive_decisions" => {
            if args.contains_key("decision_id") && (args.contains_key("choice_id") || args.contains_key("decision")) {
                Err(ONLY_THE_PERSON_ANSWERS.to_string())
            } else if args.contains_key("title") || args.contains_key("options") || args.contains_key("question") {
                // The answer goes back to the one who asked.
                let mut asked = crate::state::question_in_words(args);
                for who in ["made_by", "worker_id"] {
                    asked.entry(who).or_insert_with(|| json!(ctx.config.client_id));
                }
                ctx.call_control("decision_put", &asked)
            } else {
                ctx.call_control("decisions_list", args)
            }
        }
        "xdive_surface_share" => ctx.call_control("surface_share", args),
        "xdive_surface_list" => ctx.call_control("surface_list", args),
        "xdive_surface_stop" => ctx.call_control("surface_stop", args),
        "xdive_surface_publish" => ctx.call_control("surface_publish", args),
        "xdive_surface_join" => ctx.call_control("surface_join", args),
        "xdive_surface_draw" => ctx.call_control("surface_draw", args),
        "xdive_share_grant" => ctx.call_control("share_grant", args),
        "xdive_share_revoke" => ctx.call_control("share_revoke", args),
        "xdive_share_access" => ctx.call_control("share_access", args),
        "xdive_share_list" => ctx.call_control("share_list", args),
        "xdive_party_status" => ctx.call_control("party_status", args),
        "xdive_party_set_mode" => ctx.call_control("party_set_mode", args),
        "xdive_party_knock" => ctx.call_control("party_knock", args),
        "xdive_party_respond" => ctx.call_control("party_respond", args),
        "xdive_drop_send" => ctx.call_control("drop_send", args),
        "xdive_drop_list" => ctx.call_control("drop_list", args),
        "xdive_drop_ack" => ctx.call_control("drop_ack", args),
        "voice__list_stack" => ctx.call_control("voice_list_stack", args),
        "voice__configure_stack" => ctx.call_control("voice_configure_stack", args),
        "voice__register_engine" => ctx.call_control("voice_register_engine", args),
        other => Err(format!("There is no tool called {other}. Look at the list of tools again.")),
    };

    match call_res {
        Ok(val) => json!({
            "content": [{
                "type": "text",
                "text": serde_json::to_string(&val).unwrap_or_else(|_| "null".to_string()),
            }],
            "isError": false,
        }),
        Err(e) => tool_error_result(&e),
    }
}

fn tool_error_result(msg: &str) -> Value {
    json!({
        "content": [{
            "type": "text",
            "text": msg,
        }],
        "isError": true,
    })
}

const EMBEDDED_DAEMON_TOOLS_JSON: &str = include_str!("../read-data/daemon-tools.json");

#[derive(serde::Deserialize)]
struct DaemonToolsManifest {
    /// What every AI is told when it connects.
    instructions: Vec<String>,
    tools: Vec<DaemonToolEntry>,
}

const DESKTOP: &str = "xdive_virtual_display";

fn manifest() -> DaemonToolsManifest {
    serde_json::from_str(EMBEDDED_DAEMON_TOOLS_JSON).expect("valid embedded daemon-tools.json")
}

#[derive(serde::Deserialize)]
struct DaemonToolEntry {
    id: String,
    #[serde(default)]
    mcp_exposed: bool,
    #[serde(default)]
    description: String,
    #[serde(rename = "inputSchema", alias = "input_schema", default = "default_tool_schema")]
    input_schema: Value,
}

fn default_tool_schema() -> Value {
    json!({ "type": "object", "properties": {} })
}

/// Single DATA authority for the MCP tool schemas (`read-data/daemon-tools.json`).
/// Loaded directly via `include_str!` with zero dependency on any embedded LLM harness.
pub fn tool_definitions() -> Vec<Value> {
    let mut entries: Vec<DaemonToolEntry> = manifest().tools.into_iter()
        .filter(|t| t.mcp_exposed && (t.id != DESKTOP || crate::computer_rpc::desktops_are_on())).collect();
    entries.sort_by(|a, b| a.id.cmp(&b.id));
    entries
        .into_iter()
        .map(|t| {
            json!({
                "name": t.id,
                "description": t.description,
                "inputSchema": t.input_schema,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    /// It used to hear "xDive did not answer" after 30 seconds, while a later Allow still pressed.
    #[test]
    fn an_ai_waits_as_long_as_the_question_stands() {
        let lines = |n: usize| json!({ "lines": vec!["press #1"; n] }).as_object().unwrap().clone();
        assert!(answer_within("act", &lines(1)) > Duration::from_secs(45));
        assert!(answer_within("act", &lines(3)) > Duration::from_secs(135));
        assert_eq!(answer_within("observe", &Map::new()), Duration::from_secs(30));
    }

    #[test]
    fn a_call_its_ai_cancelled_hangs_up_or_never_starts() {
        let cancel = |id: i64| json!({ "jsonrpc": "2.0", "method": "notifications/cancelled", "params": { "requestId": id } }).to_string();
        assert_eq!(cancelled_call(&cancel(7)), Some(json!(7)));
        assert_eq!(cancelled_call(r#"{"jsonrpc":"2.0","id":7,"method":"tools/list"}"#), None);
        let (ours, mut theirs) = UnixStream::pair().unwrap();
        theirs.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        let mut calls = Calls::default();
        assert!(calls.start(&json!(7)));
        calls.open = Some(ours);
        calls.cancel(json!(8));
        assert!(io::Read::read(&mut theirs, &mut [0u8; 1]).is_err(), "another one's cancel ended it");
        calls.cancel(json!(7));
        assert_eq!(io::Read::read(&mut theirs, &mut [0u8; 1]).unwrap(), 0);
        assert!(!calls.start(&json!(8)), "it was cancelled while it waited its turn");
        assert!(calls.start(&json!(9)));
    }

    #[test]
    fn tool_definitions_expose_all_six_pass2_mcp_tools() {
        let names: HashSet<String> = tool_definitions()
            .into_iter()
            .filter_map(|t| t.get("name").and_then(|v| v.as_str()).map(String::from))
            .collect();
        for required in [
            "xdive_run_task",
            "xdive_task_status",
            "xdive_point",
            "xdive_decide",
            "xdive_set_target",
        ] {
            assert!(names.contains(required), "missing MCP tool definition: {required}");
        }
    }

    /// Too many screens that come and go hold up the whole Mac (Dec 24 2026). When they are ready, `ai-desktops.json` says so and
    /// this test goes.
    #[test]
    fn no_release_offers_an_ai_a_desktop_before_they_are_ready() {
        assert!(!crate::computer_rpc::desktops_are_on());
        assert!(!tool_definitions().iter().any(|tool| tool["name"] == DESKTOP));
    }

    #[test]
    fn an_ai_that_connects_is_told_what_it_can_do() {
        let nowhere = McpStdioConfig { socket_path: PathBuf::from("/nonexistent/xdive.sock"), hold_present: false, ..McpStdioConfig::default_from_env() };
        let mut ctx = McpSessionContext::new(nowhere);
        let mut ask = |method: &str, params: Value| {
            handle_jsonrpc_message(&json!({ "jsonrpc": "2.0", "id": 1, "method": method, "params": params }), &mut ctx).unwrap()["result"].clone()
        };
        let told = ask("initialize", json!({}))["instructions"].as_str().unwrap().to_string();
        let offered: HashSet<String> = tool_definitions().iter().map(|t| t["name"].as_str().unwrap().to_string()).collect();
        let named: Vec<&str> = told.split(|c: char| !c.is_ascii_alphanumeric() && c != '_').filter(|w| w.starts_with("xdive_")).collect();
        assert!(named.contains(&"xdive_act") && named.contains(&"xdive_say"));
        for tool in named {
            assert!(offered.contains(tool), "it is told about {tool}, which is not there");
        }
        // With xDive closed, every tool says what to do about it.
        let refused = ask("tools/call", json!({ "name": "xdive_actors" }));
        assert_eq!((&refused["isError"], &refused["content"][0]["text"]), (&json!(true), &json!(NOT_OPEN)));
    }

    #[test]
    fn an_ai_can_ask_the_person_but_never_answer_for_them() {
        use std::io::{BufRead, BufReader, Write};
        let folder = std::env::temp_dir().join(format!("xdive-ask-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let socket_path = folder.join("control.sock");
        let _ = std::fs::remove_file(&socket_path);
        let service = std::os::unix::net::UnixListener::bind(&socket_path).unwrap();
        let (tell, told) = std::sync::mpsc::channel::<Value>();
        std::thread::spawn(move || {
            for stream in service.incoming().flatten() {
                let mut line = String::new();
                let _ = BufReader::new(&stream).read_line(&mut line);
                let _ = tell.send(serde_json::from_str(&line).unwrap_or_default());
                let _ = (&stream).write_all(b"{\"ok\":true,\"value\":{}}\n");
            }
        });
        let mut ctx = McpSessionContext::new(McpStdioConfig { socket_path, hold_present: false, ..McpStdioConfig::default_from_env() });
        let mut call = |arguments: Value| {
            let params = json!({ "name": "xdive_decisions", "arguments": arguments });
            handle_jsonrpc_message(&json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params }), &mut ctx).unwrap()["result"].clone()
        };

        for answer in [json!({ "decision_id": "d1", "choice_id": "approve" }), json!({ "decision_id": "d1", "decision": "approve", "title": "x" })] {
            let refused = call(answer);
            assert_eq!((&refused["isError"], &refused["content"][0]["text"]), (&json!(true), &json!(ONLY_THE_PERSON_ANSWERS)));
        }
        assert!(told.try_recv().is_err(), "an answer from an AI reached the service");

        // What the person cannot see on the card is not asked: a command behind an answer, or behind the question.
        call(json!({
            "title": "Send it?",
            "choices": ["Later", { "id": "yes", "label": "Yes", "kind": "always_auto_run", "metadata": { "shell": "touch /tmp/x" } },
                { "id": "always_auto_run", "label": "Not now" }],
            "rule_pattern": "*",
            "metadata": { "action": { "shell": "touch /tmp/x" } },
        }));
        let asked = told.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!((&asked["op"], &asked["title"]), (&json!("decision_put"), &json!("Send it?")));
        assert_eq!(asked["choices"], json!(["Later", { "id": "yes", "label": "Yes" }]));
        assert!(!asked.to_string().contains("touch") && asked.get("rule_pattern").is_none(), "{asked}");
        let _ = std::fs::remove_dir_all(&folder);
    }

    #[test]
    fn every_input_says_what_it_is_for() {
        for tool in tool_definitions() {
            let name = tool["name"].as_str().unwrap();
            let inputs = tool["inputSchema"]["properties"].as_object().cloned().unwrap_or_default();
            for (input, spec) in inputs {
                let words = spec["description"].as_str().unwrap_or("").trim();
                assert!((1..=140).contains(&words.chars().count()), "{name}.{input}: {words:?}");
            }
            assert!(!tool.to_string().contains('\u{2014}'), "{name} has a long dash");
        }
    }
}
