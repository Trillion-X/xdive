#![cfg(unix)]
mod common;

use common::*;
use serde_json::{json, Value};
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use xdive_hands::{Ask, Can, Checks, Hand, Left, Out, Rule, Signed, Until, Work, Yes};

fn text(bytes: Vec<u8>) -> String {
    String::from_utf8_lossy(&bytes).into_owned()
}

#[test]
fn a_program_gives_its_output_as_it_comes_and_how_it_ended() {
    let home = Home::new();
    let mut answer = home.shell("echo one; sleep 3; echo two; echo bad >&2; exit 3");
    let since = Instant::now();
    assert_eq!(answer.next(), Some(Out::Bytes("output", b"one\n".to_vec())));
    assert!(since.elapsed() < Duration::from_millis(2_900), "it waited for the end");
    let rest: Vec<_> = answer.collect();
    assert!(rest.contains(&Out::Bytes("output", b"two\n".to_vec())));
    assert!(rest.contains(&Out::Bytes("errors", b"bad\n".to_vec())));
    assert_eq!(rest.last(), Some(&Out::Done(json!({"exit": 3}))));
    assert_eq!(done(home.shell("kill -9 $$")), json!({"exit": null, "signal": 9}));
    assert!(why(home.ask("run", json!({"program": "no-such-program"}))).starts_with("no-such-program did not start"));
    assert!(why(home.ask("run", json!({"program": "ls", "folder": "/no/such"}))).contains("no folder"));
    assert!(why(home.ask("run", json!({"program": "ls", "folder": "here"}))).contains("full path"));
}

#[test]
fn it_reads_what_is_typed() {
    let home = Home::new();
    // At once, before it can have started.
    let answer = home.ask("run", json!({"program": "cat", "input": true}));
    done(home.ask("type", json!({"ask": answer.number, "text": "one "})));
    done(home.ask("type", json!({"ask": answer.number, "text": "two", "end": true})));
    assert!(why(home.ask("type", json!({"ask": answer.number, "text": "late"}))).contains("nothing more"));
    assert_eq!(text(all(answer, "output").0), "one two");
    // Without input it has none, and says so.
    assert_eq!(all(home.ask("run", json!({"program": "cat"})), "output"), (vec![], Out::Done(json!({"exit": 0}))));
    let deaf = home.ask("run", json!({"program": "sleep", "args": ["60"]}));
    assert!(why(home.ask("type", json!({"ask": deaf.number, "text": "hello"}))).contains("without input or rows"));
    // Nor is anything else a program to type into.
    let write = home.ask("write", json!({"path": home.place.at("file"), "bytes": 5, "sha256": "x"}));
    assert!(why(home.ask("type", json!({"ask": write.number, "text": "hello"}))).contains("without input or rows"));
}

/// Whoever carries the asks knows their names and numbers. It must not get a word into a program with those.
#[test]
fn bytes_that_nobody_signed_reach_no_program() {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let words = seen.clone();
    let proof = |_: &str, _: &str, _: &[&str], signature: &str| signature == "good";
    let rules = move |ask: &xdive_hands::Ask, touches: &serde_json::Value| { words.lock().unwrap().push((ask.action.clone(), touches.clone())); Rule::Go };
    let place = Place::new();
    let start = place.0.clone();
    let home = Home::of(place, Checks { proof: Box::new(proof), rules: Box::new(rules) }, vec![Arc::new(programs(&[], start.clone()))]);
    home.yes("sam");
    let sign = |action, body| Signed { signature: "good".into(), ..home.signed("sam", home.next(), action, body) };
    let sh = home.door.ask(sign("run", json!({"program": "sh", "input": true})));
    until("it runs", || !home.door.left().is_empty());
    let file = home.place.at("file");
    let line = format!("echo > '{file}'\n");
    assert!(home.door.feed(&home.page("sam"), sh.number, line.clone().into_bytes()).is_err());
    assert!(why(home.ask("type", json!({"ask": sh.number, "text": line}))).contains("not signed"));
    // Signed it goes through, and the rules are told which program gets it.
    done(home.door.ask(sign("type", json!({"ask": sh.number, "text": line, "end": true}))));
    assert_eq!(end(sh), Out::Done(json!({"exit": 0})));
    assert!(there(&file));
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 2);
    assert_eq!(seen[1].1["into"], json!({"program": "sh", "args": [], "folder": start, "input": true}));
}

#[test]
fn a_program_that_does_not_read_holds_up_nobody() {
    let home = Home::new();
    let answer = home.ask("run", json!({"program": "sleep", "args": ["60"], "input": true}));
    let big = "x".repeat(200_000);
    let refused = (0..20).map(|_| end(home.ask("type", json!({"ask": answer.number, "text": big})))).find(|end| matches!(end, Out::Failed(_)));
    assert!(format!("{refused:?}").contains("isn't reading"), "{refused:?}");
    home.door.stop("sam");
    assert_eq!(end(answer), Out::Stopped);
}

