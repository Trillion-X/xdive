//! What Linux tells about running programs, and the cgroup that holds a family for certain.

use super::MARK;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::fd::AsRawFd;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Clone, Copy)]
pub(crate) struct Running {
    pub pid: i32,
    pub parent: i32,
    pub group: i32,
    pub session: i32,
    /// The tick it was born in, and its number, so nobody else has the same.
    pub born: u64,
    /// Linux forgets a parent that is gone.
    pub born_of: Option<u64>,
}

/// Where this service may make cgroups: inside its own one, when the user's systemd gave that to the user.
pub(crate) struct Fences {
    own: PathBuf,
}

impl Fences {
    /// None when the system does not let us, which is normal over SSH or on a bare console.
    pub fn find(mark: &str) -> Option<Self> {
        let text = fs::read_to_string("/proc/self/cgroup").ok()?;
        let path = text.lines().find_map(|line| line.strip_prefix("0::/"))?;
        let own = Path::new("/sys/fs/cgroup").join(path);
        // Moving a program in needs this file of the place it comes from.
        OpenOptions::new().write(true).open(own.join("cgroup.procs")).ok()?;
        let fences = Self { own };
        let trial = fences.make(mark).ok()?;
        trial.path.join("cgroup.kill").exists().then_some(fences)
    }

    pub fn make(&self, mark: &str) -> io::Result<Fence> {
        let path = self.own.join(format!("xdive-{mark}"));
        fs::create_dir(&path)?;
        Ok(Fence { path })
    }
}

/// One cgroup. Everything started inside stays inside, whatever session it makes for itself.
pub(crate) struct Fence {
    path: PathBuf,
}

impl Fence {
    pub const HOW: &'static str = "cgroup";

    /// The new program goes in by itself, before it becomes what the guest asked for.
    pub fn hold(&self, command: &mut Command) -> io::Result<()> {
        let into = OpenOptions::new().write(true).open(self.path.join("cgroup.procs"))?;
        // Safe: between fork and exec it only writes one byte to an open file.
        unsafe {
            command.pre_exec(move || match libc::write(into.as_raw_fd(), b"0".as_ptr().cast(), 1) {
                1 => Ok(()),
                _ => Err(io::Error::last_os_error()),
            })
        };
        Ok(())
    }

    fn switch(&self, name: &str, to: &str) {
        let _ = OpenOptions::new().write(true).open(self.path.join(name)).and_then(|mut file| file.write_all(to.as_bytes()));
    }

    /// Holds all inside still, also whoever is just being started.
    pub fn freeze(&self) {
        self.switch("cgroup.freeze", "1");
    }

    /// One whose first thread has ended can't end while it is frozen.
    pub fn thaw(&self) {
        self.switch("cgroup.freeze", "0");
    }

    pub fn frozen(&self) -> bool {
        fs::read_to_string(self.path.join("cgroup.events")).is_ok_and(|text| text.contains("frozen 1"))
    }

    pub fn end(&self) {
        self.switch("cgroup.kill", "1");
    }

    pub fn inside(&self) -> Vec<i32> {
        let mut inside = Vec::new();
        self.each(&mut |place| {
            let text = fs::read_to_string(place.join("cgroup.procs")).unwrap_or_default();
            inside.extend(text.lines().filter_map(|line| line.parse::<i32>().ok()));
        });
        inside
    }

    /// This cgroup and any a guest made in it, the deepest first.
    fn each(&self, visit: &mut dyn FnMut(&Path)) {
        fn go(place: &Path, visit: &mut dyn FnMut(&Path)) {
            for entry in fs::read_dir(place).into_iter().flatten().flatten() {
                if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
                    go(&entry.path(), visit);
                }
            }
            visit(place);
        }
        go(&self.path, visit);
    }
}

impl Drop for Fence {
    fn drop(&mut self) {
        self.each(&mut |place| drop(fs::remove_dir(place)));
    }
}

pub(crate) fn born(pid: i32) -> Option<u64> {
    stat(pid).map(|(running, _)| running.born)
}

/// How many bits the number of a program takes at most.
const NUMBER: u32 = 22;

