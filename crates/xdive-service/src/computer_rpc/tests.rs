//! What an AI gets when it looks, finds and acts, tried on an app that is only pretended.

use super::*;
use crate::live_pictures::{take, tests::App as Screen};
use crate::owner_rules::RULES_FILE;
use crate::state::ServiceConfig;
use std::collections::VecDeque;
use surface_bridge_engine::room_crypto::{open_envelope, RoomDataKey};
use std::io::{BufRead, BufReader};
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Instant;

/// An app as the service sees it: it says what is on its screen, gives the person's answer to every question, and does what it
/// is told. Everything that reached it is in `seen`, a question with a ? behind it.
struct App {
    state: Arc<ServiceState>,
    is: Arc<Mutex<Pretended>>,
    tell: mpsc::Sender<String>,
}

#[derive(Default)]
struct Pretended {
    preview: Value,
    window_element: Value,
    target_session: Value,
    /// Whose the last action was.
    by: String,
    things: Vec<Value>,
    name: Option<&'static str>,
    pointer: Option<(i32, i32)>,
    persons_pointer: Option<(i32, i32)>,
    /// The places of the windows, front first, and which of them are closed to AIs.
    windows: Value,
    closed: Value,
    /// `{on, return}`: what has the keyboard, and the button Return presses.
    keyboard: Value,
    /// Who asked last, as the person's card says it.
    asked_by: Value,
    /// How many questions were taken back.
    taken_back: usize,
    /// What the person says when they are asked. `None`: nobody is there.
    allows: Option<bool>,
    /// The AI that asks. It hangs up as soon as the question is there.
    hangs_up: Option<UnixStream>,
    /// What it answers to the next commands, instead of that they worked.
    answers: VecDeque<Value>,
    /// It isn't done with any command yet, and the person hasn't answered.
    is_busy: bool,
    /// What is on the screen after the next command.
    then: Option<Vec<Value>>,
    /// For so many more looks there are only windows: the program was just asked for its names.
    names_in: u32,
    lists: u32,
    /// In which app it looked last.
    looked_in: Value,
    /// Why it does not draw the next marks.
    draws_not: VecDeque<Value>,
    /// The marks that reached it since the last answer.
    marked: Vec<String>,
    /// How big the picture is that the last mark was measured in.
    measured_in: Value,
    /// The last marks as the app got them.
    marks: Value,
    /// The person hasn't let it read names yet.
    reads_no_names: bool,
    /// It has no time to say what is on the screen.
    is_silent: bool,
    /// Why it does not change the cursors.
    changes_not: Option<&'static str>,
    seen: Vec<String>,
    /// Which look the last command says it was judged after.
    judged: Value,
    has_heard_all: bool,
}

/// A mark as it reached the app: `circle 100 200 80 30 #2`, and what else it has.
fn drawn(mark: &Value) -> String {
    let spot = |spot: &Value| {
        let words = spot["words"].as_str().map(|words| format!(" at {words:?}")).unwrap_or_default();
        let number = spot["n"].as_u64().map(|n| format!(" #{n}")).unwrap_or_default();
        format!("{} {} {} {}{number}{words}", spot["x"], spot["y"], spot["w"], spot["h"])
    };
    let at = mark["at"].as_array().unwrap().iter().map(spot).collect::<Vec<_>>().join(" + ");
    let to = mark.get("to").map(|to| format!(" to {}", spot(to))).unwrap_or_default();
    let more: Vec<String> = ["number", "text", "draw"].iter().filter_map(|key| Some(format!(" {key} {}", mark.get(*key)?))).collect();
    let keeps = if mark.get("seconds").is_none() { " keep" } else { "" };
    format!("{} {at}{to}{}{keeps}", mark["kind"].as_str().unwrap(), more.concat()).replace("  ", " ")
}

/// What an AI hears about keys that name no thing.
const SENT: &str = "(ok, in the window \"Home\" of Bank)";

/// What an AI hears when the person said no to this.
fn declined(question: &str) -> String {
    format!("(declined: the person was asked '{question}?' and said no)")
}

fn thing(role: &str, name: &str, x: i32, y: i32, w: i32, h: i32) -> Value {
    json!({ "role": role, "title": name, "x": x, "y": y, "w": w, "h": h })
}

/// A bank: things that are harmless, things that are not, and some that cannot be told apart by their name.
fn bank() -> Vec<Value> {
    let mut nameless = thing("AXButton", "", 300, 400, 30, 30);
    nameless["inside"] = json!("Anna");
    let mut open_files = thing("AXLink", "Open", 100, 500, 40, 20);
    open_files["inside"] = json!("Files");
    let mut open_photos = thing("AXLink", "Open", 100, 540, 40, 20);
    open_photos["inside"] = json!("Photos");
    vec![
        thing("AXButton", "Delete account", 100, 100, 120, 30), // 1
        thing("AXButton", "Next", 100, 200, 80, 30),            // 2
        thing("AXTextField", "Notes", 100, 300, 200, 30),       // 3
        nameless,                                               // 4
        thing("AXRow", "Anna", 100, 400, 240, 30),              // 5
        thing("AXStaticText", "Next", 110, 205, 40, 20),        // 6
        open_files,                                             // 7
        open_photos,                                            // 8
        thing("AXDockItem", "Trash", 900, 700, 40, 40),         // 9
    ]
}

impl App {
    fn open(things: Vec<Value>) -> Self {
        Self::with_rules(things, "")
    }

    /// `rules`: the person's own, as Settings saves them.
    fn with_rules(things: Vec<Value>, rules: &str) -> Self {
        Self::on(ServiceState::new, things, rules)
    }

    fn on(service: fn(ServiceConfig) -> ServiceState, things: Vec<Value>, rules: &str) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        // What no list names is looked for in the picture, by the model on this computer. Here it is only words that count.
        static NO_MODEL: std::sync::Once = std::sync::Once::new();
        NO_MODEL.call_once(|| std::env::set_var("XDIVE_LITERT_DISABLE", "1"));
        let dir = std::env::temp_dir().join(format!("xdive-act-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(RULES_FILE), if rules.is_empty() { r#"{"rules":[]}"# } else { rules }).unwrap();
        let config = ServiceConfig { auto_approve_rules_path: dir.join("auto-approve-rules.json"), enable_native_engines: true, ..ServiceConfig::default() };
        let state = Arc::new(service(config));
        let is = Arc::new(Mutex::new(Pretended { things, allows: Some(false), ..Pretended::default() }));
        let (tell, told) = mpsc::channel::<String>();
        state.computer_rpc().attach_session_owned("pretended", true, tell.clone());
        let (its, service) = (Arc::clone(&is), Arc::downgrade(&state));
        thread::spawn(move || {
            for raw in told {
                let Some(state) = service.upgrade() else { return };
                let said: Value = serde_json::from_str(&raw).unwrap();
                its.lock().unwrap().hears(said["type"].as_str().unwrap(), &said["data"], state.computer_rpc());
            }
        });
        Self { state, is, tell }
    }

    fn call(&self, ask: Value) -> Value {
        self.state.computer_rpc().op_act(&self.state, ask.as_object().unwrap()).unwrap_or_else(|e| json!(e.message()))
    }

    /// One line of one AI, and what is said behind it.
    fn act(&self, line: &str) -> String {
        let answer = self.call(json!({ "client": "claude-code", "lines": [line], "confirm_timeout_ms": 1000 }));
        answer[0].as_str().and_then(|answer| answer.strip_prefix(line)).unwrap_or_else(|| panic!("{line}: {answer}")).trim().to_string()
    }

    /// What an AI is told when it marks something, and what the app drew.
    fn mark(&self, ask: Value) -> (String, Vec<String>) {
        let mut ask = ask.as_object().unwrap().clone();
        ask.entry("client").or_insert(json!("claude-code"));
        let told = self.state.computer_rpc().op_mark(&self.state, &ask);
        // Its marks count up for everybody, so a test reads them as "m".
        let told = told.map_or_else(|e| format!("no: {}", e.message()), |told| told.as_str().unwrap().to_string());
        let words: Vec<String> = told.split('"').map(|part| if part.strip_prefix('m').is_some_and(|n| n.parse::<u64>().is_ok()) { "m".to_string() } else { part.to_string() }).collect();
        let mut told = words.join("\"");
        // Its receipt names each mark that reached the app: "m1" is the first of this call.
        for (n, id) in (1..).zip(std::mem::take(&mut self.is().marked)) {
            told = told.replace(&format!(" {id}: "), &format!(" m{n}: "));
        }
        (told, self.seen())
    }

    /// What an AI is told when it changes cursors, and what the app was asked for.
    fn cursor(&self, ask: Value) -> (String, Vec<String>) {
        let mut ask = ask.as_object().unwrap().clone();
        ask.entry("client").or_insert(json!("claude-code"));
        let told = self.state.computer_rpc().op_cursor(&self.state, &ask);
        (told.map_or_else(|e| format!("no: {}", e.message()), |told| told.as_str().unwrap().to_string()), self.seen())
    }

    /// The list as an AI reads it.
    fn look(&self, ask: Value) -> String {
        let mut ask = ask.as_object().unwrap().clone();
        ask.entry("client").or_insert(json!("claude-code"));
        ask.insert("in_words".into(), json!(true));
        self.state.computer_rpc().op_elements(&ask).map_or_else(|e| e.message().to_string(), |list| list.as_str().unwrap().to_string())
    }

    fn is(&self) -> std::sync::MutexGuard<'_, Pretended> {
        self.is.lock().unwrap()
    }

    /// What reached it since the last time.
    fn seen(&self) -> Vec<String> {
        // It hears everything in order, so once it heard this, it heard all that was said before.
        self.tell.send(json!({ "type": "is that all" }).to_string()).unwrap();
        while !std::mem::take(&mut self.is().has_heard_all) {
            thread::yield_now();
        }
        std::mem::take(&mut self.is().seen)
    }
}

impl Pretended {
    fn hears(&mut self, what: &str, data: &Value, hub: &ComputerRpcHub) {
        match what {
            "ax.query" if self.reads_no_names => {
                hub.resolve_ax_result(&json!({ "query_id": data["query_id"], "error": "accessibility_off", "elements": [], "frame": [1280, 827] }));
            }
            "ax.query" if self.is_silent => {}
            "ax.query" => {
                self.lists += 1;
                self.looked_in = data["app"].clone();
                let coming = self.names_in > 0;
                self.names_in = self.names_in.saturating_sub(1);
                let things: Vec<Value> = self.things.iter().enumerate().map(|(i, thing)| {
                    let mut thing = thing.clone();
                    thing["n"] = json!(i + 1);
                    thing
                }).filter(|thing| !coming || thing["role"] == "AXWindow").collect();
                hub.resolve_ax_result(&json!({ "query_id": data["query_id"], "table": format!("e{}", self.lists), "app": self.name, "frame": [1000, 800], "elements": things, "windows": self.windows, "closed": self.closed, "pointer": self.pointer, "persons_pointer": self.persons_pointer, "keyboard": self.keyboard, "coming": coming }));
            }
            "confirm.request" => {
                self.seen.push(format!("{}?", data["summary"].as_str().unwrap()));
                self.asked_by = data["who"].clone();
                if let Some(ai) = self.hangs_up.take() {
                    hangs_up(ai);
                }
                if !self.is_busy {
                    hub.resolve_confirm_reply(data["confirm_id"].as_str().unwrap(), self.allows);
                }
            }
            "session.configure" => self.target_session = data["actor_session"].clone(),
            "computer.safety.started" => self.preview = data.clone(),
            "computer.commands" => {
                let command = &data["cmds"][0];
                if self.preview["cmd_id"] == command["cmd_id"] {
                    assert_eq!(self.preview["by"], command["by"]);
                    assert_eq!(self.preview["element"], command["element"]);
                }
                self.window_element = command["window_element"].clone();
                self.by = command["by"].as_str().unwrap().to_string();
                self.judged = command["judged"].clone();
                let list = command["element"]["table"].as_str().map(|list| format!(" of {list}")).unwrap_or_default();
                self.seen.push(format!("{}{list}", command["line"].as_str().unwrap()));
                let is_keys = list.is_empty() && command["line"].as_str().is_some_and(|line| line.starts_with("type ") || line.starts_with("press "));
                let went = if is_keys { json!({ "app": "Bank", "window": "Home" }) } else { Value::Null };
                let mut answer = self.answers.pop_front().unwrap_or(json!({ "ok": true, "observed": went }));
                answer["cmd_id"] = command["cmd_id"].clone();
                if let Some(then) = self.then.take() {
                    self.things = then;
                }
                if !self.is_busy {
                    hub.resolve_command_results(&json!({ "results": [answer] }));
                }
            }
            "confirm.withdrawn" => self.taken_back += 1,
            "mark.show" if data["edit"]["action"] == "read" => {
                let seen = json!({"drawing": [{"ref": "ring", "by": "actor:human"}]});
                hub.resolve_command_results(&json!({ "results": [{ "cmd_id": data["cmd_id"], "ok": true, "observed": seen }] }));
            }
            "mark.show" => {
                self.marks = data["marks"].clone();
                let marks: Vec<Value> = data["marks"].as_array().unwrap().iter().map(|mark| {
                    self.seen.push(drawn(mark));
                    self.marked.push(mark["id"].as_str().unwrap().to_string());
                    self.measured_in = mark["at"][0]["of"].clone();
                    let mut answer = self.draws_not.pop_front().unwrap_or(json!({ "ok": true }));
                    answer["id"] = mark["id"].clone();
                    answer
                }).collect();
                hub.resolve_command_results(&json!({ "results": [{ "cmd_id": data["cmd_id"], "ok": true, "observed": { "marks": marks } }] }));
            }
            "mark.clear" => {
                self.seen.push(format!("clear {}", data["ids"]));
                hub.resolve_command_results(&json!({ "results": [{ "cmd_id": data["cmd_id"], "ok": true, "observed": { "cleared": 2 } }] }));
            }
            "cursor.change" => {
                let said: Map<String, Value> = data.as_object().unwrap().iter().filter(|(key, value)| *key != "cmd_id" && !value.is_null()).map(|(key, value)| (key.clone(), value.clone())).collect();
                self.seen.push(json!(said).to_string());
                hub.resolve_command_results(&json!({ "results": [{ "cmd_id": data["cmd_id"], "ok": self.changes_not.is_none(), "observed": { "says": self.changes_not.unwrap_or("Done.") } }] }));
            }
            "say" | "computer.escalated" => self.seen.push(what.to_string()),
            "is that all" => self.has_heard_all = true,
            _ => {}
        }
    }
}

#[test]
fn a_thing_is_pressed_by_its_name_its_number_or_its_place() {
    let app = App::open(bank());
    app.look(json!({})); // now it knows the numbers
    for (line, answer, reached) in [
        ("click @\"Next\"", "(ok, \"Next\", a button)", "press #2 of e2"),
        ("click the Next button", "(ok, \"Next\", a button)", "press #2 of e3"),
        ("press #2", "(ok, \"Next\", a button)", "press #2 of e4"),
        ("click 130 215", "(ok, \"Next\", a button)", "click 130 215"),
        ("double \"Next\"", "(ok, \"Next\", a button)", "double 140 215"),
        ("click \"Next\" right", "(ok, \"Next\", a button)", "click 140 215 right"),
        ("type \"hello\" into Notes", "(ok, \"Notes\", a field)", "type #3 \"hello\" of e8"),
        ("focus Notes", "(ok, \"Notes\", a field)", "focus #3 of e9"),
        ("scroll down in Notes", "(ok, \"Notes\", a field)", "scroll 200 315 0 500"),
        ("scroll down", "(ok)", "scroll 500 400 0 500"),
        ("press cmd+l", SENT, "press cmd+l"),
        ("say \"hi\"", "(ok)", "say"),
    ] {
        assert_eq!((app.act(line), app.seen()), (answer.to_string(), vec![reached.to_string()]), "{line}");
    }
    // A line break can send what is typed, so that is asked first.
    app.is().allows = Some(true);
    assert_eq!(app.act("type \"one\ntwo\""), SENT);
    assert_eq!(app.seen(), ["Type \"one two\"?", "type \"one\\ntwo\""]);
}

#[test]
fn a_named_scroll_and_click_keep_their_window_but_a_coordinate_names_nothing() {
    let app = App::open(bank());
    for (line, n) in [("scroll down in Notes", 3), ("double Next", 2), ("right_click Next", 2), ("click 130 215", 0), ("scroll down", 0)] {
        assert!(app.act(line).starts_with("(ok"), "{line}");
        let reference = app.is().window_element.clone();
        if n == 0 {
            assert!(reference.is_null(), "{line}");
        } else {
            assert_eq!(reference["n"], n, "{line}");
            assert!(reference["table"].is_string());
        }
    }
}

#[test]
fn a_name_that_fits_no_one_thing_is_a_question_and_its_numbers_work() {
    let app = App::open(bank());
    assert_eq!(app.act("click Open"), "(error: 2 things are named \"Open\", from the top: #1 \"Open\" (link, in \"Files\"), #2 \"Open\" (link, in \"Photos\").)");
    assert_eq!(app.act("click #2"), "(ok, \"Open\", a link)");
    assert_eq!(app.seen(), ["press #8 of e2"]);
    assert!(app.act("click Zebra").starts_with("(error: Nothing on the screen is named \"Zebra\"."));
    assert!(app.seen().is_empty());
}

#[test]
fn one_scrolls_in_a_list_and_drops_on_it_by_its_name() {
    let mut things = bank();
    things.push(thing("AXTable", "Customers", 400, 100, 500, 600));
    let app = App::open(things);
    for (line, answer, reached) in [
        ("scroll down in \"Customers\"", "(ok, \"Customers\", a table)", "scroll 650 400 0 500"),
        ("drag Anna to \"Customers\"", "(ok, \"Anna\", a row)", "drag 220 415 650 400"),
    ] {
        assert_eq!((app.act(line), app.seen()), (answer.to_string(), vec![reached.to_string()]), "{line}");
    }
    assert_eq!(app.act("click Customers"), "(error: \"Customers\" is a table. Name the thing in it that you mean.)");
    assert!(app.seen().is_empty());
}

#[test]
fn a_number_means_one_thing_for_good() {
    let app = App::open(bank());
    let list = app.look(json!({}));
    assert!(list.starts_with("#1 button \"Delete account\"\n#2 button \"Next\"\n#3 field \"Notes\"\n#4 button, in \"Anna\"\n"), "{list}");
    // The first button is gone, so in the app's own list everything has another number.
    let mut left = bank();
    left.remove(0);
    left.push(thing("AXButton", "Pay now", 500, 100, 80, 30));
    app.is().things = left;
    assert_eq!(app.act("click #2"), "(ok, \"Next\", a button)");
    assert_eq!(app.seen(), ["press #1 of e2"]);
    let gone = app.act("click #1");
    assert!(gone.starts_with("(error: #1 was \"Delete account\", a button. It is gone"), "{gone}");
    assert_eq!(app.look(json!({ "query": "pay" })), "#10 button \"Pay now\"");
    assert_eq!(app.look(json!({ "role": "button" })), "#2 button \"Next\"\n#4 button, in \"Anna\"\n#10 button \"Pay now\"");
    // Another AI has its own numbers.
    assert_eq!(app.look(json!({ "client": "codex", "query": "pay" })), "#1 button \"Pay now\"");
    assert!(app.act("click #99").contains("#99 is no number you were given"));
}