#[test]
fn a_slow_reader_slows_the_program_down() {
    let home = Home::new();
    let file = home.place.at("count");
    let line = format!("text=$(printf '%01000d' 0); i=0; while :; do echo $text; i=$((i+1)); echo $i > '{file}'; done");
    let mut answer = home.shell(&line);
    let count = || std::fs::read_to_string(&file).ok().and_then(|text| text.trim().parse::<u64>().ok()).unwrap_or(0);
    answer.next();
    let mut last = 0;
    until("it is held up", || { let was = last; std::thread::sleep(Duration::from_millis(200)); last = count(); was > 0 && was == last });
    assert!(last < 2_000, "{last} lines of 1,000 bytes went somewhere");
    for _ in 0..100 {
        answer.next();
    }
    until("it goes on", || count() > last);
}

#[test]
fn a_program_sees_only_the_surroundings_it_was_given() {
    std::env::set_var("XDIVE_SECRET_TOKEN", "do not tell");
    let home = Home::with(&[("GIVEN", "yes")], KEPT);
    for (name, body) in [("run", json!({"program": "env"})), ("terminal", json!({"program": "env", "rows": 24, "columns": 80}))] {
        let seen = text(all(home.ask(name, body), "output").0);
        let mut names: Vec<_> = seen.lines().filter_map(|line| line.split_once('=')).map(|(name, _)| name).collect();
        names.sort();
        let given = ["GIVEN", "PATH", "PWD", "SHELL", "TERM", "XDIVE_STARTED_BY"];
        assert!(names.iter().all(|name| given.contains(name)), "{name}: {names:?}");
        assert!(names.contains(&"GIVEN") && !seen.contains("do not tell"));
    }
}

#[test]
fn a_live_terminal_takes_typing_and_a_new_size() {
    let home = Home::new();
    let mut answer = home.ask("terminal", json!({"program": "/bin/sh", "rows": 24, "columns": 80}));
    let number = answer.number;
    let mut shown = String::new();
    let mut wait_for = |home: &Home, line: &str, wanted: &str| {
        done(home.ask("type", json!({"ask": number, "text": line})));
        while !shown.contains(wanted) {
            match answer.next() {
                Some(Out::Bytes("output", bytes)) => shown.push_str(&text(bytes)),
                other => panic!("{wanted} never came: {other:?} after {shown}"),
            }
        }
    };
    wait_for(&home, "stty size; tty\r", "24 80");
    done(home.ask("resize", json!({"ask": number, "rows": 50, "columns": 132})));
    wait_for(&home, "stty size\r", "50 132");
    // Only the page that started it can reach it.
    home.yes("kim");
    assert!(why(home.ask_as("kim", "type", json!({"ask": number, "text": "exit\r"}))).contains("Nothing of yours"));
    // Control C ends the program in front, not the shell.
    done(home.ask("type", json!({"ask": number, "text": "sleep 30\r"})));
    std::thread::sleep(Duration::from_millis(300));
    wait_for(&home, "\u{3}echo sti''ll\r", "still");
    done(home.ask("type", json!({"ask": number, "text": "cat; exit 5\r"})));
    std::thread::sleep(Duration::from_millis(200));
    // The end of input, for `cat`.
    done(home.ask("type", json!({"ask": number, "end": true})));
    assert_eq!(end(answer), Out::Done(json!({"exit": 5})));
    let plain = home.shell("sleep 5");
    until("it runs", || !home.door.left().is_empty());
    assert!(why(home.ask("resize", json!({"ask": plain.number, "rows": 1, "columns": 1}))).contains("without rows"));
}

#[test]
fn short_terminal_programs_lose_no_output() {
    let home = Home::new();
    for _ in 0..50 {
        let answer = home.ask("terminal", json!({"program": "echo", "args": ["all of it"], "rows": 24, "columns": 80}));
        assert_eq!(text(all(answer, "output").0).trim(), "all of it");
    }
}

#[test]
fn what_stays_behind_is_told_and_goes_with_a_stop() {
    let home = Home::new();
    let file = home.place.at("pid");
    // It ends at once, and leaves something running that holds nothing open.
    let answer = home.shell(&format!("sleep 60 >/dev/null 2>&1 & echo $! > '{file}'"));
    let number = answer.number;
    assert_eq!(end(answer), Out::Done(json!({"exit": 0})));
    let pid = pid_in(&file);
    // While others become other programs all the time, it can say for a moment that there may be more.
    until("it is all that is left", || home.door.left().len() == 1);
    let left = home.door.left();
    assert_eq!((left.len(), left[0].from.as_ref().unwrap().key.as_str(), left[0].number), (1, "sam", number));
    assert_eq!(left[0].what, json!({"pid": pid, "name": "sleep"}));

    home.yes("kim");
    assert_eq!(home.door.stop("kim"), []);
    assert!(!gone(pid));
    assert_eq!(home.door.stop_one(&home.page("sam"), number), []);
    assert!(gone(pid));
    assert_eq!(home.door.left(), []);
    done(home.shell("true"));
}

