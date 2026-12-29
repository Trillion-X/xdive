//! Native Pure-Rust JSON-RPC 2.0 Stdio MCP Server (`xdive-daemon mcp`).
//!
//! Offers the tools of `read-data/daemon-tools.json` over the live Unix control socket (`~/.xdive/control-8765.sock`).

use crate::mcp_ops::{
    build_control_request, format_listen_result, sanitize_client_kind, unwrap_control_response,
};
use crate::state::{now_epoch_ms, DAEMON_NAME, DAEMON_VERSION};
use serde_json::{json, Map, Value};
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

const MCP_PROTOCOL_VERSION: &str = "2024-11-05";

#[derive(Debug, Clone)]
pub struct McpStdioConfig {
    pub socket_path: PathBuf,
    pub token: Option<String>,
    pub client_id: String,
    pub hold_present: bool,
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
    /// Only the service knows which programs it started, and it said that this is none of them.
    is_not_ours: Arc<AtomicBool>,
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
            is_not_ours: Arc::default(),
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

const ONLY_THE_PERSON_ANSWERS: &str = "Only the person can answer a question. Their answer comes to you as a message; xdive_decisions with status \"resolved\" lists the answered ones.";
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
        "act" | "mark" | "virtual_display" | "may_i" => Duration::from_secs(600),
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
                ctx.is_not_ours.store(false, Ordering::Release);
                if let Ok(s) = ctx.come() {
                    let _ = s.set_read_timeout(Some(Duration::from_millis(200)));
                    let mut reader = BufReader::new(s);
                    let mut line = String::new();
                    while !stop.load(Ordering::Acquire) {
                        match reader.read_line(&mut line) {
                            Ok(0) => break,
                            Ok(_) => {
                                let is_not_ours = serde_json::from_str::<Value>(&line).is_ok_and(|said| said["we_run_it"] == false);
                                ctx.is_not_ours.store(is_not_ours, Ordering::Release);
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

/// Entrypoint for `xdive-daemon mcp` CLI subcommand.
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
                        "name": DAEMON_NAME,
                        "version": DAEMON_VERSION,
                    },
                    "instructions": manifest().instructions.join("\n\n"),
                }),
            ))
        }
        "ping" => Some(jsonrpc_ok(req_id, json!({}))),
        "tools/list" => {
            ctx.wait_until_here();
            // Claude Code ends at once when the tool it was told to ask with isn't on the list. So only a clear answer leaves it out, not a
            // service that is slow to say who this is.
            Some(jsonrpc_ok(req_id, json!({ "tools": definitions_for(!ctx.is_not_ours.load(Ordering::Acquire)) })))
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

/// Does what a tool is for: its row in `daemon-tools.json` names the op, and what goes with it whatever the AI says.
pub(crate) fn dispatch_tool_call(ctx: &McpSessionContext, tool_name: &str, args: &Map<String, Value>) -> Value {
    let Some(tool) = manifest().tools.iter().find(|tool| tool.id == tool_name) else {
        if tool_name == DESKTOP {
            return tool_error_result(crate::computer_rpc::desks::NOT_IN_THIS_VERSION);
        }
        return tool_error_result(&format!("There is no tool called {tool_name}. Look at the list of tools again."));
    };
    let mut ask = args.clone();
    ask.extend(tool.always.clone());
    let op = match tool.op(&mut ask) {
        Ok(op) => op,
        Err(why) => return tool_error_result(&why),
    };
    let answer = match tool_name {
        "xdive_listen" => ctx.call_control("listen", &ask).map(|heard| format_listen_result(&heard)),
        "xdive_say" => say(ctx, ask),
        "xdive_decisions" => decisions(ctx, &ask),
        _ => ctx.call_control(&op, &ask),
    };
    let mut said = match answer {
        Ok(value) => tool_answer(value),
        Err(why) if tool_name == MAY_I => tool_answer(json!({ "behavior": "deny", "message": why })),
        Err(why) => tool_error_result(&why),
    };
    if let Some(Value::String(words)) = said.pointer_mut("/content/0/text") {
        *words = tool.in_its_name(words);
    }
    said
}

/// Says it, and with `wait_s` hears what the person answers.
fn say(ctx: &McpSessionContext, mut ask: Map<String, Value>) -> Result<Value, String> {
    let wait = ask.remove("wait_s").filter(|wait| !wait.is_null());
    let mut said = ctx.call_control("say", &ask)?;
    let Some(wait) = wait.filter(|_| said["kicked"] != true && said["answered"] != true) else { return Ok(said) };
    let heard = ctx.call_control("listen", &Map::from_iter([("timeout_s".to_string(), wait)]))?;
    let answer = match heard["text"].as_str() {
        Some(text) if said["spoken"] == true => format!("They say: {text}\nAnswer them the same way, so that they hear it here."),
        Some(text) => format!("They say: {text}\nReply to their new message. Leave the previous line as sent."),
        None => "Nobody has answered yet. What they say later reaches you as a message.".to_string(),
    };
    said["words"] = json!([said["words"].as_str().unwrap_or(""), answer.as_str()].join("\n").trim());
    Ok(said)
}

/// Asks the person a question, or lists the questions there are.
fn decisions(ctx: &McpSessionContext, ask: &Map<String, Value>) -> Result<Value, String> {
    let has = |key: &str| ask.contains_key(key);
    if has("decision_id") && (has("choice_id") || has("decision")) {
        return Err(ONLY_THE_PERSON_ANSWERS.to_string());
    }
    if !has("title") && !has("options") && !has("question") {
        return ctx.call_control("decisions_list", ask);
    }
    // The answer goes back to the one who asked.
    let mut asked = crate::state::question_in_words(ask);
    for who in ["made_by", "worker_id"] {
        asked.entry(who).or_insert_with(|| json!(ctx.config.client_id));
    }
    ctx.call_control("decision_put", &asked)
}

/// An answer as an AI reads it: words as they are, lines one under the other, a picture as a picture, the rest as JSON.
fn tool_answer(mut answer: Value) -> Value {
    let mut take = |key: &str| answer.as_object_mut().and_then(|answer| answer.remove(key));
    let (whole, parts) = (take("jpeg").filter(Value::is_string), take("parts"));
    let said = answer.get("words").unwrap_or(&answer);
    let text = match said {
        Value::String(words) => words.clone(),
        Value::Array(lines) if !lines.is_empty() && lines.iter().all(Value::is_string) => {
            lines.iter().filter_map(Value::as_str).collect::<Vec<_>>().join("\n")
        }
        other => other.to_string(),
    };
    let words = |text: &Value| json!({ "type": "text", "text": text });
    let picture = |data: &Value, kind: &Value| json!({ "type": "image", "data": data, "mimeType": kind });
    let parts = parts.iter().filter_map(Value::as_array).flatten().flat_map(|part| [words(&part["said"]), picture(&part["data"], &part["type"])]);
    let whole = whole.iter().map(|jpeg| picture(jpeg, &json!("image/jpeg")));
    let content: Vec<Value> = std::iter::once(words(&json!(text))).chain(whole).chain(parts).collect();
    json!({ "content": content, "isError": false })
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

/// Every tool an AI gets, and what it is told about them: the rows of `read-data/daemon-tools.json` that are `mcp_exposed`.
#[derive(serde::Deserialize)]
pub(crate) struct DaemonToolsManifest {
    /// What every AI is told when it connects.
    pub instructions: Vec<String>,
    pub tools: Vec<DaemonToolEntry>,
}

pub(crate) const MAY_I: &str = "xdive_may_i";
const DESKTOP: &str = "xdive_virtual_display";

pub(crate) fn manifest() -> &'static DaemonToolsManifest {
    static MANIFEST: OnceLock<DaemonToolsManifest> = OnceLock::new();
    MANIFEST.get_or_init(|| {
        let mut all: DaemonToolsManifest = serde_json::from_str(include_str!("../read-data/daemon-tools.json")).expect("valid embedded daemon-tools.json");
        all.tools.retain(|tool| tool.mcp_exposed && (tool.id != DESKTOP || crate::computer_rpc::desks::are_on()));
        all
    })
}

#[derive(serde::Deserialize)]
pub(crate) struct DaemonToolEntry {
    pub id: String,
    /// What the service is asked to do. `moments_{do}`: the tool does several things, and the AI's `do` says which.
    daemon_op: String,
    #[serde(default)]
    mcp_exposed: bool,
    /// An AI that xDive wakes or starts may use it without its own program asking: nobody is there to ask.
    #[serde(default)]
    pub unasked: bool,
    /// Goes with every call, whatever the AI says.
    #[serde(default)]
    always: Map<String, Value>,
    /// Said after its answer to an AI that calls it from a shell (`by_hand.rs`). `{xdive}` is the program.
    #[serde(default)]
    pub by_hand: Option<String>,
    pub description: String,
    #[serde(rename = "inputSchema", alias = "input_schema", default = "default_tool_schema")]
    pub input_schema: Value,
}

impl DaemonToolEntry {
    /// The words `do` can be, when it does several things.
    fn deeds(&self) -> impl Iterator<Item = &str> {
        let deeds = self.input_schema["properties"]["do"]["enum"].as_array().filter(|_| self.daemon_op.contains("{do}"));
        deeds.into_iter().flatten().filter_map(Value::as_str)
    }

    fn op(&self, ask: &mut Map<String, Value>) -> Result<String, String> {
        if !self.daemon_op.contains("{do}") {
            return Ok(self.daemon_op.clone());
        }
        let wanted = ask.remove("do").unwrap_or_default();
        let deed = self.deeds().find(|deed| wanted == *deed);
        deed.map(|deed| self.daemon_op.replace("{do}", deed)).ok_or_else(|| format!("Say what to do. `do` is one of: {}.", self.deeds().collect::<Vec<_>>().join(", ")))
    }

    /// The AI hears the name it knows the tool by, never the service's own word for it.
    fn in_its_name(&self, words: &str) -> String {
        self.deeds().fold(words.to_string(), |words, deed| words.replace(&self.daemon_op.replace("{do}", deed), &format!("{} with do: \"{deed}\"", self.id)))
    }
}

fn default_tool_schema() -> Value {
    json!({ "type": "object", "properties": {} })
}

pub(crate) fn tools_for(we_run_it: bool) -> impl Iterator<Item = &'static DaemonToolEntry> {
    manifest().tools.iter().filter(move |tool| we_run_it || tool.id != MAY_I)
}