/// "Make this one darker."
#[test]
fn a_list_says_what_the_person_points_at() {
    let app = App::open(bank());
    app.is().persons_pointer = Some((120, 210));
    // The word on the button is the smallest thing there.
    assert!(app.look(json!({})).starts_with("The person's pointer is on this: #6 text \"Next\"\n\n#1 button \"Delete account\"\n"), "{}", app.look(json!({})));
    assert!(!app.look(json!({ "role": "button" })).contains("pointer"), "it asked for buttons only");
    for nowhere in [None, Some((990, 790))] {
        app.is().persons_pointer = nowhere;
        assert!(app.look(json!({})).starts_with("#1 button"));
    }
    // It stands at the end of a very long list, on a page that has a name, too.
    let app = App::open([vec![thing("AXGroup", "Songs", 0, 0, 1000, 800)], (0..400).map(|nth| thing("AXButton", &format!("Song {nth}"), nth % 20 * 40, nth / 20 * 30, 40, 30)).collect()].concat());
    app.is().persons_pointer = Some((790, 590));
    let told = app.look(json!({}));
    assert!(told.starts_with("The person's pointer is on this: #150 button \"Song 399\"\n") && told.contains("These are 150 of 401 things."), "{told}");
}

#[test]
fn an_ai_that_leads_somebody_through_xdive_knows_the_way() {
    let app = App::open(bank());
    let mut own = thing("AXButton", "Screens", 900, 60, 30, 30);
    (own["app"], own["help"]) = (json!("xDive"), json!("Every AI's own desktop."));
    app.is().things = vec![own];
    app.is().name = Some("xDive");
    let all = app.look(json!({ "app": "xDive" }));
    assert!(all.starts_with("xDive:\n#1 button \"Screens\": Every AI's own desktop.\n\nOnly the person presses something in xDive."), "{all}");
    assert!(all.contains("\n- Settings: ") && all.contains("\n- Drops inbox: "), "{all}");
    // With words only what they fit, and with words that fit nothing the whole way.
    let some = app.look(json!({ "app": "xdive", "query": "Screens" }));
    assert!(some.contains("\n- Screens: ") && !some.contains("\n- Settings: "), "{some}");
    assert!(app.look(json!({ "app": "xDive", "query": "the new designs" })).contains("\n- Settings: "));
    assert!(!app.look(json!({ "app": "Bank" })).contains("Only the person presses"));
    // It says on which page something is, also when that isn't open.
    let hours = app.look(json!({ "app": "xDive", "query": "quiet hours" }));
    assert!(hours.contains("\n- Voice: Sidebar row Voice. On it: Microphone, ") && !hours.contains("\n- Settings: "), "{hours}");

    // What xDive last said about itself is no answer about an app that has no time.
    app.look(json!({ "app": "xDive" }));
    app.is().is_silent = true;
    assert!(!app.look(json!({ "app": "Bank", "timeout_ms": 50 })).contains("Screens"));
    assert!(app.look(json!({ "app": "xDive", "timeout_ms": 50 })).contains("button \"Screens\""));
    app.is().is_silent = false;
    // In Private mode the answer is about the one app AIs may see, whatever they ask for.
    app.is().things = bank();
    app.is().name = Some("Bank");
    assert!(!app.look(json!({ "app": "xDive" })).contains("Only the person presses"));
}

#[test]
fn a_list_says_which_app_it_is_and_what_to_do_when_nothing_fits() {
    let app = App::open(bank());
    app.is().name = Some("Bank");
    assert!(app.look(json!({})).starts_with("Bank:\n#1 button \"Delete account\"\n"));
    assert_eq!(app.look(json!({ "role": "slider" })), "There is no slider on the screen now. What is there: Dock icon, button, field, link, row, text.");
    assert_eq!(app.look(json!({ "query": "Nxt" })), "Nothing on the screen is named \"Nxt\". The closest: #2 \"Next\" (button, top left).");
    app.is().things = Vec::new();
    assert_eq!(app.look(json!({})), "Nothing on the screen has a name now.");
    app.is().things = (0..400).map(|i| thing("AXButton", &format!("Number {i}"), 0, 30 * i, 80, 20)).collect();
    let many = app.look(json!({}));
    assert!(many.ends_with("\n\nThese are 150 of 400 things. To see others, name an app, a role or some words in query."), "{many}");
}

/// Slack and everything else that is made like a web page says no names until it is asked. Its window is called something, though.
#[test]
fn a_program_that_only_begins_to_say_its_names_is_waited_for() {
    let mut things = bank();
    things.push(thing("AXWindow", "What comes next", 0, 0, 1000, 800));
    let app = App::open(things);
    let asked_for_names = |looks: u32| app.is().names_in = looks;
    asked_for_names(2);
    assert_eq!(app.mark(json!({ "at": "Next" })).1, ["circle 100 200 80 30 #2"], "round the button, not round the window");
    asked_for_names(2);
    assert_eq!(app.act("click \"Next\""), "(ok, \"Next\", a button)");
    asked_for_names(2);
    assert!(app.look(json!({})).contains("button \"Next\""), "the first look is whole");
    // Whoever has no time to wait hears what there is.
    asked_for_names(u32::MAX);
    let looks = app.is().lists;
    assert_eq!(app.look(json!({ "timeout_ms": 1000 })), "#10 window \"What comes next\"");
    assert_eq!(app.is().lists, looks + 1, "at once");
}

#[test]
fn data_for_a_program_has_the_app_the_window_and_the_same_numbers() {
    let app = App::open(bank());
    let hub = app.state.computer_rpc();
    hub.sync_session_config(Some("background"), Some("Bank"), None);
    let look = || hub.op_elements(json!({ "client": "a", "role": "AXButton" }).as_object().unwrap()).unwrap();
    let list = look();
    assert_eq!((&list["source"], &list["target_app"], &list["session_id"], &list["count"]), (&json!("live_ws"), &json!("Bank"), &json!("pretended"), &json!(3)));
    assert_eq!(list["elements"][1]["n"], 2);
    let found = hub.op_find(&app.state, json!({ "target": "@\"Next\"" }).as_object().unwrap()).unwrap();
    assert_eq!((&found["found"], &found["ref"], &found["x"], &found["y"]), (&json!(true), &json!("t1"), &json!(140), &json!(215)));
    assert_eq!(app.act("click @t1"), "(ok, \"Next\", a button)");
    let open = hub.op_find(&app.state, json!({ "query": "Open" }).as_object().unwrap()).unwrap();
    assert!(open["error"].as_str().unwrap().starts_with("2 things are named \"Open\""));
}

#[test]
fn what_only_the_picture_shows_is_clicked_and_then_typed_into() {
    let app = App::open(bank());
    let seen = ResolvedTarget { table_id: None, thing: None, x: 110, y: 310, ..ResolvedTarget::of("the notes", &AxSnapshotTable::default(), &Default::default(), "grounder:eyes", 0.9) };
    app.state.computer_rpc().remember(seen);
    assert_eq!(app.act("type \"hello\" into @t1"), SENT);
    assert_eq!(app.seen(), ["click 110 310", "type \"hello\""]);
}

#[test]
fn detailed_actions_report_the_apps_route_even_when_a_named_control_falls_back() {
    let app = App::open(bank());
    for (line, via) in [("click Next", "pid-events"), ("click Next", "ax-press"), ("wait 1", "noop")] {
        app.is().answers = [json!({"ok": true, "observed": {"via": via}})].into();
        let reply = app.call(json!({"client": "a", "lines": [line], "detailed": true}));
        assert_eq!(reply["executed_rung_id"], via, "{reply}");
        assert_eq!(reply["attempts"].as_array().unwrap().last().unwrap()["tier_or_rung"], via);
    }
}

#[test]
fn a_thing_that_changed_in_that_moment_is_found_again_once() {
    let app = App::open(bank());
    let stale = || json!({ "ok": false, "error": "stale_target" });
    let mut moved = bank();
    moved.insert(0, thing("AXButton", "New", 0, 0, 10, 10));
    app.is().answers = [stale()].into();
    app.is().then = Some(moved);
    let answer = app.call(json!({ "client": "a", "lines": ["click Next"], "detailed": true }));
    assert_eq!(app.seen(), ["press #2 of e1", "press #3 of e2"]);
    assert!(answer["executed_rung_id"].is_null());
    assert_eq!((&answer["ok"], &answer["landed"], &answer["fallback_reasons"][0]["reason"]), (&json!(true), &json!(true), &json!("stale_target_retry")));

    app.is().answers = [stale(), stale(), stale()].into();
    assert!(app.act("click Next").starts_with("(error: it changed or went away in that moment. Look again"));
    assert_eq!(app.seen().len(), 2);
}

#[test]
fn the_first_line_that_does_not_work_ends_the_call() {
    let app = App::open(bank());
    app.is().answers = [json!({ "ok": true }), json!({ "ok": false, "error": "element_disabled" })].into();
    let answer = app.call(json!({ "client": "a", "lines": ["click Next", "click Notes", "type \"x\"", "press return"] }));
    assert_eq!(answer, json!([
        "click Next (ok, \"Next\", a button)",
        "click Notes (error: it is dimmed, so it can't be used now)",
        "The 2 lines after it were not done, because each step builds on the one before."
    ]));
    assert_eq!(app.seen(), ["press #2 of e1", "press #3 of e2"]);
    // One text with a line for each works too.
    let answer = app.call(json!({ "client": "a", "lines": "click Next\n\npress return\n" }));
    assert_eq!(answer, json!(["click Next (ok, \"Next\", a button)", "press return (ok, in the window \"Home\" of Bank)"]));
    assert_eq!(app.call(json!({ "lines": [] })), json!("Give at least one line in lines, like click \"Send\"."));
    assert!(app.act("jump up and down").starts_with("(error: that begins with nothing xDive can do."));
}

/// The cursor of that chat does it on the screen.
#[test]
fn an_action_says_which_chat_it_comes_from() {
    let app = App::open(bank());
    app.act("click Next");
    assert_eq!(app.is().by, "claude-code", "nobody said which chat it is");
    let here = json!({ "kind": "claude", "where": { "CLAUDE_CODE_SESSION_ID": "chat-1" } });
    app.state.register_present("claude-code", here.as_object().unwrap()).unwrap();
    app.act("click Next");
    assert_eq!(app.is().by, "claude-code", "the action is attributed to the live connection");
    let chat = app.state.session_of("claude-code").expect("registered chat");
    assert_ne!(chat, "chat-1", "a claimed session label is not a chat identity");
    crate::socket::dispatch_op(&app.state, "set_target", json!({ "app": "Mail" }).as_object().unwrap(), Some("claude-code"), None).unwrap();
    app.seen();
    assert_eq!(app.is().target_session, chat);
}

#[test]
fn without_the_app_nothing_is_done_and_it_says_so() {
    let app = App::open(bank());
    app.state.computer_rpc().detach_session("pretended");
    for line in ["click Next", "circle 400 300 40", "say \"hi\""] {
        assert_eq!(app.call(json!({ "lines": [line] })), json!(MAY_NOT_LOOK), "{line}");
    }
}

/// Chromium says what a choice is called in its value (Dia, Dec 25 2026). It was pressed as "something without a name".
#[test]
fn a_choice_of_a_pages_drop_down_is_judged_by_its_words() {
    let choice = |words: &str, y: i32| {
        let mut it = thing("AXMenuItem", "", 100, y, 120, 20);
        it["value"] = json!(words);
        it
    };
    let app = App::open(vec![choice("Technology", 100), choice("Delete account", 130)]);
    app.look(json!({}));
    assert_eq!(app.act("click #1"), "(ok, \"Technology\", a menu item)");
    assert!(app.act("click #2").starts_with("(declined: "));
    assert_eq!(app.seen().into_iter().filter(|seen| seen.ends_with('?')).collect::<Vec<_>>(), ["Press \"Delete account\"?"]);
}

/// It lists each choice twice in the same place, one with its words as a title and one with them as a value. Either can be pressed.
#[test]
fn a_choice_that_is_listed_twice_can_be_pressed() {
    let by_value = |words: &str, y: i32| {
        let mut it = thing("AXMenuItem", "", 100, y, 120, 20);
        it["value"] = json!(words);
        it
    };
    let app = App::open(vec![by_value("Music", 100), thing("AXMenuItem", "Music", 100, 100, 120, 20), by_value("Technology", 130), thing("AXMenuItem", "Technology", 100, 130, 120, 20)]);
    app.look(json!({}));
    for line in ["click #3", "click #4", "click \"Technology\""] {
        assert_eq!(app.act(line), "(ok, \"Technology\", a menu item)", "{line}");
    }
}

/// The app opens no session before the person agreed. Even a picture that somehow got here isn't told then, and nothing is done.
#[test]
fn without_the_persons_yes_nothing_on_the_screen_is_told() {
    let (app, hub) = (App::open(bank()), ComputerRpcHub::new());
    hub.record_jpeg_frame(1, vec![0x11; 64]);
    let ai = json!({ "client": "claude-code", "question": "Is Next there?", "target": "Next", "at": "Next", "size": 2, "lines": ["click Next"] });
    let decides = json!({ "questions": [{ "name": "next", "kind": "predicate", "instructions": "Is Next there?" }] });
    let ai = ai.as_object().unwrap();
    let told = [
        hub.op_observe(&app.state, ai),
        hub.op_elements(ai),
        hub.op_find(&app.state, ai),
        hub.op_check(&app.state, ai),
        hub.op_decide(&app.state, decides.as_object().unwrap()),
        hub.op_act(&app.state, ai),
        hub.op_mark(&app.state, ai),
        hub.op_cursor(&app.state, ai),
    ];
    for (at, told) in told.into_iter().enumerate() {
        assert_eq!(told.unwrap_err().message(), MAY_NOT_LOOK, "{at}");
    }
}

/// By its name, by its number or by its place: xDive's own check knows what is about to be pressed.
#[test]
fn a_risky_button_asks_however_it_is_pressed_and_so_does_what_has_no_name() {
    let app = App::open(bank());
    app.look(json!({})); // now it knows the numbers
    for line in ["click @\"Delete account\"", "press #1", "click 130 115", "click 315 415", "click 900 900", "press cmd+q"] {
        assert!(app.act(line).starts_with("(declined: "), "{line}");
    }
    assert_eq!(app.seen(), [
        "Press \"Delete account\"?", "Press \"Delete account\"?", "Press \"Delete account\"?", "Press something without a name?",
        "Press something without a name?", "Press cmd+q (quits or closes)?",
    ]);
    for line in ["click Next", "click 130 215", "click 150 415", "type \"hello\" into Notes", "press cmd+l", "right_click \"Delete account\""] {
        assert!(app.act(line).starts_with("(ok"), "{line}");
    }
    assert!(app.act("type \"sudo rm -rf /\" into Notes").starts_with("(blocked: "));
    assert!(app.seen().iter().all(|seen| !seen.ends_with('?')));
    // An AI hears whether they said no or were not there. Neither counts as something that did not work.
    app.is().allows = None;
    for _ in 0..3 {
        assert_eq!(app.act("click \"Delete account\""), "(not done: the person was asked 'Press \"Delete account\"?' and did not answer. Tell them what you need, and try again when they are there)");
    }
    app.is().allows = Some(true);
    assert_eq!(app.act("click \"Delete account\""), "(ok, \"Delete account\", a button)");
}

#[test]
fn a_question_says_which_ai_asks() {
    let app = App::open(bank());
    app.state.register_present("claude-code", &Map::new()).unwrap();
    app.state.rename_peer_identity("claude-code", json!({ "name": "Rosa" }).as_object().unwrap()).unwrap();
    app.act("click \"Delete account\"");
    assert_eq!(app.is().asked_by, "Rosa");
}

/// A program another test starts at this moment holds the line, too, for as long as its start takes. Then only this ends it.
fn hangs_up(ai: UnixStream) {
    ai.shutdown(std::net::Shutdown::Both).unwrap();
}

/// Allow comes after the AI hung up: nothing is pressed, and the question goes away. When it was gone before, nobody is asked.
#[test]
fn a_yes_presses_nothing_once_its_ai_is_gone() {
    for (leaves, seen, taken_back) in [("never", 2, 0), ("when they are asked", 1, 1), ("before", 0, 0)] {
        let app = App::open(bank());
        app.is().allows = Some(true);
        let (ai, here) = UnixStream::pair().unwrap();
        let mut ai = Some(ai);
        if leaves == "before" {
            ai.take().map(hangs_up);
        }
        if leaves == "when they are asked" {
            app.is().hangs_up = ai.take();
        }
        let ask = json!({ "client": "claude-code", "lines": ["click \"Delete account\""] });
        let said = answering(&here, || app.call(ask));
        assert_eq!(said[0].as_str().unwrap().contains("(ok"), leaves == "never", "{leaves}: {said}");
        assert_eq!((app.seen().len(), app.is().taken_back), (seen, taken_back), "{leaves}");
        drop(ai);
    }
}

/// The list of one app has the things of all its windows, and doesn't say which window is in front.
#[test]
fn a_click_by_its_place_asks_when_anything_that_lies_there_is_risky() {
    let window = |name: &str, x: i32| thing("AXWindow", name, x, 0, 600, 500);
    let (delete, link) = (thing("AXButton", "Delete account", 90, 100, 200, 30), thing("AXLink", "More", 100, 100, 40, 30));
    let click = |things: Vec<Value>, name: Option<&'static str>, line: &str| {
        let app = App::open(things);
        app.is().name = name;
        (app.act(line), app.seen())
    };
    let asked = |question: &str| (declined(question), vec![format!("{question}?")]);
    // The harmless link behind it is smaller, so it was the one that was judged.
    let both = vec![window("Terms", 0), delete, window("News", 50), link.clone()];
    assert_eq!(click(both.clone(), Some("Bank"), "click 110 115"), asked("Press \"Delete account\" in Bank"));
    // What lies in front isn't in the list at all, and two windows are there.
    let two = vec![window("Terms", 0), window("News", 50), link.clone()];
    assert_eq!(click(two.clone(), Some("Bank"), "click 110 115"), asked("Press something without a name in Bank"));
    // One window, a place only one of them has, or the whole screen, where what is covered isn't listed: as before.
    for (things, name) in [(vec![window("Delete account", 0), link.clone()], Some("Bank")), (vec![window("Terms", 0), window("News", 700), link.clone()], Some("Bank")), (two, None)] {
        assert_eq!(click(things, name, "click 110 115").1, ["click 110 115"]);
    }
    // By its name, only that thing counts.
    assert!(click(both, Some("Bank"), "click \"More\"").0.starts_with("(ok"));
}

/// The list has only what lies under it, so the person was asked about something in the app below.
#[test]
fn a_click_by_its_place_on_an_app_that_keeps_passwords_asks_nobody() {
    let app = App::open(bank());
    app.is().windows = json!([[900, 0, 100, 800], [100, 100, 500, 30], [0, 0, 1000, 800]]);
    app.is().closed = json!([1]);
    for line in ["click 130 115", "right_click 130 115", "drag 130 115 130 215", "drag 130 215 130 115"] {
        let said = app.act(line);
        assert!(said.starts_with("(error: ") && said.contains("keeps the person's passwords"), "{line}: {said}");
    }
    app.is().pointer = Some((130, 115));
    assert!(app.act("hold mouse").contains("keeps the person's passwords"));
    assert_eq!(app.seen(), Vec::<String>::new(), "nobody was asked and nothing was done");
    // Beside it, and where another window lies over it, everything is as it was.
    assert!(app.act("click 130 215").starts_with("(ok"));
    app.is().closed = json!([2]);
    assert_eq!(app.act("click 130 115"), declined("Press \"Delete account\""));
}

