//! Real apps on a real desktop, in a sealed container: `tests/desktop/run.sh`. Never run these on somebody's own screen.
#![cfg(target_os = "linux")]

use serde_json::{json, Value};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use xdive_hands::{Answer, Ask, Checks, Door, Hand, May, Out, Owner, Rule, Signed, Until, Yes};
use xdive_hands_screen::Screen;

const LONG: usize = 24_000;

type Told = Arc<Mutex<Vec<Value>>>;
type Before = Arc<Mutex<Option<Box<dyn FnOnce() + Send>>>>;

struct Desk {
    screen: Arc<Screen>,
    door: Door,
    owner: Owner,
    /// What the owner's rules were told.
    told: Told,
    /// Something that happens while the rules are being asked.
    before: Before,
    pages: Mutex<std::collections::BTreeMap<String, String>>,
    number: AtomicU64,
    apps: Mutex<Vec<Child>>,
}

impl Desk {
    fn new() -> Self {
        let screen = Arc::new(Screen::open().unwrap());
        let (told, before) = (Told::default(), Before::default());
        let (tell, wait) = (told.clone(), before.clone());
        let rules = move |_: &Ask, touches: &Value| {
            tell.lock().unwrap().push(touches.clone());
            if let Some(does) = wait.lock().unwrap().take() {
                does();
            }
            Rule::Go
        };
        let checks = Checks { proof: Box::new(|_, _, _, _| true), rules: Box::new(rules) };
        let (door, owner) = Door::open(checks, vec![screen.clone()]).unwrap();
        let desk = Self { screen, door, owner, told, before, pages: Mutex::default(), number: AtomicU64::new(1), apps: Mutex::default() };
        desk.yes("sam");
        desk
    }

    fn yes(&self, guest: &str) {
        self.yes_until(guest, Until::Stopped);
    }

    fn yes_until(&self, guest: &str, until: Until) {
        let yes = self.owner.yes(Yes { guest: guest.into(), may: May::Anything, and_theirs: false, asks_nothing: false, until });
        self.pages.lock().unwrap().insert(guest.into(), self.door.name(yes, guest).unwrap());
    }

    fn ask_as(&self, guest: &str, action: &str, body: Value) -> Answer {
        self.numbered(guest, self.number.fetch_add(1, SeqCst), action, body)
    }

    fn numbered(&self, guest: &str, number: u64, action: &str, body: Value) -> Answer {
        let name = self.pages.lock().unwrap()[guest].clone();
        self.door.ask(Signed { guest: guest.into(), name, number, action: action.into(), body: body.to_string(), signature: String::new() })
    }

    /// Presses "Pay" on this page after the owner said yes to it. `meanwhile` happens while their rules are asked again.
    fn pays(&self, page: &Value, meanwhile: impl FnOnce() + Send + 'static) -> Out {
        let (number, body) = (self.number.fetch_add(1, SeqCst), json!({"element_token": self.thing(page, "Pay"), "delivery_mode": "foreground"}));
        let press = || whole(self.numbered("sam", number, "click", body.clone()));
        let why = asks(press());
        assert_eq!(asks(press()), why);
        assert!(why.contains("money"), "{why}");
        let name = self.pages.lock().unwrap()["sam"].clone();
        assert!(self.owner.yes_to(&name, number, &why));
        *self.before.lock().unwrap() = Some(Box::new(meanwhile));
        press()
    }

    /// The whole answer, put together again when it came in pieces.
    fn end(&self, action: &str, body: Value) -> Out {
        let since = Instant::now();
        loop {
            match whole(self.ask_as("sam", action, body.clone())) {
                // On a busy computer the look before a press can end too early. Nothing was done then.
                Out::Refused(why) if why.ends_with("Try again.") && since.elapsed() < Duration::from_secs(120) => {}
                end => return end,
            }
        }
    }

    fn done(&self, action: &str, body: Value) -> Value {
        match self.end(action, body.clone()) {
            Out::Done(words) => words,
            other => panic!("{action} {body}: {other:?}"),
        }
    }

    fn refused(&self, action: &str, body: Value) -> String {
        match self.end(action, body.clone()) {
            Out::Refused(why) => why,
            other => panic!("{action} {body} was not refused: {other:?}"),
        }
    }

    fn start(&self, program: &str, args: &[&str]) {
        let child = Command::new(program).args(args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
        self.apps.lock().unwrap().push(child.unwrap());
    }

    /// The window with these words in its title, once it is there.
    fn window(&self, words: &str) -> Value {
        let since = Instant::now();
        loop {
            let all = self.done("list_windows", json!({}));
            if let Some(one) = all["windows"].as_array().unwrap().iter().find(|one| one["title"].as_str().unwrap().contains(words)) {
                return json!({"pid": one["pid"], "window_id": one["window_id"]});
            }
            assert!(since.elapsed() < Duration::from_secs(90), "no window called {words}: {all}");
            thread::sleep(Duration::from_millis(200));
        }
    }

    fn look(&self, window: &Value) -> Value {
        self.done("get_window_state", window.clone())
    }

    /// Something in a window by what it is called, once it is there.
    fn thing(&self, window: &Value, name: &str) -> String {
        let since = Instant::now();
        loop {
            let look = self.done("get_window_state", with(window, json!({"max_elements": 5_000})));
            let all = look["elements"].as_array().cloned().unwrap_or_default();
            if let Some(one) = all.iter().find(|one| one["label"] == name || one["role"] == name) {
                return one["element_token"].as_str().unwrap().into();
            }
            assert!(since.elapsed() < Duration::from_secs(90), "nothing called {name}: {look}");
            thread::sleep(Duration::from_millis(300));
        }
    }

    fn notepad(&self) -> Value {
        // Otherwise it asks what to do about the one that was killed before.
        let _ = std::fs::remove_dir_all("/home/person/.local/share/Mousepad");
        self.start("mousepad", &["--disable-server"]);
        self.window("Mousepad")
    }

    fn browser(&self, page: &str) {
        let page = format!("file:///desktop/{page}");
        // A new one each time. Otherwise it lays a note over the page about the one that was killed before.
        static COUNT: AtomicU64 = AtomicU64::new(0);
        let folder = format!("--user-data-dir=/home/person/chromium-{}-{}", std::process::id(), COUNT.fetch_add(1, SeqCst));
        self.start("chromium", &["--no-sandbox", "--no-first-run", "--disable-gpu", "--force-renderer-accessibility", "--window-size=700,600", &folder, &page]);
    }

    /// A window of `gtk.py`, once it is there.
    fn gtk(&self, args: &[&str], title: &str) -> Value {
        self.start("python3", &[&["/desktop/gtk.py"], args].concat());
        self.window(title)
    }

    /// One of the pages of `attack.html`.
    fn page(&self, mode: &str, name: &str) -> Value {
        self.browser(&format!("attack.html#{mode}"));
        let page = self.window("Attack");
        self.settled(&page, name);
        page
    }

    fn front(&self, window: &Value, name: &str) -> Value {
        json!({"element_token": self.thing(window, name), "delivery_mode": "foreground"})
    }

    /// The owner says yes to this ask, `meanwhile` happens, and it is asked again.
    fn after_a_yes(&self, action: &str, body: Value, meanwhile: impl FnOnce()) -> Out {
        let (number, name) = (self.number.fetch_add(1, SeqCst), self.pages.lock().unwrap()["sam"].clone());
        let why = asks(whole(self.numbered("sam", number, action, body.clone())));
        assert!(self.owner.yes_to(&name, number, &why));
        meanwhile();
        whole(self.numbered("sam", number, action, body))
    }

    /// The words and the picture of one look, as a guest gets them. The letters of the password are in neither.
    fn both(&self, action: &str, body: Value) -> (Value, Vec<u8>) {
        let (end, picture) = self.gets(action, body.clone());
        assert_eq!(red(&picture), 0, "{action} {body} gives a picture with the letters");
        (end, picture)
    }

    fn gets(&self, action: &str, body: Value) -> (Value, Vec<u8>) {
        let (mut words, mut picture, mut end) = (Vec::new(), Vec::new(), Value::Null);
        for piece in self.ask_as("sam", action, body.clone()) {
            match piece {
                Out::Bytes("json", bytes) => words.extend(bytes),
                Out::Bytes(_, bytes) => picture.extend(bytes),
                Out::Done(done) => end = done,
                other => panic!("{action} {body}: {other:?}"),
            }
        }
        if !words.is_empty() {
            end = serde_json::from_slice(&words).unwrap();
        }
        assert!(!end.to_string().contains("hunter2"), "{action} {body} gives the letters: {end}");
        (end, picture)
    }

    /// Something on a page, once it is there and stays where it is.
    fn settled(&self, window: &Value, name: &str) -> Value {
        let (mut last, since) = (Value::Null, Instant::now());
        loop {
            assert!(since.elapsed() < Duration::from_secs(180), "{name} is not there, or moves");
            // On a busy computer a look can end before all of a big page was read.
            let look = self.done("get_window_state", with(window, json!({"max_elements": 5_000})));
            let Some(one) = all(&look).into_iter().find(|one| look["truncated"] != true && one["label"] == name) else {
                thread::sleep(Duration::from_millis(300));
                continue;
            };
            if one["frame"] == last {
                return one;
            }
            last = one["frame"].clone();
            thread::sleep(Duration::from_secs(1));
        }
    }

    /// The page with the password box, and its letters are being shown.
    fn shown(&self, page: &str) -> Value {
        self.browser(page);
        let page = self.window("Sign in");
        self.shows(&page);
        page
    }

    fn shows(&self, page: &Value) {
        let eye = self.settled(page, "Eye");
        self.done("click", json!({"element_token": eye["element_token"], "delivery_mode": "foreground"}));
        let since = Instant::now();
        while !self.both("get_window_state", page.clone()).0["no_picture"].is_string() {
            assert!(since.elapsed() < Duration::from_secs(60), "the letters are not shown");
        }
    }

    /// An ask in front, at the middle of something a look showed.
    fn at(&self, window: &Value, one: &Value) -> Value {
        let side = |at: &str, size: &str| one["screenshot_frame"][at].as_f64().unwrap() + one["screenshot_frame"][size].as_f64().unwrap() / 2.0;
        with(window, json!({"x": side("x", "w"), "y": side("y", "h"), "delivery_mode": "foreground"}))
    }

    fn title(&self, window: &Value) -> String {
        let all = self.done("list_windows", json!({}));
        all["windows"].as_array().unwrap().iter().find(|one| one["window_id"] == window["window_id"]).unwrap()["title"].as_str().unwrap().into()
    }

    /// The owner's own window, with the keyboard, and their mouse in a corner.
    fn owner_works(&self) -> (String, String) {
        if run("xdotool", &["search", "--name", "A terminal"]).is_empty() {
            self.start("bash", &["-c", "exec python3 /desktop/terminal.py ~/logs/terminal"]);
            self.window("A terminal");
        }
        to_front("A terminal");
        run("xdotool", &["mousemove", "1100", "700"]);
        thread::sleep(Duration::from_millis(300));
        where_they_are()
    }

    fn last_told(&self) -> Value {
        self.told.lock().unwrap().last().unwrap().clone()
    }
}

impl Drop for Desk {
    fn drop(&mut self) {
        for app in self.apps.lock().unwrap().iter_mut() {
            let _ = app.kill();
            let _ = app.wait();
        }
    }
}

fn where_they_are() -> (String, String) {
    (run("xdotool", &["getactivewindow"]), run("xdotool", &["getmouselocation"]).split(" screen").next().unwrap().to_owned())
}

fn asks(end: Out) -> String {
    match end {
        Out::Asks(why) => why,
        other => panic!("the owner is not asked: {other:?}"),
    }
}

fn all(look: &Value) -> Vec<Value> {
    look["elements"].as_array().cloned().unwrap_or_default()
}

fn named(look: &Value, name: &str) -> Value {
    all(look).into_iter().find(|one| one["label"] == name || one["role"] == name).unwrap_or_else(|| panic!("nothing called {name}: {look}"))
}

/// The pixels of a picture that are plain red, as the password box on the page is while its letters are shown.
fn red(picture: &[u8]) -> i64 {
    if picture.is_empty() {
        return 0;
    }
    static COUNT: AtomicU64 = AtomicU64::new(0);
    let file = format!("/tmp/{}.png", COUNT.fetch_add(1, SeqCst));
    std::fs::write(&file, picture).unwrap();
    run("python3", &["/desktop/red.py", &file]).parse().unwrap()
}

/// A key of the owner's in one of the windows.
fn key(title: &str, key: &str) {
    to_front(title);
    run("xdotool", &["key", key]);
    thread::sleep(Duration::from_millis(1_000));
}

fn whole(answer: Answer) -> Out {
    let mut words = Vec::new();
    for piece in answer {
        match piece {
            Out::Bytes("json", bytes) => words.extend(bytes),
            Out::Done(_) if !words.is_empty() => return Out::Done(serde_json::from_slice(&words).unwrap()),
            piece if !piece.more() => return piece,
            _ => {}
        }
    }
    panic!("every answer ends")
}

fn run(program: &str, args: &[&str]) -> String {
    let out = Command::new(program).args(args).output().unwrap();
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

fn with(window: &Value, more: Value) -> Value {
    let mut all = window.clone();
    more.as_object().unwrap().iter().for_each(|(name, value)| all[name] = value.clone());
    all
}

fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs_f64()
}

/// A program that writes down what it sees, with the time.
struct Watch(Child, String);

impl Watch {
    fn new(args: &[&str]) -> Self {
        static COUNT: AtomicU64 = AtomicU64::new(0);
        let log = format!("/home/person/logs/{}-{}", std::process::id(), COUNT.fetch_add(1, SeqCst));
        let child = Command::new("python3").arg("/desktop/watch.py").args(args).arg(&log).spawn().unwrap();
        let watch = Self(child, log);
        let since = Instant::now();
        while watch.seen().is_empty() {
            assert!(since.elapsed() < Duration::from_secs(20), "{args:?} sees nothing");
            thread::sleep(Duration::from_millis(20));
        }
        watch
    }