pub fn tool_definitions() -> Vec<Value> {
    definitions_for(false)
}

fn definitions_for(we_run_it: bool) -> Vec<Value> {
    let mut entries: Vec<_> = tools_for(we_run_it).collect();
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
    fn no_release_offers_an_ai_a_desktop_before_they_are_ready() {
        assert!(!crate::computer_rpc::desks::are_on());
        assert!(!tool_definitions().iter().any(|tool| tool["name"] == DESKTOP));
        let nowhere = McpStdioConfig { socket_path: PathBuf::from("/nonexistent/xdive.sock"), hold_present: false, ..McpStdioConfig::default_from_env() };
        let answer = dispatch_tool_call(&McpSessionContext::new(nowhere), DESKTOP, &Map::new());
        assert_eq!((&answer["content"][0]["text"], &answer["isError"]), (&json!(crate::computer_rpc::desks::NOT_IN_THIS_VERSION), &json!(true)));
    }

    #[test]
    fn may_i_returns_one_json_text_block_even_when_the_service_is_closed() {
        let nowhere = McpStdioConfig { socket_path: PathBuf::from("/nonexistent/xdive.sock"), hold_present: false, ..McpStdioConfig::default_from_env() };
        let mut ctx = McpSessionContext::new(nowhere);
        let list = handle_jsonrpc_message(&json!({ "id": 1, "method": "tools/list" }), &mut ctx).unwrap();
        assert!(list["result"]["tools"].as_array().unwrap().iter().any(|tool| tool["name"] == "xdive_may_i"), "nobody said that this program is none of ours");
        let answer = dispatch_tool_call(&ctx, "xdive_may_i", &Map::new());
        let denied = json!({ "behavior": "deny", "message": NOT_OPEN });
        assert_eq!(answer, json!({ "content": [{ "type": "text", "text": denied.to_string() }], "isError": false }));
    }

    #[test]
    fn a_picture_comes_after_the_words_about_it() {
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
        let named: Vec<&str> = told.split(|c: char| !c.is_ascii_alphanumeric() && c != '_').filter(|w| w.starts_with("xdive_")).collect();
        assert!(named.contains(&"xdive_act") && named.contains(&"xdive_say") && named.contains(&"xdive_show"));
        for tool in named {
            assert!(offered.contains(tool), "it is told about {tool}, which is not there");
        }
        // With xDive closed, every tool says what to do about it.
        let refused = ask("tools/call", json!({ "name": "xdive_actors" }));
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
    fn a_program_with_many_chats_says_once_which_one_is_asking() {
        let (mut ctx, told) = connected("chat");
        let mut call = |chat: Value| {
            let params = json!({ "name": "xdive_actors", "arguments": {}, "_meta": { "threadId": chat, "progressToken": 1 } });
            handle_jsonrpc_message(&json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params }), &mut ctx).unwrap();
            told.try_iter().filter_map(|m| m["chat"]["CODEX_SESSION_ID"].as_str().map(String::from)).collect::<Vec<_>>()
        };
        assert_eq!(call(json!("chat-1")), ["chat-1"]);
        assert!(call(json!("chat-1")).is_empty(), "it was told already");
        assert_eq!(call(json!("chat-2")), ["chat-2"]);
        assert!(call(Value::Null).is_empty() && call(json!(7)).is_empty());
    }

    #[test]
    fn an_ai_can_ask_the_person_but_never_answer_for_them() {
        let (mut ctx, told) = connected("ask");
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
    }

    #[test]
    fn one_tool_that_does_several_things_is_called_by_its_own_name() {
        let (mut ctx, told) = connected("deeds");
        let mut call = |arguments: Value| {
            let params = json!({ "name": "xdive_moments", "arguments": arguments });
            handle_jsonrpc_message(&json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params }), &mut ctx).unwrap()["result"].clone()
        };
        call(json!({ "do": "make", "words": "rain" }));
        let asked = told.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!((&asked["op"], &asked["words"], asked.get("do")), (&json!("moments_make"), &json!("rain"), None));
        for wrong in [json!({}), json!({ "do": "dance" }), json!({ "do": "clip" })] {
            let refused = call(wrong);
            assert_eq!(refused["isError"], true);
            assert!(refused["content"][0]["text"].as_str().unwrap().contains("find, read, make"), "{refused}");
        }
        let tool = manifest().tools.iter().find(|tool| tool.id == "xdive_moments").unwrap();
        assert_eq!(tool.in_its_name("Send it with moments_make. moments_find lists them."), "Send it with xdive_moments with do: \"make\". xdive_moments with do: \"find\" lists them.");
    }

    #[test]
    fn every_input_says_what_it_is_for() {
        for tool in definitions_for(true) {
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
