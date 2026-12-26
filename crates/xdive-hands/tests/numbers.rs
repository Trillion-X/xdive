//! Measures. Small ones with every `cargo test`, the real ones on their own: `cargo test --release --test numbers -- --ignored --nocapture --test-threads 1`
#![cfg(unix)]
mod common;

use common::*;
use serde_json::json;
use ring::digest::{Context, SHA256};
use std::os::unix::fs::FileExt;
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use xdive_hands::Out;

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos() as u64
}

fn number(file: &std::fs::File, at: u64) -> u64 {
    let mut bytes = [0; 8];
    file.read_exact_at(&mut bytes, at * 8).unwrap();
    u64::from_le_bytes(bytes)
}

/// Run by the test below as a program of its own: starts the next one, then writes down again and again that it lives.
#[test]
#[ignore]
#[allow(clippy::zombie_processes)]
fn lives() {
    let Ok(file) = std::env::var("LIVES_IN") else { return };
    let level: u64 = std::env::var("LEVEL").map_or(0, |level| level.parse().unwrap());
    if std::env::var("RUNS_AWAY").is_ok() {
        for _ in 0..2 {
            // Safe: this program has nothing it could leave half done.
            unsafe {
                if libc::fork() != 0 {
                    libc::_exit(0);
                }
                libc::setsid();
            }
        }
    }
    if level < 2 {
        let me = std::env::current_exe().unwrap();
        Command::new(me).args(["lives", "--exact", "--ignored"]).env("LEVEL", (level + 1).to_string()).spawn().unwrap();
    }
    let file = std::fs::OpenOptions::new().write(true).open(file).unwrap();
    file.write_all_at(&u64::from(std::process::id()).to_le_bytes(), (level + 3) * 8).unwrap();
    loop {
        file.write_all_at(&now().to_le_bytes(), level * 8).unwrap();
        std::thread::sleep(Duration::from_micros(100));
    }
}

fn show(what: &str, mut times: Vec<Duration>) -> Duration {
    times.sort();
    println!("{what}: middle {:?}, worst {:?}, of {}", times[times.len() / 2], times[times.len() - 1], times.len());
    times[times.len() - 1]
}

#[test]
fn three_generations_go_together() {
    three_generations(5, false);
}

#[test]
#[ignore]
fn three_generations_are_gone_after_a_stop() {
    let (last_sign, gone) = three_generations(100, false);
    assert!(last_sign < Duration::from_millis(50), "{last_sign:?}");
    // A dead one can stand in the system's list for longer on a busy computer, but not for longer than a stop may take.
    assert!(gone < Duration::from_millis(1_250), "{gone:?}");
}

/// The system starts a program before it tells the door which one it is. A stop in between has to wait for that, and on a busy
/// computer that takes longer.
#[test]
#[ignore]
fn three_generations_are_gone_after_a_stop_while_they_are_started() {
    let (last_sign, gone) = three_generations(100, true);
    assert!(last_sign < Duration::from_millis(1_250) && gone < Duration::from_millis(1_250), "{last_sign:?} {gone:?}");
}

/// The longest until any of them did nothing more after a stop, and until all were gone from the system's list.
/// `starting`: the stop comes as soon as they live, also when the door doesn't know yet which program it started.
fn three_generations(times: u32, starting: bool) -> (Duration, Duration) {
    let mut longest = (Duration::ZERO, Duration::ZERO);
    let place = Place::new();
    let path = place.put("lives", [0u8; 48]);
    let home = Home::with(&[("LIVES_IN", &path)], KEPT);
    let me = std::env::current_exe().unwrap();
    let file = std::fs::File::open(&path).unwrap();
    println!("stopped as a {}", home.door.can()["can"][0]["here"]["stopped_as_a"]);
    for key in [false, true] {
        let (mut last_sign, mut returned, mut all_gone) = (Vec::new(), Vec::new(), Vec::new());
        for _ in 0..times {
            place.put("lives", [0u8; 48]);
            home.yes("sam");
            let answer = home.ask("run", json!({"program": me, "args": ["lives", "--exact", "--ignored"]}));
            until("all three live", || (0..6).all(|at| number(&file, at) > 0));
            if !starting {
                until("the door knows it", || !home.door.left().is_empty());
            }
            let pids: Vec<i32> = (3..6).map(|at| number(&file, at) as i32).collect();
            let (since, at) = (Instant::now(), now());
            if key {
                home.door.stopper().now();
            } else {
                assert_eq!(home.door.stop("sam"), []);
            }
            returned.push(since.elapsed());
            // The first is ours to reap, the others are the system's.
            // Safe: signal 0 only asks.
            until("all are gone", || pids.iter().all(|pid| unsafe { libc::kill(*pid, 0) } != 0));
            all_gone.push(since.elapsed());
            let last = (0..3).map(|at| number(&file, at)).max().unwrap();
            last_sign.push(Duration::from_nanos(last.saturating_sub(at)));
            assert_eq!(end(answer), Out::Stopped);
            std::thread::sleep(Duration::from_millis(2));
            assert_eq!((0..3).map(|at| number(&file, at)).max().unwrap(), last);
        }
        let how = if key { "stop everyone, from the stop key" } else { "stop one person" };
        show(&format!("{how}: the call came back"), returned);
        longest.0 = longest.0.max(show(&format!("{how}: last sign of life"), last_sign));
        longest.1 = longest.1.max(show(&format!("{how}: gone from the system's list"), all_gone));
    }
    longest
}