#[test]
fn jobs_of_a_shell_in_a_terminal_go_with_it() {
    let home = Home::new();
    let file = home.place.at("pid");
    let mut answer = home.ask("terminal", json!({"program": "/bin/bash", "args": ["-i"], "rows": 24, "columns": 80}));
    // Its first words are its prompt, or that it has no job control yet, so wait until it is ready.
    let mut shown = String::new();
    while !shown.contains("$ ") && !shown.contains("# ") {
        let Some(Out::Bytes(_, bytes)) = answer.next() else { panic!("no prompt after {shown}") };
        shown.push_str(&text(bytes));
    }
    // With job control on, a shell gives each job a group of its own.
    done(home.ask("type", json!({"ask": answer.number, "text": format!("nohup sleep 60 >/dev/null 2>&1 & echo $! > '{file}'\r")})));
    let pid = pid_in(&file);
    // Safe: only asks.
    assert_eq!(unsafe { libc::getpgid(pid) }, pid);
    assert_eq!(home.door.stop("sam"), []);
    assert!(gone(pid));
    assert_eq!(end(answer), Out::Stopped);
}

/// Run by the test below: starts its successor in a session of its own, ends, and that one starts anew, without pause.
#[test]
#[ignore]
fn becomes_another() {
    let (Ok(beat), Ok(until)) = (std::env::var("BECOMES_IN"), std::env::var("BECOMES_UNTIL")) else { return };
    if std::time::SystemTime::UNIX_EPOCH.elapsed().unwrap().as_secs() > until.parse().unwrap() {
        return;
    }
    let _ = std::fs::write(beat, "");
    let mut again = Command::new(std::env::current_exe().unwrap());
    again.args(["becomes_another", "--exact", "--ignored"]);
    // Safe: this program has nothing it could leave half done.
    unsafe {
        if libc::fork() != 0 {
            libc::_exit(0);
        }
        libc::setsid();
    }
    panic!("{}", again.exec());
}

/// Its parent is gone before anybody looks, and only then it becomes the program that stays.
#[test]
fn one_that_ran_away_and_then_became_another_is_ended() {
    let home = Home::new();
    let (file, other) = (home.place.at("pid"), home.place.at("other"));
    let me = std::env::current_exe().unwrap().display().to_string();
    let away = r#"use POSIX; exit if fork; exit if fork; setsid; select undef, undef, undef, 0.2; open F, ">", $ARGV[0]; print F "$$\n"; close F; $ENV{SLEEPS_IN} = $ARGV[2]; exec $ARGV[1], "sleeps", "--exact", "--ignored""#;
    let answer = home.ask("run", json!({"program": "/bin/sh", "args": ["-c", "/usr/bin/perl -e \"$0\" \"$1\" \"$2\" \"$3\" > /dev/null 2>&1; exec sleep 60", away, file, me, other]}));
    let pid = pid_in(&file);
    assert_eq!(pid_in(&other), pid, "it is the other program now");
    home.door.stop("sam");
    until("all are gone", || home.door.left().is_empty());
    assert_eq!(end(answer), Out::Stopped);
    let away = !gone(pid);
    if away {
        // Safe: only a signal, to the one that this test started.
        unsafe { libc::kill(pid, libc::SIGKILL) };
    }
    assert!(!away, "it got away");
}

/// While it does, the system tells nobody its mark.
#[test]
fn one_that_becomes_another_without_pause_is_ended() {
    let place = Place::new();
    let (beat, end) = (place.at("beat"), std::time::SystemTime::UNIX_EPOCH.elapsed().unwrap().as_secs() + 60);
    let me = std::env::current_exe().unwrap().display().to_string();
    let home = Home::with(&[("BECOMES_UNTIL", &end.to_string())], KEPT);
    let since = Instant::now();
    let mut rounds = 0;
    while rounds < 40 && since.elapsed() < Duration::from_secs(30) {
        home.yes("sam");
        let line = format!("for n in 1 2 3 4 5 6 7 8; do BECOMES_IN='{beat}-{rounds}-'$n '{me}' becomes_another --exact --ignored > /dev/null 2>&1 & done; wait");
        let answer = home.shell(&line);
        until("they run", || (1..9).all(|n| there(format!("{beat}-{rounds}-{n}"))));
        home.door.stop("sam");
        until("all are gone", || home.door.left().is_empty());
        drop(answer);
        rounds += 1;
    }
    // The first time, a last write can still be on its way.
    for wait in [200, 1_500] {
        place.names().iter().filter(|name| name.starts_with("beat")).for_each(|name| drop(std::fs::remove_file(place.at(name))));
        std::thread::sleep(Duration::from_millis(wait));
    }
    let away: Vec<_> = place.names().into_iter().filter(|name| name.starts_with("beat")).collect();
    println!("{} of {} got away", away.len(), rounds * 8);
    assert_eq!(away, [""; 0]);
}