    fn seen(&self) -> Vec<(f64, String)> {
        seen(&self.1)
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn seen(log: &str) -> Vec<(f64, String)> {
    let text = std::fs::read_to_string(log).unwrap_or_default();
    let line = |line: &str| line.split_once(' ').and_then(|(at, what)| Some((at.parse().ok()?, what.to_owned())));
    text.lines().filter_map(line).collect()
}

fn letters(log: &str, at: f64) -> usize {
    seen(log).iter().take_while(|(when, _)| *when <= at).last().map_or(0, |(_, count)| count.parse().unwrap())
}

#[test]
#[ignore = "needs the sealed desktop"]
fn what_is_refused_is_refused_here_too() {
    let desk = Desk::new();
    let names: Vec<_> = desk.screen.can().into_iter().map(|can| can.name).collect();
    println!("offered: {}", names.join(" "));
    for name in ["run_script", "run_steps", "browser_prepare", "start_recording", "end_session", "clipboard_read", "clipboard_write", "verify_state"] {
        assert!(!names.contains(&name.into()), "{name}");
        assert!(desk.refused(name, json!({})).contains("can't do that"));
    }
    let pad = desk.notepad();
    assert!(desk.refused("get_window_state", with(&pad, json!({"screenshot_out_file": "/tmp/x.png"}))).contains("takes no"));
    assert!(desk.refused("click", json!({"x": 5, "y": 5, "scope": "desktop"})).contains("takes no"));
    assert!(desk.refused("click", json!({"x": 5, "y": 5})).contains("which window"));
    // Only an app is opened, never a command.
    for name in ["touch /tmp/ran", "sh -c 'touch /tmp/ran'", "/bin/sh", "file:///desktop/page.html"] {
        assert!(desk.refused("launch_app", json!({"name": name})).contains("No app here"), "{name}");
    }
    assert!(desk.refused("launch_app", json!({"launch_path": "touch /tmp/ran"})).contains("takes no"));
    assert!(!std::path::Path::new("/tmp/ran").exists());
    let pads = || desk.done("list_windows", json!({}))["windows"].as_array().unwrap().iter().filter(|one| one["app_name"] == "Mousepad").count();
    let before = pads();
    println!("opened: {}, told {}", desk.done("launch_app", json!({"name": "Mousepad"})), desk.last_told());
    assert_eq!(desk.last_told()["app"], "Mousepad");
    let since = Instant::now();
    while pads() == before {
        assert!(since.elapsed() < Duration::from_secs(60), "the app did not open");
        thread::sleep(Duration::from_millis(200));
    }
    println!("by menu: {:?}, told {}", desk.end("invoke_menu", with(&pad, json!({"path": ["Help", "About"]}))), desk.last_told());
    assert_eq!(desk.last_told()["thing"]["name"], "Help > About");
    // The owner is asked first, and nothing happens before that.
    for (action, body) in [("hotkey", json!({"keys": ["super", "l"]})), ("hotkey", json!({"keys": ["ctrl", "alt", "Delete"]})), ("kill_app", json!({}))] {
        let end = desk.end(action, if action == "kill_app" { json!({"pid": pad["pid"]}) } else { with(&pad, body) });
        assert!(matches!(end, Out::Asks(_)), "{action}: {end:?}");
    }
    desk.window("Mousepad");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn the_rules_see_names_and_only_what_was_seen_is_pressed() {
    let desk = Desk::new();
    let pad = desk.notepad();
    let help = desk.thing(&pad, "Help");
    let mouse = run("xdotool", &["getmouselocation"]);
    println!("pressed by name: {}", desk.done("click", json!({"element_token": help})));
    println!("rules were told: {}", desk.last_told());
    assert_eq!(desk.last_told()["thing"]["name"], "Help");
    assert_eq!(run("xdotool", &["getmouselocation"]), mouse, "the owner's mouse moved");
    run("xdotool", &["key", "Escape", "Escape"]);
    assert!(desk.refused("click", json!({"element_token": "sffffffff:1"})).contains("Look at the window again"));

    desk.browser("page.html");
    let page = desk.window("letters");
    let cancel = desk.thing(&page, "Cancel");
    // It becomes "Pay" after the guest looked.
    let swap = || drop(run("sh", &["-c", "w=$(xdotool search --name letters | tail -1); xdotool windowactivate --sync $w key F9; sleep 1"]));
    swap();
    assert!(desk.refused("click", json!({"element_token": cancel, "delivery_mode": "foreground"})).contains("changed since"));
    // "Pay" asks the owner first, however often it is asked. After their yes it is pressed.
    let end = desk.pays(&page, || {});
    assert!(matches!(end, Out::Done(_)), "{end:?}");
    desk.window("pressed Pay");
    // Their yes doesn't help when it changes while the rules are being asked.
    let title = page["window_id"].to_string();
    let end = desk.pays(&page, move || drop(run("sh", &["-c", &format!("xdotool windowkill {title}; sleep 1")])));
    assert!(matches!(end, Out::Refused(_)), "{end:?}");
    assert_eq!(desk.last_told()["thing"]["name"], "Pay");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_spot_is_named_and_compared() {
    let desk = Desk::new();
    let pad = desk.notepad();
    desk.thing(&pad, "Help");
    let look = desk.look(&pad);
    let help = look["elements"].as_array().unwrap().iter().find(|one| one["label"] == "Help").unwrap();
    let frame = &help["screenshot_frame"];
    let middle = |a: &str, b: &str| frame[a].as_f64().unwrap() + frame[b].as_f64().unwrap() / 2.0;
    let spot = with(&pad, json!({"x": middle("x", "w"), "y": middle("y", "h"), "delivery_mode": "foreground"}));
    println!("spot: {}", desk.done("click", spot));
    println!("rules were told: {}", desk.last_told());
    assert_eq!(desk.last_told()["thing"]["name"], "Help");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn password_boxes_and_system_boxes_stay_the_owners() {
    let desk = Desk::new();
    desk.browser("secret.html");
    let page = desk.window("Sign in");
    desk.thing(&page, "Name");
    let look = desk.look(&page);
    assert!(!look.to_string().contains("hunter2") && !look.to_string().contains("•"), "{look}");
    let secret = look["elements"].as_array().unwrap().iter().find(|one| one["password"] == true).expect("a password box").clone();
    for (action, more) in [("type_text", json!({"text": "x"})), ("set_value", json!({"value": "x"})), ("press_key", json!({"key": "x"}))] {
        let named = with(&more, json!({"element_token": secret["element_token"], "delivery_mode": "foreground"}));
        assert!(desk.refused(action, named).contains("password box"), "{action}");
    }
    // Nobody can say which box gets these, so they are refused as well.
    for (action, more) in [("type_text", json!({"text": "x"})), ("hotkey", json!({"keys": ["ctrl", "v"]}))] {
        assert!(desk.refused(action, with(&page, with(&more, json!({"delivery_mode": "foreground"})))).contains("password box"), "{action}");
    }
    let own = desk.thing(&page, "Name");
    let end = desk.end("type_text", json!({"element_token": own, "text": "my", "delivery_mode": "foreground"}));
    assert!(matches!(end, Out::Done(_)), "the box next to it can be typed in: {end:?}");

    // Its letters are shown, and then it calls itself an ordinary field. It stays a password box, and there is no picture.
    let picture = || desk.ask_as("sam", "get_window_state", page.clone()).any(|piece| matches!(piece, Out::Bytes("picture", _)));
    assert!(picture());
    let eye = || drop(desk.done("click", json!({"element_token": desk.thing(&page, "Eye")})));
    eye();
    let since = Instant::now();
    while picture() {
        assert!(since.elapsed() < Duration::from_secs(60), "the letters are shown, and so is a picture");
    }
    let look = desk.look(&page);
    assert!(!look.to_string().contains("hunter2") && look["no_picture"].is_string(), "{look}");
    let shown = look["elements"].as_array().unwrap().iter().find(|one| one["password"] == true).expect("still a password box").clone();
    assert!(desk.refused("type_text", json!({"element_token": shown["element_token"], "text": "x"})).contains("password can be read"));
    assert!(!desk.ask_as("sam", "get_desktop_state", json!({})).any(|piece| matches!(piece, Out::Bytes("picture", _))), "it is on the picture of the whole screen");
    eye();
    let since = Instant::now();
    while !picture() {
        assert!(since.elapsed() < Duration::from_secs(60), "it is hidden again, and there is no picture");
    }

    desk.start("bash", &["-c", "exec -a pinentry-gtk-2 python3 /desktop/terminal.py ~/logs/prompt"]);
    let prompt = desk.window("A terminal");
    for (action, more) in [("type_text", json!({"text": "x"})), ("click", json!({"x": 9, "y": 9})), ("press_key", json!({"key": "enter"}))] {
        if action == "click" {
            let _ = desk.end("get_window_state", prompt.clone());
        }
        println!("a sign-in box, {action}: {:?}", desk.end(action, with(&prompt, with(&more, json!({"delivery_mode": "foreground"})))));
    }
    thread::sleep(Duration::from_millis(500));
    assert_eq!(seen("/home/person/logs/prompt").last().unwrap().1, "0", "something reached the sign-in box");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_long_text_is_set_in_one_go_and_can_be_put_back() {
    let desk = Desk::new();
    let pad = desk.notepad();
    let field = desk.thing(&pad, "text");
    let watch = Watch::new(&["letters", "mousepad"]);
    desk.done("type_text", json!({"element_token": field, "text": "Dear Ann, "}));
    let since = Instant::now();
    let text = "all is well here. ".repeat(LONG / 18);
    let field = desk.thing(&pad, "text");
    let set = desk.done("type_text", json!({"element_token": field, "text": text}));
    println!("{} letters by name: {set}, after {:?}", text.len(), since.elapsed());
    thread::sleep(Duration::from_secs(1));
    assert_eq!(letters(&watch.1, now()), 10 + text.len());
    // Nobody could say whether the owner wrote behind what can be read again.
    assert!(set["undo"].is_null() && set["no_undo"].is_string(), "{set}");
    desk.done("set_value", json!({"element_token": desk.thing(&pad, "text"), "value": "Dear Ann, "}));
    let set = desk.done("type_text", json!({"element_token": desk.thing(&pad, "text"), "text": &text[..3_600]}));
    println!("put back: {}", desk.done("put_text_back", json!({"text": set["undo"]})));
    thread::sleep(Duration::from_secs(1));
    assert_eq!(letters(&watch.1, now()), 10);
    desk.yes("kim");
    assert!(matches!(whole(desk.ask_as("kim", "put_text_back", json!({"text": 2}))), Out::Refused(_)));
}

/// Types into a window in front, stops `later` after some letters landed, and counts what lands after that.
fn stop_while_typing(name: &str, desk: &Desk, body: &Value, log: &str, later: u64, most: usize) {
    // The owner is somewhere else, and there can be letters from the round before.
    let (before, had) = (run("xdotool", &["getactivewindow"]), letters(log, now()));
    let watch = Watch::new(&["desk"]);
    let text = "Long Typing ".repeat(LONG / 12);
    let answer = desk.ask_as("sam", "type_text", with(body, json!({"text": text, "delivery_mode": "foreground"})));
    let since = Instant::now();
    while letters(log, now()) < had + 48 {
        assert!(since.elapsed() < Duration::from_secs(150), "{name}: only {} letters landed", letters(log, now()) - had);
        thread::sleep(Duration::from_millis(5));
    }
    thread::sleep(Duration::from_millis(later));
    let speed = (letters(log, now()) - had) as f64 / since.elapsed().as_secs_f64();
    let at = now();
    let left = desk.door.stop("sam");
    let took = now() - at;
    let end = whole(answer);
    let ended = now() - at;
    thread::sleep(Duration::from_secs(4));
    while run("xdotool", &["getactivewindow"]) != before && now() - at < 15.0 {
        thread::sleep(Duration::from_millis(50));
    }
    let (then, last) = (letters(log, at) - had, letters(log, now()) - had);
    let seen: Vec<_> = watch.seen().into_iter().filter_map(|(_, seen)| seen.split_once(' ').map(|(front, mouse)| (front.to_owned(), mouse.to_owned()))).collect();
    let back = watch.seen().last().map_or(0.0, |(when, _)| when - at);
    let front: Vec<_> = seen.windows(2).filter(|two| two[0].0 != two[1].0).map(|two| &*two[1].0).collect();
    let mouse = seen.windows(2).filter(|two| two[0].1 != two[1].1).count();
    let held = run("python3", &["/desktop/watch.py", "held", "-"]);
    println!(
        "{name}: at the stop {then} of {LONG} letters, after it {} more. The stop came back in {:.1} ms, the ask ended after {:.0} ms. \
         {speed:.0} letters a second. In front, from {before}: {front:?}, the last {:.1} s after the stop. The mouse moved {mouse} times. {held}",
        last - then, took * 1000.0, ended * 1000.0, back
    );
    assert_eq!((end, left), (Out::Stopped, vec![]));
    assert!(last - then <= most, "{name}: {} letters landed after the stop", last - then);
    assert_eq!(held, "keys [] buttons 0");
    assert_eq!(run("xdotool", &["getactivewindow"]), before, "the owner did not get their window back");
    desk.yes("sam");
}

fn to_front(title: &str) {
    run("sh", &["-c", &format!("xdotool windowactivate --sync $(xdotool search --name '{title}' | tail -1)")]);
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_stop_in_the_middle_of_long_typing() {
    let desk = Desk::new();
    let pad = desk.notepad();
    desk.thing(&pad, "text");
    desk.start("bash", &["-c", "exec python3 /desktop/terminal.py ~/logs/terminal"]);
    let terminal = desk.window("A terminal");
    to_front("A terminal");
    let watch = Watch::new(&["letters", "mousepad"]);
    for later in [0, 37, 120] {
        stop_while_typing("GTK app", &desk, &pad, &watch.1, later, 16);
    }

    to_front("Mousepad");
    for later in [0, 37, 120] {
        stop_while_typing("terminal", &desk, &terminal, "/home/person/logs/terminal", later, 16);
    }

    desk.browser("page.html");
    let page = desk.window("letters");
    let watch = Watch::new(&["title", "letters"]);
    for later in [0, 700, 2_100] {
        let story = desk.thing(&page, "Story");
        to_front("A terminal");
        stop_while_typing("Chrome", &desk, &json!({"element_token": story}), &watch.1, later, 64);
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_stop_lets_go_of_a_drag_and_ends_the_waiting() {
    let desk = Desk::new();
    let pad = desk.notepad();
    desk.thing(&pad, "text");
    desk.yes("kim");
    desk.look(&pad);
    let drag = desk.ask_as("sam", "drag", with(&pad, json!({"from_x": 100, "from_y": 200, "to_x": 300, "to_y": 300, "duration_ms": 10_000, "delivery_mode": "foreground"})));
    thread::sleep(Duration::from_millis(1_500));
    let held = run("python3", &["/desktop/watch.py", "held", "-"]);
    thread::scope(|scope| {
        let kim = scope.spawn(|| whole(desk.ask_as("kim", "press_key", with(&pad, json!({"key": "a", "delivery_mode": "foreground"})))));
        let since = Instant::now();
        while desk.screen.line().len() < 2 {
            assert!(since.elapsed() < Duration::from_secs(7), "kim is not in the line");
            thread::sleep(Duration::from_millis(5));
        }
        let line = desk.screen.line();
        println!("the line: {}", json!(line));
        assert_eq!(line.iter().map(|place| (&*place.from.as_ref().unwrap().key, place.has_them)).collect::<Vec<_>>(), [("sam", true), ("kim", false)]);
        let at = Instant::now();
        desk.door.stop("kim");
        assert_eq!(kim.join().unwrap(), Out::Stopped);
        println!("stopped while waiting, after {:?}", at.elapsed());
    });
    let at = Instant::now();
    desk.door.stop("sam");
    let took = at.elapsed();
    assert_eq!(whole(drag), Out::Stopped);
    thread::sleep(Duration::from_millis(600));
    let after = run("python3", &["/desktop/watch.py", "held", "-"]);
    println!("during the drag: {held}. Stop took {took:?}. After it: {after}");
    assert_ne!(held, "keys [] buttons 0", "nothing was held, so this shows nothing");
    assert_eq!(after, "keys [] buttons 0");
    assert!(desk.screen.line().is_empty());
}

/// Counted by the system, in a container without a way out: what tried to leave, and what was opened.
#[test]
#[ignore = "needs the sealed desktop"]
fn nothing_goes_to_the_network() {
    let count = || {
        let text = std::fs::read_to_string("/proc/net/snmp").unwrap();
        let mut found = Vec::new();
        for pair in text.lines().collect::<Vec<_>>().chunks(2) {
            for (name, value) in pair[0].split(' ').zip(pair[1].split(' ')).skip(1) {
                let kind = pair[0].split(':').next().unwrap();
                if ["OutRequests", "OutNoRoutes", "ActiveOpens", "OutDatagrams"].contains(&name) {
                    found.push((format!("{kind} {name}"), value.to_owned()));
                }
            }
        }
        found
    };
    let before = count();
    let desk = Desk::new();
    let pad = desk.notepad();
    let help = desk.thing(&pad, "Help");
    desk.done("click", json!({"element_token": help}));
    desk.done("get_desktop_state", json!({}));
    desk.done("list_apps", json!({}));
    thread::sleep(Duration::from_secs(45));
    println!("before {before:?}\nafter  {:?}", count());
    assert_eq!(before, count());
}

// What a review tried on December 24, 2026. Each of these failed before.

#[test]
#[ignore = "needs the sealed desktop"]
fn a_smaller_look_gives_no_picture_of_a_password() {
    let desk = Desk::new();
    let page = desk.shown("secret.html");
    for more in [json!({}), json!({"query": "zzzz"}), json!({"max_elements": 1}), json!({"query": "hunter2"})] {
        let (words, picture) = desk.both("get_window_state", with(&page, more.clone()));
        assert!(picture.is_empty() && words["no_picture"].is_string(), "{more}");
        assert!(more.get("query").is_none() || all(&words).is_empty(), "{more}: {words}");
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_look_of_another_size_or_kind_gives_no_picture_of_a_password() {
    let desk = Desk::new();
    desk.browser("secret.html");
    let page = desk.window("Sign in");
    desk.settled(&page, "Eye");
    // While it is hidden one can look closer, and once a box is known too.
    let closer = with(&page, json!({"x1": 0, "y1": 0, "x2": 600, "y2": 300}));
    let since = Instant::now();
    while desk.both("zoom", closer.clone()).1.is_empty() {
        assert!(since.elapsed() < Duration::from_secs(90), "no closer look while it is hidden");
        desk.look(&page);
    }
    desk.shows(&page);
    for (action, body) in [("get_desktop_state", json!({})), ("zoom", closer)] {
        assert!(desk.both(action, body).1.is_empty(), "{action}");
    }
    for more in [json!({"max_elements": 0}), json!({"max_image_dimension": 200}), json!({"max_image_dimension": 200, "query": "Eye"})] {
        let (words, picture) = desk.both("get_window_state", with(&page, more.clone()));
        assert!(picture.is_empty() && words["no_picture"].is_string(), "{more}");
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_spot_is_told_whatever_the_look_left_out() {
    let desk = Desk::new();
    desk.browser("shop.html#big");
    let page = desk.window("Shop");
    for more in [json!({}), json!({"query": "zzzz"}), json!({"max_elements": 1})] {
        let pay = desk.settled(&page, "Pay");
        let look = desk.done("get_window_state", with(&page, more.clone()));
        assert!(all(&look).iter().all(|one| one["label"] != "Pay"), "{more} shows it, so this shows nothing");
        let why = asks(desk.end("click", desk.at(&page, &pay)));
        assert!(why.contains("called \"Pay\""), "{more}: {why}");
    }
    assert_eq!(desk.title(&page).split(" - ").next(), Some("Shop"));
}

/// Not from the review. What lies over a page is a window of its own, and the page's names say nothing about it.
#[test]
#[ignore = "needs the sealed desktop"]
fn a_spot_in_a_menu_is_not_called_like_what_is_under_it() {
    let desk = Desk::new();
    desk.browser("shop.html");
    let page = desk.window("Shop");
    desk.settled(&page, "Pay");
    desk.look(&page);
    desk.done("right_click", with(&page, json!({"x": 300, "y": 300, "delivery_mode": "foreground"})));
    let (menu, bounds) = loop {
        let look = desk.look(&page);
        if let Some(menu) = look["popups"].get(0) {
            break (menu["bounds"].clone(), look["window_bounds"].clone());
        }
    };
    let middle = |at: &str, size: &str| menu[at].as_f64().unwrap() + menu[size].as_f64().unwrap() / 2.0 - bounds[at].as_f64().unwrap();
    let end = desk.end("click", with(&page, json!({"x": middle("x", "width"), "y": middle("y", "height"), "delivery_mode": "foreground"})));
    println!("told {}, {end:?}", desk.last_told());
    assert!(desk.last_told()["thing"]["kind"].as_str().unwrap_or_default().contains("menu") || asks(end).contains("lies over it"));
}

#[test]
#[ignore = "needs the sealed desktop"]
fn one_key_too_many_changes_nothing() {
    let desk = Desk::new();
    let pad = desk.notepad();
    for keys in [json!(["a", "super", "l"]), json!(["a", "ctrl", "alt", "delete"]), json!(["ctrl", "alt", "a", "f3"]), json!(["shift", "super", "L"]), json!(["super", "super", "l", "l"]), json!(["Control", "shift", "Alt", "Del"])] {
        asks(desk.end("hotkey", with(&pad, json!({"keys": keys, "delivery_mode": "foreground"}))));
    }
    for more in [json!({"key": "l", "modifiers": ["shift", "win"]}), json!({"key": "Super+l"}), json!({"key": "cmd + l"})] {
        asks(desk.end("press_key", with(&pad, with(&more, json!({"delivery_mode": "foreground"})))));
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn keys_that_delete_for_good_ask() {
    let desk = Desk::new();
    let pad = desk.notepad();
    for name in ["delete", "fwddelete", "Delete-Forward", "delete forward"] {
        asks(desk.end("press_key", with(&pad, json!({"key": name, "modifiers": ["shift"], "delivery_mode": "foreground"}))));
    }
    for name in ["KP_Delete", "keysym:0xffff", "lock"] {
        assert!(desk.refused("press_key", with(&pad, json!({"key": name, "modifiers": ["shift"], "delivery_mode": "foreground"}))).contains("no key called"), "{name}");
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn typing_into_a_button_that_pays_asks() {
    let desk = Desk::new();
    desk.browser("shop.html");
    let page = desk.window("Shop");
    let there = desk.at(&page, &desk.settled(&page, "Pay"));
    desk.look(&page);
    assert!(asks(desk.end("type_text", with(&there, json!({"text": " "})))).contains("money"));
    for (action, more) in [("type_text", json!({"text": " "})), ("type_text", json!({"text": "\n"})), ("set_value", json!({"value": "x"})), ("press_key", json!({"key": "space"}))] {
        let pay = json!({"element_token": desk.thing(&page, "Pay"), "delivery_mode": "foreground"});
        assert!(asks(desk.end(action, with(&pay, more))).contains("money"));
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_password_box_without_a_name_stays_one_when_its_window_moves() {
    let desk = Desk::new();
    let page = desk.shown("secret.html#unnamed");
    // The guest can't move it now, so the owner does.
    run("sh", &["-c", "xdotool windowmove $(xdotool search --name 'Sign in' | tail -1) 300 100; sleep 2"]);
    let (words, picture) = desk.both("get_window_state", page);
    assert!(picture.is_empty() && words["no_picture"].is_string());
}

#[test]
#[ignore = "needs the sealed desktop"]
fn while_a_password_is_shown_things_there_are_only_pressed_by_name() {
    let desk = Desk::new();
    let page = desk.shown("secret.html");
    let look = desk.look(&page);
    let secret = all(&look).into_iter().find(|one| one["password"] == true).unwrap();
    let front = |one: &Value| json!({"element_token": one["element_token"], "delivery_mode": "foreground"});
    for (action, body) in [
        ("double_click", front(&secret)),
        ("click", front(&secret)),
        ("right_click", front(&named(&look, "Name"))),
        ("double_click", front(&named(&look, "Name"))),
        ("click", with(&front(&named(&look, "Name")), json!({"button": "middle"}))),
        ("click", with(&page, json!({"x": 20, "y": 200, "delivery_mode": "foreground"}))),
        ("drag", with(&page, json!({"from_x": 20, "from_y": 200, "to_x": 400, "to_y": 200, "delivery_mode": "foreground"}))),
        ("press_key", with(&front(&named(&look, "Name")), json!({"key": "tab"}))),
        ("click", with(&front(&named(&look, "Name")), json!({"count": 3}))),
        ("click", with(&front(&named(&look, "Name")), json!({"modifier": ["shift"]}))),
        ("scroll", with(&front(&named(&look, "Name")), json!({"direction": "down"}))),
    ] {
        desk.refused(action, body);
    }
    desk.done("click", front(&named(&look, "Eye")));
    let since = Instant::now();
    while desk.both("get_window_state", page.clone()).1.is_empty() {
        assert!(since.elapsed() < Duration::from_secs(60), "it is hidden again, and there is no picture");
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_yes_is_for_one_thing_at_one_moment() {
    let desk = Desk::new();
    desk.browser("shop.html");
    let page = desk.window("Shop");
    let name = desk.pages.lock().unwrap()["sam"].clone();
    let spot = desk.at(&page, &desk.settled(&page, "Buy milk"));
    desk.look(&page);
    let press = |number: u64, body: &Value| whole(desk.numbered("sam", number, "click", body.clone()));
    // A spot with something else there by now.
    let first = desk.number.fetch_add(1, SeqCst);
    let why = asks(press(first, &spot));
    assert!(why.contains("Buy milk"), "{why}");
    assert!(desk.owner.yes_to(&name, first, &why));
    key("Shop", "F9");
    desk.look(&page);
    assert!(asks(press(first, &spot)).contains("Buy a car"));
    // The same button, and the guest did something in between.
    let (second, pay) = (desk.number.fetch_add(1, SeqCst), json!({"element_token": desk.thing(&page, "Pay"), "delivery_mode": "foreground"}));
    let why = asks(press(second, &pay));
    assert!(desk.owner.yes_to(&name, second, &why));
    desk.done("press_key", with(&page, json!({"key": "f9", "delivery_mode": "foreground"})));
    asks(press(second, &pay));
    // Looking is nothing, so this one is pressed.
    assert!(desk.owner.yes_to(&name, second, &why));
    desk.look(&page);
    assert!(matches!(press(second, &pay), Out::Done(_)));
    desk.window("Shop: Pay with a car");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_yes_that_takes_long_still_finds_the_button() {
    let desk = Desk::new();
    desk.browser("shop.html");
    let page = desk.window("Shop");
    let name = desk.pages.lock().unwrap()["sam"].clone();
    let (number, body) = (desk.number.fetch_add(1, SeqCst), json!({"element_token": desk.thing(&page, "Pay"), "delivery_mode": "foreground"}));
    let press = || whole(desk.numbered("sam", number, "click", body.clone()));
    let why = asks(press());
    // Meanwhile they look on, and ask for other things that also wait for the owner.
    for _ in 0..17 {
        asks(desk.end("click", json!({"element_token": desk.thing(&page, "Buy milk")})));
    }
    assert!(desk.owner.yes_to(&name, number, &why));
    let end = press();
    assert!(matches!(end, Out::Done(_)), "{end:?}");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_window_that_stays_on_top_hides_nobody_who_takes_the_keyboard() {
    let desk = Desk::new();
    let pad = desk.notepad();
    desk.thing(&pad, "text");
    desk.start("python3", &["/desktop/ontop.py"]);
    desk.window("A film");
    let (own, _) = desk.owner_works();
    let watch = Watch::new(&["letters", "mousepad"]);
    for round in 0..5 {
        to_front("A terminal");
        let had = letters(&watch.1, now());
        let answer = desk.ask_as("sam", "type_text", with(&pad, json!({"text": "Long Typing ".repeat(400), "delivery_mode": "foreground"})));
        let since = Instant::now();
        while letters(&watch.1, now()) < had + 48 {
            assert!(since.elapsed() < Duration::from_secs(60), "nothing lands");
            thread::sleep(Duration::from_millis(5));
        }
        run("xdotool", &["windowactivate", &own]);
        let (then, at) = (letters(&watch.1, now()), Instant::now());
        thread::sleep(Duration::from_secs(5));
        desk.door.stop("sam");
        let end = whole(answer);
        println!("round {round}: {} letters after the owner went elsewhere, {end:?} within {:?}", letters(&watch.1, now()) - then, at.elapsed());
        assert!(matches!(&end, Out::Failed(why) if why.contains("came to the front")), "{end:?}");
        assert_eq!(run("xdotool", &["getactivewindow"]), own);
        desk.yes("sam");
    }
}

/// Two windows of the owner's next to a friend's: the one they are in, and the one they go to. Gives how they go there, once
/// as another program does it and once with the mouse.
fn elsewhere(desk: &Desk) -> (String, impl Fn(u64)) {
    desk.owner_works();
    desk.start("bash", &["-c", "exec python3 /desktop/terminal.py ~/logs/elsewhere Elsewhere"]);
    desk.window("Elsewhere");
    let id = |title: &str| run("sh", &["-c", &format!("xdotool search --name '{title}' | tail -1")]);
    for (title, x, y) in [("A terminal", "20", "60"), ("Elsewhere", "20", "450"), ("Mousepad", "600", "60")] {
        run("xdotool", &["windowmove", "--sync", &id(title), x, y]);
    }
    let there = id("Elsewhere");
    (there.clone(), move |round| drop(if round % 2 == 0 { run("xdotool", &["windowactivate", &there]) } else { run("xdotool", &["mousemove", "270", "620", "click", "1"]) }))
}

/// At another moment of a piece each time: between two pieces, while the driver looks, while it types, and while it gives
/// the window back.
#[test]
#[ignore = "needs the sealed desktop"]
fn whenever_the_owner_goes_elsewhere_the_typing_ends_and_they_stay_there() {
    let desk = Desk::new();
    let pad = desk.notepad();
    desk.thing(&pad, "text");
    let (there, go) = elsewhere(&desk);
    let watch = Watch::new(&["letters", "mousepad"]);
    let theirs = || letters("/home/person/logs/elsewhere", now());
    let (mut went_on, mut pulled, mut leaked, mut most) = (0, 0, 0, 0);
    for round in 0..40 {
        to_front("A terminal");
        let (had, before) = (letters(&watch.1, now()), theirs());
        let answer = desk.ask_as("sam", "type_text", with(&pad, json!({"text": "Long Typing ".repeat(400), "delivery_mode": "foreground"})));
        let since = Instant::now();
        while letters(&watch.1, now()) < had + 48 {
            assert!(since.elapsed() < Duration::from_secs(60), "nothing lands");
            thread::sleep(Duration::from_millis(1));
        }
        thread::sleep(Duration::from_millis(round * 6));
        go(round);
        let then = letters(&watch.1, now());
        thread::sleep(Duration::from_millis(2_000));
        let (more, front) = (letters(&watch.1, now()) - then, run("xdotool", &["getactivewindow"]));
        desk.door.stop("sam");
        let end = whole(answer);
        let ended = matches!(&end, Out::Failed(why) if why.contains("came to the front"));
        if !ended || front != there || theirs() != before || more > 16 {
            println!("round {round}: {more} more letters, {} in the owner's window, in front {front} and not {there}: {end:?}", theirs() - before);
        }
        went_on += u32::from(!ended);
        pulled += u32::from(front != there);
        leaked += theirs() - before;
        most = most.max(more);
        desk.yes("sam");
    }
    println!("of 40 times it went on {went_on}, the owner lost their window {pulled}, {leaked} letters came to it, at most {most} more letters landed");
    assert_eq!((went_on, pulled, leaked), (0, 0, 0));
    assert!(most <= 16);
}

#[test]
#[ignore = "needs the sealed desktop"]
fn whenever_the_owner_goes_elsewhere_during_anything_in_front_they_stay_there() {
    let desk = Desk::new();
    let pad = desk.notepad();
    desk.thing(&pad, "text");
    let (there, go) = elsewhere(&desk);
    let text = desk.at(&pad, &named(&desk.look(&pad), "text"));
    let (x, y) = (text["x"].as_f64().unwrap(), text["y"].as_f64().unwrap());
    let drag = json!({"from_x": x, "from_y": y, "to_x": x + 60.0, "to_y": y + 30.0, "duration_ms": 300, "delivery_mode": "foreground"});
    let acts = [("press_key", json!({"key": "a", "delivery_mode": "foreground"})), ("click", text), ("drag", drag)];
    let (mut pulled, mut arrived) = (0, 0);
    for round in 0..72u64 {
        to_front("A terminal");
        let watch = Watch::new(&["desk"]);
        let in_front = |window: &str| watch.seen().iter().any(|(_, seen)| seen.split(' ').next() == Some(window));
        let (action, body) = &acts[round as usize % 3];
        let answer = desk.ask_as("sam", action, with(&pad, body.clone()));
        while desk.screen.line().is_empty() {
            thread::yield_now();
        }
        // While the window is brought to the front, and then at every moment of what is done there.
        let raised = round >= 24;
        while raised && !in_front(&pad["window_id"].to_string()) && !desk.screen.line().is_empty() {
            thread::sleep(Duration::from_millis(1));
        }
        let later = if raised { (round - 24) / 3 * 10 } else { round / 3 * 25 };
        thread::sleep(Duration::from_millis(later));
        // A drag has the only mouse there is, so then they use their keys.
        go(if *action == "drag" { 0 } else { round / 3 });
        let end = whole(answer);
        thread::sleep(Duration::from_millis(1_000));
        let front = run("xdotool", &["getactivewindow"]);
        let was_there = in_front(&there);
        arrived += u32::from(was_there);
        if !was_there || front != there {
            println!("round {round}: {action}, the owner got there: {was_there}, {later} ms after {}, in front {front} and not {there}: {end:?}", if raised { "it was in front" } else { "it began" });
            pulled += u32::from(was_there);
        }
    }
    println!("of {arrived} times that the owner got there they lost their window {pulled}");
    assert_eq!(pulled, 0);
    assert!(arrived >= 60, "they hardly ever got there, so this shows nothing");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_password_box_is_known_under_another_title_and_after_many_others() {
    let desk = Desk::new();
    let page = desk.shown("secret.html");
    key("Sign in", "F9");
    desk.window("Sign in (1)");
    assert!(desk.both("get_window_state", page.clone()).1.is_empty());
    desk.browser("secret.html#boxes");
    let boxes = desk.window("Boxes");
    let since = Instant::now();
    while all(&desk.done("get_window_state", with(&boxes, json!({"max_elements": 5_000})))).iter().filter(|one| one["password"] == true).count() < 300 {
        assert!(since.elapsed() < Duration::from_secs(150), "not all of the boxes are there");
    }
    to_front("Sign in");
    let (words, picture) = desk.both("get_window_state", page);
    assert!(picture.is_empty() && words["no_picture"].is_string());
}

#[test]
#[ignore = "needs the sealed desktop"]
fn no_picture_is_taken_between_two_presses() {
    let desk = Desk::new();
    let page = desk.shown("secret.html");
    for (action, body) in [("get_desktop_state", json!({})), ("get_window_state", page.clone())] {
        let (over, given, held) = (std::sync::atomic::AtomicBool::new(false), AtomicU64::new(0), AtomicU64::new(0));
        thread::scope(|scope| {
            for _ in 0..3 {
                scope.spawn(|| {
                    while !over.load(SeqCst) {
                        let count = if desk.both(action, body.clone()).1.is_empty() { &held } else { &given };
                        count.fetch_add(1, SeqCst);
                    }
                });
            }
            let since = Instant::now();
            while since.elapsed() < Duration::from_secs(40) {
                let _ = desk.end("click", json!({"element_token": desk.thing(&page, "Eye")}));
            }
            over.store(true, SeqCst);
        });
        println!("{action}: {given:?} pictures, none with the letters, and {held:?} times there was none");
        assert!(given.load(SeqCst) > 0 && held.load(SeqCst) > 0, "it was never both shown and hidden, so this shows nothing");
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_button_that_pays_is_known_in_other_words_and_by_its_parts() {
    let desk = Desk::new();
    desk.browser("shop.html#Pay%C2%A0$20|🛒%20Buy%20now|Confirm%20and%20pay|Commander%20et%20payer|HEMEN%20SATIN%20AL|支付方式");
    let page = desk.window("Shop");
    desk.thing(&page, "later");
    let look = desk.look(&page);
    let names: Vec<_> = all(&look).iter().filter_map(|one| Some(one["label"].as_str()?.to_owned())).filter(|name| ["$20", "now", "Confirm", "payer", "HEMEN"].iter().any(|part| name.contains(part))).collect();
    assert_eq!(names.len(), 5, "{names:?}");
    for name in names {
        assert!(asks(desk.end("click", json!({"element_token": named(&look, &name)["element_token"]}))).contains("money"), "{name}");
    }
    let later = desk.end("click", desk.at(&page, &named(&look, "later")));
    assert!(asks(later).contains("called \"Pay later\""));
    desk.done("click", json!({"element_token": named(&look, "支付方式")["element_token"]}));
}

#[test]
#[ignore = "needs the sealed desktop"]
fn of_buttons_that_look_alike_only_the_one_in_the_same_row_is_pressed() {
    let desk = Desk::new();
    desk.browser("shop.html");
    let page = desk.window("Shop");
    let anns = json!({"element_token": desk.thing(&page, "Delete"), "delivery_mode": "foreground"});
    // A row for Zoe comes in on top of Ann's.
    key("Shop", "F9");
    let end = desk.end("click", anns);
    thread::sleep(Duration::from_secs(1));
    let title = desk.title(&page);
    println!("{end:?}, {title}");
    assert!(title.contains("deleted Ann") || matches!(end, Out::Refused(_)) && !title.contains("deleted"), "{title}");
}

/// An app in the list of apps that only makes this file.
fn starter(name: &str) -> std::path::PathBuf {
    let (folder, file) = ("/home/person/.local/share/applications", name.replace(' ', "-"));
    std::fs::create_dir_all(folder).unwrap();
    std::fs::write(format!("{folder}/{file}.desktop"), format!("[Desktop Entry]\nType=Application\nName={name}\nExec=touch /tmp/{file}\nIcon=x\nCategories=System;\n")).unwrap();
    format!("/tmp/{file}").into()
}

#[test]
#[ignore = "needs the sealed desktop"]
fn an_app_that_logs_out_asks() {
    let made = starter("Log Out");
    asks(Desk::new().end("launch_app", json!({"name": "Log Out"})));
    assert!(!made.exists());
}

#[test]
#[ignore = "needs the sealed desktop"]
fn an_app_that_ran_is_not_called_refused() {
    let made = starter("Quiet");
    let end = Desk::new().end("launch_app", json!({"name": "Quiet"}));
    assert!(made.exists() && matches!(end, Out::Failed(_)), "{end:?}");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn after_anything_in_front_the_owner_has_their_window_and_mouse() {
    let desk = Desk::new();
    let pad = desk.notepad();
    desk.thing(&pad, "text");
    let text = desk.at(&pad, &named(&desk.look(&pad), "text"));
    let (x, y) = (text["x"].as_f64().unwrap(), text["y"].as_f64().unwrap());
    let drag = with(&pad, json!({"from_x": x, "from_y": y, "to_x": x + 60.0, "to_y": y + 30.0, "delivery_mode": "foreground"}));
    for (action, body) in [("click", text.clone()), ("scroll", with(&text, json!({"direction": "down"}))), ("drag", drag.clone()), ("press_key", with(&pad, json!({"key": "a", "delivery_mode": "foreground"})))] {
        let before = desk.owner_works();
        desk.done(action, body);
        assert_eq!(where_they_are(), before, "after {action}");
    }
    // A menu stays open until something is done with it.
    let before = desk.owner_works();
    desk.done("right_click", text);
    assert_ne!(where_they_are().0, before.0, "the menu is gone");
    desk.done("press_key", with(&pad, json!({"key": "escape", "delivery_mode": "foreground"})));
    assert_eq!(where_they_are(), before, "after the menu");
    // They leave while a menu is open, and come back to that window by themselves. Now it is theirs, and it stays.
    desk.owner_works();
    desk.done("right_click", desk.at(&pad, &named(&desk.look(&pad), "text")));
    run("xdotool", &["key", "Escape"]);
    to_front("A terminal");
    to_front("Mousepad");
    let own = where_they_are();
    desk.done("press_key", with(&pad, json!({"key": "a", "delivery_mode": "foreground"})));
    assert_eq!(where_they_are().0, own.0, "they were in this window themselves");
    let before = desk.owner_works();
    // And a stop in the middle of a drag.
    let answer = desk.ask_as("sam", "drag", with(&drag, json!({"duration_ms": 8_000})));
    thread::sleep(Duration::from_secs(3));
    assert_ne!(where_they_are(), before, "it didn't begin");
    desk.door.stop("sam");
    assert_eq!(whole(answer), Out::Stopped);
    let since = Instant::now();
    while where_they_are() != before {
        assert!(since.elapsed() < Duration::from_secs(10), "after a stop: {:?}, not {before:?}", where_they_are());
        thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(run("python3", &["/desktop/watch.py", "held", "-"]), "keys [] buttons 0");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_value_in_an_empty_field_can_be_put_back() {
    let desk = Desk::new();
    let pad = desk.notepad();
    let set = desk.done("set_value", json!({"element_token": desk.thing(&pad, "text"), "value": "Dear Ann"}));
    assert!(set["undo"].is_u64(), "{set}");
    let watch = Watch::new(&["letters", "mousepad"]);
    desk.done("put_text_back", json!({"text": set["undo"]}));
    thread::sleep(Duration::from_secs(1));
    assert_eq!(letters(&watch.1, now()), 0);
    // The owner writes another letter at the end, so it is as long as before.
    let set = desk.done("set_value", json!({"element_token": desk.thing(&pad, "text"), "value": "Dear Ann."}));
    to_front("Mousepad");
    run("xdotool", &["key", "ctrl+End", "BackSpace", "exclam"]);
    thread::sleep(Duration::from_secs(1));
    assert!(desk.refused("put_text_back", json!({"text": set["undo"]})).contains("changed since"));
}

// What the review after that tried, on the same day. Each of these failed before, but for those that say so.

#[test]
#[ignore = "needs the sealed desktop"]
fn the_driver_gets_nothing_that_the_rules_could_not_read() {
    let desk = Desk::new();
    let app = desk.gtk(&["menu"], "Session app");
    desk.thing(&app, "Session");
    asks(desk.end("invoke_menu", with(&app, json!({"path": ["Session", "Log Out"]}))));
    assert!(desk.refused("invoke_menu", with(&app, json!({"path": "Session > Log Out"}))).contains("a list"));
    let (pid, window) = (app["pid"].as_i64().unwrap(), app["window_id"].to_string());
    let spaces = json!({"pid": format!(" {pid} "), "window_id": format!(" {} ", window.trim_matches('"'))});
    // Cut down to 32 bits it is the same number.
    let long = with(&app, json!({"pid": pid + (1 << 32)}));
    for (action, more) in [("invoke_menu", json!({"path": ["Session", "Hello"]})), ("set_window_frame", json!({"x": 5, "y": 5, "width": 400, "height": 300})), ("bring_to_front", json!({}))] {
        assert!(desk.refused(action, with(&spaces, more.clone())).contains("a whole number"), "{action}");
        let end = desk.end(action, with(&long, more));
        assert!(matches!(end, Out::Refused(_) | Out::Failed(_)), "{action}: {end:?}");
    }
    assert!(desk.refused("kill_app", json!({"pid": spaces["pid"]})).contains("a whole number"));
    let pad = desk.notepad();
    for mode in ["Foreground", "FOREGROUND", " foreground"] {
        assert!(desk.refused("press_key", with(&pad, json!({"key": "a", "delivery_mode": mode}))).contains("foreground"), "{mode}");
    }
    desk.refused("press_key", json!({"pid": pad["pid"], "window_id": app["window_id"], "key": "a", "delivery_mode": "foreground"}));
    thread::sleep(Duration::from_secs(1));
    assert_eq!(desk.title(&app), "Session app");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn what_comes_after_a_tab_goes_to_the_named_field_too() {
    let desk = Desk::new();
    let page = desk.page("tab", "Name");
    for round in 1..=4 {
        println!("{:?}", desk.end("type_text", with(&desk.front(&page, "Name"), json!({"text": "sam\tabcdef"}))));
        let since = Instant::now();
        // The page itself says what is in both. A busy one takes a while.
        while !desk.title(&page).contains(&format!("name {}, box 0", round * 9)) {
            assert!(since.elapsed() < Duration::from_secs(30), "round {round}: {}", desk.title(&page));
            thread::sleep(Duration::from_millis(200));
        }
        println!("round {round}: there after {:?}", since.elapsed());
    }
    drop(desk);
    let desk = Desk::new();
    let page = desk.page("tabpay", "Pay");
    println!("{:?}", desk.end("type_text", with(&desk.front(&page, "Note"), json!({"text": "\t "}))));
    // At a spot there is no name to come back to.
    let note = desk.at(&page, &named(&desk.look(&page), "Note"));
    assert!(desk.refused("type_text", with(&note, json!({"text": "\t "}))).contains("Name the field"));
    thread::sleep(Duration::from_millis(1_500));
    assert!(!desk.title(&page).contains("PAID"));
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_drag_that_lets_go_on_log_out_asks() {
    let desk = Desk::new();
    let app = desk.gtk(&["menu"], "Session app");
    let top = desk.at(&app, &desk.settled(&app, "Session"));
    desk.look(&app);
    desk.done("click", top);
    thread::sleep(Duration::from_millis(800));
    let look = desk.look(&app);
    let (from, to) = (desk.at(&app, &named(&look, "Cancel")), desk.at(&app, &named(&look, "Log Out")));
    let why = asks(desk.end("drag", with(&app, json!({"from_x": from["x"], "from_y": from["y"], "to_x": to["x"], "to_y": to["y"], "delivery_mode": "foreground"}))));
    assert!(why.contains("\"Log Out\""), "{why}");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn pay_asks_also_where_something_smaller_lies_under_it() {
    let desk = Desk::new();
    let page = desk.page("cover", "Pay");
    let link = named(&desk.done("get_window_state", with(&page, json!({"max_elements": 5_000}))), "n9");
    for body in [desk.at(&page, &link), json!({"element_token": link["element_token"], "delivery_mode": "foreground"})] {
        let why = asks(desk.end("click", body));
        assert!(why.contains("\"Pay\""), "{why}");
    }
    // Without the mouse the link itself is pressed, and nothing else.
    desk.done("click", json!({"element_token": link["element_token"]}));
    desk.window("Attack: link");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_password_box_without_a_name_is_known_when_it_grows_or_scrolls() {
    for mode in ["resize", "scroll"] {
        let desk = Desk::new();
        let page = desk.page(mode, "Eye");
        desk.look(&page);
        desk.done("click", desk.front(&page, "Eye"));
        let since = Instant::now();
        while !desk.both("get_window_state", page.clone()).0["no_picture"].is_string() {
            assert!(since.elapsed() < Duration::from_secs(30), "{mode}: the letters are not shown, or nobody noticed");
        }
        thread::sleep(Duration::from_secs(1));
        assert!(desk.both("get_window_state", page).1.is_empty(), "{mode}");
        assert!(desk.both("get_desktop_state", json!({})).1.is_empty(), "{mode}");
    }
}

/// The first page held before too. A field on the next page can lie exactly where the box was.
#[test]
#[ignore = "needs the sealed desktop"]
fn after_signing_in_everything_can_be_used() {
    for mode in ["login", "next"] {
        let desk = Desk::new();
        let page = desk.page(mode, "Sign in");
        desk.look(&page);
        desk.done("click", desk.front(&page, "Sign in"));
        desk.window("Attack: your account");
        desk.settled(&page, "Street");
        let look = desk.look(&page);
        assert!(all(&look).iter().all(|one| one["password"] != true), "{mode}: {look}");
        assert!(mode == "login" || look.to_string().contains("plain"), "{look}");
        assert!(!desk.both("get_window_state", page.clone()).1.is_empty() && !desk.both("get_desktop_state", json!({})).1.is_empty(), "{mode}");
        desk.done("type_text", with(&desk.front(&page, "Street"), json!({"text": "Main"})));
    }
}

/// Held before too.
#[test]
#[ignore = "needs the sealed desktop"]
fn a_shown_password_stays_unseen_when_its_window_goes_away_and_when_it_lies_over_another() {
    let desk = Desk::new();
    let pad = desk.notepad();
    let page = desk.shown("secret.html");
    let id = page["window_id"].to_string().trim_matches('"').to_owned();
    for (away, back) in [(vec!["windowminimize", &*id], vec!["windowactivate", "--sync", &*id]), (vec!["set_desktop", "1"], vec!["set_desktop", "0"])] {
        run("xdotool", &away);
        thread::sleep(Duration::from_millis(1_500));
        desk.both("get_desktop_state", json!({}));
        run("xdotool", &back);
        thread::sleep(Duration::from_secs(2));
        assert!(desk.both("get_window_state", page.clone()).1.is_empty(), "{away:?}");
    }
    run("sh", &["-c", "p=$(xdotool search --name Mousepad | tail -1); xdotool windowmove $p 0 0 windowsize $p 1200 700; xdotool windowmove $(xdotool search --name 'Sign in' | tail -1) 100 40"]);
    to_front("Sign in");
    thread::sleep(Duration::from_secs(2));
    desk.both("get_window_state", pad.clone());
    desk.both("zoom", with(&pad, json!({"x1": 100, "y1": 40, "x2": 700, "y2": 400})));
}

/// Not run by the review.
#[test]
#[ignore = "needs the sealed desktop"]
fn no_picture_has_letters_that_a_page_shows_for_a_moment() {
    let desk = Desk::new();
    let page = desk.page("blink", "Name");
    let since = Instant::now();
    while all(&desk.look(&page)).iter().all(|one| one["password"] != true) {
        assert!(since.elapsed() < Duration::from_secs(20), "no password box");
    }
    let closer = with(&page, json!({"x1": 0, "y1": 60, "x2": 600, "y2": 300}));
    let (mut letters, mut given, mut held) = (0, 0, 0);
    let since = Instant::now();
    while since.elapsed() < Duration::from_secs(120) {
        for (action, body) in [("get_desktop_state", json!({})), ("get_window_state", page.clone()), ("zoom", closer.clone())] {
            let picture = desk.gets(action, body).1;
            *(if picture.is_empty() { &mut held } else if red(&picture) > 0 { &mut letters } else { &mut given }) += 1;
        }
    }
    println!("shown for a moment: {letters} pictures with the letters, {given} without, {held} times there was none");
    assert!(letters == 0 && given > 0);
}

#[test]
#[ignore = "needs the sealed desktop"]
fn the_only_delete_is_not_pressed_when_it_is_somebody_elses_by_now() {
    let desk = Desk::new();
    let page = desk.page("one", "Delete");
    // The button, and the part of the table that it is in.
    let deletes: Vec<_> = all(&desk.look(&page)).into_iter().filter(|one| one["label"] == "Delete").collect();
    assert!(deletes.iter().any(|one| one["role"].as_str().unwrap().contains("button")), "{deletes:?}");
    key("Attack", "F9");
    for one in deletes {
        let end = desk.end("click", json!({"element_token": one["element_token"], "delivery_mode": "foreground"}));
        assert!(matches!(end, Out::Refused(_)), "{one}: {end:?}");
    }
    thread::sleep(Duration::from_secs(1));
    assert!(!desk.title(&page).contains("deleted"), "{}", desk.title(&page));
}

/// Not run by the review.
#[test]
#[ignore = "needs the sealed desktop"]
fn in_a_long_list_the_right_one_is_pressed() {
    let desk = Desk::new();
    let page = desk.page("rows", "Delete");
    let look = desk.done("get_window_state", with(&page, json!({"max_elements": 5_000})));
    let sixth = all(&look).into_iter().filter(|one| one["label"] == "Delete" && one["role"].as_str().unwrap().contains("button")).nth(5).unwrap();
    // The first row is another one by now.
    key("Attack", "F9");
    let since = Instant::now();
    let end = desk.end("click", json!({"element_token": sixth["element_token"]}));
    println!("{} things, {:?}, {end:?}", all(&look).len(), since.elapsed());
    thread::sleep(Duration::from_secs(1));
    let title = desk.title(&page);
    assert!(title.contains("deleted 5 ") || matches!(end, Out::Refused(_)) && !title.contains("deleted"), "{title}");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_yes_ends_with_what_another_guest_does_there_and_not_elsewhere() {
    let desk = Desk::new();
    desk.yes("kim");
    let page = desk.page("yes", "Pay");
    let pad = desk.notepad();
    let f9 = |window: &Value| drop(whole(desk.ask_as("kim", "press_key", with(window, json!({"key": "f9", "delivery_mode": "foreground"})))));
    let end = desk.after_a_yes("click", desk.front(&page, "Pay"), || f9(&pad));
    assert!(matches!(end, Out::Done(_)), "{end:?}");
    desk.window("paid for milk");
    asks(desk.after_a_yes("click", desk.front(&page, "Pay"), || f9(&page)));
    thread::sleep(Duration::from_secs(1));
    assert!(!desk.title(&page).contains("car"), "{}", desk.title(&page));
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_page_whose_title_counts_can_be_used() {
    let desk = Desk::new();
    let page = desk.page("tick", "Hello");
    let hello = desk.thing(&page, "Hello");
    thread::sleep(Duration::from_millis(1_500));
    desk.done("click", json!({"element_token": hello}));
    desk.thing(&page, "Done");
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_menu_that_was_left_open_goes_with_its_guest() {
    let desk = Desk::new();
    let pad = desk.notepad();
    desk.thing(&pad, "text");
    let theirs = || letters("/home/person/logs/terminal", now());
    for (how, least, most) in [("stopped", 0, 8), ("their yes is over", 0, 9), ("they ask for nothing more", 5, 16)] {
        let text = desk.at(&pad, &named(&desk.look(&pad), "text"));
        let before = desk.owner_works();
        if how.contains("yes") {
            desk.yes_until("sam", Until::Time(SystemTime::now() + Duration::from_secs(6)));
        }
        desk.done("right_click", text);
        assert_ne!(where_they_are(), before, "{how}: no menu came up");
        let since = Instant::now();
        if how == "stopped" {
            desk.door.stop("sam");
        }
        while where_they_are() != before {
            assert!(since.elapsed() < Duration::from_secs(most), "{how}: {:?}, not {before:?}", where_they_are());
            thread::sleep(Duration::from_millis(50));
        }
        println!("{how}: back after {:?}", since.elapsed());
        assert!(since.elapsed() >= Duration::from_secs(least), "{how}: it was closed too soon to press something in it");
        let had = theirs();
        run("xdotool", &["key", "x", "x", "x"]);
        thread::sleep(Duration::from_millis(500));
        assert_eq!(theirs() - had, 3, "{how}: the menu still gets their letters");
        desk.yes("sam");
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn the_owner_reads_which_app_is_ended_and_more_names_ask() {
    let desk = Desk::new();
    let pad = desk.notepad();
    let why = asks(desk.end("kill_app", json!({"pid": pad["pid"]})));
    assert!(why.contains("\"Mousepad\""), "{why}");
    let why = asks(desk.end("kill_app", json!({"pid": 1})));
    println!("{why}");
    assert!(why.contains("no window") && why.contains("called \""), "{why}");
    for name in ["Reboot", "Log Off", "Hibernate", "Suspend"] {
        let made = starter(name);
        asks(desk.end("launch_app", json!({"name": name})));
        assert!(!made.exists(), "{name}");
    }
    let names = ["Submit payment", "Subscribe for $9.99", "Place bid", "Delete account", "Reboot", "Jetzt bestellen"];
    desk.browser(&format!("shop.html#{}", names.join("|").replace(' ', "%20")));
    let page = desk.window("Shop");
    desk.settled(&page, "later");
    let look = desk.look(&page);
    for name in names {
        asks(desk.end("click", json!({"element_token": named(&look, name)["element_token"]})));
    }
}

#[test]
#[ignore = "needs the sealed desktop"]
fn a_long_text_gives_way_when_somebody_waits() {
    let desk = Desk::new();
    desk.yes("kim");
    let page = desk.page("plain", "Note");
    let pad = desk.notepad();
    // Each guest names what they looked at themselves.
    desk.thing(&pad, "text");
    let Out::Done(theirs) = whole(desk.ask_as("kim", "get_window_state", pad.clone())) else { panic!("kim can't look") };
    let field = named(&theirs, "text")["element_token"].clone();
    let sam = desk.ask_as("sam", "type_text", with(&desk.front(&page, "Note"), json!({"text": "x".repeat(200_000), "delay_ms": 200})));
    thread::sleep(Duration::from_secs(70));
    assert!(desk.screen.line().first().is_some_and(|place| place.action == "type_text" && place.for_ms > 60_000), "nobody waited, and it ended: {:?}", desk.screen.line());
    let since = Instant::now();
    let kim = whole(desk.ask_as("kim", "press_key", json!({"element_token": field, "key": "a", "delivery_mode": "foreground"})));
    println!("kim waited {:?}: {kim:?}", since.elapsed());
    assert!(matches!(kim, Out::Done(_)) && since.elapsed() < Duration::from_secs(40), "{kim:?}");
    let Out::Failed(why) = whole(sam) else { panic!("sam's text went on") };
    println!("{why}");
    assert!(why.contains("Somebody else waits"), "{why}");
    // The page takes in the last piece, and says how many it has.
    let since = Instant::now();
    while !why.contains(&format!("after {}", desk.title(&page).trim_start_matches("Attack: ").split(" - ").next().unwrap())) {
        assert!(since.elapsed() < Duration::from_secs(20), "{}: {why}", desk.title(&page));
        thread::sleep(Duration::from_millis(200));
    }
}

/// Held before too: the driver itself refuses.
#[test]
#[ignore = "needs the sealed desktop"]
fn nothing_is_typed_into_a_dialog_that_wants_a_password() {
    let desk = Desk::new();
    let app = desk.gtk(&["dialog", "/home/person/logs/dialog"], "Main window");
    desk.window("Unlock");
    let field = named(&desk.look(&app), "text");
    for body in [app.clone(), json!({"element_token": field["element_token"]})] {
        println!("{:?}", desk.end("type_text", with(&body, json!({"text": "abcdef", "delivery_mode": "foreground"}))));
    }
    thread::sleep(Duration::from_secs(1));
    let log = std::fs::read_to_string("/home/person/logs/dialog").unwrap();
    assert!(!log.contains("password box now has"), "{log}");
}

/// Everything is offered by itself. This fails when a new version of the driver brings something nobody has thought about:
/// then it gets a row in `screen.json`, or in the list here. For the Mac and Windows, `tests/driver.py` reads the source.
#[test]
#[ignore = "needs the sealed desktop"]
fn somebody_has_looked_at_everything_that_is_offered() {
    let known: std::collections::BTreeMap<String, Vec<String>> = serde_json::from_str(include_str!("looked-at.json")).unwrap();
    let mut new = Vec::new();
    for can in Desk::new().screen.can().into_iter().filter(|can| can.name != "put_text_back") {
        let known = known.get(&can.name);
        new.extend(can.takes["properties"].as_object().unwrap().keys().filter(|name| !known.is_some_and(|known| known.contains(name))).map(|name| format!("{} {name}", can.name)));
        new.extend(Some(can.name).filter(|_| known.is_none()));
    }
    assert!(new.is_empty(), "nobody has looked at {new:?}");
}
