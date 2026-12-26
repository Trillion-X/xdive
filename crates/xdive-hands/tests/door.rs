mod common;

use common::*;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::SeqCst};
use std::sync::{mpsc, Arc, Barrier, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime};
use xdive_hands::*;

fn yes(guest: &str, may: May, until: Until) -> Yes {
    Yes { may, until, ..anything(guest) }
}

fn list(home: &Home) -> Value {
    json!({"path": home.place.0})
}

fn open() -> Checks {
    Checks { proof: Box::new(all_signed), rules: Box::new(|_, _| Rule::Go) }
}

#[test]
fn nothing_happens_without_a_live_yes() {
    let home = Home::empty(&[], KEPT, |_, _| Rule::Go);
    let file = home.place.at("new");
    let write = || end(home.ask("write", json!({"path": file, "text": "hi"})));
    assert_eq!(write(), Out::NoName);
    assert_eq!(home.door.name(1, "sam"), Err(Out::NoYes));
    // A name made up by somebody.
    let made_up = Signed { name: "AAAAAAAAAAAAAAAAAAAAAA".into(), ..home.signed("sam", 1, "list", list(&home)) };
    assert_eq!(end(home.door.ask(made_up)), Out::NoName);

    home.give(yes("sam", May::Only(["read".to_string()].into()), Until::Stopped));
    assert_eq!(write(), Out::NoYes);
    assert!(!there(&file));
    home.yes("sam");
    assert!(matches!(write(), Out::Done(_)));
    assert!(there(&file));
}

#[test]
fn a_guest_with_a_key_like_anothers_gets_nothing() {
    let home = Home::empty(&[], KEPT, |_, _| Rule::Go);
    let number = home.yes("claude");
    for guest in ["Claude", "claude ", "claude-2", "my claude", "clau", "", "claudе"] {
        assert_eq!(home.door.name(number, guest), Err(Out::NoYes), "{guest}");
        // Nor with the real one's name.
        assert_eq!(end(home.door.ask(Signed { guest: guest.into(), ..home.signed("claude", 1, "list", list(&home)) })), Out::NoName, "{guest}");
    }
    done(home.ask_as("claude", "list", list(&home)));
}

#[test]
fn a_fresh_ask_after_a_stop_waits_for_a_new_yes() {
    let home = Home::new();
    let first = home.yes("sam");
    home.yes("kim");
    let ask = |guest| end(home.ask_as(guest, "list", list(&home)));
    assert!(matches!(ask("sam"), Out::Done(_)));

    home.door.stop("sam");
    assert_eq!(ask("sam"), Out::NoName);
    assert_eq!(home.door.name(first, "sam"), Err(Out::NoYes));
    assert!(matches!(ask("kim"), Out::Done(_)));
    home.yes("sam");
    assert!(matches!(ask("sam"), Out::Done(_)));

    home.door.stop_everyone();
    assert_eq!((ask("sam"), ask("kim")), (Out::NoName, Out::NoName));
    home.yes("kim");
    assert!(matches!(ask("kim"), Out::Done(_)));
    assert_eq!(ask("sam"), Out::NoName);
}

#[test]
fn an_ask_runs_once() {
    let home = Home::new();
    let file = home.place.at("count");
    let body = json!({"program": "/bin/sh", "args": ["-c", format!("echo ran >> '{file}'")]});
    let ran = || std::fs::read_to_string(&file).unwrap_or_default().lines().count();
    let kept_back = home.signed("sam", 5_000, "run", body.clone());
    done(home.door.ask(kept_back.clone()));
    assert!(why(home.door.ask(kept_back.clone())).contains("here before"));
    // At the same moment, from many threads.
    let start = Barrier::new(16);
    thread::scope(|scope| {
        let ask = || { start.wait(); matches!(end(home.door.ask(home.signed("sam", 5_001, "run", body.clone()))), Out::Done(_)) };
        let tries: Vec<_> = (0..16).map(|_| scope.spawn(ask)).collect();
        assert_eq!(tries.into_iter().filter(|_| true).map(|t| usize::from(t.join().unwrap())).sum::<usize>(), 1);
    });
    // After many more than are remembered.
    for number in 6_000..8_000 {
        end(home.door.ask(home.signed("sam", number, "resize", json!({"ask": 1, "rows": 1, "columns": 1}))));
    }
    assert!(why(home.door.ask(kept_back.clone())).contains("here before"));
    assert_eq!(ran(), 2);
    // Each page counts for itself, also two pages of one guest.
    let second = home.door.name(home.yes("sam"), "sam").unwrap();
    done(home.door.ask(Signed { name: second, ..home.signed("sam", 5_000, "list", list(&home)) }));
    done(home.door.ask(home.signed("sam", 5_000, "list", list(&home))));
}