#[test]
#[ignore]
fn one_that_ran_away_is_gone_after_a_stop() {
    let place = Place::new();
    let path = place.put("lives", [0u8; 48]);
    let home = Home::with(&[("LIVES_IN", &path), ("RUNS_AWAY", "1"), ("LEVEL", "2")], KEPT);
    let me = std::env::current_exe().unwrap();
    let file = std::fs::File::open(&path).unwrap();
    let (mut last_sign, mut all_gone) = (Vec::new(), Vec::new());
    for _ in 0..100 {
        place.put("lives", [0u8; 48]);
        home.yes("sam");
        let answer = home.ask("run", json!({"program": me, "args": ["lives", "--exact", "--ignored"]}));
        until("it lives", || number(&file, 2) > 0 && number(&file, 5) > 0);
        let pid = number(&file, 5) as i32;
        let (since, at) = (Instant::now(), now());
        assert_eq!(home.door.stop("sam"), []);
        // Safe: signal 0 only asks.
        until("it is gone", || unsafe { libc::kill(pid, 0) } != 0);
        all_gone.push(since.elapsed());
        last_sign.push(Duration::from_nanos(number(&file, 2).saturating_sub(at)));
        drop(answer);
    }
    println!("stopped as a {}", home.door.can()["can"][0]["here"]["stopped_as_a"]);
    show("one that left its group and its parent: last sign of life", last_sign);
    show("one that left its group and its parent: gone from the system's list", all_gone);
}

/// The most this program ever held, in MB.
fn most_memory() -> f64 {
    // On Linux the other way also counts what the program before this one held.
    if let Ok(text) = std::fs::read_to_string("/proc/self/status") {
        let line = text.lines().find_map(|line| line.strip_prefix("VmHWM:")).unwrap();
        return line.trim().trim_end_matches(" kB").parse::<f64>().unwrap() * 1024.0 / 1e6;
    }
    // Safe: it fills in a struct of ours.
    let used = unsafe {
        let mut used: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut used);
        used
    };
    used.ru_maxrss as f64 / 1e6
}

/// No two pieces are alike.
fn piece(n: u64) -> Vec<u8> {
    (0..8_192u64).flat_map(|word| (n << 32 | word).wrapping_mul(0x9E37_79B9_7F4A_7C15).to_le_bytes()).collect()
}

fn hex(hash: Context) -> String {
    hash.finish().as_ref().iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Sends that many pieces into a file. The page has to say first what will come, so it goes through them twice.
fn send(home: &Home, path: &str, pieces: u64) -> String {
    let mut hash = Context::new(&SHA256);
    (0..pieces).for_each(|n| hash.update(&piece(n)));
    let sha256 = hex(hash);
    let answer = home.ask("write", json!({"path": path, "bytes": pieces * 65_536, "sha256": sha256}));
    for n in 0..pieces {
        home.door.feed(&home.page("sam"), answer.number, piece(n)).unwrap();
    }
    assert_eq!(done(answer)["sha256"], sha256);
    sha256
}

fn hash_of(answer: xdive_hands::Answer, name: &str) -> (u64, String, Out) {
    let (mut hash, mut bytes, mut last) = (Context::new(&SHA256), 0, None);
    for out in answer {
        match out {
            Out::Bytes(of, piece) if of == name => { hash.update(&piece); bytes += piece.len() as u64 }
            out => last = Some(out),
        }
    }
    (bytes, hex(hash), last.unwrap())
}

#[test]
fn a_big_file_never_sits_in_memory() {
    through(1_024);
}

#[test]
#[ignore]
fn two_gigabytes_in_and_out() {
    through(32_768);
}

fn through(pieces: u64) {
    let home = Home::with(&[], 5 << 30);
    let path = home.place.at("big");
    println!("before: {:.1} MB", most_memory());
    let whole = pieces * 65_536;

    let since = Instant::now();
    let sent = send(&home, &path, pieces);
    println!("{whole} bytes in, {:?}, at most {:.1} MB, sha256 {sent}", since.elapsed(), most_memory());

    let since = Instant::now();
    let (bytes, came, last) = hash_of(home.ask("read", json!({"path": path})), "file");
    assert_eq!((bytes, &came), (whole, &sent));
    assert_eq!(last, Out::Done(json!({"bytes": whole, "sha256": sent})));
    println!("the same out, {:?}, at most {:.1} MB, sha256 {came}", since.elapsed(), most_memory());

    let since = Instant::now();
    let words = done(home.ask("change", json!({"path": path, "old": String::from_utf8_lossy(&[0; 8]), "new": "changed!"})));
    let undone = done(home.ask("undo", json!({"undo": words["undo"]})));
    assert_eq!(undone["there"], true);
    println!("one place in it changed and put back, {:?}, at most {:.1} MB", since.elapsed(), most_memory());

    let since = Instant::now();
    let (bytes, came, _) = hash_of(home.ask("run", json!({"program": "cat", "args": [path]})), "output");
    assert_eq!((bytes, &came), (whole, &sent));
    println!("out through a program, {:?}, at most {:.1} MB", since.elapsed(), most_memory());
    assert!(most_memory() < 50.0);
}