/// Seen in the browser Dia: it pressed "Count this press" and was told "Reload", from the page of the window behind.
#[test]
fn a_press_by_its_place_is_told_by_what_was_pressed() {
    let window = |name: &str, x: i32| thing("AXWindow", name, x, 0, 600, 500);
    let mut app = App::open(vec![window("Terms", 0), window("News", 50), thing("AXButton", "Reload", 100, 100, 40, 30)]);
    let mut told = |things: Option<Vec<Value>>, line: &str, observed: Value| {
        if let Some(things) = things { app = App::open(things); }
        app.is().allows = Some(true);
        app.is().name = Some("Bank");
        app.is().answers = [json!({ "ok": true, "observed": observed })].into();
        app.act(line)
    };
    let saw = |via: &str| json!({ "via": via, "role": "AXButton", "title": "Count this press" });
    assert_eq!(told(None, "click 110 115", saw("ax-press")), "(ok, \"Count this press\", a button)");
    // After a click with the mouse the app says what has the keyboard.
    assert_eq!(told(None, "click 110 115", saw("pid-events")), "(input sent, but what it pressed there isn't known. Look whether it did what you meant, or name the thing. Result unverified)");
    assert_eq!(told(None, "click \"Reload\"", saw("ax-press")), "(ok, \"Reload\", a button)");
    let one = vec![window("Terms", 0), thing("AXButton", "Reload", 100, 100, 40, 30)];
    assert_eq!(told(Some(one), "click 110 115", saw("pid-events")), "(input sent, \"Reload\", a button. Result unverified)", "a known target does not establish its effect");
}

/// The person swiped to another desktop. The press reached its window there, and nobody saw what it did.
#[test]
fn a_press_on_another_desktop_says_so() {
    let app = App::open(vec![thing("AXButton", "Send", 100, 100, 40, 30)]);
    app.is().allows = Some(true);
    let act = |answer: Value| {
        app.is().answers = [answer].into();
        app.act("click \"Send\"")
    };
    for route in ["pid-events", "hid-events"] {
        let result = act(json!({ "ok":true, "observed":{"via":route} }));
        assert!(result.contains("Result unverified") && !result.contains("(ok"));
    }
    let away = json!({ "via": "ax-press", "away": "true", "app": "Dia", "window": "ChatGPT" });
    assert_eq!(act(json!({ "ok": true, "observed": away })), "(ok, \"Send\", a button, in the window \"ChatGPT\" of Dia. It isn't on the desktop in view, so look with xdive_elements whether it worked)");
    assert_eq!(act(json!({ "ok": true, "observed": { "via": "ax-press" } })), "(ok, \"Send\", a button)", "in view it is as it was");
    assert!(act(json!({ "ok": false, "error": "press_unsure" })).ends_with("Look before you press it again)"));
    assert!(act(json!({ "ok": false, "error": "window_unknown" })).ends_with("Look with xdive_elements and try again)"));
    app.state.computer_rpc().lock().mode = "dry-run".to_string();
    assert!(!act(json!({ "ok": true, "observed": away })).contains("desktop in view"), "nothing was pressed");
}

/// Words can go to another app than the AI thinks. It hears where they went.
#[test]
fn an_ai_hears_where_its_keys_went() {
    let app = App::open(bank());
    let act = |line: &str, observed: Value| {
        app.is().answers = [json!({ "ok": true, "observed": observed })].into();
        app.act(line)
    };
    let field = |name: &str| json!({ "app": "Mail", "window": "Dear Anna", "role": "AXTextField", "title": name, "value": "x" });
    for (line, observed, said) in [
        ("press cmd+n", json!({ "app": "Notes", "window": "Groceries", "role": "AXTextArea" }), "(ok, in the window \"Groceries\" of Notes)"),
        ("type \"hi\"", field("To"), "(ok, into \"To\", a field in the window \"Dear Anna\" of Mail)"),
        ("type \"hi\" into Notes", field("Notes"), "(ok, \"Notes\", a field, in the window \"Dear Anna\" of Mail)"),
        ("type \"hi\"", json!({ "app": "Mail", "window": "Dear Anna" }), "(ok, in the window \"Dear Anna\" of Mail)"),
        // What nobody can say is said, never a plain ok.
        ("type \"hi\"", json!({ "app": "Mail", "window": "Dear Anna", "role": "AXWebArea" }), "(ok, in the window \"Dear Anna\" of Mail, but no field there has the cursor. Look whether it arrived, or name the field)"),
        ("type \"hi\"", json!({ "app": "Mail", "window": "", "role": "AXTextField", "title": "To" }), "(ok, into \"To\", a field in Mail, but which window isn't known. Look whether it arrived)"),
        ("press cmd+n", json!({ "app": "Notes" }), "(ok, in Notes, but which window isn't known. Look whether it arrived)"),
        ("press cmd+n", Value::Null, "(ok, but where it went isn't known. Look whether it arrived)"),
        // No keys, or a thing that is known by itself.
        ("scroll down", Value::Null, "(ok)"),
        ("type \"hi\" into Notes", json!({ "app": "Mail" }), "(ok, \"Notes\", a field)"),
    ] {
        assert_eq!(act(line, observed), said, "{line}");
    }
    app.state.computer_rpc().lock().mode = "guide".to_string();
    assert_eq!(act("press cmd+n", Value::Null), "(ok)", "nothing was sent");
}

/// The app takes more spellings than one. None of them gets past the check.
#[test]
fn another_spelling_is_judged_the_same() {
    let app = App::open(bank());
    for line in ["click(130, 115)", "- dblclick 130 115", "hotkey cmd+q", "press(win+q)", "tap \"Delete account\""] {
        assert!(app.act(line).starts_with("(declined: "), "{line}");
    }
    for line in ["write \"sudo rm -rf /\"", "1. type 'sudo rm -rf /'"] {
        assert!(app.act(line).starts_with("(blocked: "), "{line}");
    }
    assert!(app.act("sudo rm -rf /").starts_with("(error: "));
    assert_eq!(app.seen(), [
        "Press \"Delete account\"?", "Double-click \"Delete account\"?", "Press cmd+q (quits or closes)?", "Press win+q (quits or closes)?",
        "Press \"Delete account\"?",
    ]);
}

