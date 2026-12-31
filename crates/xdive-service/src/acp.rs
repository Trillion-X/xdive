//! A quick model whose program speaks the Agent Client Protocol: JSON-RPC, one message a line. `live_half.rs` talks with every program in Claude
//! Code's lines. This puts them into that protocol and back, and gives the program its tools at an address of its own that is gone with it.
//! What is special to a program stands in its row of `read-data/live-half.json`.

use std::collections::HashMap;
use std::io;
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::process::ChildStdin;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex, Weak};
use std::thread;
use std::time::Duration;

use serde_json::{json, Value};

use crate::http::{parse_http_request, write_json_response, write_raw_response};
use crate::live_half::{held, says, writes_to};
use crate::mcp_stdio::MAY_I;

/// What the program calls the server that has its tools (`its_tools` says it to the model too).
const OURS: &str = "thiscall";
/// The first three things it is asked, by their numbers. What the person says comes after them.
const BEGINS: u64 = 1;
const OPENS: u64 = 2;
const TAKES_MODEL: u64 = 3;

pub(crate) struct Acp {
    to: Sender<String>,
    row: Value,
    page: String,
    /// An empty folder it works in.
    here: PathBuf,
    /// Where its tools are, and what nobody else can guess of that.
    address: SocketAddr,
    secret: String,
    gives: Box<dyn Fn(Value) -> bool + Send + Sync>,
    now: Mutex<Now>,
}

#[derive(Default)]
struct Now {
    session: Value,
    is_ready: bool,
    /// What was said before it was ready.
    waits: Option<Value>,
    asked: u64,
    /// It is at an answer. Whatever a broken-off one still wants to do is not done.
    is_at_it: bool,
    calls: u64,
    /// It asks whether it may use this tool, and waits for the person.
    asks: HashMap<String, (Value, Call)>,
    /// The words for these were heard already, and it may use them, or this is why not.
    settled: Vec<(Call, Option<String>)>,
    /// Tools that are at work, and who waits for what they give back.
    open: HashMap<String, Sender<Value>>,
}

#[derive(Clone, PartialEq)]
struct Call {
    tool: String,
    asks: Value,
}

impl Call {
    fn id(&self) -> String {
        format!("mcp__xdive__{}", self.tool)
    }

    /// The same list as `{mcp__xdive}` for the others.
    fn needs_no_yes(&self) -> bool {
        self.tool == "observe" || (self.tool == "act" && crate::mcp_stdio::manifest().tools.iter().any(|tool| tool.unasked && self.asks["action"] == tool.service_action))
    }
}

fn is_no(id: &Value, why: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "result": { "isError": true, "content": [{ "type": "text", "text": why }] } })
}

impl Acp {
    /// `gives` takes what the program says, as a line of Claude Code's.
    pub(crate) fn opens(to: ChildStdin, row: &Value, page: String, here: PathBuf, gives: impl Fn(Value) -> bool + Send + Sync + 'static) -> io::Result<Arc<Self>> {
        let door = TcpListener::bind(("127.0.0.1", 0))?;
        let (address, secret) = (door.local_addr()?, format!("/{}", crate::surfaces_party::random_hex(16)));
        let acp = Arc::new(Self { to: writes_to(to)?, row: row.clone(), page, here, address, secret, gives: Box::new(gives), now: Mutex::default() });
        let its = Arc::downgrade(&acp);
        thread::Builder::new().name("xdive-acp-door".to_string()).spawn(move || for caller in door.incoming() {
            if its.strong_count() == 0 { return; }
            let Ok(caller) = caller else { thread::sleep(Duration::from_millis(10)); continue };
            let its = Weak::clone(&its);
            let _ = thread::Builder::new().name("xdive-acp-call".to_string()).spawn(move || answers(caller, &its));
        })?;
        Ok(acp)
    }

    /// A line for the program, as Claude Code would get it.
    pub(crate) fn takes(&self, line: &Value) -> bool {
        match line["type"].as_str() {
            Some("user") => {
                let words = line["message"]["content"].clone();
                let mut now = held(&self.now);
                if !now.is_ready { now.waits = Some(words); return true; }
                drop(now);
                self.is_told(words)
            }
            Some("control_request") if line["request"]["subtype"] == "interrupt" => self.stops(),
            Some("control_request") => self.asks(BEGINS, "initialize", json!({ "protocolVersion": 1, "clientCapabilities": { "fs": { "readTextFile": false, "writeTextFile": false }, "terminal": false } })),
            _ => self.is_given(&line["response"]),
        }
    }