/// Whoever carries the asks can keep one, and hand it in later.
#[test]
fn an_old_ask_is_worth_nothing_after_a_restart_a_stop_or_a_new_yes() {
    let home = Home::new();
    let file = home.place.at("count");
    let old = home.signed("sam", 7, "run", json!({"program": "/bin/sh", "args": ["-c", format!("echo ran >> '{file}'")]}));
    let ran = || std::fs::read_to_string(&file).unwrap_or_default().lines().count();
    done(home.door.ask(old.clone()));
    home.yes("sam");
    assert!(why(home.door.ask(old.clone())).contains("here before"));
    home.door.stop("sam");
    assert_eq!(end(home.door.ask(old.clone())), Out::NoName);
    home.yes("sam");
    assert_eq!(end(home.door.ask(old.clone())), Out::NoName);

    let Home { door, owner, place, .. } = home;
    drop((door, owner));
    let home = Home::of(place, open(), vec![Arc::new(programs(&[], std::env::temp_dir()))]);
    home.yes("sam");
    assert_eq!(end(home.door.ask(old)), Out::NoName);
    assert_eq!(ran(), 1);
}

#[test]
fn a_closed_page_is_dead_and_what_it_waited_for_stops() {
    let home = Home::new();
    let first = home.page("sam");
    let answer = home.shell("sleep 60");
    until("it runs", || !home.door.left().is_empty());
    let second = home.door.name(home.yes("sam"), "sam").unwrap();
    assert_eq!(home.door.gone(&first), []);
    assert_eq!(end(answer), Out::Stopped);
    let ask = |name: &str| end(home.door.ask(Signed { name: name.into(), ..home.signed("sam", 90, "list", list(&home)) }));
    assert_eq!(ask(&first), Out::NoName);
    assert!(matches!(ask(&second), Out::Done(_)));
}

#[test]
fn nobody_fills_the_memory_with_pages() {
    let home = Home::new();
    let number = home.yes("sam");
    let names: Vec<_> = std::iter::from_fn(|| home.door.name(number, "sam").ok()).take(1_000).collect();
    assert!(names.len() < 40, "{}", names.len());
    assert!(matches!(home.door.name(number, "sam"), Err(Out::Refused(_))));
    home.door.gone(&names[0]);
    assert!(home.door.name(number, "sam").is_ok());
}

#[test]
fn the_signature_comes_before_everything_and_covers_every_part() {
    let rules = Arc::new(AtomicUsize::new(0));
    let (count, seen) = (rules.clone(), Arc::new(Mutex::new(Vec::new())));
    let parts = seen.clone();
    let checks = Checks {
        proof: Box::new(move |key, purpose, about, signature| {
            parts.lock().unwrap().push(format!("{key} {purpose} {about:?}"));
            signature == "good"
        }),
        rules: Box::new(move |_, _| { count.fetch_add(1, SeqCst); Rule::Go }),
    };
    let home = Home::of(Place::new(), checks, vec![Arc::new(Smell)]);
    home.yes("sam");
    // Not even JSON, which nobody notices before the signature is good.
    let bad = Signed { body: "{".into(), ..home.signed("sam", 1, "puff", Value::Null) };
    assert_eq!(why(home.door.ask(bad.clone())), "This is not signed by them.");
    assert!(why(home.door.ask(Signed { signature: "good".into(), ..bad })).contains("not JSON"));
    assert_eq!(rules.load(SeqCst), 0);
    // A refused one did not use up the number. The text reaches the check as it came.
    let good = Signed { signature: "good".into(), body: " \"cardamom\"".into(), ..home.signed("sam", 1, "puff", Value::Null) };
    assert_eq!(end(home.door.ask(good)), Out::Done(json!({"smells_of": "cardamom"})));
    assert_eq!(seen.lock().unwrap().last().unwrap(), &format!("sam ask {:?}", [&home.page("sam"), "1", "puff", " \"cardamom\""]));
}

/// Nobody planned for this one. The door needs no change for it.
struct Smell;

fn can(name: &str) -> Vec<Can> {
    vec![serde_json::from_value(json!({"name": name, "does": "Makes a smell.", "takes": {"type": "string"}, "gives": "What it smells of.", "example": "bread"})).unwrap()]
}

impl Hand for Smell {
    fn can(&self) -> Vec<Can> {
        can("puff")
    }

    fn act(&self, ask: &Ask, _: &Value, _: &Arc<Work>) -> Result<Value, Out> {
        assert!(ask.body != json!("smoke"), "it broke");
        Ok(json!({"smells_of": ask.body}))
    }
}

#[test]
fn new_hands_are_one_more_thing_behind_the_same_door() {
    let home = Home::of(Place::new(), open(), vec![Arc::new(Smell)]);
    home.yes("sam");
    assert_eq!(home.door.can()["can"][0]["name"], "puff");
    assert!(why(home.ask("bark", Value::Null)).contains("It can: puff."));
    // A hand that breaks takes nothing else with it.
    assert!(why(home.ask("puff", json!("smoke"))).contains("fault in xDive"));
    assert_eq!(done(home.ask("puff", json!("bread")))["smells_of"], "bread");
    assert!(Door::open(open(), vec![Arc::new(Smell), Arc::new(Smell)]).is_err());
}

