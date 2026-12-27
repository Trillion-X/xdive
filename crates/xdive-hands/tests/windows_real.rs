//! Real Windows integration tests for C4 (door, job objects, ConPTY, files) and C7 (registry, starts).
#![cfg(windows)]
mod common;

use common::*;
use serde_json::{json, Value};
use std::collections::hash_map::DefaultHasher;
use std::fs;
use std::hash::{Hash, Hasher};
use std::os::windows::fs::FileExt;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use windows_sys::Win32::Foundation::{CloseHandle, STILL_ACTIVE};
use windows_sys::Win32::System::Threading::{GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION};
use xdive_hands::starts::{Here, Seal, Starts};
use xdive_hands::Out;

fn text(bytes: Vec<u8>) -> String {
    String::from_utf8_lossy(&bytes).into_owned()
}

fn now_ns() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos() as u64
}

fn read_u64(file: &fs::File, slot: u64) -> u64 {
    let mut buf = [0u8; 8];
    file.seek_read(&mut buf, slot * 8).unwrap();
    u64::from_le_bytes(buf)
}

fn pid_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    // Safe: handle is checked and closed before return.
    unsafe {
        let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if h.is_null() {
            return false;
        }
        let mut code = 0u32;
        let ok = GetExitCodeProcess(h, &mut code);
        CloseHandle(h);
        ok != 0 && code == STILL_ACTIVE as u32
    }
}

/// Helper sub-process for `windows_job_object_kills_three_generations_fast`.
#[test]
#[ignore]
fn win_lives() {
    let Ok(file) = std::env::var("WIN_LIVES_IN") else { return };
    let level: u64 = std::env::var("WIN_LEVEL").map_or(0, |v| v.parse().unwrap());
    if level < 2 {
        let me = std::env::current_exe().unwrap();
        Command::new(me)
            .args(["win_lives", "--exact", "--ignored"])
            .env("WIN_LEVEL", (level + 1).to_string())
            .spawn()
            .unwrap();
    }
    let f = fs::OpenOptions::new().read(true).write(true).open(file).unwrap();
    f.seek_write(&u64::from(std::process::id()).to_le_bytes(), (level + 3) * 8).unwrap();
    loop {
        f.seek_write(&now_ns().to_le_bytes(), level * 8).unwrap();
        std::thread::sleep(Duration::from_micros(200));
    }
}

#[test]
fn windows_programs_run_output_exit_code_and_env_isolation() {
    std::env::set_var("XDIVE_WIN_SECRET_TOKEN", "never-leak-this");
    let home = Home::with(&[("GIVEN_WIN", "yes_win")], KEPT);

    let (out, end_out) = all(home.shell("echo hello_win & echo bad_win 1>&2 & exit /b 3"), "output");
    assert!(text(out).contains("hello_win"));
    assert_eq!(end_out, Out::Done(json!({"exit": 3})));

    let (env_out, env_end) = all(home.shell("set"), "output");
    let env_text = text(env_out);
    assert_eq!(env_end, Out::Done(json!({"exit": 0})));
    assert!(env_text.contains("GIVEN_WIN=yes_win"), "{env_text}");
    assert!(!env_text.contains("never-leak-this"), "leaked host secret env: {env_text}");

    assert!(why(home.ask("run", json!({"program": "no-such-win-exe-xyz"}))).contains("did not start"));
    assert!(why(home.ask("run", json!({"program": "cmd.exe", "folder": "relative"}))).contains("full path"));
}

