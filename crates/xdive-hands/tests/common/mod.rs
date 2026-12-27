#![allow(dead_code)]

use serde_json::Value;
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use xdive_hands::{Answer, Ask, Checks, Door, Files, Hand, Out, Owner, Programs, Rule, Signed, Until, Yes};

pub use xdive_hands::May;

/// A folder that goes away with the test.
pub struct Place(pub PathBuf);

impl Place {
    pub fn new() -> Self {
        static COUNT: AtomicU64 = AtomicU64::new(0);
        let name = format!("xdive-hands-test-{}-{}", std::process::id(), COUNT.fetch_add(1, SeqCst));
        let path = std::env::temp_dir().join(name);
        std::fs::create_dir_all(&path).unwrap();
        Self(path.canonicalize().unwrap())
    }

    pub fn at(&self, name: &str) -> String {
        self.0.join(name).to_str().unwrap().into()
    }

    pub fn put(&self, name: &str, text: impl AsRef<[u8]>) -> String {
        std::fs::write(self.0.join(name), text).unwrap();
        self.at(name)
    }

    pub fn names(&self) -> Vec<String> {
        let mut names: Vec<_> = std::fs::read_dir(&self.0).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        names.retain(|name| !["kept", "home", "xdive-own"].contains(&&**name));
        names.sort();
        names
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

pub struct Home {
    pub door: Door,
    pub owner: Owner,
    pub place: Place,
    /// The page each guest has open.
    pages: Mutex<BTreeMap<String, String>>,
    number: AtomicU64,
}

pub const KEPT: u64 = 1 << 20;

/// Everybody's signature is good. `person.rs` tests real ones.
pub fn all_signed(_: &str, _: &str, _: &[&str], _: &str) -> bool {
    true
}

pub fn anything(guest: &str) -> Yes {
    Yes { guest: guest.into(), may: May::Anything, and_theirs: false, asks_nothing: false, until: Until::Stopped }
}

pub fn programs(env: &[(&str, &str)], start: PathBuf) -> Programs {
    #[cfg(unix)]
    let mut all: BTreeMap<OsString, OsString> = BTreeMap::from([("PATH".into(), "/usr/bin:/bin:/usr/sbin:/sbin".into())]);
    #[cfg(windows)]
    let mut all: BTreeMap<OsString, OsString> = {
        let root = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
        let sys32 = format!(r"{root}\System32");
        let mut map = BTreeMap::new();
        map.insert("SystemRoot".into(), root.clone().into());
        map.insert("WINDIR".into(), root.into());
        map.insert("PATH".into(), format!(r"{sys32};{sys32}\WindowsPowerShell\v1.0").into());
        map.insert("COMSPEC".into(), format!(r"{sys32}\cmd.exe").into());
        map
    };
    all.extend(env.iter().map(|(name, value)| (name.into(), value.into())));
    Programs::new(all, start)
}

impl Home {
    /// A door with programs and files behind it, that lets "sam" do anything until stopped.
    pub fn new() -> Self {
        Self::with(&[], KEPT)
    }

    pub fn with(env: &[(&str, &str)], kept: u64) -> Self {
        let home = Self::empty(env, kept, |_, _| Rule::Go);
        home.yes("sam");
        home
    }

    /// Nobody has a yes yet.
    pub fn empty(env: &[(&str, &str)], kept: u64, rules: impl Fn(&Ask, &Value) -> Rule + Send + Sync + 'static) -> Self {
        let place = Place::new();
        ["home", "xdive-own"].iter().for_each(|name| std::fs::create_dir(place.0.join(name)).unwrap());
        let files = Files::new(place.0.join("kept"), kept, vec![place.0.join("xdive-own")]).unwrap();
        let hands: Vec<Arc<dyn Hand>> = vec![Arc::new(programs(env, place.0.join("home"))), Arc::new(files)];
        Self::of(place, Checks { proof: Box::new(all_signed), rules: Box::new(rules) }, hands)
    }

    pub fn of(place: Place, checks: Checks, hands: Vec<Arc<dyn Hand>>) -> Self {
        let (door, owner) = Door::open(checks, hands).unwrap();
        Self { door, owner, place, pages: Mutex::default(), number: AtomicU64::new(1) }
    }

    /// Anything, until stopped, and a page to ask from.
    pub fn yes(&self, guest: &str) -> u64 {
        self.give(anything(guest))
    }

    pub fn give(&self, yes: Yes) -> u64 {
        let guest = yes.guest.clone();
        let number = self.owner.yes(yes);
        if let Ok(name) = self.door.name(number, &guest) {
            self.pages.lock().unwrap().insert(guest, name);
        }
        number
    }

    pub fn page(&self, guest: &str) -> String {
        self.pages.lock().unwrap().get(guest).cloned().unwrap_or_default()
    }

    pub fn signed(&self, guest: &str, number: u64, action: &str, body: Value) -> Signed {
        Signed { guest: guest.into(), name: self.page(guest), number, action: action.into(), body: body.to_string(), signature: String::new() }
    }

    pub fn ask(&self, action: &str, body: Value) -> Answer {
        self.ask_as("sam", action, body)
    }

    pub fn ask_as(&self, guest: &str, action: &str, body: Value) -> Answer {
        self.door.ask(self.signed(guest, self.next(), action, body))
    }

    pub fn next(&self) -> u64 {
        self.number.fetch_add(1, SeqCst)
    }

    pub fn shell(&self, line: &str) -> Answer {
        #[cfg(unix)]
        return self.ask("run", serde_json::json!({"program": "/bin/sh", "args": ["-c", line]}));
        #[cfg(windows)]
        return self.ask("run", serde_json::json!({"program": "cmd.exe", "args": ["/C", line]}));
    }

    pub fn sleep(&self, seconds: u32) -> Answer {
        #[cfg(unix)]
        return self.ask("run", serde_json::json!({"program": "/bin/sh", "args": ["-c", format!("sleep {seconds}")]}));
        #[cfg(windows)]
        return self.ask(
            "run",
            serde_json::json!({"program": "powershell.exe", "args": ["-NoProfile", "-Command", format!("Start-Sleep -Seconds {seconds}")]}),
        );
    }

    pub fn append_line_body(&self, file: &str) -> Value {
        #[cfg(unix)]
        return serde_json::json!({"program": "/bin/sh", "args": ["-c", format!("echo ran >> '{file}'")]});
        #[cfg(windows)]
        {
            let plain = file.strip_prefix(r"\\?\").unwrap_or(file).replace('\'', "''");
            return serde_json::json!({
                "program": "powershell.exe",
                "args": ["-NoProfile", "-Command", format!("Add-Content -LiteralPath '{plain}' -Value 'ran'")]
            });
        }
    }

    pub fn noop(&self) -> Answer {
        #[cfg(unix)]
        return self.ask("run", serde_json::json!({"program": "/bin/sh", "args": ["-c", "true"]}));
        #[cfg(windows)]
        return self.ask("run", serde_json::json!({"program": "cmd.exe", "args": ["/C", "exit 0"]}));
    }
}

/// The whole answer: every byte of the given kind, and the end.
pub fn all(answer: Answer, name: &str) -> (Vec<u8>, Out) {
    let (mut bytes, mut end) = (Vec::new(), None);
    for piece in answer {
        assert!(end.is_none(), "something came after the end");
        match piece {
            Out::Bytes(of, piece) if of == name => bytes.extend(piece),
            piece if !piece.more() => end = Some(piece),
            _ => {}
        }
    }
    (bytes, end.expect("every answer ends"))
}

pub fn end(answer: Answer) -> Out {
    all(answer, "").1
}

pub fn done(answer: Answer) -> Value {
    match end(answer) {
        Out::Done(words) => words,
        other => panic!("not done: {other:?}"),
    }
}

pub fn why(answer: Answer) -> String {
    match end(answer) {
        Out::Refused(why) | Out::Failed(why) => why,
        other => panic!("not refused: {other:?}"),
    }
}

pub fn until(what: &str, mut is: impl FnMut() -> bool) {
    let since = Instant::now();
    while !is() {
        assert!(since.elapsed() < Duration::from_secs(20), "waited too long until {what}");
        std::thread::sleep(Duration::from_millis(1));
    }
}

pub fn there(path: impl AsRef<Path>) -> bool {
    path.as_ref().exists()
}

#[cfg(unix)]
pub fn pid_in(path: &str) -> i32 {
    until("a program wrote its number", || std::fs::read_to_string(path).is_ok_and(|text| text.ends_with('\n')));
    std::fs::read_to_string(path).unwrap().trim().parse().unwrap()
}

/// Runs, and isn't only waiting to be reaped.
#[cfg(target_os = "linux")]
fn listed(pid: i32) -> bool {
    std::fs::read_to_string(format!("/proc/{pid}/stat")).is_ok_and(|s| s.rsplit_once(") ").is_some_and(|(_, s)| !s.starts_with('Z')))
}

/// Asked of the system itself: a `ps` that could not start would say that nobody is there.
#[cfg(target_os = "macos")]
fn listed(pid: i32) -> bool {
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as i32;
    // Safe: a plain struct of numbers, and the system writes at most `size` bytes.
    let (got, told) = unsafe {
        let mut told: libc::proc_bsdinfo = std::mem::zeroed();
        (libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut told).cast(), size), told)
    };
    got == size && told.pbi_status != libc::SZOMB
}

/// Not there, or ended. A Mac still lists a killed program for some milliseconds, though it does nothing more, so it gets
/// a second. Linux gets no time.
#[cfg(unix)]
pub fn gone(pid: i32) -> bool {
    let until = Instant::now() + if cfg!(target_os = "macos") { Duration::from_secs(1) } else { Duration::ZERO };
    while listed(pid) {
        if Instant::now() >= until {
            return false;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    true
}