/// Run by the test below: becomes itself again, without pause.
#[test]
#[ignore]
fn becomes_itself() {
    let (Ok(file), Ok(until)) = (std::env::var("BECOMES_IN"), std::env::var("BECOMES_UNTIL")) else { return };
    if !there(&file) {
        std::fs::write(file, format!("{}\n", std::process::id())).unwrap();
    }
    if std::time::SystemTime::UNIX_EPOCH.elapsed().unwrap().as_secs() < until.parse().unwrap() {
        panic!("{}", Command::new(std::env::current_exe().unwrap()).args(["becomes_itself", "--exact", "--ignored"]).exec());
    }
}

/// A stop looks more than once, and whoever was seen once stays known. So here is a single look at eight that nobody saw before:
/// it has to find them all, or say that there may be more.
#[test]
fn no_look_takes_one_that_is_becoming_another_for_a_stranger() {
    let end = std::time::SystemTime::UNIX_EPOCH.elapsed().unwrap().as_secs() + 90;
    let home = Home::with(&[("BECOMES_UNTIL", &end.to_string())], KEPT);
    let me = std::env::current_exe().unwrap().display().to_string();
    let away = r#"use POSIX; for my $n (1 .. 8) { next if fork; setsid; exit if fork; $ENV{BECOMES_IN} = "$ARGV[0]-$n"; exec $ARGV[1], "becomes_itself", "--exact", "--ignored" } 1 while wait > 0"#;
    let (since, mut rounds, mut more, mut strangers) = (Instant::now(), 0, 0, 0);
    while rounds < 40 && since.elapsed() < Duration::from_secs(30) {
        home.yes("sam");
        let file = home.place.at(&format!("pid-{rounds}"));
        let answer = home.ask("run", json!({"program": "/bin/sh", "args": ["-c", "/usr/bin/perl -e \"$0\" \"$1\" \"$2\" > /dev/null 2>&1; exec sleep 90", away, file, me]}));
        let pids: Vec<_> = (1..9).map(|n| pid_in(&format!("{file}-{n}"))).collect();
        let left: Vec<_> = home.door.left().iter().map(|left| left.what["pid"].clone()).collect();
        let unseen = pids.iter().filter(|pid| !left.contains(&json!(pid))).count();
        let maybe = left.contains(&json!(0));
        more += usize::from(maybe);
        strangers += if maybe { 0 } else { unseen };
        home.door.stop("sam");
        until("all are gone", || home.door.left().is_empty());
        assert_eq!(crate::end(answer), Out::Stopped);
        // On the broken code a stop can leave one behind. Safe: only a signal, to those that this test started.
        pids.iter().filter(|pid| !gone(**pid)).for_each(|pid| drop(unsafe { libc::kill(*pid, libc::SIGKILL) }));
        rounds += 1;
    }
    println!("{} looks at new ones, {more} said there may be more, {strangers} taken for strangers", rounds * 8);
    assert_eq!(strangers, 0);
}

#[test]
fn one_persons_stop_leaves_the_other_alone() {
    let home = Home::new();
    home.yes("kim");
    let sams = home.shell("sleep 60");
    let kims = home.ask_as("kim", "run", json!({"program": "/bin/sh", "args": ["-c", "read line; echo $line"], "input": true}));
    until("both run", || home.door.left().iter().map(|left| &left.from.as_ref().unwrap().key).collect::<std::collections::BTreeSet<_>>().len() == 2);
    home.door.stop("sam");
    assert_eq!(end(sams), Out::Stopped);
    done(home.ask_as("kim", "type", json!({"ask": kims.number, "text": "fine\n"})));
    assert_eq!(all(kims, "output"), (b"fine\n".to_vec(), Out::Done(json!({"exit": 0}))));
}

#[test]
fn dropping_an_answer_or_the_door_stops_it() {
    let home = Home::new();
    let (one, two) = (home.place.at("one"), home.place.at("two"));
    let line = |file: &str| format!("echo $$ > '{file}'; sleep 60");
    let answer = home.shell(&line(&one));
    let pid = pid_in(&one);
    drop(answer);
    assert!(gone(pid));
    let answer = home.shell(&line(&two));
    let pid = pid_in(&two);
    drop(home.door);
    assert!(gone(pid));
    assert_eq!(end(answer), Out::Stopped);
}

/// Run by the tests below as a program of its own: it leaves its group and its parent behind.
#[test]
#[ignore]
fn runs_away() {
    let file = std::env::var("RUNS_AWAY").unwrap();
    // Safe: this program has nothing it could leave half done.
    unsafe {
        for _ in 0..2 {
            if libc::fork() != 0 {
                libc::_exit(0);
            }
            libc::setsid();
        }
        std::fs::write(file, format!("{}\n", libc::getpid())).unwrap();
        for fd in 0..3 {
            libc::close(fd);
        }
        libc::sleep(60);
        libc::_exit(0);
    }
}