/// `PF_KTHREAD`.
const OF_THE_SYSTEM: u64 = 0x0020_0000;

#[derive(PartialEq)]
enum Is {
    Running,
    /// Its memory is gone, and so is its mark, but the system still calls it a parent.
    Ending,
    /// Nobody reaped it yet.
    Ended,
}

/// What the system tells about a program, or one of its threads: one word, and the numbers after it, counted as in `man proc_pid_stat`.
fn told(at: &str) -> Option<(char, impl Fn(usize) -> Option<u64>)> {
    let mut looks = 0;
    loop {
        looks += 1;
        // As bytes, because a program can give itself any name.
        let text = String::from_utf8_lossy(&fs::read(format!("{at}/stat")).ok()?).into_owned();
        // The name stands in brackets and can hold anything, so read on after the last one. That is number 3 in the list.
        let rest: Vec<String> = text.rsplit_once(')')?.1.split_whitespace().map(String::from).collect();
        let number = move |at: usize| rest.get(at - 3)?.parse().ok();
        // Its second thread just made it a new program, and this is still the old first one, already without any threads. One
        // that ended keeps one until it is reaped, and then there is nothing to read. Three looks were the most it ever took.
        if number(20) != Some(0) || looks == 100 {
            return Some((text.rsplit_once(')')?.1.trim_start().chars().next()?, number));
        }
    }
}

fn stat(pid: i32) -> Option<(Running, Is)> {
    let (does, number) = told(&format!("/proc/{pid}"))?;
    let running = Running { pid, parent: number(4)? as i32, group: number(5)? as i32, session: number(6)? as i32, born: number(22)? << NUMBER | pid as u64, born_of: None };
    let is = match does {
        // When only its first thread has ended, it looks ended too, but its other threads go on.
        'Z' | 'X' if number(20)? > 1 => Is::Running,
        'Z' | 'X' => Is::Ended,
        // Threads of the system itself have no memory either.
        _ if number(23)? == 0 && number(9)? & OF_THE_SYSTEM == 0 => Is::Ending,
        _ => Is::Running,
    };
    Some((running, is))
}

/// None: it ended.
pub(crate) fn one(pid: i32) -> Option<Running> {
    stat(pid).filter(|(_, is)| *is != Is::Ended).map(|(running, _)| running)
}

/// Whether it is gone, or its mark already is.
pub(crate) fn ending(pid: i32) -> bool {
    stat(pid).is_none_or(|(_, is)| is != Is::Running)
}

/// What each of its threads does now, one letter each. A signal stops them one by one.
fn threads(pid: i32) -> String {
    let threads = fs::read_dir(format!("/proc/{pid}/task")).into_iter().flatten().flatten();
    let all = threads.filter_map(|thread| fs::read(thread.path().join("stat")).ok());
    all.filter_map(|text| String::from_utf8_lossy(&text).rsplit_once(") ")?.1.chars().next()).collect()
}

/// Whether it stands still, or is gone.
pub(crate) fn still(pid: i32) -> bool {
    let all = threads(pid);
    // For an instant, one that is becoming another shows only threads that ended, or none.
    all.chars().all(|does| "TtZX".contains(does)) && (all.contains(['T', 't']) || one(pid).is_none())
}

/// Whether it waits for the system, such as for a disk, and hears no signal until that is over.
pub(crate) fn deaf(pid: i32) -> bool {
    threads(pid).contains('D')
}

/// Whether it was there before that one, which nobody of the other's family was. In the same tick, nobody knows.
pub(crate) fn before(running: &Running, born: u64) -> bool {
    running.born >> NUMBER < born >> NUMBER
}

/// Whether its parent is gone or about to be. It then belongs to one of those above this service, down from the first program of all.
/// One that somebody else started has that one as its parent.
pub(crate) fn orphan(running: &Running) -> bool {
    if ending(running.parent) {
        return true;
    }
    let mut above = std::process::id() as i32;
    while let Some((up, _)) = stat(above) {
        above = up.parent;
        if above == running.parent {
            return true;
        }
    }
    false
}