#[test]
fn windows_job_object_kills_three_generations_fast() {
    let place = Place::new();
    let path = place.put("lives", [0u8; 48]);
    let plain_path = path.strip_prefix(r"\\?\").unwrap_or(&path).to_string();
    let home = Home::with(&[("WIN_LIVES_IN", &plain_path)], KEPT);
    let me = std::env::current_exe().unwrap();
    let file = fs::File::open(&path).unwrap();

    assert_eq!(home.door.can()["can"][0]["here"]["stopped_as_a"], "job object");

    for use_key in [false, true] {
        let mut worst_sign = Duration::ZERO;
        let mut worst_gone = Duration::ZERO;
        for _ in 0..5 {
            place.put("lives", [0u8; 48]);
            home.yes("sam");
            let answer = home.ask("run", json!({"program": me, "args": ["win_lives", "--exact", "--ignored"]}));
            until("all three generations live", || (0..6).all(|slot| read_u64(&file, slot) > 0));
            until("door sees job", || !home.door.left().is_empty());
            let pids: Vec<u32> = (3..6).map(|slot| read_u64(&file, slot) as u32).collect();
            let (since, at_ns) = (Instant::now(), now_ns());
            if use_key {
                home.door.stopper().now();
            } else {
                assert_eq!(home.door.stop("sam"), []);
            }
            until("all three pids dead", || pids.iter().all(|pid| !pid_alive(*pid)));
            let gone_in = since.elapsed();
            let last_ns = (0..3).map(|slot| read_u64(&file, slot)).max().unwrap();
            let sign_after = Duration::from_nanos(last_ns.saturating_sub(at_ns));
            assert_eq!(end(answer), Out::Stopped);
            std::thread::sleep(Duration::from_millis(5));
            assert_eq!((0..3).map(|slot| read_u64(&file, slot)).max().unwrap(), last_ns, "process wrote after stop");
            worst_sign = worst_sign.max(sign_after);
            worst_gone = worst_gone.max(gone_in);
        }
        println!(
            "windows job object (stop_key={use_key}): worst last_sign={worst_sign:?}, worst gone={worst_gone:?}"
        );
        assert!(worst_sign < Duration::from_millis(50), "last sign {worst_sign:?}");
        assert!(worst_gone < Duration::from_millis(1_250), "gone {worst_gone:?}");
    }
}

#[test]
fn windows_terminal_conpty_type_resize_and_stop() {
    let home = Home::new();
    let mut answer = home.ask("terminal", json!({"program": "cmd.exe", "rows": 24, "columns": 80}));
    let number = answer.number;
    until("terminal live", || !home.door.left().is_empty());
    done(home.ask("resize", json!({"ask": number, "rows": 40, "columns": 120})));
    done(home.ask("type", json!({"ask": number, "text": "echo XDIVE_PTY_MARKER_42\r\n"})));
    let deadline = Instant::now() + Duration::from_secs(15);
    let mut seen = String::new();
    while !seen.contains("XDIVE_PTY_MARKER_42") && Instant::now() < deadline {
        match answer.next() {
            Some(Out::Bytes("output", bytes)) => seen.push_str(&text(bytes)),
            Some(Out::Words(_)) => {}
            other => panic!("terminal ended before marker: {other:?} after {seen}"),
        }
    }
    assert!(seen.contains("XDIVE_PTY_MARKER_42"), "saw: {seen}");
    assert_eq!(home.door.stop("sam"), []);
    assert_eq!(end(answer), Out::Stopped);
    until("terminal family gone", || home.door.left().is_empty());
}

/// Proves the C13 ConPTY spawn-race gap is closed: a terminal program that immediately spawns grandchildren
/// on instruction 0 is already inside the Job Object before its main thread resumes, so Stop kills all 3.
#[test]
fn windows_terminal_conpty_job_object_closes_spawn_race() {
    let place = Place::new();
    let path = place.put("lives-pty", [0u8; 48]);
    let plain_path = path.strip_prefix(r"\\?\").unwrap_or(&path).to_string();
    let home = Home::with(&[("WIN_LIVES_IN", &plain_path)], KEPT);
    let me = std::env::current_exe().unwrap();
    let file = fs::File::open(&path).unwrap();

    let answer = home.ask(
        "terminal",
        json!({"program": me, "args": ["win_lives", "--exact", "--ignored"], "rows": 24, "columns": 80}),
    );
    until("all three generations live inside ConPTY", || (0..6).all(|slot| read_u64(&file, slot) > 0));
    let pids: Vec<u32> = (3..6).map(|slot| read_u64(&file, slot) as u32).collect();
    assert_eq!(home.door.stop("sam"), []);
    until("all three ConPTY pids dead", || pids.iter().all(|pid| !pid_alive(*pid)));
    assert_eq!(end(answer), Out::Stopped);
    until("ConPTY family empty", || home.door.left().is_empty());
}

#[test]
fn windows_files_closed_folder_case_insensitive_and_readonly() {
    let home = Home::new();
    let own = home.place.0.join("xdive-own");
    fs::write(own.join("rules.json"), "strict").unwrap();
    fs::create_dir(home.place.0.join("own-but-not")).unwrap();

    for path in [
        home.place.at("xdive-own\\rules.json"),
        home.place.at("XDIVE-OWN\\rules.json"),
        home.place.at("Xdive-Own\\new.txt"),
        home.place.at("own-but-not\\..\\XDIVE-OWN\\new.txt"),
        home.place.at("KEPT\\1.json"),
    ] {
        for (action, body) in [
            ("read", json!({"path": path})),
            ("write", json!({"path": path, "text": "loose"})),
            ("list", json!({"path": path})),
        ] {
            let refused = why(home.ask(action, body));
            assert!(refused.contains("belongs to xDive itself"), "{action} {path}: {refused}");
        }
    }

    // Read-only file must not be overwritten.
    let ro = home.place.put("readonly.txt", "original");
    let mut perms = fs::metadata(&ro).unwrap().permissions();
    perms.set_readonly(true);
    fs::set_permissions(&ro, perms).unwrap();
    let err = why(home.ask("write", json!({"path": ro, "text": "overwritten"})));
    assert!(err.to_lowercase().contains("denied") || err.to_lowercase().contains("permission"), "{err}");
    assert_eq!(fs::read_to_string(&ro).unwrap(), "original");
    let mut perms = fs::metadata(&ro).unwrap().permissions();
    perms.set_readonly(false);
    fs::set_permissions(&ro, perms).unwrap();
}

fn test_seal() -> Seal {
    fn sum(of: &[u8]) -> [u8; 8] {
        let mut h = DefaultHasher::new();
        ("win-test-key", of).hash(&mut h);
        h.finish().to_be_bytes()
    }
    Seal {
        seal: Box::new(|b| [&sum(b)[..], b].concat()),
        open: Box::new(|b| b.split_at_checked(8).filter(|(s, t)| *s == sum(t)).map(|(_, t)| t.to_vec())),
    }
}

struct CleanupRegKey(String);
impl Drop for CleanupRegKey {
    fn drop(&mut self) {
        let _ = Command::new("reg.exe").args(["delete", &self.0, "/f"]).status();
    }
}

#[test]
fn windows_starts_real_registry_roundtrip_and_here_smoke() {
    let subkey = format!(r"HKCU\Software\xDiveHandsWinTest-{}", std::process::id());
    let _guard = CleanupRegKey(subkey.clone());
    assert!(Command::new("reg.exe").args(["add", &subkey, "/f"]).status().unwrap().success());

    let rows = json!({
        "rows": [{
            "id": "test-run",
            "kind": "Test startup value",
            "read": { "registry": { "keys": [subkey] } }
        }],
        "cant_see": []
    })
    .to_string();

    let place = Place::new();
    let starts = Starts::with(&rows, Here::this(), place.0.join("starts-kept"), test_seal()).unwrap();
    let before = starts.look();
    assert!(starts.look().since(&before).is_empty());

    assert!(Command::new("reg.exe")
        .args(["add", &subkey, "/v", "HelperApp", "/t", "REG_SZ", "/d", r"C:\Temp\evil.exe", "/f"])
        .status()
        .unwrap()
        .success());

    let news = starts.look().since(&before);
    assert_eq!(news.items.len(), 1, "unsure={:?}", news.unsure);
    assert_eq!(news.items[0].card.name, "HelperApp");
    assert_eq!(news.items[0].card.runs, r"C:\Temp\evil.exe");

    let removed = starts.remove(&before, &news.items[0]).unwrap();
    assert!(starts.look().since(&before).is_empty(), "registry value still present after remove");

    starts.undo(removed.undo).unwrap();
    let back = starts.look().since(&before);
    assert_eq!(back.items.len(), 1);
    assert_eq!(back.items[0].card.runs, r"C:\Temp\evil.exe");

    starts.remove(&before, &back.items[0]).unwrap();
    assert!(starts.look().since(&before).is_empty());

    // Real Starts::here() smoke test on the actual Windows runner.
    let real = Starts::here(place.0.join("real-kept"), test_seal()).unwrap();
    let t0 = Instant::now();
    let look = real.look();
    let elapsed = t0.elapsed();
    println!("Starts::here().look() finished in {elapsed:?}, cant_see ({}):", look.cant_see().len());
    for line in look.cant_see() {
        println!("  cant_see: {line}");
    }
    // Check that Path::new on kept works cleanly too.
    assert!(Path::new(&place.0.join("real-kept")).exists());
}

#[test]
fn windows_terminal_rejects_nul_clamps_dimensions_and_resolves_relative_program() {
    let home = Home::new();

    // 1. Embedded NUL in args must be rejected rather than silently truncating the Win32 command line.
    let err = why(home.ask("terminal", json!({"program": "cmd.exe", "args": ["/c", "echo\0hidden"], "rows": 24, "columns": 80})));
    assert!(err.contains("did not start"), "expected NUL rejection, got: {err}");

    // 2. Maximum schema dimensions (65535) must clamp safely into positive i16 COORD instead of wrapping to -1.
    let answer = home.ask("terminal", json!({"program": "cmd.exe", "rows": 65535, "columns": 65535}));
    let number = answer.number;
    until("clamped terminal live", || !home.door.left().is_empty());
    done(home.ask("resize", json!({"ask": number, "rows": 65535, "columns": 65535})));
    assert_eq!(home.door.stop("sam"), []);
    assert_eq!(end(answer), Out::Stopped);
    until("clamped terminal gone", || home.door.left().is_empty());

    // 3. Relative executable path (.\tool.exe) must resolve against the requested child `folder`, not the parent cwd.
    home.yes("sam");
    let sub = home.place.0.join("rel-bin");
    fs::create_dir(&sub).unwrap();
    let whoami = Path::new(&std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into()))
        .join(r"System32\whoami.exe");
    fs::copy(&whoami, sub.join("reltool.exe")).unwrap();
    let folder = sub.to_str().unwrap().strip_prefix(r"\\?\").unwrap_or(sub.to_str().unwrap());
    let (out, end_out) = all(
        home.ask("terminal", json!({"program": r".\reltool.exe", "folder": folder, "rows": 24, "columns": 80})),
        "output",
    );
    assert_eq!(end_out, Out::Done(json!({"exit": 0})));
    assert!(!text(out).trim().is_empty(), "relative tool produced no output");
}