#[test]
fn a_program_that_leaves_its_group_is_found_and_ended() {
    let file = std::env::temp_dir().join(format!("runs-away-{}", std::process::id()));
    let home = Home::with(&[("RUNS_AWAY", file.to_str().unwrap())], KEPT);
    let me = std::env::current_exe().unwrap();
    let answer = home.ask("run", json!({"program": me, "args": ["runs_away", "--exact", "--ignored"]}));
    end(answer);
    let pid = pid_in(file.to_str().unwrap());
    // It has a session, and so a group, of its own. Safe: only asks.
    assert_eq!(unsafe { libc::getsid(pid) }, pid);
    let told: Vec<_> = home.door.left().iter().map(|left| left.what["pid"].clone()).collect();
    assert_eq!(told, [json!(pid)]);
    let since = Instant::now();
    assert_eq!(home.door.stop("sam"), []);
    println!("stopped as a {}, in {:?}", home.door.can()["can"][0]["here"]["stopped_as_a"], since.elapsed());
    assert!(gone(pid));
    std::fs::remove_file(file).unwrap();
}

/// The honest limit. It leaves its group, its parent and its surroundings behind, so only a cgroup holds it for certain.
/// Otherwise it goes only when somebody happened to look before it hid.
#[test]
fn a_program_that_hides_every_trace() {
    let home = Home::new();
    let file = home.place.at("pid");
    let hide = r#"use POSIX; for (1, 2) { fork and exit; setsid } if (!$ENV{H}) { %ENV = (H => 1); exec "/usr/bin/perl", "-e", 'open F, ">", $ARGV[0]; print F "$$\n"; close F; close STDOUT; close STDERR; sleep 60', $ARGV[0] }"#;
    end(home.ask("run", json!({"program": "/usr/bin/perl", "args": ["-e", hide, file]})));
    let pid = pid_in(&file);
    let told = home.door.left().len();
    home.door.stop("sam");
    std::thread::sleep(Duration::from_millis(20));
    let how = home.door.can()["can"][0]["here"]["stopped_as_a"].clone();
    println!("held as a {how}: seen before the stop: {told}, gone after it: {}", gone(pid));
    assert!(told == 1 || (told == 0 && how != "cgroup"));
    assert_eq!(gone(pid), told == 1, "a stop ends what was told, and tells what it does not end");
    // Safe: only a signal, to the program this test started.
    unsafe { libc::kill(pid, libc::SIGKILL) };
}

/// "Delete everything? yes" is on the screen, and nobody pressed Enter yet.
#[test]
fn nothing_is_typed_by_a_stop_a_lost_answer_or_a_closed_door() {
    for way in ["stop", "lost answer", "stop everyone", "closed door"] {
        for round in 0..8 {
            let home = Home::new();
            let (ready, done_it) = (home.place.at("ready"), home.place.at("done"));
            // `read` only says yes after a real new line, and not after a hang-up.
            let line = format!("echo > '{ready}'; read x && echo \"$x\" > '{done_it}'");
            let mut answer = home.ask("terminal", json!({"program": "/bin/bash", "args": ["--norc", "-i"], "rows": 24, "columns": 80}));
            let mut shown = String::new();
            while !shown.contains("$ ") {
                let Some(Out::Bytes(_, bytes)) = answer.next() else { panic!("no prompt after {shown}") };
                shown.push_str(&text(bytes));
            }
            done(home.ask("type", json!({"ask": answer.number, "text": format!("sh -c '{}'\r", line.replace('\'', "'\\''"))})));
            until("it asks", || there(&ready));
            std::thread::sleep(Duration::from_millis(20));
            done(home.ask("type", json!({"ask": answer.number, "text": "yes"})));
            std::thread::sleep(Duration::from_millis(20));
            let Home { door, place, .. } = home;
            match way {
                "stop" => drop(door.stop("sam")),
                "lost answer" => drop(answer),
                "stop everyone" => drop(door.stop_everyone()),
                _ => drop(door),
            }
            std::thread::sleep(Duration::from_millis(30));
            assert!(!there(&done_it), "{way}, round {round}");
            drop(place);
        }
    }
}

/// A hundred wait for the end of a hundred others, each in a session of its own, with four hundred idle ones in between.
/// When those were ended one after the other, some would do their next step first.
#[test]
fn a_stop_is_no_reason_for_anybody_who_waits_for_another() {
    let home = Home::new();
    let many = r#"use POSIX; my (@r, @w); pipe($r[$_], $w[$_]) for 0..99;
        my @do = (sub { my $i = shift; $_ == $i or close $w[$_] for 0..99; syswrite STDOUT, "."; sleep 60 },
            (sub { close $_ for @r, @w; syswrite STDOUT, "."; sleep 60 }) x 4,
            sub { my $i = shift; close $_ for @w; syswrite STDOUT, "."; sysread $r[$i], my $x, 1; open my $f, ">", "$ARGV[0]/next-$i" });
        for my $do (@do) { for my $i (0..99) { next if fork; setsid; $do->($i); exit } }
        close $_ for @w; sleep 60"#;
    for _ in 0..12 {
        let next = home.place.at("next");
        std::fs::create_dir_all(&next).unwrap();
        home.yes("sam");
        let mut answer = home.ask("run", json!({"program": "/usr/bin/perl", "args": ["-e", many, next]}));
        let mut ready = 0;
        while ready < 600 {
            let Some(Out::Bytes("output", bytes)) = answer.next() else { panic!("only {ready} came") };
            ready += bytes.len();
        }
        home.door.stop("sam");
        until("all are gone", || home.door.left().is_empty());
        std::thread::sleep(Duration::from_millis(50));
        assert_eq!(std::fs::read_dir(&next).unwrap().count(), 0);
        assert_eq!(end(answer), Out::Stopped);
    }
}