/// Return and Space do what a click does, so they are judged as that click.
#[test]
fn a_key_is_judged_by_what_it_presses() {
    let field = |role: &str, name: &str| json!({ "role": role, "placeholder": name, "x": 100, "y": 300, "w": 200, "h": 30 });
    let app = App::with_rules(bank(), r#"{"rules":[{"tool_id":"message_send","label":"Messages","decision":"ask"}]}"#);
    let press = |keyboard: Value, line: &str| {
        app.is().keyboard = keyboard;
        let said = app.act(line);
        (said, app.seen().into_iter().filter(|seen| seen.ends_with('?')).collect::<Vec<_>>())
    };
    let asks = |keyboard: Value, line: &str, question: &str| assert_eq!(press(keyboard, line), (declined(question), vec![format!("{question}?")]), "{line}");
    let goes = |keyboard: Value, line: &str| assert_eq!(press(keyboard, line), (SENT.to_string(), vec![]), "{line}");
    let (delete, next, nameless) = (thing("AXButton", "Delete account", 100, 100, 120, 30), thing("AXButton", "Next", 100, 200, 80, 30), thing("AXButton", "", 300, 400, 30, 30));

    // The button a window keeps for Return, or the thing that has the keyboard.
    asks(json!({ "on": field("AXTextField", "Name"), "return": delete }), "press return", "Press \"Delete account\"");
    asks(json!({ "on": delete }), "press enter", "Press \"Delete account\"");
    asks(json!({ "on": delete, "return": next }), "press space", "Press \"Delete account\"");
    asks(json!({ "on": nameless }), "press space", "Press something without a name");
    goes(json!({ "on": delete, "return": next }), "press return");
    goes(json!({ "on": delete }), "press shift+return");
    goes(json!({ "on": delete }), "press down");
    goes(json!({ "on": field("AXTextField", "Name") }), "press space");
    goes(Value::Null, "press return"); // nobody can tell

    // A field that sends what stands in it.
    asks(json!({ "on": field("AXTextArea", "Message #general"), "return": next }), "press return", "Send what stands in \"Message #general\" (your rule: Messages)");
    asks(json!({ "on": field("AXTextArea", "Message Body") }), "press cmd+return", "Send what stands in \"Message Body\" (your rule: Messages)");
    for (role, name) in [("AXTextArea", "Message Body"), ("AXTextField", "Search messages"), ("AXTextArea", "Notes")] {
        goes(json!({ "on": field(role, name) }), "press return");
    }
    // Return at the end of what is typed.
    let chat = json!({ "on": field("AXTextArea", "iMessage") });
    asks(chat.clone(), "type \"hi\\n\"", "Type \"hi\" and send it (your rule: Messages)");
    goes(chat, "type \"hi\"");
    asks(json!({ "on": field("AXTextField", "Name"), "return": delete }), "type \"Anna\\n\"", "Type \"Anna\", then press \"Delete account\"");
    asks(json!({ "return": delete }), "type \"Anna\\n\" into Notes", "Type \"Anna\" into \"Notes\", then press \"Delete account\"");
}

/// Tab to a button, then Return: the app says at that very moment what the key would press.
#[test]
fn a_key_the_app_held_back_is_judged_like_a_click_on_its_button() {
    let app = App::open(bank());
    app.is().allows = Some(true);
    let press = |held: Vec<Value>, line: &str| {
        app.is().answers = held.into_iter().map(|said| json!({ "ok": false, "error": "needs_a_look", "observed": said })).collect();
        let said = app.act(line);
        (said, app.seen().into_iter().filter(|seen| seen.ends_with('?')).collect::<Vec<_>>())
    };
    let on = |name: &str| json!({ "presses": name, "role": "AXButton" });
    let field = |names: &str| json!({ "presses": names, "in_a_field": "true" });
    assert_eq!(press(vec![], "press return"), (SENT.to_string(), vec![]), "it presses no button");
    assert!(app.is().judged.is_null());
    assert_eq!(press(vec![on("Next")], "press space"), (SENT.to_string(), vec![]));
    assert!(app.is().judged.as_str().is_some_and(|id| id.starts_with("c_")), "it says which look it was");
    for line in ["press return", "press space", "hold return", "type \" \""] {
        let (said, asked) = press(vec![on("Delete account")], line);
        assert!(said.starts_with("(ok"), "{line}: {said}");
        assert_eq!(asked, ["Press \"Delete account\"?"], "{line}");
    }
    let mut dialog = on("OK");
    dialog["dialog"] = json!("Delete “Report 12”? This cannot be undone.");
    assert_eq!(press(vec![dialog], "press return").1, ["Press \"OK\"?"]);
    assert_eq!(press(vec![json!({})], "press return").1, ["Press something without a name?"], "nobody can tell what has the keys");
    assert_eq!(press(vec![field("Back\u{1f}Delete account")], "press return").1, ["Press \"Delete account\"?"]);
    assert_eq!(press(vec![field("Attach\u{1f}Send")], "press return").1, Vec::<String>::new(), "a chat message goes out as before");
    // What was judged before the app was asked isn't asked again.
    app.is().keyboard = json!({ "on": thing("AXButton", "Delete account", 100, 100, 120, 30) });
    assert_eq!(press(vec![on("Delete account")], "press return").1.len(), 1);
    app.is().keyboard = json!({ "return": thing("AXButton", "Delete account", 100, 100, 120, 30) });
    assert_eq!(press(vec![field("Delete account")], "type \"Anna\\n\" into Notes").1, ["Type \"Anna\" into \"Notes\", then press \"Delete account\"?"]);
    app.is().keyboard = Value::Null;
    // While the person thought about it, another button got the keys: that is another question. Then it's enough.
    assert_eq!(press(vec![on("Delete account"), on("Empty trash")], "press return").1.len(), 2);
    assert!(press(vec![on("Next"), on("Next"), on("Next")], "press return").0.starts_with("(error: each time xDive looked"));
    app.is().allows = Some(false);
    assert_eq!(press(vec![on("Delete account")], "press return").0, declined("Press \"Delete account\""));
    assert_eq!(app.is().judged, Value::Null);

    // The person's own rules hold for it too.
    let app = App::with_rules(bank(), r#"{"rules":[{"tool_id":"payments","label":"Purchases","decision":"ask"},{"tool_id":"message_send","label":"Messages","decision":"ask"}]}"#);
    for (names, question) in [("Back\u{1f}Pay now", "Press \"Pay now\" (your rule: Purchases)"), ("Pay now", "Press \"Pay now\" (your rule: Purchases)"), ("Send", "Send what stands in \"Notes\" (your rule: Messages)")] {
        app.is().keyboard = json!({ "on": thing("AXTextField", "Notes", 100, 300, 200, 30) });
        app.is().answers = [json!({ "ok": false, "error": "needs_a_look", "observed": field(names) })].into();
        app.act("press return");
        assert_eq!(app.seen(), ["press return", &format!("{question}?")], "{names}");
    }
}

/// A yes is for one thing in one line. Two things that are called the same are two questions.
#[test]
fn a_yes_counts_for_nothing_else() {
    let mut second = thing("AXButton", "", 500, 400, 30, 30);
    second["inside"] = json!("Tom");
    let mut things = bank();
    things.push(second);
    let app = App::open(things);
    app.is().allows = Some(true);
    let questions = |lines: &[&str]| {
        let said = app.call(json!({ "client": "a", "lines": lines, "confirm_timeout_ms": 1000 }));
        assert!(said.as_array().unwrap().iter().all(|said| said.as_str().unwrap().contains("(ok")), "{said}");
        app.seen().into_iter().filter(|seen| seen.ends_with('?')).count()
    };
    assert_eq!(questions(&["click 315 415", "click 515 415"]), 2, "two buttons without a name");
    assert_eq!(questions(&["click \"Delete account\"", "click \"Delete account\""]), 2, "the second one can be the next account");
    app.look(json!({ "client": "a" }));
    assert_eq!(questions(&["press #1", "press #2", "press #1"]), 2);

    // One line: Return was allowed for one "OK". By then another one has the keys.
    let ok = |dialog: &str, window: &str| json!({ "role": "AXButton", "presses": "OK", "dialog": dialog, "window": window });
    let (report, photos) = ("Delete the report? This cannot be undone.", "Delete all photos? This cannot be undone.");
    let press = |listed: Option<Value>, held: Vec<Value>| {
        app.is().keyboard = listed.map_or(Value::Null, |on| json!({ "window": on["window"], "on": { "role": "AXButton", "title": "OK", "dialog": on["dialog"], "x": 1, "y": 1, "w": 9, "h": 9 } }));
        app.is().answers = held.into_iter().map(|said| json!({ "ok": false, "error": "needs_a_look", "observed": said })).collect();
        questions(&["press return"])
    };
    assert_eq!(press(None, vec![ok(report, "A"), ok(photos, "A")]), 2);
    assert_eq!(press(None, vec![ok(report, "A"), ok(report, "A")]), 2, "the app says it isn't the same one any more");
    assert_eq!(press(Some(ok(report, "A")), vec![ok(report, "A")]), 1, "nothing changed since the question");
    assert_eq!(press(Some(ok(report, "A")), vec![ok(photos, "A")]), 2);
    assert_eq!(press(Some(ok(report, "A")), vec![ok(report, "B")]), 2, "the same words in another window");
}

/// The row the person said yes to is gone, and the next one slid into its place. It looks the same, so it is a question of its own.
#[test]
fn a_yes_never_presses_the_next_one_in_its_place() {
    let delete = |y: i32| { let mut el = thing("AXButton", "Delete account", 100, y, 120, 30); el["inside"] = json!("Accounts"); el };
    let app = App::open(vec![delete(100), delete(140)]);
    app.is().allows = Some(true);
    app.look(json!({ "client": "a" }));
    let asks = |line: &str, detail: Option<&str>, then: Vec<Value>| {
        app.is().answers = [json!({ "ok": false, "error": "stale_target", "observed": { "detail": detail } })].into();
        app.is().then = Some(then);
        let said = app.call(json!({ "client": "a", "lines": [line], "confirm_timeout_ms": 1000 }));
        assert!(said[0].as_str().unwrap().contains("(ok"), "{said}");
        app.seen().into_iter().filter(|seen| seen.ends_with('?')).count()
    };
    assert_eq!(asks("click #1", Some("element gone"), vec![delete(100)]), 2);
    app.is().things = vec![delete(100), delete(140)];
    assert_eq!(asks("click #1", None, vec![delete(100)]), 2, "the app doesn't say why, but there were two");

    // With one there is no mix-up, and one yes is enough when only the app's list is a new one.
    app.is().things = vec![delete(100)];
    let named = "click \"Delete account\"";
    assert_eq!(asks(named, None, vec![thing("AXButton", "New", 0, 0, 10, 10), delete(100)]), 1);
    app.is().things = vec![delete(100)];
    assert_eq!(asks(named, Some("element gone"), vec![delete(100)]), 2, "it is gone, and another one is there");
    assert_eq!(asks(named, None, vec![delete(300)]), 2, "it is somewhere else");
    assert_eq!(asks(named, None, vec![delete(300)]), 1);
}

/// Where the app can't give a thing the keyboard, it clicks. That is a click, and asks like one.
#[test]
fn to_focus_a_place_is_a_click_on_it() {
    let app = App::open(bank());
    assert_eq!(app.act("focus 130 115"), declined("Press \"Delete account\""));
    assert_eq!(app.act("focus 315 415"), declined("Press something without a name"));
    assert_eq!(app.seen(), ["Press \"Delete account\"?", "Press something without a name?"]);
    assert_eq!((app.act("focus 130 215"), app.seen()), ("(ok, \"Next\", a button)".to_string(), vec!["click 130 215".to_string()]));
}

/// A chat has more buttons than Send, and Return sends the message all the same.
#[test]
fn the_persons_rule_for_messages_holds_whatever_else_the_form_has() {
    let app = App::with_rules(bank(), r#"{"rules":[{"tool_id":"message_send","label":"Messages","decision":"ask"}]}"#);
    app.is().keyboard = json!({ "on": thing("AXTextField", "Notes", 100, 300, 200, 30) });
    for names in ["Attach\u{1f}Send", "Send\u{1f}Attach", "Send"] {
        app.is().answers = [json!({ "ok": false, "error": "needs_a_look", "observed": { "presses": names, "in_a_field": "true" } })].into();
        app.act("press return");
        assert_eq!(app.seen(), ["press return", "Send what stands in \"Notes\" (your rule: Messages)?"], "{names}");
    }
}

/// Two harmless lines that press something together are judged when the button goes down, by what lies under the pointer then.
#[test]
fn a_mouse_button_that_goes_down_is_judged_by_where_the_pointer_is() {
    let app = App::open(bank());
    let press = |at: Option<(i32, i32)>| {
        app.is().pointer = at;
        app.call(json!({ "client": "a", "lines": ["move 130 215", "hold mouse", "release mouse"], "confirm_timeout_ms": 1000 }))
    };
    assert_eq!(press(Some((130, 215)))[1], "hold mouse (ok, \"Next\", a button)");
    assert_eq!(app.seen(), ["move 130 215", "hold mouse", "release mouse"]);
    // Somebody moved the mouse in between, or nobody knows where it is.
    assert!(press(Some((130, 115)))[1].as_str().unwrap().starts_with("hold mouse (declined: "));
    assert!(press(None)[1].as_str().unwrap().starts_with("hold mouse (declined: "));
    assert_eq!(app.seen(), ["move 130 215", "Hold the mouse button down on \"Delete account\"?", "move 130 215", "Hold the mouse button down on something without a name?"]);
    // A drag counts by where it ends.
    assert_eq!(app.act("drag Anna to Trash"), declined("Drag something to \"Trash\""));
    assert_eq!(app.act("drag 150 415 920 720"), declined("Drag something to \"Trash\""));
    assert_eq!(app.seen(), ["Drag something to \"Trash\"?", "Drag something to \"Trash\"?"]);
    assert!(app.act("drag 150 415 600 600").starts_with("(ok"));
}

/// A rule is about the app a thing is in. In the background that need not be the one in front.
#[test]
fn a_rule_holds_for_the_app_that_is_worked_in() {
    let app = App::with_rules(bank(), r#"{"rules":[{"tool_id":"Bank","label":"No Bank","decision":"off"},{"tool_id":"Games","label":"Games","decision":"auto"}]}"#);
    let works_in = |mode: &str, target: &str, front: &str, things_of: Option<&'static str>| {
        app.state.computer_rpc().sync_session_config(Some(mode), Some(target), Some(true));
        app.state.computer_rpc().sync_client_state(Some(front), None, Vec::new());
        app.is().name = things_of;
    };
    works_in("background", "Bank", "Safari", None);
    assert_eq!(app.act("click Next"), "(blocked: your rule: No Bank)");
    works_in("background", "Safari", "Bank", None);
    assert_eq!(app.act("press return"), SENT);
    works_in("drive", "Safari", "Bank", None);
    assert_eq!(app.act("type \"hi\""), "(blocked: your rule: No Bank)", "typing goes to the app in front");
    works_in("background", "Safari", "Safari", Some("Bank"));
    assert_eq!(app.act("click Next"), "(blocked: your rule: No Bank)", "the app says whose button that is");
    assert_eq!(app.act("open \"Bank\""), "(blocked: your rule: No Bank)");
    // An app that may do as it likes is not asked about what has no name. What is risky still asks.
    works_in("background", "Games", "Safari", None);
    app.seen();
    assert_eq!(app.act("click 315 415"), "(ok, a button without a name)");
    assert_eq!(app.act("click \"Delete account\""), declined("Press \"Delete account\" in Games"));
    assert_eq!(app.seen(), ["click 315 415", "Press \"Delete account\" in Games?"]);
}

#[test]
fn the_owners_rules_count_when_xdives_own_questions_are_off() {
    let app = App::with_rules(vec![thing("AXButton", "Buy now", 100, 100, 80, 30), thing("AXButton", "Details", 100, 200, 80, 30)],
        r#"{"rules":[{"actor_scope":"*","tool_id":"payments","label":"Purchases","decision":"ask"}]}"#);
    app.state.computer_rpc().sync_confirmations(false);
    assert_eq!((app.act("click \"Buy now\""), app.act("click Details")), (declined("Press \"Buy now\" (your rule: Purchases)"), "(ok, \"Details\", a button)".to_string()));
    assert_eq!(app.seen(), ["Press \"Buy now\" (your rule: Purchases)?", "press #2 of e2"]);
    // Words from somewhere untrusted ask all the same, also when somebody else in this program dropped the compiled rules.
    let compiled = app.state.policy_op(&json!({ "op": "compile", "rules": [] })).unwrap();
    app.state.policy_op(&json!({ "op": "drop", "policy_id": compiled["policy_id"] })).unwrap();
    let tainted = app.call(json!({ "client": "a", "lines": ["press return"], "taint_sources": ["untrusted_web"], "confirm_timeout_ms": 1000 }));
    assert!(tainted[0].as_str().unwrap().starts_with("press return (declined: "), "{tainted}");
}

#[test]
fn the_person_sees_the_draft_but_the_caller_does_not_get_it_back() {
    let mut send = thing("AXButton", "Send", 20, 20, 70, 20);
    send["windowGroup"] = json!("1:0");
    let mut to = thing("AXTextField", "To", 20, 60, 70, 20);
    to["windowGroup"] = json!("1:0");
    to["value"] = json!("ana@example.com");
    let app = App::with_rules(vec![send, to], r#"{"rules":[{"tool_id":"message_send","label":"Mail","decision":"ask"}]}"#);
    assert_eq!(app.act("click Send"), declined("Press \"Send\" (your rule: Mail)"));
    assert_eq!(app.seen(), ["Press \"Send\" (your rule: Mail)\nTo: ana@example.com?"]);
}

#[test]
fn a_question_is_short_whatever_is_typed() {
    let app = App::open(bank());
    app.state.computer_rpc().sync_session_config(Some("background"), Some("Mail"), None);
    let rules = r#"{"rules":[{"tool_id":"Mail","label":"Ask in Mail","decision":"ask"}]}"#;
    let app = App::with_rules(bank(), rules);
    app.state.computer_rpc().sync_session_config(Some("background"), Some("Mail"), None);
    app.act(&format!("type \"{}\" into Notes", "word ".repeat(30)));
    app.act("press cmd+l");
    let seen = app.seen();
    assert_eq!(seen, ["Type \"word word word word word word word word…\" into \"Notes\" in Mail (your rule: Ask in Mail)?", "Press cmd+l in Mail (your rule: Ask in Mail)?"]);
}

#[test]
fn a_worker_is_paused_until_somebody_looked_and_any_other_ai_is_told_to_look() {
    let app = App::open(bank());
    let fails = || json!({ "ok": true, "verified": false });
    let publish = |key: &str| app.call(json!({ key: format!("one with {key}"), "lines": ["click Next"], "expected_text": "Published" }));
    app.is().answers = [json!({ "ok": true, "verified": true, "matched_text": "Published now", "verify_ms": 0.9 })].into();
    let good = publish("actor_id");
    assert_eq!((&good["ok"], &good["verified"], &good["matched_text"], &good["strikes"]), (&json!(true), &json!(true), &json!("Published now"), &json!(0)));
    assert_eq!(good["results"], json!(["click Next (ok, \"Next\", a button; verified)"]));

    app.is().answers = [fails(), fails(), fails(), fails(), fails()].into();
    let first = publish("actor_id");
    assert_eq!((&first["ok"], &first["strikes"], &first["escalated"]), (&json!(false), &json!(1), &json!(false)));
    assert_eq!(first["results"], json!(["click Next (unverified: Published)"]));
    app.seen();
    let second = publish("actor_id");
    assert_eq!((&second["paused"], &second["strikes"], &second["escalate_target"]), (&json!(true), &json!(2), &json!("coordinator")));
    assert!(second["escalation_reason"].as_str().unwrap().contains("strike_limit_reached"));
    assert_eq!((second["last_failed_steps"].as_array().unwrap().len(), second["ax_snapshot"].as_array().unwrap().len()), (2, 9));
    assert_eq!(app.seen(), ["press #2 of e3", "computer.escalated"]);
    assert_eq!(publish("actor_id")["paused"], true);
    assert!(app.seen().is_empty(), "a paused worker reached the app");

    // Nobody looks after an AI from outside, so it looks itself, and goes on.
    assert_eq!(publish("client")["strikes"], 1);
    let told = publish("client");
    assert!(told["results"][1].as_str().unwrap().starts_with("Twice in a row this did not work. Look at the screen"), "{told}");
    assert_eq!(publish("client")["strikes"], 1);
}

#[test]
fn one_step_that_takes_too_long_pauses_a_worker_too() {
    let hub = ComputerRpcHub::new();
    let step = |ts_ms: i64| FailedStep { ts_ms, ..FailedStep::new("click 10 20", Some("Done".into()), None, &Value::Null, "expected_text not verified: Done".into()) };
    hub.lock().escalation_policy.strike_limit = 5;
    assert!(hub.strike("slow", step(2_000), Some(1_000), true, &[]).is_none());
    let stuck = hub.strike("slow", step(11_500), None, true, &["click 10 20 (unverified: Done)".into()]).unwrap();
    assert!(stuck["escalation_reason"].as_str().unwrap().contains("stall_timeout_exceeded"), "{stuck}");
    assert_eq!(stuck["last_failed_steps"].as_array().unwrap().len(), 2);
}

#[test]
fn a_thing_is_marked_by_its_name_and_the_answer_says_what_it_is() {
    let app = App::open(bank());
    let goes = |did: &str| format!("{did}\nIt goes away in 6 seconds.\nMarks: m1: accepted (6s).");
    for (ask, told, reached) in [
        (json!({ "at": "Next" }), goes("Circled \"Next\", a button."), "circle 100 200 80 30 #2"),
        (json!({ "at": "#1" }), "no: #1 is no number you were given. Name the thing as you see it, or call xdive_elements for the numbers.".to_string(), ""),
        (json!({ "at": "Delete account", "text": "  This  one " }), goes("Circled \"Delete account\", a button, with \"This one\" beside it."), "circle 100 100 120 30 #1 text \"This one\""),
        (json!({ "to": "Next" }), goes("Drew an arrow to \"Next\", a button."), "arrow to 100 200 80 30 #2"),
        (json!({ "kind": "arrow", "at": "Next" }), goes("Drew an arrow to \"Next\", a button."), "arrow to 100 200 80 30 #2"),
        (json!({ "at": "Notes", "to": "Next" }), goes("Drew an arrow from \"Notes\", a field to \"Next\", a button."), "arrow 100 300 200 30 #3 to 100 200 80 30 #2"),
        (json!({ "at": "Open", "near": "Photos" }), goes("Circled \"Open\", a link."), "circle 100 540 40 20 #8"),
        (json!({ "at": "Next", "kind": "highlight" }), goes("Highlighted \"Next\", text."), "highlight 110 205 40 20 #6"),
        (json!({ "at": "130 215" }), goes("Circled \"Next\", a button."), "circle 100 200 80 30 #2"),
        (json!({ "at": [600, 300] }), goes("Circled the place at 600 300."), "circle 578 278 44 44"),
        (json!({ "box": [50, 0, 50, 100] }), goes("Drew a box round that part of the screen."), "box 864 0 864 1117"),
        (json!({ "at": "Notes", "box": [0, 0, 50, 100], "kind": "underline" }), goes("Underlined that part of \"Notes\", a field."), "underline 100 300 100 30 #3"),
        (json!({ "at": "Next", "kind": "strikethrough" }), goes("Crossed out \"Next\", text."), "cross 110 205 40 20 #6"),
        (json!({ "at": "Notes", "kind": "line" }), goes("Crossed out \"Notes\", a field."), "cross 100 300 200 30 #3"),
        (json!({ "at": "Notes", "to": "Next", "kind": "line" }), goes("Drew a line from \"Notes\", a field to \"Next\", a button."), "line 100 300 200 30 #3 to 100 200 80 30 #2"),
        (json!({ "text": "Look at this" }), goes("Wrote \"Look at this\" on the screen."), "label text \"Look at this\""),
        (json!({ "text": "Your name", "at": "Notes", "kind": "note" }), goes("Wrote \"Your name\" beside \"Notes\", a field."), "label 100 300 200 30 #3 text \"Your name\""),
        (json!({ "draw": "M 0 0 L 10 10", "at": "Notes" }), goes("Drew it over \"Notes\", a field."), "draw 100 300 200 30 #3 draw \"M 0 0 L 10 10\""),
        (json!({ "at": "Next", "keep": true }), "Circled \"Next\", a button.\nIt stays until you clear it: clear \"m\".\nMarks: m1: accepted (keep).".to_string(), "circle 100 200 80 30 #2 keep"),
        (
            json!({ "at": "Next", "kind": "cover" }),
            "Covered \"Next\", a button.\nIt stays until you clear it: clear \"m\".\nMarks: m1: accepted (keep).\nPeople who watch in xDive see black there. If the person shares only one window in another program, the cover is not in that picture.".to_string(),
            "cover 100 200 80 30 #2 keep",
        ),
    ] {
        let reached: Vec<String> = Some(reached.to_string()).filter(|reached| !reached.is_empty()).into_iter().collect();
        assert_eq!(app.mark(ask.clone()), (told, reached), "{ask}");
    }
    assert_eq!(app.is().looked_in, "*", "the person sees the whole screen, so the whole screen is looked at");
}

#[test]
fn several_things_are_marked_in_one_call() {
    let app = App::open(bank());
    let (told, drawn) = app.mark(json!({ "at": ["Notes", "Zebra", "Next"], "kind": "step" }));
    assert_eq!(told, "Put 1 on \"Notes\", a field.\nNothing on the screen is named \"Zebra\". For its number, give text \"2\".\nPut 3 on \"Next\", a button.\nThey go away in 6 seconds.\nMarks: m1: accepted (6s); m2: accepted (6s).");
    assert_eq!(drawn, ["step 100 300 200 30 #3 number 1", "step 100 200 80 30 #2 number 3"]);
    assert_eq!(app.mark(json!({ "at": "Delete account", "kind": "step", "text": "2" })).1, ["step 100 100 120 30 #1 number 2"]);

    let (told, drawn) = app.mark(json!({ "at": ["Notes", "Next"], "kind": "box" }));
    assert_eq!(told, "Drew a box round 2 things: \"Notes\", a field; \"Next\", a button.\nIt goes away in 6 seconds.\nMarks: m1: accepted (6s).");
    assert_eq!(drawn, ["box 100 300 200 30 #3 + 100 200 80 30 #2"]);
    assert_eq!(app.mark(json!({ "at": ["Notes", "Next", "Trash"], "kind": "arrow" })).1, ["arrow 100 300 200 30 #3 to 100 200 80 30 #2", "arrow 100 200 80 30 #2 to 900 700 40 40 #9"]);

    // What a mark in the list leaves out, the call gives.
    let (told, drawn) = app.mark(json!({ "marks": [{ "at": "Notes" }, { "at": "Next", "keep": false }, "Trash"], "kind": "underline", "keep": true }));
    assert!(told.ends_with("stay until you clear them. The others go away in 6 seconds.\nMarks: m1: accepted (keep); m2: accepted (6s); m3: accepted (keep)."), "{told}");
    assert_eq!(drawn, ["underline 100 300 200 30 #3 keep", "underline 110 205 40 20 #6", "underline 900 700 40 40 #9 keep"]);

    let (_, kept) = app.mark(json!({ "keep": true, "marks": vec![json!({ "at": "Next" }); 20] }));
    assert_eq!(kept.len(), 20);

    let (told, drawn) = app.mark(json!({ "marks": vec![json!({ "at": "Next" }); 20] }));
    assert!(told.starts_with("Circled \"Next\", a button, 12 times.\nOnly the first 12 were asked for") && drawn.len() == 12, "{told}");
}

/// An AI marks things by their names with a tool of its own. A room draws for a friend with lines, as before.
#[test]
fn a_line_draws_only_where_marks_have_no_tool() {
    let app = App::open(bank());
    let ask = |more: Value| {
        let mut ask = json!({ "client": "a", "lines": ["circle 400 300 40"] });
        ask.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        app.call(ask)
    };
    assert_eq!(ask(json!({})), json!(["circle 400 300 40 (ok)"]));
    assert_eq!(ask(json!({ "marks_by": "xdive_mark" })), json!(["circle 400 300 40 (error: to mark something, call xdive_mark with the words you see on it, like at: \"Send\")"]));
    assert_eq!(app.seen(), ["circle 400 300 40"]);
}

#[test]
fn a_layer_picture_has_the_same_visible_references_as_the_editor() {
    let app = App::open(bank());
    let hub = app.state.computer_rpc();
    hub.record_jpeg_frame(1, vec![1; 64]);
    let see = || hub.op_observe(&app.state, json!({"layers":true}).as_object().unwrap());
    let picture = see().unwrap();
    assert!(picture["jpeg"].is_string());
    assert_eq!(picture["layers"][0]["ref"], "ring");
    hub.lock().only_app = Some("one".into());
    assert!(see().is_err());
}

#[test]
fn a_picture_comes_with_its_size_and_how_old_it_is() {
    let app = App::open(bank());
    let hub = app.state.computer_rpc();
    let words = |ask: Value| hub.op_observe(&app.state, ask.as_object().unwrap()).unwrap()["words"].clone();
    hub.record_jpeg_frame(1, vec![1; 64]);
    hub.update_frame_meta(1, Some(1728), Some(1117));
    assert_eq!(words(json!({})), Value::Null);
    assert_eq!(words(json!({ "in_words": true })), json!("This is the screen, 1728 x 1117 pixels, as it is now. Name what you see in xdive_act or xdive_mark."));
}

/// The line over which the app shows its screen in memory, as the service's own socket takes it, and what it is told first.
fn line_to(state: &Arc<ServiceState>, client: Option<&'static str>, asked: Value) -> (BufReader<UnixStream>, Value) {
    let (app, service) = UnixStream::pair().unwrap();
    let state = Arc::clone(state);
    thread::spawn(move || take(service, &state, &AtomicBool::new(false), client, asked.as_object().unwrap()));
    let (mut app, mut first) = (BufReader::new(app), String::new());
    app.read_line(&mut first).unwrap();
    (app, serde_json::from_str(&first).unwrap())
}

#[test]
fn an_ai_sees_the_screen_live_then_only_what_changed_and_any_place_sharp() {
    let app = App::open(bank());
    let (line, _) = line_to(&app.state, None, json!({ "session": "pretended" }));
    let mut screen = Screen::new(1280, 800, 0);
    screen.paint(0, 0, 1280, 800, 235);
    screen.hand_over(line.get_ref());
    let see = |who: &str, mut ask: Value| {
        (ask["client"], ask["in_words"]) = (json!(who), json!(true));
        let seen = app.state.computer_rpc().op_observe(&app.state, ask.as_object().unwrap()).unwrap();
        let places: Vec<String> = seen["parts"].as_array().into_iter().flatten().map(|part| part["said"].as_str().unwrap().to_string()).collect();
        (seen["words"].as_str().unwrap().to_string(), seen["jpeg"].is_string(), places)
    };
    let now = || json!({ "changed": true, "timeout_s": 0 });

    let (words, whole, _) = see("a", json!({}));
    assert!(whole && words.starts_with("This is the screen, 1280 x 800 pixels, as it "), "{words}");
    assert_eq!(see("a", now()), ("Nothing changed on the screen since you last looked.".to_string(), false, vec![]));
    screen.paint(300, 300, 40, 20, 16);
    let changed = see("a", now());
    assert_eq!((changed.1, &changed.2), (false, &vec!["256 256 to 384 320".to_string()]), "the pieces it is in, and not the whole screen");
    assert_eq!(changed.0, "One place changed on the screen since you last looked. The numbers are pixels of the whole picture, 1280 x 800. xdive_act takes the same.");
    assert_eq!(see("a", now()).2.len(), 0, "it was told");
    assert!(see("b", now()).1, "another AI has not seen anything yet");

    // A thing by its name, with a little around it.
    let (words, whole, places) = see("a", json!({ "at": "Notes" }));
    assert_eq!((words.split('.').next(), whole, places), (Some("This is \"Notes\", a field, as sharp as the screen is"), false, vec!["88 288 to 312 342".to_string()]));
    assert_eq!(see("a", json!({ "box": [50, 0, 50, 100] })).2, ["640 0 to 1280 800"]);
    assert!(app.state.computer_rpc().op_observe(&app.state, json!({ "at": "Zebra" }).as_object().unwrap()).is_err());

    // Somebody waits for that thing to change, and hears of nothing else.
    thread::scope(|all| {
        let waits = all.spawn(|| see("a", json!({ "changed": true, "at": "Notes", "timeout_s": 20 })));
        for n in 0..10 {
            screen.paint(700, 10 * n, 8, 8, 16);
            thread::sleep(Duration::from_millis(5));
        }
        assert!(!waits.is_finished());
        screen.paint(120, 300, 8, 8, 16);
        let (words, _, places) = waits.join().unwrap();
        assert!(words.starts_with("One place changed in \"Notes\", a field since you last looked."), "{words}");
        assert_eq!(places, ["88 288 to 128 320"], "the piece it is in, as far as it belongs to that thing");
    });
}

#[test]
fn a_step_after_a_rest_has_its_picture_from_before() {
    // The app may be quick, so that the picture is back before the step asks for it, or slow.
    for is_quick in [true, false] {
        let app = App::open(bank());
        let (line, _) = line_to(&app.state, None, json!({ "session": "pretended" }));
        let hub = app.state.computer_rpc();
        let mut screen = Screen::new(640, 480, 0);
        screen.paint(0, 0, 640, 480, 100);
        screen.hand_over(line.get_ref());
        assert!(hub.live.comes_within(Duration::from_secs(20)));
        // Nobody looks, so the app took the picture away. It hears that somebody wants to do something, and begins again.
        drop(screen);
        while hub.live.is_here() {
            thread::sleep(Duration::from_millis(1));
        }
        hub.remember_before(); // as every step does when it begins
        assert_eq!(hub.picture_before_a_step(Duration::ZERO), None);
        let shows = thread::spawn(move || {
            let mut heard = line.get_ref().try_clone().map(BufReader::new).unwrap().lines();
            while !heard.next().unwrap().unwrap().contains("120") {}
            thread::sleep(Duration::from_millis(if is_quick { 0 } else { 50 }));
            let mut screen = Screen::new(640, 480, 1);
            screen.paint(0, 0, 640, 480, 100);
            screen.hand_over(line.get_ref());
            (screen, line)
        });
        assert!(app.look(json!({})).contains("Next"), "asking for the names is enough");
        assert!(!is_quick || hub.live.comes_within(Duration::from_secs(20)));
        assert_eq!(hub.picture_before_a_step(Duration::from_secs(20)), Some(2));
        let (mut screen, _line) = shows.join().unwrap();
        assert_eq!(hub.difference().unwrap().changed_fraction, 0.0, "it is known how the screen was before");
        screen.paint(0, 0, 64, 64, 16);
        hub.picture_before_a_step(Duration::ZERO);
        assert!(hub.difference().unwrap().changed_fraction > 0.0, "the next line of the same step compares with the same picture");
    }
}

#[test]
fn an_ai_hears_at_once_why_the_picture_is_held_back() {
    let app = App::open(bank());
    let (_line, _) = line_to(&app.state, None, json!({ "session": "pretended" }));
    let hub = app.state.computer_rpc();
    let asks = || format!("{:?}", hub.op_observe(&app.state, &Map::new()).unwrap_err());
    thread::scope(|all| {
        let waits = all.spawn(asks);
        thread::sleep(Duration::from_millis(50));
        assert!(!waits.is_finished(), "a picture may still come");
        hub.sync_held_back(Some("frame held: focused password field has no bounds"));
        assert!(waits.join().unwrap().contains("held back now: focused password field has no bounds."));
    });
    let began = Instant::now();
    assert!(asks().contains("held back now"));
    assert!(began.elapsed() < Duration::from_secs(2));
}

#[test]
fn only_the_persons_own_app_may_show_a_screen() {
    let app = App::open(bank());
    let refused = |state: &Arc<ServiceState>, client, asked| line_to(state, client, asked).1["error"].as_str().map(String::from);
    let its = json!({ "session": "pretended" });
    assert_eq!(refused(&app.state, Some("mcp_1"), its.clone()).as_deref(), Some("Only the xDive app shows the screen."));
    assert_eq!(refused(&app.state, None, json!({ "session": "another" })).as_deref(), Some("There is no such session."));
    assert_eq!(refused(&app.state, None, its), None);

    // A service that an app started belongs to that app, and both prove it.
    let token = "f".repeat(64);
    let state = Arc::new(ServiceState::new(ServiceConfig { owner_token: Some(token.clone()), ..ServiceConfig::default() }));
    state.computer_rpc().attach_session_owned("pretended", true, mpsc::channel().0);
    let asks = |nonce: &str, token: &str| {
        let proof = crate::ws::owner_proof(token, crate::hub_ops::OWNER_APP_ROLE, nonce);
        line_to(&state, None, json!({ "session": "pretended", "owner_nonce": nonce, "owner_proof": proof })).1
    };
    let (nonce, not_its) = (format!("{}livepicture", "a".repeat(32)), Some("That is not the app this service belongs to."));
    assert_eq!(asks(&nonce, &"0".repeat(64))["error"].as_str(), not_its);
    assert_eq!(asks(&"a".repeat(43), &token)["error"].as_str(), not_its, "a proof for something else opens nothing here");
    assert_eq!(refused(&state, None, json!({ "session": "pretended" })).as_deref(), not_its);
    assert_eq!(asks(&nonce, &token)["value"]["owner_proof"], json!(crate::ws::owner_proof(&token, crate::hub_ops::OWNER_BRAIN_ROLE, &nonce)));
}

/// The app turns a place into points of the screen with the size of the picture it was measured in. Without that, a stroke of an AI
/// landed far from where it was meant, for everybody who hadn't let xDive look at their screen yet.
#[test]
fn a_place_says_how_big_the_picture_is_that_it_was_measured_in() {
    let right_half = json!({ "draw": "M 0 0 L 9 9", "box": [50, 0, 50, 100] });
    // A part of the screen is measured in the picture there is, whether names can be read or not.
    for (reads_no_names, picture) in [(false, None), (true, None), (false, Some([1280, 827]))] {
        let app = App::open(bank());
        app.is().reads_no_names = reads_no_names;
        if let Some([wide, high]) = picture {
            let hub = app.state.computer_rpc();
            hub.record_jpeg_frame(1, vec![1; 64]);
            hub.update_frame_meta(1, Some(wide), Some(high));
        }
        let [wide, high] = picture.unwrap_or([1728, 1117]);
        let (told, drew) = app.mark(right_half.clone());
        assert_eq!(drew, [format!("draw {} 0 {} {high} draw \"M 0 0 L 9 9\"", wide / 2, wide / 2)], "{told}");
        assert_eq!(app.is().marks[0]["at"][0]["of"], json!([wide, high]));
    }
    // A thing with a name is measured where its name was read.
    let app = App::open(bank());
    assert_eq!(app.mark(json!({ "draw": "M 0 0 L 9 9", "at": "Notes" })).1, ["draw 100 300 200 30 #3 draw \"M 0 0 L 9 9\""]);
    assert_eq!(app.is().measured_in, json!([1000, 800]));
}

#[test]
fn a_stroke_on_their_drawing_goes_where_it_is_now() {
    let app = App::open(bank());
    let id = "drawing:ab12cd34";
    let ask = json!({ "at": id, "draw": "M 60 500 L 1200 700", "keep": true });
    for (x, y) in [(22.5, 50.0), (-1400.5, -30.0)] {
        app.state.upsert_board_item(json!({ "kind": "drawing", "id": id, "x": x, "y": y, "width": 1239.75, "height": 775.25 }));
        let (told, drew) = app.mark(ask.clone());
        assert!(told.starts_with("Drew it over their drawing."), "{told}");
        assert_eq!(drew.len(), 1);
        let mark = &app.is().marks[0];
        assert_eq!(mark["at"], json!([{ "drawing": id, "x": x, "y": y, "w": 1239.75, "h": 775.25 }]));
        assert_eq!(mark["draw"], ask["draw"]);
        assert_eq!(mark["view"], json!([1240.0, 775.0]));
        assert!(mark.get("seconds").is_none());
    }
    assert_eq!(app.is().lists, 0);
    let mut own = ask.clone();
    own["view"] = json!([2000, 1250]);
    app.mark(own);
    assert_eq!(app.is().marks[0]["view"], json!([2000.0, 1250.0]));
    // Nobody has said yet what an AI may see. What they gave it, it may draw on.
    app.state.computer_rpc().lock().only_app = Some(String::new());
    assert_eq!(app.mark(ask).1.len(), 1);
    let (told, drew) = app.mark(json!({ "at": "Next" }));
    assert!(told.contains("has not chosen it yet") && drew.is_empty(), "{told}");
}

#[test]
fn a_box_counts_from_the_corner_of_their_drawing() {
    let app = App::open(bank());
    let id = "drawing:ab12cd34";
    app.state.upsert_board_item(json!({ "kind": "drawing", "id": id, "x": -900, "y": 50, "width": 800, "height": 600 }));
    let (_, drew) = app.mark(json!({ "marks": [
        { "at": [id, "Next"], "box": [50, 25, 50, 50] },
        { "at": "Next", "to": id, "box": [400, 150, 400, 300] }
    ] }));
    assert_eq!(drew.len(), 3);
    let marks = &app.is().marks;
    let part = json!({ "drawing": id, "x": -500.0, "y": 200.0, "w": 400.0, "h": 300.0 });
    assert_eq!(marks[0]["at"][0], part);
    assert_eq!(marks[1]["at"][0]["of"], json!([1000, 800]));
    assert_eq!(marks[2]["to"], part);
    assert_eq!(marks[2]["at"][0]["w"], 80);
}

#[test]
fn a_stroke_uses_the_whole_picture_when_it_extends_past_the_sheet() {
    let app = App::open(bank());
    let id = "drawing:ab12cd34";
    let pose = json!({ "ref": "stroke:set:0", "offset": [90, 100], "scale": 2, "angle": 90 });
    app.state.upsert_board_item(json!({
        "kind": "drawing", "id": id, "x": 100, "y": 100, "width": 400, "height": 300,
        "data": { "picture_place": { "x": 90, "y": 100, "width": 500, "height": 300 }, "picture_pose": pose }
    }));
    let (_, drew) = app.mark(json!({ "at": id, "draw": "M 450 50 L 475 50" }));
    assert_eq!(drew.len(), 1);
    let mark = &app.is().marks[0];
    assert_eq!(mark["at"][0], json!({
        "drawing": id, "drawing_pose": pose, "x": 90.0, "y": 100.0, "w": 500.0, "h": 300.0
    }));
    assert_eq!(mark["view"], json!([500.0, 300.0]));
}

#[test]
fn a_missing_drawing_says_what_show_says_and_sends_nothing() {
    let app = App::open(bank());
    let id = "drawing:ab12cd34";
    for gone in [false, true] {
        if gone {
            app.state.upsert_board_item(json!({ "id": id, "kind": "drawing" }));
            app.state.remove_board_item(id).unwrap();
            app.state.upsert_board_item(json!({ "id": "drawing:12345678", "kind": "drawing" }));
        }
        let show = json!({ "on": id, "page": "https://example.org/" });
        let why = crate::shown::show(&app.state, show.as_object().unwrap(), "claude-code").unwrap_err();
        assert_eq!(app.mark(json!({ "at": id, "draw": "M 60 500 L 700 300" })), (format!("no: {}", why.message()), vec![]));
        assert_eq!(app.is().lists, 0);
    }
}

#[test]
fn a_drawing_name_never_looks_for_a_button() {
    let app = App::open(bank());
    for name in ["drawing:", "Drawing:ab12cd34", "drawing:AB12CD34", "drawing:ab12 cd34"] {
        let (told, drew) = app.mark(json!({ "at": name }));
        assert!(drew.is_empty() && told.contains("drawing:"), "{told}");
        assert_eq!(app.is().lists, 0, "{name}");
    }
    app.mark(json!({ "at": "Drawing: On" }));
    assert!(app.is().lists > 0, "a word on the screen");
}

#[test]
fn a_drawing_for_someone_else_is_never_suggested_but_can_be_passed_on() {
    let app = App::open(bank());
    let id = "drawing:ab12cd34";
    for to in [json!("another"), Value::Null] {
        app.state.upsert_board_item(json!({ "kind": "drawing", "id": id, "x": 20, "y": 30, "width": 400, "height": 300,
                                           "data": { "refs": ["line"], "to_actor_id": to } }));
        let (told, drew) = app.mark(json!({ "at": "drawing:12345678" }));
        assert!(!told.contains(id) && drew.is_empty(), "{told}");
        let show = json!({ "page": "https://example.org/" });
        let err = crate::shown::show(&app.state, show.as_object().unwrap(), "claude-code").unwrap_err();
        assert!(!err.message().contains(id), "{}", err.message());
        assert_eq!(app.mark(json!({ "at": id })).1.len(), 1, "the AI that got it handed the work on");
    }
}

#[test]
fn a_drawing_box_ends_at_the_edge_of_the_picture() {
    let app = App::open(bank());
    let id = "drawing:ab12cd34";
    app.state.upsert_board_item(json!({ "kind": "drawing", "id": id, "x": -400, "y": 30, "width": 400, "height": 300 }));
    for part in [[0, 0, 0, 1], [401, 30, 20, 20], [0, 300, 400, 20]] {
        let (told, drew) = app.mark(json!({ "at": id, "box": part }));
        assert!(drew.is_empty() && told.contains("box"), "{part:?}: {told}");
    }
    let whole = app.mark(json!({ "at": id, "box": [0, 200, 400, 100] })).1;
    assert_eq!(app.mark(json!({ "at": id, "box": [0, 200, 440, 130] })).1, whole);
    let (told, drew) = app.mark(json!({ "clear": true, "keep": true, "marks": [
        { "at": id, "box": [0, 0, 400, 300], "draw": "M 0 0 L 400 300" }, { "at": "Next" }
    ] }));
    assert_eq!(drew.len(), 3, "{told}");
    assert!(drew[0].starts_with("clear") && drew[1..].iter().all(|line| line.ends_with(" keep")));
}

#[test]
fn when_nothing_is_drawn_it_says_why() {
    let mut things = bank();
    things.push(thing("AXSecureTextField", "Password", 100, 600, 200, 30));
    let app = App::open(things);
    let why = |ask: Value| app.mark(ask).0;
    assert_eq!(why(json!({})), "no: Give at, the words on the thing you mean, like \"Send\".");
    assert_eq!(why(json!({ "kind": "label", "at": "Next" })), "no: Give text, the words to write.");
    assert_eq!(why(json!({ "draw": "a cat" })), "no: That path could not be read. draw takes an SVG path, like M 0 0 L 100 50.");
    assert!(why(json!({ "box": [1, 2] })).starts_with("no: Give box as left, top, width and height"));
    assert!(why(json!({ "at": "Open" })).starts_with("no: 2 things are named \"Open\", from the top: #1 "));
    assert_eq!(app.mark(json!({ "at": "Password" })), ("no: \"Password\", a password field was not marked. xDive draws nothing on a password.".to_string(), vec![]));

    app.is().draws_not = [json!({ "ok": false, "why": "paused" })].into();
    assert_eq!(why(json!({ "at": "Next" })), "no: Nothing was drawn, because the person turned drawing off. Tell them in words.");
    app.is().draws_not = [json!({ "ok": false, "why": "gone", "spot": 1 })].into();
    assert_eq!(why(json!({ "at": "Next", "to": "Trash" })), format!("no: {} went away in that moment. Look again, and name what you see now.", "\"Trash\", a Dock icon"));
    app.is().draws_not = [json!({ "ok": false, "why": "seen" })].into();
    let still = why(json!({ "kind": "cover", "at": "Next" }));
    assert!(still.starts_with("no: \"Next\", a button is not covered") && still.contains("could still see it. Tell the person now"), "{still}");
    let (told, drawn) = app.mark(json!({ "at": "Next", "kind": "star" }));
    assert!(told.contains("There is no \"star\", so it is another kind. kind takes circle, box, ") && drawn == ["circle 100 200 80 30 #2"], "{told}");
    app.state.computer_rpc().detach_session("pretended");
    assert_eq!(app.state.computer_rpc().op_mark(&app.state, json!({ "at": "Next" }).as_object().unwrap()).unwrap_err().message(), MAY_NOT_LOOK);
}

#[test]
fn marks_keep_to_the_persons_rules_and_go_when_they_are_cleared() {
    let app = App::with_rules(bank(), r#"{"rules":[{"tool_id":"Bank","label":"No Bank","decision":"off"},{"tool_id":"Mail","label":"Ask in Mail","decision":"ask"}]}"#);
    app.is().name = Some("Bank");
    assert_eq!(app.mark(json!({ "at": "Next" })), ("no: Nothing was drawn there, because the person has a rule: No Bank.".to_string(), vec![]));
    app.is().name = Some("Mail");
    assert_eq!(app.mark(json!({ "at": "Next" })).1, ["circle 100 200 80 30 #2"], "to show something is not to do it");
    assert_eq!(app.mark(json!({ "clear": true })), ("2 marks are gone.".to_string(), vec!["clear []".to_string()]));
    assert_eq!(app.mark(json!({ "clear": "m3, m4" })).1, ["clear [\"m3\",\"m4\"]"]);
    assert_eq!(app.mark(json!({ "clear": "all", "at": "Next" })).1, ["clear []", "circle 100 200 80 30 #2"]);
    assert_eq!(app.mark(json!({ "clear": false, "at": "Next" })).1, ["circle 100 200 80 30 #2"]);
}

/// What there is to choose is the app's. The service says who asks, and finds the place.
#[test]
fn an_ai_changes_cursors_when_the_person_asks() {
    let app = App::open(bank());
    for (ask, asked) in [
        (json!({}), json!({})),
        (json!({ "size": 3 }), json!({ "size": 3.0 })),
        (json!({ "who": "everyone", "but": ["Juno", "Codex"], "show": "none" }), json!({ "who": ["everyone"], "but": ["Juno", "Codex"], "show": "none" })),
        (json!({ "who": "Juno", "things": false }), json!({ "who": ["Juno"], "things": false })),
        (json!({ "parts": "face", "when": { "finished": "jump" }, "play": "wave" }), json!({ "parts": ["face"], "moves": { "finished": "jump" }, "play": "wave" })),
        // Beside a thing it stands at its corner, so it points at it and covers nothing of it.
        (json!({ "at": "Next" }), json!({ "at": [180.0, 230.0] })),
        (json!({ "at": "640 400" }), json!({ "at": [640.0, 400.0] })),
        (json!({ "at": "back" }), json!({ "back": true })),
    ] {
        let mut asked = asked;
        asked["by"] = json!("claude-code");
        assert_eq!(app.cursor(ask.clone()), ("Done.".to_string(), vec![asked.to_string()]), "{ask}");
    }
    // A place that is not clear is a question, and nothing is changed.
    let (told, asked) = app.cursor(json!({ "at": "Open", "size": 2 }));
    assert!(told.starts_with("no: 2 things are named \"Open\", from the top: #1 ") && asked.is_empty(), "{told}");
    assert_eq!(app.cursor(json!({ "at": "#2" })).1, [json!({ "at": [140.0, 560.0], "by": "claude-code" }).to_string()]);
    assert!(app.cursor(json!({ "size": "huge" })).0.starts_with("no: Nothing was changed: invalid type: string \"huge\""));
    app.is().changes_not = Some("Nobody here is called \"Zoe\".");
    assert_eq!(app.cursor(json!({ "who": "Zoe", "size": 2 })).0, "no: Nobody here is called \"Zoe\".");
    app.state.computer_rpc().detach_session("pretended");
    assert_eq!(app.cursor(json!({ "size": 2 })), (format!("no: {MAY_NOT_LOOK}"), vec![]));

    let app = App::with_rules(bank(), r#"{"rules":[{"tool_id":"all","label":"Hands off","decision":"off"}]}"#);
    assert_eq!(app.cursor(json!({ "show": "none" })), ("no: Nothing was changed, because the person has a rule: Hands off.".to_string(), vec![]));
}

#[test]
fn an_ai_stops_its_own_steps_and_the_person_stops_everybodys() {
    // A step that is not done yet, and a question nobody has answered yet.
    for (line, ends_by_itself) in [("click Next", "(error: "), ("click \"Delete account\"", "(not done: the person was asked ")] {
        for (who, told, said) in [("a", "Your step is stopped.", "(stopped, as you asked)"), ("", "Everything is stopped.", "(stopped by the person)"), ("b", "You had nothing going on.", ends_by_itself)] {
            let app = App::open(bank());
            app.is().is_busy = true;
            let state = Arc::clone(&app.state);
            let stop = thread::spawn(move || {
                while !state.computer_rpc().lock().running.iter().any(|(_, step)| step.strong_count() > 0) {
                    thread::yield_now();
                }
                thread::sleep(Duration::from_millis(100));
                state.computer_rpc().op_cancel(json!({ "client": who }).as_object().unwrap()).unwrap()
            });
            let answer = app.call(json!({ "client": "a", "lines": [line, "click Notes"], "timeout_ms": 500, "confirm_timeout_ms": 500 }));
            assert_eq!(stop.join().unwrap(), told);
            assert!(answer[0].as_str().unwrap().contains(said), "{who:?} stops {line}: {answer}");
            assert_eq!(app.seen().len(), 1, "nothing came after it");
        }
    }
}

#[test]
fn an_ai_cannot_allow_itself_to_drive_the_pointer() {
    let app = App::open(bank());
    let hub = app.state.computer_rpc();
    let ask = json!({ "mode": "drive", "drive_consent": true }).as_object().unwrap().clone();
    assert!(matches!(hub.op_mode(&ask), Err(ServiceError::Forbidden(_))), "it gave itself the person's yes");
    assert_eq!(hub.op_mode(&Map::new()).unwrap()["drive_consent"], false);
    // The person's own setting, sent by their app, still works, and an AI changing modes does not undo it.
    hub.sync_session_config(None, None, Some(true));
    assert_eq!(hub.op_mode(&ask).unwrap()["mode"], "drive");
    assert_eq!(app.act("click Next"), "(ok, \"Next\", a button)");
    // Taken back, that is told once, and nothing is done in that mode any more.
    assert!(hub.sync_session_config(None, None, Some(false)));
    assert!(!hub.sync_session_config(None, None, Some(false)));
    assert_eq!(app.call(json!({ "lines": ["click Next"] })), json!(ONLY_THE_PERSON_ALLOWS_DRIVE));
}

/// The person changes what AIs may see, so another session begins. A step or a question of the one before ends then, and
/// what that one still says reaches nobody.
#[test]
fn a_step_of_the_session_before_ends_when_the_next_begins() {
    for (line, said, asked) in [("click Next", "(error: xDive did not say in time whether it happened", "press #2 of e1"), ("click \"Delete account\"", "did not answer", "Press \"Delete account\"?")] {
        let app = App::open(bank());
        app.is().is_busy = true;
        let hub = app.state.computer_rpc();
        thread::scope(|all| {
            let step = all.spawn(|| (app.call(json!({ "client": "a", "lines": [line], "confirm_timeout_ms": 20_000, "timeout_ms": 20_000 })), Instant::now()));
            while !app.is().seen.iter().any(|seen| seen == asked) {
                assert!(!step.is_finished(), "{line} ended before \"{asked}\" was heard: {:?}", app.is().seen);
                thread::yield_now();
            }
            let began = Instant::now();
            hub.attach_session_owned("the next one", true, app.tell.clone());
            let (answer, ended) = step.join().unwrap();
            assert!(answer[0].as_str().unwrap().contains(said), "{answer}");
            assert!(ended - began < Duration::from_secs(5), "{line} waited {:?}", ended - began);
        });
        let g = hub.lock();
        assert!(g.pending_cmd_waiters.is_empty() && g.pending_confirm_waiters.is_empty() && g.pending_ax_waiters.is_empty());
    }
}

/// What an AI gets when it looks, waiting at most so long: the number of the picture, or why there is none.
fn sees(state: &ServiceState, ms: u64) -> Result<u64, String> {
    let seen = state.computer_rpc().op_observe(state, json!({ "timeout_ms": ms }).as_object().unwrap());
    seen.map(|seen| seen["seq"].as_u64().unwrap()).map_err(|e| e.message().to_string())
}

/// What was seen in one session is not shown in the next, or when there is none: the person may let AIs see less by then.
#[test]
fn what_was_seen_before_is_gone_when_a_session_ends_or_another_begins() {
    let state = Arc::new(ServiceState::new(ServiceConfig::default()));
    let hub = state.computer_rpc();
    let (tell, _told) = mpsc::channel::<String>();
    let list = || hub.op_elements(json!({ "timeout_ms": 50 }).as_object().unwrap()).unwrap().to_string();
    let shows = |session: &str| {
        hub.attach_session_owned(session, true, tell.clone());
        hub.record_jpeg_frame(1, vec![0x11; 64]);
        hub.resolve_ax_result(&json!({ "table": session, "frame_seq": 1, "elements": [{ "n": 1, "role": "AXButton", "title": "A letter to Rosa", "enabled": true, "x": 1, "y": 1, "w": 9, "h": 9 }] }));
        hub.sync_client_state(Some("Mail"), None, Vec::new());
        assert_eq!(sees(&state, 50), Ok(1));
        assert!(list().contains("A letter to Rosa"));
        let step = FailedStep::new("click Send", None, None, &json!({ "matched_text": "A letter to Rosa" }), "nothing".to_string());
        assert!(hub.strike("worker", step, None, true, &[]).is_none_or(|stuck| stuck.to_string().contains("A letter to Rosa")));
    };
    let shows_nothing = |when: &str| {
        assert_eq!(sees(&state, 50), Err(NO_PICTURE_YET.to_string()), "{when}");
        let said = format!("{} {:?} {:?}", list(), hub.apps_in_use(), hub.lock().strikes);
        assert!(!said.contains("A letter to Rosa") && !said.contains("Mail"), "{when}: {said}");
    };
    // They pick "One app", and it has no window, so no new picture comes.
    shows("the whole screen");
    hub.attach_session_owned("one app", true, tell.clone());
    shows_nothing("from the session before");
    hub.sync_share(Some("app"), Some("Notes"));
    let asked = Instant::now();
    let why = hub.op_observe(&state, &Map::new()).unwrap_err().message().to_string();
    assert!(why.contains("only Notes") && why.contains("open \"Notes\""), "{why}");
    assert!(asked.elapsed() < Duration::from_secs(4), "it waited {:?} to hear that Notes is closed", asked.elapsed());
    shows("again");
    hub.detach_session("again");
    shows_nothing("after the end");
}

/// The picture both programs look at belongs to its session too. The app of before can't put another one there, and when it
/// goes, late, the next one stays.
#[test]
fn the_live_picture_ends_with_its_session() {
    let app = App::open(bank());
    let hub = app.state.computer_rpc();
    let shows = |session: &str, gray: u8| {
        let (line, _) = line_to(&app.state, None, json!({ "session": session }));
        let mut screen = Screen::new(640, 480, 0);
        screen.paint(0, 0, 640, 480, gray);
        screen.hand_over(line.get_ref());
        (line, screen)
    };
    let (before, mut old) = shows("pretended", 100);
    assert_eq!(sees(&app.state, 20_000), Ok(1));
    let waits = json!({ "changed": true, "timeout_s": 20, "client": "waits" });
    assert_eq!(hub.op_observe(&app.state, waits.as_object().unwrap()).unwrap()["seq"], 1, "it knows this one now");
    thread::scope(|all| {
        let waits = all.spawn(|| hub.op_observe(&app.state, waits.as_object().unwrap()));
        thread::sleep(Duration::from_millis(50));
        // The next session begins, and the app still shows what it showed.
        hub.attach_session_owned("one app", true, app.tell.clone());
        hub.sync_share(Some("app"), Some("Notes"));
        assert!(sees(&app.state, 0).unwrap_err().contains("only Notes"));
        old.paint(0, 0, 64, 64, 16);
        let mut another = Screen::new(640, 480, 5);
        another.paint(0, 0, 640, 480, 16);
        let _ = another.offer(before.get_ref());
        thread::sleep(Duration::from_millis(50));
        assert!(!waits.is_finished(), "it heard of a change on the screen of before");
        assert!(sees(&app.state, 0).is_err() && hub.live.for_a_voice(None).is_none() && hub.live.size().is_none());
        let (_line, _now) = shows("one app", 200);
        let got = waits.join().unwrap().unwrap();
        assert!(got["seq"] == 1 && got["jpeg"].is_string(), "it gets all of the new screen");
        drop((before, old)); // the app of before goes now
        thread::sleep(Duration::from_millis(50));
        assert!(hub.live.can_show() && sees(&app.state, 0) == Ok(1));
    });
    // Whoever is through with a session shows nothing in the next.
    hub.detach_session("one app");
    assert_eq!(line_to(&app.state, None, json!({ "session": "one app" })).1["error"], json!("There is no such session."));
    assert!(sees(&app.state, 0).is_err() && !hub.live.can_show());
}

/// A picture that is being taken while the person changes what AIs see is gone with its session, and one that comes later isn't taken.
#[test]
fn a_picture_on_its_way_while_the_choice_changes_is_not_kept() {
    let state = Arc::new(ServiceState::new(ServiceConfig::default()));
    let hub = state.computer_rpc();
    let (tell, _told) = mpsc::channel::<String>();
    hub.attach_session_owned("whole screen", true, tell.clone());
    thread::scope(|all| {
        hub.take_from("whole screen", |taking| {
            all.spawn(|| hub.attach_session_owned("one app", true, tell.clone()));
            thread::sleep(Duration::from_millis(60));
            taking.record_jpeg_frame(1, vec![0x11; 64]);
        });
    });
    assert!(sees(&state, 0).is_err(), "the picture on its way");
    hub.take_from("whole screen", |taking| taking.record_jpeg_frame(2, vec![0x11; 64]));
    assert!(sees(&state, 0).is_err(), "the picture after it");
    hub.take_from("one app", |taking| taking.record_jpeg_frame(3, vec![0x11; 64]));
    assert_eq!(sees(&state, 0), Ok(3));
}

/// The app ends its session and begins the next one when the person changes a setting. An AI that looks right then gets the
/// first new picture, and doesn't hear that there is none. The app takes one only when it hears that somebody looks.
#[test]
fn an_ai_that_looks_while_the_session_comes_back_gets_its_first_picture() {
    let app = App::open(bank());
    let hub = app.state.computer_rpc();
    for (at, is_live) in [(2, false), (3, true)] {
        hub.detach_session(if is_live { "2" } else { "pretended" });
        let looks = thread::scope(|all| {
            let looks = all.spawn(|| (sees(&app.state, 8_000), app.look(json!({}))));
            thread::sleep(Duration::from_millis(80));
            let session = at.to_string();
            hub.attach_session_owned(&session, true, app.tell.clone());
            if !is_live {
                hub.take_from(&session, |hub| hub.record_jpeg_frame(at, vec![0x22; 64]));
                return looks.join().unwrap();
            }
            let (mut line, _) = line_to(&app.state, None, json!({ "session": session }));
            let mut heard = String::new();
            while !heard.contains("120") {
                assert!(line.read_line(&mut heard).unwrap() > 0);
            }
            let mut screen = Screen::new(640, 480, u64::from(at) - 1);
            screen.paint(0, 0, 640, 480, 200);
            screen.hand_over(line.get_ref());
            looks.join().unwrap()
        });
        assert_eq!(looks.0, Ok(at.into()));
        assert!(looks.1.contains("Next"), "{}", looks.1);
    }
    // It stays away: an AI hears that, and doesn't wait each time.
    hub.detach_session("3");
    hub.lock().forgotten_at = Instant::now().checked_sub(COMES_BACK_WITHIN);
    let asked = Instant::now();
    assert!(sees(&app.state, 8_000).is_err() && asked.elapsed() < Duration::from_millis(500));
}

/// "One app" with none chosen yet: every way to look or to work says why, and the app isn't asked for anything.
#[test]
fn with_one_app_and_none_chosen_an_ai_neither_looks_nor_works() {
    let app = App::open(bank());
    let (state, hub) = (&app.state, app.state.computer_rpc());
    let ask = |ask: Value| ask.as_object().unwrap().clone();
    hub.sync_share(Some("app"), None);
    hub.take_from("pretended", |hub| hub.record_jpeg_frame(1, vec![0x11; 64]));
    let open = json!({ "questions": [{ "name": "open", "kind": "predicate", "instructions": "Is a letter open?" }] });
    for (what, answer) in [
        ("observe", hub.op_observe(state, &Map::new())),
        ("elements", hub.op_elements(&ask(json!({ "app": "Mail" })))),
        ("find", hub.op_find(state, &ask(json!({ "target": "Next" })))),
        ("check", hub.op_check(state, &ask(json!({ "question": "Is a letter open?" })))),
        ("decide", hub.op_decide(state, &ask(open))),
        ("act", hub.op_act(state, &ask(json!({ "lines": ["press return"] })))),
        ("mark", hub.op_mark(state, &ask(json!({ "at": "Next" })))),
        ("cursor", hub.op_cursor(state, &ask(json!({ "at": "Next" })))),
        ("set_target", hub.op_set_target(&ask(json!({ "app": "Mail" })))),
        ("virtual_display", hub.op_virtual_display(state, &Map::new())),
    ] {
        let Err(ServiceError::Forbidden(why)) = answer else { panic!("{what}: {answer:?}") };
        assert!(why.contains("has not chosen it yet") && why.contains("Settings, \"What AIs see and know\", What they see"), "{what}: {why}");
    }
    assert_eq!((app.seen(), app.is().lists), (vec![], 0), "the app was asked");
    assert_eq!(app.act("say \"Hello\""), "(ok)", "talking shows nothing of the screen");
}

/// "One app" is the person's word that AIs see nothing else. An AI hears who can change that, and nothing changes.
#[test]
fn an_ai_cannot_see_more_than_the_one_app_the_person_picked() {
    let ask = |ask: Value| ask.as_object().unwrap().clone();
    let (tell, told) = mpsc::channel::<String>();
    let state = Arc::new(ServiceState::new(ServiceConfig::default()));
    let hub = state.computer_rpc();
    let begins = |id: &str, capture: Option<&str>, app: Option<&str>| {
        hub.attach_session_owned(id, true, tell.clone());
        hub.sync_session_config(Some("background"), app, None);
        hub.sync_share(capture, app);
    };
    begins("one", Some("app"), Some("Notes"));
    let more = [json!({}), json!({ "app": null }), json!({ "app": "Mail" }), json!({ "app": "Notes", "capture_mode": "screen" }), json!({ "capture_mode": "screen" })];
    let screens = [json!({}), json!({ "action": "place_window", "app": "Mail" })];
    // One that had a desktop before keeps it closed until the person shows more.
    hub.know_desks(&json!({ "desktops": [{ "id": "d1", "of": ["nova"] }] }));
    let desk = hub.screen_of(&state, &ask(json!({ "actor": "nova" }))).map(|_| Value::Null);
    for refused in more.iter().map(|more| hub.op_set_target(&ask(more.clone()))).chain(screens.iter().map(|screen| hub.op_virtual_display(&state, &ask(screen.clone())))).chain([desk]) {
        let Err(ServiceError::Forbidden(why)) = refused else { panic!("{refused:?}") };
        assert!(why.contains("only Notes") && why.contains("Settings, \"What AIs see and know\", What they see"), "{why}");
    }
    assert!(told.try_iter().next().is_none(), "the app was told to change");
    let same = hub.op_set_target(&ask(json!({ "app": "notes" }))).unwrap();
    assert_eq!((&same["target_app"], &same["capture_mode"]), (&json!("notes"), &json!("app")));
    // They have not chosen the app yet, and an older xDive that names only the app.
    begins("none yet", Some("app"), None);
    let Err(ServiceError::Forbidden(why)) = hub.op_set_target(&ask(json!({ "app": "Mail" }))) else { panic!() };
    assert!(why.contains("has not chosen it yet"), "{why}");
    begins("older", None, Some("Notes"));
    assert!(hub.op_set_target(&Map::new()).is_err());
    // The person can, at any time. From the whole screen an AI may go to one app and back.
    begins("whole", Some("screen"), None);
    for (app, sees) in [(json!("Mail"), "app"), (json!("Notes"), "app"), (json!(null), "screen")] {
        assert_eq!(hub.op_set_target(&ask(json!({ "app": app }))).unwrap()["capture_mode"], sees);
    }
}

/// An app that keeps the person's passwords is closed to every AI. Whoever asks for it by name hears that, and nothing reaches
/// the app. The rest of the screen stays open, and what is closed is said anew in each session.
#[test]
fn an_app_that_keeps_passwords_is_closed_to_every_ai_and_it_hears_why() {
    let app = App::open(bank());
    let (state, hub) = (&app.state, app.state.computer_rpc());
    let ask = |ask: Value| ask.as_object().unwrap().clone();
    let is_told = |what: &str, why: &str| assert!(why.contains("keeps the person's passwords, and only they can open it to an AI"), "{what}: {why}");
    assert!(hub.op_set_target(&ask(json!({ "app": "Vault" }))).is_ok(), "it isn't open yet, so nobody knows what it is");
    hub.take_from("pretended", |hub| hub.sync_client_state(None, None, vec!["Vault".to_string(), "com.example.vault".to_string()]));
    let asked = Instant::now();
    for (what, answer) in [
        ("observe", hub.op_observe(state, &Map::new())),
        ("elements", hub.op_elements(&ask(json!({ "app": "vault" })))),
        ("find", hub.op_find(state, &ask(json!({ "target": "Next", "app": "com.example.vault" })))),
        ("set_target", hub.op_set_target(&ask(json!({ "app": "Vault" })))),
        ("set_target, the whole screen", hub.op_set_target(&ask(json!({ "app": "Vault", "capture_mode": "screen" })))),
    ] {
        let Err(ServiceError::Forbidden(why)) = answer else { panic!("{what}: {answer:?}") };
        is_told(what, &why);
    }
    assert!(asked.elapsed() < Duration::from_secs(4), "it waited {:?}", asked.elapsed());
    assert_eq!((app.seen(), app.is().lists), (vec![], 0), "the app was asked");
    // The app holds the hands back itself, and says when it opened one.
    app.is().answers = [json!({ "ok": false, "error": "password_manager" }), json!({ "ok": true, "observed": { "open": "app", "but": "password_manager" } })].into();
    let (held_back, opened) = (app.act("press cmd+c"), app.act("open \"Vault\""));
    is_told(&held_back, &held_back);
    is_told(&opened, &opened);
    assert!(held_back.starts_with("(error: ") && opened.starts_with("(ok, but "), "{held_back} {opened}");
    assert!(hub.op_set_target(&Map::new()).is_ok() && hub.op_elements(&ask(json!({ "app": "Mail" }))).is_ok(), "the rest is open");
    hub.attach_session_owned("the next one", true, app.tell.clone());
    assert!(hub.op_set_target(&ask(json!({ "app": "Vault" }))).is_ok(), "it was closed in another session");
}

/// Preview and Guide are the person's word that nothing is clicked. An AI hears who can change that, and nothing changes.
#[test]
fn an_ai_cannot_end_the_persons_preview_or_guide() {
    for (picked, name) in [("dry-run", "Preview"), ("guide", "Guide")] {
        let (tell, told) = mpsc::channel::<String>();
        let hub = ComputerRpcHub::default();
        hub.attach_session_owned("held", true, tell);
        hub.sync_session_config(Some(picked), None, Some(true));
        for wanted in ["background", "drive"] {
            let ask = json!({ "mode": wanted, "drive_consent": true }).as_object().unwrap().clone();
            let Err(ServiceError::Forbidden(why)) = hub.op_mode(&ask) else { panic!("{picked} became {wanted}") };
            assert!(why.contains(name) && why.contains("Settings, \"General and colors\", How they click and type") && why.contains("\"In the background\""), "{why}");
        }
        assert_eq!(hub.op_mode(&Map::new()).unwrap()["mode"], picked);
        assert_eq!(hub.op_mode(&json!({ "mode": picked }).as_object().unwrap().clone()).unwrap()["mode"], picked);
        let sent: Vec<String> = told.try_iter().collect();
        assert!(!sent.iter().any(|sent| sent.contains("session.configure") && !sent.contains(picked)), "the app was told to change: {sent:?}");
        assert_eq!(sent.iter().filter(|sent| sent.contains("mode.held")).count(), 2, "the person's app hears of each: {sent:?}");
        // The person can, at any time.
        hub.sync_session_config(Some("background"), None, None);
        assert_eq!(hub.op_mode(&json!({ "mode": "drive" }).as_object().unwrap().clone()).unwrap()["mode"], "drive");
    }
    // What an AI switched to by itself, it can also leave.
    let hub = ComputerRpcHub::default();
    for mode in ["dry-run", "background", "guide", "background"] {
        assert_eq!(hub.op_mode(&json!({ "mode": mode }).as_object().unwrap().clone()).unwrap()["mode"], mode);
    }
}

#[test]
fn in_preview_an_ai_hears_that_nothing_was_done() {
    let app = App::open(bank());
    let hub = app.state.computer_rpc();
    hub.sync_session_config(Some("dry-run"), None, None);
    for line in ["click Next", "press cmd+n", "type \"hello\" into Notes", "open \"Notes\""] {
        let said = app.act(line);
        assert!(said.starts_with("(only planned: ") && said.contains("Settings, \"General and colors\", How they click and type"), "{said}");
    }
    let all = app.call(json!({ "lines": ["click Next"], "detailed": true }));
    assert_eq!((&all["ok"], &all["landed"]), (&json!(false), &json!(false)), "{all}");
    // What is only drawn or waited for is really done.
    assert_eq!(app.act("wait 1"), "(ok)");
    // One an AI switched to itself: it can go back alone.
    hub.sync_session_config(Some("background"), None, None);
    hub.op_mode(json!({ "mode": "dry-run" }).as_object().unwrap()).unwrap();
    assert_eq!(app.act("click Next"), "(only planned: xDive is in Preview, so nothing was clicked or typed)");
    hub.sync_session_config(Some("background"), None, None);
    assert_eq!(app.act("click Next"), "(ok, \"Next\", a button)");
}

/// What the app's own reader takes is read from its source, so a spelling that is added there and not here fails.
#[test]
fn every_word_the_app_knows_goes_through_the_check() {
    let source = |file: &str| std::fs::read_to_string(format!("{}/../../app/Sources/XdiveCore/{file}", env!("CARGO_MANIFEST_DIR"))).unwrap();
    let quoted = |text: &str| -> Vec<String> { text.split('"').skip(1).step_by(2).map(|word| word.replace("\\\\", "\\")).collect() };
    // Everything between `from` and the end of that list.
    let list = |source: &str, from: &str| {
        let start = source.find(from).unwrap_or_else(|| panic!("the app has no {from} any more")) + from.len();
        quoted(&source[start..start + source[start..].find(']').unwrap()])
    };
    let (commands, marks, keys) = (source("Commands.swift"), source("ScreenLayerProtocol.swift"), source("Keys.swift"));
    let mut wrong = Vec::new();
    for verb in list(&commands, "static let verbs: Set<String> = Set([").into_iter().chain(list(&marks, "public static let verbs: Set<String> = [")) {
        if line::verb_of(&verb).is_none() {
            wrong.push(verb);
        }
    }
    let pairs = |all: Vec<String>| -> Vec<(String, String)> { all.chunks(2).map(|pair| (pair[0].clone(), pair[1].clone())).collect() };
    let also = pairs(list(&commands, "static let verbAliases: [String: String] = [")).into_iter().chain(pairs(list(&marks, "public static let aliases: [String: String] = [")));
    for (word, means) in also {
        if line::verb_of(&word).map(|verb| if verb == "right_click" { "click".to_string() } else { verb }) != line::verb_of(&means) {
            wrong.push(word);
        }
    }
    for (key, means) in pairs(list(&keys, "public static let aliases: [String: String] = [")) {
        if line::keys(&key) != line::keys(&means) && means != "+" {
            wrong.push(key);
        }
    }
    assert!(wrong.is_empty(), "the app knows words the check does not: {wrong:?}. Add them to read-data/act-words.json");
}

#[test]
fn each_ai_hears_about_its_own_desktop_in_plain_words() {
    let state = Arc::new(ServiceState::new(ServiceConfig::default()));
    let (tell, told) = mpsc::channel::<String>();
    state.computer_rpc().attach_session_owned("person", true, tell);
    let ask = |who: &'static str| {
        let state = Arc::clone(&state);
        thread::spawn(move || {
            let ask = json!({ "actor": who, "app": "TextEdit", "create_new_window": true });
            state.computer_rpc().op_virtual_display(&state, ask.as_object().unwrap()).unwrap()
        })
    };
    let (nova, kai) = (ask("nova"), ask("kai"));
    let asked = |raw: String| serde_json::from_str::<Value>(&raw).unwrap()["data"]["actor_id"].as_str().map(String::from);
    let ids: Vec<String> = told.iter().filter_map(asked).take(2).collect();
    assert_eq!(state.computer_rpc().lock().pending_surface_waiters.len(), 2);
    for id in ids {
        let why = id.contains("kai").then_some("TextEdit opened, but shows no window.");
        state.computer_rpc().resolve_surface_report(&json!({ "actor_id": id, "surface": "virtual_display", "width": 1280, "height": 800, "placed_app": "TextEdit", "placed_ok": why.is_none(), "error": why }));
    }
    assert_eq!(nova.join().unwrap(), "You have a desktop of your own, 1280 x 800 pixels. TextEdit is on it.");
    assert_eq!(kai.join().unwrap(), "You have a desktop of your own, 1280 x 800 pixels. But: TextEdit opened, but shows no window.");
}

#[test]
fn op_decide_validates_question_schema_strictly() {
    let mut cfg = ServiceConfig::default();
    cfg.enable_native_engines = false;
    let state = ServiceState::new(cfg);
    let hub = state.computer_rpc();

    let bad_kind = json!({
        "questions": [{ "name": "q1", "kind": "invalid", "instructions": "check" }]
    });
    let err = hub.op_decide(&state, bad_kind.as_object().unwrap()).unwrap_err();
    assert!(err.message().contains("unsupported question kind"));

    let bad_choice = json!({
        "questions": [{ "name": "q2", "kind": "choice", "instructions": "pick", "options": [] }]
    });
    let err2 = hub.op_decide(&state, bad_choice.as_object().unwrap()).unwrap_err();
    assert!(err2.message().contains("non-empty options"));

    let bad_score = json!({
        "questions": [{ "name": "q3", "kind": "score", "instructions": "rate", "levels": 99 }]
    });
    let err3 = hub.op_decide(&state, bad_score.as_object().unwrap()).unwrap_err();
    assert!(err3.message().contains("levels in 2..=10"));
}

#[test]
fn op_check_diffs_previous_frame_against_current_frame() {
    let mut cfg = ServiceConfig::default();
    cfg.enable_native_engines = false;
    let state = Arc::new(ServiceState::new(cfg));
    let hub = state.computer_rpc();
    hub.attach_session_owned("pretended", true, mpsc::channel().0);
    // Record two genuinely different frames; op_check must NOT compare latest frame to itself.
    hub.record_jpeg_frame(1, vec![0x11u8; 64]);
    hub.record_jpeg_frame(2, vec![0xEEu8; 64]);
    let res = hub
        .op_check(
            &state,
            json!({
                "question": "Has the screen changed?",
                "supports_vision": false
            })
            .as_object()
            .unwrap(),
        )
        .unwrap();
    assert_eq!(res["via"], "roi_xxh3_diff", "got {res}");
    assert_eq!(res["answer"], "yes", "got {res}");
    let diff_frac = res["evidence"]["frame_changed_fraction"]
        .as_f64()
        .unwrap_or(0.0);
    assert!(
        diff_frac > 0.0,
        "expected frame_changed_fraction > 0.0 when consecutive frames differ, got {res}"
    );
}

#[test]
fn op_resolve_ladder_accepts_action_and_available_rungs_aliases() {
    let hub = ComputerRpcHub::new();
    let res = hub
        .op_resolve_ladder(
            json!({
                "action": "rename 20 files",
                "available_rungs": ["cli", "screen_pixel"]
            })
            .as_object()
            .unwrap(),
        )
        .unwrap();
    let ordered = res["ordered_rungs"].as_array().unwrap();
    assert!(!ordered.is_empty(), "expected non-empty ordered_rungs: {res}");
    assert_eq!(ordered[0], "cli", "got {res}");
    assert!(
        ordered.iter().any(|r| r == "screen_pixel"),
        "expected screen_pixel in {res}"
    );
}

/// Words from somewhere untrusted ask, whatever is off or missing: a harmless step, a risky one, and while the compiled
/// rules are gone because new ones are being saved.
#[test]
fn untrusted_words_always_ask() {
    let state = Arc::new(ServiceState::new(ServiceConfig { enable_native_engines: true, ..ServiceConfig::default() }));
    let (tx, rx) = mpsc::channel::<String>();
    state.computer_rpc().attach_session_owned("untrusted-words", true, tx);
    state.computer_rpc().sync_confirmations(false);
    let app = Arc::clone(&state);
    let asked = thread::spawn(move || {
        let mut asked = 0;
        while let Ok(raw) = rx.recv_timeout(Duration::from_secs(20)) {
            let said: Value = serde_json::from_str(&raw).unwrap();
            let data = &said["data"];
            if said["type"] == "confirm.request" {
                asked += 1;
                app.computer_rpc().resolve_confirm_reply(data["confirm_id"].as_str().unwrap(), false);
            } else if said["type"] == "ax.query" {
                app.computer_rpc().resolve_ax_result(&json!({ "query_id": data["query_id"], "elements": [] }));
            } else if said["type"] == "computer.commands" {
                panic!("it was done without asking: {said}");
            } else if data == "done" {
                break;
            }
        }
        asked
    });
    let step = |line: &str| {
        let ask = json!({ "lines": [line], "taint_sources": ["untrusted_web"], "allow_raw_coords": true, "confirm_timeout_ms": 5000, "timeout_ms": 1000 });
        let did = state.computer_rpc().op_act(&state, ask.as_object().unwrap()).unwrap();
        assert!(did.to_string().contains("(declined: "), "{line}: {did}");
    };
    step("press return");
    step("press cmd+delete");
    for known in state.policy_op(&json!({ "op": "list" })).unwrap()["policy_ids"].as_array().unwrap() {
        state.policy_op(&json!({ "op": "drop", "policy_id": known })).unwrap();
    }
    step("press return");
    state.computer_rpc().inner.lock().unwrap().active_session.as_ref().unwrap().outbound_tx.send(json!({ "data": "done" }).to_string()).unwrap();
    assert_eq!(asked.join().unwrap(), 3);
}

/// On Dec 24 2026 macOS refused the library that checks steps and loaded all the others. Nobody can say what is risky then, so
/// everything asks: what comes from somewhere untrusted, though the person once allowed it for good, and every other step,
/// though they turned asking off.
#[test]
fn while_nobody_can_check_a_step_it_asks() {
    let app = App::on(ServiceState::without_the_gate, bank(), "");
    let always = json!({ "version": 1, "rules": [{ "rule_id": "r1", "pattern": "press return", "tool": "xdive_act", "action_kind": "press", "title": "",
        "source_decision_id": "", "approved_by": "user", "modality": "click", "enabled": true, "created_at": "" }] });
    std::fs::write(&app.state.config().auto_approve_rules_path, always.to_string()).unwrap();
    let untrusted = || app.call(json!({ "client": "a", "lines": ["press return"], "taint_sources": ["untrusted_web"], "confirm_timeout_ms": 1000 }))[0].to_string();
    let judged = || app.state.evaluate_auto_approve(&json!({ "tool": "xdive_act", "action_kind": "press", "pattern": "press return", "taint_sources": ["untrusted_web"] })).unwrap();

    let with_asking_on = untrusted();
    app.state.computer_rpc().sync_confirmations(false);
    let went = [with_asking_on, untrusted(), app.act("click \"Delete account\""), app.act("click Next")];
    let seen = app.seen();
    assert!(seen.iter().all(|seen| seen.ends_with('?')) && seen.len() == 4, "it was done without asking: {seen:?}, {went:?}");
    assert!(went.iter().all(|said| said.contains("(declined: the person was asked '")), "{went:?}");
    assert_eq!(judged()["auto_execute"], false, "somebody else judged it");

    app.is().allows = Some(true);
    assert_eq!(app.act("click Next"), "(ok, \"Next\", a button)", "their yes counts");
}

#[test]
fn without_the_engine_untrusted_words_are_judged_as_such() {
    let state = ServiceState::new(ServiceConfig { enable_native_engines: false, ..ServiceConfig::default() });
    let why = |action: Value| state.evaluate_auto_approve(&action).unwrap()["reason"].as_str().unwrap().to_string();
    assert!(why(json!({ "pattern": "press return", "taint_sources": ["untrusted_web"] })).starts_with("taint_firewall:"));
    assert!(why(json!({ "pattern": "press return", "taint": "untrusted_data" })).starts_with("taint_firewall:"));
    assert_eq!(why(json!({ "pattern": "press return", "taint_sources": [] })), "native_policy_engine_unavailable");
}

/// What the person gave an AI, like what they circled, it sees by its name, also when its own program may open no file there. It gets
/// nothing else out of that folder, and nothing beside it.
#[test]
fn an_ai_sees_the_picture_it_was_given_and_no_other_file() {
    let home = std::env::temp_dir().join(format!("xdive-given-{}", std::process::id()));
    let (folder, jpeg) = (home.join("dropped-photos"), [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]);
    std::fs::create_dir_all(&folder).unwrap();
    for place in [folder.join("circled.jpg"), home.join("beside.jpg")] {
        std::fs::write(place, jpeg).unwrap();
    }
    std::fs::write(folder.join("note.txt"), "Only for me").unwrap();
    std::os::unix::fs::symlink(home.join("beside.jpg"), folder.join("link.jpg")).unwrap();
    let [whole, beside] = [folder.join("circled.jpg"), home.join("beside.jpg")].map(|path| path.display().to_string());
    for name in ["circled.jpg", &whole] {
        let seen = given(&folder, name).unwrap();
        assert_eq!(seen["parts"], json!([{ "said": "circled.jpg", "type": "image/jpeg", "data": base64_encode(&jpeg) }]), "{name}");
    }
    for name in ["beside.jpg", "../beside.jpg", &beside, "link.jpg", "note.txt", "other.jpg", "..", "/", ""] {
        let Err(why) = given(&folder, name) else { panic!("{name} was opened") };
        assert!(!why.message().contains("Only for me"), "{name}: {}", why.message());
    }
    // A photo larger than its program takes comes smaller.
    #[cfg(target_os = "macos")]
    {
        let mut noise = 1u32;
        let dots: Vec<u8> = std::iter::repeat_with(|| { noise ^= noise << 13; noise ^= noise >> 17; noise ^= noise << 5; noise as u8 }).take(1400 * 1000 * 3).collect();
        let mut photo = png::Encoder::new(std::fs::File::create(folder.join("photo.png")).unwrap(), 1400, 1000);
        photo.set_color(png::ColorType::Rgb);
        photo.write_header().unwrap().write_image_data(&dots).unwrap();
        assert!(std::fs::metadata(folder.join("photo.png")).unwrap().len() > 3_700_000);
        let seen = given(&folder, "photo.png").unwrap();
        let data = seen["parts"][0]["data"].as_str().unwrap();
        assert!(seen["parts"][0]["type"] == "image/jpeg" && data.starts_with("/9j/") && data.len() < 5_000_000, "{}", data.len());
    }
    std::fs::remove_dir_all(home).unwrap();
}

#[test]
fn pure_screen_freehand_draw_mark_skips_full_ax_crawl() {
    let app = App::open(bank());
    for ask in [
        json!({
            "draw": "M 10 10 L 90 90",
            "view": [100, 100],
            "box": [0.25, 0.25, 0.5, 0.5]
        }),
        json!({
            "at": "screen",
            "draw": "M 10 10 L 90 90",
            "view": [100, 100],
            "box": [25, 25, 50, 50],
            "keep": true
        }),
        json!({
            "at": [640, 400],
            "draw": "M 10 10 L 90 90",
            "view": [100, 100],
            "keep": true
        }),
    ] {
        let reply = app
            .state
            .computer_rpc()
            .op_mark(&app.state, ask.as_object().unwrap())
            .expect("freehand screen/coordinate draw succeeds");
        assert!(reply.as_str().unwrap_or("").contains("Drew it"), "{reply}");
    }
    assert_eq!(app.is().lists, 0, "pure screen/box/coordinate freehand draw must skip AX crawl");
    let clear_all = json!({ "clear": "all" });
    let cleared = app
        .state
        .computer_rpc()
        .op_mark(&app.state, clear_all.as_object().unwrap())
        .expect("clear all marks succeeds");
    assert!(cleared.as_str().unwrap_or("").contains("gone") || cleared.as_str().unwrap_or("").contains("no such"), "{cleared}");
}

#[test]
fn a_room_mark_reaches_the_same_pen_and_is_shared_only_if_accepted() {
    let app = App::open(Vec::new());
    let store = app.state.surfaces_party();
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let (mut relay, origin) = crate::surfaces_party::spawn_ephemeral_signal_server(&[root]).unwrap();
    let (tx, rx) = mpsc::channel();
    store.attach_app_link("pretended", tx);
    let share = store.dispatch_surface_op(&app.state, "surface_share", json!({
        "signal_url":origin, "peer_actor":"link", "ttl_seconds":3600,
        "surfaces":[{"surface_id":"sheet","kind":"display","width":1440,"height":900,"acl_mode":"draw"},
                    {"surface_id":"still","kind":"display","width":1440,"height":900,"acl_mode":"view"}]
    }).as_object().unwrap(), None);
    let _ = relay.kill();
    let _ = relay.wait();
    let share = share.unwrap();
    let secret = share["invites"]["link"]["join_url"].as_str().unwrap().split("&k=").nth(1).unwrap().split('&').next().unwrap();
    let key = RoomDataKey::derive(secret, share["room_id"].as_str().unwrap()).unwrap();
    let sent = || -> Vec<Value> {
        rx.try_iter().map(|raw| serde_json::from_str::<Value>(&raw).unwrap()).filter(|f| f["type"] == "room.message.out").map(|f| {
            let wire: Value = serde_json::from_str(f["data"]["payload"].as_str().unwrap()).unwrap();
            open_envelope(&key, &wire["envelope"]).unwrap()["event"].clone()
        }).collect()
    };
    let frames = || sent().len();
    let denied = app.state.computer_rpc().op_mark(&app.state, json!({
        "client":"pen", "surface_id":"still", "kind":"circle", "is_owner":true, "acl_mode":"draw"
    }).as_object().unwrap());
    assert!(matches!(denied, Err(ServiceError::Forbidden(_))), "{denied:?}");
    assert!(app.seen().is_empty());
    assert_eq!(frames(), 0);
    let draw = |kind: &str| app.state.computer_rpc().op_mark(&app.state, json!({
        "client":"pen", "actor_id":"worker", "surface_id":"sheet", "kind":kind, "u":0.5, "v":0.25, "radius":25, "item_id":"ring"
    }).as_object().unwrap());
    app.is.lock().unwrap().draws_not.push_back(json!({"ok":false,"why":"covered"}));
    assert!(draw("circle").is_err());
    assert_eq!(frames(), 0);
    app.seen();
    let hub = app.state.computer_rpc();
    hub.took_off(&[json!("worker")]);
    assert!(draw("circle").unwrap().get("words").is_none());
    app.seen();
    assert_eq!(frames(), 1);
    hub.took_off(&[json!("pen")]);
    let result = draw("circle").unwrap();
    assert!(result["words"].as_str().unwrap().ends_with("They took off what you drew before."));
    assert_eq!(result["pixel_coords"]["x"], 720.0);
    assert_eq!(result["pixel_coords"]["y"], 225.0);
    assert_eq!(app.seen(), ["circle 695.0 200.0 50.0 50.0 keep"]);
    // A friend's xDive may be older. It reads these names, and it skips what it doesn't know.
    let ring = json!({"kind":"circle", "surface_id":"sheet", "actor_id":"pen", "actor_kind":"ai", "display_name":"pen",
        "u":0.5, "v":0.25, "radius_norm":25.0 / 900.0, "width":4.0, "item_id":"ring"});
    assert_eq!(sent(), [ring]);
    draw("erase").unwrap();
    assert!(app.seen()[0].starts_with("clear ["));
    let gone = sent();
    assert_eq!((gone.len(), &gone[0]["kind"], &gone[0]["item_id"]), (1, &json!("erase"), &json!("ring")));
    for (kind, reads) in [("box", ["w_norm", "h_norm"]), ("arrow", ["u1", "v2"]), ("line", ["u1", "v2"]), ("label", ["text", "u"])] {
        draw(kind).unwrap();
        assert!(app.seen()[0].starts_with(kind));
        let event = sent().pop().unwrap();
        assert!(event["kind"] == kind && reads.iter().all(|name| !event[*name].is_null()), "{event}");
    }
    let unnamed = app.state.computer_rpc().op_mark(&app.state, json!({
        "client":"pen", "surface_id":"sheet", "kind":"circle", "u":0.5, "v":0.5
    }).as_object().unwrap()).unwrap();
    assert_eq!(sent()[0]["item_id"], unnamed["item_id"], "it gets a name, so that it can be taken away");
}

#[test]
fn a_rule_that_asks_before_a_layer_change_is_respected() {
    let app = App::with_rules(Vec::new(), r#"{"rules":[{"tool_id":"*","label":"Check first","decision":"ask"}]}"#);
    let answer = app.state.computer_rpc().op_mark(&app.state, json!({
        "client":"pen","edit":{"action":"erase","refs":["line:set:0"]}
    }).as_object().unwrap());
    assert!(matches!(answer, Err(ServiceError::Forbidden(_))));
    assert!(app.seen().iter().any(|line| line.ends_with('?')));
}

#[test]
fn ask_precedes_every_kept_stroke_even_inside_a_batch_or_after_clear() {
    let app = App::open(bank());
    let (result, seen) = app.mark(json!({"clear":true,"edit":{"action":"read"}}));
    assert!(result.starts_with("no:") && seen.is_empty());
    for request in [
        json!({"at":"Next","keep":true}),
        json!({"marks":[{"text":"word","layer":"/workspace/other"}]}),
        json!({"clear":true}),
        json!({"clear":"m1","at":"Next","keep":true}),
    ] {
        let app = App::with_rules(bank(), r#"{"rules":[{"tool_id":"*","label":"Check first","decision":"ask"}]}"#);
        let (_, seen) = app.mark(request.clone());
        assert!(seen.len() == 1 && seen[0].ends_with('?'), "{request}: {seen:?}");
    }
}

#[test]
fn only_the_pen_they_took_off_hears_about_it_once() {
    let app = App::open(bank());
    let note = "They took off what you drew before.";
    let draw = |by: &str| app.mark(json!({"client":by, "at":"Next"})).0;
    let erase = json!({
        "id":"press", "made_by":"actor:human", "tool_ref":"tool:erase",
        "body":{"effects":{"hide_refs":["line:set:0"],"taken_off":["pen"]}}
    });
    let press = || crate::screen_items_ops::handle_post_marks(&app.state, erase.to_string().as_bytes());
    assert_eq!(press().0, 200);
    assert!(!draw("other").contains(note));
    assert!(draw("pen").ends_with(note));
    assert_eq!(press().0, 200);
    assert!(!draw("pen").contains(note));
    app.mark(json!({"client":"pen","clear":true}));
    assert!(!draw("pen").contains(note));
}

/// At the lock screen an AI was sent to look for a missing permission.
#[test]
fn at_the_lock_screen_an_ai_hears_that_the_computer_is_locked() {
    let locked = super::things::why_nothing(true);
    assert!(locked.starts_with("This computer is locked"), "{locked}");
    assert!(!locked.contains("Accessibility"), "{locked}");
    assert!(super::things::why_nothing(false).contains("Accessibility"));
}

/// Exercise the socket tool gate and count actual commands at the in-memory app.
fn turn_action(app: &App, connection: &str, claimed: u64) -> Result<Value, ServiceError> {
    turn_lines(app, connection, claimed, &["click Next"])
}

fn turn_lines(app: &App, connection: &str, claimed: u64, lines: &[&str]) -> Result<Value, ServiceError> {
    let req = json!({
        "tool": "xdive_act", "arguments": { "lines": lines },
        "turn_number": claimed, "actor_id": "peer:other", "we_run_it": true
    });
    crate::socket::dispatch_op(&app.state, "tool_exec", req.as_object().unwrap(), Some(connection), None)
}

fn refused_turn(app: &App, connection: &str, claimed: u64) {
    let answer = turn_action(app, connection, claimed).unwrap();
    assert_eq!(answer["isError"], true);
    assert_eq!(answer["content"][0]["text"], "Blocked: stale turn. This request is older than xDive’s current turn.");
    assert!(app.seen().is_empty());
}

#[test]
fn action_turn_stop_and_same_actor_supersession_keep_the_original_binding() {
    let app = App::open(bank());
    let state = &app.state;
    let actor = "peer:first";
    let first = state.open_user_turn(&[actor.into()], false, false);
    let old = state.grants.for_turn(actor, first);
    let newer = state.open_user_turn(&[actor.into()], false, false);
    refused_turn(&app, &old.connection, newer);
    let fresh = state.grants.for_turn(actor, newer);
    assert_eq!(turn_action(&app, &fresh.connection, first).unwrap()["isError"], false);
    assert_eq!(app.seen(), ["press #2 of e1"]);
    let stop = state.revoke_user_turn();
    refused_turn(&app, &fresh.connection, stop);
}

#[test]
fn action_turn_expired_connection_cannot_fall_back_to_a_claimed_current_turn() {
    let app = App::open(bank());
    let actor = "peer:first";
    let first = app.state.open_user_turn(&[actor.into()], false, false);
    let child = app.state.grants.for_turn(actor, first);
    let connection = child.connection.clone();
    drop(child);
    assert!(matches!(turn_action(&app, &connection, first), Err(ServiceError::Forbidden(_))));
    assert!(app.seen().is_empty());
}

#[test]
fn action_turn_unrelated_actor_allows_only_the_bound_child_until_global_stop() {
    let app = App::open(bank());
    let state = &app.state;
    let actor = "peer:first";
    let first = state.open_user_turn(&[actor.into()], false, false);
    let child = state.grants.for_turn(actor, first);
    let other = state.open_user_turn(&["peer:other".into()], false, false);
    assert!(!state.has_newer_words(actor, first));
    assert_eq!(turn_action(&app, &child.connection, other).unwrap()["isError"], false);
    assert_eq!(app.seen(), ["press #2 of e1"]);
    refused_turn(&app, actor, other);
    refused_turn(&app, "unknown", first);
    let stop = state.revoke_user_turn();
    // Speech history and child liveness alone would still allow A.
    assert!(!state.has_newer_words(actor, first));
    assert!(state.grants.turn(&child.connection).is_some());
    refused_turn(&app, &child.connection, stop);
}

#[test]
fn action_turn_confirmation_rechecks_stop_expiry_and_supersession() {
    for event in ["other", "stop", "expired", "same", "session", "completed"] {
        let app = App::open(bank());
        let state = &app.state;
        let actor = "peer:first";
        let first = state.open_user_turn_for_session(Some("voice"), &[actor.into()], true, true);
        let child = state.grants.for_turn(actor, first);
        let connection = child.connection.clone();
        app.is().is_busy = true;
        thread::scope(|scope| {
            let step = scope.spawn(|| turn_lines(&app, &connection, first, &["click \"Delete account\""]).unwrap());
            let deadline = Instant::now() + Duration::from_secs(5);
            while app.is().seen.is_empty() {
                assert!(!step.is_finished() && Instant::now() < deadline, "{event}: no question");
                thread::yield_now();
            }
            assert_eq!(app.seen(), ["Press \"Delete account\"?"]);
            state.open_user_turn(&["peer:other".into()], true, true);
            assert!(!state.has_user_turn_grant(Some(actor), Some(first), true, true));
            match event {
                "stop" => { state.revoke_user_turn(); }
                "expired" => drop(child),
                "same" => { state.open_user_turn(&[actor.into()], false, false); }
                "session" => {
                    state.rekey_live_session("voice", "renamed");
                    state.revoke_user_turn_for_session("renamed");
                }
                "completed" => assert!(state.complete_actor_turn_number(actor, first)),
                _ => state.revoke_user_turn_for_session("elsewhere"),
            }
            let hub = state.computer_rpc();
            let id = hub.lock().pending_confirm_waiters.keys().next().unwrap().clone();
            app.is().is_busy = false;
            assert!(hub.resolve_confirm_reply(&id, Some(true)));
            let answer = step.join().unwrap();
            let seen = app.seen();
            assert_eq!(answer["isError"], event != "other", "{event}: {answer}");
            if event == "other" {
                assert_eq!(seen.len(), 1);
                assert!(seen[0].starts_with("press #1 of "), "{seen:?}");
            } else {
                assert!(seen.is_empty(), "{event}: {seen:?}");
            }
            assert!(hub.lock().pending_cmd_waiters.is_empty());
        });
    }
}

#[test]
fn action_turn_stop_at_enqueue_blocks_first_and_subsequent_commands() {
    for before_first in [true, false] {
        let app = App::open(bank());
        let state = &app.state;
        let first = state.open_user_turn(&["peer:first".into()], false, false);
        let child = state.grants.for_turn("peer:first", first);
        state.open_user_turn(&["peer:other".into()], false, false);
        let service = state.clone();
        let stop = Box::new(move || { service.revoke_user_turn(); });
        super::act::BEFORE_ENQUEUE.set(Some(if before_first { stop } else {
            Box::new(move || super::act::BEFORE_ENQUEUE.set(Some(stop)))
        }));
        let answer = turn_lines(&app, &child.connection, first, &["click Next", "click Next"]).unwrap();
        assert_eq!(answer["isError"], true, "{answer}");
        assert_eq!(answer["content"][0]["text"], crate::state::STALE_TURN);
        let seen = app.seen();
        if before_first { assert!(seen.is_empty()); } else { assert_eq!(seen, ["press #2 of e1"]); }
        assert!(state.computer_rpc().lock().pending_cmd_waiters.is_empty());
    }
}

#[test]
fn action_turn_missing_owner_history_and_late_registration_never_authorize() {
    let app = App::open(bank());
    let state = &app.state;
    let first = state.open_user_turn(&["peer:first".into()], true, true);
    let unknown = state.grants.for_turn("peer:unknown", first);
    state.record_actor_turn_number("peer:unknown", first);
    let newer = state.open_user_turn(&["peer:other".into()], true, true);
    refused_turn(&app, &unknown.connection, newer);
    state.revoke_user_turn();
    let late = state.grants.for_turn("peer:first", first);
    let next = state.open_user_turn(&["peer:third".into()], false, false);
    refused_turn(&app, &late.connection, next);
    let fresh = state.grants.for_turn("peer:third", next);
    assert_eq!(turn_action(&app, &fresh.connection, first).unwrap()["isError"], false);
    assert_eq!(app.seen(), ["press #2 of e1"]);
}

#[test]
fn action_turn_interrupted_sound_needs_a_known_new_target_and_keeps_call_control_strict() {
    let app = App::open(bank());
    let state = &app.state;
    let first = state.open_user_turn(&["peer:first".into()], true, true);
    let child = state.grants.for_turn("peer:first", first);
    let sound = state.a_sound_cuts_off();
    refused_turn(&app, &child.connection, sound);
    state.words_came();
    refused_turn(&app, &child.connection, sound);
    let other = state.open_user_turn(&["peer:other".into()], true, true);
    assert_eq!(turn_action(&app, &child.connection, other).unwrap()["isError"], false);
    assert_eq!(app.seen(), ["press #2 of e1"]);
    let end = json!({"tool":"xdive_end_call", "turn_number":other, "arguments":{}});
    let refused = crate::socket::dispatch_op(state, "tool_exec", end.as_object().unwrap(), Some(&child.connection), None).unwrap();
    assert_eq!(refused["isError"], true);
    assert_eq!(refused["content"][0]["text"], crate::state::STALE_TURN);
    let unknown = state.open_user_turn(&["a display name".into()], false, false);
    refused_turn(&app, &child.connection, unknown);
    let name = state.grants.for_turn("a display name", unknown);
    let another = state.open_user_turn(&["peer:another".into()], false, false);
    refused_turn(&app, &name.connection, another);
    refused_turn(&app, &child.connection, another);
}

#[test]
fn action_turn_owner_stop_and_emergency_end_old_grants_on_every_actor() {
    for emergency in [false, true] {
        let app = App::open(bank());
        let state = &app.state;
        let a = state.open_user_turn(&["peer:a".into()], false, false);
        let first = state.grants.for_turn("peer:a", a);
        let b = state.open_user_turn(&["peer:b".into()], false, false);
        let second = state.grants.for_turn("peer:b", b);
        if emergency {
            assert!(crate::sound_gestures::dispatch_sound_gesture_operation(state, "emergency_stop", &json!({})));
        } else {
            crate::socket::dispatch_op(state, "stop", &Map::new(), None, None).unwrap();
        }
        let after = state.open_user_turn(&["peer:c".into()], false, false);
        for child in [first, second] {
            refused_turn(&app, &child.connection, after);
            let direct = json!({"lines":["click Next"], "turn_number":after});
            assert!(matches!(crate::socket::dispatch_op(state, "act", direct.as_object().unwrap(), Some(&child.connection), None), Err(ServiceError::Forbidden(_))));
        }
        assert!(app.seen().is_empty());
    }
}

#[test]
fn action_turn_old_session_release_cannot_revoke_a_new_grant_or_revive_a_retired_one() {
    let app = App::open(bank());
    let state = &app.state;
    let actor = "peer:first";
    let first = state.open_user_turn_for_session(Some("old"), &[actor.into()], false, false);
    let old = state.grants.for_turn(actor, first);
    let second = state.open_user_turn_for_session(Some("next"), &[actor.into()], false, false);
    let new = state.grants.for_turn(actor, second);
    let other = state.open_user_turn(&["peer:other".into()], false, false);
    state.revoke_user_turn_for_session("old");
    state.release_actor_user_turn_grant(actor, first);
    refused_turn(&app, &old.connection, other);
    assert_eq!(turn_action(&app, &new.connection, other).unwrap()["isError"], false);
    assert_eq!(app.seen(), ["press #2 of e1"]);
    state.clear_actor_turn_numbers(actor);
    state.begin_heard_turn(actor, second);
    refused_turn(&app, &new.connection, other);
}

#[test]
fn native_event_spends_only_its_own_observation_and_one_specific_quit_answer() {
    let app = App::open(vec![]);
    let hub = app.state.computer_rpc();
    hub.record_jpeg_frame(7, vec![1; 64]);
    let look = || hub.op_observe(&app.state, json!({"client":"a","source":"screen"}).as_object().unwrap()).unwrap();
    let quit = |id: &str| app.call(json!({"client":id,"event":{"kind":"key","combo":"cmd+q"},"confirm_timeout_ms":300}));
    assert_eq!(look()["seq"], 7);
    assert!(quit("b").as_str().unwrap().contains("Observe"));
    app.is().allows = Some(true);
    quit("a");
    assert_eq!(app.seen(), ["Press cmd+q (quits or closes)?", "press cmd+q"]);
    assert!(quit("a").as_str().unwrap().contains("Observe"));
    assert!(app.seen().is_empty());
    for answer in [Some(false), None] {
        look();
        app.is().allows = answer;
        quit("a");
        assert_eq!(app.seen(), ["Press cmd+q (quits or closes)?"]);
        assert!(quit("a").as_str().unwrap().contains("Observe"));
    }
    look();
    assert!(app.call(json!({"client":"a","event":{"kind":"click","x":65535,"y":0}})).as_str().unwrap().contains("Observe"));
    for event in [json!({"kind":"text","text":"abc","approved":true}), json!({"kind":"key","combo":"q\nclick"}),json!({"kind":"move","x":-1,"y":0})] {
        assert!(app.call(json!({"client":"a","event":event})).as_str().unwrap().contains("Invalid"));
    }
    assert!(app.seen().is_empty());
}

#[test]
fn quit_repeated_while_pending_never_prompts_or_executes_twice() {
    let app = App::open(vec![]);
    app.is().is_busy = true;
    let request = json!({"client":"same","lines":["press cmd+q"],"confirm_timeout_ms":2500});
    thread::scope(|tasks| {
        let first = tasks.spawn(|| app.call(request.clone()));
        let until = Instant::now() + Duration::from_secs(2);
        while app.is().seen.is_empty() && Instant::now() < until { thread::sleep(Duration::from_millis(5)); }
        let hub = app.state.computer_rpc();
        let id = hub.lock().pending_confirm_waiters.keys().next().cloned().unwrap();
        assert!(app.call(request.clone()).to_string().contains("already waiting"));
        app.is().is_busy = false;
        assert!(hub.resolve_confirm_reply(&id, true));
        first.join().unwrap();
        assert!(!hub.resolve_confirm_reply(&id, true));
    });
    assert_eq!(app.seen(), ["Press cmd+q (quits or closes)?", "press cmd+q"]);
}