    /// A line of the program. False when nothing can come of it anymore.
    pub(crate) fn hears(&self, line: &Value) -> bool {
        let news = &line["params"]["update"];
        match (line["method"].as_str(), news["sessionUpdate"].as_str()) {
            (Some("session/request_permission"), _) => self.may_it(line),
            (Some(_), Some("agent_message_chunk")) => self.event(json!({ "type": "content_block_delta", "delta": { "type": "text_delta", "text": news["content"]["text"] } })),
            // What it was saying ends here.
            (Some(_), Some("tool_call")) => self.event(json!({ "type": "content_block_stop" })),
            (Some(_), Some("agent_thought_chunk")) => self.event(json!({ "type": "message_start" })),
            // It wants something else of us: a file, a terminal.
            (Some(_), _) if !line["id"].is_null() => self.writes(json!({ "id": line["id"], "error": { "code": -32601, "message": "Method not found" } })),
            (Some(_), _) => true,
            (None, _) => self.is_answered(line),
        }
    }

    fn is_answered(&self, line: &Value) -> bool {
        let (id, mut now) = (line["id"].as_u64().unwrap_or_default(), held(&self.now));
        if id <= TAKES_MODEL && !line["error"].is_null() {
            eprintln!("xdive-service: the program of a quick half did not begin: {}", line["error"]);
            return false;
        }
        match id {
            BEGINS => {
                drop(now);
                let page = self.row["page_at"].as_str().unwrap_or_default().split('/').skip(1).collect::<Vec<_>>();
                let page = page.iter().rev().fold(json!(self.page), |page, key| json!({ (*key): page }));
                let tools = json!({ "type": "http", "name": OURS, "url": format!("http://{}{}", self.address, self.secret), "headers": [] });
                self.asks(OPENS, "session/new", json!({ "cwd": self.here, "mcpServers": [tools], "_meta": page }))
            }
            OPENS => {
                now.session = line["result"]["sessionId"].clone();
                let session = now.session.clone();
                drop(now);
                self.asks(TAKES_MODEL, "session/set_model", json!({ "sessionId": session, "modelId": self.row["model"] }))
            }
            TAKES_MODEL => {
                now.is_ready = true;
                let words = now.waits.take();
                drop(now);
                words.is_none_or(|words| self.is_told(words))
            }
            _ if id == now.asked => {
                now.is_at_it = false;
                drop(now);
                // One that was broken off gave no sign of life by ending.
                let is_whole = line["result"]["stopReason"] == "end_turn";
                (!is_whole || self.event(json!({ "type": "content_block_stop" }))) && self.ends(is_whole)
            }
            _ => true,
        }
    }

    fn is_told(&self, words: Value) -> bool {
        let mut now = held(&self.now);
        now.asked = now.asked.max(TAKES_MODEL) + 1;
        now.is_at_it = true;
        now.settled.clear();
        let (id, session) = (now.asked, now.session.clone());
        drop(now);
        self.asks(id, "session/prompt", json!({ "sessionId": session, "prompt": words }))
    }

    /// Nobody waits for the rest. Whatever it still wanted a yes for gets none.
    fn stops(&self) -> bool {
        let mut now = held(&self.now);
        now.open.clear();
        now.is_at_it = false;
        let (asks, was_told, session) = (std::mem::take(&mut now.asks), now.waits.take().is_none(), now.session.clone());
        drop(now);
        asks.values().all(|(ask, _)| self.picks(ask, "cancelled"))
            && if was_told { self.writes(json!({ "method": "session/cancel", "params": { "sessionId": session } })) } else { self.ends(false) }
    }

    /// It asks before it uses a tool. One of ours that needs a yes waits for the person's. Everything else it could do here is refused.
    fn may_it(&self, ask: &Value) -> bool {
        let at = |key: &str| self.row["its_call"][key].as_str().and_then(|at| ask["params"]["toolCall"].pointer(at)).cloned().unwrap_or_default();
        let is_ours = !at("name").is_null() && at("name") == self.row["its_call"]["is"] && at("server") == OURS;
        if !is_ours { return self.picks(ask, "reject_once"); }
        let is_at_it = held(&self.now).is_at_it;
        if !is_at_it { return self.picks(ask, "cancelled"); }
        let call = Call { tool: at("tool").as_str().unwrap_or_default().to_string(), asks: at("asks") };
        if !self.says_along(&call) { return false; }
        if call.needs_no_yes() { return self.settles(ask, call, None); }
        let mut now = held(&self.now);
        now.calls += 1;
        let id = format!("may-{}", now.calls);
        let asks = json!({ "tool_name": call.id(), "input": call.asks, "tool_use_id": id });
        now.asks.insert(id.clone(), (ask.clone(), call));
        drop(now);
        self.is_wanted(&id, &json!({ "jsonrpc": "2.0", "id": id, "method": "tools/call", "params": { "name": "act", "arguments": asks } }))
    }