/// A hand that breaks each time it is told to stop.
#[cfg(unix)]
struct Breaks;

#[cfg(unix)]
impl Hand for Breaks {
    fn can(&self) -> Vec<Can> {
        vec![]
    }

    fn act(&self, _: &Ask, _: &Value, _: &Arc<Work>) -> Result<Value, Out> {
        Ok(Value::Null)
    }

    fn stop(&self) -> Vec<Left> {
        panic!("it broke")
    }
}

#[test]
#[cfg(unix)]
fn a_hand_that_breaks_in_a_stop_does_not_break_the_stop_key() {
    let hands: Vec<Arc<dyn Hand>> = vec![Arc::new(Breaks), Arc::new(programs(&[], std::env::temp_dir()))];
    let home = Home::of(Place::new(), open(), hands);
    for _ in 0..3 {
        home.yes("sam");
        let answer = home.shell("sleep 60");
        until("it runs", || !home.door.left().is_empty());
        home.door.stopper().now();
        assert_eq!(end(answer), Out::Stopped);
        until("it is gone", || home.door.left().is_empty());
    }
    // A stop that can't be sure says so.
    home.yes("sam");
    let _answer = home.shell("sleep 60");
    until("it runs", || !home.door.left().is_empty());
    assert!(home.door.stop("sam")[0].what.to_string().contains("broke"));
}

/// Its first stop takes until the test lets it go on, and leaves something for a second one.
#[cfg(unix)]
struct Stuck {
    stops: Arc<AtomicUsize>,
    by_key: Arc<Mutex<std::collections::HashSet<thread::ThreadId>>>,
    busy: mpsc::SyncSender<()>,
    go: Mutex<mpsc::Receiver<()>>,
}

#[cfg(unix)]
impl Hand for Stuck {
    fn can(&self) -> Vec<Can> {
        Vec::new()
    }
    fn touches(&self, _: &Ask, _: &Work) -> Result<Touches, Out> {
        Err(Out::NoYes)
    }
    fn act(&self, _: &Ask, _: &Value, _: &Arc<Work>) -> Result<Value, Out> {
        Err(Out::NoYes)
    }
    fn stop(&self) -> Vec<Left> {
        if thread::current().name() == Some("xdive-hands-key") {
            self.by_key.lock().unwrap().insert(thread::current().id());
        }
        if self.stops.fetch_add(1, SeqCst) > 0 {
            return Vec::new();
        }
        self.busy.send(()).unwrap();
        let _ = self.go.lock().unwrap().recv_timeout(Duration::from_secs(10));
        vec![Left { from: None, number: 0, what: json!("It takes one more stop.") }]
    }
}

#[test]
#[cfg(unix)]
fn the_stop_key_never_waits_for_who_was_stopped_before() {
    let ((busy, is_busy), (go, wait)) = (mpsc::sync_channel(1), mpsc::channel());
    let (stops, by_key) = (Arc::new(AtomicUsize::new(0)), Arc::new(Mutex::new(Default::default())));
    let stuck = Stuck { stops: stops.clone(), by_key: by_key.clone(), busy, go: Mutex::new(wait) };
    let home = Home::of(Place::new(), open(), vec![Arc::new(programs(&[], std::env::temp_dir())), Arc::new(stuck)]);
    home.yes("sam");
    let sams = home.shell("sleep 60");
    until("it runs", || !home.door.left().is_empty());
    home.door.stopper().now();
    is_busy.recv().unwrap();
    // The key is held down. That ends nobody more, so it takes no more threads.
    (0..50).for_each(|_| home.door.stopper().now());
    home.yes("kim");
    let kims = home.ask_as("kim", "run", json!({"program": "sleep", "args": ["60"]}));
    until("it runs", || !home.door.left().is_empty());
    let since = Instant::now();
    home.door.stopper().now();
    until("it is gone", || home.door.left().is_empty());
    assert!(since.elapsed() < Duration::from_secs(5), "{:?}", since.elapsed());
    assert_eq!(end(kims), Out::Stopped);
    thread::sleep(Duration::from_millis(50));
    let before = stops.load(SeqCst);
    go.send(()).unwrap();
    until("the door's own thread goes on with what was left", || stops.load(SeqCst) > before);
    assert_eq!(end(sams), Out::Stopped);
    assert_eq!(by_key.lock().unwrap().len(), 2);
}

