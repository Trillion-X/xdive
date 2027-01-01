//! Native Pure-Rust JSON-RPC 2.0 Stdio MCP Server (`xdive-service mcp`).
//!
//! Discover current actions and submit one over the same permission-checked connection.

use crate::mcp_ops::{
    build_control_request, sanitize_client_kind, unwrap_control_response,
};
use crate::state::{now_unix_ms, SERVICE_NAME, SERVICE_VERSION};
use serde_json::{json, Map, Value};
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const MCP_PROTOCOL_VERSION: &str = "2024-11-05";

#[derive(Debug, Clone)]
pub struct McpStdioConfig {
    pub socket_path: PathBuf,
    /// Optional explicit user data directory (e.g. from `ServiceState::data_dir_resolved()` or tests).
    /// When `None`, resolves live from `desks::default_data_dir()` (`$XDIVE_DATA_DIR` or `~/.xdive`).
    pub data_dir: Option<PathBuf>,
    pub token: Option<String>,
    pub client_id: String,
    pub hold_present: bool,
    pub where_map: Value,
}

impl McpStdioConfig {
    pub fn data_dir_resolved(&self) -> PathBuf {
        self.data_dir
            .clone()
            .unwrap_or_else(crate::computer_rpc::desks::default_data_dir)
    }

    pub fn default_from_env() -> Self {
        let port: u16 = std::env::var("XDIVE_PORT")
            .ok()
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(8765);
        let data_dir = crate::computer_rpc::desks::default_data_dir();
        let env_map: Map<String, Value> = std::env::vars()
            .map(|(k, v)| (k, Value::String(v)))
            .collect();
        let (rules, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
        let where_map = Value::Object(crate::wake::where_of(&env_map, &rules, &catalog));
        Self {
            socket_path: data_dir.join(format!("control-{port}.sock")),
            data_dir: None,
            token: None,
            client_id: format!("mcp_rust_{:x}_{}", now_unix_ms(), std::process::id()),
            hold_present: true,
            where_map,
        }
    }

    /// For a command that an AI runs in its shell (`by_hand.rs`). Nobody around it is known: then the command is who is connected.
    pub fn of_the_ai_around() -> Self {
        let config = Self::default_from_env();
        let ai = crate::chats::connection_of_the_ai_around(std::process::id(), &config.where_map);
        Self { hold_present: false, client_id: ai.unwrap_or(config.client_id), ..config }
    }
}

#[derive(Clone)]
pub struct McpSessionContext {
    pub config: McpStdioConfig,
    pub client_kind: Option<String>,
    /// How a program that holds many chats says in each call which one is asking: `("CODEX_SESSION_ID", "threadId")`.
    call_keys: Vec<(String, String)>,
    /// What the calls said so far. Said again when xdive starts anew.
    chat: Arc<Mutex<Map<String, Value>>>,
    /// It has called xdive, so it is in the list, also when xdive starts anew.
    pub(crate) called: Arc<AtomicBool>,
    /// xdive is just getting to know it. Its calls wait for that, so whoever makes them has a name.
    comes: Arc<AtomicBool>,
    calls: Arc<Mutex<Calls>>,
}

impl McpSessionContext {
    pub fn new(config: McpStdioConfig) -> Self {
        let (_, catalog) = crate::wake::load_runtime_rules_and_catalog(None);
        let keys = catalog.iter().filter_map(|row| row["session_call_keys"].as_object()).flatten();
        Self {
            config,
            client_kind: None,
            call_keys: keys.filter_map(|(word, key)| Some((word.clone(), key.as_str()?.to_string()))).collect(),
            chat: Arc::default(),
            called: Arc::default(),
            comes: Arc::default(),
            calls: Arc::default(),
        }
    }

    /// Tells xdive which chat this is, as soon as a call says so.
    fn tell_its_chat(&self, meta: &Value) {
        let chat: Map<String, Value> = self.call_keys.iter().filter_map(|(word, key)| Some((word.clone(), Value::from(meta[key].as_str()?)))).collect();
        if chat.is_empty() || *self.chat.lock().unwrap_or_else(|e| e.into_inner()) == chat {
            return;
        }
        if self.call_control("whoami", &Map::from_iter([("chat".to_string(), Value::Object(chat.clone()))])).is_ok() {
            *self.chat.lock().unwrap_or_else(|e| e.into_inner()) = chat;
        }
    }

