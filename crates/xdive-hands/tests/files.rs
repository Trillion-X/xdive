mod common;

use common::*;
use ring::digest::{digest, SHA256};
use serde_json::{json, Value};
use std::fs;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use xdive_hands::{Answer, Checks, Files, Out, Rule};

fn sha(bytes: &[u8]) -> String {
    digest(&SHA256, bytes).as_ref().iter().map(|byte| format!("{byte:02x}")).collect()
}

fn write(home: &Home, path: &str, text: &str) -> Value {
    done(home.ask("write", json!({"path": path, "text": text})))
}

/// `whole` is what was promised, and `bytes` what then comes.
fn send(home: &Home, path: &str, bytes: &[u8], whole: &[u8]) -> Answer {
    let answer = home.ask("write", json!({"path": path, "bytes": whole.len(), "sha256": sha(whole)}));
    for piece in bytes.chunks(50_000) {
        home.door.feed(&home.page("sam"), answer.number, piece.to_vec()).unwrap();
    }
    answer
}

fn undo(home: &Home, guest: &str, number: &Value) -> Answer {
    home.ask_as(guest, "undo", json!({"undo": number}))
}

/// The names of files that are still on their way.
#[cfg(unix)]
fn half(home: &Home) -> Vec<String> {
    home.place.names().into_iter().filter(|name| name.starts_with(".xdive")).collect()
}

#[test]
fn a_file_goes_in_and_out_in_pieces() {
    let home = Home::new();
    let bytes: Vec<u8> = (0..1_000_003u32).map(|n| (n * 7 % 251) as u8).collect();
    let path = home.place.at("big");
    assert_eq!(done(send(&home, &path, &bytes, &bytes))["sha256"], sha(&bytes));
    assert_eq!(fs::read(&path).unwrap(), bytes);
    let (back, end) = all(home.ask("read", json!({"path": path})), "file");
    assert_eq!((back, end), (bytes.clone(), Out::Done(json!({"bytes": bytes.len(), "sha256": sha(&bytes)}))));
    let (part, _) = all(home.ask("read", json!({"path": path, "from": 65_530, "bytes": 70_000})), "file");
    assert_eq!(part, &bytes[65_530..135_530]);
    assert!(all(home.ask("read", json!({"path": path, "from": 9_999_999})), "file").0.is_empty());
    // What is not whole never lands.
    assert!(why(send(&home, &path, b"evil", b"good")).contains("not what was promised"));
    assert!(why(send(&home, &path, b"good and more", b"good")).contains("not what was promised"));
    for body in [json!({"path": path}), json!({"path": path, "bytes": 4}), json!({"path": path, "bytes": 4, "sha256": "x", "text": "x"})] {
        assert!(why(home.ask("write", body)).contains("its size in bytes and its sha256"));
    }
    let empty = home.place.at("empty");
    done(send(&home, &empty, b"", b""));
    assert_eq!(fs::read(&empty).unwrap(), b"");
    fs::remove_file(empty).unwrap();
    assert_eq!(fs::read(&path).unwrap(), bytes);
    assert_eq!(home.place.names(), ["big"]);
}

#[test]
fn a_stop_halfway_leaves_the_old_file_whole() {
    let home = Home::new();
    let path = home.place.put("file", "the old one");
    for round in 0..50u64 {
        home.yes("sam");
        let answer = home.ask("write", json!({"path": path, "bytes": 1_000_000, "sha256": "x"}));
        let page = home.page("sam");
        for _ in 0..round % 5 {
            home.door.feed(&page, answer.number, vec![b'n'; 65_536]).unwrap();
        }
        home.door.stop("sam");
        assert!(home.door.feed(&page, answer.number, vec![b'n']).is_err());
        assert_eq!(end(answer), Out::Stopped);
        assert_eq!(fs::read(&path).unwrap(), b"the old one");
    }
    until("the half files are gone", || home.place.names() == ["file"]);
}

#[test]
fn a_stop_at_the_last_moment_is_told_truly() {
    let home = Home::new();
    let path = home.place.put("file", "old");
    let (mut landed, mut stopped) = (0, 0);
    // Later after every stop that came in time and sooner after every one that didn't, so most come right at the moment.
    let mut wait = Duration::from_millis(1);
    for round in 0..4_000 {
        if round >= 100 && landed >= 20 && stopped >= 20 {
            break;
        }
        home.yes("sam");
        fs::write(&path, "old").unwrap();
        let answer = home.ask("write", json!({"path": path, "text": "new"}));
        std::thread::sleep(wait);
        home.door.stop("sam");
        let now = fs::read_to_string(&path).unwrap();
        match end(answer) {
            Out::Done(_) => { landed += 1; wait = wait * 9 / 10; assert_eq!(now, "new") }
            Out::Stopped => { stopped += 1; wait = wait * 11 / 10 + Duration::from_micros(10); assert_eq!(now, "old") }
            other => panic!("{other:?}"),
        }
    }
    println!("{landed} landed before the stop, {stopped} were stopped");
    assert!(landed >= 20 && stopped >= 20);
}