#[test]
fn the_owners_rules_decide_each_time() {
    let home = Home::empty(&[], KEPT, |_, touches| match touches["path"].as_str() {
        Some(path) if path.ends_with("never") => Rule::No("Not this one.".into()),
        _ => Rule::Go,
    });
    home.yes("sam");
    let write = |number, name: &str| home.door.ask(home.signed("sam", number, "write", json!({"path": home.place.at(name), "text": "x"})));
    assert_eq!(end(write(2, "never")), Out::Refused("Not this one.".into()));
    assert!(home.place.names().is_empty());
    assert!(why(write(2, "fine")).contains("here before"));
    done(write(3, "fine"));
}

#[test]
fn only_the_very_ask_that_waited_comes_through_after_the_owner_was_asked() {
    let home = Home::empty(&[], KEPT, |ask, _| if ask.action == "write" { Rule::Ask("Sure?".into()) } else { Rule::Go });
    home.yes("sam");
    let asked = home.signed("sam", 9, "write", json!({"path": home.place.at("a"), "text": "fine"}));
    assert_eq!(end(home.door.ask(asked.clone())), Out::Asks("Sure?".into()));
    // The guest can send it again too, and that is no yes.
    assert_eq!(end(home.door.ask(asked.clone())), Out::Asks("Sure?".into()));
    assert!(home.owner.yes_to(&home.page("sam"), 9, "Sure?"));
    // Another text, another action, another page: none of them is what the owner was shown.
    let other = Signed { body: asked.body.replace("fine", "evil"), ..asked.clone() };
    assert!(why(home.door.ask(other)).contains("Another ask waits"));
    let other = Signed { action: "change".into(), ..asked.clone() };
    assert!(why(home.door.ask(other)).contains("Another ask waits"));
    // Typing a lot meanwhile does not push it out.
    for number in 100..2_100 {
        end(home.door.ask(home.signed("sam", number, "resize", json!({"ask": 1, "rows": 1, "columns": 1}))));
    }
    done(home.door.ask(asked.clone()));
    assert_eq!(std::fs::read_to_string(home.place.at("a")).unwrap(), "fine");
    assert!(why(home.door.ask(asked)).contains("here before"));
    assert!(!home.owner.yes_to(&home.page("sam"), 9, "Sure?") && !home.owner.yes_to("made-up", 9, "Sure?"));
}

/// Locks the computer, or only says that it would.
struct Locks;

impl Hand for Locks {
    fn can(&self) -> Vec<Can> {
        can("press")
    }

    fn touches(&self, ask: &Ask, _: &Work) -> Result<Touches, Out> {
        let ask_first = (ask.body != json!("a")).then(|| format!("{} locks this computer.", ask.body["key"].as_str().unwrap()));
        Ok(Touches { what: ask.body.clone(), ask_first })
    }

    fn act(&self, _: &Ask, touches: &Value, _: &Arc<Work>) -> Result<Value, Out> {
        Ok(touches.clone())
    }
}

#[test]
fn a_hand_can_want_the_owner_asked_whatever_the_rules_say() {
    let rules = |_: &Ask, touches: &Value| match touches["key"].as_str() {
        Some("never") => Rule::No("Not this one.".into()),
        Some("both") => Rule::Ask("Sure?".into()),
        _ => Rule::Go,
    };
    let home = Home::of(Place::new(), Checks { rules: Box::new(rules), ..open() }, vec![Arc::new(Locks)]);
    let press = |guest, number, key: &str| home.door.ask(home.signed(guest, number, "press", json!({"key": key})));
    let asks = |key: &str| Out::Asks(format!("{key} locks this computer."));
    let yes = home.give(Yes { and_theirs: true, ..anything("sam") });
    done(home.ask("press", json!("a")));

    assert_eq!(end(press("sam", 9, "lock")), asks("lock"));
    assert_eq!(end(press("sam", 9, "lock")), asks("lock"));
    assert!(home.owner.yes_to(&home.page("sam"), 9, "lock locks this computer."));
    assert!(why(press("sam", 9, "log out")).contains("Another ask waits"));
    assert_eq!(end(press("sam", 10, "lock")), asks("lock"));
    assert_eq!(done(press("sam", 9, "lock"))["key"], "lock");
    assert!(why(press("sam", 9, "lock")).contains("here before"));
    // The rules' reason and the hand's are one question.
    assert_eq!(end(press("sam", 11, "both")), Out::Asks("Sure? both locks this computer.".into()));
    assert!(home.owner.yes_to(&home.page("sam"), 11, "Sure? both locks this computer."));
    done(press("sam", 11, "both"));
    assert_eq!(why(press("sam", 12, "never")), "Not this one.");

    // An AI of theirs is asked about just the same.
    let ai = |yes, friend: &str, number, key: &str| {
        home.door.brings(friend, &home.page(friend), "ai", "").unwrap();
        let name = home.door.name(yes, "ai").unwrap();
        end(home.door.ask(Signed { guest: "ai".into(), name, ..home.signed(friend, number, "press", json!({"key": key})) }))
    };
    assert_eq!(ai(yes, "sam", 1, "lock"), asks("lock"));

    // Only the owner's "do anything" passes over it, for the friend and their AI. The rules still count.
    let yes = home.give(Yes { and_theirs: true, asks_nothing: true, ..anything("kim") });
    done(press("kim", 1, "lock"));
    assert_eq!(why(press("kim", 2, "never")), "Not this one.");
    assert_eq!(end(press("kim", 3, "both")), Out::Asks("Sure?".into()));
    assert!(matches!(ai(yes, "kim", 1, "lock"), Out::Done(_)));
    assert_eq!(ai(yes, "kim", 2, "never"), Out::Refused("Not this one.".into()));

    // The owner's own side is not asked about itself.
    done(home.owner.ask("press", json!({"key": "both"})));
    assert_eq!(why(home.owner.ask("press", json!({"key": "never"}))), "Not this one.");
}