    /// Tells xdive that this AI is here. It is, for as long as what comes back stays open.
    pub(crate) fn come(&self) -> Result<UnixStream, String> {
        let mut stream = UnixStream::connect(&self.config.socket_path).map_err(|why| out_of_reach(&why))?;
        let said = Map::from_iter([
            ("chat".to_string(), Value::Object(self.chat.lock().unwrap_or_else(|e| e.into_inner()).clone())),
            ("called".to_string(), Value::Bool(self.called.load(Ordering::Acquire))),
        ]);
        let kind = self.client_kind.as_deref().or(Some("mcp-stdio"));
        let request = build_control_request("present", &self.config.client_id, kind, &self.config.where_map, Some(&said), self.config.token.as_deref());
        stream.write_all(request.as_bytes()).and_then(|()| stream.flush()).map_err(|_| NO_ANSWER.to_string())?;
        Ok(stream)
    }

    fn wait_until_here(&self) {
        let until = Instant::now() + Duration::from_secs(2);
        while self.comes.load(Ordering::Acquire) && Instant::now() < until {
            thread::sleep(Duration::from_millis(5));
        }
    }

    pub fn call_control(&self, op: &str, extra: &Map<String, Value>) -> Result<Value, String> {
        self.called.store(true, Ordering::Release);
        self.wait_until_here();
        let stream = UnixStream::connect(&self.config.socket_path).map_err(|why| out_of_reach(&why))?;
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
const IN_A_SANDBOX: &str = "Your program keeps its commands in a sandbox, and xDive is outside of it. Run this again outside the sandbox. If the person is asked, they can say yes.";
const NO_ANSWER: &str = "xDive did not answer. Try once more. If it happens again, ask the person to close xDive and open it again.";

/// Why nobody opened the door.
fn out_of_reach(why: &io::Error) -> String {
    if why.kind() == io::ErrorKind::PermissionDenied { IN_A_SANDBOX } else { NOT_OPEN }.to_string()
}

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
    let timeout = match op {
        "listen" => {
            let req_s = extra
                .get("timeout_s")
                .and_then(|v| v.as_f64())
                .unwrap_or(30.0)
                .clamp(1.0, 60.0);
            Duration::from_secs_f64(req_s + 5.0)
        }
        // It may wait a minute for something to change.
        "observe" => Duration::from_secs(75),
        // A question may wait its turn before the person has time to answer.
        "tool_exec" | "act" | "mark" | "virtual_display" | "may_i" => Duration::from_secs(600),
        // It answers when the last word was said.
        "say" => Duration::from_secs(120),
        _ => Duration::from_secs(30),
    };
    let _ = stream.set_read_timeout(Some(timeout));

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

/// Tells xdive that this AI is here, for as long as it is.
pub(crate) fn stay_present(ctx: &McpSessionContext, stop: &Arc<AtomicBool>) -> Option<thread::JoinHandle<()>> {
    let (ctx, stop) = (ctx.clone(), Arc::clone(stop));
    ctx.comes.store(true, Ordering::Release);
    thread::Builder::new()
        .name("xdive-mcp-present".to_string())
        .spawn(move || {
            while !stop.load(Ordering::Acquire) {
                ctx.comes.store(true, Ordering::Release);
                if let Ok(s) = ctx.come() {
                    let _ = s.set_read_timeout(Some(Duration::from_millis(200)));
                    let mut reader = BufReader::new(s);
                    let mut line = String::new();
                    while !stop.load(Ordering::Acquire) {
                        match reader.read_line(&mut line) {
                            Ok(0) => break,
                            Ok(_) => {
                                ctx.comes.store(false, Ordering::Release);
                                line.clear();
                            }
                            Err(ref e) if e.kind() == io::ErrorKind::WouldBlock || e.kind() == io::ErrorKind::TimedOut => continue,
                            Err(_) => break,
                        }
                    }
                }
                ctx.comes.store(false, Ordering::Release);
                if stop.load(Ordering::Acquire) {
                    break;
                }
                thread::sleep(Duration::from_millis(250));
            }
        })
        .ok()
}

/// Entrypoint for `xdive-service mcp` CLI subcommand.
pub fn run_stdio_server(config: McpStdioConfig) -> io::Result<()> {
    crate::live_pictures::somebody_waits(); // all this program does is hand answers to an AI
    let stop_flag = Arc::new(AtomicBool::new(false));
    let mut present_handle = None;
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
        // Its first message says which program it is.
        if ctx.config.hold_present && present_handle.is_none() && parsed["method"] == "initialize" {
            present_handle = stay_present(&ctx, &stop_flag);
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
                        "name": SERVICE_NAME,
                        "version": SERVICE_VERSION,
                    },
                    "instructions": crate::shared_tools::MODEL_INSTRUCTIONS,
                }),
            ))
        }
        "ping" => Some(jsonrpc_ok(req_id, json!({}))),
        "tools/list" => {
            Some(jsonrpc_ok(req_id, json!({ "tools": tool_definitions() })))
        }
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
            ctx.tell_its_chat(&params["_meta"]);
            let result = match (tool_name, params.get("arguments")) {
                (_, Some(value)) if !value.is_object() => tool_error_result("Expected an object."),
                ("observe" | "act", _) => interact(ctx, tool_name, &args),
                _ => tool_error_result("This tool is unavailable. Use observe to see the current actions."),
            };
            Some(jsonrpc_ok(req_id, result))
        }
        other => Some(jsonrpc_error(
            req_id,
            -32601,
            &format!("Method not found: {other}"),
        )),
    }
}

