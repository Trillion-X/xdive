//! The service sleeps until somebody ends it, and then it ends at once.

use std::fs;
use std::io::{BufRead, BufReader};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// A service with a home of its own, that ends when its stdin closes, like the one the app starts.
fn a_service(name: &str) -> Child {
    let home = std::env::temp_dir().join(format!("xdive-stops-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&home);
    fs::create_dir_all(&home).unwrap();
    let mut service = Command::new(env!("CARGO_BIN_EXE_xdive-service"))
        .args(["serve", "--port", "0", "--socket"])
        .arg(home.join("c.sock"))
        .env_clear()
        .env("HOME", &home)
        .env("PATH", "/usr/bin:/bin")
        .env("XDIVE_EXIT_WITH_APP", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut ready = String::new();
    BufReader::new(service.stdout.take().unwrap()).read_line(&mut ready).unwrap();
    assert!(ready.contains("\"ready\""), "{ready}");
    service
}

fn ends(mut service: Child) {
    let since = Instant::now();
    loop {
        if let Some(how) = service.try_wait().unwrap() {
            return assert!(how.success(), "it ends by itself, not by the signal: {how}");
        }
        if since.elapsed() > Duration::from_secs(20) {
            let _ = service.kill();
            panic!("it goes on");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn it_ends_by_a_signal() {
    for signal in [libc::SIGTERM, libc::SIGINT] {
        let service = a_service(&format!("signal-{signal}"));
        assert_eq!(unsafe { libc::kill(service.id() as i32, signal) }, 0);
        ends(service);
    }
}

#[test]
fn it_ends_with_the_app() {
    let mut service = a_service("app");
    drop(service.stdin.take());
    ends(service);
}

/// It woke 40 times a second only to ask whether it's over.
#[cfg(target_os = "linux")]
#[test]
fn its_first_thread_sleeps_until_then() {
    let service = a_service("sleeps");
    let woke = || -> u64 {
        let all = fs::read_to_string(format!("/proc/{0}/task/{0}/status", service.id())).unwrap();
        all.lines().find_map(|line| line.strip_prefix("voluntary_ctxt_switches:")).unwrap().trim().parse().unwrap()
    };
    std::thread::sleep(Duration::from_millis(500));
    let before = woke();
    std::thread::sleep(Duration::from_secs(2));
    let times = woke() - before;
    ends_after_all(service);
    assert!(times < 5, "it woke {times} times in 2 seconds");
}

#[cfg(target_os = "linux")]
fn ends_after_all(mut service: Child) {
    drop(service.stdin.take());
    ends(service);
}