/// The same signed ask can mean something else by now: a link was turned, or the screen changed. The owner's yes is for the
/// question they saw and for what it touched then.
#[test]
fn a_yes_is_for_the_question_the_owner_saw() {
    struct Changes(AtomicU64, AtomicU64);
    impl Hand for Changes {
        fn can(&self) -> Vec<Can> {
            can("press")
        }
        fn touches(&self, _: &Ask, _: &Work) -> Result<Touches, Out> {
            Ok(Touches { ask_first: Some(format!("Reason {}.", self.0.load(SeqCst))), what: json!(self.1.load(SeqCst)) })
        }
        fn act(&self, _: &Ask, touches: &Value, _: &Arc<Work>) -> Result<Value, Out> {
            Ok(touches.clone())
        }
    }
    let hand = Arc::new(Changes(AtomicU64::new(1), AtomicU64::new(1)));
    let home = Home::of(Place::new(), open(), vec![hand.clone()]);
    home.yes("sam");
    let press = || end(home.door.ask(home.signed("sam", 1, "press", Value::Null)));
    let yes = |why| home.owner.yes_to(&home.page("sam"), 1, why);
    assert_eq!(press(), Out::Asks("Reason 1.".into()));
    // Turned while the owner still reads the first question.
    hand.0.store(2, SeqCst);
    assert_eq!(press(), Out::Asks("Reason 2.".into()));
    assert!(!yes("Reason 1."));
    assert_eq!(press(), Out::Asks("Reason 2.".into()));
    // Turned after their yes.
    assert!(yes("Reason 2."));
    hand.0.store(3, SeqCst);
    assert_eq!(press(), Out::Asks("Reason 3.".into()));
    // In words it stays the same, and it touches something else.
    assert!(yes("Reason 3."));
    hand.1.store(2, SeqCst);
    assert_eq!(press(), Out::Asks("Reason 3.".into()));
    assert!(yes("Reason 3."));
    assert_eq!(press(), Out::Done(json!(2)));
}

#[test]
fn a_yes_ends_at_its_time_and_takes_running_work_with_it() {
    let home = Home::empty(&[], KEPT, |_, _| Rule::Go);
    let since = Instant::now();
    home.give(yes("sam", May::Anything, Until::Time(SystemTime::now() + Duration::from_millis(400))));
    assert_eq!(end(home.shell("sleep 30")), Out::Stopped);
    let took = since.elapsed();
    assert!(took >= Duration::from_millis(400) && took < Duration::from_secs(3), "{took:?}");
    assert_eq!(end(home.shell("true")), Out::NoName);
    home.give(yes("sam", May::Anything, Until::Time(SystemTime::now() - Duration::from_secs(1))));
    assert_eq!(end(home.shell("true")), Out::NoName);
}

#[test]
#[cfg(unix)]
fn a_yes_for_a_call_ends_with_that_call_and_so_does_its_work() {
    let home = Home::empty(&[], KEPT, |_, _| Rule::Go);
    home.give(yes("sam", May::Anything, Until::Call("monday".into())));
    home.give(yes("kim", May::Anything, Until::Call("friday".into())));
    let sleep = |guest| home.ask_as(guest, "run", json!({"program": "sleep", "args": ["60"]}));
    let (sams, kims) = (sleep("sam"), sleep("kim"));
    until("both run", || home.door.left().len() == 2);
    assert_eq!(home.door.call_over("monday"), []);
    assert_eq!(end(sams), Out::Stopped);
    let left = home.door.left();
    assert_eq!((left.len(), left[0].from.as_ref().unwrap().key.as_str()), (1, "kim"));
    assert_eq!(end(home.ask("list", list(&home))), Out::NoName);
    drop(kims);
}