/// Does what a tool is for: its row in `tools.json` names the op, and what goes with it whatever the AI says.
pub(crate) fn dispatch_tool_call(ctx: &McpSessionContext, tool_name: &str, args: &Map<String, Value>) -> Value {
    if tool_name == DESKTOP && !crate::computer_rpc::desks::are_on_in(&ctx.config.data_dir_resolved()) {
        return tool_error_result(crate::computer_rpc::desks::DISABLED_BY_USER);
    }
    if manifest().find(tool_name).is_none() {
        // A chat that was open before an update still has the old name in its list.
        let instead = manifest().moved.get(tool_name).cloned();
        return tool_error_result(&instead.unwrap_or_else(|| format!("There is no tool called {tool_name}. Look at the list of tools again.")));
    }
    let request = Map::from_iter([
        ("tool".into(), json!(tool_name)),
        ("arguments".into(), Value::Object(args.clone())),
    ]);
    match ctx.call_control("tool_exec", &request) {
        Ok(content) => content,
        Err(why) if tool_name == MAY_I => json!({
            "content": [{"type":"text","text":json!({"behavior":"deny","message":why}).to_string()}],
            "isError":false
        }),
        Err(why) => tool_error_result(&why),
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

pub(crate) use crate::shared_tools::{
    catalog as manifest, ToolEntry as ServiceToolEntry, MAY_I_TOOL_NAME as MAY_I,
    VIRTUAL_DISPLAY_TOOL_NAME as DESKTOP,
};

/// Convert a saved catalog once. Leave the original available to the previous release on rollback.
pub(crate) fn migrate_saved_catalog(data_dir: &Path) -> Result<(), String> {
    let folder = data_dir.join("catalog");
    let target = folder.join("tools.json");
    if target.exists() {
        return Ok(());
    }
    let old = folder.join("daemon-tools.json"); // OP-W5 catalog migration.
    let source = match std::fs::read_to_string(&old) {
        Ok(source) => source,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(err) => return Err(format!("cannot read {}: {err}", old.display())),
    };
    let mut catalog: Value = serde_json::from_str(&source).map_err(|err| err.to_string())?;
    let tools = catalog["tools"].as_array_mut().ok_or("catalog has no tools array")?;
    for tool in tools {
        let fields = tool.as_object_mut().ok_or("catalog tool is not an object")?;
        if let Some(action) = fields.remove("daemon_op") { // OP-W5 catalog migration.
            fields.entry("service_action").or_insert(action);
        }
        if !fields.get("service_action").is_some_and(Value::is_string) {
            return Err("catalog tool has no service action".into());
        }
    }
    let converted = serde_json::to_string_pretty(&catalog).map_err(|err| err.to_string())?;
    crate::harness_attach::atomic_create_text(&target, &converted, 0o600)
}


pub(crate) fn tools_for(we_run_it: bool) -> impl Iterator<Item = &'static ServiceToolEntry> {
    let desktops_on = crate::computer_rpc::desks::are_on();
    manifest().tools.iter().filter(move |tool| (we_run_it || tool.id != MAY_I) && (tool.id != DESKTOP || desktops_on))
}

pub fn tool_definitions() -> Vec<Value> {
    vec![
        json!({"name":"observe","description":"Read identity and actions, inspect an action, or use source screen for a permitted Mac picture before a native event.",
            "inputSchema":{"type":"object","properties":{"source":{"type":"string","enum":["screen"],"description":"Read the permitted Mac screen for one native event."},"action":{"type":"string","minLength":1,"description":"An action listed by observe."}},"additionalProperties":false},
            "annotations":{"readOnlyHint":true,"destructiveHint":false}}),
        json!({"name":"act","description":"Send one native event after observing the screen, or perform a listed action with input. Permissions and confirmation still apply.",
            "inputSchema":{"type":"object","properties":{"event":{"type":"object","description":"Use kind move or click with x,y. drag adds x2,y2. scroll adds dx,dy. key takes combo. text takes text. Top-left pixels."},"action":{"type":"string","minLength":1,"description":"An action listed by observe."},"input":{"type":"object","description":"Fields for this action, as shown by observe."}},"additionalProperties":false},
            "annotations":{"readOnlyHint":false,"destructiveHint":true}}),
    ]
}

fn activity(tool: &ServiceToolEntry) -> &str {
    tool.service_action.strip_suffix("_{do}").unwrap_or(&tool.service_action)
}

fn interact(ctx: &McpSessionContext, method: &str, args: &Map<String, Value>) -> Value {
    let inspect = method == "observe";
    // Managed permission callbacks have no action. The service alone verifies the
    // requesting program and asks the person. This path never executes its input.
    if !inspect && !args.contains_key("action") && args.contains_key("tool_name") && args.contains_key("tool_use_id") {
        return dispatch_tool_call(ctx, MAY_I, args);
    }
    let desktop = crate::computer_rpc::desks::are_on_in(&ctx.config.data_dir_resolved());
    let limited = std::env::var_os("XDIVE_UNASKED_ONLY").is_some();
    let answer = resolve(method, args, |t| (!limited || t.unasked) && (desktop || t.id != DESKTOP), || {
        ctx.call_control("whoami", &Map::new())
    });
    match answer {
        Ok(Request::Perform(tool, input)) => dispatch_tool_call(ctx, &tool.id, input),
        Ok(Request::State(value)) => json!({"content":[{"type":"text","text":value.to_string()}],"isError":false}),
        Err(why) => tool_error_result(&why),
    }
}

pub(crate) enum Request<'a> {
    State(Value),
    Perform(&'static ServiceToolEntry, &'a Map<String, Value>),
}