/// The next question must not be answered by it.
#[test]
fn the_end_of_what_is_typed_presses_no_enter() {
    let home = Home::new();
    let (ready, asks, done_it) = (home.place.at("ready"), home.place.at("asks"), home.place.at("done"));
    let line = format!("echo > '{ready}'; cat; echo > '{asks}'; read x && echo > '{done_it}'");
    let answer = home.ask("terminal", json!({"program": "/bin/sh", "args": ["-c", line], "rows": 24, "columns": 80}));
    until("it reads", || there(&ready));
    done(home.ask("type", json!({"ask": answer.number, "end": true})));
    until("it asks", || there(&asks));
    std::thread::sleep(Duration::from_millis(200));
    assert!(!there(&done_it));
    home.door.stop("sam");
    assert_eq!(end(answer), Out::Stopped);
}

/// Hands that are slow to stop, and are asked before those with the programs. It gives a program time to act on what it
/// notices of a stop.
struct Dawdles;

impl Hand for Dawdles {
    fn can(&self) -> Vec<Can> {
        vec![]
    }

    fn act(&self, _: &Ask, _: &Value, _: &Arc<Work>) -> Result<Value, Out> {
        Ok(Value::Null)
    }

    fn stop(&self) -> Vec<Left> {
        std::thread::sleep(Duration::from_millis(50));
        vec![]
    }
}

/// Losing its reader ends `cat`, and the shell goes on to `rm`. The end of its input works like Enter for half a line.
#[test]
fn a_stop_is_no_reason_for_the_next_step() {
    for way in ["stop", "stop key", "lost answer", "closed page", "one ask", "the yes ran out"] {
        for half in [false, true] {
            let place = Place::new();
            let hands: Vec<Arc<dyn Hand>> = vec![Arc::new(Dawdles), Arc::new(programs(&[], place.0.clone()))];
            let home = Home::of(place, Checks { proof: Box::new(all_signed), rules: Box::new(|_, _| Rule::Go) }, hands);
            let until_then = std::time::SystemTime::now() + Duration::from_millis(400);
            home.give(Yes { until: if way == "the yes ran out" { Until::Time(until_then) } else { Until::Stopped }, ..anything("sam") });
            let (ready, landed) = (home.place.at("ready"), home.place.at("landed"));
            let mut answer = if half {
                let answer = home.ask("run", json!({"program": "/bin/sh", "input": true}));
                done(home.ask("type", json!({"ask": answer.number, "text": format!("echo > '{ready}'\n: > '{landed}'")})));
                answer
            } else {
                home.shell(&format!("echo > '{ready}'; cat /dev/zero; : > '{landed}'"))
            };
            until("it has begun", || there(&ready));
            match way {
                "stop" => drop(home.door.stop("sam")),
                "stop key" => home.door.stopper().now(),
                "closed page" => drop(home.door.gone(&home.page("sam"))),
                "one ask" => drop(home.door.stop_one(&home.page("sam"), answer.number)),
                _ => {}
            }
            if way != "lost answer" {
                assert_eq!(answer.by_ref().last(), Some(Out::Stopped));
            }
            drop(answer);
            until("it is gone", || home.door.left().is_empty());
            assert!(!there(&landed), "{way}, half a line: {half}");
        }
    }
}