/// What the owner ends while the rules are still being asked must not start afterwards.
#[test]
fn whatever_is_stopped_while_the_rules_are_asked_never_starts() {
    type Stop = fn(&Home, &str);
    let ways: [(&str, Stop); 4] = [
        ("stop key", |home, _| home.door.stopper().now()),
        ("one ask", |home, name| drop(home.door.stop_one(name, 3))),
        ("closed page", |home, name| drop(home.door.gone(name))),
        ("one guest", |home, _| drop(home.door.stop("sam"))),
    ];
    for (way, stop) in ways {
        let (tell, asked) = mpsc::channel();
        let (go, wait) = mpsc::channel::<()>();
        let (tell, wait) = (Mutex::new(tell), Mutex::new(wait));
        let home = Home::empty(&[], KEPT, move |_, _| { tell.lock().unwrap().send(()).unwrap(); wait.lock().unwrap().recv().unwrap(); Rule::Go });
        home.yes("sam");
        let (file, name) = (home.place.at("late"), home.page("sam"));
        thread::scope(|scope| {
            let late = scope.spawn(|| end(home.door.ask(home.signed("sam", 3, "write", json!({"path": file, "text": "late"})))));
            asked.recv().unwrap();
            stop(&home, &name);
            go.send(()).unwrap();
            assert_eq!(late.join().unwrap(), Out::Stopped, "{way}");
        });
        assert!(!there(&file), "{way}");
    }
}

/// Stands in for a program on a disk that is slow to answer. It counts how far its step is.
struct Slow(Arc<AtomicU64>, Duration);

impl Hand for Slow {
    fn can(&self) -> Vec<Can> {
        can("slow")
    }

    fn act(&self, _: &Ask, _: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        work.step(|| {
            self.0.store(1, SeqCst);
            thread::sleep(self.1);
            self.0.store(2, SeqCst);
            Ok(())
        })?;
        work.go_on().map(|()| Value::Null)
    }
}

/// Something of it is still there until this says otherwise. It counts how often it was told.
struct Stubborn(AtomicU64, AtomicBool);

impl Hand for Stubborn {
    fn can(&self) -> Vec<Can> {
        can("stay")
    }

    fn act(&self, _: &Ask, _: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        until("it is stopped", || work.over());
        Err(Out::Stopped)
    }

    fn stop(&self) -> Vec<Left> {
        let left = Left { from: None, number: 1, what: json!("still there") };
        self.0.fetch_add(1, SeqCst);
        if self.1.load(SeqCst) { vec![] } else { vec![left] }
    }
}

#[test]
fn the_door_goes_on_until_nothing_is_left() {
    let stubborn = Arc::new(Stubborn(AtomicU64::new(0), AtomicBool::new(false)));
    let home = Home::of(Place::new(), open(), vec![stubborn.clone()]);
    home.yes("sam");
    let answer = home.ask("stay", Value::Null);
    assert_eq!(home.door.stop("sam").len(), 1);
    // Nobody asks again, and the door is gone.
    drop(home.door);
    until("it was told often enough", || stubborn.0.load(SeqCst) > 5);
    stubborn.1.store(true, SeqCst);
    assert_eq!(end(answer), Out::Stopped);
}

/// The system doesn't answer it for as long as this says so.
struct Hangs(AtomicBool);

impl Hand for Hangs {
    fn can(&self) -> Vec<Can> {
        can("hang")
    }

    fn act(&self, _: &Ask, _: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        work.next().map(|_| Value::Null)
    }

    fn stop(&self) -> Vec<Left> {
        until("the system answers", || !self.0.load(SeqCst));
        vec![]
    }
}

#[test]
fn a_system_that_does_not_answer_holds_up_no_stop() {
    let hand = Arc::new(Hangs(AtomicBool::new(true)));
    let home = Home::of(Place::new(), open(), vec![hand.clone()]);
    let mut answers = Vec::new();
    for guest in ["sam", "kim"] {
        home.yes(guest);
        answers.push(home.ask_as(guest, "hang", Value::Null));
    }
    for guest in ["sam", "kim"] {
        let since = Instant::now();
        let left = home.door.stop(guest);
        assert!(since.elapsed() < Duration::from_millis(1_800), "{:?}", since.elapsed());
        assert!(left.iter().any(|left| left.from.as_ref().unwrap().key == guest && left.what.get("still_ending").is_some()), "{left:?}");
    }
    hand.0.store(false, SeqCst);
    assert!(home.door.stop_everyone().is_empty());
    answers.into_iter().for_each(|answer| assert_eq!(end(answer), Out::Stopped));
}

/// It starts something that runs on, and takes its time for it.
struct Starts(AtomicU64, AtomicU64, Duration);

impl Hand for Starts {
    fn can(&self) -> Vec<Can> {
        can("start")
    }

    fn act(&self, _: &Ask, _: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        work.step(|| {
            self.0.store(1, SeqCst);
            thread::sleep(self.2);
            self.1.store(1, SeqCst);
            Ok(Value::Null)
        })
    }

    fn stop(&self) -> Vec<Left> {
        self.1.store(0, SeqCst);
        vec![]
    }
}