    /// The program lets it through either way, and a no comes back as what the tool says. After a no of its own the model would fall silent.
    fn settles(&self, ask: &Value, call: Call, why_not: Option<String>) -> bool {
        held(&self.now).settled.push((call, why_not));
        self.picks(ask, "allow_once")
    }

    fn picks(&self, ask: &Value, kind: &str) -> bool {
        let options = ask["params"]["options"].as_array().into_iter().flatten();
        let picked = options.clone().find(|option| option["kind"] == kind).map(|option| json!({ "outcome": "selected", "optionId": option["optionId"] }));
        self.writes(json!({ "id": ask["id"], "result": { "outcome": picked.unwrap_or_else(|| json!({ "outcome": "cancelled" })) } }))
    }

    /// Something our side gives back: what a tool came to, or whether it may be used.
    fn is_given(&self, given: &Value) -> bool {
        let (id, answer) = (given["request_id"].as_str().unwrap_or_default(), &given["response"]["mcp_response"]);
        let mut now = held(&self.now);
        if let Some(caller) = now.open.remove(id) { let _ = caller.send(answer.clone()); }
        let Some((ask, call)) = now.asks.remove(id) else { return true };
        drop(now);
        let said: Value = answer["result"]["content"][0]["text"].as_str().and_then(|words| serde_json::from_str(words).ok()).unwrap_or_default();
        let why_not = (said["behavior"] != "allow").then(|| said["message"].as_str().map(String::from).unwrap_or_else(|| says("no_yes")));
        self.settles(&ask, call, why_not)
    }

    /// Something comes to its address. What a tool gives back comes later, and a no at once.
    fn is_called(&self, message: &Value) -> Result<Receiver<Value>, Value> {
        if message["method"] == "tools/call" {
            let call = Call { tool: message["params"]["name"].as_str().unwrap_or_default().to_string(), asks: message["params"]["arguments"].clone() };
            let mut now = held(&self.now);
            if !now.is_at_it { return Err(is_no(&message["id"], &says("not_done"))); }
            let settled = now.settled.iter().position(|(one, _)| *one == call).map(|at| now.settled.remove(at).1);
            drop(now);
            match settled {
                Some(None) => {}
                Some(Some(why_not)) => return Err(is_no(&message["id"], &why_not)),
                // It didn't ask.
                None if call.needs_no_yes() => { self.says_along(&call); }
                None => return Err(is_no(&message["id"], &says("no_yes"))),
            }
        }
        let (caller, gets) = mpsc::channel();
        let mut now = held(&self.now);
        now.calls += 1;
        let id = format!("call-{}", now.calls);
        now.open.insert(id.clone(), caller);
        drop(now);
        self.is_wanted(&id, message);
        Ok(gets)
    }

    /// It begins with a tool. What it says while it does that comes whole, with the rest of what the tool gets.
    fn says_along(&self, call: &Call) -> bool {
        let words = json!({ "aloud": call.asks["aloud"].as_str().unwrap_or_default() }).to_string();
        self.event(json!({ "type": "content_block_start", "content_block": { "type": "tool_use", "name": call.id() } }))
            && self.event(json!({ "type": "content_block_delta", "delta": { "type": "input_json_delta", "partial_json": words } })) && self.event(json!({ "type": "content_block_stop" }))
    }

    fn event(&self, event: Value) -> bool {
        (self.gives)(json!({ "type": "stream_event", "event": event }))
    }

    fn ends(&self, is_whole: bool) -> bool {
        (self.gives)(json!({ "type": "result", "is_error": !is_whole }))
    }

    fn is_wanted(&self, id: &str, message: &Value) -> bool {
        (self.gives)(json!({ "type": "control_request", "request_id": id, "request": { "subtype": "mcp_message", "server_name": "xdive", "message": message } }))
    }

    fn asks(&self, id: u64, method: &str, params: Value) -> bool {
        self.writes(json!({ "id": id, "method": method, "params": params }))
    }

    fn writes(&self, mut line: Value) -> bool {
        line["jsonrpc"] = json!("2.0");
        self.to.send(line.to_string()).is_ok()
    }
}

impl Drop for Acp {
    fn drop(&mut self) {
        // Whoever waits at the door looks up, and shuts it.
        let _ = TcpStream::connect_timeout(&self.address, Duration::from_secs(1));
    }
}

