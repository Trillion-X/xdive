//! What a Mac tells about running programs. It has nothing that holds a family for certain.

use super::MARK;
use std::convert::Infallible;
use std::ffi::c_void;
use std::io;
use std::os::unix::process::CommandExt;
use std::process::Command;

#[derive(Clone, Copy)]
pub(crate) struct Running {
    pub pid: i32,
    pub parent: i32,
    pub group: i32,
    pub session: i32,
    /// Counts up with every program, and is never used twice while the Mac is on.
    pub born: u64,
    /// The same number of its parent, which stays after that parent is gone.
    pub born_of: Option<u64>,
}

/// There is no fence on a Mac.
pub(crate) struct Fence(Infallible);
pub(crate) struct Fences(Infallible);

impl Fences {
    pub fn find(_: &str) -> Option<Self> {
        None
    }

    pub fn make(&self, _: &str) -> io::Result<Fence> {
        match self.0 {}
    }
}

impl Fence {
    pub const HOW: &'static str = "";

    pub fn hold(&self, _: &mut Command) -> io::Result<()> {
        match self.0 {}
    }

    pub fn freeze(&self) {
        match self.0 {}
    }

    pub fn thaw(&self) {
        match self.0 {}
    }

    pub fn frozen(&self) -> bool {
        match self.0 {}
    }

    pub fn end(&self) {
        match self.0 {}
    }

    pub fn inside(&self) -> Vec<i32> {
        match self.0 {}
    }
}

/// `struct proc_bsdshortinfo` in sys/proc_info.h. Unlike the long one, a Mac tells it of anybody's program.
#[repr(C)]
#[derive(Clone, Copy)]
struct Short {
    pid: u32,
    parent: u32,
    group: u32,
    status: u32,
    name: [u8; 16],
    flags: u32,
    user: u32,
    rest: [u32; 6],
}
const SHORT: i32 = 13;
/// `PROC_FLAG_INEXIT`: its mark is gone already, but it is still a parent.
const ENDING: u32 = 4;

/// `struct proc_uniqidentifierinfo`, from Apple's open source and in no public header. Without it a program whose
/// parent is gone is only found by its mark.
#[repr(C)]
#[derive(Clone, Copy)]
struct Unique {
    file: [u8; 16],
    unique: u64,
    parent: u64,
    rest: [u64; 3],
}
const UNIQUE: i32 = 17;

/// `struct proc_pidcoalitioninfo`, from the same place: which app a program came from. All that a program starts is in its
/// own, and all that the system starts for somebody is in another.
#[repr(C)]
#[derive(Clone, Copy)]
struct Coalition {
    ids: [u64; 2],
    rest: [u64; 3],
}
const COALITION: i32 = 20;

fn info<T: Copy>(pid: i32, which: i32) -> Option<T> {
    ask(pid, which, 0)
}

/// `about` 1: also of a program that has ended and was not reaped.
fn ask<T: Copy>(pid: i32, which: i32, about: u64) -> Option<T> {
    let mut into = std::mem::MaybeUninit::<T>::zeroed();
    let size = std::mem::size_of::<T>() as i32;
    // Safe: it writes at most `size` bytes, and both types hold any bytes.
    let got = unsafe { libc::proc_pidinfo(pid, which, about, into.as_mut_ptr().cast(), size) };
    (got == size).then(|| unsafe { into.assume_init() })
}

pub(crate) fn born(pid: i32) -> Option<u64> {
    ask::<Unique>(pid, UNIQUE, 1).map(|unique| unique.unique)
}

/// None: it ended.
pub(crate) fn one(pid: i32) -> Option<Running> {
    let unique: Unique = info(pid, UNIQUE)?;
    let short: Short = info(pid, SHORT).filter(|short: &Short| short.status != libc::SZOMB)?;
    // Safe: only asks.
    let session = unsafe { libc::getsid(pid) };
    Some(Running { pid, parent: short.parent as i32, group: short.group as i32, session, born: unique.unique, born_of: Some(unique.parent) })
}

/// Whether it is gone, or its mark already is.
pub(crate) fn ending(pid: i32) -> bool {
    info(pid, SHORT).is_none_or(|short: Short| short.status == libc::SZOMB || short.flags & ENDING != 0)
}