/// What a step started after the first look would otherwise run on.
#[test]
fn a_stop_tells_the_hand_again_after_a_step() {
    for (takes, at_once) in [(200, true), (2_000, false)] {
        let hand = Arc::new(Starts(AtomicU64::new(0), AtomicU64::new(0), Duration::from_millis(takes)));
        let home = Home::of(Place::new(), open(), vec![hand.clone()]);
        home.yes("sam");
        let answer = home.ask("start", Value::Null);
        until("it is starting", || hand.0.load(SeqCst) == 1);
        assert_eq!(home.door.stop("sam").is_empty(), at_once);
        if at_once {
            assert_eq!(hand.1.load(SeqCst), 0);
        } else {
            // Longer than the stop waits. The door's own thread ends it then.
            until("it runs", || hand.1.load(SeqCst) == 1);
            until("it is ended", || hand.1.load(SeqCst) == 0);
        }
        drop(answer);
    }
}

/// It gets to its step only when it is over already, the way a stop can come right before one.
struct Late(mpsc::SyncSender<Option<Out>>);

impl Hand for Late {
    fn can(&self) -> Vec<Can> {
        can("late")
    }

    fn act(&self, _: &Ask, _: &Value, work: &Arc<Work>) -> Result<Value, Out> {
        until("it is stopped", || work.over());
        self.0.send(work.step(|| Ok(())).err()).unwrap();
        Err(Out::Stopped)
    }
}

#[test]
fn nothing_lands_after_a_stop() {
    let (tell, told) = mpsc::sync_channel(1);
    let home = Home::of(Place::new(), open(), vec![Arc::new(Late(tell))]);
    home.yes("sam");
    let late = home.ask("late", Value::Null);
    home.door.stop("sam");
    assert_eq!(told.recv().unwrap(), Some(Out::Stopped));
    assert_eq!(end(late), Out::Stopped);
}

#[test]
fn a_stop_waits_for_what_is_just_landing() {
    let at = Arc::new(AtomicU64::new(0));
    let home = Home::of(Place::new(), open(), vec![Arc::new(Slow(at.clone(), Duration::from_millis(300)))]);
    home.yes("sam");
    let slow = home.ask("slow", Value::Null);
    until("it has begun", || at.load(SeqCst) == 1);
    assert_eq!(home.door.stop("sam"), []);
    assert_eq!(at.load(SeqCst), 2);
    assert_eq!(end(slow), Out::Stopped);
}

#[test]
#[cfg(unix)]
fn a_start_that_hangs_holds_up_no_stop() {
    let begun = Arc::new(AtomicU64::new(0));
    let hands: Vec<Arc<dyn Hand>> = vec![Arc::new(Slow(begun.clone(), Duration::from_secs(4))), Arc::new(programs(&[], std::env::temp_dir()))];
    let home = Home::of(Place::new(), open(), hands);
    home.yes("sam");
    let slow = home.ask("slow", Value::Null);
    until("it hangs", || begun.load(SeqCst) == 1);
    let since = Instant::now();
    let left = home.door.stop("sam");
    assert!(since.elapsed() < Duration::from_secs(2), "{:?}", since.elapsed());
    assert_eq!((left.len(), left[0].number), (1, slow.number));
    assert!(left[0].what.get("still_starting").is_some());
    // The door's own thread doesn't wait at all, so the stop key goes on ending everything else.
    for _ in 0..2 {
        home.yes("kim");
        let kims = home.ask_as("kim", "run", json!({"program": "sleep", "args": ["60"]}));
        until("it runs", || !home.door.left().is_empty());
        let since = Instant::now();
        home.door.stopper().now();
        until("it is gone", || home.door.left().is_empty());
        assert!(since.elapsed() < Duration::from_millis(900), "{:?}", since.elapsed());
        assert_eq!(end(kims), Out::Stopped);
    }
    assert_eq!(end(slow), Out::Stopped);
}

#[test]
#[cfg(unix)]
fn stopping_everyone_never_waits_and_nothing_gets_through_after_it() {
    let home = Home::new();
    let marks = home.place.at("marks");
    std::fs::create_dir(&marks).unwrap();
    let stopper = home.door.stopper();
    let (mut worst, mut started) = (Duration::ZERO, 0);
    for round in 0..20 {
        home.yes("sam");
        thread::scope(|scope| {
            let asking: Vec<_> = (0..8)
                .map(|t| {
                    let (home, marks) = (&home, &marks);
                    scope.spawn(move || {
                        // They would go on for much longer than this test, so only the stop can end them.
                        let line = |i| format!("echo > '{marks}/{round}-{t}-{i}'; sleep 600");
                        // Each is dropped only at the end, so that dropping stops none of them.
                        (0..6).map(|i| home.shell(&line(i))).collect::<Vec<_>>()
                    })
                })
                .collect();
            thread::sleep(Duration::from_millis(round % 10));
            let since = Instant::now();
            stopper.now();
            worst = worst.max(since.elapsed());
            for answers in asking {
                for answer in answers.join().unwrap() {
                    assert!(matches!(end(answer), Out::Stopped | Out::NoName));
                }
            }
        });
        until("all are gone", || home.door.left().is_empty());
        let count = std::fs::read_dir(&marks).unwrap().count();
        thread::sleep(Duration::from_millis(5));
        assert_eq!(std::fs::read_dir(&marks).unwrap().count(), count, "something ran after the stop");
        started = count;
    }
    println!("{started} programs started in 20 rounds; the longest call to stop everyone took {worst:?}");
    assert!(started > 0);
}