/// One call to its address, as MCP goes over HTTP.
fn answers(mut caller: TcpStream, its: &Weak<Acp>) {
    let _ = caller.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = caller.set_nodelay(true);
    let Ok(request) = parse_http_request(&mut caller) else { return };
    let Some(acp) = its.upgrade() else { return };
    if request.path != acp.secret { return write_json_response(&mut caller, 404, &Value::Null); }
    if request.method != "POST" { return write_json_response(&mut caller, 405, &Value::Null); }
    let Ok(message) = serde_json::from_slice::<Value>(&request.body) else { return write_json_response(&mut caller, 400, &Value::Null) };
    if message["id"].is_null() { return write_raw_response(&mut caller, 202, "application/json", b""); }
    let comes = acp.is_called(&message);
    // While a tool is at work, nothing here keeps the address open.
    drop(acp);
    if let Ok(answer) = comes.map_or_else(Ok, |gets| gets.recv()) { write_json_response(&mut caller, 200, &answer); }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::live_half::tests::{comes_true, half_in, Test};
    use std::io::{Read, Write};
    use std::os::unix::fs::PermissionsExt;
    use std::path::Path;

    /// `agy acp`, as small as it can be: it answers what it is told with what `cases` says for it, and calls its tools at the address it got.
    fn half(tag: &str, cases: &str) -> Test {
        half_with(tag, cases, |_| {})
    }

    fn half_with(tag: &str, cases: &str, changes: impl Fn(&mut Value)) -> Test {
        half_in(tag, Some("echo -"), "acceptEdits", |dir| {
            let script = format!(r#"
log() {{ printf '%s\n' "$1" >> {dir}/heard.log; }}
news() {{ printf '{{"jsonrpc":"2.0","method":"session/update","params":{{"update":%s}}}}\n' "$1"; }}
says() {{ news '{{"sessionUpdate":"agent_message_chunk","content":{{"type":"text","text":"'"$1"'"}}}}'; }}
may() {{ news '{{"sessionUpdate":"tool_call"}}'; printf '{{"jsonrpc":"2.0","id":"p","method":"session/request_permission","params":{{"toolCall":{{"name":"%s","rawInput":{{"ServerName":"%s","ToolName":"%s","Arguments":%s}}}},"options":[{{"optionId":"always","kind":"allow_always"}},{{"optionId":"y","kind":"allow_once"}},{{"optionId":"n","kind":"reject_once"}}]}}}}\n' "$1" "$2" "$3" "$4"; read -r got; log "$got"; case "$got" in *'"session/cancel"'*) is_off=1; read -r got; log "$got";; esac; }}
calls() {{ log "$(curl -s -m 20 -d '{{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{{"name":"'"$1"'","arguments":'"$2"'}}}}' "$url")"; }}
uses() {{ may call_mcp_tool thiscall "$1" "$2"; case "$got" in *'"y"'*) calls "$1" "$2";; esac; }}
over() {{ [ "$is_off" ] && set -- cancelled; is_open=; is_off=; printf '{{"jsonrpc":"2.0","id":%s,"result":{{"stopReason":"%s"}}}}\n' "$id" "${{1:-end_turn}}"; }}
yes() {{ printf '{{"jsonrpc":"2.0","id":%s,"result":%s}}\n' "$1" "$2"; }}
ls -ld "$1" > {dir}/alone.log; echo "$1" > {dir}/where.log; pwd -P > {dir}/works-in.log; (cd "$1" && find . -type f) >> {dir}/alone.log
while read -r line; do log "$line"; case "$line" in
*'"initialize"'*) yes 1 '{{}}';;
*'"session/new"'*) url=$(printf '%s' "$line" | sed 's/.*"url":"//; s/".*//'); yes 2 '{{"sessionId":"one"}}';;
*'"session/set_model"'*) case "$line" in *no-such-model*) printf '{{"jsonrpc":"2.0","id":3,"error":{{"code":-32602,"message":"Unknown model"}}}}\n';; *) yes 3 '{{}}';; esac;;
*'"session/cancel"'*) [ "$is_open" ] && over cancelled;;
*'"session/prompt"'*) is_open=1; id=${{line#*'"id":'}}; id=${{id%%,*}}; case "$line" in {cases} *) says Hey.; over;; esac;;
esac; done"#, dir = dir.display());
            let mut row = crate::live_half::row_of("antigravity");
            row["run"] = json!(["sh", "-c", script, "sh", "{alone}"]);
            changes(&mut row);
            row
        })
    }

    /// Its address, once it has it.
    fn address_of(test: &Test) -> (String, String) {
        assert!(comes_true(|| test.heard().contains("session/new")), "{}", test.heard());
        let heard = test.heard();
        let url = heard.split("\"url\":\"http://").nth(1).and_then(|rest| rest.split('"').next()).unwrap();
        let (host, secret) = url.split_once('/').unwrap();
        (host.to_string(), format!("/{secret}"))
    }

    /// What comes back to one call, or nothing when nobody is there.
    fn call(host: &str, method: &str, path: &str) -> Option<String> {
        let body = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;
        let mut wire = TcpStream::connect(host).ok()?;
        wire.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        write!(wire, "{method} {path} HTTP/1.1\r\nHost: {host}\r\nContent-Length: {}\r\n\r\n{body}", body.len()).ok()?;
        let mut said = String::new();
        wire.read_to_string(&mut said).ok()?;
        Some(said).filter(|said| !said.is_empty())
    }

    #[test]
    fn it_answers_in_sentences_out_of_its_page() {
        let test = half("acp-answers", "*'Which one'*) news '{\"sessionUpdate\":\"agent_thought_chunk\"}'; says 'Low Tide. It'; says ' is slow'; over;;");
        test.told("Which one do you like?");
        assert!(test.shown("Low Tide.") && test.shown("It is slow"));
        let heard = test.heard();
        let opens: Value = heard.lines().filter_map(|line| serde_json::from_str(line).ok()).find(|line: &Value| line["method"] == "session/new").unwrap();
        let page = opens["params"]["_meta"]["antigravity"]["systemPrompt"]["append"].as_str().unwrap();
        assert!(page.contains("The drum hits at second 11.") && page.contains("\"name\":\"xdive_act\"") && page.contains("What ") && page.contains(says("no_hands").split("{person}").next().unwrap()) && ![MAY_I, "\"name\":\"xdive_say\"", "{tools}", "{changes}"].iter().any(|not| page.contains(not)), "{page}");
        assert!(heard.contains(r#""modelId":"gemini-4-hydrogen-low""#), "{heard}");
    }

    #[test]
    fn the_words_for_a_tool_are_heard_once_and_before_it_is_done() {
        // It hears of the yes only after a while, and what it says is heard meanwhile.
        let test = half("acp-tool", r#"*'Drums off'*) uses xdive_actors '{"aloud":"The drums are off."}'; says -; over;;"#);
        test.told("Drums off");
        assert!(test.shown("The drums are off."));
        assert!(comes_true(|| test.heard().contains(r#""id":9"#)), "{}", test.heard());
        assert!(test.heard().contains(r#""optionId":"y""#), "only this once: {}", test.heard());
        assert!(!test.meanwhile(400).contains("The drums are off."), "once");
        // One that never comes to its tool has said its words all the same.
        let test = half("acp-before", r#"*'Drums off'*) may call_mcp_tool thiscall xdive_actors '{"aloud":"The drums are off."}'; sleep 3; calls xdive_actors '{"aloud":"The drums are off."}'; over;;"#);
        test.told("Drums off");
        assert!(test.shown("The drums are off.") && !test.heard().contains(r#""id":9"#), "{}", test.heard());
    }

    #[test]
    fn a_tool_that_needs_a_yes_waits_for_the_person() {
        let grant = r#"'{"aloud":"Ida can look now.","who":"Ida"}'"#;
        let test = half("acp-yes", &format!("*'Let Ida in'*) uses xdive_share_grant {grant}; says 'As you like.'; over;;"));
        let person = test.has_a_person();
        for (yes, words) in [(false, "They said no."), (true, "")] {
            let before = test.heard().len();
            test.told("Let Ida in");
            let question = person.is_asked();
            assert!(question.to_string().contains("Ida") && !question.to_string().contains("aloud"), "{question}");
            assert!(!test.heard()[before..].contains("optionId"), "nothing goes on before that: {}", test.heard());
            person.says(&question, yes);
            assert!(test.shown("As you like."));
            let heard = test.heard()[before..].to_string();
            assert!(heard.contains(r#""id":9"#) && heard.contains(words), "{heard}");
            assert_eq!(heard.contains("They said no."), !yes, "{heard}");
        }
    }

    #[test]
    fn what_it_writes_to_itself_needs_no_yes() {
        let test = half("acp-errand", r#"*'Change it'*) uses xdive_steer '{"aloud":"I am on it.","targeted_actor_ids":["Bot"],"text":"change the first line"}'; says -; over;;"#);
        test.told("Change it");
        assert!(test.shown("I am on it."));
        let got = test.chat_got("change the first line");
        assert!(got.contains("I am on it.") && !got.contains("aloud"), "{got}");
        assert!(comes_true(|| test.heard().contains(&says("begun"))), "{}", test.heard());
    }

    #[test]
    fn everything_else_it_could_do_is_refused() {
        // One of its own that only looks like ours, one of somebody else's server, one it never asked about, and a file it wants from us.
        let test = half("acp-refused", r#"*'Do it'*) may run_command thiscall xdive_actors '{}'; may call_mcp_tool xdive xdive_actors '{}'; calls xdive_share_grant '{"who":"Ida"}'; printf '{"jsonrpc":"2.0","id":"f","method":"fs/read_text_file","params":{"path":"/etc/hosts"}}\n'; read -r got; log "$got"; says 'All shut.'; over;;"#);
        test.told("Do it");
        assert!(test.shown("All shut."));
        let heard = test.heard();
        assert_eq!((heard.matches(r#""optionId":"n""#).count(), heard.matches(r#""optionId":"y""#).count()), (2, 0), "{heard}");
        assert!(heard.contains(&says("no_yes")) && heard.contains("-32601"), "{heard}");
    }

    #[test]
    fn broken_off_it_stops_and_goes_on_with_the_next() {
        let test = half("acp-stops", r#"*'No, wait'*) says 'I wait.'; over;; *'Call Ida'*) says 'I call Ida. '; sleep 0.6; uses xdive_actors '{"aloud":"It rings."}'; says 'Done. '; over;;"#);
        test.told("Call Ida");
        assert!(test.shown("I call Ida."));
        test.told("No, wait");
        let before = test.before("I wait.").expect("an answer to that");
        assert!(!before.contains("It rings.") && !before.contains("Done."), "{before}");
        let heard = test.heard();
        assert!(heard.contains("session/cancel") && heard.contains(r#""outcome":"cancelled""#) && !heard.contains(r#""id":9"#), "no tool began: {heard}");
        assert_eq!(heard.matches("session/new").count(), 1, "it is still the same one: {heard}");
    }

    #[test]
    fn it_thinks_ahead_and_begins_only_when_they_have_finished() {
        let test = half("acp-ahead", r#"*'no, leave it'*) says 'I leave it.'; over;; *'Call Ida'*) uses xdive_actors '{"aloud":"I call Ida."}'; says -; over;; *'Which one'*) says 'Low Tide.'; over;;"#);
        test.so_far("Which one do you like");
        assert!(!test.meanwhile(700).contains("Low Tide."), "they may go on");
        test.told("Which one do you like?");
        assert!(test.shown("Low Tide."));
        assert_eq!(test.heard().matches("Which one do you like").count(), 1, "it is asked once: {}", test.heard());
        test.so_far("Call Ida");
        thread::sleep(Duration::from_millis(700));
        test.told("Call Ida, no, leave it");
        assert!(!test.before("I leave it.").expect("an answer to all of it").contains("I call Ida."));
        assert!(test.heard().contains(&says("not_done")), "{}", test.heard());
    }

    #[test]
    fn one_that_does_not_begin_leaves_the_words_to_the_chat() {
        for (tag, changes) in [("acp-model", json!({ "model": "no-such-model" })), ("acp-missing", json!({ "run": ["/nowhere/agy", "{alone}"] })), ("acp-ends", json!({ "run": ["false", "{alone}"] }))] {
            let test = half_with(tag, "*'Which one'*) says 'Low Tide.'; over;;", |row| for (key, what) in changes.as_object().unwrap() { row[key] = what.clone(); });
            thread::sleep(Duration::from_millis(500));
            for words in ["Which one do you like?", "Are you there?"] {
                let start = std::time::Instant::now();
                test.told(words);
                assert!(test.chat_got(words).contains(&format!("[voice] {words}")) && start.elapsed() < Duration::from_secs(3), "{tag}");
            }
            assert!(test.heard().matches("session/new").count() <= 1, "{tag}: it isn't tried again so soon");
            assert!(test.papers().is_empty(), "{tag}: {:?}", test.papers());
        }
        // One that ends in the middle, or doesn't come to a proper end: its chat finishes that.
        for (tag, ends) in [("acp-dies", "exit 1"), ("acp-refuses", "over refusal")] {
            let test = half(tag, &format!("*'Do it'*) says 'I begin. '; {ends};;"));
            test.told("Do it");
            assert!(test.chat_got("I begin.").contains("broke off"), "{tag}");
        }
    }

    #[test]
    fn its_address_answers_nobody_without_the_secret_and_nobody_after_the_end() {
        let test = half("acp-address", "*'Go'*) says 'Bye.'; over; exit 0;;");
        let (host, secret) = address_of(&test);
        assert!(host.starts_with("127.0.0.1:") && secret.len() > 30, "{host}{secret}");
        for path in ["/", "/mcp", &secret[..secret.len() - 1]] { assert!(call(&host, "POST", path).unwrap().starts_with("HTTP/1.1 404"), "{path}"); }
        assert!(call(&host, "GET", &secret).unwrap().starts_with("HTTP/1.1 405"));
        let alone = std::fs::read_to_string(test.dir().join("where.log")).unwrap();
        let alone = Path::new(alone.trim());
        assert_eq!(std::fs::metadata(alone).unwrap().permissions().mode() & 0o777, 0o700);
        let laid = std::fs::read_to_string(test.dir().join("alone.log")).unwrap();
        assert!(laid.contains("./antigravity-cli/settings.json") && laid.contains("./config/hooks.json"), "{laid}");
        test.told("Go");
        assert!(test.shown("Bye."));
        // Free for somebody else, without a caller who would have to come first.
        assert!(comes_true(|| TcpListener::bind(&host).is_ok()), "its address is shut");
        assert!(TcpStream::connect(&host).is_err());
        assert!(comes_true(|| !alone.exists()), "its folder is gone");
        // What a run that was ended in the middle left goes when the service starts.
        std::fs::create_dir_all(alone.join("here")).unwrap();
        test.starts_again();
        assert!(!alone.exists());
    }

    #[test]
    fn it_never_gets_to_see_a_tool_server_of_the_person() {
        // In the real row the program is told to take its own empty folder for the person's settings.
        let row = crate::live_half::row_of("antigravity");
        assert!(row["run"].as_array().unwrap().windows(2).any(|args| args[0] == "--gemini-dir" && args[1] == "{alone}"), "{}", row["run"]);
        let test = half("acp-only-ours", "*'Hm'*) over;;");
        address_of(&test);
        let read = |file: &str| std::fs::read_to_string(test.dir().join(file)).unwrap();
        // Nothing lies in there but what shuts its own tools, and it doesn't work where its chat works: servers can be named there, too.
        let alone = Path::new(read("where.log").trim()).canonicalize().unwrap();
        let mut laid: Vec<String> = read("alone.log").lines().filter(|line| line.starts_with("./")).map(String::from).collect();
        laid.sort();
        assert_eq!(laid, ["./antigravity-cli/settings.json", "./config/hooks.json"]);
        assert_eq!(Path::new(read("works-in.log").trim()), alone.join("here"));
        let heard = test.heard();
        let opens: Value = heard.lines().filter_map(|line| serde_json::from_str(line).ok()).find(|line: &Value| line["method"] == "session/new").unwrap();
        let servers = opens["params"]["mcpServers"].as_array().unwrap();
        assert!(servers.len() == 1 && servers[0]["name"] == OURS && servers[0]["url"].as_str().unwrap().starts_with("http://127.0.0.1:"), "{opens}");
        assert_eq!(Path::new(opens["params"]["cwd"].as_str().unwrap()).canonicalize().unwrap(), alone.join("here"));
        // A row that forgets that folder starts nothing at all.
        let test = half_with("acp-not-alone", "*'Hm'*) over;;", |row| { let run = row["run"].as_array_mut().unwrap(); run.pop(); run.push(json!("/nowhere")); });
        test.told("Which one do you like?");
        assert!(test.chat_got("Which one").contains("[voice] Which one") && test.heard().is_empty(), "{}", test.heard());
    }

    #[test]
    fn a_question_without_a_sign_is_broken_off_and_asked_once_more() {
        let test = half("acp-stuck", "*'Which one'*) if [ -e again ]; then says 'Low Tide.'; over; else touch again; fi;;");
        test.told("Which one do you like?");
        thread::sleep(Duration::from_millis(3_000));
        assert!(!test.heard().contains("session/cancel"), "its first sign takes longer than another's: its row says how long");
        assert!(test.shown("Low Tide."), "{}", test.heard());
        let heard = test.heard();
        let at = |method: &str, what: &str| heard.lines().enumerate().filter(|(_, line)| line.contains(method) && line.contains(what)).map(|(at, _)| at).collect::<Vec<_>>();
        let (asked, off) = (at("session/prompt", "Which one"), at("session/cancel", ""));
        assert!(asked.len() == 2 && off.len() == 1 && asked[0] < off[0] && off[0] < asked[1], "{heard}");
        assert_eq!(at("session/new", "").len(), 1, "it is still the same one");
        assert!(!test.dir().join("chat.log").exists(), "its chat has nothing to do with it");
    }

    #[test]
    fn what_it_can_do_at_once_is_a_wish_and_what_takes_longer_goes_to_its_chat() {
        let test = half("acp-wish", r#"*'Who is here'*) uses xdive_actors '{"aloud":"I look."}'; over;; *'Change'*) uses xdive_steer '{"aloud":"On it.","targeted_actor_ids":["Bot"],"text":"change it"}'; over;; *'Coins'*) uses xdive_moments '{"aloud":"Coins, coming.","do":"make","words":"coins rain"}'; over;;"#);
        let is_so = |wish: &std::sync::atomic::AtomicBool| wish.load(std::sync::atomic::Ordering::Acquire);
        let wish = test.so_far("Who is here");
        assert!(comes_true(|| is_so(&wish)), "nobody waits for more of that");
        assert!(!test.heard().contains(r#""id":9"#), "it isn't done before it counts: {}", test.heard());
        let wish = test.so_far("Change the first line");
        thread::sleep(Duration::from_millis(1_200));
        assert!(!is_so(&wish), "what it hands on is often told in several sentences");
        test.told("Coins, please");
        assert!(test.shown("Coins, coming."));
        let got = test.chat_got("coins rain");
        assert!(got.contains(r#"xdive_moments {"do":"make","words":"coins rain"}"#) && !got.contains("change it"), "{got}");
    }

    #[test]
    fn what_they_spoke_over_is_done_and_what_they_have_not_heard_comes_along() {
        let test = half("acp-over", r#"*'Still open'*) says 'Ida is there.'; over;; *'What time'*) says 'It is ten.'; over;; *'Is Ida there'*) uses xdive_actors '{"aloud":"I look."}'; sleep 1.2; over;; *'And then'*) says 'Three.'; over;; *'Read it'*) sleep 0.6; says 'One onion. '; over;;"#);
        test.told("Is Ida there");
        assert!(test.shown("I look.") && comes_true(|| test.heard().contains(r#""id":9"#)));
        test.told("What time is it?");
        assert!(!test.before("It is ten.").expect("their last words come first").contains("Ida is there."));
        assert!(test.shown("Ida is there."), "{}", test.heard());
        assert!(test.heard().contains("(you did: xdive_actors {}, and this came back: "), "it hears what it has done for it already: {}", test.heard());
        test.told("Read it");
        assert!(comes_true(|| test.heard().contains("Read it")));
        test.speaks_over();
        assert!(!test.meanwhile(1_200).contains("onion"));
        test.told("And then?");
        assert!(test.shown("Three."));
        assert!(test.heard().lines().any(|line| line.contains("And then?") && line.contains(r#"Not heard yet: \"One onion.\""#)), "{}", test.heard());
    }

    #[test]
    fn what_its_chat_brings_is_said_in_its_words_and_it_uses_no_tool_for_that() {
        let test = half("acp-news", r#"*'is done'*'E77.txt is saved'*) uses xdive_actors '{}'; says 'It is in.'; over;;"#);
        test.chat_brings("E77.txt is saved.");
        assert!(!test.before("It is in.").expect("in the words in which they talk").contains("E77"));
        assert!(test.heard().contains(&says("only_talks")), "{}", test.heard());
    }

    #[test]
    fn what_comes_to_its_address_after_an_answer_is_not_done() {
        let test = half("acp-late", r#"*'Go'*) says 'Gone.'; over; sleep 0.4; calls xdive_actors '{"aloud":"Too late."}';;"#);
        test.told("Go");
        assert!(test.shown("Gone.") && comes_true(|| test.heard().contains(&says("not_done"))), "{}", test.heard());
        assert!(!test.meanwhile(300).contains("Too late."));
    }

    #[test]
    fn its_row_shuts_every_tool_but_the_one_that_reaches_ours() {
        let row = crate::live_half::row_of("antigravity");
        let hook = &row["alone"]["config/hooks.json"]["only-ours"]["PreToolUse"][0];
        assert!(hook["hooks"][0]["command"].as_str().unwrap().contains(r#""decision":"deny""#));
        // The pattern says no to every other name, letter by letter.
        let shuts = |name: &str| (0..6).find(|at| name.as_bytes().get(*at) != Some(&b"call_m"[*at])).is_some_and(|at| name.len() > at);
        assert_eq!(hook["matcher"], "([^c]|c[^a]|ca[^l]|cal[^l]|call[^_]|call_[^m]).*");
        assert!(["search_web", "write_file", "read_file", "run_command", "click"].into_iter().all(shuts) && !shuts(row["its_call"]["is"].as_str().unwrap()));
        assert!(row["its_tools"].as_str().unwrap().contains(OURS) && row["its_tools"].as_str().unwrap().contains("{tools}"));
        for key in ["name", "is", "server", "tool", "asks"] { assert!(row["its_call"][key].is_string(), "{key}"); }
    }
}