/// Whether it stands still, or is gone.
pub(crate) fn still(pid: i32) -> bool {
    info(pid, SHORT).is_none_or(|short: Short| matches!(short.status, libc::SSTOP | libc::SZOMB))
}

/// A Mac doesn't tell.
pub(crate) fn deaf(_: i32) -> bool {
    false
}

/// Whether it was there before that one, which nobody of the other's family was.
pub(crate) fn before(running: &Running, born: u64) -> bool {
    running.born < born
}

/// Whether its parent is gone or about to be. One that somebody else started still has its first. But when one without a
/// parent becomes another program, a Mac writes down the system as its first, as if the system had started it.
pub(crate) fn orphan(running: &Running) -> bool {
    let ours = || {
        let of = |pid| info(pid, COALITION).map(|coalition: Coalition| coalition.ids[0]);
        running.parent == 1 && of(running.pid).is_some_and(|id| of(std::process::id() as i32) == Some(id))
    };
    running.born_of.is_some_and(|first| born(running.parent) != Some(first) || ending(running.parent)) || ours()
}

/// Before the program starts, so that it holds nothing but its own input and outputs. A Mac makes a pipe and marks it
/// "not to inherit" in two steps, so a program started in between would get the pipes of another guest's.
pub(crate) fn hold_nothing(command: &mut Command) {
    // Safe: a plain struct of numbers.
    let mut open: Vec<libc::proc_fdinfo> = vec![unsafe { std::mem::zeroed() }; 4_096];
    // Safe: between fork and exec it only makes system calls and writes into what was made before.
    unsafe {
        command.pre_exec(move || {
            let size = std::mem::size_of_val(open.as_slice()) as i32;
            let got = libc::proc_pidinfo(libc::getpid(), libc::PROC_PIDLISTFDS, 0, open.as_mut_ptr().cast(), size);
            let count = got.max(0) as usize / std::mem::size_of::<libc::proc_fdinfo>();
            for one in open[..count].iter().filter(|one| one.proc_fd > 2) {
                libc::fcntl(one.proc_fd, libc::F_SETFD, libc::FD_CLOEXEC);
            }
            Ok(())
        })
    };
}

pub(crate) fn pids() -> Vec<i32> {
    let mut pids = vec![0i32; 1024];
    loop {
        let size = std::mem::size_of_val(pids.as_slice()) as i32;
        // Safe: it writes at most `size` bytes.
        let count = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), size) }.max(0) as usize;
        if count < pids.len() {
            pids.truncate(count);
            return pids;
        }
        pids.resize(pids.len() * 2, 0);
    }
}

/// The mark in a program's environment. A Mac hides this for Apple's own programs. None: it is just becoming another
/// program, so nobody can tell yet. Only then does a Mac refuse to tell about one of the same user, on a busy computer
/// for a third of a second and more.
pub(crate) fn mark(pid: i32) -> Option<Option<String>> {
    let told = told(pid);
    // Safe: only asks.
    if told.is_none() && !ending(pid) && info(pid, SHORT).is_some_and(|short: Short| short.user == unsafe { libc::geteuid() }) {
        return None;
    }
    let mark = |text: Vec<u8>| {
        let mark = text.split(|byte| *byte == 0).find_map(|part| part.strip_prefix(MARK.as_bytes())?.strip_prefix(b"="))?;
        String::from_utf8(mark.to_vec()).ok()
    };
    Some(told.and_then(mark))
}

/// What it was started with: its arguments and its environment.
fn told(pid: i32) -> Option<Vec<u8>> {
    let mut which = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
    // As much as a program can be started with. Asked for its size first, it can be another program by the second question.
    let mut size = 1 << 20;
    let mut text = vec![0u8; size];
    // Safe: it writes at most `size` bytes and says how many.
    let got = unsafe { libc::sysctl(which.as_mut_ptr(), 3, text.as_mut_ptr().cast::<c_void>(), &mut size, std::ptr::null_mut(), 0) };
    text.truncate(size);
    (got == 0).then_some(text)
}

pub(crate) fn name(pid: i32) -> String {
    let short: Option<Short> = info(pid, SHORT);
    short.map_or_else(String::new, |s| String::from_utf8_lossy(s.name.split(|b| *b == 0).next().unwrap_or_default()).into_owned())
}