/// "Programs only in the project folder."
#[test]
fn a_program_starts_in_the_folder_the_rules_were_told() {
    use std::os::unix::fs::symlink;
    let ways = |home: &Home, folder: &str| {
        let plain = home.ask("run", json!({"program": "pwd", "args": ["-P"], "folder": folder}));
        let screen = home.ask("terminal", json!({"program": "pwd", "args": ["-P"], "folder": folder, "rows": 24, "columns": 80}));
        [plain, screen].map(|answer| all(answer, "output"))
    };
    let make = || {
        let place = Place::new();
        ["project", "secret"].iter().for_each(|name| std::fs::create_dir(place.0.join(name)).unwrap());
        let hands: Vec<Arc<dyn Hand>> = vec![Arc::new(programs(&[("HOME", &place.at("secret"))], place.0.clone()))];
        (place, hands)
    };
    let (place, hands) = make();
    symlink(place.0.join("secret"), place.0.join("project/link")).unwrap();
    let only = place.0.join("project");
    let rules = move |_: &Ask, touches: &Value| {
        if touches["folder"].as_str().unwrap().starts_with(only.to_str().unwrap()) { Rule::Go } else { Rule::No("Only in the project.".into()) }
    };
    let home = Home::of(place, Checks { proof: Box::new(all_signed), rules: Box::new(rules) }, hands);
    home.yes("sam");
    let project = home.place.at("project");
    for (out, _) in ways(&home, &project) {
        assert_eq!(text(out).trim(), project);
    }
    for folder in ["secret", "project/../secret", "project/link"] {
        for (out, end) in ways(&home, &home.place.at(folder)) {
            assert_eq!((text(out), end), (String::new(), Out::Refused("Only in the project.".into())), "{folder}");
        }
    }
    // Between the rules' answer and the start it is turned into a link, or taken away.
    for gone in [false, true] {
        let (place, hands) = make();
        let (project, secret) = (place.0.join("project"), place.0.join("secret"));
        let rules = move |_: &Ask, _: &Value| {
            std::fs::remove_dir(&project).unwrap();
            if !gone {
                symlink(&secret, &project).unwrap();
            }
            Rule::Go
        };
        let home = Home::of(place, Checks { proof: Box::new(all_signed), rules: Box::new(rules) }, hands);
        home.yes("sam");
        let project = home.place.at("project");
        for (action, body) in [("run", json!({"program": "pwd", "folder": project})), ("terminal", json!({"program": "pwd", "folder": project, "rows": 24, "columns": 80}))] {
            let _ = std::fs::remove_file(&project);
            std::fs::create_dir_all(&project).unwrap();
            let (out, end) = all(home.ask(action, body), "output");
            assert!(out.is_empty() && matches!(end, Out::Failed(_)), "{action}, gone: {gone}: {} {end:?}", text(out));
        }
    }
}

/// Run by the test below as a program of its own.
#[test]
#[ignore]
fn sleeps() {
    if let Ok(file) = std::env::var("SLEEPS_IN") {
        std::fs::write(file, format!("{}\n", std::process::id())).unwrap();
    }
    std::thread::sleep(Duration::from_secs(60));
}

/// A guest can write their mark where the owner's own programs get it, such as a shell's start-up file.
#[test]
fn a_mark_on_somebody_elses_program_counts_for_nothing() {
    let home = Home::new();
    let file = home.place.at("mark");
    let answer = home.shell(&format!("echo $XDIVE_STARTED_BY > '{file}'; sleep 60"));
    until("it told its mark", || std::fs::read_to_string(&file).is_ok_and(|text| text.ends_with('\n')));
    let mark = std::fs::read_to_string(&file).unwrap();
    let mut owners = Command::new(std::env::current_exe().unwrap());
    owners.args(["sleeps", "--exact", "--ignored"]).env("XDIVE_STARTED_BY", mark.trim()).stdout(Stdio::null()).process_group(0);
    let mut owners = owners.spawn().unwrap();
    std::thread::sleep(Duration::from_millis(100));
    let pid = owners.id();
    assert!(!home.door.left().iter().any(|left| left.what["pid"] == json!(pid)));
    home.door.stop("sam");
    assert_eq!(end(answer), Out::Stopped);
    std::thread::sleep(Duration::from_millis(20));
    let still = owners.try_wait().unwrap();
    owners.kill().unwrap();
    owners.wait().unwrap();
    assert_eq!(still, None);
}

/// It has a group of its own and no mark, so only its parent tells whose it is.
#[test]
fn a_child_is_known_by_its_parent() {
    // Many times, because its parent goes in the same stop, and must not go before it was seen.
    let took: Vec<_> = (0..20).map(|round| a_child_alone(&Home::new(), round == 0)).collect();
    // On a Mac the child often misses the first signal, and waiting for a second search takes half a second. One can also
    // be slow because the computer is.
    assert!(took.iter().filter(|took| **took > Duration::from_millis(400)).count() < 4, "{took:?}");
}

/// How long its stop took.
fn a_child_alone(home: &Home, look: bool) -> Duration {
    let file = home.place.at("pid");
    let alone = r#"setpgrp; %ENV = (); exec "/bin/sh", "-c", "echo \$\$ > '$ARGV[0]'; exec sleep 60""#;
    let answer = home.ask("run", json!({"program": "/bin/sh", "args": ["-c", "/usr/bin/perl -e \"$0\" \"$1\" & wait", alone, file]}));
    let pid = pid_in(&file);
    // Safe: only asks.
    assert_eq!(unsafe { libc::getpgid(pid) }, pid);
    // Whoever was seen once stays known, so mostly the stop is the first to look. It can also be this far before the door
    // has written down that it started.
    until("it is seen", || !look || home.door.left().iter().any(|left| left.what["pid"] == json!(pid)));
    let since = Instant::now();
    assert_eq!(home.door.stop("sam"), []);
    let took = since.elapsed();
    assert!(gone(pid));
    assert_eq!(end(answer), Out::Stopped);
    took
}