#[test]
#[cfg(unix)]
fn the_owners_own_side_asks_without_a_yes_and_stops_like_anybody() {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let asks = seen.clone();
    let home = Home::empty(&[], KEPT, move |ask, _| { asks.lock().unwrap().push((ask.from.clone(), ask.action.clone())); Rule::Go });
    done(home.owner.ask("write", json!({"path": home.place.at("a"), "text": "mine"})));
    assert_eq!(seen.lock().unwrap()[0], (None, "write".into()));
    let answer = home.owner.ask("run", json!({"program": "sleep", "args": ["600"]}));
    until("it runs", || !home.door.left().is_empty());
    assert_eq!(home.door.left()[0].from, None);
    home.door.stop("sam");
    assert_eq!(home.door.left().len(), 1);
    home.door.stopper().now();
    assert_eq!(end(answer), Out::Stopped);
    // And it goes on working after that.
    done(home.owner.ask("list", list(&home)));
    // No guest can pass for it.
    let nobody = Signed { guest: String::new(), name: String::new(), ..home.signed("sam", 1, "list", list(&home)) };
    assert_eq!(end(home.door.ask(nobody)), Out::NoName);
}

/// They are kept under a name too. The empty one was easy to guess.
#[test]
#[cfg(unix)]
fn nobody_reaches_the_owners_own_asks() {
    let home = Home::new();
    let mine = home.place.at("mine");
    let write = home.owner.ask("write", json!({"path": mine, "bytes": 5, "sha256": "x"}));
    let runs = home.owner.ask("run", json!({"program": "/bin/sh", "args": ["-c", "read x; echo $x"], "input": true}));
    until("it runs", || !home.door.left().is_empty());
    assert!(home.door.feed("", write.number, b"wrong".to_vec()).is_err());
    assert_eq!(home.door.stop_one("", runs.number), []);
    assert_eq!(home.door.gone(""), []);
    assert_eq!(home.door.left().len(), 1);
    // They still reach what they started themselves.
    done(home.owner.ask("type", json!({"ask": runs.number, "text": "mine\n"})));
    assert_eq!(all(runs, "output"), (b"mine\n".to_vec(), Out::Done(json!({"exit": 0}))));
}

#[test]
fn what_it_says_it_can_do_is_true() {
    let home = Home::new();
    let can = home.door.can();
    assert_eq!(can["computer"]["system"], std::env::consts::OS);
    let actions = can["can"].as_array().unwrap();
    assert_eq!(actions.len(), 9);
    for action in actions {
        let (takes, example) = (&action["takes"], action["example"].as_object().unwrap());
        let named = |key: &str| takes["properties"].get(key).is_some();
        assert!(example.keys().all(|key| named(key)));
        assert!(takes["required"].as_array().unwrap().iter().all(|key| example.contains_key(key.as_str().unwrap())));
        // The hand takes every field it names, and no other.
        let name = action["name"].as_str().unwrap();
        let mut odd = example.clone();
        odd.insert("no_such_field".into(), json!(1));
        assert!(why(home.ask(name, json!(odd))).contains("unknown field"), "{name}");
        for key in takes["properties"].as_object().unwrap().keys() {
            let refused = why(home.ask(name, json!({key: {"wrong": []}})));
            assert!(refused.contains("can't be done like this") && !refused.contains("unknown field"), "{name} {key}: {refused}");
        }
    }
}

/// Set once, so that a rule can reach the door it stands in.
#[test]
fn a_rule_may_stop_everyone_itself() {
    let stopper = Arc::new(OnceLock::<StopEveryone>::new());
    let key = stopper.clone();
    let home = Home::empty(&[], KEPT, move |_, _| {
        key.get().unwrap().now();
        // Long enough for the door's own thread to have looked.
        thread::sleep(Duration::from_millis(100));
        Rule::Go
    });
    assert!(stopper.set(home.door.stopper()).is_ok());
    home.yes("sam");
    let file = home.place.at("new");
    // It would wait for its bytes.
    assert_eq!(end(home.ask("write", json!({"path": file, "bytes": 5, "sha256": "x"}))), Out::Stopped);
    assert!(!there(&file));
}
