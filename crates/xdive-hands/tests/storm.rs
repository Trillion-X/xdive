//! In a file of its own, so that nothing else is being tried beside it.
#![cfg(target_os = "linux")]

mod common;

use common::*;
use serde_json::json;
use std::sync::Mutex;
use std::time::{Duration, Instant};
use xdive_hands::*;

/// One at a time: what they do to the computer would disturb the other.
static ALONE: Mutex<()> = Mutex::new(());

/// How many programs and threads this user can have, for this program.
fn room(most: Option<libc::rlim_t>) {
    // Safe: only sets numbers of this program.
    unsafe {
        let mut limit: libc::rlimit = std::mem::zeroed();
        libc::getrlimit(libc::RLIMIT_NPROC, &mut limit);
        limit.rlim_cur = most.unwrap_or(limit.rlim_max);
        assert_eq!(libc::setrlimit(libc::RLIMIT_NPROC, &limit), 0);
    }
}

#[test]
fn a_stop_needs_no_room_for_one_more_thread() {
    let _alone = ALONE.lock().unwrap_or_else(|e| e.into_inner());
    for (room_again, key) in [(true, false), (false, false), (false, true)] {
        let home = Home::new();
        let sams = home.shell("sleep 600");
        until("it runs", || !home.door.left().is_empty());
        let since = Instant::now();
        let left = std::thread::scope(|scope| {
            if room_again {
                scope.spawn(|| {
                    std::thread::sleep(Duration::from_millis(200));
                    room(None);
                });
            }
            room(Some(1));
            if key {
                home.door.stopper().now();
                return Vec::new();
            }
            home.door.stop("sam")
        });
        assert!(since.elapsed() < Duration::from_secs(3), "{:?}", since.elapsed());
        assert_eq!(left.is_empty(), room_again || key, "{left:?}");
        // Without room the door's own thread ends it.
        until("it is gone", || home.door.left().is_empty());
        room(None);
        assert_eq!(end(sams), Out::Stopped);
    }
}

/// Each one of them starts more, all in sessions of their own. The shell sets how many there can be.
#[test]
fn a_storm_of_programs_holds_up_no_stop() {
    let _alone = ALONE.lock().unwrap_or_else(|e| e.into_inner());
    let home = Home::new();
    home.yes("kim");
    let kims = home.ask_as("kim", "run", json!({"program": "sleep", "args": ["600"]}));
    until("it runs", || !home.door.left().is_empty());
    let kims_pid = home.door.left()[0].what["pid"].as_i64().unwrap() as i32;
    let storm = r#"ulimit -u 2000; exec perl -e 'use POSIX; my $end = time + 60; while (time < $end) { my $p = fork; if (defined $p && !$p) { setsid } select undef, undef, undef, 0.002 unless defined $p }'"#;
    let sams = home.ask("run", json!({"program": "/bin/bash", "args": ["-c", storm]}));
    let perls = || std::fs::read_dir("/proc").unwrap().flatten().filter(|entry| std::fs::read(entry.path().join("comm")).is_ok_and(|name| name == b"perl\n")).count();
    until("it storms", || perls() > 1_000);
    let begun = Instant::now();
    let left = home.door.stop("sam");
    let sam = begun.elapsed();
    let since = Instant::now();
    let still = home.door.stop("kim");
    let kim = since.elapsed();
    assert!(gone(kims_pid) || still.iter().any(|left| left.from.as_ref().unwrap().key == "kim"), "{still:?}");
    println!("stopping Sam took {sam:?} and named {}, stopping Kim {kim:?}; {} are there", left.len(), perls());
    assert!(sam < Duration::from_secs(3) && kim < Duration::from_secs(3), "{sam:?} {kim:?}");
    // The door's own thread goes on.
    until("all are gone", || perls() == 0 && gone(kims_pid));
    println!("all gone after {:?}", begun.elapsed());
    assert_eq!((end(sams), end(kims)), (Out::Stopped, Out::Stopped));
}