/// One that is over is reaped and forgotten. Otherwise each one ever run would stay in the system's list and in memory.
#[test]
fn nothing_is_left_of_a_program_that_ended() {
    let home = Home::new();
    let pids: Vec<i32> = (0..20).map(|_| text(all(home.shell("echo $$"), "output").0).trim().parse().unwrap()).collect();
    // Safe: signal 0 only asks. It finds one that ended and was not reaped too.
    let there = || pids.iter().filter(|pid| unsafe { libc::kill(**pid, 0) } == 0).count();
    until("they are reaped", || there() == 0);
}

/// Two guests start programs at the same moment. Neither may hold on to the other's pipes.
#[test]
fn programs_hold_nothing_of_each_other() {
    let home = Home::new();
    home.yes("kim");
    // One of this service's own that was never marked "not to inherit", as a library can leave behind.
    // Safe: a plain copy of a descriptor, closed below.
    let own = unsafe { libc::fcntl(1, libc::F_DUPFD, 200) };
    let seen = Mutex::new(Vec::new());
    std::thread::scope(|scope| {
        for guest in ["sam", "kim", "sam", "kim", "sam", "kim", "sam", "kim"] {
            let (home, seen) = (&home, &seen);
            scope.spawn(move || {
                for _ in 0..25 {
                    let (names, _) = all(home.ask_as(guest, "run", json!({"program": "ls", "args": ["/dev/fd/"]})), "output");
                    // `ls` itself opens one or two.
                    seen.lock().unwrap().extend(text(names).lines().filter_map(|line| line.parse::<u32>().ok()).filter(|n| *n > 4));
                }
            });
        }
    });
    unsafe { libc::close(own) };
    assert_eq!(*seen.lock().unwrap(), [0u32; 0]);
}

#[cfg(target_os = "linux")]
mod on_linux {
    use super::*;

    /// Run by the test below as programs of their own.
    #[test]
    #[ignore]
    fn hides() {
        // Safe: this program has nothing it could leave half done.
        unsafe {
            if libc::fork() != 0 {
                libc::_exit(0);
            }
            std::fs::write(std::env::var("HIDES_IN").unwrap(), format!("{}\n", libc::getpid())).unwrap();
            for fd in 0..3 {
                libc::close(fd);
            }
            match std::env::var("HIDES_BY").unwrap().as_str() {
                "name" => drop(libc::prctl(libc::PR_SET_NAME, c"\xff\xfe".as_ptr())),
                _ => {
                    std::thread::spawn(|| std::thread::sleep(Duration::from_secs(60)));
                    libc::syscall(libc::SYS_exit, 0);
                }
            }
            libc::sleep(60);
        }
    }

    /// It starts its successor and ends, without pause. Only the mark tells whose each one is, and it can be gone between
    /// two looks at the same one.
    #[test]
    fn one_that_is_always_somebody_else_is_ended() {
        let next = r#"use POSIX; $SIG{CHLD} = "IGNORE"; my ($file, $again) = @ARGV; my $n = 0; my $end = time + 20;
            while (time < $end) { fork and POSIX::_exit(0); setsid; if ($n++ % 9 == 0) { open F, ">", $file; print F rand; close F } exec $^X, "-e", $again, $file, $again if $again }"#;
        let home = Home::new();
        for (how, again, rounds) in [("forks", "", 150), ("starts anew", next, 50)] {
            let mut away = 0;
            for round in 0..rounds {
                home.yes("sam");
                let beat = home.place.at(&format!("beat {how} {round}"));
                let answer = home.ask("run", json!({"program": "/usr/bin/perl", "args": ["-e", next, beat, again]}));
                until("it runs", || there(&beat));
                std::thread::sleep(Duration::from_millis(5));
                home.door.stop("sam");
                until("all are gone", || home.door.left().is_empty());
                // The first time, a last write can still be on its way.
                away += u32::from((0..2).all(|_| {
                    let _ = std::fs::remove_file(&beat);
                    std::thread::sleep(Duration::from_millis(50));
                    there(&beat)
                }));
                drop(answer);
            }
            println!("{how}: {away} of {rounds} got away");
            assert_eq!(away, 0, "{how}");
        }
    }

    #[test]
    fn a_program_cannot_hide_behind_an_odd_name_or_a_dead_first_thread() {
        // Five times the thread: one that stays behind in a frozen cgroup does so only 3 of 4 times.
        for by in ["name"].into_iter().chain(["first thread"; 5]) {
            let place = Place::new();
            let file = place.at("pid");
            let home = Home::with(&[("HIDES_BY", by), ("HIDES_IN", &file)], KEPT);
            let me = std::env::current_exe().unwrap();
            assert!(matches!(end(home.ask("run", json!({"program": me, "args": ["on_linux::hides", "--exact", "--ignored"]}))), Out::Done(_)));
            let pid = pid_in(&file);
            until("only it is left", || home.door.left().len() == 1);
            home.door.stop("sam");
            until("it is gone", || !there(format!("/proc/{pid}/task")) || gone(pid) && std::fs::read_dir(format!("/proc/{pid}/task")).map_or(0, |all| all.count()) < 2);
        }
    }
}