/// Resolve a model request before dispatch. The caller supplies the current scope,
/// never an operation, identity or authorization from inside the submitted input.
pub(crate) fn resolve<'a>(
    method: &str, args: &'a Map<String, Value>, allowed: impl Fn(&ServiceToolEntry) -> bool,
    identity: impl FnOnce() -> Result<Value, String>,
) -> Result<Request<'a>, String> {
    let inspect = match method {
        "observe" => true,
        "act" => false,
        _ => return Err(format!("Unknown tool {method}. Use observe or act.")),
    };
    if args.contains_key("source") || args.contains_key("event") {
        if args.len() != 1 || !(if inspect { args.get("source") == Some(&json!("screen")) } else { args.get("event").is_some_and(Value::is_object) }) {
            return Err("Choose one screen observation or one native event.".into());
        }
        let tool = manifest().tools.iter().find(|t| t.service_action == method && allowed(t)).ok_or("Action unavailable.")?;
        return Ok(Request::Perform(tool, args));
    }
    if args.keys().any(|key| key != "action" && (inspect || key != "input")) {
        return Err("Unexpected field. Use observe to check the action.".into());
    }
    let mut actions = manifest().tools.iter().filter(|t| t.id != MAY_I && allowed(t));
    if inspect && !args.contains_key("action") {
        let names: Vec<_> = actions.map(activity).collect();
        return Ok(Request::State(json!({"self":identity()?,"actions":names})));
    }
    let action = args.get("action").and_then(Value::as_str).ok_or("Choose an action from observe.")?;
    let Some(tool) = actions.find(|t| activity(t) == action) else {
        return Err(if action == "virtual_display" { crate::computer_rpc::desks::DISABLED_BY_USER } else { "Action unavailable. Check observe." }.into());
    };
    if inspect {
        return Ok(Request::State(json!({"action":action,"description":tool.description,"input":tool.input_schema})));
    }
    let input = args.get("input").and_then(Value::as_object).ok_or("Supply an input object.")?;
    Ok(Request::Perform(tool, input))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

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
    fn ai_desktops_tool_defaults_on_and_follows_user_capabilities_settings_live() {
        let dir = std::env::temp_dir().join(format!("xdive-mcp-desktops-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let settings = dir.join(crate::memory_store::DEFAULT_CAPABILITIES_SETTINGS_FILENAME);
        let mut ctx = McpSessionContext::new(McpStdioConfig {
            socket_path: PathBuf::from("/nonexistent/xdive.sock"),
            data_dir: Some(dir.clone()),
            hold_present: false,
            ..McpStdioConfig::default_from_env()
        });

        let has_desktop_tool = |ctx: &mut McpSessionContext| {
            let list = handle_jsonrpc_message(&json!({ "id": 1, "method": "tools/call", "params":{"name":"observe","arguments":{"action":"virtual_display"}} }), ctx).unwrap();
            list["result"]["isError"] == false
        };

        // Fresh user: no file yet -> default ON (true), tool exposed.
        assert!(crate::computer_rpc::desks::are_on_in(&dir));
        assert!(has_desktop_tool(&mut ctx));

        // User explicitly turns AI desktops OFF in capabilities-settings.json -> tool hidden AND dispatch_tool_call returns DISABLED_BY_USER.
        std::fs::write(&settings, r#"{"ai_desktops_enabled": false}"#).unwrap();
        assert!(!crate::computer_rpc::desks::are_on_in(&dir));
        assert!(!has_desktop_tool(&mut ctx));
        let refused = dispatch_tool_call(&ctx, DESKTOP, &Map::new());
        assert_eq!(refused["isError"], json!(true));
        assert_eq!(refused["content"][0]["text"], json!(crate::computer_rpc::desks::DISABLED_BY_USER));

        // An invalid settings file cannot re-expose the tool.
        for raw in [r#"{"ai_desktops_enabled": fal"#, r#"{"ai_desktops_enabled": "false"}"#, r#"{"ai_desktops_enabled": 0}"#, r#"{"ai_desktops_enabled": null}"#] {
            std::fs::write(&settings, raw).unwrap();
            assert!(!crate::computer_rpc::desks::are_on_in(&dir), "fail closed for `{raw}`");
            assert!(!has_desktop_tool(&mut ctx), "tool stays hidden for `{raw}`");
        }

        // User turns AI desktops back ON -> tool exposed again live.
        std::fs::write(&settings, r#"{"ai_desktops_enabled": true}"#).unwrap();
        assert!(crate::computer_rpc::desks::are_on_in(&dir));
        assert!(has_desktop_tool(&mut ctx));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn may_i_returns_one_json_text_block_even_when_the_service_is_closed() {
        let nowhere = McpStdioConfig { socket_path: PathBuf::from("/nonexistent/xdive.sock"), hold_present: false, ..McpStdioConfig::default_from_env() };
        let mut ctx = McpSessionContext::new(nowhere);
        let list = handle_jsonrpc_message(&json!({ "id": 1, "method": "tools/list" }), &mut ctx).unwrap();
        assert_eq!(list["result"]["tools"].as_array().unwrap().len(), 2);
        let answer = dispatch_tool_call(&ctx, "xdive_may_i", &Map::new());
        let denied = json!({ "behavior": "deny", "message": NOT_OPEN });
        assert_eq!(answer, json!({ "content": [{ "type": "text", "text": denied.to_string() }], "isError": false }));
    }

    #[test]
    fn a_picture_comes_after_the_words_about_it() {
        let tool_answer = |value| {
            let (parts, _) = crate::shared_tools::extract_content_parts(value);
            json!({"content": parts.into_iter().map(|part| match part {
                crate::shared_tools::ContentPart::Text(text) => json!({"type":"text","text":text}),
                crate::shared_tools::ContentPart::Image{mime_type,base64_data,..} => json!({"type":"image","mimeType":mime_type,"data":base64_data}),
            }).collect::<Vec<_>>()})
        };
        let whole = tool_answer(json!({ "words": "This is the screen.", "jpeg": "AAAA", "seq": 3 }));
        assert_eq!(whole["content"], json!([{ "type": "text", "text": "This is the screen." }, { "type": "image", "data": "AAAA", "mimeType": "image/jpeg" }]));
        let part = |said: &str| json!({ "place": [1, 2, 3, 4], "said": said, "width": 6, "height": 8, "type": "image/png", "data": "BBBB" });
        let parts = tool_answer(json!({ "words": "2 places changed.", "parts": [part("1 2 to 4 6"), part("9 9 to 12 13")] }));
        let picture = json!({ "type": "image", "data": "BBBB", "mimeType": "image/png" });
        let text = |text: &str| json!({ "type": "text", "text": text });
        assert_eq!(parts["content"], json!([text("2 places changed."), text("1 2 to 4 6"), picture, text("9 9 to 12 13"), picture]));
        assert_eq!(tool_answer(json!({ "words": "Nothing changed.", "parts": [] }))["content"], json!([text("Nothing changed.")]));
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
        assert_eq!(offered, HashSet::from(["observe".to_string(), "act".to_string()]));
        assert!(told.contains("observe") && told.contains("act"));
        for tool in &manifest().tools {
            let rejected = ask("tools/call", json!({"name":tool.id,"arguments":{}}));
            assert_eq!(rejected["isError"],true);
            assert_ne!(rejected["content"][0]["text"], NOT_OPEN);
        }
        let refused = ask("tools/call", json!({ "name": "observe" }));
        assert_eq!((&refused["isError"], &refused["content"][0]["text"]), (&json!(true), &json!(NOT_OPEN)));
    }

    /// An AI's connection to a service that says yes to everything, and all that the service was told.
    fn connected(name: &str) -> (McpSessionContext, std::sync::mpsc::Receiver<Value>) {
        use std::io::{BufRead, BufReader, Write};
        let socket_path = std::env::temp_dir().join(format!("xdive-{name}-{}.sock", std::process::id()));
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
        (McpSessionContext::new(McpStdioConfig { socket_path, hold_present: false, ..McpStdioConfig::default_from_env() }), told)
    }

    #[test]
    fn a_tool_that_moved_says_what_to_call_instead() {
        let (ctx, told) = connected("moved");
        for (old, words) in &manifest().moved {
            assert!(manifest().tools.iter().all(|tool| tool.id != *old), "{old} is still there");
            assert!(manifest().tools.iter().any(|tool| words.contains(&tool.id)), "{words}");
            let said = dispatch_tool_call(&ctx, old, &Map::new());
            assert_eq!((&said["isError"], &said["content"][0]["text"]), (&json!(true), &json!(words)));
        }
        assert!(manifest().moved.contains_key("xdive_surface_draw"));
        assert!(told.try_recv().is_err(), "the service was asked for a tool it no longer has");
    }

    #[test]
    fn a_program_with_many_chats_says_once_which_one_is_asking() {
        let (mut ctx, told) = connected("chat");
        let mut call = |chat: Value| {
            let params = json!({ "name": "observe", "arguments": {"action":"actors"}, "_meta": { "threadId": chat, "progressToken": 1 } });
            handle_jsonrpc_message(&json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params }), &mut ctx).unwrap();
            told.try_iter().filter_map(|m| m["chat"]["CODEX_SESSION_ID"].as_str().map(String::from)).collect::<Vec<_>>()
        };
        assert_eq!(call(json!("chat-1")), ["chat-1"]);
        assert!(call(json!("chat-1")).is_empty(), "it was told already");
        assert_eq!(call(json!("chat-2")), ["chat-2"]);
        assert!(call(Value::Null).is_empty() && call(json!(7)).is_empty());
    }

    #[test]
    fn every_call_keeps_arguments_separate_from_the_connection() {
        let (ctx, told) = connected("ask");
        for tool in tools_for(false) {
            let arguments = json!({"client":"somebody", "op":"another", "kind":"owner"});
            let args = json!({"action":activity(tool),"input":arguments});
            interact(&ctx, "act", args.as_object().unwrap());
            let request = told.recv_timeout(Duration::from_secs(5)).unwrap();
            assert_eq!(request["op"], "tool_exec");
            assert_eq!(request["tool"], tool.id);
            assert_eq!(request["client"], ctx.config.client_id);
            assert_eq!(request["arguments"], arguments);
        }
    }

    #[test]
    fn one_tool_that_does_several_things_is_called_by_its_own_name() {
        let tool = manifest().tools.iter().find(|tool| tool.id == "xdive_moments").unwrap();
        assert_eq!(tool.resolve_action(&mut Map::from_iter([("do".into(),json!("make"))])).unwrap(), "moments_make");
        assert!(tool.resolve_action(&mut Map::new()).is_err());
        assert_eq!(tool.rewrite_action_names("Send it with moments_make. moments_find lists them."), "Send it with xdive_moments with do: \"make\". xdive_moments with do: \"find\" lists them.");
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