/// Before the program starts, so that it holds nothing but its own input and outputs.
pub(crate) fn hold_nothing(command: &mut Command) {
    // Safe: between fork and exec it is one call that takes numbers. An older system doesn't know it, and there only
    // what was not marked "not to inherit" stays open.
    unsafe {
        command.pre_exec(|| {
            libc::syscall(libc::SYS_close_range, 3, libc::c_uint::MAX, libc::CLOSE_RANGE_CLOEXEC);
            Ok(())
        })
    };
}

pub(crate) fn pids() -> Vec<i32> {
    let entries = fs::read_dir("/proc").into_iter().flatten().flatten();
    entries.filter_map(|entry| entry.file_name().to_str()?.parse().ok()).collect()
}

/// The mark in a program's environment. None: it is just becoming another program, so nobody can tell yet. Then it shows
/// nothing, a part, or a refusal, on a busy computer for half a second and more.
pub(crate) fn mark(pid: i32) -> Option<Option<String>> {
    let mut mark = None;
    // It can have begun or finished between two of these questions. One that hides for good looks the same each time.
    for _ in 0..5 {
        let mut at = format!("/proc/{pid}");
        let Some((_, number)) = told(&at) else { return Some(None) };
        let [does, threads, memory] = [9, 20, 23].map(|which| number(which).unwrap_or(0));
        if does & OF_THE_SYSTEM != 0 {
            return Some(None);
        }
        // Its first thread is over, for good or because another one is making it a new program. The others still know.
        if memory == 0 && threads > 1 {
            let all = fs::read_dir(format!("{at}/task")).into_iter().flatten().flatten().map(|thread| thread.path().display().to_string());
            at = all.into_iter().find(|at| told(at).is_some_and(|(_, number)| number(23).is_some_and(|memory| memory != 0)))?;
        }
        let text = fs::read(format!("{at}/environ"));
        let Some((_, number)) = told(&at) else { continue };
        let [memory, from, to] = [23, 50, 51].map(|which| number(which).unwrap_or(0));
        let refused = text.is_err();
        let text = text.unwrap_or_default();
        // For a moment it says that it has one, and that nothing is in it.
        let whole = !text.is_empty() && to.checked_sub(from) == Some(text.len() as u64);
        let told = text.split(|byte| *byte == 0).find_map(|part| part.strip_prefix(MARK.as_bytes())?.strip_prefix(b"="));
        mark = told.and_then(|mark| String::from_utf8(mark.to_vec()).ok());
        if whole || refused && foreign(pid) {
            break;
        }
        if no_code_yet(pid) || !refused && to == 0 && memory != 0 {
            return None;
        }
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    Some(mark)
}

/// Whether it runs as another user in any way. Those may not be looked into. One that nothing is told about may still be ours:
/// while it is becoming another program, the system can say for an instant that there is no such program.
fn foreign(pid: i32) -> bool {
    // Safe: only asks.
    let me = unsafe { libc::geteuid() }.to_string();
    let text = String::from_utf8_lossy(&fs::read(format!("/proc/{pid}/status")).unwrap_or_default()).into_owned();
    text.lines().find_map(|line| line.strip_prefix("Uid:")).is_some_and(|ids| ids.split_whitespace().take(3).any(|id| id != me))
}

/// It has its new memory, and nothing in there to run. The system tells this of anybody's.
fn no_code_yet(pid: i32) -> bool {
    let text = fs::read_to_string(format!("/proc/{pid}/statm")).unwrap_or_default();
    let mut pages = text.split_whitespace();
    pages.next().is_some_and(|all| all != "0") && pages.nth(2) == Some("0")
}

pub(crate) fn name(pid: i32) -> String {
    String::from_utf8_lossy(&fs::read(format!("/proc/{pid}/comm")).unwrap_or_default()).trim_end().into()
}

#[cfg(test)]
mod tests {
    /// A look into one that is becoming another can be told that there is no such program.
    #[test]
    fn one_that_nothing_is_told_about_is_not_somebody_elses() {
        let mut child = std::process::Command::new("true").spawn().unwrap();
        child.wait().unwrap();
        assert!(!super::foreign(child.id() as i32));
    }
}