#[test]
fn undo_puts_back_and_can_be_undone() {
    let home = Home::new();
    let path = home.place.put("file", "one");
    let undo = |number: &Value| done(undo(&home, "sam", number));
    let text = || fs::read_to_string(&path).ok();
    let first = write(&home, &path, "two");
    let second = done(home.ask("change", json!({"path": path, "old": "two", "new": "three"})));
    assert_eq!(text().unwrap(), "three");
    undo(&second["undo"]);
    assert_eq!(text().unwrap(), "two");
    let third = undo(&first["undo"]);
    assert_eq!(text().unwrap(), "one");
    undo(&third["undo"]);
    assert_eq!(text().unwrap(), "two");
    // A file that was not there before goes away again, and comes back.
    let new = home.place.at("new");
    let made = write(&home, &new, "fresh");
    let gone = undo(&made["undo"]);
    assert!(!there(&new) && gone["there"] == false);
    undo(&gone["undo"]);
    assert_eq!(fs::read_to_string(&new).unwrap(), "fresh");
    assert!(why(home.ask("undo", json!({"undo": 999}))).contains("Nothing of yours is kept"));
}

#[test]
fn old_versions_outlive_a_restart_and_stay_under_the_limit() {
    let limit = 60_000;
    let home = Home::with(&[], limit);
    let path = home.place.put("file", "0".repeat(10_000));
    let kept = home.place.0.join("kept");
    let mut numbers = Vec::new();
    for n in 1..20 {
        numbers.push(write(&home, &path, &n.to_string().repeat(10_000 / n.to_string().len()))["undo"].clone());
        // A new one is there first, and then the oldest goes.
        until("the oldest is gone", || fs::read_dir(&kept).unwrap().filter_map(|e| e.unwrap().metadata().ok()).map(|about| about.len()).sum::<u64>() <= limit);
    }
    assert!(why(undo(&home, "sam", &numbers[0])).contains("Nothing of yours is kept"));
    // One that is bigger than the limit is not kept, and the answer says so.
    write(&home, &path, &"b".repeat(70_000));
    assert_eq!(write(&home, &path, "small")["undo"], Value::Null);

    // Two halves, as a crash can leave them. They count for nothing and go away.
    fs::write(kept.join("3.old"), "x".repeat(50_000)).unwrap();
    fs::write(kept.join("4.json"), "{\"path\":").unwrap();
    let Home { door, place, .. } = home;
    drop(door);
    let files = Files::new(kept.clone(), limit, vec![]).unwrap();
    assert!(!there(kept.join("3.old")) && !there(kept.join("4.json")));
    let home = Home::of(place, Checks { proof: Box::new(all_signed), rules: Box::new(|_, _| Rule::Go) }, vec![Arc::new(files)]);
    home.yes("sam");
    done(undo(&home, "sam", numbers.last().unwrap()));
    assert_eq!(fs::read_to_string(&path).unwrap(), "18".repeat(5_000));
}

#[test]
fn undo_is_for_whoever_changed_it_and_the_rules_see_its_path() {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let paths = seen.clone();
    let home = Home::empty(&[], KEPT, move |ask, touches| {
        paths.lock().unwrap().push((ask.action.clone(), touches["path"].as_str().unwrap().to_string()));
        if ask.action == "undo" && touches["path"].as_str().unwrap().ends_with("money") { Rule::No("Never.".into()) } else { Rule::Go }
    });
    home.yes("sam");
    home.yes("kim");
    let (money, plain) = (home.place.put("money", "old"), home.place.put("plain", "old"));
    let (first, second) = (write(&home, &money, "new"), write(&home, &plain, "new"));
    assert!(why(undo(&home, "kim", &second["undo"])).contains("Nothing of yours"));
    assert_eq!(why(undo(&home, "sam", &first["undo"])), "Never.");
    assert_eq!(seen.lock().unwrap().last().unwrap(), &("undo".into(), money.clone()));
    assert_eq!((fs::read_to_string(&money).unwrap(), fs::read_to_string(&plain).unwrap()), ("new".into(), "new".into()));
    // The owner's own side may, whoever did it.
    done(home.owner.ask("undo", json!({"undo": second["undo"]})));
    assert_eq!(fs::read_to_string(&plain).unwrap(), "old");
}

#[test]
fn nobody_pushes_out_what_somebody_else_has_kept() {
    let home = Home::new();
    home.yes("kim");
    let thesis = home.place.put("thesis", "ten years of work");
    let first = write(&home, &thesis, "gone");
    let junk = home.place.at("junk");
    for n in 0..12 {
        done(home.ask_as("kim", "write", json!({"path": junk, "text": n.to_string().repeat(200_000)})));
    }
    for n in 0..400 {
        done(home.ask_as("kim", "write", json!({"path": junk, "text": n.to_string()})));
    }
    done(undo(&home, "sam", &first["undo"]));
    assert_eq!(fs::read_to_string(&thesis).unwrap(), "ten years of work");
}

/// Laid out as they are after a restart. One big one then pushes most of them out.
#[test]
fn many_old_versions_hold_up_nobody() {
    let place = Place::new();
    let kept = place.0.join("kept");
    fs::create_dir(&kept).unwrap();
    // So many that adding them all up each time takes several times longer than what is allowed below.
    for number in 1..=20_000 {
        fs::write(kept.join(format!("{number}.json")), json!({"path": "/tmp/x", "there": false, "guest": "sam", "under": "sam"}).to_string()).unwrap();
    }
    let limit = 20_000 * 4_100;
    let files = Files::new(kept.clone(), limit, vec![]).unwrap();
    let home = Home::of(place, Checks { proof: Box::new(all_signed), rules: Box::new(|_, _| Rule::Go) }, vec![Arc::new(files)]);
    home.yes("sam");
    home.yes("kim");
    let big = home.place.at("big");
    // It only says that it is big, and takes no room.
    fs::File::create(&big).unwrap().set_len(limit * 9 / 10).unwrap();
    let mut worst = Duration::ZERO;
    std::thread::scope(|scope| {
        let sam = scope.spawn(|| write(&home, &big, "small"));
        while !sam.is_finished() {
            let since = Instant::now();
            done(home.ask_as("kim", "write", json!({"path": home.place.at("kims"), "text": "k"})));
            worst = worst.max(since.elapsed());
        }
        assert!(sam.join().unwrap()["undo"].is_u64());
    });
    println!("Kim's slowest write took {worst:?}");
    assert!(worst < Duration::from_secs(2), "{worst:?}");
    let left = || fs::read_dir(&kept).unwrap().filter(|entry| entry.as_ref().unwrap().path().extension().is_some_and(|end| end == "json")).count();
    // How fast 16,000 files go is up to the disk, and nobody waits for it.
    let since = Instant::now();
    while left() >= 4_000 {
        assert!(since.elapsed() < Duration::from_secs(120), "{} are still there", left());
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(left() > 100);
}

#[test]
fn undo_never_loses_what_was_made_since() {
    let home = Home::new();
    let path = home.place.at("doc");
    let made = write(&home, &path, "start");
    let since = "the owner's work ".repeat(100_000);
    fs::write(&path, &since).unwrap();
    assert!(why(undo(&home, "sam", &made["undo"])).contains("too big to keep"));
    assert_eq!(fs::read_to_string(&path).unwrap(), since);
}

#[test]
fn an_undo_number_never_comes_to_mean_another_file() {
    let home = Home::with(&[], 20_000);
    let (a, b) = (home.place.put("a", "old a"), home.place.put("b", "old b"));
    let first = write(&home, &a, "new a")["undo"].clone();
    // Pushed out, so that nothing is kept any more, and then a restart.
    let kept = home.place.0.join("kept");
    let last = write(&home, &home.place.put("big", "b".repeat(15_000)), "small")["undo"].clone();
    done(undo(&home, "sam", &last));
    for number in 0..100 {
        let _ = fs::remove_file(kept.join(format!("{number}.json")));
    }
    let Home { door, place, .. } = home;
    drop(door);
    let home = Home::of(place, Checks { proof: Box::new(all_signed), rules: Box::new(|_, _| Rule::Go) }, vec![Arc::new(Files::new(kept, 20_000, vec![]).unwrap())]);
    home.yes("sam");
    let second = write(&home, &b, "new b")["undo"].clone();
    assert!(second.as_u64() > last.as_u64() && last.as_u64() > first.as_u64(), "{first} {last} {second}");
    assert!(why(undo(&home, "sam", &first)).contains("Nothing of yours is kept"));
}

#[test]
fn a_half_file_of_a_crash_is_in_nobodys_way() {
    let home = Home::new();
    for n in 1..3_000 {
        fs::write(home.place.at(&format!(".xdive-new-{}-{n}", std::process::id())), "half").unwrap();
    }
    write(&home, &home.place.at("file"), "whole");
    assert_eq!(fs::read_to_string(home.place.at("file")).unwrap(), "whole");
}

#[test]
fn a_closed_place_has_to_be_there() {
    let place = Place::new();
    assert!(Files::new(place.0.join("kept"), KEPT, vec![place.0.join("xdive")]).err().unwrap().to_string().contains("xdive"));
}

#[test]
fn a_change_finds_its_text_wherever_pieces_meet() {
    let home = Home::new();
    for at in [0, 1, 65_530, 65_535, 65_536, 65_537, 131_070, 200_000] {
        let text = format!("{}needle{}", "a".repeat(at), "b".repeat(70_000));
        let path = home.place.put("file", &text);
        let words = done(home.ask("change", json!({"path": path, "old": "needle", "new": "pin"})));
        assert_eq!(words["at"], at);
        assert_eq!(fs::read_to_string(&path).unwrap(), text.replace("needle", "pin"));
    }
    let path = home.place.put("file", format!("needle{}needle, and aaa", "x".repeat(65_533)));
    for (old, said) in [("needle", "more than once"), ("aa", "more than once"), ("nothing", "not in the file"), ("", "which text")] {
        assert!(why(home.ask("change", json!({"path": path, "old": old, "new": "pin"}))).contains(said), "{old}");
    }
    assert_eq!(home.place.names(), ["file"]);
}

#[test]
fn a_folder_is_listed_in_pieces() {
    let home = Home::new();
    let folder = home.place.at("many");
    fs::create_dir(&folder).unwrap();
    for n in 0..250 {
        fs::write(std::path::Path::new(&folder).join(n.to_string()), vec![0; n]).unwrap();
    }
    fs::create_dir(std::path::Path::new(&folder).join("inner")).unwrap();
    let (mut seen, mut pieces) = (Vec::new(), 0);
    for piece in home.ask("list", json!({"path": folder})) {
        match piece {
            Out::Words(words) => { pieces += 1; seen.extend(words["entries"].as_array().unwrap().clone()) }
            end => assert_eq!(end, Out::Done(json!({"path": folder, "count": 251}))),
        }
    }
    assert_eq!((seen.len(), pieces), (251, 3));
    let find = |name: &str| seen.iter().find(|entry| entry["name"] == name).unwrap();
    assert_eq!((&find("200")["is"], &find("200")["bytes"]), (&json!("file"), &json!(200)));
    assert_eq!(find("inner")["is"], "folder");
}

#[test]
fn what_is_in_the_way_is_left_alone() {
    let home = Home::new();
    let folder = home.place.at("folder");
    fs::create_dir(&folder).unwrap();
    let write = |path: &str| why(home.ask("write", json!({"path": path, "text": "x"})));
    assert!(write(&folder).contains("is a folder"));
    assert!(why(home.ask("read", json!({"path": folder}))).contains("is a folder"));
    let missing = write(&home.place.at("no/such/file"));
    assert!(missing.contains("No such file") || missing.contains("cannot find"), "{missing}");
    assert!(write("file").contains("not a full path"));
    assert!(write("").contains("not a full path"));
    assert_eq!(home.place.names(), ["folder"]);
}

#[cfg(unix)]
mod on_unix {
    use super::*;
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
    use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};

    #[test]
    fn a_link_stays_a_link() {
        let home = Home::new();
        let (real, link) = (home.place.put("real", "old"), home.place.at("link"));
        symlink(&real, &link).unwrap();
        assert_eq!(write(&home, &link, "new")["path"], real);
        assert_eq!(fs::read_to_string(&real).unwrap(), "new");
        assert!(fs::symlink_metadata(&link).unwrap().is_symlink());
        // One that leads nowhere is not followed into making something.
        symlink(home.place.at("nowhere"), home.place.at("lost")).unwrap();
        why(home.ask("write", json!({"path": home.place.at("lost"), "text": "x"})));
        assert!(!there(home.place.at("nowhere")));
    }

    #[test]
    fn permissions_and_notes_stay() {
        let home = Home::new();
        for mode in [0o600, 0o640, 0o755, 0o711] {
            let path = home.place.put("file", "old");
            fs::set_permissions(&path, fs::Permissions::from_mode(mode)).unwrap();
            let before = fs::metadata(&path).unwrap();
            let words = write(&home, &path, "new");
            let after = fs::metadata(&path).unwrap();
            assert_eq!((after.mode(), after.uid(), after.gid()), (before.mode(), before.uid(), before.gid()));
            assert_ne!(after.ino(), before.ino());
            // What came after it does not count.
            fs::set_permissions(&path, fs::Permissions::from_mode(0o666)).unwrap();
            done(undo(&home, "sam", &words["undo"]));
            assert_eq!(fs::metadata(&path).unwrap().mode(), before.mode());
        }
        #[cfg(target_os = "macos")]
        {
            let path = home.place.put("noted", "old");
            let run = |line: &str| String::from_utf8(std::process::Command::new("/bin/sh").args(["-c", line, "sh", &path]).output().unwrap().stdout).unwrap();
            run(r#"xattr -w user.note kept "$1"; chmod +a "everyone deny delete" "$1""#);
            let before = run(r#"ls -le "$1" | tail -n +2; xattr -p user.note "$1""#);
            assert!(before.contains("deny delete") && before.contains("kept"));
            run(r#"chmod -a "everyone deny delete" "$1"; chmod +a "everyone deny execute" "$1""#);
            write(&home, &path, "new");
            let after = run(r#"ls -le "$1" | tail -n +2; xattr -p user.note "$1""#);
            assert!(after.contains("deny execute") && after.contains("kept"), "{after}");
        }
    }

    #[test]
    fn a_file_the_owner_may_not_write_is_not_replaced() {
        // Safe: only asks. An administrator may write everything.
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        let home = Home::new();
        let path = home.place.put("file", "old");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o444)).unwrap();
        assert!(why(home.ask("write", json!({"path": path, "text": "new"}))).contains("denied"));
        assert!(why(home.ask("change", json!({"path": path, "old": "old", "new": "new"}))).contains("denied"));
        assert_eq!(fs::read_to_string(&path).unwrap(), "old");
    }

    #[test]
    fn what_never_ends_is_not_opened() {
        let home = Home::new();
        let pipe = home.place.at("pipe");
        std::process::Command::new("mkfifo").arg(&pipe).status().unwrap();
        for path in [&pipe, "/dev/zero"] {
            for (name, body) in [("read", json!({"path": path})), ("write", json!({"path": path, "text": "x"})), ("change", json!({"path": path, "old": "a", "new": "b"}))] {
                assert!(why(home.ask(name, body)).contains("not an ordinary file"), "{name} {path}");
            }
        }
    }

    /// What is kept is the old file itself, and a program that still has it open goes on writing into it.
    #[test]
    fn what_grows_after_it_was_kept_counts_too() {
        use std::io::Write;
        let home = Home::new();
        let path = home.place.put("log", "first");
        let mut open = fs::OpenOptions::new().append(true).open(&path).unwrap();
        let first = write(&home, &path, "new");
        open.write_all(&vec![0; KEPT as usize]).unwrap();
        write(&home, &home.place.put("other", "old"), "new");
        let kept = || fs::read_dir(home.place.0.join("kept")).unwrap().filter_map(|entry| entry.unwrap().metadata().ok()).map(|about| about.len()).sum::<u64>();
        until("it is let go", || kept() <= KEPT);
        assert!(why(undo(&home, "sam", &first["undo"])).contains("Nothing of yours is kept"));
    }

    /// The owner makes it private while a guest replaces it.
    #[test]
    fn what_the_owner_makes_private_stays_private() {
        let home = Home::new();
        let path = home.place.at("file");
        let (mut before, mut refused) = (0, 0);
        for round in 0..2_000u64 {
            let _ = fs::remove_file(&path);
            fs::write(&path, "old").unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
            let answer = home.ask("write", json!({"path": path, "text": "new"}));
            std::thread::sleep(Duration::from_micros(round % 100 * 8));
            fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
            let was_old = fs::read_to_string(&path).unwrap() == "old";
            match end(answer) {
                Out::Done(_) => before += u32::from(was_old && fs::metadata(&path).unwrap().mode() & 0o777 != 0o600),
                Out::Failed(why) => { refused += 1; assert!(why.contains("changed by someone else"), "{why}") }
                other => panic!("{other:?}"),
            }
            if refused >= 20 && round >= 300 {
                break;
            }
        }
        println!("{refused} landings were refused for it, and {before} took it back");
        assert_eq!(before, 0);
        assert!(refused > 0);
    }

    /// From its very first moment.
    #[test]
    fn a_half_file_is_never_open() {
        let home = Home::new();
        let path = home.place.put("file", "old");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let (over, open, seen) = (AtomicBool::new(false), AtomicU64::new(0), AtomicU64::new(0));
        std::thread::scope(|scope| {
            for _ in 0..2 {
                scope.spawn(|| {
                    while !over.load(SeqCst) {
                        for name in half(&home) {
                            if let Ok(about) = fs::metadata(home.place.at(&name)) {
                                seen.fetch_add(1, SeqCst);
                                open.fetch_add(u64::from(about.mode() & 0o077 != 0), SeqCst);
                            }
                        }
                    }
                });
            }
            for _ in 0..1_000 {
                write(&home, &path, "new");
            }
            over.store(true, SeqCst);
        });
        assert!(seen.load(SeqCst) > 100);
        assert_eq!(open.load(SeqCst), 0);
    }

    /// A folder and a link to xDive's own one change places without end.
    #[test]
    #[cfg(target_os = "linux")]
    fn nothing_of_a_closed_place_comes_out_while_a_folder_turns() {
        let home = Home::new();
        let (folder, own, link) = (home.place.at("folder"), home.place.at("xdive-own"), home.place.at("link"));
        fs::create_dir(&folder).unwrap();
        fs::write(home.place.0.join("folder/file"), "harmless").unwrap();
        fs::write(home.place.0.join("xdive-own/file"), "SECRET").unwrap();
        symlink(own, &link).unwrap();
        let over = AtomicBool::new(false);
        let (mut secret, mut fine) = (0, 0);
        std::thread::scope(|scope| {
            scope.spawn(|| {
                let [a, b] = [&folder, &link].map(|name| std::ffi::CString::new(name.as_str()).unwrap());
                while !over.load(SeqCst) {
                    // Safe: both names end in a zero.
                    unsafe { libc::syscall(libc::SYS_renameat2, libc::AT_FDCWD, a.as_ptr(), libc::AT_FDCWD, b.as_ptr(), libc::RENAME_EXCHANGE) };
                }
            });
            for _ in 0..5_000 {
                for (action, path) in [("read", format!("{folder}/file")), ("list", folder.clone()), ("change", format!("{folder}/file"))] {
                    let body = if action == "change" { json!({"path": path, "old": "SECRET", "new": "x"}) } else { json!({"path": path}) };
                    for piece in home.ask(action, body) {
                        match piece {
                            Out::Bytes(_, bytes) if bytes == b"SECRET" => secret += 1,
                            // Only xDive's own file is 6 bytes.
                            Out::Words(words) if words["entries"][0]["bytes"] == 6 => secret += 1,
                            Out::Done(_) => fine += 1,
                            _ => {}
                        }
                    }
                }
            }
            over.store(true, SeqCst);
        });
        assert!(fine > 100, "{fine}");
        assert_eq!(secret, 0);
    }

    /// The system knows only one place of an open file, and this one has two.
    #[test]
    fn a_file_with_two_names_is_read_by_both() {
        let home = Home::new();
        fs::create_dir(home.place.at("else")).unwrap();
        let (one, two) = (home.place.put("one", "same"), home.place.at("else/two"));
        fs::hard_link(&one, &two).unwrap();
        for path in [&one, &two, &one, &two] {
            assert_eq!(all(home.ask("read", json!({"path": path})), "file").0, b"same", "{path}");
        }
    }

    #[test]
    fn a_new_file_never_runs_as_its_owner() {
        let home = Home::new();
        let path = home.place.put("program", "old");
        for mode in [0o4755, 0o2755, 0o6711] {
            fs::set_permissions(&path, fs::Permissions::from_mode(mode)).unwrap();
            let words = write(&home, &path, "new");
            assert_eq!(fs::metadata(&path).unwrap().mode() & 0o7777, mode & 0o777);
            done(undo(&home, "sam", &words["undo"]));
            assert_eq!(fs::metadata(&path).unwrap().mode() & 0o7777, mode & 0o777);
        }
    }

    #[test]
    fn a_half_file_is_for_nobody_else_to_read() {
        let home = Home::new();
        for name in ["there", "not there"] {
            let path = home.place.at(name);
            if name == "there" {
                fs::write(&path, "old").unwrap();
                fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
            }
            let answer = home.ask("write", json!({"path": path, "bytes": 3, "sha256": sha(b"new")}));
            until("it began", || !half(&home).is_empty());
            home.door.feed(&home.page("sam"), answer.number, b"ne".to_vec()).unwrap();
            until("it was written", || fs::metadata(home.place.at(&half(&home)[0])).unwrap().len() == 2);
            assert_eq!(fs::metadata(home.place.at(&half(&home)[0])).unwrap().mode() & 0o777, 0o600);
            home.door.feed(&home.page("sam"), answer.number, b"w".to_vec()).unwrap();
            done(answer);
            // Then it is as open as the one before it, or as any new one.
            let ordinary = home.place.put("ordinary", "");
            let wanted = if name == "there" { 0o100644 } else { fs::metadata(ordinary).unwrap().mode() };
            assert_eq!(fs::metadata(&path).unwrap().mode(), wanted);
        }
    }

    /// The owner makes or locks a file while a guest's bytes are still on their way.
    #[test]
    fn a_file_that_appears_or_is_locked_meanwhile_is_left_alone() {
        // Safe: only asks. An administrator may write everything.
        if unsafe { libc::geteuid() } == 0 {
            return;
        }
        let home = Home::new();
        let secret = home.place.at("secret");
        let answer = home.ask("write", json!({"path": secret, "bytes": 5, "sha256": sha(b"guest")}));
        until("it began", || !half(&home).is_empty());
        fs::write(&secret, "owner").unwrap();
        fs::set_permissions(&secret, fs::Permissions::from_mode(0o400)).unwrap();
        home.door.feed(&home.page("sam"), answer.number, b"guest".to_vec()).unwrap();
        assert!(why(answer).contains("denied"));
        assert_eq!((fs::read_to_string(&secret).unwrap(), fs::metadata(&secret).unwrap().mode() & 0o777), ("owner".into(), 0o400));

        let locked = home.place.put("locked", "one");
        let words = write(&home, &locked, "two");
        fs::set_permissions(&locked, fs::Permissions::from_mode(0o444)).unwrap();
        assert!(why(undo(&home, "sam", &words["undo"])).contains("denied"));
        assert_eq!(fs::read_to_string(&locked).unwrap(), "two");
    }

    #[test]
    fn a_change_does_not_land_on_somebody_elses() {
        let home = Home::new();
        let path = home.place.put("big", format!("needle{}", "x".repeat(60_000_000)));
        let answer = home.ask("change", json!({"path": path, "old": "needle", "new": "pin"}));
        until("it is being copied", || half(&home).first().is_some_and(|name| fs::metadata(home.place.at(name)).is_ok_and(|about| about.len() > 1_000_000)));
        // As most editors save: a new file that takes the old one's place.
        fs::rename(home.place.put("saved", "the owner's"), &path).unwrap();
        assert!(why(answer).contains("changed by someone else"));
        assert_eq!(fs::read_to_string(&path).unwrap(), "the owner's");
        assert_eq!(home.place.names(), ["big"]);
    }

    /// The owner saves once at any moment while a guest writes. Whatever happens, what they saved is still somewhere.
    #[test]
    fn a_save_by_the_owner_is_never_lost() {
        let home = Home::new();
        let path = home.place.put("file", "first");
        let one = |_| {
            let since = Instant::now();
            write(&home, &path, "guest");
            since.elapsed()
        };
        // The quickest: a computer that was busy once would make all rounds slow.
        let one = (0..10).map(one).min().unwrap();
        let (mut refused, mut both) = (0, 0);
        for round in 0..1_500u32 {
            fs::write(&path, "first").unwrap();
            let saved = home.place.put("saved", format!("save {round}"));
            let answer = home.ask("write", json!({"path": path, "text": "guest"}));
            std::thread::sleep(one * (round % 100) / 80);
            fs::rename(&saved, &path).unwrap();
            let end = end(answer);
            let now = fs::read_to_string(&path).unwrap();
            match end {
                Out::Done(words) if now == "guest" => {
                    both += 1;
                    done(undo(&home, "sam", &words["undo"]));
                    assert_eq!(fs::read_to_string(&path).unwrap(), format!("save {round}"), "it is in no undo");
                }
                Out::Done(_) => assert_eq!(now, format!("save {round}")),
                Out::Failed(why) => {
                    refused += 1;
                    assert!(why.contains("changed by someone else"), "{why}");
                    assert_eq!(now, format!("save {round}"));
                }
                other => panic!("{other:?}"),
            }
            assert_eq!(half(&home), [""; 0]);
        }
        println!("{refused} were refused for a save, and {both} landed after one");
        assert!(refused > 0 && both > 0);
    }

    #[test]
    fn xdives_own_folder_is_closed_by_every_way_in() {
        let home = Home::new();
        let own = home.place.0.join("xdive-own");
        fs::create_dir_all(own.join("deep")).unwrap();
        fs::write(own.join("rules.json"), "strict").unwrap();
        symlink(&own, home.place.0.join("folder-link")).unwrap();
        symlink(own.join("rules.json"), home.place.0.join("file-link")).unwrap();
        fs::create_dir(home.place.0.join("own-but-not")).unwrap();
        let ways = ["xdive-own/rules.json", "xdive-own/new", "xdive-own/deep/new", "folder-link/rules.json", "folder-link/new", "file-link", "own-but-not/../xdive-own/new", "kept/1.json"];
        let mut paths: Vec<String> = ways.iter().map(|way| home.place.at(way)).collect();
        if cfg!(target_os = "macos") {
            // A Mac doesn't tell big letters from small ones, and shows the same folder a second time under a name that
            // is no link.
            paths.push(home.place.at("XDIVE-OWN/new"));
            paths.push(format!("/System/Volumes/Data{}", home.place.at("xdive-own/new")));
        }
        for path in &paths {
            for (name, body) in [("read", json!({"path": path})), ("write", json!({"path": path, "text": "loose"})), ("change", json!({"path": path, "old": "strict", "new": "loose"})), ("list", json!({"path": path}))] {
                let refused = why(home.ask(name, body));
                assert!(refused.contains("belongs to xDive itself"), "{name} {path}: {refused}");
            }
        }
        assert_eq!(fs::read_to_string(own.join("rules.json")).unwrap(), "strict");
        write(&home, &home.place.at("own-but-not/new"), "fine");
    }

    #[test]
    fn a_rule_sees_the_real_path_however_it_is_spelled() {
        let home = Home::empty(&[], KEPT, |_, touches| if touches["path"].as_str().unwrap().ends_with("/money") { Rule::No("Never.".into()) } else { Rule::Go });
        home.yes("sam");
        let money = home.place.put("money", "1");
        symlink(&money, home.place.at("link")).unwrap();
        let mut ways = vec![money.clone(), home.place.at("home/../money"), home.place.at("link"), home.place.at("./money")];
        if cfg!(target_os = "macos") {
            ways.push(home.place.at("MONEY"));
        }
        for way in &ways {
            assert_eq!(why(home.ask("read", json!({"path": way}))), "Never.", "{way}");
        }
        done(home.ask("read", json!({"path": home.place.put("other", "2")})));
    }

    /// Between the rules' answer and the work, the path is made to lead to another file.
    #[test]
    fn what_the_rules_were_told_is_what_is_touched() {
        let place = Place::new();
        let (folder, other) = (place.0.join("folder"), place.0.join("other"));
        fs::create_dir(&folder).unwrap();
        fs::create_dir(&other).unwrap();
        fs::write(folder.join("file"), "harmless").unwrap();
        fs::write(other.join("file"), "money").unwrap();
        let files = Files::new(place.0.join("kept"), KEPT, vec![]).unwrap();
        let rules = move |_: &xdive_hands::Ask, touches: &Value| {
            assert_eq!(touches["path"], json!(folder.join("file")));
            fs::remove_dir_all(&folder).unwrap();
            symlink(&other, &folder).unwrap();
            Rule::Go
        };
        let home = Home::of(place, Checks { proof: Box::new(all_signed), rules: Box::new(rules) }, vec![Arc::new(files)]);
        home.yes("sam");
        assert!(why(home.ask("write", json!({"path": home.place.at("folder/file"), "text": "x"}))).contains("somewhere else now"));
        assert_eq!(fs::read_to_string(home.place.at("other/file")).unwrap(), "money");
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn nobody_reads_the_doors_own_memory() {
        let home = Home::new();
        let secret = String::from("a yes, a key, another guest's words");
        // Safe: only asks for the number of this thread, which has a folder of its own that is in no list.
        let thread = unsafe { libc::syscall(libc::SYS_gettid) };
        for path in ["/proc/self/mem".into(), "/proc/thread-self/mem".into(), format!("/proc/{}/mem", std::process::id()), format!("/proc/{thread}/mem"), "/proc/self/maps".into(), "/proc/1/environ".into()] {
            let refused = why(home.ask("read", json!({"path": path, "from": secret.as_ptr() as u64, "bytes": secret.len()})));
            assert!(refused.contains("running program"), "{path}: {refused}");
        }
        done(home.ask("read", json!({"path": "/proc/cpuinfo"})));
    }

    /// Needs a small disk of its own: XDIVE_SMALL_DISK names a folder on one of about 8 MB.
    #[test]
    #[ignore]
    fn a_full_disk_leaves_the_old_file_whole() {
        let disk = std::path::PathBuf::from(std::env::var("XDIVE_SMALL_DISK").expect("XDIVE_SMALL_DISK names a small disk"));
        let home = Home::new();
        let path = disk.join("file");
        fs::write(&path, "the old one").unwrap();
        let answer = home.ask("write", json!({"path": path, "bytes": 1u64 << 30, "sha256": "x"}));
        let (page, mut sent) = (home.page("sam"), 0);
        while home.door.feed(&page, answer.number, vec![1; 65_536]).is_ok() && sent < 1000 {
            sent += 1;
        }
        let refused = why(answer);
        println!("after {sent} pieces: {refused}");
        assert!(refused.contains("No space left"));
        assert_eq!(fs::read_to_string(&path).unwrap(), "the old one");
        let names = || fs::read_dir(&disk).unwrap().filter(|e| e.as_ref().unwrap().file_name().to_str().unwrap().starts_with(".xdive")).count();
        assert_eq!(names(), 0);
        // And there is room again for one that fits.
        write(&home, path.to_str().unwrap(), "small");
        fs::remove_file(path).unwrap();
    }
}
